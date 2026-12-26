module tests

import benchlib
import json2
import os
import time

fn test_all_five_mobile_app_directories_and_manifests_exist() {
	expected := {
		'vulpi':        ['v.mod', 'vulpi.config.json', 'main.v']
		'tauri':        ['Cargo.toml', 'build.rs', 'tauri.conf.json', 'src/lib.rs', 'dist/index.html',
			'icons/icon.png']
		'capacitor':    ['package.json', 'capacitor.config.json', 'www/index.html']
		'react-native': ['package.json', 'app.json', 'index.js', 'App.js']
		'flutter':      ['pubspec.yaml', 'lib/main.dart']
	}
	for fid, rels in expected {
		base := os.join_path(benchlib.repo_root, 'apps', 'mobile', fid)
		assert os.is_dir(base), 'missing apps/mobile/${fid}'
		for rel in rels {
			assert os.is_file(os.join_path(base, rel)), 'missing apps/mobile/${fid}/${rel}'
		}
	}
	vcfg_txt := os.read_file(os.join_path(benchlib.repo_root, 'apps', 'mobile', 'vulpi',
		'vulpi.config.json'))!
	vcfg := json2.decode[json2.Any](vcfg_txt)!.as_map()
	assert (vcfg['app_id'] or { json2.Any('') }).str() == 'dev.vulpi.mobilebench'
	mob := (vcfg['mobile'] or { json2.Any(map[string]json2.Any{}) }).as_map()
	and_m := (mob['android'] or { json2.Any(map[string]json2.Any{}) }).as_map()
	ios_m := (mob['ios'] or { json2.Any(map[string]json2.Any{}) }).as_map()
	assert (and_m['application_id'] or { json2.Any('') }).str() == 'dev.vulpi.mobilebench'
	assert (ios_m['bundle_id'] or { json2.Any('') }).str() == 'dev.vulpi.mobilebench'
}

fn test_measure_and_purge_mobile_workspace_disk_usage() {
	tmp := os.join_path(os.temp_dir(), 'vmob_disk_${os.getpid()}_${time.ticks()}')
	os.mkdir_all(tmp)!
	defer {
		os.rmdir_all(tmp) or {}
	}
	ws := os.join_path(tmp, 'app')
	os.mkdir_all(os.join_path(ws, 'src'))!
	os.write_file(os.join_path(ws, 'src', 'main.rs'), 's'.repeat(120))!
	os.mkdir_all(os.join_path(ws, 'target', 'release'))!
	os.write_file(os.join_path(ws, 'target', 'release', 'libapp.so'), 't'.repeat(2000))!
	os.mkdir_all(os.join_path(ws, '.gradle', 'caches'))!
	os.write_file(os.join_path(ws, '.gradle', 'caches', 'cache.bin'), 'g'.repeat(1500))!
	os.mkdir_all(os.join_path(ws, 'node_modules', 'pkg'))!
	os.write_file(os.join_path(ws, 'node_modules', 'pkg', 'index.js'), 'n'.repeat(600))!
	os.mkdir_all(os.join_path(ws, 'Pods', 'Core'))!
	os.write_file(os.join_path(ws, 'Pods', 'Core', 'Pod.a'), 'p'.repeat(800))!
	os.mkdir_all(os.join_path(ws, '.dart_tool'))!
	os.write_file(os.join_path(ws, '.dart_tool', 'package_config.json'), 'd'.repeat(200))!
	os.mkdir_all(os.join_path(ws, 'DerivedData'))!
	os.write_file(os.join_path(ws, 'DerivedData', 'Runner.app'), 'x'.repeat(1000))!

	ext_cache := os.join_path(tmp, 'gradle-user-home')
	os.mkdir_all(ext_cache)!
	os.write_file(os.join_path(ext_cache, 'wrapper.zip'), 'e'.repeat(500))!

	usage := benchlib.measure_mobile_workspace_disk_usage(ws, ['target', '.gradle', 'build',
		'DerivedData', '.cxx', 'gen'], ['Pods', '.dart_tool'], [ext_cache])
	bd := (usage['dev_breakdown_bytes'] or { json2.Any(map[string]json2.Any{}) }).as_map()
	assert (bd['sources_and_assets'] or { json2.Any(0) }).i64() == 120
	assert (bd['target_or_build_cache'] or { json2.Any(0) }).i64() == 5000
	assert (bd['node_modules'] or { json2.Any(0) }).i64() == 600
	assert (bd['pods_or_dart_tool'] or { json2.Any(0) }).i64() == 1000
	assert (usage['dev_workspace_bytes'] or { json2.Any(0) }).i64() == 6720

	reclaimed := benchlib.purge_framework_caches(ws, [ext_cache], benchlib.intermediate_cache_dir_names[..],
		false)
	assert reclaimed == 6600
	assert os.is_file(os.join_path(ws, 'src', 'main.rs'))
	assert !os.exists(os.join_path(ws, 'target'))
	assert !os.exists(os.join_path(ws, '.gradle'))
	assert !os.exists(os.join_path(ws, 'node_modules'))
	assert !os.exists(os.join_path(ws, 'Pods'))
	assert !os.exists(os.join_path(ws, '.dart_tool'))
	assert !os.exists(os.join_path(ws, 'DerivedData'))
	assert !os.exists(ext_cache)
}

