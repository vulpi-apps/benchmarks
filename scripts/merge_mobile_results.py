#!/usr/bin/env python3
"""Merge per-platform mobile benchmark reports (Android + iOS) into Schema 3.0.0
`results/mobile_head_to_head.json` and an optional Markdown summary.

Cross-OS metrics are never averaged together; Android (`ubuntu-24.04`) and
iOS (`macos-26`) remain strictly separated under `platforms.android` and
`platforms.ios`, each carrying its own `environment`, `run_url`, `run_id`, and
`frameworks[]`.
"""

from __future__ import annotations

import argparse
import json
import sys
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

REPO_DIR = Path(__file__).resolve().parent.parent
if str(REPO_DIR) not in sys.path:
    sys.path.insert(0, str(REPO_DIR))

import bench  # noqa: E402
import run_head_to_head as h2h  # noqa: E402
import run_mobile_benchmarks as rmb  # noqa: E402

SCHEMA_VERSION = bench.SCHEMA_VERSION


def _load_json(path: Path) -> dict[str, Any]:
    return json.loads(path.read_text(encoding="utf-8"))


def _validate_platform_report(data: dict[str, Any], expected_platform: str) -> dict[str, Any]:
    if data.get("schema_version") != SCHEMA_VERSION:
        raise ValueError(
            f"expected schema_version {SCHEMA_VERSION!r}, got {data.get('schema_version')!r}"
        )
    if data.get("platform") != expected_platform:
        raise ValueError(
            f"expected platform {expected_platform!r}, got {data.get('platform')!r}"
        )
    if not isinstance(data.get("frameworks"), list):
        raise ValueError(f"{expected_platform} report missing frameworks list")
    if not isinstance(data.get("environment"), dict):
        raise ValueError(f"{expected_platform} report missing environment object")
    return data


def _platform_block(report: dict[str, Any] | None, platform_name: str) -> dict[str, Any]:
    if report is None:
        return {
            "platform": platform_name,
            "status": "skipped",
            "skip_reason": f"no {platform_name} benchmark artifact provided",
            "generated_at": None,
            "runner_os": "ubuntu-24.04" if platform_name == "android" else "macos-26",
            "run_url": None,
            "run_id": None,
            "environment": None,
            "frameworks": [],
        }
    env = report["environment"]
    gh_meta = env.get("github_actions") or {}
    run_url = report.get("run_url") or gh_meta.get("run_url")
    run_id = report.get("run_id") or gh_meta.get("run_id")
    frameworks = report["frameworks"]
    status = "ok" if any(f.get("status") == "ok" for f in frameworks) else "skipped"
    return {
        "platform": platform_name,
        "status": status,
        "skip_reason": None if status == "ok" else f"all {platform_name} frameworks skipped",
        "generated_at": report.get("generated_at"),
        "runner_os": "ubuntu-24.04" if platform_name == "android" else "macos-26",
        "run_url": run_url,
        "run_id": run_id,
        "environment": env,
        "frameworks": frameworks,
    }


def merge_mobile_reports(
    *,
    android_report: dict[str, Any] | None = None,
    ios_report: dict[str, Any] | None = None,
    existing_merged: dict[str, Any] | None = None,
    env: dict[str, str] | None = None,
) -> dict[str, Any]:
    """Merge Android and iOS Schema 3.0.0 reports into `mobile_head_to_head.json`."""
    if android_report is not None:
        _validate_platform_report(android_report, "android")
        android_block = _platform_block(android_report, "android")
    elif existing_merged and isinstance(existing_merged.get("platforms", {}).get("android"), dict):
        android_block = existing_merged["platforms"]["android"]
    else:
        android_block = _platform_block(None, "android")

    if ios_report is not None:
        _validate_platform_report(ios_report, "ios")
        ios_block = _platform_block(ios_report, "ios")
    elif existing_merged and isinstance(existing_merged.get("platforms", {}).get("ios"), dict):
        ios_block = existing_merged["platforms"]["ios"]
    else:
        ios_block = _platform_block(None, "ios")

    gh_meta = h2h.collect_github_actions_metadata(env)
    merge_run_url = (gh_meta or {}).get("run_url") or android_block.get("run_url") or ios_block.get("run_url")
    merge_run_id = (gh_meta or {}).get("run_id") or android_block.get("run_id") or ios_block.get("run_id")

    notes: list[str] = []
    for src in (android_report, ios_report):
        if src:
            for note in src.get("methodology_notes", []):
                if note not in notes:
                    notes.append(note)
    if not notes:
        notes = [
            "Android and iOS benchmarks are measured independently on ubuntu-24.04 and macos-26 runners and are never averaged across OSes.",
            "Intermediate build caches are purged after recording each framework's `dev_workspace_bytes`.",
        ]

    return {
        "schema_version": SCHEMA_VERSION,
        "generated_at": datetime.now(timezone.utc).isoformat(),
        "run_url": merge_run_url,
        "run_id": merge_run_id,
        "run_urls": {
            "android": android_block.get("run_url"),
            "ios": ios_block.get("run_url"),
        },
        "run_ids": {
            "android": android_block.get("run_id"),
            "ios": ios_block.get("run_id"),
        },
        "environment": {
            "android": android_block.get("environment"),
            "ios": ios_block.get("environment"),
        },
        "platforms": {
            "android": android_block,
            "ios": ios_block,
        },
        "methodology_notes": notes,
    }


