#!/usr/bin/env -S v run

import benchlib
import os

fn env_or(key string, fallback string) string {
	val := os.getenv(key).trim_space()
	return if val != '' { val } else { fallback }
}

output := env_or('OUTPUT', '/tmp/vulpi-binary-ipc.json')
binary := env_or('BINARY_IPC_BENCH_BIN', '/tmp/vulpi-binary-ipc-bench')

benchlib.build_and_run_vulpi_bench(
	script_name:    'run-binary-ipc-bench'
	bench_subdir:   'binary-ipc-bench'
	required_files: ['ipc/binary.v', 'webview/protocol.v']
	v_flags:        ['-cc', 'gcc', '-prod', '-cflags', '-fno-lto']
	output_path:    output
	binary_path:    binary
	cpu_quota:      '150%'
	run_args:       ['--output', output]
) or {
	eprintln(err)
	exit(1)
}
