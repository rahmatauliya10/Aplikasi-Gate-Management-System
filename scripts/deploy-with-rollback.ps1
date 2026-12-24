# ==============================================================================
# GMS Immutable Deployment & Automated Rollback Script (P0-05, P1-05, P2-04)
# ==============================================================================
# Deploys specified RELEASE_TAG or distinct BackendDigest & FrontendDigest to
# production using docker-compose.prod.yml.
# Verifies image availability and digest immutability prior to modifying running stack.
# NO TAG FALLBACK: If digests are supplied and fail verification, deploy ABORTS.
# Runs automated watchdog verification post-deployment.
# Upon any healthcheck failure or explicit rollback request, instantly rolls back
# to prior stable release (PreviousBackendDigest / PreviousFrontendDigest).
# ==============================================================================

param(
    [Parameter(Mandatory=$false)]
    [string]$TargetReleaseTag = "",

    [Parameter(Mandatory=$false)]
    [string]$SmokeAccessToken = "",

    [Parameter(Mandatory=$false)]
    [switch]$AllowRecoveryAuthBootstrap,

    [Parameter(Mandatory=$false)]
    [string]$SmokeOperatorUser = "",

    [Parameter(Mandatory=$false)]
    [string]$SmokeOperatorPassword = "",

    [Parameter(Mandatory=$false)]
    [string]$PreviousReleaseTag = "stable",

    [Parameter(Mandatory=$false)]
    [string]$BackendRepository = "ghcr.io/rahmatauliya10/gms-backend",

    [Parameter(Mandatory=$false)]
    [string]$FrontendRepository = "ghcr.io/rahmatauliya10/gms-frontend",

    [Parameter(Mandatory=$false)]
    [string]$MigratorRepository = "ghcr.io/rahmatauliya10/gms-backend-migrator",

    [Parameter(Mandatory=$false)]
    [string]$BackendDigest = "",

    [Parameter(Mandatory=$false)]
    [string]$FrontendDigest = "",

    [Parameter(Mandatory=$false)]
    [string]$MigratorDigest = "",

    [Parameter(Mandatory=$false)]
    [string]$PreviousBackendDigest = "",

    [Parameter(Mandatory=$false)]
    [string]$PreviousFrontendDigest = "",

    [Parameter(Mandatory=$false)]
    [string]$PreviousMigratorDigest = "",

    [Parameter(Mandatory=$false)]
    [string]$TargetManifestPath = "",

    [Parameter(Mandatory=$false)]
    [string]$PreviousReleaseManifestPath = "",

    [Parameter(Mandatory=$false)]
    [string]$RollbackManifestPath = "",

    [Parameter(Mandatory=$false)]
    [string]$ComposeFile = "docker-compose.prod.yml",

    [Parameter(Mandatory=$false)]
    [string]$ProjectName = "aplikasigatemanagementsystem",

    [Parameter(Mandatory=$false)]
    [ValidateSet("Compose", "DockerCli")]
    [string]$RuntimeMode = "Compose",

    [Parameter(Mandatory=$false)]
    [string]$RuntimeSpecPath = "",

    [Parameter(Mandatory=$false)]
    [string]$ExpectedInstallationUuid = "",

    [Parameter(Mandatory=$false)]
    [string]$EnvFilePath = "",

    [Parameter(Mandatory=$false)]
    [string]$StateRoot = "",

    [Parameter(Mandatory=$false)]
    [switch]$PreflightOnly,

    [Parameter(Mandatory=$false)]
    [switch]$PlanOnly,

    [Parameter(Mandatory=$false)]
    [switch]$PrepareOnly,

    [Parameter(Mandatory=$false)]
    [switch]$CommitPrepared,

    [Parameter(Mandatory=$false)]
    [switch]$ResumeDeployment,

    [Parameter(Mandatory=$false)]
    [switch]$StatusOnly,

    [Parameter(Mandatory=$false)]
    [int]$MigrationTimeoutSeconds = 600,

    [Parameter(Mandatory=$false)]
    [string]$RehearsalPostgresImage = "postgres@sha256:d8b7ec839863b06e7767043b78fe457abac4a467d515669f33db72fa6a232f0d",

    [Parameter(Mandatory=$false)]
    [string]$ReadinessReportPath = "",

    [Parameter(Mandatory=$false)]
    [switch]$SkipIsolatedRehearsal,

    [Parameter(Mandatory=$false)]
    [switch]$NoPullImages,

    [Parameter(Mandatory=$false)]
    [switch]$RecoverInterrupted,

    [Parameter(Mandatory=$false)]
    [switch]$AllowCreateMissingPostgres,

    [Parameter(Mandatory=$false)]
    [switch]$SkipBinarySignatureCheck,

    [Parameter(Mandatory=$false)]
    [switch]$RollbackOnly,

    [Parameter(Mandatory=$false)]
    [switch]$NoSchemaChangeVerified,

    [Parameter(Mandatory=$false)]
    [switch]$UsePrebuiltImages,

    [Parameter(Mandatory=$false)]
    [switch]$RequireDigest,

    [Parameter(Mandatory=$false)]
    [switch]$RequireNginx,

    [Parameter(Mandatory=$false)]
    [ValidateSet(
        "",
        "DURING_PREPARATION",
        "AFTER_BACKUP",
        "DURING_FINAL_BACKUP",
        "BEFORE_MIGRATION",
        "MIGRATION_MONITOR_TIMEOUT",
        "AFTER_MIGRATION",
        "AFTER_MIGRATION_EXIT",
        "AFTER_MIGRATION_VERIFIED",
        "BEFORE_BACKEND_STARTUP",
        "DURING_BACKEND_STARTUP",
        "AFTER_CONTAINER_SWITCH",
        "BEFORE_WATCHDOG",
        "DURING_AUTH",
        "DURING_SMOKE",
        "DURING_METADATA_FINALIZATION",
        "BEFORE_MAINTENANCE_RELEASE",
        "AFTER_TRAFFIC_OPENED"
    )]
    [string]$FaultInjectionPhase = "",

    [Parameter(Mandatory=$false)]
    [switch]$ExportFunctionsOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

if (-not $ExportFunctionsOnly -and -not $RollbackOnly -and -not $PreflightOnly -and -not $PlanOnly -and -not $ResumeDeployment -and -not $StatusOnly -and [string]::IsNullOrWhiteSpace($TargetReleaseTag)) {
    throw "Parameter -TargetReleaseTag is required for Deploy/Prepare/Commit mode. For rollback, resume, or status mode, specify -RollbackOnly, -ResumeDeployment, or -StatusOnly."
}

if ($TargetReleaseTag -and $TargetReleaseTag -notmatch '^[a-zA-Z0-9_\.\-]+$') {
    throw "Invalid -TargetReleaseTag: [$TargetReleaseTag]. Must contain only alphanumeric, dot, underscore, or hyphen characters."
}

if ($SmokeAccessToken -and -not $env:SMOKE_ACCESS_TOKEN) {
    $env:SMOKE_ACCESS_TOKEN = $SmokeAccessToken
}
$script:VerifiedNodeBinary = 'node'

$WorkspaceRoot = (Resolve-Path "$PSScriptRoot\..").Path
Set-Location -Path $WorkspaceRoot
$PsExe = if (Get-Command pwsh.exe -ErrorAction SilentlyContinue) { "pwsh.exe" } elseif (Get-Command pwsh -ErrorAction SilentlyContinue) { "pwsh" } else { "powershell.exe" }

Import-Module (Join-Path $PSScriptRoot "runtime\Gms.Runtime.Common.psm1") -Force -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot "runtime\Gms.Runtime.Compose.psm1") -Force -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot "runtime\Gms.Runtime.DockerCli.psm1") -Force -DisableNameChecking

[string]$EffectiveEnvFilePath = if (-not [string]::IsNullOrWhiteSpace($EnvFilePath)) {
    [System.IO.Path]::GetFullPath($EnvFilePath)
} else {
    Join-Path $WorkspaceRoot "backend\.env"
}

[string]$EffectiveRuntimeSpecPath = if (-not [string]::IsNullOrWhiteSpace($RuntimeSpecPath)) {
    [System.IO.Path]::GetFullPath($RuntimeSpecPath)
} elseif ($RuntimeMode -eq "DockerCli") {
    Join-Path $WorkspaceRoot "deploy\runtime\gms-production.runtime.json"
} else {
    ""
}

$specStateRootPreview = ""
if ($EffectiveRuntimeSpecPath -and (Test-Path -LiteralPath $EffectiveRuntimeSpecPath -PathType Leaf)) {
    try {
        $spPreview = Get-Content -LiteralPath $EffectiveRuntimeSpecPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($spPreview.PSObject.Properties['stateRoot'] -and -not [string]::IsNullOrWhiteSpace([string]$spPreview.stateRoot)) {
            $specStateRootPreview = [System.IO.Path]::GetFullPath([string]$spPreview.stateRoot)
        }
    } catch {}
}
$EffectiveStateRoot = if (-not [string]::IsNullOrWhiteSpace($StateRoot)) {
    [System.IO.Path]::GetFullPath($StateRoot)
} elseif ($specStateRootPreview) {
    $specStateRootPreview
} else {
    $WorkspaceRoot
}

[bool]$EarlyIsProd = [bool]($RequireDigest -or ($ComposeFile -like "*prod*") -or ($RuntimeMode -eq "DockerCli"))
if ($SkipBinarySignatureCheck -and (Test-GmsIsWindows) -and $EarlyIsProd -and -not $ExportFunctionsOnly) {
    throw "CRITICAL SECURITY VIOLATION (P0-08): -SkipBinarySignatureCheck is strictly prohibited for Windows production deployments."
}

$script:LoadedRuntimeSpec = $null
if ($EffectiveRuntimeSpecPath) {
    $allowUnresolved = [bool]($ExportFunctionsOnly -or (-not $EarlyIsProd -and $RuntimeMode -eq "Compose"))
    $dotEnvForSpec = Read-GmsDotEnv -EnvFilePath $EffectiveEnvFilePath
    $script:LoadedRuntimeSpec = Import-GmsRuntimeSpecification -SpecPath $EffectiveRuntimeSpecPath -WorkspaceRoot $EffectiveStateRoot -EnvMap $dotEnvForSpec -AllowUnresolvedOptionalVars:$allowUnresolved
} elseif ($RuntimeMode -eq "DockerCli" -and -not $ExportFunctionsOnly) {
    throw "CRITICAL RUNTIME SPEC ERROR: -RuntimeMode DockerCli requires a valid -RuntimeSpecPath."
}

[string]$EffectiveDbContainerName = if ($script:LoadedRuntimeSpec -and $script:LoadedRuntimeSpec['services']['postgres']['containerName']) {
    [string]$script:LoadedRuntimeSpec['services']['postgres']['containerName']
} else {
    "gate-system-postgres"
}
if ($script:LoadedRuntimeSpec) {
    if (-not $PSBoundParameters.ContainsKey('BackendRepository') -and $script:LoadedRuntimeSpec['services']['backend'].Contains('repository') -and -not [string]::IsNullOrWhiteSpace([string]$script:LoadedRuntimeSpec['services']['backend']['repository'])) {
        $BackendRepository = [string]$script:LoadedRuntimeSpec['services']['backend']['repository']
    }
    if (-not $PSBoundParameters.ContainsKey('FrontendRepository') -and $script:LoadedRuntimeSpec['services']['frontend'].Contains('repository') -and -not [string]::IsNullOrWhiteSpace([string]$script:LoadedRuntimeSpec['services']['frontend']['repository'])) {
        $FrontendRepository = [string]$script:LoadedRuntimeSpec['services']['frontend']['repository']
    }
    if (-not $PSBoundParameters.ContainsKey('MigratorRepository') -and $script:LoadedRuntimeSpec['services']['migrator'].Contains('repository') -and -not [string]::IsNullOrWhiteSpace([string]$script:LoadedRuntimeSpec['services']['migrator']['repository'])) {
        $MigratorRepository = [string]$script:LoadedRuntimeSpec['services']['migrator']['repository']
    }
}
[string]$script:VerifiedDockerBinary = ""
[string]$script:CurrentOperationId = ""
[string]$script:CapturedDbInstallUuid = ""

function Get-GmsOrchestratorContext {
    param(
        [string]$Mode = $RuntimeMode,
        [string]$Proj = $ProjectName,
        [string]$Comp = $ComposeFile,
        [string]$GitSha = ""
    )
    $resolvedComp = if ([System.IO.Path]::IsPathRooted($Comp)) { $Comp } else { Join-Path $WorkspaceRoot $Comp }
    $specObj = $script:LoadedRuntimeSpec
    $dotEnvMap = Read-GmsDotEnv -EnvFilePath $EffectiveEnvFilePath
    return @{
        RuntimeMode                = $Mode
        WorkspaceRoot              = $WorkspaceRoot
        StateRoot                  = $EffectiveStateRoot
        ProjectName                = $Proj
        ComposeFile                = $resolvedComp
        EnvFilePath                = $EffectiveEnvFilePath
        Spec                       = $specObj
        DotEnvMap                  = $dotEnvMap
        VerifiedDockerBinary       = $script:VerifiedDockerBinary
        BackendImage               = $env:BACKEND_IMAGE
        FrontendImage              = $env:FRONTEND_IMAGE
        MigratorImage              = $env:MIGRATOR_IMAGE
        GitSha                     = $GitSha
        AllowCreateMissingPostgres = [bool]$AllowCreateMissingPostgres
    }
}

function Invoke-GmsRuntimePreflight {
    param([hashtable]$Context, [switch]$SkipDaemonCheck, [switch]$SkipCredentialCheck)
    if ($Context['RuntimeMode'] -eq 'DockerCli') {
        return (Assert-GmsDockerCliPreflight -Context $Context -SkipDaemonCheck:$SkipDaemonCheck -SkipCredentialCheck:$SkipCredentialCheck)
    }
    return (Assert-GmsComposePreflight -Context $Context -SkipDaemonCheck:$SkipDaemonCheck -SkipCredentialCheck:$SkipCredentialCheck)
}

function Invoke-GmsRuntimeStopWriters {
    param([hashtable]$Context, [switch]$ForceKillIfStillRunning, [switch]$WarnOnlyOnStopError)
    if ($Context['RuntimeMode'] -eq 'DockerCli') {
        return (Stop-GmsDockerCliWriters -Context $Context -ForceKillIfStillRunning:$ForceKillIfStillRunning -WarnOnlyOnStopError:$WarnOnlyOnStopError)
    }
    return (Stop-GmsComposeWriters -Context $Context -ForceKillIfStillRunning:$ForceKillIfStillRunning -WarnOnlyOnStopError:$WarnOnlyOnStopError)
}

function Invoke-GmsRuntimeMigrator {
    param([hashtable]$Context, [string[]]$CommandArgs)
    if ($Context['RuntimeMode'] -eq 'DockerCli') {
        return (Invoke-GmsDockerCliMigrator -Context $Context -CommandArgs $CommandArgs)
    }
    return (Invoke-GmsComposeMigrator -Context $Context -CommandArgs $CommandArgs)
}

function Invoke-GmsRuntimeDeployStack {
    param([hashtable]$Context)
    if ($Context['RuntimeMode'] -eq 'DockerCli') {
        return (Deploy-GmsDockerCliServices -Context $Context)
    }
    return (Deploy-GmsComposeServices -Context $Context)
}

function Invoke-GmsRuntimeResilientMigrator {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Context,
        [Parameter(Mandatory = $true)][string[]]$CommandArgs,
        [Parameter(Mandatory = $true)][string]$OperationId,
        [Parameter(Mandatory = $false)][string]$TargetReleaseTag = '',
        [Parameter(Mandatory = $false)][int]$MonitorTimeoutSeconds = 600
    )
    if ($Context['RuntimeMode'] -eq 'DockerCli') {
        return (Invoke-GmsDockerCliResilientMigrator -Context $Context -CommandArgs $CommandArgs -OperationId $OperationId -TargetReleaseTag $TargetReleaseTag -MonitorTimeoutSeconds $MonitorTimeoutSeconds)
    }
    if ($null -ne $Context['Spec'] -and (Get-Command Invoke-GmsComposeResilientMigrator -ErrorAction SilentlyContinue)) {
        return (Invoke-GmsComposeResilientMigrator -Context $Context -CommandArgs $CommandArgs -OperationId $OperationId -TargetReleaseTag $TargetReleaseTag -MonitorTimeoutSeconds $MonitorTimeoutSeconds)
    }
    $migOut = Invoke-GmsComposeMigrator -Context $Context -CommandArgs $CommandArgs
    return [PSCustomObject]@{
        Status           = if ($LASTEXITCODE -eq 0) { 'COMPLETED' } else { 'FAILED' }
        ContainerRunning = $false
        ExitCode         = [int]$LASTEXITCODE
        OOMKilled        = $false
        ContainerName    = 'migrator'
        Logs             = ($migOut | Out-String)
    }
}

function Verify-Image-Digest {
    param(
        [string]$ImageRepo,
        [string]$ExpectedDigest
    )
    if (-not $ExpectedDigest) { return $true }
    
    # Inspect exact immutable repository@digest object first (independent of mutable :latest tag)
    [string]$immutableRef = "${ImageRepo}@${ExpectedDigest}"
    [string]$inspectDigests = (& docker inspect --format="{{range .RepoDigests}}{{.}} {{end}}" "$immutableRef" 2>$null).ToString().Trim()
    if ($inspectDigests -and ($inspectDigests -match [regex]::Escape($ExpectedDigest))) {
        return $true
    }

    # Check RepoDigests on repo reference if passed with tag
    $inspectByRepo = (& docker inspect --format="{{range .RepoDigests}}{{.}} {{end}}" "$ImageRepo" 2>$null).ToString().Trim()
    if ($inspectByRepo -and ($inspectByRepo -match [regex]::Escape($ExpectedDigest))) {
        return $true
    }
    
    # Fallback to checking docker images output matching exact repository name and digest
    [string[]]$foundLines = & docker images --digests --format "{{.Repository}}@{{.Digest}}" 2>$null
    if ($foundLines) {
        foreach ($line in $foundLines) {
            if ($line -match [regex]::Escape($ExpectedDigest) -and ($line.StartsWith($ImageRepo) -or $line.Contains($ImageRepo))) {
                return $true
            }
        }
    }

    Write-Host "[GMS IMMUTABILITY FAILURE] Image [$immutableRef] exact RepoDigest mismatch or image not found! Expected: $ExpectedDigest" -ForegroundColor Red
    return $false
}

function Verify-Image-Exists {
    param(
        [string]$Tag,
        [string]$BackendDig = "",
        [string]$FrontendDig = "",
        [string]$MigratorDig = "",
        [string]$BackendRepo = $BackendRepository,
        [string]$FrontendRepo = $FrontendRepository,
        [string]$MigratorRepo = $MigratorRepository
    )
    if ($BackendDig -or $FrontendDig -or $MigratorDig) {
        $backendOk = if ($BackendDig) { Verify-Image-Digest -ImageRepo "$BackendRepo" -ExpectedDigest $BackendDig } else { $false }
        $frontendOk = if ($FrontendDig) { Verify-Image-Digest -ImageRepo "$FrontendRepo" -ExpectedDigest $FrontendDig } else { $false }
        $migratorOk = if ($MigratorDig) { Verify-Image-Digest -ImageRepo "$MigratorRepo" -ExpectedDigest $MigratorDig } else { $false }
        return ($backendOk -and $frontendOk -and $migratorOk)
    }
    $backendImg = & docker images -q "${BackendRepo}:$Tag" 2>$null
    $frontendImg = & docker images -q "${FrontendRepo}:$Tag" 2>$null
    $migratorImg = & docker images -q "${MigratorRepo}:$Tag" 2>$null
    return ((-not [string]::IsNullOrWhiteSpace($backendImg)) -and (-not [string]::IsNullOrWhiteSpace($frontendImg)) -and (-not [string]::IsNullOrWhiteSpace($migratorImg)))
}

# Auto-resolve digests from target release manifest or local docker image inspect if not explicitly provided
[string]$ResolvedTargetManifest = ""
if ($TargetManifestPath -and (Test-Path -Path $TargetManifestPath -PathType Leaf)) {
    $ResolvedTargetManifest = $TargetManifestPath
} else {
    [string]$VersionedManifest = Join-Path $WorkspaceRoot "deploy\releases\${TargetReleaseTag}.json"
    if (Test-Path -Path $VersionedManifest -PathType Leaf) {
        $ResolvedTargetManifest = $VersionedManifest
    } else {
        [string]$DefaultManifest = Join-Path $WorkspaceRoot "deploy\release_manifest.json"
        if (Test-Path -Path $DefaultManifest -PathType Leaf) {
            try {
                $TmpObj = Get-Content -Path $DefaultManifest -Raw | ConvertFrom-Json
                if (($TmpObj.gitSha -and $TmpObj.gitSha -eq $TargetReleaseTag) -or ($TmpObj.release -and $TmpObj.release -eq $TargetReleaseTag)) {
                    $ResolvedTargetManifest = $DefaultManifest
                }
            } catch {}
        }
    }
}

if ($ResolvedTargetManifest) {
    try {
        $ManifestObj = Get-Content -Path $ResolvedTargetManifest -Raw | ConvertFrom-Json
        if (-not $BackendDigest -and $ManifestObj.backend) {
            $BackendDigest = if ($ManifestObj.backend.digest) { $ManifestObj.backend.digest } else { $ManifestObj.backend.ciLocalImageId }
        }
        if (-not $FrontendDigest -and $ManifestObj.frontend) {
            $FrontendDigest = if ($ManifestObj.frontend.digest) { $ManifestObj.frontend.digest } else { $ManifestObj.frontend.ciLocalImageId }
        }
        if (-not $MigratorDigest -and $ManifestObj.migrator) {
            $MigratorDigest = if ($ManifestObj.migrator.digest) { $ManifestObj.migrator.digest } else { $ManifestObj.migrator.ciLocalImageId }
        }
        if (-not $PreviousBackendDigest -and $ManifestObj.previousRelease -and $ManifestObj.previousRelease.backend) {
            $PreviousBackendDigest = if ($ManifestObj.previousRelease.backend.digest) { $ManifestObj.previousRelease.backend.digest } else { $ManifestObj.previousRelease.backend.ciLocalImageId }
        }
        if (-not $PreviousFrontendDigest -and $ManifestObj.previousRelease -and $ManifestObj.previousRelease.frontend) {
            $PreviousFrontendDigest = if ($ManifestObj.previousRelease.frontend.digest) { $ManifestObj.previousRelease.frontend.digest } else { $ManifestObj.previousRelease.frontend.ciLocalImageId }
        }
        if (-not $PreviousMigratorDigest -and $ManifestObj.previousRelease -and $ManifestObj.previousRelease.migrator) {
            $PreviousMigratorDigest = if ($ManifestObj.previousRelease.migrator.digest) { $ManifestObj.previousRelease.migrator.digest } else { $ManifestObj.previousRelease.migrator.ciLocalImageId }
        }
    } catch {}
}

[bool]$script:DbRestoreExecuted = $false
[string]$MaintDir = Join-Path $EffectiveStateRoot "maintenance"
[string]$MaintActive = Join-Path $MaintDir "active"

function Resolve-ReleaseGitSha {
    param(
        [Parameter(Mandatory=$false)]
        [string]$TargetReleaseTag = "",
        [Parameter(Mandatory=$false)]
        [switch]$RejectShortShaTarget,
        [Parameter(Mandatory=$false)]
        [scriptblock]$GitExecutor = $null
    )
    if ($RejectShortShaTarget -and $TargetReleaseTag -and ($TargetReleaseTag -match '^[a-fA-F0-9]{4,39}$')) {
        throw "CRITICAL PROVENANCE FAILURE: Short Git SHA target [$TargetReleaseTag] is rejected for strict production deployment. Full 40-character Git commit SHA is required."
    }
    [string]$exactSha = ""
    try {
        $gitOut = if ($GitExecutor) {
            (& $GitExecutor | Out-String).Trim()
        } else {
            (& git rev-parse HEAD 2>$null | Out-String).Trim()
        }
        if ($gitOut -and $gitOut -match '^[a-fA-F0-9]{40}$') {
            $exactSha = $gitOut.ToLower()
        }
    } catch {}

    if (-not $exactSha -and $env:GITHUB_SHA -and $env:GITHUB_SHA -match '^[a-fA-F0-9]{40}$') {
        $exactSha = $env:GITHUB_SHA.ToLower()
    }
    if (-not $exactSha -and $env:GMS_RELEASE_COMMIT_SHA -and $env:GMS_RELEASE_COMMIT_SHA -match '^[a-fA-F0-9]{40}$') {
        $exactSha = $env:GMS_RELEASE_COMMIT_SHA.ToLower()
    }
    if (-not $exactSha -and $TargetReleaseTag -match '^[a-fA-F0-9]{40}$') {
        $exactSha = $TargetReleaseTag.ToLower()
    }
    if (-not $exactSha) {
        throw "CRITICAL PROVENANCE FAILURE: Cannot resolve valid 40-character Git commit SHA for target release [$TargetReleaseTag] during preflight. Deployment aborted before maintenance mode or migration."
    }
    if ($TargetReleaseTag -match '^[a-fA-F0-9]{40}$' -and $exactSha -ne $TargetReleaseTag.ToLower()) {
        throw "CRITICAL PROVENANCE MISMATCH: TargetReleaseTag [$TargetReleaseTag] does not match resolved 40-character source Git SHA [$exactSha]."
    }
    return $exactSha
}

