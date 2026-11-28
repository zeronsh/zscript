// Package zvm: the register virtual machine (spec §8, tier T1p: portable interpreter).
//
// Values are 16-byte tagged words. Registers live in one contiguous stack; each call gets a
// window. Effects follow spec §9: tail-resumptive clauses run as plain calls, abortive ones
// unwind to their prompt, and control clauses freeze the frames between the perform site and
// the prompt (registers included) into an immutable continuation that every resume thaws as
// a fresh copy — the copy-out design of §9.4.
package zvm

import "base:runtime"
import "../diag"
import "../syntax"
import "core:fmt"
import "core:math"
import "core:strconv"
import "core:sync"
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
	tag:       int, // declaration order within its type: the derived ordering (spec §3.8)
	fields:    []string, // its field types (`ctor_fields`): identity across reloads needs them unchanged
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

// Accessors check the tag (register 149): code the compiler wrote never fails the check, but
// an image is data, and one forged or corrupted to use a value as the wrong kind must not read
// memory as that kind. A mismatch counts a fault and hands back a valid stand-in of the kind
// asked for (empty, inert), so execution stays memory-safe until `run` turns the fault into
// defect Z0951. The check is a compare and a well-predicted branch.
as_str :: #force_inline proc(v: Val) -> string {
	if v.tag != .Str do return fault_str()
	return (^Str_O)(v.p).s
}
as_list :: #force_inline proc(v: Val) -> ^List_O {
	if v.tag != .List do return fault_list()
	return (^List_O)(v.p)
}
as_rec :: #force_inline proc(v: Val) -> ^Rec_O {
	if v.tag != .Rec do return fault_rec()
	return (^Rec_O)(v.p)
}
as_ctor :: #force_inline proc(v: Val) -> ^Ctor_O {
	if v.tag != .Ctor do return fault_ctor()
	return (^Ctor_O)(v.p)
}
as_clo :: #force_inline proc(v: Val) -> ^Clo_O {
	if v.tag != .Clo do return fault_clo()
	return (^Clo_O)(v.p)
}
as_box :: #force_inline proc(v: Val) -> ^Box_O {
	if v.tag != .Box do return fault_box()
	return (^Box_O)(v.p)
}
as_ref :: #force_inline proc(v: Val) -> ^Ref_O {
	if v.tag != .Ref do return fault_ref()
	return (^Ref_O)(v.p)
}

// Faults since the running VM last checked (per thread: parallel workers run their own code).
@(thread_local)
type_faults: int

@(private = "file")
Stand_In :: struct($T: typeid) {
	h: Header,
	o: T,
}

// Each fault returns a fresh copy of the stand-in, so whatever the faulting code writes into one
// can't reach the next; they are permanent (never collected) and own nothing.
@(private = "file")
stand_in :: proc($T: typeid, o: T) -> ^T {
	s := new(Stand_In(T), runtime.heap_allocator())
	s.h.perm = true
	s.h.kind = .Box
	s.o = o
	return &s.o
}

@(private = "file")
stand_in_ctor := Ctor_Info{name = "?", type_name = "?"}
@(private = "file")
stand_in_shape := Shape{}

@(cold)
fault_str :: proc() -> string {type_faults += 1; return ""}
@(cold)
fault_list :: proc() -> ^List_O {type_faults += 1; return stand_in(List_O, {})}
@(cold)
fault_rec :: proc() -> ^Rec_O {type_faults += 1; return stand_in(Rec_O, {shape = &stand_in_shape})}
@(cold)
fault_ctor :: proc() -> ^Ctor_O {type_faults += 1; return stand_in(Ctor_O, {ctor = &stand_in_ctor})}
// An inert function: called (or run as a `handle` body) with any arguments, it returns `()`.
// It belongs to the running program, as every frame's code does.
@(cold)
fault_clo :: proc() -> ^Clo_O {
	type_faults += 1
	pr := new(Proto, runtime.heap_allocator())
	pr.name = "<stand-in>"
	pr.nregs = 8
	append(&pr.code, Instr{op = .LoadUnit}, Instr{op = .Ret})
	append(&pr.spans, diag.Span{}, diag.Span{})
	if cur_vm != nil do pr.prog = cur_vm.p
	return stand_in(Clo_O, {kind = .Proto, proto = pr})
}
@(cold)
fault_box :: proc() -> ^Box_O {type_faults += 1; return stand_in(Box_O, {})}
@(cold)
fault_ref :: proc() -> ^Ref_O {type_faults += 1; return stand_in(Ref_O, {})}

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

// Hand-written instances (spec §3.8): `fn Coin.show(self)`, `compare` and `eq` on a variant
// type replace the derived behaviour everywhere, generic code included, because a variant
// value carries its type. Set by the VM; they run the user's function.
user_show_hook:    proc(v: Val) -> (string, bool)
user_compare_hook: proc(a, b: Val) -> (int, bool)
user_eq_hook:      proc(a, b: Val) -> (bool, bool)

