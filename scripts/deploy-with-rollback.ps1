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
        "AFTER_BACKUP",
        "AFTER_MIGRATION",
        "AFTER_CONTAINER_SWITCH",
        "BEFORE_WATCHDOG"
    )]
    [string]$FaultInjectionPhase = "",

    [Parameter(Mandatory=$false)]
    [switch]$ExportFunctionsOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

if (-not $ExportFunctionsOnly -and -not $RollbackOnly -and -not $PreflightOnly -and -not $PlanOnly -and [string]::IsNullOrWhiteSpace($TargetReleaseTag)) {
    throw "Parameter -TargetReleaseTag is required for normal deployment mode. For rollback mode, specify -RollbackOnly."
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
    param([hashtable]$Context, [switch]$SkipDaemonCheck)
    if ($Context['RuntimeMode'] -eq 'DockerCli') {
        return (Assert-GmsDockerCliPreflight -Context $Context -SkipDaemonCheck:$SkipDaemonCheck)
    }
    return (Assert-GmsComposePreflight -Context $Context -SkipDaemonCheck:$SkipDaemonCheck)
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
        [scriptblock]$QueryExecutor = $null
    )
    [int]$elapsed = 0
    [int]$remainingTx = 0
    [bool]$drained = $false
    $drainSql = "SELECT count(*) FROM pg_stat_activity WHERE datname = 'gms' AND state IN ('active', 'idle in transaction', 'idle in transaction (aborted)') AND pid <> pg_backend_pid();"

    while ($elapsed -lt $TimeoutSeconds) {
        [string]$txRaw = ""
        try {
            [int]$execCode = 0
            if ($QueryExecutor) {
                $txRaw = (& $QueryExecutor $DbContainer $drainSql | Out-String).Trim()
            } else {
                $drainRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', $DbContainer, 'psql', '-t', '-A', '-U', 'postgres', '-d', 'gms', '-c', $drainSql) -TimeoutMs 15000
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

function Assert-StrictSmokeGate {
    param(
        [string]$PhaseTitle = "Post-Deployment",
        [string]$NodeBinary = ""
    )
    [string]$SmokeScript = Join-Path $PSScriptRoot "prod-smoke-readonly.js"
    [string]$SmokeEvidenceFile = Join-Path $EffectiveStateRoot "artifacts\release-proof\prod-smoke-evidence.json"

    $toolchain = Assert-GmsSmokeToolchainReady -SmokeScriptPath $SmokeScript -NodeBinaryPath $(if ($NodeBinary) { $NodeBinary } else { $script:VerifiedNodeBinary })
    $script:VerifiedNodeBinary = $toolchain.NodeBinary

    if ($script:LoadedRuntimeSpec -and $script:LoadedRuntimeSpec.Contains('gateway')) {
        $gwMode = [string]$script:LoadedRuntimeSpec['gateway']['mode']
        $gwPort = if ($script:LoadedRuntimeSpec['gateway']['httpPort']) { [int]$script:LoadedRuntimeSpec['gateway']['httpPort'] } else { 8080 }
        if ($gwMode -in @('frontend-http-8080', 'nginx-proxy-existing-http-8080')) {
            if (-not $env:PROD_API_URL) { $env:PROD_API_URL = "http://127.0.0.1:${gwPort}" }
            if (-not $env:PROD_FRONTEND_URL) { $env:PROD_FRONTEND_URL = "http://127.0.0.1:${gwPort}" }
            if (-not $env:CORS_ORIGIN) { $env:CORS_ORIGIN = "http://127.0.0.1:${gwPort}" }
        }
    }

    Write-Host "[GMS RELEASE GATE] Executing $PhaseTitle non-mutating strict smoke verification (--require-passed)..." -ForegroundColor Cyan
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

if ($ExportFunctionsOnly) {
    return
}

[bool]$IsProductionMode = [bool]($RequireDigest -or ($ComposeFile -like "*prod*") -or ($RuntimeMode -eq "DockerCli"))
[bool]$EffectiveRequireNginx = if ($PSBoundParameters.ContainsKey('RequireNginx')) { [bool]$RequireNginx } elseif ($script:LoadedRuntimeSpec) { [bool]$script:LoadedRuntimeSpec['gateway']['requireNginx'] } else { $IsProductionMode }

# STRICT PRODUCTION FAULT INJECTION GUARD (FAIL-CLOSED: ZERO PRODUCTION OVERRIDES)
[string]$EffectiveDeployFault = if ($FaultInjectionPhase) { $FaultInjectionPhase } else { $env:GMS_FAULT_INJECTION_PHASE }
if (-not [string]::IsNullOrWhiteSpace($EffectiveDeployFault)) {
    if ($IsProductionMode -or $ComposeFile -like "*prod*" -or $ProjectName -like "*prod*") {
        throw "[CRITICAL GOVERNANCE VIOLATION] Fault injection (-FaultInjectionPhase '$EffectiveDeployFault') is unconditionally blocked on production deployments. Zero overrides permitted on production."
    }
}

# Crash / Interrupted Deployment Detection Guard (prevents double-run over half-migrated state)
$existingLedger = Get-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot
if ($existingLedger -and ($existingLedger.phase -notin @('COMPLETED', 'ROLLBACK_COMPLETED', '')) -and (-not $RecoverInterrupted) -and (-not $RollbackOnly) -and (-not $PreflightOnly) -and (-not $PlanOnly)) {
    throw "[CRITICAL RECOVERY GUARD] Interrupted deployment ledger detected (Operation=$($existingLedger.operation), Phase=$($existingLedger.phase), Target=$($existingLedger.targetReleaseTag), Updated=$($existingLedger.updatedAtUtc)). Re-run with -RecoverInterrupted or perform coordinated -RollbackOnly before starting a new deployment."
}

# Explicit runtime adapter selection (FAIL-CLOSED: no silent fallback between Compose and DockerCli)
$script:SelectedRuntimeAdapter = Select-GmsRuntimeAdapter -RuntimeMode $RuntimeMode -SkipBinaryChecks:$SkipBinarySignatureCheck -SkipComposeBinarySignatureCheck:$SkipBinarySignatureCheck
if ($RuntimeMode -eq "DockerCli" -and $script:SelectedRuntimeAdapter.DockerBinary) {
    $script:VerifiedDockerBinary = [string]$script:SelectedRuntimeAdapter.DockerBinary
    Set-GmsVerifiedDockerBinary -BinaryPath $script:VerifiedDockerBinary
}

$script:SharedDeploymentLock = $null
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
    [void](Invoke-GmsRuntimePreflight -Context $pfCtx)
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

[string]$CapturedManifestPath = ""
[string]$CapturedPreDeployBackupId = "NONE"
[string]$ExactSourceGitSha = ""
[string]$CapturedSnapshotPath = ""
[string]$script:CapturedDbInstallUuid = ""
[bool]$script:MutationStarted = $false
[bool]$MigrationStarted = $false

$script:SharedDeploymentLock = Enter-GmsDeploymentLock -WorkspaceRoot $EffectiveStateRoot -Operation 'Deploy' -TargetReleaseTag $TargetReleaseTag -RuntimeMode $RuntimeMode
$script:CurrentOperationId = [string]$script:SharedDeploymentLock.OperationId
$prevDigsMap = @{ backend = $PreviousBackendDigest; frontend = $PreviousFrontendDigest; migrator = $PreviousMigratorDigest }
$tgtDigsMap  = @{ backend = $BackendDigest; frontend = $FrontendDigest; migrator = $MigratorDigest }

try {
    # Step 1.0: Resolve exact source Git SHA during preflight (P1-05 Provenance Hardening)
    Write-Host "[GMS Preflight] Resolving and verifying release source Git SHA provenance (Runtime: $RuntimeMode)..." -ForegroundColor Cyan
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
    if (-not [string]::IsNullOrWhiteSpace($script:CapturedDbInstallUuid)) {
        Write-Host "[GMS Preflight] Bound target DB Installation UUID: $($script:CapturedDbInstallUuid)" -ForegroundColor Green
    }

    # Step 1.2: Activate strict write-freeze maintenance gate before pre-deploy backup & migration
    Write-Host "[GMS Deploy - PHASE: FREEZE] Activating maintenance gate and closing ingress write traffic..." -ForegroundColor Magenta
    $script:MutationStarted = $true
    if (-not (Test-Path -Path $MaintDir -PathType Container)) {
        New-Item -Path $MaintDir -ItemType Directory -Force | Out-Null
    }
    Set-Content -Path $MaintActive -Value "MAINTENANCE_ACTIVE_DEPLOY" -Encoding utf8
    Set-Content -Path (Join-Path $EffectiveStateRoot "maintenance.flag") -Value "MAINTENANCE_ACTIVE_DEPLOY" -Encoding utf8
    [void](Write-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot -Operation 'Deploy' -Phase 'FREEZE_WRITERS' -OperationId $script:CurrentOperationId -PreviousReleaseSha $PreviousReleaseTag -TargetReleaseTag $TargetReleaseTag -RuntimeMode $RuntimeMode -PreviousDigests $prevDigsMap -TargetDigests $tgtDigsMap -RuntimeSpecPath $EffectiveRuntimeSpecPath -SnapshotPath $CapturedSnapshotPath -MutationStarted $true -MigrationStarted $false -DbInstallationUuid $script:CapturedDbInstallUuid)

    # Drain and stop backend writers to ensure zero active in-flight database mutations during backup & migration
    Write-Host "[GMS Deploy] Stopping active backend writer services before pre-deploy backup & migration ($RuntimeMode)..." -ForegroundColor Cyan
    [void](Invoke-GmsRuntimeStopWriters -Context $deployCtx)

    # Active transaction drain check prior to backup and migration (P1-03 Strict Fail-Closed)
    Write-Host "[GMS Preflight] Verifying client transaction drain on PostgreSQL..." -ForegroundColor Cyan
    [string]$dbContainer = $EffectiveDbContainerName
    [string[]]$pgIds = @(if ($RuntimeMode -eq 'DockerCli') { Get-GmsDockerCliServiceContainerIds -Context $deployCtx -ServiceName 'postgres' } else { Get-GmsComposeServiceContainerIds -Context $deployCtx -ServiceName 'postgres' })
    if (@($pgIds).Count -gt 0 -and -not [string]::IsNullOrWhiteSpace([string]$pgIds[0])) {
        $dbContainer = [string]$pgIds[0]
    }
    [void](Assert-TransactionDrain -DbContainer $dbContainer -TimeoutSeconds 20)
    Write-Host "  PostgreSQL client transactions drained successfully (0 active/idle in transaction) [PASS]" -ForegroundColor Green

    # Step 1.3: Check migration checksums against canonical baseline prior to backup & execution
    Write-Host "[GMS Preflight] Validating migration history checksums and detecting schema drift..." -ForegroundColor Cyan
    $driftOut = Invoke-GmsRuntimeMigrator -Context $deployCtx -CommandArgs ('npm run test:drift' -split ' ')
    if ($LASTEXITCODE -ne 0) { throw "Schema migration checksum verification failed with exit code $LASTEXITCODE. Target migrations have drift! Output: $($driftOut | Out-String)" }

    # Step 1.4: Trigger pre-deployment atomic database and attachment backup
    Write-Host "[GMS Preflight] Creating mandatory pre-deployment backup..." -ForegroundColor Cyan
    $PredeployBackupLog = Invoke-GmsRuntimeMigrator -Context $deployCtx -CommandArgs ('node scripts/run-predeploy-backup.js' -split ' ')
    if ($LASTEXITCODE -ne 0) {
        throw "Pre-deployment backup script terminated with error code ${LASTEXITCODE}: $($PredeployBackupLog | Out-String)"
    }

    # Step 1.5: Strict Extraction of Captured Backup ID from Node.js standard output (P0-02 Immutable Binding)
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
    Write-Host "[GMS Preflight] Pre-deployment backup ID strictly captured: $CapturedPreDeployBackupId (immutable)" -ForegroundColor Green

    # Step 1.6: Bind host manifest path strictly to the fresh backupId (P0-02 Immutable Binding)
    [string]$HostLocalBackupDir = if ($script:LoadedRuntimeSpec -and $script:LoadedRuntimeSpec['resolvedVolumes'].Contains('backups_local_migrator')) {
        [string]$script:LoadedRuntimeSpec['resolvedVolumes']['backups_local_migrator']['source']
    } else {
        Join-Path $EffectiveStateRoot "backups\local"
    }
    if (-not (Test-Path -LiteralPath $HostLocalBackupDir -PathType Container)) {
        $HostLocalBackupDir = Join-Path $WorkspaceRoot "backups\local"
    }
    $CapturedManifestPath = Resolve-PredeployBackupManifest -FreshBackupId $freshBackupId -BackupDir $HostLocalBackupDir
    Write-Host "[GMS Deploy] Pre-deployment backup manifest bound and confirmed on host: $CapturedManifestPath ($freshBackupId)" -ForegroundColor Green
    [void](Write-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot -Operation 'Deploy' -Phase 'PREDEPLOY_BACKUP' -TargetReleaseTag $TargetReleaseTag -RuntimeMode $RuntimeMode -RollbackManifestPath $CapturedManifestPath -SnapshotPath $CapturedSnapshotPath)

    if ($FaultInjectionPhase -eq "AFTER_BACKUP" -or $env:GMS_FAULT_INJECTION_PHASE -eq "AFTER_BACKUP") {
        throw "INJECTED_FAULT_AFTER_BACKUP: Simulated failure immediately after backup creation."
    }

    # Step 1.7: Run database preflight duplicate audit
    Write-Host "[GMS Preflight] Running database preflight duplicate audit..." -ForegroundColor Cyan
    $preflightMigOut = Invoke-GmsRuntimeMigrator -Context $deployCtx -CommandArgs ('npm run prisma:preflight -- --report-only --fail-on-duplicates' -split ' ')
    if ($LASTEXITCODE -ne 0) { throw "Database preflight duplicate audit failed with exit code ${LASTEXITCODE}: $($preflightMigOut | Out-String)" }

    # Step 1.8: Execute forward database migration (Setting MigrationStarted = true right here)
    Write-Host "[GMS Migration] Applying Prisma database migrations forward (Target Release: $TargetReleaseTag)..." -ForegroundColor Cyan
    $MigrationStarted = $true
    [void](Write-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot -Operation 'Deploy' -Phase 'MIGRATION_STARTED' -TargetReleaseTag $TargetReleaseTag -RuntimeMode $RuntimeMode -RollbackManifestPath $CapturedManifestPath -SnapshotPath $CapturedSnapshotPath -MigrationStarted $true)

    $migDeployOut = Invoke-GmsRuntimeMigrator -Context $deployCtx -CommandArgs ('npx prisma migrate deploy' -split ' ')
    if ($LASTEXITCODE -ne 0) {
        throw "Prisma database migration deployment failed with exit code ${LASTEXITCODE}: $($migDeployOut | Out-String)"
    }
    [void](Write-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot -Operation 'Deploy' -Phase 'MIGRATION_DONE' -TargetReleaseTag $TargetReleaseTag -RuntimeMode $RuntimeMode -RollbackManifestPath $CapturedManifestPath -SnapshotPath $CapturedSnapshotPath -MigrationStarted $true)
    Write-Host "[GMS Migration] Database migrations deployed successfully." -ForegroundColor Green

    if ($FaultInjectionPhase -eq "AFTER_MIGRATION" -or $env:GMS_FAULT_INJECTION_PHASE -eq "AFTER_MIGRATION") {
        throw "INJECTED_FAULT_AFTER_MIGRATION: Simulated failure immediately after forward database migration."
    }

    Write-Host "[GMS Deploy] Booting containers for release [$TargetReleaseTag] via $RuntimeMode (--no-build)..." -ForegroundColor Cyan
    [void](Invoke-GmsRuntimeDeployStack -Context $deployCtx)
    [void](Write-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot -Operation 'Deploy' -Phase 'CONTAINERS_SWITCHED' -TargetReleaseTag $TargetReleaseTag -RuntimeMode $RuntimeMode -RollbackManifestPath $CapturedManifestPath -SnapshotPath $CapturedSnapshotPath -MigrationStarted $true)

    if ($FaultInjectionPhase -eq "AFTER_CONTAINER_SWITCH" -or $env:GMS_FAULT_INJECTION_PHASE -eq "AFTER_CONTAINER_SWITCH") {
        throw "INJECTED_FAULT_AFTER_CONTAINER_SWITCH: Simulated failure immediately after container switch."
    }

    if ($FaultInjectionPhase -eq "BEFORE_WATCHDOG" -or $env:GMS_FAULT_INJECTION_PHASE -eq "BEFORE_WATCHDOG") {
        throw "INJECTED_FAULT_BEFORE_WATCHDOG: Simulated failure before healthcheck watchdog execution."
    }

    # Step 2: Execute automated health watchdog check (in-process under shared deployment lock)
    Write-Host "[GMS Deploy] Verifying post-deployment service health via watchdog..." -ForegroundColor Cyan
    $WatchdogPath = Join-Path $PSScriptRoot "gms-autostart-watchdog.ps1"
    & $WatchdogPath -ComposeFilePath $ComposeFile -EnvFilePath $EffectiveEnvFilePath -RequireNginx:$EffectiveRequireNginx -ProjectName $ProjectName -RuntimeMode $RuntimeMode -RuntimeSpecPath $EffectiveRuntimeSpecPath -StateRoot $EffectiveStateRoot -VerifyOnlyFromOrchestrator -OrchestratorOperationId $script:CurrentOperationId
    if ($LASTEXITCODE -ne 0) { throw "Health check verification failed during post-deploy watchdog test." }

    # Step 3: Execute strict non-mutating smoke verification gate before releasing maintenance or declaring success
    Write-Host "[GMS Deploy] Verifying post-deployment service health via strict smoke gate..." -ForegroundColor Cyan
    [bool]$DeploySmokePassed = Assert-StrictSmokeGate -PhaseTitle "Normal Deployment"
    if (-not $DeploySmokePassed) {
        throw "CRITICAL RELEASE GATE BLOCKED: Normal deployment smoke test did not produce a verified PASSED verdict."
    }
    [void](Write-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot -Operation 'Deploy' -Phase 'HEALTH_VERIFIED' -TargetReleaseTag $TargetReleaseTag -RuntimeMode $RuntimeMode -RollbackManifestPath $CapturedManifestPath -SnapshotPath $CapturedSnapshotPath -MigrationStarted $true)

    # Step 4: Confirm exact source Git SHA provenance established during preflight
    if (-not $ExactSourceGitSha -or $ExactSourceGitSha -notmatch '^[a-fA-F0-9]{40}$') {
        throw "CRITICAL PROVENANCE FAILURE: Preflight source Git SHA is invalid or missing. Aborting release manifest creation."
    }
    Write-Host "[GMS Deploy] Applying immutable preflight Git SHA provenance: $ExactSourceGitSha" -ForegroundColor Green

    [string]$ReleasesDir = Join-Path $EffectiveStateRoot "deploy\releases"
    if (-not (Test-Path -Path $ReleasesDir -PathType Container)) {
        New-Item -Path $ReleasesDir -ItemType Directory -Force | Out-Null
    }

    [string]$PreDeployBackupId = if ($CapturedPreDeployBackupId -ne "NONE") {
        $CapturedPreDeployBackupId
    } else {
        [string[]]$BackupSearchDirs = @(
            (Join-Path $EffectiveStateRoot "backups\local"),
            (Join-Path $EffectiveStateRoot "deploy\backups"),
            (Join-Path $EffectiveStateRoot "backups")
        )
        [string]$LatestBackupManifest = $null
        foreach ($bDir in $BackupSearchDirs) {
            if (Test-Path -Path $bDir -PathType Container) {
                $manifestCandidate = Get-ChildItem -Path $bDir -Filter "*_manifest.json" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1 -ExpandProperty FullName
                if ($manifestCandidate) {
                    $LatestBackupManifest = $manifestCandidate
                    break
                }
            }
        }
        if ($LatestBackupManifest) {
            try { (Get-Content -Path $LatestBackupManifest -Raw | ConvertFrom-Json).backupId } catch { "UNKNOWN" }
        } else { "NONE" }
    }

    # Step 5: Query live applied migration inventory for release manifest (FAIL-CLOSED: Checked exit code & non-empty)
    [array]$LiveMigrationInventory = @()
    $invQuerySql = 'SELECT migration_name || ''|'' || COALESCE(checksum, '''') FROM "_prisma_migrations" WHERE finished_at IS NOT NULL ORDER BY started_at ASC;'
    $invRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-i', $EffectiveDbContainerName, 'psql', '-t', '-A', '-U', 'postgres', '-d', 'gms', '-v', 'ON_ERROR_STOP=1') -StandardInput $invQuerySql -TimeoutMs 30000 -RequireCompleteStandardInput
    [string]$invRaw = $invRes.Stdout.Trim()
    if ($invRes.ExitCode -ne 0 -or (-not [string]::IsNullOrWhiteSpace($invRes.StdinError))) {
        $invErr = ConvertTo-GmsRedactedDiagnostic -Text ($(if ($invRes.StdinError) { "StdinError: $($invRes.StdinError); $($invRes.Stderr)" } elseif ($invRes.Stderr.Trim()) { $invRes.Stderr.Trim() } else { $invRaw }))
        throw "[CRITICAL MANIFEST FAILURE] Querying applied migrations from database failed with exit code $($invRes.ExitCode). Output: $invErr"
    }
    if ([string]::IsNullOrWhiteSpace($invRaw)) {
        throw "[CRITICAL MANIFEST FAILURE] Live database reported 0 applied migrations in _prisma_migrations. Cannot produce verified release manifest."
    }

    $invLines = $invRaw -split "`r?`n"
    foreach ($line in $invLines) {
        if ($line.Contains("|")) {
            $p = $line.Split("|")
            [string]$mName = $p[0].Trim()
            [string]$mSum = $p[1].Trim().ToLower()
            if (-not $mName -or -not $mSum -or ($mSum -notmatch '^[a-fA-F0-9]{64}$')) {
                throw "[CRITICAL MANIFEST FAILURE] Migration '$mName' has invalid or missing 64-char SHA-256 checksum: '$mSum'"
            }
            $LiveMigrationInventory += @{ migration_name = $mName; checksum = $mSum }
        }
    }

    if ($LiveMigrationInventory.Count -eq 0) {
        throw "[CRITICAL MANIFEST FAILURE] No valid migration records could be parsed from live database query."
    }

    # Step 6: Construct and atomically write immutable release manifest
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
            sourceShaEqualsTestedSha = $true
            testedShaEqualsBuiltSha = $true
            builtShaEqualsReleaseSha = $true
            manifestShaEqualsReleaseSha = $true
            allShasFull40Char = $true
        }
        schemaVersion = "1.0.0"
        migrationChecksumsVerified = $true
        migrationInventory = $LiveMigrationInventory
        migrations = ($LiveMigrationInventory | ForEach-Object { $_.migration_name })
        preDeployBackupId = $PreDeployBackupId
        timestamp = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
        status = "DEPLOYED"
        backend = @{
            image = $BackendRepository
            digest = $BackendDigest
        }
        frontend = @{
            image = $FrontendRepository
            digest = $FrontendDigest
        }
        migrator = @{
            image = $MigratorRepository
            digest = $MigratorDigest
        }
        previousRelease = @{
            tag = $PreviousReleaseTag
            backend = @{ digest = $PreviousBackendDigest }
            frontend = @{ digest = $PreviousFrontendDigest }
            migrator = @{ digest = $PreviousMigratorDigest }
        }
    }
    [string]$ManifestJson = $ReleaseManifest | ConvertTo-Json -Depth 5

    # Atomic write to temporary paths first, then move
    [string]$DeployStateDir = Join-Path $EffectiveStateRoot "deploy"
    if (-not (Test-Path -Path $DeployStateDir -PathType Container)) {
        New-Item -Path $DeployStateDir -ItemType Directory -Force | Out-Null
    }
    [string]$MainManifestPath = Join-Path $DeployStateDir "release_manifest.json"
    [string]$TmpMainManifest = Join-Path $DeployStateDir "release_manifest.json.tmp"
    Set-Content -Path $TmpMainManifest -Value $ManifestJson -Encoding utf8
    Move-Item -Path $TmpMainManifest -Destination $MainManifestPath -Force

    [string]$VersionedManifestPath = Join-Path $ReleasesDir "${TargetReleaseTag}.json"
    [string]$TmpVersionedManifest = Join-Path $ReleasesDir "${TargetReleaseTag}.json.tmp"
    Set-Content -Path $TmpVersionedManifest -Value $ManifestJson -Encoding utf8
    Move-Item -Path $TmpVersionedManifest -Destination $VersionedManifestPath -Force

    # Atomically update stable.json with the newly verified release record
    [string]$StableManifestPath = Join-Path $ReleasesDir "stable.json"
    [string]$TmpStableManifest = Join-Path $ReleasesDir "stable.json.tmp"
    Set-Content -Path $TmpStableManifest -Value $ManifestJson -Encoding utf8
    Move-Item -Path $TmpStableManifest -Destination $StableManifestPath -Force

    # Record release tag & active pointer ONLY AFTER all gates, manifests, and strict smoke tests pass
    $TargetReleaseTag | Out-File -FilePath (Join-Path $DeployStateDir "current_release.txt") -Force -Encoding utf8
    [void](Set-GmsActiveReleasePointer -StateRoot $EffectiveStateRoot -ReleaseTag $TargetReleaseTag -GitSha $ExactSourceGitSha -RuntimeMode $RuntimeMode -BackendDigest $BackendDigest -FrontendDigest $FrontendDigest -MigratorDigest $MigratorDigest -RuntimeSpecPath $EffectiveRuntimeSpecPath)

    # Step 7: Deactivate maintenance write-freeze; open production traffic
    Write-Host "[GMS Deploy] Deactivating maintenance write-freeze; opening production traffic..." -ForegroundColor Green
    [void](Clear-DeploymentMaintenanceStateSafe -TargetWorkspaceRoot $EffectiveStateRoot)
    [void](Write-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot -Operation 'Deploy' -Phase 'COMPLETED' -OperationId $script:CurrentOperationId -PreviousReleaseSha $PreviousReleaseTag -TargetReleaseTag $TargetReleaseTag -RuntimeMode $RuntimeMode -PreviousDigests $prevDigsMap -TargetDigests $tgtDigsMap -RuntimeSpecPath $EffectiveRuntimeSpecPath -RollbackManifestPath $CapturedManifestPath -SnapshotPath $CapturedSnapshotPath -MutationStarted $true -MigrationStarted $MigrationStarted)

    Write-Host "[GMS Deploy] SUCCESS! Release [$TargetReleaseTag] (SHA: $ExactSourceGitSha, Runtime: $RuntimeMode) deployed, verified healthy, and traffic opened." -ForegroundColor Green
    exit 0
}
catch {
    if (-not $script:MutationStarted) {
        Write-Host "[GMS PRE-MUTATION PREFLIGHT FAILED (P0-09)] Deployment aborted before touching containers or DB: $_" -ForegroundColor Red
        Write-Host "[GMS SAFE ABORT] Existing production containers, volumes, and data remain untouched; skipping destructive rollback." -ForegroundColor Yellow
        exit 1
    }

    Write-Host "[GMS DEPLOYMENT FAILED] Error detected: $_" -ForegroundColor Red
    Write-Host "[GMS ALERT] Traffic remains frozen in maintenance mode ($MaintActive). Triggering coordinated rollback..." -ForegroundColor Red
    [void](Write-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot -Operation 'Deploy' -Phase 'ROLLBACK_STARTED' -OperationId $script:CurrentOperationId -PreviousReleaseSha $PreviousReleaseTag -TargetReleaseTag $TargetReleaseTag -RuntimeMode $RuntimeMode -PreviousDigests $prevDigsMap -TargetDigests $tgtDigsMap -RuntimeSpecPath $EffectiveRuntimeSpecPath -RollbackManifestPath $CapturedManifestPath -SnapshotPath $CapturedSnapshotPath -MutationStarted $true -MigrationStarted $MigrationStarted -Notes "$($_.Exception.Message)")
    try {
        Execute-Rollback -PrevTag $PreviousReleaseTag -PrevBackendDig $PreviousBackendDigest -PrevFrontendDig $PreviousFrontendDigest -PrevMigratorDig $PreviousMigratorDigest -CompFile $ComposeFile -ProjName $ProjectName -IsStrictProd $IsProductionMode -RollbackManifestPath $CapturedManifestPath -RequireDbRollback $MigrationStarted -EnforceNginx $EffectiveRequireNginx -BackendRepo $BackendRepository -FrontendRepo $FrontendRepository -MigratorRepo $MigratorRepository
    }
    catch {
        [void](Write-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot -Operation 'Deploy' -Phase 'FAILED' -OperationId $script:CurrentOperationId -PreviousReleaseSha $PreviousReleaseTag -TargetReleaseTag $TargetReleaseTag -RuntimeMode $RuntimeMode -PreviousDigests $prevDigsMap -TargetDigests $tgtDigsMap -RuntimeSpecPath $EffectiveRuntimeSpecPath -RollbackManifestPath $CapturedManifestPath -SnapshotPath $CapturedSnapshotPath -MutationStarted $true -MigrationStarted $MigrationStarted -Notes "$($_.Exception.Message)")
        Write-Host "[CRITICAL ROLLBACK FAILURE] System failed to recover during rollback to tag [$PreviousReleaseTag]! Immediate manual emergency intervention required: $_" -ForegroundColor Red
        exit 2
    }

    exit 1
}
finally {
    Exit-GmsDeploymentLock -LockHandle $script:SharedDeploymentLock
}
