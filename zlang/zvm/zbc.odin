package zvm

import "base:runtime"

import "../diag"
import "../syntax"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:os"
import "core:strconv"
import "core:strings"

// ZBC: the serialized program (spec §8.7) and its verifier.
//
// Layout: magic "ZBC1", then sections in a fixed order (sources, ctors, ops, builtins,
// records, protos, fns, vals, named handlers, handles), all little-endian with explicit
// lengths. Loading never trusts the file: every read is bounds-checked, and `verify` checks
// every instruction's operands before anything runs.
//
// Verification here is structural (registers, constants, jumps, ids and argument windows are
// in range; code cannot run off its end). The typed-register verification of §8.7, which
// would make untrusted ZBC memory-safe, is not implemented yet: load only ZBC you built.

ZBC_MAGIC :: "ZBCC" // (A = 10, B = 11, C = 12) 2: hand-written instances; 3: ability method table; 4: constructors keyed `Type.Ctor`; 5: `main`'s effects; 6: build grants; 7: the host boundary; 8: lambda sites; 9: constructor field types and type metadata (reloading an image migrates state like source); 10: top-level values computed at build time; 11: functions left out by tree shaking are a name and an arity; 12: call sites (where a suspended frame can be: the Upgrade reload policy works from images)

Source_File :: struct {
	path, text: string,
}

// ---------------------------------------------------------------- writer

@(private)
Writer :: struct {
	buf: [dynamic]u8,
}

@(private)
w_u32 :: proc(w: ^Writer, x: u32) {
	b := transmute([4]u8)x
	append(&w.buf, ..b[:])
}
@(private)
w_i64 :: proc(w: ^Writer, x: i64) {
	b := transmute([8]u8)x
	append(&w.buf, ..b[:])
}
@(private)
w_str :: proc(w: ^Writer, s: string) {
	w_u32(w, u32(len(s)))
	append(&w.buf, ..transmute([]u8)s)
}
@(private)
w_bool :: proc(w: ^Writer, b: bool) {append(&w.buf, b ? 1 : 0)}

@(private)
w_pattern :: proc(w: ^Writer, p: ^syntax.Pattern) {
	if p == nil {
		append(&w.buf, 0)
		return
	}
	switch v in p.v {
	case syntax.Wild_P:  append(&w.buf, 1)
	case syntax.Bind_P:  append(&w.buf, 2); w_str(w, v.name)
	case syntax.Int_P:   append(&w.buf, 3); w_i64(w, v.value)
	case syntax.Str_P:   append(&w.buf, 4); w_str(w, v.value)
	case syntax.Bool_P:  append(&w.buf, 5); w_bool(w, v.value)
	case syntax.Unit_P:  append(&w.buf, 6)
	case syntax.Ctor_P:
		append(&w.buf, 7)
		w_str(w, v.name)
		w_u32(w, u32(len(v.args)))
		for a in v.args do w_pattern(w, a)
	case syntax.Record_P:
		append(&w.buf, 8)
		w_u32(w, u32(len(v.fields)))
		for f in v.fields {
			w_str(w, f.name)
			w_pattern(w, f.pat)
		}
	case syntax.List_P:
		append(&w.buf, 9)
		w_u32(w, u32(len(v.elems)))
		for x in v.elems do w_pattern(w, x)
		w_pattern(w, v.rest)
	case syntax.Or_P:
		append(&w.buf, 10)
		w_u32(w, u32(len(v.alts)))
		for a in v.alts do w_pattern(w, a)
	}
}

@(private)
w_clause :: proc(w: ^Writer, cl: ^syntax.Clause) {
	w_str(w, cl.effect)
	w_str(w, cl.op)
	w_u32(w, u32(len(cl.params)))
	for p in cl.params do w_str(w, p.name)
	w_u32(w, u32(len(cl.pats)))
	for pt in cl.pats do w_pattern(w, pt)
	w_u32(w, u32(len(cl.heads)))
	for h in cl.heads do w_str(w, h)
	w_str(w, cl.resume)
	w_bool(w, cl.abortive)
}

@(private)
w_val :: proc(w: ^Writer, v: Val) {
	append(&w.buf, u8(v.tag))
	#partial switch v.tag {
	case .Int:   w_i64(w, v.i)
	case .Float: w_i64(w, transmute(i64)v.f)
	case .Bool:  w_bool(w, v.b)
	case .Str:   w_str(w, as_str(v))
	}
}

@(private)
w_proto :: proc(w: ^Writer, p: ^Program, pr: ^Proto) {
	if is_stub(pr) {
		// a function tree shaking left out: it keeps its index, its name (the defect if it is
		// ever reached names it) and its arity; everything else is rebuilt on load
		append(&w.buf, 1)
		w_str(w, pr.name)
		w_u32(w, u32(pr.nparams))
		return
	}
	append(&w.buf, 0)
	w_str(w, pr.name)
	w_u32(w, u32(pr.nparams))
	w_u32(w, u32(pr.nregs))
	w_u32(w, u32(pr.file))
	w_bool(w, pr.captures_caps)
	w_i64(w, transmute(i64)pr.iface)
	w_i64(w, transmute(i64)pr.body_hash)
	w_str(w, pr.site)
	w_i64(w, transmute(i64)pr.layout)
	w_u32(w, u32(len(pr.code)))
	for ins, i in pr.code {
		append(&w.buf, u8(ins.op))
		w_u32(w, u32(ins.a))
		w_u32(w, ins.b)
		w_u32(w, ins.c)
		w_u32(w, pr.spans[i].lo)
		w_u32(w, pr.spans[i].hi)
	}
	w_u32(w, u32(len(pr.consts)))
	for k in pr.consts do w_val(w, k)
	w_u32(w, u32(len(pr.caps)))
	for c in pr.caps {
		w_bool(w, c.from_reg)
		w_i64(w, i64(c.idx))
		w_str(w, c.name)
	}
	w_u32(w, u32(len(pr.latent)))
	for l in pr.latent do w_str(w, l)
	// where a suspended frame of this code can be, for the Upgrade reload policy (register 151)
	w_u32(w, u32(len(pr.call_sites)))
	for cs in pr.call_sites {
		w_u32(w, u32(cs.pc))
		w_str(w, cs.key)
		w_u32(w, u32(cs.ordinal))
		append(&w.buf, u8(cs.op))
		w_u32(w, u32(cs.dest))
		w_u32(w, u32(cs.window))
		w_bool(w, cs.clean)
		w_u32(w, u32(len(cs.locals)))
		for l in cs.locals {
			w_str(w, l.name)
			w_u32(w, u32(l.reg))
			w_bool(w, l.boxed)
			w_str(w, l.ty)
		}
	}
}

