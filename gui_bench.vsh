#!/usr/bin/env -S v run

import benchlib
import json2
import os

parsed := benchlib.parse_cli_args(os.args[1..], [], [])
if parsed.positionals.len == 0 {
	eprintln('usage: v run gui_bench.vsh <binary> [--runs 10] [--cold-runs 3] [--idle-seconds 30.0] [--stable-ms 500] [--display-server x11|wayland] [--ipc-cmd CMD] [--label NAME] [--output PATH] [-- arg...]')
	exit(2)
}

binary := os.real_path(parsed.positionals[0])
if !os.is_file(binary) || !os.is_executable(binary) {
	eprintln('error: binary not executable: ${binary}')
	exit(2)
}

display_server := parsed.get_str('--display-server', 'x11')
if display_server !in ['x11', 'wayland'] {
	eprintln('error: invalid --display-server ${display_server}; expected x11 or wayland')
	exit(2)
}

ipc_cmd_str := parsed.get_str('--ipc-cmd', '')
ipc_cmd := if ipc_cmd_str != '' { benchlib.split_shell_words(ipc_cmd_str) } else { []string{} }

report := benchlib.run_gui_benchmark(binary, parsed.extra_args,
	runs:           parsed.get_int('--runs', 10)
	cold_runs:      parsed.get_int('--cold-runs', 3)
	idle_seconds:   parsed.get_f64('--idle-seconds', 30.0)
	stable_for_s:   f64(parsed.get_int('--stable-ms', 500)) / 1000.0
	display_server: display_server
	label:          parsed.get_str('--label', '')
	ipc_cmd:        ipc_cmd
)

text := benchlib.encode_pretty_json(report)
println(text)

out_path := parsed.get_str('--output', '')
if out_path != '' {
	benchlib.write_text_file(out_path, text + '\n') or {
		eprintln('gui_bench.vsh: failed to write ${out_path}: ${err}')
		exit(1)
	}
}

status := (report['status'] or { json2.Any('') }).str()
if status == 'failed' {
	exit(1)
}
