#!/usr/bin/env -S v run

import benchlib
import x.json2

mut fp := benchlib.new_script_flag_parser(arguments(), 'gui_bench.vsh', 'Measure real first-present latency and settled process-tree PSS/RSS of a GUI binary.',
	'<binary> [options] [-- arg...]')
runs := fp.int('runs', 0, 10, 'Measured warm GUI runs (default: 10)')
cold_runs := fp.int('cold-runs', 0, 3, 'Measured cold GUI runs (default: 3)')
idle_seconds := fp.float('idle-seconds', 0, 30.0, 'Idle settle duration in seconds (default: 30.0)')
stable_ms := fp.int('stable-ms', 0, 500, 'CPU stability window in ms (default: 500)')
display_server := fp.string('display-server', 0, 'x11', 'Display server: x11 or wayland (default: x11)')
ipc_cmd_str := fp.string('ipc-cmd', 0, '', 'Optional IPC subcommand to benchmark')
label := fp.string('label', 0, '', 'Override target label')
out_path := fp.string('output', 0, '', 'Write JSON report to path')
positionals, extra_args := benchlib.finalize_flags(mut fp)

if positionals.len == 0 {
	eprintln(fp.usage())
	exit(2)
}

binary := real_path(positionals[0])
if !is_file(binary) || !is_executable(binary) {
	eprintln('error: binary not executable: ${binary}')
	exit(2)
}

if display_server !in ['x11', 'wayland'] {
	eprintln('error: invalid --display-server ${display_server}; expected x11 or wayland')
	exit(2)
}

ipc_cmd := if ipc_cmd_str != '' { benchlib.split_shell_words(ipc_cmd_str) } else { []string{} }

report := benchlib.run_gui_benchmark(binary, extra_args,
	runs:           runs
	cold_runs:      cold_runs
	idle_seconds:   idle_seconds
	stable_for_s:   f64(stable_ms) / 1000.0
	display_server: display_server
	label:          label
	ipc_cmd:        ipc_cmd
)

text := benchlib.encode_pretty_json(report)
println(text)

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
