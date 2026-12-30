# Changelog — Gate Management System (GMS)

Semua milestone penting dicatat secara kronologis. Format versi mengikuti [docs/SEMANTIC_VERSIONING_POLICY.md](docs/SEMANTIC_VERSIONING_POLICY.md).

> **Catatan Rekonstruksi Historis:** Tag `*-historical` dibuat secara **retroaktif pada 24 Desember 2026** untuk tujuan arsip dan penelusuran histori (bukan rekomendasi deployment production). Tanggal yang ditampilkan di bawah adalah **tanggal commit/merge asli**.

---

## [v6.1.0] — Unreleased *(System Health Monitoring — PR-1 Accepted, PR-2 Technical GO, PR-3/PR-4 Finalized, PR-5 Implemented)*

Penambahan pondasi dan API monitoring kesehatan sistem *read-only* khusus `ADMIN` di balik feature flag `SYSTEM_HEALTH_ENABLED=false` (default nonaktif), tanpa perubahan skema database/migrasi, workflow bisnis, scheduler backup, maupun konfigurasi production:

- **PR-1 — Pure Indicator Calculation Foundation (`backend/src/system-health/system-health-indicators.util.ts`):**
  - Kalkulasi murni dan bebas efek samping untuk kesegaran sumber data, kebijakan RPO 6 jam terkunci, pemisahan jadwal backup otomatis vs titik pemulihan lokal/manual, kegagalan eksekusi vs kegagalan integritas checksum/HMAC, bukti salinan independen, *restore drill*, latensi trafik bisnis vs *probe*, waktu deteksi/respons insiden, serta status keseluruhan sistem.
- **PR-2 — Read-Only ADMIN System Health API & Isolated History Store (`backend/src/system-health/`):**
  - Endpoint `GET /api/admin/system-health/{summary,trends,events}` dengan proteksi JWT + `ADMIN`, throttling, `Cache-Control: no-store, private`, penyimpanan riwayat terisolasi di luar PostgreSQL (`InMemorySystemHealthHistoryStore` dan `FileSystemHealthHistoryStore`), serta sanitasi keluaran ketat.
  - Koreksi akhir review Beeru (PR-2):
    1. Propagasi konsisten `corruptRecordCount` dan `integrityState` dari history store aktual (`getOpenEvents()` + `getLastReadCorruptCount()`) ke `/summary`.
    2. Perlindungan insiden `P1` agar pembacaan parsial `P2` dengan fingerprint sama maupun event `INFO` baru pada `CORRUPT_STATE` tidak menurunkan prioritas atau menandai kerusakan riwayat sebagai pulih.
    3. Sanitasi format transaksi `GMS-YYYYMMDD-XXXX` (serta varian embedded di identifier) pada seluruh field keluaran `summary`, `events`, dan `trends`.
    4. Ketepatan `topImpact.sinceUtc` untuk backup overdue (menggunakan batas akhir RPO `19:08 WIB` saat backup gagal `11:20 WIB` sudah tidak aktif).
    5. Perhitungan `detectionDelaySec` insiden berulang menggunakan `firstDetectedAtUtc`.
    6. Penurunan `meta.dataQuality.overall` saat terdapat metadata backup ditolak, riwayat korup, atau bukti backup tidak lengkap.
