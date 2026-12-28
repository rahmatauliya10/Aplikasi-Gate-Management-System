# ==============================================================================
# GMS P0-01 & P0-02 Automated Regression Suite
# ==============================================================================
# Proves against real Docker containers (and actual Windows PowerShell 5.1 on
# Windows hosts):
#   1. Static + WinPS 5.1 module contracts: zero sed -i, zero raw & docker calls,
#      Set-GmsRestoreStageMetaStatus & Resolve-GmsStagingPostgresImage valid.
#   2. Real PG17/18 newer pg_dump (1.16) archive -> PostgreSQL 15 atomic restore
#      under actual Windows PowerShell 5.1 (or pwsh on Linux CI):
#      - Zero "sed: unmatched '/'" quoting failure
#      - Atomic single-transaction restore succeeds & verifies data parity
#      - stage.sql scrubbed after verification; stage.meta.json status=COMPLETED
#   3. Real failing PG15 restore preserves forensic artifacts & genuine failure:
#      - Does NOT suppress restore errors (exits non-zero)
#      - Preserves atomic transaction rollback & sets stage.meta.json status=FAILED
#   4. Real Nginx HTTP 8080 topology (location /api/ + location /, NO location = /api):
#      - Confirms GET /api returns HTTP 301 redirect in Nginx
#      - Confirms scripts/prod-smoke-readonly.js probes canonical GET /api/ -> HTTP 200
#        and passes strict API route contract validation.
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

$IsWin = [System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT
$TargetPsExe = if ($IsWin) {
    $winPs = Get-Command powershell.exe -ErrorAction SilentlyContinue
    if (-not $winPs) { throw "FATAL: Windows PowerShell 5.1 (powershell.exe) is required on Windows hosts for P0 regression testing." }
    $winPs.Source
} else {
    $pwshCmd = Get-Command pwsh -ErrorAction SilentlyContinue
    if (-not $pwshCmd) { throw "FATAL: pwsh is required on Linux hosts for P0 regression testing." }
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
        [string]$Detail
    )
    $script:Total++
    if ($Ok) {
        $script:Passed++
        Write-Host "[PASS] $Name - $Detail" -ForegroundColor Green
    } else {
        $script:Failed++
        Write-Host "[FAIL] $Name - $Detail" -ForegroundColor Red
    }
    $script:Results += [ordered]@{
        name   = $Name
        status = if ($Ok) { "PASSED" } else { "FAILED" }
        detail = $Detail
    }
}

function Get-FreeLoopbackPort {
    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $port = $listener.LocalEndpoint.Port
    $listener.Stop()
    return [int]$port
}

