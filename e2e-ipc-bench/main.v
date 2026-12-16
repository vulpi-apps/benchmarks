// e2e-ipc-bench measures real end-to-end webview IPC round-trip latency (RTT)
// across `window.__vulpi__.invoke` -> native system webview -> `vulpi.ipc.Router`
// -> native eval response -> JS Promise resolution.
//
// Because WebKitGTK clamps `performance.now()` to 1 ms against timing
// side-channels, each sample batch executes `batch_size` (default 100)
// sequential `await window.__vulpi__.invoke('bench.ping', 'ping')` calls
// bracketed by V's monotonic nanosecond stopwatch (`bench.batch_start` /
// `bench.batch_end`). Requires a live display (X11/Wayland/Xvfb).
module main

import math
import os
import time
import vulpi.capabilities
import vulpi.ipc
import vulpi.runtime
import vulpi.webview

const bench_window = 'main'
const bench_origin = 'vulpi://app'
const default_batches = 50
const default_batch_size = 100
const default_warmup = 100

fn parse_flag_int(args []string, name string, fallback int) int {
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

fn json_escape(s string) string {
	return s.replace('\\', '\\\\').replace('"', '\\"').replace('\n', '\\n').replace('\r', '\\r').replace('\t', '\\t')
}

fn fmt3(v f64) string {
	scaled := i64(math.round(v * 1000.0))
	whole := scaled / 1000
	frac := math.abs(scaled % 1000)
	return '${whole}.${frac:03}'
}

fn fmt1(v f64) string {
	scaled := i64(math.round(v * 10.0))
	whole := scaled / 10
	frac := math.abs(scaled % 10)
	return '${whole}.${frac}'
}

fn percentile_sorted(sorted []f64, pct int) f64 {
	if sorted.len == 0 {
		return 0.0
	}
	k := int(math.ceil(f64(sorted.len * pct) / 100.0))
	idx := if k < 1 { 0 } else if k > sorted.len { sorted.len - 1 } else { k - 1 }
	return sorted[idx]
}

struct BenchState {
mut:
	sw              time.StopWatch = time.new_stopwatch()
	batch_start_ns  i64
	batches         int
	batch_size      int
	warmup          int
	output          string
	batch_rtt_us    []f64
	total_start_ns  i64
	total_end_ns    i64
}

fn build_html() string {
	return '<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>Vulpi E2E IPC Bench</title>
</head>
<body>
<h1>Vulpi E2E IPC Benchmark</h1>
<pre id="status">Running...</pre>
<script src="/bench.js"></script>
</body>
</html>'
}

fn build_script(batches int, batch_size int, warmup int) string {
	return 'window.addEventListener("load", async () => {
  const warmup = ${warmup};
  const batches = ${batches};
  const batchSize = ${batch_size};
  const statusEl = document.getElementById("status");
  try {
    for (let i = 0; i < warmup; i++) {
      const r = await window.__vulpi__.invoke("bench.ping", "ping");
      if (r !== "pong:ping") throw new Error("warmup mismatch: " + r);
    }
    for (let b = 0; b < batches; b++) {
      await window.__vulpi__.invoke("bench.batch_start", String(b));
      for (let i = 0; i < batchSize; i++) {
        const r = await window.__vulpi__.invoke("bench.ping", "ping");
        if (r !== "pong:ping") throw new Error("reply mismatch: " + r);
      }
      await window.__vulpi__.invoke("bench.batch_end", String(b));
    }
    statusEl.textContent = "Done (" + (batches * batchSize) + " round-trips)";
    await window.__vulpi__.invoke("bench.complete", "ok");
  } catch (err) {
    statusEl.textContent = "ERROR: " + err.message;
    await window.__vulpi__.invoke("bench.complete", "error:" + String(err));
  }
});'
}