function Assert-ReleaseProvenance {
    param(
        [Parameter(Mandatory=$true)]
        [string]$ExpectedGitSha,
        [Parameter(Mandatory=$false)]
        [string]$TargetManifestPath = "",
        [Parameter(Mandatory=$false)]
        [string]$BackendImageTag = "",
        [Parameter(Mandatory=$false)]
        [string]$FrontendImageTag = "",
        [Parameter(Mandatory=$false)]
        [string]$MigratorImageTag = "",
        [Parameter(Mandatory=$false)]
        [string]$ExpectedBackendDigest = "",
        [Parameter(Mandatory=$false)]
        [string]$ExpectedFrontendDigest = "",
        [Parameter(Mandatory=$false)]
        [string]$ExpectedMigratorDigest = "",
        [Parameter(Mandatory=$false)]
        [string]$ExpectedSourceRepository = "https://github.com/rahmatauliya10/Aplikasi-Gate-Management-System",
        [Parameter(Mandatory=$false)]
        [string]$ExpectedCiSha = "",
        [Parameter(Mandatory=$false)]
        [string]$ExpectedBuildSha = "",
        [Parameter(Mandatory=$false)]
        [string]$ExpectedReleaseSha = "",
        [Parameter(Mandatory=$false)]
        [int]$MaxManifestAgeHours = 0,
        [Parameter(Mandatory=$false)]
        [switch]$RequireManifest,
        [Parameter(Mandatory=$false)]
        [switch]$RequireImageLabels,
        [Parameter(Mandatory=$false)]
        [switch]$AllowLegacyShortSha,
        [Parameter(Mandatory=$false)]
        [switch]$StrictManifestProvenance,
        [Parameter(Mandatory=$false)]
        [scriptblock]$ImageInspector = $null,
        [Parameter(Mandatory=$false)]
        [scriptblock]$RegistryInspector = $null
    )
    if ($AllowLegacyShortSha) {
        if (-not $ExpectedGitSha -or $ExpectedGitSha -notmatch '^[a-fA-F0-9]{7,40}$') {
            throw "CRITICAL PROVENANCE FAILURE: Expected Git SHA is invalid or missing ('$ExpectedGitSha')."
        }
    } else {
        if ($ExpectedGitSha -and $ExpectedGitSha -match '^[a-fA-F0-9]{7,39}$') {
            throw "CRITICAL PROVENANCE FAILURE: Expected Git SHA [$ExpectedGitSha] is a short SHA; exact 40 hex characters required for production target."
        }
        if (-not $ExpectedGitSha -or $ExpectedGitSha -notmatch '^[a-fA-F0-9]{40}$') {
            throw "CRITICAL PROVENANCE FAILURE: Expected Git SHA is invalid or missing ('$ExpectedGitSha'). Must be exact 40 hex characters."
        }
    }

    [string]$normExpectedGitSha = $ExpectedGitSha.ToLower()
    foreach ($chainField in @(
        @{ Name = "ExpectedCiSha"; Val = $ExpectedCiSha },
        @{ Name = "ExpectedBuildSha"; Val = $ExpectedBuildSha },
        @{ Name = "ExpectedReleaseSha"; Val = $ExpectedReleaseSha }
    )) {
        if ($chainField.Val) {
            if ($chainField.Val -notmatch '^[a-fA-F0-9]{40}$' -or $chainField.Val.ToLower() -ne $normExpectedGitSha) {
                throw "CRITICAL PROVENANCE MISMATCH: $($chainField.Name) [$($chainField.Val)] does not equal exact 40-character target Git SHA [$normExpectedGitSha]."
            }
        }
    }

    # If TargetManifestPath or RequireManifest is specified, validate the manifest strictly fail-closed
    if ($RequireManifest -or $TargetManifestPath) {
        if (-not $TargetManifestPath) {
            throw "CRITICAL PROVENANCE FAILURE: Target release manifest path is mandatory but was not specified. Aborting deployment before maintenance."
        }
        if (-not (Test-Path -Path $TargetManifestPath -PathType Leaf)) {
            throw "CRITICAL PROVENANCE FAILURE: Target release manifest does not exist at [$TargetManifestPath]. Aborting deployment before maintenance."
        }
        [object]$manData = $null
        try {
            $rawContent = Get-Content -Path $TargetManifestPath -Raw
            if ([string]::IsNullOrWhiteSpace($rawContent)) {
                throw "Release manifest file is empty"
            }
            $manData = $rawContent | ConvertFrom-Json
        } catch {
            throw "CRITICAL PROVENANCE FAILURE: Release manifest at [$TargetManifestPath] is corrupted or invalid JSON: $_"
        }

        if ($StrictManifestProvenance) {
            [string]$manType = if ($manData.PSObject.Properties['manifestType'] -and $manData.manifestType) { [string]$manData.manifestType } else { "" }
            if ($manType -ne "PRODUCTION_RELEASE") {
                throw "CRITICAL PROVENANCE FAILURE: Stale or non-production release manifest [$TargetManifestPath] has manifestType [$manType] (expected PRODUCTION_RELEASE)."
            }
            if (-not $manData.PSObject.Properties['provenance'] -or -not $manData.provenance) {
                throw "CRITICAL PROVENANCE FAILURE: Strict production release manifest [$TargetManifestPath] missing provenance verification object."
            }
            foreach ($flagName in @('sourceShaEqualsTestedSha', 'testedShaEqualsBuiltSha', 'builtShaEqualsReleaseSha')) {
                if (-not $manData.provenance.PSObject.Properties[$flagName] -or -not [bool]$manData.provenance.$flagName) {
                    throw "CRITICAL PROVENANCE FAILURE: Release manifest [$TargetManifestPath] provenance flag [$flagName] is false or missing."
                }
            }
        }

        # Validate manifest's gitSha safely under StrictMode
        [string]$manGitSha = ""
        if ($manData.PSObject.Properties['gitSha'] -and $manData.gitSha) {
            $manGitSha = [string]$manData.gitSha
        } elseif ($manData.PSObject.Properties['releaseSha'] -and $manData.releaseSha) {
            $manGitSha = [string]$manData.releaseSha
        } elseif ($manData.PSObject.Properties['release'] -and $manData.release -match '^[a-fA-F0-9]{40}$') {
            $manGitSha = [string]$manData.release
        }

        if (-not $manGitSha -or $manGitSha -notmatch '^[a-fA-F0-9]{40}$') {
            throw "CRITICAL PROVENANCE FAILURE: Release manifest [$TargetManifestPath] missing valid 40-character gitSha field."
        }
        if ($manGitSha.ToLower() -ne $normExpectedGitSha) {
            throw "CRITICAL PROVENANCE MISMATCH: Stale or mismatched target manifest gitSha [$manGitSha] does not match target release Git SHA [$normExpectedGitSha]."
        }

        # Enforce parity across all chain SHA fields present in manifest (ciPassedSha, buildSha, releaseSha, sourceSha, manifestSha)
        foreach ($shaKey in @('sourceSha', 'ciPassedSha', 'buildSha', 'releaseSha', 'manifestSha')) {
            [bool]$hasProp = [bool]($manData.PSObject.Properties[$shaKey] -and $manData.$shaKey)
            if ($StrictManifestProvenance -and ($shaKey -in @('ciPassedSha', 'buildSha', 'releaseSha')) -and -not $hasProp) {
                throw "CRITICAL PROVENANCE FAILURE: Strict production release manifest [$TargetManifestPath] missing mandatory chain field [$shaKey]."
            }
            if ($hasProp) {
                [string]$propSha = ([string]$manData.$shaKey).Trim().ToLower()
                if ($propSha -notmatch '^[a-f0-9]{40}$' -or $propSha -ne $normExpectedGitSha) {
                    throw "CRITICAL PROVENANCE MISMATCH: Manifest field [$shaKey=$propSha] does not match target release Git SHA [$normExpectedGitSha] (possible stale manifest)."
                }
            }
        }
        if ($manData.PSObject.Properties['release'] -and $manData.release -and ([string]$manData.release -match '^[a-fA-F0-9]{7,40}$')) {
            [string]$relHex = ([string]$manData.release).Trim().ToLower()
            if ($relHex.Length -ne 40 -or $relHex -ne $normExpectedGitSha) {
                throw "CRITICAL PROVENANCE MISMATCH: Manifest release SHA [$relHex] does not match target release Git SHA [$normExpectedGitSha] (possible stale manifest)."
            }
        }

        if ($MaxManifestAgeHours -gt 0) {
            if (-not $manData.PSObject.Properties['timestamp'] -or -not $manData.timestamp) {
                throw "CRITICAL PROVENANCE FAILURE: Stale release manifest [$TargetManifestPath] missing mandatory timestamp field."
            }
            [datetimeoffset]$manTime = [datetimeoffset]::MinValue
            if ($manData.timestamp -is [datetime]) {
                [datetime]$dtVal = [datetime]$manData.timestamp
                if ($dtVal.Kind -eq [System.DateTimeKind]::Unspecified) {
                    $dtVal = [datetime]::SpecifyKind($dtVal, [System.DateTimeKind]::Utc)
                }
                $manTime = [datetimeoffset]::new($dtVal.ToUniversalTime())
            } elseif ($manData.timestamp -is [datetimeoffset]) {
                $manTime = [datetimeoffset]$manData.timestamp
            } elseif (-not [datetimeoffset]::TryParse([string]$manData.timestamp, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal, [ref]$manTime)) {
                throw "CRITICAL PROVENANCE FAILURE: Release manifest [$TargetManifestPath] has unparseable timestamp [$($manData.timestamp)]."
            }
            [double]$ageHours = ((Get-Date).ToUniversalTime() - $manTime.UtcDateTime).TotalHours
            if ($ageHours -gt $MaxManifestAgeHours) {
                throw "CRITICAL PROVENANCE FAILURE: Stale release manifest [$TargetManifestPath] timestamp [$($manData.timestamp)] is $([Math]::Round($ageHours, 2))h old (limit: ${MaxManifestAgeHours}h)."
            }
        }

        # Validate image digests in manifest safely under StrictMode
        [string]$manBackendDig = ""
        if ($manData.PSObject.Properties['backend'] -and $manData.backend -and $manData.backend.PSObject.Properties['digest'] -and $manData.backend.digest) {
            $manBackendDig = [string]$manData.backend.digest
        }
        [string]$manFrontendDig = ""
        if ($manData.PSObject.Properties['frontend'] -and $manData.frontend -and $manData.frontend.PSObject.Properties['digest'] -and $manData.frontend.digest) {
            $manFrontendDig = [string]$manData.frontend.digest
        }
        [string]$manMigratorDig = ""
        if ($manData.PSObject.Properties['migrator'] -and $manData.migrator -and $manData.migrator.PSObject.Properties['digest'] -and $manData.migrator.digest) {
            $manMigratorDig = [string]$manData.migrator.digest
        }

        if ($RequireManifest) {
            if (-not $manBackendDig -or $manBackendDig -notmatch '^sha256:[a-fA-F0-9]{64}$') {
                throw "CRITICAL PROVENANCE FAILURE: Release manifest [$TargetManifestPath] missing valid 64-hex SHA-256 backend digest (found: '$manBackendDig')."
            }
            if (-not $manFrontendDig -or $manFrontendDig -notmatch '^sha256:[a-fA-F0-9]{64}$') {
                throw "CRITICAL PROVENANCE FAILURE: Release manifest [$TargetManifestPath] missing valid 64-hex SHA-256 frontend digest (found: '$manFrontendDig')."
            }
            if (-not $manMigratorDig -or $manMigratorDig -notmatch '^sha256:[a-fA-F0-9]{64}$') {
                throw "CRITICAL PROVENANCE FAILURE: Release manifest [$TargetManifestPath] missing valid 64-hex SHA-256 migrator digest (found: '$manMigratorDig')."
            }
        }

        # If explicit digests were passed to deploy script, they MUST match manifest
        if ($ExpectedBackendDigest -and $manBackendDig -and $ExpectedBackendDigest -ne $manBackendDig) {
            throw "CRITICAL PROVENANCE MISMATCH: Specified backend digest [$ExpectedBackendDigest] does not match manifest backend digest [$manBackendDig]."
        }
        if ($ExpectedFrontendDigest -and $manFrontendDig -and $ExpectedFrontendDigest -ne $manFrontendDig) {
            throw "CRITICAL PROVENANCE MISMATCH: Specified frontend digest [$ExpectedFrontendDigest] does not match manifest frontend digest [$manFrontendDig]."
        }
        if ($ExpectedMigratorDigest -and $manMigratorDig -and $ExpectedMigratorDigest -ne $manMigratorDig) {
            throw "CRITICAL PROVENANCE MISMATCH: Specified migrator digest [$ExpectedMigratorDigest] does not match manifest migrator digest [$manMigratorDig]."
        }
    }

    # Inspect Docker labels across all 3 release images (backend, frontend, migrator)
    $imagesToCheck = @(
        @{ Role = "backend";  Tag = $BackendImageTag;  ExpectedDigest = $ExpectedBackendDigest },
        @{ Role = "frontend"; Tag = $FrontendImageTag; ExpectedDigest = $ExpectedFrontendDigest },
        @{ Role = "migrator"; Tag = $MigratorImageTag; ExpectedDigest = $ExpectedMigratorDigest }
    )

    if ($RequireImageLabels) {
        if (-not $BackendImageTag -or -not $FrontendImageTag -or -not $MigratorImageTag) {
            throw "CRITICAL PROVENANCE FAILURE: All three image tags (backend, frontend, migrator) must be provided when RequireImageLabels is enabled."
        }
    }

    foreach ($img in $imagesToCheck) {
        $imgRole = [string]$img.Role
        $imgTag = [string]$img.Tag
        if (-not $imgTag) { continue }

        [string]$inspectTarget = $imgTag
        # When ExpectedDigest is present, bind inspect to exact repository@digest immutable object
        if ($img.ExpectedDigest -and $img.ExpectedDigest -match '^sha256:[a-fA-F0-9]{64}$') {
            [string]$repoPrefix = $imgTag
            if ($imgTag -match '^([^:]+):') {
                $repoPrefix = $matches[1]
            }
            $inspectTarget = "${repoPrefix}@$($img.ExpectedDigest)"
        }

        [string]$imageLabelsJson = ""
        try {
            if ($ImageInspector) {
                $imageLabelsJson = (& $ImageInspector $inspectTarget | Out-String).Trim()
            } else {
                $imageLabelsJson = (& docker inspect --format '{{json .Config.Labels}}' $inspectTarget 2>$null | Out-String).Trim()
                if ($LASTEXITCODE -ne 0) {
                    throw "docker inspect command returned exit code $LASTEXITCODE"
                }
            }
        } catch {
            if ($RequireImageLabels) {
                throw "CRITICAL PROVENANCE FAILURE: Docker inspect failed on $imgRole image [$inspectTarget]: $_"
            }
        }
        if ($RequireImageLabels -and (-not $imageLabelsJson -or $imageLabelsJson -eq "null" -or $imageLabelsJson -eq "{}")) {
            throw "CRITICAL PROVENANCE FAILURE: $imgRole image [$inspectTarget] has no labels or metadata. Missing required revision provenance label."
        }
        if ($imageLabelsJson -and $imageLabelsJson -ne "null" -and $imageLabelsJson -ne "{}") {
            $labels = $null
            try {
                $labels = $imageLabelsJson | ConvertFrom-Json
            } catch {
                throw "CRITICAL PROVENANCE FAILURE: Corrupted image labels on $imgRole image [$inspectTarget]: $_"
            }
            # P0 Provenance Hardening: Extract ALL revision labels and reject missing, invalid, short, or conflicting values
            [string]$revLabel = if ($labels.psobject.Properties['org.opencontainers.image.revision']) { ([string]$labels.'org.opencontainers.image.revision').Trim() } else { "" }
            [string]$gmsLabel = if ($labels.psobject.Properties['com.gms.git-sha']) { ([string]$labels.'com.gms.git-sha').Trim() } else { "" }
            [string]$vcsLabel = if ($labels.psobject.Properties['vcs-ref']) { ([string]$labels.'vcs-ref').Trim() } else { "" }
            [string]$sourceLabel = if ($labels.psobject.Properties['org.opencontainers.image.source']) { ([string]$labels.'org.opencontainers.image.source').Trim().TrimEnd('/') -replace '\.git$', '' } else { "" }

            [string]$shaPattern = if ($AllowLegacyShortSha) { '^[a-fA-F0-9]{7,40}$' } else { '^[a-fA-F0-9]{40}$' }

            if ($RequireImageLabels) {
                if (-not $revLabel) {
                    throw "CRITICAL PROVENANCE FAILURE: $imgRole image [$inspectTarget] Missing required revision provenance label (org.opencontainers.image.revision)."
                }
                if (-not $gmsLabel) {
                    throw "CRITICAL PROVENANCE FAILURE: $imgRole image [$inspectTarget] Missing required revision provenance label (com.gms.git-sha)."
                }
                if (-not $sourceLabel) {
                    throw "CRITICAL PROVENANCE FAILURE: $imgRole image [$inspectTarget] Missing required source provenance label (org.opencontainers.image.source)."
                }
            }

            $presentRevLabels = [System.Collections.Generic.List[object]]::new()
            if ($revLabel) { $presentRevLabels.Add(@{ name = 'org.opencontainers.image.revision'; val = $revLabel }) }
            if ($gmsLabel) { $presentRevLabels.Add(@{ name = 'com.gms.git-sha'; val = $gmsLabel }) }
            if ($vcsLabel) { $presentRevLabels.Add(@{ name = 'vcs-ref'; val = $vcsLabel }) }

            if ($RequireImageLabels -and $presentRevLabels.Count -eq 0) {
                throw "CRITICAL PROVENANCE FAILURE: $imgRole image [$inspectTarget] Missing required revision provenance label (checked org.opencontainers.image.revision, com.gms.git-sha, vcs-ref)."
            }

            foreach ($entry in $presentRevLabels) {
                if ($entry.val -notmatch $shaPattern) {
                    if (-not $AllowLegacyShortSha -and $entry.val -match '^[a-fA-F0-9]{7,39}$') {
                        throw "CRITICAL PROVENANCE FAILURE: $imgRole image [$inspectTarget] label [$($entry.name)=$($entry.val)] uses a short SHA. Full 40-character Git SHA is required for production target."
                    }
                    throw "CRITICAL PROVENANCE FAILURE: $imgRole image [$inspectTarget] label [$($entry.name)=$($entry.val)] is missing valid Git commit revision label (expected 40-char hex SHA)."
                }
            }

            if ($presentRevLabels.Count -gt 1) {
                [string]$firstVal = $presentRevLabels[0].val.ToLower()
                foreach ($entry in $presentRevLabels) {
                    if ($entry.val.ToLower() -ne $firstVal) {
                        throw "CRITICAL PROVENANCE CONFLICT: $imgRole image [$inspectTarget] has conflicting revision labels ($($presentRevLabels[0].name)=$firstVal vs $($entry.name)=$($entry.val.ToLower()))."
                    }
                }
            }

            if ($ExpectedSourceRepository -and $sourceLabel) {
                [string]$normExpSrc = ($ExpectedSourceRepository.Trim().TrimEnd('/') -replace '\.git$', '').ToLower()
                if ($sourceLabel.ToLower() -ne $normExpSrc) {
                    throw "CRITICAL PROVENANCE MISMATCH: $imgRole image [$inspectTarget] org.opencontainers.image.source [$sourceLabel] does not match expected [$normExpSrc]."
                }
            }

            [string]$labelSha = if ($presentRevLabels.Count -gt 0) { $presentRevLabels[0].val.ToLower() } else { "" }
            if ($labelSha) {
                if ($AllowLegacyShortSha) {
                    if (-not $ExpectedGitSha.ToLower().StartsWith($labelSha) -and -not $labelSha.StartsWith($ExpectedGitSha.ToLower())) {
                        throw "CRITICAL PROVENANCE MISMATCH: $imgRole image [$inspectTarget] label Git SHA [$labelSha] does not match target release Git SHA [$ExpectedGitSha]."
                    }
                } else {
                    if ($ExpectedGitSha -notmatch '^[a-fA-F0-9]{40}$') {
                        throw "CRITICAL PROVENANCE FAILURE: ExpectedGitSha [$ExpectedGitSha] must be a full 40-character Git SHA (short SHA rejected for strict production target)."
                    }
                    if ($labelSha -ne $ExpectedGitSha.ToLower()) {
                        throw "CRITICAL PROVENANCE MISMATCH: $imgRole image [$inspectTarget] label Git SHA [$labelSha] does not match target release Git SHA [$ExpectedGitSha]."
                    }
                }
            }
        }

        # Registry provenance & immutable RepoDigests verification when digest or RegistryInspector is present
        if ($RegistryInspector) {
            [string]$regRaw = ""
            try {
                $regRaw = (& $RegistryInspector $inspectTarget | Out-String).Trim()
            } catch {
                throw "CRITICAL PROVENANCE FAILURE: Registry provenance inspection failed for $imgRole image [$inspectTarget]: $_"
            }
            if ([string]::IsNullOrWhiteSpace($regRaw)) {
                throw "CRITICAL PROVENANCE FAILURE: Registry provenance inspection returned empty payload for $imgRole image [$inspectTarget]."
            }
            $regObj = $null
            try {
                $regObj = $regRaw | ConvertFrom-Json
            } catch {
                throw "CRITICAL PROVENANCE FAILURE: Registry provenance payload corrupted for $imgRole image [$inspectTarget]: $_"
            }
            if ($img.ExpectedDigest -and $regObj.PSObject.Properties['digest'] -and $regObj.digest) {
                if (([string]$regObj.digest).ToLower() -ne $img.ExpectedDigest.ToLower()) {
                    throw "CRITICAL PROVENANCE MISMATCH: Registry digest [$($regObj.digest)] for $imgRole image [$inspectTarget] does not match expected [$($img.ExpectedDigest)]."
                }
            }
            if ($regObj.PSObject.Properties['labels'] -and $regObj.labels) {
                $regRev = if ($regObj.labels.PSObject.Properties['org.opencontainers.image.revision']) { ([string]$regObj.labels.'org.opencontainers.image.revision').Trim().ToLower() } else { "" }
                $regGms = if ($regObj.labels.PSObject.Properties['com.gms.git-sha']) { ([string]$regObj.labels.'com.gms.git-sha').Trim().ToLower() } else { "" }
                $regSrc = if ($regObj.labels.PSObject.Properties['org.opencontainers.image.source']) { ([string]$regObj.labels.'org.opencontainers.image.source').Trim().TrimEnd('/') -replace '\.git$', '' } else { "" }
                if (-not $regRev -or -not $regGms -or -not $regSrc) {
                    throw "CRITICAL PROVENANCE FAILURE: Registry $imgRole image [$inspectTarget] missing required OCI/GMS provenance labels (revision, com.gms.git-sha, source)."
                }
                if ($regRev -ne $regGms) {
                    throw "CRITICAL PROVENANCE CONFLICT: Registry $imgRole image [$inspectTarget] conflicting labels (revision=$regRev vs com.gms.git-sha=$regGms)."
                }
                if (-not $AllowLegacyShortSha -and $regRev -ne $normExpectedGitSha) {
                    throw "CRITICAL PROVENANCE MISMATCH: Registry $imgRole image [$inspectTarget] revision [$regRev] does not match expected Git SHA [$normExpectedGitSha]."
                }
                if ($ExpectedSourceRepository -and $regSrc.ToLower() -ne ($ExpectedSourceRepository.Trim().TrimEnd('/') -replace '\.git$', '').ToLower()) {
                    throw "CRITICAL PROVENANCE MISMATCH: Registry $imgRole image [$inspectTarget] source [$regSrc] does not match expected repository [$ExpectedSourceRepository]."
                }
            } elseif ($RequireImageLabels) {
                throw "CRITICAL PROVENANCE FAILURE: Registry $imgRole image [$inspectTarget] returned no provenance labels."
            }
        } elseif (-not $ImageInspector -and $RequireImageLabels -and $img.ExpectedDigest -and $img.ExpectedDigest -match '^sha256:[a-fA-F0-9]{64}$') {
            # Verify pulled image's actual RepoDigests contains the exact expected immutable digest
            [string]$repoDigestsRaw = (& docker inspect --format '{{json .RepoDigests}}' $inspectTarget 2>$null | Out-String).Trim()
            if ($LASTEXITCODE -ne 0 -or -not $repoDigestsRaw) {
                throw "CRITICAL PROVENANCE FAILURE: Unable to read RepoDigests for $imgRole image [$inspectTarget]."
            }
            $repoDigests = $repoDigestsRaw | ConvertFrom-Json
            if (-not ($repoDigests | Where-Object { ([string]$_).ToLower() -eq $inspectTarget.ToLower() })) {
                throw "CRITICAL PROVENANCE MISMATCH: Local image [$inspectTarget] RepoDigests $repoDigestsRaw does not contain exact digest [$inspectTarget]."
            }
        }
    }
    return $true
}

function Assert-TransactionDrain {
    param(
        [Parameter(Mandatory=$true)]
        [string]$DbContainer,
        [Parameter(Mandatory=$false)]
        [int]$TimeoutSeconds = 20,
        [Parameter(Mandatory=$false)]
        [scriptblock]$QueryExecutor = $null,
        [Parameter(Mandatory=$false)]
        [string]$DatabaseName = 'gms',
        [Parameter(Mandatory=$false)]
        [string]$PostgresUser = 'postgres',
        [Parameter(Mandatory=$false)]
        [string]$PostgresPassword = ''
    )
    [int]$elapsed = 0
    [int]$remainingTx = 0
    [bool]$drained = $false
    $safeDb = $DatabaseName.Replace("'", "''")
    $drainSql = "SELECT count(*) FROM pg_stat_activity WHERE datname = '$safeDb' AND state IN ('active', 'idle in transaction', 'idle in transaction (aborted)') AND pid <> pg_backend_pid();"

    while ($elapsed -lt $TimeoutSeconds) {
        [string]$txRaw = ""
        try {
            [int]$execCode = 0
            if ($QueryExecutor) {
                $txRaw = (& $QueryExecutor $DbContainer $drainSql | Out-String).Trim()
            } else {
                $drainEnv = @{}
                if (-not [string]::IsNullOrWhiteSpace($PostgresPassword)) { $drainEnv['PGPASSWORD'] = $PostgresPassword }
                $drainRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', $DbContainer, 'psql', '-h', '127.0.0.1', '-t', '-A', '-U', $PostgresUser, '-d', $DatabaseName, '-c', $drainSql) -Environment $drainEnv -TimeoutMs 15000
                $txRaw = $drainRes.Stdout.Trim()
                $execCode = [int]$drainRes.ExitCode
                if ($execCode -ne 0 -and -not $txRaw) {
                    $txRaw = ConvertTo-GmsRedactedDiagnostic -Text $drainRes.Stderr.Trim()
                }
            }
            if ($execCode -eq 0 -and [int]::TryParse($txRaw, [ref]$remainingTx)) {
                if ($remainingTx -eq 0) {
                    $drained = $true
                    return $true
                }
                Write-Host "  Waiting for $remainingTx active/idle-in-transaction connections to drain ($elapsed/${TimeoutSeconds}s)..." -ForegroundColor Yellow
            } else {
                throw "Database drain query execution returned code ${execCode}: $txRaw"
            }
        } catch {
            throw "CRITICAL TRANSACTION DRAIN FAILURE: Cannot verify transaction drain status on PostgreSQL container [$DbContainer]: $_"
        }
        Start-Sleep -Seconds 2
        $elapsed += 2
    }

    if (-not $drained) {
        throw "CRITICAL TRANSACTION DRAIN FAILURE: Database transaction drain timed out after ${TimeoutSeconds}s! Still $remainingTx active/uncommitted transactions present. Aborting deployment before migration."
    }
    return $true
}

function Resolve-PredeployBackupManifest {
    param(
        [Parameter(Mandatory=$true)]
        [string]$FreshBackupId,
        [Parameter(Mandatory=$true)]
        [string]$BackupDir
    )
    if (-not $FreshBackupId -or $FreshBackupId -eq "NONE") {
        throw "CRITICAL BACKUP INTEGRITY VIOLATION: Invalid or empty fresh backup ID specified."
    }

    [string]$cleanId = $FreshBackupId.Replace('BKP-', '')
    [string]$expectedFile = "gms_${cleanId}_manifest.json"
    [string]$exactPath = Join-Path $BackupDir $expectedFile
    [string]$resolvedPath = ""

    if (Test-Path -Path $exactPath -PathType Leaf) {
        $resolvedPath = $exactPath
    } else {
        [string]$pointerFile = Join-Path $BackupDir "latest-predeploy.json"
        if (Test-Path -Path $pointerFile -PathType Leaf) {
            [object]$ptrObj = $null
            try {
                $ptrObj = Get-Content -Path $pointerFile -Raw | ConvertFrom-Json
            } catch {
                throw "CRITICAL BACKUP INTEGRITY VIOLATION: Failed parsing latest-predeploy.json pointer: $_"
            }
            if ($ptrObj.backupId -ne $FreshBackupId) {
                throw "CRITICAL BACKUP INTEGRITY VIOLATION: latest-predeploy.json points to stale backup [$($ptrObj.backupId)], expected fresh backup [$FreshBackupId]. Stale pointer rejected."
            }
            if ($ptrObj.manifestFile) {
                [string]$cand = Join-Path $BackupDir $ptrObj.manifestFile
                if (Test-Path -Path $cand -PathType Leaf) {
                    $resolvedPath = $cand
                }
            }
        }
    }

    if (-not $resolvedPath -or (-not (Test-Path -Path $resolvedPath -PathType Leaf))) {
        throw "CRITICAL PREFLIGHT FAILURE: Fresh pre-deployment backup [$FreshBackupId] manifest could not be bound or verified on host storage ($BackupDir). Aborting deployment before migration."
    }

    [object]$parsedMan = $null
    try {
        $parsedMan = Get-Content -Path $resolvedPath -Raw | ConvertFrom-Json
    } catch {
        throw "CRITICAL BACKUP INTEGRITY VIOLATION: Failed parsing pre-deployment backup manifest at [$resolvedPath]: $_"
    }

    if ($parsedMan.backupId -ne $FreshBackupId) {
        throw "CRITICAL BACKUP INTEGRITY VIOLATION: Pre-deployment manifest backupId mismatch! Expected fresh: $FreshBackupId, Found in manifest: $($parsedMan.backupId)"
    }

    return $resolvedPath
}

function Resolve-GmsSmokeTargetUrls {
    param(
        [Parameter(Mandatory = $false)][System.Collections.IDictionary]$Spec = $null,
        [Parameter(Mandatory = $false)][string]$EnvPath = ''
    )
    $dotEnvMap = @{}
    if ($EnvPath -and (Test-Path -LiteralPath $EnvPath -PathType Leaf)) {
        $dotEnvMap = Read-GmsDotEnv -EnvFilePath $EnvPath
    }
    [string]$apiUrl = [string]$env:PROD_API_URL
    [string]$feUrl  = [string]$env:PROD_FRONTEND_URL
    [string]$cors   = [string]$env:CORS_ORIGIN

    if ($Spec -and $Spec.Contains('gateway')) {
        $gwMode = [string]$Spec['gateway']['mode']
        $gwPort = if ($Spec['gateway']['httpPort']) { [int]$Spec['gateway']['httpPort'] } else { 8080 }
        if ($gwMode -in @('frontend-http-8080', 'nginx-proxy-existing-http-8080')) {
            if ([string]::IsNullOrWhiteSpace($apiUrl)) { $apiUrl = "http://127.0.0.1:${gwPort}" }
            if ([string]::IsNullOrWhiteSpace($feUrl))  { $feUrl  = "http://127.0.0.1:${gwPort}" }
        }
        if ([string]::IsNullOrWhiteSpace($cors)) {
            if ($dotEnvMap.Contains('CORS_ORIGIN') -and -not [string]::IsNullOrWhiteSpace([string]$dotEnvMap['CORS_ORIGIN'])) {
                $cors = ([string]$dotEnvMap['CORS_ORIGIN']).Split(',')[0].Trim()
            } elseif ($Spec['gateway'].Contains('officialOrigin') -and -not [string]::IsNullOrWhiteSpace([string]$Spec['gateway']['officialOrigin'])) {
                $cors = [string]$Spec['gateway']['officialOrigin']
            } elseif ($gwMode -in @('frontend-http-8080', 'nginx-proxy-existing-http-8080')) {
                $cors = "http://127.0.0.1:${gwPort}"
            }
        }
    } elseif ([string]::IsNullOrWhiteSpace($cors) -and $dotEnvMap.Contains('CORS_ORIGIN') -and -not [string]::IsNullOrWhiteSpace([string]$dotEnvMap['CORS_ORIGIN'])) {
        $cors = ([string]$dotEnvMap['CORS_ORIGIN']).Split(',')[0].Trim()
    }

    return [PSCustomObject]@{
        ApiUrl     = $apiUrl
        FrontendUrl = $feUrl
        CorsOrigin = $cors
    }
}

function Assert-StrictSmokeGate {
    param(
        [string]$PhaseTitle = "Post-Deployment",
        [string]$NodeBinary = ""
    )
    [string]$SmokeScript = Join-Path $PSScriptRoot "prod-smoke-readonly.js"
    [string]$SmokeEvidenceFile = Join-Path $EffectiveStateRoot "artifacts\release-proof\prod-smoke-evidence.json"

    $toolchain = Assert-GmsSmokeToolchainReady -SmokeScriptPath $SmokeScript -NodeBinaryPath $(if ($NodeBinary) { $NodeBinary } else { $script:VerifiedNodeBinary })
    $script:VerifiedNodeBinary = $toolchain.NodeBinary

    $resolvedSmokeUrls = Resolve-GmsSmokeTargetUrls -Spec $script:LoadedRuntimeSpec -EnvPath $EffectiveEnvFilePath
    [string]$prevApiUrl  = $env:PROD_API_URL
    [string]$prevFeUrl   = $env:PROD_FRONTEND_URL
    [string]$prevCors    = $env:CORS_ORIGIN
    if ($resolvedSmokeUrls.ApiUrl)     { $env:PROD_API_URL = $resolvedSmokeUrls.ApiUrl }
    if ($resolvedSmokeUrls.FrontendUrl){ $env:PROD_FRONTEND_URL = $resolvedSmokeUrls.FrontendUrl }
    if ($resolvedSmokeUrls.CorsOrigin) { $env:CORS_ORIGIN = $resolvedSmokeUrls.CorsOrigin }

    Write-Host "[GMS RELEASE GATE] Executing $PhaseTitle non-mutating strict smoke verification (--require-passed, API=$($env:PROD_API_URL), Origin=$($env:CORS_ORIGIN))..." -ForegroundColor Cyan
    if (Test-Path $SmokeEvidenceFile) {
        Remove-Item $SmokeEvidenceFile -Force -ErrorAction SilentlyContinue
    }

    [string]$prevSmokeOut = $env:SMOKE_EVIDENCE_PATH
    $env:SMOKE_EVIDENCE_PATH = $SmokeEvidenceFile
    [int]$smokeExit = 1
    [string]$smokeOutputText = ""
    try {
        $smokeProc = Invoke-GmsNativeProcess -FilePath $script:VerifiedNodeBinary -ArgumentList @($SmokeScript, '--require-passed')
        $smokeExit = [int]$smokeProc.ExitCode
        $smokeOutputText = ($smokeProc.Stdout + $(if ($smokeProc.Stderr) { "`n" + $smokeProc.Stderr } else { "" })).Trim()
        if ($smokeOutputText) {
            Write-Host (ConvertTo-GmsRedactedDiagnostic -Text $smokeOutputText)
        }
    } finally {
        $env:SMOKE_EVIDENCE_PATH = $prevSmokeOut
        if ([string]::IsNullOrEmpty($prevApiUrl)) { Remove-Item Env:PROD_API_URL -ErrorAction SilentlyContinue } else { $env:PROD_API_URL = $prevApiUrl }
        if ([string]::IsNullOrEmpty($prevFeUrl))  { Remove-Item Env:PROD_FRONTEND_URL -ErrorAction SilentlyContinue } else { $env:PROD_FRONTEND_URL = $prevFeUrl }
        if ([string]::IsNullOrEmpty($prevCors))   { Remove-Item Env:CORS_ORIGIN -ErrorAction SilentlyContinue } else { $env:CORS_ORIGIN = $prevCors }
    }
    if ($smokeExit -ne 0) {
        throw "$PhaseTitle smoke verification FAILED with exit code $smokeExit! Traffic remains frozen in maintenance mode. Detail: $(ConvertTo-GmsRedactedDiagnostic -Text $smokeOutputText)"
    }

    # Strictly require proven PASSED verdict from evidence artifact
    if (-not (Test-Path $SmokeEvidenceFile)) {
        throw "CRITICAL RELEASE GATE BLOCKED: Smoke test exited 0 but evidence artifact was not generated at $SmokeEvidenceFile. Traffic cannot be unfrozen without verified proof."
    }

    try {
        $smokeEvidenceObj = Get-Content $SmokeEvidenceFile -Raw | ConvertFrom-Json
        if ($smokeEvidenceObj.overallVerdict -ne "PASSED") {
            throw "CRITICAL RELEASE GATE BLOCKED: Smoke evidence verdict is '$($smokeEvidenceObj.overallVerdict)', NOT 'PASSED'. Traffic remains strictly frozen in maintenance mode."
        }
        Write-Host "  [PASS] $PhaseTitle smoke test verdict verified PASSED (100% of required & authenticated probes)." -ForegroundColor Green
        return $true
    } catch {
        throw "CRITICAL RELEASE GATE BLOCKED: Failed validating smoke test evidence verdict: $_"
    }
}

