module benchlib

import os
import strings
import time
import x.json2

pub const competitor_framework_order = ['vulpi-minimal', 'electron', 'tauri', 'wails', 'neutralinojs']

pub struct AppSpec {
pub:
	id                    string
	name                  string
	framework             string
	category              string
	core_language         string
	webview_engine        string
	requires_display      bool
	toolchains            []string
	build_command         []string
	binary_relpath        string
	entry                 string
	vulpi_example_relpath string
	app_dir               string
}

pub struct CompetitorProbeResult {
pub:
	ready              bool
	skip_reason        ?string @[json_null]
	toolchains_present map[string]string
	toolchains_missing []string
	display_available  bool
	use_xvfb           bool
	vulpi_dir          ?string @[json_null]
}

// load_app_specs loads `apps/*/app.json` specs in deterministic framework order.
pub fn load_app_specs(apps_dir string) []AppSpec {
	if !os.is_dir(apps_dir) {
		return []
	}
	mut entries := os.ls(apps_dir) or { return [] }
	entries.sort()
	mut specs := map[string]AppSpec{}
	for child_name in entries {
		child := os.join_path(apps_dir, child_name)
		manifest := os.join_path(child, 'app.json')
		if !os.is_dir(child) || !os.is_file(manifest) {
			continue
		}
		txt := os.read_file(manifest) or { continue }
		raw := json2.decode[json2.Any](txt) or { continue }
		m := raw.as_map()
		id := (m['id'] or { json2.Any('') }).str()
		if id == '' {
			continue
		}
		mut toolchains := []string{}
		if t_any := m['toolchains'] {
			for item in t_any.as_array() {
				toolchains << item.str()
			}
		}
		mut build_cmd := []string{}
		if b_any := m['build_command'] {
			for item in b_any.as_array() {
				build_cmd << item.str()
			}
		}
		specs[id] = AppSpec{
			id:                    id
			name:                  (m['name'] or { json2.Any('') }).str()
			framework:             (m['framework'] or { json2.Any('') }).str()
			category:              (m['category'] or { json2.Any('') }).str()
			core_language:         (m['core_language'] or { json2.Any('') }).str()
			webview_engine:        (m['webview_engine'] or { json2.Any('') }).str()
			requires_display:      if rd := m['requires_display'] { rd.bool() } else { false }
			toolchains:            toolchains
			build_command:         build_cmd
			binary_relpath:        (m['binary_relpath'] or { json2.Any('') }).str()
			entry:                 (m['entry'] or { json2.Any('') }).str()
			vulpi_example_relpath: (m['vulpi_example_relpath'] or { json2.Any('') }).str()
			app_dir:               child
		}
	}

	mut ordered := []AppSpec{}
	for fid in competitor_framework_order {
		if spec := specs[fid] {
			ordered << spec
			specs.delete(fid)
		}
	}
	mut rem_keys := specs.keys()
	rem_keys.sort()
	for fid in rem_keys {
		ordered << specs[fid]
	}
	return ordered
}

fn which_competitor_exe(name string, app_dir string) ?string {
	if name == 'electron' {
		bin_name := $if windows { 'electron.cmd' } $else { 'electron' }
		local_bin := os.join_path(app_dir, 'node_modules', '.bin', bin_name)
		if os.exists(local_bin) {
			return local_bin
		}
	}
	return which_exe(name)
}

pub struct CompetitorProbeOpts {
pub:
	vulpi_dir    string
	which_fn     ?WhichFn
	display_info ?DisplayInfo
}

// probe_framework probes toolchain, dependency, and display readiness for one framework spec.
pub fn probe_framework(spec AppSpec, opts CompetitorProbeOpts) CompetitorProbeResult {
	disp := opts.display_info or { detect_display(os.environ()) }
	mut present := map[string]string{}
	mut missing := []string{}
	for tool in spec.toolchains {
		found := if wfn := opts.which_fn {
			wfn(tool)
		} else {
			which_competitor_exe(tool, spec.app_dir)
		}
		if f := found {
			present[tool] = f
		} else {
			missing << tool
		}
	}

	mut reasons := []string{}
	if missing.len > 0 {
		reasons << 'missing toolchain(s): ${missing.join(', ')}'
	}

	mut resolved_vulpi := ?string(none)
	if spec.id == 'vulpi-minimal' {
		resolved_vulpi = resolve_vulpi_dir(opts.vulpi_dir)
		if resolved_vulpi == none {
			reasons << 'vulpi checkout not found (set VULPI_DIR or clone ../vulpi)'
		}
	}

	mut use_xvfb := false
	if spec.requires_display && !disp.available {
		if disp.xvfb_run_available {
			use_xvfb = true
		} else {
			r := disp.reason or { 'no DISPLAY/WAYLAND_DISPLAY/xvfb-run' }
			reasons << 'display unavailable (${r})'
		}
	}

	if spec.id == 'electron' && 'electron' in missing {
		if 'node' in present && 'npm' in present {
			reasons << 'apps/electron/node_modules electron binary not installed'
		}
	}

	return CompetitorProbeResult{
		ready:              reasons.len == 0
		skip_reason:        if reasons.len > 0 { ?string(reasons.join('; ')) } else { none }
		toolchains_present: present
		toolchains_missing: missing
		display_available:  disp.available || use_xvfb
		use_xvfb:           use_xvfb
		vulpi_dir:          resolved_vulpi
	}
}

