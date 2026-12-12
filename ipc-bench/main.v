// ipc-bench measures Vulpi IPC dispatch latency and throughput.
//
// It benchmarks, in-process and headless:
//   - vulpi.ipc Router.dispatch to a registered echo handler
//   - vulpi.runtime App.dispatch_command to a registered echo handler
//
// Each scenario runs a warmup phase, then a timed phase of at least
// 10,000 iterations (default 50,000). The result is printed as JSON
// (and optionally written to a file) so `results/` can record it
// without hand edits. This measures in-process dispatch only: it does
// not cross a webview bridge, process boundary, or serialisation layer.
module main

import os
import time
import vulpi.ipc
import vulpi.runtime

const default_iterations = 50000
const default_warmup = 5000

// Scenario is one measured dispatch loop.
struct Scenario {
	name           string
	iterations     int
	elapsed_ms     f64
	ops_per_sec    f64
	ns_per_op      f64
	checksum       i64
	expected_check i64
}

// json_escape escapes a string for embedding in a JSON string literal.
fn json_escape(s string) string {
	return s.replace('\\', '\\\\').replace('"', '\\"').replace('\n', '\\n').replace('\r', '\\r').replace('\t', '\\t')
}

// v_version returns the V toolchain version from the runtime, or
// 'unknown' when `v` is not on PATH.
fn v_version() string {
	res := os.exec(['v', 'version'])
	if res.exit_code == 0 && res.output.trim_space().len > 0 {
		return res.output.trim_space()
	}
	return 'unknown'
}

// fmt_fixed formats f with the given decimals without exponent notation.
fn fmt_fixed(f f64, decimals int) string {
	mut scale := i64(1)
	for _ in 0 .. decimals {
		scale *= 10
	}
	scaled := i64(f * f64(scale) + 0.5)
	if decimals == 0 {
		return '${scaled}'
	}
	frac := scaled % scale
	mut frac_str := '${frac}'
	for frac_str.len < decimals {
		frac_str = '0' + frac_str
	}
	return '${scaled / scale}.${frac_str}'
}

// parse_iterations reads --iterations / --warmup from os.args.
fn parse_flag(args []string, name string, fallback int) int {
	for i, arg in args {
		if arg == name && i + 1 < args.len {
			return args[i + 1].int()
		}
		if arg.starts_with('${name}=') {
			return arg.all_after('=').int()
		}
	}
	return fallback
}

// echo_checksum is the checksum every iteration must contribute: the
// echo result for payload `ping` is `echo:ping` in both scenarios.
fn echo_checksum(result string) i64 {
	mut sum := i64(0)
	for b in result.bytes() {
		sum += b
	}
	return sum
}

fn bench_ipc(iterations int, warmup int) Scenario {
	mut router := ipc.new_router()
	router.register('bench.echo', fn (msg ipc.Message) !string {
		return 'echo:${msg.payload}'
	})
	msg := ipc.new_message('bench-1', 'bench.echo', 'ping')
	expected_one := echo_checksum('echo:ping')
	mut warm_check := i64(0)
	for _ in 0 .. warmup {
		warm_check += echo_checksum(router.dispatch(msg) or { panic(err) })
	}
	if warm_check != expected_one * warmup {
		panic('ipc-bench: ipc warmup checksum mismatch')
	}
	mut checksum := i64(0)
	sw := time.new_stopwatch()
	for _ in 0 .. iterations {
		checksum += echo_checksum(router.dispatch(msg) or { panic(err) })
	}
	elapsed := sw.elapsed()
	elapsed_ms := f64(elapsed) / f64(time.millisecond)
	return Scenario{
		name:           'ipc_router_dispatch'
		iterations:     iterations
		elapsed_ms:     elapsed_ms
		ops_per_sec:    f64(iterations) * 1000.0 / elapsed_ms
		ns_per_op:      f64(elapsed) / f64(iterations)
		checksum:       checksum
		expected_check: expected_one * iterations
	}
}

