module benchlib

import json2
import os
import strings
import time

pub const mobile_apps_dir = os.join_path(repo_root, 'apps', 'mobile')
pub const mobile_framework_ids = ['vulpi', 'tauri', 'capacitor', 'react-native', 'flutter']!
pub const mobile_valid_platforms = ['android', 'ios']!
pub const intermediate_cache_dir_names = [
	'target',
	'.gradle',
	'build',
	'DerivedData',
	'.dart_tool',
	'Pods',
	'node_modules',
	'.cxx',
	'gen',
]!

pub type FindAndroidSdkFn = fn (env map[string]string) ?string

pub type FindAndroidNdkFn = fn (sdk_root ?string, env map[string]string) ?string

pub struct MobileHooks {
pub:
	which_fn    WhichFn          = which_exe
	run_fn      CmdRunFn         = run_cmd
	timed_fn    TimedCmdFn       = timed_cmd
	find_sdk_fn FindAndroidSdkFn = find_android_sdk_root
	find_ndk_fn FindAndroidNdkFn = find_android_ndk_root
}

struct MobileFrameworkMeta {
	name          string
	core_language string
	renderer      string
}

fn mobile_framework_meta(fid string, platform_name string) MobileFrameworkMeta {
	match '${fid}:${platform_name}' {
		'vulpi:android' {
			return MobileFrameworkMeta{'Vulpi', 'V', 'android.webkit.WebView (JNI)'}
		}
		'vulpi:ios' {
			return MobileFrameworkMeta{'Vulpi', 'V', 'UIKit + WKWebView'}
		}
		'tauri:android' {
			return MobileFrameworkMeta{'Tauri v2', 'Rust', 'android.webkit.WebView (Kotlin+JNI)'}
		}
		'tauri:ios' {
			return MobileFrameworkMeta{'Tauri v2', 'Rust', 'UIKit + WKWebView'}
		}
		'capacitor:android' {
			return MobileFrameworkMeta{'Capacitor', 'TypeScript / Java', 'android.webkit.WebView'}
		}
		'capacitor:ios' {
			return MobileFrameworkMeta{'Capacitor', 'TypeScript / Swift', 'UIKit + WKWebView'}
		}
		'react-native:android' {
			return MobileFrameworkMeta{'React Native', 'JavaScript / Kotlin', 'Native Android Views'}
		}
		'react-native:ios' {
			return MobileFrameworkMeta{'React Native', 'JavaScript / ObjC++', 'Native UIKit Views'}
		}
		'flutter:android' {
			return MobileFrameworkMeta{'Flutter', 'Dart / C++', 'Impeller / Skia'}
		}
		'flutter:ios' {
			return MobileFrameworkMeta{'Flutter', 'Dart / C++', 'Impeller / Skia'}
		}
		else {
			return MobileFrameworkMeta{fid, '', ''}
		}
	}
}

fn bundle_size_bytes(path string) i64 {
	if !os.exists(path) {
		return 0
	}
	if os.is_file(path) {
		return i64(os.file_size(path))
	}
	return dir_size_bytes(path)
}

// measure_mobile_workspace_disk_usage measures real mobile dev workspace bytes (excluding .git and symlinks).
pub fn measure_mobile_workspace_disk_usage(workspace_dir string, build_subdirs []string, pods_or_dart_subdirs []string, cache_dirs []string) map[string]json2.Any {
	mut target_or_build_cache := i64(0)
	mut node_modules := i64(0)
	mut pods_or_dart_tool := i64(0)
	mut sources_and_assets := i64(0)

	if os.exists(workspace_dir) && !os.is_link(workspace_dir) {
		mut dirs := [workspace_dir]
		mut buckets := ['sources']
		for dirs.len > 0 {
			cur := dirs.pop()
			bucket := buckets.pop()
			entries := os.ls(cur) or { continue }
			for name in entries {
				if name == '.git' {
					continue
				}
				full := os.join_path(cur, name)
				if os.is_link(full) {
					continue
				}
				if os.is_dir(full) {
					mut next_bucket := bucket
					if bucket == 'sources' {
						if name == 'node_modules' {
							next_bucket = 'node_modules'
						} else if name in pods_or_dart_subdirs {
							next_bucket = 'pods_or_dart'
						} else if name in build_subdirs {
							next_bucket = 'build'
						}
					}
					dirs << full
					buckets << next_bucket
				} else if os.is_file(full) {
					sz := i64(os.file_size(full))
					if bucket == 'build' {
						target_or_build_cache += sz
					} else if bucket == 'node_modules' {
						node_modules += sz
					} else if bucket == 'pods_or_dart' {
						pods_or_dart_tool += sz
					} else {
						sources_and_assets += sz
					}
				}
			}
		}
	}

	for cdir in cache_dirs {
		target_or_build_cache += dir_size_bytes(cdir)
	}
	total := target_or_build_cache + node_modules + pods_or_dart_tool + sources_and_assets
	return {
		'dev_workspace_bytes': json2.Any(total)
		'dev_breakdown_bytes': json2.Any({
			'target_or_build_cache': json2.Any(target_or_build_cache)
			'node_modules':          json2.Any(node_modules)
			'pods_or_dart_tool':     json2.Any(pods_or_dart_tool)
			'sources_and_assets':    json2.Any(sources_and_assets)
		})
	}
}

// purge_framework_caches purges intermediate build caches after recording disk usage and returns reclaimed bytes.
pub fn purge_framework_caches(workspace_dir string, extra_cache_dirs []string, cache_dir_names []string, remove_workspace bool) i64 {
	mut reclaimed := i64(0)
	if remove_workspace && os.exists(workspace_dir) {
		reclaimed += dir_size_bytes(workspace_dir)
		os.rmdir_all(workspace_dir) or {}
	} else if os.exists(workspace_dir) {
		mut stack := [workspace_dir]
		for stack.len > 0 {
			cur := stack.pop()
			entries := os.ls(cur) or { continue }
			for name in entries {
				full := os.join_path(cur, name)
				if os.is_link(full) || !os.is_dir(full) {
					continue
				}
				if name in cache_dir_names {
					reclaimed += dir_size_bytes(full)
					os.rmdir_all(full) or {}
				} else {
					stack << full
				}
			}
		}
	}
	for cdir in extra_cache_dirs {
		if os.exists(cdir) {
			reclaimed += dir_size_bytes(cdir)
			os.rmdir_all(cdir) or {}
		}
	}
	return reclaimed
}

// parse_adb_devices returns online device/emulator serials from `adb devices` output.
pub fn parse_adb_devices(output string) []string {
	mut serials := []string{}
	for line in output.split_into_lines() {
		stripped := line.trim_space()
		if stripped == '' || stripped.starts_with('List of devices') {
			continue
		}
		parts := stripped.fields()
		if parts.len >= 2 && parts[1] == 'device' {
			serials << parts[0]
		}
	}
	return serials
}

// parse_adb_am_start_total_time_ms parses TotalTime (or WaitTime) ms from `adb shell am start -W`.
pub fn parse_adb_am_start_total_time_ms(output string) ?f64 {
	for prefix in ['TotalTime:', 'WaitTime:'] {
		for line in output.split_into_lines() {
			stripped := line.trim_space()
			if stripped.starts_with(prefix) {
				val_str := stripped.all_after(prefix).trim_space()
				if is_ascii_digits(val_str) {
					return val_str.f64()
				}
			}
		}
	}
	return none
}

pub struct AdbMemInfo {
pub:
	pss_kib ?int @[json_null]
	rss_kib ?int @[json_null]
}

// parse_adb_dumpsys_meminfo parses TOTAL PSS and TOTAL RSS (KiB) from `adb shell dumpsys meminfo`.
pub fn parse_adb_dumpsys_meminfo(output string) AdbMemInfo {
	mut pss := ?int(none)
	mut rss := ?int(none)
	for raw_line in output.split_into_lines() {
		line := raw_line.trim_space()
		fields := line.fields()
		if fields.len >= 6 && fields[0] == 'TOTAL' && fields[1] == 'PSS:' && fields[3] == 'TOTAL'
			&& fields[4] == 'RSS:' {
			if is_ascii_digits(fields[2]) && is_ascii_digits(fields[5]) {
				return AdbMemInfo{
					pss_kib: fields[2].int()
					rss_kib: fields[5].int()
				}
			}
		}
		if fields.len >= 2 && fields[0] == 'TOTAL' && is_ascii_digits(fields[1]) {
			pss = fields[1].int()
		}
	}
	return AdbMemInfo{
		pss_kib: pss
		rss_kib: rss
	}
}

struct SimRuntimeEntry {
	identifier string
	name       string
	version    string
}

fn ver_less(a string, b string) bool {
	pa := a.split('.')
	pb := b.split('.')
	n := if pa.len > pb.len { pa.len } else { pb.len }
	for i in 0 .. n {
		va := if i < pa.len { pa[i].int() } else { 0 }
		vb := if i < pb.len { pb[i].int() } else { 0 }
		if va != vb {
			return va < vb
		}
	}
	return false
}

// select_ios_simulator_udid selects the newest available iPhone iOS Simulator UDID from `xcrun simctl list -j`.
pub fn select_ios_simulator_udid(runtimes_json string, devices_json string) ?string {
	rt_dec := json2.decode[json2.Any](runtimes_json) or { return none }
	dev_dec := json2.decode[json2.Any](devices_json) or { return none }
	runtimes := (rt_dec.as_map()['runtimes'] or { json2.Any([]json2.Any{}) }).as_array()
	devices_map := (dev_dec.as_map()['devices'] or { json2.Any(map[string]json2.Any{}) }).as_map()

	mut ios_rts := []SimRuntimeEntry{}
	for r_any in runtimes {
		r := r_any.as_map()
		avail := if av := r['isAvailable'] { av.bool() } else { false }
		if !avail {
			continue
		}
		name := (r['name'] or { json2.Any('') }).str()
		ident := (r['identifier'] or { json2.Any('') }).str()
		if name.contains('iOS') || ident.contains('iOS-') {
			ios_rts << SimRuntimeEntry{
				identifier: ident
				name:       name
				version:    (r['version'] or { json2.Any('0') }).str()
			}
		}
	}
	// Sort descending by version.
	ios_rts.sort_with_compare(fn (a &SimRuntimeEntry, b &SimRuntimeEntry) int {
		if a.version == b.version {
			return 0
		}
		return if ver_less(a.version, b.version) { 1 } else { -1 }
	})

	for rt in ios_rts {
		devs := (devices_map[rt.identifier] or { json2.Any([]json2.Any{}) }).as_array()
		mut avail_devs := []map[string]json2.Any{}
		mut iphones := []map[string]json2.Any{}
		for d_any in devs {
			d := d_any.as_map()
			if av := d['isAvailable'] {
				if !av.bool() {
					continue
				}
			} else {
				continue
			}
			avail_devs << d
			if (d['name'] or { json2.Any('') }).str().contains('iPhone') {
				iphones << d
			}
		}
		pool := if iphones.len > 0 { iphones } else { avail_devs }
		if pool.len > 0 {
			for d in pool {
				if (d['state'] or { json2.Any('') }).str() == 'Booted' {
					udid := (d['udid'] or { json2.Any('') }).str()
					if udid != '' {
						return udid
					}
				}
			}
			udid := (pool[0]['udid'] or { json2.Any('') }).str()
			if udid != '' {
				return udid
			}
		}
	}

	for _, devs_any in devices_map {
		for d_any in devs_any.as_array() {
			d := d_any.as_map()
			avail := if av := d['isAvailable'] { av.bool() } else { false }
			udid := (d['udid'] or { json2.Any('') }).str()
			if avail && udid != '' {
				return udid
			}
		}
	}
	return none
}

