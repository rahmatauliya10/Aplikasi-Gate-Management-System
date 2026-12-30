# System Health Monitoring & Backup Visibility (GMS v6.1.0 — In Review)

Dokumen ini menjelaskan arsitektur publik-safe untuk fitur pemantauan kesehatan sistem dan penyempurnaan tampilan status backup pada branch pengembangan `v6.1.0` (PR-1 s.d. PR-5).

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

## 5. Dashboard Kesehatan Sistem ADMIN (PR-4)

- **Feature Flag Frontend:** `VITE_SYSTEM_HEALTH_ENABLED` (default: `false`). Bila bernilai selain `'true'`, menu sidebar `Kesehatan Sistem` disembunyikan dan navigasi langsung ke `/system-health` diarahkan ke `not-found` (*fail-closed*).
- **Kontrol Akses & Sumber Data:** Halaman `/system-health` (`SystemHealthDashboard.vue`) hanya tersedia bagi peran `ADMIN` dan hanya membaca endpoint *read-only* `GET /api/admin/system-health/{summary,trends,events}`. Dashboard tidak mengakses Docker, tidak memindai filesystem, tidak memicu backup/restore, dan tidak menyimpan data monitoring pada `localStorage` atau `sessionStorage`.
- **Struktur Lima Tab:**
  1. `Ringkasan` — status keseluruhan, pembaruan terakhir WIB, kualitas data monitoring, masalah paling berdampak (`P1`/`P2`/`INFO`, waktu mulai, PIC, tindakan pertama, referensi runbook), ringkasan layanan/perlindungan data/rilis, dan grafik tren SVG (`1 jam`, `6 jam`, `24 jam`, `7 hari`).
  2. `Layanan` — status layanan sesuai kontrak backend (`migrator` `COMPLETED` dengan `exitCode === 0` dinilai normal).
  3. `Backup & DR` — memakai ulang utilitas `backupStatus.js` PR-3 secara *read-only* tanpa tombol restore otomatis.
  4. `Kejadian` — daftar insiden dengan filter status/prioritas, pagination, serta durasi deteksi dan respons.
  5. `Rilis` — identitas versi/commit/digest hanya jika dilaporkan oleh backend.
