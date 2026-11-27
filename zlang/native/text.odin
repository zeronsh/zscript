package native

import "core:crypto"
import "core:crypto/legacy/sha1"
import "core:crypto/sha2"
import "core:strings"

// Digests, URLs and CSV for the prelude (spec §20.3), shared by both engines.

// ---------------------------------------------------------------- crypto

// algo: 1 SHA-256, 2 SHA-512, 3 SHA-1 (for protocols that require it, such as Git). The
// algorithms are called directly rather than through `core:crypto/hash`, whose dispatch
// would link every algorithm Odin has into the runtime (spec §20.6, the runtime's size).
digest :: proc(data: string, algo: i64, allocator := context.allocator) -> string {
	out := make([]u8, digest_size(algo), allocator)
	hash_into(algo, {transmute([]u8)data}, out)
	return string(out)
}

@(private)
digest_size :: proc(algo: i64) -> int {
	switch algo {
	case 2: return sha2.DIGEST_SIZE_512
	case 3: return sha1.DIGEST_SIZE
	}
	return sha2.DIGEST_SIZE_256
}

@(private)
block_size :: proc(algo: i64) -> int {
	return algo == 2 ? sha2.BLOCK_SIZE_512 : 64
}

// The digest of the concatenation of `parts`.
@(private)
hash_into :: proc(algo: i64, parts: []([]u8), out: []u8) {
	switch algo {
	case 2:
		ctx: sha2.Context_512
		sha2.init_512(&ctx)
		for p in parts do sha2.update(&ctx, p)
		sha2.final(&ctx, out)
	case 3:
		ctx: sha1.Context
		sha1.init(&ctx)
		for p in parts do sha1.update(&ctx, p)
		sha1.final(&ctx, out)
	case:
		ctx: sha2.Context_256
		sha2.init_256(&ctx)
		for p in parts do sha2.update(&ctx, p)
		sha2.final(&ctx, out)
	}
}

// HMAC (RFC 2104): H((K ^ opad) || H((K ^ ipad) || msg)).
hmac_digest :: proc(key, msg: string, algo: i64, allocator := context.allocator) -> string {
	bs := block_size(algo)
	ds := digest_size(algo)
	k := make([]u8, bs, context.temp_allocator)
	if len(key) > bs {
		hash_into(algo, {transmute([]u8)key}, k[:ds])
	} else {
		copy(k, key)
	}
	ipad := make([]u8, bs, context.temp_allocator)
	opad := make([]u8, bs, context.temp_allocator)
	for i in 0 ..< bs {
		ipad[i] = k[i] ~ 0x36
		opad[i] = k[i] ~ 0x5c
	}
	inner := make([]u8, ds, context.temp_allocator)
	hash_into(algo, {ipad, transmute([]u8)msg}, inner)
	out := make([]u8, ds, allocator)
	hash_into(algo, {opad, inner}, out)
	return string(out)
}

secure_bytes :: proc(n: i64, allocator := context.allocator) -> string {
	b := make([]u8, max(n, 0), allocator)
	crypto.rand_bytes(b)
	return string(b)
}

equal_constant_time :: proc(a, b: string) -> bool {
	if len(a) != len(b) do return false
	return crypto.compare_constant_time(transmute([]u8)a, transmute([]u8)b) == 1
}

// ---------------------------------------------------------------- URLs (RFC 3986)

HEX_UPPER := "0123456789ABCDEF"

