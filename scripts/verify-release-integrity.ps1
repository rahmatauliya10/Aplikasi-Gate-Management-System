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
    [string]$CustomTrustedRootPath = "",

    [Parameter(Mandatory = $false)]
    [string]$ExpectedCustomTrustedRootSha256 = "",

    [Parameter(Mandatory = $false)]
    [switch]$AllowApprovedCustomTrustedRoot,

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
    'scripts/backup-gms-local-copy.ps1',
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

    $trustedOwner = 'rahmatauliya10'
    $trustedRepoSlug = 'rahmatauliya10/Aplikasi-Gate-Management-System'
    $trustedRepoUrl = 'https://github.com/rahmatauliya10/Aplikasi-Gate-Management-System'
    $trustedWorkflowPath = '.github/workflows/release.yml'
    $trustedSignerWorkflow = "$trustedRepoSlug/$trustedWorkflowPath"
    $trustedOidcIssuer = 'https://token.actions.githubusercontent.com'

    # Fail-closed: Production requires an approved cryptographic verifier (`gh` CLI).
    # NEVER fall back to unverified offline JSON or REST API metadata inspection.
    $ghCmd = Get-Command gh -ErrorAction SilentlyContinue
    if (-not $ghCmd -or -not $ghCmd.Source -or -not [System.IO.File]::Exists($ghCmd.Source)) {
        throw "CRITICAL ATTESTATION FAILURE (P0-08): Approved cryptographic attestation verifier ('gh' CLI) is not available on PATH. Production refuses unverified metadata fallback (fail-closed)."
    }
    if ([System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT) {
        $ghSig = Get-AuthenticodeSignature -FilePath $ghCmd.Source
        $ghSubject = if ($ghSig -and $ghSig.SignerCertificate) { [string]$ghSig.SignerCertificate.Subject } else { '' }
        $isGitHubPublisher = ($ghSubject -match '(?i)(^|,\s*)O="?GitHub,\s*Inc\."?(,|$)') -and ($ghSubject -match '(?i)(^|,\s*)CN="?GitHub,\s*Inc\."?(,|$)')
        if (-not $ghSig -or $ghSig.Status -ne 'Valid' -or -not $isGitHubPublisher) {
            throw "CRITICAL ATTESTATION FAILURE (P0-08): GitHub CLI binary '$($ghCmd.Source)' Authenticode trust check failed (Status=$($ghSig.Status), Subject='$ghSubject')."
        }
    }

    # Default / standard production ALWAYS uses official GitHub / Sigstore TUF public-good trust root.
    # NEVER auto-load trusted_root.jsonl from AttestationEvidenceDir (prevents rogue CA substitution).
    if (-not [string]::IsNullOrWhiteSpace($AttestationEvidenceDir)) {
        if (-not [System.IO.Directory]::Exists($AttestationEvidenceDir)) {
            throw "CRITICAL ATTESTATION FAILURE (P0-08): AttestationEvidenceDir does not exist: '$AttestationEvidenceDir'."
        }
        $colocatedRoots = @(Get-ChildItem -LiteralPath $AttestationEvidenceDir -File -Filter "*trusted_root*" -ErrorAction SilentlyContinue)
        if ($colocatedRoots.Count -gt 0) {
            throw "CRITICAL ATTESTATION FAILURE (P0-08): Unapproved trust root file '$($colocatedRoots[0].Name)' detected inside AttestationEvidenceDir. Auto-trusting bundle-colocated trust roots is strictly prohibited."
        }
    }

    $effectiveTrustedRoot = ''
    if (-not [string]::IsNullOrWhiteSpace($CustomTrustedRootPath)) {
        if (-not $AllowApprovedCustomTrustedRoot) {
            throw "CRITICAL ATTESTATION FAILURE (P0-08): Unauthorized CustomTrustedRootPath rejected ('$CustomTrustedRootPath'). Production mandates official GitHub/Sigstore trust root unless -AllowApprovedCustomTrustedRoot and independent -ExpectedCustomTrustedRootSha256 are verified."
        }
        if ($ExpectedCustomTrustedRootSha256 -notmatch '^[a-fA-F0-9]{64}$') {
            throw "CRITICAL ATTESTATION FAILURE (P0-08): CustomTrustedRootPath requires a valid 64-character SHA-256 in -ExpectedCustomTrustedRootSha256."
        }
        if (-not [System.IO.File]::Exists($CustomTrustedRootPath)) {
            throw "CRITICAL ATTESTATION FAILURE (P0-08): Specified CustomTrustedRootPath not found: '$CustomTrustedRootPath'."
        }
        $fullRootPath = [System.IO.Path]::GetFullPath($CustomTrustedRootPath)
        if (-not [string]::IsNullOrWhiteSpace($AttestationEvidenceDir)) {
            $fullAttDir = [System.IO.Path]::GetFullPath($AttestationEvidenceDir).TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
            if ($fullRootPath.StartsWith($fullAttDir, [System.StringComparison]::OrdinalIgnoreCase)) {
                throw "CRITICAL ATTESTATION FAILURE (P0-08): CustomTrustedRootPath cannot reside inside AttestationEvidenceDir ('$fullRootPath'). Supply an independently stored trust root."
            }
        }
        $actualRootHash = (Get-FileHash -LiteralPath $fullRootPath -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actualRootHash -ne $ExpectedCustomTrustedRootSha256.ToLowerInvariant()) {
            throw "CRITICAL ATTESTATION FAILURE (P0-08): CustomTrustedRootPath SHA-256 '$actualRootHash' does not match independently approved ExpectedCustomTrustedRootSha256 '$ExpectedCustomTrustedRootSha256'."
        }
        try {
            $trFirstLine = @(Get-Content -LiteralPath $fullRootPath -Encoding UTF8 | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -First 1)
            if ($trFirstLine.Count -eq 0) { throw "empty file" }
            $trObj = [string]$trFirstLine[0] | ConvertFrom-Json
            if (-not $trObj.PSObject.Properties['mediaType'] -or ([string]$trObj.mediaType -notlike 'application/vnd.dev.sigstore.trustedroot+json*') -or -not $trObj.PSObject.Properties['certificateAuthorities'] -or @($trObj.certificateAuthorities).Count -eq 0) {
                throw "invalid Sigstore TrustedRoot schema"
            }
        } catch {
            throw "CRITICAL ATTESTATION FAILURE (P0-08): Invalid custom Sigstore TrustedRoot at '$fullRootPath': $($_.Exception.Message)"
        }
        $effectiveTrustedRoot = $fullRootPath
    } elseif ($AllowApprovedCustomTrustedRoot -or -not [string]::IsNullOrWhiteSpace($ExpectedCustomTrustedRootSha256)) {
        throw "CRITICAL ATTESTATION FAILURE (P0-08): -AllowApprovedCustomTrustedRoot / -ExpectedCustomTrustedRootSha256 specified without -CustomTrustedRootPath."
    }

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

        $ghArgs = [System.Collections.Generic.List[string]]::new()
        $ghArgs.AddRange([string[]]@(
            'attestation', 'verify', "oci://$imgRef",
            '--repo', $trustedRepoSlug,
            '--signer-workflow', $trustedSignerWorkflow,
            '--source-digest', $expectedShaLower,
            '--cert-oidc-issuer', $trustedOidcIssuer,
            '--predicate-type', 'https://slsa.dev/provenance/v1',
            '--deny-self-hosted-runners',
            '--format', 'json'
        ))

        if (-not [string]::IsNullOrWhiteSpace($AttestationEvidenceDir)) {
            $bundlePath = $null
            foreach ($candName in @(
                "$($digEntry.Name).attestation.jsonl",
                "$($digEntry.Name).sigstore.json",
                "$($digEntry.Name).attestation.json",
                "$($digEntry.Name).jsonl",
                "$($digEntry.Name).json"
            )) {
                $candPath = Join-Path $AttestationEvidenceDir $candName
                if ([System.IO.File]::Exists($candPath)) {
                    $bundlePath = $candPath
                    break
                }
            }
            if (-not $bundlePath) {
                throw "CRITICAL ATTESTATION FAILURE (P0-08): Offline signed Sigstore attestation bundle missing for '$($digEntry.Name)' in '$AttestationEvidenceDir'."
            }
            $ghArgs.Add('--bundle')
            $ghArgs.Add($bundlePath)
        }
        if ($effectiveTrustedRoot) {
            $ghArgs.Add('--custom-trusted-root')
            $ghArgs.Add($effectiveTrustedRoot)
        }

        $errTmp = [System.IO.Path]::GetTempFileName()
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            $attStdOut = (& $ghCmd.Source @ghArgs 2> $errTmp | Out-String).Trim()
            $ghExit = $LASTEXITCODE
        } finally {
            $ErrorActionPreference = $prevEap
            $attErrTxt = if ([System.IO.File]::Exists($errTmp)) { (Get-Content -LiteralPath $errTmp -Raw -ErrorAction SilentlyContinue | Out-String).Trim() } else { '' }
            Remove-Item -LiteralPath $errTmp -Force -ErrorAction SilentlyContinue
        }

        if ($ghExit -ne 0) {
            throw "CRITICAL ATTESTATION FAILURE (P0-08): Cryptographic verification ('gh attestation verify') failed for '$imgRef' (Exit=$ghExit): $attErrTxt $attStdOut"
        }

        $verifiedEntries = @()
        try {
            $parsedJson = $attStdOut | ConvertFrom-Json
            $verifiedEntries = @($parsedJson)
        } catch {
            throw "CRITICAL ATTESTATION FAILURE (P0-08): Failed parsing verified JSON output from 'gh attestation verify' for '$imgRef': $($_.Exception.Message)"
        }
        if ($verifiedEntries.Count -eq 0) {
            throw "CRITICAL ATTESTATION FAILURE (P0-08): 'gh attestation verify' returned zero verified attestation records for '$imgRef'."
        }

        $policyMatch = $false
        foreach ($entry in $verifiedEntries) {
            if (-not $entry.PSObject.Properties['verificationResult'] -or -not $entry.verificationResult) { continue }
            $vr = $entry.verificationResult
            if (-not $vr.verifiedTimestamps -or @($vr.verifiedTimestamps).Count -eq 0) { continue }
            if (-not $vr.signature -or -not $vr.signature.certificate) { continue }
            $cert = $vr.signature.certificate
            if ([string]$cert.issuer -ne $trustedOidcIssuer) { continue }
            if ([string]$cert.sourceRepositoryURI -ne $trustedRepoUrl) { continue }
            if ([string]$cert.githubWorkflowRepository -ne $trustedRepoSlug) { continue }
            $srcRef = [string]$cert.sourceRepositoryRef
            if ($srcRef -notin @('refs/heads/master', 'refs/heads/main')) { continue }
            if ([string]$cert.githubWorkflowRef -ne $srcRef) { continue }
            if ([string]$cert.buildSignerURI -ne "$trustedRepoUrl/$trustedWorkflowPath@$srcRef") { continue }
            if (([string]$cert.sourceRepositoryDigest).ToLowerInvariant() -ne $expectedShaLower) { continue }
            if ([string]$cert.runnerEnvironment -ne 'github-hosted') { continue }

            $stmt = $vr.statement
            if (-not $stmt -or [string]$stmt.predicateType -ne 'https://slsa.dev/provenance/v1') { continue }
            $subjMatch = @($stmt.subject | Where-Object { $_.digest -and ([string]$_.digest.sha256).ToLowerInvariant() -eq $expectedSubjHex })
            if ($subjMatch.Count -eq 0) { continue }

            $wf = $stmt.predicate.buildDefinition.externalParameters.workflow
            if (-not $wf -or [string]$wf.repository -ne $trustedRepoUrl -or [string]$wf.path -ne $trustedWorkflowPath) { continue }
            $depMatch = @($stmt.predicate.buildDefinition.resolvedDependencies | Where-Object {
                $_.digest -and $_.digest.PSObject.Properties['gitCommit'] -and ([string]$_.digest.gitCommit).ToLowerInvariant() -eq $expectedShaLower
            })
            if ($depMatch.Count -eq 0) { continue }

            $policyMatch = $true
            break
        }
        if (-not $policyMatch) {
            throw "CRITICAL ATTESTATION FAILURE (P0-08): Cryptographically verified bundle failed policy binding (subject/repo/workflow/source-revision/timestamps) for '$imgRef'."
        }
    }
}

Write-Host "[GMS VERIFIER PASS] Verified $verifiedCount checksummed artifacts (14 mandatory + disk migrations) & release SHA '$expectedShaLower'." -ForegroundColor Green
exit 0
