module benchlib

import json2
import net
import net.http
import os
import strings
import time

pub const dez_sidecar_subdirs = ['binaries', 'fonts', 'libs', 'builtin-apps']!

pub struct DezWebDriverResult {
pub:
	startup_to_visible_ms ?f64
	e2e_ipc_details       map[string]json2.Any
}

pub type DezWebDriverFn = fn (mode string, binary string, repo_dir string, env map[string]string, warmup int, iterations int, startup_timeout_s f64, hooks DezHooks) DezWebDriverResult

pub type ResolveDriverFn = fn (env map[string]string) ?string

pub type FreePortFn = fn () !int

pub type WaitPortFn = fn (port int, timeout_s f64) bool

// SpawnedProcess wraps an optional background process handle for testable WebDriver hooks.
pub struct SpawnedProcess {
pub mut:
	proc ?&os.Process
}

pub type SpawnBgFn = fn (cmd []string, cwd string, env map[string]string) !SpawnedProcess

pub struct DezHooks {
pub:
	which_fn     WhichFn      = which_exe
	run_fn       CmdRunFn     = run_cmd
	timed_fn     TimedCmdFn   = timed_cmd
	gui_fn       SettledGuiFn = measure_settled_gui_tree
	wd_fn        ?DezWebDriverFn
	driver_fn    ResolveDriverFn = resolve_webkit_webdriver
	free_port_fn FreePortFn      = find_free_port
	wait_port_fn WaitPortFn      = wait_for_port
	spawn_bg_fn  ?SpawnBgFn
}

// resolve_dez_dir resolves a Dez repository directory from explicit path or env var.
pub fn resolve_dez_dir(path string, env_var string) ?string {
	mut candidates := []string{}
	if path != '' {
		candidates << path
	}
	env_val := os.getenv(env_var).trim_space()
	if env_val != '' {
		candidates << env_val
	}
	for cand in candidates {
		resolved := os.real_path(cand)
		if os.is_file(os.join_path(resolved, 'package.json')) {
			return resolved
		}
	}
	return none
}

// measure_dez_disk_usage measures Dez dev workspace disk usage excluding .git and symlinks.
pub fn measure_dez_disk_usage(repo_dir string, mode string, cache_dirs []string) !map[string]json2.Any {
	if mode !in ['tauri', 'vulpi'] {
		return error('unsupported mode: ${mode}')
	}
	mut build_bytes := i64(0)
	mut node_modules_bytes := i64(0)
	mut sidecars_bytes := i64(0)
	mut sources_bytes := i64(0)

	backend_dir := if mode == 'tauri' { 'src-tauri' } else { 'src-vulpi' }

	if os.exists(repo_dir) && !os.is_link(repo_dir) {
		mut dirs := [repo_dir]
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
						rel := if full.starts_with(repo_dir + os.path_separator) {
							full[repo_dir.len + 1..]
						} else if full.starts_with(repo_dir + '/') {
							full[repo_dir.len + 1..]
						} else {
							name
						}
						parts := rel.split(os.path_separator)
						if parts[0] == 'node_modules' {
							next_bucket = 'node_modules'
						} else if mode == 'tauri' && parts.len >= 2 && parts[0] == 'src-tauri'
							&& parts[1] == 'target' {
							next_bucket = 'build'
						} else if mode == 'vulpi' && parts[0] == 'target' {
							next_bucket = 'build'
						} else if parts.len >= 2 && parts[0] == backend_dir
							&& parts[1] in dez_sidecar_subdirs {
							next_bucket = 'sidecars'
						}
					}
					dirs << full
					buckets << next_bucket
				} else if os.is_file(full) {
					sz := i64(os.file_size(full))
					if bucket == 'build' {
						build_bytes += sz
					} else if bucket == 'node_modules' {
						node_modules_bytes += sz
					} else if bucket == 'sidecars' {
						sidecars_bytes += sz
					} else {
						sources_bytes += sz
					}
				}
			}
		}
	}

	for cdir in cache_dirs {
		build_bytes += dir_size_bytes(cdir)
	}
	total_bytes := build_bytes + node_modules_bytes + sidecars_bytes + sources_bytes
	build_key := if mode == 'tauri' { 'rust_target_bytes' } else { 'vulpi_build_bytes' }

	return {
		'total_bytes':              json2.Any(total_bytes)
		'framework_overhead_bytes': json2.Any(total_bytes - sidecars_bytes)
		'breakdown':                json2.Any({
			build_key:                              json2.Any(build_bytes)
			'node_modules_bytes':                   json2.Any(node_modules_bytes)
			'bundled_sidecars_and_resources_bytes': json2.Any(sidecars_bytes)
			'sources_and_dist_bytes':               json2.Any(sources_bytes)
		})
	}
}

// find_free_port binds to 127.0.0.1:0 and returns an ephemeral TCP port.
pub fn find_free_port() !int {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	defer {
		listener.close() or {}
	}
	addr := listener.addr()!
	return int(addr.port()!)
}

// wait_for_port polls 127.0.0.1:port until TCP connect succeeds or timeout_s expires.
pub fn wait_for_port(port int, timeout_s f64) bool {
	sw := time.new_stopwatch()
	timeout_ms := i64(timeout_s * 1000.0)
	for sw.elapsed().milliseconds() < timeout_ms {
		if mut conn := net.dial_tcp('127.0.0.1:${port}') {
			conn.close() or {}
			return true
		}
		time.sleep(200 * time.millisecond)
	}
	return false
}

fn webdriver_request(method http.Method, url string, payload ?map[string]json2.Any, timeout_s f64) !map[string]json2.Any {
	body := if p := payload { json2.encode(p) } else { '' }
	mut header := http.Header{}
	if body != '' {
		header.set(.content_type, 'application/json')
	}
	timeout_ns := i64(timeout_s * f64(time.second))
	resp := http.fetch(
		url:           url
		method:        method
		header:        header
		data:          body
		read_timeout:  timeout_ns
		write_timeout: timeout_ns
	) or { return error('WebDriver connection error on ${method} ${url}: ${err}') }

	if resp.status_code >= 400 {
		trunc := if resp.body.len > 400 { resp.body[..400] } else { resp.body }
		return error('WebDriver HTTP ${resp.status_code} on ${method} ${url}: ${trunc}')
	}
	if resp.body.trim_space() == '' {
		return map[string]json2.Any{}
	}
	decoded := json2.decode[json2.Any](resp.body) or { return map[string]json2.Any{} }
	return decoded.as_map()
}

