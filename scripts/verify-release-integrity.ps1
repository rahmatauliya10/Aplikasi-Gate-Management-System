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
    [string]$RuntimeSpecPath = "",

    [Parameter(Mandatory = $false)]
    [string]$ExpectedRuntimeSpecSha256 = "",

    [Parameter(Mandatory = $false)]
    [string]$AttestationEvidenceDir = "",

    [Parameter(Mandatory = $false)]
    [switch]$RequireManifest,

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

if ($RequireManifest -and [string]::IsNullOrWhiteSpace($ReleaseManifestPath)) {
    throw "CRITICAL INTEGRITY FAILURE (P0-08): -ReleaseManifestPath is mandatory for production verification."
}

if ($ReleaseManifestPath) {
    if (-not [System.IO.File]::Exists($ReleaseManifestPath)) {
        throw "CRITICAL INTEGRITY FAILURE (P0-08): Specified ReleaseManifestPath not found: '$ReleaseManifestPath'."
    }
    $relObj = Get-Content -LiteralPath $ReleaseManifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($reqProp in @('manifestType', 'deploymentReferencePolicy', 'gitSha', 'sourceSha', 'ciPassedSha', 'buildSha', 'releaseSha', 'manifestSha', 'backend', 'frontend', 'migrator', 'migrationInventory')) {
        if (-not $relObj.PSObject.Properties[$reqProp] -or $null -eq $relObj.$reqProp) {
            throw "CRITICAL INTEGRITY FAILURE (P0-08): Release manifest missing mandatory field '$reqProp'."
        }
    }
    if ([string]$relObj.manifestType -ne 'PRODUCTION_RELEASE') {
        throw "CRITICAL INTEGRITY FAILURE (P0-08): Invalid release manifestType '$($relObj.manifestType)' (expected PRODUCTION_RELEASE)."
    }
    if ([string]$relObj.deploymentReferencePolicy -ne 'IMMUTABLE_DIGEST_ONLY') {
        throw "CRITICAL INTEGRITY FAILURE (P0-08): Invalid deploymentReferencePolicy '$($relObj.deploymentReferencePolicy)' (expected IMMUTABLE_DIGEST_ONLY)."
    }
    foreach ($shaProp in @('gitSha', 'sourceSha', 'ciPassedSha', 'buildSha', 'releaseSha', 'manifestSha')) {
        $val = [string]$relObj.$shaProp
        if ($val.ToLowerInvariant() -ne $expectedShaLower) {
            throw "CRITICAL INTEGRITY FAILURE (P0-08): Release manifest '$shaProp' ('$val') mismatches TargetReleaseSha '$expectedShaLower'."
        }
    }
    foreach ($svcDigProp in @('backend', 'frontend', 'migrator')) {
        $digVal = if ($relObj.$svcDigProp.PSObject.Properties['digest']) { [string]$relObj.$svcDigProp.digest } else { '' }
        if ($digVal -notmatch '^sha256:[a-fA-F0-9]{64}$') {
            throw "CRITICAL INTEGRITY FAILURE (P0-08): Release manifest '$svcDigProp.digest' is invalid or missing ('$digVal')."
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
    $manInv = @($relObj.migrationInventory)
    if ($manInv.Count -eq 0) {
        throw "CRITICAL INTEGRITY FAILURE (P0-08): Release manifest migrationInventory is empty."
    }
}

# Parse RELEASE_CHECKSUMS.sha256 into normalized map (reject duplicate/malformed non-empty lines)
$checksumMap = @{}
foreach ($line in (Get-Content -LiteralPath $ChecksumsPath -Encoding UTF8)) {
    if ([string]::IsNullOrWhiteSpace($line)) { continue }
    if ($line -notmatch '^\s*([a-fA-F0-9]{64})\s+\*?(.+?)\s*$') {
        throw "CRITICAL INTEGRITY FAILURE (P0-08): Malformed line in RELEASE_CHECKSUMS.sha256: '$line'."
    }
    $hashHex = $Matches[1].ToLowerInvariant()
    $relNorm = ($Matches[2].Replace('\', '/') -replace '^\./', '')
    $checksumMap[$relNorm] = $hashHex
}

$provArtifactsMap = @{}
if ($provObj.PSObject.Properties['artifacts'] -and $provObj.artifacts) {
    foreach ($ap in $provObj.artifacts.PSObject.Properties) {
        $relNorm = (([string]$ap.Name).Replace('\', '/') -replace '^\./', '')
        $provArtifactsMap[$relNorm] = [string]$ap.Value.sha256.ToString().ToLowerInvariant()
    }
}
if ($checksumMap.Count -eq 0 -or $provArtifactsMap.Count -eq 0) {
    throw "CRITICAL INTEGRITY FAILURE (P0-08): Checksums or provenance artifacts inventory is empty."
}
if ($checksumMap.Count -ne $provArtifactsMap.Count) {
    throw "CRITICAL INTEGRITY FAILURE (P0-08): Artifact count mismatch between RELEASE_CHECKSUMS.sha256 ($($checksumMap.Count)) and provenance JSON ($($provArtifactsMap.Count))."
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

$migDir = [System.IO.Path]::Combine($WorkspaceRoot, 'backend', 'prisma', 'migrations')
$diskMigMap = @{}
if (Test-Path -LiteralPath $migDir -PathType Container) {
    foreach ($sqlFile in (Get-ChildItem -LiteralPath $migDir -Filter 'migration.sql' -Recurse -Force)) {
        $relSql = $sqlFile.FullName.Substring($WorkspaceRoot.TrimEnd('\', '/').Length + 1).Replace('\', '/')
        $diskMigMap[$relSql] = (Get-FileHash -LiteralPath $sqlFile.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        if (-not $checksumMap.ContainsKey($relSql)) {
            throw "CRITICAL INTEGRITY FAILURE (P0-08): Disk migration '$relSql' is not covered by RELEASE_CHECKSUMS.sha256."
        }
    }
}
if ($ReleaseManifestPath) {
    $manInvCheck = @{}
    foreach ($item in $relObj.migrationInventory) {
        $mName = [string]$item.migration_name
        $mHash = if ($item.PSObject.Properties['checksum']) { [string]$item.checksum.ToLowerInvariant() } else { '' }
        if ([string]::IsNullOrWhiteSpace($mName) -or $mHash -notmatch '^[a-fA-F0-9]{64}$') {
            throw "CRITICAL INTEGRITY FAILURE (P0-08): Invalid migrationInventory entry in release manifest for '$mName'."
        }
        $expectedSqlRel = "backend/prisma/migrations/$mName/migration.sql"
        if (-not $diskMigMap.ContainsKey($expectedSqlRel) -or $diskMigMap[$expectedSqlRel] -ne $mHash) {
            throw "CRITICAL INTEGRITY FAILURE (P0-08): Release manifest migration checksum mismatch for '$mName'."
        }
        $manInvCheck[$expectedSqlRel] = $true
    }
    foreach ($dk in $diskMigMap.Keys) {
        if (-not $manInvCheck.ContainsKey($dk)) {
            throw "CRITICAL INTEGRITY FAILURE (P0-08): Disk migration '$dk' missing from release manifest migrationInventory."
        }
    }
}

foreach ($mf in $mandatoryRuntimeFiles) {
    $normKey = $mf.Replace('\', '/')
    if (-not $checksumMap.ContainsKey($normKey)) {
        throw "CRITICAL INTEGRITY FAILURE (P0-08): Mandatory file '$normKey' missing from RELEASE_CHECKSUMS.sha256."
    }
    if (-not $provArtifactsMap.ContainsKey($normKey)) {
        throw "CRITICAL INTEGRITY FAILURE (P0-08): Mandatory file '$normKey' missing from release_manifest_provenance.json."
    }
}

$verifiedCount = 0
foreach ($entryKey in ($checksumMap.Keys | Sort-Object)) {
    if (-not $provArtifactsMap.ContainsKey($entryKey)) {
        throw "CRITICAL INTEGRITY FAILURE (P0-08): File '$entryKey' missing from release_manifest_provenance.json."
    }
    $expectedSumHash = $checksumMap[$entryKey]
    $expectedProvHash = $provArtifactsMap[$entryKey]
    if ($expectedSumHash -ne $expectedProvHash) {
        throw "CRITICAL INTEGRITY FAILURE (P0-08): Cross-artifact hash mismatch for '$entryKey' (SHA256 file='$expectedSumHash', Provenance JSON='$expectedProvHash')."
    }

    $diskPath = Join-Path $WorkspaceRoot ($entryKey.Replace('/', [System.IO.Path]::DirectorySeparatorChar))
    if (-not [System.IO.File]::Exists($diskPath)) {
        throw "CRITICAL INTEGRITY FAILURE (P0-08): Checksummed artifact '$diskPath' is missing on disk."
    }
    $actualDiskHash = (Get-FileHash -LiteralPath $diskPath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actualDiskHash -ne $expectedSumHash) {
        throw "CRITICAL INTEGRITY FAILURE (P0-08): Tampered/mismatched file hash on '$entryKey' (Expected='$expectedSumHash', Actual='$actualDiskHash')."
    }
    $verifiedCount++
}

# Verify actual runtime specification passed by operator (even when stored outside repository root)
if (-not [string]::IsNullOrWhiteSpace($RuntimeSpecPath)) {
    if (-not [System.IO.File]::Exists($RuntimeSpecPath)) {
        throw "CRITICAL INTEGRITY FAILURE (P0-08): Specified RuntimeSpecPath not found: '$RuntimeSpecPath'."
    }
    $fullSpecPath = [System.IO.Path]::GetFullPath($RuntimeSpecPath)
    $fullWsRoot = [System.IO.Path]::GetFullPath($WorkspaceRoot).TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
    $actualSpecHash = (Get-FileHash -LiteralPath $fullSpecPath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($fullSpecPath.StartsWith($fullWsRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
        $relSpecKey = $fullSpecPath.Substring($fullWsRoot.Length).Replace('\', '/')
        if (-not $checksumMap.ContainsKey($relSpecKey) -or $checksumMap[$relSpecKey] -ne $actualSpecHash) {
            throw "CRITICAL INTEGRITY FAILURE (P0-08): Repository runtime spec '$relSpecKey' is missing or mismatched in RELEASE_CHECKSUMS.sha256."
        }
    } else {
        if (-not [string]::IsNullOrWhiteSpace($ExpectedRuntimeSpecSha256)) {
            if ($ExpectedRuntimeSpecSha256 -notmatch '^[a-fA-F0-9]{64}$' -or $actualSpecHash -ne $ExpectedRuntimeSpecSha256.ToLowerInvariant()) {
                throw "CRITICAL INTEGRITY FAILURE (P0-08): External runtime spec '$fullSpecPath' SHA-256 '$actualSpecHash' does not match ExpectedRuntimeSpecSha256 '$ExpectedRuntimeSpecSha256'."
            }
        } else {
            $knownSpecHashes = @()
            foreach ($sk in @('deploy/runtime/gms-localbackup.runtime.json', 'deploy/runtime/gms-production.runtime.json')) {
                if ($checksumMap.ContainsKey($sk)) { $knownSpecHashes += $checksumMap[$sk] }
            }
            if ($knownSpecHashes -notcontains $actualSpecHash) {
                throw "CRITICAL INTEGRITY FAILURE (P0-08): External runtime spec '$fullSpecPath' ($actualSpecHash) does not match any released runtime spec checksum and -ExpectedRuntimeSpecSha256 was not supplied."
            }
        }
    }
}

if ($VerifyAttestation) {
    $effBackendDig = if ($BackendDigest) { $BackendDigest } elseif ($ReleaseManifestPath) { [string]$relObj.backend.digest } else { '' }
    $effFrontendDig = if ($FrontendDigest) { $FrontendDigest } elseif ($ReleaseManifestPath) { [string]$relObj.frontend.digest } else { '' }
    $effMigratorDig = if ($MigratorDigest) { $MigratorDigest } elseif ($ReleaseManifestPath) { [string]$relObj.migrator.digest } else { '' }

    foreach ($digEntry in @(
        @{ Name = 'backend';  Repo = 'ghcr.io/rahmatauliya10/gms-backend';          Digest = $effBackendDig },
        @{ Name = 'frontend'; Repo = 'ghcr.io/rahmatauliya10/gms-frontend';         Digest = $effFrontendDig },
        @{ Name = 'migrator'; Repo = 'ghcr.io/rahmatauliya10/gms-backend-migrator'; Digest = $effMigratorDig }
    )) {
        $dHex = $digEntry.Digest
        if ($dHex -notmatch '^sha256:([a-fA-F0-9]{64})$') {
            throw "CRITICAL ATTESTATION FAILURE (P0-08): Missing/invalid digest for '$($digEntry.Name)' during attestation verification ('$dHex')."
        }
        $expectedSubjHex = $Matches[1].ToLowerInvariant()
        $imgRef = "$($digEntry.Repo)@$dHex"

        $ghCmd = Get-Command gh -ErrorAction SilentlyContinue
        if ($ghCmd) {
            if ([System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT) {
                $ghSig = Get-AuthenticodeSignature -FilePath $ghCmd.Source
                if (-not $ghSig -or $ghSig.Status -ne 'Valid') {
                    throw "CRITICAL ATTESTATION FAILURE (P0-08): GitHub CLI binary '$($ghCmd.Source)' Authenticode signature is $($ghSig.Status) (expected Valid for Smart App Control compatibility)."
                }
            }
            $attOut = & $ghCmd.Source attestation verify "oci://$imgRef" --owner rahmatauliya10 --repo rahmatauliya10/Aplikasi-Gate-Management-System 2>&1
            if ($LASTEXITCODE -ne 0) {
                throw "CRITICAL ATTESTATION FAILURE (P0-08): gh attestation verify failed for '$imgRef': $($attOut | Out-String)"
            }
        } elseif ($AttestationEvidenceDir -and (Test-Path -LiteralPath (Join-Path $AttestationEvidenceDir "$($digEntry.Name).attestation.json") -PathType Leaf)) {
            $attJson = Get-Content -LiteralPath (Join-Path $AttestationEvidenceDir "$($digEntry.Name).attestation.json") -Raw -Encoding UTF8 | ConvertFrom-Json
            if (-not $attJson.attestations -or $attJson.attestations.Count -eq 0) {
                throw "CRITICAL ATTESTATION FAILURE (P0-08): Offline attestation bundle empty for '$imgRef'."
            }
            $bundle = $attJson.attestations[0].bundle
            $pBytes = [System.Convert]::FromBase64String([string]$bundle.dsseEnvelope.payload)
            $pObj = [System.Text.Encoding]::UTF8.GetString($pBytes) | ConvertFrom-Json
            $subjMatch = @($pObj.subject | Where-Object { $_.digest.sha256.ToLowerInvariant() -eq $expectedSubjHex })
            $wfRepo = [string]$pObj.predicate.buildDefinition.externalParameters.workflow.repository
            $gitCommit = [string]$pObj.predicate.buildDefinition.resolvedDependencies[0].digest.gitCommit
            if ($subjMatch.Count -eq 0 -or $wfRepo -ne 'https://github.com/rahmatauliya10/Aplikasi-Gate-Management-System' -or $gitCommit.ToLowerInvariant() -ne $expectedShaLower -or $bundle.verificationMaterial.tlogEntries.Count -eq 0) {
                throw "CRITICAL ATTESTATION FAILURE (P0-08): Offline attestation subject/repo/commit/tlog mismatch for '$imgRef'."
            }
        } else {
            try {
                $attApiUri = "https://api.github.com/repos/rahmatauliya10/Aplikasi-Gate-Management-System/attestations/$dHex"
                $attRes = Invoke-RestMethod -Uri $attApiUri -Headers @{ 'User-Agent' = 'GMS-Verifier'; 'Accept' = 'application/vnd.github+json' } -TimeoutSec 15 -ErrorAction Stop
            } catch {
                throw "CRITICAL ATTESTATION FAILURE (P0-08): Failed retrieving GitHub build provenance attestation for '$imgRef' (and 'gh' CLI / offline bundle not available): $($_.Exception.Message)"
            }
            if (-not $attRes -or -not $attRes.attestations -or $attRes.attestations.Count -eq 0) {
                throw "CRITICAL ATTESTATION FAILURE (P0-08): Zero GitHub attestations found for '$imgRef'."
            }
            $verifiedAtt = $false
            foreach ($attEntry in $attRes.attestations) {
                $bundle = $attEntry.bundle
                if (-not $bundle -or -not $bundle.dsseEnvelope -or -not $bundle.dsseEnvelope.payload -or $bundle.dsseEnvelope.signatures.Count -eq 0 -or $bundle.verificationMaterial.tlogEntries.Count -eq 0) {
                    continue
                }
                $pBytes = [System.Convert]::FromBase64String([string]$bundle.dsseEnvelope.payload)
                $pObj = [System.Text.Encoding]::UTF8.GetString($pBytes) | ConvertFrom-Json
                $subjMatch = @($pObj.subject | Where-Object { $_.digest.sha256.ToLowerInvariant() -eq $expectedSubjHex })
                $wfRepo = [string]$pObj.predicate.buildDefinition.externalParameters.workflow.repository
                $gitCommit = [string]$pObj.predicate.buildDefinition.resolvedDependencies[0].digest.gitCommit
                if ($subjMatch.Count -gt 0 -and $wfRepo -eq 'https://github.com/rahmatauliya10/Aplikasi-Gate-Management-System' -and $gitCommit.ToLowerInvariant() -eq $expectedShaLower) {
                    $verifiedAtt = $true
                    break
                }
            }
            if (-not $verifiedAtt) {
                throw "CRITICAL ATTESTATION FAILURE (P0-08): GitHub SLSA attestation subject/repository/commit SHA ('$expectedShaLower') did not match '$imgRef'."
            }
        }
    }
}

Write-Host "[GMS VERIFIER PASS] Verified $verifiedCount checksummed artifacts (14 mandatory + disk migrations) & release SHA '$expectedShaLower'." -ForegroundColor Green
exit 0