fn format_report(state &BenchState) string {
	mut sorted := state.batch_rtt_us.clone()
	sorted.sort()
	n := sorted.len
	min_us := if n > 0 { sorted[0] } else { 0.0 }
	max_us := if n > 0 { sorted[n - 1] } else { 0.0 }
	med_us := if n == 0 {
		0.0
	} else if n % 2 == 1 {
		sorted[n / 2]
	} else {
		(sorted[n / 2 - 1] + sorted[n / 2]) / 2.0
	}
	p95_us := percentile_sorted(sorted, 95)
	p99_us := percentile_sorted(sorted, 99)
	mut sum := 0.0
	for x in state.batch_rtt_us {
		sum += x
	}
	mean_us := if n > 0 { sum / f64(n) } else { 0.0 }
	mut var_sum := 0.0
	for x in state.batch_rtt_us {
		d := x - mean_us
		var_sum += d * d
	}
	stdev_us := if n > 1 { math.sqrt(var_sum / f64(n - 1)) } else { 0.0 }

	total_calls := state.batches * state.batch_size
	total_ms := f64(state.total_end_ns - state.total_start_ns) / 1_000_000.0
	ops_per_sec := if total_ms > 0 { f64(total_calls) * 1000.0 / total_ms } else { 0.0 }

	mut sample_strs := []string{cap: state.batch_rtt_us.len}
	for s in state.batch_rtt_us {
		sample_strs << fmt3(s)
	}
	uname := os.uname()
	return '{\n' +
		'  "schema_version": "3.0.0",\n' +
		'  "label": "vulpi-e2e-webview-ipc",\n' +
		'  "benchmark": "end-to-end webview window.__vulpi__.invoke -> native ipc.Router -> Promise resolve",\n' +
		'  "batches": ${state.batches},\n' +
		'  "batch_size": ${state.batch_size},\n' +
		'  "iterations": ${total_calls},\n' +
		'  "warmup_iterations": ${state.warmup},\n' +
		'  "elapsed_ms": ${fmt3(total_ms)},\n' +
		'  "ops_per_sec": ${fmt1(ops_per_sec)},\n' +
		'  "rtt_us": {\n' +
		'    "n": ${n},\n' +
		'    "unit": "us_per_round_trip_batch_mean",\n' +
		'    "min_us": ${fmt3(min_us)},\n' +
		'    "p50_us": ${fmt3(med_us)},\n' +
		'    "median_us": ${fmt3(med_us)},\n' +
		'    "p95_us": ${fmt3(p95_us)},\n' +
		'    "p99_us": ${fmt3(p99_us)},\n' +
		'    "max_us": ${fmt3(max_us)},\n' +
		'    "mean_us": ${fmt3(mean_us)},\n' +
		'    "stdev_us": ${fmt3(stdev_us)},\n' +
		'    "samples_us": [${sample_strs.join(', ')}]\n' +
		'  },\n' +
		'  "environment": {\n' +
		'    "os": "${json_escape(uname.sysname)}",\n' +
		'    "os_release": "${json_escape(uname.release)}",\n' +
		'    "arch": "${json_escape(uname.machine)}",\n' +
		'    "hostname": "${json_escape(os.hostname() or { 'unknown' })}"\n' +
		'  },\n' +
		'  "notes": [\n' +
		'    "Each sample is the monotonic-nanosecond mean RTT of ${state.batch_size} sequential await window.__vulpi__.invoke() calls across live OS webview.",\n' +
		'    "Batching avoids WebKitGTK 1 ms performance.now() timer clamping while preserving true browser<->native round-trip cost."\n' +
		'  ]\n' +
		'}'
}

fn main() {
	batches := parse_flag_int(os.args, '--batches', default_batches)
	batch_size := parse_flag_int(os.args, '--batch-size', default_batch_size)
	warmup := parse_flag_int(os.args, '--warmup', default_warmup)
	output := parse_flag_str(os.args, '--output')
	if batches < 5 || batch_size < 10 {
		eprintln('e2e-ipc-bench: --batches must be >= 5 and --batch-size >= 10')
		exit(2)
	}
	if !webview.has_display() {
		eprintln('e2e-ipc-bench: no display available (DISPLAY/WAYLAND_DISPLAY unset)')
		exit(3)
	}

	mut state := &BenchState{
		batches:    batches
		batch_size: batch_size
		warmup:     warmup
		output:     output
	}

	mut wb := runtime.new_webview_backend(runtime.WebviewBackendConfig{
		window_name:                bench_window
		url:                        '${bench_origin}/index.html'
		visible:                    true
		exit_on_last_window_closed: true
		assets:                     {
			'index.html': build_html().bytes()
			'bench.js':   build_script(batches, batch_size, warmup).bytes()
		}
	}) or { panic(err) }

	mut app := runtime.new_app(runtime.AppConfig{
		name:   'Vulpi E2E IPC Bench'
		title:  'Vulpi E2E IPC Bench'
		width:  800
		height: 600
	}, wb) or { panic(err) }

	for cmd in ['bench.ping', 'bench.batch_start', 'bench.batch_end', 'bench.complete'] {
		wb.grant_capability(capabilities.Capability{
			window:  bench_window
			command: cmd
			scopes:  [bench_origin]
		})
	}
	wb.register_command('bench.ping', fn (msg ipc.Message) !string {
		return 'pong:${msg.payload}'
	})
	wb.register_command('bench.batch_start', fn [mut state] (msg ipc.Message) !string {
		now_ns := state.sw.elapsed().nanoseconds()
		if state.total_start_ns == 0 {
			state.total_start_ns = now_ns
		}
		state.batch_start_ns = now_ns
		return 'ok'
	})
	wb.register_command('bench.batch_end', fn [mut state] (msg ipc.Message) !string {
		now_ns := state.sw.elapsed().nanoseconds()
		state.total_end_ns = now_ns
		dt_ns := now_ns - state.batch_start_ns
		state.batch_rtt_us << f64(dt_ns) / (1000.0 * f64(state.batch_size))
		return 'ok'
	})
	wb.register_command('bench.complete', fn [mut state, mut wb] (msg ipc.Message) !string {
		if msg.payload.starts_with('error:') {
			eprintln('e2e-ipc-bench: JS error: ${msg.payload}')
			webview.dispatch_main(fn [mut wb] () {
				wb.destroy_window(1) or {}
			}) or {}
			return 'error'
		}
		text := format_report(state)
		println(text)
		if state.output.len > 0 {
			os.write_file(state.output, text + '\n') or {
				eprintln('e2e-ipc-bench: failed writing ${state.output}: ${err.msg()}')
			}
		}
		webview.dispatch_main(fn [mut wb] () {
			wb.destroy_window(1) or {}
		}) or {}
		return 'ok'
	})

	app.run() or { panic(err) }
	wb.run() or { panic(err) }
}
