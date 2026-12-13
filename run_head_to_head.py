#!/usr/bin/env python3
"""Sequential same-host head-to-head competitor benchmark runner.

Compares Vulpi (real WebKitGTK 4.1 GUI app `examples/minimal`) against Tauri v2,
Wails v2, Electron, and Neutralinojs on the exact same host:
  - Clean release build time (`clean_build_s`)
  - Incremental rebuild time after a 1-line comment edit (`incremental_rebuild_s`)
  - Stripped binary and shippable distribution sizes (`binary_size_bytes`, `distribution_size_bytes`)
  - Real dev workspace disk usage after clean release build (`dev_workspace_bytes`, `dev_breakdown_bytes`)
  - Live GUI process-tree PSS/RSS after settling 3s (`live_webview_tree_pss_kib`, `live_webview_tree_rss_kib`, `process_count`)
  - Live WebView end-to-end IPC RTT (`e2e_ipc_rtt_p50_us`, `e2e_ipc_rtt_p95_us`, `e2e_ipc_ops_per_sec`)

Never fabricates or imports third-party numbers; unavailable or incompatible
frameworks are recorded as `"skipped"` with exact reasons.
"""

from __future__ import annotations

import argparse
import contextlib
import json
import os
import re
import shutil
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any, Iterator

import bench

REPO_DIR = Path(__file__).resolve().parent
APPS_DIR = REPO_DIR / "apps"
SCHEMA_VERSION = bench.SCHEMA_VERSION
FRAMEWORK_IDS = ("vulpi", "tauri", "wails", "electron", "neutralinojs")


ANSI_ESCAPE_RE = re.compile(r"\x1b\[[0-9;]*m")


def _format_cmd_error(res: subprocess.CompletedProcess[str], limit: int = 800) -> str:
    """Strip ANSI escapes and return the tail of stderr/stdout where compiler errors appear."""
    raw = (res.stderr or res.stdout or "").strip()
    clean = ANSI_ESCAPE_RE.sub("", raw)
    if clean:
        print(clean[-4000:], file=sys.stderr)
    return clean[-limit:] if len(clean) > limit else clean


def _probe_neu_version() -> str | None:
    """Extract the Neutralinojs CLI version string, ignoring ASCII art."""
    if shutil.which("neu") is None:
        return None
    for args in (["neu", "version"], ["neu", "--version"]):
        res = _run_cmd(args, timeout=5)
        text = ANSI_ESCAPE_RE.sub("", (res.stdout or res.stderr or ""))
        for line in text.splitlines():
            stripped = line.strip()
            if not stripped:
                continue
            if "neu CLI" in stripped or re.search(r"\bv?\d+\.\d+\.\d+\b", stripped):
                return stripped
    return None


def _run_cmd(
    cmd: list[str],
    *,
    cwd: Path | None = None,
    env: dict[str, str] | None = None,
    timeout: int = 900,
) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        cmd,
        cwd=str(cwd) if cwd else None,
        env=env,
        capture_output=True,
        text=True,
        timeout=timeout,
        check=False,
    )


def _timed_cmd(
    cmd: list[str],
    *,
    cwd: Path | None = None,
    env: dict[str, str] | None = None,
    timeout: int = 900,
) -> tuple[float, subprocess.CompletedProcess[str]]:
    t0 = time.perf_counter()
    res = _run_cmd(cmd, cwd=cwd, env=env, timeout=timeout)
    return time.perf_counter() - t0, res


def _strip_binary(path: Path) -> None:
    strip_bin = shutil.which("strip")
    if strip_bin and path.is_file():
        res = _run_cmd([strip_bin, "--strip-all", str(path)], timeout=60)
        if res.returncode != 0:
            raise RuntimeError(f"strip failed on {path}: {res.stderr.strip()}")


@contextlib.contextmanager
def _touched_comment(source_file: Path, comment_line: str) -> Iterator[None]:
    """Append a single comment line temporarily and always restore original bytes."""
    original = source_file.read_bytes()
    try:
        suffix = b"\n" if original and not original.endswith(b"\n") else b""
        source_file.write_bytes(original + suffix + comment_line.encode("utf-8") + b"\n")
        yield
    finally:
        source_file.write_bytes(original)


def _dir_size_bytes(path: Path) -> int:
    if not path.exists() or path.is_symlink():
        return 0
    if path.is_file():
        return path.stat().st_size
    total = 0
    stack = [path]
    while stack:
        cur = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    if entry.name == ".git" or entry.is_symlink():
                        continue
                    if entry.is_dir(follow_symlinks=False):
                        stack.append(Path(entry.path))
                    elif entry.is_file(follow_symlinks=False):
                        total += entry.stat(follow_symlinks=False).st_size
        except OSError:
            continue
    return total


def measure_workspace_disk_usage(
    workspace_dir: Path,
    *,
    build_subdirs: tuple[str, ...] = ("target",),
    cache_dirs: list[Path] | None = None,
    extra_build_files: list[Path] | None = None,
) -> dict[str, Any]:
    """Measure real dev workspace bytes after clean release build (excluding .git and symlinks)."""
    target_or_build_cache = 0
    node_modules = 0
    sources_and_assets = 0

    build_set = set(build_subdirs)
    if workspace_dir.exists() and not workspace_dir.is_symlink():
        stack: list[tuple[Path, str]] = [(workspace_dir, "sources")]
        while stack:
            cur, bucket = stack.pop()
            try:
                with os.scandir(cur) as it:
                    for entry in it:
                        if entry.name == ".git" or entry.is_symlink():
                            continue
                        if entry.is_dir(follow_symlinks=False):
                            next_bucket = bucket
                            if bucket == "sources":
                                if entry.name == "node_modules":
                                    next_bucket = "node_modules"
                                elif entry.name in build_set:
                                    next_bucket = "build"
                            stack.append((Path(entry.path), next_bucket))
                        elif entry.is_file(follow_symlinks=False):
                            sz = entry.stat(follow_symlinks=False).st_size
                            if bucket == "build":
                                target_or_build_cache += sz
                            elif bucket == "node_modules":
                                node_modules += sz
                            else:
                                sources_and_assets += sz
            except OSError:
                continue

    for cdir in cache_dirs or []:
        target_or_build_cache += _dir_size_bytes(cdir)
    for bfile in extra_build_files or []:
        if bfile.exists() and not bfile.is_symlink() and bfile.is_file():
            target_or_build_cache += bfile.stat().st_size

    total = target_or_build_cache + node_modules + sources_and_assets
    return {
        "dev_workspace_bytes": total,
        "dev_breakdown_bytes": {
            "target_or_build_cache": target_or_build_cache,
            "node_modules": node_modules,
            "sources_and_assets": sources_and_assets,
        },
    }


def _git_describe(repo: Path | None) -> str | None:
    if repo is None or not (repo / ".git").exists():
        return None
    res = _run_cmd(["git", "-C", str(repo), "describe", "--tags", "--always", "--dirty"], timeout=5)
    return res.stdout.strip() or None if res.returncode == 0 else None


def _git_short_rev(repo: Path | None) -> str | None:
    if repo is None or not (repo / ".git").exists():
        return None
    res = _run_cmd(["git", "-C", str(repo), "rev-parse", "--short", "HEAD"], timeout=5)
    return res.stdout.strip() or None if res.returncode == 0 else None


def resolve_vulpi_dir(vulpi_dir: Path | None = None) -> Path | None:
    """Locate a valid Vulpi checkout (containing v.mod and webview/webview.v)."""
    candidates: list[Path] = []
    if vulpi_dir is not None:
        candidates.append(vulpi_dir)
    env_dir = os.environ.get("VULPI_DIR", "").strip()
    if env_dir:
        candidates.append(Path(env_dir))
    candidates.append(REPO_DIR.parent / "vulpi")
    for cand in candidates:
        resolved = cand.resolve()
        if (resolved / "v.mod").exists() and (resolved / "webview" / "webview.v").exists():
            return resolved
    return None


def resolve_examples_dir(examples_dir: Path | None = None) -> Path | None:
    """Locate a valid vulpi-apps/examples checkout containing minimal/main.v."""
    candidates: list[Path] = []
    if examples_dir is not None:
        candidates.append(examples_dir)
    env_dir = os.environ.get("EXAMPLES_DIR", "").strip()
    if env_dir:
        candidates.append(Path(env_dir))
    candidates.append(REPO_DIR.parent / "examples")
    for cand in candidates:
        resolved = cand.resolve()
        if (resolved / "minimal" / "main.v").exists():
            return resolved
    return None