// parse_simctl_launch_pid parses PID from `xcrun simctl launch` output (`<bundle_id>: <pid>`).
pub fn parse_simctl_launch_pid(output string) ?int {
	lines := output.trim_space().split_into_lines()
	for i := lines.len - 1; i >= 0; i-- {
		line := lines[i].trim_space()
		if line.contains(':') {
			pid_str := line.all_after_last(':').trim_space()
			if is_ascii_digits(pid_str) {
				return pid_str.int()
			}
		}
	}
	return none
}

// discover_xcode_scheme discovers the iOS Xcode scheme name from `xcodebuild -list -json`.
pub fn discover_xcode_scheme(xcodeproj string, env map[string]string, run_fn CmdRunFn) string {
	res := run_fn(['xcodebuild', '-list', '-json', '-project', xcodeproj], CmdOpts{
		env:        env
		use_env:    env.len > 0
		timeout_ms: 60_000
	})
	if res.exit_code == 0 && res.stdout.trim_space() != '' {
		if decoded := json2.decode[json2.Any](res.stdout) {
			proj := (decoded.as_map()['project'] or { json2.Any(map[string]json2.Any{}) }).as_map()
			schemes_arr := (proj['schemes'] or { json2.Any([]json2.Any{}) }).as_array()
			mut schemes := []string{}
			for s in schemes_arr {
				str_s := s.str()
				if str_s != '' {
					schemes << str_s
				}
			}
			for s in schemes {
				if s.ends_with('_iOS') || s.contains('iOS') {
					return s
				}
			}
			if schemes.len > 0 {
				return schemes[0]
			}
		}
	}
	name := os.base(xcodeproj)
	return name.all_before_last('.')
}

// find_android_sdk_root locates Android SDK root from env or standard runner directories.
pub fn find_android_sdk_root(env map[string]string) ?string {
	for cand in [
		(env['ANDROID_SDK_ROOT'] or { '' }).trim_space(),
		(env['ANDROID_HOME'] or { '' }).trim_space(),
		'/usr/local/lib/android/sdk',
		'/opt/android-sdk',
		os.join_path(os.home_dir(), 'Android', 'Sdk'),
	] {
		if cand != '' && os.is_dir(cand) {
			return cand
		}
	}
	return none
}

// find_android_ndk_root locates Android NDK root from env or under sdk_root/ndk.
pub fn find_android_ndk_root(sdk_root ?string, env map[string]string) ?string {
	for cand in [
		(env['ANDROID_NDK_ROOT'] or { '' }).trim_space(),
		(env['ANDROID_NDK_HOME'] or { '' }).trim_space(),
	] {
		if cand != '' && os.is_dir(cand) {
			return cand
		}
	}
	if sr := sdk_root {
		ndk_dir := os.join_path(sr, 'ndk')
		if os.is_dir(ndk_dir) {
			mut entries := os.ls(ndk_dir) or { return none }
			mut versions := []string{}
			for name in entries {
				full := os.join_path(ndk_dir, name)
				if os.is_dir(full) {
					versions << full
				}
			}
			if versions.len > 0 {
				versions.sort()
				return versions[versions.len - 1]
			}
		}
	}
	return none
}

// find_android_adb finds adb on PATH or under sdk_root/platform-tools.
pub fn find_android_adb(sdk_root ?string) ?string {
	if on_path := which_exe('adb') {
		return on_path
	}
	if sr := sdk_root {
		cand := os.join_path(sr, 'platform-tools', 'adb')
		if os.is_file(cand) && os.is_executable(cand) {
			return cand
		}
	}
	return none
}

// find_android_build_tool finds a binary under sdk_root/build-tools/<latest>/.
pub fn find_android_build_tool(sdk_root ?string, tool string) ?string {
	sr := sdk_root or { return none }
	bt_root := os.join_path(sr, 'build-tools')
	if !os.is_dir(bt_root) {
		return none
	}
	mut dirs := os.ls(bt_root) or { return none }
	dirs.sort()
	for i := dirs.len - 1; i >= 0; i-- {
		cand := os.join_path(bt_root, dirs[i], tool)
		if os.is_file(cand) && os.is_executable(cand) {
			return cand
		}
	}
	return none
}

// probe_mobile_environment collects host and mobile toolchain environment metadata.
pub fn probe_mobile_environment(platform_name string, vulpi_dir string, vulpi_bin string, env map[string]string) map[string]json2.Any {
	base_env := collect_environment([], map[string]int{})
	mut env_map := map[string]json2.Any{}
	if edec := json2.decode[json2.Any](json2.encode(base_env)) {
		env_map = edec.as_map()
	}

	sdk_root := find_android_sdk_root(env)
	ndk_root := find_android_ndk_root(sdk_root, env)
	aapt2 := find_android_build_tool(sdk_root, 'aapt2')
	adb := find_android_adb(sdk_root)

	mut cargo_tauri_ver := ?string(none)
	if which_exe('cargo') != none {
		res := run_cmd(['cargo', 'tauri', '--version'],
			env:        env
			use_env:    env.len > 0
			timeout_ms: 10_000
		)
		if res.exit_code == 0 && res.stdout.trim_space() != '' {
			lines := res.stdout.trim_space().split_into_lines()
			if lines.len > 0 {
				cargo_tauri_ver = lines[0]
			}
		}
	}

	mut rust_targets := []json2.Any{}
	if which_exe('rustup') != none {
		res := run_cmd(['rustup', 'target', 'list', '--installed'],
			env:        env
			use_env:    env.len > 0
			timeout_ms: 10_000
		)
		if res.exit_code == 0 {
			for ln in res.stdout.split_into_lines() {
				t := ln.trim_space()
				if t != '' {
					rust_targets << json2.Any(t)
				}
			}
		}
	}

	mut flutter_ver := ?string(none)
	if which_exe('flutter') != none {
		res := run_cmd(['flutter', '--version'], env: env, use_env: env.len > 0, timeout_ms: 20_000)
		if res.exit_code == 0 && res.stdout.trim_space() != '' {
			lines := res.stdout.trim_space().split_into_lines()
			if lines.len > 0 {
				flutter_ver = lines[0]
			}
		}
	}

	mut xcode_ver := ?string(none)
	mut simctl_ver := ?string(none)
	$if macos {
		if which_exe('xcodebuild') != none {
			xcode_ver = probe_cmd_version(['xcodebuild', '-version'])
			if which_exe('xcrun') != none {
				sc_res := run_cmd(['xcrun', 'simctl', 'help'],
					env:        env
					use_env:    env.len > 0
					timeout_ms: 60_000
				)
				if sc_res.exit_code == 0 {
					simctl_ver = 'available'
				}
			}
		}
	}

	opt_str := fn (v ?string) json2.Any {
		if s := v {
			return json2.Any(s)
		}
		return json2.null
	}
	vcli := if vulpi_bin != '' { ?string(vulpi_bin) } else { which_exe('vulpi') }

	env_map['platform'] = json2.Any(platform_name)
	env_map['mobile_toolchains'] = json2.Any({
		'v':                      opt_str(probe_cmd_version(['v', 'version']))
		'vulpi':                  opt_str(git_describe(vulpi_dir))
		'vulpi_cli':              opt_str(vcli)
		'rustc':                  opt_str(probe_cmd_version(['rustc', '--version']))
		'cargo':                  opt_str(probe_cmd_version(['cargo', '--version']))
		'cargo_tauri':            opt_str(cargo_tauri_ver)
		'rust_targets_installed': json2.Any(rust_targets)
		'node':                   opt_str(probe_cmd_version(['node', '--version']))
		'npm':                    opt_str(probe_cmd_version(['npm', '--version']))
		'javac':                  opt_str(probe_cmd_version(['javac', '-version']))
		'gradle':                 opt_str(probe_cmd_version(['gradle', '--version']))
		'android_sdk_root':       opt_str(sdk_root)
		'android_ndk_root':       opt_str(ndk_root)
		'aapt2':                  opt_str(aapt2)
		'adb':                    opt_str(adb)
		'kvm_available':          json2.Any(os.exists('/dev/kvm') && os.is_readable('/dev/kvm')
			&& os.is_writable('/dev/kvm'))
		'flutter':                opt_str(flutter_ver)
		'dart':                   opt_str(probe_cmd_version(['dart', '--version']))
		'xcodebuild':             opt_str(xcode_ver)
		'xcrun':                  opt_str(which_exe('xcrun'))
		'simctl':                 opt_str(simctl_ver)
		'cocoapods':              opt_str(probe_cmd_version(['pod', '--version']))
	})

	if gh_meta := collect_github_actions_metadata(env) {
		if gdec := json2.decode[json2.Any](json2.encode(gh_meta)) {
			env_map['github_actions'] = gdec
		}
	}
	return env_map
}

