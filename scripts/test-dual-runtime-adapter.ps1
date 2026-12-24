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

    # Provide a non-mutating POSIX docker CLI shim ONLY when running unit checks inside a bare Dockerless Linux container
    $oldTestPath = $env:PATH
    if ((-not (Test-GmsIsWindows)) -and (-not (Get-Command docker -ErrorAction SilentlyContinue))) {
        $shimDir = Join-Path $TempRoot "linux-docker-shim"
        New-Item -ItemType Directory -Path $shimDir -Force | Out-Null
        $shimFile = Join-Path $shimDir "docker"
        Set-Content -LiteralPath $shimFile -Value "#!/bin/sh`necho 'Docker version 29.0.0-test-shim'`nexit 0" -Encoding ASCII
        & chmod +x $shimFile
        $env:PATH = "${shimDir}:$($env:PATH)"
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
            $wdVerifyFailOut = & $psExe -NoProfile -File $wdScript -EnvFilePath $envDummy -RuntimeMode DockerCli -RuntimeSpecPath (Join-Path $RepoRoot "deploy\runtime\gms-localbackup.runtime.json") -StateRoot $lockRoot -VerifyOnlyFromOrchestrator -OrchestratorOperationId "wrong-id" 2>&1
            $wdVerifyFailExit = $LASTEXITCODE
        } finally { $ErrorActionPreference = $oldEapWd }
        Assert-TestCondition -Name "4d. [P0-05] Watchdog -VerifyOnlyFromOrchestrator rejects mismatched OperationId" -Condition ($wdVerifyFailExit -ne 0 -and (($wdVerifyFailOut | Out-String) -match "CRITICAL WATCHDOG GOVERNANCE VIOLATION"))

        # Autonomous Watchdog while deployment.lock held -> exits 3
        $skipSigBool = -not (Test-GmsIsWindows)
        $oldEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try {
            $wdOut = & $psExe -NoProfile -File $wdScript -EnvFilePath $envDummy -RuntimeMode DockerCli -RuntimeSpecPath (Join-Path $RepoRoot "deploy\runtime\gms-localbackup.runtime.json") -StateRoot $lockRoot -SkipBinarySignatureCheck:$skipSigBool 2>&1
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

    # 5. Monotonic Durable Ledger & P0-04 / FIX G Recover Hard Stops
    $ledgerRoot = Join-Path $TempRoot "ledger-state"
    $opId = "op-monotonic-test"
    $fakeRbManifest = Join-Path $TempRoot "fake-bkp-manifest.json"
    Set-Content -LiteralPath $fakeRbManifest -Value '{"backupId":"BKP-TEST-1"}' -Encoding UTF8
    $fakeSnap = Join-Path $TempRoot "fake-snapshot.json"
    Set-Content -LiteralPath $fakeSnap -Value '{"services":{}}' -Encoding UTF8
    $prodSpec = Join-Path $RepoRoot "deploy\runtime\gms-localbackup.runtime.json"
    $prevDigests5 = @{
        backend  = ('sha256:' + ('1' * 64))
        frontend = ('sha256:' + ('2' * 64))
        migrator = ('sha256:' + ('3' * 64))
    }

    [void](Write-GmsRuntimeLedger -WorkspaceRoot $ledgerRoot -Operation 'Deploy' -Phase 'MIGRATION_STARTED' -OperationId $opId -PreviousReleaseSha '8050dc63c1ac0396f872a5ed9632d64198ecb0cc' -TargetReleaseTag ('b' * 40) -RuntimeMode 'DockerCli' -RuntimeSpecPath $prodSpec -PreviousDigests $prevDigests5 -SnapshotPath $fakeSnap -RollbackManifestPath $fakeRbManifest -MutationStarted $true -MigrationStarted $true)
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
        $doubleRunOut = & $psExe -NoProfile -File $deployScript -TargetReleaseTag ('c' * 40) -RuntimeMode DockerCli -RuntimeSpecPath (Join-Path $RepoRoot "deploy\runtime\gms-localbackup.runtime.json") -EnvFilePath $envLedger -StateRoot $ledgerRoot -SkipBinarySignatureCheck:$skipSigBoolDeploy 2>&1
        $doubleRunExit = $LASTEXITCODE
    } finally { $ErrorActionPreference = $oldEap }
    Assert-TestCondition -Name "5b. Double-run over interrupted ledger fails closed without -RecoverInterrupted" -Condition ($doubleRunExit -ne 0 -and (($doubleRunOut | Out-String) -match "CRITICAL RECOVERY GUARD")) -Details "Exit=$doubleRunExit"

    # P0-04 Recover hard stop if rollback manifest was tampered or deleted while migrationStarted=true!
    Set-Content -LiteralPath $fakeRbManifest -Value '{"backupId":"TAMPERED"}' -Encoding UTF8
    $oldEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $recTamperOut = & $psExe -NoProfile -File (Join-Path $PSScriptRoot "Update-GMS.ps1") -Action Recover -RuntimeMode DockerCli -RuntimeSpecPath (Join-Path $RepoRoot "deploy\runtime\gms-localbackup.runtime.json") -EnvFilePath $envLedger -StateRoot $ledgerRoot 2>&1
        $recTamperExit = $LASTEXITCODE
    } finally { $ErrorActionPreference = $oldEap }
    Assert-TestCondition -Name "5c. [P0-04] Update-GMS -Action Recover HARD STOPS when migrationStarted=true and manifest SHA-256 tampered" -Condition ($recTamperExit -ne 0 -and (($recTamperOut | Out-String) -match "SHA-256 mismatch"))

    Remove-Item -LiteralPath $fakeRbManifest -Force
    $oldEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $recMissingOut = & $psExe -NoProfile -File (Join-Path $PSScriptRoot "Update-GMS.ps1") -Action Recover -RuntimeMode DockerCli -RuntimeSpecPath (Join-Path $RepoRoot "deploy\runtime\gms-localbackup.runtime.json") -EnvFilePath $envLedger -StateRoot $ledgerRoot 2>&1
        $recMissingExit = $LASTEXITCODE
    } finally { $ErrorActionPreference = $oldEap }
    Assert-TestCondition -Name "5d. [P0-04] Update-GMS -Action Recover HARD STOPS when migrationStarted=true and manifest missing (no fallback to pre-migration)" -Condition ($recMissingExit -ne 0 -and (($recMissingOut | Out-String) -match "CRITICAL RECOVERY HARD STOP"))

    # FIX G: Strict recovery ledger binding rejections
    $gRoot = Join-Path $TempRoot "fixg-ledger-state"
    New-Item -ItemType Directory -Path (Join-Path $gRoot "maintenance") -Force | Out-Null
    $gRbManifest = Join-Path $TempRoot "fixg-bkp-manifest.json"
    Set-Content -LiteralPath $gRbManifest -Value '{"backupId":"BKP-FIXG-1"}' -Encoding UTF8
    $gRbManifestSha = (Get-FileHash -LiteralPath $gRbManifest -Algorithm SHA256).Hash.ToLowerInvariant()
    $gSnap = Join-Path $TempRoot "fixg-snap.json"
    Set-Content -LiteralPath $gSnap -Value '{"services":{}}' -Encoding UTF8
    $gSpecSha = (Get-FileHash -LiteralPath $prodSpec -Algorithm SHA256).Hash.ToLowerInvariant()
    $gValidLedgerJson = ([ordered]@{
        operationId            = "op-fixg-test"
        operation              = "Deploy"
        phase                  = "MIGRATION_STARTED"
        runtimeMode            = "DockerCli"
        previousReleaseSha     = "8050dc63c1ac0396f872a5ed9632d64198ecb0cc"
        targetReleaseTag       = ("c" * 40)
        runtimeSpecPath        = $prodSpec
        runtimeSpecSha256      = $gSpecSha
        previousDigests        = $prevDigests5
        snapshotPath           = $gSnap
        snapshotSha256         = ((Get-FileHash -LiteralPath $gSnap -Algorithm SHA256).Hash.ToLowerInvariant())
        rollbackManifestPath   = $gRbManifest
        rollbackManifestSha256 = $gRbManifestSha
        dbInstallationUuid     = "11111111-1111-4111-8111-111111111111"
        mutationStarted        = $true
        migrationStarted       = $true
    }) | ConvertTo-Json -Depth 10

    # 5f: Missing runtimeSpecSha256
    $l5f = $gValidLedgerJson | ConvertFrom-Json
    [void]$l5f.PSObject.Properties.Remove('runtimeSpecSha256')
    $threw5f = $false
    try { [void](Assert-GmsRecoveryLedgerBinding -Ledger $l5f -RuntimeSpecPath $prodSpec) } catch { $threw5f = ($_.Exception.Message -match 'runtimeSpecSha256') }
    Assert-TestCondition -Name "5f. [FIX G] Assert-GmsRecoveryLedgerBinding rejects missing runtimeSpecSha256" -Condition $threw5f

    # 5g: RuntimeSpecPath hash mismatch via Update-GMS -Action Recover
    Set-Content -LiteralPath (Join-Path $gRoot "maintenance\runtime-ledger.json") -Value $gValidLedgerJson -Encoding UTF8
    $altSpecPath = Join-Path $TempRoot "alt-spec.runtime.json"
    $altSpecRaw = (Get-Content -LiteralPath $prodSpec -Raw) + "`n"
    Set-Content -LiteralPath $altSpecPath -Value $altSpecRaw -Encoding UTF8
    $oldEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $out5g = & $psExe -NoProfile -File (Join-Path $PSScriptRoot "Update-GMS.ps1") -Action Recover -RuntimeMode DockerCli -RuntimeSpecPath $altSpecPath -EnvFilePath $envLedger -StateRoot $gRoot 2>&1
        $exit5g = $LASTEXITCODE
    } finally { $ErrorActionPreference = $oldEap }
    Assert-TestCondition -Name "5g. [FIX G] Update-GMS -Action Recover rejects mismatched RuntimeSpecPath SHA-256" -Condition ($exit5g -ne 0 -and ((($out5g | Out-String) -replace '\s+', ' ') -match 'Runtime specification SHA-256')) -Detail "Exit=$exit5g Out=$($out5g | Out-String)"

    # 5h: Operator PreviousBackendDigest mismatch
    $l5h = $gValidLedgerJson | ConvertFrom-Json
    $threw5h = $false
    try { [void](Assert-GmsRecoveryLedgerBinding -Ledger $l5h -RuntimeSpecPath $prodSpec -OperatorPreviousBackendDigest ('sha256:' + ('f' * 64))) } catch { $threw5h = ($_.Exception.Message -match 'PreviousBackendDigest.*mismatches ledger') }
    Assert-TestCondition -Name "5h. [FIX G] Assert-GmsRecoveryLedgerBinding rejects mismatched operator PreviousBackendDigest" -Condition $threw5h

    # 5i: Mutable/missing previousReleaseSha ("stable")
    $l5i = $gValidLedgerJson | ConvertFrom-Json
    $l5i.previousReleaseSha = 'stable'
    $threw5i = $false
    try { [void](Assert-GmsRecoveryLedgerBinding -Ledger $l5i -RuntimeSpecPath $prodSpec) } catch { $threw5i = ($_.Exception.Message -match 'previousReleaseSha|mutable') }
    Assert-TestCondition -Name "5i. [FIX G] Assert-GmsRecoveryLedgerBinding rejects mutable previousReleaseSha ('stable')" -Condition $threw5i

    # 5j: Missing rollbackManifestSha256 when migrationStarted=true
    $l5j = $gValidLedgerJson | ConvertFrom-Json
    [void]$l5j.PSObject.Properties.Remove('rollbackManifestSha256')
    $threw5j = $false
    try { [void](Assert-GmsRecoveryLedgerBinding -Ledger $l5j -RuntimeSpecPath $prodSpec) } catch { $threw5j = ($_.Exception.Message -match 'rollbackManifestSha256') }
    Assert-TestCondition -Name "5j. [FIX G] Assert-GmsRecoveryLedgerBinding rejects missing rollbackManifestSha256 when migrationStarted=true" -Condition $threw5j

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
        $tamperOut = & $psExe -NoProfile -File $verifierPath -TargetReleaseSha $proofSha -WorkspaceRoot $RepoRoot -ChecksumsPath (Join-Path $proofTestDir "RELEASE_CHECKSUMS.sha256") -ProvenanceManifestPath $tamperProvPath 2>&1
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

        $liveHttpListener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0); $liveHttpListener.Start(); $liveHttpPort = $liveHttpListener.LocalEndpoint.Port; $liveHttpListener.Stop()
        $uPgListener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0); $uPgListener.Start(); $uPgPort = $uPgListener.LocalEndpoint.Port; $uPgListener.Stop()
        $uStgListener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0); $uStgListener.Start(); $uStagePort = $uStgListener.LocalEndpoint.Port; $uStgListener.Stop()
        $livePgDigest = "postgres@sha256:d8b7ec839863b06e7767043b78fe457abac4a467d515669f33db72fa6a232f0d"
        $liveNodeDigest = "node@sha256:2dcba0c1231f6aeb65339ab6c76a46f4c1e5f697de5a48243abdcbf50edbc498"
        $liveNginxDigest = "nginx@sha256:25a0ee122bb000ec1286aa01f6dd34c8e01fb1a2c730e723398c513093cdc2c8"

        $utf8NoBom5 = New-Object System.Text.UTF8Encoding($false)
        $liveEnv = Join-Path $liveWork "test.env"
        [System.IO.File]::WriteAllText($liveEnv, @"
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
CORS_ORIGIN=http://127.0.0.1:${liveHttpPort}
"@, $utf8NoBom5)

        # Create Preserved Existing Nginx HTTP-8080 gateway config
        [System.IO.File]::WriteAllText((Join-Path $liveWork "nginx\conf.d\default.conf"), @'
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
'@, $utf8NoBom5)

        $liveSpecPath = Join-Path $liveWork "live.runtime.json"
        $liveSpecObj = [ordered]@{
            schemaVersion = "1.0.0"
            environmentId = "GMS-CI-LIVE-$liveId"
            projectName   = $livePrefix
            stateRoot     = $liveWork
            envFile       = $liveEnv
            gateway       = [ordered]@{
                mode                     = "nginx-proxy-existing-http-8080"
                httpPort                 = $liveHttpPort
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
                    image          = $livePgDigest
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
                    image            = $liveNginxDigest
                    networks         = @("proxy-net")
                    networkAliases   = [ordered]@{ "proxy-net" = "nginx-proxy" }
                    ports            = @("127.0.0.1:${liveHttpPort}:80")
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
        [System.IO.File]::WriteAllText($liveSpecPath, ($liveSpecObj | ConvertTo-Json -Depth 10), $utf8NoBom5)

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
                BackendImage               = $liveNodeDigest
                FrontendImage              = $liveNginxDigest
                MigratorImage              = $liveNodeDigest
                GitSha                     = ('e' * 40)
                AllowCreateMissingPostgres = $true
            }

            foreach ($img in @($livePgDigest, $liveNodeDigest, $liveNginxDigest)) {
                $present = (& docker image inspect --format '{{.Id}}' $img 2>$null | Out-String).Trim()
                if ($LASTEXITCODE -ne 0 -or -not $present) { throw "Approved local digest missing: $img (refusing pull)" }
            }

            [void](Ensure-GmsDockerNetworks -Context $liveCtx)
            # Pre-create Existing Preserved Nginx container (simulates FMS-SKD gate-system-nginx already running on 8080/443!)
            $ngArgs = New-GmsDockerContainerArgs -Spec $loadedLive -ServiceName 'nginx-proxy' -ImageRef $liveNginxDigest -PrimaryNetworkKey 'proxy-net' -GitSha '8050dc6'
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
            $rawContent = (Invoke-WebRequest -Uri "http://127.0.0.1:${liveHttpPort}/api/health" -UseBasicParsing -TimeoutSec 5).Content
            $apiBody = if ($rawContent -is [byte[]]) { [System.Text.Encoding]::UTF8.GetString($rawContent) } else { [string]$rawContent }
            $bePortOut = (& docker port "${livePrefix}-be" 2>$null | Out-String).Trim()
            $fePortOut = (& docker port "${livePrefix}-fe" 2>$null | Out-String).Trim()
            Assert-TestCondition -Name "9c. [P0-01] Preserved Nginx resolves new backend/frontend DNS & serves loopback port with backend & frontend ports unexposed" -Condition ($healthRes.DnsVerified -and ($apiBody.Trim() -eq 'API_OK') -and [string]::IsNullOrWhiteSpace($bePortOut) -and [string]::IsNullOrWhiteSpace($fePortOut))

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
            $wdLiveOut = & $psExe -NoProfile -File (Join-Path $PSScriptRoot "gms-autostart-watchdog.ps1") -EnvFilePath $liveEnv -ProjectName $livePrefix -RuntimeMode DockerCli -RuntimeSpecPath $liveSpecPath -StateRoot $liveWork 2>&1
            $wdExit = $LASTEXITCODE
            $wdText = ($wdLiveOut | Out-String).Trim()
            Assert-TestCondition -Name "9e. [P0-05] Watchdog DockerCli cold-boot recovers stopped backend cleanly with preserved Nginx" -Condition ($wdExit -eq 0 -and $wdText -match 'DockerCli Watchdog verification PASSED') -Detail "Exit=$wdExit Out=$wdText"

            # 9f-9m: FIX C Live Named-Volume Uploads Restore & Fault Injection Drill (isolated non-prod container & volume)
            Write-Host "  Running FIX C Named-Volume Uploads Fault Injection Drill..." -ForegroundColor Cyan
            $uPrefix = "gmsuplodrill" + ([guid]::NewGuid().ToString("N").Substring(0, 6))
            $uPg = "${uPrefix}_pg"
            $uNet = "${uPrefix}_net"
            $uVol = "${uPrefix}_uploads"
            $uUuid = [guid]::NewGuid().ToString()
            $uRoot = Join-Path $TempRoot "fixc-uplo-drill"
            $uBkp = Join-Path $uRoot "backups"
            $uMaint = Join-Path $uRoot "maint"
            $uLog = Join-Path $uRoot "logs"
            New-Item -ItemType Directory -Path $uBkp, $uMaint, $uLog -Force | Out-Null
            $uMigImg = "ghcr.io/rahmatauliya10/gms-backend-migrator@sha256:8f94daa9e591edd2a49063320830cc777ca633871a6baf7ea63b63238a1415cb"
            $uMigPresent = (& docker images -q $uMigImg 2>$null | Out-String).Trim()
            if (-not $uMigPresent) {
                Write-Host "  [SKIP] FIX C Live Named-Volume drill skipped (legacy migrator image not cached locally)." -ForegroundColor Yellow
            } else {
                $oldDrillEnv = $env:GMS_ISOLATED_DRILL_ENVIRONMENT
                $env:GMS_ISOLATED_DRILL_ENVIRONMENT = "TRUE"
                try {
                    & docker network create $uNet | Out-Null
                    & docker volume create $uVol | Out-Null
                    & docker run -d --pull=never --restart=no --name $uPg --network $uNet -e POSTGRES_USER=postgres -e POSTGRES_PASSWORD=drillpw -e POSTGRES_DB=gms_uplo_drill -p "127.0.0.1:${uPgPort}:5432" $livePgDigest | Out-Null
                    for ($uw = 0; $uw -lt 20; $uw++) {
                        & docker exec $uPg pg_isready -U postgres -d gms_uplo_drill 2>$null | Out-Null
                        if ($LASTEXITCODE -eq 0) { break }
                        Start-Sleep -Seconds 1
                    }
                    & docker run --rm --pull=never --restart=no --network $uNet -e "DATABASE_URL=postgresql://postgres:drillpw@${uPg}:5432/gms_uplo_drill?schema=public" $uMigImg sh -c "node /app/node_modules/prisma/build/index.js migrate deploy" | Out-Null
                    if ($LASTEXITCODE -ne 0) { throw "FIX C drill failed baseline prisma migrate deploy" }
                    "INSERT INTO `"AppSetting`" (id, key, value, `"updatedAt`") VALUES (gen_random_uuid()::text, 'GMS_ENVIRONMENT_ID', 'GMS-STAGING-UPLOADS-DRILL', NOW()), (gen_random_uuid()::text, 'GMS_INSTALLATION_UUID', '$uUuid', NOW()), (gen_random_uuid()::text, 'GMS_RESTORE_ALLOWED', 'TRUE', NOW()) ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value, `"updatedAt`" = NOW();" | & docker exec -i -e PGPASSWORD=drillpw $uPg psql -U postgres -d gms_uplo_drill -v ON_ERROR_STOP=1 | Out-Null
                    if ($LASTEXITCODE -ne 0) { throw "FIX C drill failed AppSetting insert" }

                    $uDumpName = "drill_backup.dump"
                    $uDumpHost = Join-Path $uBkp $uDumpName
                    & docker exec -e PGPASSWORD=drillpw $uPg pg_dump -Fc -U postgres -d gms_uplo_drill -f /tmp/drill.dump | Out-Null
                    & docker cp "${uPg}:/tmp/drill.dump" $uDumpHost | Out-Null
                    & docker exec $uPg rm -f /tmp/drill.dump | Out-Null
                    $uDumpSha = (Get-FileHash -LiteralPath $uDumpHost -Algorithm SHA256).Hash.ToLowerInvariant()

                    $uRestoredContent = "FIX_C_RESTORED_PROOF_" + $uUuid
                    $uRestoredBytes = [System.Text.Encoding]::UTF8.GetBytes($uRestoredContent)
                    $uShaAlg = [System.Security.Cryptography.SHA256]::Create()
                    $uFileSha = ([System.BitConverter]::ToString($uShaAlg.ComputeHash($uRestoredBytes)) -replace '-', '').ToLowerInvariant()
                    $uShaAlg.Dispose()
                    $uAttName = "drill_attachments.json"
                    $uAttHost = Join-Path $uBkp $uAttName
                    $uAttPayload = [ordered]@{
                        files = @(
                            [ordered]@{
                                relativePath  = "gate/restored-proof.txt"
                                checksum      = $uFileSha
                                base64Content = [Convert]::ToBase64String($uRestoredBytes)
                            }
                        )
                    }
                    Set-Content -LiteralPath $uAttHost -Value ($uAttPayload | ConvertTo-Json -Depth 6) -Encoding UTF8
                    $uAttSha = (Get-FileHash -LiteralPath $uAttHost -Algorithm SHA256).Hash.ToLowerInvariant()

                    $uManHost = Join-Path $uBkp "drill_manifest.json"
                    $uManObj = [ordered]@{
                        backupId     = "BKP-FIXC-DRILL-1"
                        createdAt    = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
                        artifacts    = [ordered]@{
                            dump               = $uDumpName
                            attachmentsArchive = $uAttName
                        }
                        checksums    = [ordered]@{
                            dump               = $uDumpSha
                            attachmentsArchive = $uAttSha
                        }
                        recordCounts = [ordered]@{
                            users                      = 0
                            userWarehouseAccess        = 0
                            transactions               = 0
                            transactionStatusHistory   = 0
                            weighbridgeRecords         = 0
                            warehouseProcesses         = 0
                            qcVehicleChecks            = 0
                            incomingMaterialChecks     = 0
                            attachments                = 0
                            fraudChecks                = 0
                            activityLogs               = 0
                            appSettings                = 3
                            announcements              = 0
                            systemIssues               = 0
                            transactionCorrections     = 0
                            transactionCorrectionItems = 0
                        }
                    }
                    Set-Content -LiteralPath $uManHost -Value ($uManObj | ConvertTo-Json -Depth 6) -Encoding UTF8

                    $helperSeedCmd = {
                        param([string]$volName, [string]$markerText)
                        $null = & docker run --rm --pull=never --network none -v "${volName}:/vol" --entrypoint sh $livePgDigest -c "find /vol -mindepth 1 -delete && mkdir -p /vol/orig && printf '%s' '$markerText' > /vol/orig/sentinel.txt && chown -R 1000:1000 /vol" 2>&1
                    }
                    $readVolFileCmd = {
                        param([string]$volName, [string]$relPath)
                        $resRead = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('run', '--rm', '--pull=never', '--network', 'none', '-v', "${volName}:/vol", '--entrypoint', 'cat', $livePgDigest, "/vol/$relPath") -TimeoutMs 15000
                        if ($resRead.ExitCode -ne 0) { return '' }
                        return $resRead.Stdout.Trim()
                    }
                    $runRestoreDrillScenario = {
                        param([string]$phase)
                        Remove-Item -LiteralPath (Join-Path $uMaint "recovery-state.json") -Force -ErrorAction SilentlyContinue
                        Get-ChildItem -LiteralPath $uLog -Filter "restore_evidence*.json" -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
                        "UPDATE `"AppSetting`" SET value = 'TRUE' WHERE key = 'GMS_RESTORE_ALLOWED';" | & docker exec -i -e PGPASSWORD=drillpw $uPg psql -U postgres -d gms_uplo_drill -v ON_ERROR_STOP=1 | Out-Null
                        Start-Sleep -Seconds 2
                        $rArgs = @(
                            "-NoProfile", "-File", (Join-Path $PSScriptRoot "gms-production-restore.ps1"),
                            "-ManifestPath", $uManHost,
                            "-StagingPort", $uStagePort.ToString(),
                            "-LiveDbName", "gms_uplo_drill",
                            "-StagingDbName", "gms_uplo_stg",
                            "-PgUser", "postgres",
                            "-PgPass", "drillpw",
                            "-PgHost", "127.0.0.1",
                            "-LiveContainer", $uPg,
                            "-ExpectedEnvironmentId", "GMS-STAGING-UPLOADS-DRILL",
                            "-ExpectedInstallationUuid", $uUuid,
                            "-MaintenanceDir", $uMaint,
                            "-UploadsVolumeName", $uVol,
                            "-LogDirectory", $uLog,
                            "-Force"
                        )
                        if ($phase) { $rArgs += @("-FaultInjectionPhase", $phase) }
                        $oldE = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
                        try {
                            $rOut = & $psExe @rArgs 2>&1
                            $rCode = $LASTEXITCODE
                        } finally { $ErrorActionPreference = $oldE }
                        $evPath = Join-Path $uLog "restore_evidence.json"
                        $evObj = if (Test-Path -LiteralPath $evPath) { Get-Content -LiteralPath $evPath -Raw | ConvertFrom-Json } else { $null }
                        return @{ ExitCode = $rCode; Output = ($rOut | Out-String); Evidence = $evObj }
                    }

                    # Drill scenarios
                    & $helperSeedCmd $uVol "ORIGINAL_SENTINEL_V1"
                    $r9f1 = & $runRestoreDrillScenario "UPLOADS_BACKUP_FAILED"
                    $s9f1 = & $readVolFileCmd $uVol "orig/sentinel.txt"
                    Assert-TestCondition -Name "9f. [FIX C] UPLOADS_BACKUP_FAILED leaves named volume original sentinel untouched" -Condition ($r9f1.ExitCode -ne 0 -and $s9f1 -eq "ORIGINAL_SENTINEL_V1" -and $r9f1.Output -match "UPLOADS_BACKUP_FAILED|snapshot|pre-restore") -Detail "Sentinel=$s9f1 Exit=$($r9f1.ExitCode) Out=$($r9f1.Output)"

                    $r9f2 = & $runRestoreDrillScenario "UPLOADS_DISK_FULL"
                    $s9f2 = & $readVolFileCmd $uVol "orig/sentinel.txt"
                    Assert-TestCondition -Name "9g. [FIX C] UPLOADS_DISK_FULL aborts before named volume mutation & preserves original sentinel" -Condition ($r9f2.ExitCode -ne 0 -and $s9f2 -eq "ORIGINAL_SENTINEL_V1" -and $r9f2.Output -match "UPLOADS_DISK_FULL|disk space") -Detail "Sentinel=$s9f2 Exit=$($r9f2.ExitCode) Out=$($r9f2.Output)"

                    $r9f3 = & $runRestoreDrillScenario "UPLOADS_PARTIAL_BACKUP"
                    $s9f3 = & $readVolFileCmd $uVol "orig/sentinel.txt"
                    Assert-TestCondition -Name "9h. [FIX C] UPLOADS_PARTIAL_BACKUP detects Phase A mismatch before touching target volume" -Condition ($r9f3.ExitCode -ne 0 -and $s9f3 -eq "ORIGINAL_SENTINEL_V1" -and $r9f3.Output -match "INVENTORY_MISMATCH|FAIL-CLOSED VOLUME SYNC") -Detail "Sentinel=$s9f3 Exit=$($r9f3.ExitCode) Out=$($r9f3.Output)"

                    $r9f4 = & $runRestoreDrillScenario "UPLOADS_PARTIAL_COPY"
                    $s9f4 = & $readVolFileCmd $uVol "orig/sentinel.txt"
                    Assert-TestCondition -Name "9i. [FIX C] UPLOADS_PARTIAL_COPY triggers verified compensation rollback restoring original sentinel" -Condition ($r9f4.ExitCode -ne 0 -and $s9f4 -eq "ORIGINAL_SENTINEL_V1" -and $r9f4.Evidence -and ($r9f4.Evidence.uploadsRollbackSucceeded -eq $true)) -Detail "Sentinel=$s9f4 Exit=$($r9f4.ExitCode) Out=$($r9f4.Output)"

                    $r9f5 = & $runRestoreDrillScenario "UPLOADS_RESTORE_FAILED"
                    $s9f5 = & $readVolFileCmd $uVol "orig/sentinel.txt"
                    Assert-TestCondition -Name "9j. [FIX C] UPLOADS_RESTORE_FAILED triggers compensation rollback restoring original sentinel" -Condition ($r9f5.ExitCode -ne 0 -and $s9f5 -eq "ORIGINAL_SENTINEL_V1" -and $r9f5.Evidence -and ($r9f5.Evidence.uploadsRollbackSucceeded -eq $true)) -Detail "Sentinel=$s9f5 Exit=$($r9f5.ExitCode) Out=$($r9f5.Output)"

                    $r9f6 = & $runRestoreDrillScenario "UPLOADS_CRASH_AFTER_MUTATION"
                    $crashLedger = if (Test-Path -LiteralPath (Join-Path $uMaint "recovery-state.json")) { Get-Content -LiteralPath (Join-Path $uMaint "recovery-state.json") -Raw | ConvertFrom-Json } else { $null }
                    Assert-TestCondition -Name "9k. [FIX C] UPLOADS_CRASH_AFTER_MUTATION keeps maintenance freeze active & preserves preRestoreUploadsDir" -Condition ($r9f6.ExitCode -ne 0 -and (Test-Path -LiteralPath (Join-Path $uMaint "active")) -and $crashLedger -and ($crashLedger.status -eq "UPLOADS_PROMOTING") -and ($crashLedger.preRestoreUploadsDir) -and (Test-Path -LiteralPath $crashLedger.preRestoreUploadsDir)) -Detail "Exit=$($r9f6.ExitCode) LedgerStatus=$(if($crashLedger){$crashLedger.status}else{'NULL'}) Out=$($r9f6.Output)"

                    & $helperSeedCmd $uVol "ORIGINAL_SENTINEL_V1"
                    $r9f7 = & $runRestoreDrillScenario "UPLOADS_COMPENSATION_ROLLBACK_FAILED"
                    Assert-TestCondition -Name "9l. [FIX C] UPLOADS_COMPENSATION_ROLLBACK_FAILED fails closed (uploadsRollbackSucceeded=false, status=FAILED)" -Condition ($r9f7.ExitCode -ne 0 -and $r9f7.Evidence -and ($r9f7.Evidence.status -eq "FAILED") -and ($r9f7.Evidence.uploadsRollbackSucceeded -eq $false) -and (Test-Path -LiteralPath (Join-Path $uMaint "active")) -and ($r9f7.Output -match 'UPLOADS_COMPENSATION_ROLLBACK_FAILED|Simulated compensation rollback failure')) -Detail "Exit=$($r9f7.ExitCode) Out=$($r9f7.Output)"

                    & $helperSeedCmd $uVol "ORIGINAL_SENTINEL_V1"
                    $r9f8 = & $runRestoreDrillScenario ""
                    $s9f8Text = & $readVolFileCmd $uVol "gate/restored-proof.txt"
                    $uOwner = (& docker run --rm --pull=never --network none -v "${uVol}:/vol" --entrypoint stat $livePgDigest -c '%u:%g' /vol/gate/restored-proof.txt 2>$null | Out-String).Trim()
                    $uOldExists = & $readVolFileCmd $uVol "orig/sentinel.txt"
                    Assert-TestCondition -Name "9m. [FIX C] Named-volume uploads happy-path restore verifies content, removes old files, and sets 1000:1000 ownership" -Condition ($r9f8.ExitCode -eq 0 -and $s9f8Text -eq $uRestoredContent -and [string]::IsNullOrWhiteSpace($uOldExists) -and $uOwner -eq "1000:1000") -Detail "Exit=$($r9f8.ExitCode) Owner=$uOwner"
                } finally {
                    if ($null -eq $oldDrillEnv) { Remove-Item Env:GMS_ISOLATED_DRILL_ENVIRONMENT -ErrorAction SilentlyContinue } else { $env:GMS_ISOLATED_DRILL_ENVIRONMENT = $oldDrillEnv }
                    & docker rm -f -v $uPg 2>$null | Out-Null
                    & docker network rm $uNet 2>$null | Out-Null
                    & docker volume rm $uVol 2>$null | Out-Null
                }
            }
        } finally {
            foreach ($cn in @("${livePrefix}-nginx", "${livePrefix}-fe", "${livePrefix}-be", "${livePrefix}-mig", "${livePrefix}-pg")) {
                & docker rm -f -v $cn 2>$null | Out-Null
            }
            foreach ($nn in @("${livePrefix}_proxy-net", "${livePrefix}_db-net")) {
                & docker network rm $nn 2>$null | Out-Null
            }
            foreach ($vn in @("${livePrefix}_pgdata", "${livePrefix}_audit", "${livePrefix}_uploads", "${livePrefix}_bkp_be", "${livePrefix}_nas")) {
                & docker volume rm $vn 2>$null | Out-Null
            }
        }
    }

    # 10. FIX B (Mandatory Release Integrity) & FIX E (Scheduled Task Consistency) Regression Tests
    $fixBRoot = Join-Path $TempRoot "fixb-isolated-repo"
    New-Item -ItemType Directory -Path (Join-Path $fixBRoot "scripts\runtime") -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $fixBRoot "deploy\runtime") -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $fixBRoot "artifacts\release-proof") -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot "Update-GMS.ps1") -Destination (Join-Path $fixBRoot "scripts\Update-GMS.ps1") -Force
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot "verify-release-integrity.ps1") -Destination (Join-Path $fixBRoot "scripts\verify-release-integrity.ps1") -Force
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot "runtime\Gms.Runtime.Common.psm1") -Destination (Join-Path $fixBRoot "scripts\runtime\Gms.Runtime.Common.psm1") -Force
    Copy-Item -LiteralPath (Join-Path $RepoRoot "deploy\runtime\gms-localbackup.runtime.json") -Destination (Join-Path $fixBRoot "deploy\runtime\gms-localbackup.runtime.json") -Force
    Copy-Item -LiteralPath (Join-Path $RepoRoot "deploy\runtime\gms-production.runtime.schema.json") -Destination (Join-Path $fixBRoot "deploy\runtime\gms-production.runtime.schema.json") -Force

    $realFixturesAttDir = Join-Path $PSScriptRoot "fixtures\attestations"
    $fixBTargetSha = 'f56a1dd69571b7ee7adbeccc26b56161acb623d7'
    $fixBBeDigest = 'sha256:09a74340329577976572651f6130c31f34c620139f502ce7381aa97e4c6d3243'
    $fixBFeDigest = 'sha256:3c511e7d26018044b12867b126f145e677ef8fb25620c1bfd873f90a9003048c'
    $fixBMigDigest = 'sha256:eda1915f2c4fb921b07c8e1bac5bde53f50173efa4abbb6bd1f176898499fd06'
    $fixBManifestPath = Join-Path $fixBRoot "artifacts\release-proof\release-manifest.json"
    $fixBSpecPath = Join-Path $RepoRoot "deploy\runtime\gms-localbackup.runtime.json"
    $fixBSpecSha = (Get-FileHash -LiteralPath $fixBSpecPath -Algorithm SHA256).Hash.ToLowerInvariant()
    $fixBEnv = Join-Path $fixBRoot "prod.env"
    Set-Content -LiteralPath $fixBEnv -Value "POSTGRES_USER=postgres`nPOSTGRES_PASSWORD=pgpw`nGMS_APP_PASSWORD=apppw`nGMS_OWNER_PASSWORD=ownpw`nGMS_BACKUP_PASSWORD=bkppw" -Encoding UTF8

    $migEntries = @()
    foreach ($mf in (Get-ChildItem -LiteralPath (Join-Path $RepoRoot "backend\prisma\migrations") -Filter "migration.sql" -Recurse | Sort-Object FullName)) {
        $migEntries += [ordered]@{
            migration_name = $mf.Directory.Name
            checksum       = (Get-FileHash -LiteralPath $mf.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        }
    }
    $fixBManifestObj = [ordered]@{
        manifestType              = "PRODUCTION_RELEASE"
        deploymentReferencePolicy = "IMMUTABLE_DIGEST_ONLY"
        gitSha                    = $fixBTargetSha
        sourceSha                 = $fixBTargetSha
        ciPassedSha               = $fixBTargetSha
        buildSha                  = $fixBTargetSha
        releaseSha                = $fixBTargetSha
        manifestSha               = $fixBTargetSha
        imageRevisionSha          = $fixBTargetSha
        backend                   = [ordered]@{ repository = "ghcr.io/rahmatauliya10/gms-backend"; digest = $fixBBeDigest; image = "ghcr.io/rahmatauliya10/gms-backend@$fixBBeDigest" }
        frontend                  = [ordered]@{ repository = "ghcr.io/rahmatauliya10/gms-frontend"; digest = $fixBFeDigest; image = "ghcr.io/rahmatauliya10/gms-frontend@$fixBFeDigest" }
        migrator                  = [ordered]@{ repository = "ghcr.io/rahmatauliya10/gms-backend-migrator"; digest = $fixBMigDigest; image = "ghcr.io/rahmatauliya10/gms-backend-migrator@$fixBMigDigest" }
        migrationInventory        = $migEntries
    }
    Set-Content -LiteralPath $fixBManifestPath -Value ($fixBManifestObj | ConvertTo-Json -Depth 8) -Encoding UTF8

    # 8d: Deploy without RELEASE_CHECKSUMS.sha256 AND without -VerifyReleaseChecksums MUST abort unconditionally
    $oldEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $out8d = & $psExe -NoProfile -File (Join-Path $fixBRoot "scripts\Update-GMS.ps1") -Action Deploy -RuntimeMode DockerCli -TargetReleaseTag $fixBTargetSha -TargetManifestPath $fixBManifestPath -RuntimeSpecPath (Join-Path $fixBRoot "deploy\runtime\gms-localbackup.runtime.json") -EnvFilePath $fixBEnv -StateRoot $fixBRoot 2>&1
        $exit8d = $LASTEXITCODE
    } finally { $ErrorActionPreference = $oldEap }
    Assert-TestCondition -Name "8d. [FIX B] Update-GMS -Action Deploy fails closed when RELEASE_CHECKSUMS.sha256 is missing (no -VerifyReleaseChecksums switch)" -Condition ($exit8d -ne 0 -and (($out8d | Out-String) -match 'RELEASE_CHECKSUMS|ChecksumsPath|missing'))

    # Generate complete checksums & provenance matrix from actual repo into isolated fixBProof
    $fixBProof = Join-Path $TempRoot "fixb-proof"
    New-Item -ItemType Directory -Path $fixBProof -Force | Out-Null
    & $psExe -NoProfile -File (Join-Path $PSScriptRoot "generate-release-checksums.ps1") -GitCommitSha $fixBTargetSha -ArtifactsDir $fixBProof | Out-Null
    $chkPath = Join-Path $fixBProof "RELEASE_CHECKSUMS.sha256"
    $provPath = Join-Path $fixBProof "release_manifest_provenance.json"
    Copy-Item -LiteralPath $chkPath -Destination (Join-Path $fixBRoot "artifacts\release-proof\RELEASE_CHECKSUMS.sha256") -Force

    # 8e: Deploy fails closed when release_manifest_provenance.json is missing
    $oldEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $out8e = & $psExe -NoProfile -File (Join-Path $fixBRoot "scripts\Update-GMS.ps1") -Action Deploy -RuntimeMode DockerCli -TargetReleaseTag $fixBTargetSha -TargetManifestPath $fixBManifestPath -RuntimeSpecPath (Join-Path $fixBRoot "deploy\runtime\gms-localbackup.runtime.json") -EnvFilePath $fixBEnv -StateRoot $fixBRoot 2>&1
        $exit8e = $LASTEXITCODE
    } finally { $ErrorActionPreference = $oldEap }
    Assert-TestCondition -Name "8e. [FIX B] Update-GMS -Action Deploy fails closed when release_manifest_provenance.json is missing" -Condition ($exit8e -ne 0 -and (($out8e | Out-String) -match 'release_manifest_provenance|ProvenanceManifestPath|missing'))

    $attDir = Join-Path $fixBProof "attestations"
    New-Item -ItemType Directory -Path $attDir -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $realFixturesAttDir "f56a1dd6-backend.attestation.jsonl") -Destination (Join-Path $attDir "backend.attestation.jsonl") -Force
    Copy-Item -LiteralPath (Join-Path $realFixturesAttDir "f56a1dd6-frontend.attestation.jsonl") -Destination (Join-Path $attDir "frontend.attestation.jsonl") -Force
    Copy-Item -LiteralPath (Join-Path $realFixturesAttDir "f56a1dd6-migrator.attestation.jsonl") -Destination (Join-Path $attDir "migrator.attestation.jsonl") -Force

    # 8f: Incomplete manifest (missing migrationInventory) MUST fail verification
    $badManPath = Join-Path $fixBRoot "bad-manifest.json"
    $badManObj = [ordered]@{}
    foreach ($k in $fixBManifestObj.Keys) { if ($k -ne 'migrationInventory') { $badManObj[$k] = $fixBManifestObj[$k] } }
    Set-Content -LiteralPath $badManPath -Value ($badManObj | ConvertTo-Json -Depth 8) -Encoding UTF8
    $oldEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $out8f = & $psExe -NoProfile -File (Join-Path $PSScriptRoot "verify-release-integrity.ps1") -WorkspaceRoot $RepoRoot -TargetReleaseSha $fixBTargetSha -ReleaseManifestPath $badManPath -ChecksumsPath $chkPath -ProvenanceManifestPath $provPath -RuntimeSpecPath $fixBSpecPath -ExpectedRuntimeSpecSha256 $fixBSpecSha -RequireManifest -VerifyAttestation -AttestationEvidenceDir $attDir 2>&1
        $exit8f = $LASTEXITCODE
    } finally { $ErrorActionPreference = $oldEap }
    Assert-TestCondition -Name "8f. [FIX B] verify-release-integrity rejects manifest missing migrationInventory" -Condition ($exit8f -ne 0 -and (($out8f | Out-String) -match 'migrationInventory')) -Detail "Exit=$exit8f Out=$($out8f | Out-String)"

    # 8g: External RuntimeSpecPath SHA mismatch MUST fail verification
    $extSpecPath = Join-Path $TempRoot "external-spec.json"
    Copy-Item -LiteralPath $fixBSpecPath -Destination $extSpecPath -Force
    $oldEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $out8g = & $psExe -NoProfile -File (Join-Path $PSScriptRoot "verify-release-integrity.ps1") -WorkspaceRoot $RepoRoot -TargetReleaseSha $fixBTargetSha -ReleaseManifestPath $fixBManifestPath -ChecksumsPath $chkPath -ProvenanceManifestPath $provPath -RuntimeSpecPath $extSpecPath -ExpectedRuntimeSpecSha256 ('0' * 64) -RequireManifest -VerifyAttestation -AttestationEvidenceDir $attDir 2>&1
        $exit8g = $LASTEXITCODE
    } finally { $ErrorActionPreference = $oldEap }
    Assert-TestCondition -Name "8g. [FIX B] verify-release-integrity rejects external RuntimeSpecPath SHA-256 mismatch" -Condition ($exit8g -ne 0 -and ((($out8g | Out-String) -replace '\s+', ' ') -match 'ExpectedRuntimeSpecSha256')) -Detail "Exit=$exit8g Out=$($out8g | Out-String)"

    # 8j: Fail-closed when approved verifier (`gh`) is unavailable on PATH (zero REST/JSON fallback!)
    $emptyBinDir = Join-Path $TempRoot "empty-bin"
    New-Item -ItemType Directory -Path $emptyBinDir -Force | Out-Null
    $absPsExe = (Get-Process -Id $PID).Path
    $savedPathFor8j = $env:PATH
    $oldEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $env:PATH = $emptyBinDir
        $out8j = & $absPsExe -NoProfile -File (Join-Path $PSScriptRoot "verify-release-integrity.ps1") -WorkspaceRoot $RepoRoot -TargetReleaseSha $fixBTargetSha -ReleaseManifestPath $fixBManifestPath -ChecksumsPath $chkPath -ProvenanceManifestPath $provPath -RuntimeSpecPath $fixBSpecPath -ExpectedRuntimeSpecSha256 $fixBSpecSha -RequireManifest -VerifyAttestation -AttestationEvidenceDir $attDir 2>&1
        $exit8j = $LASTEXITCODE
    } finally {
        $env:PATH = $savedPathFor8j
        $ErrorActionPreference = $oldEap
    }
    $out8jFlat = (($out8j | Out-String) -replace '\r?\n\s*\|\s*', ' ' -replace '\s+', ' ')
    Assert-TestCondition -Name "8j. [ATTEST-GOV] verify-release-integrity fails closed when approved verifier ('gh') is unavailable (no JSON/REST fallback)" -Condition ($exit8j -ne 0 -and ($out8jFlat -match "Approved cryptographic attestation verifier \('gh' CLI\) is not available")) -Detail "Exit=$exit8j Out=$($out8j | Out-String)"

    # 8k: Windows Authenticode check rejects unsigned/untrusted fake `gh` binary first on PATH
    if (Test-GmsIsWindows) {
        $fakeGhDir = Join-Path $TempRoot "fake-gh-bin"
        New-Item -ItemType Directory -Path $fakeGhDir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $fakeGhDir "gh.cmd") -Value "@echo []`r`n@exit /b 0`r`n" -Encoding ASCII
        $savedPathFor8k = $env:PATH
        $oldEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try {
            $env:PATH = "$fakeGhDir;$savedPathFor8k"
            $out8k = & $psExe -NoProfile -File (Join-Path $PSScriptRoot "verify-release-integrity.ps1") -WorkspaceRoot $RepoRoot -TargetReleaseSha $fixBTargetSha -ReleaseManifestPath $fixBManifestPath -ChecksumsPath $chkPath -ProvenanceManifestPath $provPath -RuntimeSpecPath $fixBSpecPath -ExpectedRuntimeSpecSha256 $fixBSpecSha -RequireManifest -VerifyAttestation -AttestationEvidenceDir $attDir 2>&1
            $exit8k = $LASTEXITCODE
        } finally {
            $env:PATH = $savedPathFor8k
            $ErrorActionPreference = $oldEap
        }
        Assert-TestCondition -Name "8k. [ATTEST-GOV] verify-release-integrity rejects unsigned/non-GitHub verifier binary on Windows" -Condition ($exit8k -ne 0 -and (($out8k | Out-String) -match 'Authenticode trust check failed')) -Detail "Exit=$exit8k Out=$($out8k | Out-String)"
    }

    # 8l-8p: Real cryptographic Sigstore verification regression tests (forged, unsigned, wrong-workflow, wrong-commit)
    $ghBin = Get-Command gh -ErrorAction SilentlyContinue
    if ($ghBin -and $ghBin.Source) {
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)

        # 8l: Positive baseline using real GitHub-signed Sigstore .jsonl bundles for f56a1dd6...
        $oldEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try {
            $out8l = & $psExe -NoProfile -File (Join-Path $PSScriptRoot "verify-release-integrity.ps1") -WorkspaceRoot $RepoRoot -TargetReleaseSha $fixBTargetSha -ReleaseManifestPath $fixBManifestPath -ChecksumsPath $chkPath -ProvenanceManifestPath $provPath -RuntimeSpecPath $fixBSpecPath -ExpectedRuntimeSpecSha256 $fixBSpecSha -RequireManifest -VerifyAttestation -AttestationEvidenceDir $attDir 2>&1
            $exit8l = $LASTEXITCODE
        } finally { $ErrorActionPreference = $oldEap }
        Assert-TestCondition -Name "8l. [ATTEST-GOV] Real signed f56a1dd6 Sigstore bundles pass cryptographic gh attestation verify" -Condition ($exit8l -eq 0) -Detail "Exit=$exit8l Out=$($out8l | Out-String)"

        # 8m: Forged attestation (tamper payload claim inside valid Sigstore bundle -> breaks DSSE signature)
        $forgedAttDir = Join-Path $TempRoot "forged-att-dir"
        Copy-Item -LiteralPath $attDir -Destination $forgedAttDir -Recurse -Force
        $origBeLine = (Get-Content -LiteralPath (Join-Path $forgedAttDir "backend.attestation.jsonl") -Raw).Trim()
        $origBeObj = $origBeLine | ConvertFrom-Json
        $origStmtTxt = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String([string]$origBeObj.dsseEnvelope.payload))
        $forgedStmtTxt = $origStmtTxt.Replace("https://github.com/rahmatauliya10/Aplikasi-Gate-Management-System", "https://github.com/attacker/forged-repo")
        $origBeObj.dsseEnvelope.payload = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($forgedStmtTxt))
        [System.IO.File]::WriteAllText((Join-Path $forgedAttDir "backend.attestation.jsonl"), (($origBeObj | ConvertTo-Json -Depth 20 -Compress) + "`n"), $utf8NoBom)
        $oldEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try {
            $out8m = & $psExe -NoProfile -File (Join-Path $PSScriptRoot "verify-release-integrity.ps1") -WorkspaceRoot $RepoRoot -TargetReleaseSha $fixBTargetSha -ReleaseManifestPath $fixBManifestPath -ChecksumsPath $chkPath -ProvenanceManifestPath $provPath -RuntimeSpecPath $fixBSpecPath -ExpectedRuntimeSpecSha256 $fixBSpecSha -RequireManifest -VerifyAttestation -AttestationEvidenceDir $forgedAttDir 2>&1
            $exit8m = $LASTEXITCODE
        } finally { $ErrorActionPreference = $oldEap }
        Assert-TestCondition -Name "8m. [ATTEST-GOV] Cryptographic verification rejects FORGED payload inside Sigstore bundle" -Condition ($exit8m -ne 0 -and ((($out8m | Out-String) -replace '\s+', ' ') -match 'CRITICAL ATTESTATION FAILURE.*verifying with issuer|sigstore')) -Detail "Exit=$exit8m Out=$($out8m | Out-String)"

        # 8n: Unsigned attestation (strip dsseEnvelope.signatures -> fails cryptographic verification)
        $unsignedAttDir = Join-Path $TempRoot "unsigned-att-dir"
        Copy-Item -LiteralPath $attDir -Destination $unsignedAttDir -Recurse -Force
        $unsignedObj = $origBeLine | ConvertFrom-Json
        $unsignedObj.dsseEnvelope.signatures = @()
        [System.IO.File]::WriteAllText((Join-Path $unsignedAttDir "backend.attestation.jsonl"), (($unsignedObj | ConvertTo-Json -Depth 20 -Compress) + "`n"), $utf8NoBom)
        $oldEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try {
            $out8n = & $psExe -NoProfile -File (Join-Path $PSScriptRoot "verify-release-integrity.ps1") -WorkspaceRoot $RepoRoot -TargetReleaseSha $fixBTargetSha -ReleaseManifestPath $fixBManifestPath -ChecksumsPath $chkPath -ProvenanceManifestPath $provPath -RuntimeSpecPath $fixBSpecPath -ExpectedRuntimeSpecSha256 $fixBSpecSha -RequireManifest -VerifyAttestation -AttestationEvidenceDir $unsignedAttDir 2>&1
            $exit8n = $LASTEXITCODE
        } finally { $ErrorActionPreference = $oldEap }
        Assert-TestCondition -Name "8n. [ATTEST-GOV] Cryptographic verification rejects UNSIGNED (signature-stripped) attestation bundle" -Condition ($exit8n -ne 0 -and ((($out8n | Out-String) -replace '\s+', ' ') -match 'CRITICAL ATTESTATION FAILURE') -and ((($out8n | Out-String) -replace '\s+', ' ') -notmatch 'flags in the group')) -Detail "Exit=$exit8n Out=$($out8n | Out-String)"

        # 8o: Wrong-workflow / wrong-subject enforcement + swapped genuine bundle rejection
        $oldEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try {
            $outWrongWfCli = & $ghBin.Source attestation verify "oci://ghcr.io/rahmatauliya10/gms-backend@$fixBBeDigest" --bundle (Join-Path $attDir "backend.attestation.jsonl") --repo "rahmatauliya10/Aplikasi-Gate-Management-System" --signer-workflow "rahmatauliya10/Aplikasi-Gate-Management-System/.github/workflows/ci.yml" 2>&1
            $exitWrongWfCli = $LASTEXITCODE
        } finally { $ErrorActionPreference = $oldEap }
        $swappedAttDir = Join-Path $TempRoot "swapped-att-dir"
        Copy-Item -LiteralPath $attDir -Destination $swappedAttDir -Recurse -Force
        Copy-Item -LiteralPath (Join-Path $attDir "frontend.attestation.jsonl") -Destination (Join-Path $swappedAttDir "backend.attestation.jsonl") -Force
        $oldEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try {
            $out8oSwap = & $psExe -NoProfile -File (Join-Path $PSScriptRoot "verify-release-integrity.ps1") -WorkspaceRoot $RepoRoot -TargetReleaseSha $fixBTargetSha -ReleaseManifestPath $fixBManifestPath -ChecksumsPath $chkPath -ProvenanceManifestPath $provPath -RuntimeSpecPath $fixBSpecPath -ExpectedRuntimeSpecSha256 $fixBSpecSha -RequireManifest -VerifyAttestation -AttestationEvidenceDir $swappedAttDir 2>&1
            $exit8oSwap = $LASTEXITCODE
        } finally { $ErrorActionPreference = $oldEap }
        $verifierSrcText = Get-Content -LiteralPath (Join-Path $PSScriptRoot "verify-release-integrity.ps1") -Raw
        $hardcodesWorkflow = ($verifierSrcText -match '\.github/workflows/release\.yml') -and ($verifierSrcText -notmatch 'Invoke-RestMethod')
        Assert-TestCondition -Name "8o. [ATTEST-GOV] Cryptographic verification enforces release.yml workflow identity & rejects swapped subject bundle" -Condition ($exitWrongWfCli -ne 0 -and $exit8oSwap -ne 0 -and $hardcodesWorkflow -and ((($out8oSwap | Out-String) -replace '\s+', ' ') -notmatch 'flags in the group')) -Detail "ExitWfCli=$exitWrongWfCli ExitSwap=$exit8oSwap"

        # 8p: Wrong-commit attestation (genuine release.yml bundle for f56a1dd6 tested against different 40-char SHA 'b'*40)
        $wrongCommitSha = 'b' * 40
        $wcProof = Join-Path $TempRoot "wrong-commit-proof"
        New-Item -ItemType Directory -Path $wcProof -Force | Out-Null
        & $psExe -NoProfile -File (Join-Path $PSScriptRoot "generate-release-checksums.ps1") -GitCommitSha $wrongCommitSha -ArtifactsDir $wcProof | Out-Null
        $wcManObj = [ordered]@{}
        foreach ($k in $fixBManifestObj.Keys) { $wcManObj[$k] = $fixBManifestObj[$k] }
        foreach ($sk in @('gitSha', 'sourceSha', 'ciPassedSha', 'buildSha', 'releaseSha', 'manifestSha', 'imageRevisionSha')) { $wcManObj[$sk] = $wrongCommitSha }
        $wcManPath = Join-Path $wcProof "release-manifest.json"
        Set-Content -LiteralPath $wcManPath -Value ($wcManObj | ConvertTo-Json -Depth 8) -Encoding UTF8
        $oldEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try {
            $out8p = & $psExe -NoProfile -File (Join-Path $PSScriptRoot "verify-release-integrity.ps1") -WorkspaceRoot $RepoRoot -TargetReleaseSha $wrongCommitSha -ReleaseManifestPath $wcManPath -ChecksumsPath (Join-Path $wcProof "RELEASE_CHECKSUMS.sha256") -ProvenanceManifestPath (Join-Path $wcProof "release_manifest_provenance.json") -RuntimeSpecPath $fixBSpecPath -ExpectedRuntimeSpecSha256 $fixBSpecSha -RequireManifest -VerifyAttestation -AttestationEvidenceDir $attDir 2>&1
            $exit8p = $LASTEXITCODE
        } finally { $ErrorActionPreference = $oldEap }
        Assert-TestCondition -Name "8p. [ATTEST-GOV] Cryptographic verification rejects WRONG-COMMIT attestation (f56a1dd6 bundle vs 'bbbb...' SHA)" -Condition ($exit8p -ne 0 -and ((($out8p | Out-String) -replace '\s+', ' ') -match 'SourceRepositoryDigest')) -Detail "Exit=$exit8p Out=$($out8p | Out-String)"

        # 8q: Colocated trusted_root.jsonl inside AttestationEvidenceDir MUST be rejected (no auto-trust!)
        $poisonRootAttDir = Join-Path $TempRoot "poison-root-att-dir"
        Copy-Item -LiteralPath $attDir -Destination $poisonRootAttDir -Recurse -Force
        [System.IO.File]::WriteAllText((Join-Path $poisonRootAttDir "trusted_root.jsonl"), '{"mediaType":"application/vnd.dev.sigstore.trustedroot+json;version=0.1","certificateAuthorities":[{"subject":{}}]}' + "`n", $utf8NoBom)
        $oldEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try {
            $out8q = & $psExe -NoProfile -File (Join-Path $PSScriptRoot "verify-release-integrity.ps1") -WorkspaceRoot $RepoRoot -TargetReleaseSha $fixBTargetSha -ReleaseManifestPath $fixBManifestPath -ChecksumsPath $chkPath -ProvenanceManifestPath $provPath -RuntimeSpecPath $fixBSpecPath -ExpectedRuntimeSpecSha256 $fixBSpecSha -RequireManifest -VerifyAttestation -AttestationEvidenceDir $poisonRootAttDir 2>&1
            $exit8q = $LASTEXITCODE
        } finally { $ErrorActionPreference = $oldEap }
        $out8qFlat = (($out8q | Out-String) -replace '\r?\n\s*\|\s*', ' ' -replace '\s+', ' ')
        Assert-TestCondition -Name "8q. [ATTEST-GOV] Rejects colocated trusted_root.jsonl inside AttestationEvidenceDir (no auto-trust)" -Condition ($exit8q -ne 0 -and ($out8qFlat -match 'Auto-trusting bundle-colocated trust roots is strictly prohibited')) -Detail "Exit=$exit8q Out=$($out8q | Out-String)"

        # 8r: Unauthorized -CustomTrustedRootPath (without -AllowApprovedCustomTrustedRoot & SHA-256) MUST fail closed
        $rogueRootFile = Join-Path $TempRoot "rogue-root.jsonl"
        [System.IO.File]::WriteAllText($rogueRootFile, '{"mediaType":"application/vnd.dev.sigstore.trustedroot+json;version=0.1","certificateAuthorities":[{"subject":{}}]}' + "`n", $utf8NoBom)
        $oldEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try {
            $out8r = & $psExe -NoProfile -File (Join-Path $PSScriptRoot "verify-release-integrity.ps1") -WorkspaceRoot $RepoRoot -TargetReleaseSha $fixBTargetSha -ReleaseManifestPath $fixBManifestPath -ChecksumsPath $chkPath -ProvenanceManifestPath $provPath -RuntimeSpecPath $fixBSpecPath -ExpectedRuntimeSpecSha256 $fixBSpecSha -RequireManifest -VerifyAttestation -AttestationEvidenceDir $attDir -CustomTrustedRootPath $rogueRootFile 2>&1
            $exit8r = $LASTEXITCODE
        } finally { $ErrorActionPreference = $oldEap }
        $out8rFlat = (($out8r | Out-String) -replace '\r?\n\s*\|\s*', ' ' -replace '\s+', ' ')
        Assert-TestCondition -Name "8r. [ATTEST-GOV] Rejects unauthorized -CustomTrustedRootPath without explicit approval & SHA-256" -Condition ($exit8r -ne 0 -and ($out8rFlat -match 'Unauthorized CustomTrustedRootPath rejected')) -Detail "Exit=$exit8r Out=$($out8r | Out-String)"

        # 8s: -AllowApprovedCustomTrustedRoot with mismatched -ExpectedCustomTrustedRootSha256 MUST fail closed
        $oldEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try {
            $out8s = & $psExe -NoProfile -File (Join-Path $PSScriptRoot "verify-release-integrity.ps1") -WorkspaceRoot $RepoRoot -TargetReleaseSha $fixBTargetSha -ReleaseManifestPath $fixBManifestPath -ChecksumsPath $chkPath -ProvenanceManifestPath $provPath -RuntimeSpecPath $fixBSpecPath -ExpectedRuntimeSpecSha256 $fixBSpecSha -RequireManifest -VerifyAttestation -AttestationEvidenceDir $attDir -CustomTrustedRootPath $rogueRootFile -AllowApprovedCustomTrustedRoot -ExpectedCustomTrustedRootSha256 ('0' * 64) 2>&1
            $exit8s = $LASTEXITCODE
        } finally { $ErrorActionPreference = $oldEap }
        $out8sFlat = (($out8s | Out-String) -replace '\r?\n\s*\|\s*', ' ' -replace '\s+', ' ')
        Assert-TestCondition -Name "8s. [ATTEST-GOV] Rejects CustomTrustedRootPath with mismatched ExpectedCustomTrustedRootSha256" -Condition ($exit8s -ne 0 -and ($out8sFlat -match 'does not match independently approved ExpectedCustomTrustedRootSha256')) -Detail "Exit=$exit8s Out=$($out8s | Out-String)"
    } else {
        Write-Host "  [SKIP] 8l-8s. Live Sigstore bundle cryptographic verification skipped (`gh` CLI not present in bare container)" -ForegroundColor Yellow
    }

    # 8i: FIX E Scheduled task consistency (-BuildActionOnly: explicit EnvFilePath, RuntimeSpecPath, StateRoot, ActiveReleasePointerPath, NO ExecutionPolicy Bypass)
    if (Test-GmsIsWindows) {
        $taskEnvPath = Join-Path $TempRoot "task-prod.env"
        Set-Content -LiteralPath $taskEnvPath -Value "POSTGRES_USER=postgres" -Encoding UTF8
        $taskPtrPath = Join-Path $TempRoot "active-release.json"
        $taskPlan = & (Join-Path $PSScriptRoot "register-gms-autostart-task.ps1") -BuildActionOnly -RuntimeMode DockerCli -EnvFilePath $taskEnvPath -StateRoot $ledgerRoot -RuntimeSpecPath $prodSpec -ActiveReleasePointerPath $taskPtrPath
        $argStr = [string]$taskPlan.Arguments
        Assert-TestCondition -Name "8i. [FIX E] register-gms-autostart-task emits EnvFilePath, RuntimeSpecPath, StateRoot, ActiveReleasePointerPath with NO ExecutionPolicy Bypass" -Condition ($taskPlan -and (-not $taskPlan.UsesExecutionPolicyBypass) -and ($argStr -notmatch '(?i)ExecutionPolicy\s+Bypass') -and ($argStr -match '-EnvFilePath') -and ($argStr -match '-RuntimeSpecPath') -and ($argStr -match '-StateRoot') -and ($argStr -match '-ActiveReleasePointerPath'))
    } else {
        Write-Host "  [SKIP] 8i. Windows Scheduled Task parameter verification skipped on non-Windows host" -ForegroundColor Yellow
    }

    # --- Group 9: Native Process Execution, WinPS 5.1 Stderr Isolation & Blocked Compose Plugin Regression ---
    $savedEap9 = $ErrorActionPreference
    $ErrorActionPreference = 'Stop'
    try {
        $prevVerifiedBin = $null
        try {
            $script:TestEnv9 = $true
            $hasNode9 = [bool](Get-Command node -ErrorAction SilentlyContinue)
            if ($hasNode9) {
                # 9a. Native exit 0 with stderr warning does NOT throw NativeCommandError even under ErrorActionPreference = Stop
                $r9a = Invoke-GmsNativeProcess -FilePath 'node' -ArgumentList @('-e', 'console.error("WARNING: Plugin docker-compose.exe is not valid: failed to fetch metadata. An Application Control policy has blocked this file."); console.log("29.9.2"); process.exit(0);')
                Assert-TestCondition -Name "9a. [NATIVE-STDERR] Real native process exit 0 with stderr warning preserves Stop preference without throwing" -Condition ($r9a.ExitCode -eq 0 -and $r9a.Stdout.Trim() -eq '29.9.2' -and ($r9a.Stderr -match 'Plugin docker-compose\.exe is not valid')) -Detail "Exit=$($r9a.ExitCode) Out=$($r9a.Stdout) Err=$($r9a.Stderr)"

                # 9b. Native nonzero exit with stderr captures ExitCode + Stderr cleanly
                $r9b = Invoke-GmsNativeProcess -FilePath 'node' -ArgumentList @('-e', 'console.error("Cannot connect to the Docker daemon"); process.exit(1);')
                Assert-TestCondition -Name "9b. [NATIVE-STDERR] Real native process nonzero exit with stderr reports failure fail-closed" -Condition ($r9b.ExitCode -eq 1 -and ($r9b.Stderr -match 'Cannot connect to the Docker daemon') -and [string]::IsNullOrWhiteSpace($r9b.Stdout)) -Detail "Exit=$($r9b.ExitCode) Err=$($r9b.Stderr)"

                # 9c. Native nonzero exit without stderr preserves nonzero ExitCode cleanly
                $r9c = Invoke-GmsNativeProcess -FilePath 'node' -ArgumentList @('-e', 'process.exit(2);')
                Assert-TestCondition -Name "9c. [NATIVE-STDERR] Real native process nonzero exit without stderr reports exact exit code 2" -Condition ($r9c.ExitCode -eq 2 -and [string]::IsNullOrWhiteSpace($r9c.Stderr)) -Detail "Exit=$($r9c.ExitCode)"

                # 9d. JSON stdout with stderr warning parses pure JSON cleanly via ConvertFrom-Json & Invoke-GmsDockerCliRaw
                $jsonWarnJs = 'console.error("WARNING: Plugin docker-compose.exe is not valid: failed to fetch metadata. An Application Control policy has blocked this file."); console.log(JSON.stringify([{Id:"cid-9d",State:{Status:"running",Health:{Status:"healthy"}}}]));'
                $r9d = Invoke-GmsNativeProcess -FilePath 'node' -ArgumentList @('-e', $jsonWarnJs)
                $parsed9d = ($r9d.Stdout | ConvertFrom-Json)
                $jsonArr9d = if ($parsed9d -is [System.Array]) { $parsed9d[0] } else { $parsed9d }
                Assert-TestCondition -Name "9d. [NATIVE-JSON] JSON stdout with simultaneous stderr warning parses cleanly without corruption" -Condition ($r9d.ExitCode -eq 0 -and $jsonArr9d.Id -eq 'cid-9d' -and $jsonArr9d.State.Health.Status -eq 'healthy') -Detail "Stdout=$($r9d.Stdout)"
            } elseif (Get-Command sh -ErrorAction SilentlyContinue) {
                $r9a = Invoke-GmsNativeProcess -FilePath 'sh' -ArgumentList @('-c', 'echo "WARNING: Plugin docker-compose.exe is not valid: failed to fetch metadata." >&2; echo "29.9.2"; exit 0')
                Assert-TestCondition -Name "9a. [NATIVE-STDERR] Real native process exit 0 with stderr warning preserves Stop preference without throwing" -Condition ($r9a.ExitCode -eq 0 -and $r9a.Stdout.Trim() -eq '29.9.2' -and ($r9a.Stderr -match 'Plugin docker-compose\.exe is not valid')) -Detail "Exit=$($r9a.ExitCode)"
                $r9b = Invoke-GmsNativeProcess -FilePath 'sh' -ArgumentList @('-c', 'echo "Cannot connect to the Docker daemon" >&2; exit 1')
                Assert-TestCondition -Name "9b. [NATIVE-STDERR] Real native process nonzero exit with stderr reports failure fail-closed" -Condition ($r9b.ExitCode -eq 1 -and ($r9b.Stderr -match 'Cannot connect to the Docker daemon') -and [string]::IsNullOrWhiteSpace($r9b.Stdout)) -Detail "Exit=$($r9b.ExitCode)"
                $r9c = Invoke-GmsNativeProcess -FilePath 'sh' -ArgumentList @('-c', 'exit 2')
                Assert-TestCondition -Name "9c. [NATIVE-STDERR] Real native process nonzero exit without stderr reports exact exit code 2" -Condition ($r9c.ExitCode -eq 2 -and [string]::IsNullOrWhiteSpace($r9c.Stderr)) -Detail "Exit=$($r9c.ExitCode)"
                $r9d = Invoke-GmsNativeProcess -FilePath 'sh' -ArgumentList @('-c', 'echo "WARNING: Plugin docker-compose.exe is not valid." >&2; echo ''[{"Id":"cid-9d","State":{"Status":"running","Health":{"Status":"healthy"}}}]''')
                $parsed9d = ($r9d.Stdout | ConvertFrom-Json)
                $jsonArr9d = if ($parsed9d -is [System.Array]) { $parsed9d[0] } else { $parsed9d }
                Assert-TestCondition -Name "9d. [NATIVE-JSON] JSON stdout with simultaneous stderr warning parses cleanly without corruption" -Condition ($r9d.ExitCode -eq 0 -and $jsonArr9d.Id -eq 'cid-9d' -and $jsonArr9d.State.Health.Status -eq 'healthy') -Detail "Stdout=$($r9d.Stdout)"
            }

            if ($hasNode9) {
                # 9e & 9f & 9h & 9j: Real cross-platform shim reproducing FMS-SKD blocked docker-compose.exe metadata warning on EVERY docker invocation
            $shimDir = Join-Path $TempRoot "native-shim"
            New-Item -ItemType Directory -Path $shimDir -Force | Out-Null
            $shimJs = Join-Path $shimDir "docker-shim.js"
            $shimModeFile = Join-Path $shimDir "mode.txt"
            Set-Content -LiteralPath $shimModeFile -Value "blocked-compose-ok" -Encoding ASCII
            Set-Content -LiteralPath $shimJs -Value @'
const fs = require('fs');
const modeFile = process.argv[2];
const args = process.argv.slice(3);
const mode = fs.readFileSync(modeFile, 'utf8').trim();
const BLOCK_MSG = 'WARNING: Plugin docker-compose.exe is not valid: failed to fetch metadata. An Application Control policy has blocked this file.';

if (args[0] === 'compose') {
  console.error('FORBIDDEN: DockerCli mode must never invoke docker compose');
  process.exit(98);
}
if (args[0] === 'info' && mode === 'blocked-compose-ok') {
  console.error('FORBIDDEN: DockerCli readiness probe must not rely on docker info');
  process.exit(99);
}

if (mode === 'daemon-down') {
  console.error('error during connect: This error may indicate that the docker daemon is not running.');
  process.exit(1);
}
if (mode === 'daemon-silent-fail') {
  process.exit(3);
}
if (mode === 'daemon-empty-version') {
  console.log('');
  process.exit(0);
}
if (mode === 'daemon-invalid-version') {
  console.log('<no value>');
  process.exit(0);
}
if (mode === 'daemon-timeout') {
  setTimeout(() => { console.log('29.9.2'); process.exit(0); }, 2500);
  return;
}

// Blocked Compose plugin metadata warning emitted on every real CLI call on FMS-SKD
console.error(BLOCK_MSG);

if (args[0] === 'version') {
  console.log('29.9.2');
  process.exit(0);
}
if (args[0] === 'network' && args[1] === 'inspect') {
  const netName = args[2] || '';
  const isInternal = netName.includes('db-net');
  console.log(JSON.stringify([{ Name: netName, Internal: isInternal }]));
  process.exit(0);
}
if (args[0] === 'volume' && args[1] === 'inspect') {
  console.log(JSON.stringify([{ Name: args[2] || 'vol' }]));
  process.exit(0);
}
if (args[0] === 'port') {
  if (args[1] === 'gate-system-nginx') {
    console.log('80/tcp -> 0.0.0.0:8080');
  }
  process.exit(0);
}
if (args[0] === 'ps') {
  console.log('ng-123456');
  process.exit(0);
}
if (args[0] === 'image' && args[1] === 'inspect') {
  if ((args[2] || '').includes('missing-image')) {
    console.error('Error: No such object: ' + args[2]);
    process.exit(1);
  }
  console.log(JSON.stringify([{ Id: 'sha256:aaa' }]));
  process.exit(0);
}
if (args[0] === 'inspect') {
  const target = args[args.length - 1] || '';
  if (target.includes('missing-container')) {
    console.error('Error: No such object: ' + target);
    process.exit(1);
  }
  if (target === 'gate-system-postgres') {
    console.log(JSON.stringify([{
      Id: 'pg-id-1',
      Config: { Image: 'postgres@sha256:3d0f7584ed7d04e27fa050d6683a74746608faf21f202be78460d679cc56461f', Labels: { 'com.gms.managed': 'true', 'com.gms.project': 'aplikasigatemanagementsystem' } },
      State: { Status: 'running', Health: { Status: 'healthy' } },
      Mounts: [
        { Type: 'volume', Name: 'aplikasigatemanagementsystem_pgdata', Destination: '/var/lib/postgresql/data', RW: true },
        { Type: 'bind', Source: process.env.GMS_SHIM_PG_INIT || '/tmp/init.sh', Destination: '/docker-entrypoint-initdb.d/01-init-least-privilege-roles.sh', RW: false }
      ],
      NetworkSettings: { Ports: {}, Networks: { 'aplikasigatemanagementsystem_db-net': {} } }
    }]));
    process.exit(0);
  }
  if (target.includes('backend') || target.includes('frontend') || target.includes('nginx') || target.includes('migrator')) {
    console.error('Error: No such object: ' + target);
    process.exit(1);
  }
  console.log(JSON.stringify([{ Id: 'obj-1', Config: { Labels: { 'com.gms.managed': 'true', 'com.gms.project': 'aplikasigatemanagementsystem' } } }]));
  process.exit(0);
}
console.error('Unexpected shim command: ' + args.join(' '));
process.exit(1);
'@ -Encoding UTF8

            if (Test-GmsIsWindows) {
                $shimBin = Join-Path $shimDir "docker-shim.cmd"
                Set-Content -LiteralPath $shimBin -Value "@echo off`r`nnode `"$shimJs`" `"$shimModeFile`" %*" -Encoding ASCII
            } else {
                $shimBin = Join-Path $shimDir "docker-shim"
                Set-Content -LiteralPath $shimBin -Value "#!/usr/bin/env bash`nexec node `"$shimJs`" `"$shimModeFile`" `"`$@`"" -Encoding UTF8
                & chmod +x $shimBin
            }

            Set-GmsVerifiedDockerBinary -BinaryPath $shimBin

            # 9e. Missing image & missing container inspect fail closed through real process
            $imgMissingOut = Invoke-GmsDockerCliRaw -Args @('image', 'inspect', 'missing-image:1')
            $imgMissingCode = $LASTEXITCODE
            $ctrMissingOut = Invoke-GmsDockerCliRaw -Args @('inspect', 'missing-container-xyz') -SuppressStderr
            $ctrMissingCode = $LASTEXITCODE
            Assert-TestCondition -Name "9e. [NATIVE-INSPECT] Missing image & container inspections return nonzero and preserve clean stderr/stdout" -Condition ($imgMissingCode -eq 1 -and ($imgMissingOut -match 'No such object') -and $ctrMissingCode -eq 1 -and [string]::IsNullOrWhiteSpace($ctrMissingOut)) -Detail "imgExit=$imgMissingCode ctrExit=$ctrMissingCode"

            # 9f. Daemon unavailable, silent fail, empty output, invalid output, and timeout ALL fail closed
            Set-Content -LiteralPath $shimModeFile -Value "daemon-down" -Encoding ASCII
            $dDown = Test-GmsDockerDaemonReady -DockerBinary $shimBin -TimeoutMs 5000
            Set-Content -LiteralPath $shimModeFile -Value "daemon-silent-fail" -Encoding ASCII
            $dSilent = Test-GmsDockerDaemonReady -DockerBinary $shimBin -TimeoutMs 5000
            Set-Content -LiteralPath $shimModeFile -Value "daemon-empty-version" -Encoding ASCII
            $dEmpty = Test-GmsDockerDaemonReady -DockerBinary $shimBin -TimeoutMs 5000
            Set-Content -LiteralPath $shimModeFile -Value "daemon-invalid-version" -Encoding ASCII
            $dInvalid = Test-GmsDockerDaemonReady -DockerBinary $shimBin -TimeoutMs 5000
            Set-Content -LiteralPath $shimModeFile -Value "daemon-timeout" -Encoding ASCII
            $dTimeout = Test-GmsDockerDaemonReady -DockerBinary $shimBin -TimeoutMs 350
            Assert-TestCondition -Name "9f. [DAEMON-PROBE] Test-GmsDockerDaemonReady fails closed on unreachable/silent-fail/empty/invalid/timeout" -Condition ((-not $dDown.Ready) -and (-not $dSilent.Ready) -and (-not $dEmpty.Ready) -and (-not $dInvalid.Ready) -and (-not $dTimeout.Ready) -and $dTimeout.TimedOut -and $dTimeout.ExitCode -eq 124) -Detail "down=$($dDown.Ready) silent=$($dSilent.Ready) empty=$($dEmpty.Ready) inv=$($dInvalid.Ready) to=$($dTimeout.TimedOut)"

            # 9g. Invalid Authenticode signature on docker executable is rejected fail-closed (Windows)
            if (Test-GmsIsWindows) {
                $unsignedExe = Join-Path $shimDir "docker.exe"
                Set-Content -LiteralPath $unsignedExe -Value "not-a-valid-pe-signature" -Encoding ASCII
                $sigDir = Join-Path $TempRoot "unsigned-path-test"
                New-Item -ItemType Directory -Path $sigDir -Force | Out-Null
                Copy-Item -LiteralPath $unsignedExe -Destination (Join-Path $sigDir "docker.exe") -Force
                $prevPath9g = $env:PATH
                $env:PATH = "$sigDir;$env:PATH"
                $rejectedSig9g = $false
                try {
                    [void](Select-GmsRuntimeAdapter -RuntimeMode DockerCli)
                } catch {
                    $rejectedSig9g = ($_.Exception.Message -match 'Authenticode|signature|NotSigned|UnknownError')
                } finally {
                    $env:PATH = $prevPath9g
                }
                Assert-TestCondition -Name "9g. [BINARY-SIG] Select-GmsRuntimeAdapter rejects unsigned/invalid docker.exe fail-closed on Windows" -Condition $rejectedSig9g
            } else {
                Write-Host "  [SKIP] 9g. Authenticode binary signature test skipped on non-Windows host" -ForegroundColor Yellow
            }

            # 9h. Real FMS-SKD Blocked Compose Metadata reproduction through Assert-GmsDockerCliPreflight (also proves neither docker info nor docker compose is called!)
            Set-Content -LiteralPath $shimModeFile -Value "blocked-compose-ok" -Encoding ASCII
            $dReadyOk = Test-GmsDockerDaemonReady -DockerBinary $shimBin -TimeoutMs 5000
            $shimValidEnv = @{
                NODE_ENV                = 'production'
                POSTGRES_USER           = 'postgres'
                POSTGRES_PASSWORD       = 'PgSuper_9h'
                POSTGRES_DB             = 'gms'
                GMS_APP_USER            = 'gms_app'
                GMS_APP_PASSWORD        = 'AppPass_9h'
                GMS_OWNER_USER          = 'gms_owner'
                GMS_OWNER_PASSWORD      = 'OwnerPass_9h'
                GMS_BACKUP_USER         = 'gms_backup'
                GMS_BACKUP_PASSWORD     = 'BackupPass_9h'
                JWT_ACCESS_SECRET       = 'jwt-access-secret-9h-0123456789'
                JWT_REFRESH_SECRET      = 'jwt-refresh-secret-9h-0123456789'
                BACKUP_SIGNATURE_SECRET = 'bkp-sign-secret-9h-0123456789'
                CORS_ORIGIN             = 'http://10.13.19.100:8080'
                DEFAULT_ADMIN_EMAIL     = 'admin@gms.local'
                DEFAULT_ADMIN_PASSWORD  = 'AdminPass_9h!'
                GMS_RELEASE_COMMIT_SHA  = '1a2ae06be81ce691bb6ba719158af78cdf593e31'
            }
            $shimSpecObj = Import-GmsRuntimeSpecification -SpecPath $prodSpec -WorkspaceRoot $RepoRoot -EnvMap $shimValidEnv -AllowUnresolvedOptionalVars
            $shimSpecObj['gateway']['preserveExistingNginx'] = $false
            $pgInitHostFile = Join-Path $RepoRoot "deploy\postgres\01-init-least-privilege-roles.sh"
            $shimSpecObj['resolvedVolumes']['postgres_init_roles']['source'] = $pgInitHostFile
            $shimNgConfFile = Join-Path $RepoRoot "deploy\nginx\nginx.conf"
            $shimNgHttpDir  = Join-Path $RepoRoot "deploy\nginx\conf.d"
            $shimTmpBindDir = Join-Path $TempRoot "shim-binds"
            New-Item -ItemType Directory -Path $shimTmpBindDir -Force | Out-Null
            foreach ($vk in @($shimSpecObj['resolvedVolumes'].Keys)) {
                if ($shimSpecObj['resolvedVolumes'][$vk]['type'] -eq 'bind') {
                    if ($vk -eq 'postgres_init_roles') { continue }
                    elseif ($vk -eq 'nginx_main_conf') { $shimSpecObj['resolvedVolumes'][$vk]['source'] = $shimNgConfFile }
                    elseif ($vk -eq 'nginx_http_conf') { $shimSpecObj['resolvedVolumes'][$vk]['source'] = $shimNgHttpDir }
                    else { $shimSpecObj['resolvedVolumes'][$vk]['source'] = $shimTmpBindDir }
                }
            }
            $prevPgInitEnv9h = $env:GMS_SHIM_PG_INIT
            $env:GMS_SHIM_PG_INIT = $pgInitHostFile
            try {
                $shimCtx = @{
                    Spec                 = $shimSpecObj
                    DotEnvMap            = $shimValidEnv
                    VerifiedDockerBinary = $shimBin
                }
                $pref9h = Assert-GmsDockerCliPreflight -Context $shimCtx
                Assert-TestCondition -Name "9h. [FMS-SKD-REPRO] Blocked docker-compose.exe plugin warning on real subprocess passes preflight & daemon probe without docker info or docker compose" -Condition ($dReadyOk.Ready -and $dReadyOk.ServerVersion -eq '29.9.2' -and $pref9h.PreflightOk -and ($dReadyOk.Stderr -match 'Plugin docker-compose\.exe is not valid')) -Detail "Ready=$($dReadyOk.Ready) Ver=$($dReadyOk.ServerVersion)"
            } finally {
                $env:GMS_SHIM_PG_INIT = $prevPgInitEnv9h
            }

            } else {
                Write-Host "  [SKIP] 9e-9h. Node-based Docker shim subprocess tests skipped (node not present in bare container)" -ForegroundColor Yellow
            }

            # 9i. Secret redaction across diagnostics
            if ($hasNode9) {
                $secCmdRes = Invoke-GmsNativeProcess -FilePath 'node' -ArgumentList @('-e', 'console.error("FATAL: postgresql://gms_backup:Sup3rS3cret!@postgres:5432/gms PGPASSWORD=RawPgPass99 Bearer eyJhbGci.payload.sig"); process.exit(1);', 'PGPASSWORD=ArgPass88')
            } else {
                $secCmdRes = Invoke-GmsNativeProcess -FilePath 'sh' -ArgumentList @('-c', 'echo "FATAL: postgresql://gms_backup:Sup3rS3cret!@postgres:5432/gms PGPASSWORD=RawPgPass99 Bearer eyJhbGci.payload.sig" >&2; exit 1', 'sh', 'PGPASSWORD=ArgPass88')
            }
            $safeErr9i = ConvertTo-GmsRedactedDiagnostic -Text $secCmdRes.Stderr
            Assert-TestCondition -Name "9i. [REDACTION] Diagnostics & RedactedCmd strip PGPASSWORD, DB URL passwords, and Bearer tokens" -Condition (($secCmdRes.RedactedCmd -notmatch 'ArgPass88') -and ($safeErr9i -notmatch 'Sup3rS3cret|RawPgPass99|eyJhbGci') -and ($safeErr9i -match '\*\*\*REDACTED\*\*\*'))

            # 9j. Static audit: DockerCli module & watchdog contain NO docker info probes and NO raw 2>&1 native merges
            $cliModText = Get-Content -LiteralPath (Join-Path $PSScriptRoot "runtime\Gms.Runtime.DockerCli.psm1") -Raw
            $wdText = Get-Content -LiteralPath (Join-Path $PSScriptRoot "gms-autostart-watchdog.ps1") -Raw
            Assert-TestCondition -Name "9j. [STATIC-AUDIT] DockerCli module & Watchdog have zero docker info probes and zero raw 2>&1 redirections" -Condition (
                ($cliModText -notmatch "Args\s+@\('info'\)") -and
                ($cliModText -notmatch '2>&1\s*\)\s*$') -and
                ($wdText -notmatch '\$VerifiedDockerBin\s+info\b') -and
                ($wdText -notmatch 'docker\s+info\b') -and
                ($wdText -notmatch '(?m)2>&1')
            )
            # 9k-9o. Real-process Invoke-GmsNativeProcess deadlock, concurrent stream, timeout, early-exit & stream-drain error checks
            if ($hasNode9) {
                # 9k. Large stdin (512KB) + concurrent stdout (512KB) & stderr (256KB) must NOT deadlock
                $largeStdin9k = ('A' * 524288)
                $concurrentJs9k = @'
let total = 0; let errWritten = 0;
process.stdin.on('data', (chunk) => {
  total += chunk.length;
  process.stdout.write(chunk);
  if (errWritten < 262144) {
    const e = Buffer.alloc(Math.min(chunk.length, 262144 - errWritten), 69);
    process.stderr.write(e);
    errWritten += e.length;
  }
});
process.stdin.on('end', () => { process.stdout.write('\nDONE:' + total); process.exit(0); });
'@
                $r9k = Invoke-GmsNativeProcess -FilePath 'node' -ArgumentList @('-e', $concurrentJs9k) -StandardInput $largeStdin9k -TimeoutMs 10000
                Assert-TestCondition -Name "9k. [REAL-PROC-DEADLOCK] Large 512KB stdin with concurrent 512KB stdout & 256KB stderr completes without pipe deadlock" -Condition ((-not $r9k.TimedOut) -and $r9k.ExitCode -eq 0 -and $r9k.Stdout.Length -eq (524288 + 12) -and $r9k.Stderr.Length -eq 262144 -and ($r9k.Stdout.EndsWith('DONE:524288'))) -Detail "TimedOut=$($r9k.TimedOut) Exit=$($r9k.ExitCode) OutLen=$($r9k.Stdout.Length) ErrLen=$($r9k.Stderr.Length)"

                # 9l. Large stdin stall (child never reads stdin) MUST still enforce -TimeoutMs fail-closed
                $sw9l = [System.Diagnostics.Stopwatch]::StartNew()
                $r9l = Invoke-GmsNativeProcess -FilePath 'node' -ArgumentList @('-e', 'setTimeout(() => {}, 15000);') -StandardInput ('B' * 524288) -TimeoutMs 400
                $sw9l.Stop()
                Assert-TestCondition -Name "9l. [REAL-PROC-STDIN-TIMEOUT] Unread 512KB stdin does not block TimeoutMs enforcement" -Condition ($r9l.TimedOut -and $r9l.ExitCode -eq 124 -and $sw9l.ElapsedMilliseconds -lt 4000) -Detail "TimedOut=$($r9l.TimedOut) Exit=$($r9l.ExitCode) ElapsedMs=$($sw9l.ElapsedMilliseconds)"

                # 9m. Empty StandardInput string closes EOF cleanly
                $r9m = Invoke-GmsNativeProcess -FilePath 'node' -ArgumentList @('-e', 'let n=0; process.stdin.on("data", c => n+=c.length); process.stdin.on("end", () => console.log("LEN:"+n));') -StandardInput '' -TimeoutMs 5000
                Assert-TestCondition -Name "9m. [REAL-PROC-EMPTY-STDIN] Empty StandardInput string closes child stdin EOF cleanly" -Condition ($r9m.ExitCode -eq 0 -and (-not $r9m.TimedOut) -and ($r9m.Stdout.Trim() -eq 'LEN:0'))

                # 9n. Child exits cleanly without reading full 512KB stdin -> preserves stdout/ExitCode and records StdinError cleanly when not strict
                $r9n = Invoke-GmsNativeProcess -FilePath 'node' -ArgumentList @('-e', 'console.log("EARLY_OK"); process.exit(0);') -StandardInput ('C' * 524288) -TimeoutMs 5000
                Assert-TestCondition -Name "9n. [REAL-PROC-EARLY-EXIT] Non-strict child exiting before reading full 512KB stdin preserves ExitCode=0 and records StdinError" -Condition ($r9n.ExitCode -eq 0 -and (-not $r9n.TimedOut) -and ($r9n.Stdout.Trim() -eq 'EARLY_OK') -and (-not [string]::IsNullOrWhiteSpace($r9n.StdinError)))

                # 9p. SQL/Migration/Restore strict mode: partial/unconsumed stdin MUST fail closed with IOException even if child returns ExitCode=0
                $threw9p = $false
                $err9p = ''
                try {
                    [void](Invoke-GmsNativeProcess -FilePath 'node' -ArgumentList @('-e', 'process.stdin.once("data", () => { console.log("PARTIAL"); process.exit(0); });') -StandardInput ('SELECT 1;' * 30000) -TimeoutMs 5000 -RequireCompleteStandardInput)
                } catch {
                    $threw9p = ($_.Exception -is [System.IO.IOException]) -or ($_.Exception.Message -match 'incomplete StandardInput')
                    $err9p = $_.Exception.Message
                }
                Assert-TestCondition -Name "9p. [SQL-STDIN-STRICT] Partial/unconsumed StandardInput under -RequireCompleteStandardInput fails closed with IOException" -Condition $threw9p -Detail $err9p

                # 9o. Fail-closed stream read failure when child leaves open pipe handle past StreamDrainTimeoutMs
                $grandchildPidFile = Join-Path $TempRoot "grandchild_9o.pid"
                $spawnHoldJs9o = "const fs=require('fs'), {spawn}=require('child_process'); const c=spawn(process.execPath, ['-e','setTimeout(()=>{}, 8000);'], {detached:true, stdio:['ignore','inherit','ignore']}); fs.writeFileSync(process.argv[1], String(c.pid)); c.unref(); process.exit(0);"
                $threw9o = $false
                $errMsg9o = ''
                try {
                    [void](Invoke-GmsNativeProcess -FilePath 'node' -ArgumentList @('-e', $spawnHoldJs9o, $grandchildPidFile) -TimeoutMs 5000 -StreamDrainTimeoutMs 250)
                } catch {
                    $threw9o = ($_ -is [System.Management.Automation.ErrorRecord] -and $_.Exception -is [System.IO.IOException]) -or ($_.Exception.Message -match 'stream read failure|timed out waiting for EOF')
                    $errMsg9o = $_.Exception.Message
                } finally {
                    if (Test-Path -LiteralPath $grandchildPidFile) {
                        $gcPidStr = (Get-Content -LiteralPath $grandchildPidFile -Raw -ErrorAction SilentlyContinue | Out-String).Trim()
                        if ($gcPidStr -match '^\d+$') {
                            try { Stop-Process -Id ([int]$gcPidStr) -Force -ErrorAction SilentlyContinue } catch {}
                        }
                    }
                }
                Assert-TestCondition -Name "9o. [REAL-PROC-STREAM-FAIL] Stream drain timeout/fault fails closed with IOException instead of silent truncation" -Condition $threw9o -Detail $errMsg9o
            } else {
                # Bare Linux container fallback using sh & cat/dd for real process verification
                $largeStdin9k = ('A' * 262144)
                $r9kSh = Invoke-GmsNativeProcess -FilePath 'sh' -ArgumentList @('-c', 'cat; printf "DONE\n"') -StandardInput $largeStdin9k -TimeoutMs 10000
                Assert-TestCondition -Name "9k. [REAL-PROC-DEADLOCK-SH] Large 256KB stdin through sh cat completes without pipe deadlock" -Condition ((-not $r9kSh.TimedOut) -and $r9kSh.ExitCode -eq 0 -and $r9kSh.Stdout.Length -ge 262148)
                $r9lSh = Invoke-GmsNativeProcess -FilePath 'sh' -ArgumentList @('-c', 'sleep 10') -StandardInput $largeStdin9k -TimeoutMs 350
                Assert-TestCondition -Name "9l. [REAL-PROC-STDIN-TIMEOUT-SH] Unread stdin does not block TimeoutMs enforcement on Linux sh" -Condition ($r9lSh.TimedOut -and $r9lSh.ExitCode -eq 124)
            }

            # 9q. Static SQL caller contract: every -StandardInput caller in deploy-with-rollback & gms-production-restore enforces -RequireCompleteStandardInput
            $deployLines9q = Get-Content -LiteralPath (Join-Path $PSScriptRoot "deploy-with-rollback.ps1")
            $restoreLines9q = Get-Content -LiteralPath (Join-Path $PSScriptRoot "gms-production-restore.ps1")
            $missingStrictSqlCallers = @()
            foreach ($pair9q in @(@{Name='deploy-with-rollback.ps1'; Lines=$deployLines9q}, @{Name='gms-production-restore.ps1'; Lines=$restoreLines9q})) {
                foreach ($ln9q in $pair9q.Lines) {
                    if ($ln9q -match 'Invoke-GmsNativeProcess' -and $ln9q -match '-StandardInput') {
                        if ($ln9q -notmatch '-RequireCompleteStandardInput') {
                            $missingStrictSqlCallers += "$($pair9q.Name): $ln9q"
                        }
                    }
                }
            }
            Assert-TestCondition -Name "9q. [SQL-STDIN-CONTRACT] All SQL/migration/restore -StandardInput callers enforce -RequireCompleteStandardInput" -Condition ($missingStrictSqlCallers.Count -eq 0) -Detail ($missingStrictSqlCallers -join '; ')
        } finally {
            Set-GmsVerifiedDockerBinary -BinaryPath 'docker'
        }
    } finally {
        $ErrorActionPreference = $savedEap9
    }

    Write-Host "`nSummary: Passed=$($script:PassCount), Failed=$($script:FailCount)" -ForegroundColor Cyan
    if ($script:FailCount -gt 0) {
        exit 1
    }
    exit 0
} finally {
    $env:PATH = $oldTestPath
    Remove-Item -LiteralPath $TempRoot -Recurse -Force -ErrorAction SilentlyContinue
}
