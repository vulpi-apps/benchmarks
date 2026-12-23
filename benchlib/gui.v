module benchlib

import crypto.sha256
import os
import time
import x.json2

$if linux {
	#include <fcntl.h>
}

fn C.posix_fadvise(fd i32, offset i64, len i64, advice i32) i32

pub const gui_schema_version = '3.0.0'

pub const gui_caveats = [
	'Software rendering under Xvfb: timings exclude GPU compositing and are not representative of a hardware-accelerated desktop.',
	'Shared system WebKit libraries are charged fully in PSS when only one process maps them; PSS comparisons between system-webview and bundled-engine apps are therefore not like for like.',
	'Page-cache eviction uses posix_fadvise(DONTNEED) on the binary and its shared libraries. It is not a full cache drop (no root, no drop_caches); dentries, inodes and unrelated mappings stay cached.',
	'Small samples: with n < 20, p95 equals or is close to the maximum. Treat p95 as indicative only and keep the raw samples.',
	'Content stability is detected by frame hashing at a fixed poll interval; results are quantised to that interval and include capture overhead.',
]

pub struct FrameSample {
pub:
	t_s  f64
	hash string
}

pub struct TickSample {
pub:
	t_s   f64
	ticks i64
}

pub struct MemSample {
pub:
	t_s    f64
	pss_kb ?int
	rss_kb ?int
}

pub struct CpuSummary {
pub:
	status      string
	n           int
	window_s    ?f64
	cpu_seconds ?f64
	cpu_percent ?f64 @[json_null]
}

pub struct MemStats {
pub:
	n          int
	min_mib    ?f64 @[json_null]
	median_mib ?f64 @[json_null]
	p95_mib    ?f64 @[json_null]
	peak_mib   ?f64 @[json_null]
}

pub struct MemSeriesPoint {
pub:
	t_s    f64
	pss_kb ?int @[json_null]
	rss_kb ?int @[json_null]
}

pub struct MemSeriesSummary {
pub:
	pss    MemStats
	rss    MemStats
	series []MemSeriesPoint
}

pub struct GuiRunSummary {
pub:
	time_to_window_mapped  LatencySummary
	time_to_content_stable LatencySummary
	successful_runs        int
	failed_runs            int
}

pub struct CacheEvictionResult {
pub:
	status          string
	evicted_files   int
	full_cache_drop bool
}

// find_stable_time returns the timestamp at which content became stable for at least stable_for_s.
pub fn find_stable_time(frames []FrameSample, stable_for_s f64) ?f64 {
	mut run_start := ?f64(none)
	mut run_hash := ?string(none)
	for f in frames {
		if h := run_hash {
			if f.hash != h {
				run_hash = f.hash
				run_start = f.t_s
			}
		} else {
			run_hash = f.hash
			run_start = f.t_s
		}
		if rs := run_start {
			if f.t_s - rs >= stable_for_s {
				return rs
			}
		}
	}
	return none
}

// cpu_percent_from_ticks computes average CPU percent of one core from (t_s, total_ticks) samples.
pub fn cpu_percent_from_ticks(samples []TickSample, clk_tck int) CpuSummary {
	if samples.len < 2 || clk_tck <= 0 {
		return CpuSummary{
			status: 'insufficient_samples'
			n:      samples.len
		}
	}
	mut used := i64(0)
	for i in 0 .. samples.len - 1 {
		delta := samples[i + 1].ticks - samples[i].ticks
		if delta > 0 {
			used += delta
		}
	}
	wall := samples[samples.len - 1].t_s - samples[0].t_s
	if wall <= 0.0 {
		return CpuSummary{
			status: 'insufficient_samples'
			n:      samples.len
		}
	}
	cpu_sec := f64(used) / f64(clk_tck)
	return CpuSummary{
		status:      'ok'
		n:           samples.len
		window_s:    round_n(wall, 3)
		cpu_seconds: round_n(cpu_sec, 4)
		cpu_percent: round_n(100.0 * cpu_sec / wall, 3)
	}
}

// parse_stat_cpu_ticks extracts utime + stime clock ticks from /proc/<pid>/stat.
pub fn parse_stat_cpu_ticks(stat_text string) ?i64 {
	rparen := stat_text.last_index_u8(`)`)
	if rparen == -1 {
		return none
	}
	rest := stat_text[rparen + 1..].trim_space().fields()
	if rest.len < 13 {
		return none
	}
	if !is_ascii_digits(rest[11]) || !is_ascii_digits(rest[12]) {
		return none
	}
	return rest[11].i64() + rest[12].i64()
}

