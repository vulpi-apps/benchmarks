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
        self.assertIn("| Framework | Status | Clean Build (s) | Incr Rebuild (s) | Stripped Binary | Shippable Dist | Dev Workspace |", md)
        self.assertIn("`Vulpi (examples/minimal)`", md)
        self.assertIn("`Tauri v2`", md)
        self.assertIn("`Wails v2`", md)
        self.assertIn("`Electron`", md)
        self.assertIn("`Neutralinojs`", md)

    def test_measure_workspace_disk_usage_excludes_git_and_symlinks(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ws = root / "app"
            (ws / ".git").mkdir(parents=True)
            (ws / ".git" / "pack").write_bytes(b"g" * 5000)
            (ws / "src").mkdir()
            (ws / "src" / "main.rs").write_bytes(b"a" * 100)
            (ws / "target" / "release").mkdir(parents=True)
            (ws / "target" / "release" / "app").write_bytes(b"b" * 2000)
            (ws / "node_modules" / "pkg").mkdir(parents=True)
            (ws / "node_modules" / "pkg" / "index.js").write_bytes(b"c" * 300)
            (ws / "src" / "link.rs").symlink_to(ws / "src" / "main.rs")

            ext_cache = root / "gocache"
            ext_cache.mkdir()
            (ext_cache / "obj.a").write_bytes(b"d" * 400)
            ext_bin = root / "out-bin"
            ext_bin.write_bytes(b"e" * 50)

            res = h2h.measure_workspace_disk_usage(
                ws,
                build_subdirs=("target",),
                cache_dirs=[ext_cache],
                extra_build_files=[ext_bin],
            )
            self.assertEqual(res["dev_breakdown_bytes"]["sources_and_assets"], 100)
            self.assertEqual(res["dev_breakdown_bytes"]["target_or_build_cache"], 2450)
            self.assertEqual(res["dev_breakdown_bytes"]["node_modules"], 300)
            self.assertEqual(res["dev_workspace_bytes"], 2850)

    def test_bench_vulpi_stages_workspace_runs_release_cli_and_measures_disk(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            vulpi_dir = root / "vulpi"
            (vulpi_dir / "webview").mkdir(parents=True)
            (vulpi_dir / "v.mod").write_text("Module { name: 'vulpi' version: '0.16.3' }\n", encoding="utf-8")
            (vulpi_dir / "webview" / "webview.v").write_text("module webview\n", encoding="utf-8")

            examples_dir = root / "examples"
            (examples_dir / "minimal").mkdir(parents=True)
            orig_main = "module main\nfn main() {}\n"
            (examples_dir / "minimal" / "main.v").write_text(orig_main, encoding="utf-8")

            fake_vulpi_cli = root / "vulpi-cli"
            fake_vulpi_cli.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            tmp_dir = root / "tmp"
            tmp_dir.mkdir()

            seen_cmds: list[list[str]] = []
            seen_envs: list[dict[str, str]] = []

            def fake_run_cmd(cmd, *, cwd=None, env=None, timeout=900):
                seen_cmds.append(list(cmd))
                if cmd and cmd[0] == str(fake_vulpi_cli):
                    seen_envs.append(dict(env or {}))
                    out_bin = Path(cwd) / "target" / "release" / "vulpi_minimal"
                    out_bin.parent.mkdir(parents=True, exist_ok=True)
                    out_bin.write_bytes(b"ELF" + b"\x00" * 997)
                    Path(env["VTMP"]).mkdir(parents=True, exist_ok=True)
                    (Path(env["VTMP"]) / "tmp.c").write_bytes(b"c" * 200)
                    return mock.Mock(returncode=0, stdout="", stderr="")
                if cmd and cmd[0] == "bash":
                    Path(env["OUTPUT"]).write_text(
                        json.dumps(
                            {
                                "batches": 50,
                                "batch_size": 100,
                                "iterations": 5000,
                                "elapsed_ms": 500.0,
                                "ops_per_sec": 10000.0,
                                "rtt_us": {
                                    "unit": "us_per_round_trip_batch_mean",
                                    "p50_us": 100.0,
                                    "p95_us": 120.0,
                                    "min_us": 80.0,
                                    "max_us": 150.0,
                                    "mean_us": 102.0,
                                },
                            }
                        ),
                        encoding="utf-8",
                    )
                    return mock.Mock(returncode=0, stdout="", stderr="")
                return mock.Mock(returncode=0, stdout="v0.16.3\n", stderr="")

            fake_mem = {
                "status": "ok",
                "method": "linux_proc_smaps_rollup",
                "settle_ms": 100,
                "runs_observed": 1,
                "pss_complete": True,
                "live_webview_tree_pss_kib": 100000,
                "live_webview_tree_rss_kib": 150000,
                "peak_pss_kib": 100000,
                "peak_rss_kib": 150000,
                "pss_samples_kib": [100000],
                "rss_samples_kib": [150000],
                "process_count": 3,
                "processes": [],
            }

            with mock.patch.object(h2h.shutil, "which", return_value="/usr/bin/v"), \
                 mock.patch.object(h2h, "_run_cmd", side_effect=fake_run_cmd), \
                 mock.patch.object(h2h, "measure_settled_gui_tree", return_value=fake_mem):
                entry = h2h._bench_vulpi(
                    vulpi_dir=vulpi_dir,
                    examples_dir=examples_dir,
                    tmp_dir=tmp_dir,
                    env={"DISPLAY": ":99"},
                    rss_runs=1,
                    settle_ms=100,
                    vulpi_bin=fake_vulpi_cli,
                )

            self.assertEqual(entry["status"], "ok")
            self.assertEqual(entry["binary_size_bytes"], 1000)
            self.assertEqual(entry["dev_breakdown_bytes"]["target_or_build_cache"], 1200)
            self.assertEqual(entry["dev_breakdown_bytes"]["node_modules"], 0)
            self.assertGreater(entry["dev_breakdown_bytes"]["sources_and_assets"], 0)
            self.assertEqual(
                entry["dev_workspace_bytes"],
                sum(entry["dev_breakdown_bytes"].values()),
            )
            cli_calls = [c for c in seen_cmds if c and c[0] == str(fake_vulpi_cli)]
            self.assertEqual(len(cli_calls), 2)
            self.assertEqual(cli_calls[0], [str(fake_vulpi_cli), "build", "--profile", "release", "."])
            self.assertEqual(len(seen_envs), 2)
            self.assertNotIn("VJOBS", seen_envs[0])
            # Original examples/minimal/main.v must remain untouched.
            self.assertEqual((examples_dir / "minimal" / "main.v").read_text(encoding="utf-8"), orig_main)

            with mock.patch.object(h2h.shutil, "which", return_value="/usr/bin/v"), \
                 mock.patch.object(h2h, "_run_cmd", side_effect=fake_run_cmd), \
                 mock.patch.object(h2h, "measure_settled_gui_tree", return_value=fake_mem):
                h2h._bench_vulpi(
                    vulpi_dir=vulpi_dir,
                    examples_dir=examples_dir,
                    tmp_dir=tmp_dir,
                    env={"DISPLAY": ":99", "VJOBS": "2"},
                    rss_runs=1,
                    settle_ms=100,
                    vulpi_bin=fake_vulpi_cli,
                )
            self.assertEqual(seen_envs[-1].get("VJOBS"), "2")

    def test_render_head_to_head_markdown_includes_disk_breakdown_table(self):
        report = {
            "schema_version": "3.0.0",
            "generated_at": "2026-12-13T19:00:00Z",
            "environment": {"os": "Linux", "os_release": "6.8", "arch": "x86_64", "kernel": "Linux", "cpu_count": 4, "ram_total_mib": 16000, "versions": {}},
            "frameworks": [
                {
                    "id": "vulpi",
                    "name": "Vulpi (examples/minimal)",
                    "status": "ok",
                    "clean_build_s": 40.0,
                    "incremental_rebuild_s": 18.0,
                    "binary_size_bytes": 2097152,
                    "distribution_size_bytes": 2097152,
                    "dev_workspace_bytes": 5242880,
                    "dev_breakdown_bytes": {
                        "target_or_build_cache": 5240000,
                        "node_modules": 0,
                        "sources_and_assets": 2880,
                    },
                    "live_webview_tree_pss_kib": 204800,
                    "live_webview_tree_rss_kib": 307200,
                    "process_count": 3,
                    "e2e_ipc_rtt_p50_us": 110.0,
                    "e2e_ipc_rtt_p95_us": 130.0,
                    "e2e_ipc_ops_per_sec": 9000.0,
                }
            ],
            "methodology_notes": [],
        }
        md = h2h.render_head_to_head_markdown(report)
        self.assertIn("## Dev Workspace Disk Usage (After Clean Release Build)", md)
        self.assertIn("5.00 MiB (5,242,880 B)", md)

    def test_ci_benchmark_workflows_use_vprod_self_and_no_throttling(self):
        for wf_name in ("competitors-benchmark.yml", "dez-benchmark.yml"):
            wf = (REPO_DIR / ".github" / "workflows" / wf_name).read_text(encoding="utf-8")
            self.assertIn("v -prod self", wf)
            self.assertNotIn("systemd-run", wf)
            self.assertNotIn("VJOBS", wf)
            self.assertNotIn("-no-parallel", wf)

    def test_ci_workflow_dynamically_resolves_vulpi_release(self):
        ci_wf = (REPO_DIR / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")
        self.assertIn("gh release view --repo vulpi-apps/vulpi --json tagName -q .tagName", ci_wf)
        self.assertIn("ref: ${{ steps.resolve_vulpi.outputs.ref }}", ci_wf)
        self.assertNotRegex(ci_wf, r"ref:\s*v0\.")


if __name__ == "__main__":
    unittest.main()
