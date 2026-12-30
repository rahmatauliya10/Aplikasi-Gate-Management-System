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
$AllowedBackupTypes = @("AUTOMATIC_6HR", "MANUAL_EXPLICIT", "MANUAL_PRE_UPDATE", "AUTO_PRE_RESTORE")
$AllowedDefinitiveLocalStatuses = @("VERIFIED", "FAILED")

function Get-GmsOptionalProp {
    param($Obj, [string]$Name, $Default = $null)
    if ($null -ne $Obj) {
        $prop = $Obj.PSObject.Properties[$Name]
        if ($null -ne $prop) { return $prop.Value }
    }
    return $Default
}

function Read-GmsBoundedJson {
    param([string]$FilePath, [int]$MaxBytes)
    if (-not $FilePath -or -not (Test-Path -LiteralPath $FilePath -PathType Leaf)) {
        return @{ ok = $false; reason = "MISSING"; data = $null }
    }
    try {
        $item = Get-Item -LiteralPath $FilePath -ErrorAction Stop
        if ($item.Length -le 0) {
            return @{ ok = $false; reason = "EMPTY"; data = $null }
        }
        if ($item.Length -gt $MaxBytes) {
            return @{ ok = $false; reason = "OVERSIZED"; data = $null }
        }
        $raw = [System.IO.File]::ReadAllText($item.FullName, [System.Text.Encoding]::UTF8)
        if ([string]::IsNullOrWhiteSpace($raw)) {
            return @{ ok = $false; reason = "EMPTY"; data = $null }
        }
        $parsed = $raw | ConvertFrom-Json -ErrorAction Stop
        if ($null -eq $parsed) {
            return @{ ok = $false; reason = "INVALID_JSON"; data = $null }
        }
        return @{ ok = $true; reason = $null; data = $parsed }
    } catch {
        return @{ ok = $false; reason = "CORRUPT_JSON"; data = $null }
    }
}

