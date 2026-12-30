# ==============================================================================
# GMS v6.1.0 - Detached Read-Only Windows Host Monitoring Collector (PR-5 Final)
# ==============================================================================
# Strictly read-only, allowlisted to GMS containers & explicit artifact paths only.
# NEVER starts/stops/restarts containers, runs docker system prune, modifies
# compose/Windows/ACL/firewall, creates Scheduled Tasks, scans Pacific apps,
# reads .env/secrets/dumps/transactions, or exports raw docker inspect payloads.
# ==============================================================================

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$OutputDir,

    [Parameter(Mandatory = $false)]
    [string]$OutputFile = "windows-host-snapshot.json",

    [Parameter(Mandatory = $false)]
    [string]$FixturePath = "",

    [Parameter(Mandatory = $false)]
    [string]$MockDockerJsonPath = "",

    [Parameter(Mandatory = $false)]
    [string]$StoragePath = "",

    [Parameter(Mandatory = $false)]
    [string]$LocalBackupDir = "",

    [Parameter(Mandatory = $false)]
    [string]$RestoreHistoryPath = "",

    [Parameter(Mandatory = $false)]
    [string]$UploadEvidencePath = "",

    [Parameter(Mandatory = $false)]
    [string]$ReleasePointerPath = "",

    [Parameter(Mandatory = $false)]
    [string]$ReleaseManifestPath = "",

    [Parameter(Mandatory = $false)]
    [int]$MaxBackupManifests = 200,

    [Parameter(Mandatory = $false)]
    [int]$MaxArtifactBytes = 262144,

    [Parameter(Mandatory = $false)]
    [int]$Sequence = 1,

    [Parameter(Mandatory = $false)]
    [int]$MaxAgeMs = 180000,

    [Parameter(Mandatory = $false)]
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# Strict allowlist of GMS-only containers (never touches Pacific or unrelated containers).
$AllowedCoreContainers = @(
    @{ id = "gate-system-backend";  name = "Backend" },
    @{ id = "gate-system-frontend"; name = "Frontend" },
    @{ id = "gate-system-nginx";    name = "Nginx" },
    @{ id = "gate-system-postgres"; name = "PostgreSQL" }
)
$AllowedMigratorContainer = "gate-system-migrator"

function Get-GmsOptionalProp {
    param($Obj, [string]$Name, $Default = $null)
    if ($null -ne $Obj -and $Obj.PSObject.Properties.Name -contains $Name) {
        return $Obj.$Name
    }
    return $Default
}

function Read-GmsBoundedJson {
    param([string]$FilePath, [int]$MaxBytes)
    if (-not $FilePath -or -not (Test-Path -LiteralPath $FilePath -PathType Leaf)) {
        return $null
    }
    $item = Get-Item -LiteralPath $FilePath -ErrorAction Stop
    if ($item.Length -le 0 -or $item.Length -gt $MaxBytes) {
        return $null
    }
    $raw = [System.IO.File]::ReadAllText($item.FullName, [System.Text.Encoding]::UTF8)
    return ($raw | ConvertFrom-Json)
}

function Resolve-GmsContainerHealth {
    param([string]$RawState, [string]$RawHealth, [Nullable[int]]$ExitCode)
    $st = if ($RawState) { $RawState.Trim().ToLowerInvariant() } else { "unknown" }
    $hl = if ($RawHealth) { $RawHealth.Trim().ToLowerInvariant() } else { "none" }

    if ($st -eq "running") {
        if ($hl -eq "healthy") {
            return @{ state = "RUNNING"; health = "HEALTHY"; status = "HEALTHY" }
        }
        if ($hl -eq "unhealthy") {
            return @{ state = "RUNNING"; health = "UNHEALTHY"; status = "CRITICAL" }
        }
        if ($hl -eq "starting") {
            return @{ state = "RUNNING"; health = "STARTING"; status = "WARNING" }
        }
        # Running without health check MUST NOT claim verified healthy!
        return @{ state = "RUNNING"; health = "NONE"; status = "UNKNOWN" }
    }
    if ($st -eq "exited") {
        return @{ state = "EXITED"; health = "NONE"; status = "CRITICAL" }
    }
    if ($st -eq "restarting") {
        return @{ state = "RESTARTING"; health = "NONE"; status = "CRITICAL" }
    }
    if ($st -eq "not_found") {
        return @{ state = "NOT_FOUND"; health = "UNKNOWN"; status = "UNKNOWN" }
    }
    if ($st -eq "error") {
        return @{ state = "ERROR"; health = "UNKNOWN"; status = "UNKNOWN" }
    }
    return @{ state = "UNKNOWN"; health = "UNKNOWN"; status = "UNKNOWN" }
}