fn compile_vulpi_minimal(vulpi_dir string, out_bin string) ![]string {
	v_cc := $if macos { 'clang' } $else { 'gcc' }
	mut flags := ['-no-parallel', '-cc', v_cc, '-prod']
	$if linux {
		flags << '-cflags'
		flags << '-fno-lto'
	}
	mut cmd := ['v', '-path', '${os.dir(vulpi_dir)}|@vlib|@vmodules']
	cmd << flags
	cmd << '-o'
	cmd << out_bin
	cmd << os.join_path(vulpi_dir, 'examples', 'minimal')
	res := run_cmd(cmd, timeout_ms: 180_000)
	if res.exit_code != 0 {
		err_msg := if res.stderr.trim_space() != '' {
			res.stderr.trim_space()
		} else {
			res.stdout.trim_space()
		}
		return error('v build failed (exit ${res.exit_code}): ${err_msg}')
	}
	return flags
}

struct PreparedBinary {
	exe         ?string
	extra_args  []string
	build_flags []string
	skip_reason ?string
}

fn prepare_competitor_binary(spec AppSpec, probe CompetitorProbeResult, build bool, tmp_dir string) PreparedBinary {
	if spec.id == 'vulpi-minimal' {
		vdir := probe.vulpi_dir or {
			return PreparedBinary{
				skip_reason: 'vulpi checkout not found'
			}
		}
		bin_name := $if windows { 'vulpi-minimal.exe' } $else { 'vulpi-minimal' }
		out_bin := os.join_path(tmp_dir, bin_name)
		if !build && !os.exists(out_bin) {
			return PreparedBinary{
				skip_reason: 'dry-run / build disabled (--build required to compile vulpi-minimal)'
			}
		}
		flags := compile_vulpi_minimal(vdir, out_bin) or {
			return PreparedBinary{
				skip_reason: err.msg()
			}
		}
		return PreparedBinary{
			exe:         out_bin
			build_flags: flags
		}
	}

	if spec.id == 'electron' {
		electron_bin := probe.toolchains_present['electron'] or {
			return PreparedBinary{
				skip_reason: 'electron binary unavailable'
			}
		}
		if probe.use_xvfb {
			xvfb := which_exe('xvfb-run') or {
				return PreparedBinary{
					skip_reason: 'xvfb-run missing'
				}
			}
			return PreparedBinary{
				exe:         xvfb
				extra_args:  ['-a', electron_bin, spec.app_dir]
				build_flags: ['electron-unpacked']
			}
		}
		return PreparedBinary{
			exe:         electron_bin
			extra_args:  [spec.app_dir]
			build_flags: ['electron-unpacked']
		}
	}

	target_bin := if spec.binary_relpath != '' {
		os.join_path(spec.app_dir, spec.binary_relpath)
	} else {
		''
	}
	if build && spec.build_command.len > 0 {
		res := run_cmd(spec.build_command, cwd: spec.app_dir, timeout_ms: 600_000)
		if res.exit_code != 0 {
			err_tail := format_cmd_error(res, 240)
			return PreparedBinary{
				skip_reason: 'build failed (${spec.build_command.join(' ')}): ${err_tail}'
			}
		}
	}
	if target_bin == '' || !os.exists(target_bin) {
		return PreparedBinary{
			skip_reason: 'compiled binary not present at ${target_bin} (run with --build)'
		}
	}
	if probe.use_xvfb {
		xvfb := which_exe('xvfb-run') or {
			return PreparedBinary{
				skip_reason: 'xvfb-run missing'
			}
		}
		return PreparedBinary{
			exe:         xvfb
			extra_args:  ['-a', target_bin]
			build_flags: spec.build_command
		}
	}
	return PreparedBinary{
		exe:         target_bin
		build_flags: spec.build_command
	}
}

pub struct CompetitorsConfig {
pub:
	frameworks []string
	probe_only bool
	build      bool
	runs       int = 5
	cold_runs  int = 1
	warmup     int = 1
	rss_runs   int = 3
	vulpi_dir  string
	apps_dir   string = os.join_path(repo_root, 'apps')
}