// tree_cpu_ticks returns total utime+stime ticks of root_pid and all descendants, or none.
pub fn tree_cpu_ticks(root_pid int, proc_root string) ?i64 {
	entries := os.ls(proc_root) or { return none }
	mut children := map[int][]int{}
	mut ticks := map[int]i64{}
	for name in entries {
		if !is_ascii_digits(name) {
			continue
		}
		text := os.read_file(os.join_path(proc_root, name, 'stat')) or { continue }
		parsed := parse_proc_stat(text) or { continue }
		t := parse_stat_cpu_ticks(text) or { continue }
		mut list := children[parsed.ppid] or { []int{} }
		list << parsed.pid
		children[parsed.ppid] = list
		ticks[parsed.pid] = t
	}
	if root_pid !in ticks {
		return none
	}
	mut sum := i64(0)
	for pid in descendant_pids(root_pid, children) {
		sum += ticks[pid] or { 0 }
	}
	return sum
}

fn calc_mem_stats(vals_kb []int) MemStats {
	if vals_kb.len == 0 {
		return MemStats{
			n: 0
		}
	}
	mut mib := []f64{cap: vals_kb.len}
	for v in vals_kb {
		mib << f64(v) / 1024.0
	}
	mib.sort()
	med := median(mib) or { mib[0] }
	p95 := percentile(mib, 95) or { mib[mib.len - 1] }
	return MemStats{
		n:          mib.len
		min_mib:    round_n(mib[0], 3)
		median_mib: round_n(med, 3)
		p95_mib:    round_n(p95, 3)
		peak_mib:   round_n(mib[mib.len - 1], 3)
	}
}

// summarize_memory_series summarizes (t_s, pss_kb, rss_kb) samples into MiB statistics.
pub fn summarize_memory_series(samples []MemSample) MemSeriesSummary {
	mut pss := []int{}
	mut rss := []int{}
	mut series := []MemSeriesPoint{cap: samples.len}
	for s in samples {
		if p := s.pss_kb {
			pss << p
		}
		if r := s.rss_kb {
			rss << r
		}
		series << MemSeriesPoint{
			t_s:    round_n(s.t_s, 3)
			pss_kb: s.pss_kb
			rss_kb: s.rss_kb
		}
	}
	return MemSeriesSummary{
		pss:    calc_mem_stats(pss)
		rss:    calc_mem_stats(rss)
		series: series
	}
}

// parse_ipc_rtt_lines extracts `ipc_rtt_us=<float>` lines from process stdout.
pub fn parse_ipc_rtt_lines(text string) []f64 {
	mut out := []f64{}
	for raw_line in text.split_into_lines() {
		line := raw_line.trim_space()
		if !line.starts_with('ipc_rtt_us=') {
			continue
		}
		val_str := line.all_after('ipc_rtt_us=').trim_space()
		if val_str == '' {
			continue
		}
		// Ensure strict numeric format [0-9]+(.[0-9]+)?
		mut dot_seen := false
		mut valid := true
		for ch in val_str.bytes() {
			if ch == `.` {
				if dot_seen {
					valid = false
					break
				}
				dot_seen = true
			} else if ch < `0` || ch > `9` {
				valid = false
				break
			}
		}
		if valid && val_str != '.' {
			out << val_str.f64()
		}
	}
	return out
}

// summarize_ipc_rtt computes distribution of IPC round-trip times in milliseconds.
pub fn summarize_ipc_rtt(samples_us []f64) map[string]json2.Any {
	mut out := map[string]json2.Any{}
	if samples_us.len == 0 {
		out['status'] = json2.Any('no_samples')
		lat := summarize_latencies([])
		if decoded := json2.decode[json2.Any](json2.encode(lat)) {
			for k, v in decoded.as_map() {
				out[k] = v
			}
		}
		return out
	}
	mut secs := []f64{cap: samples_us.len}
	for v in samples_us {
		secs << v / 1_000_000.0
	}
	out['status'] = json2.Any('ok')
	lat := summarize_latencies(secs)
	if decoded := json2.decode[json2.Any](json2.encode(lat)) {
		for k, v in decoded.as_map() {
			out[k] = v
		}
	}
	return out
}

