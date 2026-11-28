package t0

import "../diag"
import "../native"
import "../syntax"
import "core:fmt"
import "core:math"
import "core:strconv"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"

builtin_arity :: proc(name: string) -> int {
	switch name {
	case "ref_new", "ref_get", "cleanup_push", "str_codes", "str_from_codes", "resource_close":
		return 1
	case "ref_set", "compare", "ref_swap":
		return 2
	case "list_empty_cap", "show", "panic", "assert", "list_len", "str_len", "str_chars", "str_trim", "to_float", "to_int", "sqrt", "floor", "str_to_upper", "str_to_lower":
		return 1
	case "list_get", "list_push", "str_split", "str_join", "str_contains", "str_index_of", "str_starts_with", "str_ends_with", "parallel_map", "format_value", "float_op", "int_op", "int_to_string", "int_parse":
		return 2
	case "float_op2", "int_op2":
		return 3
	case "json_parse", "json_encode", "json_quote", "json_num", "pretty_value", "regex_validate":
		return 1
	case "regex_split", "json_decode_as", "regex_matches", "tz_offset":
		return 2
	case "args_parse":
		return 4
	case "regex_find_all":
		return 3
	case "regex_replace":
		return 4
	case "url_encode", "url_parse", "csv_parse":
		return 1
	case "digest", "ct_equal", "url_decode":
		return 2
	case "hmac_digest":
		return 3
	case "bytes_len", "bytes_to_list", "utf8_valid", "bytes_hex", "bytes_unhex", "bytes_of_list", "hpack_huff_decode", "hpack_huff_encode", "cont_finalize", "cont_escaped":
		return 1
	case "bytes_get", "base64_enc", "base64_dec", "f64_to_bytes":
		return 2
	case "repl_cell":
		return 1
	case "bytes_slice", "bytes_index", "int_to_bytes", "bytes_read_f64":
		return 3
	case "bytes_read_int":
		return 5
	case "map_get":
		return 2
	case "map_set":
		return 3
	case "list_set", "list_slice", "str_slice", "str_replace", "list_sort_by_keys":
		return 3
	case "list_sort", "str_words":
		return 1
	case "str_to_int", "str_to_float":
		return 1
	}
	return 0
}

@(private)
clamp_range :: proc(lo, hi: i64, n: int) -> (int, int) {
	l := clamp(lo, 0, i64(n))
	h := clamp(hi, l, i64(n))
	return int(l), int(h)
}

