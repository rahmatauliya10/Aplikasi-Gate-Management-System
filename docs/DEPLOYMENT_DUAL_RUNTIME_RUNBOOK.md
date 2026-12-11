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

## 2. Security Controls Preserved

1. **No Policy Bypass**: Smart App Control stays active (`VerifiedAndReputablePolicyState = 1`). `Select-GmsRuntimeAdapter` checks Authenticode signature validity on Windows (`Valid`).
2. **No Silent Fallback**: `-RuntimeMode Compose` fails explicitly if `docker compose` is blocked rather than silently falling back to `DockerCli`.
3. **Immutable Digests & 40-char Git SHA**: All new production deployments require exact `sha256:<64 hex>` digests, OCI revision labels (`org.opencontainers.image.revision`, `org.opencontainers.image.source`, `com.gms.git-sha`), and full 40-char SHA matching.
4. **Database & Volume Isolation**: Existing `gate-system-postgres` container, `pgdata`, `audit_logs`, `uploads`, local backups, and NAS backups are protected and never deleted (`docker system prune` / `docker volume rm` never used).
5. **Ephemeral Secret Protection**: Service environments use ACL-restricted transient env files (`chmod 600` / Windows `FullControl` restricted to owner/Admins/SYSTEM) deleted immediately in `finally`. `migrator` explicitly strips `JWT_ACCESS_SECRET` and `JWT_REFRESH_SECRET`. Rollback snapshots redact all secrets and enforce restricted ACLs.
6. **Concurrency Lock**: Shared `maintenance/deployment.lock` and `maintenance/recovery.lock` coordinate `Update-GMS.ps1`, `deploy-with-rollback.ps1`, `gms-production-restore.ps1`, and `gms-autostart-watchdog.ps1`. Watchdog refuses to start writer containers while locks or maintenance flags are active.

---

## 3. Operator Commands (FMS-SKD Example)

Always verify preflight and plan before mutating containers:

```powershell
# 1. Non-mutating Preflight Validation
.\scripts\Update-GMS.ps1 `
  -Action Preflight `
  -RuntimeMode DockerCli `
  -RuntimeSpecPath .\deploy\runtime\gms-localbackup.runtime.json `
  -TargetReleaseTag <40-char-sha> `
  -BackendDigest sha256:... `
  -FrontendDigest sha256:... `
  -MigratorDigest sha256:...

# 2. Execution Plan Inspection (Dry Plan, zero container mutations)
.\scripts\Update-GMS.ps1 `
  -Action Plan `
  -RuntimeMode DockerCli `
  -RuntimeSpecPath .\deploy\runtime\gms-localbackup.runtime.json `
  -TargetReleaseTag <40-char-sha>
```

### Forward Deployment
```powershell
.\scripts\Update-GMS.ps1 `
  -Action Deploy `
  -RuntimeMode DockerCli `
  -RuntimeSpecPath .\deploy\runtime\gms-localbackup.runtime.json `
  -TargetReleaseTag <40-char-sha> `
  -PreviousReleaseTag 8050dc6 `
  -BackendDigest sha256:... `
  -FrontendDigest sha256:... `
  -MigratorDigest sha256:... `
  -PreviousBackendDigest sha256:... `
  -PreviousFrontendDigest sha256:... `
  -PreviousMigratorDigest sha256:...
```

### Coordinated Post-Migration Rollback (to Legacy `8050dc6`)
When rolling back after Prisma migrations executed, provide the pre-deploy backup manifest printed during deploy (`BACKUP_CREATED_ID` / `maintenance/runtime-ledger.json`):
```powershell
.\scripts\Update-GMS.ps1 `
  -Action Rollback `
  -RuntimeMode DockerCli `
  -RuntimeSpecPath .\deploy\runtime\gms-localbackup.runtime.json `
  -PreviousReleaseTag 8050dc6 `
  -PreviousBackendDigest sha256:... `
  -PreviousFrontendDigest sha256:... `
  -PreviousMigratorDigest sha256:... `
  -RollbackManifestPath .\backups\local\BKP-..._manifest.json
```

### Image-Only Rollback (`NoSchemaChangeVerified`)
Only valid when live `_prisma_migrations` matches the previous release manifest inventory and SHA-256 checksums 100%:
```powershell
.\scripts\Update-GMS.ps1 `
  -Action Rollback `
  -RuntimeMode DockerCli `
  -RuntimeSpecPath .\deploy\runtime\gms-localbackup.runtime.json `
  -PreviousReleaseTag 8050dc6 `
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
  -PreviousReleaseTag 8050dc6 `
  -PreviousBackendDigest sha256:... `
  -PreviousFrontendDigest sha256:... `
  -PreviousMigratorDigest sha256:...
```

---

## 4. Watchdog Task Scheduler Registration (DockerCli Mode)

Run watchdog using explicit `-RuntimeMode DockerCli`:
```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\gms-autostart-watchdog.ps1 `
  -RuntimeMode DockerCli `
  -RuntimeSpecPath .\deploy\runtime\gms-localbackup.runtime.json `
  -ProjectName aplikasigatemanagementsystem
```
Watchdog exits with code `3` and refuses to boot `backend`/`migrator` whenever `maintenance/deployment.lock`, `maintenance/recovery.lock`, `maintenance/active`, or `maintenance.flag` exists.
