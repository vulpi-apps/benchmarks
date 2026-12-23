module benchlib

import json2
import math
import os
import time

$if !windows {
	#include <sys/resource.h>
	#include <sys/wait.h>
	#include <unistd.h>
}

pub struct C.rusage {
	ru_maxrss i64
}

fn C.wait4(pid i32, status &i32, options i32, rusage &C.rusage) i32
fn C.fork() i32
fn C.execv(path &char, argv &&char) i32
fn C.execve(path &char, argv &&char, envp &&char) i32
fn C.open(path &char, flags i32, mode i32) i32
fn C.dup2(oldfd i32, newfd i32) i32
fn C.close(fd i32) i32
fn C._exit(status i32)
fn C.sysconf(name i32) i64

pub struct ProcStat {
pub:
	pid  int
	ppid int
	comm string
}

pub struct ProcessMemEntry {
pub:
	pid          int
	ppid         int
	comm         string
	pss_kb       ?int @[json_null]
	rss_kb       ?int @[json_null]
	source       string
	pss_anon_kb  ?int @[omitempty]
	pss_file_kb  ?int @[omitempty]
	pss_shmem_kb ?int @[omitempty]
}

pub struct ProcessTreeSnapshot {
pub:
	status             string
	method             string
	reason             ?string
	process_count      int
	processes          []ProcessMemEntry
	total_pss_kb       ?int @[json_null]
	total_pss_mib      ?f64 @[json_null]
	total_rss_kb       ?int @[json_null]
	total_rss_mib      ?f64 @[json_null]
	pss_complete       bool
	fallback_processes int
	note               ?string
}

pub struct MacPsRow {
pub:
	pid    int
	ppid   int
	rss_kb int
	comm   string
}

pub struct WinCimRow {
pub:
	pid        int
	ppid       int
	comm       string
	rss_kb     ?int @[json_null]
	private_kb ?int @[json_null]
}

pub struct StartupResult {
pub:
	cold            LatencySummary
	warm            LatencySummary
	cold_exit_codes []int
	warm_exit_codes []int
}

pub struct DirectRssResult {
pub:
	method        string
	peak_rss_kb   ?int @[json_null]
	peak_rss_mib  ?f64 @[json_null]
	median_rss_kb ?int @[json_null]
	samples_kb    []int
	scope         string
}

pub struct ProcessTreeReport {
pub:
	status             string
	method             string
	runs_observed      int
	process_count      ?int
	pss_complete       ?bool
	fallback_processes ?int
	peak_pss_kb        ?int @[json_null]
	peak_pss_mib       ?f64 @[json_null]
	median_pss_kb      ?int @[json_null]
	median_pss_mib     ?f64 @[json_null]
	pss_samples_kb     []int
	peak_rss_kb        ?int @[json_null]
	peak_rss_mib       ?f64 @[json_null]
	median_rss_kb      ?int @[json_null]
	median_rss_mib     ?f64 @[json_null]
	rss_samples_kb     []int
	processes          []ProcessMemEntry
	note               ?string
}

pub struct SettledGuiTreeReport {
pub:
	status                    string
	reason                    ?string
	method                    ?string
	settle_ms                 ?int
	runs_observed             ?int
	pss_complete              ?bool
	live_webview_tree_pss_kib ?int @[json_null]
	live_webview_tree_rss_kib ?int @[json_null]
	peak_pss_kib              ?int
	peak_rss_kib              ?int
	pss_samples_kib           ?[]int
	rss_samples_kib           ?[]int
	process_count             ?int @[json_null]
	processes                 []ProcessMemEntry
}

fn is_ascii_digits(s string) bool {
	if s.len == 0 {
		return false
	}
	for b in s.bytes() {
		if b < `0` || b > `9` {
			return false
		}
	}
	return true
}

// parse_proc_stat parses /proc/<pid>/stat into (pid, ppid, comm), handling spaces and parens in comm.
pub fn parse_proc_stat(stat_text string) ?ProcStat {
	text := stat_text.trim_space()
	if text == '' {
		return none
	}
	lparen := text.index_u8(`(`)
	rparen := text.last_index_u8(`)`)
	if lparen == -1 || rparen == -1 || rparen <= lparen {
		return none
	}
	pid_str := text[..lparen].trim_space()
	if !is_ascii_digits(pid_str) {
		return none
	}
	pid := pid_str.int()
	comm := text[lparen + 1..rparen]
	rest := text[rparen + 1..].trim_space().fields()
	if rest.len < 2 {
		return none
	}
	ppid_str := rest[1]
	if !is_ascii_digits(ppid_str) && !(ppid_str.starts_with('-') && is_ascii_digits(ppid_str[1..])) {
		return none
	}
	return ProcStat{
		pid:  pid
		ppid: ppid_str.int()
		comm: comm
	}
}

