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

### IPC dispatch benchmark

```bash
# Sibling vulpi checkout expected at ../vulpi (same convention as above;
# override with VULPI_DIR=/path/to/vulpi). Builds ipc-bench/ with the
# workstation V rule (one V at a time, 2 GiB cap, VJOBS=1), then runs it.
./run-ipc-bench.sh
# ITERATIONS=50000 WARMUP=5000 OUTPUT=results/vulpi-ipc.json ./run-ipc-bench.sh
```

`ipc-bench/main.v` measures, in-process and headless, `vulpi.ipc`
`Router.dispatch` and `vulpi.runtime` `App.dispatch_command` to a
registered echo handler (`echo:ping`, checksum-verified every run).
Each scenario warms up (default 5,000 iterations), then times a default
50,000 iterations (minimum accepted: 10,000) with a stopwatch and
writes JSON to `results/vulpi-ipc.json` with iterations,
elapsed time, ops/sec, ns/op, and environment (OS, release, arch,
hostname, `v version` — all read at runtime). It crosses no webview
bridge, process boundary, or serialisation layer, so it is an
in-process dispatch floor, not end-to-end webview IPC latency.
This discipline is at most unit-tested maturity (level 4); no higher
maturity is claimed.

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
   real window/webview startup, rendering, end-to-end webview IPC
   latency (the IPC benchmark above is in-process dispatch only),
   idle CPU, disk/network I/O, or installer size. The binaries
   measured are default `v` builds (not stripped, no size flags
   recorded beyond the build commands above).

## Results

| File | Target | Host |
|---|---|---|
| `results/vulpi-minimal.json` | Vulpi `examples/minimal`, headless (built to `/tmp/vulpi-minimal-bench`) | See `host` block in the JSON |
| `results/vulpi-ipc.json` | Vulpi IPC in-process dispatch (`ipc-bench/`), headless | See `environment` block in the JSON |

Single-machine IPC baseline (one run on the recorded host; re-run
before quoting):

| Scenario | Iterations | Elapsed | Throughput | Per op |
|---|---:|---:|---:|---:|
| `ipc_router_dispatch` | 50,000 | 6.938 ms | 7,206,812.5 ops/s | 138.8 ns/op |
| `runtime_dispatch_command` | 50,000 | 7.032 ms | 7,109,880.5 ops/s | 140.6 ns/op |

Regenerate by re-running the Quick start commands; do not edit
result JSON by hand.

## Layout

```text
bench.py          # stdlib-only harness (startup/size/RSS)
ipc-bench/        # V program: in-process IPC dispatch benchmark
run-ipc-bench.sh  # build + run ipc-bench, write results/vulpi-ipc.json
results/          # recorded result JSON (one file per target/host run)
```
