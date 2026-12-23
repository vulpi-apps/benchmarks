module benchlib

import json2
import math
import strings

pub const schema_version = '3.0.0'

pub struct LatencySummary {
pub:
	n          int
	min_ms     ?f64 @[json_null]
	p50_ms     ?f64 @[json_null]
	median_ms  ?f64 @[json_null]
	p95_ms     ?f64 @[json_null]
	max_ms     ?f64 @[json_null]
	mean_ms    ?f64 @[json_null]
	stdev_ms   ?f64 @[json_null]
	samples_ms []f64
}

fn round_half_even_i64(x f64) i64 {
	fl := math.floor(x)
	diff := x - fl
	mut res := i64(fl)
	if diff > 0.5 {
		res++
	} else if diff == 0.5 && (res % 2 != 0) {
		res++
	}
	return res
}

// round_n rounds a floating-point value to the requested decimal places (round half to even).
pub fn round_n(val f64, decimals int) f64 {
	neg := val < 0.0
	abs_val := if neg { -val } else { val }
	if decimals <= 0 {
		r := f64(round_half_even_i64(abs_val))
		if r == 0.0 {
			return 0.0
		}
		return if neg { -r } else { r }
	}
	scale := math.pow10(decimals)
	r := f64(round_half_even_i64(abs_val * scale)) / scale
	if r == 0.0 {
		return 0.0
	}
	return if neg { -r } else { r }
}

// percentile computes the nearest-rank percentile for a non-empty slice of values.
pub fn percentile(values []f64, pct int) !f64 {
	if values.len == 0 {
		return error('percentile requires at least one value')
	}
	mut s := values.clone()
	s.sort()
	// Nearest-rank index: ceil(n * pct / 100), clamped to [1, n].
	mut k := (s.len * pct + 99) / 100
	if k < 1 {
		k = 1
	}
	if k > s.len {
		k = s.len
	}
	return s[k - 1]
}

// median returns the statistical median of a non-empty slice of floats.
pub fn median(values []f64) !f64 {
	if values.len == 0 {
		return error('median requires at least one value')
	}
	mut s := values.clone()
	s.sort()
	n := s.len
	if n % 2 == 1 {
		return s[n / 2]
	}
	return (s[n / 2 - 1] + s[n / 2]) / 2.0
}

// median_int returns the median of integer values rounded to the nearest integer.
pub fn median_int(values []int) !int {
	if values.len == 0 {
		return error('median_int requires at least one value')
	}
	mut floats := []f64{cap: values.len}
	for v in values {
		floats << f64(v)
	}
	m := median(floats)!
	return int(math.round(m))
}

// mean returns the arithmetic mean of a non-empty slice of floats.
pub fn mean(values []f64) !f64 {
	if values.len == 0 {
		return error('mean requires at least one value')
	}
	mut total := 0.0
	for v in values {
		total += v
	}
	return total / f64(values.len)
}

// stdev returns the sample standard deviation (n - 1 denominator), or 0.0 when n <= 1.
pub fn stdev(values []f64) f64 {
	if values.len <= 1 {
		return 0.0
	}
	avg := mean(values) or { return 0.0 }
	mut ss := 0.0
	for v in values {
		d := v - avg
		ss += d * d
	}
	return math.sqrt(ss / f64(values.len - 1))
}

// summarize_latencies computes a latency distribution summary in milliseconds.
pub fn summarize_latencies(values_sec []f64) LatencySummary {
	if values_sec.len == 0 {
		return LatencySummary{
			n:          0
			samples_ms: []
		}
	}
	mut ms := []f64{cap: values_sec.len}
	for v in values_sec {
		ms << v * 1000.0
	}
	mut s := ms.clone()
	s.sort()
	med := median(ms) or { 0.0 }
	p95 := percentile(ms, 95) or { 0.0 }
	avg := mean(ms) or { 0.0 }
	sd := stdev(ms)
	mut rounded_samples := []f64{cap: ms.len}
	for v in ms {
		rounded_samples << round_n(v, 3)
	}
	return LatencySummary{
		n:          ms.len
		min_ms:     round_n(s[0], 3)
		p50_ms:     round_n(med, 3)
		median_ms:  round_n(med, 3)
		p95_ms:     round_n(p95, 3)
		max_ms:     round_n(s[s.len - 1], 3)
		mean_ms:    round_n(avg, 3)
		stdev_ms:   round_n(sd, 3)
		samples_ms: rounded_samples
	}
}