// parse_smaps_rollup parses /proc/<pid>/smaps_rollup KiB fields.
pub fn parse_smaps_rollup(text string) map[string]int {
	key_map := {
		'Rss':           'rss_kb'
		'Pss':           'pss_kb'
		'Pss_Anon':      'pss_anon_kb'
		'Pss_File':      'pss_file_kb'
		'Pss_Shmem':     'pss_shmem_kb'
		'Private_Clean': 'private_clean_kb'
		'Private_Dirty': 'private_dirty_kb'
		'Shared_Clean':  'shared_clean_kb'
		'Shared_Dirty':  'shared_dirty_kb'
	}
	mut metrics := map[string]int{}
	for line in text.split_into_lines() {
		if !line.contains(':') {
			continue
		}
		raw_key := line.all_before(':').trim_space()
		mapped := key_map[raw_key] or { continue }
		parts := line.all_after(':').trim_space().fields()
		if parts.len == 0 || !is_ascii_digits(parts[0]) {
			continue
		}
		metrics[mapped] = parts[0].int()
	}
	return metrics
}

// parse_proc_status_rss parses VmRSS (KiB) from /proc/<pid>/status.
pub fn parse_proc_status_rss(text string) ?int {
	for line in text.split_into_lines() {
		if line.starts_with('VmRSS:') {
			parts := line.all_after(':').trim_space().fields()
			if parts.len > 0 && is_ascii_digits(parts[0]) {
				return parts[0].int()
			}
			return none
		}
	}
	return none
}

// descendant_pids returns root_pid and all descendants in BFS stable order.
pub fn descendant_pids(root_pid int, edges map[int][]int) []int {
	mut seen := map[int]bool{}
	mut order := []int{}
	mut queue := [root_pid]
	mut head := 0
	for head < queue.len {
		pid := queue[head]
		head++
		if seen[pid] {
			continue
		}
		seen[pid] = true
		order << pid
		mut children := (edges[pid] or { []int{} }).clone()
		children.sort()
		for child in children {
			if !seen[child] {
				queue << child
			}
		}
	}
	return order
}

// collect_linux_process_tree walks /proc/<pid> descendants and sums PSS/RSS via smaps_rollup (VmRSS fallback).
pub fn collect_linux_process_tree(root_pid int, proc_root string) ProcessTreeSnapshot {
	if !os.exists(proc_root) {
		return ProcessTreeSnapshot{
			status: 'unavailable'
			method: 'linux_proc'
			reason: '${proc_root} does not exist'
		}
	}
	entries := os.ls(proc_root) or {
		return ProcessTreeSnapshot{
			status: 'unavailable'
			method: 'linux_proc'
			reason: err.msg()
		}
	}

	mut proc_info := map[int]ProcStat{}
	mut children := map[int][]int{}
	for name in entries {
		if !is_ascii_digits(name) {
			continue
		}
		stat_text := os.read_file(os.join_path(proc_root, name, 'stat')) or { continue }
		parsed := parse_proc_stat(stat_text) or { continue }
		proc_info[parsed.pid] = parsed
		mut list := children[parsed.ppid] or { []int{} }
		list << parsed.pid
		children[parsed.ppid] = list
	}

	if root_pid !in proc_info {
		return ProcessTreeSnapshot{
			status: 'exited'
			method: 'linux_proc_smaps_rollup'
			reason: 'root pid ${root_pid} not present in ${proc_root}'
		}
	}

	tree_pids := descendant_pids(root_pid, children)
	mut processes := []ProcessMemEntry{}
	mut pss_values := []int{}
	mut rss_values := []int{}
	mut fallback_count := 0

	for pid in tree_pids {
		info := proc_info[pid] or { continue }
		pdir := os.join_path(proc_root, '${pid}')
		mut pss_kb := ?int(none)
		mut rss_kb := ?int(none)
		mut source := 'unavailable'
		mut pss_anon := ?int(none)
		mut pss_file := ?int(none)
		mut pss_shmem := ?int(none)

		if rollup_text := os.read_file(os.join_path(pdir, 'smaps_rollup')) {
			rollup := parse_smaps_rollup(rollup_text)
			if pval := rollup['pss_kb'] {
				pss_kb = pval
				if rval := rollup['rss_kb'] {
					rss_kb = rval
				}
				source = 'smaps_rollup'
				if v := rollup['pss_anon_kb'] {
					pss_anon = v
				}
				if v := rollup['pss_file_kb'] {
					pss_file = v
				}
				if v := rollup['pss_shmem_kb'] {
					pss_shmem = v
				}
			}
		}

		if source != 'smaps_rollup' {
			if status_text := os.read_file(os.join_path(pdir, 'status')) {
				if vmrss := parse_proc_status_rss(status_text) {
					rss_kb = vmrss
					source = 'status_vmrss'
					fallback_count++
				}
			}
		}

		if source == 'unavailable' {
			continue
		}
		if pk := pss_kb {
			pss_values << pk
		}
		if rk := rss_kb {
			rss_values << rk
		}
		processes << ProcessMemEntry{
			pid:          pid
			ppid:         info.ppid
			comm:         info.comm
			pss_kb:       pss_kb
			rss_kb:       rss_kb
			source:       source
			pss_anon_kb:  pss_anon
			pss_file_kb:  pss_file
			pss_shmem_kb: pss_shmem
		}
	}

	if processes.len == 0 {
		return ProcessTreeSnapshot{
			status: 'restricted'
			method: 'linux_proc_smaps_rollup'
			reason: 'no readable smaps_rollup or status files in process tree'
		}
	}

	mut total_pss := ?int(none)
	if pss_values.len > 0 {
		mut sum := 0
		for v in pss_values {
			sum += v
		}
		total_pss = sum
	}
	mut total_rss := ?int(none)
	if rss_values.len > 0 {
		mut sum := 0
		for v in rss_values {
			sum += v
		}
		total_rss = sum
	}
	pss_complete := pss_values.len == processes.len && fallback_count == 0
	method := if pss_complete {
		'linux_proc_smaps_rollup'
	} else if pss_values.len > 0 {
		'linux_proc_smaps_rollup_with_status_fallback'
	} else {
		'linux_proc_status_vmrss'
	}

	return ProcessTreeSnapshot{
		status:             'ok'
		method:             method
		process_count:      processes.len
		processes:          processes
		total_pss_kb:       total_pss
		total_pss_mib:      if tp := total_pss {
			?f64(round_n(f64(tp) / 1024.0, 3))
		} else {
			none
		}
		total_rss_kb:       total_rss
		total_rss_mib:      if tr := total_rss {
			?f64(round_n(f64(tr) / 1024.0, 3))
		} else {
			none
		}
		pss_complete:       pss_complete
		fallback_processes: fallback_count
	}
}