// Percent-encodes everything but the unreserved characters (A-Z a-z 0-9 - . _ ~).
url_encode :: proc(s: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	for i in 0 ..< len(s) {
		c := s[i]
		switch {
		case (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-' || c == '.' || c == '_' || c == '~':
			strings.write_byte(&b, c)
		case:
			strings.write_byte(&b, '%')
			strings.write_byte(&b, HEX_UPPER[c >> 4])
			strings.write_byte(&b, HEX_UPPER[c & 15])
		}
	}
	return strings.to_string(b)
}

// Decodes %XX escapes (and `+` as a space when `plus`); ok is false for a malformed escape.
url_decode :: proc(s: string, plus: bool, allocator := context.allocator) -> (string, bool) {
	b := strings.builder_make(allocator)
	hexv :: proc(c: u8) -> (u8, bool) {
		switch c {
		case '0' ..= '9': return c - '0', true
		case 'a' ..= 'f': return c - 'a' + 10, true
		case 'A' ..= 'F': return c - 'A' + 10, true
		}
		return 0, false
	}
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if c == '%' {
			if i + 2 >= len(s) do return "", false
			h, ok1 := hexv(s[i + 1])
			l, ok2 := hexv(s[i + 2])
			if !ok1 || !ok2 do return "", false
			strings.write_byte(&b, h << 4 | l)
			i += 2
		} else if c == '+' && plus {
			strings.write_byte(&b, ' ')
		} else {
			strings.write_byte(&b, c)
		}
	}
	return strings.to_string(b), true
}

Url_Parts :: struct {
	scheme, user, host: string,
	port:               i64, // -1 when absent
	path, query, fragment: string,
}

// Splits `scheme://[user@]host[:port]/path?query#fragment`; ok is false without a scheme.
url_parse :: proc(s: string) -> (u: Url_Parts, ok: bool) {
	u.port = -1
	rest := s
	i := strings.index(rest, "://")
	if i <= 0 do return u, false
	u.scheme = strings.to_lower(rest[:i], context.temp_allocator)
	rest = rest[i + 3:]
	if j := strings.index_byte(rest, '#'); j >= 0 {
		u.fragment = rest[j + 1:]
		rest = rest[:j]
	}
	if j := strings.index_byte(rest, '?'); j >= 0 {
		u.query = rest[j + 1:]
		rest = rest[:j]
	}
	auth := rest
	if j := strings.index_byte(rest, '/'); j >= 0 {
		auth = rest[:j]
		u.path = rest[j:]
	}
	if j := strings.last_index_byte(auth, '@'); j >= 0 {
		u.user = auth[:j]
		auth = auth[j + 1:]
	}
	// a port follows the last `:` unless it is inside an IPv6 literal `[...]`
	if j := strings.last_index_byte(auth, ':'); j >= 0 && j > strings.last_index_byte(auth, ']') {
		p: i64 = 0
		if j + 1 == len(auth) do return u, false
		for c in transmute([]u8)auth[j + 1:] {
			if c < '0' || c > '9' do return u, false
			p = p * 10 + i64(c - '0')
			if p > 65535 do return u, false
		}
		u.port = p
		auth = auth[:j]
	}
	u.host = auth
	return u, true
}

// ---------------------------------------------------------------- CSV (RFC 4180)

// Rows of fields. Quoted fields may contain commas, quotes (doubled) and line breaks; CRLF and
// LF both end rows; a final line break doesn't add an empty row. ok is false for an
// unterminated quote, with the byte offset in `at`.
csv_parse :: proc(s: string, allocator := context.allocator) -> (rows: [dynamic][dynamic]string, ok: bool, at: int) {
	context.allocator = allocator
	row := make([dynamic]string)
	field := strings.builder_make()
	i := 0
	in_row := false
	for i < len(s) {
		c := s[i]
		if c == '"' && strings.builder_len(field) == 0 {
			// a quoted field
			start := i
			i += 1
			for {
				if i >= len(s) do return rows, false, start
				if s[i] == '"' {
					if i + 1 < len(s) && s[i + 1] == '"' {
						strings.write_byte(&field, '"')
						i += 2
						continue
					}
					i += 1
					break
				}
				strings.write_byte(&field, s[i])
				i += 1
			}
			in_row = true
			continue
		}
		switch c {
		case ',':
			append(&row, strings.clone(strings.to_string(field)))
			strings.builder_reset(&field)
			in_row = true
		case '\r':
		case '\n':
			append(&row, strings.clone(strings.to_string(field)))
			strings.builder_reset(&field)
			append(&rows, row)
			row = make([dynamic]string)
			in_row = false
		case:
			strings.write_byte(&field, c)
			in_row = true
		}
		i += 1
	}
	if in_row || strings.builder_len(field) > 0 {
		append(&row, strings.clone(strings.to_string(field)))
		append(&rows, row)
	}
	return rows, true, 0
}