function Resolve-GmsContainerHealth {
    param([string]$RawState, [string]$RawHealth, [Nullable[int]]$ExitCode)
    $st = if ($RawState) { $RawState.Trim().ToLowerInvariant() } else { "unknown" }
    $hl = if ($RawHealth) { $RawHealth.Trim().ToLowerInvariant() } else { "none" }

    if ($st -eq "running") {
        if ($hl -eq "healthy") {
            return @{ state = "RUNNING"; health = "HEALTHY"; status = "HEALTHY"; observed = $true }
        }
        if ($hl -eq "unhealthy") {
            return @{ state = "RUNNING"; health = "UNHEALTHY"; status = "CRITICAL"; observed = $true }
        }
        if ($hl -eq "starting") {
            return @{ state = "RUNNING"; health = "STARTING"; status = "WARNING"; observed = $true }
        }
        # Running without health check MUST NOT claim verified healthy!
        return @{ state = "RUNNING"; health = "NONE"; status = "UNKNOWN"; observed = $true }
    }
    if ($st -eq "exited") {
        return @{ state = "EXITED"; health = "NONE"; status = "CRITICAL"; observed = $true }
    }
    if ($st -eq "restarting") {
        return @{ state = "RESTARTING"; health = "NONE"; status = "CRITICAL"; observed = $true }
    }
    if ($st -eq "not_found") {
        return @{ state = "NOT_FOUND"; health = "UNKNOWN"; status = "UNKNOWN"; observed = $false }
    }
    if ($st -eq "error") {
        return @{ state = "ERROR"; health = "UNKNOWN"; status = "UNKNOWN"; observed = $false }
    }
    return @{ state = "UNKNOWN"; health = "UNKNOWN"; status = "UNKNOWN"; observed = $false }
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
    $hasIncomplete = $false
    $rejectedRecordCount = 0
    $scanSucceeded = $false
    $restoreDrill = $null

    if ($BackupDir) {
        if (-not (Test-Path -LiteralPath $BackupDir -PathType Container)) {
            $hasIncomplete = $true
        } else {
            try {
                $allFiles = @(Get-ChildItem -LiteralPath $BackupDir -Filter "*_manifest.json" -File -ErrorAction Stop |
                    Sort-Object -Property LastWriteTimeUtc -Descending)
                if ($allFiles.Count -gt $MaxFiles) {
                    $rejectedRecordCount += ($allFiles.Count - $MaxFiles)
                    $hasIncomplete = $true
                }
                $files = @($allFiles | Select-Object -First $MaxFiles)
                foreach ($f in $files) {
                    $readRes = Read-GmsBoundedJson -FilePath $f.FullName -MaxBytes $MaxBytes
                    if (-not $readRes.ok -or -not ($readRes.data -is [PSCustomObject])) {
                        $rejectedRecordCount++
                        $hasIncomplete = $true
                        continue
                    }
                    $m = $readRes.data
                    $id = [string](Get-GmsOptionalProp $m "backupId" "")
                    $type = [string](Get-GmsOptionalProp $m "backupType" "")
                    $created = [string](Get-GmsOptionalProp $m "createdAt" "")
                    $localStRaw = [string](Get-GmsOptionalProp $m "localStatus" "")
                    $offsiteSt = Get-GmsOptionalProp $m "offsiteStatus" $null
                    if ([string]::IsNullOrWhiteSpace($id) -or [string]::IsNullOrWhiteSpace($type) -or [string]::IsNullOrWhiteSpace($created)) {
                        $rejectedRecordCount++
                        $hasIncomplete = $true
                        continue
                    }
                    $typeUpper = $type.Trim().ToUpperInvariant()
                    if ($AllowedBackupTypes -notcontains $typeUpper) {
                        $rejectedRecordCount++
                        $hasIncomplete = $true
                        continue
                    }
                    if ([string]::IsNullOrWhiteSpace($localStRaw)) {
                        $rejectedRecordCount++
                        $hasIncomplete = $true
                        continue
                    }
                    $localStUpper = $localStRaw.Trim().ToUpperInvariant()
                    if ($AllowedDefinitiveLocalStatuses -notcontains $localStUpper) {
                        $rejectedRecordCount++
                        $hasIncomplete = $true
                        continue
                    }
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
                        backupId           = $id.Trim()
                        backupType         = $typeUpper
                        createdAt          = $created.Trim()
                        localStatus        = $localStUpper
                        checksumValid      = if ($checksumValid -is [bool]) { $checksumValid } else { $null }
                        hmacValid          = if ($hmacValid -is [bool]) { $hmacValid } else { $null }
                        copyTransferStatus = $copyStatus
                    })
                }
                $scanSucceeded = $true
                $evidenceComplete = (-not $hasIncomplete -and $rejectedRecordCount -eq 0)
            } catch {
                $hasIncomplete = $true
                $evidenceComplete = $false
            }
        }
    }

    if ($RestorePath) {
        $readR = Read-GmsBoundedJson -FilePath $RestorePath -MaxBytes $MaxBytes
        if ($readR.ok -and ($readR.data -is [PSCustomObject])) {
            $r = $readR.data
            $rSt = [string](Get-GmsOptionalProp $r "status" "UNKNOWN")
            $rDate = Get-GmsOptionalProp $r "lastTestDate" $null
            $rDur = Get-GmsOptionalProp $r "actualDurationSeconds" $null
            $restoreDrill = @{
                status                = if ($rSt -eq "PASSED" -or $rSt -eq "FAILED") { $rSt } else { "UNKNOWN" }
                actualDurationSeconds = $rDur
                testedAt              = $rDate
            }
        } else {
            $hasIncomplete = $true
            $evidenceComplete = $false
        }
    }

    $finalBackups = $null
    if ($scanSucceeded) { $finalBackups = $backups }
    return @{
        backups              = $finalBackups
        evidenceComplete     = $evidenceComplete
        rejectedRecordCount  = $rejectedRecordCount
        independentCopyProof = $null # Requires explicit IT confirmation outside NAS
        restoreDrill         = $restoreDrill
    }
}