// parse_macos_ps parses `ps -axo pid=,ppid=,rss=,comm=` output (rss is KiB on macOS).
pub fn parse_macos_ps(text string) []MacPsRow {
	mut rows := []MacPsRow{}
	for line in text.split_into_lines() {
		stripped := line.trim_space()
		if stripped == '' {
			continue
		}
		// Split into at most 4 fields preserving spaces in comm.
		mut idx := 0
		mut cols := []string{}
		for cols.len < 3 && idx < stripped.len {
			for idx < stripped.len && (stripped[idx] == ` ` || stripped[idx] == `\t`) {
				idx++
			}
			start := idx
			for idx < stripped.len && stripped[idx] != ` ` && stripped[idx] != `\t` {
				idx++
			}
			if idx > start {
				cols << stripped[start..idx]
			}
		}
		for idx < stripped.len && (stripped[idx] == ` ` || stripped[idx] == `\t`) {
			idx++
		}
		if cols.len < 3 || idx >= stripped.len {
			continue
		}
		if !is_ascii_digits(cols[0]) || !is_ascii_digits(cols[1]) || !is_ascii_digits(cols[2]) {
			continue
		}
		rows << MacPsRow{
			pid:    cols[0].int()
			ppid:   cols[1].int()
			rss_kb: cols[2].int()
			comm:   stripped[idx..]
		}
	}
	return rows
}

// parse_macos_footprint parses macOS `footprint` output (text or JSON) into KiB.
pub fn parse_macos_footprint(text string) ?int {
	stripped := text.trim_space()
	if stripped == '' {
		return none
	}
	if stripped.starts_with('{') {
		if raw := json2.decode[json2.Any](stripped) {
			m := raw.as_map()
			for key in ['footprint', 'phys_footprint', 'total_footprint'] {
				if v := m[key] {
					match v {
						int, i64, f64 {
							return int(v.f64() / 1024.0)
						}
						else {}
					}
				}
			}
		}
	}
	for raw_line in stripped.split_into_lines() {
		lower := raw_line.to_lower()
		idx := if lower.contains('phys_footprint:') {
			lower.index('phys_footprint:') or { -1 }
		} else if lower.contains('footprint:') {
			lower.index('footprint:') or { -1 }
		} else {
			-1
		}
		if idx < 0 {
			continue
		}
		after := lower[idx..].all_after(':').trim_space()
		fields := after.fields()
		if fields.len == 0 {
			continue
		}
		val_str := fields[0]
		mut unit := if fields.len >= 2 { fields[1] } else { '' }
		// Handle fused number+unit like "24.5MB" if present.
		mut num_end := 0
		for num_end < val_str.len
			&& ((val_str[num_end] >= `0` && val_str[num_end] <= `9`) || val_str[num_end] == `.`) {
			num_end++
		}
		if num_end == 0 {
			continue
		}
		val := val_str[..num_end].f64()
		if num_end < val_str.len {
			unit = val_str[num_end..]
		}
		if unit == 'b' {
			return int(val / 1024.0)
		}
		if unit in ['kb', 'kib'] {
			return int(math.round(val))
		}
		if unit in ['mb', 'mib'] {
			return int(math.round(val * 1024.0))
		}
		if unit in ['gb', 'gib'] {
			return int(math.round(val * 1024.0 * 1024.0))
		}
	}
	return none
}

