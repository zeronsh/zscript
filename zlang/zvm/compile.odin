package zvm

import "../check"
import "../diag"
import "../syntax"
import "core:fmt"
import "core:slice"
import "core:strings"

// Compiles checked modules to bytecode. Requires a program with no type errors.

Slot :: struct {
	name:  string,
	reg:   int,
	boxed: bool,
	ty:    string, // its type, for upgrading suspended frames (register 151); "" if unknown
}

FnC :: struct {
	p:         ^Program,
	chk:       ^check.Checker,
	proto:     ^Proto,
	parent:    ^FnC,
	locals:    [dynamic]Slot,
	cap_index: map[string]int,
	cap_boxed: map[string]bool,
	next:      int,
	boxed:     ^map[string]bool,
	or_regs:   map[string]int, // inside an or-pattern: the registers its binders share
	self_name: string,
	file:      int,
	pseudo:    bool, // stands for a named handler's parameters; children analyse their own boxes
	loops:     [dynamic]Loop_Ctx,
	sites:     map[^syntax.Expr]string, // a top-level function's lambdas' site IDs (spec §11.2)
	dead:      [dynamic]int, // registers dead for now (a loop's test and result): see record_call_site
	nloops:    int,          // specialized loops compiled so far: names their state for Upgrade
}

Loop_Ctx :: struct {
	breaks:    [dynamic]int,
	continues: [dynamic]int,
}

Var_Kind :: enum u8 {
	None,
	Local,
	Cap,
	Self,
}

Var_Ref :: struct {
	kind:  Var_Kind,
	idx:   int,
	boxed: bool,
}

// ---------------------------------------------------------------- program setup

BUILTINS := []string {
	"show", "compare", "panic", "assert", "list_len", "list_get", "list_set", "list_push", "list_slice",
	"str_len", "str_slice", "str_split", "str_join", "str_contains", "str_chars", "str_trim",
	"str_to_upper", "str_to_lower", "to_float", "to_int", "sqrt", "floor", "ref_new", "ref_get", "ref_set",
	"str_index_of", "str_replace", "str_starts_with", "str_ends_with", "str_to_int", "str_to_float",
	"cleanup_push", "str_codes", "str_from_codes", "parallel_map", "resource_close", "format_value", "float_op", "float_op2", "int_op", "int_op2", "int_to_string", "int_parse", "json_decode_as", "args_parse", "regex_validate", "regex_find_all", "regex_replace", "regex_split", "pretty_value", "json_parse", "json_encode", "json_quote", "json_num", "digest", "hmac_digest", "ct_equal", "url_encode", "url_decode", "url_parse", "csv_parse", "bytes_len", "bytes_get", "bytes_slice", "bytes_index", "repl_cell", "bytes_of_list", "bytes_to_list", "utf8_valid", "bytes_hex", "bytes_unhex", "base64_enc", "base64_dec", "bytes_read_int", "int_to_bytes", "bytes_read_f64", "f64_to_bytes",
	"list_sort", "list_sort_by_keys", "str_words", "regex_matches", "tz_offset", "hpack_huff_decode", "hpack_huff_encode", "cont_finalize", "ref_swap", "cont_escaped", "map_get", "map_set", "path_windows", "list_empty_cap", // appended: an image's builtin ids stay as they were
}

// A builtin's id. A name the table lacks is a compiler bug: a map miss would silently be id 0
// (`show`), so it fails loudly instead.
@(private)
builtin_id :: proc(p: ^Program, name: string) -> int {
	id, ok := p.builtin_ids[name]
	if !ok do panic(fmt.tprintf("zvm: `%s` is not in BUILTINS", name))
	return id
}

// A constructor's field types, written with fresh variable names (`a`, `b`, …) so that two
// generations' constructors compare as text: `["Float", "Int"]` for `Circle(Float, Int)`.
ctor_fields :: proc(chk: ^check.Checker, ci: check.Ctor_Info) -> []string {
	if ci.arity == 0 do return nil
	fnode := check.node(&chk.s, ci.scheme)
	if fnode.kind != .Fun do return nil
	n: check.Namer
	out := make([]string, len(fnode.args))
	for a, i in fnode.args do out[i] = strings.clone(check.type_string(&chk.s, a, &n))
	return out
}

compile_program :: proc(chk: ^check.Checker, modules: []^syntax.Module, file_prefix: map[int]string, prev: ^Program = nil) -> ^Program {
	heap.perm_mode = true // constants live forever
	defer heap.perm_mode = false
	p := new(Program)
	p.shapes = isolate_shapes()
	// this program's constants are listed apart, for reclamation (gc.odin)
	saved_perms := heap.perms
	heap.perms = nil
	defer {
		p.perm_objects = heap.perms
		heap.perms = saved_perms
	}
	p.types = type_metas(chk)
	p.has_shadowed = len(chk.prelude_types) > 0
	for b, i in BUILTINS {
		append(&p.builtins, b)
		p.builtin_ids[b] = i
		append(&p.builtin_code, Builtin(i))
	}
	names := make([dynamic]string, context.temp_allocator)
	for name in chk.ctors do append(&names, name)
	slice.sort(names[:])
	for name in names {
		ci := chk.ctors[name]
		// identity across generations is decided when a reload publishes (`relink_ctors`)
		info := new(Ctor_Info)
		info^ = Ctor_Info{name = name, type_name = ci.type_name, arity = ci.arity, tag = ci.tag, fields = ctor_fields(chk, ci)}
		p.ctor_ids[name] = len(p.ctors)
		append(&p.ctors, info)
	}
	// the typed boundary of every top-level fn (zl_call)
	for key, g in chk.globals {
		if g.kind != .Fn || g.file == 0 do continue // the program's own functions (file 0 is the prelude)
		fnode := check.node(&chk.s, g.ty)
		if fnode.kind != .Fun do continue
		params := make([]Boundary_Param, len(fnode.args))
		for a, i in fnode.args {
			an := check.node(&chk.s, a)
			bp := Boundary_Param{text = check.type_string(&chk.s, a)}
			#partial switch an.kind {
			case .Con:
				bp.kind = .Con
				bp.name = check.display_type_name(an.name)
			case .Record:
				labels := check.row_labels(&chk.s, an.a)
				slice.sort(labels[:])
				bp.kind = .Record
				bp.name = strings.join(labels[:], ",")
			}
			params[i] = bp
		}
		p.boundary[strings.clone(key)] = params
	}
	// assign ids to every top-level fn and value first (calls may be forward)
	Pending :: struct {
		key:  string,
		decl: ^syntax.Fn_Decl,
		val:  ^syntax.Let_S,
		file: int,
	}
	todo: [dynamic]Pending
	for m in modules {
		for item in m.items {
			#partial switch it in item {
			case ^syntax.Fn_Decl:
				key := it.owner != "" ? fmt.aprintf("%s.%s", it.owner, it.name) : fmt.aprintf("%s%s", file_prefix[m.file], it.name)
				pr := new(Proto)
				pr.name = key
				pr.file = m.file
				p.fn_ids[key] = len(p.fns)
				append(&p.fns, pr)
				append(&todo, Pending{key = key, decl = it, file = m.file})
			case ^syntax.Let_S:
				if _, isimp := check.import_path(it); isimp do continue
				key := strings.contains(it.name, ".") ? it.name : fmt.aprintf("%s%s", file_prefix[m.file], it.name) // `Float.pi` is keyed by its type
				pr := new(Proto)
				pr.name = key
				pr.file = m.file
				p.val_ids[key] = len(p.vals)
				append(&p.vals, pr)
				append(&todo, Pending{key = key, val = it, file = m.file})
			case ^syntax.Handler_Decl:
				nh := new(Named_Handler)
				nh.name = it.name
				p.named[it.name] = nh
			}
		}
	}
	for m in modules {
		for item in m.items {
			if hd, ok := item.(^syntax.Handler_Decl); ok do compile_named_handler(p, chk, hd, m.file)
		}
	}
	// abilities: every method may be called through CallA (implementations linked below)
	// in name order: ids must not depend on map iteration, or two builds of one program differ
	am_names := make([dynamic]string, context.temp_allocator)
	for name, _ in chk.ability_methods do append(&am_names, name)
	slice.sort(am_names[:])
	for name in am_names {
		if _, ok := p.ability_ids[name]; ok do continue
		p.ability_ids[strings.clone(name)] = len(p.ability_methods)
		ab := chk.abilities[chk.ability_methods[name]]
		nargs := 0
		for sig in ab.decl.sigs do if sig.name == name do nargs = len(sig.params)
		append(&p.ability_methods, Ability_Method{name = strings.clone(name), nargs = nargs})
	}
	// hand-written instances of variant types: `print`, `==`, `<` and `compare` use them
	for name, tm in p.types {
		if tm.is_record do continue
		inst := Instance_Fns{show = -1, compare = -1, eq = -1}
		if id, ok := p.fn_ids[fmt.tprintf("%s.show", name)]; ok do inst.show = id
		if id, ok := p.fn_ids[fmt.tprintf("%s.compare", name)]; ok do inst.compare = id
		if id, ok := p.fn_ids[fmt.tprintf("%s.eq", name)]; ok do inst.eq = id
		if inst.show >= 0 || inst.compare >= 0 || inst.eq >= 0 do p.instances[name] = inst
	}
	for t in todo {
		if t.key in chk.skipped {
			// prelude code the program can't reach was not inferred (register 161): a stub
			// keeps its index, as tree shaking leaves one
			pr := t.decl != nil ? p.fns[p.fn_ids[t.key]] : p.vals[p.val_ids[t.key]]
			if t.decl != nil do pr.nparams = len(t.decl.params)
			stub_proto(p, pr)
			continue
		}
		if t.decl != nil {
			pr := p.fns[p.fn_ids[t.key]]
			compile_fn_body(p, chk, pr, nil, t.decl.params[:], t.decl.body, t.file, "")
			sig := check.type_string(&chk.s, chk.globals[t.key].ty)
			modes := chk.modes[t.key]
			h: u64 = 14695981039346656037
			for b in transmute([]u8)sig do h = (h ~ u64(b)) * 1099511628211
			for m in modes do h = (h ~ (m ? 1 : 2)) * 1099511628211
			pr.iface = h
			pr.body_hash = code_hash(pr)
		} else {
			pr := p.vals[p.val_ids[t.key]]
			compile_fn_body(p, chk, pr, nil, nil, t.val.value, t.file, "")
		}
	}
	p.val_cache = make([]Val, len(p.vals))
	p.val_state = make([]u8, len(p.vals))
	link_ability_impls(p)
	return p
}

