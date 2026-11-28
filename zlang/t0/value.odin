// Package t0: the definitional evaluator (spec §8.4, tier T0). Written for clarity and
// semantic fidelity, not speed: it is the oracle every faster tier is tested against.
//
// It is a CEK machine whose continuation is an explicit, immutable list of frames, so that
// effect handlers get exactly the spec's semantics:
//   - capabilities are lexical (closures capture them; top-level fns receive the caller's),
//   - tail-resumptive clauses run on top of the stack and return to the perform site,
//   - abortive clauses discard the frames up to their prompt,
//   - control clauses freeze the frames up to the prompt into a continuation; every resume
//     thaws a fresh copy (one-shot and multi-shot are the same path, spec §9.4).
package t0

import "../syntax"
import "../diag"
import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"

Unit_V :: struct {}

Value :: union {
	Unit_V,
	i64,
	f64,
	bool,
	string,
	^List_V,
	^Record_V,
	^Ctor_V,
	^Closure_V,
	^Cont_V,
	^Ref_V,
	^Fiber_T,
	^Chan_T,
}

Ref_V :: struct {
	value: Value,
}

List_V :: struct {
	items: []Value,
	buf:   ^[dynamic]Value, // shared append buffer (same frontier trick as the VM)
}

Record_V :: struct {
	names: []string, // sorted
	vals:  []Value,
}

Ctor_V :: struct {
	name: string,
	args: []Value,
}

Closure_Kind :: enum u8 {
	Lambda,
	Global,  // a top-level fn used as a value: carries the capabilities of its creation site
	Builtin,
	Ctor,
	Op,
}

Closure_V :: struct {
	kind:   Closure_Kind,
	lambda: ^syntax.Lambda_E,
	decl:   ^syntax.Fn_Decl,
	name:   string,
	env:    ^Env,
	caps:   ^Caps,
	arity:  int,
}

Cont_V :: struct {
	frames: []Frame, // top → prompt (inclusive), frozen
	serial: u64,     // envs younger than this belong to the continuation and are copied on thaw
	resumed: bool,   // resumed at least once, or finalized (cont_finalize)
}

Env :: struct {
	parent: ^Env,
	names:  [dynamic]string,
	vals:   [dynamic]Value,
	serial: u64,
	caps:   ^Caps,
	file:   int, // the file whose code runs in this environment (for defect locations)
	// a function's own environment: who called it and from where, so a defect inside the
	// prelude is reported at the user's call, as the VM does
	caller:    ^Env,
	call_span: diag.Span,
	fn_name:   string, // a function's own environment: its name, for stack traces
	fiber_root: bool,  // the environment a fiber's body started in: its stack ends here
	handled_by: ^Instance, // a clause's environment: the handler that runs it (traces)
}

Caps :: struct {
	next:   ^Caps,
	effect: string,
	inst:   ^Instance,
}

Instance :: struct {
	effect:       string,
	clauses:      map[string][dynamic]^syntax.Clause, // tried in order; unmatched → forwarded
	value_clause: ^syntax.Clause,
	env:          ^Env,  // lexical environment of the clauses
	clause_caps:  ^Caps, // capabilities the clauses see (deep handler: outer + siblings)
	native:       bool,
	fns:          map[string]Value, // a handler value's operations (closures), spec §4.4
	name:         string,    // a named handler's name ("" for inline clauses)
	site:         diag.Span, // where it was installed, for traces (§20.5)
	site_file:    int,
}

lookup_cap :: proc(caps: ^Caps, effect: string) -> ^Instance {
	for c := caps; c != nil; c = c.next {
		if c.effect == effect do return c.inst
	}
	return nil
}

record_get :: proc(r: ^Record_V, name: string) -> (Value, bool) {
	for n, i in r.names do if n == name do return r.vals[i], true
	return nil, false
}

// ---------------------------------------------------------------- show

show :: proc(v: Value) -> string {
	b := strings.builder_make()
	write_value(&b, v, true)
	return strings.to_string(b)
}

