#Requires -Version 5.1
<#
.SYNOPSIS
    GMS Verified Local Backup Copy, Continuity Resolver, Archive Verifier & Safe GFS Retention.
.DESCRIPTION
    Version-controlled successor to Scripts-Archive/GMS-Backup-Automatic.ps1.
    - Dynamically resolves expected backend @sha256 image digest from
      <StateRoot>\state\active-release.json and <StateRoot>\deploy\release_manifest.json
      instead of hardcoding a single release digest across GMS upgrades.
    - Compatible with both Compose-grouped (`aplikasigatemanagementsystem`) and Standalone
      DockerCli `gate-system-backend` containers.
    - Action 'Run': Read-only verification + atomic staged copy of latest verified backup
      package (5 artifacts + SHA256.csv). Zero deletions, zero DB mutations, zero restarts.
    - Action 'VerifyArchive': Independent SHA-256 verification of copied BKP-* archive folders.
    - Action 'ApplyRetention': GFS retention policy (dry-run by default; requires
      -ExecuteDeletion to remove old verified folders while always preserving >= -MinKeepCount).
    - Action 'Install': Registers `GMS_Backup_Local_Copy` Scheduled Task without ExecutionPolicy Bypass.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [ValidateSet('Run', 'Install', 'VerifyArchive', 'ApplyRetention')]
    [string]$Action = 'Run',

    [Parameter(Mandatory = $false)]
    [string]$DestinationRoot = 'D:\GMS-Backup\Automatic',

    [Parameter(Mandatory = $false)]
    [string]$BackupRoot = 'D:\GMS-Backup',

    [Parameter(Mandatory = $false)]
    [string]$StateRoot = 'D:\GMS-Production',

    [Parameter(Mandatory = $false)]
    [string]$RuntimeSpecPath = '',

    [Parameter(Mandatory = $false)]
    [string]$ActiveReleasePointerPath = '',

    [Parameter(Mandatory = $false)]
    [string]$ReleaseManifestPath = '',

    [Parameter(Mandatory = $false)]
    [string]$ExpectedHostname = 'FMS-SKD',

    [Parameter(Mandatory = $false)]
    [string]$ProjectName = 'aplikasigatemanagementsystem',

    [Parameter(Mandatory = $false)]
    [string]$BackendContainerName = 'gate-system-backend',

    [Parameter(Mandatory = $false)]
    [string]$BackendRepository = 'ghcr.io/rahmatauliya10/gms-backend',

    [Parameter(Mandatory = $false)]
    [string]$ExpectedBackendImage = '',

    [Parameter(Mandatory = $false)]
    [string]$BackupVolumeName = 'aplikasigatemanagementsystem_backups_local',

    [Parameter(Mandatory = $false)]
    [string]$BackupTypeFilter = 'AUTOMATIC_6HR',

    [Parameter(Mandatory = $false)]
    [double]$MaxAgeHours = 8.0,

    [Parameter(Mandatory = $false)]
    [int]$MinAttachmentsCount = 1,

    [Parameter(Mandatory = $false)]
    [string]$TargetArchivePath = '',

    [Parameter(Mandatory = $false)]
    [int]$KeepRecentHours = 48,

    [Parameter(Mandatory = $false)]
    [int]$KeepDailyDays = 14,

    [Parameter(Mandatory = $false)]
    [int]$KeepWeeklyWeeks = 8,

    [Parameter(Mandatory = $false)]
    [int]$KeepMonthlyMonths = 6,

    [Parameter(Mandatory = $false)]
    [int]$MinKeepCount = 5,

    [Parameter(Mandatory = $false)]
    [switch]$ExecuteDeletion,

    [Parameter(Mandatory = $false)]
    [string]$InstallDir = '',

    [Parameter(Mandatory = $false)]
    [string]$TaskName = 'GMS_Backup_Local_Copy',

    [Parameter(Mandatory = $false)]
    [string]$ConfirmPhrase = '',

    [Parameter(Mandatory = $false)]
    [string]$DockerBinary = '',

    [Parameter(Mandatory = $false)]
    [switch]$SkipBinarySignatureCheck,

    [Parameter(Mandatory = $false)]
    [switch]$SkipDockerEndpointCheck,

    [Parameter(Mandatory = $false)]
    [switch]$PassThru
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$CommonModule = [System.IO.Path]::Combine($PSScriptRoot, 'runtime', 'Gms.Runtime.Common.psm1')
if (Test-Path -LiteralPath $CommonModule -PathType Leaf) {
    Import-Module $CommonModule -Force -DisableNameChecking
}

function Test-GmsSafeDirectory {
    param([Parameter(Mandatory = $true)][string]$Path)
    $item = Get-Item -LiteralPath $Path -Force
    if (-not $item.PSIsContainer -or ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
        throw "Unsafe directory or unexpected reparse point: $Path"
    }
}

