#+build darwin, freebsd, netbsd, openbsd
package native

import "base:runtime"
import "core:strings"
import "core:sync"
import "core:sys/kqueue"
import "core:sys/posix"

// `Fs.watch` (spec §20.2) on macOS and the BSDs: a kqueue per watcher with a vnode filter on
// the watched path and, for a directory, on each entry in it. kqueue says that a directory
// changed, not which entry did, so a change to the directory is turned into names by comparing
// its listing with the last one (fsnotify's kqueue backend does the same); a change to an
// entry's own vnode names that entry. The kqueue descriptor is pollable, so a fiber waits on
// it like on a socket. Same events as Linux (watch_linux.odin): created, modified, removed,
// renamed, with the path relative to the watched directory ("" for the watched path itself).

Watch_Event :: struct {
	name: string,
	kind: int, // 0 created, 1 modified, 2 removed, 3 renamed
}

@(private = "file")
Watch_Slot :: struct {
	kq:      kqueue.KQ,
	root:    posix.FD,
	path:    string,
	is_dir:  bool,
	entries: map[string]posix.FD, // a directory's entries, each with its own descriptor
	names:   map[posix.FD]string,
	queue:   [dynamic]Watch_Event,
	closed:  bool,
	gen:     int,
}

@(private = "file")
watches: [dynamic]Watch_Slot
@(private = "file")
watch_lock: sync.Mutex

@(private = "file")
VNODE_ALL :: kqueue.VNode_Flags{.Delete, .Write, .Extend, .Attrib, .Rename, .Revoke}

@(private = "file")
watch_vnode :: proc(kq: kqueue.KQ, fd: posix.FD, add: bool) {
	ev: kqueue.KEvent
	ev.ident = uintptr(fd)
	ev.filter = .VNode
	ev.flags = add ? {.Add, .Enable, .Clear} : {.Delete}
	ev.fflags.vnode = VNODE_ALL
	changes := [1]kqueue.KEvent{ev}
	kqueue.kevent(kq, changes[:], nil, nil)
}

@(private = "file")
open_entry :: proc(w: ^Watch_Slot, name: string) {
	full := strings.concatenate({w.path, "/", name}, context.temp_allocator)
	// non-blocking: an entry may be a FIFO, which a plain open would wait on
	fd := posix.open(strings.clone_to_cstring(full, context.temp_allocator), {.NONBLOCK})
	if fd < 0 do return
	posix.fcntl(fd, .SETFD, posix.FD_CLOEXEC)
	n := strings.clone(name, runtime.heap_allocator())
	w.entries[n] = fd
	w.names[fd] = n
	watch_vnode(w.kq, fd, true)
}

@(private = "file")
close_entry :: proc(w: ^Watch_Slot, name: string) {
	fd, ok := w.entries[name]
	if !ok do return
	watch_vnode(w.kq, fd, false)
	posix.close(fd)
	delete_key(&w.names, fd)
	key := name
	for k in w.entries do if k == name {key = k; break}
	delete_key(&w.entries, name)
	delete(key, runtime.heap_allocator())
}

// The directory's entry names now ("." and ".." left out).
@(private = "file")
list_names :: proc(path: string) -> map[string]bool {
	out := make(map[string]bool, 16, context.temp_allocator)
	d := posix.opendir(strings.clone_to_cstring(path, context.temp_allocator))
	if d == nil do return out
	defer posix.closedir(d)
	for {
		e := posix.readdir(d)
		if e == nil do break
		name := strings.clone_from_cstring(cstring(&e.d_name[0]), context.temp_allocator)
		if name == "." || name == ".." do continue
		out[name] = true
	}
	return out
}

