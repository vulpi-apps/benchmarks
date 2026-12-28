# Vulpi Live Benchmarks (`vulpi v0.15.0`)

Generated directly from [`results/latest.json`](results/latest.json) (`schema_version: 3.0.0`). No hand-edited or fabricated numbers.

## Environment

- **Generated (UTC):** `2026-12-13T00:03:06.265628+00:00`
- **Host / OS:** `colibri` · `Linux 7.3.8-arch1-1` (`x86_64`)
- **CPU / RAM:** `AMD Ryzen 9 5900X 12-Core Processor` (24 cores) · `15878.9 MiB`
- **Display:** `wayland` (`DISPLAY=:1`, `WAYLAND_DISPLAY=wayland-1`)
- **V Toolchain:** `V 0.5.3 4446856` (CI pinned SHA: `60dc7622e6bc12996707172281b0e2dc8ee8445a`)
- **C Compiler:** `gcc (GCC) 16.2.1 20260810`
- **Vulpi Revision:** `v0.15.0` (`4497871`) · **Examples Revision:** `1cd3bc0`
- **Build Flags:** `-no-parallel -cc=gcc -prod -cflags=-fno-lto`

## Binary Sizes (Default vs Stripped)

| Target | Default (KB) | Default (MiB) | Stripped (KB) | Stripped (MiB) | Build Command |
|---|---:|---:|---:|---:|---|
| `vulpi-cli` | 3131.7 (3,131,704 B) | 2.987 | 2841.4 (2,841,360 B) | 2.710 | `v -no-parallel -cc gcc -prod -cflags -fno-lto ./vulpi/cmd/vulpi` |
| `vulpi-headless-minimal` | 3128.3 (3,128,312 B) | 2.983 | 2824.8 (2,824,784 B) | 2.694 | `v -no-parallel -cc gcc -prod -cflags -fno-lto ./vulpi/examples/minimal` |
| `examples-minimal` | 3247.2 (3,247,248 B) | 3.097 | 2935.5 (2,935,536 B) | 2.800 | `v -no-parallel -cc gcc -prod -cflags -fno-lto examples/minimal` |
| `examples-desktop-notes-studio` | 3467.9 (3,467,864 B) | 3.307 | 3137.1 (3,137,072 B) | 2.992 | `v -no-parallel -cc gcc -prod -cflags -fno-lto examples/desktop-notes-studio` |

## Headless Startup & Smoke Latency (ms)

| Target | Cold (ms) | Warm n | Warm min | Warm p50 | Warm p95 | Warm max | Direct Peak RSS (MiB) |
|---|---:|---:|---:|---:|---:|---:|---:|
| `vulpi-cli` | 1.396 | 10 | 0.953 | 0.970 | 1.085 | 1.085 | 16.645 |
| `vulpi-headless-minimal` | 47.404 | 10 | 38.513 | 39.304 | 44.712 | 44.712 | 39.363 |
| `vulpi-examples-minimal-smoke` | 202.941 | 10 | 154.514 | 161.600 | 167.847 | 167.847 | 167.082 |
| `vulpi-examples-studio-smoke` | 157.246 | 10 | 155.306 | 163.138 | 173.176 | 173.176 | 166.324 |

## Live WebKitGTK Process-Tree PSS (`/proc/<pid>/smaps_rollup`)

| App | Tree Processes | Total Peak PSS (MiB) | Total Peak RSS (MiB) | Method | Complete PSS |
|---|---:|---:|---:|---|---|
| `vulpi-examples-minimal-webview` | 3 | 333.925 (341,939 KiB) | 523.672 (536,240 KiB) | `linux_proc_smaps_rollup` | `True` |
| `vulpi-examples-studio-webview` | 3 | 340.631 (348,806 KiB) | 530.906 (543,648 KiB) | `linux_proc_smaps_rollup` | `True` |

### Process Breakdown: `vulpi-examples-minimal-webview`

| PID | PPID | Process (`comm`) | PSS (KiB) | RSS (KiB) | Source |
|---:|---:|---|---:|---:|---|
| 290705 | 290670 | `vulpi-ex-minima` | 170,691 | 253,604 | `smaps_rollup` |
| 290719 | 290705 | `WebKitNetworkPr` | 32,350 | 64,012 | `smaps_rollup` |
| 290720 | 290705 | `WebKitWebProces` | 138,898 | 218,624 | `smaps_rollup` |

