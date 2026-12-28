# GMS Production Disaster Recovery Policy, RPO/RTO SLAs & Drill Schedule

**Document Version:** 1.0.0  
**Effective Date:** August 2026  
**Classification:** Internal Restricted / SRE & Production Operations  
**Standards Compliance:** NIST SP 800-34 Rev. 1 (Contingency Planning) & ISO/IEC 27031 (Business Continuity)  

---

## 1. Executive Summary & Core Objectives

Kebijakan ini menetapkan batas toleransi kehilangan data (*Recovery Point Objective* - **RPO**), target waktu pemulihan layanan (*Recovery Time Objective* - **RTO**), jadwal resmi pengujian pemulihan (*Disaster Recovery Drills*), dan tata kelola bukti audit (*audit evidence*) untuk sistem **Gate Management System (GMS)**.

---

## 2. Definisi SLA RPO & RTO

| Parameter SLA | Target Resmi | Mekanisme Penjaminan Teknis | Eskalasi Pelanggaran SLA |
|:---|:---:|:---|:---|
| **RPO (Recovery Point Objective)** | **≤ 6 Jam** | - Jadwal backup otomatis setiap 6 jam via `DatabaseBackupService`<br>- Backup snapshot manual sebelum setiap migrasi/deployment (`MANUAL_PRE_UPDATE`)<br>- Replikasi ganda: Local Storage + Remote NAS Offsite Storage | Jika backup terakhir > 6 jam, `gms-health-monitor.ps1` memicu alert **HIGH/CRITICAL**. |
| **RTO (Recovery Time Objective)** | **≤ 30 Menit** *(PENDING IT APPROVAL; default target script = 600s / 10 min)* | - Script pemulihan terotomatisasi `run-nas-restore-drill.ps1`<br>- Arsitektur containerized Docker Compose (zero external dependency compile)<br>- Prosedur otomatis *Cold-Boot Recovery* pasca mati listrik | Jika waktu pemulihan > 30 menit, status kesiapan DR dinyatakan **DEGRADED**. |

---

## 3. Jadwal & Protokol Disaster Recovery Drill

> [!WARNING]
> Seluruh kegiatan drill / failure injection (Fault Injection Phase) **HANYA** boleh dijalankan di environment staging / test harness terisolasi. Dilarang keras menjalankan drill pada host atau database produksi aktif.

Pengujian pemulihan bencana wajib dilaksanakan secara berkala, bukan hanya satu kali sebelum go-live:

| Frekuensi | Jenis Pengujian | Penanggung Jawab | Prosedur Eksekusi |
|:---|:---|:---|:---|
| **Setiap Release / Deployment** | Deployment Rollback Drill | SRE / Release Engineer | `scripts/run-deployment-rollback-drill.ps1` *(Staging / CI Harness Only)* |
| **Bulanan (Monthly)** | Automated Failure-Injection Drill | DevOps / SRE | `scripts/run-restore-failure-drill.ps1` *(Staging / CI Harness Only)* |
| **Kuartalan (Quarterly)** | Actual NAS Physical Restore Drill | Database Admin & IT Sec | `scripts/run-nas-restore-drill.ps1` *(Target Terisolasi)* |
| **Semesteran (Semi-Annual)** | Blackout & Cold-Boot Power-Cut Test | Plant IT & Infrastructure | `scripts/run-cold-boot-test.ps1` *(Staging / Test Bench)* |

---

## 4. Standar Penyimpanan Bukti Audit (Evidence Artifacts)

Setiap pelaksanaan drill wajib mendokumentasikan dan mengarsipkan berkas bukti audit pada direktori `artifacts/release-proof/` dengan atribut lengkap:
1. **Tanggal & Waktu Eksekusi** (UTC & Asia/Jakarta).
2. **Git Commit SHA** yang sedang aktif.
3. **Identifier Backup** (Nama file `.dump` dan hash SHA-256).
4. **Durasi Pemulihan Aktual** (dalam detik, diuji terhadap target RTO).
5. **Hasil Rekonsiliasi 16 Entitas Database** (Match 100%).
6. **Integritas Lampiran Fisik** (SHA-256 Byte Verification 100%).
7. **Verdict Final** (`PASSED` / `FAILED`).

---

## 5. Matriks Eskalasi Insiden & Tim Tanggap Darurat