function Read-GmsStorageEvidence {
    param([string]$TargetPath)
    if (-not $TargetPath -or -not (Test-Path -LiteralPath $TargetPath)) {
        return $null
    }
    try {
        $resolved = (Resolve-Path -LiteralPath $TargetPath).Path
        $root = [System.IO.Path]::GetPathRoot($resolved)
        $drive = New-Object System.IO.DriveInfo($root)
        if ($drive.IsReady -and $drive.TotalSize -gt 0) {
            $freeBytes = [int64]$drive.AvailableFreeSpace
            $freePct = [Math]::Round(($freeBytes / $drive.TotalSize) * 100, 1)
            # Never emit internal filesystem path!
            return @{
                freePercent = $freePct
                freeBytes   = $freeBytes
            }
        }
    } catch {}
    return $null
}

function Read-GmsBackupEvidence {
    param([string]$BackupDir, [string]$RestorePath, [int]$MaxFiles, [int]$MaxBytes)
    $backups = New-Object System.Collections.ArrayList
    $evidenceComplete = $false
    $restoreDrill = $null

    if ($BackupDir -and (Test-Path -LiteralPath $BackupDir -PathType Container)) {
        try {
            $files = @(Get-ChildItem -LiteralPath $BackupDir -Filter "*_manifest.json" -File -ErrorAction Stop |
                Sort-Object -Property LastWriteTimeUtc -Descending |
                Select-Object -First $MaxFiles)
            foreach ($f in $files) {
                $m = Read-GmsBoundedJson -FilePath $f.FullName -MaxBytes $MaxBytes
                if ($null -eq $m) { continue }
                $id = Get-GmsOptionalProp $m "backupId" $null
                $type = Get-GmsOptionalProp $m "backupType" $null
                $created = Get-GmsOptionalProp $m "createdAt" $null
                $localSt = Get-GmsOptionalProp $m "localStatus" "UNKNOWN"
                $offsiteSt = Get-GmsOptionalProp $m "offsiteStatus" $null
                if (-not $id -or -not $type -or -not $created) { continue }
                # Never mark checksumValid/hmacValid true from hash/signature strings alone!
                $checksumValid = Get-GmsOptionalProp $m "checksumValid" $null
                $hmacValid = Get-GmsOptionalProp $m "hmacValid" $null
                $copyStatus = switch ([string]$offsiteSt) {
                    "VERIFIED" { "COPIED" }
                    "FAILED"   { "FAILED" }
                    "PENDING"  { "PENDING" }
                    default    { $null }
                }
                [void]$backups.Add(@{
                    backupId           = [string]$id
                    backupType         = [string]$type
                    createdAt          = [string]$created
                    localStatus        = [string]$localSt
                    checksumValid      = if ($checksumValid -is [bool]) { $checksumValid } else { $null }
                    hmacValid          = if ($hmacValid -is [bool]) { $hmacValid } else { $null }
                    copyTransferStatus = $copyStatus
                })
            }
            $evidenceComplete = $true
        } catch {
            $evidenceComplete = $false
        }
    }

    if ($RestorePath) {
        try {
            $r = Read-GmsBoundedJson -FilePath $RestorePath -MaxBytes $MaxBytes
            if ($null -ne $r) {
                $rSt = [string](Get-GmsOptionalProp $r "status" "UNKNOWN")
                $rDate = Get-GmsOptionalProp $r "lastTestDate" $null
                $rDur = Get-GmsOptionalProp $r "actualDurationSeconds" $null
                $restoreDrill = @{
                    status                = if ($rSt -eq "PASSED" -or $rSt -eq "FAILED") { $rSt } else { "UNKNOWN" }
                    actualDurationSeconds = $rDur
                    testedAt              = $rDate
                }
            }
        } catch {}
    }

    $finalBackups = $null
    if ($evidenceComplete) { $finalBackups = $backups }
    return @{
        backups              = $finalBackups
        evidenceComplete     = $evidenceComplete
        independentCopyProof = $null # Requires explicit IT confirmation outside NAS
        restoreDrill         = $restoreDrill
    }
}

