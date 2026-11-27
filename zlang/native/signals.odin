package native

import "base:intrinsics"
import "core:sys/posix"

// Termination signals (spec §20.1). SIGINT and SIGTERM don't kill the process outright: the
// handler only records the signal, and the engine notices at its next safepoint (or when the
// poller wakes) and cancels the program, so scope cleanups run and every child is reaped.
// A second signal of the same kind while the first is being handled kills at once.

@(private)
pending_signal: i32

@(private)
on_signal :: proc "c" (sig: posix.Signal) {
	if intrinsics.atomic_load(&pending_signal) != 0 {
		// asked twice: stop now
		posix.signal(sig, auto_cast posix.SIG_DFL)
		posix.raise(sig)
		return
	}
	intrinsics.atomic_store(&pending_signal, i32(sig))
}

// Installs the handlers. Called once by the CLI; embedders handle signals themselves.
install_signal_handlers :: proc() {
	posix.signal(.SIGINT, on_signal)
	posix.signal(.SIGTERM, on_signal)
}

// The signal waiting to be handled, or 0.
signal_received :: proc() -> int {
	return int(intrinsics.atomic_load(&pending_signal))
}

// The exit status for a program stopped by `sig`: 128 + its number (130 for SIGINT).
signal_status :: proc(sig: int) -> int {
	return 128 + sig
}

// Takes the pending signal (so cleanups that run afterwards aren't interrupted again).
take_signal :: proc() -> int {
	return int(intrinsics.atomic_exchange(&pending_signal, 0))
}
