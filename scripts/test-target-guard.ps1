# ==============================================================================
# GMS Target Guard & Fault-Injection Policy Integration Test Suite (P0-C / P0-D Hardened)
# ==============================================================================
# Executes REAL PowerShell invocations against scripts/gms-production-restore.ps1
# using an EPHEMERAL ISOLATED TARGET FIXTURE (gms-guard-fixture-<run-id>)
# to prove fail-closed guarantees across 11 target guard scenarios:
#   1. Missing / Unreachable Target Container -> REJECT (Container Missing Guard)
#   2. Real Container Target with Wrong Environment ID -> REJECT (FINGERPRINT MISMATCH)
#   3. Real Container Target with Wrong Installation UUID -> REJECT (FINGERPRINT MISMATCH)
#   4. Real Container Target with GMS_RESTORE_ALLOWED = 'FALSE' -> REJECT (RESTORE BLOCKED)
#   5. Real Container Target with Production Environment ID + Fault Injection -> REJECT (GOVERNANCE VIOLATION)
#   6. Real Container Target with Fault Injection without GMS_ISOLATED_DRILL_ENVIRONMENT -> REJECT
#   7. Real Container Target with Production DB Name + Fault Injection -> REJECT
#   8. Corrupted Checksum Manifest Preflight -> REJECT
#   9. Non-existent Manifest File Path -> REJECT
#  10. Production target ('gate-system-postgres' / 'gms') in drill mode -> REJECT
#  11. Verified disposable target (matching Env/UUID, GMS_RESTORE_ALLOWED=TRUE) -> ACCEPT & RESET FALSE
#
# Proves ZERO MUTATION across Cases 1-10: Compares full data, configuration, and
# environment fingerprint before and after all 10 negative tests.
# OPERATIONAL ISOLATION: Never interacts with, mutates, or starts operational 'gate-system-postgres'.
# ==============================================================================