- **Polling & Ketahanan Kesalahan:** Pembaruan otomatis berjalan setiap 60 detik untuk `summary` dan tab aktif (`trends` pada `Ringkasan`, `events` pada `Kejadian` dengan mempertahankan filter/halaman), berhenti saat tab tersembunyi, logout, perubahan identitas/role, *unmount*, atau respons `401`/`403`/`404`. Pada `401`/`403`/`404`, seluruh data (`summary`, `trends`, `events`) dibersihkan dan toggle/tab dikunci. Pada timeout, gangguan jaringan, atau `429` (mendukung `Retry-After`), data terakhir dipertahankan dengan label *STALE* (tidak mempertahankan banner hijau). Request memakai `AbortController`, `isDisposed` guard, dan *stale-response guard*.
- **Konsistensi Sumber & Status Migrator:** Status keseluruhan menolak `HEALTHY` saat dimensi wajib hilang, bukti backup tidak lengkap, `sourceState` bukan `OK`, atau `dataQuality` tidak sehat, serta tetap mempertahankan `CRITICAL`/`P1`. Urutan evaluasi migrator: `FAILED` atau `exitCode !== 0` -> `CRITICAL`, `RUNNING` -> `WARNING`, `COMPLETED` + `exitCode === 0` -> `HEALTHY`, selain itu `UNKNOWN`.
- **Riwayat Kosong vs Sumber Gagal:** Respons HTTP `200` dengan `meta.sourceState` bernilai `ERROR`, `TIMEOUT`, `INVALID_DATA`, `CORRUPT_STATE`, atau tidak dikenal selalu menampilkan peringatan sumber gagal/parsial dan tidak diklaim sebagai riwayat kosong.
- **Kunci Operasi Restore Lintas Modal:** `DatabaseBackupModal.vue` menjaga operation lock reaktif di memori lintas penutupan/pembukaan ulang/*remount* modal selama request *in-flight* maupun menunggu reload pasca-sukses, sementara logout tetap membersihkan data sensitif dan membatalkan timer reload.
- **Keterbatasan Saat Ini:**
  - Rincian per-layanan Backend, Frontend, PostgreSQL, dan Nginx belum tersedia pada kontrak backend sehingga ditampilkan `Belum diketahui`.
  - Versi aplikasi statis tidak dipakai sebagai bukti versi berjalan; data rilis tampil sesuai ketersediaan backend.
  - Aksi `ACKNOWLEDGE` dan `RESOLVE` belum tersedia karena API backend masih bersifat *read-only*.
  - Pengaturan tema aplikasi saat ini menggunakan `darkMode: 'media'` default Tailwind CSS dengan gaya header/latar utama aplikasi yang terang pada `PageHeader.vue` dan `MainLayout.vue`.

## 6. Collector Monitoring Terisolasi (PR-5)

### Aliran Data & Feature Flags
```text
app-telemetry (memori, tanpa PII)     ─┐
windows-host-collector (file atomik)  ─┼─> CompositeSystemHealthSourceProvider (collectOnce background)
external-user-probe (allowlist GET)   ─┘        │
                                                ├─> Snapshot immutable di memori ─> GET /api/admin/system-health/* ─> Dashboard PR-4
                                                └─> History Store terpisah (90 hari, deduplikasi OPEN P1)
```

Seluruh feature flag **wajib tetap `false` secara default** hingga review independen dan persetujuan operator selesai:
- `SYSTEM_HEALTH_ENABLED=false` (API backend)
- `SYSTEM_HEALTH_COLLECTOR_ENABLED=false` (collector & evaluator background)
- `VITE_SYSTEM_HEALTH_ENABLED=false` (menu & halaman frontend)

### Konfigurasi Tanpa Secret, Interval & Batas Freshness
- `SYSTEM_HEALTH_SNAPSHOT_DIR`: direktori khusus monitoring untuk membaca snapshot file (tanpa symlink/traversal; batas ukuran 512 KB).
- `SYSTEM_HEALTH_SNAPSHOT_FILE`: nama file snapshot (default `windows-host-snapshot.json`).
- `SYSTEM_HEALTH_HISTORY_DIR`: direktori khusus history store terpisah di luar database PostgreSQL bisnis.
- **Interval & Freshness:**
  - `app-telemetry`: jendela 60 detik, `maxSamples = 500`, `maxAgeMs = 120000` ms.
  - `windows-host-collector`: `maxAgeMs = 180000` ms (timestamp UTC ISO-8601 milidetik `yyyy-MM-ddTHH:mm:ss.fffZ`).
  - `external-user-probe`: `timeoutMs = 3000` (maks 5000 ms), `maxResponseBytes = 16384`, `maxAgeMs = 180000` ms.
  - Siklus evaluator background: 60 detik (`timer.unref()`, dibersihkan saat `onModuleDestroy()`).
- **Dampak Performa:** Pengukuran `app-telemetry` hanya memakai ring buffer numerik terbatas di memori; request GET dashboard tidak memindai filesystem, tidak menjalankan perintah OS, tidak menyentuh Docker socket, dan tidak menulis riwayat.

### Panduan Aktivasi & Penonaktifan (Tahap Mendatang / Setelah Persetujuan)
- **Aktivasi terisolasi/terkendali:** Jalankan `scripts/collect-gms-host-snapshot.ps1` secara *read-only* (mode fixture untuk uji coba: `-FixturePath <file> -DryRun`), pastikan direktori snapshot dan history terpisah dengan izin minimum, lalu set `SYSTEM_HEALTH_ENABLED=true`, `SYSTEM_HEALTH_COLLECTOR_ENABLED=true`, dan `VITE_SYSTEM_HEALTH_ENABLED=true` hanya setelah seluruh gate persetujuan lulus.
- **Penonaktifan segera:** Set `SYSTEM_HEALTH_COLLECTOR_ENABLED=false` (dan bila perlu `SYSTEM_HEALTH_ENABLED=false`, `VITE_SYSTEM_HEALTH_ENABLED=false`). Backend kembali otomatis ke `DefaultSystemHealthSourceProvider` (`UNKNOWN`) tanpa timer aktif dan tanpa menyentuh transaksi maupun scheduler backup.

### Batasan Sumber & Arti Status
- Kebutuhan izin minimum host collector: akses *read-only* pada allowlist 5 container GMS (`gate-system-backend`, `gate-system-frontend`, `gate-system-nginx`, `gate-system-postgres`, `gate-system-migrator`); dilarang mengakses Pacific, `.env`, secret, compose, ACL, atau menjalankan prune/restart.
- Keberadaan hash checksum atau string signature saja tidak dianggap terverifikasi (`checksumValid`/`hmacValid` memerlukan boolean eksplisit dari verifier berwenang).
- Salinan NAS tidak otomatis dianggap lokasi fisik independen (`NOT_PROVEN` bila belum dikonfirmasi IT).
- Probe lokal (`LOCAL_SAME_HOST`) tidak dianggap bukti akses eksternal pengguna (`UNKNOWN`).

### Penguatan Koreksi Akhir PR-5 (Koreksi 01–09)
- **Konfigurasi Env Opsional Probe Independen:** `SYSTEM_HEALTH_PROBE_URL`, `SYSTEM_HEALTH_PROBE_ALLOWED_URLS`, dan `SYSTEM_HEALTH_PROBE_PERSPECTIVE` (default `UNCONFIGURED`). Hanya nilai `EXTERNAL_INDEPENDENT` yang dapat melaporkan ketersediaan eksternal (`200` normal, `502`/`503`/`504`/timeout/koneksi gagal -> `CRITICAL`/`P1`, kedaluwarsa -> `STALE`, `LOCAL_SAME_HOST` -> `UNKNOWN`).
- **Aktivasi Middleware & Collector Bersyarat Ganda:** `AppTelemetryCollector` hanya didaftarkan sebagai middleware NestJS dan `CompositeSystemHealthSourceProvider` hanya aktif apabila `SYSTEM_HEALTH_ENABLED=true` **dan** `SYSTEM_HEALTH_COLLECTOR_ENABLED=true`. Bila salah satu bernilai selain `true`, sistem tetap memakai `DefaultSystemHealthSourceProvider` (`UNKNOWN`).
- **Pembacaan Respons Probe Berbatas:** Adapter probe memvalidasi header `Content-Length` dan membaca `ReadableStream` per chunk; stream langsung dibatalkan (`cancel()` + `abort()`) bila melebihi `maxResponseBytes`.
- **Integritas Snapshot & Kualitas Data:** `FileSnapshotReader` menolak `sourceId` yang tidak cocok (`windows-host-collector` wajib untuk host reader), sequence mundur (`OUT_OF_ORDER`), serta payload berbeda dengan timestamp + sequence identik (`AMBIGUOUS_PAYLOAD` via SHA-256 kanonik). Saat pembacaan terbaru gagal, snapshot valid terakhir dan `measuredAtUtc` asli dipertahankan tetapi `meta.dataQuality.overall` langsung diturunkan (tidak `HEALTHY` tanpa peringatan).
- **Pemisahan Counter vs Sampel Latensi:** Penghitung request bisnis/probe memakai bucket 1 detik akurat dalam jendela 60 detik (tidak terpotong oleh `maxSamples = 500`), sementara `latencySampleCount` dan `p95Sampled` menandakan apakah P95 dihitung dari sampel terbatas.
- **Konsistensi Insiden & Isolasi Kegagalan:** Baik `InMemorySystemHealthHistoryStore` maupun `FileSystemHealthHistoryStore` mendukung `recordEvent()` memakai daftar fingerprint stabil dari `monitoring-findings.util.ts`, sehingga masalah `P1` dan `P2` simultan dicatat terpisah. Kegagalan penulisan tren (`HISTORY_TREND_WRITE_FAILED`) tidak melewati pencatatan insiden `P1`, dan `stop()`/`onModuleDestroy()` membatalkan probe aktif serta menolak penulisan terlambat.
- **Pemisahan `RUNNING` vs `HEALTHY`:** Container `RUNNING` tanpa Docker healthcheck dilaporkan `UNKNOWN` pada `serviceDetails`; `coreServicesRunning` dan `coreServicesHealthy` dikirim terpisah secara *backward-compatible*.
- **Parameter Opsional `scripts/collect-gms-host-snapshot.ps1`:** Mendukung pembacaan *read-only* terisolasi melalui `-StoragePath`, `-LocalBackupDir`, `-RestoreHistoryPath`, `-UploadEvidencePath`, `-ReleasePointerPath`, `-ReleaseManifestPath`, serta mode uji `-MockDockerJsonPath` dan `-FixturePath` (dibatasi `-MaxBackupManifests`, default `200`). Tidak membaca isi dump database, transaksi, `.env`, maupun aplikasi Pacific.

### Matriks Status Implementasi vs Verifikasi
| Area | Status Implementasi | Status Verifikasi Saat Ini |
|---|---|---|
| API PR-2 & Indicator Engine PR-1 | Selesai | Lulus unit/API test terisolasi & sanitasi |
| Backup Modal PR-3 & Dashboard PR-4 | Selesai | Lulus Vitest/Vue Test Utils, Vite build, dan preview visual mock sintetis |
| `app-telemetry` Middleware & Bucket Counter | Selesai | Lulus pengujian integrasi NestJS + Supertest (tanpa `recordRequest()` manual) |
| `FileSnapshotReader`, `external-user-probe`, Failure Isolation | Selesai | Lulus simulasi mock HTTP/stream, korup/ambigu, shutdown abort, in-memory & file store |
| `scripts/collect-gms-host-snapshot.ps1` | Selesai | Teruji AST + mock Docker JSON + fixture artefak lokal; **belum diuji pada host Windows/Docker aktual** |
| Verifikasi HMAC/Checksum, Lokasi Fisik Independen, Restore Drill | Kontrak siap (`UNKNOWN`/`NOT_PROVEN` bila tanpa bukti) | Menunggu bukti verifier resmi & konfirmasi/persetujuan IT (RTO 30 menit masih usulan) |
| Probe Eksternal Independen Aktual & Aktivasi Produksi | Nonaktif (semua flag `false`) | **Belum diaktifkan; produksi tetap NO-GO** |

### Acceptance Correction PR-5 (Temuan 01–09 Pra-UAT)
- **Shared Core Service Assessment:** `evaluateCoreServicesAssessment()` menjadi sumber tunggal bagi `summary` dan pencatatan insiden sehingga `UNHEALTHY`/`EXITED`/`RESTARTING` menghasilkan `CRITICAL`/`P1` dengan fingerprint `fp:core-service:<logicalId>` tanpa duplikasi P2 agregat; `RUNNING` tanpa healthcheck tetap `UNKNOWN`.
- **Observasi Docker Gagal vs Layanan Berhenti:** Field `servicesObservationState` (`OBSERVED`/`PARTIAL`/`FAILED`/`UNKNOWN`) membedakan kegagalan `docker inspect` dari container berhenti (`FAILED` -> `coreServicesRunning: null`, `status: UNKNOWN`, `dataQuality: PARTIAL`, tanpa P1 palsu).
- **Fingerprint Backup Terpisah:** `fp:backup-local-rpo:breached` (`P1`, bukti lengkap & bersih > `21.600.000 ms` atau kosong), `fp:backup-independent:integrity-failed` (`P1`, `destinationIntegrityStatus: FAILED`), dan `fp:backup-independent:unproven` (`P2`, `NOT_PROVEN`/`SAME_HOST`). Snapshot gagal baca atau kedaluwarsa tidak membuat P1 baru, namun `OPEN P1` sebelumnya tetap dipertahankan lintas restart.
- **Probe Oversized Gateway & Timestamp Pasca-Probe:** Respons HTTP `502`/`503`/`504` yang melebihi batas ukuran tetap `CRITICAL`/`P1` (`HTTP_<status>_OVERSIZED`) sambil membatalkan stream secara bounded; waktu deteksi insiden memakai `postProbeNowMs` setelah probe selesai sehingga `detectionDelaySec >= 0` dan waktu mulai tidak diketahui tetap `null`.
- **Exact Rolling Window Telemetry:** Counter dan sampel latensi memakai batas milidetik yang sama (`[nowMs - windowMs, nowMs]`) dengan kapasitas memori terbatas (`maxExactTimestamps = 5000` + overflow bucket ketat, `maxSamples = 500`).
- **Kelengkapan Bukti PowerShell & Isolasi Mock Docker:** `scripts/collect-gms-host-snapshot.ps1` menandai `evidenceComplete: false` + `rejectedRecordCount` bila ada manifest rusak/kosong/terlalu besar/tidak lengkap/melebihi batas (`rejectedRecordCount` diteruskan hingga `meta.dataQuality.rejectedBackupRecordCount`), serta gagal terkontrol tanpa fallback ke `docker inspect` aktual saat `-MockDockerJsonPath` tidak valid.

### Final Targeted Correction PR-5 (3 Masalah Tersisa)
- **Kebijakan Kelayakan Bukti Host (`hostEvidenceUsable`):** `getSummary()` hanya mengevaluasi eskalasi baru dari bukti host bila `sourceState === OK`, tidak ada `HOST_SNAPSHOT_*` error, dan `windows-host-collector` berstatus `HEALTHY`. Saat host `STALE`/gagal baca, dimensi menampilkan `STALE`/`UNKNOWN` sambil mempertahankan timestamp historis read-only; `OPEN P1` terbukti tetap dipertahankan dan probe eksternal independen HTTP `503` aktif tetap memegang `topImpact`. Normalisasi frontend (`systemHealth.js`) juga menolak promosi ulang bukti host stale menjadi `CRITICAL`.
- **Validasi Berlapis `localStatus` Manifest Backup:** PowerShell hanya menerima `VERIFIED`/`FAILED` untuk `evidenceComplete: true`; missing/kosong/`UNKNOWN`/tidak dikenal menaikkan `rejectedRecordCount` tanpa double-counting. `FileSnapshotReader` menolak missing/kosong/tidak dikenal dan menandai `UNKNOWN` sebagai tidak lengkap (`evidenceComplete: false`). `evaluateBackupMonitoring()` dan `buildOperationalFindings()` menolak kesimpulan RPO breached bila terdapat record `UNKNOWN`, namun tetap menghasilkan `P1` untuk direktori bersih kosong (`backups: []`, `evidenceComplete: true`) dan kegagalan integritas terbukti.
- **Exact Millisecond Circular Telemetry Counter:** `ExactMsRingCounter` memakai buffer tetap `Uint32Array(windowMs + 5_001)` (~260 KB per counter untuk jendela 60 detik + buffer skew 5 detik) untuk trafik bisnis dan probe, menggantikan overflow bucket 1 detik sehingga presisi 1 ms tetap terjaga pada volume tinggi tanpa pertumbuhan memori. Rencana UAT terisolasi tersedia di [docs/UAT_SYSTEM_HEALTH_V6_1.md](UAT_SYSTEM_HEALTH_V6_1.md).
