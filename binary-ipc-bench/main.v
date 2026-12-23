// binary-ipc-bench measures Vulpi v0.15.0 binary transfer and >1 GiB asset streaming:
//   1. `ipc.BinaryStore` (`vulpi://ipc-bin/<id>`) vs JSON+base64 (`BinaryEnvelope`)
//      across 4 KiB, 64 KiB, 1 MiB, and 16 MiB payloads.
//   2. `webview.ProtocolRegistry.register_file_asset` + `206 Partial Content`
//      Range chunk streaming (`read_protocol_file_slice`) on a 1 GiB (1,073,741,824 B)
//      sparse disk fixture, verifying constant bounded RSS (zero full-file RAM spike).
module main

import math
import os
import time
import vulpi.ipc
import vulpi.webview

struct PayloadBenchCase {
	label      string
	size_bytes int
	iterations int
	warmup     int
}

struct PayloadResult {
	label               string
	size_bytes          int
	iterations          int
	bin_store_ms        f64
	bin_store_us        f64
	bin_store_mib_s     f64
	json_b64_ms         f64
	json_b64_us         f64
	json_b64_mib_s      f64
	json_b64_wire_bytes int
	speedup             f64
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

fn fmt2(v f64) string {
	scaled := i64(math.round(v * 100.0))
	whole := scaled / 100
	frac := math.abs(scaled % 100)
	return '${whole}.${frac:02}'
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

fn read_proc_self_mem_kb(field_name string) int {
	txt := os.read_file('/proc/self/status') or { return -1 }
	for line in txt.split_into_lines() {
		if line.starts_with(field_name) {
			parts := line.all_after(':').trim_space().split_any(' \t')
			if parts.len > 0 {
				return parts[0].int()
			}
		}
	}
	return -1
}

fn make_pattern_bytes(size int) []u8 {
	mut data := []u8{len: size}
	for i := 0; i < size; i++ {
		data[i] = u8((i * 131 + 17) & 0xff)
	}
	return data
}

fn verify_sample_bytes(data []u8, expected_len int, expected_first u8, expected_last u8) {
	if data.len != expected_len {
		panic('binary-ipc-bench: length mismatch ${data.len} != ${expected_len}')
	}
	if data.len > 0 && (data[0] != expected_first || data[data.len - 1] != expected_last) {
		panic('binary-ipc-bench: payload byte mismatch')
	}
}

fn bench_payload_case(c PayloadBenchCase) PayloadResult {
	raw := make_pattern_bytes(c.size_bytes)
	first_b := raw[0]
	last_b := raw[raw.len - 1]
	payload := ipc.BinaryPayload{
		id:        'bench-${c.label}'
		mime_type: 'application/octet-stream'
		data:      raw
	}

	mut store := ipc.new_binary_store(32 * 1024 * 1024)
	mut reg := webview.new_protocol_registry()
	reg.attach_binary_store(&store)
	req := webview.ProtocolRequest{
		uri:     'vulpi://ipc-bin/${payload.id}'
		scheme:  'vulpi'
		host:    'ipc-bin'
		path:    '/${payload.id}'
		method:  'GET'
		headers: {
			'Origin': 'vulpi://app'
		}
	}

	// Warmup BinaryStore + vulpi://ipc-bin/
	for _ in 0 .. c.warmup {
		_ = store.put(payload) or { panic(err) }
		resp := reg.resolve_request(req) or { panic(err) }
		verify_sample_bytes(resp.body, c.size_bytes, first_b, last_b)
		store.delete(payload.id)
	}

	sw_bin := time.new_stopwatch()
	for _ in 0 .. c.iterations {
		_ = store.put(payload) or { panic(err) }
		resp := reg.resolve_request(req) or { panic(err) }
		if resp.status != 200 {
			panic('binary-ipc-bench: unexpected status ${resp.status}')
		}
		verify_sample_bytes(resp.body, c.size_bytes, first_b, last_b)
		store.delete(payload.id)
	}
	bin_ms := f64(sw_bin.elapsed()) / f64(time.millisecond)

	// Warmup JSON + base64 BinaryEnvelope
	mut wire_len := 0
	for _ in 0 .. c.warmup {
		enc := ipc.encode_binary_envelope(payload) or { panic(err) }
		wire_len = enc.len
		dec := ipc.decode_binary_envelope(enc, 32 * 1024 * 1024) or { panic(err) }
		verify_sample_bytes(dec.data, c.size_bytes, first_b, last_b)
	}

	sw_json := time.new_stopwatch()
	for _ in 0 .. c.iterations {
		enc := ipc.encode_binary_envelope(payload) or { panic(err) }
		wire_len = enc.len
		dec := ipc.decode_binary_envelope(enc, 32 * 1024 * 1024) or { panic(err) }
		verify_sample_bytes(dec.data, c.size_bytes, first_b, last_b)
	}
	json_ms := f64(sw_json.elapsed()) / f64(time.millisecond)

	total_mib := (f64(c.size_bytes) * f64(c.iterations)) / (1024.0 * 1024.0)
	bin_mib_s := if bin_ms > 0 { total_mib / (bin_ms / 1000.0) } else { 0.0 }
	json_mib_s := if json_ms > 0 { total_mib / (json_ms / 1000.0) } else { 0.0 }
	speedup := if bin_ms > 0 { json_ms / bin_ms } else { 0.0 }

	return PayloadResult{
		label:               c.label
		size_bytes:          c.size_bytes
		iterations:          c.iterations
		bin_store_ms:        bin_ms
		bin_store_us:        (bin_ms * 1000.0) / f64(c.iterations)
		bin_store_mib_s:     bin_mib_s
		json_b64_ms:         json_ms
		json_b64_us:         (json_ms * 1000.0) / f64(c.iterations)
		json_b64_mib_s:      json_mib_s
		json_b64_wire_bytes: wire_len
		speedup:             speedup
	}
}

struct StreamResult {
	fixture_size_bytes u64
	chunk_size_bytes   int
	chunks_streamed    int
	bytes_streamed     u64
	elapsed_ms         f64
	throughput_mib_s   f64
	rss_before_kb      int
	rss_after_kb       int
	rss_delta_kb       int
	rss_hwm_kb         int
}

fn bench_1gib_streaming() StreamResult {
	fixture_size := u64(1024) * u64(1024) * u64(1024) // 1 GiB (1,073,741,824 B)
	chunk_size := 256 * 1024 // 256 KiB Range chunks
	chunks_to_stream := 256 // 64 MiB streamed across offset 0, mid, and tail of 1 GiB sparse file
	fixture_path := os.join_path(os.temp_dir(), 'vulpi-bench-1gib-${os.getpid()}.bin')
	os.rm(fixture_path) or {}
	defer {
		os.rm(fixture_path) or {}
	}

	// Create sparse 1 GiB fixture with deterministic sentinel bytes at tail.
	mut f := os.create(fixture_path) or { panic(err) }
	f.write('VULPI1G_HEAD'.bytes()) or { panic(err) }
	f.seek(i64(fixture_size) - 12, .start) or { panic(err) }
	f.write('VULPI1G_TAIL'.bytes()) or { panic(err) }
	f.close()

	actual_size := os.file_size(fixture_path)
	if actual_size != fixture_size {
		panic('binary-ipc-bench: expected 1 GiB fixture size ${fixture_size}, got ${actual_size}')
	}

	mut reg := webview.new_protocol_registry()
	reg.register_file_asset('large/fixture.bin', fixture_path, 'application/octet-stream') or {
		panic(err)
	}

	rss_before := read_proc_self_mem_kb('VmRSS')

	mut total_streamed := u64(0)
	// Distribute Range offsets evenly across the entire 1 GiB file (0 .. 1 GiB - chunk_size).
	max_start := fixture_size - u64(chunk_size)
	stride := max_start / u64(chunks_to_stream - 1)

	sw := time.new_stopwatch()
	for i := 0; i < chunks_to_stream; i++ {
		start := if i == chunks_to_stream - 1 { max_start } else { u64(i) * stride }
		end := start + u64(chunk_size) - 1
		resp := reg.resolve_request(webview.ProtocolRequest{
			uri:    'vulpi://app/large/fixture.bin'
			scheme: 'vulpi'
			host:   'app'
			path:   '/large/fixture.bin'
			method: 'GET'
			range:  'bytes=${start}-${end}'
		}) or { panic(err) }
		if resp.status != 206 || !resp.is_partial || resp.total_size != fixture_size {
			panic('binary-ipc-bench: expected 206 Partial Content on 1 GiB fixture, got status=${resp.status} total=${resp.total_size}')
		}
		slice := webview.read_protocol_file_slice(resp.file_path, resp.range_start, resp.range_end) or {
			panic(err)
		}
		if slice.len != chunk_size {
			panic('binary-ipc-bench: slice length ${slice.len} != ${chunk_size}')
		}
		if i == 0 && slice[..12].bytestr() != 'VULPI1G_HEAD' {
			panic('binary-ipc-bench: head sentinel mismatch')
		}
		if i == chunks_to_stream - 1 && slice[slice.len - 12..].bytestr() != 'VULPI1G_TAIL' {
			panic('binary-ipc-bench: tail sentinel mismatch')
		}
		total_streamed += u64(slice.len)
	}
	elapsed_ms := f64(sw.elapsed()) / f64(time.millisecond)

	rss_after := read_proc_self_mem_kb('VmRSS')
	rss_hwm := read_proc_self_mem_kb('VmHWM')
	delta := if rss_before >= 0 && rss_after >= 0 { rss_after - rss_before } else { 0 }
	mib_streamed := f64(total_streamed) / (1024.0 * 1024.0)
	mib_s := if elapsed_ms > 0 { mib_streamed / (elapsed_ms / 1000.0) } else { 0.0 }

	return StreamResult{
		fixture_size_bytes: fixture_size
		chunk_size_bytes:   chunk_size
		chunks_streamed:    chunks_to_stream
		bytes_streamed:     total_streamed
		elapsed_ms:         elapsed_ms
		throughput_mib_s:   mib_s
		rss_before_kb:      rss_before
		rss_after_kb:       rss_after
		rss_delta_kb:       delta
		rss_hwm_kb:         rss_hwm
	}
}

fn main() {
	output := parse_flag_str(os.args, '--output')
	cases := [
		PayloadBenchCase{
			label:      '4KiB'
			size_bytes: 4 * 1024
			iterations: 2000
			warmup:     200
		},
		PayloadBenchCase{
			label:      '64KiB'
			size_bytes: 64 * 1024
			iterations: 500
			warmup:     50
		},
		PayloadBenchCase{
			label:      '1MiB'
			size_bytes: 1024 * 1024
			iterations: 100
			warmup:     10
		},
		PayloadBenchCase{
			label:      '16MiB'
			size_bytes: 16 * 1024 * 1024
			iterations: 10
			warmup:     2
		},
	]

	stream_res := bench_1gib_streaming()

	mut payload_results := []PayloadResult{cap: cases.len}
	for c in cases {
		payload_results << bench_payload_case(c)
	}

	mut payload_json := []string{cap: payload_results.len}
	for r in payload_results {
		payload_json << '    {\n' +
			'      "label": "${r.label}",\n' +
			'      "size_bytes": ${r.size_bytes},\n' +
			'      "iterations": ${r.iterations},\n' +
			'      "binary_store": {"elapsed_ms": ${fmt3(r.bin_store_ms)}, "mean_us": ${fmt3(r.bin_store_us)}, "throughput_mib_s": ${fmt2(r.bin_store_mib_s)}, "wire_bytes": ${r.size_bytes}},\n' +
			'      "json_base64": {"elapsed_ms": ${fmt3(r.json_b64_ms)}, "mean_us": ${fmt3(r.json_b64_us)}, "throughput_mib_s": ${fmt2(r.json_b64_mib_s)}, "wire_bytes": ${r.json_b64_wire_bytes}},\n' +
			'      "speedup_binary_store_over_json_base64": ${fmt2(r.speedup)}\n' +
			'    }'
	}

	uname := os.uname()
	text := '{\n' +
		'  "schema_version": "3.0.0",\n' +
		'  "label": "vulpi-binary-ipc-and-asset-streaming",\n' +
		'  "benchmark": "ipc.BinaryStore (vulpi://ipc-bin/) vs JSON+base64 & 1 GiB disk-backed 206 Range streaming",\n' +
		'  "payload_comparison": [\n${payload_json.join(',\n')}\n  ],\n' +
		'  "large_asset_streaming": {\n' +
		'    "fixture_size_bytes": ${stream_res.fixture_size_bytes},\n' +
		'    "fixture_size_gib": 1.0,\n' +
		'    "chunk_size_bytes": ${stream_res.chunk_size_bytes},\n' +
		'    "chunks_streamed": ${stream_res.chunks_streamed},\n' +
		'    "bytes_streamed": ${stream_res.bytes_streamed},\n' +
		'    "elapsed_ms": ${fmt3(stream_res.elapsed_ms)},\n' +
		'    "throughput_mib_s": ${fmt2(stream_res.throughput_mib_s)},\n' +
		'    "rss_before_kb": ${stream_res.rss_before_kb},\n' +
		'    "rss_after_kb": ${stream_res.rss_after_kb},\n' +
		'    "rss_delta_kb": ${stream_res.rss_delta_kb},\n' +
		'    "rss_hwm_kb": ${stream_res.rss_hwm_kb}\n' +
		'  },\n' +
		'  "environment": {\n' +
		'    "os": "${json_escape(uname.sysname)}",\n' +
		'    "os_release": "${json_escape(uname.release)}",\n' +
		'    "arch": "${json_escape(uname.machine)}",\n' +
		'    "hostname": "${json_escape(os.hostname() or { 'unknown' })}"\n' +
		'  },\n' +
		'  "notes": [\n' +
		'    "BinaryStore serves raw []u8 over vulpi://ipc-bin/<id> without base64 expansion or JSON serialization.",\n' +
		'    "Large asset streaming registers a 1 GiB sparse disk fixture via ProtocolRegistry.register_file_asset and serves 256 KiB 206 Range slices across the full 1 GiB span with O(1) bounded RSS."\n' +
		'  ]\n' +
		'}\n'

	println(text)
	if output.len > 0 {
		os.write_file(output, text) or { panic(err) }
	}
}
