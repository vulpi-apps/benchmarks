module benchlib

import json2
import os
import regex
import strings
import time

pub const h2h_framework_ids = ['vulpi', 'tauri', 'wails', 'electron', 'neutralinojs']!

pub type TimedCmdFn = fn (cmd []string, opts CmdOpts) (f64, CmdResult)

pub type SettledGuiFn = fn (binary string, args []string, runs int, settle_ms int, sample_count int, sample_interval_ms int, env map[string]string, use_env bool) SettledGuiTreeReport

pub struct H2HHooks {
pub:
	which_fn WhichFn      = which_exe
	run_fn   CmdRunFn     = run_cmd
	timed_fn TimedCmdFn   = timed_cmd
	gui_fn   SettledGuiFn = measure_settled_gui_tree
}

fn has_semver_token(line string) bool {
	for tok in line.fields() {
		mut s := tok.trim('v(),[]')
		parts := s.split('.')
		if parts.len >= 3 && is_ascii_digits(parts[0]) && is_ascii_digits(parts[1])
			&& is_ascii_digits(parts[2]) {
			return true
		}
	}
	return false
}

// probe_neu_version extracts the Neutralinojs CLI version string, ignoring ASCII art.
pub fn probe_neu_version(which_fn WhichFn, run_fn CmdRunFn) ?string {
	which_fn('neu') or { return none }
	for args in [
		['neu', 'version'],
		['neu', '--version'],
	] {
		res := run_fn(args, CmdOpts{
			timeout_ms: 5000
		})
		raw := if res.stdout != '' { res.stdout } else { res.stderr }
		text := strip_ansi(raw)
		for line in text.split_into_lines() {
			stripped := line.trim_space()
			if stripped == '' {
				continue
			}
			if stripped.contains('neu CLI') || has_semver_token(stripped) {
				return stripped
			}
		}
	}
	return none
}

// measure_workspace_disk_usage measures dev workspace bytes after clean release build (excluding .git and symlinks).
pub fn measure_workspace_disk_usage(workspace_dir string, build_subdirs []string, cache_dirs []string, extra_build_files []string) map[string]json2.Any {
	mut target_or_build_cache := i64(0)
	mut node_modules := i64(0)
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
	for bfile in extra_build_files {
		if os.exists(bfile) && !os.is_link(bfile) && os.is_file(bfile) {
			target_or_build_cache += i64(os.file_size(bfile))
		}
	}

	total := target_or_build_cache + node_modules + sources_and_assets
	return {
		'dev_workspace_bytes': json2.Any(total)
		'dev_breakdown_bytes': json2.Any({
			'target_or_build_cache': json2.Any(target_or_build_cache)
			'node_modules':          json2.Any(node_modules)
			'sources_and_assets':    json2.Any(sources_and_assets)
		})
	}
}

// parse_tauri_version extracts the Tauri crate version from Cargo.lock or Cargo.toml.
pub fn parse_tauri_version(apps_tauri string) ?string {
	lock_path := os.join_path(apps_tauri, 'Cargo.lock')
	if os.is_file(lock_path) {
		if txt := os.read_file(lock_path) {
			mut re := regex.regex_opt(r'name = "tauri"\s+version = "([^"]+)"') or {
				regex.RE{}
			}
			s, _ := re.find(txt)
			if s >= 0 {
				return re.get_group_by_id(txt, 0)
			}
		}
	}
	toml_path := os.join_path(apps_tauri, 'Cargo.toml')
	if os.is_file(toml_path) {
		if txt := os.read_file(toml_path) {
			mut re := regex.regex_opt(r'tauri\s*=\s*\{[^}]*version\s*=\s*"([^"]+)"') or {
				regex.RE{}
			}
			s, _ := re.find(txt)
			if s >= 0 {
				return re.get_group_by_id(txt, 0)
			}
		}
	}
	return none
}

// parse_wails_version extracts the Wails v2 module version from go.mod.
pub fn parse_wails_version(apps_wails string) ?string {
	gomod := os.join_path(apps_wails, 'go.mod')
	if os.is_file(gomod) {
		if txt := os.read_file(gomod) {
			mut re := regex.regex_opt(r'github\.com/wailsapp/wails/v2\s+(v\S+)') or {
				regex.RE{}
			}
			s, _ := re.find(txt)
			if s >= 0 {
				return re.get_group_by_id(txt, 0)
			}
		}
	}
	return none
}

// parse_electron_version extracts the installed Electron npm package version.
pub fn parse_electron_version(apps_electron string) ?string {
	pkg := os.join_path(apps_electron, 'node_modules', 'electron', 'package.json')
	if os.is_file(pkg) {
		if txt := os.read_file(pkg) {
			if decoded := json2.decode[json2.Any](txt) {
				m := decoded.as_map()
				if v := m['version'] {
					return v.str()
				}
			}
		}
	}
	return none
}

// collect_versions gathers toolchain and framework versions on the current machine.
pub fn collect_versions(vulpi_dir string, examples_dir string, apps_dir string) map[string]json2.Any {
	opt_any := fn (v ?string) json2.Any {
		if s := v {
			return json2.Any(s)
		}
		return json2.null
	}
	return {
		'v':                opt_any(probe_cmd_version(['v', 'version']))
		'vulpi':            opt_any(git_describe(vulpi_dir))
		'vulpi_commit':     opt_any(git_short_rev(vulpi_dir))
		'examples_commit':  opt_any(git_short_rev(examples_dir))
		'gcc':              opt_any(probe_cmd_version(['gcc', '--version']))
		'rustc':            opt_any(probe_cmd_version(['rustc', '--version']))
		'cargo':            opt_any(probe_cmd_version(['cargo', '--version']))
		'tauri':            opt_any(parse_tauri_version(os.join_path(apps_dir, 'tauri')))
		'go':               opt_any(probe_cmd_version(['go', 'version']))
		'wails':            opt_any(parse_wails_version(os.join_path(apps_dir, 'wails')))
		'node':             opt_any(probe_cmd_version(['node', '--version']))
		'npm':              opt_any(probe_cmd_version(['npm', '--version']))
		'electron':         opt_any(parse_electron_version(os.join_path(apps_dir, 'electron')))
		'neutralinojs_cli': opt_any(probe_neu_version(which_exe, run_cmd))
	}
}