serialize :: proc(p: ^Program, sources: []Source_File) -> []u8 {
	w: Writer
	append(&w.buf, ..transmute([]u8)string(ZBC_MAGIC))
	w_u32(&w, u32(len(sources)))
	for s in sources {
		w_str(&w, s.path)
		w_str(&w, s.text)
	}
	w_u32(&w, u32(len(p.ctors)))
	for c in p.ctors {
		w_str(&w, c.name)
		w_str(&w, c.type_name)
		w_u32(&w, u32(c.arity))
		w_u32(&w, u32(c.tag))
		w_strs(&w, c.fields)
	}
	w_u32(&w, u32(len(p.ops)))
	for o in p.ops {
		w_str(&w, o.effect)
		w_str(&w, o.op)
		w_u32(&w, u32(o.nargs))
	}
	w_u32(&w, u32(len(p.builtins)))
	for b in p.builtins do w_str(&w, b)
	w_u32(&w, u32(len(p.recs)))
	for r in p.recs {
		w_bool(&w, r.shape != nil)
		if r.shape != nil {
			w_u32(&w, u32(len(r.shape.names)))
			for n in r.shape.names do w_str(&w, n)
		}
		w_u32(&w, u32(len(r.perm)))
		for x in r.perm do w_u32(&w, u32(x))
		w_u32(&w, u32(len(r.names)))
		for n in r.names do w_str(&w, n)
	}
	w_u32(&w, u32(len(p.protos)))
	for pr in p.protos do w_proto(&w, p, pr)
	w_u32(&w, u32(len(p.fns)))
	for pr in p.fns do w_proto(&w, p, pr)
	w_u32(&w, u32(len(p.vals)))
	for pr in p.vals do w_proto(&w, p, pr)
	names := make([dynamic]string, context.temp_allocator)
	for k in p.named do append(&names, k)
	slice_sort_strings(names[:])
	w_u32(&w, u32(len(names)))
	for k in names {
		nh := p.named[k]
		w_str(&w, nh.name)
		w_str(&w, nh.effect)
		w_u32(&w, u32(nh.nparams))
		w_u32(&w, u32(len(nh.protos)))
		for pr in nh.protos do w_proto(&w, p, pr)
		w_bool(&w, nh.value != nil)
		if nh.value != nil do w_proto(&w, p, nh.value)
		w_u32(&w, u32(len(nh.clauses)))
		for cd in nh.clauses {
			w_str(&w, cd.op)
			append(&w.buf, u8(cd.kind))
			w_u32(&w, u32(cd.slot))
			w_clause(&w, cd.src)
		}
	}
	w_u32(&w, u32(len(p.handles)))
	for d in p.handles {
		w_i64(&w, i64(d.value_slot))
		w_u32(&w, u32(len(d.insts)))
		for id in d.insts {
			w_str(&w, id.effect)
			w_str(&w, id.named != nil ? id.named.name : "")
			w_u32(&w, u32(id.arg_slot))
			w_u32(&w, u32(len(id.clauses)))
			for cd in id.clauses {
				w_str(&w, cd.op)
				append(&w.buf, u8(cd.kind))
				w_u32(&w, u32(cd.slot))
				w_clause(&w, cd.src)
			}
		}
	}
	// ability methods (CallA's table; implementations are relinked from function names)
	w_u32(&w, u32(len(p.ability_methods)))
	for am in p.ability_methods {
		w_str(&w, am.name)
		w_u32(&w, u32(am.nargs))
	}
	// hand-written instances of variant types (§3.8), sorted for a deterministic image
	inst_names := make([dynamic]string, context.temp_allocator)
	for name in p.instances do append(&inst_names, name)
	slice_sort_strings(inst_names[:])
	w_u32(&w, u32(len(inst_names)))
	for name in inst_names {
		inst := p.instances[name]
		w_str(&w, name)
		w_i64(&w, i64(inst.show))
		w_i64(&w, i64(inst.compare))
		w_i64(&w, i64(inst.eq))
	}
	w_bool(&w, p.has_main)
	w_u32(&w, u32(len(p.main_effects)))
	for l in p.main_effects do w_str(&w, l)
	w_u32(&w, u32(len(p.grants)))
	for g in p.grants do w_str(&w, g)
	keys := make([dynamic]string, context.temp_allocator)
	for k in p.boundary do append(&keys, k)
	slice.sort(keys[:])
	w_u32(&w, u32(len(keys)))
	for k in keys {
		w_str(&w, k)
		ps := p.boundary[k]
		w_u32(&w, u32(len(ps)))
		for bp in ps {
			append(&w.buf, u8(bp.kind))
			w_str(&w, bp.name)
			w_str(&w, bp.text)
		}
	}
	// type metadata (§11.4): what a reload compares against live values
	tnames := make([dynamic]string, context.temp_allocator)
	for k in p.types do append(&tnames, k)
	slice.sort(tnames[:])
	w_u32(&w, u32(len(tnames)))
	for k in tnames {
		tm := p.types[k]
		w_str(&w, tm.name)
		w_bool(&w, tm.is_record)
		w_u32(&w, u32(len(tm.fields)))
		for f in tm.fields {
			w_str(&w, f.name)
			w_str(&w, f.type_s)
			w_str(&w, f.default_key)
			w_bool(&w, f.optional)
		}
		w_str(&w, tm.key)
		w_str(&w, tm.migrate_key)
		w_u32(&w, u32(len(tm.needs)))
		for f in tm.needs {
			w_str(&w, f.name)
			w_str(&w, f.type_s)
		}
		w_u32(&w, u32(len(tm.ctor_migs)))
		for m in tm.ctor_migs {
			w_str(&w, m.ctor)
			w_str(&w, m.key)
			w_strs(&w, m.params)
		}
	}
	// top-level values computed by `zl build` (register 152): a value graph, shared parts once
	ids := make([dynamic]int, context.temp_allocator)
	if p.val_state != nil do for st, id in p.val_state do if st == 2 && is_plain_data(p.val_cache[id]) do append(&ids, id)
	w_u32(&w, u32(len(ids)))
	seen := make(map[rawptr]int, 64, context.temp_allocator)
	for id in ids {
		w_u32(&w, u32(id))
		w_data(&w, p.val_cache[id], &seen)
	}
	return w.buf[:]
}

// A plain-data value: its tag, then its parts; an object already written is a back reference
// (`DATA_REF` and its index in writing order), so a shared list is stored once.
@(private)
DATA_REF :: 255