// make_skipped_mobile_entry constructs a Schema 3.0.0 skipped entry for a mobile framework.
pub fn make_skipped_mobile_entry(fid string, platform_name string, reason string, version ?string, build_command ?string) map[string]json2.Any {
	meta := mobile_framework_meta(fid, platform_name)
	opt_str := fn (v ?string) json2.Any {
		if s := v {
			return json2.Any(s)
		}
		return json2.null
	}
	return {
		'id':                    json2.Any(fid)
		'name':                  json2.Any(meta.name)
		'framework':             json2.Any(fid)
		'platform':              json2.Any(platform_name)
		'version':               opt_str(version)
		'core_language':         json2.Any(meta.core_language)
		'renderer':              json2.Any(meta.renderer)
		'status':                json2.Any('skipped')
		'skip_reason':           json2.Any(reason)
		'build_command':         opt_str(build_command)
		'clean_build_s':         json2.null
		'clean_build_samples_s': json2.Any([]json2.Any{})
		'incremental_rebuild_s': json2.null
		'artifact_path':         json2.null
		'artifact_type':         json2.null
		'artifact_size_bytes':   json2.null
		'artifact_variants':     json2.Any(map[string]json2.Any{})
		'dev_workspace_bytes':   json2.null
		'dev_breakdown_bytes':   json2.null
		'disk_purged_bytes':     json2.Any(0)
		'runtime_status':        json2.Any('skipped')
		'runtime_skip_reason':   json2.Any(reason)
		'cold_launch_ms':        json2.null
		'memory_kib':            json2.null
	}
}

fn ok_mobile_entry(fid string, platform_name string, version ?string, build_command string, clean_build_s f64, incremental_rebuild_s ?f64, artifact_path string, artifact_type string, artifact_size_bytes i64, artifact_variants map[string]i64, disk map[string]json2.Any, disk_purged_bytes i64, runtime_res map[string]json2.Any) map[string]json2.Any {
	meta := mobile_framework_meta(fid, platform_name)
	opt_str := fn (v ?string) json2.Any {
		if s := v {
			return json2.Any(s)
		}
		return json2.null
	}
	opt_f64 := fn (v ?f64) json2.Any {
		if x := v {
			return json2.Any(x)
		}
		return json2.null
	}
	mut vars_any := map[string]json2.Any{}
	for k, v in artifact_variants {
		vars_any[k] = json2.Any(v)
	}
	return {
		'id':                    json2.Any(fid)
		'name':                  json2.Any(meta.name)
		'framework':             json2.Any(fid)
		'platform':              json2.Any(platform_name)
		'version':               opt_str(version)
		'core_language':         json2.Any(meta.core_language)
		'renderer':              json2.Any(meta.renderer)
		'status':                json2.Any('ok')
		'skip_reason':           json2.null
		'build_command':         json2.Any(build_command)
		'clean_build_s':         json2.Any(clean_build_s)
		'clean_build_samples_s': json2.Any([json2.Any(clean_build_s)])
		'incremental_rebuild_s': opt_f64(incremental_rebuild_s)
		'artifact_path':         json2.Any(artifact_path)
		'artifact_type':         json2.Any(artifact_type)
		'artifact_size_bytes':   json2.Any(artifact_size_bytes)
		'artifact_variants':     json2.Any(vars_any)
		'dev_workspace_bytes':   disk['dev_workspace_bytes'] or { json2.null }
		'dev_breakdown_bytes':   disk['dev_breakdown_bytes'] or { json2.null }
		'disk_purged_bytes':     json2.Any(disk_purged_bytes)
		'runtime_status':        runtime_res['runtime_status'] or { json2.Any('skipped') }
		'runtime_skip_reason':   runtime_res['runtime_skip_reason'] or { json2.null }
		'cold_launch_ms':        runtime_res['cold_launch_ms'] or { json2.null }
		'memory_kib':            runtime_res['memory_kib'] or { json2.null }
	}
}

fn measure_android_runtime(apk_path string, package_id string, activity_name string, adb_bin ?string, samples int, env map[string]string, hooks MobileHooks) map[string]json2.Any {
	adb := adb_bin or {
		return {
			'runtime_status':      json2.Any('skipped')
			'runtime_skip_reason': json2.Any('adb not found on PATH')
		}
	}
	dev_res := hooks.run_fn([adb, 'devices'], CmdOpts{
		env:        env
		use_env:    env.len > 0
		timeout_ms: 15_000
	})
	serials := parse_adb_devices(dev_res.stdout)
	if serials.len == 0 {
		kvm_ok := os.exists('/dev/kvm') && os.is_readable('/dev/kvm') && os.is_writable('/dev/kvm')
		reason := if kvm_ok {
			'no booted Android device or emulator detected via adb'
		} else {
			'no booted Android emulator and /dev/kvm unavailable for headless AVD acceleration'
		}
		return {
			'runtime_status':      json2.Any('skipped')
			'runtime_skip_reason': json2.Any(reason)
		}
	}
	serial := serials[0]
	inst := hooks.run_fn([adb, '-s', serial, 'install', '-r', apk_path], CmdOpts{
		env:        env
		use_env:    env.len > 0
		timeout_ms: 120_000
	})
	if inst.exit_code != 0 {
		return {
			'runtime_status':      json2.Any('skipped')
			'runtime_skip_reason': json2.Any('adb install failed: ${format_cmd_error(inst, 240)}')
		}
	}

	mut launch_secs := []f64{}
	mut pss_samples := []int{}
	mut rss_samples := []int{}
	component := '${package_id}/${activity_name}'
	n := if samples > 1 { samples } else { 1 }
	for _ in 0 .. n {
		_ = hooks.run_fn([adb, '-s', serial, 'shell', 'am', 'force-stop', package_id],
			CmdOpts{
				env:        env
				use_env:    env.len > 0
				timeout_ms: 20_000
			})
		start_res := hooks.run_fn([adb, '-s', serial, 'shell', 'am', 'start', '-W', '-n', component],
			CmdOpts{
				env:        env
				use_env:    env.len > 0
				timeout_ms: 60_000
			})
		if t_ms := parse_adb_am_start_total_time_ms(start_res.stdout) {
			if start_res.exit_code == 0 {
				launch_secs << t_ms / 1000.0
			}
		}
		time.sleep(2 * time.second)
		mem_res := hooks.run_fn([adb, '-s', serial, 'shell', 'dumpsys', 'meminfo', package_id],
			CmdOpts{
				env:        env
				use_env:    env.len > 0
				timeout_ms: 30_000
			})
		parsed_mem := parse_adb_dumpsys_meminfo(mem_res.stdout)
		if pk := parsed_mem.pss_kib {
			pss_samples << pk
		}
		if rk := parsed_mem.rss_kib {
			rss_samples << rk
		}
	}
	if launch_secs.len == 0 {
		return {
			'runtime_status':      json2.Any('skipped')
			'runtime_skip_reason': json2.Any('adb am start -W did not return TotalTime')
		}
	}
	mut max_pss := ?int(none)
	if pss_samples.len > 0 {
		mut p := pss_samples[0]
		for v in pss_samples {
			if v > p {
				p = v
			}
		}
		max_pss = p
	}
	mut max_rss := ?int(none)
	if rss_samples.len > 0 {
		mut r := rss_samples[0]
		for v in rss_samples {
			if v > r {
				r = v
			}
		}
		max_rss = r
	}
	mut pss_arr := []json2.Any{}
	for v in pss_samples {
		pss_arr << json2.Any(v)
	}
	mut rss_arr := []json2.Any{}
	for v in rss_samples {
		rss_arr << json2.Any(v)
	}
	mut cold_any := json2.Any(json2.null)
	if ldec := json2.decode[json2.Any](json2.encode(summarize_latencies(launch_secs))) {
		cold_any = ldec
	}
	return {
		'runtime_status':      json2.Any('ok')
		'runtime_skip_reason': json2.null
		'cold_launch_ms':      cold_any
		'memory_kib':          json2.Any({
			'method':          json2.Any('adb_dumpsys_meminfo')
			'pss_kib':         if p := max_pss { json2.Any(p) } else { json2.null }
			'rss_kib':         if r := max_rss { json2.Any(r) } else { json2.null }
			'pss_samples_kib': json2.Any(pss_arr)
			'rss_samples_kib': json2.Any(rss_arr)
		})
	}
}