fn skipped_h2h_entry(fid string, name string, framework string, version ?string, core_language string, webview_engine string, reason string, build_command ?string, clean_build_s ?f64, binary_size_bytes ?i64, distribution_size_bytes ?i64, disk map[string]json2.Any) map[string]json2.Any {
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
	opt_i64 := fn (v ?i64) json2.Any {
		if x := v {
			return json2.Any(x)
		}
		return json2.null
	}
	mut out := map[string]json2.Any{}
	out['id'] = json2.Any(fid)
	out['name'] = json2.Any(name)
	out['framework'] = json2.Any(framework)
	out['version'] = opt_str(version)
	out['core_language'] = json2.Any(core_language)
	out['webview_engine'] = json2.Any(webview_engine)
	out['status'] = json2.Any('skipped')
	out['skip_reason'] = json2.Any(reason)
	out['build_command'] = opt_str(build_command)
	out['clean_build_s'] = opt_f64(clean_build_s)
	out['incremental_rebuild_s'] = json2.null
	out['binary_size_bytes'] = opt_i64(binary_size_bytes)
	out['distribution_size_bytes'] = opt_i64(distribution_size_bytes)
	out['dev_workspace_bytes'] = disk['dev_workspace_bytes'] or { json2.null }
	out['dev_breakdown_bytes'] = disk['dev_breakdown_bytes'] or { json2.null }
	out['live_webview_tree_pss_kib'] = json2.null
	out['live_webview_tree_rss_kib'] = json2.null
	out['process_count'] = json2.null
	out['processes'] = json2.Any([]json2.Any{})
	out['e2e_ipc_rtt_p50_us'] = json2.null
	out['e2e_ipc_rtt_p95_us'] = json2.null
	out['e2e_ipc_ops_per_sec'] = json2.null
	out['e2e_ipc_details'] = json2.Any({
		'status':      json2.Any('skipped')
		'skip_reason': json2.Any(reason)
	})
	return out
}

fn strip_binary_with(path string, run_fn CmdRunFn, which_fn WhichFn) ! {
	if strip_bin := which_fn('strip') {
		if os.is_file(path) {
			res := run_fn([strip_bin, '--strip-all', path], CmdOpts{
				timeout_ms: 60_000
			})
			if res.exit_code != 0 {
				return error('strip failed on ${path}: ${res.stderr.trim_space()}')
			}
		}
	}
}

fn stage_vulpi_minimal_workspace(examples_dir string, vulpi_dir string, tmp_dir string) !(string, string, string, string) {
	vulpi_ws := os.join_path(tmp_dir, 'vulpi-minimal-ws')
	if os.exists(vulpi_ws) {
		os.rmdir_all(vulpi_ws)!
	}
	os.mkdir_all(vulpi_ws)!
	os.cp(os.join_path(examples_dir, 'minimal', 'main.v'), os.join_path(vulpi_ws, 'main.v'))!
	os.write_file(os.join_path(vulpi_ws, 'v.mod'), "Module {\n\tname: 'vulpi_minimal'\n\tdescription: 'Minimal Vulpi benchmark target'\n\tversion: '0.16.3'\n\tlicense: 'MIT'\n\tdependencies: []\n}\n")!

	vmodules_dir := os.join_path(tmp_dir, 'vulpi-vmodules')
	os.mkdir_all(vmodules_dir)!
	vulpi_link := os.join_path(vmodules_dir, 'vulpi')
	if os.is_link(vulpi_link) || os.exists(vulpi_link) {
		os.rm(vulpi_link) or {}
	}
	os.symlink(vulpi_dir, vulpi_link)!

	vtmp_dir := os.join_path(tmp_dir, 'vulpi-vtmp')
	vcache_dir := os.join_path(tmp_dir, 'vulpi-vcache')
	os.mkdir_all(vtmp_dir)!
	os.mkdir_all(vcache_dir)!
	return vulpi_ws, vmodules_dir, vtmp_dir, vcache_dir
}

