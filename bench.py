#!/usr/bin/env python3
"""Measure application startup latency, binary/bundle size, and process-tree PSS/RSS.

Stdlib only. Supports:
  - Cold vs warm startup latency distributions (min, p50/median, p95, max, mean, stdev)
  - Binary and optional bundle/installer artifact sizes + SHA-256
  - Process-tree memory measurement:
      * Linux: recursive /proc/<pid> descendant tree (root + WebKit/GPU/renderer children)
        reading /proc/<pid>/smaps_rollup (Pss/Rss) with clean fallback to
        /proc/<pid>/status (VmRSS) when smaps_rollup is restricted or unavailable
      * macOS: process-tree discovery via `ps` + `footprint` (with `ps` RSS fallback)
      * Windows: process-tree discovery via PowerShell CIM Win32_Process WorkingSetSize
      * Fast-exiting headless fallback: `/usr/bin/time -v` or `os.wait4` ru_maxrss
  - Schema v3.0.0 JSON output + honest Markdown summary report

Usage:
    python3 bench.py /path/to/binary [--runs 10] [--cold-runs 1] [--warmup 1]
                     [--label NAME] [--output results/out.json] [--md-out results/out.md]
                     [--installer path/to/bundle.deb] [-- arg...]
"""

from __future__ import annotations

import argparse
import ctypes
import hashlib
import json
import os
import platform
import re
import shutil
import statistics
import subprocess
import sys
import time
from collections import deque
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

SCHEMA_VERSION = "3.0.0"


# ---------------------------------------------------------------------------
# Statistics helpers
# ---------------------------------------------------------------------------