// Hash of a function's code and constants, including nested lambdas it creates.
// A content hash of a function's code. Operands that index program-wide tables (functions,
// constructors, records, operations, handlers) hash what they *name*, not their index, so
// adding an unrelated declaration never makes a body look changed.
code_hash :: proc(pr: ^Proto) -> u64 {
	h: u64 = 14695981039346656037
	mix :: #force_inline proc(h: u64, x: u64) -> u64 {return (h ~ x) * 1099511628211}
	mix_s :: proc(h: u64, s: string) -> u64 {
		h := h
		for b in transmute([]u8)s do h = (h ~ u64(b)) * 1099511628211
		return (h ~ 0xff) * 1099511628211
	}
	p := pr.prog
	for ins in pr.code {
		h = mix(h, u64(ins.op))
		h = mix(h, u64(ins.a))
		b, c := u64(ins.b), u64(ins.c)
		#partial switch ins.op {
		case .Call, .TailCall, .LoadGFn:
			h = mix_s(h, p.fns[ins.b].name); b = 0
		case .LoadGVal:
			h = mix_s(h, p.vals[ins.b].name); b = 0
		case .NewCtor, .TestCtor, .LoadCtorFn:
			h = mix_s(h, p.ctors[ins.b].name); b = 0
		case .CallB, .LoadBuiltin:
			h = mix_s(h, p.builtins[ins.b]); b = 0
		case .Perform:
			h = mix_s(h, p.ops[ins.b].effect); h = mix_s(h, p.ops[ins.b].op); b = 0
		case .NewRec, .UpdRec:
			for n in p.recs[ins.c].names do h = mix_s(h, n)
			c = 0
		case .Handle:
			for &id in p.handles[ins.b].insts do h = mix_s(h, id.effect)
			b = 0
		case .Closure:
			h = mix(h, code_hash(p.protos[ins.b])); b = 0
		case .CallA:
			h = mix_s(h, p.ability_methods[ins.b].name); b = 0 // by name: the table's order varies
		}
		h = mix(h, b)
		h = mix(h, c)
	}
	for k in pr.consts {
		h = mix(h, u64(k.tag))
		if k.tag == .Str {
			for b in transmute([]u8)as_str(k) do h = mix(h, u64(b))
		} else {
			h = mix(h, u64(k.i))
		}
	}
	return h
}

// Compiles an expression (a test body) as a zero-argument function.
compile_entry :: proc(p: ^Program, chk: ^check.Checker, body: ^syntax.Expr, file: int, name: string) -> ^Proto {
	heap.perm_mode = true
	defer heap.perm_mode = false
	pr := new(Proto)
	pr.name = name
	pr.file = file
	compile_fn_body(p, chk, pr, nil, nil, body, file, "")
	return pr
}

@(private)
compile_named_handler :: proc(p: ^Program, chk: ^check.Checker, hd: ^syntax.Handler_Decl, file: int) {
	nh := p.named[hd.name]
	nh.effect = hd.effect.v.(syntax.Named_T).name
	// the instance window: the parameters, then the locals of the initialization (§4.3)
	nh.nparams = len(hd.params) + len(hd.init_names)
	if file == 0 && hd.name in chk.skipped do return // unreachable, not inferred: never installed
	// a pseudo parent whose registers are that window
	parent := new(FnC)
	parent^ = FnC{p = p, chk = chk, proto = new(Proto), file = file, pseudo = true}
	boxed := make(map[string]bool)
	parent.boxed = &boxed
	for prm in hd.params {
		append(&parent.locals, Slot{name = prm.name, reg = parent.next})
		parent.next += 1
	}
	for name in hd.init_names {
		append(&parent.locals, Slot{name = name, reg = parent.next})
		parent.next += 1
	}
	for cl in hd.clauses {
		pr := compile_clause_proto(p, chk, parent, cl, file)
		if cl.op == "value" {
			nh.value = pr
			continue
		}
		append(&nh.clauses, Clause_Desc{op = cl.op, kind = clause_kind(cl), slot = len(nh.protos), src = cl})
		append(&nh.protos, pr)
	}
}

clause_kind :: proc(cl: ^syntax.Clause) -> Clause_Kind {
	if cl.resume != "" do return .Control
	if cl.abortive do return .Abort
	return .Tail
}

@(private)
compile_clause_proto :: proc(p: ^Program, chk: ^check.Checker, parent: ^FnC, cl: ^syntax.Clause, file: int) -> ^Proto {
	pr := new(Proto)
	pr.name = fmt.aprintf("%s.%s", cl.effect, cl.op)
	pr.file = file
	pr.captures_caps = true
	params := make([dynamic]syntax.Param, context.temp_allocator)
	for prm in cl.params do append(&params, prm)
	if cl.resume != "" do append(&params, syntax.Param{name = cl.resume, span = cl.span})
	compile_fn_body(p, chk, pr, parent, params[:], cl.body, file, "", cl.pats[:])
	return pr
}

// ---------------------------------------------------------------- loop specialization (§8.5)

// Loop specialization (§8.5): the predicate lives in the checker (check.is_inlinable_loop),
// which also proves `#inline_blocks`.
@(private)
is_inlinable_loop :: proc(v: ^syntax.Call_E) -> bool {
	return check.is_inlinable_loop(v)
}

// Marks every inlinable loop call in a body (including inside nested functions).
@(private)
mark_loops :: proc(e: ^syntax.Expr) {
	if e == nil do return
	switch &v in e.v {
	case syntax.Ident_E, syntax.Int_E, syntax.Float_E, syntax.Str_E, syntax.Bool_E, syntax.Unit_E, syntax.Hole_E:
	case syntax.Interp_E:
		for x in v.parts do mark_loops(x)
	case syntax.List_E:
		for x in v.elems do mark_loops(x)
	case syntax.Record_E:
		mark_loops(v.spread)
		for f in v.fields do mark_loops(f.value)
	case syntax.Field_E:
		mark_loops(v.object)
	case syntax.Index_E:
		mark_loops(v.object)
		mark_loops(v.index)
	case syntax.Call_E:
		v.inline_loop = is_inlinable_loop(&v)
		mark_loops(v.callee)
		for a in v.args do mark_loops(a)
	case syntax.Lambda_E:
		mark_loops(v.body)
	case syntax.Binary_E:
		mark_loops(v.lhs)
		mark_loops(v.rhs)
	case syntax.Unary_E:
		mark_loops(v.operand)
	case syntax.If_E:
		mark_loops(v.cond)
		mark_loops(v.then_b)
		mark_loops(v.else_b)
	case syntax.Match_E:
		mark_loops(v.scrutinee)
		for a in v.arms {
			mark_loops(a.guard)
			mark_loops(a.body)
		}
	case syntax.Block_E:
		for st in v.stmts {
			switch s in st {
			case ^syntax.Expr:    mark_loops(s)
			case ^syntax.Let_S:   mark_loops(s.value)
			case ^syntax.Fn_Decl: mark_loops(s.body)
			}
		}
	case syntax.Handle_E:
		mark_loops(v.body)
		for item in v.items {
			if cl, ok := item.(^syntax.Clause); ok do mark_loops(cl.body)
			if ref, isr := item.(syntax.Handler_Ref); isr do for a in ref.args do mark_loops(a)
		}
	}
}

