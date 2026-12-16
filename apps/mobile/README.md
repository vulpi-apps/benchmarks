# Equivalent Mobile Benchmark Apps

Each directory under `apps/mobile/` defines an equivalent minimal mobile benchmark target
for Android and iOS Simulator / device builds:

- **UI:** Minimal static screen (`<h1>Vulpi Mobile Benchmark</h1><p id="status">ready</p>`)
- **IPC / action:** Single `ping` command returning `pong`
- **Build & dependencies:** Checked-in sources and manifests only (never commit `node_modules/`, `target/`, `.gradle/`, `build/`, `Pods/`, `DerivedData/`, or `.dart_tool/`).

| Directory | Framework | Language | Mobile Renderer |
|---|---|---|---|
| `vulpi/` | Vulpi | V | `android.webkit.WebView` (JNI) / `UIKit` + `WKWebView` |
| `tauri/` | Tauri v2 | Rust | `android.webkit.WebView` / `WKWebView` |
| `capacitor/` | Capacitor | TypeScript / Java / Swift | `android.webkit.WebView` / `WKWebView` |
| `react-native/` | React Native | JavaScript / Native | Native Android Views / UIKit Views |
| `flutter/` | Flutter | Dart / C++ | Impeller / Skia |
