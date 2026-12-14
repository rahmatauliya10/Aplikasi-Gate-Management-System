# GMS Dual-Runtime Deployment & Recovery Runbook

## 1. Architecture Overview (Smart App Control Compatible)

On Windows Server / Workstation hosts with **Smart App Control** (`VerifiedAndReputablePolicyState = 1`), Rancher Desktop's upstream `docker-compose.exe` binary lacks an Authenticode signature and is blocked by Windows Application Control Policy. In contrast, `docker.exe` (`CN=SUSE LLC`), `nerdctl.exe`, and `rdctl.exe` carry valid Authenticode signatures trusted by Smart App Control.

To deploy safely without disabling Smart App Control, Defender, Registry policies, or bypassing policy via WSL:

- **Single Business-Logic Orchestrator**: `scripts/deploy-with-rollback.ps1` retains all provenance verification, transaction drain, pre-deploy backup, migration drift/duplicate guards, maintenance freeze, smoke gate, and rollback logic.
- **Explicit Dual Runtime Adapters**:
  - `scripts/runtime/Gms.Runtime.Common.psm1`: Schema & security invariant validation, explicit adapter selection (no silent fallback), shared `deployment.lock`, ACL-restricted & secret-sanitized snapshots, crash recovery ledger, and Postgres/volume/mount guards.
  - `scripts/runtime/Gms.Runtime.Compose.psm1`: Wraps `docker compose -p <ProjectName> -f <ComposeFile>` for standard CI/Linux/dev hosts.
  - `scripts/runtime/Gms.Runtime.DockerCli.psm1`: Orchestrates containers directly through signed `docker.exe` using declarative runtime specs without invoking `docker-compose.exe` and without forging fake Compose metadata labels.
- **Declarative Runtime Specs**:
  - `deploy/runtime/gms-production.runtime.schema.json`: Formal schema enforcing internal `db-net`, zero host exposure of `3001`/`5432`/`5433`, protected `postgres` container/volume, `no-new-privileges:true`, `capDrop: ALL`, logging caps, and healthchecks.
  - `deploy/runtime/gms-production.runtime.json`: Parity specification matching `docker-compose.prod.yml`.
  - `deploy/runtime/gms-localbackup.runtime.json`: FMS-SKD HTTP `8080` named-volume specification matching separate `backend` vs `migrator` local backup mounts.
- **Operator Entry Point**: `scripts/Update-GMS.ps1`.

---

## 2. Security & Reliability Controls (P0-01 to P0-09 Hardened)

