#+build darwin, freebsd, netbsd, openbsd
package native

import "base:runtime"
import "core:sync"
import "core:sys/kqueue"
import "core:sys/posix"

// The VM's poller on macOS and the BSDs (spec §20.2): one kqueue per VM, as epoll is on Linux
// (poller_linux.odin). Registrations follow the fibers that wait, one filter per direction, so
// only the changes cost system calls; a wait is O(ready), and the kqueue descriptor is itself
// pollable, so an embedding host can wait on it in its own loop (§12.3).

Poller :: struct {
	kq:         kqueue.KQ,
	registered: map[int]Interest, // fd → the filters it is registered for
}

Interest :: struct {
	read, write: bool,
}

@(private = "file")
pollers: [dynamic]^Poller
@(private = "file")
pollers_lock: sync.Mutex

// Called by the native layer whenever it closes a descriptor a fiber might wait on (the kernel
// drops a closed descriptor's filters; its number may come back as a new descriptor).
poller_forget :: proc(fd: int) {
	sync.mutex_lock(&pollers_lock)
	defer sync.mutex_unlock(&pollers_lock)
	for p in pollers do delete_key(&p.registered, fd)
}

poller_new :: proc() -> ^Poller {
	p := new(Poller, runtime.heap_allocator())
	kq, err := kqueue.kqueue()
	if err != .NONE {
		p.kq = -1
		return p
	}
	posix.fcntl(kq, .SETFD, posix.FD_CLOEXEC)
	p.kq = kq
	p.registered = make(map[int]Interest, 16, runtime.heap_allocator())
	sync.mutex_lock(&pollers_lock)
	if pollers.allocator.procedure == nil do pollers.allocator = runtime.heap_allocator()
	append(&pollers, p)
	sync.mutex_unlock(&pollers_lock)
	return p
}

// The descriptor that becomes readable when a waiting fiber can go on (-1: none).
poller_fd :: proc(p: ^Poller) -> int {
	return p == nil ? -1 : int(p.kq)
}

@(private = "file")
change :: proc(changes: ^[dynamic]kqueue.KEvent, fd: int, filter: kqueue.Filter, add: bool) {
	ev: kqueue.KEvent
	ev.ident = uintptr(fd)
	ev.filter = filter
	ev.flags = add ? {.Add, .Enable} : {.Delete}
	append(changes, ev)
}

// Brings the registrations in line with `fds` (and the signal wake pipe), then waits up to
// `timeout_ms` (-1: no limit; 0: just look). Returns which of `fds` are ready.
poller_wait :: proc(p: ^Poller, fds: []int, writing: []bool, timeout_ms: int, allocator := context.temp_allocator) -> []bool {
	if p == nil || p.kq < 0 do return poll_fds(fds, writing, timeout_ms, allocator)
	want := make(map[int]Interest, len(fds) + 1, context.temp_allocator)
	for fd, i in fds {
		if fd < 0 do continue
		w := want[fd]
		if writing != nil && writing[i] do w.write = true
		else do w.read = true
		want[fd] = w
	}
	if wake_r >= 0 {
		w := want[int(wake_r)]
		w.read = true
		want[int(wake_r)] = w
	}
	changes := make([dynamic]kqueue.KEvent, context.temp_allocator)
	for fd, w in want {
		old := p.registered[fd]
		if w.read != old.read do change(&changes, fd, .Read, w.read)
		if w.write != old.write do change(&changes, fd, .Write, w.write)
		p.registered[fd] = w
	}
	gone := make([dynamic]int, context.temp_allocator)
	for fd, old in p.registered {
		if fd in want do continue
		if old.read do change(&changes, fd, .Read, false)
		if old.write do change(&changes, fd, .Write, false)
		append(&gone, fd)
	}
	for fd in gone do delete_key(&p.registered, fd)
	// changes for descriptors closed meanwhile fail one by one (.Error in the result); the
	// rest still apply, so the change list goes in with the wait
	events := make([]kqueue.KEvent, max(len(want) * 2 + len(changes), 1), context.temp_allocator)
	ts: posix.timespec
	tsp: ^posix.timespec
	if timeout_ms >= 0 {
		ts.tv_sec = posix.time_t(timeout_ms / 1000)
		ts.tv_nsec = i64(timeout_ms % 1000) * 1_000_000
		tsp = &ts
	}
	n, _ := kqueue.kevent(p.kq, changes[:], events, tsp)
	got := make(map[int]Interest, int(max(n, 0)), context.temp_allocator)
	woke := false
	for i in 0 ..< int(max(n, 0)) {
		ev := events[i]
		fd := int(ev.ident)
		if .Error in ev.flags && ev.data != 0 {
			// a change that failed (the descriptor was closed and maybe reused): forget it,
			// so the next wait registers it again
			delete_key(&p.registered, fd)
			continue
		}
		g := got[fd]
		#partial switch ev.filter {
		case .Read:  g.read = true
		case .Write: g.write = true
		}
		got[fd] = g
		if fd == int(wake_r) do woke = true
	}
	ready := make([]bool, len(fds), allocator)
	for fd, i in fds {
		g, has := got[fd]
		if !has do continue
		ready[i] = writing != nil && writing[i] ? g.write : g.read
	}
	if woke do drain_wake()
	return ready
}

poller_free :: proc(p: ^Poller) {
	if p == nil do return
	sync.mutex_lock(&pollers_lock)
	for x, i in pollers do if x == p {unordered_remove(&pollers, i); break}
	sync.mutex_unlock(&pollers_lock)
	if p.kq >= 0 do posix.close(p.kq)
	delete(p.registered)
	free(p, runtime.heap_allocator())
}
