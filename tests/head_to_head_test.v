module tests

import benchlib
import os
import regex
import time
import x.json2

fn test_touched_comment_always_restores_original_bytes() {
	tmp := os.join_path(os.temp_dir(), 'vh2h_touch_${os.getpid()}_${time.ticks()}')
	os.mkdir_all(tmp)!
	defer {
		os.rmdir_all(tmp) or {}
	}
	src := os.join_path(tmp, 'main.v')
	original := 'module main\nfn main() {}\n'
	os.write_file(src, original)!

	orig_bytes := benchlib.begin_touched_comment(src, '// temp comment')!
	assert os.read_file(src)!.contains('// temp comment')
	benchlib.restore_touched_file(src, orig_bytes)
	assert os.read_file(src)! == original
}

fn test_summarize_ipc_samples_computes_percentiles_and_ops() {
	samples := [100.0, 200.0, 300.0, 400.0, 500.0]
	res := benchlib.summarize_ipc_samples(samples, 1000, 250.0, 'us_per_call', map[string]json2.Any{})
	assert (res['status'] or { json2.Any('') }).str() == 'ok'
	assert (res['p50_us'] or { json2.Any(0.0) }).f64() == 300.0
	assert (res['p95_us'] or { json2.Any(0.0) }).f64() == 500.0
	assert (res['ops_per_sec'] or { json2.Any(0.0) }).f64() == 4000.0

	empty := benchlib.summarize_ipc_samples([], 0, 0.0, 'us', map[string]json2.Any{})
	assert (empty['status'] or { json2.Any('') }).str() == 'error'
	assert (empty['p50_us'] or { json2.null }) is json2.Null
}

fn test_collect_github_actions_metadata() {
	assert benchlib.collect_github_actions_metadata(map[string]string{}) == none
	meta := benchlib.collect_github_actions_metadata({
		'GITHUB_SERVER_URL': 'https://github.com'
		'GITHUB_REPOSITORY': 'vulpi-apps/benchmarks'
		'GITHUB_RUN_ID':     '123456789'
		'GITHUB_RUN_NUMBER': '42'
		'GITHUB_WORKFLOW':   'Competitors Benchmark'
	}) or {
		assert false, 'expected metadata'
		return
	}
	assert meta.run_url == 'https://github.com/vulpi-apps/benchmarks/actions/runs/123456789'
	assert meta.run_number or { '' } == '42'
}

fn test_manifest_version_parsers() {
	assert benchlib.parse_wails_version(os.join_path(benchlib.repo_root, 'apps', 'wails')) or {
		''
	} == 'v2.10.1'
	assert benchlib.parse_tauri_version(os.join_path(benchlib.repo_root, 'apps', 'tauri')) or {
		''
	} == '2'

	tmp := os.join_path(os.temp_dir(), 'vh2h_ver_${os.getpid()}_${time.ticks()}')
	os.mkdir_all(tmp)!
	defer {
		os.rmdir_all(tmp) or {}
	}
	os.write_file(os.join_path(tmp, 'Cargo.lock'), '[[package]]\nname = "tauri"\nversion = "2.5.1"\n')!
	assert benchlib.parse_tauri_version(tmp) or { '' } == '2.5.1'
}

fn test_tauri_build_rs_and_icon_present() {
	build_rs := os.read_file(os.join_path(benchlib.repo_root, 'apps', 'tauri', 'build.rs'))!
	assert build_rs.contains('tauri_build::build()')
	icon := os.join_path(benchlib.repo_root, 'apps', 'tauri', 'icons', 'icon.png')
	assert os.is_file(icon)
	bytes := os.read_bytes(icon)!
	assert bytes.len >= 8
	assert bytes[..8] == [u8(0x89), `P`, `N`, `G`, 0x0d, 0x0a, 0x1a, 0x0a]
}

fn test_probe_neu_version_skips_ascii_art() {
	ascii_art := '_   _            _             _ _             _\nneu CLI: v11.3.1\n'
	ver := benchlib.probe_neu_version(fn (_ string) ?string {
		return '/usr/bin/neu'
	}, fn [ascii_art] (_ []string, _ benchlib.CmdOpts) benchlib.CmdResult {
		return benchlib.CmdResult{
			exit_code: 0
			stdout:    ascii_art
		}
	}) or { '' }
	assert ver == 'neu CLI: v11.3.1'
}