def percentile(values: list[float], pct: int) -> float:
    """Nearest-rank percentile for a non-empty sequence."""
    if not values:
        raise ValueError("percentile requires at least one value")
    s = sorted(values)
    k = max(1, -(-len(s) * pct // 100))  # ceil(n * pct / 100)
    return s[min(k, len(s)) - 1]


def summarize_latencies(values_sec: list[float]) -> dict[str, Any]:
    """Compute latency distribution summary in milliseconds, keeping raw samples."""
    if not values_sec:
        return {
            "n": 0,
            "min_ms": None,
            "p50_ms": None,
            "median_ms": None,
            "p95_ms": None,
            "max_ms": None,
            "mean_ms": None,
            "stdev_ms": None,
            "samples_ms": [],
        }
    ms = [v * 1000.0 for v in values_sec]
    med = statistics.median(ms)
    return {
        "n": len(ms),
        "min_ms": round(min(ms), 3),
        "p50_ms": round(med, 3),
        "median_ms": round(med, 3),
        "p95_ms": round(percentile(ms, 95), 3),
        "max_ms": round(max(ms), 3),
        "mean_ms": round(statistics.fmean(ms), 3),
        "stdev_ms": round(statistics.stdev(ms) if len(ms) > 1 else 0.0, 3),
        "samples_ms": [round(v, 3) for v in ms],
    }


# Keep legacy alias for callers importing `summarize`.
summarize = summarize_latencies


# ---------------------------------------------------------------------------
# Process-tree & memory parsers (testable on fixtures)
# ---------------------------------------------------------------------------


def parse_proc_stat(stat_text: str) -> tuple[int, int, str] | None:
    """Parse /proc/<pid>/stat into (pid, ppid, comm), handling spaces/parens in comm."""
    text = stat_text.strip()
    if not text:
        return None
    lparen = text.find("(")
    rparen = text.rfind(")")
    if lparen == -1 or rparen == -1 or rparen <= lparen:
        return None
    try:
        pid = int(text[:lparen].strip())
    except ValueError:
        return None
    comm = text[lparen + 1 : rparen]
    rest = text[rparen + 1 :].strip().split()
    # Field 0 after ')' is state, field 1 is ppid.
    if len(rest) < 2:
        return None
    try:
        ppid = int(rest[1])
    except ValueError:
        return None
    return pid, ppid, comm


def parse_smaps_rollup(text: str) -> dict[str, int]:
    """Parse /proc/<pid>/smaps_rollup KiB fields."""
    metrics: dict[str, int] = {}
    key_map = {
        "Rss": "rss_kb",
        "Pss": "pss_kb",
        "Pss_Anon": "pss_anon_kb",
        "Pss_File": "pss_file_kb",
        "Pss_Shmem": "pss_shmem_kb",
        "Private_Clean": "private_clean_kb",
        "Private_Dirty": "private_dirty_kb",
        "Shared_Clean": "shared_clean_kb",
        "Shared_Dirty": "shared_dirty_kb",
    }
    for line in text.splitlines():
        if ":" not in line:
            continue
        raw_key, raw_val = line.split(":", 1)
        mapped = key_map.get(raw_key.strip())
        if not mapped:
            continue
        parts = raw_val.strip().split()
        if not parts:
            continue
        try:
            val = int(parts[0])
        except ValueError:
            continue
        metrics[mapped] = val
    return metrics


def parse_proc_status_rss(text: str) -> int | None:
    """Parse VmRSS (KiB) from /proc/<pid>/status."""
    for line in text.splitlines():
        if line.startswith("VmRSS:"):
            parts = line.split(":", 1)[1].strip().split()
            if parts:
                try:
                    return int(parts[0])
                except ValueError:
                    return None
    return None


def _descendant_pids(root_pid: int, edges: dict[int, list[int]]) -> list[int]:
    """BFS traversal returning root_pid and all descendants in stable order."""
    seen: set[int] = set()
    order: list[int] = []
    queue: deque[int] = deque([root_pid])
    while queue:
        pid = queue.popleft()
        if pid in seen:
            continue
        seen.add(pid)
        order.append(pid)
        for child in sorted(edges.get(pid, [])):
            if child not in seen:
                queue.append(child)
    return order


def collect_linux_process_tree(
    root_pid: int, proc_root: Path = Path("/proc")
) -> dict[str, Any]:
    """Walk /proc/<pid> descendants and sum PSS/RSS via smaps_rollup (VmRSS fallback)."""
    proc_info: dict[int, tuple[int, str]] = {}
    children: dict[int, list[int]] = {}

    if not proc_root.exists():
        return {
            "status": "unavailable",
            "method": "linux_proc",
            "reason": f"{proc_root} does not exist",
            "process_count": 0,
            "processes": [],
            "total_pss_kb": None,
            "total_pss_mib": None,
            "total_rss_kb": None,
            "total_rss_mib": None,
            "pss_complete": False,
            "fallback_processes": 0,
        }

    try:
        entries = list(proc_root.iterdir())
    except OSError as exc:
        return {
            "status": "unavailable",
            "method": "linux_proc",
            "reason": str(exc),
            "process_count": 0,
            "processes": [],
            "total_pss_kb": None,
            "total_pss_mib": None,
            "total_rss_kb": None,
            "total_rss_mib": None,
            "pss_complete": False,
            "fallback_processes": 0,
        }

    for entry in entries:
        if not entry.name.isdigit():
            continue
        try:
            stat_text = (entry / "stat").read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        parsed = parse_proc_stat(stat_text)
        if parsed is None:
            continue
        pid, ppid, comm = parsed
        proc_info[pid] = (ppid, comm)
        children.setdefault(ppid, []).append(pid)

    if root_pid not in proc_info:
        return {
            "status": "exited",
            "method": "linux_proc_smaps_rollup",
            "reason": f"root pid {root_pid} not present in {proc_root}",
            "process_count": 0,
            "processes": [],
            "total_pss_kb": None,
            "total_pss_mib": None,
            "total_rss_kb": None,
            "total_rss_mib": None,
            "pss_complete": False,
            "fallback_processes": 0,
        }

    tree_pids = _descendant_pids(root_pid, children)
    processes: list[dict[str, Any]] = []
    pss_values: list[int] = []
    rss_values: list[int] = []
    fallback_count = 0

    for pid in tree_pids:
        ppid, comm = proc_info[pid]
        pdir = proc_root / str(pid)
        pss_kb: int | None = None
        rss_kb: int | None = None
        source = "unavailable"
        extra: dict[str, int] = {}

        try:
            rollup_text = (pdir / "smaps_rollup").read_text(
                encoding="utf-8", errors="replace"
            )
            rollup = parse_smaps_rollup(rollup_text)
            if "pss_kb" in rollup:
                pss_kb = rollup["pss_kb"]
                rss_kb = rollup.get("rss_kb")
                source = "smaps_rollup"
                for k in ("pss_anon_kb", "pss_file_kb", "pss_shmem_kb"):
                    if k in rollup:
                        extra[k] = rollup[k]
        except OSError:
            pass

        if source != "smaps_rollup":
            try:
                status_text = (pdir / "status").read_text(
                    encoding="utf-8", errors="replace"
                )
                vmrss = parse_proc_status_rss(status_text)
                if vmrss is not None:
                    rss_kb = vmrss
                    source = "status_vmrss"
                    fallback_count += 1
            except OSError:
                pass

        if source == "unavailable":
            continue

        if pss_kb is not None:
            pss_values.append(pss_kb)
        if rss_kb is not None:
            rss_values.append(rss_kb)

        proc_entry: dict[str, Any] = {
            "pid": pid,
            "ppid": ppid,
            "comm": comm,
            "pss_kb": pss_kb,
            "rss_kb": rss_kb,
            "source": source,
        }
        proc_entry.update(extra)
        processes.append(proc_entry)

    if not processes:
        return {
            "status": "restricted",
            "method": "linux_proc_smaps_rollup",
            "reason": "no readable smaps_rollup or status files in process tree",
            "process_count": 0,
            "processes": [],
            "total_pss_kb": None,
            "total_pss_mib": None,
            "total_rss_kb": None,
            "total_rss_mib": None,
            "pss_complete": False,
            "fallback_processes": 0,
        }

    total_pss_kb = sum(pss_values) if pss_values else None
    total_rss_kb = sum(rss_values) if rss_values else None
    pss_complete = len(pss_values) == len(processes) and fallback_count == 0
    if pss_complete:
        method = "linux_proc_smaps_rollup"
    elif pss_values:
        method = "linux_proc_smaps_rollup_with_status_fallback"
    else:
        method = "linux_proc_status_vmrss"

    return {
        "status": "ok",
        "method": method,
        "process_count": len(processes),
        "processes": processes,
        "total_pss_kb": total_pss_kb,
        "total_pss_mib": round(total_pss_kb / 1024.0, 3) if total_pss_kb is not None else None,
        "total_rss_kb": total_rss_kb,
        "total_rss_mib": round(total_rss_kb / 1024.0, 3) if total_rss_kb is not None else None,
        "pss_complete": pss_complete,
        "fallback_processes": fallback_count,
    }


def parse_macos_ps(text: str) -> list[dict[str, Any]]:
    """Parse `ps -axo pid=,ppid=,rss=,comm=` output (rss is KiB on macOS)."""
    rows: list[dict[str, Any]] = []
    for line in text.splitlines():
        stripped = line.strip()
        if not stripped:
            continue
        parts = stripped.split(None, 3)
        if len(parts) < 4:
            continue
        try:
            pid = int(parts[0])
            ppid = int(parts[1])
            rss_kb = int(parts[2])
        except ValueError:
            continue
        rows.append({"pid": pid, "ppid": ppid, "rss_kb": rss_kb, "comm": parts[3]})
    return rows


def parse_macos_footprint(text: str) -> int | None:
    """Parse macOS `footprint` output (text or JSON) and return footprint in KiB."""
    stripped = text.strip()
    if not stripped:
        return None
    if stripped.startswith("{"):
        try:
            data = json.loads(stripped)
            for key in ("footprint", "phys_footprint", "total_footprint"):
                if isinstance(data.get(key), (int, float)):
                    return int(data[key] // 1024)
        except json.JSONDecodeError:
            pass
    # Match lines like "phys_footprint: 24.5 MB" or "Footprint: 18432 KB"
    m = re.search(
        r"(?:phys_)?footprint:\s*([0-9]+(?:\.[0-9]+)?)\s*(B|KB|KiB|MB|MiB|GB|GiB)",
        stripped,
        re.IGNORECASE,
    )
    if not m:
        return None
    val = float(m.group(1))
    unit = m.group(2).lower()
    if unit == "b":
        return int(val // 1024)
    if unit in ("kb", "kib"):
        return int(round(val))
    if unit in ("mb", "mib"):
        return int(round(val * 1024))
    if unit in ("gb", "gib"):
        return int(round(val * 1024 * 1024))
    return None


def collect_macos_process_tree(root_pid: int) -> dict[str, Any]:
    """Walk macOS process tree via `ps` and optionally `footprint`."""
    try:
        ps_out = subprocess.run(
            ["ps", "-axo", "pid=,ppid=,rss=,comm="],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        return {
            "status": "unavailable",
            "method": "macos_ps_footprint",
            "reason": str(exc),
            "process_count": 0,
            "processes": [],
            "total_pss_kb": None,
            "total_pss_mib": None,
            "total_rss_kb": None,
            "total_rss_mib": None,
            "pss_complete": False,
            "fallback_processes": 0,
        }
    rows = parse_macos_ps(ps_out.stdout)
    by_pid = {r["pid"]: r for r in rows}
    if root_pid not in by_pid:
        return {
            "status": "exited",
            "method": "macos_ps_footprint",
            "reason": f"root pid {root_pid} exited",
            "process_count": 0,
            "processes": [],
            "total_pss_kb": None,
            "total_pss_mib": None,
            "total_rss_kb": None,
            "total_rss_mib": None,
            "pss_complete": False,
            "fallback_processes": 0,
        }
    children: dict[int, list[int]] = {}
    for r in rows:
        children.setdefault(r["ppid"], []).append(r["pid"])
    tree_pids = _descendant_pids(root_pid, children)
    footprint_bin = shutil.which("footprint")
    processes: list[dict[str, Any]] = []
    fp_values: list[int] = []
    rss_values: list[int] = []
    fallback_count = 0

    for pid in tree_pids:
        row = by_pid[pid]
        fp_kb: int | None = None
        source = "ps_rss"
        if footprint_bin:
            try:
                fp_res = subprocess.run(
                    [footprint_bin, "-p", str(pid)],
                    capture_output=True,
                    text=True,
                    timeout=5,
                    check=False,
                )
                if fp_res.returncode == 0:
                    fp_kb = parse_macos_footprint(fp_res.stdout)
                    if fp_kb is not None:
                        source = "footprint"
            except (OSError, subprocess.TimeoutExpired):
                pass
        if fp_kb is not None:
            fp_values.append(fp_kb)
        else:
            fallback_count += 1
        rss_values.append(row["rss_kb"])
        processes.append(
            {
                "pid": pid,
                "ppid": row["ppid"],
                "comm": Path(row["comm"]).name,
                "pss_kb": fp_kb,
                "rss_kb": row["rss_kb"],
                "source": source,
            }
        )

    total_fp = sum(fp_values) if fp_values else None
    total_rss = sum(rss_values) if rss_values else None
    complete = len(fp_values) == len(processes) and fallback_count == 0
    return {
        "status": "ok",
        "method": "macos_footprint" if complete else "macos_ps_rss",
        "process_count": len(processes),
        "processes": processes,
        "total_pss_kb": total_fp,
        "total_pss_mib": round(total_fp / 1024.0, 3) if total_fp is not None else None,
        "total_rss_kb": total_rss,
        "total_rss_mib": round(total_rss / 1024.0, 3) if total_rss is not None else None,
        "pss_complete": complete,
        "fallback_processes": fallback_count,
    }


def parse_windows_cim_processes(json_text: str) -> list[dict[str, Any]]:
    """Parse PowerShell Get-CimInstance Win32_Process JSON output."""
    stripped = json_text.strip()
    if not stripped:
        return []
    data = json.loads(stripped)
    items = data if isinstance(data, list) else [data]
    rows: list[dict[str, Any]] = []
    for item in items:
        if not isinstance(item, dict):
            continue
        try:
            pid = int(item["ProcessId"])
            ppid = int(item.get("ParentProcessId", 0))
        except (KeyError, TypeError, ValueError):
            continue
        ws_bytes = item.get("WorkingSetSize")
        priv_bytes = item.get("PrivatePageCount")
        rows.append(
            {
                "pid": pid,
                "ppid": ppid,
                "comm": str(item.get("Name") or ""),
                "rss_kb": int(ws_bytes) // 1024 if ws_bytes is not None else None,
                "private_kb": int(priv_bytes) // 1024 if priv_bytes is not None else None,
            }
        )
    return rows


def collect_windows_process_tree(root_pid: int) -> dict[str, Any]:
    """Walk Windows process tree via PowerShell Win32_Process WorkingSetSize."""
    ps_exe = shutil.which("powershell") or shutil.which("pwsh")
    if not ps_exe:
        return {
            "status": "unavailable",
            "method": "windows_cim",
            "reason": "powershell/pwsh not found",
            "process_count": 0,
            "processes": [],
            "total_pss_kb": None,
            "total_pss_mib": None,
            "total_rss_kb": None,
            "total_rss_mib": None,
            "pss_complete": False,
            "fallback_processes": 0,
        }
    cmd = (
        "Get-CimInstance Win32_Process | "
        "Select-Object ProcessId,ParentProcessId,Name,WorkingSetSize,PrivatePageCount | "
        "ConvertTo-Json -Compress"
    )
    try:
        res = subprocess.run(
            [ps_exe, "-NoProfile", "-Command", cmd],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
        rows = parse_windows_cim_processes(res.stdout)
    except (OSError, subprocess.TimeoutExpired, json.JSONDecodeError) as exc:
        return {
            "status": "unavailable",
            "method": "windows_cim",
            "reason": str(exc),
            "process_count": 0,
            "processes": [],
            "total_pss_kb": None,
            "total_pss_mib": None,
            "total_rss_kb": None,
            "total_rss_mib": None,
            "pss_complete": False,
            "fallback_processes": 0,
        }
    by_pid = {r["pid"]: r for r in rows}
    if root_pid not in by_pid:
        return {
            "status": "exited",
            "method": "windows_workingset64",
            "reason": f"root pid {root_pid} exited",
            "process_count": 0,
            "processes": [],
            "total_pss_kb": None,
            "total_pss_mib": None,
            "total_rss_kb": None,
            "total_rss_mib": None,
            "pss_complete": False,
            "fallback_processes": 0,
        }
    children: dict[int, list[int]] = {}
    for r in rows:
        children.setdefault(r["ppid"], []).append(r["pid"])
    tree_pids = _descendant_pids(root_pid, children)
    processes: list[dict[str, Any]] = []
    rss_values: list[int] = []
    priv_values: list[int] = []
    for pid in tree_pids:
        row = by_pid[pid]
        if row["rss_kb"] is not None:
            rss_values.append(row["rss_kb"])
        if row["private_kb"] is not None:
            priv_values.append(row["private_kb"])
        processes.append(
            {
                "pid": pid,
                "ppid": row["ppid"],
                "comm": row["comm"],
                "pss_kb": row["private_kb"],
                "rss_kb": row["rss_kb"],
                "source": "win32_workingset64",
            }
        )
    total_rss = sum(rss_values) if rss_values else None
    total_priv = sum(priv_values) if priv_values else None
    return {
        "status": "ok",
        "method": "windows_workingset64",
        "process_count": len(processes),
        "processes": processes,
        "total_pss_kb": total_priv,
        "total_pss_mib": round(total_priv / 1024.0, 3) if total_priv is not None else None,
        "total_rss_kb": total_rss,
        "total_rss_mib": round(total_rss / 1024.0, 3) if total_rss is not None else None,
        "pss_complete": False,
        "fallback_processes": len(processes),
        "note": "Windows reports PrivatePageCount/WorkingSet64 across the process tree (not Linux PSS).",
    }


def sample_process_tree(
    root_pid: int,
    platform_name: str | None = None,
    proc_root: Path = Path("/proc"),
) -> dict[str, Any]:
    """Dispatch process-tree memory measurement for the current or specified OS."""
    plat = platform_name or sys.platform
    if plat.startswith("linux"):
        return collect_linux_process_tree(root_pid, proc_root=proc_root)
    if plat == "darwin":
        return collect_macos_process_tree(root_pid)
    if plat in ("win32", "cygwin"):
        return collect_windows_process_tree(root_pid)
    return {
        "status": "unsupported",
        "method": f"unsupported:{plat}",
        "process_count": 0,
        "processes": [],
        "total_pss_kb": None,
        "total_pss_mib": None,
        "total_rss_kb": None,
        "total_rss_mib": None,
        "pss_complete": False,
        "fallback_processes": 0,
    }


# ---------------------------------------------------------------------------
# Startup & process-tree execution runners
# ---------------------------------------------------------------------------


def measure_startup(
    binary: str,
    args: list[str],
    runs: int,
    cold_runs: int = 1,
    warmup: int = 1,
    env: dict[str, str] | None = None,
) -> dict[str, Any]:
    """Measure cold and warm spawn-to-exit wall-clock latency distributions."""
    cold_samples: list[float] = []
    cold_codes: list[int] = []
    for _ in range(max(0, cold_runs)):
        start = time.perf_counter()
        proc = subprocess.Popen(
            [binary, *args],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            env=env,
        )
        code = proc.wait()
        cold_samples.append(time.perf_counter() - start)
        cold_codes.append(code)

    for _ in range(max(0, warmup)):
        subprocess.run(
            [binary, *args],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            env=env,
            check=False,
        )

    warm_samples: list[float] = []
    warm_codes: list[int] = []
    for _ in range(max(0, runs)):
        start = time.perf_counter()
        proc = subprocess.Popen(
            [binary, *args],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            env=env,
        )
        code = proc.wait()
        warm_samples.append(time.perf_counter() - start)
        warm_codes.append(code)

    return {
        "cold": summarize_latencies(cold_samples),
        "warm": summarize_latencies(warm_samples),
        "cold_exit_codes": cold_codes,
        "warm_exit_codes": warm_codes,
    }


def rss_via_gnu_time(
    binary: str, args: list[str], runs: int, env: dict[str, str] | None = None
) -> list[int]:
    """Measure direct-child max RSS via `/usr/bin/time -v`."""
    samples_kb: list[int] = []
    for _ in range(runs):
        p = subprocess.run(
            ["/usr/bin/time", "-v", binary, *args],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            text=True,
            env=env,
            check=False,
        )
        for line in p.stderr.splitlines():
            if "Maximum resident set size" in line:
                samples_kb.append(int(line.rsplit(":", 1)[1].strip()))
    return samples_kb


def rss_via_wait4(
    binary: str, args: list[str], runs: int, env: dict[str, str] | None = None
) -> list[int]:
    """Measure direct-child max RSS via POSIX os.wait4 ru_maxrss."""
    if not hasattr(os, "wait4") or not hasattr(os, "fork"):
        return []
    samples_kb: list[int] = []
    for _ in range(runs):
        pid = os.fork()
        if pid == 0:
            devnull = os.open(os.devnull, os.O_WRONLY)
            os.dup2(devnull, 1)
            os.dup2(devnull, 2)
            try:
                if env is not None:
                    os.execve(binary, [binary, *args], env)
                else:
                    os.execv(binary, [binary, *args])
            except OSError:
                os._exit(127)
        _, status, ru = os.wait4(pid, 0)
        if not os.WIFEXITED(status) or os.WEXITSTATUS(status) != 0:
            raise RuntimeError(f"binary exited abnormally during RSS run: status={status}")
        samples_kb.append(ru.ru_maxrss // 1024 if sys.platform == "darwin" else ru.ru_maxrss)
    return samples_kb


def measure_rss_direct(
    binary: str, args: list[str], runs: int = 3, env: dict[str, str] | None = None
) -> dict[str, Any]:
    """Fallback direct/main-process peak RSS measurement."""
    if os.path.exists("/usr/bin/time"):
        kb = rss_via_gnu_time(binary, args, runs, env=env)
        method = "/usr/bin/time -v (Maximum resident set size, direct child)"
    elif hasattr(os, "wait4"):
        kb = rss_via_wait4(binary, args, runs, env=env)
        method = "resource/os.wait4 ru_maxrss (direct child; /usr/bin/time absent)"
    else:
        kb = []
        method = "unavailable (no /usr/bin/time or os.wait4)"
    if not kb:
        return {
            "method": method,
            "peak_rss_kb": None,
            "peak_rss_mib": None,
            "median_rss_kb": None,
            "samples_kb": [],
            "scope": "direct/main process only; not process-tree PSS",
        }
    return {
        "method": method,
        "peak_rss_kb": max(kb),
        "peak_rss_mib": round(max(kb) / 1024.0, 3),
        "median_rss_kb": int(statistics.median(kb)),
        "samples_kb": kb,
        "scope": "direct/main process only; not process-tree PSS",
    }


def measure_process_tree(
    binary: str,
    args: list[str],
    runs: int = 3,
    settle_ms: int = 150,
    sample_interval_ms: int = 25,
    terminate_after_ms: int = 0,
    env: dict[str, str] | None = None,
) -> dict[str, Any]:
    """Run binary and sample the full OS process tree (root + webview/GPU helpers)."""
    run_snapshots: list[dict[str, Any]] = []
    pss_samples_kb: list[int] = []
    rss_samples_kb: list[int] = []

    for _ in range(max(1, runs)):
        proc = subprocess.Popen(
            [binary, *args],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            env=env,
        )
        best: dict[str, Any] | None = None
        start = time.monotonic()
        settled = False
        try:
            while proc.poll() is None:
                elapsed_ms = (time.monotonic() - start) * 1000.0
                if terminate_after_ms > 0 and elapsed_ms >= terminate_after_ms:
                    if not settled:
                        snap = sample_process_tree(proc.pid)
                        if snap.get("status") == "ok":
                            best = snap
                    break
                if elapsed_ms >= settle_ms or not settled:
                    snap = sample_process_tree(proc.pid)
                    if snap.get("status") == "ok":
                        best = _pick_larger_snapshot(best, snap)
                        if elapsed_ms >= settle_ms:
                            settled = True
                time.sleep(sample_interval_ms / 1000.0)
        finally:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait(timeout=3)

        if best is not None and best.get("status") == "ok":
            run_snapshots.append(best)
            if best.get("total_pss_kb") is not None:
                pss_samples_kb.append(int(best["total_pss_kb"]))
            if best.get("total_rss_kb") is not None:
                rss_samples_kb.append(int(best["total_rss_kb"]))

    if not run_snapshots:
        return {
            "status": "fast_exit_unobserved",
            "method": f"{sys.platform}_process_tree_poll",
            "runs_observed": 0,
            "peak_pss_kb": None,
            "peak_pss_mib": None,
            "median_pss_kb": None,
            "pss_samples_kb": [],
            "peak_rss_kb": None,
            "peak_rss_mib": None,
            "median_rss_kb": None,
            "rss_samples_kb": [],
            "processes": [],
            "note": (
                "Target exited before process-tree sampler observed /proc entries; "
                "see `rss` for direct-child ru_maxrss/time-v measurement."
            ),
        }

    representative = max(
        run_snapshots,
        key=lambda s: (
            s.get("total_pss_kb") or -1,
            s.get("total_rss_kb") or -1,
        ),
    )
    peak_pss = max(pss_samples_kb) if pss_samples_kb else None
    med_pss = int(statistics.median(pss_samples_kb)) if pss_samples_kb else None
    peak_rss = max(rss_samples_kb) if rss_samples_kb else None
    med_rss = int(statistics.median(rss_samples_kb)) if rss_samples_kb else None

    return {
        "status": "ok",
        "method": representative["method"],
        "runs_observed": len(run_snapshots),
        "process_count": representative["process_count"],
        "pss_complete": representative["pss_complete"],
        "fallback_processes": representative["fallback_processes"],
        "peak_pss_kb": peak_pss,
        "peak_pss_mib": round(peak_pss / 1024.0, 3) if peak_pss is not None else None,
        "median_pss_kb": med_pss,
        "median_pss_mib": round(med_pss / 1024.0, 3) if med_pss is not None else None,
        "pss_samples_kb": pss_samples_kb,
        "peak_rss_kb": peak_rss,
        "peak_rss_mib": round(peak_rss / 1024.0, 3) if peak_rss is not None else None,
        "median_rss_kb": med_rss,
        "median_rss_mib": round(med_rss / 1024.0, 3) if med_rss is not None else None,
        "rss_samples_kb": rss_samples_kb,
        "processes": representative["processes"],
    }


def _pick_larger_snapshot(
    current: dict[str, Any] | None, candidate: dict[str, Any]
) -> dict[str, Any]:
    if current is None:
        return candidate
    cur_key = (current.get("total_pss_kb") or -1, current.get("total_rss_kb") or -1)
    cand_key = (candidate.get("total_pss_kb") or -1, candidate.get("total_rss_kb") or -1)
    return candidate if cand_key >= cur_key else current


# ---------------------------------------------------------------------------
# Artifact & environment inspection
# ---------------------------------------------------------------------------


def measure_artifact(path: Path) -> dict[str, Any]:
    """Measure a file or bundle directory size (bytes/MiB) and SHA-256 (for files)."""
    resolved = path.resolve()
    if resolved.is_dir():
        total = 0
        file_count = 0
        for item in resolved.rglob("*"):
            if item.is_file() and not item.is_symlink():
                total += item.stat().st_size
                file_count += 1
        return {
            "path": str(resolved),
            "name": resolved.name,
            "kind": "directory",
            "size_bytes": total,
            "size_mib": round(total / (1024 * 1024), 3),
            "file_count": file_count,
            "sha256": None,
        }
    data = resolved.read_bytes()
    return {
        "path": str(resolved),
        "name": resolved.name,
        "kind": "file",
        "size_bytes": len(data),
        "size_mib": round(len(data) / (1024 * 1024), 3),
        "sha256": hashlib.sha256(data).hexdigest(),
    }


def _probe_cmd_version(cmd: list[str], timeout: float = 5.0) -> str | None:
    if shutil.which(cmd[0]) is None:
        return None
    try:
        out = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, check=False)
        text = (out.stdout or out.stderr or "").strip()
        return text.splitlines()[0].strip() if text else None
    except (OSError, subprocess.TimeoutExpired):
        return None


def detect_display(env: dict[str, str] | None = None) -> dict[str, Any]:
    """Detect whether a GUI display server is available on the current OS."""
    environ = env if env is not None else dict(os.environ)
    sysname = platform.system().lower()
    if sysname == "linux":
        wayland = environ.get("WAYLAND_DISPLAY", "").strip()
        x11 = environ.get("DISPLAY", "").strip()
        session = environ.get("XDG_SESSION_TYPE", "").strip()
        xvfb = shutil.which("xvfb-run") is not None
        if wayland:
            return {
                "available": True,
                "kind": "wayland",
                "display": x11 or None,
                "wayland_display": wayland,
                "xdg_session_type": session or None,
                "xvfb_run_available": xvfb,
            }
        if x11:
            return {
                "available": True,
                "kind": "x11",
                "display": x11,
                "wayland_display": None,
                "xdg_session_type": session or None,
                "xvfb_run_available": xvfb,
            }
        return {
            "available": False,
            "kind": None,
            "display": None,
            "wayland_display": None,
            "xdg_session_type": session or None,
            "xvfb_run_available": xvfb,
            "reason": "neither DISPLAY nor WAYLAND_DISPLAY is set",
        }
    if sysname == "darwin":
        return {"available": True, "kind": "cocoa"}
    if sysname == "windows":
        return {"available": True, "kind": "win32"}
    return {"available": False, "kind": None, "reason": f"unknown OS {sysname}"}


def _read_cpu_model() -> str | None:
    if sys.platform.startswith("linux"):
        cpuinfo = Path("/proc/cpuinfo")
        if cpuinfo.exists():
            for line in cpuinfo.read_text(encoding="utf-8", errors="replace").splitlines():
                if line.lower().startswith("model name"):
                    return line.split(":", 1)[1].strip()
    elif sys.platform == "darwin":
        out = _probe_cmd_version(["sysctl", "-n", "machdep.cpu.brand_string"])
        if out:
            return out
    return platform.processor() or None


def _read_total_ram_bytes() -> int | None:
    if sys.platform.startswith("linux"):
        meminfo = Path("/proc/meminfo")
        if meminfo.exists():
            for line in meminfo.read_text(encoding="utf-8", errors="replace").splitlines():
                if line.startswith("MemTotal:"):
                    parts = line.split(":", 1)[1].strip().split()
                    if parts and parts[0].isdigit():
                        return int(parts[0]) * 1024
    elif sys.platform == "darwin":
        out = _probe_cmd_version(["sysctl", "-n", "hw.memsize"])
        if out and out.isdigit():
            return int(out)
    elif sys.platform in ("win32", "cygwin"):
        try:
            class MEMORYSTATUSEX(ctypes.Structure):
                _fields_ = [
                    ("dwLength", ctypes.c_ulong),
                    ("dwMemoryLoad", ctypes.c_ulong),
                    ("ullTotalPhys", ctypes.c_ulonglong),
                    ("ullAvailPhys", ctypes.c_ulonglong),
                    ("ullTotalPageFile", ctypes.c_ulonglong),
                    ("ullAvailPageFile", ctypes.c_ulonglong),
                    ("ullTotalVirtual", ctypes.c_ulonglong),
                    ("ullAvailVirtual", ctypes.c_ulonglong),
                    ("ullAvailExtendedVirtual", ctypes.c_ulonglong),
                ]

            stat = MEMORYSTATUSEX()
            stat.dwLength = ctypes.sizeof(MEMORYSTATUSEX)
            if ctypes.windll.kernel32.GlobalMemoryStatusEx(ctypes.byref(stat)):  # type: ignore[attr-defined]
                return int(stat.ullTotalPhys)
        except Exception:
            pass
    return None


def collect_environment(
    build_flags: list[str] | None = None,
    sample_sizes: dict[str, int] | None = None,
) -> dict[str, Any]:
    """Collect host hardware, OS/kernel, RAM, display, and toolchain metadata."""
    ram_bytes = _read_total_ram_bytes()
    toolchains = {
        "v": _probe_cmd_version(["v", "version"]),
        "gcc": _probe_cmd_version(["gcc", "--version"]),
        "clang": _probe_cmd_version(["clang", "--version"]),
        "rustc": _probe_cmd_version(["rustc", "--version"]),
        "cargo": _probe_cmd_version(["cargo", "--version"]),
        "go": _probe_cmd_version(["go", "version"]),
        "node": _probe_cmd_version(["node", "--version"]),
        "npm": _probe_cmd_version(["npm", "--version"]),
        "electron": _probe_cmd_version(["electron", "--version"]),
        "wails": _probe_cmd_version(["wails", "version"]),
        "neu": _probe_cmd_version(["neu", "--version"]),
    }
    return {
        "timestamp_utc": datetime.now(timezone.utc).isoformat(),
        "hostname": platform.node(),
        "os": platform.system(),
        "os_release": platform.release(),
        "kernel": f"{platform.system()} {platform.release()} ({platform.version()})",
        "platform": platform.platform(),
        "arch": platform.machine(),
        "cpu_model": _read_cpu_model(),
        "cpu_count": os.cpu_count(),
        "ram_total_bytes": ram_bytes,
        "ram_total_mib": round(ram_bytes / (1024 * 1024), 1) if ram_bytes else None,
        "python": platform.python_version(),
        "gnu_time_present": os.path.exists("/usr/bin/time"),
        "display": detect_display(),
        "toolchains": toolchains,
        "build_flags": build_flags or [],
        "sample_sizes": sample_sizes or {},
    }


# ---------------------------------------------------------------------------
# Markdown summary rendering
# ---------------------------------------------------------------------------


def _fmt_num(val: float | int | None, suffix: str = "") -> str:
    if val is None:
        return "n/a"
    return f"{val}{suffix}"


def render_markdown(report: dict[str, Any]) -> str:
    """Render a single-binary schema v3.0.0 benchmark report to Markdown."""
    env = report.get("environment", {})
    cold = report.get("startup_cold", {})
    warm = report.get("startup_warm") or report.get("startup", {})
    pt = report.get("process_tree", {})
    rss = report.get("rss", {})

    lines = [
        f"# Benchmark Report: `{report.get('label', 'unknown')}`",
        "",
        f"- **Schema version:** `{report.get('schema_version', SCHEMA_VERSION)}`",
        f"- **Generated (UTC):** `{report.get('generated_at', env.get('timestamp_utc', 'unknown'))}`",
        f"- **Host / OS:** `{env.get('hostname', 'unknown')}` · `{env.get('os', '')} {env.get('os_release', '')}` (`{env.get('arch', '')}`)",
        f"- **CPU / RAM:** `{env.get('cpu_model') or 'unknown'}` ({env.get('cpu_count')} cores) · `{_fmt_num(env.get('ram_total_mib'), ' MiB')}`",
        f"- **Binary:** `{report.get('binary', '')}` (`{report.get('binary_size_bytes', 0):,}` bytes / `{report.get('binary_size_mib', 0)} MiB`)",
        f"- **SHA-256:** `{report.get('binary_sha256', '')}`",
    ]
    if report.get("installers"):
        lines.append("- **Bundles / Installers:**")
        for inst in report["installers"]:
            lines.append(
                f"  - `{inst['name']}` ({inst['kind']}): `{inst['size_bytes']:,}` bytes (`{inst['size_mib']} MiB`)"
            )

    lines.extend(
        [
            "",
            "## Startup Latency (ms)",
            "",
            "| Phase | n | min | p50 (median) | p95 | max | stdev |",
            "|---|---:|---:|---:|---:|---:|---:|",
            (
                f"| Cold | {cold.get('n', 0)} | {_fmt_num(cold.get('min_ms'))} | "
                f"{_fmt_num(cold.get('p50_ms'))} | {_fmt_num(cold.get('p95_ms'))} | "
                f"{_fmt_num(cold.get('max_ms'))} | {_fmt_num(cold.get('stdev_ms'))} |"
            ),
            (
                f"| Warm | {warm.get('n', 0)} | {_fmt_num(warm.get('min_ms'))} | "
                f"{_fmt_num(warm.get('p50_ms'))} | {_fmt_num(warm.get('p95_ms'))} | "
                f"{_fmt_num(warm.get('max_ms'))} | {_fmt_num(warm.get('stdev_ms'))} |"
            ),
            "",
            "## Memory Footprint",
            "",
            f"- **Process-tree status:** `{pt.get('status', 'n/a')}` (`{pt.get('method', 'n/a')}`)",
            f"- **Process-tree peak PSS:** `{_fmt_num(pt.get('peak_pss_kb'), ' KiB')}` (`{_fmt_num(pt.get('peak_pss_mib'), ' MiB')}`)",
            f"- **Process-tree peak RSS:** `{_fmt_num(pt.get('peak_rss_kb'), ' KiB')}` (`{_fmt_num(pt.get('peak_rss_mib'), ' MiB')}`)",
            f"- **Direct-child peak RSS fallback:** `{_fmt_num(rss.get('peak_rss_kb'), ' KiB')}` (`{_fmt_num(rss.get('peak_rss_mib'), ' MiB')}`) via `{rss.get('method', 'n/a')}`",
        ]
    )
    procs = pt.get("processes") or []
    if procs:
        lines.extend(
            [
                "",
                "| PID | PPID | Command | PSS (KiB) | RSS (KiB) | Source |",
                "|---:|---:|---|---:|---:|---|",
            ]
        )
        for p in procs:
            lines.append(
                f"| {p['pid']} | {p['ppid']} | `{p['comm']}` | "
                f"{_fmt_num(p.get('pss_kb'))} | {_fmt_num(p.get('rss_kb'))} | `{p.get('source')}` |"
            )

    notes = report.get("notes") or []
    if notes:
        lines.extend(["", "## Notes", ""])
        for n in notes:
            lines.append(f"- {n}")
    return "\n".join(lines) + "\n"


# ---------------------------------------------------------------------------
# CLI entrypoint
# ---------------------------------------------------------------------------


def run_benchmark(
    binary: str,
    *,
    extra_args: list[str] | None = None,
    runs: int = 10,
    cold_runs: int = 1,
    warmup: int = 1,
    rss_runs: int = 3,
    settle_ms: int = 150,
    terminate_after_ms: int = 0,
    skip_startup: bool = False,
    skip_direct_rss: bool = False,
    label: str | None = None,
    installers: list[Path] | None = None,
    build_flags: list[str] | None = None,
    env: dict[str, str] | None = None,
) -> dict[str, Any]:
    """Execute full startup, artifact size, and process-tree memory measurement."""
    bin_path = Path(binary).resolve()
    args = extra_args or []
    artifact = measure_artifact(bin_path)
    installer_records = [measure_artifact(p) for p in (installers or [])]

    if skip_startup:
        startup_res = {
            "cold": summarize_latencies([]),
            "warm": summarize_latencies([]),
            "cold_exit_codes": [],
            "warm_exit_codes": [],
        }
    else:
        startup_res = measure_startup(
            str(bin_path),
            args,
            runs=runs,
            cold_runs=cold_runs,
            warmup=warmup,
            env=env,
        )
        if any(c != 0 for c in startup_res["warm_exit_codes"] + startup_res["cold_exit_codes"]):
            print(
                f"warning: non-zero exit codes: cold={startup_res['cold_exit_codes']} "
                f"warm={startup_res['warm_exit_codes']}",
                file=sys.stderr,
            )

    proc_tree = measure_process_tree(
        str(bin_path),
        args,
        runs=rss_runs,
        settle_ms=settle_ms,
        terminate_after_ms=terminate_after_ms,
        env=env,
    )
    if skip_direct_rss or terminate_after_ms > 0:
        direct_rss = {
            "method": "skipped (long-lived GUI process terminated after tree sampling)",
            "peak_rss_kb": None,
            "peak_rss_mib": None,
            "median_rss_kb": None,
            "samples_kb": [],
            "scope": "direct/main process only; see process_tree for full GUI PSS/RSS",
        }
    else:
        direct_rss = measure_rss_direct(str(bin_path), args, runs=rss_runs, env=env)
    environment = collect_environment(
        build_flags=build_flags,
        sample_sizes={
            "cold_runs": cold_runs,
            "warmup_runs": warmup,
            "warm_runs": runs,
            "rss_runs": rss_runs,
        },
    )

    notes = [
        "Startup = spawn-to-exit wall time unless --terminate-after-ms is used for long-lived GUI windows.",
        "Cold startup measures the first launch(es) of this benchmark run without root page-cache dropping.",
        "Process-tree PSS walks all descendant PIDs (e.g., WebKitWebProcess, WebKitNetworkProcess, GPU helpers) via /proc/<pid>/smaps_rollup with VmRSS fallback when restricted.",
    ]
    if proc_tree.get("status") != "ok":
        notes.append(
            f"Process-tree sampling status={proc_tree.get('status')}: {proc_tree.get('note', '')}".strip()
        )

    return {
        "schema_version": SCHEMA_VERSION,
        "generated_at": environment["timestamp_utc"],
        "label": label or bin_path.name,
        "binary": str(bin_path),
        "binary_size_bytes": artifact["size_bytes"],
        "binary_size_mib": artifact["size_mib"],
        "binary_sha256": artifact["sha256"],
        "installers": installer_records,
        "exit_codes": startup_res["warm_exit_codes"],
        "cold_exit_codes": startup_res["cold_exit_codes"],
        "startup": startup_res["warm"],
        "startup_warm": startup_res["warm"],
        "startup_cold": startup_res["cold"],
        "process_tree": proc_tree,
        "rss": direct_rss,
        "environment": environment,
        # Retain `host` for compatibility with v1/v2 consumers.
        "host": {
            "timestamp_utc": environment["timestamp_utc"],
            "hostname": environment["hostname"],
            "os": environment["os"],
            "os_release": environment["os_release"],
            "platform": environment["platform"],
            "machine": environment["arch"],
            "python": environment["python"],
            "cpu_count": environment["cpu_count"],
            "v_toolchain": environment["toolchains"].get("v"),
            "gnu_time_present": environment["gnu_time_present"],
        },
        "notes": notes,
    }


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("binary", help="Executable binary to measure")
    ap.add_argument("--runs", type=int, default=10, help="Warm measured startup runs")
    ap.add_argument("--cold-runs", type=int, default=1, help="Cold startup runs before warmup")
    ap.add_argument("--warmup", type=int, default=1, help="Unmeasured warmup runs after cold runs")
    ap.add_argument("--rss-runs", type=int, default=3, help="Memory/process-tree measurement runs")
    ap.add_argument("--settle-ms", type=int, default=150, help="Settle window before sampling GUI tree")
    ap.add_argument(
        "--terminate-after-ms",
        type=int,
        default=0,
        help="Terminate long-lived GUI process after N ms during process-tree sampling",
    )
    ap.add_argument(
        "--skip-startup",
        action="store_true",
        help="Skip spawn-to-exit startup timing (useful for long-lived GUI windows)",
    )
    ap.add_argument("--label", default=None, help="Target label in JSON/Markdown")
    ap.add_argument("--installer", action="append", default=[], help="Optional bundle/installer path to measure")
    ap.add_argument("--build-flag", action="append", default=[], help="Build flag metadata to record")
    ap.add_argument("--output", default=None, help="Write JSON report to this path")
    ap.add_argument("--md-out", default=None, help="Write Markdown summary to this path")

    raw_argv = list(sys.argv[1:] if argv is None else argv)
    extra = raw_argv[raw_argv.index("--") + 1 :] if "--" in raw_argv else []
    if "--" in raw_argv:
        raw_argv = raw_argv[: raw_argv.index("--")]
    a = ap.parse_args(raw_argv)

    binary = str(Path(a.binary).resolve())
    if not os.path.isfile(binary) or not os.access(binary, os.X_OK):
        ap.error(f"binary not executable: {binary}")

    installers: list[Path] = []
    for inst in a.installer:
        p = Path(inst)
        if not p.exists():
            ap.error(f"installer/bundle path not found: {inst}")
        installers.append(p)

    result = run_benchmark(
        binary,
        extra_args=extra,
        runs=a.runs,
        cold_runs=a.cold_runs,
        warmup=a.warmup,
        rss_runs=a.rss_runs,
        settle_ms=a.settle_ms,
        terminate_after_ms=a.terminate_after_ms,
        skip_startup=a.skip_startup,
        label=a.label,
        installers=installers,
        build_flags=a.build_flag,
    )

    text = json.dumps(result, indent=2, allow_nan=False)
    print(text)
    if a.output:
        out_path = Path(a.output)
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_text(text + "\n", encoding="utf-8")
    if a.md_out:
        md_path = Path(a.md_out)
        md_path.parent.mkdir(parents=True, exist_ok=True)
        md_path.write_text(render_markdown(result), encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
