# ==============================================================================
# GMS v6.1.0 - Detached Read-Only Windows Host Monitoring Collector (PR-5)
# ==============================================================================
# Strictly read-only, allowlisted to GMS containers only.
# NEVER starts/stops/restarts containers, runs docker system prune, modifies
# compose/Windows/ACL/firewall, creates Scheduled Tasks, scans Pacific apps,
# reads .env/secrets, or exports raw docker inspect payloads.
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
    "gate-system-backend",
    "gate-system-frontend",
    "gate-system-nginx",
    "gate-system-postgres"
)
$AllowedMigratorContainer = "gate-system-migrator"

function Write-GmsAtomicJson {
    param(
        [string]$Dir,
        [string]$FileName,
        [hashtable]$Payload
    )
    if ($FileName -match '[\\/]' -or $FileName -match '\.\.') {
        throw "Invalid OutputFile name: traversal is not permitted."
    }
    if (-not (Test-Path -Path $Dir -PathType Container)) {
        New-Item -Path $Dir -ItemType Directory -Force | Out-Null
    }
    $resolvedDir = (Resolve-Path -Path $Dir).Path
    $targetPath = Join-Path -Path $resolvedDir -ChildPath $FileName
    $tmpPath = "$targetPath.tmp.$PID.$([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())"
    $json = $Payload | ConvertTo-Json -Depth 8
    [System.IO.File]::WriteAllText($tmpPath, $json + [Environment]::NewLine, [System.Text.UTF8Encoding]::new($false))
    Move-Item -Path $tmpPath -Destination $targetPath -Force
}

$nowUtc = [DateTimeOffset]::UtcNow
$validUntilUtc = $nowUtc.AddMilliseconds([Math]::Max(30000, $MaxAgeMs))

function Get-GmsOptionalProp {
    param($Obj, [string]$Name, $Default = $null)
    if ($null -ne $Obj -and $Obj.PSObject.Properties.Name -contains $Name) {
        return $Obj.$Name
    }
    return $Default
}

if ($FixturePath) {
    # Safe isolated mode for development/CI testing without invoking Docker or host OS.
    $raw = [System.IO.File]::ReadAllText((Resolve-Path -Path $FixturePath).Path, [System.Text.Encoding]::UTF8)
    $fixture = $raw | ConvertFrom-Json
    $rawSvc = Get-GmsOptionalProp $fixture "servicesStatus" $null
    $rawJobs = Get-GmsOptionalProp $fixture "oneShotJobs" $null
    $rawBackup = Get-GmsOptionalProp $fixture "backup" $null
    $jobList = New-Object System.Collections.ArrayList
    if ($null -ne $rawJobs) { foreach ($j in @($rawJobs)) { [void]$jobList.Add($j) } }
    $snapshot = @{
        schemaVersion           = "1.0.0"
        sourceId                = "windows-host-collector"
        measuredAt              = $nowUtc.ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
        validUntil              = $validUntilUtc.ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
        maxAgeMs                = $MaxAgeMs
        sequence                = $Sequence
        servicesStatus          = if ($rawSvc) { [string]$rawSvc } else { "UNKNOWN" }
        coreServicesRunning     = Get-GmsOptionalProp $fixture "coreServicesRunning" $null
        coreServicesTotal       = $AllowedCoreContainers.Count
        oneShotJobs             = $jobList
        uploadReadinessEvidence = Get-GmsOptionalProp $fixture "uploadReadinessEvidence" $null
        storage                 = Get-GmsOptionalProp $fixture "storage" $null
        backup                  = if ($rawBackup) { $rawBackup } else { @{ backups = $null; evidenceComplete = $false; independentCopyProof = $null; restoreDrill = $null } }
        release                 = Get-GmsOptionalProp $fixture "release" $null
    }
} else {
    # Real read-only collection (invoked ONLY by authorized operator outside production dev phase).
    $runningCount = 0
    $unknownCount = 0
    foreach ($ctr in $AllowedCoreContainers) {
        try {
            $state = (& docker inspect --format "{{.State.Status}}" $ctr 2>$null)
            if ($LASTEXITCODE -eq 0 -and $state) {
                if ($state.Trim() -eq "running") { $runningCount++ }
            } else {
                $unknownCount++
            }
        } catch {
            $unknownCount++
        }
    }

    $migratorJobs = @()
    try {
        $migOut = (& docker inspect --format "{{.State.Status}}|{{.State.ExitCode}}" $AllowedMigratorContainer 2>$null)
        if ($LASTEXITCODE -eq 0 -and $migOut) {
            $parts = $migOut.Trim().Split("|")
            $rawStatus = $parts[0].ToLowerInvariant()
            $exitCode = $null
            $parsedExit = 0
            if ($parts.Length -ge 2 -and [int]::TryParse($parts[1], [ref]$parsedExit)) {
                $exitCode = $parsedExit
            }
            $mappedStatus = if ($rawStatus -eq "exited" -and $exitCode -eq 0) {
                "COMPLETED"
            } elseif ($rawStatus -eq "running") {
                "RUNNING"
            } elseif ($exitCode -ne $null -and $exitCode -ne 0) {
                "FAILED"
            } else {
                "UNKNOWN"
            }
            $migratorJobs += @{
                logicalId       = "db-migrator"
                status          = $mappedStatus
                exitCode        = $exitCode
                expectedOneShot = $true
            }
        }
    } catch {
        # Leave empty -> honestly reported as unknown.
    }

    $svcStatus = if ($unknownCount -eq $AllowedCoreContainers.Count) {
        "UNKNOWN"
    } elseif ($runningCount -eq $AllowedCoreContainers.Count -and $unknownCount -eq 0) {
        "HEALTHY"
    } else {
        "WARNING"
    }

    $snapshot = @{
        schemaVersion           = "1.0.0"
        sourceId                = "windows-host-collector"
        measuredAt              = $nowUtc.ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
        validUntil              = $validUntilUtc.ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
        maxAgeMs                = $MaxAgeMs
        sequence                = $Sequence
        servicesStatus          = $svcStatus
        coreServicesRunning     = if ($unknownCount -eq $AllowedCoreContainers.Count) { $null } else { $runningCount }
        coreServicesTotal       = $AllowedCoreContainers.Count
        oneShotJobs             = [System.Collections.ArrayList]@($migratorJobs)
        uploadReadinessEvidence = $null
        storage                 = $null
        backup                  = @{
            backups              = $null
            evidenceComplete     = $false
            independentCopyProof = $null
            restoreDrill         = $null
        }
        release                 = $null
    }
}

if ($DryRun) {
    $snapshot | ConvertTo-Json -Depth 8
} else {
    Write-GmsAtomicJson -Dir $OutputDir -FileName $OutputFile -Payload $snapshot
}
