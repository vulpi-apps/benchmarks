#!/usr/bin/env -S v run

import benchlib
import math
import os

parsed := benchlib.parse_cli_args(os.args[1..], ['--probe-only'], ['--frameworks'])

default_plat := $if macos { 'ios' } $else { 'android' }
platform_name := parsed.get_str('--platform', default_plat)
if platform_name !in benchlib.mobile_valid_platforms {
	eprintln('error: invalid --platform ${platform_name}; expected android or ios')
	exit(2)
}

out_path := parsed.get_str('--output', '')
if out_path == '' {
	eprintln('error: --output is required')
	exit(2)
}

mut frameworks := []string{}
for item in parsed.get_all('--frameworks') {
	for part in item.split(',') {
		p := part.trim_space()
		if p != '' {
			frameworks << p
		}
	}
}

report := benchlib.run_mobile_benchmarks(
	platform_name: platform_name
	frameworks:    frameworks
	samples:       math.max(1, parsed.get_int('--samples', 3))
	vulpi_dir:     parsed.get_str('--vulpi-dir', '')
	vulpi_bin:     parsed.get_str('--vulpi-bin', '')
	probe_only:    parsed.has_bool('--probe-only')
	work_dir:      parsed.get_str('--work-dir', '')
) or {
	eprintln('run_mobile_benchmarks.vsh: ${err}')
	exit(1)
}

benchlib.write_json_file(out_path, report) or {
	eprintln('run_mobile_benchmarks.vsh: failed to write ${out_path}: ${err}')
	exit(1)
}

md_out := parsed.get_str('--md-out', '')
if md_out != '' {
	benchlib.write_text_file(md_out, benchlib.render_mobile_platform_markdown(report)) or {
		eprintln('run_mobile_benchmarks.vsh: failed to write ${md_out}: ${err}')
		exit(1)
	}
}
println('Wrote mobile benchmark report (${platform_name}) to ${out_path}')