fn measure_ios_simulator_runtime(app_bundle string, bundle_id string, samples int, env map[string]string, hooks MobileHooks) map[string]json2.Any {
	$if !macos {
		return {
			'runtime_status':      json2.Any('skipped')
			'runtime_skip_reason': json2.Any('iOS Simulator runtime requires macOS with xcrun simctl')
		}
	}
	if hooks.which_fn('xcrun') == none {
		return {
			'runtime_status':      json2.Any('skipped')
			'runtime_skip_reason': json2.Any('iOS Simulator runtime requires macOS with xcrun simctl')
		}
	}
	rt_res := hooks.run_fn(['xcrun', 'simctl', 'list', '-j', 'runtimes'], CmdOpts{
		env:        env
		use_env:    env.len > 0
		timeout_ms: 60_000
	})
	dev_res := hooks.run_fn(['xcrun', 'simctl', 'list', '-j', 'devices', 'available'],
		CmdOpts{
			env:        env
			use_env:    env.len > 0
			timeout_ms: 60_000
		})
	udid := select_ios_simulator_udid(rt_res.stdout, dev_res.stdout) or {
		return {
			'runtime_status':      json2.Any('skipped')
			'runtime_skip_reason': json2.Any('no available iOS Simulator device/runtime found')
		}
	}
	_ = hooks.run_fn(['xcrun', 'simctl', 'boot', udid], CmdOpts{
		env:        env
		use_env:    env.len > 0
		timeout_ms: 60_000
	})
	defer {
		_ = hooks.run_fn(['xcrun', 'simctl', 'shutdown', udid], CmdOpts{
			env:        env
			use_env:    env.len > 0
			timeout_ms: 30_000
		})
	}
	boot_status := hooks.run_fn(['xcrun', 'simctl', 'bootstatus', udid, '-b'], CmdOpts{
		env:        env
		use_env:    env.len > 0
		timeout_ms: 180_000
	})
	if boot_status.exit_code != 0 {
		return {
			'runtime_status':      json2.Any('skipped')
			'runtime_skip_reason': json2.Any('iOS Simulator failed to boot: ${format_cmd_error(boot_status, 240)}')
		}
	}
	inst := hooks.run_fn(['xcrun', 'simctl', 'install', udid, app_bundle], CmdOpts{
		env:        env
		use_env:    env.len > 0
		timeout_ms: 120_000
	})
	if inst.exit_code != 0 {
		return {
			'runtime_status':      json2.Any('skipped')
			'runtime_skip_reason': json2.Any('simctl install failed: ${format_cmd_error(inst, 240)}')
		}
	}

	mut launch_secs := []f64{}
	mut rss_samples := []int{}
	mut footprint_samples := []int{}
	n := if samples > 1 { samples } else { 1 }
	for _ in 0 .. n {
		_ = hooks.run_fn(['xcrun', 'simctl', 'terminate', udid, bundle_id], CmdOpts{
			env:        env
			use_env:    env.len > 0
			timeout_ms: 20_000
		})
		dt, lres := hooks.timed_fn(['xcrun', 'simctl', 'launch', udid, bundle_id], CmdOpts{
			env:        env
			use_env:    env.len > 0
			timeout_ms: 45_000
		})
		if lres.exit_code == 0 {
			launch_secs << dt
			if pid := parse_simctl_launch_pid(lres.stdout) {
				time.sleep(2 * time.second)
				snap := collect_macos_process_tree(pid)
				if rk := snap.total_rss_kb {
					rss_samples << rk
				}
				if pk := snap.total_pss_kb {
					footprint_samples << pk
				}
			}
		}
		_ = hooks.run_fn(['xcrun', 'simctl', 'terminate', udid, bundle_id], CmdOpts{
			env:        env
			use_env:    env.len > 0
			timeout_ms: 20_000
		})
	}
	if launch_secs.len == 0 {
		return {
			'runtime_status':      json2.Any('skipped')
			'runtime_skip_reason': json2.Any('xcrun simctl launch failed for all samples')
		}
	}
	mut max_fp := ?int(none)
	if footprint_samples.len > 0 {
		mut m := footprint_samples[0]
		for v in footprint_samples {
			if v > m {
				m = v
			}
		}
		max_fp = m
	}
	mut max_rss := ?int(none)
	if rss_samples.len > 0 {
		mut m := rss_samples[0]
		for v in rss_samples {
			if v > m {
				m = v
			}
		}
		max_rss = m
	}
	mut fp_arr := []json2.Any{}
	for v in footprint_samples {
		fp_arr << json2.Any(v)
	}
	mut rss_arr := []json2.Any{}
	for v in rss_samples {
		rss_arr << json2.Any(v)
	}
	mut cold_any := json2.Any(json2.null)
	if ldec := json2.decode[json2.Any](json2.encode(summarize_latencies(launch_secs))) {
		cold_any = ldec
	}
	return {
		'runtime_status':      json2.Any('ok')
		'runtime_skip_reason': json2.null
		'cold_launch_ms':      cold_any
		'memory_kib':          json2.Any({
			'method':                json2.Any('macos_simctl_ps_footprint')
			'footprint_kib':         if f := max_fp { json2.Any(f) } else { json2.null }
			'rss_kib':               if r := max_rss { json2.Any(r) } else { json2.null }
			'footprint_samples_kib': json2.Any(fp_arr)
			'rss_samples_kib':       json2.Any(rss_arr)
		})
	}
}

fn find_first_matching(root string, exts []string, prefer_substr string, include_dirs bool) ?string {
	mut all := []string{}
	for p in walk_paths(root, include_dirs) {
		for ext in exts {
			if p.ends_with(ext) {
				all << p
				break
			}
		}
	}
	if all.len == 0 {
		return none
	}
	if prefer_substr != '' {
		for p in all {
			if p.contains(prefer_substr) {
				return p
			}
		}
	}
	return all[0]
}

// bench_vulpi_mobile benchmarks Vulpi mobile app build, disk usage, purge, and runtime.
pub fn bench_vulpi_mobile(platform_name string, work_dir string, vulpi_dir ?string, vulpi_bin string, env map[string]string, samples int, hooks MobileHooks) map[string]json2.Any {
	fid := 'vulpi'
	vdir := vulpi_dir or { '' }
	version := if vdir != '' { git_describe(vdir) } else { none }
	if hooks.which_fn('v') == none {
		return make_skipped_mobile_entry(fid, platform_name, 'missing toolchain: v', version,
			none)
	}
	if vdir == '' && vulpi_bin == '' {
		return make_skipped_mobile_entry(fid, platform_name, 'vulpi checkout not found (set --vulpi-dir or VULPI_DIR)',
			version, none)
	}

	sdk_root := hooks.find_sdk_fn(env)
	ndk_root := hooks.find_ndk_fn(sdk_root, env)
	if platform_name == 'android' {
		if sdk_root == none || ndk_root == none || find_android_build_tool(sdk_root, 'aapt2') == none
			|| hooks.which_fn('javac') == none {
			return make_skipped_mobile_entry(fid, platform_name, 'missing Android SDK/NDK/build-tools/javac',
				version, none)
		}
	} else {
		is_mac := $if macos { true } $else { false }
		if !is_mac || hooks.which_fn('xcrun') == none {
			return make_skipped_mobile_entry(fid, platform_name, 'iOS build requires macOS with Xcode xcrun',
				version, none)
		}
	}

	ws := os.join_path(work_dir, 'vulpi')
	copy_dir_recursive(os.join_path(mobile_apps_dir, 'vulpi'), ws) or {
		return make_skipped_mobile_entry(fid, platform_name, 'failed to copy workspace: ${err}',
			version, none)
	}
	vmodules_dir := os.join_path(work_dir, 'vulpi-vmodules')
	vtmp_dir := os.join_path(work_dir, 'vulpi-vtmp')
	vcache_dir := os.join_path(work_dir, 'vulpi-vcache')
	os.mkdir_all(vmodules_dir) or {}
	os.mkdir_all(vtmp_dir) or {}
	os.mkdir_all(vcache_dir) or {}
	if vdir != '' {
		link := os.join_path(vmodules_dir, 'vulpi')
		if os.is_link(link) || os.exists(link) {
			os.rm(link) or {}
		}
		os.symlink(vdir, link) or {}
	}

	mut build_env := env.clone()
	build_env['VMODULES'] = vmodules_dir
	build_env['VTMP'] = vtmp_dir
	build_env['VCACHE'] = vcache_dir
	if sr := sdk_root {
		if (build_env['ANDROID_SDK_ROOT'] or { '' }) == '' {
			build_env['ANDROID_SDK_ROOT'] = sr
		}
		if (build_env['ANDROID_HOME'] or { '' }) == '' {
			build_env['ANDROID_HOME'] = sr
		}
	}
	if nr := ndk_root {
		if (build_env['ANDROID_NDK_ROOT'] or { '' }) == '' {
			build_env['ANDROID_NDK_ROOT'] = nr
		}
	}

	cli_bin := resolve_vulpi_cli(if vdir != '' { vdir } else { repo_root }, work_dir,
		build_env, vulpi_bin, hooks.run_fn) or {
		purged := purge_framework_caches(ws, [vmodules_dir, vtmp_dir, vcache_dir], intermediate_cache_dir_names[..],
			true)
		mut entry := make_skipped_mobile_entry(fid, platform_name, err.msg(), version, none)
		entry['disk_purged_bytes'] = json2.Any(purged)
		return entry
	}

	fmt := if platform_name == 'android' { 'apk' } else { 'ios-app' }
	build_cmd := [cli_bin, 'bundle', '--format', fmt, '.']
	build_cmd_str := 'vulpi bundle --format ${fmt} .'

	clean_s, res := hooks.timed_fn(build_cmd, CmdOpts{
		cwd:        ws
		env:        build_env
		use_env:    true
		timeout_ms: 900_000
	})
	if res.exit_code != 0 {
		purged := purge_framework_caches(ws, [vmodules_dir, vtmp_dir, vcache_dir], intermediate_cache_dir_names[..],
			true)
		mut entry := make_skipped_mobile_entry(fid, platform_name, 'vulpi mobile build failed: ${format_cmd_error(res, 400)}',
			version, build_cmd_str)
		entry['disk_purged_bytes'] = json2.Any(purged)
		return entry
	}

	disk := measure_mobile_workspace_disk_usage(ws, ['target', '.gradle', 'build', 'DerivedData',
		'.cxx', 'gen'], ['Pods', '.dart_tool'], [vtmp_dir, vcache_dir])

	mut inc_s := ?f64(none)
	main_v := os.join_path(ws, 'main.v')
	if orig := begin_touched_comment(main_v, '// bench incremental touch') {
		t_inc, inc_res := hooks.timed_fn(build_cmd, CmdOpts{
			cwd:        ws
			env:        build_env
			use_env:    true
			timeout_ms: 900_000
		})
		restore_touched_file(main_v, orig)
		if inc_res.exit_code == 0 {
			inc_s = round_n(t_inc, 3)
		}
	}

	mut variants := map[string]i64{}
	mut art := ''
	mut art_type := ''
	mut art_bytes := i64(0)
	mut runtime_res := map[string]json2.Any{}

	if platform_name == 'android' {
		art_found := find_first_matching(os.join_path(ws, 'target', 'mobile', 'android'),
			['.apk'], '-release.apk', false) or {
			purged := purge_framework_caches(ws, [vmodules_dir, vtmp_dir, vcache_dir],
				intermediate_cache_dir_names[..], true)
			mut entry := make_skipped_mobile_entry(fid, platform_name, 'vulpi APK output not found after build',
				version, build_cmd_str)
			entry['disk_purged_bytes'] = json2.Any(purged)
			return entry
		}
		art = art_found
		art_type = 'apk'
		art_bytes = bundle_size_bytes(art)
		variants['apk_arm64_v8a'] = art_bytes
		runtime_res = measure_android_runtime(art, 'dev.vulpi.mobilebench', 'dev.vulpi.runtime.VulpiActivity',
			find_android_adb(sdk_root), samples, build_env, hooks)
	} else {
		art_found := find_first_matching(os.join_path(ws, 'target', 'mobile', 'ios-sim'),
			['.app'], '', true) or {
			purged := purge_framework_caches(ws, [vmodules_dir, vtmp_dir, vcache_dir],
				intermediate_cache_dir_names[..], true)
			mut entry := make_skipped_mobile_entry(fid, platform_name, 'vulpi .app output not found after build',
				version, build_cmd_str)
			entry['disk_purged_bytes'] = json2.Any(purged)
			return entry
		}
		art = art_found
		art_type = 'app'
		art_bytes = bundle_size_bytes(art)
		variants['ios_sim_app'] = art_bytes
		ipa_res := hooks.run_fn([cli_bin, 'bundle', '--format', 'ipa', '.'], CmdOpts{
			cwd:        ws
			env:        build_env
			use_env:    true
			timeout_ms: 600_000
		})
		if ipa_res.exit_code == 0 {
			if ipa_art := find_first_matching(os.join_path(ws, 'target', 'mobile', 'ios'),
				['.ipa'], '', false)
			{
				variants['ipa_unsigned'] = bundle_size_bytes(ipa_art)
			}
		}
		runtime_res = measure_ios_simulator_runtime(art, 'dev.vulpi.mobilebench', samples,
			build_env, hooks)
	}

	purged := purge_framework_caches(ws, [vmodules_dir, vtmp_dir, vcache_dir], intermediate_cache_dir_names[..],
		true)
	return ok_mobile_entry(fid, platform_name, version, build_cmd_str, round_n(clean_s,
		3), inc_s, os.base(art), art_type, art_bytes, variants, disk, purged, runtime_res)
}