// bench_vulpi benchmarks Vulpi examples/minimal build, disk usage, settled GUI PSS/RSS, and E2E IPC.
pub fn bench_vulpi(vulpi_dir ?string, examples_dir ?string, tmp_dir string, env map[string]string, rss_runs int, settle_ms int, vulpi_bin string, hooks H2HHooks) !map[string]json2.Any {
	fid := 'vulpi'
	name := 'Vulpi (examples/minimal)'
	core_language := 'V'
	webview_engine := 'OS system webview (WebKitGTK 4.1)'
	vdir := vulpi_dir or { '' }
	edir := examples_dir or { '' }
	version := if vdir != '' { git_describe(vdir) } else { none }

	if hooks.which_fn('v') == none {
		return skipped_h2h_entry(fid, name, 'vulpi', version, core_language, webview_engine,
			'missing toolchain: v', none, none, none, none, map[string]json2.Any{})
	}
	if vdir == '' {
		return skipped_h2h_entry(fid, name, 'vulpi', version, core_language, webview_engine,
			'vulpi checkout not found (set VULPI_DIR or clone ../vulpi)', none, none,
			none, none, map[string]json2.Any{})
	}
	if edir == '' {
		return skipped_h2h_entry(fid, name, 'vulpi', version, core_language, webview_engine,
			'vulpi-apps/examples checkout not found (set EXAMPLES_DIR or clone ../examples)',
			none, none, none, none, map[string]json2.Any{})
	}

	vulpi_ws, vmodules_dir, vtmp_dir, vcache_dir := stage_vulpi_minimal_workspace(edir,
		vdir, tmp_dir)!
	vulpi_cli := resolve_vulpi_cli(vdir, tmp_dir, env, vulpi_bin, hooks.run_fn)!
	main_v := os.join_path(vulpi_ws, 'main.v')
	out_bin := os.join_path(vulpi_ws, 'target', 'release', 'vulpi_minimal')
	build_cmd := [vulpi_cli, 'build', '--profile', 'release', '.']
	build_cmd_str := 'vulpi build --profile release (v -prod -cflags "-Os -ffunction-sections -fdata-sections -fno-lto" -ldflags "-Wl,--gc-sections,--no-export-dynamic,--as-needed" && strip --strip-all)'

	mut build_env := env.clone()
	build_env['VMODULES'] = vmodules_dir
	build_env['VTMP'] = vtmp_dir
	build_env['VCACHE'] = vcache_dir

	t0 := time.new_stopwatch()
	res := hooks.run_fn(build_cmd, CmdOpts{
		cwd:        vulpi_ws
		env:        build_env
		use_env:    true
		timeout_ms: 300_000
	})
	if res.exit_code != 0 || !os.is_file(out_bin) {
		return skipped_h2h_entry(fid, name, 'vulpi', version, core_language, webview_engine,
			'vulpi clean build failed: ${format_cmd_error(res, 800)}', build_cmd_str,
			none, none, none, map[string]json2.Any{})
	}
	clean_build_s := round_n(f64(t0.elapsed()) / f64(time.second), 3)

	disk := measure_workspace_disk_usage(vulpi_ws, ['target'], [vtmp_dir, vcache_dir],
		[])

	orig_main_v := begin_touched_comment(main_v, '// bench incremental rebuild touch')!
	t1 := time.new_stopwatch()
	inc_res := hooks.run_fn(build_cmd, CmdOpts{
		cwd:        vulpi_ws
		env:        build_env
		use_env:    true
		timeout_ms: 300_000
	})
	restore_touched_file(main_v, orig_main_v)
	if inc_res.exit_code != 0 || !os.is_file(out_bin) {
		return error('vulpi incremental rebuild failed: ${format_cmd_error(inc_res, 800)}')
	}
	incremental_rebuild_s := round_n(f64(t1.elapsed()) / f64(time.second), 3)

	bin_size := i64(os.file_size(out_bin))

	if (env['DISPLAY'] or { '' }) == '' && (env['WAYLAND_DISPLAY'] or { '' }) == '' {
		return skipped_h2h_entry(fid, name, 'vulpi', version, core_language, webview_engine,
			'display unavailable (DISPLAY/WAYLAND_DISPLAY unset)', build_cmd_str, clean_build_s,
			bin_size, bin_size, disk)
	}

	mem := hooks.gui_fn(out_bin, [], rss_runs, settle_ms, 3, 100, env, true)
	if mem.status != 'ok' {
		return skipped_h2h_entry(fid, name, 'vulpi', version, core_language, webview_engine,
			mem.reason or { 'GUI memory measurement failed' }, build_cmd_str, clean_build_s,
			bin_size, bin_size, disk)
	}

	e2e_out := os.join_path(tmp_dir, 'vulpi-e2e-ipc.json')
	mut e2e_env := env.clone()
	e2e_env['CI'] = 'true'
	e2e_env['VULPI_DIR'] = vdir
	e2e_env['BATCHES'] = '50'
	e2e_env['BATCH_SIZE'] = '100'
	e2e_env['WARMUP'] = '100'
	e2e_env['OUTPUT'] = e2e_out
	e2e_env['E2E_IPC_BENCH_BINARY'] = os.join_path(tmp_dir, 'vulpi-e2e-ipc-bench')

	e2e_script := os.join_path(repo_root, 'run_e2e_ipc_bench.vsh')
	e2e_res := hooks.run_fn(['v', 'run', e2e_script], CmdOpts{
		env:        e2e_env
		use_env:    true
		timeout_ms: 300_000
	})
	mut e2e_details := map[string]json2.Any{}
	if e2e_res.exit_code == 0 && os.is_file(e2e_out) {
		raw_txt := os.read_file(e2e_out) or { '' }
		if decoded := json2.decode[json2.Any](raw_txt) {
			e2e_raw := decoded.as_map()
			rtt := (e2e_raw['rtt_us'] or { json2.Any(map[string]json2.Any{}) }).as_map()
			e2e_details['status'] = json2.Any('ok')
			e2e_details['skip_reason'] = json2.null
			e2e_details['unit'] = rtt['unit'] or { json2.Any('us_per_round_trip_batch_mean') }
			e2e_details['batches'] = e2e_raw['batches'] or { json2.Any(0) }
			e2e_details['batch_size'] = e2e_raw['batch_size'] or { json2.Any(0) }
			e2e_details['iterations'] = e2e_raw['iterations'] or { json2.Any(0) }
			e2e_details['elapsed_ms'] = e2e_raw['elapsed_ms'] or { json2.Any(0.0) }
			e2e_details['p50_us'] = rtt['p50_us'] or { json2.null }
			e2e_details['p95_us'] = rtt['p95_us'] or { json2.null }
			e2e_details['min_us'] = rtt['min_us'] or { json2.null }
			e2e_details['max_us'] = rtt['max_us'] or { json2.null }
			e2e_details['mean_us'] = rtt['mean_us'] or { json2.null }
			e2e_details['ops_per_sec'] = e2e_raw['ops_per_sec'] or { json2.null }
		}
	}
	if e2e_details.len == 0 {
		msg := if e2e_res.stderr.trim_space() != '' {
			e2e_res.stderr.trim_space()
		} else {
			e2e_res.stdout.trim_space()
		}
		trunc := if msg.len > 300 { msg[..300] } else { msg }
		e2e_details = {
			'status':      json2.Any('error')
			'skip_reason': json2.Any(if trunc != '' { trunc } else { 'e2e-ipc-bench failed' })
			'p50_us':      json2.null
			'p95_us':      json2.null
			'ops_per_sec': json2.null
		}
	}

	return build_ok_h2h_entry(fid, name, 'vulpi', version, core_language, webview_engine,
		build_cmd_str, clean_build_s, incremental_rebuild_s, bin_size, bin_size, disk,
		mem, e2e_details)
}

fn build_ok_h2h_entry(fid string, name string, framework string, version ?string, core_language string, webview_engine string, build_command string, clean_build_s f64, incremental_rebuild_s ?f64, binary_size_bytes i64, distribution_size_bytes i64, disk map[string]json2.Any, mem SettledGuiTreeReport, e2e_details map[string]json2.Any) map[string]json2.Any {
	mut out := map[string]json2.Any{}
	out['id'] = json2.Any(fid)
	out['name'] = json2.Any(name)
	out['framework'] = json2.Any(framework)
	out['version'] = if v := version { json2.Any(v) } else { json2.null }
	out['core_language'] = json2.Any(core_language)
	out['webview_engine'] = json2.Any(webview_engine)
	out['status'] = json2.Any('ok')
	out['skip_reason'] = json2.null
	out['build_command'] = json2.Any(build_command)
	out['clean_build_s'] = json2.Any(clean_build_s)
	out['incremental_rebuild_s'] = if inc := incremental_rebuild_s {
		json2.Any(inc)
	} else {
		json2.null
	}
	out['binary_size_bytes'] = json2.Any(binary_size_bytes)
	out['distribution_size_bytes'] = json2.Any(distribution_size_bytes)
	out['dev_workspace_bytes'] = disk['dev_workspace_bytes'] or { json2.null }
	out['dev_breakdown_bytes'] = disk['dev_breakdown_bytes'] or { json2.null }
	out['live_webview_tree_pss_kib'] = if p := mem.live_webview_tree_pss_kib {
		json2.Any(p)
	} else {
		json2.null
	}
	out['live_webview_tree_rss_kib'] = if r := mem.live_webview_tree_rss_kib {
		json2.Any(r)
	} else {
		json2.null
	}
	out['process_count'] = if pc := mem.process_count {
		json2.Any(pc)
	} else {
		json2.null
	}
	if pdec := json2.decode[json2.Any](json2.encode(mem.processes)) {
		out['processes'] = pdec
	}
	if mdec := json2.decode[json2.Any](json2.encode(mem)) {
		out['process_tree_details'] = mdec
	}
	out['e2e_ipc_rtt_p50_us'] = e2e_details['p50_us'] or { json2.null }
	out['e2e_ipc_rtt_p95_us'] = e2e_details['p95_us'] or { json2.null }
	out['e2e_ipc_ops_per_sec'] = e2e_details['ops_per_sec'] or { json2.null }
	out['e2e_ipc_details'] = json2.Any(e2e_details)
	return out
}