call_builtin :: proc(m: ^Machine, name: string, args: []Value, span: diag.Span) -> (Value, bool) {
	switch name {
	case "show":
		return show(args[0]), true
	case "compare":
		return i64(compare(args[0], args[1])), true
	case "panic":
		fail(m, "Z0904", span, "panic: %s", args[0].(string))
		return nil, false
	case "assert":
		if !args[0].(bool) {
			fail(m, "Z0905", span, "assertion failed")
			return nil, false
		}
		return Unit_V{}, true
	case "ref_new":
		r := new(Ref_V)
		r.value = args[0]
		return r, true
	case "ref_get":
		return args[0].(^Ref_V).value, true
	case "ref_set":
		args[0].(^Ref_V).value = args[1]
		return Unit_V{}, true
	case "map_get":
		cur := args[0]
		for {
			c, isc := cur.(^Ctor_V)
			if !isc || !is_map_node(c) do return ctor("Option.None"), true
			o := compare(args[1], c.args[1])
			if o == 0 do return ctor("Option.Some", c.args[2]), true
			cur = o < 0 ? c.args[0] : c.args[3]
		}
	case "path_windows":
		return native.path_windows(), true
	case "map_set":
		return t0_map_set(args[0], args[1], args[2]), true
	case "ref_swap":
		r := args[0].(^Ref_V)
		old := r.value
		r.value = args[1]
		return old, true
	case "resource_close":
		close_resources(args[0])
		return Unit_V{}, true
	case "bytes_len":
		return i64(len(args[0].(string))), true
	case "bytes_get":
		n, ok := native.bytes_get(args[0].(string), args[1].(i64))
		if !ok {fail(m, "Z0903", span, "byte index %d out of bounds (length %d)", args[1].(i64), len(args[0].(string))); return nil, false}
		return n, true
	case "bytes_index":
		return native.bytes_index(args[0].(string), args[1].(string), args[2].(i64)), true
	case "bytes_slice":
		r, ok := native.bytes_slice(args[0].(string), args[1].(i64), args[2].(i64))
		if !ok {fail(m, "Z0903", span, "byte slice %d..%d out of bounds (length %d)", args[1].(i64), args[2].(i64), len(args[0].(string))); return nil, false}
		return r, true
	case "bytes_of_list":
		l := args[0].(^List_V)
		xs := make([]i64, len(l.items))
		for x, i in l.items do xs[i] = x.(i64)
		r, ok := native.bytes_of_list(xs)
		if !ok {fail(m, "Z0926", span, "a byte must be 0 to 255"); return nil, false}
		return r, true
	case "bytes_to_list":
		str := args[0].(string)
		l := new(List_V)
		items := make([]Value, len(str))
		for i in 0 ..< len(str) do items[i] = i64(str[i])
		l.items = items
		return l, true
	case "utf8_valid":
		return native.utf8_valid(args[0].(string)), true
	case "bytes_hex":
		return native.bytes_hex(args[0].(string)), true
	case "cont_escaped":
		if c, isc := args[0].(^Cont_V); isc && !c.resumed {
			has := false
			for &f in c.frames do if f.kind == .Cleanup && f.val != nil do has = true
			if has do append(&m.escaped, c)
		}
		return Unit_V{}, true
	case "cont_finalize":
		if c, isc := args[0].(^Cont_V); isc && !c.resumed {
			c.resumed = true
			for &f in c.frames {
				if f.kind == .Cleanup && f.val != nil {
					cl := f.val
					f.val = nil
					run_cleanup_value(m, cl)
					if m.defect != nil do return nil, false
				}
			}
		}
		return Unit_V{}, true
	case "hpack_huff_decode":
		r, ok := native.hpack_huffman_decode(args[0].(string))
		if !ok do return ctor("Option.None"), true
		return ctor("Option.Some", r), true
	case "hpack_huff_encode":
		return native.hpack_huffman_encode(args[0].(string)), true
	case "bytes_unhex":
		r, ok := native.bytes_unhex(args[0].(string))
		if !ok do return ctor("Option.None"), true
		return ctor("Option.Some", r), true
	case "base64_enc":
		return native.base64_encode(args[0].(string), args[1].(bool)), true
	case "base64_dec":
		r, ok := native.base64_decode(args[0].(string), args[1].(bool))
		if !ok do return ctor("Option.None"), true
		return ctor("Option.Some", r), true
	case "bytes_read_int":
		n, ok := native.bytes_read_int(args[0].(string), args[1].(i64), args[2].(i64), args[3].(bool), args[4].(bool))
		if !ok {fail(m, "Z0903", span, "reading %d bytes at %d is out of bounds (length %d)", args[2].(i64), args[1].(i64), len(args[0].(string))); return nil, false}
		return n, true
	case "int_to_bytes":
		r, _ := native.int_to_bytes(args[0].(i64), args[1].(i64), args[2].(bool))
		return r, true
	case "bytes_read_f64":
		x, ok := native.bytes_read_f64(args[0].(string), args[1].(i64), args[2].(bool))
		if !ok {fail(m, "Z0903", span, "reading 8 bytes at %d is out of bounds (length %d)", args[1].(i64), len(args[0].(string))); return nil, false}
		return x, true
	case "f64_to_bytes":
		return native.f64_to_bytes(args[0].(f64), args[1].(bool)), true
	case "digest":
		return native.digest(args[0].(string), args[1].(i64)), true
	case "hmac_digest":
		return native.hmac_digest(args[0].(string), args[1].(string), args[2].(i64)), true
	case "ct_equal":
		return native.equal_constant_time(args[0].(string), args[1].(string)), true
	case "url_encode":
		return native.url_encode(args[0].(string)), true
	case "url_decode":
		r, ok := native.url_decode(args[0].(string), args[1].(bool))
		if !ok do return ctor("Option.None"), true
		return ctor("Option.Some", r), true
	case "url_parse":
		u, ok := native.url_parse(args[0].(string))
		if !ok do return ctor("Option.None"), true
		return ctor("Option.Some", ctor("UrlData.UrlData", u.scheme, u.user, u.host, u.port, u.path, u.query, u.fragment)), true
	case "csv_parse":
		rows, ok, at := native.csv_parse(args[0].(string))
		if !ok do return ctor("Result.Err", ctor("CsvError.UnterminatedQuote", i64(at))), true
		out := new(List_V)
		items := make([]Value, len(rows))
		for r, i in rows {
			l := new(List_V)
			fs := make([]Value, len(r))
			for f, j in r do fs[j] = f
			l.items = fs
			items[i] = l
		}
		out.items = items
		return ctor("Result.Ok", out), true
	case "json_decode_as":
		node, msg, at := native.json_parse(args[0].(string))
		if msg != "" do return ctor("Result.Err", ctor("JsonError.JsonSyntax", msg, i64(at))), true
		set := native.schema_get(args[1].(string))
		path: native.Path
		v, err := decode_as(m, node, set.root, set, &path)
		if err != "" do return ctor("Result.Err", ctor("JsonError.JsonShape", err)), true
		return ctor("Result.Ok", v), true
	case "args_parse":
		l := args[0].(^List_V)
		argv := make([]string, len(l.items))
		for x, i in l.items do argv[i] = x.(string)
		set := native.schema_get(args[1].(string))
		usage := native.usage_with_name(args[2].(string))
		node, outcome, msg := native.args_to_json(argv, set, args[3].(string))
		switch outcome {
		case .Help: return ctor("Result.Err", ctor("ArgsError.HelpRequested", usage)), true
		case .Bad:  return ctor("Result.Err", ctor("ArgsError.BadArgs", msg, usage)), true
		case .Ok:
		}
		path: native.Path
		v, err := decode_as(m, node, set.root, set, &path)
		if err != "" do return ctor("Result.Err", ctor("ArgsError.BadArgs", err, usage)), true
		return ctor("Result.Ok", v), true
	case "regex_validate":
		_, msg, at := native.regex_get(args[0].(string))
		if msg != "" do return ctor("Result.Err", ctor("RegexError.InvalidPattern", msg, i64(at))), true
		return ctor("Result.Ok", Unit_V{}), true
	case "tz_offset":
		off, abbr, dst := native.tz_offset(args[0].(string), args[1].(i64))
		return ctor("ZoneOffset.ZoneOffset", off, strings.clone(abbr), dst), true
	case "regex_matches":
		prog, msg, _ := native.regex_get(args[0].(string))
		if msg != "" {fail(m, "Z0928", span, "invalid regular expression: %s", msg); return nil, false}
		return native.regex_matches(prog, args[1].(string)), true
	case "regex_find_all":
		prog, msg, _ := native.regex_get(args[0].(string))
		if msg != "" {fail(m, "Z0928", span, "invalid regular expression: %s", msg); return nil, false}
		text := utf8.string_to_runes(args[1].(string))
		ms := native.regex_all(prog, text, int(args[2].(i64)))
		out := new(List_V)
		items := make([]Value, len(ms))
		for caps, i in ms {
			groups := new(List_V)
			gs := make([]Value, prog.ngroups)
			names := new(List_V)
			ns := make([]Value, prog.ngroups)
			for g in 0 ..< prog.ngroups {
				ns[g] = prog.names[g]
				if caps[2 * g] < 0 do gs[g] = ctor("Option.None")
				else do gs[g] = ctor("Option.Some", native.runes_text(text, caps[2 * g], caps[2 * g + 1]))
			}
			groups.items = gs
			names.items = ns
			items[i] = ctor("MatchData.MatchData", native.runes_text(text, caps[0], caps[1]), i64(caps[0]), i64(caps[1]), groups, names)
		}
		out.items = items
		return out, true
	case "regex_replace":
		prog, msg, _ := native.regex_get(args[0].(string))
		if msg != "" {fail(m, "Z0928", span, "invalid regular expression: %s", msg); return nil, false}
		return native.regex_replace(prog, args[1].(string), args[2].(string), args[3].(bool)), true
	case "regex_split":
		prog, msg, _ := native.regex_get(args[0].(string))
		if msg != "" {fail(m, "Z0928", span, "invalid regular expression: %s", msg); return nil, false}
		parts := native.regex_split(prog, args[1].(string))
		l := new(List_V)
		items := make([]Value, len(parts))
		for p, i in parts do items[i] = p
		l.items = items
		return l, true
	case "pretty_value":
		b := strings.builder_make()
		write_pretty(&b, args[0], 0)
		return strings.to_string(b), true
	case "json_parse":
		node, msg, at := native.json_parse(args[0].(string))
		if msg != "" do return ctor("Result.Err", ctor("JsonError.JsonSyntax", msg, i64(at))), true
		return ctor("Result.Ok", json_value(m, node)), true
	case "json_encode":
		b := strings.builder_make()
		if !write_json(m, &b, args[0]) {fail(m, "Z0927", span, "a function can't be encoded as JSON"); return nil, false}
		return strings.to_string(b), true
	case "json_quote":
		b := strings.builder_make()
		native.json_quote(&b, args[0].(string))
		return strings.to_string(b), true
	case "json_num":
		b := strings.builder_make()
		native.json_number(&b, args[0].(f64))
		return strings.to_string(b), true
	case "float_op":      return native.float_op(args[0].(f64), args[1].(i64)), true
	case "float_op2":     return native.float_op2(args[0].(f64), args[1].(f64), args[2].(i64)), true
	case "int_op":        return native.int_op(args[0].(i64), args[1].(i64)), true
	case "int_op2":       return native.int_op2(args[0].(i64), args[1].(i64), args[2].(i64)), true
	case "int_to_string": return native.int_to_string(args[0].(i64), args[1].(i64)), true
	case "int_parse":
		n, ok := native.int_parse(args[0].(string), args[1].(i64))
		if !ok do return ctor("Option.None"), true
		return ctor("Option.Some", n), true
	case "format_value":
		spec := args[1].(string)
		sp, perr := native.parse_spec(spec)
		class := native.Value_Class.Other
		#partial switch _ in args[0] {
		case i64:    class = .Int
		case f64:    class = .Float
		case string: class = .String
		}
		if perr == "" do perr = native.check_spec(sp, class)
		if perr != "" {
			fail(m, "Z0924", span, "invalid format specification `%s`: %s", spec, perr)
			return nil, false
		}
		if sp.kind != '?' {
			#partial switch x in args[0] {
			case i64:    return native.format_int(x, sp), true
			case f64:    return native.format_float(x, sp, show(x)), true
			case string: return native.format_string(x, sp), true
			}
		}
		b := strings.builder_make()
		write_value(&b, args[0], false)
		return native.format_string(strings.to_string(b), sp), true
	case "cleanup_push":
		return Unit_V{}, true // T0 implements `ensure` itself (a Cleanup frame)
	case "parallel_map":
		// the oracle maps sequentially: the result is the same by construction (Send, pure)
		src := args[0].(^List_V).items
		out := make([]Value, len(src))
		for x, i in src {
			arg := [1]Value{x}
			r, ok := call_value_sync(m, args[1], arg[:])
			if !ok do return nil, false
			out[i] = r
		}
		l := new(List_V)
		l.items = out
		return l, true
	case "list_empty_cap":
		return new(List_V), true // the reference evaluator keeps no room
	case "list_len":
		return i64(len(args[0].(^List_V).items)), true
	case "list_get":
		l := args[0].(^List_V)
		i := args[1].(i64)
		if i < 0 || i >= i64(len(l.items)) {
			fail(m, "Z0903", span, "index %d out of bounds for a list of length %d", i, len(l.items))
			return nil, false
		}
		return l.items[i], true
	case "list_set":
		l := args[0].(^List_V)
		i := args[1].(i64)
		if i < 0 || i >= i64(len(l.items)) {
			fail(m, "Z0903", span, "index %d out of bounds for a list of length %d", i, len(l.items))
			return nil, false
		}
		// value semantics: T0 always copies (Perceus makes this in-place when unique in later tiers)
		n := new(List_V)
		n.items = make([]Value, len(l.items))
		copy(n.items, l.items)
		n.items[i] = args[2]
		return n, true
	case "list_push":
		l := args[0].(^List_V)
		n := new(List_V)
		if l.buf != nil && len(l.items) == len(l.buf) && len(l.items) > 0 && raw_data(l.items) == raw_data(l.buf[:]) {
			// the view ends at the frontier: append in place (older views keep their length;
			// if the buffer moves they keep pointing at the old, never-freed array)
			append(l.buf, args[1])
			n.items = l.buf[:]
			n.buf = l.buf
			return n, true
		}
		buf := new([dynamic]Value)
		reserve(buf, max(2 * len(l.items) + 2, 4))
		append(buf, ..l.items)
		append(buf, args[1])
		n.items = buf[:]
		n.buf = buf
		return n, true
	case "list_sort", "list_sort_by_keys":
		l := args[0].(^List_V)
		keys := l.items[:]
		desc := false
		if name == "list_sort_by_keys" {
			keys = args[1].(^List_V).items[:]
			desc = args[2].(bool)
		}
		n := len(keys)
		// heap memory: a hand-written `compare` runs code that may reset the temporary arena
		idx := make([]int, n)
		tmp := make([]int, n)
		defer delete(idx)
		defer delete(tmp)
		for i in 0 ..< n do idx[i] = i
		for width := 1; width < n; width *= 2 {
			for lo := 0; lo < n; lo += 2 * width {
				mid := min(lo + width, n)
				hi := min(lo + 2 * width, n)
				i, j, k := lo, mid, lo
				for i < mid && j < hi {
					c := compare(keys[idx[j]], keys[idx[i]])
					if desc do c = -c
					if c < 0 {
						tmp[k] = idx[j]
						j += 1
					} else {
						tmp[k] = idx[i]
						i += 1
					}
					k += 1
				}
				for i < mid {tmp[k] = idx[i]; i += 1; k += 1}
				for j < hi {tmp[k] = idx[j]; j += 1; k += 1}
			}
			idx, tmp = tmp, idx
		}
		out := new(List_V)
		out.items = make([]Value, n)
		for k, i in idx do out.items[i] = l.items[k]
		return out, true
	case "list_slice":
		l := args[0].(^List_V)
		lo, hi := clamp_range(args[1].(i64), args[2].(i64), len(l.items))
		n := new(List_V)
		n.items = l.items[lo:hi]
		return n, true
	case "str_len":
		return i64(utf8.rune_count_in_string(args[0].(string))), true
	case "str_slice":
		s := args[0].(string)
		runes := utf8.string_to_runes(s, context.temp_allocator)
		lo, hi := clamp_range(args[1].(i64), args[2].(i64), len(runes))
		return utf8.runes_to_string(runes[lo:hi]), true
	case "str_words":
		s := args[0].(string)
		out := new(List_V)
		parts := make([dynamic]Value)
		i := 0
		for i < len(s) {
			for i < len(s) && (s[i] == ' ' || s[i] == '\t' || s[i] == '\n' || s[i] == '\r' || s[i] == '\v' || s[i] == '\f') do i += 1
			j := i
			for j < len(s) && !(s[j] == ' ' || s[j] == '\t' || s[j] == '\n' || s[j] == '\r' || s[j] == '\v' || s[j] == '\f') do j += 1
			if j > i do append(&parts, Value(strings.clone(s[i:j])))
			i = j
		}
		out.items = parts[:]
		return out, true
	case "str_split":
		s := args[0].(string)
		sep := args[1].(string)
		parts: []string
		if sep == "" do parts = strings.split(s, "")
		else do parts = strings.split(s, sep)
		n := new(List_V)
		n.items = make([]Value, len(parts))
		for p, i in parts do n.items[i] = p
		return n, true
	case "str_join":
		l := args[0].(^List_V)
		strs := make([]string, len(l.items), context.temp_allocator)
		for x, i in l.items {
			if sx, iss := x.(string); iss do strs[i] = sx
			else do strs[i] = show(x)
		}
		return strings.join(strs, args[1].(string)), true
	case "str_contains":
		return strings.contains(args[0].(string), args[1].(string)), true
	case "str_chars":
		s := args[0].(string)
		n := new(List_V)
		items: [dynamic]Value
		for r in s do append(&items, utf8.runes_to_string({r}))
		n.items = items[:]
		return n, true
	case "str_trim":
		return strings.trim_space(args[0].(string)), true
	case "str_index_of":
		i := strings.index(args[0].(string), args[1].(string))
		if i < 0 do return i64(-1), true
		return i64(utf8.rune_count_in_string(args[0].(string)[:i])), true
	case "str_replace":
		r, _ := strings.replace_all(args[0].(string), args[1].(string), args[2].(string))
		return r, true
	case "str_starts_with":
		return strings.has_prefix(args[0].(string), args[1].(string)), true
	case "str_ends_with":
		return strings.has_suffix(args[0].(string), args[1].(string)), true
	case "str_to_int":
		x, ok := strconv.parse_i64(strings.trim_space(args[0].(string)))
		if !ok do return ctor("Option.None"), true
		return ctor("Option.Some", x), true
	case "str_to_float":
		x, ok := strconv.parse_f64(strings.trim_space(args[0].(string)))
		if !ok do return ctor("Option.None"), true
		return ctor("Option.Some", x), true
	case "str_to_upper":
		return strings.to_upper(args[0].(string)), true
	case "str_to_lower":
		return strings.to_lower(args[0].(string)), true
	case "to_float":
		return f64(args[0].(i64)), true
	case "to_int":
		f := args[0].(f64)
		if math.is_nan(f) || f >= 9.2233720368547758e18 || f < -9.2233720368547758e18 {
			fail(m, "Z0901", span, "`to_int` of %v does not fit in an Int", f)
			return nil, false
		}
		return i64(f), true
	case "sqrt":
		return math.sqrt(args[0].(f64)), true
	case "floor":
		return math.floor(args[0].(f64)), true
	case "str_codes":
		items := make([dynamic]Value)
		for r in args[0].(string) do append(&items, i64(r))
		l := new(List_V)
		l.items = items[:]
		return l, true
	case "str_from_codes":
		b := strings.builder_make()
		for x in args[0].(^List_V).items {
			n := x.(i64)
			if n < 0 || n > 0x10FFFF || (n >= 0xD800 && n <= 0xDFFF) {
				fail(m, "Z0904", span, "%d is not a Unicode code point", n)
				return nil, false
			}
			strings.write_rune(&b, rune(n))
		}
		return strings.to_string(b), true
	}
	fail(m, "Z0911", span, "internal: unknown builtin `%s`", name)
	return nil, false
}

