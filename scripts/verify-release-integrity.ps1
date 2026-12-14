# ==============================================================================
# GMS Independent Pre-Deployment Release Integrity & Provenance Verifier (P0-08)
# ==============================================================================
# Verifies cryptographically before running deployment mutations:
#   1. TargetReleaseSha is full 40-char hex SHA matching release provenance JSON
#      and release manifest (if provided).
#   2. Every mandatory deployment, dual-runtime module, schema, runtime spec,
#      watchdog, restore, and task script is covered by BOTH RELEASE_CHECKSUMS.sha256
#      and release_manifest_provenance.json, with identical SHA-256 hashes.
#   3. Live SHA-256 of every mandatory file on disk matches expected release hash
#      100% fail-closed.
#   4. Optional Docker image digest match and `gh attestation verify`.
# ==============================================================================

param(
    [Parameter(Mandatory = $true)]
    [string]$TargetReleaseSha,

    [Parameter(Mandatory = $false)]
    [string]$WorkspaceRoot = "",

    [Parameter(Mandatory = $false)]
    [string]$ChecksumsPath = "",

    [Parameter(Mandatory = $false)]
    [string]$ProvenanceManifestPath = "",

    [Parameter(Mandatory = $false)]
    [string]$ReleaseManifestPath = "",

    [Parameter(Mandatory = $false)]
    [string]$BackendDigest = "",

    [Parameter(Mandatory = $false)]
    [string]$FrontendDigest = "",

    [Parameter(Mandatory = $false)]
    [string]$MigratorDigest = "",

    [Parameter(Mandatory = $false)]
    [switch]$VerifyAttestation
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

if ($TargetReleaseSha -notmatch '^[a-fA-F0-9]{40}$') {
    throw "CRITICAL INTEGRITY FAILURE (P0-08): -TargetReleaseSha '$TargetReleaseSha' must be a full 40-character hex Git commit SHA."
}
$expectedShaLower = $TargetReleaseSha.ToLowerInvariant()

if (-not $WorkspaceRoot) {
    $WorkspaceRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot ".."))
}
if (-not $ChecksumsPath) {
    $ChecksumsPath = Join-Path $WorkspaceRoot "artifacts\release-proof\RELEASE_CHECKSUMS.sha256"
}
if (-not $ProvenanceManifestPath) {
    $ProvenanceManifestPath = Join-Path $WorkspaceRoot "artifacts\release-proof\release_manifest_provenance.json"
}

if (-not [System.IO.File]::Exists($ChecksumsPath)) {
    throw "CRITICAL INTEGRITY FAILURE (P0-08): RELEASE_CHECKSUMS.sha256 missing at '$ChecksumsPath'."
}
if (-not [System.IO.File]::Exists($ProvenanceManifestPath)) {
    throw "CRITICAL INTEGRITY FAILURE (P0-08): release_manifest_provenance.json missing at '$ProvenanceManifestPath'."
}

$provObj = Get-Content -LiteralPath $ProvenanceManifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
if (-not $provObj.PSObject.Properties['gitSha'] -or [string]$provObj.gitSha.ToString().ToLowerInvariant() -ne $expectedShaLower) {
    throw "CRITICAL INTEGRITY FAILURE (P0-08): Provenance manifest gitSha '$($provObj.gitSha)' does not match expected TargetReleaseSha '$expectedShaLower'."
}

if ($ReleaseManifestPath) {
    if (-not [System.IO.File]::Exists($ReleaseManifestPath)) {
        throw "CRITICAL INTEGRITY FAILURE (P0-08): Specified ReleaseManifestPath not found: '$ReleaseManifestPath'."
    }
    $relObj = Get-Content -LiteralPath $ReleaseManifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($shaProp in @('gitSha', 'releaseSha', 'ciPassedSha', 'buildSha', 'manifestSha')) {
        if ($relObj.PSObject.Properties[$shaProp]) {
            $val = [string]$relObj.$shaProp
            if ($val.ToLowerInvariant() -ne $expectedShaLower) {
                throw "CRITICAL INTEGRITY FAILURE (P0-08): Release manifest '$shaProp' ('$val') mismatches TargetReleaseSha '$expectedShaLower'."
            }
        }
    }
    if ($BackendDigest -and $relObj.backend.digest -ne $BackendDigest) {
        throw "CRITICAL INTEGRITY FAILURE (P0-08): BackendDigest '$BackendDigest' mismatches release manifest '$($relObj.backend.digest)'."
    }
    if ($FrontendDigest -and $relObj.frontend.digest -ne $FrontendDigest) {
        throw "CRITICAL INTEGRITY FAILURE (P0-08): FrontendDigest '$FrontendDigest' mismatches release manifest '$($relObj.frontend.digest)'."
    }
    if ($MigratorDigest -and $relObj.migrator.digest -ne $MigratorDigest) {
        throw "CRITICAL INTEGRITY FAILURE (P0-08): MigratorDigest '$MigratorDigest' mismatches release manifest '$($relObj.migrator.digest)'."
    }
}