@(private)
w_data :: proc(w: ^Writer, v: Val, seen: ^map[rawptr]int) {
	#partial switch v.tag {
	case .List, .Rec, .Ctor:
		if i, ok := seen[v.p]; ok {
			append(&w.buf, DATA_REF)
			w_u32(w, u32(i))
			return
		}
		seen[v.p] = len(seen)
	}
	append(&w.buf, u8(v.tag))
	#partial switch v.tag {
	case .Int:   w_i64(w, v.i)
	case .Float: w_i64(w, transmute(i64)v.f)
	case .Bool:  w_bool(w, v.b)
	case .Str:   w_str(w, as_str(v))
	case .List:
		items := as_list(v).items
		w_u32(w, u32(len(items)))
		for x in items do w_data(w, x, seen)
	case .Rec:
		r := as_rec(v)
		w_strs(w, r.shape.names)
		for x in r.vals do w_data(w, x, seen)
	case .Ctor:
		c := as_ctor(v)
		w_str(w, c.ctor.name)
		w_u32(w, u32(len(c.args)))
		for x in c.args do w_data(w, x, seen)
	}
}

@(private)
r_data :: proc(r: ^Reader, p: ^Program, objs: ^[dynamic]Val, depth := 0) -> Val {
	if r.bad || depth > 10_000 {
		r.bad = true
		return UNIT
	}
	t := r_u8(r)
	if t == DATA_REF {
		i := int(r_u32(r))
		if i >= len(objs) {r.bad = true; return UNIT}
		return objs[i]
	}
	if t > u8(max(Tag)) {r.bad = true; return UNIT}
	#partial switch Tag(t) {
	case .Unit:  return UNIT
	case .Int:   return vint(r_i64(r))
	case .Float: return vfloat(transmute(f64)r_i64(r))
	case .Bool:  return vbool(r_bool(r))
	case .Str:   return vstr(r_text(r))
	case .List:
		n := r_count(r)
		l := gc_new(List_O, .List)
		slot := len(objs)
		append(objs, vptr(.List, l))
		items := gc_vals(n)
		for i in 0 ..< n do items[i] = r_data(r, p, objs, depth + 1)
		l.items = items
		l.block = raw_data(items)
		return objs[slot]
	case .Rec:
		names := r_strs(r)
		for i in 1 ..< len(names) do if names[i - 1] >= names[i] do r.bad = true // shapes are sorted
		rec := gc_new(Rec_O, .Rec)
		slot := len(objs)
		append(objs, vptr(.Rec, rec))
		rec.shape = intern_shape(p.shapes, names)
		rec.vals = gc_vals(len(names))
		for i in 0 ..< len(names) do rec.vals[i] = r_data(r, p, objs, depth + 1)
		return objs[slot]
	case .Ctor:
		name := r_str(r)
		n := r_count(r)
		id, ok := p.ctor_ids[name]
		if !ok || p.ctors[id].arity != n {r.bad = true; return UNIT}
		c := gc_new(Ctor_O, .Ctor)
		slot := len(objs)
		append(objs, vptr(.Ctor, c))
		c.ctor = p.ctors[id]
		if n > 0 do c.args = gc_vals(n)
		for i in 0 ..< n do c.args[i] = r_data(r, p, objs, depth + 1)
		return objs[slot]
	}
	r.bad = true
	return UNIT
}

@(private)
w_strs :: proc(w: ^Writer, xs: []string) {
	w_u32(w, u32(len(xs)))
	for x in xs do w_str(w, x)
}

@(private)
r_strs :: proc(r: ^Reader) -> []string {
	n := r_count(r)
	if n == 0 do return nil
	out := make([]string, n)
	for i in 0 ..< n do out[i] = r_str(r)
	return out
}

@(private)
slice_sort_strings :: proc(xs: []string) {
	for i in 1 ..< len(xs) {
		j := i
		for j > 0 && xs[j - 1] > xs[j] {
			xs[j - 1], xs[j] = xs[j], xs[j - 1]
			j -= 1
		}
	}
}

// ---------------------------------------------------------------- reader

@(private)
Reader :: struct {
	data: []u8,
	pos:  int,
	bad:  bool,
}

@(private)
r_need :: proc(r: ^Reader, n: int) -> bool {
	if r.bad || n < 0 || r.pos + n > len(r.data) {
		r.bad = true
		return false
	}
	return true
}
@(private)
r_u8 :: proc(r: ^Reader) -> u8 {
	if !r_need(r, 1) do return 0
	r.pos += 1
	return r.data[r.pos - 1]
}
@(private)
r_u32 :: proc(r: ^Reader) -> u32 {
	if !r_need(r, 4) do return 0
	x: [4]u8
	copy(x[:], r.data[r.pos:r.pos + 4])
	r.pos += 4
	return transmute(u32)x
}
@(private)
r_i64 :: proc(r: ^Reader) -> i64 {
	if !r_need(r, 8) do return 0
	x: [8]u8
	copy(x[:], r.data[r.pos:r.pos + 8])
	r.pos += 8
	return transmute(i64)x
}
@(private)
r_count :: proc(r: ^Reader) -> int {
	n := int(r_u32(r))
	if n > len(r.data) do r.bad = true // a count can never exceed the file size
	return r.bad ? 0 : n
}
@(private)
r_str :: proc(r: ^Reader) -> string {
	n := r_count(r)
	if !r_need(r, n) do return ""
	s := intern_name(string(r.data[r.pos:r.pos + n]))
	r.pos += n
	return s
}

// Text that belongs to this load only (source text, string constants): in the program's arena.
@(private)
r_text :: proc(r: ^Reader) -> string {
	n := r_count(r)
	if !r_need(r, n) do return ""
	s := strings.clone(string(r.data[r.pos:r.pos + n]))
	r.pos += n
	return s
}

// A name, stored once per isolate however many generations use it (register 166): traces and
// profiler frames keep names after their generation is reclaimed.
intern_name :: proc(s: string) -> string {
	if v, ok := heap.names[s]; ok do return v
	heap_alloc := runtime.heap_allocator()
	if heap.names == nil do heap.names = make(map[string]string, 2048, heap_alloc) // a program has a few thousand
	c := strings.clone(s, heap_alloc)
	heap.names[c] = c
	return c
}
@(private)
r_bool :: proc(r: ^Reader) -> bool {return r_u8(r) != 0}

