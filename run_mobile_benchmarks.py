#!/usr/bin/env python3
"""Sequential same-host Android & iOS mobile competitor benchmark runner.

Compares Vulpi mobile apps against Tauri v2, Capacitor, React Native, and
Flutter on the same host (Android on Linux/ubuntu-24.04; iOS Simulator/device on
macOS/macos-26), emitting Schema 3.0.0 JSON and Markdown summaries.

Strict reproducibility invariants:
  - Never fabricates or imports third-party numbers.
  - Missing toolchains, unsupported host OS targets, or unavailable emulators /
    simulators are always recorded honestly with `status: "skipped"` (or
    `runtime_status: "skipped"`) and an explicit `skip_reason`.
  - Records `dev_workspace_bytes` immediately after each framework's build, then
    purges intermediate caches (`target/`, `.gradle/`, `DerivedData/`,
    `.dart_tool/`, `Pods/`, `node_modules/`) before building the next framework
    so single-runner CI disk stays bounded.
"""

from __future__ import annotations

import argparse
import contextlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any, Iterator

import bench
import run_head_to_head as h2h

REPO_DIR = Path(__file__).resolve().parent
MOBILE_APPS_DIR = REPO_DIR / "apps" / "mobile"
SCHEMA_VERSION = bench.SCHEMA_VERSION
MOBILE_FRAMEWORK_IDS = ("vulpi", "tauri", "capacitor", "react-native", "flutter")
VALID_PLATFORMS = ("android", "ios")

INTERMEDIATE_CACHE_DIR_NAMES = (
    "target",
    ".gradle",
    "build",
    "DerivedData",
    ".dart_tool",
    "Pods",
    "node_modules",
    ".cxx",
    "gen",
)


def _dir_size_bytes(path: Path) -> int:
    return h2h._dir_size_bytes(path)