// run_competitors probes and benchmarks all selected framework specs on the current host.
pub fn run_competitors(cfg CompetitorsConfig) map[string]json2.Any {
	mut specs := load_app_specs(cfg.apps_dir)
	if cfg.frameworks.len > 0 {
		specs = specs.filter(it.id in cfg.frameworks)
	}
	environment := collect_environment([], {
		'cold_runs':   cfg.cold_runs
		'warmup_runs': cfg.warmup
		'warm_runs':   cfg.runs
		'rss_runs':    cfg.rss_runs
	})
	mut entries := []json2.Any{}
	tmp_dir := os.join_path(os.temp_dir(), 'vulpi-bench-${os.getpid()}-${time.ticks()}')
	os.mkdir_all(tmp_dir) or {}
	defer {
		os.rmdir_all(tmp_dir) or {}
	}

	for spec in specs {
		probe := probe_framework(spec,
			vulpi_dir:    cfg.vulpi_dir
			display_info: environment.display
		)
		mut entry := map[string]json2.Any{}
		entry['id'] = json2.Any(spec.id)
		entry['name'] = json2.Any(spec.name)
		entry['framework'] = json2.Any(spec.framework)
		entry['category'] = json2.Any(spec.category)
		entry['core_language'] = json2.Any(spec.core_language)
		entry['webview_engine'] = json2.Any(spec.webview_engine)
		entry['app_dir'] = json2.Any(spec.app_dir)
		if pdec := json2.decode[json2.Any](json2.encode(probe)) {
			entry['probe'] = pdec
		}

		if !probe.ready {
			sr := probe.skip_reason or { 'not ready' }
			entry['status'] = json2.Any('skipped')
			entry['skip_reason'] = json2.Any(sr)
			entry['measurement'] = json2.null
			entry['e2e_ipc'] = json2.Any({
				'status':      json2.Any('skipped')
				'skip_reason': json2.Any(sr)
			})
			entries << json2.Any(entry)
			continue
		}

		if cfg.probe_only {
			sr := 'probe-only mode (--probe-only specified)'
			entry['status'] = json2.Any('skipped')
			entry['skip_reason'] = json2.Any(sr)
			entry['measurement'] = json2.null
			entry['e2e_ipc'] = json2.Any({
				'status':      json2.Any('skipped')
				'skip_reason': json2.Any(sr)
			})
			entries << json2.Any(entry)
			continue
		}

		prep := prepare_competitor_binary(spec, probe, cfg.build, tmp_dir)
		if prep.skip_reason != none || prep.exe == none {
			sr := prep.skip_reason or { 'executable unavailable' }
			entry['status'] = json2.Any('skipped')
			entry['skip_reason'] = json2.Any(sr)
			entry['measurement'] = json2.null
			entry['e2e_ipc'] = json2.Any({
				'status':      json2.Any('skipped')
				'skip_reason': json2.Any(sr)
			})
			entries << json2.Any(entry)
			continue
		}

		exe := prep.exe or { '' }
		mut run_env := os.environ()
		mut terminate_ms := 0
		if spec.requires_display {
			terminate_ms = 1200
			if spec.id == 'electron' {
				run_env['BENCH_AUTO_EXIT'] = '1'
				terminate_ms = 0
			}
		}

		measurement := run_benchmark(exe,
			extra_args:         prep.extra_args
			runs:               cfg.runs
			cold_runs:          cfg.cold_runs
			warmup:             cfg.warmup
			rss_runs:           cfg.rss_runs
			terminate_after_ms: terminate_ms
			skip_startup:       terminate_ms > 0
			label:              spec.id
			build_flags:        prep.build_flags
			env:                run_env
			use_env:            true
		) or {
			entry['status'] = json2.Any('error')
			entry['skip_reason'] = json2.Any(err.msg())
			entry['measurement'] = json2.null
			entry['e2e_ipc'] = json2.Any({
				'status':      json2.Any('skipped')
				'skip_reason': json2.Any(err.msg())
			})
			entries << json2.Any(entry)
			continue
		}

		entry['status'] = json2.Any('ok')
		entry['skip_reason'] = json2.null
		if mdec := json2.decode[json2.Any](json2.encode(measurement)) {
			entry['measurement'] = mdec
		}
		entry['e2e_ipc'] = json2.Any({
			'status':      json2.Any('skipped')
			'skip_reason': json2.Any('interactive GUI window E2E RTT probe not executed in batch mode')
		})
		entries << json2.Any(entry)
	}

	mut out := map[string]json2.Any{}
	out['schema_version'] = json2.Any(schema_version)
	out['generated_at'] = json2.Any(environment.timestamp_utc)
	if edec := json2.decode[json2.Any](json2.encode(environment)) {
		out['environment'] = edec
	}
	out['frameworks'] = json2.Any(entries)
	out['notes'] = json2.Any([
		json2.Any('All measurements are collected on the same host in one session; missing toolchains, dependencies, or displays are marked skipped with explicit reasons.'),
		json2.Any('No competitor numbers are fabricated or imported from external claims.'),
	])
	return out
}

