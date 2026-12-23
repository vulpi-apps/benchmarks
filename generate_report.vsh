#!/usr/bin/env -S v run

import benchlib
import json2
import os

fn load_json_map(path string) !map[string]json2.Any {
	txt := os.read_file(path)!
	dec := json2.decode[json2.Any](txt)!
	return dec.as_map()
}

parsed := benchlib.parse_cli_args(os.args[1..], ['--render-only', '--check'], [])

latest_path := parsed.get_str('--latest-json', os.join_path(benchlib.repo_root, 'results',
	'latest.json'))
md_path := parsed.get_str('--md-out', os.join_path(benchlib.repo_root, 'BENCHMARKS.md'))

render_only := parsed.has_bool('--render-only')
check_only := parsed.has_bool('--check')

if render_only || check_only {
	report := load_json_map(latest_path) or {
		eprintln('generate_report.vsh: failed to load ${latest_path}: ${err}')
		exit(1)
	}
	rendered := benchlib.render_benchmarks_markdown(report, none, none)
	if check_only {
		current := os.read_file(md_path) or { '' }
		if current != rendered {
			eprintln('BENCHMARKS.md is out of sync with results/latest.json')
			exit(1)
		}
		println('BENCHMARKS.md matches results/latest.json')
		exit(0)
	}
	benchlib.write_text_file(md_path, rendered) or {
		eprintln('generate_report.vsh: failed to write ${md_path}: ${err}')
		exit(1)
	}
	println('Wrote ${md_path}')
	exit(0)
}

vulpi_dir := os.join_path(os.home_dir(), '.vmodules', 'vulpi')
examples_dir := os.join_path(os.dir(benchlib.repo_root), 'examples')

artifacts := [
	benchlib.build_artifact_pair('vulpi-cli', '/tmp/vulpi-cli-v0150', '/tmp/vulpi-cli-v0150-stripped',
		'v -no-parallel -cc gcc -prod -cflags -fno-lto ./vulpi/cmd/vulpi') or {
		eprintln('generate_report.vsh: ${err}')
		exit(1)
	},
	benchlib.build_artifact_pair('vulpi-headless-minimal', '/tmp/vulpi-headless-minimal-v0150',
		'/tmp/vulpi-headless-minimal-v0150-stripped', 'v -no-parallel -cc gcc -prod -cflags -fno-lto ./vulpi/examples/minimal') or {
		eprintln('generate_report.vsh: ${err}')
		exit(1)
	},
	benchlib.build_artifact_pair('examples-minimal', '/tmp/vulpi-ex-minimal-v0150', '/tmp/vulpi-ex-minimal-v0150-stripped',
		'v -no-parallel -cc gcc -prod -cflags -fno-lto examples/minimal') or {
		eprintln('generate_report.vsh: ${err}')
		exit(1)
	},
	benchlib.build_artifact_pair('examples-desktop-notes-studio', '/tmp/vulpi-ex-studio-v0150',
		'/tmp/vulpi-ex-studio-v0150-stripped', 'v -no-parallel -cc gcc -prod -cflags -fno-lto examples/desktop-notes-studio') or {
		eprintln('generate_report.vsh: ${err}')
		exit(1)
	},
]

headless_runs := [
	load_json_map('/tmp/m5-cli.json') or {
		eprintln('generate_report.vsh: ${err}')
		exit(1)
	},
	load_json_map('/tmp/m5-headless-minimal.json') or {
		eprintln('generate_report.vsh: ${err}')
		exit(1)
	},
	load_json_map('/tmp/m5-ex-minimal-smoke.json') or {
		eprintln('generate_report.vsh: ${err}')
		exit(1)
	},
	load_json_map('/tmp/m5-ex-studio-smoke.json') or {
		eprintln('generate_report.vsh: ${err}')
		exit(1)
	},
]

webview_runs := [
	load_json_map('/tmp/m5-ex-minimal-webview.json') or {
		eprintln('generate_report.vsh: ${err}')
		exit(1)
	},
	load_json_map('/tmp/m5-ex-studio-webview.json') or {
		eprintln('generate_report.vsh: ${err}')
		exit(1)
	},
]

ipc_in := load_json_map('/tmp/vulpi-ipc.json') or {
	eprintln('generate_report.vsh: ${err}')
	exit(1)
}
ipc_e2e := load_json_map('/tmp/vulpi-e2e-ipc.json') or {
	eprintln('generate_report.vsh: ${err}')
	exit(1)
}
ipc_bin := load_json_map('/tmp/vulpi-binary-ipc.json') or {
	eprintln('generate_report.vsh: ${err}')
	exit(1)
}
comp_probe := load_json_map('/tmp/m5-competitors.json') or {
	eprintln('generate_report.vsh: ${err}')
	exit(1)
}

report := benchlib.build_latest_report(vulpi_dir, examples_dir, artifacts, headless_runs,
	webview_runs, ipc_in, ipc_e2e, ipc_bin, comp_probe)

benchlib.write_json_file(latest_path, report) or {
	eprintln('generate_report.vsh: ${err}')
	exit(1)
}
benchlib.write_text_file(md_path, benchlib.render_benchmarks_markdown(report, none,
	none)) or {
	eprintln('generate_report.vsh: ${err}')
	exit(1)
}
println('Wrote ${latest_path} and ${md_path}')