fn test_android_adb_parsers() {
	dev_out := 'List of devices attached\nemulator-5554\tdevice\nemulator-5556\toffline\n'
	assert benchlib.parse_adb_devices(dev_out) == ['emulator-5554']

	am_out := 'Starting: Intent { ... }\nStatus: ok\nLaunchState: COLD\nActivity: dev.vulpi/.VulpiActivity\nTotalTime: 482\nWaitTime: 495\nComplete\n'
	assert benchlib.parse_adb_am_start_total_time_ms(am_out) or { 0.0 } == 482.0

	mem_out := '        TOTAL PSS:   51432            TOTAL RSS:   94216      TOTAL SWAP PSS:        0\n'
	mem := benchlib.parse_adb_dumpsys_meminfo(mem_out)
	assert mem.pss_kib or { 0 } == 51432
	assert mem.rss_kib or { 0 } == 94216
}

fn test_ios_simctl_parsers() {
	runtimes := '{"runtimes":[{"identifier":"com.apple.CoreSimulator.SimRuntime.iOS-17-5","name":"iOS 17.5","version":"17.5","isAvailable":true},{"identifier":"com.apple.CoreSimulator.SimRuntime.iOS-18-2","name":"iOS 18.2","version":"18.2","isAvailable":true}]}'
	devices := '{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-17-5":[{"udid":"OLD-UDID","name":"iPhone 15","isAvailable":true,"state":"Shutdown"}],"com.apple.CoreSimulator.SimRuntime.iOS-18-2":[{"udid":"IPAD-UDID","name":"iPad Pro","isAvailable":true,"state":"Shutdown"},{"udid":"IPHONE-UDID","name":"iPhone 16","isAvailable":true,"state":"Booted"}]}}'
	assert benchlib.select_ios_simulator_udid(runtimes, devices) or { '' } == 'IPHONE-UDID'
	assert benchlib.parse_simctl_launch_pid('dev.vulpi.mobilebench: 43210\n') or { 0 } == 43210

	xcode_list := '{"project":{"schemes":["vulpi-mobile-bench-tauri_macOS","vulpi-mobile-bench-tauri_iOS"]}}'
	scheme := benchlib.discover_xcode_scheme('vulpi-mobile-bench-tauri.xcodeproj', map[string]string{},
		fn [xcode_list] (_ []string, _ benchlib.CmdOpts) benchlib.CmdResult {
			return benchlib.CmdResult{
				exit_code: 0
				stdout:    xcode_list
			}
		})
	assert scheme == 'vulpi-mobile-bench-tauri_iOS'
}

fn test_probe_only_emits_schema_v3_with_explicit_skips() {
	report := benchlib.run_mobile_benchmarks(platform_name: 'android', probe_only: true)!
	assert (report['schema_version'] or { json2.Any('') }).str() == '3.0.0'
	assert (report['platform'] or { json2.Any('') }).str() == 'android'
	fws := (report['frameworks'] or { json2.Any([]json2.Any{}) }).as_array()
	mut ids := []string{}
	for fw_any in fws {
		fw := fw_any.as_map()
		ids << (fw['id'] or { json2.Any('') }).str()
		assert (fw['status'] or { json2.Any('') }).str() == 'skipped'
		assert (fw['skip_reason'] or { json2.Any('') }).str() != ''
		assert (fw['clean_build_s'] or { json2.null }) is json2.Null
		assert (fw['artifact_size_bytes'] or { json2.null }) is json2.Null
		assert (fw['dev_workspace_bytes'] or { json2.null }) is json2.Null
	}
	assert ids == ['vulpi', 'tauri', 'capacitor', 'react-native', 'flutter']
	md := benchlib.render_mobile_platform_markdown(report)
	assert md.contains('# Mobile Benchmarks (android)')
	assert md.contains('`Vulpi`')
}