function Read-GmsReleaseEvidence {
    param([string]$PointerPath, [string]$ManifestPath, [int]$MaxBytes)
    $pointerSha = $null
    $manifestSha = $null
    $shaRe = '^[a-fA-F0-9]{40}$'
    try {
        $ptr = Read-GmsBoundedJson -FilePath $PointerPath -MaxBytes $MaxBytes
        if ($null -ne $ptr) {
            $cand = [string](Get-GmsOptionalProp $ptr "gitSha" (Get-GmsOptionalProp $ptr "activePointerSha" ""))
            if ($cand -match $shaRe) { $pointerSha = $cand.ToLowerInvariant() }
        }
    } catch {}
    try {
        $man = Read-GmsBoundedJson -FilePath $ManifestPath -MaxBytes $MaxBytes
        if ($null -ne $man) {
            $cand = [string](Get-GmsOptionalProp $man "gitSha" (Get-GmsOptionalProp $man "sourceCommit" ""))
            if ($cand -match $shaRe) { $manifestSha = $cand.ToLowerInvariant() }
        }
    } catch {}
    if (-not $pointerSha -and -not $manifestSha) { return $null }
    return @{
        activePointerSha   = $pointerSha
        releaseManifestSha = $manifestSha
        runningDigestMatch = "UNKNOWN" # Requires runtime image digest comparison from authorized verifier
    }
}

function Write-GmsAtomicJson {
    param([string]$Dir, [string]$FileName, [hashtable]$Payload)
    if ($FileName -match '[\\/]' -or $FileName -match '\.\.') {
        throw "Invalid OutputFile name: traversal is not permitted."
    }
    if (-not (Test-Path -LiteralPath $Dir -PathType Container)) {
        New-Item -Path $Dir -ItemType Directory -Force | Out-Null
    }
    $resolvedDir = (Resolve-Path -LiteralPath $Dir).Path
    $targetPath = Join-Path -Path $resolvedDir -ChildPath $FileName
    $tmpPath = "$targetPath.tmp.$PID.$([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())"
    $json = $Payload | ConvertTo-Json -Depth 10
    [System.IO.File]::WriteAllText($tmpPath, $json + [Environment]::NewLine, [System.Text.UTF8Encoding]::new($false))
    Move-Item -Path $tmpPath -Destination $targetPath -Force
}

$nowUtc = [DateTimeOffset]::UtcNow
$validUntilUtc = $nowUtc.AddMilliseconds([Math]::Max(30000, $MaxAgeMs))