// The blocks an inlined loop runs in the enclosing function (not as closures).
@(private)
inlined_blocks :: proc(v: ^syntax.Call_E) -> (body: ^syntax.Lambda_E, cond: ^syntax.Lambda_E) {
	body = &v.args[len(v.args) - 1].v.(syntax.Lambda_E)
	if v.target == "while" do cond = &v.args[0].v.(syntax.Lambda_E)
	return
}

// ---------------------------------------------------------------- boxing analysis

@(private)
Box_Info :: struct {
	captured: map[string]bool,
	assigned: map[string]bool,
}

@(private)
box_walk :: proc(e: ^syntax.Expr, inside: ^[dynamic]map[string]bool, bi: ^Box_Info) {
	if e == nil do return
	if call, isc := &e.v.(syntax.Call_E); isc && call.inline_loop {
		box_walk_loop(e, call, inside, bi)
		return
	}
	if e == nil do return
	note_ref :: proc(name: string, inside: ^[dynamic]map[string]bool, bi: ^Box_Info) {
		// referenced in a nested function without being declared there → captured
		if len(inside) > 1 && !(name in inside[len(inside) - 1]) do bi.captured[name] = true
	}
	nested :: proc(params: []syntax.Param, body: ^syntax.Expr, inside: ^[dynamic]map[string]bool, bi: ^Box_Info, extra: []string = nil) {
		names := make(map[string]bool, 8, context.temp_allocator)
		for prm in params do names[prm.name] = true
		for x in extra do names[x] = true
		declared_in(body, &names)
		append(inside, names)
		box_walk(body, inside, bi)
		pop(inside)
	}
	switch v in e.v {
	case syntax.Ident_E:
		if v.res == .Local do note_ref(v.name, inside, bi)
	case syntax.Int_E, syntax.Float_E, syntax.Str_E, syntax.Bool_E, syntax.Unit_E, syntax.Hole_E:
	case syntax.Interp_E:
		for x in v.parts do box_walk(x, inside, bi)
	case syntax.List_E:
		for x in v.elems do box_walk(x, inside, bi)
	case syntax.Record_E:
		box_walk(v.spread, inside, bi)
		for f in v.fields do box_walk(f.value, inside, bi)
	case syntax.Field_E:
		box_walk(v.object, inside, bi)
	case syntax.Index_E:
		box_walk(v.object, inside, bi)
		box_walk(v.index, inside, bi)
	case syntax.Call_E:
		if id, ok := v.callee.v.(syntax.Ident_E); ok && v.kind == .Resume do note_ref(id.name, inside, bi)
		box_walk(v.callee, inside, bi)
		for a in v.args do box_walk(a, inside, bi)
	case syntax.Lambda_E:
		nested(v.params[:], v.body, inside, bi)
	case syntax.Binary_E:
		box_walk(v.lhs, inside, bi)
		box_walk(v.rhs, inside, bi)
	case syntax.Unary_E:
		box_walk(v.operand, inside, bi)
	case syntax.If_E:
		box_walk(v.cond, inside, bi)
		box_walk(v.then_b, inside, bi)
		box_walk(v.else_b, inside, bi)
	case syntax.Match_E:
		box_walk(v.scrutinee, inside, bi)
		for a in v.arms {
			box_walk(a.guard, inside, bi)
			box_walk(a.body, inside, bi)
		}
	case syntax.Block_E:
		for st in v.stmts {
			switch s in st {
			case ^syntax.Expr:
				box_walk(s, inside, bi)
			case ^syntax.Let_S:
				if s.kind == .Assign {
					bi.assigned[s.name] = true
					note_ref(s.name, inside, bi)
				}
				box_walk(s.value, inside, bi)
			case ^syntax.Fn_Decl:
				nested(s.params[:], s.body, inside, bi, {s.name})
			}
		}
	case syntax.Handle_E:
		nested(nil, v.body, inside, bi)
		for item in v.items {
			switch it in item {
			case syntax.Handler_Ref:
				for a in it.args do box_walk(a, inside, bi)
			case syntax.Handler_Val:
				box_walk(it.value, inside, bi)
			case ^syntax.Clause:
				extra := make([dynamic]string, context.temp_allocator)
				if it.resume != "" do append(&extra, it.resume)
				for pt in it.pats do pat_binders(pt, &extra)
				nested(it.params[:], it.body, inside, bi, extra[:])
			}
		}
	}
}

@(private)
pat_binders :: proc(p: ^syntax.Pattern, out: ^[dynamic]string) {
	if p == nil do return
	#partial switch v in p.v {
	case syntax.Bind_P:
		append(out, v.name)
	case syntax.Ctor_P:
		for a in v.args do pat_binders(a, out)
	case syntax.Record_P:
		for f in v.fields do pat_binders(f.pat, out)
	case syntax.List_P:
		for x in v.elems do pat_binders(x, out)
		pat_binders(v.rest, out)
	case syntax.Or_P:
		pat_binders(v.alts[0], out) // every alternative binds the same names
	}
}

@(private)
box_walk_loop :: proc(e: ^syntax.Expr, v: ^syntax.Call_E, inside: ^[dynamic]map[string]bool, bi: ^Box_Info) {
	body, cond := inlined_blocks(v)
	for a, i in v.args {
		if i == len(v.args) - 1 || (cond != nil && i == 0) do continue
		box_walk(a, inside, bi)
	}
	// the blocks run in this function: their names join the current scope
	top := &inside[len(inside) - 1]
	for prm in body.params do top[prm.name] = true
	declared_in(body.body, top)
	box_walk(body.body, inside, bi)
	if cond != nil {
		declared_in(cond.body, top)
		box_walk(cond.body, inside, bi)
	}
}

// Names declared directly in a function body (not inside nested functions).
@(private)
declared_in :: proc(e: ^syntax.Expr, out: ^map[string]bool) {
	if e == nil do return
	#partial switch v in e.v {
	case syntax.Block_E:
		for st in v.stmts {
			switch s in st {
			case ^syntax.Expr:
				declared_in(s, out)
			case ^syntax.Let_S:
				if s.kind == .Declare do out[s.name] = true
				declared_in(s.value, out)
			case ^syntax.Fn_Decl:
				out[s.name] = true
			}
		}
	case syntax.If_E:
		declared_in(v.cond, out)
		declared_in(v.then_b, out)
		declared_in(v.else_b, out)
	case syntax.Match_E:
		declared_in(v.scrutinee, out)
		for a in v.arms {
			b := make([dynamic]string, context.temp_allocator)
			pat_binders(a.pat, &b)
			for n in b do out[n] = true
			declared_in(a.guard, out)
			declared_in(a.body, out)
		}
	case syntax.Call_E:
		declared_in(v.callee, out)
		if v.inline_loop {
			body, cond := inlined_blocks(&e.v.(syntax.Call_E))
			for prm in body.params do out[prm.name] = true
			declared_in(body.body, out)
			if cond != nil do declared_in(cond.body, out)
		}
		for a in v.args do declared_in(a, out)
	case syntax.Binary_E:
		declared_in(v.lhs, out)
		declared_in(v.rhs, out)
	case syntax.Unary_E:
		declared_in(v.operand, out)
	case syntax.List_E:
		for x in v.elems do declared_in(x, out)
	case syntax.Record_E:
		declared_in(v.spread, out)
		for f in v.fields do declared_in(f.value, out)
	case syntax.Field_E:
		declared_in(v.object, out)
	case syntax.Index_E:
		declared_in(v.object, out)
		declared_in(v.index, out)
	case syntax.Interp_E:
		for x in v.parts do declared_in(x, out)
	case syntax.Handle_E:
		for item in v.items {
			if ref, ok := item.(syntax.Handler_Ref); ok do for a in ref.args do declared_in(a, out)
		}
	}
}

// ---------------------------------------------------------------- function bodies