fn bench_tauri_mobile(platform_name string, work_dir string, env map[string]string, samples int, hooks MobileHooks) map[string]json2.Any {
	fid := 'tauri'
	if hooks.which_fn('cargo') == none || hooks.which_fn('rustc') == none {
		return make_skipped_mobile_entry(fid, platform_name, 'missing Rust toolchain (cargo/rustc)',
			none, none)
	}
	tauri_ver_res := hooks.run_fn(['cargo', 'tauri', '--version'], CmdOpts{
		env:        env
		use_env:    env.len > 0
		timeout_ms: 15_000
	})
	if tauri_ver_res.exit_code != 0 {
		return make_skipped_mobile_entry(fid, platform_name, 'missing Tauri v2 CLI (`cargo tauri`)',
			none, none)
	}
	ver_lines := tauri_ver_res.stdout.trim_space().split_into_lines()
	version := if ver_lines.len > 0 { ?string(ver_lines[0]) } else { none }

	sdk_root := hooks.find_sdk_fn(env)
	ndk_root := hooks.find_ndk_fn(sdk_root, env)
	if platform_name == 'android' {
		if sdk_root == none || ndk_root == none || hooks.which_fn('javac') == none {
			return make_skipped_mobile_entry(fid, platform_name, 'missing Android SDK/NDK/javac',
				version, none)
		}
	} else {
		is_mac := $if macos { true } $else { false }
		if !is_mac || hooks.which_fn('xcodebuild') == none {
			return make_skipped_mobile_entry(fid, platform_name, 'iOS build requires macOS with Xcode',
				version, none)
		}
	}

	ws := os.join_path(work_dir, 'tauri')
	copy_dir_recursive(os.join_path(mobile_apps_dir, 'tauri'), ws) or {
		return make_skipped_mobile_entry(fid, platform_name, 'failed to copy workspace: ${err}',
			version, none)
	}
	gradle_home := os.join_path(work_dir, 'tauri-gradle-home')
	mut build_env := env.clone()
	build_env['CARGO_TARGET_DIR'] = os.join_path(ws, 'target')
	build_env['GRADLE_USER_HOME'] = gradle_home
	if sr := sdk_root {
		if (build_env['ANDROID_SDK_ROOT'] or { '' }) == '' {
			build_env['ANDROID_SDK_ROOT'] = sr
		}
		if (build_env['ANDROID_HOME'] or { '' }) == '' {
			build_env['ANDROID_HOME'] = sr
		}
	}
	if nr := ndk_root {
		if (build_env['ANDROID_NDK_ROOT'] or { '' }) == '' {
			build_env['ANDROID_NDK_ROOT'] = nr
		}
		if (build_env['NDK_HOME'] or { '' }) == '' {
			build_env['NDK_HOME'] = nr
		}
	}

	init_sub := if platform_name == 'android' { 'android' } else { 'ios' }
	init_res := hooks.run_fn(['cargo', 'tauri', init_sub, 'init', '--ci'], CmdOpts{
		cwd:        ws
		env:        build_env
		use_env:    true
		timeout_ms: 600_000
	})
	if init_res.exit_code != 0 {
		purged := purge_framework_caches(ws, [gradle_home], intermediate_cache_dir_names[..],
			true)
		mut entry := make_skipped_mobile_entry(fid, platform_name, 'cargo tauri ${init_sub} init failed: ${format_cmd_error(init_res, 350)}',
			version, none)
		entry['disk_purged_bytes'] = json2.Any(purged)
		return entry
	}

	mut build_cmd := if platform_name == 'android' {
		['cargo', 'tauri', 'android', 'build', '--apk', '--ci', '--target', 'aarch64']
	} else {
		['cargo', 'tauri', 'ios', 'build', '--ci']
	}
	mut build_cmd_str := if platform_name == 'android' {
		'cargo tauri android build --apk --ci --target aarch64'
	} else {
		'cargo tauri ios build --ci'
	}

	mut clean_s, mut res := hooks.timed_fn(build_cmd, CmdOpts{
		cwd:        ws
		env:        build_env
		use_env:    true
		timeout_ms: 1_800_000
	})
	if platform_name == 'ios' && res.exit_code != 0 {
		if xcodeproj := find_first_matching(os.join_path(ws, 'gen', 'apple'), ['.xcodeproj'],
			'', true)
		{
			scheme := discover_xcode_scheme(xcodeproj, build_env, hooks.run_fn)
			xc_cmd := ['xcodebuild', '-project', xcodeproj, '-scheme', scheme, '-sdk', 'iphonesimulator',
				'-configuration', 'Release', '-derivedDataPath', os.join_path(ws, 'DerivedData'),
				'CODE_SIGNING_ALLOWED=NO', 'build']
			build_cmd = xc_cmd.clone()
			build_cmd_str = 'xcodebuild -project ${os.base(xcodeproj)} -scheme ${scheme} -sdk iphonesimulator -configuration Release build'
			clean_s, res = hooks.timed_fn(xc_cmd, CmdOpts{
				cwd:        ws
				env:        build_env
				use_env:    true
				timeout_ms: 1_800_000
			})
		}
	}

	if res.exit_code != 0 {
		purged := purge_framework_caches(ws, [gradle_home], intermediate_cache_dir_names[..],
			true)
		mut entry := make_skipped_mobile_entry(fid, platform_name, 'tauri mobile build failed: ${format_cmd_error(res, 350)}',
			version, build_cmd_str)
		entry['disk_purged_bytes'] = json2.Any(purged)
		return entry
	}

	disk := measure_mobile_workspace_disk_usage(ws, ['target', '.gradle', 'build', 'DerivedData',
		'.cxx', 'gen'], ['Pods', '.dart_tool'], [gradle_home])

	mut inc_s := ?f64(none)
	lib_rs := os.join_path(ws, 'src', 'lib.rs')
	if orig := begin_touched_comment(lib_rs, '// bench incremental touch') {
		t_inc, inc_res := hooks.timed_fn(build_cmd, CmdOpts{
			cwd:        ws
			env:        build_env
			use_env:    true
			timeout_ms: 1_200_000
		})
		restore_touched_file(lib_rs, orig)
		if inc_res.exit_code == 0 {
			inc_s = round_n(t_inc, 3)
		}
	}

	mut variants := map[string]i64{}
	mut art := ''
	mut art_type := if platform_name == 'android' { 'apk' } else { 'app' }
	mut art_bytes := i64(0)
	mut runtime_res := map[string]json2.Any{}

	if platform_name == 'android' {
		art = find_first_matching(os.join_path(ws, 'gen', 'android', 'app', 'build',
			'outputs', 'apk'), ['.apk'], 'release', false) or {
			purged := purge_framework_caches(ws, [gradle_home], intermediate_cache_dir_names[..],
				true)
			mut entry := make_skipped_mobile_entry(fid, platform_name, 'Tauri Android APK output not found after build',
				version, build_cmd_str)
			entry['disk_purged_bytes'] = json2.Any(purged)
			return entry
		}
		art_bytes = bundle_size_bytes(art)
		variants['apk_arm64_v8a'] = art_bytes
		runtime_res = measure_android_runtime(art, 'dev.vulpi.mobilebench.tauri', '.MainActivity',
			find_android_adb(sdk_root), samples, build_env, hooks)
	} else {
		art = find_first_matching(os.join_path(ws, 'DerivedData'), ['.app'], 'Release-iphonesimulator',
			true) or {
			find_first_matching(os.join_path(ws, 'gen', 'apple'), ['.app', '.ipa'], '',
				true) or {
				purged := purge_framework_caches(ws, [gradle_home], intermediate_cache_dir_names[..],
					true)
				mut entry := make_skipped_mobile_entry(fid, platform_name, 'Tauri iOS .app/.ipa output not found after build',
					version, build_cmd_str)
				entry['disk_purged_bytes'] = json2.Any(purged)
				return entry
			}
		}
		art_type = if art.ends_with('.ipa') { 'ipa' } else { 'app' }
		art_bytes = bundle_size_bytes(art)
		variants[if art_type == 'app' { 'ios_sim_app' } else { 'ipa_unsigned' }] = art_bytes
		runtime_res = if art_type == 'app' {
			measure_ios_simulator_runtime(art, 'dev.vulpi.mobilebench.tauri', samples,
				build_env, hooks)
		} else {
			{
				'runtime_status':      json2.Any('skipped')
				'runtime_skip_reason': json2.Any('device .ipa cannot launch on simulator')
			}
		}
	}

	purged := purge_framework_caches(ws, [gradle_home], intermediate_cache_dir_names[..],
		true)
	return ok_mobile_entry(fid, platform_name, version, build_cmd_str, round_n(clean_s,
		3), inc_s, os.base(art), art_type, art_bytes, variants, disk, purged, runtime_res)
}

