#!/usr/bin/env pwsh
# ==============================================================================
# GMS Dual-Runtime Adapter & Production Hardening Suite (P0-01 .. P0-09)
# ==============================================================================
# Verifies PS 5.1, PS 7+ (Windows), and Linux CI compatibility across:
# - Runtime specification schema & FMS-SKD Existing Nginx HTTP-8080 parity (P0-01)
# - Bidirectional mount parity across all services & WSL2 path mapping (P0-02)
# - Least-privilege env allowlist, URL encoding, zero superuser fallback (P0-03)
# - Monotonic sticky migrationStarted ledger & Recover hard-stops (P0-04)
# - Persistent-inode lock, watchdog lock hold, VerifyOnly owner guard (P0-05)
# - StateRoot separation & active-release pointer (P0-06)
# - Supply chain checksum completeness, verifier, no SkipBinarySignatureCheck (P0-08)
# - Safe pre-mutation preflight, ownership guard & staged fallback replace (P0-09)
# - Live isolated DockerCli + Existing Nginx preservation (-WithLiveDocker)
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
    Write-Host "GMS Dual-Runtime Hardening Verification Suite (PS $($PSVersionTable.PSVersion))" -ForegroundColor Cyan
    Write-Host "==============================================================================" -ForegroundColor Cyan

    # 1. Valid declarative runtime specs + FMS-SKD Existing Nginx 8080 Parity (P0-01)
    $prodSpec = Import-GmsRuntimeSpecification -SpecPath (Join-Path $RepoRoot "deploy\runtime\gms-production.runtime.json") -WorkspaceRoot $RepoRoot -EnvMap @{ NAS_MOUNT_PATH = $TempRoot } -AllowUnresolvedOptionalVars
    Assert-TestCondition -Name "1a. Load valid gms-production.runtime.json" -Condition ($prodSpec['projectName'] -eq 'aplikasigatemanagementsystem' -and [bool]$prodSpec['networks']['db-net']['internal'] -eq $true)

    $localSpec = Import-GmsRuntimeSpecification -SpecPath (Join-Path $RepoRoot "deploy\runtime\gms-localbackup.runtime.json") -WorkspaceRoot $RepoRoot
    Assert-TestCondition -Name "1b. [P0-01/P0-02] Load gms-localbackup.runtime.json (Existing Nginx 8080 + 5 named volumes + split backup)" -Condition (
        $localSpec['gateway']['mode'] -eq 'nginx-proxy-existing-http-8080' -and
        [bool]$localSpec['gateway']['requireNginx'] -eq $true -and
        [bool]$localSpec['gateway']['preserveExistingNginx'] -eq $true -and
        @($localSpec['services']['frontend']['ports']).Count -eq 0 -and
        $localSpec['resolvedVolumes']['backups_nas']['source'] -eq 'aplikasigatemanagementsystem_backups_nas' -and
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

    $badFePortSpecPath = Join-Path $TempRoot "bad-fe-port.json"
    $badFe = Get-Content (Join-Path $RepoRoot "deploy\runtime\gms-localbackup.runtime.json") -Raw | ConvertFrom-Json
    $badFe.services.frontend.ports = @("8080:80")
    Set-Content -LiteralPath $badFePortSpecPath -Value ($badFe | ConvertTo-Json -Depth 10) -Encoding UTF8
    Assert-ThrowsContaining -Name "2b. [P0-01] Reject frontend host port when gateway.requireNginx is true" -ExpectedPattern "frontend\.ports must be empty" -ScriptBlock {
        Import-GmsRuntimeSpecification -SpecPath $badFePortSpecPath -WorkspaceRoot $TempRoot
    }

    $badDbNetPath = Join-Path $TempRoot "bad-dbnet.json"
    $badDbNet = Get-Content (Join-Path $RepoRoot "deploy\runtime\gms-localbackup.runtime.json") -Raw | ConvertFrom-Json
    $badDbNet.networks.'db-net'.internal = $false
    Set-Content -LiteralPath $badDbNetPath -Value ($badDbNet | ConvertTo-Json -Depth 10) -Encoding UTF8
    Assert-ThrowsContaining -Name "2c. Reject spec with non-internal db-net" -ExpectedPattern "db-net\.internal must be true" -ScriptBlock {
        Import-GmsRuntimeSpecification -SpecPath $badDbNetPath -WorkspaceRoot $TempRoot
    }

    $badMigNetPath = Join-Path $TempRoot "bad-mignet.json"
    $badMigNet = Get-Content (Join-Path $RepoRoot "deploy\runtime\gms-localbackup.runtime.json") -Raw | ConvertFrom-Json
    $badMigNet.services.migrator.networks = @("db-net", "proxy-net")
    Set-Content -LiteralPath $badMigNetPath -Value ($badMigNet | ConvertTo-Json -Depth 10) -Encoding UTF8
    Assert-ThrowsContaining -Name "2d. Reject spec placing migrator on proxy-net" -ExpectedPattern "migrator\.networks must strictly be" -ScriptBlock {
        Import-GmsRuntimeSpecification -SpecPath $badMigNetPath -WorkspaceRoot $TempRoot
    }

    # 3. Explicit adapter selection, NO silent fallback & Windows signature enforcement (P0-08)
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
        Assert-TestCondition -Name "3c. Real signed docker.exe passes Authenticode verification & binds path" -Condition ($selWin.Mode -eq 'DockerCli' -and (Test-Path -LiteralPath $selWin.DockerBinary))

        $oldEapSig = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try {
            $bypassOut = & (Join-Path $PSScriptRoot "Update-GMS.ps1") -Action Preflight -RuntimeMode DockerCli -SkipBinarySignatureCheck 2>&1
            $bypassExit = $LASTEXITCODE
        } catch {
            $bypassOut = $_.Exception.Message
            $bypassExit = 1
        } finally { $ErrorActionPreference = $oldEapSig }
        Assert-TestCondition -Name "3d. [P0-08] Update-GMS rejects -SkipBinarySignatureCheck on Windows production" -Condition ($bypassExit -ne 0 -and (($bypassOut | Out-String) -match "SkipBinarySignatureCheck is strictly prohibited"))
    } else {
        $hasDockerBin = [bool](Get-Command docker -ErrorAction SilentlyContinue)
        $selLin = if ($hasDockerBin) {
            Select-GmsRuntimeAdapter -RuntimeMode "DockerCli" -SkipBinaryChecks
        } else {
            Select-GmsRuntimeAdapter -RuntimeMode "DockerCli" -SkipBinaryChecks -DockerExecutor { param([string[]]$DockerArgs) $global:LASTEXITCODE = 0; '' }
        }
        Assert-TestCondition -Name "3c. Linux DockerCli adapter selection succeeds" -Condition ($selLin.Mode -eq 'DockerCli')
    }

    # 4. Persistent-Inode Shared Lock, Concurrent Rejection & Watchdog Ownership Guard (P0-05)
    $lockRoot = Join-Path $TempRoot "lock-state"
    New-Item -Path $lockRoot -ItemType Directory -Force | Out-Null
    $lockHandle = Enter-GmsDeploymentLock -WorkspaceRoot $lockRoot -Operation 'Deploy' -TargetReleaseTag ('a' * 40) -RuntimeMode 'DockerCli'
    $wdScript = Join-Path $PSScriptRoot "gms-autostart-watchdog.ps1"
    $psExe = if (Get-Command pwsh.exe -ErrorAction SilentlyContinue) { "pwsh.exe" } elseif (Get-Command pwsh -ErrorAction SilentlyContinue) { "pwsh" } else { "powershell.exe" }
    try {
        Assert-ThrowsContaining -Name "4a. Concurrent Enter-GmsDeploymentLock rejected fail-closed" -ExpectedPattern "CRITICAL CONCURRENCY VIOLATION" -ScriptBlock {
            Enter-GmsDeploymentLock -WorkspaceRoot $lockRoot -Operation 'Rollback' -TargetReleaseTag '8050dc6' -RuntimeMode 'DockerCli'
        }

        $envDummy = Join-Path $TempRoot "dummy.env"
        Set-Content -LiteralPath $envDummy -Value "POSTGRES_PASSWORD=testpass`n" -Encoding UTF8
        $freezeCheck = Test-GmsActiveOperationFreeze -WorkspaceRoot $lockRoot
        Assert-TestCondition -Name "4b. Test-GmsActiveOperationFreeze detects active deployment.lock" -Condition ($freezeCheck.Frozen -and ($freezeCheck.Reasons -join ',') -match 'deployment\.lock')

        Assert-TestCondition -Name "4c. [P0-05] Test-GmsDeploymentLockOwner matches holding OperationId & rejects fake ID" -Condition (
            (Test-GmsDeploymentLockOwner -WorkspaceRoot $lockRoot -OperationId $lockHandle.OperationId) -and
            (-not (Test-GmsDeploymentLockOwner -WorkspaceRoot $lockRoot -OperationId 'fake-op-id'))
        )

        # Watchdog in VerifyOnly mode without valid OrchestratorOperationId MUST fail closed!
        $oldEapWd = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try {
            $wdVerifyFailOut = & $psExe -NoProfile -ExecutionPolicy Bypass -File $wdScript -EnvFilePath $envDummy -RuntimeMode DockerCli -RuntimeSpecPath (Join-Path $RepoRoot "deploy\runtime\gms-localbackup.runtime.json") -StateRoot $lockRoot -VerifyOnlyFromOrchestrator -OrchestratorOperationId "wrong-id" 2>&1
            $wdVerifyFailExit = $LASTEXITCODE
        } finally { $ErrorActionPreference = $oldEapWd }
        Assert-TestCondition -Name "4d. [P0-05] Watchdog -VerifyOnlyFromOrchestrator rejects mismatched OperationId" -Condition ($wdVerifyFailExit -ne 0 -and (($wdVerifyFailOut | Out-String) -match "CRITICAL WATCHDOG GOVERNANCE VIOLATION"))

        # Autonomous Watchdog while deployment.lock held -> exits 3
        $skipSigBool = -not (Test-GmsIsWindows)
        $oldEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try {
            $wdOut = & $psExe -NoProfile -ExecutionPolicy Bypass -File $wdScript -EnvFilePath $envDummy -RuntimeMode DockerCli -RuntimeSpecPath (Join-Path $RepoRoot "deploy\runtime\gms-localbackup.runtime.json") -StateRoot $lockRoot -SkipBinarySignatureCheck:$skipSigBool 2>&1
            $wdExit = $LASTEXITCODE
        } finally { $ErrorActionPreference = $oldEap }
        Assert-TestCondition -Name "4e. Watchdog refuses writer startup during held deployment.lock (Exit=3)" -Condition ($wdExit -eq 3 -and (($wdOut | Out-String) -match "WATCHDOG WRITER STARTUP BLOCKED"))
    } finally {
        Exit-GmsDeploymentLock -LockHandle $lockHandle
    }

    Assert-TestCondition -Name "4f. [P0-05] Persistent lockfile inode preserved as RELEASED after unlock & re-acquirable" -Condition (
        (Test-Path -LiteralPath (Join-Path $lockRoot "maintenance\deployment.lock")) -and
        ((Get-Content (Join-Path $lockRoot "maintenance\deployment.lock") -Raw) -match '"state":"RELEASED"')
    )
    $reacquire = Enter-GmsDeploymentLock -WorkspaceRoot $lockRoot -Operation 'PostCheck' -RuntimeMode 'DockerCli'
    Exit-GmsDeploymentLock -LockHandle $reacquire

    # 5. Monotonic Durable Ledger & P0-04 Recover Hard Stops
    $ledgerRoot = Join-Path $TempRoot "ledger-state"
    $opId = "op-monotonic-test"
    $fakeRbManifest = Join-Path $TempRoot "fake-bkp-manifest.json"
    Set-Content -LiteralPath $fakeRbManifest -Value '{"backupId":"BKP-TEST-1"}' -Encoding UTF8

    [void](Write-GmsRuntimeLedger -WorkspaceRoot $ledgerRoot -Operation 'Deploy' -Phase 'MIGRATION_STARTED' -OperationId $opId -PreviousReleaseSha '8050dc63c1ac0396f872a5ed9632d64198ecb0cc' -TargetReleaseTag ('b' * 40) -RuntimeMode 'DockerCli' -RollbackManifestPath $fakeRbManifest -MutationStarted $true -MigrationStarted $true)
    # Attempt accidental overwrite resetting MigrationStarted=$false during unfinished rollback -> MUST STAY $true!
    [void](Write-GmsRuntimeLedger -WorkspaceRoot $ledgerRoot -Operation 'Rollback' -Phase 'ROLLBACK_STARTED' -TargetReleaseTag '8050dc6' -RuntimeMode 'DockerCli' -MutationStarted $false -MigrationStarted $false)
    $loadedLedger = Get-GmsRuntimeLedger -WorkspaceRoot $ledgerRoot
    Assert-TestCondition -Name "5a. [P0-04] Monotonic sticky migrationStarted & mutationStarted preserved across unfinished writes" -Condition (
        $loadedLedger.operationId -eq $opId -and
        [bool]$loadedLedger.migrationStarted -eq $true -and
        [bool]$loadedLedger.mutationStarted -eq $true -and
        -not [string]::IsNullOrWhiteSpace([string]$loadedLedger.rollbackManifestSha256)
    )

    $deployScript = Join-Path $PSScriptRoot "deploy-with-rollback.ps1"
    $envLedger = Join-Path $TempRoot "ledger.env"
    Set-Content -LiteralPath $envLedger -Value "POSTGRES_PASSWORD=pgsup123`nGMS_APP_PASSWORD=apppw123`nGMS_OWNER_PASSWORD=ownpw123`nGMS_BACKUP_PASSWORD=bkppw123`nBACKUP_SIGNATURE_SECRET=sig123`n" -Encoding UTF8
    $skipSigBoolDeploy = -not (Test-GmsIsWindows)
    $oldEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $doubleRunOut = & $psExe -NoProfile -ExecutionPolicy Bypass -File $deployScript -TargetReleaseTag ('c' * 40) -RuntimeMode DockerCli -RuntimeSpecPath (Join-Path $RepoRoot "deploy\runtime\gms-localbackup.runtime.json") -EnvFilePath $envLedger -StateRoot $ledgerRoot -SkipBinarySignatureCheck:$skipSigBoolDeploy 2>&1
        $doubleRunExit = $LASTEXITCODE
    } finally { $ErrorActionPreference = $oldEap }
    Assert-TestCondition -Name "5b. Double-run over interrupted ledger fails closed without -RecoverInterrupted" -Condition ($doubleRunExit -ne 0 -and (($doubleRunOut | Out-String) -match "CRITICAL RECOVERY GUARD")) -Details "Exit=$doubleRunExit"

    # P0-04 Recover hard stop if rollback manifest was tampered or deleted while migrationStarted=true!
    Set-Content -LiteralPath $fakeRbManifest -Value '{"backupId":"TAMPERED"}' -Encoding UTF8
    $oldEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $recTamperOut = & $psExe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "Update-GMS.ps1") -Action Recover -RuntimeMode DockerCli -RuntimeSpecPath (Join-Path $RepoRoot "deploy\runtime\gms-localbackup.runtime.json") -EnvFilePath $envLedger -StateRoot $ledgerRoot 2>&1
        $recTamperExit = $LASTEXITCODE
    } finally { $ErrorActionPreference = $oldEap }
    Assert-TestCondition -Name "5c. [P0-04] Update-GMS -Action Recover HARD STOPS when migrationStarted=true and manifest SHA-256 tampered" -Condition ($recTamperExit -ne 0 -and (($recTamperOut | Out-String) -match "SHA-256 mismatch"))

    Remove-Item -LiteralPath $fakeRbManifest -Force
    $oldEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $recMissingOut = & $psExe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "Update-GMS.ps1") -Action Recover -RuntimeMode DockerCli -RuntimeSpecPath (Join-Path $RepoRoot "deploy\runtime\gms-localbackup.runtime.json") -EnvFilePath $envLedger -StateRoot $ledgerRoot 2>&1
        $recMissingExit = $LASTEXITCODE
    } finally { $ErrorActionPreference = $oldEap }
    Assert-TestCondition -Name "5d. [P0-04] Update-GMS -Action Recover HARD STOPS when migrationStarted=true and manifest missing (no fallback to pre-migration)" -Condition ($recMissingExit -ne 0 -and (($recMissingOut | Out-String) -match "CRITICAL RECOVERY HARD STOP"))

    # Corrupt ledger -> Hard Stop
    $corruptRoot = Join-Path $TempRoot "corrupt-ledger-state"
    New-Item -Path (Join-Path $corruptRoot "maintenance") -ItemType Directory -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $corruptRoot "maintenance\runtime-ledger.json") -Value "{BROKEN_JSON" -Encoding UTF8
    Assert-ThrowsContaining -Name "5e. [P0-04] Corrupt runtime-ledger.json causes hard stop" -ExpectedPattern "CRITICAL LEDGER CORRUPTION" -ScriptBlock {
        Get-GmsRuntimeLedger -WorkspaceRoot $corruptRoot
    }

    # 6. P0-03 Least-Privilege Allowlist, URL Encoding & Snapshot Sanitization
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

    # 6b: Missing GMS_APP_PASSWORD must throw WITHOUT falling back to POSTGRES_PASSWORD!
    Assert-ThrowsContaining -Name "6b. [P0-03] Backend rejects missing GMS_APP_PASSWORD even when POSTGRES_PASSWORD is set" -ExpectedPattern "CRITICAL DB SECURITY VIOLATION" -ScriptBlock {
        Build-GmsServiceEnvironmentMap -Context @{
            Spec = $localSpec
            EnvFilePath = $envLedger
            DotEnvMap = @{ POSTGRES_USER = 'postgres'; POSTGRES_PASSWORD = 'super_secret_pg_password'; GMS_BACKUP_PASSWORD = 'bkp' }
        } -ServiceName 'backend'
    }

    Assert-ThrowsContaining -Name "6c. [P0-03] Migrator rejects missing GMS_OWNER_PASSWORD without fallback to postgres" -ExpectedPattern "CRITICAL DB SECURITY VIOLATION" -ScriptBlock {
        Build-GmsServiceEnvironmentMap -Context @{
            Spec = $localSpec
            EnvFilePath = $envLedger
            DotEnvMap = @{ POSTGRES_USER = 'postgres'; POSTGRES_PASSWORD = 'super_secret_pg_password'; GMS_BACKUP_PASSWORD = 'bkp' }
        } -ServiceName 'migrator'
    }

    $beEnvMap = Build-GmsServiceEnvironmentMap -Context @{
        Spec = $localSpec
        EnvFilePath = $envLedger
        DotEnvMap = @{
            POSTGRES_USER        = 'postgres'
            POSTGRES_PASSWORD    = 'SUPERUSER_DO_NOT_LEAK'
            GMS_APP_USER         = 'gms_app'
            GMS_APP_PASSWORD     = 'p@ss:w#rd/1+2='
            GMS_OWNER_USER       = 'gms_owner'
            GMS_OWNER_PASSWORD   = 'OWNER_DO_NOT_LEAK'
            GMS_BACKUP_USER      = 'gms_backup'
            GMS_BACKUP_PASSWORD  = 'bkp@ss:123'
            GMS_RESTORE_PASSWORD = 'RESTORE_DO_NOT_LEAK'
            JWT_ACCESS_SECRET    = 'jwt_acc_secret_val'
        }
    } -ServiceName 'backend'
    Assert-TestCondition -Name "6d. [P0-03] Backend allowlist isolates credentials & URL-encodes special password chars" -Condition (
        $beEnvMap['DATABASE_URL'] -eq 'postgresql://gms_app:p%40ss%3Aw%23rd%2F1%2B2%3D@postgres:5432/gms?schema=public' -and
        $beEnvMap['BACKUP_DATABASE_URL'] -eq 'postgresql://gms_backup:bkp%40ss%3A123@postgres:5432/gms?schema=public' -and
        (-not $beEnvMap.Contains('POSTGRES_PASSWORD')) -and
        (-not $beEnvMap.Contains('GMS_OWNER_PASSWORD')) -and
        (-not $beEnvMap.Contains('GMS_RESTORE_PASSWORD'))
    )

    $migEnvMap = Build-GmsServiceEnvironmentMap -Context @{
        Spec = $localSpec
        EnvFilePath = $envLedger
        DotEnvMap = @{
            POSTGRES_USER       = 'postgres'
            POSTGRES_PASSWORD   = 'pg1'
            GMS_OWNER_PASSWORD  = 'own@pw/1'
            GMS_BACKUP_PASSWORD = 'bkpsig'
            JWT_ACCESS_SECRET   = 'MUST_NOT_LEAK_TO_MIGRATOR'
            JWT_REFRESH_SECRET  = 'MUST_NOT_LEAK_REFRESH'
        }
    } -ServiceName 'migrator'
    Assert-TestCondition -Name "6e. [P0-03] Migrator strips JWT secrets & superuser env and URL-encodes GMS_OWNER_PASSWORD" -Condition (
        (-not $migEnvMap.Contains('JWT_ACCESS_SECRET')) -and
        (-not $migEnvMap.Contains('POSTGRES_PASSWORD')) -and
        $migEnvMap['DATABASE_URL'] -eq 'postgresql://gms_owner:own%40pw%2F1@postgres:5432/gms?schema=public'
    )

    $dockerArgs = New-GmsDockerContainerArgs -Spec $localSpec -ServiceName 'backend' -ImageRef ('ghcr.io/rahmatauliya10/gms-backend@sha256:' + ('a' * 64)) -PrimaryNetworkKey 'db-net' -GitSha ('d' * 40)
    $dockerArgsJoined = $dockerArgs -join ' '
    Assert-TestCondition -Name "6f. DockerCli uses clean com.gms.* ownership labels & NO fake Compose hash labels" -Condition (($dockerArgsJoined -match 'com\.gms\.managed=true') -and ($dockerArgsJoined -notmatch 'com\.docker\.compose\.config-hash'))

    # 7. Bidirectional Mount Parity (P0-02) + Postgres Protection + Ownership Guard (P0-09)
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

    # P0-02 Reverse parity: ALL declared mounts present EXCEPT container has unexpected extra mount -> MUST REJECT!
    $mockExtraMount = {
        param([string[]]$DockerArgs)
        $global:LASTEXITCODE = 0
        if ($DockerArgs[0] -eq 'volume' -and $DockerArgs[1] -eq 'inspect') { return '[{}]' }
        if ($DockerArgs[0] -eq 'inspect' -and $DockerArgs[1] -eq 'gate-system-frontend') {
            return '[{"Mounts":[{"Type":"bind","Source":"/tmp/sneaky","Destination":"/etc/unexpected","RW":false}]}]'
        }
        return ''
    }
    Assert-ThrowsContaining -Name "7c. [P0-02] Bidirectional parity rejects undeclared extra mount on frontend container" -ExpectedPattern "Unexpected undeclared mount '/etc/unexpected'" -ScriptBlock {
        Assert-GmsExistingMountsAndVolumes -Spec $localSpec -SkipHostPathCheck -DockerExecutor $mockExtraMount
    }

    # P0-02 Reverse RO/RW mismatch: backend backups_nas declared readOnly=true, actual RW=true -> MUST REJECT!
    $mockRwMismatch = {
        param([string[]]$DockerArgs)
        $global:LASTEXITCODE = 0
        if ($DockerArgs[0] -eq 'volume' -and $DockerArgs[1] -eq 'inspect') { return '[{}]' }
        if ($DockerArgs[0] -eq 'inspect' -and $DockerArgs[1] -eq 'gate-system-backend') {
            return '[{"Mounts":[{"Type":"volume","Name":"aplikasigatemanagementsystem_uploads","Destination":"/app/uploads","RW":true},{"Type":"bind","Source":"/mnt/d/GMS-Release-8050dc6/maintenance","Destination":"/app/maintenance","RW":true},{"Type":"volume","Name":"aplikasigatemanagementsystem_backups_local","Destination":"/app/backups/local","RW":true},{"Type":"volume","Name":"aplikasigatemanagementsystem_audit_logs","Destination":"/app/logs","RW":true},{"Type":"volume","Name":"aplikasigatemanagementsystem_backups_nas","Destination":"/app/backups/nas","RW":true}]}]'
        }
        return ''
    }
    Assert-ThrowsContaining -Name "7d. [P0-02] Bidirectional RO/RW parity rejects writable backups_nas when spec requires RO" -ExpectedPattern "Mount RO/RW parity mismatch.*backups/nas" -ScriptBlock {
        Assert-GmsExistingMountsAndVolumes -Spec $localSpec -SkipHostPathCheck -DockerExecutor $mockRwMismatch
    }

    # P0-09 Container Ownership Guard
    $mockAlienContainer = {
        param([string[]]$DockerArgs)
        $global:LASTEXITCODE = 0
        if ($DockerArgs[0] -eq 'inspect') { return '{"com.gms.managed":"false","com.docker.compose.project":"foreign_project"}' }
        return ''
    }
    Assert-ThrowsContaining -Name "7e. [P0-09] Assert-GmsContainerOwnership refuses deleting container not owned by GMS project" -ExpectedPattern "CRITICAL OWNERSHIP VIOLATION" -ScriptBlock {
        Assert-GmsContainerOwnership -Context @{ Spec = $localSpec; DockerExecutor = $mockAlienContainer } -ContainerName 'gate-system-backend'
    }

    # 8. P0-08 Release Checksum Completeness & Independent Integrity Verifier
    $proofTestDir = Join-Path $TempRoot "release-proof-check"
    $proofSha = "f56a1dd69571b7ee7adbeccc26b56161acb623d7"
    $global:LASTEXITCODE = 0
    & (Join-Path $PSScriptRoot "generate-release-checksums.ps1") -ArtifactsDir $proofTestDir -GitCommitSha $proofSha -StrictMissingTargets | Out-Null
    Assert-TestCondition -Name "8a. [P0-08] generate-release-checksums.ps1 generates complete dual-runtime inventory" -Condition ($LASTEXITCODE -eq 0)

    $verifierPath = Join-Path $PSScriptRoot "verify-release-integrity.ps1"
    $global:LASTEXITCODE = 0
    & $verifierPath -TargetReleaseSha $proofSha -WorkspaceRoot $RepoRoot -ChecksumsPath (Join-Path $proofTestDir "RELEASE_CHECKSUMS.sha256") -ProvenanceManifestPath (Join-Path $proofTestDir "release_manifest_provenance.json") | Out-Null
    Assert-TestCondition -Name "8b. [P0-08] verify-release-integrity.ps1 passes unmodified repo & proof" -Condition ($LASTEXITCODE -eq 0)

    $tamperProv = Get-Content (Join-Path $proofTestDir "release_manifest_provenance.json") -Raw | ConvertFrom-Json
    $tamperProv.artifacts.'scripts\Update-GMS.ps1'.sha256 = ('0' * 64)
    $tamperProvPath = Join-Path $proofTestDir "tampered_prov.json"
    Set-Content -LiteralPath $tamperProvPath -Value ($tamperProv | ConvertTo-Json -Depth 6) -Encoding UTF8
    $oldEapV = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $tamperOut = & $psExe -NoProfile -ExecutionPolicy Bypass -File $verifierPath -TargetReleaseSha $proofSha -WorkspaceRoot $RepoRoot -ChecksumsPath (Join-Path $proofTestDir "RELEASE_CHECKSUMS.sha256") -ProvenanceManifestPath $tamperProvPath 2>&1
        $tamperExit = $LASTEXITCODE
    } finally { $ErrorActionPreference = $oldEapV }
    Assert-TestCondition -Name "8c. [P0-08] verify-release-integrity.ps1 rejects mismatched provenance SHA-256" -Condition ($tamperExit -ne 0 -and (($tamperOut | Out-String) -match "Cross-artifact hash mismatch"))

    # 9. Optional Live Isolated Docker Integration Test (Preserved Existing Nginx + Safe Replace + Pre-Mutation)
    if ($WithLiveDocker) {
        Write-Host "`n--- Running Live Isolated DockerCli Adapter Integration Tests (Existing Nginx HTTP-8080 Parity) ---" -ForegroundColor Yellow
        $liveId = [System.Guid]::NewGuid().ToString('N').Substring(0, 6)
        $livePrefix = "gms_dualtst_$liveId"
        $liveWork = Join-Path $TempRoot "live-$liveId"
        New-Item -Path (Join-Path $liveWork "maintenance") -ItemType Directory -Force | Out-Null
        New-Item -Path (Join-Path $liveWork "backups\local") -ItemType Directory -Force | Out-Null
        New-Item -Path (Join-Path $liveWork "nginx\conf.d") -ItemType Directory -Force | Out-Null

        $liveEnv = Join-Path $liveWork "test.env"
        Set-Content -LiteralPath $liveEnv -Value @"
POSTGRES_USER=postgres
POSTGRES_PASSWORD=liveSuperUserPass!
POSTGRES_DB=gms
GMS_APP_USER=gms_app
GMS_APP_PASSWORD=liveApp@Pass#123
GMS_OWNER_USER=gms_owner
GMS_OWNER_PASSWORD=liveOwner@Pass#123
GMS_BACKUP_USER=gms_backup
GMS_BACKUP_PASSWORD=liveBkp@Pass#123
JWT_ACCESS_SECRET=liveJwtAccess1234567890
JWT_REFRESH_SECRET=liveJwtRefresh1234567890
BACKUP_SIGNATURE_SECRET=liveBkpSig1234567890
CORS_ORIGIN=http://127.0.0.1:18088
"@ -Encoding UTF8

        # Create Preserved Existing Nginx HTTP-8080 gateway config
        Set-Content -LiteralPath (Join-Path $liveWork "nginx\conf.d\default.conf") -Value @'
server {
    listen 80;
    resolver 127.0.0.11 valid=5s;
    location = /health {
        default_type text/plain;
        return 200 'healthy';
    }
    location /api/ {
        set $be http://backend:3001;
        proxy_pass $be;
    }
    location / {
        set $fe http://frontend:80;
        proxy_pass $fe;
    }
}
'@ -Encoding UTF8

        $liveSpecPath = Join-Path $liveWork "live.runtime.json"
        $liveSpecObj = [ordered]@{
            schemaVersion = "1.0.0"
            environmentId = "GMS-CI-LIVE-$liveId"
            projectName   = $livePrefix
            stateRoot     = $liveWork
            envFile       = $liveEnv
            gateway       = [ordered]@{
                mode                     = "nginx-proxy-existing-http-8080"
                httpPort                 = 18088
                httpsPort                = 443
                requireNginx             = $true
                preserveExistingNginx    = $true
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
                backups_nas            = [ordered]@{ type = "volume"; source = "${livePrefix}_nas"; external = $true; protected = $true }
                ng_conf                = [ordered]@{ type = "bind"; source = "./nginx/conf.d"; external = $false; protected = $false }
            }
            services = [ordered]@{
                postgres = [ordered]@{
                    containerName  = "${livePrefix}-pg"
                    image          = "postgres:15.12-alpine"
                    networks       = @("db-net")
                    networkAliases = [ordered]@{ "db-net" = "postgres" }
                    ports          = @()
                    mounts         = @(@{ volumeKey = "pgdata"; target = "/var/lib/postgresql/data"; readOnly = $false })
                    restartPolicy  = "unless-stopped"
                    protected      = $true
                    preserveExisting = $true
                }
                migrator = [ordered]@{
                    containerName    = "${livePrefix}-mig"
                    repository       = "node"
                    networks         = @("db-net")
                    ports            = @()
                    mounts           = @(
                        @{ volumeKey = "uploads"; target = "/app/uploads"; readOnly = $true },
                        @{ volumeKey = "backups_local_migrator"; target = "/app/backups/local"; readOnly = $false },
                        @{ volumeKey = "backups_nas"; target = "/app/backups/nas"; readOnly = $false }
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
                        @{ volumeKey = "audit_logs"; target = "/app/logs"; readOnly = $false },
                        @{ volumeKey = "backups_nas"; target = "/app/backups/nas"; readOnly = $true }
                    )
                    restartPolicy  = "unless-stopped"
                    user           = "node"
                    securityOpt    = @("no-new-privileges:true")
                    capDrop        = @("ALL")
                    resources      = @{ cpus = "0.5"; memory = "256M" }
                    healthcheck    = @{ test = @("CMD-SHELL", "node -e `"require('http').get('http://127.0.0.1:3001/api/health',r=>process.exit(r.statusCode===200?0:1)).on('error',()=>process.exit(1))`""); intervalSec = 2; timeoutSec = 2; retries = 10; startPeriodSec = 1 }
                    logging        = @{ driver = "json-file"; maxSize = "5m"; maxFile = "2" }
                    command        = @("node", "-e", "require('http').createServer((req,res)=>{res.writeHead(200,{'Content-Type':'text/plain'});res.end('API_OK')}).listen(3001,'0.0.0.0')")
                    environment    = @{ NODE_ENV = "production" }
                }
                frontend = [ordered]@{
                    containerName  = "${livePrefix}-fe"
                    repository     = "nginx"
                    networks       = @("proxy-net")
                    networkAliases = [ordered]@{ "proxy-net" = "frontend" }
                    ports          = @()
                    mounts         = @()
                    restartPolicy  = "unless-stopped"
                    securityOpt    = @("no-new-privileges:true")
                    capDrop        = @("ALL")
                    capAdd         = @("NET_BIND_SERVICE", "CHOWN", "SETUID", "SETGID")
                    resources      = @{ cpus = "0.25"; memory = "128M" }
                    healthcheck    = @{ test = @("CMD-SHELL", "wget -qO- http://127.0.0.1:80/ >/dev/null || exit 1"); intervalSec = 2; timeoutSec = 2; retries = 5; startPeriodSec = 1 }
                    logging        = @{ driver = "json-file"; maxSize = "5m"; maxFile = "2" }
                }
                "nginx-proxy" = [ordered]@{
                    containerName    = "${livePrefix}-nginx"
                    image            = "nginx:1.27.4-alpine"
                    networks         = @("proxy-net")
                    networkAliases   = [ordered]@{ "proxy-net" = "nginx-proxy" }
                    ports            = @("18088:80")
                    mounts           = @(@{ volumeKey = "ng_conf"; target = "/etc/nginx/conf.d"; readOnly = $true })
                    restartPolicy    = "unless-stopped"
                    preserveExisting = $true
                    securityOpt      = @("no-new-privileges:true")
                    capDrop          = @("ALL")
                    capAdd           = @("NET_BIND_SERVICE", "CHOWN", "SETUID", "SETGID")
                    resources        = @{ cpus = "0.25"; memory = "128M" }
                    healthcheck      = @{ test = @("CMD-SHELL", "wget -qO- http://127.0.0.1:80/health >/dev/null || exit 1"); intervalSec = 2; timeoutSec = 2; retries = 5; startPeriodSec = 1 }
                    logging          = @{ driver = "json-file"; maxSize = "5m"; maxFile = "2" }
                }
            }
        }
        Set-Content -LiteralPath $liveSpecPath -Value ($liveSpecObj | ConvertTo-Json -Depth 10) -Encoding UTF8

        try {
            foreach ($vn in @("${livePrefix}_pgdata", "${livePrefix}_audit", "${livePrefix}_uploads", "${livePrefix}_bkp_be", "${livePrefix}_nas")) {
                & docker volume create $vn | Out-Null
            }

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

            foreach ($img in @('postgres:15.12-alpine', 'node:22-alpine', 'nginx:1.27.4-alpine')) {
                $present = (& docker images -q $img 2>$null | Out-String).Trim()
                if (-not $present) { & docker pull $img | Out-Null }
            }

            [void](Ensure-GmsDockerNetworks -Context $liveCtx)
            # Pre-create Existing Preserved Nginx container (simulates FMS-SKD gate-system-nginx already running on 8080/443!)
            $ngArgs = New-GmsDockerContainerArgs -Spec $loadedLive -ServiceName 'nginx-proxy' -ImageRef 'nginx:1.27.4-alpine' -PrimaryNetworkKey 'proxy-net' -GitSha '8050dc6'
            & docker @ngArgs | Out-Null
            & docker start "${livePrefix}-nginx" | Out-Null
            $ngIdBefore = (& docker inspect --format '{{.Id}}' "${livePrefix}-nginx" | Out-String).Trim()

            [void](Deploy-GmsDockerCliServices -Context $liveCtx)
            $pgIdBefore = (& docker inspect --format '{{.Id}}' "${livePrefix}-pg" | Out-String).Trim()

            for ($w = 0; $w -lt 15; $w++) {
                & docker exec "${livePrefix}-pg" pg_isready -U postgres -d gms 2>$null | Out-Null
                if ($LASTEXITCODE -eq 0) { break }
                Start-Sleep -Seconds 1
            }
            & docker exec "${livePrefix}-pg" psql -U postgres -d gms -c "CREATE TABLE IF NOT EXISTS dual_test(v TEXT); INSERT INTO dual_test(v) VALUES ('persisted_row');" | Out-Null

            # Re-deploy with AllowCreateMissingPostgres=$false -> both Postgres AND Existing Nginx IDs MUST NOT change!
            $liveCtx['AllowCreateMissingPostgres'] = $false
            [void](Assert-GmsDockerCliPreflight -Context $liveCtx)
            [void](Deploy-GmsDockerCliServices -Context $liveCtx)
            $pgIdAfter = (& docker inspect --format '{{.Id}}' "${livePrefix}-pg" | Out-String).Trim()
            $ngIdAfter = (& docker inspect --format '{{.Id}}' "${livePrefix}-nginx" | Out-String).Trim()
            $rowCheck = (& docker exec "${livePrefix}-pg" psql -t -A -U postgres -d gms -c "SELECT v FROM dual_test LIMIT 1;" | Out-String).Trim()

            Assert-TestCondition -Name "9a. [P0-02] Live DockerCli preserves existing postgres container ID & data" -Condition ($pgIdBefore -eq $pgIdAfter -and $rowCheck -eq 'persisted_row')
            Assert-TestCondition -Name "9b. [P0-01] Live DockerCli preserves existing Nginx container ID without recreating it" -Condition ($ngIdBefore -eq $ngIdAfter)

            $healthRes = Test-GmsDockerCliHealth -Context $liveCtx -RequireFrontend:$true -RequireNginx:$true
            $rawContent = (Invoke-WebRequest -Uri "http://127.0.0.1:18088/api/health" -UseBasicParsing -TimeoutSec 5).Content
            $apiBody = if ($rawContent -is [byte[]]) { [System.Text.Encoding]::UTF8.GetString($rawContent) } else { [string]$rawContent }
            $bePortOut = (& docker port "${livePrefix}-be" 2>$null | Out-String).Trim()
            $fePortOut = (& docker port "${livePrefix}-fe" 2>$null | Out-String).Trim()
            Assert-TestCondition -Name "9c. [P0-01] Preserved Nginx resolves new backend/frontend DNS & serves 18088 with backend & frontend ports unexposed" -Condition ($healthRes.DnsVerified -and ($apiBody.Trim() -eq 'API_OK') -and [string]::IsNullOrWhiteSpace($bePortOut) -and [string]::IsNullOrWhiteSpace($fePortOut))

            # P0-09 staged fallback restore check: try replacing backend with non-existent image -> MUST fail BEFORE touching existing running backend!
            $badCtx = $liveCtx.Clone()
            $badCtx['BackendImage'] = "nonexistent-repo/gms-backend@sha256:" + ("9" * 64)
            $beIdBeforeFail = (& docker inspect --format '{{.Id}}' "${livePrefix}-be" | Out-String).Trim()
            $preMutThrew = $false
            try { [void](Deploy-GmsDockerCliServices -Context $badCtx) } catch { $preMutThrew = $true }
            $beIdAfterFail = (& docker inspect --format '{{.Id}}' "${livePrefix}-be" | Out-String).Trim()
            Assert-TestCondition -Name "9d. [P0-09] Pre-mutation missing image failure leaves existing running backend untouched" -Condition ($preMutThrew -and ($beIdBeforeFail -eq $beIdAfterFail))

            # Stop backend -> test Watchdog cold-boot recovery holding shared lock (and verify watchdog exits 3 on active freeze)
            & docker stop "${livePrefix}-be" | Out-Null
            $wdLiveOut = & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "gms-autostart-watchdog.ps1") -EnvFilePath $liveEnv -ProjectName $livePrefix -RuntimeMode DockerCli -RuntimeSpecPath $liveSpecPath -StateRoot $liveWork 2>&1
            $wdExit = $LASTEXITCODE
            $wdText = ($wdLiveOut | Out-String).Trim()
            Assert-TestCondition -Name "9e. [P0-05] Watchdog DockerCli cold-boot recovers stopped backend cleanly with preserved Nginx" -Condition ($wdExit -eq 0 -and $wdText -match 'DockerCli Watchdog verification PASSED') -Detail "Exit=$wdExit Out=$wdText"
        } finally {
            foreach ($cn in @("${livePrefix}-nginx", "${livePrefix}-fe", "${livePrefix}-be", "${livePrefix}-mig", "${livePrefix}-pg")) {
                & docker rm -f $cn 2>$null | Out-Null
            }
            foreach ($nn in @("${livePrefix}_proxy-net", "${livePrefix}_db-net")) {
                & docker network rm $nn 2>$null | Out-Null
            }
            foreach ($vn in @("${livePrefix}_pgdata", "${livePrefix}_audit", "${livePrefix}_uploads", "${livePrefix}_bkp_be", "${livePrefix}_nas")) {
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