// Operations of root effects, implemented by the host.
native_op :: proc(m: ^Machine, effect, op: string, args: []Value, span: diag.Span) -> (Value, bool) {
	if effect == "Stderr" || effect == "Debug" {
		native.stderr_write(args[0].(string), op == "print" || op == "log")
		return Unit_V{}, true
	}
	if effect == "Signal" && op == "listen" {
		native.listen_signals(int(args[0].(i64)))
		return Unit_V{}, true
	}
	if effect == "Process" && op == "exit" {
		fail(m, "exit", span, "%d", args[0].(i64)) // unwinds with cleanups (spec §20.1)
		return nil, false
	}
	if effect == "Fs" || effect == "Env" || effect == "UiCells" || effect == "Stdin" || effect == "Clock" || effect == "Process" || effect == "Net" || effect == "Eval" || effect == "Random" {
		if v, ok := native_io(effect, op, args); ok {
			if str, iss := v.(string); iss && str == CLOSED_FILE {
				fail(m, "Z0921", span, "this file is already closed")
				return nil, false
			}
			return v, true
		}
	}
	if effect == "Console" && (op == "print" || op == "write") {
		strings.write_string(&m.out, args[0].(string))
		if op == "print" do strings.write_byte(&m.out, '\n')
		return Unit_V{}, true
	}
	fail(m, "Z0911", span, "internal: no native implementation of `%s.%s`", effect, op)
	return nil, false
}

