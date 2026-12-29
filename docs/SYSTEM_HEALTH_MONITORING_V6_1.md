# System Health Monitoring & Backup Visibility (GMS v6.1.0 — In Review)

Dokumen ini menjelaskan arsitektur publik-safe untuk fitur pemantauan kesehatan sistem dan penyempurnaan tampilan status backup pada branch pengembangan `v6.1.0` (PR-1 s.d. PR-3).

> **Status:** Pengembangan / Review Independen (`PRODUCTION = NO-GO`). Feature flag `SYSTEM_HEALTH_ENABLED` tetap `false` secara default. Tidak ada perubahan skema database, migrasi, scheduler backup, maupun konfigurasi production.

## 1. Feature Flag

- Variabel environment backend: `SYSTEM_HEALTH_ENABLED` (default: `false`).
- Saat nonaktif, endpoint `GET /api/admin/system-health/{summary,trends,events}` mengembalikan HTTP `404` (`SYSTEM_HEALTH_DISABLED`).
- Frontend `DatabaseBackupModal.vue` tetap berfungsi menggunakan API backup legacy (`/settings/database/status` dan `/settings/database/history`) ketika monitoring PR-2 nonaktif (`404`), tidak terotorisasi (`401`/`403`), atau tidak tersedia.

## 2. Standar Arti Status Backup

| Status | Warna Badge | Makna Operasional |
|---|---|---|
| `VERIFIED` | Hijau | Bukti status terverifikasi oleh sumber yang berwenang. |
| `HEALTHY` | Hijau | Backup otomatis ≤ 6 jam, integritas terverifikasi, dan salinan independen terbukti. |
| `WARNING` / `ACTION_REQUIRED` | Kuning | Perlu perhatian/tindakan (mis. jadwal otomatis terlambat, salinan independen belum terbukti, atau status hanya dari API legacy). |
| `PENDING` | Kuning | Menunggu verifikasi (mis. salinan NAS belum terverifikasi atau checksum/HMAC tercatat namun belum diverifikasi server). |
| `STALE` | Oranye | Data indikator melewati masa berlaku. |
| `FAILED` / `CRITICAL` | Merah | Kegagalan pembuatan backup, kegagalan integritas, atau gangguan kritis. |
| `NONE` | Abu-abu | Data belum tersedia. |
| `UNKNOWN` | Abu-abu | Data/bukti belum diketahui atau tidak valid. |

Status `FAILED`, `PENDING`, `NONE`, `UNKNOWN`, dan `STALE` tidak pernah ditampilkan dengan badge hijau.

## 3. Pemisahan Indikator & Keterbatasan Sumber Data

1. **Backup dibuat ≠ File disalin ≠ Integritas terverifikasi ≠ Salinan fisik independen ≠ Uji restore lulus.** Setiap dimensi ditampilkan terpisah.
2. **Umur Backup Otomatis vs Titik Pemulihan Lokal:** Nilai legacy `lastBackupAgeHours` dapat berasal dari backup manual sehingga tidak pernah digunakan untuk menyimpulkan umur backup otomatis. Umur backup otomatis hanya diambil dari dimensi `dataProtection.automaticSchedule` milik PR-2.
3. **Target RPO & RTO:** Target RPO resmi adalah **6 jam** (*target interval 6 jam*). Usulan RTO **30 menit** masih menunggu persetujuan IT dan tidak ditampilkan sebagai kebijakan resmi.
4. **Salinan NAS:** Salinan ke NAS tidak otomatis dianggap sebagai salinan fisik independen; status `PROVEN` hanya muncul bila seluruh bukti lokasi fisik terpisah, ID backup, waktu sumber, dan integritas tujuan cocok.
5. **Integritas HMAC:** Keberadaan field `signature` pada manifest legacy belum dianggap bukti verifikasi HMAC sampai diverifikasi oleh monitoring/backend.
6. **Format Waktu & Umur:** Seluruh timestamp ditampilkan dalam WIB (`Asia/Jakarta`, format 24 jam). Nilai umur `0` adalah nilai sah (`0.0 jam / Baru saja`), sedangkan `null`/`undefined` adalah `Belum diketahui`, dan `NaN`/`Infinity`/negatif adalah `Data tidak valid`.

## 4. Kontrak Kualitas Data, Riwayat, dan Restore UI

- **Kualitas Data Monitoring (`meta.dataQuality`):** Ditampilkan terpisah dari status perlindungan backup. Kualitas `STALE`, `PARTIAL`, atau `UNKNOWN` mencegah klaim `HEALTHY` hijau tanpa keterangan, sementara status `CRITICAL`/`P1` yang sudah terbukti tetap dipertahankan.
- **Validasi Bukti `HEALTHY`:** Frontend tidak menerima `{ status: 'HEALTHY' }` secara buta; bukti pendukung wajib lengkap (`automaticSchedule`, `latestValidLocalPoint`, `integrity`, `independentCopy.matchedChecks`, tidak ada kegagalan aktif, dan kualitas data bersih).
- **Kritis Legacy:** Respons valid API backup legacy dengan `status: 'CRITICAL'` tetap ditampilkan `CRITICAL` meski riwayat kosong dan timestamp `null`. Kegagalan koneksi atau payload tidak valid ditampilkan `UNKNOWN`.
- **Unduh Snapshot vs Bundle Riwayat:** `Export JSON (Terkini)` mengunduh snapshot saat ini (`POST /settings/database/backup`), sedangkan `Unduh Bundle Riwayat` menggunakan `GET /settings/database/download-bundle/:backupId` hanya untuk baris `VERIFIED` dengan format ID valid `BKP-YYYY-MM-DDTHH-mm-ss-...Z`.
- **Batas Restore JSON:** Formulir restore di UI hanya menerima file resmi GMS berformat `.json` maksimal **10 MB** (selaras batas parser backend). File binary `.dump` dan restore production ditangani operator berwenang melalui prosedur resmi.
- **Sanitasi Riwayat:** Item riwayat yang korup, tanpa `backupId`, bertimestamp tidak valid, atau duplikat ditolak sebelum dirender dan jumlahnya dilaporkan sebagai peringatan data parsial.