// summarize_runs summarizes window-mapped and content-stable latencies plus failure counts.
pub fn summarize_runs(mapped_s []f64, stable_s []f64, failures int) GuiRunSummary {
	return GuiRunSummary{
		time_to_window_mapped:  summarize_latencies(mapped_s)
		time_to_content_stable: summarize_latencies(stable_s)
		successful_runs:        mapped_s.len
		failed_runs:            failures
	}
}

// parse_ldd_paths extracts absolute shared-library paths from `ldd` output.
pub fn parse_ldd_paths(ldd_output string) []string {
	mut paths := []string{}
	for raw_line in ldd_output.split_into_lines() {
		line := raw_line.trim_space()
		if line.contains('=>') {
			right := line.all_after('=>').trim_space()
			if right.starts_with('/') {
				parts := right.fields()
				if parts.len > 0 {
					paths << parts[0]
				}
			}
			continue
		}
		if line.starts_with('/') && line.contains('(0x') {
			parts := line.fields()
			if parts.len > 0 {
				paths << parts[0]
			}
		}
	}
	return paths
}

// evict_file_cache asks the kernel via posix_fadvise(POSIX_FADV_DONTNEED) to drop clean cached pages.
pub fn evict_file_cache(paths []string) CacheEvictionResult {
	$if linux {
		mut done := 0
		for p in paths {
			if !os.is_file(p) {
				continue
			}
			fd := C.open(&char(p.str), C.O_RDONLY, 0)
			if fd < 0 {
				continue
			}
			rc := C.posix_fadvise(fd, 0, 0, C.POSIX_FADV_DONTNEED)
			C.close(fd)
			if rc == 0 {
				done++
			}
		}
		return CacheEvictionResult{
			status:          'ok'
			evicted_files:   done
			full_cache_drop: false
		}
	} $else {
		return CacheEvictionResult{
			status:          'unsupported'
			evicted_files:   0
			full_cache_drop: false
		}
	}
}

// binary_dependency_paths returns binary plus shared libraries discovered via `ldd`.
pub fn binary_dependency_paths(binary string) []string {
	mut paths := [binary]
	if ldd_bin := which_exe('ldd') {
		res := run_cmd([ldd_bin, binary], timeout_ms: 10_000)
		if res.exit_code == 0 {
			paths << parse_ldd_paths(res.stdout)
		}
	}
	return paths
}

pub interface WindowProbe {
mut:
	name() string
	available() ?string
	find_window(pids []int) ?string
	frame_hash(window_id string) ?string
}

pub struct X11Probe {
pub mut:
	runner   CmdRunFn          = run_cmd
	which_fn WhichFn           = which_exe
	env      map[string]string = os.environ()
}

// name returns the probe identifier ('x11').
pub fn (p X11Probe) name() string {
	return 'x11'
}

// available returns none when X11 display and tools are present, else a skip reason.
pub fn (p X11Probe) available() ?string {
	if (p.env['DISPLAY'] or { '' }) == '' {
		return 'DISPLAY is not set (run under Xvfb, e.g. xvfb-run -a)'
	}
	for tool in ['xdotool', 'import'] {
		if p.which_fn(tool) == none {
			return 'required tool not found on PATH: ${tool}'
		}
	}
	return none
}

// find_window returns the last visible X11 window ID matching any PID in pids.
pub fn (mut p X11Probe) find_window(pids []int) ?string {
	for pid in pids {
		res := p.runner(['xdotool', 'search', '--onlyvisible', '--pid', '${pid}'], CmdOpts{
			timeout_ms: 10_000
		})
		if res.exit_code == 0 {
			ids := res.stdout.fields()
			if ids.len > 0 {
				return ids[ids.len - 1]
			}
		}
	}
	return none
}

// frame_hash captures an X11 window screenshot and returns its SHA-256 hex digest.
pub fn (mut p X11Probe) frame_hash(window_id string) ?string {
	res := p.runner(['import', '-silent', '-window', window_id, '-depth', '8', 'rgb:-'],
		CmdOpts{
			timeout_ms: 10_000
		})
	if res.exit_code != 0 || res.stdout.len == 0 {
		return none
	}
	return sha256.hexhash(res.stdout)
}

pub type PidExistsFn = fn (pid int) bool

