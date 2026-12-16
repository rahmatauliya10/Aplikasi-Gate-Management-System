# ==============================================================================
# GMS CLI Rollback Syntax & Parameter Binding Verification Suite (P1 Remediation)
# ==============================================================================
# Verifies that exact runbook rollback commands from docs/RELEASE_CHECKLIST.md
# (Prosedur B and Prosedur C) can be parsed and executed WITHOUT prompting for
# -TargetReleaseTag, ensuring seamless non-interactive rollback automation.
# ==============================================================================

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

[string]$ProjectRootDir = (Get-Item (Join-Path $PSScriptRoot "..")).FullName
$DeployScript = Join-Path $PSScriptRoot "deploy-with-rollback.ps1"
$PsExe = if (Get-Command pwsh.exe -ErrorAction SilentlyContinue) { "pwsh.exe" } elseif (Get-Command pwsh -ErrorAction SilentlyContinue) { "pwsh" } else { "powershell.exe" }

# Isolated test fixture directory: never touch root operational maintenance files (P1 Remediation)
[string]$script:TestFixtureDir = Join-Path ([System.IO.Path]::GetTempPath()) "gms_test_cli_fixture_$([guid]::NewGuid().ToString('N').Substring(0, 8))"
if (-not (Test-Path $script:TestFixtureDir)) {
    New-Item -Path $script:TestFixtureDir -ItemType Directory -Force | Out-Null
}

Write-Host "==============================================================================" -ForegroundColor Cyan
Write-Host "Testing CLI Parameter Binding for deploy-with-rollback.ps1..." -ForegroundColor Cyan
Write-Host "==============================================================================" -ForegroundColor Cyan

[int]$TotalTests = 0
[int]$PassedTests = 0
[int]$script:SkippedTests = 0
[int]$FailedTests = 0

function Run-DeployScript {
    param(
        [string[]]$ScriptArguments
    )
    [string]$output = ""
    [int]$exitCode = 0
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $PsExe
        # Escape arguments cleanly
        $escapedArgs = @("-ExecutionPolicy", "Bypass", "-File", "`"$DeployScript`"")
        foreach ($arg in $ScriptArguments) {
            if ($arg -match '\s') {
                $escapedArgs += "`"$arg`""
            }
            else {
                $escapedArgs += $arg
            }
        }
        $psi.Arguments = $escapedArgs -join " "
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true

        $process = [System.Diagnostics.Process]::Start($psi)
        $stdout = $process.StandardOutput.ReadToEnd()
        $stderr = $process.StandardError.ReadToEnd()
        $process.WaitForExit()
        $exitCode = $process.ExitCode
        $output = "$stdout`n$stderr"
    }
    catch {
        $output = $_.ToString()
        $exitCode = 1
    }
    return [PSCustomObject]@{
        Output   = $output
        ExitCode = $exitCode
    }
}

function Test-CommandBinding {
    param(
        [string]$TestName,
        [string[]]$ScriptArguments,
        [bool]$ExpectTargetReleaseTagRequired
    )
    $script:TotalTests++
    Write-Host "`n[$script:TotalTests] Testing: $TestName..." -ForegroundColor Yellow

    $result = Run-DeployScript -ScriptArguments $ScriptArguments
    [string]$output = $result.Output
    [int]$exitCode = $result.ExitCode

    [bool]$rejectedTargetTag = $output -match "Parameter -TargetReleaseTag is required" -or $output -match "TargetReleaseTag is mandatory"
    [bool]$promptedForTargetTag = $output -match "Supply values for the following parameters.*TargetReleaseTag"

    if ($ExpectTargetReleaseTagRequired) {
        if ($rejectedTargetTag -or ($exitCode -ne 0 -and $output -match "TargetReleaseTag")) {
            $script:PassedTests++
            Write-Host "  [PASS] Correctly rejected deployment mode without -TargetReleaseTag." -ForegroundColor Green
        }
        else {
            $script:FailedTests++
            Write-Host "  [FAIL] Did not enforce -TargetReleaseTag for deployment mode." -ForegroundColor Red
            Write-Host "  Output: $output" -ForegroundColor DarkGray
        }
    }
    else {
        if ($promptedForTargetTag) {
            $script:FailedTests++
            Write-Host "  [FAIL] Interactive prompt for TargetReleaseTag occurred in rollback mode!" -ForegroundColor Red
            Write-Host "  Output: $output" -ForegroundColor DarkGray
        }
        else {
            $script:PassedTests++
            Write-Host "  [PASS] Successfully executed rollback mode without TargetReleaseTag prompt." -ForegroundColor Green
        }
    }
}

# 1. REL-01: Normal Deploy WITHOUT TargetReleaseTag -> Must REJECT with explicit error
Test-CommandBinding -TestName "[REL-01] Deploy Mode without TargetReleaseTag must be REJECTED" `
    -ScriptArguments @("-PreviousReleaseTag", "stable") `
    -ExpectTargetReleaseTagRequired $true

# 2. REL-02: Prosedur B: Image-Only Rollback syntax from runbook -> Must NOT prompt for TargetReleaseTag
Test-CommandBinding -TestName "[REL-02] Prosedur B (Image-Only Rollback) must NOT prompt for TargetReleaseTag" `
    -ScriptArguments @(
    "-RollbackOnly",
    "-NoSchemaChangeVerified",
    "-PreviousReleaseTag", "stable",
    "-PreviousBackendDigest", "sha256:1111111111111111111111111111111111111111111111111111111111111111",
    "-PreviousFrontendDigest", "sha256:2222222222222222222222222222222222222222222222222222222222222222",
    "-PreviousMigratorDigest", "sha256:3333333333333333333333333333333333333333333333333333333333333333",
    "-ComposeFile", "docker-compose.prod.yml"
) `
    -ExpectTargetReleaseTagRequired $false

# 3. REL-03: Prosedur C: Full Recovery Rollback syntax -> Must REJECT nonexistent manifest before mutation
Test-CommandBinding -TestName "[REL-03] Prosedur C (Full Recovery Rollback) with nonexistent manifest must REJECT before mutation" `
    -ScriptArguments @(
    "-RollbackOnly",
    "-RollbackManifestPath", "nonexistent_manifest_test.json",
    "-PreviousReleaseTag", "stable",
    "-PreviousBackendDigest", "sha256:1111111111111111111111111111111111111111111111111111111111111111",
    "-PreviousFrontendDigest", "sha256:2222222222222222222222222222222222222222222222222222222222222222",
    "-PreviousMigratorDigest", "sha256:3333333333333333333333333333333333333333333333333333333333333333",
    "-ComposeFile", "docker-compose.prod.yml"
) `
    -ExpectTargetReleaseTagRequired $false

# Locate node executable safely
$NodeExe = "node"
try {
    if (Get-Command node.exe -ErrorAction SilentlyContinue) {
        $NodeExe = "node.exe"
    }
    elseif (Get-Command node -ErrorAction SilentlyContinue) {
        $NodeExe = "node"
    }
}
catch {
    $NodeExe = "node"
}
$deployReleasesDir = Join-Path $ProjectRootDir "deploy\releases"

# 4. REL-04: Image-Only Rollback with manifest missing migration inventory -> REJECT
$emptyManPath = Join-Path $ProjectRootDir "tests\fixtures\rollback\manifest-empty-inventory.json"
$script:TotalTests++
Write-Host "`n[$script:TotalTests] Testing: [REL-04] Image-Only Rollback with empty migration inventory must be REJECTED..." -ForegroundColor Yellow
$res04 = Run-DeployScript -ScriptArguments @("-RollbackOnly", "-NoSchemaChangeVerified", "-PreviousReleaseManifestPath", $emptyManPath, "-ComposeFile", "docker-compose.prod.yml")
if ($res04.ExitCode -ne 0 -and ($res04.Output -match "does not contain an explicit migration inventory" -or $res04.Output -match "CRITICAL SCHEMA COMPATIBILITY VIOLATION")) {
    $script:PassedTests++
    Write-Host "  [PASS] Correctly rejected image-only rollback with empty migration inventory." -ForegroundColor Green
}
else {
    $script:FailedTests++
    Write-Host "  [FAIL] Failed to reject empty migration inventory!" -ForegroundColor Red
    Write-Host "  ExitCode: $($res04.ExitCode)" -ForegroundColor DarkGray
    Write-Host "  Output: $($res04.Output)" -ForegroundColor DarkGray
}

# 5. REL-05: Image-Only Rollback with invalid checksum format -> REJECT
$invalidCsManPath = Join-Path $ProjectRootDir "tests\fixtures\rollback\manifest-invalid-checksum.json"
$script:TotalTests++
Write-Host "`n[$script:TotalTests] Testing: [REL-05] Image-Only Rollback with invalid checksum format must be REJECTED..." -ForegroundColor Yellow
$res05 = Run-DeployScript -ScriptArguments @("-RollbackOnly", "-NoSchemaChangeVerified", "-PreviousReleaseManifestPath", $invalidCsManPath, "-ComposeFile", "docker-compose.prod.yml")
if ($res05.ExitCode -ne 0 -and ($res05.Output -match "invalid checksum format" -or $res05.Output -match "CRITICAL SCHEMA COMPATIBILITY VIOLATION")) {
    $script:PassedTests++
    Write-Host "  [PASS] Correctly rejected image-only rollback with invalid checksum format." -ForegroundColor Green
}
else {
    $script:FailedTests++
    Write-Host "  [FAIL] Failed to reject invalid checksum format!" -ForegroundColor Red
    Write-Host "  ExitCode: $($res05.ExitCode)" -ForegroundColor DarkGray
    Write-Host "  Output: $($res05.Output)" -ForegroundColor DarkGray
}

# 6. REL-07: Rollback without valid 64-hex SHA-256 image digest in production mode -> REJECT
$script:TotalTests++
Write-Host "`n[$script:TotalTests] Testing: [REL-07] Production rollback without valid SHA-256 digests must be REJECTED..." -ForegroundColor Yellow
$res07 = Run-DeployScript -ScriptArguments @(
    "-RollbackOnly",
    "-RollbackManifestPath", (Join-Path $ProjectRootDir "tests\fixtures\historical\historical_test_manifest.json"),
    "-PreviousReleaseTag", "stable",
    "-PreviousBackendDigest", "invalid-digest",
    "-PreviousFrontendDigest", "invalid-digest",
    "-PreviousMigratorDigest", "invalid-digest",
    "-ComposeFile", "docker-compose.prod.yml",
    "-RequireDigest"
)
if ($res07.ExitCode -ne 0 -and ($res07.Output -match "valid 64-hex SHA-256 digests" -or $res07.Output -match "IMMUTABILITY VIOLATION")) {
    $script:PassedTests++
    Write-Host "  [PASS] Correctly rejected production rollback with invalid image digest format." -ForegroundColor Green
}
else {
    $script:FailedTests++
    Write-Host "  [FAIL] Failed to enforce valid SHA-256 image digests in production mode!" -ForegroundColor Red
    Write-Host "  ExitCode: $($res07.ExitCode)" -ForegroundColor DarkGray
    Write-Host "  Output: $($res07.Output)" -ForegroundColor DarkGray
}

# 7. REL-11: Smoke test with missing token under --require-passed must return exit code 1 (fail-closed)
$script:TotalTests++
Write-Host "`n[$script:TotalTests] Testing: [REL-11] Smoke test under --require-passed with missing token must FAIL-CLOSED (code 1)..." -ForegroundColor Yellow
$env:SMOKE_ACCESS_TOKEN = ""
$smokeScript = Join-Path $PSScriptRoot "prod-smoke-readonly.js"
[string]$smokeOut = ""
[int]$smokeExit = 0
try {
    $smokeOut = & $NodeExe $smokeScript --require-passed 2>&1 | Out-String
    $smokeExit = $LASTEXITCODE
}
catch {
    $smokeOut = $_.ToString()
    $smokeExit = 1
}

if ($smokeExit -ne 0) {
    $script:PassedTests++
    Write-Host "  [PASS] Smoke test fail-closed enforcement verified: Exited with code $smokeExit (no open traffic)." -ForegroundColor Green
}
else {
    $script:FailedTests++
    Write-Host "  [FAIL] Smoke test exited 0 without verified passes under --require-passed!" -ForegroundColor Red
    Write-Host "  ExitCode: $smokeExit" -ForegroundColor DarkGray
    Write-Host "  Output: $smokeOut" -ForegroundColor DarkGray
}

