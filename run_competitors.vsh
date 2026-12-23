#!/usr/bin/env -S v run

import benchlib
import os

parsed := benchlib.parse_cli_args(os.args[1..], ['--probe-only', '--build'], [])

report := benchlib.run_competitors(
	frameworks: parsed.get_all('--framework')
	probe_only: parsed.has_bool('--probe-only')
	build:      parsed.has_bool('--build')
	runs:       parsed.get_int('--runs', 5)
	cold_runs:  parsed.get_int('--cold-runs', 1)
	warmup:     parsed.get_int('--warmup', 1)
	rss_runs:   parsed.get_int('--rss-runs', 3)
	vulpi_dir:  parsed.get_str('--vulpi-dir', '')
)

text := benchlib.encode_pretty_json(report)
println(text)

json_out := parsed.get_str('--json-out', '')
if json_out != '' {
	benchlib.write_text_file(json_out, text + '\n') or {
		eprintln('run_competitors.vsh: failed to write ${json_out}: ${err}')
		exit(1)
	}
}

md_out := parsed.get_str('--md-out', '')
if md_out != '' {
	benchlib.write_text_file(md_out, benchlib.render_competitors_markdown(report)) or {
		eprintln('run_competitors.vsh: failed to write ${md_out}: ${err}')
		exit(1)
	}
}
