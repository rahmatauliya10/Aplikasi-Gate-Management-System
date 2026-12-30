# Gate Management System (GMS V6)

### Enterprise Internal Application — Production Stable

![Production](https://img.shields.io/badge/Production-Accepted-success)
![Database](https://img.shields.io/badge/Database-PostgreSQL-336791)
![Backend](https://img.shields.io/badge/Backend-NestJS-E0234E)
![Frontend](https://img.shields.io/badge/Frontend-Vue.js-42B883)
![Deployment](https://img.shields.io/badge/Deployment-Docker%20Compose-2496ED)
![Migration](https://img.shields.io/badge/Migration-30%2F30-success)
![Security](https://img.shields.io/badge/Supply%20Chain-Sigstore-success)

## 1. Application Overview

Gate Management System (GMS) merupakan aplikasi internal terintegrasi untuk digitalisasi, pengendalian, dan traceability aktivitas kendaraan serta penerimaan dan pengeluaran barang di lingkungan industri.

Aplikasi dikembangkan untuk meningkatkan akurasi pencatatan transaksi, efektivitas proses operasional, koordinasi antarbagian, keamanan data, dan ketertelusuran aktivitas secara menyeluruh.

GMS mengintegrasikan proses Security, Weighbridge, Quality Control, Warehouse, serta persetujuan dan pengendalian transaksi dalam satu sistem.

## 2. Business Process

```mermaid
flowchart LR
    A[Gate-In] --> B[Weighbridge IN]
    B --> C[Quality Control]
    C --> D[Warehouse Process]
    D --> E[Weighbridge OUT]
    E --> F[Gate-Out]
    F --> G[Transaction Completed]
```

Alur tersebut merupakan gambaran umum. Tahapan aktual menyesuaikan jenis transaksi, kategori barang, hasil pemeriksaan QC, serta aturan workflow yang berlaku.

## 3. Application Modules

| Module | Description |
|---|---|
| Security Management | Registrasi kendaraan, Gate-In, Gate-Out dan validasi transaksi |
| Weighbridge | Pencatatan berat masuk, berat keluar dan perhitungan netto |
| Quality Control | Sampling, pemeriksaan mutu, keputusan QC dan pengendalian deviasi |
| Warehouse GBB | Pengelolaan proses penerimaan dan aktivitas gudang bahan baku |
| Warehouse GBJ | Pengelolaan aktivitas gudang barang jadi |
| GSP Management | Pemeriksaan, checklist, disposition dan pengelolaan proses GSP |
| Transaction Management | Monitoring status, histori dan traceability transaksi |
| User Management | Pengelolaan akun, role dan hak akses |
| Attachment Management | Dokumentasi evidence dan lampiran transaksi |
| Audit Trail | Pencatatan aktivitas dan perubahan data |
| Reporting | Penyajian informasi dan laporan operasional |
| Backup & Recovery | Perlindungan data dan prosedur pemulihan sistem |

## 4. System Architecture

GMS menggunakan arsitektur aplikasi berbasis container dengan pemisahan frontend, backend, database, reverse proxy dan migration service.

```mermaid
flowchart TD
    U[Authorized Users] --> N[Nginx Reverse Proxy]
    N --> F[Vue.js Frontend]
    N --> B[NestJS Backend API]
    F -->|API Request| N
    B --> P[(PostgreSQL Database)]
    M[Migration Service] --> P
    B --> S[Persistent Attachment Storage]
    P --> BK[Database Backup]
    S --> BK
    BK --> R[Verified Recovery Package]
```

Komponen aplikasi dikelola menggunakan Docker Compose dengan pemisahan jaringan, persistent storage, dan kebijakan akses database.

## 5. Technology Stack

| Layer | Technology |
|---|---|
| Frontend | Vue 3 |
| UI Styling | Tailwind CSS |
| State Management | Pinia |
| Build Tool | Vite |
| Backend | NestJS |
| Programming Language | TypeScript |
| Database | PostgreSQL |
| ORM | Prisma |
| Authentication | JWT dan Argon2 |
| Reverse Proxy | Nginx |
| Container Runtime | Docker |
| Container Orchestration | Docker Compose |
| CI/CD | GitHub Actions |
| Container Registry | GitHub Container Registry |
| Supply Chain Security | Sigstore Attestation dan SBOM |
| Version Control | Git dan GitHub |

## 6. Repository Structure

```text
Aplikasi-Gate-Management-System/
├── backend/
│   ├── prisma/
│   │   ├── migrations/
│   │   └── schema.prisma
│   ├── src/
│   ├── scripts/
│   └── Dockerfile
│
├── frontend/
│   ├── src/
│   └── Dockerfile
│
├── deploy/
│   ├── nginx/
│   ├── postgres/
│   └── runtime/
│
├── scripts/
├── docs/
├── tests/
├── artifacts/
├── .github/
│   └── workflows/
│
├── docker-compose.yml
├── docker-compose.prod.yml
└── README.md
```

| Directory | Responsibility |
|---|---|
| backend/ | API, autentikasi, business logic dan database management |
| frontend/ | User interface, dashboard dan workflow operasional |
| deploy/ | Runtime specification dan konfigurasi deployment |
| scripts/ | Deployment, validasi, maintenance dan recovery utilities |
| docs/ | Dokumentasi teknis, operasional dan tata kelola |
| tests/ | Regression testing dan integration testing |
| artifacts/ | Evidence dan hasil verifikasi release |
| .github/workflows/ | Otomatisasi CI/CD dan quality gates |

## 7. Development Environment

Pengembangan aplikasi dilakukan menggunakan environment yang terpisah dari production.

### Prerequisites

- Node.js dan npm sesuai versi yang didukung project.
- Docker dan Docker Compose.
- Git.
- Konfigurasi environment development.

### Development Workflow

```text
master
   |
   +-- feature branch
          |
          +-- Development
          +-- Local Testing
          +-- Pull Request
          +-- CI Quality Gates
          +-- Review
          +-- Merge
```

File environment development harus menggunakan credential terpisah. Data dan credential production tidak boleh digunakan untuk pengujian lokal tanpa prosedur dan otorisasi yang sesuai.

## 8. Production Deployment Lifecycle

Deployment production menggunakan mekanisme controlled in-place deployment dengan runtime adapter dan verifikasi release.

```mermaid
flowchart TD
    A[Development Completed] --> B[CI Quality Gates]
    B --> C[Immutable Release Artifacts]
    C --> D[Release Integrity Verification]
    D --> E[Online Prepare]
    E --> F[Isolated Migration Rehearsal]
    F --> G{Ready for Deployment?}
    G -->|No| H[Production Remains Online]
    G -->|Yes| I[Authorized Commit]
    I --> J[Migration Verification]
    J --> K[Application Health Check]
    K --> L[Authenticated Smoke Test]
    L --> M[Traffic Opened]
    M --> N[Production Acceptance]
```

### Deployment Principles

- Production tetap berjalan selama fase online preparation.
- Release image ditentukan berdasarkan immutable digest.
- Backup dan migration rehearsal dilakukan sebelum cutover.
- Migrasi wajib diverifikasi sebelum traffic dibuka.
- Deployment yang terputus ditangani melalui prosedur resume dan recovery resmi.
- Database restore tidak dilakukan secara otomatis.
- Seluruh transaksi terbaru wajib dilindungi.

Entry point deployment resmi menggunakan `scripts/Update-GMS.ps1`.

Script launcher production historis tidak digunakan sebagai prosedur utama deployment aktif.

## 9. Database Migration Management

Database migration dikelola melalui Prisma migrations dengan pengendalian integritas schema dan riwayat migrasi.

| Control | Description |
|---|---|
| Migration Inventory | Pencatatan daftar migrasi resmi |
| Migration Checksum | Verifikasi integritas file migrasi |
| Schema Drift Detection | Pemeriksaan perbedaan schema |
| Isolated Rehearsal | Simulasi migrasi sebelum production |
| Migration Verification | Konfirmasi penyelesaian migrasi |
| Compatibility Control | Pengendalian kompatibilitas antarversi |
| Transaction Protection | Melindungi transaksi ketika deployment gagal |

Baseline production tanggal 23 Desember 2026 memiliki 30 migrasi yang telah selesai dan terverifikasi.

## 10. Production Golden Baseline

Golden Baseline merupakan referensi versi aplikasi yang telah melewati production acceptance dan digunakan sebagai titik acuan sebelum pengembangan berikutnya.

| Parameter | Value |
|---|---|
| Application | Gate Management System V6 |
| Proposed Release Version | v6.0.0 |
| Golden Baseline Tag | gms-prod-stable-20261223 |
| Production Acceptance | 23 December 2026 |
| Exact Commit | fec2b2f298f135b48fbb734148524ffde919a89b |
| Runtime | Docker Compose |
| Database Migration | 30/30 |
| Release Integrity | PASS |
| Sigstore Verification | PASS |
| Production Smoke Test | PASSED |
| Production Acceptance | PASSED |
| Immutable Release Policy | Enabled |
| Release Publication | Published (`v6.0.0`, Immutable Releases aktif) |
| Physical Recovery Archive | Completed locally; isolated DR & offsite backup pending |

Status tersebut merupakan catatan acceptance pada tanggal yang disebutkan, bukan monitoring production secara real-time. Untuk hardening keamanan pasca-`v6.0.0` (kandidat `v6.0.1`), lihat [CHANGELOG.md](CHANGELOG.md) dan [SECURITY.md](SECURITY.md).

## 11. Version Management

GMS menggunakan pendekatan Semantic Versioning untuk pengelolaan rilis berikutnya.

| Version | Purpose |
|---|---|
| v6.0.0 | Current stable production baseline (Immutable Release) |
| v6.0.1 | Bug fix dan security patch (Wave 1–4 hardening dalam review) |
| v6.1.0 | Penambahan fitur kompatibel |
| v6.2.0 | Pengembangan fitur berikutnya |
| v7.0.0 | Perubahan besar atau breaking changes |

Setiap versi production memiliki identitas commit, immutable image digest, release manifest dan bukti verifikasi yang dapat ditelusuri.

Tag production yang sudah diterbitkan tidak boleh dipindahkan untuk menunjuk ke commit baru.

## 12. Security & Quality Gates

Pengembangan dan deployment dikendalikan melalui security controls dan automated quality gates.

### Repository Protection

- Protected master branch.
- Pull Request requirements.
- Required CI status checks.
- Force push protection.
- Stable release tag protection.
- Golden Baseline tag protection.
- Immutable GitHub Releases.

### Application Security

- Role-Based Access Control.
- Password hashing dan authentication.
- Scope-based authorization.
- Database least-privilege access.
- Audit trail.
- Dependency security scanning.
- Supply-chain integrity verification.

### Continuous Integration

| Quality Gate | Purpose |
|---|---|
| Backend Testing | Unit test dan regression test |
| Fresh Schema Validation | Validasi database baru |
| Upgraded Schema Validation | Validasi migrasi database existing |
| Frontend Build | Verifikasi build aplikasi |
| Secret & Dependency Scan | Pemeriksaan keamanan source dan dependency |
| Historical Migration Test | Validasi kompatibilitas migrasi historis |
| Disaster Recovery Test | Pengujian skenario pemulihan |
| Rollback Drill | Pengujian mekanisme rollback |
| Full-Stack Staging | Pengujian integrasi aplikasi |
| Container Security & SBOM | Pemeriksaan keamanan container dan komponen software |

## 13. Backup & Disaster Recovery

GMS menerapkan mekanisme backup, verifikasi integritas dan prosedur recovery untuk melindungi data operasional.

### Backup Components

- Database backup.
- Attachment backup.
- Backup manifest.
- SHA256 integrity verification.
- Verified local backup copy.
- Golden Baseline archive melalui prosedur yang telah disetujui.

### Recovery Principles

- Lindungi transaksi terbaru.
- Verifikasi integritas backup sebelum digunakan.
- Lakukan recovery rehearsal pada environment terisolasi.
- Pastikan kompatibilitas schema sebelum rollback aplikasi.
- Hindari database restore otomatis.
- Gunakan otorisasi dan recovery runbook resmi.

### Current Limitations

Penyediaan backup independen di luar production host, pengujian cold-boot recovery dan verifikasi full disaster recovery pasca-baseline masih menjadi bagian dari continuous improvement.

## 14. Operational Maintenance

Pemeliharaan sistem mencakup:

- Application health monitoring.
- Container health verification.
- Scheduled autostart.
- Automatic local backup.
- Backup integrity verification.
- Disk capacity monitoring.
- Deployment status verification.
- Controlled recovery.
- Security review.

Aktivitas maintenance production hanya dilakukan melalui prosedur yang disetujui dan tidak boleh mengganggu aplikasi lain pada host yang sama.

## 15. Documentation Index

Dokumentasi teknis dan pengembangan tersedia pada folder [docs/](docs/).

| Documentation | Description |
|---|---|
| Application Documentation | Penjelasan proses bisnis dan fungsi aplikasi |
| Development Guide | Prosedur pengembangan dan pengujian |
| Deployment Runbook | Prosedur deployment resmi |
| Release Management | Versioning dan release governance |
| Security Documentation | Security controls dan quality gates |
| Backup & Recovery Policy | Prinsip backup dan disaster recovery |
| Golden Baseline | Referensi production stable |
| Historical Audit | Riwayat audit dan pengembangan |
| Version History | [docs/VERSION_HISTORY.md](docs/VERSION_HISTORY.md) — Diagram evolusi GMS V1–V6 |
| Historical Release Matrix | [docs/HISTORICAL_RELEASE_MATRIX.md](docs/HISTORICAL_RELEASE_MATRIX.md) — Exact commit, migrasi & bukti workflow |
| Changelog | [CHANGELOG.md](CHANGELOG.md) — Kronologi perubahan per milestone |
| Semantic Versioning Policy | [docs/SEMANTIC_VERSIONING_POLICY.md](docs/SEMANTIC_VERSIONING_POLICY.md) — Standar penomoran versi & tag historis |
| System Health Monitoring (v6.1.0) | [docs/SYSTEM_HEALTH_MONITORING_V6_1.md](docs/SYSTEM_HEALTH_MONITORING_V6_1.md) — Feature flag, makna status backup, & keterbatasan sumber data |

Dokumen khusus operator yang mengandung informasi internal server disimpan secara terpisah dengan akses terbatas.

## 16. Development Roadmap

| Area | Status |
|---|---|
| Production deployment hardening | Accepted |
| Docker Compose grouping | Completed |
| Migration safety controls | Accepted |
| Production smoke verification | Passed |
| Automatic local backup | Implemented |
| Autostart configuration | Implemented |
| Branch and tag protection | Enabled |
| Golden Baseline release | Pending publication |
| Physical recovery archive | Pending acceptance |
| Centralized monitoring and alerting | In Review — Hardened (v6.1.0 PR-1–PR-4, `SYSTEM_HEALTH_ENABLED=false`, `VITE_SYSTEM_HEALTH_ENABLED=false`) |
| Independent offsite backup | Planned |
| Full disaster recovery verification | Planned |
| Continuous business improvements | Ongoing |

## 17. Project Governance

Seluruh perubahan aplikasi harus melalui mekanisme version control, feature branch, Pull Request, automated testing dan persetujuan release yang berlaku.

Production release yang sudah diterima dipertahankan sebagai referensi historis. Pengembangan normal berikutnya menggunakan source master terbaru tanpa mengubah immutable release yang telah diterbitkan.

Credential, token, private keys, file environment production, data transaksi dan lampiran operasional tidak boleh dipublikasikan ke repository.

---

**Gate Management System (GMS V6)**

Enterprise Internal Application | Controlled Deployment | Secure Release Management | Continuous Improvement