@(private)
r_pattern :: proc(r: ^Reader, depth := 0) -> ^syntax.Pattern {
	if depth > 256 {
		r.bad = true
		return nil
	}
	tag := r_u8(r)
	switch tag {
	case 0: return nil
	case 1: return syntax.new_pat({}, syntax.Wild_P{})
	case 2: return syntax.new_pat({}, syntax.Bind_P{name = r_str(r)})
	case 3: return syntax.new_pat({}, syntax.Int_P{value = r_i64(r)})
	case 4: return syntax.new_pat({}, syntax.Str_P{value = r_str(r)})
	case 5: return syntax.new_pat({}, syntax.Bool_P{value = r_bool(r)})
	case 6: return syntax.new_pat({}, syntax.Unit_P{})
	case 7:
		c := syntax.Ctor_P{name = r_str(r)}
		n1 := r_count(r)
		for _ in 0 ..< n1 do append(&c.args, r_pattern(r, depth + 1))
		return syntax.new_pat({}, c)
	case 8:
		rp := syntax.Record_P{}
		n2 := r_count(r)
		for _ in 0 ..< n2 {
			name := r_str(r)
			append(&rp.fields, syntax.Field_Pat{name = name, pat = r_pattern(r, depth + 1)})
		}
		return syntax.new_pat({}, rp)
	case 9:
		lp := syntax.List_P{}
		n3 := r_count(r)
		for _ in 0 ..< n3 do append(&lp.elems, r_pattern(r, depth + 1))
		lp.rest = r_pattern(r, depth + 1)
		return syntax.new_pat({}, lp)
	case 10:
		op := syntax.Or_P{}
		n4 := r_count(r)
		if n4 < 2 do break
		for _ in 0 ..< n4 {
			a := r_pattern(r, depth + 1)
			if a == nil do break
			append(&op.alts, a)
		}
		if len(op.alts) != n4 do break
		return syntax.new_pat({}, op)
	}
	r.bad = true
	return nil
}

@(private)
r_clause :: proc(r: ^Reader) -> ^syntax.Clause {
	cl := new(syntax.Clause)
	cl.effect = r_str(r)
	cl.op = r_str(r)
	n4 := r_count(r)
	for _ in 0 ..< n4 do append(&cl.params, syntax.Param{name = r_str(r)})
	n5 := r_count(r)
	for _ in 0 ..< n5 do append(&cl.pats, r_pattern(r))
	n6 := r_count(r)
	for _ in 0 ..< n6 do append(&cl.heads, r_str(r))
	cl.resume = r_str(r)
	cl.abortive = r_bool(r)
	return cl
}

@(private)
r_val :: proc(r: ^Reader) -> Val {
	tag := Tag(r_u8(r))
	#partial switch tag {
	case .Unit:  return UNIT
	case .Int:   return vint(r_i64(r))
	case .Float: return vfloat(transmute(f64)r_i64(r))
	case .Bool:  return vbool(r_bool(r))
	case .Str:   return vstr(r_str(r))
	}
	r.bad = true
	return UNIT
}

@(private)
r_proto :: proc(r: ^Reader, p: ^Program) -> ^Proto {
	pr := new(Proto)
	pr.prog = p
	kind := r_u8(r)
	if kind > 1 do r.bad = true
	if kind == 1 {
		pr.name = r_str(r)
		pr.nparams = int(r_u32(r))
		if pr.nparams > 255 do r.bad = true
		pr.nregs = pr.nparams + 1
		// most of an image's functions are stubs (unreached prelude code): they share one
		// code and span array, which nothing appends to or frees (is_shared_stub)
		pr.code = shared_dynamic(STUB_CODE[:])
		pr.spans = shared_dynamic(STUB_SPANS[:])
		return pr
	}
	pr.name = r_str(r)
	pr.nparams = int(r_u32(r))
	pr.nregs = int(r_u32(r))
	pr.file = int(r_u32(r))
	pr.captures_caps = r_bool(r)
	pr.iface = transmute(u64)r_i64(r)
	pr.body_hash = transmute(u64)r_i64(r)
	pr.site = r_str(r)
	pr.layout = transmute(u64)r_i64(r)
	n := r_count(r)
	// a count is bounded by the bytes left (r_count), so sizing up front is safe
	pr.code = make([dynamic]Instr, 0, n)
	pr.spans = make([dynamic]diag.Span, 0, n)
	for _ in 0 ..< n {
		op := r_u8(r)
		if op > u8(max(Op)) do r.bad = true
		ins := Instr{op = Op(op), a = u16(r_u32(r)), b = r_u32(r), c = r_u32(r)}
		append(&pr.code, ins)
		append(&pr.spans, diag.Span{r_u32(r), r_u32(r)})
	}
	n7 := r_count(r)
	pr.consts = make([dynamic]Val, 0, n7)
	for _ in 0 ..< n7 do append(&pr.consts, r_val(r))
	n8 := r_count(r)
	pr.caps = make([dynamic]Cap_Src, 0, n8)
	for _ in 0 ..< n8 {
		from_reg := r_bool(r)
		idx := int(r_i64(r))
		append(&pr.caps, Cap_Src{from_reg = from_reg, idx = idx, name = r_str(r)})
	}
	latent := make([dynamic]string)
	n9 := r_count(r)
	for _ in 0 ..< n9 do append(&latent, r_str(r))
	pr.latent = latent[:]
	n10 := r_count(r)
	pr.call_sites = make([dynamic]Call_Site, 0, n10)
	for _ in 0 ..< n10 {
		cs := Call_Site{pc = int(r_u32(r)), key = r_str(r), ordinal = int(r_u32(r))}
		op := r_u8(r)
		if op > u8(max(Op)) do r.bad = true
		cs.op = Op(op)
		cs.dest = int(r_u32(r))
		cs.window = int(r_u32(r))
		cs.clean = r_bool(r)
		nl := r_count(r)
		locals := make([]Site_Local, nl)
		for &l in locals do l = Site_Local{name = r_str(r), reg = int(r_u32(r)), boxed = r_bool(r), ty = r_str(r)}
		cs.locals = locals
		append(&pr.call_sites, cs)
	}
	return pr
}

