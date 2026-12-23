#!/usr/bin/env -S v run

import benchlib

mut fp := benchlib.new_script_flag_parser(arguments(), 'bench.vsh', 'Measure binary startup latency, RSS, and artifact sizes (Schema v3.0.0).',
	'<binary> [options] [-- arg...]')
runs := fp.int('runs', 0, 10, 'Measured startup runs (default: 10)')
cold_runs := fp.int('cold-runs', 0, 1, 'Cold startup runs (default: 1)')
warmup := fp.int('warmup', 0, 1, 'Warmup runs before measurement (default: 1)')
rss_runs := fp.int('rss-runs', 0, 3, 'RSS measurement runs (default: 3)')
settle_ms := fp.int('settle-ms', 0, 150, 'GUI settle delay in ms (default: 150)')
terminate_after_ms := fp.int('terminate-after-ms', 0, 0, 'Terminate process after N ms (default: 0)')
skip_startup := fp.bool('skip-startup', 0, false, 'Skip startup latency runs')
label := fp.string('label', 0, '', 'Override target label')
installers := fp.string_multi('installer', 0, 'Installer or bundle path to measure (repeatable)')
build_flags := fp.string_multi('build-flag', 0, 'Build flag metadata to record (repeatable)')
out_path := fp.string('output', 0, '', 'Write JSON report to path')
md_path := fp.string('md-out', 0, '', 'Write Markdown summary to path')
positionals, extra_args := benchlib.finalize_flags(mut fp)

if positionals.len == 0 {
	eprintln(fp.usage())
	exit(2)
}

binary := real_path(positionals[0])
if !is_file(binary) || !is_executable(binary) {
	eprintln('error: binary not executable: ${binary}')
	exit(2)
}

for inst in installers {
	if !exists(inst) {
		eprintln('error: installer/bundle path not found: ${inst}')
		exit(2)
	}
}

result := benchlib.run_benchmark(binary,
	extra_args:         extra_args
	runs:               runs
	cold_runs:          cold_runs
	warmup:             warmup
	rss_runs:           rss_runs
	settle_ms:          settle_ms
	terminate_after_ms: terminate_after_ms
	skip_startup:       skip_startup
	label:              label
	installers:         installers
	build_flags:        build_flags
) or {
	eprintln('bench.vsh: ${err}')
	exit(1)
}

text := benchlib.encode_pretty_json(result)
println(text)

if out_path != '' {
	benchlib.write_text_file(out_path, text + '\n') or {
		eprintln('bench.vsh: failed to write ${out_path}: ${err}')
		exit(1)
	}
}

if md_path != '' {
	benchlib.write_text_file(md_path, benchlib.render_bench_markdown(result)) or {
		eprintln('bench.vsh: failed to write ${md_path}: ${err}')
		exit(1)
	}
}
