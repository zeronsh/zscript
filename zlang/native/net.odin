#+build !windows
package native

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:sync/chan"
import "core:thread"
import "core:time"
import "core:sys/posix"

// TCP sockets for `Net` (spec §20.2). Every socket is non-blocking: connect, accept, read and
// write report `Would_Block` with the descriptor to wait on, and the engine's poller suspends
// only the fiber. Reads and writes go through the same buffers as child pipes (stream.odin).
// Sockets and listeners are resources: closing one (its owner's scope ending) closes the
// descriptor. Ids carry a generation, like children's, so a stale id finds nothing.
//
// Name resolution (getaddrinfo, which blocks) runs on a pool of two helper threads, and the
// waiting fiber is woken through a pipe the poller watches (libuv's division, spec §20.2). A
// numeric address needs no lookup and connects at once.

Net_Err :: enum u8 {
	None,
	Dns,     // the name didn't resolve
	Refused, // nothing listens there
	Failed,  // unreachable, reset, or another connect failure
	Bind,    // listen: the address is in use or not ours
	Tls,     // listenTls: no library, or the certificate and key are unusable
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
	resolving:  ^Resolve_Job, // the name lookup this connect waits for
	host:       string,
	port:       int,
	tls:        rawptr, // the TLS session, once started
	tls_ctx:    rawptr, // a TLS listener's server context: each accepted socket gets a session
	hs_write:   bool,   // the handshake waits for the socket to be writable
	last_write: bool,   // the last Would_Block waits for writability
	unix_path:  string, // a Unix listener's socket file, removed when it closes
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
resolve :: proc(host: string, port: int, passive: bool, datagram := false, numeric := false, family := posix.AF(posix.AF_UNSPEC)) -> (addrs: [dynamic]Addr, err: Net_Err, msg: string) {
	addrs = make([dynamic]Addr, runtime.heap_allocator())
	hints := posix.addrinfo{ai_family = family, ai_socktype = datagram ? .DGRAM : .STREAM}
	if passive do hints.ai_flags = {.PASSIVE}
	if numeric do hints.ai_flags += {.NUMERICHOST}
	// an IPv6 socket reaches IPv4 hosts through mapped addresses
	if family == .INET6 do hints.ai_flags += {.V4MAPPED}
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
		if s.fd >= 0 {
			poller_forget(int(s.fd))
			posix.close(s.fd)
		}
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

// A name lookup on a helper thread; `wake` becomes readable when it is done.
Resolve_Job :: struct {
	host:       string,
	port:       int,
	addrs:      [dynamic]Addr,
	err:        Net_Err,
	msg:        string,
	wake_r, wake_w: posix.FD,
	datagram:   bool,
	family:     posix.AF, // UNSPEC, or the family a datagram socket can reach
	owns_host:  bool,     // a datagram lookup owns `host`; a connect hands it to its socket
	// 0 running, 1 done, 2 abandoned (its socket closed first): whoever comes second frees it
	state:      i32,
}

@(private)
free_job :: proc(job: ^Resolve_Job) {
	poller_forget(int(job.wake_r))
	posix.close(job.wake_r)
	posix.close(job.wake_w)
	delete(job.addrs)
	if job.owns_host do delete(job.host, runtime.heap_allocator())
	free(job, runtime.heap_allocator())
}

@(private)
resolve_queue: chan.Chan(^Resolve_Job)
@(private)
resolve_once: sync.Once

@(private)
resolve_worker :: proc() {
	for {
		job, ok := chan.recv(resolve_queue)
		if !ok do return
		job.addrs, job.err, job.msg = resolve(job.host, job.port, false, datagram = job.datagram, family = job.family)
		if _, ok := intrinsics.atomic_compare_exchange_strong(&job.state, 0, 1); ok {
			b: u8 = 1
			posix.write(job.wake_w, &b, 1)
		} else {
			free_job(job) // nobody waits for it any more
		}
		free_all(context.temp_allocator)
	}
}

@(private)
is_numeric_host :: proc(host: string) -> bool {
	buf: [16]u8
	h := strings.clone_to_cstring(host, context.temp_allocator)
	return int(posix.inet_pton(.INET, h, raw_data(buf[:]))) == 1 || int(posix.inet_pton(.INET6, h, raw_data(buf[:]))) == 1
}

// A lookup of `host:port` on a helper thread, its wake pipe made; nil when no pipe could be.
@(private)
new_job :: proc(host: string, port: int) -> ^Resolve_Job {
	sync.once_do(&resolve_once, proc() {
		resolve_queue, _ = chan.create(chan.Chan(^Resolve_Job), 64, runtime.heap_allocator())
		for _ in 0 ..< 2 do thread.create_and_start(resolve_worker, self_cleanup = true)
	})
	fds: [2]posix.FD
	if posix.pipe(&fds) != .OK do return nil
	for fd in fds do set_nonblocking(fd)
	job := new(Resolve_Job, runtime.heap_allocator())
	job.host = strings.clone(host, runtime.heap_allocator())
	job.port = port
	job.wake_r, job.wake_w = fds[0], fds[1]
	return job
}

// Drops a lookup nobody waits for: a running one is freed by its worker, a finished one here.
@(private)
abandon_job :: proc(job: ^Resolve_Job) {
	if _, ok := intrinsics.atomic_compare_exchange_strong(&job.state, 0, 2); !ok do free_job(job)
}

// Starts connecting to `host:port`: a numeric address at once, a name after its lookup on a
// helper thread. Finish with net_connect_finish, which waits for both.
net_connect_start :: proc(host: string, port: int) -> (id: int, err: Net_Err, msg: string) {
	if !is_numeric_host(host) {
		job := new_job(host, port)
		if job == nil do return -1, .Failed, "could not create a pipe"
		sync.mutex_lock(&sock_lock)
		id = new_sock(-1, false)
		s := sock_slot(id)
		s.resolving = job
		s.connecting = true
		s.host, s.port = job.host, port
		sync.mutex_unlock(&sock_lock)
		chan.send(resolve_queue, job)
		return id, .None, ""
	}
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
	if job := s.resolving; job != nil {
		// the lookup's thread writes to the pipe when it is done
		b: u8
		if posix.read(job.wake_r, &b, 1) != 1 {
			s.last_write = false
			return .Would_Block, int(job.wake_r), .None, ""
		}
		s.resolving = nil
		if job.err != .None {
			msg = fmt.aprintf("%s: %s", job.host, job.msg)
			e := job.err
			free_job(job)
			return .Closed, -1, e, msg
		}
		delete(s.pending)
		s.pending = job.addrs
		job.addrs = nil
		free_job(job)
		in_progress, ok := start_connect(s)
		if !ok {
			refused := strings.contains(s.last_err, "refused")
			return .Closed, -1, refused ? .Refused : .Failed, fmt.aprintf("%s:%d: %s", s.host, s.port, s.last_err)
		}
		s.connecting = in_progress
	}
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
			ctx := s.tls_ctx // new_sock may move the slots
			conn = new_sock(c, false)
			// a TLS listener's connection starts its handshake in net_tls_accept_step
			if ctx != nil do sock_slot(conn).tls = tls_server_new(ctx, int(c))
			return conn, .Got, -1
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
net_tls_step :: proc(id: int, host: string, cfg: Tls_Config = {}) -> (st: Io_Status, fd: int, msg: string) {
	sync.mutex_lock(&sock_lock)
	defer sync.mutex_unlock(&sock_lock)
	s := sock_slot(id)
	if s == nil do return .Closed, -1, "the socket is closed"
	if s.tls == nil {
		ssl, m := tls_client_new(int(s.fd), host, cfg)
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

// Listens on host:port like net_listen, with every accepted connection speaking TLS as the
// server whose certificate (and chain) and key are the given PEM text.
net_listen_tls :: proc(host: string, port: int, cert: string, key: string, cfg: Tls_Config = {}) -> (id: int, err: Net_Err, msg: string) {
	ctx, m := tls_server_ctx(cert, key, cfg)
	if ctx == nil do return -1, .Tls, m
	id, err, msg = net_listen(host, port)
	if err != .None {
		tls_ctx_free(ctx)
		return
	}
	sync.mutex_lock(&sock_lock)
	defer sync.mutex_unlock(&sock_lock)
	sock_slot(id).tls_ctx = ctx
	return
}

// Advances an accepted connection's server handshake: .Got at once for a plain connection
// or one already done, .Would_Block, or .Closed with the failure.
net_tls_accept_step :: proc(id: int) -> (st: Io_Status, fd: int, msg: string) {
	sync.mutex_lock(&sock_lock)
	defer sync.mutex_unlock(&sock_lock)
	s := sock_slot(id)
	if s == nil do return .Closed, -1, "the socket is closed"
	if s.tls == nil || s.r.tls != nil do return .Got, -1, ""
	hs, ww, m := tls_handshake(s.tls)
	switch hs {
	case .Got:
		s.r.tls, s.w.tls = s.tls, s.tls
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
	if job := s.resolving; job != nil {
		s.resolving = nil
		abandon_job(job)
	}
	if s.tls != nil do tls_free(s.tls)
	if s.tls_ctx != nil do tls_ctx_free(s.tls_ctx)
	s.tls, s.tls_ctx = nil, nil
	if s.fd >= 0 {
		poller_forget(int(s.fd))
		posix.close(s.fd)
	}
	if s.unix_path != "" {
		posix.unlink(strings.clone_to_cstring(s.unix_path, context.temp_allocator))
		delete(s.unix_path)
		s.unix_path = ""
	}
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

// ---------------------------------------------------------------- the HTTP client's idle connections

// An open connection an HTTP exchange finished with, kept for the next request to the same
// `scheme://host:port`. Nothing watches it (zero idle CPU): it is checked when taken, and
// connections idle past POOL_IDLE are closed then or when another is parked.
@(private)
Pooled :: struct {
	key:   string,
	fd:    posix.FD,
	tls:   rawptr,
	since: time.Tick,
}

@(private)
pool: [dynamic]Pooled
@(private)
POOL_PER_KEY :: 4
@(private)
POOL_MAX :: 64
@(private)
POOL_IDLE :: 90 * time.Second // Go's IdleConnTimeout

@(private)
pool_close :: proc(i: int) {
	p := pool[i]
	if p.tls != nil do tls_free(p.tls)
	posix.close(p.fd)
	delete(p.key, runtime.heap_allocator())
	ordered_remove(&pool, i)
}

// Parks connection `id` for reuse under `key`: true when it was (its slot is then closed
// without closing the connection), false when it can't be (it has unread bytes, or is
// mid-handshake), and the caller's close closes it as usual.
net_pool_put :: proc(id: int, key: string) -> bool {
	sync.mutex_lock(&sock_lock)
	defer sync.mutex_unlock(&sock_lock)
	s := sock_slot(id)
	if s == nil || s.listener || s.fd < 0 || s.connecting || len(s.r.buf) > 0 || s.r.eof || len(s.w.buf) > 0 || (s.tls != nil && s.r.tls == nil) || s.unix_path != "" do return false
	now := time.tick_now()
	same := 0
	for i := len(pool) - 1; i >= 0; i -= 1 {
		if time.tick_diff(pool[i].since, now) > POOL_IDLE {
			pool_close(i)
		} else if pool[i].key == key {
			same += 1
		}
	}
	// the oldest goes first: of this key's, else of all
	if same >= POOL_PER_KEY {
		for p, i in pool do if p.key == key {
			pool_close(i)
			break
		}
	}
	if len(pool) >= POOL_MAX do pool_close(0)
	if pool.allocator.procedure == nil do pool.allocator = runtime.heap_allocator()
	// an idle connection is no longer watched: its peer closing it must not wake the poller
	poller_forget(int(s.fd))
	append(&pool, Pooled{key = strings.clone(key, runtime.heap_allocator()), fd = s.fd, tls = s.tls, since = now})
	s.fd, s.r.fd, s.w.fd = -1, -1, -1
	s.tls, s.r.tls, s.w.tls = nil, nil, nil
	close_slot(s)
	return true
}

// A parked connection to `key` as a new socket id, the most recently used first; -1 when
// there is none. One the peer has closed (or sent something unasked) is closed instead.
net_pool_take :: proc(key: string) -> int {
	sync.mutex_lock(&sock_lock)
	defer sync.mutex_unlock(&sock_lock)
	now := time.tick_now()
	for i := len(pool) - 1; i >= 0; i -= 1 {
		if pool[i].key != key do continue
		p := pool[i]
		if time.tick_diff(p.since, now) > POOL_IDLE {
			pool_close(i)
			continue
		}
		// an idle HTTP connection has nothing to say: readable means closed (or broken)
		pfd := posix.pollfd{fd = p.fd, events = {.IN}}
		if posix.poll(&pfd, 1, 0) != 0 {
			pool_close(i)
			continue
		}
		delete(p.key, runtime.heap_allocator())
		ordered_remove(&pool, i)
		id := new_sock(p.fd, false)
		ns := sock_slot(id)
		ns.tls, ns.r.tls, ns.w.tls = p.tls, p.tls, p.tls
		return id
	}
	return -1
}

// ---------------------------------------------------------------- UDP (spec §20.2)

// A datagram socket bound to `host:port` (port 0 picks one). Its id is an ordinary socket
// slot, so `net_local_port` and `sock_close` serve it too.
udp_bind :: proc(host: string, port: int) -> (id: int, err: Net_Err, msg: string) {
	addrs, rerr, rmsg := resolve(host, port, true, datagram = true)
	defer delete(addrs)
	if rerr != .None do return -1, rerr, fmt.aprintf("%s: %s", host, rmsg)
	last := ""
	for a in addrs {
		fd := posix.socket(a.family, .DGRAM)
		if fd < 0 do continue
		a := a
		if posix.bind(fd, (^posix.sockaddr)(&a.storage), a.len) != .OK {
			last = string(posix.strerror(posix.errno()))
			posix.close(fd)
			continue
		}
		set_nonblocking(fd)
		sync.mutex_lock(&sock_lock)
		defer sync.mutex_unlock(&sock_lock)
		return new_sock(fd, false), .None, ""
	}
	return -1, .Bind, fmt.aprintf("%s:%d: %s", host, port, last)
}

// Sends one datagram to `host:port`. A name (`localhost` too) is looked up on a helper thread
// first, for the socket's own address family: the send is Would_Block on the lookup's wake pipe
// meanwhile, and the next call with the same target picks the answer up. Would_Block also when
// the send buffer is full.
udp_send_to :: proc(id: int, host: string, port: int, data: string) -> (st: Io_Status, fd: int, msg: string) {
	sync.mutex_lock(&sock_lock)
	defer sync.mutex_unlock(&sock_lock)
	s := sock_slot(id)
	if s == nil do return .Closed, -1, "the socket is closed"
	// the socket's own family decides which of a name's addresses it can reach
	own: posix.sockaddr_storage
	own_len := posix.socklen_t(size_of(own))
	posix.getsockname(s.fd, (^posix.sockaddr)(&own), &own_len)
	family := own.ss_family == .INET6 ? posix.AF.INET6 : posix.AF.INET
	addrs: [dynamic]Addr
	defer delete(addrs)
	if is_numeric_host(host) {
		rerr: Net_Err
		rmsg: string
		addrs, rerr, rmsg = resolve(host, port, false, datagram = true, numeric = true, family = family)
		if rerr != .None do return .Closed, -1, fmt.aprintf("%s: %s", host, rmsg)
	} else {
		job := s.resolving
		if job != nil && (job.host != host || job.port != port) {
			// a send cancelled mid-lookup left this one behind
			s.resolving = nil
			abandon_job(job)
			job = nil
		}
		if job == nil {
			job = new_job(host, port)
			if job == nil do return .Closed, -1, "could not create a pipe"
			job.datagram, job.family, job.owns_host = true, family, true
			s.resolving = job
			chan.send(resolve_queue, job)
		}
		b: u8
		if posix.read(job.wake_r, &b, 1) != 1 {
			s.last_write = false
			return .Would_Block, int(job.wake_r), ""
		}
		s.resolving = nil
		defer free_job(job)
		if job.err != .None do return .Closed, -1, fmt.aprintf("%s: %s", host, job.msg)
		addrs, job.addrs = job.addrs, nil
	}
	if len(addrs) == 0 do return .Closed, -1, fmt.aprintf("%s: no address this socket can reach", host)
	a := addrs[0]
	n := posix.sendto(s.fd, raw_data(data), uint(len(data)), {}, (^posix.sockaddr)(&a.storage), a.len)
	if n < 0 {
		e := posix.errno()
		if e == .EAGAIN || e == .EWOULDBLOCK {
			s.last_write = true
			return .Would_Block, int(s.fd), ""
		}
		return .Closed, -1, strings.clone(string(posix.strerror(e)))
	}
	return .Got, -1, ""
}

// Receives one datagram of up to `max_bytes` bytes, with the sender's address and port.
// Would_Block when none has arrived.
udp_recv_from :: proc(id: int, max_bytes: int, allocator := context.allocator) -> (data: string, host: string, port: int, st: Io_Status, fd: int, msg: string) {
	sync.mutex_lock(&sock_lock)
	defer sync.mutex_unlock(&sock_lock)
	s := sock_slot(id)
	if s == nil do return "", "", 0, .Closed, -1, "the socket is closed"
	buf := make([]u8, max(max_bytes, 1), allocator)
	from: posix.sockaddr_storage
	from_len := posix.socklen_t(size_of(from))
	n := posix.recvfrom(s.fd, raw_data(buf), uint(len(buf)), {}, (^posix.sockaddr)(&from), &from_len)
	if n < 0 {
		e := posix.errno()
		if e == .EAGAIN || e == .EWOULDBLOCK {
			s.last_write = false
			return "", "", 0, .Would_Block, int(s.fd), ""
		}
		return "", "", 0, .Closed, -1, strings.clone(string(posix.strerror(e)), allocator)
	}
	hostbuf: [64]u8
	servbuf: [16]u8
	posix.getnameinfo((^posix.sockaddr)(&from), from_len, raw_data(hostbuf[:]), size_of(hostbuf), raw_data(servbuf[:]), size_of(servbuf), {.NUMERICHOST, .NUMERICSERV})
	h := strings.clone(string(cstring(raw_data(hostbuf[:]))), allocator)
	p := 0
	for ch in string(cstring(raw_data(servbuf[:]))) do if ch >= '0' && ch <= '9' do p = p * 10 + int(ch - '0')
	return string(buf[:n]), h, p, .Got, -1, ""
}

// ---------------------------------------------------------------- Unix sockets (spec §20.2)

@(private)
unix_addr :: proc(path: string) -> (addr: posix.sockaddr_un, ok: bool) {
	addr.sun_family = .UNIX
	if len(path) == 0 || len(path) >= len(addr.sun_path) do return addr, false
	for i in 0 ..< len(path) do addr.sun_path[i] = cast(type_of(addr.sun_path[0]))path[i]
	return addr, true
}

// Connects to the Unix socket at `path`. A local connect completes (or fails) at once.
unix_connect :: proc(path: string) -> (id: int, err: Net_Err, msg: string) {
	addr, ok := unix_addr(path)
	if !ok do return -1, .Failed, fmt.aprintf("%s: a socket path is 1 to %d bytes", path, len(addr.sun_path) - 1)
	fd := posix.socket(.UNIX, .STREAM)
	if fd < 0 do return -1, .Failed, fmt.aprintf("%s: %s", path, string(posix.strerror(posix.errno())))
	if posix.connect(fd, (^posix.sockaddr)(&addr), posix.socklen_t(size_of(addr))) != .OK {
		e := posix.errno()
		posix.close(fd)
		if e == .ENOENT || e == .ECONNREFUSED do return -1, .Refused, fmt.aprintf("%s: nothing listens there", path)
		return -1, .Failed, fmt.aprintf("%s: %s", path, string(posix.strerror(e)))
	}
	set_nonblocking(fd)
	sync.mutex_lock(&sock_lock)
	defer sync.mutex_unlock(&sock_lock)
	return new_sock(fd, false), .None, ""
}

// Listens on a new Unix socket at `path` (it must not exist); closing the listener removes
// the file.
unix_listen :: proc(path: string) -> (id: int, err: Net_Err, msg: string) {
	addr, ok := unix_addr(path)
	if !ok do return -1, .Bind, fmt.aprintf("%s: a socket path is 1 to %d bytes", path, len(addr.sun_path) - 1)
	fd := posix.socket(.UNIX, .STREAM)
	if fd < 0 do return -1, .Bind, fmt.aprintf("%s: %s", path, string(posix.strerror(posix.errno())))
	if posix.bind(fd, (^posix.sockaddr)(&addr), posix.socklen_t(size_of(addr))) != .OK || posix.listen(fd, 128) != .OK {
		e := posix.errno()
		posix.close(fd)
		return -1, .Bind, fmt.aprintf("%s: %s", path, string(posix.strerror(e)))
	}
	set_nonblocking(fd)
	sync.mutex_lock(&sock_lock)
	defer sync.mutex_unlock(&sock_lock)
	id = new_sock(fd, true)
	if s := sock_slot(id); s != nil do s.unix_path = strings.clone(path, runtime.heap_allocator())
	return id, .None, ""
}

// The application protocol a TLS socket's handshake agreed on (ALPN), or "".
net_alpn :: proc(id: int) -> string {
	sync.mutex_lock(&sock_lock)
	defer sync.mutex_unlock(&sock_lock)
	s := sock_slot(id)
	if s == nil || s.r.tls == nil do return ""
	return tls_alpn(s.r.tls)
}

// The certificate the peer of a TLS socket presented (a server's, or a client's when the server
// asked for one): subject, issuer, PEM.
net_peer_certificate :: proc(id: int, allocator := context.allocator) -> (subject, issuer, pem: string, ok: bool) {
	sync.mutex_lock(&sock_lock)
	defer sync.mutex_unlock(&sock_lock)
	s := sock_slot(id)
	if s == nil || s.r.tls == nil do return
	return tls_peer_certificate(s.r.tls, allocator)
}
