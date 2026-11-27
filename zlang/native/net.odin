package native

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:sys/posix"

// TCP sockets for `Net` (spec §20.2). Every socket is non-blocking: connect, accept, read and
// write report `Would_Block` with the descriptor to wait on, and the engine's poller suspends
// only the fiber. Reads and writes go through the same buffers as child pipes (stream.odin).
// Sockets and listeners are resources: closing one (its owner's scope ending) closes the
// descriptor. Ids carry a generation, like children's, so a stale id finds nothing.
//
// Name resolution uses getaddrinfo, which blocks the thread (spec §20.2 puts it on a helper
// pool; see docs/status.md).

Net_Err :: enum u8 {
	None,
	Dns,     // the name didn't resolve
	Refused, // nothing listens there
	Failed,  // unreachable, reset, or another connect failure
	Bind,    // listen: the address is in use or not ours
}

@(private)
Addr :: struct {
	storage: posix.sockaddr_storage,
	len:     posix.socklen_t,
	family:  posix.AF,
}

@(private)
Sock_Slot :: struct {
	fd:         posix.FD,
	r:          Rbuf,
	w:          Wbuf,
	listener:   bool,
	connecting: bool,
	pending:    [dynamic]Addr, // addresses still to try while connecting
	last_err:   string,
	closed:     bool,
	gen:        int,
	tls:        rawptr, // the TLS session, once started
	hs_write:   bool,   // the handshake waits for the socket to be writable
	last_write: bool,   // the last Would_Block waits for writability
}

@(private)
socks: [dynamic]Sock_Slot
@(private)
sock_lock: sync.Mutex

@(private)
sock_slot :: proc(id: int) -> ^Sock_Slot {
	i := id & (1 << SLOT_BITS - 1)
	if id < 0 || i >= len(socks) || socks[i].gen != id >> SLOT_BITS || socks[i].closed do return nil
	return &socks[i]
}

@(private)
new_sock :: proc(fd: posix.FD, listener: bool) -> int {
	h := runtime.heap_allocator()
	if socks.allocator.procedure == nil do socks.allocator = h
	s := Sock_Slot{fd = fd, r = {fd = fd, buf = make([dynamic]u8, h)}, w = {fd = fd, buf = make([dynamic]u8, h)}, listener = listener, pending = make([dynamic]Addr, h)}
	for &c, i in socks {
		if c.closed {
			s.gen = c.gen + 1
			c = s
			return i | (s.gen << SLOT_BITS)
		}
	}
	append(&socks, s)
	return len(socks) - 1
}

@(private)
resolve :: proc(host: string, port: int, passive: bool) -> (addrs: [dynamic]Addr, err: Net_Err, msg: string) {
	addrs = make([dynamic]Addr, runtime.heap_allocator())
	hints := posix.addrinfo{ai_family = posix.AF(posix.AF_UNSPEC), ai_socktype = .STREAM}
	if passive do hints.ai_flags = {.PASSIVE}
	res: ^posix.addrinfo
	node := host == "" ? nil : strings.clone_to_cstring(host, context.temp_allocator)
	service := strings.clone_to_cstring(fmt.tprint(port), context.temp_allocator)
	if e := posix.getaddrinfo(node, service, &hints, &res); e != .NONE {
		return addrs, .Dns, strings.clone(string(posix.gai_strerror(e)))
	}
	defer posix.freeaddrinfo(res)
	for ai := res; ai != nil; ai = ai.ai_next {
		a := Addr{len = ai.ai_addrlen, family = ai.ai_family}
		runtime.mem_copy(&a.storage, ai.ai_addr, int(ai.ai_addrlen))
		append(&addrs, a)
	}
	if len(addrs) == 0 do return addrs, .Dns, "no addresses"
	return addrs, .None, ""
}

// Starts connecting to the next candidate address: done, in progress, or failed (try another).
@(private)
start_connect :: proc(s: ^Sock_Slot) -> (in_progress: bool, ok: bool) {
	for len(s.pending) > 0 {
		a := s.pending[0]
		ordered_remove(&s.pending, 0)
		if s.fd >= 0 do posix.close(s.fd)
		s.fd = posix.socket(a.family, .STREAM)
		s.r.fd, s.w.fd = s.fd, s.fd
		if s.fd < 0 {
			s.last_err = strings.clone(string(posix.strerror(posix.errno())))
			continue
		}
		set_nonblocking(s.fd)
		if posix.connect(s.fd, (^posix.sockaddr)(&a.storage), a.len) == .OK do return false, true
		e := posix.errno()
		if e == .EINPROGRESS || e == .EINTR do return true, true
		s.last_err = strings.clone(string(posix.strerror(e)))
	}
	return false, false
}

