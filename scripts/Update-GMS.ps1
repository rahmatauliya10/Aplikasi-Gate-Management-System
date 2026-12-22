# ==============================================================================
# GMS Production Unified Update, Preflight, Rollback & Recovery Entry Point
# ==============================================================================
# Designed for Windows Smart App Control compatibility (Rancher Desktop 1.25.0,
# signed `docker.exe` via `DockerCli` adapter, zero blocked binaries) as well
# as Linux / standard `Compose` environments.
#
# Security & Recovery Guarantees (P0-01 .. P0-09):
# - Explicit runtime mode only (-RuntimeMode DockerCli | Compose); zero fallback
# - Enforces Windows Authenticode signature verification on docker.exe
# - Runs independent pre-deploy release checksum/provenance verifier (P0-08)
# - Direct in-process script invocation without -ExecutionPolicy Bypass
# - Monotonic sticky migrationStarted recovery state machine (P0-04)
# - Consistent stateRoot separation across release checkouts (P0-06)
# ==============================================================================

param(
    [Parameter(Mandatory = $false)]
    [ValidateSet("Deploy", "Prepare", "Commit", "Resume", "Status", "Rollback", "Preflight", "Plan", "Recover")]
    [string]$Action = "Preflight",

    [Parameter(Mandatory = $false)]
    [ValidateSet("DockerCli", "Compose")]
    [string]$RuntimeMode = "DockerCli",

    [Parameter(Mandatory = $false)]
    [string]$RuntimeSpecPath = "",

    [Parameter(Mandatory = $false)]
    [string]$ComposeFile = "docker-compose.prod.yml",

    [Parameter(Mandatory = $false)]
    [string]$EnvFilePath = "",

    [Parameter(Mandatory = $false)]
    [string]$ProjectName = "aplikasigatemanagementsystem",

    [Parameter(Mandatory = $false)]
    [string]$TargetReleaseTag = "",

    [Parameter(Mandatory = $false)]
    [string]$PreviousReleaseTag = "stable",

    [Parameter(Mandatory = $false)]
    [string]$BackendDigest = "",

    [Parameter(Mandatory = $false)]
    [string]$FrontendDigest = "",

    [Parameter(Mandatory = $false)]
    [string]$MigratorDigest = "",

    [Parameter(Mandatory = $false)]
    [string]$PreviousBackendDigest = "",

    [Parameter(Mandatory = $false)]
    [string]$PreviousFrontendDigest = "",

    [Parameter(Mandatory = $false)]
    [string]$PreviousMigratorDigest = "",

    [Parameter(Mandatory = $false)]
    [string]$TargetManifestPath = "",

    [Parameter(Mandatory = $false)]
    [string]$PreviousReleaseManifestPath = "",

    [Parameter(Mandatory = $false)]
    [string]$RollbackManifestPath = "",

    [Parameter(Mandatory = $false)]
    [string]$ExpectedInstallationUuid = "",

    [Parameter(Mandatory = $false)]
    [string]$StateRoot = "",

    [Parameter(Mandatory = $false)]
    [string]$ChecksumsPath = "",

    [Parameter(Mandatory = $false)]
    [string]$ProvenanceManifestPath = "",

    [Parameter(Mandatory = $false)]
    [string]$ExpectedRuntimeSpecSha256 = "",

    [Parameter(Mandatory = $false)]
    [string]$AttestationEvidenceDir = "",

    [Parameter(Mandatory = $false)]
    [switch]$VerifyReleaseChecksums,

    [Parameter(Mandatory = $false)]
    [switch]$NoSchemaChangeVerified,

    [Parameter(Mandatory = $false)]
    [switch]$AllowCreateMissingPostgres,

    [Parameter(Mandatory = $false)]
    [switch]$SkipBinarySignatureCheck,

    [Parameter(Mandatory = $false)]
    [switch]$AllowRecoveryAuthBootstrap,

    [Parameter(Mandatory = $false)]
    [string]$SmokeAccessToken = "",

    [Parameter(Mandatory = $false)]
    [string]$SmokeOperatorUser = "",

    [Parameter(Mandatory = $false)]
    [string]$SmokeOperatorPassword = "",

    [Parameter(Mandatory = $false)]
    [int]$MigrationTimeoutSeconds = 600,

    [Parameter(Mandatory = $false)]
    [string]$RehearsalPostgresImage = "postgres@sha256:d8b7ec839863b06e7767043b78fe457abac4a467d515669f33db72fa6a232f0d",

    [Parameter(Mandatory = $false)]
    [string]$ReadinessReportPath = "",

    [Parameter(Mandatory = $false)]
    [switch]$SkipIsolatedRehearsal,

    [Parameter(Mandatory = $false)]
    [switch]$NoPullImages,

    [Parameter(Mandatory = $false)]
    [switch]$RequireDigest = $true
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$WorkspaceRoot = (Resolve-Path "$PSScriptRoot\..").Path
$isWindowsHost = ([System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT)
if ($SkipBinarySignatureCheck -and $isWindowsHost) {
    throw "CRITICAL SECURITY VIOLATION (P0-08): -SkipBinarySignatureCheck is strictly prohibited in Update-GMS.ps1 on Windows hosts."
}
if ($AllowRecoveryAuthBootstrap -and $Action -eq "Deploy") {
    throw "CRITICAL SECURITY VIOLATION: -AllowRecoveryAuthBootstrap is strictly prohibited during -Action Deploy. It is permitted only for authorized -Action Recover / -Action Rollback (or isolated Commit/Resume bootstrap with explicit smoke credentials)."
}

$EffectiveSpec = if (-not [string]::IsNullOrWhiteSpace($RuntimeSpecPath)) {
    [System.IO.Path]::GetFullPath($RuntimeSpecPath)
} else {
    Join-Path $WorkspaceRoot "deploy\runtime\gms-production.runtime.json"
}

$EffectiveEnvFile = if (-not [string]::IsNullOrWhiteSpace($EnvFilePath)) {
    [System.IO.Path]::GetFullPath($EnvFilePath)
} else {
    Join-Path $WorkspaceRoot "backend\.env"
}

if ($SkipIsolatedRehearsal) {
    [bool]$isStrictProdRehearsalBlock = ($EffectiveSpec -like "*gms-production.runtime.json") -or ($ProjectName -eq "aplikasigatemanagementsystem") -or ($env:GMS_ISOLATED_DRILL_ENVIRONMENT -ne "TRUE")
    if ($isStrictProdRehearsalBlock) {
        throw "CRITICAL GOVERNANCE VIOLATION: -SkipIsolatedRehearsal is strictly prohibited on production targets and requires a verified isolated drill environment."
    }
}

$specPreviewEarly = $null
if (Test-Path -LiteralPath $EffectiveSpec -PathType Leaf) {
    try { $specPreviewEarly = Get-Content -LiteralPath $EffectiveSpec -Raw -Encoding UTF8 | ConvertFrom-Json } catch {}
}
$EarlyStateRoot = if (-not [string]::IsNullOrWhiteSpace($StateRoot)) {
    [System.IO.Path]::GetFullPath($StateRoot)
} elseif ($specPreviewEarly -and $specPreviewEarly.PSObject.Properties['stateRoot'] -and -not [string]::IsNullOrWhiteSpace([string]$specPreviewEarly.stateRoot)) {
    [System.IO.Path]::GetFullPath([string]$specPreviewEarly.stateRoot)
} else {
    $WorkspaceRoot
}

# MANDATORY independent release integrity & attestation gate BEFORE importing unverified runtime modules (P0-08 / FIX B)
$defaultChecksums = if ($ChecksumsPath) { $ChecksumsPath } else { Join-Path $WorkspaceRoot "artifacts\release-proof\RELEASE_CHECKSUMS.sha256" }
$defaultProvJson = if ($ProvenanceManifestPath) { $ProvenanceManifestPath } else { Join-Path $WorkspaceRoot "artifacts\release-proof\release_manifest_provenance.json" }
if ($Action -in @("Deploy", "Prepare", "Commit", "Resume") -or $VerifyReleaseChecksums) {
    $verifierScript = Join-Path $PSScriptRoot "verify-release-integrity.ps1"
    if (-not [System.IO.File]::Exists($verifierScript)) {
        throw "CRITICAL INTEGRITY FAILURE (P0-08): Independent release verifier missing at '$verifierScript'."
    }
    $verifySha = if ($TargetReleaseTag) { $TargetReleaseTag } else { "" }
    $verifyBeDig = $BackendDigest
    $verifyFeDig = $FrontendDigest
    $verifyMigDig = $MigratorDigest
    if ($Action -eq "Resume") {
        $earlyLedgerPath = Join-Path $EarlyStateRoot "maintenance\runtime-ledger.json"
        if (-not [System.IO.File]::Exists($earlyLedgerPath)) {
            throw "CRITICAL RESUME HARD STOP: No runtime-ledger.json found at '$earlyLedgerPath'."
        }
        $earlyLedger = Get-Content -LiteralPath $earlyLedgerPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $ledTargetSha = if ($earlyLedger.PSObject.Properties['targetReleaseTag']) { [string]$earlyLedger.targetReleaseTag } else { "" }
        if ([string]::IsNullOrWhiteSpace($verifySha)) {
            $verifySha = $ledTargetSha
        } elseif (-not [string]::IsNullOrWhiteSpace($ledTargetSha) -and $verifySha.ToLowerInvariant() -ne $ledTargetSha.ToLowerInvariant()) {
            throw "CRITICAL RESUME HARD STOP: Requested -TargetReleaseTag '$verifySha' mismatches runtime-ledger targetReleaseTag '$ledTargetSha'."
        }
        $ledSpecShaEarly = if ($earlyLedger.PSObject.Properties['runtimeSpecSha256']) { [string]$earlyLedger.runtimeSpecSha256 } else { "" }
        if (-not [string]::IsNullOrWhiteSpace($ExpectedRuntimeSpecSha256) -and -not [string]::IsNullOrWhiteSpace($ledSpecShaEarly) -and $ExpectedRuntimeSpecSha256.ToLowerInvariant() -ne $ledSpecShaEarly.ToLowerInvariant()) {
            throw "CRITICAL RESUME HARD STOP: -ExpectedRuntimeSpecSha256 '$ExpectedRuntimeSpecSha256' mismatches runtime-ledger runtimeSpecSha256 '$ledSpecShaEarly'."
        } elseif ([string]::IsNullOrWhiteSpace($ExpectedRuntimeSpecSha256) -and -not [string]::IsNullOrWhiteSpace($ledSpecShaEarly)) {
            $ExpectedRuntimeSpecSha256 = $ledSpecShaEarly
        }
        if ($earlyLedger.PSObject.Properties['targetDigests'] -and $earlyLedger.targetDigests) {
            if ([string]::IsNullOrWhiteSpace($verifyBeDig) -and $earlyLedger.targetDigests.PSObject.Properties['backend']) { $verifyBeDig = [string]$earlyLedger.targetDigests.backend }
            if ([string]::IsNullOrWhiteSpace($verifyFeDig) -and $earlyLedger.targetDigests.PSObject.Properties['frontend']) { $verifyFeDig = [string]$earlyLedger.targetDigests.frontend }
            if ([string]::IsNullOrWhiteSpace($verifyMigDig) -and $earlyLedger.targetDigests.PSObject.Properties['migrator']) { $verifyMigDig = [string]$earlyLedger.targetDigests.migrator }
        }
    }
    if (-not ($verifySha -match '^[a-fA-F0-9]{40}$')) {
        throw "CRITICAL INTEGRITY FAILURE (P0-08): Production $Action/-VerifyReleaseChecksums requires full 40-character -TargetReleaseTag SHA."
    }
    $verifyParams = @{
        TargetReleaseSha       = $verifySha
        WorkspaceRoot          = $WorkspaceRoot
        ChecksumsPath          = $defaultChecksums
        ProvenanceManifestPath = $defaultProvJson
        RuntimeSpecPath        = $EffectiveSpec
    }
    if ($Action -in @("Deploy", "Prepare", "Commit", "Resume")) {
        $verifyParams['RequireManifest'] = $true
        $verifyParams['VerifyAttestation'] = $true
    }
    if ($TargetManifestPath) { $verifyParams['ReleaseManifestPath'] = $TargetManifestPath }
    if ($verifyBeDig) { $verifyParams['BackendDigest'] = $verifyBeDig }
    if ($verifyFeDig) { $verifyParams['FrontendDigest'] = $verifyFeDig }
    if ($verifyMigDig) { $verifyParams['MigratorDigest'] = $verifyMigDig }
    if ($ExpectedRuntimeSpecSha256) { $verifyParams['ExpectedRuntimeSpecSha256'] = $ExpectedRuntimeSpecSha256 }
    if ($AttestationEvidenceDir) { $verifyParams['AttestationEvidenceDir'] = $AttestationEvidenceDir }
    & $verifierScript @verifyParams
    if ($LASTEXITCODE -ne 0) {
        throw "Independent release integrity verification failed (Exit=$LASTEXITCODE)."
    }
}

$CommonModule = Join-Path $PSScriptRoot "runtime\Gms.Runtime.Common.psm1"
$CliModule = Join-Path $PSScriptRoot "runtime\Gms.Runtime.DockerCli.psm1"
Import-Module $CommonModule -Force -DisableNameChecking
Import-Module $CliModule -Force -DisableNameChecking

# Pre-read spec stateRoot when -StateRoot is not explicitly overridden (P0-06)
$specPreviewObj = $null
if (Test-Path -LiteralPath $EffectiveSpec -PathType Leaf) {
    $specPreviewObj = Get-Content -LiteralPath $EffectiveSpec -Raw -Encoding UTF8 | ConvertFrom-Json
}
$EffectiveStateRoot = if (-not [string]::IsNullOrWhiteSpace($StateRoot)) {
    [System.IO.Path]::GetFullPath($StateRoot)
} elseif ($specPreviewObj -and $specPreviewObj.PSObject.Properties['stateRoot'] -and -not [string]::IsNullOrWhiteSpace([string]$specPreviewObj.stateRoot)) {
    [System.IO.Path]::GetFullPath([string]$specPreviewObj.stateRoot)
} else {
    $WorkspaceRoot
}

if ($Action -ne 'Status') {
    Write-Host "==============================================================================" -ForegroundColor Cyan
    Write-Host "GMS Deployment Entry Point (Action=$Action, RuntimeMode=$RuntimeMode)" -ForegroundColor Cyan
    Write-Host "Spec:      $EffectiveSpec" -ForegroundColor Gray
    Write-Host "StateRoot: $EffectiveStateRoot" -ForegroundColor Gray
    Write-Host "Project:   $ProjectName" -ForegroundColor Gray
    Write-Host "==============================================================================" -ForegroundColor Cyan
}

# Fail-closed explicit runtime adapter verification & bind exact Docker CLI path (P0-08)
$selected = Select-GmsRuntimeAdapter -RuntimeMode $RuntimeMode
if ($RuntimeMode -eq "DockerCli" -and $selected.DockerBinary) {
    Set-GmsVerifiedDockerBinary -BinaryPath ([string]$selected.DockerBinary)
}
if ($Action -ne 'Status') {
    Write-Host "[GMS Entry] Verified explicit runtime adapter: $($selected.Mode) ($($selected.DockerBinary))" -ForegroundColor Green
}

$dotEnv = Read-GmsDotEnv -EnvFilePath $EffectiveEnvFile
$allowUnresolved = ($Action -in @('Preflight', 'Plan') -and $RuntimeMode -eq 'Compose')
$validatedSpec = Import-GmsRuntimeSpecification -SpecPath $EffectiveSpec -WorkspaceRoot $EffectiveStateRoot -EnvMap $dotEnv -AllowUnresolvedOptionalVars:$allowUnresolved
if ($validatedSpec['projectName'] -ne $ProjectName) {
    throw "CRITICAL CONFIG MISMATCH: Runtime spec projectName '$($validatedSpec['projectName'])' does not match -ProjectName '$ProjectName'."
}

$DeployScript = Join-Path $PSScriptRoot "deploy-with-rollback.ps1"

$deployParams = @{
    RuntimeMode      = $RuntimeMode
    RuntimeSpecPath  = $EffectiveSpec
    ComposeFile      = $ComposeFile
    EnvFilePath      = $EffectiveEnvFile
    ProjectName      = $ProjectName
    StateRoot        = $EffectiveStateRoot
    PreviousReleaseTag = $PreviousReleaseTag
    RequireDigest    = [bool]$RequireDigest
}
if ($TargetReleaseTag) { $deployParams['TargetReleaseTag'] = $TargetReleaseTag }
if ($BackendDigest) { $deployParams['BackendDigest'] = $BackendDigest }
if ($FrontendDigest) { $deployParams['FrontendDigest'] = $FrontendDigest }
if ($MigratorDigest) { $deployParams['MigratorDigest'] = $MigratorDigest }
if ($PreviousBackendDigest) { $deployParams['PreviousBackendDigest'] = $PreviousBackendDigest }
if ($PreviousFrontendDigest) { $deployParams['PreviousFrontendDigest'] = $PreviousFrontendDigest }
if ($PreviousMigratorDigest) { $deployParams['PreviousMigratorDigest'] = $PreviousMigratorDigest }
if ($TargetManifestPath) { $deployParams['TargetManifestPath'] = $TargetManifestPath }
if ($PreviousReleaseManifestPath) { $deployParams['PreviousReleaseManifestPath'] = $PreviousReleaseManifestPath }
if ($RollbackManifestPath) { $deployParams['RollbackManifestPath'] = $RollbackManifestPath }
if ($ExpectedInstallationUuid) { $deployParams['ExpectedInstallationUuid'] = $ExpectedInstallationUuid }
if ($AllowCreateMissingPostgres) { $deployParams['AllowCreateMissingPostgres'] = $true }
if ($NoSchemaChangeVerified) { $deployParams['NoSchemaChangeVerified'] = $true }
if ($AllowRecoveryAuthBootstrap) { $deployParams['AllowRecoveryAuthBootstrap'] = $true }
if (-not [string]::IsNullOrWhiteSpace($SmokeAccessToken)) { $deployParams['SmokeAccessToken'] = $SmokeAccessToken }
if (-not [string]::IsNullOrWhiteSpace($SmokeOperatorUser)) { $deployParams['SmokeOperatorUser'] = $SmokeOperatorUser }
if (-not [string]::IsNullOrWhiteSpace($SmokeOperatorPassword)) { $deployParams['SmokeOperatorPassword'] = $SmokeOperatorPassword }
$deployParams['MigrationTimeoutSeconds'] = $MigrationTimeoutSeconds
if (-not [string]::IsNullOrWhiteSpace($RehearsalPostgresImage)) { $deployParams['RehearsalPostgresImage'] = $RehearsalPostgresImage }
if (-not [string]::IsNullOrWhiteSpace($ReadinessReportPath)) { $deployParams['ReadinessReportPath'] = $ReadinessReportPath }
if ($SkipIsolatedRehearsal) { $deployParams['SkipIsolatedRehearsal'] = $true }
if ($NoPullImages) { $deployParams['NoPullImages'] = $true }

switch ($Action) {
    "Preflight" {
        $deployParams['PreflightOnly'] = $true
    }
    "Plan" {
        $deployParams['PlanOnly'] = $true
    }
    "Status" {
        $deployParams['StatusOnly'] = $true
    }
    "Prepare" {
        if ([string]::IsNullOrWhiteSpace($TargetReleaseTag)) {
            throw "-TargetReleaseTag (40-character commit SHA) is required for -Action Prepare."
        }
        $deployParams['PrepareOnly'] = $true
    }
    "Commit" {
        if ([string]::IsNullOrWhiteSpace($TargetReleaseTag)) {
            throw "-TargetReleaseTag (40-character commit SHA) is required for -Action Commit."
        }
        $deployParams['CommitPrepared'] = $true
    }
    "Resume" {
        $deployParams['ResumeDeployment'] = $true
        $deployParams['RecoverInterrupted'] = $true
    }
    "Deploy" {
        if ([string]::IsNullOrWhiteSpace($TargetReleaseTag)) {
            throw "-TargetReleaseTag (40-character commit SHA) is required for -Action Deploy."
        }
    }
    "Rollback" {
        $rbLedger = Get-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot
        if ($rbLedger -and ($rbLedger.phase -notin @('COMPLETED', 'ROLLBACK_COMPLETED', ''))) {
            $opPrevTag = if ($PSBoundParameters.ContainsKey('PreviousReleaseTag')) { $PreviousReleaseTag } else { '' }
            $boundRb = Assert-GmsRecoveryLedgerBinding `
                -Ledger $rbLedger `
                -RuntimeSpecPath $EffectiveSpec `
                -OperatorPreviousReleaseTag $opPrevTag `
                -OperatorPreviousBackendDigest $PreviousBackendDigest `
                -OperatorPreviousFrontendDigest $PreviousFrontendDigest `
                -OperatorPreviousMigratorDigest $PreviousMigratorDigest `
                -OperatorRollbackManifestPath $RollbackManifestPath `
                -OperatorExpectedInstallationUuid $ExpectedInstallationUuid
            $deployParams['PreviousReleaseTag'] = $boundRb.PreviousReleaseSha
            $deployParams['PreviousBackendDigest'] = $boundRb.PreviousBackendDigest
            $deployParams['PreviousFrontendDigest'] = $boundRb.PreviousFrontendDigest
            $deployParams['PreviousMigratorDigest'] = $boundRb.PreviousMigratorDigest
            if ($boundRb.RollbackManifestPath) { $deployParams['RollbackManifestPath'] = $boundRb.RollbackManifestPath }
            if ($boundRb.DbInstallationUuid) { $deployParams['ExpectedInstallationUuid'] = $boundRb.DbInstallationUuid }
        }
        $deployParams['RollbackOnly'] = $true
    }
    "Recover" {
        $ledger = Get-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot
        if (-not $ledger) {
            $freezeState = Test-GmsActiveOperationFreeze -WorkspaceRoot $EffectiveStateRoot
            if ($freezeState.Frozen) {
                throw "CRITICAL RECOVERY HARD STOP (P0-04): Maintenance/lock markers active ($($freezeState.Reasons -join '; ')) with no runtime-ledger.json. Manual verification or explicit -Action Rollback required; writers remain frozen."
            }
            Write-Host "[GMS Recovery] No interrupted runtime ledger present in '$EffectiveStateRoot\maintenance'. Checking watchdog readiness..." -ForegroundColor Yellow
            $wdScript = Join-Path $PSScriptRoot "gms-autostart-watchdog.ps1"
            & $wdScript -RuntimeMode $RuntimeMode -RuntimeSpecPath $EffectiveSpec -EnvFilePath $EffectiveEnvFile -ProjectName $ProjectName -StateRoot $EffectiveStateRoot
            exit $LASTEXITCODE
        }

        Write-Host "[GMS Recovery] Found runtime ledger: OperationId=$($ledger.operationId) Operation=$($ledger.operation) Phase=$($ledger.phase) MutationStarted=$($ledger.mutationStarted) MigrationStarted=$($ledger.migrationStarted)" -ForegroundColor Yellow
        if ($ledger.phase -in @('COMPLETED', 'ROLLBACK_COMPLETED')) {
            Write-Host "[GMS Recovery] Last operation already completed ($($ledger.phase)). No recovery needed." -ForegroundColor Green
            exit 0
        }

        $opPrevTag = if ($PSBoundParameters.ContainsKey('PreviousReleaseTag')) { $PreviousReleaseTag } else { '' }
        $bound = Assert-GmsRecoveryLedgerBinding `
            -Ledger $ledger `
            -RuntimeSpecPath $EffectiveSpec `
            -OperatorPreviousReleaseTag $opPrevTag `
            -OperatorPreviousBackendDigest $PreviousBackendDigest `
            -OperatorPreviousFrontendDigest $PreviousFrontendDigest `
            -OperatorPreviousMigratorDigest $PreviousMigratorDigest `
            -OperatorRollbackManifestPath $RollbackManifestPath `
            -OperatorExpectedInstallationUuid $ExpectedInstallationUuid

        if ($bound.MigrationStarted) {
            $deployParams['RollbackManifestPath'] = $bound.RollbackManifestPath
            $deployParams['PreviousBackendDigest'] = $bound.PreviousBackendDigest
            $deployParams['PreviousFrontendDigest'] = $bound.PreviousFrontendDigest
            $deployParams['PreviousMigratorDigest'] = $bound.PreviousMigratorDigest
            if ($bound.DbInstallationUuid) { $deployParams['ExpectedInstallationUuid'] = $bound.DbInstallationUuid }
            $deployParams['PreviousReleaseTag'] = $bound.PreviousReleaseSha
            $deployParams['RollbackOnly'] = $true
            $deployParams['RecoverInterrupted'] = $true
        } elseif (-not $bound.MutationStarted) {
            # Pre-mutation interruption: no container/DB change started; confirm preflight and exit cleanly without destructive rollback
            Write-Host "[GMS Recovery] Pre-mutation interruption verified (mutationStarted=false, migrationStarted=false). Validating stack state without destructive rollback..." -ForegroundColor Green
            $deployParams['PreflightOnly'] = $true
        } else {
            # Pre-migration mutation occurred (e.g., writers stopped before migrationStarted): enforce explicit schema-compatible rollback
            $deployParams['PreviousBackendDigest'] = $bound.PreviousBackendDigest
            $deployParams['PreviousFrontendDigest'] = $bound.PreviousFrontendDigest
            $deployParams['PreviousMigratorDigest'] = $bound.PreviousMigratorDigest
            if ($bound.DbInstallationUuid) { $deployParams['ExpectedInstallationUuid'] = $bound.DbInstallationUuid }
            $deployParams['PreviousReleaseTag'] = $bound.PreviousReleaseSha
            $deployParams['RollbackOnly'] = $true
            $deployParams['NoSchemaChangeVerified'] = $true
            $deployParams['RecoverInterrupted'] = $true
        }
    }
}

& $DeployScript @deployParams
exit $LASTEXITCODE