fn test_early_exit_is_detected_and_never_reported_ok() {
	$if !linux {
		return
	}
	tmp := os.join_path(os.temp_dir(), 'vh2h_early_${os.getpid()}_${time.ticks()}')
	os.mkdir_all(tmp)!
	defer {
		os.rmdir_all(tmp) or {}
	}
	script := os.join_path(tmp, 'crash.sh')
	os.write_file(script, "#!/bin/sh\necho 'libwebkit2gtk-4.0.so.37: cannot open shared object file' >&2\nexit 127\n")!
	os.chmod(script, 0o755)!

	res := benchlib.measure_settled_gui_tree(script, [], 1, 400, 1, 100, map[string]string{},
		false)
	assert res.status == 'early_exit'
	assert (res.reason or { '' }).contains('libwebkit2gtk-4.0.so.37')
	assert res.live_webview_tree_pss_kib == none
}

fn test_settled_multi_process_tree_measures_pss_and_rss() {
	$if !linux {
		return
	}
	tmp := os.join_path(os.temp_dir(), 'vh2h_settled_${os.getpid()}_${time.ticks()}')
	os.mkdir_all(tmp)!
	defer {
		os.rmdir_all(tmp) or {}
	}
	script := os.join_path(tmp, 'gui_mock.sh')
	os.write_file(script, '#!/bin/sh\nsleep 2 &\nwait\n')!
	os.chmod(script, 0o755)!

	res := benchlib.measure_settled_gui_tree(script, [], 1, 250, 2, 50, map[string]string{},
		false)
	assert res.status == 'ok'
	assert res.process_count or { 0 } >= 2
	assert res.live_webview_tree_rss_kib or { 0 } > 0
	if res.pss_complete or { false } {
		assert res.live_webview_tree_pss_kib or { 0 } > 0
	}
}

fn test_missing_toolchains_skip_honestly_and_render_markdown() {
	report := benchlib.run_head_to_head(
		rss_runs:  1
		settle_ms: 100
		hooks:     benchlib.H2HHooks{
			which_fn: fn (_ string) ?string {
				return none
			}
		}
	)!
	assert (report['schema_version'] or { json2.Any('') }).str() == '3.0.0'
	fws := (report['frameworks'] or { json2.Any([]json2.Any{}) }).as_array()
	mut ids := []string{}
	for fw_any in fws {
		fw := fw_any.as_map()
		ids << (fw['id'] or { json2.Any('') }).str()
		assert (fw['status'] or { json2.Any('') }).str() == 'skipped'
		assert (fw['skip_reason'] or { json2.Any('') }).str() != ''
		assert (fw['live_webview_tree_pss_kib'] or { json2.null }) is json2.Null
	}
	assert ids == ['vulpi', 'tauri', 'wails', 'electron', 'neutralinojs']

	md := benchlib.render_head_to_head_markdown(report)
	assert md.contains('# Head-to-Head Competitor Benchmarks (Same Host)')
	assert md.contains('| Framework | Status | Clean Build (s) | Incr Rebuild (s) | Stripped Binary | Shippable Dist | Dev Workspace |')
	assert md.contains('`Vulpi (examples/minimal)`')
	assert md.contains('`Tauri v2`')
	assert md.contains('`Wails v2`')
	assert md.contains('`Electron`')
	assert md.contains('`Neutralinojs`')
}

fn test_measure_workspace_disk_usage_excludes_git_and_symlinks() {
	tmp := os.join_path(os.temp_dir(), 'vh2h_disk_${os.getpid()}_${time.ticks()}')
	os.mkdir_all(tmp)!
	defer {
		os.rmdir_all(tmp) or {}
	}
	ws := os.join_path(tmp, 'app')
	os.mkdir_all(os.join_path(ws, '.git'))!
	os.write_file(os.join_path(ws, '.git', 'pack'), 'g'.repeat(5000))!
	os.mkdir_all(os.join_path(ws, 'src'))!
	os.write_file(os.join_path(ws, 'src', 'main.rs'), 'a'.repeat(100))!
	os.mkdir_all(os.join_path(ws, 'target', 'release'))!
	os.write_file(os.join_path(ws, 'target', 'release', 'app'), 'b'.repeat(2000))!
	os.mkdir_all(os.join_path(ws, 'node_modules', 'pkg'))!
	os.write_file(os.join_path(ws, 'node_modules', 'pkg', 'index.js'), 'c'.repeat(300))!
	os.symlink(os.join_path(ws, 'src', 'main.rs'), os.join_path(ws, 'src', 'link.rs'))!

	ext_cache := os.join_path(tmp, 'gocache')
	os.mkdir_all(ext_cache)!
	os.write_file(os.join_path(ext_cache, 'obj.a'), 'd'.repeat(400))!
	ext_bin := os.join_path(tmp, 'out-bin')
	os.write_file(ext_bin, 'e'.repeat(50))!

	res := benchlib.measure_workspace_disk_usage(ws, ['target'], [ext_cache], [ext_bin])
	bd := (res['dev_breakdown_bytes'] or { json2.Any(map[string]json2.Any{}) }).as_map()
	assert (bd['sources_and_assets'] or { json2.Any(0) }).i64() == 100
	assert (bd['target_or_build_cache'] or { json2.Any(0) }).i64() == 2450
	assert (bd['node_modules'] or { json2.Any(0) }).i64() == 300
	assert (res['dev_workspace_bytes'] or { json2.Any(0) }).i64() == 2850
}