if ($FixturePath) {
    $fixture = Read-GmsBoundedJson -FilePath $FixturePath -MaxBytes $MaxArtifactBytes
    if ($null -eq $fixture) { throw "FixturePath missing or exceeds MaxArtifactBytes." }
    $rawSvc = Get-GmsOptionalProp $fixture "servicesStatus" $null
    $rawJobs = Get-GmsOptionalProp $fixture "oneShotJobs" $null
    $rawDetails = Get-GmsOptionalProp $fixture "serviceDetails" $null
    $rawBackup = Get-GmsOptionalProp $fixture "backup" $null
    $jobList = New-Object System.Collections.ArrayList
    if ($null -ne $rawJobs) { foreach ($j in @($rawJobs)) { [void]$jobList.Add($j) } }
    $detailList = New-Object System.Collections.ArrayList
    if ($null -ne $rawDetails) { foreach ($d in @($rawDetails)) { [void]$detailList.Add($d) } }
    $snapshot = @{
        schemaVersion           = "1.0.0"
        sourceId                = "windows-host-collector"
        measuredAt              = $nowUtc.ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
        validUntil              = $validUntilUtc.ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
        maxAgeMs                = $MaxAgeMs
        sequence                = $Sequence
        servicesStatus          = if ($rawSvc) { [string]$rawSvc } else { "UNKNOWN" }
        coreServicesRunning     = Get-GmsOptionalProp $fixture "coreServicesRunning" $null
        coreServicesHealthy     = Get-GmsOptionalProp $fixture "coreServicesHealthy" $null
        coreServicesTotal       = $AllowedCoreContainers.Count
        serviceDetails          = $detailList
        oneShotJobs             = $jobList
        uploadReadinessEvidence = Get-GmsOptionalProp $fixture "uploadReadinessEvidence" $null
        storage                 = Get-GmsOptionalProp $fixture "storage" $null
        backup                  = if ($rawBackup) { $rawBackup } else { @{ backups = $null; evidenceComplete = $false; independentCopyProof = $null; restoreDrill = $null } }
        release                 = Get-GmsOptionalProp $fixture "release" $null
    }
} else {
    $mockDocker = $null
    if ($MockDockerJsonPath) {
        $mockDocker = Read-GmsBoundedJson -FilePath $MockDockerJsonPath -MaxBytes $MaxArtifactBytes
    }

    $runningCount = 0
    $healthyCount = 0
    $criticalCount = 0
    $warningCount = 0
    $unknownCount = 0
    $detailList = New-Object System.Collections.ArrayList

    foreach ($entry in $AllowedCoreContainers) {
        $ctr = $entry.id
        $rawState = "not_found"
        $rawHealth = "none"
        $exitCode = $null

        if ($null -ne $mockDocker) {
            $mCtr = Get-GmsOptionalProp $mockDocker $ctr $null
            if ($null -ne $mCtr) {
                $rawState = [string](Get-GmsOptionalProp $mCtr "state" "unknown")
                $rawHealth = [string](Get-GmsOptionalProp $mCtr "health" "none")
                $exitCode = Get-GmsOptionalProp $mCtr "exitCode" $null
            }
        } else {
            try {
                $insp = (& docker inspect --format "{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{else}}NONE{{end}}|{{.State.ExitCode}}" $ctr 2>$null)
                if ($LASTEXITCODE -eq 0 -and $insp) {
                    $parts = $insp.Trim().Split("|")
                    $rawState = $parts[0]
                    if ($parts.Length -ge 2) { $rawHealth = $parts[1] }
                    $parsedExit = 0
                    if ($parts.Length -ge 3 -and [int]::TryParse($parts[2], [ref]$parsedExit)) { $exitCode = $parsedExit }
                } else {
                    $rawState = "not_found"
                }
            } catch {
                $rawState = "error"
            }
        }

        $eval = Resolve-GmsContainerHealth -RawState $rawState -RawHealth $rawHealth -ExitCode $exitCode
        if ($eval.state -eq "RUNNING") { $runningCount++ }
        if ($eval.status -eq "HEALTHY") { $healthyCount++ }
        elseif ($eval.status -eq "CRITICAL") { $criticalCount++ }
        elseif ($eval.status -eq "WARNING") { $warningCount++ }
        else { $unknownCount++ }

        [void]$detailList.Add(@{
            logicalId = $ctr
            name      = $entry.name
            state     = $eval.state
            health    = $eval.health
            status    = $eval.status
            exitCode  = $exitCode
        })
    }

    $jobList = New-Object System.Collections.ArrayList
    $migState = "not_found"
    $migExit = $null
    if ($null -ne $mockDocker) {
        $mMig = Get-GmsOptionalProp $mockDocker $AllowedMigratorContainer $null
        if ($null -ne $mMig) {
            $migState = [string](Get-GmsOptionalProp $mMig "state" "unknown")
            $migExit = Get-GmsOptionalProp $mMig "exitCode" $null
        }
    } else {
        try {
            $migOut = (& docker inspect --format "{{.State.Status}}|{{.State.ExitCode}}" $AllowedMigratorContainer 2>$null)
            if ($LASTEXITCODE -eq 0 -and $migOut) {
                $parts = $migOut.Trim().Split("|")
                $migState = $parts[0]
                $parsedExit = 0
                if ($parts.Length -ge 2 -and [int]::TryParse($parts[1], [ref]$parsedExit)) { $migExit = $parsedExit }
            }
        } catch {}
    }
    if ($migState -ne "not_found") {
        $mStLower = $migState.ToLowerInvariant()
        $mappedMig = if ($null -ne $migExit -and $migExit -ne 0) {
            "FAILED"
        } elseif ($mStLower -eq "exited" -and $migExit -eq 0) {
            "COMPLETED"
        } elseif ($mStLower -eq "running") {
            "RUNNING"
        } else {
            "UNKNOWN"
        }
        [void]$jobList.Add(@{
            logicalId       = "db-migrator"
            status          = $mappedMig
            exitCode        = $migExit
            expectedOneShot = $true
        })
    }

    $svcStatus = if ($criticalCount -gt 0) {
        "CRITICAL"
    } elseif ($warningCount -gt 0) {
        "WARNING"
    } elseif ($healthyCount -eq $AllowedCoreContainers.Count) {
        "HEALTHY"
    } else {
        "UNKNOWN"
    }

    $uploadEv = $null
    if ($UploadEvidencePath) {
        try {
            $u = Read-GmsBoundedJson -FilePath $UploadEvidencePath -MaxBytes $MaxArtifactBytes
            if ($null -ne $u) {
                $uploadEv = @{
                    status     = [string](Get-GmsOptionalProp $u "status" "UNKNOWN")
                    writable   = Get-GmsOptionalProp $u "writable" $null
                    measuredAt = Get-GmsOptionalProp $u "measuredAt" $null
                    validUntil = Get-GmsOptionalProp $u "validUntil" $null
                }
            }
        } catch {}
    }

    $snapshot = @{
        schemaVersion           = "1.0.0"
        sourceId                = "windows-host-collector"
        measuredAt              = $nowUtc.ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
        validUntil              = $validUntilUtc.ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
        maxAgeMs                = $MaxAgeMs
        sequence                = $Sequence
        servicesStatus          = $svcStatus
        coreServicesRunning     = $runningCount
        coreServicesHealthy     = $healthyCount
        coreServicesTotal       = $AllowedCoreContainers.Count
        serviceDetails          = $detailList
        oneShotJobs             = $jobList
        uploadReadinessEvidence = $uploadEv
        storage                 = Read-GmsStorageEvidence -TargetPath $StoragePath
        backup                  = Read-GmsBackupEvidence -BackupDir $LocalBackupDir -RestorePath $RestoreHistoryPath -MaxFiles $MaxBackupManifests -MaxBytes $MaxArtifactBytes
        release                 = Read-GmsReleaseEvidence -PointerPath $ReleasePointerPath -ManifestPath $ReleaseManifestPath -MaxBytes $MaxArtifactBytes
    }
}

if ($DryRun) {
    $snapshot | ConvertTo-Json -Depth 10
} else {
    Write-GmsAtomicJson -Dir $OutputDir -FileName $OutputFile -Payload $snapshot
}