// Reads a ZBC image. Returns nil and a message if it is malformed or fails verification.
deserialize :: proc(data: []u8) -> (p: ^Program, sources: []Source_File, msg: string) {
	data := data
	if len(data) > 2 && data[0] == '#' && data[1] == '!' {
		// `#!/usr/bin/env zl`: an image that runs directly
		nl := 0
		for nl < len(data) && data[nl] != '\n' do nl += 1
		data = data[min(nl + 1, len(data)):]
	}
	if len(data) < 4 || string(data[:4]) != ZBC_MAGIC do return nil, nil, "not a ZBC file (bad magic)"
	heap.perm_mode = true
	defer heap.perm_mode = false
	r := Reader{data = data, pos = 4}
	// the program's own memory is one arena, freed when its generation is reclaimed
	// (register 166); the Program record stays on the heap, as reclamation marks it
	heap_alloc := runtime.heap_allocator()
	p = new(Program, heap_alloc)
	p.shapes = isolate_shapes()
	arena := new(runtime.Arena, heap_alloc)
	if runtime.arena_init(arena, 64 * 1024, heap_alloc) == nil {
		p.arena = arena
	} else {
		free(arena, heap_alloc)
	}
	// at this procedure's scope, unconditionally: a `context` change ends with its block
	context.allocator = p.arena != nil ? runtime.arena_allocator(p.arena) : context.allocator
	ok_load := false
	loading := p // `p` is already nil when a failed load's defers run
	defer if !ok_load {
		release_program_memory(loading)
		free(loading, heap_alloc)
	}
	saved_perms := heap.perms
	heap.perms = nil
	defer {
		if p != nil do p.perm_objects = heap.perms
		heap.perms = saved_perms
	}
	diag.phase("image: start")
	srcs := make([dynamic]Source_File)
	n10 := r_count(&r)
	for _ in 0 ..< n10 {
		path := r_str(&r)
		append(&srcs, Source_File{path = path, text = r_text(&r)})
	}
	diag.phase("image: sources")
	n11 := r_count(&r)
	for _ in 0 ..< n11 {
		read := Ctor_Info{name = r_str(&r), type_name = r_str(&r), arity = int(r_u32(&r)), tag = int(r_u32(&r))}
		read.fields = r_strs(&r)
		if len(read.fields) != read.arity do r.bad = true
		info := intern_ctor(read)
		p.ctor_ids[info.name] = len(p.ctors)
		append(&p.ctors, info)
	}
	n12 := r_count(&r)
	for _ in 0 ..< n12 {
		o := Op_Desc{effect = r_str(&r), op = r_str(&r)}
		o.nargs = int(r_u32(&r))
		p.op_ids[fmt.aprintf("%s.%s", o.effect, o.op)] = len(p.ops)
		append(&p.ops, o)
	}
	n13 := r_count(&r)
	for _ in 0 ..< n13 {
		b := r_str(&r)
		p.builtin_ids[b] = len(p.builtins)
		append(&p.builtins, b)
		code, known := builtin_of(b)
		if !known do r.bad = true // a builtin this runtime doesn't have
		append(&p.builtin_code, code)
	}
	n14 := r_count(&r)
	for _ in 0 ..< n14 {
		d: Rec_Desc
		if r_bool(&r) {
			names := make([dynamic]string, context.temp_allocator)
			n15 := r_count(&r)
			for _ in 0 ..< n15 do append(&names, r_str(&r))
			d.shape = intern_shape(p.shapes, names[:])
		}
		perm := make([dynamic]int)
		n16 := r_count(&r)
		for _ in 0 ..< n16 do append(&perm, int(r_u32(&r)))
		d.perm = perm[:]
		nm := make([dynamic]string)
		n17 := r_count(&r)
		for _ in 0 ..< n17 do append(&nm, r_str(&r))
		d.names = nm[:]
		append(&p.recs, d)
	}
	diag.phase("image: tables")
	n18 := r_count(&r)
	for _ in 0 ..< n18 {
		pr := r_proto(&r, p)
		append(&p.protos, pr)
		if pr.site != "" do p.lambda_sites[pr.site] = pr
	}
	diag.phase("image: lambdas")
	n19 := r_count(&r)
	for _ in 0 ..< n19 {
		pr := r_proto(&r, p)
		p.fn_ids[pr.name] = len(p.fns)
		append(&p.fns, pr)
	}
	diag.phase("image: functions")
	n20 := r_count(&r)
	for _ in 0 ..< n20 {
		pr := r_proto(&r, p)
		p.val_ids[pr.name] = len(p.vals)
		append(&p.vals, pr)
	}
	diag.phase("image: values")
	n21 := r_count(&r)
	for _ in 0 ..< n21 {
		nh := new(Named_Handler)
		nh.name = r_str(&r)
		nh.effect = r_str(&r)
		nh.nparams = int(r_u32(&r))
		n22 := r_count(&r)
		for _ in 0 ..< n22 do append(&nh.protos, r_proto(&r, p))
		if r_bool(&r) do nh.value = r_proto(&r, p)
		n23 := r_count(&r)
		for _ in 0 ..< n23 {
			cd := Clause_Desc{op = r_str(&r), kind = Clause_Kind(r_u8(&r))}
			cd.slot = int(r_u32(&r))
			cd.src = r_clause(&r)
			append(&nh.clauses, cd)
		}
		p.named[nh.name] = nh
	}
	n24 := r_count(&r)
	for _ in 0 ..< n24 {
		d := new(Handle_Desc)
		d.value_slot = int(r_i64(&r))
		n25 := r_count(&r)
		for _ in 0 ..< n25 {
			id := Inst_Desc{effect = r_str(&r)}
			named := r_str(&r)
			if named != "" {
				nh, ok := p.named[named]
				if !ok do r.bad = true
				id.named = nh
			}
			id.arg_slot = int(r_u32(&r))
			n26 := r_count(&r)
			for _ in 0 ..< n26 {
				cd := Clause_Desc{op = r_str(&r), kind = Clause_Kind(r_u8(&r))}
				if u8(cd.kind) > u8(Clause_Kind.Value) do r.bad = true
				cd.slot = int(r_u32(&r))
				cd.src = r_clause(&r)
				append(&id.clauses, cd)
			}
			append(&d.insts, id)
		}
		append(&p.handles, d)
	}
	n_ab := r_count(&r)
	for _ in 0 ..< n_ab {
		am := Ability_Method{name = r_str(&r), nargs = int(r_u32(&r))}
		if am.nargs < 1 || am.nargs > 255 do r.bad = true
		p.ability_ids[am.name] = len(p.ability_methods)
		append(&p.ability_methods, am)
	}
	link_ability_impls(p)
	n_inst := r_count(&r)
	for _ in 0 ..< n_inst {
		name := r_str(&r)
		inst := Instance_Fns{show = int(r_i64(&r)), compare = int(r_i64(&r)), eq = int(r_i64(&r))}
		want := [3]int{1, 2, 2} // show(self), compare(a, b), eq(a, b)
		for id, k in ([3]int{inst.show, inst.compare, inst.eq}) {
			if id < -1 || id >= len(p.fns) || (id >= 0 && p.fns[id].nparams != want[k]) do r.bad = true
		}
		p.instances[name] = inst
	}
	for c in p.ctors do if strings.contains(c.name, "@prelude") do p.has_shadowed = true
	p.has_main = r_bool(&r)
	n_eff := r_count(&r)
	for _ in 0 ..< n_eff do append(&p.main_effects, r_str(&r))
	n_gr := r_count(&r)
	for _ in 0 ..< n_gr do append(&p.grants, r_str(&r))
	n_b := r_count(&r)
	for _ in 0 ..< n_b {
		k := r_str(&r)
		n := r_count(&r)
		ps := make([]Boundary_Param, n)
		for i in 0 ..< n {
			kind := r_u8(&r)
			if kind > u8(max(Boundary_Kind)) do r.bad = true
			ps[i] = Boundary_Param{kind = Boundary_Kind(min(kind, u8(max(Boundary_Kind)))), name = r_str(&r), text = r_str(&r)}
		}
		p.boundary[k] = ps
	}
	n_t := r_count(&r)
	for _ in 0 ..< n_t {
		if r.bad do break
		tm := Type_Meta{name = r_str(&r), is_record = r_bool(&r)}
		nf := r_count(&r)
		fields := make([]Field_Meta, nf)
		for i in 0 ..< nf do fields[i] = Field_Meta{name = r_str(&r), type_s = r_str(&r), default_key = r_str(&r), optional = r_bool(&r)}
		tm.fields = fields
		tm.key = r_str(&r)
		tm.migrate_key = r_str(&r)
		nn := r_count(&r)
		needs := make([]Field_Meta, nn)
		for i in 0 ..< nn do needs[i] = Field_Meta{name = r_str(&r), type_s = r_str(&r)}
		tm.needs = needs
		nm := r_count(&r)
		migs := make([]Ctor_Mig, nm)
		for i in 0 ..< nm do migs[i] = Ctor_Mig{ctor = r_str(&r), key = r_str(&r), params = r_strs(&r)}
		tm.ctor_migs = migs
		p.types[tm.name] = tm
	}
	Preset :: struct {
		id: int,
		v:  Val,
	}
	presets := make([dynamic]Preset, context.temp_allocator)
	n_pre := r_count(&r)
	objs := make([dynamic]Val, context.temp_allocator)
	for _ in 0 ..< n_pre {
		if r.bad do break
		id := int(r_u32(&r))
		v := r_data(&r, p, &objs)
		if id >= len(p.vals) do r.bad = true
		append(&presets, Preset{id, v})
	}
	diag.phase("image: handlers, metadata")
	// messages outlive the arena a failed load frees
	if r.bad do return nil, nil, fmt.aprintf("malformed ZBC (truncated or corrupt at byte %d)", r.pos, allocator = heap_alloc)
	if r.pos != len(data) do return nil, nil, "malformed ZBC (trailing bytes)"
	p.val_cache = make([]Val, len(p.vals))
	p.val_state = make([]u8, len(p.vals))
	for pre in presets {
		p.val_cache[pre.id] = pre.v
		p.val_state[pre.id] = 2
	}
	scramble_for_tests(p)
	diag.phase("image: presets")
	if err := verify(p); err != "" do return nil, nil, strings.clone(err, heap_alloc)
	diag.phase("image: verify")
	ok_load = true
	return p, srcs[:], ""
}

