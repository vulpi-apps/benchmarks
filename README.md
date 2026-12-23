# Vulpi benchmarks

Reproducible measurements for Vulpi and equivalent minimal competitor apps,
emitted as strict schema v3.0.0 JSON and Markdown summaries.
No competitor figures live here unless produced on a recorded host with
their source and build recorded; missing toolchains or displays are always
reported explicitly as `skipped`.

## Quick start

```bash
# Measure a compiled binary (cold + warm startup, artifact size, process-tree PSS/RSS)
v run bench.vsh /path/to/binary --runs 10 --cold-runs 1 --warmup 1 \
  --label vulpi-minimal --output results/vulpi-minimal.json --md-out results/vulpi-minimal.md
```

### Same-host competitor comparison (`run_competitors.vsh` & `run_head_to_head.vsh`)

```bash
# Probe available toolchains and display server without running builds
v run run_competitors.vsh --probe-only --json-out /tmp/comp.json --md-out /tmp/comp.md

# Build and benchmark all installed frameworks on the current machine
v run run_competitors.vsh --build --runs 10 --json-out results/competitors.json --md-out results/competitors.md

# Full head-to-head comparison (Vulpi, Tauri v2, Wails v2, Electron, Neutralinojs)
v run run_head_to_head.vsh --vulpi-dir ../vulpi --examples-dir ../examples \
  --json-out results/head_to_head.json --md-out results/head_to_head.md
```

See [`apps/README.md`](apps/README.md) for the equivalent-app specs
(`vulpi-minimal`, `electron`, `tauri`, `wails`, `neutralinojs`).

### Dez real-app comparison (`bench_dez.vsh`)

```bash
# Compare Dez on Tauri v2 baseline vs Vulpi on the same host
v run bench_dez.vsh --tauri-dir ../dez-tauri --vulpi-dez-dir ../dez-vulpi --vulpi-dir ../vulpi \
  --json-out results/dez_comparison.json --md-out results/dez_comparison.md
```

### GUI benchmark mode (`gui_bench.vsh`)

`bench.vsh` measures spawn-to-exit, which cannot time an app that keeps running.
`gui_bench.vsh` targets windowed apps (the examples in `apps/` and the competitor
examples) and records, per target:

| Metric | How |
|---|---|
| Time to window mapped | spawn until `xdotool search --onlyvisible --pid` finds a window of the process tree |
| Time to content stable | ImageMagick `import` frame hashes polled until one hash is unchanged for `--stable-ms`; reports when the final content first appeared |
| Idle CPU | process-tree `utime+stime` from `/proc` sampled over `--idle-seconds` (30-60 s recommended), percent of one core |
| PSS/RSS over time | `benchlib.collect_linux_process_tree` sampled during the idle window; median, p95, peak and the raw series |
| Cold vs warm | cold: fresh profile dir plus `posix_fadvise(DONTNEED)` on the binary and its `ldd` libraries; warm: reused profile after an unmeasured priming launch |
| Statistics | `benchlib.summarize_latencies` (median, p95 via `benchlib.percentile`, raw samples) |
| IPC round trip | optional `--ipc-cmd` that prints `ipc_rtt_us=<float>` lines for each page -> native -> page round trip |

```bash
xvfb-run -a v run gui_bench.vsh /path/to/app --runs 10 --cold-runs 3 \
  --idle-seconds 30 --label my-app --output results/my-app-gui.json
```

Requires `xdotool` and ImageMagick `import` for X11 (`--display-server x11`).
Wayland (`--display-server wayland`) uses `benchlib.WaylandProbe`
(`swaymsg`/`hyprctl`/`wayland-info`/`weston-info`/`wlr-randr` + `grim` or
`weston-screenshooter`). Whenever a display, socket, or capture tool is missing,
the report cleanly records `status: "skipped"` with an explicit `skip_reason`.

Caveats (also stored in each report under `caveats`):

- Software rendering under Xvfb: no GPU compositing, not representative of a hardware-accelerated desktop.
- Shared system WebKit libraries are charged fully in PSS when only one process maps them, so system-webview vs bundled-engine PSS is not like for like.
- Cache eviction via `posix_fadvise(DONTNEED)` is not a full cache drop (no `drop_caches`; dentries, inodes and other mappings stay cached).
- Small samples: with n < 20, p95 is close to the maximum; keep raw samples.
- Content stability is quantised to the poll interval and includes capture overhead.

