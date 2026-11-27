package native

import "core:c/libc"

// The host's UTC offset at an instant, in seconds east of UTC (spec §20.2: local time uses the
// host's current offsets only; a full time-zone database is a package). From the C library,
// which reads the system's zone (`TZ`, `/etc/localtime`).
utc_offset :: proc(unix_ns: i64) -> i64 {
	when ODIN_OS == .Windows {
		return 0
	} else {
		secs := libc.time_t(unix_ns / 1_000_000_000)
		tm := libc.localtime(&secs)
		if tm == nil do return 0
		return i64(tm.tm_gmtoff)
	}
}
