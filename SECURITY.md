# Security Policy — Gate Management System (GMS)

Dokumen ini menjelaskan kebijakan keamanan, cakupan versi yang didukung, dan mekanisme pelaporan kerentanan untuk repository **Aplikasi Gate Management System (GMS)**.

---

## Supported Versions

| Version | Status | Security Fixes |
|---|---|---|
| `v6.0.x` (Production Stable) | Supported | Active (security & critical bugfix patches) |
| `v5.0.0-historical` and earlier (`v1.x`–`v4.x`, `v.1.11.26`) | Historical Archive | Not supported — retained for audit history only |

Untuk pengembangan dan perbaikan keamanan terbaru, selalu rujuk release terbaru pada branch `master` dan halaman [GitHub Releases](https://github.com/rahmatauliya10/Aplikasi-Gate-Management-System/releases).

---

## Reporting a Vulnerability (Private Vulnerability Reporting)

**Jangan melaporkan kerentanan keamanan melalui public GitHub Issue, Pull Request publik, atau diskusi terbuka.**

Repository ini mengaktifkan **GitHub Private Vulnerability Reporting**. Laporkan dugaan kerentanan secara pribadi melalui jalur resmi:

1. Buka tab **Security** pada repository:
   `https://github.com/rahmatauliya10/Aplikasi-Gate-Management-System/security`
2. Klik **Report a vulnerability** (menu **Advisories** → **Report a vulnerability**).
3. Sertakan informasi teknis yang cukup untuk reproduksi:
   - Deskripsi singkat kerentanan dan potensi dampaknya.
   - Versi atau commit SHA yang terdampak (mis. `v6.0.0`).
   - Langkah reproduksi atau Proof of Concept (PoC) minimal yang aman.
   - Komponen/endpoint terkait (tanpa menyertakan data transaksi atau kredensial asli).
   - Saran mitigasi atau perbaikan (opsional).

---

## Response Process & Expectations

Kami menangani laporan keamanan secara terstruktur:

1. **Acknowledgment:** Konfirmasi awal penerimaan laporan melalui thread Private Vulnerability Reporting.
2. **Triage & Assessment:** Verifikasi reproduksi, analisis akar masalah, penilaian tingkat keparahan (CVSS), dan penentuan apakah berdampak pada runtime production atau development toolchain.
3. **Remediation & Verification:** Perbaikan pada branch terisolasi disertai regression tests, CodeQL/dependency scan, dan seluruh CI security gates sebelum dirilis sebagai patch version (mengikuti [Semantic Versioning Policy](docs/SEMANTIC_VERSIONING_POLICY.md)).
4. **Disclosure:** Advisory keamanan dipublikasikan hanya setelah patch terverifikasi tersedia dan koordinasi selesai.

> Target waktu respons dapat bervariasi bergantung pada tingkat keparahan dan ketersediaan tim pengelola; laporan berdampak tinggi pada komponen runtime/autentikasi diprioritaskan.

---

## Scope & Safe Testing Guidelines

### In Scope
- Source code aplikasi backend (`backend/`), frontend (`frontend/`), dan script CI/release pada repository publik ini.
- Kerentanan aplikasi web/API (autentikasi, otorisasi, isolasi transaksi, validasi path/upload, injection, XSS/CSRF, dependency runtime, misconfig keamanan).
- Supply-chain & GitHub Actions workflow security pada repository ini.

### Out of Scope / Prohibited
- **Dilarang** mengakses, memindai, memodifikasi, atau mengganggu sistem/database production, layanan berdampingan pada host operasional, maupun data pengguna/transaksi nyata.
- **Dilarang** melakukan Denial of Service (DoS/DDoS), phishing, social engineering, atau ekstraksi data massal.
- **Dilarang** mengunggah file `.env`, password, token, private key, dump database, atau lampiran transaksi ke laporan publik maupun repository.

---

## Security Controls & Baseline Practices

- **Branch & Tag Protection:** Rulesets aktif untuk `master`, stable release tags (`v*`), dan Golden Baseline tags (`gms-prod-stable-*`).
- **Immutable Releases:** Release dan aset buktinya dikunci secara permanen setelah dipublikasikan.
- **Automated Scanning:** CodeQL static analysis, Dependabot security alerts, Secret Scanning, Push Protection, dependency audit, container vulnerability scan, dan SBOM dijalankan pada pipeline CI/CD.
- **Secure Deployment & Pre-Deployment Gates:** Perubahan produksi hanya dilakukan melalui prosedur terkontrol resmi dengan verifikasi backup, smoke test, serta validasi ownership/permission filesystem pada direktori upload/storage (non-privileged app user, tidak world-writable, `0700`/`0750` direktori, `0600` file baru) untuk memitigasi risiko residual TOCTOU pada `renameSync`.
- **Hardened Containers (Runtime & Migrator):** Baik image `runtime` maupun `migrator` berjalan sebagai non-root `USER node` dan menjalankan binary lokal tanpa akses internet saat migrasi (`node /app/node_modules/prisma/build/index.js`, `node dist/prisma/seed.js`). Penghapusan package manager dilakukan melalui **Docker layer whiteout** pada layer turunan `node:22-alpine` (hilang dari filesystem aktif container, bukan menghapus layer dasar dari image history):
  - Stage `runtime`: menghapus `/usr/local/lib/node_modules/npm`, `/usr/local/bin/npm`, `/usr/local/bin/npx`, dan `/usr/local/bin/corepack` *(belum menghapus `/usr/local/lib/node_modules/corepack`, `/usr/local/bin/yarn*`, `/opt/yarn*`)*.
  - Stage `migrator`: menghapus `/usr/local/lib/node_modules/{npm,corepack}`, `/usr/local/bin/{npm,npx,corepack,yarn,yarnpkg}`, `/opt/yarn*`, dan `/home/node/.npm`.
  - File `.trivyignore.yaml` saat ini bersih (`vulnerabilities: []`) dengan `0` finding `CRITICAL`/`HIGH` terdeteksi oleh Trivy pada 3 application images (`backend`, `migrator`, `frontend`). **Catatan kebijakan CI:** Blocking CI Trivy gate di `.github/workflows/ci.yml` masih menggunakan flag `--ignore-unfixed`, sehingga tidak mengklaim mencakup seluruh kerentanan yang belum memiliki patch; pemeriksaan suplemental tanpa `--ignore-unfixed` dilakukan terpisah pada verifikasi rilis, dan image infrastruktur (PostgreSQL, Nginx) dipantau terpisah.
- **Temporary Scoped Dependency Overrides (Maintenance Backlog):**
  - Backend: `"@nestjs/cli": { "glob": "^14.0.6" }` (karena `@nestjs/cli@11.0.24` mem-pin `glob@13.0.6`).
  - Frontend: `"js-beautify": { "glob": "^14.0.6", "editorconfig": "^4.0.3" }` (efektif mensyaratkan Node.js `>=22` untuk build/test frontend).
  - Evaluasi penghapusan keduanya saat upstream menyediakan versi aman tanpa override.
- **Interpretasi Hasil Pemindaian & Residual Risks:** Status *zero detected vulnerabilities* (Dependabot, CodeQL, Secret Scanning, `npm audit`, Trivy) mencerminkan hasil pemindaian pada basis data advisory dan aturan analisis saat ini — **bukan jaminan absolut** bahwa aplikasi sepenuhnya bebas dari seluruh kerentanan yang belum diketahui (*zero-day*) maupun isu konfigurasi lingkungan operasional. Risiko residual yang tetap memerlukan kontrol operasional meliputi: jendela TOCTOU antara validasi dan `renameSync` (dimitigasi lewat ownership/permission volume host), keterbatasan penyimpanan backup lokal, serta kewajiban uji DR terisolasi dan salinan offsite sebelum deployment production berikutnya.
- **Governance:** Lihat [AGENTS.md](AGENTS.md) dan [Indeks Dokumentasi](docs/README.md) untuk tata kelola pengembangan dan dokumentasi keamanan publik lainnya.
