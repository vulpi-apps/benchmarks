module tests

import benchlib
import os
import time
import x.json2

fn test_stable_returns_start_of_final_run() {
	frames := [
		benchlib.FrameSample{0.1, 'a'},
		benchlib.FrameSample{0.2, 'b'},
		benchlib.FrameSample{0.3, 'c'},
		benchlib.FrameSample{0.4, 'c'},
		benchlib.FrameSample{0.5, 'c'},
		benchlib.FrameSample{0.9, 'c'},
	]
	assert benchlib.find_stable_time(frames, 0.5) or { -1.0 } == 0.3
}

fn test_stable_none_when_never_stable() {
	frames := [
		benchlib.FrameSample{0.1, 'a'},
		benchlib.FrameSample{0.2, 'b'},
		benchlib.FrameSample{0.3, 'a'},
		benchlib.FrameSample{0.4, 'b'},
	]
	assert benchlib.find_stable_time(frames, 0.2) == none
}

fn test_stable_none_for_empty() {
	assert benchlib.find_stable_time([], 0.5) == none
}

fn test_stable_flicker_resets_run() {
	frames := [
		benchlib.FrameSample{0.0, 'a'},
		benchlib.FrameSample{0.3, 'a'},
		benchlib.FrameSample{0.4, 'b'},
		benchlib.FrameSample{0.6, 'a'},
		benchlib.FrameSample{1.2, 'a'},
	]
	assert benchlib.find_stable_time(frames, 0.5) or { -1.0 } == 0.6
}

fn test_parse_stat_ticks_with_parens_in_comm() {
	stat := '42 (we)ird (x)) S 1 42 42 0 -1 4194560 100 0 0 0 7 3 0 0 20 0 1 0 5 1000 100'
	assert benchlib.parse_stat_cpu_ticks(stat) or { -1 } == 10
}

fn test_parse_stat_ticks_malformed() {
	assert benchlib.parse_stat_cpu_ticks('garbage') == none
	assert benchlib.parse_stat_cpu_ticks('1 (a) S 1') == none
}

fn test_cpu_percent() {
	samples := [
		benchlib.TickSample{0.0, 100},
		benchlib.TickSample{5.0, 150},
		benchlib.TickSample{10.0, 200},
	]
	r := benchlib.cpu_percent_from_ticks(samples, 100)
	assert r.status == 'ok'
	assert r.cpu_seconds or { -1.0 } == 1.0
	assert r.cpu_percent or { -1.0 } == 10.0
}

fn test_cpu_ignores_negative_deltas_from_exited_children() {
	samples := [
		benchlib.TickSample{0.0, 100},
		benchlib.TickSample{1.0, 200},
		benchlib.TickSample{2.0, 150},
		benchlib.TickSample{3.0, 160},
	]
	r := benchlib.cpu_percent_from_ticks(samples, 100)
	assert r.cpu_seconds or { -1.0 } == 1.1
}

fn test_cpu_insufficient() {
	assert benchlib.cpu_percent_from_ticks([benchlib.TickSample{0.0, 1}], 100).status == 'insufficient_samples'
}

fn test_tree_cpu_ticks_from_fake_proc() {
	tmp := os.join_path(os.temp_dir(), 'vgui_cpu_${os.getpid()}_${time.ticks()}')
	os.mkdir_all(tmp)!
	defer {
		os.rmdir_all(tmp) or {}
	}
	for row in [
		[10, 1, 5, 5],
		[11, 10, 2, 1],
		[99, 1, 1000, 1000],
	] {
		pid := row[0]
		ppid := row[1]
		u := row[2]
		s := row[3]
		pdir := os.join_path(tmp, '${pid}')
		os.mkdir_all(pdir)!
		os.write_file(os.join_path(pdir, 'stat'), '${pid} (app) S ${ppid} 1 1 0 -1 0 0 0 0 0 ${u} ${s} 0 0 20 0 1 0 1 1 1\n')!
	}
	assert benchlib.tree_cpu_ticks(10, tmp) or { -1 } == 13
	assert benchlib.tree_cpu_ticks(12345, tmp) == none
}

fn test_memory_series_summary() {
	samples := [
		benchlib.MemSample{0.0, 1024, 2048},
		benchlib.MemSample{1.0, 2048, 4096},
		benchlib.MemSample{2.0, 3072, 6144},
		benchlib.MemSample{3.0, none, 8192},
	]
	r := benchlib.summarize_memory_series(samples)
	assert r.pss.n == 3
	assert r.pss.peak_mib or { -1.0 } == 3.0
	assert r.pss.median_mib or { -1.0 } == 2.0
	assert r.pss.p95_mib or { -1.0 } == 3.0
	assert r.rss.n == 4
	assert r.rss.median_mib or { -1.0 } == 5.0
	assert r.series.len == 4
}