### Process Breakdown: `vulpi-examples-studio-webview`

| PID | PPID | Process (`comm`) | PSS (KiB) | RSS (KiB) | Source |
|---:|---:|---|---:|---:|---|
| 290969 | 290935 | `vulpi-ex-studio` | 169,784 | 252,904 | `smaps_rollup` |
| 290982 | 290969 | `WebKitNetworkPr` | 32,462 | 64,180 | `smaps_rollup` |
| 290983 | 290969 | `WebKitWebProces` | 146,560 | 226,564 | `smaps_rollup` |

## IPC Latency & Throughput

### In-Process Dispatch Floor (`ipc-bench`)

| Scenario | Iterations | Elapsed (ms) | Throughput (ops/s) | Per op (ns) |
|---|---:|---:|---:|---:|
| `ipc_router_dispatch` | 50,000 | 7.875 | 6,349,514.4 | 157.5 |
| `runtime_dispatch_command` | 50,000 | 7.613 | 6,567,292.2 | 152.3 |

### End-to-End Live WebKitGTK IPC RTT (`e2e-ipc-bench`)

- **Batches / Total round-trips:** `50` batches × `100` = `5,000` calls (`100` warmup)
- **Throughput:** `9,836.5 ops/s` (`508.313 ms` total)

| Metric | Value (µs) |
|---|---:|
| min | 76.618 |
| p50 (median) | 95.862 |
| p95 | 163.870 |
| p99 | 197.507 |
| max | 197.507 |
| mean | 100.749 |
| stdev | 23.458 |

### Binary IPC (`ipc.BinaryStore` `vulpi://ipc-bin/` vs JSON+Base64)

| Payload | `BinaryStore` mean (µs) | `BinaryStore` (MiB/s) | JSON+Base64 mean (µs) | JSON+Base64 (MiB/s) | Wire Size (`BinaryStore` vs JSON+B64) | Speedup |
|---|---:|---:|---:|---:|---|---:|
| `4KiB` | 1.769 | 2208.23 | 24.415 | 159.99 | 4,096 B vs 5,555 B | **13.80x** |
| `64KiB` | 27.532 | 2270.10 | 254.759 | 245.33 | 65,536 B vs 87,477 B | **9.25x** |
| `1MiB` | 246.733 | 4052.97 | 3940.772 | 253.76 | 1,048,576 B vs 1,398,198 B | **15.97x** |
| `16MiB` | 4213.934 | 3796.93 | 65201.985 | 245.39 | 16,777,216 B vs 22,369,720 B | **15.47x** |

### Disk-Backed `206 Range` Asset Streaming (`1 GiB` Fixture)

| Metric | Measured Value |
|---|---:|
| Fixture size | 1,073,741,824 B (1.0 GiB) |
| Chunks streamed | 256 × 256 KiB (64 MiB across full 1 GiB span) |
| Elapsed / Throughput | 46.552 ms · **1374.80 MiB/s** |
| RSS before -> after | 37,448 KiB -> 65,440 KiB (delta +27,992 KiB) |
| Peak process RSS (`VmHWM`) | 65,456 KiB (63.92 MiB) |

## Competitor Probe Status (Same Host)

| Framework | Status | Reason / Notes |
|---|---|---|
| `vulpi-minimal` | `ok` | measured (headless floor: 2.983 MiB, warm p50 39.304 ms) |
| `electron` | `skipped` | missing toolchain(s): electron; apps/electron/node_modules electron binary not installed |
| `tauri` | `skipped` | missing toolchain(s): cargo, rustc |
| `wails` | `skipped` | missing toolchain(s): go, wails |
| `neutralinojs` | `skipped` | missing toolchain(s): neu |

### Head-to-Head Competitor Benchmarks (Same Host)

