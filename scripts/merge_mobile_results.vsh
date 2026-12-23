#!/usr/bin/env -S v run

import benchlib
import json2
import os

fn read_json_map(path string) !map[string]json2.Any {
	txt := os.read_file(path)!
	dec := json2.decode[json2.Any](txt)!
	return dec.as_map()
}

parsed := benchlib.parse_cli_args(os.args[1..], [], [])

android_path := parsed.get_str('--android', '')
ios_path := parsed.get_str('--ios', '')
existing_file := parsed.get_str('--existing', '')
output_path := parsed.get_str('--output', os.join_path(benchlib.repo_root, 'results',
	'mobile_head_to_head.json'))
md_out := parsed.get_str('--md-out', '')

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

existing_data := if existing_file != '' && os.is_file(existing_file) {
	?map[string]json2.Any(read_json_map(existing_file) or {
		eprintln('merge_mobile_results.vsh: failed to load ${existing_file}: ${err}')
		exit(1)
	})
} else {
	none
}

merged := benchlib.merge_mobile_reports(android_data, ios_data, existing_data, os.environ()) or {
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
