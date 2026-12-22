# GMS Controlled In-Place Production Deployment & Resumable Migration Runbook (Windows PowerShell 5.1)

**Scope:** Authorized operators on **FMS-SKD** running **Windows PowerShell 5.1** under organizational `RemoteSigned` policy (**without** `-ExecutionPolicy Bypass`).
**Runtime Mode:** `-RuntimeMode DockerCli` using immutable `@sha256:...` digests and `deploy\runtime\gms-production.runtime.json`.

> [!CAUTION]
> **Production Protection Boundaries:** NEVER modify or restart Windows, Rancher Desktop, WSL, IIS, Pacific (`port 55` / `port 66`), Trend Micro, Windows Firewall, Smart App Control, PostgreSQL data volumes, or historical backups/releases outside explicit Change-Owner authorization. Never pass `-ExecutionPolicy Bypass`.

---

## 1. Read-Only Baseline Audit (Required Before Any Production Deployment or Recovery)

Run before planning or authorizing any `Prepare`, `Commit`, `Resume`, or `Recover` window:

```powershell
$Control = 'C:\gms\release_control'  # verified immutable control-plane release dir
$Spec    = 'C:\gms\deploy\runtime\gms-production.runtime.json'
$EnvFile = 'C:\gms\backend\.env'

powershell.exe -NoProfile -File (Join-Path $Control 'scripts\Update-GMS.ps1') `
  -Action Status -RuntimeMode DockerCli -RuntimeSpecPath $Spec -EnvFilePath $EnvFile | ConvertFrom-Json
```

Also inspect read-only on host:
- Running containers & image digests: `docker ps -a --format "table {{.Names}}\t{{.Image}}\t{{.Status}}"`
- Maintenance markers & ledger: `C:\gms\maintenance\active`, `C:\gms\maintenance.flag`, `C:\gms\maintenance\runtime-ledger.json`, `C:\gms\state\active-release.json`
- Pacific listeners untouched: `Get-NetTCPConnection -LocalPort 55,66 -State Listen`
- Applied migrations in PostgreSQL (read-only): `SELECT migration_name, checksum, finished_at FROM "_prisma_migrations" ORDER BY started_at;`

---

## 1B. Release Acquisition & Independent Checksum / Sigstore Attestation Verification

Download the immutable release bundle and verify checksums + provenance manifest + Sigstore attestations **before** running `Prepare` (do NOT pull mutable `:latest` tags):

```powershell
$TargetSha = '<40-CHAR-TARGET-GIT-SHA>'
$Manifest  = Join-Path $Control 'artifacts\release-proof\release_manifest.json'
$SpecSha   = (Get-FileHash -LiteralPath $Spec -Algorithm SHA256).Hash.ToLowerInvariant()

# 1. Acquire immutable release control-plane artifacts & pull exact @sha256 images
gh release download "v-$TargetSha" --repo rahmatauliya10/Aplikasi-Gate-Management-System --dir $Control
docker pull "ghcr.io/rahmatauliya10/gms-backend@sha256:<64-HEX>"
docker pull "ghcr.io/rahmatauliya10/gms-frontend@sha256:<64-HEX>"
docker pull "ghcr.io/rahmatauliya10/gms-backend-migrator@sha256:<64-HEX>"

# 2. Verify SHA-256 release checksums, provenance manifest, and GitHub Sigstore attestations independently
powershell.exe -NoProfile -File (Join-Path $Control 'scripts\verify-release-integrity.ps1') `
  -TargetReleaseSha $TargetSha `
  -WorkspaceRoot $Control `
  -ReleaseManifestPath $Manifest `
  -RuntimeSpecPath $Spec `
  -ExpectedRuntimeSpecSha256 $SpecSha `
  -BackendDigest 'sha256:<64-HEX>' `
  -FrontendDigest 'sha256:<64-HEX>' `
  -MigratorDigest 'sha256:<64-HEX>' `
  -RequireManifest `
  -VerifyAttestation
