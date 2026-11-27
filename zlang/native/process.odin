package native

import "base:runtime"
import "core:os"
import "core:strings"
import "core:thread"
import "core:time"

// `Process.run` (spec §20.2): runs a program (never through a shell) and collects its exit
// status, stdout and stderr. Stdin is written, and stdout and stderr are drained, on their
// own threads, so a child that fills one pipe while we wait on another can't deadlock.

Proc_Error :: enum {
	None,
	Not_Found,
	Access_Denied,
	Timed_Out,
	Failed,
}

Proc_Result :: struct {
	code:   int,
	stdout: string,
	stderr: string,
	err:    Proc_Error,
	msg:    string,
}

@(private)
Drain :: struct {
	f:   ^os.File,
	out: [dynamic]u8,
}

@(private)
Feed :: struct {
	f:    ^os.File,
	data: string,
}

proc_run :: proc(cmd: string, args: []string, stdin: string, cwd: string, env: []string, timeout_ms: i64, allocator := context.allocator) -> (r: Proc_Result) {
	command := make([dynamic]string, context.temp_allocator)
	append(&command, cmd)
	for a in args do append(&command, a)
	if strings.index_byte(cmd, '/') < 0 && !on_path(cmd) {
		r.err = .Not_Found
		return
	}

	in_r, in_w, e1 := os.pipe()
	out_r, out_w, e2 := os.pipe()
	err_r, err_w, e3 := os.pipe()
	if e1 != nil || e2 != nil || e3 != nil {
		r.err = .Failed
		r.msg = "could not create pipes"
		return
	}
	desc := os.Process_Desc{command = command[:], working_dir = cwd == "." ? "" : cwd, stdin = in_r, stdout = out_w, stderr = err_w, env = merged_env(env)}
	p, err := os.process_start(desc)
	os.close(in_r)
	os.close(out_w)
	os.close(err_w)
	if err != nil {
		os.close(in_w)
		os.close(out_r)
		os.close(err_r)
		k, m := fs_error(err)
		#partial switch k {
		case .Not_Found:     r.err = .Not_Found
		case .Access_Denied: r.err = .Access_Denied
		case:
			r.err = .Failed
			r.msg = m != "" ? m : os.error_string(err)
		}
		return
	}

	feed := Feed{f = in_w, data = stdin}
	dout := Drain{f = out_r, out = make([dynamic]u8, runtime.heap_allocator())}
	derr := Drain{f = err_r, out = make([dynamic]u8, runtime.heap_allocator())}
	t_in := thread.create_and_start_with_poly_data(&feed, proc(fd: ^Feed) {
		if len(fd.data) > 0 do os.write(fd.f, transmute([]u8)fd.data)
		os.close(fd.f)
	})
	drain :: proc(d: ^Drain) {
		buf: [8192]u8
		for {
			n, rerr := os.read(d.f, buf[:])
			if n > 0 do append(&d.out, ..buf[:n])
			if rerr != nil || n == 0 do break
		}
		os.close(d.f)
	}
	t_out := thread.create_and_start_with_poly_data(&dout, drain)
	t_err := thread.create_and_start_with_poly_data(&derr, drain)

	timeout := os.TIMEOUT_INFINITE
	if timeout_ms >= 0 do timeout = time.Duration(timeout_ms) * time.Millisecond
	state, werr := os.process_wait(p, timeout)
	if werr != nil || !state.exited {
		// the deadline passed: kill it, and reap it so it doesn't linger as a zombie
		_ = os.process_kill(p)
		state, _ = os.process_wait(p)
		r.err = .Timed_Out
	}
	thread.join_multiple(t_in, t_out, t_err)
	thread.destroy(t_in)
	thread.destroy(t_out)
	thread.destroy(t_err)
	r.code = state.exit_code
	r.stdout = strings.clone(string(dout.out[:]), allocator)
	r.stderr = strings.clone(string(derr.out[:]), allocator)
	delete(dout.out)
	delete(derr.out)
	return
}

// The current environment with `overrides` ("KEY=VALUE") replacing or adding entries; nil
// (inherit) when there are none.
@(private)
merged_env :: proc(overrides: []string) -> []string {
	if len(overrides) == 0 do return nil
	base, _ := os.environ(context.temp_allocator)
	out := make([dynamic]string, context.temp_allocator)
	outer: for kv in base {
		k := kv[:max(strings.index_byte(kv, '='), 0)]
		for o in overrides do if strings.has_prefix(o, k) && len(o) > len(k) && o[len(k)] == '=' do continue outer
		append(&out, kv)
	}
	for o in overrides do append(&out, o)
	return out[:]
}

// Whether `name` is an executable file in a `PATH` directory.
@(private)
on_path :: proc(name: string) -> bool {
	path, _ := os.lookup_env("PATH", context.temp_allocator)
	for dir in strings.split(path, ":", context.temp_allocator) {
		full := strings.concatenate({dir == "" ? "." : dir, "/", name}, context.temp_allocator)
		fi, err := os.stat(full, context.temp_allocator)
		if err == nil && fi.type != .Directory do return true
	}
	return false
}