// collect_macos_process_tree walks the macOS process tree via `ps` and optionally `footprint`.
pub fn collect_macos_process_tree(root_pid int) ProcessTreeSnapshot {
	ps_res := run_cmd(['ps', '-axo', 'pid=,ppid=,rss=,comm='], timeout_ms: 5000)
	if ps_res.exit_code == 127 || ps_res.timed_out {
		return ProcessTreeSnapshot{
			status: 'unavailable'
			method: 'macos_ps_footprint'
			reason: ps_res.stderr
		}
	}
	rows := parse_macos_ps(ps_res.stdout)
	mut by_pid := map[int]MacPsRow{}
	mut children := map[int][]int{}
	for r in rows {
		by_pid[r.pid] = r
		mut list := children[r.ppid] or { []int{} }
		list << r.pid
		children[r.ppid] = list
	}
	if root_pid !in by_pid {
		return ProcessTreeSnapshot{
			status: 'exited'
			method: 'macos_ps_footprint'
			reason: 'root pid ${root_pid} exited'
		}
	}

	tree_pids := descendant_pids(root_pid, children)
	footprint_bin := which_exe('footprint')
	mut processes := []ProcessMemEntry{}
	mut fp_values := []int{}
	mut rss_values := []int{}
	mut fallback_count := 0

	for pid in tree_pids {
		row := by_pid[pid] or { continue }
		mut fp_kb := ?int(none)
		mut source := 'ps_rss'
		if fp := footprint_bin {
			fp_res := run_cmd([fp, '-p', '${pid}'], timeout_ms: 5000)
			if fp_res.exit_code == 0 {
				if parsed := parse_macos_footprint(fp_res.stdout) {
					fp_kb = parsed
					source = 'footprint'
				}
			}
		}
		if f := fp_kb {
			fp_values << f
		} else {
			fallback_count++
		}
		rss_values << row.rss_kb
		processes << ProcessMemEntry{
			pid:    pid
			ppid:   row.ppid
			comm:   os.base(row.comm)
			pss_kb: fp_kb
			rss_kb: row.rss_kb
			source: source
		}
	}

	mut total_fp := ?int(none)
	if fp_values.len > 0 {
		mut sum := 0
		for v in fp_values {
			sum += v
		}
		total_fp = sum
	}
	mut total_rss := ?int(none)
	if rss_values.len > 0 {
		mut sum := 0
		for v in rss_values {
			sum += v
		}
		total_rss = sum
	}
	complete := fp_values.len == processes.len && fallback_count == 0
	return ProcessTreeSnapshot{
		status:             'ok'
		method:             if complete { 'macos_footprint' } else { 'macos_ps_rss' }
		process_count:      processes.len
		processes:          processes
		total_pss_kb:       total_fp
		total_pss_mib:      if tf := total_fp {
			?f64(round_n(f64(tf) / 1024.0, 3))
		} else {
			none
		}
		total_rss_kb:       total_rss
		total_rss_mib:      if tr := total_rss {
			?f64(round_n(f64(tr) / 1024.0, 3))
		} else {
			none
		}
		pss_complete:       complete
		fallback_processes: fallback_count
	}
}

// parse_windows_cim_processes parses PowerShell Get-CimInstance Win32_Process JSON output.
pub fn parse_windows_cim_processes(json_text string) []WinCimRow {
	stripped := json_text.trim_space()
	if stripped == '' {
		return []
	}
	raw := json2.decode[json2.Any](stripped) or { return [] }
	items := match raw {
		[]json2.Any { raw }
		map[string]json2.Any { [json2.Any(raw)] }
		else { []json2.Any{} }
	}
	mut rows := []WinCimRow{}
	for item in items {
		m := item.as_map()
		pid_any := m['ProcessId'] or { continue }
		ppid_any := m['ParentProcessId'] or { json2.Any(0) }
		pid := pid_any.int()
		ppid := ppid_any.int()
		if pid <= 0 {
			continue
		}
		ws := if v := m['WorkingSetSize'] {
			match v {
				json2.Null { ?int(none) }
				else { ?int(int(v.i64() / 1024)) }
			}
		} else {
			?int(none)
		}
		priv := if v := m['PrivatePageCount'] {
			match v {
				json2.Null { ?int(none) }
				else { ?int(int(v.i64() / 1024)) }
			}
		} else {
			?int(none)
		}
		comm := if v := m['Name'] { v.str() } else { '' }
		rows << WinCimRow{
			pid:        pid
			ppid:       ppid
			comm:       comm
			rss_kb:     ws
			private_kb: priv
		}
	}
	return rows
}