function Get-GmsDbInstallationUuid {
    param(
        [string]$DbContainer,
        [string]$EnvPath
    )
    if ([string]::IsNullOrWhiteSpace($DbContainer)) { return "" }
    $envMap = Read-GmsDotEnv -EnvFilePath $EnvPath
    [string]$pgUser = if ($envMap -and $envMap.Contains('POSTGRES_USER') -and -not [string]::IsNullOrWhiteSpace([string]$envMap['POSTGRES_USER'])) { [string]$envMap['POSTGRES_USER'] } else { "postgres" }
    [string]$pgDb = if ($envMap -and $envMap.Contains('POSTGRES_DB') -and -not [string]::IsNullOrWhiteSpace([string]$envMap['POSTGRES_DB'])) { [string]$envMap['POSTGRES_DB'] } else { "gms" }
    [string]$pgPass = if ($envMap -and $envMap.Contains('POSTGRES_PASSWORD')) { [string]$envMap['POSTGRES_PASSWORD'] } else { "" }
    $dockerExe = if (-not [string]::IsNullOrWhiteSpace($script:VerifiedDockerBinary)) { $script:VerifiedDockerBinary } else { "docker" }
    $sql = "SELECT COALESCE((SELECT value FROM ""AppSetting"" WHERE key IN ('GMS_INSTALLATION_UUID', 'INSTALLATION_UUID') LIMIT 1), '');"
    try {
        $prevErr = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        if (-not [string]::IsNullOrWhiteSpace($pgPass)) {
            $raw = ($sql | & $dockerExe exec -i -e "PGPASSWORD=$pgPass" $DbContainer psql -t -A -U $pgUser -d $pgDb 2>$null | Out-String).Trim()
        } else {
            $raw = ($sql | & $dockerExe exec -i $DbContainer psql -t -A -U $pgUser -d $pgDb 2>$null | Out-String).Trim()
        }
        $ErrorActionPreference = $prevErr
        if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($raw)) {
            return ($raw -split "`r?`n")[0].Trim()
        }
    } catch {}
    return ""
}