fn test_memory_series_empty() {
	r := benchlib.summarize_memory_series([])
	assert r.pss.n == 0
	assert r.pss.peak_mib == none
}

fn test_ipc_parse_lines_ignores_noise() {
	text := 'hello\nipc_rtt_us=120.5\nipc_rtt_us=80\nipc_rtt_us=abc\nxipc_rtt_us=1\n'
	assert benchlib.parse_ipc_rtt_lines(text) == [120.5, 80.0]
}

fn test_ipc_summary_in_ms() {
	r := benchlib.summarize_ipc_rtt([1000.0, 2000.0, 3000.0])
	assert (r['status'] or { json2.Any('') }).str() == 'ok'
	assert (r['median_ms'] or { json2.Any(0.0) }).f64() == 2.0
	assert (r['p95_ms'] or { json2.Any(0.0) }).f64() == 3.0
}

fn test_ipc_no_samples() {
	r := benchlib.summarize_ipc_rtt([])
	assert (r['status'] or { json2.Any('') }).str() == 'no_samples'
}

fn test_median_and_p95_use_bench_percentile() {
	mut mapped := []f64{cap: 20}
	for i in 1 .. 21 {
		mapped << 0.1 * f64(i)
	}
	r := benchlib.summarize_runs(mapped, mapped, 2)
	m := r.time_to_window_mapped
	assert m.n == 20
	assert m.p95_ms or { -1.0 } == 1900.0
	assert m.median_ms or { -1.0 } == 1050.0
	assert r.failed_runs == 2
}

fn test_parse_ldd() {
	out := '\tlinux-vdso.so.1 (0x00007ffc)\n\tlibc.so.6 => /usr/lib/libc.so.6 (0x00007f)\n\tlibmissing.so => not found\n\t/lib64/ld-linux-x86-64.so.2 (0x00007f)\n'
	assert benchlib.parse_ldd_paths(out) == ['/usr/lib/libc.so.6', '/lib64/ld-linux-x86-64.so.2']
}

fn test_evict_reports_not_full_drop() {
	tmp := os.join_path(os.temp_dir(), 'vgui_evict_${os.getpid()}_${time.ticks()}')
	os.write_file(tmp, 'x'.repeat(4096))!
	defer {
		os.rm(tmp) or {}
	}
	r := benchlib.evict_file_cache([tmp, '/nonexistent/path'])
	assert !r.full_cache_drop
	if r.status == 'ok' {
		assert r.evicted_files == 1
	}
}

@[heap]
struct CallRecorder {
mut:
	calls [][]string
}

fn test_x11_probe_with_fake_runner() {
	mut rec := &CallRecorder{}
	runner := fn [mut rec] (cmd []string, _ benchlib.CmdOpts) benchlib.CmdResult {
		rec.calls << cmd.clone()
		if cmd[0] == 'xdotool' {
			return benchlib.CmdResult{
				exit_code: 0
				stdout:    '11\n22\n'
			}
		}
		return benchlib.CmdResult{
			exit_code: 0
			stdout:    'pixels'
		}
	}
	mut p := benchlib.X11Probe{
		runner: runner
	}
	assert p.find_window([5]) or { '' } == '22'
	h1 := p.frame_hash('22') or { '' }
	assert h1 != ''
	assert h1 == p.frame_hash('22') or { '' }
	assert rec.calls.map(it[0]) == ['xdotool', 'import', 'import']
}

fn test_wayland_skips_cleanly_when_display_or_tools_missing() {
	all_which := fn (name string) ?string {
		return '/usr/bin/${name}'
	}
	p_no_disp := benchlib.WaylandProbe{
		env:      map[string]string{}
		which_fn: all_which
	}
	reason := p_no_disp.available() or { '' }
	assert reason.contains('WAYLAND_DISPLAY')

	only_sway := fn (name string) ?string {
		return if name == 'swaymsg' { '/usr/bin/swaymsg' } else { none }
	}
	p_no_capture := benchlib.WaylandProbe{
		env:      {
			'WAYLAND_DISPLAY': 'wayland-1'
		}
		which_fn: only_sway
	}
	assert (p_no_capture.available() or { '' }).contains('grim')

	only_grim := fn (name string) ?string {
		return if name == 'grim' { '/usr/bin/grim' } else { none }
	}
	p_no_comp := benchlib.WaylandProbe{
		env:      {
			'WAYLAND_DISPLAY': 'wayland-1'
		}
		which_fn: only_grim
	}
	assert (p_no_comp.available() or { '' }).contains('swaymsg')

	rep := benchlib.run_gui_benchmark('/bin/true', [],
		runs:           1
		cold_runs:      1
		idle_seconds:   0
		display_server: 'wayland'
		probe_override: benchlib.WindowProbe(benchlib.WaylandProbe{
			env: map[string]string{}
		})
	)
	assert (rep['status'] or { json2.Any('') }).str() == 'skipped'
	assert (rep['display_server'] or { json2.Any('') }).str() == 'wayland'
	assert (rep['skip_reason'] or { json2.Any('') }).str().contains('WAYLAND_DISPLAY')
}

