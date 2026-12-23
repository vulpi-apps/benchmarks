module benchlib

import os
import strings

pub struct ArtifactInfo {
pub:
	path       string
	name       string
	kind       string
	size_bytes i64
	size_mib   f64
	file_count ?int
	sha256     ?string @[json_null]
}

pub struct BenchHostCompat {
pub:
	timestamp_utc    string
	hostname         string
	os               string
	os_release       string
	platform         string
	machine          string
	v_version        ?string @[json_null]
	cpu_count        int
	v_toolchain      ?string @[json_null]
	gnu_time_present bool
}

pub struct BenchReport {
pub:
	schema_version    string
	generated_at      string
	label             string
	binary            string
	binary_size_bytes i64
	binary_size_mib   f64
	binary_sha256     ?string @[json_null]
	installers        []ArtifactInfo
	exit_codes        []int
	cold_exit_codes   []int
	startup           LatencySummary
	startup_warm      LatencySummary
	startup_cold      LatencySummary
	process_tree      ProcessTreeReport
	rss               DirectRssResult
	environment       EnvironmentInfo
	host              BenchHostCompat
	notes             []string
}

pub struct BenchConfig {
pub:
	extra_args         []string
	runs               int = 10
	cold_runs          int = 1
	warmup             int = 1
	rss_runs           int = 3
	settle_ms          int = 150
	terminate_after_ms int
	skip_startup       bool
	skip_direct_rss    bool
	label              string
	installers         []string
	build_flags        []string
	env                map[string]string
	use_env            bool
}

// measure_artifact measures a file or bundle directory size (bytes/MiB) and SHA-256 (for files).
pub fn measure_artifact(path string) !ArtifactInfo {
	resolved := os.real_path(path)
	if os.is_dir(resolved) {
		mut total := i64(0)
		mut file_count := 0
		mut stack := [resolved]
		for stack.len > 0 {
			cur := stack.pop()
			entries := os.ls(cur) or { continue }
			for name in entries {
				full := os.join_path(cur, name)
				if os.is_link(full) {
					continue
				}
				if os.is_dir(full) {
					stack << full
				} else if os.is_file(full) {
					total += i64(os.file_size(full))
					file_count++
				}
			}
		}
		return ArtifactInfo{
			path:       resolved
			name:       os.base(resolved)
			kind:       'directory'
			size_bytes: total
			size_mib:   round_n(f64(total) / (1024.0 * 1024.0), 3)
			file_count: file_count
			sha256:     none
		}
	}
	if !os.is_file(resolved) {
		return error('artifact not found: ${path}')
	}
	sz := i64(os.file_size(resolved))
	digest := sha256_file(resolved)!
	return ArtifactInfo{
		path:       resolved
		name:       os.base(resolved)
		kind:       'file'
		size_bytes: sz
		size_mib:   round_n(f64(sz) / (1024.0 * 1024.0), 3)
		sha256:     digest
	}
}

// run_benchmark executes startup latency, artifact size, and process-tree memory measurement.
pub fn run_benchmark(binary string, cfg BenchConfig) !BenchReport {
	bin_path := os.real_path(binary)
	artifact := measure_artifact(bin_path)!
	mut installer_records := []ArtifactInfo{cap: cfg.installers.len}
	for inst in cfg.installers {
		installer_records << measure_artifact(inst)!
	}

	startup_res := if cfg.skip_startup {
		StartupResult{
			cold:            summarize_latencies([])
			warm:            summarize_latencies([])
			cold_exit_codes: []
			warm_exit_codes: []
		}
	} else {
		sr := measure_startup(bin_path, cfg.extra_args, cfg.runs, cfg.cold_runs, cfg.warmup,
			cfg.env, cfg.use_env)
		mut has_nonzero := false
		for c in sr.warm_exit_codes {
			if c != 0 {
				has_nonzero = true
			}
		}
		for c in sr.cold_exit_codes {
			if c != 0 {
				has_nonzero = true
			}
		}
		if has_nonzero {
			eprintln('warning: non-zero exit codes: cold=${sr.cold_exit_codes} warm=${sr.warm_exit_codes}')
		}
		sr
	}

	proc_tree := measure_process_tree(bin_path, cfg.extra_args, cfg.rss_runs, cfg.settle_ms,
		25, cfg.terminate_after_ms, cfg.env, cfg.use_env)

	direct_rss := if cfg.skip_direct_rss || cfg.terminate_after_ms > 0 {
		DirectRssResult{
			method:     'skipped (long-lived GUI process terminated after tree sampling)'
			samples_kb: []
			scope:      'direct/main process only; see process_tree for full GUI PSS/RSS'
		}
	} else {
		measure_rss_direct(bin_path, cfg.extra_args, cfg.rss_runs, cfg.env, cfg.use_env)
	}

	environment := collect_environment(cfg.build_flags, {
		'cold_runs':   cfg.cold_runs
		'warmup_runs': cfg.warmup
		'warm_runs':   cfg.runs
		'rss_runs':    cfg.rss_runs
	})

	mut notes := [
		'Startup = spawn-to-exit wall time unless --terminate-after-ms is used for long-lived GUI windows.',
		'Cold startup measures the first launch(es) of this benchmark run without root page-cache dropping.',
		'Process-tree PSS walks all descendant PIDs (e.g., WebKitWebProcess, WebKitNetworkProcess, GPU helpers) via /proc/<pid>/smaps_rollup with VmRSS fallback when restricted.',
	]
	if proc_tree.status != 'ok' {
		note_tail := proc_tree.note or { '' }
		notes << 'Process-tree sampling status=${proc_tree.status}: ${note_tail}'.trim_space()
	}

	return BenchReport{
		schema_version:    schema_version
		generated_at:      environment.timestamp_utc
		label:             if cfg.label != '' { cfg.label } else { os.base(bin_path) }
		binary:            bin_path
		binary_size_bytes: artifact.size_bytes
		binary_size_mib:   artifact.size_mib
		binary_sha256:     artifact.sha256
		installers:        installer_records
		exit_codes:        startup_res.warm_exit_codes
		cold_exit_codes:   startup_res.cold_exit_codes
		startup:           startup_res.warm
		startup_warm:      startup_res.warm
		startup_cold:      startup_res.cold
		process_tree:      proc_tree
		rss:               direct_rss
		environment:       environment
		host:              BenchHostCompat{
			timestamp_utc:    environment.timestamp_utc
			hostname:         environment.hostname
			os:               environment.os
			os_release:       environment.os_release
			platform:         environment.platform
			machine:          environment.arch
			v_version:        environment.v_version
			cpu_count:        environment.cpu_count
			v_toolchain:      environment.toolchains['v'] or { none }
			gnu_time_present: environment.gnu_time_present
		}
		notes:             notes
	}
}