fn default_pid_exists(pid int) bool {
	return os.exists('/proc/${pid}')
}

pub struct WaylandProbe {
pub mut:
	runner        CmdRunFn          = run_cmd
	which_fn      WhichFn           = which_exe
	pid_exists_fn PidExistsFn       = default_pid_exists
	env           map[string]string = os.environ()
	window_geoms  map[string]string
}

// name returns the probe identifier ('wayland').
pub fn (p WaylandProbe) name() string {
	return 'wayland'
}

fn (p WaylandProbe) compositor_tool() ?string {
	for tool in ['swaymsg', 'hyprctl', 'wayland-info', 'weston-info', 'wlr-randr'] {
		if p.which_fn(tool) != none {
			return tool
		}
	}
	return none
}

fn (p WaylandProbe) capture_tool() ?string {
	for tool in ['grim', 'weston-screenshooter'] {
		if p.which_fn(tool) != none {
			return tool
		}
	}
	return none
}

// available returns none when Wayland display, compositor tool, and capture tool are ready.
pub fn (p WaylandProbe) available() ?string {
	wd := (p.env['WAYLAND_DISPLAY'] or { '' }).trim_space()
	if wd == '' {
		return 'WAYLAND_DISPLAY is not set (launch under a Wayland compositor such as weston --backend=headless-backend.so, labwc, or sway)'
	}
	xdg_runtime := (p.env['XDG_RUNTIME_DIR'] or { '' }).trim_space()
	if xdg_runtime != '' && os.is_dir(xdg_runtime) && !os.is_abs_path(wd) {
		if !os.exists(os.join_path(xdg_runtime, wd)) {
			return "Wayland socket '${wd}' does not exist under XDG_RUNTIME_DIR=${xdg_runtime}"
		}
	}
	if p.capture_tool() == none {
		return 'required Wayland capture tool not found on PATH: grim (or weston-screenshooter)'
	}
	if p.compositor_tool() == none {
		return 'required Wayland compositor query tool not found on PATH: swaymsg, hyprctl, wayland-info, weston-info, or wlr-randr'
	}
	return none
}

fn find_sway_node(node map[string]json2.Any, pid_set map[int]bool) ?map[string]json2.Any {
	if pid_any := node['pid'] {
		pid := pid_any.int()
		if pid in pid_set {
			visible := if v := node['visible'] { v.bool() } else { false }
			rect := if r := node['rect'] { r.as_map() } else { map[string]json2.Any{} }
			w := if wv := rect['width'] { wv.int() } else { 0 }
			h := if hv := rect['height'] { hv.int() } else { 0 }
			if visible || (w > 0 && h > 0) {
				return node
			}
		}
	}
	for key in ['nodes', 'floating_nodes'] {
		if children_any := node[key] {
			for child in children_any.as_array() {
				child_map := child.as_map()
				if child_map.len > 0 {
					if found := find_sway_node(child_map, pid_set) {
						return found
					}
				}
			}
		}
	}
	return none
}

