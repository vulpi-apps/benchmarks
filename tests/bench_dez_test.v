module tests

import benchlib
import json2
import net
import os
import time

fn test_tauri_disk_usage_partitions_target_node_modules_sidecars_and_sources() {
	tmp := os.join_path(os.temp_dir(), 'vdez_tauri_${os.getpid()}_${time.ticks()}')
	os.mkdir_all(tmp)!
	defer {
		os.rmdir_all(tmp) or {}
	}
	root := os.join_path(tmp, 'dez-tauri')
	os.mkdir_all(os.join_path(root, '.git'))!
	os.write_file(os.join_path(root, '.git', 'pack'), 'g'.repeat(9000))!
	os.mkdir_all(os.join_path(root, 'src-tauri', 'target', 'release'))!
	os.write_file(os.join_path(root, 'src-tauri', 'target', 'release', 'dez'), 't'.repeat(5000))!
	os.mkdir_all(os.join_path(root, 'src-tauri', 'binaries'))!
	os.write_file(os.join_path(root, 'src-tauri', 'binaries', 'dez-ffmpeg'), 'f'.repeat(1200))!
	os.mkdir_all(os.join_path(root, 'src-tauri', 'fonts'))!
	os.write_file(os.join_path(root, 'src-tauri', 'fonts', 'inter.ttf'), 'o'.repeat(300))!
	os.mkdir_all(os.join_path(root, 'src-tauri', 'libs'))!
	os.write_file(os.join_path(root, 'src-tauri', 'libs', 'three.js'), 'l'.repeat(200))!
	os.mkdir_all(os.join_path(root, 'src-tauri', 'builtin-apps'))!
	os.write_file(os.join_path(root, 'src-tauri', 'builtin-apps', 'app.html'), 'a'.repeat(100))!
	os.mkdir_all(os.join_path(root, 'node_modules', 'vue'))!
	os.write_file(os.join_path(root, 'node_modules', 'vue', 'index.js'), 'n'.repeat(800))!
	os.mkdir_all(os.join_path(root, 'src'))!
	os.write_file(os.join_path(root, 'src', 'main.ts'), 's'.repeat(250))!
	os.symlink(os.join_path(root, 'src', 'main.ts'), os.join_path(root, 'src', 'link.ts'))!

	res := benchlib.measure_dez_disk_usage(root, 'tauri', [])!
	brk := (res['breakdown'] or { json2.Any(map[string]json2.Any{}) }).as_map()
	assert (brk['rust_target_bytes'] or { json2.Any(0) }).i64() == 5000
	assert (brk['node_modules_bytes'] or { json2.Any(0) }).i64() == 800
	assert (brk['bundled_sidecars_and_resources_bytes'] or { json2.Any(0) }).i64() == 1800
	assert (brk['sources_and_dist_bytes'] or { json2.Any(0) }).i64() == 250
	assert (res['total_bytes'] or { json2.Any(0) }).i64() == 7850
	assert (res['framework_overhead_bytes'] or { json2.Any(0) }).i64() == 6050
}

