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
    [ValidateSet("Deploy", "Rollback", "Preflight", "Plan", "Recover")]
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
    throw "CRITICAL SECURITY VIOLATION: -AllowRecoveryAuthBootstrap is strictly prohibited during -Action Deploy. It is permitted only for authorized -Action Recover / -Action Rollback."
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

# MANDATORY independent release integrity & attestation gate BEFORE importing unverified runtime modules (P0-08 / FIX B)
$defaultChecksums = if ($ChecksumsPath) { $ChecksumsPath } else { Join-Path $WorkspaceRoot "artifacts\release-proof\RELEASE_CHECKSUMS.sha256" }
$defaultProvJson = if ($ProvenanceManifestPath) { $ProvenanceManifestPath } else { Join-Path $WorkspaceRoot "artifacts\release-proof\release_manifest_provenance.json" }
if ($Action -eq "Deploy" -or $VerifyReleaseChecksums) {
    $verifierScript = Join-Path $PSScriptRoot "verify-release-integrity.ps1"
    if (-not [System.IO.File]::Exists($verifierScript)) {
        throw "CRITICAL INTEGRITY FAILURE (P0-08): Independent release verifier missing at '$verifierScript'."
    }
    $verifySha = if ($TargetReleaseTag) { $TargetReleaseTag } else { "" }
    if (-not ($verifySha -match '^[a-fA-F0-9]{40}$')) {
        throw "CRITICAL INTEGRITY FAILURE (P0-08): Production Deploy/-VerifyReleaseChecksums requires full 40-character -TargetReleaseTag SHA."
    }
    $verifyParams = @{
        TargetReleaseSha       = $verifySha
        WorkspaceRoot          = $WorkspaceRoot
        ChecksumsPath          = $defaultChecksums
        ProvenanceManifestPath = $defaultProvJson
        RuntimeSpecPath        = $EffectiveSpec
    }
    if ($Action -eq "Deploy") {
        $verifyParams['RequireManifest'] = $true
        $verifyParams['VerifyAttestation'] = $true
    }
    if ($TargetManifestPath) { $verifyParams['ReleaseManifestPath'] = $TargetManifestPath }
    if ($BackendDigest) { $verifyParams['BackendDigest'] = $BackendDigest }
    if ($FrontendDigest) { $verifyParams['FrontendDigest'] = $FrontendDigest }
    if ($MigratorDigest) { $verifyParams['MigratorDigest'] = $MigratorDigest }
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

Write-Host "==============================================================================" -ForegroundColor Cyan
Write-Host "GMS Deployment Entry Point (Action=$Action, RuntimeMode=$RuntimeMode)" -ForegroundColor Cyan
Write-Host "Spec:      $EffectiveSpec" -ForegroundColor Gray
Write-Host "StateRoot: $EffectiveStateRoot" -ForegroundColor Gray
Write-Host "Project:   $ProjectName" -ForegroundColor Gray
Write-Host "==============================================================================" -ForegroundColor Cyan

# Fail-closed explicit runtime adapter verification & bind exact Docker CLI path (P0-08)
$selected = Select-GmsRuntimeAdapter -RuntimeMode $RuntimeMode
if ($RuntimeMode -eq "DockerCli" -and $selected.DockerBinary) {
    Set-GmsVerifiedDockerBinary -BinaryPath ([string]$selected.DockerBinary)
}
Write-Host "[GMS Entry] Verified explicit runtime adapter: $($selected.Mode) ($($selected.DockerBinary))" -ForegroundColor Green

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

switch ($Action) {
    "Preflight" {
        $deployParams['PreflightOnly'] = $true
    }
    "Plan" {
        $deployParams['PlanOnly'] = $true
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