fn bench_tauri(apps_dir string, tmp_dir string, env map[string]string, rss_runs int, settle_ms int, hooks H2HHooks) !map[string]json2.Any {
	fid := 'tauri'
	name := 'Tauri v2'
	core_language := 'Rust'
	webview_engine := 'OS system webview (WebKitGTK 4.1)'
	app_dir := os.join_path(apps_dir, 'tauri')
	mut version := parse_tauri_version(app_dir)
	build_cmd_str := "cargo build --release (opt-level='s', lto=true, codegen-units=1, strip=true, panic='abort')"

	if hooks.which_fn('cargo') == none || hooks.which_fn('rustc') == none {
		return skipped_h2h_entry(fid, name, 'tauri', version, core_language, webview_engine,
			'missing toolchain(s): cargo/rustc', build_cmd_str, none, none, none, map[string]json2.Any{})
	}
	fetch_res := hooks.run_fn(['cargo', 'fetch'], CmdOpts{
		cwd:        app_dir
		env:        env
		use_env:    true
		timeout_ms: 300_000
	})
	if fetch_res.exit_code != 0 {
		return skipped_h2h_entry(fid, name, 'tauri', version, core_language, webview_engine,
			'cargo fetch failed: ${format_cmd_error(fetch_res, 800)}', build_cmd_str,
			none, none, none, map[string]json2.Any{})
	}
	version = parse_tauri_version(app_dir)
	_ = hooks.run_fn(['cargo', 'clean'], CmdOpts{
		cwd:        app_dir
		env:        env
		use_env:    true
		timeout_ms: 120_000
	})

	clean_s, build_res := hooks.timed_fn(['cargo', 'build', '--release'], CmdOpts{
		cwd:        app_dir
		env:        env
		use_env:    true
		timeout_ms: 900_000
	})
	if build_res.exit_code != 0 {
		return skipped_h2h_entry(fid, name, 'tauri', version, core_language, webview_engine,
			'cargo build --release failed: ${format_cmd_error(build_res, 800)}', build_cmd_str,
			none, none, none, map[string]json2.Any{})
	}
	clean_build_s := round_n(clean_s, 3)
	disk := measure_workspace_disk_usage(app_dir, ['target'], [], [])

	main_rs := os.join_path(app_dir, 'src', 'main.rs')
	orig_main_rs := begin_touched_comment(main_rs, '// bench incremental rebuild touch')!
	inc_s, inc_res := hooks.timed_fn(['cargo', 'build', '--release'], CmdOpts{
		cwd:        app_dir
		env:        env
		use_env:    true
		timeout_ms: 300_000
	})
	restore_touched_file(main_rs, orig_main_rs)
	if inc_res.exit_code != 0 {
		return error('tauri incremental rebuild failed: ${format_cmd_error(inc_res, 800)}')
	}
	incremental_rebuild_s := round_n(inc_s, 3)

	bin_path := os.join_path(app_dir, 'target', 'release', 'vulpi-bench-tauri')
	bin_size := i64(os.file_size(bin_path))

	if (env['DISPLAY'] or { '' }) == '' && (env['WAYLAND_DISPLAY'] or { '' }) == '' {
		return skipped_h2h_entry(fid, name, 'tauri', version, core_language, webview_engine,
			'display unavailable (DISPLAY/WAYLAND_DISPLAY unset)', build_cmd_str, clean_build_s,
			bin_size, bin_size, disk)
	}

	mem := hooks.gui_fn(bin_path, [], rss_runs, settle_ms, 3, 100, env, true)
	if mem.status != 'ok' {
		return skipped_h2h_entry(fid, name, 'tauri', version, core_language, webview_engine,
			mem.reason or { 'GUI memory measurement failed' }, build_cmd_str, clean_build_s,
			bin_size, bin_size, disk)
	}

	e2e_out := os.join_path(tmp_dir, 'tauri-e2e-ipc.json')
	mut e2e_env := env.clone()
	e2e_env['BENCH_RESULT_PATH'] = e2e_out
	e2e_env['BENCH_BATCHES'] = '50'
	e2e_env['BENCH_BATCH_SIZE'] = '100'
	e2e_env['BENCH_WARMUP'] = '100'

	e2e_res := hooks.run_fn([bin_path], CmdOpts{
		env:        e2e_env
		use_env:    true
		timeout_ms: 120_000
	})
	mut e2e_details := map[string]json2.Any{}
	if e2e_res.exit_code == 0 && os.is_file(e2e_out) {
		raw_txt := os.read_file(e2e_out) or { '' }
		if decoded := json2.decode[json2.Any](raw_txt) {
			raw := decoded.as_map()
			mut samples := []f64{}
			if arr := raw['batch_rtt_us'] {
				for item in arr.as_array() {
					samples << item.f64()
				}
			}
			iters := (raw['iterations'] or { json2.Any(0) }).int()
			elapsed_ms := (raw['elapsed_ms'] or { json2.Any(0.0) }).f64()
			e2e_details = summarize_ipc_samples(samples, iters, elapsed_ms, 'us_per_round_trip_batch_mean',
				{
					'batches':    raw['batches'] or { json2.null }
					'batch_size': raw['batch_size'] or { json2.null }
				})
		}
	}
	if e2e_details.len == 0 {
		msg := if e2e_res.stderr.trim_space() != '' {
			e2e_res.stderr.trim_space()
		} else {
			e2e_res.stdout.trim_space()
		}
		trunc := if msg.len > 300 { msg[..300] } else { msg }
		e2e_details = {
			'status':      json2.Any('error')
			'skip_reason': json2.Any(if trunc != '' { trunc } else { 'tauri e2e ipc failed' })
			'p50_us':      json2.null
			'p95_us':      json2.null
			'ops_per_sec': json2.null
		}
	}

	return build_ok_h2h_entry(fid, name, 'tauri', version, core_language, webview_engine,
		build_cmd_str, clean_build_s, incremental_rebuild_s, bin_size, bin_size, disk,
		mem, e2e_details)
}

