#!/usr/bin/env -S v run

import benchlib

default_json := join_path(benchlib.repo_root, 'results', 'dez_comparison.json')
default_md := join_path(benchlib.repo_root, 'results', 'dez_comparison.md')

mut fp := benchlib.new_script_flag_parser(arguments(), 'bench_dez.vsh', 'Benchmark Dez real-world app across Tauri v2 and Vulpi.',
	'[options]')
tauri_dir := fp.string('tauri-dir', 0, '', 'Path to Dez Tauri checkout')
vulpi_dez_dir := fp.string('vulpi-dez-dir', 0, '', 'Path to Dez Vulpi checkout')
vulpi_dir := fp.string('vulpi-dir', 0, '', 'Path to vulpi repository checkout')
rss_runs := fp.int('rss-runs', 0, 3, 'Settled memory measurement runs (default: 3)')
settle_ms := fp.int('settle-ms', 0, 3000, 'GUI settle delay in ms (default: 3000)')
ipc_warmup := fp.int('ipc-warmup', 0, 20, 'WebDriver IPC warmup iterations (default: 20)')
ipc_iters := fp.int('ipc-iters', 0, 200, 'WebDriver IPC measured iterations (default: 200)')
skip_bundle := fp.bool('skip-bundle', 0, false, 'Skip production bundle/installer build')
json_out := fp.string('json-out', 0, default_json, 'Write JSON output to path')
md_out := fp.string('md-out', 0, default_md, 'Write Markdown summary to path')
benchlib.finalize_flags(mut fp)

report := benchlib.run_dez_comparison(
	tauri_dir:     tauri_dir
	vulpi_dez_dir: vulpi_dez_dir
	vulpi_dir:     vulpi_dir
	rss_runs:      rss_runs
	settle_ms:     settle_ms
	ipc_warmup:    ipc_warmup
	ipc_iters:     ipc_iters
	skip_bundle:   skip_bundle
) or {
	eprintln('bench_dez.vsh: ${err}')
	exit(1)
}

text := benchlib.encode_pretty_json(report)
println(text)

if json_out != '' {
	benchlib.write_text_file(json_out, text + '\n') or {
		eprintln('bench_dez.vsh: failed to write ${json_out}: ${err}')
		exit(1)
	}
}

if md_out != '' {
	benchlib.write_text_file(md_out, benchlib.render_dez_comparison_markdown(report)) or {
		eprintln('bench_dez.vsh: failed to write ${md_out}: ${err}')
		exit(1)
	}
}