```

---

## 2. Phase 1 — Online `Prepare` (Production Remains 100% Online)

All release validation, image staging, role/storage checks, preliminary backup, and **isolated disposable migration + backend rehearsal** execute while live production continues serving traffic cleanly:

```powershell
powershell.exe -NoProfile -File (Join-Path $Control 'scripts\Update-GMS.ps1') `
  -Action Prepare `
  -RuntimeMode DockerCli `
  -RuntimeSpecPath $Spec `
  -ExpectedRuntimeSpecSha256 $SpecSha `
  -EnvFilePath $EnvFile `
  -TargetReleaseTag $TargetSha `
  -TargetManifestPath $Manifest `
  -BackendDigest 'sha256:<64-HEX>' `
  -FrontendDigest 'sha256:<64-HEX>' `
  -MigratorDigest 'sha256:<64-HEX>' `
  -PreviousReleaseTag '637fe0251430ee40a056cf7dc3f00078c71a4c40' `
  -PreviousBackendDigest 'sha256:2fbcb98b5ee705cbd8172e56f97604d52bccaa36ec1e1b3a73f2d1bb307775dd' `
  -PreviousFrontendDigest 'sha256:86e3cd916e26912e7ad4a58fa21d0e20d86f11cb6b69101b83dbdfbad77f9bd6' `
  -PreviousMigratorDigest 'sha256:10579c0fae26d417b02d56f234fdeb6b16a5062144c700015adb7baf89f89458'
