# Vulpi Live Benchmarks (`vulpi v0.14.0`)

Generated directly from [`results/latest.json`](results/latest.json) (`schema_version: 3.0.0`). No hand-edited or fabricated numbers.

## Environment

- **Generated (UTC):** `2026-12-12T17:39:24.674645+00:00`
- **Host / OS:** `colibri` · `Linux 7.3.8-arch1-1` (`x86_64`)
- **CPU / RAM:** `AMD Ryzen 9 5900X 12-Core Processor` (24 cores) · `15878.9 MiB`
- **Display:** `wayland` (`DISPLAY=:1`, `WAYLAND_DISPLAY=wayland-1`)
- **V Toolchain:** `V 0.5.3 4446856` (CI pinned SHA: `60dc7622e6bc12996707172281b0e2dc8ee8445a`)
- **C Compiler:** `gcc (GCC) 16.2.1 20260810`
- **Vulpi Revision:** `v0.14.0` (`c14c662`) · **Examples Revision:** `0b1ea5a`
- **Build Flags:** `-no-parallel -cc=gcc -prod -cflags=-fno-lto`

## Binary Sizes (Default vs Stripped)

| Target | Default (KB) | Default (MiB) | Stripped (KB) | Stripped (MiB) | Build Command |
|---|---:|---:|---:|---:|---|
| `vulpi-cli` | 3093.4 (3,093,392 B) | 2.950 | 2804.5 (2,804,496 B) | 2.675 | `v -no-parallel -cc gcc -prod -cflags -fno-lto ./vulpi/cmd/vulpi` |
| `vulpi-headless-minimal` | 1047.2 (1,047,208 B) | 0.999 | 936.4 (936,424 B) | 0.893 | `v -no-parallel -cc gcc -prod -cflags -fno-lto ./vulpi/examples/minimal` |
| `examples-minimal` | 1167.3 (1,167,328 B) | 1.113 | 1047.2 (1,047,208 B) | 0.999 | `v -no-parallel -cc gcc -prod -cflags -fno-lto examples/minimal` |
| `examples-desktop-notes-studio` | 1441.4 (1,441,392 B) | 1.375 | 1298.0 (1,298,024 B) | 1.238 | `v -no-parallel -cc gcc -prod -cflags -fno-lto examples/desktop-notes-studio` |

## Headless Startup & Smoke Latency (ms)

| Target | Cold (ms) | Warm n | Warm min | Warm p50 | Warm p95 | Warm max | Direct Peak RSS (MiB) |
|---|---:|---:|---:|---:|---:|---:|---:|
| `vulpi-cli` | 1.426 | 10 | 0.996 | 1.061 | 1.391 | 1.391 | 16.863 |
| `vulpi-headless-minimal` | 209.072 | 10 | 39.822 | 43.060 | 46.490 | 46.490 | 33.977 |
| `vulpi-examples-minimal-smoke` | 535.646 | 10 | 158.147 | 167.848 | 180.310 | 180.310 | 136.176 |
| `vulpi-examples-studio-smoke` | 170.332 | 10 | 152.437 | 170.054 | 184.980 | 184.980 | 134.980 |

## Live WebKitGTK Process-Tree PSS (`/proc/<pid>/smaps_rollup`)

| App | Tree Processes | Total Peak PSS (MiB) | Total Peak RSS (MiB) | Method | Complete PSS |
|---|---:|---:|---:|---|---|
| `vulpi-examples-minimal-webview` | 3 | 336.497 (344,573 KiB) | 493.375 (505,216 KiB) | `linux_proc_smaps_rollup` | `True` |
| `vulpi-examples-studio-webview` | 3 | 346.699 (355,020 KiB) | 500.973 (512,996 KiB) | `linux_proc_smaps_rollup` | `True` |

### Process Breakdown: `vulpi-examples-minimal-webview`

| PID | PPID | Process (`comm`) | PSS (KiB) | RSS (KiB) | Source |
|---:|---:|---|---:|---:|---|
| 1290176 | 1290142 | `vulpi-ex-minima` | 148,441 | 215,812 | `smaps_rollup` |
| 1290188 | 1290176 | `WebKitNetworkPr` | 22,050 | 47,900 | `smaps_rollup` |
| 1290194 | 1290176 | `WebKitWebProces` | 174,082 | 241,504 | `smaps_rollup` |

### Process Breakdown: `vulpi-examples-studio-webview`

| PID | PPID | Process (`comm`) | PSS (KiB) | RSS (KiB) | Source |
|---:|---:|---|---:|---:|---|
| 1290872 | 1290837 | `vulpi-ex-studio` | 149,822 | 217,192 | `smaps_rollup` |
| 1290886 | 1290872 | `WebKitNetworkPr` | 22,139 | 46,312 | `smaps_rollup` |
| 1290887 | 1290872 | `WebKitWebProces` | 183,059 | 249,492 | `smaps_rollup` |

## IPC Latency & Throughput

### In-Process Dispatch Floor (`ipc-bench`)

| Scenario | Iterations | Elapsed (ms) | Throughput (ops/s) | Per op (ns) |
|---|---:|---:|---:|---:|
| `ipc_router_dispatch` | 50,000 | 14.188 | 3,524,048.5 | 283.8 |
| `runtime_dispatch_command` | 50,000 | 7.918 | 6,314,877.5 | 158.4 |

### End-to-End Live WebKitGTK IPC RTT (`e2e-ipc-bench`)

- **Batches / Total round-trips:** `50` batches × `100` = `5,000` calls (`100` warmup)
- **Throughput:** `9,910.6 ops/s` (`504.512 ms` total)

| Metric | Value (µs) |
|---|---:|
| min | 75.323 |
| p50 (median) | 94.765 |
| p95 | 173.320 |
| p99 | 177.837 |
| max | 177.837 |
| mean | 99.994 |
| stdev | 22.745 |

## Competitor Probe Status (Same Host)

| Framework | Status | Reason / Notes |
|---|---|---|
| `vulpi-minimal` | `ok` | measured (headless floor: 0.999 MiB, warm p50 43.060 ms) |
| `electron` | `skipped` | missing toolchain(s): electron; apps/electron/node_modules electron binary not installed |
| `tauri` | `skipped` | missing toolchain(s): cargo, rustc |
| `wails` | `skipped` | missing toolchain(s): go, wails |
| `neutralinojs` | `skipped` | missing toolchain(s): neu |

## Methodology Notes

- All measurements collected sequentially on a single workstation with zero concurrent V builds or benchmark contention.
- Compilations ran serialized under `flock` + 2 GiB memory limit (`-no-parallel -cc gcc -prod -cflags -fno-lto`); compilation time is excluded from runtime metrics.
- Webview memory uses real Linux `/proc/<pid>/smaps_rollup` PSS summed across the full descendant process tree (app + WebKitWebProcess + WebKitNetworkProcess).
- Binaries importing `vulpi.runtime` dynamically link GTK 3 / WebKitGTK 4.1 (`libwebkit2gtk-4.1.so.0`), which adds ~43-170 ms dynamic loader / constructor overhead even in `--smoke` runs compared to `vulpi` CLI (~1.06 ms).
- E2E webview IPC RTT measures live WebKitGTK 4.1 `window.__vulpi__.invoke` -> `vulpi.ipc.Router` -> Promise resolve in 50 batches of 100 sequential calls with V monotonic nanosecond timing (avoiding WebKitGTK's 1 ms `performance.now()` timer clamping).
- Unavailable competitor runtimes (`electron`, `tauri`, `wails`, `neutralinojs`) are marked `skipped` with explicit reasons; zero competitor figures are fabricated or imported.