1. **Smart App Control Preserved (`P0-08`)**: Smart App Control stays active (`VerifiedAndReputablePolicyState = 1`). `Select-GmsRuntimeAdapter` checks Authenticode signature validity on Windows (`Valid`, `CN=SUSE LLC`). `-SkipBinarySignatureCheck` is **strictly rejected** on Windows production in `Update-GMS.ps1`, `deploy-with-rollback.ps1`, and `gms-autostart-watchdog.ps1`.
2. **Mandatory Independent Release Verifier (`P0-08` / `FIX B`)**: `Update-GMS.ps1 -Action Deploy` unconditionally runs `scripts/verify-release-integrity.ps1` **before** importing runtime deployment modules (`Gms.Runtime.*.psm1`). It validates exact 40-char release SHA, 100% of `RELEASE_CHECKSUMS.sha256` & `release_manifest_provenance.json` entries (including all mandatory runtime/adapter/recovery scripts and all Prisma migration SQLs), mandatory release manifest fields (`migrationInventory`, `IMMUTABLE_DIGEST_ONLY`), `-RuntimeSpecPath` hash consistency (`-ExpectedRuntimeSpecSha256`), and cryptographic Sigstore SLSA attestations for all 3 image digests **exclusively** via Authenticode-verified `gh.exe` (`O="GitHub, Inc."`) running `gh attestation verify` against the official GitHub/Sigstore trust root (online or offline `--bundle`). Bundle-colocated `trusted_root.jsonl` files are rejected fail-closed, `-CustomTrustedRootPath` requires explicit `-AllowApprovedCustomTrustedRoot` plus verified `-ExpectedCustomTrustedRootSha256`, and unverified metadata/REST fallbacks are strictly prohibited.
3. **Preserved Existing Nginx HTTP 8080/443 Gateway (`P0-01`)**: `gms-localbackup.runtime.json` uses `"mode": "nginx-proxy-existing-http-8080"` with `requireNginx: true`, `preserveExistingNginx: true`, empty `frontend.ports` and `backend.ports` (zero host exposure of port 3001 or 5432), preserved `gate-system-nginx` (`8080:80`, `443:443`), internal DNS verification (`backend:3001`, `frontend:80`), and controlled `nginx -s reload` after container replacement without recreating `gate-system-nginx`.
4. **Bidirectional Mount & Protected Volume Parity (`P0-02`)**: `Assert-GmsExistingMountsAndVolumes` enforces two-way mount parity across all declared services (`pgdata`, `postgres_init_roles`, `audit_logs`, `uploads`, `backups_local_backend`, `backups_local_migrator`, `backups_nas`, `maintenance`, and Nginx binds). Both missing declared mounts and unexpected extra mounts or RO/RW mismatches fail preflight closed.
5. **Strict Least-Privilege DB Allowlists (`P0-03`)**: `Build-GmsServiceEnvironmentMap` constructs isolated environment maps per service (`gms_app` for backend, `gms_owner` for migrator, `gms_backup` for backup URLs) with URL-encoded credentials (`[Uri]::EscapeDataString`), stripping `.env` secrets (`POSTGRES_PASSWORD`, `GMS_OWNER_PASSWORD`, `GMS_RESTORE_PASSWORD`, and JWT secrets from migrator) with **zero fallback to `postgres`**.
6. **Atomic Concurrency Lock & Safe Watchdog (`P0-05`)**: Shared state-root Named Mutex (`Local\GMS_Runtime_OpLock_<hash16>`) plus persistent-inode `maintenance/deployment.lock` coordinates `Update-GMS.ps1`, `deploy-with-rollback.ps1`, `gms-production-restore.ps1`, and `gms-autostart-watchdog.ps1`. Watchdog holds the lock across recovery, enforces `docker update --restart=no` + stop on frozen/dirty ledgers (`exit 3`), and validates `OrchestratorOperationId` ownership.
7. **Monotonic Crash Recovery & Pre-Mutation Isolation (`P0-04`, `P0-06`, `P0-09`)**:
   - `runtime-ledger.json` (`schemaVersion: 2.0.0`) enforces sticky monotonic `mutationStarted` and `migrationStarted`, binding `operationId`, previous/target SHAs, immutable digests, runtime spec SHA-256, snapshot SHA-256, and backup manifest path.
   - Failures before container/DB mutation (`MutationStarted = false`) abort cleanly without destructive rollback.
   - `Update-GMS.ps1 -Action Recover` **hard-stops** whenever `migrationStarted = true` has a missing, corrupt, or mismatched `RollbackManifestPath`.
   - Active state pointer is persisted atomically at `<StateRoot>\state\active-release.json`.

---

## 3. Operator Procedures (FMS-SKD Example)

Always verify release integrity, non-mutating **Preflight**, and **Plan** before touching production containers:

```powershell
# 0. Verify release checksums, provenance, runtime spec & SLSA attestation independently
.\scripts\verify-release-integrity.ps1 `
  -TargetReleaseSha <40-char-sha> `
  -ChecksumsPath .\artifacts\release-proof\RELEASE_CHECKSUMS.sha256 `
  -ProvenanceManifestPath .\artifacts\release-proof\release_manifest_provenance.json `
  -ReleaseManifestPath D:\GMS-Releases\<40-char-sha>\artifacts\release-proof\release-manifest.json `
  -RuntimeSpecPath .\deploy\runtime\gms-localbackup.runtime.json `
  -RequireManifest `
  -VerifyAttestation

# 1. Non-mutating Preflight Validation (0 container mutations)
.\scripts\Update-GMS.ps1 `
  -Action Preflight `
  -RuntimeMode DockerCli `
  -RuntimeSpecPath .\deploy\runtime\gms-localbackup.runtime.json `
  -EnvFilePath D:\GMS-Production\.env `
  -StateRoot D:\GMS-Release-8050dc6 `
  -TargetReleaseTag <40-char-sha> `
  -TargetManifestPath D:\GMS-Releases\<40-char-sha>\deploy\releases\<40-char-sha>.json `
  -BackendDigest sha256:... `
  -FrontendDigest sha256:... `
  -MigratorDigest sha256:...

