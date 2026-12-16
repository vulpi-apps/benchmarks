#!/usr/bin/env python3
"""Unit tests for the aggregation code in gui_bench.py (no display required)."""

from __future__ import annotations

import sys
import tempfile
import unittest
from pathlib import Path

REPO_DIR = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO_DIR))

import gui_bench as gb  # noqa: E402


class StableTimeTests(unittest.TestCase):
    def test_returns_start_of_final_run(self):
        frames = [(0.1, "a"), (0.2, "b"), (0.3, "c"), (0.4, "c"), (0.5, "c"), (0.9, "c")]
        self.assertEqual(gb.find_stable_time(frames, 0.5), 0.3)

    def test_none_when_never_stable(self):
        frames = [(0.1, "a"), (0.2, "b"), (0.3, "a"), (0.4, "b")]
        self.assertIsNone(gb.find_stable_time(frames, 0.2))

    def test_none_for_empty(self):
        self.assertIsNone(gb.find_stable_time([], 0.5))

    def test_flicker_resets_run(self):
        frames = [(0.0, "a"), (0.3, "a"), (0.4, "b"), (0.6, "a"), (1.2, "a")]
        self.assertEqual(gb.find_stable_time(frames, 0.5), 0.6)


class CpuTests(unittest.TestCase):
    def test_parse_stat_ticks_with_parens_in_comm(self):
        stat = "42 (we)ird (x)) S 1 42 42 0 -1 4194560 100 0 0 0 7 3 0 0 20 0 1 0 5 1000 100"
        self.assertEqual(gb.parse_stat_cpu_ticks(stat), 10)

    def test_parse_stat_ticks_malformed(self):
        self.assertIsNone(gb.parse_stat_cpu_ticks("garbage"))
        self.assertIsNone(gb.parse_stat_cpu_ticks("1 (a) S 1"))

    def test_cpu_percent(self):
        samples = [(0.0, 100), (5.0, 150), (10.0, 200)]
        r = gb.cpu_percent_from_ticks(samples, 100)
        self.assertEqual(r["status"], "ok")
        self.assertEqual(r["cpu_seconds"], 1.0)
        self.assertEqual(r["cpu_percent"], 10.0)

    def test_cpu_ignores_negative_deltas_from_exited_children(self):
        samples = [(0.0, 100), (1.0, 200), (2.0, 150), (3.0, 160)]
        r = gb.cpu_percent_from_ticks(samples, 100)
        self.assertEqual(r["cpu_seconds"], 1.1)

    def test_cpu_insufficient(self):
        self.assertEqual(gb.cpu_percent_from_ticks([(0.0, 1)], 100)["status"], "insufficient_samples")

    def test_tree_cpu_ticks_from_fake_proc(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)

            def mk(pid, ppid, u, s):
                (root / str(pid)).mkdir()
                (root / str(pid) / "stat").write_text(
                    f"{pid} (app) S {ppid} 1 1 0 -1 0 0 0 0 0 {u} {s} 0 0 20 0 1 0 1 1 1\n"
                )

            mk(10, 1, 5, 5)
            mk(11, 10, 2, 1)
            mk(99, 1, 1000, 1000)  # unrelated
            self.assertEqual(gb.tree_cpu_ticks(10, root), 13)
            self.assertIsNone(gb.tree_cpu_ticks(12345, root))


class MemoryTests(unittest.TestCase):
    def test_series_summary(self):
        samples = [(0.0, 1024, 2048), (1.0, 2048, 4096), (2.0, 3072, 6144), (3.0, None, 8192)]
        r = gb.summarize_memory_series(samples)
        self.assertEqual(r["pss"]["n"], 3)
        self.assertEqual(r["pss"]["peak_mib"], 3.0)
        self.assertEqual(r["pss"]["median_mib"], 2.0)
        self.assertEqual(r["pss"]["p95_mib"], 3.0)
        self.assertEqual(r["rss"]["n"], 4)
        self.assertEqual(r["rss"]["median_mib"], 5.0)
        self.assertEqual(len(r["series"]), 4)

    def test_empty(self):
        r = gb.summarize_memory_series([])
        self.assertEqual(r["pss"]["n"], 0)
        self.assertIsNone(r["pss"]["peak_mib"])


