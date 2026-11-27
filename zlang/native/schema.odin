package native

import "base:runtime"
import "core:strconv"
import "core:strings"
import "core:sync"

// Type schemas for decoding by type (spec §20.3): `user: User = Json.decode(text)` and
// `opts: Opts = Args.parse()`. The checker compiles the expected type into a compact string,
// and each engine walks the parsed schema to build values of that type. Grammar:
//
//   S ::= i | f | s | b | u        Int Float String Bool Unit
//       | j | y                    Json, Bytes (Base64 in JSON)
//       | l S | o S | m S          List, Option, Map<String, S>
//       | t N ; S…                 a tuple of N
//       | r N ; F…                 a record of N fields, sorted by name
//       | D K S                    a distinct type: constructor key K around S
//       | V N ;                    variant definition N (after the root)
//   F ::= K flag S                 flag: '-' required, 'o' an Option (missing is None),
//                                  'd' K: missing calls the default function K
//   K ::= length : text
//   defs ::= ( '|' K N ; ( K N ; S… )… )…     type name, then constructors with their fields

Schema_Kind :: enum u8 {
	Int,
	Float,
	String,
	Bool,
	Unit,
	Json,
	Bytes,
	List,
	Option,
	Map,
	Tuple,
	Record,
	Variant,
	Distinct,
}

Schema :: struct {
	kind:     Schema_Kind,
	elem:     ^Schema,
	items:    [dynamic]^Schema,
	names:    [dynamic]string,
	flags:    [dynamic]u8,
	defaults: [dynamic]string,
	key:      string,
	def:      int,
}

Ctor_Schema :: struct {
	key:   string,
	short: string,
	args:  [dynamic]^Schema,
}

Variant_Def :: struct {
	name:  string,
	ctors: [dynamic]Ctor_Schema,
}

Schema_Set :: struct {
	root: ^Schema,
	defs: [dynamic]Variant_Def,
}

@(private)
SP :: struct {
	s:   string,
	pos: int,
	ok:  bool,
}

@(private)
schema_cache: map[string]^Schema_Set
@(private)
schema_lock: sync.Mutex

// The parsed schema (cached for the life of the process).
schema_get :: proc(text: string) -> ^Schema_Set {
	sync.mutex_lock(&schema_lock)
	defer sync.mutex_unlock(&schema_lock)
	if s, ok := schema_cache[text]; ok do return s
	context.allocator = runtime.heap_allocator()
	if schema_cache == nil do schema_cache = make(map[string]^Schema_Set)
	p := SP{s = strings.clone(text), ok = true}
	set := new(Schema_Set)
	set.root = schema_node(&p)
	for p.ok && p.pos < len(p.s) && p.s[p.pos] == '|' {
		p.pos += 1
		d := Variant_Def{name = sk(&p)}
		n := snum(&p, ';')
		for _ in 0 ..< n {
			c := Ctor_Schema{key = sk(&p)}
			if i := strings.index_byte(c.key, '.'); i >= 0 do c.short = c.key[i + 1:]
			else do c.short = c.key
			na := snum(&p, ';')
			for _ in 0 ..< na do append(&c.args, schema_node(&p))
			append(&d.ctors, c)
		}
		append(&set.defs, d)
	}
	schema_cache[p.s] = set
	return set
}

@(private)
snum :: proc(p: ^SP, end: u8) -> int {
	start := p.pos
	for p.pos < len(p.s) && p.s[p.pos] != end do p.pos += 1
	n, ok := strconv.parse_int(p.s[start:p.pos])
	if !ok do p.ok = false
	p.pos += 1
	return n
}

@(private)
sk :: proc(p: ^SP) -> string {
	n := snum(p, ':')
	if p.pos + n > len(p.s) {
		p.ok = false
		return ""
	}
	out := p.s[p.pos:p.pos + n]
	p.pos += n
	return out
}

@(private)
schema_node :: proc(p: ^SP) -> ^Schema {
	n := new(Schema)
	if !p.ok || p.pos >= len(p.s) {
		p.ok = false
		return n
	}
	c := p.s[p.pos]
	p.pos += 1
	switch c {
	case 'i': n.kind = .Int
	case 'f': n.kind = .Float
	case 's': n.kind = .String
	case 'b': n.kind = .Bool
	case 'u': n.kind = .Unit
	case 'j': n.kind = .Json
	case 'y': n.kind = .Bytes
	case 'l': n.kind = .List; n.elem = schema_node(p)
	case 'o': n.kind = .Option; n.elem = schema_node(p)
	case 'm': n.kind = .Map; n.elem = schema_node(p)
	case 't':
		n.kind = .Tuple
		k := snum(p, ';')
		for _ in 0 ..< k do append(&n.items, schema_node(p))
	case 'r':
		n.kind = .Record
		k := snum(p, ';')
		for _ in 0 ..< k {
			append(&n.names, sk(p))
			flag: u8 = '-'
			if p.pos < len(p.s) do flag = p.s[p.pos]
			p.pos += 1
			append(&n.flags, flag)
			append(&n.defaults, flag == 'd' ? sk(p) : "")
			append(&n.items, schema_node(p))
		}
	case 'D':
		n.kind = .Distinct
		n.key = sk(p)
		n.elem = schema_node(p)
	case 'V':
		n.kind = .Variant
		n.def = snum(p, ';')
	case:
		p.ok = false
	}
	return n
}

