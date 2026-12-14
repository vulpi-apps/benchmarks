#!/usr/bin/env python3
"""Unit tests for bench_dez.py and Dez integration in generate_report.py."""

from __future__ import annotations

import http.server
import json
import socketserver
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

REPO_DIR = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO_DIR))

import bench_dez as bd  # noqa: E402
import generate_report as gr  # noqa: E402


class DezDiskUsageTests(unittest.TestCase):
    def test_tauri_disk_usage_partitions_target_node_modules_sidecars_and_sources(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "dez-tauri"
            (root / ".git").mkdir(parents=True)
            (root / ".git" / "pack").write_bytes(b"g" * 9000)
            (root / "src-tauri" / "target" / "release").mkdir(parents=True)
            (root / "src-tauri" / "target" / "release" / "dez").write_bytes(b"t" * 5000)
            (root / "src-tauri" / "binaries").mkdir(parents=True)
            (root / "src-tauri" / "binaries" / "dez-ffmpeg").write_bytes(b"f" * 1200)
            (root / "src-tauri" / "fonts").mkdir(parents=True)
            (root / "src-tauri" / "fonts" / "inter.ttf").write_bytes(b"o" * 300)
            (root / "src-tauri" / "libs").mkdir(parents=True)
            (root / "src-tauri" / "libs" / "three.js").write_bytes(b"l" * 200)
            (root / "src-tauri" / "builtin-apps").mkdir(parents=True)
            (root / "src-tauri" / "builtin-apps" / "app.html").write_bytes(b"a" * 100)
            (root / "node_modules" / "vue").mkdir(parents=True)
            (root / "node_modules" / "vue" / "index.js").write_bytes(b"n" * 800)
            (root / "src").mkdir(parents=True)
            (root / "src" / "main.ts").write_bytes(b"s" * 250)
            (root / "src" / "link.ts").symlink_to(root / "src" / "main.ts")

            res = bd.measure_dez_disk_usage(root, mode="tauri")
            brk = res["breakdown"]
            self.assertEqual(brk["rust_target_bytes"], 5000)
            self.assertEqual(brk["node_modules_bytes"], 800)
            self.assertEqual(brk["bundled_sidecars_and_resources_bytes"], 1800)
            self.assertEqual(brk["sources_and_dist_bytes"], 250)
            self.assertEqual(res["total_bytes"], 7850)
            self.assertEqual(res["framework_overhead_bytes"], 6050)

    def test_vulpi_disk_usage_includes_target_and_isolated_v_caches(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            root = base / "dez-vulpi"
            (root / ".git").mkdir(parents=True)
            (root / ".git" / "objects").write_bytes(b"g" * 4000)
            (root / "target" / "release").mkdir(parents=True)
            (root / "target" / "release" / "dez").write_bytes(b"v" * 2000)
            (root / "src-vulpi" / "binaries").mkdir(parents=True)
            (root / "src-vulpi" / "binaries" / "dez-deno").write_bytes(b"d" * 1500)
            (root / "node_modules" / "vite").mkdir(parents=True)
            (root / "node_modules" / "vite" / "index.js").write_bytes(b"n" * 600)
            (root / "src-vulpi" / "main.v").write_bytes(b"m" * 150)

            vtmp = base / "vtmp"
            vcache = base / "vcache"
            vtmp.mkdir()
            vcache.mkdir()
            (vtmp / "dez.tmp.c").write_bytes(b"c" * 400)
            (vcache / "mod.o").write_bytes(b"o" * 300)

            res = bd.measure_dez_disk_usage(root, mode="vulpi", cache_dirs=[vtmp, vcache])
            brk = res["breakdown"]
            self.assertEqual(brk["vulpi_build_bytes"], 2700)
            self.assertEqual(brk["node_modules_bytes"], 600)
            self.assertEqual(brk["bundled_sidecars_and_resources_bytes"], 1500)
            self.assertEqual(brk["sources_and_dist_bytes"], 150)
            self.assertEqual(res["total_bytes"], 4950)
            self.assertEqual(res["framework_overhead_bytes"], 3450)


class DezWebDriverTests(unittest.TestCase):
    def test_skips_honestly_when_display_or_drivers_missing(self):
        with tempfile.TemporaryDirectory() as tmp:
            fake_bin = Path(tmp) / "dez"
            fake_bin.write_bytes(b"ELF")
            res_nodisp = bd.measure_dez_webdriver_ipc_and_startup(
                mode="vulpi", binary=fake_bin, repo_dir=Path(tmp), env={}
            )
            self.assertEqual(res_nodisp["e2e_ipc_details"]["status"], "skipped")
            self.assertIn("display unavailable", res_nodisp["e2e_ipc_details"]["skip_reason"])

            with mock.patch.object(bd, "_resolve_webkit_webdriver", return_value=None):
                res_nodriver = bd.measure_dez_webdriver_ipc_and_startup(
                    mode="vulpi", binary=fake_bin, repo_dir=Path(tmp), env={"DISPLAY": ":99"}
                )
            self.assertEqual(res_nodriver["e2e_ipc_details"]["status"], "skipped")
            self.assertIn("WebKitWebDriver", res_nodriver["e2e_ipc_details"]["skip_reason"])

    def test_webdriver_client_measures_startup_and_ipc_samples(self):
        class FakeWebDriverHandler(http.server.BaseHTTPRequestHandler):
            call_idx = 0

            def log_message(self, format, *args):
                return

            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0"))
                _ = self.rfile.read(length)
                if self.path == "/session":
                    body = {"value": {"sessionId": "sess-123"}}
                elif self.path == "/session/sess-123/timeouts":
                    body = {"value": None}
                elif self.path == "/session/sess-123/execute/async":
                    FakeWebDriverHandler.call_idx += 1
                    if FakeWebDriverHandler.call_idx == 1:
                        body = {"value": True}
                    else:
                        body = {
                            "value": {
                                "ok": True,
                                "samplesUs": [100.0, 150.0, 200.0, 250.0],
                                "elapsedMs": 1.0,
                            }
                        }
                else:
                    body = {"value": None}
                raw = json.dumps(body).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

            def do_DELETE(self):
                raw = json.dumps({"value": None}).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

        class ReusableTCPServer(socketserver.TCPServer):
            allow_reuse_address = True

        with ReusableTCPServer(("127.0.0.1", 0), FakeWebDriverHandler) as srv:
            port = srv.server_address[1]
            thread = threading.Thread(target=srv.serve_forever, daemon=True)
            thread.start()
            try:
                with tempfile.TemporaryDirectory() as tmp:
                    fake_bin = Path(tmp) / "dez"
                    fake_bin.write_bytes(b"ELF")
                    fake_proc = mock.Mock()
                    fake_proc.pid = 999999
                    fake_proc.poll.return_value = 0
                    fake_proc.stdout = None
                    fake_proc.stderr = None

                    with mock.patch.object(bd, "_resolve_webkit_webdriver", return_value="/usr/bin/WebKitWebDriver"), \
                         mock.patch.object(bd, "_find_free_port", return_value=port), \
                         mock.patch.object(bd, "_wait_for_port", return_value=True), \
                         mock.patch.object(bd.subprocess, "Popen", return_value=fake_proc):
                        res = bd.measure_dez_webdriver_ipc_and_startup(
                            mode="vulpi",
                            binary=fake_bin,
                            repo_dir=Path(tmp),
                            env={"DISPLAY": ":99"},
                            warmup=2,
                            iterations=4,
                        )
            finally:
                srv.shutdown()

        self.assertIsNotNone(res["startup_to_visible_ms"])
        details = res["e2e_ipc_details"]
        self.assertEqual(details["status"], "ok")
        self.assertEqual(details["p50_us"], 175.0)
        self.assertEqual(details["p95_us"], 250.0)
        self.assertEqual(details["ops_per_sec"], 4000.0)


class DezComparisonRunnerTests(unittest.TestCase):
    def test_missing_dirs_skip_honestly_and_render_markdown(self):
        report = bd.run_dez_comparison(rss_runs=1, settle_ms=100)
        self.assertEqual(report["schema_version"], "3.0.0")
        self.assertEqual([t["id"] for t in report["targets"]], ["dez-tauri", "dez-vulpi"])
        for t in report["targets"]:
            self.assertEqual(t["status"], "skipped")
            self.assertTrue(t["skip_reason"])
        json.dumps(report, allow_nan=False)
        md = bd.render_dez_comparison_markdown(report)
        self.assertIn("# Dez Real-App Comparison (`Vulpi` vs `Tauri v2`)", md)
        self.assertIn("## Dez Disk Usage Breakdown (Clean Release vs Combined Dev+Release)", md)
        self.assertIn("`Dez (Tauri v2 baseline)`", md)
        self.assertIn("`Dez (Vulpi)`", md)

    def test_bench_dez_tauri_and_vulpi_end_to_end_mocked(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            tauri_dir = root / "dez-tauri"
            (tauri_dir / "src-tauri" / "src").mkdir(parents=True)
            (tauri_dir / "package.json").write_text('{"name":"dez"}', encoding="utf-8")
            (tauri_dir / "src-tauri" / "Cargo.toml").write_text('[package]\nname="dez"\n', encoding="utf-8")
            (tauri_dir / "src-tauri" / "src" / "main.rs").write_text("fn main() {}\n", encoding="utf-8")

            vulpi_dez_dir = root / "dez-vulpi"
            (vulpi_dez_dir / "src-vulpi").mkdir(parents=True)
            (vulpi_dez_dir / "package.json").write_text('{"name":"dez"}', encoding="utf-8")
            (vulpi_dez_dir / "v.mod").write_text("Module { name: 'dez' }\n", encoding="utf-8")
            (vulpi_dez_dir / "src-vulpi" / "main.v").write_text("fn main() {}\n", encoding="utf-8")

            vulpi_dir = root / "vulpi"
            (vulpi_dir / "webview").mkdir(parents=True)
            (vulpi_dir / "v.mod").write_text("Module { name: 'vulpi' }\n", encoding="utf-8")
            (vulpi_dir / "webview" / "webview.v").write_text("module webview\n", encoding="utf-8")

            def fake_run_cmd(cmd, *, cwd=None, env=None, timeout=900):
                cwd_p = Path(cwd) if cwd else root
                if cmd[:4] == ["npx", "tauri", "build", "--no-bundle"]:
                    out = cwd_p / "src-tauri" / "target" / "release" / "dez"
                    out.parent.mkdir(parents=True, exist_ok=True)
                    out.write_bytes(b"T" * 4000)
                elif cmd[:5] == ["npx", "tauri", "build", "--debug", "--no-bundle"]:
                    out = cwd_p / "src-tauri" / "target" / "debug" / "dez"
                    out.parent.mkdir(parents=True, exist_ok=True)
                    out.write_bytes(b"D" * 10000)
                elif cmd[:5] == ["npx", "tauri", "build", "--bundles", "deb"]:
                    deb = cwd_p / "src-tauri" / "target" / "release" / "bundle" / "deb" / "dez.deb"
                    deb.parent.mkdir(parents=True, exist_ok=True)
                    deb.write_bytes(b"P" * 8000)
                elif cmd[:4] == ["npx", "vulpi", "build", "--profile"]:
                    profile = cmd[4] if len(cmd) > 4 else ""
                    if profile == "release":
                        out = cwd_p / "target" / "release" / "dez"
                        out.parent.mkdir(parents=True, exist_ok=True)
                        out.write_bytes(b"V" * 2000)
                    elif profile == "dev":
                        out = cwd_p / "target" / "debug" / "dez"
                        out.parent.mkdir(parents=True, exist_ok=True)
                        out.write_bytes(b"W" * 3000)
                elif cmd[:5] == ["npx", "vulpi", "bundle", "--format", "deb"]:
                    deb = cwd_p / "target" / "package" / "dez.deb"
                    deb.parent.mkdir(parents=True, exist_ok=True)
                    deb.write_bytes(b"Q" * 5000)
                return mock.Mock(returncode=0, stdout="", stderr="")

            fake_mem = {
                "status": "ok",
                "method": "linux_proc_smaps_rollup",
                "settle_ms": 100,
                "runs_observed": 1,
                "pss_complete": True,
                "live_webview_tree_pss_kib": 250000,
                "live_webview_tree_rss_kib": 400000,
                "process_count": 3,
                "processes": [],
            }
            fake_wd = {
                "startup_to_visible_ms": 420.5,
                "e2e_ipc_details": {
                    "status": "ok",
                    "p50_us": 120.0,
                    "p95_us": 160.0,
                    "ops_per_sec": 8000.0,
                },
            }

            with mock.patch.object(bd.shutil, "which", side_effect=lambda name: f"/usr/bin/{name}" if name != "strip" else None), \
                 mock.patch.object(bd.h2h, "_run_cmd", side_effect=fake_run_cmd), \
                 mock.patch.object(bd.h2h, "measure_settled_gui_tree", return_value=fake_mem), \
                 mock.patch.object(bd, "measure_dez_webdriver_ipc_and_startup", return_value=fake_wd), \
                 mock.patch.object(bd.h2h, "ensure_display") as mock_disp:
                mock_disp.return_value.__enter__.return_value = {"DISPLAY": ":99"}
                mock_disp.return_value.__exit__.return_value = False
                report = bd.run_dez_comparison(
                    tauri_dir=tauri_dir,
                    vulpi_dez_dir=vulpi_dez_dir,
                    vulpi_dir=vulpi_dir,
                    rss_runs=1,
                    settle_ms=100,
                )

        by_id = {t["id"]: t for t in report["targets"]}
        self.assertEqual(by_id["dez-tauri"]["status"], "ok")
        self.assertEqual(by_id["dez-tauri"]["clean_release_breakdown"]["rust_target_bytes"], 4000)
        self.assertEqual(by_id["dez-tauri"]["dev_and_release_breakdown"]["rust_target_bytes"], 14000)
        self.assertEqual(by_id["dez-tauri"]["bundle_size_bytes"], 8000)
        self.assertEqual(by_id["dez-vulpi"]["status"], "ok")
        self.assertEqual(by_id["dez-vulpi"]["clean_release_breakdown"]["vulpi_build_bytes"], 2000)
        self.assertEqual(by_id["dez-vulpi"]["dev_and_release_breakdown"]["vulpi_build_bytes"], 5000)
        self.assertEqual(by_id["dez-vulpi"]["bundle_size_bytes"], 5000)

        latest = json.loads((REPO_DIR / "results" / "latest.json").read_text(encoding="utf-8"))
        rendered = gr.render_benchmarks_markdown(latest, dez_comparison=report)
        self.assertIn("## Dez Real-App Comparison (`Vulpi` vs `Tauri v2`)", rendered)
        self.assertIn("### Dez Disk Usage Breakdown (Clean Release vs Combined Dev+Release)", rendered)

    def test_bench_dez_vulpi_does_not_force_vjobs_when_unset(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            vulpi_dez_dir = root / "dez-vulpi"
            (vulpi_dez_dir / "src-vulpi").mkdir(parents=True)
            (vulpi_dez_dir / "package.json").write_text('{"name":"dez"}', encoding="utf-8")
            (vulpi_dez_dir / "v.mod").write_text("Module { name: 'dez' }\n", encoding="utf-8")
            (vulpi_dez_dir / "src-vulpi" / "main.v").write_text("fn main() {}\n", encoding="utf-8")

            vulpi_dir = root / "vulpi"
            (vulpi_dir / "webview").mkdir(parents=True)
            (vulpi_dir / "v.mod").write_text("Module { name: 'vulpi' }\n", encoding="utf-8")
            (vulpi_dir / "webview" / "webview.v").write_text("module webview\n", encoding="utf-8")

            seen_vulpi_envs: list[dict[str, str]] = []

            def fake_run_cmd(cmd, *, cwd=None, env=None, timeout=900):
                cwd_p = Path(cwd) if cwd else root
                if cmd[:4] == ["npx", "vulpi", "build", "--profile"]:
                    seen_vulpi_envs.append(dict(env or {}))
                    profile = cmd[4]
                    out = cwd_p / "target" / ("release" if profile == "release" else "debug") / "dez"
                    out.parent.mkdir(parents=True, exist_ok=True)
                    out.write_bytes(b"V" * 1000)
                return mock.Mock(returncode=0, stdout="", stderr="")

            fake_mem = {
                "status": "ok",
                "method": "linux_proc_smaps_rollup",
                "settle_ms": 100,
                "runs_observed": 1,
                "pss_complete": True,
                "live_webview_tree_pss_kib": 100000,
                "live_webview_tree_rss_kib": 200000,
                "process_count": 3,
                "processes": [],
            }
            fake_wd = {
                "startup_to_visible_ms": 300.0,
                "e2e_ipc_details": {"status": "skipped", "skip_reason": "mocked"},
            }

            with mock.patch.object(bd.shutil, "which", side_effect=lambda name: f"/usr/bin/{name}"), \
                 mock.patch.object(bd.h2h, "_run_cmd", side_effect=fake_run_cmd), \
                 mock.patch.object(bd.h2h, "measure_settled_gui_tree", return_value=fake_mem), \
                 mock.patch.object(bd, "measure_dez_webdriver_ipc_and_startup", return_value=fake_wd):
                bd._bench_dez_vulpi(
                    vulpi_dez_dir=vulpi_dez_dir,
                    vulpi_dir=vulpi_dir,
                    tmp_dir=root / "tmp1",
                    env={"DISPLAY": ":99"},
                    rss_runs=1,
                    settle_ms=100,
                    ipc_warmup=1,
                    ipc_iters=1,
                    skip_bundle=True,
                )
                self.assertGreaterEqual(len(seen_vulpi_envs), 3)
                self.assertTrue(all("VJOBS" not in e for e in seen_vulpi_envs))

                seen_vulpi_envs.clear()
                bd._bench_dez_vulpi(
                    vulpi_dez_dir=vulpi_dez_dir,
                    vulpi_dir=vulpi_dir,
                    tmp_dir=root / "tmp2",
                    env={"DISPLAY": ":99", "VJOBS": "2"},
                    rss_runs=1,
                    settle_ms=100,
                    ipc_warmup=1,
                    ipc_iters=1,
                    skip_bundle=True,
                )
                self.assertTrue(all(e.get("VJOBS") == "2" for e in seen_vulpi_envs))


if __name__ == "__main__":
    unittest.main()
