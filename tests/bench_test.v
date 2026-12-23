module tests

import benchlib
import os
import time
import x.json2

fn test_percentile_nearest_rank() {
	vals := [10.0, 20.0, 30.0, 40.0, 50.0, 60.0, 70.0, 80.0, 90.0, 100.0]
	assert benchlib.percentile(vals, 50)! == 50.0
	assert benchlib.percentile(vals, 95)! == 100.0
	assert benchlib.percentile(vals, 90)! == 90.0
}

fn test_summarize_latencies_computes_all_fields() {
	samples_sec := [0.010, 0.020, 0.030, 0.040]
	summary := benchlib.summarize_latencies(samples_sec)
	assert summary.n == 4
	assert summary.min_ms or { -1.0 } == 10.0
	assert summary.p50_ms or { -1.0 } == 25.0
	assert summary.median_ms or { -1.0 } == 25.0
	assert summary.p95_ms or { -1.0 } == 40.0
	assert summary.max_ms or { -1.0 } == 40.0
	assert summary.mean_ms or { -1.0 } == 25.0
	assert summary.stdev_ms or { -1.0 } > 0.0
	assert summary.samples_ms == [10.0, 20.0, 30.0, 40.0]
}

fn test_summarize_empty_returns_none_fields() {
	summary := benchlib.summarize_latencies([])
	assert summary.n == 0
	assert summary.p50_ms == none
	assert summary.samples_ms.len == 0
}

fn test_parse_proc_stat_handles_spaces_and_parens() {
	line := '4321 (WebKit (GPU) Process) S 1234 4321 4321 0 -1 4194304 10 0 0 0'
	parsed := benchlib.parse_proc_stat(line) or {
		assert false, 'expected parse_proc_stat to succeed'
		return
	}
	assert parsed.pid == 4321
	assert parsed.ppid == 1234
	assert parsed.comm == 'WebKit (GPU) Process'
}

fn test_parse_smaps_rollup_parses_kib_fields() {
	text := '7f0012340000-7f0056780000 ---p 00000000 00:00 0          [rollup]\nRss:               42100 kB\nPss:               31500 kB\nPss_Anon:          20000 kB\nPss_File:          11000 kB\nPss_Shmem:           500 kB\n'
	parsed := benchlib.parse_smaps_rollup(text)
	assert parsed['rss_kb'] == 42100
	assert parsed['pss_kb'] == 31500
	assert parsed['pss_anon_kb'] == 20000
	assert parsed['pss_file_kb'] == 11000
	assert parsed['pss_shmem_kb'] == 500
}

fn test_linux_process_tree_sums_webkit_descendants_and_excludes_unrelated() {
	tmp := os.join_path(os.temp_dir(), 'vbench_test_tree_${os.getpid()}_${time.ticks()}')
	os.mkdir_all(tmp)!
	defer {
		os.rmdir_all(tmp) or {}
	}
	fixtures := [
		[100, 1, 10000, 18000],
		[101, 100, 25000, 40000],
		[102, 100, 8000, 14000],
		[103, 101, 12000, 22000],
		[999, 1, 99999, 99999],
	]
	comms_map := {
		100: 'vulpi-app'
		101: 'WebKitWebProcess'
		102: 'WebKitNetworkProcess'
		103: 'WebKitGPUProcess'
		999: 'unrelated-daemon'
	}
	for f in fixtures {
		pid := f[0]
		ppid := f[1]
		pss := f[2]
		rss := f[3]
		comm := comms_map[pid]
		pdir := os.join_path(tmp, '${pid}')
		os.mkdir_all(pdir)!
		os.write_file(os.join_path(pdir, 'stat'), '${pid} (${comm}) S ${ppid} ${pid} 0 0 0\n')!
		os.write_file(os.join_path(pdir, 'smaps_rollup'), '0000-1000 ---p 0 0:0 0 [rollup]\nRss: ${rss} kB\nPss: ${pss} kB\n')!
	}

	tree := benchlib.collect_linux_process_tree(100, tmp)
	assert tree.status == 'ok'
	assert tree.method == 'linux_proc_smaps_rollup'
	assert tree.pss_complete
	assert tree.process_count == 4
	assert tree.total_pss_kb or { 0 } == 55000
	assert tree.total_rss_kb or { 0 } == 94000
	mut got_comms := []string{}
	for p in tree.processes {
		got_comms << p.comm
	}
	assert 'unrelated-daemon' !in got_comms
	assert got_comms == ['vulpi-app', 'WebKitWebProcess', 'WebKitNetworkProcess', 'WebKitGPUProcess']
}