@(private)
compile_fn_body :: proc(p: ^Program, chk: ^check.Checker, pr: ^Proto, parent: ^FnC, params: []syntax.Param, body: ^syntax.Expr, file: int, self_name: string, pats: []^syntax.Pattern = nil) {
	f := new(FnC)
	f^ = FnC{p = p, chk = chk, proto = pr, parent = parent, file = file, self_name = self_name}
	pr.prog = p
	if parent == nil && file != 0 do f.sites = syntax.lambda_sites(body, pr.name)
	if parent != nil && !parent.pseudo {
		f.boxed = parent.boxed
	} else {
		mark_loops(body)
		bm := new(map[string]bool)
		bi := Box_Info{}
		inside := make([dynamic]map[string]bool, context.temp_allocator)
		top := make(map[string]bool, 8, context.temp_allocator)
		for prm in params do top[prm.name] = true
		declared_in(body, &top)
		append(&inside, top)
		box_walk(body, &inside, &bi)
		for n in bi.captured do if bi.assigned[n] do bm[n] = true
		f.boxed = bm
	}
	pr.nparams = len(params)
	for prm in params {
		reg := f.next
		f.next += 1
		boxed := f.boxed[prm.name]
		append(&f.locals, Slot{name = prm.name, reg = reg, boxed = boxed, ty = local_ty(f, prm.ty)})
	}
	pr.nregs = f.next
	for prm, i in params {
		if f.boxed[prm.name] do emit(f, .Box, i, 0, 0, prm.span)
	}
	// refutable clause parameters destructure here (the VM matched them before entry)
	for pt, i in pats {
		if pt == nil do continue
		if _, isb := pt.v.(syntax.Bind_P); isb do continue
		fails := make([dynamic]int, context.temp_allocator)
		compile_pattern(f, pt, i, &fails)
		if len(fails) > 0 {
			skip := emit(f, .Jmp, 0, 0, 0, pt.span)
			for j in fails do patch(f, j)
			emit(f, .MatchFail, i, 0, 0, pt.span)
			patch(f, skip)
		}
	}
	dest := alloc(f)
	compile_expr(f, body, dest, true)
}

@(private)
alloc :: proc(f: ^FnC) -> int {
	r := f.next
	f.next += 1
	if f.next > f.proto.nregs do f.proto.nregs = f.next
	return r
}

@(private)
alloc_n :: proc(f: ^FnC, n: int) -> int {
	r := f.next
	f.next += n
	if f.next > f.proto.nregs do f.proto.nregs = f.next
	return r
}

@(private)
emit :: proc(f: ^FnC, op: Op, a: int, b: int, c: int, span: diag.Span) -> int {
	append(&f.proto.code, Instr{op = op, a = u16(a), b = u32(b), c = u32(c)})
	append(&f.proto.spans, span)
	#partial switch op {
	case .Call, .CallV, .CallB, .CallA, .Perform, .Handle:
		if f.file != 0 do record_call_site(f, op, a, b, c)
	}
	return len(f.proto.code) - 1
}

// A local's type as text, so two generations' locals compare (register 151).
@(private)
local_ty :: proc(f: ^FnC, t: check.Type_Id) -> string {
	if t == 0 || f.file == 0 do return ""
	n: check.Namer
	return strings.clone(check.type_string(&f.chk.s, t, &n))
}

// Where a frame of this code can be suspended (a call it is waiting on): the site's stable
// identity, the named locals live there, and whether anything else in the frame is live, so a
// suspended frame can be moved into new code at the same site (spec §11.5, register 151).
@(private)
record_call_site :: proc(f: ^FnC, op: Op, a, b, c: int) {
	key: string
	window, upto := c, c
	#partial switch op {
	case .Call:    key = b < len(f.p.fns) ? f.p.fns[b].name : fmt.tprintf("fn%d", b)
	case .CallV:   key, window, upto = "callv", b + 1, b
	case .CallB:   key = f.p.builtins[b]
	case .CallA:   key = f.p.ability_methods[b].name
	case .Perform: key = fmt.tprintf("%s.%s", f.p.ops[b].effect, f.p.ops[b].op)
	case .Handle:  key = "handle"
	}
	n := 0
	for s in f.proto.call_sites do if s.key == key do n += 1
	site := Call_Site{pc = len(f.proto.code), key = strings.clone(key), ordinal = n, window = window, op = op, dest = a}
	locals := make([]Site_Local, len(f.locals))
	is_local := make(map[int]bool, len(f.locals), context.temp_allocator)
	for l, i in f.locals {
		locals[i] = Site_Local{name = l.name, reg = l.reg, boxed = l.boxed, ty = l.ty}
		is_local[l.reg] = true
	}
	for r in f.dead do is_local[r] = true // dead: nothing to carry, nothing lost
	site.locals = locals
	// a register below the call window that no local names holds a temporary the frame still
	// needs (`a + f(x)`); the call's own result register is dead until the call returns
	site.clean = true
	for r in 0 ..< upto do if !is_local[r] && r != a do site.clean = false
	append(&f.proto.call_sites, site)
}

// Patches the jump at `at` to the current end of code.
@(private)
patch :: proc(f: ^FnC, at: int) {
	target := u32(len(f.proto.code))
	ins := &f.proto.code[at]
	#partial switch ins.op {
	case .Jmp, .JmpF, .JmpT:
		ins.b = target
	case .TestCtor, .TestLen, .TestLenGe:
		ins.c = target
	}
}

@(private)
konst :: proc(f: ^FnC, v: Val) -> int {
	append(&f.proto.consts, v)
	return len(f.proto.consts) - 1
}

@(private)
str_const :: proc(f: ^FnC, s: string) -> int {
	for c, i in f.proto.consts {
		if c.tag == .Str && as_str(c) == s do return i
	}
	return konst(f, vstr(s))
}

// ---------------------------------------------------------------- variables

@(private)
resolve_var :: proc(f: ^FnC, name: string) -> Var_Ref {
	for i := len(f.locals) - 1; i >= 0; i -= 1 {
		if f.locals[i].name == name do return Var_Ref{.Local, f.locals[i].reg, f.locals[i].boxed}
	}
	if name == f.self_name && name != "" do return Var_Ref{kind = .Self}
	if idx, ok := f.cap_index[name]; ok do return Var_Ref{.Cap, idx, f.cap_boxed[name]}
	if f.parent == nil do return {}
	pv := resolve_var(f.parent, name)
	src: Cap_Src
	switch pv.kind {
	case .None:
		return {}
	case .Local:
		src = Cap_Src{from_reg = true, idx = pv.idx, name = name}
	case .Cap:
		src = Cap_Src{from_reg = false, idx = pv.idx, name = name}
	case .Self:
		src = Cap_Src{from_reg = false, idx = -1, name = name} // the parent closure itself
	}
	idx := len(f.proto.caps)
	append(&f.proto.caps, src)
	f.cap_index[name] = idx
	f.cap_boxed[name] = pv.boxed
	return Var_Ref{.Cap, idx, pv.boxed}
}

@(private)
load_var :: proc(f: ^FnC, name: string, dest: int, span: diag.Span) {
	v := resolve_var(f, name)
	switch v.kind {
	case .Local:
		if v.boxed do emit(f, .LoadBox, dest, v.idx, 0, span)
		else if v.idx != dest do emit(f, .Move, dest, v.idx, 0, span)
	case .Cap:
		emit(f, v.boxed ? .LoadCapBox : .LoadCap, dest, v.idx, 0, span)
	case .Self:
		emit(f, .LoadSelf, dest, 0, 0, span)
	case .None:
		emit(f, .LoadUnit, dest, 0, 0, span)
	}
}

// ---------------------------------------------------------------- expressions

@(private)
type_name_of :: proc(f: ^FnC, ty: check.Type_Id) -> string {
	if ty == 0 do return ""
	n := check.node(&f.chk.s, ty)
	if n.kind == .Con do return n.name
	return ""
}

@(private)
ret_or_move :: proc(f: ^FnC, dest: int, tail: bool, span: diag.Span) {
	if tail do emit(f, .Ret, dest, 0, 0, span)
}

compile_expr :: proc(f: ^FnC, e: ^syntax.Expr, dest: int, tail: bool) {
	// the result register is dead until this expression writes it (record_call_site)
	if f.file != 0 && dest >= 0 {
		append(&f.dead, dest)
		dmark := len(f.dead) - 1
		defer resize(&f.dead, dmark)
		compile_expr_inner(f, e, dest, tail)
		return
	}
	compile_expr_inner(f, e, dest, tail)
}

