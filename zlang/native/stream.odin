#+build !windows
package native

import "core:strings"
import "core:sys/posix"

// Buffered non-blocking descriptors, shared by child pipes and sockets (spec §20.2). A read
// that has nothing yet reports `Would_Block` with the descriptor to wait on, and the engine's
// poller suspends only the fiber; a write queues what the descriptor can't take yet and
// reports `Would_Block` until the queue drains.

Io_Status :: enum u8 {
	Got,
	Eof,
	Would_Block,
	Closed,
}

// The reading side of a descriptor: bytes read ahead (a line may arrive in pieces).
Rbuf :: struct {
	fd:         posix.FD,
	buf:        [dynamic]u8,
	eof:        bool,
	tls:        rawptr, // a TLS session over fd (tls.odin), or nil
	want_write: bool,   // the last Would_Block waits for fd to be writable (TLS may)
}

// The writing side: bytes accepted from the program, not yet taken by the descriptor.
Wbuf :: struct {
	fd:         posix.FD, // -1 once closed
	buf:        [dynamic]u8,
	tls:        rawptr,
	want_write: bool,
}

set_nonblocking :: proc(fd: posix.FD) {
	posix.fcntl(fd, .SETFL, posix.fcntl(fd, .GETFL) | posix.O_NONBLOCK)
	posix.fcntl(fd, .SETFD, posix.FD_CLOEXEC) // children never inherit our ends
}

// Pulls what the descriptor has now into the buffer; true when it had nothing more yet.
@(private)
rbuf_fill :: proc(r: ^Rbuf) -> (would_block: bool) {
	chunk: [16384]u8
	r.want_write = false
	if r.tls != nil {
		for {
			n, eof, wb, ww := tls_read(r.tls, chunk[:])
			if n > 0 {
				append(&r.buf, ..chunk[:n])
				continue // the library may hold more than the socket signals
			}
			if wb {
				r.want_write = ww
				return true
			}
			if eof do r.eof = true
			return false
		}
	}
	for {
		n := posix.read(r.fd, raw_data(chunk[:]), len(chunk))
		if n > 0 {
			append(&r.buf, ..chunk[:n])
			if n < len(chunk) do return false
			continue
		}
		if n == 0 {
			r.eof = true
			return false
		}
		e := posix.errno()
		if e == .EAGAIN || e == .EWOULDBLOCK do return true
		if e == .EINTR do continue
		r.eof = true // a reset connection reads as its end
		return false
	}
}

// The next line without its terminator (`\n` or `\r\n`); the last line may lack one.
rbuf_line :: proc(r: ^Rbuf, allocator := context.allocator) -> (line: string, st: Io_Status, fd: int) {
	scanned := 0
	for {
		if i := strings.index_byte(string(r.buf[scanned:]), '\n'); i >= 0 {
			end := scanned + i
			out := strings.clone(string(r.buf[:end]), allocator)
			remove_range(&r.buf, 0, end + 1)
			return strings.trim_suffix(out, "\r"), .Got, -1
		}
		scanned = len(r.buf)
		if r.eof {
			if len(r.buf) == 0 do return "", .Eof, -1
			out := strings.clone(string(r.buf[:]), allocator)
			clear(&r.buf)
			return out, .Got, -1
		}
		if rbuf_fill(r) && len(r.buf) == scanned do return "", .Would_Block, int(r.fd)
	}
}

// Up to `max` bytes: what is buffered, or what the descriptor has now.
rbuf_read :: proc(r: ^Rbuf, max: int, allocator := context.allocator) -> (data: string, st: Io_Status, fd: int) {
	if len(r.buf) == 0 && !r.eof {
		if rbuf_fill(r) && len(r.buf) == 0 do return "", .Would_Block, int(r.fd)
	}
	if len(r.buf) == 0 do return "", .Eof, -1
	k := min(max, len(r.buf))
	out := strings.clone(string(r.buf[:k]), allocator)
	remove_range(&r.buf, 0, k)
	return out, .Got, -1
}

// Exactly `n` bytes, or what is left at the end (an HTTP body of known length).
rbuf_read_exact :: proc(r: ^Rbuf, n: int, allocator := context.allocator) -> (data: string, st: Io_Status, fd: int) {
	for len(r.buf) < n && !r.eof {
		if rbuf_fill(r) && len(r.buf) < n do return "", .Would_Block, int(r.fd)
	}
	if len(r.buf) == 0 && n > 0 do return "", .Eof, -1
	k := min(n, len(r.buf))
	out := strings.clone(string(r.buf[:k]), allocator)
	remove_range(&r.buf, 0, k)
	return out, .Got, -1
}

// Queues `data` (on the first attempt only) and writes as much as the descriptor takes. On
// Would_Block, wait for `fd` to be writable and call again with first = false. A peer that
// stopped reading gives .Closed with a message, never SIGPIPE.
wbuf_write :: proc(w: ^Wbuf, data: string, first: bool) -> (msg: string, st: Io_Status, fd: int) {
	if w.fd < 0 do return "", .Closed, -1
	if first do append(&w.buf, ..transmute([]u8)data)
	// writing to a closed pipe or socket raises SIGPIPE, which would kill this process: block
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
	w.want_write = true
	for len(w.buf) > 0 && w.tls != nil {
		n, wb, ww, failed := tls_write(w.tls, w.buf[:])
		if n > 0 {
			remove_range(&w.buf, 0, n)
			continue
		}
		if wb {
			w.want_write = ww
			return "", .Would_Block, int(w.fd)
		}
		if failed {
			clear(&w.buf)
			return "the other end closed the connection", .Closed, -1
		}
	}
	for len(w.buf) > 0 {
		n := posix.write(w.fd, raw_data(w.buf), uint(len(w.buf)))
		if n > 0 {
			remove_range(&w.buf, 0, n)
			continue
		}
		e := posix.errno()
		if e == .EINTR do continue
		if e == .EAGAIN || e == .EWOULDBLOCK do return "", .Would_Block, int(w.fd)
		clear(&w.buf)
		if e == .EPIPE || e == .ECONNRESET do return "the other end closed the connection", .Closed, -1
		return string(posix.strerror(e)), .Closed, -1
	}
	return "", .Got, -1
}