// collect_windows_process_tree walks the Windows process tree via PowerShell Win32_Process.
pub fn collect_windows_process_tree(root_pid int) ProcessTreeSnapshot {
	ps_exe := which_exe('powershell') or {
		which_exe('pwsh') or {
			return ProcessTreeSnapshot{
				status: 'unavailable'
				method: 'windows_cim'
				reason: 'powershell/pwsh not found'
			}
		}
	}
	cmd := 'Get-CimInstance Win32_Process | Select-Object ProcessId,ParentProcessId,Name,WorkingSetSize,PrivatePageCount | ConvertTo-Json -Compress'
	res := run_cmd([ps_exe, '-NoProfile', '-Command', cmd], timeout_ms: 10_000)
	if res.exit_code != 0 {
		return ProcessTreeSnapshot{
			status: 'unavailable'
			method: 'windows_cim'
			reason: res.stderr
		}
	}
	rows := parse_windows_cim_processes(res.stdout)
	mut by_pid := map[int]WinCimRow{}
	mut children := map[int][]int{}
	for r in rows {
		by_pid[r.pid] = r
		mut list := children[r.ppid] or { []int{} }
		list << r.pid
		children[r.ppid] = list
	}
	if root_pid !in by_pid {
		return ProcessTreeSnapshot{
			status: 'exited'
			method: 'windows_workingset64'
			reason: 'root pid ${root_pid} exited'
		}
	}
	tree_pids := descendant_pids(root_pid, children)
	mut processes := []ProcessMemEntry{}
	mut rss_sum := 0
	mut rss_has := false
	mut priv_sum := 0
	mut priv_has := false
	for pid in tree_pids {
		row := by_pid[pid] or { continue }
		if rk := row.rss_kb {
			rss_sum += rk
			rss_has = true
		}
		if pk := row.private_kb {
			priv_sum += pk
			priv_has = true
		}
		processes << ProcessMemEntry{
			pid:    pid
			ppid:   row.ppid
			comm:   row.comm
			pss_kb: row.private_kb
			rss_kb: row.rss_kb
			source: 'win32_workingset64'
		}
	}
	total_priv := if priv_has { ?int(priv_sum) } else { none }
	total_rss := if rss_has { ?int(rss_sum) } else { none }
	return ProcessTreeSnapshot{
		status:             'ok'
		method:             'windows_workingset64'
		process_count:      processes.len
		processes:          processes
		total_pss_kb:       total_priv
		total_pss_mib:      if tp := total_priv {
			?f64(round_n(f64(tp) / 1024.0, 3))
		} else {
			none
		}
		total_rss_kb:       total_rss
		total_rss_mib:      if tr := total_rss {
			?f64(round_n(f64(tr) / 1024.0, 3))
		} else {
			none
		}
		pss_complete:       false
		fallback_processes: processes.len
		note:               'Windows reports PrivatePageCount/WorkingSet64 across the process tree (not Linux PSS).'
	}
}

// sample_process_tree dispatches process-tree memory measurement for the given or current OS.
pub fn sample_process_tree(root_pid int, platform_name string, proc_root string) ProcessTreeSnapshot {
	plat := if platform_name != '' { platform_name } else { os.user_os() }
	if plat.starts_with('linux') {
		return collect_linux_process_tree(root_pid, proc_root)
	}
	if plat == 'darwin' || plat == 'macos' {
		return collect_macos_process_tree(root_pid)
	}
	if plat in ['win32', 'cygwin', 'windows'] {
		return collect_windows_process_tree(root_pid)
	}
	return ProcessTreeSnapshot{
		status: 'unsupported'
		method: 'unsupported:${plat}'
	}
}

fn spawn_silent_process(binary string, args []string, env map[string]string, use_env bool) &os.Process {
	mut proc := os.new_process(binary)
	if args.len > 0 {
		proc.set_args(args)
	}
	if use_env || env.len > 0 {
		proc.set_environment(env)
	}
	proc.set_redirect_stdio()
	proc.run()
	return proc
}

fn terminate_process(mut proc os.Process) {
	if proc.is_alive() {
		proc.signal_term()
		sw := time.new_stopwatch()
		for proc.is_alive() && sw.elapsed().milliseconds() < 3000 {
			time.sleep(20 * time.millisecond)
		}
		if proc.is_alive() {
			proc.signal_kill()
		}
	}
	proc.wait()
	proc.close()
}