fn test_vulpi_disk_usage_includes_target_and_isolated_v_caches() {
	tmp := os.join_path(os.temp_dir(), 'vdez_vulpi_${os.getpid()}_${time.ticks()}')
	os.mkdir_all(tmp)!
	defer {
		os.rmdir_all(tmp) or {}
	}
	root := os.join_path(tmp, 'dez-vulpi')
	os.mkdir_all(os.join_path(root, '.git'))!
	os.write_file(os.join_path(root, '.git', 'objects'), 'g'.repeat(4000))!
	os.mkdir_all(os.join_path(root, 'target', 'release'))!
	os.write_file(os.join_path(root, 'target', 'release', 'dez'), 'v'.repeat(2000))!
	os.mkdir_all(os.join_path(root, 'src-vulpi', 'binaries'))!
	os.write_file(os.join_path(root, 'src-vulpi', 'binaries', 'dez-deno'), 'd'.repeat(1500))!
	os.mkdir_all(os.join_path(root, 'node_modules', 'vite'))!
	os.write_file(os.join_path(root, 'node_modules', 'vite', 'index.js'), 'n'.repeat(600))!
	os.write_file(os.join_path(root, 'src-vulpi', 'main.v'), 'm'.repeat(150))!

	vtmp := os.join_path(tmp, 'vtmp')
	vcache := os.join_path(tmp, 'vcache')
	os.mkdir_all(vtmp)!
	os.mkdir_all(vcache)!
	os.write_file(os.join_path(vtmp, 'dez.tmp.c'), 'c'.repeat(400))!
	os.write_file(os.join_path(vcache, 'mod.o'), 'o'.repeat(300))!

	res := benchlib.measure_dez_disk_usage(root, 'vulpi', [vtmp, vcache])!
	brk := (res['breakdown'] or { json2.Any(map[string]json2.Any{}) }).as_map()
	assert (brk['vulpi_build_bytes'] or { json2.Any(0) }).i64() == 2700
	assert (brk['node_modules_bytes'] or { json2.Any(0) }).i64() == 600
	assert (brk['bundled_sidecars_and_resources_bytes'] or { json2.Any(0) }).i64() == 1500
	assert (brk['sources_and_dist_bytes'] or { json2.Any(0) }).i64() == 150
	assert (res['total_bytes'] or { json2.Any(0) }).i64() == 4950
	assert (res['framework_overhead_bytes'] or { json2.Any(0) }).i64() == 3450
}

fn test_skips_honestly_when_display_or_drivers_missing() {
	tmp := os.join_path(os.temp_dir(), 'vdez_wd_skip_${os.getpid()}_${time.ticks()}')
	os.mkdir_all(tmp)!
	defer {
		os.rmdir_all(tmp) or {}
	}
	fake_bin := os.join_path(tmp, 'dez')
	os.write_file(fake_bin, 'ELF')!

	res_nodisp := benchlib.measure_dez_webdriver_ipc_and_startup('vulpi', fake_bin, tmp,
		map[string]string{}, 20, 200, 60.0, benchlib.DezHooks{})
	assert (res_nodisp.e2e_ipc_details['status'] or { json2.Any('') }).str() == 'skipped'
	assert (res_nodisp.e2e_ipc_details['skip_reason'] or { json2.Any('') }).str().contains('display unavailable')

	res_nodriver := benchlib.measure_dez_webdriver_ipc_and_startup('vulpi', fake_bin, tmp,
		{
			'DISPLAY': ':99'
		}, 20, 200, 60.0, benchlib.DezHooks{
			driver_fn: fn (_ map[string]string) ?string {
				return none
			}
		})
	assert (res_nodriver.e2e_ipc_details['status'] or { json2.Any('') }).str() == 'skipped'
	assert (res_nodriver.e2e_ipc_details['skip_reason'] or { json2.Any('') }).str().contains('WebKitWebDriver')
}

fn handle_fake_webdriver(mut listener net.TcpListener) {
	mut call_idx := 0
	for _ in 0 .. 10 {
		mut conn := listener.accept() or { break }
		mut buf := []u8{len: 8192}
		n := conn.read(mut buf) or {
			conn.close() or {}
			continue
		}
		req_str := buf[..n].bytestr()
		first_line := req_str.all_before('\r\n')
		parts := first_line.fields()
		method := if parts.len >= 1 { parts[0] } else { 'GET' }
		path := if parts.len >= 2 { parts[1] } else { '/' }

		mut body := '{"value":null}'
		if method == 'POST' && path == '/session' {
			body = '{"value":{"sessionId":"sess-123"}}'
		} else if method == 'POST' && path == '/session/sess-123/timeouts' {
			body = '{"value":null}'
		} else if method == 'POST' && path == '/session/sess-123/execute/async' {
			call_idx++
			if call_idx == 1 {
				body = '{"value":true}'
			} else {
				body = '{"value":{"ok":true,"samplesUs":[100.0,150.0,200.0,250.0],"elapsedMs":1.0}}'
			}
		} else if method == 'DELETE' {
			body = '{"value":null}'
		}

		resp := 'HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: ${body.len}\r\nConnection: close\r\n\r\n${body}'
		conn.write_string(resp) or {}
		conn.close() or {}
		if method == 'DELETE' {
			break
		}
	}
}

