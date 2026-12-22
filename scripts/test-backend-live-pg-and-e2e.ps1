#Requires -Version 5.1
<#
.SYNOPSIS
    Runs previously skipped live PostgreSQL Jest integration specs and full Backend E2E suite
    against a single disposable digest-pinned PostgreSQL 15 container on 127.0.0.1.
#>
param(
    [Parameter(Mandatory = $false)]
    [string]$EvidencePath = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$BackendDir = Join-Path $RepoRoot 'backend'
Import-Module (Join-Path $RepoRoot 'scripts\runtime\Gms.Runtime.Common.psm1') -Force -DisableNameChecking

if ([string]::IsNullOrWhiteSpace($EvidencePath)) {
    $EvidencePath = Join-Path $RepoRoot 'artifacts\local-qualification\backend-live-pg-e2e-evidence.json'
}
$evDir = Split-Path -Parent $EvidencePath
if (-not (Test-Path -LiteralPath $evDir)) { New-Item -Path $evDir -ItemType Directory -Force | Out-Null }

$Pg15Img = 'postgres@sha256:d8b7ec839863b06e7767043b78fe457abac4a467d515669f33db72fa6a232f0d'
$RunId = [Guid]::NewGuid().ToString('N').Substring(0, 8)
$Container = "gms-be-livepg-$RunId"
$Volume = "gms-be-livepg-vol-$RunId"
$PgUser = 'postgres'
$PgPass = "LivePgPass_$RunId"

$l = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
$l.Start(); $Port = [int]$l.LocalEndpoint.Port; $l.Stop()

function Wait-Pg {
    $c = 0
    for ($i = 0; $i -lt 60; $i++) {
        $r = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-e', "PGPASSWORD=$PgPass", $Container, 'psql', '-h', '127.0.0.1', '-U', $PgUser, '-d', 'postgres', '-t', '-A', '-c', 'SELECT 1;') -TimeoutMs 5000
        if ($r.ExitCode -eq 0 -and $r.Stdout.Trim() -eq '1') { $c++; if ($c -ge 2) { return } } else { $c = 0 }
        Start-Sleep -Seconds 1
    }
    throw "PG15 container $Container not ready"
}

function Exec-Pg {
    param([string]$Db, [string]$Sql)
    $r = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-i', '-e', "PGPASSWORD=$PgPass", $Container, 'psql', '-h', '127.0.0.1', '-U', $PgUser, '-d', $Db, '-v', 'ON_ERROR_STOP=1', '-t', '-A') -StandardInput ($Sql + "`n") -TimeoutMs 60000 -RequireCompleteStandardInput
    if ($r.ExitCode -ne 0) { throw "psql failed on $Db`: $($r.Stderr)`n$($r.Stdout)" }
    return $r.Stdout.Trim()
}

$Results = [System.Collections.Generic.List[object]]::new()
$script:AnyFailure = $false
function Record-Suite {
    param([string]$Name, [bool]$Passed, [int]$ExitCode, [string]$Detail, [string]$FullOutput = '')
    $Results.Add([PSCustomObject]@{ suite = $Name; passed = $Passed; exitCode = $ExitCode; detail = $Detail })
    Write-Host ("  [{0}] {1} (exit={2}) :: {3}" -f ($(if ($Passed) { 'PASS' } else { 'FAIL' })), $Name, $ExitCode, $Detail)
    if (-not $Passed) {
        $script:AnyFailure = $true
        if ($FullOutput) {
            Write-Host "  --- Failure Output ($Name) ---" -ForegroundColor Red
            Write-Host (($FullOutput -split "`r?`n" | Select-Object -First 120) -join "`n")
        }
    }
}

$PrevEnv = @{
    DATABASE_URL = $env:DATABASE_URL
    DATABASE_URL_TEST = $env:DATABASE_URL_TEST
    GMS_FIXTURE_ISOLATION_UUID = $env:GMS_FIXTURE_ISOLATION_UUID
    GMS_ENVIRONMENT_ID = $env:GMS_ENVIRONMENT_ID
    NODE_ENV = $env:NODE_ENV
    JWT_ACCESS_SECRET = $env:JWT_ACCESS_SECRET
    JWT_REFRESH_SECRET = $env:JWT_REFRESH_SECRET
    BACKUP_SIGNATURE_SECRET = $env:BACKUP_SIGNATURE_SECRET
    PATH = $env:PATH
}

$PgShimDir = Join-Path ([System.IO.Path]::GetTempPath()) ("gms-pgshim-" + $RunId)

function Install-IsolatedPgClientShims {
    param([string]$ShimDir, [string]$ContainerName)
    New-Item -Path $ShimDir -ItemType Directory -Force | Out-Null
    $cs = @"
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Threading.Tasks;

public static class Program {
    public static int Main(string[] args) {
        string tool = Path.GetFileNameWithoutExtension(Environment.GetCommandLineArgs()[0]).ToLowerInvariant();
        string container = "$ContainerName";
        string outFilePath = null;
        string inFilePath = null;
        var dockerArgs = new List<string> { "exec", "-i" };
        string pgPass = Environment.GetEnvironmentVariable("PGPASSWORD");
        if (!string.IsNullOrEmpty(pgPass)) {
            dockerArgs.Add("-e");
            dockerArgs.Add("PGPASSWORD=" + pgPass);
        }
        dockerArgs.Add(container);
        dockerArgs.Add(tool);

        bool expectFileNext = false;
        for (int i = 0; i < args.Length; i++) {
            string a = args[i];
            if (expectFileNext) {
                expectFileNext = false;
                if (a != "-") {
                    if (tool == "pg_dump") { outFilePath = a; dockerArgs.Add("-"); continue; }
                }
                dockerArgs.Add(a);
                continue;
            }
            if (a.StartsWith("--host=", StringComparison.OrdinalIgnoreCase)) {
                dockerArgs.Add("--host=127.0.0.1");
                continue;
            }
            if (a.StartsWith("--port=", StringComparison.OrdinalIgnoreCase)) {
                dockerArgs.Add("--port=5432");
                continue;
            }
            if (tool == "pg_dump" && a.StartsWith("--file=", StringComparison.OrdinalIgnoreCase)) {
                string val = a.Substring(7);
                if (val != "-") { outFilePath = val; continue; }
            }
            if (tool == "pg_dump" && (a == "-f" || a == "--file")) {
                if (i + 1 < args.Length && args[i + 1] != "-") {
                    outFilePath = args[i + 1];
                    i++;
                    continue;
                }
            }
            if ((tool == "pg_restore" || tool == "psql") && (a == "-f" || a == "--file") && i + 1 < args.Length && args[i + 1] == "-") {
                dockerArgs.Add(a);
                dockerArgs.Add(args[++i]);
                continue;
            }
            if (tool == "pg_restore" && !a.StartsWith("-") && File.Exists(a)) {
                inFilePath = a;
                continue;
            }
            dockerArgs.Add(a);
        }

        var psi = new ProcessStartInfo("docker");
        psi.UseShellExecute = false;
        psi.RedirectStandardInput = true;
        psi.RedirectStandardOutput = true;
        psi.RedirectStandardError = true;
        var quoted = new List<string>();
        foreach (string x in dockerArgs) {
            quoted.Add("\"" + x.Replace("\"", "\\\"") + "\"");
        }
        psi.Arguments = string.Join(" ", quoted);

        using (var proc = Process.Start(psi)) {
            Task writeTask = Task.Run(() => {
                try {
                    if (inFilePath != null) {
                        using (var fs = File.OpenRead(inFilePath)) { fs.CopyTo(proc.StandardInput.BaseStream); }
                    } else if (tool == "psql") {
                        Console.OpenStandardInput().CopyTo(proc.StandardInput.BaseStream);
                    }
                    proc.StandardInput.Close();
                } catch {}
            });
            Task readOutTask = Task.Run(() => {
                try {
                    if (outFilePath != null) {
                        using (var fs = File.Create(outFilePath)) { proc.StandardOutput.BaseStream.CopyTo(fs); }
                    } else {
                        proc.StandardOutput.BaseStream.CopyTo(Console.OpenStandardOutput());
                    }
                } catch {}
            });
            Task readErrTask = Task.Run(() => {
                try { proc.StandardError.BaseStream.CopyTo(Console.OpenStandardError()); } catch {}
            });
            Task.WaitAll(writeTask, readOutTask, readErrTask);
            proc.WaitForExit();
            return proc.ExitCode;
        }
    }
}
"@
    $baseExe = Join-Path $ShimDir 'pg_dump.exe'
    Add-Type -TypeDefinition $cs -OutputAssembly $baseExe -OutputType ConsoleApplication -Language CSharp | Out-Null
    Copy-Item -LiteralPath $baseExe -Destination (Join-Path $ShimDir 'pg_restore.exe') -Force
    Copy-Item -LiteralPath $baseExe -Destination (Join-Path $ShimDir 'psql.exe') -Force
}

try {
    $ins = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('image', 'inspect', '--format', '{{.Id}}', $Pg15Img) -TimeoutMs 15000
    if ($ins.ExitCode -ne 0) { throw "Missing approved PG15 image digest" }

    if (-not (Get-Command pg_dump.exe -ErrorAction SilentlyContinue) -or -not (Get-Command pg_restore.exe -ErrorAction SilentlyContinue)) {
        Install-IsolatedPgClientShims -ShimDir $PgShimDir -ContainerName $Container
        $env:PATH = "$PgShimDir$([System.IO.Path]::PathSeparator)$($env:PATH)"
    }

    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('volume', 'create', '--label', "com.gms.test.run=$RunId", $Volume) -TimeoutMs 15000)
    $runRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @(
        'run', '-d', '--pull=never', '--restart=no', '--name', $Container,
        '--label', "com.gms.test.run=$RunId",
        '-p', "127.0.0.1:${Port}:5432",
        '-v', "${Volume}:/var/lib/postgresql/data",
        '-e', "POSTGRES_USER=$PgUser", '-e', "POSTGRES_PASSWORD=$PgPass", '-e', 'POSTGRES_DB=postgres',
        $Pg15Img
    ) -TimeoutMs 30000
    if ($runRes.ExitCode -ne 0) { throw "Failed starting PG15: $($runRes.Stderr)" }
    Wait-Pg

    foreach ($db in @('gms_test_db', 'gms_test_cor01', 'gms_test_upgrade')) {
        [void](Exec-Pg -Db 'postgres' -Sql "CREATE DATABASE `"$db`";")
    }

    Push-Location $BackendDir
    try {
        # 1. Provision gms_test_db (all 30 migrations via prisma migrate deploy + fixture stamp)
        $dbTestUrl = "postgresql://${PgUser}:${PgPass}@127.0.0.1:${Port}/gms_test_db?schema=public"
        $env:DATABASE_URL = $dbTestUrl
        $mig1 = Invoke-GmsNativeProcess -FilePath 'npx.cmd' -ArgumentList @('prisma', 'migrate', 'deploy') -WorkingDirectory $BackendDir -TimeoutMs 120000
        if ($mig1.ExitCode -ne 0) { throw "prisma migrate deploy failed on gms_test_db: $($mig1.Stderr)`n$($mig1.Stdout)" }

        $fixUuidE2E = 'FIXTURE-CI-E2E-TEST-DB-UUID-01'
        $envIdE2E = 'GMS-TEST-E2E-FIXTURE'
        [void](Exec-Pg -Db 'gms_test_db' -Sql @"
INSERT INTO "AppSetting" (id, key, value, "createdAt", "updatedAt") VALUES
  ('set-fix-uuid', 'FIXTURE_ISOLATION_UUID', '$fixUuidE2E', NOW(), NOW()),
  ('set-env-id', 'ENVIRONMENT_ID', '$envIdE2E', NOW(), NOW()),
  ('set-sys-stage', 'SYSTEM_STAGE', 'TEST', NOW(), NOW()),
  ('set-inst-uuid', 'INSTALLATION_UUID', 'GMS-TEST-UUID-E2E', NOW(), NOW())
ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value, "updatedAt" = NOW();
"@)

        # Run transactions.postgres.spec.ts
        $env:DATABASE_URL_TEST = $dbTestUrl
        $env:GMS_FIXTURE_ISOLATION_UUID = $fixUuidE2E
        $env:GMS_ENVIRONMENT_ID = $envIdE2E
        $env:NODE_ENV = 'test'
        $env:JWT_ACCESS_SECRET = "TestJwtAccessSecretAtLeast32Chars_$RunId"
        $env:JWT_REFRESH_SECRET = "TestJwtRefreshSecretAtLeast32Chars_$RunId"
        $env:BACKUP_SIGNATURE_SECRET = "TestBkpSigSecretAtLeast32Chars_$RunId"
        $txRes = Invoke-GmsNativeProcess -FilePath 'npx.cmd' -ArgumentList @('jest', 'src/transactions/transactions.postgres.spec.ts', '--runInBand') -WorkingDirectory $BackendDir -TimeoutMs 120000
        Record-Suite -Name 'transactions.postgres.spec.ts (Live PG15)' -Passed ($txRes.ExitCode -eq 0 -and ($txRes.Stdout + $txRes.Stderr) -notmatch 'skipped') -ExitCode $txRes.ExitCode -Detail 'Live PG rollback & OCC integration' -FullOutput ($txRes.Stdout + "`n" + $txRes.Stderr)

        # Run full E2E suite (npm run test:e2e)
        $e2eLogPath = Join-Path (Split-Path -Parent $EvidencePath) 'backend-e2e-full.log'
        $e2eRes = Invoke-GmsNativeProcess -FilePath 'npm.cmd' -ArgumentList @('run', 'test:e2e') -WorkingDirectory $BackendDir -TimeoutMs 300000
        [System.IO.File]::WriteAllText($e2eLogPath, ($e2eRes.Stdout + "`n" + $e2eRes.Stderr), [System.Text.UTF8Encoding]::new($false))
        Record-Suite -Name 'backend test:e2e (Live PG15)' -Passed ($e2eRes.ExitCode -eq 0) -ExitCode $e2eRes.ExitCode -Detail (($e2eRes.Stdout + "`n" + $e2eRes.Stderr) -split "`r?`n" | Select-Object -Last 6 | Out-String).Trim() -FullOutput ($e2eRes.Stdout + "`n" + $e2eRes.Stderr)

        # 2. Provision gms_test_cor01 (all 30 migrations + fixture stamp) & run gate-postgres-concurrency.spec.ts
        $corUrl = "postgresql://${PgUser}:${PgPass}@127.0.0.1:${Port}/gms_test_cor01?schema=public"
        $env:DATABASE_URL = $corUrl
        $mig2 = Invoke-GmsNativeProcess -FilePath 'npx.cmd' -ArgumentList @('prisma', 'migrate', 'deploy') -WorkingDirectory $BackendDir -TimeoutMs 120000
        if ($mig2.ExitCode -ne 0) { throw "prisma migrate deploy failed on gms_test_cor01: $($mig2.Stderr)" }
        $fixCor = 'FIXTURE-CONCURRENCY-COR01-01'
        $envCor = 'TEST-CONCURRENCY-3C'
        [void](Exec-Pg -Db 'gms_test_cor01' -Sql @"
INSERT INTO "AppSetting" (id, key, value, "createdAt", "updatedAt") VALUES
  ('set-fix-uuid', 'FIXTURE_ISOLATION_UUID', '$fixCor', NOW(), NOW()),
  ('set-env-id', 'ENVIRONMENT_ID', '$envCor', NOW(), NOW()),
  ('set-sys-stage', 'SYSTEM_STAGE', 'TEST', NOW(), NOW()),
  ('set-inst-uuid', 'INSTALLATION_UUID', 'GMS-TEST-COR01-UUID', NOW(), NOW())
ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value, "updatedAt" = NOW();
"@)
        $env:DATABASE_URL_TEST = $corUrl
        $env:GMS_FIXTURE_ISOLATION_UUID = $fixCor
        $env:GMS_ENVIRONMENT_ID = $envCor
        $corRes = Invoke-GmsNativeProcess -FilePath 'npx.cmd' -ArgumentList @('jest', 'src/gate/gate-postgres-concurrency.spec.ts', '--runInBand') -WorkingDirectory $BackendDir -TimeoutMs 120000
        Record-Suite -Name 'gate-postgres-concurrency.spec.ts (Live PG15)' -Passed ($corRes.ExitCode -eq 0 -and ($corRes.Stdout + $corRes.Stderr) -notmatch 'skipped') -ExitCode $corRes.ExitCode -Detail 'Concurrency allocator on live PG15' -FullOutput ($corRes.Stdout + "`n" + $corRes.Stderr)

        # 3. Provision gms_test_upgrade: apply 27 baseline migrations -> seed historical records -> apply migrations 28..30 -> run gate-postgres-populated-upgrade.spec.ts
        $upgUrl = "postgresql://${PgUser}:${PgPass}@127.0.0.1:${Port}/gms_test_upgrade?schema=public"
        [void](Exec-Pg -Db 'gms_test_upgrade' -Sql @'
CREATE TABLE "_prisma_migrations" (
  "id" VARCHAR(36) PRIMARY KEY, "checksum" VARCHAR(64) NOT NULL, "finished_at" TIMESTAMPTZ,
  "migration_name" VARCHAR(255) NOT NULL, "logs" TEXT, "rolled_back_at" TIMESTAMPTZ,
  "started_at" TIMESTAMPTZ NOT NULL DEFAULT now(), "applied_steps_count" INTEGER NOT NULL DEFAULT 1
);
'@)
        $allMigDirs = @(Get-ChildItem -Path (Join-Path $BackendDir 'prisma\migrations') -Directory | Sort-Object Name)
        $base27 = $allMigDirs | Select-Object -First 27
        $sb27 = [System.Text.StringBuilder]::new()
        foreach ($m in $base27) {
            $sqlF = Join-Path $m.FullName 'migration.sql'
            if (Test-Path $sqlF) {
                [void]$sb27.AppendLine([System.IO.File]::ReadAllText($sqlF))
                $hash = (Get-FileHash -LiteralPath $sqlF -Algorithm SHA256).Hash.ToLowerInvariant()
                $mid = [Guid]::NewGuid().ToString()
                [void]$sb27.AppendLine("INSERT INTO `"_prisma_migrations`" (id, checksum, finished_at, migration_name, applied_steps_count) VALUES ('$mid', '$hash', now(), '$($m.Name)', 1);")
            }
        }
        [void](Exec-Pg -Db 'gms_test_upgrade' -Sql $sb27.ToString())
        $fixUpg = 'FIXTURE-UPGRADE-POPULATED-01'
        $envUpg = 'TEST-INTEGRATION-3C'
        $dKey = Get-Date -Format 'yyyyMMdd'
        [void](Exec-Pg -Db 'gms_test_upgrade' -Sql @"
INSERT INTO "AppSetting" (id, key, value, "createdAt", "updatedAt") VALUES
  ('set-fixture-uuid', 'FIXTURE_ISOLATION_UUID', '$fixUpg', NOW(), NOW()),
  ('set-env-id', 'ENVIRONMENT_ID', '$envUpg', NOW(), NOW()),
  ('set-sys-stage', 'SYSTEM_STAGE', 'TEST', NOW(), NOW()),
  ('set-install-uuid', 'INSTALLATION_UUID', 'GMS-TEST-UPGRADE-UUID', NOW(), NOW())
ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value;
INSERT INTO "User" (id, email, username, password, name, role, "isActive", "tokenVersion", "createdAt", "updatedAt")
VALUES ('usr-operator-drill', 'operator@gms.test', 'gateop', '`$argon2id`$v=19`$m=65536,t=3,p=4`$dummyhash', 'Gate Operator Drill', 'SECURITY', true, 0, NOW(), NOW()) ON CONFLICT (id) DO NOTHING;
INSERT INTO "Transaction" (id, "transactionNumber", "plateNumber", "plateNumberNormalized", "driverName", "driverPhone", "vendorName", "vehicleType", "processType", "cargoType", "cargoSubType", "cargoProcessType", status, "grossWeight", "tareWeight", "netWeight", "createdById", "createdAt", "updatedAt", revision) VALUES
  ('tx-hist-001', 'GMS-${dKey}-0001', 'B 1111 AAA', 'B1111AAA', 'Driver One', '0811111111', 'PT Vendor Alpha', 'Truck', 'GBB', 'Raw Material', 'Kopi', 'INBOUND', 'COMPLETED', 12000, 4000, 8000, 'usr-operator-drill', NOW(), NOW(), 1),
  ('tx-hist-002', 'GMS-${dKey}-0002', 'B 2222 BBB', 'B2222BBB', 'Driver Two', '0822222222', 'PT Vendor Beta', 'Truck', 'GBB', 'Raw Material', 'Kopi', 'INBOUND', 'COMPLETED', 13000, 4500, 8500, 'usr-operator-drill', NOW(), NOW(), 1),
  ('tx-hist-005', 'GMS-${dKey}-0005', 'B 5555 EEE', 'B5555EEE', 'Driver Five', '0855555555', 'PT Vendor Epsilon', 'Truck', 'GBB', 'Raw Material', 'Kopi', 'INBOUND', 'COMPLETED', 16000, 5000, 11000, 'usr-operator-drill', NOW(), NOW(), 1)
ON CONFLICT (id) DO NOTHING;
"@)
        $env:DATABASE_URL = $upgUrl
        $mig3 = Invoke-GmsNativeProcess -FilePath 'npx.cmd' -ArgumentList @('prisma', 'migrate', 'deploy') -WorkingDirectory $BackendDir -TimeoutMs 120000
        if ($mig3.ExitCode -ne 0) { throw "prisma migrate deploy failed upgrading gms_test_upgrade: $($mig3.Stderr)" }

        $env:DATABASE_URL_TEST = $upgUrl
        $env:GMS_FIXTURE_ISOLATION_UUID = $fixUpg
        $env:GMS_ENVIRONMENT_ID = $envUpg
        $upgRes = Invoke-GmsNativeProcess -FilePath 'npx.cmd' -ArgumentList @('jest', 'src/gate/gate-postgres-populated-upgrade.spec.ts', '--runInBand') -WorkingDirectory $BackendDir -TimeoutMs 120000
        Record-Suite -Name 'gate-postgres-populated-upgrade.spec.ts (Live PG15 Populated Upgrade)' -Passed ($upgRes.ExitCode -eq 0 -and ($upgRes.Stdout + $upgRes.Stderr) -notmatch 'skipped') -ExitCode $upgRes.ExitCode -Detail 'Populated 27->30 migration upgrade + concurrency on live PG15' -FullOutput ($upgRes.Stdout + "`n" + $upgRes.Stderr)
    } finally {
        Pop-Location
    }

    [pscustomobject]@{
        timestamp = (Get-Date).ToString('o')
        runId = $RunId
        pg15Image = $Pg15Img
        status = if ($script:AnyFailure) { 'FAILED' } else { 'PASSED' }
        suites = $Results
    } | ConvertTo-Json -Depth 5 | Set-Content -Path $EvidencePath -Encoding UTF8

    if ($script:AnyFailure) {
        Write-Host "`nOne or more live PostgreSQL suites FAILED!" -ForegroundColor Red
        exit 1
    }
    Write-Host "`nALL $($Results.Count) live PostgreSQL integration & E2E suites PASSED!" -ForegroundColor Green
    exit 0
} finally {
    foreach ($k in $PrevEnv.Keys) {
        if ($null -eq $PrevEnv[$k]) { Remove-Item "Env:$k" -ErrorAction SilentlyContinue } else { Set-Item "Env:$k" $PrevEnv[$k] }
    }
    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('rm', '-f', '-v', $Container) -TimeoutMs 15000)
    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('volume', 'rm', '-f', $Volume) -TimeoutMs 15000)
    if (Test-Path -LiteralPath $PgShimDir) { Remove-Item -LiteralPath $PgShimDir -Recurse -Force -ErrorAction SilentlyContinue }
}