fn fmt_opt_f64(val ?f64, suffix string) string {
	v := val or { return 'n/a' }
	return '${v}${suffix}'
}

fn fmt_opt_int(val ?int, suffix string) string {
	v := val or { return 'n/a' }
	return '${v}${suffix}'
}

// render_bench_markdown renders a single-binary schema v3.0.0 benchmark report to Markdown.
pub fn render_bench_markdown(report BenchReport) string {
	env := report.environment
	cold := report.startup_cold
	warm := report.startup_warm
	pt := report.process_tree
	rss := report.rss

	mut lines := [
		'# Benchmark Report: `${report.label}`',
		'',
		'- **Schema version:** `${report.schema_version}`',
		'- **Generated (UTC):** `${report.generated_at}`',
		'- **Host / OS:** `${env.hostname}` · `${env.os} ${env.os_release}` (`${env.arch}`)',
		'- **CPU / RAM:** `${env.cpu_model or { 'unknown' }}` (${env.cpu_count} cores) · `${fmt_opt_f64(env.ram_total_mib, ' MiB')}`',
		'- **Binary:** `${report.binary}` (`${fmt_comma_int(report.binary_size_bytes)}` bytes / `${report.binary_size_mib} MiB`)',
		'- **SHA-256:** `${report.binary_sha256 or { '' }}`',
	]
	if report.installers.len > 0 {
		lines << '- **Bundles / Installers:**'
		for inst in report.installers {
			lines << '  - `${inst.name}` (${inst.kind}): `${fmt_comma_int(inst.size_bytes)}` bytes (`${inst.size_mib} MiB`)'
		}
	}

	lines << [
		'',
		'## Startup Latency (ms)',
		'',
		'| Phase | n | min | p50 (median) | p95 | max | stdev |',
		'|---|---:|---:|---:|---:|---:|---:|',
		'| Cold | ${cold.n} | ${fmt_opt_f64(cold.min_ms, '')} | ${fmt_opt_f64(cold.p50_ms, '')} | ${fmt_opt_f64(cold.p95_ms, '')} | ${fmt_opt_f64(cold.max_ms, '')} | ${fmt_opt_f64(cold.stdev_ms, '')} |',
		'| Warm | ${warm.n} | ${fmt_opt_f64(warm.min_ms, '')} | ${fmt_opt_f64(warm.p50_ms, '')} | ${fmt_opt_f64(warm.p95_ms, '')} | ${fmt_opt_f64(warm.max_ms, '')} | ${fmt_opt_f64(warm.stdev_ms, '')} |',
		'',
		'## Memory Footprint',
		'',
		'- **Process-tree status:** `${pt.status}` (`${pt.method}`)',
		'- **Process-tree peak PSS:** `${fmt_opt_int(pt.peak_pss_kb, ' KiB')}` (`${fmt_opt_f64(pt.peak_pss_mib, ' MiB')}`)',
		'- **Process-tree peak RSS:** `${fmt_opt_int(pt.peak_rss_kb, ' KiB')}` (`${fmt_opt_f64(pt.peak_rss_mib, ' MiB')}`)',
		'- **Direct-child peak RSS fallback:** `${fmt_opt_int(rss.peak_rss_kb, ' KiB')}` (`${fmt_opt_f64(rss.peak_rss_mib, ' MiB')}`) via `${rss.method}`',
	]

	if pt.processes.len > 0 {
		lines << [
			'',
			'| PID | PPID | Command | PSS (KiB) | RSS (KiB) | Source |',
			'|---:|---:|---|---:|---:|---|',
		]
		for p in pt.processes {
			lines << '| ${p.pid} | ${p.ppid} | `${p.comm}` | ${fmt_opt_int(p.pss_kb, '')} | ${fmt_opt_int(p.rss_kb, '')} | `${p.source}` |'
		}
	}

	if report.notes.len > 0 {
		lines << ['', '## Notes', '']
		for n in report.notes {
			lines << '- ${n}'
		}
	}

	mut sb := strings.new_builder(1024)
	for line in lines {
		sb.write_string(line)
		sb.write_u8(`\n`)
	}
	return sb.str()
}
