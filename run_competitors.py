#!/usr/bin/env python3
"""Reproducible same-host competitor benchmark harness for Vulpi.

Discovers equivalent-app specifications under `apps/*/app.json`, probes which
toolchains and display servers are installed on the current machine, runs real
builds and `bench.py` measurements for available frameworks, and records
`"skipped"` with an explicit reason for any missing toolchain, dependency, or
display — never fabricating numbers.

Usage:
    python3 run_competitors.py --probe-only --json-out results/competitors.json --md-out results/competitors.md
    python3 run_competitors.py --build --runs 5 --json-out results/competitors.json --md-out results/competitors.md
"""

from __future__ import annotations

import argparse
import json
import os
import platform
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any

import bench

REPO_DIR = Path(__file__).resolve().parent
APPS_DIR = REPO_DIR / "apps"
SCHEMA_VERSION = bench.SCHEMA_VERSION

FRAMEWORK_ORDER = ("vulpi-minimal", "electron", "tauri", "wails", "neutralinojs")


def load_app_specs(apps_dir: Path = APPS_DIR) -> list[dict[str, Any]]:
    """Load `apps/*/app.json` specs in deterministic framework order."""
    specs: dict[str, dict[str, Any]] = {}
    if not apps_dir.exists():
        return []
    for child in sorted(apps_dir.iterdir()):
        manifest = child / "app.json"
        if not child.is_dir() or not manifest.exists():
            continue
        data = json.loads(manifest.read_text(encoding="utf-8"))
        data["_app_dir"] = str(child)
        specs[data["id"]] = data

    ordered: list[dict[str, Any]] = []
    for fid in FRAMEWORK_ORDER:
        if fid in specs:
            ordered.append(specs.pop(fid))
    for fid in sorted(specs):
        ordered.append(specs[fid])
    return ordered


def resolve_vulpi_dir(vulpi_dir: Path | None = None) -> Path | None:
    """Resolve sibling or VULPI_DIR vulpi checkout if valid."""
    candidates: list[Path] = []
    if vulpi_dir is not None:
        candidates.append(vulpi_dir)
    env_dir = os.environ.get("VULPI_DIR", "").strip()
    if env_dir:
        candidates.append(Path(env_dir))
    candidates.append(REPO_DIR.parent / "vulpi")
    for cand in candidates:
        resolved = cand.resolve()
        if (resolved / "v.mod").exists() and (resolved / "examples" / "minimal").exists():
            return resolved
    return None


def _which_executable(name: str, app_dir: Path) -> str | None:
    if name == "electron":
        local_bin = app_dir / "node_modules" / ".bin" / (
            "electron.cmd" if sys.platform == "win32" else "electron"
        )
        if local_bin.exists():
            return str(local_bin)
    return shutil.which(name)


