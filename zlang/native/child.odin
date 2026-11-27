package native

import "base:runtime"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"

// Child processes for `Process.spawn` (spec §20.2). A child's stdout and stderr are
// non-blocking pipes: a read that would block reports `Would_Block` with the descriptor to
// wait on, and the scheduler suspends the fiber until the poller says it is readable. A
// `Child` is a resource: closing it (its owner's scope ending) kills it if it still runs and
// reaps it, so no zombie is left behind.

Io_Status :: enum u8 {
	Got,
	Eof,
	Would_Block,
	Closed,
}

@(private)
Child_Slot :: struct {
	process:  os.Process,
	in_fd:    posix.FD, // -1 once closed
	in_buf:   [dynamic]u8, // written by the program, not yet taken by the pipe
	out_fd:   posix.FD,
	err_fd:   posix.FD,
	out_buf:  [dynamic]u8,
	err_buf:  [dynamic]u8,
	out_eof:  bool,
	err_eof:  bool,
	exited:   bool,
	code:     int,
	closed:   bool,
	exit_fd:  int, // Linux pidfd, readable once the child exits; -1 elsewhere
	gen:      int, // bumped when the slot is reused: a stale id (a ChildStderr) finds nothing
}

// An id is a slot and its generation, so ids are never reused while anything holds one.
@(private)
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
	// our ends: reads never block; the descriptors stay with us (os.File for stdin)
	ofd := posix.dup(posix.FD(os.fd(out_r)))
	efd := posix.dup(posix.FD(os.fd(err_r)))
	ifd := posix.dup(posix.FD(os.fd(in_w)))
	os.close(out_r)
	os.close(err_r)
	os.close(in_w)
	for fd in ([]posix.FD{ofd, efd, ifd}) {
		posix.fcntl(fd, .SETFD, posix.FD_CLOEXEC) // later children must not inherit them
		flags := posix.fcntl(fd, .GETFL)
		posix.fcntl(fd, .SETFL, flags | posix.O_NONBLOCK)
	}
	sync.mutex_lock(&child_lock)
	defer sync.mutex_unlock(&child_lock)
	if children.allocator.procedure == nil do children.allocator = runtime.heap_allocator()
	slot := Child_Slot{process = p, in_fd = ifd, in_buf = make([dynamic]u8, runtime.heap_allocator()), out_fd = ofd, err_fd = efd, out_buf = make([dynamic]u8, runtime.heap_allocator()), err_buf = make([dynamic]u8, runtime.heap_allocator()), exit_fd = open_pidfd(p.pid)}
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

// Pulls what the pipe has now into the buffer; false when nothing is available yet.
@(private)
fill_pipe :: proc(fd: posix.FD, buf: ^[dynamic]u8, eof: ^bool) -> (would_block: bool) {
	chunk: [8192]u8
	for {
		n := posix.read(fd, raw_data(chunk[:]), len(chunk))
		if n > 0 {
			append(buf, ..chunk[:n])
			continue
		}
		if n == 0 {
			eof^ = true
			return false
		}
		e := posix.errno()
		if e == .EAGAIN || e == .EWOULDBLOCK do return true
		if e == .EINTR do continue
		eof^ = true
		return false
	}
}

// The next line of stdout (which = 1) or stderr (2), without its terminator. On
// Would_Block, wait for `fd` to be readable and try again.
child_read_line :: proc(id: int, which: int, allocator := context.allocator) -> (line: string, st: Io_Status, fd: int) {
	sync.mutex_lock(&child_lock)
	defer sync.mutex_unlock(&child_lock)
	s := child_slot(id)
	if s == nil || s.closed do return "", .Closed, -1
	pfd := which == 2 ? s.err_fd : s.out_fd
	buf := which == 2 ? &s.err_buf : &s.out_buf
	eof := which == 2 ? &s.err_eof : &s.out_eof
	for {
		for c, i in buf {
			if c == '\n' {
				out := strings.clone(string(buf[:i]), allocator)
				remove_range(buf, 0, i + 1)
				return strings.trim_suffix(out, "\r"), .Got, -1
			}
		}
		if eof^ {
			if len(buf) == 0 do return "", .Eof, -1
			out := strings.clone(string(buf[:]), allocator)
			clear(buf)
			return out, .Got, -1
		}
		if fill_pipe(pfd, buf, eof) && !eof^ {
			// nothing more yet: is there a full line already? (checked above) — wait
			if strings.index_byte(string(buf[:]), '\n') < 0 do return "", .Would_Block, int(pfd)
		}
	}
}

