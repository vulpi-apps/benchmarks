#!/usr/bin/env python3
"""Unit tests for bench.py and run_competitors.py."""

from __future__ import annotations

import json
import os
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO_DIR = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO_DIR))

import bench  # noqa: E402
import generate_report as gr  # noqa: E402
import run_competitors as rc  # noqa: E402


class StatsTests(unittest.TestCase):
    def test_percentile_nearest_rank(self):
        vals = [10.0, 20.0, 30.0, 40.0, 50.0, 60.0, 70.0, 80.0, 90.0, 100.0]
        self.assertEqual(bench.percentile(vals, 50), 50.0)
        self.assertEqual(bench.percentile(vals, 95), 100.0)
        self.assertEqual(bench.percentile(vals, 90), 90.0)

    def test_summarize_latencies_computes_all_fields(self):
        samples_sec = [0.010, 0.020, 0.030, 0.040]
        summary = bench.summarize_latencies(samples_sec)
        self.assertEqual(summary["n"], 4)
        self.assertEqual(summary["min_ms"], 10.0)
        self.assertEqual(summary["p50_ms"], 25.0)
        self.assertEqual(summary["median_ms"], 25.0)
        self.assertEqual(summary["p95_ms"], 40.0)
        self.assertEqual(summary["max_ms"], 40.0)
        self.assertEqual(summary["mean_ms"], 25.0)
        self.assertGreater(summary["stdev_ms"], 0.0)
        self.assertEqual(summary["samples_ms"], [10.0, 20.0, 30.0, 40.0])

    def test_summarize_empty_returns_none_fields(self):
        summary = bench.summarize_latencies([])
        self.assertEqual(summary["n"], 0)
        self.assertIsNone(summary["p50_ms"])
        self.assertEqual(summary["samples_ms"], [])


class ProcParserTests(unittest.TestCase):
    def test_parse_proc_stat_handles_spaces_and_parens(self):
        line = "4321 (WebKit (GPU) Process) S 1234 4321 4321 0 -1 4194304 10 0 0 0"
        parsed = bench.parse_proc_stat(line)
        self.assertEqual(parsed, (4321, 1234, "WebKit (GPU) Process"))

    def test_parse_smaps_rollup_parses_kib_fields(self):
        text = (
            "7f0012340000-7f0056780000 ---p 00000000 00:00 0          [rollup]\n"
            "Rss:               42100 kB\n"
            "Pss:               31500 kB\n"
            "Pss_Anon:          20000 kB\n"
            "Pss_File:          11000 kB\n"
            "Pss_Shmem:           500 kB\n"
        )
        parsed = bench.parse_smaps_rollup(text)
        self.assertEqual(parsed["rss_kb"], 42100)
        self.assertEqual(parsed["pss_kb"], 31500)
        self.assertEqual(parsed["pss_anon_kb"], 20000)
        self.assertEqual(parsed["pss_file_kb"], 11000)
        self.assertEqual(parsed["pss_shmem_kb"], 500)

    def test_linux_process_tree_sums_webkit_descendants_and_excludes_unrelated(self):
        with tempfile.TemporaryDirectory() as tmp:
            proc = Path(tmp)
            fixtures = [
                (100, 1, "vulpi-app", 10000, 18000),
                (101, 100, "WebKitWebProcess", 25000, 40000),
                (102, 100, "WebKitNetworkProcess", 8000, 14000),
                (103, 101, "WebKitGPUProcess", 12000, 22000),
                (999, 1, "unrelated-daemon", 99999, 99999),
            ]
            for pid, ppid, comm, pss, rss in fixtures:
                pdir = proc / str(pid)
                pdir.mkdir()
                (pdir / "stat").write_text(f"{pid} ({comm}) S {ppid} {pid} 0 0 0\n")
                (pdir / "smaps_rollup").write_text(
                    f"0000-1000 ---p 0 0:0 0 [rollup]\nRss: {rss} kB\nPss: {pss} kB\n"
                )

            tree = bench.collect_linux_process_tree(100, proc_root=proc)
            self.assertEqual(tree["status"], "ok")
            self.assertEqual(tree["method"], "linux_proc_smaps_rollup")
            self.assertTrue(tree["pss_complete"])
            self.assertEqual(tree["process_count"], 4)
            self.assertEqual(tree["total_pss_kb"], 55000)
            self.assertEqual(tree["total_rss_kb"], 94000)
            comms = [p["comm"] for p in tree["processes"]]
            self.assertNotIn("unrelated-daemon", comms)
            self.assertEqual(
                comms,
                ["vulpi-app", "WebKitWebProcess", "WebKitNetworkProcess", "WebKitGPUProcess"],
            )

    def test_linux_process_tree_falls_back_to_vmrss_when_smaps_rollup_missing(self):
        with tempfile.TemporaryDirectory() as tmp:
            proc = Path(tmp)
            p1 = proc / "200"
            p1.mkdir()
            (p1 / "stat").write_text("200 (app) S 1 200 0 0 0\n")
            (p1 / "smaps_rollup").write_text("0000-1000 ---p 0 0:0 0 [rollup]\nRss: 5000 kB\nPss: 4000 kB\n")

            p2 = proc / "201"
            p2.mkdir()
            (p2 / "stat").write_text("201 (WebKitWebProcess) S 200 201 0 0 0\n")
            # No smaps_rollup; simulate fallback to /proc/201/status VmRSS
            (p2 / "status").write_text("Name:\tWebKitWebProcess\nVmRSS:\t   15360 kB\n")

            tree = bench.collect_linux_process_tree(200, proc_root=proc)
            self.assertEqual(tree["status"], "ok")
            self.assertEqual(tree["method"], "linux_proc_smaps_rollup_with_status_fallback")
            self.assertFalse(tree["pss_complete"])
            self.assertEqual(tree["fallback_processes"], 1)
            self.assertEqual(tree["total_pss_kb"], 4000)
            self.assertEqual(tree["total_rss_kb"], 20360)

    def test_macos_and_windows_parsers(self):
        ps_out = "  100   1  12000 /Applications/Vulpi.app/Contents/MacOS/vulpi\n  101 100 45000 com.apple.WebKit.WebContent\n"
        rows = bench.parse_macos_ps(ps_out)
        self.assertEqual(len(rows), 2)
        self.assertEqual(rows[1]["rss_kb"], 45000)
        self.assertEqual(bench.parse_macos_footprint("phys_footprint: 24.5 MB\n"), 25088)

        cim_json = json.dumps(
            [
                {
                    "ProcessId": 500,
                    "ParentProcessId": 1,
                    "Name": "vulpi.exe",
                    "WorkingSetSize": 10485760,
                    "PrivatePageCount": 6291456,
                },
                {
                    "ProcessId": 501,
                    "ParentProcessId": 500,
                    "Name": "msedgewebview2.exe",
                    "WorkingSetSize": 41943040,
                    "PrivatePageCount": 31457280,
                },
            ]
        )
        win_rows = bench.parse_windows_cim_processes(cim_json)
        self.assertEqual(win_rows[0]["rss_kb"], 10240)
        self.assertEqual(win_rows[1]["private_kb"], 30720)