@(private)
compile_expr_inner :: proc(f: ^FnC, e: ^syntax.Expr, dest: int, tail: bool) {
	switch &v in e.v {
	case syntax.Int_E:
		if v.value >= i64(min(i32)) && v.value <= i64(max(i32)) {
			emit(f, .LoadInt, dest, int(u32(i32(v.value))), 0, e.span)
		} else {
			emit(f, .LoadK, dest, konst(f, vint(v.value)), 0, e.span)
		}
	case syntax.Float_E:
		emit(f, .LoadK, dest, konst(f, vfloat(v.value)), 0, e.span)
	case syntax.Str_E:
		emit(f, .LoadK, dest, str_const(f, v.value), 0, e.span)
	case syntax.Bool_E:
		emit(f, .LoadBool, dest, v.value ? 1 : 0, 0, e.span)
	case syntax.Unit_E:
		emit(f, .LoadUnit, dest, 0, 0, e.span)
	case syntax.Hole_E:
		label := v.name != "" ? fmt.tprintf("?%s", v.name) : "?"
		emit(f, .Hole, 0, str_const(f, label), 0, e.span)
	case syntax.Ident_E:
		if tail && (v.res == .Local || v.res == .Unresolved) {
			// returning a local: return its register (no copy)
			for i := len(f.locals) - 1; i >= 0; i -= 1 {
				sl := f.locals[i]
				if sl.name != v.name do continue
				if !sl.boxed {
					emit(f, .Ret, sl.reg, 0, 0, e.span)
					return
				}
				break
			}
		}
		compile_ident(f, e, &v, dest)
	case syntax.Interp_E:
		mark := f.next
		base := alloc_n(f, len(v.parts))
		for x, i in v.parts do compile_expr(f, x, base + i, false)
		emit(f, .Interp, dest, base, len(v.parts), e.span)
		f.next = mark
	case syntax.List_E:
		mark := f.next
		base := alloc_n(f, len(v.elems))
		for x, i in v.elems do compile_expr(f, x, base + i, false)
		emit(f, .NewList, dest, base, len(v.elems), e.span)
		f.next = mark
	case syntax.Record_E:
		compile_record(f, e, &v, dest)
	case syntax.Field_E:
		mark := f.next
		t := operand(f, v.object, nil)
		emit(f, .GetField, dest, t, str_const(f, v.name), e.span)
		f.next = mark
	case syntax.Index_E:
		mark := f.next
		a := operand(f, v.object, v.index)
		b := operand(f, v.index, nil)
		emit(f, .Index, dest, a, b, e.span)
		f.next = mark
	case syntax.Call_E:
		compile_call(f, e, &v, dest, tail)
		return
	case syntax.Lambda_E:
		compile_lambda(f, e, v.params[:], v.body, v.latent[:], dest, "")
	case syntax.Binary_E:
		compile_binary(f, e, &v, dest)
	case syntax.Unary_E:
		mark := f.next
		t := operand(f, v.operand, nil)
		if v.op == .Not {
			emit(f, .Not, dest, t, 0, e.span)
		} else if v.op == .Tilde {
			emit(f, .BNot, dest, t, 0, e.span)
		} else if tn := type_name_of(f, v.operand.ty); tn == "" {
			// generic negation (spec §3.8): the type's `neg`, dispatched on the value
			f.next = mark
			base := alloc_n(f, 1)
			compile_expr(f, v.operand, base, false)
			emit(f, .CallA, dest, arith_ability_id(f, "neg", 1), base, e.span)
		} else {
			emit(f, tn == "Float" ? .NegF : .NegI, dest, t, 0, e.span)
		}
		f.next = mark
	case syntax.If_E:
		mark := f.next
		t := operand(f, v.cond, nil)
		f.next = mark
		jf := emit(f, .JmpF, t, 0, 0, e.span)
		compile_expr(f, v.then_b, dest, tail)
		jend := -1
		if !tail do jend = emit(f, .Jmp, 0, 0, 0, e.span) // in tail position both branches return
		patch(f, jf)
		if v.else_b != nil {
			compile_expr(f, v.else_b, dest, tail)
		} else {
			emit(f, .LoadUnit, dest, 0, 0, e.span)
			ret_or_move(f, dest, tail, e.span)
		}
		if jend >= 0 do patch(f, jend)
		return
	case syntax.Match_E:
		compile_match(f, e, &v, dest, tail)
		return
	case syntax.Block_E:
		compile_block(f, e, &v, dest, tail)
		return
	case syntax.Handle_E:
		compile_handle(f, e, &v, dest)
	}
	ret_or_move(f, dest, tail, e.span)
}

@(private)
compile_ident :: proc(f: ^FnC, e: ^syntax.Expr, v: ^syntax.Ident_E, dest: int) {
	switch v.res {
	case .Local, .Unresolved:
		load_var(f, v.name, dest, e.span)
	case .Global_Fn:
		key := v.key != "" ? v.key : v.name
		emit(f, .LoadGFn, dest, f.p.fn_ids[key], 0, e.span)
	case .Global_Val:
		key := v.key != "" ? v.key : v.name
		emit(f, .LoadGVal, dest, f.p.val_ids[key], 0, e.span)
	case .Ctor:
		id := f.p.ctor_ids[v.name]
		if f.p.ctors[id].arity == 0 {
			emit(f, .NewCtor, dest, id, 0, e.span)
		} else {
			emit(f, .LoadCtorFn, dest, id, 0, e.span)
		}
	case .Builtin:
		emit(f, .LoadBuiltin, dest, builtin_id(f.p, v.name), 0, e.span)
	}
}

@(private)
compile_record :: proc(f: ^FnC, e: ^syntax.Expr, v: ^syntax.Record_E, dest: int) {
	mark := f.next
	n := len(v.fields)
	src_names := make([]string, n)
	for fi, i in v.fields do src_names[i] = fi.name
	if v.spread == nil {
		base := alloc_n(f, n)
		for fi, i in v.fields do compile_expr(f, fi.value, base + i, false)
		sorted := make([]string, n, context.temp_allocator)
		copy(sorted, src_names)
		slice.sort(sorted)
		perm := make([]int, n)
		for name, i in sorted {
			for sname, j in src_names do if sname == name do perm[i] = j
		}
		desc := Rec_Desc{shape = intern_shape(f.p.shapes, sorted), perm = perm, names = src_names}
		append(&f.p.recs, desc)
		emit(f, .NewRec, dest, base, len(f.p.recs) - 1, e.span)
	} else {
		base := alloc_n(f, n + 1)
		compile_expr(f, v.spread, base, false)
		for fi, i in v.fields do compile_expr(f, fi.value, base + 1 + i, false)
		append(&f.p.recs, Rec_Desc{names = src_names})
		emit(f, .UpdRec, dest, base, len(f.p.recs) - 1, e.span)
	}
	f.next = mark
}

@(private)
compile_binary :: proc(f: ^FnC, e: ^syntax.Expr, v: ^syntax.Binary_E, dest: int) {
	if v.op == .And || v.op == .Or {
		compile_expr(f, v.lhs, dest, false)
		j := emit(f, v.op == .And ? .JmpF : .JmpT, dest, 0, 0, e.span)
		compile_expr(f, v.rhs, dest, false)
		patch(f, j)
		return
	}
	mark := f.next
	tn := type_name_of(f, v.lhs.ty)
	fl := tn == "Float"
	if method := arith_ability(v.op); method != "" && tn == "" {
		// generic arithmetic (spec §3.8): the operand type is the function's own variable, so
		// the operator is the type's method, dispatched on the value (`Int.add`, `Vec2.add`)
		base := alloc_n(f, 2)
		compile_expr(f, v.lhs, base, false)
		compile_expr(f, v.rhs, base + 1, false)
		emit(f, .CallA, dest, arith_ability_id(f, method, 2), base, e.span)
		f.next = mark
		return
	}
	// an Int operation with a small constant operand: one instruction, no constant register
	if tn == "Int" {
		if k, ok := small_int(v.rhs); ok {
			op: Op
			#partial switch v.op {
			case .Plus:  op = .AddIK
			case .Minus: op = .SubIK
			case .Lt:    op = .LtIK
			case .Le:    op = .LeIK
			case .Gt:    op = .GtIK
			case .Ge:    op = .GeIK
			case .Eq:    op = .EqIK
			case .Neq:   op = .NeIK
			}
			if op != .Nop {
				x := operand(f, v.lhs, nil)
				emit(f, op, dest, x, int(u32(k)), e.span)
				f.next = mark
				return
			}
		}
		if k, ok := small_int(v.lhs); ok {
			// commuted: 2 + n, 2 < n
			op: Op
			#partial switch v.op {
			case .Plus: op = .AddIK
			case .Lt:   op = .GtIK
			case .Le:   op = .GeIK
			case .Gt:   op = .LtIK
			case .Ge:   op = .LeIK
			case .Eq:   op = .EqIK
			case .Neq:  op = .NeIK
			}
			if op != .Nop {
				x := operand(f, v.rhs, nil)
				emit(f, op, dest, x, int(u32(k)), e.span)
				f.next = mark
				return
			}
		}
	}
	// a local operand is read in place (no copy), unless the right operand may assign it
	a := operand(f, v.lhs, v.rhs)
	b := operand(f, v.rhs, nil)
	op: Op
	x, y := a, b
	#partial switch v.op {
	case .Eq:  op = .Eq
	case .Neq: op = .Ne
	case .Lt, .Le, .Gt, .Ge:
		lt, le: Op = .LtV, .LeV // structural ordering for any other type
		if tn == "Int" do lt, le = .LtI, .LeI
		if fl do lt, le = .LtF, .LeF
		if tn == "String" do lt, le = .LtS, .LeS
		#partial switch v.op {
		case .Lt: op = lt
		case .Le: op = le
		case .Gt: op = lt; x, y = b, a
		case .Ge: op = le; x, y = b, a
		}
	case .PlusPlus:  op = tn == "String" ? .ConcatS : .ConcatL
	case .Plus:      op = fl ? .AddF : .AddI
	case .Minus:     op = fl ? .SubF : .SubI
	case .Star:      op = fl ? .MulF : .MulI
	case .Slash:     op = fl ? .DivF : .DivI
	case .Percent:   op = fl ? .ModF : .ModI
	case .PlusWrap:  op = .AddW
	case .MinusWrap: op = .SubW
	case .StarWrap:  op = .MulW
	case .Amp:       op = .BAnd
	case .Pipe:      op = .BOr
	case .Caret:     op = .BXor
	case .Shl:       op = .Shl
	case .Shr:       op = .Shr
	case .Ushr:      op = .Ushr
	}
	emit(f, op, dest, x, y, e.span)
	f.next = mark
}