fn bench_wails(apps_dir string, tmp_dir string, env map[string]string, rss_runs int, settle_ms int, hooks H2HHooks) !map[string]json2.Any {
	fid := 'wails'
	name := 'Wails v2'
	core_language := 'Go'
	webview_engine := 'OS system webview (WebKitGTK 4.1)'
	app_dir := os.join_path(apps_dir, 'wails')
	version := parse_wails_version(app_dir)
	build_cmd_str := 'go build -tags "desktop,production,webkit2_41" -ldflags "-s -w" && strip --strip-all'

	if hooks.which_fn('go') == none {
		return skipped_h2h_entry(fid, name, 'wails', version, core_language, webview_engine,
			'missing toolchain: go', build_cmd_str, none, none, none, map[string]json2.Any{})
	}
	prep_cmd := if !os.exists(os.join_path(app_dir, 'go.sum')) {
		['go', 'mod', 'tidy']
	} else {
		['go', 'mod', 'download']
	}
	prep_res := hooks.run_fn(prep_cmd, CmdOpts{
		cwd:        app_dir
		env:        env
		use_env:    true
		timeout_ms: 300_000
	})
	if prep_res.exit_code != 0 {
		return skipped_h2h_entry(fid, name, 'wails', version, core_language, webview_engine,
			'go mod prep failed: ${format_cmd_error(prep_res, 800)}', build_cmd_str,
			none, none, none, map[string]json2.Any{})
	}

	gocache := os.join_path(tmp_dir, 'wails-gocache')
	os.mkdir_all(gocache)!
	mut build_env := env.clone()
	build_env['GOCACHE'] = gocache
	out_bin := os.join_path(tmp_dir, 'vulpi-bench-wails')
	go_build_cmd := ['go', 'build', '-tags', 'desktop,production,webkit2_41', '-ldflags', '-s -w',
		'-o', out_bin, '.']

	t0 := time.new_stopwatch()
	res := hooks.run_fn(go_build_cmd, CmdOpts{
		cwd:        app_dir
		env:        build_env
		use_env:    true
		timeout_ms: 600_000
	})
	if res.exit_code != 0 {
		return skipped_h2h_entry(fid, name, 'wails', version, core_language, webview_engine,
			'wails go build failed: ${format_cmd_error(res, 800)}', build_cmd_str, none,
			none, none, map[string]json2.Any{})
	}
	strip_binary_with(out_bin, hooks.run_fn, hooks.which_fn)!
	clean_build_s := round_n(f64(t0.elapsed()) / f64(time.second), 3)

	disk := measure_workspace_disk_usage(app_dir, ['build'], [gocache], [out_bin])

	main_go := os.join_path(app_dir, 'main.go')
	orig_main_go := begin_touched_comment(main_go, '// bench incremental rebuild touch')!
	t1 := time.new_stopwatch()
	inc_res := hooks.run_fn(go_build_cmd, CmdOpts{
		cwd:        app_dir
		env:        build_env
		use_env:    true
		timeout_ms: 300_000
	})
	restore_touched_file(main_go, orig_main_go)
	if inc_res.exit_code != 0 {
		return error('wails incremental rebuild failed: ${format_cmd_error(inc_res, 800)}')
	}
	strip_binary_with(out_bin, hooks.run_fn, hooks.which_fn)!
	incremental_rebuild_s := round_n(f64(t1.elapsed()) / f64(time.second), 3)

	bin_size := i64(os.file_size(out_bin))
	if (env['DISPLAY'] or { '' }) == '' && (env['WAYLAND_DISPLAY'] or { '' }) == '' {
		return skipped_h2h_entry(fid, name, 'wails', version, core_language, webview_engine,
			'display unavailable (DISPLAY/WAYLAND_DISPLAY unset)', build_cmd_str, clean_build_s,
			bin_size, bin_size, disk)
	}
	mem := hooks.gui_fn(out_bin, [], rss_runs, settle_ms, 3, 100, env, true)
	if mem.status != 'ok' {
		return skipped_h2h_entry(fid, name, 'wails', version, core_language, webview_engine,
			mem.reason or { 'GUI memory measurement failed' }, build_cmd_str, clean_build_s,
			bin_size, bin_size, disk)
	}

	e2e_details := {
		'status':      json2.Any('skipped')
		'skip_reason': json2.Any('Wails v2 E2E JS->Go IPC probe not instrumented in minimal target')
	}
	return build_ok_h2h_entry(fid, name, 'wails', version, core_language, webview_engine,
		build_cmd_str, clean_build_s, incremental_rebuild_s, bin_size, bin_size, disk,
		mem, e2e_details)
}

