#!/usr/bin/env -S v run

import benchlib
import math

default_plat := $if macos { 'ios' } $else { 'android' }

mut fp := benchlib.new_script_flag_parser(arguments(), 'run_mobile_benchmarks.vsh',
	'Build and benchmark mobile cross-platform frameworks on Android and iOS.', '[options]')
platform_name := fp.string('platform', 0, default_plat, 'Target mobile platform: android or ios')
framework_flags := fp.string_multi('frameworks', 0, 'Target framework(s), repeatable or comma-separated')
samples := fp.int('samples', 0, 3, 'Number of samples per benchmark (default: 3)')
vulpi_dir := fp.string('vulpi-dir', 0, '', 'Path to vulpi repository checkout')
vulpi_bin := fp.string('vulpi-bin', 0, '', 'Prebuilt vulpi CLI binary path')
probe_only := fp.bool('probe-only', 0, false, 'Only probe SDK/toolchain availability')
work_dir := fp.string('work-dir', 0, '', 'Working directory for mobile build artifacts')
out_path := fp.string('output', 0, '', 'Output JSON path (required)')
md_out := fp.string('md-out', 0, '', 'Optional Markdown output path')
extra_frameworks, _ := benchlib.finalize_flags(mut fp)

if platform_name !in benchlib.mobile_valid_platforms {
	eprintln('error: invalid --platform ${platform_name}; expected android or ios')
	exit(2)
}

if out_path == '' {
	eprintln('error: --output is required')
	exit(2)
}

mut frameworks := []string{}
mut raw_frameworks := framework_flags.clone()
raw_frameworks << extra_frameworks
for item in raw_frameworks {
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
	samples:       math.max(1, samples)
	vulpi_dir:     vulpi_dir
	vulpi_bin:     vulpi_bin
	probe_only:    probe_only
	work_dir:      work_dir
) or {
	eprintln('run_mobile_benchmarks.vsh: ${err}')
	exit(1)
}

benchlib.write_json_file(out_path, report) or {
	eprintln('run_mobile_benchmarks.vsh: failed to write ${out_path}: ${err}')
	exit(1)
}

if md_out != '' {
	benchlib.write_text_file(md_out, benchlib.render_mobile_platform_markdown(report)) or {
		eprintln('run_mobile_benchmarks.vsh: failed to write ${md_out}: ${err}')
		exit(1)
	}
}
println('Wrote mobile benchmark report (${platform_name}) to ${out_path}')