// measure_startup measures cold and warm spawn-to-exit wall-clock latency distributions.
pub fn measure_startup(binary string, args []string, runs int, cold_runs int, warmup int, env map[string]string, use_env bool) StartupResult {
	mut cold_samples := []f64{}
	mut cold_codes := []int{}
	for _ in 0 .. math.max(0, cold_runs) {
		sw := time.new_stopwatch()
		mut proc := spawn_silent_process(binary, args, env, use_env)
		proc.wait()
		cold_samples << f64(sw.elapsed()) / f64(time.second)
		cold_codes << proc.code
		proc.close()
	}

	for _ in 0 .. math.max(0, warmup) {
		mut proc := spawn_silent_process(binary, args, env, use_env)
		proc.wait()
		proc.close()
	}

	mut warm_samples := []f64{}
	mut warm_codes := []int{}
	for _ in 0 .. math.max(0, runs) {
		sw := time.new_stopwatch()
		mut proc := spawn_silent_process(binary, args, env, use_env)
		proc.wait()
		warm_samples << f64(sw.elapsed()) / f64(time.second)
		warm_codes << proc.code
		proc.close()
	}

	return StartupResult{
		cold:            summarize_latencies(cold_samples)
		warm:            summarize_latencies(warm_samples)
		cold_exit_codes: cold_codes
		warm_exit_codes: warm_codes
	}
}

fn rss_via_gnu_time(binary string, args []string, runs int, env map[string]string, use_env bool) []int {
	mut samples_kb := []int{}
	mut cmd := ['/usr/bin/time', '-v', binary]
	cmd << args
	for _ in 0 .. runs {
		res := run_cmd(cmd, env: env, use_env: use_env, timeout_ms: 120_000)
		for line in res.stderr.split_into_lines() {
			if line.contains('Maximum resident set size') && line.contains(':') {
				val_str := line.all_after_last(':').trim_space()
				if is_ascii_digits(val_str) {
					samples_kb << val_str.int()
				}
			}
		}
	}
	return samples_kb
}

fn rss_via_wait4(binary string, args []string, runs int, env map[string]string, use_env bool) ![]int {
	$if windows {
		return []int{}
	} $else {
		mut samples_kb := []int{}
		mut argv := []&char{cap: args.len + 2}
		argv << &char(binary.str)
		for a in args {
			argv << &char(a.str)
		}
		argv << &char(unsafe { nil })

		mut env_strs := []string{}
		mut envp := []&char{}
		if use_env || env.len > 0 {
			for k, v in env {
				env_strs << '${k}=${v}'
			}
			for s in env_strs {
				envp << &char(s.str)
			}
			envp << &char(unsafe { nil })
		}

		for _ in 0 .. runs {
			pid := C.fork()
			if pid == 0 {
				devnull := C.open(c'/dev/null', C.O_WRONLY, 0)
				if devnull >= 0 {
					C.dup2(devnull, 1)
					C.dup2(devnull, 2)
					C.close(devnull)
				}
				if use_env || env.len > 0 {
					C.execve(&char(binary.str), argv.data, envp.data)
				} else {
					C.execv(&char(binary.str), argv.data)
				}
				C._exit(127)
			}
			if pid < 0 {
				return error('fork failed during rss_via_wait4')
			}
			mut status := i32(0)
			mut ru := C.rusage{}
			C.wait4(pid, &status, 0, &ru)
			// WIFEXITED(s): (s & 0x7f) == 0; WEXITSTATUS(s): (s >> 8) & 0xff
			if (status & 0x7f) != 0 || ((status >> 8) & 0xff) != 0 {
				return error('binary exited abnormally during RSS run: status=${status}')
			}
			$if macos {
				samples_kb << int(ru.ru_maxrss / 1024)
			} $else {
				samples_kb << int(ru.ru_maxrss)
			}
		}
		return samples_kb
	}
}

// measure_rss_direct measures direct/main-process peak RSS using /usr/bin/time -v or wait4 ru_maxrss.
pub fn measure_rss_direct(binary string, args []string, runs int, env map[string]string, use_env bool) DirectRssResult {
	mut kb := []int{}
	mut method := ''
	if os.exists('/usr/bin/time') {
		kb = rss_via_gnu_time(binary, args, runs, env, use_env)
		method = '/usr/bin/time -v (Maximum resident set size, direct child)'
	} else {
		$if !windows {
			kb = rss_via_wait4(binary, args, runs, env, use_env) or { []int{} }
			method = 'resource/os.wait4 ru_maxrss (direct child; /usr/bin/time absent)'
		} $else {
			method = 'unavailable (no /usr/bin/time or os.wait4)'
		}
	}
	if kb.len == 0 {
		return DirectRssResult{
			method:     method
			samples_kb: []
			scope:      'direct/main process only; not process-tree PSS'
		}
	}
	mut peak := kb[0]
	for v in kb {
		if v > peak {
			peak = v
		}
	}
	med := median_int(kb) or { peak }
	return DirectRssResult{
		method:        method
		peak_rss_kb:   peak
		peak_rss_mib:  round_n(f64(peak) / 1024.0, 3)
		median_rss_kb: med
		samples_kb:    kb
		scope:         'direct/main process only; not process-tree PSS'
	}
}