def probe_framework(
    spec: dict[str, Any],
    *,
    vulpi_dir: Path | None = None,
    env: dict[str, str] | None = None,
    which_fn: Any = None,
    display_info: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Probe toolchain, dependency, and display readiness for one framework spec."""
    fid = spec["id"]
    app_dir = Path(spec["_app_dir"])
    disp = display_info if display_info is not None else bench.detect_display(env)
    resolver = which_fn or (lambda cmd: _which_executable(cmd, app_dir))

    present: dict[str, str] = {}
    missing: list[str] = []
    for tool in spec.get("toolchains", []):
        found = resolver(tool)
        if found:
            present[tool] = found
        else:
            missing.append(tool)

    reasons: list[str] = []
    if missing:
        reasons.append(f"missing toolchain(s): {', '.join(missing)}")

    resolved_vulpi: Path | None = None
    if fid == "vulpi-minimal":
        resolved_vulpi = resolve_vulpi_dir(vulpi_dir)
        if resolved_vulpi is None:
            reasons.append("vulpi checkout not found (set VULPI_DIR or clone ../vulpi)")

    requires_display = bool(spec.get("requires_display", False))
    use_xvfb = False
    if requires_display and not disp.get("available", False):
        if disp.get("xvfb_run_available"):
            use_xvfb = True
        else:
            reasons.append(
                f"display unavailable ({disp.get('reason', 'no DISPLAY/WAYLAND_DISPLAY/xvfb-run')})"
            )

    if fid == "electron" and "electron" in missing:
        if "node" in present and "npm" in present:
            reasons.append("apps/electron/node_modules electron binary not installed")

    ready = len(reasons) == 0
    return {
        "ready": ready,
        "skip_reason": "; ".join(reasons) if reasons else None,
        "toolchains_present": present,
        "toolchains_missing": missing,
        "display_available": bool(disp.get("available", False) or use_xvfb),
        "use_xvfb": use_xvfb,
        "vulpi_dir": str(resolved_vulpi) if resolved_vulpi else None,
    }


def _compile_vulpi_minimal(vulpi_dir: Path, out_bin: Path) -> list[str]:
    v_cc = "clang" if sys.platform == "darwin" else "gcc"
    flags = ["-no-parallel", "-cc", v_cc, "-prod"]
    if sys.platform.startswith("linux"):
        flags.extend(["-cflags", "-fno-lto"])
    cmd = [
        "v",
        "-path",
        f"{vulpi_dir.parent}|@vlib|@vmodules",
        *flags,
        "-o",
        str(out_bin),
        str(vulpi_dir / "examples" / "minimal"),
    ]
    res = subprocess.run(cmd, capture_output=True, text=True, timeout=180, check=False)
    if res.returncode != 0:
        raise RuntimeError(
            f"v build failed (exit {res.returncode}): {res.stderr.strip() or res.stdout.strip()}"
        )
    return flags


def _prepare_competitor_binary(
    spec: dict[str, Any],
    probe: dict[str, Any],
    *,
    build: bool,
    tmp_dir: Path,
) -> tuple[str | None, list[str], list[str], str | None]:
    """Return (executable, extra_args, build_flags, skip_reason)."""
    fid = spec["id"]
    app_dir = Path(spec["_app_dir"])

    if fid == "vulpi-minimal":
        vulpi_dir = Path(probe["vulpi_dir"])
        out_bin = tmp_dir / ("vulpi-minimal.exe" if sys.platform == "win32" else "vulpi-minimal")
        if not build and not out_bin.exists():
            return None, [], [], "dry-run / build disabled (--build required to compile vulpi-minimal)"
        flags = _compile_vulpi_minimal(vulpi_dir, out_bin)
        return str(out_bin), [], flags, None

    if fid == "electron":
        electron_bin = probe["toolchains_present"].get("electron")
        if not electron_bin:
            return None, [], [], "electron binary unavailable"
        extra = [str(app_dir)]
        if probe.get("use_xvfb"):
            xvfb = shutil.which("xvfb-run")
            if not xvfb:
                return None, [], [], "xvfb-run missing"
            return xvfb, ["-a", electron_bin, str(app_dir)], ["electron-unpacked"], None
        return electron_bin, extra, ["electron-unpacked"], None

    rel_bin = spec.get("binary_relpath")
    target_bin = (app_dir / rel_bin) if rel_bin else None
    if build and spec.get("build_command"):
        res = subprocess.run(
            spec["build_command"],
            cwd=app_dir,
            capture_output=True,
            text=True,
            timeout=600,
            check=False,
        )
        if res.returncode != 0:
            return (
                None,
                [],
                [],
                f"build failed ({' '.join(spec['build_command'])}): "
                f"{(res.stderr or res.stdout).strip()[:240]}",
            )
    if target_bin is None or not target_bin.exists():
        return (
            None,
            [],
            [],
            f"compiled binary not present at {target_bin} (run with --build)",
        )
    if probe.get("use_xvfb"):
        xvfb = shutil.which("xvfb-run")
        if not xvfb:
            return None, [], [], "xvfb-run missing"
        return xvfb, ["-a", str(target_bin)], spec.get("build_command", []), None
    return str(target_bin), [], spec.get("build_command", []), None


def run_competitors(
    *,
    frameworks: list[str] | None = None,
    probe_only: bool = False,
    build: bool = False,
    runs: int = 5,
    cold_runs: int = 1,
    warmup: int = 1,
    rss_runs: int = 3,
    vulpi_dir: Path | None = None,
    apps_dir: Path = APPS_DIR,
) -> dict[str, Any]:
    """Probe and benchmark all selected framework specs on the current host."""
    specs = load_app_specs(apps_dir)
    if frameworks:
        wanted = set(frameworks)
        specs = [s for s in specs if s["id"] in wanted]

    environment = bench.collect_environment(
        sample_sizes={
            "cold_runs": cold_runs,
            "warmup_runs": warmup,
            "warm_runs": runs,
            "rss_runs": rss_runs,
        }
    )
    entries: list[dict[str, Any]] = []

    with tempfile.TemporaryDirectory(prefix="vulpi-bench-") as tmp_str:
        tmp_dir = Path(tmp_str)
        for spec in specs:
            fid = spec["id"]
            probe = probe_framework(spec, vulpi_dir=vulpi_dir, display_info=environment["display"])
            base_entry: dict[str, Any] = {
                "id": fid,
                "name": spec["name"],
                "framework": spec["framework"],
                "category": spec["category"],
                "core_language": spec["core_language"],
                "webview_engine": spec["webview_engine"],
                "app_dir": spec["_app_dir"],
                "probe": probe,
            }

            if not probe["ready"]:
                entries.append(
                    {
                        **base_entry,
                        "status": "skipped",
                        "skip_reason": probe["skip_reason"],
                        "measurement": None,
                        "e2e_ipc": {
                            "status": "skipped",
                            "skip_reason": probe["skip_reason"],
                        },
                    }
                )
                continue

            if probe_only:
                entries.append(
                    {
                        **base_entry,
                        "status": "skipped",
                        "skip_reason": "probe-only mode (--probe-only specified)",
                        "measurement": None,
                        "e2e_ipc": {
                            "status": "skipped",
                            "skip_reason": "probe-only mode (--probe-only specified)",
                        },
                    }
                )
                continue

            try:
                exe, extra_args, build_flags, prep_skip = _prepare_competitor_binary(
                    spec, probe, build=build, tmp_dir=tmp_dir
                )
                if prep_skip or exe is None:
                    entries.append(
                        {
                            **base_entry,
                            "status": "skipped",
                            "skip_reason": prep_skip or "executable unavailable",
                            "measurement": None,
                            "e2e_ipc": {
                                "status": "skipped",
                                "skip_reason": prep_skip or "executable unavailable",
                            },
                        }
                    )
                    continue

                run_env = os.environ.copy()
                terminate_ms = 0
                if spec.get("requires_display"):
                    terminate_ms = 1200
                    if fid == "electron":
                        run_env["BENCH_AUTO_EXIT"] = "1"
                        terminate_ms = 0

                measurement = bench.run_benchmark(
                    exe,
                    extra_args=extra_args,
                    runs=runs,
                    cold_runs=cold_runs,
                    warmup=warmup,
                    rss_runs=rss_runs,
                    terminate_after_ms=terminate_ms,
                    skip_startup=(terminate_ms > 0),
                    label=fid,
                    build_flags=build_flags,
                    env=run_env,
                )
                entries.append(
                    {
                        **base_entry,
                        "status": "ok",
                        "skip_reason": None,
                        "measurement": measurement,
                        "e2e_ipc": {
                            "status": "skipped",
                            "skip_reason": "interactive GUI window E2E RTT probe not executed in batch mode",
                        },
                    }
                )
            except Exception as exc:
                entries.append(
                    {
                        **base_entry,
                        "status": "error",
                        "skip_reason": str(exc),
                        "measurement": None,
                        "e2e_ipc": {"status": "skipped", "skip_reason": str(exc)},
                    }
                )

    return {
        "schema_version": SCHEMA_VERSION,
        "generated_at": environment["timestamp_utc"],
        "environment": environment,
        "frameworks": entries,
        "notes": [
            "All measurements are collected on the same host in one session; missing toolchains, dependencies, or displays are marked skipped with explicit reasons.",
            "No competitor numbers are fabricated or imported from external claims.",
        ],
    }


def render_competitors_markdown(report: dict[str, Any]) -> str:
    """Render a multi-framework comparison matrix as Markdown."""
    env = report.get("environment", {})
    lines = [
        "# Vulpi Same-Host Competitor Benchmark Matrix",
        "",
        f"- **Schema version:** `{report.get('schema_version', SCHEMA_VERSION)}`",
        f"- **Generated (UTC):** `{report.get('generated_at', 'unknown')}`",
        f"- **Host / OS:** `{env.get('hostname', 'unknown')}` · `{env.get('os', '')} {env.get('os_release', '')}` (`{env.get('arch', '')}`)",
        f"- **CPU / RAM:** `{env.get('cpu_model') or 'unknown'}` ({env.get('cpu_count')} cores) · `{env.get('ram_total_mib') or 'n/a'} MiB`",
        f"- **Display:** `available={env.get('display', {}).get('available')}` (`{env.get('display', {}).get('kind')}`)",
        "",
        "| Framework | Category | Status | Binary (MiB) | Cold p50 (ms) | Warm p50 (ms) | Warm p95 (ms) | Tree PSS (MiB) | Notes / Skip Reason |",
        "|---|---|---|---:|---:|---:|---:|---:|---|",
    ]
    for fw in report.get("frameworks", []):
        m = fw.get("measurement") or {}
        cold = (m.get("startup_cold") or {}).get("p50_ms")
        warm = m.get("startup_warm") or {}
        pt = m.get("process_tree") or {}
        pss_mib = pt.get("peak_pss_mib")
        if pss_mib is None and (m.get("rss") or {}).get("peak_rss_mib") is not None:
            pss_mib = f"~{m['rss']['peak_rss_mib']} (RSS)"
        reason = fw.get("skip_reason") or "measured"
        lines.append(
            f"| `{fw['id']}` | `{fw['category']}` | `{fw['status']}` | "
            f"{m.get('binary_size_mib', 'n/a')} | "
            f"{cold if cold is not None else 'n/a'} | "
            f"{warm.get('p50_ms') if warm.get('p50_ms') is not None else 'n/a'} | "
            f"{warm.get('p95_ms') if warm.get('p95_ms') is not None else 'n/a'} | "
            f"{pss_mib if pss_mib is not None else 'n/a'} | "
            f"{reason} |"
        )
    return "\n".join(lines) + "\n"


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument(
        "--framework",
        action="append",
        dest="frameworks",
        default=None,
        help="Filter specific framework id (repeatable)",
    )
    ap.add_argument("--probe-only", action="store_true", help="Probe toolchains/display without running")
    ap.add_argument("--build", action="store_true", help="Compile ready frameworks before measuring")
    ap.add_argument("--runs", type=int, default=5, help="Warm startup runs per framework")
    ap.add_argument("--cold-runs", type=int, default=1, help="Cold startup runs per framework")
    ap.add_argument("--warmup", type=int, default=1, help="Warmup runs per framework")
    ap.add_argument("--rss-runs", type=int, default=3, help="Memory measurement runs per framework")
    ap.add_argument("--vulpi-dir", default=None, help="Path to vulpi checkout (default ../vulpi)")
    ap.add_argument("--json-out", default=None, help="Write JSON matrix report here")
    ap.add_argument("--md-out", default=None, help="Write Markdown summary here")
    args = ap.parse_args(argv)

    report = run_competitors(
        frameworks=args.frameworks,
        probe_only=args.probe_only,
        build=args.build,
        runs=args.runs,
        cold_runs=args.cold_runs,
        warmup=args.warmup,
        rss_runs=args.rss_runs,
        vulpi_dir=Path(args.vulpi_dir) if args.vulpi_dir else None,
    )
    text = json.dumps(report, indent=2, allow_nan=False)
    print(text)
    if args.json_out:
        out_p = Path(args.json_out)
        out_p.parent.mkdir(parents=True, exist_ok=True)
        out_p.write_text(text + "\n", encoding="utf-8")
    if args.md_out:
        md_p = Path(args.md_out)
        md_p.parent.mkdir(parents=True, exist_ok=True)
        md_p.write_text(render_competitors_markdown(report), encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