// resolve_webkit_webdriver locates WebKitWebDriver from env, PATH, or /usr/bin.
pub fn resolve_webkit_webdriver(env map[string]string) ?string {
	explicit := (env['DEZ_E2E_NATIVE_DRIVER'] or { '' }).trim_space()
	if explicit != '' && os.is_file(explicit) {
		return explicit
	}
	if on_path := which_exe('WebKitWebDriver') {
		return on_path
	}
	default_usr := '/usr/bin/WebKitWebDriver'
	if os.is_file(default_usr) {
		return default_usr
	}
	return none
}

fn default_spawn_bg(cmd []string, cwd string, env map[string]string) !SpawnedProcess {
	mut proc := os.new_process(cmd[0])
	if cmd.len > 1 {
		proc.set_args(cmd[1..])
	}
	if cwd != '' {
		proc.set_work_folder(cwd)
	}
	if env.len > 0 {
		proc.set_environment(env)
	}
	proc.set_redirect_stdio()
	proc.use_pgroup = true
	proc.run()
	if proc.pid <= 0 || proc.status == .aborted {
		err_msg := proc.err
		proc.close()
		return error('failed to start ${cmd[0]}: ${err_msg}')
	}
	return SpawnedProcess{
		proc: proc
	}
}

// measure_dez_webdriver_ipc_and_startup measures Dez WebDriver startup-to-visible and E2E get_app_dir IPC RTT.
pub fn measure_dez_webdriver_ipc_and_startup(mode string, binary string, repo_dir string, env map[string]string, warmup int, iterations int, startup_timeout_s f64, hooks DezHooks) DezWebDriverResult {
	if !os.is_file(binary) {
		return DezWebDriverResult{
			e2e_ipc_details: {
				'status':      json2.Any('skipped')
				'skip_reason': json2.Any('binary not found at ${binary}')
			}
		}
	}
	if (env['DISPLAY'] or { '' }) == '' && (env['WAYLAND_DISPLAY'] or { '' }) == '' {
		return DezWebDriverResult{
			e2e_ipc_details: {
				'status':      json2.Any('skipped')
				'skip_reason': json2.Any('display unavailable (DISPLAY/WAYLAND_DISPLAY unset)')
			}
		}
	}
	wk_driver := hooks.driver_fn(env) or {
		return DezWebDriverResult{
			e2e_ipc_details: {
				'status':      json2.Any('skipped')
				'skip_reason': json2.Any('missing WebDriver: WebKitWebDriver not found')
			}
		}
	}

	port := hooks.free_port_fn() or {
		return DezWebDriverResult{
			e2e_ipc_details: {
				'status':      json2.Any('skipped')
				'skip_reason': json2.Any('failed to allocate free port: ${err}')
			}
		}
	}
	mut driver_cmd := []string{}
	mut driver_env := env.clone()
	mut caps := map[string]json2.Any{}
	mut visible_script := ''
	mut bench_script := ''

	if mode == 'tauri' {
		tauri_driver := hooks.which_fn('tauri-driver') or {
			return DezWebDriverResult{
				e2e_ipc_details: {
					'status':      json2.Any('skipped')
					'skip_reason': json2.Any('missing WebDriver proxy: tauri-driver not found')
				}
			}
		}
		mut native_port := hooks.free_port_fn() or { port + 1 }
		for native_port == port {
			native_port = hooks.free_port_fn() or { port + 1 }
		}
		driver_cmd = [tauri_driver, '--port', '${port}', '--native-port', '${native_port}',
			'--native-driver', wk_driver]
		driver_env['TAURI_WEBVIEW_AUTOMATION'] = 'true'
		caps = {
			'capabilities': json2.Any({
				'alwaysMatch': json2.Any({
					'tauri:options': json2.Any({
						'application': json2.Any(binary)
					})
				})
			})
		}
		visible_script = "const cb = arguments[arguments.length - 1];const inv = window.__TAURI_INTERNALS__ && window.__TAURI_INTERNALS__.invoke;if (!inv) { cb(false); return; }inv('plugin:window|is_visible', { label: 'main' }).then(v => cb(v === true)).catch(() => cb(false));"
		bench_script = "const warmup = arguments[0];const iters = arguments[1];const cb = arguments[2];(async () => {  const inv = window.__TAURI_INTERNALS__ && window.__TAURI_INTERNALS__.invoke;  if (!inv) { cb({ ok: false, error: '__TAURI_INTERNALS__.invoke unavailable' }); return; }  for (let i = 0; i < warmup; i++) { await inv('get_app_dir', { root: 'app' }); }  const samplesUs = [];  const tAll0 = performance.now();  for (let i = 0; i < iters; i++) {    const t0 = performance.now();    await inv('get_app_dir', { root: 'app' });    samplesUs.push((performance.now() - t0) * 1000.0);  }  const elapsedMs = performance.now() - tAll0;  cb({ ok: true, samplesUs, elapsedMs });})().catch(err => cb({ ok: false, error: String(err) }));"
	} else if mode == 'vulpi' {
		driver_cmd = [wk_driver, '--port=${port}']
		driver_env['VULPI_WEBVIEW_AUTOMATION'] = '1'
		caps = {
			'capabilities': json2.Any({
				'alwaysMatch': json2.Any({
					'webkitgtk:browserOptions': json2.Any({
						'binary': json2.Any(binary)
					})
				})
			})
		}
		visible_script = "const cb = arguments[arguments.length - 1];const inv = window.__vulpi__ && window.__vulpi__.invoke;if (!inv) { cb(false); return; }inv('is_window_visible').then(v => cb(v === true || v === 'true')).catch(() => cb(false));"
		bench_script = "const warmup = arguments[0];const iters = arguments[1];const cb = arguments[2];(async () => {  const inv = window.__vulpi__ && window.__vulpi__.invoke;  if (!inv) { cb({ ok: false, error: '__vulpi__.invoke unavailable' }); return; }  for (let i = 0; i < warmup; i++) { await inv('get_app_dir', { root: 'app' }); }  const samplesUs = [];  const tAll0 = performance.now();  for (let i = 0; i < iters; i++) {    const t0 = performance.now();    await inv('get_app_dir', { root: 'app' });    samplesUs.push((performance.now() - t0) * 1000.0);  }  const elapsedMs = performance.now() - tAll0;  cb({ ok: true, samplesUs, elapsedMs });})().catch(err => cb({ ok: false, error: String(err) }));"
	} else {
		return DezWebDriverResult{
			e2e_ipc_details: {
				'status':      json2.Any('skipped')
				'skip_reason': json2.Any('unsupported mode: ${mode}')
			}
		}
	}

	wd_home := os.join_path(os.temp_dir(), 'dez-wd-${mode}-${os.getpid()}-${time.ticks()}')
	os.mkdir_all(os.join_path(wd_home, '.config')) or {}
	os.mkdir_all(os.join_path(wd_home, '.cache')) or {}
	defer {
		os.rmdir_all(wd_home) or {}
	}
	driver_env['HOME'] = wd_home
	driver_env['XDG_CONFIG_HOME'] = os.join_path(wd_home, '.config')
	driver_env['XDG_CACHE_HOME'] = os.join_path(wd_home, '.cache')

	spawn_fn := hooks.spawn_bg_fn or { default_spawn_bg }
	mut spawned := spawn_fn(driver_cmd, repo_dir, driver_env) or {
		return DezWebDriverResult{
			e2e_ipc_details: {
				'status':      json2.Any('skipped')
				'skip_reason': json2.Any('WebDriver failed to launch: ${err}')
			}
		}
	}
	mut session_id := ''
	base_url := 'http://127.0.0.1:${port}'
	defer {
		if session_id != '' {
			_ = webdriver_request(.delete, '${base_url}/session/${session_id}', none,
				5.0) or { map[string]json2.Any{} }
		}
		if mut p := spawned.proc {
			if p.is_alive() {
				p.signal_pgkill()
			}
			p.wait()
			p.close()
		}
	}

	if !hooks.wait_port_fn(port, 20.0) {
		mut err_tail := ''
		if mut p := spawned.proc {
			if p.is_alive() {
				p.signal_term()
			}
			p.wait()
			err_s := p.stderr_slurp().trim_space()
			err_tail = if err_s.len > 300 { err_s[err_s.len - 300..] } else { err_s }
		}
		return DezWebDriverResult{
			e2e_ipc_details: {
				'status':      json2.Any('skipped')
				'skip_reason': json2.Any('WebDriver failed to listen on port ${port}: ${err_tail}'.trim_space())
			}
		}
	}

	t_launch := time.new_stopwatch()
	sess_res := webdriver_request(.post, '${base_url}/session', caps, 45.0) or {
		return DezWebDriverResult{
			e2e_ipc_details: {
				'status':      json2.Any('skipped')
				'skip_reason': json2.Any(err.msg())
			}
		}
	}
	val_map := if v := sess_res['value'] { v.as_map() } else { map[string]json2.Any{} }
	session_id = (val_map['sessionId'] or { sess_res['sessionId'] or { json2.Any('') } }).str()
	if session_id == '' {
		return DezWebDriverResult{
			e2e_ipc_details: {
				'status':      json2.Any('skipped')
				'skip_reason': json2.Any('WebDriver sessionId missing in response')
			}
		}
	}

	_ = webdriver_request(.post, '${base_url}/session/${session_id}/timeouts', {
		'script':   json2.Any(60000)
		'pageLoad': json2.Any(60000)
	}, 15.0) or {
		return DezWebDriverResult{
			e2e_ipc_details: {
				'status':      json2.Any('skipped')
				'skip_reason': json2.Any(err.msg())
			}
		}
	}

	sw_vis := time.new_stopwatch()
	mut visible := false
	for sw_vis.elapsed().milliseconds() < i64(startup_timeout_s * 1000.0) {
		if vis_res := webdriver_request(.post, '${base_url}/session/${session_id}/execute/async',
			{
				'script': json2.Any(visible_script)
				'args':   json2.Any([]json2.Any{})
			}, 15.0)
		{
			if v := vis_res['value'] {
				if v.bool() {
					visible = true
					break
				}
			}
		}
		time.sleep(50 * time.millisecond)
	}
	if !visible {
		return DezWebDriverResult{
			e2e_ipc_details: {
				'status':      json2.Any('skipped')
				'skip_reason': json2.Any('Dez window did not become visible within ${startup_timeout_s}s')
			}
		}
	}
	startup_to_visible_ms := round_n(f64(t_launch.elapsed()) / f64(time.millisecond),
		3)

	ipc_res := webdriver_request(.post, '${base_url}/session/${session_id}/execute/async',
		{
			'script': json2.Any(bench_script)
			'args':   json2.Any([json2.Any(warmup), json2.Any(iterations)])
		}, 90.0) or {
		return DezWebDriverResult{
			startup_to_visible_ms: startup_to_visible_ms
			e2e_ipc_details:       {
				'status':      json2.Any('skipped')
				'skip_reason': json2.Any(err.msg())
			}
		}
	}
	payload := if pv := ipc_res['value'] { pv.as_map() } else { map[string]json2.Any{} }
	ok_val := if ov := payload['ok'] { ov.bool() } else { false }
	if !ok_val {
		err_msg := (payload['error'] or { json2.Any('unknown WebDriver script error') }).str()
		return DezWebDriverResult{
			startup_to_visible_ms: startup_to_visible_ms
			e2e_ipc_details:       {
				'status':      json2.Any('skipped')
				'skip_reason': json2.Any('Dez IPC script failed: ${err_msg}')
			}
		}
	}
	mut samples_us := []f64{}
	if s_any := payload['samplesUs'] {
		for item in s_any.as_array() {
			samples_us << item.f64()
		}
	}
	elapsed_ms := (payload['elapsedMs'] or { json2.Any(0.0) }).f64()
	e2e_details := summarize_ipc_samples(samples_us, iterations, elapsed_ms, 'us_per_webdriver_invoke',
		{
			'warmup':  json2.Any(warmup)
			'command': json2.Any('get_app_dir')
		})
	return DezWebDriverResult{
		startup_to_visible_ms: startup_to_visible_ms
		e2e_ipc_details:       e2e_details
	}
}