### Mobile benchmarks (`run_mobile_benchmarks.vsh` & `scripts/merge_mobile_results.vsh`)

Equivalent minimal mobile apps under [`apps/mobile/`](apps/mobile/README.md) compare
**Vulpi**, **Tauri v2**, **Capacitor**, **React Native**, and **Flutter** sequentially on
single-SKU GitHub Actions runners (`ubuntu-24.04` for Android; `macos-26` for iOS Simulator / `.ipa`):

```bash
# Probe available mobile toolchains without building
v run run_mobile_benchmarks.vsh --platform android --probe-only --output /tmp/mobile-android.json

# Run Android suite (requires Android SDK/NDK, JDK 21, Rust, Node, Flutter)
v run run_mobile_benchmarks.vsh --platform android --vulpi-dir ../vulpi \
  --output results/mobile_android.json --md-out results/mobile_android.md

# Run iOS suite on macOS (requires Xcode, xcrun simctl, CocoaPods, Rust, Node, Flutter)
v run run_mobile_benchmarks.vsh --platform ios --vulpi-dir ../vulpi \
  --output results/mobile_ios.json --md-out results/mobile_ios.md

# Merge Android + iOS reports into Schema 3.0.0 results/mobile_head_to_head.json
v run scripts/merge_mobile_results.vsh \
  --android results/mobile_android.json \
  --ios results/mobile_ios.json \
  --output results/mobile_head_to_head.json \
  --md-out results/mobile_head_to_head.md
```

Mobile methodology invariants:

- **Per-platform separation:** `platforms.android` (`ubuntu-24.04`) and `platforms.ios` (`macos-26`) are never averaged across OSes.
- **Disk hygiene:** `dev_workspace_bytes` (breakdown: `target_or_build_cache`, `node_modules`, `pods_or_dart_tool`, `sources_and_assets`) is recorded immediately after each framework's build, and intermediate caches (`target/`, `.gradle/`, `DerivedData/`, `.dart_tool/`, `Pods/`, `node_modules/`) are purged before building the next framework (`disk_purged_bytes`).
- **Best-effort runtime probes:** Cold launch (`adb shell am start -W` / `xcrun simctl launch`) and memory (`dumpsys meminfo` / `ps` + `footprint`) are measured when an emulator/simulator is available, or cleanly marked `runtime_status: "skipped"` with an explicit `runtime_skip_reason` (zero fabricated numbers).

### IPC & Binary Streaming Benchmarks

```bash
# Sibling vulpi checkout expected at ../vulpi (override with VULPI_DIR=/path/to/vulpi).
v run run_ipc_bench.vsh
# ITERATIONS=50000 WARMUP=5000 OUTPUT=results/vulpi-ipc.json v run run_ipc_bench.vsh

# Live WebKitGTK E2E IPC RTT benchmark (requires X11/Wayland/Xvfb)
xvfb-run -a v run run_e2e_ipc_bench.vsh

# BinaryStore vs JSON+base64 & 1 GiB 206 Range streaming benchmark
v run run_binary_ipc_bench.vsh
```

`ipc-bench/main.v` measures, in-process and headless, `vulpi.ipc`
`Router.dispatch` and `vulpi.runtime` `App.dispatch_command` to a
registered echo handler (`echo:ping`, checksum-verified every run).
It crosses no webview bridge, process boundary, or serialisation layer,
so it is an in-process dispatch floor, not end-to-end webview IPC latency.

## Schema v3.0.0 & Metrics

All benchmark scripts and `benchlib` modules are written in pure V (`v` + `.vsh`)
and emit `schema_version: "3.0.0"` JSON plus Markdown reports:

| Metric | How |
|---|---|
| Startup (Cold & Warm) | Separate `startup_cold` and `startup_warm` spawn-to-exit wall-time distributions (`n`, `min_ms`, `p50_ms`/`median_ms`, `p95_ms`, `max_ms`, `mean_ms`, `stdev_ms`, raw `samples_ms`) |
| Binary & Bundle Size | Exact bytes, MiB, and SHA-256 of the binary plus optional `--installer` / bundle directories |
| Process-Tree PSS / RSS | Linux walks `/proc/<pid>` descendants (root + WebKit/GPU helpers) reading `/proc/<pid>/smaps_rollup` (`Pss:`/`Rss:`) with fallback to `/proc/<pid>/status` (`VmRSS:`); macOS uses `ps` + `footprint`; Windows uses `Win32_Process` `WorkingSetSize`; fast-exiting headless binaries also record `/usr/bin/time -v` or `wait4` `ru_maxrss` |
| Environment | UTC timestamp, hostname, OS, kernel, arch, CPU model/count, total RAM, V toolchain version, display server (`WAYLAND_DISPLAY`/`DISPLAY`/Cocoa/Win32), probed toolchains, build flags, sample sizes |

