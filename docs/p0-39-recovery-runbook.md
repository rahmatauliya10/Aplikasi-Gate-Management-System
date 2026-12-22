# FMS-SKD recovery: operator hold and decision procedure

**NO-GO until the change owner signs off the new control-plane release.** This document does not supply a released SHA, authorize a restore, or supersede a stopped recovery. Do not use PR #38, a branch tip, local edits, or a checked-in release-proof directory as release evidence. Run only on the authorized GMS host in Windows PowerShell 5.1. Never run these operations against production from development. For controlled in-place forward deployment and resumable forward recovery (`Prepare`, `Commit`, `Status`, `Resume`), see [gms-in-place-deployment-runbook.md](gms-in-place-deployment-runbook.md).

## 1. Release admission (before accessing production)

The incident ticket must contain the reviewed merge SHA, successful mandatory CI results (including historical migrations, immutable backend, both shells, staging and DR failure injection), release workflow/run and artifact IDs, the GitHub `production-release-proof` archive digest, image digest attestations, and the approved immutable source and runtime-spec hashes. Verify that the run is for that exact SHA and artifact, not an earlier run with the same name. Verify the archive bytes **before** extraction. Place the archive and its extracted data in separate fresh directories; keep scripts in a separate trusted immutable release directory. Do not alter an already-attested tree. Verify the recovered application image digests independently against the approved **8050dc6** release; they are not the control-plane image digests.

Set `$Control`, `$ControlSha`, `$Proof`, `$Archive`, `$ArchiveSha256`, `$Spec` and `$SpecSha` from the approved record: respectively the absolute new control-plane checkout, full Git SHA, extracted proof directory, original ZIP path, its SHA256 (hex), production runtime specification path and ledger-bound SHA256. Do not derive expected hashes from the files under test. Do not use the production root or state root as a scratch directory.

```powershell
$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSVersion.Major -ne 5 -or $PSVersionTable.PSVersion.Minor -ne 1) { throw 'Use Windows PowerShell 5.1' }
if ($ControlSha -notmatch '^[0-9a-f]{40}$' -or $ControlSha -eq '9e5dca971c38fdefc8f312ff0ce35af6f4dde8b4') { throw 'Unapproved control plane' }
$source = git -C $Control rev-parse HEAD
if ($LASTEXITCODE -ne 0 -or $source -ne $ControlSha) { throw 'Wrong checkout' }
$changes = git -C $Control status --porcelain --untracked-files=all
if ($LASTEXITCODE -ne 0 -or $changes) { throw 'Use clean immutable source' }
if ((Get-FileHash -LiteralPath $Archive -Algorithm SHA256).Hash -ne $ArchiveSha256) { throw 'Proof archive mismatch' }
$v = @{
    TargetReleaseSha = $ControlSha; WorkspaceRoot = $Control
    ChecksumsPath = Join-Path $Proof 'RELEASE_CHECKSUMS.sha256'
    ProvenanceManifestPath = Join-Path $Proof 'release_manifest_provenance.json'
    ReleaseManifestPath = Join-Path $Proof 'release_manifest.json'
    AttestationEvidenceDir = Join-Path $Proof 'attestations'
    RuntimeSpecPath = $Spec; ExpectedRuntimeSpecSha256 = $SpecSha
    RequireManifest = $true; VerifyAttestation = $true
}
& (Join-Path $Control 'scripts\verify-release-integrity.ps1') @v
if ($LASTEXITCODE -ne 0) { throw 'Integrity or attestation failed' }
```

Do not skip binary signature checks or accept missing evidence. The image attestations do not by themselves sign the ZIP.

## 2. Re-read live facts without starting writers