fn test_linux_process_tree_falls_back_to_vmrss_when_smaps_rollup_missing() {
	tmp := os.join_path(os.temp_dir(), 'vbench_test_fb_${os.getpid()}_${time.ticks()}')
	os.mkdir_all(tmp)!
	defer {
		os.rmdir_all(tmp) or {}
	}
	p1 := os.join_path(tmp, '200')
	os.mkdir_all(p1)!
	os.write_file(os.join_path(p1, 'stat'), '200 (app) S 1 200 0 0 0\n')!
	os.write_file(os.join_path(p1, 'smaps_rollup'), '0000-1000 ---p 0 0:0 0 [rollup]\nRss: 5000 kB\nPss: 4000 kB\n')!

	p2 := os.join_path(tmp, '201')
	os.mkdir_all(p2)!
	os.write_file(os.join_path(p2, 'stat'), '201 (WebKitWebProcess) S 200 201 0 0 0\n')!
	os.write_file(os.join_path(p2, 'status'), 'Name:\tWebKitWebProcess\nVmRSS:\t   15360 kB\n')!

	tree := benchlib.collect_linux_process_tree(200, tmp)
	assert tree.status == 'ok'
	assert tree.method == 'linux_proc_smaps_rollup_with_status_fallback'
	assert !tree.pss_complete
	assert tree.fallback_processes == 1
	assert tree.total_pss_kb or { 0 } == 4000
	assert tree.total_rss_kb or { 0 } == 20360
}

fn test_macos_and_windows_parsers() {
	ps_out := '  100   1  12000 /Applications/Vulpi.app/Contents/MacOS/vulpi\n  101 100 45000 com.apple.WebKit.WebContent\n'
	rows := benchlib.parse_macos_ps(ps_out)
	assert rows.len == 2
	assert rows[1].rss_kb == 45000
	assert benchlib.parse_macos_footprint('phys_footprint: 24.5 MB\n') or { 0 } == 25088

	cim_json := '[{"ProcessId":500,"ParentProcessId":1,"Name":"vulpi.exe","WorkingSetSize":10485760,"PrivatePageCount":6291456},{"ProcessId":501,"ParentProcessId":500,"Name":"msedgewebview2.exe","WorkingSetSize":41943040,"PrivatePageCount":31457280}]'
	win_rows := benchlib.parse_windows_cim_processes(cim_json)
	assert win_rows.len == 2
	assert win_rows[0].rss_kb or { 0 } == 10240
	assert win_rows[1].private_kb or { 0 } == 30720
}

fn test_run_benchmark_emits_schema_v3_and_markdown() {
	tmp := os.join_path(os.temp_dir(), 'vbench_test_cli_${os.getpid()}_${time.ticks()}')
	os.mkdir_all(tmp)!
	defer {
		os.rmdir_all(tmp) or {}
	}
	script := os.join_path(tmp, 'tiny_app.sh')
	os.write_file(script, '#!/bin/sh\nexit 0\n')!
	os.chmod(script, 0o755)!

	bundle := os.join_path(tmp, 'bundle.tar.gz')
	os.write_file(bundle, '0'.repeat(2048))!

	report := benchlib.run_benchmark(script,
		runs:        3
		cold_runs:   1
		warmup:      1
		rss_runs:    1
		label:       'unit-smoke'
		installers:  [bundle]
		build_flags: ['-prod']
	)!

	encoded := benchlib.encode_pretty_json(report)
	dec := json2.decode[json2.Any](encoded)!
	data := dec.as_map()
	assert (data['schema_version'] or { json2.Any('') }).str() == '3.0.0'
	assert (data['label'] or { json2.Any('') }).str() == 'unit-smoke'
	assert (data['startup'] or { json2.Any(map[string]json2.Any{}) }).as_map()['n'] or {
		json2.Any(0)
	}.int() == 3
	warm := (data['startup_warm'] or { json2.Any(map[string]json2.Any{}) }).as_map()
	assert (warm['n'] or { json2.Any(0) }).int() == 3
	assert (warm['samples_ms'] or { json2.Any([]json2.Any{}) }).as_array().len == 3
	cold := (data['startup_cold'] or { json2.Any(map[string]json2.Any{}) }).as_map()
	assert (cold['n'] or { json2.Any(0) }).int() == 1
	insts := (data['installers'] or { json2.Any([]json2.Any{}) }).as_array()
	assert insts[0].as_map()['size_bytes'] or { json2.Any(0) }.i64() == 2048

	env := (data['environment'] or { json2.Any(map[string]json2.Any{}) }).as_map()
	assert 'os' in env
	assert 'kernel' in env
	assert 'cpu_count' in env
	assert 'toolchains' in env
	assert env['build_flags'] or { json2.Any([]json2.Any{}) }.as_array()[0].str() == '-prod'

	md := benchlib.render_bench_markdown(report)
	assert md.contains('# Benchmark Report: `unit-smoke`')
	assert md.contains('| Cold |')
	assert md.contains('| Warm |')
}