// ---------------------------------------------------------------- verifier

// One linear pass over every instruction of every function.
verify :: proc(p: ^Program) -> string {
	for am in p.ability_methods {
		for _, id in am.impls do if p.fns[id].nparams != am.nargs do return fmt.tprintf("ability method `%s`: an implementation has the wrong arity", am.name)
	}
	all := make([dynamic]^Proto, context.temp_allocator)
	// blocks (made by `Closure`) run with a closure; top-level code doesn't
	lambdas := make(map[^Proto]bool, len(p.protos), context.temp_allocator)
	for pr in p.protos do lambdas[pr] = true
	for _, nh in p.named {
		// a named handler's clauses run as closures over its arguments (named_closure)
		for pr in nh.protos do lambdas[pr] = true
		if nh.value != nil do lambdas[nh.value] = true
	}
	for pr in p.protos do append(&all, pr)
	// top-level code runs without a closure, so it can capture nothing
	for pr in p.fns do if len(pr.caps) > 0 do return fmt.tprintf("function `%s`: a top-level function has captures", pr.name)
	for pr in p.vals do if len(pr.caps) > 0 do return fmt.tprintf("value `%s`: a top-level value has captures", pr.name)
	for pr in p.fns do append(&all, pr)
	for pr in p.vals do append(&all, pr)
	for _, nh in p.named {
		if nh.nparams < 0 do return fmt.tprintf("named handler `%s`: bad parameter count", nh.name)
		for pr in nh.protos do append(&all, pr)
		if nh.value != nil do append(&all, nh.value)
		for cd in nh.clauses {
			if cd.slot < 0 || cd.slot >= len(nh.protos) do return fmt.tprintf("named handler `%s`: clause slot out of range", nh.name)
			if cd.src == nil do return fmt.tprintf("named handler `%s`: missing clause", nh.name)
		}
		for pr in nh.protos do for c in pr.caps do if !c.from_reg || c.idx < 0 || c.idx >= nh.nparams do return fmt.tprintf("named handler `%s`: capture out of range", nh.name)
	}
	for pr in all {
		if err := verify_proto(p, pr, pr in lambdas); err != "" do return fmt.tprintf("verification failed in `%s`: %s", pr.name, err)
	}
	return ""
}

