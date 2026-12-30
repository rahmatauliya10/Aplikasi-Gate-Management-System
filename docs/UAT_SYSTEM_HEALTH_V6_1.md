# Rencana & Kesiapan UAT Terisolasi — GMS v6.1.0 System Health Monitoring

> **Status:** Siap untuk UAT Terisolasi (menggunakan data sintetis / mock API). **Dilarang** menghubungkan collector, probe, atau dashboard ke host/database/domain production selama UAT ini (`PRODUCTION = NO-GO`).

## 1. Prasyarat Lingkungan UAT Terisolasi
- Jalankan di lingkungan development/staging terisolasi terpisah dari host production.
- Default repository tetap `SYSTEM_HEALTH_ENABLED=false`, `SYSTEM_HEALTH_COLLECTOR_ENABLED=false`, dan `VITE_SYSTEM_HEALTH_ENABLED=false`.
- Untuk pengujian UAT interaktif, aktifkan flag hanya pada proses dev terisolasi dengan direktori sementara (`SYSTEM_HEALTH_SNAPSHOT_DIR`, `SYSTEM_HEALTH_HISTORY_DIR`) dan `scripts/collect-gms-host-snapshot.ps1 -MockDockerJsonPath <fixture> -LocalBackupDir <temp-dir>`.
- Gunakan akun `ADMIN` sintetis dan satu akun non-`ADMIN` sintetis (tanpa kredensial atau data transaksi production).
- Pastikan tidak ada panggilan ke Docker aktual, database bisnis production, IIS, atau aplikasi Pacific.

## 2. Matriks 21 Skenario UAT

