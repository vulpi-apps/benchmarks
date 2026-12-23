#!/usr/bin/env -S v run

import benchlib
import x.json2

fn load_json_map(path string) !map[string]json2.Any {
	txt := read_file(path)!
	dec := json2.decode[json2.Any](txt)!
	return dec.as_map()
}

default_latest := join_path(benchlib.repo_root, 'results', 'latest.json')
default_md := join_path(benchlib.repo_root, 'BENCHMARKS.md')

mut fp := benchlib.new_script_flag_parser(arguments(), 'generate_report.vsh', 'Generate or verify BENCHMARKS.md from benchmark results.',
	'[options]')
latest_path := fp.string('latest-json', 0, default_latest, 'Path to latest.json')
md_path := fp.string('md-out', 0, default_md, 'Path to BENCHMARKS.md')
render_only := fp.bool('render-only', 0, false, 'Render Markdown from existing latest.json')
check_only := fp.bool('check', 0, false, 'Verify BENCHMARKS.md matches latest.json')
benchlib.finalize_flags(mut fp)

if render_only || check_only {
	report := load_json_map(latest_path) or {
		eprintln('generate_report.vsh: failed to load ${latest_path}: ${err}')
		exit(1)
	}
	rendered := benchlib.render_benchmarks_markdown(report, none, none)
	if check_only {
		current := read_file(md_path) or { '' }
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

vulpi_dir := join_path(home_dir(), '.vmodules', 'vulpi')
examples_dir := join_path(dir(benchlib.repo_root), 'examples')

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
