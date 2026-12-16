#!/usr/bin/env python3
"""GUI benchmark mode for long-running windowed applications.

`bench.py` measures spawn-to-exit wall time, which cannot time an app that keeps
running after its window appears. This module measures what a user perceives:

  - time-to-window-mapped   (spawn -> first mapped top-level window of the app)
  - time-to-content-stable  (spawn -> first frame of the final, unchanging content)
  - idle CPU over a sampling window (whole process tree, percent of one core)
  - process-tree PSS/RSS over time (reuses ``bench.collect_linux_process_tree``)
  - cold vs warm runs (fresh profile + page-cache eviction vs reused profile)
  - median and p95 via ``bench.percentile`` / ``bench.summarize_latencies``
  - optional page-level IPC round-trip micro benchmark (line protocol, see below)

Stdlib only. Window probing is pluggable; X11 (run under Xvfb) and Wayland
(swaymsg/hyprctl/wayland-info + grim/weston-screenshooter) are implemented.

Usage:
    xvfb-run -a python3 gui_bench.py /path/to/app --runs 10 --idle-seconds 30 \\
        --label my-app --output results/my-app-gui.json

IPC micro benchmark line protocol: the app (or a helper command passed through
``--ipc-cmd``) prints lines of the form ``ipc_rtt_us=<float>`` to stdout, one per
page -> native -> page round trip. Only those lines are consumed.

Caveats are recorded in every report (``caveats`` key) and in README.md.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any, Callable, Protocol

import bench

GUI_SCHEMA_VERSION = "3.0.0"

CAVEATS = [
    "Software rendering under Xvfb: timings exclude GPU compositing and are not "
    "representative of a hardware-accelerated desktop.",
    "Shared system WebKit libraries are charged fully in PSS when only one process "
    "maps them; PSS comparisons between system-webview and bundled-engine apps "
    "are therefore not like for like.",
    "Page-cache eviction uses posix_fadvise(DONTNEED) on the binary and its shared "
    "libraries. It is not a full cache drop (no root, no drop_caches); dentries, "
    "inodes and unrelated mappings stay cached.",
    "Small samples: with n < 20, p95 equals or is close to the maximum. Treat "
    "p95 as indicative only and keep the raw samples.",
    "Content stability is detected by frame hashing at a fixed poll interval; "
    "results are quantised to that interval and include capture overhead.",
]


# ---------------------------------------------------------------------------
# Pure aggregation helpers (unit tested)
# ---------------------------------------------------------------------------


def find_stable_time(
    frames: list[tuple[float, str]], stable_for_s: float
) -> float | None:
    """Return the timestamp at which content became stable.

    ``frames`` is a time-ordered list of ``(t_seconds, frame_hash)``. Content is
    stable when the same hash is observed continuously for at least
    ``stable_for_s``. The returned time is the first frame of that run, i.e. when
    the content reached its final state, not when stability was confirmed.
    Returns ``None`` if no run is long enough.
    """
    run_start: float | None = None
    run_hash: str | None = None
    for t, h in frames:
        if h != run_hash:
            run_hash = h
            run_start = t
        if run_start is not None and t - run_start >= stable_for_s:
            return run_start
    return None


def cpu_percent_from_ticks(
    samples: list[tuple[float, int]], clk_tck: int
) -> dict[str, Any]:
    """Average CPU use (percent of one core) from ``(t_seconds, total_ticks)`` samples.

    Tick totals can drop when a child exits; only positive deltas are summed so a
    vanishing helper never produces negative CPU time.
    """
    if len(samples) < 2 or clk_tck <= 0:
        return {"status": "insufficient_samples", "n": len(samples), "cpu_percent": None}
    used = 0
    for (_, a), (_, b) in zip(samples, samples[1:]):
        used += max(0, b - a)
    wall = samples[-1][0] - samples[0][0]
    if wall <= 0:
        return {"status": "insufficient_samples", "n": len(samples), "cpu_percent": None}
    return {
        "status": "ok",
        "n": len(samples),
        "window_s": round(wall, 3),
        "cpu_seconds": round(used / clk_tck, 4),
        "cpu_percent": round(100.0 * (used / clk_tck) / wall, 3),
    }


def parse_stat_cpu_ticks(stat_text: str) -> int | None:
    """utime + stime (clock ticks) from /proc/<pid>/stat, robust to ')' in comm."""
    rparen = stat_text.rfind(")")
    if rparen == -1:
        return None
    rest = stat_text[rparen + 1 :].split()
    # rest[0] is state (field 3); utime/stime are fields 14/15 -> rest[11], rest[12].
    if len(rest) < 13:
        return None
    try:
        return int(rest[11]) + int(rest[12])
    except ValueError:
        return None


def tree_cpu_ticks(root_pid: int, proc_root: Path = Path("/proc")) -> int | None:
    """Total utime+stime ticks of root and all descendants, or None if root is gone."""
    children: dict[int, list[int]] = {}
    ticks: dict[int, int] = {}
    try:
        entries = list(proc_root.iterdir())
    except OSError:
        return None
    for entry in entries:
        if not entry.name.isdigit():
            continue
        try:
            text = (entry / "stat").read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        parsed = bench.parse_proc_stat(text)
        t = parse_stat_cpu_ticks(text)
        if parsed is None or t is None:
            continue
        pid, ppid, _ = parsed
        children.setdefault(ppid, []).append(pid)
        ticks[pid] = t
    if root_pid not in ticks:
        return None
    return sum(ticks.get(p, 0) for p in bench._descendant_pids(root_pid, children))


def summarize_memory_series(
    samples: list[tuple[float, int | None, int | None]],
) -> dict[str, Any]:
    """Summarise ``(t_seconds, pss_kb, rss_kb)`` samples into MiB statistics."""

    def stats(vals_kb: list[int]) -> dict[str, Any]:
        if not vals_kb:
            return {"n": 0, "min_mib": None, "median_mib": None, "p95_mib": None, "peak_mib": None}
        mib = [v / 1024.0 for v in vals_kb]
        s = sorted(mib)
        n = len(s)
        med = s[n // 2] if n % 2 else (s[n // 2 - 1] + s[n // 2]) / 2
        return {
            "n": n,
            "min_mib": round(s[0], 3),
            "median_mib": round(med, 3),
            "p95_mib": round(bench.percentile(mib, 95), 3),
            "peak_mib": round(s[-1], 3),
        }

    pss = [p for _, p, _ in samples if p is not None]
    rss = [r for _, _, r in samples if r is not None]
    return {
        "pss": stats(pss),
        "rss": stats(rss),
        "series": [
            {"t_s": round(t, 3), "pss_kb": p, "rss_kb": r} for t, p, r in samples
        ],
    }


def parse_ipc_rtt_lines(text: str) -> list[float]:
    """Extract ``ipc_rtt_us=<float>`` samples (microseconds) from process output."""
    out: list[float] = []
    for m in re.finditer(r"^ipc_rtt_us=([0-9]+(?:\.[0-9]+)?)\s*$", text, re.MULTILINE):
        out.append(float(m.group(1)))
    return out


def summarize_ipc_rtt(samples_us: list[float]) -> dict[str, Any]:
    """Distribution of round-trip times; reports ms via ``summarize_latencies``."""
    if not samples_us:
        return {"status": "no_samples", **bench.summarize_latencies([])}
    return {
        "status": "ok",
        **bench.summarize_latencies([v / 1_000_000.0 for v in samples_us]),
    }


def summarize_runs(
    mapped_s: list[float], stable_s: list[float], failures: int
) -> dict[str, Any]:
    return {
        "time_to_window_mapped": bench.summarize_latencies(mapped_s),
        "time_to_content_stable": bench.summarize_latencies(stable_s),
        "successful_runs": len(mapped_s),
        "failed_runs": failures,
    }


# ---------------------------------------------------------------------------
# Cache eviction (documented as "not a full cache drop")
# ---------------------------------------------------------------------------


def parse_ldd_paths(ldd_output: str) -> list[str]:
    """Absolute library paths from ``ldd`` output."""
    paths: list[str] = []
    for line in ldd_output.splitlines():
        m = re.search(r"=>\s+(/\S+)", line) or re.match(r"\s*(/\S+)\s+\(0x", line)
        if m:
            paths.append(m.group(1))
    return paths


def evict_file_cache(paths: list[str]) -> dict[str, Any]:
    """Ask the kernel to drop clean cached pages of ``paths`` (best effort).

    Uses ``posix_fadvise(POSIX_FADV_DONTNEED)``. This does not drop dentries or
    inodes and cannot evict pages that are mapped and in use elsewhere.
    """
    fadvise = getattr(os, "posix_fadvise", None)
    dontneed = getattr(os, "POSIX_FADV_DONTNEED", None)
    if fadvise is None or dontneed is None:
        return {"status": "unsupported", "evicted_files": 0, "full_cache_drop": False}
    done = 0
    for p in paths:
        try:
            fd = os.open(p, os.O_RDONLY)
        except OSError:
            continue
        try:
            fadvise(fd, 0, 0, dontneed)
            done += 1
        except OSError:
            pass
        finally:
            os.close(fd)
    return {"status": "ok", "evicted_files": done, "full_cache_drop": False}


def binary_dependency_paths(binary: str) -> list[str]:
    paths = [binary]
    if shutil.which("ldd"):
        try:
            res = subprocess.run(
                ["ldd", binary], capture_output=True, text=True, timeout=10, check=False
            )
            paths.extend(parse_ldd_paths(res.stdout))
        except (OSError, subprocess.SubprocessError):
            pass
    return paths


# ---------------------------------------------------------------------------
# Window probes
# ---------------------------------------------------------------------------


class WindowProbe(Protocol):
    name: str

    def available(self) -> str | None:
        """Return None if usable, else a skip reason."""

    def find_window(self, pids: list[int]) -> str | None:
        """Return an id of a mapped (viewable) top-level window of ``pids``."""

    def frame_hash(self, window_id: str) -> str | None:
        """Return a hash of the current window contents, or None on failure."""


Runner = Callable[[list[str]], "subprocess.CompletedProcess[bytes]"]


def _default_runner(cmd: list[str]) -> "subprocess.CompletedProcess[bytes]":
    return subprocess.run(cmd, capture_output=True, timeout=10, check=False)


class X11Probe:
    """Window probe using ``xdotool`` (mapped check) and ImageMagick ``import`` (frames)."""

    name = "x11"

    def __init__(self, runner: Runner = _default_runner, env: dict[str, str] | None = None):
        self._run = runner
        self._env = env

    def available(self) -> str | None:
        if not os.environ.get("DISPLAY"):
            return "DISPLAY is not set (run under Xvfb, e.g. xvfb-run -a)"
        for tool in ("xdotool", "import"):
            if shutil.which(tool) is None:
                return f"required tool not found on PATH: {tool}"
        return None

    def find_window(self, pids: list[int]) -> str | None:
        for pid in pids:
            try:
                res = self._run(["xdotool", "search", "--onlyvisible", "--pid", str(pid)])
            except (OSError, subprocess.SubprocessError):
                return None
            ids = res.stdout.decode("utf-8", "replace").split()
            if res.returncode == 0 and ids:
                return ids[-1]
        return None

    def frame_hash(self, window_id: str) -> str | None:
        try:
            res = self._run(["import", "-silent", "-window", window_id, "-depth", "8", "rgb:-"])
        except (OSError, subprocess.SubprocessError):
            return None
        if res.returncode != 0 or not res.stdout:
            return None
        return hashlib.sha256(res.stdout).hexdigest()


class WaylandProbe:
    """Window probe for Wayland sessions (``swaymsg``/``hyprctl``/``wayland-info`` + ``grim``).

    Supports compositor-specific window geometry discovery via ``swaymsg`` or
    ``hyprctl`` paired with ``grim -g``, and headless single-app compositor
    sessions (e.g. ``weston --backend=headless-backend.so``, ``labwc``, ``cage``)
    via ``wayland-info``/``weston-info``/``wlr-randr`` + full-output ``grim``.
    Reports a clean skip reason whenever ``WAYLAND_DISPLAY`` or required tools
    are unavailable.
    """

    name = "wayland"

    def __init__(
        self,
        runner: Runner = _default_runner,
        env: dict[str, str] | None = None,
        which_fn: Callable[[str], str | None] = shutil.which,
        pid_exists_fn: Callable[[int], bool] | None = None,
    ):
        self._run = runner
        self._env = env
        self._which = which_fn
        self._pid_exists = pid_exists_fn or (lambda pid: (Path("/proc") / str(pid)).exists())
        self._window_geoms: dict[str, str] = {}

    def _environ(self) -> dict[str, str]:
        return self._env if self._env is not None else dict(os.environ)

    def _compositor_tool(self) -> str | None:
        for tool in ("swaymsg", "hyprctl", "wayland-info", "weston-info", "wlr-randr"):
            if self._which(tool) is not None:
                return tool
        return None

    def _capture_tool(self) -> str | None:
        for tool in ("grim", "weston-screenshooter"):
            if self._which(tool) is not None:
                return tool
        return None

    def available(self) -> str | None:
        env = self._environ()
        wd = env.get("WAYLAND_DISPLAY", "").strip()
        if not wd:
            return (
                "WAYLAND_DISPLAY is not set (launch under a Wayland compositor such as "
                "weston --backend=headless-backend.so, labwc, or sway)"
            )
        xdg_runtime = env.get("XDG_RUNTIME_DIR", "").strip()
        if xdg_runtime and Path(xdg_runtime).is_dir() and not Path(wd).is_absolute():
            if not (Path(xdg_runtime) / wd).exists():
                return f"Wayland socket {wd!r} does not exist under XDG_RUNTIME_DIR={xdg_runtime}"
        if self._capture_tool() is None:
            return "required Wayland capture tool not found on PATH: grim (or weston-screenshooter)"
        if self._compositor_tool() is None:
            return (
                "required Wayland compositor query tool not found on PATH: "
                "swaymsg, hyprctl, wayland-info, weston-info, or wlr-randr"
            )
        return None

    @staticmethod
    def _find_sway_node(node: dict[str, Any], pid_set: set[int]) -> dict[str, Any] | None:
        pid = node.get("pid")
        rect = node.get("rect") or {}
        if (
            isinstance(pid, int)
            and pid in pid_set
            and (node.get("visible") is True or (rect.get("width", 0) > 0 and rect.get("height", 0) > 0))
        ):
            return node
        for key in ("nodes", "floating_nodes"):
            for child in node.get(key) or []:
                if isinstance(child, dict):
                    found = WaylandProbe._find_sway_node(child, pid_set)
                    if found is not None:
                        return found
        return None

    def find_window(self, pids: list[int]) -> str | None:
        pid_set = set(pids)
        if self._which("swaymsg") is not None:
            try:
                res = self._run(["swaymsg", "-t", "get_tree"])
            except (OSError, subprocess.SubprocessError):
                return None
            if res.returncode == 0 and res.stdout:
                try:
                    tree = json.loads(res.stdout.decode("utf-8", "replace"))
                    node = self._find_sway_node(tree, pid_set)
                    if node is not None:
                        rect = node.get("rect") or {}
                        wid = f"sway:{node.get('id', node.get('pid'))}"
                        w, h = int(rect.get("width", 0)), int(rect.get("height", 0))
                        if w > 0 and h > 0:
                            self._window_geoms[wid] = f"{int(rect.get('x', 0))},{int(rect.get('y', 0))} {w}x{h}"
                        return wid
                except (ValueError, TypeError):
                    return None
            return None

        if self._which("hyprctl") is not None:
            try:
                res = self._run(["hyprctl", "clients", "-j"])
            except (OSError, subprocess.SubprocessError):
                return None
            if res.returncode == 0 and res.stdout:
                try:
                    clients = json.loads(res.stdout.decode("utf-8", "replace"))
                    for client in clients:
                        if not isinstance(client, dict):
                            continue
                        if client.get("pid") in pid_set and client.get("mapped", True):
                            size = client.get("size") or [0, 0]
                            at = client.get("at") or [0, 0]
                            if len(size) >= 2 and size[0] > 0 and size[1] > 0:
                                wid = f"hypr:{client.get('address', client.get('pid'))}"
                                self._window_geoms[wid] = f"{int(at[0])},{int(at[1])} {int(size[0])}x{int(size[1])}"
                                return wid
                except (ValueError, TypeError):
                    return None
            return None

        info_tool = self._compositor_tool()
        if info_tool is None:
            return None
        try:
            res = self._run([info_tool])
        except (OSError, subprocess.SubprocessError):
            return None
        if res.returncode != 0:
            return None
        if any(self._pid_exists(pid) for pid in pids):
            return "wayland-output"
        return None

    def frame_hash(self, window_id: str) -> str | None:
        if self._which("grim") is not None:
            cmd = ["grim"]
            geom = self._window_geoms.get(window_id)
            if geom:
                cmd.extend(["-g", geom])
            cmd.extend(["-t", "ppm", "-"])
            try:
                res = self._run(cmd)
            except (OSError, subprocess.SubprocessError):
                return None
            if res.returncode != 0 or not res.stdout:
                return None
            return hashlib.sha256(res.stdout).hexdigest()

        if self._which("weston-screenshooter") is not None:
            try:
                with tempfile.TemporaryDirectory(prefix="wayland-shot-") as tmp_dir:
                    shot_env = self._environ()
                    shot_env["XDG_PICTURES_DIR"] = tmp_dir
                    proc = subprocess.run(
                        ["weston-screenshooter"],
                        cwd=tmp_dir,
                        env=shot_env,
                        capture_output=True,
                        timeout=10,
                        check=False,
                    )
                    if proc.returncode != 0:
                        return None
                    shots = sorted(Path(tmp_dir).glob("*.png"))
                    if not shots:
                        return None
                    return hashlib.sha256(shots[-1].read_bytes()).hexdigest()
            except (OSError, subprocess.SubprocessError):
                return None
        return None


PROBES: dict[str, Callable[[], WindowProbe]] = {"x11": X11Probe, "wayland": WaylandProbe}


# ---------------------------------------------------------------------------
# Runners
# ---------------------------------------------------------------------------


def _tree_pids(root_pid: int) -> list[int]:
    out = [root_pid]
    snap = bench.collect_linux_process_tree(root_pid)
    for p in snap.get("processes", []):
        pid = p.get("pid")
        if isinstance(pid, int) and pid not in out:
            out.append(pid)
    return out


def measure_one_launch(
    binary: str,
    args: list[str],
    probe: WindowProbe,
    env: dict[str, str],
    stable_for_s: float = 0.5,
    poll_interval_s: float = 0.05,
    timeout_s: float = 30.0,
) -> dict[str, Any]:
    """Launch once; time window-mapped and content-stable; return plus the live proc."""
    start = time.perf_counter()
    proc = subprocess.Popen(
        [binary, *args], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=env
    )
    mapped_at: float | None = None
    window_id: str | None = None
    frames: list[tuple[float, str]] = []
    stable_at: float | None = None
    try:
        while time.perf_counter() - start < timeout_s:
            if proc.poll() is not None:
                return {"status": "exited", "exit_code": proc.returncode, "pid": proc.pid}
            now = time.perf_counter() - start
            if window_id is None:
                window_id = probe.find_window(_tree_pids(proc.pid))
                if window_id is not None:
                    mapped_at = now
            if window_id is not None:
                h = probe.frame_hash(window_id)
                if h is not None:
                    frames.append((time.perf_counter() - start, h))
                    stable_at = find_stable_time(frames, stable_for_s)
                    if stable_at is not None:
                        break
            time.sleep(poll_interval_s)
    except BaseException:
        terminate(proc)
        raise
    if mapped_at is None or stable_at is None:
        terminate(proc)
        return {"status": "timeout", "pid": proc.pid, "mapped_s": mapped_at}
    return {
        "status": "ok",
        "pid": proc.pid,
        "proc": proc,
        "mapped_s": mapped_at,
        "stable_s": stable_at,
    }


def terminate(proc: subprocess.Popen) -> None:
    if proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()


def sample_idle_and_memory(
    proc: subprocess.Popen,
    seconds: float,
    interval_s: float = 1.0,
) -> dict[str, Any]:
    """Sample tree CPU ticks and PSS/RSS for ``seconds`` while the app idles."""
    clk = os.sysconf("SC_CLK_TCK")
    cpu: list[tuple[float, int]] = []
    mem: list[tuple[float, int | None, int | None]] = []
    t0 = time.perf_counter()
    while time.perf_counter() - t0 < seconds and proc.poll() is None:
        t = time.perf_counter() - t0
        ticks = tree_cpu_ticks(proc.pid)
        if ticks is not None:
            cpu.append((t, ticks))
        snap = bench.collect_linux_process_tree(proc.pid)
        if snap.get("total_rss_kb") is not None:
            mem.append((t, snap.get("total_pss_kb"), snap.get("total_rss_kb")))
        time.sleep(interval_s)
    return {
        "idle_cpu": cpu_percent_from_ticks(cpu, clk),
        "memory": summarize_memory_series(mem),
    }


def measure_ipc_roundtrip(cmd: list[str], timeout_s: float = 60.0) -> dict[str, Any]:
    """Run an IPC probe command and aggregate its ``ipc_rtt_us=`` lines."""
    try:
        res = subprocess.run(
            cmd, capture_output=True, text=True, timeout=timeout_s, check=False
        )
    except (OSError, subprocess.SubprocessError) as exc:
        return {"status": "error", "reason": str(exc), **bench.summarize_latencies([])}
    out = summarize_ipc_rtt(parse_ipc_rtt_lines(res.stdout))
    out["command_exit_code"] = res.returncode
    return out


def _fresh_env(profile_dir: Path, base: dict[str, str]) -> dict[str, str]:
    env = dict(base)
    env["HOME"] = str(profile_dir)
    env["XDG_CONFIG_HOME"] = str(profile_dir / "config")
    env["XDG_CACHE_HOME"] = str(profile_dir / "cache")
    env["XDG_DATA_HOME"] = str(profile_dir / "data")
    return env


def run_gui_benchmark(
    binary: str,
    extra_args: list[str],
    runs: int = 10,
    cold_runs: int = 3,
    idle_seconds: float = 30.0,
    stable_for_s: float = 0.5,
    display_server: str = "x11",
    label: str | None = None,
    ipc_cmd: list[str] | None = None,
) -> dict[str, Any]:
    probe = PROBES[display_server]()
    report: dict[str, Any] = {
        "schema_version": GUI_SCHEMA_VERSION,
        "mode": "gui",
        "label": label or Path(binary).name,
        "display_server": display_server,
        "caveats": CAVEATS,
        "environment": bench.collect_environment(),
    }
    reason = probe.available()
    if reason is None and not sys.platform.startswith("linux"):
        reason = "GUI mode currently supports Linux only"
    if reason is not None:
        report["status"] = "skipped"
        report["skip_reason"] = reason
        return report

    deps = binary_dependency_paths(binary)
    base_env = dict(os.environ)
    modes: dict[str, Any] = {}
    idle: dict[str, Any] = {}
    for mode, count in (("cold", cold_runs), ("warm", runs)):
        mapped: list[float] = []
        stable: list[float] = []
        failures = 0
        evictions: list[dict[str, Any]] = []
        shared_profile = Path(tempfile.mkdtemp(prefix="gui-bench-warm-"))
        try:
            if mode == "warm":
                # Unmeasured priming launch so caches and profile are populated.
                prime = measure_one_launch(
                    binary, extra_args, probe, _fresh_env(shared_profile, base_env), stable_for_s
                )
                if prime.get("proc") is not None:
                    terminate(prime["proc"])
            for i in range(count):
                if mode == "cold":
                    profile = Path(tempfile.mkdtemp(prefix="gui-bench-cold-"))
                    evictions.append(evict_file_cache(deps))
                else:
                    profile = shared_profile
                try:
                    res = measure_one_launch(
                        binary, extra_args, probe, _fresh_env(profile, base_env), stable_for_s
                    )
                    if res["status"] != "ok":
                        failures += 1
                        continue
                    mapped.append(res["mapped_s"])
                    stable.append(res["stable_s"])
                    if mode == "warm" and not idle and idle_seconds > 0:
                        idle = sample_idle_and_memory(res["proc"], idle_seconds)
                    terminate(res["proc"])
                finally:
                    if mode == "cold":
                        shutil.rmtree(profile, ignore_errors=True)
        finally:
            shutil.rmtree(shared_profile, ignore_errors=True)
        modes[mode] = summarize_runs(mapped, stable, failures)
        if evictions:
            modes[mode]["cache_eviction"] = {
                "method": "posix_fadvise(DONTNEED) on binary and ldd libraries",
                "full_cache_drop": False,
                "per_run": evictions,
            }

    report["status"] = "ok" if any(m["successful_runs"] for m in modes.values()) else "failed"
    report["startup"] = modes
    report["idle"] = idle
    if ipc_cmd:
        report["ipc_roundtrip"] = measure_ipc_roundtrip(ipc_cmd)
    return report


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("binary", help="GUI executable to measure")
    ap.add_argument("--runs", type=int, default=10, help="Warm measured launches")
    ap.add_argument("--cold-runs", type=int, default=3, help="Cold launches (fresh profile + eviction)")
    ap.add_argument("--idle-seconds", type=float, default=30.0, help="Idle CPU/memory sampling window (30-60 s recommended)")
    ap.add_argument("--stable-ms", type=int, default=500, help="Unchanged-frame duration that counts as stable")
    ap.add_argument("--display-server", choices=sorted(PROBES), default="x11")
    ap.add_argument("--ipc-cmd", default=None, help="Command printing ipc_rtt_us=<float> lines (shell-split)")
    ap.add_argument("--label", default=None)
    ap.add_argument("--output", default=None, help="Write JSON report to this path")
    raw = list(sys.argv[1:] if argv is None else argv)
    extra: list[str] = []
    if "--" in raw:
        i = raw.index("--")
        raw, extra = raw[:i], raw[i + 1 :]
    a = ap.parse_args(raw)
    binary = str(Path(a.binary).resolve())
    if not os.path.isfile(binary) or not os.access(binary, os.X_OK):
        ap.error(f"binary not executable: {binary}")
    report = run_gui_benchmark(
        binary,
        extra,
        runs=a.runs,
        cold_runs=a.cold_runs,
        idle_seconds=a.idle_seconds,
        stable_for_s=a.stable_ms / 1000.0,
        display_server=a.display_server,
        label=a.label,
        ipc_cmd=shlex.split(a.ipc_cmd) if a.ipc_cmd else None,
    )
    text = json.dumps(report, indent=2, allow_nan=False)
    print(text)
    if a.output:
        out = Path(a.output)
        out.parent.mkdir(parents=True, exist_ok=True)
        out.write_text(text + "\n", encoding="utf-8")
    return 1 if report.get("status") == "failed" else 0


if __name__ == "__main__":
    raise SystemExit(main())
