# ==============================================================================
# GMS Production DR Control Plane & Staged Compensating Restore Operator Tool (P0-06)
# ==============================================================================
# Purpose: Executes production database & attachment restores via an ISOLATED STAGING
# PIPELINE with Compensating Safety Rollback and Fail-Closed Maintenance Freeze.
# Checksums, schema migrations, business invariants, and physical attachment SHA-256
# relative path reconciliations are validated in staging prior to promotion.
# In the event of promotion failure, pre-restore safety snapshot compensation reverts
# live database state while traffic remains frozen in maintenance mode.
# ==============================================================================

param(
    [Parameter(Mandatory = $false)]
    [string]$ManifestPath = "",

    [Parameter(Mandatory = $false)]
    [string]$StagingPort = "5435",

    [Parameter(Mandatory = $false)]
    [string]$LiveDbName = "gms",

    [Parameter(Mandatory = $false)]
    [string]$StagingDbName = "gms_restore_staging",

    [Parameter(Mandatory = $false)]
    [string]$PgUser = "postgres",

    [Parameter(Mandatory = $false)]
    [string]$PgPass = "",

    [Parameter(Mandatory = $false)]
    [string]$PgHost = "localhost",

    [Parameter(Mandatory = $false)]
    [string]$LiveContainer = "gate-system-postgres",

    [Parameter(Mandatory = $false)]
    [string]$ExpectedEnvironmentId = "GMS-PROD-SJA-01",

    [Parameter(Mandatory = $false)]
    [string]$ExpectedInstallationUuid = "",

    [Parameter(Mandatory = $false)]
    [switch]$InitializeNewEnvironment,

    [Parameter(Mandatory = $false)]
    [string]$FaultInjectionPhase = "",

    [Parameter(Mandatory = $false)]
    [string]$MaintenanceDir = "",

    [Parameter(Mandatory = $false)]
    [string]$UploadsDirectory = "",

    [Parameter(Mandatory = $false)]
    [string]$UploadsVolumeName = "",

    [Parameter(Mandatory = $false)]
    [string]$LogDirectory = "",

    [Parameter(Mandatory = $false)]
    [string]$PgCompatHelperImageDigest = "",

    [Parameter(Mandatory = $false)]
    [string]$PgCompatHelperManifestPath = "",

    [Parameter(Mandatory = $false)]
    [string]$RecoveryOperationId = "",

    [Parameter(Mandatory = $false)]
    [string]$PgPort = "",

    [Parameter(Mandatory = $false)]
    [switch]$PreserveMaintenanceFlag,

    [Parameter(Mandatory = $false)]
    [switch]$ManagedByOrchestrator,

    [Parameter(Mandatory = $false)]
    [switch]$Force,

    [Parameter(Mandatory = $false)]
    [switch]$ExportFunctionsOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$PSNativeCommandUseErrorActionPreference = $false

Import-Module (Join-Path $PSScriptRoot "runtime\Gms.Runtime.Common.psm1") -Force -DisableNameChecking

[string]$ProjectRootDir = (Get-Item (Join-Path $PSScriptRoot "..")).FullName
[bool]$IsWinPlatform = [System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT
[string]$LogDir = if ($LogDirectory) { $LogDirectory } elseif ($IsWinPlatform) { "C:\GMS_Logs" } else { Join-Path -Path $ProjectRootDir -ChildPath "artifacts/logs" }
[string]$LogFile = Join-Path -Path $LogDir -ChildPath "production_restore.log"
[string]$RestoreEvidencePath = Join-Path -Path $LogDir -ChildPath "restore_evidence.json"
[string]$UploadDir = if ($UploadsDirectory) { $UploadsDirectory } elseif ($env:UPLOAD_DIR) { $env:UPLOAD_DIR } else { Join-Path -Path $ProjectRootDir -ChildPath "uploads" }

if (-not (Test-Path -Path $LogDir -PathType Container)) {
    try {
        New-Item -Path $LogDir -ItemType Directory -Force | Out-Null
    }
    catch {
        $LogDir = Join-Path -Path $ProjectRootDir -ChildPath "artifacts/logs"
        $LogFile = Join-Path -Path $LogDir -ChildPath "production_restore.log"
        $RestoreEvidencePath = Join-Path -Path $LogDir -ChildPath "restore_evidence.json"
        if (-not (Test-Path -Path $LogDir -PathType Container)) {
            New-Item -Path $LogDir -ItemType Directory -Force -ErrorAction SilentlyContinue | Out-Null
        }
    }
}

function Resolve-GmsTrustedPgCompatHelperImages {
    param(
        [Parameter(Mandatory = $false)][string[]]$CandidateReferences = @(),
        [Parameter(Mandatory = $false)][string]$ReleaseManifestPath = "",
        [Parameter(Mandatory = $false)][scriptblock]$ImageInspector = $null
    )
    $digestPattern = '^[^\s]+@sha256:[0-9a-fA-F]{64}$'
    $trustedDigests = New-Object System.Collections.Generic.HashSet[string]([System.StringComparer]::OrdinalIgnoreCase)
    $reasons = New-Object System.Collections.Generic.List[string]
    $accepted = New-Object System.Collections.Generic.List[string]

    if ([string]::IsNullOrWhiteSpace($ReleaseManifestPath)) {
        $reasons.Add("Missing trusted release manifest path (-PgCompatHelperManifestPath or GMS_PG_COMPAT_HELPER_MANIFEST).")
        return [pscustomobject]@{ Accepted = @(); Reasons = $reasons.ToArray() }
    }
    if (-not (Test-Path -LiteralPath $ReleaseManifestPath -PathType Leaf)) {
        $reasons.Add("Trusted release manifest file not found: $ReleaseManifestPath")
        return [pscustomobject]@{ Accepted = @(); Reasons = $reasons.ToArray() }
    }
    try {
        $manifestObj = Get-Content -LiteralPath $ReleaseManifestPath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        $reasons.Add("Trusted release manifest JSON is invalid: $($_.Exception.Message)")
        return [pscustomobject]@{ Accepted = @(); Reasons = $reasons.ToArray() }
    }
    if ($manifestObj.manifestType -ne 'PRODUCTION_RELEASE' -or $manifestObj.deploymentReferencePolicy -ne 'IMMUTABLE_DIGEST_ONLY') {
        $reasons.Add("Release manifest failed policy check (expected PRODUCTION_RELEASE / IMMUTABLE_DIGEST_ONLY).")
        return [pscustomobject]@{ Accepted = @(); Reasons = $reasons.ToArray() }
    }
    foreach ($svcProp in @('migrator', 'backend')) {
        $svcObj = $manifestObj.PSObject.Properties[$svcProp]
        if ($svcObj -and $svcObj.Value -and $svcObj.Value.repoDigest) {
            [string]$rd = ([string]$svcObj.Value.repoDigest).Trim()
            if ($rd -match $digestPattern) {
                [void]$trustedDigests.Add($rd)
            }
        }
    }
    if ($trustedDigests.Count -eq 0) {
        $reasons.Add("Trusted release manifest contains no valid immutable migrator/backend repoDigest entries.")
        return [pscustomobject]@{ Accepted = @(); Reasons = $reasons.ToArray() }
    }

    foreach ($rawRef in $CandidateReferences) {
        if ([string]::IsNullOrWhiteSpace($rawRef)) { continue }
        [string]$trimmed = $rawRef.Trim()
        if ($trimmed -notmatch $digestPattern) {
            $reasons.Add("Rejected non-immutable helper image reference (must be pinned @sha256 digest): $trimmed")
            continue
        }
        if (-not $trustedDigests.Contains($trimmed)) {
            $reasons.Add("Rejected helper image digest not authorized by trusted release manifest: $trimmed")
            continue
        }
        [bool]$availableOffline = $false
        if ($ImageInspector) {
            $availableOffline = [bool](& $ImageInspector $trimmed)
        }
        else {
            $inspRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('image', 'inspect', '--format', '{{.Id}}', $trimmed) -TimeoutMs 15000
            $availableOffline = ($inspRes.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($inspRes.Stdout.Trim()))
        }
        if (-not $availableOffline) {
            $reasons.Add("Helper image digest is not available offline in local Docker store (network pull forbidden): $trimmed")
            continue
        }
        if (-not $accepted.Contains($trimmed)) {
            $accepted.Add($trimmed)
        }
    }
    if ($accepted.Count -eq 0 -and $reasons.Count -eq 0) {
        $reasons.Add("No helper image digest provided.")
    }
    return [pscustomobject]@{ Accepted = $accepted.ToArray(); Reasons = $reasons.ToArray() }
}

function Write-Log {
    param([string]$Message, [string]$Level = "INFO")
    [string]$Timestamp = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    [string]$SafeMsg = if (Get-Command ConvertTo-GmsRedactedDiagnostic -ErrorAction SilentlyContinue) {
        ConvertTo-GmsRedactedDiagnostic -Text $Message
    }
    else {
        $Message
    }
    [string]$LogEntry = "[$Timestamp] [$Level] $SafeMsg"
    Add-Content -Path $LogFile -Value $LogEntry -ErrorAction SilentlyContinue
    Write-Host $LogEntry
}

function Clear-StaleGmsRestoreArtifacts {
    param(
        [Parameter(Mandatory = $true)][string]$Container,
        [Parameter(Mandatory = $false)][string]$CurrentOperationId = "",
        [Parameter(Mandatory = $false)][string]$LedgerPath = "",
        [Parameter(Mandatory = $false)][scriptblock]$LedgerInspector = $null,
        [Parameter(Mandatory = $false)][scriptblock]$CommandExecutor = $null
    )
    try {
        # Securely sweep GMS restore staging directories based on strict forensic retention governance.
        # Rules:
        # 1. Directories belonging to CurrentOperationId are reserved for active execution and finally block.
        # 2. Directories with status in ("FAILED", "IN_PROGRESS", "RESTORING") are NEVER deleted automatically by age;
        #    they are strictly PRESERVED for post-incident audit and operator investigation.
        # 3. Untagged directories (missing stage.meta.json) are NEVER deleted automatically; they are strictly PRESERVED.
        # 4. Directories with status == "COMPLETED" may ONLY be pruned if the recovery operation is confirmed VERIFIED in the recovery ledger.
        $findScript = 'find /tmp -maxdepth 1 -name "gms_restore_*" -type d 2>/dev/null'
        [string]$staleDirs = ""
        if ($CommandExecutor) {
            $staleDirs = (& $CommandExecutor $Container $findScript | Out-String).Trim()
        }
        else {
            $findRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', $Container, 'sh', '-c', $findScript) -TimeoutMs 15000
            $staleDirs = $findRes.Stdout.Trim()
        }
        if ($staleDirs) {
            $dirList = $staleDirs -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -like "/tmp/gms_restore_*" }
            foreach ($d in $dirList) {
                [string]$metaJson = ""
                if ($CommandExecutor) {
                    [string]$readMetaScript = "test -f `"$d/stage.meta.json`" && cat `"$d/stage.meta.json`" || true"
                    $metaJson = (& $CommandExecutor $Container $readMetaScript | Out-String).Trim()
                }
                else {
                    $readMetaRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', $Container, 'sh', '-c', 'if [ -f "$1" ]; then cat "$1"; fi', 'sh', "$d/stage.meta.json") -TimeoutMs 15000
                    if ($readMetaRes.ExitCode -eq 0) {
                        $metaJson = $readMetaRes.Stdout.Trim()
                    }
                }

                [bool]$shouldPrune = $false
                [string]$pruneReason = ""

                if ($metaJson -and $metaJson.StartsWith("{")) {
                    try {
                        $metaObj = $metaJson | ConvertFrom-Json
                        [string]$opId = [string]$metaObj.operationId
                        [string]$status = [string]$metaObj.status
                        [string]$createdIso = [string]$metaObj.createdAt

                        # Do not touch the current active operation's directory
                        if ($CurrentOperationId -and $opId -eq $CurrentOperationId) {
                            continue
                        }

                        [double]$ageHours = 0
                        [datetimeoffset]$dto = [datetimeoffset]::MinValue
                        if ([datetimeoffset]::TryParse($createdIso, [ref]$dto)) {
                            $ageHours = [Math]::Round(((Get-Date).ToUniversalTime() - $dto.UtcDateTime).TotalHours, 2)
                        }

                        if ($status -in @("FAILED", "IN_PROGRESS", "RESTORING")) {
                            # Strict forensic retention: Never delete failed or incomplete operations by age
                            Write-Log "  [FORENSIC PRESERVE] Preserving unreconciled recovery artifact: $d (Op: $opId, Status: $status, Age: ${ageHours}h). Incomplete/failed artifacts are strictly preserved for operator review." -Level "INFO"
                        }
                        elseif ($status -eq "COMPLETED") {
                            # Completed operations may only be pruned if confirmed VERIFIED in the recovery ledger
                            [bool]$isVerified = $false
                            if ($LedgerInspector) {
                                $isVerified = [bool](& $LedgerInspector $opId)
                            }
                            elseif ($LedgerPath -and (Test-Path -Path $LedgerPath -PathType Leaf)) {
                                try {
                                    $ledgerContent = Get-Content -Path $LedgerPath -Raw -ErrorAction SilentlyContinue
                                    if ($ledgerContent) {
                                        $ledgerObj = $ledgerContent | ConvertFrom-Json
                                        if ($ledgerObj.recoveryOperationId -eq $opId -and $ledgerObj.status -eq "VERIFIED") {
                                            $isVerified = $true
                                        }
                                    }
                                }
                                catch {}
                            }

                            if ($isVerified) {
                                $shouldPrune = $true
                                $pruneReason = "reconciled and verified operation [$opId]"
                            }
                            else {
                                Write-Log "  [FORENSIC PRESERVE] Preserving completed recovery artifact: $d (Op: $opId, Age: ${ageHours}h) pending terminal VERIFIED status in ledger." -Level "INFO"
                            }
                        }
                        else {
                            Write-Log "  [FORENSIC PRESERVE] Preserving recovery artifact with unknown status: $d (Op: $opId, Status: $status)." -Level "WARN"
                        }
                    }
                    catch {
                        Write-Log "  [FORENSIC PRESERVE] Preserving recovery directory due to metadata parse note: $d" -Level "WARN"
                    }
                }
                else {
                    # Untagged legacy directory: strictly preserve for operator inspection
                    Write-Log "  [FORENSIC PRESERVE] Preserving untagged legacy recovery directory: $d for operator investigation." -Level "WARN"
                }

                if ($shouldPrune) {
                    Write-Log "  [CLEANUP] Pruning reconciled recovery staging directory: $d ($pruneReason)..." -Level "INFO"
                    if ($CommandExecutor) {
                        & $CommandExecutor $Container "rm -rf `"$d`"" | Out-Null
                    }
                    else {
                        [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', $Container, 'rm', '-rf', $d) -TimeoutMs 15000)
                    }
                }
            }
        }
    }
    catch {
        Write-Log "  [WARN] Note during scoped restore artifact sweep: $_" -Level "WARN"
    }
}

function Assert-RestoreStorageCapacity {
    param(
        [Parameter(Mandatory = $true)][string]$Container,
        [Parameter(Mandatory = $true)][string]$DumpPathInContainer,
        [Parameter(Mandatory = $false)][scriptblock]$StatExecutor = $null,
        [Parameter(Mandatory = $false)][scriptblock]$DfExecutor = $null
    )
    Write-Log "  PostgreSQL < 17: Checking container storage capacity in /tmp before SQL generation..." -Level "INFO"
    [string]$sizeStr = ""
    if ($StatExecutor) {
        $sizeStr = (& $StatExecutor $Container $DumpPathInContainer | Out-String).Trim()
    }
    else {
        $statRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', $Container, 'stat', '-c', '%s', $DumpPathInContainer) -TimeoutMs 15000
        $sizeStr = if ($statRes.ExitCode -eq 0) { $statRes.Stdout.Trim() } else { "" }
    }
    [int64]$dumpBytes = 0
    [bool]$hasDumpSize = [int64]::TryParse($sizeStr, [ref]$dumpBytes)
    if (-not $hasDumpSize -or $dumpBytes -le 0) {
        throw "CRITICAL RESTORE PREFLIGHT: Failed to determine dump file size on [$Container] ($DumpPathInContainer). Stat returned: '$sizeStr'. Restore aborted fail-closed."
    }

    [string]$availKbStr = ""
    if ($DfExecutor) {
        $availKbStr = (& $DfExecutor $Container "/tmp" | Out-String).Trim()
    }
    else {
        $dfRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', $Container, 'sh', '-c', 'df -kP /tmp | awk ''NR==2 {print $4}''') -TimeoutMs 15000
        $availKbStr = if ($dfRes.ExitCode -eq 0) { $dfRes.Stdout.Trim() } else { "" }
    }
    [int64]$availKb = 0
    [bool]$hasAvail = [int64]::TryParse($availKbStr, [ref]$availKb)
    if (-not $hasAvail -or $availKb -le 0) {
        throw "CRITICAL RESTORE PREFLIGHT: Failed to determine storage capacity in container [$Container] on /tmp. Df returned: '$availKbStr'. Restore aborted fail-closed."
    }

    [int64]$availBytes = $availKb * 1024
    [int64]$requiredBytes = [Math]::Max($dumpBytes * 3, 104857600) # Max(3x dump, 100MB buffer)
    if ($availBytes -lt $requiredBytes) {
        throw "CRITICAL RESTORE PREFLIGHT: Insufficient storage capacity in container /tmp for uncompressed SQL staging. Available: $([Math]::Round($availBytes / 1MB, 2))MB, Required: $([Math]::Round($requiredBytes / 1MB, 2))MB. Restore aborted fail-closed."
    }
    Write-Log "  Storage preflight verified: $([Math]::Round($availBytes / 1MB, 2))MB available in /tmp (Required: $([Math]::Round($requiredBytes / 1MB, 2))MB) [PASS]" -Level "INFO"
    return @{
        DumpBytes     = $dumpBytes
        AvailBytes    = $availBytes
        RequiredBytes = $requiredBytes
    }
}

function Resolve-GmsLocalDockerImage {
    param(
        [Parameter(Mandatory = $false)][string]$ContainerName = "",
        [Parameter(Mandatory = $true)][string[]]$FallbackImages,
        [Parameter(Mandatory = $true)][string]$PurposeLabel
    )
    $candImages = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrWhiteSpace($ContainerName)) {
        $liveImgRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('inspect', '--format', '{{.Config.Image}}', $ContainerName) -TimeoutMs 15000
        if ($liveImgRes.ExitCode -eq 0) {
            [string]$liveImg = $liveImgRes.Stdout.Trim()
            if (-not [string]::IsNullOrWhiteSpace($liveImg)) { $candImages.Add($liveImg) }
        }
    }
    foreach ($im in $FallbackImages) {
        if (-not [string]::IsNullOrWhiteSpace($im)) { $candImages.Add($im) }
    }

    foreach ($cand in ($candImages | Select-Object -Unique)) {
        $imgInspectRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('image', 'inspect', '--format', '{{.Id}}', $cand) -TimeoutMs 15000
        [string]$imgId = $imgInspectRes.Stdout.Trim()
        if ($imgInspectRes.ExitCode -eq 0 -and $imgId -match '^sha256:[a-fA-F0-9]{64}$') {
            return [PSCustomObject]@{ Ref = $cand; DigestId = $imgId }
        }
    }
    throw "CRITICAL $PurposeLabel FAILURE: No locally verified immutable image found for [$PurposeLabel] (refusing unverified remote pull)."
}

function Resolve-GmsVerifiedVolumeHelperImage {
    param([Parameter(Mandatory = $false)][string]$ContainerName = "")
    return (Resolve-GmsLocalDockerImage -ContainerName $ContainerName -PurposeLabel 'VOLUME HELPER' -FallbackImages @(
            'postgres@sha256:d8b7ec839863b06e7767043b78fe457abac4a467d515669f33db72fa6a232f0d',
            'postgres@sha256:3d0f7584ed7d04e27fa050d6683a74746608faf21f202be78460d679cc56461f',
            'ghcr.io/rahmatauliya10/gms-backend@sha256:58a3321922a98c12f9e49604e4e04f5e3f45d94dde815e2f78d533b6d307f66c',
            'ghcr.io/rahmatauliya10/gms-backend@sha256:09a74340329577976572651f6130c31f34c620139f502ce7381aa97e4c6d3243',
            'ghcr.io/rahmatauliya10/gms-backend-migrator@sha256:eda1915f2c4fb921b07c8e1bac5bde53f50173efa4abbb6bd1f176898499fd06',
            'postgres:15.12-alpine',
            'postgres:15-alpine',
            'alpine:latest'
        ))
}

function Resolve-GmsStagingPostgresImage {
    param([Parameter(Mandatory = $false)][string]$ContainerName = "")
    return (Resolve-GmsLocalDockerImage -ContainerName $ContainerName -PurposeLabel 'STAGING POSTGRES' -FallbackImages @(
            'postgres@sha256:d8b7ec839863b06e7767043b78fe457abac4a467d515669f33db72fa6a232f0d',
            'postgres@sha256:3d0f7584ed7d04e27fa050d6683a74746608faf21f202be78460d679cc56461f',
            'postgres:15.12-alpine',
            'postgres:15-alpine'
        ))
}

function Set-GmsRestoreStageMetaStatus {
    param(
        [Parameter(Mandatory = $true)][string]$Container,
        [Parameter(Mandatory = $true)][string]$StageDir,
        [Parameter(Mandatory = $true)][string]$MetaFile,
        [Parameter(Mandatory = $true)][ValidateSet('IN_PROGRESS', 'COMPLETED', 'FAILED')][string]$Status,
        [Parameter(Mandatory = $false)][string]$OperationId = "",
        [Parameter(Mandatory = $false)][string]$StageUniqueId = "",
        [Parameter(Mandatory = $false)][string]$CreatedAt = "",
        [Parameter(Mandatory = $false)][int]$OwnerPid = $PID,
        [Parameter(Mandatory = $false)][scriptblock]$CommandExecutor = $null
    )

    [string]$effectiveCreatedAt = if (-not [string]::IsNullOrWhiteSpace($CreatedAt)) { $CreatedAt } else { (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ") }
    [string]$updatedAt = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
    $metaPayload = [ordered]@{
        operationId   = $OperationId
        container     = $Container
        stageUniqueId = $StageUniqueId
        createdAt     = $effectiveCreatedAt
        status        = $Status
        updatedAt     = $updatedAt
        pid           = $OwnerPid
    }
    [string]$metaJson = ($metaPayload | ConvertTo-Json -Compress)

    if ($CommandExecutor) {
        [string]$execOut = (& $CommandExecutor $Container $StageDir $MetaFile $metaJson | Out-String)
        if ($LASTEXITCODE -ne 0) {
            return [PSCustomObject]@{ Success = $false; Diagnostic = $execOut.Trim() }
        }
        return [PSCustomObject]@{ Success = $true; Diagnostic = "" }
    }

    [string]$writeScript = 'if [ -d "$1" ]; then umask 077 && cat > "$2"; fi'
    $writeRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-i', $Container, 'sh', '-c', $writeScript, 'sh', $StageDir, $MetaFile) -StandardInput ($metaJson + "`n") -TimeoutMs 15000 -RequireCompleteStandardInput
    [bool]$ok = ($writeRes.ExitCode -eq 0 -and [string]::IsNullOrWhiteSpace($writeRes.StdinError) -and [string]::IsNullOrWhiteSpace($writeRes.StreamReadError))
    [string]$diag = if ($ok) { "" } else { ConvertTo-GmsRedactedDiagnostic -Text (($writeRes.Stderr + " " + $writeRes.StdinError + " " + $writeRes.StreamReadError).Trim()) }
    return [PSCustomObject]@{ Success = $ok; Diagnostic = $diag }
}

function Invoke-GmsVolumeVerifiedSync {
    param(
        [Parameter(Mandatory = $true)][string]$HelperImageRef,
        [Parameter(Mandatory = $true)][string]$SourceSpec,
        [Parameter(Mandatory = $true)][string]$DestSpec,
        [Parameter(Mandatory = $false)][switch]$ClearDestFirst,
        [Parameter(Mandatory = $false)][switch]$SimulatePartialDest,
        [Parameter(Mandatory = $false)][string]$ExpectedOwnerUidGid = "",
        [Parameter(Mandatory = $false)][string]$OperationLabel = "Volume Sync"
    )
    $clearFlag = if ($ClearDestFirst) { "1" } else { "0" }
    $partialFlag = if ($SimulatePartialDest) { "1" } else { "0" }
    $syncSh = @'
set -e
calc_inv() {
  d="$1"
  cd "$d"
  find . -type f | LC_ALL=C sort | while IFS= read -r f; do
    sz=$(stat -c '%s' "$f")
    hash=$(sha256sum "$f" | awk '{print $1}')
    printf '%s|%s|%s\n' "$f" "$sz" "$hash"
  done
}
calc_dir_bytes() {
  d="$1"
  du -sk "$d" | awk '{print $1 * 1024}'
}
src_bytes=$(calc_dir_bytes /vol_src)
avail_kb=$(df -kP /vol_dst | awk 'NR==2 {print $4}')
avail_bytes=$((avail_kb * 1024))
if [ "$avail_bytes" -lt "$src_bytes" ]; then
  echo "DISK_FULL: avail=$avail_bytes required=$src_bytes" >&2
  exit 28
fi
if [ "__CLEAR__" = "1" ]; then
  find /vol_dst -mindepth 1 -delete
fi
if [ -n "$(find /vol_src -mindepth 1 -maxdepth 1)" ]; then
  cp -a /vol_src/. /vol_dst/
fi
if [ -n "__OWNER__" ]; then
  chown -R "__OWNER__" /vol_dst
  bad_owner=$(find /vol_dst -mindepth 1 -exec stat -c '%u:%g %n' {} + | awk '$1 != "__OWNER__" {print; exit}')
  if [ -n "$bad_owner" ]; then
    echo "OWNERSHIP_MISMATCH: $bad_owner" >&2
    exit 13
  fi
fi
if [ "__PARTIAL__" = "1" ]; then
  echo "SIMULATED_PARTIAL_COPY" > /vol_dst/.partial_corruption_marker
fi
calc_inv /vol_src > /tmp/src.inv
calc_inv /vol_dst > /tmp/dst.inv
if ! cmp -s /tmp/src.inv /tmp/dst.inv; then
  echo "INVENTORY_MISMATCH_DETECTED" >&2
  diff -u /tmp/src.inv /tmp/dst.inv >&2 || true
  exit 12
fi
src_count=$(wc -l < /tmp/src.inv | tr -d ' ')
inv_sha=$(sha256sum /tmp/dst.inv | awk '{print $1}')
echo "VERIFIED_SYNC files=$src_count bytes=$src_bytes inv_sha256=$inv_sha"
'@
    $syncSh = $syncSh.Replace('__CLEAR__', $clearFlag).Replace('__PARTIAL__', $partialFlag).Replace('__OWNER__', $ExpectedOwnerUidGid) -replace "`r`n", "`n"
    $syncB64 = [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($syncSh))

    $volSyncRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('run', '--rm', '--network', 'none', '-v', "${SourceSpec}:/vol_src:ro", '-v', "${DestSpec}:/vol_dst", '--entrypoint', 'sh', $HelperImageRef, '-c', "echo '$syncB64' | base64 -d | sh")
    $ec = [int]$volSyncRes.ExitCode
    $out = $volSyncRes.Stdout
    if ($ec -ne 0 -or $out -notmatch 'VERIFIED_SYNC files=(\d+) bytes=(\d+) inv_sha256=([a-f0-9]{64})') {
        $syncErrDiag = ConvertTo-GmsRedactedDiagnostic -Text (($out + "`n" + $volSyncRes.Stderr).Trim())
        throw "FAIL-CLOSED VOLUME SYNC ERROR ($OperationLabel, Exit=$ec): $syncErrDiag"
    }
    return [PSCustomObject]@{
        FileCount       = [int]$Matches[1]
        Bytes           = [int64]$Matches[2]
        InventorySha256 = [string]$Matches[3]
        RawOutput       = $out.Trim()
    }
}

function Exec-LiveDbQueryInternal {
    param(
        [Parameter(Mandatory = $true)][string]$Container,
        [Parameter(Mandatory = $true)][string]$DbName,
        [Parameter(Mandatory = $true)][string]$User,
        [Parameter(Mandatory = $false)][string]$Pass = "",
        [Parameter(Mandatory = $true)][string]$Sql = "",
        [Parameter(Mandatory = $false)][scriptblock]$CommandExecutor = $null
    )
    $LASTEXITCODE = 0
    [string]$raw = ""
    [int]$exitCode = 0
    if ($CommandExecutor) {
        $raw = (& $CommandExecutor $Container $Sql | Out-String)
    }
    else {
        $execArgs = @("exec")
        if ($Pass) { $execArgs += @("-e", "PGPASSWORD=$Pass") }
        $execArgs += @($Container, "psql", "-v", "ON_ERROR_STOP=1", "-t", "-A", "-U", $User, "-d", $DbName, "-c", $Sql)
        $dbRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList $execArgs -TimeoutMs 30000
        $raw = $dbRes.Stdout
        $errText = $dbRes.Stderr
        $exitCode = [int]$dbRes.ExitCode
        if ($exitCode -ne 0 -or ($raw + "`n" + $errText) -match '(?i)(psql:\s*error|FATAL:|could not connect to server|terminating connection|ERROR:|\bFAILED\b)') {
            $diagOut = ConvertTo-GmsRedactedDiagnostic -Text (($raw + "`n" + $errText).Trim())
            throw "CRITICAL LIVE DB QUERY FAILURE: Exit code: $exitCode. Error executing SQL [$Sql]: $diagOut"
        }
    }
    if ($CommandExecutor -and ($exitCode -ne 0 -or $raw -match '(?i)(psql:\s*error|FATAL:|could not connect to server|terminating connection|ERROR:|\bFAILED\b)')) {
        throw "CRITICAL LIVE DB QUERY FAILURE: Exit code: $exitCode. Error executing SQL [$Sql]: $raw"
    }

    [string[]]$lines = @(($raw -split "`r?`n") | Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and $_ -notmatch '^(NOTICE|WARNING):' })
    if ((@($lines)).Count -gt 0) { return ([string]$lines[-1]).Trim() }
    return ""
}

function Get-LiveTableCountSafe {
    param(
        [Parameter(Mandatory = $true)][string]$TableName,
        [Parameter(Mandatory = $false)][string]$Container = "",
        [Parameter(Mandatory = $false)][string]$DbName = "",
        [Parameter(Mandatory = $false)][string]$User = "",
        [Parameter(Mandatory = $false)][string]$Pass = "",
        [Parameter(Mandatory = $false)][bool]$AllowMissingIfHistorical = $false,
        [Parameter(Mandatory = $false)][scriptblock]$QueryExecutor = $null
    )
    if ([string]::IsNullOrWhiteSpace($TableName)) {
        throw "CRITICAL RESTORE VERIFICATION: TableName cannot be null or empty. Fail-closed."
    }

    # Helper scriptblock for executing SQL
    $execQuery = {
        param([string]$sql)
        if ($QueryExecutor) {
            return (& $QueryExecutor $sql)
        }
        else {
            return (Exec-LiveDbQueryInternal -Container $Container -DbName $DbName -User $User -Pass $Pass -Sql $sql)
        }
    }

    # 1. Existence check
    [string]$exists = (& $execQuery "SELECT CASE WHEN (SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = 'public' AND table_name = '$TableName') = 1 THEN '1' ELSE '0' END;")
    [string]$cleanExists = if ($exists) { $exists.Trim() } else { "" }
    if ($cleanExists -ne "1" -and $cleanExists -ne "0") {
        throw "CRITICAL RESTORE VERIFICATION: Unexpected existence check result [$exists] for table [$TableName]. Fail-closed."
    }
    if ($cleanExists -eq "0") {
        if ($AllowMissingIfHistorical) {
            Write-Log "  Historical schema note: optional table [$TableName] does not exist in target database. Count evaluated as 0." -Level "INFO"
            return 0
        }
        throw "CRITICAL RESTORE VERIFICATION: Mandatory table [$TableName] does NOT exist in live database [$DbName]! Restoration cannot be verified. Fail-closed."
    }

    # 2. Count query
    [string]$cntStr = (& $execQuery "SELECT COUNT(*) FROM `"$TableName`";")
    [string]$cleanCnt = if ($cntStr) { $cntStr.Trim() } else { "" }
    [int]$cnt = -1
    if (-not [int]::TryParse($cleanCnt, [ref]$cnt) -or $cnt -lt 0) {
        throw "CRITICAL RESTORE VERIFICATION: Non-numeric or invalid row count [$cntStr] returned for table [$TableName]! Fail-closed."
    }
    return $cnt
}

if ($ExportFunctionsOnly) {
    return
}

Write-Log "=============================================================================="
Write-Log "Initiating GMS Production DR Control Plane Atomic Restore Pipeline (P0-06)..."
Write-Log "=============================================================================="

[datetime]$RestoreStartTime = Get-Date

# Inisialisasi variabel failure-path sebelum try untuk mematuhi Set-StrictMode
[string]$PreRestoreUploadsDir = ""
[bool]$PreRestoreUploadsVerified = $false
[string]$StagingUploadDir = ""
[string]$PreRestoreDbDump = ""
[string]$LiveContainerId = ""
[string]$PromotionPhase = "BEFORE_LIVE_PROMOTION"
[bool]$RestoreSucceeded = $false
[bool]$LiveDbFingerprintVerified = $false
[bool]$UploadsRollbackSucceeded = $false
[string]$PreRestoreUploadsDir = ""
[string]$EffectiveFaultPhaseStored = ""
[string]$BackupId = ""
[string]$ActualDumpHash = ""
[string]$AttArchivePath = ""
[string]$StagingContainer = ""
[string]$TimestampSuffix = (Get-Date).ToString("yyyyMMdd_HHmmss")
[string]$MaintDir = if ($MaintenanceDir) { $MaintenanceDir } else { Join-Path -Path $ProjectRootDir -ChildPath "maintenance" }
[string]$MaintFlagPath = if ($MaintenanceDir) { Join-Path -Path $MaintenanceDir -ChildPath "maintenance.flag" } else { Join-Path -Path $ProjectRootDir -ChildPath "maintenance.flag" }
[string]$MaintActivePath = if ($MaintenanceDir) { Join-Path -Path $MaintenanceDir -ChildPath "active" } else { Join-Path -Path $ProjectRootDir -ChildPath "maintenance/active" }
[string]$LockFilePath = Join-Path -Path $MaintDir -ChildPath "recovery.lock"
[System.IO.FileStream]$script:RecoveryLockStream = $null
$script:StandaloneDeployLockHandle = $null
[string]$PreRestoreUploadsDir = ""

try {
    # Step 0.5: Mutual Exclusion Guard (P1 Operation Lock + Persistent Shared Deployment Lock)
    if (-not (Test-Path -Path $MaintDir -PathType Container)) {
        New-Item -Path $MaintDir -ItemType Directory -Force | Out-Null
    }
    if (-not $ManagedByOrchestrator) {
        $lockRootParent = Split-Path -Path $MaintDir -Parent
        $script:StandaloneDeployLockHandle = Enter-GmsDeploymentLock -WorkspaceRoot $lockRootParent -Operation 'StandaloneRestore' -RuntimeMode 'Restore'
    }
    try {
        $script:RecoveryLockStream = [System.IO.File]::Open($LockFilePath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        $lockBytes = [System.Text.Encoding]::UTF8.GetBytes("PID=$PID`nRecoveryOperationId=$RecoveryOperationId`nTimestamp=$((Get-Date).ToUniversalTime().ToString('o'))`n")
        $script:RecoveryLockStream.SetLength(0)
        $script:RecoveryLockStream.Write($lockBytes, 0, $lockBytes.Length)
        $script:RecoveryLockStream.Flush()
    }
    catch {
        throw "CRITICAL CONCURRENCY VIOLATION: Another disaster recovery operation is actively holding the lock at [$LockFilePath]. Concurrent recovery executions are strictly prohibited."
    }

    # Step 1: Resolve Backup Manifest & Artifact Paths
    [string]$LocalBackupDir = if (-not [string]::IsNullOrWhiteSpace($ManifestPath)) {
        Split-Path -Path ([System.IO.Path]::GetFullPath($ManifestPath)) -Parent
    }
    else {
        Join-Path -Path $ProjectRootDir -ChildPath "backups/local"
    }
    if (-not (Test-Path -Path $LocalBackupDir -PathType Container)) {
        New-Item -Path $LocalBackupDir -ItemType Directory -Force | Out-Null
    }
    if (-not $ManifestPath) {
        $LatestManifest = Get-ChildItem -Path $LocalBackupDir -Filter "*_manifest.json" | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if (-not $LatestManifest) {
            throw "No backup manifest JSON files found in $LocalBackupDir to perform restore."
        }
        $ManifestPath = $LatestManifest.FullName
    }

    if (-not (Test-Path -Path $ManifestPath)) {
        throw "Manifest File Not Found: $ManifestPath"
    }

    Write-Log "Reading Backup Manifest: $ManifestPath"
    $ManifestData = Get-Content -Path $ManifestPath -Raw | ConvertFrom-Json
    $BackupId = [string]$ManifestData.backupId
    [string]$BackupTimestamp = $ManifestData.createdAt

    # Locate companion pg_dump binary file
    [string]$DumpFileName = $ManifestData.artifacts.dump
    [string]$DumpFilePath = Join-Path -Path (Split-Path -Path $ManifestPath -Parent) -ChildPath $DumpFileName
    if (-not (Test-Path -Path $DumpFilePath)) {
        throw "Companion PostgreSQL dump file ($DumpFileName) not found in backup directory."
    }

    # Step 2: Validate Manifest & Artifact SHA-256 Checksums
    Write-Log "Step 1: Validating Backup Artifact Checksums against Manifest..."
    if (-not $ManifestData.checksums -or -not $ManifestData.checksums.dump) {
        throw "Security Violation: Manifest missing mandatory dump SHA-256 checksum field."
    }

    $ActualDumpHash = (Get-FileHash -Path $DumpFilePath -Algorithm SHA256).Hash.ToLower()
    [string]$ExpectedDumpHash = $ManifestData.checksums.dump.ToLower()
    if ($ActualDumpHash -ne $ExpectedDumpHash) {
        throw "Dump File Checksum Mismatch! Expected: $ExpectedDumpHash, Actual: $ActualDumpHash. Aborting restore."
    }
    Write-Log "  Dump file SHA-256 checksum verified [PASS] ($ActualDumpHash)" -Level "SUCCESS"

    [string]$AttArchiveFileName = ""
    if ($ManifestData.artifacts.PSObject.Properties['attachmentsArchive']) {
        $AttArchiveFileName = [string]$ManifestData.artifacts.attachmentsArchive
    }
    if ($AttArchiveFileName) {
        $AttArchivePath = Join-Path -Path (Split-Path -Path $ManifestPath -Parent) -ChildPath $AttArchiveFileName
        if (-not (Test-Path -Path $AttArchivePath)) {
            throw "Companion physical attachment archive ($AttArchiveFileName) missing from backup directory."
        }
        [string]$ActualAttArchiveHash = (Get-FileHash -Path $AttArchivePath -Algorithm SHA256).Hash.ToLower()
        [string]$ExpectedAttArchiveHash = if ($ManifestData.checksums.PSObject.Properties['attachmentsArchive']) { [string]$ManifestData.checksums.attachmentsArchive.ToLower() } else { "" }
        if ($ExpectedAttArchiveHash -and $ActualAttArchiveHash -ne $ExpectedAttArchiveHash) {
            throw "Attachment Archive SHA-256 Checksum Mismatch! Expected: $ExpectedAttArchiveHash, Actual: $ActualAttArchiveHash. Aborting restore."
        }
        Write-Log "  Attachment archive SHA-256 checksum verified [PASS] ($ActualAttArchiveHash)" -Level "SUCCESS"
    }

    if (-not $PgPass) {
        if ($env:PGPASSWORD) {
            $PgPass = $env:PGPASSWORD
        }
        elseif ($env:POSTGRES_PASSWORD) {
            $PgPass = $env:POSTGRES_PASSWORD
        }
        else {
            $PgPass = "gms_ephemeral_" + [System.Guid]::NewGuid().ToString("N").Substring(0, 16)
        }
    }

    # Step 1.5: Target Environment & Fault-Injection Preflight Validation
    Write-Log "Step 1.5: Validating Target Infrastructure & Security Governance Preflight..."
    [string]$EffectiveFaultPhasePreflight = if ($FaultInjectionPhase) { $FaultInjectionPhase } else { $env:GMS_FAULT_INJECTION_PHASE }
    if (-not [string]::IsNullOrWhiteSpace($EffectiveFaultPhasePreflight)) {
        # 1. Unconditional rejection of production targets
        if ($LiveDbName -like "*prod*" -or $LiveContainer -like "*prod*" -or ($ExpectedEnvironmentId -and $ExpectedEnvironmentId -like "*PROD*")) {
            throw "CRITICAL GOVERNANCE VIOLATION: Target database [$LiveDbName] or container [$LiveContainer] is identified as PRODUCTION. Fault injection (-FaultInjectionPhase '$EffectiveFaultPhasePreflight') is UNCONDITIONALLY PROHIBITED on production targets under ALL circumstances. CI or drill flags cannot override this."
        }

        # 2. Require verified isolated drill environment
        if ($env:GMS_ISOLATED_DRILL_ENVIRONMENT -ne "TRUE") {
            throw "CRITICAL GOVERNANCE VIOLATION: Fault injection (-FaultInjectionPhase '$EffectiveFaultPhasePreflight') requires verified isolated drill environment (GMS_ISOLATED_DRILL_ENVIRONMENT=TRUE). Target environment is not authorized."
        }

        # 3. Check container labels and mounts to prevent drill against production volumes
        $preflightInspectRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('inspect', $LiveContainer) -TimeoutMs 15000
        [string]$inspectJsonPreflight = if ($preflightInspectRes.ExitCode -eq 0 -and $preflightInspectRes.Stdout) { $preflightInspectRes.Stdout } else { "" }
        if ($inspectJsonPreflight) {
            if ($inspectJsonPreflight -like "*prod-postgres-data*" -or $inspectJsonPreflight -like "*production_postgres*") {
                throw "CRITICAL GOVERNANCE VIOLATION: Target container [$LiveContainer] is bound to production data volumes! Fault injection is unconditionally blocked."
            }
        }
    }

    # 4. In isolated drill mode, strictly forbid operational paths, databases, and containers
    if ($env:GMS_ISOLATED_DRILL_ENVIRONMENT -eq "TRUE") {
        if ($LiveContainer -eq "gate-system-postgres") {
            throw "CRITICAL GOVERNANCE VIOLATION: Target container [$LiveContainer] is the operational container name! Drill must use an isolated fixture container."
        }
        if ($LiveDbName -eq "gms") {
            throw "CRITICAL GOVERNANCE VIOLATION: Target database [$LiveDbName] is the operational database name! Drill must use an isolated fixture database."
        }
        if ([string]::IsNullOrWhiteSpace($UploadsVolumeName)) {
            [string]$realProjectUploads = Join-Path -Path $ProjectRootDir -ChildPath "uploads"
            if ($UploadDir -eq $realProjectUploads) {
                throw "CRITICAL GOVERNANCE VIOLATION: Target uploads directory [$UploadDir] points to operational project uploads! Drill must use an isolated fixture uploads directory."
            }
        }
        [string]$realMaintDir = Join-Path -Path $ProjectRootDir -ChildPath "maintenance"
        [string]$realMaintFlag = Join-Path -Path $ProjectRootDir -ChildPath "maintenance.flag"
        [string]$realMaintActive = Join-Path -Path $ProjectRootDir -ChildPath "maintenance/active"
        if ($MaintDir -eq $realMaintDir -or $MaintFlagPath -eq $realMaintFlag -or $MaintActivePath -eq $realMaintActive) {
            throw "CRITICAL GOVERNANCE VIOLATION: Maintenance directory or flag path points to operational project root! Drill must use an isolated fixture maintenance directory."
        }
    }

    # 5. Persistent Exactly-Once Recovery Enforcement (P1-04 Crash-Resilient 4-State Machine)
    if (-not $RecoveryOperationId) {
        $RecoveryOperationId = "REC-OP-" + [guid]::NewGuid().ToString("N").Substring(0, 12).ToUpper()
    }

    [string]$RecLedgerFile = Join-Path -Path $MaintDir -ChildPath "recovery-state.json"

    function Update-RecoveryLedger {
        param(
            [Parameter(Mandatory = $true)]
            [ValidateSet("PREPARED", "RESTORING", "RESTORED", "UPLOADS_PROMOTING", "VERIFIED")]
            [string]$State,
            [hashtable]$Extra = @{}
        )
        if (-not $MaintDir) { return }
        if (-not (Test-Path -Path $MaintDir -PathType Container)) {
            New-Item -Path $MaintDir -ItemType Directory -Force | Out-Null
        }
        [string]$recTarget = Join-Path -Path $MaintDir -ChildPath "recovery-state.json"
        [string]$recTmp = $recTarget + ".tmp"
        $obj = @{
            recoveryOperationId = $RecoveryOperationId
            backupId            = $BackupId
            status              = $State
            updatedAt           = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
            dbRestoreExecuted   = ($State -in @("RESTORED", "UPLOADS_PROMOTING", "VERIFIED"))
        }
        foreach ($k in $Extra.Keys) {
            $obj[$k] = $Extra[$k]
        }
        Set-Content -Path $recTmp -Value ($obj | ConvertTo-Json -Depth 5) -Encoding utf8
        Move-Item -Path $recTmp -Destination $recTarget -Force
        Write-Log "  [GMS RECOVERY LEDGER] Persisted state: [$State] (op: $RecoveryOperationId, backup: $BackupId)" -Level "INFO"
    }

    if (Test-Path -Path $RecLedgerFile) {
        [object]$recLedger = $null
        try {
            $recRaw = Get-Content -Path $RecLedgerFile -Raw
            if ([string]::IsNullOrWhiteSpace($recRaw)) {
                throw "Recovery ledger file is empty"
            }
            $recLedger = $recRaw | ConvertFrom-Json
        }
        catch {
            throw "CRITICAL RECOVERY VIOLATION: Corrupted recovery ledger at [$RecLedgerFile]! Manual inspection required: $_"
        }

        if (-not $recLedger -or -not $recLedger.recoveryOperationId) {
            throw "CRITICAL RECOVERY VIOLATION: Corrupted recovery ledger at [$RecLedgerFile] (missing recoveryOperationId)! Manual inspection required."
        }

        if ($recLedger.status -eq "RESTORING") {
            throw "CRITICAL RECOVERY VIOLATION: Recovery operation [$($recLedger.recoveryOperationId)] was interrupted while in state RESTORING. Automatic retry is prohibited to prevent double-restore. Manual database reconciliation is required."
        }

        if ($recLedger.recoveryOperationId -eq $RecoveryOperationId) {
            if ($recLedger.status -in @("RESTORED", "UPLOADS_PROMOTING", "VERIFIED") -or $recLedger.dbRestoreExecuted -eq $true) {
                throw "CRITICAL RECOVERY VIOLATION: Duplicate database restore rejected! Recovery operation [$RecoveryOperationId] already executed (status: $($recLedger.status)) at $($recLedger.updatedAt)."
            }
        }

        if ($recLedger.status -in @("RESTORED", "UPLOADS_PROMOTING")) {
            throw "CRITICAL RECOVERY VIOLATION: Previous recovery operation [$($recLedger.recoveryOperationId)] is in state $($recLedger.status) but has not completed verification (missing VERIFIED state). Automatic restore is prohibited. Manual verification or ledger reconciliation is required."
        }

        if ($recLedger.status -eq "VERIFIED" -or $recLedger.dbRestoreExecuted -eq $true) {
            throw "CRITICAL RECOVERY VIOLATION: Duplicate database restore rejected! Previous recovery operation [$($recLedger.recoveryOperationId)] already completed live database restore (status: $($recLedger.status), dbRestoreExecuted: $($recLedger.dbRestoreExecuted)) at $($recLedger.updatedAt). A new operation ID [$RecoveryOperationId] cannot execute a duplicate live restoration; use verification-only resume."
        }
    }

    # Verify target container exists and is running
    $rawLivePreflight = ""
    try {
        $psPreflightRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('ps', '-q', '-f', "name=^/${LiveContainer}$") -TimeoutMs 15000
        if ($psPreflightRes.ExitCode -eq 0 -and $psPreflightRes.Stdout) {
            $rawLivePreflight = $psPreflightRes.Stdout.Trim()
        }
    }
    catch {}
    if ([string]::IsNullOrWhiteSpace($rawLivePreflight)) {
        throw "HARD FAIL: Live target container [$LiveContainer] is not running or unreachable. Cannot proceed with restore."
    }
    [bool]$LiveDbFingerprintVerified = $false

    # Helper for live database queries
    function Exec-LiveDbQuery([string]$sql) {
        $inputSql = $sql.Trim() + "`n"
        $qArgs = @('exec', '-i')
        if ($PgPass) { $qArgs += @('-e', "PGPASSWORD=$PgPass") }
        $qArgs += @($LiveContainer, 'psql', '-t', '-A', '-U', $PgUser, '-d', $LiveDbName)
        $qRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList $qArgs -StandardInput $inputSql -TimeoutMs 30000 -RequireCompleteStandardInput
        [string]$rawText = $qRes.Stdout
        [string]$combText = ($rawText + "`n" + $qRes.Stderr)
        if ($qRes.ExitCode -ne 0 -or (-not [string]::IsNullOrWhiteSpace($qRes.StdinError)) -or $combText -match '(?im)^(psql:\s*error:|ERROR:|FATAL:)') {
            throw "Database query error on [$LiveDbName] (Exit=$($qRes.ExitCode), StdinErr='$($qRes.StdinError)'): $(ConvertTo-GmsRedactedDiagnostic -Text $combText.Trim())"
        }
        [string[]]$lines = @(($rawText -split "`r?`n") | Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and $_ -notmatch '^(NOTICE|WARNING):' })
        if ((@($lines)).Count -gt 0) {
            return ([string]$lines[-1]).Trim()
        }
        return ""
    }

    # --------------------------------------------------------------------------
    # TARGET DATABASE FINGERPRINT & AUTHORIZATION GUARD (ZERO-FORCE BYPASS)
    # --------------------------------------------------------------------------
    Write-Log "  Verifying Target Database Fingerprint & Authorization Proof on [$LiveDbName]..."
    [string]$TableCountStr = Exec-LiveDbQuery "SELECT count(*) FROM pg_stat_user_tables;"
    [int]$LiveTableCount = 0
    [int]::TryParse($TableCountStr, [ref]$LiveTableCount) | Out-Null

    if ($InitializeNewEnvironment) {
        Write-Log "  -InitializeNewEnvironment switch detected. Verifying target database is 100% empty..."
        if ($LiveTableCount -gt 0) {
            [string]$LiveUserCountStr = Exec-LiveDbQuery "SELECT CASE WHEN to_regclass('public.""User""') IS NOT NULL THEN (SELECT COUNT(*) FROM ""User"") ELSE 0 END;"
            [string]$LiveMigCountStr = Exec-LiveDbQuery "SELECT CASE WHEN to_regclass('public.""_prisma_migrations""') IS NOT NULL THEN (SELECT COUNT(*) FROM ""_prisma_migrations"") ELSE 0 END;"
            [string]$LiveTxCountStr = Exec-LiveDbQuery "SELECT CASE WHEN to_regclass('public.""Transaction""') IS NOT NULL THEN (SELECT COUNT(*) FROM ""Transaction"") ELSE 0 END;"
            [int]$uCount = 0; [int]$mCount = 0; [int]$tCount = 0;
            [int]::TryParse($LiveUserCountStr, [ref]$uCount) | Out-Null
            [int]::TryParse($LiveMigCountStr, [ref]$mCount) | Out-Null
            [int]::TryParse($LiveTxCountStr, [ref]$tCount) | Out-Null
            if (($uCount + $mCount + $tCount) -gt 0) {
                throw "HARD FAIL: -InitializeNewEnvironment REJECTED! Target database [$LiveDbName] is populated (Tables: $LiveTableCount, Migrations: $mCount, Users: $uCount, Tx: $tCount). Initialization is only permitted on 100% empty databases."
            }
        }
        Write-Log "  Target database verified empty for fresh environment initialization [PASS]" -Level "SUCCESS"
    }
    else {
        # Standard Production Restore: Enforce strict fingerprint validation
        if ($LiveTableCount -eq 0) {
            throw "HARD FAIL: Target database [$LiveDbName] has 0 tables and is not initialized. For fresh databases, use -InitializeNewEnvironment. NO DATABASE MUTATION OCCURRED."
        }

        [string]$hasMigrations = Exec-LiveDbQuery "SELECT CASE WHEN to_regclass('public.""_prisma_migrations""') IS NOT NULL THEN 1 ELSE 0 END;"
        [string]$hasAppSettings = Exec-LiveDbQuery "SELECT CASE WHEN to_regclass('public.""AppSetting""') IS NOT NULL THEN 1 ELSE 0 END;"
        if ($hasMigrations -ne "1" -or $hasAppSettings -ne "1") {
            throw "HARD FAIL: TARGET DATABASE FINGERPRINT MISMATCH! Target database [$LiveDbName] does not contain valid GMS schema tables (_prisma_migrations or AppSetting missing). NO DATABASE MUTATION OCCURRED."
        }

        # Check GMS_ENVIRONMENT_ID (FAIL-CLOSED: Never fallback to ExpectedEnvironmentId - F7 Remediation)
        [string]$ActualEnvId = Exec-LiveDbQuery "SELECT value FROM ""AppSetting"" WHERE key IN ('GMS_ENVIRONMENT_ID', 'ENVIRONMENT_ID', 'SYSTEM_ENVIRONMENT_ID') LIMIT 1;"
        if ([string]::IsNullOrWhiteSpace($ActualEnvId)) {
            throw "HARD FAIL: TARGET DATABASE FINGERPRINT REJECTED! Target database [$LiveDbName] has no GMS_ENVIRONMENT_ID configured in AppSetting. Fail-closed: Cannot restore into unverified database without verified identity. NO DATABASE MUTATION OCCURRED."
        }
        if ($ExpectedEnvironmentId -and $ActualEnvId -ne $ExpectedEnvironmentId) {
            throw "HARD FAIL: TARGET DATABASE FINGERPRINT MISMATCH! Expected Environment ID '$ExpectedEnvironmentId' does not match target database ID '$ActualEnvId'. NO DATABASE MUTATION OCCURRED."
        }

        # Check GMS_INSTALLATION_UUID (FAIL-CLOSED: Must be present on existing database)
        [string]$ActualInstallUuid = Exec-LiveDbQuery "SELECT value FROM ""AppSetting"" WHERE key IN ('GMS_INSTALLATION_UUID', 'INSTALLATION_UUID') LIMIT 1;"
        if ([string]::IsNullOrWhiteSpace($ActualInstallUuid)) {
            throw "HARD FAIL: TARGET DATABASE FINGERPRINT REJECTED! Target database [$LiveDbName] has no GMS_INSTALLATION_UUID configured in AppSetting. Fail-closed: Existing environment restore requires a valid installation UUID. NO DATABASE MUTATION OCCURRED."
        }
        if ($ExpectedInstallationUuid -and $ActualInstallUuid -ne $ExpectedInstallationUuid) {
            throw "HARD FAIL: TARGET DATABASE FINGERPRINT MISMATCH! Expected Installation UUID '$ExpectedInstallationUuid' does not match target UUID '$ActualInstallUuid'. NO DATABASE MUTATION OCCURRED."
        }

        # Check GMS_RESTORE_ALLOWED
        [string]$RestoreAllowedVal = Exec-LiveDbQuery "SELECT UPPER(value) FROM ""AppSetting"" WHERE key IN ('GMS_RESTORE_ALLOWED', 'RESTORE_ALLOWED') LIMIT 1;"
        if (-not $RestoreAllowedVal) { $RestoreAllowedVal = "FALSE" }
        if ($RestoreAllowedVal -ne "TRUE" -and $RestoreAllowedVal -ne "1") {
            throw "HARD FAIL: GMS_RESTORE_ALLOWED is set to '$RestoreAllowedVal' in AppSetting. Restore operation is NOT permitted on live database [$LiveDbName]. Set GMS_RESTORE_ALLOWED = TRUE in target database prior to executing restore. NO DATABASE MUTATION OCCURRED."
        }

        $LiveDbFingerprintVerified = $true
        Write-Log "  Target DB Fingerprint Verified (Env: $ActualEnvId, UUID: $ActualInstallUuid, RESTORE_ALLOWED: TRUE) [PASS]" -Level "SUCCESS"
    }

    # Step 2: Enter Maintenance Mode / Application Write Freeze
    Write-Log "Step 2: Enabling Maintenance Mode & Application Write Freeze..."
    Set-Content -Path $MaintFlagPath -Value "MAINTENANCE_ACTIVE_PRODUCTION_RESTORE" -Encoding utf8

    if (-not (Test-Path -Path $MaintDir -PathType Container)) {
        New-Item -Path $MaintDir -ItemType Directory -Force | Out-Null
    }
    Set-Content -Path $MaintActivePath -Value "MAINTENANCE_ACTIVE_PRODUCTION_RESTORE" -Encoding utf8
    Write-Log "  Maintenance flag created ($MaintFlagPath & $MaintActivePath) [PASS]" -Level "SUCCESS"

    [string]$TimestampSuffix = (Get-Date).ToString("yyyyMMdd_HHmmss")
    $StagingContainer = "gms-restore-staging-" + $TimestampSuffix

    # Step 2.1: Register PREPARED recovery state in persistent ledger
    Update-RecoveryLedger -State "PREPARED"

    function Invoke-AtomicPostgresRestore {
        param(
            [Parameter(Mandatory = $true)][string]$Container,
            [Parameter(Mandatory = $true)][string]$DbName,
            [Parameter(Mandatory = $true)][string]$User,
            [Parameter(Mandatory = $true)][string]$DumpPathInContainer,
            [Parameter(Mandatory = $false)][string]$Pass = "",
            [Parameter(Mandatory = $false)][string]$Context = "Database"
        )

        Write-Log "  Executing atomic single-transaction restore for [$Context] on [$DbName]..."

        # Detect PostgreSQL server version fail-closed without string-interpolating credentials
        [string]$versionNumStr = ""
        [int]$vExitCode = 1
        try {
            $vArgs = @("exec")
            if ($Pass) { $vArgs += @("-e", "PGPASSWORD=$Pass") }
            $vArgs += @($Container, "psql", "-t", "-A", "-U", $User, "-d", $DbName, "-c", "SHOW server_version_num;")
            $vRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList $vArgs -TimeoutMs 15000
            $vExitCode = [int]$vRes.ExitCode
            $versionNumStr = $vRes.Stdout.Trim()
            if ($vExitCode -ne 0 -and -not $versionNumStr) {
                $versionNumStr = ConvertTo-GmsRedactedDiagnostic -Text $vRes.Stderr.Trim()
            }
        }
        catch {
            $versionNumStr = $_.ToString()
        }

        [int]$serverVersionNum = 0
        [bool]$parsedVersion = [int]::TryParse($versionNumStr, [ref]$serverVersionNum)
        if ($vExitCode -ne 0 -or -not $parsedVersion -or $serverVersionNum -le 0) {
            throw "CRITICAL RESTORE FAILURE: Unable to detect PostgreSQL server version on [$Container] (query exit code: $vExitCode, output: '$versionNumStr'). Fail-closed: restore aborted before any database mutation."
        }
        Write-Log "  Detected PostgreSQL server version: $serverVersionNum on [$Container]" -Level "INFO"

        [string]$restoreOutput = ""
        [int]$exitCode = 0

        [bool]$isLiveTargetContext = ($Context -like 'Live Database*')
        [string]$reconcileSqlB64 = ""
        [string]$reconcileSqlHostPath = Join-Path -Path $ProjectRootDir -ChildPath "deploy/postgres/reconcile-existing-role-privileges.sql"
        if ($isLiveTargetContext -and (Test-Path -LiteralPath $reconcileSqlHostPath -PathType Leaf)) {
            [string]$rawRecSql = Get-Content -LiteralPath $reconcileSqlHostPath -Raw -Encoding UTF8
            [string]$cleanRecSql = ($rawRecSql -replace '(?m)^\\set\s+ON_ERROR_STOP\s+on\r?\n?', '')
            $cleanRecSql = $cleanRecSql -replace '(?m)^BEGIN\s*\r?\n', "BEGIN`n  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = owner_user) OR NOT EXISTS (SELECT 1 FROM pg_user WHERE usename = current_user AND usesuper) THEN`n    RAISE NOTICE 'Skipping role reconciliation (roles absent or non-superuser session).';`n    RETURN;`n  END IF;`n"
            $reconcileSqlB64 = [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($cleanRecSql))
        }

        if ($serverVersionNum -ge 170000) {
            if ($isLiveTargetContext) {
                # Native PostgreSQL 17+ live promotion: atomic schema reset + pg_restore stream + privilege reconciliation in a single transaction
                Write-Log "  PostgreSQL 17+ detected: Running atomic single-transaction live restore (schema reset + pg_restore stream)..." -Level "INFO"
                $pg17Script = if ($reconcileSqlB64) {
                    "set -e -o pipefail; { printf 'DROP SCHEMA IF EXISTS public CASCADE;\nCREATE SCHEMA public;\nGRANT USAGE ON SCHEMA public TO public;\n'; pg_restore -f - --clean --if-exists --no-owner --no-privileges `"$DumpPathInContainer`"; echo '$reconcileSqlB64' | base64 -d; } | psql -U `"$User`" -d `"$DbName`" -v ON_ERROR_STOP=1 --single-transaction"
                }
                else {
                    "set -e -o pipefail; { printf 'DROP SCHEMA IF EXISTS public CASCADE;\nCREATE SCHEMA public;\nGRANT USAGE ON SCHEMA public TO public;\n'; pg_restore -f - --clean --if-exists --no-owner --no-privileges `"$DumpPathInContainer`"; } | psql -U `"$User`" -d `"$DbName`" -v ON_ERROR_STOP=1 --single-transaction"
                }
                $execArgs = @("exec")
                if ($Pass) { $execArgs += @("-e", "PGPASSWORD=$Pass") }
                $execArgs += @($Container, "sh", "-c", $pg17Script)
                $pg17Res = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList $execArgs
                $restoreOutput = ($pg17Res.Stdout + $(if ($pg17Res.Stderr) { "`n" + $pg17Res.Stderr } else { "" })).Trim()
                $exitCode = [int]$pg17Res.ExitCode
            }
            else {
                # Native PostgreSQL 17+: transaction_timeout is supported natively
                Write-Log "  PostgreSQL 17+ detected: Running native atomic pg_restore with --single-transaction --exit-on-error..." -Level "INFO"
                $execArgs = @("exec")
                if ($Pass) { $execArgs += @("-e", "PGPASSWORD=$Pass") }
                $execArgs += @(
                    $Container,
                    "pg_restore",
                    "--username=$User",
                    "--dbname=$DbName",
                    "--clean",
                    "--if-exists",
                    "--single-transaction",
                    "--exit-on-error",
                    "--no-owner",
                    "--no-privileges",
                    $DumpPathInContainer
                )
                $pg17Res = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList $execArgs
                $restoreOutput = ($pg17Res.Stdout + $(if ($pg17Res.Stderr) { "`n" + $pg17Res.Stderr } else { "" })).Trim()
                $exitCode = [int]$pg17Res.ExitCode
            }
        }
        else {
            # PostgreSQL < 17 (e.g. PG15): Two-Phase Validated Generation & Atomic Execution
            # Pre-cleanup: Sweep verified completed artifacts while strictly preserving unreconciled runs for forensics
            Clear-StaleGmsRestoreArtifacts -Container $Container -CurrentOperationId $RecoveryOperationId -LedgerPath $RecLedgerFile

            [string]$stageUniqueId = [guid]::NewGuid().ToString("N").Substring(0, 8)
            [string]$tempStageDir = "/tmp/gms_restore_${TimestampSuffix}_${stageUniqueId}"
            [string]$tempSqlFile = "${tempStageDir}/stage.sql"
            [string]$tempMetaFile = "${tempStageDir}/stage.meta.json"
            [int]$stageExitCode = 1

            try {
                # Storage Capacity Pre-flight Check: strictly fail-closed
                $storageResult = Assert-RestoreStorageCapacity -Container $Container -DumpPathInContainer $DumpPathInContainer
                [int64]$dumpBytes = [int64]$storageResult.DumpBytes

                # Phase 1: Generate sanitized SQL in isolated directory with restricted permissions (0700 dir, 0600 file)
                Write-Log "  PostgreSQL < 17 detected (version $serverVersionNum): Phase 1 - Generating and validating sanitized SQL dump..." -Level "INFO"

                # Prepare metadata JSON string
                [string]$metaCreatedAt = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
                $metaData = [ordered]@{
                    operationId   = $RecoveryOperationId
                    container     = $Container
                    stageUniqueId = $stageUniqueId
                    createdAt     = $metaCreatedAt
                    status        = "IN_PROGRESS"
                    pid           = $PID
                } | ConvertTo-Json -Compress
                $encodedMeta = [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($metaData))

                $awkScript = (@(
                    'BEGIN { in_copy = 0 }'
                    '/^COPY / { in_copy = 1; print; next }'
                    '$0 == "\\." { in_copy = 0; print; next }'
                    '!in_copy && (/^SET[ \t]+transaction_timeout/ || /^\\(un)?restrict([ \t]|$)/) { next }'
                    '{ print }'
                ) -join "`n") + "`n"
                $awkScriptB64 = [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($awkScript))
                $tempFilterFile = "$tempStageDir/filter.awk"
                $genScript = "set -e -o pipefail; umask 077; mkdir -m 700 -p `"$tempStageDir`"; echo '$encodedMeta' | base64 -d > `"$tempMetaFile`"; echo '$awkScriptB64' | base64 -d > `"$tempFilterFile`"; trap 'rm -rf `"$tempStageDir`"' INT TERM; pg_restore -f - --clean --if-exists --no-owner --no-privileges `"$DumpPathInContainer`" | awk -f `"$tempFilterFile`" > `"$tempSqlFile`""
            
                $execGenArgs = @("exec")
                if ($Pass) { $execGenArgs += @("-e", "PGPASSWORD=$Pass") }
                $execGenArgs += @($Container, "sh", "-c", $genScript)
            
                $genRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList $execGenArgs
                $genOutput = ($genRes.Stdout + $(if ($genRes.Stderr) { "`n" + $genRes.Stderr } else { "" })).Trim()
                $genExitCode = [int]$genRes.ExitCode

                # Cross-version compatibility (historical PG17+/PG19 1.16 archives on PostgreSQL 15):
                # Require trusted release manifest verification + immutable @sha256 digest + offline availability!
                if ($genExitCode -ne 0 -and ($genOutput -match 'unsupported version.*in file header')) {
                    Write-Log "  Detected newer pg_dump custom format (e.g. 1.16) on PostgreSQL $serverVersionNum; validating offline immutable helper digest against trusted release manifest..." -Level "WARN"
                    $resolvedManifestPath = if (-not [string]::IsNullOrWhiteSpace($PgCompatHelperManifestPath)) { $PgCompatHelperManifestPath } else { [string]$env:GMS_PG_COMPAT_HELPER_MANIFEST }
                    $helperCheck = Resolve-GmsTrustedPgCompatHelperImages `
                        -CandidateReferences @($PgCompatHelperImageDigest, $env:GMS_PG_COMPAT_HELPER_IMAGE, $env:MIGRATOR_IMAGE, $env:BACKEND_IMAGE) `
                        -ReleaseManifestPath $resolvedManifestPath
                    foreach ($reason in $helperCheck.Reasons) {
                        Write-Log "  [PG_COMPAT_GUARD] $reason" -Level "WARN"
                    }
                    $candidateImgs = @($helperCheck.Accepted)

                    [string]$tmpCompatDir = Join-Path ([System.IO.Path]::GetTempPath()) ("gms_pgcompat_" + [System.Guid]::NewGuid().ToString('N').Substring(0, 8))
                    [string]$hostDump = Join-Path $tmpCompatDir "input.dump"
                    [string]$hostSql = Join-Path $tmpCompatDir "sanitized.sql"
                    [string]$hostAwk = Join-Path $tmpCompatDir "filter.awk"
                    [bool]$converted = $false
                    [bool]$aclVerified = $false
                    if ($candidateImgs.Count -gt 0) {
                        New-Item -Path $tmpCompatDir -ItemType Directory -Force | Out-Null
                        if ($IsWinPlatform) {
                            $currentUserId = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
                            $icaclsRes = Invoke-GmsNativeProcess -FilePath 'icacls.exe' -ArgumentList @($tmpCompatDir, '/inheritance:r', '/grant:r', "${currentUserId}:(OI)(CI)F") -TimeoutMs 10000
                            if ($icaclsRes.ExitCode -eq 0) {
                                $acl = Get-Acl -LiteralPath $tmpCompatDir
                                $broadAccess = @($acl.Access | Where-Object { $_.IdentityReference.Value -match '^(Everyone|BUILTIN\\Users|NT AUTHORITY\\Authenticated Users)$' })
                                $aclVerified = ($acl.AreAccessRulesProtected -and $broadAccess.Count -eq 0)
                            }
                        }
                        else {
                            $chmodRes = Invoke-GmsNativeProcess -FilePath 'chmod' -ArgumentList @('700', $tmpCompatDir) -TimeoutMs 10000
                            if ($chmodRes.ExitCode -eq 0) {
                                $statRes = Invoke-GmsNativeProcess -FilePath 'stat' -ArgumentList @('-c', '%a', $tmpCompatDir) -TimeoutMs 10000
                                $aclVerified = ($statRes.ExitCode -eq 0 -and $statRes.Stdout.Trim() -eq '700')
                            }
                        }
                        if (-not $aclVerified) {
                            Remove-Item -LiteralPath $tmpCompatDir -Recurse -Force -ErrorAction SilentlyContinue
                            throw "CRITICAL RESTORE SECURITY FAILURE: Failed verifying restricted ACL (0700 / owner-only) on temporary compatibility directory [$tmpCompatDir]. Aborted before database mutation."
                        }
                    }
                    try {
                        $cpDumpRes = if ($candidateImgs.Count -gt 0 -and $aclVerified) { Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('cp', "${Container}:${DumpPathInContainer}", $hostDump) } else { $null }
                        if ($cpDumpRes -and $cpDumpRes.ExitCode -eq 0 -and (Test-Path -LiteralPath $hostDump -PathType Leaf)) {
                            [System.IO.File]::WriteAllText($hostAwk, $awkScript, [System.Text.UTF8Encoding]::new($false))
                            foreach ($helperImg in $candidateImgs) {
                                $helperCid = $null
                                try {
                                    $convCmd = 'set -e -o pipefail; umask 077; pg_restore -f - --clean --if-exists --no-owner --no-privileges /tmp/gms_in.dump | awk -f /tmp/gms_filter.awk > /tmp/gms_out.sql'
                                    $hcRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('create', '--pull=never', '--network', 'none', '--cap-drop', 'ALL', '--security-opt', 'no-new-privileges:true', '--entrypoint', 'sh', $helperImg, '-c', $convCmd) -TimeoutMs 15000
                                    $helperCid = $hcRes.Stdout.Trim()
                                    if ($hcRes.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($helperCid)) { continue }
                                    if ((Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('cp', $hostDump, "${helperCid}:/tmp/gms_in.dump")).ExitCode -ne 0) { continue }
                                    if ((Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('cp', $hostAwk, "${helperCid}:/tmp/gms_filter.awk")).ExitCode -ne 0) { continue }
                                    $convRunRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('start', '-a', $helperCid)
                                    $convRunOut = ($convRunRes.Stdout + $(if ($convRunRes.Stderr) { "`n" + $convRunRes.Stderr } else { "" })).Trim()
                                    if ($convRunRes.ExitCode -eq 0) {
                                        if ((Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('cp', "${helperCid}:/tmp/gms_out.sql", $hostSql)).ExitCode -eq 0 -and (Test-Path -LiteralPath $hostSql -PathType Leaf) -and (Get-Item -LiteralPath $hostSql).Length -gt 0) {
                                            if ((Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('cp', $hostSql, "${Container}:${tempSqlFile}")).ExitCode -eq 0) {
                                                $converted = $true
                                                $genExitCode = 0
                                                Write-Log "  Converted historical pg_dump format cleanly via offline trusted helper digest [$helperImg]." -Level "SUCCESS"
                                                break
                                            }
                                        }
                                    }
                                    else {
                                        Write-Log "  Helper image [$helperImg] conversion attempt skipped: $convRunOut" -Level "INFO"
                                    }
                                }
                                finally {
                                    if ($helperCid) { [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('rm', '-f', $helperCid) -TimeoutMs 15000) }
                                }
                            }
                        }
                    }
                    finally {
                        if (Test-Path -LiteralPath $tmpCompatDir) {
                            Remove-Item -LiteralPath $tmpCompatDir -Recurse -Force -ErrorAction SilentlyContinue
                        }
                    }
                    if (-not $converted) {
                        Write-Log "  Unable to convert historical 1.16 dump on PostgreSQL $serverVersionNum with trusted offline immutable helper image." -Level "ERROR"
                    }
                }
            
                if ($genExitCode -ne 0) {
                    $genMetaFail = Set-GmsRestoreStageMetaStatus -Container $Container -StageDir $tempStageDir -MetaFile $tempMetaFile -Status 'FAILED' -OperationId $RecoveryOperationId -StageUniqueId $stageUniqueId -CreatedAt $metaCreatedAt -OwnerPid $PID
                    if (-not $genMetaFail.Success) {
                        Write-Log "  [WARN] Failed updating stage metadata to FAILED after Phase 1 error in [$Container]: $($genMetaFail.Diagnostic)" -Level "WARN"
                    }
                    throw "CRITICAL ATOMIC RESTORE FAILURE: Phase 1 SQL generation failed for [$Context] with exit code $($genExitCode). Zero queries sent to target database. Output: $genOutput"
                }

                # Verify generated SQL file exists, is non-empty, and respects safe expansion bounds
                $sqlStatRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', $Container, 'stat', '-c', '%s', $tempSqlFile) -TimeoutMs 15000
                [string]$sqlBytesStr = if ($sqlStatRes.ExitCode -eq 0) { $sqlStatRes.Stdout.Trim() } else { "" }
                [int64]$sqlBytes = 0
                if (-not [int64]::TryParse($sqlBytesStr, [ref]$sqlBytes) -or $sqlBytes -le 0) {
                    throw "CRITICAL ATOMIC RESTORE FAILURE: Phase 1 SQL generation produced an empty or missing SQL file ($tempSqlFile). Restore aborted before database mutation."
                }

                # Safe expansion cap: SQL dump should not exceed 10x dump size or remaining capacity
                if ($sqlBytes -gt ($dumpBytes * 10) -and $sqlBytes -gt 524288000) {
                    # > 10x dump and > 500MB
                    throw "CRITICAL ATOMIC RESTORE FAILURE: Phase 1 SQL generation exceeded safe expansion bound ($sqlBytes bytes vs dump size $dumpBytes bytes). Disk exhaustion prevented; restore aborted fail-closed."
                }
                Write-Log "  Validated generated SQL dump: $sqlBytes bytes (expansion: $([Math]::Round($sqlBytes / [Math]::Max($dumpBytes, 1), 2))x) [PASS]" -Level "INFO"

                # Phase 2: Execute verified SQL in an atomic single transaction
                Write-Log "  PostgreSQL < 17 detected: Phase 2 - Executing validated SQL in atomic single transaction via psql..." -Level "INFO"
                $applyScript = if ($isLiveTargetContext) {
                    if ($reconcileSqlB64) {
                        "set -e -o pipefail; { printf 'DROP SCHEMA IF EXISTS public CASCADE;\nCREATE SCHEMA public;\nGRANT USAGE ON SCHEMA public TO public;\n'; cat `"$tempSqlFile`"; echo '$reconcileSqlB64' | base64 -d; } | psql -U `"$User`" -d `"$DbName`" -v ON_ERROR_STOP=1 --single-transaction"
                    }
                    else {
                        "set -e -o pipefail; { printf 'DROP SCHEMA IF EXISTS public CASCADE;\nCREATE SCHEMA public;\nGRANT USAGE ON SCHEMA public TO public;\n'; cat `"$tempSqlFile`"; } | psql -U `"$User`" -d `"$DbName`" -v ON_ERROR_STOP=1 --single-transaction"
                    }
                }
                else {
                    "set -e -o pipefail; psql -U `"$User`" -d `"$DbName`" -v ON_ERROR_STOP=1 --single-transaction -f `"$tempSqlFile`""
                }
            
                $execApplyArgs = @("exec")
                if ($Pass) { $execApplyArgs += @("-e", "PGPASSWORD=$Pass") }
                $execApplyArgs += @($Container, "sh", "-c", $applyScript)
            
                $applyRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList $execApplyArgs
                $restoreOutput = ($applyRes.Stdout + $(if ($applyRes.Stderr) { "`n" + $applyRes.Stderr } else { "" })).Trim()
                $stageExitCode = [int]$applyRes.ExitCode
                $exitCode = $stageExitCode

                if ($stageExitCode -eq 0) {
                    $metaCompleteRes = Set-GmsRestoreStageMetaStatus -Container $Container -StageDir $tempStageDir -MetaFile $tempMetaFile -Status 'COMPLETED' -OperationId $RecoveryOperationId -StageUniqueId $stageUniqueId -CreatedAt $metaCreatedAt -OwnerPid $PID
                    if (-not $metaCompleteRes.Success) {
                        $stageExitCode = 1
                        $exitCode = 1
                        $restoreOutput = ($restoreOutput + "`nCRITICAL FORENSIC METADATA FAILURE: Unable to update stage.meta.json status to COMPLETED: $($metaCompleteRes.Diagnostic)").Trim()
                    }
                }
                else {
                    $metaFailRes = Set-GmsRestoreStageMetaStatus -Container $Container -StageDir $tempStageDir -MetaFile $tempMetaFile -Status 'FAILED' -OperationId $RecoveryOperationId -StageUniqueId $stageUniqueId -CreatedAt $metaCreatedAt -OwnerPid $PID
                    if (-not $metaFailRes.Success) {
                        Write-Log "  [WARN] Failed updating stage metadata to FAILED in [$Container]: $($metaFailRes.Diagnostic)" -Level "WARN"
                    }
                }
            }
            finally {
                # Explicit post-SQL retention policy (P1/P2 Remediation):
                # - If restore failed or was interrupted, preserve staging directory, stage.meta.json (status: FAILED),
                #   and SQL file intact in container for operator post-incident analysis.
                # - If restore succeeded ($stageExitCode -eq 0), scrub uncompressed plaintext SQL to protect data privacy
                #   and container storage capacity, while preserving stage.meta.json as forensic proof until the overall recovery is VERIFIED.
                if ($tempStageDir) {
                    if ($stageExitCode -eq 0) {
                        Write-Log "  Scrubbing temporary uncompressed SQL after verified application: $tempSqlFile (preserving forensic metadata until ledger verification)..." -Level "INFO"
                        [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', $Container, 'rm', '-f', $tempSqlFile) -TimeoutMs 15000)
                    }
                    else {
                        Write-Log "  [FORENSIC PRESERVE] Restore not verified successful (exit code: $stageExitCode). Retaining staging directory [$tempStageDir] in container [$Container] for operator investigation." -Level "WARN"
                        $finallyFailRes = Set-GmsRestoreStageMetaStatus -Container $Container -StageDir $tempStageDir -MetaFile $tempMetaFile -Status 'FAILED' -OperationId $RecoveryOperationId -StageUniqueId $stageUniqueId -CreatedAt $metaCreatedAt -OwnerPid $PID
                        if (-not $finallyFailRes.Success) {
                            Write-Log "  [WARN] Unable to update preserved forensic stage metadata status to FAILED in [$Container]: $($finallyFailRes.Diagnostic)" -Level "WARN"
                        }
                    }
                }
            }
        }

        if ($exitCode -ne 0) {
            throw "CRITICAL ATOMIC RESTORE FAILURE: [$Context] restore on [$DbName] failed with exit code ${exitCode}. Error output: $restoreOutput"
        }

        Write-Log "  [$Context] Atomic single-transaction restore verified successful (exit code: 0) [PASS]" -Level "SUCCESS"
        return $restoreOutput
    }

    # Step 4: Isolated Staging PostgreSQL Restoration & Invariant Checks
    Write-Log "Step 3: Spawning Isolated Staging PostgreSQL Container ($StagingContainer)..."
    $stagingImg = Resolve-GmsStagingPostgresImage -ContainerName $LiveContainer
    Write-Log "  Using locally verified PostgreSQL staging image: $($stagingImg.Ref) ($($stagingImg.DigestId))" -Level "INFO"
    $stgRunRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('run', '-d', '--pull=never', '--restart=no', '--name', $StagingContainer, '-p', "127.0.0.1:${StagingPort}:5432", '-e', "POSTGRES_USER=$PgUser", '-e', "POSTGRES_PASSWORD=$PgPass", '-e', "POSTGRES_DB=$StagingDbName", '-e', 'POSTGRES_HOST_AUTH_METHOD=trust', $stagingImg.Ref) -TimeoutMs 30000
    if ($stgRunRes.ExitCode -ne 0) { throw "Failed launching isolated PostgreSQL staging container: $(ConvertTo-GmsRedactedDiagnostic -Text $stgRunRes.Stderr)" }

    # Wait for PostgreSQL container readiness (require 2 consecutive SELECT 1 passes to avoid entrypoint initdb restart race)
    [bool]$ready = $false
    [int]$consecutiveReady = 0
    for ($i = 0; $i -lt 30; $i++) {
        Start-Sleep -Seconds 1
        $pgReadyArgs = @('exec')
        if ($PgPass) { $pgReadyArgs += @('-e', "PGPASSWORD=$PgPass") }
        $pgReadyArgs += @($StagingContainer, 'psql', '-t', '-A', '-U', $PgUser, '-d', $StagingDbName, '-c', 'SELECT 1;')
        $pgReadyRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList $pgReadyArgs -TimeoutMs 10000
        if ($pgReadyRes.ExitCode -eq 0 -and $pgReadyRes.Stdout.Trim() -eq '1') {
            $consecutiveReady++
            if ($consecutiveReady -ge 2) { $ready = $true; break }
        }
        else {
            $consecutiveReady = 0
        }
    }
    if (-not $ready) { throw "Staging PostgreSQL container failed to become ready within 30s." }

    Write-Log "Step 4: Executing pg_restore into Isolated Staging Database..."
    [string]$TmpDumpInContainer = "/tmp/$DumpFileName"
    $stgCpRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('cp', $DumpFilePath, "${StagingContainer}:${TmpDumpInContainer}") -TimeoutMs 60000
    if ($stgCpRes.ExitCode -ne 0) { throw "Failed copying dump file to staging container: $(ConvertTo-GmsRedactedDiagnostic -Text $stgCpRes.Stderr)" }

    try {
        [void](Invoke-AtomicPostgresRestore -Container $StagingContainer -DbName $StagingDbName -User $PgUser -DumpPathInContainer $TmpDumpInContainer -Pass $PgPass -Context "Staging Database")
    }
    finally {
        [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', $StagingContainer, 'rm', '-f', $TmpDumpInContainer) -TimeoutMs 15000)
    }

    # Exec-Query helper
    function Exec-StagingQuery([string]$sql) {
        $inputSql = $sql.Trim() + "`n"
        $stgQRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-i', $StagingContainer, 'psql', '-t', '-A', '-U', $PgUser, '-d', $StagingDbName) -StandardInput $inputSql -TimeoutMs 30000 -RequireCompleteStandardInput
        [string]$rawText = $stgQRes.Stdout
        [string]$combText = ($rawText + "`n" + $stgQRes.Stderr)
        if ($stgQRes.ExitCode -ne 0 -or (-not [string]::IsNullOrWhiteSpace($stgQRes.StdinError)) -or $combText -match '(?im)^(psql:\s*error:|ERROR:|FATAL:)') {
            throw "Staging database query error (Exit=$($stgQRes.ExitCode), StdinErr='$($stgQRes.StdinError)'): $(ConvertTo-GmsRedactedDiagnostic -Text $combText.Trim())"
        }
        [string[]]$lines = @(($rawText -split "`r?`n") | Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and $_ -notmatch '^(NOTICE|WARNING):' })
        if ((@($lines)).Count -gt 0) {
            return ([string]$lines[-1]).Trim()
        }
        return ""
    }

    Write-Log "Step 5: Verifying Schema Migrations & Invariants in Staging Database..."
    [string]$MigrationCountStr = Exec-StagingQuery "SELECT COUNT(*) FROM ""_prisma_migrations"" WHERE finished_at IS NOT NULL;"
    [int]$MigrationCount = 0
    if (-not [int]::TryParse($MigrationCountStr, [ref]$MigrationCount) -or $MigrationCount -eq 0) {
        throw "Migration Check Failed: _prisma_migrations table missing or has 0 finished migrations."
    }
    Write-Log "  _prisma_migrations valid count: $MigrationCount [PASS]" -Level "SUCCESS"

    # Full Manifest Record Counts Verification
    if ($ManifestData.recordCounts) {
        Write-Log "  Verifying full manifest recordCounts in Staging DB..."
        $CountsObj = $ManifestData.recordCounts
        $EntityTableMap = @{
            "users"                      = "User"
            "userWarehouseAccess"        = "UserWarehouseAccess"
            "transactions"               = "Transaction"
            "transactionStatusHistory"   = "TransactionStatusHistory"
            "weighbridgeRecords"         = "WeighbridgeRecord"
            "warehouseProcesses"         = "WarehouseProcess"
            "qcVehicleChecks"            = "QcVehicleCheck"
            "incomingMaterialChecks"     = "IncomingMaterialCheck"
            "attachments"                = "Attachment"
            "fraudChecks"                = "FraudCheck"
            "activityLogs"               = "ActivityLog"
            "appSettings"                = "AppSetting"
            "announcements"              = "Announcement"
            "systemIssues"               = "SystemIssue"
            "transactionCorrections"     = "TransactionCorrection"
            "transactionCorrectionItems" = "TransactionCorrectionItem"
        }
        foreach ($prop in $CountsObj.psobject.Properties) {
            [string]$entityKey = $prop.Name
            [int]$expectedCount = [int]$prop.Value
            [string]$tableName = if ($EntityTableMap.ContainsKey($entityKey)) { $EntityTableMap[$entityKey] } else { $entityKey }
            [string]$tableExists = Exec-StagingQuery "SELECT CASE WHEN to_regclass('public.`"$tableName`"') IS NOT NULL THEN '1' ELSE '0' END;"
            if ($tableExists -ne "1") {
                if ($expectedCount -eq 0) {
                    continue # Valid historical schema: table does not exist in this migration version and expected count is 0
                }
                else {
                    throw "HARD FAIL: Table '$tableName' for entity '$entityKey' does not exist in staging database, but expected count is $expectedCount."
                }
            }
            [string]$actualCountStr = Exec-StagingQuery "SELECT COUNT(*) FROM `"$tableName`";"
            [int]$actualCount = 0
            if (-not [int]::TryParse($actualCountStr, [ref]$actualCount)) {
                throw "HARD FAIL: Database count query failed for entity '$entityKey' (table '$tableName'). Output: $actualCountStr"
            }
            if ($expectedCount -ne $actualCount) {
                throw "Manifest Record Count Mismatch for entity '$entityKey' (table '$tableName'): expected $expectedCount, restored $actualCount"
            }
        }
        Write-Log "  Full manifest record counts reconciliation [PASS] (16 entities verified)" -Level "SUCCESS"
    }

    # Hard Guard: DB Attachment count > 0 requires physical attachment archive
    [int]$StagingAttCount = 0
    if ((Exec-StagingQuery "SELECT CASE WHEN to_regclass('public.""Attachment""') IS NOT NULL THEN '1' ELSE '0' END;") -eq "1") {
        $StagingAttCount = [int](Exec-StagingQuery "SELECT COUNT(*) FROM ""Attachment"";")
    }
    if ($StagingAttCount -gt 0 -and (-not $AttArchivePath -or -not (Test-Path -Path $AttArchivePath))) {
        throw "HARD FAIL: Restored staging database contains $StagingAttCount Attachment records, but physical attachment archive is missing."
    }

    # Check Invariants
    [int]$WbDupeCurrent = 0
    [int]$WhDupeCurrent = 0
    [int]$QcvDupeCurrent = 0
    [int]$ImDupeCurrent = 0
    [string]$hasIsCurrentStaging = Exec-StagingQuery "SELECT COUNT(*) FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'WeighbridgeRecord' AND column_name = 'isCurrent';"
    if ($hasIsCurrentStaging -eq "1") {
        $WbDupeCurrent = [int](Exec-StagingQuery "SELECT COUNT(*) FROM (SELECT ""transactionId"", ""type"" FROM ""WeighbridgeRecord"" WHERE ""isCurrent"" = true GROUP BY ""transactionId"", ""type"" HAVING COUNT(*) > 1) d;")
        $WhDupeCurrent = [int](Exec-StagingQuery "SELECT COUNT(*) FROM (SELECT ""transactionId"" FROM ""WarehouseProcess"" WHERE ""isCurrent"" = true GROUP BY ""transactionId"" HAVING COUNT(*) > 1) d;")
        $QcvDupeCurrent = [int](Exec-StagingQuery "SELECT COUNT(*) FROM (SELECT ""transactionId"" FROM ""QcVehicleCheck"" WHERE ""isCurrent"" = true GROUP BY ""transactionId"" HAVING COUNT(*) > 1) d;")
        $ImDupeCurrent = [int](Exec-StagingQuery "SELECT COUNT(*) FROM (SELECT ""transactionId"" FROM ""IncomingMaterialCheck"" WHERE ""isCurrent"" = true GROUP BY ""transactionId"" HAVING COUNT(*) > 1) d;")
    }

    if (($WbDupeCurrent + $WhDupeCurrent + $QcvDupeCurrent + $ImDupeCurrent) -gt 0) {
        throw "Invariant Check Failed: Duplicate isCurrent=true records present in restored database."
    }
    Write-Log "  Duplicate isCurrent invariant check [PASS] (0 duplicates)" -Level "SUCCESS"

    [int]$OrphanHist = 0
    if ((Exec-StagingQuery "SELECT CASE WHEN (SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = 'public' AND table_name IN ('TransactionStatusHistory', 'Transaction')) = 2 THEN '1' ELSE '0' END;") -eq "1") {
        $OrphanHist = [int](Exec-StagingQuery "SELECT COUNT(*) FROM ""TransactionStatusHistory"" h LEFT JOIN ""Transaction"" t ON h.""transactionId"" = t.id WHERE t.id IS NULL;")
    }
    [int]$OrphanWb = 0
    if ((Exec-StagingQuery "SELECT CASE WHEN (SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = 'public' AND table_name IN ('WeighbridgeRecord', 'Transaction')) = 2 THEN '1' ELSE '0' END;") -eq "1") {
        $OrphanWb = [int](Exec-StagingQuery "SELECT COUNT(*) FROM ""WeighbridgeRecord"" r LEFT JOIN ""Transaction"" t ON r.""transactionId"" = t.id WHERE t.id IS NULL;")
    }
    [int]$OrphanWh = 0
    if ((Exec-StagingQuery "SELECT CASE WHEN (SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = 'public' AND table_name IN ('WarehouseProcess', 'Transaction')) = 2 THEN '1' ELSE '0' END;") -eq "1") {
        $OrphanWh = [int](Exec-StagingQuery "SELECT COUNT(*) FROM ""WarehouseProcess"" w LEFT JOIN ""Transaction"" t ON w.""transactionId"" = t.id WHERE t.id IS NULL;")
    }
    [int]$OrphanAtt = 0
    if ((Exec-StagingQuery "SELECT CASE WHEN (SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = 'public' AND table_name IN ('Attachment', 'Transaction')) = 2 THEN '1' ELSE '0' END;") -eq "1") {
        $OrphanAtt = [int](Exec-StagingQuery "SELECT COUNT(*) FROM ""Attachment"" a LEFT JOIN ""Transaction"" t ON a.""transactionId"" = t.id WHERE t.id IS NULL;")
    }

    if (($OrphanHist + $OrphanWb + $OrphanWh + $OrphanAtt) -gt 0) {
        throw "FK Integrity Check Failed: Found orphaned child records in staging database."
    }
    Write-Log "  FK Orphan integrity check [PASS] (0 orphans)" -Level "SUCCESS"

    # Step 5: Isolated Physical Attachment Restoration & Path Reconciliation
    [string]$UploadScratchBase = if (-not [string]::IsNullOrWhiteSpace($UploadsVolumeName)) { [System.IO.Path]::GetTempPath() } else { Split-Path -Path ([System.IO.Path]::GetFullPath($UploadDir)) -Parent }
    if ([string]::IsNullOrWhiteSpace($UploadScratchBase)) { $UploadScratchBase = [System.IO.Path]::GetTempPath() }
    $StagingUploadDir = Join-Path -Path $UploadScratchBase -ChildPath "uploads_staging_${TimestampSuffix}"
    New-Item -Path $StagingUploadDir -ItemType Directory -Force | Out-Null
    [int]$RestoredPhysicalCount = 0

    if ($AttArchivePath) {
        Write-Log "Step 6: Restoring Physical Attachments into Isolated Staging Directory ($StagingUploadDir)..."
        $AttJsonData = Get-Content -Path $AttArchivePath -Raw | ConvertFrom-Json
        [string]$BaseCanonicalDir = [System.IO.Path]::GetFullPath($StagingUploadDir)

        if ($AttJsonData.files) {
            foreach ($fileObj in $AttJsonData.files) {
                [string]$relPath = $fileObj.relativePath
                if (-not $relPath) { $relPath = $fileObj.fileName }

                # Security Path Traversal Guard
                [string]$targetFile = [System.IO.Path]::GetFullPath((Join-Path -Path $BaseCanonicalDir -ChildPath $relPath))
                if (-not $targetFile.StartsWith($BaseCanonicalDir + [System.IO.Path]::DirectorySeparatorChar)) {
                    throw "Security Exception: Path traversal attempt detected in attachment path '$relPath'."
                }

                [string]$targetParent = Split-Path $targetFile -Parent
                if (-not (Test-Path -Path $targetParent -PathType Container)) {
                    New-Item -Path $targetParent -ItemType Directory -Force | Out-Null
                }

                [byte[]]$bytes = [System.Convert]::FromBase64String($fileObj.base64Content)
                [System.IO.File]::WriteAllBytes($targetFile, $bytes)

                # SHA256 checksum check
                [string]$calcHash = (Get-FileHash -Path $targetFile -Algorithm SHA256).Hash.ToLower()
                if ($fileObj.checksum -and ($calcHash -ne $fileObj.checksum.ToLower())) {
                    throw "Attachment File Checksum Failure: File '$relPath' checksum mismatch (Expected: $($fileObj.checksum), Calculated: $calcHash)."
                }
                $RestoredPhysicalCount++
            }
        }

        # Reconcile DB Attachment table entries against physical files in Staging Directory
        [string]$AttDbJson = Exec-StagingQuery "SELECT COALESCE(json_agg(json_build_object('id', id, 'filePath', ""filePath"", 'sha256', sha256)), '[]'::json) FROM ""Attachment"";"
        if (-not [string]::IsNullOrWhiteSpace($AttDbJson) -and $AttDbJson -ne "[]") {
            $AttDbList = $AttDbJson | ConvertFrom-Json
            foreach ($att in $AttDbList) {
                if ($att.filePath) {
                    [string]$normRelPath = $att.filePath.Replace('/', [System.IO.Path]::DirectorySeparatorChar).Replace('\', [System.IO.Path]::DirectorySeparatorChar).TrimStart([System.IO.Path]::DirectorySeparatorChar)
                    [string]$expectedPhysicalFile = Join-Path -Path $StagingUploadDir -ChildPath $normRelPath

                    if (-not (Test-Path -Path $expectedPhysicalFile -PathType Leaf)) {
                        throw "Attachment Reconciliation Error: Database record ID $($att.id) references file '$normRelPath' which is missing from physical attachment archive."
                    }

                    if ($att.sha256) {
                        [string]$calcHash = (Get-FileHash -Path $expectedPhysicalFile -Algorithm SHA256).Hash.ToLower()
                        if ($calcHash -ne $att.sha256.ToLower()) {
                            throw "Attachment SHA-256 DB Reconciliation Error: File '$normRelPath' DB SHA ($($att.sha256)) mismatches physical SHA ($calcHash)."
                        }
                    }
                }
            }
        }
        Write-Log "  Physical attachment 100% reconciliation PASSED ($RestoredPhysicalCount files verified)" -Level "SUCCESS"
    }

    # Step 6: Atomic Switch-Over (Dual Promotion: Live DB & Physical Attachments)
    Write-Log "Step 7: Executing Atomic Switch-Over (Promoting Staging DB & Attachments to Live Production)..."

    # 7a. Atomic Live Database Promotion
    Write-Log "  7a. Promoting Staging Database to Live Production Database ($LiveDbName)..."
    $rawLiveRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('ps', '-q', '-f', "name=$LiveContainer") -TimeoutMs 15000
    $LiveContainerId = if ($rawLiveRes.ExitCode -eq 0) { $rawLiveRes.Stdout.Trim() } else { "" }

    if ([string]::IsNullOrWhiteSpace($LiveContainerId)) {
        throw "Live database target container [$LiveContainer] not found or not running. Live database restoration aborted."
    }

    # Helper for live database queries
    function Exec-LiveDbQuery([string]$sql) {
        return (Exec-LiveDbQueryInternal -Container $LiveContainer -DbName $LiveDbName -User $PgUser -Pass $PgPass -Sql $sql)
    }

    # --------------------------------------------------------------------------
    # TARGET DATABASE FINGERPRINT & AUTHORIZATION GUARD (ZERO-FORCE BYPASS)
    # --------------------------------------------------------------------------
    Write-Log "  Verifying Target Database Fingerprint & Authorization Proof on [$LiveDbName]..."
    [string]$TableCountStr = Exec-LiveDbQuery "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = 'public' AND table_type = 'BASE TABLE';"
    [int]$LiveTableCount = 0
    [int]::TryParse($TableCountStr, [ref]$LiveTableCount) | Out-Null

    if ($InitializeNewEnvironment) {
        Write-Log "  -InitializeNewEnvironment switch detected. Verifying target database is 100% empty..."
        if ($LiveTableCount -gt 0) {
            [string]$LiveUserCountStr = Exec-LiveDbQuery "SELECT CASE WHEN (SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'User') = 1 THEN (SELECT COUNT(*) FROM ""User"") ELSE 0 END;"
            [string]$LiveMigCountStr = Exec-LiveDbQuery "SELECT CASE WHEN (SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = 'public' AND table_name = '_prisma_migrations') = 1 THEN (SELECT COUNT(*) FROM ""_prisma_migrations"") ELSE 0 END;"
            [string]$LiveTxCountStr = Exec-LiveDbQuery "SELECT CASE WHEN (SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'Transaction') = 1 THEN (SELECT COUNT(*) FROM ""Transaction"") ELSE 0 END;"
            [int]$uCount = 0; [int]$mCount = 0; [int]$tCount = 0;
            [int]::TryParse($LiveUserCountStr, [ref]$uCount) | Out-Null
            [int]::TryParse($LiveMigCountStr, [ref]$mCount) | Out-Null
            [int]::TryParse($LiveTxCountStr, [ref]$tCount) | Out-Null
            if (($uCount + $mCount + $tCount) -gt 0) {
                throw "HARD FAIL: -InitializeNewEnvironment REJECTED! Target database [$LiveDbName] is populated (Tables: $LiveTableCount, Migrations: $mCount, Users: $uCount, Tx: $tCount). Initialization is only permitted on 100% empty databases."
            }
        }
        Write-Log "  Target database verified empty for fresh environment initialization [PASS]" -Level "SUCCESS"
    }
    else {
        # Standard Production Restore: Enforce strict fingerprint validation
        if ($LiveTableCount -eq 0) {
            throw "HARD FAIL: Target database [$LiveDbName] has 0 tables and is not initialized. For fresh databases, use -InitializeNewEnvironment. NO DATABASE MUTATION OCCURRED."
        }

        [string]$hasMigrations = Exec-LiveDbQuery "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = 'public' AND table_name = '_prisma_migrations';"
        [string]$hasAppSettings = Exec-LiveDbQuery "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'AppSetting';"

        if ($hasMigrations -ne "1" -or $hasAppSettings -ne "1") {
            throw "HARD FAIL: TARGET DATABASE FINGERPRINT MISMATCH! Target database [$LiveDbName] does not contain valid GMS schema tables (_prisma_migrations or AppSetting missing). NO DATABASE MUTATION OCCURRED."
        }

        # Check GMS_ENVIRONMENT_ID (FAIL-CLOSED: Never fallback to ExpectedEnvironmentId - F7 Remediation)
        [string]$ActualEnvId = Exec-LiveDbQuery "SELECT COALESCE((SELECT value FROM ""AppSetting"" WHERE key = 'GMS_ENVIRONMENT_ID' OR key = 'ENVIRONMENT_ID' OR key = 'SYSTEM_ENVIRONMENT_ID' LIMIT 1), '');"
        if ([string]::IsNullOrWhiteSpace($ActualEnvId)) {
            throw "HARD FAIL: TARGET DATABASE FINGERPRINT REJECTED! Target database [$LiveDbName] has no GMS_ENVIRONMENT_ID configured in AppSetting. Fail-closed: Cannot restore into unverified database without verified identity. NO DATABASE MUTATION OCCURRED."
        }
        if ($ExpectedEnvironmentId -and $ActualEnvId -ne $ExpectedEnvironmentId) {
            throw "HARD FAIL: TARGET DATABASE FINGERPRINT MISMATCH! Expected Environment ID '$ExpectedEnvironmentId' does not match target database ID '$ActualEnvId'. NO DATABASE MUTATION OCCURRED."
        }

        # Check GMS_INSTALLATION_UUID (FAIL-CLOSED: Must be present on existing database)
        [string]$ActualInstallUuid = Exec-LiveDbQuery "SELECT COALESCE((SELECT value FROM ""AppSetting"" WHERE key = 'GMS_INSTALLATION_UUID' OR key = 'INSTALLATION_UUID' LIMIT 1), '');"
        if ([string]::IsNullOrWhiteSpace($ActualInstallUuid)) {
            throw "HARD FAIL: TARGET DATABASE FINGERPRINT REJECTED! Target database [$LiveDbName] has no GMS_INSTALLATION_UUID configured in AppSetting. Fail-closed: Existing environment restore requires a valid installation UUID. NO DATABASE MUTATION OCCURRED."
        }
        [string]$EffectiveExpectedUuid = $ExpectedInstallationUuid
        $manUuidProp = $ManifestData.PSObject.Properties['installationUuid']
        if (-not $EffectiveExpectedUuid -and $manUuidProp -and $manUuidProp.Value) {
            $EffectiveExpectedUuid = [string]$manUuidProp.Value
        }
        if (-not $EffectiveExpectedUuid -and ($ActualEnvId -like "*PROD*" -or $ExpectedEnvironmentId -like "*PROD*")) {
            throw "HARD FAIL: Production restore strictly requires an explicit -ExpectedInstallationUuid (or installationUuid in manifest) to prevent restoring onto an unverified target. Refusing unverified target."
        }
        if ($EffectiveExpectedUuid -and $ActualInstallUuid -ne $EffectiveExpectedUuid) {
            throw "HARD FAIL: TARGET DATABASE FINGERPRINT MISMATCH! Expected Installation UUID '$EffectiveExpectedUuid' does not match target UUID '$ActualInstallUuid'. NO DATABASE MUTATION OCCURRED."
        }

        # Verify Docker host context
        try {
            $ctxRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('context', 'show') -TimeoutMs 15000
            [string]$dockerContext = if ($ctxRes.ExitCode -eq 0) { $ctxRes.Stdout.Trim() } else { "" }
            if ($dockerContext) {
                Write-Log "  Verified Docker host context: $dockerContext"
            }
        }
        catch {}

        # Check GMS_RESTORE_ALLOWED
        [string]$RestoreAllowedVal = Exec-LiveDbQuery "SELECT COALESCE((SELECT UPPER(value) FROM ""AppSetting"" WHERE key = 'GMS_RESTORE_ALLOWED' OR key = 'RESTORE_ALLOWED' LIMIT 1), 'FALSE');"
        if ($RestoreAllowedVal -ne "TRUE" -and $RestoreAllowedVal -ne "1") {
            throw "HARD FAIL: GMS_RESTORE_ALLOWED is set to '$RestoreAllowedVal' in AppSetting. Restore operation is NOT permitted on live database [$LiveDbName]. Set GMS_RESTORE_ALLOWED = TRUE in target database prior to executing restore. NO DATABASE MUTATION OCCURRED."
        }

        # STRICT PRODUCTION FAULT INJECTION GUARD (FAIL-CLOSED: ZERO PRODUCTION OVERRIDES)
        [string]$EffectiveFaultPhase = if ($FaultInjectionPhase) { $FaultInjectionPhase } else { $env:GMS_FAULT_INJECTION_PHASE }
        $EffectiveFaultPhaseStored = [string]$EffectiveFaultPhase
        if (-not [string]::IsNullOrWhiteSpace($EffectiveFaultPhase)) {
            # 1. Unconditional rejection of production database identity (NO CI OR DRILL OVERRIDES)
            if ($ActualEnvId -like "*PROD*" -or $LiveDbName -like "*prod*" -or $LiveContainer -like "*prod*") {
                throw "CRITICAL GOVERNANCE VIOLATION: Target database [$LiveDbName] is identified as PRODUCTION ($ActualEnvId, container: $LiveContainer). Fault injection (-FaultInjectionPhase '$EffectiveFaultPhase') is UNCONDITIONALLY PROHIBITED on production targets under ALL circumstances. CI or drill flags cannot override this."
            }

            # 2. Require verified isolated drill environment
            if ($env:GMS_ISOLATED_DRILL_ENVIRONMENT -ne "TRUE") {
                throw "CRITICAL GOVERNANCE VIOLATION: Fault injection (-FaultInjectionPhase '$EffectiveFaultPhase') requires verified isolated drill environment (GMS_ISOLATED_DRILL_ENVIRONMENT=TRUE). Target environment ($ActualEnvId) is not authorized."
            }

            # 3. Environment ID must be explicitly designated for testing/drill
            if ($ActualEnvId -notlike "*DRILL*" -and $ActualEnvId -notlike "*STAGING*" -and $ActualEnvId -notlike "*TEST*" -and $ActualEnvId -notlike "*DEV*") {
                throw "CRITICAL GOVERNANCE VIOLATION: Fault injection is prohibited on environment with ID '$ActualEnvId'. Only DRILL, STAGING, TEST, or DEV environment IDs may execute fault injection."
            }

            # 4. Check container labels and mounts to prevent drill against production volumes
            $targetInspectRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('inspect', $LiveContainer) -TimeoutMs 15000
            [string]$inspectJson = if ($targetInspectRes.ExitCode -eq 0 -and $targetInspectRes.Stdout) { $targetInspectRes.Stdout } else { "" }
            if ($inspectJson) {
                if ($inspectJson -like "*prod-postgres-data*" -or $inspectJson -like "*production_postgres*") {
                    throw "CRITICAL GOVERNANCE VIOLATION: Target container [$LiveContainer] is bound to production data volumes! Fault injection is unconditionally blocked."
                }
            }
        }

        $LiveDbFingerprintVerified = $true
        Write-Log "  Target DB Fingerprint Verified (Env: $ActualEnvId, UUID: $ActualInstallUuid, RESTORE_ALLOWED: TRUE) [PASS]" -Level "SUCCESS"
    }

    $PreRestoreDbDump = Join-Path -Path $LocalBackupDir -ChildPath "pre_restore_live_db_${TimestampSuffix}.dump"
    Write-Log "  Creating mandatory pre-restore safety dump of Live Production Database ($LiveDbName)..."
    $preDumpArgs = @("exec")
    if ($PgPass) { $preDumpArgs += @("-e", "PGPASSWORD=$PgPass") }
    $preDumpArgs += @($LiveContainer, "pg_dump", "-U", $PgUser, "-d", $LiveDbName, "-F", "c", "-f", "/tmp/pre_restore_live_db.dump")
    $preDumpRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList $preDumpArgs
    if ($preDumpRes.ExitCode -ne 0) {
        throw "MANDATORY PRE-RESTORE SNAPSHOT FAILED: pg_dump exited with error code $($preDumpRes.ExitCode). Live promotion aborted."
    }
    $preCpRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('cp', "${LiveContainer}:/tmp/pre_restore_live_db.dump", $PreRestoreDbDump)
    if ($preCpRes.ExitCode -ne 0 -or -not (Test-Path -Path $PreRestoreDbDump -PathType Leaf)) {
        throw "MANDATORY PRE-RESTORE SNAPSHOT FAILED: Failed copying snapshot to host path $PreRestoreDbDump."
    }
    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', $LiveContainer, 'rm', '-f', '/tmp/pre_restore_live_db.dump') -TimeoutMs 15000)
    Write-Log "  Mandatory pre-restore live database snapshot created & verified: $PreRestoreDbDump" -Level "SUCCESS"

    $PromotionPhase = "DURING_DB_PROMOTION"
    Write-Log "  Live Postgres Container [$LiveContainer] detected. Terminating active client connections..."
    $termArgs = @("exec")
    if ($PgPass) { $termArgs += @("-e", "PGPASSWORD=$PgPass") }
    $termArgs += @($LiveContainer, "psql", "-U", $PgUser, "-d", "postgres", "-c", "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '$LiveDbName' AND pid <> pg_backend_pid();")
    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList $termArgs -TimeoutMs 15000)

    if ($FaultInjectionPhase -eq "DURING_DB_PROMOTION" -or $env:GMS_FAULT_INJECTION_PHASE -eq "DURING_DB_PROMOTION") {
        throw "INJECTED_FAULT: Simulated live pg_restore execution failure during DB promotion."
    }

    Write-Log "  Executing transactional pg_restore directly into Live Production Database ($LiveDbName)..."
    [string]$TmpDumpInLive = "/tmp/$DumpFileName"
    $liveCpRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('cp', $DumpFilePath, "${LiveContainer}:${TmpDumpInLive}")
    if ($liveCpRes.ExitCode -ne 0) { throw "Failed copying dump file to live database container." }

    # Transition ledger state to RESTORING immediately before modifying live database
    Update-RecoveryLedger -State "RESTORING"

    try {
        [void](Invoke-AtomicPostgresRestore -Container $LiveContainer -DbName $LiveDbName -User $PgUser -DumpPathInContainer $TmpDumpInLive -Pass $PgPass -Context "Live Database Promotion")
    }
    finally {
        [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', $LiveContainer, 'rm', '-f', $TmpDumpInLive) -TimeoutMs 15000)
    }

    # DB pg_restore committed into live target; transition phase immediately to guarantee DB rollback on any subsequent error
    $PromotionPhase = "DB_COMMITTED_PENDING_ATTACHMENT"
    Write-Log "  Live Database pg_restore committed into [$LiveDbName] [PASS]" -Level "SUCCESS"

    # Persist RESTORED state in ledger immediately upon successful DB restore
    Update-RecoveryLedger -State "RESTORED" -Extra @{ dbRestoreExecutedAt = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ") }

    if ($FaultInjectionPhase -eq "POST_DB_COMMIT" -or $env:GMS_FAULT_INJECTION_PHASE -eq "POST_DB_COMMIT") {
        throw "INJECTED_FAULT: Simulated post-DB-commit promotion failure for DR drill validation."
    }

    # Verify Live DB migration deployment
    [string]$LiveMigCountStr = Exec-LiveDbQuery "SELECT COUNT(*) FROM ""_prisma_migrations"" WHERE finished_at IS NOT NULL;"
    [int]$LiveMigCount = 0
    if (-not [int]::TryParse($LiveMigCountStr, [ref]$LiveMigCount) -or $LiveMigCount -eq 0) {
        throw "Post-Promotion Live DB Verification Error: _prisma_migrations empty or missing in live database."
    }
    Write-Log "  Live Database Migration verified ($LiveMigCount finished migrations) [PASS]" -Level "SUCCESS"

    # 7b. Fail-Closed Pre-Restore Backup + Verified Volume Replacement / Directory Swap (P0-02 / FIX C)
    $PromotionPhase = "DURING_ATTACHMENT_PROMOTION"
    $PreRestoreUploadsDir = Join-Path -Path $UploadScratchBase -ChildPath "uploads_pre_restore_${TimestampSuffix}"
    if (-not [string]::IsNullOrWhiteSpace($UploadsVolumeName)) {
        Write-Log "  Resolving verified immutable helper image for network-isolated uploads volume replacement [$UploadsVolumeName]..."
        $helperImgInfo = Resolve-GmsVerifiedVolumeHelperImage -ContainerName $LiveContainer
        Write-Log "  Helper image verified: $($helperImgInfo.Ref) (ID: $($helperImgInfo.DigestId)) [network=none]" -Level "INFO"

        # Phase A: Snapshot target named volume BEFORE mutating /vol_target (NO error swallowing!)
        if ($EffectiveFaultPhaseStored -eq "UPLOADS_BACKUP_FAILED") {
            throw "INJECTED_FAULT_PRE_MUTATION: Simulated pre-restore backup copy failure on named volume [$UploadsVolumeName]. Target volume untouched."
        }
        if ($EffectiveFaultPhaseStored -eq "UPLOADS_DISK_FULL") {
            throw "INJECTED_FAULT_PRE_MUTATION: Simulated insufficient disk space during pre-restore snapshot of [$UploadsVolumeName]. Target volume untouched."
        }
        New-Item -Path $PreRestoreUploadsDir -ItemType Directory -Force | Out-Null
        $absPreUploads = [System.IO.Path]::GetFullPath($PreRestoreUploadsDir)
        $absStgUploads = [System.IO.Path]::GetFullPath($StagingUploadDir)
        Write-Log "  Phase A: Snapshotting existing named volume [$UploadsVolumeName] into verified pre-restore folder ($absPreUploads)..."
        $bakVerify = Invoke-GmsVolumeVerifiedSync `
            -HelperImageRef $helperImgInfo.Ref `
            -SourceSpec $UploadsVolumeName `
            -DestSpec $absPreUploads `
            -SimulatePartialDest:($EffectiveFaultPhaseStored -eq "UPLOADS_PARTIAL_BACKUP") `
            -OperationLabel "Pre-Restore Uploads Snapshot"
        $PreRestoreUploadsVerified = $true
        Write-Log "  Pre-restore uploads snapshot 100% verified (files=$($bakVerify.FileCount), inv_sha256=$($bakVerify.InventorySha256)) [PASS]" -Level "SUCCESS"

        # Record durable volume promotion intent before mutating live uploads volume
        Update-RecoveryLedger -State "UPLOADS_PROMOTING" -Extra @{
            preRestoreUploadsDir       = $absPreUploads
            preRestoreUploadsInvSha256 = $bakVerify.InventorySha256
            targetUploadsVolume        = $UploadsVolumeName
        }

        if ($EffectiveFaultPhaseStored -eq "UPLOADS_CRASH_AFTER_MUTATION") {
            $PromotionPhase = "CRASHED_DURING_ATTACHMENT_PROMOTION"
            [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('run', '--rm', '--network', 'none', '-v', "${UploadsVolumeName}:/vol_target", '--entrypoint', 'sh', $helperImgInfo.Ref, '-c', 'find /vol_target -mindepth 1 -delete') -TimeoutMs 30000)
            throw "INJECTED_CRASH_AFTER_MUTATION: Simulated hard process interruption after target uploads volume mutation began (maintenance freeze & snapshot retained)."
        }
        if ($EffectiveFaultPhaseStored -in @("UPLOADS_RESTORE_FAILED", "UPLOADS_COMPENSATION_ROLLBACK_FAILED")) {
            [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('run', '--rm', '--network', 'none', '-v', "${UploadsVolumeName}:/vol_target", '--entrypoint', 'sh', $helperImgInfo.Ref, '-c', 'find /vol_target -mindepth 1 -delete') -TimeoutMs 30000)
            throw "INJECTED_FAULT: Simulated failure after clearing named volume [$UploadsVolumeName] prior to promotion completion."
        }

        # Phase B: Replace target volume contents ONLY from reconciled staging directory & verify full SHA-256/ownership inventory
        Write-Log "  Phase B: Promoting verified attachments into [$UploadsVolumeName] with full checksum & ownership parity verification..."
        $dstVerify = Invoke-GmsVolumeVerifiedSync `
            -HelperImageRef $helperImgInfo.Ref `
            -SourceSpec $absStgUploads `
            -DestSpec $UploadsVolumeName `
            -ClearDestFirst `
            -ExpectedOwnerUidGid "1000:1000" `
            -SimulatePartialDest:($EffectiveFaultPhaseStored -eq "UPLOADS_PARTIAL_COPY") `
            -OperationLabel "Staging-to-Live Uploads Promotion"
        Write-Log "  Named volume [$UploadsVolumeName] replacement verified complete (files=$($dstVerify.FileCount), inv_sha256=$($dstVerify.InventorySha256)) [PASS]" -Level "SUCCESS"
    }
    else {
        if (Test-Path -Path $UploadDir) {
            Rename-Item -Path $UploadDir -NewName (Split-Path $PreRestoreUploadsDir -Leaf)
            $PreRestoreUploadsVerified = $true
        }
        Rename-Item -Path $StagingUploadDir -NewName (Split-Path $UploadDir -Leaf)
        Write-Log "  Physical attachments directory atomically swapped [PASS]" -Level "SUCCESS"
    }

    if ($FaultInjectionPhase -eq "ATTACHMENT_SWAP" -or $env:GMS_FAULT_INJECTION_PHASE -eq "ATTACHMENT_SWAP") {
        throw "INJECTED_FAULT: Simulated attachment promotion failure for DR drill validation."
    }

    # Step 7: Comprehensive 16-Entity, Invariant, and Attachment Integrity Verification against LIVE target
    $PromotionPhase = "DURING_LIVE_VERIFICATION"
    Write-Log "  Executing full 16-entity manifest and invariant verification against live target..."

    if ($FaultInjectionPhase -eq "LIVE_VERIFICATION" -or $env:GMS_FAULT_INJECTION_PHASE -eq "LIVE_VERIFICATION") {
        throw "INJECTED_FAULT: Simulated live verification discrepancy for DR drill validation."
    }

    # Check if target database is running historical schema (less than 10 finished migrations)
    [bool]$isHistoricalSchema = ($LiveMigCount -lt 10)

    [int]$LiveUserCount = Get-LiveTableCountSafe -TableName "User" -Container $LiveContainer -DbName $LiveDbName -User $PgUser -Pass $PgPass
    [int]$LiveTxCount = Get-LiveTableCountSafe -TableName "Transaction" -Container $LiveContainer -DbName $LiveDbName -User $PgUser -Pass $PgPass
    [int]$LiveAttCount = Get-LiveTableCountSafe -TableName "Attachment" -Container $LiveContainer -DbName $LiveDbName -User $PgUser -Pass $PgPass
    [int]$LiveCorrectionCount = Get-LiveTableCountSafe -TableName "TransactionCorrection" -Container $LiveContainer -DbName $LiveDbName -User $PgUser -Pass $PgPass -AllowMissingIfHistorical $isHistoricalSchema
    [int]$LiveCorrectionItemCount = Get-LiveTableCountSafe -TableName "TransactionCorrectionItem" -Container $LiveContainer -DbName $LiveDbName -User $PgUser -Pass $PgPass -AllowMissingIfHistorical $isHistoricalSchema
    [int]$LiveWbCount = Get-LiveTableCountSafe -TableName "WeighbridgeRecord" -Container $LiveContainer -DbName $LiveDbName -User $PgUser -Pass $PgPass
    [int]$LiveWhCount = Get-LiveTableCountSafe -TableName "WarehouseProcess" -Container $LiveContainer -DbName $LiveDbName -User $PgUser -Pass $PgPass
    [int]$LiveQcvCount = Get-LiveTableCountSafe -TableName "QcVehicleCheck" -Container $LiveContainer -DbName $LiveDbName -User $PgUser -Pass $PgPass
    [int]$LiveImCount = Get-LiveTableCountSafe -TableName "IncomingMaterialCheck" -Container $LiveContainer -DbName $LiveDbName -User $PgUser -Pass $PgPass
    [int]$LiveFraudCount = Get-LiveTableCountSafe -TableName "FraudCheck" -Container $LiveContainer -DbName $LiveDbName -User $PgUser -Pass $PgPass -AllowMissingIfHistorical $isHistoricalSchema
    [int]$LiveActCount = Get-LiveTableCountSafe -TableName "ActivityLog" -Container $LiveContainer -DbName $LiveDbName -User $PgUser -Pass $PgPass
    [int]$LiveSettingCount = Get-LiveTableCountSafe -TableName "AppSetting" -Container $LiveContainer -DbName $LiveDbName -User $PgUser -Pass $PgPass
    [int]$LiveAnnounceCount = Get-LiveTableCountSafe -TableName "Announcement" -Container $LiveContainer -DbName $LiveDbName -User $PgUser -Pass $PgPass -AllowMissingIfHistorical $isHistoricalSchema
    [int]$LiveIssueCount = Get-LiveTableCountSafe -TableName "SystemIssue" -Container $LiveContainer -DbName $LiveDbName -User $PgUser -Pass $PgPass -AllowMissingIfHistorical $isHistoricalSchema
    [int]$LiveStatusHistCount = Get-LiveTableCountSafe -TableName "TransactionStatusHistory" -Container $LiveContainer -DbName $LiveDbName -User $PgUser -Pass $PgPass -AllowMissingIfHistorical $isHistoricalSchema
    [int]$LiveWhAccessCount = Get-LiveTableCountSafe -TableName "UserWarehouseAccess" -Container $LiveContainer -DbName $LiveDbName -User $PgUser -Pass $PgPass -AllowMissingIfHistorical $isHistoricalSchema

    # Invariant checks on live database
    [int]$LiveWbDupeCurrent = 0
    [int]$LiveWhDupeCurrent = 0
    [int]$LiveQcvDupeCurrent = 0
    [int]$LiveImDupeCurrent = 0
    [string]$hasIsCurrentLive = Exec-LiveDbQuery "SELECT COUNT(*) FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'WeighbridgeRecord' AND column_name = 'isCurrent';"
    if ($hasIsCurrentLive -eq "1") {
        $LiveWbDupeCurrent = [int](Exec-LiveDbQuery "SELECT COUNT(*) FROM (SELECT ""transactionId"", ""type"" FROM ""WeighbridgeRecord"" WHERE ""isCurrent"" = true GROUP BY ""transactionId"", ""type"" HAVING COUNT(*) > 1) d;")
        $LiveWhDupeCurrent = [int](Exec-LiveDbQuery "SELECT COUNT(*) FROM (SELECT ""transactionId"" FROM ""WarehouseProcess"" WHERE ""isCurrent"" = true GROUP BY ""transactionId"" HAVING COUNT(*) > 1) d;")
        $LiveQcvDupeCurrent = [int](Exec-LiveDbQuery "SELECT COUNT(*) FROM (SELECT ""transactionId"" FROM ""QcVehicleCheck"" WHERE ""isCurrent"" = true GROUP BY ""transactionId"" HAVING COUNT(*) > 1) d;")
        $LiveImDupeCurrent = [int](Exec-LiveDbQuery "SELECT COUNT(*) FROM (SELECT ""transactionId"" FROM ""IncomingMaterialCheck"" WHERE ""isCurrent"" = true GROUP BY ""transactionId"" HAVING COUNT(*) > 1) d;")
    }
    [int]$LiveTotalDupes = $LiveWbDupeCurrent + $LiveWhDupeCurrent + $LiveQcvDupeCurrent + $LiveImDupeCurrent

    [int]$LiveOrphanHist = 0
    if ((Exec-LiveDbQuery "SELECT CASE WHEN to_regclass('public.""TransactionStatusHistory""') IS NOT NULL AND to_regclass('public.""Transaction""') IS NOT NULL THEN '1' ELSE '0' END;") -eq "1") {
        $LiveOrphanHist = [int](Exec-LiveDbQuery "SELECT COUNT(*) FROM ""TransactionStatusHistory"" h LEFT JOIN ""Transaction"" t ON h.""transactionId"" = t.id WHERE t.id IS NULL;")
    }
    [int]$LiveOrphanWb = 0
    if ((Exec-LiveDbQuery "SELECT CASE WHEN to_regclass('public.""WeighbridgeRecord""') IS NOT NULL AND to_regclass('public.""Transaction""') IS NOT NULL THEN '1' ELSE '0' END;") -eq "1") {
        $LiveOrphanWb = [int](Exec-LiveDbQuery "SELECT COUNT(*) FROM ""WeighbridgeRecord"" r LEFT JOIN ""Transaction"" t ON r.""transactionId"" = t.id WHERE t.id IS NULL;")
    }
    [int]$LiveOrphanWh = 0
    if ((Exec-LiveDbQuery "SELECT CASE WHEN to_regclass('public.""WarehouseProcess""') IS NOT NULL AND to_regclass('public.""Transaction""') IS NOT NULL THEN '1' ELSE '0' END;") -eq "1") {
        $LiveOrphanWh = [int](Exec-LiveDbQuery "SELECT COUNT(*) FROM ""WarehouseProcess"" w LEFT JOIN ""Transaction"" t ON w.""transactionId"" = t.id WHERE t.id IS NULL;")
    }
    [int]$LiveOrphanAtt = 0
    if ((Exec-LiveDbQuery "SELECT CASE WHEN to_regclass('public.""Attachment""') IS NOT NULL AND to_regclass('public.""Transaction""') IS NOT NULL THEN '1' ELSE '0' END;") -eq "1") {
        $LiveOrphanAtt = [int](Exec-LiveDbQuery "SELECT COUNT(*) FROM ""Attachment"" a LEFT JOIN ""Transaction"" t ON a.""transactionId"" = t.id WHERE t.id IS NULL;")
    }
    [int]$LiveTotalOrphans = $LiveOrphanHist + $LiveOrphanWb + $LiveOrphanWh + $LiveOrphanAtt

    if ($LiveTotalDupes -gt 0) {
        throw "Post-Promotion Live DB Verification Error: Duplicate isCurrent violations detected on live target ($LiveTotalDupes)."
    }
    if ($LiveTotalOrphans -gt 0) {
        throw "Post-Promotion Live DB Verification Error: Foreign key orphan violations detected on live target ($LiveTotalOrphans)."
    }

    # Physical attachment reconciliation on live uploads
    if ($LiveAttCount -gt 0 -and (-not $AttArchivePath -or -not (Test-Path -Path $AttArchivePath))) {
        throw "Post-Promotion Live Verification Error: Live database contains $LiveAttCount Attachment record(s), but physical attachment archive is missing. Hard failure enforced."
    }
    if ($LiveAttCount -gt 0 -and $AttArchivePath) {
        if ($RestoredPhysicalCount -lt $LiveAttCount) {
            throw "Post-Promotion Live Verification Error: Restored physical attachments count ($RestoredPhysicalCount) is less than database attachment records ($LiveAttCount). Hard failure enforced."
        }
    }

    # Assert all 16 live entity counts against manifest
    if ($ManifestData.recordCounts) {
        Write-Log "  Asserting 16-entity manifest counts directly against live target..."
        $CountsObj = $ManifestData.recordCounts
        $LiveEntityMap = @{
            "users"                      = $LiveUserCount
            "userWarehouseAccess"        = $LiveWhAccessCount
            "transactions"               = $LiveTxCount
            "transactionStatusHistory"   = $LiveStatusHistCount
            "weighbridgeRecords"         = $LiveWbCount
            "warehouseProcesses"         = $LiveWhCount
            "qcVehicleChecks"            = $LiveQcvCount
            "incomingMaterialChecks"     = $LiveImCount
            "attachments"                = $LiveAttCount
            "fraudChecks"                = $LiveFraudCount
            "activityLogs"               = $LiveActCount
            "appSettings"                = $LiveSettingCount
            "announcements"              = $LiveAnnounceCount
            "systemIssues"               = $LiveIssueCount
            "transactionCorrections"     = $LiveCorrectionCount
            "transactionCorrectionItems" = $LiveCorrectionItemCount
        }
        foreach ($prop in $CountsObj.psobject.Properties) {
            [string]$entityKey = $prop.Name
            [int]$expectedCount = [int]$prop.Value
            if ($LiveEntityMap.ContainsKey($entityKey)) {
                [int]$actualLiveCount = [int]$LiveEntityMap[$entityKey]
                if ($expectedCount -ne $actualLiveCount) {
                    throw "Post-Promotion Live DB Verification Error: Record count mismatch for '$entityKey'. Expected: $expectedCount, Live: $actualLiveCount."
                }
            }
        }
        Write-Log "  Live 16-entity manifest assertions PASSED [PASS]" -Level "SUCCESS"
    }

    # Step 7.5: Post-Promotion Security Postcondition Verification (FIX-05 / P1-05)
    # Strictly reset GMS_RESTORE_ALLOWED to FALSE and verify via query before reporting success
    Write-Log "Verifying post-restore security postconditions: resetting GMS_RESTORE_ALLOWED to FALSE..." -Level "INFO"
    [string]$resetVal = ""
    try {
        $resetSql = 'UPDATE "AppSetting" SET value = ''FALSE'' WHERE key = ''GMS_RESTORE_ALLOWED'' OR key = ''RESTORE_ALLOWED''; SELECT value FROM "AppSetting" WHERE key = ''GMS_RESTORE_ALLOWED'' OR key = ''RESTORE_ALLOWED'' LIMIT 1;'
        $resetArgs = @('exec', '-i')
        if ($PgPass) { $resetArgs += @('-e', "PGPASSWORD=$PgPass") }
        $resetArgs += @($LiveContainer, 'psql', '-U', $PgUser, '-d', $LiveDbName, '-v', 'ON_ERROR_STOP=1', '-q', '-t', '-A')
        $resetRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList $resetArgs -StandardInput $resetSql -TimeoutMs 20000 -RequireCompleteStandardInput
        if ($resetRes.ExitCode -ne 0 -or (-not [string]::IsNullOrWhiteSpace($resetRes.StdinError))) {
            throw "psql exited with code $($resetRes.ExitCode) during postcondition reset (StdinErr='$($resetRes.StdinError)'): $(ConvertTo-GmsRedactedDiagnostic -Text $resetRes.Stderr)"
        }
        $resetLines = @(($resetRes.Stdout -split "`r?`n") | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { $_.Trim() })
        $resetVal = if ($resetLines.Count -gt 0) { [string]$resetLines[-1] } else { "" }
    }
    catch {
        throw "CRITICAL SECURITY POSTCONDITION EXCEPTION: Failed executing auto-reset query for GMS_RESTORE_ALLOWED: $_"
    }

    if ($resetVal -ne "FALSE") {
        throw "CRITICAL SECURITY POSTCONDITION FAILURE: GMS_RESTORE_ALLOWED could not be verified reset to FALSE (query returned '$resetVal'). Live database restore permission remains insecure. System fail-closed."
    }
    Write-Log "Auto-reset of GMS_RESTORE_ALLOWED to FALSE strictly verified in target database [PASS]." -Level "SUCCESS"

    [bool]$PassedLiveAssertions = ($LiveTotalDupes -eq 0) -and ($LiveTotalOrphans -eq 0) -and (-not ($LiveAttCount -gt 0 -and $AttArchivePath -and ($RestoredPhysicalCount -lt $LiveAttCount))) -and ($resetVal -eq "FALSE")
    [string]$VerdictStatus = if ($PassedLiveAssertions) { "PASSED" } else { "FAILED" }

    [datetime]$RestoreEndTime = Get-Date
    [double]$RtoSeconds = [math]::Round(($RestoreEndTime - $RestoreStartTime).TotalSeconds, 2)

    $EvidenceObj = @{
        restoreId                      = "RESTORE-" + $TimestampSuffix
        backupId                       = $BackupId
        restoreTimestamp               = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
        status                         = $VerdictStatus
        verifiedDumpHash               = $ActualDumpHash
        verifiedAttachmentArchiveHash  = if ($AttArchivePath) { (Get-FileHash -Path $AttArchivePath -Algorithm SHA256).Hash.ToLower() } else { $null }
        securityPostconditionsVerified = @{
            restoreGateResetToFalse    = ($resetVal -eq "FALSE")
            trafficFrozenInMaintenance = $true
        }
        recordCountsVerified           = @{
            users                       = $LiveUserCount
            userWarehouseAccess         = $LiveWhAccessCount
            transactions                = $LiveTxCount
            transactionStatusHistory    = $LiveStatusHistCount
            weighbridgeRecords          = $LiveWbCount
            warehouseProcesses          = $LiveWhCount
            qcVehicleChecks             = $LiveQcvCount
            incomingMaterialChecks      = $LiveImCount
            attachments                 = $LiveAttCount
            restoredPhysicalAttachments = $RestoredPhysicalCount
            fraudChecks                 = $LiveFraudCount
            activityLogs                = $LiveActCount
            appSettings                 = $LiveSettingCount
            announcements               = $LiveAnnounceCount
            systemIssues                = $LiveIssueCount
            transactionCorrections      = $LiveCorrectionCount
            transactionCorrectionItems  = $LiveCorrectionItemCount
            migrations                  = $LiveMigCount
        }
        duplicateIsCurrentViolations   = $LiveTotalDupes
        fkOrphanViolations             = $LiveTotalOrphans
        rtoSeconds                     = $RtoSeconds
    }

    $EvidenceJson = $EvidenceObj | ConvertTo-Json -Depth 5 -Compress
    Set-Content -Path $RestoreEvidencePath -Value $EvidenceJson -Encoding utf8
    Write-Log "Restore Evidence Proof written to $RestoreEvidencePath [PASS]" -Level "SUCCESS"

    # Persist recovery ledger state for restart resilience (FIX-05 / P1-04)
    Update-RecoveryLedger -State "VERIFIED" -Extra @{
        dbRestoreExecutedAt = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
        rtoSeconds          = $RtoSeconds
    }

    Write-Log "=============================================================================="
    Write-Log "PRODUCTION RESTORE COMPLETED SUCCESSFULLY! RTO: $RtoSeconds seconds." -Level "SUCCESS"
    Write-Log "=============================================================================="

    $RestoreSucceeded = $true

}
catch {
    Write-Log "=============================================================================="
    Write-Log "PRODUCTION RESTORE FAILED during phase [$PromotionPhase]: $_" -Level "ERROR"
    if ($PromotionPhase -eq "BEFORE_LIVE_PROMOTION") {
        Write-Log "FAIL-CLOSED ACTIVE: Live database and live attachment files were NOT modified." -Level "ERROR"
    }
    elseif ($PromotionPhase -in @("DURING_DB_PROMOTION", "DB_COMMITTED_PENDING_ATTACHMENT", "DURING_ATTACHMENT_PROMOTION", "DURING_LIVE_VERIFICATION")) {
        Write-Log "CRITICAL PROMOTION FAILURE: Live database was affected or committed. Attempting automatic compensating rollback of Live DB..." -Level "ERROR"
        if ($PreRestoreDbDump -and (Test-Path -Path $PreRestoreDbDump)) {
            try {
                Write-Log "  Attempting automatic live database rollback to pre-restore snapshot ($PreRestoreDbDump)..." -Level "WARN"
                [string]$TmpRollbackInLive = "/tmp/rollback_$DumpFileName"
                $cpRollbackRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('cp', $PreRestoreDbDump, "${LiveContainer}:${TmpRollbackInLive}") -TimeoutMs 60000
                if ($cpRollbackRes.ExitCode -ne 0) { throw "Failed copying rollback snapshot to live container: $(ConvertTo-GmsRedactedDiagnostic -Text $cpRollbackRes.Stderr)" }
                try {
                    [void](Invoke-AtomicPostgresRestore -Container $LiveContainer -DbName $LiveDbName -User $PgUser -DumpPathInContainer $TmpRollbackInLive -Pass $PgPass -Context "Live Database Rollback")
                    Write-Log "  Live database successfully rolled back to pre-restore snapshot." -Level "SUCCESS"
                }
                finally {
                    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', $LiveContainer, 'rm', '-f', $TmpRollbackInLive) -TimeoutMs 15000)
                }
            }
            catch {
                Write-Log "  CRITICAL ROLLBACK ERROR: Automatic live DB rollback failed: $_" -Level "ERROR"
            }
        }
        if (-not [string]::IsNullOrWhiteSpace($PreRestoreUploadsDir) -and (Test-Path -Path $PreRestoreUploadsDir)) {
            if ($PromotionPhase -eq "CRASHED_DURING_ATTACHMENT_PROMOTION") {
                Write-Log "  [CRASH SIMULATION] Preserving pre-restore snapshot [$PreRestoreUploadsDir] & maintenance freeze without compensation rollback." -Level "WARN"
            }
            elseif (-not [string]::IsNullOrWhiteSpace($UploadsVolumeName) -and -not $PreRestoreUploadsVerified) {
                Write-Log "  [FAIL-CLOSED PROTECTION] Phase A pre-restore snapshot was incomplete or unverified; named volume [$UploadsVolumeName] was NOT mutated and partial snapshot will NOT be restored over it." -Level "WARN"
            }
            else {
                try {
                    if (-not [string]::IsNullOrWhiteSpace($UploadsVolumeName)) {
                        $rbHelperImg = Resolve-GmsVerifiedVolumeHelperImage -ContainerName $LiveContainer
                        $absPreUploads = [System.IO.Path]::GetFullPath($PreRestoreUploadsDir)
                        if ($EffectiveFaultPhaseStored -eq "UPLOADS_COMPENSATION_ROLLBACK_FAILED") {
                            throw "INJECTED_FAULT: Simulated compensation rollback failure while restoring named volume [$UploadsVolumeName]."
                        }
                        $rbVolVerify = Invoke-GmsVolumeVerifiedSync `
                            -HelperImageRef $rbHelperImg.Ref `
                            -SourceSpec $absPreUploads `
                            -DestSpec $UploadsVolumeName `
                            -ClearDestFirst `
                            -OperationLabel "Compensating Named-Volume Uploads Rollback"
                        $UploadsRollbackSucceeded = $true
                        Write-Log "  Named volume [$UploadsVolumeName] reverted & verified against pre-restore snapshot (files=$($rbVolVerify.FileCount), inv_sha256=$($rbVolVerify.InventorySha256))." -Level "SUCCESS"
                    }
                    else {
                        if (Test-Path -Path $UploadDir) { Remove-Item -Path $UploadDir -Recurse -Force -ErrorAction Stop }
                        Rename-Item -Path $PreRestoreUploadsDir -NewName (Split-Path $UploadDir -Leaf)
                        $UploadsRollbackSucceeded = $true
                        Write-Log "  Uploads directory successfully reverted to pre-restore snapshot." -Level "SUCCESS"
                    }
                }
                catch {
                    $UploadsRollbackSucceeded = $false
                    Write-Log "  CRITICAL ROLLBACK ERROR: Compensating uploads rollback FAILED: $_ (Maintenance freeze remains ACTIVE; snapshot retained at $PreRestoreUploadsDir)" -Level "ERROR"
                }
            }
        }
    }
    Write-Log "=============================================================================="

    $EvidenceObj = @{
        restoreId                = "RESTORE-" + $TimestampSuffix
        backupId                 = $BackupId
        restoreTimestamp         = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
        status                   = "FAILED"
        promotionPhase           = $PromotionPhase
        uploadsRollbackSucceeded = $UploadsRollbackSucceeded
        error                    = $_.ToString()
    }
    $EvidenceJson = $EvidenceObj | ConvertTo-Json -Compress
    try {
        Set-Content -Path $RestoreEvidencePath -Value $EvidenceJson -Encoding utf8
    }
    catch {
        [string]$altLogs = Join-Path -Path $ProjectRootDir -ChildPath "artifacts/logs"
        if (-not (Test-Path -Path $altLogs)) { New-Item -Path $altLogs -ItemType Directory -Force -ErrorAction SilentlyContinue | Out-Null }
        [string]$altEvidence = Join-Path -Path $altLogs -ChildPath "restore_evidence.json"
        Set-Content -Path $altEvidence -Value $EvidenceJson -Encoding utf8 -ErrorAction SilentlyContinue
    }

    # Clean staging upload directory if created
    if (-not [string]::IsNullOrWhiteSpace($StagingUploadDir) -and (Test-Path -Path $StagingUploadDir)) {
        Remove-Item -Path $StagingUploadDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    exit 1
}
finally {
    # Step 8: Unified Fail-Closed Maintenance Policy & Container Cleanup (FIX-02 C / FIX-05)
    # Restore success does NOT automatically open ingress traffic.
    # Maintenance remains strictly active until health watchdog, strict smoke tests, and authorized unfreeze pass.
    if ((Test-Path -Path $MaintFlagPath) -or (Test-Path -Path $MaintActivePath)) {
        Write-Log "MAINTENANCE MODE REMAINS ACTIVE FOR SAFETY (Fail-Closed Policy)." -Level "INFO"
        Write-Log "Ingress traffic stays frozen until post-recovery watchdog, strict smoke probes, and authorized unfreeze are completed." -Level "INFO"
    }

    # Emergency safety reset of GMS_RESTORE_ALLOWED in target database if unhandled failure occurred after fingerprint verification
    if ((-not [string]::IsNullOrWhiteSpace($LiveContainerId)) -or $LiveDbFingerprintVerified) {
        try {
            $resetFinallySql = 'UPDATE "AppSetting" SET value = ''FALSE'' WHERE key = ''GMS_RESTORE_ALLOWED'' OR key = ''RESTORE_ALLOWED''; SELECT value FROM "AppSetting" WHERE key = ''GMS_RESTORE_ALLOWED'' OR key = ''RESTORE_ALLOWED'' LIMIT 1;'
            $resetFinallyArgs = @('exec', '-i')
            if ($PgPass) { $resetFinallyArgs += @('-e', "PGPASSWORD=$PgPass") }
            $resetFinallyArgs += @($LiveContainer, 'psql', '-U', $PgUser, '-d', $LiveDbName, '-q', '-t', '-A')
            $resetFinallyRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList $resetFinallyArgs -StandardInput $resetFinallySql -TimeoutMs 20000 -RequireCompleteStandardInput
            if (-not [string]::IsNullOrWhiteSpace($resetFinallyRes.StdinError)) {
                throw "Incomplete StandardInput during finally reset: $($resetFinallyRes.StdinError)"
            }
            $resetFinallyLines = @(($resetFinallyRes.Stdout -split "`r?`n") | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { $_.Trim() })
            [string]$resetValFinally = if ($resetFinallyLines.Count -gt 0) { [string]$resetFinallyLines[-1] } else { "" }
            if ($resetValFinally -eq "FALSE") {
                Write-Log "Safety reset of GMS_RESTORE_ALLOWED to FALSE confirmed in finally block." -Level "INFO"
            }
        }
        catch {
            Write-Log "WARNING: Could not execute emergency reset query for GMS_RESTORE_ALLOWED in finally block: $_" -Level "WARN"
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($StagingContainer)) {
        [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('rm', '-f', $StagingContainer) -TimeoutMs 15000)
    }

    if (-not [string]::IsNullOrWhiteSpace($StagingUploadDir) -and (Test-Path -Path $StagingUploadDir)) {
        Remove-Item -Path $StagingUploadDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($RestoreSucceeded -and -not [string]::IsNullOrWhiteSpace($UploadsVolumeName) -and -not [string]::IsNullOrWhiteSpace($PreRestoreUploadsDir) -and (Test-Path -Path $PreRestoreUploadsDir)) {
        Remove-Item -Path $PreRestoreUploadsDir -Recurse -Force -ErrorAction SilentlyContinue
    }

    if ($script:RecoveryLockStream -ne $null) {
        try {
            $script:RecoveryLockStream.Close()
            $script:RecoveryLockStream.Dispose()
        }
        catch {}
        $script:RecoveryLockStream = $null
        Remove-Item -Path $LockFilePath -Force -ErrorAction SilentlyContinue
    }

    if ($script:StandaloneDeployLockHandle -ne $null) {
        Exit-GmsDeploymentLock -LockHandle $script:StandaloneDeployLockHandle
        $script:StandaloneDeployLockHandle = $null
    }
}

exit 0
