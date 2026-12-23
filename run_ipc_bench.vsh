#!/usr/bin/env -S v run

import benchlib
import os

fn env_or(key string, fallback string) string {
	val := os.getenv(key).trim_space()
	return if val != '' { val } else { fallback }
}

iterations := env_or('ITERATIONS', '50000')
warmup := env_or('WARMUP', '5000')
output := env_or('OUTPUT', os.join_path(benchlib.repo_root, 'results', 'vulpi-ipc.json'))
binary := env_or('IPC_BENCH_BINARY', '/tmp/vulpi-ipc-bench')

benchlib.build_and_run_vulpi_bench(
	script_name:    'run-ipc-bench'
	bench_subdir:   'ipc-bench'
	required_files: ['ipc/ipc.v', 'runtime/runtime.v']
	v_flags:        []
	output_path:    output
	binary_path:    binary
	run_args:       ['--iterations', iterations, '--warmup', warmup, '--output', output]
) or {
	eprintln(err)
	exit(1)
}
