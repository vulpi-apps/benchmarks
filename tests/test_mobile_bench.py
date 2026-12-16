#!/usr/bin/env python3
"""Unit and schema tests for mobile benchmarks, disk hygiene, and merging."""

from __future__ import annotations

import json
import re
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

REPO_DIR = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO_DIR))
sys.path.insert(0, str(REPO_DIR / "scripts"))

import merge_mobile_results as mmr  # noqa: E402
import run_mobile_benchmarks as rmb  # noqa: E402


class MobileAppsContractTests(unittest.TestCase):
    def test_all_five_mobile_app_directories_and_manifests_exist(self):
        expected = {
            "vulpi": ["v.mod", "vulpi.config.json", "main.v"],
            "tauri": ["Cargo.toml", "build.rs", "tauri.conf.json", "src/lib.rs", "dist/index.html", "icons/icon.png"],
            "capacitor": ["package.json", "capacitor.config.json", "www/index.html"],
            "react-native": ["package.json", "app.json", "index.js", "App.js"],
            "flutter": ["pubspec.yaml", "lib/main.dart"],
        }
        for fid, rels in expected.items():
            base = REPO_DIR / "apps" / "mobile" / fid
            self.assertTrue(base.is_dir(), f"missing apps/mobile/{fid}")
            for rel in rels:
                self.assertTrue((base / rel).is_file(), f"missing apps/mobile/{fid}/{rel}")

        vcfg = json.loads((REPO_DIR / "apps" / "mobile" / "vulpi" / "vulpi.config.json").read_text(encoding="utf-8"))
        self.assertEqual(vcfg["app_id"], "dev.vulpi.mobilebench")
        self.assertEqual(vcfg["mobile"]["android"]["application_id"], "dev.vulpi.mobilebench")
        self.assertEqual(vcfg["mobile"]["ios"]["bundle_id"], "dev.vulpi.mobilebench")


