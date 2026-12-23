#!/usr/bin/env -S v run

import benchlib
import os

parsed := benchlib.parse_cli_args(os.args[1..], ['--skip-bundle'], [])

default_json := os.join_path(benchlib.repo_root, 'results', 'dez_comparison.json')
default_md := os.join_path(benchlib.repo_root, 'results', 'dez_comparison.md')

report := benchlib.run_dez_comparison(
	tauri_dir:     parsed.get_str('--tauri-dir', '')
	vulpi_dez_dir: parsed.get_str('--vulpi-dez-dir', '')
	vulpi_dir:     parsed.get_str('--vulpi-dir', '')
	rss_runs:      parsed.get_int('--rss-runs', 3)
	settle_ms:     parsed.get_int('--settle-ms', 3000)
	ipc_warmup:    parsed.get_int('--ipc-warmup', 20)
	ipc_iters:     parsed.get_int('--ipc-iters', 200)
	skip_bundle:   parsed.has_bool('--skip-bundle')
) or {
	eprintln('bench_dez.vsh: ${err}')
	exit(1)
}

text := benchlib.encode_pretty_json(report)
println(text)

json_out := parsed.get_str('--json-out', default_json)
if json_out != '' {
	benchlib.write_text_file(json_out, text + '\n') or {
		eprintln('bench_dez.vsh: failed to write ${json_out}: ${err}')
		exit(1)
	}
}

md_out := parsed.get_str('--md-out', default_md)
if md_out != '' {
	benchlib.write_text_file(md_out, benchlib.render_dez_comparison_markdown(report)) or {
		eprintln('bench_dez.vsh: failed to write ${md_out}: ${err}')
		exit(1)
	}
}