watch_open :: proc(path: string) -> (id: int, k: Fs_Error, msg: string) {
	kq, kerr := kqueue.kqueue()
	if kerr != .NONE do return -1, .Failed, "kqueue is not available"
	posix.fcntl(kq, .SETFD, posix.FD_CLOEXEC)
	root := posix.open(strings.clone_to_cstring(path, context.temp_allocator), {.NONBLOCK})
	if root < 0 {
		err := posix.errno()
		posix.close(kq)
		return -1, errno_error(err)
	}
	posix.fcntl(root, .SETFD, posix.FD_CLOEXEC)
	st: posix.stat_t
	posix.fstat(root, &st)
	h := runtime.heap_allocator()
	w := Watch_Slot{kq = kq, root = root, path = strings.clone(path, h), is_dir = posix.S_ISDIR(st.st_mode)}
	w.entries = make(map[string]posix.FD, 16, h)
	w.names = make(map[posix.FD]string, 16, h)
	w.queue = make([dynamic]Watch_Event, h)
	watch_vnode(kq, root, true)
	if w.is_dir do for name in list_names(path) do open_entry(&w, name)
	sync.mutex_lock(&watch_lock)
	defer sync.mutex_unlock(&watch_lock)
	if watches.allocator.procedure == nil do watches.allocator = h
	for &old, i in watches {
		if old.closed {
			w.gen = old.gen + 1
			old = w
			return i | (w.gen << SLOT_BITS), .None, ""
		}
	}
	append(&watches, w)
	return len(watches) - 1, .None, ""
}

@(private = "file")
watch_slot :: proc(id: int) -> ^Watch_Slot {
	i := id & (1 << SLOT_BITS - 1)
	if id < 0 || i >= len(watches) || watches[i].gen != id >> SLOT_BITS || watches[i].closed do return nil
	return &watches[i]
}

@(private = "file")
push_event :: proc(w: ^Watch_Slot, name: string, kind: int) {
	if len(w.queue) > 0 {
		last := w.queue[len(w.queue) - 1]
		if last.name == name && last.kind == kind do return // one write, reported once
	}
	append(&w.queue, Watch_Event{name = strings.clone(name, runtime.heap_allocator()), kind = kind})
}

// The next change; .Would_Block waits for `fd` to be readable; .Closed when the watcher is.
watch_next :: proc(id: int, allocator := context.allocator) -> (ev: Watch_Event, st: Io_Status, fd: int) {
	sync.mutex_lock(&watch_lock)
	defer sync.mutex_unlock(&watch_lock)
	w := watch_slot(id)
	if w == nil do return {}, .Closed, -1
	if len(w.queue) == 0 {
		events: [64]kqueue.KEvent
		zero: posix.timespec
		n, _ := kqueue.kevent(w.kq, nil, events[:], &zero)
		rescan := false
		for i in 0 ..< int(max(n, 0)) {
			e := events[i]
			efd := posix.FD(e.ident)
			fl := e.fflags.vnode
			if efd == w.root {
				if .Write in fl && w.is_dir do rescan = true
				else if .Write in fl || .Extend in fl || .Attrib in fl do push_event(w, "", 1)
				if .Delete in fl || .Revoke in fl do push_event(w, "", 2)
				if .Rename in fl do push_event(w, "", 3)
				continue
			}
			name, known := w.names[efd]
			if !known do continue
			if .Write in fl || .Extend in fl || .Attrib in fl do push_event(w, name, 1)
			if .Delete in fl || .Rename in fl || .Revoke in fl do rescan = true
		}
		if rescan {
			// the directory's entries changed: names that appeared were created, names that
			// went away were removed (a rename is the pair, as inotify reports it)
			now := list_names(w.path)
			gone := make([dynamic]string, context.temp_allocator)
			for name in w.entries do if !(name in now) do append(&gone, strings.clone(name, context.temp_allocator))
			for name in gone {
				close_entry(w, name)
				push_event(w, name, 2)
			}
			for name in now {
				if name in w.entries do continue
				open_entry(w, name)
				push_event(w, name, 0)
			}
		}
	}
	if len(w.queue) == 0 do return {}, .Would_Block, int(w.kq)
	ev = w.queue[0]
	ordered_remove(&w.queue, 0)
	name := ev.name
	ev.name = strings.clone(name, allocator)
	delete(name, runtime.heap_allocator())
	return ev, .Got, -1
}

watch_close :: proc(id: int) {
	sync.mutex_lock(&watch_lock)
	defer sync.mutex_unlock(&watch_lock)
	w := watch_slot(id)
	if w == nil do return
	names := make([dynamic]string, context.temp_allocator)
	for name in w.entries do append(&names, strings.clone(name, context.temp_allocator))
	for name in names do close_entry(w, name)
	poller_forget(int(w.kq))
	posix.close(w.root)
	posix.close(w.kq)
	for e in w.queue do delete(e.name, runtime.heap_allocator())
	delete(w.queue)
	delete(w.entries)
	delete(w.names)
	w.closed = true
}
