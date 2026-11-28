#+build !linux
#+build !darwin
#+build !freebsd
#+build !netbsd
#+build !openbsd
package native

// Elsewhere (Windows is the planned IOCP port) the poller is `poll(2)` over the waiting
// fibers' descriptors, and there is no single descriptor for an embedding host.

Poller :: struct {}

poller_new :: proc() -> ^Poller {return nil}
poller_fd :: proc(p: ^Poller) -> int {return -1}
poller_wait :: proc(p: ^Poller, fds: []int, writing: []bool, timeout_ms: int, allocator := context.temp_allocator) -> []bool {
	return poll_fds(fds, writing, timeout_ms, allocator)
}
poller_free :: proc(p: ^Poller) {}
poller_forget :: proc(fd: int) {}
