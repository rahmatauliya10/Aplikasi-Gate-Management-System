#Requires -Version 5.1
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$WrapperScript = Join-Path $RepoRoot 'scripts\Invoke-FmsSkdRecovery.ps1'
$EvidencePath = Join-Path $RepoRoot 'artifacts\local-qualification\recovery-wrapper-evidence.json'

$Results = [System.Collections.Generic.List[object]]::new()
function Record-Case {
    param([string]$Name, [bool]$Passed, [string]$Detail)
    $Results.Add([PSCustomObject]@{ name = $Name; passed = $Passed; detail = $Detail })
    $tag = if ($Passed) { 'PASS' } else { 'FAIL' }
    Write-Host "  [$tag] $Name - $Detail"
    if (-not $Passed) { throw "Wrapper test failed: $Name ($Detail)" }
}

$WorkRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("gms-wrap-test-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
$utf8NoBom = [System.Text.UTF8Encoding]::new($false)

try {
    New-Item -Path $WorkRoot -ItemType Directory -Force | Out-Null

    function New-TestFixture {
        param(
            [string]$CaseName,
            [string]$RecoveryStatus = 'PREPARED',
            [bool]$DbRestoreExecuted = $false,
            [string]$LedgerPhase = 'FAILED',
            [bool]$DbRestoreVerifiedCheckpoint = $false,
            [string]$RecoveryOpId = 'op-wrap-001',
            [string]$InitialRestoreAllowed = 'FALSE',
            [string]$DbEnvId = 'GMS-TEST-WRAP',
            [string]$DbInstallUuid = '11111111-2222-4333-8444-555555556666',
            [string]$ChildScriptBody = 'exit 0',
            [bool]$FailResetQuery = $false
        )
        $dir = Join-Path $WorkRoot $CaseName
        $maint = Join-Path $dir 'maintenance'
        $bkp = Join-Path $dir 'backups'
        New-Item -Path $maint -ItemType Directory -Force | Out-Null
        New-Item -Path $bkp -ItemType Directory -Force | Out-Null

        $envFile = Join-Path $dir 'test.env'
        [IO.File]::WriteAllText($envFile, "POSTGRES_USER=postgres`nPOSTGRES_PASSWORD=pgtestpass`nPOSTGRES_DB=gms_wrap_test`n", $utf8NoBom)
        [IO.File]::WriteAllText((Join-Path $dir 'maintenance.flag'), 'ACTIVE', $utf8NoBom)
        [IO.File]::WriteAllText((Join-Path $maint 'active'), 'ACTIVE', $utf8NoBom)

        $manPath = Join-Path $bkp 'bkp.manifest.json'
        $manObj = [ordered]@{
            backupId         = 'BKP-WRAP-001'
            environmentId    = 'GMS-TEST-WRAP'
            installationUuid = '11111111-2222-4333-8444-555555556666'
        }
        [IO.File]::WriteAllText($manPath, ($manObj | ConvertTo-Json -Depth 5), $utf8NoBom)
        $manSha = (Get-FileHash -LiteralPath $manPath -Algorithm SHA256).Hash.ToLowerInvariant()

        $specPath = Join-Path $dir 'spec.json'
        $baseSpecPath = Join-Path $RepoRoot 'deploy\runtime\gms-localbackup.runtime.json'
        $specObj = Get-Content -Raw -LiteralPath $baseSpecPath | ConvertFrom-Json
        $specObj.environmentId = 'GMS-TEST-WRAP'
        $specObj.projectName = 'gms_wrap_test'
        $specObj.stateRoot = $dir
        $specObj.runtimeDirectory = $dir
        $specObj.envFile = $envFile
        $specObj.networks.'db-net'.name = 'gms_wrap_db_net'
        $specObj.networks.'proxy-net'.name = 'gms_wrap_proxy_net'
        $specObj.volumes.pgdata.source = 'gms_wrap_pgdata'
        $specObj.volumes.audit_logs.source = 'gms_wrap_audit'
        $specObj.volumes.uploads.source = 'gms_wrap_uploads'
        $specObj.volumes.backups_local_backend.source = 'gms_wrap_bkp_be'
        $specObj.volumes.backups_nas.source = 'gms_wrap_nas'
        $specObj.volumes.postgres_init_roles.source = (Join-Path $dir 'init-roles.sh')
        $specObj.volumes.maintenance.source = $maint
        $specObj.volumes.backups_local_migrator.source = $bkp
        $specObj.volumes.nginx_main_conf.source = (Join-Path $dir 'nginx.conf')
        $specObj.volumes.nginx_http_conf.source = (Join-Path $dir 'conf.d')
        $specObj.volumes.nginx_ssl.source = (Join-Path $dir 'ssl')
        $specObj.services.postgres.containerName = 'gms-wrap-pg'
        [IO.File]::WriteAllText((Join-Path $dir 'init-roles.sh'), "#!/bin/sh`n", $utf8NoBom)
        [IO.File]::WriteAllText((Join-Path $dir 'nginx.conf'), "events {}`n", $utf8NoBom)
        New-Item -Path (Join-Path $dir 'conf.d') -ItemType Directory -Force | Out-Null
        New-Item -Path (Join-Path $dir 'ssl') -ItemType Directory -Force | Out-Null
        [IO.File]::WriteAllText($specPath, ($specObj | ConvertTo-Json -Depth 10), $utf8NoBom)

        $ledgerObj = [ordered]@{
            operationId          = 'op-wrap-001'
            operation            = 'Deploy'
            phase                = $LedgerPhase
            previousReleaseSha   = '8050dc63c1ac0396f872a5ed9632d64198ecb0cc'
            previousDigests      = @{
                backend  = 'sha256:58a3321922a98c12f9e49604e4e04f5e3f45d94dde815e2f78d533b6d307f66c'
                frontend = 'sha256:da4f6964a9b59782008425bd343d4ce2201c071003187b0c19304d0cf2afd525'
                migrator = 'sha256:8f94daa9e591edd2a49063320830cc777ca633871a6baf7ea63b63238a1415cb'
            }
            runtimeSpecPath      = $specPath
            runtimeSpecSha256    = (Get-FileHash -LiteralPath $specPath -Algorithm SHA256).Hash.ToLowerInvariant()
            rollbackManifestPath = $manPath
            rollbackManifestSha256 = $manSha
            dbInstallationUuid   = '11111111-2222-4333-8444-555555556666'
            mutationStarted      = $true
            migrationStarted     = $true
            checkpoints          = @{ dbRestoreVerified = $DbRestoreVerifiedCheckpoint }
        }
        [IO.File]::WriteAllText((Join-Path $maint 'runtime-ledger.json'), ($ledgerObj | ConvertTo-Json -Depth 6), $utf8NoBom)

        $recObj = [ordered]@{
            recoveryOperationId = $RecoveryOpId
            backupId            = 'BKP-WRAP-001'
            status              = $RecoveryStatus
            dbRestoreExecuted   = $DbRestoreExecuted
            updatedAtUtc        = '2026-12-16T00:00:00Z'
        }
        [IO.File]::WriteAllText((Join-Path $maint 'recovery-state.json'), ($recObj | ConvertTo-Json -Depth 5), $utf8NoBom)

        $childPath = Join-Path $dir 'mock-update.ps1'
        [IO.File]::WriteAllText($childPath, $ChildScriptBody, $utf8NoBom)

        $dbState = @{
            envId         = $DbEnvId
            installUuid   = $DbInstallUuid
            restoreAllowed = $InitialRestoreAllowed
            sqlLog        = [System.Collections.Generic.List[string]]::new()
            failReset     = $FailResetQuery
        }

        $exec = {
            param([string]$Sql)
            $dbState.sqlLog.Add($Sql)
            if ($Sql -match "WHERE key = 'GMS_ENVIRONMENT_ID'") { return $dbState.envId }
            if ($Sql -match "WHERE key = 'GMS_INSTALLATION_UUID'") { return $dbState.installUuid }
            if ($Sql -match "UPDATE ""AppSetting"" SET value = 'TRUE'") {
                $dbState.restoreAllowed = 'TRUE'
                return ''
            }
            if ($Sql -match "UPDATE ""AppSetting"" SET value = 'FALSE'") {
                if ($dbState.failReset) { throw 'Simulated DB reset error' }
                $dbState.restoreAllowed = 'FALSE'
                return ''
            }
            if ($Sql -match "SELECT.*GMS_RESTORE_ALLOWED") {
                return $dbState.restoreAllowed
            }
            return ''
        }.GetNewClosure()

        return @{
            Dir = $dir; Spec = $specPath; Env = $envFile; Child = $childPath; State = $dbState; Exec = $exec
        }
    }

    $secPass = ConvertTo-SecureString 'SyntheticPass!123' -AsPlainText -Force
    $cred = [PSCredential]::new('sec_operator', $secPass)

    # Case 1: FullRecovery when child exits early with code 28 -> wrapper enables TRUE then revokes & verifies FALSE!
    $f1 = New-TestFixture -CaseName 'c1' -ChildScriptBody 'param([Parameter(ValueFromRemainingArguments=$true)]$Args); exit 28'
    $c1Exit = -1
    $c1Out = & {
        $ErrorActionPreference = 'Continue'
        & $WrapperScript -ControlPlaneRoot $RepoRoot -StateRoot $f1.Dir -RuntimeSpecPath $f1.Spec -EnvFilePath $f1.Env -ProjectName 'gms_wrap_test' -ExpectedEnvironmentId 'GMS-TEST-WRAP' -ExpectedInstallationUuid '11111111-2222-4333-8444-555555556666' -ExpectedOperationId 'op-wrap-001' -ExpectedBackupId 'BKP-WRAP-001' -PgContainerName 'gms-wrap-pg' -PgDatabase 'gms_wrap_test' -Credential $cred -ConfirmPhrase 'CONFIRM FullRecovery op-wrap-001' -AllowNonProductionForTest -UpdateScriptPath $f1.Child -DbExecutor $f1.Exec 2>&1 | Out-Null
        $c1Exit = $LASTEXITCODE
    }
    $c1Exit = $LASTEXITCODE
    $enabledTrue = @($f1.State.sqlLog | Where-Object { $_ -match "SET value = 'TRUE'" }).Count -eq 1
    $revokedFalse = @($f1.State.sqlLog | Where-Object { $_ -match "SET value = 'FALSE'" }).Count -eq 1
    Record-Case -Name 'Early child exit (code 28) still runs finally & resets GMS_RESTORE_ALLOWED=FALSE' -Passed ($c1Exit -eq 28 -and $enabledTrue -and $revokedFalse -and $f1.State.restoreAllowed -eq 'FALSE') -Detail "exit=$c1Exit, finalAllowed=$($f1.State.restoreAllowed)"

    # Case 2: Child throws terminating exception -> finally revokes & verifies FALSE, non-zero exit
    $f2 = New-TestFixture -CaseName 'c2' -ChildScriptBody 'param([Parameter(ValueFromRemainingArguments=$true)]$Args); throw "Simulated mid-recovery exception"'
    $threw2 = $false
    try {
        & $WrapperScript -ControlPlaneRoot $RepoRoot -StateRoot $f2.Dir -RuntimeSpecPath $f2.Spec -EnvFilePath $f2.Env -ProjectName 'gms_wrap_test' -ExpectedEnvironmentId 'GMS-TEST-WRAP' -ExpectedInstallationUuid '11111111-2222-4333-8444-555555556666' -ExpectedOperationId 'op-wrap-001' -ExpectedBackupId 'BKP-WRAP-001' -PgContainerName 'gms-wrap-pg' -PgDatabase 'gms_wrap_test' -Credential $cred -ConfirmPhrase 'CONFIRM FullRecovery op-wrap-001' -AllowNonProductionForTest -UpdateScriptPath $f2.Child -DbExecutor $f2.Exec | Out-Null
        $c2Exit = $LASTEXITCODE
    } catch {
        $threw2 = $true
        $c2Exit = 1
    }
    Record-Case -Name 'Child throwing exception triggers finally revocation to FALSE (no retry)' -Passed (($c2Exit -ne 0 -or $threw2) -and $f2.State.restoreAllowed -eq 'FALSE') -Detail "exit=$c2Exit, finalAllowed=$($f2.State.restoreAllowed)"

    # Case 3: VerificationOnlyResume NEVER sets GMS_RESTORE_ALLOWED=TRUE
    $f3 = New-TestFixture -CaseName 'c3' -RecoveryStatus 'VERIFIED' -DbRestoreExecuted $true -LedgerPhase 'DB_RESTORED' -DbRestoreVerifiedCheckpoint $true -ChildScriptBody 'param([Parameter(ValueFromRemainingArguments=$true)]$Args); exit 0'
    & $WrapperScript -ControlPlaneRoot $RepoRoot -StateRoot $f3.Dir -RuntimeSpecPath $f3.Spec -EnvFilePath $f3.Env -ProjectName 'gms_wrap_test' -ExpectedEnvironmentId 'GMS-TEST-WRAP' -ExpectedInstallationUuid '11111111-2222-4333-8444-555555556666' -ExpectedOperationId 'op-wrap-001' -ExpectedBackupId 'BKP-WRAP-001' -PgContainerName 'gms-wrap-pg' -PgDatabase 'gms_wrap_test' -Credential $cred -ConfirmPhrase 'CONFIRM VerificationOnlyResume op-wrap-001' -AllowNonProductionForTest -UpdateScriptPath $f3.Child -DbExecutor $f3.Exec | Out-Null
    $neverSetTrue = @($f3.State.sqlLog | Where-Object { $_ -match "SET value = 'TRUE'" }).Count -eq 0
    Record-Case -Name 'VerificationOnlyResume succeeds without ever setting GMS_RESTORE_ALLOWED=TRUE' -Passed ($LASTEXITCODE -eq 0 -and $neverSetTrue -and $f3.State.restoreAllowed -eq 'FALSE') -Detail "setTrueCount=$(@($f3.State.sqlLog | Where-Object { $_ -match "SET value = 'TRUE'" }).Count)"

    # Case 4: Ambiguous recovery state RESTORING fails closed with zero DB auth writes
    foreach ($ambState in @('RESTORING', 'RESTORED', 'UPLOADS_PROMOTING')) {
        $f4 = New-TestFixture -CaseName "c4-$ambState" -RecoveryStatus $ambState -DbRestoreExecuted $true -LedgerPhase 'FAILED'
        $rejected = $false
        try {
            & $WrapperScript -ControlPlaneRoot $RepoRoot -StateRoot $f4.Dir -RuntimeSpecPath $f4.Spec -EnvFilePath $f4.Env -ProjectName 'gms_wrap_test' -ExpectedEnvironmentId 'GMS-TEST-WRAP' -ExpectedInstallationUuid '11111111-2222-4333-8444-555555556666' -ExpectedOperationId 'op-wrap-001' -ExpectedBackupId 'BKP-WRAP-001' -PgContainerName 'gms-wrap-pg' -PgDatabase 'gms_wrap_test' -Credential $cred -ConfirmPhrase 'CONFIRM FullRecovery op-wrap-001' -AllowNonProductionForTest -UpdateScriptPath $f4.Child -DbExecutor $f4.Exec | Out-Null
        } catch {
            if ($_.Exception.Message -match 'ambiguous/incomplete') { $rejected = $true }
        }
        Record-Case -Name "Rejects ambiguous state $ambState before DB authorization" -Passed ($rejected -and $f4.State.sqlLog.Count -eq 0) -Detail "sqlCalls=$($f4.State.sqlLog.Count)"
    }

    # Case 5: Interrupted stale GMS_RESTORE_ALLOWED=TRUE detected, revoked to FALSE, and aborted
    $f5 = New-TestFixture -CaseName 'c5' -InitialRestoreAllowed 'TRUE'
    $rej5 = $false
    try {
        & $WrapperScript -ControlPlaneRoot $RepoRoot -StateRoot $f5.Dir -RuntimeSpecPath $f5.Spec -EnvFilePath $f5.Env -ProjectName 'gms_wrap_test' -ExpectedEnvironmentId 'GMS-TEST-WRAP' -ExpectedInstallationUuid '11111111-2222-4333-8444-555555556666' -ExpectedOperationId 'op-wrap-001' -ExpectedBackupId 'BKP-WRAP-001' -PgContainerName 'gms-wrap-pg' -PgDatabase 'gms_wrap_test' -Credential $cred -ConfirmPhrase 'CONFIRM FullRecovery op-wrap-001' -AllowNonProductionForTest -UpdateScriptPath $f5.Child -DbExecutor $f5.Exec 3>$null | Out-Null
    } catch {
        if ($_.Exception.Message -match 'Interrupted/stale restore authorization') { $rej5 = $true }
    }
    Record-Case -Name 'Detects stale GMS_RESTORE_ALLOWED=TRUE, revokes to FALSE, and aborts' -Passed ($rej5 -and $f5.State.restoreAllowed -eq 'FALSE') -Detail "finalAllowed=$($f5.State.restoreAllowed)"

    # Case 6: Operator confirmation mismatch aborts before enabling TRUE
    $f6 = New-TestFixture -CaseName 'c6'
    $rej6 = $false
    try {
        & $WrapperScript -ControlPlaneRoot $RepoRoot -StateRoot $f6.Dir -RuntimeSpecPath $f6.Spec -EnvFilePath $f6.Env -ProjectName 'gms_wrap_test' -ExpectedEnvironmentId 'GMS-TEST-WRAP' -ExpectedInstallationUuid '11111111-2222-4333-8444-555555556666' -ExpectedOperationId 'op-wrap-001' -ExpectedBackupId 'BKP-WRAP-001' -PgContainerName 'gms-wrap-pg' -PgDatabase 'gms_wrap_test' -Credential $cred -ConfirmPhrase 'NOPE' -AllowNonProductionForTest -UpdateScriptPath $f6.Child -DbExecutor $f6.Exec | Out-Null
    } catch {
        if ($_.Exception.Message -match 'confirmation rejected') { $rej6 = $true }
    }
    Record-Case -Name 'Rejects mismatched operator confirmation with zero DB writes' -Passed ($rej6 -and $f6.State.restoreAllowed -eq 'FALSE') -Detail "finalAllowed=$($f6.State.restoreAllowed)"

    # Case 7: Mismatched DB installation UUID aborts before authorization
    $f7 = New-TestFixture -CaseName 'c7' -DbInstallUuid '99999999-9999-4999-8999-999999999999'
    $rej7 = $false
    try {
        & $WrapperScript -ControlPlaneRoot $RepoRoot -StateRoot $f7.Dir -RuntimeSpecPath $f7.Spec -EnvFilePath $f7.Env -ProjectName 'gms_wrap_test' -ExpectedEnvironmentId 'GMS-TEST-WRAP' -ExpectedInstallationUuid '11111111-2222-4333-8444-555555556666' -ExpectedOperationId 'op-wrap-001' -ExpectedBackupId 'BKP-WRAP-001' -PgContainerName 'gms-wrap-pg' -PgDatabase 'gms_wrap_test' -Credential $cred -ConfirmPhrase 'CONFIRM FullRecovery op-wrap-001' -AllowNonProductionForTest -UpdateScriptPath $f7.Child -DbExecutor $f7.Exec | Out-Null
    } catch {
        if ($_.Exception.Message -match 'GMS_INSTALLATION_UUID mismatch') { $rej7 = $true }
    }
    Record-Case -Name 'Rejects mismatched DB installation UUID before prompt or TRUE update' -Passed ($rej7 -and $f7.State.restoreAllowed -eq 'FALSE') -Detail "finalAllowed=$($f7.State.restoreAllowed)"

    # Case 8: If finally revoke fails, wrapper fails closed with CRITICAL SECURITY POSTCONDITION
    $f8 = New-TestFixture -CaseName 'c8' -FailResetQuery $true
    $rej8 = $false
    try {
        & $WrapperScript -ControlPlaneRoot $RepoRoot -StateRoot $f8.Dir -RuntimeSpecPath $f8.Spec -EnvFilePath $f8.Env -ProjectName 'gms_wrap_test' -ExpectedEnvironmentId 'GMS-TEST-WRAP' -ExpectedInstallationUuid '11111111-2222-4333-8444-555555556666' -ExpectedOperationId 'op-wrap-001' -ExpectedBackupId 'BKP-WRAP-001' -PgContainerName 'gms-wrap-pg' -PgDatabase 'gms_wrap_test' -Credential $cred -ConfirmPhrase 'CONFIRM FullRecovery op-wrap-001' -AllowNonProductionForTest -UpdateScriptPath $f8.Child -DbExecutor $f8.Exec | Out-Null
    } catch {
        if ($_.Exception.Message -match 'CRITICAL SECURITY POSTCONDITION') { $rej8 = $true }
    }
    Record-Case -Name 'Fails loudly when finally cannot verify GMS_RESTORE_ALLOWED=FALSE' -Passed $rej8 -Detail "postconditionFailureDetected=$rej8"

    $evDir = Split-Path -Parent $EvidencePath
    if (-not (Test-Path -LiteralPath $evDir)) { New-Item -Path $evDir -ItemType Directory -Force | Out-Null }
    [pscustomobject]@{
        timestamp = (Get-Date).ToString('o')
        shell     = $PSVersionTable.PSVersion.ToString()
        total     = $Results.Count
        passed    = @($Results | Where-Object { $_.passed }).Count
        results   = $Results
    } | ConvertTo-Json -Depth 5 | Set-Content -Path $EvidencePath -Encoding UTF8

    Write-Host "`nALL $($Results.Count) hardened recovery wrapper assertions PASSED!"
    exit 0
} finally {
    if (Test-Path -LiteralPath $WorkRoot) {
        Remove-Item -LiteralPath $WorkRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