## Methodology

1. **Equivalent apps only.** Compare only apps doing equivalent work: same `800x600` window, minimal HTML payload, and `ping -> pong` IPC contract. Vulpi's headless `examples/minimal` is labeled `headless_floor`, not a GUI webview result.
2. **Process-tree PSS for real GUI apps.** Never hide WebKitWebProcess, WebKitNetworkProcess, or GPU/renderer helpers; sum `/proc/<pid>/smaps_rollup` `Pss:` across the full descendant tree (or report explicit `VmRSS` fallback when restricted).
3. **Per-OS results, never merged.** Linux/WebKitGTK, macOS/WKWebView, and Windows/WebView2 differ in system-webview accounting and are never averaged across OSes.
4. **No fabricated numbers.** Missing toolchains, dependencies, or displays produce `status: "skipped"` with an explicit `skip_reason`.
5. **Same host, raw samples preserved.** Keep raw `samples_ms` and environment metadata in every JSON output.
6. **Production compiler parity in CI.** Head-to-head and Dez CI workflows rebuild the V compiler with `v -prod self` after `Setup V` so V runs as a release-optimized compiler alongside `rustc` and `go` using all available runner vCPUs.

## Running Unit Tests & Checks

```bash
v fmt -verify .
v vet .
v test .
v run generate_report.vsh --check
```

## Results

See [`BENCHMARKS.md`](BENCHMARKS.md) for the live `vulpi v0.15.0` summary tables
generated directly from [`results/latest.json`](results/latest.json).

| File | Target | Host |
|---|---|---|
| `results/latest.json` | Consolidated `vulpi v0.15.0` schema v3.0.0 live suite (binary sizes, startup, live WebKitGTK PSS, in-process & E2E IPC RTT, `BinaryStore` vs JSON+base64, 1 GiB `206 Range` streaming, competitor probes) | See `environment` block in the JSON |
| `results/vulpi-minimal.json` | Vulpi `examples/minimal`, headless floor | See `host` / `environment` block in the JSON |
| `results/vulpi-ipc.json` | Vulpi IPC in-process dispatch (`ipc-bench/`), headless | See `environment` block in the JSON |

## Layout

```text
v.mod                         # V module manifest for benchlib and .vsh scripts
benchlib/                     # pure-V shared benchmark library (stats, proc, env, gui, head_to_head, dez, mobile, report)
bench.vsh                     # startup, size, process-tree PSS/RSS, schema v3 harness
gui_bench.vsh                 # long-lived GUI benchmark (window mapped, content stable, idle CPU/PSS)
run_competitors.vsh           # same-host competitor harness & toolchain/display probe
run_head_to_head.vsh          # sequential head-to-head competitor benchmark runner
bench_dez.vsh                 # sequential Dez comparison (Tauri v2 vs Vulpi)
run_mobile_benchmarks.vsh     # Android & iOS mobile competitor benchmark runner
generate_report.vsh           # assemble results/latest.json and render BENCHMARKS.md
scripts/merge_mobile_results.vsh # merge Android + iOS reports into mobile_head_to_head.json
apps/                         # minimal equivalent-app specs (vulpi-minimal, electron, tauri, wails, neutralinojs, mobile)
ipc-bench/                    # V program: in-process IPC dispatch benchmark
e2e-ipc-bench/                # V program: live OS webview E2E IPC RTT benchmark
binary-ipc-bench/             # V program: BinaryStore vs JSON+base64 & 1 GiB 206 Range streaming
run_ipc_bench.vsh             # build + run ipc-bench, write results/vulpi-ipc.json
run_e2e_ipc_bench.vsh         # build + run e2e-ipc-bench on a live display
run_binary_ipc_bench.vsh      # build + run binary-ipc-bench
tests/                        # V unit test suite (*_test.v) for benchlib, workflows, and results/latest.json
results/                      # recorded result JSON (one file per target/host run)
BENCHMARKS.md                 # generated summary tables from results/latest.json
```