class IpcTests(unittest.TestCase):
    def test_parse_lines_ignores_noise(self):
        text = "hello\nipc_rtt_us=120.5\nipc_rtt_us=80\nipc_rtt_us=abc\nxipc_rtt_us=1\n"
        self.assertEqual(gb.parse_ipc_rtt_lines(text), [120.5, 80.0])

    def test_summary_in_ms(self):
        r = gb.summarize_ipc_rtt([1000.0, 2000.0, 3000.0])
        self.assertEqual(r["status"], "ok")
        self.assertEqual(r["median_ms"], 2.0)
        self.assertEqual(r["p95_ms"], 3.0)

    def test_no_samples(self):
        self.assertEqual(gb.summarize_ipc_rtt([])["status"], "no_samples")


class RunSummaryTests(unittest.TestCase):
    def test_median_and_p95_use_bench_percentile(self):
        mapped = [0.1 * i for i in range(1, 21)]
        r = gb.summarize_runs(mapped, mapped, 2)
        m = r["time_to_window_mapped"]
        self.assertEqual(m["n"], 20)
        self.assertEqual(m["p95_ms"], 1900.0)
        self.assertEqual(m["median_ms"], 1050.0)
        self.assertEqual(r["failed_runs"], 2)


class CacheTests(unittest.TestCase):
    def test_parse_ldd(self):
        out = (
            "\tlinux-vdso.so.1 (0x00007ffc)\n"
            "\tlibc.so.6 => /usr/lib/libc.so.6 (0x00007f)\n"
            "\tlibmissing.so => not found\n"
            "\t/lib64/ld-linux-x86-64.so.2 (0x00007f)\n"
        )
        self.assertEqual(gb.parse_ldd_paths(out), ["/usr/lib/libc.so.6", "/lib64/ld-linux-x86-64.so.2"])

    def test_evict_reports_not_full_drop(self):
        with tempfile.NamedTemporaryFile() as f:
            f.write(b"x" * 4096)
            f.flush()
            r = gb.evict_file_cache([f.name, "/nonexistent/path"])
        self.assertFalse(r["full_cache_drop"])
        if r["status"] == "ok":
            self.assertEqual(r["evicted_files"], 1)


