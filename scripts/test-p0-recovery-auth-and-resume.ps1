# ==============================================================================
# GMS P0 Production Recovery Regression Suite:
# Authenticated Smoke Bootstrap & Exactly-Once Recovery Resume
# ==============================================================================
# Verifies against real Docker containers (PostgreSQL 15, PG 17/18 newer
# pg_dump 1.16, loopback registry:2 immutable digests, Nginx HTTP 8080 gateway,
# and an 8050dc6-faithful Node.js backend enforcing 503 MAINTENANCE_MODE)
# under actual Windows PowerShell 5.1 on Windows (or pwsh on Linux CI):
#
#  1. Windows PowerShell 5.1 DockerCli runtime execution end-to-end
#  2. PostgreSQL 15 & newer pg_dump (1.16) custom archive compatibility
#  3. Existing FAILED deployment + PREPARED recovery ledger resume path
#  4. Missing Node.js before recovery rejected pre-mutation (0 restores)
#  5. Missing, malformed, and expired smoke tokens rejected pre-mutation
#  6. Wrong operator password / missing credentials rejected pre-mutation
#  7. Backend/frontend containers initially absent (Nginx HTTP 502)
#  8. Isolated 8050dc6 recovery auth bootstrap succeeds with least-privilege
#     SECURITY account WHILE operational Nginx + backend keep POST /api/auth/login
#     locked at HTTP 503 MAINTENANCE_MODE
#  9. Failed authenticated smoke test after image switch leaves maintenance active
#     and checkpoints DB_RESTORED + VERIFIED recovery ledger
# 10. Interrupted recovery + new RecoveryOperationId cannot re-trigger restore;
#     ambiguous RESTORING / unverified RESTORED states rejected fail-closed
# 11. Verification-only resume completes smoke & clears maintenance with ZERO
#     additional database restores
# 12. Empty Attachment table (0 rows) without attachment archive succeeds
# 13. Nonempty Attachment table (> 0 rows) without attachment archive fails closed
# 14. Immutable previous release image digest binding enforced; mismatched digest
#     rejected; maintenance remains active on every failure path; secrets redacted
# ==============================================================================

