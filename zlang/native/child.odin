#+build !windows
package native

import "base:runtime"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"

// Child processes for `Process.spawn` (spec §20.2). A child's stdin, stdout and stderr are
// non-blocking pipes (stream.odin): an operation that would block reports `Would_Block` with
// the descriptor to wait on, and the engine suspends only the fiber. A `Child` is a
// resource: closing it (its owner's scope ending) kills it if it still runs and reaps it, so
// no zombie is left behind.

@(private)
Child_Slot :: struct {
	process: os.Process,
	stdin:   Wbuf,
	out:     Rbuf,
	err:     Rbuf,
	exited:  bool,
	code:    int,
	closed:  bool,
	exit_fd: int, // Linux pidfd, readable once the child exits; -1 elsewhere
	gen:     int, // bumped when the slot is reused: a stale id (a ChildStderr) finds nothing
}

// An id is a slot and its generation, so an id is never reused while anything holds one.
SLOT_BITS :: 24

@(private)
children: [dynamic]Child_Slot
@(private)
child_lock: sync.Mutex

// Starts a child with piped stdin, stdout and stderr. err is .None on success.
child_spawn :: proc(cmd: string, args: []string, cwd: string, env: []string) -> (id: int, err: Proc_Error, msg: string) {
	command := make([dynamic]string, context.temp_allocator)
	append(&command, cmd)
	for a in args do append(&command, a)
	if strings.index_byte(cmd, '/') < 0 && !on_path(cmd) do return -1, .Not_Found, ""
	in_r, in_w, e1 := os.pipe()
	out_r, out_w, e2 := os.pipe()
	err_r, err_w, e3 := os.pipe()
	if e1 != nil || e2 != nil || e3 != nil do return -1, .Failed, "could not create pipes"
	desc := os.Process_Desc{command = command[:], working_dir = cwd == "." ? "" : cwd, stdin = in_r, stdout = out_w, stderr = err_w, env = merged_env(env)}
	p, perr := os.process_start(desc)
	os.close(in_r)
	os.close(out_w)
	os.close(err_w)
	if perr != nil {
		os.close(in_w)
		os.close(out_r)
		os.close(err_r)
		k, m := fs_error(perr)
		#partial switch k {
		case .Not_Found:     return -1, .Not_Found, ""
		case .Access_Denied: return -1, .Access_Denied, ""
		}
		return -1, .Failed, m
	}
	// our ends, as plain descriptors: non-blocking, and never inherited by later children
	ofd := posix.dup(posix.FD(os.fd(out_r)))
	efd := posix.dup(posix.FD(os.fd(err_r)))
	ifd := posix.dup(posix.FD(os.fd(in_w)))
	os.close(out_r)
	os.close(err_r)
	os.close(in_w)
	for fd in ([]posix.FD{ofd, efd, ifd}) do set_nonblocking(fd)
	sync.mutex_lock(&child_lock)
	defer sync.mutex_unlock(&child_lock)
	if children.allocator.procedure == nil do children.allocator = runtime.heap_allocator()
	h := runtime.heap_allocator()
	slot := Child_Slot{process = p, stdin = {fd = ifd, buf = make([dynamic]u8, h)}, out = {fd = ofd, buf = make([dynamic]u8, h)}, err = {fd = efd, buf = make([dynamic]u8, h)}, exit_fd = open_pidfd(p.pid)}
	// reuse a closed slot (a program that spawns forever stays bounded), with a new generation
	for &c, i in children {
		if c.closed {
			slot.gen = c.gen + 1
			c = slot
			return i | (slot.gen << SLOT_BITS), .None, ""
		}
	}
	append(&children, slot)
	return len(children) - 1, .None, ""
}

@(private)
child_slot :: proc(id: int) -> ^Child_Slot {
	i := id & (1 << SLOT_BITS - 1)
	if id < 0 || i >= len(children) || children[i].gen != id >> SLOT_BITS do return nil
	return &children[i]
}

// The next line of stdout (which = 1) or stderr (2), without its terminator. On
// Would_Block, wait for `fd` to be readable and try again.
child_read_line :: proc(id: int, which: int, allocator := context.allocator) -> (line: string, st: Io_Status, fd: int) {
	sync.mutex_lock(&child_lock)
	defer sync.mutex_unlock(&child_lock)
	s := child_slot(id)
	if s == nil || s.closed do return "", .Closed, -1
	return rbuf_line(which == 2 ? &s.err : &s.out, allocator)
}

// Up to `max` bytes of stdout or stderr.
child_read :: proc(id: int, which: int, max: int, allocator := context.allocator) -> (data: string, st: Io_Status, fd: int) {
	sync.mutex_lock(&child_lock)
	defer sync.mutex_unlock(&child_lock)
	s := child_slot(id)
	if s == nil || s.closed do return "", .Closed, -1
	return rbuf_read(which == 2 ? &s.err : &s.out, max, allocator)
}

