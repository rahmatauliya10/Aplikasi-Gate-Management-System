#Requires -Version 5.1
<#
.SYNOPSIS
    Hardened FMS-SKD recovery authorization wrapper around Update-GMS.ps1 -Action Recover.
.DESCRIPTION
    Revalidates production identity and durable ledgers before enabling GMS_RESTORE_ALLOWED,
    permits authorization ONLY for FullRecovery (never VerificationOnlyResume), prompts
    credentials securely, requires explicit operator confirmation, prints emergency cleanup
    instructions, and unconditionally revokes & verifies GMS_RESTORE_ALLOWED = FALSE in a
    try/finally block even if the recovery entry point exits early or throws.
#>
param(
    [Parameter(Mandatory = $false)]
    [string]$ControlPlaneRoot = '',

    [Parameter(Mandatory = $true)]
    [string]$StateRoot,

    [Parameter(Mandatory = $true)]
    [string]$RuntimeSpecPath,

    [Parameter(Mandatory = $true)]
    [string]$EnvFilePath,

    [Parameter(Mandatory = $true)]
    [string]$ProjectName,

    [Parameter(Mandatory = $false)]
    [ValidateSet('DockerCli', 'Compose')]
    [string]$RuntimeMode = 'DockerCli',

    [Parameter(Mandatory = $false)]
    [string]$ExpectedEnvironmentId = 'GMS-PROD-FMS-SKD',

    [Parameter(Mandatory = $true)]
    [string]$ExpectedInstallationUuid,

    [Parameter(Mandatory = $true)]
    [string]$ExpectedOperationId,

    [Parameter(Mandatory = $true)]
    [string]$ExpectedBackupId,

    [Parameter(Mandatory = $false)]
    [string]$ExpectedPreviousReleaseSha = '8050dc63c1ac0396f872a5ed9632d64198ecb0cc',

    [Parameter(Mandatory = $false)]
    [string]$PgContainerName = '',

    [Parameter(Mandatory = $false)]
    [string]$PgDatabase = '',

    [Parameter(Mandatory = $false)]
    [PSCredential]$Credential = $null,

    [Parameter(Mandatory = $false)]
    [string]$ConfirmPhrase = '',

    [Parameter(Mandatory = $false)]
    [switch]$AllowNonProductionForTest,

    [Parameter(Mandatory = $false)]
    [string]$UpdateScriptPath = '',

    [Parameter(Mandatory = $false)]
    [scriptblock]$DbExecutor = $null
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

if ([string]::IsNullOrWhiteSpace($ControlPlaneRoot)) {
    $ControlPlaneRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
}
if ([string]::IsNullOrWhiteSpace($UpdateScriptPath)) {
    $UpdateScriptPath = Join-Path $ControlPlaneRoot 'scripts\Update-GMS.ps1'
}

if (-not $AllowNonProductionForTest) {
    if ($PSVersionTable.PSVersion.Major -ne 5 -or $PSVersionTable.PSVersion.Minor -ne 1) {
        throw "Production recovery wrapper requires Windows PowerShell 5.1 (detected $($PSVersionTable.PSVersion))."
    }
}

Import-Module (Join-Path $ControlPlaneRoot 'scripts\runtime\Gms.Runtime.Common.psm1') -Force -DisableNameChecking

function Invoke-WrapperPgSql {
    param(
        [Parameter(Mandatory = $true)][string]$Sql,
        [Parameter(Mandatory = $true)][string]$ContainerName,
        [Parameter(Mandatory = $true)][string]$PgUser,
        [Parameter(Mandatory = $true)][string]$PgPass,
        [Parameter(Mandatory = $true)][string]$DbName
    )
    if ($null -ne $DbExecutor) {
        return (& $DbExecutor $Sql)
    }
    $envMap = @{}
    if (-not [string]::IsNullOrWhiteSpace($PgPass)) {
        $envMap['PGPASSWORD'] = $PgPass
    }
    $res = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @(
        'exec', '-i', $ContainerName,
        'psql', '-h', '127.0.0.1', '-U', $PgUser, '-d', $DbName,
        '-t', '-A', '-v', 'ON_ERROR_STOP=1'
    ) -Environment $envMap -StandardInput ($Sql + "`n") -TimeoutMs 20000 -RequireCompleteStandardInput
    if ($res.ExitCode -ne 0) {
        throw "PostgreSQL query failed (exit=$($res.ExitCode)): $($res.Stderr.Trim())"
    }
    return $res.Stdout.Trim()
}

# 1. Pre-authorization file & spec checks (read-only)
if (-not (Test-Path -LiteralPath $UpdateScriptPath -PathType Leaf)) {
    throw "Recovery entry point not found: '$UpdateScriptPath'."
}
if (-not (Test-Path -LiteralPath $RuntimeSpecPath -PathType Leaf)) {
    throw "Runtime spec not found: '$RuntimeSpecPath'."
}
if (-not (Test-Path -LiteralPath $EnvFilePath -PathType Leaf)) {
    throw "Env file not found: '$EnvFilePath'."
}
foreach ($marker in @(
    (Join-Path $StateRoot 'maintenance.flag'),
    (Join-Path $StateRoot 'maintenance\active'),
    (Join-Path $StateRoot 'maintenance\runtime-ledger.json'),
    (Join-Path $StateRoot 'maintenance\recovery-state.json')
)) {
    if (-not (Test-Path -LiteralPath $marker -PathType Leaf)) {
        throw "Required recovery state/maintenance file missing: '$marker'."
    }
}

$spec = Import-GmsRuntimeSpecification -SpecPath $RuntimeSpecPath -WorkspaceRoot $StateRoot
if ([string]$spec['projectName'] -ne $ProjectName) {
    throw "ProjectName mismatch: spec='$($spec['projectName'])', operator='$ProjectName'."
}
if ([string]$spec['environmentId'] -ne $ExpectedEnvironmentId) {
    throw "EnvironmentId mismatch: spec='$($spec['environmentId'])', expected='$ExpectedEnvironmentId'."
}

$dotEnv = Read-GmsDotEnv -EnvFilePath $EnvFilePath
$pgUser = if ($dotEnv.Contains('POSTGRES_USER') -and -not [string]::IsNullOrWhiteSpace([string]$dotEnv['POSTGRES_USER'])) { [string]$dotEnv['POSTGRES_USER'] } else { 'postgres' }
$pgPass = if ($dotEnv.Contains('POSTGRES_PASSWORD')) { [string]$dotEnv['POSTGRES_PASSWORD'] } else { '' }
$resolvedPgContainer = if (-not [string]::IsNullOrWhiteSpace($PgContainerName)) {
    $PgContainerName
} elseif ($spec.Contains('services') -and $spec['services'].Contains('postgres')) {
    [string]$spec['services']['postgres']['containerName']
} else {
    throw "Unable to resolve PostgreSQL container name from spec or -PgContainerName."
}
$resolvedPgDb = if (-not [string]::IsNullOrWhiteSpace($PgDatabase)) {
    $PgDatabase
} elseif ($dotEnv.Contains('POSTGRES_DB') -and -not [string]::IsNullOrWhiteSpace([string]$dotEnv['POSTGRES_DB'])) {
    [string]$dotEnv['POSTGRES_DB']
} else {
    'gms'
}

if (-not $AllowNonProductionForTest) {
    if ($resolvedPgDb -ne 'gms') {
        throw "Production wrapper requires database 'gms' unless -AllowNonProductionForTest is set (got '$resolvedPgDb')."
    }
}

# 2. Durable ledger & recovery-state consistency verification
try {
    $ledger = Get-Content -Raw -LiteralPath (Join-Path $StateRoot 'maintenance\runtime-ledger.json') | ConvertFrom-Json
    $recState = Get-Content -Raw -LiteralPath (Join-Path $StateRoot 'maintenance\recovery-state.json') | ConvertFrom-Json
} catch {
    throw "STOP: Corrupted runtime-ledger.json or recovery-state.json: $($_.Exception.Message)"
}

if (-not $ledger -or -not $recState) {
    throw "STOP: Empty or missing runtime-ledger.json / recovery-state.json."
}
if ($ledger.phase -in @('COMPLETED', 'ROLLBACK_COMPLETED')) {
    throw "STOP: Runtime ledger already reached terminal phase '$($ledger.phase)'. Do not re-run recovery."
}
if ([string]$ledger.operationId -ne $ExpectedOperationId) {
    throw "STOP: runtime-ledger operationId mismatch (ledger='$($ledger.operationId)', ticket='$ExpectedOperationId')."
}
if ([string]$ledger.dbInstallationUuid -ne $ExpectedInstallationUuid) {
    throw "STOP: runtime-ledger installationUuid mismatch (ledger='$($ledger.dbInstallationUuid)', ticket='$ExpectedInstallationUuid')."
}
if (-not ($ledger.migrationStarted -is [bool]) -or -not [bool]$ledger.migrationStarted) {
    throw "STOP: runtime-ledger migrationStarted is not true; full recovery wrapper applies only to migration-started rollback."
}
$targetShort = $ExpectedPreviousReleaseSha.Substring(0, 7)
if ([string]$ledger.previousReleaseSha -notin @($ExpectedPreviousReleaseSha, $targetShort)) {
    throw "STOP: Wrong previousReleaseSha in runtime-ledger ('$($ledger.previousReleaseSha)')."
}
if (-not $ledger.rollbackManifestPath -or -not (Test-Path -LiteralPath $ledger.rollbackManifestPath -PathType Leaf)) {
    throw "STOP: Bound rollbackManifestPath missing ('$($ledger.rollbackManifestPath)')."
}
$actualManifestSha = (Get-FileHash -LiteralPath $ledger.rollbackManifestPath -Algorithm SHA256).Hash.ToLowerInvariant()
if ($actualManifestSha -ne ([string]$ledger.rollbackManifestSha256).ToLowerInvariant()) {
    throw "STOP: Backup manifest SHA-256 mismatch (expected='$($ledger.rollbackManifestSha256)', actual='$actualManifestSha')."
}
$manifest = Get-Content -Raw -LiteralPath $ledger.rollbackManifestPath | ConvertFrom-Json
if ([string]$manifest.backupId -ne $ExpectedBackupId -or
    [string]$manifest.installationUuid -ne $ExpectedInstallationUuid -or
    [string]$manifest.environmentId -ne $ExpectedEnvironmentId -or
    [string]$recState.backupId -ne $ExpectedBackupId) {
    throw "STOP: Backup/ticket binding mismatch across manifest, recovery-state, and ticket."
}
if (-not ($recState.dbRestoreExecuted -is [bool]) -or [string]::IsNullOrWhiteSpace([string]$recState.recoveryOperationId)) {
    throw "STOP: Incomplete recovery-state.json (missing dbRestoreExecuted boolean or recoveryOperationId)."
}
if ([string]$recState.status -in @('RESTORING', 'RESTORED', 'UPLOADS_PROMOTING')) {
    throw "STOP: Recovery state is ambiguous/incomplete ('$($recState.status)'). Neither FullRecovery nor VerificationOnlyResume is permitted without forensic reconciliation."
}

$hasDbRestoreVerifiedCheckpoint = $false
if ($ledger.PSObject.Properties['checkpoints'] -and $null -ne $ledger.checkpoints -and $ledger.checkpoints.PSObject.Properties['dbRestoreVerified']) {
    $hasDbRestoreVerifiedCheckpoint = [bool]$ledger.checkpoints.dbRestoreVerified
}

[string]$permittedMode = ''
if ([string]$recState.status -eq 'PREPARED' -and
    (-not [bool]$recState.dbRestoreExecuted) -and
    [string]$ledger.phase -eq 'FAILED' -and
    (-not $hasDbRestoreVerifiedCheckpoint)) {
    $permittedMode = 'FullRecovery'
} elseif ([string]$recState.status -eq 'VERIFIED' -and
    [bool]$recState.dbRestoreExecuted -and
    [string]$recState.recoveryOperationId -eq $ExpectedOperationId -and
    (-not ($ledger.phase -in @('COMPLETED', 'ROLLBACK_COMPLETED', '')))) {
    $permittedMode = 'VerificationOnlyResume'
} else {
    throw "STOP: Recovery state combination is inconsistent or ambiguous (recState=$($recState.status), dbRestoreExecuted=$($recState.dbRestoreExecuted), ledgerPhase=$($ledger.phase))."
}

[void](Assert-GmsRecoveryLedgerBinding `
    -Ledger $ledger `
    -RuntimeSpecPath $RuntimeSpecPath `
    -OperatorExpectedInstallationUuid $ExpectedInstallationUuid `
    -OperatorPreviousReleaseTag $ledger.previousReleaseSha `
    -OperatorRollbackManifestPath $ledger.rollbackManifestPath)

$plan = Resolve-GmsRecoveryResumePlan `
    -WorkspaceRoot $StateRoot `
    -OperationId $ExpectedOperationId `
    -RollbackManifestPath $ledger.rollbackManifestPath `
    -RequireDbRollback $true

if ($plan.Mode -ne $permittedMode -or ([bool]$plan.SkipDatabaseRestore -ne ($permittedMode -eq 'VerificationOnlyResume'))) {
    throw "STOP: Wrapper mode '$permittedMode' disagrees with orchestrator plan '$($plan.Mode)'."
}

# 3. Revalidate live PostgreSQL identity & GMS_RESTORE_ALLOWED immediately before authorization
[string]$dbEnvId = (Invoke-WrapperPgSql -Sql 'SELECT value FROM "AppSetting" WHERE key = ''GMS_ENVIRONMENT_ID'' LIMIT 1;' -ContainerName $resolvedPgContainer -PgUser $pgUser -PgPass $pgPass -DbName $resolvedPgDb).Trim()
[string]$dbInstallUuid = (Invoke-WrapperPgSql -Sql 'SELECT value FROM "AppSetting" WHERE key = ''GMS_INSTALLATION_UUID'' LIMIT 1;' -ContainerName $resolvedPgContainer -PgUser $pgUser -PgPass $pgPass -DbName $resolvedPgDb).Trim()
[string]$dbRestoreAllowedInitial = (Invoke-WrapperPgSql -Sql 'SELECT COALESCE((SELECT UPPER(value) FROM "AppSetting" WHERE key IN (''GMS_RESTORE_ALLOWED'', ''RESTORE_ALLOWED'') ORDER BY CASE WHEN key = ''GMS_RESTORE_ALLOWED'' THEN 0 ELSE 1 END LIMIT 1), ''FALSE'');' -ContainerName $resolvedPgContainer -PgUser $pgUser -PgPass $pgPass -DbName $resolvedPgDb).Trim()

if ($dbEnvId -ne $ExpectedEnvironmentId) {
    throw "STOP: Live database GMS_ENVIRONMENT_ID mismatch (db='$dbEnvId', expected='$ExpectedEnvironmentId')."
}
if ($dbInstallUuid -ne $ExpectedInstallationUuid) {
    throw "STOP: Live database GMS_INSTALLATION_UUID mismatch (db='$dbInstallUuid', expected='$ExpectedInstallationUuid')."
}

if ($dbRestoreAllowedInitial -ne 'FALSE') {
    Write-Warning "Detected pre-existing non-FALSE GMS_RESTORE_ALLOWED ('$dbRestoreAllowedInitial') - revoking to FALSE before refusing execution."
    [void](Invoke-WrapperPgSql -Sql 'UPDATE "AppSetting" SET value = ''FALSE'', "updatedAt" = NOW() WHERE key IN (''GMS_RESTORE_ALLOWED'', ''RESTORE_ALLOWED'');' -ContainerName $resolvedPgContainer -PgUser $pgUser -PgPass $pgPass -DbName $resolvedPgDb)
    [string]$postRevoke = (Invoke-WrapperPgSql -Sql 'SELECT COALESCE((SELECT UPPER(value) FROM "AppSetting" WHERE key IN (''GMS_RESTORE_ALLOWED'', ''RESTORE_ALLOWED'') ORDER BY CASE WHEN key = ''GMS_RESTORE_ALLOWED'' THEN 0 ELSE 1 END LIMIT 1), ''FALSE'');' -ContainerName $resolvedPgContainer -PgUser $pgUser -PgPass $pgPass -DbName $resolvedPgDb).Trim()
    if ($postRevoke -ne 'FALSE') {
        throw "CRITICAL: Interrupted authorization detected AND failed revoking GMS_RESTORE_ALLOWED to FALSE (value='$postRevoke'). Manual intervention required."
    }
    throw "STOP: Interrupted/stale restore authorization detected (GMS_RESTORE_ALLOWED was '$dbRestoreAllowedInitial'). Revoked and verified FALSE; investigate prior run before re-authorizing."
}

# 4. Prompt operator credentials securely
$activeCred = $Credential
if ($null -eq $activeCred) {
    $activeCred = Get-Credential -Message "Enter approved least-privilege GMS operator credentials for $permittedMode (preferred: SECURITY; scoped WAREHOUSE/QC accepted)"
}
if ($null -eq $activeCred -or [string]::IsNullOrWhiteSpace($activeCred.UserName)) {
    throw "STOP: Operator credentials are required."
}
$plainPass = $activeCred.GetNetworkCredential().Password
if ([string]::IsNullOrWhiteSpace($plainPass)) {
    throw "STOP: Operator password cannot be empty."
}

# 5. Require explicit operator confirmation & publish emergency instructions BEFORE enabling restore
$expectedConfirmation = "CONFIRM $permittedMode $ExpectedOperationId"
Write-Host ""
Write-Host "==============================================================================" -ForegroundColor Yellow
Write-Host " GMS HARDENED RECOVERY AUTHORIZATION GATE" -ForegroundColor Yellow
Write-Host "==============================================================================" -ForegroundColor Yellow
Write-Host "  Permitted Mode   : $permittedMode"
Write-Host "  Environment ID   : $dbEnvId"
Write-Host "  Installation UUID: $dbInstallUuid"
Write-Host "  Operation ID     : $ExpectedOperationId"
Write-Host "  Backup ID        : $ExpectedBackupId"
Write-Host "  DB Target        : $resolvedPgContainer / $resolvedPgDb"
Write-Host "  Operator         : $($activeCred.UserName)"
Write-Host "  Restore Permission Action: $(if ($permittedMode -eq 'FullRecovery') { 'Temporarily set TRUE -> auto-reset FALSE in finally' } else { 'Keep FALSE (VerificationOnlyResume NEVER enables restore)' })"
Write-Host ""
Write-Host "EMERGENCY INSTRUCTIONS IF THIS PROCESS TERMINATES ABRUPTLY (SIGKILL / Task Manager):" -ForegroundColor Cyan
Write-Host "  1. Check permission read-only:"
Write-Host "     docker exec -i $resolvedPgContainer psql -U $pgUser -d $resolvedPgDb -t -A -c ""SELECT key, value FROM """"AppSetting"""" WHERE key IN ('GMS_RESTORE_ALLOWED','RESTORE_ALLOWED');"""
Write-Host "  2. If value is not FALSE, immediately revoke:"
Write-Host "     docker exec -i $resolvedPgContainer psql -U $pgUser -d $resolvedPgDb -v ON_ERROR_STOP=1 -c ""UPDATE """"AppSetting"""" SET value='FALSE', """"updatedAt""""=NOW() WHERE key IN ('GMS_RESTORE_ALLOWED','RESTORE_ALLOWED');"""
Write-Host "  3. Do NOT retry automatically, do NOT delete maintenance markers, and do NOT delete ledgers."
Write-Host "==============================================================================" -ForegroundColor Yellow

$providedConfirmation = if ($PSBoundParameters.ContainsKey('ConfirmPhrase') -and -not [string]::IsNullOrWhiteSpace($ConfirmPhrase)) {
    $ConfirmPhrase.Trim()
} else {
    (Read-Host "Type exact phrase '$expectedConfirmation' to proceed").Trim()
}

if ($providedConfirmation -cne $expectedConfirmation) {
    throw "STOP: Explicit operator confirmation rejected ('$providedConfirmation' != '$expectedConfirmation'). Zero DB mutations occurred."
}

# 6. Execute inside try/finally guarantee
[bool]$restoreEnabledByWrapper = $false
[int]$recoveryExit = 1
$recoveryException = $null
$recoverParams = @{}

try {
    if ($permittedMode -eq 'FullRecovery') {
        Write-Host "[Wrapper] Enabling GMS_RESTORE_ALLOWED=TRUE for single FullRecovery execution..." -ForegroundColor Yellow
        [void](Invoke-WrapperPgSql -Sql 'UPDATE "AppSetting" SET value = ''TRUE'', "updatedAt" = NOW() WHERE key = ''GMS_RESTORE_ALLOWED'';' -ContainerName $resolvedPgContainer -PgUser $pgUser -PgPass $pgPass -DbName $resolvedPgDb)
        [string]$enabledCheck = (Invoke-WrapperPgSql -Sql 'SELECT UPPER(value) FROM "AppSetting" WHERE key = ''GMS_RESTORE_ALLOWED'' LIMIT 1;' -ContainerName $resolvedPgContainer -PgUser $pgUser -PgPass $pgPass -DbName $resolvedPgDb).Trim()
        if ($enabledCheck -ne 'TRUE') {
            throw "STOP: Failed confirming GMS_RESTORE_ALLOWED=TRUE before recovery launch (got '$enabledCheck')."
        }
        $restoreEnabledByWrapper = $true
    } else {
        Write-Host "[Wrapper] VerificationOnlyResume mode: leaving GMS_RESTORE_ALLOWED=FALSE." -ForegroundColor Green
    }

    $recoverParams = @{
        Action                     = 'Recover'
        RuntimeMode                = $RuntimeMode
        RuntimeSpecPath            = $RuntimeSpecPath
        ProjectName                = $ProjectName
        StateRoot                  = $StateRoot
        EnvFilePath                = $EnvFilePath
        ExpectedInstallationUuid   = $ExpectedInstallationUuid
        PreviousReleaseTag         = [string]$ledger.previousReleaseSha
        RollbackManifestPath       = [string]$ledger.rollbackManifestPath
        AllowRecoveryAuthBootstrap = $true
        RequireDigest              = $true
        SmokeOperatorUser          = $activeCred.UserName
        SmokeOperatorPassword      = $plainPass
    }

    # Invoke via call operator (&) so child script `exit <code>` sets $LASTEXITCODE without bypassing finally!
    $global:LASTEXITCODE = 0
    & $UpdateScriptPath @recoverParams
    $recoveryExit = if ($null -eq $LASTEXITCODE) { 0 } else { [int]$LASTEXITCODE }
} catch {
    $recoveryException = $_
    if ($recoveryExit -eq 0) { $recoveryExit = 1 }
} finally {
    if ($recoverParams.ContainsKey('SmokeOperatorPassword')) {
        [void]$recoverParams.Remove('SmokeOperatorPassword')
    }
    $plainPass = $null
    $activeCred = $null

    [string]$finalPostconditionError = ''
    try {
        [string]$curAllowed = (Invoke-WrapperPgSql -Sql 'SELECT COALESCE((SELECT UPPER(value) FROM "AppSetting" WHERE key IN (''GMS_RESTORE_ALLOWED'', ''RESTORE_ALLOWED'') ORDER BY CASE WHEN key = ''GMS_RESTORE_ALLOWED'' THEN 0 ELSE 1 END LIMIT 1), ''FALSE'');' -ContainerName $resolvedPgContainer -PgUser $pgUser -PgPass $pgPass -DbName $resolvedPgDb).Trim()
        if ($restoreEnabledByWrapper -or $curAllowed -ne 'FALSE') {
            Write-Host "[Wrapper] Revoking GMS_RESTORE_ALLOWED to FALSE and verifying postcondition..." -ForegroundColor Cyan
            [void](Invoke-WrapperPgSql -Sql 'UPDATE "AppSetting" SET value = ''FALSE'', "updatedAt" = NOW() WHERE key IN (''GMS_RESTORE_ALLOWED'', ''RESTORE_ALLOWED'');' -ContainerName $resolvedPgContainer -PgUser $pgUser -PgPass $pgPass -DbName $resolvedPgDb)
            $curAllowed = (Invoke-WrapperPgSql -Sql 'SELECT COALESCE((SELECT UPPER(value) FROM "AppSetting" WHERE key IN (''GMS_RESTORE_ALLOWED'', ''RESTORE_ALLOWED'') ORDER BY CASE WHEN key = ''GMS_RESTORE_ALLOWED'' THEN 0 ELSE 1 END LIMIT 1), ''FALSE'');' -ContainerName $resolvedPgContainer -PgUser $pgUser -PgPass $pgPass -DbName $resolvedPgDb).Trim()
        }
        if ($curAllowed -ne 'FALSE') {
            $finalPostconditionError = "CRITICAL SECURITY POSTCONDITION VIOLATION: GMS_RESTORE_ALLOWED is '$curAllowed' after recovery wrapper cleanup! Execute manual reset SQL immediately."
        } else {
            Write-Host "[Wrapper] Postcondition verified: GMS_RESTORE_ALLOWED = FALSE." -ForegroundColor Green
        }
    } catch {
        $finalPostconditionError = "CRITICAL SECURITY POSTCONDITION ERROR: Unable to revoke/verify GMS_RESTORE_ALLOWED=FALSE in finally block: $($_.Exception.Message)"
    }

    if ($finalPostconditionError) {
        Write-Host $finalPostconditionError -ForegroundColor Red
        throw $finalPostconditionError
    }
}

if ($null -ne $recoveryException) {
    Write-Host "[Wrapper] Recovery failed (never retrying automatically): $($recoveryException.Exception.Message)" -ForegroundColor Red
    exit 1
}
if ($recoveryExit -ne 0) {
    Write-Host "[Wrapper] Recovery exited early with code $recoveryExit (never retrying automatically)." -ForegroundColor Red
    exit $recoveryExit
}
exit 0
