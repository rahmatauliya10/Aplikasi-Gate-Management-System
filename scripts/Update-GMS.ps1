# ==============================================================================
# GMS Production Unified Update, Preflight, Rollback & Recovery Entry Point
# ==============================================================================
# Designed for Windows Smart App Control compatibility (Rancher Desktop 1.25.0,
# signed `docker.exe` via `DockerCli` adapter, zero blocked binaries) as well
# as Linux / standard `Compose` environments.
#
# Explicit runtime mode only (-RuntimeMode DockerCli | Compose); NEVER
# silently falls back from Compose to DockerCli.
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
    [string]$StateRoot = "",

    [Parameter(Mandatory = $false)]
    [switch]$NoSchemaChangeVerified,

    [Parameter(Mandatory = $false)]
    [switch]$AllowCreateMissingPostgres,

    [Parameter(Mandatory = $false)]
    [switch]$SkipBinarySignatureCheck,

    [Parameter(Mandatory = $false)]
    [switch]$RequireDigest = $true
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$WorkspaceRoot = (Resolve-Path "$PSScriptRoot\..").Path
$CommonModule = Join-Path $PSScriptRoot "runtime\Gms.Runtime.Common.psm1"
Import-Module $CommonModule -Force -DisableNameChecking

$EffectiveStateRoot = if (-not [string]::IsNullOrWhiteSpace($StateRoot)) {
    [System.IO.Path]::GetFullPath($StateRoot)
} else {
    $WorkspaceRoot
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

Write-Host "==============================================================================" -ForegroundColor Cyan
Write-Host "GMS Deployment Entry Point (Action=$Action, RuntimeMode=$RuntimeMode)" -ForegroundColor Cyan
Write-Host "Spec:    $EffectiveSpec" -ForegroundColor Gray
Write-Host "Project: $ProjectName" -ForegroundColor Gray
Write-Host "==============================================================================" -ForegroundColor Cyan

# Fail-closed explicit runtime adapter verification BEFORE invoking orchestrator
$selected = Select-GmsRuntimeAdapter -RuntimeMode $RuntimeMode -SkipBinaryChecks:$SkipBinarySignatureCheck -SkipComposeBinarySignatureCheck:$SkipBinarySignatureCheck
Write-Host "[GMS Entry] Verified explicit runtime adapter: $($selected.Mode) ($($selected.DockerBinary))" -ForegroundColor Green

$dotEnv = Read-GmsDotEnv -EnvFilePath $EffectiveEnvFile
$allowUnresolved = ($Action -in @('Preflight', 'Plan') -and $RuntimeMode -eq 'Compose')
$validatedSpec = Import-GmsRuntimeSpecification -SpecPath $EffectiveSpec -WorkspaceRoot $EffectiveStateRoot -EnvMap $dotEnv -AllowUnresolvedOptionalVars:$allowUnresolved
if ($validatedSpec['projectName'] -ne $ProjectName) {
    throw "CRITICAL CONFIG MISMATCH: Runtime spec projectName '$($validatedSpec['projectName'])' does not match -ProjectName '$ProjectName'."
}

$DeployScript = Join-Path $PSScriptRoot "deploy-with-rollback.ps1"
$PsExe = if (Get-Command pwsh.exe -ErrorAction SilentlyContinue) { "pwsh.exe" } elseif (Get-Command pwsh -ErrorAction SilentlyContinue) { "pwsh" } else { "powershell.exe" }

$forwardArgs = [System.Collections.Generic.List[string]]::new()
$forwardArgs.Add("-ExecutionPolicy"); $forwardArgs.Add("Bypass")
$forwardArgs.Add("-File"); $forwardArgs.Add($DeployScript)
$forwardArgs.Add("-RuntimeMode"); $forwardArgs.Add($RuntimeMode)
$forwardArgs.Add("-RuntimeSpecPath"); $forwardArgs.Add($EffectiveSpec)
$forwardArgs.Add("-ComposeFile"); $forwardArgs.Add($ComposeFile)
$forwardArgs.Add("-EnvFilePath"); $forwardArgs.Add($EffectiveEnvFile)
$forwardArgs.Add("-ProjectName"); $forwardArgs.Add($ProjectName)
if ($StateRoot) { $forwardArgs.Add("-StateRoot"); $forwardArgs.Add($EffectiveStateRoot) }
if ($TargetReleaseTag) { $forwardArgs.Add("-TargetReleaseTag"); $forwardArgs.Add($TargetReleaseTag) }
if ($PreviousReleaseTag) { $forwardArgs.Add("-PreviousReleaseTag"); $forwardArgs.Add($PreviousReleaseTag) }
if ($BackendDigest) { $forwardArgs.Add("-BackendDigest"); $forwardArgs.Add($BackendDigest) }
if ($FrontendDigest) { $forwardArgs.Add("-FrontendDigest"); $forwardArgs.Add($FrontendDigest) }
if ($MigratorDigest) { $forwardArgs.Add("-MigratorDigest"); $forwardArgs.Add($MigratorDigest) }
if ($PreviousBackendDigest) { $forwardArgs.Add("-PreviousBackendDigest"); $forwardArgs.Add($PreviousBackendDigest) }
if ($PreviousFrontendDigest) { $forwardArgs.Add("-PreviousFrontendDigest"); $forwardArgs.Add($PreviousFrontendDigest) }
if ($PreviousMigratorDigest) { $forwardArgs.Add("-PreviousMigratorDigest"); $forwardArgs.Add($PreviousMigratorDigest) }
if ($TargetManifestPath) { $forwardArgs.Add("-TargetManifestPath"); $forwardArgs.Add($TargetManifestPath) }
if ($PreviousReleaseManifestPath) { $forwardArgs.Add("-PreviousReleaseManifestPath"); $forwardArgs.Add($PreviousReleaseManifestPath) }
if ($RollbackManifestPath) { $forwardArgs.Add("-RollbackManifestPath"); $forwardArgs.Add($RollbackManifestPath) }
if ($RequireDigest) { $forwardArgs.Add("-RequireDigest") }
if ($AllowCreateMissingPostgres) { $forwardArgs.Add("-AllowCreateMissingPostgres") }
if ($SkipBinarySignatureCheck) { $forwardArgs.Add("-SkipBinarySignatureCheck") }
if ($NoSchemaChangeVerified) { $forwardArgs.Add("-NoSchemaChangeVerified") }

switch ($Action) {
    "Preflight" {
        $forwardArgs.Add("-PreflightOnly")
    }
    "Plan" {
        $forwardArgs.Add("-PlanOnly")
    }
    "Deploy" {
        if ([string]::IsNullOrWhiteSpace($TargetReleaseTag)) {
            throw "-TargetReleaseTag (40-character commit SHA) is required for -Action Deploy."
        }
    }
    "Rollback" {
        $forwardArgs.Add("-RollbackOnly")
    }
    "Recover" {
        $ledger = Get-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot
        if (-not $ledger) {
            Write-Host "[GMS Recovery] No runtime-ledger.json present in '$EffectiveStateRoot\maintenance'. Checking watchdog readiness..." -ForegroundColor Yellow
            & $PsExe -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "gms-autostart-watchdog.ps1") -RuntimeMode $RuntimeMode -RuntimeSpecPath $EffectiveSpec -EnvFilePath $EffectiveEnvFile -ProjectName $ProjectName -StateRoot $EffectiveStateRoot -SkipBinarySignatureCheck:$SkipBinarySignatureCheck
            exit $LASTEXITCODE
        }
        Write-Host "[GMS Recovery] Found runtime ledger: Operation=$($ledger.operation) Phase=$($ledger.phase) Target=$($ledger.targetReleaseTag) MigrationStarted=$($ledger.migrationStarted)" -ForegroundColor Yellow
        if ($ledger.phase -in @('COMPLETED', 'ROLLBACK_COMPLETED')) {
            Write-Host "[GMS Recovery] Last operation already completed ($($ledger.phase)). No recovery needed." -ForegroundColor Green
            exit 0
        }
        if ([bool]$ledger.migrationStarted -and -not [string]::IsNullOrWhiteSpace([string]$ledger.rollbackManifestPath) -and (Test-Path -LiteralPath ([string]$ledger.rollbackManifestPath) -PathType Leaf)) {
            Write-Host "[GMS Recovery] Post-migration interruption detected! Enforcing coordinated rollback using ledger manifest: $($ledger.rollbackManifestPath)" -ForegroundColor Magenta
            if (-not $RollbackManifestPath) {
                $forwardArgs.Add("-RollbackManifestPath"); $forwardArgs.Add([string]$ledger.rollbackManifestPath)
            }
            $forwardArgs.Add("-RollbackOnly")
        } else {
            Write-Host "[GMS Recovery] Pre-migration interruption detected. Executing coordinated -RollbackOnly (-RecoverInterrupted) to restore clean state..." -ForegroundColor Yellow
            $forwardArgs.Add("-RollbackOnly")
            $forwardArgs.Add("-RecoverInterrupted")
        }
    }
}

& $PsExe @forwardArgs
exit $LASTEXITCODE