fn pick_larger_snapshot(current ?ProcessTreeSnapshot, candidate ProcessTreeSnapshot) ProcessTreeSnapshot {
	cur := current or { return candidate }
	cur_pss := cur.total_pss_kb or { -1 }
	cur_rss := cur.total_rss_kb or { -1 }
	cand_pss := candidate.total_pss_kb or { -1 }
	cand_rss := candidate.total_rss_kb or { -1 }
	if cand_pss > cur_pss || (cand_pss == cur_pss && cand_rss >= cur_rss) {
		return candidate
	}
	return cur
}

// measure_process_tree runs binary and samples the full OS process tree (root + webview/GPU helpers).
pub fn measure_process_tree(binary string, args []string, runs int, settle_ms int, sample_interval_ms int, terminate_after_ms int, env map[string]string, use_env bool) ProcessTreeReport {
	mut run_snapshots := []ProcessTreeSnapshot{}
	mut pss_samples_kb := []int{}
	mut rss_samples_kb := []int{}

	for _ in 0 .. math.max(1, runs) {
		mut proc := spawn_silent_process(binary, args, env, use_env)
		mut best := ?ProcessTreeSnapshot(none)
		sw := time.new_stopwatch()
		mut settled := false

		for proc.is_alive() {
			_ = proc.stdout_read()
			_ = proc.stderr_read()
			elapsed_ms := sw.elapsed().milliseconds()
			if terminate_after_ms > 0 && elapsed_ms >= terminate_after_ms {
				if !settled {
					snap := sample_process_tree(proc.pid, '', '/proc')
					if snap.status == 'ok' {
						best = snap
					}
				}
				break
			}
			if elapsed_ms >= settle_ms || !settled {
				snap := sample_process_tree(proc.pid, '', '/proc')
				if snap.status == 'ok' {
					best = pick_larger_snapshot(best, snap)
					if elapsed_ms >= settle_ms {
						settled = true
					}
				}
			}
			time.sleep(sample_interval_ms * time.millisecond)
		}
		terminate_process(mut proc)

		if b := best {
			if b.status == 'ok' {
				run_snapshots << b
				if p := b.total_pss_kb {
					pss_samples_kb << p
				}
				if r := b.total_rss_kb {
					rss_samples_kb << r
				}
			}
		}
	}

	if run_snapshots.len == 0 {
		return ProcessTreeReport{
			status:         'fast_exit_unobserved'
			method:         '${os.user_os()}_process_tree_poll'
			runs_observed:  0
			pss_samples_kb: []
			rss_samples_kb: []
			processes:      []
			note:           'Target exited before process-tree sampler observed /proc entries; see `rss` for direct-child ru_maxrss/time-v measurement.'
		}
	}

	mut rep := run_snapshots[0]
	for snap in run_snapshots[1..] {
		rep = pick_larger_snapshot(rep, snap)
	}
	mut peak_pss := ?int(none)
	mut med_pss := ?int(none)
	if pss_samples_kb.len > 0 {
		mut p := pss_samples_kb[0]
		for v in pss_samples_kb {
			if v > p {
				p = v
			}
		}
		peak_pss = p
		med_pss = median_int(pss_samples_kb) or { p }
	}
	mut peak_rss := ?int(none)
	mut med_rss := ?int(none)
	if rss_samples_kb.len > 0 {
		mut r := rss_samples_kb[0]
		for v in rss_samples_kb {
			if v > r {
				r = v
			}
		}
		peak_rss = r
		med_rss = median_int(rss_samples_kb) or { r }
	}

	return ProcessTreeReport{
		status:             'ok'
		method:             rep.method
		runs_observed:      run_snapshots.len
		process_count:      rep.process_count
		pss_complete:       rep.pss_complete
		fallback_processes: rep.fallback_processes
		peak_pss_kb:        peak_pss
		peak_pss_mib:       if p := peak_pss {
			?f64(round_n(f64(p) / 1024.0, 3))
		} else {
			none
		}
		median_pss_kb:      med_pss
		median_pss_mib:     if m := med_pss {
			?f64(round_n(f64(m) / 1024.0, 3))
		} else {
			none
		}
		pss_samples_kb:     pss_samples_kb
		peak_rss_kb:        peak_rss
		peak_rss_mib:       if r := peak_rss {
			?f64(round_n(f64(r) / 1024.0, 3))
		} else {
			none
		}
		median_rss_kb:      med_rss
		median_rss_mib:     if m := med_rss {
			?f64(round_n(f64(m) / 1024.0, 3))
		} else {
			none
		}
		rss_samples_kb:     rss_samples_kb
		processes:          rep.processes
	}
}

