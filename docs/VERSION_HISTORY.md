# Version History — Gate Management System (GMS)

Dokumen ini memetakan evolusi arsitektur dan milestone utama GMS dari initial commit hingga rilis stabil saat ini (**`v6.0.0`**).

> **Penting:** Seluruh tag berakhiran `-historical` adalah **Historical Archive** yang dibuat secara retroaktif pada **24 Desember 2026**. Jangan gunakan tag historis untuk deployment production.

---

## Diagram Evolusi Versi (Linear Ancestry Verified)

```mermaid
flowchart LR
    INIT["Initial Commit<br/>940e1cda<br/>2026-05-05"] --> V1["v1.0.0-historical<br/>3b38a2bf (PR #8)<br/>2026-08-18 · 18 mig"]
    V1 -->|"+73 commits"| V2["v2.0.0-historical<br/>3a8ebb07 (PR #20)<br/>2026-08-21 · 19 mig"]
    V2 -->|"+26 commits"| V3["v3.0.0-historical<br/>8050dc63 (PR #25)<br/>2026-08-28 · 20 mig"]
    V3 -->|"+238 commits"| V4["v4.0.0-historical<br/>0b118ec3 (PR #27)<br/>2026-11-24 · 30 mig"]
    V4 -->|"+37 commits"| V5["v5.0.0-historical<br/>ff6c4782 (PR #39)<br/>2026-12-22 · 30 mig"]
    V5 -->|"+4 commits"| V6["v6.0.0 (STABLE)<br/>fec2b2f2 (PR #40)<br/>2026-12-23 · 30 mig"]

    V4 -.-> LEG["v.1.11.26 (legacy tag)<br/>4d711d70<br/>2026-11-30"]
```

---

## Ringkasan Milestone & Bukti

- **Initial Commit:** `940e1cda59e885cc38046811f51e1afb91642d75` (`2026-05-05 13:14:26 +0700`) — registrasi kendaraan & normalisasi plat nomor.
- **Ancestry:** 100% linear dari `v1.0.0-historical` → `v2.0.0-historical` → `v3.0.0-historical` → `v4.0.0-historical` → `v5.0.0-historical` → `v6.0.0`.
- **Detail lengkap:** lihat [HISTORICAL_RELEASE_MATRIX.md](HISTORICAL_RELEASE_MATRIX.md) dan [../CHANGELOG.md](../CHANGELOG.md).
- **Status Production Terbukti:**
  - `v3.0.0-historical` (`8050dc63`): terdokumentasi sebagai **baseline production historis**.
  - `v6.0.0` / `gms-prod-stable-20261223` (`fec2b2f2`): **current production stable** (accepted 23 Desember 2026).
  - Milestone lain (`v1`, `v2`, `v4`, `v5`): ditandai sebagai **Historical Archive** tanpa klaim production acceptance baru.