fn skipped_dez_entry(target_id string, name string, framework string, ref ?string, commit ?string, reason string) map[string]json2.Any {
	opt_str := fn (v ?string) json2.Any {
		if s := v {
			return json2.Any(s)
		}
		return json2.null
	}
	return {
		'id':                                json2.Any(target_id)
		'name':                              json2.Any(name)
		'framework':                         json2.Any(framework)
		'ref':                               opt_str(ref)
		'commit':                            opt_str(commit)
		'status':                            json2.Any('skipped')
		'skip_reason':                       json2.Any(reason)
		'clean_build_s':                     json2.null
		'incremental_rebuild_s':             json2.null
		'debug_build_s':                     json2.null
		'raw_binary_size_bytes':             json2.null
		'binary_size_bytes':                 json2.null
		'bundle_format':                     json2.null
		'bundle_size_bytes':                 json2.null
		'bundle_skip_reason':                json2.null
		'clean_release_dev_workspace_bytes': json2.null
		'clean_release_breakdown':           json2.null
		'dev_and_release_workspace_bytes':   json2.null
		'dev_and_release_breakdown':         json2.null
		'startup_to_visible_ms':             json2.null
		'live_webview_tree_pss_kib':         json2.null
		'live_webview_tree_rss_kib':         json2.null
		'process_count':                     json2.null
		'processes':                         json2.Any([]json2.Any{})
		'e2e_ipc_rtt_p50_us':                json2.null
		'e2e_ipc_rtt_p95_us':                json2.null
		'e2e_ipc_ops_per_sec':               json2.null
		'e2e_ipc_details':                   json2.Any({
			'status':      json2.Any('skipped')
			'skip_reason': json2.Any(reason)
		})
	}
}