def render_mobile_head_to_head_markdown(merged: dict[str, Any]) -> str:
    lines = [
        "# Mobile Head-to-Head Benchmarks (Android & iOS)",
        "",
        f"- **Schema version:** `{merged['schema_version']}`",
        f"- **Generated (UTC):** `{merged['generated_at']}`",
    ]
    if merged.get("run_url"):
        lines.append(f"- **Run URL:** {merged['run_url']}")

    for plat_key, title in (("android", "Android (`ubuntu-24.04`)"), ("ios", "iOS (`macos-26`)")):
        block = merged["platforms"][plat_key]
        lines.extend(["", f"## {title}", ""])
        if block.get("run_url"):
            lines.append(f"- **GitHub Actions Run:** {block['run_url']}")
        fws = block.get("frameworks") or []
        if not fws:
            lines.append(f"- **Status:** `{block.get('status', 'skipped')}` ({block.get('skip_reason') or 'no results'})")
            continue
        lines.extend(
            [
                "",
                "| Framework | Status | Clean Build (s) | Incr Rebuild (s) | Artifact Size | Dev Workspace | Cold Launch p50 (ms) | Memory | Notes |",
                "|---|---|---:|---:|---:|---:|---:|---:|---|",
            ]
        )
        for fw in fws:
            cb = f"{fw['clean_build_s']:.2f}" if fw.get("clean_build_s") is not None else "n/a"
            ib = f"{fw['incremental_rebuild_s']:.2f}" if fw.get("incremental_rebuild_s") is not None else "n/a"
            art = rmb._fmt_bytes(fw.get("artifact_size_bytes"))
            ws = rmb._fmt_bytes(fw.get("dev_workspace_bytes"))
            cl = fw.get("cold_launch_ms") or {}
            cl_str = f"{cl['p50_ms']:.1f}" if cl.get("p50_ms") is not None else "n/a"
            mem = fw.get("memory_kib") or {}
            mem_val = mem.get("pss_kib") or mem.get("footprint_kib") or mem.get("rss_kib")
            mem_str = f"{mem_val / 1024.0:.1f} MiB" if mem_val is not None else "n/a"
            note = fw.get("skip_reason") or fw.get("runtime_skip_reason") or "ok"
            lines.append(
                f"| `{fw['name']}` | `{fw['status']}` | {cb} | {ib} | {art} | {ws} | {cl_str} | {mem_str} | {note} |"
            )

    lines.extend(["", "## Methodology Notes", ""])
    for note in merged.get("methodology_notes", []):
        lines.append(f"- {note}")
    return "\n".join(lines) + "\n"


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--android", default=None, help="Path to Android mobile benchmark JSON")
    ap.add_argument("--ios", default=None, help="Path to iOS mobile benchmark JSON")
    ap.add_argument(
        "--existing",
        default=None,
        help="Optional existing mobile_head_to_head.json to preserve un-updated platform",
    )
    ap.add_argument(
        "--output",
        default=str(REPO_DIR / "results" / "mobile_head_to_head.json"),
        help="Output merged JSON path",
    )
    ap.add_argument("--md-out", default=None, help="Optional Markdown summary path")
    args = ap.parse_args(argv)

    if not args.android and not args.ios:
        ap.error("at least one of --android or --ios is required")

    android_data = _load_json(Path(args.android)) if args.android else None
    ios_data = _load_json(Path(args.ios)) if args.ios else None
    existing_data = (
        _load_json(Path(args.existing))
        if args.existing and Path(args.existing).is_file()
        else None
    )

    merged = merge_mobile_reports(
        android_report=android_data,
        ios_report=ios_data,
        existing_merged=existing_data,
    )
    out_path = Path(args.output)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(json.dumps(merged, indent=2, allow_nan=False) + "\n", encoding="utf-8")
    if args.md_out:
        md_path = Path(args.md_out)
        md_path.parent.mkdir(parents=True, exist_ok=True)
        md_path.write_text(render_mobile_head_to_head_markdown(merged), encoding="utf-8")
    print(f"Wrote merged mobile benchmark report to {out_path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