Use the approved incident inspection procedure. Record counts and allowlisted identifiers only. Do **not** print the environment file, password column, Docker configuration, hash, JWT, or unfiltered logs. Confirm host identity, local Rancher Desktop Docker CLI, intended database and volume, PostgreSQL 15, healthy PostgreSQL/nginx/frontend, stopped backend, disabled GMS production autostart, maintenance markers and no competing operation. In the baseline, the backend exited 143. Confirm the 545 transactions, 21 users, zero attachments, `User.id` text, `User.password` text (no physical `passwordHash`), enum role, and timestamp-without-time-zone expiry. Confirm the bound PostgreSQL 17 custom archive, its signature and SHA256. The database AppSetting installation UUID and environment ID must match the ticket and manifest; restore permission must be `FALSE`. Verify Pacific 55/66 remain HTTP 200 using the approved read-only health check. Any unexpected change requires reconciliation before continuing. Never restart Windows, Rancher Desktop, WSL, IIS, or Pacific; never change ports, security controls, services outside GMS, or `D:\Aplikasi\Pacific`.

For the following read-only gate, set `$Op`, `$Backup`, `$Uuid` from the signed incident ticket (durable runtime operation ID, backup ID, installation UUID), **not** from discovered JSON; `$Project` must be the reviewed project name. `$State` is not the control-plane checkout. Never select a newer backup or edit ledger JSON to force a match.

```powershell
$State = 'D:\GMS-Release-8050dc6'
$Prod = 'D:\GMS-Production'
$EnvFile = Join-Path $State 'backend\.env'
$Target = '8050dc63c1ac0396f872a5ed9632d64198ecb0cc'
foreach ($file in @($EnvFile, "$State\maintenance.flag", "$State\maintenance\active")) {
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { throw 'Expected production file or maintenance marker missing' }
}
$l = Get-Content -Raw -LiteralPath "$State\maintenance\runtime-ledger.json" | ConvertFrom-Json
$r = Get-Content -Raw -LiteralPath "$State\maintenance\recovery-state.json" | ConvertFrom-Json
if (!$Op -or !$Backup -or !$Uuid -or $l.operationId -ne $Op -or $l.dbInstallationUuid -ne $Uuid -or $l.migrationStarted -isnot [bool] -or !$l.migrationStarted) { throw 'Wrong operation or installation' }
if ($l.previousReleaseSha -notin @($Target, $Target.Substring(0,7))) { throw 'Wrong recovery target' }
if ((Get-FileHash -LiteralPath $l.rollbackManifestPath).Hash -ne $l.rollbackManifestSha256) { throw 'Backup manifest changed' }
$m = Get-Content -Raw -LiteralPath $l.rollbackManifestPath | ConvertFrom-Json
if ($m.backupId -ne $Backup -or $m.installationUuid -ne $Uuid -or $m.environmentId -ne 'GMS-PROD-FMS-SKD' -or $r.backupId -ne $Backup) { throw 'Backup binding mismatch' }
if ($r.dbRestoreExecuted -isnot [bool] -or !$r.recoveryOperationId) { throw 'Incomplete recovery ledger' }
if ($r.status -eq 'PREPARED' -and !$r.dbRestoreExecuted -and $l.phase -eq 'FAILED' -and !$l.checkpoints.dbRestoreVerified) {
    $mode = 'FullRecovery'
} elseif ($r.status -eq 'VERIFIED' -and $r.dbRestoreExecuted -and $r.recoveryOperationId -eq $Op -and $l.phase -notin @('COMPLETED','ROLLBACK_COMPLETED','')) {
    $mode = 'VerificationOnlyResume'
} else { throw 'STOP: inconsistent, finished, or ambiguous operation; neither restore nor resume is authorized' }
Import-Module (Join-Path $Control 'scripts\runtime\Gms.Runtime.Common.psm1') -Force -DisableNameChecking
$binding = Assert-GmsRecoveryLedgerBinding -Ledger $l -RuntimeSpecPath $Spec -OperatorExpectedInstallationUuid $Uuid -OperatorPreviousReleaseTag $l.previousReleaseSha -OperatorRollbackManifestPath $l.rollbackManifestPath
$plan = Resolve-GmsRecoveryResumePlan -WorkspaceRoot $State -OperationId $Op -RollbackManifestPath $l.rollbackManifestPath -RequireDbRollback $true
if ($plan.Mode -ne $mode -or [bool]$plan.SkipDatabaseRestore -ne ($mode -eq 'VerificationOnlyResume')) { throw 'Operator and orchestrator plans disagree' }
$plan | Select-Object Mode,SkipDatabaseRestore,RecoveryOperationId
```