function Read-GmsReleaseEvidence {
    param([string]$PointerPath, [string]$ManifestPath, [int]$MaxBytes)
    $pointerSha = $null
    $manifestSha = $null
    $shaRe = '^[a-fA-F0-9]{40}$'
    if ($PointerPath) {
        $ptrRes = Read-GmsBoundedJson -FilePath $PointerPath -MaxBytes $MaxBytes
        if ($ptrRes.ok -and ($ptrRes.data -is [PSCustomObject])) {
            $cand = [string](Get-GmsOptionalProp $ptrRes.data "gitSha" (Get-GmsOptionalProp $ptrRes.data "activePointerSha" ""))
            if ($cand -match $shaRe) { $pointerSha = $cand.ToLowerInvariant() }
        }
    }
    if ($ManifestPath) {
        $manRes = Read-GmsBoundedJson -FilePath $ManifestPath -MaxBytes $MaxBytes
        if ($manRes.ok -and ($manRes.data -is [PSCustomObject])) {
            $cand = [string](Get-GmsOptionalProp $manRes.data "gitSha" (Get-GmsOptionalProp $manRes.data "sourceCommit" ""))
            if ($cand -match $shaRe) { $manifestSha = $cand.ToLowerInvariant() }
        }
    }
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
    $fixtureRes = Read-GmsBoundedJson -FilePath $FixturePath -MaxBytes $MaxArtifactBytes
    if (-not $fixtureRes.ok -or -not ($fixtureRes.data -is [PSCustomObject])) {
        throw "FixturePath invalid, missing, corrupt, or exceeds MaxArtifactBytes."
    }
    $fixture = $fixtureRes.data
    $rawSvc = Get-GmsOptionalProp $fixture "servicesStatus" $null
    $rawObs = Get-GmsOptionalProp $fixture "servicesObservationState" "OBSERVED"
    $rawJobs = Get-GmsOptionalProp $fixture "oneShotJobs" $null
    $rawDetails = Get-GmsOptionalProp $fixture "serviceDetails" $null
    $rawBackup = Get-GmsOptionalProp $fixture "backup" $null
    $jobList = New-Object System.Collections.ArrayList
    if ($null -ne $rawJobs) { foreach ($j in @($rawJobs)) { [void]$jobList.Add($j) } }
    $detailList = New-Object System.Collections.ArrayList
    if ($null -ne $rawDetails) { foreach ($d in @($rawDetails)) { [void]$detailList.Add($d) } }
    $snapshot = @{
        schemaVersion            = "1.0.0"
        sourceId                 = "windows-host-collector"
        measuredAt               = $nowUtc.ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
        validUntil               = $validUntilUtc.ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
        maxAgeMs                 = $MaxAgeMs
        sequence                 = $Sequence
        servicesStatus           = if ($rawSvc) { [string]$rawSvc } else { "UNKNOWN" }
        servicesObservationState = [string]$rawObs
        coreServicesRunning      = Get-GmsOptionalProp $fixture "coreServicesRunning" $null
        coreServicesHealthy      = Get-GmsOptionalProp $fixture "coreServicesHealthy" $null
        coreServicesTotal        = $AllowedCoreContainers.Count
        serviceDetails           = $detailList
        oneShotJobs              = $jobList
        uploadReadinessEvidence  = Get-GmsOptionalProp $fixture "uploadReadinessEvidence" $null
        storage                  = Get-GmsOptionalProp $fixture "storage" $null
        backup                   = if ($rawBackup) { $rawBackup } else { @{ backups = $null; evidenceComplete = $false; rejectedRecordCount = 0; independentCopyProof = $null; restoreDrill = $null } }
        backupInvalidRecordCount = Get-GmsOptionalProp $fixture "backupInvalidRecordCount" 0
        release                  = Get-GmsOptionalProp $fixture "release" $null
    }
} else {
    # Finding 09: Strict mock Docker isolation — NEVER fall back to live docker inspect when -MockDockerJsonPath is passed!
    $useMockDocker = $PSBoundParameters.ContainsKey("MockDockerJsonPath") -or (-not [string]::IsNullOrWhiteSpace($MockDockerJsonPath))
    $mockDocker = $null
    if ($useMockDocker) {
        $mockRes = Read-GmsBoundedJson -FilePath $MockDockerJsonPath -MaxBytes $MaxArtifactBytes
        if (-not $mockRes.ok -or -not ($mockRes.data -is [PSCustomObject])) {
            throw "MockDockerJsonPath invalid, missing, corrupt, or exceeds MaxArtifactBytes ($($mockRes.reason)). Refusing to fall back to live docker inspect."
        }
        $mockDocker = $mockRes.data
    }

    $runningCount = 0
    $healthyCount = 0
    $criticalCount = 0
    $warningCount = 0
    $observedCount = 0
    $detailList = New-Object System.Collections.ArrayList

    foreach ($entry in $AllowedCoreContainers) {
        $ctr = $entry.id
        $rawState = "error"
        $rawHealth = "unknown"
        $exitCode = $null

        if ($useMockDocker) {
            $mCtr = Get-GmsOptionalProp $mockDocker $ctr $null
            if ($null -ne $mCtr) {
                $rawState = [string](Get-GmsOptionalProp $mCtr "state" "unknown")
                $rawHealth = [string](Get-GmsOptionalProp $mCtr "health" "none")
                $exitCode = Get-GmsOptionalProp $mCtr "exitCode" $null
            } else {
                $rawState = "not_found"
                $rawHealth = "unknown"
            }
        } else {
            try {
                $insp = (& docker inspect --format "{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{else}}NONE{{end}}|{{.State.ExitCode}}" $ctr 2>&1)
                if ($LASTEXITCODE -eq 0 -and $insp) {
                    $inspLine = [string]($insp | Select-Object -First 1)
                    $parts = $inspLine.Trim().Split("|")
                    $rawState = $parts[0]
                    if ($parts.Length -ge 2) { $rawHealth = $parts[1] }
                    $parsedExit = 0
                    if ($parts.Length -ge 3 -and [int]::TryParse($parts[2], [ref]$parsedExit)) { $exitCode = $parsedExit }
                } else {
                    $errText = [string]($insp -join " ")
                    $rawState = if ($errText -match "No such object|no such container") { "not_found" } else { "error" }
                    $rawHealth = "unknown"
                }
            } catch {
                $rawState = "error"
                $rawHealth = "unknown"
            }
        }

        $eval = Resolve-GmsContainerHealth -RawState $rawState -RawHealth $rawHealth -ExitCode $exitCode
        if ($eval.observed) { $observedCount++ }
        if ($eval.state -eq "RUNNING") { $runningCount++ }
        if ($eval.status -eq "HEALTHY") { $healthyCount++ }
        elseif ($eval.status -eq "CRITICAL") { $criticalCount++ }
        elseif ($eval.status -eq "WARNING") { $warningCount++ }

        [void]$detailList.Add(@{
            logicalId = $ctr
            name      = $entry.name
            state     = $eval.state
            health    = $eval.health
            status    = $eval.status
            exitCode  = $exitCode
        })
    }

    # Finding 04: distinguish Docker observation failure from actual stopped containers!
    $servicesObservationState = if ($observedCount -eq $AllowedCoreContainers.Count) {
        "OBSERVED"
    } elseif ($observedCount -eq 0) {
        "FAILED"
    } else {
        "PARTIAL"
    }

    $jobList = New-Object System.Collections.ArrayList
    $migState = "error"
    $migExit = $null
    if ($useMockDocker) {
        $mMig = Get-GmsOptionalProp $mockDocker $AllowedMigratorContainer $null
        if ($null -ne $mMig) {
            $migState = [string](Get-GmsOptionalProp $mMig "state" "unknown")
            $migExit = Get-GmsOptionalProp $mMig "exitCode" $null
        } else {
            $migState = "not_found"
        }
    } else {
        try {
            $migOut = (& docker inspect --format "{{.State.Status}}|{{.State.ExitCode}}" $AllowedMigratorContainer 2>&1)
            if ($LASTEXITCODE -eq 0 -and $migOut) {
                $migLine = [string]($migOut | Select-Object -First 1)
                $parts = $migLine.Trim().Split("|")
                $migState = $parts[0]
                $parsedExit = 0
                if ($parts.Length -ge 2 -and [int]::TryParse($parts[1], [ref]$parsedExit)) { $migExit = $parsedExit }
            } else {
                $errText = [string]($migOut -join " ")
                $migState = if ($errText -match "No such object|no such container") { "not_found" } else { "error" }
            }
        } catch {
            $migState = "error"
        }
    }
    if ($migState -ne "not_found" -and $migState -ne "error") {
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
    } elseif ($servicesObservationState -eq "FAILED") {
        "UNKNOWN"
    } elseif ($warningCount -gt 0) {
        "WARNING"
    } elseif ($servicesObservationState -eq "OBSERVED" -and $healthyCount -eq $AllowedCoreContainers.Count) {
        "HEALTHY"
    } else {
        "UNKNOWN"
    }

    $reportedRunning = if ($servicesObservationState -eq "FAILED") { $null } else { $runningCount }
    $reportedHealthy = if ($servicesObservationState -eq "FAILED") { $null } else { $healthyCount }

    $uploadEv = $null
    if ($UploadEvidencePath) {
        $uRes = Read-GmsBoundedJson -FilePath $UploadEvidencePath -MaxBytes $MaxArtifactBytes
        if ($uRes.ok -and ($uRes.data -is [PSCustomObject])) {
            $u = $uRes.data
            $uploadEv = @{
                status     = [string](Get-GmsOptionalProp $u "status" "UNKNOWN")
                writable   = Get-GmsOptionalProp $u "writable" $null
                measuredAt = Get-GmsOptionalProp $u "measuredAt" $null
                validUntil = Get-GmsOptionalProp $u "validUntil" $null
            }
        }
    }

    $backupEv = Read-GmsBackupEvidence -BackupDir $LocalBackupDir -RestorePath $RestoreHistoryPath -MaxFiles $MaxBackupManifests -MaxBytes $MaxArtifactBytes
    $snapshot = @{
        schemaVersion            = "1.0.0"
        sourceId                 = "windows-host-collector"
        measuredAt               = $nowUtc.ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
        validUntil               = $validUntilUtc.ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
        maxAgeMs                 = $MaxAgeMs
        sequence                 = $Sequence
        servicesStatus           = $svcStatus
        servicesObservationState = $servicesObservationState
        coreServicesRunning      = $reportedRunning
        coreServicesHealthy      = $reportedHealthy
        coreServicesTotal        = $AllowedCoreContainers.Count
        serviceDetails           = $detailList
        oneShotJobs              = $jobList
        uploadReadinessEvidence  = $uploadEv
        storage                  = Read-GmsStorageEvidence -TargetPath $StoragePath
        backup                   = $backupEv
        backupInvalidRecordCount = $backupEv.rejectedRecordCount
        release                  = Read-GmsReleaseEvidence -PointerPath $ReleasePointerPath -ManifestPath $ReleaseManifestPath -MaxBytes $MaxArtifactBytes
    }
}

if ($DryRun) {
    $snapshot | ConvertTo-Json -Depth 10
} else {
    Write-GmsAtomicJson -Dir $OutputDir -FileName $OutputFile -Payload $snapshot
}
