# ==============================================================================
# GMS Production Existing Database Role & Ownership Reconciliation (P0-01 -> P0-08)
# ==============================================================================
# Purpose: Upgrades and reconciles an existing production PostgreSQL database:
#   1. Validates that 5 database passwords are pairwise distinct
#   2. Creates or normalizes roles (gms_owner, gms_app, gms_backup, restore_operator)
#   3. Revokes unexpected role memberships
#   4. Reassigns ownership of application objects in schema public to gms_owner
#   5. Revokes CREATE on public from PUBLIC, gms_app, gms_backup
#   6. Grants DML to gms_app and read-only to gms_backup
#   7. Configures FOR ROLE gms_owner default privileges
# ==============================================================================

param(
    [Parameter(Mandatory = $false)]
    [string]$Container = "gate-system-postgres",

    [Parameter(Mandatory = $false)]
    [string]$Database = "gms",

    [Parameter(Mandatory = $false)]
    [string]$PostgresUser = "postgres",

    [Parameter(Mandatory = $false)]
    [string]$PostgresPassword = $env:POSTGRES_PASSWORD,

    [Parameter(Mandatory = $false)]
    [string]$OwnerUser = "gms_owner",

    [Parameter(Mandatory = $false)]
    [string]$OwnerPassword = $env:GMS_OWNER_PASSWORD,

    [Parameter(Mandatory = $false)]
    [string]$AppUser = "gms_app",

    [Parameter(Mandatory = $false)]
    [string]$AppPassword = $env:GMS_APP_PASSWORD,

    [Parameter(Mandatory = $false)]
    [string]$BackupUser = "gms_backup",

    [Parameter(Mandatory = $false)]
    [string]$BackupPassword = $env:GMS_BACKUP_PASSWORD,

    [Parameter(Mandatory = $false)]
    [string]$RestoreUser = "restore_operator",

    [Parameter(Mandatory = $false)]
    [string]$RestorePassword = $env:GMS_RESTORE_PASSWORD,

    [Parameter(Mandatory = $false)]
    [string]$SqlScriptPath = "",

    [Parameter(Mandatory = $false)]
    [string]$DockerBinary = "docker"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$WorkspaceRoot = (Resolve-Path "$PSScriptRoot\..").Path
if (-not $SqlScriptPath) {
    $SqlScriptPath = Join-Path $WorkspaceRoot "deploy/postgres/reconcile-existing-role-privileges.sql"
}

if (-not (Test-Path $SqlScriptPath)) {
    throw "Reconciliation SQL script not found at [$SqlScriptPath]"
}

Write-Host "==============================================================================" -ForegroundColor Cyan
Write-Host " GMS Production Database Role & Ownership Reconciliation (P0-01 -> P0-08)" -ForegroundColor Cyan
Write-Host "==============================================================================" -ForegroundColor Cyan

# 1. Validate Secret Distinctness
$passwords = @{
    "POSTGRES_PASSWORD"    = $PostgresPassword
    "GMS_OWNER_PASSWORD"   = $OwnerPassword
    "GMS_APP_PASSWORD"     = $AppPassword
    "GMS_BACKUP_PASSWORD"  = $BackupPassword
    "GMS_RESTORE_PASSWORD" = $RestorePassword
}

foreach ($kv in $passwords.GetEnumerator()) {
    if ([string]::IsNullOrWhiteSpace($kv.Value)) {
        throw "RECONCILIATION ERROR: Secret [$($kv.Key)] is required and cannot be empty!"
    }
}

$uniqueValues = @($passwords.Values | Select-Object -Unique)
if ($uniqueValues.Count -ne 5) {
    throw "PAIRWISE DISTINCT INVARIANT VIOLATION: Database passwords must all be pairwise distinct! Found duplicate secrets across roles."
}
Write-Host "Step 1: Invariant 0 (5 Pairwise-Distinct Secrets) verified [PASS]" -ForegroundColor Green

# 2. Execute reconciliation SQL via Invoke-GmsNativeProcess (zero raw PGPASSWORD leak)
Import-Module (Join-Path $PSScriptRoot "runtime\Gms.Runtime.Common.psm1") -Force -DisableNameChecking
Write-Host "Step 2: Executing reconciliation SQL script against [$Database] on [$Container]..." -ForegroundColor Cyan

$sqlContent = Get-Content -Path $SqlScriptPath -Raw
$escSqlLiteral = {
    param([string]$Val)
    return "'" + ($Val -replace "'", "''") + "'"
}

# Pass parameters safely using psql session settings on stdin (never logged)
$setCommands = @"
SET gms.owner_user = $(& $escSqlLiteral $OwnerUser);
SET gms.owner_password = $(& $escSqlLiteral $OwnerPassword);
SET gms.app_user = $(& $escSqlLiteral $AppUser);
SET gms.app_password = $(& $escSqlLiteral $AppPassword);
SET gms.backup_user = $(& $escSqlLiteral $BackupUser);
SET gms.backup_password = $(& $escSqlLiteral $BackupPassword);
SET gms.restore_user = $(& $escSqlLiteral $RestoreUser);
SET gms.restore_password = $(& $escSqlLiteral $RestorePassword);
"@

$combinedSql = "$setCommands`n$sqlContent`n"
$pgExecEnv = @{ PGPASSWORD = $PostgresPassword }
$res = Invoke-GmsNativeProcess -FilePath $DockerBinary -ArgumentList @('exec', '-i', $Container, 'psql', '-v', 'ON_ERROR_STOP=1', '-U', $PostgresUser, '-d', $Database) -Environment $pgExecEnv -StandardInput $combinedSql -TimeoutMs 60000 -RequireCompleteStandardInput

if ($res.ExitCode -ne 0 -or (-not [string]::IsNullOrWhiteSpace($res.StdinError))) {
    $safeErr = ConvertTo-GmsRedactedDiagnostic -Text ($res.Stdout + "`n" + $res.Stderr + "`n" + $res.StdinError)
    Write-Host $safeErr -ForegroundColor Red
    throw "DATABASE ROLE RECONCILIATION FAILED (Exit code: $($res.ExitCode))"
}

if (-not [string]::IsNullOrWhiteSpace($res.Stdout)) {
    Write-Host (ConvertTo-GmsRedactedDiagnostic -Text $res.Stdout) -ForegroundColor Gray
}
Write-Host "Step 3: Database Role & Ownership Reconciliation Completed Successfully [PASS]" -ForegroundColor Green
Write-Host "==============================================================================" -ForegroundColor Green
exit 0