A *known legacy* PREPARED ID may differ **only** when the incident owner independently reconciles it to this same backup, environment, state root and failed operation and confirms no restore began. Only the orchestrator may reconcile it. A VERIFIED ID mismatch is always NO-GO. RESTORING, RESTORED and UPLOADS_PROMOTING are ambiguous: neither mode is permitted. Missing, stale, corrupt, conflicting or replaced evidence is also NO-GO. Never move, clear or recreate a ledger or marker. If already complete, do not run recovery again.

## 3. Hardened recovery authorization wrapper (Windows PowerShell 5.1)

Only after **both** release and on-host gates are signed off: do **not** run `gms-production-restore.ps1` directly, do **not** manually set `GMS_RESTORE_ALLOWED = 'TRUE'` outside `try/finally`, and do **not** bypass execution policy. Use the reviewed single wrapper ``scripts/Invoke-FmsSkdRecovery.ps1``, which:

1. Enforces Windows PowerShell 5.1 and revalidates `runtime-ledger.json`, `recovery-state.json`, maintenance markers, backup manifest hash, and orchestrator plan mode (`FullRecovery` vs `VerificationOnlyResume`).
2. Rejects finished (`COMPLETED`, `ROLLBACK_COMPLETED`), incomplete, or ambiguous (`RESTORING`, `RESTORED`, `UPLOADS_PROMOTING`) states before prompting.
3. Revalidates live PostgreSQL `GMS_ENVIRONMENT_ID`, `GMS_INSTALLATION_UUID`, and `GMS_RESTORE_ALLOWED` immediately before authorization (revoking and halting if a stale non-`FALSE` value is found).
4. Prompts least-privilege operator credentials via `Get-Credential` (preferred: `SECURITY`; scoped `WAREHOUSE`/`QC` allowed; `ADMIN` discouraged), prints emergency cleanup SQL, and requires exact typed confirmation `CONFIRM <Mode> <Op>`.
5. Enables `GMS_RESTORE_ALLOWED = 'TRUE'` **only** during `FullRecovery` (never during `VerificationOnlyResume`), invokes `Update-GMS.ps1 -Action Recover` via `&` (so early child `exit` codes do not bypass `finally`), never retries automatically on failure, and unconditionally revokes and verifies `GMS_RESTORE_ALLOWED = 'FALSE'` in `finally`.

```powershell
# Run in a fresh Windows PowerShell 5.1 session (NO -ExecutionPolicy Bypass, NO -Force retry loop):
$p = @{
    ControlPlaneRoot           = $Control
    StateRoot                  = $State
    RuntimeSpecPath            = $Spec
    EnvFilePath                = $EnvFile
    ProjectName                = $Project
    RuntimeMode                = 'DockerCli'
    ExpectedEnvironmentId      = 'GMS-PROD-FMS-SKD'
    ExpectedInstallationUuid   = $Uuid
    ExpectedOperationId        = $Op
    ExpectedBackupId           = $Backup
    ExpectedPreviousReleaseSha = '8050dc63c1ac0396f872a5ed9632d64198ecb0cc'
}
& (Join-Path $Control 'scripts\Invoke-FmsSkdRecovery.ps1') @p
if ($LASTEXITCODE -ne 0) {
    Write-Warning 'Recovery stopped. Verify GMS_RESTORE_ALLOWED=FALSE read-only and escalate; do NOT retry.'
}
```