fn bench_capacitor_mobile(platform_name string, work_dir string, env map[string]string, samples int, hooks MobileHooks) map[string]json2.Any {
	fid := 'capacitor'
	if hooks.which_fn('node') == none || hooks.which_fn('npm') == none
		|| hooks.which_fn('npx') == none {
		return make_skipped_mobile_entry(fid, platform_name, 'missing Node.js / npm / npx',
			none, none)
	}
	sdk_root := hooks.find_sdk_fn(env)
	if platform_name == 'android' {
		if sdk_root == none || hooks.which_fn('javac') == none {
			return make_skipped_mobile_entry(fid, platform_name, 'missing Android SDK or javac',
				none, none)
		}
	} else {
		is_mac := $if macos { true } $else { false }
		if !is_mac || hooks.which_fn('xcodebuild') == none {
			return make_skipped_mobile_entry(fid, platform_name, 'iOS build requires macOS with Xcode',
				none, none)
		}
	}

	ws := os.join_path(work_dir, 'capacitor')
	copy_dir_recursive(os.join_path(mobile_apps_dir, 'capacitor'), ws) or {
		return make_skipped_mobile_entry(fid, platform_name, 'failed to copy workspace: ${err}',
			none, none)
	}
	gradle_home := os.join_path(work_dir, 'cap-gradle-home')
	mut build_env := env.clone()
	build_env['GRADLE_USER_HOME'] = gradle_home
	if sr := sdk_root {
		if (build_env['ANDROID_SDK_ROOT'] or { '' }) == '' {
			build_env['ANDROID_SDK_ROOT'] = sr
		}
		if (build_env['ANDROID_HOME'] or { '' }) == '' {
			build_env['ANDROID_HOME'] = sr
		}
	}

	npm_res := hooks.run_fn(['npm', 'install', '--no-audit', '--no-fund'], CmdOpts{
		cwd:        ws
		env:        build_env
		use_env:    true
		timeout_ms: 600_000
	})
	if npm_res.exit_code != 0 {
		purged := purge_framework_caches(ws, [gradle_home], intermediate_cache_dir_names[..],
			true)
		mut entry := make_skipped_mobile_entry(fid, platform_name, 'npm install failed: ${format_cmd_error(npm_res, 350)}',
			none, none)
		entry['disk_purged_bytes'] = json2.Any(purged)
		return entry
	}

	mut cap_ver := ?string(none)
	pkg_json := os.join_path(ws, 'node_modules', '@capacitor', 'core', 'package.json')
	if os.is_file(pkg_json) {
		if txt := os.read_file(pkg_json) {
			if dec := json2.decode[json2.Any](txt) {
				if v := dec.as_map()['version'] {
					cap_ver = v.str()
				}
			}
		}
	}

	add_res := hooks.run_fn(['npx', 'cap', 'add', platform_name], CmdOpts{
		cwd:        ws
		env:        build_env
		use_env:    true
		timeout_ms: 300_000
	})
	if add_res.exit_code != 0 {
		purged := purge_framework_caches(ws, [gradle_home], intermediate_cache_dir_names[..],
			true)
		mut entry := make_skipped_mobile_entry(fid, platform_name, 'npx cap add ${platform_name} failed: ${format_cmd_error(add_res, 350)}',
			cap_ver, none)
		entry['disk_purged_bytes'] = json2.Any(purged)
		return entry
	}

	build_cmd := if platform_name == 'android' {
		['./gradlew', 'assembleRelease', '--no-daemon']
	} else {
		['xcodebuild', '-workspace', os.join_path(ws, 'ios', 'App', 'App.xcworkspace'), '-scheme',
			'App', '-sdk', 'iphonesimulator', '-configuration', 'Release', '-derivedDataPath',
			os.join_path(ws, 'DerivedData'), 'CODE_SIGNING_ALLOWED=NO', 'build']
	}
	build_cwd := if platform_name == 'android' { os.join_path(ws, 'android') } else { ws }
	build_cmd_str := if platform_name == 'android' {
		'npx cap sync android && ./gradlew assembleRelease --no-daemon'
	} else {
		'npx cap sync ios && xcodebuild -workspace App.xcworkspace -scheme App -sdk iphonesimulator -configuration Release build'
	}

	clean_s, res := hooks.timed_fn(build_cmd, CmdOpts{
		cwd:        build_cwd
		env:        build_env
		use_env:    true
		timeout_ms: 1_200_000
	})
	if res.exit_code != 0 {
		purged := purge_framework_caches(ws, [gradle_home], intermediate_cache_dir_names[..],
			true)
		mut entry := make_skipped_mobile_entry(fid, platform_name, 'capacitor build failed: ${format_cmd_error(res, 350)}',
			cap_ver, build_cmd_str)
		entry['disk_purged_bytes'] = json2.Any(purged)
		return entry
	}

	disk := measure_mobile_workspace_disk_usage(ws, ['target', '.gradle', 'build', 'DerivedData',
		'.cxx', 'gen'], ['Pods', '.dart_tool'], [gradle_home])

	mut inc_s := ?f64(none)
	index_html := os.join_path(ws, 'www', 'index.html')
	if orig := begin_touched_comment(index_html, '<!-- bench incremental touch -->') {
		_ = hooks.run_fn(['npx', 'cap', 'copy', platform_name], CmdOpts{
			cwd:        ws
			env:        build_env
			use_env:    true
			timeout_ms: 180_000
		})
		t_inc, inc_res := hooks.timed_fn(build_cmd, CmdOpts{
			cwd:        build_cwd
			env:        build_env
			use_env:    true
			timeout_ms: 1_200_000
		})
		restore_touched_file(index_html, orig)
		if inc_res.exit_code == 0 {
			inc_s = round_n(t_inc, 3)
		}
	}

	mut variants := map[string]i64{}
	mut art := ''
	mut art_type := if platform_name == 'android' { 'apk' } else { 'app' }
	mut art_bytes := i64(0)
	mut runtime_res := map[string]json2.Any{}

	if platform_name == 'android' {
		art = find_first_matching(os.join_path(ws, 'android', 'app', 'build', 'outputs',
			'apk', 'release'), ['.apk'], '', false) or {
			purged := purge_framework_caches(ws, [gradle_home], intermediate_cache_dir_names[..],
				true)
			mut entry := make_skipped_mobile_entry(fid, platform_name, 'Capacitor release APK not found',
				cap_ver, build_cmd_str)
			entry['disk_purged_bytes'] = json2.Any(purged)
			return entry
		}
		art_bytes = bundle_size_bytes(art)
		variants['apk_universal'] = art_bytes
		runtime_res = measure_android_runtime(art, 'dev.vulpi.mobilebench.capacitor',
			'.MainActivity', find_android_adb(sdk_root), samples, build_env, hooks)
	} else {
		art = find_first_matching(os.join_path(ws, 'DerivedData'), ['.app'], 'Release-iphonesimulator',
			true) or {
			purged := purge_framework_caches(ws, [gradle_home], intermediate_cache_dir_names[..],
				true)
			mut entry := make_skipped_mobile_entry(fid, platform_name, 'Capacitor iOS Simulator .app not found',
				cap_ver, build_cmd_str)
			entry['disk_purged_bytes'] = json2.Any(purged)
			return entry
		}
		art_bytes = bundle_size_bytes(art)
		variants['ios_sim_app'] = art_bytes
		runtime_res = measure_ios_simulator_runtime(art, 'dev.vulpi.mobilebench.capacitor',
			samples, build_env, hooks)
	}

	purged := purge_framework_caches(ws, [gradle_home], intermediate_cache_dir_names[..],
		true)
	return ok_mobile_entry(fid, platform_name, cap_ver, build_cmd_str, round_n(clean_s,
		3), inc_s, os.base(art), art_type, art_bytes, variants, disk, purged, runtime_res)
}

