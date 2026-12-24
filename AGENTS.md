---
description: Permanent GMS post-v6.0.0 development, release, recovery, and production protection rules.
---

# AGENTS.md — Gate Management System (GMS) Development Governance

Aturan kerja permanen ini berlaku untuk seluruh agen dan developer yang bekerja di repository **Aplikasi Gate Management System (GMS)** pasca-penguncian baseline stabil **`v6.0.0`**.

> **Keamanan & Pemisahan Informasi:** File ini bersifat publik-safe. Dilarang menuliskan hostname server internal, path host production, alamat IP internal, credential, token, file `.env`, backup database, data transaksi, maupun bukti recovery internal di file ini atau di dokumentasi publik repository.

---

## 1. Branching & Baseline Immutability

1. **Selalu mulai dari `origin/master` terbaru yang sudah diverifikasi** melalui feature branch terpisah:
   ```powershell
   git fetch origin master
   git checkout -b feat/<nama-fitur> origin/master
   ```
   Jangan pernah meng-hardcode commit SHA lama sebagai titik awal permanen.
2. **Jangan pernah mengubah, memindahkan, menghapus, atau force-push immutable production tags:**
   - Release tags: `v*` (termasuk `v6.0.0`)
   - Operational stable tags: `gms-prod-stable-*` (termasuk `gms-prod-stable-20261223`)
   - Historical archive tags: `*-historical` dan legacy tag `v.1.11.26`
3. Pertahankan GitHub **Immutable Releases** dan seluruh branch/tag rulesets aktif. Dilarang melakukan bypass ruleset atau force push.
4. Jangan memodifikasi source code release historis yang sudah terverifikasi, arsip Golden Baseline, maupun bukti rilis yang sudah dipublikasikan.

---

## 2. Semantic Versioning & Release Governance

1. Terapkan **Semantic Versioning (SemVer 2.0.0)** sesuai [docs/SEMANTIC_VERSIONING_POLICY.md](docs/SEMANTIC_VERSIONING_POLICY.md):
   - **MINOR** (`v6.1.0`, dst.): fitur baru *backward-compatible*.
   - **PATCH** (`v6.0.1`, dst.): bugfix atau security patch *backward-compatible*.
   - **MAJOR** (`v7.0.0`, dst.): breaking change API, workflow, atau schema (memerlukan persetujuan Change Owner).
2. Setiap perubahan signifikan wajib memperbarui `README.md`, `CHANGELOG.md`, dan dokumentasi teknis terkait.
3. Pisahkan dokumentasi publik dari konfigurasi server internal, runbook operator terbatas, dan credential.

---

## 3. Analisis, Kualitas & Pengujian Wajib

1. Sebelum implementasi, analisis kebutuhan bisnis, dampak lintas modul (Gate, Weighbridge, QC, Warehouse GBB/GBJ/GSP, Auth, Audit), keamanan, database, dan kompatibilitas mundur.
2. Pertahankan data, kontrak API, dan workflow production yang sudah berjalan.
3. Semua perubahan **database schema** wajib:
   - Menggunakan migrasi Prisma terkontrol (*expand-and-contract* / *backward-compatible* bila memungkinkan).
   - Melalui **migration rehearsal** pada database terisolasi sebelum PR/deploy.
   - Menjaga checksum migrasi dan invarian audit immutability.
4. Wajib menjalankan pengujian yang relevan sebelum merge/rilis:
   - Unit test & coverage threshold (Backend Jest / Frontend Vitest).
   - Integration test & E2E test.
   - Dependency security scan, secret scan, dan seluruh CI quality gates pada PR.
5. Gunakan **environment terisolasi** untuk staging, rehearsal migrasi, dan recovery/DR testing.

---

## 4. Production Protection & Coexistence Constraint

1. **Dilarang** mengakses atau mengubah database production tanpa persetujuan eksplisit operator/Change Owner.
2. **Dilarang** menjalankan deployment, migration, restore, restart host/daemon, `docker system prune`, atau perubahan pada PostgreSQL, Nginx, Windows, maupun Rancher Desktop tanpa persetujuan eksplisit dalam jendela maintenance resmi.
3. **Constraint Wajib — Perlindungan Aplikasi Pacific:** Aplikasi **Pacific** berjalan berdampingan pada host production. Dilarang keras mengubah, menghentikan, mengganggu listener/port, atau menyentuh direktori maupun konfigurasi aplikasi Pacific dalam kondisi apa pun.
4. Jangan menggunakan `-ExecutionPolicy Bypass` pada script PowerShell operator Windows.
5. Jangan pernah menyertakan `.env`, password, token, private key, dump database, atau attachment transaksi di GitHub.

---

## 5. Controlled Deployment & Recovery Rules

1. Deployment production wajib menggunakan mekanisme resmi GMS (`scripts/Update-GMS.ps1`) dengan urutan: **Online Prepare → Verified Backup → Controlled Cutover → Authenticated Smoke Test → Reconcile / Rollback**.
2. **Pertahankan transaksi terbaru** ketika melakukan rollback aplikasi. **Dilarang** melakukan database restore secara otomatis pada kegagalan pasca-trafik.
3. Jangan menyatakan deployment, backup, atau recovery berhasil tanpa bukti pengujian aktual.
4. **Gate Wajib Sebelum Production Deployment Berikutnya:**
   - Isolated disaster recovery test (image `load` + DB & attachment recovery) lulus dan terdokumentasi.
   - Kelengkapan konfigurasi & recovery credentials terpisah telah diverifikasi.
   - Salinan Golden Baseline telah disimpan pada media penyimpanan eksternal/independen (offsite).

---

## 6. Referensi Utama

- Indeks Dokumentasi: [docs/README.md](docs/README.md)
- Kebijakan Versi: [docs/SEMANTIC_VERSIONING_POLICY.md](docs/SEMANTIC_VERSIONING_POLICY.md)
- Runbook Deployment In-Place: [docs/gms-in-place-deployment-runbook.md](docs/gms-in-place-deployment-runbook.md)
- Kebijakan RPO/RTO/DR: [docs/RPO_RTO_DR_POLICY.md](docs/RPO_RTO_DR_POLICY.md)
- Riwayat Versi & Changelog: [docs/VERSION_HISTORY.md](docs/VERSION_HISTORY.md) · [CHANGELOG.md](CHANGELOG.md)
