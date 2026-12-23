module benchlib

import strings
import time
import x.json2

fn validate_platform_report(data map[string]json2.Any, expected_platform string) ! {
	sv := (data['schema_version'] or { json2.Any('') }).str()
	if sv != schema_version {
		return error("expected schema_version '${schema_version}', got '${sv}'")
	}
	plat := (data['platform'] or { json2.Any('') }).str()
	if plat != expected_platform {
		return error("expected platform '${expected_platform}', got '${plat}'")
	}
	fws := data['frameworks'] or {
		return error('${expected_platform} report missing frameworks list')
	}
	if fws !is []json2.Any {
		return error('${expected_platform} report missing frameworks list')
	}
	env := data['environment'] or {
		return error('${expected_platform} report missing environment object')
	}
	if env !is map[string]json2.Any {
		return error('${expected_platform} report missing environment object')
	}
}

fn build_platform_block(report ?map[string]json2.Any, platform_name string) map[string]json2.Any {
	runner_os := if platform_name == 'android' { 'ubuntu-24.04' } else { 'macos-26' }
	if rep := report {
		env := (rep['environment'] or { json2.Any(map[string]json2.Any{}) }).as_map()
		gh_meta := if g := env['github_actions'] {
			if g is json2.Null { map[string]json2.Any{} } else { g.as_map() }
		} else {
			map[string]json2.Any{}
		}
		mut run_url := rep['run_url'] or { json2.null }
		if run_url is json2.Null {
			run_url = gh_meta['run_url'] or { json2.null }
		}
		mut run_id := rep['run_id'] or { json2.null }
		if run_id is json2.Null {
			run_id = gh_meta['run_id'] or { json2.null }
		}
		fws := (rep['frameworks'] or { json2.Any([]json2.Any{}) }).as_array()
		mut any_ok := false
		for f_any in fws {
			if (f_any.as_map()['status'] or { json2.Any('') }).str() == 'ok' {
				any_ok = true
				break
			}
		}
		status := if any_ok { 'ok' } else { 'skipped' }
		return {
			'platform':     json2.Any(platform_name)
			'status':       json2.Any(status)
			'skip_reason':  if status == 'ok' {
				json2.null
			} else {
				json2.Any('all ${platform_name} frameworks skipped')
			}
			'generated_at': rep['generated_at'] or { json2.null }
			'runner_os':    json2.Any(runner_os)
			'run_url':      run_url
			'run_id':       run_id
			'environment':  rep['environment'] or { json2.null }
			'frameworks':   rep['frameworks'] or { json2.Any([]json2.Any{}) }
		}
	}
	return {
		'platform':     json2.Any(platform_name)
		'status':       json2.Any('skipped')
		'skip_reason':  json2.Any('no ${platform_name} benchmark artifact provided')
		'generated_at': json2.null
		'runner_os':    json2.Any(runner_os)
		'run_url':      json2.null
		'run_id':       json2.null
		'environment':  json2.null
		'frameworks':   json2.Any([]json2.Any{})
	}
}