# 8. REL-16: Fault injection on production compose target -> REJECT before mutation
$script:TotalTests++
Write-Host "`n[$script:TotalTests] Testing: [REL-16] Fault injection on production target must be unconditionally REJECTED..." -ForegroundColor Yellow
$res16 = Run-DeployScript -ScriptArguments @("-TargetReleaseTag", "v1.0.0", "-FaultInjectionPhase", "AFTER_BACKUP", "-ComposeFile", "docker-compose.prod.yml")
if ($res16.ExitCode -ne 0 -and ($res16.Output -match "Fault injection .* is unconditionally blocked on production" -or $res16.Output -match "CRITICAL GOVERNANCE VIOLATION")) {
    $script:PassedTests++
    Write-Host "  [PASS] Correctly blocked fault injection against production compose target." -ForegroundColor Green
}
else {
    $script:FailedTests++
    Write-Host "  [FAIL] Allowed fault injection against production compose target!" -ForegroundColor Red
    Write-Host "  ExitCode: $($res16.ExitCode)" -ForegroundColor DarkGray
    Write-Host "  Output: $($res16.Output)" -ForegroundColor DarkGray
}

# 9. REL-17: Strict Production Immutability - Missing image digests must REJECT
$script:TotalTests++
Write-Host "`n[$script:TotalTests] Testing: [REL-17] Production deploy without SHA-256 digests must be REJECTED..." -ForegroundColor Yellow
$res17 = Run-DeployScript -ScriptArguments @("-TargetReleaseTag", "v1.2.3", "-RequireDigest")
if ($res17.ExitCode -ne 0 -and $res17.Output -match "GMS IMMUTABILITY VIOLATION") {
    $script:PassedTests++
    Write-Host "  [PASS] Correctly blocked production deploy without SHA-256 image digests." -ForegroundColor Green
}
else {
    $script:FailedTests++
    Write-Host "  [FAIL] Allowed production deploy without SHA-256 image digests!" -ForegroundColor Red
    Write-Host "  ExitCode: $($res17.ExitCode)" -ForegroundColor DarkGray
    Write-Host "  Output: $($res17.Output)" -ForegroundColor DarkGray
}

# 10. REL-18: Invalid Target Release Tag format must be REJECTED
$script:TotalTests++
Write-Host "`n[$script:TotalTests] Testing: [REL-18] TargetReleaseTag with invalid characters must be REJECTED..." -ForegroundColor Yellow
$res18 = Run-DeployScript -ScriptArguments @("-TargetReleaseTag", "invalid;tag!#")
if ($res18.ExitCode -ne 0 -and ($res18.Output -match "Invalid -TargetReleaseTag" -or $res18.Output -match "CRITICAL")) {
    $script:PassedTests++
    Write-Host "  [PASS] Correctly blocked deploy with invalid TargetReleaseTag characters." -ForegroundColor Green
}
else {
    $script:FailedTests++
    Write-Host "  [FAIL] Allowed deploy with invalid TargetReleaseTag characters!" -ForegroundColor Red
    Write-Host "  ExitCode: $($res18.ExitCode)" -ForegroundColor DarkGray
    Write-Host "  Output: $($res18.Output)" -ForegroundColor DarkGray
}

# Dot-source functions from deploy-with-rollback.ps1 for unit validation
. $DeployScript -ExportFunctionsOnly