// Resolves `host` and starts connecting; finish with net_connect_finish.
net_connect_start :: proc(host: string, port: int) -> (id: int, err: Net_Err, msg: string) {
	addrs, rerr, rmsg := resolve(host, port, false)
	if rerr != .None {
		delete(addrs)
		return -1, rerr, fmt.aprintf("%s: %s", host, rmsg)
	}
	sync.mutex_lock(&sock_lock)
	defer sync.mutex_unlock(&sock_lock)
	id = new_sock(-1, false)
	s := sock_slot(id)
	delete(s.pending)
	s.pending = addrs
	in_progress, ok := start_connect(s)
	if !ok {
		msg = fmt.aprintf("%s:%d: %s", host, port, s.last_err)
		err = strings.contains(s.last_err, "refused") ? .Refused : .Failed
		close_slot(s)
		return -1, err, msg
	}
	s.connecting = in_progress
	return id, .None, ""
}

// Finishes a connect: .Got when connected, .Would_Block (wait for `fd` to be writable), or
// .Closed with the failure once every address was tried.
net_connect_finish :: proc(id: int) -> (st: Io_Status, fd: int, err: Net_Err, msg: string) {
	sync.mutex_lock(&sock_lock)
	defer sync.mutex_unlock(&sock_lock)
	s := sock_slot(id)
	if s == nil do return .Closed, -1, .Failed, "the socket is closed"
	for s.connecting {
		p := posix.pollfd{fd = s.fd, events = {.OUT}}
		s.last_write = true
		if posix.poll(&p, 1, 0) <= 0 do return .Would_Block, int(s.fd), .None, ""
		code: i32
		n := posix.socklen_t(size_of(code))
		s.last_write = true
		posix.getsockopt(s.fd, posix.SOL_SOCKET, .ERROR, &code, &n)
		if code == 0 {
			s.connecting = false
			break
		}
		s.last_err = strings.clone(string(posix.strerror(posix.Errno(code))))
		in_progress, ok := start_connect(s)
		if !ok {
			refused := posix.Errno(code) == .ECONNREFUSED
			return .Closed, -1, refused ? .Refused : .Failed, s.last_err
		}
		s.connecting = in_progress
	}
	return .Got, -1, .None, ""
}

// Listens on host:port ("" for every interface; port 0 picks a free one, see net_local_port).
net_listen :: proc(host: string, port: int) -> (id: int, err: Net_Err, msg: string) {
	addrs, rerr, rmsg := resolve(host, port, true)
	defer delete(addrs)
	if rerr != .None do return -1, rerr, fmt.aprintf("%s: %s", host, rmsg)
	last := ""
	for a in addrs {
		fd := posix.socket(a.family, .STREAM)
		if fd < 0 do continue
		one: i32 = 1
		posix.setsockopt(fd, posix.SOL_SOCKET, .REUSEADDR, &one, size_of(one))
		a := a
		if posix.bind(fd, (^posix.sockaddr)(&a.storage), a.len) != .OK || posix.listen(fd, 128) != .OK {
			last = string(posix.strerror(posix.errno()))
			posix.close(fd)
			continue
		}
		set_nonblocking(fd)
		sync.mutex_lock(&sock_lock)
		defer sync.mutex_unlock(&sock_lock)
		return new_sock(fd, true), .None, ""
	}
	return -1, .Bind, fmt.aprintf("%s:%d: %s", host, port, last)
}

// The port a listener or socket is bound to (a listener on port 0 learns its port here).
net_local_port :: proc(id: int) -> int {
	sync.mutex_lock(&sock_lock)
	defer sync.mutex_unlock(&sock_lock)
	s := sock_slot(id)
	if s == nil do return -1
	ss: posix.sockaddr_storage
	n := posix.socklen_t(size_of(ss))
	if posix.getsockname(s.fd, (^posix.sockaddr)(&ss), &n) != .OK do return -1
	#partial switch posix.AF(ss.ss_family) {
	case .INET:  return int((^posix.sockaddr_in)(&ss).sin_port)
	case .INET6: return int((^posix.sockaddr_in6)(&ss).sin6_port)
	}
	return -1
}