// Where a decoding error is: `$.users[2].age`.
Path :: struct {
	parts: [dynamic]string,
}

path_string :: proc(path: ^Path, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "$")
	for p in path.parts do strings.write_string(&b, p)
	return strings.to_string(b)
}

json_kind_name :: proc(n: Json_Node) -> string {
	switch n.kind {
	case .Null: return "null"
	case .Bool: return "a boolean"
	case .Num:  return "a number"
	case .Str:  return "a string"
	case .Arr:  return "an array"
	case .Obj:  return "an object"
	}
	return "?"
}

// An object member's value, by key (keys are sorted).
json_member :: proc(n: Json_Node, key: string) -> (Json_Node, bool) {
	lo, hi := 0, len(n.keys)
	for lo < hi {
		mid := (lo + hi) / 2
		if n.keys[mid] < key do lo = mid + 1
		else do hi = mid
	}
	if lo < len(n.keys) && n.keys[lo] == key do return n.items[lo], true
	return {}, false
}

// ---------------------------------------------------------------- command lines (Args.parse)

// camelCase → kebab-case, as option names are written.
@(private)
kebab_case :: proc(name: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for ch, i in name {
		if ch >= 'A' && ch <= 'Z' {
			if i > 0 do strings.write_byte(&b, '-')
			strings.write_rune(&b, ch + ('a' - 'A'))
		} else {
			strings.write_rune(&b, ch)
		}
	}
	return strings.to_string(b)
}

Args_Outcome :: enum u8 {
	Ok,
	Help,
	Bad,
}