@contextlib.contextmanager
def ensure_display(base_env: dict[str, str] | None = None) -> Iterator[dict[str, str]]:
    """Ensure DISPLAY or WAYLAND_DISPLAY is set without wrapping child binaries in xvfb-run.

    Wrapping individual binaries with `xvfb-run` makes `Xvfb` a child of the
    measured PID; starting `Xvfb` once at the harness level keeps `proc.pid`
    strictly equal to the benchmarked application root process.
    """
    env = dict(base_env if base_env is not None else os.environ)
    if env.get("DISPLAY") or env.get("WAYLAND_DISPLAY"):
        yield env
        return

    xvfb_bin = shutil.which("Xvfb")
    if not xvfb_bin:
        yield env
        return

    r_fd, w_fd = os.pipe()
    proc: subprocess.Popen[bytes] | None = None
    try:
        proc = subprocess.Popen(
            [xvfb_bin, "-displayfd", str(w_fd), "-screen", "0", "1280x800x24", "-nolisten", "tcp"],
            pass_fds=(w_fd,),
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        os.close(w_fd)
        w_fd = -1
        display_num = os.read(r_fd, 64).decode("utf-8", errors="replace").strip()
        if display_num:
            env["DISPLAY"] = f":{display_num}"
        yield env
    finally:
        if w_fd >= 0:
            os.close(w_fd)
        os.close(r_fd)
        if proc is not None and proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(timeout=3)


def measure_settled_gui_tree(
    binary: str,
    args: list[str],
    *,
    runs: int = 3,
    settle_ms: int = 3000,
    sample_count: int = 3,
    sample_interval_ms: int = 100,
    env: dict[str, str] | None = None,
) -> dict[str, Any]:
    """Launch GUI app, verify it stays open through `settle_ms`, and measure process-tree PSS/RSS."""
    if not sys.platform.startswith("linux"):
        return {
            "status": "skipped",
            "reason": f"Linux /proc/<pid>/smaps_rollup measurement requires Linux (got {sys.platform})",
            "live_webview_tree_pss_kib": None,
            "live_webview_tree_rss_kib": None,
            "process_count": None,
            "processes": [],
        }

    run_snapshots: list[dict[str, Any]] = []
    pss_samples_kb: list[int] = []
    rss_samples_kb: list[int] = []

    for _ in range(max(1, runs)):
        proc = subprocess.Popen(
            [binary, *args],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            env=env,
        )
        early_exit_code: int | None = None
        early_stderr = ""
        settled_snaps: list[dict[str, Any]] = []
        try:
            deadline = time.monotonic() + (settle_ms / 1000.0)
            while time.monotonic() < deadline:
                rc = proc.poll()
                if rc is not None:
                    early_exit_code = rc
                    if proc.stderr:
                        early_stderr = proc.stderr.read().decode("utf-8", errors="replace").strip()
                    break
                time.sleep(0.1)

            if early_exit_code is not None:
                return {
                    "status": "early_exit",
                    "reason": (
                        f"process exited after <{settle_ms}ms with code {early_exit_code}"
                        + (f": {early_stderr[:400]}" if early_stderr else "")
                    ),
                    "live_webview_tree_pss_kib": None,
                    "live_webview_tree_rss_kib": None,
                    "process_count": None,
                    "processes": [],
                }

            for idx in range(max(1, sample_count)):
                if proc.poll() is not None:
                    break
                snap = bench.collect_linux_process_tree(proc.pid)
                if snap.get("status") == "ok":
                    settled_snaps.append(snap)
                if idx + 1 < sample_count:
                    time.sleep(sample_interval_ms / 1000.0)
        finally:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait(timeout=3)
            if proc.stderr:
                proc.stderr.close()

        if not settled_snaps:
            return {
                "status": "unobserved",
                "reason": "process tree unreadable after settle window",
                "live_webview_tree_pss_kib": None,
                "live_webview_tree_rss_kib": None,
                "process_count": None,
                "processes": [],
            }

        best = max(
            settled_snaps,
            key=lambda s: (s.get("process_count") or 0, s.get("total_pss_kb") or -1, s.get("total_rss_kb") or -1),
        )
        run_snapshots.append(best)
        if best.get("total_pss_kb") is not None:
            pss_samples_kb.append(int(best["total_pss_kb"]))
        if best.get("total_rss_kb") is not None:
            rss_samples_kb.append(int(best["total_rss_kb"]))

    rep = max(
        run_snapshots,
        key=lambda s: (s.get("total_pss_kb") or -1, s.get("total_rss_kb") or -1),
    )
    med_pss = int(round(statistics.median(pss_samples_kb))) if pss_samples_kb else None
    med_rss = int(round(statistics.median(rss_samples_kb))) if rss_samples_kb else None
    peak_pss = max(pss_samples_kb) if pss_samples_kb else None
    peak_rss = max(rss_samples_kb) if rss_samples_kb else None

    return {
        "status": "ok",
        "method": rep["method"],
        "settle_ms": settle_ms,
        "runs_observed": len(run_snapshots),
        "pss_complete": rep["pss_complete"],
        "live_webview_tree_pss_kib": med_pss,
        "live_webview_tree_rss_kib": med_rss,
        "peak_pss_kib": peak_pss,
        "peak_rss_kib": peak_rss,
        "pss_samples_kib": pss_samples_kb,
        "rss_samples_kib": rss_samples_kb,
        "process_count": rep["process_count"],
        "processes": rep["processes"],
    }


def summarize_ipc_samples(
    samples_us: list[float],
    *,
    iterations: int,
    elapsed_ms: float,
    unit: str,
    extra: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Compute p50/p95/ops_per_sec IPC summary without NaN/div-by-zero."""
    if not samples_us:
        return {
            "status": "error",
            "skip_reason": "empty IPC sample list",
            "p50_us": None,
            "p95_us": None,
            "ops_per_sec": None,
        }
    p50 = round(statistics.median(samples_us), 3)
    p95 = round(bench.percentile(samples_us, 95), 3)
    ops = round(iterations * 1000.0 / elapsed_ms, 1) if elapsed_ms > 0 else 0.0
    out: dict[str, Any] = {
        "status": "ok",
        "skip_reason": None,
        "unit": unit,
        "iterations": iterations,
        "elapsed_ms": round(elapsed_ms, 3),
        "p50_us": p50,
        "p95_us": p95,
        "min_us": round(min(samples_us), 3),
        "max_us": round(max(samples_us), 3),
        "mean_us": round(statistics.fmean(samples_us), 3),
        "ops_per_sec": ops,
    }
    if extra:
        out.update(extra)
    return out


def _parse_tauri_version(apps_tauri: Path) -> str | None:
    lock = apps_tauri / "Cargo.lock"
    if lock.exists():
        m = re.search(r'name = "tauri"\s+version = "([^"]+)"', lock.read_text(encoding="utf-8"))
        if m:
            return m.group(1)
    toml = apps_tauri / "Cargo.toml"
    if toml.exists():
        m = re.search(r'tauri\s*=\s*\{[^}]*version\s*=\s*"([^"]+)"', toml.read_text(encoding="utf-8"))
        if m:
            return m.group(1)
    return None


def _parse_wails_version(apps_wails: Path) -> str | None:
    gomod = apps_wails / "go.mod"
    if gomod.exists():
        m = re.search(r"github\.com/wailsapp/wails/v2\s+(v[^\s]+)", gomod.read_text(encoding="utf-8"))
        if m:
            return m.group(1)
    return None


def _parse_electron_version(apps_electron: Path) -> str | None:
    pkg = apps_electron / "node_modules" / "electron" / "package.json"
    if pkg.exists():
        try:
            return str(json.loads(pkg.read_text(encoding="utf-8")).get("version"))
        except (OSError, json.JSONDecodeError):
            pass
    return None


def collect_versions(
    *,
    vulpi_dir: Path | None,
    examples_dir: Path | None,
    apps_dir: Path = APPS_DIR,
) -> dict[str, Any]:
    """Collect exact toolchain and framework versions on the current machine."""
    return {
        "v": bench._probe_cmd_version(["v", "version"]),
        "vulpi": _git_describe(vulpi_dir),
        "vulpi_commit": _git_short_rev(vulpi_dir),
        "examples_commit": _git_short_rev(examples_dir),
        "gcc": bench._probe_cmd_version(["gcc", "--version"]),
        "rustc": bench._probe_cmd_version(["rustc", "--version"]),
        "cargo": bench._probe_cmd_version(["cargo", "--version"]),
        "tauri": _parse_tauri_version(apps_dir / "tauri"),
        "go": bench._probe_cmd_version(["go", "version"]),
        "wails": _parse_wails_version(apps_dir / "wails"),
        "node": bench._probe_cmd_version(["node", "--version"]),
        "npm": bench._probe_cmd_version(["npm", "--version"]),
        "electron": _parse_electron_version(apps_dir / "electron"),
        "neutralinojs_cli": _probe_neu_version(),
    }


def collect_github_actions_metadata(env: dict[str, str] | None = None) -> dict[str, Any] | None:
    """Return GitHub Actions run metadata when running inside CI, else None."""
    environ = env if env is not None else os.environ
    run_id = environ.get("GITHUB_RUN_ID", "").strip()
    repo = environ.get("GITHUB_REPOSITORY", "").strip()
    if not run_id or not repo:
        return None
    server = environ.get("GITHUB_SERVER_URL", "https://github.com").rstrip("/")
    return {
        "run_url": f"{server}/{repo}/actions/runs/{run_id}",
        "run_id": run_id,
        "run_number": environ.get("GITHUB_RUN_NUMBER"),
        "workflow": environ.get("GITHUB_WORKFLOW"),
        "repository": repo,
        "ref": environ.get("GITHUB_REF"),
        "sha": environ.get("GITHUB_SHA"),
    }


def _skipped_entry(
    *,
    fid: str,
    name: str,
    framework: str,
    version: str | None,
    core_language: str,
    webview_engine: str,
    reason: str,
    build_command: str | None = None,
    clean_build_s: float | None = None,
    binary_size_bytes: int | None = None,
    distribution_size_bytes: int | None = None,
    dev_workspace_bytes: int | None = None,
    dev_breakdown_bytes: dict[str, int] | None = None,
) -> dict[str, Any]:
    return {
        "id": fid,
        "name": name,
        "framework": framework,
        "version": version,
        "core_language": core_language,
        "webview_engine": webview_engine,
        "status": "skipped",
        "skip_reason": reason,
        "build_command": build_command,
        "clean_build_s": clean_build_s,
        "incremental_rebuild_s": None,
        "binary_size_bytes": binary_size_bytes,
        "distribution_size_bytes": distribution_size_bytes,
        "dev_workspace_bytes": dev_workspace_bytes,
        "dev_breakdown_bytes": dev_breakdown_bytes,
        "live_webview_tree_pss_kib": None,
        "live_webview_tree_rss_kib": None,
        "process_count": None,
        "processes": [],
        "e2e_ipc_rtt_p50_us": None,
        "e2e_ipc_rtt_p95_us": None,
        "e2e_ipc_ops_per_sec": None,
        "e2e_ipc_details": {"status": "skipped", "skip_reason": reason},
    }


def _stage_vulpi_minimal_workspace(
    examples_dir: Path,
    vulpi_dir: Path,
    tmp_dir: Path,
) -> tuple[Path, Path, Path, Path]:
    """Create an isolated Vulpi project workspace for examples/minimal with v.mod and caches."""
    vulpi_ws = tmp_dir / "vulpi-minimal-ws"
    if vulpi_ws.exists():
        shutil.rmtree(vulpi_ws)
    vulpi_ws.mkdir(parents=True, exist_ok=True)
    shutil.copy2(examples_dir / "minimal" / "main.v", vulpi_ws / "main.v")
    (vulpi_ws / "v.mod").write_text(
        "Module {\n"
        "\tname: 'vulpi_minimal'\n"
        "\tdescription: 'Minimal Vulpi benchmark target'\n"
        "\tversion: '0.16.3'\n"
        "\tlicense: 'MIT'\n"
        "\tdependencies: []\n"
        "}\n",
        encoding="utf-8",
    )

    vmodules_dir = tmp_dir / "vulpi-vmodules"
    vmodules_dir.mkdir(parents=True, exist_ok=True)
    vulpi_link = vmodules_dir / "vulpi"
    if vulpi_link.is_symlink() or vulpi_link.exists():
        vulpi_link.unlink()
    vulpi_link.symlink_to(vulpi_dir)

    vtmp_dir = tmp_dir / "vulpi-vtmp"
    vcache_dir = tmp_dir / "vulpi-vcache"
    vtmp_dir.mkdir(parents=True, exist_ok=True)
    vcache_dir.mkdir(parents=True, exist_ok=True)
    return vulpi_ws, vmodules_dir, vtmp_dir, vcache_dir


def _resolve_vulpi_cli(
    vulpi_dir: Path,
    tmp_dir: Path,
    env: dict[str, str],
    vulpi_bin: Path | None = None,
) -> str:
    """Return path to the vulpi CLI binary, compiling ./cmd/vulpi into tmp_dir if needed."""
    if vulpi_bin is not None:
        resolved = vulpi_bin.resolve()
        if resolved.is_file():
            return str(resolved)
        raise RuntimeError(f"--vulpi-bin not found at {vulpi_bin}")

    on_path = shutil.which("vulpi")
    if on_path:
        return on_path

    cli_out = tmp_dir / "vulpi-cli"
    if not cli_out.is_file():
        build_env = env.copy()
        build_env.setdefault("VJOBS", "1")
        res = _run_cmd(
            [
                "v",
                "-no-parallel",
                "-cc",
                "gcc",
                "-prod",
                "-path",
                f"{vulpi_dir.parent}|@vlib|@vmodules",
                "-o",
                str(cli_out),
                str(vulpi_dir / "cmd" / "vulpi"),
            ],
            env=build_env,
            timeout=300,
        )
        if res.returncode != 0 or not cli_out.is_file():
            raise RuntimeError(f"failed to compile vulpi CLI: {_format_cmd_error(res)}")
    return str(cli_out)


def _bench_vulpi(
    *,
    vulpi_dir: Path | None,
    examples_dir: Path | None,
    tmp_dir: Path,
    env: dict[str, str],
    rss_runs: int,
    settle_ms: int,
    vulpi_bin: Path | None = None,
) -> dict[str, Any]:
    fid = "vulpi"
    name = "Vulpi (examples/minimal)"
    core_language = "V"
    webview_engine = "OS system webview (WebKitGTK 4.1)"
    version = _git_describe(vulpi_dir)

    if not shutil.which("v"):
        return _skipped_entry(
            fid=fid, name=name, framework="vulpi", version=version,
            core_language=core_language, webview_engine=webview_engine,
            reason="missing toolchain: v",
        )
    if vulpi_dir is None:
        return _skipped_entry(
            fid=fid, name=name, framework="vulpi", version=version,
            core_language=core_language, webview_engine=webview_engine,
            reason="vulpi checkout not found (set VULPI_DIR or clone ../vulpi)",
        )
    if examples_dir is None:
        return _skipped_entry(
            fid=fid, name=name, framework="vulpi", version=version,
            core_language=core_language, webview_engine=webview_engine,
            reason="vulpi-apps/examples checkout not found (set EXAMPLES_DIR or clone ../examples)",
        )

    vulpi_ws, vmodules_dir, vtmp_dir, vcache_dir = _stage_vulpi_minimal_workspace(
        examples_dir, vulpi_dir, tmp_dir
    )
    vulpi_cli = _resolve_vulpi_cli(vulpi_dir, tmp_dir, env, vulpi_bin=vulpi_bin)
    main_v = vulpi_ws / "main.v"
    out_bin = vulpi_ws / "target" / "release" / "vulpi_minimal"
    build_cmd = [vulpi_cli, "build", "--profile", "release", "."]
    build_cmd_str = (
        'vulpi build --profile release (v -prod -cflags "-Os -ffunction-sections '
        '-fdata-sections -fno-lto" -ldflags "-Wl,--gc-sections" && strip --strip-all)'
    )

    build_env = env.copy()
    build_env.setdefault("VJOBS", "1")
    build_env["VMODULES"] = str(vmodules_dir)
    build_env["VTMP"] = str(vtmp_dir)
    build_env["VCACHE"] = str(vcache_dir)

    t0 = time.perf_counter()
    res = _run_cmd(build_cmd, cwd=vulpi_ws, env=build_env, timeout=300)
    if res.returncode != 0 or not out_bin.is_file():
        return _skipped_entry(
            fid=fid, name=name, framework="vulpi", version=version,
            core_language=core_language, webview_engine=webview_engine,
            build_command=build_cmd_str,
            reason=f"vulpi clean build failed: {_format_cmd_error(res)}",
        )
    clean_build_s = round(time.perf_counter() - t0, 3)

    disk = measure_workspace_disk_usage(
        vulpi_ws,
        cache_dirs=[vtmp_dir, vcache_dir],
        build_subdirs=("target",),
    )

    with _touched_comment(main_v, "// bench incremental rebuild touch"):
        t1 = time.perf_counter()
        inc_res = _run_cmd(build_cmd, cwd=vulpi_ws, env=build_env, timeout=300)
        if inc_res.returncode != 0 or not out_bin.is_file():
            raise RuntimeError(f"vulpi incremental rebuild failed: {_format_cmd_error(inc_res)}")
        incremental_rebuild_s = round(time.perf_counter() - t1, 3)

    bin_size = out_bin.stat().st_size

    if not (env.get("DISPLAY") or env.get("WAYLAND_DISPLAY")):
        return _skipped_entry(
            fid=fid, name=name, framework="vulpi", version=version,
            core_language=core_language, webview_engine=webview_engine,
            build_command=build_cmd_str, clean_build_s=clean_build_s,
            binary_size_bytes=bin_size, distribution_size_bytes=bin_size,
            dev_workspace_bytes=disk["dev_workspace_bytes"],
            dev_breakdown_bytes=disk["dev_breakdown_bytes"],
            reason="display unavailable (DISPLAY/WAYLAND_DISPLAY unset)",
        )

    mem = measure_settled_gui_tree(
        str(out_bin), [], runs=rss_runs, settle_ms=settle_ms, env=env
    )
    if mem["status"] != "ok":
        return _skipped_entry(
            fid=fid, name=name, framework="vulpi", version=version,
            core_language=core_language, webview_engine=webview_engine,
            build_command=build_cmd_str, clean_build_s=clean_build_s,
            binary_size_bytes=bin_size, distribution_size_bytes=bin_size,
            dev_workspace_bytes=disk["dev_workspace_bytes"],
            dev_breakdown_bytes=disk["dev_breakdown_bytes"],
            reason=mem.get("reason", "GUI memory measurement failed"),
        )

    e2e_out = tmp_dir / "vulpi-e2e-ipc.json"
    e2e_env = env.copy()
    e2e_env.update(
        {
            "CI": "true",
            "VULPI_DIR": str(vulpi_dir),
            "BATCHES": "50",
            "BATCH_SIZE": "100",
            "WARMUP": "100",
            "OUTPUT": str(e2e_out),
            "E2E_IPC_BENCH_BINARY": str(tmp_dir / "vulpi-e2e-ipc-bench"),
        }
    )
    e2e_res = _run_cmd(["bash", str(REPO_DIR / "run-e2e-ipc-bench.sh")], env=e2e_env, timeout=300)
    if e2e_res.returncode == 0 and e2e_out.exists():
        e2e_raw = json.loads(e2e_out.read_text(encoding="utf-8"))
        rtt = e2e_raw["rtt_us"]
        e2e_details: dict[str, Any] = {
            "status": "ok",
            "skip_reason": None,
            "unit": rtt.get("unit", "us_per_round_trip_batch_mean"),
            "batches": e2e_raw["batches"],
            "batch_size": e2e_raw["batch_size"],
            "iterations": e2e_raw["iterations"],
            "elapsed_ms": e2e_raw["elapsed_ms"],
            "p50_us": rtt["p50_us"],
            "p95_us": rtt["p95_us"],
            "min_us": rtt["min_us"],
            "max_us": rtt["max_us"],
            "mean_us": rtt["mean_us"],
            "ops_per_sec": e2e_raw["ops_per_sec"],
        }
    else:
        e2e_details = {
            "status": "error",
            "skip_reason": (e2e_res.stderr or e2e_res.stdout).strip()[:300] or "e2e-ipc-bench failed",
            "p50_us": None,
            "p95_us": None,
            "ops_per_sec": None,
        }

    return {
        "id": fid,
        "name": name,
        "framework": "vulpi",
        "version": version,
        "core_language": core_language,
        "webview_engine": webview_engine,
        "status": "ok",
        "skip_reason": None,
        "build_command": build_cmd_str,
        "clean_build_s": clean_build_s,
        "incremental_rebuild_s": incremental_rebuild_s,
        "binary_size_bytes": bin_size,
        "distribution_size_bytes": bin_size,
        "dev_workspace_bytes": disk["dev_workspace_bytes"],
        "dev_breakdown_bytes": disk["dev_breakdown_bytes"],
        "live_webview_tree_pss_kib": mem["live_webview_tree_pss_kib"],
        "live_webview_tree_rss_kib": mem["live_webview_tree_rss_kib"],
        "process_count": mem["process_count"],
        "processes": mem["processes"],
        "process_tree_details": mem,
        "e2e_ipc_rtt_p50_us": e2e_details.get("p50_us"),
        "e2e_ipc_rtt_p95_us": e2e_details.get("p95_us"),
        "e2e_ipc_ops_per_sec": e2e_details.get("ops_per_sec"),
        "e2e_ipc_details": e2e_details,
    }


def _bench_tauri(
    *,
    apps_dir: Path,
    tmp_dir: Path,
    env: dict[str, str],
    rss_runs: int,
    settle_ms: int,
) -> dict[str, Any]:
    fid = "tauri"
    name = "Tauri v2"
    core_language = "Rust"
    webview_engine = "OS system webview (WebKitGTK 4.1)"
    app_dir = apps_dir / "tauri"
    version = _parse_tauri_version(app_dir)
    build_cmd_str = "cargo build --release (opt-level='s', lto=true, codegen-units=1, strip=true, panic='abort')"

    if not shutil.which("cargo") or not shutil.which("rustc"):
        return _skipped_entry(
            fid=fid, name=name, framework="tauri", version=version,
            core_language=core_language, webview_engine=webview_engine,
            build_command=build_cmd_str, reason="missing toolchain(s): cargo/rustc",
        )

    # Pre-fetch crates so network download does not inflate compile time, then clean target/
    fetch_res = _run_cmd(["cargo", "fetch"], cwd=app_dir, env=env, timeout=300)
    if fetch_res.returncode != 0:
        return _skipped_entry(
            fid=fid, name=name, framework="tauri", version=version,
            core_language=core_language, webview_engine=webview_engine,
            build_command=build_cmd_str,
            reason=f"cargo fetch failed: {_format_cmd_error(fetch_res)}",
        )
    version = _parse_tauri_version(app_dir)
    _run_cmd(["cargo", "clean"], cwd=app_dir, env=env, timeout=120)

    clean_s, build_res = _timed_cmd(["cargo", "build", "--release"], cwd=app_dir, env=env, timeout=900)
    if build_res.returncode != 0:
        return _skipped_entry(
            fid=fid, name=name, framework="tauri", version=version,
            core_language=core_language, webview_engine=webview_engine,
            build_command=build_cmd_str,
            reason=f"cargo build --release failed: {_format_cmd_error(build_res)}",
        )
    clean_build_s = round(clean_s, 3)

    disk = measure_workspace_disk_usage(app_dir, build_subdirs=("target",))

    main_rs = app_dir / "src" / "main.rs"
    with _touched_comment(main_rs, "// bench incremental rebuild touch"):
        inc_s, inc_res = _timed_cmd(["cargo", "build", "--release"], cwd=app_dir, env=env, timeout=300)
        if inc_res.returncode != 0:
            raise RuntimeError(f"tauri incremental rebuild failed: {_format_cmd_error(inc_res)}")
        incremental_rebuild_s = round(inc_s, 3)

    bin_path = app_dir / "target" / "release" / "vulpi-bench-tauri"
    bin_size = bin_path.stat().st_size

    if not (env.get("DISPLAY") or env.get("WAYLAND_DISPLAY")):
        return _skipped_entry(
            fid=fid, name=name, framework="tauri", version=version,
            core_language=core_language, webview_engine=webview_engine,
            build_command=build_cmd_str, clean_build_s=clean_build_s,
            binary_size_bytes=bin_size, distribution_size_bytes=bin_size,
            dev_workspace_bytes=disk["dev_workspace_bytes"],
            dev_breakdown_bytes=disk["dev_breakdown_bytes"],
            reason="display unavailable (DISPLAY/WAYLAND_DISPLAY unset)",
        )

    mem = measure_settled_gui_tree(
        str(bin_path), [], runs=rss_runs, settle_ms=settle_ms, env=env
    )
    if mem["status"] != "ok":
        return _skipped_entry(
            fid=fid, name=name, framework="tauri", version=version,
            core_language=core_language, webview_engine=webview_engine,
            build_command=build_cmd_str, clean_build_s=clean_build_s,
            binary_size_bytes=bin_size, distribution_size_bytes=bin_size,
            dev_workspace_bytes=disk["dev_workspace_bytes"],
            dev_breakdown_bytes=disk["dev_breakdown_bytes"],
            reason=mem.get("reason", "GUI memory measurement failed"),
        )

    e2e_out = tmp_dir / "tauri-e2e-ipc.json"
    e2e_env = env.copy()
    e2e_env.update(
        {
            "BENCH_RESULT_PATH": str(e2e_out),
            "BENCH_BATCHES": "50",
            "BENCH_BATCH_SIZE": "100",
            "BENCH_WARMUP": "100",
        }
    )
    e2e_res = _run_cmd([str(bin_path)], env=e2e_env, timeout=120)
    if e2e_res.returncode == 0 and e2e_out.exists():
        raw = json.loads(e2e_out.read_text(encoding="utf-8"))
        e2e_details = summarize_ipc_samples(
            [float(x) for x in raw.get("batch_rtt_us", [])],
            iterations=int(raw["iterations"]),
            elapsed_ms=float(raw["elapsed_ms"]),
            unit="us_per_round_trip_batch_mean",
            extra={"batches": raw.get("batches"), "batch_size": raw.get("batch_size")},
        )
    else:
        e2e_details = {
            "status": "error",
            "skip_reason": (e2e_res.stderr or e2e_res.stdout).strip()[:300] or "tauri e2e ipc failed",
            "p50_us": None,
            "p95_us": None,
            "ops_per_sec": None,
        }

    return {
        "id": fid,
        "name": name,
        "framework": "tauri",
        "version": version,
        "core_language": core_language,
        "webview_engine": webview_engine,
        "status": "ok",
        "skip_reason": None,
        "build_command": build_cmd_str,
        "clean_build_s": clean_build_s,
        "incremental_rebuild_s": incremental_rebuild_s,
        "binary_size_bytes": bin_size,
        "distribution_size_bytes": bin_size,
        "dev_workspace_bytes": disk["dev_workspace_bytes"],
        "dev_breakdown_bytes": disk["dev_breakdown_bytes"],
        "live_webview_tree_pss_kib": mem["live_webview_tree_pss_kib"],
        "live_webview_tree_rss_kib": mem["live_webview_tree_rss_kib"],
        "process_count": mem["process_count"],
        "processes": mem["processes"],
        "process_tree_details": mem,
        "e2e_ipc_rtt_p50_us": e2e_details.get("p50_us"),
        "e2e_ipc_rtt_p95_us": e2e_details.get("p95_us"),
        "e2e_ipc_ops_per_sec": e2e_details.get("ops_per_sec"),
        "e2e_ipc_details": e2e_details,
    }


def _bench_wails(
    *,
    apps_dir: Path,
    tmp_dir: Path,
    env: dict[str, str],
    rss_runs: int,
    settle_ms: int,
) -> dict[str, Any]:
    fid = "wails"
    name = "Wails v2"
    core_language = "Go"
    webview_engine = "OS system webview (WebKitGTK 4.1)"
    app_dir = apps_dir / "wails"
    version = _parse_wails_version(app_dir)
    build_cmd_str = 'go build -tags "desktop,production,webkit2_41" -ldflags "-s -w" && strip --strip-all'

    if not shutil.which("go"):
        return _skipped_entry(
            fid=fid, name=name, framework="wails", version=version,
            core_language=core_language, webview_engine=webview_engine,
            build_command=build_cmd_str, reason="missing toolchain: go",
        )

    # Pre-download Go modules so module fetch time is excluded from clean compile timing.
    prep_cmd = ["go", "mod", "tidy"] if not (app_dir / "go.sum").exists() else ["go", "mod", "download"]
    prep_res = _run_cmd(prep_cmd, cwd=app_dir, env=env, timeout=300)
    if prep_res.returncode != 0:
        return _skipped_entry(
            fid=fid, name=name, framework="wails", version=version,
            core_language=core_language, webview_engine=webview_engine,
            build_command=build_cmd_str,
            reason=f"go mod prep failed: {_format_cmd_error(prep_res)}",
        )

    gocache = tmp_dir / "wails-gocache"
    gocache.mkdir(parents=True, exist_ok=True)
    build_env = env.copy()
    build_env["GOCACHE"] = str(gocache)

    out_bin = tmp_dir / "vulpi-bench-wails"
    go_build_cmd = [
        "go",
        "build",
        "-tags",
        "desktop,production,webkit2_41",
        "-ldflags",
        "-s -w",
        "-o",
        str(out_bin),
        ".",
    ]
    t0 = time.perf_counter()
    res = _run_cmd(go_build_cmd, cwd=app_dir, env=build_env, timeout=600)
    if res.returncode != 0:
        return _skipped_entry(
            fid=fid, name=name, framework="wails", version=version,
            core_language=core_language, webview_engine=webview_engine,
            build_command=build_cmd_str,
            reason=f"wails go build failed: {_format_cmd_error(res)}",
        )
    _strip_binary(out_bin)
    clean_build_s = round(time.perf_counter() - t0, 3)

    disk = measure_workspace_disk_usage(
        app_dir,
        build_subdirs=("build",),
        cache_dirs=[gocache],
        extra_build_files=[out_bin],
    )

    main_go = app_dir / "main.go"
    with _touched_comment(main_go, "// bench incremental rebuild touch"):
        t1 = time.perf_counter()
        inc_res = _run_cmd(go_build_cmd, cwd=app_dir, env=build_env, timeout=300)
        if inc_res.returncode != 0:
            raise RuntimeError(f"wails incremental rebuild failed: {_format_cmd_error(inc_res)}")
        _strip_binary(out_bin)
        incremental_rebuild_s = round(time.perf_counter() - t1, 3)

    bin_size = out_bin.stat().st_size

    if not (env.get("DISPLAY") or env.get("WAYLAND_DISPLAY")):
        return _skipped_entry(
            fid=fid, name=name, framework="wails", version=version,
            core_language=core_language, webview_engine=webview_engine,
            build_command=build_cmd_str, clean_build_s=clean_build_s,
            binary_size_bytes=bin_size, distribution_size_bytes=bin_size,
            dev_workspace_bytes=disk["dev_workspace_bytes"],
            dev_breakdown_bytes=disk["dev_breakdown_bytes"],
            reason="display unavailable (DISPLAY/WAYLAND_DISPLAY unset)",
        )

    mem = measure_settled_gui_tree(
        str(out_bin), [], runs=rss_runs, settle_ms=settle_ms, env=env
    )
    if mem["status"] != "ok":
        return _skipped_entry(
            fid=fid, name=name, framework="wails", version=version,
            core_language=core_language, webview_engine=webview_engine,
            build_command=build_cmd_str, clean_build_s=clean_build_s,
            binary_size_bytes=bin_size, distribution_size_bytes=bin_size,
            dev_workspace_bytes=disk["dev_workspace_bytes"],
            dev_breakdown_bytes=disk["dev_breakdown_bytes"],
            reason=mem.get("reason", "GUI memory measurement failed"),
        )

    return {
        "id": fid,
        "name": name,
        "framework": "wails",
        "version": version,
        "core_language": core_language,
        "webview_engine": webview_engine,
        "status": "ok",
        "skip_reason": None,
        "build_command": build_cmd_str,
        "clean_build_s": clean_build_s,
        "incremental_rebuild_s": incremental_rebuild_s,
        "binary_size_bytes": bin_size,
        "distribution_size_bytes": bin_size,
        "dev_workspace_bytes": disk["dev_workspace_bytes"],
        "dev_breakdown_bytes": disk["dev_breakdown_bytes"],
        "live_webview_tree_pss_kib": mem["live_webview_tree_pss_kib"],
        "live_webview_tree_rss_kib": mem["live_webview_tree_rss_kib"],
        "process_count": mem["process_count"],
        "processes": mem["processes"],
        "process_tree_details": mem,
        "e2e_ipc_rtt_p50_us": None,
        "e2e_ipc_rtt_p95_us": None,
        "e2e_ipc_ops_per_sec": None,
        "e2e_ipc_details": {
            "status": "skipped",
            "skip_reason": "Wails v2 E2E JS->Go IPC probe not instrumented in minimal target",
        },
    }


def _bench_electron(
    *,
    apps_dir: Path,
    tmp_dir: Path,
    env: dict[str, str],
    rss_runs: int,
    settle_ms: int,
    reuse_electron: bool = False,
) -> dict[str, Any]:
    fid = "electron"
    name = "Electron"
    core_language = "C++ / Node.js / Chromium"
    webview_engine = "Bundled Chromium"
    app_dir = apps_dir / "electron"
    build_cmd_str = "npm install --no-audit --no-fund (prebuilt Electron runtime)"

    if not shutil.which("node") or not shutil.which("npm"):
        return _skipped_entry(
            fid=fid, name=name, framework="electron", version=None,
            core_language=core_language, webview_engine=webview_engine,
            build_command=build_cmd_str, reason="missing toolchain(s): node/npm",
        )

    electron_bin = app_dir / "node_modules" / "electron" / "dist" / "electron"
    clean_build_s: float | None = None
    if not reuse_electron or not electron_bin.exists():
        nm = app_dir / "node_modules"
        if nm.exists():
            shutil.rmtree(nm)
        t_s, npm_res = _timed_cmd(
            ["npm", "install", "--no-audit", "--no-fund"], cwd=app_dir, env=env, timeout=600
        )
        if npm_res.returncode != 0 or not electron_bin.exists():
            return _skipped_entry(
                fid=fid, name=name, framework="electron", version=None,
                core_language=core_language, webview_engine=webview_engine,
                build_command=build_cmd_str,
                reason=f"npm install electron failed: {_format_cmd_error(npm_res)}",
            )
        clean_build_s = round(t_s, 3)

    version = _parse_electron_version(app_dir)
    bin_size = electron_bin.stat().st_size
    app_files_size = sum(
        (app_dir / fname).stat().st_size
        for fname in ("main.js", "preload.js", "index.html", "package.json")
        if (app_dir / fname).exists()
    )
    dist_size = _dir_size_bytes(app_dir / "node_modules" / "electron" / "dist") + app_files_size
    disk = measure_workspace_disk_usage(app_dir, build_subdirs=())

    if not (env.get("DISPLAY") or env.get("WAYLAND_DISPLAY")):
        return _skipped_entry(
            fid=fid, name=name, framework="electron", version=version,
            core_language=core_language, webview_engine=webview_engine,
            build_command=build_cmd_str, clean_build_s=clean_build_s,
            binary_size_bytes=bin_size, distribution_size_bytes=dist_size,
            dev_workspace_bytes=disk["dev_workspace_bytes"],
            dev_breakdown_bytes=disk["dev_breakdown_bytes"],
            reason="display unavailable (DISPLAY/WAYLAND_DISPLAY unset)",
        )

    electron_args = [
        "--no-sandbox",
        "--disable-gpu",
        "--disable-dev-shm-usage",
        str(app_dir),
    ]
    mem = measure_settled_gui_tree(
        str(electron_bin), electron_args, runs=rss_runs, settle_ms=settle_ms, env=env
    )
    if mem["status"] != "ok":
        return _skipped_entry(
            fid=fid, name=name, framework="electron", version=version,
            core_language=core_language, webview_engine=webview_engine,
            build_command=build_cmd_str, clean_build_s=clean_build_s,
            binary_size_bytes=bin_size, distribution_size_bytes=dist_size,
            dev_workspace_bytes=disk["dev_workspace_bytes"],
            dev_breakdown_bytes=disk["dev_breakdown_bytes"],
            reason=mem.get("reason", "GUI memory measurement failed"),
        )

    e2e_out = tmp_dir / "electron-e2e-ipc.json"
    e2e_env = env.copy()
    e2e_env.update(
        {
            "BENCH_IPC_ITERS": "1000",
            "BENCH_IPC_WARMUP": "100",
            "BENCH_RESULT_PATH": str(e2e_out),
        }
    )
    e2e_res = _run_cmd([str(electron_bin), *electron_args], env=e2e_env, timeout=120)
    if e2e_res.returncode == 0 and e2e_out.exists():
        raw = json.loads(e2e_out.read_text(encoding="utf-8"))
        samples_us = [float(x) * 1000.0 for x in raw.get("samples_ms", [])]
        elapsed_ms = float(raw.get("elapsed_ms") or sum(raw.get("samples_ms", [])))
        e2e_details = summarize_ipc_samples(
            samples_us,
            iterations=int(raw["iterations"]),
            elapsed_ms=elapsed_ms,
            unit="us_per_ipcRenderer_invoke",
            extra={"warmup": raw.get("warmup")},
        )
    else:
        e2e_details = {
            "status": "error",
            "skip_reason": (e2e_res.stderr or e2e_res.stdout).strip()[:300] or "electron e2e ipc failed",
            "p50_us": None,
            "p95_us": None,
            "ops_per_sec": None,
        }

    return {
        "id": fid,
        "name": name,
        "framework": "electron",
        "version": version,
        "core_language": core_language,
        "webview_engine": webview_engine,
        "status": "ok",
        "skip_reason": None,
        "build_command": build_cmd_str,
        "clean_build_s": clean_build_s,
        "incremental_rebuild_s": None,
        "binary_size_bytes": bin_size,
        "distribution_size_bytes": dist_size,
        "dev_workspace_bytes": disk["dev_workspace_bytes"],
        "dev_breakdown_bytes": disk["dev_breakdown_bytes"],
        "live_webview_tree_pss_kib": mem["live_webview_tree_pss_kib"],
        "live_webview_tree_rss_kib": mem["live_webview_tree_rss_kib"],
        "process_count": mem["process_count"],
        "processes": mem["processes"],
        "process_tree_details": mem,
        "e2e_ipc_rtt_p50_us": e2e_details.get("p50_us"),
        "e2e_ipc_rtt_p95_us": e2e_details.get("p95_us"),
        "e2e_ipc_ops_per_sec": e2e_details.get("ops_per_sec"),
        "e2e_ipc_details": e2e_details,
    }


def _bench_neutralinojs(
    *,
    apps_dir: Path,
    env: dict[str, str],
    rss_runs: int,
    settle_ms: int,
) -> dict[str, Any]:
    fid = "neutralinojs"
    name = "Neutralinojs"
    core_language = "C++"
    webview_engine = "OS system webview (WebKitGTK)"
    app_dir = apps_dir / "neutralinojs"
    version = _probe_neu_version()
    build_cmd_str = "neu update && neu build"

    if not shutil.which("neu"):
        return _skipped_entry(
            fid=fid, name=name, framework="neutralinojs", version=version,
            core_language=core_language, webview_engine=webview_engine,
            build_command=build_cmd_str, reason="missing toolchain: neu",
        )

    for stale_dir in ("bin", "dist", ".storage", ".tmp"):
        stale_path = app_dir / stale_dir
        if stale_path.exists():
            shutil.rmtree(stale_path)

    upd_res = _run_cmd(["neu", "update"], cwd=app_dir, env=env, timeout=300)
    if upd_res.returncode != 0:
        return _skipped_entry(
            fid=fid, name=name, framework="neutralinojs", version=version,
            core_language=core_language, webview_engine=webview_engine,
            build_command=build_cmd_str,
            reason=f"neu update failed: {_format_cmd_error(upd_res)}",
        )

    build_s, build_res = _timed_cmd(["neu", "build"], cwd=app_dir, env=env, timeout=300)
    if build_res.returncode != 0:
        return _skipped_entry(
            fid=fid, name=name, framework="neutralinojs", version=version,
            core_language=core_language, webview_engine=webview_engine,
            build_command=build_cmd_str,
            reason=f"neu build failed: {_format_cmd_error(build_res)}",
        )
    clean_build_s = round(build_s, 3)

    dist_dir = app_dir / "dist" / "vulpi-bench-neutralino"
    bin_path = dist_dir / "vulpi-bench-neutralino-linux_x64"
    if not bin_path.exists():
        return _skipped_entry(
            fid=fid, name=name, framework="neutralinojs", version=version,
            core_language=core_language, webview_engine=webview_engine,
            build_command=build_cmd_str, clean_build_s=clean_build_s,
            reason=f"neutralinojs linux_x64 binary not produced at {bin_path}",
        )

    bin_size = bin_path.stat().st_size
    dist_size = _dir_size_bytes(dist_dir)
    disk = measure_workspace_disk_usage(
        app_dir, build_subdirs=("bin", "dist", ".storage", ".tmp")
    )

    # Check shared library compatibility (Ubuntu 24.04 lacks libwebkit2gtk-4.0.so.37).
    ldd_bin = shutil.which("ldd")
    if ldd_bin:
        ldd_res = _run_cmd([ldd_bin, str(bin_path)], timeout=30)
        missing_libs = [
            line.strip()
            for line in ldd_res.stdout.splitlines()
            if "not found" in line
        ]
        if missing_libs:
            return _skipped_entry(
                fid=fid, name=name, framework="neutralinojs", version=version,
                core_language=core_language, webview_engine=webview_engine,
                build_command=build_cmd_str, clean_build_s=clean_build_s,
                binary_size_bytes=bin_size, distribution_size_bytes=dist_size,
                dev_workspace_bytes=disk["dev_workspace_bytes"],
                dev_breakdown_bytes=disk["dev_breakdown_bytes"],
                reason=f"incompatible with host shared libraries on ubuntu-24.04: {'; '.join(missing_libs)}",
            )

    if not (env.get("DISPLAY") or env.get("WAYLAND_DISPLAY")):
        return _skipped_entry(
            fid=fid, name=name, framework="neutralinojs", version=version,
            core_language=core_language, webview_engine=webview_engine,
            build_command=build_cmd_str, clean_build_s=clean_build_s,
            binary_size_bytes=bin_size, distribution_size_bytes=dist_size,
            dev_workspace_bytes=disk["dev_workspace_bytes"],
            dev_breakdown_bytes=disk["dev_breakdown_bytes"],
            reason="display unavailable (DISPLAY/WAYLAND_DISPLAY unset)",
        )

    mem = measure_settled_gui_tree(
        str(bin_path), [], runs=rss_runs, settle_ms=settle_ms, env=env
    )
    if mem["status"] != "ok":
        return _skipped_entry(
            fid=fid, name=name, framework="neutralinojs", version=version,
            core_language=core_language, webview_engine=webview_engine,
            build_command=build_cmd_str, clean_build_s=clean_build_s,
            binary_size_bytes=bin_size, distribution_size_bytes=dist_size,
            dev_workspace_bytes=disk["dev_workspace_bytes"],
            dev_breakdown_bytes=disk["dev_breakdown_bytes"],
            reason=mem.get("reason", "Neutralinojs GUI failed to run on host"),
        )

    return {
        "id": fid,
        "name": name,
        "framework": "neutralinojs",
        "version": version,
        "core_language": core_language,
        "webview_engine": webview_engine,
        "status": "ok",
        "skip_reason": None,
        "build_command": build_cmd_str,
        "clean_build_s": clean_build_s,
        "incremental_rebuild_s": None,
        "binary_size_bytes": bin_size,
        "distribution_size_bytes": dist_size,
        "dev_workspace_bytes": disk["dev_workspace_bytes"],
        "dev_breakdown_bytes": disk["dev_breakdown_bytes"],
        "live_webview_tree_pss_kib": mem["live_webview_tree_pss_kib"],
        "live_webview_tree_rss_kib": mem["live_webview_tree_rss_kib"],
        "process_count": mem["process_count"],
        "processes": mem["processes"],
        "process_tree_details": mem,
        "e2e_ipc_rtt_p50_us": None,
        "e2e_ipc_rtt_p95_us": None,
        "e2e_ipc_ops_per_sec": None,
        "e2e_ipc_details": {
            "status": "skipped",
            "skip_reason": "Neutralinojs E2E IPC probe not instrumented in minimal target",
        },
    }


def run_head_to_head(
    *,
    frameworks: list[str] | None = None,
    vulpi_dir: Path | None = None,
    examples_dir: Path | None = None,
    vulpi_bin: Path | None = None,
    apps_dir: Path = APPS_DIR,
    rss_runs: int = 3,
    settle_ms: int = 3000,
    reuse_electron: bool = False,
) -> dict[str, Any]:
    """Execute sequential same-host head-to-head benchmarks for all selected frameworks."""
    selected = list(FRAMEWORK_IDS)
    if frameworks:
        wanted = set(frameworks)
        selected = [fid for fid in FRAMEWORK_IDS if fid in wanted]

    resolved_vulpi = resolve_vulpi_dir(vulpi_dir)
    resolved_examples = resolve_examples_dir(examples_dir)

    environment = bench.collect_environment(
        sample_sizes={"gui_rss_runs": rss_runs, "gui_settle_ms": settle_ms}
    )
    environment["versions"] = collect_versions(
        vulpi_dir=resolved_vulpi, examples_dir=resolved_examples, apps_dir=apps_dir
    )
    environment["github_actions"] = collect_github_actions_metadata()

    results: list[dict[str, Any]] = []
    with ensure_display() as disp_env, tempfile.TemporaryDirectory(prefix="vulpi-h2h-") as tmp_str:
        tmp_dir = Path(tmp_str)
        environment["display"] = bench.detect_display(disp_env)
        for fid in selected:
            if fid == "vulpi":
                entry = _bench_vulpi(
                    vulpi_dir=resolved_vulpi,
                    examples_dir=resolved_examples,
                    tmp_dir=tmp_dir,
                    env=disp_env,
                    rss_runs=rss_runs,
                    settle_ms=settle_ms,
                    vulpi_bin=vulpi_bin,
                )
            elif fid == "tauri":
                entry = _bench_tauri(
                    apps_dir=apps_dir,
                    tmp_dir=tmp_dir,
                    env=disp_env,
                    rss_runs=rss_runs,
                    settle_ms=settle_ms,
                )
            elif fid == "wails":
                entry = _bench_wails(
                    apps_dir=apps_dir,
                    tmp_dir=tmp_dir,
                    env=disp_env,
                    rss_runs=rss_runs,
                    settle_ms=settle_ms,
                )
            elif fid == "electron":
                entry = _bench_electron(
                    apps_dir=apps_dir,
                    tmp_dir=tmp_dir,
                    env=disp_env,
                    rss_runs=rss_runs,
                    settle_ms=settle_ms,
                    reuse_electron=reuse_electron,
                )
            elif fid == "neutralinojs":
                entry = _bench_neutralinojs(
                    apps_dir=apps_dir,
                    env=disp_env,
                    rss_runs=rss_runs,
                    settle_ms=settle_ms,
                )
            else:
                continue
            results.append(entry)

    # Refresh versions after Electron/Tauri installs so versions reflect installed artifacts.
    environment["versions"] = collect_versions(
        vulpi_dir=resolved_vulpi, examples_dir=resolved_examples, apps_dir=apps_dir
    )

    return {
        "schema_version": SCHEMA_VERSION,
        "generated_at": environment["timestamp_utc"],
        "environment": environment,
        "frameworks": results,
        "methodology_notes": [
            "All frameworks were built and executed sequentially on the exact same host with zero concurrent builds.",
            "Vulpi measures `examples/minimal` (a live WebKitGTK 4.1 GUI window with typed IPC and capability gating) staged with `v.mod` and built via `vulpi build --profile release` (`-prod -cflags \"-Os -ffunction-sections -fdata-sections -fno-lto\" -ldflags \"-Wl,--gc-sections\"` + `strip --strip-all`).",
            "Tauri v2 uses its official recommended size-optimized release profile (`opt-level = \"s\"`, `lto = true`, `codegen-units = 1`, `strip = true`, `panic = \"abort\"`).",
            "Wails v2 uses `-tags \"desktop,production,webkit2_41\" -ldflags \"-s -w\"` + `strip --strip-all` with an empty `GOCACHE` for clean builds and warm `GOCACHE` for incremental rebuilds.",
            "Electron runs `node_modules/electron/dist/electron --no-sandbox --disable-gpu --disable-dev-shm-usage` directly under Xvfb; `distribution_size_bytes` sums `electron/dist` plus app sources.",
            "Real dev workspace disk usage (`dev_workspace_bytes` and `dev_breakdown_bytes`) is measured immediately after clean release build (excluding `.git` and symlinks): Vulpi sums `target/`, isolated `VTMP`/`VCACHE`, and `main.v`+`v.mod`; Tauri sums `apps/tauri/target/` and Rust/HTML sources; Wails sums isolated `GOCACHE` + output binary and Go/frontend sources; Electron sums `apps/electron/node_modules/` and JS/HTML sources; Neutralinojs sums `apps/neutralinojs/{bin,dist,.storage,.tmp}/` and app resources.",
            "Live GUI memory uses `/proc/<pid>/smaps_rollup` PSS/RSS summed across the full descendant process tree after the window remains open and settled for 3 seconds (excluding `Xvfb` itself).",
            "Any framework whose toolchain, build, or OS shared library dependency is unavailable on the runner is recorded honestly as `skipped` with its exact error.",
        ],
    }


def _fmt_mib(num_bytes: int | None) -> str:
    if num_bytes is None:
        return "n/a"
    return f"{num_bytes / (1024 * 1024):.2f} MiB ({num_bytes:,} B)"


def _fmt_kib_as_mib(num_kib: int | None) -> str:
    if num_kib is None:
        return "n/a"
    return f"{num_kib / 1024.0:.2f} MiB ({num_kib:,} KiB)"


def render_head_to_head_markdown(report: dict[str, Any]) -> str:
    """Render a clear Markdown comparison table from head_to_head.json."""
    env = report.get("environment", {})
    vers = env.get("versions", {})
    gha = env.get("github_actions") or {}
    lines = [
        "# Head-to-Head Competitor Benchmarks (Same Host)",
        "",
        f"- **Schema version:** `{report.get('schema_version', SCHEMA_VERSION)}`",
        f"- **Generated (UTC):** `{report.get('generated_at', 'unknown')}`",
        f"- **OS / Kernel:** `{env.get('os', '')} {env.get('os_release', '')}` (`{env.get('arch', '')}`) · `{env.get('kernel', '')}`",
        f"- **CPU / RAM:** `{env.get('cpu_model') or 'unknown'}` ({env.get('cpu_count')} cores) · `{env.get('ram_total_mib')} MiB`",
    ]
    if gha.get("run_url"):
        lines.append(f"- **GitHub Actions Run:** {gha['run_url']}")
    lines.extend(
        [
            f"- **Versions:** Vulpi `{vers.get('vulpi') or 'n/a'}` · V `{vers.get('v') or 'n/a'}` · Rust `{vers.get('rustc') or 'n/a'}` (Tauri `{vers.get('tauri') or 'n/a'}`) · Go `{vers.get('go') or 'n/a'}` (Wails `{vers.get('wails') or 'n/a'}`) · Node `{vers.get('node') or 'n/a'}` (Electron `{vers.get('electron') or 'n/a'}`) · Neutralinojs CLI `{vers.get('neutralinojs_cli') or 'n/a'}`",
            "",
            "| Framework | Status | Clean Build (s) | Incr Rebuild (s) | Stripped Binary | Shippable Dist | Dev Workspace | Live Tree PSS (3s) | Live Tree RSS (3s) | Procs | E2E IPC p50 / p95 (µs) | E2E IPC ops/s |",
            "|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|",
        ]
    )
    for fw in report.get("frameworks", []):
        clean_s = f"{fw['clean_build_s']:.2f}" if fw.get("clean_build_s") is not None else "n/a"
        inc_s = f"{fw['incremental_rebuild_s']:.2f}" if fw.get("incremental_rebuild_s") is not None else "n/a"
        p50 = fw.get("e2e_ipc_rtt_p50_us")
        p95 = fw.get("e2e_ipc_rtt_p95_us")
        ipc_str = f"{p50:.1f} / {p95:.1f}" if p50 is not None and p95 is not None else "n/a"
        ops_str = f"{fw['e2e_ipc_ops_per_sec']:,.1f}" if fw.get("e2e_ipc_ops_per_sec") is not None else "n/a"
        procs = str(fw["process_count"]) if fw.get("process_count") is not None else "n/a"
        lines.append(
            f"| `{fw['name']}` | `{fw['status']}` | {clean_s} | {inc_s} | "
            f"{_fmt_mib(fw.get('binary_size_bytes'))} | {_fmt_mib(fw.get('distribution_size_bytes'))} | "
            f"{_fmt_mib(fw.get('dev_workspace_bytes'))} | "
            f"{_fmt_kib_as_mib(fw.get('live_webview_tree_pss_kib'))} | "
            f"{_fmt_kib_as_mib(fw.get('live_webview_tree_rss_kib'))} | {procs} | {ipc_str} | {ops_str} |"
        )

    if any(fw.get("dev_workspace_bytes") is not None for fw in report.get("frameworks", [])):
        lines.extend(
            [
                "",
                "## Dev Workspace Disk Usage (After Clean Release Build)",
                "",
                "| Framework | Total Dev Workspace | Build Cache / `target/` | `node_modules` | Sources & Assets |",
                "|---|---:|---:|---:|---:|",
            ]
        )
        for fw in report.get("frameworks", []):
            bd = fw.get("dev_breakdown_bytes") or {}
            lines.append(
                f"| `{fw['name']}` | {_fmt_mib(fw.get('dev_workspace_bytes'))} | "
                f"{_fmt_mib(bd.get('target_or_build_cache'))} | "
                f"{_fmt_mib(bd.get('node_modules'))} | "
                f"{_fmt_mib(bd.get('sources_and_assets'))} |"
            )

    skips = [fw for fw in report.get("frameworks", []) if fw.get("status") != "ok"]
    if skips:
        lines.extend(["", "## Skipped / Notes", ""])
        for fw in skips:
            lines.append(f"- **`{fw['id']}` (`{fw['status']}`):** {fw.get('skip_reason')}")

    lines.extend(["", "## Methodology Notes", ""])
    for note in report.get("methodology_notes", []):
        lines.append(f"- {note}")
    return "\n".join(lines) + "\n"


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument(
        "--framework",
        action="append",
        dest="frameworks",
        default=None,
        help="Filter specific framework id (repeatable: vulpi, tauri, wails, electron, neutralinojs)",
    )
    ap.add_argument("--vulpi-dir", default=None, help="Path to vulpi checkout (default ../vulpi)")
    ap.add_argument("--examples-dir", default=None, help="Path to examples checkout (default ../examples)")
    ap.add_argument("--vulpi-bin", default=None, help="Path to prebuilt vulpi CLI binary (default: discover or build)")
    ap.add_argument("--rss-runs", type=int, default=3, help="Settled GUI process-tree measurement runs")
    ap.add_argument("--settle-ms", type=int, default=3000, help="GUI settle window in ms before sampling PSS/RSS")
    ap.add_argument("--reuse-electron", action="store_true", help="Reuse existing apps/electron/node_modules if present")
    ap.add_argument("--json-out", default=str(REPO_DIR / "results" / "head_to_head.json"))
    ap.add_argument("--md-out", default=str(REPO_DIR / "results" / "head_to_head.md"))
    args = ap.parse_args(argv)

    report = run_head_to_head(
        frameworks=args.frameworks,
        vulpi_dir=Path(args.vulpi_dir) if args.vulpi_dir else None,
        examples_dir=Path(args.examples_dir) if args.examples_dir else None,
        vulpi_bin=Path(args.vulpi_bin) if args.vulpi_bin else None,
        rss_runs=args.rss_runs,
        settle_ms=args.settle_ms,
        reuse_electron=args.reuse_electron,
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
        md_p.write_text(render_head_to_head_markdown(report), encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