- **Schema version:** `3.0.0`
- **Generated (UTC):** `2026-12-28T03:50:04.138Z`
- **OS / Kernel:** `Linux 7.0.0-1020-azure` (`x86_64`) · `Linux 7.0.0-1020-azure (#21~24.04.2-Ubuntu SMP PREEMPT Tue Nov 10 01:36:36 UTC 2026)`
- **CPU / RAM:** `AMD EPYC 9V45 96-Core Processor` (4 cores) · `15983.9 MiB`
- **GitHub Actions Run:** https://github.com/vulpi-apps/benchmarks/actions/runs/52218671178
- **Versions:** Vulpi `v0.25.0-4-gdc9006d` · V `V 0.5.3 d339825` · Rust `rustc 1.101.0 (4fe83d837 2026-12-22)` (Tauri `2.13.1`) · Go `go version go1.24.13 linux/amd64` (Wails `v2.10.1`) · Node `v24.22.3` (Electron `35.7.5`) · Neutralinojs CLI `neu CLI: v11.8.0 (latest)`

| Framework | Status | Clean Build (s) | Incr Rebuild (s) | Stripped Binary | Shippable Dist | Dev Workspace | Live Tree PSS (3s) | Live Tree RSS (3s) | Procs | E2E IPC p50 / p95 (µs) | E2E IPC ops/s |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `Vulpi (examples/minimal)` | `ok` | 14.93 | 13.25 | 1.37 MiB (1,434,712 B) | 1.37 MiB (1,434,712 B) | 2.04 MiB (2,135,522 B) | 289.01 MiB (295,943 KiB) | 455.63 MiB (466,568 KiB) | 3 | 85.6 / 203.8 | 10,248.2 |
| `Tauri v2` | `ok` | 91.74 | 34.51 | 3.41 MiB (3,577,344 B) | 3.41 MiB (3,577,344 B) | 858.20 MiB (899,884,960 B) | 281.10 MiB (287,851 KiB) | 440.61 MiB (451,180 KiB) | 3 | 166.7 / 192.2 | 5,907.4 |
| `Wails v2` | `ok` | 32.11 | 0.57 | 8.12 MiB (8,515,488 B) | 8.12 MiB (8,515,488 B) | 127.13 MiB (133,305,954 B) | 204.04 MiB (208,936 KiB) | 361.69 MiB (370,372 KiB) | 3 | n/a | n/a |
| `Electron` | `ok` | 3.33 | n/a | 187.16 MiB (196,249,160 B) | 274.43 MiB (287,760,375 B) | 279.88 MiB (293,480,539 B) | 259.45 MiB (265,674 KiB) | 563.52 MiB (577,048 KiB) | 6 | 100.0 / 200.0 | 11,947.4 |
| `Neutralinojs` | `ok` | 0.30 | n/a | 2.77 MiB (2,905,904 B) | 21.42 MiB (22,457,879 B) | 42.81 MiB (44,893,432 B) | 275.86 MiB (282,484 KiB) | 438.30 MiB (448,820 KiB) | 3 | n/a | n/a |

### Dev Workspace Disk Usage (After Clean Release Build)

| Framework | Total Dev Workspace | Build Cache / `target/` | `node_modules` | Sources & Assets |
|---|---:|---:|---:|---:|
| `Vulpi (examples/minimal)` | 2.04 MiB (2,135,522 B) | 2.03 MiB (2,131,019 B) | 0.00 MiB (0 B) | 0.00 MiB (4,503 B) |
| `Tauri v2` | 858.20 MiB (899,884,960 B) | 857.80 MiB (899,467,932 B) | 0.00 MiB (0 B) | 0.40 MiB (417,028 B) |
| `Wails v2` | 127.13 MiB (133,305,954 B) | 127.12 MiB (133,296,103 B) | 0.00 MiB (0 B) | 0.01 MiB (9,851 B) |
| `Electron` | 279.88 MiB (293,480,539 B) | 0.00 MiB (0 B) | 279.85 MiB (293,446,656 B) | 0.03 MiB (33,883 B) |
| `Neutralinojs` | 42.81 MiB (44,893,432 B) | 42.78 MiB (44,852,911 B) | 0.00 MiB (0 B) | 0.04 MiB (40,521 B) |

### Methodology Notes