fn bench_runtime(iterations int, warmup int) Scenario {
	mut backend := runtime.MockBackend{}
	mut app := runtime.new_app(runtime.AppConfig{
		name:   'Vulpi IPC Bench'
		title:  'Vulpi IPC Bench'
		width:  800
		height: 600
	}, backend) or { panic(err) }
	app.register_command_handler('bench.echo', fn (arg string) !string {
		return 'echo:${arg}'
	}) or { panic(err) }
	app.run() or { panic(err) }
	expected_one := echo_checksum('echo:ping')
	mut warm_check := i64(0)
	for _ in 0 .. warmup {
		warm_check += echo_checksum(app.dispatch_command('bench.echo', 'ping') or { panic(err) })
	}
	if warm_check != expected_one * warmup {
		panic('ipc-bench: runtime warmup checksum mismatch')
	}
	mut checksum := i64(0)
	sw := time.new_stopwatch()
	for _ in 0 .. iterations {
		checksum += echo_checksum(app.dispatch_command('bench.echo', 'ping') or {
			panic(err)
		})
	}
	elapsed := sw.elapsed()
	app.shutdown() or { panic(err) }
	elapsed_ms := f64(elapsed) / f64(time.millisecond)
	return Scenario{
		name:           'runtime_dispatch_command'
		iterations:     iterations
		elapsed_ms:     elapsed_ms
		ops_per_sec:    f64(iterations) * 1000.0 / elapsed_ms
		ns_per_op:      f64(elapsed) / f64(iterations)
		checksum:       checksum
		expected_check: expected_one * iterations
	}
}

fn main() {
	iterations := parse_flag(os.args, '--iterations', default_iterations)
	warmup := parse_flag(os.args, '--warmup', default_warmup)
	output := parse_flag_str(os.args, '--output')
	if iterations < 10000 {
		eprintln('ipc-bench: --iterations must be at least 10000, got ${iterations}')
		exit(2)
	}
	if warmup < 0 {
		eprintln('ipc-bench: --warmup must not be negative, got ${warmup}')
		exit(2)
	}
	scenarios := [bench_ipc(iterations, warmup), bench_runtime(iterations, warmup)]
	for s in scenarios {
		if s.checksum != s.expected_check {
			eprintln('ipc-bench: ${s.name} checksum mismatch: got ${s.checksum}, want ${s.expected_check}')
			exit(1)
		}
	}
	mut total_iterations := 0
	mut total_ms := 0.0
	for s in scenarios {
		total_iterations += s.iterations
		total_ms += s.elapsed_ms
	}
	uname := os.uname()
	mut scenario_json := []string{}
	for s in scenarios {
		scenario_json << '    {"name": "${s.name}", "iterations": ${s.iterations}, "elapsed_ms": ${fmt_fixed(s.elapsed_ms, 3)}, "ops_per_sec": ${fmt_fixed(s.ops_per_sec, 1)}, "ns_per_op": ${fmt_fixed(s.ns_per_op, 1)}, "checksum": ${s.checksum}}'
	}
	text := '{\n' +
		'  "schema_version": "3.0.0",\n' +
		'  "label": "vulpi-ipc-dispatch",\n' +
		'  "benchmark": "vulpi ipc router / runtime command dispatch (in-process, headless)",\n' +
		'  "iterations": ${total_iterations},\n' +
		'  "iterations_per_scenario": ${iterations},\n' +
		'  "warmup_iterations_per_scenario": ${warmup},\n' +
		'  "elapsed_ms": ${fmt_fixed(total_ms, 3)},\n' +
		'  "ops_per_sec": ${fmt_fixed(f64(total_iterations) * 1000.0 / total_ms, 1)},\n' +
		'  "scenarios": [\n${scenario_json.join(',\n')}\n  ],\n' +
		'  "environment": {\n' +
		'    "os": "${json_escape(uname.sysname)}",\n' +
		'    "os_release": "${json_escape(uname.release)}",\n' +
		'    "arch": "${json_escape(uname.machine)}",\n' +
		'    "hostname": "${json_escape(os.hostname() or { 'unknown' })}",\n' +
		'    "v_version": "${json_escape(v_version())}"\n' +
		'  },\n' +
		'  "notes": [\n' +
		'    "In-process dispatch only: no webview bridge, process boundary, or serialisation is crossed.",\n' +
		'    "Single-machine baseline; not a comparison with any other framework."\n' +
		'  ]\n' +
		'}\n'
	print(text)
	if output.len > 0 {
		os.write_file(output, text) or { panic(err) }
	}
}

// parse_flag_str reads a string flag such as --output from args.
fn parse_flag_str(args []string, name string) string {
	for i, arg in args {
		if arg == name && i + 1 < args.len {
			return args[i + 1]
		}
		if arg.starts_with('${name}=') {
			return arg.all_after('=')
		}
	}
	return ''
}
