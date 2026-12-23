module benchlib

import crypto.sha256
import os
import strings
import time

pub struct CmdOpts {
pub:
	cwd        string
	env        map[string]string
	use_env    bool
	timeout_ms i64 = 900_000
}

pub struct CmdResult {
pub:
	exit_code int
	stdout    string
	stderr    string
	timed_out bool
}

pub type CmdRunFn = fn (cmd []string, opts CmdOpts) CmdResult

pub type WhichFn = fn (name string) ?string

pub const repo_root = @VMODROOT

// ensure_parent_dir creates the parent directory of path if it does not exist.
pub fn ensure_parent_dir(path string) ! {
	parent := os.dir(path)
	if parent != '' && parent != '.' && !os.is_dir(parent) {
		os.mkdir_all(parent)!
	}
}

// write_text_file writes UTF-8 text to path, creating parent directories if needed.
pub fn write_text_file(path string, content string) ! {
	ensure_parent_dir(path)!
	os.write_file(path, content)!
}

// which_exe resolves an executable on PATH.
pub fn which_exe(name string) ?string {
	if name == '' {
		return none
	}
	found := os.find_abs_path_of_executable(name) or { return none }
	if found == '' {
		return none
	}
	return found
}

// strip_ansi removes ANSI escape sequences from command output.
pub fn strip_ansi(text string) string {
	if !text.contains('\x1b[') {
		return text
	}
	mut sb := strings.new_builder(text.len)
	bytes := text.bytes()
	mut i := 0
	for i < bytes.len {
		if bytes[i] == 0x1b && i + 1 < bytes.len && bytes[i + 1] == `[` {
			mut j := i + 2
			for j < bytes.len && ((bytes[j] >= `0` && bytes[j] <= `9`) || bytes[j] == `;`) {
				j++
			}
			if j < bytes.len && bytes[j] == `m` {
				i = j + 1
				continue
			}
		}
		sb.write_u8(bytes[i])
		i++
	}
	return sb.str()
}

// format_cmd_error strips ANSI escapes, logs tail to stderr, and returns truncated tail.
pub fn format_cmd_error(res CmdResult, limit int) string {
	raw := if res.stderr.trim_space() != '' {
		res.stderr.trim_space()
	} else {
		res.stdout.trim_space()
	}
	clean := strip_ansi(raw)
	if clean != '' {
		tail_err := if clean.len > 4000 { clean[clean.len - 4000..] } else { clean }
		eprintln(tail_err)
	}
	if clean.len > limit && limit > 0 {
		return clean[clean.len - limit..]
	}
	return clean
}

// run_cmd executes a subprocess without a shell, enforcing timeout_ms and capturing stdout/stderr.
pub fn run_cmd(cmd []string, opts CmdOpts) CmdResult {
	if cmd.len == 0 {
		return CmdResult{
			exit_code: 127
			stderr:    'empty command'
		}
	}
	exe := if cmd[0].contains('/') || cmd[0].contains('\\') {
		cmd[0]
	} else {
		which_exe(cmd[0]) or {
			return CmdResult{
				exit_code: 127
				stderr:    'executable not found: ${cmd[0]}'
			}
		}
	}
	if !os.is_file(exe) {
		return CmdResult{
			exit_code: 127
			stderr:    'executable not found: ${cmd[0]}'
		}
	}

	mut proc := os.new_process(exe)
	if cmd.len > 1 {
		proc.set_args(cmd[1..])
	}
	if opts.cwd != '' {
		proc.set_work_folder(opts.cwd)
	}
	if opts.use_env || opts.env.len > 0 {
		proc.set_environment(opts.env)
	}
	proc.set_redirect_stdio()
	proc.use_pgroup = true
	proc.run()
	if proc.pid <= 0 || proc.status == .aborted {
		err_msg := proc.err
		proc.close()
		return CmdResult{
			exit_code: 127
			stderr:    err_msg
		}
	}

	mut out_buf := strings.new_builder(256)
	mut err_buf := strings.new_builder(256)
	sw := time.new_stopwatch()
	mut timed_out := false

	for {
		mut got_data := false
		chunk_out := proc.stdout_read()
		if chunk_out.len > 0 {
			out_buf.write_string(chunk_out)
			got_data = true
		}
		chunk_err := proc.stderr_read()
		if chunk_err.len > 0 {
			err_buf.write_string(chunk_err)
			got_data = true
		}
		if !proc.is_alive() {
			break
		}
		if opts.timeout_ms > 0 && sw.elapsed().milliseconds() >= opts.timeout_ms {
			timed_out = true
			proc.signal_pgkill()
			break
		}
		if !got_data {
			time.sleep(5 * time.millisecond)
		}
	}

	proc.wait()
	for {
		rem_out := proc.stdout_read()
		rem_err := proc.stderr_read()
		if rem_out.len > 0 {
			out_buf.write_string(rem_out)
		}
		if rem_err.len > 0 {
			err_buf.write_string(rem_err)
		}
		if rem_out.len == 0 && rem_err.len == 0 {
			break
		}
	}
	code := if timed_out { 124 } else { proc.code }
	proc.close()

	mut err_str := err_buf.str()
	if timed_out {
		timeout_s := opts.timeout_ms / 1000
		msg := 'command timed out after ${timeout_s}s: ${cmd.join(' ')}'
		err_str = if err_str.trim_space() != '' {
			'${err_str.trim_space()}\n${msg}'
		} else {
			msg
		}
	}
	return CmdResult{
		exit_code: code
		stdout:    out_buf.str()
		stderr:    err_str
		timed_out: timed_out
	}
}