@[heap]
struct H2HRecorder {
mut:
	cmds [][]string
	envs []map[string]string
}

fn test_bench_vulpi_stages_workspace_runs_release_cli_and_measures_disk() {
	tmp := os.join_path(os.temp_dir(), 'vh2h_vulpi_${os.getpid()}_${time.ticks()}')
	os.mkdir_all(tmp)!
	defer {
		os.rmdir_all(tmp) or {}
	}
	vulpi_dir := os.join_path(tmp, 'vulpi')
	os.mkdir_all(os.join_path(vulpi_dir, 'webview'))!
	os.write_file(os.join_path(vulpi_dir, 'v.mod'), "Module { name: 'vulpi' version: '0.16.3' }\n")!
	os.write_file(os.join_path(vulpi_dir, 'webview', 'webview.v'), 'module webview\n')!

	examples_dir := os.join_path(tmp, 'examples')
	os.mkdir_all(os.join_path(examples_dir, 'minimal'))!
	orig_main := 'module main\nfn main() {}\n'
	os.write_file(os.join_path(examples_dir, 'minimal', 'main.v'), orig_main)!

	fake_cli := os.join_path(tmp, 'vulpi-cli')
	os.write_file(fake_cli, '#!/bin/sh\nexit 0\n')!
	tmp_dir := os.join_path(tmp, 'tmp')
	os.mkdir_all(tmp_dir)!

	mut rec := &H2HRecorder{}

	fake_run := fn [mut rec, fake_cli] (cmd []string, opts benchlib.CmdOpts) benchlib.CmdResult {
		rec.cmds << cmd.clone()
		if cmd.len > 0 && cmd[0] == fake_cli {
			rec.envs << opts.env.clone()
			out_bin := os.join_path(opts.cwd, 'target', 'release', 'vulpi_minimal')
			os.mkdir_all(os.dir(out_bin)) or {}
			os.write_file(out_bin, 'ELF' + '\x00'.repeat(997)) or {}
			vtmp := opts.env['VTMP'] or { '' }
			if vtmp != '' {
				os.mkdir_all(vtmp) or {}
				os.write_file(os.join_path(vtmp, 'tmp.c'), 'c'.repeat(200)) or {}
			}
			return benchlib.CmdResult{
				exit_code: 0
			}
		}
		if cmd.len >= 3 && cmd[0] == 'v' && cmd[1] == 'run'
			&& cmd[2].ends_with('run_e2e_ipc_bench.vsh') {
			out_p := opts.env['OUTPUT'] or { '' }
			os.write_file(out_p, '{"batches":50,"batch_size":100,"iterations":5000,"elapsed_ms":500.0,"ops_per_sec":10000.0,"rtt_us":{"unit":"us_per_round_trip_batch_mean","p50_us":100.0,"p95_us":120.0,"min_us":80.0,"max_us":150.0,"mean_us":102.0}}') or {}
			return benchlib.CmdResult{
				exit_code: 0
			}
		}
		return benchlib.CmdResult{
			exit_code: 0
			stdout:    'v0.16.3\n'
		}
	}

	fake_gui := fn (_ string, _ []string, _ int, _ int, _ int, _ int, _ map[string]string, _ bool) benchlib.SettledGuiTreeReport {
		return benchlib.SettledGuiTreeReport{
			status:                    'ok'
			method:                    'linux_proc_smaps_rollup'
			settle_ms:                 100
			runs_observed:             1
			pss_complete:              true
			live_webview_tree_pss_kib: 100000
			live_webview_tree_rss_kib: 150000
			peak_pss_kib:              100000
			peak_rss_kib:              150000
			pss_samples_kib:           [100000]
			rss_samples_kib:           [150000]
			process_count:             3
			processes:                 []
		}
	}

	hooks := benchlib.H2HHooks{
		which_fn: fn (_ string) ?string {
			return '/usr/bin/v'
		}
		run_fn:   fake_run
		gui_fn:   fake_gui
	}

	entry := benchlib.bench_vulpi(vulpi_dir, examples_dir, tmp_dir, {
		'DISPLAY': ':99'
	}, 1, 100, fake_cli, hooks)!

	assert (entry['status'] or { json2.Any('') }).str() == 'ok'
	assert (entry['binary_size_bytes'] or { json2.Any(0) }).i64() == 1000
	bd := (entry['dev_breakdown_bytes'] or { json2.Any(map[string]json2.Any{}) }).as_map()
	assert (bd['target_or_build_cache'] or { json2.Any(0) }).i64() == 1200
	assert (bd['node_modules'] or { json2.Any(0) }).i64() == 0
	assert (bd['sources_and_assets'] or { json2.Any(0) }).i64() > 0
	assert (entry['dev_workspace_bytes'] or { json2.Any(0) }).i64() == (bd['target_or_build_cache'] or {
		json2.Any(0)
	}).i64() + (bd['node_modules'] or { json2.Any(0) }).i64() + (bd['sources_and_assets'] or {
		json2.Any(0)
	}).i64()

	mut cli_calls := [][]string{}
	for c in rec.cmds {
		if c.len > 0 && c[0] == fake_cli {
			cli_calls << c
		}
	}
	assert cli_calls.len == 2
	assert cli_calls[0] == [fake_cli, 'build', '--profile', 'release', '.']
	assert rec.envs.len == 2
	assert 'VJOBS' !in rec.envs[0]
	assert os.read_file(os.join_path(examples_dir, 'minimal', 'main.v'))! == orig_main

	_ = benchlib.bench_vulpi(vulpi_dir, examples_dir, tmp_dir, {
		'DISPLAY': ':99'
		'VJOBS':   '2'
	}, 1, 100, fake_cli, hooks)!
	assert (rec.envs[rec.envs.len - 1]['VJOBS'] or { '' }) == '2'
}