write_val :: proc(b: ^strings.Builder, v: Val, top: bool) {
	if v.tag == .Ctor && user_show_hook != nil {
		if s, ok := user_show_hook(v); ok {
			strings.write_string(b, s)
			return
		}
	}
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
		if is_map(v) {
			es := map_entries(v)
			// the literal's own form, `["a": 1]` (`[:]` when empty)
			if len(es) == 0 {
				strings.write_string(b, "[:]")
				return
			}
			strings.write_byte(b, '[')
			for i := 0; i < len(es); i += 2 {
				if i > 0 do strings.write_string(b, ", ")
				write_val(b, es[i], false)
				strings.write_string(b, ": ")
				write_val(b, es[i + 1], false)
			}
			strings.write_byte(b, ']')
			return
		}
		c := as_ctor(v)
		strings.write_string(b, short_ctor_name(c.ctor.name))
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
		write_val(b, as_ref(v).v, false)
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
		if is_map(a) && is_map(b) do return compare_entries(map_entries(a), map_entries(b)) == 0
		if user_eq_hook != nil {
			if r, ok := user_eq_hook(a, b); ok do return r
		}
		x, y := as_ctor(a), as_ctor(b)
		if x.ctor != y.ctor || len(x.args) != len(y.args) do return false
		for i in 0 ..< len(x.args) do if !equal(x.args[i], y.args[i]) do return false
		return true
	case .Clo, .Cont, .Ref, .Box, .Fiber, .Chan:
		return a.p == b.p
	}
	return false
}

// Structural ordering for every value but functions (spec §3.8): numbers, strings, false <
// true, lists and tuples lexicographically, records by field, variants by constructor
// declaration order then fields. Maps compare by their entries.
compare :: proc(a, b: Val) -> int {
	a, b := a, b
	if a.tag == .Box do a = as_box(a).v
	if b.tag == .Box do b = as_box(b).v
	if is_map(a) && is_map(b) do return compare_entries(map_entries(a), map_entries(b))
	if a.tag != b.tag do return int(a.tag) < int(b.tag) ? -1 : 1
	switch a.tag {
	case .Unit:  return 0
	case .Int:   return a.i < b.i ? -1 : (a.i > b.i ? 1 : 0)
	case .Float: return a.f < b.f ? -1 : (a.f > b.f ? 1 : 0)
	case .Bool:  return a.b == b.b ? 0 : (!a.b ? -1 : 1)
	case .Str:   return strings.compare(as_str(a), as_str(b))
	case .List:
		x, y := as_list(a).items, as_list(b).items
		for i in 0 ..< min(len(x), len(y)) do if c := compare(x[i], y[i]); c != 0 do return c
		return len(x) < len(y) ? -1 : (len(x) > len(y) ? 1 : 0)
	case .Rec:
		x, y := as_rec(a), as_rec(b)
		for i in 0 ..< min(len(x.vals), len(y.vals)) {
			if c := strings.compare(x.shape.names[i], y.shape.names[i]); c != 0 do return c
			if c := compare(x.vals[i], y.vals[i]); c != 0 do return c
		}
		return len(x.vals) < len(y.vals) ? -1 : (len(x.vals) > len(y.vals) ? 1 : 0)
	case .Ctor:
		if user_compare_hook != nil {
			if r, ok := user_compare_hook(a, b); ok do return r
		}
		x, y := as_ctor(a), as_ctor(b)
		if x.ctor.tag != y.ctor.tag do return x.ctor.tag < y.ctor.tag ? -1 : 1
		for i in 0 ..< min(len(x.args), len(y.args)) do if c := compare(x.args[i], y.args[i]); c != 0 do return c
		return 0
	case .Clo, .Cont, .Ref, .Box, .Fiber, .Chan:
		return 0
	}
	return 0
}

// ---------------------------------------------------------------- maps (prelude `Map`)

is_map :: proc(v: Val) -> bool {
	if v.tag != .Ctor do return false
	n := as_ctor(v).ctor.name
	return n == "Map.MapNode" || n == "Map.MapEmpty"
}

map_entries :: proc(v: Val) -> [dynamic]Val {
	out := make([dynamic]Val, context.temp_allocator)
	walk :: proc(v: Val, out: ^[dynamic]Val) {
		c := as_ctor(v)
		if c.ctor.name != "Map.MapNode" do return
		walk(c.args[0], out)
		append(out, c.args[1], c.args[2])
		walk(c.args[3], out)
	}
	walk(v, &out)
	return out
}

