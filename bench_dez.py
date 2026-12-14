#!/usr/bin/env python3
"""Sequential same-host real-app benchmark comparing Dez on Tauri v2 vs Vulpi.

Compares `vulpi-apps/dez` at pre-migration `baseline-tauri-v0.61.0` (`7e9f4a0a`,
`src-tauri/`) against `vulpi-apps/dez` at `main` (`src-vulpi/`, `vulpi build --profile release`)
on the exact same host:
  - Clean release dev workspace disk usage & breakdown (`clean_release_dev_workspace_bytes`)
  - Combined dev+release workspace disk usage & breakdown (`dev_and_release_workspace_bytes`)
  - Stripped binary size (`binary_size_bytes`) & Linux `.deb` bundle size (`bundle_size_bytes`)
  - Clean release build time (`clean_build_s`) & 1-line backend touch incremental rebuild (`incremental_rebuild_s`)
  - Live WebKitGTK process-tree PSS/RSS after 3s settle (`smaps_rollup`)
  - WebDriver cold startup-to-visible (`startup_to_visible_ms`) & E2E IPC RTT (`get_app_dir`)

Never fabricates numbers: unavailable toolchains, targets, or drivers are
recorded honestly as `"skipped"` with exact reasons.
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any

import bench
import run_head_to_head as h2h

REPO_DIR = Path(__file__).resolve().parent
SCHEMA_VERSION = bench.SCHEMA_VERSION
SIDECAR_SUBDIRS = ("binaries", "fonts", "libs", "builtin-apps")


def resolve_dez_dir(path: Path | None, env_var: str) -> Path | None:
    """Resolve a Dez repository directory from explicit arg or env var."""
    candidates: list[Path] = []
    if path is not None:
        candidates.append(path)
    env_val = os.environ.get(env_var, "").strip()
    if env_val:
        candidates.append(Path(env_val))
    for cand in candidates:
        resolved = cand.resolve()
        if (resolved / "package.json").is_file():
            return resolved
    return None


def measure_dez_disk_usage(
    repo_dir: Path,
    *,
    mode: str,
    cache_dirs: list[Path] | None = None,
) -> dict[str, Any]:
    """Measure real Dez dev workspace disk usage excluding `.git` and symlinks.

    Buckets are strictly disjoint and sum exactly to `total_bytes`:
      - `build_bytes` (`rust_target_bytes` for Tauri; `vulpi_build_bytes` for Vulpi incl. VTMP/VCACHE)
      - `node_modules_bytes`
      - `bundled_sidecars_and_resources_bytes` (`{src-tauri,src-vulpi}/{binaries,fonts,libs,builtin-apps}`)
      - `sources_and_dist_bytes` (remaining repo sources, icons, and Vite `dist/`)
    """
    if mode not in ("tauri", "vulpi"):
        raise ValueError(f"unsupported mode: {mode}")

    build_bytes = 0
    node_modules_bytes = 0
    sidecars_bytes = 0
    sources_bytes = 0

    backend_dir = "src-tauri" if mode == "tauri" else "src-vulpi"
    sidecar_set = set(SIDECAR_SUBDIRS)

    if repo_dir.exists() and not repo_dir.is_symlink():
        stack: list[tuple[Path, str]] = [(repo_dir, "sources")]
        while stack:
            cur, bucket = stack.pop()
            try:
                with os.scandir(cur) as it:
                    for entry in it:
                        if entry.name == ".git" or entry.is_symlink():
                            continue
                        epath = Path(entry.path)
                        if entry.is_dir(follow_symlinks=False):
                            next_bucket = bucket
                            if bucket == "sources":
                                rel_parts = epath.relative_to(repo_dir).parts
                                if rel_parts[0] == "node_modules":
                                    next_bucket = "node_modules"
                                elif mode == "tauri" and rel_parts[:2] == ("src-tauri", "target"):
                                    next_bucket = "build"
                                elif mode == "vulpi" and rel_parts[0] == "target":
                                    next_bucket = "build"
                                elif (
                                    len(rel_parts) >= 2
                                    and rel_parts[0] == backend_dir
                                    and rel_parts[1] in sidecar_set
                                ):
                                    next_bucket = "sidecars"
                            stack.append((epath, next_bucket))
                        elif entry.is_file(follow_symlinks=False):
                            sz = entry.stat(follow_symlinks=False).st_size
                            if bucket == "build":
                                build_bytes += sz
                            elif bucket == "node_modules":
                                node_modules_bytes += sz
                            elif bucket == "sidecars":
                                sidecars_bytes += sz
                            else:
                                sources_bytes += sz
            except OSError:
                continue

    for cdir in cache_dirs or []:
        build_bytes += h2h._dir_size_bytes(cdir)

    total_bytes = build_bytes + node_modules_bytes + sidecars_bytes + sources_bytes
    build_key = "rust_target_bytes" if mode == "tauri" else "vulpi_build_bytes"
    return {
        "total_bytes": total_bytes,
        "framework_overhead_bytes": total_bytes - sidecars_bytes,
        "breakdown": {
            build_key: build_bytes,
            "node_modules_bytes": node_modules_bytes,
            "bundled_sidecars_and_resources_bytes": sidecars_bytes,
            "sources_and_dist_bytes": sources_bytes,
        },
    }


def _find_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


def _wait_for_port(port: int, timeout_s: float = 30.0) -> bool:
    deadline = time.monotonic() + timeout_s
    while time.monotonic() < deadline:
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=0.5):
                return True
        except OSError:
            time.sleep(0.2)
    return False


def _webdriver_request(
    method: str,
    url: str,
    payload: dict[str, Any] | None = None,
    timeout: float = 60.0,
) -> dict[str, Any]:
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    headers = {"Content-Type": "application/json"} if data is not None else {}
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8", errors="replace")
            return json.loads(raw) if raw.strip() else {}
    except urllib.error.HTTPError as exc:
        body = exc.read().decode("utf-8", errors="replace")
        raise RuntimeError(f"WebDriver HTTP {exc.code} on {method} {url}: {body[:400]}") from exc
    except urllib.error.URLError as exc:
        raise RuntimeError(f"WebDriver connection error on {method} {url}: {exc}") from exc


def _resolve_webkit_webdriver(env: dict[str, str]) -> str | None:
    explicit = env.get("DEZ_E2E_NATIVE_DRIVER", "").strip()
    if explicit and Path(explicit).is_file():
        return explicit
    on_path = shutil.which("WebKitWebDriver")
    if on_path:
        return on_path
    default_usr = Path("/usr/bin/WebKitWebDriver")
    return str(default_usr) if default_usr.is_file() else None


def measure_dez_webdriver_ipc_and_startup(
    *,
    mode: str,
    binary: Path,
    repo_dir: Path,
    env: dict[str, str],
    warmup: int = 20,
    iterations: int = 200,
    startup_timeout_s: float = 60.0,
) -> dict[str, Any]:
    """Measure Dez WebDriver startup-to-visible and E2E `get_app_dir` IPC RTT."""
    if not binary.is_file():
        reason = f"binary not found at {binary}"
        return {
            "startup_to_visible_ms": None,
            "e2e_ipc_details": {"status": "skipped", "skip_reason": reason},
        }
    if not (env.get("DISPLAY") or env.get("WAYLAND_DISPLAY")):
        reason = "display unavailable (DISPLAY/WAYLAND_DISPLAY unset)"
        return {
            "startup_to_visible_ms": None,
            "e2e_ipc_details": {"status": "skipped", "skip_reason": reason},
        }

    wk_driver = _resolve_webkit_webdriver(env)
    if not wk_driver:
        reason = "missing WebDriver: WebKitWebDriver not found"
        return {
            "startup_to_visible_ms": None,
            "e2e_ipc_details": {"status": "skipped", "skip_reason": reason},
        }

    port = _find_free_port()
    driver_cmd: list[str]
    driver_env = env.copy()
    if mode == "tauri":
        tauri_driver = shutil.which("tauri-driver")
        if not tauri_driver:
            reason = "missing WebDriver proxy: tauri-driver not found"
            return {
                "startup_to_visible_ms": None,
                "e2e_ipc_details": {"status": "skipped", "skip_reason": reason},
            }
        native_port = _find_free_port()
        while native_port == port:
            native_port = _find_free_port()
        driver_cmd = [
            tauri_driver,
            "--port",
            str(port),
            "--native-port",
            str(native_port),
            "--native-driver",
            wk_driver,
        ]
        driver_env["TAURI_WEBVIEW_AUTOMATION"] = "true"
        caps: dict[str, Any] = {
            "capabilities": {"alwaysMatch": {"tauri:options": {"application": str(binary)}}}
        }
        visible_script = (
            "const cb = arguments[arguments.length - 1];"
            "const inv = window.__TAURI_INTERNALS__ && window.__TAURI_INTERNALS__.invoke;"
            "if (!inv) { cb(false); return; }"
            "inv('plugin:window|is_visible', { label: 'main' }).then(v => cb(v === true)).catch(() => cb(false));"
        )
        bench_script = (
            "const warmup = arguments[0];"
            "const iters = arguments[1];"
            "const cb = arguments[2];"
            "(async () => {"
            "  const inv = window.__TAURI_INTERNALS__ && window.__TAURI_INTERNALS__.invoke;"
            "  if (!inv) { cb({ ok: false, error: '__TAURI_INTERNALS__.invoke unavailable' }); return; }"
            "  for (let i = 0; i < warmup; i++) { await inv('get_app_dir', { root: 'app' }); }"
            "  const samplesUs = [];"
            "  const tAll0 = performance.now();"
            "  for (let i = 0; i < iters; i++) {"
            "    const t0 = performance.now();"
            "    await inv('get_app_dir', { root: 'app' });"
            "    samplesUs.push((performance.now() - t0) * 1000.0);"
            "  }"
            "  const elapsedMs = performance.now() - tAll0;"
            "  cb({ ok: true, samplesUs, elapsedMs });"
            "})().catch(err => cb({ ok: false, error: String(err) }));"
        )
    elif mode == "vulpi":
        driver_cmd = [wk_driver, f"--port={port}"]
        driver_env["VULPI_WEBVIEW_AUTOMATION"] = "1"
        caps = {
            "capabilities": {"alwaysMatch": {"webkitgtk:browserOptions": {"binary": str(binary)}}}
        }
        visible_script = (
            "const cb = arguments[arguments.length - 1];"
            "const inv = window.__vulpi__ && window.__vulpi__.invoke;"
            "if (!inv) { cb(false); return; }"
            "inv('is_window_visible').then(v => cb(v === true || v === 'true')).catch(() => cb(false));"
        )
        bench_script = (
            "const warmup = arguments[0];"
            "const iters = arguments[1];"
            "const cb = arguments[2];"
            "(async () => {"
            "  const inv = window.__vulpi__ && window.__vulpi__.invoke;"
            "  if (!inv) { cb({ ok: false, error: '__vulpi__.invoke unavailable' }); return; }"
            "  for (let i = 0; i < warmup; i++) { await inv('get_app_dir', { root: 'app' }); }"
            "  const samplesUs = [];"
            "  const tAll0 = performance.now();"
            "  for (let i = 0; i < iters; i++) {"
            "    const t0 = performance.now();"
            "    await inv('get_app_dir', { root: 'app' });"
            "    samplesUs.push((performance.now() - t0) * 1000.0);"
            "  }"
            "  const elapsedMs = performance.now() - tAll0;"
            "  cb({ ok: true, samplesUs, elapsedMs });"
            "})().catch(err => cb({ ok: false, error: String(err) }));"
        )
    else:
        raise ValueError(f"unsupported mode: {mode}")

    with tempfile.TemporaryDirectory(prefix=f"dez-wd-{mode}-") as wd_home_str:
        wd_home = Path(wd_home_str)
        (wd_home / ".config").mkdir(parents=True, exist_ok=True)
        (wd_home / ".cache").mkdir(parents=True, exist_ok=True)
        driver_env["HOME"] = str(wd_home)
        driver_env["XDG_CONFIG_HOME"] = str(wd_home / ".config")
        driver_env["XDG_CACHE_HOME"] = str(wd_home / ".cache")

        proc = subprocess.Popen(
            driver_cmd,
            cwd=str(repo_dir),
            env=driver_env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            start_new_session=True,
        )
        session_id: str | None = None
        base_url = f"http://127.0.0.1:{port}"
        try:
            if not _wait_for_port(port, timeout_s=20.0):
                rc = proc.poll()
                err_tail = ""
                if proc.stderr:
                    proc.terminate()
                    try:
                        _, err_b = proc.communicate(timeout=2)
                        err_tail = err_b.decode("utf-8", errors="replace").strip()[-300:]
                    except subprocess.TimeoutExpired:
                        pass
                reason = f"WebDriver failed to listen on port {port} (rc={rc}): {err_tail}".strip()
                return {
                    "startup_to_visible_ms": None,
                    "e2e_ipc_details": {"status": "skipped", "skip_reason": reason},
                }

            t_launch0 = time.perf_counter()
            sess_res = _webdriver_request("POST", f"{base_url}/session", caps, timeout=45.0)
            val = sess_res.get("value") or {}
            session_id = val.get("sessionId") or sess_res.get("sessionId")
            if not session_id:
                raise RuntimeError(f"WebDriver sessionId missing in response: {sess_res}")

            _webdriver_request(
                "POST",
                f"{base_url}/session/{session_id}/timeouts",
                {"script": 60000, "pageLoad": 60000},
                timeout=15.0,
            )

            deadline = time.monotonic() + startup_timeout_s
            visible = False
            while time.monotonic() < deadline:
                try:
                    vis_res = _webdriver_request(
                        "POST",
                        f"{base_url}/session/{session_id}/execute/async",
                        {"script": visible_script, "args": []},
                        timeout=15.0,
                    )
                    if vis_res.get("value") is True:
                        visible = True
                        break
                except RuntimeError:
                    pass
                time.sleep(0.05)

            if not visible:
                raise RuntimeError(f"Dez window did not become visible within {startup_timeout_s}s")

            startup_to_visible_ms = round((time.perf_counter() - t_launch0) * 1000.0, 3)

            ipc_res = _webdriver_request(
                "POST",
                f"{base_url}/session/{session_id}/execute/async",
                {"script": bench_script, "args": [warmup, iterations]},
                timeout=90.0,
            )
            payload = ipc_res.get("value") or {}
            if not isinstance(payload, dict) or not payload.get("ok"):
                err_msg = payload.get("error") if isinstance(payload, dict) else str(payload)
                raise RuntimeError(f"Dez IPC script failed: {err_msg}")

            samples_us = [float(x) for x in payload.get("samplesUs", [])]
            elapsed_ms = float(payload.get("elapsedMs") or 0.0)
            e2e_details = h2h.summarize_ipc_samples(
                samples_us,
                iterations=iterations,
                elapsed_ms=elapsed_ms,
                unit="us_per_webdriver_invoke",
                extra={"warmup": warmup, "command": "get_app_dir"},
            )
            return {
                "startup_to_visible_ms": startup_to_visible_ms,
                "e2e_ipc_details": e2e_details,
            }
        except Exception as exc:
            return {
                "startup_to_visible_ms": None,
                "e2e_ipc_details": {"status": "skipped", "skip_reason": str(exc)[:400]},
            }
        finally:
            if session_id:
                try:
                    _webdriver_request("DELETE", f"{base_url}/session/{session_id}", timeout=5.0)
                except Exception:
                    pass
            if proc.poll() is None:
                try:
                    os.killpg(proc.pid, signal.SIGTERM)
                    proc.wait(timeout=3)
                except Exception:
                    try:
                        os.killpg(proc.pid, signal.SIGKILL)
                        proc.wait(timeout=3)
                    except Exception:
                        pass
            for pipe in (proc.stdout, proc.stderr):
                if pipe:
                    pipe.close()


def _skipped_dez_entry(
    *,
    target_id: str,
    name: str,
    framework: str,
    ref: str | None,
    commit: str | None,
    reason: str,
) -> dict[str, Any]:
    return {
        "id": target_id,
        "name": name,
        "framework": framework,
        "ref": ref,
        "commit": commit,
        "status": "skipped",
        "skip_reason": reason,
        "clean_build_s": None,
        "incremental_rebuild_s": None,
        "debug_build_s": None,
        "raw_binary_size_bytes": None,
        "binary_size_bytes": None,
        "bundle_format": None,
        "bundle_size_bytes": None,
        "bundle_skip_reason": None,
        "clean_release_dev_workspace_bytes": None,
        "clean_release_breakdown": None,
        "dev_and_release_workspace_bytes": None,
        "dev_and_release_breakdown": None,
        "startup_to_visible_ms": None,
        "live_webview_tree_pss_kib": None,
        "live_webview_tree_rss_kib": None,
        "process_count": None,
        "processes": [],
        "e2e_ipc_rtt_p50_us": None,
        "e2e_ipc_rtt_p95_us": None,
        "e2e_ipc_ops_per_sec": None,
        "e2e_ipc_details": {"status": "skipped", "skip_reason": reason},
    }


def _find_deb_file(directory: Path) -> Path | None:
    if not directory.exists():
        return None
    matches = sorted(directory.rglob("*.deb"))
    return matches[0] if matches else None


def _stripped_copy_size(binary: Path, tmp_copy: Path) -> int:
    raw_size = binary.stat().st_size
    strip_bin = shutil.which("strip")
    if not strip_bin:
        return raw_size
    shutil.copy2(binary, tmp_copy)
    res = h2h._run_cmd([strip_bin, "--strip-all", str(tmp_copy)], timeout=60)
    if res.returncode == 0 and tmp_copy.is_file():
        return tmp_copy.stat().st_size
    return raw_size


def _measure_dez_gui_tree(
    binary: Path,
    *,
    env: dict[str, str],
    rss_runs: int,
    settle_ms: int,
    label: str,
) -> dict[str, Any]:
    with tempfile.TemporaryDirectory(prefix=f"dez-gui-{label}-") as home_str:
        gui_home = Path(home_str)
        (gui_home / ".config").mkdir(parents=True, exist_ok=True)
        (gui_home / ".cache").mkdir(parents=True, exist_ok=True)
        gui_env = env.copy()
        gui_env["HOME"] = str(gui_home)
        gui_env["XDG_CONFIG_HOME"] = str(gui_home / ".config")
        gui_env["XDG_CACHE_HOME"] = str(gui_home / ".cache")
        return h2h.measure_settled_gui_tree(
            str(binary), [], runs=rss_runs, settle_ms=settle_ms, env=gui_env
        )


def _prep_dez_frontend_and_sidecars(repo_dir: Path, env: dict[str, str]) -> str | None:
    """Install node_modules and fetch pinned bundled binaries/libs outside build timers."""
    if not shutil.which("node") or not shutil.which("npm"):
        return "missing toolchain(s): node/npm"

    fetch_script = repo_dir / "scripts" / "fetch-programs.js"
    if fetch_script.is_file():
        fetch_res = h2h._run_cmd(
            ["node", str(fetch_script), "--target", "x86_64-unknown-linux-gnu"],
            cwd=repo_dir,
            env=env,
            timeout=600,
        )
        if fetch_res.returncode != 0:
            return f"fetch-programs.js failed: {h2h._format_cmd_error(fetch_res)}"

    npm_res = h2h._run_cmd(
        ["npm", "ci", "--min-release-age=0"],
        cwd=repo_dir,
        env=env,
        timeout=600,
    )
    if npm_res.returncode != 0:
        return f"npm ci failed: {h2h._format_cmd_error(npm_res)}"
    return None


def _bench_dez_tauri(
    *,
    tauri_dir: Path | None,
    tmp_dir: Path,
    env: dict[str, str],
    rss_runs: int,
    settle_ms: int,
    ipc_warmup: int,
    ipc_iters: int,
    skip_bundle: bool,
) -> dict[str, Any]:
    target_id = "dez-tauri"
    name = "Dez (Tauri v2 baseline)"
    ref = h2h._git_describe(tauri_dir)
    commit = h2h._git_short_rev(tauri_dir)

    if tauri_dir is None or not (tauri_dir / "src-tauri" / "Cargo.toml").is_file():
        return _skipped_dez_entry(
            target_id=target_id, name=name, framework="tauri", ref=ref, commit=commit,
            reason="Dez Tauri checkout not found (set --tauri-dir or DEZ_TAURI_DIR)",
        )
    if not shutil.which("cargo") or not shutil.which("rustc"):
        return _skipped_dez_entry(
            target_id=target_id, name=name, framework="tauri", ref=ref, commit=commit,
            reason="missing toolchain(s): cargo/rustc",
        )

    prep_err = _prep_dez_frontend_and_sidecars(tauri_dir, env)
    if prep_err:
        return _skipped_dez_entry(
            target_id=target_id, name=name, framework="tauri", ref=ref, commit=commit,
            reason=prep_err,
        )

    src_tauri = tauri_dir / "src-tauri"
    fetch_res = h2h._run_cmd(["cargo", "fetch"], cwd=src_tauri, env=env, timeout=600)
    if fetch_res.returncode != 0:
        return _skipped_dez_entry(
            target_id=target_id, name=name, framework="tauri", ref=ref, commit=commit,
            reason=f"cargo fetch failed: {h2h._format_cmd_error(fetch_res)}",
        )
    h2h._run_cmd(["cargo", "clean"], cwd=src_tauri, env=env, timeout=180)
    if (tauri_dir / "dist").exists():
        shutil.rmtree(tauri_dir / "dist")

    clean_s, rel_res = h2h._timed_cmd(
        ["npx", "tauri", "build", "--no-bundle"], cwd=tauri_dir, env=env, timeout=1800
    )
    release_bin = src_tauri / "target" / "release" / "dez"
    if rel_res.returncode != 0 or not release_bin.is_file():
        return _skipped_dez_entry(
            target_id=target_id, name=name, framework="tauri", ref=ref, commit=commit,
            reason=f"npx tauri build --no-bundle failed: {h2h._format_cmd_error(rel_res)}",
        )
    clean_build_s = round(clean_s, 3)

    clean_disk = measure_dez_disk_usage(tauri_dir, mode="tauri")
    raw_bin_size = release_bin.stat().st_size
    stripped_bin_size = _stripped_copy_size(release_bin, tmp_dir / "dez-tauri-stripped")

    main_rs = src_tauri / "src" / "main.rs"
    with h2h._touched_comment(main_rs, "// bench incremental rebuild touch"):
        inc_s, inc_res = h2h._timed_cmd(
            ["npx", "tauri", "build", "--no-bundle"], cwd=tauri_dir, env=env, timeout=900
        )
        if inc_res.returncode != 0:
            raise RuntimeError(f"dez tauri incremental rebuild failed: {h2h._format_cmd_error(inc_res)}")
        incremental_rebuild_s = round(inc_s, 3)

    dbg_s, dbg_res = h2h._timed_cmd(
        ["npx", "tauri", "build", "--debug", "--no-bundle"], cwd=tauri_dir, env=env, timeout=1800
    )
    if dbg_res.returncode != 0:
        raise RuntimeError(f"dez tauri debug build failed: {h2h._format_cmd_error(dbg_res)}")
    debug_build_s = round(dbg_s, 3)

    combined_disk = measure_dez_disk_usage(tauri_dir, mode="tauri")

    mem = _measure_dez_gui_tree(
        release_bin, env=env, rss_runs=rss_runs, settle_ms=settle_ms, label="tauri"
    )
    wd = measure_dez_webdriver_ipc_and_startup(
        mode="tauri",
        binary=release_bin,
        repo_dir=tauri_dir,
        env=env,
        warmup=ipc_warmup,
        iterations=ipc_iters,
    )

    bundle_size: int | None = None
    bundle_format: str | None = None
    bundle_skip_reason: str | None = None
    if not skip_bundle:
        bun_res = h2h._run_cmd(
            ["npx", "tauri", "build", "--bundles", "deb"], cwd=tauri_dir, env=env, timeout=900
        )
        deb = _find_deb_file(src_tauri / "target" / "release" / "bundle" / "deb")
        if bun_res.returncode == 0 and deb is not None:
            bundle_format = "deb"
            bundle_size = deb.stat().st_size
        else:
            bundle_skip_reason = (
                h2h._format_cmd_error(bun_res, limit=300) or "tauri deb bundle not produced"
            )

    e2e_details = wd["e2e_ipc_details"]
    return {
        "id": target_id,
        "name": name,
        "framework": "tauri",
        "ref": ref,
        "commit": commit,
        "status": "ok" if mem.get("status") == "ok" else mem.get("status", "error"),
        "skip_reason": None if mem.get("status") == "ok" else mem.get("reason"),
        "clean_build_s": clean_build_s,
        "incremental_rebuild_s": incremental_rebuild_s,
        "debug_build_s": debug_build_s,
        "raw_binary_size_bytes": raw_bin_size,
        "binary_size_bytes": stripped_bin_size,
        "bundle_format": bundle_format,
        "bundle_size_bytes": bundle_size,
        "bundle_skip_reason": bundle_skip_reason,
        "clean_release_dev_workspace_bytes": clean_disk["total_bytes"],
        "clean_release_breakdown": clean_disk["breakdown"],
        "dev_and_release_workspace_bytes": combined_disk["total_bytes"],
        "dev_and_release_breakdown": combined_disk["breakdown"],
        "startup_to_visible_ms": wd["startup_to_visible_ms"],
        "live_webview_tree_pss_kib": mem.get("live_webview_tree_pss_kib"),
        "live_webview_tree_rss_kib": mem.get("live_webview_tree_rss_kib"),
        "process_count": mem.get("process_count"),
        "processes": mem.get("processes", []),
        "process_tree_details": mem,
        "e2e_ipc_rtt_p50_us": e2e_details.get("p50_us"),
        "e2e_ipc_rtt_p95_us": e2e_details.get("p95_us"),
        "e2e_ipc_ops_per_sec": e2e_details.get("ops_per_sec"),
        "e2e_ipc_details": e2e_details,
    }


def _bench_dez_vulpi(
    *,
    vulpi_dez_dir: Path | None,
    vulpi_dir: Path | None,
    tmp_dir: Path,
    env: dict[str, str],
    rss_runs: int,
    settle_ms: int,
    ipc_warmup: int,
    ipc_iters: int,
    skip_bundle: bool,
) -> dict[str, Any]:
    target_id = "dez-vulpi"
    name = "Dez (Vulpi)"
    ref = h2h._git_describe(vulpi_dez_dir)
    commit = h2h._git_short_rev(vulpi_dez_dir)

    if vulpi_dez_dir is None or not (vulpi_dez_dir / "src-vulpi" / "main.v").is_file():
        return _skipped_dez_entry(
            target_id=target_id, name=name, framework="vulpi", ref=ref, commit=commit,
            reason="Dez Vulpi checkout not found (set --vulpi-dez-dir or DEZ_VULPI_DIR)",
        )
    if not shutil.which("v"):
        return _skipped_dez_entry(
            target_id=target_id, name=name, framework="vulpi", ref=ref, commit=commit,
            reason="missing toolchain: v",
        )
    if vulpi_dir is None:
        return _skipped_dez_entry(
            target_id=target_id, name=name, framework="vulpi", ref=ref, commit=commit,
            reason="vulpi checkout not found (set --vulpi-dir or VULPI_DIR)",
        )

    prep_err = _prep_dez_frontend_and_sidecars(vulpi_dez_dir, env)
    if prep_err:
        return _skipped_dez_entry(
            target_id=target_id, name=name, framework="vulpi", ref=ref, commit=commit,
            reason=prep_err,
        )

    vmodules_dir = tmp_dir / "dez-vmodules"
    vmodules_dir.mkdir(parents=True, exist_ok=True)
    v_link = vmodules_dir / "vulpi"
    if v_link.is_symlink() or v_link.exists():
        v_link.unlink()
    v_link.symlink_to(vulpi_dir)

    vtmp_dir = tmp_dir / "dez-vtmp"
    vcache_dir = tmp_dir / "dez-vcache"
    vtmp_dir.mkdir(parents=True, exist_ok=True)
    vcache_dir.mkdir(parents=True, exist_ok=True)

    for stale in ("target", "dist", ".vulpi"):
        sp = vulpi_dez_dir / stale
        if sp.exists():
            shutil.rmtree(sp)

    build_env = env.copy()
    build_env["VMODULES"] = str(vmodules_dir)
    build_env["VTMP"] = str(vtmp_dir)
    build_env["VCACHE"] = str(vcache_dir)

    clean_s, rel_res = h2h._timed_cmd(
        ["npx", "vulpi", "build", "--profile", "release"],
        cwd=vulpi_dez_dir,
        env=build_env,
        timeout=900,
    )
    release_bin = vulpi_dez_dir / "target" / "release" / "dez"
    if rel_res.returncode != 0 or not release_bin.is_file():
        return _skipped_dez_entry(
            target_id=target_id, name=name, framework="vulpi", ref=ref, commit=commit,
            reason=f"npx vulpi build --profile release failed: {h2h._format_cmd_error(rel_res)}",
        )
    clean_build_s = round(clean_s, 3)

    clean_disk = measure_dez_disk_usage(
        vulpi_dez_dir, mode="vulpi", cache_dirs=[vtmp_dir, vcache_dir]
    )
    bin_size = release_bin.stat().st_size

    main_v = vulpi_dez_dir / "src-vulpi" / "main.v"
    with h2h._touched_comment(main_v, "// bench incremental rebuild touch"):
        inc_s, inc_res = h2h._timed_cmd(
            ["npx", "vulpi", "build", "--profile", "release"],
            cwd=vulpi_dez_dir,
            env=build_env,
            timeout=900,
        )
        if inc_res.returncode != 0:
            raise RuntimeError(f"dez vulpi incremental rebuild failed: {h2h._format_cmd_error(inc_res)}")
        incremental_rebuild_s = round(inc_s, 3)

    dbg_s, dbg_res = h2h._timed_cmd(
        ["npx", "vulpi", "build", "--profile", "dev"],
        cwd=vulpi_dez_dir,
        env=build_env,
        timeout=900,
    )
    if dbg_res.returncode != 0:
        raise RuntimeError(f"dez vulpi dev build failed: {h2h._format_cmd_error(dbg_res)}")
    debug_build_s = round(dbg_s, 3)

    combined_disk = measure_dez_disk_usage(
        vulpi_dez_dir, mode="vulpi", cache_dirs=[vtmp_dir, vcache_dir]
    )

    mem = _measure_dez_gui_tree(
        release_bin, env=env, rss_runs=rss_runs, settle_ms=settle_ms, label="vulpi"
    )
    wd = measure_dez_webdriver_ipc_and_startup(
        mode="vulpi",
        binary=release_bin,
        repo_dir=vulpi_dez_dir,
        env=env,
        warmup=ipc_warmup,
        iterations=ipc_iters,
    )

    bundle_size: int | None = None
    bundle_format: str | None = None
    bundle_skip_reason: str | None = None
    if not skip_bundle:
        bun_res = h2h._run_cmd(
            ["npx", "vulpi", "bundle", "--format", "deb"],
            cwd=vulpi_dez_dir,
            env=build_env,
            timeout=900,
        )
        deb = _find_deb_file(vulpi_dez_dir / "target" / "package")
        if bun_res.returncode == 0 and deb is not None:
            bundle_format = "deb"
            bundle_size = deb.stat().st_size
        else:
            bundle_skip_reason = (
                h2h._format_cmd_error(bun_res, limit=300) or "vulpi deb bundle not produced"
            )

    e2e_details = wd["e2e_ipc_details"]
    return {
        "id": target_id,
        "name": name,
        "framework": "vulpi",
        "ref": ref,
        "commit": commit,
        "status": "ok" if mem.get("status") == "ok" else mem.get("status", "error"),
        "skip_reason": None if mem.get("status") == "ok" else mem.get("reason"),
        "clean_build_s": clean_build_s,
        "incremental_rebuild_s": incremental_rebuild_s,
        "debug_build_s": debug_build_s,
        "raw_binary_size_bytes": bin_size,
        "binary_size_bytes": bin_size,
        "bundle_format": bundle_format,
        "bundle_size_bytes": bundle_size,
        "bundle_skip_reason": bundle_skip_reason,
        "clean_release_dev_workspace_bytes": clean_disk["total_bytes"],
        "clean_release_breakdown": clean_disk["breakdown"],
        "dev_and_release_workspace_bytes": combined_disk["total_bytes"],
        "dev_and_release_breakdown": combined_disk["breakdown"],
        "startup_to_visible_ms": wd["startup_to_visible_ms"],
        "live_webview_tree_pss_kib": mem.get("live_webview_tree_pss_kib"),
        "live_webview_tree_rss_kib": mem.get("live_webview_tree_rss_kib"),
        "process_count": mem.get("process_count"),
        "processes": mem.get("processes", []),
        "process_tree_details": mem,
        "e2e_ipc_rtt_p50_us": e2e_details.get("p50_us"),
        "e2e_ipc_rtt_p95_us": e2e_details.get("p95_us"),
        "e2e_ipc_ops_per_sec": e2e_details.get("ops_per_sec"),
        "e2e_ipc_details": e2e_details,
    }


def run_dez_comparison(
    *,
    tauri_dir: Path | None = None,
    vulpi_dez_dir: Path | None = None,
    vulpi_dir: Path | None = None,
    rss_runs: int = 3,
    settle_ms: int = 3000,
    ipc_warmup: int = 20,
    ipc_iters: int = 200,
    skip_bundle: bool = False,
) -> dict[str, Any]:
    """Run sequential same-host Dez comparison (Tauri baseline vs Vulpi)."""
    resolved_tauri = resolve_dez_dir(tauri_dir, "DEZ_TAURI_DIR")
    resolved_vulpi_dez = resolve_dez_dir(vulpi_dez_dir, "DEZ_VULPI_DIR")
    resolved_vulpi = h2h.resolve_vulpi_dir(vulpi_dir)

    environment = bench.collect_environment(
        sample_sizes={
            "gui_rss_runs": rss_runs,
            "gui_settle_ms": settle_ms,
            "ipc_warmup": ipc_warmup,
            "ipc_iterations": ipc_iters,
        }
    )
    environment["versions"] = {
        "v": bench._probe_cmd_version(["v", "version"]),
        "vulpi": h2h._git_describe(resolved_vulpi),
        "vulpi_commit": h2h._git_short_rev(resolved_vulpi),
        "dez_tauri_ref": h2h._git_describe(resolved_tauri),
        "dez_tauri_commit": h2h._git_short_rev(resolved_tauri),
        "dez_vulpi_ref": h2h._git_describe(resolved_vulpi_dez),
        "dez_vulpi_commit": h2h._git_short_rev(resolved_vulpi_dez),
        "rustc": bench._probe_cmd_version(["rustc", "--version"]),
        "cargo": bench._probe_cmd_version(["cargo", "--version"]),
        "node": bench._probe_cmd_version(["node", "--version"]),
        "npm": bench._probe_cmd_version(["npm", "--version"]),
        "tauri_driver": bench._probe_cmd_version(["tauri-driver", "--version"]),
        "webkit_webdriver": bench._probe_cmd_version(["WebKitWebDriver", "--version"]),
    }
    environment["github_actions"] = h2h.collect_github_actions_metadata()

    targets: list[dict[str, Any]] = []
    with h2h.ensure_display() as disp_env, tempfile.TemporaryDirectory(prefix="vulpi-dez-") as tmp_str:
        tmp_dir = Path(tmp_str)
        environment["display"] = bench.detect_display(disp_env)

        targets.append(
            _bench_dez_tauri(
                tauri_dir=resolved_tauri,
                tmp_dir=tmp_dir,
                env=disp_env,
                rss_runs=rss_runs,
                settle_ms=settle_ms,
                ipc_warmup=ipc_warmup,
                ipc_iters=ipc_iters,
                skip_bundle=skip_bundle,
            )
        )
        targets.append(
            _bench_dez_vulpi(
                vulpi_dez_dir=resolved_vulpi_dez,
                vulpi_dir=resolved_vulpi,
                tmp_dir=tmp_dir,
                env=disp_env,
                rss_runs=rss_runs,
                settle_ms=settle_ms,
                ipc_warmup=ipc_warmup,
                ipc_iters=ipc_iters,
                skip_bundle=skip_bundle,
            )
        )

    return {
        "schema_version": SCHEMA_VERSION,
        "generated_at": environment["timestamp_utc"],
        "environment": environment,
        "targets": targets,
        "methodology_notes": [
            "Both Dez targets (`baseline-tauri-v0.61.0` `src-tauri/` vs `main` `src-vulpi/`) were built and measured sequentially on the exact same host.",
            "Clean release build times exclude prior `npm ci`, `fetch-programs.js`, and `cargo fetch` network downloads; CI builds V in production mode (`v -prod self`) before timing `npx vulpi build --profile release`, and incremental rebuilds touch a single comment line in `src-tauri/src/main.rs` or `src-vulpi/main.v`.",
            "Clean-release workspace disk usage (`clean_release_dev_workspace_bytes`) is measured immediately after the release build (`npx tauri build --no-bundle` vs `npx vulpi build --profile release`); combined dev+release disk usage (`dev_and_release_workspace_bytes`) is measured after also running the debug/dev build (`npx tauri build --debug --no-bundle` vs `npx vulpi build --profile dev`).",
            "All disk breakdowns exclude `.git` and symlinks and report shared bundled sidecars/fonts/libs separately from `rust_target_bytes` (`src-tauri/target/`) and `vulpi_build_bytes` (`target/` + isolated `VTMP`/`VCACHE`).",
            "Live GUI memory uses `/proc/<pid>/smaps_rollup` PSS/RSS across the full descendant process tree after settling 3 seconds under Xvfb with isolated temp `HOME`.",
            "Dez WebDriver startup (`startup_to_visible_ms`) and E2E IPC RTT (`get_app_dir`, 20 warmup + 200 timed calls) use `tauri-driver` + `WebKitWebDriver` on Tauri and `WebKitWebDriver` + `VULPI_WEBVIEW_AUTOMATION=1` on Vulpi; unavailable or incompatible drivers are marked `skipped`.",
        ],
    }


def _fmt_gib_or_mib(num_bytes: int | None) -> str:
    if num_bytes is None:
        return "n/a"
    if num_bytes >= 1024 * 1024 * 1024:
        return f"{num_bytes / (1024 ** 3):.2f} GiB ({num_bytes:,} B)"
    return f"{num_bytes / (1024 ** 2):.2f} MiB ({num_bytes:,} B)"


def render_dez_comparison_markdown(report: dict[str, Any]) -> str:
    """Render Markdown comparison tables from results/dez_comparison.json."""
    env = report.get("environment", {})
    vers = env.get("versions", {})
    gha = env.get("github_actions") or {}
    lines = [
        "# Dez Real-App Comparison (`Vulpi` vs `Tauri v2`)",
        "",
        f"- **Schema version:** `{report.get('schema_version', SCHEMA_VERSION)}`",
        f"- **Generated (UTC):** `{report.get('generated_at', 'unknown')}`",
        f"- **OS / Kernel:** `{env.get('os', '')} {env.get('os_release', '')}` (`{env.get('arch', '')}`)",
        f"- **CPU / RAM:** `{env.get('cpu_model') or 'unknown'}` ({env.get('cpu_count')} cores) · `{env.get('ram_total_mib')} MiB`",
    ]
    if gha.get("run_url"):
        lines.append(f"- **GitHub Actions Run:** {gha['run_url']}")
    lines.extend(
        [
            f"- **Revisions:** Tauri baseline `{vers.get('dez_tauri_ref') or 'n/a'}` (`{vers.get('dez_tauri_commit') or 'n/a'}`) · Vulpi `main` `{vers.get('dez_vulpi_ref') or 'n/a'}` (`{vers.get('dez_vulpi_commit') or 'n/a'}`) · Vulpi `{vers.get('vulpi') or 'n/a'}`",
            "",
            "| Target | Status | Clean Release (s) | Incr Rebuild (s) | Stripped Binary | `.deb` Bundle | Clean Release Workspace | Dev+Release Workspace | Live Tree PSS (3s) | Procs | Startup Visible (ms) | E2E IPC p50 / p95 (µs) | E2E IPC ops/s |",
            "|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|",
        ]
    )
    for t in report.get("targets", []):
        clean_s = f"{t['clean_build_s']:.2f}" if t.get("clean_build_s") is not None else "n/a"
        inc_s = f"{t['incremental_rebuild_s']:.2f}" if t.get("incremental_rebuild_s") is not None else "n/a"
        startup_s = f"{t['startup_to_visible_ms']:.1f}" if t.get("startup_to_visible_ms") is not None else "n/a"
        p50 = t.get("e2e_ipc_rtt_p50_us")
        p95 = t.get("e2e_ipc_rtt_p95_us")
        ipc_str = f"{p50:.1f} / {p95:.1f}" if p50 is not None and p95 is not None else "n/a"
        ops_str = f"{t['e2e_ipc_ops_per_sec']:,.1f}" if t.get("e2e_ipc_ops_per_sec") is not None else "n/a"
        procs = str(t["process_count"]) if t.get("process_count") is not None else "n/a"
        lines.append(
            f"| `{t['name']}` | `{t['status']}` | {clean_s} | {inc_s} | "
            f"{_fmt_gib_or_mib(t.get('binary_size_bytes'))} | "
            f"{_fmt_gib_or_mib(t.get('bundle_size_bytes'))} | "
            f"{_fmt_gib_or_mib(t.get('clean_release_dev_workspace_bytes'))} | "
            f"{_fmt_gib_or_mib(t.get('dev_and_release_workspace_bytes'))} | "
            f"{h2h._fmt_kib_as_mib(t.get('live_webview_tree_pss_kib'))} | {procs} | "
            f"{startup_s} | {ipc_str} | {ops_str} |"
        )

    lines.extend(
        [
            "",
            "## Dez Disk Usage Breakdown (Clean Release vs Combined Dev+Release)",
            "",
            "| Target | Mode | Total Workspace | Backend Target / Build Cache | `node_modules` | Shared Sidecars & Fonts | Sources & `dist/` |",
            "|---|---|---:|---:|---:|---:|---:|",
        ]
    )
    for t in report.get("targets", []):
        for mode_label, total_k, bd_k in (
            ("Clean Release", "clean_release_dev_workspace_bytes", "clean_release_breakdown"),
            ("Dev + Release", "dev_and_release_workspace_bytes", "dev_and_release_breakdown"),
        ):
            bd = t.get(bd_k) or {}
            build_bytes = bd.get("rust_target_bytes")
            if build_bytes is None:
                build_bytes = bd.get("vulpi_build_bytes")
            lines.append(
                f"| `{t['name']}` | {mode_label} | {_fmt_gib_or_mib(t.get(total_k))} | "
                f"{_fmt_gib_or_mib(build_bytes)} | "
                f"{_fmt_gib_or_mib(bd.get('node_modules_bytes'))} | "
                f"{_fmt_gib_or_mib(bd.get('bundled_sidecars_and_resources_bytes'))} | "
                f"{_fmt_gib_or_mib(bd.get('sources_and_dist_bytes'))} |"
            )

    skips = [
        t for t in report.get("targets", [])
        if t.get("status") != "ok" or (t.get("e2e_ipc_details") or {}).get("status") not in (None, "ok")
    ]
    if skips:
        lines.extend(["", "## Skipped / Notes", ""])
        for t in skips:
            if t.get("status") != "ok":
                lines.append(f"- **`{t['id']}` (`{t['status']}`):** {t.get('skip_reason')}")
            e2e = t.get("e2e_ipc_details") or {}
            if e2e.get("status") not in (None, "ok"):
                lines.append(f"- **`{t['id']}` E2E IPC (`{e2e.get('status')}`):** {e2e.get('skip_reason')}")

    lines.extend(["", "## Methodology Notes", ""])
    for note in report.get("methodology_notes", []):
        lines.append(f"- {note}")
    return "\n".join(lines) + "\n"


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--tauri-dir", default=None, help="Path to Dez checkout at baseline-tauri-v0.61.0")
    ap.add_argument("--vulpi-dez-dir", default=None, help="Path to Dez checkout at main (src-vulpi/)")
    ap.add_argument("--vulpi-dir", default=None, help="Path to vulpi framework checkout")
    ap.add_argument("--rss-runs", type=int, default=3, help="Settled GUI process-tree runs")
    ap.add_argument("--settle-ms", type=int, default=3000, help="GUI settle window in ms")
    ap.add_argument("--ipc-warmup", type=int, default=20, help="WebDriver IPC warmup iterations")
    ap.add_argument("--ipc-iters", type=int, default=200, help="WebDriver IPC timed iterations")
    ap.add_argument("--skip-bundle", action="store_true", help="Skip .deb bundle size measurement")
    ap.add_argument("--json-out", default=str(REPO_DIR / "results" / "dez_comparison.json"))
    ap.add_argument("--md-out", default=str(REPO_DIR / "results" / "dez_comparison.md"))
    args = ap.parse_args(argv)

    report = run_dez_comparison(
        tauri_dir=Path(args.tauri_dir) if args.tauri_dir else None,
        vulpi_dez_dir=Path(args.vulpi_dez_dir) if args.vulpi_dez_dir else None,
        vulpi_dir=Path(args.vulpi_dir) if args.vulpi_dir else None,
        rss_runs=args.rss_runs,
        settle_ms=args.settle_ms,
        ipc_warmup=args.ipc_warmup,
        ipc_iters=args.ipc_iters,
        skip_bundle=args.skip_bundle,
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
        md_p.write_text(render_dez_comparison_markdown(report), encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
