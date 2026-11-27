#+build linux
package native

import "base:runtime"
import "core:sync"
import "core:sys/linux"

// The VM's poller on Linux (spec §20.2): one epoll instance per VM. Registrations follow the
// fibers that wait (only the changes cost system calls), a wait is O(ready), and the epoll
// descriptor is itself pollable: an embedding host waits on it in its own loop (§12.3).

Poller :: struct {
	epfd:       linux.Fd,
	registered: map[int]linux.EPoll_Event_Set, // fd → the events it is registered for
}

// Every live poller, so closing a descriptor can tell them all (the kernel drops a closed fd
// from epoll, and its number may come back as a new descriptor that must be added again).
@(private = "file")
pollers: [dynamic]^Poller
@(private = "file")
pollers_lock: sync.Mutex

// Called by the native layer whenever it closes a descriptor a fiber might wait on.
poller_forget :: proc(fd: int) {
	sync.mutex_lock(&pollers_lock)
	defer sync.mutex_unlock(&pollers_lock)
	for p in pollers do delete_key(&p.registered, fd)
}

poller_new :: proc() -> ^Poller {
	p := new(Poller, runtime.heap_allocator())
	fd, err := linux.epoll_create1({.FDCLOEXEC})
	if err != .NONE {
		p.epfd = -1
		return p
	}
	p.epfd = fd
	p.registered = make(map[int]linux.EPoll_Event_Set, 16, runtime.heap_allocator())
	sync.mutex_lock(&pollers_lock)
	if pollers.allocator.procedure == nil do pollers.allocator = runtime.heap_allocator()
	append(&pollers, p)
	sync.mutex_unlock(&pollers_lock)
	return p
}

// The descriptor that becomes readable when a waiting fiber can go on (-1: none).
poller_fd :: proc(p: ^Poller) -> int {
	return p == nil ? -1 : int(p.epfd)
}

@(private = "file")
set_interest :: proc(p: ^Poller, fd: int, events: linux.EPoll_Event_Set) {
	ev := linux.EPoll_Event{events = events}
	ev.data.fd = linux.Fd(fd)
	if old, has := p.registered[fd]; has {
		if old == events do return
		if linux.epoll_ctl(p.epfd, .MOD, linux.Fd(fd), &ev) == .ENOENT {
			linux.epoll_ctl(p.epfd, .ADD, linux.Fd(fd), &ev) // closed and reused since
		}
	} else if linux.epoll_ctl(p.epfd, .ADD, linux.Fd(fd), &ev) == .EEXIST {
		linux.epoll_ctl(p.epfd, .MOD, linux.Fd(fd), &ev)
	}
	p.registered[fd] = events
}

// Brings the registrations in line with `fds` (and the signal wake pipe), then waits up to
// `timeout_ms` (-1: no limit; 0: just look). Returns which of `fds` are ready.
poller_wait :: proc(p: ^Poller, fds: []int, writing: []bool, timeout_ms: int, allocator := context.temp_allocator) -> []bool {
	if p == nil || p.epfd < 0 do return poll_fds(fds, writing, timeout_ms, allocator)
	want := make(map[int]linux.EPoll_Event_Set, len(fds) + 1, context.temp_allocator)
	for fd, i in fds {
		if fd < 0 do continue
		w := want[fd]
		w += writing != nil && writing[i] ? {.OUT} : {.IN}
		want[fd] = w
	}
	if wake_r >= 0 do want[int(wake_r)] = {.IN}
	for fd, events in want do set_interest(p, fd, events)
	gone := make([dynamic]int, context.temp_allocator)
	for fd in p.registered do if !(fd in want) do append(&gone, fd)
	for fd in gone {
		linux.epoll_ctl(p.epfd, .DEL, linux.Fd(fd), nil)
		delete_key(&p.registered, fd)
	}
	events := make([]linux.EPoll_Event, max(len(want), 1), context.temp_allocator)
	n, _ := linux.epoll_wait(p.epfd, raw_data(events), i32(len(events)), i32(timeout_ms))
	got := make(map[int]linux.EPoll_Event_Set, int(max(n, 0)), context.temp_allocator)
	for i in 0 ..< int(max(n, 0)) do got[int(events[i].data.fd)] = events[i].events
	ready := make([]bool, len(fds), allocator)
	for fd, i in fds {
		ev, has := got[fd]
		if !has do continue
		need: linux.EPoll_Event_Set = writing != nil && writing[i] ? {.OUT} : {.IN}
		ready[i] = ev & (need + {.ERR, .HUP}) != {}
	}
	if wake_r >= 0 && int(wake_r) in got do drain_wake()
	return ready
}

poller_free :: proc(p: ^Poller) {
	if p == nil do return
	sync.mutex_lock(&pollers_lock)
	for x, i in pollers do if x == p {unordered_remove(&pollers, i); break}
	sync.mutex_unlock(&pollers_lock)
	if p.epfd >= 0 do linux.close(p.epfd)
	delete(p.registered)
	free(p, runtime.heap_allocator())
}
