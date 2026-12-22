#Requires -Version 5.1
<#
.SYNOPSIS
    Complete isolated FMS-SKD 545/21/0 incident reproduction & official Update-GMS -Action Recover rehearsal,
    plus separate populated Attachment recovery verification.
#>
param(
    [Parameter(Mandatory = $false)]
    [string]$EvidencePath = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$rdBinDir = 'C:\Program Files\Rancher Desktop\resources\resources\win32\bin'
if (-not (Get-Command docker -ErrorAction SilentlyContinue) -and (Test-Path -LiteralPath $rdBinDir -PathType Container)) {
    $env:PATH = "$rdBinDir$([System.IO.Path]::PathSeparator)$env:PATH"
}

Import-Module (Join-Path $RepoRoot 'scripts\runtime\Gms.Runtime.Common.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $RepoRoot 'scripts\runtime\Gms.Runtime.DockerCli.psm1') -Force -DisableNameChecking

if ([string]::IsNullOrWhiteSpace($EvidencePath)) {
    $EvidencePath = Join-Path $RepoRoot 'artifacts\local-qualification\fms-skd-545-recovery-evidence.json'
}
$evDir = Split-Path -Parent $EvidencePath
if (-not (Test-Path -LiteralPath $evDir)) { New-Item -Path $evDir -ItemType Directory -Force | Out-Null }

$LegacySha = '8050dc63c1ac0396f872a5ed9632d64198ecb0cc'
$BeImg8050 = "ghcr.io/rahmatauliya10/gms-backend@sha256:58a3321922a98c12f9e49604e4e04f5e3f45d94dde815e2f78d533b6d307f66c"
$FeImg8050 = "ghcr.io/rahmatauliya10/gms-frontend@sha256:da4f6964a9b59782008425bd343d4ce2201c071003187b0c19304d0cf2afd525"
$MigImg8050 = "ghcr.io/rahmatauliya10/gms-backend-migrator@sha256:8f94daa9e591edd2a49063320830cc777ca633871a6baf7ea63b63238a1415cb"
$Pg15Img = 'postgres@sha256:d8b7ec839863b06e7767043b78fe457abac4a467d515669f33db72fa6a232f0d'
$Pg17Img = 'postgres@sha256:526f86d93c6ea08fd3f1fe5605650cacc781b2c6013169a0ad8f42c7d3d84f32'
$NginxImg = 'nginx@sha256:97d490c12ba55b4946b01546d1c3ed324e8d41ab1c9fcb2a616aa470620e5b46'

if ($env:COMPUTERNAME -ne 'PLANT03') { throw "Host must be PLANT03" }
if (-not [string]::IsNullOrWhiteSpace($env:DOCKER_HOST) -or -not [string]::IsNullOrWhiteSpace($env:DOCKER_CONTEXT)) {
    throw "DOCKER_HOST/DOCKER_CONTEXT override not allowed."
}
foreach ($img in @($BeImg8050, $FeImg8050, $MigImg8050, $Pg15Img, $Pg17Img, $NginxImg)) {
    $ins = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('image', 'inspect', '--format', '{{.Id}}', $img) -TimeoutMs 15000
    if ($ins.ExitCode -ne 0 -or $ins.Stdout.Trim() -notmatch '^sha256:[a-f0-9]{64}$') {
        throw "Required approved digest missing locally: $img"
    }
}

function Get-FreeLoopbackPort {
    $l = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $l.Start(); $p = $l.LocalEndpoint.Port; $l.Stop()
    return [int]$p
}

function Wait-PgReady {
    param([string]$Container, [string]$User, [string]$Pass, [string]$Db)
    $c = 0
    for ($i = 0; $i -lt 60; $i++) {
        $r = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-e', "PGPASSWORD=$Pass", $Container, 'psql', '-h', '127.0.0.1', '-U', $User, '-d', $Db, '-t', '-A', '-c', 'SELECT 1;') -TimeoutMs 5000
        if ($r.ExitCode -eq 0 -and $r.Stdout.Trim() -eq '1') {
            $c++; if ($c -ge 2) { return }
        } else { $c = 0 }
        Start-Sleep -Seconds 1
    }
    throw "PG container $Container not ready"
}

function Invoke-PgSql {
    param([string]$Container, [string]$User, [string]$Pass, [string]$Db, [string]$Sql)
    $r = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-i', '-e', "PGPASSWORD=$Pass", $Container, 'psql', '-h', '127.0.0.1', '-U', $User, '-d', $Db, '-v', 'ON_ERROR_STOP=1', '-t', '-A') -StandardInput ($Sql + "`n") -TimeoutMs 60000 -RequireCompleteStandardInput
    if ($r.ExitCode -ne 0) { throw "SQL failed on $Container/$Db`: $($r.Stderr)`n$($r.Stdout)" }
    return $r.Stdout.Trim()
}

$RunId = [Guid]::NewGuid().ToString('N').Substring(0, 8)
$Proj = "gms545_$RunId"
$DrillDb = "gms_drill_545_$RunId"
$EnvId = "GMS-DRILL-545-$RunId"
$InstallUuid = "54500000-0000-4000-8000-0000$RunId"
$OpId = "op-545-inc-$RunId"
$LegacyRecoveryOpId = "legacy-prep-$RunId"
$BackupId = "BKP-545-$RunId"
$HttpPort = Get-FreeLoopbackPort
$WorkDir = Join-Path ([System.IO.Path]::GetTempPath()) "gms-545-rehearsal-$RunId"
$utf8NoBom = [System.Text.UTF8Encoding]::new($false)

$PgContainer = "${Proj}-postgres"
$Pg17Container = "${Proj}-src-pg17"
$NgContainer = "${Proj}-nginx"
$FeContainer = "${Proj}-frontend"
$BeContainer = "${Proj}-backend"
$MigContainer = "${Proj}-migrator"

$DbNet = "${Proj}_db-net"
$ProxyNet = "${Proj}_proxy-net"
$PgVol = "${Proj}_pgdata"
$AuditVol = "${Proj}_audit_logs"
$UploadsVol = "${Proj}_uploads"
$BkpBeVol = "${Proj}_backups_local"
$NasVol = "${Proj}_backups_nas"

$PgUser = 'postgres'
$PgPass = "PgSuper_545_$RunId"
$OwnerUser = 'gms_owner'; $OwnerPass = "Own_545_$RunId"
$AppUser = 'gms_app'; $AppPass = "App_545_$RunId"
$BkpUser = 'gms_backup'; $BkpPass = "Bkp_545_$RunId"
$RstUser = 'restore_operator'; $RstPass = "Rst_545_$RunId"
$JwtAcc = "JwtAcc_545_AtLeast32Chars_$RunId"
$JwtRef = "JwtRef_545_AtLeast32Chars_$RunId"
$BkpSecret = "BkpSig_545_AtLeast32Chars_$RunId"
$SecUser = 'sec_recovery'
$SecPass = "SecRecPass!_$RunId"

$Checks = [System.Collections.Generic.List[object]]::new()
function Add-Check {
    param([string]$Name, [bool]$Passed, [string]$Detail)
    $Checks.Add([PSCustomObject]@{ name = $Name; passed = $Passed; detail = $Detail })
    Write-Host ("  [{0}] {1} :: {2}" -f ($(if ($Passed) { 'PASS' } else { 'FAIL' })), $Name, $Detail)
    if (-not $Passed) { throw "Rehearsal assertion failed: $Name ($Detail)" }
}

try {
    Write-Host "==============================================================================" -ForegroundColor Cyan
    Write-Host " FMS-SKD 545/21/0 Incident Reproduction & Official Update-GMS Recover Rehearsal" -ForegroundColor Cyan
    Write-Host " RunId=$RunId | Proj=$Proj | Port=$HttpPort" -ForegroundColor Cyan
    Write-Host "==============================================================================" -ForegroundColor Cyan

    $maintDir = Join-Path $WorkDir 'maintenance'
    $bkpLocalDir = Join-Path $WorkDir 'backups\local'
    $uploadsDir = Join-Path $WorkDir 'uploads'
    $logsDir = Join-Path $WorkDir 'artifacts\logs'
    $ngDir = Join-Path $WorkDir 'nginx'
    $ngConfDir = Join-Path $ngDir 'conf.d'
    $ngSslDir = Join-Path $ngDir 'ssl'
    $pgInitDir = Join-Path $WorkDir 'postgres-init'
    foreach ($d in @($WorkDir, $maintDir, $bkpLocalDir, $uploadsDir, $logsDir, $ngDir, $ngConfDir, $ngSslDir, $pgInitDir)) {
        New-Item -Path $d -ItemType Directory -Force | Out-Null
    }

    $pgInitScript = Join-Path $pgInitDir '01-init-least-privilege-roles.sh'
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'deploy\postgres\01-init-least-privilege-roles.sh') -Destination $pgInitScript -Force

    # Nginx config mirroring FMS-SKD HTTP gateway
    $ngMain = @'
worker_processes 1;
events { worker_connections 1024; }
http {
  include /etc/nginx/mime.types;
  default_type application/octet-stream;
  sendfile on;
  include /etc/nginx/conf.d/*.conf;
}
'@
    $ngVhost = @'
server {
  listen 80 default_server;
  server_name _;
  resolver 127.0.0.11 valid=5s ipv6=off;
  location = /health {
    default_type text/plain;
    return 200 'healthy';
  }
  location = /api {
    return 301 /api/;
  }
  location /api/ {
    set $be http://backend:3001;
    proxy_pass $be;
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
  }
  location / {
    set $fe http://frontend:80;
    proxy_pass $fe;
    proxy_set_header Host $host;
  }
}
'@
    $ngMainFile = Join-Path $ngDir 'nginx.conf'
    [IO.File]::WriteAllText($ngMainFile, ($ngMain -replace "`r`n", "`n"), $utf8NoBom)
    [IO.File]::WriteAllText((Join-Path $ngConfDir 'default.conf'), ($ngVhost -replace "`r`n", "`n"), $utf8NoBom)

    # Create networks + volumes
    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('network', 'create', '--driver', 'bridge', '--internal', '--label', "com.gms.test.run=$RunId", $DbNet) -TimeoutMs 15000)
    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('network', 'create', '--driver', 'bridge', '--label', "com.gms.test.run=$RunId", $ProxyNet) -TimeoutMs 15000)
    foreach ($v in @($PgVol, $AuditVol, $UploadsVol, $BkpBeVol, $NasVol)) {
        [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('volume', 'create', '--label', "com.gms.test.run=$RunId", $v) -TimeoutMs 15000)
    }

    # .env matching runtime spec
    $envPath = Join-Path $WorkDir 'staging.env'
    [IO.File]::WriteAllText($envPath, @"
NODE_ENV=production
PORT=3001
POSTGRES_USER=$PgUser
POSTGRES_PASSWORD=$PgPass
POSTGRES_DB=$DrillDb
GMS_APP_USER=$AppUser
GMS_APP_PASSWORD=$AppPass
GMS_OWNER_USER=$OwnerUser
GMS_OWNER_PASSWORD=$OwnerPass
GMS_BACKUP_USER=$BkpUser
GMS_BACKUP_PASSWORD=$BkpPass
GMS_RESTORE_USER=$RstUser
GMS_RESTORE_PASSWORD=$RstPass
JWT_ACCESS_SECRET=$JwtAcc
JWT_REFRESH_SECRET=$JwtRef
BACKUP_SIGNATURE_SECRET=$BkpSecret
CORS_ORIGIN=http://127.0.0.1:${HttpPort}
UPLOAD_DIR=/app/uploads
LOCAL_BACKUP_DIR=/app/backups/local
OFFSITE_BACKUP_DIR=/app/backups/nas
GMS_RELEASE_COMMIT_SHA=$LegacySha
"@, $utf8NoBom)

    # RuntimeSpec derived from gms-localbackup.runtime.json
    $specPath = Join-Path $WorkDir 'gms-545.runtime.json'
    $specObj = [ordered]@{
        schemaVersion        = '1.0.0'
        environmentId        = $EnvId
        projectName          = $Proj
        composeFileReference = (Join-Path $RepoRoot 'docker-compose.localbackup.prod.yml')
        stateRoot            = $WorkDir
        runtimeDirectory     = $WorkDir
        envFile              = $envPath
        gateway              = [ordered]@{
            mode                     = 'nginx-proxy-existing-http-8080'
            httpPort                 = $HttpPort
            httpsPort                = 443
            requireNginx             = $true
            preserveExistingNginx    = $true
            internalBackendPort      = 3001
            exposeBackendPortToHost  = $false
            exposePostgresPortToHost = $false
        }
        networks             = [ordered]@{
            'db-net'    = [ordered]@{ name = $DbNet; driver = 'bridge'; internal = $true }
            'proxy-net' = [ordered]@{ name = $ProxyNet; driver = 'bridge'; internal = $false }
        }
        volumes              = [ordered]@{
            pgdata                 = [ordered]@{ type = 'volume'; source = $PgVol; external = $true; protected = $true }
            postgres_init_roles    = [ordered]@{ type = 'bind'; source = $pgInitScript; external = $true; protected = $true }
            audit_logs             = [ordered]@{ type = 'volume'; source = $AuditVol; external = $true; protected = $true }
            uploads                = [ordered]@{ type = 'volume'; source = $UploadsVol; external = $true; protected = $true }
            maintenance            = [ordered]@{ type = 'bind'; source = $maintDir; external = $true; protected = $true }
            backups_local_backend  = [ordered]@{ type = 'volume'; source = $BkpBeVol; external = $true; protected = $true }
            backups_local_migrator = [ordered]@{ type = 'bind'; source = $bkpLocalDir; external = $true; protected = $true }
            backups_nas            = [ordered]@{ type = 'volume'; source = $NasVol; external = $true; protected = $true }
            nginx_main_conf        = [ordered]@{ type = 'bind'; source = $ngMainFile; external = $true; protected = $true }
            nginx_http_conf        = [ordered]@{ type = 'bind'; source = $ngConfDir; external = $true; protected = $true }
            nginx_ssl              = [ordered]@{ type = 'bind'; source = $ngSslDir; external = $true; protected = $true }
        }
        services             = [ordered]@{
            postgres      = [ordered]@{
                containerName    = $PgContainer
                image            = $Pg15Img
                networks         = @('db-net')
                networkAliases   = [ordered]@{ 'db-net' = 'postgres' }
                ports            = @()
                mounts           = @(
                    @{ volumeKey = 'pgdata'; target = '/var/lib/postgresql/data'; readOnly = $false },
                    @{ volumeKey = 'postgres_init_roles'; target = '/docker-entrypoint-initdb.d/01-init-least-privilege-roles.sh'; readOnly = $true }
                )
                restartPolicy    = 'unless-stopped'
                protected        = $true
                preserveExisting = $true
            }
            migrator      = [ordered]@{
                containerName    = $MigContainer
                repository       = 'ghcr.io/rahmatauliya10/gms-backend-migrator'
                networks         = @('db-net')
                ports            = @()
                mounts           = @(
                    @{ volumeKey = 'uploads'; target = '/app/uploads'; readOnly = $true },
                    @{ volumeKey = 'backups_local_migrator'; target = '/app/backups/local'; readOnly = $false },
                    @{ volumeKey = 'backups_nas'; target = '/app/backups/nas'; readOnly = $false }
                )
                restartPolicy    = 'no'
                user             = 'node'
                securityOpt      = @('no-new-privileges:true')
                capDrop          = @('ALL')
                environment      = @{ NODE_ENV = 'production'; UPLOAD_DIR = '/app/uploads'; LOCAL_BACKUP_DIR = '/app/backups/local'; OFFSITE_BACKUP_DIR = '/app/backups/nas' }
                forbiddenEnvKeys = @('JWT_ACCESS_SECRET', 'JWT_REFRESH_SECRET', 'POSTGRES_USER', 'POSTGRES_PASSWORD', 'GMS_APP_PASSWORD', 'GMS_RESTORE_PASSWORD')
            }
            backend       = [ordered]@{
                containerName  = $BeContainer
                repository     = 'ghcr.io/rahmatauliya10/gms-backend'
                networks       = @('proxy-net', 'db-net')
                networkAliases = [ordered]@{ 'proxy-net' = 'backend'; 'db-net' = 'backend' }
                ports          = @()
                mounts         = @(
                    @{ volumeKey = 'uploads'; target = '/app/uploads'; readOnly = $false },
                    @{ volumeKey = 'maintenance'; target = '/app/maintenance'; readOnly = $false },
                    @{ volumeKey = 'backups_local_backend'; target = '/app/backups/local'; readOnly = $false },
                    @{ volumeKey = 'audit_logs'; target = '/app/logs'; readOnly = $false },
                    @{ volumeKey = 'backups_nas'; target = '/app/backups/nas'; readOnly = $true }
                )
                restartPolicy  = 'no'
                user           = 'node'
                securityOpt    = @('no-new-privileges:true')
                capDrop        = @('ALL')
                resources      = @{ cpus = '1.0'; memory = '1024M' }
                healthcheck    = @{ test = @('CMD-SHELL', "node -e `"require('http').get('http://127.0.0.1:3001/api/health/liveness',r=>process.exit(r.statusCode===200?0:1)).on('error',()=>process.exit(1))`""); intervalSec = 5; timeoutSec = 5; retries = 20; startPeriodSec = 10 }
                logging        = @{ driver = 'json-file'; maxSize = '10m'; maxFile = '5' }
                environment    = @{ NODE_ENV = 'production'; PORT = '3001'; UPLOAD_DIR = '/app/uploads'; LOCAL_BACKUP_DIR = '/app/backups/local'; OFFSITE_BACKUP_DIR = '/app/backups/nas' }
            }
            frontend      = [ordered]@{
                containerName  = $FeContainer
                repository     = 'ghcr.io/rahmatauliya10/gms-frontend'
                networks       = @('proxy-net')
                networkAliases = [ordered]@{ 'proxy-net' = 'frontend' }
                ports          = @()
                mounts         = @()
                restartPolicy  = 'no'
                securityOpt    = @('no-new-privileges:true')
                capDrop        = @('ALL')
                capAdd         = @('NET_BIND_SERVICE', 'CHOWN', 'SETUID', 'SETGID')
                resources      = @{ cpus = '0.5'; memory = '256M' }
                healthcheck    = @{ test = @('CMD-SHELL', "wget -qO- http://127.0.0.1:80/ >/dev/null || exit 1"); intervalSec = 5; timeoutSec = 3; retries = 10; startPeriodSec = 5 }
                logging        = @{ driver = 'json-file'; maxSize = '10m'; maxFile = '5' }
            }
            'nginx-proxy' = [ordered]@{
                containerName    = $NgContainer
                image            = $NginxImg
                networks         = @('proxy-net')
                networkAliases   = [ordered]@{ 'proxy-net' = 'nginx-proxy' }
                ports            = @("127.0.0.1:${HttpPort}:80")
                mounts           = @(
                    @{ volumeKey = 'nginx_main_conf'; target = '/etc/nginx/nginx.conf'; readOnly = $true },
                    @{ volumeKey = 'nginx_http_conf'; target = '/etc/nginx/conf.d'; readOnly = $true },
                    @{ volumeKey = 'nginx_ssl'; target = '/etc/nginx/ssl'; readOnly = $true }
                )
                restartPolicy    = 'unless-stopped'
                preserveExisting = $true
                securityOpt      = @('no-new-privileges:true')
                capDrop          = @('ALL')
                capAdd           = @('NET_BIND_SERVICE', 'CHOWN', 'SETUID', 'SETGID')
                resources        = @{ cpus = '0.5'; memory = '256M' }
                healthcheck      = @{ test = @('CMD-SHELL', "wget -qO- http://127.0.0.1:80/health >/dev/null || exit 1"); intervalSec = 5; timeoutSec = 3; retries = 10; startPeriodSec = 5 }
                logging          = @{ driver = 'json-file'; maxSize = '10m'; maxFile = '5' }
            }
        }
    }
    [IO.File]::WriteAllText($specPath, ($specObj | ConvertTo-Json -Depth 10), $utf8NoBom)
    $specSha = (Get-FileHash -LiteralPath $specPath -Algorithm SHA256).Hash.ToLowerInvariant()

    # Start PG15 Live + PG17 Source (isolated)
    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @(
        'run', '-d', '--pull=never', '--restart=no', '--name', $Pg17Container, '--network', $DbNet,
        '--label', "com.gms.test.run=$RunId",
        '-e', "POSTGRES_USER=$PgUser", '-e', "POSTGRES_PASSWORD=$PgPass", '-e', "POSTGRES_DB=$DrillDb",
        $Pg17Img
    ) -TimeoutMs 30000)

    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @(
        'run', '-d', '--pull=never', '--restart=no', '--name', $PgContainer, '--network', $DbNet, '--network-alias', 'postgres',
        '-v', "${PgVol}:/var/lib/postgresql/data",
        '-v', "${pgInitScript}:/docker-entrypoint-initdb.d/01-init-least-privilege-roles.sh:ro",
        '--label', 'com.gms.managed=true', '--label', "com.gms.project=$Proj", '--label', 'com.gms.service=postgres', '--label', "com.gms.test.run=$RunId",
        '-e', "POSTGRES_USER=$PgUser", '-e', "POSTGRES_PASSWORD=$PgPass", '-e', "POSTGRES_DB=$DrillDb",
        '-e', "GMS_APP_USER=$AppUser", '-e', "GMS_APP_PASSWORD=$AppPass",
        '-e', "GMS_OWNER_USER=$OwnerUser", '-e', "GMS_OWNER_PASSWORD=$OwnerPass",
        '-e', "GMS_BACKUP_USER=$BkpUser", '-e', "GMS_BACKUP_PASSWORD=$BkpPass",
        '-e', "GMS_RESTORE_USER=$RstUser", '-e', "GMS_RESTORE_PASSWORD=$RstPass",
        $Pg15Img
    ) -TimeoutMs 30000)

    Wait-PgReady -Container $Pg17Container -User $PgUser -Pass $PgPass -Db $DrillDb
    Wait-PgReady -Container $PgContainer -User $PgUser -Pass $PgPass -Db $DrillDb

    # Apply exact 20 historical 8050dc6 migrations to PG17 source + hash real Argon2 password via 8050dc6 backend image
    $histDirs = @(git ls-tree --name-only "${LegacySha}:backend/prisma/migrations" | Where-Object { $_ -ne 'migration_lock.toml' } | Sort-Object)
    if ($histDirs.Count -ne 20) { throw "Expected 20 historical migrations, found $($histDirs.Count)" }
    $prismaTableSql = @'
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
'@
    [void](Invoke-PgSql -Container $Pg17Container -User $PgUser -Pass $PgPass -Db $DrillDb -Sql $prismaTableSql)
    [void](Invoke-PgSql -Container $PgContainer -User $PgUser -Pass $PgPass -Db $DrillDb -Sql $prismaTableSql)

    $migSqlBundle = [System.Text.StringBuilder]::new()
    foreach ($dir in $histDirs) {
        $sqlText = (git show "${LegacySha}:backend/prisma/migrations/${dir}/migration.sql") -join "`n"
        [void]$migSqlBundle.AppendLine($sqlText)
        $shaAlg = [System.Security.Cryptography.SHA256]::Create()
        $migSha = ([BitConverter]::ToString($shaAlg.ComputeHash($utf8NoBom.GetBytes($sqlText))) -replace '-', '').ToLowerInvariant()
        $shaAlg.Dispose()
        $mid = [Guid]::NewGuid().ToString()
        $mEsc = $dir.Replace("'", "''")
        [void]$migSqlBundle.AppendLine("INSERT INTO `"_prisma_migrations`" (`"id`", `"checksum`", `"finished_at`", `"migration_name`", `"applied_steps_count`") VALUES ('$mid', '$migSha', now(), '$mEsc', 1);")
    }
    [void](Invoke-PgSql -Container $Pg17Container -User $PgUser -Pass $PgPass -Db $DrillDb -Sql $migSqlBundle.ToString())
    [void](Invoke-PgSql -Container $PgContainer -User $PgUser -Pass $PgPass -Db $DrillDb -Sql $migSqlBundle.ToString())

    # Hash operator password using real immutable 8050dc6 backend argon2
    $hashRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @(
        'run', '--rm', '--pull=never', '-i', '--network', 'none', '--entrypoint', 'node', $BeImg8050,
        '-e', "let d='';process.stdin.on('data',c=>d+=c);process.stdin.on('end',async()=>{const a=require('/app/node_modules/argon2');process.stdout.write(await a.hash(d.trim(),{type:a.argon2id}));});"
    ) -StandardInput ($SecPass + "`n") -TimeoutMs 20000 -RequireCompleteStandardInput
    if ($hashRes.ExitCode -ne 0 -or $hashRes.Stdout.Trim() -notmatch '^\$argon2id\$') {
        throw "Failed hashing Argon2id via immutable 8050dc6 backend: $($hashRes.Stderr)"
    }
    $argonHash = $hashRes.Stdout.Trim()

    # Seed exact 21 synthetic Users + 545 synthetic Transactions + 0 Attachments + WeighbridgeRecord + ActivityLog + AppSetting
    $seed = [System.Text.StringBuilder]::new()
    [void]$seed.AppendLine(@"
INSERT INTO "AppSetting" ("id", "key", "value", "createdAt", "updatedAt") VALUES
  ('app-env', 'GMS_ENVIRONMENT_ID', '$EnvId', NOW(), NOW()),
  ('app-uuid', 'GMS_INSTALLATION_UUID', '$InstallUuid', NOW(), NOW()),
  ('app-rst', 'GMS_RESTORE_ALLOWED', 'FALSE', NOW(), NOW());
INSERT INTO "User" ("id", "email", "username", "password", "name", "role", "isActive", "isDeleted", "mustChangePassword", "createdAt", "updatedAt") VALUES
  ('usr-01', 'sec_recovery@example.invalid', '$SecUser', '$argonHash', 'Synthetic Security', 'SECURITY'::"Role", true, false, false, NOW(), NOW()),
  ('usr-02', 'wh_scoped@example.invalid', 'wh_scoped', '$argonHash', 'Synthetic WH', 'WAREHOUSE'::"Role", true, false, false, NOW(), NOW()),
  ('usr-03', 'qc_scoped@example.invalid', 'qc_scoped', '$argonHash', 'Synthetic QC', 'QC'::"Role", true, false, false, NOW(), NOW()),
  ('usr-04', 'adm_ops@example.invalid', 'adm_ops', '$argonHash', 'Synthetic Admin', 'ADMIN'::"Role", true, false, false, NOW(), NOW());
INSERT INTO "UserWarehouseAccess" ("id", "userId", "processType", "createdAt", "updatedAt") VALUES
  ('uwa-1', 'usr-02', 'GBB'::"ProcessType", NOW(), NOW()),
  ('uwa-2', 'usr-03', 'GBB'::"ProcessType", NOW(), NOW());
INSERT INTO "User" ("id", "email", "username", "password", "name", "role", "isActive", "isDeleted", "mustChangePassword", "createdAt", "updatedAt")
SELECT
  'usr-' || LPAD(n::text, 2, '0'),
  'synth_' || n || '@example.invalid',
  'synth_u_' || LPAD(n::text, 2, '0'),
  '$argonHash',
  'Synthetic User ' || n,
  'SECURITY'::"Role",
  true, false, false, NOW(), NOW()
FROM generate_series(5, 21) n;

INSERT INTO "Transaction" (
  "id", "transactionNumber", "plateNumber", "plateNumberNormalized", "driverName", "driverPhone",
  "vendorName", "vehicleType", "processType", "cargoType", "cargoProcessType",
  "status", "grossWeight", "tareWeight", "netWeight", "createdById", "createdAt", "updatedAt"
)
SELECT
  'tx-' || LPAD(n::text, 4, '0'),
  'TRX-545-' || LPAD(n::text, 4, '0'),
  'B ' || (1000 + n) || ' SY',
  'B' || (1000 + n) || 'SY',
  'Driver ' || n,
  '08120000' || LPAD(n::text, 4, '0'),
  'Vendor ' || ((n % 7) + 1),
  'TRUCK',
  'GBB'::"ProcessType",
  'CORN',
  'INBOUND'::"CargoProcessType",
  'COMPLETED'::"TransactionStatus",
  (20000 + (n * 10))::double precision,
  (8000 + (n * 5))::double precision,
  (12000 + (n * 5))::double precision,
  'usr-01',
  TIMESTAMP '2026-08-28 00:00:00' + (n || ' minutes')::interval,
  TIMESTAMP '2026-08-28 00:00:00' + (n || ' minutes')::interval
FROM generate_series(1, 545) n;

INSERT INTO "WeighbridgeRecord" ("id", "transactionId", "type", "weight", "isCurrent", "revision", "createdAt", "updatedAt")
SELECT 'wb-in-' || LPAD(n::text, 4, '0'), 'tx-' || LPAD(n::text, 4, '0'), 'IN'::"WeighbridgeType", (20000 + (n * 10))::double precision, true, 1, NOW(), NOW()
FROM generate_series(1, 545) n;

INSERT INTO "WeighbridgeRecord" ("id", "transactionId", "type", "weight", "isCurrent", "revision", "createdAt", "updatedAt")
SELECT 'wb-out-' || LPAD(n::text, 4, '0'), 'tx-' || LPAD(n::text, 4, '0'), 'OUT'::"WeighbridgeType", (8000 + (n * 5))::double precision, true, 1, NOW(), NOW()
FROM generate_series(1, 545) n;
"@)
    [void](Invoke-PgSql -Container $Pg17Container -User $PgUser -Pass $PgPass -Db $DrillDb -Sql $seed.ToString())
    [void](Invoke-PgSql -Container $PgContainer -User $PgUser -Pass $PgPass -Db $DrillDb -Sql $seed.ToString())

    # Capture deterministic baseline content hashes from PG17 authoritative source before backup
    $txDigestSql = "SELECT md5(string_agg(id || '|' || ""transactionNumber"" || '|' || ""grossWeight""::text || '|' || ""tareWeight""::text || '|' || ""netWeight""::text || '|' || status::text, ',' ORDER BY id)) FROM ""Transaction"";"
    $userDigestSql = "SELECT md5(string_agg(id || '|' || username || '|' || role::text || '|' || ""isActive""::text, ',' ORDER BY id)) FROM ""User"";"
    $srcTxDigest = Invoke-PgSql -Container $Pg17Container -User $PgUser -Pass $PgPass -Db $DrillDb -Sql $txDigestSql
    $srcUserDigest = Invoke-PgSql -Container $Pg17Container -User $PgUser -Pass $PgPass -Db $DrillDb -Sql $userDigestSql
    $srcCounts = Invoke-PgSql -Container $Pg17Container -User $PgUser -Pass $PgPass -Db $DrillDb -Sql "SELECT (SELECT COUNT(*) FROM `"Transaction`") || '|' || (SELECT COUNT(*) FROM `"User`") || '|' || (SELECT COUNT(*) FROM `"Attachment`");"
    Add-Check -Name 'Authoritative PG17 Source Seeded (545/21/0)' -Passed ($srcCounts -eq '545|21|0') -Detail "counts=$srcCounts, txMd5=$srcTxDigest, userMd5=$srcUserDigest"

    # Dump from PG17 -> PG17 custom-format (1.16) dump
    $dumpFile = "gms_545_${RunId}.dump"
    $dumpHost = Join-Path $bkpLocalDir $dumpFile
    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-e', "PGPASSWORD=$PgPass", $Pg17Container, 'pg_dump', '-U', $PgUser, '-d', $DrillDb, '-F', 'c', '-f', "/tmp/$dumpFile") -TimeoutMs 30000)
    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('cp', "${Pg17Container}:/tmp/$dumpFile", $dumpHost) -TimeoutMs 30000)
    $dumpSha = (Get-FileHash -LiteralPath $dumpHost -Algorithm SHA256).Hash.ToLowerInvariant()
    $createdAtUtc = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
    $hmac = [System.Security.Cryptography.HMACSHA256]::new($utf8NoBom.GetBytes($BkpSecret))
    $sigHex = ([BitConverter]::ToString($hmac.ComputeHash($utf8NoBom.GetBytes("${BackupId}|${createdAtUtc}|${dumpFile}|${dumpSha}|"))) -replace '-', '').ToLowerInvariant()
    $hmac.Dispose()

    $manifestPath = Join-Path $bkpLocalDir "gms_545_${RunId}_manifest.json"
    [IO.File]::WriteAllText($manifestPath, ([ordered]@{
        manifestType     = 'PRODUCTION_BACKUP'
        backupId         = $BackupId
        environmentId    = $EnvId
        installationUuid = $InstallUuid
        createdAt        = $createdAtUtc
        database         = $DrillDb
        artifacts        = @{ dump = $dumpFile; attachmentsArchive = $null }
        checksums        = @{ dump = $dumpSha; attachmentsArchive = '' }
        recordCounts     = @{ users = 21; transactions = 545; weighbridgeRecords = 1090; attachments = 0; appSettings = 3 }
        signature        = $sigHex
    } | ConvertTo-Json -Depth 6), $utf8NoBom)
    $manifestSha = (Get-FileHash -LiteralPath $manifestPath -Algorithm SHA256).Hash.ToLowerInvariant()

    # Simulate failed forward-upgrade drift on live PG15 (extra rows + drift table + corrupted tx) so restore must revert to exact PG17 snapshot!
    [void](Invoke-PgSql -Container $PgContainer -User $PgUser -Pass $PgPass -Db $DrillDb -Sql @'
CREATE TABLE IF NOT EXISTS "_failed_upgrade_drift" ("id" TEXT PRIMARY KEY);
DELETE FROM "Transaction" WHERE id IN ('tx-0544', 'tx-0545');
INSERT INTO "AppSetting" ("id", "key", "value", "createdAt", "updatedAt") VALUES ('app-drift', 'FAILED_MIG_DRIFT', 'TRUE', NOW(), NOW());
'@)
    # Apply least-privilege ownership/grants initially on live PG15
    $reconcileSql = (Get-Content -Raw -LiteralPath (Join-Path $RepoRoot 'deploy\postgres\reconcile-existing-role-privileges.sql'))
    [void](Invoke-PgSql -Container $PgContainer -User $PgUser -Pass $PgPass -Db $DrillDb -Sql $reconcileSql)

    # Start Nginx + Frontend only (Backend stays STOPPED as in incident!)
    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @(
        'run', '-d', '--pull=never', '--restart=no', '--name', $NgContainer,
        '--network', $ProxyNet, '--network-alias', 'nginx-proxy',
        '-p', "127.0.0.1:${HttpPort}:80",
        '-v', "${ngMainFile}:/etc/nginx/nginx.conf:ro",
        '-v', "${ngConfDir}:/etc/nginx/conf.d:ro",
        '-v', "${ngSslDir}:/etc/nginx/ssl:ro",
        '--label', 'com.gms.managed=true', '--label', "com.gms.project=$Proj", '--label', 'com.gms.service=nginx-proxy', '--label', "com.gms.test.run=$RunId",
        $NginxImg
    ) -TimeoutMs 30000)
    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @(
        'run', '-d', '--pull=never', '--restart=no', '--name', $FeContainer,
        '--network', $ProxyNet, '--network-alias', 'frontend',
        '--label', 'com.gms.managed=true', '--label', "com.gms.project=$Proj", '--label', 'com.gms.service=frontend', '--label', "com.gms.test.run=$RunId",
        $FeImg8050
    ) -TimeoutMs 30000)

    # Create active maintenance markers, FAILED runtime-ledger, and PREPARED recovery-state with legacy opId mismatch
    [IO.File]::WriteAllText((Join-Path $maintDir 'active'), 'MAINTENANCE_ACTIVE_545_INCIDENT', $utf8NoBom)
    [IO.File]::WriteAllText((Join-Path $WorkDir 'maintenance.flag'), 'MAINTENANCE_ACTIVE_545_INCIDENT', $utf8NoBom)
    [IO.File]::WriteAllText((Join-Path $maintDir 'runtime-ledger.json'), ([ordered]@{
        operationId          = $OpId
        operation            = 'Deploy'
        phase                = 'FAILED'
        previousReleaseSha   = $LegacySha
        targetReleaseTag     = '637fe0251430ee40a056cf7dc3f00078c71a4c40'
        runtimeMode          = 'DockerCli'
        runtimeSpecPath      = $specPath
        runtimeSpecSha256    = $specSha
        rollbackManifestPath = $manifestPath
        rollbackManifestSha256 = $manifestSha
        dbInstallationUuid   = $InstallUuid
        previousDigests      = @{
            backend  = 'sha256:58a3321922a98c12f9e49604e4e04f5e3f45d94dde815e2f78d533b6d307f66c'
            frontend = 'sha256:da4f6964a9b59782008425bd343d4ce2201c071003187b0c19304d0cf2afd525'
            migrator = 'sha256:8f94daa9e591edd2a49063320830cc777ca633871a6baf7ea63b63238a1415cb'
        }
        mutationStarted      = $true
        migrationStarted     = $true
        checkpoints          = @{ dbRestoreVerified = $false }
        updatedAtUtc         = $createdAtUtc
    } | ConvertTo-Json -Depth 6), $utf8NoBom)

    [IO.File]::WriteAllText((Join-Path $maintDir 'recovery-state.json'), ([ordered]@{
        recoveryOperationId = $LegacyRecoveryOpId
        backupId            = $BackupId
        status              = 'PREPARED'
        dbRestoreExecuted   = $false
        createdAt           = $createdAtUtc
        updatedAt           = $createdAtUtc
    } | ConvertTo-Json -Depth 5), $utf8NoBom)

    # Confirm initial incident preconditions
    $initAllowed = Invoke-PgSql -Container $PgContainer -User $PgUser -Pass $PgPass -Db $DrillDb -Sql 'SELECT value FROM "AppSetting" WHERE key = ''GMS_RESTORE_ALLOWED'';'
    Add-Check -Name 'Initial GMS_RESTORE_ALLOWED is FALSE & Legacy OpId Mismatch Seeded' -Passed ($initAllowed -eq 'FALSE') -Detail "allowed=$initAllowed, ledgerOp=$OpId, legacyRecOp=$LegacyRecoveryOpId"

    # Execute recovery via hardened wrapper -> real Update-GMS.ps1 -Action Recover -RuntimeMode DockerCli
    $wrapperPath = Join-Path $RepoRoot 'scripts\Invoke-FmsSkdRecovery.ps1'
    $secCred = [PSCredential]::new($SecUser, (ConvertTo-SecureString $SecPass -AsPlainText -Force))
    $prevDrill = $env:GMS_ISOLATED_DRILL_ENVIRONMENT
    $env:GMS_ISOLATED_DRILL_ENVIRONMENT = 'TRUE'
    try {
        & $wrapperPath `
            -ControlPlaneRoot $RepoRoot `
            -StateRoot $WorkDir `
            -RuntimeSpecPath $specPath `
            -EnvFilePath $envPath `
            -ProjectName $Proj `
            -RuntimeMode 'DockerCli' `
            -ExpectedEnvironmentId $EnvId `
            -ExpectedInstallationUuid $InstallUuid `
            -ExpectedOperationId $OpId `
            -ExpectedBackupId $BackupId `
            -ExpectedPreviousReleaseSha $LegacySha `
            -PgContainerName $PgContainer `
            -PgDatabase $DrillDb `
            -Credential $secCred `
            -ConfirmPhrase "CONFIRM FullRecovery $OpId" `
            -AllowNonProductionForTest
        $recExit = if ($null -eq $LASTEXITCODE) { 0 } else { [int]$LASTEXITCODE }
    } finally {
        if ($null -eq $prevDrill) { Remove-Item Env:GMS_ISOLATED_DRILL_ENVIRONMENT -ErrorAction SilentlyContinue } else { $env:GMS_ISOLATED_DRILL_ENVIRONMENT = $prevDrill }
    }
    Add-Check -Name 'Official Update-GMS.ps1 -Action Recover (via hardened wrapper) succeeded' -Passed ($recExit -eq 0) -Detail "exit=$recExit"

    # Verify deterministic content parity, zero drift, security postconditions, roles, ledger, maintenance cleared
    $liveCounts = Invoke-PgSql -Container $PgContainer -User $PgUser -Pass $PgPass -Db $DrillDb -Sql "SELECT (SELECT COUNT(*) FROM `"Transaction`") || '|' || (SELECT COUNT(*) FROM `"User`") || '|' || (SELECT COUNT(*) FROM `"Attachment`");"
    $liveTxDigest = Invoke-PgSql -Container $PgContainer -User $PgUser -Pass $PgPass -Db $DrillDb -Sql $txDigestSql
    $liveUserDigest = Invoke-PgSql -Container $PgContainer -User $PgUser -Pass $PgPass -Db $DrillDb -Sql $userDigestSql
    $driftExists = Invoke-PgSql -Container $PgContainer -User $PgUser -Pass $PgPass -Db $DrillDb -Sql "SELECT CASE WHEN to_regclass('public.""_failed_upgrade_drift""') IS NULL THEN '0' ELSE '1' END;"
    $postAllowed = Invoke-PgSql -Container $PgContainer -User $PgUser -Pass $PgPass -Db $DrillDb -Sql 'SELECT value FROM "AppSetting" WHERE key = ''GMS_RESTORE_ALLOWED'';'
    $migLiveCount = Invoke-PgSql -Container $PgContainer -User $PgUser -Pass $PgPass -Db $DrillDb -Sql 'SELECT COUNT(*) FROM "_prisma_migrations" WHERE finished_at IS NOT NULL AND rolled_back_at IS NULL;'

    Add-Check -Name 'Deterministic 545/21/0 content restored & drift removed' -Passed ($liveCounts -eq '545|21|0' -and $liveTxDigest -eq $srcTxDigest -and $liveUserDigest -eq $srcUserDigest -and $driftExists -eq '0' -and [int]$migLiveCount -eq 20) -Detail "counts=$liveCounts, txMatch=$($liveTxDigest -eq $srcTxDigest), userMatch=$($liveUserDigest -eq $srcUserDigest), drift=$driftExists, migs=$migLiveCount"
    Add-Check -Name 'Security postcondition GMS_RESTORE_ALLOWED reset to FALSE & maintenance cleared' -Passed ($postAllowed -eq 'FALSE' -and (-not (Test-Path (Join-Path $maintDir 'active'))) -and (-not (Test-Path (Join-Path $WorkDir 'maintenance.flag')))) -Detail "allowed=$postAllowed"

    $postLedger = Get-Content -Raw -LiteralPath (Join-Path $maintDir 'runtime-ledger.json') | ConvertFrom-Json
    $recArchiveExists = -not (Test-Path (Join-Path $maintDir 'recovery-state.json')) -and (@(Get-ChildItem -Path $maintDir -Filter 'recovery-state.*.completed.json').Count -ge 1)
    Add-Check -Name 'Terminal ledger ROLLBACK_COMPLETED & recovery-state archived' -Passed ($postLedger.phase -eq 'ROLLBACK_COMPLETED' -and $recArchiveExists) -Detail "phase=$($postLedger.phase), archived=$recArchiveExists"

    # Run verify-restore-data-integrity.js against restored live PG15
    $prevDbUrl = $env:DATABASE_URL; $prevPgPass = $env:PGPASSWORD; $prevPgCtr = $env:PG_DOCKER_CONTAINER; $prevUpDir = $env:UPLOAD_DIR
    try {
        $env:DATABASE_URL = "postgresql://${PgUser}:${PgPass}@127.0.0.1:5432/${DrillDb}?schema=public"
        $env:PGPASSWORD = $PgPass
        $env:PG_DOCKER_CONTAINER = $PgContainer
        $env:UPLOAD_DIR = $uploadsDir
        $intRes = Invoke-GmsNativeProcess -FilePath 'node' -ArgumentList @((Join-Path $RepoRoot 'scripts\verify-restore-data-integrity.js')) -TimeoutMs 30000
    } finally {
        $env:DATABASE_URL = $prevDbUrl; $env:PGPASSWORD = $prevPgPass; $env:PG_DOCKER_CONTAINER = $prevPgCtr; $env:UPLOAD_DIR = $prevUpDir
    }
    Add-Check -Name 'Deep restore data integrity verification passed on restored 545/21/0 PG15' -Passed ($intRes.ExitCode -eq 0) -Detail "exit=$($intRes.ExitCode)"

    # Verify least-privilege DB roles
    & (Join-Path $RepoRoot 'scripts\verify-least-privilege.ps1') -Container $PgContainer -PostgresPassword $PgPass -AppPassword $AppPass -OwnerPassword $OwnerPass -BackupPassword $BkpPass -RestorePassword $RstPass -Database $DrillDb | Out-Null
    Add-Check -Name 'Least-privilege DB role verification passed post-restore' -Passed ($LASTEXITCODE -eq 0) -Detail "exit=$LASTEXITCODE"

    # Verify live HTTP gateway serves Nginx /api/health & 8050dc6 backend responds
    $hRes = Invoke-WebRequest -Uri "http://127.0.0.1:${HttpPort}/api/health/liveness" -UseBasicParsing -TimeoutSec 10
    Add-Check -Name 'Post-recovery HTTP gateway /api/health/liveness returns 200' -Passed ([int]$hRes.StatusCode -eq 200) -Detail "status=$($hRes.StatusCode)"

    # Separate populated Attachment recovery verification (since 545/21/0 fixture has 0 attachments)
    Write-Host "`n--- Running Separate Populated Attachment Recovery Regression ---" -ForegroundColor Yellow
    $attWork = Join-Path $WorkDir 'att-regression'
    $attUploads = Join-Path $attWork 'uploads'
    $attBkpDir = Join-Path $attWork 'backups'
    $attMaint = Join-Path $attWork 'maintenance'
    $attLogs = Join-Path $attWork 'logs'
    New-Item -Path (Join-Path $attUploads 'tx-0001') -ItemType Directory -Force | Out-Null
    New-Item -Path $attBkpDir, $attMaint, $attLogs -Force -ItemType Directory | Out-Null

    $f1Bytes = $utf8NoBom.GetBytes("Weighbridge photo binary synthetic $RunId")
    [IO.File]::WriteAllBytes((Join-Path $attUploads 'tx-0001\photo1.bin'), $f1Bytes)
    $shaAlgA = [System.Security.Cryptography.SHA256]::Create()
    $f1Sha = ([BitConverter]::ToString($shaAlgA.ComputeHash($f1Bytes)) -replace '-', '').ToLowerInvariant()
    $shaAlgA.Dispose()
    $attJsonFile = "gms_att_${RunId}_files.json"
    $attJsonPath = Join-Path $attBkpDir $attJsonFile
    [IO.File]::WriteAllText($attJsonPath, ([ordered]@{
        files = @(@{ relativePath = 'tx-0001/photo1.bin'; checksum = $f1Sha; base64Content = [Convert]::ToBase64String($f1Bytes) })
    } | ConvertTo-Json -Depth 5), $utf8NoBom)
    $attArchiveSha = (Get-FileHash -LiteralPath $attJsonPath -Algorithm SHA256).Hash.ToLowerInvariant()

    # Create temporary populated DB inside $Pg17Container? Better: seed 1 Attachment row into separate DB gms_att_src on Pg17 -> dump -> restore into gms_att_live on $PgContainer via gms-production-restore.ps1
    [void](Invoke-PgSql -Container $Pg17Container -User $PgUser -Pass $PgPass -Db 'postgres' -Sql 'CREATE DATABASE gms_att;')
    [void](Invoke-PgSql -Container $PgContainer -User $PgUser -Pass $PgPass -Db 'postgres' -Sql 'CREATE DATABASE gms_att;')
    [void](Invoke-PgSql -Container $Pg17Container -User $PgUser -Pass $PgPass -Db 'gms_att' -Sql ($prismaTableSql + "`n" + $migSqlBundle.ToString() + "`n" + $seed.ToString()))
    [void](Invoke-PgSql -Container $Pg17Container -User $PgUser -Pass $PgPass -Db 'gms_att' -Sql @"
INSERT INTO "Attachment" ("id", "attachmentLineageId", "transactionId", "module", "attachmentType", "originalName", "fileName", "filePath", "mimeType", "size", "isCurrent", "revision", "createdAt")
VALUES ('att-synth-1', 'lin-synth-1', 'tx-0001', 'WEIGHBRIDGE', 'PHOTO'::"AttachmentType", 'photo1.bin', 'photo1.bin', 'tx-0001/photo1.bin', 'application/octet-stream', $($f1Bytes.Length), true, 1, NOW());
"@)
    [void](Invoke-PgSql -Container $PgContainer -User $PgUser -Pass $PgPass -Db 'gms_att' -Sql ($prismaTableSql + "`n" + $migSqlBundle.ToString() + "`n" + @"
INSERT INTO "AppSetting" ("id", "key", "value", "createdAt", "updatedAt") VALUES
  ('app-env', 'GMS_ENVIRONMENT_ID', '$EnvId', NOW(), NOW()),
  ('app-uuid', 'GMS_INSTALLATION_UUID', '$InstallUuid', NOW(), NOW()),
  ('app-rst', 'GMS_RESTORE_ALLOWED', 'TRUE', NOW(), NOW());
"@))

    $attDumpFile = "gms_att_${RunId}.dump"
    $attDumpHost = Join-Path $attBkpDir $attDumpFile
    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-e', "PGPASSWORD=$PgPass", $Pg17Container, 'pg_dump', '-U', $PgUser, '-d', 'gms_att', '-F', 'c', '-f', "/tmp/$attDumpFile") -TimeoutMs 30000)
    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('cp', "${Pg17Container}:/tmp/$attDumpFile", $attDumpHost) -TimeoutMs 30000)
    $attDumpSha = (Get-FileHash -LiteralPath $attDumpHost -Algorithm SHA256).Hash.ToLowerInvariant()
    $hmacAtt = [System.Security.Cryptography.HMACSHA256]::new($utf8NoBom.GetBytes($BkpSecret))
    $attSig = ([BitConverter]::ToString($hmacAtt.ComputeHash($utf8NoBom.GetBytes("BKP-ATT-${RunId}|${createdAtUtc}|${attDumpFile}|${attDumpSha}|${attArchiveSha}"))) -replace '-', '').ToLowerInvariant()
    $hmacAtt.Dispose()

    $attManHost = Join-Path $attBkpDir "gms_att_${RunId}_manifest.json"
    [IO.File]::WriteAllText($attManHost, ([ordered]@{
        manifestType     = 'PRODUCTION_BACKUP'
        backupId         = "BKP-ATT-$RunId"
        environmentId    = $EnvId
        installationUuid = $InstallUuid
        createdAt        = $createdAtUtc
        database         = 'gms_att'
        artifacts        = @{ dump = $attDumpFile; attachmentsArchive = $attJsonFile }
        checksums        = @{ dump = $attDumpSha; attachmentsArchive = $attArchiveSha }
        recordCounts     = @{ users = 21; transactions = 545; weighbridgeRecords = 1090; attachments = 1; appSettings = 3 }
        signature        = $attSig
    } | ConvertTo-Json -Depth 6), $utf8NoBom)

    # Clear destination uploads first so restore must recreate them from archive
    Remove-Item -LiteralPath $attUploads -Recurse -Force
    New-Item -Path $attUploads -ItemType Directory -Force | Out-Null

    $prevBkpEnv = $env:BACKUP_SIGNATURE_SECRET
    $prevAttDrill = $env:GMS_ISOLATED_DRILL_ENVIRONMENT
    $env:BACKUP_SIGNATURE_SECRET = $BkpSecret
    $env:GMS_ISOLATED_DRILL_ENVIRONMENT = 'TRUE'
    try {
        $attRestoreRes = Invoke-GmsNativeProcess -FilePath 'powershell.exe' -ArgumentList @(
            '-NoProfile', '-File', (Join-Path $RepoRoot 'scripts\gms-production-restore.ps1'),
            '-ManifestPath', $attManHost,
            '-ExpectedEnvironmentId', $EnvId,
            '-ExpectedInstallationUuid', $InstallUuid,
            '-LiveContainer', $PgContainer,
            '-LiveDbName', 'gms_att',
            '-PgUser', $PgUser, '-PgPass', $PgPass,
            '-MaintenanceDir', $attMaint,
            '-UploadsDirectory', $attUploads,
            '-LogDirectory', $attLogs,
            '-RecoveryOperationId', "op-att-$RunId",
            '-Force'
        ) -TimeoutMs 180000
    } finally {
        $env:BACKUP_SIGNATURE_SECRET = $prevBkpEnv
        if ($null -eq $prevAttDrill) { Remove-Item Env:GMS_ISOLATED_DRILL_ENVIRONMENT -ErrorAction SilentlyContinue } else { $env:GMS_ISOLATED_DRILL_ENVIRONMENT = $prevAttDrill }
    }
    $restoredFileOk = (Test-Path (Join-Path $attUploads 'tx-0001\photo1.bin')) -and ((Get-FileHash -LiteralPath (Join-Path $attUploads 'tx-0001\photo1.bin') -Algorithm SHA256).Hash.ToLowerInvariant() -eq $f1Sha)
    Add-Check -Name 'Populated Attachment Recovery & SHA-256 physical file reconciliation' -Passed ($attRestoreRes.ExitCode -eq 0 -and $restoredFileOk) -Detail "exit=$($attRestoreRes.ExitCode), fileShaMatch=$restoredFileOk"

    [pscustomobject]@{
        timestamp   = (Get-Date).ToString('o')
        runId       = $RunId
        status      = 'PASSED'
        totalChecks = $Checks.Count
        passedChecks = @($Checks | Where-Object { $_.passed }).Count
        checks      = $Checks
    } | ConvertTo-Json -Depth 6 | Set-Content -Path $EvidencePath -Encoding UTF8

    Write-Host "`nALL $($Checks.Count) 545/21/0 + Populated Attachment recovery rehearsal checks PASSED!" -ForegroundColor Green
    exit 0
} finally {
    foreach ($c in @($BeContainer, $FeContainer, $NgContainer, $MigContainer, $PgContainer, $Pg17Container)) {
        [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('rm', '-f', '-v', $c) -TimeoutMs 15000)
    }
    foreach ($n in @($DbNet, $ProxyNet)) {
        [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('network', 'rm', $n) -TimeoutMs 15000)
    }
    foreach ($v in @($PgVol, $AuditVol, $UploadsVol, $BkpBeVol, $NasVol)) {
        [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('volume', 'rm', '-f', $v) -TimeoutMs 15000)
    }
    if (Test-Path -LiteralPath $WorkDir) {
        Remove-Item -LiteralPath $WorkDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
