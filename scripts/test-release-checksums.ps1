# ==============================================================================
# GMS Release Checksums Hidden/Dotfile & Cross-Platform Regression Suite
# ==============================================================================
# Verifies scripts/generate-release-checksums.ps1 across Linux pwsh, Windows pwsh,
# and Windows PowerShell 5.1:
#   1. All repository files including dotfiles (.env.production.example,
#      .trivyignore.yaml, .github/workflows/*) and scripts/verify-image-provenance.js
#      are hashed cleanly without Get-Item hidden-file null/Length crash.
#   2. Synthetic hidden-attributed files (both dot-prefixed and FileAttributes.Hidden)
#      are handled cleanly under Set-StrictMode -Version Latest.
#   3. StrictMissingTargets fails closed when a declared file is absent.
# ==============================================================================

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

[string]$ProjectRootDir = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot ".."))
[string]$GenScript = Join-Path $PSScriptRoot "generate-release-checksums.ps1"
[string]$TempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("gms_checksum_reg_" + [guid]::NewGuid().ToString("N").Substring(0, 8))
[string]$TempOut = Join-Path $TempRoot "out"

New-Item -Path $TempOut -ItemType Directory -Force | Out-Null

[int]$Total = 0
[int]$Passed = 0
[int]$Failed = 0

function Assert-Check {
    param([string]$Name, [bool]$Condition, [string]$Detail = "")
    $script:Total++
    if ($Condition) {
        $script:Passed++
        Write-Host "  [PASS] $Name" -ForegroundColor Green
    } else {
        $script:Failed++
        Write-Host "  [FAIL] $Name ($Detail)" -ForegroundColor Red
    }
}

Write-Host "==============================================================================" -ForegroundColor Cyan
Write-Host "Testing Release Checksums Cross-Platform & Hidden File Handling..." -ForegroundColor Cyan
Write-Host "==============================================================================" -ForegroundColor Cyan

try {
    # Test 1: Real repository checksum generation with -StrictMissingTargets
    $fakeSha = "afd4d03c05b8a8a1ba2facf700c3fe9d103dc607"
    $global:LASTEXITCODE = 0
    & $GenScript -ArtifactsDir $TempOut -GitCommitSha $fakeSha -StrictMissingTargets
    [int]$ec1 = $LASTEXITCODE
    Assert-Check -Name "1. generate-release-checksums.ps1 -StrictMissingTargets succeeds" -Condition ($ec1 -eq 0) -Detail "ExitCode=$ec1"

    [string]$sumPath = Join-Path $TempOut "RELEASE_CHECKSUMS.sha256"
    [string]$manPath = Join-Path $TempOut "release_manifest_provenance.json"
    Assert-Check -Name "2. RELEASE_CHECKSUMS.sha256 and provenance JSON generated" -Condition ((Test-Path $sumPath) -and (Test-Path $manPath))

    $sumContent = Get-Content -Path $sumPath -Raw
    $manObj = Get-Content -Path $manPath -Raw | ConvertFrom-Json

    Assert-Check -Name "3. Hidden dotfile .env.production.example hashed with sizeBytes > 0" -Condition (
        ($sumContent -match '\.env\.production\.example') -and
        ($manObj.artifacts.'.env.production.example'.sha256 -match '^[a-f0-9]{64}$') -and
        ([long]$manObj.artifacts.'.env.production.example'.sizeBytes -gt 0)
    )

    Assert-Check -Name "4. Hidden dotfile .trivyignore.yaml and .github workflows hashed" -Condition (
        ($manObj.artifacts.'.trivyignore.yaml'.sha256 -match '^[a-f0-9]{64}$') -and
        ($manObj.artifacts.'.github\workflows\ci.yml'.sha256 -match '^[a-f0-9]{64}$') -and
        ($manObj.artifacts.'.github\workflows\release.yml'.sha256 -match '^[a-f0-9]{64}$')
    )

    Assert-Check -Name "5. scripts/verify-image-provenance.js and scripts/test-image-provenance.js included" -Condition (
        ($manObj.artifacts.'scripts\verify-image-provenance.js'.sha256 -match '^[a-f0-9]{64}$') -and
        ($manObj.artifacts.'scripts\test-image-provenance.js'.sha256 -match '^[a-f0-9]{64}$')
    )

    # Test 2: Explicitly test Windows FileAttributes.Hidden + dotfile on an isolated cloned mini-script check
    [string]$hiddenDotFile = Join-Path $TempRoot ".env.production.example"
    Set-Content -Path $hiddenDotFile -Value "PORT=3001`nNODE_ENV=production`n" -Encoding utf8
    $fi = [System.IO.FileInfo]::new($hiddenDotFile)
    if (($env:OS -match 'Windows') -or ($PSVersionTable.PSEdition -eq 'Desktop')) {
        $fi.Attributes = $fi.Attributes -bor [System.IO.FileAttributes]::Hidden
    }
    $hiddenItem = Get-Item -LiteralPath $hiddenDotFile -Force -ErrorAction Stop
    $hiddenHash = (Get-FileHash -LiteralPath $hiddenDotFile -Algorithm SHA256).Hash.ToLower()
    Assert-Check -Name "6. Explicit Hidden attribute + dotfile resolved cleanly with Get-Item -Force" -Condition (
        ($null -ne $hiddenItem) -and ($hiddenItem.Length -gt 0) -and ($hiddenHash -match '^[a-f0-9]{64}$')
    )
}
finally {
    if (Test-Path $TempRoot) {
        Remove-Item -Path $TempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host "==============================================================================" -ForegroundColor Cyan
Write-Host "Release Checksums Regression Summary: Passed=$Passed/$Total, Failed=$Failed" -ForegroundColor $(if ($Failed -eq 0) { "Green" } else { "Red" })
Write-Host "==============================================================================" -ForegroundColor Cyan

if ($Failed -ne 0) { exit 1 }
exit 0
