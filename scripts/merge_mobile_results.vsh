#!/usr/bin/env -S v run

import benchlib
import x.json2

fn read_json_map(path string) !map[string]json2.Any {
	txt := read_file(path)!
	dec := json2.decode[json2.Any](txt)!
	return dec.as_map()
}

default_out := join_path(benchlib.repo_root, 'results', 'mobile_head_to_head.json')

mut fp := benchlib.new_script_flag_parser(arguments(), 'merge_mobile_results.vsh',
	'Merge Android and iOS mobile benchmark JSON reports into mobile_head_to_head.json.',
	'[options]')
android_path := fp.string('android', 0, '', 'Path to Android benchmark JSON')
ios_path := fp.string('ios', 0, '', 'Path to iOS benchmark JSON')
existing_file := fp.string('existing', 0, '', 'Optional existing merged JSON to preserve prior platforms')
output_path := fp.string('output', 0, default_out, 'Output merged JSON path')
md_out := fp.string('md-out', 0, '', 'Optional Markdown output path')
benchlib.finalize_flags(mut fp)

if android_path == '' && ios_path == '' {
	eprintln('error: at least one of --android or --ios is required')
	exit(2)
}

android_data := if android_path != '' {
	?map[string]json2.Any(read_json_map(android_path) or {
		eprintln('merge_mobile_results.vsh: failed to load ${android_path}: ${err}')
		exit(1)
	})
} else {
	none
}

ios_data := if ios_path != '' {
	?map[string]json2.Any(read_json_map(ios_path) or {
		eprintln('merge_mobile_results.vsh: failed to load ${ios_path}: ${err}')
		exit(1)
	})
} else {
	none
}

existing_data := if existing_file != '' && is_file(existing_file) {
	?map[string]json2.Any(read_json_map(existing_file) or {
		eprintln('merge_mobile_results.vsh: failed to load ${existing_file}: ${err}')
		exit(1)
	})
} else {
	none
}

merged := benchlib.merge_mobile_reports(android_data, ios_data, existing_data, environ()) or {
	eprintln('merge_mobile_results.vsh: ${err}')
	exit(1)
}

benchlib.write_json_file(output_path, merged) or {
	eprintln('merge_mobile_results.vsh: failed to write ${output_path}: ${err}')
	exit(1)
}

if md_out != '' {
	benchlib.write_text_file(md_out, benchlib.render_mobile_head_to_head_markdown(merged)) or {
		eprintln('merge_mobile_results.vsh: failed to write ${md_out}: ${err}')
		exit(1)
	}
}
println('Wrote merged mobile benchmark report to ${output_path}')