def _run_cmd(
    cmd: list[str],
    *,
    cwd: Path | None = None,
    env: dict[str, str] | None = None,
    timeout: int = 1200,
) -> subprocess.CompletedProcess[str]:
    try:
        return subprocess.run(
            cmd,
            cwd=str(cwd) if cwd else None,
            env=env,
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
    except subprocess.TimeoutExpired as exc:
        out = exc.stdout.decode("utf-8", "replace") if isinstance(exc.stdout, bytes) else (exc.stdout or "")
        err = exc.stderr.decode("utf-8", "replace") if isinstance(exc.stderr, bytes) else (exc.stderr or "")
        msg = f"command timed out after {timeout}s: {' '.join(cmd)}"
        return subprocess.CompletedProcess(cmd, 124, out, f"{err}\n{msg}".strip())
    except OSError as exc:
        return subprocess.CompletedProcess(cmd, 127, "", str(exc))


def _timed_cmd(
    cmd: list[str],
    *,
    cwd: Path | None = None,
    env: dict[str, str] | None = None,
    timeout: int = 1200,
) -> tuple[float, subprocess.CompletedProcess[str]]:
    t0 = time.perf_counter()
    res = _run_cmd(cmd, cwd=cwd, env=env, timeout=timeout)
    return time.perf_counter() - t0, res


def _bundle_size_bytes(path: Path) -> int:
    """Exact file size for .apk/.ipa or recursive size for .app directories."""
    if not path.exists():
        return 0
    if path.is_file():
        return path.stat().st_size
    return _dir_size_bytes(path)


@contextlib.contextmanager
def _touched_comment(source_file: Path, comment_line: str) -> Iterator[None]:
    original = source_file.read_bytes()
    try:
        suffix = b"\n" if original and not original.endswith(b"\n") else b""
        source_file.write_bytes(original + suffix + comment_line.encode("utf-8") + b"\n")
        yield
    finally:
        source_file.write_bytes(original)


def measure_mobile_workspace_disk_usage(
    workspace_dir: Path,
    *,
    build_subdirs: tuple[str, ...] = ("target", ".gradle", "build", "DerivedData", ".cxx", "gen"),
    pods_or_dart_subdirs: tuple[str, ...] = ("Pods", ".dart_tool"),
    cache_dirs: list[Path] | None = None,
) -> dict[str, Any]:
    """Measure real mobile dev workspace bytes (excluding .git and symlinks)."""
    target_or_build_cache = 0
    node_modules = 0
    pods_or_dart_tool = 0
    sources_and_assets = 0

    build_set = set(build_subdirs)
    pods_set = set(pods_or_dart_subdirs)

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
                                elif entry.name in pods_set:
                                    next_bucket = "pods_or_dart"
                                elif entry.name in build_set:
                                    next_bucket = "build"
                            stack.append((Path(entry.path), next_bucket))
                        elif entry.is_file(follow_symlinks=False):
                            sz = entry.stat(follow_symlinks=False).st_size
                            if bucket == "build":
                                target_or_build_cache += sz
                            elif bucket == "node_modules":
                                node_modules += sz
                            elif bucket == "pods_or_dart":
                                pods_or_dart_tool += sz
                            else:
                                sources_and_assets += sz
            except OSError:
                continue

    for cdir in cache_dirs or []:
        target_or_build_cache += _dir_size_bytes(cdir)

    total = target_or_build_cache + node_modules + pods_or_dart_tool + sources_and_assets
    return {
        "dev_workspace_bytes": total,
        "dev_breakdown_bytes": {
            "target_or_build_cache": target_or_build_cache,
            "node_modules": node_modules,
            "pods_or_dart_tool": pods_or_dart_tool,
            "sources_and_assets": sources_and_assets,
        },
    }


def purge_framework_caches(
    workspace_dir: Path,
    *,
    extra_cache_dirs: list[Path] | None = None,
    cache_dir_names: tuple[str, ...] = INTERMEDIATE_CACHE_DIR_NAMES,
    remove_workspace: bool = False,
) -> int:
    """Purge intermediate build caches after recording disk usage; return reclaimed bytes."""
    reclaimed = 0
    if remove_workspace and workspace_dir.exists():
        reclaimed += _dir_size_bytes(workspace_dir)
        shutil.rmtree(workspace_dir, ignore_errors=True)
    elif workspace_dir.exists():
        name_set = set(cache_dir_names)
        for root, dirs, _ in os.walk(workspace_dir, topdown=True, followlinks=False):
            matched = [d for d in dirs if d in name_set]
            for dname in matched:
                target = Path(root) / dname
                reclaimed += _dir_size_bytes(target)
                shutil.rmtree(target, ignore_errors=True)
                dirs.remove(dname)

    for cdir in extra_cache_dirs or []:
        if cdir.exists():
            reclaimed += _dir_size_bytes(cdir)
            shutil.rmtree(cdir, ignore_errors=True)
    return reclaimed


# ---------------------------------------------------------------------------
# Runtime & Toolchain Discovery / Output Parsers
# ---------------------------------------------------------------------------


def parse_adb_devices(output: str) -> list[str]:
    """Return online device/emulator serials from `adb devices` output."""
    serials: list[str] = []
    for line in output.splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("List of devices"):
            continue
        parts = stripped.split()
        if len(parts) >= 2 and parts[1] == "device":
            serials.append(parts[0])
    return serials


def parse_adb_am_start_total_time_ms(output: str) -> float | None:
    """Parse TotalTime (ms) from `adb shell am start -W`."""
    m = re.search(r"TotalTime:\s*([0-9]+)", output)
    if m:
        return float(m.group(1))
    m_wait = re.search(r"WaitTime:\s*([0-9]+)", output)
    return float(m_wait.group(1)) if m_wait else None


def parse_adb_dumpsys_meminfo(output: str) -> dict[str, int | None]:
    """Parse TOTAL PSS and TOTAL RSS (KiB) from `adb shell dumpsys meminfo`."""
    pss: int | None = None
    rss: int | None = None
    m = re.search(r"TOTAL\s+PSS:\s*([0-9]+)\s+TOTAL\s+RSS:\s*([0-9]+)", output)
    if m:
        return {"pss_kib": int(m.group(1)), "rss_kib": int(m.group(2))}
    m_total = re.search(r"^\s*TOTAL\s+([0-9]+)\s+", output, re.MULTILINE)
    if m_total:
        pss = int(m_total.group(1))
    return {"pss_kib": pss, "rss_kib": rss}


def select_ios_simulator_udid(runtimes_json: str, devices_json: str) -> str | None:
    """Select the newest available iPhone iOS Simulator UDID from `xcrun simctl list -j`."""
    try:
        runtimes = json.loads(runtimes_json).get("runtimes", [])
        devices_map = json.loads(devices_json).get("devices", {})
    except (ValueError, TypeError, AttributeError):
        return None

    ios_rts = [
        r
        for r in runtimes
        if isinstance(r, dict)
        and r.get("isAvailable")
        and ("iOS" in str(r.get("name", "")) or "iOS-" in str(r.get("identifier", "")))
    ]

    def ver_key(rt: dict[str, Any]) -> tuple[int, ...]:
        parts: list[int] = []
        for seg in str(rt.get("version", "0")).split("."):
            try:
                parts.append(int(seg))
            except ValueError:
                parts.append(0)
        return tuple(parts)

    ios_rts.sort(key=ver_key, reverse=True)
    for rt in ios_rts:
        devs = [d for d in devices_map.get(rt.get("identifier", ""), []) if isinstance(d, dict) and d.get("isAvailable")]
        iphones = [d for d in devs if "iPhone" in str(d.get("name", ""))]
        pool = iphones or devs
        if pool:
            booted = [d for d in pool if d.get("state") == "Booted"]
            chosen = booted[0] if booted else pool[0]
            return str(chosen.get("udid")) if chosen.get("udid") else None

    for devs in devices_map.values():
        if not isinstance(devs, list):
            continue
        for d in devs:
            if isinstance(d, dict) and d.get("isAvailable") and d.get("udid"):
                return str(d["udid"])
    return None


def parse_simctl_launch_pid(output: str) -> int | None:
    """Parse PID from `xcrun simctl launch` output (`<bundle_id>: <pid>`)."""
    m = re.search(r":\s*([0-9]+)\s*$", output.strip(), re.MULTILINE)
    return int(m.group(1)) if m else None


def discover_xcode_scheme(xcodeproj: Path, env: dict[str, str] | None = None) -> str:
    """Discover the iOS Xcode scheme name from `xcodebuild -list -json`."""
    res = _run_cmd(
        ["xcodebuild", "-list", "-json", "-project", str(xcodeproj)],
        env=env,
        timeout=60,
    )
    if res.returncode == 0 and res.stdout.strip():
        try:
            data = json.loads(res.stdout)
            schemes = [str(s) for s in (data.get("project", {}).get("schemes") or []) if s]
            for s in schemes:
                if s.endswith("_iOS") or "iOS" in s:
                    return s
            if schemes:
                return schemes[0]
        except (ValueError, TypeError, AttributeError):
            pass
    return xcodeproj.stem


def find_android_sdk_root(env: dict[str, str] | None = None) -> Path | None:
    environ = env if env is not None else os.environ
    for cand in (
        environ.get("ANDROID_SDK_ROOT", "").strip(),
        environ.get("ANDROID_HOME", "").strip(),
        "/usr/local/lib/android/sdk",
        "/opt/android-sdk",
        str(Path.home() / "Android" / "Sdk"),
    ):
        if cand and Path(cand).is_dir():
            return Path(cand)
    return None


def find_android_ndk_root(sdk_root: Path | None, env: dict[str, str] | None = None) -> Path | None:
    environ = env if env is not None else os.environ
    for cand in (
        environ.get("ANDROID_NDK_ROOT", "").strip(),
        environ.get("ANDROID_NDK_HOME", "").strip(),
    ):
        if cand and Path(cand).is_dir():
            return Path(cand)
    if sdk_root is not None and (sdk_root / "ndk").is_dir():
        versions = sorted(p for p in (sdk_root / "ndk").iterdir() if p.is_dir())
        if versions:
            return versions[-1]
    return None


def find_android_adb(sdk_root: Path | None) -> str | None:
    on_path = shutil.which("adb")
    if on_path:
        return on_path
    if sdk_root is not None:
        cand = sdk_root / "platform-tools" / "adb"
        if cand.is_file() and os.access(cand, os.X_OK):
            return str(cand)
    return None


def find_android_build_tool(sdk_root: Path | None, tool: str) -> Path | None:
    if sdk_root is None or not (sdk_root / "build-tools").is_dir():
        return None
    for bt_dir in sorted((sdk_root / "build-tools").iterdir(), reverse=True):
        cand = bt_dir / tool
        if cand.is_file() and os.access(cand, os.X_OK):
            return cand
    return None


def probe_mobile_environment(
    platform_name: str,
    *,
    vulpi_dir: Path | None = None,
    vulpi_bin: Path | None = None,
    env: dict[str, str] | None = None,
) -> dict[str, Any]:
    """Collect host + mobile toolchain environment metadata."""
    environ = dict(env if env is not None else os.environ)
    base_env = bench.collect_environment()
    sdk_root = find_android_sdk_root(environ)
    ndk_root = find_android_ndk_root(sdk_root, environ)
    aapt2 = find_android_build_tool(sdk_root, "aapt2")
    adb = shutil.which("adb") or (
        str(sdk_root / "platform-tools" / "adb")
        if sdk_root and (sdk_root / "platform-tools" / "adb").is_file()
        else None
    )

    cargo_tauri_ver = None
    if shutil.which("cargo"):
        res = _run_cmd(["cargo", "tauri", "--version"], env=environ, timeout=10)
        if res.returncode == 0 and res.stdout.strip():
            cargo_tauri_ver = res.stdout.strip().splitlines()[0]

    rust_targets: list[str] = []
    if shutil.which("rustup"):
        res = _run_cmd(["rustup", "target", "list", "--installed"], env=environ, timeout=10)
        if res.returncode == 0:
            rust_targets = [ln.strip() for ln in res.stdout.splitlines() if ln.strip()]

    flutter_ver = None
    if shutil.which("flutter"):
        res = _run_cmd(["flutter", "--version"], env=environ, timeout=20)
        if res.returncode == 0 and res.stdout.strip():
            flutter_ver = res.stdout.strip().splitlines()[0]

    xcode_ver = None
    simctl_ver = None
    if sys.platform == "darwin" and shutil.which("xcodebuild"):
        xcode_ver = bench._probe_cmd_version(["xcodebuild", "-version"])
        if shutil.which("xcrun"):
            sc_res = _run_cmd(["xcrun", "simctl", "help"], env=environ, timeout=60)
            simctl_ver = "available" if sc_res.returncode == 0 else None

    mobile_toolchains: dict[str, Any] = {
        "v": bench._probe_cmd_version(["v", "version"]),
        "vulpi": h2h._git_describe(vulpi_dir),
        "vulpi_cli": str(vulpi_bin) if vulpi_bin else shutil.which("vulpi"),
        "rustc": bench._probe_cmd_version(["rustc", "--version"]),
        "cargo": bench._probe_cmd_version(["cargo", "--version"]),
        "cargo_tauri": cargo_tauri_ver,
        "rust_targets_installed": rust_targets,
        "node": bench._probe_cmd_version(["node", "--version"]),
        "npm": bench._probe_cmd_version(["npm", "--version"]),
        "javac": bench._probe_cmd_version(["javac", "-version"]),
        "gradle": bench._probe_cmd_version(["gradle", "--version"]),
        "android_sdk_root": str(sdk_root) if sdk_root else None,
        "android_ndk_root": str(ndk_root) if ndk_root else None,
        "aapt2": str(aapt2) if aapt2 else None,
        "adb": adb,
        "kvm_available": os.path.exists("/dev/kvm") and os.access("/dev/kvm", os.R_OK | os.W_OK),
        "flutter": flutter_ver,
        "dart": bench._probe_cmd_version(["dart", "--version"]),
        "xcodebuild": xcode_ver,
        "xcrun": shutil.which("xcrun"),
        "simctl": simctl_ver,
        "cocoapods": bench._probe_cmd_version(["pod", "--version"]),
    }

    base_env["platform"] = platform_name
    base_env["mobile_toolchains"] = mobile_toolchains
    gh_meta = h2h.collect_github_actions_metadata(environ)
    if gh_meta is not None:
        base_env["github_actions"] = gh_meta
    return base_env


# ---------------------------------------------------------------------------
# Entry Construction
# ---------------------------------------------------------------------------


_FRAMEWORK_META: dict[str, dict[str, dict[str, str]]] = {
    "vulpi": {
        "android": {"name": "Vulpi", "core_language": "V", "renderer": "android.webkit.WebView (JNI)"},
        "ios": {"name": "Vulpi", "core_language": "V", "renderer": "UIKit + WKWebView"},
    },
    "tauri": {
        "android": {"name": "Tauri v2", "core_language": "Rust", "renderer": "android.webkit.WebView (Kotlin+JNI)"},
        "ios": {"name": "Tauri v2", "core_language": "Rust", "renderer": "UIKit + WKWebView"},
    },
    "capacitor": {
        "android": {"name": "Capacitor", "core_language": "TypeScript / Java", "renderer": "android.webkit.WebView"},
        "ios": {"name": "Capacitor", "core_language": "TypeScript / Swift", "renderer": "UIKit + WKWebView"},
    },
    "react-native": {
        "android": {"name": "React Native", "core_language": "JavaScript / Kotlin", "renderer": "Native Android Views"},
        "ios": {"name": "React Native", "core_language": "JavaScript / ObjC++", "renderer": "Native UIKit Views"},
    },
    "flutter": {
        "android": {"name": "Flutter", "core_language": "Dart / C++", "renderer": "Impeller / Skia"},
        "ios": {"name": "Flutter", "core_language": "Dart / C++", "renderer": "Impeller / Skia"},
    },
}


def make_skipped_mobile_entry(
    *,
    fid: str,
    platform_name: str,
    reason: str,
    version: str | None = None,
    build_command: str | None = None,
) -> dict[str, Any]:
    meta = _FRAMEWORK_META[fid][platform_name]
    return {
        "id": fid,
        "name": meta["name"],
        "framework": fid,
        "platform": platform_name,
        "version": version,
        "core_language": meta["core_language"],
        "renderer": meta["renderer"],
        "status": "skipped",
        "skip_reason": reason,
        "build_command": build_command,
        "clean_build_s": None,
        "clean_build_samples_s": [],
        "incremental_rebuild_s": None,
        "artifact_path": None,
        "artifact_type": None,
        "artifact_size_bytes": None,
        "artifact_variants": {},
        "dev_workspace_bytes": None,
        "dev_breakdown_bytes": None,
        "disk_purged_bytes": 0,
        "runtime_status": "skipped",
        "runtime_skip_reason": reason,
        "cold_launch_ms": None,
        "memory_kib": None,
    }


def _ok_mobile_entry(
    *,
    fid: str,
    platform_name: str,
    version: str | None,
    build_command: str,
    clean_build_s: float,
    incremental_rebuild_s: float | None,
    artifact_path: str,
    artifact_type: str,
    artifact_size_bytes: int,
    artifact_variants: dict[str, int],
    disk: dict[str, Any],
    disk_purged_bytes: int,
    runtime_res: dict[str, Any],
) -> dict[str, Any]:
    meta = _FRAMEWORK_META[fid][platform_name]
    return {
        "id": fid,
        "name": meta["name"],
        "framework": fid,
        "platform": platform_name,
        "version": version,
        "core_language": meta["core_language"],
        "renderer": meta["renderer"],
        "status": "ok",
        "skip_reason": None,
        "build_command": build_command,
        "clean_build_s": clean_build_s,
        "clean_build_samples_s": [clean_build_s],
        "incremental_rebuild_s": incremental_rebuild_s,
        "artifact_path": artifact_path,
        "artifact_type": artifact_type,
        "artifact_size_bytes": artifact_size_bytes,
        "artifact_variants": artifact_variants,
        "dev_workspace_bytes": disk["dev_workspace_bytes"],
        "dev_breakdown_bytes": disk["dev_breakdown_bytes"],
        "disk_purged_bytes": disk_purged_bytes,
        "runtime_status": runtime_res["runtime_status"],
        "runtime_skip_reason": runtime_res.get("runtime_skip_reason"),
        "cold_launch_ms": runtime_res.get("cold_launch_ms"),
        "memory_kib": runtime_res.get("memory_kib"),
    }


# ---------------------------------------------------------------------------
# Best-effort Runtime Launch & Memory Probes
# ---------------------------------------------------------------------------


def _measure_android_runtime(
    apk_path: Path,
    *,
    package_id: str,
    activity_name: str,
    adb_bin: str | None,
    samples: int,
    env: dict[str, str],
) -> dict[str, Any]:
    if not adb_bin:
        return {"runtime_status": "skipped", "runtime_skip_reason": "adb not found on PATH"}
    dev_res = _run_cmd([adb_bin, "devices"], env=env, timeout=15)
    serials = parse_adb_devices(dev_res.stdout)
    if not serials:
        kvm_ok = os.path.exists("/dev/kvm") and os.access("/dev/kvm", os.R_OK | os.W_OK)
        reason = (
            "no booted Android device or emulator detected via adb"
            if kvm_ok
            else "no booted Android emulator and /dev/kvm unavailable for headless AVD acceleration"
        )
        return {"runtime_status": "skipped", "runtime_skip_reason": reason}

    serial = serials[0]
    inst = _run_cmd([adb_bin, "-s", serial, "install", "-r", str(apk_path)], env=env, timeout=120)
    if inst.returncode != 0:
        return {
            "runtime_status": "skipped",
            "runtime_skip_reason": f"adb install failed: {h2h._format_cmd_error(inst, 240)}",
        }

    launch_secs: list[float] = []
    pss_samples: list[int] = []
    rss_samples: list[int] = []
    component = f"{package_id}/{activity_name}"
    for _ in range(max(1, samples)):
        _run_cmd([adb_bin, "-s", serial, "shell", "am", "force-stop", package_id], env=env, timeout=20)
        start_res = _run_cmd(
            [adb_bin, "-s", serial, "shell", "am", "start", "-W", "-n", component],
            env=env,
            timeout=60,
        )
        t_ms = parse_adb_am_start_total_time_ms(start_res.stdout)
        if start_res.returncode == 0 and t_ms is not None:
            launch_secs.append(t_ms / 1000.0)
        time.sleep(2.0)
        mem_res = _run_cmd(
            [adb_bin, "-s", serial, "shell", "dumpsys", "meminfo", package_id],
            env=env,
            timeout=30,
        )
        parsed_mem = parse_adb_dumpsys_meminfo(mem_res.stdout)
        if parsed_mem["pss_kib"] is not None:
            pss_samples.append(parsed_mem["pss_kib"])
        if parsed_mem["rss_kib"] is not None:
            rss_samples.append(parsed_mem["rss_kib"])

    if not launch_secs:
        return {
            "runtime_status": "skipped",
            "runtime_skip_reason": "adb am start -W did not return TotalTime",
        }
    return {
        "runtime_status": "ok",
        "runtime_skip_reason": None,
        "cold_launch_ms": bench.summarize_latencies(launch_secs),
        "memory_kib": {
            "method": "adb_dumpsys_meminfo",
            "pss_kib": max(pss_samples) if pss_samples else None,
            "rss_kib": max(rss_samples) if rss_samples else None,
            "pss_samples_kib": pss_samples,
            "rss_samples_kib": rss_samples,
        },
    }


def _measure_ios_simulator_runtime(
    app_bundle: Path,
    *,
    bundle_id: str,
    samples: int,
    env: dict[str, str],
) -> dict[str, Any]:
    if sys.platform != "darwin" or not shutil.which("xcrun"):
        return {
            "runtime_status": "skipped",
            "runtime_skip_reason": "iOS Simulator runtime requires macOS with xcrun simctl",
        }
    rt_res = _run_cmd(["xcrun", "simctl", "list", "-j", "runtimes"], env=env, timeout=60)
    dev_res = _run_cmd(["xcrun", "simctl", "list", "-j", "devices", "available"], env=env, timeout=60)
    udid = select_ios_simulator_udid(rt_res.stdout, dev_res.stdout)
    if not udid:
        return {
            "runtime_status": "skipped",
            "runtime_skip_reason": "no available iOS Simulator device/runtime found",
        }

    _run_cmd(["xcrun", "simctl", "boot", udid], env=env, timeout=60)
    boot_status = _run_cmd(["xcrun", "simctl", "bootstatus", udid, "-b"], env=env, timeout=180)
    if boot_status.returncode != 0:
        return {
            "runtime_status": "skipped",
            "runtime_skip_reason": f"iOS Simulator failed to boot: {h2h._format_cmd_error(boot_status, 240)}",
        }
    try:
        inst = _run_cmd(["xcrun", "simctl", "install", udid, str(app_bundle)], env=env, timeout=120)
        if inst.returncode != 0:
            return {
                "runtime_status": "skipped",
                "runtime_skip_reason": f"simctl install failed: {h2h._format_cmd_error(inst, 240)}",
            }

        launch_secs: list[float] = []
        rss_samples: list[int] = []
        footprint_samples: list[int] = []

        for _ in range(max(1, samples)):
            _run_cmd(["xcrun", "simctl", "terminate", udid, bundle_id], env=env, timeout=20)
            t0 = time.perf_counter()
            lres = _run_cmd(["xcrun", "simctl", "launch", udid, bundle_id], env=env, timeout=45)
            dt = time.perf_counter() - t0
            if lres.returncode == 0:
                launch_secs.append(dt)
                pid = parse_simctl_launch_pid(lres.stdout)
                if pid is not None:
                    time.sleep(2.0)
                    snap = bench.collect_macos_process_tree(pid)
                    if snap.get("total_rss_kb") is not None:
                        rss_samples.append(int(snap["total_rss_kb"]))
                    if snap.get("total_pss_kb") is not None:
                        footprint_samples.append(int(snap["total_pss_kb"]))
            _run_cmd(["xcrun", "simctl", "terminate", udid, bundle_id], env=env, timeout=20)

        if not launch_secs:
            return {
                "runtime_status": "skipped",
                "runtime_skip_reason": "xcrun simctl launch failed for all samples",
            }
        return {
            "runtime_status": "ok",
            "runtime_skip_reason": None,
            "cold_launch_ms": bench.summarize_latencies(launch_secs),
            "memory_kib": {
                "method": "macos_simctl_ps_footprint",
                "footprint_kib": max(footprint_samples) if footprint_samples else None,
                "rss_kib": max(rss_samples) if rss_samples else None,
                "footprint_samples_kib": footprint_samples,
                "rss_samples_kib": rss_samples,
            },
        }
    finally:
        _run_cmd(["xcrun", "simctl", "shutdown", udid], env=env, timeout=30)


# ---------------------------------------------------------------------------
# Framework Builders (Android & iOS)
# ---------------------------------------------------------------------------


def _find_first_file(root: Path, patterns: tuple[str, ...]) -> Path | None:
    if not root.exists():
        return None
    for pat in patterns:
        matches = sorted(root.glob(pat))
        for m in matches:
            if m.is_file() or (m.is_dir() and m.suffix == ".app"):
                return m
    return None


def _bench_vulpi_mobile(
    *,
    platform_name: str,
    work_dir: Path,
    vulpi_dir: Path | None,
    vulpi_bin: Path | None,
    env: dict[str, str],
    samples: int,
) -> dict[str, Any]:
    fid = "vulpi"
    version = h2h._git_describe(vulpi_dir)
    if not shutil.which("v"):
        return make_skipped_mobile_entry(fid=fid, platform_name=platform_name, version=version, reason="missing toolchain: v")
    if vulpi_dir is None and vulpi_bin is None:
        return make_skipped_mobile_entry(
            fid=fid,
            platform_name=platform_name,
            version=version,
            reason="vulpi checkout not found (set --vulpi-dir or VULPI_DIR)",
        )

    sdk_root = find_android_sdk_root(env)
    ndk_root = find_android_ndk_root(sdk_root, env)
    if platform_name == "android":
        if not sdk_root or not ndk_root or not find_android_build_tool(sdk_root, "aapt2") or not shutil.which("javac"):
            return make_skipped_mobile_entry(
                fid=fid,
                platform_name=platform_name,
                version=version,
                reason="missing Android SDK/NDK/build-tools/javac",
            )
    else:
        if sys.platform != "darwin" or not shutil.which("xcrun"):
            return make_skipped_mobile_entry(
                fid=fid,
                platform_name=platform_name,
                version=version,
                reason="iOS build requires macOS with Xcode xcrun",
            )

    ws = work_dir / "vulpi"
    shutil.copytree(MOBILE_APPS_DIR / "vulpi", ws)
    vmodules_dir = work_dir / "vulpi-vmodules"
    vtmp_dir = work_dir / "vulpi-vtmp"
    vcache_dir = work_dir / "vulpi-vcache"
    vmodules_dir.mkdir(parents=True, exist_ok=True)
    vtmp_dir.mkdir(parents=True, exist_ok=True)
    vcache_dir.mkdir(parents=True, exist_ok=True)
    if vulpi_dir is not None:
        link = vmodules_dir / "vulpi"
        if link.is_symlink() or link.exists():
            link.unlink()
        link.symlink_to(vulpi_dir)

    build_env = dict(env)
    build_env["VMODULES"] = str(vmodules_dir)
    build_env["VTMP"] = str(vtmp_dir)
    build_env["VCACHE"] = str(vcache_dir)
    if sdk_root:
        build_env.setdefault("ANDROID_SDK_ROOT", str(sdk_root))
        build_env.setdefault("ANDROID_HOME", str(sdk_root))
    if ndk_root:
        build_env.setdefault("ANDROID_NDK_ROOT", str(ndk_root))

    try:
        assert vulpi_dir is not None or vulpi_bin is not None
        cli_bin = h2h._resolve_vulpi_cli(
            vulpi_dir or REPO_DIR, work_dir, build_env, vulpi_bin=vulpi_bin
        )
    except RuntimeError as exc:
        purged = purge_framework_caches(ws, extra_cache_dirs=[vmodules_dir, vtmp_dir, vcache_dir], remove_workspace=True)
        entry = make_skipped_mobile_entry(fid=fid, platform_name=platform_name, version=version, reason=str(exc))
        entry["disk_purged_bytes"] = purged
        return entry

    fmt = "apk" if platform_name == "android" else "ios-app"
    build_cmd = [cli_bin, "bundle", "--format", fmt, "."]
    build_cmd_str = f"vulpi bundle --format {fmt} ."

    clean_s, res = _timed_cmd(build_cmd, cwd=ws, env=build_env, timeout=900)
    if res.returncode != 0:
        purged = purge_framework_caches(ws, extra_cache_dirs=[vmodules_dir, vtmp_dir, vcache_dir], remove_workspace=True)
        entry = make_skipped_mobile_entry(
            fid=fid,
            platform_name=platform_name,
            version=version,
            build_command=build_cmd_str,
            reason=f"vulpi mobile build failed: {h2h._format_cmd_error(res, 400)}",
        )
        entry["disk_purged_bytes"] = purged
        return entry

    disk = measure_mobile_workspace_disk_usage(ws, cache_dirs=[vtmp_dir, vcache_dir])

    inc_s: float | None = None
    with _touched_comment(ws / "main.v", "// bench incremental touch"):
        t_inc, inc_res = _timed_cmd(build_cmd, cwd=ws, env=build_env, timeout=900)
        if inc_res.returncode == 0:
            inc_s = round(t_inc, 3)

    variants: dict[str, int] = {}
    if platform_name == "android":
        art = _find_first_file(ws / "target" / "mobile" / "android", ("*-release.apk", "*.apk"))
        art_type = "apk"
        if art is None:
            purged = purge_framework_caches(ws, extra_cache_dirs=[vmodules_dir, vtmp_dir, vcache_dir], remove_workspace=True)
            entry = make_skipped_mobile_entry(
                fid=fid, platform_name=platform_name, version=version, build_command=build_cmd_str,
                reason="vulpi APK output not found after build",
            )
            entry["disk_purged_bytes"] = purged
            return entry
        art_bytes = _bundle_size_bytes(art)
        variants["apk_arm64_v8a"] = art_bytes
        runtime_res = _measure_android_runtime(
            art,
            package_id="dev.vulpi.mobilebench",
            activity_name="dev.vulpi.runtime.VulpiActivity",
            adb_bin=find_android_adb(sdk_root),
            samples=samples,
            env=build_env,
        )
    else:
        art = _find_first_file(ws / "target" / "mobile" / "ios-sim", ("*.app",))
        art_type = "app"
        if art is None:
            purged = purge_framework_caches(ws, extra_cache_dirs=[vmodules_dir, vtmp_dir, vcache_dir], remove_workspace=True)
            entry = make_skipped_mobile_entry(
                fid=fid, platform_name=platform_name, version=version, build_command=build_cmd_str,
                reason="vulpi .app output not found after build",
            )
            entry["disk_purged_bytes"] = purged
            return entry
        art_bytes = _bundle_size_bytes(art)
        variants["ios_sim_app"] = art_bytes
        # Also measure unsigned device .ipa if `vulpi bundle --format ipa` succeeds
        ipa_res = _run_cmd([cli_bin, "bundle", "--format", "ipa", "."], cwd=ws, env=build_env, timeout=600)
        if ipa_res.returncode == 0:
            ipa_art = _find_first_file(ws / "target" / "mobile" / "ios", ("*.ipa",))
            if ipa_art is not None:
                variants["ipa_unsigned"] = _bundle_size_bytes(ipa_art)
        runtime_res = _measure_ios_simulator_runtime(
            art, bundle_id="dev.vulpi.mobilebench", samples=samples, env=build_env
        )

    purged = purge_framework_caches(
        ws, extra_cache_dirs=[vmodules_dir, vtmp_dir, vcache_dir], remove_workspace=True
    )
    return _ok_mobile_entry(
        fid=fid,
        platform_name=platform_name,
        version=version,
        build_command=build_cmd_str,
        clean_build_s=round(clean_s, 3),
        incremental_rebuild_s=inc_s,
        artifact_path=art.name,
        artifact_type=art_type,
        artifact_size_bytes=art_bytes,
        artifact_variants=variants,
        disk=disk,
        disk_purged_bytes=purged,
        runtime_res=runtime_res,
    )


def _bench_tauri_mobile(
    *,
    platform_name: str,
    work_dir: Path,
    env: dict[str, str],
    samples: int,
) -> dict[str, Any]:
    fid = "tauri"
    if not shutil.which("cargo") or not shutil.which("rustc"):
        return make_skipped_mobile_entry(fid=fid, platform_name=platform_name, reason="missing Rust toolchain (cargo/rustc)")
    tauri_ver_res = _run_cmd(["cargo", "tauri", "--version"], env=env, timeout=15)
    if tauri_ver_res.returncode != 0:
        return make_skipped_mobile_entry(
            fid=fid, platform_name=platform_name, reason="missing Tauri v2 CLI (`cargo tauri`)"
        )
    version = tauri_ver_res.stdout.strip().splitlines()[0]

    sdk_root = find_android_sdk_root(env)
    ndk_root = find_android_ndk_root(sdk_root, env)
    if platform_name == "android":
        if not sdk_root or not ndk_root or not shutil.which("javac"):
            return make_skipped_mobile_entry(
                fid=fid, platform_name=platform_name, version=version, reason="missing Android SDK/NDK/javac"
            )
    else:
        if sys.platform != "darwin" or not shutil.which("xcodebuild"):
            return make_skipped_mobile_entry(
                fid=fid, platform_name=platform_name, version=version, reason="iOS build requires macOS with Xcode"
            )

    ws = work_dir / "tauri"
    shutil.copytree(MOBILE_APPS_DIR / "tauri", ws)
    gradle_home = work_dir / "tauri-gradle-home"
    build_env = dict(env)
    build_env["CARGO_TARGET_DIR"] = str(ws / "target")
    build_env["GRADLE_USER_HOME"] = str(gradle_home)
    if sdk_root:
        build_env.setdefault("ANDROID_SDK_ROOT", str(sdk_root))
        build_env.setdefault("ANDROID_HOME", str(sdk_root))
    if ndk_root:
        build_env.setdefault("ANDROID_NDK_ROOT", str(ndk_root))
        build_env.setdefault("NDK_HOME", str(ndk_root))

    init_sub = "android" if platform_name == "android" else "ios"
    init_res = _run_cmd(["cargo", "tauri", init_sub, "init", "--ci"], cwd=ws, env=build_env, timeout=600)
    if init_res.returncode != 0:
        purged = purge_framework_caches(ws, extra_cache_dirs=[gradle_home], remove_workspace=True)
        entry = make_skipped_mobile_entry(
            fid=fid,
            platform_name=platform_name,
            version=version,
            reason=f"cargo tauri {init_sub} init failed: {h2h._format_cmd_error(init_res, 350)}",
        )
        entry["disk_purged_bytes"] = purged
        return entry

    if platform_name == "android":
        build_cmd = ["cargo", "tauri", "android", "build", "--apk", "--ci", "--target", "aarch64"]
        build_cmd_str = "cargo tauri android build --apk --ci --target aarch64"
    else:
        build_cmd = ["cargo", "tauri", "ios", "build", "--ci"]
        build_cmd_str = "cargo tauri ios build --ci"

    clean_s, res = _timed_cmd(build_cmd, cwd=ws, env=build_env, timeout=1800)
    art: Path | None = None
    art_type = "apk" if platform_name == "android" else "app"
    if platform_name == "ios" and res.returncode != 0:
        # Fallback on macOS CI without signing team: build iphonesimulator .app via xcodebuild
        xcodeproj = _find_first_file(ws / "gen" / "apple", ("*.xcodeproj",))
        if xcodeproj is None:
            xcodeproj = next((p for p in (ws / "gen" / "apple").glob("*.xcodeproj") if p.is_dir()), None)
        if xcodeproj is not None:
            scheme = discover_xcode_scheme(xcodeproj, env=build_env)
            xc_cmd = [
                "xcodebuild",
                "-project",
                str(xcodeproj),
                "-scheme",
                scheme,
                "-sdk",
                "iphonesimulator",
                "-configuration",
                "Release",
                "-derivedDataPath",
                str(ws / "DerivedData"),
                "CODE_SIGNING_ALLOWED=NO",
                "build",
            ]
            build_cmd = xc_cmd
            build_cmd_str = f"xcodebuild -project {xcodeproj.name} -scheme {scheme} -sdk iphonesimulator -configuration Release build"
            clean_s, res = _timed_cmd(xc_cmd, cwd=ws, env=build_env, timeout=1800)

    if res.returncode != 0:
        purged = purge_framework_caches(ws, extra_cache_dirs=[gradle_home], remove_workspace=True)
        entry = make_skipped_mobile_entry(
            fid=fid,
            platform_name=platform_name,
            version=version,
            build_command=build_cmd_str,
            reason=f"tauri mobile build failed: {h2h._format_cmd_error(res, 350)}",
        )
        entry["disk_purged_bytes"] = purged
        return entry

    disk = measure_mobile_workspace_disk_usage(ws, cache_dirs=[gradle_home])

    inc_s: float | None = None
    with _touched_comment(ws / "src" / "lib.rs", "// bench incremental touch"):
        t_inc, inc_res = _timed_cmd(build_cmd, cwd=ws, env=build_env, timeout=1200)
        if inc_res.returncode == 0:
            inc_s = round(t_inc, 3)

    variants: dict[str, int] = {}
    if platform_name == "android":
        art = _find_first_file(
            ws / "gen" / "android" / "app" / "build" / "outputs" / "apk",
            ("**/*release*.apk", "**/*.apk"),
        )
        if art is None:
            purged = purge_framework_caches(ws, extra_cache_dirs=[gradle_home], remove_workspace=True)
            entry = make_skipped_mobile_entry(
                fid=fid, platform_name=platform_name, version=version, build_command=build_cmd_str,
                reason="Tauri Android APK output not found after build",
            )
            entry["disk_purged_bytes"] = purged
            return entry
        art_bytes = _bundle_size_bytes(art)
        variants["apk_arm64_v8a"] = art_bytes
        runtime_res = _measure_android_runtime(
            art,
            package_id="dev.vulpi.mobilebench.tauri",
            activity_name=".MainActivity",
            adb_bin=find_android_adb(sdk_root),
            samples=samples,
            env=build_env,
        )
    else:
        art = _find_first_file(
            ws / "DerivedData",
            ("Build/Products/Release-iphonesimulator/*.app", "**/*.app"),
        ) or _find_first_file(ws / "gen" / "apple", ("build/**/*.app", "**/*.ipa"))
        if art is None:
            purged = purge_framework_caches(ws, extra_cache_dirs=[gradle_home], remove_workspace=True)
            entry = make_skipped_mobile_entry(
                fid=fid, platform_name=platform_name, version=version, build_command=build_cmd_str,
                reason="Tauri iOS .app/.ipa output not found after build",
            )
            entry["disk_purged_bytes"] = purged
            return entry
        art_type = "ipa" if art.suffix == ".ipa" else "app"
        art_bytes = _bundle_size_bytes(art)
        variants["ios_sim_app" if art_type == "app" else "ipa_unsigned"] = art_bytes
        runtime_res = (
            _measure_ios_simulator_runtime(
                art, bundle_id="dev.vulpi.mobilebench.tauri", samples=samples, env=build_env
            )
            if art_type == "app"
            else {"runtime_status": "skipped", "runtime_skip_reason": "device .ipa cannot launch on simulator"}
        )

    purged = purge_framework_caches(ws, extra_cache_dirs=[gradle_home], remove_workspace=True)
    return _ok_mobile_entry(
        fid=fid,
        platform_name=platform_name,
        version=version,
        build_command=build_cmd_str,
        clean_build_s=round(clean_s, 3),
        incremental_rebuild_s=inc_s,
        artifact_path=art.name,
        artifact_type=art_type,
        artifact_size_bytes=art_bytes,
        artifact_variants=variants,
        disk=disk,
        disk_purged_bytes=purged,
        runtime_res=runtime_res,
    )


def _bench_capacitor_mobile(
    *,
    platform_name: str,
    work_dir: Path,
    env: dict[str, str],
    samples: int,
) -> dict[str, Any]:
    fid = "capacitor"
    if not shutil.which("node") or not shutil.which("npm") or not shutil.which("npx"):
        return make_skipped_mobile_entry(fid=fid, platform_name=platform_name, reason="missing Node.js / npm / npx")
    sdk_root = find_android_sdk_root(env)
    if platform_name == "android":
        if not sdk_root or not shutil.which("javac"):
            return make_skipped_mobile_entry(fid=fid, platform_name=platform_name, reason="missing Android SDK or javac")
    else:
        if sys.platform != "darwin" or not shutil.which("xcodebuild"):
            return make_skipped_mobile_entry(fid=fid, platform_name=platform_name, reason="iOS build requires macOS with Xcode")

    ws = work_dir / "capacitor"
    shutil.copytree(MOBILE_APPS_DIR / "capacitor", ws)
    gradle_home = work_dir / "cap-gradle-home"
    build_env = dict(env)
    build_env["GRADLE_USER_HOME"] = str(gradle_home)
    if sdk_root:
        build_env.setdefault("ANDROID_SDK_ROOT", str(sdk_root))
        build_env.setdefault("ANDROID_HOME", str(sdk_root))

    npm_res = _run_cmd(["npm", "install", "--no-audit", "--no-fund"], cwd=ws, env=build_env, timeout=600)
    if npm_res.returncode != 0:
        purged = purge_framework_caches(ws, extra_cache_dirs=[gradle_home], remove_workspace=True)
        entry = make_skipped_mobile_entry(
            fid=fid, platform_name=platform_name,
            reason=f"npm install failed: {h2h._format_cmd_error(npm_res, 350)}",
        )
        entry["disk_purged_bytes"] = purged
        return entry

    cap_ver = None
    pkg_json = ws / "node_modules" / "@capacitor" / "core" / "package.json"
    if pkg_json.is_file():
        try:
            cap_ver = str(json.loads(pkg_json.read_text(encoding="utf-8")).get("version"))
        except (OSError, json.JSONDecodeError):
            pass

    add_res = _run_cmd(["npx", "cap", "add", platform_name], cwd=ws, env=build_env, timeout=300)
    if add_res.returncode != 0:
        purged = purge_framework_caches(ws, extra_cache_dirs=[gradle_home], remove_workspace=True)
        entry = make_skipped_mobile_entry(
            fid=fid, platform_name=platform_name, version=cap_ver,
            reason=f"npx cap add {platform_name} failed: {h2h._format_cmd_error(add_res, 350)}",
        )
        entry["disk_purged_bytes"] = purged
        return entry

    if platform_name == "android":
        build_cmd = ["./gradlew", "assembleRelease", "--no-daemon"]
        build_cwd = ws / "android"
        build_cmd_str = "npx cap sync android && ./gradlew assembleRelease --no-daemon"
    else:
        build_cmd = [
            "xcodebuild",
            "-workspace",
            str(ws / "ios" / "App" / "App.xcworkspace"),
            "-scheme",
            "App",
            "-sdk",
            "iphonesimulator",
            "-configuration",
            "Release",
            "-derivedDataPath",
            str(ws / "DerivedData"),
            "CODE_SIGNING_ALLOWED=NO",
            "build",
        ]
        build_cwd = ws
        build_cmd_str = "npx cap sync ios && xcodebuild -workspace App.xcworkspace -scheme App -sdk iphonesimulator -configuration Release build"

    clean_s, res = _timed_cmd(build_cmd, cwd=build_cwd, env=build_env, timeout=1200)
    if res.returncode != 0:
        purged = purge_framework_caches(ws, extra_cache_dirs=[gradle_home], remove_workspace=True)
        entry = make_skipped_mobile_entry(
            fid=fid, platform_name=platform_name, version=cap_ver, build_command=build_cmd_str,
            reason=f"capacitor build failed: {h2h._format_cmd_error(res, 350)}",
        )
        entry["disk_purged_bytes"] = purged
        return entry

    disk = measure_mobile_workspace_disk_usage(ws, cache_dirs=[gradle_home])

    inc_s: float | None = None
    with _touched_comment(ws / "www" / "index.html", "<!-- bench incremental touch -->"):
        _run_cmd(["npx", "cap", "copy", platform_name], cwd=ws, env=build_env, timeout=180)
        t_inc, inc_res = _timed_cmd(build_cmd, cwd=build_cwd, env=build_env, timeout=1200)
        if inc_res.returncode == 0:
            inc_s = round(t_inc, 3)

    variants: dict[str, int] = {}
    if platform_name == "android":
        art = _find_first_file(
            ws / "android" / "app" / "build" / "outputs" / "apk" / "release",
            ("*.apk",),
        )
        art_type = "apk"
        if art is None:
            purged = purge_framework_caches(ws, extra_cache_dirs=[gradle_home], remove_workspace=True)
            entry = make_skipped_mobile_entry(
                fid=fid, platform_name=platform_name, version=cap_ver, build_command=build_cmd_str,
                reason="Capacitor release APK not found",
            )
            entry["disk_purged_bytes"] = purged
            return entry
        art_bytes = _bundle_size_bytes(art)
        variants["apk_universal"] = art_bytes
        runtime_res = _measure_android_runtime(
            art,
            package_id="dev.vulpi.mobilebench.capacitor",
            activity_name=".MainActivity",
            adb_bin=find_android_adb(sdk_root),
            samples=samples,
            env=build_env,
        )
    else:
        art = _find_first_file(
            ws / "DerivedData",
            ("Build/Products/Release-iphonesimulator/*.app", "**/*.app"),
        )
        art_type = "app"
        if art is None:
            purged = purge_framework_caches(ws, extra_cache_dirs=[gradle_home], remove_workspace=True)
            entry = make_skipped_mobile_entry(
                fid=fid, platform_name=platform_name, version=cap_ver, build_command=build_cmd_str,
                reason="Capacitor iOS Simulator .app not found",
            )
            entry["disk_purged_bytes"] = purged
            return entry
        art_bytes = _bundle_size_bytes(art)
        variants["ios_sim_app"] = art_bytes
        runtime_res = _measure_ios_simulator_runtime(
            art, bundle_id="dev.vulpi.mobilebench.capacitor", samples=samples, env=build_env
        )

    purged = purge_framework_caches(ws, extra_cache_dirs=[gradle_home], remove_workspace=True)
    return _ok_mobile_entry(
        fid=fid,
        platform_name=platform_name,
        version=cap_ver,
        build_command=build_cmd_str,
        clean_build_s=round(clean_s, 3),
        incremental_rebuild_s=inc_s,
        artifact_path=art.name,
        artifact_type=art_type,
        artifact_size_bytes=art_bytes,
        artifact_variants=variants,
        disk=disk,
        disk_purged_bytes=purged,
        runtime_res=runtime_res,
    )


def _bench_react_native_mobile(
    *,
    platform_name: str,
    work_dir: Path,
    env: dict[str, str],
    samples: int,
) -> dict[str, Any]:
    fid = "react-native"
    if not shutil.which("node") or not shutil.which("npm") or not shutil.which("npx"):
        return make_skipped_mobile_entry(fid=fid, platform_name=platform_name, reason="missing Node.js / npm / npx")
    sdk_root = find_android_sdk_root(env)
    ndk_root = find_android_ndk_root(sdk_root, env)
    if platform_name == "android":
        if not sdk_root or not shutil.which("javac"):
            return make_skipped_mobile_entry(fid=fid, platform_name=platform_name, reason="missing Android SDK or javac")
    else:
        if sys.platform != "darwin" or not shutil.which("xcodebuild") or not shutil.which("pod"):
            return make_skipped_mobile_entry(
                fid=fid, platform_name=platform_name, reason="React Native iOS build requires macOS with Xcode and CocoaPods"
            )

    ws = work_dir / "react-native"
    gradle_home = work_dir / "rn-gradle-home"
    build_env = dict(env)
    build_env["GRADLE_USER_HOME"] = str(gradle_home)
    if sdk_root:
        build_env.setdefault("ANDROID_SDK_ROOT", str(sdk_root))
        build_env.setdefault("ANDROID_HOME", str(sdk_root))
    if ndk_root:
        build_env.setdefault("ANDROID_NDK_ROOT", str(ndk_root))

    # Scaffold native android/ios dirs matching the CLI template, then overlay minimal App.js/index.js
    init_res = _run_cmd(
        [
            "npx",
            "--yes",
            "@react-native-community/cli",
            "init",
            "VulpiMobileBenchRN",
            "--skip-git-init",
            "--skip-install",
            "--directory",
            str(ws),
        ],
        cwd=work_dir,
        env=build_env,
        timeout=600,
    )
    if init_res.returncode != 0 or not ws.exists():
        purged = purge_framework_caches(ws, extra_cache_dirs=[gradle_home], remove_workspace=True)
        entry = make_skipped_mobile_entry(
            fid=fid, platform_name=platform_name,
            reason=f"React Native native template init failed: {h2h._format_cmd_error(init_res, 350)}",
        )
        entry["disk_purged_bytes"] = purged
        return entry

    for fname in ("App.js", "index.js", "app.json"):
        src = MOBILE_APPS_DIR / "react-native" / fname
        if src.is_file():
            shutil.copy2(src, ws / fname)
    for tsx in (ws / "App.tsx",):
        if tsx.exists():
            tsx.unlink()

    npm_res = _run_cmd(["npm", "install", "--no-audit", "--no-fund"], cwd=ws, env=build_env, timeout=900)
    if npm_res.returncode != 0:
        purged = purge_framework_caches(ws, extra_cache_dirs=[gradle_home], remove_workspace=True)
        entry = make_skipped_mobile_entry(
            fid=fid, platform_name=platform_name,
            reason=f"npm install failed: {h2h._format_cmd_error(npm_res, 350)}",
        )
        entry["disk_purged_bytes"] = purged
        return entry

    rn_ver = None
    rn_pkg = ws / "node_modules" / "react-native" / "package.json"
    if rn_pkg.is_file():
        try:
            rn_ver = str(json.loads(rn_pkg.read_text(encoding="utf-8")).get("version"))
        except (OSError, json.JSONDecodeError):
            pass

    if platform_name == "android":
        build_cmd = ["./gradlew", "assembleRelease", "--no-daemon"]
        build_cwd = ws / "android"
        build_cmd_str = "./gradlew assembleRelease --no-daemon"
    else:
        pod_res = _run_cmd(["pod", "install"], cwd=ws / "ios", env=build_env, timeout=900)
        if pod_res.returncode != 0:
            purged = purge_framework_caches(ws, extra_cache_dirs=[gradle_home], remove_workspace=True)
            entry = make_skipped_mobile_entry(
                fid=fid, platform_name=platform_name, version=rn_ver,
                reason=f"pod install failed: {h2h._format_cmd_error(pod_res, 350)}",
            )
            entry["disk_purged_bytes"] = purged
            return entry
        build_cmd = [
            "xcodebuild",
            "-workspace",
            str(ws / "ios" / "VulpiMobileBenchRN.xcworkspace"),
            "-scheme",
            "VulpiMobileBenchRN",
            "-sdk",
            "iphonesimulator",
            "-configuration",
            "Release",
            "-derivedDataPath",
            str(ws / "DerivedData"),
            "CODE_SIGNING_ALLOWED=NO",
            "build",
        ]
        build_cwd = ws
        build_cmd_str = "xcodebuild -workspace VulpiMobileBenchRN.xcworkspace -scheme VulpiMobileBenchRN -sdk iphonesimulator -configuration Release build"

    clean_s, res = _timed_cmd(build_cmd, cwd=build_cwd, env=build_env, timeout=1800)
    if res.returncode != 0:
        purged = purge_framework_caches(ws, extra_cache_dirs=[gradle_home], remove_workspace=True)
        entry = make_skipped_mobile_entry(
            fid=fid, platform_name=platform_name, version=rn_ver, build_command=build_cmd_str,
            reason=f"React Native build failed: {h2h._format_cmd_error(res, 350)}",
        )
        entry["disk_purged_bytes"] = purged
        return entry

    disk = measure_mobile_workspace_disk_usage(ws, cache_dirs=[gradle_home])

    inc_s: float | None = None
    with _touched_comment(ws / "App.js", "// bench incremental touch"):
        t_inc, inc_res = _timed_cmd(build_cmd, cwd=build_cwd, env=build_env, timeout=1800)
        if inc_res.returncode == 0:
            inc_s = round(t_inc, 3)

    variants: dict[str, int] = {}
    if platform_name == "android":
        art = _find_first_file(
            ws / "android" / "app" / "build" / "outputs" / "apk" / "release",
            ("*.apk",),
        )
        art_type = "apk"
        if art is None:
            purged = purge_framework_caches(ws, extra_cache_dirs=[gradle_home], remove_workspace=True)
            entry = make_skipped_mobile_entry(
                fid=fid, platform_name=platform_name, version=rn_ver, build_command=build_cmd_str,
                reason="React Native release APK not found",
            )
            entry["disk_purged_bytes"] = purged
            return entry
        art_bytes = _bundle_size_bytes(art)
        variants["apk_universal"] = art_bytes
        runtime_res = _measure_android_runtime(
            art,
            package_id="com.vulpimobilebenchrn",
            activity_name=".MainActivity",
            adb_bin=find_android_adb(sdk_root),
            samples=samples,
            env=build_env,
        )
    else:
        art = _find_first_file(
            ws / "DerivedData",
            ("Build/Products/Release-iphonesimulator/*.app", "**/*.app"),
        )
        art_type = "app"
        if art is None:
            purged = purge_framework_caches(ws, extra_cache_dirs=[gradle_home], remove_workspace=True)
            entry = make_skipped_mobile_entry(
                fid=fid, platform_name=platform_name, version=rn_ver, build_command=build_cmd_str,
                reason="React Native iOS Simulator .app not found",
            )
            entry["disk_purged_bytes"] = purged
            return entry
        art_bytes = _bundle_size_bytes(art)
        variants["ios_sim_app"] = art_bytes
        runtime_res = _measure_ios_simulator_runtime(
            art, bundle_id="org.reactjs.native.example.VulpiMobileBenchRN", samples=samples, env=build_env
        )

    purged = purge_framework_caches(ws, extra_cache_dirs=[gradle_home], remove_workspace=True)
    return _ok_mobile_entry(
        fid=fid,
        platform_name=platform_name,
        version=rn_ver,
        build_command=build_cmd_str,
        clean_build_s=round(clean_s, 3),
        incremental_rebuild_s=inc_s,
        artifact_path=art.name,
        artifact_type=art_type,
        artifact_size_bytes=art_bytes,
        artifact_variants=variants,
        disk=disk,
        disk_purged_bytes=purged,
        runtime_res=runtime_res,
    )


def _bench_flutter_mobile(
    *,
    platform_name: str,
    work_dir: Path,
    env: dict[str, str],
    samples: int,
) -> dict[str, Any]:
    fid = "flutter"
    if not shutil.which("flutter"):
        return make_skipped_mobile_entry(fid=fid, platform_name=platform_name, reason="missing toolchain: flutter")
    fl_ver_res = _run_cmd(["flutter", "--version"], env=env, timeout=30)
    version = fl_ver_res.stdout.strip().splitlines()[0] if fl_ver_res.returncode == 0 and fl_ver_res.stdout.strip() else None

    sdk_root = find_android_sdk_root(env)
    if platform_name == "android":
        if not sdk_root or not shutil.which("javac"):
            return make_skipped_mobile_entry(
                fid=fid, platform_name=platform_name, version=version, reason="missing Android SDK or javac"
            )
    else:
        if sys.platform != "darwin" or not shutil.which("xcodebuild"):
            return make_skipped_mobile_entry(
                fid=fid, platform_name=platform_name, version=version, reason="iOS build requires macOS with Xcode"
            )

    ws = work_dir / "flutter"
    shutil.copytree(MOBILE_APPS_DIR / "flutter", ws)
    gradle_home = work_dir / "flutter-gradle-home"
    build_env = dict(env)
    build_env["GRADLE_USER_HOME"] = str(gradle_home)
    if sdk_root:
        build_env.setdefault("ANDROID_SDK_ROOT", str(sdk_root))
        build_env.setdefault("ANDROID_HOME", str(sdk_root))

    create_res = _run_cmd(
        [
            "flutter",
            "create",
            "--platforms",
            platform_name,
            "--org",
            "dev.vulpi.bench",
            "--project-name",
            "vulpi_mobile_bench_flutter",
            ".",
        ],
        cwd=ws,
        env=build_env,
        timeout=300,
    )
    if create_res.returncode != 0:
        purged = purge_framework_caches(ws, extra_cache_dirs=[gradle_home], remove_workspace=True)
        entry = make_skipped_mobile_entry(
            fid=fid, platform_name=platform_name, version=version,
            reason=f"flutter create failed: {h2h._format_cmd_error(create_res, 350)}",
        )
        entry["disk_purged_bytes"] = purged
        return entry

    # Ensure our minimal main.dart and pubspec.yaml are preserved
    shutil.copy2(MOBILE_APPS_DIR / "flutter" / "lib" / "main.dart", ws / "lib" / "main.dart")
    shutil.copy2(MOBILE_APPS_DIR / "flutter" / "pubspec.yaml", ws / "pubspec.yaml")
    _run_cmd(["flutter", "pub", "get"], cwd=ws, env=build_env, timeout=300)

    if platform_name == "android":
        build_cmd = ["flutter", "build", "apk", "--release", "--target-platform", "android-arm64"]
        build_cmd_str = "flutter build apk --release --target-platform android-arm64"
    else:
        build_cmd = ["flutter", "build", "ios", "--release", "--no-codesign"]
        build_cmd_str = "flutter build ios --release --no-codesign"

    clean_s, res = _timed_cmd(build_cmd, cwd=ws, env=build_env, timeout=1200)
    if res.returncode != 0:
        purged = purge_framework_caches(ws, extra_cache_dirs=[gradle_home], remove_workspace=True)
        entry = make_skipped_mobile_entry(
            fid=fid, platform_name=platform_name, version=version, build_command=build_cmd_str,
            reason=f"flutter build failed: {h2h._format_cmd_error(res, 350)}",
        )
        entry["disk_purged_bytes"] = purged
        return entry

    disk = measure_mobile_workspace_disk_usage(ws, cache_dirs=[gradle_home])

    inc_s: float | None = None
    with _touched_comment(ws / "lib" / "main.dart", "// bench incremental touch"):
        t_inc, inc_res = _timed_cmd(build_cmd, cwd=ws, env=build_env, timeout=1200)
        if inc_res.returncode == 0:
            inc_s = round(t_inc, 3)

    variants: dict[str, int] = {}
    if platform_name == "android":
        art = _find_first_file(
            ws / "build" / "app" / "outputs" / "flutter-apk",
            ("app-release.apk", "*.apk"),
        )
        art_type = "apk"
        if art is None:
            purged = purge_framework_caches(ws, extra_cache_dirs=[gradle_home], remove_workspace=True)
            entry = make_skipped_mobile_entry(
                fid=fid, platform_name=platform_name, version=version, build_command=build_cmd_str,
                reason="Flutter release APK not found",
            )
            entry["disk_purged_bytes"] = purged
            return entry
        art_bytes = _bundle_size_bytes(art)
        variants["apk_arm64_v8a"] = art_bytes
        runtime_res = _measure_android_runtime(
            art,
            package_id="dev.vulpi.bench.vulpi_mobile_bench_flutter",
            activity_name=".MainActivity",
            adb_bin=find_android_adb(sdk_root),
            samples=samples,
            env=build_env,
        )
    else:
        art = (
            _find_first_file(ws / "build" / "ios" / "iphoneos", ("*.app",))
            or _find_first_file(ws / "build" / "ios" / "Release-iphoneos", ("*.app",))
            or _find_first_file(ws / "build" / "ios" / "iphonesimulator", ("*.app",))
            or _find_first_file(ws / "build" / "ios" / "Release-iphonesimulator", ("*.app",))
        )
        art_type = "app"
        if art is None:
            purged = purge_framework_caches(ws, extra_cache_dirs=[gradle_home], remove_workspace=True)
            entry = make_skipped_mobile_entry(
                fid=fid, platform_name=platform_name, version=version, build_command=build_cmd_str,
                reason="Flutter iOS .app not found",
            )
            entry["disk_purged_bytes"] = purged
            return entry
        art_bytes = _bundle_size_bytes(art)
        if "simulator" in str(art).lower():
            variants["ios_sim_app"] = art_bytes
            runtime_res = _measure_ios_simulator_runtime(
                art, bundle_id="dev.vulpi.bench.vulpiMobileBenchFlutter", samples=samples, env=build_env
            )
        else:
            variants["ios_device_app"] = art_bytes
            runtime_res = {
                "runtime_status": "skipped",
                "runtime_skip_reason": "Flutter release --no-codesign targets iphoneos (Flutter CLI disallows --release for simulators)",
            }

    purged = purge_framework_caches(ws, extra_cache_dirs=[gradle_home], remove_workspace=True)
    return _ok_mobile_entry(
        fid=fid,
        platform_name=platform_name,
        version=version,
        build_command=build_cmd_str,
        clean_build_s=round(clean_s, 3),
        incremental_rebuild_s=inc_s,
        artifact_path=art.name,
        artifact_type=art_type,
        artifact_size_bytes=art_bytes,
        artifact_variants=variants,
        disk=disk,
        disk_purged_bytes=purged,
        runtime_res=runtime_res,
    )


# ---------------------------------------------------------------------------
# Orchestration & Markdown Rendering
# ---------------------------------------------------------------------------


def run_mobile_benchmarks(
    *,
    platform_name: str,
    frameworks: list[str] | None = None,
    samples: int = 3,
    vulpi_dir: Path | None = None,
    vulpi_bin: Path | None = None,
    probe_only: bool = False,
    work_dir: Path | None = None,
) -> dict[str, Any]:
    if platform_name not in VALID_PLATFORMS:
        raise ValueError(f"unsupported mobile platform {platform_name!r}; want {VALID_PLATFORMS}")

    selected = frameworks or list(MOBILE_FRAMEWORK_IDS)
    for fid in selected:
        if fid not in MOBILE_FRAMEWORK_IDS:
            raise ValueError(f"unknown framework {fid!r}; want {MOBILE_FRAMEWORK_IDS}")

    resolved_vulpi = h2h.resolve_vulpi_dir(vulpi_dir)
    env_meta = probe_mobile_environment(
        platform_name, vulpi_dir=resolved_vulpi, vulpi_bin=vulpi_bin
    )
    base_env = dict(os.environ)

    results: list[dict[str, Any]] = []
    if probe_only:
        for fid in selected:
            results.append(
                make_skipped_mobile_entry(
                    fid=fid,
                    platform_name=platform_name,
                    reason="probe-only mode (no mobile builds executed)",
                )
            )
    else:
        tmp_created = work_dir is None
        root_tmp = work_dir or Path(tempfile.mkdtemp(prefix=f"vulpi-mobile-bench-{platform_name}-"))
        root_tmp.mkdir(parents=True, exist_ok=True)
        try:
            for fid in selected:
                if fid == "vulpi":
                    results.append(
                        _bench_vulpi_mobile(
                            platform_name=platform_name,
                            work_dir=root_tmp,
                            vulpi_dir=resolved_vulpi,
                            vulpi_bin=vulpi_bin,
                            env=base_env,
                            samples=samples,
                        )
                    )
                elif fid == "tauri":
                    results.append(
                        _bench_tauri_mobile(
                            platform_name=platform_name,
                            work_dir=root_tmp,
                            env=base_env,
                            samples=samples,
                        )
                    )
                elif fid == "capacitor":
                    results.append(
                        _bench_capacitor_mobile(
                            platform_name=platform_name,
                            work_dir=root_tmp,
                            env=base_env,
                            samples=samples,
                        )
                    )
                elif fid == "react-native":
                    results.append(
                        _bench_react_native_mobile(
                            platform_name=platform_name,
                            work_dir=root_tmp,
                            env=base_env,
                            samples=samples,
                        )
                    )
                elif fid == "flutter":
                    results.append(
                        _bench_flutter_mobile(
                            platform_name=platform_name,
                            work_dir=root_tmp,
                            env=base_env,
                            samples=samples,
                        )
                    )
        finally:
            if tmp_created:
                shutil.rmtree(root_tmp, ignore_errors=True)

    gh_meta = env_meta.get("github_actions") or {}
    return {
        "schema_version": SCHEMA_VERSION,
        "generated_at": env_meta["timestamp_utc"],
        "platform": platform_name,
        "run_url": gh_meta.get("run_url"),
        "run_id": gh_meta.get("run_id"),
        "environment": env_meta,
        "frameworks": results,
        "methodology_notes": [
            f"All {platform_name} mobile frameworks were built sequentially on the exact same runner host.",
            "Each framework's `dev_workspace_bytes` was measured immediately after clean release build before purging intermediate caches (`target/`, `.gradle/`, `DerivedData/`, `.dart_tool/`, `Pods/`, `node_modules/`) to preserve CI runner disk.",
            "Missing toolchains, unsupported host OS targets, or unavailable Android emulators / iOS Simulators are recorded honestly as `skipped` with explicit `skip_reason`; zero numbers are fabricated.",
        ],
    }


def _fmt_bytes(val: int | None) -> str:
    if val is None:
        return "n/a"
    return f"{val / (1024 * 1024):.2f} MiB ({val:,} B)"


def render_mobile_platform_markdown(report: dict[str, Any]) -> str:
    env = report["environment"]
    plat = report["platform"]
    lines = [
        f"# Mobile Benchmarks ({plat})",
        "",
        f"- **Schema version:** `{report['schema_version']}`",
        f"- **Generated (UTC):** `{report['generated_at']}`",
        f"- **OS / Kernel:** `{env.get('os')} {env.get('os_release')}` (`{env.get('arch')}`) · `{env.get('kernel')}`",
        f"- **CPU / RAM:** `{env.get('cpu_model') or 'unknown'}` ({env.get('cpu_count')} cores) · `{env.get('ram_total_mib')} MiB`",
    ]
    if report.get("run_url"):
        lines.append(f"- **GitHub Actions Run:** {report['run_url']}")
    lines.extend(
        [
            "",
            "| Framework | Status | Clean Build (s) | Incr Rebuild (s) | Artifact Size | Dev Workspace | Cold Launch p50 (ms) | Memory | Notes |",
            "|---|---|---:|---:|---:|---:|---:|---:|---|",
        ]
    )
    for fw in report.get("frameworks", []):
        cb = f"{fw['clean_build_s']:.2f}" if fw.get("clean_build_s") is not None else "n/a"
        ib = f"{fw['incremental_rebuild_s']:.2f}" if fw.get("incremental_rebuild_s") is not None else "n/a"
        art = _fmt_bytes(fw.get("artifact_size_bytes"))
        ws = _fmt_bytes(fw.get("dev_workspace_bytes"))
        cl = fw.get("cold_launch_ms") or {}
        cl_str = f"{cl['p50_ms']:.1f}" if cl.get("p50_ms") is not None else "n/a"
        mem = fw.get("memory_kib") or {}
        mem_val = mem.get("pss_kib") or mem.get("footprint_kib") or mem.get("rss_kib")
        mem_str = f"{mem_val / 1024.0:.1f} MiB" if mem_val is not None else "n/a"
        note = fw.get("skip_reason") or fw.get("runtime_skip_reason") or "ok"
        lines.append(
            f"| `{fw['name']}` | `{fw['status']}` | {cb} | {ib} | {art} | {ws} | {cl_str} | {mem_str} | {note} |"
        )
    return "\n".join(lines) + "\n"


def _parse_frameworks_arg(raw: list[str] | None) -> list[str] | None:
    if not raw:
        return None
    out: list[str] = []
    for item in raw:
        for part in item.split(","):
            p = part.strip()
            if p:
                out.append(p)
    return out or None


def main(argv: list[str] | None = None) -> int:
    default_platform = "ios" if sys.platform == "darwin" else "android"
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--platform", choices=VALID_PLATFORMS, default=default_platform)
    ap.add_argument(
        "--frameworks",
        nargs="+",
        default=None,
        help="Subset of frameworks (vulpi, tauri, capacitor, react-native, flutter)",
    )
    ap.add_argument("--samples", type=int, default=3, help="Runtime launch/memory samples")
    ap.add_argument("--vulpi-dir", default=None, help="Path to vulpi-apps/vulpi checkout")
    ap.add_argument("--vulpi-bin", default=None, help="Path to prebuilt vulpi CLI binary")
    ap.add_argument("--work-dir", default=None, help="Optional scratch workspace root")
    ap.add_argument("--probe-only", action="store_true", help="Probe environment without building")
    ap.add_argument("--output", required=True, help="Output JSON path")
    ap.add_argument("--md-out", default=None, help="Optional Markdown summary output path")
    args = ap.parse_args(argv)

    report = run_mobile_benchmarks(
        platform_name=args.platform,
        frameworks=_parse_frameworks_arg(args.frameworks),
        samples=max(1, args.samples),
        vulpi_dir=Path(args.vulpi_dir) if args.vulpi_dir else None,
        vulpi_bin=Path(args.vulpi_bin) if args.vulpi_bin else None,
        probe_only=args.probe_only,
        work_dir=Path(args.work_dir) if args.work_dir else None,
    )
    out_path = Path(args.output)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(json.dumps(report, indent=2, allow_nan=False) + "\n", encoding="utf-8")
    if args.md_out:
        md_path = Path(args.md_out)
        md_path.parent.mkdir(parents=True, exist_ok=True)
        md_path.write_text(render_mobile_platform_markdown(report), encoding="utf-8")
    print(f"Wrote mobile benchmark report ({args.platform}) to {out_path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