```
[Insiden Terdeteksi] ──► Level 1: Operator On-Call (Response < 5 menit)
                              │
                              ▼
                         Level 2: SRE / Database Engineer (Response < 15 menit)
                              │
                              ▼
                         Level 3: IT Lead & Factory Operations Manager
```

### Kontak Darurat (Emergency Response Matrix)
- **IT Infrastructure On-Call:** `it-ops@plant.company.local` / Hotline Ekstensi 1101
- **Database Administrator:** `dba-team@plant.company.local` / Hotline Ekstensi 1102
- **Lead Application Security:** `appsec@plant.company.local` / Hotline Ekstensi 1103

---

## 6. Bare-Metal Empty PostgreSQL Recovery & Client/Server Compatibility (`v6.0.2`)

1. **Role Initialization (`globals.sql` Least-Privilege Design):**
   - Automated `AUTOMATIC_6HR` backups run as least-privilege role `gms_backup` (no `SUPERUSER`, no `pg_dumpall --globals-only`). Therefore `gms_*_globals.sql` contains an informational header only — **do not expand `gms_backup` privileges**.
   - When recovering to a **blank PostgreSQL 15 instance**, initialize the four required roles (`gms_owner`, `gms_app`, `gms_backup`, `restore_operator`) using `deploy/postgres/01-init-least-privilege-roles.sh` (credentials supplied solely via runtime secret injection, never committed to Git), restore the dump, reconcile table/sequence/view/enum ownership to `gms_owner`, and run the `migrator` invariant & audit-immutability step.
2. **PostgreSQL Major Version Alignment:**
   - Starting in `v6.0.2`, `backend` and `migrator` pin `postgresql15-client` on `node:22-alpine3.22` to match the PostgreSQL 15 production server (`PG_CUSTOM` format `<= 1.15`, no PG17+ `SET transaction_timeout` statements).
   - `DatabaseBackupService` records `pgClientVersion`, `pgClientMajor`, `pgServerVersion`, `pgServerMajor`, and `pgCompatibilityStatus` in each backup manifest and fails closed on major version mismatch.
3. **Historical Cross-Version Archives (PG19 / Format `1.16`):**
   - Keep historical Golden Baseline archives unmodified. **All future DR drills MUST operate on a separate working copy of the Golden Baseline archive, never the original read-only archive** (because `scripts/gms-production-restore.ps1` creates `pre_restore_live_db_*.dump` adjacent to `-ManifestPath`).
   - To restore a legacy PG19 (`1.16`) dump into PostgreSQL 15 via `scripts/gms-production-restore.ps1`, supply **both** an explicit pinned immutable `@sha256:...` helper image digest (`-PgCompatHelperImageDigest` / `GMS_PG_COMPAT_HELPER_IMAGE`) **and** the trusted `release_manifest.json` (`-PgCompatHelperManifestPath` / `GMS_PG_COMPAT_HELPER_MANIFEST`) sourced from an officially verified **production release proof** package. The helper must already exist offline and runs with `--pull=never --network none --cap-drop ALL --security-opt no-new-privileges:true`, Base64/file-based `filter.awk` (preserving `COPY` rows), verified owner-only temp directory ACLs, and automatic cleanup.
   - **Boundary of Automated Offline Validation vs. Mandatory Operator Cryptographic Verification:**
     - **Automated by `scripts/gms-production-restore.ps1` (`Resolve-GmsTrustedPgCompatHelperImages`):** fails closed before any database mutation on missing/invalid JSON manifests, policy mismatch (`manifestType != "PRODUCTION_RELEASE"` or `deploymentReferencePolicy != "IMMUTABLE_DIGEST_ONLY"`), mutable tags (`:latest`, `postgres:18-alpine`, etc.), digests not listed under `migrator.repoDigest` / `backend.repoDigest`, or digests missing from the local offline Docker store.
     - **Mandatory Out-of-Band Operator Verification (NOT performed automatically offline):** Because offline restore does not invoke online signature/attestation verification, the script cannot cryptographically distinguish a forged or self-authored manifest that mimics those JSON policy fields. Before staging `release_manifest.json` for offline restore, operators **MUST** verify the official **production release proof** archive's SHA-256 checksum, internal `RELEASE_CHECKSUMS.sha256`, and Sigstore build provenance attestations (`gh attestation verify` or equivalent sanctioned verifier) against the immutable release commit/digests, and protect the staged manifest against unauthorized modification.