# 2. Execution Plan Inspection (Dry Plan, zero container mutations)
.\scripts\Update-GMS.ps1 `
  -Action Plan `
  -RuntimeMode DockerCli `
  -RuntimeSpecPath .\deploy\runtime\gms-localbackup.runtime.json `
  -EnvFilePath D:\GMS-Production\.env `
  -StateRoot D:\GMS-Release-8050dc6 `
  -TargetReleaseTag <40-char-sha>
```

> **Note on FMS-SKD AppSetting Fingerprint**: Before authorizing maintenance window on FMS-SKD, verify `SELECT key, value FROM "AppSetting" WHERE key IN ('GMS_ENVIRONMENT_ID','GMS_INSTALLATION_UUID','GMS_RESTORE_ALLOWED');` matches `environmentId` in your runtime specification (e.g. `GMS-PROD-FMS-SKD`) and `GMS_RESTORE_ALLOWED = TRUE` during restore windows.

### Forward Deployment (Mandatory Integrity & Attestation Gate Active Unconditionally)
```powershell
.\scripts\Update-GMS.ps1 `
  -Action Deploy `
  -RuntimeMode DockerCli `
  -RuntimeSpecPath .\deploy\runtime\gms-localbackup.runtime.json `
  -EnvFilePath D:\GMS-Production\.env `
  -StateRoot D:\GMS-Release-8050dc6 `
  -TargetReleaseTag <40-char-sha> `
  -TargetManifestPath D:\GMS-Releases\<40-char-sha>\artifacts\release-proof\release-manifest.json `
  -ChecksumsPath D:\GMS-Releases\<40-char-sha>\artifacts\release-proof\RELEASE_CHECKSUMS.sha256 `
  -ProvenanceManifestPath D:\GMS-Releases\<40-char-sha>\artifacts\release-proof\release_manifest_provenance.json `
  -ExpectedRuntimeSpecSha256 <64-char-sha256> `
  -PreviousReleaseTag 8050dc63c1ac0396f872a5ed9632d64198ecb0cc `
  -BackendDigest sha256:... `
  -FrontendDigest sha256:... `
  -MigratorDigest sha256:... `
  -PreviousBackendDigest sha256:58a3321922a98c12f9e49604e4e04f5e3f45d94dde815e2f78d533b6d307f66c `
  -PreviousFrontendDigest sha256:da4f6964a9b59782008425bd343d4ce2201c071003187b0c19304d0cf2afd525 `
  -PreviousMigratorDigest sha256:8f94daa9e591edd2a49063320830cc777ca633871a6baf7ea63b63238a1415cb
```

### Coordinated Post-Migration Rollback (to Legacy `8050dc6`)
When rolling back after Prisma migrations executed, supply the signed pre-deploy backup manifest (`BACKUP_CREATED_ID` / `maintenance/runtime-ledger.json`):
```powershell
.\scripts\Update-GMS.ps1 `
  -Action Rollback `
  -RuntimeMode DockerCli `
  -RuntimeSpecPath .\deploy\runtime\gms-localbackup.runtime.json `
  -EnvFilePath D:\GMS-Production\.env `
  -StateRoot D:\GMS-Release-8050dc6 `
  -PreviousReleaseTag 8050dc63c1ac0396f872a5ed9632d64198ecb0cc `
  -PreviousBackendDigest sha256:58a3321922a98c12f9e49604e4e04f5e3f45d94dde815e2f78d533b6d307f66c `
  -PreviousFrontendDigest sha256:da4f6964a9b59782008425bd343d4ce2201c071003187b0c19304d0cf2afd525 `
  -PreviousMigratorDigest sha256:8f94daa9e591edd2a49063320830cc777ca633871a6baf7ea63b63238a1415cb `
  -RollbackManifestPath D:\GMS-Release-8050dc6\backups\local\BKP-..._manifest.json
```

