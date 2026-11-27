package native

import "core:slice"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

// JSON (RFC 8259) for the prelude's `Json` (spec §20.3). The parser produces a neutral tree
// that each engine turns into `Json` values; objects come with their keys sorted and unique
// (the last duplicate wins), so an engine can build the `Map` as a balanced tree directly.

Json_Kind :: enum u8 {
	Null,
	Bool,
	Num,
	Str,
	Arr,
	Obj,
}

Json_Node :: struct {
	kind:  Json_Kind,
	b:     bool,
	n:     f64,
	s:     string,
	items: []Json_Node, // Arr: elements; Obj: values, parallel to keys
	keys:  []string,    // Obj: sorted, unique
}

@(private)
P :: struct {
	src:   string,
	pos:   int,
	err:   string,
	depth: int,
}

// Parses a complete JSON text. On failure, msg describes the problem at byte offset `at`.
json_parse :: proc(src: string, allocator := context.allocator) -> (node: Json_Node, msg: string, at: int) {
	context.allocator = allocator
	p := P{src = src}
	ws(&p)
	node = value(&p)
	if p.err == "" {
		ws(&p)
		if p.pos < len(p.src) do p.err = "unexpected text after the value"
	}
	return node, p.err, p.pos

	ws :: proc(p: ^P) {
		for p.pos < len(p.src) {
			switch p.src[p.pos] {
			case ' ', '\t', '\n', '\r': p.pos += 1
			case: return
			}
		}
	}
	fail :: proc(p: ^P, msg: string) -> Json_Node {
		if p.err == "" do p.err = msg
		return {}
	}
	lit :: proc(p: ^P, word: string) -> bool {
		if strings.has_prefix(p.src[p.pos:], word) {
			p.pos += len(word)
			return true
		}
		return false
	}
	value :: proc(p: ^P) -> Json_Node {
		if p.err != "" do return {}
		if p.pos >= len(p.src) do return fail(p, "unexpected end of input")
		p.depth += 1
		defer p.depth -= 1
		if p.depth > 512 do return fail(p, "nesting deeper than 512 levels")
		switch p.src[p.pos] {
		case 'n': if lit(p, "null") do return {kind = .Null}
		case 't': if lit(p, "true") do return {kind = .Bool, b = true}
		case 'f': if lit(p, "false") do return {kind = .Bool, b = false}
		case '"':
			s, ok := str(p)
			if !ok do return {}
			return {kind = .Str, s = s}
		case '[':
			p.pos += 1
			items := make([dynamic]Json_Node)
			ws(p)
			if p.pos < len(p.src) && p.src[p.pos] == ']' {
				p.pos += 1
				return {kind = .Arr, items = items[:]}
			}
			for {
				ws(p)
				append(&items, value(p))
				if p.err != "" do return {}
				ws(p)
				if p.pos < len(p.src) && p.src[p.pos] == ',' {p.pos += 1; continue}
				if p.pos < len(p.src) && p.src[p.pos] == ']' {p.pos += 1; break}
				return fail(p, "expected `,` or `]` in an array")
			}
			return {kind = .Arr, items = items[:]}
		case '{':
			p.pos += 1
			keys := make([dynamic]string)
			vals := make([dynamic]Json_Node)
			ws(p)
			if p.pos < len(p.src) && p.src[p.pos] == '}' {
				p.pos += 1
				return {kind = .Obj, keys = keys[:], items = vals[:]}
			}
			for {
				ws(p)
				if p.pos >= len(p.src) || p.src[p.pos] != '"' do return fail(p, "expected a string key in an object")
				k, ok := str(p)
				if !ok do return {}
				ws(p)
				if p.pos >= len(p.src) || p.src[p.pos] != ':' do return fail(p, "expected `:` after an object key")
				p.pos += 1
				ws(p)
				v := value(p)
				if p.err != "" do return {}
				append(&keys, k)
				append(&vals, v)
				ws(p)
				if p.pos < len(p.src) && p.src[p.pos] == ',' {p.pos += 1; continue}
				if p.pos < len(p.src) && p.src[p.pos] == '}' {p.pos += 1; break}
				return fail(p, "expected `,` or `}` in an object")
			}
			return sorted_object(keys[:], vals[:])
		case '-', '0' ..= '9':
			start := p.pos
			if p.src[p.pos] == '-' do p.pos += 1
			digits :: proc(p: ^P) -> int {
				n := 0
				for p.pos < len(p.src) && p.src[p.pos] >= '0' && p.src[p.pos] <= '9' {p.pos += 1; n += 1}
				return n
			}
			if p.pos < len(p.src) && p.src[p.pos] == '0' do p.pos += 1
			else if digits(p) == 0 do return fail(p, "invalid number")
			if p.pos < len(p.src) && p.src[p.pos] == '.' {
				p.pos += 1
				if digits(p) == 0 do return fail(p, "invalid number: digits must follow `.`")
			}
			if p.pos < len(p.src) && (p.src[p.pos] == 'e' || p.src[p.pos] == 'E') {
				p.pos += 1
				if p.pos < len(p.src) && (p.src[p.pos] == '+' || p.src[p.pos] == '-') do p.pos += 1
				if digits(p) == 0 do return fail(p, "invalid number: digits must follow the exponent")
			}
			n, ok := strconv.parse_f64(p.src[start:p.pos])
			if !ok do return fail(p, "invalid number")
			return {kind = .Num, n = n}
		}
		return fail(p, "unexpected character")
	}
	str :: proc(p: ^P) -> (string, bool) {
		p.pos += 1 // opening quote
		b := strings.builder_make()
		for {
			if p.pos >= len(p.src) {
				fail(p, "unterminated string")
				return "", false
			}
			c := p.src[p.pos]
			switch {
			case c == '"':
				p.pos += 1
				return strings.to_string(b), true
			case c < 0x20:
				fail(p, "control character in a string (escape it)")
				return "", false
			case c == '\\':
				if p.pos + 1 >= len(p.src) {
					fail(p, "unterminated escape")
					return "", false
				}
				e := p.src[p.pos + 1]
				p.pos += 2
				switch e {
				case '"':  strings.write_byte(&b, '"')
				case '\\': strings.write_byte(&b, '\\')
				case '/':  strings.write_byte(&b, '/')
				case 'b':  strings.write_byte(&b, 8)
				case 'f':  strings.write_byte(&b, 12)
				case 'n':  strings.write_byte(&b, '\n')
				case 'r':  strings.write_byte(&b, '\r')
				case 't':  strings.write_byte(&b, '\t')
				case 'u':
					r, ok := hex4(p)
					if !ok do return "", false
					if r >= 0xD800 && r <= 0xDBFF {
						// a surrogate pair
						if !strings.has_prefix(p.src[p.pos:], "\\u") {
							fail(p, "unpaired surrogate in \\u escape")
							return "", false
						}
						p.pos += 2
						lo, ok2 := hex4(p)
						if !ok2 || lo < 0xDC00 || lo > 0xDFFF {
							fail(p, "unpaired surrogate in \\u escape")
							return "", false
						}
						r = 0x10000 + ((r - 0xD800) << 10) + (lo - 0xDC00)
					} else if r >= 0xDC00 && r <= 0xDFFF {
						fail(p, "unpaired surrogate in \\u escape")
						return "", false
					}
					strings.write_rune(&b, r)
				case:
					fail(p, "invalid escape in a string")
					return "", false
				}
			case:
				// copy a run of plain bytes; validate UTF-8 per character
				r, n := utf8.decode_rune_in_string(p.src[p.pos:])
				if r == utf8.RUNE_ERROR && n <= 1 {
					fail(p, "invalid UTF-8 in a string")
					return "", false
				}
				strings.write_string(&b, p.src[p.pos:p.pos + n])
				p.pos += n
			}
		}
	}
	hex4 :: proc(p: ^P) -> (rune, bool) {
		if p.pos + 4 > len(p.src) {
			fail(p, "\\u needs four hex digits")
			return 0, false
		}
		v, ok := strconv.parse_u64_of_base(p.src[p.pos:p.pos + 4], 16)
		if !ok {
			fail(p, "\\u needs four hex digits")
			return 0, false
		}
		p.pos += 4
		return rune(v), true
	}
}