class ProbeTests(unittest.TestCase):
    def test_x11_probe_with_fake_runner(self):
        import subprocess

        calls = []

        def runner(cmd):
            calls.append(cmd[0])
            if cmd[0] == "xdotool":
                return subprocess.CompletedProcess(cmd, 0, b"11\n22\n", b"")
            return subprocess.CompletedProcess(cmd, 0, b"pixels", b"")

        p = gb.X11Probe(runner=runner)
        self.assertEqual(p.find_window([5]), "22")
        h1 = p.frame_hash("22")
        self.assertEqual(h1, p.frame_hash("22"))
        self.assertEqual(calls, ["xdotool", "import", "import"])

    def test_wayland_skips_cleanly_when_display_or_tools_missing(self):
        p_no_disp = gb.WaylandProbe(env={}, which_fn=lambda name: f"/usr/bin/{name}")
        reason = p_no_disp.available()
        self.assertIsNotNone(reason)
        self.assertIn("WAYLAND_DISPLAY", reason)

        p_no_capture = gb.WaylandProbe(
            env={"WAYLAND_DISPLAY": "wayland-1"},
            which_fn=lambda name: "/usr/bin/swaymsg" if name == "swaymsg" else None,
        )
        self.assertIn("grim", p_no_capture.available())

        p_no_comp = gb.WaylandProbe(
            env={"WAYLAND_DISPLAY": "wayland-1"},
            which_fn=lambda name: "/usr/bin/grim" if name == "grim" else None,
        )
        self.assertIn("swaymsg", p_no_comp.available())

        # Default PROBES['wayland'] inside run_gui_benchmark returns status=skipped cleanly when unavailable.
        orig_wayland = gb.PROBES["wayland"]
        gb.PROBES["wayland"] = lambda: gb.WaylandProbe(env={})
        try:
            rep = gb.run_gui_benchmark("/bin/true", [], runs=1, cold_runs=1, idle_seconds=0, display_server="wayland")
            self.assertEqual(rep["status"], "skipped")
            self.assertEqual(rep["display_server"], "wayland")
            self.assertIn("WAYLAND_DISPLAY", rep["skip_reason"])
        finally:
            gb.PROBES["wayland"] = orig_wayland

    def test_wayland_probe_swaymsg_and_grim(self):
        import json
        import subprocess

        calls = []
        tree = {
            "id": 1,
            "nodes": [
                {
                    "id": 42,
                    "pid": 999,
                    "visible": True,
                    "rect": {"x": 10, "y": 20, "width": 800, "height": 600},
                }
            ],
        }

        def which(name):
            return f"/usr/bin/{name}" if name in ("swaymsg", "grim") else None

        def runner(cmd):
            calls.append(cmd)
            if cmd[0] == "swaymsg":
                return subprocess.CompletedProcess(cmd, 0, json.dumps(tree).encode("utf-8"), b"")
            return subprocess.CompletedProcess(cmd, 0, b"P6\n1 1\n255\n\x00\x00\x00", b"")

        p = gb.WaylandProbe(
            runner=runner,
            env={"WAYLAND_DISPLAY": "wayland-1"},
            which_fn=which,
        )
        self.assertIsNone(p.available())
        wid = p.find_window([999])
        self.assertEqual(wid, "sway:42")
        h1 = p.frame_hash(wid)
        self.assertIsNotNone(h1)
        self.assertEqual(h1, p.frame_hash(wid))
        self.assertEqual(calls[0], ["swaymsg", "-t", "get_tree"])
        self.assertEqual(calls[1], ["grim", "-g", "10,20 800x600", "-t", "ppm", "-"])

    def test_wayland_probe_hyprctl_and_generic_headless(self):
        import json
        import subprocess

        clients = [{"address": "0xabc", "pid": 555, "mapped": True, "at": [0, 0], "size": [400, 300]}]
        p_hypr = gb.WaylandProbe(
            runner=lambda cmd: subprocess.CompletedProcess(
                cmd, 0, json.dumps(clients).encode("utf-8") if cmd[0] == "hyprctl" else b"frame", b""
            ),
            env={"WAYLAND_DISPLAY": "wayland-1"},
            which_fn=lambda name: f"/usr/bin/{name}" if name in ("hyprctl", "grim") else None,
        )
        self.assertIsNone(p_hypr.available())
        wid = p_hypr.find_window([555])
        self.assertEqual(wid, "hypr:0xabc")
        self.assertIsNotNone(p_hypr.frame_hash(wid))

        p_generic = gb.WaylandProbe(
            runner=lambda cmd: subprocess.CompletedProcess(cmd, 0, b"ok", b""),
            env={"WAYLAND_DISPLAY": "wayland-0"},
            which_fn=lambda name: f"/usr/bin/{name}" if name in ("wayland-info", "grim") else None,
            pid_exists_fn=lambda pid: pid == 777,
        )
        self.assertIsNone(p_generic.available())
        self.assertIsNone(p_generic.find_window([888]))
        self.assertEqual(p_generic.find_window([777]), "wayland-output")
        self.assertIsNotNone(p_generic.frame_hash("wayland-output"))


class FailClosedTests(unittest.TestCase):
    def test_summarize_runs_counts_successes(self):
        r = gb.summarize_runs([0.1, 0.2], [0.3, 0.4], 1)
        self.assertEqual(r["successful_runs"], 2)
        self.assertEqual(r["failed_runs"], 1)

    def test_all_launches_failing_reports_failed(self):
        import os, tempfile

        with tempfile.TemporaryDirectory() as d:
            exe = os.path.join(d, "app")
            with open(exe, "w") as f:
                f.write("#!/bin/sh\nexit 1\n")
            os.chmod(exe, 0o755)

            class Probe:
                def available(self):
                    return None

                def find_window(self, pids):
                    return None

                def frame_hash(self, wid):
                    return None

            orig = gb.PROBES["x11"]
            gb.PROBES["x11"] = Probe
            try:
                if not sys.platform.startswith("linux"):
                    self.skipTest("linux only")
                rep = gb.run_gui_benchmark(exe, [], runs=1, cold_runs=1, idle_seconds=0)
            finally:
                gb.PROBES["x11"] = orig
            self.assertEqual(rep["status"], "failed")


if __name__ == "__main__":
    unittest.main()
