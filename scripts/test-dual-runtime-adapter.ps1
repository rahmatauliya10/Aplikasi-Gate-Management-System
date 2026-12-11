#!/usr/bin/env pwsh
# ==============================================================================
# GMS Dual-Runtime Adapter & Production Protection Test Suite
# ==============================================================================
# Verifies PS 5.1, PS 7+ (Windows), and Linux CI compatibility across:
# - Runtime specification schema & security invariant enforcement
# - Explicit runtime adapter selection (no silent fallback on Compose failure)
# - Windows binary Authenticode verification enforcement for DockerCli
# - Shared deployment lock, concurrent deploy/watchdog rejection, maintenance freeze
# - Secret-sanitized ACL-restricted rollback snapshots & clean GMS metadata labels
# - Interrupted deployment ledger detection & recovery guard
# - Mocked & optional live DockerCli container integration (-WithLiveDocker)
# ==============================================================================

param(
    [Parameter(Mandatory = $false)]
    [switch]$WithLiveDocker
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$global:LASTEXITCODE = 0

$RepoRoot = (Resolve-Path "$PSScriptRoot\..").Path
Import-Module (Join-Path $PSScriptRoot "runtime\Gms.Runtime.Common.psm1") -Force -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot "runtime\Gms.Runtime.Compose.psm1") -Force -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot "runtime\Gms.Runtime.DockerCli.psm1") -Force -DisableNameChecking

$script:PassCount = 0
$script:FailCount = 0

function Assert-TestCondition {
    param(
        [string]$Name,
        [bool]$Condition,
        [string]$Details = ""
    )
    if ($Condition) {
        $script:PassCount++
        Write-Host "  [PASS] $Name" -ForegroundColor Green
    } else {
        $script:FailCount++
        Write-Host "  [FAIL] $Name :: $Details" -ForegroundColor Red
    }
}

function Assert-ThrowsContaining {
    param(
        [string]$Name,
        [scriptblock]$ScriptBlock,
        [string]$ExpectedPattern
    )
    $threw = $false
    $msg = ""
    try {
        & $ScriptBlock | Out-Null
    } catch {
        $threw = $true
        $msg = $_.Exception.Message
    }
    if ($threw -and ($msg -match $ExpectedPattern)) {
        $script:PassCount++
        Write-Host "  [PASS] $Name" -ForegroundColor Green
    } else {
        $script:FailCount++
        Write-Host "  [FAIL] $Name :: Threw=$threw ExpectedPattern='$ExpectedPattern' Actual='$msg'" -ForegroundColor Red
    }
}

$TempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("gms-dual-test-" + [System.Guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -Path $TempRoot -ItemType Directory -Force | Out-Null

try {
    Write-Host "==============================================================================" -ForegroundColor Cyan
    Write-Host "GMS Dual-Runtime Automated Verification Suite (PS $($PSVersionTable.PSVersion))" -ForegroundColor Cyan
    Write-Host "==============================================================================" -ForegroundColor Cyan

    # 1. Valid declarative runtime specs
    $prodSpec = Import-GmsRuntimeSpecification -SpecPath (Join-Path $RepoRoot "deploy\runtime\gms-production.runtime.json") -WorkspaceRoot $RepoRoot -EnvMap @{ NAS_MOUNT_PATH = $TempRoot } -AllowUnresolvedOptionalVars
    Assert-TestCondition -Name "1a. Load valid gms-production.runtime.json" -Condition ($prodSpec['projectName'] -eq 'aplikasigatemanagementsystem' -and [bool]$prodSpec['networks']['db-net']['internal'] -eq $true)

    $localSpec = Import-GmsRuntimeSpecification -SpecPath (Join-Path $RepoRoot "deploy\runtime\gms-localbackup.runtime.json") -WorkspaceRoot $RepoRoot
    Assert-TestCondition -Name "1b. Load valid gms-localbackup.runtime.json (split backup mounts)" -Condition (
        $localSpec['gateway']['mode'] -eq 'frontend-http-8080' -and
        $localSpec['resolvedVolumes']['backups_local_backend']['source'] -ne $localSpec['resolvedVolumes']['backups_local_migrator']['source']
    )

    # 2. Schema & security invariant negative tests
    $badPortSpecPath = Join-Path $TempRoot "bad-port.json"
    $badObj = Get-Content (Join-Path $RepoRoot "deploy\runtime\gms-localbackup.runtime.json") -Raw | ConvertFrom-Json
    $badObj.services.backend.ports = @("3001:3001")
    Set-Content -LiteralPath $badPortSpecPath -Value ($badObj | ConvertTo-Json -Depth 10) -Encoding UTF8
    Assert-ThrowsContaining -Name "2a. Reject spec exposing backend host port 3001" -ExpectedPattern "services\.backend\.ports must be empty" -ScriptBlock {
        Import-GmsRuntimeSpecification -SpecPath $badPortSpecPath -WorkspaceRoot $TempRoot
    }

    $badDbNetPath = Join-Path $TempRoot "bad-dbnet.json"
    $badDbNet = Get-Content (Join-Path $RepoRoot "deploy\runtime\gms-localbackup.runtime.json") -Raw | ConvertFrom-Json
    $badDbNet.networks.'db-net'.internal = $false
    Set-Content -LiteralPath $badDbNetPath -Value ($badDbNet | ConvertTo-Json -Depth 10) -Encoding UTF8
    Assert-ThrowsContaining -Name "2b. Reject spec with non-internal db-net" -ExpectedPattern "db-net\.internal must be true" -ScriptBlock {
        Import-GmsRuntimeSpecification -SpecPath $badDbNetPath -WorkspaceRoot $TempRoot
    }

    $badMigNetPath = Join-Path $TempRoot "bad-mignet.json"
    $badMigNet = Get-Content (Join-Path $RepoRoot "deploy\runtime\gms-localbackup.runtime.json") -Raw | ConvertFrom-Json
    $badMigNet.services.migrator.networks = @("db-net", "proxy-net")
    Set-Content -LiteralPath $badMigNetPath -Value ($badMigNet | ConvertTo-Json -Depth 10) -Encoding UTF8
    Assert-ThrowsContaining -Name "2c. Reject spec placing migrator on proxy-net" -ExpectedPattern "migrator\.networks must strictly be" -ScriptBlock {
        Import-GmsRuntimeSpecification -SpecPath $badMigNetPath -WorkspaceRoot $TempRoot
    }

    # 3. Explicit adapter selection & NO silent fallback when Compose is blocked/broken
    Assert-ThrowsContaining -Name "3a. Explicit Compose failure does NOT silently fall back to DockerCli" -ExpectedPattern "silent fallback is disabled" -ScriptBlock {
        $mockComposeFail = {
            param([string[]]$DockerArgs)
            $global:LASTEXITCODE = 1
            return "blocked by policy"
        }
        Select-GmsRuntimeAdapter -RuntimeMode "Compose" -DockerExecutor $mockComposeFail
    }

    if (Test-GmsIsWindows) {
        Assert-ThrowsContaining -Name "3b. DockerCli rejects unsigned/invalid Authenticode binary on Windows" -ExpectedPattern "failed Authenticode signature" -ScriptBlock {
            $mockUnsigned = {
                param([string]$Path)
                return [PSCustomObject]@{ Valid = $false; Status = 'NotSigned'; Signer = ''; Path = $Path }
            }
            Select-GmsRuntimeAdapter -RuntimeMode "DockerCli" -SignatureInspector $mockUnsigned
        }

        $selWin = Select-GmsRuntimeAdapter -RuntimeMode "DockerCli"
        Assert-TestCondition -Name "3c. Real signed docker.exe passes Authenticode verification on Windows" -Condition ($selWin.Mode -eq 'DockerCli')
    } else {
        $hasDockerBin = [bool](Get-Command docker -ErrorAction SilentlyContinue)
        $selLin = if ($hasDockerBin) {
            Select-GmsRuntimeAdapter -RuntimeMode "DockerCli" -SkipBinaryChecks
        } else {
            Select-GmsRuntimeAdapter -RuntimeMode "DockerCli" -SkipBinaryChecks -DockerExecutor { param([string[]]$DockerArgs) $global:LASTEXITCODE = 0; '' }
        }
        Assert-TestCondition -Name "3c. Linux DockerCli adapter selection succeeds" -Condition ($selLin.Mode -eq 'DockerCli')
    }

    # 4. Shared lock concurrency rejection + Watchdog writer freeze guard
    $lockRoot = Join-Path $TempRoot "lock-state"
    New-Item -Path $lockRoot -ItemType Directory -Force | Out-Null
    $lockHandle = Enter-GmsDeploymentLock -WorkspaceRoot $lockRoot -Operation 'Deploy' -TargetReleaseTag ('a' * 40) -RuntimeMode 'DockerCli'
    try {
        Assert-ThrowsContaining -Name "4a. Concurrent Enter-GmsDeploymentLock rejected fail-closed" -ExpectedPattern "CRITICAL CONCURRENCY VIOLATION" -ScriptBlock {
            Enter-GmsDeploymentLock -WorkspaceRoot $lockRoot -Operation 'Rollback' -TargetReleaseTag '8050dc6' -RuntimeMode 'DockerCli'
        }

        $envDummy = Join-Path $TempRoot "dummy.env"
        Set-Content -LiteralPath $envDummy -Value "POSTGRES_PASSWORD=testpass`n" -Encoding UTF8
        $freezeCheck = Test-GmsActiveOperationFreeze -WorkspaceRoot $lockRoot
        Assert-TestCondition -Name "4b. Test-GmsActiveOperationFreeze detects active deployment.lock" -Condition ($freezeCheck.Frozen -and ($freezeCheck.Reasons -join ',') -match 'deployment\.lock')

        # Run watchdog process while deployment.lock is held -> MUST exit 3 without touching Docker
        $wdScript = Join-Path $PSScriptRoot "gms-autostart-watchdog.ps1"
        $psExe = if (Get-Command pwsh.exe -ErrorAction SilentlyContinue) { "pwsh.exe" } elseif (Get-Command pwsh -ErrorAction SilentlyContinue) { "pwsh" } else { "powershell.exe" }
        $oldEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try {
            $wdOut = & $psExe -NoProfile -ExecutionPolicy Bypass -File $wdScript -EnvFilePath $envDummy -RuntimeMode DockerCli -RuntimeSpecPath (Join-Path $RepoRoot "deploy\runtime\gms-localbackup.runtime.json") -StateRoot $lockRoot -SkipBinarySignatureCheck 2>&1
            $wdExit = $LASTEXITCODE
        } finally { $ErrorActionPreference = $oldEap }
        Assert-TestCondition -Name "4c. Watchdog refuses writer startup during held deployment.lock (Exit=3)" -Condition ($wdExit -eq 3 -and (($wdOut | Out-String) -match "WATCHDOG WRITER STARTUP BLOCKED"))
    } finally {
        Exit-GmsDeploymentLock -LockHandle $lockHandle
    }

    # 5. Interrupted deployment ledger detection
    $ledgerRoot = Join-Path $TempRoot "ledger-state"
    [void](Write-GmsRuntimeLedger -WorkspaceRoot $ledgerRoot -Operation 'Deploy' -Phase 'MIGRATION_STARTED' -TargetReleaseTag ('b' * 40) -RuntimeMode 'DockerCli' -MigrationStarted $true)
    $loadedLedger = Get-GmsRuntimeLedger -WorkspaceRoot $ledgerRoot
    Assert-TestCondition -Name "5a. Runtime ledger persists MIGRATION_STARTED state" -Condition ($loadedLedger.phase -eq 'MIGRATION_STARTED' -and [bool]$loadedLedger.migrationStarted -eq $true)

    $deployScript = Join-Path $PSScriptRoot "deploy-with-rollback.ps1"
    $envLedger = Join-Path $TempRoot "ledger.env"
    Set-Content -LiteralPath $envLedger -Value "POSTGRES_PASSWORD=testpass`n" -Encoding UTF8
    $psExe = if (Get-Command pwsh.exe -ErrorAction SilentlyContinue) { "pwsh.exe" } elseif (Get-Command pwsh -ErrorAction SilentlyContinue) { "pwsh" } else { "powershell.exe" }
    $oldEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $doubleRunOut = & $psExe -NoProfile -ExecutionPolicy Bypass -File $deployScript -TargetReleaseTag ('c' * 40) -RuntimeMode DockerCli -RuntimeSpecPath (Join-Path $RepoRoot "deploy\runtime\gms-localbackup.runtime.json") -EnvFilePath $envLedger -StateRoot $ledgerRoot -SkipBinarySignatureCheck 2>&1
        $doubleRunExit = $LASTEXITCODE
    } finally { $ErrorActionPreference = $oldEap }
    Assert-TestCondition -Name "5b. Double-run over interrupted ledger fails closed without -RecoverInterrupted" -Condition ($doubleRunExit -ne 0 -and (($doubleRunOut | Out-String) -match "CRITICAL RECOVERY GUARD")) -Details "Exit=$doubleRunExit Out=$($doubleRunOut | Out-String)"

    # 6. Secret sanitization in snapshot + migrator env + zero fake Compose labels
    $snapDirRoot = Join-Path $TempRoot "snap-root"
    New-Item -Path $snapDirRoot -ItemType Directory -Force | Out-Null
    $mockDockerInspect = {
        param([string[]]$DockerArgs)
        if ($DockerArgs[0] -eq 'inspect') {
            $global:LASTEXITCODE = 0
            return '[{"State":{"Status":"running"},"Image":"sha256:111","Config":{"Image":"ghcr.io/rahmatauliya10/gms-backend@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","Labels":{"com.gms.managed":"true","com.docker.compose.project":"aplikasigatemanagementsystem"},"Env":["PORT=3001","JWT_ACCESS_SECRET=SUPER_SECRET_VALUE_999","DATABASE_URL=postgresql://u:secret@postgres:5432/gms"]},"Mounts":[]}]'
        }
        if ($DockerArgs[0] -eq 'image' -and $DockerArgs[1] -eq 'inspect') {
            $global:LASTEXITCODE = 0
            return '["ghcr.io/rahmatauliya10/gms-backend@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"]'
        }
        $global:LASTEXITCODE = 0
        return ''
    }
    $snapFile = New-GmsRollbackSnapshot -Spec $localSpec -WorkspaceRoot $snapDirRoot -DockerExecutor $mockDockerInspect
    $snapRaw = Get-Content -LiteralPath $snapFile -Raw
    Assert-TestCondition -Name "6a. Rollback snapshot strips JWT_ACCESS_SECRET & DATABASE_URL" -Condition ((-not $snapRaw.Contains("SUPER_SECRET_VALUE_999")) -and ($snapRaw -match '\*\*\*REDACTED\*\*\*'))

    $migEnvMap = Build-GmsServiceEnvironmentMap -Context @{
        Spec = $localSpec
        EnvFilePath = $envLedger
        DotEnvMap = @{
            POSTGRES_USER = 'postgres'
            POSTGRES_PASSWORD = 'pw1'
            GMS_OWNER_PASSWORD = 'ownerpw'
            BACKUP_SIGNATURE_SECRET = 'bkpsig'
            JWT_ACCESS_SECRET = 'MUST_NOT_LEAK_TO_MIGRATOR'
            JWT_REFRESH_SECRET = 'MUST_NOT_LEAK_REFRESH'
        }
    } -ServiceName 'migrator'
    Assert-TestCondition -Name "6b. Migrator environment strips JWT secrets" -Condition ((-not $migEnvMap.Contains('JWT_ACCESS_SECRET')) -and (-not $migEnvMap.Contains('JWT_REFRESH_SECRET')))

    $dockerArgs = New-GmsDockerContainerArgs -Spec $localSpec -ServiceName 'backend' -ImageRef ('ghcr.io/rahmatauliya10/gms-backend@sha256:' + ('a' * 64)) -PrimaryNetworkKey 'db-net' -GitSha ('d' * 40)
    $dockerArgsJoined = $dockerArgs -join ' '
    Assert-TestCondition -Name "6c. DockerCli uses clean com.gms.* ownership labels & NO fake Compose hash labels" -Condition (($dockerArgsJoined -match 'com\.gms\.managed=true') -and ($dockerArgsJoined -notmatch 'com\.docker\.compose\.config-hash'))

    # 7. Mocked Postgres protection & Mount mismatch rejection
    $mockBadPg = {
        param([string[]]$DockerArgs)
        $global:LASTEXITCODE = 0
        if ($DockerArgs[0] -eq 'inspect') {
            return '[{"State":{"Status":"running","Health":{"Status":"healthy"}},"Mounts":[{"Type":"volume","Name":"wrong_volume","Destination":"/var/lib/postgresql/data","RW":true}],"NetworkSettings":{"Ports":{},"Networks":{"aplikasigatemanagementsystem_db-net":{}}}}]'
        }
        return ''
    }
    Assert-ThrowsContaining -Name "7a. Assert-GmsPostgresProtected rejects wrong pgdata volume" -ExpectedPattern "expected protected volume" -ScriptBlock {
        Assert-GmsPostgresProtected -Spec $localSpec -RequireRunning -DockerExecutor $mockBadPg
    }

    $mockBadBind = {
        param([string[]]$DockerArgs)
        $global:LASTEXITCODE = 0
        if ($DockerArgs[0] -eq 'volume' -and $DockerArgs[1] -eq 'inspect') { return '[{}]' }
        if ($DockerArgs[0] -eq 'inspect' -and $DockerArgs[1] -eq 'gate-system-backend') {
            return '[{"Mounts":[{"Type":"volume","Name":"wrong_bkp","Destination":"/app/backups/local","RW":true}]}]'
        }
        return ''
    }
    Assert-ThrowsContaining -Name "7b. Assert-GmsExistingMountsAndVolumes rejects mismatched backend mount source" -ExpectedPattern "Volume source mismatch" -ScriptBlock {
        Assert-GmsExistingMountsAndVolumes -Spec $localSpec -SkipHostPathCheck -DockerExecutor $mockBadBind
    }

    # 8. Optional Live Isolated Docker Integration Test
    if ($WithLiveDocker) {
        Write-Host "`n--- Running Live Isolated DockerCli Adapter Integration Tests ---" -ForegroundColor Yellow
        $liveId = [System.Guid]::NewGuid().ToString('N').Substring(0, 6)
        $livePrefix = "gms_dualtst_$liveId"
        $liveWork = Join-Path $TempRoot "live-$liveId"
        New-Item -Path (Join-Path $liveWork "uploads") -ItemType Directory -Force | Out-Null
        New-Item -Path (Join-Path $liveWork "maintenance") -ItemType Directory -Force | Out-Null
        New-Item -Path (Join-Path $liveWork "backups\local") -ItemType Directory -Force | Out-Null
        New-Item -Path (Join-Path $liveWork "nginx\conf.d") -ItemType Directory -Force | Out-Null

        $liveEnv = Join-Path $liveWork "test.env"
        Set-Content -LiteralPath $liveEnv -Value "POSTGRES_USER=postgres`nPOSTGRES_PASSWORD=livepass123`nPOSTGRES_DB=gms`nJWT_ACCESS_SECRET=testsecret123`nJWT_REFRESH_SECRET=testrefresh123`nBACKUP_SIGNATURE_SECRET=testbkp123`nCORS_ORIGIN=http://127.0.0.1:18088`n" -Encoding UTF8

        # Create Nginx reverse-proxy conf using dynamic Docker DNS resolution for 'backend'
        Set-Content -LiteralPath (Join-Path $liveWork "nginx\conf.d\default.conf") -Value @'
server {
    listen 80;
    resolver 127.0.0.11 valid=5s;
    location = / {
        default_type text/plain;
        return 200 'FRONTEND_OK';
    }
    location /api/ {
        set $be http://backend:3001;
        proxy_pass $be;
    }
}
'@ -Encoding UTF8

        $liveSpecPath = Join-Path $liveWork "live.runtime.json"
        $liveSpecObj = [ordered]@{
            schemaVersion = "1.0.0"
            environmentId = "GMS-CI-LIVE-$liveId"
            projectName   = $livePrefix
            envFile       = $liveEnv
            gateway       = [ordered]@{
                mode                     = "frontend-http-8080"
                httpPort                 = 18088
                httpsPort                = $null
                requireNginx             = $false
                internalBackendPort      = 3001
                exposeBackendPortToHost  = $false
                exposePostgresPortToHost = $false
            }
            networks = [ordered]@{
                "db-net"    = [ordered]@{ name = "${livePrefix}_db-net"; driver = "bridge"; internal = $true }
                "proxy-net" = [ordered]@{ name = "${livePrefix}_proxy-net"; driver = "bridge"; internal = $false }
            }
            volumes = [ordered]@{
                pgdata                 = [ordered]@{ type = "volume"; source = "${livePrefix}_pgdata"; external = $true; protected = $true }
                audit_logs             = [ordered]@{ type = "volume"; source = "${livePrefix}_audit"; external = $true; protected = $true }
                uploads                = [ordered]@{ type = "volume"; source = "${livePrefix}_uploads"; external = $true; protected = $true }
                maintenance            = [ordered]@{ type = "bind"; source = "./maintenance"; external = $false; protected = $true }
                backups_local_backend  = [ordered]@{ type = "volume"; source = "${livePrefix}_bkp_be"; external = $true; protected = $true }
                backups_local_migrator = [ordered]@{ type = "bind"; source = "./backups/local"; external = $false; protected = $true }
                fe_conf                = [ordered]@{ type = "bind"; source = "./nginx/conf.d"; external = $false; protected = $false }
            }
            services = [ordered]@{
                postgres = [ordered]@{
                    containerName = "${livePrefix}-pg"
                    image         = "postgres:15.12-alpine"
                    networks      = @("db-net")
                    ports         = @()
                    mounts        = @(@{ volumeKey = "pgdata"; target = "/var/lib/postgresql/data"; readOnly = $false })
                    restartPolicy = "unless-stopped"
                    protected     = $true
                }
                migrator = [ordered]@{
                    containerName    = "${livePrefix}-mig"
                    repository       = "node"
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
                backend = [ordered]@{
                    containerName  = "${livePrefix}-be"
                    repository     = "node"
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
                    resources      = @{ cpus = "0.5"; memory = "256M" }
                    healthcheck    = @{ test = @("CMD-SHELL", "node -e `"require('http').get('http://127.0.0.1:3001/api/health',r=>process.exit(r.statusCode===200?0:1)).on('error',()=>process.exit(1))`""); intervalSec = 2; timeoutSec = 2; retries = 10; startPeriodSec = 1 }
                    logging        = @{ driver = "json-file"; maxSize = "5m"; maxFile = "2" }
                    command        = @("node", "-e", "require('http').createServer((req,res)=>{res.writeHead(200);res.end('API_OK')}).listen(3001,'0.0.0.0')")
                    environment    = @{
                        NODE_ENV = "production"
                    }
                }
                frontend = [ordered]@{
                    containerName  = "${livePrefix}-fe"
                    repository     = "nginx"
                    networks       = @("proxy-net")
                    networkAliases = [ordered]@{ "proxy-net" = "frontend" }
                    ports          = @("18088:80")
                    mounts         = @(@{ volumeKey = "fe_conf"; target = "/etc/nginx/conf.d"; readOnly = $true })
                    restartPolicy  = "unless-stopped"
                    securityOpt    = @("no-new-privileges:true")
                    capDrop        = @("ALL")
                    capAdd         = @("NET_BIND_SERVICE", "CHOWN", "SETUID", "SETGID")
                    resources      = @{ cpus = "0.25"; memory = "128M" }
                    healthcheck    = @{ test = @("CMD-SHELL", "wget -qO- http://127.0.0.1:80/ >/dev/null || exit 1"); intervalSec = 2; timeoutSec = 2; retries = 5; startPeriodSec = 1 }
                    logging        = @{ driver = "json-file"; maxSize = "5m"; maxFile = "2" }
                }
            }
        }
        Set-Content -LiteralPath $liveSpecPath -Value ($liveSpecObj | ConvertTo-Json -Depth 10) -Encoding UTF8

        try {
            & docker volume create "${livePrefix}_pgdata" | Out-Null
            & docker volume create "${livePrefix}_audit" | Out-Null
            & docker volume create "${livePrefix}_uploads" | Out-Null
            & docker volume create "${livePrefix}_bkp_be" | Out-Null

            $loadedLive = Import-GmsRuntimeSpecification -SpecPath $liveSpecPath -WorkspaceRoot $liveWork
            $liveCtx = @{
                RuntimeMode                = 'DockerCli'
                WorkspaceRoot              = $liveWork
                StateRoot                  = $liveWork
                ProjectName                = $livePrefix
                ComposeFile                = ''
                EnvFilePath                = $liveEnv
                Spec                       = $loadedLive
                DotEnvMap                  = (Read-GmsDotEnv -EnvFilePath $liveEnv)
                BackendImage               = 'node:22-alpine'
                FrontendImage              = 'nginx:1.27.4-alpine'
                MigratorImage              = 'node:22-alpine'
                GitSha                     = ('e' * 40)
                AllowCreateMissingPostgres = $true
            }

            # Pull/check base images only if missing locally
            foreach ($img in @('postgres:15.12-alpine', 'node:22-alpine', 'nginx:1.27.4-alpine')) {
                $present = (& docker images -q $img 2>$null | Out-String).Trim()
                if (-not $present) { & docker pull $img | Out-Null }
            }

            # Deploy initial stack & seed postgres row
            [void](Deploy-GmsDockerCliServices -Context $liveCtx)
            $pgIdBefore = (& docker inspect --format '{{.Id}}' "${livePrefix}-pg" | Out-String).Trim()

            # Wait up to 20s for postgres ready then seed persistence row
            for ($w = 0; $w -lt 15; $w++) {
                & docker exec "${livePrefix}-pg" pg_isready -U postgres -d gms 2>$null | Out-Null
                if ($LASTEXITCODE -eq 0) { break }
                Start-Sleep -Seconds 1
            }
            & docker exec "${livePrefix}-pg" psql -U postgres -d gms -c "CREATE TABLE IF NOT EXISTS dual_test(v TEXT); INSERT INTO dual_test(v) VALUES ('persisted_row');" | Out-Null

            # Re-deploy with AllowCreateMissingPostgres=$false -> Postgres must NEVER be recreated!
            $liveCtx['AllowCreateMissingPostgres'] = $false
            [void](Assert-GmsDockerCliPreflight -Context $liveCtx)
            [void](Deploy-GmsDockerCliServices -Context $liveCtx)
            $pgIdAfter = (& docker inspect --format '{{.Id}}' "${livePrefix}-pg" | Out-String).Trim()
            $rowCheck = (& docker exec "${livePrefix}-pg" psql -t -A -U postgres -d gms -c "SELECT v FROM dual_test LIMIT 1;" | Out-String).Trim()

            Assert-TestCondition -Name "8a. Live DockerCli never recreates existing postgres container" -Condition ($pgIdBefore -eq $pgIdAfter)
            Assert-TestCondition -Name "8b. Live DockerCli preserves PostgreSQL data in pgdata" -Condition ($rowCheck -eq 'persisted_row')

            # Verify HTTP gateway 18088 -> frontend -> DNS 'backend' -> :3001 while host port 3001 is unbound
            $healthRes = Test-GmsDockerCliHealth -Context $liveCtx -RequireFrontend:$true -RequireNginx:$false
            $rawContent = (Invoke-WebRequest -Uri "http://127.0.0.1:18088/api/health" -UseBasicParsing -TimeoutSec 5).Content
            $apiBody = if ($rawContent -is [byte[]]) { [System.Text.Encoding]::UTF8.GetString($rawContent) } else { [string]$rawContent }
            $bePortOut = (& docker port "${livePrefix}-be" 2>$null | Out-String).Trim()
            Assert-TestCondition -Name "8c. Live Nginx/Frontend resolves 'backend' DNS & serves /api/health over 18088 without exposing 3001" -Condition ($healthRes.DnsVerified -and ($apiBody.Trim() -eq 'API_OK') -and [string]::IsNullOrWhiteSpace($bePortOut)) -Details "Dns=$($healthRes.DnsVerified) Body='$apiBody' BePorts='$bePortOut'"

            # Stop backend -> test Watchdog cold-boot recovery in DockerCli mode
            & docker stop "${livePrefix}-be" | Out-Null
            $wdLiveOut = & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "gms-autostart-watchdog.ps1") -EnvFilePath $liveEnv -ProjectName $livePrefix -RuntimeMode DockerCli -RuntimeSpecPath $liveSpecPath -StateRoot $liveWork -SkipBinarySignatureCheck 2>&1
            $wdLiveExit = $LASTEXITCODE
            $wdLiveStr = ($wdLiveOut | Out-String)
            Assert-TestCondition -Name "8d. Live Watchdog DockerCli cold-boot restarts stopped backend cleanly" -Condition ($wdLiveExit -eq 0 -and ($wdLiveStr -match 'DockerCli Watchdog verification PASSED')) -Details "Exit=$wdLiveExit Out=$($wdLiveStr.Substring(0, [Math]::Min(400, $wdLiveStr.Length)))"
        } finally {
            foreach ($cn in @("${livePrefix}-fe", "${livePrefix}-be", "${livePrefix}-mig", "${livePrefix}-pg")) {
                & docker rm -f $cn 2>$null | Out-Null
            }
            foreach ($nn in @("${livePrefix}_proxy-net", "${livePrefix}_db-net")) {
                & docker network rm $nn 2>$null | Out-Null
            }
            foreach ($vn in @("${livePrefix}_pgdata", "${livePrefix}_audit", "${livePrefix}_uploads", "${livePrefix}_bkp_be")) {
                & docker volume rm $vn 2>$null | Out-Null
            }
        }
    }

    Write-Host "`nSummary: Passed=$($script:PassCount), Failed=$($script:FailCount)" -ForegroundColor Cyan
    if ($script:FailCount -gt 0) {
        exit 1
    }
    exit 0
} finally {
    Remove-Item -LiteralPath $TempRoot -Recurse -Force -ErrorAction SilentlyContinue
}