fn test_webdriver_client_measures_startup_and_ipc_samples() {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	port := int(listener.addr()!.port()!)
	t := spawn handle_fake_webdriver(mut listener)

	tmp := os.join_path(os.temp_dir(), 'vdez_wd_srv_${os.getpid()}_${time.ticks()}')
	os.mkdir_all(tmp)!
	defer {
		listener.close() or {}
		t.wait()
		os.rmdir_all(tmp) or {}
	}

	fake_bin := os.join_path(tmp, 'dez')
	os.write_file(fake_bin, 'ELF')!

	res := benchlib.measure_dez_webdriver_ipc_and_startup('vulpi', fake_bin, tmp, {
		'DISPLAY': ':99'
	}, 2, 4, 60.0, benchlib.DezHooks{
		driver_fn:    fn (_ map[string]string) ?string {
			return '/usr/bin/WebKitWebDriver'
		}
		free_port_fn: fn [port] () !int {
			return port
		}
		wait_port_fn: fn (_ int, _ f64) bool {
			return true
		}
		spawn_bg_fn:  fn (_ []string, _ string, _ map[string]string) !benchlib.SpawnedProcess {
			return benchlib.SpawnedProcess{}
		}
	})

	assert res.startup_to_visible_ms != none
	details := res.e2e_ipc_details
	assert (details['status'] or { json2.Any('') }).str() == 'ok'
	assert (details['p50_us'] or { json2.Any(0.0) }).f64() == 175.0
	assert (details['p95_us'] or { json2.Any(0.0) }).f64() == 250.0
	assert (details['ops_per_sec'] or { json2.Any(0.0) }).f64() == 4000.0
}

fn test_missing_dirs_skip_honestly_and_render_markdown() {
	report := benchlib.run_dez_comparison(rss_runs: 1, settle_ms: 100)!
	assert (report['schema_version'] or { json2.Any('') }).str() == '3.0.0'
	targets := (report['targets'] or { json2.Any([]json2.Any{}) }).as_array()
	mut ids := []string{}
	for t_any in targets {
		t := t_any.as_map()
		ids << (t['id'] or { json2.Any('') }).str()
		assert (t['status'] or { json2.Any('') }).str() == 'skipped'
		assert (t['skip_reason'] or { json2.Any('') }).str() != ''
	}
	assert ids == ['dez-tauri', 'dez-vulpi']

	md := benchlib.render_dez_comparison_markdown(report)
	assert md.contains('# Dez Real-App Comparison (`Vulpi` vs `Tauri v2`)')
	assert md.contains('## Dez Disk Usage Breakdown (Clean Release vs Combined Dev+Release)')
	assert md.contains('`Dez (Tauri v2 baseline)`')
	assert md.contains('`Dez (Vulpi)`')
}