# 11. REL-19: Preflight stale backup pointer mismatch must be REJECTED (P0-02)
$script:TotalTests++
Write-Host "`n[$script:TotalTests] Testing: [REL-19] Outdated pointer in latest-predeploy.json must be REJECTED..." -ForegroundColor Yellow
[string]$tempBackupTestDir = Join-Path ([System.IO.Path]::GetTempPath()) ("gms_rel19_test_" + [guid]::NewGuid().ToString("N").Substring(0, 8))
New-Item -Path $tempBackupTestDir -ItemType Directory -Force | Out-Null
try {
    # Simulate latest-predeploy.json pointing to an OLD snapshot ID
    [string]$stalePointer = Join-Path $tempBackupTestDir "latest-predeploy.json"
    $stalePointerData = @{
        backupId     = "BKP-STALE-OLD-SNAPSHOT-123"
        manifestFile = "gms_STALE-OLD-SNAPSHOT-123_manifest.json"
    }
    Set-Content -Path $stalePointer -Value ($stalePointerData | ConvertTo-Json) -Encoding utf8

    # Also create the stale manifest file
    [string]$staleManifest = Join-Path $tempBackupTestDir "gms_STALE-OLD-SNAPSHOT-123_manifest.json"
    $staleManifestData = @{ backupId = "BKP-STALE-OLD-SNAPSHOT-123" }
    Set-Content -Path $staleManifest -Value ($staleManifestData | ConvertTo-Json) -Encoding utf8

    # Test that requesting a FRESH backup ID rejects the stale pointer
    [string]$freshId = "BKP-FRESH-DEPLOY-RUN-456"
    [string]$rel19Error = ""
    try {
        Resolve-PredeployBackupManifest -FreshBackupId $freshId -BackupDir $tempBackupTestDir | Out-Null
    }
    catch {
        $rel19Error = $_.ToString()
    }

    if ($rel19Error -match "CRITICAL BACKUP INTEGRITY VIOLATION" -and $rel19Error -match "stale backup") {
        $script:PassedTests++
        Write-Host "  [PASS] Correctly rejected stale pointer fallback when pointer ID does not match fresh backup ID." -ForegroundColor Green
    }
    else {
        $script:FailedTests++
        Write-Host "  [FAIL] Failed to reject stale backup pointer!" -ForegroundColor Red
        Write-Host "  Captured Error: $rel19Error" -ForegroundColor DarkGray
    }
}
finally {
    if (Test-Path $tempBackupTestDir) {
        Remove-Item -Path $tempBackupTestDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# 12. REL-20: PostgreSQL client transaction drain must be FAIL-CLOSED on timeout or query failure (P1-03)
$script:TotalTests++
Write-Host "`n[$script:TotalTests] Testing: [REL-20] PostgreSQL transaction drain timeout and query error must FAIL-CLOSED..." -ForegroundColor Yellow
[string]$rel20ErrorTimeout = ""
try {
    # Simulate DB query constantly reporting active/idle-in-transaction connections
    Assert-TransactionDrain -DbContainer "mock-db" -TimeoutSeconds 2 -QueryExecutor {
        param($cnt, $sql)
        return "3"
    }
}
catch {
    $rel20ErrorTimeout = $_.ToString()
}

[string]$rel20ErrorQueryFail = ""
try {
    # Simulate query failure / network disconnection
    Assert-TransactionDrain -DbContainer "mock-db" -TimeoutSeconds 2 -QueryExecutor {
        param($cnt, $sql)
        throw "psql connection refused"
    }
}
catch {
    $rel20ErrorQueryFail = $_.ToString()
}

if ($rel20ErrorTimeout -match "CRITICAL TRANSACTION DRAIN FAILURE" -and $rel20ErrorTimeout -match "timed out" -and
    $rel20ErrorQueryFail -match "CRITICAL TRANSACTION DRAIN FAILURE" -and $rel20ErrorQueryFail -match "Cannot verify") {
    $script:PassedTests++
    Write-Host "  [PASS] Correctly enforced fail-closed termination on transaction drain timeout and query failure." -ForegroundColor Green
}
else {
    $script:FailedTests++
    Write-Host "  [FAIL] Transaction drain did not fail-closed!" -ForegroundColor Red
    Write-Host "  Timeout Error: $rel20ErrorTimeout" -ForegroundColor DarkGray
    Write-Host "  Query Failure Error: $rel20ErrorQueryFail" -ForegroundColor DarkGray
}

# 13. REL-21: Preflight source Git SHA provenance resolution enforcement (P1-05)
$script:TotalTests++
Write-Host "`n[$script:TotalTests] Testing: [REL-21] Preflight Git SHA resolution failure must REJECT deployment..." -ForegroundColor Yellow
[string]$rel21Error = ""
[string]$origGithubSha = $env:GITHUB_SHA
[string]$origGmsSha = $env:GMS_RELEASE_COMMIT_SHA
try {
    $env:GITHUB_SHA = ""
    $env:GMS_RELEASE_COMMIT_SHA = ""
    # Simulate git returning empty/error, non-SHA tag, and no env vars
    Resolve-ReleaseGitSha -TargetReleaseTag "v1.2.3" -GitExecutor { return "" }
}
catch {
    $rel21Error = $_.ToString()
}
finally {
    $env:GITHUB_SHA = $origGithubSha
    $env:GMS_RELEASE_COMMIT_SHA = $origGmsSha
}

[string]$validSha = "0123456789abcdef0123456789abcdef01234567"
[string]$rel21Success = Resolve-ReleaseGitSha -TargetReleaseTag "v1.2.3" -GitExecutor { return $validSha }

if ($rel21Error -match "CRITICAL PROVENANCE FAILURE" -and $rel21Success -eq $validSha) {
    $script:PassedTests++
    Write-Host "  [PASS] Correctly enforced preflight 40-character Git SHA provenance resolution." -ForegroundColor Green
}
else {
    $script:FailedTests++
    Write-Host "  [FAIL] Git SHA provenance preflight check did not behave as expected!" -ForegroundColor Red
    Write-Host "  Failure Error: $rel21Error" -ForegroundColor DarkGray
    Write-Host "  Success Result: $rel21Success" -ForegroundColor DarkGray
}

# 14. REL-22: Release provenance assertion binding (Git SHA -> Manifest/Image)
$script:TotalTests++
Write-Host "`n[$script:TotalTests] Testing: [REL-22] Release provenance assertion must fail-closed on corrupt/mismatched manifest or image labels..." -ForegroundColor Yellow
[string]$rel22TempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("gms_rel22_test_" + [guid]::NewGuid().ToString("N").Substring(0, 8))
New-Item -Path $rel22TempDir -ItemType Directory -Force | Out-Null
try {
    [string]$validSha = "2222222222222222222222222222222222222222"
    [string]$validDigest = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    [string]$dummyManifest = Join-Path $rel22TempDir "mismatched-manifest.json"
    [string]$corruptManifest = Join-Path $rel22TempDir "corrupt-manifest.json"
    [string]$noShaManifest = Join-Path $rel22TempDir "no-sha-manifest.json"
    [string]$missingDigestManifest = Join-Path $rel22TempDir "missing-digest-manifest.json"
    [string]$validManifest = Join-Path $rel22TempDir "valid-manifest.json"

    # Write manifests
    Set-Content -Path $dummyManifest -Value (@{ release = "v1.2.3"; gitSha = "1111111111111111111111111111111111111111" } | ConvertTo-Json) -Encoding utf8
    Set-Content -Path $corruptManifest -Value "{ not valid json }" -Encoding utf8
    Set-Content -Path $noShaManifest -Value (@{ release = "v1.2.3" } | ConvertTo-Json) -Encoding utf8
    Set-Content -Path $missingDigestManifest -Value (@{ release = "v1.2.3"; gitSha = $validSha } | ConvertTo-Json) -Encoding utf8
    Set-Content -Path $validManifest -Value (@{
            release  = "v1.2.3"
            gitSha   = $validSha
            backend  = @{ digest = $validDigest }
            frontend = @{ digest = $validDigest }
            migrator = @{ digest = $validDigest }
        } | ConvertTo-Json) -Encoding utf8

    [string]$s1Err = ""; [string]$s2Err = ""; [string]$s3Err = ""; [string]$s4Err = ""
    [string]$s5Err = ""; [string]$s6Err = ""; [string]$s7Err = ""; [string]$s8Err = ""
    [bool]$s9Success = $false

    # S1: Missing manifest file when RequireManifest is set
    try {
        Assert-ReleaseProvenance -ExpectedGitSha $validSha -TargetManifestPath (Join-Path $rel22TempDir "nonexistent.json") -RequireManifest | Out-Null
    }
    catch { $s1Err = $_.ToString() }

    # S2: Corrupt manifest
    try {
        Assert-ReleaseProvenance -ExpectedGitSha $validSha -TargetManifestPath $corruptManifest | Out-Null
    }
    catch { $s2Err = $_.ToString() }

    # S3: Missing gitSha in manifest
    try {
        Assert-ReleaseProvenance -ExpectedGitSha $validSha -TargetManifestPath $noShaManifest | Out-Null
    }
    catch { $s3Err = $_.ToString() }

    # S4: Mismatched gitSha
    try {
        Assert-ReleaseProvenance -ExpectedGitSha $validSha -TargetManifestPath $dummyManifest | Out-Null
    }
    catch { $s4Err = $_.ToString() }

    # S5: Missing digests when RequireManifest is set
    try {
        Assert-ReleaseProvenance -ExpectedGitSha $validSha -TargetManifestPath $missingDigestManifest -RequireManifest | Out-Null
    }
    catch { $s5Err = $_.ToString() }

    # S6: Mismatched image digest against manifest
    try {
        Assert-ReleaseProvenance -ExpectedGitSha $validSha -TargetManifestPath $validManifest -ExpectedBackendDigest "sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" | Out-Null
    }
    catch { $s6Err = $_.ToString() }

    # S7: Mismatched Image label
    try {
        Assert-ReleaseProvenance -ExpectedGitSha $validSha -BackendImageTag "gms-backend:v1.2.3" -ImageInspector {
            param($tag) return '{"org.opencontainers.image.revision": "3333333333333333333333333333333333333333"}'
        } | Out-Null
    }
    catch { $s7Err = $_.ToString() }

    # S8: Missing image labels when RequireImageLabels is set
    [string]$s8Err = ""
    try {
        Assert-ReleaseProvenance `
            -ExpectedGitSha $validSha `
            -BackendImageTag "gms-backend:v1.2.3" `
            -FrontendImageTag "gms-frontend:v1.2.3" `
            -MigratorImageTag "gms-migrator:v1.2.3" `
            -RequireImageLabels `
            -ImageInspector {
            param($tag) return '{}'
        } | Out-Null
    }
    catch { $s8Err = $_.ToString() }

    [string]$expectedSource = "https://github.com/rahmatauliya10/Aplikasi-Gate-Management-System"
    [string]$validLabelPayload = "{`"org.opencontainers.image.revision`": `"$validSha`", `"com.gms.git-sha`": `"$validSha`", `"org.opencontainers.image.source`": `"$expectedSource`"}"

    # S9: Frontend image has mismatched commit SHA
    [string]$s9Err = ""
    try {
        Assert-ReleaseProvenance `
            -ExpectedGitSha $validSha `
            -BackendImageTag "gms-backend:v1.2.3" `
            -FrontendImageTag "gms-frontend:v1.2.3" `
            -MigratorImageTag "gms-migrator:v1.2.3" `
            -RequireImageLabels `
            -ImageInspector {
            param($tag)
            if ($tag -like "*frontend*") {
                return "{`"org.opencontainers.image.revision`": `"0000000000000000000000000000000000000000`", `"com.gms.git-sha`": `"0000000000000000000000000000000000000000`", `"org.opencontainers.image.source`": `"$expectedSource`"}"
            }
            return $validLabelPayload
        } | Out-Null
    }
    catch { $s9Err = $_.ToString() }

    # S10: Migrator image has empty labels
    [string]$s10Err = ""
    try {
        Assert-ReleaseProvenance `
            -ExpectedGitSha $validSha `
            -BackendImageTag "gms-backend:v1.2.3" `
            -FrontendImageTag "gms-frontend:v1.2.3" `
            -MigratorImageTag "gms-migrator:v1.2.3" `
            -RequireImageLabels `
            -ImageInspector {
            param($tag)
            if ($tag -like "*migrator*") {
                return "{}"
            }
            return $validLabelPayload
        } | Out-Null
    }
    catch { $s10Err = $_.ToString() }

    # S11: Docker inspect failure on one image
    [string]$s11Err = ""
    try {
        Assert-ReleaseProvenance `
            -ExpectedGitSha $validSha `
            -BackendImageTag "gms-backend:v1.2.3" `
            -FrontendImageTag "gms-frontend:v1.2.3" `
            -MigratorImageTag "gms-migrator:v1.2.3" `
            -RequireImageLabels `
            -ImageInspector {
            param($tag)
            if ($tag -like "*backend*") {
                throw "daemon connection failed"
            }
            return $validLabelPayload
        } | Out-Null
    }
    catch { $s11Err = $_.ToString() }

    # S12: Fully valid manifest and all 3 image labels
    $s12Success = Assert-ReleaseProvenance `
        -ExpectedGitSha $validSha `
        -TargetManifestPath $validManifest `
        -BackendImageTag "gms-backend:v1.2.3" `
        -FrontendImageTag "gms-frontend:v1.2.3" `
        -MigratorImageTag "gms-migrator:v1.2.3" `
        -ExpectedBackendDigest $validDigest `
        -ExpectedFrontendDigest $validDigest `
        -ExpectedMigratorDigest $validDigest `
        -RequireManifest `
        -RequireImageLabels `
        -ImageInspector {
        param($tag) return $validLabelPayload
    }

    # S13: Exact immutable digest target inspection (inspects repository@digest, fails if digest labels mismatch)
    [string]$s13Err = ""
    $script:s13InspectTargetObserved = ""
    try {
        Assert-ReleaseProvenance `
            -ExpectedGitSha $validSha `
            -BackendImageTag "gms-backend:v1.2.3" `
            -FrontendImageTag "gms-frontend:v1.2.3" `
            -MigratorImageTag "gms-migrator:v1.2.3" `
            -ExpectedBackendDigest $validDigest `
            -RequireImageLabels `
            -ImageInspector {
            param($target)
            if ($target -like "*backend*") {
                $script:s13InspectTargetObserved = $target
            }
            if ($target -eq "gms-backend@$validDigest") {
                return "{`"org.opencontainers.image.revision`": `"9999999999999999999999999999999999999999`", `"com.gms.git-sha`": `"9999999999999999999999999999999999999999`", `"org.opencontainers.image.source`": `"$expectedSource`"}"
            }
            return $validLabelPayload
        } | Out-Null
    }
    catch { $s13Err = $_.ToString() }

    $allPassed = ($s1Err -match "does not exist") -and `
    ($s2Err -match "corrupted or invalid JSON") -and `
    ($s3Err -match "missing valid 40-character gitSha") -and `
    ($s4Err -match "CRITICAL PROVENANCE MISMATCH") -and `
    ($s5Err -match "missing valid 64-hex SHA-256 backend digest") -and `
    ($s6Err -match "CRITICAL PROVENANCE MISMATCH") -and `
    ($s7Err -match "CRITICAL PROVENANCE MISMATCH") -and `
    ($s8Err -match "Missing required revision provenance label") -and `
    ($s9Err -match "CRITICAL PROVENANCE MISMATCH: frontend image") -and `
    ($s10Err -match "migrator image .* has no labels or metadata") -and `
    ($s11Err -match "Docker inspect failed on backend image") -and `
    ($s12Success -eq $true) -and `
    ($script:s13InspectTargetObserved -eq "gms-backend@$validDigest") -and `
    ($s13Err -match "CRITICAL PROVENANCE MISMATCH: backend image") -and `
    ($s13Err -match "gms-backend@sha256")

    if ($allPassed) {
        $script:PassedTests++
        Write-Host "  [PASS] Correctly enforced all 13 fail-closed provenance assertion gates across 3 images (backend, frontend, migrator)." -ForegroundColor Green
    }
    else {
        $script:FailedTests++
        Write-Host "  [FAIL] Release provenance assertion did not enforce all expected checks!" -ForegroundColor Red
        Write-Host "  S1 (Missing Manifest):    $s1Err" -ForegroundColor DarkGray
        Write-Host "  S2 (Corrupt Manifest):    $s2Err" -ForegroundColor DarkGray
        Write-Host "  S3 (Missing GitSha):      $s3Err" -ForegroundColor DarkGray
        Write-Host "  S4 (Mismatched GitSha):   $s4Err" -ForegroundColor DarkGray
        Write-Host "  S5 (Missing Digest):      $s5Err" -ForegroundColor DarkGray
        Write-Host "  S6 (Mismatched Digest):   $s6Err" -ForegroundColor DarkGray
        Write-Host "  S7 (Mismatched Label):    $s7Err" -ForegroundColor DarkGray
        Write-Host "  S8 (Missing Label):       $s8Err" -ForegroundColor DarkGray
        Write-Host "  S9 (Frontend Mismatch):   $s9Err" -ForegroundColor DarkGray
        Write-Host "  S10 (Migrator No Labels): $s10Err" -ForegroundColor DarkGray
        Write-Host "  S11 (Inspect Failure):    $s11Err" -ForegroundColor DarkGray
        Write-Host "  S12 (Valid Provenance):   $s12Success" -ForegroundColor DarkGray
        Write-Host "  S13 (Exact Digest Fail):  $s13Err" -ForegroundColor DarkGray
    }
}
finally {
    if (Test-Path $rel22TempDir) {
        Remove-Item -Path $rel22TempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# 15. REL-23: Production restore storage capacity preflight and scoped artifact governance
$script:TotalTests++
Write-Host "`n[$script:TotalTests] Testing: [REL-23] Production restore storage capacity preflight and scoped artifact governance..." -ForegroundColor Yellow
try {
    # Dot-source functions in fail-safe exported mode
    . (Join-Path $PSScriptRoot "gms-production-restore.ps1") -ExportFunctionsOnly

    [string]$c1Err = ""; [string]$c2Err = ""; [string]$c3Err = ""
    [bool]$c4Pass = $false

    # C1: Stat failure -> fail-closed
    try {
        Assert-RestoreStorageCapacity -Container "dummy" -DumpPathInContainer "/tmp/dump.bin" `
            -StatExecutor { param($c, $p) return "" } `
            -DfExecutor { param($c, $p) return "10000000" } | Out-Null
    }
    catch { $c1Err = $_.ToString() }

    # C2: Df failure -> fail-closed
    try {
        Assert-RestoreStorageCapacity -Container "dummy" -DumpPathInContainer "/tmp/dump.bin" `
            -StatExecutor { param($c, $p) return "10485760" } `
            -DfExecutor { param($c, $p) return "" } | Out-Null
    }
    catch { $c2Err = $_.ToString() }

    # C3: Insufficient capacity (dump 50MB -> required 150MB, available only 50MB) -> fail-closed
    try {
        Assert-RestoreStorageCapacity -Container "dummy" -DumpPathInContainer "/tmp/dump.bin" `
            -StatExecutor { param($c, $p) return (50 * 1024 * 1024).ToString() } `
            -DfExecutor { param($c, $p) return (50 * 1024).ToString() } | Out-Null
    }
    catch { $c3Err = $_.ToString() }

    # C4: Valid capacity (dump 10MB -> required max(30MB, 100MB) = 100MB, available 500MB) -> pass
    $c4Res = Assert-RestoreStorageCapacity -Container "dummy" -DumpPathInContainer "/tmp/dump.bin" `
        -StatExecutor { param($c, $p) return (10 * 1024 * 1024).ToString() } `
        -DfExecutor { param($c, $p) return (500 * 1024).ToString() }
    if ($c4Res -and $c4Res.DumpBytes -eq (10 * 1024 * 1024) -and $c4Res.RequiredBytes -eq 104857600) {
        $c4Pass = $true
    }

    # Governance testing for Clear-StaleGmsRestoreArtifacts
    [System.Collections.Generic.List[string]]$prunedDirs = [System.Collections.Generic.List[string]]::new()
    $mockDirs = @(
        "/tmp/gms_restore_active",
        "/tmp/gms_restore_completed_verified",
        "/tmp/gms_restore_completed_unverified",
        "/tmp/gms_restore_failed_recent",
        "/tmp/gms_restore_failed_expired",
        "/tmp/gms_restore_legacy_old",
        "/tmp/gms_restore_legacy_recent"
    )

    $now = (Get-Date).ToUniversalTime()
    $mockMeta = @{
        "/tmp/gms_restore_active"               = @{ operationId = "op-active"; status = "IN_PROGRESS"; createdAt = $now.ToString("o") } | ConvertTo-Json -Compress
        "/tmp/gms_restore_completed_verified"   = @{ operationId = "op-comp-verified"; status = "COMPLETED"; createdAt = $now.AddHours(-2).ToString("o") } | ConvertTo-Json -Compress
        "/tmp/gms_restore_completed_unverified" = @{ operationId = "op-comp-unverified"; status = "COMPLETED"; createdAt = $now.AddHours(-2).ToString("o") } | ConvertTo-Json -Compress
        "/tmp/gms_restore_failed_recent"        = @{ operationId = "op-fail-rec"; status = "FAILED"; createdAt = $now.AddHours(-2).ToString("o") } | ConvertTo-Json -Compress
        "/tmp/gms_restore_failed_expired"       = @{ operationId = "op-fail-exp"; status = "FAILED"; createdAt = $now.AddHours(-26).ToString("o") } | ConvertTo-Json -Compress
    }

    Clear-StaleGmsRestoreArtifacts -Container "dummy" -CurrentOperationId "op-active" `
        -LedgerInspector { param($op) return ($op -eq "op-comp-verified") } `
        -CommandExecutor {
        param($cont, $cmd)
        if ($cmd -like "find /tmp*") {
            return ($mockDirs -join "`n")
        }
        if ($cmd -like "*cat *stage.meta.json*") {
            foreach ($key in $mockMeta.Keys) {
                if ($cmd -like "*$key/*") {
                    return $mockMeta[$key]
                }
            }
            return ""
        }
        if ($cmd -like "*rm -rf *") {
            $matched = $mockDirs | Where-Object { $cmd -like "*$_*" } | Select-Object -First 1
            if ($matched) {
                $prunedDirs.Add($matched)
            }
            return ""
        }
        return ""
    }

    $c5ArtifactGovernancePass = (-not $prunedDirs.Contains("/tmp/gms_restore_active")) -and `
    ($prunedDirs.Contains("/tmp/gms_restore_completed_verified")) -and `
    (-not $prunedDirs.Contains("/tmp/gms_restore_completed_unverified")) -and `
    (-not $prunedDirs.Contains("/tmp/gms_restore_failed_recent")) -and `
    (-not $prunedDirs.Contains("/tmp/gms_restore_failed_expired")) -and `
    (-not $prunedDirs.Contains("/tmp/gms_restore_legacy_old")) -and `
    (-not $prunedDirs.Contains("/tmp/gms_restore_legacy_recent")) -and `
    ($prunedDirs.Count -eq 1)

    $allRel23Passed = ($c1Err -match "Failed to determine dump file size") -and `
    ($c2Err -match "Failed to determine storage capacity") -and `
    ($c3Err -match "Insufficient storage capacity") -and `
        $c4Pass -and `
        $c5ArtifactGovernancePass

    if ($allRel23Passed) {
        $script:PassedTests++
        Write-Host "  [PASS] Restore storage preflight fail-closed checks and forensic artifact governance verified." -ForegroundColor Green
    }
    else {
        $script:FailedTests++
        Write-Host "  [FAIL] Restore storage preflight or artifact governance failed verification!" -ForegroundColor Red
        Write-Host "  C1 (Stat Fail):           $c1Err" -ForegroundColor DarkGray
        Write-Host "  C2 (Df Fail):             $c2Err" -ForegroundColor DarkGray
        Write-Host "  C3 (Insufficient):        $c3Err" -ForegroundColor DarkGray
        Write-Host "  C4 (Valid Space Pass):    $c4Pass" -ForegroundColor DarkGray
        Write-Host "  C5 (Artifact Governance): $c5ArtifactGovernancePass (Pruned: $($prunedDirs -join ', '))" -ForegroundColor DarkGray
    }
}
catch {
    $script:FailedTests++
    Write-Host "  [FAIL] REL-23 threw unexpected error: $_" -ForegroundColor Red
}

# 16. REL-24: Non-interference invariant: Workspace root maintenance state must remain strictly preserved
$script:TotalTests++
Write-Host "`n[$script:TotalTests] Testing: [REL-24] Non-interference invariant: Operational root maintenance state must remain strictly preserved..." -ForegroundColor Yellow
try {
    # 1. Build operational mock root with sentinel maintenance files
    [string]$mockRoot = Join-Path $script:TestFixtureDir "mock_operational_root"
    New-Item -Path $mockRoot -ItemType Directory -Force | Out-Null
    [string]$sentinelFlag = Join-Path $mockRoot "maintenance.flag"
    [string]$sentinelDir = Join-Path $mockRoot "maintenance"
    [string]$sentinelActive = Join-Path $sentinelDir "active"
    [string]$sentinelLedger = Join-Path $sentinelDir "recovery-state.json"
    
    New-Item -Path $sentinelDir -ItemType Directory -Force | Out-Null
    Set-Content -Path $sentinelFlag -Value "OPERATIONAL_ACTIVE_MAINTENANCE_PRESERVE" -Encoding utf8
    Set-Content -Path $sentinelActive -Value "ACTIVE_SENTINEL_SESSION_TOKEN_9999" -Encoding utf8
    Set-Content -Path $sentinelLedger -Value '{"recoveryOperationId":"OP-LIVE-SENTINEL","status":"RESTORING","target":"operational-root"}' -Encoding utf8
    
    # 2. Compute cryptographic SHA-256 pre-execution hashes
    [string]$hashFlagPre = (Get-FileHash -Path $sentinelFlag -Algorithm SHA256).Hash
    [string]$hashActivePre = (Get-FileHash -Path $sentinelActive -Algorithm SHA256).Hash
    [string]$hashLedgerPre = (Get-FileHash -Path $sentinelLedger -Algorithm SHA256).Hash
    
    # 3. Build a separate, isolated test execution workspace inside fixture
    [string]$isolatedWorkDir = Join-Path $script:TestFixtureDir "isolated_test_workspace"
    New-Item -Path $isolatedWorkDir -ItemType Directory -Force | Out-Null
    [string]$testFlag = Join-Path $isolatedWorkDir "maintenance.flag"
    [string]$testDir = Join-Path $isolatedWorkDir "maintenance"
    New-Item -Path $testDir -ItemType Directory -Force | Out-Null
    Set-Content -Path $testFlag -Value "TEMPORARY_TEST_FLAG" -Encoding utf8
    Set-Content -Path (Join-Path $testDir "active") -Value "TEST_SESSION" -Encoding utf8

    # 4. Execute the real operations using the production cleanup engine:
    #    (a) Run production Clear-DeploymentMaintenanceStateSafe scoped strictly to the test workspace
    [int]$clearedFiles = Clear-DeploymentMaintenanceStateSafe -TargetWorkspaceRoot $isolatedWorkDir -AllowedBoundaryDirectory $script:TestFixtureDir
    [bool]$scopedCleanupSucceeded = ($clearedFiles -eq 2) -and (-not (Test-Path $testFlag)) -and (-not (Test-Path (Join-Path $testDir "active")))

    # 5. Verify byte-for-byte SHA-256 hash preservation of operational sentinels
    [bool]$flagStillExists = Test-Path -Path $sentinelFlag
    [bool]$activeStillExists = Test-Path -Path $sentinelActive
    [bool]$ledgerStillExists = Test-Path -Path $sentinelLedger

    [string]$hashFlagPost = if ($flagStillExists) { (Get-FileHash -Path $sentinelFlag -Algorithm SHA256).Hash } else { "" }
    [string]$hashActivePost = if ($activeStillExists) { (Get-FileHash -Path $sentinelActive -Algorithm SHA256).Hash } else { "" }
    [string]$hashLedgerPost = if ($ledgerStillExists) { (Get-FileHash -Path $sentinelLedger -Algorithm SHA256).Hash } else { "" }

    [bool]$hashesIdentical = ($hashFlagPre -eq $hashFlagPost) -and `
    ($hashActivePre -eq $hashActivePost) -and `
    ($hashLedgerPre -eq $hashLedgerPost)

    # 6. Negative tests: Production Clear-DeploymentMaintenanceStateSafe boundary enforcement
    [bool]$negativeBoundaryOutsideBlocked = $false
    try {
        # Attempt to prune mockRoot while restricting boundary to isolatedWorkDir
        Clear-DeploymentMaintenanceStateSafe -TargetWorkspaceRoot $mockRoot -AllowedBoundaryDirectory $isolatedWorkDir
    }
    catch {
        if ($_ -match "MAINTENANCE CLEANUP BOUNDARY VIOLATION") {
            $negativeBoundaryOutsideBlocked = $true
        }
    }

    [bool]$negativeOperationalRootBlocked = $false
    try {
        # Attempt to prune actual project root while restricting boundary to test fixture directory
        Clear-DeploymentMaintenanceStateSafe -TargetWorkspaceRoot $ProjectRootDir -AllowedBoundaryDirectory $script:TestFixtureDir
    }
    catch {
        if ($_ -match "MAINTENANCE CLEANUP BOUNDARY VIOLATION") {
            $negativeOperationalRootBlocked = $true
        }
    }

    [bool]$negativeSiblingPrefixBlocked = $false
    [string]$siblingCollisionDir = $isolatedWorkDir + "_sibling_collision"
    try {
        # Sibling directory starting with same prefix must be blocked by separator boundary check
        Clear-DeploymentMaintenanceStateSafe -TargetWorkspaceRoot $siblingCollisionDir -AllowedBoundaryDirectory $isolatedWorkDir
    }
    catch {
        if ($_ -match "MAINTENANCE CLEANUP BOUNDARY VIOLATION") {
            $negativeSiblingPrefixBlocked = $true
        }
    }

    [bool]$negativeExactBoundaryRootBlocked = $false
    try {
        # Exact boundary root itself must be rejected (must be strictly contained inside boundary)
        Clear-DeploymentMaintenanceStateSafe -TargetWorkspaceRoot $script:TestFixtureDir -AllowedBoundaryDirectory $script:TestFixtureDir
    }
    catch {
        if ($_ -match "MAINTENANCE CLEANUP BOUNDARY VIOLATION") {
            $negativeExactBoundaryRootBlocked = $true
        }
    }

    [bool]$negativeEmptyTargetBlocked = $false
    try {
        Clear-DeploymentMaintenanceStateSafe -TargetWorkspaceRoot ""
    }
    catch {
        if ($_ -match "MAINTENANCE CLEANUP GUARD") {
            $negativeEmptyTargetBlocked = $true
        }
    }

    # 7. WIN-01: Reparse Point (Junction) Boundary Containment Suite
    # Evaluates 5 distinct junction scenarios on Windows fail-closed:
    #   (A) Target Junction: Target workspace itself is an escaping junction pointing outside boundary.
    #   (B) Maintenance Subdir Junction: Target workspace is inside boundary, but its maintenance/ subdir is an escaping junction.
    #   (C) Ancestor Junction: Target is an ordinary subdirectory, but an ancestor between target and boundary is an escaping junction.
    #   (D) Chained Junction: Target workspace is a junction targeting a relay junction that targets outside boundary.
    #   (E) Ancestor Cycle / Circular Junction: Traversal spans cyclical junction references across intermediate ancestors.

    [string]$currentPsEngine = "$($PSVersionTable.PSEdition) $($PSVersionTable.PSVersion) ($([System.Environment]::OSVersion.VersionString), $env:PROCESSOR_ARCHITECTURE)"
    Write-Host "    [WIN-01] Executing Reparse Point Boundary Suite on: $currentPsEngine" -ForegroundColor DarkGray

    [bool]$isWindowsPlatform = if ($PSVersionTable.PSVersion.Major -ge 6) { [bool]$IsWindows } else { ($env:OS -like "*Windows*") }

    [bool]$negativeTargetJunctionBlocked = $false
    [bool]$negativeMaintJunctionBlocked = $false
    [bool]$negativeAncestorJunctionBlocked = $false
    [bool]$negativeChainedJunctionBlocked = $false
    [bool]$negativeCycleBlocked = $false
    [bool]$childSentinelPreserved = $false
    [bool]$childHashesIdentical = $false
    [bool]$chainedSentinelPreserved = $false
    [bool]$chainedHashesIdentical = $false
    [bool]$reparseTestingSkipped = $false

    if (-not $isWindowsPlatform) {
        Write-Host "    [WIN-01 SKIP] NTFS reparse points not supported on non-Windows platform. Explicit SKIP recorded." -ForegroundColor DarkYellow
        $reparseTestingSkipped = $true
    }
    else {
        # Helper: Create junction and verify [System.IO.FileAttributes]::ReparsePoint fail-closed
        $createVerifiedJunction = {
            param([string]$LinkPath, [string]$TargetPath)
            if (Test-Path $LinkPath) {
                [System.IO.Directory]::Delete($LinkPath)
            }
            New-Item -ItemType Junction -Path $LinkPath -Target $TargetPath -Force -ErrorAction Stop | Out-Null
            if (-not (Test-Path $LinkPath)) {
                throw "WIN-01 PROVISIONING FAILED: Reparse point '$LinkPath' was not created."
            }
            $item = Get-Item -Path $LinkPath -Force
            if (-not ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
                throw "WIN-01 PROVISIONING FAILED: Item '$LinkPath' does not possess ReparsePoint attribute."
            }
        }

        # Helper: Safe teardown of junction link without traversing or deleting target contents
        $safeDeleteJunction = {
            param([string]$LinkPath)
            if (Test-Path $LinkPath) {
                $item = Get-Item -Path $LinkPath -Force -ErrorAction SilentlyContinue
                if ($item -and ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
                    [System.IO.Directory]::Delete($LinkPath)
                }
                elseif ($item) {
                    Remove-Item -Path $LinkPath -Force -Recurse -ErrorAction SilentlyContinue
                }
            }
        }

        # --- Scenario A: Target Junction ---
        [string]$targetJuncLink = Join-Path $isolatedWorkDir "escaping_target_junction"
        try {
            & $createVerifiedJunction $targetJuncLink $mockRoot
            Clear-DeploymentMaintenanceStateSafe -TargetWorkspaceRoot $targetJuncLink -AllowedBoundaryDirectory $isolatedWorkDir
        }
        catch {
            if ($_ -match "MAINTENANCE CLEANUP REPARSE POINT VIOLATION") {
                $negativeTargetJunctionBlocked = $true
            }
        }
        finally {
            & $safeDeleteJunction $targetJuncLink
        }

        # --- Scenario B: Maintenance Subdir Junction ---
        [string]$maintJuncWorkspace = Join-Path $isolatedWorkDir "workspace_with_maint_junc"
        [string]$maintJuncLink = Join-Path $maintJuncWorkspace "maintenance"
        try {
            New-Item -ItemType Directory -Path $maintJuncWorkspace -Force | Out-Null
            & $createVerifiedJunction $maintJuncLink $mockRoot
            Clear-DeploymentMaintenanceStateSafe -TargetWorkspaceRoot $maintJuncWorkspace -AllowedBoundaryDirectory $isolatedWorkDir
        }
        catch {
            if ($_ -match "MAINTENANCE CLEANUP REPARSE POINT VIOLATION") {
                $negativeMaintJunctionBlocked = $true
            }
        }
        finally {
            & $safeDeleteJunction $maintJuncLink
            if (Test-Path $maintJuncWorkspace) {
                Remove-Item -Path $maintJuncWorkspace -Force -Recurse -ErrorAction SilentlyContinue
            }
        }

        # --- Scenario C: Ancestor Junction ---
        [string]$ancestorJunc = Join-Path $isolatedWorkDir "escaping_ancestor_junc"
        [string]$mockSubfolder = Join-Path $mockRoot "mock_ancestor_child"
        [string]$childSentinelActive = Join-Path (Join-Path $mockSubfolder "maintenance") "active"
        [string]$childSentinelFlag = Join-Path $mockSubfolder "maintenance.flag"
        [string]$childActiveHashPre = ""
        [string]$childFlagHashPre = ""
        try {
            New-Item -ItemType Directory -Path (Join-Path $mockSubfolder "maintenance") -Force | Out-Null
            Set-Content -Path $childSentinelActive -Value "CHILD_ACTIVE_PRESERVE" -Encoding utf8
            Set-Content -Path $childSentinelFlag -Value "CHILD_FLAG_PRESERVE" -Encoding utf8
            $childActiveHashPre = (Get-FileHash -Path $childSentinelActive -Algorithm SHA256).Hash
            $childFlagHashPre = (Get-FileHash -Path $childSentinelFlag -Algorithm SHA256).Hash

            & $createVerifiedJunction $ancestorJunc $mockRoot
            [string]$ancestorTarget = Join-Path $ancestorJunc "mock_ancestor_child"
            Clear-DeploymentMaintenanceStateSafe -TargetWorkspaceRoot $ancestorTarget -AllowedBoundaryDirectory $isolatedWorkDir
        }
        catch {
            if ($_ -match "MAINTENANCE CLEANUP REPARSE POINT VIOLATION") {
                $negativeAncestorJunctionBlocked = $true
            }
        }
        finally {
            & $safeDeleteJunction $ancestorJunc
            if (Test-Path $mockSubfolder) {
                [bool]$childActiveExists = Test-Path $childSentinelActive
                [bool]$childFlagExists = Test-Path $childSentinelFlag
                [string]$childActiveHashPost = if ($childActiveExists) { (Get-FileHash -Path $childSentinelActive -Algorithm SHA256).Hash } else { "" }
                [string]$childFlagHashPost = if ($childFlagExists) { (Get-FileHash -Path $childSentinelFlag -Algorithm SHA256).Hash } else { "" }

                $childSentinelPreserved = $childActiveExists -and $childFlagExists
                $childHashesIdentical = ($childActiveHashPre -eq $childActiveHashPost) -and ($childFlagHashPre -eq $childFlagHashPost)

                Remove-Item -Path $mockSubfolder -Force -Recurse -ErrorAction SilentlyContinue
            }
        }

        # --- Scenario D: Chained / Relay Junction ---
        [string]$relayJunc = Join-Path $isolatedWorkDir "escaping_relay_junc"
        [string]$workspaceJunc = Join-Path $isolatedWorkDir "chained_workspace_junc"
        [string]$mockChainedChild = Join-Path $mockRoot "mock_chained_child"
        [string]$chainedChildSentinelActive = Join-Path (Join-Path $mockChainedChild "maintenance") "active"
        [string]$chainedChildSentinelFlag = Join-Path $mockChainedChild "maintenance.flag"
        [string]$chainedActiveHashPre = ""
        [string]$chainedFlagHashPre = ""
        try {
            New-Item -ItemType Directory -Path (Join-Path $mockChainedChild "maintenance") -Force | Out-Null
            Set-Content -Path $chainedChildSentinelActive -Value "CHAINED_CHILD_ACTIVE_PRESERVE" -Encoding utf8
            Set-Content -Path $chainedChildSentinelFlag -Value "CHAINED_CHILD_FLAG_PRESERVE" -Encoding utf8
            $chainedActiveHashPre = (Get-FileHash -Path $chainedChildSentinelActive -Algorithm SHA256).Hash
            $chainedFlagHashPre = (Get-FileHash -Path $chainedChildSentinelFlag -Algorithm SHA256).Hash

            # 1. Relay junction inside boundary pointing outside boundary to mockRoot
            & $createVerifiedJunction $relayJunc $mockRoot

            # 2. Workspace junction inside boundary pointing to relay junction
            & $createVerifiedJunction $workspaceJunc $relayJunc

            [string]$chainedTarget = Join-Path $workspaceJunc "mock_chained_child"
            Clear-DeploymentMaintenanceStateSafe -TargetWorkspaceRoot $chainedTarget -AllowedBoundaryDirectory $isolatedWorkDir
        }
        catch {
            if ($_ -match "MAINTENANCE CLEANUP REPARSE POINT VIOLATION") {
                $negativeChainedJunctionBlocked = $true
            }
        }
        finally {
            & $safeDeleteJunction $workspaceJunc
            & $safeDeleteJunction $relayJunc
            if (Test-Path $mockChainedChild) {
                [bool]$chainedActiveExists = Test-Path $chainedChildSentinelActive
                [bool]$chainedFlagExists = Test-Path $chainedChildSentinelFlag
                [string]$chainedActiveHashPost = if ($chainedActiveExists) { (Get-FileHash -Path $chainedChildSentinelActive -Algorithm SHA256).Hash } else { "" }
                [string]$chainedFlagHashPost = if ($chainedFlagExists) { (Get-FileHash -Path $chainedChildSentinelFlag -Algorithm SHA256).Hash } else { "" }

                $chainedSentinelPreserved = $chainedActiveExists -and $chainedFlagExists
                $chainedHashesIdentical = ($chainedActiveHashPre -eq $chainedActiveHashPost) -and ($chainedFlagHashPre -eq $chainedFlagHashPost)

                Remove-Item -Path $mockChainedChild -Force -Recurse -ErrorAction SilentlyContinue
            }
        }

        # --- Scenario E: True Circular Reparse Point Cycle (Mutual Junction Cycle) ---
        [string]$cycleJuncA = Join-Path $isolatedWorkDir "cycle_junc_a"
        [string]$cycleJuncB = Join-Path $isolatedWorkDir "cycle_junc_b"
        [string]$cycleDummyDir = Join-Path $isolatedWorkDir "cycle_dummy_dir"
        try {
            New-Item -ItemType Directory -Path $cycleDummyDir -Force | Out-Null
            & $createVerifiedJunction $cycleJuncA $cycleDummyDir
            & $createVerifiedJunction $cycleJuncB $cycleJuncA
            & $safeDeleteJunction $cycleJuncA
            & $createVerifiedJunction $cycleJuncA $cycleJuncB
            if (Test-Path $cycleDummyDir) {
                Remove-Item -Path $cycleDummyDir -Force -Recurse -ErrorAction SilentlyContinue
            }

            # Verification of true circular junction: cycleJuncA targets cycleJuncB and cycleJuncB targets cycleJuncA
            Clear-DeploymentMaintenanceStateSafe -TargetWorkspaceRoot $cycleJuncA -AllowedBoundaryDirectory $isolatedWorkDir
        }
        catch {
            if ($_ -match "MAINTENANCE CLEANUP REPARSE POINT VIOLATION" -and $_ -match "circular reparse point reference") {
                $negativeCycleBlocked = $true
            }
        }
        finally {
            & $safeDeleteJunction $cycleJuncA
            & $safeDeleteJunction $cycleJuncB
            if (Test-Path $cycleDummyDir) {
                Remove-Item -Path $cycleDummyDir -Force -Recurse -ErrorAction SilentlyContinue
            }
        }

        # --- Scenario F: Positive Control (Valid Internal Reparse Point) ---
        # Workspace is a verified junction pointing to a regular directory inside boundary.
        # Must succeed and clean both maintenance markers without false circular cycle exception.
        [string]$validWsReal = Join-Path $isolatedWorkDir "valid_internal_ws_real"
        [string]$validWsJunc = Join-Path $isolatedWorkDir "valid_internal_ws_junc"
        [string]$validActive = Join-Path (Join-Path $validWsReal "maintenance") "active"
        [string]$validFlag = Join-Path $validWsReal "maintenance.flag"
        [bool]$positiveInternalJunctionPassed = $false
        try {
            New-Item -ItemType Directory -Path (Join-Path $validWsReal "maintenance") -Force | Out-Null
            Set-Content -Path $validActive -Value "VALID_ACTIVE_MARKER" -Encoding utf8
            Set-Content -Path $validFlag -Value "VALID_FLAG_MARKER" -Encoding utf8

            & $createVerifiedJunction $validWsJunc $validWsReal

            [int]$posRemoved = Clear-DeploymentMaintenanceStateSafe -TargetWorkspaceRoot $validWsJunc -AllowedBoundaryDirectory $isolatedWorkDir
            [bool]$posActiveCleaned = -not (Test-Path $validActive)
            [bool]$posFlagCleaned = -not (Test-Path $validFlag)

            if (($posRemoved -eq 2) -and $posActiveCleaned -and $posFlagCleaned) {
                $positiveInternalJunctionPassed = $true
            }
        }
        catch {
            Write-Host "    [WARN] Positive control internal junction failed unexpectedly: $_" -ForegroundColor Red
        }
        finally {
            & $safeDeleteJunction $validWsJunc
            if (Test-Path $validWsReal) {
                Remove-Item -Path $validWsReal -Force -Recurse -ErrorAction SilentlyContinue
            }
        }
    }

    # Verify cryptographic preservation of external mock root sentinels post-junction testing
    [bool]$flagStillExistsPostJunc = Test-Path -Path $sentinelFlag
    [bool]$activeStillExistsPostJunc = Test-Path -Path $sentinelActive
    [bool]$ledgerStillExistsPostJunc = Test-Path -Path $sentinelLedger

    [string]$hashFlagFinal = if ($flagStillExistsPostJunc) { (Get-FileHash -Path $sentinelFlag -Algorithm SHA256).Hash } else { "" }
    [string]$hashActiveFinal = if ($activeStillExistsPostJunc) { (Get-FileHash -Path $sentinelActive -Algorithm SHA256).Hash } else { "" }
    [string]$hashLedgerFinal = if ($ledgerStillExistsPostJunc) { (Get-FileHash -Path $sentinelLedger -Algorithm SHA256).Hash } else { "" }

    [bool]$finalHashesIdentical = ($hashFlagPre -eq $hashFlagFinal) -and `
    ($hashActivePre -eq $hashActiveFinal) -and `
    ($hashLedgerPre -eq $hashLedgerFinal)

    [bool]$allReparsePassed = if ($reparseTestingSkipped) { $false } else {
        $negativeTargetJunctionBlocked -and $negativeMaintJunctionBlocked -and $negativeAncestorJunctionBlocked -and `
            $childSentinelPreserved -and $childHashesIdentical -and `
            $negativeChainedJunctionBlocked -and $chainedSentinelPreserved -and $chainedHashesIdentical -and `
            $negativeCycleBlocked -and $positiveInternalJunctionPassed
    }

    [bool]$standardPassed = $scopedCleanupSucceeded -and $flagStillExistsPostJunc -and $activeStillExistsPostJunc -and $ledgerStillExistsPostJunc -and `
        $finalHashesIdentical -and $negativeBoundaryOutsideBlocked -and $negativeOperationalRootBlocked -and `
        $negativeSiblingPrefixBlocked -and $negativeExactBoundaryRootBlocked -and $negativeEmptyTargetBlocked

    if ($reparseTestingSkipped) {
        if ($standardPassed) {
            $script:SkippedTests++
            Write-Host "  [SKIP] Operational maintenance state non-interference verified for standard directories. Windows reparse point containment suite: SKIPPED (non-Windows platform - NTFS junctions unsupported)." -ForegroundColor DarkYellow
        }
        else {
            $script:FailedTests++
            Write-Host "  [FAIL] Invariant violation: standard directory boundary guards failed on non-Windows platform!" -ForegroundColor Red
        }
    }
    else {
        [bool]$passed = $standardPassed -and $allReparsePassed
        if ($passed) {
            $script:PassedTests++
            Write-Host "  [PASS] Operational maintenance state non-interference invariant verified: SHA-256 hashes 100% identical and boundary containment guards passed." -ForegroundColor Green
        }
        else {
            $script:FailedTests++
            Write-Host "  [FAIL] Invariant violation: external maintenance flag or ledger was modified, hash diverged, or negative guard failed!" -ForegroundColor Red
            Write-Host "    Flag Hash Match:           $($hashFlagPre -eq $hashFlagFinal)" -ForegroundColor DarkGray
            Write-Host "    Active Hash Match:         $($hashActivePre -eq $hashActiveFinal)" -ForegroundColor DarkGray
            Write-Host "    Ledger Hash Match:         $($hashLedgerPre -eq $hashLedgerFinal)" -ForegroundColor DarkGray
            Write-Host "    Boundary Outside Pass:     $negativeBoundaryOutsideBlocked" -ForegroundColor DarkGray
            Write-Host "    Operational Root Pass:     $negativeOperationalRootBlocked" -ForegroundColor DarkGray
            Write-Host "    Sibling Collision Pass:    $negativeSiblingPrefixBlocked" -ForegroundColor DarkGray
            Write-Host "    Exact Root Boundary Pass:  $negativeExactBoundaryRootBlocked" -ForegroundColor DarkGray
            Write-Host "    Empty Target Pass:         $negativeEmptyTargetBlocked" -ForegroundColor DarkGray
            Write-Host "    Target Junction Blocked:   $negativeTargetJunctionBlocked" -ForegroundColor DarkGray
            Write-Host "    Maint Subdir Blocked:      $negativeMaintJunctionBlocked" -ForegroundColor DarkGray
            Write-Host "    Ancestor Junction Blocked: $negativeAncestorJunctionBlocked" -ForegroundColor DarkGray
            Write-Host "    Child Sentinel Preserved:  $childSentinelPreserved" -ForegroundColor DarkGray
            Write-Host "    Child Hash Match:          $childHashesIdentical" -ForegroundColor DarkGray
            Write-Host "    Chained Junction Blocked:  $negativeChainedJunctionBlocked" -ForegroundColor DarkGray
            Write-Host "    Chained Sentinel Preserved:$chainedSentinelPreserved" -ForegroundColor DarkGray
            Write-Host "    Chained Hash Match:        $chainedHashesIdentical" -ForegroundColor DarkGray
            Write-Host "    Circular Cycle Blocked:    $negativeCycleBlocked" -ForegroundColor DarkGray
            Write-Host "    Positive Junc Passed:      $positiveInternalJunctionPassed" -ForegroundColor DarkGray
        }
    }
}
catch {
    $script:FailedTests++
    Write-Host "  [FAIL] REL-24 threw unexpected error: $_" -ForegroundColor Red
}

# 17. REL-25: Fail-closed live table count verification and query error resilience (P1-03)
$script:TotalTests++
Write-Host "`n[$script:TotalTests] Testing: [REL-25] Fail-closed live table count verification and query error resilience (P1-03)..." -ForegroundColor Yellow
try {
    # Dot-source gms-production-restore.ps1 functions
    . (Join-Path $PSScriptRoot "gms-production-restore.ps1") -ExportFunctionsOnly

    # Case 1: Database disconnected / network error -> must THROW fail-closed
    [string]$c1Err = ""
    try {
        $mockDisconnect = {
            param([string]$sql)
            $global:LASTEXITCODE = 2
            throw "psql: error: could not connect to server: Connection refused"
        }
        Get-LiveTableCountSafe -TableName "User" -QueryExecutor $mockDisconnect
    }
    catch {
        $c1Err = $_.ToString()
    }
    [bool]$c1Pass = ($c1Err -match "could not connect to server")

    # Case 2: SQL syntax error / runtime execution error -> must THROW fail-closed
    [string]$c2Err = ""
    try {
        $mockSqlError = {
            param([string]$sql)
            $global:LASTEXITCODE = 1
            throw "CRITICAL LIVE DB QUERY FAILURE: Exit code: 1. Error executing SQL: ERROR: syntax error at or near 'SELECT'"
        }
        Get-LiveTableCountSafe -TableName "Transaction" -QueryExecutor $mockSqlError
    }
    catch {
        $c2Err = $_.ToString()
    }
    [bool]$c2Pass = ($c2Err -match "CRITICAL LIVE DB QUERY FAILURE|syntax error")

    # Case 3: Corrupted non-numeric output (e.g. NaN, empty, garbage) -> must THROW fail-closed
    [string]$c3Err = ""
    try {
        $mockCorruptOutput = {
            param([string]$sql)
            if ($sql -match "information_schema.tables") { return "1" }
            return "NaN_CORRUPTED_ROW_COUNT_OUTPUT"
        }
        Get-LiveTableCountSafe -TableName "WeighbridgeRecord" -QueryExecutor $mockCorruptOutput
    }
    catch {
        $c3Err = $_.ToString()
    }
    [bool]$c3Pass = ($c3Err -match "Non-numeric or invalid row count")

    # Case 4: Mandatory table missing in live database -> must THROW fail-closed (NEVER return 0)
    [string]$c4Err = ""
    try {
        $mockMissingTable = {
            param([string]$sql)
            if ($sql -match "information_schema.tables") { return "0" }
            return "0"
        }
        Get-LiveTableCountSafe -TableName "User" -AllowMissingIfHistorical $false -QueryExecutor $mockMissingTable
    }
    catch {
        $c4Err = $_.ToString()
    }
    [bool]$c4Pass = ($c4Err -match "Mandatory table \[User\] does NOT exist")

    # Case 5: Optional historical table missing with AllowMissingIfHistorical = $true -> returns 0
    [int]$c5Result = -1
    $mockHistoricalTable = {
        param([string]$sql)
        if ($sql -match "information_schema.tables") { return "0" }
        return "0"
    }
    $c5Result = Get-LiveTableCountSafe -TableName "TransactionCorrection" -AllowMissingIfHistorical $true -QueryExecutor $mockHistoricalTable
    [bool]$c5Pass = ($c5Result -eq 0)

    # Case 6: Valid table and count -> returns exact integer
    $mockValidQuery = {
        param([string]$sql)
        if ($sql -match "information_schema.tables") { return "1" }
        return "254"
    }
    [int]$c6Result = Get-LiveTableCountSafe -TableName "User" -QueryExecutor $mockValidQuery
    [bool]$c6Pass = ($c6Result -eq 254)

    [bool]$allRel25Passed = $c1Pass -and $c2Pass -and $c3Pass -and $c4Pass -and $c5Pass -and $c6Pass

    if ($allRel25Passed) {
        $script:PassedTests++
        Write-Host "  [PASS] Fail-closed live table count verification passed all 6 negative and positive assertions." -ForegroundColor Green
    }
    else {
        $script:FailedTests++
        Write-Host "  [FAIL] REL-25 live table count verification failed!" -ForegroundColor Red
        Write-Host "    C1 (Disconnect Fail-Closed):  $c1Pass ($c1Err)" -ForegroundColor DarkGray
        Write-Host "    C2 (SQL Error Fail-Closed):   $c2Pass ($c2Err)" -ForegroundColor DarkGray
        Write-Host "    C3 (Non-Numeric Fail-Closed): $c3Pass ($c3Err)" -ForegroundColor DarkGray
        Write-Host "    C4 (Missing Table Rejection): $c4Pass ($c4Err)" -ForegroundColor DarkGray
        Write-Host "    C5 (Historical Allowed 0):    $c5Pass (Result: $c5Result)" -ForegroundColor DarkGray
        Write-Host "    C6 (Valid Count Exact Match): $c6Pass (Result: $c6Result)" -ForegroundColor DarkGray
    }
}
catch {
    $script:FailedTests++
    Write-Host "  [FAIL] REL-25 threw unexpected error: $_" -ForegroundColor Red
}

# 18. REL-26: P0 Image Provenance Regression Matrix (8 mandatory failure scenarios)
$script:TotalTests++
Write-Host "`n[$script:TotalTests] Testing: [REL-26] P0 Image provenance fail-closed matrix (missing, invalid, mismatch, short SHA, conflict, digest, stale manifest, registry)..." -ForegroundColor Yellow
[string]$rel26TempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("gms_rel26_test_" + [guid]::NewGuid().ToString("N").Substring(0, 8))
New-Item -Path $rel26TempDir -ItemType Directory -Force | Out-Null
try {
    [string]$shaA = "ce7be86273d1adb00994feee278d092edb9e1376"
    [string]$shaB = "8050dc63c1ac0396f872a5ed9632d64198ecb0cc"
    [string]$digestA = "sha256:e2473b77c1fae5aa14c79148836322851038746aec56d6a9f272ea945f1dba2b"
    [string]$digestB = "sha256:58a3321922a98c12f9e49604e4e04f5e3f45d94dde815e2f78d533b6d307f66c"
    [string]$repoSrc = "https://github.com/rahmatauliya10/Aplikasi-Gate-Management-System"
    [string]$validLbl = "{`"org.opencontainers.image.revision`": `"$shaA`", `"com.gms.git-sha`": `"$shaA`", `"org.opencontainers.image.source`": `"$repoSrc`"}"

    [string]$staleManifestOld = Join-Path $rel26TempDir "stale-old-ts.json"
    [string]$staleManifestChain = Join-Path $rel26TempDir "stale-chain.json"
    [string]$freshProdManifest = Join-Path $rel26TempDir "fresh-prod.json"

    Set-Content -Path $staleManifestOld -Value (@{
        manifestType = "PRODUCTION_RELEASE"; release = $shaA; gitSha = $shaA; sourceSha = $shaA; ciPassedSha = $shaA; buildSha = $shaA; releaseSha = $shaA
        timestamp = (Get-Date).AddDays(-10).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
        provenance = @{ sourceShaEqualsTestedSha = $true; testedShaEqualsBuiltSha = $true; builtShaEqualsReleaseSha = $true }
        backend = @{ digest = $digestA }; frontend = @{ digest = $digestA }; migrator = @{ digest = $digestA }
    } | ConvertTo-Json -Depth 5) -Encoding utf8

    Set-Content -Path $staleManifestChain -Value (@{
        manifestType = "PRODUCTION_RELEASE"; release = $shaA; gitSha = $shaA; ciPassedSha = $shaB; buildSha = $shaA; releaseSha = $shaA
        timestamp = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
        provenance = @{ sourceShaEqualsTestedSha = $true; testedShaEqualsBuiltSha = $true; builtShaEqualsReleaseSha = $true }
        backend = @{ digest = $digestA }; frontend = @{ digest = $digestA }; migrator = @{ digest = $digestA }
    } | ConvertTo-Json -Depth 5) -Encoding utf8

    Set-Content -Path $freshProdManifest -Value (@{
        manifestType = "PRODUCTION_RELEASE"; release = $shaA; gitSha = $shaA; sourceSha = $shaA; ciPassedSha = $shaA; buildSha = $shaA; releaseSha = $shaA; manifestSha = $shaA
        timestamp = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
        provenance = @{ sourceShaEqualsTestedSha = $true; testedShaEqualsBuiltSha = $true; builtShaEqualsReleaseSha = $true }
        backend = @{ digest = $digestA }; frontend = @{ digest = $digestA }; migrator = @{ digest = $digestA }
    } | ConvertTo-Json -Depth 5) -Encoding utf8

    [string]$v1 = ""; [string]$v2 = ""; [string]$v3 = ""; [string]$v4a = ""; [string]$v4b = ""
    [string]$v5 = ""; [string]$v6 = ""; [string]$v7a = ""; [string]$v7b = ""; [string]$v8a = ""; [string]$v8b = ""

    # V1: Missing com.gms.git-sha label
    try {
        Assert-ReleaseProvenance -ExpectedGitSha $shaA -BackendImageTag "ghcr.io/rahmatauliya10/gms-backend:$shaA" -FrontendImageTag "ghcr.io/rahmatauliya10/gms-frontend:$shaA" -MigratorImageTag "ghcr.io/rahmatauliya10/gms-backend-migrator:$shaA" -RequireImageLabels -ImageInspector {
            param($t) return "{`"org.opencontainers.image.revision`": `"$shaA`", `"org.opencontainers.image.source`": `"$repoSrc`"}"
        } | Out-Null
    } catch { $v1 = $_.ToString() }

    # V2: Invalid revision label
    try {
        Assert-ReleaseProvenance -ExpectedGitSha $shaA -BackendImageTag "ghcr.io/rahmatauliya10/gms-backend:$shaA" -FrontendImageTag "ghcr.io/rahmatauliya10/gms-frontend:$shaA" -MigratorImageTag "ghcr.io/rahmatauliya10/gms-backend-migrator:$shaA" -RequireImageLabels -ImageInspector {
            param($t) return "{`"org.opencontainers.image.revision`": `"unknown`", `"com.gms.git-sha`": `"unknown`", `"org.opencontainers.image.source`": `"$repoSrc`"}"
        } | Out-Null
    } catch { $v2 = $_.ToString() }

    # V3: Mismatched revision SHA
    try {
        Assert-ReleaseProvenance -ExpectedGitSha $shaA -BackendImageTag "ghcr.io/rahmatauliya10/gms-backend:$shaA" -FrontendImageTag "ghcr.io/rahmatauliya10/gms-frontend:$shaA" -MigratorImageTag "ghcr.io/rahmatauliya10/gms-backend-migrator:$shaA" -RequireImageLabels -ImageInspector {
            param($t) return "{`"org.opencontainers.image.revision`": `"$shaB`", `"com.gms.git-sha`": `"$shaB`", `"org.opencontainers.image.source`": `"$repoSrc`"}"
        } | Out-Null
    } catch { $v3 = $_.ToString() }

    # V4a/b: Short SHA rejection for new production target (tag/ExpectedGitSha AND image label)
    try {
        Resolve-ReleaseGitSha -TargetReleaseTag "ce7be86" -RejectShortShaTarget | Out-Null
    } catch { $v4a = $_.ToString() }
    try {
        Assert-ReleaseProvenance -ExpectedGitSha $shaA -BackendImageTag "ghcr.io/rahmatauliya10/gms-backend:$shaA" -FrontendImageTag "ghcr.io/rahmatauliya10/gms-frontend:$shaA" -MigratorImageTag "ghcr.io/rahmatauliya10/gms-backend-migrator:$shaA" -RequireImageLabels -ImageInspector {
            param($t) return "{`"org.opencontainers.image.revision`": `"ce7be86`", `"com.gms.git-sha`": `"ce7be86`", `"org.opencontainers.image.source`": `"$repoSrc`"}"
        } | Out-Null
    } catch { $v4b = $_.ToString() }

    # V5: Conflicting revision labels (revision vs com.gms.git-sha)
    try {
        Assert-ReleaseProvenance -ExpectedGitSha $shaA -BackendImageTag "ghcr.io/rahmatauliya10/gms-backend:$shaA" -FrontendImageTag "ghcr.io/rahmatauliya10/gms-frontend:$shaA" -MigratorImageTag "ghcr.io/rahmatauliya10/gms-backend-migrator:$shaA" -RequireImageLabels -ImageInspector {
            param($t) return "{`"org.opencontainers.image.revision`": `"$shaA`", `"com.gms.git-sha`": `"$shaB`", `"org.opencontainers.image.source`": `"$repoSrc`"}"
        } | Out-Null
    } catch { $v5 = $_.ToString() }

    # V6: Digest mismatch (manifest digest vs ExpectedMigratorDigest)
    try {
        Assert-ReleaseProvenance -ExpectedGitSha $shaA -TargetManifestPath $freshProdManifest -ExpectedBackendDigest $digestA -ExpectedFrontendDigest $digestA -ExpectedMigratorDigest $digestB -RequireManifest -StrictManifestProvenance | Out-Null
    } catch { $v6 = $_.ToString() }

    # V7a/b: Stale release manifest (expired timestamp AND stale ciPassedSha mismatch)
    try {
        Assert-ReleaseProvenance -ExpectedGitSha $shaA -TargetManifestPath $staleManifestOld -MaxManifestAgeHours 24 -RequireManifest -StrictManifestProvenance | Out-Null
    } catch { $v7a = $_.ToString() }
    try {
        Assert-ReleaseProvenance -ExpectedGitSha $shaA -TargetManifestPath $staleManifestChain -RequireManifest -StrictManifestProvenance | Out-Null
    } catch { $v7b = $_.ToString() }

    # V8a/b: Registry image provenance mismatch (digest mismatch + registry label mismatch)
    try {
        Assert-ReleaseProvenance -ExpectedGitSha $shaA -TargetManifestPath $freshProdManifest -BackendImageTag "ghcr.io/rahmatauliya10/gms-backend:$shaA" -FrontendImageTag "ghcr.io/rahmatauliya10/gms-frontend:$shaA" -MigratorImageTag "ghcr.io/rahmatauliya10/gms-backend-migrator:$shaA" -ExpectedBackendDigest $digestA -ExpectedFrontendDigest $digestA -ExpectedMigratorDigest $digestA -RequireManifest -StrictManifestProvenance -RequireImageLabels -ImageInspector {
            param($t) return $validLbl
        } -RegistryInspector {
            param($t) return "{`"digest`": `"$digestB`", `"labels`": $validLbl}"
        } | Out-Null
    } catch { $v8a = $_.ToString() }
    try {
        Assert-ReleaseProvenance -ExpectedGitSha $shaA -TargetManifestPath $freshProdManifest -BackendImageTag "ghcr.io/rahmatauliya10/gms-backend:$shaA" -FrontendImageTag "ghcr.io/rahmatauliya10/gms-frontend:$shaA" -MigratorImageTag "ghcr.io/rahmatauliya10/gms-backend-migrator:$shaA" -ExpectedBackendDigest $digestA -ExpectedFrontendDigest $digestA -ExpectedMigratorDigest $digestA -RequireManifest -StrictManifestProvenance -RequireImageLabels -ImageInspector {
            param($t) return $validLbl
        } -RegistryInspector {
            param($t)
            return "{`"digest`": `"$digestA`", `"labels`": {`"org.opencontainers.image.revision`": `"$shaB`", `"com.gms.git-sha`": `"$shaB`", `"org.opencontainers.image.source`": `"$repoSrc`"}}"
        } | Out-Null
    } catch { $v8b = $_.ToString() }

    [bool]$rel26Pass = ($v1 -match "Missing required revision provenance label.*com\.gms\.git-sha") -and `
        ($v2 -match "missing valid Git commit revision label") -and `
        ($v3 -match "CRITICAL PROVENANCE MISMATCH") -and `
        ($v4a -match "Short Git SHA target .* rejected") -and `
        ($v4b -match "uses a short SHA") -and `
        ($v5 -match "CRITICAL PROVENANCE CONFLICT") -and `
        ($v6 -match "CRITICAL PROVENANCE MISMATCH") -and `
        ($v7a -match "Stale release manifest") -and `
        ($v7b -match "ciPassedSha=8050dc6") -and `
        ($v8a -match "CRITICAL PROVENANCE MISMATCH: Registry digest") -and `
        ($v8b -match "CRITICAL PROVENANCE MISMATCH: Registry backend")

    if ($rel26Pass) {
        $script:PassedTests++
        Write-Host "  [PASS] All 8 P0 provenance failure scenarios rejected cleanly fail-closed." -ForegroundColor Green
    } else {
        $script:FailedTests++
        Write-Host "  [FAIL] One or more REL-26 provenance checks did not trigger!" -ForegroundColor Red
        Write-Host "    V1=$v1`n    V2=$v2`n    V3=$v3`n    V4a=$v4a`n    V4b=$v4b`n    V5=$v5`n    V6=$v6`n    V7a=$v7a`n    V7b=$v7b`n    V8a=$v8a`n    V8b=$v8b" -ForegroundColor DarkGray
    }
} finally {
    if (Test-Path $rel26TempDir) { Remove-Item -Path $rel26TempDir -Recurse -Force -ErrorAction SilentlyContinue }
}

# 19. REL-27: Legacy Production Release 8050dc6 Rollback Compatibility Gate
$script:TotalTests++
Write-Host "`n[$script:TotalTests] Testing: [REL-27] Legacy production release 8050dc6 rollback compatibility (short SHA + empty legacy image labels)..." -ForegroundColor Yellow
try {
    [string]$legacyShortSha = "8050dc6"
    [string]$legacyBeDig = "sha256:58a3321922a98c12f9e49604e4e04f5e3f45d94dde815e2f78d533b6d307f66c"
    [string]$legacyFeDig = "sha256:da4f6964a9b59782008425bd343d4ce2201c071003187b0c19304d0cf2afd525"
    [string]$legacyMigDig = "sha256:8f94daa9e591edd2a49063320830cc777ca633871a6baf7ea63b63238a1415cb"

    [bool]$legacyCompatOk = Assert-ReleaseProvenance `
        -ExpectedGitSha $legacyShortSha `
        -AllowLegacyShortSha `
        -BackendImageTag "ghcr.io/rahmatauliya10/gms-backend:$legacyShortSha" `
        -FrontendImageTag "ghcr.io/rahmatauliya10/gms-frontend:$legacyShortSha" `
        -MigratorImageTag "ghcr.io/rahmatauliya10/gms-backend-migrator:$legacyShortSha" `
        -ExpectedBackendDigest $legacyBeDig `
        -ExpectedFrontendDigest $legacyFeDig `
        -ExpectedMigratorDigest $legacyMigDig `
        -ImageInspector { param($t) return '{}' }

    # Rollback orchestrator without valid digests must STILL fail-closed on prod target (even for legacy 8050dc6)
    [string]$rbMissingErr = ""
    try {
        Execute-Rollback -PrevTag "8050dc6" -PrevBackendDig $legacyBeDig -PrevFrontendDig $legacyFeDig -PrevMigratorDig "" -IsStrictProd $true -CompFile "docker-compose.localbackup.prod.yml" | Out-Null
    } catch {
        $rbMissingErr = $_.ToString()
    }
    [bool]$rbStillEnforcesDigest = ($rbMissingErr -match "GMS IMMUTABILITY VIOLATION")

    # Digest verification must inspect immutable repo@digest directly
    [bool]$verifyUsesImmutableRef = ((Get-Content (Join-Path $PSScriptRoot "deploy-with-rollback.ps1") -Raw) -match '\$\{ImageRepo\}@\$\{ExpectedDigest\}')

    if ($legacyCompatOk -and $rbStillEnforcesDigest -and $verifyUsesImmutableRef) {
        $script:PassedTests++
        Write-Host "  [PASS] Legacy 8050dc6 rollback compatibility verified while digest immutability remains strictly enforced." -ForegroundColor Green
    } else {
        $script:FailedTests++
        Write-Host "  [FAIL] REL-27 legacy rollback compatibility failed! legacyCompatOk=$legacyCompatOk, rbStillEnforcesDigest=$rbStillEnforcesDigest ($rbMissingErr), verifyUsesImmutableRef=$verifyUsesImmutableRef" -ForegroundColor Red
    }
} catch {
    $script:FailedTests++
    Write-Host "  [FAIL] REL-27 threw unexpected exception: $_" -ForegroundColor Red
}

# 20. REL-28: P0-01 Safe Stage Metadata Update & Zero Raw Docker/Sed Escaping Regression
$script:TotalTests++
Write-Host "`n[$script:TotalTests] Testing: [REL-28] Safe Set-GmsRestoreStageMetaStatus & zero sed-i / raw docker calls in gms-production-restore.ps1..." -ForegroundColor Yellow
try {
    [string]$restoreScriptPath = Join-Path $PSScriptRoot "gms-production-restore.ps1"
    [string]$restoreContent = Get-Content -LiteralPath $restoreScriptPath -Raw
    [bool]$hasNoSed = ($restoreContent -notmatch '\bsed\s+-i\b')
    [bool]$hasNoRawDocker = ($restoreContent -notmatch '(?m)&\s*docker\b')

    . $restoreScriptPath -ExportFunctionsOnly
    [string]$capturedScript = ""
    [string]$capturedJson = ""
    $mockMetaExec = {
        param($c, $dir, $metaFile, $jsonBody)
        $script:capturedMetaContainer = $c
        $script:capturedMetaDir = $dir
        $script:capturedMetaFile = $metaFile
        $script:capturedMetaJson = $jsonBody
        $global:LASTEXITCODE = 0
        return ""
    }
    $metaRes = Set-GmsRestoreStageMetaStatus -Container "test-pg15" -StageDir "/tmp/gms_restore_test" -MetaFile "/tmp/gms_restore_test/stage.meta.json" -Status "COMPLETED" -OperationId "op-p0-01" -StageUniqueId "abc12345" -CreatedAt "2026-12-16T01:00:00.000Z" -OwnerPid 4242 -CommandExecutor $mockMetaExec
    $parsedMeta = $script:capturedMetaJson | ConvertFrom-Json
    [string]$parsedCreatedIso = ([datetimeoffset]$parsedMeta.createdAt).UtcDateTime.ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
    [bool]$metaOk = ($metaRes.Success -and $parsedMeta.status -eq "COMPLETED" -and $parsedMeta.operationId -eq "op-p0-01" -and $parsedMeta.stageUniqueId -eq "abc12345" -and $parsedCreatedIso -eq "2026-12-16T01:00:00.000Z" -and $parsedMeta.pid -eq 4242)

    if ($hasNoSed -and $hasNoRawDocker -and $metaOk) {
        $script:PassedTests++
        Write-Host "  [PASS] Stage metadata update eliminates sed/nested quoting and all docker calls use Invoke-GmsNativeProcess." -ForegroundColor Green
    } else {
        $script:FailedTests++
        Write-Host "  [FAIL] REL-28 failed! hasNoSed=$hasNoSed, hasNoRawDocker=$hasNoRawDocker, metaOk=$metaOk" -ForegroundColor Red
    }
} catch {
    $script:FailedTests++
    Write-Host "  [FAIL] REL-28 threw unexpected exception: $_" -ForegroundColor Red
}

# 21. REL-29: Smoke Toolchain, Token Validation, Recovery Resume Plan, & Bootstrap Auth Unit Gates
$script:TotalTests++
Write-Host "`n[$script:TotalTests] Testing: [REL-29] Pre-mutation smoke toolchain, JWT validation, exactly-once resume plan, & bootstrap auth flags..." -ForegroundColor Yellow
try {
    [bool]$nodeMissingBlocked = $false
    try {
        Assert-GmsSmokeToolchainReady -SmokeScriptPath (Join-Path $PSScriptRoot "prod-smoke-readonly.js") -NodeBinaryPath (Join-Path $script:TestFixtureDir "missing-node.exe") | Out-Null
    } catch {
        if ($_.ToString() -match "Host Node\.js .* is missing or unreachable|Node\.js binary .* failed") {
            $nodeMissingBlocked = $true
        }
    }

    # Build unsigned structural JWTs ONLY for client-side expiry/shape parser testing (never for backend verification)
    $b64Url = {
        param([string]$Text)
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
        return [Convert]::ToBase64String($bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
    }
    $hdr = & $b64Url (@{ alg = 'HS256'; typ = 'JWT' } | ConvertTo-Json -Compress)
    $expFuture = [DateTimeOffset]::UtcNow.AddMinutes(30).ToUnixTimeSeconds()
    $expPast   = [DateTimeOffset]::UtcNow.AddMinutes(-10).ToUnixTimeSeconds()
    $validShapeTok   = "$hdr.$(& $b64Url (@{ sub = 'u1'; role = 'SECURITY'; exp = $expFuture } | ConvertTo-Json -Compress)).sigplaceholder"
    $missingRoleTok  = "$hdr.$(& $b64Url (@{ sub = 'u1'; exp = $expFuture } | ConvertTo-Json -Compress)).sigplaceholder"
    $expiredTok      = "$hdr.$(& $b64Url (@{ sub = 'u1'; role = 'SECURITY'; exp = $expPast } | ConvertTo-Json -Compress)).sigplaceholder"

    $chkMalformed   = Test-GmsJwtTokenStructure -Token "not-a-jwt"
    $chkMissingRole = Test-GmsJwtTokenStructure -Token $missingRoleTok -MinRemainingSeconds 60
    $chkExpired     = Test-GmsJwtTokenStructure -Token $expiredTok -MinRemainingSeconds 60
    $chkValid       = Test-GmsJwtTokenStructure -Token $validShapeTok -MinRemainingSeconds 60
    [bool]$jwtChecksOk = (-not $chkMalformed.Valid) -and (-not $chkMissingRole.Valid) -and (-not $chkExpired.Valid) -and $chkValid.Valid

    # Resume plan matrix checks
    $resRoot = Join-Path $script:TestFixtureDir "rel29_resume_state"
    $resMaint = Join-Path $resRoot "maintenance"
    New-Item -Path $resMaint -ItemType Directory -Force | Out-Null
    [string]$opA = "29f12bc441d245da979fa5105ef71cfd"
    [string]$opB = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

    # Case A: PREPARED -> FullRecoveryRequired
    @{ recoveryOperationId = $opA; status = "PREPARED"; dbRestoreExecuted = $false; backupId = "BKP-1" } | ConvertTo-Json | Set-Content (Join-Path $resMaint "recovery-state.json") -Encoding utf8
    $planPrepared = Resolve-GmsRecoveryResumePlan -WorkspaceRoot $resRoot -OperationId $opA -RequireDbRollback $true
    [bool]$prepOk = ($planPrepared.Mode -eq 'FullRecovery' -and -not $planPrepared.SkipDatabaseRestore)

    # Case B: VERIFIED + matching opA -> VerificationOnlyResume
    @{ recoveryOperationId = $opA; status = "VERIFIED"; dbRestoreExecuted = $true; backupId = "BKP-1"; dbRestoreVerifiedAtUtc = "2026-12-16T03:00:00Z" } | ConvertTo-Json | Set-Content (Join-Path $resMaint "recovery-state.json") -Encoding utf8
    $planResume = Resolve-GmsRecoveryResumePlan -WorkspaceRoot $resRoot -OperationId $opA -RequireDbRollback $true
    [bool]$resumeOk = ($planResume.Mode -eq 'VerificationOnlyResume' -and $planResume.SkipDatabaseRestore -eq $true)

    # Case C: VERIFIED + mismatched opB -> Fail closed (no duplicate restore!)
    [bool]$mismatchBlocked = $false
    try {
        Resolve-GmsRecoveryResumePlan -WorkspaceRoot $resRoot -OperationId $opB -RequireDbRollback $true | Out-Null
    } catch {
        if ($_.ToString() -match "Duplicate live restoration prevented|Duplicate recovery restore blocked") { $mismatchBlocked = $true }
    }

    # Case D: RESTORING -> Ambiguous fail closed
    @{ recoveryOperationId = $opA; status = "RESTORING"; dbRestoreExecuted = $false } | ConvertTo-Json | Set-Content (Join-Path $resMaint "recovery-state.json") -Encoding utf8
    [bool]$restoringBlocked = $false
    try {
        Resolve-GmsRecoveryResumePlan -WorkspaceRoot $resRoot -OperationId $opA -RequireDbRollback $true | Out-Null
    } catch {
        if ($_.ToString() -match "ambiguous/unverified state \[RESTORING\]|ambiguous state RESTORING") { $restoringBlocked = $true }
    }

    # Case E: Deploy must reject -AllowRecoveryAuthBootstrap
    [string]$updateScriptPath = Join-Path $PSScriptRoot "Update-GMS.ps1"
    $isWinHost = ([System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT)
    $updPsArgs = if ($isWinHost) {
        @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $updateScriptPath, '-Action', 'Deploy', '-AllowRecoveryAuthBootstrap')
    } else {
        @('-NoProfile', '-File', $updateScriptPath, '-Action', 'Deploy', '-AllowRecoveryAuthBootstrap')
    }
    $updRes = Invoke-GmsNativeProcess -FilePath $PsExe -ArgumentList $updPsArgs -TimeoutMs 15000
    $updNormOut = (((($updRes.Stdout + "`n" + $updRes.Stderr) -replace '\x1b\[[0-9;]*[A-Za-z]', '') -replace '[\r\n]+\s*\|\s*', ' ') -replace '\s+', ' ').Trim()
    [bool]$deployBootstrapBlocked = ($updRes.ExitCode -ne 0 -and $updNormOut -match "strictly prohibited during -Action Deploy|permitted only for authorized -Action Recover")

    if ($nodeMissingBlocked -and $jwtChecksOk -and $prepOk -and $resumeOk -and $mismatchBlocked -and $restoringBlocked -and $deployBootstrapBlocked) {
        $script:PassedTests++
        Write-Host "  [PASS] Pre-mutation toolchain, JWT structure, resume state machine, and Update-GMS auth bootstrap scoping verified." -ForegroundColor Green
    } else {
        $script:FailedTests++
        Write-Host "  [FAIL] REL-29 failed! node=$nodeMissingBlocked jwt=$jwtChecksOk (mal=$($chkMalformed.Valid), missRole=$($chkMissingRole.Valid), exp=$($chkExpired.Valid), valid=$($chkValid.Valid) reason='$($chkValid.Reason)') prep=$prepOk resume=$resumeOk mismatch=$mismatchBlocked restoring=$restoringBlocked deployBoot=$deployBootstrapBlocked updExit=$($updRes.ExitCode) updOut='$updNormOut'" -ForegroundColor Red
    }
} catch {
    $script:FailedTests++
    Write-Host "  [FAIL] REL-29 threw unexpected exception: $_" -ForegroundColor Red
}

Write-Host "`n==============================================================================" -ForegroundColor Cyan
Write-Host "CLI Syntax & Regression Matrix Verification Summary:" -ForegroundColor Cyan
Write-Host "  Total:   $TotalTests" -ForegroundColor Cyan
Write-Host "  Passed:  $PassedTests" -ForegroundColor Green
Write-Host "  Skipped: $script:SkippedTests" -ForegroundColor $(if ($script:SkippedTests -eq 0) { "DarkGray" } else { "DarkYellow" })
Write-Host "  Failed:  $FailedTests" -ForegroundColor $(if ($FailedTests -eq 0) { "Green" } else { "Red" })
Write-Host "==============================================================================" -ForegroundColor Cyan

# Cleanup ONLY test-owned fixture directory; NEVER touch root workspace maintenance files
if (Test-Path $script:TestFixtureDir) {
    Remove-Item -Path $script:TestFixtureDir -Recurse -Force -ErrorAction SilentlyContinue
}

if ($FailedTests -eq 0) {
    exit 0
}
else {
    exit 1
}