@(private)
verify_proto :: proc(p: ^Program, pr: ^Proto, is_block: bool) -> string {
	n := len(pr.code)
	if n == 0 do return "empty code"
	if pr.nparams > pr.nregs || pr.nregs > 65535 do return "bad register count"
	if len(pr.spans) != n do return "span table length"
	R :: proc(pr: ^Proto, r: u32) -> bool {return int(r) < pr.nregs}
	W :: proc(pr: ^Proto, base: u32, count: int) -> bool {return count >= 0 && int(base) + count <= pr.nregs}
	for c in pr.caps {
		if c.from_reg && c.idx < 0 do return "bad capture index"
		if !c.from_reg && c.idx < -1 do return "bad capture index"
	}
	// an upgrade (register 151) writes the registers a call site names into a new frame
	for cs in pr.call_sites {
		if cs.pc <= 0 || cs.pc >= n do return "call site outside the code"
		if cs.dest < 0 || cs.dest >= pr.nregs || cs.window < 0 || cs.window > pr.nregs do return "call site registers out of range"
		for l in cs.locals do if l.reg < 0 || l.reg >= pr.nregs do return "call site local out of range"
	}
	switch pr.code[n - 1].op {
	case .Ret, .Jmp, .TailCall, .Hole, .MatchFail:
	case .AddIK, .SubIK, .LtIK, .LeIK, .GtIK, .GeIK, .EqIK, .NeIK, .CallA:
		return "code can run past its end"
	case .Nop, .Move, .LoadK, .LoadInt, .LoadUnit, .LoadBool, .LoadGFn, .LoadGVal, .LoadBuiltin, .LoadCtorFn, .LoadSelf, .LoadCap, .LoadCapBox, .StoreCapBox, .Box, .LoadBox, .StoreBox, .Closure, .AddI, .SubI, .MulI, .DivI, .ModI, .AddW, .SubW, .MulW, .NegI, .BAnd, .BOr, .BXor, .BNot, .Shl, .Shr, .Ushr, .AddF, .SubF, .MulF, .DivF, .ModF, .NegF, .Eq, .Ne, .LtI, .LeI, .LtF, .LeF, .LtS, .LeS, .LtV, .LeV, .ConcatS, .ConcatL, .Not, .JmpF, .JmpT, .NewList, .Index, .NewRec, .UpdRec, .GetField, .NewCtor, .TestCtor, .GetArg, .TestLen, .TestLenGe, .ListGet, .ListRest, .Interp, .Call, .CallV, .CallB, .TailCallV, .Perform, .Handle:
		return "code can run past its end"
	}
	for ins, pc in pr.code {
		a := u32(ins.a)
		switch ins.op {
		case .Nop:
		case .CallA:
			if int(ins.b) >= len(p.ability_methods) || !R(pr, a) || !W(pr, ins.c, p.ability_methods[ins.b].nargs) do return fmt.tprintf("pc %d: ability call", pc)
		case .Move, .Not, .NegI, .NegF, .BNot, .LoadBox, .StoreBox, .AddIK, .SubIK, .LtIK, .LeIK, .GtIK, .GeIK, .EqIK, .NeIK:
			if !R(pr, a) || !R(pr, ins.b) do return fmt.tprintf("pc %d: register out of range", pc)
		case .LoadK:
			if !R(pr, a) || int(ins.b) >= len(pr.consts) do return fmt.tprintf("pc %d: constant out of range", pc)
		case .LoadInt, .LoadUnit, .LoadBool, .LoadSelf, .Box:
			if !R(pr, a) do return fmt.tprintf("pc %d: register out of range", pc)
		case .LoadGFn:
			if !R(pr, a) || int(ins.b) >= len(p.fns) do return fmt.tprintf("pc %d: function id out of range", pc)
		case .LoadGVal:
			if !R(pr, a) || int(ins.b) >= len(p.vals) do return fmt.tprintf("pc %d: value id out of range", pc)
		case .LoadBuiltin:
			if !R(pr, a) || int(ins.b) >= len(p.builtins) do return fmt.tprintf("pc %d: builtin id out of range", pc)
		case .LoadCtorFn:
			if !R(pr, a) || int(ins.b) >= len(p.ctors) do return fmt.tprintf("pc %d: constructor id out of range", pc)
		case .LoadCap, .LoadCapBox:
			if !R(pr, a) || int(ins.b) >= len(pr.caps) do return fmt.tprintf("pc %d: capture out of range", pc)
		case .StoreCapBox:
			if int(a) >= len(pr.caps) || !R(pr, ins.b) do return fmt.tprintf("pc %d: capture out of range", pc)
		case .Closure:
			if !R(pr, a) || int(ins.b) >= len(p.protos) do return fmt.tprintf("pc %d: prototype out of range", pc)
			// what the new closure captures comes from this frame: its registers, or (for a block
			// made inside a block) its own closure's captures and itself
			for cs in p.protos[ins.b].caps {
				if cs.from_reg {
					if cs.idx < 0 || cs.idx >= pr.nregs do return fmt.tprintf("pc %d: a capture reads register %d of %d", pc, cs.idx, pr.nregs)
				} else {
					if !is_block do return fmt.tprintf("pc %d: a capture of a capture outside a block", pc)
					if cs.idx >= len(pr.caps) do return fmt.tprintf("pc %d: a capture reads capture %d of %d", pc, cs.idx, len(pr.caps))
				}
			}
		case .AddI, .SubI, .MulI, .DivI, .ModI, .AddW, .SubW, .MulW, .BAnd, .BOr, .BXor, .Shl, .Shr, .Ushr, .AddF, .SubF, .MulF, .DivF, .ModF, .Eq, .Ne, .LtI, .LeI, .LtF, .LeF, .LtS, .LeS, .LtV, .LeV, .ConcatS, .ConcatL, .Index:
			if !R(pr, a) || !R(pr, ins.b) || !R(pr, ins.c) do return fmt.tprintf("pc %d: register out of range", pc)
		case .Jmp:
			if int(ins.b) >= n do return fmt.tprintf("pc %d: jump out of range", pc)
		case .JmpF, .JmpT:
			if !R(pr, a) || int(ins.b) >= n do return fmt.tprintf("pc %d: jump out of range", pc)
		case .NewList, .Interp:
			if !R(pr, a) || !W(pr, ins.b, int(ins.c)) do return fmt.tprintf("pc %d: window out of range", pc)
		case .NewRec:
			if int(ins.c) >= len(p.recs) || p.recs[ins.c].shape == nil do return fmt.tprintf("pc %d: record descriptor", pc)
			d := p.recs[ins.c]
			if !R(pr, a) || !W(pr, ins.b, len(d.perm)) || len(d.perm) != len(d.shape.names) do return fmt.tprintf("pc %d: record window", pc)
			for x in d.perm do if x < 0 || x >= len(d.perm) do return fmt.tprintf("pc %d: record permutation", pc)
		case .UpdRec:
			if int(ins.c) >= len(p.recs) do return fmt.tprintf("pc %d: record descriptor", pc)
			if !R(pr, a) || !W(pr, ins.b, len(p.recs[ins.c].names) + 1) do return fmt.tprintf("pc %d: record window", pc)
		case .GetField:
			if !R(pr, a) || !R(pr, ins.b) || int(ins.c) >= len(pr.consts) || pr.consts[ins.c].tag != .Str do return fmt.tprintf("pc %d: field name", pc)
		case .NewCtor:
			if int(ins.b) >= len(p.ctors) || !R(pr, a) || !W(pr, ins.c, p.ctors[ins.b].arity) do return fmt.tprintf("pc %d: constructor", pc)
		case .TestCtor:
			if !R(pr, a) || int(ins.b) >= len(p.ctors) || int(ins.c) >= n do return fmt.tprintf("pc %d: constructor test", pc)
		case .GetArg, .ListGet, .ListRest:
			if !R(pr, a) || !R(pr, ins.b) do return fmt.tprintf("pc %d: register out of range", pc)
		case .TestLen, .TestLenGe:
			if !R(pr, a) || int(ins.c) >= n do return fmt.tprintf("pc %d: length test", pc)
		case .Call, .TailCall:
			if int(ins.b) >= len(p.fns) do return fmt.tprintf("pc %d: function id out of range", pc)
			if (ins.op == .Call && !R(pr, a)) || !W(pr, ins.c, p.fns[ins.b].nparams) do return fmt.tprintf("pc %d: argument window", pc)
		case .CallV, .TailCallV:
			if !R(pr, a) || !W(pr, ins.b, int(ins.c) + 1) do return fmt.tprintf("pc %d: argument window", pc)
		case .CallB:
			if int(ins.b) >= len(p.builtins) || !R(pr, a) || !W(pr, ins.c, builtin_arity(p.builtins[ins.b])) do return fmt.tprintf("pc %d: builtin call", pc)
		case .Ret, .MatchFail:
			if !R(pr, a) do return fmt.tprintf("pc %d: register out of range", pc)
		case .Perform:
			if int(ins.b) >= len(p.ops) || !R(pr, a) || !W(pr, ins.c, p.ops[ins.b].nargs) do return fmt.tprintf("pc %d: operation", pc)
		case .Handle:
			if int(ins.b) >= len(p.handles) || !R(pr, a) do return fmt.tprintf("pc %d: handle descriptor", pc)
			d := p.handles[ins.b]
			top := 1
			for id in d.insts {
				for cd in id.clauses do top = max(top, cd.slot + 1)
				if id.named != nil do top = max(top, id.arg_slot + id.named.nparams)
			}
			if d.value_slot >= 0 do top = max(top, d.value_slot + 1)
			if !W(pr, ins.c, top) do return fmt.tprintf("pc %d: handle window", pc)
		case .Hole:
			// a hole names its text in a constant; a function tree shaking removed has none
			if len(pr.consts) == 0 do break
			if int(ins.b) >= len(pr.consts) || pr.consts[ins.b].tag != .Str do return fmt.tprintf("pc %d: hole name", pc)
		}
	}
	return ""
}

