#!/usr/bin/env python3
"""Unit tests for run_head_to_head.py."""

from __future__ import annotations

import json
import stat
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

REPO_DIR = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO_DIR))

import run_head_to_head as h2h  # noqa: E402


class HeadToHeadHelperTests(unittest.TestCase):
    def test_touched_comment_always_restores_original_bytes(self):
        with tempfile.TemporaryDirectory() as tmp:
            src = Path(tmp) / "main.v"
            original = "module main\nfn main() {}\n"
            src.write_text(original, encoding="utf-8")

            with self.assertRaises(RuntimeError):
                with h2h._touched_comment(src, "// temp comment"):
                    self.assertIn("// temp comment", src.read_text(encoding="utf-8"))
                    raise RuntimeError("simulated build error")

            self.assertEqual(src.read_text(encoding="utf-8"), original)

    def test_summarize_ipc_samples_computes_percentiles_and_ops(self):
        samples = [100.0, 200.0, 300.0, 400.0, 500.0]
        res = h2h.summarize_ipc_samples(
            samples, iterations=1000, elapsed_ms=250.0, unit="us_per_call"
        )
        self.assertEqual(res["status"], "ok")
        self.assertEqual(res["p50_us"], 300.0)
        self.assertEqual(res["p95_us"], 500.0)
        self.assertEqual(res["ops_per_sec"], 4000.0)

        empty = h2h.summarize_ipc_samples([], iterations=0, elapsed_ms=0.0, unit="us")
        self.assertEqual(empty["status"], "error")
        self.assertIsNone(empty["p50_us"])

    def test_collect_github_actions_metadata(self):
        self.assertIsNone(h2h.collect_github_actions_metadata({}))
        meta = h2h.collect_github_actions_metadata(
            {
                "GITHUB_SERVER_URL": "https://github.com",
                "GITHUB_REPOSITORY": "vulpi-apps/benchmarks",
                "GITHUB_RUN_ID": "123456789",
                "GITHUB_RUN_NUMBER": "42",
                "GITHUB_WORKFLOW": "Competitors Benchmark",
            }
        )
        self.assertIsNotNone(meta)
        assert meta is not None
        self.assertEqual(
            meta["run_url"], "https://github.com/vulpi-apps/benchmarks/actions/runs/123456789"
        )
        self.assertEqual(meta["run_number"], "42")

    def test_manifest_version_parsers(self):
        self.assertEqual(h2h._parse_wails_version(REPO_DIR / "apps" / "wails"), "v2.10.1")
        self.assertEqual(h2h._parse_tauri_version(REPO_DIR / "apps" / "tauri"), "2")
        with tempfile.TemporaryDirectory() as tmp:
            tdir = Path(tmp)
            (tdir / "Cargo.lock").write_text(
                '[[package]]\nname = "tauri"\nversion = "2.5.1"\n', encoding="utf-8"
            )
            self.assertEqual(h2h._parse_tauri_version(tdir), "2.5.1")

    def test_tauri_build_rs_and_icon_present(self):
        build_rs = (REPO_DIR / "apps" / "tauri" / "build.rs").read_text(encoding="utf-8")
        self.assertIn("tauri_build::build()", build_rs)
        icon = REPO_DIR / "apps" / "tauri" / "icons" / "icon.png"
        self.assertTrue(icon.exists())
        self.assertTrue(icon.read_bytes().startswith(b"\x89PNG\r\n\x1a\n"))

    def test_probe_neu_version_skips_ascii_art(self):
        ascii_art = "_   _            _             _ _             _\nneu CLI: v11.3.1\n"
        fake_res = mock.Mock(stdout=ascii_art, stderr="", returncode=0)
        with mock.patch.object(h2h.shutil, "which", return_value="/usr/bin/neu"), mock.patch.object(
            h2h, "_run_cmd", return_value=fake_res
        ):
            self.assertEqual(h2h._probe_neu_version(), "neu CLI: v11.3.1")


class SettledGuiTreeTests(unittest.TestCase):
    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux /proc test")
    def test_early_exit_is_detected_and_never_reported_ok(self):
        with tempfile.TemporaryDirectory() as tmp:
            script = Path(tmp) / "crash.sh"
            script.write_text(
                "#!/bin/sh\necho 'libwebkit2gtk-4.0.so.37: cannot open shared object file' >&2\nexit 127\n",
                encoding="utf-8",
            )
            script.chmod(script.stat().st_mode | stat.S_IXUSR)

            res = h2h.measure_settled_gui_tree(
                str(script), [], runs=1, settle_ms=400, sample_count=1
            )
            self.assertEqual(res["status"], "early_exit")
            self.assertIn("libwebkit2gtk-4.0.so.37", res["reason"])
            self.assertIsNone(res["live_webview_tree_pss_kib"])

    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux /proc test")
    def test_settled_multi_process_tree_measures_pss_and_rss(self):
        with tempfile.TemporaryDirectory() as tmp:
            script = Path(tmp) / "gui_mock.sh"
            script.write_text("#!/bin/sh\nsleep 2 &\nwait\n", encoding="utf-8")
            script.chmod(script.stat().st_mode | stat.S_IXUSR)

            res = h2h.measure_settled_gui_tree(
                str(script), [], runs=1, settle_ms=250, sample_count=2, sample_interval_ms=50
            )
            self.assertEqual(res["status"], "ok")
            self.assertGreaterEqual(res["process_count"], 2)
            self.assertGreater(res["live_webview_tree_rss_kib"], 0)
            if res["pss_complete"]:
                self.assertGreater(res["live_webview_tree_pss_kib"], 0)


class HeadToHeadReportTests(unittest.TestCase):
    def test_missing_toolchains_skip_honestly_and_render_markdown(self):
        with mock.patch.object(h2h.shutil, "which", return_value=None):
            report = h2h.run_head_to_head(rss_runs=1, settle_ms=100)

        self.assertEqual(report["schema_version"], "3.0.0")
        ids = [fw["id"] for fw in report["frameworks"]]
        self.assertEqual(ids, ["vulpi", "tauri", "wails", "electron", "neutralinojs"])
        for fw in report["frameworks"]:
            self.assertEqual(fw["status"], "skipped")
            self.assertTrue(fw["skip_reason"])
            self.assertIsNone(fw["live_webview_tree_pss_kib"])

        json.dumps(report, allow_nan=False)
        md = h2h.render_head_to_head_markdown(report)
        self.assertIn("# Head-to-Head Competitor Benchmarks (Same Host)", md)
        self.assertIn("`Vulpi (examples/minimal)`", md)
        self.assertIn("`Tauri v2`", md)
        self.assertIn("`Wails v2`", md)
        self.assertIn("`Electron`", md)
        self.assertIn("`Neutralinojs`", md)


if __name__ == "__main__":
    unittest.main()