- All frameworks were built and executed sequentially on the exact same host with zero concurrent builds.
- Vulpi measures `examples/minimal` (a live WebKitGTK 4.1 GUI window with typed IPC and capability gating) staged with `v.mod` and built via `vulpi build --profile release` (`-prod -cflags "-Os -ffunction-sections -fdata-sections -fno-lto" -ldflags "-Wl,--gc-sections,--no-export-dynamic,--as-needed"` + `strip --strip-all`), using the production-compiled V compiler (`v -prod self` in CI, matching release-built `rustc`/`go`).
- Tauri v2 uses its official recommended size-optimized release profile (`opt-level = "s"`, `lto = true`, `codegen-units = 1`, `strip = true`, `panic = "abort"`).
- Wails v2 uses `-tags "desktop,production,webkit2_41" -ldflags "-s -w"` + `strip --strip-all` with an empty `GOCACHE` for clean builds and warm `GOCACHE` for incremental rebuilds.
- Electron runs `node_modules/electron/dist/electron --no-sandbox --disable-gpu --disable-dev-shm-usage` directly under Xvfb; `distribution_size_bytes` sums `electron/dist` plus app sources.
- Real dev workspace disk usage (`dev_workspace_bytes` and `dev_breakdown_bytes`) is measured immediately after clean release build (excluding `.git` and symlinks): Vulpi sums `target/`, isolated `VTMP`/`VCACHE`, and `main.v`+`v.mod`; Tauri sums `apps/tauri/target/` and Rust/HTML sources; Wails sums isolated `GOCACHE` + output binary and Go/frontend sources; Electron sums `apps/electron/node_modules/` and JS/HTML sources; Neutralinojs sums `apps/neutralinojs/{bin,dist,.storage,.tmp}/` and app resources.
- Live GUI memory uses `/proc/<pid>/smaps_rollup` PSS/RSS summed across the full descendant process tree after the window remains open and settled for 3 seconds (excluding `Xvfb` itself).
- Any framework whose toolchain, build, or OS shared library dependency is unavailable on the runner is recorded honestly as `skipped` with its exact error.

### Dez Real-App Comparison (`Vulpi` vs `Tauri v2`)

- **Schema version:** `3.0.0`
- **Generated (UTC):** `2026-12-17T00:13:47.792776+00:00`
- **OS / Kernel:** `Linux 7.0.0-1020-azure` (`x86_64`)
- **CPU / RAM:** `AMD EPYC 9V74 80-Core Processor` (4 cores) · `15983.9 MiB`
- **GitHub Actions Run:** https://github.com/vulpi-apps/benchmarks/actions/runs/49938041079
- **Revisions:** Tauri baseline `baseline-tauri-v0.61.0` (`7e9f4a0`) · Vulpi `main` `17dcc17` (`17dcc17`) · Vulpi `v0.19.0`

| Target | Status | Clean Release (s) | Incr Rebuild (s) | Stripped Binary | `.deb` Bundle | Clean Release Workspace | Dev+Release Workspace | Live Tree PSS (3s) | Procs | Startup Visible (ms) | E2E IPC p50 / p95 (µs) | E2E IPC ops/s |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `Dez (Tauri v2 baseline)` | `ok` | 235.25 | 74.69 | 16.74 MiB (17,558,080 B) | 156.79 MiB (164,406,004 B) | 2.53 GiB (2,716,364,035 B) | 7.14 GiB (7,667,610,312 B) | 395.91 MiB (405,407 KiB) | 3 | 641.3 | 1000.0 / 1000.0 | 1,351.4 |
| `Dez (Vulpi)` | `ok` | 59.14 | 47.02 | 6.34 MiB (6,648,984 B) | 67.22 MiB (70,483,674 B) | 500.77 MiB (525,091,099 B) | 522.46 MiB (547,842,683 B) | 392.69 MiB (402,115 KiB) | 3 | 586.2 | 0.0 / 1000.0 | 3,333.3 |

### Dez Disk Usage Breakdown (Clean Release vs Combined Dev+Release)

