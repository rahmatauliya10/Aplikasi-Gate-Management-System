# ==============================================================================
# GMS Isolated Windows Staging Rehearsal (FMS-SKD Architecture Replication)
# ==============================================================================
# Replicates FMS-SKD topology safely in complete isolation without modifying
# live dev/prod containers (`gate-system-*`), live named volumes
# (`aplikasigatemanagementsystem_*`), or Windows security policies.
#
# Measures real execution & HTTP downtime across:
# - Preflight & Execution Plan (Update-GMS.ps1 -Action Preflight/Plan)
# - Baseline 8050dc6 simulation (uat-pr27-final) + persisted data/uploads
# - Forward deployment via DockerCli adapter (v1.0.1-wib-qc) + split mounts
# - Post-migration rollback to 8050dc6 with backup restore
# - Crash/Reboot interrupted ledger guard + Watchdog lock/cold-boot recovery
# ==============================================================================

param(
    [Parameter(Mandatory = $false)]
    [int]$StagingHttpPort = 18080,

    [Parameter(Mandatory = $false)]
    [string]$EvidenceOutputPath = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$global:LASTEXITCODE = 0

$RepoRoot = (Resolve-Path "$PSScriptRoot\..").Path
Import-Module (Join-Path $PSScriptRoot "runtime\Gms.Runtime.Common.psm1") -Force -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot "runtime\Gms.Runtime.Compose.psm1") -Force -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot "runtime\Gms.Runtime.DockerCli.psm1") -Force -DisableNameChecking

if (-not $EvidenceOutputPath) {
    $EvidenceOutputPath = Join-Path $RepoRoot "docs\FMS_SKD_STAGING_REHEARSAL_EVIDENCE.json"
}

$RehearsalId = [System.Guid]::NewGuid().ToString('N').Substring(0, 6)
$StgPrefix = "gms_fmsskd_stg_$RehearsalId"
$StgRoot = Join-Path ([System.IO.Path]::GetTempPath()) $StgPrefix
New-Item -Path (Join-Path $StgRoot "maintenance") -ItemType Directory -Force | Out-Null
New-Item -Path (Join-Path $StgRoot "backups\local") -ItemType Directory -Force | Out-Null
New-Item -Path (Join-Path $StgRoot "deploy\releases") -ItemType Directory -Force | Out-Null
New-Item -Path (Join-Path $StgRoot "artifacts\logs") -ItemType Directory -Force | Out-Null

$StgEnvFile = Join-Path $StgRoot "staging.env"
$JwtAcc = "stg-jwt-access-secret-" + ('a' * 32)
$JwtRef = "stg-jwt-refresh-secret-" + ('b' * 32)
$BkpSig = "stg-bkp-sign-secret-" + ('c' * 32)
$PgPass = "StgPostgresPass123!"

Set-Content -LiteralPath $StgEnvFile -Value @"
POSTGRES_USER=postgres
POSTGRES_PASSWORD=$PgPass
POSTGRES_DB=gms
GMS_APP_USER=postgres
GMS_APP_PASSWORD=$PgPass
GMS_OWNER_USER=postgres
GMS_OWNER_PASSWORD=$PgPass
GMS_BACKUP_USER=postgres
GMS_BACKUP_PASSWORD=$PgPass
JWT_ACCESS_SECRET=$JwtAcc
JWT_REFRESH_SECRET=$JwtRef
BACKUP_SIGNATURE_SECRET=$BkpSig
DEFAULT_ADMIN_EMAIL=admin@gms.local
DEFAULT_ADMIN_PASSWORD=StgAdminPass123!
PORT=3001
NODE_ENV=production
COOKIE_SECURE=false
SAME_SITE=Lax
CORS_ORIGIN=http://127.0.0.1:$StagingHttpPort
UPLOAD_DIR=/app/uploads
MAX_FILE_SIZE_MB=10
LOCAL_BACKUP_DIR=/app/backups/local
ENABLE_TEST_SPEC_FIXTURES=false
GMS_TEST_HARNESS=false
GMS_DISABLE_PROVISIONAL_OVERDUE=true
"@ -Encoding UTF8

