#+build !linux
package native

// Elsewhere there is no pidfd: waiting on a child polls with a short timeout.
open_pidfd :: proc(pid: int) -> int {
	return -1
}
