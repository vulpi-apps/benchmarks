#!/usr/bin/env -S v run

import benchlib

default_json := join_path(benchlib.repo_root, 'results', 'head_to_head.json')
default_md := join_path(benchlib.repo_root, 'results', 'head_to_head.md')

mut fp := benchlib.new_script_flag_parser(arguments(), 'run_head_to_head.vsh', 'Run desktop head-to-head comparison across Vulpi, Tauri, and Electron.',
	'[options]')
frameworks := fp.string_multi('framework', 0, 'Target framework to run (repeatable)')
vulpi_dir := fp.string('vulpi-dir', 0, '', 'Path to vulpi repository checkout')
examples_dir := fp.string('examples-dir', 0, '', 'Path to vulpi examples checkout')
vulpi_bin := fp.string('vulpi-bin', 0, '', 'Prebuilt Vulpi studio binary path')
rss_runs := fp.int('rss-runs', 0, 3, 'Settled memory measurement runs (default: 3)')
settle_ms := fp.int('settle-ms', 0, 3000, 'GUI settle delay in ms (default: 3000)')
reuse_electron := fp.bool('reuse-electron', 0, false, 'Reuse existing Electron build artifacts')
json_out := fp.string('json-out', 0, default_json, 'Write JSON output to path')
md_out := fp.string('md-out', 0, default_md, 'Write Markdown summary to path')
benchlib.finalize_flags(mut fp)

report := benchlib.run_head_to_head(
	frameworks:     frameworks
	vulpi_dir:      vulpi_dir
	examples_dir:   examples_dir
	vulpi_bin:      vulpi_bin
	rss_runs:       rss_runs
	settle_ms:      settle_ms
	reuse_electron: reuse_electron
) or {
	eprintln('run_head_to_head.vsh: ${err}')
	exit(1)
}

text := benchlib.encode_pretty_json(report)
println(text)

if json_out != '' {
	benchlib.write_text_file(json_out, text + '\n') or {
		eprintln('run_head_to_head.vsh: failed to write ${json_out}: ${err}')
		exit(1)
	}
}

if md_out != '' {
	benchlib.write_text_file(md_out, benchlib.render_head_to_head_markdown(report)) or {
		eprintln('run_head_to_head.vsh: failed to write ${md_out}: ${err}')
		exit(1)
	}
}