fn find_deb_file(directory string) ?string {
	mut matches := []string{}
	for p in walk_paths(directory, false) {
		if p.ends_with('.deb') {
			matches << p
		}
	}
	if matches.len == 0 {
		return none
	}
	return matches[0]
}

fn stripped_copy_size(binary string, tmp_copy string, hooks DezHooks) i64 {
	raw_size := i64(os.file_size(binary))
	strip_bin := hooks.which_fn('strip') or { return raw_size }
	os.cp(binary, tmp_copy) or { return raw_size }
	res := hooks.run_fn([strip_bin, '--strip-all', tmp_copy], CmdOpts{
		timeout_ms: 60_000
	})
	if res.exit_code == 0 && os.is_file(tmp_copy) {
		return i64(os.file_size(tmp_copy))
	}
	return raw_size
}

fn measure_dez_gui_tree(binary string, env map[string]string, rss_runs int, settle_ms int, label string, hooks DezHooks) SettledGuiTreeReport {
	gui_home := os.join_path(os.temp_dir(), 'dez-gui-${label}-${os.getpid()}-${time.ticks()}')
	os.mkdir_all(os.join_path(gui_home, '.config')) or {}
	os.mkdir_all(os.join_path(gui_home, '.cache')) or {}
	defer {
		os.rmdir_all(gui_home) or {}
	}
	mut gui_env := env.clone()
	gui_env['HOME'] = gui_home
	gui_env['XDG_CONFIG_HOME'] = os.join_path(gui_home, '.config')
	gui_env['XDG_CACHE_HOME'] = os.join_path(gui_home, '.cache')
	return hooks.gui_fn(binary, [], rss_runs, settle_ms, 3, 100, gui_env, true)
}

fn prep_dez_frontend_and_sidecars(repo_dir string, env map[string]string, hooks DezHooks) ?string {
	if hooks.which_fn('node') == none || hooks.which_fn('npm') == none {
		return 'missing toolchain(s): node/npm'
	}
	fetch_script := os.join_path(repo_dir, 'scripts', 'fetch-programs.js')
	if os.is_file(fetch_script) {
		fetch_res := hooks.run_fn(['node', fetch_script, '--target', 'x86_64-unknown-linux-gnu'],
			CmdOpts{
				cwd:        repo_dir
				env:        env
				use_env:    true
				timeout_ms: 600_000
			})
		if fetch_res.exit_code != 0 {
			return 'fetch-programs.js failed: ${format_cmd_error(fetch_res, 800)}'
		}
	}
	npm_res := hooks.run_fn(['npm', 'ci', '--min-release-age=0'], CmdOpts{
		cwd:        repo_dir
		env:        env
		use_env:    true
		timeout_ms: 600_000
	})
	if npm_res.exit_code != 0 {
		return 'npm ci failed: ${format_cmd_error(npm_res, 800)}'
	}
	return none
}

fn build_ok_dez_entry(target_id string, name string, framework string, ref ?string, commit ?string, clean_build_s f64, incremental_rebuild_s f64, debug_build_s f64, raw_bin_size i64, stripped_bin_size i64, bundle_format ?string, bundle_size ?i64, bundle_skip_reason ?string, clean_disk map[string]json2.Any, combined_disk map[string]json2.Any, mem SettledGuiTreeReport, wd DezWebDriverResult) map[string]json2.Any {
	opt_str := fn (v ?string) json2.Any {
		if s := v {
			return json2.Any(s)
		}
		return json2.null
	}
	opt_i64 := fn (v ?i64) json2.Any {
		if x := v {
			return json2.Any(x)
		}
		return json2.null
	}
	opt_int := fn (v ?int) json2.Any {
		if x := v {
			return json2.Any(x)
		}
		return json2.null
	}
	opt_f64 := fn (v ?f64) json2.Any {
		if x := v {
			return json2.Any(x)
		}
		return json2.null
	}
	e2e := wd.e2e_ipc_details
	mut out := map[string]json2.Any{}
	out['id'] = json2.Any(target_id)
	out['name'] = json2.Any(name)
	out['framework'] = json2.Any(framework)
	out['ref'] = opt_str(ref)
	out['commit'] = opt_str(commit)
	out['status'] = json2.Any(if mem.status == 'ok' { 'ok' } else { mem.status })
	out['skip_reason'] = if mem.status == 'ok' { json2.null } else { opt_str(mem.reason) }
	out['clean_build_s'] = json2.Any(clean_build_s)
	out['incremental_rebuild_s'] = json2.Any(incremental_rebuild_s)
	out['debug_build_s'] = json2.Any(debug_build_s)
	out['raw_binary_size_bytes'] = json2.Any(raw_bin_size)
	out['binary_size_bytes'] = json2.Any(stripped_bin_size)
	out['bundle_format'] = opt_str(bundle_format)
	out['bundle_size_bytes'] = opt_i64(bundle_size)
	out['bundle_skip_reason'] = opt_str(bundle_skip_reason)
	out['clean_release_dev_workspace_bytes'] = clean_disk['total_bytes'] or { json2.null }
	out['clean_release_breakdown'] = clean_disk['breakdown'] or { json2.null }
	out['dev_and_release_workspace_bytes'] = combined_disk['total_bytes'] or { json2.null }
	out['dev_and_release_breakdown'] = combined_disk['breakdown'] or { json2.null }
	out['startup_to_visible_ms'] = opt_f64(wd.startup_to_visible_ms)
	out['live_webview_tree_pss_kib'] = opt_int(mem.live_webview_tree_pss_kib)
	out['live_webview_tree_rss_kib'] = opt_int(mem.live_webview_tree_rss_kib)
	out['process_count'] = opt_int(mem.process_count)
	if pdec := json2.decode[json2.Any](json2.encode(mem.processes)) {
		out['processes'] = pdec
	}
	if mdec := json2.decode[json2.Any](json2.encode(mem)) {
		out['process_tree_details'] = mdec
	}
	out['e2e_ipc_rtt_p50_us'] = e2e['p50_us'] or { json2.null }
	out['e2e_ipc_rtt_p95_us'] = e2e['p95_us'] or { json2.null }
	out['e2e_ipc_ops_per_sec'] = e2e['ops_per_sec'] or { json2.null }
	out['e2e_ipc_details'] = json2.Any(e2e)
	return out
}