// Turns a command line into the JSON object the options record decodes from: `--name value`,
// `--name=value`, `--flag`, `--no-flag`, a repeated option for a list, positional arguments
// into a `List<String>` field named `paths` or `rest`, and `--` to end options.
args_to_json :: proc(args: []string, set: ^Schema_Set, order: string, allocator := context.allocator) -> (node: Json_Node, outcome: Args_Outcome, msg: string) {
	context.allocator = allocator
	rec := set.root
	if rec.kind != .Record do return {}, .Bad, "the options type must be a record"
	values := make(map[string][dynamic]Json_Node)
	positional_field := ""
	for name, i in rec.names {
		if (name == "paths" || name == "rest") && rec.items[i].kind == .List do positional_field = name
	}
	field_of :: proc(rec: ^Schema, flag: string) -> (int, bool) {
		for name, i in rec.names do if kebab_case(name) == flag do return i, true
		return -1, false
	}
	base :: proc(s: ^Schema) -> ^Schema {
		t := s
		for t.kind == .Option || t.kind == .Distinct do t = t.elem
		return t
	}
	scalar :: proc(s: ^Schema, text: string) -> (Json_Node, bool) {
		b := base(s)
		#partial switch b.kind {
		case .Int:
			n, ok := strconv.parse_i64(text)
			return {kind = .Num, n = f64(n)}, ok
		case .Float:
			x, ok := strconv.parse_f64(text)
			return {kind = .Num, n = x}, ok
		case .Bool:
			switch text {
			case "true", "yes", "1":  return {kind = .Bool, b = true}, true
			case "false", "no", "0":  return {kind = .Bool, b = false}, true
			}
			return {}, false
		}
		return {kind = .Str, s = text}, true
	}
	only_positional := false
	for i := 0; i < len(args); i += 1 {
		a := args[i]
		if !only_positional && (a == "--help" || a == "-h") do return {}, .Help, ""
		if !only_positional && a == "--" {
			only_positional = true
			continue
		}
		if !only_positional && strings.has_prefix(a, "--") {
			flag := a[2:]
			value := ""
			has_value := false
			if eq := strings.index_byte(flag, '='); eq >= 0 {
				value = flag[eq + 1:]
				flag = flag[:eq]
				has_value = true
			}
			fi, found := field_of(rec, flag)
			negated := false
			if !found && strings.has_prefix(flag, "no-") {
				fi, found = field_of(rec, flag[3:])
				negated = found
			}
			if !found {
				// the closest option, by edit distance, when it is close enough to be a typo
				best, best_d := "", 3
				for name in rec.names {
					k := kebab_case(name)
					if d := edit_distance(flag, k); d < best_d do best, best_d = k, d
				}
				if best != "" do return {}, .Bad, strings.concatenate({"unknown option --", flag, " (did you mean --", best, "?)"})
				return {}, .Bad, strings.concatenate({"unknown option --", flag})
			}
			name := rec.names[fi]
			ft := rec.items[fi]
			elem := ft.kind == .List ? ft.elem : ft
			if base(elem).kind == .Bool && !has_value {
				append_value(&values, name, Json_Node{kind = .Bool, b = !negated})
				continue
			}
			if negated do return {}, .Bad, strings.concatenate({"--no-", flag[3:], " is only for on/off options"})
			if !has_value {
				if i + 1 >= len(args) do return {}, .Bad, strings.concatenate({"--", flag, " needs a value"})
				i += 1
				value = args[i]
			}
			v, ok := scalar(elem, value)
			if !ok do return {}, .Bad, strings.concatenate({"--", flag, ": `", value, "` is not a valid value"})
			append_value(&values, name, v)
			continue
		}
		// a positional argument: the next required field not yet given (Python's Typer: a
		// field without a default is an argument, `zgrep PATTERN`; `--pattern x` works too),
		// then the `paths`/`rest` list
		taken := false
		for name in strings.split(order, ",", context.temp_allocator) {
			fi := -1
			for n, k in rec.names do if n == name do fi = k
			if fi < 0 do continue
			ft := rec.items[fi]
			if rec.flags[fi] != '-' || ft.kind == .Option || ft.kind == .List || base(ft).kind == .Bool do continue
			if name in values do continue
			v, ok := scalar(ft, a)
			if !ok do return {}, .Bad, strings.concatenate({"<", kebab_case(name), ">: `", a, "` is not a valid value"})
			append_value(&values, name, v)
			taken = true
			break
		}
		if taken do continue
		if positional_field == "" do return {}, .Bad, strings.concatenate({"unexpected argument `", a, "`"})
		append_value(&values, positional_field, Json_Node{kind = .Str, s = a})
	}
	// assemble the object: lists collect every occurrence; a scalar given twice keeps the last
	keys := make([dynamic]string)
	items := make([dynamic]Json_Node)
	for name, i in rec.names {
		vs, given := values[name]
		ft := rec.items[i]
		if !given {
			if base(ft).kind == .Bool && ft.kind != .Option && rec.flags[i] == '-' {
				append(&keys, name)
				append(&items, Json_Node{kind = .Bool, b = false}) // an absent flag is off
			} else if ft.kind == .List && rec.flags[i] == '-' {
				append(&keys, name)
				append(&items, Json_Node{kind = .Arr})
			} else if rec.flags[i] == '-' {
				return {}, .Bad, strings.concatenate({"missing <", kebab_case(name), "> (or --", kebab_case(name), ")"})
			}
			continue
		}
		append(&keys, name)
		if ft.kind == .List do append(&items, Json_Node{kind = .Arr, items = vs[:]})
		else do append(&items, vs[len(vs) - 1])
	}
	return {kind = .Obj, keys = keys[:], items = items[:]}, .Ok, ""

	append_value :: proc(values: ^map[string][dynamic]Json_Node, name: string, v: Json_Node) {
		list := values[name]
		append(&list, v)
		values[name] = list
	}
}

// Levenshtein distance (for suggesting an option a user mistyped).
@(private)
edit_distance :: proc(a, b: string) -> int {
	prev := make([]int, len(b) + 1, context.temp_allocator)
	cur := make([]int, len(b) + 1, context.temp_allocator)
	for j in 0 ..= len(b) do prev[j] = j
	for i in 1 ..= len(a) {
		cur[0] = i
		for j in 1 ..= len(b) {
			cost := a[i - 1] == b[j - 1] ? 0 : 1
			cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost)
		}
		prev, cur = cur, prev
	}
	return prev[len(b)]
}

// The program's name for usage lines (`Usage: logscan [options]`): the script or executable,
// set by whoever runs it.
program_name: string

// The usage text with the program's name in it.
usage_with_name :: proc(usage: string, allocator := context.temp_allocator) -> string {
	i := strings.index(usage, "Usage: ")
	if program_name == "" || i < 0 do return usage
	at := i + len("Usage: ")
	return strings.concatenate({usage[:at], program_name, " ", usage[at:]}, allocator)
}