fn bench_electron(apps_dir string, tmp_dir string, env map[string]string, rss_runs int, settle_ms int, reuse_electron bool, hooks H2HHooks) map[string]json2.Any {
	fid := 'electron'
	name := 'Electron'
	core_language := 'C++ / Node.js / Chromium'
	webview_engine := 'Bundled Chromium'
	app_dir := os.join_path(apps_dir, 'electron')
	build_cmd_str := 'npm install --no-audit --no-fund (prebuilt Electron runtime)'

	if hooks.which_fn('node') == none || hooks.which_fn('npm') == none {
		return skipped_h2h_entry(fid, name, 'electron', none, core_language, webview_engine,
			'missing toolchain(s): node/npm', build_cmd_str, none, none, none, map[string]json2.Any{})
	}

	electron_bin := os.join_path(app_dir, 'node_modules', 'electron', 'dist', 'electron')
	mut clean_build_s := ?f64(none)
	if !reuse_electron || !os.exists(electron_bin) {
		nm := os.join_path(app_dir, 'node_modules')
		if os.exists(nm) {
			os.rmdir_all(nm) or {}
		}
		t_s, npm_res := hooks.timed_fn(['npm', 'install', '--no-audit', '--no-fund'], CmdOpts{
			cwd:        app_dir
			env:        env
			use_env:    true
			timeout_ms: 600_000
		})
		if npm_res.exit_code != 0 || !os.exists(electron_bin) {
			return skipped_h2h_entry(fid, name, 'electron', none, core_language, webview_engine,
				'npm install electron failed: ${format_cmd_error(npm_res, 800)}', build_cmd_str,
				none, none, none, map[string]json2.Any{})
		}
		clean_build_s = round_n(t_s, 3)
	}

	version := parse_electron_version(app_dir)
	bin_size := i64(os.file_size(electron_bin))
	mut app_files_size := i64(0)
	for fname in ['main.js', 'preload.js', 'index.html', 'package.json'] {
		fp := os.join_path(app_dir, fname)
		if os.exists(fp) {
			app_files_size += i64(os.file_size(fp))
		}
	}
	dist_size := dir_size_bytes(os.join_path(app_dir, 'node_modules', 'electron', 'dist')) +
		app_files_size
	disk := measure_workspace_disk_usage(app_dir, [], [], [])

	if (env['DISPLAY'] or { '' }) == '' && (env['WAYLAND_DISPLAY'] or { '' }) == '' {
		return skipped_h2h_entry(fid, name, 'electron', version, core_language, webview_engine,
			'display unavailable (DISPLAY/WAYLAND_DISPLAY unset)', build_cmd_str, clean_build_s,
			bin_size, dist_size, disk)
	}

	electron_args := ['--no-sandbox', '--disable-gpu', '--disable-dev-shm-usage', app_dir]
	mem := hooks.gui_fn(electron_bin, electron_args, rss_runs, settle_ms, 3, 100, env, true)
	if mem.status != 'ok' {
		return skipped_h2h_entry(fid, name, 'electron', version, core_language, webview_engine,
			mem.reason or { 'GUI memory measurement failed' }, build_cmd_str, clean_build_s,
			bin_size, dist_size, disk)
	}

	e2e_out := os.join_path(tmp_dir, 'electron-e2e-ipc.json')
	mut e2e_env := env.clone()
	e2e_env['BENCH_IPC_ITERS'] = '1000'
	e2e_env['BENCH_IPC_WARMUP'] = '100'
	e2e_env['BENCH_RESULT_PATH'] = e2e_out

	mut e2e_cmd := [electron_bin]
	e2e_cmd << electron_args
	e2e_res := hooks.run_fn(e2e_cmd, CmdOpts{
		env:        e2e_env
		use_env:    true
		timeout_ms: 120_000
	})
	mut e2e_details := map[string]json2.Any{}
	if e2e_res.exit_code == 0 && os.is_file(e2e_out) {
		raw_txt := os.read_file(e2e_out) or { '' }
		if decoded := json2.decode[json2.Any](raw_txt) {
			raw := decoded.as_map()
			mut samples_us := []f64{}
			mut sum_ms := 0.0
			if arr := raw['samples_ms'] {
				for item in arr.as_array() {
					ms := item.f64()
					sum_ms += ms
					samples_us << ms * 1000.0
				}
			}
			iters := (raw['iterations'] or { json2.Any(0) }).int()
			elapsed_ms := if em := raw['elapsed_ms'] { em.f64() } else { sum_ms }
			e2e_details = summarize_ipc_samples(samples_us, iters, elapsed_ms, 'us_per_ipcRenderer_invoke',
				{
					'warmup': raw['warmup'] or { json2.null }
				})
		}
	}
	if e2e_details.len == 0 {
		msg := if e2e_res.stderr.trim_space() != '' {
			e2e_res.stderr.trim_space()
		} else {
			e2e_res.stdout.trim_space()
		}
		trunc := if msg.len > 300 { msg[..300] } else { msg }
		e2e_details = {
			'status':      json2.Any('error')
			'skip_reason': json2.Any(if trunc != '' { trunc } else { 'electron e2e ipc failed' })
			'p50_us':      json2.null
			'p95_us':      json2.null
			'ops_per_sec': json2.null
		}
	}

	return build_ok_h2h_entry(fid, name, 'electron', version, core_language, webview_engine,
		build_cmd_str, clean_build_s or { 0.0 }, none, bin_size, dist_size, disk, mem,
		e2e_details)
}

fn bench_neutralinojs(apps_dir string, env map[string]string, rss_runs int, settle_ms int, hooks H2HHooks) map[string]json2.Any {
	fid := 'neutralinojs'
	name := 'Neutralinojs'
	core_language := 'C++'
	webview_engine := 'OS system webview (WebKitGTK)'
	app_dir := os.join_path(apps_dir, 'neutralinojs')
	version := probe_neu_version(hooks.which_fn, hooks.run_fn)
	build_cmd_str := 'neu update && neu build'

	if hooks.which_fn('neu') == none {
		return skipped_h2h_entry(fid, name, 'neutralinojs', version, core_language, webview_engine,
			'missing toolchain: neu', build_cmd_str, none, none, none, map[string]json2.Any{})
	}
	for stale in ['bin', 'dist', '.storage', '.tmp'] {
		sp := os.join_path(app_dir, stale)
		if os.exists(sp) {
			os.rmdir_all(sp) or {}
		}
	}

	upd_res := hooks.run_fn(['neu', 'update'], CmdOpts{
		cwd:        app_dir
		env:        env
		use_env:    true
		timeout_ms: 300_000
	})
	if upd_res.exit_code != 0 {
		return skipped_h2h_entry(fid, name, 'neutralinojs', version, core_language, webview_engine,
			'neu update failed: ${format_cmd_error(upd_res, 800)}', build_cmd_str, none,
			none, none, map[string]json2.Any{})
	}

	build_s, build_res := hooks.timed_fn(['neu', 'build'], CmdOpts{
		cwd:        app_dir
		env:        env
		use_env:    true
		timeout_ms: 300_000
	})
	if build_res.exit_code != 0 {
		return skipped_h2h_entry(fid, name, 'neutralinojs', version, core_language, webview_engine,
			'neu build failed: ${format_cmd_error(build_res, 800)}', build_cmd_str, none,
			none, none, map[string]json2.Any{})
	}
	clean_build_s := round_n(build_s, 3)

	dist_dir := os.join_path(app_dir, 'dist', 'vulpi-bench-neutralino')
	bin_path := os.join_path(dist_dir, 'vulpi-bench-neutralino-linux_x64')
	if !os.exists(bin_path) {
		return skipped_h2h_entry(fid, name, 'neutralinojs', version, core_language, webview_engine,
			'neutralinojs linux_x64 binary not produced at ${bin_path}', build_cmd_str,
			clean_build_s, none, none, map[string]json2.Any{})
	}

	bin_size := i64(os.file_size(bin_path))
	dist_size := dir_size_bytes(dist_dir)
	disk := measure_workspace_disk_usage(app_dir, ['bin', 'dist', '.storage', '.tmp'],
		[], [])

	if ldd_bin := hooks.which_fn('ldd') {
		ldd_res := hooks.run_fn([ldd_bin, bin_path], CmdOpts{
			timeout_ms: 30_000
		})
		mut missing_libs := []string{}
		for line in ldd_res.stdout.split_into_lines() {
			if line.contains('not found') {
				missing_libs << line.trim_space()
			}
		}
		if missing_libs.len > 0 {
			return skipped_h2h_entry(fid, name, 'neutralinojs', version, core_language,
				webview_engine, 'incompatible with host shared libraries on ubuntu-24.04: ${missing_libs.join('; ')}',
				build_cmd_str, clean_build_s, bin_size, dist_size, disk)
		}
	}

	if (env['DISPLAY'] or { '' }) == '' && (env['WAYLAND_DISPLAY'] or { '' }) == '' {
		return skipped_h2h_entry(fid, name, 'neutralinojs', version, core_language, webview_engine,
			'display unavailable (DISPLAY/WAYLAND_DISPLAY unset)', build_cmd_str, clean_build_s,
			bin_size, dist_size, disk)
	}

	mem := hooks.gui_fn(bin_path, [], rss_runs, settle_ms, 3, 100, env, true)
	if mem.status != 'ok' {
		return skipped_h2h_entry(fid, name, 'neutralinojs', version, core_language, webview_engine,
			mem.reason or { 'Neutralinojs GUI failed to run on host' }, build_cmd_str,
			clean_build_s, bin_size, dist_size, disk)
	}

	e2e_details := {
		'status':      json2.Any('skipped')
		'skip_reason': json2.Any('Neutralinojs E2E IPC probe not instrumented in minimal target')
	}
	return build_ok_h2h_entry(fid, name, 'neutralinojs', version, core_language, webview_engine,
		build_cmd_str, clean_build_s, none, bin_size, dist_size, disk, mem, e2e_details)
}