class MobileParsersAndDiskHygieneTests(unittest.TestCase):
    def test_measure_and_purge_mobile_workspace_disk_usage(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ws = root / "app"
            (ws / "src").mkdir(parents=True)
            (ws / "src" / "main.rs").write_bytes(b"s" * 120)
            (ws / "target" / "release").mkdir(parents=True)
            (ws / "target" / "release" / "libapp.so").write_bytes(b"t" * 2000)
            (ws / ".gradle" / "caches").mkdir(parents=True)
            (ws / ".gradle" / "caches" / "cache.bin").write_bytes(b"g" * 1500)
            (ws / "node_modules" / "pkg").mkdir(parents=True)
            (ws / "node_modules" / "pkg" / "index.js").write_bytes(b"n" * 600)
            (ws / "Pods" / "Core").mkdir(parents=True)
            (ws / "Pods" / "Core" / "Pod.a").write_bytes(b"p" * 800)
            (ws / ".dart_tool").mkdir(parents=True)
            (ws / ".dart_tool" / "package_config.json").write_bytes(b"d" * 200)
            (ws / "DerivedData").mkdir(parents=True)
            (ws / "DerivedData" / "Runner.app").write_bytes(b"x" * 1000)

            ext_cache = root / "gradle-user-home"
            ext_cache.mkdir()
            (ext_cache / "wrapper.zip").write_bytes(b"e" * 500)

            usage = rmb.measure_mobile_workspace_disk_usage(ws, cache_dirs=[ext_cache])
            bd = usage["dev_breakdown_bytes"]
            self.assertEqual(bd["sources_and_assets"], 120)
            self.assertEqual(bd["target_or_build_cache"], 2000 + 1500 + 1000 + 500)
            self.assertEqual(bd["node_modules"], 600)
            self.assertEqual(bd["pods_or_dart_tool"], 800 + 200)
            self.assertEqual(usage["dev_workspace_bytes"], 6720)

            reclaimed = rmb.purge_framework_caches(ws, extra_cache_dirs=[ext_cache], remove_workspace=False)
            self.assertEqual(reclaimed, 6600)
            self.assertTrue((ws / "src" / "main.rs").exists())
            self.assertFalse((ws / "target").exists())
            self.assertFalse((ws / ".gradle").exists())
            self.assertFalse((ws / "node_modules").exists())
            self.assertFalse((ws / "Pods").exists())
            self.assertFalse((ws / ".dart_tool").exists())
            self.assertFalse((ws / "DerivedData").exists())
            self.assertFalse(ext_cache.exists())

    def test_android_adb_parsers(self):
        dev_out = "List of devices attached\nemulator-5554\tdevice\nemulator-5556\toffline\n"
        self.assertEqual(rmb.parse_adb_devices(dev_out), ["emulator-5554"])

        am_out = "Starting: Intent { ... }\nStatus: ok\nLaunchState: COLD\nActivity: dev.vulpi/.VulpiActivity\nTotalTime: 482\nWaitTime: 495\nComplete\n"
        self.assertEqual(rmb.parse_adb_am_start_total_time_ms(am_out), 482.0)

        mem_out = "        TOTAL PSS:   51432            TOTAL RSS:   94216      TOTAL SWAP PSS:        0\n"
        mem = rmb.parse_adb_dumpsys_meminfo(mem_out)
        self.assertEqual(mem["pss_kib"], 51432)
        self.assertEqual(mem["rss_kib"], 94216)

    def test_ios_simctl_parsers(self):
        runtimes = json.dumps(
            {
                "runtimes": [
                    {"identifier": "com.apple.CoreSimulator.SimRuntime.iOS-17-5", "name": "iOS 17.5", "version": "17.5", "isAvailable": True},
                    {"identifier": "com.apple.CoreSimulator.SimRuntime.iOS-18-2", "name": "iOS 18.2", "version": "18.2", "isAvailable": True},
                ]
            }
        )
        devices = json.dumps(
            {
                "devices": {
                    "com.apple.CoreSimulator.SimRuntime.iOS-17-5": [
                        {"udid": "OLD-UDID", "name": "iPhone 15", "isAvailable": True, "state": "Shutdown"}
                    ],
                    "com.apple.CoreSimulator.SimRuntime.iOS-18-2": [
                        {"udid": "IPAD-UDID", "name": "iPad Pro", "isAvailable": True, "state": "Shutdown"},
                        {"udid": "IPHONE-UDID", "name": "iPhone 16", "isAvailable": True, "state": "Booted"},
                    ],
                }
            }
        )
        self.assertEqual(rmb.select_ios_simulator_udid(runtimes, devices), "IPHONE-UDID")
        self.assertEqual(rmb.parse_simctl_launch_pid("dev.vulpi.mobilebench: 43210\n"), 43210)

        xcode_list = json.dumps({"project": {"schemes": ["vulpi-mobile-bench-tauri_macOS", "vulpi-mobile-bench-tauri_iOS"]}})
        with mock.patch.object(rmb, "_run_cmd", return_value=mock.Mock(returncode=0, stdout=xcode_list, stderr="")):
            self.assertEqual(rmb.discover_xcode_scheme(Path("vulpi-mobile-bench-tauri.xcodeproj")), "vulpi-mobile-bench-tauri_iOS")


class MobileRunnerSchemaAndSkipTests(unittest.TestCase):
    def test_probe_only_emits_schema_v3_with_explicit_skips(self):
        report = rmb.run_mobile_benchmarks(platform_name="android", probe_only=True)
        self.assertEqual(report["schema_version"], "3.0.0")
        self.assertEqual(report["platform"], "android")
        self.assertEqual(
            [f["id"] for f in report["frameworks"]],
            ["vulpi", "tauri", "capacitor", "react-native", "flutter"],
        )
        for fw in report["frameworks"]:
            self.assertEqual(fw["status"], "skipped")
            self.assertTrue(fw["skip_reason"])
            self.assertIsNone(fw["clean_build_s"])
            self.assertIsNone(fw["artifact_size_bytes"])
            self.assertIsNone(fw["dev_workspace_bytes"])
        json.dumps(report, allow_nan=False)
        md = rmb.render_mobile_platform_markdown(report)
        self.assertIn("# Mobile Benchmarks (android)", md)
        self.assertIn("`Vulpi`", md)

    def test_missing_toolchains_skip_honestly(self):
        with mock.patch.object(rmb.shutil, "which", return_value=None), \
             mock.patch.object(rmb, "find_android_sdk_root", return_value=None), \
             mock.patch.object(rmb, "find_android_ndk_root", return_value=None):
            report = rmb.run_mobile_benchmarks(platform_name="android", probe_only=False)
        self.assertEqual(report["schema_version"], "3.0.0")
        for fw in report["frameworks"]:
            self.assertEqual(fw["status"], "skipped")
            self.assertTrue(fw["skip_reason"])

    def test_run_cmd_handles_timeout_expired_gracefully(self):
        import subprocess

        with mock.patch.object(
            rmb.subprocess,
            "run",
            side_effect=subprocess.TimeoutExpired(cmd=["xcrun", "simctl", "help"], timeout=60),
        ):
            res = rmb._run_cmd(["xcrun", "simctl", "help"], timeout=60)
        self.assertEqual(res.returncode, 124)
        self.assertIn("timed out after 60s", res.stderr)

    def test_bench_vulpi_android_mocked_records_disk_and_purges_workspace(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            vulpi_dir = root / "vulpi"
            (vulpi_dir / "webview").mkdir(parents=True)
            (vulpi_dir / "v.mod").write_text("Module { name: 'vulpi' version: '0.17.1' }\n", encoding="utf-8")
            (vulpi_dir / "webview" / "webview.v").write_text("module webview\n", encoding="utf-8")

            sdk = root / "android-sdk"
            bt = sdk / "build-tools" / "34.0.0"
            ndk = sdk / "ndk" / "27.2.12479018"
            bt.mkdir(parents=True)
            ndk.mkdir(parents=True)
            aapt2 = bt / "aapt2"
            aapt2.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            aapt2.chmod(0o755)

            fake_cli = root / "vulpi-cli"
            fake_cli.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            work_dir = root / "work"
            work_dir.mkdir()

            def fake_timed_cmd(cmd, *, cwd=None, env=None, timeout=1200):
                if cmd and cmd[0] == str(fake_cli):
                    apk = Path(cwd) / "target" / "mobile" / "android" / "vulpi_mobile_bench-release.apk"
                    apk.parent.mkdir(parents=True, exist_ok=True)
                    apk.write_bytes(b"PK" + b"\x00" * 4094)
                    Path(env["VTMP"]).mkdir(parents=True, exist_ok=True)
                    (Path(env["VTMP"]) / "v.c").write_bytes(b"c" * 500)
                    return 4.25, mock.Mock(returncode=0, stdout="", stderr="")
                return 0.1, mock.Mock(returncode=0, stdout="", stderr="")

            with mock.patch.object(rmb.shutil, "which", side_effect=lambda name: f"/usr/bin/{name}" if name in ("v", "javac") else None), \
                 mock.patch.object(rmb, "find_android_sdk_root", return_value=sdk), \
                 mock.patch.object(rmb, "find_android_ndk_root", return_value=ndk), \
                 mock.patch.object(rmb, "_timed_cmd", side_effect=fake_timed_cmd):
                entry = rmb._bench_vulpi_mobile(
                    platform_name="android",
                    work_dir=work_dir,
                    vulpi_dir=vulpi_dir,
                    vulpi_bin=fake_cli,
                    env={},
                    samples=1,
                )

            self.assertEqual(entry["status"], "ok")
            self.assertEqual(entry["artifact_type"], "apk")
            self.assertEqual(entry["artifact_size_bytes"], 4096)
            self.assertEqual(entry["clean_build_s"], 4.25)
            self.assertEqual(entry["incremental_rebuild_s"], 4.25)
            self.assertGreater(entry["dev_workspace_bytes"], 4096)
            self.assertGreater(entry["disk_purged_bytes"], 4096)
            self.assertEqual(entry["runtime_status"], "skipped")
            self.assertFalse((work_dir / "vulpi").exists())


class MergeMobileResultsTests(unittest.TestCase):
    def test_merge_android_and_ios_into_schema_v3(self):
        android_rep = rmb.run_mobile_benchmarks(platform_name="android", probe_only=True)
        android_rep["run_url"] = "https://github.com/vulpi-apps/benchmarks/actions/runs/1001"
        android_rep["run_id"] = "1001"

        ios_rep = rmb.run_mobile_benchmarks(platform_name="ios", probe_only=True)
        ios_rep["run_url"] = "https://github.com/vulpi-apps/benchmarks/actions/runs/1002"
        ios_rep["run_id"] = "1002"

        merged = mmr.merge_mobile_reports(
            android_report=android_rep,
            ios_report=ios_rep,
            env={
                "GITHUB_SERVER_URL": "https://github.com",
                "GITHUB_REPOSITORY": "vulpi-apps/benchmarks",
                "GITHUB_RUN_ID": "9999",
            },
        )
        self.assertEqual(merged["schema_version"], "3.0.0")
        self.assertEqual(merged["run_id"], "9999")
        self.assertEqual(merged["run_url"], "https://github.com/vulpi-apps/benchmarks/actions/runs/9999")
        self.assertEqual(merged["platforms"]["android"]["run_id"], "1001")
        self.assertEqual(merged["platforms"]["ios"]["run_id"], "1002")
        self.assertEqual(len(merged["platforms"]["android"]["frameworks"]), 5)
        self.assertEqual(len(merged["platforms"]["ios"]["frameworks"]), 5)
        self.assertIn("android", merged["environment"])
        self.assertIn("ios", merged["environment"])
        json.dumps(merged, allow_nan=False)

        md = mmr.render_mobile_head_to_head_markdown(merged)
        self.assertIn("# Mobile Head-to-Head Benchmarks (Android & iOS)", md)
        self.assertIn("## Android (`ubuntu-24.04`)", md)
        self.assertIn("## iOS (`macos-26`)", md)

    def test_merge_single_platform_preserves_existing_and_rejects_mismatch(self):
        android_rep = rmb.run_mobile_benchmarks(platform_name="android", probe_only=True)
        ios_rep = rmb.run_mobile_benchmarks(platform_name="ios", probe_only=True)
        first = mmr.merge_mobile_reports(android_report=android_rep, ios_report=ios_rep)

        android_rep_v2 = rmb.run_mobile_benchmarks(platform_name="android", probe_only=True)
        android_rep_v2["run_id"] = "2002"
        second = mmr.merge_mobile_reports(android_report=android_rep_v2, existing_merged=first)
        self.assertEqual(second["platforms"]["android"]["run_id"], "2002")
        self.assertEqual(len(second["platforms"]["ios"]["frameworks"]), 5)

        with self.assertRaises(ValueError):
            mmr.merge_mobile_reports(android_report=ios_rep)


class MobileWorkflowContractTests(unittest.TestCase):
    def test_android_and_ios_workflows_pin_shas_v_pin_and_skus(self):
        android_wf = (REPO_DIR / ".github" / "workflows" / "android-benchmarks.yml").read_text(encoding="utf-8")
        ios_wf = (REPO_DIR / ".github" / "workflows" / "ios-benchmarks.yml").read_text(encoding="utf-8")

        self.assertIn("runs-on: ubuntu-24.04", android_wf)
        self.assertIn("macos-26", ios_wf)
        self.assertIn("runs-on:", ios_wf)
        for wf in (android_wf, ios_wf):
            self.assertIn("workflow_dispatch:", wf)
            self.assertIn("schedule:", wf)
            self.assertIn("4446856e74ef128041009d756a0edbf8967a7130", wf)
            self.assertTrue("v -prod self" in wf or "-prod -o v2 cmd/v" in wf)
            uses_refs = re.findall(r"uses:\s*([^\s#]+)", wf)
            self.assertGreater(len(uses_refs), 0)
            for ref in uses_refs:
                self.assertRegex(ref, r"@[0-9a-f]{40}$", f"unpinned action ref: {ref}")


if __name__ == "__main__":
    unittest.main()
