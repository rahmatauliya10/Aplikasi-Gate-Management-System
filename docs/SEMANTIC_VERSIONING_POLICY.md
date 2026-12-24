# Semantic Versioning & Release Tagging Policy — GMS

**Status:** Active  
**Baseline Acuan Pertama:** `v6.0.0` / `gms-prod-stable-20261223` → `fec2b2f298f135b48fbb734148524ffde919a89b`

Dokumen ini menetapkan standar penomoran versi **Semantic Versioning (SemVer 2.0.0)** untuk pengembangan dan rilis Gate Management System (GMS) setelah penguncian Golden Baseline.

---

## 1. Format Versi & Dual-Tagging Convention

Setiap rilis production menggunakan **dua** Git annotated tag yang mengarah ke **exact merge commit** yang telah lulus CI & release workflow (bukan commit dokumentasi pasca-rilis):

| Jenis Tag | Format | Contoh | Fungsi |
| :--- | :--- | :--- | :--- |
| **Release Version Tag** | `vMAJOR.MINOR.PATCH` | `v6.0.0` | Identitas versi SemVer untuk GitHub Releases & changelog |
| **Operational Stable Tag** | `gms-prod-stable-YYYYMMDD` | `gms-prod-stable-20261223` | Penanda tanggal acceptance production / Golden Baseline |

> **Catatan Konsistensi Saat Ini:** Pada rilis `v6.0.0` (`fec2b2f`), field `version` di `backend/package.json` dan `frontend/package.json` masih bernilai `1.0.0` dan **sengaja tidak diubah** agar source release tetap immutable. Sinkronisasi `package.json` ke skema SemVer dapat dijadwalkan pada PR minor berikutnya setelah `v6.0.0` dipublikasikan.

---

## 2. Aturan Kenaikan Versi (SemVer)

| Tipe Perubahan | Kenaikan | Contoh | Syarat Tambahan |
| :--- | :--- | :--- | :--- |
| **MAJOR** (`X.0.0`) | `v6.0.0` → `v7.0.0` | Perubahan breaking API/workflow besar, restrukturisasi schema tidak kompatibel mundur | Rencana cutover & rollback disetujui Change Owner |
| **MINOR** (`x.Y.0`) | `v6.0.0` → `v6.1.0` | Fitur baru backward-compatible, modul baru, migrasi *expand-and-contract* | CI penuh + staging rehearsal + UAT |
| **PATCH** (`x.y.Z`) | `v6.0.0` → `v6.0.1` | Bugfix backward-compatible, security patch dependensi, perbaikan operasional tanpa breaking change | CI penuh + verifikasi regresi |
| **Pre-release** | `v6.1.0-rc.1` | Kandidat rilis staging sebelum acceptance | Ditandai *pre-release* di GitHub |

---

## 3. Tata Kelola Branch & Immutability

1. Tag `v*` dan `gms-prod-stable-*` bersifat **immutable** — dilarang memindahkan, menghapus, atau force-push.
2. Commit dokumentasi setelah acceptance masuk melalui branch/PR terpisah (`docs/*`) dan **tidak** menggeser tag production.
3. Setiap fitur baru dimulai dari branch `feat/*` atau `fix/*` berbasis commit/tag production terbaru.
4. Perubahan `database schema` wajib mengikuti pola *expand-and-contract* agar rollback image aplikasi tanpa DB restore tetap aman.
5. Tag lama `v.1.11.26` dipertahankan sebagai jejak historis pra-standarisasi dan tidak dihapus.
6. Tag rekonstruksi historis menggunakan akhiran **`-historical`** (mis. `v1.0.0-historical` .. `v5.0.0-historical`), ditandai sebagai *Historical Archive* (`prerelease`, **bukan** `latest`), dan tidak direkomendasikan untuk deployment production. Tanggal pembuatan tag retroaktif wajib dibedakan dari tanggal commit asli.