pub struct HeadToHeadConfig {
pub:
	frameworks     []string
	vulpi_dir      string
	examples_dir   string
	vulpi_bin      string
	apps_dir       string = os.join_path(repo_root, 'apps')
	rss_runs       int    = 3
	settle_ms      int    = 3000
	reuse_electron bool
	hooks          H2HHooks
}

// run_head_to_head runs sequential same-host head-to-head benchmarks for all selected frameworks.
pub fn run_head_to_head(cfg HeadToHeadConfig) !map[string]json2.Any {
	mut selected := h2h_framework_ids[..].clone()
	if cfg.frameworks.len > 0 {
		selected = h2h_framework_ids[..].filter(it in cfg.frameworks)
	}
	resolved_vulpi := resolve_vulpi_dir(cfg.vulpi_dir)
	resolved_examples := resolve_examples_dir(cfg.examples_dir)

	mut env_info := collect_environment([], {
		'gui_rss_runs':  cfg.rss_runs
		'gui_settle_ms': cfg.settle_ms
	})
	mut env_map := map[string]json2.Any{}
	if edec := json2.decode[json2.Any](json2.encode(env_info)) {
		env_map = edec.as_map()
	}
	env_map['versions'] = json2.Any(collect_versions(resolved_vulpi or { '' }, resolved_examples or { '' },
		cfg.apps_dir))
	if gha := collect_github_actions_metadata(os.environ()) {
		if gdec := json2.decode[json2.Any](json2.encode(gha)) {
			env_map['github_actions'] = gdec
		}
	} else {
		env_map['github_actions'] = json2.null
	}

	mut results := []json2.Any{}
	tmp_dir := os.join_path(os.temp_dir(), 'vulpi-h2h-${os.getpid()}-${time.ticks()}')
	os.mkdir_all(tmp_dir)!
	defer {
		os.rmdir_all(tmp_dir) or {}
	}

	mut disp_session := acquire_display(os.environ())
	defer {
		disp_session.close()
	}
	disp_env := disp_session.env
	if ddec := json2.decode[json2.Any](json2.encode(detect_display(disp_env))) {
		env_map['display'] = ddec
	}
	for fid in selected {
		match fid {
			'vulpi' {
				results << json2.Any(bench_vulpi(resolved_vulpi, resolved_examples, tmp_dir,
					disp_env, cfg.rss_runs, cfg.settle_ms, cfg.vulpi_bin, cfg.hooks)!)
			}
			'tauri' {
				results << json2.Any(bench_tauri(cfg.apps_dir, tmp_dir, disp_env, cfg.rss_runs,
					cfg.settle_ms, cfg.hooks)!)
			}
			'wails' {
				results << json2.Any(bench_wails(cfg.apps_dir, tmp_dir, disp_env, cfg.rss_runs,
					cfg.settle_ms, cfg.hooks)!)
			}
			'electron' {
				results << json2.Any(bench_electron(cfg.apps_dir, tmp_dir, disp_env, cfg.rss_runs,
					cfg.settle_ms, cfg.reuse_electron, cfg.hooks))
			}
			'neutralinojs' {
				results << json2.Any(bench_neutralinojs(cfg.apps_dir, disp_env, cfg.rss_runs,
					cfg.settle_ms, cfg.hooks))
			}
			else {}
		}
	}

	env_map['versions'] = json2.Any(collect_versions(resolved_vulpi or { '' }, resolved_examples or { '' },
		cfg.apps_dir))

	return {
		'schema_version':    json2.Any(schema_version)
		'generated_at':      json2.Any(env_info.timestamp_utc)
		'environment':       json2.Any(env_map)
		'frameworks':        json2.Any(results)
		'methodology_notes': json2.Any([
			json2.Any('All frameworks were built and executed sequentially on the exact same host with zero concurrent builds.'),
			json2.Any('Vulpi measures `examples/minimal` (a live WebKitGTK 4.1 GUI window with typed IPC and capability gating) staged with `v.mod` and built via `vulpi build --profile release` (`-prod -cflags "-Os -ffunction-sections -fdata-sections -fno-lto" -ldflags "-Wl,--gc-sections,--no-export-dynamic,--as-needed"` + `strip --strip-all`), using the production-compiled V compiler (`v -prod self` in CI, matching release-built `rustc`/`go`).'),
			json2.Any('Tauri v2 uses its official recommended size-optimized release profile (`opt-level = "s"`, `lto = true`, `codegen-units = 1`, `strip = true`, `panic = "abort"`).'),
			json2.Any('Wails v2 uses `-tags "desktop,production,webkit2_41" -ldflags "-s -w"` + `strip --strip-all` with an empty `GOCACHE` for clean builds and warm `GOCACHE` for incremental rebuilds.'),
			json2.Any('Electron runs `node_modules/electron/dist/electron --no-sandbox --disable-gpu --disable-dev-shm-usage` directly under Xvfb; `distribution_size_bytes` sums `electron/dist` plus app sources.'),
			json2.Any('Real dev workspace disk usage (`dev_workspace_bytes` and `dev_breakdown_bytes`) is measured immediately after clean release build (excluding `.git` and symlinks): Vulpi sums `target/`, isolated `VTMP`/`VCACHE`, and `main.v`+`v.mod`; Tauri sums `apps/tauri/target/` and Rust/HTML sources; Wails sums isolated `GOCACHE` + output binary and Go/frontend sources; Electron sums `apps/electron/node_modules/` and JS/HTML sources; Neutralinojs sums `apps/neutralinojs/{bin,dist,.storage,.tmp}/` and app resources.'),
			json2.Any('Live GUI memory uses `/proc/<pid>/smaps_rollup` PSS/RSS summed across the full descendant process tree after the window remains open and settled for 3 seconds (excluding `Xvfb` itself).'),
			json2.Any('Any framework whose toolchain, build, or OS shared library dependency is unavailable on the runner is recorded honestly as `skipped` with its exact error.'),
		])
	}
}

fn opt_any_i64(m map[string]json2.Any, key string) ?i64 {
	v := m[key] or { return none }
	if v is json2.Null {
		return none
	}
	return v.i64()
}

