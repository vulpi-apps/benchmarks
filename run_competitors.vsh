#!/usr/bin/env -S v run

import benchlib

mut fp := benchlib.new_script_flag_parser(arguments(), 'run_competitors.vsh', 'Probe or benchmark minimal competitor targets alongside Vulpi.',
	'[options]')
frameworks := fp.string_multi('framework', 0, 'Target framework to run (repeatable)')
probe_only := fp.bool('probe-only', 0, false, 'Only probe toolchain availability without building')
build := fp.bool('build', 0, false, 'Build targets before benchmarking')
runs := fp.int('runs', 0, 5, 'Measured runs (default: 5)')
cold_runs := fp.int('cold-runs', 0, 1, 'Cold runs (default: 1)')
warmup := fp.int('warmup', 0, 1, 'Warmup runs (default: 1)')
rss_runs := fp.int('rss-runs', 0, 3, 'RSS runs (default: 3)')
vulpi_dir := fp.string('vulpi-dir', 0, '', 'Path to vulpi repository checkout')
json_out := fp.string('json-out', 0, '', 'Write JSON output to path')
md_out := fp.string('md-out', 0, '', 'Write Markdown summary to path')
benchlib.finalize_flags(mut fp)

report := benchlib.run_competitors(
	frameworks: frameworks
	probe_only: probe_only
	build:      build
	runs:       runs
	cold_runs:  cold_runs
	warmup:     warmup
	rss_runs:   rss_runs
	vulpi_dir:  vulpi_dir
)

text := benchlib.encode_pretty_json(report)
println(text)

if json_out != '' {
	benchlib.write_text_file(json_out, text + '\n') or {
		eprintln('run_competitors.vsh: failed to write ${json_out}: ${err}')
		exit(1)
	}
}

if md_out != '' {
	benchlib.write_text_file(md_out, benchlib.render_competitors_markdown(report)) or {
		eprintln('run_competitors.vsh: failed to write ${md_out}: ${err}')
		exit(1)
	}
}