// An Int literal that fits an immediate operand.
@(private)
small_int :: proc(e: ^syntax.Expr) -> (i32, bool) {
	if lit, ok := e.v.(syntax.Int_E); ok && lit.value >= i64(min(i32)) && lit.value <= i64(max(i32)) do return i32(lit.value), true
	return 0, false
}

// The register holding `e`: a plain (unboxed) local's own register, else a fresh temporary
// holding its value. `later`, evaluated after `e`, must not assign that local, or the read
// would see the new value; then `e` is copied.
@(private)
operand :: proc(f: ^FnC, e: ^syntax.Expr, later: ^syntax.Expr) -> int {
	if id, ok := e.v.(syntax.Ident_E); ok && (id.res == .Local || id.res == .Unresolved) {
		for i := len(f.locals) - 1; i >= 0; i -= 1 {
			sl := f.locals[i]
			if sl.name != id.name do continue
			if !sl.boxed && !assigns(later, id.name) do return sl.reg
			break
		}
	}
	r := alloc(f)
	compile_expr(f, e, r, false)
	return r
}

// Does evaluating `e` possibly assign local `name`?
@(private)
assigns :: proc(e: ^syntax.Expr, name: string) -> bool {
	if e == nil do return false
	switch &v in e.v {
	case syntax.Ident_E, syntax.Int_E, syntax.Float_E, syntax.Str_E, syntax.Bool_E, syntax.Unit_E, syntax.Hole_E, syntax.Lambda_E:
		return false // a lambda body runs later (and assigning a capture boxes it)
	case syntax.Interp_E:
		for x in v.parts do if assigns(x, name) do return true
	case syntax.List_E:
		for x in v.elems do if assigns(x, name) do return true
	case syntax.Record_E:
		if assigns(v.spread, name) do return true
		for fi in v.fields do if assigns(fi.value, name) do return true
	case syntax.Field_E:
		return assigns(v.object, name)
	case syntax.Index_E:
		return assigns(v.object, name) || assigns(v.index, name)
	case syntax.Call_E:
		if assigns(v.callee, name) do return true
		// an inlined loop's block runs here, in this frame
		for a in v.args {
			if lam, isl := a.v.(syntax.Lambda_E); isl && v.inline_loop {
				if assigns(lam.body, name) do return true
			} else if assigns(a, name) {
				return true
			}
		}
	case syntax.Binary_E:
		return assigns(v.lhs, name) || assigns(v.rhs, name)
	case syntax.Unary_E:
		return assigns(v.operand, name)
	case syntax.If_E:
		return assigns(v.cond, name) || assigns(v.then_b, name) || assigns(v.else_b, name)
	case syntax.Match_E:
		if assigns(v.scrutinee, name) do return true
		for arm in v.arms do if assigns(arm.guard, name) || assigns(arm.body, name) do return true
	case syntax.Block_E:
		for st in v.stmts {
			switch s in st {
			case ^syntax.Expr:
				if assigns(s, name) do return true
			case ^syntax.Let_S:
				if s.name == name || assigns(s.value, name) do return true
			case ^syntax.Fn_Decl:
			}
		}
	case syntax.Handle_E:
		if assigns(v.body, name) do return true
		for item in v.items {
			#partial switch it in item {
			case syntax.Handler_Ref:
				for a in it.args do if assigns(a, name) do return true
			}
		}
	}
	return false
}

@(private)
compile_block :: proc(f: ^FnC, e: ^syntax.Expr, b: ^syntax.Block_E, dest: int, tail: bool) {
	mark := f.next
	lmark := len(f.locals)
	if len(b.stmts) == 0 {
		emit(f, .LoadUnit, dest, 0, 0, e.span)
		ret_or_move(f, dest, tail, e.span)
		return
	}
	for st, i in b.stmts {
		last := i == len(b.stmts) - 1
		switch s in st {
		case ^syntax.Expr:
			if last {
				compile_expr(f, s, dest, tail)
			} else {
				m := f.next
				t := alloc(f)
				compile_expr(f, s, t, false)
				f.next = m
			}
		case ^syntax.Let_S:
			compile_let(f, s)
			if last {
				emit(f, .LoadUnit, dest, 0, 0, s.span)
				ret_or_move(f, dest, tail, s.span)
			}
		case ^syntax.Fn_Decl:
			reg := alloc(f)
			append(&f.locals, Slot{name = s.name, reg = reg})
			compile_lambda(f, nil, s.params[:], s.body, nil, reg, s.name)
			if last {
				emit(f, .LoadUnit, dest, 0, 0, s.span)
				ret_or_move(f, dest, tail, s.span)
			}
		}
	}
	resize(&f.locals, lmark)
	f.next = mark
}

@(private)
compile_let :: proc(f: ^FnC, s: ^syntax.Let_S) {
	if s.kind == .Assign {
		v := resolve_var(f, s.name)
		m := f.next
		t := alloc(f)
		compile_expr(f, s.value, t, false)
		switch v.kind {
		case .Local:
			emit(f, v.boxed ? .StoreBox : .Move, v.idx, t, 0, s.span)
		case .Cap:
			emit(f, .StoreCapBox, v.idx, t, 0, s.span)
		case .Self, .None:
		}
		f.next = m
		return
	}
	if s.name == "_" {
		m := f.next
		t := alloc(f)
		compile_expr(f, s.value, t, false)
		f.next = m
		return
	}
	reg := alloc(f)
	compile_expr(f, s.value, reg, false)
	boxed := f.boxed[s.name]
	if boxed do emit(f, .Box, reg, 0, 0, s.span)
	append(&f.locals, Slot{name = s.name, reg = reg, boxed = boxed, ty = local_ty(f, s.value.ty)})
}

@(private)
compile_lambda :: proc(f: ^FnC, e: ^syntax.Expr, params: []syntax.Param, body: ^syntax.Expr, latent: []string, dest: int, self_name: string) {
	pr := new(Proto)
	// a block is named after the function that wrote it (`hot.<lambda>`), so profiles and
	// samplers still say where time goes when its function's frame was a tail call
	owner := strings.trim_suffix(f.proto.name, ".<lambda>")
	pr.name = self_name != "" ? self_name : (owner == "" || owner == "<lambda>" ? "<lambda>" : fmt.aprintf("%s.<lambda>", owner))
	pr.file = f.file
	pr.captures_caps = true
	pr.latent = latent
	compile_fn_body(f.p, f.chk, pr, f, params, body, f.file, self_name)
	append(&f.p.protos, pr)
	root := f
	for root.parent != nil do root = root.parent
	if e != nil {
		if site, ok := root.sites[e]; ok {
			pr.site = site
			pr.layout = closure_layout(f, pr, body, len(latent))
			f.p.lambda_sites[site] = pr
		}
	}
	span := e != nil ? e.span : body.span
	emit(f, .Closure, dest, len(f.p.protos) - 1, 0, span)
}

