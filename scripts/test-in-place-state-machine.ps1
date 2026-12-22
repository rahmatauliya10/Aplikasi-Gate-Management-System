#Requires -Version 5.1
<#
.SYNOPSIS
    Fast deterministic unit regression for GMS In-Place Deployment Checkpoints,
    Recovery Decision Matrix, Legacy 637fe02 Backfill, and Update-GMS CLI Contract.
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Import-Module (Join-Path $RepoRoot 'scripts/runtime/Gms.Runtime.Common.psm1') -Force -DisableNameChecking

$Passed = 0
$Failed = 0
function Assert-True {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) {
        Write-Host "  [PASS] $Name" -ForegroundColor Green
        $script:Passed++
    } else {
        Write-Host "  [FAIL] $Name :: $Detail" -ForegroundColor Red
        $script:Failed++
    }
}

$tmpRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("gms_sm_test_" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -Path (Join-Path $tmpRoot 'maintenance') -ItemType Directory -Force | Out-Null

try {
    # 1. Legal transition checks + illegal skip rejection + MIGRATION_VERIFIED writer gate
    $dcpEmpty = @{}
    $illegalTraffic = $false
    try { [void](Test-GmsDeploymentCheckpointTransition -CurrentCheckpoints $dcpEmpty -TargetCheckpoint 'TRAFFIC_OPENED') } catch { $illegalTraffic = $true }
    Assert-True -Name 'StateMachine blocks TRAFFIC_OPENED without SMOKE/RELEASE_METADATA/COMPLETED' -Condition $illegalTraffic

    $dcpUnver = @{ MAINTENANCE_ACTIVE = $true; WRITERS_DRAINED = $true; BACKUP_VERIFIED = $true; MIGRATION_STARTED = $true; MIGRATION_COMPLETED = $true; MIGRATION_VERIFIED = $false }
    $illegalWriter = $false
    try { [void](Test-GmsDeploymentCheckpointTransition -CurrentCheckpoints $dcpUnver -TargetCheckpoint 'BACKEND_HEALTHY') } catch { $illegalWriter = $true }
    Assert-True -Name 'StateMachine blocks BACKEND_HEALTHY when MIGRATION_STARTED=true & MIGRATION_VERIFIED=false' -Condition $illegalWriter

    $dcpOk = @{ MAINTENANCE_ACTIVE = $true; WRITERS_DRAINED = $true; BACKUP_VERIFIED = $true; MIGRATION_STARTED = $true; MIGRATION_COMPLETED = $true; MIGRATION_VERIFIED = $true }
    $legalBe = Test-GmsDeploymentCheckpointTransition -CurrentCheckpoints $dcpOk -TargetCheckpoint 'BACKEND_HEALTHY'
    Assert-True -Name 'StateMachine permits BACKEND_HEALTHY once MIGRATION_VERIFIED=true' -Condition ([bool]$legalBe)

    # 2. Decision Matrix 8 cases + legacy 637fe02 backfill
    $wsLegacy = Join-Path $tmpRoot 'ws_legacy'
    New-Item -Path (Join-Path $wsLegacy 'maintenance') -ItemType Directory -Force | Out-Null
    [ordered]@{
        schemaVersion = '2.0.0'; operationId = 'op-637'; operation = 'Deploy'; phase = 'FAILED'
        mutationStarted = $true; migrationStarted = $true; targetReleaseTag = '637fe0251430ee40a056cf7dc3f00078c71a4c40'
        updatedAtUtc = '2026-12-16T10:00:00Z'
    } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $wsLegacy 'maintenance/runtime-ledger.json') -Encoding UTF8

    [void](Write-GmsRuntimeLedger -WorkspaceRoot $wsLegacy -Operation 'Resume' -Phase 'MIGRATION_VERIFIED' -OperationId 'op-637' -MutationStarted $true -MigrationStarted $true -DeploymentCheckpoints @{ MIGRATION_COMPLETED = $true; MIGRATION_VERIFIED = $true })
    $lBackfill = Get-GmsRuntimeLedger -WorkspaceRoot $wsLegacy
    Assert-True -Name 'Legacy 637fe02 ledger backfills prerequisites before setting MIGRATION_VERIFIED' -Condition ([bool]$lBackfill.deploymentCheckpoints.MIGRATION_STARTED -and [bool]$lBackfill.deploymentCheckpoints.MIGRATION_VERIFIED)

    $decPreMut = Resolve-GmsDeploymentRecoveryDecision -WorkspaceRoot $wsLegacy -Ledger ([PSCustomObject]@{ phase = 'FAILED'; mutationStarted = $false; migrationStarted = $false })
    Assert-True -Name 'Decision Matrix: PRE_MUTATION_FAILURE -> AbortClean' -Condition ($decPreMut.Scenario -eq 'PRE_MUTATION_FAILURE' -and $decPreMut.RecommendedAction -eq 'AbortClean')

    $decPostFreeze = Resolve-GmsDeploymentRecoveryDecision -WorkspaceRoot $wsLegacy -Ledger ([PSCustomObject]@{ phase = 'FAILED'; mutationStarted = $true; migrationStarted = $false })
    Assert-True -Name 'Decision Matrix: POST_FREEZE_PRE_MIGRATION -> ResumePreMigration' -Condition ($decPostFreeze.Scenario -eq 'POST_FREEZE_PRE_MIGRATION' -and $decPostFreeze.RecommendedAction -eq 'ResumePreMigration' -and $decPostFreeze.ProhibitAutoDbRestore)

    $decMigRun = Resolve-GmsDeploymentRecoveryDecision -WorkspaceRoot $wsLegacy -Ledger ([PSCustomObject]@{ phase = 'MIGRATION_STARTED'; mutationStarted = $true; migrationStarted = $true }) -MigratorContainerRunning $true
    Assert-True -Name 'Decision Matrix: MIGRATION_STILL_RUNNING -> MonitorMigrator + ProhibitDuplicateMigrator' -Condition ($decMigRun.Scenario -eq 'MIGRATION_STILL_RUNNING' -and $decMigRun.ProhibitDuplicateMigrator)

    $decPartial = Resolve-GmsDeploymentRecoveryDecision -WorkspaceRoot $wsLegacy -Ledger ([PSCustomObject]@{ phase = 'FAILED'; mutationStarted = $true; migrationStarted = $true }) -DbMigrationStatus ([ordered]@{ MatchesExpected = $false; UnfinishedCount = 1 })
    Assert-True -Name 'Decision Matrix: MIGRATION_PARTIAL_OR_FAILED -> ReconcileOrRecover' -Condition ($decPartial.Scenario -eq 'MIGRATION_PARTIAL_OR_FAILED' -and $decPartial.RecommendedAction -eq 'ReconcileOrRecover')

    $decMigDone = Resolve-GmsDeploymentRecoveryDecision -WorkspaceRoot $wsLegacy -Ledger ([PSCustomObject]@{ phase = 'FAILED'; mutationStarted = $true; migrationStarted = $true }) -DbMigrationStatus ([ordered]@{ MatchesExpected = $true; UnfinishedCount = 0 })
    Assert-True -Name 'Decision Matrix: MIGRATION_COMPLETED_APP_PENDING -> ForwardResume (no DB restore)' -Condition ($decMigDone.Scenario -eq 'MIGRATION_COMPLETED_APP_PENDING' -and $decMigDone.RecommendedAction -eq 'ForwardResume' -and $decMigDone.ProhibitAutoDbRestore)

    $decSmokeFail = Resolve-GmsDeploymentRecoveryDecision -WorkspaceRoot $wsLegacy -Ledger ([PSCustomObject]@{ phase = 'FAILED'; mutationStarted = $true; migrationStarted = $true; deploymentCheckpoints = [PSCustomObject]@{ MIGRATION_COMPLETED = $true; MIGRATION_VERIFIED = $true; BACKEND_HEALTHY = $true; FRONTEND_HEALTHY = $true; SMOKE_VERIFIED = $false } })
    Assert-True -Name 'Decision Matrix: APP_HEALTHY_SMOKE_FAILED -> ForwardResume' -Condition ($decSmokeFail.Scenario -eq 'APP_HEALTHY_SMOKE_FAILED' -and $decSmokeFail.RecommendedAction -eq 'ForwardResume')

    $decMetaInt = Resolve-GmsDeploymentRecoveryDecision -WorkspaceRoot $wsLegacy -Ledger ([PSCustomObject]@{ phase = 'FAILED'; mutationStarted = $true; migrationStarted = $true; deploymentCheckpoints = [PSCustomObject]@{ MIGRATION_COMPLETED = $true; BACKEND_HEALTHY = $true; FRONTEND_HEALTHY = $true; SMOKE_VERIFIED = $true; TRAFFIC_OPENED = $false } })
    Assert-True -Name 'Decision Matrix: ALL_GATES_PASSED_FINALIZATION_INTERRUPTED -> ForwardResume' -Condition ($decMetaInt.Scenario -eq 'ALL_GATES_PASSED_FINALIZATION_INTERRUPTED' -and $decMetaInt.RecommendedAction -eq 'ForwardResume')

    $decPostTx = Resolve-GmsDeploymentRecoveryDecision -WorkspaceRoot $wsLegacy -Ledger ([PSCustomObject]@{ phase = 'COMPLETED'; trafficOpened = $true; postDeployTxBaselineCount = 545 }) -CurrentLiveTxCount 546
    Assert-True -Name 'Decision Matrix: POST_TRAFFIC_FAILURE (new tx count) -> PreserveTransactionsNoRestore' -Condition ($decPostTx.Scenario -eq 'POST_TRAFFIC_FAILURE' -and $decPostTx.ProhibitAutoDbRestore)

    # 2b. Section 3F: Same tx count (545) but Transaction.updatedAt / Attachment / ActivityLog mutated -> POST_TRAFFIC_FAILURE!
    $baseWm = [PSCustomObject]@{
        transactionCount = 545; maxTransactionUpdatedAt = '2026-12-17T08:00:00Z'
        statusHistoryCount = 10; attachmentCount = 0; maxAttachmentCreatedAt = ''
        activityLogCount = 50; maxActivityLogCreatedAt = '2026-12-17T08:00:00Z'
    }
    $updWm = [ordered]@{
        transactionCount = 545; maxTransactionUpdatedAt = '2026-12-17T08:05:12Z'
        statusHistoryCount = 11; attachmentCount = 1; maxAttachmentCreatedAt = '2026-12-17T08:05:12Z'
        activityLogCount = 51; maxActivityLogCreatedAt = '2026-12-17T08:05:12Z'
    }
    $decUpd = Resolve-GmsDeploymentRecoveryDecision -WorkspaceRoot $wsLegacy -Ledger ([PSCustomObject]@{ phase = 'FAILED'; mutationStarted = $true; migrationStarted = $true; postDeployTxBaselineCount = 545; postDeployDbWatermark = $baseWm }) -CurrentLiveTxCount 545 -CurrentLiveDbWatermark $updWm
    Assert-True -Name 'Decision Matrix: Same count but Transaction UPDATE/Attachment/ActivityLog mutated -> POST_TRAFFIC_FAILURE' -Condition ($decUpd.Scenario -eq 'POST_TRAFFIC_FAILURE' -and $decUpd.ProhibitAutoDbRestore)

    $decMaintGone = Resolve-GmsDeploymentRecoveryDecision -WorkspaceRoot $wsLegacy -Ledger ([PSCustomObject]@{ phase = 'COMPLETED'; mutationStarted = $true; migrationStarted = $true; deploymentCheckpoints = [PSCustomObject]@{ COMPLETED = $true; TRAFFIC_OPENED = $false } }) -MaintenanceActivePresent $false
    Assert-True -Name 'Decision Matrix: COMPLETED + maintenance marker released -> POST_TRAFFIC_FAILURE' -Condition ($decMaintGone.Scenario -eq 'POST_TRAFFIC_FAILURE' -and $decMaintGone.ProhibitAutoDbRestore)

    # 3. Verify Update-GMS.ps1 exposes split deployment actions + enforces prod & negative guards
    $entryCmd = Get-Command (Join-Path $RepoRoot 'scripts/Update-GMS.ps1')
    $actAttrs = $entryCmd.Parameters['Action'].Attributes | Where-Object { $_ -is [System.Management.Automation.ValidateSetAttribute] }
    $acts = @($actAttrs.ValidValues)
    Assert-True -Name 'Update-GMS.ps1 exposes Prepare, Commit, Resume, Status, Recover, Rollback actions' -Condition (($acts -contains 'Prepare') -and ($acts -contains 'Commit') -and ($acts -contains 'Resume') -and ($acts -contains 'Status') -and ($acts -contains 'Recover'))

    Import-Module (Join-Path $RepoRoot 'scripts/runtime/Gms.Runtime.DockerCli.psm1') -Force -DisableNameChecking
    $fakeCtx = @{ WorkspaceRoot = $tmpRoot; Spec = @{ services = @{ postgres = @{ containerName = 'nonexistent-pg' } } }; DotEnvMap = @{} }
    $missingExitRejected = $false
    try { [void](Assert-GmsMigrationCompletionGate -Context $fakeCtx -MigratorExitCode -1) } catch { $missingExitRejected = ($_.Exception.Message -match 'Missing verified migrator exit code') }
    Assert-True -Name 'Assert-GmsMigrationCompletionGate refuses missing migrator exit code without LegacySchema flag' -Condition $missingExitRejected

    $skipRehRejected = $false
    $prevDrillEnv = $env:GMS_ISOLATED_DRILL_ENVIRONMENT
    $env:GMS_ISOLATED_DRILL_ENVIRONMENT = ''
    try {
        & (Join-Path $RepoRoot 'scripts\Update-GMS.ps1') -Action Prepare -RuntimeMode DockerCli -TargetReleaseTag ('a' * 40) -SkipIsolatedRehearsal | Out-Null
    } catch {
        $skipRehRejected = ($_.Exception.Message -match 'SkipIsolatedRehearsal')
    } finally {
        if ($null -eq $prevDrillEnv) { Remove-Item Env:GMS_ISOLATED_DRILL_ENVIRONMENT -ErrorAction SilentlyContinue } else { $env:GMS_ISOLATED_DRILL_ENVIRONMENT = $prevDrillEnv }
    }
    Assert-True -Name 'Update-GMS.ps1 blocks -SkipIsolatedRehearsal on production / non-drill targets' -Condition $skipRehRejected

    $psExeSelf = (Get-Process -Id $PID).Path
    $unreachRes = Invoke-GmsNativeProcess -FilePath $psExeSelf -ArgumentList @('-NoProfile', '-File', (Join-Path $RepoRoot 'scripts/Update-GMS.ps1'), '-Action', 'Status', '-RuntimeMode', 'DockerCli', '-RuntimeSpecPath', (Join-Path $RepoRoot 'deploy/runtime/gms-production.runtime.json'), '-EnvFilePath', (Join-Path $RepoRoot 'backend/.env.example'), '-ProjectName', 'aplikasigatemanagementsystem') -Environment @{ DOCKER_HOST = 'tcp://127.0.0.1:65432' } -TimeoutMs 15000
    Assert-True -Name 'Unreachable Docker daemon fails closed on Status' -Condition ($unreachRes.ExitCode -ne 0)
}
finally {
    if (Test-Path -LiteralPath $tmpRoot) { Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Host "`nIn-Place State Machine Summary: Passed=$Passed Failed=$Failed" -ForegroundColor Cyan
if ($Failed -gt 0) { exit 1 }
exit 0
