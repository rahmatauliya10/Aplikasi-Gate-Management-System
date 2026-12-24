# Changelog — Gate Management System (GMS)

Semua milestone penting dicatat secara kronologis. Format versi mengikuti [docs/SEMANTIC_VERSIONING_POLICY.md](docs/SEMANTIC_VERSIONING_POLICY.md).

> **Catatan Rekonstruksi Historis:** Tag `*-historical` dibuat secara **retroaktif pada 24 Desember 2026** untuk tujuan arsip dan penelusuran histori (bukan rekomendasi deployment production). Tanggal yang ditampilkan di bawah adalah **tanggal commit/merge asli**.

---

## [v6.0.0] — 2026-12-23 *(Current Production Stable)*

- **Commit:** `fec2b2f298f135b48fbb734148524ffde919a89b` (PR #40)
- **Operational Tag:** `gms-prod-stable-20261223`
- **Release Workflow:** Run `51289555357` (`success`) — Artifact `production-release-proof` (`17644990435`)
- **Database Migrations:** `30/30` (tidak ada migrasi baru dari v5.0.0)
- **Major Changes:**
  - Spec-driven Docker Compose grouping (`Gms.Runtime.Compose.psm1`).
  - Auto-resolution origin CORS untuk strict smoke gate.
  - Otomatisasi verifikasi salinan backup lokal (`backup-gms-local-copy.ps1`) dan hardening rollback task XML.
  - Security patch `axios` lockfile (`GHSA-6746-99mh-37fc`).
- **Deployment Status:** **Production Accepted (23 Desember 2026)** — Docker Compose, smoke test wajib `PASS`, Sigstore `PASS`.

---

## [v5.0.0-historical] — 2026-12-22 *(Historical Archive)*

- **Commit:** `ff6c4782f31a4ed0b71898a7fc4de9a25a341da1` (PR #39)
- **Release Workflow:** Run `50997068139` (`success`)
- **Database Migrations:** `30` (tidak berubah dari v4.0.0)
- **Major Changes:**
  - Penguatan recovery parity & controlled in-place deployment control-plane (`Update-GMS.ps1`, `deploy/runtime/`).
  - Pre-pull digest-pinned test images untuk DR failure-injection gate.
  - Dokumentasi mitigasi non-exploitable CVE `http-cache-semantics` pada migrator.
- **Deployment Status:** Historical Archive (release workflow sukses; tidak ditetapkan sebagai stable utama).

---

## [v.1.11.26] — 2026-11-30 *(Existing Legacy Tag — Dipertahankan)*

- **Commit:** `4d711d70f8ea47d4d8edce46386ac5bc0c1fd5c9`
- **Major Changes:** Pembaruan base image `nginx:1.27.4-alpine-slim` untuk menghilangkan CVE `libxml2` pada image frontend.
- **Status:** Tag asli dipertahankan tanpa modifikasi sebagai jejak historis pra-standarisasi SemVer.

---

## [v4.0.0-historical] — 2026-11-24 *(Historical Archive)*

- **Commit:** `0b118ec36e48460ea5fdb9464a8383b1f2a942a9` (PR #27)
- **Release Workflow:** Run `45326349154` (`success`)
- **Database Migrations:** `30` (+10 migrasi sejak v3.0.0: GSP PA workflow, UOM/Liter, disposition, arrival sequence, delivery checklist, reminder states, PA correction lineage)
- **Major Changes:**
  - Process-scoped master data dan alur PA untuk lini GSP.
  - Registration flow lock dan penguatan konsistensi checklist/disposisi.
- **Deployment Status:** Historical Archive (release workflow sukses; tidak ada catatan acceptance production terpisah di repository).

---

## [v3.0.0-historical] — 2026-08-28 *(Historical Archive — Verified Past Production Baseline)*

- **Commit:** `8050dc63c1ac0396f872a5ed9632d64198ecb0cc` (PR #25)
- **Release Workflow:** Run `33170062664` (`success`)
- **Database Migrations:** `20` (+1 migrasi sejak v2.0.0: `qc_vehicle_decision_mode`)
- **Major Changes:**
  - Enforcement canonical GHCR repos, volume backup migrator, dan deployment hard gates.
  - Tercatat dalam dokumentasi pemulihan sebagai baseline production historis sebelum transisi ke v6.0.0.
- **Deployment Status:** Historical Production Baseline (sudah digantikan oleh `v6.0.0`).

---

## [v2.0.0-historical] — 2026-08-21 *(Historical Archive)*

- **Commit:** `3a8ebb072f16284cb6b9821a93c15f93dbb10045` (PR #20)
- **Release Workflow:** Run `32504614210` (`success`)
- **Database Migrations:** `19` (+1 migrasi sejak v1.0.0: `void_metadata_and_fk_restrict`)
- **Major Changes:**
  - Scoped unified audit timeline dan administrative void transaction dengan metadata & FK restrict.
- **Deployment Status:** Historical Archive (release workflow sukses; tidak ada catatan acceptance production terpisah di repository).

---

## [v1.0.0-historical] — 2026-08-18 *(Historical Archive)*

- **Commit:** `3b38a2bf1a3fb81be0af3f882d14d1aaf285adc7` (PR #8)
- **Release Workflow:** Tidak tersedia (sebelum otomasi `release.yml` aktif untuk milestone ini)
- **Database Migrations:** `18`
- **Major Changes:**
  - Fondasi `update-v1.0.0`: alur Gate/Weighbridge/QC/Warehouse, `docker-compose.prod.yml`, hardening awal keamanan dan audit.
- **Deployment Status:** Historical Archive (tanpa bukti CI/release workflow modern).
