#!/usr/bin/env -S v run

import benchlib
import os

parsed := benchlib.parse_cli_args(os.args[1..], ['--skip-startup'], [])
if parsed.positionals.len == 0 {
	eprintln('usage: v run bench.vsh <binary> [--runs 10] [--cold-runs 1] [--warmup 1] [--rss-runs 3] [--settle-ms 150] [--terminate-after-ms 0] [--skip-startup] [--label NAME] [--installer PATH] [--build-flag FLAG] [--output PATH] [--md-out PATH] [-- arg...]')
	exit(2)
}

binary := os.real_path(parsed.positionals[0])
if !os.is_file(binary) || !os.is_executable(binary) {
	eprintln('error: binary not executable: ${binary}')
	exit(2)
}

installers := parsed.get_all('--installer')
for inst in installers {
	if !os.exists(inst) {
		eprintln('error: installer/bundle path not found: ${inst}')
		exit(2)
	}
}

result := benchlib.run_benchmark(binary,
	extra_args:         parsed.extra_args
	runs:               parsed.get_int('--runs', 10)
	cold_runs:          parsed.get_int('--cold-runs', 1)
	warmup:             parsed.get_int('--warmup', 1)
	rss_runs:           parsed.get_int('--rss-runs', 3)
	settle_ms:          parsed.get_int('--settle-ms', 150)
	terminate_after_ms: parsed.get_int('--terminate-after-ms', 0)
	skip_startup:       parsed.has_bool('--skip-startup')
	label:              parsed.get_str('--label', '')
	installers:         installers
	build_flags:        parsed.get_all('--build-flag')
) or {
	eprintln('bench.vsh: ${err}')
	exit(1)
}

text := benchlib.encode_pretty_json(result)
println(text)

out_path := parsed.get_str('--output', '')
if out_path != '' {
	benchlib.write_text_file(out_path, text + '\n') or {
		eprintln('bench.vsh: failed to write ${out_path}: ${err}')
		exit(1)
	}
}

md_path := parsed.get_str('--md-out', '')
if md_path != '' {
	benchlib.write_text_file(md_path, benchlib.render_bench_markdown(result)) or {
		eprintln('bench.vsh: failed to write ${md_path}: ${err}')
		exit(1)
	}
}