- **PR-3 — Honest Backup Status & Monitoring Visibility UI (`frontend/src/components/DatabaseBackupModal.vue`, `frontend/src/utils/backupStatus.js`, `frontend/src/services/settingsService.js`):**
  - Menghapus fallback palsu `PROTECTED`, `VERIFIED`, dan umur backup `0` sebelum API selesai; menambahkan loading state, error state dengan tombol *Coba Lagi*, proteksi *stale out-of-order response*, serta pembersihan state sensitif saat modal ditutup atau logout.
  - Memperbaiki evaluasi umur backup (`0` = `0.0 jam / Baru saja`, `null`/`undefined` = `Belum diketahui`, `NaN`/`Infinity`/negatif = `Data tidak valid`) dan menampilkan seluruh timestamp dalam WIB (`Asia/Jakarta`, 24 jam).
  - Menstandarkan badge warna/ikon/teks untuk `VERIFIED`, `FAILED`, `PENDING`, `NONE`, `UNKNOWN`, `STALE`, `HEALTHY`, `WARNING`, `ACTION_REQUIRED`, dan `CRITICAL` (tanpa badge hijau palsu).
  - Memisahkan informasi RPO resmi 6 jam (*target interval 6 jam*), umur backup otomatis (tidak pernah diturunkan dari `lastBackupAgeHours` legacy), titik pemulihan lokal terbaru, status lokal, status NAS (tidak otomatis dianggap independen), verifikasi integritas, status salinan independen, hasil uji restore (*usulan RTO 30 menit belum disetujui IT*), dan kapasitas penyimpanan.
  - Mengintegrasikan pembacaan *read-only* `GET /api/admin/system-health/summary` (dimensi `dataProtection`) secara aman di balik feature flag `SYSTEM_HEALTH_ENABLED=false`, sambil menjaga fungsi existing *Backup Now*, *Download*, *Upload*, *Restore*, checksum, password confirmation, dan safety checklist tetap utuh.
  - Menyesuaikan pesan hasil backup manual sesuai status aktual lokal & NAS serta menambahkan 15 test case Vitest/Vue Test Utils mencakup 20 skenario wajib.
  - Koreksi akhir review independen PR-3 (12 temuan):
    1. Menampilkan `meta.dataQuality` secara terpisah dari status perlindungan backup (menurunkan tampilan `HEALTHY` menjadi `STALE`/`WARNING`/`UNKNOWN` bila kualitas data tidak sehat, sambil tetap mempertahankan `CRITICAL`).
    2. Validasi bukti lengkap untuk status `HEALTHY` (respons parsial `{ status: 'HEALTHY' }` ditolak ke `UNKNOWN`).
    3. Mempertahankan `CRITICAL` dari API backup legacy meski riwayat kosong dan timestamp `null`.
    4. Pengamanan lifecycle `FileReader` (abort saat tutup modal/logout/unmount/hapus/ganti file, tangani `onerror`/`onabort`).
    5. Reset langsung seluruh state restore saat mengganti file + validasi *defense-in-depth* di `handleRestoreDatabase`.
    6. Guard `sessionGeneration` + identitas/role untuk seluruh aksi async (`trigger`, `download`, `downloadBundle`, `restore`, timer reload, `FileReader`, `loadData`) serta *fail-closed* tanpa `authStore`.
    7. Memisahkan `Export JSON (Terkini)` dari tombol `Unduh Bundle Riwayat` (`GET /settings/database/download-bundle/:backupId`) dengan validasi regex `backupId` dan status `VERIFIED`.
    8. Memisahkan percobaan otomatis terakhir, percobaan manual terakhir, percobaan seluruh jenis terakhir, titik pemulihan lokal (beserta jenis), dan kegagalan otomatis aktif dengan durasi human-readable (mis. `6 jam 12 menit`, `17 menit`).
    9. Menjaga konsistensi sumber data titik pemulihan lokal (tanpa mencampur field legacy dan monitoring).
    10. Mempertahankan visibilitas kegagalan uji pemulihan legacy bila monitoring `UNKNOWN` atau bertentangan.
    11. Validasi & sanitasi payload riwayat backup korup/duplikat/negatif dengan peringatan data parsial.
    12. Menyelaraskan alur restore UI ke format `.json` saja dengan batas 10 MB sesuai backend Express (`app.config.ts`) sebelum `FileReader` dimulai, serta menghilangkan label internal `PR-1`/`PR-2` dari UI pengguna.
  - Finalisasi PR-3 (6 kondisi tambahan):
    1. Konsistensi status antarsumber: konflik `HEALTHY` monitoring vs `CRITICAL` legacy mempertahankan `CRITICAL` beserta catatan konflik; uji pemulihan gagal menetapkan minimal `WARNING`; klaim salinan independen `PROVEN` tanpa seluruh `matchedChecks` `true` diturunkan ke `Belum terbukti`.
    2. Pemisahan error `getBackupStatus()` dan `getBackupHistory()` agar kegagalan riwayat tidak menutupi status `CRITICAL` yang berhasil dimuat (dengan tombol *Coba Lagi* terpisah).
    3. Kunci sesi berbasis identitas & role pengguna (bukan token JWT berotasi) agar *silent token refresh* untuk `ADMIN` yang sama tidak membatalkan read atau menggantung loading/`FileReader`.
    4. Pencegahan restore ganda sinkron (`isRestoreInFlight`), penguncian pasca-sukses (`isRestoreCompleted`) sampai reload, pembersihan langsung kredensial/checklist/file, penguncian ganti file saat restore berjalan, dan verifikasi kontrak `success: true` backend.
    5. Validasi kontrak struktural bundle riwayat `.gmsbackup` sebelum download (`metadata.system`, `bundleType`, `backupId`, `manifest`, `dumpBase64` tidak kosong, `signature`, batas memori aman 25 MB, tanpa mengklaim verifikasi HMAC di frontend).
    6. Validasi ukuran UTF-8 payload aktual JSON restore (termasuk `backupData` & `adminPassword`) terhadap batas 10 MB backend sebelum submit.
