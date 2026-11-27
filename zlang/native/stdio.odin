package native

import "base:runtime"
import "core:os"
import "core:strings"
import "core:sync"

// Standard input for the `Stdin` root effect (spec §20.2), shared by both engines.

@(private)
in_buf: [dynamic]u8
@(private)
in_eof: bool
@(private)
in_lock: sync.Mutex

@(private)
fill :: proc() -> bool {
	if in_eof do return false
	if in_buf.allocator.procedure == nil do in_buf.allocator = runtime.heap_allocator()
	chunk: [8192]u8
	n, err := os.read(os.stdin, chunk[:])
	if n > 0 do append(&in_buf, ..chunk[:n])
	if err != nil || n == 0 do in_eof = true
	return n > 0
}

// The next line without its terminator; ok is false at end of input.
stdin_read_line :: proc(allocator := context.allocator) -> (line: string, ok: bool) {
	sync.mutex_lock(&in_lock)
	defer sync.mutex_unlock(&in_lock)
	for {
		for c, i in in_buf {
			if c == '\n' {
				out := strings.clone(string(in_buf[:i]), allocator)
				remove_range(&in_buf, 0, i + 1)
				return strings.trim_suffix(out, "\r"), true
			}
		}
		if !fill() {
			if len(in_buf) == 0 do return "", false
			out := strings.clone(string(in_buf[:]), allocator)
			clear(&in_buf)
			return out, true
		}
	}
}

// Everything not read yet.
stdin_read_all :: proc(allocator := context.allocator) -> string {
	sync.mutex_lock(&in_lock)
	defer sync.mutex_unlock(&in_lock)
	for fill() {}
	out := strings.clone(string(in_buf[:]), allocator)
	clear(&in_buf)
	return out
}

stdin_is_tty :: proc() -> bool {
	return os.is_tty(os.stdin)
}

// `Stderr.print` / `Stderr.write`: unbuffered, so errors appear even if the program dies.
stderr_write :: proc(text: string, newline: bool) {
	os.write_string(os.stderr, text)
	if newline do os.write_string(os.stderr, "\n")
}

// Up to `max` bytes of standard input: what is buffered, or one read; "" at the end.
stdin_read :: proc(max: int, allocator := context.allocator) -> string {
	sync.mutex_lock(&in_lock)
	defer sync.mutex_unlock(&in_lock)
	if len(in_buf) == 0 do fill()
	if len(in_buf) == 0 do return ""
	k := min(max, len(in_buf))
	out := strings.clone(string(in_buf[:k]), allocator)
	remove_range(&in_buf, 0, k)
	return out
}