| # | Skenario | Sumber Data Sintetis | Hasil Wajib (Summary / Events / Dashboard) | Status Persiapan |
|---|---|---|---|---|
| 1 | Seluruh layanan sehat | 4/4 `RUNNING` + `HEALTHY`, backup auto & lokal <= 6 jam terverifikasi, copy `PROVEN`, probe HTTP `200`, `dataQuality: HEALTHY` | Banner hijau `HEALTHY`, 0 insiden `OPEN`, seluruh kartu hijau | Terverifikasi unit/mock |
| 2 | Backend gagal | `gate-system-backend`: `EXITED` (exit 137) | `CRITICAL`/`P1`, event `fp:core-service:gate-system-backend`, tab Layanan merah | Siap fixture |
| 3 | PostgreSQL gagal | `gate-system-postgres`: `EXITED` (exit 1) | `CRITICAL`/`P1`, event `fp:core-service:gate-system-postgres`, tab Layanan merah | Siap fixture |
| 4 | Nginx gagal | `gate-system-nginx`: `EXITED` (exit 1) | `CRITICAL`/`P1`, event `fp:core-service:gate-system-nginx`, tab Layanan merah | Siap fixture |
| 5 | Frontend gagal | `gate-system-frontend`: `EXITED` (exit 137) | `CRITICAL`/`P1`, event `fp:core-service:gate-system-frontend`, tanpa duplikasi P2 | Terverifikasi unit/mock |
| 6 | Container running tetapi unhealthy | 4/4 `RUNNING`, 3 `HEALTHY`, 1 `UNHEALTHY` | `CRITICAL`/`P1`, `coreServicesRunning: 4`, `coreServicesHealthy: 3`, event `OPEN P1` | Terverifikasi unit/mock |
| 7 | Migrator exited 0 | `gate-system-migrator`: `EXITED`, `exitCode: 0` | Normal (`HEALTHY`) pada tab Layanan, 0 insiden migrator | Terverifikasi unit/mock |
| 8 | Migrator gagal | `gate-system-migrator`: `FAILED` / `exitCode: 1` (termasuk status `RUNNING` + `exitCode: 1`) | `CRITICAL`/`P1`, event `fp:migrator:db-migrator:failed`, `RUNBOOK-MIGRATOR-01` | Terverifikasi unit/mock |
| 9 | HTTP 502/503/504 eksternal | Mock probe `EXTERNAL_INDEPENDENT` -> `502`/`503`/`504` (normal & oversized) | `CRITICAL`/`P1`, `topImpact.runbookRef: RUNBOOK-EXT-PROBE-01`, event `fp:external-probe:failed` | Terverifikasi unit/mock |
| 10A | Backup otomatis terlambat (tanpa backup manual sah) | Auto `13:08 WIB`, evaluasi `19:20 WIB`, tanpa titik pemulihan lokal valid lainnya, bukti lengkap | Local RPO breached `CRITICAL`/`P1` (`fp:backup-local-rpo:breached`), `automatic overdue` `P2` (`fp:backup-auto:overdue`) tetap tercatat, overall `CRITICAL`/`P1` | Siap fixture & UAT |
| 10B | Backup otomatis terlambat (dengan backup manual sah) | Auto `13:08 WIB`, manual sah `19:03 WIB`, evaluasi `19:20 WIB` | Automatic overdue `12 menit`, titik lokal `17 menit`, overall `ACTION_REQUIRED`/`P2`, `sinceUtc` setara `19:08 WIB` | Terverifikasi unit/mock |
| 11 | Backup manual tidak menutupi otomatis | Auto `13:08 WIB`, manual `19:03 WIB`, evaluasi `19:20 WIB` | Umur otomatis `6 jam 12 menit`, titik lokal `17 menit`, status tetap `ACTION_REQUIRED`/`P2` | Terverifikasi unit/mock |
| 12 | Backup lokal melewati RPO | Titik lokal `21.600.001 ms` (atau `backups: []` bersih lengkap) | `CRITICAL`/`P1`, event `fp:backup-local-rpo:breached`, tanpa auto-restore | Terverifikasi unit/mock |
| 13 | Integritas checksum/HMAC gagal | `checksumValid: false` atau `hmacValid: false` (atau `destinationIntegrityStatus: FAILED`) | `CRITICAL`/`P1`, event `fp:backup-integrity:failed` / `fp:backup-independent:integrity-failed` | Terverifikasi unit/mock |
| 14 | Salinan independen belum terbukti | `SAME_HOST` atau `independentCopyProof: null` | `WARNING`/`P2` (`fp:backup-independent:unproven`), label `Belum terbukti` (tidak hijau) | Terverifikasi unit/mock |
| 15 | Restore drill gagal | `restoreDrill.status: FAILED` | Minimal `WARNING`/`P2`, event `fp:backup-restore-drill:failed`, RTO 30 menit tetap bertanda usulan IT | Terverifikasi unit/mock |
| 16 | Monitoring stale dan unknown | Snapshot host kedaluwarsa/korup & `localStatus: UNKNOWN` | `STALE`/`UNKNOWN` tanpa P1 palsu; HTTP `503` aktif tetap menang `topImpact` | Terverifikasi unit/mock |
| 17 | Insiden P1 bertahan setelah restart | Tulis P1 ke `FileSystemHealthHistoryStore`, hapus snapshot, `loadFromDisk()` | `OPEN P1` tetap tampil `CRITICAL` pasca-restart | Terverifikasi unit/mock |
| 18 | Grafik latency dan tanpa trafik | `ACTIVE` (termasuk `0 ms` asli & 5.101 req) vs `NO_TRAFFIC` | Nilai `0 ms` dipertahankan; `NO_TRAFFIC` -> `p95Ms: null` (tanpa grafik fiktif) | Terverifikasi unit/mock |
| 19 | Hak akses ADMIN vs role lain | Token `ADMIN` vs `OPERATOR`/`QC`/`SECURITY`/tanpa token | `ADMIN` `200`; non-`ADMIN` `403`, tanpa token `401`, data dibersihkan di UI | Terverifikasi unit/API |
| 20 | Feature flag nonaktif | `SYSTEM_HEALTH_ENABLED=false`, `VITE_SYSTEM_HEALTH_ENABLED=false` | API `404 SYSTEM_HEALTH_DISABLED`, sidebar tersembunyi, route redirect `not-found`, modal backup legacy tetap jalan | Terverifikasi unit/API |
| 21 | Tampilan desktop, tablet, mobile | Viewport `1366x768`, `768x1024`, `390x844` (light & dark mode) | Tanpa horizontal overflow, banner/badge terbaca jelas, filter & tab dapat dioperasikan | Preview PR-4 tersedia; ulangi untuk kartu baru PR-5 saat sesi UAT |

## 3. Kendala Lingkungan & Gate Sebelum UAT Aktual / Produksi
- Host Windows/Docker aktual dan titik pengamatan probe eksternal independen belum diuji pada tahap ini.
- Bukti verifier resmi checksum/HMAC, konfirmasi lokasi fisik independen oleh IT (bukan sekadar NAS), serta persetujuan target RTO 30 menit masih menunggu.
- Quality gate CI GitHub (PostgreSQL integration test & full E2E) wajib hijau sebelum PR/merge.
- Seluruh feature flag **tetap `false`** hingga acceptance final Beeru dan persetujuan Change Owner selesai.