// summarize_ipc_samples computes p50, p95, and ops/sec for IPC microsecond samples.
pub fn summarize_ipc_samples(samples_us []f64, iterations int, elapsed_ms f64, unit string, extra map[string]json2.Any) map[string]json2.Any {
	if samples_us.len == 0 {
		return {
			'status':      json2.Any('error')
			'skip_reason': json2.Any('empty IPC sample list')
			'p50_us':      json2.null
			'p95_us':      json2.null
			'ops_per_sec': json2.null
		}
	}
	mut s := samples_us.clone()
	s.sort()
	p50 := round_n(median(samples_us) or { 0.0 }, 3)
	p95 := round_n(percentile(samples_us, 95) or { 0.0 }, 3)
	avg := round_n(mean(samples_us) or { 0.0 }, 3)
	ops := if elapsed_ms > 0.0 {
		round_n(f64(iterations) * 1000.0 / elapsed_ms, 1)
	} else {
		0.0
	}
	mut out := map[string]json2.Any{}
	out['status'] = json2.Any('ok')
	out['skip_reason'] = json2.null
	out['unit'] = json2.Any(unit)
	out['iterations'] = json2.Any(iterations)
	out['elapsed_ms'] = json2.Any(round_n(elapsed_ms, 3))
	out['p50_us'] = json2.Any(p50)
	out['p95_us'] = json2.Any(p95)
	out['min_us'] = json2.Any(round_n(s[0], 3))
	out['max_us'] = json2.Any(round_n(s[s.len - 1], 3))
	out['mean_us'] = json2.Any(avg)
	out['ops_per_sec'] = json2.Any(ops)
	for k, v in extra {
		out[k] = v
	}
	return out
}

// fmt_fixed formats a float with exact decimal places using round-half-to-even.
pub fn fmt_fixed(val f64, decimals int) string {
	neg := val < 0.0
	abs_val := if neg { -val } else { val }
	if decimals <= 0 {
		scaled := round_half_even_i64(abs_val)
		prefix := if neg && scaled > 0 { '-' } else { '' }
		return '${prefix}${scaled}'
	}
	scale := math.pow10(decimals)
	scaled := round_half_even_i64(abs_val * scale)
	iscale := i64(scale)
	whole := scaled / iscale
	frac := scaled % iscale
	mut frac_str := '${frac}'
	for frac_str.len < decimals {
		frac_str = '0' + frac_str
	}
	prefix := if neg && scaled > 0 { '-' } else { '' }
	return '${prefix}${whole}.${frac_str}'
}

// fmt_comma_int formats an integer with thousands comma separators.
pub fn fmt_comma_int(n i64) string {
	neg := n < 0
	s := if neg { '${-n}' } else { '${n}' }
	if s.len <= 3 {
		return if neg { '-${s}' } else { s }
	}
	mut sb := strings.new_builder(s.len + s.len / 3 + 1)
	if neg {
		sb.write_u8(`-`)
	}
	rem := s.len % 3
	for i, ch in s {
		if i > 0 && (i - rem) % 3 == 0 {
			sb.write_u8(`,`)
		}
		sb.write_u8(ch)
	}
	return sb.str()
}

// fmt_comma_f64 formats a float with fixed decimals and thousands comma separators.
pub fn fmt_comma_f64(val f64, decimals int) string {
	fixed := fmt_fixed(val, decimals)
	if !fixed.contains('.') {
		return fmt_comma_int(fixed.i64())
	}
	whole_str := fixed.all_before('.')
	frac_str := fixed.all_after('.')
	neg := whole_str.starts_with('-')
	abs_whole := if neg { whole_str[1..] } else { whole_str }
	comma_whole := fmt_comma_int(abs_whole.i64())
	prefix := if neg { '-' } else { '' }
	return '${prefix}${comma_whole}.${frac_str}'
}

// fmt_mib formats a byte count as MiB with raw byte count.
pub fn fmt_mib(num_bytes ?i64) string {
	b := num_bytes or { return 'n/a' }
	return '${fmt_fixed(f64(b) / (1024.0 * 1024.0), 2)} MiB (${fmt_comma_int(b)} B)'
}

// fmt_gib_or_mib formats a byte count as GiB (>= 1 GiB) or MiB with raw byte count.
pub fn fmt_gib_or_mib(num_bytes ?i64) string {
	b := num_bytes or { return 'n/a' }
	if b >= 1024 * 1024 * 1024 {
		return '${fmt_fixed(f64(b) / (1024.0 * 1024.0 * 1024.0), 2)} GiB (${fmt_comma_int(b)} B)'
	}
	return '${fmt_fixed(f64(b) / (1024.0 * 1024.0), 2)} MiB (${fmt_comma_int(b)} B)'
}

// fmt_kib_as_mib formats a KiB count as MiB with raw KiB count.
pub fn fmt_kib_as_mib(num_kib ?int) string {
	k := num_kib or { return 'n/a' }
	return '${fmt_fixed(f64(k) / 1024.0, 2)} MiB (${fmt_comma_int(i64(k))} KiB)'
}

// encode_pretty_json encodes a value to 2-space indented JSON with trailing newline omitted.
pub fn encode_pretty_json[T](val T) string {
	return json2.encode(val, prettify: true, indent_string: '  ')
}

// write_json_file writes pretty-formatted JSON (with trailing newline) to a file, creating parent dirs.
pub fn write_json_file[T](path string, val T) ! {
	ensure_parent_dir(path)!
	write_text_file(path, encode_pretty_json(val) + '\n')!
}