| Target | Mode | Total Workspace | Backend Target / Build Cache | `node_modules` | Shared Sidecars & Fonts | Sources & `dist/` |
|---|---|---:|---:|---:|---:|---:|
| `Dez (Tauri v2 baseline)` | Clean Release | 2.53 GiB (2,716,364,035 B) | 2.04 GiB (2,192,665,843 B) | 177.69 MiB (186,322,798 B) | 302.53 MiB (317,229,378 B) | 19.21 MiB (20,146,016 B) |
| `Dez (Tauri v2 baseline)` | Dev + Release | 7.14 GiB (7,667,610,312 B) | 6.65 GiB (7,143,912,120 B) | 177.69 MiB (186,322,798 B) | 302.53 MiB (317,229,378 B) | 19.21 MiB (20,146,016 B) |
| `Dez (Vulpi)` | Clean Release | 500.77 MiB (525,091,099 B) | 18.49 MiB (19,391,475 B) | 161.85 MiB (169,710,656 B) | 302.53 MiB (317,229,378 B) | 17.89 MiB (18,759,590 B) |
| `Dez (Vulpi)` | Dev + Release | 522.46 MiB (547,842,683 B) | 40.19 MiB (42,143,059 B) | 161.85 MiB (169,710,656 B) | 302.53 MiB (317,229,378 B) | 17.89 MiB (18,759,590 B) |

### Methodology Notes

- Both Dez targets (`baseline-tauri-v0.61.0` `src-tauri/` vs `main` `src-vulpi/`) were built and measured sequentially on the exact same host.
- Clean release build times exclude prior `npm ci`, `fetch-programs.js`, and `cargo fetch` network downloads; CI builds V in production mode (`v -prod self`) before timing `npx vulpi build --profile release`, and incremental rebuilds touch a single comment line in `src-tauri/src/main.rs` or `src-vulpi/main.v`.
- Clean-release workspace disk usage (`clean_release_dev_workspace_bytes`) is measured immediately after the release build (`npx tauri build --no-bundle` vs `npx vulpi build --profile release`); combined dev+release disk usage (`dev_and_release_workspace_bytes`) is measured after also running the debug/dev build (`npx tauri build --debug --no-bundle` vs `npx vulpi build --profile dev`).
- All disk breakdowns exclude `.git` and symlinks and report shared bundled sidecars/fonts/libs separately from `rust_target_bytes` (`src-tauri/target/`) and `vulpi_build_bytes` (`target/` + isolated `VTMP`/`VCACHE`).
- Live GUI memory uses `/proc/<pid>/smaps_rollup` PSS/RSS across the full descendant process tree after settling 3 seconds under Xvfb with isolated temp `HOME`.
- Dez WebDriver startup (`startup_to_visible_ms`) and E2E IPC RTT (`get_app_dir`, 20 warmup + 200 timed calls) use `tauri-driver` + `WebKitWebDriver` on Tauri and `WebKitWebDriver` + `VULPI_WEBVIEW_AUTOMATION=1` on Vulpi; unavailable or incompatible drivers are marked `skipped`.

## Methodology Notes

- All measurements collected sequentially on a single workstation with zero concurrent V builds or benchmark contention.
- Compilations ran serialized under `flock` + 2 GiB memory limit (`-no-parallel -cc gcc -prod -cflags -fno-lto`); compilation time is excluded from runtime metrics.
- Webview memory uses real Linux `/proc/<pid>/smaps_rollup` PSS summed across the full descendant process tree (app + WebKitWebProcess + WebKitNetworkProcess).
- Binaries importing `vulpi.runtime` dynamically link GTK 3 / WebKitGTK 4.1 (`libwebkit2gtk-4.1.so.0`), which adds dynamic loader / constructor overhead even in `--smoke` runs compared to `vulpi` CLI.
- E2E webview IPC RTT measures live WebKitGTK 4.1 `window.__vulpi__.invoke` -> `vulpi.ipc.Router` -> Promise resolve in 50 batches of 100 sequential calls with V monotonic nanosecond timing (avoiding WebKitGTK's 1 ms `performance.now()` timer clamping).
- Binary IPC compares `ipc.BinaryStore` (`vulpi://ipc-bin/<id>` raw `[]u8`) against JSON+base64 (`BinaryEnvelope`) across 4 KiB, 64 KiB, 1 MiB, and 16 MiB payloads.
- Large asset streaming registers a 1 GiB (1,073,741,824 B) sparse disk fixture via `ProtocolRegistry.register_file_asset` and reads 256 x 256 KiB `206 Partial Content` Range slices across the full 1 GiB span while tracking `/proc/self/status` `VmRSS`/`VmHWM`.
- Unavailable competitor runtimes (`electron`, `tauri`, `wails`, `neutralinojs`) are marked `skipped` with explicit reasons; zero competitor figures are fabricated or imported.