function Execute-Rollback {
    param(
        [string]$PrevTag,
        [string]$PrevBackendDig,
        [string]$PrevFrontendDig,
        [string]$PrevMigratorDig,
        [string]$CompFile,
        [string]$ProjName = "aplikasigatemanagementsystem",
        [bool]$IsStrictProd = $false,
        [string]$RollbackManifestPath = "",
        [bool]$RequireDbRollback = $false,
        [bool]$EnforceNginx = $false,
        [string]$BackendRepo = $BackendRepository,
        [string]$FrontendRepo = $FrontendRepository,
        [string]$MigratorRepo = $MigratorRepository
    )
    Write-Host "[GMS AUTOMATED ROLLBACK] Initiating schema-aware coordinated rollback sequence to previous stable release tag: [$PrevTag]..." -ForegroundColor Magenta

    # --------------------------------------------------------------------------
    # GMS SINGLE RECOVERY ORCHESTRATOR (PHASED EXECUTION - P1-03)
    # --------------------------------------------------------------------------
    # Phase 1: PRECHECK
    Write-Host "[GMS RECOVERY ORCHESTRATOR - PHASE: PRECHECK] Validating rollback prerequisites and image digests..." -ForegroundColor Magenta
    if ($IsStrictProd -or $RequireDigest) {
        if (-not $PrevBackendDig -or -not $PrevFrontendDig -or -not $PrevMigratorDig) {
            throw "[GMS IMMUTABILITY VIOLATION] Rollback aborted! Production rollback requires explicit SHA-256 digests for ALL previous images (PreviousBackendDigest, PreviousFrontendDigest, and PreviousMigratorDigest). Refusing to fall back to unverified tags."
        }
        if ($PrevBackendDig -notmatch '^sha256:[a-fA-F0-9]{64}$' -or
            $PrevFrontendDig -notmatch '^sha256:[a-fA-F0-9]{64}$' -or
            $PrevMigratorDig -notmatch '^sha256:[a-fA-F0-9]{64}$'
        ) {
            throw "[GMS IMMUTABILITY VIOLATION] Rollback aborted! Production rollback requires valid 64-hex SHA-256 digests (format 'sha256:<64 hex chars>') for ALL previous images. Invalid digest format rejected."
        }
    }

    $rbContext = Get-GmsOrchestratorContext -Mode $RuntimeMode -Proj $ProjName -Comp $CompFile
    [void](Invoke-GmsRuntimePreflight -Context $rbContext)

    # Pre-mutation fail-closed checks BEFORE stopping writers or touching DB:
    # 1. Reconcile recovery resume state (rejects RESTORING / UPLOADS_PROMOTING / unverified RESTORED unconditionally)
    $resumePlan = Resolve-GmsRecoveryResumePlan -WorkspaceRoot $EffectiveStateRoot -OperationId $script:CurrentOperationId -RollbackManifestPath $RollbackManifestPath -RequireDbRollback:$RequireDbRollback
    Write-Host "[GMS RECOVERY ORCHESTRATOR] Resume Plan: Mode=$($resumePlan.Mode), SkipDatabaseRestore=$($resumePlan.SkipDatabaseRestore), OpId=$($resumePlan.RecoveryOperationId)" -ForegroundColor Cyan

    # 2. Validate host Node.js binary & prod-smoke-readonly.js syntax BEFORE any DB/container mutation
    $smokeScriptPath = Join-Path $PSScriptRoot "prod-smoke-readonly.js"
    $toolchainCheck = Assert-GmsSmokeToolchainReady -SmokeScriptPath $smokeScriptPath
    $script:VerifiedNodeBinary = $toolchainCheck.NodeBinary
    Write-Host "  [PRECHECK] Node.js verified: $($toolchainCheck.NodeVersion) ($($toolchainCheck.NodeBinary))" -ForegroundColor Green

    # 3. Validate smoke auth readiness (valid unexpired token OR authorized -AllowRecoveryAuthBootstrap + credentials) BEFORE any DB mutation
    $effBackendImgRef = if ($PrevBackendDig) { "${BackendRepo}@$PrevBackendDig" } else { "${BackendRepo}:$PrevTag" }
    $effFrontendImgRef = if ($PrevFrontendDig) { "${FrontendRepo}@$PrevFrontendDig" } else { "${FrontendRepo}:$PrevTag" }
    $effMigratorImgRef = if ($PrevMigratorDig) { "${MigratorRepo}@$PrevMigratorDig" } else { "${MigratorRepo}:$PrevTag" }

    if (-not (Verify-Image-Exists -Tag $PrevTag -BackendDig $PrevBackendDig -FrontendDig $PrevFrontendDig -MigratorDig $PrevMigratorDig -BackendRepo $BackendRepo -FrontendRepo $FrontendRepo -MigratorRepo $MigratorRepo)) {
        throw "Previous release image set [${BackendRepo}:$PrevTag, ${FrontendRepo}:$PrevTag, ${MigratorRepo}:$PrevTag] does not exist locally. Cannot perform safe rollback."
    }

    $effSmokeToken = if (-not [string]::IsNullOrWhiteSpace($SmokeAccessToken)) { $SmokeAccessToken } else { [string]$env:SMOKE_ACCESS_TOKEN }
    $effSmokeUser = if (-not [string]::IsNullOrWhiteSpace($SmokeOperatorUser)) { $SmokeOperatorUser } else { [string]$env:SMOKE_OPERATOR_USER }
    $effSmokePass = if (-not [string]::IsNullOrWhiteSpace($SmokeOperatorPassword)) { $SmokeOperatorPassword } else { [string]$env:SMOKE_OPERATOR_PASSWORD }
    $dockerBinForAuth = if (-not [string]::IsNullOrWhiteSpace($script:VerifiedDockerBinary)) { $script:VerifiedDockerBinary } else { 'docker' }
    $authReady = Assert-GmsSmokeAuthReadiness `
        -SmokeAccessToken $effSmokeToken `
        -AllowRecoveryAuthBootstrap ([bool]$AllowRecoveryAuthBootstrap) `
        -SmokeOperatorUser $effSmokeUser `
        -SmokeOperatorPassword $effSmokePass `
        -IsRollbackOrRecover $true `
        -PreviousBackendImageRef $effBackendImgRef `
        -DbContainer $EffectiveDbContainerName `
        -EnvFilePath $EffectiveEnvFilePath `
        -DockerBinary $dockerBinForAuth
    Write-Host "  [PRECHECK] Smoke authentication readiness verified (Mode=$($authReady.Mode), Role=$($authReady.Role)) [PASS]" -ForegroundColor Green

    [string]$preFreezeLedgerUuid = ""
    $preFreezeLedger = Get-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot
    if ($preFreezeLedger -and $preFreezeLedger.PSObject.Properties['dbInstallationUuid'] -and -not [string]::IsNullOrWhiteSpace([string]$preFreezeLedger.dbInstallationUuid)) {
        $preFreezeLedgerUuid = [string]$preFreezeLedger.dbInstallationUuid
    }
    [string]$resolvedInstallUuid = $ExpectedInstallationUuid
    if ([string]::IsNullOrWhiteSpace($resolvedInstallUuid) -and -not [string]::IsNullOrWhiteSpace($script:CapturedDbInstallUuid)) {
        $resolvedInstallUuid = $script:CapturedDbInstallUuid
    }
    if ([string]::IsNullOrWhiteSpace($resolvedInstallUuid) -and -not [string]::IsNullOrWhiteSpace($preFreezeLedgerUuid)) {
        $resolvedInstallUuid = $preFreezeLedgerUuid
    }
    if ([string]::IsNullOrWhiteSpace($resolvedInstallUuid) -and $script:LoadedRuntimeSpec -and $script:LoadedRuntimeSpec.Contains('installationUuid') -and -not [string]::IsNullOrWhiteSpace([string]$script:LoadedRuntimeSpec['installationUuid'])) {
        $resolvedInstallUuid = [string]$script:LoadedRuntimeSpec['installationUuid']
    }

    # Phase 2: FREEZE & WRITER SHUTDOWN
    Write-Host "[GMS RECOVERY ORCHESTRATOR - PHASE: FREEZE] Freezing ingress traffic and stopping data writer containers..." -ForegroundColor Magenta
    if (-not (Test-Path -Path $MaintDir -PathType Container)) {
        New-Item -Path $MaintDir -ItemType Directory -Force | Out-Null
    }
    Set-Content -Path $MaintActive -Value "MAINTENANCE_ACTIVE_ROLLBACK" -Encoding utf8
    Set-Content -Path (Join-Path $EffectiveStateRoot "maintenance.flag") -Value "MAINTENANCE_ACTIVE_ROLLBACK" -Encoding utf8
    [void](Write-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot -Operation 'Rollback' -Phase 'FREEZE_WRITERS' -OperationId $script:CurrentOperationId -PreviousReleaseSha $PrevTag -TargetReleaseTag $PrevTag -RuntimeMode $RuntimeMode -PreviousDigests @{ backend = $PrevBackendDig; frontend = $PrevFrontendDig; migrator = $PrevMigratorDig } -RuntimeSpecPath $EffectiveRuntimeSpecPath -RollbackManifestPath $RollbackManifestPath -MutationStarted $true -MigrationStarted ($RequireDbRollback -or $resumePlan.SkipDatabaseRestore) -DbInstallationUuid $resolvedInstallUuid -Checkpoints $(if ($resumePlan.SkipDatabaseRestore) { @{ dbRestoreVerified = $true } } else { $null }))

    # Stop writer services before any database restoration or verification resume
    Write-Host "  Stopping backend and migrator containers to ensure zero in-flight database mutations..." -ForegroundColor Cyan
    [void](Invoke-GmsRuntimeStopWriters -Context $rbContext -ForceKillIfStillRunning -WarnOnlyOnStopError)

    [bool]$RollbackSucceeded = $false
    [bool]$SmokePassedVerdictProven = $false
    [bool]$mintedRecoverySmokeToken = $false

    try {
        # Phase 3: RESTORE_REQUIRED / RESTORE_DONE / VERIFICATION_ONLY_RESUME (EXACTLY ONCE)
        if ($resumePlan.SkipDatabaseRestore) {
            Write-Host "[GMS RECOVERY ORCHESTRATOR - PHASE: VERIFICATION_ONLY_RESUME] Database restore already VERIFIED ($($resumePlan.Reason)). Skipping database restore (0 additional restores)." -ForegroundColor Green
            [void](Write-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot -Operation 'Rollback' -Phase 'DB_RESTORED' -OperationId $script:CurrentOperationId -PreviousReleaseSha $PrevTag -TargetReleaseTag $PrevTag -RuntimeMode $RuntimeMode -RollbackManifestPath $RollbackManifestPath -MutationStarted $true -MigrationStarted $true -Checkpoints @{ dbRestoreVerified = $true })
            # Enforce security postcondition: GMS_RESTORE_ALLOWED must remain FALSE during verification-only resume
            if (-not [string]::IsNullOrWhiteSpace($EffectiveDbContainerName)) {
                $rstEnv = Read-GmsDotEnv -EnvFilePath $EffectiveEnvFilePath
                $rstPgUser = if ($rstEnv.Contains('POSTGRES_USER') -and -not [string]::IsNullOrWhiteSpace([string]$rstEnv['POSTGRES_USER'])) { [string]$rstEnv['POSTGRES_USER'] } else { 'postgres' }
                $rstPgDb = if ($rstEnv.Contains('POSTGRES_DB') -and -not [string]::IsNullOrWhiteSpace([string]$rstEnv['POSTGRES_DB'])) { [string]$rstEnv['POSTGRES_DB'] } else { 'gms' }
                $rstPgPass = if ($rstEnv.Contains('POSTGRES_PASSWORD')) { [string]$rstEnv['POSTGRES_PASSWORD'] } else { '' }
                $rstCheckEnv = @{}
                if ($rstPgPass) { $rstCheckEnv['PGPASSWORD'] = $rstPgPass }
                $rstResetSql = "UPDATE ""AppSetting"" SET value = 'FALSE' WHERE key IN ('GMS_RESTORE_ALLOWED','RESTORE_ALLOWED') AND UPPER(value) <> 'FALSE';"
                [void](Invoke-GmsNativeProcess -FilePath $dockerBinForAuth -ArgumentList @('exec', '-i', $EffectiveDbContainerName, 'psql', '-U', $rstPgUser, '-d', $rstPgDb, '-v', 'ON_ERROR_STOP=1') -Environment $rstCheckEnv -StandardInput ($rstResetSql + "`n") -TimeoutMs 15000 -RequireCompleteStandardInput)
            }
        } elseif ($RequireDbRollback -or ($RollbackManifestPath -and (Test-Path -Path $RollbackManifestPath -PathType Leaf))) {
            if ($script:DbRestoreExecuted) {
                throw "[CRITICAL RECOVERY VIOLATION] Duplicate database restore rejected! A restore operation has already been executed in this recovery sequence."
            }
            if (-not $RollbackManifestPath -or -not (Test-Path -Path $RollbackManifestPath -PathType Leaf)) {
                throw "[CRITICAL ROLLBACK FAILURE] Pre-deployment backup manifest ($RollbackManifestPath) was not found on host storage! Cannot perform safe rollback without DB restoration. Traffic remains frozen in maintenance mode."
            }

            Write-Host "[GMS RECOVERY ORCHESTRATOR - PHASE: RESTORE_REQUIRED] Executing single authoritative database & attachment restore via operator plane ($RollbackManifestPath, Op=$($script:CurrentOperationId))..." -ForegroundColor Yellow
            $RestoreScript = Join-Path $PSScriptRoot "gms-production-restore.ps1"
            $rbDotEnv = Read-GmsDotEnv -EnvFilePath $EffectiveEnvFilePath
            $restoreParams = @{
                ManifestPath           = $RollbackManifestPath
                LiveContainer          = $EffectiveDbContainerName
                RecoveryOperationId    = $script:CurrentOperationId
                Force                  = $true
                PreserveMaintenanceFlag = $true
                ManagedByOrchestrator  = $true
            }
            if ($rbDotEnv -and $rbDotEnv.Contains('POSTGRES_USER') -and -not [string]::IsNullOrWhiteSpace([string]$rbDotEnv['POSTGRES_USER'])) {
                $restoreParams['PgUser'] = [string]$rbDotEnv['POSTGRES_USER']
            }
            if ($rbDotEnv -and $rbDotEnv.Contains('POSTGRES_PASSWORD') -and -not [string]::IsNullOrWhiteSpace([string]$rbDotEnv['POSTGRES_PASSWORD'])) {
                $restoreParams['PgPass'] = [string]$rbDotEnv['POSTGRES_PASSWORD']
            }
            if ($rbDotEnv -and $rbDotEnv.Contains('POSTGRES_DB') -and -not [string]::IsNullOrWhiteSpace([string]$rbDotEnv['POSTGRES_DB'])) {
                $restoreParams['LiveDbName'] = [string]$rbDotEnv['POSTGRES_DB']
            }
            if ($script:LoadedRuntimeSpec) {
                if ($script:LoadedRuntimeSpec.Contains('environmentId') -and -not [string]::IsNullOrWhiteSpace([string]$script:LoadedRuntimeSpec['environmentId'])) {
                    $restoreParams['ExpectedEnvironmentId'] = [string]$script:LoadedRuntimeSpec['environmentId']
                }
                if ($script:LoadedRuntimeSpec['volumes'].Contains('uploads') -and $script:LoadedRuntimeSpec['volumes']['uploads']['type'] -eq 'volume') {
                    $restoreParams['UploadsVolumeName'] = [string]$script:LoadedRuntimeSpec['resolvedVolumes']['uploads']['source']
                }
            }
            if (-not [string]::IsNullOrWhiteSpace($resolvedInstallUuid)) {
                $restoreParams['ExpectedInstallationUuid'] = $resolvedInstallUuid
            }
            if ($EffectiveStateRoot -ne $WorkspaceRoot) {
                $restoreParams['MaintenanceDir'] = $MaintDir
                $restoreParams['UploadsDirectory'] = (Join-Path $EffectiveStateRoot 'uploads')
                $restoreParams['LogDirectory'] = (Join-Path $EffectiveStateRoot 'artifacts\logs')
            }
            [string]$prevBkpSecretEnv = $env:BACKUP_SIGNATURE_SECRET
            if (-not $env:BACKUP_SIGNATURE_SECRET -and $rbDotEnv -and $rbDotEnv.Contains('BACKUP_SIGNATURE_SECRET')) {
                $env:BACKUP_SIGNATURE_SECRET = [string]$rbDotEnv['BACKUP_SIGNATURE_SECRET']
            }
            try {
                & $RestoreScript @restoreParams
                [int]$restoreExit = $LASTEXITCODE
            } finally {
                $env:BACKUP_SIGNATURE_SECRET = $prevBkpSecretEnv
            }
            if ($restoreExit -ne 0) {
                throw "[CRITICAL ROLLBACK FAILURE] Coordinated database restore failed with exit code $restoreExit during rollback! Refusing to boot old application on unverified schema."
            }
            $script:DbRestoreExecuted = $true
            [void](Write-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot -Operation 'Rollback' -Phase 'DB_RESTORED' -OperationId $script:CurrentOperationId -PreviousReleaseSha $PrevTag -TargetReleaseTag $PrevTag -RuntimeMode $RuntimeMode -RollbackManifestPath $RollbackManifestPath -MutationStarted $true -MigrationStarted $true -Checkpoints @{ dbRestoreVerified = $true })
            Write-Host "[GMS RECOVERY ORCHESTRATOR - PHASE: RESTORE_DONE] Authoritative single database restore completed & checkpointed." -ForegroundColor Green
        } else {
            Write-Host "[GMS RECOVERY ORCHESTRATOR - PHASE: RESTORE_SKIPPED] Image-only rollback verified; schema restoration not required." -ForegroundColor Cyan
        }

        # Reconcile least-privilege database role ownership & grants after restore / resume (prevents post-restore permission denied for gms_app)
        $recRolesScript = Join-Path $PSScriptRoot "reconcile-production-db-roles.ps1"
        if (($RequireDbRollback -or $resumePlan.SkipDatabaseRestore) -and (Test-Path -LiteralPath $recRolesScript -PathType Leaf) -and -not [string]::IsNullOrWhiteSpace($EffectiveDbContainerName)) {
            $roleEnv = Read-GmsDotEnv -EnvFilePath $EffectiveEnvFilePath
            $hasAll5Passwords = (
                $roleEnv -and
                $roleEnv.Contains('POSTGRES_PASSWORD') -and -not [string]::IsNullOrWhiteSpace([string]$roleEnv['POSTGRES_PASSWORD']) -and
                $roleEnv.Contains('GMS_OWNER_PASSWORD') -and -not [string]::IsNullOrWhiteSpace([string]$roleEnv['GMS_OWNER_PASSWORD']) -and
                $roleEnv.Contains('GMS_APP_PASSWORD') -and -not [string]::IsNullOrWhiteSpace([string]$roleEnv['GMS_APP_PASSWORD']) -and
                $roleEnv.Contains('GMS_BACKUP_PASSWORD') -and -not [string]::IsNullOrWhiteSpace([string]$roleEnv['GMS_BACKUP_PASSWORD']) -and
                $roleEnv.Contains('GMS_RESTORE_PASSWORD') -and -not [string]::IsNullOrWhiteSpace([string]$roleEnv['GMS_RESTORE_PASSWORD'])
            )
            if ($hasAll5Passwords) {
                $rPgUser = if ($roleEnv.Contains('POSTGRES_USER') -and -not [string]::IsNullOrWhiteSpace([string]$roleEnv['POSTGRES_USER'])) { [string]$roleEnv['POSTGRES_USER'] } else { 'postgres' }
                $rPgDb = if ($roleEnv.Contains('POSTGRES_DB') -and -not [string]::IsNullOrWhiteSpace([string]$roleEnv['POSTGRES_DB'])) { [string]$roleEnv['POSTGRES_DB'] } else { 'gms' }
                $rOwnerUser = if ($roleEnv.Contains('GMS_OWNER_USER') -and -not [string]::IsNullOrWhiteSpace([string]$roleEnv['GMS_OWNER_USER'])) { [string]$roleEnv['GMS_OWNER_USER'] } else { 'gms_owner' }
                $rAppUser = if ($roleEnv.Contains('GMS_APP_USER') -and -not [string]::IsNullOrWhiteSpace([string]$roleEnv['GMS_APP_USER'])) { [string]$roleEnv['GMS_APP_USER'] } else { 'gms_app' }
                $rBkpUser = if ($roleEnv.Contains('GMS_BACKUP_USER') -and -not [string]::IsNullOrWhiteSpace([string]$roleEnv['GMS_BACKUP_USER'])) { [string]$roleEnv['GMS_BACKUP_USER'] } else { 'gms_backup' }
                $rRstUser = if ($roleEnv.Contains('GMS_RESTORE_USER') -and -not [string]::IsNullOrWhiteSpace([string]$roleEnv['GMS_RESTORE_USER'])) { [string]$roleEnv['GMS_RESTORE_USER'] } else { 'restore_operator' }
                Write-Host "[GMS RECOVERY ORCHESTRATOR] Reconciling least-privilege PostgreSQL role ownership & grants (gms_owner/gms_app/gms_backup)..." -ForegroundColor Cyan
                & $recRolesScript `
                    -Container $EffectiveDbContainerName `
                    -Database $rPgDb `
                    -PostgresUser $rPgUser `
                    -PostgresPassword ([string]$roleEnv['POSTGRES_PASSWORD']) `
                    -OwnerUser $rOwnerUser `
                    -OwnerPassword ([string]$roleEnv['GMS_OWNER_PASSWORD']) `
                    -AppUser $rAppUser `
                    -AppPassword ([string]$roleEnv['GMS_APP_PASSWORD']) `
                    -BackupUser $rBkpUser `
                    -BackupPassword ([string]$roleEnv['GMS_BACKUP_PASSWORD']) `
                    -RestoreUser $rRstUser `
                    -RestorePassword ([string]$roleEnv['GMS_RESTORE_PASSWORD']) `
                    -DockerBinary $dockerBinForAuth
                if ($LASTEXITCODE -ne 0) {
                    throw "Post-restore least-privilege database role reconciliation failed (Exit=$LASTEXITCODE)."
                }
            }
        }

        # Phase 4: IMAGE_SWITCH (operational container still mounts maintenance/active -> writes blocked 503)
        Write-Host "[GMS RECOVERY ORCHESTRATOR - PHASE: IMAGE_SWITCH] Switching stack to previous stable image digests..." -ForegroundColor Magenta
        $env:RELEASE_TAG = $PrevTag
        $env:BACKEND_IMAGE = if ($PrevBackendDig) { "${BackendRepo}@$PrevBackendDig" } else { "${BackendRepo}:$PrevTag" }
        $env:FRONTEND_IMAGE = if ($PrevFrontendDig) { "${FrontendRepo}@$PrevFrontendDig" } else { "${FrontendRepo}:$PrevTag" }
        $env:MIGRATOR_IMAGE = if ($PrevMigratorDig) { "${MigratorRepo}@$PrevMigratorDig" } else { "${MigratorRepo}:$PrevTag" }
        $rbContext['BackendImage'] = $env:BACKEND_IMAGE
        $rbContext['FrontendImage'] = $env:FRONTEND_IMAGE
        $rbContext['MigratorImage'] = $env:MIGRATOR_IMAGE

        Write-Host "[GMS RECOVERY ORCHESTRATOR] Booting previous stable release containers ($env:BACKEND_IMAGE, $env:FRONTEND_IMAGE) via $RuntimeMode..." -ForegroundColor Cyan
        [void](Invoke-GmsRuntimeDeployStack -Context $rbContext)
        [void](Write-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot -Operation 'Rollback' -Phase 'IMAGE_SWITCH' -OperationId $script:CurrentOperationId -PreviousReleaseSha $PrevTag -TargetReleaseTag $PrevTag -RuntimeMode $RuntimeMode -RollbackManifestPath $RollbackManifestPath -MutationStarted $true -MigrationStarted ($RequireDbRollback -or $resumePlan.SkipDatabaseRestore) -Checkpoints @{ imageSwitchCompleted = $true })

        # Phase 5: HEALTH_VERIFIED -> AUTH_BOOTSTRAPPED -> SMOKE_VERIFIED
        Write-Host "[GMS RECOVERY ORCHESTRATOR - PHASE: HEALTH_VERIFIED] Running watchdog health verification..." -ForegroundColor Magenta
        $WatchdogPath = Join-Path $PSScriptRoot "gms-autostart-watchdog.ps1"
        & $WatchdogPath -ComposeFilePath $CompFile -EnvFilePath $EffectiveEnvFilePath -RequireNginx:$EnforceNginx -ProjectName $ProjName -RuntimeMode $RuntimeMode -RuntimeSpecPath $EffectiveRuntimeSpecPath -StateRoot $EffectiveStateRoot -VerifyOnlyFromOrchestrator -OrchestratorOperationId $script:CurrentOperationId
        if ($LASTEXITCODE -ne 0) { throw "Rollback health check verification failed during post-deploy watchdog test." }
        [void](Write-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot -Operation 'Rollback' -Phase 'HEALTH_VERIFIED' -OperationId $script:CurrentOperationId -PreviousReleaseSha $PrevTag -TargetReleaseTag $PrevTag -RuntimeMode $RuntimeMode -RollbackManifestPath $RollbackManifestPath -MutationStarted $true -MigrationStarted ($RequireDbRollback -or $resumePlan.SkipDatabaseRestore) -Checkpoints @{ healthVerified = $true })

        if ([string]::IsNullOrWhiteSpace($env:SMOKE_ACCESS_TOKEN)) {
            if (-not [string]::IsNullOrWhiteSpace($SmokeAccessToken)) {
                $env:SMOKE_ACCESS_TOKEN = $SmokeAccessToken
            } elseif ($AllowRecoveryAuthBootstrap) {
                Write-Host "[GMS RECOVERY ORCHESTRATOR - PHASE: AUTH_BOOTSTRAPPED] Bootstrapping official smoke token via isolated db-net-only 8050dc6 container (operational maintenance stays active)..." -ForegroundColor Cyan
                $authResult = Invoke-GmsRecoverySmokeAuthBootstrap -Context $rbContext -BackendImageRef $effBackendImgRef -SmokeOperatorUser $effSmokeUser -SmokeOperatorPassword $effSmokePass
                $env:SMOKE_ACCESS_TOKEN = $authResult.AccessToken
                $mintedRecoverySmokeToken = $true
                Write-Host "  [PASS] Official isolated 8050dc6 login succeeded (role=$($authResult.Role), expires=$($authResult.ExpiresAtUtc)). Operational POST traffic remains frozen." -ForegroundColor Green
                [void](Write-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot -Operation 'Rollback' -Phase 'AUTH_BOOTSTRAPPED' -OperationId $script:CurrentOperationId -PreviousReleaseSha $PrevTag -TargetReleaseTag $PrevTag -RuntimeMode $RuntimeMode -RollbackManifestPath $RollbackManifestPath -MutationStarted $true -MigrationStarted ($RequireDbRollback -or $resumePlan.SkipDatabaseRestore) -Checkpoints @{ authBootstrapped = $true })
            } else {
                throw "CRITICAL SMOKE AUTH FAILURE: SMOKE_ACCESS_TOKEN is unavailable during recovery verification."
            }
        } else {
            [void](Write-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot -Operation 'Rollback' -Phase 'AUTH_BOOTSTRAPPED' -OperationId $script:CurrentOperationId -PreviousReleaseSha $PrevTag -TargetReleaseTag $PrevTag -RuntimeMode $RuntimeMode -RollbackManifestPath $RollbackManifestPath -MutationStarted $true -MigrationStarted ($RequireDbRollback -or $resumePlan.SkipDatabaseRestore) -Checkpoints @{ authBootstrapped = $true })
        }

        # Execute read-only smoke test via unified gate
        $SmokePassedVerdictProven = Assert-StrictSmokeGate -PhaseTitle "Post-Rollback" -NodeBinary $script:VerifiedNodeBinary
        if (-not $SmokePassedVerdictProven) {
            throw "[CRITICAL ROLLBACK FAILURE] Post-rollback strict smoke gate did not prove PASSED verdict; keeping migrationStarted sticky and maintenance frozen."
        }
        $RollbackSucceeded = $true
        [void](Write-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot -Operation 'Rollback' -Phase 'SMOKE_VERIFIED' -OperationId $script:CurrentOperationId -PreviousReleaseSha $PrevTag -TargetReleaseTag $PrevTag -RuntimeMode $RuntimeMode -RollbackManifestPath $RollbackManifestPath -MutationStarted $true -MigrationStarted ($RequireDbRollback -or $resumePlan.SkipDatabaseRestore) -Checkpoints @{ smokeVerified = $true })
        [void](Set-GmsActiveReleasePointer -StateRoot $EffectiveStateRoot -ReleaseTag $PrevTag -GitSha $PrevTag -RuntimeMode $RuntimeMode -BackendDigest $PrevBackendDig -FrontendDigest $PrevFrontendDig -MigratorDigest $PrevMigratorDig -RuntimeSpecPath $EffectiveRuntimeSpecPath)
        [void](Write-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot -Operation 'Rollback' -Phase 'ROLLBACK_COMPLETED' -OperationId $script:CurrentOperationId -PreviousReleaseSha $PrevTag -TargetReleaseTag $PrevTag -RuntimeMode $RuntimeMode -PreviousDigests @{ backend = $PrevBackendDig; frontend = $PrevFrontendDig; migrator = $PrevMigratorDig } -RuntimeSpecPath $EffectiveRuntimeSpecPath -RollbackManifestPath $RollbackManifestPath -MutationStarted $true -MigrationStarted $false -Checkpoints @{ completed = $true })
        [void](Complete-GmsRecoveryStateArchive -WorkspaceRoot $EffectiveStateRoot -OperationId $script:CurrentOperationId)
        Write-Host "[GMS RECOVERY ORCHESTRATOR - COMPLETED] Production environment successfully rolled back and restored to stable release [$PrevTag] with 100% verified health." -ForegroundColor Green
    } finally {
        if ($mintedRecoverySmokeToken) {
            Remove-Item Env:SMOKE_ACCESS_TOKEN -ErrorAction SilentlyContinue
        }
        if ($RollbackSucceeded -and $SmokePassedVerdictProven) {
            Write-Host "  Deactivating maintenance freeze; opening traffic..." -ForegroundColor Green
            [void](Clear-DeploymentMaintenanceStateSafe -TargetWorkspaceRoot $EffectiveStateRoot)
        } else {
            Write-Host "[GMS CRITICAL ALERT] Rollback failed, incomplete, or smoke verdict not PASSED! Maintenance flag ($MaintActive) retained to freeze write traffic and protect system integrity." -ForegroundColor Red
        }
    }
}

function Clear-DeploymentMaintenanceStateSafe {
    <#
    .SYNOPSIS
        Safely clears maintenance sentinels (active file and root flag) with fail-closed boundary guard.
    .PARAMETER TargetWorkspaceRoot
        Root directory of the workspace where maintenance files are located. Defaults to $WorkspaceRoot.
    .PARAMETER AllowedBoundaryDirectory
        Optional boundary containment directory. When provided (e.g. in test suites), TargetWorkspaceRoot
        must resolve strictly inside this directory to prevent accidental deletion of operational files.
    #>
    param(
        [Parameter(Mandatory=$false)]
        [string]$TargetWorkspaceRoot = $WorkspaceRoot,
        [Parameter(Mandatory=$false)]
        [string]$AllowedBoundaryDirectory = ""
    )

    if ([string]::IsNullOrWhiteSpace($TargetWorkspaceRoot)) {
        throw "MAINTENANCE CLEANUP GUARD: TargetWorkspaceRoot is empty or null. Aborting cleanup."
    }

    [string]$resolvedTarget = [System.IO.Path]::GetFullPath($TargetWorkspaceRoot)

    # Fail-closed boundary check: If AllowedBoundaryDirectory is specified,
    # target MUST be strictly contained inside AllowedBoundaryDirectory (preventing sibling prefix collisions and root matching)
    if (-not [string]::IsNullOrWhiteSpace($AllowedBoundaryDirectory)) {
        [char]$sep = [System.IO.Path]::DirectorySeparatorChar
        [string]$boundaryWithSep = [System.IO.Path]::GetFullPath($AllowedBoundaryDirectory).TrimEnd('\', '/') + $sep
        [string]$targetWithSep = $resolvedTarget.TrimEnd('\', '/') + $sep

        if (-not $targetWithSep.StartsWith($boundaryWithSep, [System.StringComparison]::OrdinalIgnoreCase) -or 
            ($targetWithSep.Length -le $boundaryWithSep.Length)) {
            throw "MAINTENANCE CLEANUP BOUNDARY VIOLATION: Target workspace '$resolvedTarget' is outside allowed boundary '$AllowedBoundaryDirectory' or matches boundary root! Cleanup blocked fail-closed."
        }
    }

    [string]$targetMaintDir = Join-Path $resolvedTarget "maintenance"
    [string]$targetMaintActive = Join-Path $targetMaintDir "active"
    [string]$targetMaintFlag = Join-Path $resolvedTarget "maintenance.flag"

    # Fail-closed reparse point check: Ensure workspace, ancestors, chained targets, and sentinel paths are not junctions/symlinks escaping allowed boundary
    if (-not [string]::IsNullOrWhiteSpace($AllowedBoundaryDirectory)) {
        [string]$resolvedBoundary = [System.IO.Path]::GetFullPath($AllowedBoundaryDirectory)
        [System.Collections.Generic.HashSet[string]]$activeTraversalPaths = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        [System.Collections.Generic.HashSet[string]]$verifiedPaths = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        $traversalState = [PSCustomObject]@{ HopCount = 0 }
        [int]$maxGlobalHops = 32

        $assertNoEscapingReparsePoint = {
            param([string]$pathToCheck)
            [string]$currPath = $pathToCheck
            [System.Collections.Generic.List[string]]$chainAdded = New-Object 'System.Collections.Generic.List[string]'

            try {
                while (Test-Path -Path $currPath) {
                    [string]$resolvedPath = [System.IO.Path]::GetFullPath($currPath)

                    # Node already fully verified safe and contained in earlier check or branch: skip
                    if ($verifiedPaths.Contains($resolvedPath)) {
                        break
                    }

                    # Node re-encountered while currently traversing active chain: genuine cycle detected
                    if ($activeTraversalPaths.Contains($resolvedPath)) {
                        throw "MAINTENANCE CLEANUP REPARSE POINT VIOLATION: Path '$pathToCheck' contains a circular reparse point reference at '$resolvedPath'! Cleanup blocked fail-closed."
                    }

                    $item = Get-Item -Path $currPath -Force -ErrorAction SilentlyContinue
                    if (-not $item) { break }

                    $isReparse = [bool]($item.LinkType -or ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint))
                    if (-not $isReparse) {
                        # Verify intermediate ancestors of resolved non-reparse destination up to boundary root
                        [string]$anc = [System.IO.Path]::GetDirectoryName($resolvedPath)
                        while (-not [string]::IsNullOrWhiteSpace($anc) -and
                               $anc.StartsWith($resolvedBoundary, [System.StringComparison]::OrdinalIgnoreCase) -and
                               ($anc.Length -gt $resolvedBoundary.Length)) {
                            $ancItem = Get-Item -Path $anc -Force -ErrorAction SilentlyContinue
                            if ($ancItem -and ($ancItem.LinkType -or ($ancItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint))) {
                                & $assertNoEscapingReparsePoint $anc
                            }
                            $anc = [System.IO.Path]::GetDirectoryName($anc)
                        }
                        [void]$verifiedPaths.Add($resolvedPath)
                        break
                    }

                    $traversalState.HopCount++
                    if ($traversalState.HopCount -gt $maxGlobalHops) {
                        throw "MAINTENANCE CLEANUP REPARSE POINT VIOLATION: Path '$pathToCheck' exceeded maximum total reparse point traversal budget ($maxGlobalHops hops)! Circular symlink or chain cannot be verified. Cleanup blocked fail-closed."
                    }

                    [void]$activeTraversalPaths.Add($resolvedPath)
                    $chainAdded.Add($resolvedPath)

                    [string]$linkTarget = $item.Target
                    if ([string]::IsNullOrWhiteSpace($linkTarget)) {
                        throw "MAINTENANCE CLEANUP REPARSE POINT VIOLATION: Path '$currPath' is a reparse point whose target cannot be verified! Cleanup blocked fail-closed."
                    }

                    [string]$resolvedLinkTarget = [System.IO.Path]::GetFullPath($linkTarget)
                    [string]$linkTargetWithSep = $resolvedLinkTarget.TrimEnd('\', '/') + $sep
                    if (-not $linkTargetWithSep.StartsWith($boundaryWithSep, [System.StringComparison]::OrdinalIgnoreCase) -or
                        ($linkTargetWithSep.Length -le $boundaryWithSep.Length)) {
                        throw "MAINTENANCE CLEANUP REPARSE POINT VIOLATION: Path '$currPath' is a reparse point (symlink/junction) targeting '$resolvedLinkTarget', which escapes allowed boundary '$AllowedBoundaryDirectory'! Cleanup blocked fail-closed."
                    }

                    # Follow chain to target destination
                    $currPath = $resolvedLinkTarget
                }

                # Transition completed chain nodes to verified
                foreach ($node in $chainAdded) {
                    [void]$verifiedPaths.Add($node)
                }
            }
            finally {
                # Always remove active chain nodes from active traversal stack
                foreach ($node in $chainAdded) {
                    [void]$activeTraversalPaths.Remove($node)
                }
            }
        }

        & $assertNoEscapingReparsePoint $resolvedTarget
        & $assertNoEscapingReparsePoint $targetMaintDir
        & $assertNoEscapingReparsePoint $targetMaintActive
        & $assertNoEscapingReparsePoint $targetMaintFlag

        # Ancestor walk: Traverse all intermediate directory ancestors between target workspace and boundary root
        [string]$currDir = [System.IO.Path]::GetDirectoryName($resolvedTarget)
        while (-not [string]::IsNullOrWhiteSpace($currDir) -and
               $currDir.StartsWith($resolvedBoundary, [System.StringComparison]::OrdinalIgnoreCase) -and
               ($currDir.Length -gt $resolvedBoundary.Length)) {
            & $assertNoEscapingReparsePoint $currDir
            $currDir = [System.IO.Path]::GetDirectoryName($currDir)
        }
    }

    [int]$removedCount = 0
    if (Test-Path -Path $targetMaintActive) {
        Remove-Item -Path $targetMaintActive -Force -ErrorAction Stop
        $removedCount++
    }
    if (Test-Path -Path $targetMaintFlag) {
        Remove-Item -Path $targetMaintFlag -Force -ErrorAction Stop
        $removedCount++
    }
    return $removedCount
}

function Resolve-ExpectedMigrationChecksumMap {
    param(
        [Parameter(Mandatory = $false)][string]$ManifestPath = '',
        [Parameter(Mandatory = $false)][hashtable]$Context = $null
    )
    $map = [ordered]@{}
    if (-not [string]::IsNullOrWhiteSpace($ManifestPath) -and (Test-Path -LiteralPath $ManifestPath -PathType Leaf)) {
        try {
            $mObj = Get-Content -LiteralPath $ManifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($mObj -and $mObj.PSObject.Properties['migrationInventory'] -and $mObj.migrationInventory) {
                foreach ($item in @($mObj.migrationInventory)) {
                    $mn = if ($item.PSObject.Properties['migration_name']) { [string]$item.migration_name } else { '' }
                    $ms = if ($item.PSObject.Properties['checksum']) { [string]$item.checksum } else { '' }
                    if ($mn -and $ms -match '^[a-fA-F0-9]{64}$') {
                        $map[$mn.Trim()] = $ms.Trim().ToLowerInvariant()
                    }
                }
            }
        } catch {}
    }
    if ($map.Count -gt 0) { return $map }

    # Fallback: read directly from target migrator image /app/prisma/migrations when local manifest omits inventory
    if ($null -ne $Context -and $Context.ContainsKey('MigratorImage') -and -not [string]::IsNullOrWhiteSpace([string]$Context['MigratorImage'])) {
        $migImg = [string]$Context['MigratorImage']
        $dockerExec = if (-not [string]::IsNullOrWhiteSpace($script:VerifiedDockerBinary)) { $script:VerifiedDockerBinary } else { 'docker' }
        $nodeScript = "const fs=require('fs'),p=require('path'),c=require('crypto');const d='/app/prisma/migrations';if(!fs.existsSync(d))process.exit(2);for(const n of fs.readdirSync(d).sort()){const f=p.join(d,n,'migration.sql');if(fs.existsSync(f)){const h=c.createHash('sha256').update(fs.readFileSync(f)).digest('hex');console.log(n+'|'+h);}}"
        $res = Invoke-GmsNativeProcess -FilePath $dockerExec -ArgumentList @('run', '--rm', '--pull=never', '--network', 'none', '--entrypoint', 'node', $migImg, '-e', $nodeScript) -TimeoutMs 30000
        if ($res.ExitCode -eq 0) {
            foreach ($line in ($res.Stdout -split "`r?`n")) {
                if ($line.Contains('|')) {
                    $p = $line.Split('|')
                    $mn = $p[0].Trim()
                    $ms = $p[1].Trim().ToLowerInvariant()
                    if ($mn -and $ms -match '^[a-fA-F0-9]{64}$') { $map[$mn] = $ms }
                }
            }
        }
    }
    return $map
}

function Get-GmsPostgresConnectionArgs {
    param([Parameter(Mandatory = $true)][hashtable]$Context)
    $dot = if ($Context.ContainsKey('DotEnvMap') -and $Context['DotEnvMap']) { $Context['DotEnvMap'] } else { Read-GmsDotEnv -EnvFilePath ([string]$Context['EnvFilePath']) }
    $pgName = [string]$Context['Spec']['services']['postgres']['containerName']
    $pgUser = if ($dot.Contains('POSTGRES_USER') -and -not [string]::IsNullOrWhiteSpace([string]$dot['POSTGRES_USER'])) { [string]$dot['POSTGRES_USER'] } else { 'postgres' }
    $pgDb = if ($dot.Contains('POSTGRES_DB') -and -not [string]::IsNullOrWhiteSpace([string]$dot['POSTGRES_DB'])) { [string]$dot['POSTGRES_DB'] } else { 'gms' }
    $pgPass = if ($dot.Contains('POSTGRES_PASSWORD')) { [string]$dot['POSTGRES_PASSWORD'] } else { '' }
    return @{ Container = $pgName; User = $pgUser; Db = $pgDb; Password = $pgPass }
}

function Test-GmsStorageAndMemoryReadiness {
    param([Parameter(Mandatory = $true)][string]$StateRootPath)
    $full = [System.IO.Path]::GetFullPath($StateRootPath)
    $rootDrive = [System.IO.Path]::GetPathRoot($full)
    [long]$freeMb = -1
    try {
        $drv = New-Object System.IO.DriveInfo($rootDrive)
        $freeMb = [long]([math]::Floor($drv.AvailableFreeSpace / 1MB))
    } catch {}
    if ($freeMb -ge 0 -and $freeMb -lt 512) {
        throw "CRITICAL STORAGE FAILURE: Insufficient free disk space on '$rootDrive' (${freeMb}MB < 512MB required)."
    }
    $dockerExec = if (-not [string]::IsNullOrWhiteSpace($script:VerifiedDockerBinary)) { $script:VerifiedDockerBinary } else { 'docker' }
    $memRes = Invoke-GmsNativeProcess -FilePath $dockerExec -ArgumentList @('info', '--format', '{{.MemTotal}}') -TimeoutMs 15000
    [long]$memTotalMb = 0
    [long]$parsedMem = 0
    if ($memRes.ExitCode -eq 0 -and [long]::TryParse($memRes.Stdout.Trim(), [ref]$parsedMem)) {
        $memTotalMb = [long]([math]::Floor([double]$parsedMem / 1MB))
    }
    return [ordered]@{ Drive = $rootDrive; FreeDiskMb = $freeMb; DockerMemTotalMb = $memTotalMb }
}

function Test-GmsDbRolesReadOnly {
    param([Parameter(Mandatory = $true)][hashtable]$Context)
    $pg = Get-GmsPostgresConnectionArgs -Context $Context
    $dot = $Context['DotEnvMap']
    $appUser = if ($dot.Contains('GMS_APP_USER') -and -not [string]::IsNullOrWhiteSpace([string]$dot['GMS_APP_USER'])) { [string]$dot['GMS_APP_USER'] } else { 'gms_app' }
    $ownerUser = if ($dot.Contains('GMS_OWNER_USER') -and -not [string]::IsNullOrWhiteSpace([string]$dot['GMS_OWNER_USER'])) { [string]$dot['GMS_OWNER_USER'] } else { 'gms_owner' }
    $bkpUser = if ($dot.Contains('GMS_BACKUP_USER') -and -not [string]::IsNullOrWhiteSpace([string]$dot['GMS_BACKUP_USER'])) { [string]$dot['GMS_BACKUP_USER'] } else { 'gms_backup' }
    $dockerExec = if (-not [string]::IsNullOrWhiteSpace($script:VerifiedDockerBinary)) { $script:VerifiedDockerBinary } else { 'docker' }
    $envMap = @{}
    if ($pg.Password) { $envMap['PGPASSWORD'] = $pg.Password }
    $sql = @"
SELECT rolname || '|' || rolsuper::text || '|' || rolcanlogin::text
FROM pg_roles
WHERE rolname IN ('$appUser', '$ownerUser', '$bkpUser')
ORDER BY rolname;
"@
    $r = Invoke-GmsNativeProcess -FilePath $dockerExec -ArgumentList @('exec', '-i', $pg.Container, 'psql', '-h', '127.0.0.1', '-U', $pg.User, '-d', $pg.Db, '-t', '-A', '-v', 'ON_ERROR_STOP=1') -Environment $envMap -StandardInput ($sql + "`n") -TimeoutMs 15000 -RequireCompleteStandardInput
    if ($r.ExitCode -ne 0) {
        throw "CRITICAL DB ROLE CHECK FAILED: Unable to query pg_roles on '$($pg.Container)': $($r.Stderr)"
    }
    $found = @{}
    foreach ($line in ($r.Stdout -split "`r?`n")) {
        if ($line.Contains('|')) {
            $p = $line.Split('|')
            $found[$p[0].Trim()] = @{
                Super = ($p[1].Trim().ToLowerInvariant() -in @('t', 'true'))
                Login = ($p[2].Trim().ToLowerInvariant() -in @('t', 'true'))
            }
        }
    }
    foreach ($reqRole in @($appUser, $ownerUser, $bkpUser)) {
        if (-not $found.ContainsKey($reqRole)) {
            throw "CRITICAL DB ROLE VIOLATION: Required least-privilege role '$reqRole' does not exist in PostgreSQL."
        }
        if ($found[$reqRole].Super) {
            throw "CRITICAL DB ROLE VIOLATION: Role '$reqRole' has SUPERUSER privilege!"
        }
        if (-not $found[$reqRole].Login) {
            throw "CRITICAL DB ROLE VIOLATION: Role '$reqRole' cannot login!"
        }
    }
    return $found
}

function Get-GmsLiveTransactionCount {
    param([Parameter(Mandatory = $true)][hashtable]$Context)
    $pg = Get-GmsPostgresConnectionArgs -Context $Context
    $dockerExec = if (-not [string]::IsNullOrWhiteSpace($script:VerifiedDockerBinary)) { $script:VerifiedDockerBinary } else { 'docker' }
    $envMap = @{}
    if ($pg.Password) { $envMap['PGPASSWORD'] = $pg.Password }
    $r = Invoke-GmsNativeProcess -FilePath $dockerExec -ArgumentList @('exec', '-i', $pg.Container, 'psql', '-h', '127.0.0.1', '-U', $pg.User, '-d', $pg.Db, '-t', '-A') -Environment $envMap -StandardInput "SELECT COALESCE((SELECT COUNT(*) FROM `"Transaction`"), 0);`n" -TimeoutMs 15000 -RequireCompleteStandardInput
    if ($r.ExitCode -ne 0) { return -1 }
    $cnt = -1
    [void][int]::TryParse($r.Stdout.Trim(), [ref]$cnt)
    return $cnt
}

function Get-GmsLiveDbActivityWatermark {
    param([Parameter(Mandatory = $true)][hashtable]$Context)
    $pg = Get-GmsPostgresConnectionArgs -Context $Context
    $dockerExec = if (-not [string]::IsNullOrWhiteSpace($script:VerifiedDockerBinary)) { $script:VerifiedDockerBinary } else { 'docker' }
    $envMap = @{}
    if ($pg.Password) { $envMap['PGPASSWORD'] = $pg.Password }
    $sql = @"
SELECT
  COALESCE((SELECT COUNT(*) FROM "Transaction"), 0)::text || '|' ||
  COALESCE((SELECT MAX("updatedAt")::text FROM "Transaction"), '') || '|' ||
  COALESCE((SELECT COUNT(*) FROM "TransactionStatusHistory"), 0)::text || '|' ||
  COALESCE((SELECT COUNT(*) FROM "Attachment"), 0)::text || '|' ||
  COALESCE((SELECT MAX("createdAt")::text FROM "Attachment"), '') || '|' ||
  COALESCE((SELECT COUNT(*) FROM "ActivityLog"), 0)::text || '|' ||
  COALESCE((SELECT MAX("createdAt")::text FROM "ActivityLog"), '');
"@
    $r = Invoke-GmsNativeProcess -FilePath $dockerExec -ArgumentList @('exec', '-i', $pg.Container, 'psql', '-h', '127.0.0.1', '-U', $pg.User, '-d', $pg.Db, '-t', '-A') -Environment $envMap -StandardInput ($sql + "`n") -TimeoutMs 15000 -RequireCompleteStandardInput
    if ($r.ExitCode -ne 0) { return $null }
    $parts = $r.Stdout.Trim().Split('|')
    if ($parts.Count -lt 7) { return $null }
    $txC = -1; $shC = -1; $attC = -1; $actC = -1
    [void][int]::TryParse($parts[0], [ref]$txC)
    [void][int]::TryParse($parts[2], [ref]$shC)
    [void][int]::TryParse($parts[3], [ref]$attC)
    [void][int]::TryParse($parts[5], [ref]$actC)
    return [ordered]@{
        transactionCount        = $txC
        maxTransactionUpdatedAt = $parts[1].Trim()
        statusHistoryCount      = $shC
        attachmentCount         = $attC
        maxAttachmentCreatedAt  = $parts[4].Trim()
        activityLogCount        = $actC
        maxActivityLogCreatedAt = $parts[6].Trim()
    }
}

function Test-GmsHasDbRoleGrantVars {
    param([Parameter(Mandatory = $true)][hashtable]$Context)
    $dot = if ($Context.ContainsKey('DotEnvMap') -and $null -ne $Context['DotEnvMap']) { $Context['DotEnvMap'] } else { @{} }
    return ($dot.Contains('GMS_APP_PASSWORD') -and -not [string]::IsNullOrWhiteSpace([string]$dot['GMS_APP_PASSWORD']) -and $dot.Contains('GMS_OWNER_PASSWORD') -and -not [string]::IsNullOrWhiteSpace([string]$dot['GMS_OWNER_PASSWORD']))
}

function Invoke-GmsPostMigrationVerifyAndFinalize {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Context,
        [Parameter(Mandatory = $true)][string]$Operation,
        [Parameter(Mandatory = $true)][string]$OperationId,
        [Parameter(Mandatory = $true)][string]$TargetReleaseTag,
        [Parameter(Mandatory = $true)][string]$ExactSourceGitSha,
        [Parameter(Mandatory = $true)][string]$PreviousReleaseTag,
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$PreviousDigests,
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$TargetDigests,
        [Parameter(Mandatory = $false)][AllowEmptyString()][string]$CapturedManifestPath = '',
        [Parameter(Mandatory = $false)][AllowEmptyString()][string]$CapturedPreDeployBackupId = '',
        [Parameter(Mandatory = $false)][AllowEmptyString()][string]$CapturedSnapshotPath = '',
        [Parameter(Mandatory = $false)][AllowEmptyString()][string]$DbInstallUuid = '',
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$TimingsMs,
        [Parameter(Mandatory = $false)][switch]$SkipDeployContainers,
        [Parameter(Mandatory = $false)][switch]$SkipAuthAndSmoke
    )
    $Spec = $Context['Spec']
    $dockerExec = if (-not [string]::IsNullOrWhiteSpace($script:VerifiedDockerBinary)) { $script:VerifiedDockerBinary } else { 'docker' }

    if (-not $SkipDeployContainers) {
        if ($FaultInjectionPhase -eq 'BEFORE_BACKEND_STARTUP' -or $env:GMS_FAULT_INJECTION_PHASE -eq 'BEFORE_BACKEND_STARTUP') {
            throw "INJECTED_FAULT_BEFORE_BACKEND_STARTUP: Simulated interruption before backend/frontend container startup."
        }
        $swBe = [System.Diagnostics.Stopwatch]::StartNew()
        Write-Host "[GMS Cutover] Starting target backend & frontend containers via $RuntimeMode (--pull=never)..." -ForegroundColor Cyan
        if ($FaultInjectionPhase -eq 'DURING_BACKEND_STARTUP' -or $env:GMS_FAULT_INJECTION_PHASE -eq 'DURING_BACKEND_STARTUP') {
            throw "INJECTED_FAULT_DURING_BACKEND_STARTUP: Simulated failure while booting target backend container."
        }
        [void](Invoke-GmsRuntimeDeployStack -Context $Context)
        $swBe.Stop()
        $TimingsMs['backendStartup'] = [int]$swBe.ElapsedMilliseconds
        $TimingsMs['frontendStartup'] = 0

        [void](Write-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot -Operation $Operation -Phase 'CONTAINERS_SWITCHED' -OperationId $OperationId -PreviousReleaseSha $PreviousReleaseTag -TargetReleaseTag $TargetReleaseTag -RuntimeMode $RuntimeMode -PreviousDigests $PreviousDigests -TargetDigests $TargetDigests -RuntimeSpecPath $EffectiveRuntimeSpecPath -RollbackManifestPath $CapturedManifestPath -SnapshotPath $CapturedSnapshotPath -MutationStarted $true -MigrationStarted $true -DbInstallationUuid $DbInstallUuid -Checkpoints @{ imageSwitchCompleted = $true } -DeploymentCheckpoints @{ BACKEND_HEALTHY = $true; FRONTEND_HEALTHY = $true } -TimingsMs $TimingsMs)

        if ($FaultInjectionPhase -eq 'AFTER_CONTAINER_SWITCH' -or $env:GMS_FAULT_INJECTION_PHASE -eq 'AFTER_CONTAINER_SWITCH') {
            throw "INJECTED_FAULT_AFTER_CONTAINER_SWITCH: Simulated failure immediately after container switch."
        }
        if ($FaultInjectionPhase -eq 'BEFORE_WATCHDOG' -or $env:GMS_FAULT_INJECTION_PHASE -eq 'BEFORE_WATCHDOG') {
            throw "INJECTED_FAULT_BEFORE_WATCHDOG: Simulated failure before healthcheck watchdog execution."
        }

        Write-Host "[GMS Cutover] Verifying post-deployment service health via watchdog..." -ForegroundColor Cyan
        $WatchdogPath = Join-Path $PSScriptRoot "gms-autostart-watchdog.ps1"
        & $WatchdogPath -ComposeFilePath $ComposeFile -EnvFilePath $EffectiveEnvFilePath -RequireNginx:$EffectiveRequireNginx -ProjectName $ProjectName -RuntimeMode $RuntimeMode -RuntimeSpecPath $EffectiveRuntimeSpecPath -StateRoot $EffectiveStateRoot -VerifyOnlyFromOrchestrator -OrchestratorOperationId $OperationId
        if ($LASTEXITCODE -ne 0) { throw "Health check verification failed during post-deploy watchdog test." }
    }

    if (-not $SkipAuthAndSmoke) {
        [bool]$mintedToken = $false
        try {
            if ($FaultInjectionPhase -eq 'DURING_AUTH' -or $env:GMS_FAULT_INJECTION_PHASE -eq 'DURING_AUTH') {
                throw "INJECTED_FAULT_DURING_AUTH: Simulated interruption during operator authentication verification."
            }
            $effBeImg = [string]$Context['BackendImage']
            $effTok = if (-not [string]::IsNullOrWhiteSpace($SmokeAccessToken)) { $SmokeAccessToken } else { [string]$env:SMOKE_ACCESS_TOKEN }
            $effUser = if (-not [string]::IsNullOrWhiteSpace($SmokeOperatorUser)) { $SmokeOperatorUser } else { [string]$env:SMOKE_OPERATOR_USER }
            $effPass = if (-not [string]::IsNullOrWhiteSpace($SmokeOperatorPassword)) { $SmokeOperatorPassword } else { [string]$env:SMOKE_OPERATOR_PASSWORD }

            if ([string]::IsNullOrWhiteSpace($effTok)) {
                if (-not [string]::IsNullOrWhiteSpace($effUser) -and -not [string]::IsNullOrWhiteSpace($effPass)) {
                    Write-Host "[GMS Cutover] Bootstrapping authenticated smoke session via isolated db-net container ($effBeImg)..." -ForegroundColor Cyan
                    $authRes = Invoke-GmsRecoverySmokeAuthBootstrap -Context $Context -BackendImageRef $effBeImg -SmokeOperatorUser $effUser -SmokeOperatorPassword $effPass
                    $env:SMOKE_ACCESS_TOKEN = $authRes.AccessToken
                    $mintedToken = $true
                    Write-Host "  [PASS] Isolated operator login verified (role=$($authRes.Role), expires=$($authRes.ExpiresAtUtc))." -ForegroundColor Green
                } else {
                    throw "CRITICAL SMOKE AUTH FAILURE: Neither SMOKE_ACCESS_TOKEN nor SmokeOperatorUser/SmokeOperatorPassword was provided."
                }
            } else {
                $tokChk = Test-GmsJwtTokenStructure -Token $effTok -MinRemainingSeconds 30
                if (-not $tokChk.Valid) {
                    throw "CRITICAL SMOKE AUTH FAILURE: Provided SMOKE_ACCESS_TOKEN is invalid ($($tokChk.Reason))."
                }
                $env:SMOKE_ACCESS_TOKEN = $effTok
            }
            [void](Write-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot -Operation $Operation -Phase 'AUTH_VERIFIED' -OperationId $OperationId -PreviousReleaseSha $PreviousReleaseTag -TargetReleaseTag $TargetReleaseTag -RuntimeMode $RuntimeMode -PreviousDigests $PreviousDigests -TargetDigests $TargetDigests -RuntimeSpecPath $EffectiveRuntimeSpecPath -RollbackManifestPath $CapturedManifestPath -SnapshotPath $CapturedSnapshotPath -MutationStarted $true -MigrationStarted $true -DbInstallationUuid $DbInstallUuid -Checkpoints @{ healthVerified = $true; authBootstrapped = $true } -DeploymentCheckpoints @{ AUTH_VERIFIED = $true } -TimingsMs $TimingsMs)

            if ($FaultInjectionPhase -eq 'DURING_SMOKE' -or $env:GMS_FAULT_INJECTION_PHASE -eq 'DURING_SMOKE') {
                throw "INJECTED_FAULT_DURING_SMOKE: Simulated failure during strict smoke execution."
            }
            $swSmoke = [System.Diagnostics.Stopwatch]::StartNew()
            [bool]$DeploySmokePassed = Assert-StrictSmokeGate -PhaseTitle "$Operation Gate"
            $swSmoke.Stop()
            $TimingsMs['strictSmoke'] = [int]$swSmoke.ElapsedMilliseconds
            if (-not $DeploySmokePassed) {
                throw "CRITICAL RELEASE GATE BLOCKED: Strict smoke test did not produce a verified PASSED verdict."
            }
            $smokeUrlsPreBind = Resolve-GmsSmokeTargetUrls -Spec $script:LoadedRuntimeSpec -EnvPath $EffectiveEnvFilePath
            $smokeBindObj = [ordered]@{
                operationId        = $OperationId
                targetReleaseTag   = $TargetReleaseTag
                runtimeMode        = $RuntimeMode
                runtimeSpecSha256  = (Get-GmsFileSha256Safe -FilePath $EffectiveRuntimeSpecPath)
                dbInstallationUuid = $DbInstallUuid
                backendDigest      = [string]$TargetDigests['backend']
                frontendDigest     = [string]$TargetDigests['frontend']
                migratorDigest     = [string]$TargetDigests['migrator']
                apiUrl             = [string]$smokeUrlsPreBind.ApiUrl
            }
            [void](Write-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot -Operation $Operation -Phase 'HEALTH_VERIFIED' -OperationId $OperationId -PreviousReleaseSha $PreviousReleaseTag -TargetReleaseTag $TargetReleaseTag -RuntimeMode $RuntimeMode -PreviousDigests $PreviousDigests -TargetDigests $TargetDigests -RuntimeSpecPath $EffectiveRuntimeSpecPath -RollbackManifestPath $CapturedManifestPath -SnapshotPath $CapturedSnapshotPath -MutationStarted $true -MigrationStarted $true -DbInstallationUuid $DbInstallUuid -Checkpoints @{ smokeVerified = $true } -DeploymentCheckpoints @{ SMOKE_VERIFIED = $true } -SmokeVerificationBinding $smokeBindObj -TimingsMs $TimingsMs)
        } finally {
            if ($mintedToken) {
                Remove-Item Env:SMOKE_ACCESS_TOKEN -ErrorAction SilentlyContinue
            }
        }
    }

    if ($FaultInjectionPhase -eq 'DURING_METADATA_FINALIZATION' -or $env:GMS_FAULT_INJECTION_PHASE -eq 'DURING_METADATA_FINALIZATION') {
        throw "INJECTED_FAULT_DURING_METADATA_FINALIZATION: Simulated interruption during release metadata finalization."
    }

    $swMeta = [System.Diagnostics.Stopwatch]::StartNew()
    if (-not $ExactSourceGitSha -or $ExactSourceGitSha -notmatch '^[a-fA-F0-9]{40}$') {
        throw "CRITICAL PROVENANCE FAILURE: Preflight source Git SHA is invalid or missing. Aborting release manifest creation."
    }

    [string]$ReleasesDir = Join-Path $EffectiveStateRoot "deploy\releases"
    if (-not (Test-Path -Path $ReleasesDir -PathType Container)) { New-Item -Path $ReleasesDir -ItemType Directory -Force | Out-Null }

    $pgConn = Get-GmsPostgresConnectionArgs -Context $Context
    $invEnv = @{}
    if ($pgConn.Password) { $invEnv['PGPASSWORD'] = $pgConn.Password }
    $invQuerySql = 'SELECT migration_name || ''|'' || COALESCE(checksum, '''') FROM "_prisma_migrations" WHERE finished_at IS NOT NULL ORDER BY started_at ASC;'
    $invRes = Invoke-GmsNativeProcess -FilePath $dockerExec -ArgumentList @('exec', '-i', $pgConn.Container, 'psql', '-t', '-A', '-U', $pgConn.User, '-d', $pgConn.Db, '-v', 'ON_ERROR_STOP=1') -Environment $invEnv -StandardInput $invQuerySql -TimeoutMs 30000 -RequireCompleteStandardInput
    [string]$invRaw = $invRes.Stdout.Trim()
    if ($invRes.ExitCode -ne 0 -or (-not [string]::IsNullOrWhiteSpace($invRes.StdinError)) -or [string]::IsNullOrWhiteSpace($invRaw)) {
        throw "[CRITICAL MANIFEST FAILURE] Querying applied migrations from database failed (Exit=$($invRes.ExitCode))."
    }
    [array]$LiveMigrationInventory = @()
    foreach ($line in ($invRaw -split "`r?`n")) {
        if ($line.Contains("|")) {
            $p = $line.Split("|")
            $mName = $p[0].Trim(); $mSum = $p[1].Trim().ToLower()
            if (-not $mName -or $mSum -notmatch '^[a-fA-F0-9]{64}$') {
                throw "[CRITICAL MANIFEST FAILURE] Migration '$mName' has invalid checksum '$mSum'"
            }
            $LiveMigrationInventory += @{ migration_name = $mName; checksum = $mSum }
        }
    }
    if ($LiveMigrationInventory.Count -eq 0) { throw "[CRITICAL MANIFEST FAILURE] Empty migration inventory." }

    $ReleaseManifest = @{
        manifestType = "PRODUCTION_RELEASE"
        deploymentReferencePolicy = "IMMUTABLE_DIGEST_ONLY"
        release = $TargetReleaseTag
        runtimeMode = $RuntimeMode
        gitSha = $ExactSourceGitSha
        sourceHeadSha = $ExactSourceGitSha
        sourceSha = $ExactSourceGitSha
        ciPassedSha = $ExactSourceGitSha
        buildSha = $ExactSourceGitSha
        releaseSha = $ExactSourceGitSha
        manifestSha = $ExactSourceGitSha
        provenance = @{
            sourceShaEqualsTestedSha = $true; testedShaEqualsBuiltSha = $true
            builtShaEqualsReleaseSha = $true; manifestShaEqualsReleaseSha = $true; allShasFull40Char = $true
        }
        schemaVersion = "1.0.0"
        migrationChecksumsVerified = $true
        migrationInventory = $LiveMigrationInventory
        migrations = ($LiveMigrationInventory | ForEach-Object { $_.migration_name })
        preDeployBackupId = $CapturedPreDeployBackupId
        timestamp = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
        status = "DEPLOYED"
        backend = @{ image = $BackendRepository; digest = [string]$TargetDigests['backend'] }
        frontend = @{ image = $FrontendRepository; digest = [string]$TargetDigests['frontend'] }
        migrator = @{ image = $MigratorRepository; digest = [string]$TargetDigests['migrator'] }
        previousRelease = @{
            tag = $PreviousReleaseTag
            backend = @{ digest = [string]$PreviousDigests['backend'] }
            frontend = @{ digest = [string]$PreviousDigests['frontend'] }
            migrator = @{ digest = [string]$PreviousDigests['migrator'] }
        }
    }
    [string]$DeployStateDir = Join-Path $EffectiveStateRoot "deploy"
    [void](Write-GmsAtomicJsonFile -Path (Join-Path $DeployStateDir "release_manifest.json") -Data $ReleaseManifest -Depth 6)
    [void](Write-GmsAtomicJsonFile -Path (Join-Path $ReleasesDir "${TargetReleaseTag}.json") -Data $ReleaseManifest -Depth 6)
    [void](Write-GmsAtomicJsonFile -Path (Join-Path $ReleasesDir "stable.json") -Data $ReleaseManifest -Depth 6)
    $TargetReleaseTag | Out-File -FilePath (Join-Path $DeployStateDir "current_release.txt") -Force -Encoding utf8
    [void](Set-GmsActiveReleasePointer -StateRoot $EffectiveStateRoot -ReleaseTag $TargetReleaseTag -GitSha $ExactSourceGitSha -RuntimeMode $RuntimeMode -BackendDigest ([string]$TargetDigests['backend']) -FrontendDigest ([string]$TargetDigests['frontend']) -MigratorDigest ([string]$TargetDigests['migrator']) -RuntimeSpecPath $EffectiveRuntimeSpecPath)
    $swMeta.Stop()
    $TimingsMs['metadataReconciliation'] = [int]$swMeta.ElapsedMilliseconds
    [void](Write-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot -Operation $Operation -Phase 'RELEASE_METADATA_COMMITTED' -OperationId $OperationId -PreviousReleaseSha $PreviousReleaseTag -TargetReleaseTag $TargetReleaseTag -RuntimeMode $RuntimeMode -PreviousDigests $PreviousDigests -TargetDigests $TargetDigests -RuntimeSpecPath $EffectiveRuntimeSpecPath -RollbackManifestPath $CapturedManifestPath -SnapshotPath $CapturedSnapshotPath -MutationStarted $true -MigrationStarted $true -DbInstallationUuid $DbInstallUuid -DeploymentCheckpoints @{ RELEASE_METADATA_COMMITTED = $true } -TimingsMs $TimingsMs)

    if ($FaultInjectionPhase -eq 'BEFORE_MAINTENANCE_RELEASE' -or $env:GMS_FAULT_INJECTION_PHASE -eq 'BEFORE_MAINTENANCE_RELEASE') {
        throw "INJECTED_FAULT_BEFORE_MAINTENANCE_RELEASE: Simulated interruption immediately before maintenance release."
    }

    $liveWatermark = Get-GmsLiveDbActivityWatermark -Context $Context
    [int]$txWatermark = if ($null -ne $liveWatermark) { [int]$liveWatermark['transactionCount'] } else { Get-GmsLiveTransactionCount -Context $Context }
    # Persist COMPLETED + DB activity watermark BEFORE clearing maintenance markers (fail-safe transaction-preservation ordering)
    [void](Write-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot -Operation $Operation -Phase 'COMPLETED' -OperationId $OperationId -PreviousReleaseSha $PreviousReleaseTag -TargetReleaseTag $TargetReleaseTag -RuntimeMode $RuntimeMode -PreviousDigests $PreviousDigests -TargetDigests $TargetDigests -RuntimeSpecPath $EffectiveRuntimeSpecPath -RollbackManifestPath $CapturedManifestPath -SnapshotPath $CapturedSnapshotPath -MutationStarted $true -MigrationStarted $true -DbInstallationUuid $DbInstallUuid -PostDeployTxBaselineCount $txWatermark -PostDeployDbWatermark $liveWatermark -DeploymentCheckpoints @{ COMPLETED = $true } -TimingsMs $TimingsMs)

    [void](Clear-DeploymentMaintenanceStateSafe -TargetWorkspaceRoot $EffectiveStateRoot)
    $prepFileDone = Join-Path (Get-GmsLockDirectory -WorkspaceRoot $EffectiveStateRoot) 'deploy-prepared.json'
    if (Test-Path -LiteralPath $prepFileDone -PathType Leaf) { Remove-Item -LiteralPath $prepFileDone -Force -ErrorAction SilentlyContinue }
    [void](Write-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot -Operation $Operation -Phase 'COMPLETED' -OperationId $OperationId -PreviousReleaseSha $PreviousReleaseTag -TargetReleaseTag $TargetReleaseTag -RuntimeMode $RuntimeMode -PreviousDigests $PreviousDigests -TargetDigests $TargetDigests -RuntimeSpecPath $EffectiveRuntimeSpecPath -RollbackManifestPath $CapturedManifestPath -SnapshotPath $CapturedSnapshotPath -MutationStarted $true -MigrationStarted $true -DbInstallationUuid $DbInstallUuid -PostDeployTxBaselineCount $txWatermark -PostDeployDbWatermark $liveWatermark -DeploymentCheckpoints @{ TRAFFIC_OPENED = $true } -TimingsMs $TimingsMs)

    if ($FaultInjectionPhase -eq 'AFTER_TRAFFIC_OPENED' -or $env:GMS_FAULT_INJECTION_PHASE -eq 'AFTER_TRAFFIC_OPENED') {
        throw "INJECTED_FAULT_AFTER_TRAFFIC_OPENED: Simulated failure after traffic resumed (DB rollback unconditionally prohibited)."
    }
}

function Invoke-GmsPreparePhase {
    param([Parameter(Mandatory = $true)][hashtable]$Context)
    $swTotal = [System.Diagnostics.Stopwatch]::StartNew()
    $timings = [ordered]@{}
    $prepOpId = [System.Guid]::NewGuid().ToString('N')
    $dockerExec = if (-not [string]::IsNullOrWhiteSpace($script:VerifiedDockerBinary)) { $script:VerifiedDockerBinary } else { 'docker' }

    Write-Host "==============================================================================" -ForegroundColor Cyan
    Write-Host "[GMS PREPARE] Starting Online Pre-Staging & Isolated Migration Rehearsal" -ForegroundColor Cyan
    Write-Host "  TargetReleaseTag: $TargetReleaseTag | OperationId: $prepOpId" -ForegroundColor Gray
    Write-Host "  Production Status: REMAINS 100% ONLINE (Zero maintenance, zero writer freeze)" -ForegroundColor Green
    Write-Host "==============================================================================" -ForegroundColor Cyan

    $existing = Get-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot
    if ($existing -and ($existing.phase -notin @('COMPLETED', 'ROLLBACK_COMPLETED', ''))) {
        throw "CRITICAL PREPARE GUARD: Incomplete operation detected in '$EffectiveStateRoot\maintenance' (Phase=$($existing.phase), Op=$($existing.operationId)). Run -Action Status or -Action Resume/-Action Recover first."
    }
    $freezeNow = Test-GmsActiveOperationFreeze -WorkspaceRoot $EffectiveStateRoot
    if ($freezeNow.Frozen) {
        throw "CRITICAL PREPARE GUARD: Active freeze/lock detected ($($freezeNow.Reasons -join '; ')). Cannot run online Prepare."
    }

    # 1. Verify Git SHA & provenance
    $isProdDeploy = ($ComposeFile -like "*prod*" -or $RequireDigest -or $RuntimeMode -eq "DockerCli")
    $exactSha = Resolve-ReleaseGitSha -TargetReleaseTag $TargetReleaseTag -RejectShortShaTarget:$isProdDeploy
    $Context['GitSha'] = $exactSha

    # 2. Ensure immutable images exist locally (or pull if allowed & missing), then verify provenance/labels/digests
    if (-not $NoPullImages) {
        foreach ($imgPair in @(
            @{ Ref = "${BackendRepository}@${BackendDigest}"; Dig = $BackendDigest },
            @{ Ref = "${FrontendRepository}@${FrontendDigest}"; Dig = $FrontendDigest },
            @{ Ref = "${MigratorRepository}@${MigratorDigest}"; Dig = $MigratorDigest }
        )) {
            if ($imgPair.Dig -and -not (Verify-Image-Digest -ImageRepo ($imgPair.Ref.Split('@')[0]) -ExpectedDigest $imgPair.Dig)) {
                Write-Host "  Pulling missing immutable image $($imgPair.Ref)..." -ForegroundColor Yellow
                $pRes = Invoke-GmsNativeProcess -FilePath $dockerExec -ArgumentList @('pull', $imgPair.Ref) -TimeoutMs 180000
                if ($pRes.ExitCode -ne 0) {
                    throw "Failed pulling immutable image '$($imgPair.Ref)': $($pRes.Stderr)"
                }
            }
        }
    }
    if (-not (Verify-Image-Exists -Tag $TargetReleaseTag -BackendDig $BackendDigest -FrontendDig $FrontendDigest -MigratorDig $MigratorDigest)) {
        throw "CRITICAL PREPARE FAILURE: Candidate immutable images are missing locally or digest mismatched."
    }
    [void](Assert-ReleaseProvenance `
        -ExpectedGitSha $exactSha `
        -TargetManifestPath $ResolvedTargetManifest `
        -BackendImageTag "${BackendRepository}:${TargetReleaseTag}" `
        -FrontendImageTag "${FrontendRepository}:${TargetReleaseTag}" `
        -MigratorImageTag "${MigratorRepository}:${TargetReleaseTag}" `
        -ExpectedBackendDigest $BackendDigest `
        -ExpectedFrontendDigest $FrontendDigest `
        -ExpectedMigratorDigest $MigratorDigest `
        -StrictManifestProvenance:$isProdDeploy `
        -RequireManifest:$isProdDeploy `
        -RequireImageLabels:$isProdDeploy)

    if ($FaultInjectionPhase -eq 'DURING_PREPARATION' -or $env:GMS_FAULT_INJECTION_PHASE -eq 'DURING_PREPARATION') {
        throw "INJECTED_FAULT_DURING_PREPARATION: Simulated failure during online preparation (production remains unaffected)."
    }

    # 3. Runtime, toolchain, storage, memory, DB identity & role permissions read-only checks
    [void](Invoke-GmsRuntimePreflight -Context $Context)
    $smokeScript = Join-Path $PSScriptRoot "prod-smoke-readonly.js"
    $tc = Assert-GmsSmokeToolchainReady -SmokeScriptPath $smokeScript
    $script:VerifiedNodeBinary = $tc.NodeBinary
    $sysRes = Test-GmsStorageAndMemoryReadiness -StateRootPath $EffectiveStateRoot
    $dbUuid = Get-GmsDbInstallationUuid -DbContainer $EffectiveDbContainerName -EnvPath $EffectiveEnvFilePath
    if (-not [string]::IsNullOrWhiteSpace($ExpectedInstallationUuid) -and -not [string]::IsNullOrWhiteSpace($dbUuid) -and $dbUuid -ne $ExpectedInstallationUuid) {
        throw "CRITICAL PREPARE FAILURE: Live DB installation UUID '$dbUuid' != ExpectedInstallationUuid '$ExpectedInstallationUuid'."
    }
    $roleCheck = Test-GmsDbRolesReadOnly -Context $Context

    # 4. Validate migration history & detect incompatible SQL patterns on candidate pending migrations
    $expectedMigMap = Resolve-ExpectedMigrationChecksumMap -ManifestPath $ResolvedTargetManifest -Context $Context
    $liveMigState = Get-GmsDatabaseMigrationState -Context $Context
    if ($liveMigState.UnfinishedCount -gt 0) {
        throw "CRITICAL PREPARE FAILURE: Live database currently has $($liveMigState.UnfinishedCount) unfinished migration(s): [$($liveMigState.Unfinished -join ', ')]."
    }
    $unexpectedLive = @($liveMigState.AppliedMigrations | Where-Object { -not $expectedMigMap.Contains($_) })
    if ($unexpectedLive.Count -gt 0) {
        throw "CRITICAL PREPARE FAILURE: Live database contains $($unexpectedLive.Count) unexpected migration(s) unknown to candidate release: [$($unexpectedLive -join ', ')]."
    }
    $pendingMigs = @($expectedMigMap.Keys | Where-Object { $liveMigState.AppliedMigrations -notcontains $_ })
    Write-Host "  Live applied migrations: $($liveMigState.AppliedCount) | Pending target migrations: $($pendingMigs.Count)" -ForegroundColor Cyan

    # Static destructive SQL inspection in target migrator image
    $destrWarnings = @()
    if ($pendingMigs.Count -gt 0) {
        $pendingCsv = ($pendingMigs -join ',')
        $scanJs = "const fs=require('fs'),p=require('path');const pend='$pendingCsv'.split(',').filter(Boolean);for(const m of pend){const f=p.join('/app/prisma/migrations',m,'migration.sql');if(fs.existsSync(f)){const s=fs.readFileSync(f,'utf8');if(/\b(DROP\s+TABLE|TRUNCATE\s+TABLE)\b/i.test(s)){console.log('INCOMPATIBLE:'+m+':DROP_OR_TRUNCATE');}}}"
        $scanRes = Invoke-GmsNativeProcess -FilePath $dockerExec -ArgumentList @('run', '--rm', '--pull=never', '--network', 'none', '--entrypoint', 'node', [string]$Context['MigratorImage'], '-e', $scanJs) -TimeoutMs 20000
        foreach ($ln in ($scanRes.Stdout -split "`r?`n")) {
            if ($ln.Trim() -like 'INCOMPATIBLE:*') { $destrWarnings += $ln.Trim() }
        }
        if ($destrWarnings.Count -gt 0) {
            throw "CRITICAL INCOMPATIBLE MIGRATION DETECTED: Destructive DROP/TRUNCATE pattern found in pending migrations: [$($destrWarnings -join '; ')]."
        }
    }

    # 5. Preliminary online backup (does NOT stop writers or activate maintenance)
    Write-Host "[GMS Prepare] Creating preliminary online backup snapshot..." -ForegroundColor Cyan
    $prelimLog = Invoke-GmsRuntimeMigrator -Context $Context -CommandArgs @('node', 'scripts/run-predeploy-backup.js')
    if ($LASTEXITCODE -ne 0) { throw "Preliminary online backup failed (Exit=$LASTEXITCODE): $($prelimLog | Out-String)" }
    $prelimTxt = ($prelimLog | Out-String)
    if ($prelimTxt -notmatch "(?:BACKUP_CREATED_ID|Backup Created):\s*(BKP-[^\s\r\n]+)") {
        throw "Failed capturing preliminary backup ID from output."
    }
    $prelimBkpId = $Matches[1].Trim()
    $hostBkpDir = if ($script:LoadedRuntimeSpec -and $script:LoadedRuntimeSpec['resolvedVolumes'].Contains('backups_local_migrator')) {
        [string]$script:LoadedRuntimeSpec['resolvedVolumes']['backups_local_migrator']['source']
    } else { Join-Path $EffectiveStateRoot "backups\local" }
    $prelimManPath = Resolve-PredeployBackupManifest -FreshBackupId $prelimBkpId -BackupDir $hostBkpDir
    $prelimManObj = Get-Content -LiteralPath $prelimManPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $prelimDumpPath = Join-Path $hostBkpDir ([string]$prelimManObj.artifacts.dump)

    # 6. Temporary Isolated Migration Rehearsal on disposable internal container
    $rehearsalSummary = [ordered]@{ executed = (-not $SkipIsolatedRehearsal); passed = $false; migrationsApplied = 0; backendHealthOk = $false }
    if (-not $SkipIsolatedRehearsal) {
        $pgConn = Get-GmsPostgresConnectionArgs -Context $Context
        $dot = $Context['DotEnvMap']
        $prepTag = $prepOpId.Substring(0, 8)
        $prepNet = "gms-prep-net-$prepTag"
        $prepPg = "gms-prep-pg-$prepTag"
        $prepVol = "gms-prep-pgvol-$prepTag"
        $prepBe = "gms-prep-be-$prepTag"
        $prepMig = "gms-prep-mig-$prepTag"
        $prepEnvFile = ''
        $rehearsalPgImg = if ($RehearsalPostgresImage) { $RehearsalPostgresImage } else { 'postgres@sha256:d8b7ec839863b06e7767043b78fe457abac4a467d515669f33db72fa6a232f0d' }

        Write-Host "[GMS Prepare] Running isolated temporary migration rehearsal ($prepPg on internal network $prepNet)..." -ForegroundColor Cyan
        try {
            $ni = Invoke-GmsNativeProcess -FilePath $dockerExec -ArgumentList @('network', 'create', '--driver', 'bridge', '--internal', '--label', "com.gms.prep=$prepTag", $prepNet) -TimeoutMs 15000
            if ($ni.ExitCode -ne 0) { throw "Failed creating isolated prep network: $($ni.Stderr)" }
            [void](Invoke-GmsNativeProcess -FilePath $dockerExec -ArgumentList @('volume', 'create', '--label', "com.gms.prep=$prepTag", $prepVol) -TimeoutMs 15000)
            $runPgArgs = @(
                'run', '-d', '--pull=never', '--restart=no', '--name', $prepPg, '--network', $prepNet, '--network-alias', 'postgres',
                '--label', "com.gms.prep=$prepTag", '-v', "${prepVol}:/var/lib/postgresql/data",
                '-e', "POSTGRES_USER=$($pgConn.User)", '-e', "POSTGRES_PASSWORD=$($pgConn.Password)", '-e', "POSTGRES_DB=$($pgConn.Db)",
                $rehearsalPgImg
            )
            $rp = Invoke-GmsNativeProcess -FilePath $dockerExec -ArgumentList $runPgArgs -TimeoutMs 30000
            if ($rp.ExitCode -ne 0) { throw "Failed starting isolated prep PG container: $($rp.Stderr)" }

            # Wait TCP + Unix ready
            $ready = $false
            for ($ri = 0; $ri -lt 45; $ri++) {
                $chk = Invoke-GmsNativeProcess -FilePath $dockerExec -ArgumentList @('exec', '-e', "PGPASSWORD=$($pgConn.Password)", $prepPg, 'psql', '-h', '127.0.0.1', '-U', $pgConn.User, '-d', $pgConn.Db, '-t', '-A', '-c', 'SELECT 1;') -TimeoutMs 5000
                if ($chk.ExitCode -eq 0 -and $chk.Stdout.Trim() -eq '1') { $ready = $true; break }
                Start-Sleep -Seconds 1
            }
            if (-not $ready) { throw "Isolated prep PG container '$prepPg' did not become ready." }

            # Provision least-privilege roles cleanly on isolated PG
            $recScript = Join-Path $PSScriptRoot "reconcile-production-db-roles.ps1"
            if (Test-Path -LiteralPath $recScript -PathType Leaf) {
                $rOwner = if ($dot.Contains('GMS_OWNER_USER')) { [string]$dot['GMS_OWNER_USER'] } else { 'gms_owner' }
                $rApp = if ($dot.Contains('GMS_APP_USER')) { [string]$dot['GMS_APP_USER'] } else { 'gms_app' }
                $rBkp = if ($dot.Contains('GMS_BACKUP_USER')) { [string]$dot['GMS_BACKUP_USER'] } else { 'gms_backup' }
                $rRst = if ($dot.Contains('GMS_RESTORE_USER')) { [string]$dot['GMS_RESTORE_USER'] } else { 'restore_operator' }
                & $recScript -Container $prepPg -Database $pgConn.Db -PostgresUser $pgConn.User -PostgresPassword $pgConn.Password `
                    -OwnerUser $rOwner -OwnerPassword ([string]$dot['GMS_OWNER_PASSWORD']) `
                    -AppUser $rApp -AppPassword ([string]$dot['GMS_APP_PASSWORD']) `
                    -BackupUser $rBkp -BackupPassword ([string]$dot['GMS_BACKUP_PASSWORD']) `
                    -RestoreUser $rRst -RestorePassword ([string]$dot['GMS_RESTORE_PASSWORD']) `
                    -DockerBinary $dockerExec | Out-Null
            }

            # Render custom-format preliminary dump using target migrator's pg_restore (version-compatible with pg_dump) + COPY-aware filter -> psql
            if (Test-Path -LiteralPath $prelimDumpPath -PathType Leaf) {
                $dumpLeaf = Split-Path -Leaf $prelimDumpPath
                $dumpHostNorm = [System.IO.Path]::GetFullPath($hostBkpDir)
                $awkFilter = 'BEGIN{c=0} {line=$0; sub(/\r$/,"",line)} c==1{print; if(line=="\\.") c=0; next} /^COPY .+ FROM stdin;$/{c=1; print; next} line ~ /^SET transaction_timeout[[:space:]]*=|^\\(un)?restrict([[:space:]]|$)/{next} {print}'
                $sqlRenderCmd = "pg_restore -f - --clean --if-exists --no-owner --no-acl /bkp/$dumpLeaf | awk '$awkFilter'"
                $rendRes = Invoke-GmsNativeProcess -FilePath $dockerExec -ArgumentList @('run', '--rm', '--pull=never', '--network', 'none', '-v', "${dumpHostNorm}:/bkp:ro", '--entrypoint', 'sh', [string]$Context['MigratorImage'], '-c', $sqlRenderCmd) -TimeoutMs 120000
                if ($rendRes.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($rendRes.Stdout)) {
                    throw "Prep isolated pg_restore SQL render failed (Exit=$($rendRes.ExitCode)): $($rendRes.Stderr)"
                }
                $psqlEnv = @{}
                if ($pgConn.Password) { $psqlEnv['PGPASSWORD'] = $pgConn.Password }
                $restOut = Invoke-GmsNativeProcess -FilePath $dockerExec -ArgumentList @('exec', '-i', $prepPg, 'psql', '-h', '127.0.0.1', '-U', $pgConn.User, '-d', $pgConn.Db, '-v', 'ON_ERROR_STOP=1') -Environment $psqlEnv -StandardInput $rendRes.Stdout -TimeoutMs 120000 -RequireCompleteStandardInput
                if ($restOut.ExitCode -ne 0) { throw "Prep isolated psql restore failed (Exit=$($restOut.ExitCode)): $($restOut.Stderr)`n$($restOut.Stdout)" }
                if (Test-Path -LiteralPath $recScript -PathType Leaf) {
                    & $recScript -Container $prepPg -Database $pgConn.Db -PostgresUser $pgConn.User -PostgresPassword $pgConn.Password `
                        -OwnerUser $rOwner -OwnerPassword ([string]$dot['GMS_OWNER_PASSWORD']) `
                        -AppUser $rApp -AppPassword ([string]$dot['GMS_APP_PASSWORD']) `
                        -BackupUser $rBkp -BackupPassword ([string]$dot['GMS_BACKUP_PASSWORD']) `
                        -RestoreUser $rRst -RestorePassword ([string]$dot['GMS_RESTORE_PASSWORD']) `
                        -DockerBinary $dockerExec | Out-Null
                }
            }

            # Run candidate migrator against isolated prep PG
            $prepEnvMap = Build-GmsServiceEnvironmentMap -Context $Context -ServiceName 'migrator'
            $prepEnvFile = Write-GmsTransientEnvFile -WorkspaceRoot $EffectiveStateRoot -EnvMap $prepEnvMap
            $migPrepArgs = @('run', '--rm', '--pull=never', '--name', $prepMig, '--network', $prepNet, '--env-file', $prepEnvFile, [string]$Context['MigratorImage'], 'node', '/app/node_modules/prisma/build/index.js', 'migrate', 'deploy')
            $migPrepRes = Invoke-GmsNativeProcess -FilePath $dockerExec -ArgumentList $migPrepArgs -TimeoutMs 120000
            if ($migPrepRes.ExitCode -ne 0) {
                throw "Isolated Prepare migration rehearsal failed (Exit=$($migPrepRes.ExitCode)): $($migPrepRes.Stderr)`n$($migPrepRes.Stdout)"
            }
            $invPrepArgs = @('run', '--rm', '--pull=never', '--network', $prepNet, '--env-file', $prepEnvFile, [string]$Context['MigratorImage'], 'sh', '-c', 'node scripts/verify-migration-invariants.js && node scripts/enforce-audit-immutability.js')
            $invPrepRes = Invoke-GmsNativeProcess -FilePath $dockerExec -ArgumentList $invPrepArgs -TimeoutMs 60000
            if ($invPrepRes.ExitCode -ne 0) {
                throw "Isolated Prepare migration invariants failed (Exit=$($invPrepRes.ExitCode)): $($invPrepRes.Stderr)`n$($invPrepRes.Stdout)"
            }

            # Test candidate backend compatibility against isolated rehearsed DB
            $bePrepEnvMap = Build-GmsServiceEnvironmentMap -Context $Context -ServiceName 'backend'
            $bePrepEnvMap['UPLOAD_DIR'] = '/tmp'
            $bePrepEnvMap['LOCAL_BACKUP_DIR'] = '/tmp'
            $bePrepEnvMap['OFFSITE_BACKUP_DIR'] = '/tmp'
            $bePrepEnvFile = Write-GmsTransientEnvFile -WorkspaceRoot $EffectiveStateRoot -EnvMap $bePrepEnvMap
            try {
                $bePrepArgs = @('run', '-d', '--pull=never', '--restart=no', '--name', $prepBe, '--network', $prepNet, '--env-file', $bePrepEnvFile, [string]$Context['BackendImage'])
                $beLaunch = Invoke-GmsNativeProcess -FilePath $dockerExec -ArgumentList $bePrepArgs -TimeoutMs 30000
                if ($beLaunch.ExitCode -ne 0) { throw "Failed launching prep backend: $($beLaunch.Stderr)" }
                $beReady = $false
                for ($bi = 0; $bi -lt 30; $bi++) {
                    $pr = Invoke-GmsNativeProcess -FilePath $dockerExec -ArgumentList @('exec', $prepBe, 'node', '-e', "require('http').get('http://127.0.0.1:3001/api/health/liveness',(r)=>process.exit(r.statusCode===200?0:1)).on('error',()=>process.exit(1))") -TimeoutMs 5000
                    if ($pr.ExitCode -eq 0) { $beReady = $true; break }
                    Start-Sleep -Seconds 1
                }
                if (-not $beReady) { throw "Isolated prep backend '$prepBe' failed readiness against rehearsed schema." }
            } finally {
                Remove-Item -LiteralPath $bePrepEnvFile -Force -ErrorAction SilentlyContinue
            }

            $rehearsalSummary['passed'] = $true
            $rehearsalSummary['migrationsApplied'] = $expectedMigMap.Count
            $rehearsalSummary['backendHealthOk'] = $true
            Write-Host "  [PASS] Isolated migration + backend compatibility rehearsal succeeded ($($expectedMigMap.Count) migrations)." -ForegroundColor Green
        } finally {
            if ($prepEnvFile -and (Test-Path -LiteralPath $prepEnvFile -PathType Leaf)) { Remove-Item -LiteralPath $prepEnvFile -Force -ErrorAction SilentlyContinue }
            foreach ($dc in @($prepBe, $prepMig, $prepPg)) {
                [void](Invoke-GmsNativeProcess -FilePath $dockerExec -ArgumentList @('rm', '-f', '-v', $dc) -TimeoutMs 15000)
            }
            [void](Invoke-GmsNativeProcess -FilePath $dockerExec -ArgumentList @('volume', 'rm', '-f', $prepVol) -TimeoutMs 15000)
            [void](Invoke-GmsNativeProcess -FilePath $dockerExec -ArgumentList @('network', 'rm', $prepNet) -TimeoutMs 15000)
        }
    }

    $swTotal.Stop()
    $timings['preStaging'] = [int]$swTotal.ElapsedMilliseconds
    $specSha = Get-GmsFileSha256Safe -FilePath $EffectiveRuntimeSpecPath
    $preparedObj = [ordered]@{
        schemaVersion        = '1.0.0'
        operationId          = $prepOpId
        status               = 'PREPARATION_COMPLETED'
        targetReleaseTag     = $TargetReleaseTag
        exactSourceGitSha    = $exactSha
        previousReleaseSha   = $PreviousReleaseTag
        runtimeMode          = $RuntimeMode
        runtimeSpecPath      = $EffectiveRuntimeSpecPath
        runtimeSpecSha256    = $specSha
        dbInstallationUuid   = $dbUuid
        targetDigests        = [ordered]@{ backend = $BackendDigest; frontend = $FrontendDigest; migrator = $MigratorDigest }
        previousDigests      = [ordered]@{ backend = $PreviousBackendDigest; frontend = $PreviousFrontendDigest; migrator = $PreviousMigratorDigest }
        expectedMigrations   = @($expectedMigMap.Keys)
        expectedChecksums    = $expectedMigMap
        pendingMigrations    = $pendingMigs
        preliminaryBackupId  = $prelimBkpId
        preliminaryManifest  = $prelimManPath
        systemResources      = $sysRes
        roleChecks           = @($roleCheck.Keys)
        rehearsal            = $rehearsalSummary
        timingsMs            = $timings
        preparedAtUtc        = (Get-Date).ToUniversalTime().ToString('o')
    }
    [void](Write-GmsPreparedReleaseArtifact -WorkspaceRoot $EffectiveStateRoot -PreparedData $preparedObj)
    $reportOut = if (-not [string]::IsNullOrWhiteSpace($ReadinessReportPath)) { $ReadinessReportPath } else { Join-Path $EffectiveStateRoot "deploy\prepare-readiness-$($prepOpId.Substring(0,8)).json" }
    [void](Write-GmsAtomicJsonFile -Path $reportOut -Data $preparedObj -Depth 12)
    Write-Host "[GMS PREPARE COMPLETED] Deployment readiness report written: $reportOut (PreStaging=$($timings['preStaging'])ms)" -ForegroundColor Green
    return 0
}

function Show-GmsStatusReport {
    param([Parameter(Mandatory = $true)][hashtable]$Context)
    $ledger = Get-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot
    $prepared = $null; try { $prepared = Get-GmsPreparedReleaseArtifact -WorkspaceRoot $EffectiveStateRoot } catch {}
    $migState = $null; try { $migState = Get-GmsMigratorExecutionState -WorkspaceRoot $EffectiveStateRoot } catch {}
    $freeze = Test-GmsActiveOperationFreeze -WorkspaceRoot $EffectiveStateRoot

    $migContainers = @(Get-GmsMigratorContainerRuntimeState -Context $Context)
    $runningMig = (@($migContainers | Where-Object { $_.Running }).Count -gt 0)
    $adv = Test-GmsPostgresAdvisoryLockActive -Context $Context
    $liveTxCnt = Get-GmsLiveTransactionCount -Context $Context

    $stTargetTag = if ($TargetReleaseTag) { $TargetReleaseTag } elseif ($ledger -and $ledger.PSObject.Properties['targetReleaseTag']) { [string]$ledger.targetReleaseTag } else { '' }
    $prepMatch = ($prepared -and $prepared.PSObject.Properties['expectedChecksums'] -and (-not $stTargetTag -or ($prepared.PSObject.Properties['targetReleaseTag'] -and [string]$prepared.targetReleaseTag -eq $stTargetTag)))
    $expMap = if ($prepMatch) { ConvertFrom-GmsHashtable -InputObject $prepared.expectedChecksums } else { Resolve-ExpectedMigrationChecksumMap -ManifestPath $ResolvedTargetManifest -Context $Context }
    $dbMig = Get-GmsDatabaseMigrationState -Context $Context -ExpectedMigrationChecksums $expMap
    $decision = Resolve-GmsDeploymentRecoveryDecision -WorkspaceRoot $EffectiveStateRoot -Ledger $ledger -MigratorState $migState -MigratorContainerRunning $runningMig -DbAdvisoryLockHeld $adv.Active -DbMigrationStatus $dbMig -CurrentLiveTxCount $liveTxCnt

    $report = [ordered]@{
        timestampUtc      = (Get-Date).ToUniversalTime().ToString('o')
        stateRoot         = $EffectiveStateRoot
        freezeState       = $freeze
        ledger            = $ledger
        preparedArtifact  = $prepared
        migratorState     = $migState
        migratorRunning   = $runningMig
        advisoryLockHeld  = $adv.Active
        dbMigrationState  = $dbMig
        liveTxCount       = $liveTxCnt
        recoveryDecision  = $decision
    }
    Write-Host ($report | ConvertTo-Json -Depth 10)
    return 0
}

if ($ExportFunctionsOnly) {
    return
}

[bool]$IsProductionMode = [bool]($RequireDigest -or ($ComposeFile -like "*prod*") -or ($RuntimeMode -eq "DockerCli"))
[bool]$EffectiveRequireNginx = if ($PSBoundParameters.ContainsKey('RequireNginx')) { [bool]$RequireNginx } elseif ($script:LoadedRuntimeSpec) { [bool]$script:LoadedRuntimeSpec['gateway']['requireNginx'] } else { $IsProductionMode }

# STRICT PRODUCTION FAULT INJECTION GUARD (FAIL-CLOSED: ZERO PRODUCTION OVERRIDES)
[string]$EffectiveDeployFault = if ($FaultInjectionPhase) { $FaultInjectionPhase } else { $env:GMS_FAULT_INJECTION_PHASE }
if (-not [string]::IsNullOrWhiteSpace($EffectiveDeployFault)) {
    [bool]$isStrictProdTarget = (($RuntimeMode -ne 'DockerCli') -and ($ComposeFile -like "*prod*")) -or ($EffectiveRuntimeSpecPath -like "*gms-production.runtime.json") -or ($ProjectName -like "*prod*") -or ($ProjectName -eq "aplikasigatemanagementsystem") -or ($EffectiveDbContainerName -eq "gate-system-postgres")
    if ($isStrictProdTarget) {
        throw "[CRITICAL GOVERNANCE VIOLATION] Fault injection (-FaultInjectionPhase '$EffectiveDeployFault') is unconditionally blocked on production deployments. Zero overrides permitted on production."
    }
    if ($IsProductionMode -and $env:GMS_ISOLATED_DRILL_ENVIRONMENT -ne 'TRUE') {
        throw "[CRITICAL GOVERNANCE VIOLATION] Fault injection (-FaultInjectionPhase '$EffectiveDeployFault') is unconditionally blocked unless GMS_ISOLATED_DRILL_ENVIRONMENT=TRUE on a verified non-production target."
    }
}

# Crash / Interrupted Deployment Detection Guard (prevents double-run over half-migrated state)
$existingLedger = Get-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot
if ($existingLedger -and ($existingLedger.phase -notin @('COMPLETED', 'ROLLBACK_COMPLETED', '')) -and (-not $RecoverInterrupted) -and (-not $RollbackOnly) -and (-not $PreflightOnly) -and (-not $PlanOnly) -and (-not $StatusOnly) -and (-not $ResumeDeployment) -and (-not $PrepareOnly)) {
    throw "[CRITICAL RECOVERY GUARD] Interrupted deployment ledger detected (Operation=$($existingLedger.operation), Phase=$($existingLedger.phase), Target=$($existingLedger.targetReleaseTag), Updated=$($existingLedger.updatedAtUtc)). Re-run with -Action Resume, -RecoverInterrupted, or perform coordinated -RollbackOnly before starting a new deployment."
}

# Explicit runtime adapter selection (FAIL-CLOSED: no silent fallback between Compose and DockerCli)
$script:SelectedRuntimeAdapter = Select-GmsRuntimeAdapter -RuntimeMode $RuntimeMode -SkipBinaryChecks:$SkipBinarySignatureCheck -SkipComposeBinarySignatureCheck:$SkipBinarySignatureCheck
if ($RuntimeMode -eq "DockerCli" -and $script:SelectedRuntimeAdapter.DockerBinary) {
    $script:VerifiedDockerBinary = [string]$script:SelectedRuntimeAdapter.DockerBinary
    Set-GmsVerifiedDockerBinary -BinaryPath $script:VerifiedDockerBinary
}

$script:SharedDeploymentLock = $null
if ($StatusOnly) {
    $stCtx = Get-GmsOrchestratorContext -Mode $RuntimeMode -Proj $ProjectName -Comp $ComposeFile
    [void](Show-GmsStatusReport -Context $stCtx)
    exit 0
}

if ($PrepareOnly) {
    if ($IsProductionMode -and (-not $BackendDigest -or -not $FrontendDigest -or -not $MigratorDigest)) {
        throw "[GMS IMMUTABILITY VIOLATION] Production Prepare requires SHA-256 image digests for BackendDigest, FrontendDigest, and MigratorDigest."
    }
    $env:RELEASE_TAG = $TargetReleaseTag
    $env:BACKEND_IMAGE = if ($BackendDigest) { "${BackendRepository}@$BackendDigest" } else { "${BackendRepository}:$TargetReleaseTag" }
    $env:FRONTEND_IMAGE = if ($FrontendDigest) { "${FrontendRepository}@$FrontendDigest" } else { "${FrontendRepository}:$TargetReleaseTag" }
    $env:MIGRATOR_IMAGE = if ($MigratorDigest) { "${MigratorRepository}@$MigratorDigest" } else { "${MigratorRepository}:$TargetReleaseTag" }
    $prepCtx = Get-GmsOrchestratorContext -Mode $RuntimeMode -Proj $ProjectName -Comp $ComposeFile
    [void](Invoke-GmsPreparePhase -Context $prepCtx)
    exit 0
}

if ($ResumeDeployment) {
    if (-not $existingLedger) {
        throw "[CRITICAL RESUME HARD STOP] No runtime ledger found in '$EffectiveStateRoot\maintenance' to resume."
    }
    $opToResume = if ($existingLedger.PSObject.Properties['operationId'] -and -not [string]::IsNullOrWhiteSpace([string]$existingLedger.operationId)) {
        [string]$existingLedger.operationId
    } else {
        throw "[CRITICAL RESUME HARD STOP] Runtime ledger is missing operationId."
    }
    if (-not $TargetReleaseTag -and $existingLedger.PSObject.Properties['targetReleaseTag']) {
        $TargetReleaseTag = [string]$existingLedger.targetReleaseTag
    }
    if ($existingLedger.PSObject.Properties['targetDigests'] -and $existingLedger.targetDigests) {
        if (-not $BackendDigest -and $existingLedger.targetDigests.PSObject.Properties['backend']) { $BackendDigest = [string]$existingLedger.targetDigests.backend }
        if (-not $FrontendDigest -and $existingLedger.targetDigests.PSObject.Properties['frontend']) { $FrontendDigest = [string]$existingLedger.targetDigests.frontend }
        if (-not $MigratorDigest -and $existingLedger.targetDigests.PSObject.Properties['migrator']) { $MigratorDigest = [string]$existingLedger.targetDigests.migrator }
    }
    if ($existingLedger.PSObject.Properties['previousDigests'] -and $existingLedger.previousDigests) {
        if (-not $PreviousBackendDigest -and $existingLedger.previousDigests.PSObject.Properties['backend']) { $PreviousBackendDigest = [string]$existingLedger.previousDigests.backend }
        if (-not $PreviousFrontendDigest -and $existingLedger.previousDigests.PSObject.Properties['frontend']) { $PreviousFrontendDigest = [string]$existingLedger.previousDigests.frontend }
        if (-not $PreviousMigratorDigest -and $existingLedger.previousDigests.PSObject.Properties['migrator']) { $PreviousMigratorDigest = [string]$existingLedger.previousDigests.migrator }
    }
    if (-not $PreviousReleaseTag -or $PreviousReleaseTag -eq 'stable') {
        if ($existingLedger.PSObject.Properties['previousReleaseSha'] -and -not [string]::IsNullOrWhiteSpace([string]$existingLedger.previousReleaseSha)) {
            $PreviousReleaseTag = [string]$existingLedger.previousReleaseSha
        }
    }

    $env:RELEASE_TAG = $TargetReleaseTag
    $env:BACKEND_IMAGE = if ($BackendDigest) { "${BackendRepository}@$BackendDigest" } else { "${BackendRepository}:$TargetReleaseTag" }
    $env:FRONTEND_IMAGE = if ($FrontendDigest) { "${FrontendRepository}@$FrontendDigest" } else { "${FrontendRepository}:$TargetReleaseTag" }
    $env:MIGRATOR_IMAGE = if ($MigratorDigest) { "${MigratorRepository}@$MigratorDigest" } else { "${MigratorRepository}:$TargetReleaseTag" }

    $script:SharedDeploymentLock = Enter-GmsDeploymentLock -WorkspaceRoot $EffectiveStateRoot -Operation 'Resume' -TargetReleaseTag $TargetReleaseTag -RuntimeMode $RuntimeMode -OperationId $opToResume
    $script:CurrentOperationId = $opToResume
    $prevDigsMapR = @{ backend = $PreviousBackendDigest; frontend = $PreviousFrontendDigest; migrator = $PreviousMigratorDigest }
    $tgtDigsMapR  = @{ backend = $BackendDigest; frontend = $FrontendDigest; migrator = $MigratorDigest }
    try {
        $isProdRes = ($ComposeFile -like "*prod*" -or $RequireDigest -or $RuntimeMode -eq "DockerCli")
        $resGitSha = Resolve-ReleaseGitSha -TargetReleaseTag $TargetReleaseTag -RejectShortShaTarget:$isProdRes
        $resCtx = Get-GmsOrchestratorContext -Mode $RuntimeMode -Proj $ProjectName -Comp $ComposeFile -GitSha $resGitSha
        [void](Invoke-GmsRuntimePreflight -Context $resCtx)
        $resSmokeTool = Assert-GmsSmokeToolchainReady -SmokeScriptPath (Join-Path $PSScriptRoot "prod-smoke-readonly.js")
        $script:VerifiedNodeBinary = $resSmokeTool.NodeBinary

        # Verify target digests exist & spec checksum matches ledger
        $ledSpecSha = if ($existingLedger.PSObject.Properties['runtimeSpecSha256']) { [string]$existingLedger.runtimeSpecSha256 } else { '' }
        $actSpecSha = Get-GmsFileSha256Safe -FilePath $EffectiveRuntimeSpecPath
        if ($ledSpecSha -and $actSpecSha -and $ledSpecSha -ne $actSpecSha) {
            throw "CRITICAL RESUME HARD STOP: Runtime spec SHA mismatch vs ledger ($actSpecSha != $ledSpecSha)."
        }
        if (-not (Verify-Image-Exists -Tag $TargetReleaseTag -BackendDig $BackendDigest -FrontendDig $FrontendDigest -MigratorDig $MigratorDigest)) {
            throw "CRITICAL RESUME HARD STOP: Target release images not available locally or digest mismatch."
        }
        $dbUuidNow = Get-GmsDbInstallationUuid -DbContainer $EffectiveDbContainerName -EnvPath $EffectiveEnvFilePath
        $ledUuid = if ($existingLedger.PSObject.Properties['dbInstallationUuid']) { [string]$existingLedger.dbInstallationUuid } else { '' }
        if ($ledUuid -and $dbUuidNow -and $ledUuid -ne $dbUuidNow) {
            throw "CRITICAL RESUME HARD STOP: Live DB Installation UUID '$dbUuidNow' mismatches ledger '$ledUuid'."
        }

        $prepArt = $null; try { $prepArt = Get-GmsPreparedReleaseArtifact -WorkspaceRoot $EffectiveStateRoot } catch {}
        $migStateObj = $null; try { $migStateObj = Get-GmsMigratorExecutionState -WorkspaceRoot $EffectiveStateRoot } catch {}
        $prepMatchesTarget = ($prepArt -and $prepArt.PSObject.Properties['expectedChecksums'] -and $prepArt.PSObject.Properties['targetReleaseTag'] -and [string]$prepArt.targetReleaseTag -eq $TargetReleaseTag)
        $expMigCheck = if ($prepMatchesTarget) { ConvertFrom-GmsHashtable -InputObject $prepArt.expectedChecksums } else { Resolve-ExpectedMigrationChecksumMap -ManifestPath $ResolvedTargetManifest -Context $resCtx }

        $liveRunContainers = @(Get-GmsMigratorContainerRuntimeState -Context $resCtx | Where-Object { $_.Running })
        $advCheck = Test-GmsPostgresAdvisoryLockActive -Context $resCtx
        $liveWmCheck = Get-GmsLiveDbActivityWatermark -Context $resCtx
        $liveTxCheck = if ($null -ne $liveWmCheck) { [int]$liveWmCheck['transactionCount'] } else { Get-GmsLiveTransactionCount -Context $resCtx }
        $maintActiveNow = (Test-Path -LiteralPath (Join-Path $EffectiveStateRoot 'maintenance\active') -PathType Leaf)
        $dbMigNow = Get-GmsDatabaseMigrationState -Context $resCtx -ExpectedMigrationChecksums $expMigCheck
        $decision = Resolve-GmsDeploymentRecoveryDecision -WorkspaceRoot $EffectiveStateRoot -Ledger $existingLedger -MigratorState $migStateObj -MigratorContainerRunning ($liveRunContainers.Count -gt 0) -DbAdvisoryLockHeld $advCheck.Active -DbMigrationStatus $dbMigNow -CurrentLiveTxCount $liveTxCheck -CurrentLiveDbWatermark $liveWmCheck -MaintenanceActivePresent $maintActiveNow
        Write-Host "[GMS Resume Decision] Scenario=$($decision.Scenario), Action=$($decision.RecommendedAction) :: $($decision.Reason)" -ForegroundColor Cyan

        # Verify target image provenance + manifest + labels on Resume (fail-closed)
        [void](Assert-ReleaseProvenance `
            -ExpectedGitSha $resGitSha `
            -TargetManifestPath $ResolvedTargetManifest `
            -BackendImageTag "${BackendRepository}:${TargetReleaseTag}" `
            -FrontendImageTag "${FrontendRepository}:${TargetReleaseTag}" `
            -MigratorImageTag "${MigratorRepository}:${TargetReleaseTag}" `
            -ExpectedBackendDigest $BackendDigest `
            -ExpectedFrontendDigest $FrontendDigest `
            -ExpectedMigratorDigest $MigratorDigest `
            -StrictManifestProvenance:$isProdRes `
            -RequireManifest:$isProdRes `
            -RequireImageLabels:$isProdRes)

        if ($prepArt -and $prepArt.PSObject.Properties['operationId'] -and [string]$prepArt.operationId -eq $opToResume) {
            if ([string]$prepArt.targetReleaseTag -ne $TargetReleaseTag) {
                throw "CRITICAL RESUME HARD STOP: Prepared artifact targetReleaseTag '$($prepArt.targetReleaseTag)' mismatches '$TargetReleaseTag'."
            }
            if ($prepArt.PSObject.Properties['runtimeSpecSha256'] -and $actSpecSha -and [string]$prepArt.runtimeSpecSha256 -ne $actSpecSha) {
                throw "CRITICAL RESUME HARD STOP: Prepared runtimeSpecSha256 '$($prepArt.runtimeSpecSha256)' mismatches live spec '$actSpecSha'."
            }
            if ($prepArt.PSObject.Properties['dbInstallationUuid'] -and -not [string]::IsNullOrWhiteSpace([string]$prepArt.dbInstallationUuid) -and -not [string]::IsNullOrWhiteSpace($dbUuidNow) -and [string]$prepArt.dbInstallationUuid -ne $dbUuidNow) {
                throw "CRITICAL RESUME HARD STOP: Prepared dbInstallationUuid '$($prepArt.dbInstallationUuid)' mismatches live '$dbUuidNow'."
            }
            if ($isProdRes -and $env:GMS_ISOLATED_DRILL_ENVIRONMENT -ne 'TRUE') {
                $prepReh = if ($prepArt.PSObject.Properties['rehearsal']) { $prepArt.rehearsal } else { $null }
                if (-not $prepReh -or -not ($prepReh.PSObject.Properties['executed'] -and [bool]$prepReh.executed) -or -not ($prepReh.PSObject.Properties['passed'] -and [bool]$prepReh.passed)) {
                    throw "CRITICAL RESUME HARD STOP: Production prepared artifact lacks passed isolated rehearsal."
                }
            }
        }

        if ($decision.Scenario -eq 'ALREADY_COMPLETED') {
            Write-Host "[GMS Resume] Deployment already completed. Nothing to resume." -ForegroundColor Green
            exit 0
        }
        if ($decision.Scenario -eq 'POST_TRAFFIC_FAILURE') {
            throw "CRITICAL GOVERNANCE HARD STOP: $($decision.Reason)"
        }
        if ($decision.Scenario -eq 'PRE_MUTATION_FAILURE') {
            [void](Write-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot -Operation 'Resume' -Phase 'COMPLETED' -OperationId $opToResume -PreviousReleaseSha $PreviousReleaseTag -TargetReleaseTag $TargetReleaseTag -RuntimeMode $RuntimeMode -PreviousDigests $prevDigsMapR -TargetDigests $tgtDigsMapR -RuntimeSpecPath $EffectiveRuntimeSpecPath -MutationStarted $false -MigrationStarted $false -Notes 'Clean pre-mutation abort verified.')
            Write-Host "[GMS Resume] Pre-mutation failure reconciled cleanly; existing production untouched." -ForegroundColor Green
            exit 0
        }
        if ($decision.Scenario -eq 'POST_FREEZE_PRE_MIGRATION') {
            if ($RollbackOnly -or $NoSchemaChangeVerified) {
                Execute-Rollback -PrevTag $PreviousReleaseTag -PrevBackendDig $PreviousBackendDigest -PrevFrontendDig $PreviousFrontendDigest -PrevMigratorDig $PreviousMigratorDigest -CompFile $ComposeFile -ProjName $ProjectName -IsStrictProd $IsProductionMode -RollbackManifestPath '' -RequireDbRollback $false -EnforceNginx $EffectiveRequireNginx -BackendRepo $BackendRepository -FrontendRepo $FrontendRepository -MigratorRepo $MigratorRepository
                exit 0
            }
            throw "POST_FREEZE_PRE_MIGRATION: Writers frozen before migration started. Run -Action Commit (after Prepare) or -Action Recover/-RollbackOnly -NoSchemaChangeVerified without DB restore."
        }

        $resTimings = [ordered]@{}
        $capManPath = if ($existingLedger.PSObject.Properties['rollbackManifestPath']) { [string]$existingLedger.rollbackManifestPath } else { '' }
        $capSnapPath = if ($existingLedger.PSObject.Properties['snapshotPath']) { [string]$existingLedger.snapshotPath } else { '' }
        $capBkpId = 'RESUMED'
        if ($capManPath -and (Test-Path -LiteralPath $capManPath -PathType Leaf)) {
            try { $capBkpId = [string](Get-Content -LiteralPath $capManPath -Raw | ConvertFrom-Json).backupId } catch {}
        }

        if ($decision.Scenario -eq 'MIGRATION_STILL_RUNNING') {
            if ($liveRunContainers.Count -gt 0) {
                Write-Host "[GMS Resume] Monitoring active migrator container '$($liveRunContainers[0].ContainerName)'..." -ForegroundColor Yellow
                $wRes = Wait-GmsDockerCliResilientMigrator -Context $resCtx -ContainerName $liveRunContainers[0].ContainerName -OperationId $opToResume -TargetReleaseTag $TargetReleaseTag -MonitorTimeoutSeconds $MigrationTimeoutSeconds
                if ($wRes.Status -eq 'RUNNING_TIMEOUT') {
                    [void](Write-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot -Operation 'Resume' -Phase 'MIGRATION_RUNNING' -OperationId $opToResume -PreviousReleaseSha $PreviousReleaseTag -TargetReleaseTag $TargetReleaseTag -RuntimeMode $RuntimeMode -PreviousDigests $prevDigsMapR -TargetDigests $tgtDigsMapR -RuntimeSpecPath $EffectiveRuntimeSpecPath -RollbackManifestPath $capManPath -SnapshotPath $capSnapPath -MutationStarted $true -MigrationStarted $true -DbInstallationUuid $ledUuid -Notes 'Migrator still running at monitor timeout.')
                    exit 125
                }
                if ($wRes.ExitCode -ne 0 -or $wRes.OOMKilled) {
                    throw "Resumed migrator exited with failure (Exit=$($wRes.ExitCode), OOM=$($wRes.OOMKilled)). Maintenance preserved."
                }
                [void](Write-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot -Operation 'Resume' -Phase 'MIGRATION_COMPLETED' -OperationId $opToResume -PreviousReleaseSha $PreviousReleaseTag -TargetReleaseTag $TargetReleaseTag -RuntimeMode $RuntimeMode -PreviousDigests $prevDigsMapR -TargetDigests $tgtDigsMapR -RuntimeSpecPath $EffectiveRuntimeSpecPath -RollbackManifestPath $capManPath -SnapshotPath $capSnapPath -MutationStarted $true -MigrationStarted $true -DbInstallationUuid $ledUuid -DeploymentCheckpoints @{ MIGRATION_COMPLETED = $true })
            } else {
                throw "CRITICAL CONCURRENCY HOLD: Advisory lock held in PostgreSQL without matching container. Wait or reconcile manually."
            }
        } elseif ($decision.Scenario -eq 'MIGRATION_PARTIAL_OR_FAILED') {
            throw "CRITICAL RESUME HARD STOP: Migration state is partial or failed ($($dbMigNow.UnfinishedCount) unfinished, matchesExpected=$($dbMigNow.MatchesExpected)). Maintenance remains active; auto-resolving failed migrations is prohibited. Reconcile or run -Action Recover."
        }

        # Verify Migration Completion Gate (zero repeat migrations, and never fabricate migrator exit code!)
        $dcpNow = if ($existingLedger.PSObject.Properties['deploymentCheckpoints']) { $existingLedger.deploymentCheckpoints } else { $null }
        $migStateLatest = $null; try { $migStateLatest = Get-GmsMigratorExecutionState -WorkspaceRoot $EffectiveStateRoot } catch {}
        [int]$resMigExitCode = -1
        [bool]$resMigOom = $false
        [string]$resMigVerMode = 'LegacySchemaVerificationWithoutExitCode'
        [bool]$allowMissingExitCode = $true
        if ($migStateLatest -and $migStateLatest.PSObject.Properties['operationId'] -and [string]$migStateLatest.operationId -eq $opToResume -and $null -ne $migStateLatest.exitCode) {
            $resMigExitCode = [int]$migStateLatest.exitCode
            $resMigOom = if ($migStateLatest.PSObject.Properties['oomKilled']) { [bool]$migStateLatest.oomKilled } else { $false }
            $resMigVerMode = 'MigratorExitCodeVerified'
            $allowMissingExitCode = $false
        } elseif ($migStateLatest -and $migStateLatest.PSObject.Properties['operationId'] -and [string]$migStateLatest.operationId -eq $opToResume -and [string]$migStateLatest.status -eq 'MONITOR_TIMEOUT') {
            $resMigVerMode = 'LegacySchemaVerificationAfterMonitorTimeout'
        }
        [bool]$resReqRoleGrants = (Test-GmsHasDbRoleGrantVars -Context $resCtx)
        [void](Assert-GmsMigrationCompletionGate -Context $resCtx -ExpectedMigrationChecksums $expMigCheck -MigratorExitCode $resMigExitCode -MigratorOomKilled $resMigOom -AllowMissingExitCodeForLegacySchemaOnly:$allowMissingExitCode -RunMigratorInvariantScripts:(($null -ne $resCtx['Spec']) -and -not $SkipIsolatedRehearsal) -VerifyCoreTablesAndConstraints -RequireDatabaseRoleGrants:$resReqRoleGrants)
        [void](Write-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot -Operation 'Resume' -Phase 'MIGRATION_VERIFIED' -OperationId $opToResume -PreviousReleaseSha $PreviousReleaseTag -TargetReleaseTag $TargetReleaseTag -RuntimeMode $RuntimeMode -PreviousDigests $prevDigsMapR -TargetDigests $tgtDigsMapR -RuntimeSpecPath $EffectiveRuntimeSpecPath -RollbackManifestPath $capManPath -SnapshotPath $capSnapPath -MutationStarted $true -MigrationStarted $true -DbInstallationUuid $ledUuid -MigrationVerificationMode $resMigVerMode -DeploymentCheckpoints @{ MIGRATION_COMPLETED = $true; MIGRATION_VERIFIED = $true })
        if ($FaultInjectionPhase -eq 'AFTER_MIGRATION_VERIFIED' -or $FaultInjectionPhase -eq 'AFTER_MIGRATION' -or $env:GMS_FAULT_INJECTION_PHASE -in @('AFTER_MIGRATION', 'AFTER_MIGRATION_VERIFIED')) {
            throw "INJECTED_FAULT_AFTER_MIGRATION_VERIFIED: Simulated interruption after verified migration completion."
        }

        $skipContainers = ($null -ne $dcpNow -and $dcpNow.PSObject.Properties['BACKEND_HEALTHY'] -and [bool]$dcpNow.BACKEND_HEALTHY -and $dcpNow.PSObject.Properties['FRONTEND_HEALTHY'] -and [bool]$dcpNow.FRONTEND_HEALTHY)
        if ($skipContainers) {
            try {
                [void](Wait-GmsDockerCliContainerHealthy -ContainerName ([string]$resCtx['Spec']['services']['backend']['containerName']) -TimeoutSeconds 5 -DockerExecutor $null)
                [void](Wait-GmsDockerCliContainerHealthy -ContainerName ([string]$resCtx['Spec']['services']['frontend']['containerName']) -TimeoutSeconds 5 -AllowRunningWithoutHealthcheck -DockerExecutor $null)
                $dkBinRes = if (-not [string]::IsNullOrWhiteSpace($script:VerifiedDockerBinary)) { $script:VerifiedDockerBinary } else { 'docker' }
                $expBeId = (Invoke-GmsNativeProcess -FilePath $dkBinRes -ArgumentList @('image', 'inspect', '--format', '{{.Id}}', [string]$resCtx['BackendImage']) -TimeoutMs 10000).Stdout.Trim()
                $actBeId = (Invoke-GmsNativeProcess -FilePath $dkBinRes -ArgumentList @('inspect', '--format', '{{.Image}}', [string]$resCtx['Spec']['services']['backend']['containerName']) -TimeoutMs 10000).Stdout.Trim()
                $expFeId = (Invoke-GmsNativeProcess -FilePath $dkBinRes -ArgumentList @('image', 'inspect', '--format', '{{.Id}}', [string]$resCtx['FrontendImage']) -TimeoutMs 10000).Stdout.Trim()
                $actFeId = (Invoke-GmsNativeProcess -FilePath $dkBinRes -ArgumentList @('inspect', '--format', '{{.Image}}', [string]$resCtx['Spec']['services']['frontend']['containerName']) -TimeoutMs 10000).Stdout.Trim()
                if (-not $expBeId -or $expBeId -ne $actBeId -or -not $expFeId -or $expFeId -ne $actFeId) {
                    $skipContainers = $false
                }
                if ($skipContainers -and $RuntimeMode -eq 'Compose') {
                    $beCompProj = (Invoke-GmsNativeProcess -FilePath $dkBinRes -ArgumentList @('inspect', '--format', '{{index .Config.Labels "com.docker.compose.project"}}', [string]$resCtx['Spec']['services']['backend']['containerName']) -TimeoutMs 10000).Stdout.Trim()
                    $feCompProj = (Invoke-GmsNativeProcess -FilePath $dkBinRes -ArgumentList @('inspect', '--format', '{{index .Config.Labels "com.docker.compose.project"}}', [string]$resCtx['Spec']['services']['frontend']['containerName']) -TimeoutMs 10000).Stdout.Trim()
                    if ($beCompProj -ne $ProjectName -or $feCompProj -ne $ProjectName) {
                        $skipContainers = $false
                    }
                }
            } catch {
                $skipContainers = $false
            }
        }
        $skipSmoke = $false
        if ($null -ne $dcpNow -and $dcpNow.PSObject.Properties['SMOKE_VERIFIED'] -and [bool]$dcpNow.SMOKE_VERIFIED -and $skipContainers) {
            $sb = if ($existingLedger.PSObject.Properties['smokeVerificationBinding']) { $existingLedger.smokeVerificationBinding } else { $null }
            $effApiNow = (Resolve-GmsSmokeTargetUrls -Spec $resCtx['Spec'] -EnvPath $EffectiveEnvFilePath).ApiUrl
            if ($null -ne $sb -and
                [string]$sb.operationId -eq $opToResume -and
                [string]$sb.targetReleaseTag -eq $TargetReleaseTag -and
                [string]$sb.runtimeMode -eq $RuntimeMode -and
                [string]$sb.runtimeSpecSha256 -eq $actSpecSha -and
                ([string]::IsNullOrWhiteSpace([string]$sb.dbInstallationUuid) -or [string]$sb.dbInstallationUuid -eq $dbUuidNow) -and
                [string]$sb.backendDigest -eq $BackendDigest -and
                [string]$sb.frontendDigest -eq $FrontendDigest -and
                [string]$sb.migratorDigest -eq $MigratorDigest -and
                ([string]::IsNullOrWhiteSpace([string]$sb.apiUrl) -or [string]$sb.apiUrl -eq $effApiNow)) {
                $skipSmoke = $true
            } else {
                Write-Warning "[GMS Resume] Prior SMOKE_VERIFIED binding is absent or mismatched with current runtime/DB/image/spec context; forcing fresh strict smoke verification."
            }
        }

        [void](Invoke-GmsPostMigrationVerifyAndFinalize `
            -Context $resCtx -Operation 'Resume' -OperationId $opToResume `
            -TargetReleaseTag $TargetReleaseTag -ExactSourceGitSha $resGitSha -PreviousReleaseTag $PreviousReleaseTag `
            -PreviousDigests $prevDigsMapR -TargetDigests $tgtDigsMapR `
            -CapturedManifestPath $capManPath -CapturedPreDeployBackupId $capBkpId -CapturedSnapshotPath $capSnapPath `
            -DbInstallUuid $(if ($ledUuid) { $ledUuid } else { $dbUuidNow }) `
            -TimingsMs $resTimings -SkipDeployContainers:$skipContainers -SkipAuthAndSmoke:$skipSmoke)

        Write-Host "[GMS RESUME SUCCESS] Forward resume completed for [$TargetReleaseTag] (0 repeated migrations, 0 DB restores)." -ForegroundColor Green
        exit 0
    } catch {
        [void](Write-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot -Operation 'Resume' -Phase 'FAILED' -OperationId $opToResume -PreviousReleaseSha $PreviousReleaseTag -TargetReleaseTag $TargetReleaseTag -RuntimeMode $RuntimeMode -PreviousDigests $prevDigsMapR -TargetDigests $tgtDigsMapR -RuntimeSpecPath $EffectiveRuntimeSpecPath -MutationStarted $true -Notes "$($_.Exception.Message)")
        Write-Host "[GMS RESUME HALTED] $_ (Maintenance freeze preserved; NO automatic DB restore executed.)" -ForegroundColor Red
        exit $(if ($_.Exception.Message -match 'HARD STOP') { 2 } else { 1 })
    } finally {
        Exit-GmsDeploymentLock -LockHandle $script:SharedDeploymentLock
    }
}
if ($PreflightOnly -or $PlanOnly) {
    $env:RELEASE_TAG = $TargetReleaseTag
    $env:BACKEND_IMAGE = if ($BackendDigest) { "${BackendRepository}@$BackendDigest" } elseif ($TargetReleaseTag) { "${BackendRepository}:$TargetReleaseTag" } else { "" }
    $env:FRONTEND_IMAGE = if ($FrontendDigest) { "${FrontendRepository}@$FrontendDigest" } elseif ($TargetReleaseTag) { "${FrontendRepository}:$TargetReleaseTag" } else { "" }
    $env:MIGRATOR_IMAGE = if ($MigratorDigest) { "${MigratorRepository}@$MigratorDigest" } elseif ($TargetReleaseTag) { "${MigratorRepository}:$TargetReleaseTag" } else { "" }

    $pfCtx = Get-GmsOrchestratorContext -Mode $RuntimeMode -Proj $ProjectName -Comp $ComposeFile
    if ($TargetReleaseTag -and -not $RollbackOnly) {
        $isProdPf = ($IsProductionMode -or $RequireDigest)
        $pfSha = Resolve-ReleaseGitSha -TargetReleaseTag $TargetReleaseTag -RejectShortShaTarget:$isProdPf
        $pfCtx['GitSha'] = $pfSha
        if ($BackendDigest -or $FrontendDigest -or $MigratorDigest -or $ResolvedTargetManifest) {
            [void](Assert-ReleaseProvenance `
                -ExpectedGitSha $pfSha `
                -TargetManifestPath $ResolvedTargetManifest `
                -BackendImageTag "${BackendRepository}:${TargetReleaseTag}" `
                -FrontendImageTag "${FrontendRepository}:${TargetReleaseTag}" `
                -MigratorImageTag "${MigratorRepository}:${TargetReleaseTag}" `
                -ExpectedBackendDigest $BackendDigest `
                -ExpectedFrontendDigest $FrontendDigest `
                -ExpectedMigratorDigest $MigratorDigest `
                -StrictManifestProvenance:$isProdPf `
                -RequireManifest:($isProdPf -and (-not [string]::IsNullOrWhiteSpace($ResolvedTargetManifest))) `
                -RequireImageLabels:$false)
        }
    }
    [void](Invoke-GmsRuntimePreflight -Context $pfCtx -SkipCredentialCheck:$allowUnresolved)
    if ($script:LoadedRuntimeSpec) {
        $planObj = Build-GmsDeploymentPlan -Spec $script:LoadedRuntimeSpec -RuntimeMode $RuntimeMode -TargetReleaseTag $TargetReleaseTag -BackendImage $env:BACKEND_IMAGE -FrontendImage $env:FRONTEND_IMAGE -MigratorImage $env:MIGRATOR_IMAGE -Operation $(if ($RollbackOnly) { 'Rollback' } else { 'Deploy' })
        Write-Host "[GMS PLAN / PREFLIGHT REPORT]" -ForegroundColor Cyan
        Write-Host ($planObj | ConvertTo-Json -Depth 8)
    } else {
        Write-Host "[GMS PREFLIGHT OK] RuntimeMode=$RuntimeMode ProjectName=$ProjectName ComposeFile=$ComposeFile" -ForegroundColor Green
    }
    exit 0
}

if ($RollbackOnly) {
    if ($existingLedger -and ($existingLedger.phase -notin @('COMPLETED', 'ROLLBACK_COMPLETED', ''))) {
        $rbMaintPresent = (Test-Path -LiteralPath (Join-Path $EffectiveStateRoot 'maintenance\active') -PathType Leaf)
        $rbDecision = Resolve-GmsDeploymentRecoveryDecision -WorkspaceRoot $EffectiveStateRoot -Ledger $existingLedger -MaintenanceActivePresent $rbMaintPresent
        if ($rbDecision.ProhibitAutoDbRestore -and $rbDecision.Scenario -eq 'POST_TRAFFIC_FAILURE') {
            throw "[CRITICAL GOVERNANCE BLOCK] $($rbDecision.Reason)"
        }
        $opPrevTagDirect = if ($PSBoundParameters.ContainsKey('PreviousReleaseTag')) { $PreviousReleaseTag } else { '' }
        $boundDirect = Assert-GmsRecoveryLedgerBinding `
            -Ledger $existingLedger `
            -RuntimeSpecPath $EffectiveRuntimeSpecPath `
            -OperatorPreviousReleaseTag $opPrevTagDirect `
            -OperatorPreviousBackendDigest $PreviousBackendDigest `
            -OperatorPreviousFrontendDigest $PreviousFrontendDigest `
            -OperatorPreviousMigratorDigest $PreviousMigratorDigest `
            -OperatorRollbackManifestPath $RollbackManifestPath `
            -OperatorExpectedInstallationUuid $ExpectedInstallationUuid
        $PreviousReleaseTag = $boundDirect.PreviousReleaseSha
        $PreviousBackendDigest = $boundDirect.PreviousBackendDigest
        $PreviousFrontendDigest = $boundDirect.PreviousFrontendDigest
        $PreviousMigratorDigest = $boundDirect.PreviousMigratorDigest
        if ($boundDirect.RollbackManifestPath) { $RollbackManifestPath = $boundDirect.RollbackManifestPath }
        if ($boundDirect.DbInstallationUuid) { $ExpectedInstallationUuid = $boundDirect.DbInstallationUuid }
    }
    if (-not $RollbackManifestPath -and -not $NoSchemaChangeVerified) {
        throw "[GMS GOVERNANCE VIOLATION] -RollbackOnly requires either an explicit -RollbackManifestPath to restore the database to a verified pre-migration state, or -NoSchemaChangeVerified with proven previous migration inventory match."
    }
    if (-not $RollbackManifestPath -and $NoSchemaChangeVerified) {
        Write-Host "[GMS Rollback Guard] -NoSchemaChangeVerified specified for image-only rollback. Verifying exact database schema compatibility against previous release manifest..." -ForegroundColor Cyan
        
        # 1. Resolve previous release manifest to get authoritative migration inventory (Fail-Closed)
        [string]$PrevManifestPath = ""
        if ($PreviousReleaseManifestPath -and (Test-Path $PreviousReleaseManifestPath)) {
            $PrevManifestPath = $PreviousReleaseManifestPath
        } elseif ($TargetManifestPath -and (Test-Path $TargetManifestPath)) {
            try {
                $targetMan = Get-Content $TargetManifestPath -Raw | ConvertFrom-Json
                if ($targetMan.PSObject.Properties['previousReleaseManifest'] -and $targetMan.previousReleaseManifest -and (Test-Path $targetMan.previousReleaseManifest)) {
                    $PrevManifestPath = $targetMan.previousReleaseManifest
                }
            } catch {}
        }
        if (-not $PrevManifestPath) {
            [string]$candidatePrev = Join-Path $WorkspaceRoot "deploy\releases\${PreviousReleaseTag}.json"
            if (Test-Path $candidatePrev) {
                $PrevManifestPath = $candidatePrev
            } else {
                [string]$stableManifest = Join-Path $WorkspaceRoot "deploy\releases\stable.json"
                if (Test-Path $stableManifest) {
                    $PrevManifestPath = $stableManifest
                }
            }
        }

        # FAIL-CLOSED: A valid previous release manifest is MANDATORY
        if (-not $PrevManifestPath -or -not (Test-Path $PrevManifestPath)) {
            throw "[CRITICAL SCHEMA COMPATIBILITY VIOLATION] Image-only rollback REJECTED (Fail-Closed)! Previous release manifest was not found. An authoritative previous release manifest with an explicit migration inventory is MANDATORY when using -NoSchemaChangeVerified. Full database recovery via -RollbackManifestPath is required."
        }

        # 2. Extract expected migrations and checksums from manifest
        Write-Host "  Loading authoritative migration inventory from previous manifest: $PrevManifestPath" -ForegroundColor Cyan
        $prevManObj = Get-Content $PrevManifestPath -Raw | ConvertFrom-Json
        [string[]]$expectedMigrations = @()
        $expectedChecksumMap = @{}

        $invProp = $prevManObj.PSObject.Properties['migrationInventory']
        $migsProp = $prevManObj.PSObject.Properties['migrations']

        if ($invProp -and $invProp.Value) {
            foreach ($item in $invProp.Value) {
                $name = if ($item.PSObject.Properties['migration_name'] -and $item.migration_name) { [string]$item.migration_name } elseif ($item.PSObject.Properties['name'] -and $item.name) { [string]$item.name } else { "" }
                if ($name) {
                    $expectedMigrations += $name
                    $ck = if ($item.PSObject.Properties['checksum'] -and $item.checksum) { [string]$item.checksum } elseif ($item.PSObject.Properties['migration_checksum'] -and $item.migration_checksum) { [string]$item.migration_checksum } else { "" }
                    if ($ck) { $expectedChecksumMap[$name] = $ck.Trim().ToLower() }
                }
            }
        } elseif ($migsProp -and $migsProp.Value) {
            foreach ($item in $migsProp.Value) {
                if ($item -is [string]) {
                    $expectedMigrations += [string]$item
                } elseif ($item.PSObject.Properties['migration_name'] -and $item.migration_name) {
                    $name = [string]$item.migration_name
                    $expectedMigrations += $name
                    if ($item.PSObject.Properties['checksum'] -and $item.checksum) { $expectedChecksumMap[$name] = [string]$item.checksum.ToString().Trim().ToLower() }
                } elseif ($item.PSObject.Properties['name'] -and $item.name) {
                    $name = [string]$item.name
                    $expectedMigrations += $name
                    if ($item.PSObject.Properties['checksum'] -and $item.checksum) { $expectedChecksumMap[$name] = [string]$item.checksum.ToString().Trim().ToLower() }
                }
            }
        }

        if ($expectedMigrations.Count -eq 0) {
            throw "[CRITICAL SCHEMA COMPATIBILITY VIOLATION] Image-only rollback REJECTED (Fail-Closed)! Previous release manifest at '$PrevManifestPath' does not contain an explicit migration inventory list ('migrationInventory' missing or empty). Cannot verify schema compatibility without migration records. Full database recovery via -RollbackManifestPath is MANDATORY."
        }

        # FAIL-CLOSED: Every single migration in manifest MUST have a valid 64-char hex SHA-256 checksum
        foreach ($mName in $expectedMigrations) {
            if (-not $expectedChecksumMap.ContainsKey($mName) -or [string]::IsNullOrWhiteSpace($expectedChecksumMap[$mName])) {
                throw "[CRITICAL SCHEMA COMPATIBILITY VIOLATION] Image-only rollback REJECTED (Fail-Closed)! Migration '$mName' in previous release manifest at '$PrevManifestPath' is missing an explicit checksum. Incomplete checksums are strictly prohibited for image-only rollback. Full database recovery via -RollbackManifestPath is MANDATORY."
            }
            if ($expectedChecksumMap[$mName] -notmatch '^[a-fA-F0-9]{64}$') {
                throw "[CRITICAL SCHEMA COMPATIBILITY VIOLATION] Image-only rollback REJECTED (Fail-Closed)! Migration '$mName' in manifest at '$PrevManifestPath' has invalid checksum format '$($expectedChecksumMap[$mName])' (expected 64-hex SHA-256). Full database recovery via -RollbackManifestPath is MANDATORY."
            }
        }

        # 3. Query live database applied migrations and checksums
        $livePg = (& docker ps -q -f "name=^/${EffectiveDbContainerName}$" 2>$null | Out-String).Trim()
        if (-not $livePg) {
            throw "[CRITICAL SCHEMA CHECK FAILED] Target database container [$EffectiveDbContainerName] is not running. Cannot verify schema compatibility for image-only rollback."
        }

        $migQuerySql = 'SELECT migration_name || ''|'' || COALESCE(checksum, '''') FROM "_prisma_migrations" WHERE finished_at IS NOT NULL ORDER BY started_at ASC;'
        [string]$appliedRaw = ($migQuerySql | & docker exec -i $EffectiveDbContainerName psql -t -A -U postgres -d gms -v ON_ERROR_STOP=1 2>$null | Out-String).Trim()
        if ([string]::IsNullOrWhiteSpace($appliedRaw)) {
            throw "[CRITICAL SCHEMA COMPATIBILITY VIOLATION] Image-only rollback REJECTED (Fail-Closed)! Target live database contains 0 applied migrations or _prisma_migrations is unreadable."
        }

        [string[]]$appliedLines = $appliedRaw -split "`r?`n"
        [string[]]$appliedMigrations = @()
        $appliedChecksumMap = @{}

        foreach ($line in $appliedLines) {
            if ($line.Contains("|")) {
                $parts = $line.Split("|")
                $mName = $parts[0].Trim()
                $mHash = $parts[1].Trim().ToLower()
                $appliedMigrations += $mName
                $appliedChecksumMap[$mName] = $mHash
            } else {
                $mName = $line.Trim()
                if ($mName) {
                    $appliedMigrations += $mName
                    $appliedChecksumMap[$mName] = ""
                }
            }
        }

        # FAIL-CLOSED: Every applied migration in live database MUST have a valid 64-char hex checksum in _prisma_migrations
        foreach ($mName in $appliedMigrations) {
            $actHash = if ($appliedChecksumMap.ContainsKey($mName)) { $appliedChecksumMap[$mName] } else { "" }
            if ([string]::IsNullOrWhiteSpace($actHash) -or $actHash -notmatch '^[a-fA-F0-9]{64}$') {
                throw "[CRITICAL SCHEMA COMPATIBILITY VIOLATION] Image-only rollback REJECTED (Fail-Closed)! Applied migration '$mName' in live database does not have a valid checksum in _prisma_migrations ('$actHash'). Full database recovery via -RollbackManifestPath is MANDATORY."
            }
        }

        # Check for forward migrations applied in live DB that previous release does not know about
        [string[]]$unaccountedMigrations = $appliedMigrations | Where-Object { $expectedMigrations -notcontains $_ }
        if ($unaccountedMigrations.Count -gt 0) {
            throw "[CRITICAL SCHEMA COMPATIBILITY VIOLATION] Image-only rollback REJECTED! Live database contains $($unaccountedMigrations.Count) forward migration(s) not present in previous release manifest [$($unaccountedMigrations -join ', ')]. Old container image is NOT compatible with forward-migrated schema. Full database recovery via -RollbackManifestPath is MANDATORY."
        }

        # Check for missing migrations required by previous release
        [string[]]$missingInLive = $expectedMigrations | Where-Object { $appliedMigrations -notcontains $_ }
        if ($missingInLive.Count -gt 0) {
            throw "[CRITICAL SCHEMA COMPATIBILITY VIOLATION] Image-only rollback REJECTED! Live database is missing $($missingInLive.Count) migration(s) expected by previous release manifest [$($missingInLive -join ', ')]. Full database recovery via -RollbackManifestPath is MANDATORY."
        }

        # Check checksums for all migrations: every expected migration must match live database checksum 100%
        [int]$checksumsVerified = 0
        foreach ($mName in $expectedMigrations) {
            $expectedCk = $expectedChecksumMap[$mName]
            $actualCk = if ($appliedChecksumMap.ContainsKey($mName)) { $appliedChecksumMap[$mName] } else { "" }
            if ($expectedCk -ne $actualCk) {
                throw "[CRITICAL SCHEMA COMPATIBILITY VIOLATION] Image-only rollback REJECTED! Migration checksum mismatch detected for migration '$mName' (Live: $actualCk, Manifest: $expectedCk). Schema drift or altered migration detected. Full database recovery via -RollbackManifestPath is MANDATORY."
            }
            $checksumsVerified++
        }

        if ($checksumsVerified -ne $expectedMigrations.Count -or $expectedMigrations.Count -ne $appliedMigrations.Count) {
            throw "[CRITICAL SCHEMA COMPATIBILITY VIOLATION] Incomplete checksum validation: verified $checksumsVerified of $($expectedMigrations.Count) expected migrations against $($appliedMigrations.Count) applied migrations. Full database recovery via -RollbackManifestPath is MANDATORY."
        }

        Write-Host "  [PASS] Exact migration inventory matches previous release ($($appliedMigrations.Count) migrations verified, $checksumsVerified checksums verified 100% identical)." -ForegroundColor Green
    }
    [bool]$dbRollbackRequired = [bool](-not [string]::IsNullOrWhiteSpace($RollbackManifestPath))
    [string]$durableRecoveryOpId = if ($existingLedger -and $existingLedger.PSObject.Properties['operationId'] -and -not [string]::IsNullOrWhiteSpace([string]$existingLedger.operationId) -and ($existingLedger.phase -notin @('COMPLETED', 'ROLLBACK_COMPLETED', ''))) {
        [string]$existingLedger.operationId
    } else {
        ''
    }
    $script:SharedDeploymentLock = Enter-GmsDeploymentLock -WorkspaceRoot $EffectiveStateRoot -Operation 'Rollback' -TargetReleaseTag $PreviousReleaseTag -RuntimeMode $RuntimeMode -OperationId $durableRecoveryOpId
    $script:CurrentOperationId = [string]$script:SharedDeploymentLock.OperationId
    try {
        Execute-Rollback -PrevTag $PreviousReleaseTag -PrevBackendDig $PreviousBackendDigest -PrevFrontendDig $PreviousFrontendDigest -PrevMigratorDig $PreviousMigratorDigest -CompFile $ComposeFile -ProjName $ProjectName -IsStrictProd $IsProductionMode -RollbackManifestPath $RollbackManifestPath -RequireDbRollback $dbRollbackRequired -EnforceNginx $EffectiveRequireNginx -BackendRepo $BackendRepository -FrontendRepo $FrontendRepository -MigratorRepo $MigratorRepository
        exit 0
    }
    catch {
        Write-Host "[CRITICAL ROLLBACK FAILURE] System failed to recover during rollback to tag [$PreviousReleaseTag]! Immediate manual emergency intervention required: $_" -ForegroundColor Red
        exit 2
    }
    finally {
        Exit-GmsDeploymentLock -LockHandle $script:SharedDeploymentLock
    }
}

