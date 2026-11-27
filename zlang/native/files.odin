package native

import "base:runtime"
import "core:os"
import "core:strings"
import "core:sync"

// Native file handles: the resource behind the prelude's `File` (spec §6.5). Both engines
// share this table, so a handle is a small integer inside a `FileHandle(Int)` value. A
// handle is closed exactly once: the checker proves that every `File` is closed by its owner
// (explicitly, or when the owning scope ends) and never used afterwards; the `closed` checks
// here are the run-time backstop for the boundaries the static check documents.

@(private)
Slot :: struct {
	f:      ^os.File,
	buf:    [dynamic]u8, // read-ahead not yet returned by `read_line`
	eof:    bool,
	closed: bool,
}

@(private)
files: [dynamic]Slot
@(private)
lock: sync.Mutex

Open_Error :: enum {
	None,
	Not_Found,
	Access_Denied,
	Failed,
}

// mode: "r" read, "w" create or truncate, "a" create or append.
open :: proc(path, mode: string) -> (id: int, kind: Open_Error, msg: string) {
	flags: os.File_Flags
	switch mode {
	case "w":
		flags = {.Write, .Create, .Trunc}
	case "a":
		flags = {.Write, .Create, .Append}
	case:
		flags = {.Read}
	}
	f, err := os.open(path, flags)
	if err != nil {
		#partial switch e in err {
		case os.General_Error:
			#partial switch e {
			case .Not_Exist:
				return -1, .Not_Found, ""
			}
		}
		s := os.error_string(err)
		if strings.contains(s, "ermission") do return -1, .Access_Denied, ""
		return -1, .Failed, s
	}
	sync.mutex_lock(&lock)
	defer sync.mutex_unlock(&lock)
	if files.allocator.procedure == nil do files.allocator = runtime.heap_allocator()
	append(&files, Slot{f = f, buf = make([dynamic]u8, runtime.heap_allocator())})
	return len(files) - 1, .None, ""
}

@(private)
slot :: proc(id: int) -> ^Slot {
	if id < 0 || id >= len(files) do return nil
	return &files[id]
}

// The next line without its terminator; ok is false at end of file. used is false when the
// handle is not open (closed, or never opened by this process: a replayed run).
read_line :: proc(id: int, allocator := context.allocator) -> (line: string, ok: bool, used: bool) {
	sync.mutex_lock(&lock)
	defer sync.mutex_unlock(&lock)
	s := slot(id)
	if s == nil || s.closed do return "", false, false
	chunk: [4096]u8
	for {
		if i, found := index_nl(s.buf[:]); found {
			out := strings.clone(string(s.buf[:i]), allocator)
			remove_range(&s.buf, 0, i + 1)
			return strings.trim_suffix(out, "\r"), true, true
		}
		if s.eof {
			if len(s.buf) == 0 do return "", false, true
			out := strings.clone(string(s.buf[:]), allocator)
			clear(&s.buf)
			return out, true, true
		}
		n, err := os.read(s.f, chunk[:])
		if n > 0 do append(&s.buf, ..chunk[:n])
		if err != nil || n == 0 do s.eof = true
	}
}

@(private)
index_nl :: proc(b: []u8) -> (int, bool) {
	for c, i in b do if c == '\n' do return i, true
	return 0, false
}

// Writes all of text; returns an error message, or "" on success.
write :: proc(id: int, text: string) -> (msg: string, used: bool) {
	sync.mutex_lock(&lock)
	defer sync.mutex_unlock(&lock)
	s := slot(id)
	if s == nil || s.closed do return "", false
	_, err := os.write(s.f, transmute([]u8)text)
	if err != nil do return os.error_string(err), true
	return "", true
}

// Closes the handle. Closing a handle this process never opened (a replayed run) or one
// that is already closed does nothing.
close :: proc(id: int) {
	sync.mutex_lock(&lock)
	defer sync.mutex_unlock(&lock)
	s := slot(id)
	if s == nil || s.closed do return
	os.close(s.f)
	delete(s.buf)
	s.buf = nil
	s.closed = true
}

is_open :: proc(id: int) -> bool {
	sync.mutex_lock(&lock)
	defer sync.mutex_unlock(&lock)
	s := slot(id)
	return s != nil && !s.closed
}

// Up to `max` bytes: what is buffered, or one read. ok is false at end of file; used is false
// when the handle is not open.
read_bytes :: proc(id: int, max: int, allocator := context.allocator) -> (data: string, ok: bool, used: bool) {
	sync.mutex_lock(&lock)
	defer sync.mutex_unlock(&lock)
	s := slot(id)
	if s == nil || s.closed do return "", false, false
	if len(s.buf) == 0 && !s.eof {
		chunk: [65536]u8
		n, err := os.read(s.f, chunk[:min(max, len(chunk))])
		if n > 0 do append(&s.buf, ..chunk[:n])
		if err != nil || n == 0 do s.eof = true
	}
	if len(s.buf) == 0 do return "", false, true
	k := min(max, len(s.buf))
	out := strings.clone(string(s.buf[:k]), allocator)
	remove_range(&s.buf, 0, k)
	return out, true, true
}