// find_window returns a Wayland window/output identifier matching any PID in pids.
pub fn (mut p WaylandProbe) find_window(pids []int) ?string {
	mut pid_set := map[int]bool{}
	for pid in pids {
		pid_set[pid] = true
	}
	if p.which_fn('swaymsg') != none {
		res := p.runner(['swaymsg', '-t', 'get_tree'], CmdOpts{
			timeout_ms: 10_000
		})
		if res.exit_code == 0 && res.stdout.len > 0 {
			decoded := json2.decode[json2.Any](res.stdout) or { return none }
			node := find_sway_node(decoded.as_map(), pid_set) or { return none }
			id_any := node['id'] or { node['pid'] or { json2.Any(0) } }
			wid := 'sway:${id_any.str()}'
			rect := if r := node['rect'] { r.as_map() } else { map[string]json2.Any{} }
			w := if wv := rect['width'] { wv.int() } else { 0 }
			h := if hv := rect['height'] { hv.int() } else { 0 }
			if w > 0 && h > 0 {
				x := if xv := rect['x'] { xv.int() } else { 0 }
				y := if yv := rect['y'] { yv.int() } else { 0 }
				p.window_geoms[wid] = '${x},${y} ${w}x${h}'
			}
			return wid
		}
		return none
	}
	if p.which_fn('hyprctl') != none {
		res := p.runner(['hyprctl', 'clients', '-j'], CmdOpts{
			timeout_ms: 10_000
		})
		if res.exit_code == 0 && res.stdout.len > 0 {
			decoded := json2.decode[json2.Any](res.stdout) or { return none }
			for client_any in decoded.as_array() {
				client := client_any.as_map()
				cpid := if pv := client['pid'] { pv.int() } else { -1 }
				mapped := if mv := client['mapped'] { mv.bool() } else { true }
				if cpid in pid_set && mapped {
					size := if sv := client['size'] { sv.as_array() } else { []json2.Any{} }
					at := if av := client['at'] { av.as_array() } else { []json2.Any{} }
					if size.len >= 2 && size[0].int() > 0 && size[1].int() > 0 {
						addr := if av := client['address'] {
							av.str()
						} else {
							'${cpid}'
						}
						wid := 'hypr:${addr}'
						ax := if at.len >= 1 { at[0].int() } else { 0 }
						ay := if at.len >= 2 { at[1].int() } else { 0 }
						p.window_geoms[wid] = '${ax},${ay} ${size[0].int()}x${size[1].int()}'
						return wid
					}
				}
			}
		}
		return none
	}
	info_tool := p.compositor_tool() or { return none }
	res := p.runner([info_tool], CmdOpts{
		timeout_ms: 10_000
	})
	if res.exit_code != 0 {
		return none
	}
	for pid in pids {
		if p.pid_exists_fn(pid) {
			return 'wayland-output'
		}
	}
	return none
}

// frame_hash captures a Wayland frame and returns its SHA-256 hex digest.
pub fn (mut p WaylandProbe) frame_hash(window_id string) ?string {
	if p.which_fn('grim') != none {
		mut cmd := ['grim']
		if geom := p.window_geoms[window_id] {
			cmd << '-g'
			cmd << geom
		}
		cmd << '-t'
		cmd << 'ppm'
		cmd << '-'
		res := p.runner(cmd, CmdOpts{
			timeout_ms: 10_000
		})
		if res.exit_code != 0 || res.stdout.len == 0 {
			return none
		}
		return sha256.hexhash(res.stdout)
	}
	if p.which_fn('weston-screenshooter') != none {
		tmp_dir := os.join_path(os.temp_dir(), 'wayland-shot-${os.getpid()}-${time.ticks()}')
		os.mkdir_all(tmp_dir) or { return none }
		defer {
			os.rmdir_all(tmp_dir) or {}
		}
		mut shot_env := p.env.clone()
		shot_env['XDG_PICTURES_DIR'] = tmp_dir
		res := run_cmd(['weston-screenshooter'],
			cwd:        tmp_dir
			env:        shot_env
			use_env:    true
			timeout_ms: 10_000
		)
		if res.exit_code != 0 {
			return none
		}
		entries := os.ls(tmp_dir) or { return none }
		mut pngs := []string{}
		for name in entries {
			if name.ends_with('.png') {
				pngs << os.join_path(tmp_dir, name)
			}
		}
		if pngs.len == 0 {
			return none
		}
		pngs.sort()
		bytes := os.read_bytes(pngs[pngs.len - 1]) or { return none }
		return sha256.hexhash(bytes.bytestr())
	}
	return none
}

fn tree_pids_for_gui(root_pid int) []int {
	mut out := [root_pid]
	snap := collect_linux_process_tree(root_pid, '/proc')
	for p in snap.processes {
		if p.pid !in out {
			out << p.pid
		}
	}
	return out
}

struct OneLaunchResult {
mut:
	status    string
	exit_code int
	pid       int
	proc      &os.Process = unsafe { nil }
	mapped_s  ?f64
	stable_s  ?f64
}