- **PR-4 — Read-Only ADMIN System Health Dashboard (`frontend/src/views/SystemHealthDashboard.vue`, `frontend/src/utils/systemHealth.js`, `frontend/src/services/systemHealthService.js`, `frontend/src/router/index.js`, `frontend/src/layouts/MainLayout.vue`, `frontend/.env.example`):**
  - Menambahkan route `/system-health` dan menu sidebar `Kesehatan Sistem` khusus `ADMIN` di balik feature flag frontend `VITE_SYSTEM_HEALTH_ENABLED=false` (default nonaktif, *fail-closed* ke `not-found` bila nonaktif), terpisah dari flag backend `SYSTEM_HEALTH_ENABLED=false`.
  - Menyajikan lima tab *read-only* menggunakan endpoint `GET /api/admin/system-health/{summary,trends,events}`:
    1. **Ringkasan:** status keseluruhan, waktu pembaruan WIB, kualitas data monitoring, `topImpact` (prioritas `P1`/`P2`/`INFO`, sejak kapan, PIC, tindakan pertama, referensi runbook), ringkasan layanan/perlindungan data/rilis, serta grafik tren SVG (`1 jam`, `6 jam`, `24 jam`, `7 hari`) tanpa data fiktif saat riwayat kosong atau tanpa trafik.
    2. **Layanan:** status layanan dari kontrak backend (`migrator` `COMPLETED` dengan `exitCode === 0` dinilai normal; rincian per-layanan Backend/Frontend/PostgreSQL/Nginx ditandai `Belum diketahui` tanpa pembacaan Docker langsung).
    3. **Backup & DR:** menggunakan kembali helper `backupStatus.js` PR-3 untuk memisahkan target RPO 6 jam, jadwal otomatis vs backup manual, keterlambatan jadwal, titik pemulihan lokal sah, status lokal/NAS, integritas checksum/HMAC, bukti salinan fisik independen, hasil uji pemulihan, durasi aktual, serta usulan RTO 30 menit menunggu persetujuan IT.
    4. **Kejadian:** daftar insiden dengan filter status/prioritas, pagination, waktu mulai/deteksi pertama, durasi deteksi & respons, PIC, tindakan pertama, dan referensi runbook (tanpa tombol aktif `ACKNOWLEDGE`/`RESOLVE` selama backend masih *read-only*).
    5. **Rilis:** identitas rilis hanya dari pengukuran backend (tanpa versi aplikasi statis palsu).
  - Menerapkan *auto-refresh* terkendali 60 detik khusus `summary` yang berhenti saat tab browser tidak aktif, komponen *unmount*, logout, pergantian identitas/role, atau respons `401`/`403`/`404`; menangani `429` dan timeout; menggunakan `AbortController` + *stale-response guard*; serta tidak menyimpan data monitoring ke `localStorage`/`sessionStorage`.
  - Menambahkan 11 unit/integration test Vitest/Vue Test Utils (`frontend/src/__tests__/system-health-dashboard.spec.js`).
  - Hardening akhir review Beeru PR-4 (8 temuan):
    1. Konsistensi status keseluruhan pada `normalizeSummaryPayload()`: mempertahankan `CRITICAL`/`P1` bila ada konflik lintas dimensi, menolak `HEALTHY` saat dimensi wajib hilang, bukti backup tidak lengkap, `sourceState` non-`OK`, atau `dataQuality` tidak sehat.
    2. Pemisahan riwayat kosong vs kegagalan sumber pada `trends` dan `events` (`OK`, `ERROR`, `TIMEOUT`, `INVALID_DATA`, `CORRUPT_STATE`, tidak dikenal) dengan peringatan parsial dan tombol *Coba Lagi*.
    3. Pembersihan total `summary`, `trends`, `events`, penghentian polling, dan penguncian toggle/pergantian tab pada HTTP `401`/`403`/`404`; data terakhir dipertahankan berlabel *STALE* (bukan banner hijau) pada timeout/jaringan/`429` dengan dukungan `Retry-After`.
    4. Guard lifecycle `isDisposed`/`isMountedActive` dan validasi generasi sebelum & sesudah setiap `await` untuk mencegah request lanjutan atau timer tertinggal pasca-*unmount*, logout, ganti akun, atau pencabutan role `ADMIN`.
    5. Pemisahan kartu backup otomatis sah (`latestValidAtUtc` + `ageMs`), percobaan otomatis terakhir (`latestAttemptAtUtc`), percobaan manual (termasuk kegagalan `MANUAL_EXPLICIT`), titik pemulihan lokal sah, dan catatan keterbatasan status eksplisit lokal/NAS.
    6. Polling 60 detik sinkron untuk `summary` + tab aktif saja (mempertahankan filter & pagination), jeda saat tab tersembunyi, pembaruan terkendali saat tab kembali aktif, serta indikator waktu ambil per sumber.
    7. Perbaikan urutan evaluasi migrator: `FAILED` atau `exitCode !== 0` selalu `CRITICAL` (mendahului `RUNNING` -> `WARNING`, `COMPLETED` + `0` -> `HEALTHY`).
    8. Kunci operasi restore lintas tutup/buka ulang/*remount* modal menggunakan `reactive()` lock di memori (mencegah restore ganda saat *in-flight* maupun *completed-pending-reload*, tetap *retryable* pada kegagalan kontrak, dan menampilkan peringatan verifikasi saat timeout).
  - Penyempurnaan visual lokal komponen dashboard: kontras banner dark mode solid, timestamp `tabular-nums`, label awal/akhir/min/maks + tooltip SVG pada grafik tren, serta tombol rentang grafik rapi pada tablet tanpa mengubah tema global.
- **PR-4 Final Corrections (`frontend/src/services/api.js`, `settingsService.js`, `DatabaseBackupModal.vue`, `systemHealth.js`, `SystemHealthDashboard.vue`):**
  - Mencegah *automatic 401 refresh + replay* pada POST non-idempoten `/settings/database/trigger`, `/settings/database/restore`, dan `/settings/database/backup` (termasuk saat request berada di belakang *refresh* aktif) melalui `skipAuthRetry: true` dan guard URL defense-in-depth, tanpa mengubah perilaku GET monitoring, login, maupun workflow transaksi existing.
  - Memperbaiki konsistensi konflik `P2` vs `HEALTHY` pada `normalizeSummaryPayload()`.
  - Memisahkan identitas query pada `trends` dan `events` agar data lama milik filter/halaman/rentang berbeda tidak pernah ditampilkan di bawah label baru saat gagal/timeout.
  - Menegakkan masa tunggu `Retry-After` (HTTP `429`) secara seragam pada polling, refresh manual, *Coba Lagi*, pergantian tab, perubahan filter, dan pagination dengan tampilan hitung mundur.
- **PR-5 — Isolated Read-Only Monitoring Collectors (`backend/src/system-health/collectors/`, `scripts/collect-gms-host-snapshot.ps1`):**
  - Menambahkan arsitektur tiga sumber di balik feature flag `SYSTEM_HEALTH_COLLECTOR_ENABLED=false` (default nonaktif; `SYSTEM_HEALTH_ENABLED=false` dan `VITE_SYSTEM_HEALTH_ENABLED=false` tetap default):
    1. `app-telemetry` (`app-telemetry.collector.ts`): pengukuran latensi P95 bisnis ringan di memori (ring buffer terbatas 500 sampel, jendela 60 detik, tanpa PII/body/token/identitas/transaksi), memisahkan trafik probe/monitoring/sintetis, mempertahankan `0` asli dan melaporkan `NO_TRAFFIC`/`p95Ms: null` tanpa trafik bisnis.
    2. `windows-host-collector` (`file-snapshot.reader.ts` & `scripts/collect-gms-host-snapshot.ps1`): collector Windows *read-only* terpisah (allowlist container GMS saja, tanpa menyentuh Pacific/`.env`/ACL/Scheduled Task/compose/prune), pembacaan file terbatas (512 KB, anti-symlink/traversal via `secure-path.util.ts`), penulisan atomik, format UTC milidetik ketat, serta pelestarian bukti valid terakhir.
    3. `external-user-probe` (`external-user-probe.collector.ts`): adapter probe HTTP *read-only* dengan allowlist URL ketat, timeout & batas ukuran respons, tanpa kredensial/transaksi, serta membedakan `LOCAL_SAME_HOST` (`UNKNOWN`) dari `EXTERNAL_INDEPENDENT`.
  - `CompositeSystemHealthSourceProvider` menjalankan pengumpulan di luar request GET (GET hanya membaca snapshot immutable di memori), mencatat tren (`recordTrendPoint`) dan insiden terdeduplikasi (`recordEvent`) pada history store terpisah, mempertahankan insiden `OPEN P1` saat sumber hilang, dan membersihkan timer saat shutdown.
  - Koreksi akhir review independen Beeru PR-5 (9 kelompok temuan):
    1. **External Probe Failure:** Memisahkan kesegaran bukti, status ketersediaan aplikasi, dan perspektif lokasi pengamatan independen (`evaluateExternalProbeStatus()`). HTTP `502`/`503`/`504`, timeout, dan kegagalan koneksi dari probe independen diteruskan sebagai `CRITICAL`/`P1` ke summary, `topImpact`, riwayat insiden, dan dashboard PR-4 (`LOCAL_SAME_HOST` tetap `UNKNOWN`, bukti kedaluwarsa `STALE`).
    2. **Konsistensi Insiden Lintas Store:** Menambahkan `recordEvent()` pada `InMemorySystemHealthHistoryStore` (selaras `FileSystemHealthHistoryStore`) dan menyatukan pembuatan temuan pada `monitoring-findings.util.ts` (`buildOperationalFindings()`) dengan fingerprint stabil terpisah untuk setiap kelas gangguan (`backup-execution`, `backup-integrity`, `backup-auto:overdue`, `backup-independent:unproven`, `backup-restore-drill`, `core-services:down/degraded`, `migrator:<id>`, `upload-readiness`, `external-probe`, `release:mismatch`) agar `P1` dan `P2` simultan tidak pernah saling menutupi.
    3. **Integritas Snapshot & Data Quality:** Memvalidasi `expectedSourceId` (`windows-host-collector` untuk host reader), hash kanonik SHA-256 (`AMBIGUOUS_PAYLOAD` bila payload berbeda pada timestamp + sequence sama; idempoten bila identik), penolakan sequence mundur (`OUT_OF_ORDER`), serta penurunan langsung `meta.dataQuality.overall` (tidak `HEALTHY` tanpa peringatan) saat pembacaan terbaru gagal meskipun snapshot valid terakhir masih segar.
    4. **Integrasi Runtime Terkendali:** Mendaftarkan middleware `AppTelemetryCollector` di `SystemHealthModule.configure()` memakai instance yang sama dengan `CompositeSystemHealthSourceProvider` (aktif hanya bila `SYSTEM_HEALTH_ENABLED=true` dan `SYSTEM_HEALTH_COLLECTOR_ENABLED=true`); melengkapi `scripts/collect-gms-host-snapshot.ps1` dengan pembaca artefak *read-only* berbatas (`storage`, manifest `*_manifest.json`, `restore_history.json`, `stable.json`, `release_manifest.json`, bukti unggah opsional, dan `-MockDockerJsonPath`); menambahkan konfigurasi env opsional `SYSTEM_HEALTH_PROBE_URL`, `SYSTEM_HEALTH_PROBE_ALLOWED_URLS`, `SYSTEM_HEALTH_PROBE_PERSPECTIVE` (default `UNCONFIGURED`); serta meneruskan `storage` dan `serviceDetails` hingga dashboard PR-4.
    5. **Failure Isolation:** Mengisolasi kegagalan pembacaan telemetry, host snapshot, probe eksternal, penulisan tren (`HISTORY_TREND_WRITE_FAILED`), dan penulisan event (`HISTORY_EVENT_WRITE_FAILED`) agar `collectOnce()` tidak pernah *reject* dan kegagalan penulisan tren tidak pernah melewati pencatatan insiden `P1`.
    6. **Shutdown Lifecycle Guard:** Menambahkan guard `lifecycleGen`, `stoppedExplicitly`, dan pembatalan `AbortController` probe aktif pada `stop()`/`onModuleDestroy()` agar respons terlambat setelah shutdown tidak memperbarui snapshot maupun menulis tren/insiden lanjutan (mendukung *restart* aman).
    7. **Akurasi Counter vs Sampel Telemetry:** Memisahkan penghitung request jendela bergulir 1 detik (`businessRequestCount`/`probeRequestCount` akurat tanpa terpotong kapasitas sampel) dari ring buffer latensi terbatas (`maxSamples = 500`, `latencySampleCount`, `p95Sampled`).
    8. **Pembedaan `RUNNING` vs `HEALTHY`:** Memeriksa status container dan Docker healthcheck secara terpisah (`coreServicesRunning`, `coreServicesHealthy`, `serviceDetails`); container `RUNNING` tanpa healthcheck dilaporkan `UNKNOWN` (bukan `HEALTHY`).
    9. **Pembacaan Respons Probe Berbatas:** Menerapkan `readResponseBounded()` yang memvalidasi `Content-Length` dan membaca stream chunk-by-chunk dengan pembatalan langsung (`reader.cancel()` + `AbortController.abort()`) bila byte melebihi `maxResponseBytes`.
  - Acceptance correction review independen Beeru PR-5 (9 temuan pra-UAT):
    1. **Konsistensi Healthcheck & Insiden Layanan:** Menyatukan evaluasi layanan utama pada `evaluateCoreServicesAssessment()` sehingga `4/4` berjalan dengan 1 `UNHEALTHY` maupun `3/4` dengan 1 `EXITED` menghasilkan `CRITICAL`/`P1` konsisten di summary dan event (tanpa duplikasi P1+P2 untuk akar masalah sama), sementara `RUNNING` tanpa healthcheck tetap `UNKNOWN`.
    2. **Perlindungan RPO Backup Lokal 6 Jam:** Menambahkan fingerprint khusus `fp:backup-local-rpo:breached` (`P1`) saat bukti lengkap & bersih menunjukkan tidak ada titik lokal sah dalam `21.600.000 ms` (`21.600.001 ms` atau `backups: []`), menjaga `WARNING`/`P2` ketika manual sah tersedia, mempertahankan `OPEN P1` pasca-restart/sumber hilang, serta mencegah snapshot kedaluwarsa/gagal baca membuat P1 baru.
    3. **Integritas Salinan Independen:** Memisahkan `destinationIntegrityStatus: FAILED` sebagai `P1` (`fp:backup-independent:integrity-failed`) dari `NOT_PROVEN`/`SAME_HOST` sebagai `P2` (`fp:backup-independent:unproven`) lintas evaluator, API, events, dan `backupStatus.js`.
    4. **Kegagalan Observasi Docker:** Menambahkan `servicesObservationState` (`OBSERVED`/`PARTIAL`/`FAILED`/`UNKNOWN`) sehingga kegagalan penuh `docker inspect` menghasilkan `UNKNOWN`, `coreServicesRunning: null`, dan `dataQuality: PARTIAL` tanpa P1 palsu sambil mempertahankan P1 sebelumnya yang masih `OPEN`.
    5. **External Probe Oversized pada HTTP 502/503/504:** Mempertahankan status `CRITICAL`/`P1` (`HTTP_<status>_OVERSIZED`) ketika header `502`/`503`/`504` sudah diterima meski body melebihi batas ukuran (stream tetap dibatalkan secara bounded; HTTP `200` oversized tetap `UNKNOWN`).
    6. **Ketepatan Timestamp Insiden:** Memakai `postProbeNowMs` setelah probe selesai sehingga `detectedAtUtc` tidak mendahului `measuredAtUtc`, `detectionDelaySec` tidak negatif, `firstDetectedAtUtc`/`incidentStartedAtUtc`/`topImpact.sinceUtc` stabil pada pengulangan, dan waktu mulai tidak diketahui tetap `null`.
    7. **Akurasi Rolling Window Telemetry:** Menyelaraskan batas milidetik counter dan sampel latensi (`[nowMs - windowMs, nowMs]`, teruji pada `59.999`/`60.000`/`60.001`/`60.500 ms`, lintas detik, dan clock skew) sambil mempertahankan memori terbatas dan counter eksak (`600` request, `500` sampel).
    8. **Kelengkapan Bukti Backup PowerShell:** Manifest rusak, kosong, terlalu besar, tidak memiliki field wajib, atau melampaui `-MaxBackupManifests` kini dicatat sebagai `evidenceComplete: false` dengan `rejectedRecordCount` yang diteruskan hingga `/summary` (`meta.dataQuality.rejectedBackupRecordCount`), sambil menjaga record valid tetap tersedia tanpa inferensi checksum/HMAC.
    9. **Isolasi Mode Mock Docker:** Bila `-MockDockerJsonPath` diberikan tetapi hilang, rusak, atau melebihi batas ukuran, script berhenti dengan error terkontrol dan tidak pernah melakukan fallback ke `docker inspect` aktual (sekaligus memperbaiki `Get-GmsOptionalProp` untuk objek JSON kosong `{}` pada StrictMode).
  - Final targeted correction review independen Beeru PR-5 (3 masalah tersisa):
    1. **Stale Host Evidence & False P1:** Menyatukan kebijakan kelayakan bukti host (`hostEvidenceUsable`) pada `SystemHealthService.getSummary()` dan `systemHealth.js` sehingga snapshot host yang `STALE`, korup, hilang, atau gagal dibaca tidak pernah memicu `CRITICAL`/`P1` baru atau membajak `topImpact` dari bukti lama; nilai historis tetap dipertahankan read-only, `OPEN P1` sebelumnya tetap bertahan lintas restart, dan probe eksternal independen HTTP `503` aktif tetap menjadi `CRITICAL`/`P1` pada `topImpact`.
    2. **Validasi Berlapis `localStatus` Manifest Backup:** Memperketat `scripts/collect-gms-host-snapshot.ps1` (hanya menerima `VERIFIED`/`FAILED` untuk bukti lengkap; missing/kosong/`UNKNOWN`/tidak dikenal ditolak dengan `evidenceComplete: false` dan `rejectedRecordCount` akurat tanpa double-counting), `FileSnapshotReader`, `evaluateBackupMonitoring()`, dan `monitoring-findings.util.ts` (`UNKNOWN` memblokir klaim RPO lokal breached sambil tetap mempertahankan kegagalan integritas terbukti dan `backups: []` bersih sebagai `P1`).
    3. **Circular Counter Telemetry per Milidetik:** Mengganti overflow bucket 1 detik di `AppTelemetryCollector` dengan `ExactMsRingCounter` berbasis `Uint32Array(windowMs + 5_001)` (~260 KB tetap per counter) yang akurat hingga 1 ms (`5.101` @ `T+60.000 ms`, `5.100` @ `T+60.500 ms`, `5.000` @ `T+60.901 ms`), O(1) per request, tanpa pertumbuhan array, dengan dukungan clock skew dan sampel latensi tetap dibatasi `500`.
- **Catatan status:** PR-3, PR-4 final, dan acceptance correction PR-5 telah diimplementasikan pada branch pengembangan dengan seluruh feature flag default `false`; menunggu independent review Beeru sebelum UAT (produksi tetap **NO-GO**).

---

## [v6.0.2] — Unreleased *(Backup & Disaster Recovery Hardening Candidate — In Review)*

Remediating Phase 5B Actual Golden Baseline Recovery Drill findings (`pg_dump 19.0` vs PostgreSQL `15.18` server mismatch & historical recovery helper hardening) without changing database schema, migrations (`30/30`), or business workflows:

- **PostgreSQL 15 Client Alignment (`backend/Dockerfile`):**
  - Menyelaraskan seluruh stage (`builder`, `migrator`, `prod_deps`, `runtime`) ke `node:22-alpine3.22` (repository resmi Alpine 3.22) dengan paket **`postgresql15-client`** (`15.20-r0`), menggantikan `postgresql-client` unpinned (`19.0` pada Alpine 3.25).
  - Menambahkan build-time assertion (`pg_dump`, `pg_restore`, `psql` major version `15.`) secara fail-closed.
- **Fail-Closed Compatibility Preflight & Manifest Metadata (`backend/src/settings/database-backup.service.ts`):**
  - Menambahkan `parsePgMajorVersion` dan `evaluatePgBackupCompatibility` untuk memeriksa kesesuaian major version `pg_dump` vs `SHOW server_version;` sebelum backup `PG_CUSTOM` (menolak `CLIENT_NEWER`, `CLIENT_OLDER`, dan `UNKNOWN` secara fail-closed).
  - Memperluas `BackupManifest` secara backward-compatible dengan `pgClientVersion`, `pgClientMajor`, `pgServerVersion`, `pgServerMajor`, dan `pgCompatibilityStatus`, serta mengisi `postgresVersion` dari server aktual.
  - Memperjelas header informasional `globals.sql` (tanpa menaikkan privilege `gms_backup`) untuk mengarahkan inisialisasi role bare-metal ke `deploy/postgres/01-init-least-privilege-roles.sh`.
- **Historical Backup Cross-Version Helper Hardening (`scripts/gms-production-restore.ps1`):**
  - Menghapus enumerasi dinamis `docker images` dan fallback tag mutable (`postgres:18-alpine`, `postgres:17-alpine`, `aplikasigatemanagementsystem-migrator:latest`).
  - Memvalidasi skema policy `release_manifest.json` (`-PgCompatHelperManifestPath` / `GMS_PG_COMPAT_HELPER_MANIFEST`: `PRODUCTION_RELEASE` / `IMMUTABLE_DIGEST_ONLY`), keanggotaan exact digest `@sha256:` (`migrator`/`backend`), serta ketersediaan offline lokal via `Resolve-GmsTrustedPgCompatHelperImages` sebelum mutasi database. Verifikasi kriptografis manifest (SHA-256 `RELEASE_CHECKSUMS.sha256` & Sigstore attestation) dilakukan secara wajib *out-of-band* oleh operator sebelum staging offline (lihat `docs/RPO_RTO_DR_POLICY.md` §6).
  - Menggunakan file filter `filter.awk` (Base64 / file copy, tanpa inline `awk '...'` yang rentan quoting Windows PowerShell 5.1) sambil mempertahankan isi blok `COPY`.
  - Mengisolasi container konversi dengan `--pull=never --network none --cap-drop ALL --security-opt no-new-privileges:true`, `umask 077`, verifikasi ACL direktori temp (`AreAccessRulesProtected` / `chmod 700`, fail-closed), serta cleanup pada `finally`.
- **Catatan status:** Belum dirilis sebagai tag/release `v6.0.2`; menunggu independent review dan CI/DR acceptance.

---

## [v6.0.1] — 2026-12-24 *(Published Immutable Software Release — Production Deployment Pending)*

Patch security hardening pasca-penguncian baseline `v6.0.0` (tanpa perubahan business logic, API contract, Prisma schema, maupun daftar 30 migrasi):

- **Wave 1 — Backend Path Security Hardening (PR #53, merged `ba668c4`):**
  - Utility terpusat `secure-path.util.ts` (`resolveContainedPath`, `ensureContainedDirectory`, `openContainedFileReadOnly` dengan `O_NOFOLLOW`, `writeContainedFileExclusive` dengan `flag: 'wx'`, `safeUnlinkContainedFile`, dan validasi `anchorDir`).
  - Menjadikan `allowedBaseDir` wajib pada `validateMagicBytes`.
  - Seluruh 9 original CodeQL `js/path-injection` alerts tertutup (`fixed`, tanpa dismissal); `0` open CodeQL alerts.
- **Wave 2 — Backend Dependency Security & Security Policy (PR #54, merged `9f7bb89`):**
  - Menutup 6/6 backend Dependabot alerts (`semver@7.8.6` runtime, `terser@5.51.4`, `glob@14.0.9`, `minimatch@11.0.22`) tanpa dismissal (`0` open backend alerts).
  - Temporary scoped override: `"@nestjs/cli": { "glob": "^14.0.6" }` (evaluasi ulang saat upstream merilis versi aman).
  - Menambahkan `SECURITY.md` (public-safe, GitHub Private Vulnerability Reporting).
- **Wave 3 — Frontend Dependency Security & Toolchain Consolidation (PR #55, merged `f404244`):**
  - Mengonsolidasikan 8 Dependabot PRs (`#44, #46–#52`) dan menutup 33/33 frontend Dependabot alerts (`vite@7.3.8`, `vitest@4.1.12`, `happy-dom@21.0.4`, `@vitest/mocker@4.1.12`, `postcss-selector-parser@6.1.6`, `minimatch@11.0.22`, `brace-expansion@5.1.6`, `ws@8.23.4`; menghapus `tinypool`, `vite-node`, nested `vite@5`, nested `esbuild@0.21`, `cross-spawn`, dan `semver`).
  - Temporary scoped override: `"js-beautify": { "glob": "^14.0.6", "editorconfig": "^4.0.3" }` (efektif mensyaratkan Node.js `>=22` untuk build/test frontend).
- **Wave 4 — Migrator Container Hardening (Branch `fix/v6.0.1-migrator-security-hardening`, pending merge):**
  - Menghapus `npm`, `npx`, `corepack`, `yarn`, dan `yarnpkg` dari **filesystem aktif** stage `migrator` di `backend/Dockerfile` melalui Docker layer whiteout (`rm -rf /usr/local/lib/node_modules/{npm,corepack} /usr/local/bin/{npm,npx,corepack,yarn,yarnpkg} /opt/yarn*` serta menghapus `/home/node/.npm`) — *bukan* menghapus layer dasar `node:22-alpine` secara fisik dari image history. Seluruh pemanggilan migrator diganti ke local Node/Prisma CLI (`node /app/node_modules/prisma/build/index.js`, `node scripts/check-migration-drift.js`, `node /app/node_modules/ts-node/dist/bin.js`, dan `node dist/prisma/seed.js` sesuai `package.json#prisma.seed`).
  - *Perbedaan dengan stage `runtime`:* `runtime` saat ini menghapus `/usr/local/lib/node_modules/npm` dan `/usr/local/bin/{npm,npx,corepack}`, sedangkan `migrator` juga menghapus `/usr/local/lib/node_modules/corepack`, `/usr/local/bin/{yarn,yarnpkg}`, dan `/opt/yarn*`.
  - Menghilangkan 36/36 `CRITICAL`/`HIGH` CVEs yang sebelumnya berada di global `npm` CLI dari filesystem aktif `gms-backend-migrator` (SBOM components: `1054` → `858`, global npm components: `196` → `0`) dan membersihkan `.trivyignore.yaml` menjadi `vulnerabilities: []`. Blocking CI Trivy gate tetap menggunakan `--ignore-unfixed`; pemindaian suplemental tanpa `--ignore-unfixed` dilakukan terpisah saat review rilis.
  - **Catatan status:** Belum dirilis sebagai tag/release `v6.0.1`; menunggu final merge, CI `master`, dan seluruh gate recovery wajib pada `AGENTS.md`.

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