@(private)
compile_call :: proc(f: ^FnC, e: ^syntax.Expr, v: ^syntax.Call_E, dest: int, tail: bool) {
	if v.inline_loop {
		compile_loop(f, e, v, dest)
		ret_or_move(f, dest, tail, e.span)
		return
	}
	if v.kind == .Global && (v.target == "break" || v.target == "continue") && len(f.loops) > 0 {
		lp := &f.loops[len(f.loops) - 1]
		j := emit(f, .Jmp, 0, 0, 0, e.span)
		if v.target == "break" do append(&lp.breaks, j)
		else do append(&lp.continues, j)
		return
	}
	mark := f.next
	n := len(v.args)
	switch v.kind {
	case .Ability:
		base := alloc_n(f, n)
		for a, i in v.args do compile_expr(f, a, base + i, false)
		id, ok := f.p.ability_ids[v.target]
		if !ok {
			id = len(f.p.ability_methods)
			f.p.ability_ids[strings.clone(v.target)] = id
			append(&f.p.ability_methods, Ability_Method{name = strings.clone(v.target), nargs = n})
		}
		emit(f, .CallA, dest, id, base, e.span)
		ret_or_move(f, dest, tail, e.span)
	case .Global:
		base := alloc_n(f, n)
		for a, i in v.args do compile_expr(f, a, base + i, false)
		id := f.p.fn_ids[v.target]
		if tail {
			emit(f, .TailCall, 0, id, base, e.span)
		} else {
			emit(f, .Call, dest, id, base, e.span)
		}
	case .Builtin:
		base := alloc_n(f, n)
		for a, i in v.args do compile_expr(f, a, base + i, false)
		emit(f, .CallB, dest, builtin_id(f.p, v.target), base, e.span)
		ret_or_move(f, dest, tail, e.span)
	case .Ctor:
		base := alloc_n(f, n)
		for a, i in v.args do compile_expr(f, a, base + i, false)
		emit(f, .NewCtor, dest, f.p.ctor_ids[v.target], base, e.span)
		ret_or_move(f, dest, tail, e.span)
	case .Op:
		base := alloc_n(f, n)
		for a, i in v.args do compile_expr(f, a, base + i, false)
		key := fmt.tprintf("%s.%s", v.effect, v.op)
		id, ok := f.p.op_ids[key]
		if !ok {
			id = len(f.p.ops)
			f.p.op_ids[strings.clone(key)] = id
			append(&f.p.ops, Op_Desc{effect = v.effect, op = v.op, nargs = n})
		}
		emit(f, .Perform, dest, id, base, e.span)
		ret_or_move(f, dest, tail, e.span)
	case .Value, .Resume, .Unresolved:
		cb := alloc_n(f, n + 1)
		compile_expr(f, v.callee, cb, false)
		for a, i in v.args do compile_expr(f, a, cb + 1 + i, false)
		if tail {
			// prompt frames (handle bodies) fall back to a normal call into `cb`, then return it
			emit(f, .TailCallV, cb, cb, n, e.span)
			emit(f, .Ret, cb, 0, 0, e.span)
		} else {
			emit(f, .CallV, dest, cb, n, e.span)
		}
	}
	f.next = mark
}

@(private)
bind_block_param :: proc(f: ^FnC, lam: ^syntax.Lambda_E, src: int) {
	if len(lam.params) == 0 do return
	prm := lam.params[0]
	reg := alloc(f)
	emit(f, .Move, reg, src, 0, prm.span)
	boxed := f.boxed[prm.name]
	if boxed do emit(f, .Box, reg, 0, 0, prm.span)
	append(&f.locals, Slot{name = prm.name, reg = reg, boxed = boxed, ty = local_ty(f, prm.ty)})
}

// Compiles `for`/`each`/`while`/`loop` with a block as a jump loop (spec §8.5).
@(private)
compile_loop :: proc(f: ^FnC, e: ^syntax.Expr, v: ^syntax.Call_E, dest: int) {
	mark := f.next
	lmark := len(f.locals)
	body, cond := inlined_blocks(v)
	append(&f.loops, Loop_Ctx{})
	dmark := len(f.dead)
	loop_n := f.nloops
	f.nloops += 1
	i, hi, xs := -1, -1, -1
	one := -1
	switch v.target {
	case "for":
		i = alloc(f)
		hi = alloc(f)
		if rc, isc := v.args[0].v.(syntax.Call_E); isc && rc.kind == .Ctor && rc.target == "Range" && len(rc.args) == 2 {
			compile_expr(f, rc.args[0], i, false)
			compile_expr(f, rc.args[1], hi, false)
		} else {
			r := alloc(f)
			compile_expr(f, v.args[0], r, false)
			emit(f, .GetArg, i, r, 0, e.span)
			emit(f, .GetArg, hi, r, 1, e.span)
			append(&f.dead, r)
		}
	case "List.each":
		xs = alloc(f)
		compile_expr(f, v.args[0], xs, false)
		i = alloc(f)
		hi = alloc(f)
		emit(f, .LoadInt, i, 0, 0, e.span)
		emit(f, .CallB, hi, builtin_id(f.p, "list_len"), xs, e.span)
	}
	if i >= 0 {
		one = alloc(f)
		emit(f, .LoadInt, one, 1, 0, e.span)
	}
	// the loop's state is named, so a frame suspended in its body can move into new code with
	// the same loops (spec §11.5): `$loop0.i` is the first loop's counter
	if f.file != 0 {
		state := [?]struct{reg: int, part: string, ty: string}{{i, "i", "Int"}, {hi, "hi", "Int"}, {one, "one", "Int"}, {xs, "xs", local_ty(f, v.args[0].ty)}}
		for st in state do if st.reg >= 0 do append(&f.locals, Slot{name = fmt.aprintf("$loop%d.%s", loop_n, st.part), reg = st.reg, ty = st.ty})
	}
	test := alloc(f)
	append(&f.dead, test)
	top := len(f.proto.code)
	exit_j := -1
	switch v.target {
	case "for", "List.each":
		emit(f, .LtI, test, i, hi, e.span)
		exit_j = emit(f, .JmpF, test, 0, 0, e.span)
	case "while":
		compile_expr(f, cond.body, test, false)
		exit_j = emit(f, .JmpF, test, 0, 0, e.span)
	}
	bmark := f.next
	blmark := len(f.locals)
	switch v.target {
	case "for":
		bind_block_param(f, body, i)
	case "List.each":
		x := alloc(f)
		emit(f, .Index, x, xs, i, e.span)
		bind_block_param(f, body, x)
	}
	scratch := alloc(f)
	append(&f.dead, scratch)
	compile_expr(f, body.body, scratch, false)
	resize(&f.locals, blmark)
	f.next = bmark
	lp := pop(&f.loops)
	for j in lp.continues do patch(f, j)
	if i >= 0 do emit(f, .AddI, i, i, one, e.span)
	emit(f, .Jmp, 0, top, 0, e.span)
	if exit_j >= 0 do patch(f, exit_j)
	for j in lp.breaks do patch(f, j)
	emit(f, .LoadUnit, dest, 0, 0, e.span)
	resize(&f.locals, lmark)
	resize(&f.dead, dmark)
	f.next = mark
}

// ---------------------------------------------------------------- match and patterns

@(private)
compile_match :: proc(f: ^FnC, e: ^syntax.Expr, v: ^syntax.Match_E, dest: int, tail: bool) {
	mark := f.next
	s := alloc(f)
	compile_expr(f, v.scrutinee, s, false)
	ends := make([dynamic]int, context.temp_allocator)
	for arm in v.arms {
		amark := f.next
		lmark := len(f.locals)
		fails := make([dynamic]int, context.temp_allocator)
		compile_pattern(f, arm.pat, s, &fails)
		if arm.guard != nil {
			gm := f.next
			g := operand(f, arm.guard, nil)
			append(&fails, emit(f, .JmpF, g, 0, 0, arm.guard.span))
			f.next = gm
		}
		compile_expr(f, arm.body, dest, tail)
		if !tail do append(&ends, emit(f, .Jmp, 0, 0, 0, arm.body.span)) // tail arms return
		for j in fails do patch(f, j)
		resize(&f.locals, lmark)
		f.next = amark
	}
	emit(f, .MatchFail, s, 0, 0, e.span)
	for j in ends do patch(f, j)
	f.next = mark
}

