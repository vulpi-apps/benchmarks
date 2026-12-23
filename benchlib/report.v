module benchlib

import os
import strings
import x.json2

pub const default_head_to_head_json = os.join_path(repo_root, 'results', 'head_to_head.json')
pub const default_dez_comparison_json = os.join_path(repo_root, 'results', 'dez_comparison.json')

// build_artifact_pair builds the default vs stripped artifact entry for results/latest.json.
pub fn build_artifact_pair(name string, default_path string, stripped_path string, build_cmd string) !map[string]json2.Any {
	default_info := measure_artifact(default_path)!
	stripped_info := measure_artifact(stripped_path)!
	return {
		'name':          json2.Any(name)
		'build_command': json2.Any(build_cmd)
		'default':       json2.Any({
			'size_bytes': json2.Any(default_info.size_bytes)
			'size_kb':    json2.Any(round_n(f64(default_info.size_bytes) / 1000.0, 2))
			'size_mib':   json2.Any(default_info.size_mib)
			'sha256':     if s := default_info.sha256 { json2.Any(s) } else { json2.null }
		})
		'stripped':      json2.Any({
			'size_bytes': json2.Any(stripped_info.size_bytes)
			'size_kb':    json2.Any(round_n(f64(stripped_info.size_bytes) / 1000.0, 2))
			'size_mib':   json2.Any(stripped_info.size_mib)
			'sha256':     if s := stripped_info.sha256 { json2.Any(s) } else { json2.null }
		})
	}
}

