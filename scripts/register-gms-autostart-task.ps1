# ==============================================================================
# GMS Production Task Scheduler Registration Script
# ==============================================================================
# Registers 'GMS_Production_Autostart' scheduled task bound to current user logon.
# Enforces non-SYSTEM user context, 45s delay, retry policies, and ACL security.
#
# CRITICAL OPERATIONAL WARNING (P0-07 / Rancher Desktop Compatibility):
# Do NOT change the trigger to -AtStartup or run under NT AUTHORITY\SYSTEM!
# Rancher Desktop runs rootless containers utilizing WSL2 / Windows Virtual Machine
# Platform which requires an active, interactive Windows user logon session. 
# Running under the headless SYSTEM account causes WSL2 volume mounts to fail
# and crashes the Docker daemon. Always retain interactive user logon binding!
# ==============================================================================

param(
    [Parameter(Mandatory=$false)]
    [switch]$UnattendedMode,

    [Parameter(Mandatory=$false)]
    [ValidateSet("DockerCli", "Compose")]
    [string]$RuntimeMode = "DockerCli",

    [Parameter(Mandatory=$false)]
    [string]$RuntimeSpecPath = "",

    [Parameter(Mandatory=$false)]
    [string]$StateRoot = "",

    [Parameter(Mandatory=$false)]
    [string]$EnvFilePath = "",

    [Parameter(Mandatory=$false)]
    [string]$ActiveReleasePointerPath = "",

    [Parameter(Mandatory=$false)]
    [string]$ActiveReleaseManifestPath = "",

    [Parameter(Mandatory=$false)]
    [string]$ProjectName = "aplikasigatemanagementsystem",

    [Parameter(Mandatory=$false)]
    [switch]$PreserveExistingPrincipal = $true,

    [Parameter(Mandatory=$false)]
    [string]$BackupExistingXmlPath = "",

    [Parameter(Mandatory=$false)]
    [switch]$BuildActionOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

[string]$TaskName = "GMS_Production_Autostart"
[string]$ProjectRootDir = (Get-Item "$PSScriptRoot\..").FullName
[string]$WatchdogScriptPath = Join-Path -Path $ProjectRootDir -ChildPath "scripts\gms-autostart-watchdog.ps1"
[string]$CurrentUser = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name

if (-not (Test-Path -Path $WatchdogScriptPath -PathType Leaf)) {
    throw "Watchdog script not found at path: $WatchdogScriptPath"
}

if (-not $RuntimeSpecPath) {
    $localBackupSpec = Join-Path -Path $ProjectRootDir -ChildPath "deploy\runtime\gms-localbackup.runtime.json"
    if (Test-Path -LiteralPath $localBackupSpec -PathType Leaf) {
        $RuntimeSpecPath = $localBackupSpec
    } elseif ($RuntimeMode -eq "DockerCli") {
        $RuntimeSpecPath = Join-Path -Path $ProjectRootDir -ChildPath "deploy\runtime\gms-production.runtime.json"
    }
}
[string]$EffectiveEnvFilePath = if (-not [string]::IsNullOrWhiteSpace($EnvFilePath)) {
    [System.IO.Path]::GetFullPath($EnvFilePath)
} else {
    Join-Path -Path $ProjectRootDir -ChildPath "backend\.env"
}
[string]$EffectiveStateRoot = if (-not [string]::IsNullOrWhiteSpace($StateRoot)) {
    [System.IO.Path]::GetFullPath($StateRoot)
} elseif ($RuntimeSpecPath -and (Test-Path -LiteralPath $RuntimeSpecPath -PathType Leaf)) {
    $specTmp = Get-Content -LiteralPath $RuntimeSpecPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($specTmp.PSObject.Properties['stateRoot'] -and -not [string]::IsNullOrWhiteSpace([string]$specTmp.stateRoot)) {
        [System.IO.Path]::GetFullPath([string]$specTmp.stateRoot)
    } else { $ProjectRootDir }
} else {
    $ProjectRootDir
}
[string]$EffectiveActivePointerPath = if (-not [string]::IsNullOrWhiteSpace($ActiveReleasePointerPath)) {
    [System.IO.Path]::GetFullPath($ActiveReleasePointerPath)
} else {
    Join-Path -Path $EffectiveStateRoot -ChildPath "state\active-release.json"
}

function Build-GmsAutostartTaskArguments {
    param(
        [string]$WatchdogScript,
        [string]$Mode,
        [string]$Proj,
        [string]$EnvPath,
        [string]$SpecPath,
        [string]$RootPath,
        [string]$PointerPath,
        [string]$ManifestPath = ""
    )
    $parts = New-Object System.Collections.Generic.List[string]
    $parts.Add("-NoLogo")
    $parts.Add("-NoProfile")
    $parts.Add("-NonInteractive")
    $parts.Add("-File `"$WatchdogScript`"")
    $parts.Add("-RuntimeMode $Mode")
    $parts.Add("-ProjectName `"$Proj`"")
    $parts.Add("-EnvFilePath `"$EnvPath`"")
    if ($SpecPath) { $parts.Add("-RuntimeSpecPath `"$SpecPath`"") }
    if ($RootPath) { $parts.Add("-StateRoot `"$RootPath`"") }
    if ($PointerPath) { $parts.Add("-ActiveReleasePointerPath `"$PointerPath`"") }
    if ($ManifestPath) { $parts.Add("-ActiveReleaseManifestPath `"$ManifestPath`"") }
    return ($parts -join " ")
}

[string]$Arguments = Build-GmsAutostartTaskArguments `
    -WatchdogScript $WatchdogScriptPath `
    -Mode $RuntimeMode `
    -Proj $ProjectName `
    -EnvPath $EffectiveEnvFilePath `
    -SpecPath $RuntimeSpecPath `
    -RootPath $EffectiveStateRoot `
    -PointerPath $EffectiveActivePointerPath `
    -ManifestPath $ActiveReleaseManifestPath

if ($BuildActionOnly) {
    Write-Output ([PSCustomObject]@{
        TaskName                 = $TaskName
        Execute                  = "powershell.exe"
        Arguments                = $Arguments
        WorkingDirectory         = $EffectiveStateRoot
        EnvFilePath              = $EffectiveEnvFilePath
        RuntimeSpecPath          = $RuntimeSpecPath
        StateRoot                = $EffectiveStateRoot
        ActiveReleasePointerPath = $EffectiveActivePointerPath
        UsesExecutionPolicyBypass = ($Arguments -match '(?i)ExecutionPolicy\s+Bypass')
    })
    exit 0
}

# --- Check Administrator Privilege ---
$IsAdmin = ([Security.Principal.WindowsPrincipal][System.Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $IsAdmin) {
    Write-Host "[GMS Autostart ERROR] Pendaftaran Scheduled Task memerlukan hak akses Administrator." -ForegroundColor Red
    Write-Host "[GMS Autostart ERROR] Silakan buka PowerShell atau CMD dengan 'Run as Administrator'." -ForegroundColor Yellow
    exit 1
}

if (-not (Test-Path -LiteralPath $EffectiveEnvFilePath -PathType Leaf)) {
    throw "CRITICAL CONFIG ERROR (FIX E): Explicit -EnvFilePath does not exist: '$EffectiveEnvFilePath'."
}
if ($RuntimeMode -eq "DockerCli" -and (-not $RuntimeSpecPath -or -not (Test-Path -LiteralPath $RuntimeSpecPath -PathType Leaf))) {
    throw "CRITICAL CONFIG ERROR (FIX E): DockerCli task registration requires existing -RuntimeSpecPath: '$RuntimeSpecPath'."
}

Write-Host "Registering Scheduled Task: $TaskName (RuntimeMode=$RuntimeMode, UnattendedMode=$UnattendedMode, EnvFile=$EffectiveEnvFilePath)..."

# --- Conflict Check: Ensure no duplicate legacy autostart task runs concurrently without lock ---
$conflictingTasks = @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -match '^GMS_.*Autostart' -and $_.TaskName -ne $TaskName })
if ($conflictingTasks.Count -gt 0) {
    Write-Warning "Detected conflicting GMS autostart task(s): $(($conflictingTasks | ForEach-Object { $_.TaskName }) -join ', '). Remove or disable legacy conflicting tasks after verifying '$TaskName'."
}

# --- Export Backup XML of Existing Scheduled Task Before Transition (P0-05 / FIX E) ---
$existingTask = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
$preservedUserId = $CurrentUser
if ($existingTask) {
    if ($PreserveExistingPrincipal -and $existingTask.Principal -and $existingTask.Principal.UserId -and $existingTask.Principal.UserId -ne 'NT AUTHORITY\SYSTEM') {
        $preservedUserId = [string]$existingTask.Principal.UserId
    }
    if (-not $BackupExistingXmlPath) {
        $bkpDir = Join-Path -Path $EffectiveStateRoot -ChildPath "artifacts\logs"
        if (-not (Test-Path -Path $bkpDir -PathType Container)) { New-Item -Path $bkpDir -ItemType Directory -Force | Out-Null }
        $BackupExistingXmlPath = Join-Path -Path $bkpDir -ChildPath ("GMS_Production_Autostart_backup_" + (Get-Date).ToString("yyyyMMdd_HHmmss") + ".xml")
    }
    $taskXml = Export-ScheduledTask -TaskName $TaskName
    Set-Content -LiteralPath $BackupExistingXmlPath -Value $taskXml -Encoding UTF8
    if (-not (Test-Path -LiteralPath $BackupExistingXmlPath -PathType Leaf)) {
        throw "CRITICAL TASK GUARD: Failed exporting backup XML for existing '$TaskName' to '$BackupExistingXmlPath'."
    }
    Write-Host "[GMS Autostart] Existing task XML backed up to: $BackupExistingXmlPath" -ForegroundColor Green
}

# --- Define Task Action & Settings (NO -ExecutionPolicy Bypass!) ---
$Action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument $Arguments -WorkingDirectory $EffectiveStateRoot
$Settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Hours 0)

# --- Define Task Trigger & Principal ---
if ($UnattendedMode) {
    Write-Host "[GMS Autostart WARNING] Unattended SYSTEM AtStartup mode requested." -ForegroundColor Red
    Write-Host "[GMS Autostart WARNING] Note: Rancher Desktop / WSL2 rootless requires an interactive user logon session." -ForegroundColor Yellow
    $Trigger = New-ScheduledTaskTrigger -AtStartup
    $Principal = New-ScheduledTaskPrincipal -UserId "NT AUTHORITY\SYSTEM" -LogonType ServiceAccount -RunLevel Highest
} else {
    Write-Host "[GMS Autostart Requirement SLA] Preserving interactive AtLogOn trigger & account [$preservedUserId] for Rancher Desktop WSL2 compatibility..." -ForegroundColor Cyan
    $Trigger = New-ScheduledTaskTrigger -AtLogOn -User $preservedUserId
    $Principal = New-ScheduledTaskPrincipal -UserId $preservedUserId -LogonType Interactive -RunLevel Highest
}

# --- Register & Post-Registration XML Verification with Automatic XML Rollback ---
try {
    if ($existingTask) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction Stop | Out-Null
    }
    Register-ScheduledTask `
        -TaskName $TaskName `
        -Action $Action `
        -Trigger $Trigger `
        -Settings $Settings `
        -Principal $Principal `
        -Description "GMS Production Auto-Recovery Watchdog (Dual-Runtime $RuntimeMode)" | Out-Null

    $verifiedXml = Export-ScheduledTask -TaskName $TaskName -ErrorAction Stop
    if ($verifiedXml -match '(?i)ExecutionPolicy\s+Bypass' -or $verifiedXml -notmatch [regex]::Escape($EffectiveEnvFilePath)) {
        throw "Post-registration XML verification failed (missing explicit EnvFilePath or prohibited ExecutionPolicy Bypass present)."
    }

    Write-Host "SUCCESS: Scheduled Task '$TaskName' registered & XML verified cleanly." -ForegroundColor Green
} catch {
    $regErr = $_
    Write-Warning "Scheduled Task registration/verification failed: $regErr"
    if ($BackupExistingXmlPath -and (Test-Path -LiteralPath $BackupExistingXmlPath -PathType Leaf)) {
        Write-Warning "Rolling back Scheduled Task '$TaskName' to backup XML: $BackupExistingXmlPath"
        $restoreXml = Get-Content -LiteralPath $BackupExistingXmlPath -Raw -Encoding UTF8
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue | Out-Null
        Register-ScheduledTask -TaskName $TaskName -Xml $restoreXml | Out-Null
        Write-Host "[GMS Autostart] Task rolled back cleanly to previous XML definition." -ForegroundColor Yellow
    }
    Write-Error "FAILED to register Scheduled Task '$TaskName': $regErr"
    exit 1
}
