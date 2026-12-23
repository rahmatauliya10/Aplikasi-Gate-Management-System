# ==============================================================================
# GMS Production Auto-Start & Auto-Recovery Watchdog Script
# ==============================================================================
# Security & Standard Enforcement:
# - Set-StrictMode -Version Latest
# - $ErrorActionPreference = "Stop"
# - Named Mutex Single Instance Isolation
# - Sanitized Logging & Windows Event Log Audit
# - Bounded Exponential Backoff
# - Strictly Non-Destructive Recovery
# ==============================================================================

param(
    [Parameter(Mandatory=$false)]
    [string]$ComposeFilePath = "",

    [Parameter(Mandatory=$false)]
    [string]$EnvFilePath = "",

    [Parameter(Mandatory=$false)]
    [string]$ProjectName = "aplikasigatemanagementsystem",

    [Parameter(Mandatory=$false)]
    [ValidateSet("Compose", "DockerCli")]
    [string]$RuntimeMode = "Compose",

    [Parameter(Mandatory=$false)]
    [string]$RuntimeSpecPath = "",

    [Parameter(Mandatory=$false)]
    [string]$StateRoot = "",

    [Parameter(Mandatory=$false)]
    [string]$ActiveReleasePointerPath = "",

    [Parameter(Mandatory=$false)]
    [string]$ActiveReleaseManifestPath = "",

    [Parameter(Mandatory=$false)]
    [switch]$VerifyOnlyFromOrchestrator,

    [Parameter(Mandatory=$false)]
    [string]$OrchestratorOperationId = "",

    [Parameter(Mandatory=$false)]
    [switch]$SkipBinarySignatureCheck,

    [Parameter(Mandatory=$false)]
    [bool]$RequireFrontend = $true,

    [Parameter(Mandatory=$false)]
    [bool]$RequireNginx = $false
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# --- Parameters & Canonical Absolute Paths ---
[string]$ProjectRootDir = (Get-Item "$PSScriptRoot\..").FullName
[string]$EffectiveStateRoot = if (-not [string]::IsNullOrWhiteSpace($StateRoot)) { [System.IO.Path]::GetFullPath($StateRoot) } else { $ProjectRootDir }
if (-not $ComposeFilePath) {
    $ComposeFilePath = Join-Path -Path $ProjectRootDir -ChildPath "docker-compose.prod.yml"
}
if (-not $EnvFilePath) {
    $EnvFilePath = Join-Path -Path $ProjectRootDir -ChildPath "backend\.env"
}

Import-Module (Join-Path $PSScriptRoot "runtime\Gms.Runtime.Common.psm1") -Force -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot "runtime\Gms.Runtime.Compose.psm1") -Force -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot "runtime\Gms.Runtime.DockerCli.psm1") -Force -DisableNameChecking

[string]$EffectiveRuntimeSpecPath = if (-not [string]::IsNullOrWhiteSpace($RuntimeSpecPath)) {
    [System.IO.Path]::GetFullPath($RuntimeSpecPath)
} elseif ($RuntimeMode -eq "DockerCli") {
    Join-Path -Path $ProjectRootDir -ChildPath "deploy\runtime\gms-production.runtime.json"
} else {
    [string]$defaultProdSpec = Join-Path -Path $ProjectRootDir -ChildPath "deploy\runtime\gms-production.runtime.json"
    if (Test-Path -LiteralPath $defaultProdSpec -PathType Leaf) { $defaultProdSpec } else { "" }
}
[string]$LogDir = if ($env:OS -match 'Windows' -or $PSVersionTable.PSEdition -eq 'Desktop') { "C:\GMS_Logs" } else { Join-Path -Path $EffectiveStateRoot -ChildPath "artifacts/logs" }
[string]$LogFilePath      = Join-Path -Path $LogDir -ChildPath "autostart.log"
[string]$EventLogSource   = "GMS_Watchdog"
[int]$MaxTotalTimeoutSec  = 900 # 15 minutes max
[int]$MaxRetries          = 10
[int]$InitialBackoffSec   = 5
[int]$MaxBackoffSec       = 30

# --- Ensure Log Directory and Event Log Source ---
if (-not (Test-Path -Path $LogDir -PathType Container)) {
    try {
        New-Item -Path $LogDir -ItemType Directory -Force | Out-Null
    } catch {
        $LogDir = Join-Path -Path $EffectiveStateRoot -ChildPath "artifacts/logs"
        $LogFilePath = Join-Path -Path $LogDir -ChildPath "autostart.log"
        New-Item -Path $LogDir -ItemType Directory -Force -ErrorAction SilentlyContinue | Out-Null
    }
}

if (($env:OS -match 'Windows' -or $PSVersionTable.PSEdition -eq 'Desktop') -and ([System.Diagnostics.EventLog]::SourceExists($EventLogSource) -eq $false)) {
    try {
        New-EventLog -LogName Application -Source $EventLogSource -ErrorAction SilentlyContinue
    } catch {
        # Non-administrative contexts will skip custom EventLog creation safely
    }
}