// timed_cmd executes run_cmd and returns elapsed wall-clock seconds plus the CmdResult.
pub fn timed_cmd(cmd []string, opts CmdOpts) (f64, CmdResult) {
	sw := time.new_stopwatch()
	res := run_cmd(cmd, opts)
	secs := f64(sw.elapsed()) / f64(time.second)
	return secs, res
}

// begin_touched_comment appends a comment line to source_file and returns original bytes for defer restoration.
pub fn begin_touched_comment(source_file string, comment_line string) ![]u8 {
	original := os.read_bytes(source_file)!
	mut next := original.clone()
	if next.len > 0 && next[next.len - 1] != `\n` {
		next << `\n`
	}
	for b in comment_line.bytes() {
		next << b
	}
	next << `\n`
	os.write_file_array(source_file, next)!
	return original
}

// restore_touched_file restores original bytes to source_file.
pub fn restore_touched_file(source_file string, original []u8) {
	os.write_file_array(source_file, original) or {}
}

// walk_paths returns all file (and optionally directory) paths under root without symlinks.
pub fn walk_paths(root string, include_dirs bool) []string {
	if !os.is_dir(root) {
		return []
	}
	mut out := []string{}
	mut stack := [root]
	for stack.len > 0 {
		cur := stack.pop()
		entries := os.ls(cur) or { continue }
		for name in entries {
			full := os.join_path(cur, name)
			if os.is_link(full) {
				continue
			}
			if os.is_dir(full) {
				if include_dirs {
					out << full
				}
				stack << full
			} else if os.is_file(full) {
				out << full
			}
		}
	}
	out.sort()
	return out
}

// dir_size_bytes returns total non-symlink file bytes under path, excluding .git directories.
pub fn dir_size_bytes(path string) i64 {
	if !os.exists(path) || os.is_link(path) {
		return 0
	}
	if os.is_file(path) {
		return i64(os.file_size(path))
	}
	mut total := i64(0)
	mut stack := [path]
	for stack.len > 0 {
		cur := stack.pop()
		entries := os.ls(cur) or { continue }
		for name in entries {
			if name == '.git' {
				continue
			}
			full := os.join_path(cur, name)
			if os.is_link(full) {
				continue
			}
			if os.is_dir(full) {
				stack << full
			} else if os.is_file(full) {
				total += i64(os.file_size(full))
			}
		}
	}
	return total
}

// copy_dir_recursive copies src directory tree to dst, creating directories as needed.
pub fn copy_dir_recursive(src string, dst string) ! {
	os.mkdir_all(dst)!
	entries := os.ls(src)!
	for name in entries {
		if name == '.git' {
			continue
		}
		s_path := os.join_path(src, name)
		d_path := os.join_path(dst, name)
		if os.is_dir(s_path) && !os.is_link(s_path) {
			copy_dir_recursive(s_path, d_path)!
		} else if os.is_file(s_path) {
			os.cp(s_path, d_path)!
		}
	}
}

// sha256_file computes the lowercase hex SHA-256 digest of a file.
pub fn sha256_file(path string) !string {
	data := os.read_bytes(path)!
	return sha256.hexhash(data.bytestr())
}

// git_describe returns `git describe --tags --always --dirty` for a repo, or none.
pub fn git_describe(repo string) ?string {
	if repo == '' || !os.exists(os.join_path(repo, '.git')) {
		return none
	}
	res := run_cmd(['git', '-C', repo, 'describe', '--tags', '--always', '--dirty'],
		timeout_ms: 5000
	)
	if res.exit_code != 0 {
		return none
	}
	out := res.stdout.trim_space()
	return if out != '' { out } else { none }
}