> [!CAUTION]
> If PowerShell is terminated abruptly (`taskkill /F`, host reboot, power loss) before the `finally` block executes, inspect and revoke `GMS_RESTORE_ALLOWED` immediately inside PostgreSQL before touching any writer container:
> ```sql
> SELECT key, value FROM "AppSetting" WHERE key IN ('GMS_RESTORE_ALLOWED', 'RESTORE_ALLOWED');
> UPDATE "AppSetting" SET value = 'FALSE', "updatedAt" = NOW() WHERE key IN ('GMS_RESTORE_ALLOWED', 'RESTORE_ALLOWED');
> ```

### Proposed Recovery Operator Role Policy (Pending Formal Change-Owner Approval)

Audit of the historical `8050dc6` backend authorization contract (`AuthController`, `TransactionsController`, `JwtAuthGuard`, `RolesGuard`, `AuthorizationScopeService`) for the strict read-only smoke test (`scripts/prod-smoke-readonly.js --strict-auth --require-passed`) establishes:

1. **Authenticated endpoints invoked by strict smoke**:
   - `POST /api/auth/login`: Public endpoint; requires `isDeleted=false`, `isActive=true`, `<5` `LOGIN_FAILED` rows in `ActivityLog` within 15 minutes, Argon2id hash match on `User.password`, and non-expired temporary password.
   - `GET /api/auth/me`: Guarded by `JwtAuthGuard` + `@AllowMustChangePassword()`, no `@Roles(...)`. Accepts any active role (`ADMIN`, `SECURITY`, `WAREHOUSE`, `QC`).
   - `GET /api/transactions/active`: Guarded by `JwtAuthGuard` (without `@AllowMustChangePassword()`, so `mustChangePassword=true` returns HTTP `403 PASSWORD_CHANGE_REQUIRED`) + `RolesGuard` (no `@Roles(...)`), and filtered by `AuthorizationScopeService.getTransactionScope(user)`:
     - `SECURITY`: Global transaction read scope without requiring `UserWarehouseAccess` rows; lacks `ADMIN`, `WAREHOUSE`, and `QC` privileges. **Preferred least-privilege recovery smoke role.**
     - `WAREHOUSE` and `QC`: Permitted **only** when at least one `UserWarehouseAccess` process scope (`GBB`, `GBJ`, `GSP`) is assigned; scopeless accounts fail `GET /api/transactions/active` (`AuthorizationScopeService.assertScopeNotEmpty` throws `ForbiddenException`, which in `8050dc6` surfaces inside `TransactionsService.findActive`'s `try/catch` as HTTP `500`). Narrowest write surface, suitable when scoped.
     - `ADMIN`: Passes all endpoints via `RolesGuard` bypass, but violates least privilege and is **not recommended** for routine recovery smoke verification unless explicitly approved as a break-glass fallback.
2. **Pre-mutation enforcement**: `Assert-GmsSmokeAuthReadiness` enforces the actual backend contract (`isDeleted=false`, `isActive=true`, `<5` recent `LOGIN_FAILED`, `mustChangePassword=false`, non-expired temporary password, `UserWarehouseAccess` non-empty for `WAREHOUSE`/`QC`, Argon2id password verification) without introducing an unapproved `SECURITY`-only production block.

## 4. Exit criteria

On failure or uncertain exit: stop, verify `GMS_RESTORE_ALLOWED=FALSE` read-only, retain maintenance, preserve ledgers/evidence and escalate. If permission is not FALSE or maintenance is missing, treat this as an incident, not a retry instruction. Never automatically rerun any failed restore. After success: require operation-bound strict smoke evidence using least privilege, immutable 8050dc6 service digests, `ROLLBACK_COMPLETED`, intact counts/attachments and role reconciliation, restored permission FALSE, maintenance cleared **after** smoke, and unchanged non-GMS health. Record redacted results, run/artifact IDs and approved hashes. Exit code or healthy containers alone do not authorize reopening production.