# If still missing, inspect local image digest if available
if (-not $BackendDigest) {
    try {
        $beInspRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('inspect', '--format={{index .RepoDigests 0}}', "${BackendRepository}:$TargetReleaseTag") -TimeoutMs 15000
        [string]$inspectBackend = if ($beInspRes.ExitCode -eq 0) { $beInspRes.Stdout.Trim() } else { '' }
        if ($inspectBackend -and $inspectBackend.Contains("@")) {
            $BackendDigest = $inspectBackend.Split("@")[1]
        }
    } catch {}
}
if (-not $FrontendDigest) {
    try {
        $feInspRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('inspect', '--format={{index .RepoDigests 0}}', "${FrontendRepository}:$TargetReleaseTag") -TimeoutMs 15000
        [string]$inspectFrontend = if ($feInspRes.ExitCode -eq 0) { $feInspRes.Stdout.Trim() } else { '' }
        if ($inspectFrontend -and $inspectFrontend.Contains("@")) {
            $FrontendDigest = $inspectFrontend.Split("@")[1]
        }
    } catch {}
}
if (-not $MigratorDigest) {
    try {
        $migInspRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('inspect', '--format={{index .RepoDigests 0}}', "${MigratorRepository}:$TargetReleaseTag") -TimeoutMs 15000
        [string]$inspectMigrator = if ($migInspRes.ExitCode -eq 0) { $migInspRes.Stdout.Trim() } else { '' }
        if ($inspectMigrator -and $inspectMigrator.Contains("@")) {
            $MigratorDigest = $inspectMigrator.Split("@")[1]
        }
    } catch {}
}