function New-GmsRestrictedDirectorySecurity {
    $acl = New-Object System.Security.AccessControl.DirectorySecurity
    $acl.SetAccessRuleProtection($true, $false)
    $currentUserSid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    foreach ($s in @($currentUserSid, 'S-1-5-18', 'S-1-5-32-544') | Select-Object -Unique) {
        $rule = [System.Security.AccessControl.FileSystemAccessRule]::new(
            [System.Security.Principal.SecurityIdentifier]::new($s),
            'FullControl',
            'ContainerInherit, ObjectInherit',
            'None',
            'Allow'
        )
        $acl.AddAccessRule($rule)
    }
    return $acl
}

function Resolve-GmsBackupDockerBinary {
    param(
        [string]$ExplicitBinary,
        [switch]$SkipSig,
        [switch]$SkipEndpoint
    )
    $isWin = ([System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT)
    if ($SkipSig -and $isWin -and $ExpectedHostname -eq 'FMS-SKD') {
        throw "CRITICAL SECURITY VIOLATION: -SkipBinarySignatureCheck is prohibited for production hostname '$ExpectedHostname'."
    }
    $resolved = ''
    if (-not [string]::IsNullOrWhiteSpace($ExplicitBinary)) {
        $resolved = $ExplicitBinary
    } elseif ($isWin -and (Test-Path -LiteralPath 'C:\Program Files\Rancher Desktop\resources\resources\win32\bin\docker.exe' -PathType Leaf)) {
        $resolved = 'C:\Program Files\Rancher Desktop\resources\resources\win32\bin\docker.exe'
    } else {
        $cmd = Get-Command docker.exe -ErrorAction SilentlyContinue
        if (-not $cmd) { $cmd = Get-Command docker -ErrorAction SilentlyContinue }
        if (-not $cmd) { throw 'Docker CLI executable not found.' }
        $resolved = $cmd.Source
    }
    if (-not (Test-Path -LiteralPath $resolved -PathType Leaf)) {
        throw "Docker CLI binary missing: $resolved"
    }
    if (-not $SkipSig -and $isWin -and (Get-Command Test-GmsBinaryAuthenticodeSignature -ErrorAction SilentlyContinue)) {
        $sig = Test-GmsBinaryAuthenticodeSignature -BinaryPath $resolved
        if (-not $sig.Valid) {
            throw "Docker binary '$resolved' failed Authenticode verification (Status=$($sig.Status))."
        }
    }
    if (-not $SkipEndpoint) {
        if ($env:DOCKER_HOST -or $env:DOCKER_CONTEXT) {
            throw 'Unexpected DOCKER_HOST or DOCKER_CONTEXT override detected.'
        }
        $epOut = (& $resolved context inspect default --format '{{.Endpoints.docker.Host}}' | Out-String).Trim()
        if ($LASTEXITCODE -ne 0) {
            throw "Failed inspecting default Docker context ($LASTEXITCODE)."
        }
        if ($isWin -and $epOut -cne 'npipe:////./pipe/docker_engine') {
            throw "Unexpected Docker endpoint '$epOut' (expected npipe:////./pipe/docker_engine)."
        }
    }
    return $resolved
}

function Resolve-GmsExpectedBackendImageRef {
    param(
        [string]$ExplicitImage,
        [string]$Repo,
        [string]$StateDir,
        [string]$PointerPath,
        [string]$ManifestPath
    )
    if (-not [string]::IsNullOrWhiteSpace($ExplicitImage)) {
        if ($ExplicitImage -notmatch '^[^@\s]+@sha256:[a-fA-F0-9]{64}$') {
            throw "ExpectedBackendImage must use an immutable @sha256 digest (got '$ExplicitImage')."
        }
        return $ExplicitImage
    }

    $effPointer = if (-not [string]::IsNullOrWhiteSpace($PointerPath)) { $PointerPath } else { Join-Path $StateDir 'state/active-release.json' }
    $effManifest = if (-not [string]::IsNullOrWhiteSpace($ManifestPath)) { $ManifestPath } else { Join-Path $StateDir 'deploy/release_manifest.json' }

    $ptrDig = ''
    $manDig = ''
    $resolvedRepo = $Repo

    if (Test-Path -LiteralPath $effPointer -PathType Leaf) {
        $ptrObj = Get-Content -LiteralPath $effPointer -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($ptrObj.PSObject.Properties['digests'] -and $ptrObj.digests -and $ptrObj.digests.PSObject.Properties['backend']) {
            $ptrDig = ([string]$ptrObj.digests.backend).Trim().ToLowerInvariant()
        }
        if ($ptrDig -and $ptrDig -notmatch '^sha256:[a-f0-9]{64}$') {
            throw "Invalid backend digest format in active-release.json: '$ptrDig'."
        }
    }
    if (Test-Path -LiteralPath $effManifest -PathType Leaf) {
        $manObj = Get-Content -LiteralPath $effManifest -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($manObj.PSObject.Properties['backend'] -and $manObj.backend) {
            if ($manObj.backend.PSObject.Properties['digest']) {
                $manDig = ([string]$manObj.backend.digest).Trim().ToLowerInvariant()
            }
            if ($manObj.backend.PSObject.Properties['image'] -and -not [string]::IsNullOrWhiteSpace([string]$manObj.backend.image)) {
                $resolvedRepo = ([string]$manObj.backend.image).Split('@')[0].Trim()
            }
        }
        if ($manDig -and $manDig -notmatch '^sha256:[a-f0-9]{64}$') {
            throw "Invalid backend digest format in release_manifest.json: '$manDig'."
        }
    }

    if ($ptrDig -and $manDig -and ($ptrDig -cne $manDig)) {
        throw "CRITICAL CONTINUITY MISMATCH: active-release.json backend digest ($ptrDig) disagrees with release_manifest.json ($manDig). Resolve release metadata before copying backups."
    }
    $finalDig = if ($ptrDig) { $ptrDig } else { $manDig }
    if (-not $finalDig) {
        throw "Unable to resolve verified immutable backend digest from active-release.json ('$effPointer') or release_manifest.json ('$effManifest')."
    }
    return "${resolvedRepo}@${finalDig}"
}

function Test-GmsCopiedBackupFolder {
    param(
        [Parameter(Mandatory = $true)][string]$FolderPath,
        [Parameter(Mandatory = $false)][array]$ExpectedFiles = $null
    )
    Test-GmsSafeDirectory -Path $FolderPath
    $verifiedFiles = New-Object System.Collections.Generic.List[object]

    if ($null -eq $ExpectedFiles -or @($ExpectedFiles).Count -eq 0) {
        $csvPath = Join-Path $FolderPath 'SHA256.csv'
        if (-not (Test-Path -LiteralPath $csvPath -PathType Leaf)) {
            throw "SHA256.csv not found in archive folder '$FolderPath'."
        }
        $rows = @(Import-Csv -LiteralPath $csvPath)
        if ($rows.Count -lt 5) {
            throw "Unexpected SHA256.csv entry count ($($rows.Count)) in '$FolderPath'."
        }
        $ExpectedFiles = $rows
    }

    foreach ($f in $ExpectedFiles) {
        $fName = [string]$f.name
        $fSize = [long]$f.size
        $fHash = ([string]$f.hash).ToLowerInvariant()
        $fpath = Join-Path $FolderPath $fName
        if (-not (Test-Path -LiteralPath $fpath -PathType Leaf)) {
            throw "Copied backup artifact missing: '$fpath'."
        }
        $it = Get-Item -LiteralPath $fpath -Force
        if ($it.PSIsContainer -or ($it.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
            throw "Copied backup artifact is not a regular file: '$fpath'."
        }
        if ($it.Length -ne $fSize) {
            throw "Copied backup artifact size mismatch for '$fName' ($($it.Length) != $fSize)."
        }
        $actualHash = (Get-FileHash -LiteralPath $fpath -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actualHash -cne $fHash) {
            throw "SHA-256 verification failed for '$fName' ($actualHash != $fHash)."
        }
        $verifiedFiles.Add([PSCustomObject]@{ name = $fName; size = $fSize; hash = $actualHash })
    }
    return $verifiedFiles.ToArray()
}

$CurrentHostname = if ($env:COMPUTERNAME) { [string]$env:COMPUTERNAME } else { [System.Net.Dns]::GetHostName() }
if ($CurrentHostname -ne $ExpectedHostname) {
    throw "Hostname mismatch: current='$CurrentHostname', expected='$ExpectedHostname'."
}

if ($Action -eq 'VerifyArchive') {
    $dirsToCheck = @()
    if (-not [string]::IsNullOrWhiteSpace($TargetArchivePath)) {
        $dirsToCheck = @($TargetArchivePath)
    } else {
        Test-GmsSafeDirectory -Path $DestinationRoot
        $dirsToCheck = @(Get-ChildItem -LiteralPath $DestinationRoot -Directory | Where-Object { $_.Name -match '^BKP-\d{4}-\d{2}-\d{2}T\d{2}-\d{2}-\d{2}-\d{3}Z$' } | Sort-Object Name | ForEach-Object { $_.FullName })
    }
    if ($dirsToCheck.Count -eq 0) {
        throw 'No copied BKP-* archive folders found to verify.'
    }
    $checked = New-Object System.Collections.Generic.List[object]
    foreach ($d in $dirsToCheck) {
        $v = Test-GmsCopiedBackupFolder -FolderPath $d
        $checked.Add([ordered]@{ folder = $d; files = $v.Count; status = 'VERIFIED' })
        Write-Host "[PASS] Verified $($v.Count) file(s) in $d" -ForegroundColor Green
    }
    if ($PassThru) { Write-Output ([PSCustomObject]@{ status = 'VERIFIED'; archives = $checked.ToArray() }) }
    exit 0
}

if ($Action -eq 'ApplyRetention') {
    Test-GmsSafeDirectory -Path $DestinationRoot
    $nowUtc = (Get-Date).ToUniversalTime()
    $allSubdirs = @(Get-ChildItem -LiteralPath $DestinationRoot -Directory | Sort-Object Name)
    $partialDirs = @($allSubdirs | Where-Object { $_.Name -like '.partial-*' } | ForEach-Object { $_.FullName })

    $verifiedEntries = New-Object System.Collections.Generic.List[object]
    $skippedEntries = New-Object System.Collections.Generic.List[object]
    foreach ($dir in $allSubdirs) {
        if ($dir.Name -like '.partial-*') { continue }
        if ($dir.Name -notmatch '^BKP-(\d{4}-\d{2}-\d{2})T(\d{2})-(\d{2})-(\d{2})-(\d{3})Z$') {
            $skippedEntries.Add([ordered]@{ folder = $dir.FullName; reason = 'NonStandardName' })
            continue
        }
        $tsIso = "$($Matches[1])T$($Matches[2]):$($Matches[3]):$($Matches[4]).$($Matches[5])Z"
        [datetime]$dtUtc = [datetime]::MinValue
        if (-not [datetime]::TryParse($tsIso, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal, [ref]$dtUtc)) {
            $skippedEntries.Add([ordered]@{ folder = $dir.FullName; reason = 'UnparseableTimestamp' })
            continue
        }
        try {
            [void](Test-GmsCopiedBackupFolder -FolderPath $dir.FullName)
            $verifiedEntries.Add([PSCustomObject]@{
                Name      = $dir.Name
                FullName  = $dir.FullName
                Timestamp = $dtUtc
            })
        } catch {
            $skippedEntries.Add([ordered]@{ folder = $dir.FullName; reason = $_.Exception.Message })
        }
    }

    $sortedDesc = @($verifiedEntries | Sort-Object Timestamp -Descending)
    $keepSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

    # 1. Always preserve at least MinKeepCount newest verified packages
    for ($i = 0; $i -lt [Math]::Min($MinKeepCount, $sortedDesc.Count); $i++) {
        [void]$keepSet.Add($sortedDesc[$i].FullName)
    }

    # 2. Keep all within KeepRecentHours
    $recentCutoff = $nowUtc.AddHours(-1 * [Math]::Abs($KeepRecentHours))
    $dailyCutoff  = $nowUtc.AddDays(-1 * [Math]::Abs($KeepDailyDays))
    $weeklyCutoff = $nowUtc.AddDays(-7 * [Math]::Abs($KeepWeeklyWeeks))
    $monthlyCutoff = $nowUtc.AddMonths(-1 * [Math]::Abs($KeepMonthlyMonths))

    $dailySeen   = @{}
    $weeklySeen  = @{}
    $monthlySeen = @{}
    $cal = [System.Globalization.CultureInfo]::InvariantCulture.Calendar

    foreach ($item in $sortedDesc) {
        if ($item.Timestamp -ge $recentCutoff) {
            [void]$keepSet.Add($item.FullName)
        }
        if ($item.Timestamp -ge $dailyCutoff) {
            $dayKey = $item.Timestamp.ToString('yyyy-MM-dd')
            if (-not $dailySeen.ContainsKey($dayKey)) {
                $dailySeen[$dayKey] = $true
                [void]$keepSet.Add($item.FullName)
            }
        }
        if ($item.Timestamp -ge $weeklyCutoff) {
            $wk = $cal.GetWeekOfYear($item.Timestamp, [System.Globalization.CalendarWeekRule]::FirstFourDayWeek, [System.DayOfWeek]::Monday)
            $wkKey = "{0}-W{1:D2}" -f $item.Timestamp.Year, $wk
            if (-not $weeklySeen.ContainsKey($wkKey)) {
                $weeklySeen[$wkKey] = $true
                [void]$keepSet.Add($item.FullName)
            }
        }
        if ($item.Timestamp -ge $monthlyCutoff) {
            $mKey = $item.Timestamp.ToString('yyyy-MM')
            if (-not $monthlySeen.ContainsKey($mKey)) {
                $monthlySeen[$mKey] = $true
                [void]$keepSet.Add($item.FullName)
            }
        }
    }

    $keptList = New-Object System.Collections.Generic.List[string]
    $pruneCandidates = New-Object System.Collections.Generic.List[string]
    $deletedList = New-Object System.Collections.Generic.List[string]

    foreach ($item in $sortedDesc) {
        if ($keepSet.Contains($item.FullName)) {
            $keptList.Add($item.FullName)
        } else {
            $pruneCandidates.Add($item.FullName)
            if ($ExecuteDeletion) {
                Remove-Item -LiteralPath $item.FullName -Recurse -Force
                $deletedList.Add($item.FullName)
            }
        }
    }

    $summary = [PSCustomObject]@{
        dryRun           = (-not [bool]$ExecuteDeletion)
        verifiedTotal    = $sortedDesc.Count
        keptCount        = $keptList.Count
        pruneCandidates  = $pruneCandidates.ToArray()
        deletedCount     = $deletedList.Count
        deleted          = $deletedList.ToArray()
        skippedUnverified = $skippedEntries.ToArray()
        stalePartialDirs = $partialDirs
    }
    Write-Host ($summary | ConvertTo-Json -Depth 6)
    exit 0
}

if ($Action -eq 'Install') {
    $IsAdmin = ([Security.Principal.WindowsPrincipal][System.Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $IsAdmin) {
        throw 'GMS backup task installation requires Administrator privileges.'
    }
    $effInstallDir = if (-not [string]::IsNullOrWhiteSpace($InstallDir)) { $InstallDir } else { Join-Path $env:ProgramFiles 'GMS-Backup-Automatic' }
    $installedScript = Join-Path $effInstallDir 'backup-gms-local-copy.ps1'

    $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    $auto = Get-ScheduledTask -TaskName 'GMS_Production_Autostart' -TaskPath '\' -ErrorAction Stop
    if (-not $auto.Settings.Enabled -or $auto.Principal.LogonType -ne 'Interactive') {
        throw 'GMS_Production_Autostart task is not enabled or lacks Interactive logon.'
    }
    $account = [string]$auto.Principal.UserId
    $sid = if ($account -match '^S-1-') { $account } else {
        ([System.Security.Principal.NTAccount]::new($account)).Translate([System.Security.Principal.SecurityIdentifier]).Value
    }
    if ($sid -ne $identity.User.Value) {
        throw "Run installation under the interactive GMS Windows account ($account)."
    }
    if ($ConfirmPhrase -cne 'JADWAL-GMS') {
        if ((Read-Host 'Type JADWAL-GMS to register or update GMS_Backup_Local_Copy') -cne 'JADWAL-GMS') {
            Write-Host 'Cancelled'
            exit 0
        }
    }

    $acl = New-GmsRestrictedDirectorySecurity
    [System.IO.Directory]::CreateDirectory($effInstallDir, $acl) | Out-Null
    Copy-Item -LiteralPath $PSCommandPath -Destination $installedScript -Force
    if ((Get-FileHash -LiteralPath $installedScript -Algorithm SHA256).Hash -ne (Get-FileHash -LiteralPath $PSCommandPath -Algorithm SHA256).Hash) {
        throw 'Installed backup script SHA-256 verification failed.'
    }

    $exe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $argsList = @(
        '-NoLogo', '-NoProfile', '-NonInteractive',
        '-File', ('"' + $installedScript + '"'),
        '-Action', 'Run',
        '-StateRoot', ('"' + $StateRoot + '"'),
        '-DestinationRoot', ('"' + $DestinationRoot + '"'),
        '-BackupRoot', ('"' + $BackupRoot + '"'),
        '-ExpectedHostname', ('"' + $ExpectedHostname + '"')
    )
    if ($RuntimeSpecPath) { $argsList += @('-RuntimeSpecPath', ('"' + $RuntimeSpecPath + '"')) }
    $argsText = ($argsList -join ' ')

    $taskAction = New-ScheduledTaskAction -Execute $exe -Argument $argsText -WorkingDirectory $effInstallDir
    $hourly = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(10) -RepetitionInterval (New-TimeSpan -Hours 1)
    $logon = New-ScheduledTaskTrigger -AtLogOn -User $identity.Name
    $principal = New-ScheduledTaskPrincipal -UserId $identity.Name -LogonType Interactive -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 20) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries

    if (Get-ScheduledTask -TaskName $TaskName -TaskPath '\' -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false | Out-Null
    }
    Register-ScheduledTask -TaskName $TaskName -TaskPath '\' -Action $taskAction -Trigger @($hourly, $logon) -Principal $principal -Settings $settings -Description 'GMS verified local backup copy (dynamic release digest; zero DB mutation or implicit deletion)' | Out-Null
    $verifiedTask = Get-ScheduledTask -TaskName $TaskName -TaskPath '\' -ErrorAction Stop
    if (-not $verifiedTask.Settings.Enabled -or $verifiedTask.Actions[0].Arguments -match '(?i)ExecutionPolicy\s+Bypass') {
        Disable-ScheduledTask -TaskName $TaskName -TaskPath '\' | Out-Null
        throw 'Post-registration backup task verification failed.'
    }
    Write-Host "TASK REGISTERED [PASS]: $TaskName" -ForegroundColor Green
    exit 0
}

# --- Action: Run (Verified Non-Destructive Copy) ---
$effStateRoot = $StateRoot
if (-not [string]::IsNullOrWhiteSpace($RuntimeSpecPath) -and (Test-Path -LiteralPath $RuntimeSpecPath -PathType Leaf)) {
    try {
        $specObj = Get-Content -LiteralPath $RuntimeSpecPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($specObj.PSObject.Properties['stateRoot'] -and -not [string]::IsNullOrWhiteSpace([string]$specObj.stateRoot) -and -not $PSBoundParameters.ContainsKey('StateRoot')) {
            $effStateRoot = [string]$specObj.stateRoot
        }
        if ($specObj.PSObject.Properties['projectName'] -and -not [string]::IsNullOrWhiteSpace([string]$specObj.projectName) -and -not $PSBoundParameters.ContainsKey('ProjectName')) {
            $ProjectName = [string]$specObj.projectName
        }
        if ($specObj.PSObject.Properties['services'] -and $specObj.services.PSObject.Properties['backend'] -and $specObj.services.backend.PSObject.Properties['containerName'] -and -not $PSBoundParameters.ContainsKey('BackendContainerName')) {
            $BackendContainerName = [string]$specObj.services.backend.containerName
        }
        if ($specObj.PSObject.Properties['services'] -and $specObj.services.PSObject.Properties['backend'] -and $specObj.services.backend.PSObject.Properties['repository'] -and -not $PSBoundParameters.ContainsKey('BackendRepository')) {
            $BackendRepository = [string]$specObj.services.backend.repository
        }
        if ($specObj.PSObject.Properties['volumes'] -and $specObj.volumes.PSObject.Properties['backups_local_backend'] -and -not $PSBoundParameters.ContainsKey('BackupVolumeName')) {
            $BackupVolumeName = [string]$specObj.volumes.backups_local_backend.source
        }
    } catch {}
}

$docker = Resolve-GmsBackupDockerBinary -ExplicitBinary $DockerBinary -SkipSig:$SkipBinarySignatureCheck -SkipEndpoint:$SkipDockerEndpointCheck
$expectedImageRef = Resolve-GmsExpectedBackendImageRef -ExplicitImage $ExpectedBackendImage -Repo $BackendRepository -StateDir $effStateRoot -PointerPath $ActiveReleasePointerPath -ManifestPath $ReleaseManifestPath
$expectedDigestPart = ($expectedImageRef.Split('@')[1]).ToLowerInvariant()

function Get-GmsVerifiedBackendSourceContainer {
    $raw = & $docker --context default container inspect $BackendContainerName 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "Container inspect failed for '$BackendContainerName': $($raw | Out-String)"
    }
    $c = @(($raw -join "`n") | ConvertFrom-Json)[0]
    if ($c.Name -ne "/$BackendContainerName") {
        throw "Unexpected container name '$($c.Name)'."
    }
    $healthSt = if ($c.State.PSObject.Properties['Health'] -and $c.State.Health) { [string]$c.State.Health.Status } else { '' }
    if ($c.State.Status -ne 'running' -or $healthSt -ne 'healthy') {
        throw "Backend container '$BackendContainerName' is not healthy (status=$($c.State.Status), health=$healthSt)."
    }

    # Verify container image against resolved immutable release @sha256 digest (compatible with Compose & DockerCli)
    $imgActual = [string]$c.Config.Image
    $imgMatches = ($imgActual -ceq $expectedImageRef)
    if (-not $imgMatches) {
        $inspRaw = & $docker --context default image inspect $expectedImageRef 2>&1
        if ($LASTEXITCODE -eq 0) {
            $inspObj = @(($inspRaw -join "`n") | ConvertFrom-Json)[0]
            if ($inspObj -and ([string]$inspObj.Id -ceq [string]$c.Image) -and ($imgActual -like "*@$expectedDigestPart" -or @($inspObj.RepoDigests) -contains $expectedImageRef)) {
                $imgMatches = $true
            }
        }
    }
    if (-not $imgMatches) {
        throw "Backend image '$imgActual' does not match active verified release digest '$expectedImageRef'."
    }

    # If container carries Compose project label, verify it belongs to expected project
    if ($c.Config.Labels -and $c.Config.Labels.PSObject.Properties['com.docker.compose.project']) {
        $cProj = [string]$c.Config.Labels.'com.docker.compose.project'
        if ($cProj -cne $ProjectName) {
            throw "Backend Compose project '$cProj' does not match expected '$ProjectName'."
        }
    }

    $vols = @($c.Mounts | Where-Object { $_.Destination -eq '/app/backups/local' })
    if ($vols.Count -ne 1 -or $vols[0].Type -ne 'volume' -or $vols[0].Name -cne $BackupVolumeName) {
        throw "Backend /app/backups/local mount does not match expected volume '$BackupVolumeName'."
    }
    return [string]$c.Id
}

Test-GmsSafeDirectory -Path $BackupRoot
$sourceContainerId = Get-GmsVerifiedBackendSourceContainer
Write-Host "Inspecting verified backend source ($BackendContainerName -> $expectedImageRef) without writes..."

$probeScript = @'
const fs = require('fs');
const crypto = require('crypto');
const dir = '/app/backups/local/';
const typeFilter = process.env.GMS_BKP_TYPE_FILTER || 'AUTOMATIC_6HR';
const maxAgeHours = Number(process.env.GMS_BKP_MAX_AGE_HOURS || '8');
const minAttachments = Number(process.env.GMS_BKP_MIN_ATTACHMENTS || '1');
function check(ok, msg) { if (!ok) throw new Error(msg); }
async function inspect() {
  const list = fs.readdirSync(dir)
    .filter((x) => /^gms_\d{4}-\d{2}-\d{2}T\d{2}-\d{2}-\d{2}-\d{3}Z_manifest\.json$/.test(x))
    .sort();
  check(list.length > 0, 'No backup manifest found in /app/backups/local/');
  let name = '';
  for (const candidate of list.reverse()) {
    const info = fs.lstatSync(dir + candidate);
    check(info.isFile() && info.size > 0 && info.size < 1048576, 'Invalid manifest file');
    const meta = JSON.parse(fs.readFileSync(dir + candidate, 'utf8'));
    if (!typeFilter || meta.backupType === typeFilter) { name = candidate; break; }
  }
  check(Boolean(name), 'No matching backup of type ' + typeFilter);
  const base = name.slice(0, -14);
  const stamp = base.slice(4);
  const dateIso = stamp.replace(/T(\d\d)-(\d\d)-(\d\d)-(\d{3})Z$/, 'T$1:$2:$3.$4Z');
  const ageHrs = (Date.now() - Date.parse(dateIso)) / 3600000;
  check(Number.isFinite(ageHrs) && ageHrs >= -0.1 && ageHrs <= maxAgeHours, 'Backup age out of window (' + ageHrs + 'h > ' + maxAgeHours + 'h)');
  function statRegular(fn) {
    const s = fs.lstatSync(dir + fn);
    check(s.isFile() && s.size > 0 && s.nlink === 1, 'Invalid regular file: ' + fn);
    return s.size;
  }
  check(statRegular(name) < 1048576, 'Manifest exceeds 1 MiB');
  const buf = fs.readFileSync(dir + name);
  const m = JSON.parse(buf.toString('utf8'));
  check(m.database === 'gms' && m.backupId === 'BKP-' + stamp, 'Invalid manifest database/backupId');
  check(!typeFilter || m.backupType === typeFilter, 'Unexpected backupType ' + m.backupType);
  check(m.localStatus === 'VERIFIED' && m.dumpFormat === 'PG_CUSTOM', 'Invalid localStatus or dumpFormat');
  const r = m.reconciliation;
  check(r && Number.isSafeInteger(m.attachmentsCount) && m.attachmentsCount >= minAttachments && r.dbAttachmentCount === m.attachmentsCount && r.physicalAttachmentCount === m.attachmentsCount && r.missingAttachmentCount === 0 && r.orphanPhysicalFileCount === 0, 'Attachment reconciliation failed or below min count');
  const key = process.env.BACKUP_SIGNATURE_SECRET;
  check(key && crypto.createHmac('sha256', key).update(m.backupId + ':' + m.checksums.dump).digest('hex') === m.signature, 'Backup manifest HMAC signature mismatch');
  check(m.artifacts && m.artifacts.manifest === name, 'Manifest filename mismatch');
  const files = [{ name, size: buf.length, hash: crypto.createHash('sha256').update(buf).digest('hex') }];
  for (const [k, suffix] of Object.entries({ dump: '.dump', globals: '_globals.sql', snapshot: '_snapshot.json', attachmentsArchive: '_attachments.json' })) {
    const fn = base + suffix;
    check(m.artifacts[k] === fn, 'Artifact name mismatch for ' + k);
    const size = statRegular(fn);
    const h = crypto.createHash('sha256');
    for await (const chunk of fs.createReadStream(dir + fn)) h.update(chunk);
    const hash = h.digest('hex');
    check(hash === m.checksums[k], 'Checksum mismatch for ' + k);
    files.push({ name: fn, size, hash });
  }
  check(buf.equals(fs.readFileSync(dir + name)), 'Manifest mutated during inspection');
  console.log(JSON.stringify({ stamp, backupId: m.backupId, backupType: m.backupType, files, attachments: m.attachmentsCount }));
}
inspect().catch((e) => { console.error(e.message || e); process.exitCode = 1; });
'@

$probeOut = $probeScript | & $docker --context default exec -i -e "GMS_BKP_TYPE_FILTER=$BackupTypeFilter" -e "GMS_BKP_MAX_AGE_HOURS=$MaxAgeHours" -e "GMS_BKP_MIN_ATTACHMENTS=$MinAttachmentsCount" $sourceContainerId node '-' 2>&1
if ($LASTEXITCODE -ne 0) {
    throw "Source backup verification failed (Exit=$LASTEXITCODE): $($probeOut | Out-String)"
}
$probeJsonLine = @($probeOut | ForEach-Object { [string]$_ } | Where-Object { $_.Trim().StartsWith('{') })[-1]
if (-not $probeJsonLine) {
    throw "Failed parsing backup verification probe output: $($probeOut | Out-String)"
}
$p = $probeJsonLine | ConvertFrom-Json
if ($p.stamp -cnotmatch '^\d{4}-\d{2}-\d{2}T\d{2}-\d{2}-\d{2}-\d{3}Z$' -or @($p.files).Count -ne 5) {
    throw 'Unexpected probe file inventory returned from source container.'
}
[long]$totalBytes = 0L
foreach ($f in $p.files) {
    if ($f.name -cnotmatch ('^gms_' + [regex]::Escape($p.stamp) + '(\.dump|_globals\.sql|_snapshot\.json|_manifest\.json|_attachments\.json)$') -or $f.hash -cnotmatch '^[a-f0-9]{64}$') {
        throw "Unexpected filename or digest in source inventory: $($f.name)"
    }
    $totalBytes += [long]$f.size
}

$finalFolder = Join-Path $DestinationRoot ('BKP-' + $p.stamp)
if (Test-Path -LiteralPath $DestinationRoot) {
    Test-GmsSafeDirectory -Path $DestinationRoot
    if (Test-Path -LiteralPath $finalFolder) {
        [void](Test-GmsCopiedBackupFolder -FolderPath $finalFolder -ExpectedFiles $p.files)
        Write-Host "ALREADY VERIFIED - no duplicate copy performed: $finalFolder" -ForegroundColor Green
        if ($PassThru) { Write-Output ([PSCustomObject]@{ status = 'ALREADY_VERIFIED'; backupId = $p.backupId; destination = $finalFolder; files = $p.files; attachments = $p.attachments; expectedImage = $expectedImageRef }) }
        exit 0
    }
}

$destRootDrive = ([System.IO.Path]::GetPathRoot([System.IO.Path]::GetFullPath($DestinationRoot))).TrimEnd('\', ':')
if ($destRootDrive.Length -eq 1) {
    $drvInfo = Get-PSDrive -Name $destRootDrive -ErrorAction SilentlyContinue
    if ($drvInfo -and $null -ne $drvInfo.Free -and ([long]$drvInfo.Free -lt ($totalBytes + 536870912L))) {
        throw "Insufficient free disk space on drive ${destRootDrive}:."
    }
}

if ((Get-GmsVerifiedBackendSourceContainer) -ne $sourceContainerId) {
    throw 'Backend source container changed before copy.'
}
if (-not (Test-Path -LiteralPath $DestinationRoot)) {
    New-Item -ItemType Directory -Path $DestinationRoot -Force | Out-Null
}
Test-GmsSafeDirectory -Path $DestinationRoot

$stageDir = Join-Path $DestinationRoot ('.partial-' + [System.Guid]::NewGuid().ToString('N'))
try {
    if (([System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT)) {
        [System.IO.Directory]::CreateDirectory($stageDir, (New-GmsRestrictedDirectorySecurity)) | Out-Null
    } else {
        New-Item -ItemType Directory -Path $stageDir -Force | Out-Null
    }
    Test-GmsSafeDirectory -Path $stageDir
    foreach ($f in $p.files) {
        $srcSpec = "${sourceContainerId}:/app/backups/local/$($f.name)"
        $dstPath = Join-Path $stageDir $f.name
        $cpOut = & $docker --context default cp $srcSpec $dstPath 2>&1
        if ($LASTEXITCODE -ne 0) {
            throw "docker cp failed for $($f.name): $($cpOut | Out-String)"
        }
    }
    [void](Test-GmsCopiedBackupFolder -FolderPath $stageDir -ExpectedFiles $p.files)
    $p.files | Export-Csv -LiteralPath (Join-Path $stageDir 'SHA256.csv') -NoTypeInformation -Encoding UTF8 -NoClobber
    [System.IO.Directory]::Move($stageDir, $finalFolder)
    $stageDir = $null
    Write-Host "COPY VERIFIED 5/5 | $finalFolder | Image=$expectedImageRef" -ForegroundColor Green
    if ($PassThru) { Write-Output ([PSCustomObject]@{ status = 'COPIED'; backupId = $p.backupId; destination = $finalFolder; files = $p.files; attachments = $p.attachments; expectedImage = $expectedImageRef }) }
} finally {
    if ($stageDir -and (Test-Path -LiteralPath $stageDir -PathType Container)) {
        Write-Warning "Cleaning incomplete staging directory: $stageDir"
        Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