fn measure_one_launch(binary string, args []string, mut probe WindowProbe, env map[string]string, stable_for_s f64, poll_interval_s f64, timeout_s f64) OneLaunchResult {
	sw := time.new_stopwatch()
	mut proc := spawn_silent_process(binary, args, env, true)
	mut mapped_at := ?f64(none)
	mut window_id := ?string(none)
	mut frames := []FrameSample{}
	mut stable_at := ?f64(none)

	for f64(sw.elapsed()) / f64(time.second) < timeout_s {
		_ = proc.stdout_read()
		_ = proc.stderr_read()
		if !proc.is_alive() {
			proc.wait()
			code := proc.code
			pid := proc.pid
			proc.close()
			return OneLaunchResult{
				status:    'exited'
				exit_code: code
				pid:       pid
			}
		}
		now := f64(sw.elapsed()) / f64(time.second)
		if window_id == none {
			window_id = probe.find_window(tree_pids_for_gui(proc.pid))
			if window_id != none {
				mapped_at = now
			}
		}
		if wid := window_id {
			if h := probe.frame_hash(wid) {
				frames << FrameSample{
					t_s:  f64(sw.elapsed()) / f64(time.second)
					hash: h
				}
				stable_at = find_stable_time(frames, stable_for_s)
				if stable_at != none {
					break
				}
			}
		}
		time.sleep(i64(poll_interval_s * f64(time.second)))
	}
	if mapped_at == none || stable_at == none {
		pid := proc.pid
		terminate_process(mut proc)
		return OneLaunchResult{
			status:   'timeout'
			pid:      pid
			mapped_s: mapped_at
		}
	}
	return OneLaunchResult{
		status:   'ok'
		pid:      proc.pid
		proc:     proc
		mapped_s: mapped_at
		stable_s: stable_at
	}
}

fn sample_idle_and_memory(mut proc os.Process, seconds f64, interval_s f64) map[string]json2.Any {
	$if !windows {
		clk := int(C.sysconf(C._SC_CLK_TCK))
		mut cpu := []TickSample{}
		mut mem := []MemSample{}
		sw := time.new_stopwatch()
		for f64(sw.elapsed()) / f64(time.second) < seconds && proc.is_alive() {
			_ = proc.stdout_read()
			_ = proc.stderr_read()
			t := f64(sw.elapsed()) / f64(time.second)
			if ticks := tree_cpu_ticks(proc.pid, '/proc') {
				cpu << TickSample{
					t_s:   t
					ticks: ticks
				}
			}
			snap := collect_linux_process_tree(proc.pid, '/proc')
			if snap.total_rss_kb != none {
				mem << MemSample{
					t_s:    t
					pss_kb: snap.total_pss_kb
					rss_kb: snap.total_rss_kb
				}
			}
			time.sleep(i64(interval_s * f64(time.second)))
		}
		mut out := map[string]json2.Any{}
		if cdec := json2.decode[json2.Any](json2.encode(cpu_percent_from_ticks(cpu, clk))) {
			out['idle_cpu'] = cdec
		}
		if mdec := json2.decode[json2.Any](json2.encode(summarize_memory_series(mem))) {
			out['memory'] = mdec
		}
		return out
	} $else {
		return map[string]json2.Any{}
	}
}

fn measure_ipc_roundtrip(cmd []string, timeout_ms i64) map[string]json2.Any {
	res := run_cmd(cmd, timeout_ms: timeout_ms)
	if res.exit_code == 127 || res.timed_out {
		mut out := map[string]json2.Any{}
		out['status'] = json2.Any('error')
		out['reason'] = json2.Any(res.stderr)
		if lat := json2.decode[json2.Any](json2.encode(summarize_latencies([]))) {
			for k, v in lat.as_map() {
				out[k] = v
			}
		}
		return out
	}
	mut out := summarize_ipc_rtt(parse_ipc_rtt_lines(res.stdout))
	out['command_exit_code'] = json2.Any(res.exit_code)
	return out
}

fn fresh_gui_env(profile_dir string, base map[string]string) map[string]string {
	mut env := base.clone()
	env['HOME'] = profile_dir
	env['XDG_CONFIG_HOME'] = os.join_path(profile_dir, 'config')
	env['XDG_CACHE_HOME'] = os.join_path(profile_dir, 'cache')
	env['XDG_DATA_HOME'] = os.join_path(profile_dir, 'data')
	return env
}

pub struct GuiBenchConfig {
pub mut:
	runs           int    = 10
	cold_runs      int    = 3
	idle_seconds   f64    = 30.0
	stable_for_s   f64    = 0.5
	display_server string = 'x11'
	label          string
	ipc_cmd        []string
	probe_override ?WindowProbe
}