// build_latest_report assembles Schema v3.0.0 consolidated latest.json report from measured JSON records.
pub fn build_latest_report(vulpi_dir string, examples_dir string, artifacts []map[string]json2.Any, headless_runs []map[string]json2.Any, webview_runs []map[string]json2.Any, ipc_in_process map[string]json2.Any, ipc_e2e_webview map[string]json2.Any, ipc_binary_and_streaming map[string]json2.Any, competitor_probe map[string]json2.Any) map[string]json2.Any {
	env_map := if headless_runs.len > 0 {
		(headless_runs[0]['environment'] or { json2.Any(map[string]json2.Any{}) }).as_map()
	} else {
		e := collect_environment([], map[string]int{})
		if ed := json2.decode[json2.Any](json2.encode(e)) {
			ed.as_map()
		} else {
			map[string]json2.Any{}
		}
	}

	mut headless_minimal := ?map[string]json2.Any(none)
	for r in headless_runs {
		if (r['label'] or { json2.Any('') }).str() == 'vulpi-headless-minimal' {
			headless_minimal = r
			break
		}
	}

	mut competitors := []json2.Any{}
	for fw_any in (competitor_probe['frameworks'] or { json2.Any([]json2.Any{}) }).as_array() {
		mut fw := fw_any.as_map().clone()
		if (fw['id'] or { json2.Any('') }).str() == 'vulpi-minimal' {
			if hm := headless_minimal {
				fw['status'] = json2.Any('ok')
				fw['skip_reason'] = json2.null
				fw['measurement'] = json2.Any({
					'binary_size_bytes': hm['binary_size_bytes'] or { json2.Any(0) }
					'binary_size_mib':   hm['binary_size_mib'] or { json2.Any(0.0) }
					'startup_cold':      hm['startup_cold'] or { json2.null }
					'startup_warm':      hm['startup_warm'] or { json2.null }
					'rss':               hm['rss'] or { json2.null }
				})
			}
		}
		competitors << json2.Any(fw)
	}

	mut startup_headless := []json2.Any{}
	for r in headless_runs {
		startup_headless << json2.Any({
			'label':             r['label'] or { json2.Any('') }
			'binary_size_bytes': r['binary_size_bytes'] or { json2.Any(0) }
			'binary_size_mib':   r['binary_size_mib'] or { json2.Any(0.0) }
			'startup_cold':      r['startup_cold'] or { json2.null }
			'startup_warm':      r['startup_warm'] or { json2.null }
			'rss':               r['rss'] or { json2.null }
		})
	}

	mut webview_pss := []json2.Any{}
	for r in webview_runs {
		webview_pss << json2.Any({
			'label':             r['label'] or { json2.Any('') }
			'binary_size_bytes': r['binary_size_bytes'] or { json2.Any(0) }
			'binary_size_mib':   r['binary_size_mib'] or { json2.Any(0.0) }
			'process_tree':      r['process_tree'] or { json2.null }
		})
	}

	mut arts_any := []json2.Any{cap: artifacts.len}
	for a in artifacts {
		arts_any << json2.Any(a)
	}

	vulpi_ver := git_tag_exact(vulpi_dir) or { 'v0.15.0' }
	vulpi_rev := if r := git_short_rev(vulpi_dir) { json2.Any(r) } else { json2.null }
	ex_rev := if r := git_short_rev(examples_dir) { json2.Any(r) } else { json2.null }

	return {
		'schema_version':    json2.Any(schema_version)
		'generated_at':      env_map['timestamp_utc'] or { json2.Any('') }
		'vulpi_version':     json2.Any(vulpi_ver)
		'vulpi_commit':      vulpi_rev
		'examples_commit':   ex_rev
		'ci_pinned_v_sha':   json2.Any('60dc7622e6bc12996707172281b0e2dc8ee8445a')
		'environment':       json2.Any(env_map)
		'artifacts':         json2.Any(arts_any)
		'benchmarks':        json2.Any({
			'startup_headless':         json2.Any(startup_headless)
			'webview_process_tree_pss': json2.Any(webview_pss)
			'ipc_in_process':           json2.Any(ipc_in_process)
			'ipc_e2e_webview':          json2.Any(ipc_e2e_webview)
			'ipc_binary_and_streaming': json2.Any(ipc_binary_and_streaming)
		})
		'competitors':       json2.Any(competitors)
		'methodology_notes': json2.Any([
			json2.Any('All measurements collected sequentially on a single workstation with zero concurrent V builds or benchmark contention.'),
			json2.Any('Compilations ran serialized under `flock` + 2 GiB memory limit (`-no-parallel -cc gcc -prod -cflags -fno-lto`); compilation time is excluded from runtime metrics.'),
			json2.Any('Webview memory uses real Linux `/proc/<pid>/smaps_rollup` PSS summed across the full descendant process tree (app + WebKitWebProcess + WebKitNetworkProcess).'),
			json2.Any('Binaries importing `vulpi.runtime` dynamically link GTK 3 / WebKitGTK 4.1 (`libwebkit2gtk-4.1.so.0`), which adds dynamic loader / constructor overhead even in `--smoke` runs compared to `vulpi` CLI.'),
			json2.Any("E2E webview IPC RTT measures live WebKitGTK 4.1 `window.__vulpi__.invoke` -> `vulpi.ipc.Router` -> Promise resolve in 50 batches of 100 sequential calls with V monotonic nanosecond timing (avoiding WebKitGTK's 1 ms `performance.now()` timer clamping)."),
			json2.Any('Binary IPC compares `ipc.BinaryStore` (`vulpi://ipc-bin/<id>` raw `[]u8`) against JSON+base64 (`BinaryEnvelope`) across 4 KiB, 64 KiB, 1 MiB, and 16 MiB payloads.'),
			json2.Any('Large asset streaming registers a 1 GiB (1,073,741,824 B) sparse disk fixture via `ProtocolRegistry.register_file_asset` and reads 256 x 256 KiB `206 Partial Content` Range slices across the full 1 GiB span while tracking `/proc/self/status` `VmRSS`/`VmHWM`.'),
			json2.Any('Unavailable competitor runtimes (`electron`, `tauri`, `wails`, `neutralinojs`) are marked `skipped` with explicit reasons; zero competitor figures are fabricated or imported.'),
		])
	}
}

fn demote_markdown_headings(md string) []string {
	mut raw_lines := md.split_into_lines()
	// Strip trailing empty element if md ended with '\n'
	if md.ends_with('\n') && raw_lines.len > 0 && raw_lines[raw_lines.len - 1] == '' {
		raw_lines.pop()
	}
	if raw_lines.len > 0 && raw_lines[0].starts_with('# ') {
		raw_lines[0] = '## ' + raw_lines[0][2..]
	}
	mut out := []string{cap: raw_lines.len}
	for line in raw_lines {
		if line.starts_with('## ') {
			out << '### ' + line[3..]
		} else {
			out << line
		}
	}
	return out
}