function Write-SanitizedLog {
    param (
        [string]$Message,
        [string]$Level = "INFO"
    )
    [string]$Timestamp = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    [string]$SanitizedMsg = $Message -replace "(?i)(password|secret|key|token|database_url)=[\S]+", '$1=***REDACTED***'
    [string]$LogEntry = "[$Timestamp] [$Level] $SanitizedMsg"
    
    # Log Rotation: Rotate if log exceeds 10MB
    if (Test-Path -Path $LogFilePath) {
        [long]$FileLength = (Get-Item -Path $LogFilePath).Length
        if ($FileLength -gt 10485760) { # 10MB
            [string]$BackupPath = Join-Path -Path $LogDir -ChildPath "autostart.log.old"
            Move-Item -Path $LogFilePath -Destination $BackupPath -Force
        }
    }
    
    Add-Content -Path $LogFilePath -Value $LogEntry -ErrorAction SilentlyContinue
    Write-Host $LogEntry

    # Mirror critical entries to Windows Event Log if available
    if (($Level -eq "ERROR" -or $Level -eq "SUCCESS") -and ($env:OS -match 'Windows' -or $PSVersionTable.PSEdition -eq 'Desktop')) {
        try {
            [System.Diagnostics.EventLogEntryType]$EntryType = if ($Level -eq "ERROR") { [System.Diagnostics.EventLogEntryType]::Error } else { [System.Diagnostics.EventLogEntryType]::Information }
            Write-EventLog -LogName Application -Source $EventLogSource -EventId 1001 -EntryType $EntryType -Message $SanitizedMsg -ErrorAction SilentlyContinue
        } catch {}
    }
}

# --- Single Instance Named Mutex Enforcer ---
[bool]$CreatedNew = $false
[string]$MutexName = "Local\GMS_Autostart_Watchdog_Mutex"
[System.Threading.Mutex]$Mutex = [System.Threading.Mutex]::new($true, $MutexName, [ref]$CreatedNew)

if (-not $CreatedNew) {
    Write-SanitizedLog -Message "Another instance of GMS Watchdog is already running. Exiting cleanly." -Level "INFO"
    exit 0
}

[System.Diagnostics.Stopwatch]$OverallTimer = [System.Diagnostics.Stopwatch]::StartNew()
$script:WatchdogLockHandle = $null