# Strict Production Immutability Verification Gate
if ($IsProductionMode) {
    if (-not $BackendDigest -or -not $FrontendDigest -or -not $MigratorDigest) {
        throw "[GMS IMMUTABILITY VIOLATION] Production deployment strictly requires SHA-256 image digests for BackendDigest, FrontendDigest, and MigratorDigest. Tag fallbacks are strictly prohibited for Level 9 production readiness."
    }
}

# Export compose environment variables with fallback tag or digest
$env:RELEASE_TAG = $TargetReleaseTag
$env:BACKEND_IMAGE = if ($BackendDigest) { "${BackendRepository}@$BackendDigest" } else { "${BackendRepository}:$TargetReleaseTag" }
$env:FRONTEND_IMAGE = if ($FrontendDigest) { "${FrontendRepository}@$FrontendDigest" } else { "${FrontendRepository}:$TargetReleaseTag" }
$env:MIGRATOR_IMAGE = if ($MigratorDigest) { "${MigratorRepository}@$MigratorDigest" } else { "${MigratorRepository}:$TargetReleaseTag" }

Write-Host "==============================================================================" -ForegroundColor Cyan
Write-Host "Starting GMS Immutable Deployment Process: Target Release [$TargetReleaseTag]" -ForegroundColor Cyan
Write-Host "Project Name:   $ProjectName" -ForegroundColor Gray
Write-Host "Backend Image:  $env:BACKEND_IMAGE" -ForegroundColor Gray
Write-Host "Frontend Image: $env:FRONTEND_IMAGE" -ForegroundColor Gray
Write-Host "Migrator Image: $env:MIGRATOR_IMAGE" -ForegroundColor Gray
Write-Host "==============================================================================" -ForegroundColor Cyan

