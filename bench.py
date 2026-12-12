#!/usr/bin/env python3
"""Measure a headless binary: startup time, size, and peak RSS.

Stdlib only. Usage:
    python3 bench.py /path/to/binary [--runs 10] [--label NAME]
                     [--output results/out.json] [-- arg...]

Startup is wall time from spawn (subprocess.Popen) to exit, for a
binary that runs headless and exits on its own (the Vulpi minimal
example's contract). Peak RSS uses `/usr/bin/time -v` when present,
otherwise `os.wait4` rusage (ru_maxrss) for the direct child.
See README.md for methodology and limits (process-tree PSS, GUI apps).
"""
import argparse, hashlib, json, os, platform, resource, statistics, subprocess, sys, time
from datetime import datetime, timezone
from pathlib import Path

def percentile(values, pct):
    """Nearest-rank percentile."""
    s = sorted(values)
    k = max(1, -(-len(s) * pct // 100))  # ceil
    return s[min(k, len(s)) - 1]

def summarize(values):
    return {
        "n": len(values),
        "min_ms": round(min(values) * 1000, 3),
        "median_ms": round(statistics.median(values) * 1000, 3),
        "p95_ms": round(percentile(values, 95) * 1000, 3),
        "max_ms": round(max(values) * 1000, 3),
        "mean_ms": round(statistics.fmean(values) * 1000, 3),
        "stdev_ms": round((statistics.stdev(values) if len(values) > 1 else 0.0) * 1000, 3),
        "samples_ms": [round(v * 1000, 3) for v in values],
    }

def time_runs(binary, args, runs, warmup):
    for _ in range(warmup):
        subprocess.run([binary, *args], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
    samples, exit_codes = [], []
    for _ in range(runs):
        start = time.perf_counter()
        proc = subprocess.Popen([binary, *args], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        code = proc.wait()
        samples.append(time.perf_counter() - start)
        exit_codes.append(code)
    return samples, exit_codes

def rss_via_gnu_time(binary, args, runs):
    samples_kb = []
    for _ in range(runs):
        p = subprocess.run(["/usr/bin/time", "-v", binary, *args],
                           stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
        for line in p.stderr.splitlines():
            if "Maximum resident set size" in line:
                samples_kb.append(int(line.rsplit(":", 1)[1].strip()))
    return samples_kb

def rss_via_wait4(binary, args, runs):
    samples_kb = []
    for _ in range(runs):
        pid = os.fork()
        if pid == 0:
            devnull = os.open(os.devnull, os.O_WRONLY)
            os.dup2(devnull, 1); os.dup2(devnull, 2)
            try: os.execv(binary, [binary, *args])
            except OSError: os._exit(127)
        _, status, ru = os.wait4(pid, 0)
        if not os.WIFEXITED(status) or os.WEXITSTATUS(status) != 0:
            raise RuntimeError(f"binary exited abnormally during RSS run: status={status}")
        # ru_maxrss is KiB on Linux, bytes on macOS.
        samples_kb.append(ru.ru_maxrss // 1024 if sys.platform == "darwin" else ru.ru_maxrss)
    return samples_kb

def measure_rss(binary, args, runs=3):
    if os.path.exists("/usr/bin/time"):
        kb, method = rss_via_gnu_time(binary, args, runs), "/usr/bin/time -v (Maximum resident set size, main process)"
    else:
        kb, method = rss_via_wait4(binary, args, runs), "resource/os.wait4 ru_maxrss (direct child; /usr/bin/time absent)"
    if not kb:
        return {"method": method, "peak_rss_kb": None, "samples_kb": [], "note": "no RSS samples collected"}
    return {"method": method, "peak_rss_kb": max(kb), "peak_rss_mib": round(max(kb) / 1024, 3),
            "median_rss_kb": int(statistics.median(kb)), "samples_kb": kb,
            "scope": "direct/main process only; not process-tree PSS (see README.md)"}

def host_metadata(binary_path):
    v_version = None
    try:
        # Recorded only when the V toolchain is on PATH; not required.
        out = subprocess.run(["v", "version"], capture_output=True, text=True, timeout=10)
        v_version = out.stdout.strip() or None
    except (OSError, subprocess.TimeoutExpired):
        pass
    return {
        "timestamp_utc": datetime.now(timezone.utc).isoformat(),
        "hostname": platform.node(),
        "os": platform.system(), "os_release": platform.release(),
        "platform": platform.platform(), "machine": platform.machine(),
        "python": platform.python_version(),
        "cpu_count": os.cpu_count(),
        "v_toolchain": v_version,
        "gnu_time_present": os.path.exists("/usr/bin/time"),
    }

def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("binary")
    ap.add_argument("--runs", type=int, default=10)
    ap.add_argument("--warmup", type=int, default=1)
    ap.add_argument("--rss-runs", type=int, default=3)
    ap.add_argument("--label", default=None)
    ap.add_argument("--output", default=None, help="write JSON here (also printed to stdout)")
    # Split binary args at a literal "--" before argparse, so option-like
    # binary args are never swallowed and harness flags always parse.
    argv = sys.argv[1:]
    extra = argv[argv.index("--") + 1:] if "--" in argv else []
    if "--" in argv:
        argv = argv[:argv.index("--")]
    a = ap.parse_args(argv)
    binary = str(Path(a.binary).resolve())
    if not os.path.isfile(binary) or not os.access(binary, os.X_OK):
        ap.error(f"binary not executable: {binary}")
    data = Path(binary).read_bytes()
    samples, codes = time_runs(binary, extra, a.runs, a.warmup)
    if any(c != 0 for c in codes):
        print(f"warning: non-zero exit codes: {codes}", file=sys.stderr)
    result = {
        "label": a.label or Path(binary).name,
        "binary": binary,
        "binary_size_bytes": len(data),
        "binary_size_mib": round(len(data) / (1024 * 1024), 3),
        "binary_sha256": hashlib.sha256(data).hexdigest(),
        "exit_codes": codes,
        "startup": summarize(samples),
        "rss": measure_rss(binary, extra, a.rss_runs),
        "host": host_metadata(binary),
        "notes": [
            "Startup = spawn-to-exit wall time, headless binary that exits on its own.",
            "RSS scope is main/direct process, not process-tree PSS; GUI/webview apps need the PSS procedure in README.md.",
        ],
    }
    text = json.dumps(result, indent=2)
    print(text)
    if a.output:
        Path(a.output).parent.mkdir(parents=True, exist_ok=True)
        Path(a.output).write_text(text + "\n")

if __name__ == "__main__":
    main()