try {
    Write-SanitizedLog -Message "Starting GMS Production Auto-Recovery Watchdog execution (Project: $ProjectName, Runtime: $RuntimeMode, VerifyOnly: $VerifyOnlyFromOrchestrator)..." -Level "INFO"

    if ($SkipBinarySignatureCheck -and (Test-GmsIsWindows)) {
        throw "CRITICAL SECURITY VIOLATION (P0-08): -SkipBinarySignatureCheck is strictly prohibited in gms-autostart-watchdog.ps1 on Windows hosts."
    }

    # --- Step 0a: Explicit Runtime Adapter Selection (Zero Silent Fallback) ---
    $selectedAdapter = Select-GmsRuntimeAdapter -RuntimeMode $RuntimeMode -SkipBinaryChecks:$SkipBinarySignatureCheck -SkipComposeBinarySignatureCheck:$SkipBinarySignatureCheck
    [string]$VerifiedDockerBin = if ($selectedAdapter.DockerBinary) { [string]$selectedAdapter.DockerBinary } else { 'docker' }
    if ($RuntimeMode -eq "DockerCli" -and $selectedAdapter.DockerBinary) {
        Set-GmsVerifiedDockerBinary -BinaryPath ([string]$selectedAdapter.DockerBinary)
    }

    $LoadedWatchdogSpec = $null
    if ($EffectiveRuntimeSpecPath) {
        $dotEnvWd = Read-GmsDotEnv -EnvFilePath $EnvFilePath
        $LoadedWatchdogSpec = Import-GmsRuntimeSpecification -SpecPath $EffectiveRuntimeSpecPath -WorkspaceRoot $EffectiveStateRoot -EnvMap $dotEnvWd -AllowUnresolvedOptionalVars:($RuntimeMode -eq "Compose")
    } elseif ($RuntimeMode -eq "DockerCli") {
        throw "DockerCli watchdog mode requires -RuntimeSpecPath."
    }

    $WatchdogContext = @{
        RuntimeMode                = $RuntimeMode
        WorkspaceRoot              = $EffectiveStateRoot
        StateRoot                  = $EffectiveStateRoot
        ProjectName                = $ProjectName
        ComposeFile                = $ComposeFilePath
        EnvFilePath                = $EnvFilePath
        Spec                       = $LoadedWatchdogSpec
        DotEnvMap                  = (Read-GmsDotEnv -EnvFilePath $EnvFilePath)
        VerifiedDockerBinary       = [string]$selectedAdapter.DockerBinary
        AllowCreateMissingPostgres = $false
    }

    # --- Step 0b: Atomic Shared Lock & Freeze Enforcement (P0-05) ---
    if ($VerifyOnlyFromOrchestrator) {
        if (-not (Test-GmsDeploymentLockOwner -WorkspaceRoot $EffectiveStateRoot -OperationId $OrchestratorOperationId)) {
            throw "CRITICAL WATCHDOG GOVERNANCE VIOLATION (P0-05): -VerifyOnlyFromOrchestrator rejected because OrchestratorOperationId '$OrchestratorOperationId' does not hold active shared deployment.lock."
        }
    } else {
        # Check freeze markers BEFORE attempting lock wait, AND THEN hold the shared lock during entire recovery!
        $preFreeze = Test-GmsActiveOperationFreeze -WorkspaceRoot $EffectiveStateRoot
        if ($preFreeze.Frozen) {
            Write-SanitizedLog -Message "WATCHDOG WRITER STARTUP BLOCKED: Active maintenance/deployment/rollback lock detected ($($preFreeze.Reasons -join '; ')). Refusing to start writer containers." -Level "WARN"
            exit 3
        }

        $script:WatchdogLockHandle = Enter-GmsDeploymentLock -WorkspaceRoot $EffectiveStateRoot -Operation 'Watchdog' -RuntimeMode $RuntimeMode

        # Re-check maintenance markers + incomplete migration ledger INSIDE held shared lock!
        $insideFreeze = Test-GmsActiveOperationFreeze -WorkspaceRoot $EffectiveStateRoot
        $maintActiveFlag = ($insideFreeze.Reasons | Where-Object { $_ -notmatch '^active_lock=deployment\.lock' })
        $wdLedger = Get-GmsRuntimeLedger -WorkspaceRoot $EffectiveStateRoot
        $ledgerUnsafe = ($null -ne $wdLedger -and (
            ($wdLedger.phase -notin @('COMPLETED', 'ROLLBACK_COMPLETED', '')) -or
            ($wdLedger.PSObject.Properties['migrationStarted'] -and [bool]$wdLedger.migrationStarted -and $wdLedger.phase -notin @('COMPLETED', 'ROLLBACK_COMPLETED'))
        ))

        if (($maintActiveFlag -and @($maintActiveFlag).Count -gt 0) -or $ledgerUnsafe) {
            # Enforce Docker restart=no + stop on writer container so daemon cannot revive writer on reboot while frozen/dirty!
            $beContainerName = if ($LoadedWatchdogSpec) { [string]$LoadedWatchdogSpec['services']['backend']['containerName'] } else { "gate-system-backend" }
            $beExistRes = Invoke-GmsDockerCliResult -Args @('ps', '-a', '-q', '-f', "name=^/${beContainerName}$") -TimeoutMs 15000
            $beExist = if ($beExistRes.ExitCode -eq 0) { $beExistRes.Stdout.Trim() } else { '' }
            if (-not [string]::IsNullOrWhiteSpace($beExist)) {
                [void](Invoke-GmsDockerCliResult -Args @('update', '--restart=no', $beContainerName) -TimeoutMs 15000)
                [void](Invoke-GmsDockerCliResult -Args @('stop', '-t', '15', $beContainerName) -TimeoutMs 30000)
            }
            Write-SanitizedLog -Message "WATCHDOG WRITER STARTUP BLOCKED (INSIDE LOCK): Maintenance or unfinished deployment/migration ledger detected. Writer restart policy forced to 'no' and stopped." -Level "WARN"
            exit 3
        }
    }

    # --- Step 1: Check Compose / Runtime Spec and Env File Existence ---
    [bool]$UseSpecDrivenCompose = ($RuntimeMode -eq "Compose" -and $null -ne $LoadedWatchdogSpec -and ($PSBoundParameters.ContainsKey('RuntimeSpecPath') -or -not $PSBoundParameters.ContainsKey('ComposeFilePath')))
    if ($RuntimeMode -eq "Compose" -and (-not $UseSpecDrivenCompose) -and -not (Test-Path -Path $ComposeFilePath -PathType Leaf)) {
        throw "Production Compose File missing: $ComposeFilePath"
    }
    if (-not (Test-Path -Path $EnvFilePath -PathType Leaf)) {
        throw "Production Environment File missing: $EnvFilePath"
    }

    # --- Step 2: Check Rancher Desktop & Docker Daemon Connection ---
    [bool]$DockerReady = $false
    [int]$Attempt = 0
    [int]$CurrentBackoff = $InitialBackoffSec

    while (-not $DockerReady -and $Attempt -lt $MaxRetries) {
        if ($OverallTimer.Elapsed.TotalSeconds -gt $MaxTotalTimeoutSec) {
            throw "Overall execution timeout of $MaxTotalTimeoutSec seconds exceeded."
        }

        $Attempt++
        Write-SanitizedLog -Message "Checking Docker Daemon responsiveness (Attempt $Attempt/$MaxRetries)..." -Level "INFO"

        $daemonProbe = Test-GmsDockerDaemonReady -DockerBinary $VerifiedDockerBin -TimeoutMs 15000
        if ($daemonProbe.Ready) {
            $DockerReady = $true
            Write-SanitizedLog -Message "Docker Daemon is active and responsive (Server=$($daemonProbe.ServerVersion))." -Level "INFO"
            break
        }
        Write-SanitizedLog -Message "Docker Daemon probe failed: $($daemonProbe.Reason)" -Level "WARN"

        Write-SanitizedLog -Message "Docker Daemon not responsive. Attempting background recovery via rdctl start..." -Level "WARN"
        try {
            $rdRes = Invoke-GmsNativeProcess -FilePath 'rdctl' -ArgumentList @('start', '--container-engine', 'moby', '--background') -TimeoutMs 30000
            if ($rdRes.ExitCode -ne 0) {
                $rdDiag = ConvertTo-GmsRedactedDiagnostic -Text ($(if ($rdRes.Stderr.Trim()) { $rdRes.Stderr.Trim() } else { $rdRes.Stdout.Trim() }))
                Write-SanitizedLog -Message "rdctl start returned Exit=$($rdRes.ExitCode): $rdDiag" -Level "WARN"
            }
        } catch {
            Write-SanitizedLog -Message "rdctl execution warning: $_" -Level "WARN"
        }

        Start-Sleep -Seconds $CurrentBackoff
        $CurrentBackoff = [Math]::Min($CurrentBackoff * 2, $MaxBackoffSec)
    }

    if (-not $DockerReady) {
        throw "Failed to communicate with Docker Daemon after $MaxRetries retries."
    }

    # --- Step 3: Validate Docker Context & Runtime Preflight ---
    $ctxRes = Invoke-GmsNativeProcess -FilePath $VerifiedDockerBin -ArgumentList @('context', 'show') -TimeoutMs 10000
    [string]$CurrentContext = $ctxRes.Stdout.Trim()
    if ($ctxRes.ExitCode -ne 0) {
        $ctxErr = ConvertTo-GmsRedactedDiagnostic -Text $ctxRes.Stderr.Trim()
        Write-SanitizedLog -Message "Warning checking Docker context (Exit=$($ctxRes.ExitCode)): $ctxErr" -Level "WARN"
    }
    Write-SanitizedLog -Message "Active Docker Context: $CurrentContext" -Level "INFO"

    [bool]$EffectiveRequireNginx = if ($PSBoundParameters.ContainsKey('RequireNginx')) { [bool]$RequireNginx } elseif ($LoadedWatchdogSpec) { [bool]$LoadedWatchdogSpec['gateway']['requireNginx'] } else { ($ComposeFilePath -like "*prod*") }

    if ($RuntimeMode -eq "DockerCli") {
        [void](Assert-GmsDockerCliPreflight -Context $WatchdogContext)

        if (-not $VerifyOnlyFromOrchestrator) {
            Write-SanitizedLog -Message "Checking stopped GMS Production containers in DockerCli cold-boot recovery mode..." -Level "INFO"
            $releaseManifestPath = if (-not [string]::IsNullOrWhiteSpace($ActiveReleaseManifestPath)) {
                [System.IO.Path]::GetFullPath($ActiveReleaseManifestPath)
            } else {
                Join-Path $EffectiveStateRoot "deploy\releases\stable.json"
            }
            if (-not (Test-Path -LiteralPath $releaseManifestPath -PathType Leaf)) {
                $releaseManifestPath = Join-Path $EffectiveStateRoot "deploy\release_manifest.json"
            }
            $activePointerPath = if (-not [string]::IsNullOrWhiteSpace($ActiveReleasePointerPath)) {
                [System.IO.Path]::GetFullPath($ActiveReleasePointerPath)
            } else {
                Join-Path $EffectiveStateRoot "state\active-release.json"
            }

            $pgIds = @(Get-GmsDockerCliServiceContainerIds -Context $WatchdogContext -ServiceName 'postgres' -IncludeStopped)
            $pgRunning = @(Get-GmsDockerCliServiceContainerIds -Context $WatchdogContext -ServiceName 'postgres')
            if ($pgIds.Count -gt 0 -and $pgRunning.Count -eq 0) {
                $pgCname = [string]$LoadedWatchdogSpec['services']['postgres']['containerName']
                Write-SanitizedLog -Message "Starting existing stopped PostgreSQL container [$pgCname]..." -Level "INFO"
                $pgStartRes = Invoke-GmsDockerCliResult -Args @('start', $pgCname) -TimeoutMs 60000
                if ($pgStartRes.ExitCode -ne 0) {
                    Write-SanitizedLog -Message "PostgreSQL start returned Exit=$($pgStartRes.ExitCode): $(ConvertTo-GmsRedactedDiagnostic -Text $pgStartRes.Stderr.Trim())" -Level "WARN"
                }
            }

            $beRunning = @(Get-GmsDockerCliServiceContainerIds -Context $WatchdogContext -ServiceName 'backend')
            $feRunning = @(Get-GmsDockerCliServiceContainerIds -Context $WatchdogContext -ServiceName 'frontend')
            if (($beRunning.Count -eq 0) -or ($RequireFrontend -and $feRunning.Count -eq 0)) {
                # Prefer starting existing stopped containers cleanly; if missing, boot ONLY from verified release manifest digests!
                $needDeployFromManifest = $false
                foreach ($svcNeed in @('backend', 'frontend')) {
                    $allIds = @(Get-GmsDockerCliServiceContainerIds -Context $WatchdogContext -ServiceName $svcNeed -IncludeStopped)
                    $runIds = @(Get-GmsDockerCliServiceContainerIds -Context $WatchdogContext -ServiceName $svcNeed)
                    if ($allIds.Count -gt 0 -and $runIds.Count -eq 0) {
                        $scName = [string]$LoadedWatchdogSpec['services'][$svcNeed]['containerName']
                        Write-SanitizedLog -Message "Starting stopped container [$scName]..." -Level "INFO"
                        $svcStartRes = Invoke-GmsDockerCliResult -Args @('start', $scName) -TimeoutMs 60000
                        if ($svcStartRes.ExitCode -ne 0) {
                            Write-SanitizedLog -Message "Container [$scName] start returned Exit=$($svcStartRes.ExitCode): $(ConvertTo-GmsRedactedDiagnostic -Text $svcStartRes.Stderr.Trim())" -Level "WARN"
                        }
                    } elseif ($allIds.Count -eq 0) {
                        $needDeployFromManifest = $true
                    }
                }
                if ($needDeployFromManifest) {
                    $manBackendDig = ""
                    $manFrontendDig = ""
                    $manGitSha = ""
                    if (Test-Path -LiteralPath $activePointerPath -PathType Leaf) {
                        $apObj = Get-Content -LiteralPath $activePointerPath -Raw | ConvertFrom-Json
                        if ($apObj.digests.backend -and $apObj.digests.frontend) {
                            $manBackendDig = [string]$apObj.digests.backend
                            $manFrontendDig = [string]$apObj.digests.frontend
                            $manGitSha = if ($apObj.PSObject.Properties['gitSha']) { [string]$apObj.gitSha } else { '' }
                        }
                    }
                    if (-not $manBackendDig -or -not $manFrontendDig) {
                        if (-not (Test-Path -LiteralPath $releaseManifestPath -PathType Leaf)) {
                            throw "Missing container(s) detected on cold boot and no verified release manifest or active-release pointer found."
                        }
                        $manObj = Get-Content -LiteralPath $releaseManifestPath -Raw | ConvertFrom-Json
                        $manBackendDig = if ($manObj.backend.digest) { [string]$manObj.backend.digest } else { '' }
                        $manFrontendDig = if ($manObj.frontend.digest) { [string]$manObj.frontend.digest } else { '' }
                        $manGitSha = if ($manObj.PSObject.Properties['gitSha']) { [string]$manObj.gitSha } else { '' }
                    }
                    $beRepo = [string]$LoadedWatchdogSpec['services']['backend']['repository']
                    $feRepo = [string]$LoadedWatchdogSpec['services']['frontend']['repository']
                    if (-not $manBackendDig -or -not $manFrontendDig) {
                        throw "Release manifest lacks immutable backend/frontend digests for missing container recovery."
                    }
                    $WatchdogContext['BackendImage'] = "${beRepo}@${manBackendDig}"
                    $WatchdogContext['FrontendImage'] = "${feRepo}@${manFrontendDig}"
                    $WatchdogContext['GitSha'] = $manGitSha
                    Write-SanitizedLog -Message "Recreating missing non-DB containers strictly from immutable manifest/pointer digests..." -Level "WARN"
                    [void](Deploy-GmsDockerCliServices -Context $WatchdogContext)
                }
            }
            if ($EffectiveRequireNginx -and $LoadedWatchdogSpec['services'].Contains('nginx-proxy')) {
                $ngAll = @(Get-GmsDockerCliServiceContainerIds -Context $WatchdogContext -ServiceName 'nginx-proxy' -IncludeStopped)
                $ngRun = @(Get-GmsDockerCliServiceContainerIds -Context $WatchdogContext -ServiceName 'nginx-proxy')
                if ($ngAll.Count -gt 0 -and $ngRun.Count -eq 0) {
                    $ngStartRes = Invoke-GmsDockerCliResult -Args @('start', [string]$LoadedWatchdogSpec['services']['nginx-proxy']['containerName']) -TimeoutMs 30000
                    if ($ngStartRes.ExitCode -ne 0) {
                        Write-SanitizedLog -Message "Nginx start returned Exit=$($ngStartRes.ExitCode): $(ConvertTo-GmsRedactedDiagnostic -Text $ngStartRes.Stderr.Trim())" -Level "WARN"
                    }
                }
            }
        }

        [void](Test-GmsDockerCliHealth -Context $WatchdogContext -RequireFrontend:$RequireFrontend -RequireNginx:$EffectiveRequireNginx)
        Write-SanitizedLog -Message "DockerCli Watchdog verification PASSED in $($OverallTimer.Elapsed.TotalSeconds) seconds." -Level "SUCCESS"
        exit 0
    }

    # --- Spec-Driven Compose Runtime Path (Group `aplikasigatemanagementsystem`, zero postgres/nginx recreation) ---
    if ($UseSpecDrivenCompose) {
        [void](Assert-GmsComposePreflight -Context $WatchdogContext -SkipCredentialCheck:$VerifyOnlyFromOrchestrator)

        if (-not $VerifyOnlyFromOrchestrator) {
            Write-SanitizedLog -Message "Checking stopped/missing GMS Production containers in Spec-Driven Compose cold-boot recovery mode..." -Level "INFO"
            $releaseManifestPath = if (-not [string]::IsNullOrWhiteSpace($ActiveReleaseManifestPath)) {
                [System.IO.Path]::GetFullPath($ActiveReleaseManifestPath)
            } else {
                Join-Path $EffectiveStateRoot "deploy\releases\stable.json"
            }
            if (-not (Test-Path -LiteralPath $releaseManifestPath -PathType Leaf)) {
                $releaseManifestPath = Join-Path $EffectiveStateRoot "deploy\release_manifest.json"
            }
            $activePointerPath = if (-not [string]::IsNullOrWhiteSpace($ActiveReleasePointerPath)) {
                [System.IO.Path]::GetFullPath($ActiveReleasePointerPath)
            } else {
                Join-Path $EffectiveStateRoot "state\active-release.json"
            }

            $pgIds = @(Get-GmsDockerCliServiceContainerIds -Context $WatchdogContext -ServiceName 'postgres' -IncludeStopped)
            $pgRunning = @(Get-GmsDockerCliServiceContainerIds -Context $WatchdogContext -ServiceName 'postgres')
            if ($pgIds.Count -gt 0 -and $pgRunning.Count -eq 0) {
                $pgCname = [string]$LoadedWatchdogSpec['services']['postgres']['containerName']
                Write-SanitizedLog -Message "Starting existing stopped PostgreSQL container [$pgCname]..." -Level "INFO"
                $pgStartRes = Invoke-GmsDockerCliResult -Args @('start', $pgCname) -TimeoutMs 60000
                if ($pgStartRes.ExitCode -ne 0) {
                    Write-SanitizedLog -Message "PostgreSQL start returned Exit=$($pgStartRes.ExitCode): $(ConvertTo-GmsRedactedDiagnostic -Text $pgStartRes.Stderr.Trim())" -Level "WARN"
                }
            }

            $needComposeRecover = $false
            foreach ($svcNeed in @('backend', 'frontend')) {
                $scName = [string]$LoadedWatchdogSpec['services'][$svcNeed]['containerName']
                $allIds = @(Get-GmsDockerCliServiceContainerIds -Context $WatchdogContext -ServiceName $svcNeed -IncludeStopped)
                $runIds = @(Get-GmsDockerCliServiceContainerIds -Context $WatchdogContext -ServiceName $svcNeed)
                if ($allIds.Count -gt 0 -and $runIds.Count -eq 0) {
                    $lblProj = (Invoke-GmsDockerCliResult -Args @('inspect', '--format', '{{index .Config.Labels "com.docker.compose.project"}}', $scName) -TimeoutMs 10000).Stdout.Trim()
                    if ($lblProj -ne $ProjectName) {
                        $needComposeRecover = $true
                    } else {
                        Write-SanitizedLog -Message "Starting stopped Compose container [$scName]..." -Level "INFO"
                        $svcStartRes = Invoke-GmsDockerCliResult -Args @('start', $scName) -TimeoutMs 60000
                        if ($svcStartRes.ExitCode -ne 0) {
                            Write-SanitizedLog -Message "Container [$scName] start returned Exit=$($svcStartRes.ExitCode): $(ConvertTo-GmsRedactedDiagnostic -Text $svcStartRes.Stderr.Trim())" -Level "WARN"
                        }
                    }
                } elseif ($allIds.Count -eq 0) {
                    $needComposeRecover = $true
                } else {
                    $lblProj = (Invoke-GmsDockerCliResult -Args @('inspect', '--format', '{{index .Config.Labels "com.docker.compose.project"}}', $scName) -TimeoutMs 10000).Stdout.Trim()
                    if ($lblProj -ne $ProjectName) {
                        $needComposeRecover = $true
                    }
                }
            }
            if ($needComposeRecover) {
                $manBackendDig = ""
                $manFrontendDig = ""
                $manGitSha = ""
                if (Test-Path -LiteralPath $activePointerPath -PathType Leaf) {
                    $apObj = Get-Content -LiteralPath $activePointerPath -Raw | ConvertFrom-Json
                    if ($apObj.digests.backend -and $apObj.digests.frontend) {
                        $manBackendDig = [string]$apObj.digests.backend
                        $manFrontendDig = [string]$apObj.digests.frontend
                        $manGitSha = if ($apObj.PSObject.Properties['gitSha']) { [string]$apObj.gitSha } else { '' }
                    }
                }
                if (-not $manBackendDig -or -not $manFrontendDig) {
                    if (-not (Test-Path -LiteralPath $releaseManifestPath -PathType Leaf)) {
                        throw "Missing/ungrouped container(s) detected and no verified release manifest or active-release pointer found."
                    }
                    $manObj = Get-Content -LiteralPath $releaseManifestPath -Raw | ConvertFrom-Json
                    $manBackendDig = if ($manObj.backend.digest) { [string]$manObj.backend.digest } else { '' }
                    $manFrontendDig = if ($manObj.frontend.digest) { [string]$manObj.frontend.digest } else { '' }
                    $manGitSha = if ($manObj.PSObject.Properties['gitSha']) { [string]$manObj.gitSha } else { '' }
                }
                $beRepo = [string]$LoadedWatchdogSpec['services']['backend']['repository']
                $feRepo = [string]$LoadedWatchdogSpec['services']['frontend']['repository']
                if (-not $manBackendDig -or -not $manFrontendDig) {
                    throw "Release manifest lacks immutable backend/frontend digests for Compose recovery."
                }
                $WatchdogContext['BackendImage'] = "${beRepo}@${manBackendDig}"
                $WatchdogContext['FrontendImage'] = "${feRepo}@${manFrontendDig}"
                $WatchdogContext['GitSha'] = $manGitSha
                Write-SanitizedLog -Message "Booting/grouping application containers strictly from immutable manifest/pointer digests via Compose..." -Level "WARN"
                [void](Deploy-GmsComposeServices -Context $WatchdogContext)
            }
            if ($EffectiveRequireNginx -and $LoadedWatchdogSpec['services'].Contains('nginx-proxy')) {
                $ngAll = @(Get-GmsDockerCliServiceContainerIds -Context $WatchdogContext -ServiceName 'nginx-proxy' -IncludeStopped)
                $ngRun = @(Get-GmsDockerCliServiceContainerIds -Context $WatchdogContext -ServiceName 'nginx-proxy')
                if ($ngAll.Count -gt 0 -and $ngRun.Count -eq 0) {
                    $ngStartRes = Invoke-GmsDockerCliResult -Args @('start', [string]$LoadedWatchdogSpec['services']['nginx-proxy']['containerName']) -TimeoutMs 30000
                    if ($ngStartRes.ExitCode -ne 0) {
                        Write-SanitizedLog -Message "Nginx start returned Exit=$($ngStartRes.ExitCode): $(ConvertTo-GmsRedactedDiagnostic -Text $ngStartRes.Stderr.Trim())" -Level "WARN"
                    }
                }
            }
        }

        [void](Test-GmsComposeHealth -Context $WatchdogContext -RequireFrontend:$RequireFrontend -RequireNginx:$EffectiveRequireNginx)
        Write-SanitizedLog -Message "Spec-Driven Compose Watchdog verification PASSED in $($OverallTimer.Elapsed.TotalSeconds) seconds." -Level "SUCCESS"
        exit 0
    }

    # --- Legacy Static Compose Runtime Path (explicitly retains `-p $ProjectName` on every command) ---
    Write-SanitizedLog -Message "Validating Docker Compose configuration syntax..." -Level "INFO"
    $cmpCfgRes = Invoke-GmsNativeProcess -FilePath $VerifiedDockerBin -ArgumentList @('compose', '-p', $ProjectName, '--env-file', $EnvFilePath, '-f', $ComposeFilePath, 'config', '--quiet') -TimeoutMs 30000
    if ($cmpCfgRes.ExitCode -ne 0) {
        throw "Docker Compose configuration validation failed (Exit Code $($cmpCfgRes.ExitCode)): $(ConvertTo-GmsRedactedDiagnostic -Text $cmpCfgRes.Stderr)"
    }

    if (-not $VerifyOnlyFromOrchestrator) {
        Write-SanitizedLog -Message "Deploying GMS Production containers using docker compose up -d --no-build..." -Level "INFO"
        $cmpUpRes = Invoke-GmsNativeProcess -FilePath $VerifiedDockerBin -ArgumentList @('compose', '-p', $ProjectName, '--env-file', $EnvFilePath, '-f', $ComposeFilePath, 'up', '-d', '--no-build')
        if ($cmpUpRes.ExitCode -ne 0) {
            throw "Docker Compose up failed with exit code $($cmpUpRes.ExitCode): $(ConvertTo-GmsRedactedDiagnostic -Text $cmpUpRes.Stderr)"
        }
    }

    # --- Step 6: Wait for PostgreSQL Health Readiness ---
    Write-SanitizedLog -Message "Waiting for PostgreSQL database container health readiness..." -Level "INFO"
    [bool]$PostgresHealthy = $false
    [int]$PgCheckCount = 0

    while (-not $PostgresHealthy -and $PgCheckCount -lt 20) {
        $PgCheckCount++
        [string]$PgContainerId = (Invoke-GmsNativeProcess -FilePath $VerifiedDockerBin -ArgumentList @('compose', '-p', $ProjectName, '--env-file', $EnvFilePath, '-f', $ComposeFilePath, 'ps', '-q', 'postgres') -TimeoutMs 15000).Stdout.Trim()
        
        if ($PgContainerId) {
            [string]$PgStatus = (Invoke-GmsNativeProcess -FilePath $VerifiedDockerBin -ArgumentList @('inspect', '--format', '{{.State.Health.Status}}', $PgContainerId) -TimeoutMs 15000).Stdout.Trim()
            if ($PgStatus -eq "healthy") {
                $PostgresHealthy = $true
                Write-SanitizedLog -Message "PostgreSQL database is HEALTHY." -Level "INFO"
                break
            }
        }
        Start-Sleep -Seconds 5
    }

    if (-not $PostgresHealthy) {
        throw "PostgreSQL database container failed to reach healthy state after retries."
    }

    # --- Step 7: Wait for Backend Application Endpoint Readiness ---
    Write-SanitizedLog -Message "Performing application-level readiness check on NestJS Backend (/api/health)..." -Level "INFO"
    [bool]$BackendReady = $false
    [int]$BackendCheckCount = 0

    while (-not $BackendReady -and $BackendCheckCount -lt 15) {
        $BackendCheckCount++
        try {
            [string]$BackendContainerId = (Invoke-GmsNativeProcess -FilePath $VerifiedDockerBin -ArgumentList @('compose', '-p', $ProjectName, '--env-file', $EnvFilePath, '-f', $ComposeFilePath, 'ps', '-q', 'backend') -TimeoutMs 15000).Stdout.Trim()
            if ($BackendContainerId) {
                [string]$HealthStatus = (Invoke-GmsNativeProcess -FilePath $VerifiedDockerBin -ArgumentList @('inspect', '--format', '{{.State.Health.Status}}', $BackendContainerId) -TimeoutMs 15000).Stdout.Trim()
                if ($HealthStatus -eq "healthy") {
                    $BackendReady = $true
                    Write-SanitizedLog -Message "GMS Backend NestJS service is HEALTHY." -Level "INFO"
                    break
                }
            }
        } catch {}
        Start-Sleep -Seconds 4
    }

    if (-not $BackendReady) {
        throw "GMS Backend NestJS service failed to reach healthy state after retries."
    }

    # --- Step 7b: Verify Frontend and Reverse Proxy Container Health ---
    Write-SanitizedLog -Message "Verifying Frontend and Web Gateway container health readiness..." -Level "INFO"
    [string]$FrontendContainerId = (Invoke-GmsNativeProcess -FilePath $VerifiedDockerBin -ArgumentList @('compose', '-p', $ProjectName, '--env-file', $EnvFilePath, '-f', $ComposeFilePath, 'ps', '-q', 'frontend') -TimeoutMs 15000).Stdout.Trim()
    if ($FrontendContainerId) {
        [string]$feHealth = (Invoke-GmsNativeProcess -FilePath $VerifiedDockerBin -ArgumentList @('inspect', '--format', '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}', $FrontendContainerId) -TimeoutMs 15000).Stdout.Trim()
        if ($feHealth -eq "healthy" -or $feHealth -eq "running") {
            Write-SanitizedLog -Message "GMS Frontend service is HEALTHY ($feHealth)." -Level "INFO"
        } else {
            throw "GMS Frontend service container is not healthy (Status: $feHealth)."
        }
    } elseif ($RequireFrontend) {
        throw "GMS Frontend service container was not found in compose stack."
    }

    [string]$NginxContainerId = (Invoke-GmsNativeProcess -FilePath $VerifiedDockerBin -ArgumentList @('compose', '-p', $ProjectName, '--env-file', $EnvFilePath, '-f', $ComposeFilePath, 'ps', '-q', 'nginx-proxy') -TimeoutMs 15000).Stdout.Trim()
    if (-not $NginxContainerId) {
        $NginxContainerId = (Invoke-GmsNativeProcess -FilePath $VerifiedDockerBin -ArgumentList @('compose', '-p', $ProjectName, '--env-file', $EnvFilePath, '-f', $ComposeFilePath, 'ps', '-q', 'nginx') -TimeoutMs 15000).Stdout.Trim()
    }
    if ($NginxContainerId) {
        [string]$ngHealth = (Invoke-GmsNativeProcess -FilePath $VerifiedDockerBin -ArgumentList @('inspect', '--format', '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}', $NginxContainerId) -TimeoutMs 15000).Stdout.Trim()
        if ($ngHealth -eq "healthy" -or $ngHealth -eq "running") {
            Write-SanitizedLog -Message "GMS Nginx reverse proxy service is HEALTHY ($ngHealth)." -Level "INFO"
        } else {
            throw "GMS Nginx reverse proxy container is not healthy (Status: $ngHealth)."
        }
    } elseif ($EffectiveRequireNginx) {
        throw "GMS Nginx reverse proxy container was not found in compose stack."
    }

    # --- Step 7c: Backend /api/health Direct HTTP Smoke Check ---
    Write-SanitizedLog -Message "Performing application HTTP readiness check on /api/health directly to backend..." -Level "INFO"
    $healthProbeScript = @"
const http = require('http');
const port = process.env.PORT || 3001;
const req = http.get('http://127.0.0.1:' + port + '/api/health', (res) => {
    if (res.statusCode === 200) { process.exit(0); }
    else { console.error('HTTP Health Check returned status: ' + res.statusCode); process.exit(1); }
});
req.on('error', (err) => { console.error('HTTP Health Check connection error: ' + err.message); process.exit(1); });
"@
    $healthProbeRes = Invoke-GmsNativeProcess -FilePath $VerifiedDockerBin -ArgumentList @('compose', '-p', $ProjectName, '--env-file', $EnvFilePath, '-f', $ComposeFilePath, 'exec', '-T', 'backend', 'node', '-e', $healthProbeScript) -TimeoutMs 30000
    if ($healthProbeRes.ExitCode -ne 0) {
        throw "Backend /api/health HTTP readiness probe failed: $($healthProbeRes.Stdout) $(ConvertTo-GmsRedactedDiagnostic -Text $healthProbeRes.Stderr)"
    }
    Write-SanitizedLog -Message "Backend /api/health direct HTTP probe responded 200 OK [PASS]." -Level "SUCCESS"

    # --- Step 8: HTTPS Gateway End-to-End Release Gate (P0-01 Audit Fix) ---
    if ($EffectiveRequireNginx -and $NginxContainerId) {
        Write-SanitizedLog -Message "Performing end-to-end HTTPS Gateway validation (TLS, API Routing, Frontend Proxy)..." -Level "INFO"
        
        $gwProbeScript = @"
const https = require('https');
const http = require('http');

function probe(options) {
    return new Promise((resolve, reject) => {
        const client = options.protocol === 'https:' ? https : http;
        const req = client.get(options, (res) => {
            let data = '';
            res.on('data', chunk => data += chunk);
            res.on('end', () => resolve({ statusCode: res.statusCode, data }));
        });
        req.on('error', reject);
        req.setTimeout(8000, () => {
            req.destroy();
            reject(new Error('Probe timeout for ' + options.path));
        });
    });
}

async function runProbes() {
    try {
        const healthRes = await probe({ protocol: 'https:', hostname: 'nginx-proxy', port: 443, path: '/health', rejectUnauthorized: false });
        if (healthRes.statusCode !== 200) { throw new Error('Gateway /health returned ' + healthRes.statusCode); }
        console.log('PROBE_GATEWAY_HEALTH:PASS');

        const apiRes = await probe({ protocol: 'https:', hostname: 'nginx-proxy', port: 443, path: '/api/health/readiness', rejectUnauthorized: false });
        if (apiRes.statusCode !== 200) { throw new Error('Gateway /api/health/readiness returned ' + apiRes.statusCode); }
        console.log('PROBE_GATEWAY_API_READINESS:PASS');

        const feRes = await probe({ protocol: 'https:', hostname: 'nginx-proxy', port: 443, path: '/', rejectUnauthorized: false });
        if (feRes.statusCode !== 200) { throw new Error('Gateway frontend route / returned ' + feRes.statusCode); }
        console.log('PROBE_GATEWAY_FRONTEND:PASS');

        process.exit(0);
    } catch (err) {
        console.error('GATEWAY_PROBE_ERROR: ' + err.message);
        process.exit(1);
    }
}

runProbes();
"@
        $gwRes = Invoke-GmsNativeProcess -FilePath $VerifiedDockerBin -ArgumentList @('compose', '-p', $ProjectName, '--env-file', $EnvFilePath, '-f', $ComposeFilePath, 'exec', '-T', 'backend', 'node', '-e', $gwProbeScript) -TimeoutMs 30000
        [string]$GatewaySmokeCheck = ($gwRes.Stdout + $(if ($gwRes.Stderr) { "`n" + $gwRes.Stderr } else { "" })).Trim()

        if ($gwRes.ExitCode -ne 0) {
            throw "HTTPS Gateway validation failed: $GatewaySmokeCheck"
        }
        Write-SanitizedLog -Message "HTTPS Gateway validation PASSED (TLS, API Reverse Proxy, Frontend Proxy OK)." -Level "SUCCESS"
    }

    # --- Step 9: Final Summary & Verification Report ---
    Write-SanitizedLog -Message "GMS Production Auto-Recovery Watchdog completed SUCCESSFULLY in $($OverallTimer.Elapsed.TotalSeconds) seconds." -Level "SUCCESS"
    exit 0

} catch {
    [string]$ErrMsg = $_.Exception.Message
    Write-SanitizedLog -Message "GMS Production Auto-Recovery FAILED: $ErrMsg" -Level "ERROR"
    exit 1
} finally {
    if ($script:WatchdogLockHandle) {
        Exit-GmsDeploymentLock -LockHandle $script:WatchdogLockHandle
        $script:WatchdogLockHandle = $null
    }
    if ($Mutex) {
        $Mutex.ReleaseMutex()
        $Mutex.Dispose()
    }
}