// The next connection on a listener, as a new socket id; .Would_Block waits on `fd`.
net_accept :: proc(id: int) -> (conn: int, st: Io_Status, fd: int) {
	sync.mutex_lock(&sock_lock)
	defer sync.mutex_unlock(&sock_lock)
	s := sock_slot(id)
	if s == nil || !s.listener do return -1, .Closed, -1
	for {
		c := posix.accept(s.fd, nil, nil)
		if c >= 0 {
			set_nonblocking(c)
			return new_sock(c, false), .Got, -1
		}
		e := posix.errno()
		if e == .EINTR || e == .ECONNABORTED do continue
		if e == .EAGAIN || e == .EWOULDBLOCK {
			s.last_write = false
			return -1, .Would_Block, int(s.fd)
		}
		return -1, .Closed, -1
	}
}

sock_read_line :: proc(id: int, allocator := context.allocator) -> (line: string, st: Io_Status, fd: int) {
	sync.mutex_lock(&sock_lock)
	defer sync.mutex_unlock(&sock_lock)
	s := sock_slot(id)
	if s == nil do return "", .Closed, -1
	line, st, fd = rbuf_line(&s.r, allocator)
	s.last_write = s.r.want_write
	return
}

sock_read :: proc(id: int, max: int, allocator := context.allocator) -> (data: string, st: Io_Status, fd: int) {
	sync.mutex_lock(&sock_lock)
	defer sync.mutex_unlock(&sock_lock)
	s := sock_slot(id)
	if s == nil do return "", .Closed, -1
	data, st, fd = rbuf_read(&s.r, max, allocator)
	s.last_write = s.r.want_write
	return
}

// Exactly `n` bytes (fewer only at the end of the stream).
sock_read_exact :: proc(id: int, n: int, allocator := context.allocator) -> (data: string, st: Io_Status, fd: int) {
	sync.mutex_lock(&sock_lock)
	defer sync.mutex_unlock(&sock_lock)
	s := sock_slot(id)
	if s == nil do return "", .Closed, -1
	data, st, fd = rbuf_read_exact(&s.r, n, allocator)
	s.last_write = s.r.want_write
	return
}

sock_write :: proc(id: int, data: string, first: bool) -> (msg: string, st: Io_Status, fd: int) {
	sync.mutex_lock(&sock_lock)
	defer sync.mutex_unlock(&sock_lock)
	s := sock_slot(id)
	if s == nil do return "the socket is closed", .Closed, -1
	msg, st, fd = wbuf_write(&s.w, data, first)
	s.last_write = s.w.want_write
	return
}

// Ends the writing half (the peer reads the end of the stream); reading still works.
sock_shutdown_write :: proc(id: int) {
	sync.mutex_lock(&sock_lock)
	defer sync.mutex_unlock(&sock_lock)
	if s := sock_slot(id); s != nil && s.w.fd >= 0 {
		posix.shutdown(s.fd, .WR)
		s.w.fd = -1
	}
}

// Starts TLS on a connected socket (verifying that the certificate names `host`) or advances
// its handshake: .Got, .Would_Block on `fd` (see sock_waits_writable), or .Closed with the
// failure. Call again after each Would_Block.
net_tls_step :: proc(id: int, host: string) -> (st: Io_Status, fd: int, msg: string) {
	sync.mutex_lock(&sock_lock)
	defer sync.mutex_unlock(&sock_lock)
	s := sock_slot(id)
	if s == nil do return .Closed, -1, "the socket is closed"
	if s.tls == nil {
		ssl, m := tls_client_new(int(s.fd), host)
		if ssl == nil do return .Closed, -1, m
		s.tls = ssl
	}
	hs, ww, m := tls_handshake(s.tls)
	switch hs {
	case .Got:
		s.r.tls, s.w.tls = s.tls, s.tls // from now on reads and writes are encrypted
		return .Got, -1, ""
	case .Would_Block:
		s.last_write = ww
		return .Would_Block, int(s.fd), ""
	case .Eof, .Closed:
	}
	return .Closed, -1, m
}

// Whether the operation that last reported Would_Block on this socket waits for it to be
// writable (a write, a connect, or TLS needing to send while reading) rather than readable.
sock_waits_writable :: proc(id: int) -> bool {
	sync.mutex_lock(&sock_lock)
	defer sync.mutex_unlock(&sock_lock)
	s := sock_slot(id)
	return s != nil && s.last_write
}

@(private)
close_slot :: proc(s: ^Sock_Slot) {
	if s.tls != nil do tls_free(s.tls)
	if s.fd >= 0 do posix.close(s.fd)
	delete(s.r.buf)
	delete(s.w.buf)
	delete(s.pending)
	s.r.buf, s.w.buf, s.pending = nil, nil, nil
	s.fd = -1
	s.closed = true
}

sock_close :: proc(id: int) {
	sync.mutex_lock(&sock_lock)
	defer sync.mutex_unlock(&sock_lock)
	if s := sock_slot(id); s != nil do close_slot(s)
}