// measure_settled_gui_tree launches a GUI app, verifies it stays alive through settle_ms, and samples process-tree PSS/RSS.
pub fn measure_settled_gui_tree(binary string, args []string, runs int, settle_ms int, sample_count int, sample_interval_ms int, env map[string]string, use_env bool) SettledGuiTreeReport {
	$if !linux {
		return SettledGuiTreeReport{
			status: 'skipped'
			reason: 'Linux /proc/<pid>/smaps_rollup measurement requires Linux (got ${os.user_os()})'
		}
	}

	mut run_snapshots := []ProcessTreeSnapshot{}
	mut pss_samples_kb := []int{}
	mut rss_samples_kb := []int{}

	for _ in 0 .. math.max(1, runs) {
		mut proc := spawn_silent_process(binary, args, env, use_env)
		mut early_stderr := ''
		mut early_exited := false
		mut early_code := 0
		sw := time.new_stopwatch()

		for sw.elapsed().milliseconds() < settle_ms {
			_ = proc.stdout_read()
			err_chunk := proc.stderr_read()
			if err_chunk.len > 0 {
				early_stderr += err_chunk
			}
			if !proc.is_alive() {
				proc.wait()
				early_exited = true
				early_code = proc.code
				for {
					rem := proc.stderr_read()
					if rem.len == 0 {
						break
					}
					early_stderr += rem
				}
				break
			}
			time.sleep(100 * time.millisecond)
		}

		if early_exited {
			proc.close()
			trimmed := early_stderr.trim_space()
			tail := if trimmed.len > 400 { trimmed[..400] } else { trimmed }
			reason := 'process exited after <${settle_ms}ms with code ${early_code}' +
				if tail != '' { ': ${tail}' } else { '' }
			return SettledGuiTreeReport{
				status: 'early_exit'
				reason: reason
			}
		}

		mut settled_snaps := []ProcessTreeSnapshot{}
		n_samples := math.max(1, sample_count)
		for idx in 0 .. n_samples {
			if !proc.is_alive() {
				break
			}
			_ = proc.stdout_read()
			_ = proc.stderr_read()
			snap := collect_linux_process_tree(proc.pid, '/proc')
			if snap.status == 'ok' {
				settled_snaps << snap
			}
			if idx + 1 < n_samples {
				time.sleep(sample_interval_ms * time.millisecond)
			}
		}
		terminate_process(mut proc)

		if settled_snaps.len == 0 {
			return SettledGuiTreeReport{
				status: 'unobserved'
				reason: 'process tree unreadable after settle window'
			}
		}

		mut best := settled_snaps[0]
		for snap in settled_snaps[1..] {
			if snap.process_count > best.process_count
				|| (snap.process_count == best.process_count && (snap.total_pss_kb or { -1 }) >= (best.total_pss_kb or { -1 })) {
				best = snap
			}
		}
		run_snapshots << best
		if p := best.total_pss_kb {
			pss_samples_kb << p
		}
		if r := best.total_rss_kb {
			rss_samples_kb << r
		}
	}

	mut rep := run_snapshots[0]
	for snap in run_snapshots[1..] {
		rep = pick_larger_snapshot(rep, snap)
	}
	med_pss := if pss_samples_kb.len > 0 {
		?int(median_int(pss_samples_kb) or { pss_samples_kb[0] })
	} else {
		none
	}
	med_rss := if rss_samples_kb.len > 0 {
		?int(median_int(rss_samples_kb) or { rss_samples_kb[0] })
	} else {
		none
	}
	mut peak_pss := ?int(none)
	if pss_samples_kb.len > 0 {
		mut p := pss_samples_kb[0]
		for v in pss_samples_kb {
			if v > p {
				p = v
			}
		}
		peak_pss = p
	}
	mut peak_rss := ?int(none)
	if rss_samples_kb.len > 0 {
		mut r := rss_samples_kb[0]
		for v in rss_samples_kb {
			if v > r {
				r = v
			}
		}
		peak_rss = r
	}

	return SettledGuiTreeReport{
		status:                    'ok'
		method:                    rep.method
		settle_ms:                 settle_ms
		runs_observed:             run_snapshots.len
		pss_complete:              rep.pss_complete
		live_webview_tree_pss_kib: med_pss
		live_webview_tree_rss_kib: med_rss
		peak_pss_kib:              peak_pss
		peak_rss_kib:              peak_rss
		pss_samples_kib:           pss_samples_kb
		rss_samples_kib:           rss_samples_kb
		process_count:             rep.process_count
		processes:                 rep.processes
	}
}
