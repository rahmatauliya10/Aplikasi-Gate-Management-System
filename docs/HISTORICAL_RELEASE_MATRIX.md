# Historical Release Matrix — Gate Management System (GMS)

> **Tanggal Pembuatan Tag Historis:** `2026-12-24` (retroaktif, lokal menunggu persetujuan push).  
> **Tanggal di Kolom "Commit Date":** tanggal merge/commit **asli** di Git history.

| Version Tag | Exact Commit SHA | PR | Commit Date (WIB) | Migrations | `be`/`fe` `package.json` | Control-Plane (`Update-GMS.ps1` / `deploy/runtime`) | `release.yml` Run | Status & Bukti | Rekomendasi GitHub Release |
| :--- | :--- | :---: | :--- | :---: | :---: | :---: | :--- | :--- | :--- |
| `v1.0.0-historical` | `3b38a2bf1a3fb81be0af3f882d14d1aaf285adc7` | #8 | `2026-08-18 09:50:17` | 18 | `1.0.0` / `1.0.0` | Tidak | Tidak tersedia | Historical Archive (no release workflow) | Prerelease (NOT latest) |
| `v2.0.0-historical` | `3a8ebb072f16284cb6b9821a93c15f93dbb10045` | #20 | `2026-08-21 23:36:38` | 19 | `1.0.0` / `1.0.0` | Tidak | `32504614210` (`success`) | Historical Archive (release run verified) | Prerelease (NOT latest) |
| `v3.0.0-historical` | `8050dc63c1ac0396f872a5ed9632d64198ecb0cc` | #25 | `2026-08-28 19:01:36` | 20 | `1.0.0` / `1.0.0` | Tidak | `33170062664` (`success`) | Historical Past Production Baseline | Prerelease (NOT latest) |
| `v4.0.0-historical` | `0b118ec36e48460ea5fdb9464a8383b1f2a942a9` | #27 | `2026-11-24 11:13:36` | 30 | `1.0.0` / `1.0.0` | Tidak | `45326349154` (`success`) | Historical Archive (release run verified) | Prerelease (NOT latest) |
| `v.1.11.26` *(existing)* | `4d711d70f8ea47d4d8edce46386ac5bc0c1fd5c9` | — | `2026-11-30 11:00:01` | — | — | — | — | Existing legacy tag (preserved untouched) | Tidak diubah |
| `v5.0.0-historical` | `ff6c4782f31a4ed0b71898a7fc4de9a25a341da1` | #39 | `2026-12-22 13:51:14` | 30 | `1.0.0` / `1.0.0` | Ya | `50997068139` (`success`) | Historical Archive (in-place control-plane) | Prerelease (NOT latest) |
| **`v6.0.0`** / **`gms-prod-stable-20261223`** | `fec2b2f298f135b48fbb734148524ffde919a89b` | #40 | `2026-12-23 15:26:37` | 30 | `1.0.0` / `1.0.0` | Ya | `51289555357` (`success`) | **Current Production Stable (accepted 2026-12-23)** | **Latest Stable Release** |

## Keterbatasan Recovery Historis

- Versi `v1.0.0-historical` sampai `v4.0.0-historical` **belum** memiliki control-plane `Update-GMS.ps1` / `deploy/runtime/` terstandar.
- Versi `v1.0.0-historical` sampai `v3.0.0-historical` berada pada schema migrasi lebih lama (`18–20` migrasi vs `30` saat ini); rollback image aplikasi lama **tidak** kompatibel dengan schema produksi `v6.0.0` tanpa prosedur pemulihan khusus.
- Tidak ada bukti CI atau artifact historis yang dikarang; hanya workflow run yang benar-benar ada di GitHub Actions yang dicantumkan.