fn bench_react_native_mobile(platform_name string, work_dir string, env map[string]string, samples int, hooks MobileHooks) map[string]json2.Any {
	fid := 'react-native'
	if hooks.which_fn('node') == none || hooks.which_fn('npm') == none
		|| hooks.which_fn('npx') == none {
		return make_skipped_mobile_entry(fid, platform_name, 'missing Node.js / npm / npx',
			none, none)
	}
	sdk_root := hooks.find_sdk_fn(env)
	ndk_root := hooks.find_ndk_fn(sdk_root, env)
	if platform_name == 'android' {
		if sdk_root == none || hooks.which_fn('javac') == none {
			return make_skipped_mobile_entry(fid, platform_name, 'missing Android SDK or javac',
				none, none)
		}
	} else {
		is_mac := $if macos { true } $else { false }
		if !is_mac || hooks.which_fn('xcodebuild') == none || hooks.which_fn('pod') == none {
			return make_skipped_mobile_entry(fid, platform_name, 'React Native iOS build requires macOS with Xcode and CocoaPods',
				none, none)
		}
	}

	ws := os.join_path(work_dir, 'react-native')
	gradle_home := os.join_path(work_dir, 'rn-gradle-home')
	mut build_env := env.clone()
	build_env['GRADLE_USER_HOME'] = gradle_home
	if sr := sdk_root {
		if (build_env['ANDROID_SDK_ROOT'] or { '' }) == '' {
			build_env['ANDROID_SDK_ROOT'] = sr
		}
		if (build_env['ANDROID_HOME'] or { '' }) == '' {
			build_env['ANDROID_HOME'] = sr
		}
	}
	if nr := ndk_root {
		if (build_env['ANDROID_NDK_ROOT'] or { '' }) == '' {
			build_env['ANDROID_NDK_ROOT'] = nr
		}
	}

	init_res := hooks.run_fn(['npx', '--yes', '@react-native-community/cli', 'init',
		'VulpiMobileBenchRN', '--skip-git-init', '--skip-install', '--directory', ws],
		CmdOpts{
			cwd:        work_dir
			env:        build_env
			use_env:    true
			timeout_ms: 600_000
		})
	if init_res.exit_code != 0 || !os.exists(ws) {
		purged := purge_framework_caches(ws, [gradle_home], intermediate_cache_dir_names[..],
			true)
		mut entry := make_skipped_mobile_entry(fid, platform_name, 'React Native native template init failed: ${format_cmd_error(init_res, 350)}',
			none, none)
		entry['disk_purged_bytes'] = json2.Any(purged)
		return entry
	}

	for fname in ['App.js', 'index.js', 'app.json'] {
		src := os.join_path(mobile_apps_dir, 'react-native', fname)
		if os.is_file(src) {
			os.cp(src, os.join_path(ws, fname)) or {}
		}
	}
	app_tsx := os.join_path(ws, 'App.tsx')
	if os.exists(app_tsx) {
		os.rm(app_tsx) or {}
	}

	npm_res := hooks.run_fn(['npm', 'install', '--no-audit', '--no-fund'], CmdOpts{
		cwd:        ws
		env:        build_env
		use_env:    true
		timeout_ms: 900_000
	})
	if npm_res.exit_code != 0 {
		purged := purge_framework_caches(ws, [gradle_home], intermediate_cache_dir_names[..],
			true)
		mut entry := make_skipped_mobile_entry(fid, platform_name, 'npm install failed: ${format_cmd_error(npm_res, 350)}',
			none, none)
		entry['disk_purged_bytes'] = json2.Any(purged)
		return entry
	}

	mut rn_ver := ?string(none)
	rn_pkg := os.join_path(ws, 'node_modules', 'react-native', 'package.json')
	if os.is_file(rn_pkg) {
		if txt := os.read_file(rn_pkg) {
			if dec := json2.decode[json2.Any](txt) {
				if v := dec.as_map()['version'] {
					rn_ver = v.str()
				}
			}
		}
	}

	mut build_cmd := []string{}
	mut build_cwd := ''
	mut build_cmd_str := ''
	if platform_name == 'android' {
		build_cmd = ['./gradlew', 'assembleRelease', '--no-daemon']
		build_cwd = os.join_path(ws, 'android')
		build_cmd_str = './gradlew assembleRelease --no-daemon'
	} else {
		pod_res := hooks.run_fn(['pod', 'install'], CmdOpts{
			cwd:        os.join_path(ws, 'ios')
			env:        build_env
			use_env:    true
			timeout_ms: 900_000
		})
		if pod_res.exit_code != 0 {
			purged := purge_framework_caches(ws, [gradle_home], intermediate_cache_dir_names[..],
				true)
			mut entry := make_skipped_mobile_entry(fid, platform_name, 'pod install failed: ${format_cmd_error(pod_res, 350)}',
				rn_ver, none)
			entry['disk_purged_bytes'] = json2.Any(purged)
			return entry
		}
		build_cmd = ['xcodebuild', '-workspace',
			os.join_path(ws, 'ios', 'VulpiMobileBenchRN.xcworkspace'), '-scheme', 'VulpiMobileBenchRN',
			'-sdk', 'iphonesimulator', '-configuration', 'Release', '-derivedDataPath',
			os.join_path(ws, 'DerivedData'), 'CODE_SIGNING_ALLOWED=NO', 'build']
		build_cwd = ws
		build_cmd_str = 'xcodebuild -workspace VulpiMobileBenchRN.xcworkspace -scheme VulpiMobileBenchRN -sdk iphonesimulator -configuration Release build'
	}

	clean_s, res := hooks.timed_fn(build_cmd, CmdOpts{
		cwd:        build_cwd
		env:        build_env
		use_env:    true
		timeout_ms: 1_800_000
	})
	if res.exit_code != 0 {
		purged := purge_framework_caches(ws, [gradle_home], intermediate_cache_dir_names[..],
			true)
		mut entry := make_skipped_mobile_entry(fid, platform_name, 'React Native build failed: ${format_cmd_error(res, 350)}',
			rn_ver, build_cmd_str)
		entry['disk_purged_bytes'] = json2.Any(purged)
		return entry
	}

	disk := measure_mobile_workspace_disk_usage(ws, ['target', '.gradle', 'build', 'DerivedData',
		'.cxx', 'gen'], ['Pods', '.dart_tool'], [gradle_home])

	mut inc_s := ?f64(none)
	app_js := os.join_path(ws, 'App.js')
	if orig := begin_touched_comment(app_js, '// bench incremental touch') {
		t_inc, inc_res := hooks.timed_fn(build_cmd, CmdOpts{
			cwd:        build_cwd
			env:        build_env
			use_env:    true
			timeout_ms: 1_800_000
		})
		restore_touched_file(app_js, orig)
		if inc_res.exit_code == 0 {
			inc_s = round_n(t_inc, 3)
		}
	}

	mut variants := map[string]i64{}
	mut art := ''
	mut art_type := if platform_name == 'android' { 'apk' } else { 'app' }
	mut art_bytes := i64(0)
	mut runtime_res := map[string]json2.Any{}

	if platform_name == 'android' {
		art = find_first_matching(os.join_path(ws, 'android', 'app', 'build', 'outputs',
			'apk', 'release'), ['.apk'], '', false) or {
			purged := purge_framework_caches(ws, [gradle_home], intermediate_cache_dir_names[..],
				true)
			mut entry := make_skipped_mobile_entry(fid, platform_name, 'React Native release APK not found',
				rn_ver, build_cmd_str)
			entry['disk_purged_bytes'] = json2.Any(purged)
			return entry
		}
		art_bytes = bundle_size_bytes(art)
		variants['apk_universal'] = art_bytes
		runtime_res = measure_android_runtime(art, 'com.vulpimobilebenchrn', '.MainActivity',
			find_android_adb(sdk_root), samples, build_env, hooks)
	} else {
		art = find_first_matching(os.join_path(ws, 'DerivedData'), ['.app'], 'Release-iphonesimulator',
			true) or {
			purged := purge_framework_caches(ws, [gradle_home], intermediate_cache_dir_names[..],
				true)
			mut entry := make_skipped_mobile_entry(fid, platform_name, 'React Native iOS Simulator .app not found',
				rn_ver, build_cmd_str)
			entry['disk_purged_bytes'] = json2.Any(purged)
			return entry
		}
		art_bytes = bundle_size_bytes(art)
		variants['ios_sim_app'] = art_bytes
		runtime_res = measure_ios_simulator_runtime(art, 'org.reactjs.native.example.VulpiMobileBenchRN',
			samples, build_env, hooks)
	}

	purged := purge_framework_caches(ws, [gradle_home], intermediate_cache_dir_names[..],
		true)
	return ok_mobile_entry(fid, platform_name, rn_ver, build_cmd_str, round_n(clean_s,
		3), inc_s, os.base(art), art_type, art_bytes, variants, disk, purged, runtime_res)
}

fn bench_flutter_mobile(platform_name string, work_dir string, env map[string]string, samples int, hooks MobileHooks) map[string]json2.Any {
	fid := 'flutter'
	if hooks.which_fn('flutter') == none {
		return make_skipped_mobile_entry(fid, platform_name, 'missing toolchain: flutter',
			none, none)
	}
	fl_ver_res := hooks.run_fn(['flutter', '--version'], CmdOpts{
		env:        env
		use_env:    env.len > 0
		timeout_ms: 30_000
	})
	fl_lines := fl_ver_res.stdout.trim_space().split_into_lines()
	version := if fl_ver_res.exit_code == 0 && fl_lines.len > 0 {
		?string(fl_lines[0])
	} else {
		none
	}

	sdk_root := hooks.find_sdk_fn(env)
	if platform_name == 'android' {
		if sdk_root == none || hooks.which_fn('javac') == none {
			return make_skipped_mobile_entry(fid, platform_name, 'missing Android SDK or javac',
				version, none)
		}
	} else {
		is_mac := $if macos { true } $else { false }
		if !is_mac || hooks.which_fn('xcodebuild') == none {
			return make_skipped_mobile_entry(fid, platform_name, 'iOS build requires macOS with Xcode',
				version, none)
		}
	}

	ws := os.join_path(work_dir, 'flutter')
	copy_dir_recursive(os.join_path(mobile_apps_dir, 'flutter'), ws) or {
		return make_skipped_mobile_entry(fid, platform_name, 'failed to copy workspace: ${err}',
			version, none)
	}
	gradle_home := os.join_path(work_dir, 'flutter-gradle-home')
	mut build_env := env.clone()
	build_env['GRADLE_USER_HOME'] = gradle_home
	if sr := sdk_root {
		if (build_env['ANDROID_SDK_ROOT'] or { '' }) == '' {
			build_env['ANDROID_SDK_ROOT'] = sr
		}
		if (build_env['ANDROID_HOME'] or { '' }) == '' {
			build_env['ANDROID_HOME'] = sr
		}
	}

	create_res := hooks.run_fn(['flutter', 'create', '--platforms', platform_name, '--org',
		'dev.vulpi.bench', '--project-name', 'vulpi_mobile_bench_flutter', '.'], CmdOpts{
		cwd:        ws
		env:        build_env
		use_env:    true
		timeout_ms: 300_000
	})
	if create_res.exit_code != 0 {
		purged := purge_framework_caches(ws, [gradle_home], intermediate_cache_dir_names[..],
			true)
		mut entry := make_skipped_mobile_entry(fid, platform_name, 'flutter create failed: ${format_cmd_error(create_res, 350)}',
			version, none)
		entry['disk_purged_bytes'] = json2.Any(purged)
		return entry
	}

	os.cp(os.join_path(mobile_apps_dir, 'flutter', 'lib', 'main.dart'), os.join_path(ws,
		'lib', 'main.dart')) or {}
	os.cp(os.join_path(mobile_apps_dir, 'flutter', 'pubspec.yaml'), os.join_path(ws,
		'pubspec.yaml')) or {}
	_ = hooks.run_fn(['flutter', 'pub', 'get'], CmdOpts{
		cwd:        ws
		env:        build_env
		use_env:    true
		timeout_ms: 300_000
	})

	build_cmd := if platform_name == 'android' {
		['flutter', 'build', 'apk', '--release', '--target-platform', 'android-arm64']
	} else {
		['flutter', 'build', 'ios', '--release', '--no-codesign']
	}
	build_cmd_str := if platform_name == 'android' {
		'flutter build apk --release --target-platform android-arm64'
	} else {
		'flutter build ios --release --no-codesign'
	}

	clean_s, res := hooks.timed_fn(build_cmd, CmdOpts{
		cwd:        ws
		env:        build_env
		use_env:    true
		timeout_ms: 1_200_000
	})
	if res.exit_code != 0 {
		purged := purge_framework_caches(ws, [gradle_home], intermediate_cache_dir_names[..],
			true)
		mut entry := make_skipped_mobile_entry(fid, platform_name, 'flutter build failed: ${format_cmd_error(res, 350)}',
			version, build_cmd_str)
		entry['disk_purged_bytes'] = json2.Any(purged)
		return entry
	}

	disk := measure_mobile_workspace_disk_usage(ws, ['target', '.gradle', 'build', 'DerivedData',
		'.cxx', 'gen'], ['Pods', '.dart_tool'], [gradle_home])

	mut inc_s := ?f64(none)
	main_dart := os.join_path(ws, 'lib', 'main.dart')
	if orig := begin_touched_comment(main_dart, '// bench incremental touch') {
		t_inc, inc_res := hooks.timed_fn(build_cmd, CmdOpts{
			cwd:        ws
			env:        build_env
			use_env:    true
			timeout_ms: 1_200_000
		})
		restore_touched_file(main_dart, orig)
		if inc_res.exit_code == 0 {
			inc_s = round_n(t_inc, 3)
		}
	}

	mut variants := map[string]i64{}
	mut art := ''
	mut art_type := if platform_name == 'android' { 'apk' } else { 'app' }
	mut art_bytes := i64(0)
	mut runtime_res := map[string]json2.Any{}

	if platform_name == 'android' {
		art = find_first_matching(os.join_path(ws, 'build', 'app', 'outputs', 'flutter-apk'),
			['.apk'], 'app-release.apk', false) or {
			purged := purge_framework_caches(ws, [gradle_home], intermediate_cache_dir_names[..],
				true)
			mut entry := make_skipped_mobile_entry(fid, platform_name, 'Flutter release APK not found',
				version, build_cmd_str)
			entry['disk_purged_bytes'] = json2.Any(purged)
			return entry
		}
		art_bytes = bundle_size_bytes(art)
		variants['apk_arm64_v8a'] = art_bytes
		runtime_res = measure_android_runtime(art, 'dev.vulpi.bench.vulpi_mobile_bench_flutter',
			'.MainActivity', find_android_adb(sdk_root), samples, build_env, hooks)
	} else {
		art = find_first_matching(os.join_path(ws, 'build', 'ios', 'iphoneos'), ['.app'],
			'', true) or {
			find_first_matching(os.join_path(ws, 'build', 'ios', 'Release-iphoneos'),
				['.app'], '', true) or {
				find_first_matching(os.join_path(ws, 'build', 'ios', 'iphonesimulator'),
					['.app'], '', true) or {
					find_first_matching(os.join_path(ws, 'build', 'ios', 'Release-iphonesimulator'),
						['.app'], '', true) or {
						purged := purge_framework_caches(ws, [gradle_home], intermediate_cache_dir_names[..],
							true)
						mut entry := make_skipped_mobile_entry(fid, platform_name, 'Flutter iOS .app not found',
							version, build_cmd_str)
						entry['disk_purged_bytes'] = json2.Any(purged)
						return entry
					}
				}
			}
		}
		art_bytes = bundle_size_bytes(art)
		if art.to_lower().contains('simulator') {
			variants['ios_sim_app'] = art_bytes
			runtime_res = measure_ios_simulator_runtime(art, 'dev.vulpi.bench.vulpiMobileBenchFlutter',
				samples, build_env, hooks)
		} else {
			variants['ios_device_app'] = art_bytes
			runtime_res = {
				'runtime_status':      json2.Any('skipped')
				'runtime_skip_reason': json2.Any('Flutter release --no-codesign targets iphoneos (Flutter CLI disallows --release for simulators)')
			}
		}
	}

	purged := purge_framework_caches(ws, [gradle_home], intermediate_cache_dir_names[..],
		true)
	return ok_mobile_entry(fid, platform_name, version, build_cmd_str, round_n(clean_s,
		3), inc_s, os.base(art), art_type, art_bytes, variants, disk, purged, runtime_res)
}