fn test_bench_dez_tauri_and_vulpi_end_to_end_mocked() {
	tmp := os.join_path(os.temp_dir(), 'vdez_e2e_${os.getpid()}_${time.ticks()}')
	os.mkdir_all(tmp)!
	defer {
		os.rmdir_all(tmp) or {}
	}
	tauri_dir := os.join_path(tmp, 'dez-tauri')
	os.mkdir_all(os.join_path(tauri_dir, 'src-tauri', 'src'))!
	os.write_file(os.join_path(tauri_dir, 'package.json'), '{"name":"dez"}')!
	os.write_file(os.join_path(tauri_dir, 'src-tauri', 'Cargo.toml'), '[package]\nname="dez"\n')!
	os.write_file(os.join_path(tauri_dir, 'src-tauri', 'src', 'main.rs'), 'fn main() {}\n')!

	vulpi_dez_dir := os.join_path(tmp, 'dez-vulpi')
	os.mkdir_all(os.join_path(vulpi_dez_dir, 'src-vulpi'))!
	os.write_file(os.join_path(vulpi_dez_dir, 'package.json'), '{"name":"dez"}')!
	os.write_file(os.join_path(vulpi_dez_dir, 'v.mod'), "Module { name: 'dez' }\n")!
	os.write_file(os.join_path(vulpi_dez_dir, 'src-vulpi', 'main.v'), 'fn main() {}\n')!

	vulpi_dir := os.join_path(tmp, 'vulpi')
	os.mkdir_all(os.join_path(vulpi_dir, 'webview'))!
	os.write_file(os.join_path(vulpi_dir, 'v.mod'), "Module { name: 'vulpi' }\n")!
	os.write_file(os.join_path(vulpi_dir, 'webview', 'webview.v'), 'module webview\n')!

	fake_run := fn [tmp] (cmd []string, opts benchlib.CmdOpts) benchlib.CmdResult {
		cwd_p := if opts.cwd != '' { opts.cwd } else { tmp }
		if cmd.len >= 4 && cmd[..4] == ['npx', 'tauri', 'build', '--no-bundle'] {
			out := os.join_path(cwd_p, 'src-tauri', 'target', 'release', 'dez')
			os.mkdir_all(os.dir(out)) or {}
			os.write_file(out, 'T'.repeat(4000)) or {}
		} else if cmd.len >= 5 && cmd[..5] == ['npx', 'tauri', 'build', '--debug', '--no-bundle'] {
			out := os.join_path(cwd_p, 'src-tauri', 'target', 'debug', 'dez')
			os.mkdir_all(os.dir(out)) or {}
			os.write_file(out, 'D'.repeat(10000)) or {}
		} else if cmd.len >= 5 && cmd[..5] == ['npx', 'tauri', 'build', '--bundles', 'deb'] {
			deb := os.join_path(cwd_p, 'src-tauri', 'target', 'release', 'bundle', 'deb',
				'dez.deb')
			os.mkdir_all(os.dir(deb)) or {}
			os.write_file(deb, 'P'.repeat(8000)) or {}
		} else if cmd.len >= 4 && cmd[..4] == ['npx', 'vulpi', 'build', '--profile'] {
			profile := if cmd.len > 4 { cmd[4] } else { '' }
			if profile == 'release' {
				out := os.join_path(cwd_p, 'target', 'release', 'dez')
				os.mkdir_all(os.dir(out)) or {}
				os.write_file(out, 'V'.repeat(2000)) or {}
			} else if profile == 'dev' {
				out := os.join_path(cwd_p, 'target', 'debug', 'dez')
				os.mkdir_all(os.dir(out)) or {}
				os.write_file(out, 'W'.repeat(3000)) or {}
			}
		} else if cmd.len >= 5 && cmd[..5] == ['npx', 'vulpi', 'bundle', '--format', 'deb'] {
			deb := os.join_path(cwd_p, 'target', 'package', 'dez.deb')
			os.mkdir_all(os.dir(deb)) or {}
			os.write_file(deb, 'Q'.repeat(5000)) or {}
		}
		return benchlib.CmdResult{
			exit_code: 0
		}
	}

	fake_timed := fn [fake_run] (cmd []string, opts benchlib.CmdOpts) (f64, benchlib.CmdResult) {
		return 1.25, fake_run(cmd, opts)
	}

	fake_gui := fn (_ string, _ []string, _ int, _ int, _ int, _ int, _ map[string]string, _ bool) benchlib.SettledGuiTreeReport {
		return benchlib.SettledGuiTreeReport{
			status:                    'ok'
			method:                    'linux_proc_smaps_rollup'
			settle_ms:                 100
			runs_observed:             1
			pss_complete:              true
			live_webview_tree_pss_kib: 250000
			live_webview_tree_rss_kib: 400000
			process_count:             3
			processes:                 []
		}
	}

	fake_wd := fn (_ string, _ string, _ string, _ map[string]string, _ int, _ int, _ f64, _ benchlib.DezHooks) benchlib.DezWebDriverResult {
		return benchlib.DezWebDriverResult{
			startup_to_visible_ms: 420.5
			e2e_ipc_details:       {
				'status':      json2.Any('ok')
				'p50_us':      json2.Any(120.0)
				'p95_us':      json2.Any(160.0)
				'ops_per_sec': json2.Any(8000.0)
			}
		}
	}

	hooks := benchlib.DezHooks{
		which_fn: fn (name string) ?string {
			return if name != 'strip' { '/usr/bin/${name}' } else { none }
		}
		run_fn:   fake_run
		timed_fn: fake_timed
		gui_fn:   fake_gui
		wd_fn:    fake_wd
	}

	disp_env := {
		'DISPLAY': ':99'
	}
	t_entry := benchlib.bench_dez_tauri(tauri_dir, tmp, disp_env, 1, 100, 20, 200, false,
		hooks)!
	v_entry := benchlib.bench_dez_vulpi(vulpi_dez_dir, vulpi_dir, tmp, disp_env, 1, 100,
		20, 200, false, hooks)!

	assert (t_entry['status'] or { json2.Any('') }).str() == 'ok'
	t_clean_brk := (t_entry['clean_release_breakdown'] or { json2.Any(map[string]json2.Any{}) }).as_map()
	t_comb_brk := (t_entry['dev_and_release_breakdown'] or { json2.Any(map[string]json2.Any{}) }).as_map()
	assert (t_clean_brk['rust_target_bytes'] or { json2.Any(0) }).i64() == 4000
	assert (t_comb_brk['rust_target_bytes'] or { json2.Any(0) }).i64() == 14000
	assert (t_entry['bundle_size_bytes'] or { json2.Any(0) }).i64() == 8000

	assert (v_entry['status'] or { json2.Any('') }).str() == 'ok'
	v_clean_brk := (v_entry['clean_release_breakdown'] or { json2.Any(map[string]json2.Any{}) }).as_map()
	v_comb_brk := (v_entry['dev_and_release_breakdown'] or { json2.Any(map[string]json2.Any{}) }).as_map()
	assert (v_clean_brk['vulpi_build_bytes'] or { json2.Any(0) }).i64() == 2000
	assert (v_comb_brk['vulpi_build_bytes'] or { json2.Any(0) }).i64() == 5000
	assert (v_entry['bundle_size_bytes'] or { json2.Any(0) }).i64() == 5000

	report := {
		'schema_version':    json2.Any('3.0.0')
		'generated_at':      json2.Any('2026-12-17T00:00:00Z')
		'environment':       json2.Any({
			'os':            json2.Any('Linux')
			'os_release':    json2.Any('6.8')
			'arch':          json2.Any('x86_64')
			'cpu_count':     json2.Any(4)
			'ram_total_mib': json2.Any(16000)
			'versions':      json2.Any(map[string]json2.Any{})
		})
		'targets':           json2.Any([json2.Any(t_entry), json2.Any(v_entry)])
		'methodology_notes': json2.Any([]json2.Any{})
	}
	latest_txt := os.read_file(os.join_path(benchlib.repo_root, 'results', 'latest.json'))!
	latest := json2.decode[json2.Any](latest_txt)!.as_map()
	rendered := benchlib.render_benchmarks_markdown(latest, none, report)
	assert rendered.contains('## Dez Real-App Comparison (`Vulpi` vs `Tauri v2`)')
	assert rendered.contains('### Dez Disk Usage Breakdown (Clean Release vs Combined Dev+Release)')
}

