# Vulpi benchmarks

Reproducible measurements for Vulpi, starting with the headless
`examples/minimal` app from the
[vulpi core repo](https://github.com/vulpi-apps/vulpi).
This repo contains a harness and recorded results — nothing else.
No competitor figures live here until they are measured here.

## Quick start

```bash
# Build the binary under test first (follow the core repo's V rule:
# pgrep -a -x v, one V at a time, 2 GiB cap, VJOBS=1)
pgrep -a -x v
systemd-run --user --scope -p MemoryMax=2G -p MemorySwapMax=0 \
  env VJOBS=1 v -o /tmp/vulpi-minimal-bench \
  ../vulpi/examples/minimal/

python3 bench.py /tmp/vulpi-minimal-bench --runs 10 \
  --label vulpi-minimal --output results/vulpi-minimal.json
```

`bench.py` is Python 3 stdlib only. It reports:

| Metric | How |
|---|---|
| Startup | Wall time from `Popen` spawn to exit, N runs (default 10), median and p95 (nearest-rank), plus min/max/mean/stdev and every sample |
| Binary size | Bytes (and MiB) and SHA-256 of the exact binary measured |
| Peak RSS | `/usr/bin/time -v` "Maximum resident set size" if `/usr/bin/time` exists, else `os.wait4` `ru_maxrss`; 3 runs, peak and median |
| Metadata | UTC timestamp, host, OS/kernel, CPU count, Python, V toolchain (`v version` if on PATH), GNU-time presence |

## Methodology

In the spirit of Wolinski-style framework comparisons (equivalent
apps measured the same way on the same machine), with the failure
modes of such comparisons stated up front:

1. **Equivalent apps only.** Compare only apps that do the same
   work: same window, same content, same lifecycle. Today that is
   only Vulpi's headless minimal example, which prints its lifecycle
   and exits. It opens no window and loads no real webview, so its
   numbers are a floor for startup/size/RSS — not a GUI app result.
   A comparison entry is admissible only when its source, build
   command, and feature set are recorded beside its result JSON.
2. **Process-tree PSS for real GUI apps.** A desktop app is a tree:
   main process plus webview/renderer/GPU children. RSS of the main
   process alone understates it and double-counts shared pages.
   When a non-headless target is measured, report summed PSS from
   `/proc/<pid>/smaps_rollup` (`Pss:`) over the whole tree at a
   defined moment (window shown, content loaded), sampled until the
   tree exits or a stated timeout. `bench.py` does not do this yet;
   its RSS is main-process only and says so in every result.
3. **Per-OS results, never merged.** Linux/WebKitGTK, macOS/WKWebView,
   and Windows/WebView2 differ in system-webview cost and accounting
   (e.g. `ru_maxrss` units differ on macOS). Results are filed per
   OS/machine in `results/` and never averaged across OSes.
4. **No fabricated competitor numbers.** No Tauri, Electron, Flutter,
   or other competitor figure is quoted, tabled, or charted here
   unless it was produced on the recorded host by an equivalent app
   (rule 1) with its source and build recorded. External published
   numbers, if ever cited, must be labelled as external, with source
   and date, and kept out of measured tables.
5. **Same host, same session, raw samples kept.** Record host and
   toolchain metadata (bench.py does), keep every sample (not just
   aggregates), use median/p95 rather than a single best run, and
   re-run all entries in a comparison on the same machine before
   publishing any side-by-side claim.
6. **State what was not measured.** Current results do not cover:
   real window/webview startup, rendering, IPC latency, idle CPU,
   disk/network I/O, or installer size. The binary measured is a
   default `v` build (not stripped, no size flags recorded beyond
   the build command above).

## Results

| File | Target | Host |
|---|---|---|
| `results/vulpi-minimal.json` | Vulpi `examples/minimal`, headless (built to `/tmp/vulpi-minimal-bench`) | See `host` block in the JSON |

Regenerate by re-running the Quick start commands; do not edit
result JSON by hand.

## Layout

```text
bench.py    # stdlib-only harness
results/    # recorded result JSON (one file per target/host run)
```