fn opt_any_int(m map[string]json2.Any, key string) ?int {
	v := m[key] or { return none }
	if v is json2.Null {
		return none
	}
	return v.int()
}

fn opt_any_f64(m map[string]json2.Any, key string) ?f64 {
	v := m[key] or { return none }
	if v is json2.Null {
		return none
	}
	return v.f64()
}

fn opt_any_str(m map[string]json2.Any, key string) string {
	v := m[key] or { return 'n/a' }
	if v is json2.Null || v.str() == '' {
		return 'n/a'
	}
	return v.str()
}

// render_head_to_head_markdown renders a Markdown comparison table from head_to_head JSON.
pub fn render_head_to_head_markdown(report map[string]json2.Any) string {
	env := if e := report['environment'] { e.as_map() } else { map[string]json2.Any{} }
	vers := if v := env['versions'] { v.as_map() } else { map[string]json2.Any{} }
	gha := if g := env['github_actions'] {
		if g is json2.Null { map[string]json2.Any{} } else { g.as_map() }
	} else {
		map[string]json2.Any{}
	}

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
		'# Head-to-Head Competitor Benchmarks (Same Host)',
		'',
		'- **Schema version:** `${(report['schema_version'] or { json2.Any(schema_version) }).str()}`',
		'- **Generated (UTC):** `${(report['generated_at'] or { json2.Any('unknown') }).str()}`',
		'- **OS / Kernel:** `${(env['os'] or { json2.Any('') }).str()} ${(env['os_release'] or { json2.Any('') }).str()}` (`${(env['arch'] or { json2.Any('') }).str()}`) · `${(env['kernel'] or { json2.Any('') }).str()}`',
		'- **CPU / RAM:** `${cpu_model}` (${(env['cpu_count'] or { json2.Any(0) }).int()} cores) · `${ram_mib} MiB`',
	]
	if ru := gha['run_url'] {
		if ru !is json2.Null && ru.str() != '' {
			lines << '- **GitHub Actions Run:** ${ru.str()}'
		}
	}
	lines << '- **Versions:** Vulpi `${opt_any_str(vers, 'vulpi')}` · V `${opt_any_str(vers, 'v')}` · Rust `${opt_any_str(vers, 'rustc')}` (Tauri `${opt_any_str(vers, 'tauri')}`) · Go `${opt_any_str(vers, 'go')}` (Wails `${opt_any_str(vers, 'wails')}`) · Node `${opt_any_str(vers, 'node')}` (Electron `${opt_any_str(vers, 'electron')}`) · Neutralinojs CLI `${opt_any_str(vers, 'neutralinojs_cli')}`'
	lines << ''
	lines << '| Framework | Status | Clean Build (s) | Incr Rebuild (s) | Stripped Binary | Shippable Dist | Dev Workspace | Live Tree PSS (3s) | Live Tree RSS (3s) | Procs | E2E IPC p50 / p95 (µs) | E2E IPC ops/s |'
	lines << '|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|'

	fws := if f := report['frameworks'] { f.as_array() } else { []json2.Any{} }
	mut has_dev_ws := false
	mut skips := []map[string]json2.Any{}

	for fw_any in fws {
		fw := fw_any.as_map()
		if fw['dev_workspace_bytes'] or { json2.null } !is json2.Null {
			has_dev_ws = true
		}
		if (fw['status'] or { json2.Any('') }).str() != 'ok' {
			skips << fw
		}
		clean_s := if cs := opt_any_f64(fw, 'clean_build_s') {
			fmt_fixed(cs, 2)
		} else {
			'n/a'
		}
		inc_s := if ins := opt_any_f64(fw, 'incremental_rebuild_s') {
			fmt_fixed(ins, 2)
		} else {
			'n/a'
		}
		p50 := opt_any_f64(fw, 'e2e_ipc_rtt_p50_us')
		p95 := opt_any_f64(fw, 'e2e_ipc_rtt_p95_us')
		ipc_str := if p50 != none && p95 != none {
			'${fmt_fixed(p50, 1)} / ${fmt_fixed(p95, 1)}'
		} else {
			'n/a'
		}
		ops_str := if ops := opt_any_f64(fw, 'e2e_ipc_ops_per_sec') {
			fmt_comma_f64(ops, 1)
		} else {
			'n/a'
		}
		procs := if pc := opt_any_int(fw, 'process_count') { '${pc}' } else { 'n/a' }
		lines << '| `${(fw['name'] or { json2.Any('') }).str()}` | `${(fw['status'] or { json2.Any('') }).str()}` | ${clean_s} | ${inc_s} | ${fmt_mib(opt_any_i64(fw, 'binary_size_bytes'))} | ${fmt_mib(opt_any_i64(fw, 'distribution_size_bytes'))} | ${fmt_mib(opt_any_i64(fw, 'dev_workspace_bytes'))} | ${fmt_kib_as_mib(opt_any_int(fw, 'live_webview_tree_pss_kib'))} | ${fmt_kib_as_mib(opt_any_int(fw, 'live_webview_tree_rss_kib'))} | ${procs} | ${ipc_str} | ${ops_str} |'
	}

	if has_dev_ws {
		lines << ''
		lines << '## Dev Workspace Disk Usage (After Clean Release Build)'
		lines << ''
		lines << '| Framework | Total Dev Workspace | Build Cache / `target/` | `node_modules` | Sources & Assets |'
		lines << '|---|---:|---:|---:|---:|'
		for fw_any in fws {
			fw := fw_any.as_map()
			bd := if b := fw['dev_breakdown_bytes'] {
				if b is json2.Null { map[string]json2.Any{} } else { b.as_map() }
			} else {
				map[string]json2.Any{}
			}
			lines << '| `${(fw['name'] or { json2.Any('') }).str()}` | ${fmt_mib(opt_any_i64(fw, 'dev_workspace_bytes'))} | ${fmt_mib(opt_any_i64(bd, 'target_or_build_cache'))} | ${fmt_mib(opt_any_i64(bd, 'node_modules'))} | ${fmt_mib(opt_any_i64(bd, 'sources_and_assets'))} |'
		}
	}

	if skips.len > 0 {
		lines << ''
		lines << '## Skipped / Notes'
		lines << ''
		for fw in skips {
			lines << '- **`${(fw['id'] or { json2.Any('') }).str()}` (`${(fw['status'] or { json2.Any('') }).str()}`):** ${(fw['skip_reason'] or { json2.null }).str()}'
		}
	}

	lines << ''
	lines << '## Methodology Notes'
	lines << ''
	notes := if n := report['methodology_notes'] { n.as_array() } else { []json2.Any{} }
	for note in notes {
		lines << '- ${note.str()}'
	}

	mut sb := strings.new_builder(2048)
	for line in lines {
		sb.write_string(line)
		sb.write_u8(`\n`)
	}
	return sb.str()
}
