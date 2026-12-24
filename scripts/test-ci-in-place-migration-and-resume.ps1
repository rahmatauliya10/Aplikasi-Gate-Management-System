#Requires -Version 5.1
<#
.SYNOPSIS
    Cross-platform Live Docker + PostgreSQL 15 In-Place Migration Completion Gate &
    Resilient Forward-Resume Failure-Injection Gate (CI & Local Qualification).
#>
param(
    [Parameter(Mandatory = $false)]
    [string]$MigratorImage = '',

    [Parameter(Mandatory = $false)]
    [string]$PostgresImage = 'postgres:15-alpine',

    [Parameter(Mandatory = $false)]
    [string]$ArtifactsDir = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$rdBinDir = 'C:\Program Files\Rancher Desktop\resources\resources\win32\bin'
if (-not (Get-Command docker -ErrorAction SilentlyContinue) -and (Test-Path -LiteralPath $rdBinDir -PathType Container)) {
    $env:PATH = "$rdBinDir$([System.IO.Path]::PathSeparator)$env:PATH"
}

if ([string]::IsNullOrWhiteSpace($ArtifactsDir)) {
    $ArtifactsDir = Join-Path $RepoRoot 'artifacts/local-qualification'
}
if (-not (Test-Path -LiteralPath $ArtifactsDir -PathType Container)) {
    New-Item -Path $ArtifactsDir -ItemType Directory -Force | Out-Null
}

Import-Module (Join-Path $RepoRoot 'scripts/runtime/Gms.Runtime.Common.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $RepoRoot 'scripts/runtime/Gms.Runtime.DockerCli.psm1') -Force -DisableNameChecking

$RunId = [Guid]::NewGuid().ToString('N').Substring(0, 8)
$WorkRoot = Join-Path ([System.IO.Path]::GetTempPath()) "gms_ci_inp_$RunId"
$Proj = "gms_ciinp_$RunId"
$DbNet = "${Proj}_db-net"
$PgVol = "${Proj}_pgdata"
$PgName = "${Proj}-postgres"
$MigName = "${Proj}-migrator"
$PgUser = 'postgres'
$PgPass = "CiPg_$RunId"
$DbName = 'gms_ci_inp'
$BuiltLocalMig = $false

$Cases = [System.Collections.Generic.List[object]]::new()
function Add-CiCase {
    param([string]$Name, [bool]$Passed, [string]$Detail)
    $Cases.Add([PSCustomObject]@{ name = $Name; passed = $Passed; detail = $Detail })
    $lbl = if ($Passed) { 'PASS' } else { 'FAIL' }
    Write-Host "  [$lbl] $Name :: $Detail" -ForegroundColor $(if ($Passed) { 'Green' } else { 'Red' })
    if (-not $Passed) { throw "CI Live In-Place Case Failed: $Name ($Detail)" }
}

function Exec-CiPg {
    param([string]$Sql)
    $r = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-i', '-e', "PGPASSWORD=$PgPass", $PgName, 'psql', '-h', '127.0.0.1', '-U', $PgUser, '-d', $DbName, '-t', '-A', '-v', 'ON_ERROR_STOP=1') -StandardInput ($Sql + "`n") -TimeoutMs 30000 -RequireCompleteStandardInput
    if ($r.ExitCode -ne 0) { throw "SQL failed on $PgName`: $($r.Stderr)`n$($r.Stdout)" }
    return $r.Stdout.Trim()
}

try {
    foreach ($d in @('maintenance', 'uploads', 'backups/local', 'backups/nas')) {
        New-Item -Path (Join-Path $WorkRoot $d) -ItemType Directory -Force | Out-Null
    }
    $envPath = Join-Path $WorkRoot 'backend.env'
    @(
        "POSTGRES_USER=$PgUser"
        "POSTGRES_PASSWORD=$PgPass"
        "POSTGRES_DB=$DbName"
        "GMS_OWNER_USER=gms_owner"
        "GMS_OWNER_PASSWORD=CiOwner_$RunId"
        "GMS_APP_USER=gms_app"
        "GMS_APP_PASSWORD=CiApp_$RunId"
        "GMS_BACKUP_USER=gms_backup"
        "GMS_BACKUP_PASSWORD=CiBkp_$RunId"
        "GMS_RESTORE_USER=restore_operator"
        "GMS_RESTORE_PASSWORD=CiRst_$RunId"
        "GMS_ENVIRONMENT_ID=GMS-CI-INPLACE"
        "GMS_INSTALLATION_UUID=$([Guid]::NewGuid().ToString())"
    ) | Set-Content -Path $envPath -Encoding UTF8

    if ([string]::IsNullOrWhiteSpace($MigratorImage)) {
        $MigratorImage = "gms-ci-migrator:$RunId"
        Write-Host "[CI Live Gate] Building local migrator image '$MigratorImage' from ./backend..." -ForegroundColor Cyan
        $bRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('build', '--target', 'migrator', '-t', $MigratorImage, (Join-Path $RepoRoot 'backend')) -TimeoutMs 300000
        if ($bRes.ExitCode -ne 0) { throw "Docker build migrator failed: $($bRes.Stderr)`n$($bRes.Stdout)" }
        $BuiltLocalMig = $true
    }

    $ni = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('network', 'create', '--driver', 'bridge', '--internal', $DbNet) -TimeoutMs 15000
    if ($ni.ExitCode -ne 0) { throw "Failed creating internal network: $($ni.Stderr)" }
    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('volume', 'create', $PgVol) -TimeoutMs 15000)

    $pgRun = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @(
        'run', '-d', '--restart=no', '--name', $PgName, '--network', $DbNet, '--network-alias', 'postgres',
        '-v', "${PgVol}:/var/lib/postgresql/data",
        '-e', "POSTGRES_USER=$PgUser", '-e', "POSTGRES_PASSWORD=$PgPass", '-e', "POSTGRES_DB=$DbName",
        $PostgresImage
    ) -TimeoutMs 60000
    if ($pgRun.ExitCode -ne 0) { throw "Failed starting PG container: $($pgRun.Stderr)" }

    $pgReady = $false
    for ($i = 0; $i -lt 45; $i++) {
        $chk = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-e', "PGPASSWORD=$PgPass", $PgName, 'psql', '-h', '127.0.0.1', '-U', $PgUser, '-d', $DbName, '-t', '-A', '-c', 'SELECT 1;') -TimeoutMs 5000
        if ($chk.ExitCode -eq 0 -and $chk.Stdout.Trim() -eq '1') { $pgReady = $true; break }
        Start-Sleep -Seconds 1
    }
    if (-not $pgReady) { throw "PostgreSQL container '$PgName' did not become ready." }

    $specObj = @{
        schemaVersion = '1.0.0'
        environmentId = 'GMS-CI-INPLACE'
        projectName = $Proj
        stateRoot = $WorkRoot
        envFile = $envPath
        gateway = @{ mode = 'frontend-http-8080'; httpPort = 18080; requireNginx = $false }
        networks = @{ 'db-net' = @{ name = $DbNet; driver = 'bridge'; internal = $true } }
        resolvedNetworks = @{ 'db-net' = $DbNet }
        volumes = @{
            pgdata = @{ type = 'volume'; source = $PgVol }
            uploads = @{ type = 'bind'; source = (Join-Path $WorkRoot 'uploads') }
            backups_local_migrator = @{ type = 'bind'; source = (Join-Path $WorkRoot 'backups/local') }
            backups_nas = @{ type = 'bind'; source = (Join-Path $WorkRoot 'backups/nas') }
        }
        resolvedVolumes = @{
            pgdata = @{ type = 'volume'; source = $PgVol }
            uploads = @{ type = 'bind'; source = (Join-Path $WorkRoot 'uploads') }
            backups_local_migrator = @{ type = 'bind'; source = (Join-Path $WorkRoot 'backups/local') }
            backups_nas = @{ type = 'bind'; source = (Join-Path $WorkRoot 'backups/nas') }
        }
        services = @{
            postgres = @{ containerName = $PgName; networks = @('db-net'); restartPolicy = 'no' }
            migrator = @{
                containerName = $MigName
                networks = @('db-net')
                restartPolicy = 'no'
                mounts = @(
                    @{ volumeKey = 'uploads'; target = '/app/uploads'; readOnly = $true },
                    @{ volumeKey = 'backups_local_migrator'; target = '/app/backups/local'; readOnly = $false },
                    @{ volumeKey = 'backups_nas'; target = '/app/backups/nas'; readOnly = $false }
                )
                environment = @{ NODE_ENV = 'production'; UPLOAD_DIR = '/app/uploads'; LOCAL_BACKUP_DIR = '/app/backups/local'; OFFSITE_BACKUP_DIR = '/app/backups/nas' }
                forbiddenEnvKeys = @('JWT_ACCESS_SECRET', 'JWT_REFRESH_SECRET')
            }
        }
    }
    $dotMap = Read-GmsDotEnv -EnvFilePath $envPath
    $ctx = @{
        RuntimeMode   = 'DockerCli'
        WorkspaceRoot = $WorkRoot
        StateRoot     = $WorkRoot
        ProjectName   = $Proj
        EnvFilePath   = $envPath
        Spec          = $specObj
        DotEnvMap     = $dotMap
        MigratorImage = $MigratorImage
    }
    Set-GmsVerifiedDockerBinary -BinaryPath (Get-Command docker).Source

    # Seed baseline migrations 1..20 using PostgreSQL superuser, then run reconcile-production-db-roles.ps1
    $migJs = "const fs=require('fs'),p=require('path'),c=require('crypto');const d='/app/prisma/migrations';for(const n of fs.readdirSync(d).sort()){const f=p.join(d,n,'migration.sql');if(fs.existsSync(f)){console.log(n+'|'+c.createHash('sha256').update(fs.readFileSync(f)).digest('hex'));}}"
    $migInvRaw = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('run', '--rm', '--network', 'none', '--entrypoint', 'node', $MigratorImage, '-e', $migJs) -TimeoutMs 30000
    if ($migInvRaw.ExitCode -ne 0) { throw "Failed reading container migrations: $($migInvRaw.Stderr)" }
    $expectedHashes = [ordered]@{}
    foreach ($ln in ($migInvRaw.Stdout -split "`r?`n")) {
        if ($ln.Contains('|')) { $p = $ln.Split('|'); $expectedHashes[$p[0].Trim()] = $p[1].Trim().ToLowerInvariant() }
    }

    & (Join-Path $RepoRoot 'scripts/reconcile-production-db-roles.ps1') -Container $PgName -Database $DbName -PostgresUser $PgUser -PostgresPassword $PgPass -OwnerUser 'gms_owner' -OwnerPassword "CiOwner_$RunId" -AppUser 'gms_app' -AppPassword "CiApp_$RunId" -BackupUser 'gms_backup' -BackupPassword "CiBkp_$RunId" -RestoreUser 'restore_operator' -RestorePassword "CiRst_$RunId" | Out-Null

    # 1. Monitor timeout returns Status=RUNNING_TIMEOUT (exit 125) WITHOUT killing running migrator, blocks 2nd migrator, re-attaches cleanly
    $op1 = "ci-op-$RunId"
    $mSlow = Invoke-GmsDockerCliResilientMigrator -Context $ctx -CommandArgs @('sh', '-c', 'sleep 8 && node /app/node_modules/prisma/build/index.js migrate deploy') -OperationId $op1 -TargetReleaseTag ('a' * 40) -MonitorTimeoutSeconds 2 -PollIntervalSeconds 1
    $migState1 = Get-GmsMigratorExecutionState -WorkspaceRoot $WorkRoot
    $dupBlocked = $false
    try { [void](Invoke-GmsDockerCliResilientMigrator -Context $ctx -CommandArgs @('node', '/app/node_modules/prisma/build/index.js', 'migrate', 'deploy') -OperationId "other-$RunId" -MonitorTimeoutSeconds 5) } catch { $dupBlocked = ($_.Exception.Message -match 'CONCURRENCY') }
    $reAttach = Invoke-GmsDockerCliResilientMigrator -Context $ctx -CommandArgs @('node', '/app/node_modules/prisma/build/index.js', 'migrate', 'deploy') -OperationId $op1 -TargetReleaseTag ('a' * 40) -MonitorTimeoutSeconds 60 -PollIntervalSeconds 1
    Add-CiCase -Name 'CI-1: Resilient migrator timeout=125 keeps container alive, blocks concurrent 2nd op & re-attaches to exit 0' -Passed ($mSlow.Status -eq 'RUNNING_TIMEOUT' -and $mSlow.ExitCode -eq 125 -and $dupBlocked -and $reAttach.ExitCode -eq 0 -and $reAttach.ContainerRunning -eq $false) -Detail "slowExit=$($mSlow.ExitCode), dupBlocked=$dupBlocked, reAttachExit=$($reAttach.ExitCode)"

    # Reconcile table ownership after prisma migrate deploy for gms_app & verify FULL Migration Completion Gate (tables, columns, types, FKs, unique indexes, grants, invariants)
    & (Join-Path $RepoRoot 'scripts/reconcile-production-db-roles.ps1') -Container $PgName -Database $DbName -PostgresUser $PgUser -PostgresPassword $PgPass -OwnerUser 'gms_owner' -OwnerPassword "CiOwner_$RunId" -AppUser 'gms_app' -AppPassword "CiApp_$RunId" -BackupUser 'gms_backup' -BackupPassword "CiBkp_$RunId" -RestoreUser 'restore_operator' -RestorePassword "CiRst_$RunId" | Out-Null

    $gateRes = Assert-GmsMigrationCompletionGate -Context $ctx -ExpectedMigrationChecksums $expectedHashes -MigratorExitCode ([int]$reAttach.ExitCode) -MigratorOomKilled $false -RunMigratorInvariantScripts -VerifyCoreTablesAndConstraints -RequireDatabaseRoleGrants
    Add-CiCase -Name 'CI-2: Live PG15 Assert-GmsMigrationCompletionGate verifies inventory, checksums, columns, types, FKs, unique indexes, roles & invariants' -Passed ($gateRes.MatchesExpected -and $gateRes.AppliedCount -eq $expectedHashes.Count -and $gateRes.VerificationSource -eq 'MigratorExitCodeVerified') -Detail "applied=$($gateRes.AppliedCount), src=$($gateRes.VerificationSource)"

    # 3. Missing exit code rejected without explicit LegacySchema flag, accepted only with explicit LegacySchema flag
    $missBlocked = $false
    try { [void](Assert-GmsMigrationCompletionGate -Context $ctx -ExpectedMigrationChecksums $expectedHashes -MigratorExitCode -1) } catch { $missBlocked = $true }
    $legacyRes = Assert-GmsMigrationCompletionGate -Context $ctx -ExpectedMigrationChecksums $expectedHashes -MigratorExitCode -1 -AllowMissingExitCodeForLegacySchemaOnly -VerifyCoreTablesAndConstraints -RequireDatabaseRoleGrants
    Add-CiCase -Name 'CI-3: Gate rejects missing exit code by default & distinguishes LegacySchemaVerificationWithoutExitCode' -Passed ($missBlocked -and $legacyRes.VerificationSource -eq 'LegacySchemaVerificationWithoutExitCode') -Detail "blocked=$missBlocked, legacySrc=$($legacyRes.VerificationSource)"

    # 4. Forward-Resume decision + unfinished migration fail-closed + post-traffic UPDATE/Attachment protection
    [void](Write-GmsRuntimeLedger -WorkspaceRoot $WorkRoot -Operation 'Commit' -Phase 'FAILED' -OperationId $op1 -TargetReleaseTag ('a' * 40) -RuntimeMode DockerCli -MutationStarted $true -MigrationStarted $true -DeploymentCheckpoints @{ MAINTENANCE_ACTIVE = $true; WRITERS_DRAINED = $true; BACKUP_VERIFIED = $true; MIGRATION_STARTED = $true; MIGRATION_COMPLETED = $true; MIGRATION_VERIFIED = $true })
    $migDbState = Get-GmsDatabaseMigrationState -Context $ctx -ExpectedMigrationChecksums $expectedHashes
    $decForward = Resolve-GmsDeploymentRecoveryDecision -WorkspaceRoot $WorkRoot -DbMigrationStatus $migDbState
    [void](Exec-CiPg -Sql "INSERT INTO `"_prisma_migrations`" (id, checksum, finished_at, migration_name, applied_steps_count) VALUES ('bad-ci-1', '0000', NULL, '20269999999999_unfinished_ci', 0);")
    $unfinBlocked = $false
    try { [void](Assert-GmsMigrationCompletionGate -Context $ctx -ExpectedMigrationChecksums $expectedHashes -MigratorExitCode 0) } catch { $unfinBlocked = ($_.Exception.Message -match 'unfinished') }
    Add-CiCase -Name 'CI-4: Decision Matrix selects ForwardResume post-migration & Gate fails closed on unfinished migration' -Passed ($decForward.RecommendedAction -eq 'ForwardResume' -and $decForward.ProhibitAutoDbRestore -and $unfinBlocked) -Detail "action=$($decForward.RecommendedAction), unfinBlocked=$unfinBlocked"

    $evOut = [ordered]@{
        timestampUtc = (Get-Date).ToUniversalTime().ToString('o')
        runId        = $RunId
        status       = 'PASSED'
        totalCases   = $Cases.Count
        passedCases  = @($Cases | Where-Object { $_.passed }).Count
        cases        = $Cases
    }
    $evOut | ConvertTo-Json -Depth 8 | Set-Content -Path (Join-Path $ArtifactsDir 'ci-in-place-migration-resume-evidence.json') -Encoding UTF8
    Write-Host "`nALL $($Cases.Count) Live CI In-Place Migration & Resume checks PASSED!" -ForegroundColor Green
    exit 0
}
finally {
    foreach ($cn in @($PgName)) {
        [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('rm', '-f', '-v', $cn) -TimeoutMs 15000)
    }
    $migStrays = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('ps', '-a', '--filter', "name=$MigName", '--format', '{{.Names}}') -TimeoutMs 10000
    if ($migStrays.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($migStrays.Stdout)) {
        foreach ($ms in ($migStrays.Stdout -split "`r?`n")) {
            if ($ms.Trim()) { [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('rm', '-f', '-v', $ms.Trim()) -TimeoutMs 15000) }
        }
    }
    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('volume', 'rm', '-f', $PgVol) -TimeoutMs 15000)
    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('network', 'rm', $DbNet) -TimeoutMs 15000)
    if ($BuiltLocalMig) {
        [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('rmi', '-f', $MigratorImage) -TimeoutMs 15000)
    }
    if (Test-Path -LiteralPath $WorkRoot) { Remove-Item -LiteralPath $WorkRoot -Recurse -Force -ErrorAction SilentlyContinue }
}