write_float :: proc(b: ^strings.Builder, f: f64) {
	if math.is_nan(f) {strings.write_string(b, "NaN"); return}
	if math.is_inf(f, 1) {strings.write_string(b, "Infinity"); return}
	if math.is_inf(f, -1) {strings.write_string(b, "-Infinity"); return}
	buf: [64]u8
	s := strconv.write_float(buf[:], f, 'g', -1, 64)
	if len(s) > 0 && s[0] == '+' do s = s[1:]
	strings.write_string(b, s)
	if !strings.contains_any(s, ".eEn") do strings.write_string(b, ".0")
}

// Hand-written instances of variant types (spec §3.8), set by the machine (see zvm/value.odin).
t0_show_hook:    proc(v: Value) -> (string, bool)
t0_compare_hook: proc(a, b: Value) -> (int, bool)
t0_eq_hook:      proc(a, b: Value) -> (bool, bool)

write_value :: proc(b: ^strings.Builder, v: Value, top: bool) {
	if _, isc := v.(^Ctor_V); isc && t0_show_hook != nil {
		if s, ok := t0_show_hook(v); ok {
			strings.write_string(b, s)
			return
		}
	}
	switch x in v {
	case Unit_V:
		strings.write_string(b, "()")
	case i64:
		strings.write_i64(b, x)
	case f64:
		write_float(b, x)
	case bool:
		strings.write_string(b, x ? "true" : "false")
	case string:
		if top do strings.write_string(b, x)
		else do fmt.sbprintf(b, "%q", x)
	case ^List_V:
		strings.write_byte(b, '[')
		for item, i in x.items {
			if i > 0 do strings.write_string(b, ", ")
			write_value(b, item, false)
		}
		strings.write_byte(b, ']')
	case ^Record_V:
		if is_tuple(x) {
			strings.write_byte(b, '(')
			for i in 0 ..< len(x.names) {
				if i > 0 do strings.write_string(b, ", ")
				fv, _ := record_get(x, fmt.tprintf("_%d", i))
				write_value(b, fv, false)
			}
			strings.write_byte(b, ')')
			return
		}
		if len(x.names) == 0 {
			strings.write_string(b, "{}")
			return
		}
		strings.write_string(b, "{ ")
		for n, i in x.names {
			if i > 0 do strings.write_string(b, ", ")
			fmt.sbprintf(b, "%s: ", n)
			write_value(b, x.vals[i], false)
		}
		strings.write_string(b, " }")
	case ^Ctor_V:
		if is_map(x) {
			es := map_entries(x)
			// the literal's own form, `["a": 1]` (`[:]` when empty)
			if len(es) == 0 {
				strings.write_string(b, "[:]")
				return
			}
			strings.write_byte(b, '[')
			for i := 0; i < len(es); i += 2 {
				if i > 0 do strings.write_string(b, ", ")
				write_value(b, es[i], false)
				strings.write_string(b, ": ")
				write_value(b, es[i + 1], false)
			}
			strings.write_byte(b, ']')
			return
		}
		strings.write_string(b, short_ctor_name(x.name))
		if len(x.args) > 0 {
			strings.write_byte(b, '(')
			for a, i in x.args {
				if i > 0 do strings.write_string(b, ", ")
				write_value(b, a, false)
			}
			strings.write_byte(b, ')')
		}
	case ^Closure_V:
		strings.write_string(b, "<fn>")
	case ^Cont_V:
		strings.write_string(b, "<continuation>")
	case ^Ref_V:
		strings.write_string(b, "Ref(")
		write_value(b, x.value, false)
		strings.write_byte(b, ')')
	case ^Fiber_T:
		strings.write_string(b, "<fiber>")
	case ^Chan_T:
		strings.write_string(b, "<channel>")
	}
}

// ---------------------------------------------------------------- equality and order