```

- Output: `C:\gms\maintenance\deploy-prepared.json` (`status = PREPARATION_COMPLETED`) and `C:\gms\deploy\prepare-readiness-<id>.json`.
- If `Prepare` fails at any check: abort cleanly. Live production backend, frontend, PostgreSQL, and maintenance state were **not** touched.

---

## 3. Phase 2 — Controlled `Commit` (Maintenance Window)

Execute only after `-Action Prepare` succeeds and the maintenance window is authorized. Supply a `SECURITY` smoke operator account (or `WAREHOUSE`/`QC` with non-empty `UserWarehouseAccess` scope) securely at runtime:

```powershell
$secUser = Read-Host 'Smoke operator username (SECURITY recommended)'
$secPass = Read-Host 'Smoke operator password' -AsSecureString
$bstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($secPass)
try {
    $plainPass = [System.Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr)
    powershell.exe -NoProfile -File (Join-Path $Control 'scripts\Update-GMS.ps1') `
      -Action Commit `
      -RuntimeMode DockerCli `
      -RuntimeSpecPath $Spec `
      -ExpectedRuntimeSpecSha256 $SpecSha `
      -EnvFilePath $EnvFile `
      -TargetReleaseTag $TargetSha `
      -TargetManifestPath $Manifest `
      -BackendDigest 'sha256:<64-HEX>' `
      -FrontendDigest 'sha256:<64-HEX>' `
      -MigratorDigest 'sha256:<64-HEX>' `
      -PreviousReleaseTag '637fe0251430ee40a056cf7dc3f00078c71a4c40' `
      -PreviousBackendDigest 'sha256:2fbcb98b5ee705cbd8172e56f97604d52bccaa36ec1e1b3a73f2d1bb307775dd' `
      -PreviousFrontendDigest 'sha256:86e3cd916e26912e7ad4a58fa21d0e20d86f11cb6b69101b83dbdfbad77f9bd6' `
      -PreviousMigratorDigest 'sha256:10579c0fae26d417b02d56f234fdeb6b16a5062144c700015adb7baf89f89458' `
      -SmokeOperatorUser $secUser `
      -SmokeOperatorPassword $plainPass `
      -MigrationTimeoutSeconds 600
} finally {
    [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    Remove-Variable plainPass -ErrorAction SilentlyContinue
}
```

### Mandatory Migration Completion Gate & Monitor Timeout (`exit 125`)
- Migrator executes detached via `Invoke-GmsDockerCliResilientMigrator` with `com.gms.operation-id` binding and durable log streaming (`C:\gms\maintenance\logs\migrator-<opId>.log`).
- If `-MigrationTimeoutSeconds` expires while the migrator is still running, `Update-GMS.ps1` **does NOT kill the running migrator** and exits **`125`**. Re-run `-Action Status` to inspect live container & PostgreSQL advisory lock status, and `-Action Resume` to attach and await completion without launching a duplicate migrator.
- Target backend startup (`BACKEND_HEALTHY`) is gated behind `MIGRATION_VERIFIED = true` (`exit 0`, zero PostgreSQL advisory locks, exact migration inventory, 0 unfinished/unexpected rows, 64-hex checksum match, core tables/PKs/FK integrity, `verify-migration-invariants.js`, `enforce-audit-immutability.js`).

---

## 4. Recovery Decision Matrix & Safe `-Action Resume`

Always run `-Action Status` first when any deployment or cutover is interrupted:

| Observed Scenario | Decision Action | DB Restore? | Operator Command |
|---|---|---|---|
| `PRE_MUTATION_FAILURE` | `AbortClean` | **No** | Fix precheck; production still online |
| `POST_FREEZE_PRE_MIGRATION` | `ResumePreMigration` | **No** | Re-run `-Action Prepare` + `-Action Commit`, OR `-Action Rollback -NoSchemaChangeVerified` |
| `MIGRATION_STILL_RUNNING` | `MonitorMigrator` | **No** | Wait & run `-Action Status` / `-Action Resume` (duplicate migrator blocked) |
| `MIGRATION_PARTIAL_OR_FAILED` | `ReconcileOrRecover` | Inspect first | Keep maintenance active; inspect `_prisma_migrations` + logs before forward fix or approved `-Action Recover` |
| `MIGRATION_COMPLETED_APP_PENDING` | `ForwardResume` | **No** | Run `-Action Resume` (as in `637fe02` incident recovery) |
| `APP_HEALTHY_SMOKE_FAILED` | `ForwardResume` | **No** | Fix transient service/auth condition, run `-Action Resume` |
| `ALL_GATES_PASSED_FINALIZATION_INTERRUPTED` | `ForwardResume` | **No** | Run `-Action Resume` to reconcile metadata & release maintenance |
| `POST_TRAFFIC_FAILURE` | `PreserveTransactionsNoRestore` | **PROHIBITED** | Preserve live transactions; investigate forward fix (`gms-production-restore.ps1` NOT invoked automatically) |

Execute forward recovery when recommended (`RecommendedAction = ForwardResume` or `MonitorMigrator`) — note `-Action Resume` re-verifies immutable release checksums, provenance manifest, and Sigstore attestations:

```powershell
powershell.exe -NoProfile -File (Join-Path $Control 'scripts\Update-GMS.ps1') `
  -Action Resume `
  -RuntimeMode DockerCli `
  -RuntimeSpecPath $Spec `
  -ExpectedRuntimeSpecSha256 $SpecSha `
  -EnvFilePath $EnvFile `
  -TargetReleaseTag $TargetSha `
  -TargetManifestPath $Manifest `
  -BackendDigest 'sha256:<64-HEX>' `
  -FrontendDigest 'sha256:<64-HEX>' `
  -MigratorDigest 'sha256:<64-HEX>' `
  -SmokeOperatorUser $secUser `
  -SmokeOperatorPassword $plainPass
```

If an incident truly requires database rollback (partial/irrecoverable migration BEFORE operational traffic resumed), follow [p0-39-recovery-runbook.md](p0-39-recovery-runbook.md) using the reviewed authorization wrapper (`Invoke-FmsSkdRecovery.ps1`).

---

## 4B. Final Production Acceptance Checks

Run after `-Action Commit` or `-Action Resume` exits `0`:

```powershell
# 1. Confirm COMPLETED / TRAFFIC_OPENED in durable ledger & zero maintenance markers
powershell.exe -NoProfile -File (Join-Path $Control 'scripts\Update-GMS.ps1') `
  -Action Status -RuntimeMode DockerCli -RuntimeSpecPath $Spec -EnvFilePath $EnvFile | ConvertFrom-Json

# 2. Verify maintenance flags removed, liveness/readiness HTTP 200, and Pacific 55/66 unaffected
Test-Path 'C:\gms\maintenance\active'; Test-Path 'C:\gms\maintenance.flag'  # Both must be False
(Invoke-WebRequest -Uri 'http://127.0.0.1:8080/api/health/liveness' -UseBasicParsing).StatusCode
Get-NetTCPConnection -LocalPort 55,66 -State Listen
```

---

## 5. Post-Deployment Metadata Reconciliation Procedure

Every successful `Commit` / `Resume` atomically reconciles:
1. `C:\gms\deploy\release_manifest.json` (`migrationInventory` checksums queried live from `_prisma_migrations`, full 40-char `gitSha/buildSha/ciPassedSha/releaseSha`, immutable `backend/frontend/migrator` digests).
2. `C:\gms\deploy\releases\<TargetReleaseTag>.json` and `C:\gms\deploy\releases\stable.json`.
3. `C:\gms\deploy\current_release.txt`.
4. `C:\gms\state\active-release.json` (only updated after `SMOKE_VERIFIED = true`).
5. `C:\gms\maintenance\runtime-ledger.json` (`COMPLETED`, `TRAFFIC_OPENED = true`, `postDeployTxBaselineCount`, and phase `timingsMs`), removing stale `deploy-prepared.json` and clearing maintenance **last**.
