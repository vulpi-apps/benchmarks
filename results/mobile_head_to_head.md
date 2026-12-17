# Mobile Head-to-Head Benchmarks (Android & iOS)

- **Schema version:** `3.0.0`
- **Generated (UTC):** `2026-12-17T00:57:09.669530+00:00`
- **Run URL:** https://github.com/vulpi-apps/benchmarks/actions/runs/49936990926

## Android (`ubuntu-24.04`)

- **GitHub Actions Run:** https://github.com/vulpi-apps/benchmarks/actions/runs/49936990926

| Framework | Status | Clean Build (s) | Incr Rebuild (s) | Artifact Size | Dev Workspace | Cold Launch p50 (ms) | Memory | Notes |
|---|---|---:|---:|---:|---:|---:|---:|---|
| `Vulpi` | `ok` | 39.46 | 14.05 | 0.61 MiB (643,586 B) | 7.65 MiB (8,020,548 B) | n/a | n/a | no booted Android emulator and /dev/kvm unavailable for headless AVD acceleration |
| `Tauri v2` | `ok` | 283.64 | 18.26 | 5.46 MiB (5,729,632 B) | 2388.12 MiB (2,504,124,147 B) | n/a | n/a | no booted Android emulator and /dev/kvm unavailable for headless AVD acceleration |
| `Capacitor` | `ok` | 92.17 | 17.05 | 2.96 MiB (3,107,517 B) | 1008.65 MiB (1,057,646,467 B) | n/a | n/a | no booted Android emulator and /dev/kvm unavailable for headless AVD acceleration |
| `React Native` | `ok` | 249.10 | 27.97 | 51.57 MiB (54,073,223 B) | 4089.38 MiB (4,288,029,569 B) | n/a | n/a | no booted Android emulator and /dev/kvm unavailable for headless AVD acceleration |
| `Flutter` | `ok` | 145.66 | 10.79 | 12.97 MiB (13,596,809 B) | 2266.90 MiB (2,377,018,145 B) | n/a | n/a | no booted Android emulator and /dev/kvm unavailable for headless AVD acceleration |

## iOS (`macos-26`)

- **GitHub Actions Run:** https://github.com/vulpi-apps/benchmarks/actions/runs/49936998748

| Framework | Status | Clean Build (s) | Incr Rebuild (s) | Artifact Size | Dev Workspace | Cold Launch p50 (ms) | Memory | Notes |
|---|---|---:|---:|---:|---:|---:|---:|---|
| `Vulpi` | `ok` | 19.50 | 11.85 | 1.29 MiB (1,352,552 B) | 7.78 MiB (8,156,128 B) | 6893.4 | 17.0 MiB | ok |
| `Tauri v2` | `skipped` | n/a | n/a | n/a | n/a | n/a | n/a | tauri mobile build failed: Intermediates.noindex/vulpi-mobile-bench-tauri.build/debug-iphonesimulator/vulpi-mobile-bench-tauri_iOS.build/Script-306D1AA5B874265C38932304.sh (in target 'vulpi-mobile-bench-tauri_iOS' from project 'vulpi-mobile-bench-tauri')
	Building project vulpi-mobile-bench-tauri with scheme vulpi-mobile-bench-tauri_iOS and configuration Release
(2 failures) |
| `Capacitor` | `ok` | 70.09 | 3.30 | 3.59 MiB (3,763,895 B) | 370.32 MiB (388,309,572 B) | 26861.1 | 26.0 MiB | ok |
| `React Native` | `ok` | 128.98 | 23.62 | 26.94 MiB (28,249,918 B) | 1105.76 MiB (1,159,469,279 B) | 1721.3 | 17.0 MiB | ok |
| `Flutter` | `ok` | 93.68 | 29.13 | 12.17 MiB (12,765,502 B) | 192.26 MiB (201,599,568 B) | n/a | n/a | Flutter release --no-codesign targets iphoneos (Flutter CLI disallows --release for simulators) |

## Methodology Notes

- All android mobile frameworks were built sequentially on the exact same runner host.
- Each framework's `dev_workspace_bytes` was measured immediately after clean release build before purging intermediate caches (`target/`, `.gradle/`, `DerivedData/`, `.dart_tool/`, `Pods/`, `node_modules/`) to preserve CI runner disk.
- Missing toolchains, unsupported host OS targets, or unavailable Android emulators / iOS Simulators are recorded honestly as `skipped` with explicit `skip_reason`; zero numbers are fabricated.
- All ios mobile frameworks were built sequentially on the exact same runner host.