values_equal :: proc(a, b: Value) -> bool {
	switch x in a {
	case Unit_V:
		_, ok := b.(Unit_V)
		return ok
	case i64:
		y, ok := b.(i64)
		return ok && x == y
	case f64:
		y, ok := b.(f64)
		return ok && x == y
	case bool:
		y, ok := b.(bool)
		return ok && x == y
	case string:
		y, ok := b.(string)
		return ok && x == y
	case ^List_V:
		y, ok := b.(^List_V)
		if !ok || len(x.items) != len(y.items) do return false
		for i in 0 ..< len(x.items) do if !values_equal(x.items[i], y.items[i]) do return false
		return true
	case ^Record_V:
		y, ok := b.(^Record_V)
		if !ok || len(x.names) != len(y.names) do return false
		for i in 0 ..< len(x.names) {
			if x.names[i] != y.names[i] || !values_equal(x.vals[i], y.vals[i]) do return false
		}
		return true
	case ^Ctor_V:
		if is_map(x) && is_map(b) do return compare_entries(map_entries(x), map_entries(b)) == 0
		if t0_eq_hook != nil {
			if r, ok := t0_eq_hook(a, b); ok do return r
		}
		y, ok := b.(^Ctor_V)
		if !ok || x.name != y.name || len(x.args) != len(y.args) do return false
		for i in 0 ..< len(x.args) do if !values_equal(x.args[i], y.args[i]) do return false
		return true
	case ^Closure_V:
		y, ok := b.(^Closure_V)
		return ok && x == y
	case ^Cont_V:
		y, ok := b.(^Cont_V)
		return ok && x == y
	case ^Ref_V:
		y, ok := b.(^Ref_V)
		return ok && x == y
	case ^Fiber_T:
		y, ok := b.(^Fiber_T)
		return ok && x == y
	case ^Chan_T:
		y, ok := b.(^Chan_T)
		return ok && x == y
	}
	return false
}

// Constructor declaration order (the derived ordering, spec §3.8); set by the host.
ctor_tags: map[string]int

// Structural ordering, identical to the VM's (zvm/value.odin).
compare :: proc(a, b: Value) -> int {
	if is_map(a) && is_map(b) do return compare_entries(map_entries(a), map_entries(b))
	ka, kb := kind_rank(a), kind_rank(b)
	if ka != kb do return ka < kb ? -1 : 1
	switch x in a {
	case Unit_V:
		return 0
	case i64:
		y := b.(i64)
		return x < y ? -1 : (x > y ? 1 : 0)
	case f64:
		y := b.(f64)
		return x < y ? -1 : (x > y ? 1 : 0)
	case bool:
		y := b.(bool)
		return x == y ? 0 : (!x ? -1 : 1)
	case string:
		return strings.compare(x, b.(string))
	case ^List_V:
		y := b.(^List_V)
		for i in 0 ..< min(len(x.items), len(y.items)) do if c := compare(x.items[i], y.items[i]); c != 0 do return c
		return len(x.items) < len(y.items) ? -1 : (len(x.items) > len(y.items) ? 1 : 0)
	case ^Record_V:
		y := b.(^Record_V)
		for i in 0 ..< min(len(x.vals), len(y.vals)) {
			if c := strings.compare(x.names[i], y.names[i]); c != 0 do return c
			if c := compare(x.vals[i], y.vals[i]); c != 0 do return c
		}
		return len(x.vals) < len(y.vals) ? -1 : (len(x.vals) > len(y.vals) ? 1 : 0)
	case ^Ctor_V:
		if t0_compare_hook != nil {
			if r, ok := t0_compare_hook(a, b); ok do return r
		}
		y := b.(^Ctor_V)
		tx, ty := ctor_tags[x.name], ctor_tags[y.name]
		if tx != ty do return tx < ty ? -1 : 1
		for i in 0 ..< min(len(x.args), len(y.args)) do if c := compare(x.args[i], y.args[i]); c != 0 do return c
		return 0
	case ^Closure_V, ^Cont_V, ^Ref_V, ^Fiber_T, ^Chan_T:
	}
	return 0
}

// Matches the VM's tag order: Unit, Int, Float, Bool, Str, List, Rec, Ctor, then the rest.
@(private)
kind_rank :: proc(v: Value) -> int {
	switch _ in v {
	case Unit_V:      return 0
	case i64:         return 1
	case f64:         return 2
	case bool:        return 3
	case string:      return 4
	case ^List_V:     return 5
	case ^Record_V:   return 6
	case ^Ctor_V:     return 7
	case ^Closure_V:  return 8
	case ^Cont_V:     return 10
	case ^Ref_V:      return 11
	case ^Fiber_T:    return 12
	case ^Chan_T:     return 13
	}
	return 14
}