// ---------------------------------------------------------------- JSON (as zvm's json_val/write_json)

json_value :: proc(m: ^Machine, n: native.Json_Node) -> Value {
	switch n.kind {
	case .Null: return ctor("Json.Null")
	case .Bool: return ctor("Json.Bool", n.b)
	case .Num:  return ctor("Json.Num", n.n)
	case .Str:  return ctor("Json.Str", n.s)
	case .Arr:
		l := new(List_V)
		items := make([]Value, len(n.items))
		for x, i in n.items do items[i] = json_value(m, x)
		l.items = items
		return ctor("Json.Arr", l)
	case .Obj:
		build :: proc(m: ^Machine, n: native.Json_Node, lo, hi: int) -> (Value, i64) {
			if lo >= hi do return ctor("Map.MapEmpty"), 0
			mid := (lo + hi) / 2
			l, hl := build(m, n, lo, mid)
			r, hr := build(m, n, mid + 1, hi)
			h := 1 + max(hl, hr)
			return ctor("Map.MapNode", l, n.keys[mid], json_value(m, n.items[mid]), r, h), h
		}
		mp, _ := build(m, n, 0, len(n.keys))
		return ctor("Json.Obj", mp)
	}
	return Unit_V{}
}

write_json :: proc(m: ^Machine, b: ^strings.Builder, v: Value) -> bool {
	#partial switch x in v {
	case Unit_V: strings.write_string(b, "null")
	case bool:   strings.write_string(b, x ? "true" : "false")
	case i64:    fmt.sbprintf(b, "%d", x)
	case f64:    native.json_number(b, x)
	case string: native.json_quote(b, x)
	case ^List_V:
		strings.write_byte(b, '[')
		for e, i in x.items {
			if i > 0 do strings.write_byte(b, ',')
			if !write_json(m, b, e) do return false
		}
		strings.write_byte(b, ']')
	case ^Record_V:
		if is_tuple(x) {
			strings.write_byte(b, '[')
			for i in 0 ..< len(x.names) {
				if i > 0 do strings.write_byte(b, ',')
				e, _ := record_get(x, fmt.tprintf("_%d", i))
				if !write_json(m, b, e) do return false
			}
			strings.write_byte(b, ']')
			return true
		}
		strings.write_byte(b, '{')
		for name, i in x.names {
			if i > 0 do strings.write_byte(b, ',')
			native.json_quote(b, name)
			strings.write_byte(b, ':')
			if !write_json(m, b, x.vals[i]) do return false
		}
		strings.write_byte(b, '}')
	case ^Ctor_V:
		switch x.name {
		case "Json.Null", "Option.None": strings.write_string(b, "null"); return true
		case "Json.Bool", "Json.Num", "Json.Str", "Json.Arr", "Json.Obj", "Option.Some": return write_json(m, b, x.args[0])
		case "Bytes.BytesData":
			strings.write_byte(b, '"')
			strings.write_string(b, native.base64_encode(x.args[0].(string), false))
			strings.write_byte(b, '"')
			return true
		case "Map.MapEmpty", "Map.MapNode":
			strings.write_byte(b, '{')
			es := map_entries(v)
			for i := 0; i < len(es); i += 2 {
				if i > 0 do strings.write_byte(b, ',')
				if s, iss := es[i].(string); iss do native.json_quote(b, s)
				else do native.json_quote(b, show(es[i]))
				strings.write_byte(b, ':')
				if !write_json(m, b, es[i + 1]) do return false
			}
			strings.write_byte(b, '}')
			return true
		}
		short := short_ctor_name(x.name)
		if len(x.args) == 0 {
			native.json_quote(b, short)
			return true
		}
		if len(x.args) == 1 && m.ctor_types[x.name] == short do return write_json(m, b, x.args[0]) // a distinct type
		strings.write_byte(b, '{')
		native.json_quote(b, short)
		strings.write_string(b, ":[")
		for e, i in x.args {
			if i > 0 do strings.write_byte(b, ',')
			if !write_json(m, b, e) do return false
		}
		strings.write_string(b, "]}")
	case:
		return false
	}
	return true
}