// render_competitors_markdown renders a multi-framework comparison matrix as Markdown.
pub fn render_competitors_markdown(report map[string]json2.Any) string {
	env := if e := report['environment'] { e.as_map() } else { map[string]json2.Any{} }
	disp := if d := env['display'] { d.as_map() } else { map[string]json2.Any{} }
	hostname := (env['hostname'] or { json2.Any('unknown') }).str()
	os_name := (env['os'] or { json2.Any('') }).str()
	os_rel := (env['os_release'] or { json2.Any('') }).str()
	arch := (env['arch'] or { json2.Any('') }).str()
	cpu_model := if c := env['cpu_model'] {
		if c is json2.Null { 'unknown' } else { c.str() }
	} else {
		'unknown'
	}
	cpu_count := (env['cpu_count'] or { json2.Any(0) }).int()
	ram_mib := if r := env['ram_total_mib'] {
		if r is json2.Null { 'n/a' } else { r.str() }
	} else {
		'n/a'
	}
	disp_avail := if a := disp['available'] { '${a.bool()}' } else { 'false' }
	disp_kind := if k := disp['kind'] {
		if k is json2.Null { 'None' } else { k.str() }
	} else {
		'None'
	}

	mut lines := [
		'# Vulpi Same-Host Competitor Benchmark Matrix',
		'',
		'- **Schema version:** `${(report['schema_version'] or { json2.Any(schema_version) }).str()}`',
		'- **Generated (UTC):** `${(report['generated_at'] or { json2.Any('unknown') }).str()}`',
		'- **Host / OS:** `${hostname}` · `${os_name} ${os_rel}` (`${arch}`)',
		'- **CPU / RAM:** `${cpu_model}` (${cpu_count} cores) · `${ram_mib} MiB`',
		'- **Display:** `available=${disp_avail}` (`${disp_kind}`)',
		'',
		'| Framework | Category | Status | Binary (MiB) | Cold p50 (ms) | Warm p50 (ms) | Warm p95 (ms) | Tree PSS (MiB) | Notes / Skip Reason |',
		'|---|---|---|---:|---:|---:|---:|---:|---|',
	]

	fws := if f := report['frameworks'] { f.as_array() } else { []json2.Any{} }
	for fw_any in fws {
		fw := fw_any.as_map()
		m := if mv := fw['measurement'] {
			if mv is json2.Null { map[string]json2.Any{} } else { mv.as_map() }
		} else {
			map[string]json2.Any{}
		}
		cold := if cv := m['startup_cold'] { cv.as_map() } else { map[string]json2.Any{} }
		warm := if wv := m['startup_warm'] { wv.as_map() } else { map[string]json2.Any{} }
		pt := if pv := m['process_tree'] { pv.as_map() } else { map[string]json2.Any{} }
		rss := if rv := m['rss'] { rv.as_map() } else { map[string]json2.Any{} }

		bin_mib := if bv := m['binary_size_mib'] {
			if bv is json2.Null { 'n/a' } else { bv.str() }
		} else {
			'n/a'
		}
		cold_p50 := if cp := cold['p50_ms'] {
			if cp is json2.Null { 'n/a' } else { cp.str() }
		} else {
			'n/a'
		}
		warm_p50 := if wp := warm['p50_ms'] {
			if wp is json2.Null { 'n/a' } else { wp.str() }
		} else {
			'n/a'
		}
		warm_p95 := if wp95 := warm['p95_ms'] {
			if wp95 is json2.Null { 'n/a' } else { wp95.str() }
		} else {
			'n/a'
		}
		mut pss_mib := if pp := pt['peak_pss_mib'] {
			if pp is json2.Null { 'n/a' } else { pp.str() }
		} else {
			'n/a'
		}
		if pss_mib == 'n/a' {
			if rp := rss['peak_rss_mib'] {
				if rp !is json2.Null {
					pss_mib = '~${rp.str()} (RSS)'
				}
			}
		}
		reason := if sr := fw['skip_reason'] {
			if sr is json2.Null || sr.str() == '' { 'measured' } else { sr.str() }
		} else {
			'measured'
		}
		lines << '| `${(fw['id'] or { json2.Any('') }).str()}` | `${(fw['category'] or { json2.Any('') }).str()}` | `${(fw['status'] or { json2.Any('') }).str()}` | ${bin_mib} | ${cold_p50} | ${warm_p50} | ${warm_p95} | ${pss_mib} | ${reason} |'
	}

	mut sb := strings.new_builder(1024)
	for line in lines {
		sb.write_string(line)
		sb.write_u8(`\n`)
	}
	return sb.str()
}
