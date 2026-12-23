module benchlib

import os
import runtime
import time

pub struct DisplayInfo {
pub:
	available          bool
	kind               ?string @[json_null]
	display            ?string @[json_null]
	wayland_display    ?string @[json_null]
	xdg_session_type   ?string @[json_null]
	xvfb_run_available bool
	reason             ?string
}

pub struct GithubActionsMeta {
pub:
	run_url    string
	run_id     string
	run_number ?string @[json_null]
	workflow   ?string @[json_null]
	repository string
	ref        ?string @[json_null]
	sha        ?string @[json_null]
}

pub struct EnvironmentInfo {
pub mut:
	timestamp_utc    string
	hostname         string
	os               string
	os_release       string
	kernel           string
	platform         string
	arch             string
	cpu_model        ?string @[json_null]
	cpu_count        int
	ram_total_bytes  ?i64    @[json_null]
	ram_total_mib    ?f64    @[json_null]
	v_version        ?string @[json_null]
	gnu_time_present bool
	display          DisplayInfo
	toolchains       map[string]?string
	build_flags      []string
	sample_sizes     map[string]int
}

// probe_cmd_version runs a command and returns the first non-empty line of stdout/stderr.
pub fn probe_cmd_version(cmd []string) ?string {
	if cmd.len == 0 {
		return none
	}
	which_exe(cmd[0]) or { return none }
	res := run_cmd(cmd, timeout_ms: 5000)
	text := if res.stdout.trim_space() != '' {
		res.stdout.trim_space()
	} else {
		res.stderr.trim_space()
	}
	if text == '' {
		return none
	}
	for line in text.split_into_lines() {
		trimmed := line.trim_space()
		if trimmed != '' {
			return trimmed
		}
	}
	return none
}

// detect_display detects whether a GUI display server is available on the current OS.
pub fn detect_display(env map[string]string) DisplayInfo {
	$if linux {
		wayland := (env['WAYLAND_DISPLAY'] or { '' }).trim_space()
		x11 := (env['DISPLAY'] or { '' }).trim_space()
		session := (env['XDG_SESSION_TYPE'] or { '' }).trim_space()
		xvfb := which_exe('xvfb-run') != none
		if wayland != '' {
			return DisplayInfo{
				available:          true
				kind:               'wayland'
				display:            if x11 != '' { x11 } else { none }
				wayland_display:    wayland
				xdg_session_type:   if session != '' { session } else { none }
				xvfb_run_available: xvfb
			}
		}
		if x11 != '' {
			return DisplayInfo{
				available:          true
				kind:               'x11'
				display:            x11
				wayland_display:    none
				xdg_session_type:   if session != '' { session } else { none }
				xvfb_run_available: xvfb
			}
		}
		return DisplayInfo{
			available:          false
			kind:               none
			display:            none
			wayland_display:    none
			xdg_session_type:   if session != '' { session } else { none }
			xvfb_run_available: xvfb
			reason:             'neither DISPLAY nor WAYLAND_DISPLAY is set'
		}
	} $else $if macos {
		return DisplayInfo{
			available: true
			kind:      'cocoa'
		}
	} $else $if windows {
		return DisplayInfo{
			available: true
			kind:      'win32'
		}
	} $else {
		return DisplayInfo{
			available: false
			reason:    'unknown OS'
		}
	}
}

fn read_cpu_model() ?string {
	$if linux {
		if txt := os.read_file('/proc/cpuinfo') {
			for line in txt.split_into_lines() {
				if line.to_lower().starts_with('model name') && line.contains(':') {
					val := line.all_after(':').trim_space()
					if val != '' {
						return val
					}
				}
			}
		}
	} $else $if macos {
		if out := probe_cmd_version(['sysctl', '-n', 'machdep.cpu.brand_string']) {
			return out
		}
	}
	u := os.uname()
	if u.machine != '' {
		return u.machine
	}
	return none
}

fn read_total_ram_bytes() ?i64 {
	$if linux {
		if txt := os.read_file('/proc/meminfo') {
			for line in txt.split_into_lines() {
				if line.starts_with('MemTotal:') {
					fields := line.all_after(':').trim_space().fields()
					if fields.len > 0 {
						kb := fields[0].i64()
						if kb > 0 {
							return kb * 1024
						}
					}
				}
			}
		}
	} $else $if macos {
		if out := probe_cmd_version(['sysctl', '-n', 'hw.memsize']) {
			val := out.i64()
			if val > 0 {
				return val
			}
		}
	}
	return none
}