// render_benchmarks_markdown renders BENCHMARKS.md deterministically from results/latest.json.
pub fn render_benchmarks_markdown(report map[string]json2.Any, head_to_head ?map[string]json2.Any, dez_comparison ?map[string]json2.Any) string {
	env := (report['environment'] or { json2.Any(map[string]json2.Any{}) }).as_map()
	disp := (env['display'] or { json2.Any(map[string]json2.Any{}) }).as_map()
	toolchains := (env['toolchains'] or { json2.Any(map[string]json2.Any{}) }).as_map()

	mut flags := []string{}
	if bf := env['build_flags'] {
		if bf !is json2.Null {
			for item in bf.as_array() {
				flags << item.str()
			}
		}
	}

	vulpi_ver := (report['vulpi_version'] or { json2.Any('v0.14.0') }).str()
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
	disp_kind := if dk := disp['kind'] {
		if dk is json2.Null { 'None' } else { dk.str() }
	} else {
		'None'
	}
	disp_x11 := if dx := disp['display'] {
		if dx is json2.Null { 'None' } else { dx.str() }
	} else {
		'None'
	}
	disp_wl := if dw := disp['wayland_display'] {
		if dw is json2.Null { 'None' } else { dw.str() }
	} else {
		'None'
	}

	mut lines := [
		'# Vulpi Live Benchmarks (`vulpi ${vulpi_ver}`)',
		'',
		'Generated directly from [`results/latest.json`](results/latest.json) (`schema_version: ${(report['schema_version'] or { json2.Any(schema_version) }).str()}`). No hand-edited or fabricated numbers.',
		'',
		'## Environment',
		'',
		'- **Generated (UTC):** `${(report['generated_at'] or { json2.Any('') }).str()}`',
		'- **Host / OS:** `${(env['hostname'] or { json2.Any('') }).str()}` · `${(env['os'] or { json2.Any('') }).str()} ${(env['os_release'] or { json2.Any('') }).str()}` (`${(env['arch'] or { json2.Any('') }).str()}`)',
		'- **CPU / RAM:** `${cpu_model}` (${(env['cpu_count'] or { json2.Any(0) }).int()} cores) · `${ram_mib} MiB`',
		'- **Display:** `${disp_kind}` (`DISPLAY=${disp_x11}`, `WAYLAND_DISPLAY=${disp_wl}`)',
		'- **V Toolchain:** `${(toolchains['v'] or { json2.null }).str()}` (CI pinned SHA: `${(report['ci_pinned_v_sha'] or { json2.null }).str()}`)',
		'- **C Compiler:** `${(toolchains['gcc'] or { json2.null }).str()}`',
		'- **Vulpi Revision:** `${vulpi_ver}` (`${(report['vulpi_commit'] or { json2.null }).str()}`) · **Examples Revision:** `${(report['examples_commit'] or { json2.null }).str()}`',
		'- **Build Flags:** `${flags.join(' ')}`',
		'',
		'## Binary Sizes (Default vs Stripped)',
		'',
		'| Target | Default (KB) | Default (MiB) | Stripped (KB) | Stripped (MiB) | Build Command |',
		'|---|---:|---:|---:|---:|---|',
	]

	for art_any in (report['artifacts'] or { json2.Any([]json2.Any{}) }).as_array() {
		art := art_any.as_map()
		d := (art['default'] or { json2.Any(map[string]json2.Any{}) }).as_map()
		s := (art['stripped'] or { json2.Any(map[string]json2.Any{}) }).as_map()
		d_kb := fmt_fixed((d['size_kb'] or { json2.Any(0.0) }).f64(), 1)
		d_bytes := fmt_comma_int((d['size_bytes'] or { json2.Any(0) }).i64())
		d_mib := fmt_fixed((d['size_mib'] or { json2.Any(0.0) }).f64(), 3)
		s_kb := fmt_fixed((s['size_kb'] or { json2.Any(0.0) }).f64(), 1)
		s_bytes := fmt_comma_int((s['size_bytes'] or { json2.Any(0) }).i64())
		s_mib := fmt_fixed((s['size_mib'] or { json2.Any(0.0) }).f64(), 3)
		lines << '| `${(art['name'] or { json2.Any('') }).str()}` | ${d_kb} (${d_bytes} B) | ${d_mib} | ${s_kb} (${s_bytes} B) | ${s_mib} | `${(art['build_command'] or { json2.Any('') }).str()}` |'
	}

	bmarks := (report['benchmarks'] or { json2.Any(map[string]json2.Any{}) }).as_map()

	lines << ''
	lines << '## Headless Startup & Smoke Latency (ms)'
	lines << ''
	lines << '| Target | Cold (ms) | Warm n | Warm min | Warm p50 | Warm p95 | Warm max | Direct Peak RSS (MiB) |'
	lines << '|---|---:|---:|---:|---:|---:|---:|---:|'
	for row_any in (bmarks['startup_headless'] or { json2.Any([]json2.Any{}) }).as_array() {
		row := row_any.as_map()
		c := (row['startup_cold'] or { json2.Any(map[string]json2.Any{}) }).as_map()
		w := (row['startup_warm'] or { json2.Any(map[string]json2.Any{}) }).as_map()
		rss := (row['rss'] or { json2.Any(map[string]json2.Any{}) }).as_map()
		lines << '| `${(row['label'] or { json2.Any('') }).str()}` | ${fmt_fixed((c['p50_ms'] or { json2.Any(0.0) }).f64(), 3)} | ${(w['n'] or { json2.Any(0) }).int()} | ${fmt_fixed((w['min_ms'] or { json2.Any(0.0) }).f64(), 3)} | ${fmt_fixed((w['p50_ms'] or { json2.Any(0.0) }).f64(), 3)} | ${fmt_fixed((w['p95_ms'] or { json2.Any(0.0) }).f64(), 3)} | ${fmt_fixed((w['max_ms'] or { json2.Any(0.0) }).f64(), 3)} | ${fmt_fixed((rss['peak_rss_mib'] or { json2.Any(0.0) }).f64(), 3)} |'
	}

	lines << ''
	lines << '## Live WebKitGTK Process-Tree PSS (`/proc/<pid>/smaps_rollup`)'
	lines << ''
	lines << '| App | Tree Processes | Total Peak PSS (MiB) | Total Peak RSS (MiB) | Method | Complete PSS |'
	lines << '|---|---:|---:|---:|---|---|'
	wv_rows := (bmarks['webview_process_tree_pss'] or { json2.Any([]json2.Any{}) }).as_array()
	for row_any in wv_rows {
		row := row_any.as_map()
		pt := (row['process_tree'] or { json2.Any(map[string]json2.Any{}) }).as_map()
		pss_comp := if (pt['pss_complete'] or { json2.Any(false) }).bool() {
			'True'
		} else {
			'False'
		}
		lines << '| `${(row['label'] or { json2.Any('') }).str()}` | ${(pt['process_count'] or { json2.Any(0) }).int()} | ${fmt_fixed((pt['peak_pss_mib'] or { json2.Any(0.0) }).f64(), 3)} (${fmt_comma_int((pt['peak_pss_kb'] or { json2.Any(0) }).i64())} KiB) | ${fmt_fixed((pt['peak_rss_mib'] or { json2.Any(0.0) }).f64(), 3)} (${fmt_comma_int((pt['peak_rss_kb'] or { json2.Any(0) }).i64())} KiB) | `${(pt['method'] or { json2.Any('') }).str()}` | `${pss_comp}` |'
	}
	for row_any in wv_rows {
		row := row_any.as_map()
		pt := (row['process_tree'] or { json2.Any(map[string]json2.Any{}) }).as_map()
		lines << ''
		lines << '### Process Breakdown: `${(row['label'] or { json2.Any('') }).str()}`'
		lines << ''
		lines << '| PID | PPID | Process (`comm`) | PSS (KiB) | RSS (KiB) | Source |'
		lines << '|---:|---:|---|---:|---:|---|'
		for p_any in (pt['processes'] or { json2.Any([]json2.Any{}) }).as_array() {
			p := p_any.as_map()
			lines << '| ${(p['pid'] or { json2.Any(0) }).int()} | ${(p['ppid'] or { json2.Any(0) }).int()} | `${(p['comm'] or { json2.Any('') }).str()}` | ${fmt_comma_int((p['pss_kb'] or { json2.Any(0) }).i64())} | ${fmt_comma_int((p['rss_kb'] or { json2.Any(0) }).i64())} | `${(p['source'] or { json2.Any('') }).str()}` |'
		}
	}

	ipc_in := (bmarks['ipc_in_process'] or { json2.Any(map[string]json2.Any{}) }).as_map()
	ipc_e2e := (bmarks['ipc_e2e_webview'] or { json2.Any(map[string]json2.Any{}) }).as_map()
	rtt := (ipc_e2e['rtt_us'] or { json2.Any(map[string]json2.Any{}) }).as_map()

	lines << ''
	lines << '## IPC Latency & Throughput'
	lines << ''
	lines << '### In-Process Dispatch Floor (`ipc-bench`)'
	lines << ''
	lines << '| Scenario | Iterations | Elapsed (ms) | Throughput (ops/s) | Per op (ns) |'
	lines << '|---|---:|---:|---:|---:|'
	for sc_any in (ipc_in['scenarios'] or { json2.Any([]json2.Any{}) }).as_array() {
		sc := sc_any.as_map()
		lines << '| `${(sc['name'] or { json2.Any('') }).str()}` | ${fmt_comma_int((sc['iterations'] or { json2.Any(0) }).i64())} | ${fmt_fixed((sc['elapsed_ms'] or { json2.Any(0.0) }).f64(), 3)} | ${fmt_comma_f64((sc['ops_per_sec'] or { json2.Any(0.0) }).f64(), 1)} | ${fmt_fixed((sc['ns_per_op'] or { json2.Any(0.0) }).f64(), 1)} |'
	}

	lines << ''
	lines << '### End-to-End Live WebKitGTK IPC RTT (`e2e-ipc-bench`)'
	lines << ''
	lines << '- **Batches / Total round-trips:** `${(ipc_e2e['batches'] or { json2.Any(0) }).int()}` batches × `${(ipc_e2e['batch_size'] or { json2.Any(0) }).int()}` = `${fmt_comma_int((ipc_e2e['iterations'] or { json2.Any(0) }).i64())}` calls (`${(ipc_e2e['warmup_iterations'] or { json2.Any(0) }).int()}` warmup)'
	lines << '- **Throughput:** `${fmt_comma_f64((ipc_e2e['ops_per_sec'] or { json2.Any(0.0) }).f64(), 1)} ops/s` (`${fmt_fixed((ipc_e2e['elapsed_ms'] or { json2.Any(0.0) }).f64(), 3)} ms` total)'
	lines << ''
	lines << '| Metric | Value (µs) |'
	lines << '|---|---:|'
	lines << '| min | ${fmt_fixed((rtt['min_us'] or { json2.Any(0.0) }).f64(), 3)} |'
	lines << '| p50 (median) | ${fmt_fixed((rtt['p50_us'] or { json2.Any(0.0) }).f64(), 3)} |'
	lines << '| p95 | ${fmt_fixed((rtt['p95_us'] or { json2.Any(0.0) }).f64(), 3)} |'
	lines << '| p99 | ${fmt_fixed((rtt['p99_us'] or { json2.Any(0.0) }).f64(), 3)} |'
	lines << '| max | ${fmt_fixed((rtt['max_us'] or { json2.Any(0.0) }).f64(), 3)} |'
	lines << '| mean | ${fmt_fixed((rtt['mean_us'] or { json2.Any(0.0) }).f64(), 3)} |'
	lines << '| stdev | ${fmt_fixed((rtt['stdev_us'] or { json2.Any(0.0) }).f64(), 3)} |'

	if bs_any := bmarks['ipc_binary_and_streaming'] {
		if bs_any !is json2.Null {
			bin_stream := bs_any.as_map()
			lines << ''
			lines << '### Binary IPC (`ipc.BinaryStore` `vulpi://ipc-bin/` vs JSON+Base64)'
			lines << ''
			lines << '| Payload | `BinaryStore` mean (µs) | `BinaryStore` (MiB/s) | JSON+Base64 mean (µs) | JSON+Base64 (MiB/s) | Wire Size (`BinaryStore` vs JSON+B64) | Speedup |'
			lines << '|---|---:|---:|---:|---:|---|---:|'
			for row_any in (bin_stream['payload_comparison'] or { json2.Any([]json2.Any{}) }).as_array() {
				row := row_any.as_map()
				bs := (row['binary_store'] or { json2.Any(map[string]json2.Any{}) }).as_map()
				jb := (row['json_base64'] or { json2.Any(map[string]json2.Any{}) }).as_map()
				lines << '| `${(row['label'] or { json2.Any('') }).str()}` | ${fmt_fixed((bs['mean_us'] or { json2.Any(0.0) }).f64(), 3)} | ${fmt_fixed((bs['throughput_mib_s'] or { json2.Any(0.0) }).f64(), 2)} | ${fmt_fixed((jb['mean_us'] or { json2.Any(0.0) }).f64(), 3)} | ${fmt_fixed((jb['throughput_mib_s'] or { json2.Any(0.0) }).f64(), 2)} | ${fmt_comma_int((bs['wire_bytes'] or { json2.Any(0) }).i64())} B vs ${fmt_comma_int((jb['wire_bytes'] or { json2.Any(0) }).i64())} B | **${fmt_fixed((row['speedup_binary_store_over_json_base64'] or { json2.Any(0.0) }).f64(), 2)}x** |'
			}
			ls := (bin_stream['large_asset_streaming'] or { json2.Any(map[string]json2.Any{}) }).as_map()
			if ls.len > 0 {
				chunk_kib := (ls['chunk_size_bytes'] or { json2.Any(0) }).i64() / 1024
				streamed_mib := (ls['bytes_streamed'] or { json2.Any(0) }).i64() / (1024 * 1024)
				hwm_kb := (ls['rss_hwm_kb'] or { json2.Any(0) }).i64()
				lines << ''
				lines << '### Disk-Backed `206 Range` Asset Streaming (`1 GiB` Fixture)'
				lines << ''
				lines << '| Metric | Measured Value |'
				lines << '|---|---:|'
				lines << '| Fixture size | ${fmt_comma_int((ls['fixture_size_bytes'] or { json2.Any(0) }).i64())} B (${fmt_fixed((ls['fixture_size_gib'] or { json2.Any(0.0) }).f64(), 1)} GiB) |'
				lines << '| Chunks streamed | ${(ls['chunks_streamed'] or { json2.Any(0) }).int()} × ${chunk_kib} KiB (${streamed_mib} MiB across full 1 GiB span) |'
				lines << '| Elapsed / Throughput | ${fmt_fixed((ls['elapsed_ms'] or { json2.Any(0.0) }).f64(), 3)} ms · **${fmt_fixed((ls['throughput_mib_s'] or { json2.Any(0.0) }).f64(), 2)} MiB/s** |'
				lines << '| RSS before -> after | ${fmt_comma_int((ls['rss_before_kb'] or { json2.Any(0) }).i64())} KiB -> ${fmt_comma_int((ls['rss_after_kb'] or { json2.Any(0) }).i64())} KiB (delta +${fmt_comma_int((ls['rss_delta_kb'] or { json2.Any(0) }).i64())} KiB) |'
				lines << '| Peak process RSS (`VmHWM`) | ${fmt_comma_int(hwm_kb)} KiB (${fmt_fixed(f64(hwm_kb) / 1024.0, 2)} MiB) |'
			}
		}
	}

	lines << ''
	lines << '## Competitor Probe Status (Same Host)'
	lines << ''
	lines << '| Framework | Status | Reason / Notes |'
	lines << '|---|---|---|'
	for fw_any in (report['competitors'] or { json2.Any([]json2.Any{}) }).as_array() {
		fw := fw_any.as_map()
		st := (fw['status'] or { json2.Any('') }).str()
		mut note := ''
		if st == 'ok' {
			if m_any := fw['measurement'] {
				if m_any !is json2.Null {
					m := m_any.as_map()
					warm := (m['startup_warm'] or { json2.Any(map[string]json2.Any{}) }).as_map()
					note = 'measured (headless floor: ${fmt_fixed((m['binary_size_mib'] or { json2.Any(0.0) }).f64(), 3)} MiB, warm p50 ${fmt_fixed((warm['p50_ms'] or { json2.Any(0.0) }).f64(), 3)} ms)'
				}
			}
		}
		if note == '' {
			sr := fw['skip_reason'] or { json2.null }
			note = if sr is json2.Null || sr.str() == '' { 'measured' } else { sr.str() }
		}
		lines << '| `${(fw['id'] or { json2.Any('') }).str()}` | `${st}` | ${note} |'
	}

	mut h2h_data := head_to_head
	if h2h_data == none && os.is_file(default_head_to_head_json) {
		if txt := os.read_file(default_head_to_head_json) {
			if dec := json2.decode[json2.Any](txt) {
				h2h_data = dec.as_map()
			}
		}
	}
	if h2h_map := h2h_data {
		lines << ''
		lines << demote_markdown_headings(render_head_to_head_markdown(h2h_map))
	}

	mut dez_data := dez_comparison
	if dez_data == none && os.is_file(default_dez_comparison_json) {
		if txt := os.read_file(default_dez_comparison_json) {
			if dec := json2.decode[json2.Any](txt) {
				dez_data = dec.as_map()
			}
		}
	}
	if dez_map := dez_data {
		lines << ''
		lines << demote_markdown_headings(render_dez_comparison_markdown(dez_map))
	}

	lines << ''
	lines << '## Methodology Notes'
	lines << ''
	for note_any in (report['methodology_notes'] or { json2.Any([]json2.Any{}) }).as_array() {
		lines << '- ${note_any.str()}'
	}

	mut sb := strings.new_builder(4096)
	for line in lines {
		sb.write_string(line)
		sb.write_u8(`\n`)
	}
	return sb.str()
}