@(private)
sorted_object :: proc(keys: []string, vals: []Json_Node) -> Json_Node {
	// a stable sort keeps duplicates in source order, so the last one ends its run
	order := make([dynamic]int, 0, len(keys))
	for i in 0 ..< len(keys) do append(&order, i)
	sort_ctx = keys
	slice.stable_sort_by(order[:], proc(a, b: int) -> bool {return sort_ctx[a] < sort_ctx[b]})
	out_k := make([dynamic]string, 0, len(keys))
	out_v := make([dynamic]Json_Node, 0, len(keys))
	for j := 0; j < len(order); j += 1 {
		i := order[j]
		if j + 1 < len(order) && keys[order[j + 1]] == keys[i] do continue // a later duplicate wins
		append(&out_k, keys[i])
		append(&out_v, vals[i])
	}
	return {kind = .Obj, keys = out_k[:], items = out_v[:]}
}

@(private)
@(thread_local)
sort_ctx: []string

// A JSON string literal for `s`, escaping what RFC 8259 requires.
json_quote :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		switch c {
		case '"':  strings.write_string(b, "\\\"")
		case '\\': strings.write_string(b, "\\\\")
		case '\n': strings.write_string(b, "\\n")
		case '\r': strings.write_string(b, "\\r")
		case '\t': strings.write_string(b, "\\t")
		case:
			if c < 0x20 {
				strings.write_string(b, "\\u00")
				strings.write_byte(b, HEX[c >> 4])
				strings.write_byte(b, HEX[c & 15])
			} else {
				strings.write_byte(b, c)
			}
		}
	}
	strings.write_byte(b, '"')
}

// A JSON number: integral values without a fraction, non-finite ones as null.
json_number :: proc(b: ^strings.Builder, x: f64) {
	if x != x || x > 1.7976931348623157e308 || x < -1.7976931348623157e308 {
		strings.write_string(b, "null")
		return
	}
	if x == f64(i64(x)) && x > -9007199254740992 && x < 9007199254740992 {
		buf: [32]u8
		strings.write_string(b, strconv.write_int(buf[:], i64(x), 10))
		return
	}
	buf: [64]u8
	s := strconv.write_float(buf[:], x, 'g', -1, 64)
	if len(s) > 0 && s[0] == '+' do s = s[1:]
	strings.write_string(b, s)
}