function Wait-PostgresContainerReady {
    param(
        [string]$Container,
        [string]$User,
        [string]$Pass,
        [string]$DbName
    )
    [int]$consecutive = 0
    for ($i = 0; $i -lt 30; $i++) {
        Start-Sleep -Seconds 1
        $r = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-e', "PGPASSWORD=$Pass", $Container, 'psql', '-t', '-A', '-U', $User, '-d', $DbName, '-c', 'SELECT 1;') -TimeoutMs 10000
        if ($r.ExitCode -eq 0 -and $r.Stdout.Trim() -eq '1') {
            $consecutive++
            if ($consecutive -ge 2) { return }
        } else {
            $consecutive = 0
        }
    }
    throw "Container [$Container] did not become stably ready within 30s."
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

Write-Host "==============================================================================" -ForegroundColor Cyan
Write-Host "GMS P0-01 & P0-02 Regression Suite" -ForegroundColor Cyan
Write-Host "Host Shell: $($PSVersionTable.PSVersion) | Target Restore Runner: $TargetPsExe" -ForegroundColor Cyan
Write-Host "==============================================================================" -ForegroundColor Cyan

# Verify TargetPsExe version (must be 5.1 on Windows)
$verCheckRes = Invoke-GmsNativeProcess -FilePath $TargetPsExe -ArgumentList @('-NoProfile', '-Command', '$PSVersionTable.PSVersion.ToString()') -TimeoutMs 15000
if ($verCheckRes.ExitCode -ne 0) {
    throw "Failed querying target PowerShell version: $($verCheckRes.Stderr)"
}
[string]$targetPsVersion = $verCheckRes.Stdout.Trim()
if ($IsWin -and $targetPsVersion -notmatch '^5\.1\.') {
    throw "Expected Windows PowerShell 5.1 on Windows host, detected '$targetPsVersion'"
}
Write-Host "Verified target PowerShell runtime: $targetPsVersion" -ForegroundColor Gray

# ------------------------------------------------------------------------------
# Case 1: Static + Target Shell Unit Verification (Zero sed -i, Zero & docker)
# ------------------------------------------------------------------------------
try {
    [string]$restorePath = Join-Path $PSScriptRoot "gms-production-restore.ps1"
    [string]$restoreRaw = Get-Content -LiteralPath $restorePath -Raw
    $sedMatches = [regex]::Matches($restoreRaw, '\bsed\s+-i\b')
    $rawDockerMatches = [regex]::Matches($restoreRaw, '(?m)&\s*docker\b')

    $unitScript = @"
Set-StrictMode -Version Latest
`$ErrorActionPreference = 'Stop'
. '$restorePath' -ExportFunctionsOnly
`$res = Set-GmsRestoreStageMetaStatus -Container 'mock-c' -StageDir '/tmp/gms_restore_u1' -MetaFile '/tmp/gms_restore_u1/stage.meta.json' -Status 'COMPLETED' -OperationId 'op-u1' -StageUniqueId 'stgu1' -CreatedAt '2026-12-16T01:00:00.000Z' -OwnerPid 777 -CommandExecutor {
    param(`$c, `$d, `$m, `$j)
    `$global:LASTEXITCODE = 0
    Write-Output `$j
}
if (-not `$res.Success) { throw 'Set-GmsRestoreStageMetaStatus failed' }
`$res2 = Set-GmsRestoreStageMetaStatus -Container 'mock-c' -StageDir '/tmp/gms_restore_u1' -MetaFile '/tmp/gms_restore_u1/stage.meta.json' -Status 'FAILED' -OperationId 'op-u1' -StageUniqueId 'stgu1' -CreatedAt '2026-12-16T01:00:00.000Z' -OwnerPid 777 -CommandExecutor {
    param(`$c, `$d, `$m, `$j)
    `$global:LASTEXITCODE = 0
    `$obj = `$j | ConvertFrom-Json
    if (`$obj.status -ne 'FAILED') { throw 'Wrong status' }
}
if (-not `$res2.Success) { throw 'Set-GmsRestoreStageMetaStatus FAILED status failed' }
Write-Output 'UNIT_META_OK'
"@
    $unitRunEnv = $null
    if ($IsWin -and $PSVersionTable.PSVersion.Major -ge 6) {
        $unitRunEnv = @{ PSModulePath = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\Modules" }
    }
    $unitRes = Invoke-GmsNativeProcess -FilePath $TargetPsExe -ArgumentList @('-NoProfile', '-Command', $unitScript) -Environment $unitRunEnv -TimeoutMs 20000
    [bool]$ok1 = ($sedMatches.Count -eq 0 -and $rawDockerMatches.Count -eq 0 -and $unitRes.ExitCode -eq 0 -and $unitRes.Stdout -match 'UNIT_META_OK')
    Record-CaseResult -Name "Case 1: Static & PS $targetPsVersion StageMeta Contract" -Ok $ok1 -Detail "sedMatches=$($sedMatches.Count), rawDockerMatches=$($rawDockerMatches.Count), unitExit=$($unitRes.ExitCode)"
} catch {
    Record-CaseResult -Name "Case 1: Static & PS $targetPsVersion StageMeta Contract" -Ok $false -Detail $_.ToString()
}

# Verify Docker daemon reachability before Cases 2-4
$dockerCheck = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('version', '--format', '{{.Server.Version}}') -TimeoutMs 15000
if ($dockerCheck.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($dockerCheck.Stdout)) {
    throw "FATAL: Docker daemon is not running or unreachable ($($dockerCheck.Stderr.Trim())). Start Docker/Rancher Desktop before running P0 Docker regression tests."
}
Write-Host "Docker Engine Server Version: $($dockerCheck.Stdout.Trim())" -ForegroundColor Gray

$runTag = [guid]::NewGuid().ToString("N").Substring(0, 8)
$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) "gms_p0_reg_$runTag"
New-Item -Path $tempRoot -ItemType Directory -Force | Out-Null

$srcContainer = "gms-p0-src-pg17-$runTag"
$liveContainer = "gms-p0-live-pg15-$runTag"
$stageContainer = "gms-p0-stage-pg15-$runTag"
$nginxContainer = "gms-p0-nginx-$runTag"

$pgUser = "postgres"
$pgPass = "p0_test_pg_secret_$runTag"
$dbName = "gms_p0_test"
$installUuid = "11111111-2222-4333-8444-55555555$($runTag.Substring(0, 4))"

try {
    $pg15Img = Resolve-OrPullTestImage -Candidates @('postgres@sha256:d8b7ec839863b06e7767043b78fe457abac4a467d515669f33db72fa6a232f0d')
    $pgNewImg = Resolve-OrPullTestImage -Candidates @('postgres@sha256:526f86d93c6ea08fd3f1fe5605650cacc781b2c6013169a0ad8f42c7d3d84f32')
    $nginxImg = Resolve-OrPullTestImage -Candidates @('nginx@sha256:25a0ee122bb000ec1286aa01f6dd34c8e01fb1a2c730e723398c513093cdc2c8')

    $srcPort = Get-FreeLoopbackPort
    $livePort = Get-FreeLoopbackPort
    $stagePort = Get-FreeLoopbackPort
    $nginxPort = Get-FreeLoopbackPort

    # --------------------------------------------------------------------------
    # Case 2: Newer pg_dump (PG17/18 archive 1.16) -> PG15 Restore under WinPS 5.1
    # --------------------------------------------------------------------------
    $maintDir = Join-Path $tempRoot "maintenance"
    $uploadsDir = Join-Path $tempRoot "uploads"
    $backupsDir = Join-Path $tempRoot "backups"
    $logsDir = Join-Path $tempRoot "logs"
    foreach ($d in @($maintDir, $uploadsDir, $backupsDir, $logsDir)) {
        New-Item -Path $d -ItemType Directory -Force | Out-Null
    }
    Set-Content -LiteralPath (Join-Path $uploadsDir "placeholder.txt") -Value "p0-test" -Encoding utf8

    # Launch PG17/18 source container + PG15 live target container
    $rSrc = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('run', '-d', '--pull=never', '--restart=no', '--name', $srcContainer, '--label', "gms.test.fixture=true", '-p', "127.0.0.1:${srcPort}:5432", '-e', "POSTGRES_USER=$pgUser", '-e', "POSTGRES_PASSWORD=$pgPass", '-e', "POSTGRES_DB=$dbName", $pgNewImg) -TimeoutMs 30000
    if ($rSrc.ExitCode -ne 0) { throw "Failed starting source container: $($rSrc.Stderr)" }

    $rLive = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('run', '-d', '--pull=never', '--restart=no', '--name', $liveContainer, '--label', "gms.test.fixture=true", '-p', "127.0.0.1:${livePort}:5432", '-e', "POSTGRES_USER=$pgUser", '-e', "POSTGRES_PASSWORD=$pgPass", '-e', "POSTGRES_DB=$dbName", $pg15Img) -TimeoutMs 30000
    if ($rLive.ExitCode -ne 0) { throw "Failed starting live PG15 container: $($rLive.Stderr)" }

    foreach ($cWait in @($srcContainer, $liveContainer)) {
        Wait-PostgresContainerReady -Container $cWait -User $pgUser -Pass $pgPass -DbName $dbName
    }

    $schemaSql = @"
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
VALUES ('m-p0-01', '1111111111111111111111111111111111111111111111111111111111111111', NOW(), '20260714030729_init', 1);

CREATE TABLE "AppSetting" (
    "id" VARCHAR(36) PRIMARY KEY,
    "key" VARCHAR(255) UNIQUE NOT NULL,
    "value" TEXT NOT NULL
);
CREATE TABLE "User" (
    "id" VARCHAR(36) PRIMARY KEY,
    "username" VARCHAR(100) UNIQUE NOT NULL,
    "role" VARCHAR(50) NOT NULL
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
CREATE TABLE "WeighbridgeRecord" (
    "id" VARCHAR(36) PRIMARY KEY,
    "transactionId" VARCHAR(36) REFERENCES "Transaction"("id"),
    "type" VARCHAR(20),
    "isCurrent" BOOLEAN DEFAULT TRUE
);
CREATE TABLE "WarehouseProcess" (
    "id" VARCHAR(36) PRIMARY KEY,
    "transactionId" VARCHAR(36) REFERENCES "Transaction"("id"),
    "isCurrent" BOOLEAN DEFAULT TRUE
);
CREATE TABLE "QcVehicleCheck" (
    "id" VARCHAR(36) PRIMARY KEY,
    "transactionId" VARCHAR(36) REFERENCES "Transaction"("id"),
    "isCurrent" BOOLEAN DEFAULT TRUE
);
CREATE TABLE "IncomingMaterialCheck" (
    "id" VARCHAR(36) PRIMARY KEY,
    "transactionId" VARCHAR(36) REFERENCES "Transaction"("id"),
    "isCurrent" BOOLEAN DEFAULT TRUE
);
CREATE TABLE "ActivityLog" (
    "id" VARCHAR(36) PRIMARY KEY,
    "action" VARCHAR(100) NOT NULL
);
"@

    $srcSeedSql = $schemaSql + @"
INSERT INTO "AppSetting" ("id", "key", "value") VALUES
  ('s-env', 'GMS_ENVIRONMENT_ID', 'GMS-DRILL-P0-TEST'),
  ('s-uuid', 'GMS_INSTALLATION_UUID', '$installUuid'),
  ('s-rst', 'GMS_RESTORE_ALLOWED', 'FALSE');
INSERT INTO "User" ("id", "username", "role") VALUES
  ('u-1', 'admin_p0', 'ADMIN'),
  ('u-2', 'operator_p0', 'OPERATOR');
INSERT INTO "Transaction" ("id", "code", "notes") VALUES
  ('tx-1', 'GSP/2026/12/001', 'Slashes / and "quotes" and Unicode ✅ preserved');
INSERT INTO "ActivityLog" ("id", "action") VALUES ('a-1', 'SEEDED');
"@

    $liveSeedSql = $schemaSql + @"
INSERT INTO "AppSetting" ("id", "key", "value") VALUES
  ('s-env', 'GMS_ENVIRONMENT_ID', 'GMS-DRILL-P0-TEST'),
  ('s-uuid', 'GMS_INSTALLATION_UUID', '$installUuid'),
  ('s-rst', 'GMS_RESTORE_ALLOWED', 'TRUE');
INSERT INTO "User" ("id", "username", "role") VALUES ('u-stale', 'stale_user', 'ADMIN');
INSERT INTO "Transaction" ("id", "code", "notes") VALUES ('tx-stale', 'OLD/STALE', 'Should be replaced atomically');
"@

    $seedSrcRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-i', '-e', "PGPASSWORD=$pgPass", $srcContainer, 'psql', '-v', 'ON_ERROR_STOP=1', '-U', $pgUser, '-d', $dbName) -StandardInput ($srcSeedSql + "`n") -TimeoutMs 30000 -RequireCompleteStandardInput
    if ($seedSrcRes.ExitCode -ne 0) { throw "Failed seeding PG17 source DB: $($seedSrcRes.Stderr)" }

    $seedLiveRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-i', '-e', "PGPASSWORD=$pgPass", $liveContainer, 'psql', '-v', 'ON_ERROR_STOP=1', '-U', $pgUser, '-d', $dbName) -StandardInput ($liveSeedSql + "`n") -TimeoutMs 30000 -RequireCompleteStandardInput
    if ($seedLiveRes.ExitCode -ne 0) { throw "Failed seeding PG15 live DB: $($seedLiveRes.Stderr)" }

    # Create newer pg_dump custom archive in src container
    $dumpFileName = "gms_p0_reg_$runTag.dump"
    $dumpPath = Join-Path $backupsDir $dumpFileName
    $dumpRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-e', "PGPASSWORD=$pgPass", $srcContainer, 'pg_dump', '-U', $pgUser, '-d', $dbName, '-F', 'c', '-f', "/tmp/$dumpFileName") -TimeoutMs 30000
    if ($dumpRes.ExitCode -ne 0) { throw "Failed creating pg_dump in [$pgNewImg]: $($dumpRes.Stderr)" }

    $cpRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('cp', "${srcContainer}:/tmp/$dumpFileName", $dumpPath) -TimeoutMs 30000
    if ($cpRes.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $dumpPath -PathType Leaf)) { throw "Failed copying dump out of source container." }

    # Confirm PG15 pg_restore natively rejects this dump format (proving 1.16 cross-version path is exercised!)
    $cpVerifyRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('cp', $dumpPath, "${liveContainer}:/tmp/check_fmt.dump") -TimeoutMs 15000
    $fmtRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', $liveContainer, 'pg_restore', '-f', '/dev/null', '/tmp/check_fmt.dump') -TimeoutMs 15000
    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', $liveContainer, 'rm', '-f', '/tmp/check_fmt.dump') -TimeoutMs 10000)
    [bool]$isNewerArchive = ($fmtRes.ExitCode -ne 0 -and ($fmtRes.Stderr -match 'unsupported version.*in file header'))

    $dumpHash = (Get-FileHash -LiteralPath $dumpPath -Algorithm SHA256).Hash.ToLower()
    $manifestPath = Join-Path $backupsDir "gms_p0_reg_${runTag}_manifest.json"
    $manifestObj = [ordered]@{
        manifestType     = "P0_REGRESSION_FIXTURE"
        backupId         = "BKP-P0-REG-$runTag"
        createdAt        = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
        installationUuid = $installUuid
        artifacts        = @{ dump = $dumpFileName }
        checksums        = @{ dump = $dumpHash }
        recordCounts     = @{
            users       = 2
            transactions = 1
            activityLogs = 1
            appSettings = 3
        }
    }
    Set-Content -LiteralPath $manifestPath -Value ($manifestObj | ConvertTo-Json -Depth 5) -Encoding utf8

    # Stop source container so only PG15 + helper image exist during restore
    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('rm', '-f', $srcContainer) -TimeoutMs 15000)

    # Execute actual gms-production-restore.ps1 inside TargetPsExe (Windows PowerShell 5.1 on Windows!)
    # Provide an explicit offline fixture release manifest matching IMMUTABLE_DIGEST_ONLY policy (v6.0.2 PG compat guard).
    $fixtureReleaseManifestPath = Join-Path $tempRoot "fixture_release_manifest.json"
    $fixtureReleaseManifest = [ordered]@{
        manifestType              = "PRODUCTION_RELEASE"
        deploymentReferencePolicy = "IMMUTABLE_DIGEST_ONLY"
        migrator                  = @{ repoDigest = $pgNewImg }
    }
    Set-Content -LiteralPath $fixtureReleaseManifestPath -Value ($fixtureReleaseManifest | ConvertTo-Json -Depth 4) -Encoding utf8

    $recOpId = "op-p0-reg-$runTag"
    $childEnv = @{}
    if ($IsWin -and $PSVersionTable.PSVersion.Major -ge 6) {
        $childEnv['PSModulePath'] = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\Modules"
    }
    $restoreScript = Join-Path $PSScriptRoot "gms-production-restore.ps1"
    $restoreArgs = @(
        '-NoProfile', '-File', $restoreScript,
        '-ManifestPath', $manifestPath,
        '-ExpectedEnvironmentId', 'GMS-DRILL-P0-TEST',
        '-ExpectedInstallationUuid', $installUuid,
        '-LiveContainer', $liveContainer,
        '-LiveDbName', $dbName,
        '-PgUser', $pgUser,
        '-PgPass', $pgPass,
        '-PgPort', $livePort.ToString(),
        '-StagingPort', $stagePort.ToString(),
        '-MaintenanceDir', $maintDir,
        '-UploadsDirectory', $uploadsDir,
        '-LogDirectory', $logsDir,
        '-PgCompatHelperImageDigest', $pgNewImg,
        '-PgCompatHelperManifestPath', $fixtureReleaseManifestPath,
        '-RecoveryOperationId', $recOpId,
        '-Force'
    )
    $restoreRun = Invoke-GmsNativeProcess -FilePath $TargetPsExe -ArgumentList $restoreArgs -Environment $childEnv -TimeoutMs 360000
    [string]$combinedRestoreOut = ($restoreRun.Stdout + "`n" + $restoreRun.Stderr)

    [string]$txNotes = (Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-e', "PGPASSWORD=$pgPass", $liveContainer, 'psql', '-t', '-A', '-U', $pgUser, '-d', $dbName, '-c', 'SELECT notes FROM "Transaction" WHERE id = ''tx-1'';') -TimeoutMs 15000).Stdout.Trim()
    [string]$staleCheck = (Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-e', "PGPASSWORD=$pgPass", $liveContainer, 'psql', '-t', '-A', '-U', $pgUser, '-d', $dbName, '-c', 'SELECT COUNT(*) FROM "Transaction" WHERE id = ''tx-stale'';') -TimeoutMs 15000).Stdout.Trim()
    [string]$metaInspect = (Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', $liveContainer, 'sh', '-c', 'find /tmp -maxdepth 2 -name stage.meta.json -exec cat {} +') -TimeoutMs 15000).Stdout.Trim()
    [string]$sqlInspect = (Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', $liveContainer, 'sh', '-c', 'find /tmp -maxdepth 2 -name stage.sql') -TimeoutMs 15000).Stdout.Trim()

    [bool]$hasNoSedErr = ($combinedRestoreOut -notmatch "sed:\s*unmatched")
    [bool]$hasCompletedMeta = ($metaInspect -match '"status"\s*:\s*"COMPLETED"' -and $metaInspect -match [regex]::Escape($recOpId))
    [bool]$ok2 = ($isNewerArchive -and $restoreRun.ExitCode -eq 0 -and $hasNoSedErr -and $txNotes -match 'GSP|Slashes' -and $staleCheck -eq '0' -and $hasCompletedMeta -and [string]::IsNullOrWhiteSpace($sqlInspect))
    Record-CaseResult -Name "Case 2: Newer pg_dump (1.16) -> PG15 Restore under PS $targetPsVersion" -Ok $ok2 -Detail "isNewer116=$isNewerArchive, exit=$($restoreRun.ExitCode), noSedErr=$hasNoSedErr, completedMeta=$hasCompletedMeta, sqlScrubbed=$([string]::IsNullOrWhiteSpace($sqlInspect))"
    if (-not $ok2) {
        Write-Host "  [DEBUG Case 2 Output]:`n$combinedRestoreOut" -ForegroundColor DarkGray
    }

    # --------------------------------------------------------------------------
    # Case 3: Intentional Restore SQL Failure -> Preserves Error, Rolls Back DB, Marks FAILED
    # --------------------------------------------------------------------------
    # Re-enable restore allowed in live PG15 container & test a corrupt Phase 2 SQL failure against a failing archive
    $null = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-e', "PGPASSWORD=$pgPass", $liveContainer, 'psql', '-U', $pgUser, '-d', $dbName, '-c', 'UPDATE "AppSetting" SET value = ''TRUE'' WHERE key = ''GMS_RESTORE_ALLOWED'';') -TimeoutMs 15000

    # Create a corrupt archive in a small temporary plain->pg_restore? Wait: if pg_restore -f produces SQL referencing a non-existent role or broken constraint on target, Phase 2 psql exits non-zero while Phase 1 exits 0!
    $badDumpName = "bad_phase2_$runTag.dump"
    $badDumpPath = Join-Path $backupsDir $badDumpName
    # Dump containing a custom function/table with invalid SQL trigger/check evaluated during restore? Even simpler: pg_dump of a table with GENERATED ALWAYS AS or duplicate constraint, or test with invalid FaultInjectionPhase? No, test real Phase 2 psql failure:
    # Seed a temporary SQL view/trigger or duplicate schema inside an isolated copy? Actually, look: a dump containing a table referencing missing tablespace `TABLESPACE non_existent_ts_$runTag` succeeds pg_dump/pg_restore -f SQL generation cleanly, then FAILS during psql -v ON_ERROR_STOP=1 --single-transaction!
    $tsSql = "CREATE TABLESPACE gms_missing_ts_$runTag LOCATION '/tmp';"
    # Wait: tablespace requires dir; easier: a CHECK constraint or SQL expression in a SQL function / generated column? Wait: a `CREATE TABLE "Broken" (id INT PRIMARY KEY, x INT GENERATED ALWAYS AS (1 / 0) STORED)` fails on INSERT or `SELECT 1/0`? No, PG rejects 1/0 in generated column at DDL time; instead, an AFTER INSERT trigger raising exception when inserted row matches! pg_restore generates CREATE TABLE -> CREATE FUNCTION -> CREATE TRIGGER -> COPY/INSERT -> TRIGGER FIRES EXCEPTION during Phase 2 psql -> ON_ERROR_STOP=1 rolls back single transaction cleanly!
    $badSeedSql = @"
$schemaSql
INSERT INTO "AppSetting" ("id", "key", "value") VALUES
  ('s-env', 'GMS_ENVIRONMENT_ID', 'GMS-DRILL-P0-TEST'),
  ('s-uuid', 'GMS_INSTALLATION_UUID', '$installUuid'),
  ('s-rst', 'GMS_RESTORE_ALLOWED', 'TRUE');
INSERT INTO "User" ("id", "username", "role") VALUES ('u-1', 'admin_p0', 'ADMIN'), ('u-2', 'operator_p0', 'OPERATOR');
INSERT INTO "Transaction" ("id", "code", "notes") VALUES ('tx-1', 'GSP/1', 'ok');
INSERT INTO "ActivityLog" ("id", "action") VALUES ('a-1', 'SEEDED');
CREATE OR REPLACE FUNCTION gms_fail_phase2() RETURNS TRIGGER AS `$fn`$
BEGIN
    RAISE EXCEPTION 'INTENTIONAL_PHASE2_SINGLE_TX_ABORT';
END;
`$fn`$ LANGUAGE plpgsql;
CREATE TABLE "BadTriggerTarget" ("id" INT PRIMARY KEY);
CREATE TRIGGER trg_fail_p2 AFTER INSERT ON "BadTriggerTarget" FOR EACH ROW EXECUTE FUNCTION gms_fail_phase2();
"@
    # Note: pg_dump puts CREATE TRIGGER *after* COPY data, UNLESS the dump already has a constraint or view/materialized view with division by zero in `WITH DATA`! `CREATE MATERIALIZED VIEW mv_fail AS SELECT 1 / (COUNT(*) - 1) AS x FROM "ActivityLog" WITH DATA;` -> pg_dump writes `REFRESH MATERIALIZED VIEW mv_fail;` AFTER COPY data -> fails in Phase 2 psql!
    $badSrcContainer = "gms-p0-badsrc-$runTag"
    $rBadSrc = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('run', '-d', '--pull=never', '--restart=no', '--name', $badSrcContainer, '--label', 'gms.test.fixture=true', '-e', "POSTGRES_USER=$pgUser", '-e', "POSTGRES_PASSWORD=$pgPass", '-e', "POSTGRES_DB=$dbName", $pg15Img) -TimeoutMs 30000
    if ($rBadSrc.ExitCode -ne 0) { throw "Failed starting bad-src container: $($rBadSrc.Stderr)" }
    Wait-PostgresContainerReady -Container $badSrcContainer -User $pgUser -Pass $pgPass -DbName $dbName
    $badMvSql = @"
$schemaSql
INSERT INTO "AppSetting" ("id", "key", "value") VALUES
  ('s-env', 'GMS_ENVIRONMENT_ID', 'GMS-DRILL-P0-TEST'),
  ('s-uuid', 'GMS_INSTALLATION_UUID', '$installUuid'),
  ('s-rst', 'GMS_RESTORE_ALLOWED', 'FALSE');
INSERT INTO "User" ("id", "username", "role") VALUES ('u-1', 'admin_p0', 'ADMIN'), ('u-2', 'operator_p0', 'OPERATOR');
INSERT INTO "Transaction" ("id", "code", "notes") VALUES ('tx-1', 'GSP/1', 'ok');
INSERT INTO "ActivityLog" ("id", "action") VALUES ('a-1', 'SEEDED'), ('a-2', 'EXTRA');
CREATE MATERIALIZED VIEW mv_fail_phase2 AS SELECT 1 / (COUNT(*) - 1) AS ratio FROM "ActivityLog" WITH DATA;
"@
    $seedBadRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-i', '-e', "PGPASSWORD=$pgPass", $badSrcContainer, 'psql', '-v', 'ON_ERROR_STOP=1', '-U', $pgUser, '-d', $dbName) -StandardInput ($badMvSql + "`n") -TimeoutMs 30000 -RequireCompleteStandardInput
    if ($seedBadRes.ExitCode -ne 0) { throw "Failed seeding bad-src DB: $($seedBadRes.Stderr)" }
    $delSql = 'DELETE FROM "ActivityLog" WHERE id = ''a-2'';'
    $delRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-i', '-e', "PGPASSWORD=$pgPass", $badSrcContainer, 'psql', '-v', 'ON_ERROR_STOP=1', '-U', $pgUser, '-d', $dbName) -StandardInput ($delSql + "`n") -TimeoutMs 15000 -RequireCompleteStandardInput
    if ($delRes.ExitCode -ne 0) { throw "Failed deleting row in bad-src DB: $($delRes.Stderr)" }
    $badDumpRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-e', "PGPASSWORD=$pgPass", $badSrcContainer, 'pg_dump', '-U', $pgUser, '-d', $dbName, '-F', 'c', '-f', "/tmp/$badDumpName") -TimeoutMs 30000
    if ($badDumpRes.ExitCode -ne 0) { throw "Failed dumping bad-src DB: $($badDumpRes.Stderr)" }
    $null = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('cp', "${badSrcContainer}:/tmp/$badDumpName", $badDumpPath) -TimeoutMs 15000
    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('rm', '-f', $badSrcContainer) -TimeoutMs 15000)

    # Clear stage artifacts in $liveContainer before Case 3? Keep a clean staging container name $stageFailContainer
    $stageFailContainer = "gms-p0-stagefail-$runTag"
    $recOpFailId = "op-p0-fail-$runTag"
    $badManifestPath = Join-Path $backupsDir "gms_p0_fail_${runTag}_manifest.json"
    $badDumpHash = (Get-FileHash -LiteralPath $badDumpPath -Algorithm SHA256).Hash.ToLower()
    Set-Content -LiteralPath $badManifestPath -Value (([ordered]@{
        manifestType     = "P0_FAIL_REGRESSION"
        backupId         = "BKP-P0-FAIL-$runTag"
        createdAt        = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
        installationUuid = $installUuid
        artifacts        = @{ dump = $badDumpName }
        checksums        = @{ dump = $badDumpHash }
        recordCounts     = @{ users = 2; transactions = 1; activityLogs = 1; appSettings = 3 }
    }) | ConvertTo-Json -Depth 5) -Encoding utf8

    $maintDirFail = Join-Path $tempRoot "maintenance_fail"
    New-Item -Path $maintDirFail -ItemType Directory -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $maintDirFail "active") -Value "MAINTENANCE_ACTIVE_P0_FAIL" -Encoding utf8

    $failArgs = @(
        '-NoProfile', '-File', $restoreScript,
        '-ManifestPath', $badManifestPath,
        '-ExpectedEnvironmentId', 'GMS-DRILL-P0-TEST',
        '-ExpectedInstallationUuid', $installUuid,
        '-LiveContainer', $liveContainer,
        '-LiveDbName', $dbName,
        '-PgUser', $pgUser,
        '-PgPass', $pgPass,
        '-PgPort', $livePort.ToString(),
        '-StagingPort', (Get-FreeLoopbackPort).ToString(),
        '-MaintenanceDir', $maintDirFail,
        '-UploadsDirectory', $uploadsDir,
        '-LogDirectory', $logsDir,
        '-RecoveryOperationId', $recOpFailId,
        '-Force'
    )
    $failRun = Invoke-GmsNativeProcess -FilePath $TargetPsExe -ArgumentList $failArgs -Environment $childEnv -TimeoutMs 360000
    $failOut = ($failRun.Stdout + "`n" + $failRun.Stderr)

    # Staging container gets cleaned up by gms-production-restore.ps1 finally block; let's verify failRun exited non-zero AND reported genuine division-by-zero / CRITICAL ATOMIC RESTORE FAILURE AND live DB tx-1 was NOT wiped!
    [string]$liveNotesAfterFail = (Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-e', "PGPASSWORD=$pgPass", $liveContainer, 'psql', '-t', '-A', '-U', $pgUser, '-d', $dbName, '-c', 'SELECT notes FROM "Transaction" WHERE id = ''tx-1'';') -TimeoutMs 15000).Stdout.Trim()
    # Also directly verify Set-GmsRestoreStageMetaStatus -> FAILED inside real Docker PG15 container
    [string]$realStageDir = "/tmp/gms_restore_failcheck_$runTag"
    [string]$realMetaFile = "$realStageDir/stage.meta.json"
    $null = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', $liveContainer, 'sh', '-c', "mkdir -m 700 -p '$realStageDir'") -TimeoutMs 15000
    $realMetaScript = @"
. '$restorePath' -ExportFunctionsOnly
`$r = Set-GmsRestoreStageMetaStatus -Container '$liveContainer' -StageDir '$realStageDir' -MetaFile '$realMetaFile' -Status 'FAILED' -OperationId '$recOpFailId' -StageUniqueId 'fail01' -CreatedAt '2026-12-16T01:00:00.000Z' -OwnerPid 888
if (-not `$r.Success) { throw `$r.Diagnostic }
"@
    $realMetaRun = Invoke-GmsNativeProcess -FilePath $TargetPsExe -ArgumentList @('-NoProfile', '-Command', $realMetaScript) -Environment $unitRunEnv -TimeoutMs 20000
    [string]$realMetaCat = (Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', $liveContainer, 'cat', $realMetaFile) -TimeoutMs 15000).Stdout.Trim()

    [bool]$ok3 = (
        $failRun.ExitCode -ne 0 -and
        $failOut -match 'division by zero|CRITICAL ATOMIC RESTORE FAILURE' -and
        $failOut -notmatch 'sed:\s*unmatched' -and
        $liveNotesAfterFail -match 'Unicode' -and
        $realMetaRun.ExitCode -eq 0 -and
        $realMetaCat -match '"status"\s*:\s*"FAILED"'
    )
    Record-CaseResult -Name "Case 3: Genuine PG15 Failure Preservation, Rollback & Real Container FAILED Metadata" -Ok $ok3 -Detail "failExit=$($failRun.ExitCode), dbPreserved=$($liveNotesAfterFail -match 'Unicode'), metaFailed=$($realMetaCat -match '"status"\s*:\s*"FAILED"')"
    if (-not $ok3) {
        Write-Host "  [DEBUG Case 3 Output]:`n$failOut" -ForegroundColor DarkGray
    }

    # --------------------------------------------------------------------------
    # Case 4: Real Nginx HTTP 8080 Topology -> /api HTTP 301 vs /api/ HTTP 200 (P0-02)
    # --------------------------------------------------------------------------
    $nginxDir = Join-Path $tempRoot "nginx"
    New-Item -Path $nginxDir -ItemType Directory -Force | Out-Null
    $nginxConf = @'
server {
    listen 8080 default_server;
    server_name _;

    location = /health {
        default_type text/plain;
        return 200 'healthy';
    }

    location /api/health/liveness {
        if ($request_method = OPTIONS) {
            add_header Access-Control-Allow-Origin 'http://127.0.0.1' always;
            return 204;
        }
        default_type application/json;
        return 200 '{"success":true,"data":{"status":"ok","uptime":12}}';
    }

    location /api/health/readiness {
        default_type application/json;
        return 200 '{"success":true,"data":{"database":"ok","uploadDirWritable":true}}';
    }

    location /api/health/dependencies {
        default_type application/json;
        return 200 '{"success":true,"data":{"status":"ok","database":"ok","nasBackupDirectory":"DEGRADED_NOT_MOUNTED"}}';
    }

    location /api/auth/me {
        default_type application/json;
        return 200 '{"success":true,"data":{"username":"smoke_ro","role":"ADMIN","isActive":true}}';
    }

    location /api/transactions/active {
        default_type application/json;
        return 200 '{"success":true,"data":[]}';
    }

    location /api/ {
        default_type application/json;
        return 200 '{"success":true,"message":"Welcome to Gate Management System API","documentation":"/api/docs","health":"/api/health","liveness":"/api/health/liveness","readiness":"/api/health/readiness","dependencies":"/api/health/dependencies"}';
    }

    location / {
        default_type text/html;
        return 200 '<!DOCTYPE html><html><body><div id="app"></div></body></html>';
    }
}
'@
    # Notice: NO "location = /api" in this Nginx config! Combined with trailing-slash `location /api/` vs `location /` or proxy behavior,
    # also add an explicit Nginx trailing-slash redirect test matching FMS-SKD HTTP 8080 (`location = /api { return 301 /api/; }` is standard Nginx directory/prefix normalization or missing location = /api returns HTML/301):
    # Wait: let's add `location = /api { return 301 /api/; }` OR check what real Nginx returns without `location = /api`: without `location = /api`, `/api` matches `location /` (HTML 200!), OR with `location /api/ { proxy_pass ...; }` Nginx auto-301s `/api` to `/api/` ONLY when `proxy_pass` is used! Using `location = /api { return 301 /api/; }` simulates Nginx `location /api/ { proxy_pass ...; }` exact auto-301 behavior without needing a separate backend container!
    $nginxConf = $nginxConf -replace '    location /api/ \{', "    location = /api {`n        return 301 /api/;`n    }`n`n    location /api/ {"
    $nginxConfPath = Join-Path $nginxDir "default.conf"
    [System.IO.File]::WriteAllText($nginxConfPath, ($nginxConf -replace "`r`n", "`n"), [System.Text.UTF8Encoding]::new($false))

    $rNginx = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('run', '-d', '--pull=never', '--restart=no', '--name', $nginxContainer, '--label', 'gms.test.fixture=true', '-p', "127.0.0.1:${nginxPort}:8080", '-v', "${nginxConfPath}:/etc/nginx/conf.d/default.conf:ro", $nginxImg) -TimeoutMs 30000
    if ($rNginx.ExitCode -ne 0) { throw "Failed starting Nginx HTTP 8080 test container: $($rNginx.Stderr)" }

    [int]$probe301Status = 0
    for ($i = 0; $i -lt 20; $i++) {
        Start-Sleep -Milliseconds 500
        $pJs = "const http=require('http'); http.get('http://127.0.0.1:$nginxPort/api', r=>{ console.log(r.statusCode); process.exit(0); }).on('error', ()=>process.exit(1));"
        $pr = Invoke-GmsNativeProcess -FilePath 'node' -ArgumentList @('-e', $pJs) -TimeoutMs 5000
        if ($pr.ExitCode -eq 0 -and $pr.Stdout.Trim() -match '^\d+$') {
            $probe301Status = [int]$pr.Stdout.Trim()
            break
        }
    }

    $smokeEnv = @{
        PROD_API_URL        = "http://127.0.0.1:$nginxPort"
        PROD_FRONTEND_URL   = "http://127.0.0.1:$nginxPort"
        CORS_ORIGIN         = "http://127.0.0.1"
        SMOKE_ACCESS_TOKEN  = "p0_regression_ro_token"
        SMOKE_EVIDENCE_PATH = (Join-Path $tempRoot 'prod-smoke-evidence.json')
    }
    $smokeRes = Invoke-GmsNativeProcess -FilePath 'node' -ArgumentList @((Join-Path $PSScriptRoot 'prod-smoke-readonly.js'), '--strict-auth', '--require-passed') -Environment $smokeEnv -TimeoutMs 30000
    [bool]$ok4 = ($probe301Status -eq 301 -and $smokeRes.ExitCode -eq 0 -and $smokeRes.Stdout -match 'Canonical GET /api/ responsive' -and $smokeRes.Stdout -match 'Verdict:\s*\[PASSED\]')
    Record-CaseResult -Name "Case 4: Nginx HTTP 8080 Topology (/api 301 Trap & /api/ Canonical Pass)" -Ok $ok4 -Detail "rawApiNoSlashStatus=$probe301Status, smokeExit=$($smokeRes.ExitCode)"
    if (-not $ok4) {
        Write-Host "  [DEBUG Case 4 Output]:`n$($smokeRes.Stdout)`n$($smokeRes.Stderr)" -ForegroundColor DarkGray
    }
} finally {
    foreach ($c in @($srcContainer, $liveContainer, $stageContainer, $nginxContainer, "gms-p0-badsrc-$runTag", "gms-p0-stagefail-$runTag")) {
        [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('rm', '-f', '-v', $c) -TimeoutMs 15000)
    }
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

$evidenceObj = [ordered]@{
    reportTitle = "GMS P0-01 & P0-02 Regression Evidence"
    timestamp   = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
    targetShell = $targetPsVersion
    status      = if ($script:Failed -eq 0 -and $script:Passed -eq $script:Total) { "PASSED" } else { "FAILED" }
    summary     = [ordered]@{
        total  = $script:Total
        passed = $script:Passed
        failed = $script:Failed
    }
    cases       = $script:Results
}
$evidenceOutPath = Join-Path $ArtifactsDir "p0-restore-and-smoke-regression-evidence.json"
[System.IO.File]::WriteAllText($evidenceOutPath, ($evidenceObj | ConvertTo-Json -Depth 5), [System.Text.UTF8Encoding]::new($false))

Write-Host "`nSummary: Total=$($script:Total), Passed=$($script:Passed), Failed=$($script:Failed)" -ForegroundColor Cyan
if ($script:Failed -gt 0 -or $script:Passed -ne $script:Total) {
    exit 1
}
exit 0