fn test_wayland_probe_swaymsg_and_grim() {
	mut rec := &CallRecorder{}
	tree := '{"id":1,"nodes":[{"id":42,"pid":999,"visible":true,"rect":{"x":10,"y":20,"width":800,"height":600}}]}'
	which := fn (name string) ?string {
		return if name in ['swaymsg', 'grim'] { '/usr/bin/${name}' } else { none }
	}
	runner := fn [mut rec, tree] (cmd []string, _ benchlib.CmdOpts) benchlib.CmdResult {
		rec.calls << cmd.clone()
		if cmd[0] == 'swaymsg' {
			return benchlib.CmdResult{
				exit_code: 0
				stdout:    tree
			}
		}
		return benchlib.CmdResult{
			exit_code: 0
			stdout:    'P6\n1 1\n255\n\x00\x00\x00'
		}
	}
	mut p := benchlib.WaylandProbe{
		runner:   runner
		env:      {
			'WAYLAND_DISPLAY': 'wayland-1'
		}
		which_fn: which
	}
	assert p.available() == none
	wid := p.find_window([999]) or { '' }
	assert wid == 'sway:42'
	h1 := p.frame_hash(wid) or { '' }
	assert h1 != ''
	assert h1 == p.frame_hash(wid) or { '' }
	assert rec.calls[0] == ['swaymsg', '-t', 'get_tree']
	assert rec.calls[1] == ['grim', '-g', '10,20 800x600', '-t', 'ppm', '-']
}

fn test_wayland_probe_hyprctl_and_generic_headless() {
	clients := '[{"address":"0xabc","pid":555,"mapped":true,"at":[0,0],"size":[400,300]}]'
	mut p_hypr := benchlib.WaylandProbe{
		runner:   fn [clients] (cmd []string, _ benchlib.CmdOpts) benchlib.CmdResult {
			return benchlib.CmdResult{
				exit_code: 0
				stdout:    if cmd[0] == 'hyprctl' { clients } else { 'frame' }
			}
		}
		env:      {
			'WAYLAND_DISPLAY': 'wayland-1'
		}
		which_fn: fn (name string) ?string {
			return if name in ['hyprctl', 'grim'] { '/usr/bin/${name}' } else { none }
		}
	}
	assert p_hypr.available() == none
	wid := p_hypr.find_window([555]) or { '' }
	assert wid == 'hypr:0xabc'
	assert p_hypr.frame_hash(wid) != none

	mut p_generic := benchlib.WaylandProbe{
		runner:        fn (_ []string, _ benchlib.CmdOpts) benchlib.CmdResult {
			return benchlib.CmdResult{
				exit_code: 0
				stdout:    'ok'
			}
		}
		env:           {
			'WAYLAND_DISPLAY': 'wayland-0'
		}
		which_fn:      fn (name string) ?string {
			return if name in ['wayland-info', 'grim'] { '/usr/bin/${name}' } else { none }
		}
		pid_exists_fn: fn (pid int) bool {
			return pid == 777
		}
	}
	assert p_generic.available() == none
	assert p_generic.find_window([888]) == none
	assert p_generic.find_window([777]) or { '' } == 'wayland-output'
	assert p_generic.frame_hash('wayland-output') != none
}

fn test_summarize_runs_counts_successes() {
	r := benchlib.summarize_runs([0.1, 0.2], [0.3, 0.4], 1)
	assert r.successful_runs == 2
	assert r.failed_runs == 1
}

struct FailingProbe {}

fn (p FailingProbe) name() string {
	return 'x11'
}

fn (p FailingProbe) available() ?string {
	return none
}

fn (mut p FailingProbe) find_window(_ []int) ?string {
	return none
}

fn (mut p FailingProbe) frame_hash(_ string) ?string {
	return none
}

fn test_all_launches_failing_reports_failed() {
	$if !linux {
		return
	}
	tmp := os.join_path(os.temp_dir(), 'vgui_fail_${os.getpid()}_${time.ticks()}')
	os.mkdir_all(tmp)!
	defer {
		os.rmdir_all(tmp) or {}
	}
	exe := os.join_path(tmp, 'app')
	os.write_file(exe, '#!/bin/sh\nexit 1\n')!
	os.chmod(exe, 0o755)!

	rep := benchlib.run_gui_benchmark(exe, [],
		runs:           1
		cold_runs:      1
		idle_seconds:   0
		probe_override: benchlib.WindowProbe(FailingProbe{})
	)
	assert (rep['status'] or { json2.Any('') }).str() == 'failed'
}
