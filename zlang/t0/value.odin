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
}

Env :: struct {
	parent: ^Env,
	names:  [dynamic]string,
	vals:   [dynamic]Value,
	serial: u64,
	caps:   ^Caps,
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

write_value :: proc(b: ^strings.Builder, v: Value, top: bool) {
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
		strings.write_string(b, x.name)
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

compare :: proc(a, b: Value) -> int {
	switch x in a {
	case i64:
		y := b.(i64)
		return x < y ? -1 : (x > y ? 1 : 0)
	case f64:
		y := b.(f64)
		return x < y ? -1 : (x > y ? 1 : 0)
	case string:
		y := b.(string)
		return strings.compare(x, y)
	case Unit_V, bool, ^List_V, ^Record_V, ^Ctor_V, ^Closure_V, ^Cont_V, ^Ref_V, ^Fiber_T, ^Chan_T:
	}
	return 0
}

is_tuple :: proc(r: ^Record_V) -> bool {
	if len(r.names) < 2 do return false
	for i in 0 ..< len(r.names) {
		if _, ok := record_get(r, fmt.tprintf("_%d", i)); !ok do return false
	}
	return true
}