// merge_mobile_reports merges Android and iOS Schema 3.0.0 reports into mobile_head_to_head.json.
pub fn merge_mobile_reports(android_report ?map[string]json2.Any, ios_report ?map[string]json2.Any, existing_merged ?map[string]json2.Any, env map[string]string) !map[string]json2.Any {
	existing_plats := if em := existing_merged {
		if pv := em['platforms'] { pv.as_map() } else { map[string]json2.Any{} }
	} else {
		map[string]json2.Any{}
	}

	android_block := if ar := android_report {
		validate_platform_report(ar, 'android')!
		build_platform_block(ar, 'android')
	} else if ex := existing_plats['android'] {
		if ex is map[string]json2.Any {
			ex.as_map()
		} else {
			build_platform_block(none, 'android')
		}
	} else {
		build_platform_block(none, 'android')
	}

	ios_block := if ir := ios_report {
		validate_platform_report(ir, 'ios')!
		build_platform_block(ir, 'ios')
	} else if ex := existing_plats['ios'] {
		if ex is map[string]json2.Any {
			ex.as_map()
		} else {
			build_platform_block(none, 'ios')
		}
	} else {
		build_platform_block(none, 'ios')
	}

	gh_meta := collect_github_actions_metadata(env)
	mut merge_run_url := if g := gh_meta { json2.Any(g.run_url) } else { json2.null }
	if merge_run_url is json2.Null {
		merge_run_url = android_block['run_url'] or { json2.null }
	}
	if merge_run_url is json2.Null {
		merge_run_url = ios_block['run_url'] or { json2.null }
	}

	mut merge_run_id := if g := gh_meta { json2.Any(g.run_id) } else { json2.null }
	if merge_run_id is json2.Null {
		merge_run_id = android_block['run_id'] or { json2.null }
	}
	if merge_run_id is json2.Null {
		merge_run_id = ios_block['run_id'] or { json2.null }
	}

	mut notes := []string{}
	for src_opt in [android_report, ios_report] {
		if src := src_opt {
			if n_any := src['methodology_notes'] {
				for item in n_any.as_array() {
					s := item.str()
					if s !in notes {
						notes << s
					}
				}
			}
		}
	}
	if notes.len == 0 {
		notes = [
			'Android and iOS benchmarks are measured independently on ubuntu-24.04 and macos-26 runners and are never averaged across OSes.',
			"Intermediate build caches are purged after recording each framework's `dev_workspace_bytes`.",
		]
	}
	mut notes_any := []json2.Any{cap: notes.len}
	for n in notes {
		notes_any << json2.Any(n)
	}

	return {
		'schema_version':    json2.Any(schema_version)
		'generated_at':      json2.Any(time.utc().format_rfc3339())
		'run_url':           merge_run_url
		'run_id':            merge_run_id
		'run_urls':          json2.Any({
			'android': android_block['run_url'] or { json2.null }
			'ios':     ios_block['run_url'] or { json2.null }
		})
		'run_ids':           json2.Any({
			'android': android_block['run_id'] or { json2.null }
			'ios':     ios_block['run_id'] or { json2.null }
		})
		'environment':       json2.Any({
			'android': android_block['environment'] or { json2.null }
			'ios':     ios_block['environment'] or { json2.null }
		})
		'platforms':         json2.Any({
			'android': json2.Any(android_block)
			'ios':     json2.Any(ios_block)
		})
		'methodology_notes': json2.Any(notes_any)
	}
}

// render_mobile_head_to_head_markdown renders the merged Android + iOS report as Markdown.
pub fn render_mobile_head_to_head_markdown(merged map[string]json2.Any) string {
	mut lines := [
		'# Mobile Head-to-Head Benchmarks (Android & iOS)',
		'',
		'- **Schema version:** `${(merged['schema_version'] or { json2.Any(schema_version) }).str()}`',
		'- **Generated (UTC):** `${(merged['generated_at'] or { json2.Any('') }).str()}`',
	]
	if ru := merged['run_url'] {
		if ru !is json2.Null && ru.str() != '' {
			lines << '- **Run URL:** ${ru.str()}'
		}
	}

	platforms := (merged['platforms'] or { json2.Any(map[string]json2.Any{}) }).as_map()
	for pair in [
		['android', 'Android (`ubuntu-24.04`)'],
		['ios', 'iOS (`macos-26`)'],
	] {
		plat_key := pair[0]
		title := pair[1]
		block := (platforms[plat_key] or { json2.Any(map[string]json2.Any{}) }).as_map()
		lines << ''
		lines << '## ${title}'
		lines << ''
		if bru := block['run_url'] {
			if bru !is json2.Null && bru.str() != '' {
				lines << '- **GitHub Actions Run:** ${bru.str()}'
			}
		}
		fws := (block['frameworks'] or { json2.Any([]json2.Any{}) }).as_array()
		if fws.len == 0 {
			st := (block['status'] or { json2.Any('skipped') }).str()
			sr := opt_any_str(block, 'skip_reason')
			lines << '- **Status:** `${st}` (${if sr == 'n/a' { 'no results' } else { sr }})'
			continue
		}
		lines << ''
		lines << '| Framework | Status | Clean Build (s) | Incr Rebuild (s) | Artifact Size | Dev Workspace | Cold Launch p50 (ms) | Memory | Notes |'
		lines << '|---|---|---:|---:|---:|---:|---:|---:|---|'
		for fw_any in fws {
			lines << format_mobile_framework_row(fw_any.as_map())
		}
	}

	lines << ''
	lines << '## Methodology Notes'
	lines << ''
	notes := (merged['methodology_notes'] or { json2.Any([]json2.Any{}) }).as_array()
	for note in notes {
		lines << '- ${note.str()}'
	}

	mut sb := strings.new_builder(2048)
	for line in lines {
		sb.write_string(line)
		sb.write_u8(`\n`)
	}
	return sb.str()
}