fn test_missing_toolchains_skip_honestly() {
	report := benchlib.run_mobile_benchmarks(
		platform_name: 'android'
		probe_only:    false
		hooks:         benchlib.MobileHooks{
			which_fn:    fn (_ string) ?string {
				return none
			}
			find_sdk_fn: fn (_ map[string]string) ?string {
				return none
			}
			find_ndk_fn: fn (_ ?string, _ map[string]string) ?string {
				return none
			}
		}
	)!
	assert (report['schema_version'] or { json2.Any('') }).str() == '3.0.0'
	for fw_any in (report['frameworks'] or { json2.Any([]json2.Any{}) }).as_array() {
		fw := fw_any.as_map()
		assert (fw['status'] or { json2.Any('') }).str() == 'skipped'
		assert (fw['skip_reason'] or { json2.Any('') }).str() != ''
	}
}

fn test_run_cmd_handles_timeout_expired_gracefully() {
	res := benchlib.run_cmd(['sh', '-c', 'sleep 5'], timeout_ms: 100)
	assert res.exit_code == 124
	assert res.timed_out
	assert res.stderr.contains('timed out')
}

fn test_bench_vulpi_android_mocked_records_disk_and_purges_workspace() {
	tmp := os.join_path(os.temp_dir(), 'vmob_vulpi_${os.getpid()}_${time.ticks()}')
	os.mkdir_all(tmp)!
	defer {
		os.rmdir_all(tmp) or {}
	}
	vulpi_dir := os.join_path(tmp, 'vulpi')
	os.mkdir_all(os.join_path(vulpi_dir, 'webview'))!
	os.write_file(os.join_path(vulpi_dir, 'v.mod'), "Module { name: 'vulpi' version: '0.17.1' }\n")!
	os.write_file(os.join_path(vulpi_dir, 'webview', 'webview.v'), 'module webview\n')!

	sdk := os.join_path(tmp, 'android-sdk')
	bt := os.join_path(sdk, 'build-tools', '34.0.0')
	ndk := os.join_path(sdk, 'ndk', '27.2.12479018')
	os.mkdir_all(bt)!
	os.mkdir_all(ndk)!
	aapt2 := os.join_path(bt, 'aapt2')
	os.write_file(aapt2, '#!/bin/sh\nexit 0\n')!
	os.chmod(aapt2, 0o755)!

	fake_cli := os.join_path(tmp, 'vulpi-cli')
	os.write_file(fake_cli, '#!/bin/sh\nexit 0\n')!
	work_dir := os.join_path(tmp, 'work')
	os.mkdir_all(work_dir)!

	entry := benchlib.bench_vulpi_mobile('android', work_dir, vulpi_dir, fake_cli, map[string]string{},
		1, benchlib.MobileHooks{
			which_fn:    fn (name string) ?string {
				return if name in ['v', 'javac'] { '/usr/bin/${name}' } else { none }
			}
			find_sdk_fn: fn [sdk] (_ map[string]string) ?string {
				return sdk
			}
			find_ndk_fn: fn [ndk] (_ ?string, _ map[string]string) ?string {
				return ndk
			}
			timed_fn:    fn [fake_cli] (cmd []string, opts benchlib.CmdOpts) (f64, benchlib.CmdResult) {
				if cmd.len > 0 && cmd[0] == fake_cli {
					apk := os.join_path(opts.cwd, 'target', 'mobile', 'android', 'vulpi_mobile_bench-release.apk')
					os.mkdir_all(os.dir(apk)) or {}
					os.write_file(apk, 'PK' + '\x00'.repeat(4094)) or {}
					vtmp := opts.env['VTMP'] or { '' }
					if vtmp != '' {
						os.mkdir_all(vtmp) or {}
						os.write_file(os.join_path(vtmp, 'v.c'), 'c'.repeat(500)) or {}
					}
					return 4.25, benchlib.CmdResult{
						exit_code: 0
					}
				}
				return 0.1, benchlib.CmdResult{
					exit_code: 0
				}
			}
		})

	assert (entry['status'] or { json2.Any('') }).str() == 'ok'
	assert (entry['artifact_type'] or { json2.Any('') }).str() == 'apk'
	assert (entry['artifact_size_bytes'] or { json2.Any(0) }).i64() == 4096
	assert (entry['clean_build_s'] or { json2.Any(0.0) }).f64() == 4.25
	assert (entry['incremental_rebuild_s'] or { json2.Any(0.0) }).f64() == 4.25
	assert (entry['dev_workspace_bytes'] or { json2.Any(0) }).i64() > 4096
	assert (entry['disk_purged_bytes'] or { json2.Any(0) }).i64() > 4096
	assert (entry['runtime_status'] or { json2.Any('') }).str() == 'skipped'
	assert !os.exists(os.join_path(work_dir, 'vulpi'))
}

