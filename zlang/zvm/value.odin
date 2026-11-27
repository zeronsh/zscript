// Package zvm: the register virtual machine (spec §8, tier T1p: portable interpreter).
//
// Values are 16-byte tagged words. Registers live in one contiguous stack; each call gets a
// window. Effects follow spec §9: tail-resumptive clauses run as plain calls, abortive ones
// unwind to their prompt, and control clauses freeze the frames between the perform site and
// the prompt (registers included) into an immutable continuation that every resume thaws as
// a fresh copy — the copy-out design of §9.4.
package zvm

import "../syntax"
import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"

Tag :: enum u8 {
	Unit,
	Int,
	Float,
	Bool,
	Str,
	List,
	Rec,
	Ctor,
	Clo,
	Box,
	Cont,
	Ref,
	Fiber,
	Chan,
}

Val :: struct {
	tag:   Tag,
	using _: struct #raw_union {
		i: i64,
		f: f64,
		b: bool,
		p: rawptr,
	},
}

UNIT :: Val{tag = .Unit}

vint :: #force_inline proc(i: i64) -> Val {v := Val{tag = .Int}; v.i = i; return v}
vfloat :: #force_inline proc(f: f64) -> Val {v := Val{tag = .Float}; v.f = f; return v}
vbool :: #force_inline proc(b: bool) -> Val {v := Val{tag = .Bool}; v.b = b; return v}
vptr :: #force_inline proc(t: Tag, p: rawptr) -> Val {v := Val{tag = t}; v.p = p; return v}

Str_O :: struct {
	s: string,
}
List_O :: struct {
	items: []Val,
	block: rawptr, // the backing Vals block (`items` may be a suffix of it)
}
Shape :: struct {
	names: []string, // sorted
}
Rec_O :: struct {
	shape: ^Shape,
	vals:  []Val,
}
Ctor_O :: struct {
	ctor: ^Ctor_Info,
	args: []Val,
}
Ctor_Info :: struct {
	name:      string,
	type_name: string,
	arity:     int,
}
Box_O :: struct {
	v:      Val,
	serial: u64,
}
Ref_O :: struct {
	v: Val,
}

Clo_Kind :: enum u8 {
	Proto,   // compiled lambda / block / local fn
	Global,  // a top-level fn used as a value
	Builtin,
	Ctor,
}

Clo_O :: struct {
	kind:     Clo_Kind,
	proto:    ^Proto,
	caps:     ^Caps,
	captures: []Val,
	ctor:     ^Ctor_Info,
	builtin:  int,
	arity:    int,
}

// Strings own their bytes (copied into a collected block).
vstr :: proc(s: string) -> Val {
	o := gc_new(Str_O, .Str)
	o.s = gc_string(s)
	return vptr(.Str, o)
}

as_str :: #force_inline proc(v: Val) -> string {return (^Str_O)(v.p).s}
as_list :: #force_inline proc(v: Val) -> ^List_O {return (^List_O)(v.p)}
as_rec :: #force_inline proc(v: Val) -> ^Rec_O {return (^Rec_O)(v.p)}
as_ctor :: #force_inline proc(v: Val) -> ^Ctor_O {return (^Ctor_O)(v.p)}
as_clo :: #force_inline proc(v: Val) -> ^Clo_O {return (^Clo_O)(v.p)}
as_box :: #force_inline proc(v: Val) -> ^Box_O {return (^Box_O)(v.p)}

rec_get :: proc(r: ^Rec_O, name: string) -> (Val, bool) {
	for n, i in r.shape.names do if n == name do return r.vals[i], true
	return UNIT, false
}

// ---------------------------------------------------------------- show (identical to T0's)