@(private)
_mem_marker :: proc() {_ = mem.Allocator{}}

// `ZVM_SCRAMBLE=<seed>` (tests/zbc_fuzz.py only): replaces about one opcode in twenty with a
// random one before verification, keeping the operands. What the structural verifier still
// accepts is a program that uses values as the wrong kind, which must end in a defect (Z0951)
// or a normal exit, never a crash (register 149).
@(private)
scramble_for_tests :: proc(p: ^Program) {
	seed_s := os.get_env("ZVM_SCRAMBLE", context.temp_allocator)
	if seed_s == "" do return
	seed, _ := strconv.parse_u64(seed_s)
	state := seed * 6364136223846793005 + 1442695040888963407
	next :: proc(s: ^u64) -> u64 {
		s^ = s^ * 6364136223846793005 + 1442695040888963407
		return s^ >> 33
	}
	all := make([dynamic]^Proto, context.temp_allocator)
	// blocks (made by `Closure`) run with a closure; top-level code doesn't
	lambdas := make(map[^Proto]bool, len(p.protos), context.temp_allocator)
	for pr in p.protos do lambdas[pr] = true
	for _, nh in p.named {
		// a named handler's clauses run as closures over its arguments (named_closure)
		for pr in nh.protos do lambdas[pr] = true
		if nh.value != nil do lambdas[nh.value] = true
	}
	for pr in p.protos do append(&all, pr)
	for pr in p.fns do append(&all, pr)
	// most swaps stay within a class of the same operand shape, so they pass the structural
	// verifier and exercise the run-time checks; the rest are any opcode
	classes := [][]Op{
		{.AddI, .SubI, .MulI, .DivI, .ModI, .AddF, .SubF, .MulF, .DivF, .ModF, .Eq, .Ne, .LtI, .LeI, .LtF, .LeF, .LtS, .LeS, .LtV, .LeV, .ConcatS, .ConcatL, .Index},
		{.Move, .Not, .NegI, .NegF, .BNot, .LoadBox},
		{.GetArg, .ListGet, .ListRest},
		{.TestLen, .TestLenGe},
		{.CallV, .TailCallV},
	}
	for pr in all {
		if is_shared_stub(pr) do continue // one array for every stub: never rewritten
		if pr.file == 0 do continue // the program's own code: the prelude stays as built
		for &ins in pr.code {
			if next(&state) % 12 != 0 do continue
			swapped := false
			if next(&state) % 10 < 8 {
				for cl in classes {
					if !slice.contains(cl, ins.op) do continue
					ins.op = cl[next(&state) % u64(len(cl))]
					swapped = true
					break
				}
			}
			if !swapped && next(&state) % 4 == 0 do ins.op = Op(next(&state) % u64(len(Op)))
		}
	}
}

// The shape `stub_proto` (shake.odin) leaves.
@(private)
is_stub :: proc(pr: ^Proto) -> bool {
	return len(pr.code) == 2 && pr.code[0].op == .Hole && len(pr.consts) == 0 && len(pr.caps) == 0
}

@(private)
STUB_CODE := [2]Instr{{op = .Hole}, {op = .Ret}}
@(private)
STUB_SPANS: [2]diag.Span

// A dynamic array over static storage, with no allocator: an append or a delete is refused
// (and reclaim_program skips it).
@(private)
shared_dynamic :: proc(items: []$T) -> [dynamic]T {
	raw := runtime.Raw_Dynamic_Array{data = raw_data(items), len = len(items), cap = len(items), allocator = runtime.nil_allocator()}
	return transmute([dynamic]T)raw
}

is_shared_stub :: proc(pr: ^Proto) -> bool {
	return raw_data(pr.code) == raw_data(STUB_CODE[:])
}

// A constructor description, one per isolate for each identity (name, type, tag and field
// types, register 166): values made by old code point to it after their generation goes, and
// an unchanged constructor is the same description in every generation.
@(private)
intern_ctor :: proc(read: Ctor_Info) -> ^Ctor_Info {
	key := ctor_key(read)
	if info, ok := heap.ctor_infos[key]; ok do return info
	heap_alloc := runtime.heap_allocator()
	if heap.ctor_infos == nil do heap.ctor_infos = make(map[string]^Ctor_Info, 256, heap_alloc)
	info := new(Ctor_Info, heap_alloc)
	info^ = read
	info.fields = make([]string, len(read.fields), heap_alloc)
	copy(info.fields, read.fields) // names: interned already
	heap.ctor_infos[strings.clone(key, heap_alloc)] = info
	return info
}

// The interning key of a constructor description (temporary): its whole identity, tag included.
ctor_key :: proc(info: Ctor_Info) -> string {
	// built by hand: formatting was most of loading an image's constructor table
	n := len(info.name) + len(info.type_name) + 2 + 2 * 21
	for f in info.fields do n += len(f) + 1
	b := strings.builder_make(0, n, context.temp_allocator)
	strings.write_string(&b, info.name)
	strings.write_byte(&b, '|')
	strings.write_string(&b, info.type_name)
	strings.write_byte(&b, '|')
	strings.write_int(&b, info.arity)
	strings.write_byte(&b, '|')
	strings.write_int(&b, info.tag)
	for f in info.fields {
		strings.write_byte(&b, '|')
		strings.write_string(&b, f)
	}
	return strings.to_string(b)
}