is_map :: proc(v: Value) -> bool {
	c, ok := v.(^Ctor_V)
	return ok && (c.name == "Map.MapNode" || c.name == "Map.MapEmpty")
}

map_entries :: proc(v: Value) -> [dynamic]Value {
	out := make([dynamic]Value)
	walk :: proc(v: Value, out: ^[dynamic]Value) {
		c := v.(^Ctor_V)
		if c.name != "Map.MapNode" do return
		walk(c.args[0], out)
		append(out, c.args[1], c.args[2])
		walk(c.args[3], out)
	}
	walk(v, &out)
	return out
}

compare_entries :: proc(x, y: [dynamic]Value) -> int {
	for i in 0 ..< min(len(x), len(y)) do if c := compare(x[i], y[i]); c != 0 do return c
	return len(x) < len(y) ? -1 : (len(x) > len(y) ? 1 : 0)
}

is_tuple :: proc(r: ^Record_V) -> bool {
	if len(r.names) < 2 do return false
	for i in 0 ..< len(r.names) {
		if _, ok := record_get(r, fmt.tprintf("_%d", i)); !ok do return false
	}
	return true
}

// A constructor's identity is `Type.Ctor`; values print the name source writes: `Some(1)`.
short_ctor_name :: proc(key: string) -> string {
	for i in 0 ..< len(key) do if key[i] == '.' do return key[i + 1:]
	return key
}

// ---------------------------------------------------------------- pretty (as zvm's write_pretty)

write_pretty :: proc(b: ^strings.Builder, v: Value, indent: int) {
	one := strings.builder_make(context.temp_allocator)
	write_value(&one, v, false)
	flat := strings.to_string(one)
	if indent + len(flat) <= 80 || !pretty_breakable(v) {
		strings.write_string(b, flat)
		return
	}
	pad :: proc(b: ^strings.Builder, n: int) {for _ in 0 ..< n do strings.write_byte(b, ' ')}
	inner := indent + 2
	#partial switch x in v {
	case ^List_V:
		strings.write_string(b, "[\n")
		for item in x.items {
			pad(b, inner)
			write_pretty(b, item, inner)
			strings.write_string(b, ",\n")
		}
		pad(b, indent)
		strings.write_byte(b, ']')
	case ^Record_V:
		tuple := is_tuple(x)
		strings.write_string(b, tuple ? "(\n" : "{\n")
		for name, i in x.names {
			pad(b, inner)
			if !tuple do fmt.sbprintf(b, "%s: ", name)
			fv := x.vals[i]
			if tuple do fv, _ = record_get(x, fmt.tprintf("_%d", i))
			write_pretty(b, fv, inner)
			strings.write_string(b, ",\n")
		}
		pad(b, indent)
		strings.write_byte(b, tuple ? ')' : '}')
	case ^Ctor_V:
		if is_map(v) {
			es := map_entries(v)
			if len(es) == 0 {
				strings.write_string(b, "[:]")
				return
			}
			strings.write_string(b, "[\n")
			for i := 0; i < len(es); i += 2 {
				pad(b, inner)
				write_value(b, es[i], false)
				strings.write_string(b, ": ")
				write_pretty(b, es[i + 1], inner)
				strings.write_string(b, ",\n")
			}
			pad(b, indent)
			strings.write_byte(b, ']')
			return
		}
		strings.write_string(b, short_ctor_name(x.name))
		strings.write_string(b, "(\n")
		for a in x.args {
			pad(b, inner)
			write_pretty(b, a, inner)
			strings.write_string(b, ",\n")
		}
		pad(b, indent)
		strings.write_byte(b, ')')
	}
}

@(private)
pretty_breakable :: proc(v: Value) -> bool {
	#partial switch x in v {
	case ^List_V:   return len(x.items) > 0
	case ^Record_V: return len(x.names) > 0
	case ^Ctor_V:
		if is_map(v) do return true
		if t0_show_hook != nil {
			if _, ok := t0_show_hook(v); ok do return false
		}
		return len(x.args) > 0
	}
	return false
}
