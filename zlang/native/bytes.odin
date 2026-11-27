package native

import "core:encoding/base64"
import "core:strings"
import "core:unicode/utf8"

// Byte-string primitives for the prelude's `Bytes` (spec §20.3), shared by both engines. A
// `Bytes` value wraps the engines' ordinary string storage, which holds any bytes; only
// `toString` requires (and checks) UTF-8. Out-of-range accesses return ok = false and the
// engines turn that into defect Z0903.

bytes_get :: proc(s: string, i: i64) -> (i64, bool) {
	if i < 0 || i >= i64(len(s)) do return 0, false
	return i64(s[i]), true
}

bytes_slice :: proc(s: string, lo, hi: i64) -> (string, bool) {
	if lo < 0 || hi < lo || hi > i64(len(s)) do return "", false
	return s[lo:hi], true
}

bytes_of_list :: proc(xs: []i64, allocator := context.allocator) -> (string, bool) {
	b := make([]u8, len(xs), allocator)
	for x, i in xs {
		if x < 0 || x > 255 do return "", false
		b[i] = u8(x)
	}
	return string(b), true
}

utf8_valid :: proc(s: string) -> bool {
	return utf8.valid_string(s)
}

HEX := "0123456789abcdef"

bytes_hex :: proc(s: string, allocator := context.allocator) -> string {
	b := make([]u8, len(s) * 2, allocator)
	for i in 0 ..< len(s) {
		b[2 * i] = HEX[s[i] >> 4]
		b[2 * i + 1] = HEX[s[i] & 15]
	}
	return string(b)
}

bytes_unhex :: proc(s: string, allocator := context.allocator) -> (string, bool) {
	if len(s) % 2 != 0 do return "", false
	digit :: proc(c: u8) -> (u8, bool) {
		switch c {
		case '0' ..= '9': return c - '0', true
		case 'a' ..= 'f': return c - 'a' + 10, true
		case 'A' ..= 'F': return c - 'A' + 10, true
		}
		return 0, false
	}
	b := make([]u8, len(s) / 2, allocator)
	for i in 0 ..< len(b) {
		h, ok1 := digit(s[2 * i])
		l, ok2 := digit(s[2 * i + 1])
		if !ok1 || !ok2 do return "", false
		b[i] = h << 4 | l
	}
	return string(b), true
}

// RFC 4648: the standard alphabet with padding, or the URL-safe one without.
base64_encode :: proc(s: string, url: bool, allocator := context.allocator) -> string {
	enc := base64.encode(transmute([]u8)s, allocator = context.temp_allocator)
	if !url do return strings.clone(enc, allocator)
	b := strings.builder_make(allocator)
	for c in transmute([]u8)enc {
		switch c {
		case '+': strings.write_byte(&b, '-')
		case '/': strings.write_byte(&b, '_')
		case '=':
		case:     strings.write_byte(&b, c)
		}
	}
	return strings.to_string(b)
}

base64_decode :: proc(s: string, url: bool, allocator := context.allocator) -> (string, bool) {
	t := strings.builder_make(context.temp_allocator)
	for c in transmute([]u8)s {
		switch c {
		case '-': strings.write_byte(&t, url ? '+' : c)
		case '_': strings.write_byte(&t, url ? '/' : c)
		case '\n', '\r', ' ': // tolerated: wrapped base64
		case:     strings.write_byte(&t, c)
		}
	}
	for strings.builder_len(t) % 4 != 0 do strings.write_byte(&t, '=')
	in_ := strings.to_string(t)
	for c in transmute([]u8)in_ {
		ok := (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '+' || c == '/' || c == '='
		if !ok do return "", false
	}
	out, err := base64.decode(in_, allocator = allocator)
	if err != nil do return "", false
	return string(out), true
}

// Reads a `size`-byte integer (1, 2, 4 or 8) at `off`.
bytes_read_int :: proc(s: string, off, size: i64, little, signed: bool) -> (i64, bool) {
	if size != 1 && size != 2 && size != 4 && size != 8 do return 0, false
	if off < 0 || off + size > i64(len(s)) do return 0, false
	u: u64 = 0
	for i in 0 ..< size {
		b := u64(s[off + (little ? size - 1 - i : i)])
		u = u << 8 | b
	}
	if signed && size < 8 {
		shift := u64(64 - 8 * size)
		return i64(u << shift) >> shift, true
	}
	return i64(u), true
}

// The `size`-byte encoding of n (two's complement, truncated to the size).
int_to_bytes :: proc(n, size: i64, little: bool, allocator := context.allocator) -> (string, bool) {
	if size != 1 && size != 2 && size != 4 && size != 8 do return "", false
	b := make([]u8, size, allocator)
	u := u64(n)
	for i in 0 ..< size {
		v := u8(u >> u64(8 * i))
		if little do b[i] = v
		else do b[size - 1 - i] = v
	}
	return string(b), true
}

bytes_read_f64 :: proc(s: string, off: i64, little: bool) -> (f64, bool) {
	n, ok := bytes_read_int(s, off, 8, little, false)
	return transmute(f64)n, ok
}

f64_to_bytes :: proc(x: f64, little: bool, allocator := context.allocator) -> string {
	s, _ := int_to_bytes(transmute(i64)x, 8, little, allocator)
	return s
}

// The byte offset of `needle` in `s` at or after `from`, or -1.
bytes_index :: proc(s, needle: string, from: i64) -> i64 {
	if from < 0 || from > i64(len(s)) do return -1
	i := strings.index(s[from:], needle)
	return i < 0 ? -1 : from + i64(i)
}
