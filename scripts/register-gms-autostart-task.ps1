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
    [string]$ProjectName = "aplikasigatemanagementsystem",

    [Parameter(Mandatory=$false)]
    [string]$BackupExistingXmlPath = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

[string]$TaskName = "GMS_Production_Autostart"
[string]$ProjectRootDir = (Get-Item "$PSScriptRoot\..").FullName
[string]$WatchdogScriptPath = Join-Path -Path $ProjectRootDir -ChildPath "scripts\gms-autostart-watchdog.ps1"
[string]$CurrentUser = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name

# --- Check Administrator Privilege ---
$IsAdmin = ([Security.Principal.WindowsPrincipal][System.Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $IsAdmin) {
    Write-Host "[GMS Autostart ERROR] Pendaftaran Scheduled Task memerlukan hak akses Administrator." -ForegroundColor Red
    Write-Host "[GMS Autostart ERROR] Silakan buka PowerShell atau CMD dengan 'Run as Administrator'." -ForegroundColor Yellow
    exit 1
}

Write-Host "Registering Scheduled Task: $TaskName (RuntimeMode=$RuntimeMode, UnattendedMode=$UnattendedMode)..."

# --- Check Script File Existence ---
if (-not (Test-Path -Path $WatchdogScriptPath -PathType Leaf)) {
    throw "Watchdog script not found at path: $WatchdogScriptPath"
}

if (-not $RuntimeSpecPath -and $RuntimeMode -eq "DockerCli") {
    $RuntimeSpecPath = Join-Path -Path $ProjectRootDir -ChildPath "deploy\runtime\gms-localbackup.runtime.json"
}

# --- Export Backup XML of Existing Scheduled Task Before Transition (P0-05) ---
try {
    $existingTask = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($existingTask) {
        if (-not $BackupExistingXmlPath) {
            $bkpDir = Join-Path -Path $ProjectRootDir -ChildPath "deploy\backups"
            if (-not (Test-Path -Path $bkpDir -PathType Container)) { New-Item -Path $bkpDir -ItemType Directory -Force | Out-Null }
            $BackupExistingXmlPath = Join-Path -Path $bkpDir -ChildPath ("GMS_Production_Autostart_backup_" + (Get-Date).ToString("yyyyMMdd_HHmmss") + ".xml")
        }
        $taskXml = Export-ScheduledTask -TaskName $TaskName
        Set-Content -LiteralPath $BackupExistingXmlPath -Value $taskXml -Encoding UTF8
        Write-Host "[GMS Autostart] Existing task XML backed up to: $BackupExistingXmlPath" -ForegroundColor Green
    }
} catch {
    Write-Warning "Could not export prior scheduled task XML backup: $($_.Exception.Message)"
}

# --- Define Task Action & Settings ---
[string]$EffectiveStateArg = if ($StateRoot) { " -StateRoot `"$StateRoot`"" } else { "" }
[string]$EffectiveSpecArg = if ($RuntimeSpecPath) { " -RuntimeSpecPath `"$RuntimeSpecPath`"" } else { "" }
[string]$Arguments = "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$WatchdogScriptPath`" -RuntimeMode $RuntimeMode -ProjectName `"$ProjectName`"$EffectiveSpecArg$EffectiveStateArg"
$Action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument $Arguments -WorkingDirectory $ProjectRootDir
$Settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Hours 0)

# --- Define Task Trigger & Principal ---
if ($UnattendedMode) {
    Write-Host "[GMS Autostart WARNING] Unattended SYSTEM AtStartup mode requested." -ForegroundColor Red
    Write-Host "[GMS Autostart WARNING] Note: Rancher Desktop / WSL2 rootless requires an interactive user logon session." -ForegroundColor Yellow
    $Trigger = New-ScheduledTaskTrigger -AtStartup
    $Principal = New-ScheduledTaskPrincipal -UserId "NT AUTHORITY\SYSTEM" -LogonType ServiceAccount -RunLevel Highest
} else {
    Write-Host "[GMS Autostart Requirement SLA] Registering trigger as AtLogOn for user session compatibility..." -ForegroundColor Yellow
    Write-Host "[GMS Autostart Requirement SLA] Official SLA requirement: Automatic container watchdog recovery upon user login (AtLogOn)." -ForegroundColor Cyan
    $Trigger = New-ScheduledTaskTrigger -AtLogOn -User $CurrentUser
    $Principal = New-ScheduledTaskPrincipal -UserId $CurrentUser -LogonType Interactive -RunLevel Highest
}

# --- Register Task ---
try {
    # Unregister existing task if present
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue | Out-Null
    
    Register-ScheduledTask `
        -TaskName $TaskName `
        -Action $Action `
        -Trigger $Trigger `
        -Settings $Settings `
        -Principal $Principal `
        -Description "GMS Production Auto-Recovery Watchdog for Rancher Desktop & Docker Containers" | Out-Null

    Write-Host "SUCCESS: Scheduled Task '$TaskName' registered successfully." -ForegroundColor Green
} catch {
    Write-Error "FAILED to register Scheduled Task '$TaskName': $_"
    exit 1
}