// Up to `max` bytes of stdout or stderr.
child_read :: proc(id: int, which: int, max: int, allocator := context.allocator) -> (data: string, st: Io_Status, fd: int) {
	sync.mutex_lock(&child_lock)
	defer sync.mutex_unlock(&child_lock)
	s := child_slot(id)
	if s == nil || s.closed do return "", .Closed, -1
	pfd := which == 2 ? s.err_fd : s.out_fd
	buf := which == 2 ? &s.err_buf : &s.out_buf
	eof := which == 2 ? &s.err_eof : &s.out_eof
	if len(buf) == 0 && !eof^ {
		if fill_pipe(pfd, buf, eof) && len(buf) == 0 && !eof^ do return "", .Would_Block, int(pfd)
	}
	if len(buf) == 0 do return "", .Eof, -1
	k := min(max, len(buf))
	out := strings.clone(string(buf[:k]), allocator)
	remove_range(buf, 0, k)
	return out, .Got, -1
}

// Writes to the child's stdin without blocking: `data` is queued (pass it on the first attempt
// only) and as much as the pipe takes is written. On Would_Block, wait for `fd` to be writable
// and call again with first = false. A child that stopped reading gives .Closed with a message.
child_write :: proc(id: int, data: string, first: bool) -> (msg: string, st: Io_Status, fd: int) {
	sync.mutex_lock(&child_lock)
	defer sync.mutex_unlock(&child_lock)
	s := child_slot(id)
	if s == nil || s.closed || s.in_fd < 0 do return "", .Closed, -1
	if first do append(&s.in_buf, ..transmute([]u8)data)
	// a child that exited makes the write raise SIGPIPE, which would kill this process: block
	// it on this thread for the write and swallow it, so the write reports EPIPE instead
	pipe_set, old: posix.sigset_t
	posix.sigemptyset(&pipe_set)
	posix.sigaddset(&pipe_set, .SIGPIPE)
	posix.pthread_sigmask(.BLOCK, &pipe_set, &old)
	defer {
		pending: posix.sigset_t
		posix.sigpending(&pending)
		if posix.sigismember(&pending, .SIGPIPE) == 1 {
			sig: posix.Signal
			posix.sigwait(&pipe_set, &sig)
		}
		posix.pthread_sigmask(.SETMASK, &old, nil)
	}
	for len(s.in_buf) > 0 {
		n := posix.write(s.in_fd, raw_data(s.in_buf), uint(len(s.in_buf)))
		if n > 0 {
			remove_range(&s.in_buf, 0, n)
			continue
		}
		e := posix.errno()
		if e == .EINTR do continue
		if e == .EAGAIN || e == .EWOULDBLOCK do return "", .Would_Block, int(s.in_fd)
		clear(&s.in_buf)
		if e == .EPIPE do return "the child closed its stdin", .Closed, -1
		return string(posix.strerror(e)), .Closed, -1
	}
	return "", .Got, -1
}

child_close_stdin :: proc(id: int) {
	sync.mutex_lock(&child_lock)
	defer sync.mutex_unlock(&child_lock)
	s := child_slot(id)
	if s == nil || s.closed || s.in_fd < 0 do return
	posix.close(s.in_fd)
	s.in_fd = -1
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
	s := child_slot(id)
	if s == nil || s.closed {
		sync.mutex_unlock(&child_lock)
		return
	}
	if !s.exited {
		posix.kill(posix.pid_t(s.process.pid), .SIGKILL)
		status: i32
		posix.waitpid(posix.pid_t(s.process.pid), &status, {})
		s.exited = true
	}
	if s.in_fd >= 0 do posix.close(s.in_fd)
	delete(s.in_buf)
	posix.close(s.out_fd)
	posix.close(s.err_fd)
	if s.exit_fd >= 0 do posix.close(posix.FD(s.exit_fd))
	delete(s.out_buf)
	delete(s.err_buf)
	s.out_buf, s.err_buf = nil, nil
	s.closed = true
	sync.mutex_unlock(&child_lock)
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