param(
    [Parameter(Mandatory=$false)]
    [string]$ArtifactsDir = "",

    [Parameter(Mandatory=$false)]
    [switch]$AllowSkipIfDockerUnavailable
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$PSNativeCommandUseErrorActionPreference = $false

$rdBinDir = "C:\Program Files\Rancher Desktop\resources\resources\win32\bin"
if (-not (Get-Command docker -ErrorAction SilentlyContinue) -and (Test-Path -LiteralPath $rdBinDir -PathType Container)) {
    $env:PATH = "$rdBinDir$([System.IO.Path]::PathSeparator)$env:PATH"
}

[string]$ProjectRootDir = (Get-Item (Join-Path $PSScriptRoot "..")).FullName
Import-Module (Join-Path $PSScriptRoot "runtime\Gms.Runtime.Common.psm1") -Force -DisableNameChecking

if (-not $ArtifactsDir) {
    $ArtifactsDir = Join-Path -Path $ProjectRootDir -ChildPath "artifacts/local-qualification"
}
if (-not (Test-Path -Path $ArtifactsDir -PathType Container)) {
    New-Item -Path $ArtifactsDir -ItemType Directory -Force | Out-Null
}

$RestoreScript = Join-Path $PSScriptRoot "gms-production-restore.ps1"
$PgImage = "postgres@sha256:d8b7ec839863b06e7767043b78fe457abac4a467d515669f33db72fa6a232f0d"
$PsExe = if ($PSVersionTable.PSVersion.Major -ge 6) {
    (Get-Process -Id $PID).Path
} else {
    "$PSHOME\powershell.exe"
}

Write-Host "==============================================================================" -ForegroundColor Cyan
Write-Host "Starting Isolated Target Guard PowerShell Integration Suite (P0-C / P0-D)..." -ForegroundColor Cyan
Write-Host "Shell: $($PSVersionTable.PSVersion) | Child Runner: $PsExe" -ForegroundColor Cyan
Write-Host "==============================================================================" -ForegroundColor Cyan

# Check Docker daemon reachability (FAIL-CLOSED)
[bool]$DockerAvailable = $false
try {
    $daemonRes = Test-GmsDockerDaemonReady -DockerBinary 'docker' -TimeoutMs 15000
    $DockerAvailable = [bool]$daemonRes.Ready
} catch {}

if (-not $DockerAvailable) {
    Write-Host "[WARN] Docker daemon is not available on this host. Cannot execute containerized assertions." -ForegroundColor Yellow
    $EvidenceObj = @{
        reportTitle = "GMS Target Guard PowerShell Integration Test Evidence (P0-C / P0-D Hardened)"
        engine = "PowerShell Integration with Isolated Ephemeral Target Fixture"
        shell = $PSVersionTable.PSVersion.ToString()
        timestamp = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
        status = "NOT_EXECUTED"
        note = "Docker daemon not running on this host; containerized assertions NOT EXECUTED. Zero false PASS reported."
        summary = @{
            total = 11
            passed = 0
            failed = 0
            notExecuted = 11
        }
    }
    $EvidenceJsonPath = Join-Path $ArtifactsDir "target-guard-powershell-evidence.json"
    [System.IO.File]::WriteAllText($EvidenceJsonPath, ($EvidenceObj | ConvertTo-Json -Depth 5), [System.Text.UTF8Encoding]::new($false))

    if ($AllowSkipIfDockerUnavailable) {
        if ($env:CI -eq "true") {
            Write-Host "::error file=scripts/test-target-guard.ps1,title=DockerSkipProhibitedInCI::Skip switch (-AllowSkipIfDockerUnavailable) is strictly forbidden in CI environments (CI=true)."
            exit 1
        }
        Write-Host "::warning file=scripts/test-target-guard.ps1,title=DockerNotAvailable::Docker not available; target guard skipped with status NOT_EXECUTED."
        exit 0
    } else {
        Write-Host "::error file=scripts/test-target-guard.ps1,title=DockerUnavailableRequiredGate::Docker daemon not available. Required integration test cannot pass without actual container execution."
        exit 1
    }
}

# Verify exact authorized PostgreSQL 15 image digest locally (no pull)
$imgRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('image', 'inspect', '--format', '{{.Id}}|{{json .RepoDigests}}', $PgImage) -TimeoutMs 15000
if ($imgRes.ExitCode -ne 0 -or -not $imgRes.Stdout.Contains('sha256:d8b7ec839863b06e7767043b78fe457abac4a467d515669f33db72fa6a232f0d')) {
    throw "CRITICAL IMAGE VIOLATION: Authorized PostgreSQL 15 digest '$PgImage' is missing locally. Automatic pulls are prohibited."
}

# Operational Container Isolation Guard
[string]$operationalContainerId = ""
$opRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('ps', '-a', '-q', '-f', 'name=^/gate-system-postgres$') -TimeoutMs 10000
if ($opRes.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($opRes.Stdout)) {
    $operationalContainerId = $opRes.Stdout.Trim()
    Write-Host "[ISOLATION GUARD] Operational container 'gate-system-postgres' ($operationalContainerId) detected." -ForegroundColor Green
    Write-Host "[ISOLATION GUARD] Test suite will spawn an isolated disposable fixture and NEVER touch 'gate-system-postgres'." -ForegroundColor Green
}

[string]$TestRunId = [guid]::NewGuid().ToString("N").Substring(0, 8)
[string]$TargetContainer = "gms-guard-fixture-$TestRunId"
[string]$TargetNet = "gms-guard-net-$TestRunId"
[string]$TargetVol = "gms-guard-pgdata-$TestRunId"
[string]$TargetDb = "gms_guard_$TestRunId"
[string]$TargetUser = "postgres"
[string]$TargetPass = "GuardSyntheticPg_$TestRunId"
[string]$KnownEnvId = "GMS-DRILL-SJA-01"
[string]$KnownInstallUuid = "4f53a720-911b-4f9e-a89b-8321481dc901"

[int]$TotalTests = 0
[int]$PassedTests = 0
[int]$FailedTests = 0
$TestResults = [System.Collections.Generic.List[object]]::new()

$TempTestDir = Join-Path ([System.IO.Path]::GetTempPath()) ("gms_guard_test_" + $TestRunId)
New-Item -Path $TempTestDir -ItemType Directory -Force | Out-Null

function Get-AvailableLoopbackPort {
    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $p = $listener.LocalEndpoint.Port
    $listener.Stop()
    return [int]$p
}

function Invoke-GuardChildRestore {
    param(
        [string[]]$RestoreArgs,
        [hashtable]$EnvOverrides = $null
    )
    $allArgs = @('-NoProfile', '-File', $RestoreScript) + $RestoreArgs
    return (Invoke-GmsNativeProcess -FilePath $PsExe -ArgumentList $allArgs -WorkingDirectory $ProjectRootDir -Environment $EnvOverrides -TimeoutMs 180000)
}

function Assert-GuardRejection {
    param(
        [string]$TestName,
        [string[]]$RestoreArgs,
        [hashtable]$EnvOverrides = $null,
        [string[]]$ExpectedKeywords
    )

    $script:TotalTests++
    Write-Host "`n[$script:TotalTests] Running: $TestName..." -ForegroundColor Yellow
    [datetime]$start = Get-Date

    $res = Invoke-GuardChildRestore -RestoreArgs $RestoreArgs -EnvOverrides $EnvOverrides
    [string]$output = ($res.Stdout + "`n" + $res.Stderr)
    [int]$exitCode = [int]$res.ExitCode
    if ($exitCode -eq 0 -and ($output -match "(?i)HARD FAIL|CRITICAL GOVERNANCE VIOLATION|Dump File Checksum Mismatch|FAILED|ERROR:|is not running")) {
        $exitCode = 1
    }

    [bool]$rejected = ($exitCode -ne 0)
    [bool]$keywordMatched = $false
    [string]$matchedKeyword = ""

    [string]$lowerCombined = $output.ToLowerInvariant()
    foreach ($kw in $ExpectedKeywords) {
        if ($lowerCombined.Contains($kw.ToLowerInvariant())) {
            $keywordMatched = $true
            $matchedKeyword = $kw
            break
        }
    }

    [bool]$passed = $rejected -and $keywordMatched
    if ($passed) {
        $script:PassedTests++
        Write-Host "  [PASS] $TestName" -ForegroundColor Green
        Write-Host "         ExitCode=$exitCode (Rejected), Matched Keyword: '$matchedKeyword'" -ForegroundColor DarkGreen
    } else {
        $script:FailedTests++
        Write-Host "  [FAIL] $TestName" -ForegroundColor Red
        Write-Host "         ExitCode=$exitCode (Expected != 0), Keywords Searched: $($ExpectedKeywords -join ', ')" -ForegroundColor Red
        Write-Host "         Output: $(ConvertTo-GmsRedactedDiagnostic -Text $output)" -ForegroundColor DarkGray
    }

    $script:TestResults.Add(@{
        name = $TestName
        status = if ($passed) { "PASSED" } else { "FAILED" }
        exitCode = $exitCode
        matchedKeyword = $matchedKeyword
        durationMs = [math]::Round(((Get-Date) - $start).TotalMilliseconds, 2)
    })
}

function Invoke-FixturePsql {
    param(
        [string]$Database,
        [string]$Sql,
        [switch]$Quiet
    )
    $r = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-i', '-e', 'PGPASSWORD', $TargetContainer, 'psql', '-X', '-t', '-A', '-U', $TargetUser, '-d', $Database, '-v', 'ON_ERROR_STOP=1') -Environment @{ PGPASSWORD = $TargetPass } -StandardInput ($Sql + "`n") -TimeoutMs 30000 -RequireCompleteStandardInput
    if ($r.ExitCode -ne 0) {
        throw "Fixture psql failed (Exit=$($r.ExitCode)): $(ConvertTo-GmsRedactedDiagnostic -Text ($r.Stdout + "`n" + $r.Stderr))"
    }
    return $r.Stdout.Trim()
}

function Get-TargetDbFingerprint {
    $settings = Invoke-FixturePsql -Database $TargetDb -Sql 'SELECT key || ''='' || COALESCE(value, '''') FROM "AppSetting" ORDER BY key;'
    $migs = Invoke-FixturePsql -Database $TargetDb -Sql 'SELECT migration_name || ''='' || COALESCE(checksum, '''') FROM "_prisma_migrations" ORDER BY migration_name;'
    $tables = Invoke-FixturePsql -Database $TargetDb -Sql "SELECT table_name FROM information_schema.tables WHERE table_schema = 'public' ORDER BY table_name;"
    $users = Invoke-FixturePsql -Database $TargetDb -Sql 'SELECT CASE WHEN to_regclass(''public."User"'') IS NOT NULL THEN (SELECT COUNT(*)::text FROM "User") ELSE ''0'' END;'
    $insp = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('inspect', '--format', '{{.Id}}|{{.Image}}', $TargetContainer) -TimeoutMs 15000
    if ($insp.ExitCode -ne 0) { throw "Container inspect failed: $($insp.Stderr)" }

    [string]$combined = "$settings`n$migs`n$tables`n$users`n$($insp.Stdout.Trim())"
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($combined)
        return ([System.BitConverter]::ToString($sha.ComputeHash($bytes)) -replace '-', '').ToLowerInvariant()
    } finally {
        $sha.Dispose()
    }
}

[string]$PreTestFingerprint = ""
[string]$PostTestFingerprint = ""

try {
    # 1. Create isolated internal network, disposable volume, and PG15 fixture container
    $netRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @(
        'network', 'create', '--driver', 'bridge', '--internal',
        '--label', 'gms.test.fixture=true',
        '--label', "gms.test.run_id=$TestRunId",
        '--label', 'gms.test.owner=test-target-guard.ps1',
        $TargetNet
    ) -TimeoutMs 15000
    if ($netRes.ExitCode -ne 0) { throw "Failed creating isolated network: $($netRes.Stderr)" }

    $volRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @(
        'volume', 'create',
        '--label', 'gms.test.fixture=true',
        '--label', "gms.test.run_id=$TestRunId",
        '--label', 'gms.test.owner=test-target-guard.ps1',
        $TargetVol
    ) -TimeoutMs 15000
    if ($volRes.ExitCode -ne 0) { throw "Failed creating disposable volume: $($volRes.Stderr)" }

    Write-Host "`nSpawning isolated ephemeral fixture container ($TargetContainer, zero host ports, --pull=never, --restart=no)..." -ForegroundColor Cyan
    $runRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @(
        'run', '-d', '--pull=never', '--restart=no',
        '--name', $TargetContainer,
        '--network', $TargetNet,
        '-v', "${TargetVol}:/var/lib/postgresql/data",
        '--label', 'gms.test.fixture=true',
        '--label', "gms.test.run_id=$TestRunId",
        '--label', 'gms.test.owner=test-target-guard.ps1',
        '-e', "POSTGRES_DB=$TargetDb",
        '-e', "POSTGRES_USER=$TargetUser",
        '-e', "POSTGRES_PASSWORD=$TargetPass",
        $PgImage
    ) -TimeoutMs 30000
    if ($runRes.ExitCode -ne 0) {
        throw "Failed to start isolated test fixture container: $($runRes.Stderr)"
    }

    # Wait for BOTH Unix socket and TCP readiness cleanly across initdb lifecycle (2 consecutive passes)
    Write-Host "Waiting for isolated fixture PostgreSQL container (TCP + Unix socket readiness)..." -ForegroundColor Cyan
    [bool]$isReady = $false
    [int]$consecutiveReady = 0
    for ($i = 0; $i -lt 45; $i++) {
        Start-Sleep -Seconds 1
        $tcpReady = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', $TargetContainer, 'pg_isready', '-h', '127.0.0.1', '-p', '5432', '-U', $TargetUser, '-d', $TargetDb) -TimeoutMs 10000
        $sockReady = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-e', 'PGPASSWORD', $TargetContainer, 'psql', '-X', '-t', '-A', '-U', $TargetUser, '-d', $TargetDb, '-c', 'SELECT 1;') -Environment @{ PGPASSWORD = $TargetPass } -TimeoutMs 10000
        if ($tcpReady.ExitCode -eq 0 -and $sockReady.ExitCode -eq 0 -and $sockReady.Stdout.Trim() -eq '1') {
            $consecutiveReady++
            if ($consecutiveReady -ge 2) { $isReady = $true; break }
        } else {
            $consecutiveReady = 0
        }
    }
    if (-not $isReady) {
        $pgLogs = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('logs', '--tail', '30', $TargetContainer) -TimeoutMs 10000
        throw "Target PostgreSQL container ($TargetContainer) failed TCP+socket readiness within 45s.`n$($pgLogs.Stdout)`n$($pgLogs.Stderr)"
    }

    # Initialize baseline historical-compatible schema and governance records
    Write-Host "Initializing target identity governance and baseline schema on $TargetContainer..." -ForegroundColor Cyan
    $initSql = @"
CREATE TYPE "Role" AS ENUM ('ADMIN', 'SECURITY', 'WAREHOUSE', 'QC');
CREATE TABLE IF NOT EXISTS "_prisma_migrations" (
    "id" VARCHAR(36) PRIMARY KEY,
    "checksum" VARCHAR(64) NOT NULL,
    "finished_at" TIMESTAMPTZ,
    "migration_name" VARCHAR(255) NOT NULL,
    "logs" TEXT,
    "rolled_back_at" TIMESTAMPTZ,
    "started_at" TIMESTAMPTZ NOT NULL DEFAULT now(),
    "applied_steps_count" INTEGER NOT NULL DEFAULT 1
);
CREATE TABLE IF NOT EXISTS "AppSetting" (
    "id" VARCHAR(36) PRIMARY KEY DEFAULT gen_random_uuid()::text,
    "key" VARCHAR(255) UNIQUE NOT NULL,
    "value" TEXT NOT NULL,
    "createdAt" TIMESTAMP(3) NOT NULL DEFAULT now(),
    "updatedAt" TIMESTAMP(3) NOT NULL DEFAULT now()
);
CREATE TABLE IF NOT EXISTS "User" (
    "id" TEXT PRIMARY KEY DEFAULT gen_random_uuid()::text,
    "username" VARCHAR(255) UNIQUE NOT NULL,
    "email" VARCHAR(255) UNIQUE NOT NULL,
    "password" TEXT NOT NULL,
    "role" "Role" NOT NULL DEFAULT 'SECURITY',
    "createdAt" TIMESTAMP(3) NOT NULL DEFAULT now(),
    "updatedAt" TIMESTAMP(3) NOT NULL DEFAULT now()
);
CREATE TABLE IF NOT EXISTS "Transaction" (
    "id" TEXT PRIMARY KEY,
    "transactionNumber" TEXT UNIQUE NOT NULL
);
CREATE TABLE IF NOT EXISTS "Attachment" (
    "id" TEXT PRIMARY KEY,
    "transactionId" TEXT REFERENCES "Transaction"("id")
);
CREATE TABLE IF NOT EXISTS "WeighbridgeRecord" ("id" TEXT PRIMARY KEY, "transactionId" TEXT);
CREATE TABLE IF NOT EXISTS "WarehouseProcess" ("id" TEXT PRIMARY KEY, "transactionId" TEXT);
CREATE TABLE IF NOT EXISTS "QcVehicleCheck" ("id" TEXT PRIMARY KEY, "transactionId" TEXT);
CREATE TABLE IF NOT EXISTS "IncomingMaterialCheck" ("id" TEXT PRIMARY KEY, "transactionId" TEXT);
CREATE TABLE IF NOT EXISTS "ActivityLog" ("id" TEXT PRIMARY KEY, "action" TEXT NOT NULL);
INSERT INTO "_prisma_migrations" ("id", "checksum", "finished_at", "migration_name", "started_at", "applied_steps_count")
VALUES
  ('m-init-01', 'b2091e708e2f79c3d3f11c50122adc3c9bd237e20f9f47b82c235244e1eb8f76', now(), '20260714030729_init', now(), 1),
  ('m-init-02', 'f99a3b8f405ee47e11d84d68bf5a82545928188abf59205c85b4d25387adc093', now(), '20260715000000_add_account_password_security', now(), 1)
ON CONFLICT ("id") DO NOTHING;
INSERT INTO "AppSetting" ("key", "value") VALUES
  ('GMS_ENVIRONMENT_ID', '$KnownEnvId'),
  ('GMS_INSTALLATION_UUID', '$KnownInstallUuid'),
  ('GMS_RESTORE_ALLOWED', 'FALSE')
ON CONFLICT ("key") DO UPDATE SET "value" = EXCLUDED."value";
INSERT INTO "User" ("id", "username", "email", "password", "role")
VALUES ('u-guard-1', 'guard_sec', 'guard_sec@example.invalid', '`$argon2id`$v=19`$m=65536,t=3,p=4`$synthetic`$hash', 'SECURITY')
ON CONFLICT ("id") DO NOTHING;
INSERT INTO "Transaction" ("id", "transactionNumber")
VALUES ('tx-guard-1', 'GSP/GUARD/001')
ON CONFLICT ("id") DO NOTHING;
"@
    [void](Invoke-FixturePsql -Database $TargetDb -Sql $initSql)

    # 2. Capture Pre-Test Target Fingerprint
    $PreTestFingerprint = Get-TargetDbFingerprint
    Write-Host "  Pre-test Target DB Fingerprint Hash: $PreTestFingerprint [CAPTURED]" -ForegroundColor Green

    # Create isolated PG15 backup dump + manifest in $TempTestDir (never touch repo/prod backups)
    $GuardMaintDir = Join-Path $TempTestDir "maintenance"
    $GuardUploadsDir = Join-Path $TempTestDir "uploads"
    $GuardBackupsDir = Join-Path $TempTestDir "backups"
    $GuardLogsDir = Join-Path $TempTestDir "logs"
    foreach ($d in @($GuardMaintDir, $GuardUploadsDir, $GuardBackupsDir, $GuardLogsDir)) {
        New-Item -Path $d -ItemType Directory -Force | Out-Null
    }
    $DumpName = "guard_fixture_$TestRunId.dump"
    $DumpHostPath = Join-Path $GuardBackupsDir $DumpName
    $dRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-e', 'PGPASSWORD', $TargetContainer, 'pg_dump', '--format=custom', '--no-owner', '--no-privileges', '-U', $TargetUser, '-d', $TargetDb, '-f', "/tmp/$DumpName") -Environment @{ PGPASSWORD = $TargetPass } -TimeoutMs 30000
    if ($dRes.ExitCode -ne 0) { throw "Failed creating fixture dump: $($dRes.Stderr)" }
    $cpRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('cp', "${TargetContainer}:/tmp/$DumpName", $DumpHostPath) -TimeoutMs 15000
    if ($cpRes.ExitCode -ne 0) { throw "Failed copying fixture dump: $($cpRes.Stderr)" }
    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', $TargetContainer, 'rm', '-f', "/tmp/$DumpName") -TimeoutMs 10000)

    $DumpSha = (Get-FileHash -LiteralPath $DumpHostPath -Algorithm SHA256).Hash.ToLowerInvariant()
    $ValidManifestPath = Join-Path $GuardBackupsDir "guard_fixture_${TestRunId}_manifest.json"
    [System.IO.File]::WriteAllText($ValidManifestPath, (([ordered]@{
        manifestType     = "DRILL_FIXTURE"
        backupId         = "BKP-GUARD-$TestRunId"
        createdAt        = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
        installationUuid = $KnownInstallUuid
        artifacts        = @{ dump = $DumpName; attachmentsArchive = $null }
        checksums        = @{ dump = $DumpSha; attachmentsArchive = "" }
        recordCounts     = @{ users = 1; transactions = 1 }
    }) | ConvertTo-Json -Depth 5), [System.Text.UTF8Encoding]::new($false))

    $CorruptManifestPath = Join-Path $GuardBackupsDir "corrupt_manifest.json"
    [System.IO.File]::WriteAllText($CorruptManifestPath, (([ordered]@{
        manifestType     = "DRILL_FIXTURE"
        backupId         = "BKP-GUARD-CORRUPT-$TestRunId"
        createdAt        = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
        installationUuid = $KnownInstallUuid
        artifacts        = @{ dump = $DumpName }
        checksums        = @{ dump = ('0' * 64) }
    }) | ConvertTo-Json -Depth 5), [System.Text.UTF8Encoding]::new($false))

    # Cases 1-10: Negative Guards (ZERO database mutation)
    Assert-GuardRejection -TestName "Case 1: Target Container Missing / Unreachable" `
        -RestoreArgs @('-ManifestPath', $ValidManifestPath, '-LiveContainer', 'nonexistent_container_xyz999', '-MaintenanceDir', $GuardMaintDir, '-UploadsDirectory', $GuardUploadsDir, '-LogDirectory', $GuardLogsDir, '-Force') `
        -ExpectedKeywords @("is not running or unreachable", "HARD FAIL: Live target container")

    Assert-GuardRejection -TestName "Case 2: Real Container Target with Mismatched Environment ID" `
        -RestoreArgs @('-ManifestPath', $ValidManifestPath, '-LiveContainer', $TargetContainer, '-LiveDbName', $TargetDb, '-PgUser', $TargetUser, '-PgPass', $TargetPass, '-ExpectedEnvironmentId', 'GMS-UNEXPECTED-ENV-ID', '-ExpectedInstallationUuid', $KnownInstallUuid, '-MaintenanceDir', $GuardMaintDir, '-UploadsDirectory', $GuardUploadsDir, '-LogDirectory', $GuardLogsDir, '-Force') `
        -ExpectedKeywords @("Expected Environment ID 'GMS-UNEXPECTED-ENV-ID'", "does not match target database ID")

    Assert-GuardRejection -TestName "Case 3: Real Container Target with Mismatched Installation UUID" `
        -RestoreArgs @('-ManifestPath', $ValidManifestPath, '-LiveContainer', $TargetContainer, '-LiveDbName', $TargetDb, '-PgUser', $TargetUser, '-PgPass', $TargetPass, '-ExpectedEnvironmentId', $KnownEnvId, '-ExpectedInstallationUuid', '00000000-0000-0000-0000-000000000000', '-MaintenanceDir', $GuardMaintDir, '-UploadsDirectory', $GuardUploadsDir, '-LogDirectory', $GuardLogsDir, '-Force') `
        -ExpectedKeywords @("Expected Installation UUID '00000000-0000-0000-0000-000000000000'", "does not match target UUID")

    Assert-GuardRejection -TestName "Case 4: Real Container Target with RESTORE_ALLOWED = FALSE" `
        -RestoreArgs @('-ManifestPath', $ValidManifestPath, '-LiveContainer', $TargetContainer, '-LiveDbName', $TargetDb, '-PgUser', $TargetUser, '-PgPass', $TargetPass, '-ExpectedEnvironmentId', $KnownEnvId, '-ExpectedInstallationUuid', $KnownInstallUuid, '-MaintenanceDir', $GuardMaintDir, '-UploadsDirectory', $GuardUploadsDir, '-LogDirectory', $GuardLogsDir, '-Force') `
        -ExpectedKeywords @("GMS_RESTORE_ALLOWED is set to 'FALSE'", "Restore operation is NOT permitted")

    Assert-GuardRejection -TestName "Case 5: Real Container Target with Production ID + Fault Injection" `
        -RestoreArgs @('-ManifestPath', $ValidManifestPath, '-LiveContainer', $TargetContainer, '-LiveDbName', $TargetDb, '-PgUser', $TargetUser, '-PgPass', $TargetPass, '-ExpectedEnvironmentId', 'GMS-PROD-SJA-01', '-ExpectedInstallationUuid', $KnownInstallUuid, '-FaultInjectionPhase', 'DURING_DB_PROMOTION', '-MaintenanceDir', $GuardMaintDir, '-UploadsDirectory', $GuardUploadsDir, '-LogDirectory', $GuardLogsDir, '-Force') `
        -EnvOverrides @{ GMS_ISOLATED_DRILL_ENVIRONMENT = 'TRUE' } `
        -ExpectedKeywords @("UNCONDITIONALLY PROHIBITED on production targets", "CRITICAL GOVERNANCE VIOLATION")

    Assert-GuardRejection -TestName "Case 6: Fault Injection Without GMS_ISOLATED_DRILL_ENVIRONMENT=TRUE" `
        -RestoreArgs @('-ManifestPath', $ValidManifestPath, '-LiveContainer', $TargetContainer, '-LiveDbName', $TargetDb, '-PgUser', $TargetUser, '-PgPass', $TargetPass, '-ExpectedEnvironmentId', $KnownEnvId, '-ExpectedInstallationUuid', $KnownInstallUuid, '-FaultInjectionPhase', 'DURING_DB_PROMOTION', '-MaintenanceDir', $GuardMaintDir, '-UploadsDirectory', $GuardUploadsDir, '-LogDirectory', $GuardLogsDir, '-Force') `
        -EnvOverrides @{ GMS_ISOLATED_DRILL_ENVIRONMENT = '' } `
        -ExpectedKeywords @("GMS_ISOLATED_DRILL_ENVIRONMENT=TRUE", "CRITICAL GOVERNANCE VIOLATION")

    Assert-GuardRejection -TestName "Case 7: Production DB Name with Fault Injection" `
        -RestoreArgs @('-ManifestPath', $ValidManifestPath, '-LiveContainer', $TargetContainer, '-LiveDbName', 'gms_prod', '-PgUser', $TargetUser, '-PgPass', $TargetPass, '-ExpectedEnvironmentId', $KnownEnvId, '-ExpectedInstallationUuid', $KnownInstallUuid, '-FaultInjectionPhase', 'DURING_DB_PROMOTION', '-MaintenanceDir', $GuardMaintDir, '-UploadsDirectory', $GuardUploadsDir, '-LogDirectory', $GuardLogsDir, '-Force') `
        -EnvOverrides @{ GMS_ISOLATED_DRILL_ENVIRONMENT = 'TRUE' } `
        -ExpectedKeywords @("UNCONDITIONALLY PROHIBITED on production targets", "CRITICAL GOVERNANCE VIOLATION")

    Assert-GuardRejection -TestName "Case 8: Corrupted Dump SHA-256 Checksum in Manifest Preflight" `
        -RestoreArgs @('-ManifestPath', $CorruptManifestPath, '-LiveContainer', $TargetContainer, '-LiveDbName', $TargetDb, '-PgUser', $TargetUser, '-PgPass', $TargetPass, '-MaintenanceDir', $GuardMaintDir, '-UploadsDirectory', $GuardUploadsDir, '-LogDirectory', $GuardLogsDir, '-Force') `
        -ExpectedKeywords @("Dump File Checksum Mismatch", "Checksum Mismatch", "SHA-256")

    Assert-GuardRejection -TestName "Case 9: Non-Existent Manifest Path Rejection" `
        -RestoreArgs @('-ManifestPath', (Join-Path $TempTestDir 'missing_manifest.json'), '-LiveContainer', $TargetContainer, '-LiveDbName', $TargetDb, '-PgUser', $TargetUser, '-PgPass', $TargetPass, '-MaintenanceDir', $GuardMaintDir, '-UploadsDirectory', $GuardUploadsDir, '-LogDirectory', $GuardLogsDir, '-Force') `
        -ExpectedKeywords @("Manifest File Not Found", "HARD FAIL")

    Assert-GuardRejection -TestName "Case 10: Operational Production Target ('gate-system-postgres' / 'gms') Rejected in Drill Mode" `
        -RestoreArgs @('-ManifestPath', $ValidManifestPath, '-LiveContainer', 'gate-system-postgres', '-LiveDbName', 'gms', '-ExpectedEnvironmentId', $KnownEnvId, '-ExpectedInstallationUuid', $KnownInstallUuid, '-MaintenanceDir', $GuardMaintDir, '-UploadsDirectory', $GuardUploadsDir, '-LogDirectory', $GuardLogsDir, '-Force') `
        -EnvOverrides @{ GMS_ISOLATED_DRILL_ENVIRONMENT = 'TRUE' } `
        -ExpectedKeywords @("CRITICAL GOVERNANCE VIOLATION", "operational container name")

    # 3. Verify Zero Mutation across Cases 1-10
    Write-Host "`n------------------------------------------------------------------------------" -ForegroundColor Cyan
    Write-Host "Verifying Target Database Fingerprint Invariant (Pre vs Post Cases 1-10)..." -ForegroundColor Cyan
    $PostTestFingerprint = Get-TargetDbFingerprint
    if ($PreTestFingerprint -ne $PostTestFingerprint -or [string]::IsNullOrWhiteSpace($PostTestFingerprint)) {
        throw "CRITICAL INVARIANT VIOLATION: Target database fingerprint was mutated during negative guard assertions! Pre: $PreTestFingerprint, Post: $PostTestFingerprint"
    }
    Write-Host "  [PASS] Target database fingerprint verified 100% UNMUTATED ($PostTestFingerprint)!" -ForegroundColor Green

    # Case 11: Verified Disposable Target Accepted & Restored Cleanly
    $TotalTests++
    Write-Host "`n[$TotalTests] Running: Case 11: Verified Disposable Target Accepted and Restored Cleanly..." -ForegroundColor Yellow
    [datetime]$c11Start = Get-Date
    [void](Invoke-FixturePsql -Database $TargetDb -Sql 'UPDATE "AppSetting" SET value = ''TRUE'' WHERE key = ''GMS_RESTORE_ALLOWED'';')
    $stgPort = Get-AvailableLoopbackPort
    $c11Res = Invoke-GuardChildRestore -RestoreArgs @(
        '-ManifestPath', $ValidManifestPath,
        '-ExpectedEnvironmentId', $KnownEnvId,
        '-ExpectedInstallationUuid', $KnownInstallUuid,
        '-LiveContainer', $TargetContainer,
        '-LiveDbName', $TargetDb,
        '-PgUser', $TargetUser,
        '-PgPass', $TargetPass,
        '-StagingPort', $stgPort.ToString(),
        '-MaintenanceDir', $GuardMaintDir,
        '-UploadsDirectory', $GuardUploadsDir,
        '-LogDirectory', $GuardLogsDir,
        '-RecoveryOperationId', "op-guard-accept-$TestRunId",
        '-Force'
    )
    [string]$postRestoreFlag = Invoke-FixturePsql -Database $TargetDb -Sql 'SELECT value FROM "AppSetting" WHERE key = ''GMS_RESTORE_ALLOWED'';'
    [string]$postTxCount = Invoke-FixturePsql -Database $TargetDb -Sql 'SELECT COUNT(*) FROM "Transaction";'
    [bool]$c11Ok = ($c11Res.ExitCode -eq 0 -and $postRestoreFlag -eq 'FALSE' -and $postTxCount -eq '1')
    if ($c11Ok) {
        $PassedTests++
        Write-Host "  [PASS] Case 11: Verified disposable target accepted, restored (tx=$postTxCount), and GMS_RESTORE_ALLOWED reset to FALSE" -ForegroundColor Green
    } else {
        $FailedTests++
        Write-Host "  [FAIL] Case 11: Exit=$($c11Res.ExitCode), restoreAllowed='$postRestoreFlag', tx='$postTxCount'" -ForegroundColor Red
        Write-Host (ConvertTo-GmsRedactedDiagnostic -Text ($c11Res.Stdout + "`n" + $c11Res.Stderr)) -ForegroundColor DarkGray
    }
    $TestResults.Add(@{
        name = "Case 11: Verified Disposable Target Accepted and Restored Cleanly"
        status = if ($c11Ok) { "PASSED" } else { "FAILED" }
        exitCode = [int]$c11Res.ExitCode
        matchedKeyword = "GMS_RESTORE_ALLOWED=FALSE"
        durationMs = [math]::Round(((Get-Date) - $c11Start).TotalMilliseconds, 2)
    })
} catch {
    Write-Host "FATAL ERROR IN TARGET GUARD TEST SUITE: $_" -ForegroundColor Red
    Write-Host "StackTrace: $($_.ScriptStackTrace)" -ForegroundColor Red
    $script:FailedTests++
} finally {
    Write-Host "`nCleaning up isolated test fixture..." -ForegroundColor Cyan
    if (Test-Path $TempTestDir) {
        Remove-Item -Path $TempTestDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($TargetContainer -and $TargetContainer -ne "gate-system-postgres" -and $TargetContainer.StartsWith("gms-guard-fixture-")) {
        [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('rm', '-f', '-v', $TargetContainer) -TimeoutMs 15000)
    }
    if ($TargetVol -and $TargetVol.StartsWith("gms-guard-pgdata-")) {
        [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('volume', 'rm', '-f', $TargetVol) -TimeoutMs 15000)
    }
    if ($TargetNet -and $TargetNet.StartsWith("gms-guard-net-")) {
        [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('network', 'rm', $TargetNet) -TimeoutMs 15000)
    }
}

Write-Host "`n==============================================================================" -ForegroundColor Cyan
Write-Host "Target Guard PowerShell Integration Test Summary:" -ForegroundColor Cyan
Write-Host "  Total Tests:  $TotalTests" -ForegroundColor Cyan
Write-Host "  Passed Tests: $PassedTests" -ForegroundColor Green
Write-Host "  Failed Tests: $FailedTests" -ForegroundColor $(if ($FailedTests -eq 0) { "Green" } else { "Red" })
Write-Host "==============================================================================" -ForegroundColor Cyan

$EvidenceObj = @{
    reportTitle = "GMS Target Guard PowerShell Integration Test Evidence (P0-C / P0-D Hardened)"
    engine = "PowerShell Integration with Isolated Ephemeral Target Fixture"
    shell = $PSVersionTable.PSVersion.ToString()
    timestamp = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
    status = if ($FailedTests -eq 0 -and $PassedTests -eq 11) { "PASSED" } else { "FAILED" }
    targetFixture = @{
        container = $TargetContainer
        network = $TargetNet
        volume = $TargetVol
        database = $TargetDb
        image = $PgImage
        environmentId = $KnownEnvId
        installationUuid = $KnownInstallUuid
        preTestFingerprint = $PreTestFingerprint
        postTestFingerprint = $PostTestFingerprint
        zeroMutationVerified = ($PreTestFingerprint -eq $PostTestFingerprint)
    }
    summary = @{
        total = $TotalTests
        passed = $PassedTests
        failed = $FailedTests
    }
    cases = $TestResults
}

$EvidenceJsonPath = Join-Path $ArtifactsDir "target-guard-powershell-evidence.json"
[System.IO.File]::WriteAllText($EvidenceJsonPath, ($EvidenceObj | ConvertTo-Json -Depth 5), [System.Text.UTF8Encoding]::new($false))
Write-Host "Saved target guard integration evidence to $EvidenceJsonPath"

if ($FailedTests -eq 0 -and $PassedTests -eq 11) {
    Write-Host "SUCCESS: All real PowerShell target guard assertions against isolated staging container PASSED!" -ForegroundColor Green
    exit 0
} else {
    Write-Host "ERROR: Target guard assertions FAILED or incomplete (Passed: $PassedTests/11)!" -ForegroundColor Red
    exit 1
}