// ---------------------------------------------------------------- decoding by type (spec §20.3)

// A value of the schema's type from a JSON tree; on failure, a message with the path.
decode_as :: proc(m: ^Machine, n: native.Json_Node, sch: ^native.Schema, set: ^native.Schema_Set, path: ^native.Path) -> (Value, string) {
	expected :: proc(path: ^native.Path, what: string, n: native.Json_Node) -> string {
		return fmt.tprintf("at %s: expected %s, found %s", native.path_string(path, context.temp_allocator), what, native.json_kind_name(n))
	}
	switch sch.kind {
	case .Int:
		if n.kind != .Num || n.n != f64(i64(n.n)) || n.n < -9007199254740992 || n.n > 9007199254740992 do return nil, expected(path, "a whole number", n)
		return i64(n.n), ""
	case .Float:
		if n.kind != .Num do return nil, expected(path, "a number", n)
		return n.n, ""
	case .String:
		if n.kind != .Str do return nil, expected(path, "a string", n)
		return n.s, ""
	case .Bool:
		if n.kind != .Bool do return nil, expected(path, "a boolean", n)
		return n.b, ""
	case .Unit:
		if n.kind != .Null do return nil, expected(path, "null", n)
		return nil, ""
	case .Json:
		return json_value(m, n), ""
	case .Bytes:
		if n.kind != .Str do return nil, expected(path, "a Base64 string", n)
		raw, ok := native.base64_decode(n.s, false, context.temp_allocator)
		if !ok do return nil, expected(path, "a Base64 string", n)
		return ctor("Bytes.BytesData", raw), ""
	case .List:
		if n.kind != .Arr do return nil, expected(path, "an array", n)
		items := make([]Value, len(n.items))
		for x, i in n.items {
			append(&path.parts, fmt.tprintf("[%d]", i))
			v, msg := decode_as(m, x, sch.elem, set, path)
			pop(&path.parts)
			if msg != "" do return nil, msg
			items[i] = v
		}
		l := new(List_V)
		l.items = items
		return l, ""
	case .Option:
		if n.kind == .Null do return ctor("Option.None"), ""
		v, msg := decode_as(m, n, sch.elem, set, path)
		if msg != "" do return nil, msg
		return ctor("Option.Some", v), ""
	case .Map:
		if n.kind != .Obj do return nil, expected(path, "an object", n)
		vals := make([]Value, len(n.keys), context.temp_allocator)
		for k, i in n.keys {
			append(&path.parts, fmt.tprintf(".%s", k))
			v, msg := decode_as(m, n.items[i], sch.elem, set, path)
			pop(&path.parts)
			if msg != "" do return nil, msg
			vals[i] = v
		}
		build :: proc(m: ^Machine, keys: []string, vals: []Value, lo, hi: int) -> (Value, i64) {
			if lo >= hi do return ctor("Map.MapEmpty"), 0
			mid := (lo + hi) / 2
			l, hl := build(m, keys, vals, lo, mid)
			r, hr := build(m, keys, vals, mid + 1, hi)
			h := 1 + max(hl, hr)
			return ctor("Map.MapNode", l, keys[mid], vals[mid], r, h), h
		}
		m, _ := build(m, n.keys, vals, 0, len(n.keys))
		return m, ""
	case .Tuple:
		if n.kind != .Arr || len(n.items) != len(sch.items) do return nil, expected(path, fmt.tprintf("an array of %d", len(sch.items)), n)
		names := make([]string, len(sch.items), context.temp_allocator)
		for i in 0 ..< len(names) do names[i] = fmt.tprintf("_%d", i)
		sorted := make([]string, len(names), context.temp_allocator)
		copy(sorted, names)
		slice.sort(sorted)
		r := new(Record_V)
		r.names = sorted
		r.vals = make([]Value, len(sorted))
		for name, i in sorted {
			idx, _ := strconv.parse_int(name[1:])
			append(&path.parts, fmt.tprintf("[%d]", idx))
			v, msg := decode_as(m, n.items[idx], sch.items[idx], set, path)
			pop(&path.parts)
			if msg != "" do return nil, msg
			r.vals[i] = v
		}
		return r, ""
	case .Record:
		if n.kind != .Obj do return nil, expected(path, "an object", n)
		r := new(Record_V)
		r.names = slice.clone(sch.names[:])
		r.vals = make([]Value, len(sch.names))
		for name, i in sch.names {
			x, present := native.json_member(n, name)
			if !present {
				switch sch.flags[i] {
				case 'o':
					r.vals[i] = ctor("Option.None")
					continue
				case 'd':
					decl, ok := m.fns[sch.defaults[i]]
					if !ok do return nil, fmt.tprintf("internal: no default `%s`", sch.defaults[i])
					denv := new_env(m, m.globals, m.root_caps)
					denv.file = m.file_of[decl]
					syntax.ensure_body(decl)
					v, ok2 := run(m, decl.body, denv, nil)
					if !ok2 do return nil, "a field default failed"
					r.vals[i] = v
					continue
				}
				return nil, fmt.tprintf("at %s: missing field `%s`", native.path_string(path, context.temp_allocator), name)
			}
			append(&path.parts, fmt.tprintf(".%s", name))
			v, msg := decode_as(m, x, sch.items[i], set, path)
			pop(&path.parts)
			if msg != "" do return nil, msg
			r.vals[i] = v
		}
		return r, ""
	case .Distinct:
		v, msg := decode_as(m, n, sch.elem, set, path)
		if msg != "" do return nil, msg
		return ctor(sch.key, v), ""
	case .Variant:
		def := &set.defs[sch.def]
		name := ""
		payload: native.Json_Node
		has_payload := false
		if n.kind == .Str {
			name = n.s
		} else if n.kind == .Obj && len(n.keys) == 1 {
			name = n.keys[0]
			payload = n.items[0]
			has_payload = true
		} else {
			return nil, expected(path, fmt.tprintf("a `%s` (a constructor name, or an object with one constructor)", def.name), n)
		}
		for &c in def.ctors {
			if c.short != name do continue
			if len(c.args) == 0 {
				if has_payload && !(payload.kind == .Arr && len(payload.items) == 0) do return nil, expected(path, fmt.tprintf("`%s` without fields", name), payload)
				return ctor(c.key), ""
			}
			if !has_payload do return nil, fmt.tprintf("at %s: `%s` needs its fields: {{\"%s\": [...]}}", native.path_string(path, context.temp_allocator), name, name)
			elems := payload.items
			single := [1]native.Json_Node{payload}
			if payload.kind != .Arr {
				if len(c.args) != 1 do return nil, expected(path, fmt.tprintf("an array of %d fields for `%s`", len(c.args), name), payload)
				elems = single[:]
			} else if len(payload.items) != len(c.args) {
				return nil, expected(path, fmt.tprintf("an array of %d fields for `%s`", len(c.args), name), payload)
			}
			args := make([]Value, len(c.args))
			for a, i in c.args {
				append(&path.parts, fmt.tprintf(".%s[%d]", name, i))
				v, msg := decode_as(m, elems[i], a, set, path)
				pop(&path.parts)
				if msg != "" do return nil, msg
				args[i] = v
			}
			return ctor(c.key, ..args), ""
		}
		return nil, fmt.tprintf("at %s: `%s` has no constructor `%s`", native.path_string(path, context.temp_allocator), def.name, name)
	}
	return nil, "internal: unknown schema"
}