fn test_live_linux_process_tree_measures_parent_and_child_pss() {
	$if !linux {
		return
	}
	tmp := os.join_path(os.temp_dir(), 'vbench_test_live_${os.getpid()}_${time.ticks()}')
	os.mkdir_all(tmp)!
	defer {
		os.rmdir_all(tmp) or {}
	}
	script := os.join_path(tmp, 'parent_child.sh')
	os.write_file(script, '#!/bin/sh\nsleep 0.4 &\nwait\n')!
	os.chmod(script, 0o755)!

	pt := benchlib.measure_process_tree(script, [], 1, 100, 25, 0, map[string]string{},
		false)
	assert pt.status == 'ok'
	assert pt.process_count or { 0 } >= 2
	assert pt.peak_rss_kb or { 0 } > 0
	if pt.pss_complete or { false } {
		assert pt.peak_pss_kb or { 0 } > 0
	}
}

fn test_skip_startup_flag_leaves_empty_latency_distributions() {
	tmp := os.join_path(os.temp_dir(), 'vbench_test_skip_${os.getpid()}_${time.ticks()}')
	os.mkdir_all(tmp)!
	defer {
		os.rmdir_all(tmp) or {}
	}
	script := os.join_path(tmp, 'tiny.sh')
	os.write_file(script, '#!/bin/sh\nexit 0\n')!
	os.chmod(script, 0o755)!

	res := benchlib.run_benchmark(script, skip_startup: true, rss_runs: 1)!
	assert res.startup_cold.n == 0
	assert res.startup_warm.n == 0
	assert res.startup_warm.p50_ms == none
}

fn test_latest_json_and_benchmarks_md_are_valid_and_in_sync() {
	latest_path := os.join_path(benchlib.repo_root, 'results', 'latest.json')
	md_path := os.join_path(benchlib.repo_root, 'BENCHMARKS.md')
	assert os.is_file(latest_path)
	assert os.is_file(md_path)

	raw := os.read_file(latest_path)!
	dec := json2.decode[json2.Any](raw)!
	data := dec.as_map()
	assert (data['schema_version'] or { json2.Any('') }).str() == '3.0.0'
	assert (data['vulpi_version'] or { json2.Any('') }).str() == 'v0.15.0'
	assert 'environment' in data
	assert (data['artifacts'] or { json2.Any([]json2.Any{}) }).as_array().len >= 3
	bmarks := (data['benchmarks'] or { json2.Any(map[string]json2.Any{}) }).as_map()
	assert (bmarks['webview_process_tree_pss'] or { json2.Any([]json2.Any{}) }).as_array().len >= 1
	e2e := (bmarks['ipc_e2e_webview'] or { json2.Any(map[string]json2.Any{}) }).as_map()
	rtt := (e2e['rtt_us'] or { json2.Any(map[string]json2.Any{}) }).as_map()
	assert (rtt['p50_us'] or { json2.Any(0.0) }).f64() > 0.0

	bin_stream := (bmarks['ipc_binary_and_streaming'] or { json2.Any(map[string]json2.Any{}) }).as_map()
	mut labels := []string{}
	for p in (bin_stream['payload_comparison'] or { json2.Any([]json2.Any{}) }).as_array() {
		labels << (p.as_map()['label'] or { json2.Any('') }).str()
	}
	assert labels == ['4KiB', '64KiB', '1MiB', '16MiB']
	ls := (bin_stream['large_asset_streaming'] or { json2.Any(map[string]json2.Any{}) }).as_map()
	assert (ls['fixture_size_bytes'] or { json2.Any(0) }).i64() == 1073741824
	assert (ls['rss_hwm_kb'] or { json2.Any(0) }).i64() < 131072

	for fw_any in (data['competitors'] or { json2.Any([]json2.Any{}) }).as_array() {
		fw := fw_any.as_map()
		if (fw['status'] or { json2.Any('') }).str() == 'skipped' {
			assert (fw['measurement'] or { json2.null }) is json2.Null
			assert (fw['skip_reason'] or { json2.Any('') }).str() != ''
		}
	}

	rendered := benchlib.render_benchmarks_markdown(data, none, none)
	assert os.read_file(md_path)! == rendered
}