compile_pattern :: proc(f: ^FnC, p: ^syntax.Pattern, src: int, fails: ^[dynamic]int) {
	switch v in p.v {
	case syntax.Wild_P, syntax.Unit_P:
	case syntax.Bind_P:
		if r, shared := f.or_regs[v.name]; shared {
			// an or-pattern's binder: whichever alternative matches fills the same register
			emit(f, .Move, r, src, 0, p.span)
			if f.boxed[v.name] do emit(f, .Box, r, 0, 0, p.span)
			return
		}
		reg := alloc(f)
		emit(f, .Move, reg, src, 0, p.span)
		boxed := f.boxed[v.name]
		if boxed do emit(f, .Box, reg, 0, 0, p.span)
		append(&f.locals, Slot{name = v.name, reg = reg, boxed = boxed, ty = local_ty(f, p.ty)})
	case syntax.Int_P:
		t := alloc(f)
		emit(f, .LoadK, t, konst(f, vint(v.value)), 0, p.span)
		emit(f, .Eq, t, src, t, p.span)
		append(fails, emit(f, .JmpF, t, 0, 0, p.span))
	case syntax.Str_P:
		t := alloc(f)
		emit(f, .LoadK, t, str_const(f, v.value), 0, p.span)
		emit(f, .Eq, t, src, t, p.span)
		append(fails, emit(f, .JmpF, t, 0, 0, p.span))
	case syntax.Bool_P:
		t := alloc(f)
		emit(f, .LoadBool, t, v.value ? 1 : 0, 0, p.span)
		emit(f, .Eq, t, src, t, p.span)
		append(fails, emit(f, .JmpF, t, 0, 0, p.span))
	case syntax.Ctor_P:
		id := f.p.ctor_ids[v.name]
		append(fails, emit(f, .TestCtor, src, id, 0, p.span))
		for a, i in v.args {
			if _, isw := a.v.(syntax.Wild_P); isw do continue
			t := alloc(f)
			emit(f, .GetArg, t, src, i, a.span)
			compile_pattern(f, a, t, fails)
		}
	case syntax.Record_P:
		for fp in v.fields {
			t := alloc(f)
			emit(f, .GetField, t, src, str_const(f, fp.name), fp.pat.span)
			compile_pattern(f, fp.pat, t, fails)
		}
	case syntax.Or_P:
		// The binders get their registers once; each alternative is tried in turn and jumps
		// past the rest when it matches; the last one's failures fail the whole pattern.
		names := make([dynamic]string, context.temp_allocator)
		pat_binders(v.alts[0], &names)
		saved := f.or_regs
		regs := make(map[string]int, len(names), context.temp_allocator)
		for k, r in saved do regs[k] = r
		for n in names {
			if n in regs do continue
			r := alloc(f)
			regs[n] = r
			append(&f.locals, Slot{name = n, reg = r, boxed = f.boxed[n]})
		}
		f.or_regs = regs
		done := make([dynamic]int, context.temp_allocator)
		for alt, i in v.alts {
			if i == len(v.alts) - 1 {
				compile_pattern(f, alt, src, fails)
				break
			}
			alt_fails := make([dynamic]int, context.temp_allocator)
			compile_pattern(f, alt, src, &alt_fails)
			append(&done, emit(f, .Jmp, 0, 0, 0, alt.span))
			for j in alt_fails do patch(f, j)
		}
		for j in done do patch(f, j)
		f.or_regs = saved
	case syntax.List_P:
		n := len(v.elems)
		if v.rest == nil {
			append(fails, emit(f, .TestLen, src, n, 0, p.span))
		} else {
			append(fails, emit(f, .TestLenGe, src, n, 0, p.span))
		}
		for x, i in v.elems {
			t := alloc(f)
			emit(f, .ListGet, t, src, i, x.span)
			compile_pattern(f, x, t, fails)
		}
		if v.rest != nil {
			t := alloc(f)
			emit(f, .ListRest, t, src, n, v.rest.span)
			compile_pattern(f, v.rest, t, fails)
		}
	}
}

// ---------------------------------------------------------------- handle

@(private)
compile_handle :: proc(f: ^FnC, e: ^syntax.Expr, v: ^syntax.Handle_E, dest: int) {
	desc := new(Handle_Desc)
	desc.value_slot = -1
	// slot layout: [body, inline clause closures…, value clause?, named handler args…]
	nslots := 1
	for item in v.items {
		switch it in item {
		case ^syntax.Clause:
			nslots += 1
		case syntax.Handler_Ref:
			nslots += f.p.named[it.name].nparams // arguments, then initialization locals
		case syntax.Handler_Val:
			nslots += 1 + len(f.chk.effects[it.effect].op_order) // the value, then one closure per operation
		}
	}
	mark := f.next
	base := alloc_n(f, nslots)
	compile_lambda(f, nil, nil, v.body, nil, base, "")
	slot := 1
	inline_idx := make(map[string]int, 4, context.temp_allocator)
	for item in v.items {
		switch it in item {
		case ^syntax.Clause:
			pr := compile_clause_proto(f.p, f.chk, f, it, f.file)
			append(&f.p.protos, pr)
			emit(f, .Closure, base + slot, len(f.p.protos) - 1, 0, it.span)
			if it.effect == "" {
				desc.value_slot = slot
			} else {
				idx, ok := inline_idx[it.effect]
				if !ok {
					idx = len(desc.insts)
					inline_idx[it.effect] = idx
					append(&desc.insts, Inst_Desc{effect = it.effect})
				}
				append(&desc.insts[idx].clauses, Clause_Desc{op = it.op, kind = clause_kind(it), slot = slot, src = it})
			}
			slot += 1
		case syntax.Handler_Ref:
			nh := f.p.named[it.name]
			append(&desc.insts, Inst_Desc{effect = nh.effect, named = nh, arg_slot = slot})
			first := slot
			for a in it.args {
				compile_expr(f, a, base + slot, false)
				slot += 1
			}
			if h, ok := f.chk.handlers[it.name]; ok && h.decl.init_expr != nil {
				// run the initialization here, with the parameters bound to their window
				// slots, then unpack its record of locals into the rest of the window
				hd := h.decl
				nloc := len(f.locals)
				for prm, i in hd.params do append(&f.locals, Slot{name = prm.name, reg = base + first + i})
				tmp := alloc_n(f, 1)
				compile_expr(f, hd.init_expr, tmp, false)
				resize(&f.locals, nloc)
				for name in hd.init_names {
					emit(f, .GetField, base + slot, tmp, str_const(f, name), hd.init_expr.span)
					slot += 1
				}
			}
		case syntax.Handler_Val:
			// a handler value is a record of closures, one per operation: install them as
			// tail clauses that keep the capabilities they captured
			vreg := base + slot
			compile_expr(f, it.value, vreg, false)
			slot += 1
			id := Inst_Desc{effect = it.effect}
			for op in f.chk.effects[it.effect].op_order {
				emit(f, .GetField, base + slot, vreg, str_const(f, op), it.span)
				src := new(syntax.Clause)
				src^ = syntax.Clause{effect = it.effect, op = op, span = it.span}
				append(&id.clauses, Clause_Desc{op = op, kind = .Value, slot = slot, src = src})
				slot += 1
			}
			append(&desc.insts, id)
		}
	}
	append(&f.p.handles, desc)
	emit(f, .Handle, dest, len(f.p.handles) - 1, base, e.span)
	f.next = mark
}

@(private)
arith_ability :: proc(op: syntax.Tok) -> string {
	#partial switch op {
	case .Plus:    return "add"
	case .Minus:   return "sub"
	case .Star:    return "mul"
	case .Slash:   return "div"
	case .Percent: return "rem"
	}
	return ""
}

@(private)
arith_ability_id :: proc(f: ^FnC, method: string, nargs: int) -> int {
	id, ok := f.p.ability_ids[method]
	if !ok {
		id = len(f.p.ability_methods)
		f.p.ability_ids[strings.clone(method)] = id
		append(&f.p.ability_methods, Ability_Method{name = strings.clone(method), nargs = nargs})
	}
	return id
}

// What a closure of `pr` captures, as a hash: the names in order, which are boxes, their
// types where the body uses them, the parameter count and the latent effects. New code may
// run a closure that old code made only when this is the same (spec §11.4).
@(private)
closure_layout :: proc(f: ^FnC, pr: ^Proto, body: ^syntax.Expr, latent: int) -> u64 {
	h: u64 = 1469598103934665603
	mixs :: proc(h: u64, s: string) -> u64 {
		h := h
		for i in 0 ..< len(s) do h = (h ~ u64(s[i])) * 1099511628211
		return (h ~ 0xff) * 1099511628211
	}
	h = mixs(h, fmt.tprintf("%d/%d", pr.nparams, latent))
	Find :: struct {
		chk:   ^check.Checker,
		name:  string,
		ty:    string,
	}
	for c in pr.caps {
		h = mixs(h, c.name)
		h = mixs(h, f.boxed != nil && f.boxed[c.name] ? "box" : "val")
		fd := Find{chk = f.chk, name = c.name}
		syntax.walk(body, proc(e: ^syntax.Expr, _: bool, data: rawptr) -> bool {
			fd := (^Find)(data)
			if fd.ty != "" do return false
			if id, ok := e.v.(syntax.Ident_E); ok && id.name == fd.name && e.ty != 0 do fd.ty = check.type_string(&fd.chk.s, e.ty)
			return true
		}, &fd)
		h = mixs(h, fd.ty)
	}
	return h
}
