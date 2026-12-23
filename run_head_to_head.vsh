#!/usr/bin/env -S v run

import benchlib
import os

parsed := benchlib.parse_cli_args(os.args[1..], ['--reuse-electron'], [])

default_json := os.join_path(benchlib.repo_root, 'results', 'head_to_head.json')
default_md := os.join_path(benchlib.repo_root, 'results', 'head_to_head.md')

report := benchlib.run_head_to_head(
	frameworks:     parsed.get_all('--framework')
	vulpi_dir:      parsed.get_str('--vulpi-dir', '')
	examples_dir:   parsed.get_str('--examples-dir', '')
	vulpi_bin:      parsed.get_str('--vulpi-bin', '')
	rss_runs:       parsed.get_int('--rss-runs', 3)
	settle_ms:      parsed.get_int('--settle-ms', 3000)
	reuse_electron: parsed.has_bool('--reuse-electron')
) or {
	eprintln('run_head_to_head.vsh: ${err}')
	exit(1)
}

text := benchlib.encode_pretty_json(report)
println(text)

json_out := parsed.get_str('--json-out', default_json)
if json_out != '' {
	benchlib.write_text_file(json_out, text + '\n') or {
		eprintln('run_head_to_head.vsh: failed to write ${json_out}: ${err}')
		exit(1)
	}
}

md_out := parsed.get_str('--md-out', default_md)
if md_out != '' {
	benchlib.write_text_file(md_out, benchlib.render_head_to_head_markdown(report)) or {
		eprintln('run_head_to_head.vsh: failed to write ${md_out}: ${err}')
		exit(1)
	}
}
