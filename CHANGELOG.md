# Changelog

## 0.1.1 (2026-12-16)

- Fix: the 0.1.0 release exe was built for the CI runner's CPU and stopped with an illegal instruction on other machines. Builds now default to baseline x86-64 Windows.

## 0.1.0 (2026-12-16)

First release.

- **Window** (dvui on Direct3D 11, WARP by default), in the EXEPERT dark theme.
  - Watch an app by name, by PID or by picking a window.
  - Process tree with WebView2, CEF, Bun, Node and ConPTY helpers labelled; same-kind helpers fold into one row.
  - Per process:
    - CPU %;
    - private working set, working set and commit;
    - threads and handles;
    - page faults/s and I/O bytes/s;
    - wake-ups/s;
    - GPU dedicated and shared memory, and GPU engine %.
  - Sparklines for the tree's totals.
  - System panel: commit charge, page file, free space per fixed drive.
  - Top 10 processes by private memory.
  - Explorer leak watch in MB/min, flagged above 5 MB/min.
  - Follows an `EXEPERT_FRAME_TRACE` log.
  - The monitor's own row and budgets.
  - Export JSON.
- **Command line:**
  - `once` (table or `--json`);
  - `record --seconds N --out report.json`, a time series plus p50/p95/max per metric;
  - `threads --pid N`, wake-ups per thread with start module and name.
- JSON Schemas for the report and the snapshot.
- Rune inspector pipe: stub.