### Image-Only Rollback (`NoSchemaChangeVerified`)
Only valid when live `_prisma_migrations` matches the previous release manifest inventory and SHA-256 checksums 100%:
```powershell
.\scripts\Update-GMS.ps1 `
  -Action Rollback `
  -RuntimeMode DockerCli `
  -RuntimeSpecPath .\deploy\runtime\gms-localbackup.runtime.json `
  -EnvFilePath D:\GMS-Production\.env `
  -StateRoot D:\GMS-Release-8050dc6 `
  -PreviousReleaseTag 8050dc63c1ac0396f872a5ed9632d64198ecb0cc `
  -PreviousBackendDigest sha256:... `
  -PreviousFrontendDigest sha256:... `
  -PreviousMigratorDigest sha256:... `
  -PreviousReleaseManifestPath .\deploy\releases\8050dc6.json `
  -NoSchemaChangeVerified
```

### Crash / Reboot Recovery
If deployment stops unexpectedly mid-flight, re-running `Deploy` is blocked by `maintenance/runtime-ledger.json`. Recover cleanly via:
```powershell
.\scripts\Update-GMS.ps1 `
  -Action Recover `
  -RuntimeMode DockerCli `
  -RuntimeSpecPath .\deploy\runtime\gms-localbackup.runtime.json `
  -EnvFilePath D:\GMS-Production\.env `
  -StateRoot D:\GMS-Release-8050dc6 `
  -PreviousReleaseTag 8050dc63c1ac0396f872a5ed9632d64198ecb0cc `
  -PreviousBackendDigest sha256:58a3321922a98c12f9e49604e4e04f5e3f45d94dde815e2f78d533b6d307f66c `
  -PreviousFrontendDigest sha256:da4f6964a9b59782008425bd343d4ce2201c071003187b0c19304d0cf2afd525 `
  -PreviousMigratorDigest sha256:8f94daa9e591edd2a49063320830cc777ca633871a6baf7ea63b63238a1415cb
```

---

## 4. Watchdog Scheduled Task Transition & Rollback (`GMS_Production_Autostart`)

Rancher Desktop runs under the logged-on user's desktop context (`ATLOGON`), NOT `SYSTEM`. Never change `GMS_Production_Autostart` to `NT AUTHORITY\SYSTEM` without validating Rancher Desktop WSL/named-pipe access.

`register-gms-autostart-task.ps1` automatically exports the existing `GMS_Production_Autostart` task XML to `artifacts\logs\GMS_Production_Autostart_backup_<timestamp>.xml` before updating it:

```powershell
# Register updated DockerCli watchdog task (no -ExecutionPolicy Bypass, exports existing XML backup & rolls back XML on post-registration verification failure)
.\scripts\register-gms-autostart-task.ps1 `
  -RuntimeMode DockerCli `
  -RuntimeSpecPath D:\GMS-Production\runtime.production.json `
  -StateRoot D:\GMS-Release-8050dc6 `
  -EnvFilePath D:\GMS-Production\.env `
  -ActiveReleasePointerPath D:\GMS-Release-8050dc6\state\active-release.json `
  -ProjectName aplikasigatemanagementsystem `
  -PreserveExistingPrincipal

# Rollback Scheduled Task to prior XML definition if needed
schtasks.exe /Create /TN GMS_Production_Autostart /XML D:\GMS-Release-8050dc6\artifacts\logs\GMS_Production_Autostart_backup_<timestamp>.xml /F
```

Manual watchdog execution (`DockerCli`):
```powershell
powershell.exe -NoProfile -File .\scripts\gms-autostart-watchdog.ps1 `
  -RuntimeMode DockerCli `
  -RuntimeSpecPath .\deploy\runtime\gms-localbackup.runtime.json `
  -StateRoot D:\GMS-Release-8050dc6 `
  -EnvFilePath D:\GMS-Production\.env `
  -ProjectName aplikasigatemanagementsystem
```
Watchdog exits with code `3`, forces writer `restart=no` and stops writers whenever `maintenance/deployment.lock`, `maintenance/recovery.lock`, `maintenance/active`, `maintenance.flag`, or an unfinished migration ledger exists.

---

## 5. Operational Prerequisites, GitHub CLI (SAC) & Cross-Schema Restore Behavior (FMS-SKD)