@[heap]
struct EnvRecorder {
mut:
	envs []map[string]string
}

fn test_bench_dez_vulpi_does_not_force_vjobs_when_unset() {
	tmp := os.join_path(os.temp_dir(), 'vdez_vjobs_${os.getpid()}_${time.ticks()}')
	os.mkdir_all(tmp)!
	defer {
		os.rmdir_all(tmp) or {}
	}
	vulpi_dez_dir := os.join_path(tmp, 'dez-vulpi')
	os.mkdir_all(os.join_path(vulpi_dez_dir, 'src-vulpi'))!
	os.write_file(os.join_path(vulpi_dez_dir, 'package.json'), '{"name":"dez"}')!
	os.write_file(os.join_path(vulpi_dez_dir, 'v.mod'), "Module { name: 'dez' }\n")!
	os.write_file(os.join_path(vulpi_dez_dir, 'src-vulpi', 'main.v'), 'fn main() {}\n')!

	vulpi_dir := os.join_path(tmp, 'vulpi')
	os.mkdir_all(os.join_path(vulpi_dir, 'webview'))!
	os.write_file(os.join_path(vulpi_dir, 'v.mod'), "Module { name: 'vulpi' }\n")!
	os.write_file(os.join_path(vulpi_dir, 'webview', 'webview.v'), 'module webview\n')!

	mut rec := &EnvRecorder{}
	fake_run := fn [mut rec, tmp] (cmd []string, opts benchlib.CmdOpts) benchlib.CmdResult {
		cwd_p := if opts.cwd != '' { opts.cwd } else { tmp }
		if cmd.len >= 4 && cmd[..4] == ['npx', 'vulpi', 'build', '--profile'] {
			rec.envs << opts.env.clone()
			profile := cmd[4]
			out := os.join_path(cwd_p, 'target', if profile == 'release' {
				'release'
			} else {
				'debug'
			}, 'dez')
			os.mkdir_all(os.dir(out)) or {}
			os.write_file(out, 'V'.repeat(1000)) or {}
		}
		return benchlib.CmdResult{
			exit_code: 0
		}
	}
	hooks := benchlib.DezHooks{
		which_fn: fn (name string) ?string {
			return '/usr/bin/${name}'
		}
		run_fn:   fake_run
		timed_fn: fn [fake_run] (cmd []string, opts benchlib.CmdOpts) (f64, benchlib.CmdResult) {
			return 0.5, fake_run(cmd, opts)
		}
		gui_fn:   fn (_ string, _ []string, _ int, _ int, _ int, _ int, _ map[string]string, _ bool) benchlib.SettledGuiTreeReport {
			return benchlib.SettledGuiTreeReport{
				status:                    'ok'
				method:                    'linux_proc_smaps_rollup'
				pss_complete:              true
				live_webview_tree_pss_kib: 100000
				live_webview_tree_rss_kib: 200000
				process_count:             3
			}
		}
		wd_fn:    fn (_ string, _ string, _ string, _ map[string]string, _ int, _ int, _ f64, _ benchlib.DezHooks) benchlib.DezWebDriverResult {
			return benchlib.DezWebDriverResult{
				startup_to_visible_ms: 300.0
				e2e_ipc_details:       {
					'status':      json2.Any('skipped')
					'skip_reason': json2.Any('mocked')
				}
			}
		}
	}

	tmp1 := os.join_path(tmp, 't1')
	os.mkdir_all(tmp1)!
	_ = benchlib.bench_dez_vulpi(vulpi_dez_dir, vulpi_dir, tmp1, {
		'DISPLAY': ':99'
	}, 1, 100, 1, 1, true, hooks)!
	assert rec.envs.len >= 3
	for e in rec.envs {
		assert 'VJOBS' !in e
	}

	rec.envs.clear()
	tmp2 := os.join_path(tmp, 't2')
	os.mkdir_all(tmp2)!
	_ = benchlib.bench_dez_vulpi(vulpi_dez_dir, vulpi_dir, tmp2, {
		'DISPLAY': ':99'
		'VJOBS':   '2'
	}, 1, 100, 1, 1, true, hooks)!
	assert rec.envs.len >= 3
	for e in rec.envs {
		assert (e['VJOBS'] or { '' }) == '2'
	}
}