# Collect real host / Rancher Desktop telemetry honestly
$sacState = $null
try {
    $ciKey = Get-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Control\CI\Policy" -ErrorAction SilentlyContinue
    if ($ciKey) { $sacState = [int]$ciKey.VerifiedAndReputablePolicyState }
} catch {}
$dockerVer = (& docker version --format '{{.Client.Version}}|{{.Server.Version}}' 2>$null | Out-String).Trim()
$rdctlVer = try { (& rdctl version 2>$null | Out-String).Trim() } catch { "unavailable" }
$dockerExePath = (Get-Command docker.exe -ErrorAction SilentlyContinue).Source
$dockerSig = if ($dockerExePath) { (Get-AuthenticodeSignature -LiteralPath $dockerExePath) } else { $null }
$composeExe = Join-Path $env:ProgramFiles 'Rancher Desktop\resources\resources\win32\docker-cli-plugins\docker-compose.exe'
$composeSig = if (Test-Path -LiteralPath $composeExe) { (Get-AuthenticodeSignature -LiteralPath $composeExe) } else { $null }

$StgSpecPath = Join-Path $StgRoot "gms-fms-skd.staging.runtime.json"
$StgSpecObj = [ordered]@{
    schemaVersion = "1.0.0"
    environmentId = "GMS-STG-FMS-SKD-$RehearsalId"
    projectName   = $StgPrefix
    envFile       = $StgEnvFile
    gateway       = [ordered]@{
        mode                     = "frontend-http-8080"
        httpPort                 = $StagingHttpPort
        httpsPort                = $null
        requireNginx             = $false
        internalBackendPort      = 3001
        exposeBackendPortToHost  = $false
        exposePostgresPortToHost = $false
    }
    networks      = [ordered]@{
        "db-net"    = [ordered]@{ name = "${StgPrefix}_db-net"; driver = "bridge"; internal = $true }
        "proxy-net" = [ordered]@{ name = "${StgPrefix}_proxy-net"; driver = "bridge"; internal = $false }
    }
    volumes       = [ordered]@{
        pgdata                 = [ordered]@{ type = "volume"; source = "${StgPrefix}_pgdata"; external = $true; protected = $true }
        audit_logs             = [ordered]@{ type = "volume"; source = "${StgPrefix}_audit_logs"; external = $true; protected = $true }
        uploads                = [ordered]@{ type = "volume"; source = "${StgPrefix}_uploads"; external = $true; protected = $true }
        maintenance            = [ordered]@{ type = "bind"; source = (Join-Path $StgRoot "maintenance"); external = $false; protected = $true }
        backups_local_backend  = [ordered]@{ type = "volume"; source = "${StgPrefix}_backups_local"; external = $true; protected = $true }
        backups_local_migrator = [ordered]@{ type = "bind"; source = (Join-Path $StgRoot "backups\local"); external = $false; protected = $true }
    }
    services      = [ordered]@{
        postgres = [ordered]@{
            containerName = "${StgPrefix}-postgres"
            image         = "postgres:15.12-alpine"
            networks      = @("db-net")
            ports         = @()
            mounts        = @(@{ volumeKey = "pgdata"; target = "/var/lib/postgresql/data"; readOnly = $false })
            restartPolicy = "unless-stopped"
            protected     = $true
        }
        migrator = [ordered]@{
            containerName    = "${StgPrefix}-migrator"
            repository       = "aplikasigatemanagementsystem-migrator"
            networks         = @("db-net")
            ports            = @()
            mounts           = @(
                @{ volumeKey = "uploads"; target = "/app/uploads"; readOnly = $true },
                @{ volumeKey = "backups_local_migrator"; target = "/app/backups/local"; readOnly = $false }
            )
            restartPolicy    = "no"
            user             = "node"
            securityOpt      = @("no-new-privileges:true")
            capDrop          = @("ALL")
            forbiddenEnvKeys = @("JWT_ACCESS_SECRET", "JWT_REFRESH_SECRET")
        }
        backend  = [ordered]@{
            containerName  = "${StgPrefix}-backend"
            repository     = "aplikasigatemanagementsystem-backend"
            networks       = @("proxy-net", "db-net")
            networkAliases = [ordered]@{ "proxy-net" = "backend"; "db-net" = "backend" }
            ports          = @()
            mounts         = @(
                @{ volumeKey = "uploads"; target = "/app/uploads"; readOnly = $false },
                @{ volumeKey = "maintenance"; target = "/app/maintenance"; readOnly = $false },
                @{ volumeKey = "backups_local_backend"; target = "/app/backups/local"; readOnly = $false },
                @{ volumeKey = "audit_logs"; target = "/app/logs"; readOnly = $false }
            )
            restartPolicy  = "unless-stopped"
            user           = "node"
            securityOpt    = @("no-new-privileges:true")
            capDrop        = @("ALL")
            resources      = @{ cpus = "2.0"; memory = "2048M"; memoryReservation = "512M" }
            healthcheck    = @{
                test           = @("CMD-SHELL", "node -e `"require('http').get('http://127.0.0.1:3001/api/health',r=>process.exit(r.statusCode===200?0:1)).on('error',()=>process.exit(1))`"")
                intervalSec    = 3
                timeoutSec     = 3
                retries        = 15
                startPeriodSec = 10
            }
            logging        = @{ driver = "json-file"; maxSize = "10m"; maxFile = "5" }
            environment    = @{
                PORT                         = "3001"
                NODE_ENV                     = "production"
                COOKIE_SECURE                = "false"
                SAME_SITE                    = "Lax"
                UPLOAD_DIR                   = "/app/uploads"
                MAX_FILE_SIZE_MB             = "10"
                LOCAL_BACKUP_DIR             = "/app/backups/local"
                ENABLE_TEST_SPEC_FIXTURES    = "false"
                GMS_TEST_HARNESS             = "false"
            }
        }
        frontend = [ordered]@{
            containerName  = "${StgPrefix}-frontend"
            repository     = "aplikasigatemanagementsystem-frontend"
            networks       = @("proxy-net")
            networkAliases = [ordered]@{ "proxy-net" = "frontend" }
            ports          = @("${StagingHttpPort}:80")
            mounts         = @()
            restartPolicy  = "unless-stopped"
            securityOpt    = @("no-new-privileges:true")
            capDrop        = @("ALL")
            capAdd         = @("NET_BIND_SERVICE", "CHOWN", "SETUID", "SETGID")
            resources      = @{ cpus = "0.5"; memory = "512M" }
            healthcheck    = @{
                test           = @("CMD-SHELL", "wget -qO- http://127.0.0.1:80/ >/dev/null || exit 1")
                intervalSec    = 5
                timeoutSec     = 3
                retries        = 10
                startPeriodSec = 5
            }
            logging        = @{ driver = "json-file"; maxSize = "10m"; maxFile = "5" }
        }
    }
}
Set-Content -LiteralPath $StgSpecPath -Value ($StgSpecObj | ConvertTo-Json -Depth 10) -Encoding UTF8

function Start-HttpAvailabilityProbeJob {
    param([string]$Url)
    return (Start-Job -ScriptBlock {
        param([string]$TargetUrl)
        $records = New-Object System.Collections.Generic.List[object]
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        while ($true) {
            $ok = $false
            $code = 0
            try {
                $r = Invoke-WebRequest -Uri $TargetUrl -UseBasicParsing -TimeoutSec 2 -ErrorAction Stop
                $code = [int]$r.StatusCode
                $ok = ($code -eq 200)
            } catch {
                $ok = $false
            }
            $records.Add([PSCustomObject]@{ elapsedMs = [int]$sw.ElapsedMilliseconds; ok = $ok; code = $code })
            if (Test-Path -LiteralPath "$env:TEMP\${using:StgPrefix}_stop_probe") { break }
            Start-Sleep -Milliseconds 250
        }
        return $records.ToArray()
    } -ArgumentList $Url)
}

function Stop-HttpProbeAndMeasure {
    param($Job, [string]$SentinelPath)
    Set-Content -LiteralPath $SentinelPath -Value "stop" -Encoding ASCII
    Wait-Job -Job $Job | Out-Null
    $samples = @(Receive-Job -Job $Job)
    Remove-Job -Job $Job -Force
    Remove-Item -LiteralPath $SentinelPath -Force -ErrorAction SilentlyContinue

    $failSamples = @($samples | Where-Object { -not $_.ok })
    $downtimeMs = if ($failSamples.Count -gt 0) {
        [int](($failSamples[-1].elapsedMs - $failSamples[0].elapsedMs) + 250)
    } else {
        0
    }
    return [ordered]@{
        totalProbes    = $samples.Count
        failedProbes   = $failSamples.Count
        measuredDownMs = $downtimeMs
    }
}

$OldImgBackend  = "aplikasigatemanagementsystem-backend:uat-pr27-final"
$OldImgFrontend = "aplikasigatemanagementsystem-frontend:uat-pr27-final"
$OldImgMigrator = "aplikasigatemanagementsystem-migrator:uat-pr27-final"

$NewImgBackend  = "aplikasigatemanagementsystem-backend:v1.0.1-wib-qc"
$NewImgFrontend = "aplikasigatemanagementsystem-frontend:v1.0.1-wib-qc"
$NewImgMigrator = "aplikasigatemanagementsystem-migrator:latest"

Write-Host "==============================================================================" -ForegroundColor Cyan
Write-Host "FMS-SKD Isolated Staging Rehearsal ($StgPrefix, Port=$StagingHttpPort)" -ForegroundColor Cyan
Write-Host "==============================================================================" -ForegroundColor Cyan

$evidence = [ordered]@{
    rehearsalId       = $RehearsalId
    executedAtUtc     = (Get-Date).ToUniversalTime().ToString('o')
    runtimeMode       = "DockerCli"
    hostEnvironment   = [ordered]@{
        osCaption                   = (Get-CimInstance Win32_OperatingSystem).Caption
        osBuild                     = (Get-CimInstance Win32_OperatingSystem).BuildNumber
        smartAppControlPolicyState  = $sacState
        sacActiveOnThisStagingHost  = ($sacState -eq 1)
        dockerVersion               = $dockerVer
        rdctlVersion                = $rdctlVer
        dockerExeSignatureStatus    = if ($dockerSig) { [string]$dockerSig.Status } else { "NotFound" }
        dockerExeSigner             = if ($dockerSig -and $dockerSig.SignerCertificate) { [string]$dockerSig.SignerCertificate.Subject } else { "" }
        dockerComposeSigStatus      = if ($composeSig) { [string]$composeSig.Status } else { "NotFound" }
    }
    isolationScope    = [ordered]@{
        projectName   = $StgPrefix
        httpPort      = $StagingHttpPort
        volumes       = @("${StgPrefix}_pgdata", "${StgPrefix}_audit_logs", "${StgPrefix}_uploads", "${StgPrefix}_backups_local")
        splitMigMount = (Join-Path $StgRoot "backups\local")
        prodUntouched = $true
    }
    stages            = [ordered]@{}
}

$ProbeSentinel = Join-Path $env:TEMP "${StgPrefix}_stop_probe"
Remove-Item -LiteralPath $ProbeSentinel -Force -ErrorAction SilentlyContinue

try {
    foreach ($v in @("${StgPrefix}_pgdata", "${StgPrefix}_audit_logs", "${StgPrefix}_uploads", "${StgPrefix}_backups_local")) {
        & docker volume create $v | Out-Null
    }

    $loadedSpec = Import-GmsRuntimeSpecification -SpecPath $StgSpecPath -WorkspaceRoot $StgRoot
    $dotEnvMap = Read-GmsDotEnv -EnvFilePath $StgEnvFile

    $baseCtx = @{
        RuntimeMode                = 'DockerCli'
        WorkspaceRoot              = $StgRoot
        StateRoot                  = $StgRoot
        ProjectName                = $StgPrefix
        ComposeFile                = ''
        EnvFilePath                = $StgEnvFile
        Spec                       = $loadedSpec
        DotEnvMap                  = $dotEnvMap
        BackendImage               = $OldImgBackend
        FrontendImage              = $OldImgFrontend
        MigratorImage              = $OldImgMigrator
        GitSha                     = '8050dc6000000000000000000000000000000000'
        AllowCreateMissingPostgres = $true
    }

    # --- Baseline 8050dc6 Boot & Seed ---
    Write-Host "[Stage 0] Booting simulated legacy 8050dc6 PostgreSQL + running initial Prisma migrate BEFORE backend..." -ForegroundColor Yellow
    [void](Ensure-GmsDockerNetworks -Context $baseCtx)
    $pgContainer = "${StgPrefix}-postgres"
    $pgEnvArgs = @(
        'run', '-d',
        '--name', $pgContainer,
        '--network', "${StgPrefix}_db-net",
        '--network-alias', 'postgres',
        '--restart', 'unless-stopped',
        '-e', 'POSTGRES_USER=postgres',
        '-e', "POSTGRES_PASSWORD=$PgPass",
        '-e', 'POSTGRES_DB=gms',
        '-v', "${StgPrefix}_pgdata:/var/lib/postgresql/data",
        'postgres:15.12-alpine'
    )
    & docker @pgEnvArgs | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Failed creating staging postgres container" }
    $pgIdBaseline = (& docker inspect --format '{{.Id}}' $pgContainer | Out-String).Trim()

    # Wait postgres ready then run baseline Prisma migrations BEFORE booting backend
    for ($i = 0; $i -lt 25; $i++) {
        & docker exec $pgContainer pg_isready -U postgres -d gms 2>$null | Out-Null
        if ($LASTEXITCODE -eq 0) { break }
        Start-Sleep -Seconds 1
    }
    [void](Invoke-GmsDockerCliMigrator -Context $baseCtx -CommandArgs ('npx prisma migrate deploy' -split ' '))
    if ($LASTEXITCODE -ne 0) { throw "Baseline migration failed ($LASTEXITCODE)" }

    $baseCtx['AllowCreateMissingPostgres'] = $false
    [void](Deploy-GmsDockerCliServices -Context $baseCtx)

    # Seed persistence table + physical upload file
    & docker exec $pgContainer psql -v ON_ERROR_STOP=1 -U postgres -d gms -c "CREATE TABLE IF NOT EXISTS stg_persistence (id INT PRIMARY KEY, marker TEXT); INSERT INTO stg_persistence(id, marker) VALUES (1, 'LEGACY_8050DC6_BASELINE') ON CONFLICT (id) DO NOTHING;" | Out-Null
    $baseBackend = "${StgPrefix}-backend"
    & docker exec $baseBackend sh -c "echo 'persisted_upload_payload_8050dc6' > /app/uploads/stg_evidence.txt" | Out-Null
    [void](Test-GmsDockerCliHealth -Context $baseCtx -RequireFrontend:$true -RequireNginx:$false)
    Write-Host "[Stage 0] Baseline 8050dc6 healthy on http://127.0.0.1:$StagingHttpPort" -ForegroundColor Green

    # --- Stage A: Update-GMS.ps1 Preflight & Plan ---
    Write-Host "[Stage A] Executing Update-GMS.ps1 -Action Preflight & -Action Plan..." -ForegroundColor Cyan
    $swPreflight = [System.Diagnostics.Stopwatch]::StartNew()
    $pfOut = & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "Update-GMS.ps1") `
        -Action Preflight -RuntimeMode DockerCli -RuntimeSpecPath $StgSpecPath -EnvFilePath $StgEnvFile -ProjectName $StgPrefix -StateRoot $StgRoot 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Preflight failed: $($pfOut | Out-String)" }
    $planOut = & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "Update-GMS.ps1") `
        -Action Plan -RuntimeMode DockerCli -RuntimeSpecPath $StgSpecPath -EnvFilePath $StgEnvFile -ProjectName $StgPrefix -StateRoot $StgRoot 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Plan failed: $($planOut | Out-String)" }
    $swPreflight.Stop()
    $evidence['stages']['preflightAndPlan'] = [ordered]@{
        passed            = $true
        durationMs        = [int]$swPreflight.ElapsedMilliseconds
        containerMutated  = $false
        httpDowntimeMs    = 0
    }

    # --- Stage B: Forward Deploy with Pre-Deploy Backup + HTTP Downtime Measurement ---
    Write-Host "[Stage B] Executing forward deployment to v1.0.1-wib-qc with live HTTP downtime polling..." -ForegroundColor Cyan
    $fwdCtx = $baseCtx.Clone()
    $fwdCtx['BackendImage']  = $NewImgBackend
    $fwdCtx['FrontendImage'] = $NewImgFrontend
    $fwdCtx['MigratorImage'] = $NewImgMigrator
    $fwdCtx['AllowCreateMissingPostgres'] = $false

    $probeJobB = Start-HttpAvailabilityProbeJob -Url "http://127.0.0.1:$StagingHttpPort/api/health"
    Start-Sleep -Milliseconds 600
    $swFwd = [System.Diagnostics.Stopwatch]::StartNew()

    $snapPath = New-GmsRollbackSnapshot -Spec $loadedSpec -WorkspaceRoot $StgRoot
    $maintDir = Join-Path $StgRoot "maintenance"
    Set-Content -Path (Join-Path $maintDir "active") -Value "MAINTENANCE_ACTIVE_DEPLOY" -Encoding UTF8
    Set-Content -Path (Join-Path $StgRoot "maintenance.flag") -Value "MAINTENANCE_ACTIVE_DEPLOY" -Encoding UTF8
    [void](Stop-GmsDockerCliWriters -Context $fwdCtx)

    # Create pre-deploy SQL dump to migrator local backup mount + run Prisma migrate deploy
    $preDumpPathContainer = "/app/backups/local/predeploy_stg_${RehearsalId}.sql"
    & docker exec $pgContainer pg_dump -U postgres -d gms -Fc -f "/tmp/predeploy_${RehearsalId}.dump" | Out-Null
    & docker cp "${pgContainer}:/tmp/predeploy_${RehearsalId}.dump" (Join-Path $StgRoot "backups\local\predeploy_${RehearsalId}.dump") | Out-Null
    & docker exec $pgContainer rm -f "/tmp/predeploy_${RehearsalId}.dump" | Out-Null

    [void](Invoke-GmsDockerCliMigrator -Context $fwdCtx -CommandArgs ('npx prisma migrate deploy' -split ' '))
    if ($LASTEXITCODE -ne 0) { throw "Forward prisma migrate deploy failed ($LASTEXITCODE)" }

    [void](Deploy-GmsDockerCliServices -Context $fwdCtx)
    [void](Test-GmsDockerCliHealth -Context $fwdCtx -RequireFrontend:$true -RequireNginx:$false)
    Remove-Item -LiteralPath (Join-Path $maintDir "active") -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath (Join-Path $StgRoot "maintenance.flag") -Force -ErrorAction SilentlyContinue
    $swFwd.Stop()
    Start-Sleep -Milliseconds 600
    $downtimeB = Stop-HttpProbeAndMeasure -Job $probeJobB -SentinelPath $ProbeSentinel

    $pgIdAfterFwd = (& docker inspect --format '{{.Id}}' $pgContainer | Out-String).Trim()
    $markerAfterFwd = (& docker exec $pgContainer psql -t -A -U postgres -d gms -c "SELECT marker FROM stg_persistence WHERE id=1;" | Out-String).Trim()
    $uploadAfterFwd = (& docker exec $baseBackend cat /app/uploads/stg_evidence.txt | Out-String).Trim()
    $bePortsFwd = (& docker port $baseBackend 2>$null | Out-String).Trim()

    $evidence['stages']['forwardDeployment'] = [ordered]@{
        passed                = ($pgIdBaseline -eq $pgIdAfterFwd -and $markerAfterFwd -eq 'LEGACY_8050DC6_BASELINE' -and $uploadAfterFwd -eq 'persisted_upload_payload_8050dc6' -and [string]::IsNullOrWhiteSpace($bePortsFwd))
        totalDurationMs       = [int]$swFwd.ElapsedMilliseconds
        measuredHttpDownMs    = $downtimeB.measuredDownMs
        httpProbeFailures     = $downtimeB.failedProbes
        totalHttpProbes       = $downtimeB.totalProbes
        postgresRecreated     = ($pgIdBaseline -ne $pgIdAfterFwd)
        dbSentinelPersisted   = ($markerAfterFwd -eq 'LEGACY_8050DC6_BASELINE')
        uploadFilePersisted   = ($uploadAfterFwd -eq 'persisted_upload_payload_8050dc6')
        backendHostPortClosed = ([string]::IsNullOrWhiteSpace($bePortsFwd))
        snapshotSanitized     = -not ((Get-Content -LiteralPath $snapPath -Raw) -match [regex]::Escape($JwtAcc))
    }

    # --- Stage C: Simulated Post-Migration Rollback to 8050dc6 ---
    Write-Host "[Stage C] Simulating forward migration mutation & executing coordinated rollback to 8050dc6..." -ForegroundColor Magenta
    & docker exec $pgContainer psql -v ON_ERROR_STOP=1 -U postgres -d gms -c "CREATE TABLE stg_forward_only_col (id INT); INSERT INTO stg_forward_only_col VALUES (999);" | Out-Null

    $probeJobC = Start-HttpAvailabilityProbeJob -Url "http://127.0.0.1:$StagingHttpPort/api/health"
    Start-Sleep -Milliseconds 600
    $swRb = [System.Diagnostics.Stopwatch]::StartNew()

    $lockHandleC = Enter-GmsDeploymentLock -WorkspaceRoot $StgRoot -Operation 'Rollback' -TargetReleaseTag '8050dc6' -RuntimeMode 'DockerCli'
    try {
        Set-Content -Path (Join-Path $maintDir "active") -Value "MAINTENANCE_ACTIVE_ROLLBACK" -Encoding UTF8
        [void](Stop-GmsDockerCliWriters -Context $baseCtx -ForceKillIfStillRunning -WarnOnlyOnStopError)

        # Atomic database recreate + restore (mirrors gms-production-restore.ps1, ensuring zero leftover forward-migration tables/columns)
        & docker cp (Join-Path $StgRoot "backups\local\predeploy_${RehearsalId}.dump") "${pgContainer}:/tmp/restore_${RehearsalId}.dump" | Out-Null
        & docker exec $pgContainer psql -v ON_ERROR_STOP=1 -U postgres -d postgres -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname='gms' AND pid <> pg_backend_pid();" | Out-Null
        & docker exec $pgContainer psql -v ON_ERROR_STOP=1 -U postgres -d postgres -c "DROP DATABASE IF EXISTS gms;" | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Rollback DROP DATABASE failed ($LASTEXITCODE)" }
        & docker exec $pgContainer psql -v ON_ERROR_STOP=1 -U postgres -d postgres -c "CREATE DATABASE gms;" | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Rollback CREATE DATABASE failed ($LASTEXITCODE)" }
        & docker exec $pgContainer pg_restore -v -U postgres -d gms "/tmp/restore_${RehearsalId}.dump" 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Rollback pg_restore failed ($LASTEXITCODE)" }
        & docker exec $pgContainer rm -f "/tmp/restore_${RehearsalId}.dump" | Out-Null

        [void](Deploy-GmsDockerCliServices -Context $baseCtx)
        [void](Test-GmsDockerCliHealth -Context $baseCtx -RequireFrontend:$true -RequireNginx:$false)
        Remove-Item -LiteralPath (Join-Path $maintDir "active") -Force -ErrorAction SilentlyContinue
    } finally {
        Exit-GmsDeploymentLock -LockHandle $lockHandleC
    }
    $swRb.Stop()
    Start-Sleep -Milliseconds 600
    $downtimeC = Stop-HttpProbeAndMeasure -Job $probeJobC -SentinelPath $ProbeSentinel

    $fwdTblCheck = (& docker exec $pgContainer psql -t -A -U postgres -d gms -c "SELECT COALESCE(to_regclass('public.stg_forward_only_col')::text, 'NONE');" | Out-String).Trim()
    $markerAfterRb = (& docker exec $pgContainer psql -t -A -U postgres -d gms -c "SELECT marker FROM stg_persistence WHERE id=1;" | Out-String).Trim()

    $evidence['stages']['postMigrationRollbackTo8050dc6'] = [ordered]@{
        passed              = ($fwdTblCheck -eq 'NONE' -and $markerAfterRb -eq 'LEGACY_8050DC6_BASELINE')
        totalDurationMs     = [int]$swRb.ElapsedMilliseconds
        measuredHttpDownMs  = $downtimeC.measuredDownMs
        httpProbeFailures   = $downtimeC.failedProbes
        forwardSchemaUndone = ($fwdTblCheck -eq 'NONE')
        baselineDataIntact  = ($markerAfterRb -eq 'LEGACY_8050DC6_BASELINE')
    }

    # --- Stage D: Crash Recovery & Watchdog Cold-Boot / Lock Guard ---
    Write-Host "[Stage D] Testing Watchdog lock rejection & DockerCli cold-boot recovery after simulated reboot..." -ForegroundColor Yellow
    [void](Write-GmsRuntimeLedger -WorkspaceRoot $StgRoot -Operation 'Deploy' -Phase 'CONTAINERS_SWITCHED' -TargetReleaseTag ('f' * 40) -RuntimeMode 'DockerCli')
    Set-Content -Path (Join-Path $maintDir "active") -Value "MAINTENANCE_ACTIVE_DEPLOY" -Encoding UTF8
    $wdBlockedOut = & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "gms-autostart-watchdog.ps1") `
        -RuntimeMode DockerCli -RuntimeSpecPath $StgSpecPath -EnvFilePath $StgEnvFile -ProjectName $StgPrefix -StateRoot $StgRoot 2>&1
    $wdBlockedExit = $LASTEXITCODE

    # Clear maintenance & interrupted ledger, stop backend container, let Watchdog recover cold boot!
    Remove-Item -LiteralPath (Join-Path $maintDir "active") -Force -ErrorAction SilentlyContinue
    Clear-GmsRuntimeLedger -WorkspaceRoot $StgRoot
    & docker stop $baseBackend | Out-Null

    $swRec = [System.Diagnostics.Stopwatch]::StartNew()
    $wdRecOut = & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "gms-autostart-watchdog.ps1") `
        -RuntimeMode DockerCli -RuntimeSpecPath $StgSpecPath -EnvFilePath $StgEnvFile -ProjectName $StgPrefix -StateRoot $StgRoot 2>&1
    $wdRecExit = $LASTEXITCODE
    $swRec.Stop()

    $finalHttp = Invoke-WebRequest -Uri "http://127.0.0.1:$StagingHttpPort/api/health" -UseBasicParsing -TimeoutSec 5
    $evidence['stages']['watchdogAndRecovery'] = [ordered]@{
        watchdogBlockedDuringFreeze = ($wdBlockedExit -eq 3 -and (($wdBlockedOut | Out-String) -match 'WATCHDOG WRITER STARTUP BLOCKED'))
        watchdogColdBootRecovered   = ($wdRecExit -eq 0)
        coldBootRecoveryMs          = [int]$swRec.ElapsedMilliseconds
        postRecoveryHttpStatus      = [int]$finalHttp.StatusCode
    }

    $evidence['overallPassed'] = (
        $evidence['stages']['preflightAndPlan']['passed'] -and
        $evidence['stages']['forwardDeployment']['passed'] -and
        $evidence['stages']['postMigrationRollbackTo8050dc6']['passed'] -and
        $evidence['stages']['watchdogAndRecovery']['watchdogBlockedDuringFreeze'] -and
        $evidence['stages']['watchdogAndRecovery']['watchdogColdBootRecovered']
    )

    Set-Content -LiteralPath $EvidenceOutputPath -Value ($evidence | ConvertTo-Json -Depth 10) -Encoding UTF8
    Write-Host "`n==============================================================================" -ForegroundColor Green
    Write-Host "FMS-SKD STAGING REHEARSAL COMPLETE! OverallPassed=$($evidence['overallPassed'])" -ForegroundColor Green
    Write-Host "  Forward Deploy Total=$($swFwd.ElapsedMilliseconds)ms | HTTP Downtime=$($downtimeB.measuredDownMs)ms" -ForegroundColor Green
    Write-Host "  Rollback Total=$($swRb.ElapsedMilliseconds)ms | HTTP Downtime=$($downtimeC.measuredDownMs)ms" -ForegroundColor Green
    Write-Host "  Watchdog Cold Boot Recovery=$($swRec.ElapsedMilliseconds)ms" -ForegroundColor Green
    Write-Host "  Evidence saved to: $EvidenceOutputPath" -ForegroundColor Gray
    Write-Host "==============================================================================" -ForegroundColor Green

    if (-not $evidence['overallPassed']) {
        exit 1
    }
    exit 0
} finally {
    Remove-Item -LiteralPath $ProbeSentinel -Force -ErrorAction SilentlyContinue
    foreach ($cn in @("${StgPrefix}-frontend", "${StgPrefix}-backend", "${StgPrefix}-migrator", "${StgPrefix}-postgres")) {
        & docker rm -f $cn 2>$null | Out-Null
    }
    foreach ($nn in @("${StgPrefix}_proxy-net", "${StgPrefix}_db-net")) {
        & docker network rm $nn 2>$null | Out-Null
    }
    foreach ($vn in @("${StgPrefix}_pgdata", "${StgPrefix}_audit_logs", "${StgPrefix}_uploads", "${StgPrefix}_backups_local")) {
        & docker volume rm $vn 2>$null | Out-Null
    }
    Remove-Item -LiteralPath $StgRoot -Recurse -Force -ErrorAction SilentlyContinue
}