// bench_dez_tauri benchmarks Dez on Tauri v2 baseline (build, disk, GUI memory, WebDriver IPC).
pub fn bench_dez_tauri(tauri_dir ?string, tmp_dir string, env map[string]string, rss_runs int, settle_ms int, ipc_warmup int, ipc_iters int, skip_bundle bool, hooks DezHooks) !map[string]json2.Any {
	target_id := 'dez-tauri'
	name := 'Dez (Tauri v2 baseline)'
	tdir := tauri_dir or { '' }
	ref := if tdir != '' { git_describe(tdir) } else { none }
	commit := if tdir != '' { git_short_rev(tdir) } else { none }

	if tdir == '' || !os.is_file(os.join_path(tdir, 'src-tauri', 'Cargo.toml')) {
		return skipped_dez_entry(target_id, name, 'tauri', ref, commit, 'Dez Tauri checkout not found (set --tauri-dir or DEZ_TAURI_DIR)')
	}
	if hooks.which_fn('cargo') == none || hooks.which_fn('rustc') == none {
		return skipped_dez_entry(target_id, name, 'tauri', ref, commit, 'missing toolchain(s): cargo/rustc')
	}
	if prep_err := prep_dez_frontend_and_sidecars(tdir, env, hooks) {
		return skipped_dez_entry(target_id, name, 'tauri', ref, commit, prep_err)
	}

	src_tauri := os.join_path(tdir, 'src-tauri')
	fetch_res := hooks.run_fn(['cargo', 'fetch'], CmdOpts{
		cwd:        src_tauri
		env:        env
		use_env:    true
		timeout_ms: 600_000
	})
	if fetch_res.exit_code != 0 {
		return skipped_dez_entry(target_id, name, 'tauri', ref, commit, 'cargo fetch failed: ${format_cmd_error(fetch_res, 800)}')
	}
	_ = hooks.run_fn(['cargo', 'clean'], CmdOpts{
		cwd:        src_tauri
		env:        env
		use_env:    true
		timeout_ms: 180_000
	})
	if os.exists(os.join_path(tdir, 'dist')) {
		os.rmdir_all(os.join_path(tdir, 'dist')) or {}
	}

	clean_s, rel_res := hooks.timed_fn(['npx', 'tauri', 'build', '--no-bundle'], CmdOpts{
		cwd:        tdir
		env:        env
		use_env:    true
		timeout_ms: 1_800_000
	})
	release_bin := os.join_path(src_tauri, 'target', 'release', 'dez')
	if rel_res.exit_code != 0 || !os.is_file(release_bin) {
		return skipped_dez_entry(target_id, name, 'tauri', ref, commit, 'npx tauri build --no-bundle failed: ${format_cmd_error(rel_res, 800)}')
	}
	clean_build_s := round_n(clean_s, 3)

	clean_disk := measure_dez_disk_usage(tdir, 'tauri', [])!
	raw_bin_size := i64(os.file_size(release_bin))
	stripped_bin_size := stripped_copy_size(release_bin, os.join_path(tmp_dir, 'dez-tauri-stripped'),
		hooks)

	main_rs := os.join_path(src_tauri, 'src', 'main.rs')
	orig_main_rs := begin_touched_comment(main_rs, '// bench incremental rebuild touch')!
	inc_s, inc_res := hooks.timed_fn(['npx', 'tauri', 'build', '--no-bundle'], CmdOpts{
		cwd:        tdir
		env:        env
		use_env:    true
		timeout_ms: 900_000
	})
	restore_touched_file(main_rs, orig_main_rs)
	if inc_res.exit_code != 0 {
		return error('dez tauri incremental rebuild failed: ${format_cmd_error(inc_res, 800)}')
	}
	incremental_rebuild_s := round_n(inc_s, 3)

	dbg_s, dbg_res := hooks.timed_fn(['npx', 'tauri', 'build', '--debug', '--no-bundle'],
		CmdOpts{
			cwd:        tdir
			env:        env
			use_env:    true
			timeout_ms: 1_800_000
		})
	if dbg_res.exit_code != 0 {
		return error('dez tauri debug build failed: ${format_cmd_error(dbg_res, 800)}')
	}
	debug_build_s := round_n(dbg_s, 3)

	combined_disk := measure_dez_disk_usage(tdir, 'tauri', [])!
	mem := measure_dez_gui_tree(release_bin, env, rss_runs, settle_ms, 'tauri', hooks)
	wd := if wfn := hooks.wd_fn {
		wfn('tauri', release_bin, tdir, env, ipc_warmup, ipc_iters, 60.0, hooks)
	} else {
		measure_dez_webdriver_ipc_and_startup('tauri', release_bin, tdir, env, ipc_warmup,
			ipc_iters, 60.0, hooks)
	}

	mut bundle_size := ?i64(none)
	mut bundle_format := ?string(none)
	mut bundle_skip_reason := ?string(none)
	if !skip_bundle {
		bun_res := hooks.run_fn(['npx', 'tauri', 'build', '--bundles', 'deb'], CmdOpts{
			cwd:        tdir
			env:        env
			use_env:    true
			timeout_ms: 900_000
		})
		deb := find_deb_file(os.join_path(src_tauri, 'target', 'release', 'bundle', 'deb'))
		if bun_res.exit_code == 0 && deb != none {
			bundle_format = 'deb'
			bundle_size = i64(os.file_size(deb))
		} else {
			err_s := format_cmd_error(bun_res, 300)
			bundle_skip_reason = if err_s != '' { err_s } else { 'tauri deb bundle not produced' }
		}
	}

	return build_ok_dez_entry(target_id, name, 'tauri', ref, commit, clean_build_s,
		incremental_rebuild_s, debug_build_s, raw_bin_size, stripped_bin_size, bundle_format,
		bundle_size, bundle_skip_reason, clean_disk, combined_disk, mem, wd)
}

