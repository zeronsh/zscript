#+build !linux
package native

// `Fs.watch` needs kqueue (macOS, BSD) or ReadDirectoryChangesW (Windows): not yet.

Watch_Event :: struct {
	name: string,
	kind: int,
}

watch_open :: proc(path: string) -> (id: int, k: Fs_Error, msg: string) {
	return -1, .Failed, "Fs.watch is not available on this system yet"
}

watch_next :: proc(id: int, allocator := context.allocator) -> (ev: Watch_Event, st: Io_Status, fd: int) {
	return {}, .Closed, -1
}

watch_close :: proc(id: int) {}