fn test_loads_all_five_competitor_specs() {
	specs := benchlib.load_app_specs(os.join_path(benchlib.repo_root, 'apps'))
	mut ids := []string{}
	for s in specs {
		ids << s.id
	}
	assert ids == ['vulpi-minimal', 'electron', 'tauri', 'wails', 'neutralinojs']
}

fn test_missing_toolchains_and_display_yield_skipped_without_fabrication() {
	specs := benchlib.load_app_specs(os.join_path(benchlib.repo_root, 'apps'))
	mut electron_spec := benchlib.AppSpec{}
	for s in specs {
		if s.id == 'electron' {
			electron_spec = s
			break
		}
	}
	assert electron_spec.id == 'electron'
	no_which := fn (_ string) ?string {
		return none
	}
	probe := benchlib.probe_framework(electron_spec,
		which_fn:     no_which
		display_info: benchlib.DisplayInfo{
			available:          false
			xvfb_run_available: false
			reason:             'no display'
		}
	)
	assert !probe.ready
	sr := probe.skip_reason or { '' }
	assert sr.contains('missing toolchain(s)')
	assert sr.contains('display unavailable')
}

fn test_probe_only_emits_schema_v3_with_explicit_skips() {
	report := benchlib.run_competitors(probe_only: true)
	assert (report['schema_version'] or { json2.Any('') }).str() == '3.0.0'
	fws := (report['frameworks'] or { json2.Any([]json2.Any{}) }).as_array()
	assert fws.len == 5
	for fw_any in fws {
		fw := fw_any.as_map()
		assert (fw['status'] or { json2.Any('') }).str() == 'skipped'
		assert (fw['measurement'] or { json2.null }) is json2.Null
		assert (fw['skip_reason'] or { json2.Any('') }).str() != ''
	}
	md := benchlib.render_competitors_markdown(report)
	assert md.contains('`vulpi-minimal`')
	assert md.contains('`skipped`')
}

fn test_flag_parser_and_split_shell_words() {
	mut fp := benchlib.new_script_flag_parser(['bench.vsh', '/bin/true', '--runs=5', '--cold-runs',
		'2', '--skip-startup', '--installer', 'a.deb', '--installer', 'b.deb', '--', '--foo', 'bar'],
		'bench.vsh', 'desc', '<binary>')
	runs := fp.int('runs', 0, 10, '')
	cold_runs := fp.int('cold-runs', 0, 1, '')
	skip_startup := fp.bool('skip-startup', 0, false, '')
	installers := fp.string_multi('installer', 0, '')
	positionals, extra_args := benchlib.finalize_flags(mut fp)
	assert positionals == ['/bin/true']
	assert runs == 5
	assert cold_runs == 2
	assert skip_startup
	assert installers == ['a.deb', 'b.deb']
	assert extra_args == ['--foo', 'bar']
	assert benchlib.split_shell_words('echo "hello world" \'foo bar\'') == ['echo', 'hello world',
		'foo bar']
}