fn test_render_head_to_head_markdown_includes_disk_breakdown_table() {
	report := {
		'schema_version':    json2.Any('3.0.0')
		'generated_at':      json2.Any('2026-12-13T19:00:00Z')
		'environment':       json2.Any({
			'os':            json2.Any('Linux')
			'os_release':    json2.Any('6.8')
			'arch':          json2.Any('x86_64')
			'kernel':        json2.Any('Linux')
			'cpu_count':     json2.Any(4)
			'ram_total_mib': json2.Any(16000)
			'versions':      json2.Any(map[string]json2.Any{})
		})
		'frameworks':        json2.Any([
			json2.Any({
				'id':                        json2.Any('vulpi')
				'name':                      json2.Any('Vulpi (examples/minimal)')
				'status':                    json2.Any('ok')
				'clean_build_s':             json2.Any(40.0)
				'incremental_rebuild_s':     json2.Any(18.0)
				'binary_size_bytes':         json2.Any(2097152)
				'distribution_size_bytes':   json2.Any(2097152)
				'dev_workspace_bytes':       json2.Any(5242880)
				'dev_breakdown_bytes':       json2.Any({
					'target_or_build_cache': json2.Any(5240000)
					'node_modules':          json2.Any(0)
					'sources_and_assets':    json2.Any(2880)
				})
				'live_webview_tree_pss_kib': json2.Any(204800)
				'live_webview_tree_rss_kib': json2.Any(307200)
				'process_count':             json2.Any(3)
				'e2e_ipc_rtt_p50_us':        json2.Any(110.0)
				'e2e_ipc_rtt_p95_us':        json2.Any(130.0)
				'e2e_ipc_ops_per_sec':       json2.Any(9000.0)
			}),
		])
		'methodology_notes': json2.Any([]json2.Any{})
	}
	md := benchlib.render_head_to_head_markdown(report)
	assert md.contains('## Dev Workspace Disk Usage (After Clean Release Build)')
	assert md.contains('5.00 MiB (5,242,880 B)')
}

fn test_ci_benchmark_workflows_use_vprod_self_and_no_throttling() {
	for wf_name in ['competitors-benchmark.yml', 'dez-benchmark.yml'] {
		wf := os.read_file(os.join_path(benchlib.repo_root, '.github', 'workflows', wf_name))!
		assert wf.contains('v -prod self')
		assert !wf.contains('systemd-run')
		assert !wf.contains('VJOBS')
		assert !wf.contains('-no-parallel')
	}
}

fn test_ci_workflow_dynamically_resolves_vulpi_release() {
	ci_wf := os.read_file(os.join_path(benchlib.repo_root, '.github', 'workflows', 'ci.yml'))!
	assert ci_wf.contains('gh release view --repo vulpi-apps/vulpi --json tagName -q .tagName')
	assert ci_wf.contains(r'ref: ${{ steps.resolve_vulpi.outputs.ref }}')
	mut re := regex.regex_opt(r'ref:\s*v0\.')!
	s, _ := re.find(ci_wf)
	assert s == -1
}
