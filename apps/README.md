# Equivalent-App Competitor Specifications

Each directory here defines a minimal equivalent desktop benchmark target
implementing the same contract:

- **Window:** `800 x 600`, title `Vulpi Benchmark`
- **Content:** Minimal static HTML (`<h1>Benchmark</h1><p id="status">ready</p>`)
- **IPC probe:** Single `ping` command returning `pong`
- **Build & dependencies:** Checked-in source & manifests only (never commit
  `node_modules/`, `target/`, or build outputs).

| Directory | Framework | WebView / Engine | Category |
|---|---|---|---|
| `vulpi-minimal/` | Vulpi (`../vulpi`) | Headless `MockBackend` floor + `WebKitGTK` / `WKWebView` / `WebView2` probe | `headless_floor` / `webview_gui` |
| `electron/` | Electron | Bundled Chromium + Node.js | `webview_gui` |
| `tauri/` | Tauri v2 | OS system webview + Rust core | `webview_gui` |
| `wails/` | Wails v2 | OS system webview + Go core | `webview_gui` |
| `neutralinojs/` | Neutralinojs | OS system webview + C++ core | `webview_gui` |

Run `python3 run_competitors.py` from the repo root to probe available
toolchains and displays on the current host, run real measurements for every
installed framework, and record `"skipped"` with an explicit reason for any
missing toolchain, dependency, or display server.