param(
    [Parameter(Mandatory = $false)]
    [string]$ArtifactsDir = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$PSNativeCommandUseErrorActionPreference = $false

$ProjectRoot = (Get-Item (Join-Path $PSScriptRoot "..")).FullName
if (-not $ArtifactsDir) {
    $ArtifactsDir = Join-Path $ProjectRoot "artifacts/local-qualification"
}
if (-not (Test-Path -LiteralPath $ArtifactsDir -PathType Container)) {
    New-Item -Path $ArtifactsDir -ItemType Directory -Force | Out-Null
}

# Ensure Docker CLI is discoverable on Windows dev workstations with Rancher Desktop
$rdBinDir = "C:\Program Files\Rancher Desktop\resources\resources\win32\bin"
if (-not (Get-Command docker -ErrorAction SilentlyContinue) -and (Test-Path -LiteralPath $rdBinDir -PathType Container)) {
    $env:PATH = "$rdBinDir$([System.IO.Path]::PathSeparator)$env:PATH"
}

Import-Module (Join-Path $PSScriptRoot "runtime\Gms.Runtime.Common.psm1") -Force -DisableNameChecking

$IsWin = ([System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT)
$TargetPsExe = if ($IsWin) {
    $winPs = Get-Command powershell.exe -ErrorAction SilentlyContinue
    if (-not $winPs) { throw "FATAL: Windows PowerShell 5.1 (powershell.exe) is required on Windows hosts." }
    $winPs.Source
} else {
    $pwshCmd = Get-Command pwsh -ErrorAction SilentlyContinue
    if (-not $pwshCmd) { throw "FATAL: pwsh is required on Linux hosts." }
    $pwshCmd.Source
}

$script:Total = 0
$script:Passed = 0
$script:Failed = 0
$script:Results = @()

function Record-CaseResult {
    param(
        [string]$Name,
        [bool]$Ok,
        [string]$Detail,
        [string]$DebugOutput = ""
    )
    $script:Total++
    if ($Ok) {
        $script:Passed++
        Write-Host "[PASS] $Name - $Detail" -ForegroundColor Green
    } else {
        $script:Failed++
        Write-Host "[FAIL] $Name - $Detail" -ForegroundColor Red
        if (-not [string]::IsNullOrWhiteSpace($DebugOutput)) {
            $safeDbg = ConvertTo-GmsRedactedDiagnostic -Text $DebugOutput
            $linesDbg = @($safeDbg -split "`r?`n" | Select-Object -Last 25)
            Write-Host ("  [DEBUG]:`n" + ($linesDbg -join "`n")) -ForegroundColor DarkGray
        }
    }
    $script:Results += [ordered]@{
        name   = $Name
        status = if ($Ok) { "PASSED" } else { "FAILED" }
        detail = (ConvertTo-GmsRedactedDiagnostic -Text $Detail)
    }
}

function Get-FreeLoopbackPort {
    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $port = $listener.LocalEndpoint.Port
    $listener.Stop()
    return [int]$port
}

function Resolve-OrPullTestImage {
    param([string[]]$Candidates)
    foreach ($img in $Candidates) {
        $qRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('image', 'inspect', '--format', '{{.Id}}', $img) -TimeoutMs 15000
        if ($qRes.ExitCode -eq 0 -and $qRes.Stdout.Trim() -match '^sha256:[a-fA-F0-9]{64}$') {
            return $img
        }
    }
    throw "FATAL: Approved local image digest not found locally (refusing pull): $($Candidates -join ', ')"
}

function Wait-PostgresContainerReady {
    param(
        [string]$Container,
        [string]$User,
        [string]$Pass,
        [string]$DbName
    )
    [int]$consecutive = 0
    for ($i = 0; $i -lt 60; $i++) {
        Start-Sleep -Seconds 1
        $r = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-e', "PGPASSWORD=$Pass", $Container, 'psql', '-t', '-A', '-U', $User, '-d', $DbName, '-c', 'SELECT 1;') -TimeoutMs 10000
        if ($r.ExitCode -eq 0 -and $r.Stdout.Trim() -eq '1') {
            $consecutive++
            if ($consecutive -ge 2) { return }
        } else {
            $consecutive = 0
        }
    }
    $pgLogs = (Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('logs', '--tail', '30', $Container) -TimeoutMs 10000)
    throw "Container [$Container] did not become stably ready within 60s. Logs:`n$($pgLogs.Stdout)`n$($pgLogs.Stderr)"
}

function Invoke-RecoveryChildPs {
    param(
        [string]$ScriptPath,
        [string[]]$Arguments,
        [hashtable]$EnvironmentOverrides = $null,
        [int]$TimeoutMs = 360000
    )
    $childEnv = @{}
    if ($IsWin -and $PSVersionTable.PSVersion.Major -ge 6) {
        $childEnv['PSModulePath'] = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\Modules"
    }
    if ($null -ne $EnvironmentOverrides) {
        foreach ($k in $EnvironmentOverrides.Keys) {
            $childEnv[$k] = $EnvironmentOverrides[$k]
        }
    }
    $psArgs = @('-NoProfile', '-File', $ScriptPath) + $Arguments
    return (Invoke-GmsNativeProcess -FilePath $TargetPsExe -ArgumentList $psArgs -WorkingDirectory $ProjectRoot -Environment $childEnv -TimeoutMs $TimeoutMs)
}

function ConvertTo-PlainText {
    param([string]$Text = "")
    return (((($Text -replace '\x1b\[[0-9;]*[A-Za-z]', '') -replace '[\r\n]+\s*\|\s*', ' ') -replace '\s+', ' ').Trim())
}

function ConvertTo-Base64Url {
    param([string]$Text)
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
    return [Convert]::ToBase64String($bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

function New-FakeJwt {
    param([int64]$ExpEpoch, [string]$Role = 'SECURITY', [string]$Sig = 'invalidsignature')
    $hdr = ConvertTo-Base64Url (@{ alg = 'HS256'; typ = 'JWT' } | ConvertTo-Json -Compress)
    $pay = ConvertTo-Base64Url (@{ sub = 'u-smoke-01'; username = 'smoke_sec'; role = $Role; exp = $ExpEpoch } | ConvertTo-Json -Compress)
    return "$hdr.$pay.$Sig"
}

Write-Host "==============================================================================" -ForegroundColor Cyan
Write-Host "GMS P0 Recovery Auth Bootstrap & Exactly-Once Resume Regression Suite" -ForegroundColor Cyan
Write-Host "Host Shell: $($PSVersionTable.PSVersion) | Target Runner: $TargetPsExe" -ForegroundColor Cyan
Write-Host "==============================================================================" -ForegroundColor Cyan

# Check Docker daemon reachability
$dockerCheck = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('version', '--format', '{{.Server.Version}}') -TimeoutMs 15000
if ($dockerCheck.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($dockerCheck.Stdout)) {
    throw "FATAL: Docker daemon is not running or unreachable ($($dockerCheck.Stderr.Trim()))."
}
Write-Host "Docker Engine Server Version: $($dockerCheck.Stdout.Trim())" -ForegroundColor Gray

$runTag = [guid]::NewGuid().ToString("N").Substring(0, 8)
$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) "gms_p0_auth_resume_$runTag"
New-Item -Path $tempRoot -ItemType Directory -Force | Out-Null

$projName = "gmsp0test$runTag"
$dbNet = "${projName}_db-net"
$proxyNet = "${projName}_proxy-net"

$regContainer = "gms-p0-reg-$runTag"
$srcPgContainer = "gms-p0-src-pg17-$runTag"
$pgContainer = "gms-p0-live-pg15-$runTag"
$ngContainer = "gms-p0-nginx-$runTag"
$beContainer = "gms-p0-backend-$runTag"
$feContainer = "gms-p0-frontend-$runTag"
$migContainer = "gms-p0-migrator-$runTag"

$pgVol = "${projName}_pgdata"
$uploadsVol = "${projName}_uploads"
$auditVol = "${projName}_audit_logs"
$backupsVol = "${projName}_backups_local"
$nasVol = "${projName}_backups_nas"

$createdImageRefs = New-Object System.Collections.Generic.List[string]

try {
    $pg15Img = Resolve-OrPullTestImage -Candidates @('postgres@sha256:d8b7ec839863b06e7767043b78fe457abac4a467d515669f33db72fa6a232f0d')
    $pgNewImg = Resolve-OrPullTestImage -Candidates @('postgres@sha256:526f86d93c6ea08fd3f1fe5605650cacc781b2c6013169a0ad8f42c7d3d84f32')
    $nginxImg = Resolve-OrPullTestImage -Candidates @('nginx@sha256:25a0ee122bb000ec1286aa01f6dd34c8e01fb1a2c730e723398c513093cdc2c8')
    $nodeImg = Resolve-OrPullTestImage -Candidates @('node@sha256:2dcba0c1231f6aeb65339ab6c76a46f4c1e5f697de5a48243abdcbf50edbc498')
    $regImg = Resolve-OrPullTestImage -Candidates @('registry@sha256:a3d8aaa63ed8681a604f1dea0aa03f100d5895b6a58ace528858a7b332415373')

    $regPort = Get-FreeLoopbackPort
    $nginxPort = Get-FreeLoopbackPort
    $srcPgPort = Get-FreeLoopbackPort

    $stateRoot = Join-Path $tempRoot "state"
    $maintDir = Join-Path $stateRoot "maintenance"
    $backupsDir = Join-Path $stateRoot "backups\local"
    $uploadsDir = Join-Path $stateRoot "uploads"
    $logsDir = Join-Path $stateRoot "artifacts\logs"
    $releasesDir = Join-Path $stateRoot "deploy\releases"
    $nginxDir = Join-Path $tempRoot "nginx"
    $nginxConfDir = Join-Path $nginxDir "conf.d"
    $nginxSslDir = Join-Path $nginxDir "ssl"
    $pgInitScript = Join-Path $tempRoot "01-init-least-privilege-roles.sh"
    $ctxBackendDir = Join-Path $tempRoot "img-backend"
    $ctxFrontendDir = Join-Path $tempRoot "img-frontend"
    $ctxMigratorDir = Join-Path $tempRoot "img-migrator"
    foreach ($d in @($stateRoot, $maintDir, $backupsDir, $uploadsDir, $logsDir, $releasesDir, $nginxDir, $nginxConfDir, $nginxSslDir, $ctxBackendDir, $ctxFrontendDir, $ctxMigratorDir)) {
        New-Item -Path $d -ItemType Directory -Force | Out-Null
    }
    [System.IO.File]::WriteAllText($pgInitScript, "#!/bin/sh`necho noop`n", [System.Text.UTF8Encoding]::new($false))

    # Start loopback Docker registry:2 to mint genuine immutable RepoDigests for fixture images
    $rReg = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('run', '-d', '--pull=never', '--restart=no', '--name', $regContainer, '--label', 'gms.test.fixture=true', '-p', "127.0.0.1:${regPort}:5000", $regImg) -TimeoutMs 30000
    if ($rReg.ExitCode -ne 0) { throw "Failed starting loopback registry: $($rReg.Stderr)" }

    # Build 8050dc6-faithful Node backend image (zero external npm packages; pure Node crypto SCRAM/passwordless-inside-pgwire & Argon2 mock + 503 Maintenance Middleware + HS256 JWT)
    $argon2Shim = @'
const crypto = require('crypto');
exports.hash = async (plain) => {
  const salt = crypto.randomBytes(16).toString('hex');
  const dk = crypto.scryptSync(String(plain), salt, 32).toString('hex');
  return `$gms_test_argon2$${salt}$${dk}`;
};
exports.verify = async (stored, plain) => {
  if (typeof stored !== 'string' || !stored.startsWith('$gms_test_argon2$')) return false;
  const parts = stored.split('$');
  if (parts.length !== 4) return false;
  const salt = parts[2];
  const expectedHex = parts[3];
  const actualBuf = crypto.scryptSync(String(plain), salt, 32);
  const expBuf = Buffer.from(expectedHex, 'hex');
  return actualBuf.length === expBuf.length && crypto.timingSafeEqual(actualBuf, expBuf);
};
'@
    New-Item -Path (Join-Path $ctxBackendDir "node_modules\argon2") -ItemType Directory -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $ctxBackendDir "node_modules\argon2\index.js"), $argon2Shim, [System.Text.UTF8Encoding]::new($false))

    $backendServerJs = @'
const http = require('http');
const net = require('net');
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');
const argon2 = require('argon2');

const PORT = Number(process.env.PORT || 3001);
const JWT_SECRET = process.env.JWT_ACCESS_SECRET || 'fallback-test-secret';
const CORS_ORIGINS = String(process.env.CORS_ORIGIN || '').split(',').map(s => s.trim()).filter(Boolean);
const UPLOAD_DIR = process.env.UPLOAD_DIR || '/app/uploads';
const DB_URL = process.env.DATABASE_URL || '';

function isMaintenanceActive() {
  const candidates = [
    path.resolve(process.cwd(), 'maintenance', 'active'),
    path.resolve(process.cwd(), 'maintenance.flag'),
    '/app/maintenance/active',
    '/app/maintenance.flag',
  ];
  return candidates.some(p => {
    try { return fs.existsSync(p); } catch { return false; }
  });
}

// Minimal pure-Node PostgreSQL v3 wire query client supporting trust & MD5 & SCRAM-SHA-256? No: test fixture PG accepts password/scram — implement MD5 + cleartext + SCRAM-SHA-256!
function pgQuery(sql) {
  return new Promise((resolve, reject) => {
    const u = new URL(DB_URL);
    const host = u.hostname;
    const port = Number(u.port || 5432);
    const user = decodeURIComponent(u.username);
    const password = decodeURIComponent(u.password);
    const database = u.pathname.replace(/^\//, '');
    const sock = net.createConnection({ host, port });
    let buf = Buffer.alloc(0);
    let stage = 'startup';
    let scramState = {};
    const columns = [];
    const rows = [];

    function writeStartup() {
      const pairs = Buffer.from(`user\0${user}\0database\0${database}\0client_encoding\0UTF8\0\0`, 'utf8');
      const out = Buffer.alloc(8 + pairs.length);
      out.writeInt32BE(out.length, 0);
      out.writeInt32BE(196608, 4);
      pairs.copy(out, 8);
      sock.write(out);
    }
    function sendPass(p) {
      const b = Buffer.from(p + '\0', 'utf8');
      const out = Buffer.alloc(5 + b.length);
      out[0] = 0x70;
      out.writeInt32BE(4 + b.length, 1);
      b.copy(out, 5);
      sock.write(out);
    }
    function sendSASLInit(mech, dataStr) {
      const m = Buffer.from(mech + '\0', 'utf8');
      const d = Buffer.from(dataStr, 'utf8');
      const out = Buffer.alloc(5 + m.length + 4 + d.length);
      out[0] = 0x70;
      out.writeInt32BE(out.length - 1, 1);
      m.copy(out, 5);
      out.writeInt32BE(d.length, 5 + m.length);
      d.copy(out, 9 + m.length);
      sock.write(out);
    }
    function sendSASLResp(dataStr) {
      const d = Buffer.from(dataStr, 'utf8');
      const out = Buffer.alloc(5 + d.length);
      out[0] = 0x70;
      out.writeInt32BE(4 + d.length, 1);
      d.copy(out, 5);
      sock.write(out);
    }
    function sendSimpleQuery(q) {
      const b = Buffer.from(q + '\0', 'utf8');
      const out = Buffer.alloc(5 + b.length);
      out[0] = 0x51;
      out.writeInt32BE(4 + b.length, 1);
      b.copy(out, 5);
      sock.write(out);
    }
    function hmac(k, d) { return crypto.createHmac('sha256', k).update(d).digest(); }
    function sha256(d) { return crypto.createHash('sha256').update(d).digest(); }
    function xorBuf(a, b) { return Buffer.from(a.map((v, i) => v ^ b[i])); }

    sock.on('connect', writeStartup);
    sock.on('error', err => reject(err));
    sock.on('data', chunk => {
      buf = Buffer.concat([buf, chunk]);
      while (buf.length >= 5) {
        const type = String.fromCharCode(buf[0]);
        const len = buf.readInt32BE(1);
        if (buf.length < 1 + len) break;
        const body = buf.slice(5, 1 + len);
        buf = buf.slice(1 + len);
        if (type === 'E') {
          sock.destroy();
          reject(new Error('PG_ERR:' + body.toString('utf8')));
          return;
        }
        if (type === 'R') {
          const authCode = body.readInt32BE(0);
          if (authCode === 0) { /* AuthOK */ }
          else if (authCode === 3) { sendPass(password); }
          else if (authCode === 5) {
            const salt = body.slice(4, 8);
            const h1 = crypto.createHash('md5').update(password + user).digest('hex');
            const h2 = crypto.createHash('md5').update(Buffer.concat([Buffer.from(h1), salt])).digest('hex');
            sendPass('md5' + h2);
          } else if (authCode === 10) {
            const nonce = crypto.randomBytes(18).toString('base64');
            const bare = `n=,r=${nonce}`;
            scramState.nonce = nonce;
            scramState.bare = bare;
            sendSASLInit('SCRAM-SHA-256', 'n,,' + bare);
          } else if (authCode === 11) {
            const srvFirst = body.slice(4).toString('utf8');
            const kv = Object.fromEntries(srvFirst.split(',').map(s => [s[0], s.slice(2)]));
            const iters = parseInt(kv.i, 10);
            const salt = Buffer.from(kv.s, 'base64');
            const salted = crypto.pbkdf2Sync(password, salt, iters, 32, 'sha256');
            const clientKey = hmac(salted, 'Client Key');
            const storedKey = sha256(clientKey);
            const finalNoProof = `c=biws,r=${kv.r}`;
            const authMsg = `${scramState.bare},${srvFirst},${finalNoProof}`;
            const clientSig = hmac(storedKey, authMsg);
            const proof = xorBuf(clientKey, clientSig).toString('base64');
            sendSASLResp(`${finalNoProof},p=${proof}`);
          }
        } else if (type === 'Z') {
          if (stage === 'startup') {
            stage = 'query';
            sendSimpleQuery(sql);
          } else {
            sock.end();
            resolve(rows);
            return;
          }
        } else if (type === 'T') {
          const cnt = body.readInt16BE(0);
          let off = 2;
          columns.length = 0;
          for (let i = 0; i < cnt; i++) {
            const nul = body.indexOf(0, off);
            columns.push(body.slice(off, nul).toString('utf8'));
            off = nul + 1 + 18;
          }
        } else if (type === 'D') {
          const cnt = body.readInt16BE(0);
          let off = 2;
          const obj = {};
          for (let i = 0; i < cnt; i++) {
            const flen = body.readInt32BE(off);
            off += 4;
            if (flen === -1) {
              obj[columns[i]] = null;
            } else {
              obj[columns[i]] = body.slice(off, off + flen).toString('utf8');
              off += flen;
            }
          }
          rows.push(obj);
        }
      }
    });
  });
}

function b64url(s) {
  return Buffer.from(s).toString('base64').replace(/=/g, '').replace(/\+/g, '-').replace(/\//g, '_');
}
function signJwt(payload) {
  const hdr = b64url(JSON.stringify({ alg: 'HS256', typ: 'JWT' }));
  const pay = b64url(JSON.stringify(payload));
  const sig = b64url(crypto.createHmac('sha256', JWT_SECRET).update(`${hdr}.${pay}`).digest());
  return `${hdr}.${pay}.${sig}`;
}
function verifyJwt(token) {
  const parts = String(token || '').split('.');
  if (parts.length !== 3) return null;
  const expected = b64url(crypto.createHmac('sha256', JWT_SECRET).update(`${parts[0]}.${parts[1]}`).digest());
  if (parts[2].length !== expected.length || !crypto.timingSafeEqual(Buffer.from(parts[2]), Buffer.from(expected))) return null;
  const pay = JSON.parse(Buffer.from(parts[1].replace(/-/g, '+').replace(/_/g, '/'), 'base64').toString('utf8'));
  if (!pay.exp || Math.floor(Date.now() / 1000) >= pay.exp) return null;
  return pay;
}

const server = http.createServer(async (req, res) => {
  const urlPath = (req.url || '/').split('?')[0];
  const origin = req.headers.origin;
  if (origin && CORS_ORIGINS.includes(origin)) {
    res.setHeader('Access-Control-Allow-Origin', origin);
    res.setHeader('Access-Control-Allow-Methods', 'GET,HEAD,OPTIONS,POST');
    res.setHeader('Access-Control-Allow-Headers', 'Authorization,Content-Type');
  }
  if (req.method === 'OPTIONS') {
    res.writeHead(204);
    return res.end();
  }

  // Exact 8050dc6 maintenance middleware (blocks all non-GET/HEAD/OPTIONS including POST /api/auth/login)
  if (isMaintenanceActive() && !['GET', 'HEAD', 'OPTIONS'].includes(req.method)) {
    res.writeHead(503, { 'Content-Type': 'application/json' });
    return res.end(JSON.stringify({ success: false, code: 'MAINTENANCE_MODE', message: 'System is under maintenance' }));
  }

  const sendJson = (code, obj) => {
    res.writeHead(code, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify(obj));
  };

  try {
    if (req.method === 'GET' && urlPath === '/api/') {
      return sendJson(200, {
        success: true,
        message: 'GMS Backend API (8050dc6 fixture)',
        health: '/api/health',
        liveness: '/api/health/liveness',
        readiness: '/api/health/readiness',
        dependencies: '/api/health/dependencies',
      });
    }
    if (req.method === 'GET' && urlPath === '/api/health') {
      await pgQuery('SELECT 1 AS ok;');
      return sendJson(200, { status: 'ok', database: 'ok' });
    }
    if (req.method === 'GET' && urlPath === '/api/health/liveness') {
      return sendJson(200, { success: true, data: { status: 'ok', uptime: Math.round(process.uptime()) } });
    }
    if (req.method === 'GET' && urlPath === '/api/health/readiness') {
      await pgQuery('SELECT 1 AS ok;');
      let writable = false;
      try { fs.accessSync(UPLOAD_DIR, fs.constants.W_OK); writable = true; } catch {}
      return sendJson(200, { success: true, data: { database: 'ok', uploadDirWritable: writable } });
    }
    if (req.method === 'GET' && urlPath === '/api/health/dependencies') {
      await pgQuery('SELECT 1 AS ok;');
      return sendJson(200, { success: true, data: { database: 'ok', nasBackupDirectory: 'ok', status: 'ok' } });
    }
    if (req.method === 'POST' && urlPath === '/api/auth/login') {
      let body = '';
      for await (const ch of req) body += ch;
      const { identifier, password } = JSON.parse(body || '{}');
      if (!identifier || !password) return sendJson(400, { success: false, code: 'INVALID_INPUT' });
      const safeIdent = String(identifier).replace(/'/g, "''").toLowerCase();
      const users = await pgQuery(`SELECT id, username, email, role::text AS role, "isActive", "isDeleted", "password" AS "passwordHash" FROM "User" WHERE "isDeleted" = false AND (LOWER(username) = '${safeIdent}' OR LOWER(email) = '${safeIdent}') LIMIT 1;`);
      if (!users.length) return sendJson(401, { success: false, code: 'INVALID_CREDENTIALS' });
      const u = users[0];
      if (u.isActive !== 't' && u.isActive !== 'true') return sendJson(401, { success: false, code: 'ACCOUNT_DISABLED' });
      const ok = await argon2.verify(u.passwordHash, String(password));
      if (!ok) return sendJson(401, { success: false, code: 'INVALID_CREDENTIALS' });
      const token = signJwt({ sub: u.id, username: u.username, role: u.role, exp: Math.floor(Date.now() / 1000) + 900 });
      return sendJson(200, { success: true, data: { accessToken: token, user: { id: u.id, username: u.username, role: u.role, isActive: true } } });
    }
    if (req.method === 'GET' && urlPath === '/api/auth/me') {
      const auth = String(req.headers.authorization || '');
      const claims = auth.startsWith('Bearer ') ? verifyJwt(auth.slice(7).trim()) : null;
      if (!claims) return sendJson(401, { success: false, code: 'UNAUTHORIZED' });
      const safeId = String(claims.sub).replace(/'/g, "''");
      const users = await pgQuery(`SELECT id, username, role::text AS role, "isActive" FROM "User" WHERE id = '${safeId}' AND "isDeleted" = false LIMIT 1;`);
      if (!users.length) return sendJson(401, { success: false, code: 'UNAUTHORIZED' });
      const u = users[0];
      return sendJson(200, { success: true, data: { id: u.id, username: u.username, role: u.role, isActive: (u.isActive === 't' || u.isActive === 'true') } });
    }
    if (req.method === 'GET' && urlPath === '/api/transactions/active') {
      const auth = String(req.headers.authorization || '');
      const claims = auth.startsWith('Bearer ') ? verifyJwt(auth.slice(7).trim()) : null;
      if (!claims) return sendJson(401, { success: false, code: 'UNAUTHORIZED' });
      const txs = await pgQuery('SELECT id, code FROM "Transaction" ORDER BY id ASC LIMIT 5;');
      return sendJson(200, { success: true, data: txs });
    }
    return sendJson(404, { success: false, message: 'Not Found' });
  } catch (err) {
    return sendJson(500, { success: false, message: String(err.message || err) });
  }
});

server.listen(PORT, '0.0.0.0', () => {
  console.log(`GMS 8050dc6 fixture backend listening on 0.0.0.0:${PORT}`);
});
'@
    [System.IO.File]::WriteAllText((Join-Path $ctxBackendDir "server.js"), $backendServerJs, [System.Text.UTF8Encoding]::new($false))
    $backendDockerfile = @"
FROM $nodeImg
WORKDIR /app
COPY node_modules ./node_modules
COPY server.js ./server.js
RUN chown -R node:node /app
USER node
EXPOSE 3001
CMD ["node", "server.js"]
"@
    [System.IO.File]::WriteAllText((Join-Path $ctxBackendDir "Dockerfile"), $backendDockerfile, [System.Text.UTF8Encoding]::new($false))

    # Build Frontend image (nginx serving #app mount + X-Frame-Options/security headers)
    [System.IO.File]::WriteAllText((Join-Path $ctxFrontendDir "index.html"), "<!DOCTYPE html><html><head><title>GMS</title></head><body><div id=`"app`">GMS Fixture Frontend</div></body></html>`n", [System.Text.UTF8Encoding]::new($false))
    $feDockerfile = @"
FROM $nginxImg
COPY index.html /usr/share/nginx/html/index.html
EXPOSE 80
CMD ["nginx", "-g", "daemon off;"]
"@
    [System.IO.File]::WriteAllText((Join-Path $ctxFrontendDir "Dockerfile"), $feDockerfile, [System.Text.UTF8Encoding]::new($false))

    # Build Migrator image (minimal node image carrying immutable digest)
    $migDockerfile = @"
FROM $nodeImg
USER node
CMD ["node", "-e", "process.exit(0)"]
"@
    [System.IO.File]::WriteAllText((Join-Path $ctxMigratorDir "Dockerfile"), $migDockerfile, [System.Text.UTF8Encoding]::new($false))

    $beRepo = "127.0.0.1:${regPort}/gms-p0test-backend"
    $feRepo = "127.0.0.1:${regPort}/gms-p0test-frontend"
    $migRepo = "127.0.0.1:${regPort}/gms-p0test-migrator"
    $prevTag = "8050dc6"

    foreach ($bItem in @(
        @{ Repo = $beRepo; Ctx = $ctxBackendDir },
        @{ Repo = $feRepo; Ctx = $ctxFrontendDir },
        @{ Repo = $migRepo; Ctx = $ctxMigratorDir }
    )) {
        $ref = "$($bItem.Repo):$prevTag"
        $createdImageRefs.Add($ref)
        $bRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('build', '--pull=false', '-t', $ref, $bItem.Ctx) -TimeoutMs 120000
        if ($bRes.ExitCode -ne 0) { throw "Failed building fixture image $ref`: $($bRes.Stderr)" }
        $pRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('push', $ref) -TimeoutMs 120000
        if ($pRes.ExitCode -ne 0) { throw "Failed pushing fixture image $ref to loopback registry: $($pRes.Stderr)" }
        $pullRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('pull', $ref) -TimeoutMs 120000
        if ($pullRes.ExitCode -ne 0) { throw "Failed pulling fixture image $ref to populate RepoDigests: $($pullRes.Stderr)" }
    }

    $resolveDigest = {
        param([string]$Ref)
        $dOut = (Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('inspect', '--format', '{{index .RepoDigests 0}}', $Ref) -TimeoutMs 15000).Stdout.Trim()
        if ($dOut -notmatch '@(sha256:[a-f0-9]{64})$') {
            throw "Failed resolving immutable RepoDigest for '$Ref' (got '$dOut')"
        }
        return $Matches[1]
    }
    $prevBeDig = & $resolveDigest "${beRepo}:$prevTag"
    $prevFeDig = & $resolveDigest "${feRepo}:$prevTag"
    $prevMigDig = & $resolveDigest "${migRepo}:$prevTag"
    $createdImageRefs.Add("${beRepo}@${prevBeDig}")
    $createdImageRefs.Add("${feRepo}@${prevFeDig}")
    $createdImageRefs.Add("${migRepo}@${prevMigDig}")
    Write-Host "  Immutable loopback digests: BE=$prevBeDig FE=$prevFeDig MIG=$prevMigDig" -ForegroundColor Gray

    # Create isolated Docker networks + protected named volumes
    foreach ($netCreate in @(@('network', 'create', '--driver', 'bridge', '--internal', $dbNet), @('network', 'create', '--driver', 'bridge', $proxyNet))) {
        $nr = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList $netCreate -TimeoutMs 15000
        if ($nr.ExitCode -ne 0) { throw "Failed creating Docker network: $($nr.Stderr)" }
    }
    foreach ($vol in @($pgVol, $uploadsVol, $auditVol, $backupsVol, $nasVol)) {
        $vr = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('volume', 'create', '--label', 'gms.test.fixture=true', $vol) -TimeoutMs 15000
        if ($vr.ExitCode -ne 0) { throw "Failed creating Docker volume $vol`: $($vr.Stderr)" }
    }

    $pgUser = "postgres"
    $pgPass = "p0_test_pg_secret_$runTag"
    $appUser = "gms_app"
    $appPass = "p0_app_secret_$runTag"
    $ownerUser = "gms_owner"
    $ownerPass = "p0_owner_secret_$runTag"
    $backupUser = "gms_backup"
    $backupPass = "p0_bkp_secret_$runTag"
    $restoreUser = "restore_operator"
    $restorePass = "p0_rst_secret_$runTag"
    $pgDb = "gms"
    $jwtSecret = "p0_test_jwt_access_secret_at_least_32_chars_$runTag"
    $jwtRefSecret = "p0_test_jwt_refresh_secret_at_least_32_chars_$runTag"
    $bkpSigSecret = "p0_test_backup_sig_secret_at_least_32_chars_$runTag"
    $smokeUser = "smoke_sec"
    $smokePass = "SmokeSecPass!_${runTag}"
    $installUuid = "11111111-2222-4333-8444-55555555$($runTag.Substring(0, 4))"

    # Launch PG17 source + PG15 live container (live attached ONLY to dbNet, zero host port bindings -> strict Assert-GmsPostgresProtected parity!)
    $rSrc = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('run', '-d', '--pull=never', '--restart=no', '--name', $srcPgContainer, '--label', 'gms.test.fixture=true', '-e', "POSTGRES_USER=$pgUser", '-e', "POSTGRES_PASSWORD=$pgPass", '-e', "POSTGRES_DB=$pgDb", $pgNewImg) -TimeoutMs 30000
    if ($rSrc.ExitCode -ne 0) { throw "Failed starting PG17 source: $($rSrc.Stderr)" }

    $rLivePg = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @(
        'run', '-d', '--pull=never', '--restart=no', '--name', $pgContainer,
        '--network', $dbNet, '--network-alias', 'postgres',
        '-v', "${pgVol}:/var/lib/postgresql/data",
        '-v', "${pgInitScript}:/docker-entrypoint-initdb.d/01-init-least-privilege-roles.sh:ro",
        '--label', 'gms.test.fixture=true',
        '--label', 'com.gms.managed=true',
        '--label', "com.gms.project=$projName",
        '--label', 'com.gms.service=postgres',
        '-e', "POSTGRES_USER=$pgUser",
        '-e', "POSTGRES_PASSWORD=$pgPass",
        '-e', "POSTGRES_DB=$pgDb",
        $pg15Img
    ) -TimeoutMs 30000
    if ($rLivePg.ExitCode -ne 0) { throw "Failed starting live PG15 container: $($rLivePg.Stderr)" }

    Wait-PostgresContainerReady -Container $srcPgContainer -User $pgUser -Pass $pgPass -DbName $pgDb
    Wait-PostgresContainerReady -Container $pgContainer -User $pgUser -Pass $pgPass -DbName $pgDb

    # Create least-privilege DB roles inside live PG15
    $roleSql = @"
CREATE ROLE $appUser WITH LOGIN PASSWORD '$appPass';
CREATE ROLE $ownerUser WITH LOGIN PASSWORD '$ownerPass';
CREATE ROLE $backupUser WITH LOGIN PASSWORD '$backupPass';
CREATE ROLE $restoreUser WITH LOGIN PASSWORD '$restorePass';
GRANT ALL PRIVILEGES ON DATABASE $pgDb TO $ownerUser;
GRANT USAGE, CREATE ON SCHEMA public TO $ownerUser;
"@
    $rRole = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-i', '-e', "PGPASSWORD=$pgPass", $pgContainer, 'psql', '-U', $pgUser, '-d', $pgDb, '-v', 'ON_ERROR_STOP=1') -StandardInput $roleSql -TimeoutMs 20000 -RequireCompleteStandardInput
    if ($rRole.ExitCode -ne 0) { throw "Failed creating DB roles: $($rRole.Stderr)" }

    # Compute Argon2-shim hash for smoke_sec via the real built backend image (`--entrypoint node`)
    $hashJs = "let d='';process.stdin.setEncoding('utf8');process.stdin.on('data',c=>d+=c);process.stdin.on('end',async()=>{const a=require('argon2');process.stdout.write(await a.hash(d.trim()));});"
    $hashRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('run', '--rm', '--pull=never', '-i', '--network', 'none', '--entrypoint', 'node', "${beRepo}@${prevBeDig}", '-e', $hashJs) -StandardInput ($smokePass + "`n") -TimeoutMs 20000 -RequireCompleteStandardInput
    if ($hashRes.ExitCode -ne 0) { throw "Failed hashing smoke operator password in backend image: $($hashRes.Stderr)" }
    $smokeHash = $hashRes.Stdout.Trim()

    # Seed baseline schema (545 transactions, 21 users including smoke_sec SECURITY + unused disabled user, 0 attachments) on PG17 source
    $seedSqlBuilder = New-Object System.Text.StringBuilder
    [void]$seedSqlBuilder.AppendLine(@"
CREATE TYPE "Role" AS ENUM ('ADMIN', 'SECURITY', 'WAREHOUSE', 'QC');
CREATE TABLE "_prisma_migrations" (
    "id" VARCHAR(36) PRIMARY KEY,
    "checksum" VARCHAR(64) NOT NULL,
    "finished_at" TIMESTAMPTZ,
    "migration_name" VARCHAR(255) NOT NULL,
    "logs" TEXT,
    "rolled_back_at" TIMESTAMPTZ,
    "started_at" TIMESTAMPTZ NOT NULL DEFAULT now(),
    "applied_steps_count" INTEGER NOT NULL DEFAULT 1
);
INSERT INTO "_prisma_migrations" ("id", "checksum", "finished_at", "migration_name", "applied_steps_count")
VALUES ('m-p0-base', '1111111111111111111111111111111111111111111111111111111111111111', NOW(), '20260714030729_init', 1);
CREATE TABLE "AppSetting" (
    "id" VARCHAR(36) PRIMARY KEY,
    "key" VARCHAR(255) UNIQUE NOT NULL,
    "value" TEXT NOT NULL
);
INSERT INTO "AppSetting" ("id", "key", "value") VALUES
  ('cfg-env', 'GMS_ENVIRONMENT_ID', 'GMS-P0-TEST-$runTag'),
  ('cfg-uuid', 'GMS_INSTALLATION_UUID', '$installUuid'),
  ('cfg-rst', 'GMS_RESTORE_ALLOWED', 'FALSE');
CREATE TABLE "User" (
    "id" TEXT PRIMARY KEY,
    "username" VARCHAR(100) UNIQUE NOT NULL,
    "email" VARCHAR(255) UNIQUE NOT NULL,
    "role" "Role" NOT NULL,
    "isActive" BOOLEAN NOT NULL DEFAULT TRUE,
    "isDeleted" BOOLEAN NOT NULL DEFAULT FALSE,
    "mustChangePassword" BOOLEAN NOT NULL DEFAULT FALSE,
    "temporaryPasswordExpiresAt" TIMESTAMP(3),
    "password" TEXT NOT NULL
);
CREATE TABLE "Transaction" (
    "id" VARCHAR(36) PRIMARY KEY,
    "code" VARCHAR(100) NOT NULL,
    "notes" TEXT NOT NULL
);
CREATE TABLE "Attachment" (
    "id" VARCHAR(36) PRIMARY KEY,
    "transactionId" VARCHAR(36) REFERENCES "Transaction"("id")
);
CREATE TABLE "WeighbridgeRecord" ("id" VARCHAR(36) PRIMARY KEY, "transactionId" VARCHAR(36));
CREATE TABLE "WarehouseProcess" ("id" VARCHAR(36) PRIMARY KEY, "transactionId" VARCHAR(36));
CREATE TABLE "QcVehicleCheck" ("id" VARCHAR(36) PRIMARY KEY, "transactionId" VARCHAR(36));
CREATE TABLE "IncomingMaterialCheck" ("id" VARCHAR(36) PRIMARY KEY, "transactionId" VARCHAR(36));
CREATE TABLE "ActivityLog" ("id" VARCHAR(36) PRIMARY KEY, "userId" VARCHAR(36), "action" VARCHAR(100) NOT NULL, "createdAt" TIMESTAMPTZ NOT NULL DEFAULT NOW());
INSERT INTO "User" ("id", "username", "email", "role", "isActive", "isDeleted", "mustChangePassword", "password")
VALUES ('u-smoke-01', '$smokeUser', '$smokeUser@gms.local', 'SECURITY', TRUE, FALSE, FALSE, '$smokeHash');
"@)
    for ($ui = 2; $ui -le 21; $ui++) {
        [void]$seedSqlBuilder.AppendLine("INSERT INTO `"User`" (`"id`", `"username`", `"email`", `"role`", `"isActive`", `"isDeleted`", `"mustChangePassword`", `"password`") VALUES ('u-$ui', 'op_$ui', 'op_$ui@gms.local', 'SECURITY', TRUE, FALSE, FALSE, '$smokeHash');")
    }
    [void]$seedSqlBuilder.AppendLine('INSERT INTO "Transaction" ("id", "code", "notes") SELECT ''tx-'' || g, ''TRX-'' || g, ''Baseline tx '' || g FROM generate_series(1, 545) AS g;')

    $seedSql = $seedSqlBuilder.ToString()
    $rSeedSrc = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-i', '-e', "PGPASSWORD=$pgPass", $srcPgContainer, 'psql', '-U', $pgUser, '-d', $pgDb, '-v', 'ON_ERROR_STOP=1') -StandardInput $seedSql -TimeoutMs 30000 -RequireCompleteStandardInput
    if ($rSeedSrc.ExitCode -ne 0) { throw "Failed seeding PG17 source: $($rSeedSrc.Stderr)" }

    # Also seed LIVE PG15 with broken forward migration so restore MUST drop forward migration & revert cleanly
    $liveBreakSql = $seedSql + "`n" + @'
INSERT INTO "_prisma_migrations" ("id", "checksum", "finished_at", "migration_name", "applied_steps_count")
VALUES ('m-p0-fwd', '2222222222222222222222222222222222222222222222222222222222222222', NOW(), '20261216_broken_forward', 1);
ALTER TABLE "Transaction" ADD COLUMN "broken_forward_col" TEXT DEFAULT '637fe02';
GRANT ALL PRIVILEGES ON ALL TABLES IN SCHEMA public TO gms_app, gms_owner, gms_backup, restore_operator;
GRANT USAGE ON ALL SEQUENCES IN SCHEMA public TO gms_app, gms_owner, gms_backup, restore_operator;
'@
    $rSeedLive = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-i', '-e', "PGPASSWORD=$pgPass", $pgContainer, 'psql', '-U', $pgUser, '-d', $pgDb, '-v', 'ON_ERROR_STOP=1') -StandardInput $liveBreakSql -TimeoutMs 30000 -RequireCompleteStandardInput
    if ($rSeedLive.ExitCode -ne 0) { throw "Failed seeding broken live PG15: $($rSeedLive.Stderr)" }

    # Generate PG17 custom dump + HMAC-signed backup manifest (545 tx, 21 users, 0 attachments, no attachmentsArchive!)
    $dumpFileName = "gms_p0_bkp_$runTag.dump"
    $hostDumpPath = Join-Path $backupsDir $dumpFileName
    $rDump = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-e', "PGPASSWORD=$pgPass", $srcPgContainer, 'pg_dump', '--format=custom', '--no-owner', '--no-privileges', '-U', $pgUser, '-d', $pgDb, '-f', "/tmp/$dumpFileName") -TimeoutMs 60000
    if ($rDump.ExitCode -ne 0) { throw "PG17 pg_dump failed: $($rDump.Stderr)" }
    $rCpDump = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('cp', "${srcPgContainer}:/tmp/${dumpFileName}", $hostDumpPath) -TimeoutMs 20000
    if ($rCpDump.ExitCode -ne 0) { throw "Failed copying PG17 dump: $($rCpDump.Stderr)" }

    $bkpId = "BKP-$runTag"
    $dumpSha = (Get-FileHash -LiteralPath $hostDumpPath -Algorithm SHA256).Hash.ToLowerInvariant()
    $dumpSize = (Get-Item -LiteralPath $hostDumpPath).Length
    $createdIso = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
    $hmacInput = "${bkpId}|${createdIso}|gms_p0_bkp_${runTag}.dump|${dumpSha}|"
    $hmac = [System.Security.Cryptography.HMACSHA256]::new([System.Text.Encoding]::UTF8.GetBytes($bkpSigSecret))
    $hmacSig = ([BitConverter]::ToString($hmac.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($hmacInput))) -replace '-', '').ToLowerInvariant()
    $hmac.Dispose()

    $manifestObj = [ordered]@{
        manifestType        = "PRODUCTION_BACKUP"
        backupId            = $bkpId
        environmentId       = "GMS-P0-TEST-$runTag"
        installationUuid    = $installUuid
        createdAt           = $createdIso
        database            = "gms"
        artifacts           = @{ dump = $dumpFileName; attachmentsArchive = $null }
        checksums           = @{ dump = $dumpSha; attachmentsArchive = "" }
        recordCounts        = @{
            transactions = 545
            users        = 21
            attachments  = 0
        }
        signature           = $hmacSig
    }
    $rbManifestPath = Join-Path $backupsDir "gms_${runTag}_manifest.json"
    [System.IO.File]::WriteAllText($rbManifestPath, ($manifestObj | ConvertTo-Json -Depth 6), [System.Text.UTF8Encoding]::new($false))
    $rbManifestSha = Get-GmsFileSha256Safe -FilePath $rbManifestPath

    # Launch Nginx gateway container (proxyNet, loopback-bound $nginxPort:80, HTTP /api/ -> backend:3001, / -> frontend:80)
    $nginxMain = @'
worker_processes 1;
events { worker_connections 128; }
http {
  include /etc/nginx/mime.types;
  default_type application/octet-stream;
  sendfile on;
  include /etc/nginx/conf.d/*.conf;
}
'@
    $nginxVhost = @'
server {
  listen 80;
  resolver 127.0.0.11 valid=5s ipv6=off;
  location = /health {
    default_type application/json;
    return 200 '{"status":"ok"}';
  }
  location /api/ {
    set $be_upstream http://backend:3001;
    proxy_pass $be_upstream;
    proxy_set_header Host $host;
    proxy_set_header X-Forwarded-Proto $scheme;
  }
  location / {
    set $fe_upstream http://frontend:80;
    proxy_pass $fe_upstream;
    proxy_set_header Host $host;
  }
}
'@
    [System.IO.File]::WriteAllText((Join-Path $nginxDir "nginx.conf"), $nginxMain, [System.Text.UTF8Encoding]::new($false))
    [System.IO.File]::WriteAllText((Join-Path $nginxConfDir "default.conf"), $nginxVhost, [System.Text.UTF8Encoding]::new($false))

    $rNg = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @(
        'run', '-d', '--pull=never', '--restart=no', '--name', $ngContainer,
        '--network', $proxyNet, '--network-alias', 'nginx-proxy',
        '-p', "127.0.0.1:${nginxPort}:80",
        '-v', "$(Join-Path $nginxDir 'nginx.conf'):/etc/nginx/nginx.conf:ro",
        '-v', "${nginxConfDir}:/etc/nginx/conf.d:ro",
        '-v', "${nginxSslDir}:/etc/nginx/ssl:ro",
        '--label', 'gms.test.fixture=true',
        $nginxImg
    ) -TimeoutMs 30000
    if ($rNg.ExitCode -ne 0) { throw "Failed starting test Nginx gateway: $($rNg.Stderr)" }

    # Confirm Incident Condition 7: backend/frontend absent -> Nginx /api/ returns HTTP 502!
    [int]$initApiStatus = 0
    for ($i = 0; $i -lt 10; $i++) {
        try {
            $rInit = Invoke-WebRequest -Uri "http://127.0.0.1:${nginxPort}/api/" -UseBasicParsing -TimeoutSec 5
            $initApiStatus = [int]$rInit.StatusCode
            break
        } catch {
            $resp = if ($_.Exception.PSObject.Properties['Response']) { $_.Exception.Response } else { $null }
            if ($resp) { $initApiStatus = [int]$resp.StatusCode; break }
            Start-Sleep -Milliseconds 400
        }
    }
    Record-CaseResult -Name "Case 1: Incident Initial State (Backend/Frontend Absent -> HTTP 502)" -Ok ($initApiStatus -eq 502) -Detail "GET http://127.0.0.1:${nginxPort}/api/ -> HTTP $initApiStatus"

    # Write fixture .env + RuntimeSpec JSON mirroring FMS-SKD gms-localbackup.runtime.json topology
    $envPath = Join-Path $tempRoot "fixture.env"
    [System.IO.File]::WriteAllText($envPath, @"
POSTGRES_USER=$pgUser
POSTGRES_PASSWORD=$pgPass
POSTGRES_DB=$pgDb
GMS_APP_USER=$appUser
GMS_APP_PASSWORD=$appPass
GMS_OWNER_USER=$ownerUser
GMS_OWNER_PASSWORD=$ownerPass
GMS_BACKUP_USER=$backupUser
GMS_BACKUP_PASSWORD=$backupPass
GMS_RESTORE_USER=$restoreUser
GMS_RESTORE_PASSWORD=$restorePass
JWT_ACCESS_SECRET=$jwtSecret
JWT_REFRESH_SECRET=$jwtRefSecret
BACKUP_SIGNATURE_SECRET=$bkpSigSecret
CORS_ORIGIN=http://127.0.0.1:$nginxPort
"@, [System.Text.UTF8Encoding]::new($false))

    $specPath = Join-Path $tempRoot "fixture.runtime.json"
    $specObj = [ordered]@{
        schemaVersion        = "1.0.0"
        environmentId        = "GMS-P0-TEST-$runTag"
        projectName          = $projName
        composeFileReference = (Join-Path $ProjectRoot "docker-compose.localbackup.prod.yml")
        stateRoot            = $stateRoot
        runtimeDirectory     = $tempRoot
        envFile              = $envPath
        gateway              = @{
            mode                     = "nginx-proxy-existing-http-8080"
            httpPort                 = $nginxPort
            httpsPort                = 443
            requireNginx             = $true
            preserveExistingNginx    = $true
            internalBackendPort      = 3001
            exposeBackendPortToHost  = $false
            exposePostgresPortToHost = $false
        }
        networks             = @{
            "db-net"    = @{ name = $dbNet; driver = "bridge"; internal = $true }
            "proxy-net" = @{ name = $proxyNet; driver = "bridge"; internal = $false }
        }
        volumes              = @{
            pgdata                 = @{ type = "volume"; source = $pgVol; external = $true; protected = $true }
            postgres_init_roles    = @{ type = "bind"; source = $pgInitScript; external = $true; protected = $true }
            audit_logs             = @{ type = "volume"; source = $auditVol; external = $true; protected = $true }
            uploads                = @{ type = "volume"; source = $uploadsVol; external = $true; protected = $true }
            maintenance            = @{ type = "bind"; source = $maintDir; external = $true; protected = $true }
            backups_local_backend  = @{ type = "volume"; source = $backupsVol; external = $true; protected = $true }
            backups_local_migrator = @{ type = "bind"; source = $backupsDir; external = $true; protected = $true }
            backups_nas            = @{ type = "volume"; source = $nasVol; external = $true; protected = $true }
            nginx_main_conf        = @{ type = "bind"; source = (Join-Path $nginxDir 'nginx.conf'); external = $true; protected = $true }
            nginx_http_conf        = @{ type = "bind"; source = $nginxConfDir; external = $true; protected = $true }
            nginx_ssl              = @{ type = "bind"; source = $nginxSslDir; external = $true; protected = $true }
        }
        services             = @{
            postgres      = @{
                containerName   = $pgContainer
                image           = $pg15Img
                networks        = @("db-net")
                networkAliases  = @{ "db-net" = "postgres" }
                ports           = @()
                mounts          = @(
                    @{ volumeKey = "pgdata"; target = "/var/lib/postgresql/data"; readOnly = $false },
                    @{ volumeKey = "postgres_init_roles"; target = "/docker-entrypoint-initdb.d/01-init-least-privilege-roles.sh"; readOnly = $true }
                )
                restartPolicy   = "unless-stopped"
                protected       = $true
                preserveExisting = $true
            }
            migrator      = @{
                containerName   = $migContainer
                repository      = $migRepo
                networks        = @("db-net")
                ports           = @()
                mounts          = @(
                    @{ volumeKey = "uploads"; target = "/app/uploads"; readOnly = $true },
                    @{ volumeKey = "backups_local_migrator"; target = "/app/backups/local"; readOnly = $false },
                    @{ volumeKey = "backups_nas"; target = "/app/backups/nas"; readOnly = $false }
                )
                restartPolicy   = "no"
                user            = "node"
                securityOpt     = @("no-new-privileges:true")
                capDrop         = @("ALL")
                environment     = @{ NODE_ENV = "production"; UPLOAD_DIR = "/app/uploads" }
                forbiddenEnvKeys = @("JWT_ACCESS_SECRET", "JWT_REFRESH_SECRET", "POSTGRES_USER", "POSTGRES_PASSWORD", "GMS_APP_PASSWORD", "GMS_RESTORE_PASSWORD")
            }
            backend       = @{
                containerName   = $beContainer
                repository      = $beRepo
                networks        = @("proxy-net", "db-net")
                networkAliases  = @{ "proxy-net" = "backend"; "db-net" = "backend" }
                ports           = @()
                mounts          = @(
                    @{ volumeKey = "uploads"; target = "/app/uploads"; readOnly = $false },
                    @{ volumeKey = "maintenance"; target = "/app/maintenance"; readOnly = $false },
                    @{ volumeKey = "backups_local_backend"; target = "/app/backups/local"; readOnly = $false },
                    @{ volumeKey = "audit_logs"; target = "/app/logs"; readOnly = $false },
                    @{ volumeKey = "backups_nas"; target = "/app/backups/nas"; readOnly = $true }
                )
                restartPolicy   = "unless-stopped"
                user            = "node"
                securityOpt     = @("no-new-privileges:true")
                capDrop         = @("ALL")
                resources       = @{ cpus = "1.0"; memory = "1024M"; memoryReservation = "256M" }
                logging         = @{ driver = "json-file"; maxSize = "10m"; maxFile = "5" }
                healthcheck     = @{
                    test           = @("CMD-SHELL", "node -e `"require('http').get('http://127.0.0.1:3001/api/health',(r)=>process.exit(r.statusCode===200?0:1)).on('error',()=>process.exit(1))`"")
                    intervalSec    = 2
                    timeoutSec     = 3
                    retries        = 15
                    startPeriodSec = 2
                }
                environment     = @{
                    PORT             = "3001"
                    NODE_ENV         = "production"
                    UPLOAD_DIR       = "/app/uploads"
                    LOCAL_BACKUP_DIR = "/app/backups/local"
                    OFFSITE_BACKUP_DIR = "/app/backups/nas"
                }
                forbiddenEnvKeys = @("POSTGRES_USER", "POSTGRES_PASSWORD", "GMS_OWNER_USER", "GMS_OWNER_PASSWORD", "GMS_RESTORE_USER", "GMS_RESTORE_PASSWORD")
            }
            frontend      = @{
                containerName  = $feContainer
                repository     = $feRepo
                networks       = @("proxy-net")
                networkAliases = @{ "proxy-net" = "frontend" }
                ports          = @()
                mounts         = @()
                restartPolicy  = "unless-stopped"
                securityOpt    = @("no-new-privileges:true")
                capDrop        = @("ALL")
                capAdd         = @("NET_BIND_SERVICE", "CHOWN", "SETUID", "SETGID")
                resources      = @{ cpus = "0.5"; memory = "512M" }
                logging        = @{ driver = "json-file"; maxSize = "10m"; maxFile = "5" }
                healthcheck    = @{
                    test           = @("CMD-SHELL", "wget -qO- http://127.0.0.1:80/ >/dev/null || exit 1")
                    intervalSec    = 2
                    timeoutSec     = 3
                    retries        = 10
                    startPeriodSec = 2
                }
            }
            "nginx-proxy" = @{
                containerName   = $ngContainer
                image           = $nginxImg
                networks        = @("proxy-net")
                networkAliases  = @{ "proxy-net" = "nginx-proxy" }
                ports           = @("${nginxPort}:80")
                mounts          = @(
                    @{ volumeKey = "nginx_main_conf"; target = "/etc/nginx/nginx.conf"; readOnly = $true },
                    @{ volumeKey = "nginx_http_conf"; target = "/etc/nginx/conf.d"; readOnly = $true },
                    @{ volumeKey = "nginx_ssl"; target = "/etc/nginx/ssl"; readOnly = $true }
                )
                restartPolicy   = "unless-stopped"
                preserveExisting = $true
                securityOpt     = @("no-new-privileges:true")
                capDrop         = @("ALL")
                capAdd          = @("NET_BIND_SERVICE", "CHOWN", "SETUID", "SETGID")
                resources       = @{ cpus = "0.5"; memory = "256M" }
                logging         = @{ driver = "json-file"; maxSize = "10m"; maxFile = "5" }
                healthcheck     = @{
                    test           = @("CMD-SHELL", "wget -qO- http://127.0.0.1:80/health >/dev/null || exit 1")
                    intervalSec    = 5
                    timeoutSec     = 5
                    retries        = 10
                    startPeriodSec = 5
                }
            }
        }
    }
    [System.IO.File]::WriteAllText($specPath, ($specObj | ConvertTo-Json -Depth 8), [System.Text.UTF8Encoding]::new($false))
    $specSha = Get-GmsFileSha256Safe -FilePath $specPath

    # Seed incident maintenance markers + FAILED runtime ledger + PREPARED recovery ledger
    $durableOpId = "29f12bc441d245da979fa5105ef71cfd"
    [System.IO.File]::WriteAllText((Join-Path $maintDir "active"), "MAINTENANCE_ACTIVE_INCIDENT", [System.Text.UTF8Encoding]::new($false))
    [System.IO.File]::WriteAllText((Join-Path $stateRoot "maintenance.flag"), "MAINTENANCE_ACTIVE_INCIDENT", [System.Text.UTF8Encoding]::new($false))

    $failedLedger = [ordered]@{
        schemaVersion        = "1.0.0"
        operationId          = $durableOpId
        operation            = "Deploy"
        phase                = "FAILED"
        previousReleaseSha   = $prevTag
        targetReleaseTag     = "637fe0251430ee40a056cf7dc3f00078c71a4c40"
        runtimeMode          = "DockerCli"
        previousDigests      = @{ backend = $prevBeDig; frontend = $prevFeDig; migrator = $prevMigDig }
        runtimeSpecPath      = $specPath
        runtimeSpecSha256    = $specSha
        rollbackManifestPath = $rbManifestPath
        rollbackManifestSha256 = $rbManifestSha
        mutationStarted      = $true
        migrationStarted     = $true
        dbInstallationUuid   = $installUuid
        updatedAtUtc         = (Get-Date).ToUniversalTime().ToString("o")
        notes                = "Simulated P0 incident: sed unmatched '/'"
    }
    [System.IO.File]::WriteAllText((Join-Path $maintDir "runtime-ledger.json"), ($failedLedger | ConvertTo-Json -Depth 6), [System.Text.UTF8Encoding]::new($false))
    $preparedRecState = [ordered]@{
        recoveryOperationId = $durableOpId
        backupId            = $bkpId
        status              = "PREPARED"
        dbRestoreExecuted   = $false
        updatedAtUtc        = (Get-Date).ToUniversalTime().ToString("o")
    }
    [System.IO.File]::WriteAllText((Join-Path $maintDir "recovery-state.json"), ($preparedRecState | ConvertTo-Json -Depth 4), [System.Text.UTF8Encoding]::new($false))

    $updateScript = Join-Path $ProjectRoot "scripts\Update-GMS.ps1"
    $restoreScript = Join-Path $ProjectRoot "scripts\gms-production-restore.ps1"
    # Provide explicit offline fixture release manifest matching IMMUTABLE_DIGEST_ONLY policy (v6.0.2 PG compat guard).
    $fixtureReleaseManifestPath = Join-Path $tempRoot "fixture_release_manifest.json"
    $fixtureReleaseManifest = [ordered]@{
        manifestType              = "PRODUCTION_RELEASE"
        deploymentReferencePolicy = "IMMUTABLE_DIGEST_ONLY"
        migrator                  = @{ repoDigest = $pgNewImg }
    }
    [System.IO.File]::WriteAllText($fixtureReleaseManifestPath, ($fixtureReleaseManifest | ConvertTo-Json -Depth 4), [System.Text.UTF8Encoding]::new($false))
    $pgCompatEnv = @{
        GMS_PG_COMPAT_HELPER_IMAGE    = $pgNewImg
        GMS_PG_COMPAT_HELPER_MANIFEST = $fixtureReleaseManifestPath
    }
    $baseUpdateArgs = @(
        '-Action', 'Recover',
        '-RuntimeMode', 'DockerCli',
        '-RuntimeSpecPath', $specPath,
        '-ComposeFile', 'docker-compose.localbackup.prod.yml',
        '-EnvFilePath', $envPath,
        '-ProjectName', $projName,
        '-StateRoot', $stateRoot
    )

    # --------------------------------------------------------------------------
    # Case 2: Missing Node.js before recovery -> rejected pre-mutation
    # --------------------------------------------------------------------------
    if ($IsWin) {
        $dockerDir = [System.IO.Path]::GetDirectoryName((Get-Command docker).Source)
        $psDir = [System.IO.Path]::GetDirectoryName($TargetPsExe)
        $pathNoNode = "$dockerDir$([System.IO.Path]::PathSeparator)$psDir"
    } else {
        # On Linux runners, docker/pwsh/node often share /usr/bin; isolate symlinks excluding node
        $binNoNodeDir = Join-Path $tempRoot "bin_no_node"
        New-Item -Path $binNoNodeDir -ItemType Directory -Force | Out-Null
        foreach ($toolName in @('docker', 'pwsh', 'sh', 'bash', 'env', 'dirname', 'basename', 'uname', 'cat', 'sleep', 'rm', 'mkdir')) {
            $cmdTool = Get-Command $toolName -ErrorAction SilentlyContinue
            if ($cmdTool -and $cmdTool.Source) {
                $linkDst = Join-Path $binNoNodeDir $toolName
                & ln -sf $cmdTool.Source $linkDst
            }
        }
        $pathNoNode = $binNoNodeDir
    }
    $resNoNode = Invoke-RecoveryChildPs -ScriptPath $updateScript -Arguments ($baseUpdateArgs + @('-AllowRecoveryAuthBootstrap', '-SmokeOperatorUser', $smokeUser, '-SmokeOperatorPassword', $smokePass)) -EnvironmentOverrides @{ PATH = $pathNoNode; SMOKE_ACCESS_TOKEN = '' }
    $recCheckA = Get-Content (Join-Path $maintDir "recovery-state.json") -Raw | ConvertFrom-Json
    $fwdCountA = (Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-e', "PGPASSWORD=$pgPass", $pgContainer, 'psql', '-t', '-A', '-U', $pgUser, '-d', $pgDb, '-c', "SELECT COUNT(*) FROM `"_prisma_migrations`" WHERE migration_name='20261216_broken_forward';") -TimeoutMs 10000).Stdout.Trim()
    $noNodeOutPlain = ConvertTo-PlainText ($resNoNode.Stdout + " " + $resNoNode.Stderr)
    $okNoNode = ($resNoNode.ExitCode -ne 0 -and $noNodeOutPlain -match 'TOOLCHAIN FAILURE|Node\.js' -and $recCheckA.status -eq 'PREPARED' -and -not [bool]$recCheckA.dbRestoreExecuted -and $fwdCountA -eq '1')
    Record-CaseResult -Name "Case 2: Missing Node.js Blocked Pre-Mutation (0 Restores)" -Ok $okNoNode -Detail "Exit=$($resNoNode.ExitCode), recStatus=$($recCheckA.status), fwdMig=$fwdCountA" -DebugOutput ($resNoNode.Stdout + "`n" + $resNoNode.Stderr)

    # --------------------------------------------------------------------------
    # Case 3: Missing / Malformed / Expired Token + Wrong Operator Password
    # --------------------------------------------------------------------------
    $resMissingTok = Invoke-RecoveryChildPs -ScriptPath $updateScript -Arguments $baseUpdateArgs -EnvironmentOverrides @{ SMOKE_ACCESS_TOKEN = '' }
    $resBadShapeTok = Invoke-RecoveryChildPs -ScriptPath $updateScript -Arguments $baseUpdateArgs -EnvironmentOverrides @{ SMOKE_ACCESS_TOKEN = 'invalid.jwt' }
    $expPast = [DateTimeOffset]::UtcNow.AddMinutes(-5).ToUnixTimeSeconds()
    $resExpiredTok = Invoke-RecoveryChildPs -ScriptPath $updateScript -Arguments $baseUpdateArgs -EnvironmentOverrides @{ SMOKE_ACCESS_TOKEN = (New-FakeJwt -ExpEpoch $expPast) }
    $resWrongPass = Invoke-RecoveryChildPs -ScriptPath $updateScript -Arguments ($baseUpdateArgs + @('-AllowRecoveryAuthBootstrap', '-SmokeOperatorUser', $smokeUser, '-SmokeOperatorPassword', 'WrongPassword!123')) -EnvironmentOverrides @{ SMOKE_ACCESS_TOKEN = '' }
    $recCheckB = Get-Content (Join-Path $maintDir "recovery-state.json") -Raw | ConvertFrom-Json
    $fwdCountB = (Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-e', "PGPASSWORD=$pgPass", $pgContainer, 'psql', '-t', '-A', '-U', $pgUser, '-d', $pgDb, '-c', "SELECT COUNT(*) FROM `"_prisma_migrations`" WHERE migration_name='20261216_broken_forward';") -TimeoutMs 10000).Stdout.Trim()
    $wrongPassOutPlain = ConvertTo-PlainText ($resWrongPass.Stdout + " " + $resWrongPass.Stderr)
    $okAuthPrechecks = (
        $resMissingTok.ExitCode -ne 0 -and
        $resBadShapeTok.ExitCode -ne 0 -and
        $resExpiredTok.ExitCode -ne 0 -and
        $resWrongPass.ExitCode -ne 0 -and
        $wrongPassOutPlain -match 'Argon2 verification' -and
        $recCheckB.status -eq 'PREPARED' -and
        -not [bool]$recCheckB.dbRestoreExecuted -and
        $fwdCountB -eq '1' -and
        (Test-Path (Join-Path $maintDir "active"))
    )
    Record-CaseResult -Name "Case 3: Missing/Invalid/Expired Token & Wrong Password Blocked Pre-Mutation" -Ok $okAuthPrechecks -Detail "Exits=[$($resMissingTok.ExitCode),$($resBadShapeTok.ExitCode),$($resExpiredTok.ExitCode),$($resWrongPass.ExitCode)], recStatus=$($recCheckB.status)" -DebugOutput ($resWrongPass.Stdout + "`n" + $resWrongPass.Stderr)

    # --------------------------------------------------------------------------
    # Case 4: Immutable Digest Mismatch Rejected Fail-Closed
    # --------------------------------------------------------------------------
    $wrongDig = "sha256:" + ("a" * 64)
    $resBadDig = Invoke-RecoveryChildPs -ScriptPath $updateScript -Arguments ($baseUpdateArgs + @('-PreviousBackendDigest', $wrongDig, '-AllowRecoveryAuthBootstrap', '-SmokeOperatorUser', $smokeUser, '-SmokeOperatorPassword', $smokePass)) -EnvironmentOverrides @{ SMOKE_ACCESS_TOKEN = '' }
    $badDigPlain = ConvertTo-PlainText ($resBadDig.Stdout + " " + $resBadDig.Stderr)
    $okBadDig = ($resBadDig.ExitCode -ne 0 -and $badDigPlain -match 'IMMUTABILITY|HARD STOP|mismatch' -and (Test-Path (Join-Path $maintDir "active")))
    Record-CaseResult -Name "Case 4: Immutable Previous Digest Mismatch Rejected Fail-Closed" -Ok $okBadDig -Detail "Exit=$($resBadDig.ExitCode)" -DebugOutput ($resBadDig.Stdout + "`n" + $resBadDig.Stderr)

    # --------------------------------------------------------------------------
    # Case 5: Full PG17->PG15 Restore + Image Switch + Failed Authenticated Smoke
    #   Verifies:
    #   - Empty Attachment table (0 rows) without attachment archive succeeds
    #   - Bad-signature future-exp JWT fails at smoke after image switch
    #   - Maintenance REMAINS ACTIVE & POST /api/auth/login returns 503 via Nginx
    #   - recovery-state.json becomes VERIFIED (dbRestoreExecuted=true)
    # --------------------------------------------------------------------------
    # Authorize GMS_RESTORE_ALLOWED='TRUE' explicitly for restore phase (Case 5), then verify auto-reset to 'FALSE'
    $rAuthRst = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-i', '-e', "PGPASSWORD=$pgPass", $pgContainer, 'psql', '-U', $pgUser, '-d', $pgDb, '-v', 'ON_ERROR_STOP=1') -StandardInput "UPDATE `"AppSetting`" SET value = 'TRUE' WHERE key = 'GMS_RESTORE_ALLOWED';" -TimeoutMs 10000 -RequireCompleteStandardInput
    if ($rAuthRst.ExitCode -ne 0) { throw "Failed setting GMS_RESTORE_ALLOWED=TRUE before Case 5: $($rAuthRst.Stderr)" }

    $expFuture = [DateTimeOffset]::UtcNow.AddMinutes(20).ToUnixTimeSeconds()
    $badSigValidShapeJwt = New-FakeJwt -ExpEpoch $expFuture -Role 'SECURITY' -Sig 'forged_sig_should_401'
    $resFailSmoke = Invoke-RecoveryChildPs -ScriptPath $updateScript -Arguments ($baseUpdateArgs + @('-SmokeAccessToken', $badSigValidShapeJwt)) -EnvironmentOverrides $pgCompatEnv
    $failSmokeOut = $resFailSmoke.Stdout + "`n" + $resFailSmoke.Stderr

    $recAfterFail = Get-Content (Join-Path $maintDir "recovery-state.json") -Raw | ConvertFrom-Json
    $ledAfterFail = Get-Content (Join-Path $maintDir "runtime-ledger.json") -Raw | ConvertFrom-Json
    $fwdCountAfterRestore = (Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-e', "PGPASSWORD=$pgPass", $pgContainer, 'psql', '-t', '-A', '-U', $pgUser, '-d', $pgDb, '-c', "SELECT COUNT(*) FROM `"_prisma_migrations`" WHERE migration_name='20261216_broken_forward';") -TimeoutMs 10000).Stdout.Trim()
    $txCountAfterRestore = (Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-e', "PGPASSWORD=$pgPass", $pgContainer, 'psql', '-t', '-A', '-U', $pgUser, '-d', $pgDb, '-c', 'SELECT COUNT(*) FROM "Transaction";') -TimeoutMs 10000).Stdout.Trim()
    $rstFlagAfterRestore = (Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-e', "PGPASSWORD=$pgPass", $pgContainer, 'psql', '-t', '-A', '-U', $pgUser, '-d', $pgDb, '-c', "SELECT value FROM `"AppSetting`" WHERE key='GMS_RESTORE_ALLOWED';") -TimeoutMs 10000).Stdout.Trim()

    # Verify operational POST /api/auth/login through Nginx returns 503 MAINTENANCE_MODE (PS 5.1 & PS 7 compatible)!
    [int]$opLoginCode = 0
    [string]$opLoginBody = ''
    try {
        $reqBody = "{`"identifier`":`"$smokeUser`",`"password`":`"$smokePass`"}"
        if ($PSVersionTable.PSVersion.Major -ge 6) {
            $wr = Invoke-WebRequest -Uri "http://127.0.0.1:${nginxPort}/api/auth/login" -Method POST -Body $reqBody -ContentType "application/json" -UseBasicParsing -SkipHttpErrorCheck -TimeoutSec 5
            $opLoginCode = [int]$wr.StatusCode
            $opLoginBody = [string]$wr.Content
        } else {
            [void](Invoke-WebRequest -Uri "http://127.0.0.1:${nginxPort}/api/auth/login" -Method POST -Body $reqBody -ContentType "application/json" -UseBasicParsing -TimeoutSec 5)
        }
    } catch {
        $resp = if ($_.Exception.PSObject.Properties['Response']) { $_.Exception.Response } else { $null }
        if ($resp) {
            $opLoginCode = [int]$resp.StatusCode
            if ($resp.PSObject.Methods['GetResponseStream']) {
                $sr = New-Object System.IO.StreamReader($resp.GetResponseStream())
                $opLoginBody = $sr.ReadToEnd()
                $sr.Close()
            }
        }
    }

    $okStep5 = (
        $resFailSmoke.ExitCode -eq 2 -and
        $recAfterFail.status -eq 'VERIFIED' -and
        [bool]$recAfterFail.dbRestoreExecuted -eq $true -and
        $recAfterFail.recoveryOperationId -eq $durableOpId -and
        [bool]$ledAfterFail.checkpoints.dbRestoreVerified -eq $true -and
        [bool]$ledAfterFail.checkpoints.imageSwitchCompleted -eq $true -and
        -not [bool]$ledAfterFail.checkpoints.smokeVerified -and
        $fwdCountAfterRestore -eq '0' -and
        $txCountAfterRestore -eq '545' -and
        $rstFlagAfterRestore -eq 'FALSE' -and
        (Test-Path (Join-Path $maintDir "active")) -and
        $opLoginCode -eq 503 -and
        $opLoginBody -match 'MAINTENANCE_MODE'
    )
    Record-CaseResult -Name "Case 5: PG17->15 Restore (0 Att) + Failed Smoke Retains Maintenance & Login 503" -Ok $okStep5 -Detail "Exit=$($resFailSmoke.ExitCode), rec=$($recAfterFail.status), tx=$txCountAfterRestore, fwd=$fwdCountAfterRestore, rst=$rstFlagAfterRestore, opLogin=$opLoginCode" -DebugOutput $failSmokeOut

    # --------------------------------------------------------------------------
    # Case 6: Duplicate Restore Prevention (New OperationId & Ambiguous States)
    # --------------------------------------------------------------------------
    $newOpId = "99999999999999999999999999999999"
    $resDupNewOp = Invoke-RecoveryChildPs -ScriptPath $restoreScript -Arguments @('-ManifestPath', $rbManifestPath, '-LiveContainer', $pgContainer, '-LiveDbName', $pgDb, '-PgUser', $pgUser, '-PgPass', $pgPass, '-ExpectedEnvironmentId', "GMS-P0-TEST-$runTag", '-RecoveryOperationId', $newOpId, '-Force', '-PreserveMaintenanceFlag', '-ManagedByOrchestrator', '-MaintenanceDir', $maintDir, '-UploadsDirectory', $uploadsDir, '-LogDirectory', $logsDir, '-ExpectedInstallationUuid', $installUuid) -EnvironmentOverrides @{ BACKUP_SIGNATURE_SECRET = $bkpSigSecret; GMS_ISOLATED_DRILL_ENVIRONMENT = '' }
    $dupBlocked = ($resDupNewOp.ExitCode -ne 0 -and (ConvertTo-PlainText ($resDupNewOp.Stdout + " " + $resDupNewOp.Stderr)) -match 'Duplicate database restore rejected')

    # Ambiguous RESTORING / RESTORED states must reject fail-closed in Recover orchestrator
    $recRawOrig = Get-Content (Join-Path $maintDir "recovery-state.json") -Raw
    $ambigRestoringOk = $false
    $ambigRestoredOk = $false
    try {
        [System.IO.File]::WriteAllText((Join-Path $maintDir "recovery-state.json"), ($recRawOrig -replace '"VERIFIED"', '"RESTORING"'), [System.Text.UTF8Encoding]::new($false))
        $rAmb1 = Invoke-RecoveryChildPs -ScriptPath $updateScript -Arguments ($baseUpdateArgs + @('-AllowRecoveryAuthBootstrap', '-SmokeOperatorUser', $smokeUser, '-SmokeOperatorPassword', $smokePass))
        $ambigRestoringOk = ($rAmb1.ExitCode -ne 0 -and (ConvertTo-PlainText ($rAmb1.Stdout + " " + $rAmb1.Stderr)) -match 'ambiguous/unverified state \[RESTORING\]')

        [System.IO.File]::WriteAllText((Join-Path $maintDir "recovery-state.json"), ($recRawOrig -replace '"VERIFIED"', '"RESTORED"'), [System.Text.UTF8Encoding]::new($false))
        $rAmb2 = Invoke-RecoveryChildPs -ScriptPath $updateScript -Arguments ($baseUpdateArgs + @('-AllowRecoveryAuthBootstrap', '-SmokeOperatorUser', $smokeUser, '-SmokeOperatorPassword', $smokePass))
        $ambigRestoredOk = ($rAmb2.ExitCode -ne 0 -and (ConvertTo-PlainText ($rAmb2.Stdout + " " + $rAmb2.Stderr)) -match 'ambiguous/unverified state \[RESTORED\]')
    } finally {
        [System.IO.File]::WriteAllText((Join-Path $maintDir "recovery-state.json"), $recRawOrig, [System.Text.UTF8Encoding]::new($false))
    }
    Record-CaseResult -Name "Case 6: New OperationId & Ambiguous RESTORING/RESTORED Blocked Fail-Closed" -Ok ($dupBlocked -and $ambigRestoringOk -and $ambigRestoredOk) -Detail "dupNewOp=$dupBlocked, restoring=$ambigRestoringOk, restored=$ambigRestoredOk" -DebugOutput ($resDupNewOp.Stdout + "`n" + $resDupNewOp.Stderr)

    # --------------------------------------------------------------------------
    # Case 7: Verification-Only Resume with Authorized Recovery Auth Bootstrap
    #   Proves:
    #   - 0 additional DB restores (canary ActivityLog row survives intact!)
    #   - Isolated 8050dc6 auth bootstrap logs in with SECURITY role
    #   - Strict smoke passes 100%, GMS_RESTORE_ALLOWED=FALSE, maintenance cleared
    #   - Secrets/passwords/tokens strictly redacted in logs
    # --------------------------------------------------------------------------
    $canaryId = "canary-no-second-restore-$runTag"
    $rCanary = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-i', '-e', "PGPASSWORD=$pgPass", $pgContainer, 'psql', '-U', $pgUser, '-d', $pgDb, '-v', 'ON_ERROR_STOP=1') -StandardInput "INSERT INTO `"ActivityLog`" (id, `"userId`", action) VALUES ('$canaryId', 'u-smoke-01', 'NO_SECOND_RESTORE_CANARY');" -TimeoutMs 10000 -RequireCompleteStandardInput
    if ($rCanary.ExitCode -ne 0) { throw "Failed writing canary row: $($rCanary.Stderr)" }

    $resResume = Invoke-RecoveryChildPs -ScriptPath $updateScript -Arguments ($baseUpdateArgs + @('-AllowRecoveryAuthBootstrap', '-SmokeOperatorUser', $smokeUser, '-SmokeOperatorPassword', $smokePass)) -EnvironmentOverrides @{ SMOKE_ACCESS_TOKEN = '' }
    $resumeLog = $resResume.Stdout + "`n" + $resResume.Stderr

    $canaryStillThere = (Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-e', "PGPASSWORD=$pgPass", $pgContainer, 'psql', '-t', '-A', '-U', $pgUser, '-d', $pgDb, '-c', "SELECT COUNT(*) FROM `"ActivityLog`" WHERE id='$canaryId';") -TimeoutMs 10000).Stdout.Trim()
    $rstAfterResume = (Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-e', "PGPASSWORD=$pgPass", $pgContainer, 'psql', '-t', '-A', '-U', $pgUser, '-d', $pgDb, '-c', "SELECT value FROM `"AppSetting`" WHERE key='GMS_RESTORE_ALLOWED';") -TimeoutMs 10000).Stdout.Trim()
    $ledFinal = Get-Content (Join-Path $maintDir "runtime-ledger.json") -Raw | ConvertFrom-Json
    $recArchivedPath = Join-Path $maintDir "recovery-state.${durableOpId}.completed.json"
    $secretLeaked = ($resumeLog.Contains($smokePass) -or $resumeLog.Contains($pgPass) -or $resumeLog.Contains($jwtSecret))

    $okResume = (
        $resResume.ExitCode -eq 0 -and
        $resumeLog -match 'VERIFICATION_ONLY_RESUME' -and
        $resumeLog -match 'Official isolated 8050dc6 login succeeded' -and
        $canaryStillThere -eq '1' -and
        $rstAfterResume -eq 'FALSE' -and
        $ledFinal.phase -eq 'ROLLBACK_COMPLETED' -and
        (-not [bool]$ledFinal.migrationStarted) -and
        [bool]$ledFinal.checkpoints.dbRestoreVerified -and
        [bool]$ledFinal.checkpoints.imageSwitchCompleted -and
        [bool]$ledFinal.checkpoints.healthVerified -and
        [bool]$ledFinal.checkpoints.authBootstrapped -and
        [bool]$ledFinal.checkpoints.smokeVerified -and
        [bool]$ledFinal.checkpoints.completed -and
        -not (Test-Path (Join-Path $maintDir "active")) -and
        -not (Test-Path (Join-Path $stateRoot "maintenance.flag")) -and
        (Test-Path $recArchivedPath) -and
        (-not $secretLeaked)
    )
    Record-CaseResult -Name "Case 7: Verification-Only Resume + Isolated Auth Bootstrap + 0 Extra Restores" -Ok $okResume -Detail "Exit=$($resResume.ExitCode), canary=$canaryStillThere, phase=$($ledFinal.phase), archived=$(Test-Path $recArchivedPath), secretLeaked=$secretLeaked" -DebugOutput $resumeLog

    # --------------------------------------------------------------------------
    # Case 8: Nonempty Attachment Table WITHOUT Attachment Archive Must Fail Closed
    # --------------------------------------------------------------------------
    $attSrcSql = 'INSERT INTO "Attachment" (id, "transactionId") VALUES (''att-01'', ''tx-1'');'
    $rAttSrc = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-i', '-e', "PGPASSWORD=$pgPass", $srcPgContainer, 'psql', '-U', $pgUser, '-d', $pgDb, '-v', 'ON_ERROR_STOP=1') -StandardInput $attSrcSql -TimeoutMs 10000 -RequireCompleteStandardInput
    if ($rAttSrc.ExitCode -ne 0) { throw "Failed inserting non-empty attachment in PG17 source: $($rAttSrc.Stderr)" }

    $attDumpName = "gms_p0_att_fail_$runTag.dump"
    $hostAttDump = Join-Path $backupsDir $attDumpName
    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-e', "PGPASSWORD=$pgPass", $srcPgContainer, 'pg_dump', '--format=custom', '--no-owner', '--no-privileges', '-U', $pgUser, '-d', $pgDb, '-f', "/tmp/$attDumpName") -TimeoutMs 60000)
    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('cp', "${srcPgContainer}:/tmp/${attDumpName}", $hostAttDump) -TimeoutMs 20000)
    $attDumpSha = (Get-FileHash -LiteralPath $hostAttDump -Algorithm SHA256).Hash.ToLowerInvariant()
    $attBkpId = "BKP-ATT-$runTag"
    $attCreated = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
    $attHmacIn = "${attBkpId}|${attCreated}|${attDumpName}|${attDumpSha}|"
    $hmac2 = [System.Security.Cryptography.HMACSHA256]::new([System.Text.Encoding]::UTF8.GetBytes($bkpSigSecret))
    $attSig = ([BitConverter]::ToString($hmac2.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($attHmacIn))) -replace '-', '').ToLowerInvariant()
    $hmac2.Dispose()

    $attManifestPath = Join-Path $backupsDir "gms_att_fail_${runTag}_manifest.json"
    $attManifest = [ordered]@{
        manifestType      = "PRODUCTION_BACKUP"
        backupId          = $attBkpId
        environmentId     = "GMS-P0-TEST-$runTag"
        installationUuid  = $installUuid
        createdAt         = $attCreated
        database          = "gms"
        artifacts         = @{ dump = $attDumpName; attachmentsArchive = $null }
        checksums         = @{ dump = $attDumpSha; attachmentsArchive = "" }
        recordCounts      = @{ transactions = 545; users = 21; attachments = 1 }
        signature         = $attSig
    }
    [System.IO.File]::WriteAllText($attManifestPath, ($attManifest | ConvertTo-Json -Depth 6), [System.Text.UTF8Encoding]::new($false))
    $maintDirCase8 = Join-Path $tempRoot "maintenance_case8"
    New-Item -Path $maintDirCase8 -ItemType Directory -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $maintDirCase8 "active"), "MAINTENANCE_ACTIVE_ATT_FAIL", [System.Text.UTF8Encoding]::new($false))
    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-i', '-e', "PGPASSWORD=$pgPass", $pgContainer, 'psql', '-U', $pgUser, '-d', $pgDb, '-v', 'ON_ERROR_STOP=1') -StandardInput "UPDATE `"AppSetting`" SET value = 'TRUE' WHERE key = 'GMS_RESTORE_ALLOWED';" -TimeoutMs 10000 -RequireCompleteStandardInput)

    $resAttFail = Invoke-RecoveryChildPs -ScriptPath $restoreScript -Arguments @('-ManifestPath', $attManifestPath, '-LiveContainer', $pgContainer, '-LiveDbName', $pgDb, '-PgUser', $pgUser, '-PgPass', $pgPass, '-ExpectedEnvironmentId', "GMS-P0-TEST-$runTag", '-RecoveryOperationId', "attfailop$runTag", '-Force', '-PreserveMaintenanceFlag', '-ManagedByOrchestrator', '-MaintenanceDir', $maintDirCase8, '-UploadsDirectory', $uploadsDir, '-LogDirectory', $logsDir, '-ExpectedInstallationUuid', $installUuid) -EnvironmentOverrides @{ BACKUP_SIGNATURE_SECRET = $bkpSigSecret; GMS_ISOLATED_DRILL_ENVIRONMENT = ''; GMS_PG_COMPAT_HELPER_IMAGE = $pgNewImg; GMS_PG_COMPAT_HELPER_MANIFEST = $fixtureReleaseManifestPath }
    $attOut = $resAttFail.Stdout + "`n" + $resAttFail.Stderr
    $rstAfterAttFail = (Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-e', "PGPASSWORD=$pgPass", $pgContainer, 'psql', '-t', '-A', '-U', $pgUser, '-d', $pgDb, '-c', "SELECT value FROM `"AppSetting`" WHERE key='GMS_RESTORE_ALLOWED';") -TimeoutMs 10000).Stdout.Trim()
    $okAttFail = ($resAttFail.ExitCode -ne 0 -and $attOut -match 'Restored staging database contains \d+ Attachment records, but physical attachment archive is missing|Attachment record\(s\), but physical attachment archive is missing' -and (Test-Path (Join-Path $maintDirCase8 "active")) -and $rstAfterAttFail -eq 'FALSE')
    Record-CaseResult -Name "Case 8: Non-Empty Attachment Without Archive Fails Closed + Keeps Maintenance" -Ok $okAttFail -Detail "Exit=$($resAttFail.ExitCode), maintActive=$(Test-Path (Join-Path $maintDirCase8 'active')), rst=$rstAfterAttFail" -DebugOutput $attOut
}
finally {
    Write-Host "`nCleaning up ephemeral P0 test containers, networks, and volumes..." -ForegroundColor DarkGray
    foreach ($c in @($regContainer, $srcPgContainer, $pgContainer, $ngContainer, $beContainer, $feContainer, $migContainer)) {
        [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('rm', '-f', '-v', $c) -TimeoutMs 15000)
    }
    foreach ($n in @($dbNet, $proxyNet)) {
        [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('network', 'rm', $n) -TimeoutMs 10000)
    }
    foreach ($v in @($pgVol, $uploadsVol, $auditVol, $backupsVol, $nasVol)) {
        [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('volume', 'rm', '-f', $v) -TimeoutMs 10000)
    }
    foreach ($imgRef in $createdImageRefs) {
        [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('rmi', '-f', $imgRef) -TimeoutMs 10000)
    }
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

$evidenceOut = Join-Path $ArtifactsDir "p0-recovery-auth-and-resume-evidence.json"
$summaryObj = [ordered]@{
    suite       = "GMS-P0-Auth-Bootstrap-And-Resume-Regression"
    timestamp   = (Get-Date).ToUniversalTime().ToString("o")
    hostShell   = $PSVersionTable.PSVersion.ToString()
    targetShell = $TargetPsExe
    status      = if ($script:Failed -eq 0 -and $script:Total -ge 8) { "PASSED" } else { "FAILED" }
    summary     = [ordered]@{
        total  = $script:Total
        passed = $script:Passed
        failed = $script:Failed
    }
    cases       = $script:Results
}
[System.IO.File]::WriteAllText($evidenceOut, ($summaryObj | ConvertTo-Json -Depth 6), [System.Text.UTF8Encoding]::new($false))

Write-Host "`n==============================================================================" -ForegroundColor Cyan
Write-Host "P0 Auth Bootstrap & Resume Suite: Total=$($script:Total), Passed=$($script:Passed), Failed=$($script:Failed)" -ForegroundColor $(if ($script:Failed -eq 0) { "Green" } else { "Red" })
Write-Host "Evidence written to: $evidenceOut" -ForegroundColor Cyan
Write-Host "==============================================================================" -ForegroundColor Cyan

if ($script:Failed -gt 0 -or $script:Total -lt 8) {
    exit 1
}
exit 0