class SchemaV3AndCLITests(unittest.TestCase):
    def test_run_benchmark_emits_schema_v3_and_markdown(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_dir = Path(tmp)
            script = tmp_dir / "tiny_app.sh"
            script.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            script.chmod(script.stat().st_mode | stat.S_IXUSR)

            bundle = tmp_dir / "bundle.tar.gz"
            bundle.write_bytes(b"0" * 2048)

            out_json = tmp_dir / "out.json"
            out_md = tmp_dir / "out.md"

            res = subprocess.run(
                [
                    sys.executable,
                    str(REPO_DIR / "bench.py"),
                    str(script),
                    "--runs",
                    "3",
                    "--cold-runs",
                    "1",
                    "--warmup",
                    "1",
                    "--rss-runs",
                    "1",
                    "--label",
                    "unit-smoke",
                    "--installer",
                    str(bundle),
                    "--build-flag=-prod",
                    "--output",
                    str(out_json),
                    "--md-out",
                    str(out_md),
                ],
                capture_output=True,
                text=True,
                check=True,
            )
            data = json.loads(out_json.read_text(encoding="utf-8"))
            self.assertEqual(data["schema_version"], "3.0.0")
            self.assertEqual(data["label"], "unit-smoke")
            self.assertEqual(data["startup"]["n"], 3)
            self.assertEqual(data["startup_warm"]["n"], 3)
            self.assertEqual(data["startup_cold"]["n"], 1)
            self.assertEqual(len(data["startup_warm"]["samples_ms"]), 3)
            self.assertEqual(data["installers"][0]["size_bytes"], 2048)
            env = data["environment"]
            self.assertIn("os", env)
            self.assertIn("kernel", env)
            self.assertIn("cpu_count", env)
            self.assertIn("toolchains", env)
            self.assertEqual(env["build_flags"], ["-prod"])
            self.assertEqual(env["sample_sizes"]["warm_runs"], 3)
            json.dumps(data, allow_nan=False)

            md = out_md.read_text(encoding="utf-8")
            self.assertIn("# Benchmark Report: `unit-smoke`", md)
            self.assertIn("| Cold |", md)
            self.assertIn("| Warm |", md)
            self.assertTrue(res.stdout.strip().startswith("{"))

    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux /proc test")
    def test_live_linux_process_tree_measures_parent_and_child_pss(self):
        with tempfile.TemporaryDirectory() as tmp:
            script = Path(tmp) / "parent_child.sh"
            script.write_text("#!/bin/sh\nsleep 0.4 &\nwait\n", encoding="utf-8")
            script.chmod(script.stat().st_mode | stat.S_IXUSR)

            pt = bench.measure_process_tree(
                str(script),
                [],
                runs=1,
                settle_ms=100,
                sample_interval_ms=25,
            )
            self.assertEqual(pt["status"], "ok")
            self.assertGreaterEqual(pt["process_count"], 2)
            self.assertGreater(pt["peak_rss_kb"], 0)
            if pt["pss_complete"]:
                self.assertGreater(pt["peak_pss_kb"], 0)

    def test_skip_startup_flag_leaves_empty_latency_distributions(self):
        with tempfile.TemporaryDirectory() as tmp:
            script = Path(tmp) / "tiny.sh"
            script.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            script.chmod(script.stat().st_mode | stat.S_IXUSR)
            res = bench.run_benchmark(str(script), skip_startup=True, rss_runs=1)
            self.assertEqual(res["startup_cold"]["n"], 0)
            self.assertEqual(res["startup_warm"]["n"], 0)
            self.assertIsNone(res["startup_warm"]["p50_ms"])


class LatestReportTests(unittest.TestCase):
    def test_latest_json_and_benchmarks_md_are_valid_and_in_sync(self):
        latest_path = REPO_DIR / "results" / "latest.json"
        md_path = REPO_DIR / "BENCHMARKS.md"
        self.assertTrue(latest_path.exists(), "results/latest.json missing")
        self.assertTrue(md_path.exists(), "BENCHMARKS.md missing")

        data = json.loads(latest_path.read_text(encoding="utf-8"))
        json.dumps(data, allow_nan=False)
        self.assertEqual(data["schema_version"], "3.0.0")
        self.assertEqual(data["vulpi_version"], "v0.15.0")
        self.assertIn("environment", data)
        self.assertIn("artifacts", data)
        self.assertGreaterEqual(len(data["artifacts"]), 3)
        self.assertIn("benchmarks", data)
        self.assertGreaterEqual(len(data["benchmarks"]["webview_process_tree_pss"]), 1)
        self.assertGreater(data["benchmarks"]["ipc_e2e_webview"]["rtt_us"]["p50_us"], 0)
        bin_stream = data["benchmarks"]["ipc_binary_and_streaming"]
        labels = [p["label"] for p in bin_stream["payload_comparison"]]
        self.assertEqual(labels, ["4KiB", "64KiB", "1MiB", "16MiB"])
        self.assertEqual(bin_stream["large_asset_streaming"]["fixture_size_bytes"], 1073741824)
        self.assertLess(bin_stream["large_asset_streaming"]["rss_hwm_kb"], 131072)

        for fw in data.get("competitors", []):
            if fw["status"] == "skipped":
                self.assertIsNone(fw["measurement"])
                self.assertTrue(fw["skip_reason"])

        rendered = gr.render_benchmarks_markdown(data)
        self.assertEqual(md_path.read_text(encoding="utf-8"), rendered)


class CompetitorHarnessTests(unittest.TestCase):
    def test_loads_all_five_competitor_specs(self):
        specs = rc.load_app_specs()
        ids = [s["id"] for s in specs]
        self.assertEqual(ids, ["vulpi-minimal", "electron", "tauri", "wails", "neutralinojs"])

    def test_missing_toolchains_and_display_yield_skipped_without_fabrication(self):
        specs = rc.load_app_specs()
        electron_spec = next(s for s in specs if s["id"] == "electron")
        probe = rc.probe_framework(
            electron_spec,
            which_fn=lambda _name: None,
            display_info={"available": False, "xvfb_run_available": False, "reason": "no display"},
        )
        self.assertFalse(probe["ready"])
        self.assertIn("missing toolchain(s)", probe["skip_reason"])
        self.assertIn("display unavailable", probe["skip_reason"])

    def test_probe_only_emits_schema_v3_with_explicit_skips(self):
        report = rc.run_competitors(probe_only=True)
        self.assertEqual(report["schema_version"], "3.0.0")
        self.assertEqual(len(report["frameworks"]), 5)
        for fw in report["frameworks"]:
            self.assertEqual(fw["status"], "skipped")
            self.assertIsNone(fw["measurement"])
            self.assertTrue(fw["skip_reason"])
        md = rc.render_competitors_markdown(report)
        self.assertIn("`vulpi-minimal`", md)
        self.assertIn("`skipped`", md)


if __name__ == "__main__":
    unittest.main()