// git_short_rev returns `git rev-parse --short HEAD` for a repo, or none.
pub fn git_short_rev(repo string) ?string {
	if repo == '' || !os.exists(os.join_path(repo, '.git')) {
		return none
	}
	res := run_cmd(['git', '-C', repo, 'rev-parse', '--short', 'HEAD'], timeout_ms: 5000)
	if res.exit_code != 0 {
		return none
	}
	out := res.stdout.trim_space()
	return if out != '' { out } else { none }
}

// git_tag_exact returns `git describe --tags --exact-match` for a repo, or none.
pub fn git_tag_exact(repo string) ?string {
	if repo == '' || !os.exists(os.join_path(repo, '.git')) {
		return none
	}
	res := run_cmd(['git', '-C', repo, 'describe', '--tags', '--exact-match'], timeout_ms: 5000)
	if res.exit_code != 0 {
		return none
	}
	out := res.stdout.trim_space()
	return if out != '' { out } else { none }
}

// resolve_vulpi_dir locates a valid vulpi checkout (with v.mod and webview/webview.v or examples/minimal).
pub fn resolve_vulpi_dir(vulpi_dir string) ?string {
	mut candidates := []string{}
	if vulpi_dir != '' {
		candidates << vulpi_dir
	}
	env_dir := os.getenv('VULPI_DIR').trim_space()
	if env_dir != '' {
		candidates << env_dir
	}
	candidates << os.join_path(os.dir(repo_root), 'vulpi')
	for cand in candidates {
		resolved := os.real_path(cand)
		if os.exists(os.join_path(resolved, 'v.mod'))
			&& (os.exists(os.join_path(resolved, 'webview', 'webview.v'))
				|| os.exists(os.join_path(resolved, 'examples', 'minimal'))) {
			return resolved
		}
	}
	return none
}

// resolve_examples_dir locates a valid vulpi-apps/examples checkout containing minimal/main.v.
pub fn resolve_examples_dir(examples_dir string) ?string {
	mut candidates := []string{}
	if examples_dir != '' {
		candidates << examples_dir
	}
	env_dir := os.getenv('EXAMPLES_DIR').trim_space()
	if env_dir != '' {
		candidates << env_dir
	}
	candidates << os.join_path(os.dir(repo_root), 'examples')
	for cand in candidates {
		resolved := os.real_path(cand)
		if os.exists(os.join_path(resolved, 'minimal', 'main.v')) {
			return resolved
		}
	}
	return none
}

// resolve_vulpi_cli returns the path to the vulpi CLI binary, compiling cmd/vulpi if needed.
pub fn resolve_vulpi_cli(vulpi_dir string, tmp_dir string, env map[string]string, vulpi_bin string, run_fn CmdRunFn) !string {
	if vulpi_bin != '' {
		resolved := os.real_path(vulpi_bin)
		if os.is_file(resolved) {
			return resolved
		}
		return error('--vulpi-bin not found at ${vulpi_bin}')
	}
	if on_path := which_exe('vulpi') {
		return on_path
	}
	cli_out := os.join_path(tmp_dir, 'vulpi-cli')
	if !os.is_file(cli_out) {
		cc := $if macos { 'clang' } $else { 'gcc' }
		parent_dir := os.dir(vulpi_dir)
		res := run_fn([
			'v',
			'-cc',
			cc,
			'-prod',
			'-path',
			'${parent_dir}|@vlib|@vmodules',
			'-o',
			cli_out,
			os.join_path(vulpi_dir, 'cmd', 'vulpi'),
		], CmdOpts{
			env:        env
			use_env:    env.len > 0
			timeout_ms: 300_000
		})
		if res.exit_code != 0 || !os.is_file(cli_out) {
			return error('failed to compile vulpi CLI: ${format_cmd_error(res, 800)}')
		}
	}
	return cli_out
}

// current_os_name returns Python-compatible OS names ('Linux', 'Darwin', 'Windows').
pub fn current_os_name() string {
	$if linux {
		return 'Linux'
	} $else $if macos {
		return 'Darwin'
	} $else $if windows {
		return 'Windows'
	} $else {
		return os.user_os()
	}
}

// current_arch_name returns architecture string matching Python's platform.machine().
pub fn current_arch_name() string {
	u := os.uname()
	if u.machine != '' {
		return u.machine
	}
	$if x64 {
		return 'x86_64'
	} $else $if arm64 {
		return 'arm64'
	} $else {
		return 'unknown'
	}
}
