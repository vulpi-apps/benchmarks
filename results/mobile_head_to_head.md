# Mobile Head-to-Head Benchmarks (Android & iOS)

- **Schema version:** `3.0.0`
- **Generated (UTC):** `2026-12-16T19:20:39.145401+00:00`
- **Run URL:** https://github.com/vulpi-apps/benchmarks/actions/runs/49847379769

## Android (`ubuntu-24.04`)

- **GitHub Actions Run:** https://github.com/vulpi-apps/benchmarks/actions/runs/49847379769

| Framework | Status | Clean Build (s) | Incr Rebuild (s) | Artifact Size | Dev Workspace | Cold Launch p50 (ms) | Memory | Notes |
|---|---|---:|---:|---:|---:|---:|---:|---|
| `Vulpi` | `ok` | 23.06 | 10.28 | 0.59 MiB (614,914 B) | 7.33 MiB (7,685,854 B) | n/a | n/a | no booted Android emulator and /dev/kvm unavailable for headless AVD acceleration |
| `Tauri v2` | `ok` | 236.15 | 15.04 | 5.46 MiB (5,729,632 B) | 2388.05 MiB (2,504,056,674 B) | n/a | n/a | no booted Android emulator and /dev/kvm unavailable for headless AVD acceleration |
| `Capacitor` | `ok` | 75.12 | 13.39 | 2.96 MiB (3,107,517 B) | 1008.65 MiB (1,057,646,267 B) | n/a | n/a | no booted Android emulator and /dev/kvm unavailable for headless AVD acceleration |
| `React Native` | `ok` | 221.10 | 24.55 | 51.57 MiB (54,073,223 B) | 4089.38 MiB (4,288,025,791 B) | n/a | n/a | no booted Android emulator and /dev/kvm unavailable for headless AVD acceleration |
| `Flutter` | `ok` | 125.42 | 8.93 | 12.97 MiB (13,596,809 B) | 2266.91 MiB (2,377,030,446 B) | n/a | n/a | no booted Android emulator and /dev/kvm unavailable for headless AVD acceleration |

## iOS (`macos-26`)

- **GitHub Actions Run:** https://github.com/vulpi-apps/benchmarks/actions/runs/49872546505

| Framework | Status | Clean Build (s) | Incr Rebuild (s) | Artifact Size | Dev Workspace | Cold Launch p50 (ms) | Memory | Notes |
|---|---|---:|---:|---:|---:|---:|---:|---|
| `Vulpi` | `ok` | 16.06 | 14.39 | 1.25 MiB (1,306,223 B) | 7.55 MiB (7,920,507 B) | 2295.5 | 17.0 MiB | ok |
| `Tauri v2` | `skipped` | n/a | n/a | n/a | n/a | n/a | n/a | tauri mobile build failed: Intermediates.noindex/vulpi-mobile-bench-tauri.build/debug-iphonesimulator/vulpi-mobile-bench-tauri_iOS.build/Script-306D1AA5B874265C38932304.sh (in target 'vulpi-mobile-bench-tauri_iOS' from project 'vulpi-mobile-bench-tauri')
	Building project vulpi-mobile-bench-tauri with scheme vulpi-mobile-bench-tauri_iOS and configuration Release
(2 failures) |
| `Capacitor` | `ok` | 63.15 | 4.28 | 3.59 MiB (3,763,895 B) | 370.31 MiB (388,301,123 B) | 2419.6 | 24.0 MiB | ok |
| `React Native` | `ok` | 100.90 | 16.73 | 26.94 MiB (28,249,918 B) | 1105.67 MiB (1,159,374,345 B) | 1612.0 | 17.0 MiB | ok |
| `Flutter` | `ok` | 67.63 | 20.08 | 12.17 MiB (12,765,502 B) | 192.26 MiB (201,599,568 B) | n/a | n/a | Flutter release --no-codesign targets iphoneos (Flutter CLI disallows --release for simulators) |

## Methodology Notes

- All android mobile frameworks were built sequentially on the exact same runner host.
- Each framework's `dev_workspace_bytes` was measured immediately after clean release build before purging intermediate caches (`target/`, `.gradle/`, `DerivedData/`, `.dart_tool/`, `Pods/`, `node_modules/`) to preserve CI runner disk.
- Missing toolchains, unsupported host OS targets, or unavailable Android emulators / iOS Simulators are recorded honestly as `skipped` with explicit `skip_reason`; zero numbers are fabricated.
- All ios mobile frameworks were built sequentially on the exact same runner host.