1. **`GMS_BACKUP_PASSWORD` / DB URL Decoding (`FIX D`)**: `backend/src/settings/database-backup.service.ts` now decodes percent-encoded URL credentials using `parsePostgresConnectionUrl()` (`decodeURIComponent`) for the next built release image. Note that **already-published legacy images (`8050dc6` and `f56a1dd6`)** pre-date this fix and still read raw `.password` without decoding; retain valid URL-compatible credentials when interacting with those pre-built images until the updated application image ships via CI/Release.
2. **Exact FMS-SKD Host Bind Paths (`FIX A`)**: `deploy/runtime/gms-localbackup.runtime.json` binds exact live FMS-SKD host paths (`D:\GMS-Production\postgres-init\01-init-least-privilege-roles.sh`, `D:\GMS-Production\nginx-http-port80-20260908\nginx.conf`, `...\conf.d`, `...\ssl`, `D:\GMS-Release-8050dc6\maintenance`, and `D:\GMS-Release-8050dc6\backups\local`) alongside the 5 named Docker volumes (`pgdata`, `uploads`, `audit_logs`, `backups_local`, `backups_nas`). Bidirectional parity (`Assert-GmsExistingMountsAndVolumes`) rejects any missing or undeclared mount or RO/RW mismatch during preflight.
3. **Fail-Closed Named-Volume `uploads` Restore (`FIX C`)**: `gms-production-restore.ps1` executes named-volume backup, restore, and compensating rollback via an immutable digest helper image with `--network none`, pre-copy free-space check, byte-size + SHA-256 manifest inventory verification (`cmp -s`), and explicit `1000:1000` UID/GID ownership verification without error swallowing (`|| true`). Named-volume replacement is not claimed as an OS-level atomic rename; any backup or copy failure leaves the pre-restore snapshot untouched or triggers fail-closed compensation rollback.
4. **GitHub CLI (`gh`) Installation & Smart App Control Compatibility (`FIX B`)**:
   - Install only the official Authenticode-signed MSI/winget package (`winget install --id GitHub.cli -e` or official signed `.msi` from `https://github.com/cli/cli/releases`).
   - Verify signature before trusting: `Get-AuthenticodeSignature (Get-Command gh).Source` MUST return `Status = Valid` (`CN=GitHub, Inc.`). `verify-release-integrity.ps1` verifies `gh.exe` Authenticode signature automatically on Windows before executing `gh attestation verify`.
   - If `FMS-SKD` is offline/air-gapped or running without `gh auth login`, pass `-AttestationEvidenceDir <release-proof>\attestations` containing ONLY the official signed `.attestation.jsonl` Sigstore bundles. `verify-release-integrity.ps1` uses the official GitHub/Sigstore trust root by default and rejects any `trusted_root.jsonl` placed inside `AttestationEvidenceDir`. For strictly air-gapped hosts without Sigstore TUF access, `-CustomTrustedRootPath` (stored outside `AttestationEvidenceDir`) is permitted ONLY when explicitly authorized via `-AllowApprovedCustomTrustedRoot` and an independently verified `-ExpectedCustomTrustedRootSha256`.
5. **Nginx `/api` Exact-Path Check**: `prod-smoke-readonly.js` probes both `/api/health` and `/api`. Before authorizing production rollout on FMS-SKD, verify `http://10.13.19.100:8080/api` routing behavior against `D:\GMS-Production\nginx-http-port80-20260908` alongside `location /api/`.
6. **Atomic Cross-Schema Rollback & PG 1.16 Archive Compatibility**: `gms-production-restore.ps1` converts custom archive format `1.16` dumps from newer migrator images into sanitized plain SQL via helper image when restoring onto PostgreSQL 15, resets schema `public` inside the single atomic restore transaction so newly introduced forward-migration tables do not fail FK drops, and executes `deploy/postgres/reconcile-existing-role-privileges.sql` within that same transaction before commit.
7. **Windows Scheduled Task Retention Rule (`FIX E`)**: Keep `GMS_Production_Autostart` bound to the logged-on desktop user context (`ATLOGON`) because Rancher Desktop WSL2 engine access is user-scoped. Always archive the existing XML definition before modifying the task, and do not re-introduce `-ExecutionPolicy Bypass`.
