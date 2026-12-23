#!/usr/bin/env -S v run

import benchlib
import os

fn env_or(key string, fallback string) string {
	val := os.getenv(key).trim_space()
	return if val != '' { val } else { fallback }
}

batches := env_or('BATCHES', '50')
batch_size := env_or('BATCH_SIZE', '100')
warmup := env_or('WARMUP', '100')
output := env_or('OUTPUT', '/tmp/vulpi-e2e-ipc.json')
binary := env_or('E2E_IPC_BENCH_BINARY', '/tmp/vulpi-e2e-ipc-bench')

benchlib.build_and_run_vulpi_bench(
	script_name:    'run-e2e-ipc-bench'
	bench_subdir:   'e2e-ipc-bench'
	required_files: ['webview/webview.v', 'runtime/webview_backend.v']
	v_flags:        ['-cc', 'gcc', '-prod', '-cflags', '-fno-lto']
	output_path:    output
	binary_path:    binary
	cpu_quota:      '150%'
	run_args:       ['--batches', batches, '--batch-size', batch_size, '--warmup', warmup, '--output',
		output]
) or {
	eprintln(err)
	exit(1)
}
