module benchlib

import os

pub struct ParsedArgs {
pub mut:
	positionals []string
	extra_args  []string
	flags       map[string][]string
	bools       map[string]bool
}

// parse_cli_args parses GNU-style flags, repeatable options, bool flags, and `--` trailing args.
pub fn parse_cli_args(raw []string, bool_flags []string, multi_val_flags []string) ParsedArgs {
	mut res := ParsedArgs{}
	mut args := raw.clone()
	dd := args.index('--')
	if dd >= 0 {
		res.extra_args = args[dd + 1..].clone()
		args = args[..dd].clone()
	}

	mut i := 0
	for i < args.len {
		arg := args[i]
		if arg.starts_with('--') {
			if arg.contains('=') {
				k := arg.all_before('=')
				v := arg.all_after('=')
				mut list := res.flags[k] or { []string{} }
				list << v
				res.flags[k] = list
				i++
				continue
			}
			if arg in bool_flags {
				res.bools[arg] = true
				i++
				continue
			}
			if arg in multi_val_flags {
				mut list := res.flags[arg] or { []string{} }
				i++
				for i < args.len && !args[i].starts_with('--') {
					list << args[i]
					i++
				}
				res.flags[arg] = list
				continue
			}
			if i + 1 < args.len {
				mut list := res.flags[arg] or { []string{} }
				list << args[i + 1]
				res.flags[arg] = list
				i += 2
				continue
			}
		}
		res.positionals << arg
		i++
	}
	return res
}

// get_str returns the last value of flag or fallback.
pub fn (p ParsedArgs) get_str(flag string, fallback string) string {
	vals := p.flags[flag] or { return fallback }
	if vals.len == 0 {
		return fallback
	}
	return vals[vals.len - 1]
}

// get_int returns the last integer value of flag or fallback.
pub fn (p ParsedArgs) get_int(flag string, fallback int) int {
	vals := p.flags[flag] or { return fallback }
	if vals.len == 0 {
		return fallback
	}
	return vals[vals.len - 1].int()
}

// get_f64 returns the last float value of flag or fallback.
pub fn (p ParsedArgs) get_f64(flag string, fallback f64) f64 {
	vals := p.flags[flag] or { return fallback }
	if vals.len == 0 {
		return fallback
	}
	return vals[vals.len - 1].f64()
}

// get_all returns all values supplied for a repeatable flag.
pub fn (p ParsedArgs) get_all(flag string) []string {
	return p.flags[flag] or { []string{} }
}

// has_bool reports whether a boolean flag was provided.
pub fn (p ParsedArgs) has_bool(flag string) bool {
	return p.bools[flag] or { false }
}

// split_shell_words splits a command string respecting simple single/double quotes.
pub fn split_shell_words(cmd string) []string {
	mut out := []string{}
	mut cur := []u8{}
	mut in_single := false
	mut in_double := false
	mut escaped := false
	for b in cmd.bytes() {
		if escaped {
			cur << b
			escaped = false
			continue
		}
		if b == `\\` && !in_single {
			escaped = true
			continue
		}
		if b == `'` && !in_double {
			in_single = !in_single
			continue
		}
		if b == `"` && !in_single {
			in_double = !in_double
			continue
		}
		if !in_single && !in_double && (b == ` ` || b == `\t` || b == `\n`) {
			if cur.len > 0 {
				out << cur.bytestr()
				cur.clear()
			}
			continue
		}
		cur << b
	}
	if cur.len > 0 {
		out << cur.bytestr()
	}
	return out
}

pub struct VulpiBenchBuildConfig {
pub:
	script_name    string
	bench_subdir   string
	required_files []string
	v_flags        []string
	output_path    string
	binary_path    string
	run_args       []string
	memory_max     string = '2G'
	cpu_quota      string
}

// build_and_run_vulpi_bench compiles a V benchmark subproject against ../vulpi and runs it.
pub fn build_and_run_vulpi_bench(cfg VulpiBenchBuildConfig) ! {
	env_vulpi := os.getenv('VULPI_DIR').trim_space()
	vulpi_raw := if env_vulpi != '' {
		env_vulpi
	} else {
		os.join_path(os.dir(repo_root), 'vulpi')
	}
	vulpi_dir := os.real_path(vulpi_raw)
	for rel in cfg.required_files {
		if !os.is_file(os.join_path(vulpi_dir, rel)) {
			return error('${cfg.script_name}: vulpi checkout not found at ${vulpi_dir} (set VULPI_DIR)')
		}
	}
	vulpi_parent := os.dir(vulpi_dir)
	src_dir := os.join_path(repo_root, cfg.bench_subdir)

	mut v_cmd := ['v', '-no-parallel']
	v_cmd << cfg.v_flags
	v_cmd << '-path'
	v_cmd << '${vulpi_parent}|@vlib|@vmodules'
	v_cmd << '-o'
	v_cmd << cfg.binary_path
	v_cmd << src_dir

	mut v_env := os.environ()
	v_env['VJOBS'] = '1'

	use_systemd := os.getenv('CI') != 'true' && os.getenv('NO_SYSTEMD_RUN') != '1'
		&& which_exe('systemd-run') != none
		&& run_cmd(['systemd-run', '--user', '--scope', '--quiet', 'true'], timeout_ms: 5000).exit_code == 0

	mut full_cmd := []string{}
	if use_systemd {
		full_cmd = ['systemd-run', '--user', '--scope', '-p', 'MemoryMax=${cfg.memory_max}', '-p',
			'MemorySwapMax=0']
		if cfg.cpu_quota != '' {
			full_cmd << '-p'
			full_cmd << 'CPUQuota=${cfg.cpu_quota}'
		}
		full_cmd << v_cmd
	} else {
		full_cmd = v_cmd.clone()
	}

	build_res := run_cmd(full_cmd, env: v_env, use_env: true, timeout_ms: 300_000)
	if build_res.exit_code != 0 {
		return error('${cfg.script_name}: build failed: ${format_cmd_error(build_res, 800)}')
	}

	ensure_parent_dir(cfg.output_path)!
	mut run_cmd_args := [cfg.binary_path]
	run_cmd_args << cfg.run_args
	run_res := run_cmd(run_cmd_args, timeout_ms: 300_000)
	if run_res.stdout != '' {
		print(run_res.stdout)
	}
	if run_res.stderr != '' {
		eprint(run_res.stderr)
	}
	if run_res.exit_code != 0 {
		return error('${cfg.script_name}: benchmark binary failed (exit ${run_res.exit_code})')
	}
	println('${cfg.script_name}: wrote ${cfg.output_path}')
}