[string]$OperationLabel = if ($CommitPrepared) { 'Commit' } else { 'Deploy' }
[string]$CapturedManifestPath = ""
[string]$CapturedPreDeployBackupId = "NONE"
[string]$ExactSourceGitSha = ""
[string]$CapturedSnapshotPath = ""
[string]$script:CapturedDbInstallUuid = ""
[bool]$script:MutationStarted = $false
[bool]$MigrationStarted = $false
[bool]$MigrationCompleted = $false
[bool]$MigrationVerified = $false
[bool]$MigrationMonitorTimedOut = $false
$timings = [ordered]@{}
$swMaintWindow = $null
$preparedObj = $null
[string]$lockOpIdInput = ''

if ($CommitPrepared) {
    $preparedObj = Get-GmsPreparedReleaseArtifact -WorkspaceRoot $EffectiveStateRoot
    if (-not $preparedObj -or [string]$preparedObj.status -ne 'PREPARATION_COMPLETED') {
        throw "CRITICAL COMMIT PRECONDITION FAILURE: No valid PREPARATION_COMPLETED artifact found in '$EffectiveStateRoot\maintenance\deploy-prepared.json'. Execute -Action Prepare before -Action Commit."
    }
    if ([string]$preparedObj.targetReleaseTag -ne $TargetReleaseTag) {
        throw "CRITICAL COMMIT PRECONDITION FAILURE: Prepared target '$($preparedObj.targetReleaseTag)' mismatches requested -TargetReleaseTag '$TargetReleaseTag'."
    }
    $prepSpecSha = Get-GmsFileSha256Safe -FilePath $EffectiveRuntimeSpecPath
    if ($preparedObj.PSObject.Properties['runtimeSpecSha256'] -and [string]$preparedObj.runtimeSpecSha256 -ne $prepSpecSha) {
        throw "CRITICAL COMMIT PRECONDITION FAILURE: Runtime spec SHA-256 changed since Prepare ($prepSpecSha != $($preparedObj.runtimeSpecSha256)). Re-run -Action Prepare."
    }
    foreach ($svcName in @('backend', 'frontend', 'migrator')) {
        $reqDig = switch ($svcName) { 'backend' { $BackendDigest } 'frontend' { $FrontendDigest } 'migrator' { $MigratorDigest } }
        $pDig = if ($preparedObj.PSObject.Properties['targetDigests'] -and $preparedObj.targetDigests.PSObject.Properties[$svcName]) { [string]$preparedObj.targetDigests.$svcName } else { '' }
        if ($pDig -ne $reqDig) {
            throw "CRITICAL COMMIT PRECONDITION FAILURE: Prepared $svcName digest '$pDig' mismatches requested '$reqDig'."
        }
    }
    if ($preparedObj.PSObject.Properties['timingsMs'] -and $preparedObj.timingsMs -and $preparedObj.timingsMs.PSObject.Properties['preStaging']) {
        $timings['preStaging'] = [int]$preparedObj.timingsMs.preStaging
    }
    if ($preparedObj.PSObject.Properties['operationId'] -and -not [string]::IsNullOrWhiteSpace([string]$preparedObj.operationId)) {
        $lockOpIdInput = [string]$preparedObj.operationId
    }
    if ($IsProductionMode -and $env:GMS_ISOLATED_DRILL_ENVIRONMENT -ne 'TRUE') {
        $prepRehObj = if ($preparedObj.PSObject.Properties['rehearsal']) { $preparedObj.rehearsal } else { $null }
        if (-not $prepRehObj -or -not ($prepRehObj.PSObject.Properties['executed'] -and [bool]$prepRehObj.executed) -or -not ($prepRehObj.PSObject.Properties['passed'] -and [bool]$prepRehObj.passed)) {
            throw "CRITICAL COMMIT PRECONDITION FAILURE: Prepared artifact lacks passed isolated rehearsal (rehearsal.executed=$($prepRehObj.executed), rehearsal.passed=$($prepRehObj.passed))."
        }
    }
}

$script:SharedDeploymentLock = Enter-GmsDeploymentLock -WorkspaceRoot $EffectiveStateRoot -Operation $OperationLabel -TargetReleaseTag $TargetReleaseTag -RuntimeMode $RuntimeMode -OperationId $lockOpIdInput
$script:CurrentOperationId = [string]$script:SharedDeploymentLock.OperationId
$prevDigsMap = @{ backend = $PreviousBackendDigest; frontend = $PreviousFrontendDigest; migrator = $PreviousMigratorDigest }
$tgtDigsMap  = @{ backend = $BackendDigest; frontend = $FrontendDigest; migrator = $MigratorDigest }