pub struct MobileBenchConfig {
pub:
	platform_name string
	frameworks    []string
	samples       int = 3
	vulpi_dir     string
	vulpi_bin     string
	probe_only    bool
	work_dir      string
	hooks         MobileHooks
}

// run_mobile_benchmarks executes sequential same-host Android or iOS mobile benchmarks.
pub fn run_mobile_benchmarks(cfg MobileBenchConfig) !map[string]json2.Any {
	if cfg.platform_name !in mobile_valid_platforms {
		return error("unsupported mobile platform '${cfg.platform_name}'; want ${mobile_valid_platforms}")
	}
	selected := if cfg.frameworks.len > 0 {
		cfg.frameworks
	} else {
		mobile_framework_ids[..].clone()
	}
	for fid in selected {
		if fid !in mobile_framework_ids {
			return error("unknown framework '${fid}'; want ${mobile_framework_ids}")
		}
	}

	resolved_vulpi := resolve_vulpi_dir(cfg.vulpi_dir)
	base_env := os.environ()
	env_meta := probe_mobile_environment(cfg.platform_name, resolved_vulpi or { '' },
		cfg.vulpi_bin, base_env)

	mut results := []json2.Any{}
	if cfg.probe_only {
		for fid in selected {
			results << json2.Any(make_skipped_mobile_entry(fid, cfg.platform_name, 'probe-only mode (no mobile builds executed)',
				none, none))
		}
	} else {
		tmp_created := cfg.work_dir == ''
		root_tmp := if cfg.work_dir != '' {
			cfg.work_dir
		} else {
			os.join_path(os.temp_dir(), 'vulpi-mobile-bench-${cfg.platform_name}-${os.getpid()}-${time.ticks()}')
		}
		os.mkdir_all(root_tmp)!
		defer {
			if tmp_created {
				os.rmdir_all(root_tmp) or {}
			}
		}
		for fid in selected {
			match fid {
				'vulpi' {
					results << json2.Any(bench_vulpi_mobile(cfg.platform_name, root_tmp,
						resolved_vulpi, cfg.vulpi_bin, base_env, cfg.samples, cfg.hooks))
				}
				'tauri' {
					results << json2.Any(bench_tauri_mobile(cfg.platform_name, root_tmp,
						base_env, cfg.samples, cfg.hooks))
				}
				'capacitor' {
					results << json2.Any(bench_capacitor_mobile(cfg.platform_name, root_tmp,
						base_env, cfg.samples, cfg.hooks))
				}
				'react-native' {
					results << json2.Any(bench_react_native_mobile(cfg.platform_name,
						root_tmp, base_env, cfg.samples, cfg.hooks))
				}
				'flutter' {
					results << json2.Any(bench_flutter_mobile(cfg.platform_name, root_tmp,
						base_env, cfg.samples, cfg.hooks))
				}
				else {}
			}
		}
	}

	gha := if g := env_meta['github_actions'] { g.as_map() } else { map[string]json2.Any{} }
	return {
		'schema_version':    json2.Any(schema_version)
		'generated_at':      env_meta['timestamp_utc'] or { json2.Any('') }
		'platform':          json2.Any(cfg.platform_name)
		'run_url':           gha['run_url'] or { json2.null }
		'run_id':            gha['run_id'] or { json2.null }
		'environment':       json2.Any(env_meta)
		'frameworks':        json2.Any(results)
		'methodology_notes': json2.Any([
			json2.Any('All ${cfg.platform_name} mobile frameworks were built sequentially on the exact same runner host.'),
			json2.Any("Each framework's `dev_workspace_bytes` was measured immediately after clean release build before purging intermediate caches (`target/`, `.gradle/`, `DerivedData/`, `.dart_tool/`, `Pods/`, `node_modules/`) to preserve CI runner disk."),
			json2.Any('Missing toolchains, unsupported host OS targets, or unavailable Android emulators / iOS Simulators are recorded honestly as `skipped` with explicit `skip_reason`; zero numbers are fabricated.'),
		])
	}
}

fn format_mobile_framework_row(fw map[string]json2.Any) string {
	cb := if v := opt_any_f64(fw, 'clean_build_s') { fmt_fixed(v, 2) } else { 'n/a' }
	ib := if v := opt_any_f64(fw, 'incremental_rebuild_s') { fmt_fixed(v, 2) } else { 'n/a' }
	art := fmt_mib(opt_any_i64(fw, 'artifact_size_bytes'))
	ws := fmt_mib(opt_any_i64(fw, 'dev_workspace_bytes'))
	cl := if c := fw['cold_launch_ms'] {
		if c is json2.Null { map[string]json2.Any{} } else { c.as_map() }
	} else {
		map[string]json2.Any{}
	}
	cl_str := if p50 := opt_any_f64(cl, 'p50_ms') { fmt_fixed(p50, 1) } else { 'n/a' }
	mem := if m := fw['memory_kib'] {
		if m is json2.Null { map[string]json2.Any{} } else { m.as_map() }
	} else {
		map[string]json2.Any{}
	}
	mut mem_val := opt_any_i64(mem, 'pss_kib')
	if mem_val == none {
		mem_val = opt_any_i64(mem, 'footprint_kib')
	}
	if mem_val == none {
		mem_val = opt_any_i64(mem, 'rss_kib')
	}
	mem_str := if mv := mem_val {
		'${fmt_fixed(f64(mv) / 1024.0, 1)} MiB'
	} else {
		'n/a'
	}
	sr := opt_any_str(fw, 'skip_reason')
	rsr := opt_any_str(fw, 'runtime_skip_reason')
	note := if sr != 'n/a' {
		sr
	} else if rsr != 'n/a' {
		rsr
	} else {
		'ok'
	}
	return '| `${(fw['name'] or { json2.Any('') }).str()}` | `${(fw['status'] or { json2.Any('') }).str()}` | ${cb} | ${ib} | ${art} | ${ws} | ${cl_str} | ${mem_str} | ${note} |'
}

// render_mobile_platform_markdown renders a per-platform mobile benchmark summary in Markdown.
pub fn render_mobile_platform_markdown(report map[string]json2.Any) string {
	env := if e := report['environment'] { e.as_map() } else { map[string]json2.Any{} }
	plat := (report['platform'] or { json2.Any('') }).str()
	cpu_model := if c := env['cpu_model'] {
		if c is json2.Null || c.str() == '' { 'unknown' } else { c.str() }
	} else {
		'unknown'
	}
	ram_mib := if r := env['ram_total_mib'] {
		if r is json2.Null { 'None' } else { r.str() }
	} else {
		'None'
	}
	mut lines := [
		'# Mobile Benchmarks (${plat})',
		'',
		'- **Schema version:** `${(report['schema_version'] or { json2.Any(schema_version) }).str()}`',
		'- **Generated (UTC):** `${(report['generated_at'] or { json2.Any('') }).str()}`',
		'- **OS / Kernel:** `${(env['os'] or { json2.Any('') }).str()} ${(env['os_release'] or { json2.Any('') }).str()}` (`${(env['arch'] or { json2.Any('') }).str()}`) · `${(env['kernel'] or { json2.Any('') }).str()}`',
		'- **CPU / RAM:** `${cpu_model}` (${(env['cpu_count'] or { json2.Any(0) }).int()} cores) · `${ram_mib} MiB`',
	]
	if ru := report['run_url'] {
		if ru !is json2.Null && ru.str() != '' {
			lines << '- **GitHub Actions Run:** ${ru.str()}'
		}
	}
	lines << ''
	lines << '| Framework | Status | Clean Build (s) | Incr Rebuild (s) | Artifact Size | Dev Workspace | Cold Launch p50 (ms) | Memory | Notes |'
	lines << '|---|---|---:|---:|---:|---:|---:|---:|---|'
	fws := if f := report['frameworks'] { f.as_array() } else { []json2.Any{} }
	for fw_any in fws {
		lines << format_mobile_framework_row(fw_any.as_map())
	}

	mut sb := strings.new_builder(1024)
	for line in lines {
		sb.write_string(line)
		sb.write_u8(`\n`)
	}
	return sb.str()
}