show :: proc(v: Val) -> string {
	b := strings.builder_make(context.temp_allocator)
	write_val(&b, v, true)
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

is_tuple :: proc(r: ^Rec_O) -> bool {
	if len(r.shape.names) < 2 do return false
	for i in 0 ..< len(r.shape.names) {
		if _, ok := rec_get(r, fmt.tprintf("_%d", i)); !ok do return false
	}
	return true
}

write_val :: proc(b: ^strings.Builder, v: Val, top: bool) {
	switch v.tag {
	case .Unit:
		strings.write_string(b, "()")
	case .Int:
		strings.write_i64(b, v.i)
	case .Float:
		write_float(b, v.f)
	case .Bool:
		strings.write_string(b, v.b ? "true" : "false")
	case .Str:
		if top do strings.write_string(b, as_str(v))
		else do fmt.sbprintf(b, "%q", as_str(v))
	case .List:
		strings.write_byte(b, '[')
		for item, i in as_list(v).items {
			if i > 0 do strings.write_string(b, ", ")
			write_val(b, item, false)
		}
		strings.write_byte(b, ']')
	case .Rec:
		r := as_rec(v)
		if is_tuple(r) {
			strings.write_byte(b, '(')
			for i in 0 ..< len(r.shape.names) {
				if i > 0 do strings.write_string(b, ", ")
				fv, _ := rec_get(r, fmt.tprintf("_%d", i))
				write_val(b, fv, false)
			}
			strings.write_byte(b, ')')
			return
		}
		if len(r.shape.names) == 0 {
			strings.write_string(b, "{}")
			return
		}
		strings.write_string(b, "{ ")
		for n, i in r.shape.names {
			if i > 0 do strings.write_string(b, ", ")
			fmt.sbprintf(b, "%s: ", n)
			write_val(b, r.vals[i], false)
		}
		strings.write_string(b, " }")
	case .Ctor:
		c := as_ctor(v)
		strings.write_string(b, c.ctor.name)
		if len(c.args) > 0 {
			strings.write_byte(b, '(')
			for a, i in c.args {
				if i > 0 do strings.write_string(b, ", ")
				write_val(b, a, false)
			}
			strings.write_byte(b, ')')
		}
	case .Clo:
		strings.write_string(b, "<fn>")
	case .Fiber:
		strings.write_string(b, "<fiber>")
	case .Chan:
		strings.write_string(b, "<channel>")
	case .Cont:
		strings.write_string(b, "<continuation>")
	case .Box:
		write_val(b, as_box(v).v, top)
	case .Ref:
		strings.write_string(b, "Ref(")
		write_val(b, (^Ref_O)(v.p).v, false)
		strings.write_byte(b, ')')
	}
}

equal :: proc(a, b: Val) -> bool {
	if a.tag != b.tag do return false
	switch a.tag {
	case .Unit:  return true
	case .Int:   return a.i == b.i
	case .Float: return a.f == b.f
	case .Bool:  return a.b == b.b
	case .Str:   return as_str(a) == as_str(b)
	case .List:
		x, y := as_list(a), as_list(b)
		if len(x.items) != len(y.items) do return false
		for i in 0 ..< len(x.items) do if !equal(x.items[i], y.items[i]) do return false
		return true
	case .Rec:
		x, y := as_rec(a), as_rec(b)
		if len(x.shape.names) != len(y.shape.names) do return false
		for i in 0 ..< len(x.vals) {
			if x.shape.names[i] != y.shape.names[i] || !equal(x.vals[i], y.vals[i]) do return false
		}
		return true
	case .Ctor:
		x, y := as_ctor(a), as_ctor(b)
		if x.ctor != y.ctor || len(x.args) != len(y.args) do return false
		for i in 0 ..< len(x.args) do if !equal(x.args[i], y.args[i]) do return false
		return true
	case .Clo, .Cont, .Ref, .Box, .Fiber, .Chan:
		return a.p == b.p
	}
	return false
}

compare :: proc(a, b: Val) -> int {
	#partial switch a.tag {
	case .Int:   return a.i < b.i ? -1 : (a.i > b.i ? 1 : 0)
	case .Float: return a.f < b.f ? -1 : (a.f > b.f ? 1 : 0)
	case .Str:   return strings.compare(as_str(a), as_str(b))
	}
	return 0
}

// The runtime type head of a value (matches the checker's `type_head`).
runtime_head :: proc(v: Val) -> string {
	switch v.tag {
	case .Unit:  return "Unit"
	case .Int:   return "Int"
	case .Float: return "Float"
	case .Bool:  return "Bool"
	case .Str:   return "String"
	case .List:  return "List"
	case .Rec:   return "{record}"
	case .Ctor:  return as_ctor(v).ctor.type_name
	case .Clo, .Cont: return "fn"
	case .Box:   return runtime_head(as_box(v).v)
	case .Ref:   return "Ref"
	case .Fiber: return "Fiber"
	case .Chan:  return "Channel"
	}
	return ""
}

// ---------------------------------------------------------------- shapes

Shapes :: struct {
	by_key: map[string]^Shape,
}

intern_shape :: proc(sh: ^Shapes, sorted_names: []string) -> ^Shape {
	key := strings.join(sorted_names, ",", context.temp_allocator)
	if s, ok := sh.by_key[key]; ok do return s
	s := new(Shape)
	s.names = make([]string, len(sorted_names))
	copy(s.names, sorted_names)
	sh.by_key[strings.clone(key)] = s
	return s
}

// Unused import guard for syntax in this file.
@(private)
_syntax_marker :: proc(_: ^syntax.Expr) {}