// `Map.get`/`Map.set` natively (register 159), the prelude's algorithm (zvm/mapnative.odin).
@(private)
is_map_node :: proc(c: ^Ctor_V) -> bool {
	return c.name == "Map.MapNode" || c.name == "Map@prelude.MapNode"
}

@(private)
t0_map_height :: proc(m: Value) -> i64 {
	c, isc := m.(^Ctor_V)
	return isc && is_map_node(c) ? c.args[4].(i64) : 0
}

@(private)
t0_map_node :: proc(l, k, v, r: Value) -> Value {
	return ctor("Map.MapNode", l, k, v, r, 1 + max(t0_map_height(l), t0_map_height(r)))
}

@(private)
t0_map_parts :: proc(m: Value) -> (l, k, v, r: Value, ok: bool) {
	c, isc := m.(^Ctor_V)
	if !isc || !is_map_node(c) do return
	return c.args[0], c.args[1], c.args[2], c.args[3], true
}

@(private)
t0_map_balance :: proc(l, k, v, r: Value) -> Value {
	hl, hr := t0_map_height(l), t0_map_height(r)
	if hl > hr + 1 {
		ll, lk, lv, lr, ok := t0_map_parts(l)
		if !ok do return t0_map_node(l, k, v, r)
		if t0_map_height(ll) >= t0_map_height(lr) do return t0_map_node(ll, lk, lv, t0_map_node(lr, k, v, r))
		lrl, lrk, lrv, lrr, ok2 := t0_map_parts(lr)
		if !ok2 do return t0_map_node(l, k, v, r)
		return t0_map_node(t0_map_node(ll, lk, lv, lrl), lrk, lrv, t0_map_node(lrr, k, v, r))
	}
	if hr > hl + 1 {
		rl, rk, rv, rr, ok := t0_map_parts(r)
		if !ok do return t0_map_node(l, k, v, r)
		if t0_map_height(rr) >= t0_map_height(rl) do return t0_map_node(t0_map_node(l, k, v, rl), rk, rv, rr)
		rll, rlk, rlv, rlr, ok2 := t0_map_parts(rl)
		if !ok2 do return t0_map_node(l, k, v, r)
		return t0_map_node(t0_map_node(l, k, v, rll), rlk, rlv, t0_map_node(rlr, rk, rv, rr))
	}
	return t0_map_node(l, k, v, r)
}

@(private)
t0_map_set :: proc(m, key, value: Value) -> Value {
	l, k, v, r, is_node := t0_map_parts(m)
	if !is_node {
		empty := ctor("Map.MapEmpty")
		return ctor("Map.MapNode", empty, key, value, empty, i64(1))
	}
	c := compare(key, k)
	if c < 0 do return t0_map_balance(t0_map_set(l, key, value), k, v, r)
	if c > 0 do return t0_map_balance(l, k, v, t0_map_set(r, key, value))
	return ctor("Map.MapNode", l, key, value, r, m.(^Ctor_V).args[4])
}