# Parse RELEASE_CHECKSUMS.sha256 into normalized map
$checksumMap = @{}
foreach ($line in (Get-Content -LiteralPath $ChecksumsPath -Encoding UTF8)) {
    if ([string]::IsNullOrWhiteSpace($line)) { continue }
    if ($line -match '^\s*([a-fA-F0-9]{64})\s+\*?(.+?)\s*$') {
        $hashHex = $Matches[1].ToLowerInvariant()
        $relNorm = $Matches[2].Replace('\', '/').TrimStart('./')
        $checksumMap[$relNorm] = $hashHex
    }
}

$provArtifactsMap = @{}
if ($provObj.PSObject.Properties['artifacts'] -and $provObj.artifacts) {
    foreach ($ap in $provObj.artifacts.PSObject.Properties) {
        $relNorm = ([string]$ap.Name).Replace('\', '/').TrimStart('./')
        $provArtifactsMap[$relNorm] = [string]$ap.Value.sha256.ToString().ToLowerInvariant()
    }
}

$mandatoryRuntimeFiles = @(
    'scripts/Update-GMS.ps1',
    'scripts/deploy-with-rollback.ps1',
    'scripts/gms-autostart-watchdog.ps1',
    'scripts/gms-production-restore.ps1',
    'scripts/gms-health-monitor.ps1',
    'scripts/register-gms-autostart-task.ps1',
    'scripts/register-gms-health-monitor.ps1',
    'scripts/verify-release-integrity.ps1',
    'scripts/runtime/Gms.Runtime.Common.psm1',
    'scripts/runtime/Gms.Runtime.Compose.psm1',
    'scripts/runtime/Gms.Runtime.DockerCli.psm1',
    'deploy/runtime/gms-production.runtime.schema.json',
    'deploy/runtime/gms-production.runtime.json',
    'deploy/runtime/gms-localbackup.runtime.json'
)

$verifiedCount = 0
foreach ($mf in $mandatoryRuntimeFiles) {
    $normKey = $mf.Replace('\', '/')
    if (-not $checksumMap.ContainsKey($normKey)) {
        throw "CRITICAL INTEGRITY FAILURE (P0-08): Mandatory file '$normKey' missing from RELEASE_CHECKSUMS.sha256."
    }
    if (-not $provArtifactsMap.ContainsKey($normKey)) {
        throw "CRITICAL INTEGRITY FAILURE (P0-08): Mandatory file '$normKey' missing from release_manifest_provenance.json."
    }
    $expectedSumHash = $checksumMap[$normKey]
    $expectedProvHash = $provArtifactsMap[$normKey]
    if ($expectedSumHash -ne $expectedProvHash) {
        throw "CRITICAL INTEGRITY FAILURE (P0-08): Cross-artifact hash mismatch for '$normKey' (SHA256 file='$expectedSumHash', Provenance JSON='$expectedProvHash')."
    }

    $diskPath = Join-Path $WorkspaceRoot ($normKey.Replace('/', [System.IO.Path]::DirectorySeparatorChar))
    if (-not [System.IO.File]::Exists($diskPath)) {
        throw "CRITICAL INTEGRITY FAILURE (P0-08): Mandatory file '$diskPath' is missing on disk."
    }
    $actualDiskHash = (Get-FileHash -LiteralPath $diskPath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actualDiskHash -ne $expectedSumHash) {
        throw "CRITICAL INTEGRITY FAILURE (P0-08): Tampered/mismatched file hash on '$normKey' (Expected='$expectedSumHash', Actual='$actualDiskHash')."
    }
    $verifiedCount++
}

if ($VerifyAttestation) {
    $ghCmd = Get-Command gh -ErrorAction SilentlyContinue
    if (-not $ghCmd) {
        throw "CRITICAL INTEGRITY FAILURE (P0-08): -VerifyAttestation requested, but GitHub CLI ('gh') is not installed."
    }
    foreach ($imgRef in @(
        "ghcr.io/rahmatauliya10/gms-backend@$BackendDigest",
        "ghcr.io/rahmatauliya10/gms-frontend@$FrontendDigest",
        "ghcr.io/rahmatauliya10/gms-backend-migrator@$MigratorDigest"
    )) {
        if ($imgRef -match '@sha256:[a-fA-F0-9]{64}$') {
            $attOut = & $ghCmd.Source attestation verify "oci://$imgRef" --owner rahmatauliya10 2>&1
            if ($LASTEXITCODE -ne 0) {
                throw "CRITICAL ATTESTATION FAILURE (P0-08): gh attestation verify failed for '$imgRef': $($attOut | Out-String)"
            }
        }
    }
}

Write-Host "[GMS VERIFIER PASS] Verified $verifiedCount mandatory runtime/security artifacts & release SHA '$expectedShaLower'." -ForegroundColor Green
exit 0