// bench_dez_vulpi benchmarks Dez on Vulpi (build, disk, GUI memory, WebDriver IPC).
pub fn bench_dez_vulpi(vulpi_dez_dir ?string, vulpi_dir ?string, tmp_dir string, env map[string]string, rss_runs int, settle_ms int, ipc_warmup int, ipc_iters int, skip_bundle bool, hooks DezHooks) !map[string]json2.Any {
	target_id := 'dez-vulpi'
	name := 'Dez (Vulpi)'
	vzdir := vulpi_dez_dir or { '' }
	vdir := vulpi_dir or { '' }
	ref := if vzdir != '' { git_describe(vzdir) } else { none }
	commit := if vzdir != '' { git_short_rev(vzdir) } else { none }

	if vzdir == '' || !os.is_file(os.join_path(vzdir, 'src-vulpi', 'main.v')) {
		return skipped_dez_entry(target_id, name, 'vulpi', ref, commit, 'Dez Vulpi checkout not found (set --vulpi-dez-dir or DEZ_VULPI_DIR)')
	}
	if hooks.which_fn('v') == none {
		return skipped_dez_entry(target_id, name, 'vulpi', ref, commit, 'missing toolchain: v')
	}
	if vdir == '' {
		return skipped_dez_entry(target_id, name, 'vulpi', ref, commit, 'vulpi checkout not found (set --vulpi-dir or VULPI_DIR)')
	}
	if prep_err := prep_dez_frontend_and_sidecars(vzdir, env, hooks) {
		return skipped_dez_entry(target_id, name, 'vulpi', ref, commit, prep_err)
	}

	vmodules_dir := os.join_path(tmp_dir, 'dez-vmodules')
	os.mkdir_all(vmodules_dir)!
	v_link := os.join_path(vmodules_dir, 'vulpi')
	if os.is_link(v_link) || os.exists(v_link) {
		os.rm(v_link) or {}
	}
	os.symlink(vdir, v_link)!

	vtmp_dir := os.join_path(tmp_dir, 'dez-vtmp')
	vcache_dir := os.join_path(tmp_dir, 'dez-vcache')
	os.mkdir_all(vtmp_dir)!
	os.mkdir_all(vcache_dir)!

	for stale in ['target', 'dist', '.vulpi'] {
		sp := os.join_path(vzdir, stale)
		if os.exists(sp) {
			os.rmdir_all(sp) or {}
		}
	}

	mut build_env := env.clone()
	build_env['VMODULES'] = vmodules_dir
	build_env['VTMP'] = vtmp_dir
	build_env['VCACHE'] = vcache_dir

	clean_s, rel_res := hooks.timed_fn(['npx', 'vulpi', 'build', '--profile', 'release'],
		CmdOpts{
			cwd:        vzdir
			env:        build_env
			use_env:    true
			timeout_ms: 900_000
		})
	release_bin := os.join_path(vzdir, 'target', 'release', 'dez')
	if rel_res.exit_code != 0 || !os.is_file(release_bin) {
		return skipped_dez_entry(target_id, name, 'vulpi', ref, commit, 'npx vulpi build --profile release failed: ${format_cmd_error(rel_res, 800)}')
	}
	clean_build_s := round_n(clean_s, 3)

	clean_disk := measure_dez_disk_usage(vzdir, 'vulpi', [vtmp_dir, vcache_dir])!
	bin_size := i64(os.file_size(release_bin))

	main_v := os.join_path(vzdir, 'src-vulpi', 'main.v')
	orig_main_v := begin_touched_comment(main_v, '// bench incremental rebuild touch')!
	inc_s, inc_res := hooks.timed_fn(['npx', 'vulpi', 'build', '--profile', 'release'],
		CmdOpts{
			cwd:        vzdir
			env:        build_env
			use_env:    true
			timeout_ms: 900_000
		})
	restore_touched_file(main_v, orig_main_v)
	if inc_res.exit_code != 0 {
		return error('dez vulpi incremental rebuild failed: ${format_cmd_error(inc_res, 800)}')
	}
	incremental_rebuild_s := round_n(inc_s, 3)

	dbg_s, dbg_res := hooks.timed_fn(['npx', 'vulpi', 'build', '--profile', 'dev'], CmdOpts{
		cwd:        vzdir
		env:        build_env
		use_env:    true
		timeout_ms: 900_000
	})
	if dbg_res.exit_code != 0 {
		return error('dez vulpi dev build failed: ${format_cmd_error(dbg_res, 800)}')
	}
	debug_build_s := round_n(dbg_s, 3)

	combined_disk := measure_dez_disk_usage(vzdir, 'vulpi', [vtmp_dir, vcache_dir])!
	mem := measure_dez_gui_tree(release_bin, env, rss_runs, settle_ms, 'vulpi', hooks)
	wd := if wfn := hooks.wd_fn {
		wfn('vulpi', release_bin, vzdir, env, ipc_warmup, ipc_iters, 60.0, hooks)
	} else {
		measure_dez_webdriver_ipc_and_startup('vulpi', release_bin, vzdir, env, ipc_warmup,
			ipc_iters, 60.0, hooks)
	}

	mut bundle_size := ?i64(none)
	mut bundle_format := ?string(none)
	mut bundle_skip_reason := ?string(none)
	if !skip_bundle {
		bun_res := hooks.run_fn(['npx', 'vulpi', 'bundle', '--format', 'deb'], CmdOpts{
			cwd:        vzdir
			env:        build_env
			use_env:    true
			timeout_ms: 900_000
		})
		deb := find_deb_file(os.join_path(vzdir, 'target', 'package'))
		if bun_res.exit_code == 0 && deb != none {
			bundle_format = 'deb'
			bundle_size = i64(os.file_size(deb))
		} else {
			err_s := format_cmd_error(bun_res, 300)
			bundle_skip_reason = if err_s != '' { err_s } else { 'vulpi deb bundle not produced' }
		}
	}

	return build_ok_dez_entry(target_id, name, 'vulpi', ref, commit, clean_build_s,
		incremental_rebuild_s, debug_build_s, bin_size, bin_size, bundle_format, bundle_size,
		bundle_skip_reason, clean_disk, combined_disk, mem, wd)
}