compare_entries :: proc(x, y: [dynamic]Val) -> int {
	for i in 0 ..< min(len(x), len(y)) do if c := compare(x[i], y[i]); c != 0 do return c
	return len(x) < len(y) ? -1 : (len(x) > len(y) ? 1 : 0)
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

// Shapes are shared by all threads of a program: interning is locked (it is rare after
// compilation: records built with new field sets at run time).
shapes_lock: sync.Mutex

intern_shape :: proc(sh: ^Shapes, sorted_names: []string) -> ^Shape {
	sync.mutex_lock(&shapes_lock)
	defer sync.mutex_unlock(&shapes_lock)
	key := strings.join(sorted_names, ",", context.temp_allocator)
	if s, ok := sh.by_key[key]; ok do return s
	// on the heap, whatever the caller allocates with: a shape outlives the generation that
	// made it, as its records do (register 166)
	heap_alloc := runtime.heap_allocator()
	s := new(Shape, heap_alloc)
	s.names = make([]string, len(sorted_names), heap_alloc)
	for n, i in sorted_names do s.names[i] = strings.clone(n, heap_alloc)
	if sh.by_key == nil do sh.by_key = make(map[string]^Shape, 64, heap_alloc)
	sh.by_key[strings.clone(key, heap_alloc)] = s
	return s
}

// The isolate's record shapes, shared by every program (generation) it loads.
isolate_shapes :: proc() -> ^Shapes {
	if heap.shape_table == nil {
		heap.shape_table = new(Shapes, runtime.heap_allocator())
		heap.shape_table.by_key = make(map[string]^Shape, 64, runtime.heap_allocator())
	}
	return heap.shape_table
}

// Unused import guard for syntax in this file.
@(private)
_syntax_marker :: proc(_: ^syntax.Expr) {}

// A constructor's identity is `Type.Ctor`; values print the name source writes: `Some(1)`.
short_ctor_name :: proc(key: string) -> string {
	for i in 0 ..< len(key) do if key[i] == '.' do return key[i + 1:]
	return key
}

// ---------------------------------------------------------------- pretty (spec §20.5)

PRETTY_WIDTH :: 80

// `x.pretty()`: the debug form on one line when it fits in 80 columns, otherwise one element,
// field or entry per line, indented by two, with trailing commas.
write_pretty :: proc(b: ^strings.Builder, v: Val, indent: int) {
	one := strings.builder_make(context.temp_allocator)
	write_val(&one, v, false)
	flat := strings.to_string(one)
	if indent + len(flat) <= PRETTY_WIDTH || !pretty_breakable(v) {
		strings.write_string(b, flat)
		return
	}
	pad :: proc(b: ^strings.Builder, n: int) {for _ in 0 ..< n do strings.write_byte(b, ' ')}
	inner := indent + 2
	#partial switch v.tag {
	case .List:
		strings.write_string(b, "[\n")
		for item in as_list(v).items {
			pad(b, inner)
			write_pretty(b, item, inner)
			strings.write_string(b, ",\n")
		}
		pad(b, indent)
		strings.write_byte(b, ']')
	case .Rec:
		r := as_rec(v)
		tuple := is_tuple(r)
		strings.write_string(b, tuple ? "(\n" : "{\n")
		for name, i in r.shape.names {
			pad(b, inner)
			if !tuple do fmt.sbprintf(b, "%s: ", name)
			fv := r.vals[i]
			if tuple do fv, _ = rec_get(r, fmt.tprintf("_%d", i))
			write_pretty(b, fv, inner)
			strings.write_string(b, ",\n")
		}
		pad(b, indent)
		strings.write_byte(b, tuple ? ')' : '}')
	case .Ctor:
		if is_map(v) {
			es := map_entries(v)
			if len(es) == 0 {
				strings.write_string(b, "[:]")
				return
			}
			strings.write_string(b, "[\n")
			for i := 0; i < len(es); i += 2 {
				pad(b, inner)
				write_val(b, es[i], false)
				strings.write_string(b, ": ")
				write_pretty(b, es[i + 1], inner)
				strings.write_string(b, ",\n")
			}
			pad(b, indent)
			strings.write_byte(b, ']')
			return
		}
		c := as_ctor(v)
		strings.write_string(b, short_ctor_name(c.ctor.name))
		strings.write_string(b, "(\n")
		for a in c.args {
			pad(b, inner)
			write_pretty(b, a, inner)
			strings.write_string(b, ",\n")
		}
		pad(b, indent)
		strings.write_byte(b, ')')
	}
}

@(private)
pretty_breakable :: proc(v: Val) -> bool {
	#partial switch v.tag {
	case .List: return len(as_list(v).items) > 0
	case .Rec:  return len(as_rec(v).shape.names) > 0
	case .Ctor:
		if is_map(v) do return true
		if user_show_hook != nil {
			if _, ok := user_show_hook(v); ok do return false // a hand-written show decides
		}
		return len(as_ctor(v).args) > 0
	}
	return false
}