// Writes to the child's stdin without blocking (see wbuf_write).
child_write :: proc(id: int, data: string, first: bool) -> (msg: string, st: Io_Status, fd: int) {
	sync.mutex_lock(&child_lock)
	defer sync.mutex_unlock(&child_lock)
	s := child_slot(id)
	if s == nil || s.closed do return "", .Closed, -1
	msg, st, fd = wbuf_write(&s.stdin, data, first)
	if st == .Closed && msg == "the other end closed the connection" do msg = "the child closed its stdin"
	return
}

child_close_stdin :: proc(id: int) {
	sync.mutex_lock(&child_lock)
	defer sync.mutex_unlock(&child_lock)
	s := child_slot(id)
	if s == nil || s.closed || s.stdin.fd < 0 do return
	poller_forget(int(s.stdin.fd))
	posix.close(s.stdin.fd)
	s.stdin.fd = -1
}

// The exit status once the child has exited. On Would_Block, wait for `fd` (a pidfd) to be
// readable, or poll again shortly when fd is -1.
child_try_wait :: proc(id: int) -> (code: int, st: Io_Status, fd: int) {
	sync.mutex_lock(&child_lock)
	defer sync.mutex_unlock(&child_lock)
	s := child_slot(id)
	if s == nil do return 0, .Closed, -1
	if s.exited do return s.code, .Got, -1
	status: i32
	r := posix.waitpid(posix.pid_t(s.process.pid), &status, {.NOHANG})
	if r == 0 do return 0, .Would_Block, s.exit_fd
	s.exited = true
	if posix.WIFEXITED(status) do s.code = int(posix.WEXITSTATUS(status))
	else if posix.WIFSIGNALED(status) do s.code = 128 + int(posix.WTERMSIG(status))
	return s.code, .Got, -1
}

child_kill :: proc(id: int) {
	sync.mutex_lock(&child_lock)
	defer sync.mutex_unlock(&child_lock)
	s := child_slot(id)
	if s == nil || s.exited do return
	posix.kill(posix.pid_t(s.process.pid), .SIGKILL)
}

// Closing a Child: kill it if it still runs, reap it, release the pipes.
child_close :: proc(id: int) {
	sync.mutex_lock(&child_lock)
	defer sync.mutex_unlock(&child_lock)
	s := child_slot(id)
	if s == nil || s.closed do return
	if !s.exited {
		posix.kill(posix.pid_t(s.process.pid), .SIGKILL)
		status: i32
		posix.waitpid(posix.pid_t(s.process.pid), &status, {})
		s.exited = true
	}
	for fd in ([]int{int(s.stdin.fd), int(s.out.fd), int(s.err.fd), s.exit_fd}) {
		if fd < 0 do continue
		poller_forget(fd)
		posix.close(posix.FD(fd))
	}
	delete(s.stdin.buf)
	delete(s.out.buf)
	delete(s.err.buf)
	s.stdin.buf, s.out.buf, s.err.buf = nil, nil, nil
	s.closed = true
}

child_pid :: proc(id: int) -> int {
	sync.mutex_lock(&child_lock)
	defer sync.mutex_unlock(&child_lock)
	if s := child_slot(id); s != nil do return s.process.pid
	return -1
}

// Waits until any of `fds` is readable, or `timeout_ms` passes (-1: no limit). Returns which
// are ready.
poll_readable :: proc(fds: []int, timeout_ms: int, allocator := context.temp_allocator) -> []bool {
	return poll_fds(fds, nil, timeout_ms, allocator)
}

// Like poll_readable; `writing[i]` waits for fds[i] to be writable instead.
poll_fds :: proc(fds: []int, writing: []bool, timeout_ms: int, allocator := context.temp_allocator) -> []bool {
	// the signal wake pipe is always watched: a signal never waits for some other event
	extra := wake_r >= 0 ? 1 : 0
	pfds := make([]posix.pollfd, len(fds) + extra, context.temp_allocator)
	for fd, i in fds do pfds[i] = posix.pollfd{fd = posix.FD(fd), events = writing != nil && writing[i] ? {.OUT} : {.IN}}
	if extra == 1 do pfds[len(fds)] = posix.pollfd{fd = wake_r, events = {.IN}}
	ready := make([]bool, len(fds), allocator)
	r := posix.poll(raw_data(pfds), posix.nfds_t(len(pfds)), i32(timeout_ms))
	if r < 0 do return ready // EINTR: a signal; the caller looks
	for i in 0 ..< len(fds) do ready[i] = pfds[i].revents != {}
	if extra == 1 && pfds[len(fds)].revents != {} do drain_wake()
	return ready
}
