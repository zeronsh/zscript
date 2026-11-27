#+build linux
package native

import "core:sys/linux"

// A descriptor that becomes readable when process `pid` exits (Linux 5.3+), so waiting on a
// child goes through the same poller as pipes; -1 when the kernel lacks pidfd_open.
open_pidfd :: proc(pid: int) -> int {
	r := linux.syscall(linux.SYS_pidfd_open, uintptr(pid), uintptr(0))
	if int(r) < 0 do return -1
	return int(r)
}