// run_gui_benchmark executes window-mapped, content-stable, idle CPU, and memory benchmarks.
pub fn run_gui_benchmark(binary string, extra_args []string, cfg GuiBenchConfig) map[string]json2.Any {
	mut probe := cfg.probe_override or {
		if cfg.display_server == 'wayland' {
			WindowProbe(WaylandProbe{})
		} else {
			WindowProbe(X11Probe{})
		}
	}
	mut report := map[string]json2.Any{}
	report['schema_version'] = json2.Any(gui_schema_version)
	report['mode'] = json2.Any('gui')
	report['label'] = json2.Any(if cfg.label != '' { cfg.label } else { os.base(binary) })
	report['display_server'] = json2.Any(cfg.display_server)
	mut cav := []json2.Any{cap: gui_caveats.len}
	for c in gui_caveats {
		cav << json2.Any(c)
	}
	report['caveats'] = json2.Any(cav)
	env_info := collect_environment([], map[string]int{})
	if edec := json2.decode[json2.Any](json2.encode(env_info)) {
		report['environment'] = edec
	}

	mut reason := probe.available()
	if reason == none && !$if linux { true } $else { false } {
		reason = 'GUI mode currently supports Linux only'
	}
	if r := reason {
		report['status'] = json2.Any('skipped')
		report['skip_reason'] = json2.Any(r)
		return report
	}

	deps := binary_dependency_paths(binary)
	base_env := os.environ()
	mut modes := map[string]json2.Any{}
	mut idle := map[string]json2.Any{}
	mut any_success := false

	for pair in [
		['cold', '${cfg.cold_runs}'],
		['warm', '${cfg.runs}'],
	] {
		mode := pair[0]
		count := pair[1].int()
		mut mapped := []f64{}
		mut stable := []f64{}
		mut failures := 0
		mut evictions := []CacheEvictionResult{}
		shared_profile := os.join_path(os.temp_dir(), 'gui-bench-warm-${os.getpid()}-${time.ticks()}')
		os.mkdir_all(shared_profile) or {}

		if mode == 'warm' {
			mut prime := measure_one_launch(binary, extra_args, mut probe, fresh_gui_env(shared_profile,
				base_env), cfg.stable_for_s, 0.05, 30.0)
			if prime.proc != unsafe { nil } {
				terminate_process(mut prime.proc)
			}
		}

		for idx in 0 .. count {
			profile := if mode == 'cold' {
				evictions << evict_file_cache(deps)
				p := os.join_path(os.temp_dir(), 'gui-bench-cold-${os.getpid()}-${idx}-${time.ticks()}')
				os.mkdir_all(p) or {}
				p
			} else {
				shared_profile
			}
			mut res := measure_one_launch(binary, extra_args, mut probe, fresh_gui_env(profile,
				base_env), cfg.stable_for_s, 0.05, 30.0)
			if res.status != 'ok' {
				failures++
			} else {
				any_success = true
				if ms := res.mapped_s {
					mapped << ms
				}
				if ss := res.stable_s {
					stable << ss
				}
				if mode == 'warm' && idle.len == 0 && cfg.idle_seconds > 0.0 {
					idle = sample_idle_and_memory(mut res.proc, cfg.idle_seconds, 1.0)
				}
				if res.proc != unsafe { nil } {
					terminate_process(mut res.proc)
				}
			}
			if mode == 'cold' {
				os.rmdir_all(profile) or {}
			}
		}
		os.rmdir_all(shared_profile) or {}

		mut mode_map := map[string]json2.Any{}
		if sdec := json2.decode[json2.Any](json2.encode(summarize_runs(mapped, stable, failures))) {
			for k, v in sdec.as_map() {
				mode_map[k] = v
			}
		}
		if evictions.len > 0 {
			mut per_run := []json2.Any{cap: evictions.len}
			for ev in evictions {
				if ed := json2.decode[json2.Any](json2.encode(ev)) {
					per_run << ed
				}
			}
			mode_map['cache_eviction'] = json2.Any({
				'method':          json2.Any('posix_fadvise(DONTNEED) on binary and ldd libraries')
				'full_cache_drop': json2.Any(false)
				'per_run':         json2.Any(per_run)
			})
		}
		modes[mode] = json2.Any(mode_map)
	}

	report['status'] = json2.Any(if any_success { 'ok' } else { 'failed' })
	report['startup'] = json2.Any(modes)
	report['idle'] = json2.Any(idle)
	if cfg.ipc_cmd.len > 0 {
		report['ipc_roundtrip'] = json2.Any(measure_ipc_roundtrip(cfg.ipc_cmd, 60_000))
	}
	return report
}