// collect_environment gathers host OS, hardware, RAM, display, and toolchain metadata.
pub fn collect_environment(build_flags []string, sample_sizes map[string]int) EnvironmentInfo {
	ram_bytes := read_total_ram_bytes()
	ram_mib := if rb := ram_bytes {
		?f64(round_n(f64(rb) / (1024.0 * 1024.0), 1))
	} else {
		none
	}
	u := os.uname()
	os_name := current_os_name()
	os_rel := u.release
	arch := current_arch_name()
	host := os.hostname() or { u.nodename }
	v_ver := probe_cmd_version(['v', 'version'])

	mut toolchains := map[string]?string{}
	toolchains['v'] = v_ver
	toolchains['gcc'] = probe_cmd_version(['gcc', '--version'])
	toolchains['clang'] = probe_cmd_version(['clang', '--version'])
	toolchains['rustc'] = probe_cmd_version(['rustc', '--version'])
	toolchains['cargo'] = probe_cmd_version(['cargo', '--version'])
	toolchains['go'] = probe_cmd_version(['go', 'version'])
	toolchains['node'] = probe_cmd_version(['node', '--version'])
	toolchains['npm'] = probe_cmd_version(['npm', '--version'])
	toolchains['electron'] = probe_cmd_version(['electron', '--version'])
	toolchains['wails'] = probe_cmd_version(['wails', 'version'])
	toolchains['neu'] = probe_cmd_version(['neu', '--version'])

	return EnvironmentInfo{
		timestamp_utc:    time.utc().format_rfc3339()
		hostname:         host
		os:               os_name
		os_release:       os_rel
		kernel:           '${os_name} ${os_rel} (${u.version})'
		platform:         '${os_name}-${os_rel}-${arch}'
		arch:             arch
		cpu_model:        read_cpu_model()
		cpu_count:        runtime.nr_cpus()
		ram_total_bytes:  ram_bytes
		ram_total_mib:    ram_mib
		v_version:        v_ver
		gnu_time_present: os.exists('/usr/bin/time')
		display:          detect_display(os.environ())
		toolchains:       toolchains
		build_flags:      build_flags.clone()
		sample_sizes:     sample_sizes.clone()
	}
}

// collect_github_actions_metadata extracts GitHub Actions run metadata if present in env.
pub fn collect_github_actions_metadata(env map[string]string) ?GithubActionsMeta {
	run_id := (env['GITHUB_RUN_ID'] or { '' }).trim_space()
	repo := (env['GITHUB_REPOSITORY'] or { '' }).trim_space()
	if run_id == '' || repo == '' {
		return none
	}
	mut server := (env['GITHUB_SERVER_URL'] or { 'https://github.com' }).trim_space()
	if server == '' {
		server = 'https://github.com'
	}
	server = server.trim_right('/')
	run_num := (env['GITHUB_RUN_NUMBER'] or { '' }).trim_space()
	wf := (env['GITHUB_WORKFLOW'] or { '' }).trim_space()
	git_ref := (env['GITHUB_REF'] or { '' }).trim_space()
	git_sha := (env['GITHUB_SHA'] or { '' }).trim_space()
	return GithubActionsMeta{
		run_url:    '${server}/${repo}/actions/runs/${run_id}'
		run_id:     run_id
		run_number: if run_num != '' { run_num } else { none }
		workflow:   if wf != '' { wf } else { none }
		repository: repo
		ref:        if git_ref != '' { git_ref } else { none }
		sha:        if git_sha != '' { git_sha } else { none }
	}
}

pub struct DisplaySession {
pub:
	env map[string]string
mut:
	proc &os.Process = unsafe { nil }
}

// close terminates any temporary Xvfb process started by acquire_display.
pub fn (mut s DisplaySession) close() {
	if s.proc != unsafe { nil } {
		if s.proc.is_alive() {
			s.proc.signal_term()
			sw := time.new_stopwatch()
			for s.proc.is_alive() && sw.elapsed().milliseconds() < 3000 {
				time.sleep(20 * time.millisecond)
			}
			if s.proc.is_alive() {
				s.proc.signal_kill()
			}
		}
		s.proc.wait()
		s.proc.close()
		s.proc = unsafe { nil }
	}
}

// acquire_display ensures DISPLAY or WAYLAND_DISPLAY is set by starting a temporary Xvfb if needed.
pub fn acquire_display(base_env map[string]string) DisplaySession {
	mut env := base_env.clone()
	if (env['DISPLAY'] or { '' }) != '' || (env['WAYLAND_DISPLAY'] or { '' }) != '' {
		return DisplaySession{
			env: env
		}
	}
	xvfb_bin := which_exe('Xvfb') or {
		return DisplaySession{
			env: env
		}
	}
	mut chosen_disp := ''
	for d in 99 .. 120 {
		if !os.exists('/tmp/.X${d}-lock') && !os.exists('/tmp/.X11-unix/X${d}') {
			chosen_disp = ':${d}'
			break
		}
	}
	if chosen_disp == '' {
		return DisplaySession{
			env: env
		}
	}
	mut proc := os.new_process(xvfb_bin)
	proc.set_args([chosen_disp, '-screen', '0', '1280x800x24', '-nolisten', 'tcp'])
	proc.set_redirect_stdio()
	proc.run()
	disp_num := chosen_disp.all_after(':')
	sock_path := '/tmp/.X11-unix/X${disp_num}'
	sw := time.new_stopwatch()
	for sw.elapsed().milliseconds() < 3000 {
		if os.exists(sock_path) || !proc.is_alive() {
			break
		}
		time.sleep(25 * time.millisecond)
	}
	if proc.is_alive() {
		env['DISPLAY'] = chosen_disp
		return DisplaySession{
			env:  env
			proc: proc
		}
	}
	proc.wait()
	proc.close()
	return DisplaySession{
		env: env
	}
}
