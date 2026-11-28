#+build !windows
package native

import "base:intrinsics"
import "core:sys/posix"

// Signals (spec §20.1). SIGINT and SIGTERM don't kill the process outright: the handler only
// records the signal, and the engine notices at its next safepoint (or when the poller wakes)
// and cancels the program, so scope cleanups run and every child is reaped. A second signal
// of the same kind while the first is being handled kills at once.
//
// A script that calls `Signal.next(kinds)` takes those signals over: they are queued for it
// instead of cancelling the program. Every signal also writes a byte to a self-pipe that the
// poller always watches, so a signal that arrives just before the poller blocks still wakes
// it (the classic race of checking a flag and then sleeping).

// The signals a script can handle, in `SignalKind` order (prelude).
@(private)
KINDS := [?]posix.Signal{.SIGINT, .SIGTERM, .SIGHUP, .SIGUSR1, .SIGUSR2}

@(private)
pending_signal: i32 // a cancelling signal not yet acted on
@(private)
listened: i32 // bit per kind: the script handles it
@(private)
delivered: i32 // bit per kind: arrived, not yet taken by `Signal.next`
@(private)
wake_r, wake_w: posix.FD = -1, -1

@(private)
kind_of :: proc "contextless" (sig: posix.Signal) -> int {
	for k, i in KINDS do if k == sig do return i
	return -1
}

@(private)
on_signal :: proc "c" (sig: posix.Signal) {
	k := kind_of(sig)
	if k >= 0 && intrinsics.atomic_load(&listened) & (1 << uint(k)) != 0 {
		intrinsics.atomic_or(&delivered, 1 << uint(k))
	} else if intrinsics.atomic_load(&pending_signal) != 0 {
		// asked twice: stop now
		posix.signal(sig, auto_cast posix.SIG_DFL)
		posix.raise(sig)
		return
	} else {
		intrinsics.atomic_store(&pending_signal, i32(sig))
	}
	if wake_w >= 0 {
		b: u8 = 1
		posix.write(wake_w, &b, 1) // async-signal-safe; a full pipe already wakes the poller
	}
}

// Installs the handlers and the wake pipe. Called once by the CLI; embedders handle signals
// themselves.
install_signal_handlers :: proc() {
	fds: [2]posix.FD
	if posix.pipe(&fds) == .OK {
		for fd in fds {
			posix.fcntl(fd, .SETFL, posix.fcntl(fd, .GETFL) | posix.O_NONBLOCK)
			posix.fcntl(fd, .SETFD, posix.FD_CLOEXEC)
		}
		wake_r, wake_w = fds[0], fds[1]
	}
	posix.signal(.SIGINT, on_signal)
	posix.signal(.SIGTERM, on_signal)
}

// The read end of the wake pipe, or -1 (an embedding host, which owns signals).
signal_fd :: proc() -> int {
	return int(wake_r)
}

@(private)
drain_wake :: proc() {
	if wake_r < 0 do return
	buf: [64]u8
	for posix.read(wake_r, raw_data(buf[:]), len(buf)) > 0 {}
}

// The cancelling signal waiting to be handled, or 0.
signal_received :: proc() -> int {
	return int(intrinsics.atomic_load(&pending_signal))
}

// The exit status for a program stopped by `sig`: 128 + its number (130 for SIGINT).
signal_status :: proc(sig: int) -> int {
	return 128 + sig
}

// Takes the pending cancelling signal (so cleanups that run afterwards aren't interrupted again).
take_signal :: proc() -> int {
	return int(intrinsics.atomic_exchange(&pending_signal, 0))
}

// The script takes over these kinds (a bit per `SignalKind`): from now on they are queued for
// `Signal.next` and no longer cancel the program.
listen_signals :: proc(mask: int) {
	for k, i in KINDS {
		if mask & (1 << uint(i)) == 0 do continue
		intrinsics.atomic_or(&listened, i32(1) << uint(i))
		posix.signal(k, on_signal)
	}
}

// One delivered signal among `mask`, as its kind index, or -1 when none has arrived.
take_delivered :: proc(mask: int) -> int {
	for {
		d := intrinsics.atomic_load(&delivered)
		hit := d & i32(mask)
		if hit == 0 do return -1
		k := int(intrinsics.count_trailing_zeros(hit))
		if _, ok := intrinsics.atomic_compare_exchange_strong(&delivered, d, d &~ (i32(1) << uint(k))); ok do return k
	}
}
