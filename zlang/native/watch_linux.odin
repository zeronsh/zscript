#+build linux
package native

import "base:runtime"
import "core:strings"
import "core:sync"
import "core:sys/linux"
import "core:sys/posix"

// `Fs.watch` (spec §20.2) on Linux: an inotify descriptor on the poller. A watcher yields one
// change at a time: the path that changed (relative to the watched directory, or "" for the
// watched file itself) and its kind. Changes queue in the kernel and here until read.

Watch_Event :: struct {
	name: string,
	kind: int, // 0 created, 1 modified, 2 removed, 3 renamed
}

@(private = "file")
Watch_Slot :: struct {
	fd:     linux.Fd,
	queue:  [dynamic]Watch_Event,
	closed: bool,
	gen:    int,
}

@(private = "file")
watches: [dynamic]Watch_Slot
@(private = "file")
watch_lock: sync.Mutex

watch_open :: proc(path: string) -> (id: int, k: Fs_Error, msg: string) {
	fd, err := linux.inotify_init1({.NONBLOCK, .CLOEXEC})
	if err != .NONE do return -1, .Failed, "inotify is not available"
	mask: linux.Inotify_Event_Mask = {.CREATE, .MODIFY, .CLOSE_WRITE, .DELETE, .DELETE_SELF, .MOVED_FROM, .MOVED_TO, .MOVE_SELF}
	p := strings.clone_to_cstring(path, context.temp_allocator)
	if _, werr := linux.inotify_add_watch(fd, p, mask); werr != .NONE {
		linux.close(fd)
		return -1, errno_error(posix.Errno(werr))
	}
	sync.mutex_lock(&watch_lock)
	defer sync.mutex_unlock(&watch_lock)
	h := runtime.heap_allocator()
	if watches.allocator.procedure == nil do watches.allocator = h
	slot := Watch_Slot{fd = fd, queue = make([dynamic]Watch_Event, h)}
	for &w, i in watches {
		if w.closed {
			slot.gen = w.gen + 1
			w = slot
			return i | (slot.gen << SLOT_BITS), .None, ""
		}
	}
	append(&watches, slot)
	return len(watches) - 1, .None, ""
}

@(private = "file")
watch_slot :: proc(id: int) -> ^Watch_Slot {
	i := id & (1 << SLOT_BITS - 1)
	if id < 0 || i >= len(watches) || watches[i].gen != id >> SLOT_BITS || watches[i].closed do return nil
	return &watches[i]
}

// The next change; .Would_Block waits for `fd` to be readable; .Closed when the watcher is.
watch_next :: proc(id: int, allocator := context.allocator) -> (ev: Watch_Event, st: Io_Status, fd: int) {
	sync.mutex_lock(&watch_lock)
	defer sync.mutex_unlock(&watch_lock)
	w := watch_slot(id)
	if w == nil do return {}, .Closed, -1
	if len(w.queue) == 0 {
		words: [1024]u64 // 8-byte aligned, as inotify records are
		buf := ([^]u8)(&words)[:8192]
		for {
			n, err := linux.read(w.fd, buf[:])
			if err == .EAGAIN || n <= 0 do break
			off := 0
			for off + size_of(linux.Inotify_Event) <= n {
				e := (^linux.Inotify_Event)(&buf[off])
				name := ""
				if e.len > 0 {
					raw := buf[off + size_of(linux.Inotify_Event):][:e.len]
					end := 0
					for end < len(raw) && raw[end] != 0 do end += 1
					name = strings.clone(string(raw[:end]), runtime.heap_allocator())
				}
				kind := 1
				switch {
				case .CREATE in e.mask || .MOVED_TO in e.mask:      kind = 0
				case .DELETE in e.mask || .DELETE_SELF in e.mask:  kind = 2
				case .MOVED_FROM in e.mask || .MOVE_SELF in e.mask: kind = 3
				}
				// a write shows up as MODIFY then CLOSE_WRITE: report it once
				dup := len(w.queue) > 0 && w.queue[len(w.queue) - 1].name == name && w.queue[len(w.queue) - 1].kind == kind
				if .IGNORED not_in e.mask && !dup do append(&w.queue, Watch_Event{name = name, kind = kind})
				off += size_of(linux.Inotify_Event) + int(e.len)
			}
		}
	}
	if len(w.queue) == 0 do return {}, .Would_Block, int(w.fd)
	ev = w.queue[0]
	ordered_remove(&w.queue, 0)
	ev.name = strings.clone(ev.name, allocator)
	return ev, .Got, -1
}

watch_close :: proc(id: int) {
	sync.mutex_lock(&watch_lock)
	defer sync.mutex_unlock(&watch_lock)
	if w := watch_slot(id); w != nil {
		poller_forget(int(w.fd))
		linux.close(w.fd)
		delete(w.queue)
		w.queue = nil
		w.closed = true
	}
}
