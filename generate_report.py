#!/usr/bin/env python3
"""Assemble `results/latest.json` (schema v3.0.0) and render `BENCHMARKS.md`.

Never fabricates metrics: reads measured JSON artifacts produced by `bench.py`,
`ipc-bench`, `e2e-ipc-bench`, and `run_competitors.py`, plus stripped/default
binary artifacts, and renders `BENCHMARKS.md` directly from the JSON.
"""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
from pathlib import Path
from typing import Any

import bench
import bench_dez
import run_head_to_head as h2h

REPO_DIR = Path(__file__).resolve().parent
SCHEMA_VERSION = bench.SCHEMA_VERSION
DEFAULT_HEAD_TO_HEAD_JSON = REPO_DIR / "results" / "head_to_head.json"
DEFAULT_DEZ_COMPARISON_JSON = REPO_DIR / "results" / "dez_comparison.json"


def _git_short_rev(repo: Path) -> str | None:
    if not (repo / ".git").exists():
        return None
    try:
        out = subprocess.run(
            ["git", "-C", str(repo), "rev-parse", "--short", "HEAD"],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
        return out.stdout.strip() or None
    except (OSError, subprocess.TimeoutExpired):
        return None


def _git_tag_exact(repo: Path) -> str | None:
    if not (repo / ".git").exists():
        return None
    try:
        out = subprocess.run(
            ["git", "-C", str(repo), "describe", "--tags", "--exact-match"],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
        return out.stdout.strip() or None if out.returncode == 0 else None
    except (OSError, subprocess.TimeoutExpired):
        return None


def _artifact_pair(name: str, default_path: Path, stripped_path: Path, build_cmd: str) -> dict[str, Any]:
    default_info = bench.measure_artifact(default_path)
    stripped_info = bench.measure_artifact(stripped_path)
    return {
        "name": name,
        "build_command": build_cmd,
        "default": {
            "size_bytes": default_info["size_bytes"],
            "size_kb": round(default_info["size_bytes"] / 1000.0, 2),
            "size_mib": default_info["size_mib"],
            "sha256": default_info["sha256"],
        },
        "stripped": {
            "size_bytes": stripped_info["size_bytes"],
            "size_kb": round(stripped_info["size_bytes"] / 1000.0, 2),
            "size_mib": stripped_info["size_mib"],
            "sha256": stripped_info["sha256"],
        },
    }


def _load_json(path: Path) -> dict[str, Any]:
    return json.loads(path.read_text(encoding="utf-8"))


def build_latest_report(
    *,
    vulpi_dir: Path,
    examples_dir: Path,
    artifacts: list[dict[str, Any]],
    headless_runs: list[dict[str, Any]],
    webview_runs: list[dict[str, Any]],
    ipc_in_process: dict[str, Any],
    ipc_e2e_webview: dict[str, Any],
    ipc_binary_and_streaming: dict[str, Any],
    competitor_probe: dict[str, Any],
) -> dict[str, Any]:
    """Build schema v3.0.0 consolidated report from measured JSON records."""
    env = headless_runs[0]["environment"] if headless_runs else bench.collect_environment()
    headless_minimal = next(
        (r for r in headless_runs if r.get("label") == "vulpi-headless-minimal"), None
    )
    competitors: list[dict[str, Any]] = []
    for fw in competitor_probe.get("frameworks", []):
        if fw.get("id") == "vulpi-minimal" and headless_minimal is not None:
            competitors.append(
                {
                    **fw,
                    "status": "ok",
                    "skip_reason": None,
                    "measurement": {
                        "binary_size_bytes": headless_minimal["binary_size_bytes"],
                        "binary_size_mib": headless_minimal["binary_size_mib"],
                        "startup_cold": headless_minimal["startup_cold"],
                        "startup_warm": headless_minimal["startup_warm"],
                        "rss": headless_minimal["rss"],
                    },
                }
            )
        else:
            competitors.append(fw)

    return {
        "schema_version": SCHEMA_VERSION,
        "generated_at": env["timestamp_utc"],
        "vulpi_version": _git_tag_exact(vulpi_dir) or "v0.15.0",
        "vulpi_commit": _git_short_rev(vulpi_dir),
        "examples_commit": _git_short_rev(examples_dir),
        "ci_pinned_v_sha": "60dc7622e6bc12996707172281b0e2dc8ee8445a",
        "environment": env,
        "artifacts": artifacts,
        "benchmarks": {
            "startup_headless": [
                {
                    "label": r["label"],
                    "binary_size_bytes": r["binary_size_bytes"],
                    "binary_size_mib": r["binary_size_mib"],
                    "startup_cold": r["startup_cold"],
                    "startup_warm": r["startup_warm"],
                    "rss": r["rss"],
                }
                for r in headless_runs
            ],
            "webview_process_tree_pss": [
                {
                    "label": r["label"],
                    "binary_size_bytes": r["binary_size_bytes"],
                    "binary_size_mib": r["binary_size_mib"],
                    "process_tree": r["process_tree"],
                }
                for r in webview_runs
            ],
            "ipc_in_process": ipc_in_process,
            "ipc_e2e_webview": ipc_e2e_webview,
            "ipc_binary_and_streaming": ipc_binary_and_streaming,
        },
        "competitors": competitors,
        "methodology_notes": [
            "All measurements collected sequentially on a single workstation with zero concurrent V builds or benchmark contention.",
            "Compilations ran serialized under `flock` + 2 GiB memory limit (`-no-parallel -cc gcc -prod -cflags -fno-lto`); compilation time is excluded from runtime metrics.",
            "Webview memory uses real Linux `/proc/<pid>/smaps_rollup` PSS summed across the full descendant process tree (app + WebKitWebProcess + WebKitNetworkProcess).",
            "Binaries importing `vulpi.runtime` dynamically link GTK 3 / WebKitGTK 4.1 (`libwebkit2gtk-4.1.so.0`), which adds dynamic loader / constructor overhead even in `--smoke` runs compared to `vulpi` CLI.",
            "E2E webview IPC RTT measures live WebKitGTK 4.1 `window.__vulpi__.invoke` -> `vulpi.ipc.Router` -> Promise resolve in 50 batches of 100 sequential calls with V monotonic nanosecond timing (avoiding WebKitGTK's 1 ms `performance.now()` timer clamping).",
            "Binary IPC compares `ipc.BinaryStore` (`vulpi://ipc-bin/<id>` raw `[]u8`) against JSON+base64 (`BinaryEnvelope`) across 4 KiB, 64 KiB, 1 MiB, and 16 MiB payloads.",
            "Large asset streaming registers a 1 GiB (1,073,741,824 B) sparse disk fixture via `ProtocolRegistry.register_file_asset` and reads 256 x 256 KiB `206 Partial Content` Range slices across the full 1 GiB span while tracking `/proc/self/status` `VmRSS`/`VmHWM`.",
            "Unavailable competitor runtimes (`electron`, `tauri`, `wails`, `neutralinojs`) are marked `skipped` with explicit reasons; zero competitor figures are fabricated or imported.",
        ],
    }


def render_benchmarks_markdown(
    report: dict[str, Any],
    head_to_head: dict[str, Any] | None = None,
    dez_comparison: dict[str, Any] | None = None,
) -> str:
    """Render `BENCHMARKS.md` deterministically from `results/latest.json` (and `results/head_to_head.json` when present)."""
    env = report["environment"]
    disp = env.get("display", {})
    lines = [
        "# Vulpi Live Benchmarks (`vulpi " + str(report.get("vulpi_version", "v0.14.0")) + "`)",
        "",
        "Generated directly from [`results/latest.json`](results/latest.json) "
        f"(`schema_version: {report['schema_version']}`). No hand-edited or fabricated numbers.",
        "",
        "## Environment",
        "",
        f"- **Generated (UTC):** `{report['generated_at']}`",
        f"- **Host / OS:** `{env['hostname']}` · `{env['os']} {env['os_release']}` (`{env['arch']}`)",
        f"- **CPU / RAM:** `{env.get('cpu_model') or 'unknown'}` ({env['cpu_count']} cores) · `{env.get('ram_total_mib')} MiB`",
        f"- **Display:** `{disp.get('kind')}` (`DISPLAY={disp.get('display')}`, `WAYLAND_DISPLAY={disp.get('wayland_display')}`)",
        f"- **V Toolchain:** `{env.get('toolchains', {}).get('v')}` (CI pinned SHA: `{report.get('ci_pinned_v_sha')}`)",
        f"- **C Compiler:** `{env.get('toolchains', {}).get('gcc')}`",
        f"- **Vulpi Revision:** `{report.get('vulpi_version')}` (`{report.get('vulpi_commit')}`) · **Examples Revision:** `{report.get('examples_commit')}`",
        f"- **Build Flags:** `{' '.join(env.get('build_flags') or [])}`",
        "",
        "## Binary Sizes (Default vs Stripped)",
        "",
        "| Target | Default (KB) | Default (MiB) | Stripped (KB) | Stripped (MiB) | Build Command |",
        "|---|---:|---:|---:|---:|---|",
    ]
    for art in report.get("artifacts", []):
        d = art["default"]
        s = art["stripped"]
        lines.append(
            f"| `{art['name']}` | {d['size_kb']:.1f} ({d['size_bytes']:,} B) | {d['size_mib']:.3f} | "
            f"{s['size_kb']:.1f} ({s['size_bytes']:,} B) | {s['size_mib']:.3f} | `{art['build_command']}` |"
        )

    lines.extend(
        [
            "",
            "## Headless Startup & Smoke Latency (ms)",
            "",
            "| Target | Cold (ms) | Warm n | Warm min | Warm p50 | Warm p95 | Warm max | Direct Peak RSS (MiB) |",
            "|---|---:|---:|---:|---:|---:|---:|---:|",
        ]
    )
    for row in report["benchmarks"]["startup_headless"]:
        c = row["startup_cold"]
        w = row["startup_warm"]
        rss = row["rss"]
        lines.append(
            f"| `{row['label']}` | {c['p50_ms']:.3f} | {w['n']} | {w['min_ms']:.3f} | "
            f"{w['p50_ms']:.3f} | {w['p95_ms']:.3f} | {w['max_ms']:.3f} | {rss['peak_rss_mib']:.3f} |"
        )

    lines.extend(
        [
            "",
            "## Live WebKitGTK Process-Tree PSS (`/proc/<pid>/smaps_rollup`)",
            "",
            "| App | Tree Processes | Total Peak PSS (MiB) | Total Peak RSS (MiB) | Method | Complete PSS |",
            "|---|---:|---:|---:|---|---|",
        ]
    )
    for row in report["benchmarks"]["webview_process_tree_pss"]:
        pt = row["process_tree"]
        lines.append(
            f"| `{row['label']}` | {pt['process_count']} | {pt['peak_pss_mib']:.3f} ({pt['peak_pss_kb']:,} KiB) | "
            f"{pt['peak_rss_mib']:.3f} ({pt['peak_rss_kb']:,} KiB) | `{pt['method']}` | `{pt['pss_complete']}` |"
        )
    for row in report["benchmarks"]["webview_process_tree_pss"]:
        pt = row["process_tree"]
        lines.extend(
            [
                "",
                f"### Process Breakdown: `{row['label']}`",
                "",
                "| PID | PPID | Process (`comm`) | PSS (KiB) | RSS (KiB) | Source |",
                "|---:|---:|---|---:|---:|---|",
            ]
        )
        for p in pt.get("processes", []):
            lines.append(
                f"| {p['pid']} | {p['ppid']} | `{p['comm']}` | {p['pss_kb']:,} | {p['rss_kb']:,} | `{p['source']}` |"
            )

    ipc_in = report["benchmarks"]["ipc_in_process"]
    ipc_e2e = report["benchmarks"]["ipc_e2e_webview"]
    rtt = ipc_e2e["rtt_us"]
    lines.extend(
        [
            "",
            "## IPC Latency & Throughput",
            "",
            "### In-Process Dispatch Floor (`ipc-bench`)",
            "",
            "| Scenario | Iterations | Elapsed (ms) | Throughput (ops/s) | Per op (ns) |",
            "|---|---:|---:|---:|---:|",
        ]
    )
    for sc in ipc_in["scenarios"]:
        lines.append(
            f"| `{sc['name']}` | {sc['iterations']:,} | {sc['elapsed_ms']:.3f} | "
            f"{sc['ops_per_sec']:,.1f} | {sc['ns_per_op']:.1f} |"
        )

    lines.extend(
        [
            "",
            "### End-to-End Live WebKitGTK IPC RTT (`e2e-ipc-bench`)",
            "",
            f"- **Batches / Total round-trips:** `{ipc_e2e['batches']}` batches × `{ipc_e2e['batch_size']}` = `{ipc_e2e['iterations']:,}` calls (`{ipc_e2e['warmup_iterations']}` warmup)",
            f"- **Throughput:** `{ipc_e2e['ops_per_sec']:,.1f} ops/s` (`{ipc_e2e['elapsed_ms']:.3f} ms` total)",
            "",
            "| Metric | Value (µs) |",
            "|---|---:|",
            f"| min | {rtt['min_us']:.3f} |",
            f"| p50 (median) | {rtt['p50_us']:.3f} |",
            f"| p95 | {rtt['p95_us']:.3f} |",
            f"| p99 | {rtt['p99_us']:.3f} |",
            f"| max | {rtt['max_us']:.3f} |",
            f"| mean | {rtt['mean_us']:.3f} |",
            f"| stdev | {rtt['stdev_us']:.3f} |",
        ]
    )

    bin_stream = report["benchmarks"].get("ipc_binary_and_streaming")
    if bin_stream:
        lines.extend(
            [
                "",
                "### Binary IPC (`ipc.BinaryStore` `vulpi://ipc-bin/` vs JSON+Base64)",
                "",
                "| Payload | `BinaryStore` mean (µs) | `BinaryStore` (MiB/s) | JSON+Base64 mean (µs) | JSON+Base64 (MiB/s) | Wire Size (`BinaryStore` vs JSON+B64) | Speedup |",
                "|---|---:|---:|---:|---:|---|---:|",
            ]
        )
        for row in bin_stream.get("payload_comparison", []):
            bs = row["binary_store"]
            jb = row["json_base64"]
            lines.append(
                f"| `{row['label']}` | {bs['mean_us']:.3f} | {bs['throughput_mib_s']:.2f} | "
                f"{jb['mean_us']:.3f} | {jb['throughput_mib_s']:.2f} | "
                f"{bs['wire_bytes']:,} B vs {jb['wire_bytes']:,} B | **{row['speedup_binary_store_over_json_base64']:.2f}x** |"
            )

        ls = bin_stream.get("large_asset_streaming", {})
        if ls:
            lines.extend(
                [
                    "",
                    "### Disk-Backed `206 Range` Asset Streaming (`1 GiB` Fixture)",
                    "",
                    "| Metric | Measured Value |",
                    "|---|---:|",
                    f"| Fixture size | {ls['fixture_size_bytes']:,} B ({ls['fixture_size_gib']:.1f} GiB) |",
                    f"| Chunks streamed | {ls['chunks_streamed']} × {ls['chunk_size_bytes'] // 1024} KiB ({ls['bytes_streamed'] // (1024 * 1024)} MiB across full 1 GiB span) |",
                    f"| Elapsed / Throughput | {ls['elapsed_ms']:.3f} ms · **{ls['throughput_mib_s']:.2f} MiB/s** |",
                    f"| RSS before -> after | {ls['rss_before_kb']:,} KiB -> {ls['rss_after_kb']:,} KiB (delta +{ls['rss_delta_kb']:,} KiB) |",
                    f"| Peak process RSS (`VmHWM`) | {ls['rss_hwm_kb']:,} KiB ({ls['rss_hwm_kb'] / 1024.0:.2f} MiB) |",
                ]
            )

    lines.extend(
        [
            "",
            "## Competitor Probe Status (Same Host)",
            "",
            "| Framework | Status | Reason / Notes |",
            "|---|---|---|",
        ]
    )
    for fw in report.get("competitors", []):
        if fw.get("status") == "ok" and fw.get("measurement"):
            m = fw["measurement"]
            note = (
                f"measured (headless floor: {m['binary_size_mib']:.3f} MiB, "
                f"warm p50 {m['startup_warm']['p50_ms']:.3f} ms)"
            )
        else:
            note = fw.get("skip_reason") or "measured"
        lines.append(
            f"| `{fw['id']}` | `{fw['status']}` | {note} |"
        )

    h2h_data = head_to_head
    if h2h_data is None and DEFAULT_HEAD_TO_HEAD_JSON.exists():
        h2h_data = _load_json(DEFAULT_HEAD_TO_HEAD_JSON)
    if h2h_data is not None:
        h2h_md = h2h.render_head_to_head_markdown(h2h_data).splitlines()
        if h2h_md and h2h_md[0].startswith("# "):
            h2h_md[0] = "## " + h2h_md[0][2:]
        demoted = [
            "### " + line[3:] if line.startswith("## ") else line
            for line in h2h_md
        ]
        lines.extend(["", *demoted])

    dez_data = dez_comparison
    if dez_data is None and DEFAULT_DEZ_COMPARISON_JSON.exists():
        dez_data = _load_json(DEFAULT_DEZ_COMPARISON_JSON)
    if dez_data is not None:
        dez_md = bench_dez.render_dez_comparison_markdown(dez_data).splitlines()
        if dez_md and dez_md[0].startswith("# "):
            dez_md[0] = "## " + dez_md[0][2:]
        demoted_dez = [
            "### " + line[3:] if line.startswith("## ") else line
            for line in dez_md
        ]
        lines.extend(["", *demoted_dez])

    lines.extend(["", "## Methodology Notes", ""])
    for note in report.get("methodology_notes", []):
        lines.append(f"- {note}")
    return "\n".join(lines) + "\n"


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--render-only", action="store_true", help="Regenerate BENCHMARKS.md from results/latest.json")
    ap.add_argument("--check", action="store_true", help="Exit 1 if BENCHMARKS.md differs from results/latest.json rendering")
    ap.add_argument("--latest-json", default=str(REPO_DIR / "results" / "latest.json"))
    ap.add_argument("--md-out", default=str(REPO_DIR / "BENCHMARKS.md"))
    args = ap.parse_args(argv)

    latest_path = Path(args.latest_json)
    md_path = Path(args.md_out)

    if args.render_only or args.check:
        report = _load_json(latest_path)
        rendered = render_benchmarks_markdown(report)
        if args.check:
            current = md_path.read_text(encoding="utf-8") if md_path.exists() else ""
            if current != rendered:
                print("BENCHMARKS.md is out of sync with results/latest.json", file=sys.stderr)
                return 1
            print("BENCHMARKS.md matches results/latest.json")
            return 0
        md_path.write_text(rendered, encoding="utf-8")
        print(f"Wrote {md_path}")
        return 0

    vulpi_dir = Path.home() / ".vmodules" / "vulpi"
    examples_dir = REPO_DIR.parent / "examples"

    artifacts = [
        _artifact_pair(
            "vulpi-cli",
            Path("/tmp/vulpi-cli-v0150"),
            Path("/tmp/vulpi-cli-v0150-stripped"),
            "v -no-parallel -cc gcc -prod -cflags -fno-lto ./vulpi/cmd/vulpi",
        ),
        _artifact_pair(
            "vulpi-headless-minimal",
            Path("/tmp/vulpi-headless-minimal-v0150"),
            Path("/tmp/vulpi-headless-minimal-v0150-stripped"),
            "v -no-parallel -cc gcc -prod -cflags -fno-lto ./vulpi/examples/minimal",
        ),
        _artifact_pair(
            "examples-minimal",
            Path("/tmp/vulpi-ex-minimal-v0150"),
            Path("/tmp/vulpi-ex-minimal-v0150-stripped"),
            "v -no-parallel -cc gcc -prod -cflags -fno-lto examples/minimal",
        ),
        _artifact_pair(
            "examples-desktop-notes-studio",
            Path("/tmp/vulpi-ex-studio-v0150"),
            Path("/tmp/vulpi-ex-studio-v0150-stripped"),
            "v -no-parallel -cc gcc -prod -cflags -fno-lto examples/desktop-notes-studio",
        ),
    ]
    headless_runs = [
        _load_json(Path("/tmp/m5-cli.json")),
        _load_json(Path("/tmp/m5-headless-minimal.json")),
        _load_json(Path("/tmp/m5-ex-minimal-smoke.json")),
        _load_json(Path("/tmp/m5-ex-studio-smoke.json")),
    ]
    webview_runs = [
        _load_json(Path("/tmp/m5-ex-minimal-webview.json")),
        _load_json(Path("/tmp/m5-ex-studio-webview.json")),
    ]
    ipc_in = _load_json(Path("/tmp/vulpi-ipc.json"))
    ipc_e2e = _load_json(Path("/tmp/vulpi-e2e-ipc.json"))
    ipc_bin = _load_json(Path("/tmp/vulpi-binary-ipc.json"))
    comp_probe = _load_json(Path("/tmp/m5-competitors.json"))

    report = build_latest_report(
        vulpi_dir=vulpi_dir,
        examples_dir=examples_dir,
        artifacts=artifacts,
        headless_runs=headless_runs,
        webview_runs=webview_runs,
        ipc_in_process=ipc_in,
        ipc_e2e_webview=ipc_e2e,
        ipc_binary_and_streaming=ipc_bin,
        competitor_probe=comp_probe,
    )
    latest_path.parent.mkdir(parents=True, exist_ok=True)
    latest_path.write_text(json.dumps(report, indent=2, allow_nan=False) + "\n", encoding="utf-8")
    md_path.write_text(render_benchmarks_markdown(report), encoding="utf-8")
    print(f"Wrote {latest_path} and {md_path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