try {
    # Step 1.0: Resolve exact source Git SHA during preflight (P1-05 Provenance Hardening)
    Write-Host "[GMS Preflight] Resolving and verifying release source Git SHA provenance (Runtime: $RuntimeMode, Action: $OperationLabel)..." -ForegroundColor Cyan
    $isProdDeployment = ($ComposeFile -like "*prod*" -or $RequireDigest -or $RuntimeMode -eq "DockerCli")
    $ExactSourceGitSha = Resolve-ReleaseGitSha -TargetReleaseTag $TargetReleaseTag -RejectShortShaTarget:$isProdDeployment
    Write-Host "  Source Git SHA verified: $ExactSourceGitSha [PASS]" -ForegroundColor Green

    $deployCtx = Get-GmsOrchestratorContext -Mode $RuntimeMode -Proj $ProjectName -Comp $ComposeFile -GitSha $ExactSourceGitSha

    # Step 1.0b: Assert release provenance binding between preflight Git SHA and target manifest/images
    Write-Host "[GMS Preflight] Asserting release provenance binding (Git SHA -> Manifest/Images)..." -ForegroundColor Cyan
    $requireMan = if ($isProdDeployment -or $RequireDigest) { $true } else { $false }
    $requireLabels = if ($isProdDeployment -or $RequireDigest) { $true } else { $false }
    [void](Assert-ReleaseProvenance `
        -ExpectedGitSha $ExactSourceGitSha `
        -TargetManifestPath $ResolvedTargetManifest `
        -BackendImageTag "${BackendRepository}:${TargetReleaseTag}" `
        -FrontendImageTag "${FrontendRepository}:${TargetReleaseTag}" `
        -MigratorImageTag "${MigratorRepository}:${TargetReleaseTag}" `
        -ExpectedBackendDigest $BackendDigest `
        -ExpectedFrontendDigest $FrontendDigest `
        -ExpectedMigratorDigest $MigratorDigest `
        -StrictManifestProvenance:$isProdDeployment `
        -RequireManifest:$requireMan `
        -RequireImageLabels:$requireLabels)
    Write-Host "  Release provenance binding strictly confirmed [PASS]" -ForegroundColor Green

    # Step 1.1: Verify target image availability and immutability + runtime adapter preflight before altering any services
    Write-Host "[GMS Preflight] Validating image presence, digest immutability, volumes, and runtime specification..." -ForegroundColor Cyan
    if (-not (Verify-Image-Exists -Tag $TargetReleaseTag -BackendDig $BackendDigest -FrontendDig $FrontendDigest -MigratorDig $MigratorDigest)) {
        throw "Target release image set [gms-backend:$TargetReleaseTag, gms-frontend:$TargetReleaseTag] is not present or digest mismatched. Aborting deploy."
    }
    [void](Invoke-GmsRuntimePreflight -Context $deployCtx)
    $deploySmokeScript = Join-Path $PSScriptRoot "prod-smoke-readonly.js"
    $deployToolchain = Assert-GmsSmokeToolchainReady -SmokeScriptPath $deploySmokeScript
    $script:VerifiedNodeBinary = $deployToolchain.NodeBinary
    if (-not [string]::IsNullOrWhiteSpace($SmokeAccessToken)) {
        $env:SMOKE_ACCESS_TOKEN = $SmokeAccessToken
    }
    if (-not [string]::IsNullOrWhiteSpace($env:SMOKE_ACCESS_TOKEN)) {
        $tokCheckDeploy = Test-GmsJwtTokenStructure -Token $env:SMOKE_ACCESS_TOKEN -MinRemainingSeconds 60
        if (-not $tokCheckDeploy.Valid) {
            throw "[GMS PREFLIGHT VIOLATION] Configured SMOKE_ACCESS_TOKEN failed pre-mutation validation: $($tokCheckDeploy.Reason)"
        }
    }
    if ($script:LoadedRuntimeSpec) {
        $CapturedSnapshotPath = New-GmsRollbackSnapshot -Spec $script:LoadedRuntimeSpec -WorkspaceRoot $EffectiveStateRoot
        Write-Host "[GMS Preflight] Secret-sanitized ACL-restricted pre-deploy snapshot saved: $CapturedSnapshotPath" -ForegroundColor Green
    }
    $script:CapturedDbInstallUuid = Get-GmsDbInstallationUuid -DbContainer $EffectiveDbContainerName -EnvPath $EffectiveEnvFilePath
    if (-not [string]::IsNullOrWhiteSpace($ExpectedInstallationUuid) -and -not [string]::IsNullOrWhiteSpace($script:CapturedDbInstallUuid) -and ($script:CapturedDbInstallUuid -ne $ExpectedInstallationUuid)) {
        throw "[GMS PREFLIGHT VIOLATION] Target DB GMS_INSTALLATION_UUID '$($script:CapturedDbInstallUuid)' does not match ExpectedInstallationUuid '$ExpectedInstallationUuid'."
    }
    if ($preparedObj -and $preparedObj.PSObject.Properties['dbInstallationUuid'] -and -not [string]::IsNullOrWhiteSpace([string]$preparedObj.dbInstallationUuid) -and -not [string]::IsNullOrWhiteSpace($script:CapturedDbInstallUuid) -and ([string]$preparedObj.dbInstallationUuid -ne $script:CapturedDbInstallUuid)) {
        throw "[GMS PREFLIGHT VIOLATION] Target DB UUID '$($script:CapturedDbInstallUuid)' changed since Prepare ('$($preparedObj.dbInstallationUuid)')."
    }
    if (-not [string]::IsNullOrWhiteSpace($script:CapturedDbInstallUuid)) {
        Write-Host "[GMS Preflight] Bound target DB Installation UUID: $($script:CapturedDbInstallUuid)" -ForegroundColor Green
    }

    $expectedMigChecksumMap = if ($preparedObj -and $preparedObj.PSObject.Properties['expectedChecksums']) {
        ConvertFrom-GmsHashtable -InputObject $preparedObj.expectedChecksums
    } else {
        Resolve-ExpectedMigrationChecksumMap -ManifestPath $ResolvedTargetManifest -Context $deployCtx
    }

    # Step 1.2: Activate strict write-freeze maintenance gate before pre-deploy backup & migration
    Write-Host "[GMS $OperationLabel - PHASE: MAINTENANCE_ACTIVE] Activating maintenance gate and closing ingress write traffic..." -ForegroundColor Magenta
    $swMaintWindow = [System.Diagnostics.Stopwatch]::StartNew()
    $script:MutationStarted = $true
    if (-not (Test-Path -Path $MaintDir -PathType Container)) {
        New-Item -Path $MaintDir -ItemType Directory -Force | Out-Null
    }
    Set-Content -Path $MaintActive -Value "MAINTENANCE_ACTIVE_DEPLOY" -Encoding utf8
    Set-Content -Path (Join-Path $EffectiveStateRoot "maintenance.flag") -Value "MAINTENANCE_ACTIVE_DEPLOY" -Encoding utf8
    $initDcps = @{ MAINTENANCE_ACTIVE = $true }
    if ($CommitPrepared) { $initDcps['PREPARATION_COMPLETED'] = $true }
    [void](Write-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot -Operation $OperationLabel -Phase 'FREEZE_WRITERS' -OperationId $script:CurrentOperationId -PreviousReleaseSha $PreviousReleaseTag -TargetReleaseTag $TargetReleaseTag -RuntimeMode $RuntimeMode -PreviousDigests $prevDigsMap -TargetDigests $tgtDigsMap -RuntimeSpecPath $EffectiveRuntimeSpecPath -SnapshotPath $CapturedSnapshotPath -MutationStarted $true -MigrationStarted $false -DbInstallationUuid $script:CapturedDbInstallUuid -DeploymentCheckpoints $initDcps -TimingsMs $timings)

    # Drain and stop backend writers to ensure zero active in-flight database mutations during backup & migration
    $swDrain = [System.Diagnostics.Stopwatch]::StartNew()
    Write-Host "[GMS $OperationLabel] Stopping active backend writer services and draining transactions ($RuntimeMode)..." -ForegroundColor Cyan
    [void](Invoke-GmsRuntimeStopWriters -Context $deployCtx)
    [string]$dbContainer = $EffectiveDbContainerName
    [string[]]$pgIds = @(if ($RuntimeMode -eq 'DockerCli') { Get-GmsDockerCliServiceContainerIds -Context $deployCtx -ServiceName 'postgres' } else { Get-GmsComposeServiceContainerIds -Context $deployCtx -ServiceName 'postgres' })
    if (@($pgIds).Count -gt 0 -and -not [string]::IsNullOrWhiteSpace([string]$pgIds[0])) {
        $dbContainer = [string]$pgIds[0]
    }
    $pgConnDrain = Get-GmsPostgresConnectionArgs -Context $deployCtx
    [void](Assert-TransactionDrain -DbContainer $dbContainer -TimeoutSeconds 20 -DatabaseName $pgConnDrain.Db -PostgresUser $pgConnDrain.User -PostgresPassword $pgConnDrain.Password)
    $swDrain.Stop()
    $timings['writerDrain'] = [int]$swDrain.ElapsedMilliseconds
    [void](Write-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot -Operation $OperationLabel -Phase 'WRITERS_DRAINED' -OperationId $script:CurrentOperationId -PreviousReleaseSha $PreviousReleaseTag -TargetReleaseTag $TargetReleaseTag -RuntimeMode $RuntimeMode -PreviousDigests $prevDigsMap -TargetDigests $tgtDigsMap -RuntimeSpecPath $EffectiveRuntimeSpecPath -SnapshotPath $CapturedSnapshotPath -MutationStarted $true -MigrationStarted $false -DbInstallationUuid $script:CapturedDbInstallUuid -DeploymentCheckpoints @{ WRITERS_DRAINED = $true } -TimingsMs $timings)
    Write-Host "  PostgreSQL client transactions drained in $($timings['writerDrain'])ms [PASS]" -ForegroundColor Green

    # Step 1.3-1.4: In monolithic Deploy (without Prepare) validate drift before backup; in Commit, backup immediately
    $swBackup = [System.Diagnostics.Stopwatch]::StartNew()
    if (-not $CommitPrepared) {
        Write-Host "[GMS Preflight] Validating migration history checksums and detecting schema drift..." -ForegroundColor Cyan
        $driftOut = Invoke-GmsRuntimeMigrator -Context $deployCtx -CommandArgs ('node scripts/check-migration-drift.js' -split ' ')
        if ($LASTEXITCODE -ne 0) { throw "Schema migration checksum verification failed with exit code $LASTEXITCODE. Target migrations have drift! Output: $($driftOut | Out-String)" }
    }

    if ($FaultInjectionPhase -eq 'DURING_FINAL_BACKUP' -or $env:GMS_FAULT_INJECTION_PHASE -eq 'DURING_FINAL_BACKUP') {
        throw "INJECTED_FAULT_DURING_FINAL_BACKUP: Simulated failure during final consistent production backup."
    }
    Write-Host "[GMS $OperationLabel] Creating final consistent pre-deployment backup..." -ForegroundColor Cyan
    $PredeployBackupLog = Invoke-GmsRuntimeMigrator -Context $deployCtx -CommandArgs ('node scripts/run-predeploy-backup.js' -split ' ')
    if ($LASTEXITCODE -ne 0) {
        throw "Pre-deployment backup script terminated with error code ${LASTEXITCODE}: $($PredeployBackupLog | Out-String)"
    }

    # Step 1.5: Strict Extraction of Captured Backup ID
    [string]$backupLogCombined = ($PredeployBackupLog | Out-String)
    [string]$freshBackupId = ""
    if ($backupLogCombined -match "BACKUP_CREATED_ID:\s*(BKP-[^\s\r\n]+)") {
        $freshBackupId = $Matches[1].Trim()
    } elseif ($backupLogCombined -match "Backup Created:\s*(BKP-[^\s\r\n]+)") {
        $freshBackupId = $Matches[1].Trim()
    } else {
        throw "CRITICAL SECURITY FAILURE: Pre-deployment backup ran but could not capture BACKUP_CREATED_ID from stdout output. Output: $backupLogCombined"
    }

    $CapturedPreDeployBackupId = $freshBackupId
    [string]$HostLocalBackupDir = if ($script:LoadedRuntimeSpec -and $script:LoadedRuntimeSpec['resolvedVolumes'].Contains('backups_local_migrator')) {
        [string]$script:LoadedRuntimeSpec['resolvedVolumes']['backups_local_migrator']['source']
    } else {
        Join-Path $EffectiveStateRoot "backups\local"
    }
    if (-not (Test-Path -LiteralPath $HostLocalBackupDir -PathType Container)) {
        $HostLocalBackupDir = Join-Path $WorkspaceRoot "backups\local"
    }
    $CapturedManifestPath = Resolve-PredeployBackupManifest -FreshBackupId $freshBackupId -BackupDir $HostLocalBackupDir
    $swBackup.Stop()
    $timings['finalBackup'] = [int]$swBackup.ElapsedMilliseconds
    [void](Write-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot -Operation $OperationLabel -Phase 'PREDEPLOY_BACKUP' -OperationId $script:CurrentOperationId -PreviousReleaseSha $PreviousReleaseTag -TargetReleaseTag $TargetReleaseTag -RuntimeMode $RuntimeMode -PreviousDigests $prevDigsMap -TargetDigests $tgtDigsMap -RuntimeSpecPath $EffectiveRuntimeSpecPath -RollbackManifestPath $CapturedManifestPath -SnapshotPath $CapturedSnapshotPath -MutationStarted $true -MigrationStarted $false -DbInstallationUuid $script:CapturedDbInstallUuid -DeploymentCheckpoints @{ BACKUP_VERIFIED = $true } -TimingsMs $timings)
    Write-Host "  Final backup [$CapturedPreDeployBackupId] verified in $($timings['finalBackup'])ms [PASS]" -ForegroundColor Green

    if ($FaultInjectionPhase -eq "AFTER_BACKUP" -or $env:GMS_FAULT_INJECTION_PHASE -eq "AFTER_BACKUP") {
        throw "INJECTED_FAULT_AFTER_BACKUP: Simulated failure immediately after backup creation."
    }

    # Step 1.7: Database preflight duplicate audit
    Write-Host "[GMS $OperationLabel] Running database preflight duplicate audit..." -ForegroundColor Cyan
    $preflightMigOut = Invoke-GmsRuntimeMigrator -Context $deployCtx -CommandArgs ('node /app/node_modules/ts-node/dist/bin.js prisma/production-migration-preflight.ts --report-only --fail-on-duplicates' -split ' ')
    if ($LASTEXITCODE -ne 0) { throw "Database preflight duplicate audit failed with exit code ${LASTEXITCODE}: $($preflightMigOut | Out-String)" }

    if ($FaultInjectionPhase -eq 'BEFORE_MIGRATION' -or $env:GMS_FAULT_INJECTION_PHASE -eq 'BEFORE_MIGRATION') {
        throw "INJECTED_FAULT_BEFORE_MIGRATION: Simulated failure immediately before migration starts."
    }

    # Step 1.8: Execute forward database migration with resilient lifecycle protection
    $swMig = [System.Diagnostics.Stopwatch]::StartNew()
    Write-Host "[GMS Migration] Recording MIGRATION_STARTED and executing resilient migrator (Target: $TargetReleaseTag)..." -ForegroundColor Cyan
    $MigrationStarted = $true
    [void](Write-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot -Operation $OperationLabel -Phase 'MIGRATION_STARTED' -OperationId $script:CurrentOperationId -PreviousReleaseSha $PreviousReleaseTag -TargetReleaseTag $TargetReleaseTag -RuntimeMode $RuntimeMode -PreviousDigests $prevDigsMap -TargetDigests $tgtDigsMap -RuntimeSpecPath $EffectiveRuntimeSpecPath -RollbackManifestPath $CapturedManifestPath -SnapshotPath $CapturedSnapshotPath -MutationStarted $true -MigrationStarted $true -DbInstallationUuid $script:CapturedDbInstallUuid -DeploymentCheckpoints @{ MIGRATION_STARTED = $true } -TimingsMs $timings)

    if ($RuntimeMode -eq 'DockerCli' -or $null -ne $deployCtx['Spec']) {
        $migCmd = if ($FaultInjectionPhase -eq 'MIGRATION_MONITOR_TIMEOUT' -or $env:GMS_FAULT_INJECTION_PHASE -eq 'MIGRATION_MONITOR_TIMEOUT') {
            @('sh', '-c', 'sleep 22 && node /app/node_modules/prisma/build/index.js migrate deploy')
        } else {
            @('node', '/app/node_modules/prisma/build/index.js', 'migrate', 'deploy')
        }
        $effMonTimeout = if ($FaultInjectionPhase -eq 'MIGRATION_MONITOR_TIMEOUT' -or $env:GMS_FAULT_INJECTION_PHASE -eq 'MIGRATION_MONITOR_TIMEOUT') { 2 } else { $MigrationTimeoutSeconds }
        $migRes = Invoke-GmsRuntimeResilientMigrator -Context $deployCtx -CommandArgs $migCmd -OperationId $script:CurrentOperationId -TargetReleaseTag $TargetReleaseTag -MonitorTimeoutSeconds $effMonTimeout
        if ($migRes.Status -eq 'RUNNING_TIMEOUT') {
            $MigrationMonitorTimedOut = $true
            $swMig.Stop()
            [void](Write-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot -Operation $OperationLabel -Phase 'MIGRATION_RUNNING' -OperationId $script:CurrentOperationId -PreviousReleaseSha $PreviousReleaseTag -TargetReleaseTag $TargetReleaseTag -RuntimeMode $RuntimeMode -PreviousDigests $prevDigsMap -TargetDigests $tgtDigsMap -RuntimeSpecPath $EffectiveRuntimeSpecPath -RollbackManifestPath $CapturedManifestPath -SnapshotPath $CapturedSnapshotPath -MutationStarted $true -MigrationStarted $true -DbInstallationUuid $script:CapturedDbInstallUuid -TimingsMs $timings -Notes "Resilient migrator monitor timeout after ${effMonTimeout}s; container '$($migRes.ContainerName)' remains running safely.")
            Write-Host "[GMS Migration] Monitor timeout reached; migrator '$($migRes.ContainerName)' is still running and was NOT killed. Use -Action Status or -Action Resume." -ForegroundColor Yellow
            exit 125
        }
        if ($migRes.ExitCode -ne 0 -or $migRes.OOMKilled) {
            throw "Prisma database migration deployment failed with exit code $($migRes.ExitCode) (OOM=$($migRes.OOMKilled)): $($migRes.Logs)"
        }
    } else {
        $migDeployOut = Invoke-GmsRuntimeMigrator -Context $deployCtx -CommandArgs ('node /app/node_modules/prisma/build/index.js migrate deploy' -split ' ')
        if ($LASTEXITCODE -ne 0) {
            throw "Prisma database migration deployment failed with exit code ${LASTEXITCODE}: $($migDeployOut | Out-String)"
        }
    }
    $swMig.Stop()
    $timings['migration'] = [int]$swMig.ElapsedMilliseconds
    $MigrationCompleted = $true
    [void](Write-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot -Operation $OperationLabel -Phase 'MIGRATION_DONE' -OperationId $script:CurrentOperationId -PreviousReleaseSha $PreviousReleaseTag -TargetReleaseTag $TargetReleaseTag -RuntimeMode $RuntimeMode -PreviousDigests $prevDigsMap -TargetDigests $tgtDigsMap -RuntimeSpecPath $EffectiveRuntimeSpecPath -RollbackManifestPath $CapturedManifestPath -SnapshotPath $CapturedSnapshotPath -MutationStarted $true -MigrationStarted $true -DbInstallationUuid $script:CapturedDbInstallUuid -DeploymentCheckpoints @{ MIGRATION_COMPLETED = $true } -TimingsMs $timings)
    Write-Host "  Database migration exited 0 in $($timings['migration'])ms (MIGRATION_COMPLETED)." -ForegroundColor Green

    if ($FaultInjectionPhase -eq 'AFTER_MIGRATION_EXIT' -or $env:GMS_FAULT_INJECTION_PHASE -eq 'AFTER_MIGRATION_EXIT') {
        throw "INJECTED_FAULT_AFTER_MIGRATION_EXIT: Simulated interruption immediately after migrator exited 0 (before Migration Completion Gate)."
    }

    # Step 1.9: MANDATORY Migration Completion Gate BEFORE starting any target backend writer
    $swMigVer = [System.Diagnostics.Stopwatch]::StartNew()
    Write-Host "[GMS Migration Gate] Verifying inventory, checksums, schema objects, invariants, and FK integrity..." -ForegroundColor Cyan
    [int]$actualMigGateExit = if ($RuntimeMode -eq 'DockerCli' -or $null -ne $deployCtx['Spec']) { [int]$migRes.ExitCode } else { 0 }
    [bool]$actualMigGateOom = if ($RuntimeMode -eq 'DockerCli' -or $null -ne $deployCtx['Spec']) { [bool]$migRes.OOMKilled } else { $false }
    [bool]$reqRoleGrants = (Test-GmsHasDbRoleGrantVars -Context $deployCtx)
    [void](Assert-GmsMigrationCompletionGate -Context $deployCtx -ExpectedMigrationChecksums $expectedMigChecksumMap -MigratorExitCode $actualMigGateExit -MigratorOomKilled $actualMigGateOom -RunMigratorInvariantScripts:(($null -ne $deployCtx['Spec']) -and -not $SkipIsolatedRehearsal) -VerifyCoreTablesAndConstraints -RequireDatabaseRoleGrants:$reqRoleGrants)
    $swMigVer.Stop()
    $timings['migrationVerification'] = [int]$swMigVer.ElapsedMilliseconds
    $MigrationVerified = $true
    [void](Write-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot -Operation $OperationLabel -Phase 'MIGRATION_VERIFIED' -OperationId $script:CurrentOperationId -PreviousReleaseSha $PreviousReleaseTag -TargetReleaseTag $TargetReleaseTag -RuntimeMode $RuntimeMode -PreviousDigests $prevDigsMap -TargetDigests $tgtDigsMap -RuntimeSpecPath $EffectiveRuntimeSpecPath -RollbackManifestPath $CapturedManifestPath -SnapshotPath $CapturedSnapshotPath -MutationStarted $true -MigrationStarted $true -DbInstallationUuid $script:CapturedDbInstallUuid -MigrationVerificationMode 'MigratorExitCodeVerified' -DeploymentCheckpoints @{ MIGRATION_VERIFIED = $true } -TimingsMs $timings)
    Write-Host "  [PASS] MIGRATION_VERIFIED recorded in $($timings['migrationVerification'])ms; unlocking application cutover." -ForegroundColor Green

    if ($FaultInjectionPhase -eq "AFTER_MIGRATION" -or $FaultInjectionPhase -eq "AFTER_MIGRATION_VERIFIED" -or $env:GMS_FAULT_INJECTION_PHASE -in @("AFTER_MIGRATION", "AFTER_MIGRATION_VERIFIED")) {
        throw "INJECTED_FAULT_AFTER_MIGRATION_VERIFIED: Simulated interruption after verified migration completion."
    }

    [void](Invoke-GmsPostMigrationVerifyAndFinalize `
        -Context $deployCtx -Operation $OperationLabel -OperationId $script:CurrentOperationId `
        -TargetReleaseTag $TargetReleaseTag -ExactSourceGitSha $ExactSourceGitSha -PreviousReleaseTag $PreviousReleaseTag `
        -PreviousDigests $prevDigsMap -TargetDigests $tgtDigsMap `
        -CapturedManifestPath $CapturedManifestPath -CapturedPreDeployBackupId $CapturedPreDeployBackupId -CapturedSnapshotPath $CapturedSnapshotPath `
        -DbInstallUuid $script:CapturedDbInstallUuid -TimingsMs $timings)

    if ($swMaintWindow) {
        $swMaintWindow.Stop()
        $timings['totalMaintenanceMs'] = [int]$swMaintWindow.ElapsedMilliseconds
        [void](Write-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot -Operation $OperationLabel -Phase 'COMPLETED' -OperationId $script:CurrentOperationId -PreviousReleaseSha $PreviousReleaseTag -TargetReleaseTag $TargetReleaseTag -RuntimeMode $RuntimeMode -PreviousDigests $prevDigsMap -TargetDigests $tgtDigsMap -RuntimeSpecPath $EffectiveRuntimeSpecPath -RollbackManifestPath $CapturedManifestPath -SnapshotPath $CapturedSnapshotPath -MutationStarted $true -MigrationStarted $true -DbInstallationUuid $script:CapturedDbInstallUuid -TimingsMs $timings)
    }

    Write-Host "[GMS $OperationLabel] SUCCESS! Release [$TargetReleaseTag] (SHA: $ExactSourceGitSha, TotalMaintenance=$($timings['totalMaintenanceMs'])ms) deployed and traffic opened." -ForegroundColor Green
    exit 0
}
catch {
    if ($MigrationMonitorTimedOut) { exit 125 }
    if (-not $script:MutationStarted) {
        Write-Host "[GMS PRE-MUTATION PREFLIGHT FAILED (P0-09)] Deployment aborted before touching containers or DB: $_" -ForegroundColor Red
        Write-Host "[GMS SAFE ABORT] Existing production containers, volumes, and data remain untouched; skipping destructive rollback." -ForegroundColor Yellow
        exit 1
    }

    $curLedgerErr = Get-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot
    $curWmErr = $null; try { if ($deployCtx) { $curWmErr = Get-GmsLiveDbActivityWatermark -Context $deployCtx } } catch {}
    $curMaintErr = (Test-Path -LiteralPath (Join-Path $EffectiveStateRoot 'maintenance\active') -PathType Leaf)
    $errDec = if ($curLedgerErr) { Resolve-GmsDeploymentRecoveryDecision -WorkspaceRoot $EffectiveStateRoot -Ledger $curLedgerErr -CurrentLiveDbWatermark $curWmErr -MaintenanceActivePresent $curMaintErr } else { $null }
    $postTrafficLock = ($null -ne $errDec -and $errDec.Scenario -eq 'POST_TRAFFIC_FAILURE') -or ($null -ne $curLedgerErr -and (($curLedgerErr.PSObject.Properties['trafficOpened'] -and [bool]$curLedgerErr.trafficOpened) -or ($curLedgerErr.PSObject.Properties['deploymentCheckpoints'] -and $curLedgerErr.deploymentCheckpoints -and $curLedgerErr.deploymentCheckpoints.PSObject.Properties['TRAFFIC_OPENED'] -and [bool]$curLedgerErr.deploymentCheckpoints.TRAFFIC_OPENED)))

    if ($postTrafficLock) {
        [void](Write-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot -Operation $OperationLabel -Phase 'POST_TRAFFIC_INCIDENT' -OperationId $script:CurrentOperationId -PreviousReleaseSha $PreviousReleaseTag -TargetReleaseTag $TargetReleaseTag -RuntimeMode $RuntimeMode -PreviousDigests $prevDigsMap -TargetDigests $tgtDigsMap -RuntimeSpecPath $EffectiveRuntimeSpecPath -RollbackManifestPath $CapturedManifestPath -SnapshotPath $CapturedSnapshotPath -MutationStarted $true -MigrationStarted $MigrationStarted -Notes "$($_.Exception.Message)")
        Write-Host "[CRITICAL GOVERNANCE BLOCK] Failure occurred AFTER production traffic opened ($($_.Exception.Message)). Automatic DB rollback is UNCONDITIONALLY PROHIBITED to preserve new transactions." -ForegroundColor Red
        exit 2
    }

    if ($CommitPrepared -or $MigrationCompleted -or $MigrationVerified) {
        # Controlled In-Place Cutover & Post-Migration Safe Forward Recovery: keep maintenance active, NEVER unnecessary DB restore!
        [void](Write-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot -Operation $OperationLabel -Phase 'FAILED' -OperationId $script:CurrentOperationId -PreviousReleaseSha $PreviousReleaseTag -TargetReleaseTag $TargetReleaseTag -RuntimeMode $RuntimeMode -PreviousDigests $prevDigsMap -TargetDigests $tgtDigsMap -RuntimeSpecPath $EffectiveRuntimeSpecPath -RollbackManifestPath $CapturedManifestPath -SnapshotPath $CapturedSnapshotPath -MutationStarted $true -MigrationStarted $MigrationStarted -Notes "$($_.Exception.Message)")
        if ($MigrationCompleted -or $MigrationVerified) {
            Write-Host "[GMS $OperationLabel HALTED POST-MIGRATION] Error: $_" -ForegroundColor Red
            Write-Host "[GMS FORWARD RECOVERY] Migration already completed safely; maintenance remains active and DB was NOT rolled back. Run -Action Status or -Action Resume." -ForegroundColor Yellow
        } elseif (-not $MigrationStarted) {
            Write-Host "[GMS $OperationLabel HALTED PRE-MIGRATION] Error: $_. Writers remain frozen before migration started; NO DB restore needed. Run -Action Resume or -Action Recover." -ForegroundColor Yellow
        } else {
            Write-Host "[GMS $OperationLabel HALTED DURING MIGRATION] Error: $_. Maintenance remains active; inspect DB state via -Action Status before forward completion or -Action Recover." -ForegroundColor Red
        }
        exit 1
    }

    Write-Host "[GMS DEPLOYMENT FAILED] Error detected: $_" -ForegroundColor Red
    Write-Host "[GMS ALERT] Traffic remains frozen in maintenance mode ($MaintActive). Triggering coordinated rollback..." -ForegroundColor Red
    [void](Write-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot -Operation $OperationLabel -Phase 'ROLLBACK_STARTED' -OperationId $script:CurrentOperationId -PreviousReleaseSha $PreviousReleaseTag -TargetReleaseTag $TargetReleaseTag -RuntimeMode $RuntimeMode -PreviousDigests $prevDigsMap -TargetDigests $tgtDigsMap -RuntimeSpecPath $EffectiveRuntimeSpecPath -RollbackManifestPath $CapturedManifestPath -SnapshotPath $CapturedSnapshotPath -MutationStarted $true -MigrationStarted $MigrationStarted -Notes "$($_.Exception.Message)")
    try {
        Execute-Rollback -PrevTag $PreviousReleaseTag -PrevBackendDig $PreviousBackendDigest -PrevFrontendDig $PreviousFrontendDigest -PrevMigratorDig $PreviousMigratorDigest -CompFile $ComposeFile -ProjName $ProjectName -IsStrictProd $IsProductionMode -RollbackManifestPath $CapturedManifestPath -RequireDbRollback $MigrationStarted -EnforceNginx $EffectiveRequireNginx -BackendRepo $BackendRepository -FrontendRepo $FrontendRepository -MigratorRepo $MigratorRepository
    }
    catch {
        [void](Write-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot -Operation $OperationLabel -Phase 'FAILED' -OperationId $script:CurrentOperationId -PreviousReleaseSha $PreviousReleaseTag -TargetReleaseTag $TargetReleaseTag -RuntimeMode $RuntimeMode -PreviousDigests $prevDigsMap -TargetDigests $tgtDigsMap -RuntimeSpecPath $EffectiveRuntimeSpecPath -RollbackManifestPath $CapturedManifestPath -SnapshotPath $CapturedSnapshotPath -MutationStarted $true -MigrationStarted $MigrationStarted -Notes "$($_.Exception.Message)")
        Write-Host "[CRITICAL ROLLBACK FAILURE] System failed to recover during rollback to tag [$PreviousReleaseTag]! Immediate manual emergency intervention required: $_" -ForegroundColor Red
        exit 2
    }

    exit 1
}
finally {
    Exit-GmsDeploymentLock -LockHandle $script:SharedDeploymentLock
}