fn test_merge_android_and_ios_into_schema_v3() {
	mut android_rep := benchlib.run_mobile_benchmarks(platform_name: 'android', probe_only: true)!
	android_rep['run_url'] = json2.Any('https://github.com/vulpi-apps/benchmarks/actions/runs/1001')
	android_rep['run_id'] = json2.Any('1001')

	mut ios_rep := benchlib.run_mobile_benchmarks(platform_name: 'ios', probe_only: true)!
	ios_rep['run_url'] = json2.Any('https://github.com/vulpi-apps/benchmarks/actions/runs/1002')
	ios_rep['run_id'] = json2.Any('1002')

	merged := benchlib.merge_mobile_reports(android_rep, ios_rep, none, {
		'GITHUB_SERVER_URL': 'https://github.com'
		'GITHUB_REPOSITORY': 'vulpi-apps/benchmarks'
		'GITHUB_RUN_ID':     '9999'
	})!

	assert (merged['schema_version'] or { json2.Any('') }).str() == '3.0.0'
	assert (merged['run_id'] or { json2.Any('') }).str() == '9999'
	assert (merged['run_url'] or { json2.Any('') }).str() == 'https://github.com/vulpi-apps/benchmarks/actions/runs/9999'
	plats := (merged['platforms'] or { json2.Any(map[string]json2.Any{}) }).as_map()
	and_b := (plats['android'] or { json2.Any(map[string]json2.Any{}) }).as_map()
	ios_b := (plats['ios'] or { json2.Any(map[string]json2.Any{}) }).as_map()
	assert (and_b['run_id'] or { json2.Any('') }).str() == '1001'
	assert (ios_b['run_id'] or { json2.Any('') }).str() == '1002'
	assert (and_b['frameworks'] or { json2.Any([]json2.Any{}) }).as_array().len == 5
	assert (ios_b['frameworks'] or { json2.Any([]json2.Any{}) }).as_array().len == 5
	env_m := (merged['environment'] or { json2.Any(map[string]json2.Any{}) }).as_map()
	assert 'android' in env_m
	assert 'ios' in env_m

	md := benchlib.render_mobile_head_to_head_markdown(merged)
	assert md.contains('# Mobile Head-to-Head Benchmarks (Android & iOS)')
	assert md.contains('## Android (`ubuntu-24.04`)')
	assert md.contains('## iOS (`macos-26`)')
}

fn test_merge_single_platform_preserves_existing_and_rejects_mismatch() {
	android_rep := benchlib.run_mobile_benchmarks(platform_name: 'android', probe_only: true)!
	ios_rep := benchlib.run_mobile_benchmarks(platform_name: 'ios', probe_only: true)!
	first := benchlib.merge_mobile_reports(android_rep, ios_rep, none, map[string]string{})!

	mut android_v2 := benchlib.run_mobile_benchmarks(platform_name: 'android', probe_only: true)!
	android_v2['run_id'] = json2.Any('2002')
	second := benchlib.merge_mobile_reports(android_v2, none, first, map[string]string{})!
	plats := (second['platforms'] or { json2.Any(map[string]json2.Any{}) }).as_map()
	assert (plats['android'] or { json2.Any(map[string]json2.Any{}) }).as_map()['run_id'] or {
		json2.Any('')
	}.str() == '2002'
	assert (plats['ios'] or { json2.Any(map[string]json2.Any{}) }).as_map()['frameworks'] or {
		json2.Any([]json2.Any{})
	}.as_array().len == 5

	mut failed := false
	_ = benchlib.merge_mobile_reports(ios_rep, none, none, map[string]string{}) or {
		failed = true
		map[string]json2.Any{}
	}
	assert failed
}

fn test_android_and_ios_workflows_pin_shas_v_pin_and_skus() {
	android_wf := os.read_file(os.join_path(benchlib.repo_root, '.github', 'workflows',
		'android-benchmarks.yml'))!
	ios_wf := os.read_file(os.join_path(benchlib.repo_root, '.github', 'workflows',
		'ios-benchmarks.yml'))!

	assert android_wf.contains('runs-on: ubuntu-24.04')
	assert ios_wf.contains('macos-26')
	assert ios_wf.contains('runs-on:')

	mut saw_uses := 0
	for wf in [android_wf, ios_wf] {
		assert wf.contains('workflow_dispatch:')
		assert wf.contains('schedule:')
		assert wf.contains('4446856e74ef128041009d756a0edbf8967a7130')
		assert wf.contains('v -prod self') || wf.contains('-prod -o v2 cmd/v')
		for raw_line in wf.split_into_lines() {
			line := raw_line.trim_space()
			if line.starts_with('uses:') || line.starts_with('- uses:') {
				saw_uses++
				after := line.all_after('uses:').trim_space()
				ref := after.all_before('#').trim_space()
				sha := ref.all_after('@')
				assert ref.contains('@') && sha.len == 40, 'unpinned action ref: ${ref}'
				for ch in sha.bytes() {
					assert (ch >= `0` && ch <= `9`) || (ch >= `a` && ch <= `f`), 'non-hex sha: ${ref}'
				}
			}
		}
		assert saw_uses > 0
	}
}