pub struct DezConfig {
pub:
	tauri_dir     string
	vulpi_dez_dir string
	vulpi_dir     string
	rss_runs      int = 3
	settle_ms     int = 3000
	ipc_warmup    int = 20
	ipc_iters     int = 200
	skip_bundle   bool
	hooks         DezHooks
}

// run_dez_comparison runs sequential same-host Dez comparison (Tauri baseline vs Vulpi).
pub fn run_dez_comparison(cfg DezConfig) !map[string]json2.Any {
	resolved_tauri := resolve_dez_dir(cfg.tauri_dir, 'DEZ_TAURI_DIR')
	resolved_vulpi_dez := resolve_dez_dir(cfg.vulpi_dez_dir, 'DEZ_VULPI_DIR')
	resolved_vulpi := resolve_vulpi_dir(cfg.vulpi_dir)

	env_info := collect_environment([], {
		'gui_rss_runs':   cfg.rss_runs
		'gui_settle_ms':  cfg.settle_ms
		'ipc_warmup':     cfg.ipc_warmup
		'ipc_iterations': cfg.ipc_iters
	})
	mut env_map := map[string]json2.Any{}
	if edec := json2.decode[json2.Any](json2.encode(env_info)) {
		env_map = edec.as_map()
	}

	opt_any := fn (v ?string) json2.Any {
		if s := v {
			return json2.Any(s)
		}
		return json2.null
	}
	tdir_str := resolved_tauri or { '' }
	vzdir_str := resolved_vulpi_dez or { '' }
	vdir_str := resolved_vulpi or { '' }
	env_map['versions'] = json2.Any({
		'v':                opt_any(probe_cmd_version(['v', 'version']))
		'vulpi':            opt_any(if vdir_str != '' { git_describe(vdir_str) } else { none })
		'vulpi_commit':     opt_any(if vdir_str != '' { git_short_rev(vdir_str) } else { none })
		'dez_tauri_ref':    opt_any(if tdir_str != '' { git_describe(tdir_str) } else { none })
		'dez_tauri_commit': opt_any(if tdir_str != '' { git_short_rev(tdir_str) } else { none })
		'dez_vulpi_ref':    opt_any(if vzdir_str != '' { git_describe(vzdir_str) } else { none })
		'dez_vulpi_commit': opt_any(if vzdir_str != '' { git_short_rev(vzdir_str) } else { none })
		'rustc':            opt_any(probe_cmd_version(['rustc', '--version']))
		'cargo':            opt_any(probe_cmd_version(['cargo', '--version']))
		'node':             opt_any(probe_cmd_version(['node', '--version']))
		'npm':              opt_any(probe_cmd_version(['npm', '--version']))
		'tauri_driver':     opt_any(probe_cmd_version(['tauri-driver', '--version']))
		'webkit_webdriver': opt_any(probe_cmd_version(['WebKitWebDriver', '--version']))
	})
	if gha := collect_github_actions_metadata(os.environ()) {
		if gdec := json2.decode[json2.Any](json2.encode(gha)) {
			env_map['github_actions'] = gdec
		}
	} else {
		env_map['github_actions'] = json2.null
	}

	mut targets := []json2.Any{}
	tmp_dir := os.join_path(os.temp_dir(), 'vulpi-dez-${os.getpid()}-${time.ticks()}')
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
	targets << json2.Any(bench_dez_tauri(resolved_tauri, tmp_dir, disp_env, cfg.rss_runs,
		cfg.settle_ms, cfg.ipc_warmup, cfg.ipc_iters, cfg.skip_bundle, cfg.hooks)!)
	targets << json2.Any(bench_dez_vulpi(resolved_vulpi_dez, resolved_vulpi, tmp_dir,
		disp_env, cfg.rss_runs, cfg.settle_ms, cfg.ipc_warmup, cfg.ipc_iters, cfg.skip_bundle,
		cfg.hooks)!)

	return {
		'schema_version':    json2.Any(schema_version)
		'generated_at':      json2.Any(env_info.timestamp_utc)
		'environment':       json2.Any(env_map)
		'targets':           json2.Any(targets)
		'methodology_notes': json2.Any([
			json2.Any('Both Dez targets (`baseline-tauri-v0.61.0` `src-tauri/` vs `main` `src-vulpi/`) were built and measured sequentially on the exact same host.'),
			json2.Any('Clean release build times exclude prior `npm ci`, `fetch-programs.js`, and `cargo fetch` network downloads; CI builds V in production mode (`v -prod self`) before timing `npx vulpi build --profile release`, and incremental rebuilds touch a single comment line in `src-tauri/src/main.rs` or `src-vulpi/main.v`.'),
			json2.Any('Clean-release workspace disk usage (`clean_release_dev_workspace_bytes`) is measured immediately after the release build (`npx tauri build --no-bundle` vs `npx vulpi build --profile release`); combined dev+release disk usage (`dev_and_release_workspace_bytes`) is measured after also running the debug/dev build (`npx tauri build --debug --no-bundle` vs `npx vulpi build --profile dev`).'),
			json2.Any('All disk breakdowns exclude `.git` and symlinks and report shared bundled sidecars/fonts/libs separately from `rust_target_bytes` (`src-tauri/target/`) and `vulpi_build_bytes` (`target/` + isolated `VTMP`/`VCACHE`).'),
			json2.Any('Live GUI memory uses `/proc/<pid>/smaps_rollup` PSS/RSS across the full descendant process tree after settling 3 seconds under Xvfb with isolated temp `HOME`.'),
			json2.Any('Dez WebDriver startup (`startup_to_visible_ms`) and E2E IPC RTT (`get_app_dir`, 20 warmup + 200 timed calls) use `tauri-driver` + `WebKitWebDriver` on Tauri and `WebKitWebDriver` + `VULPI_WEBVIEW_AUTOMATION=1` on Vulpi; unavailable or incompatible drivers are marked `skipped`.'),
		])
	}
}

// render_dez_comparison_markdown renders Markdown comparison tables from results/dez_comparison.json.
pub fn render_dez_comparison_markdown(report map[string]json2.Any) string {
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
		'# Dez Real-App Comparison (`Vulpi` vs `Tauri v2`)',
		'',
		'- **Schema version:** `${(report['schema_version'] or { json2.Any(schema_version) }).str()}`',
		'- **Generated (UTC):** `${(report['generated_at'] or { json2.Any('unknown') }).str()}`',
		'- **OS / Kernel:** `${(env['os'] or { json2.Any('') }).str()} ${(env['os_release'] or { json2.Any('') }).str()}` (`${(env['arch'] or { json2.Any('') }).str()}`)',
		'- **CPU / RAM:** `${cpu_model}` (${(env['cpu_count'] or { json2.Any(0) }).int()} cores) · `${ram_mib} MiB`',
	]
	if ru := gha['run_url'] {
		if ru !is json2.Null && ru.str() != '' {
			lines << '- **GitHub Actions Run:** ${ru.str()}'
		}
	}
	lines << '- **Revisions:** Tauri baseline `${opt_any_str(vers, 'dez_tauri_ref')}` (`${opt_any_str(vers, 'dez_tauri_commit')}`) · Vulpi `main` `${opt_any_str(vers, 'dez_vulpi_ref')}` (`${opt_any_str(vers, 'dez_vulpi_commit')}`) · Vulpi `${opt_any_str(vers, 'vulpi')}`'
	lines << ''
	lines << '| Target | Status | Clean Release (s) | Incr Rebuild (s) | Stripped Binary | `.deb` Bundle | Clean Release Workspace | Dev+Release Workspace | Live Tree PSS (3s) | Procs | Startup Visible (ms) | E2E IPC p50 / p95 (µs) | E2E IPC ops/s |'
	lines << '|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|'

	targets := if t := report['targets'] { t.as_array() } else { []json2.Any{} }
	mut skips := []map[string]json2.Any{}
	for t_any in targets {
		t := t_any.as_map()
		t_status := (t['status'] or { json2.Any('') }).str()
		e2e := if ev := t['e2e_ipc_details'] {
			if ev is json2.Null { map[string]json2.Any{} } else { ev.as_map() }
		} else {
			map[string]json2.Any{}
		}
		e2e_status := (e2e['status'] or { json2.Any('') }).str()
		if t_status != 'ok' || (e2e_status != '' && e2e_status != 'ok') {
			skips << t
		}

		clean_s := if cs := opt_any_f64(t, 'clean_build_s') {
			fmt_fixed(cs, 2)
		} else {
			'n/a'
		}
		inc_s := if ins := opt_any_f64(t, 'incremental_rebuild_s') {
			fmt_fixed(ins, 2)
		} else {
			'n/a'
		}
		startup_s := if ss := opt_any_f64(t, 'startup_to_visible_ms') {
			fmt_fixed(ss, 1)
		} else {
			'n/a'
		}
		p50 := opt_any_f64(t, 'e2e_ipc_rtt_p50_us')
		p95 := opt_any_f64(t, 'e2e_ipc_rtt_p95_us')
		ipc_str := if p50 != none && p95 != none {
			'${fmt_fixed(p50, 1)} / ${fmt_fixed(p95, 1)}'
		} else {
			'n/a'
		}
		ops_str := if ops := opt_any_f64(t, 'e2e_ipc_ops_per_sec') {
			fmt_comma_f64(ops, 1)
		} else {
			'n/a'
		}
		procs := if pc := opt_any_int(t, 'process_count') { '${pc}' } else { 'n/a' }

		lines << '| `${(t['name'] or { json2.Any('') }).str()}` | `${t_status}` | ${clean_s} | ${inc_s} | ${fmt_gib_or_mib(opt_any_i64(t, 'binary_size_bytes'))} | ${fmt_gib_or_mib(opt_any_i64(t, 'bundle_size_bytes'))} | ${fmt_gib_or_mib(opt_any_i64(t, 'clean_release_dev_workspace_bytes'))} | ${fmt_gib_or_mib(opt_any_i64(t, 'dev_and_release_workspace_bytes'))} | ${fmt_kib_as_mib(opt_any_int(t, 'live_webview_tree_pss_kib'))} | ${procs} | ${startup_s} | ${ipc_str} | ${ops_str} |'
	}

	lines << ''
	lines << '## Dez Disk Usage Breakdown (Clean Release vs Combined Dev+Release)'
	lines << ''
	lines << '| Target | Mode | Total Workspace | Backend Target / Build Cache | `node_modules` | Shared Sidecars & Fonts | Sources & `dist/` |'
	lines << '|---|---|---:|---:|---:|---:|---:|'
	for t_any in targets {
		t := t_any.as_map()
		tname := (t['name'] or { json2.Any('') }).str()
		for pair in [
			['Clean Release', 'clean_release_dev_workspace_bytes', 'clean_release_breakdown'],
			['Dev + Release', 'dev_and_release_workspace_bytes', 'dev_and_release_breakdown'],
		] {
			mode_label := pair[0]
			total_k := pair[1]
			bd_k := pair[2]
			bd := if b := t[bd_k] {
				if b is json2.Null { map[string]json2.Any{} } else { b.as_map() }
			} else {
				map[string]json2.Any{}
			}
			mut build_bytes := opt_any_i64(bd, 'rust_target_bytes')
			if build_bytes == none {
				build_bytes = opt_any_i64(bd, 'vulpi_build_bytes')
			}
			lines << '| `${tname}` | ${mode_label} | ${fmt_gib_or_mib(opt_any_i64(t, total_k))} | ${fmt_gib_or_mib(build_bytes)} | ${fmt_gib_or_mib(opt_any_i64(bd, 'node_modules_bytes'))} | ${fmt_gib_or_mib(opt_any_i64(bd, 'bundled_sidecars_and_resources_bytes'))} | ${fmt_gib_or_mib(opt_any_i64(bd, 'sources_and_dist_bytes'))} |'
		}
	}

	if skips.len > 0 {
		lines << ''
		lines << '## Skipped / Notes'
		lines << ''
		for t in skips {
			tid := (t['id'] or { json2.Any('') }).str()
			ts := (t['status'] or { json2.Any('') }).str()
			if ts != 'ok' {
				lines << '- **`${tid}` (`${ts}`):** ${(t['skip_reason'] or { json2.null }).str()}'
			}
			e2e := if ev := t['e2e_ipc_details'] {
				if ev is json2.Null { map[string]json2.Any{} } else { ev.as_map() }
			} else {
				map[string]json2.Any{}
			}
			es := (e2e['status'] or { json2.Any('') }).str()
			if es != '' && es != 'ok' {
				lines << '- **`${tid}` E2E IPC (`${es}`):** ${(e2e['skip_reason'] or { json2.null }).str()}'
			}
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
