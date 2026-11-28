package t0

import "../diag"
import "../native"
import "../syntax"
import "base:intrinsics"
import "core:fmt"
import "core:math"
import "core:slice"
import "core:strings"

Frame_Kind :: enum u8 {
	Seq,       // block: discard value, continue at idx
	Let_Bind,  // block: bind value to let_s, continue at idx
	Args,      // call: collecting argument values
	Callee,    // value call: callee evaluated, now evaluate args
	If,
	Match,
	Bin_L,
	Bin_R,
	Unary,
	List,
	Rec_Spread,
	Rec,
	Field,
	Index_Obj,
	Index_Idx,
	Interp,
	Handle_Args, // evaluating named handler arguments
	Handle_Init, // evaluating a named handler's initialization (spec §4.3)
	Guard,       // evaluating a match arm's guard (`Pattern if cond then`)
	Cleanup,     // `ensure`: `val` (a closure) runs when this frame is left (spec §6.5)
	Prompt,      // installed handler
	Return_Global, // value of a top-level constant being computed
	Fiber_Root,    // bottom frame of a fiber
}

Frame :: struct {
	next:  ^Frame,
	kind:  Frame_Kind,
	env:   ^Env,
	expr:  ^syntax.Expr,
	idx:   int,
	vals:  []Value,
	val:   Value,
	inst:  ^Instance,
	name:  string,
	install: ^Install, // Handle_Init: the instances being prepared
}

// Named handler instances prepared for a `handle`, initialized one by one before installing.
Install :: struct {
	named: [dynamic]^Instance, // one per named handler, in item order
	decls: [dynamic]^syntax.Handler_Decl,
}

Defect :: struct {
	code:    string,
	message: string,
	span:    diag.Span,
	file:    int,
	trace:   [dynamic]Trace_Frame, // innermost first (spec §20.5)
}

Trace_Frame :: struct {
	name:  string,
	span:  diag.Span,
	file:  int,
	spawn: bool,
}

Machine :: struct {
	run_depth: int, // nested runs (cleanups, instances) inside the outer one
	escaped:   [dynamic]^Cont_V, // continuations that outlived their clause unresumed (register 147)
	fns:        map[string]^syntax.Fn_Decl,
	handlers:   map[string]^syntax.Handler_Decl,
	vals:       map[string]^syntax.Let_S,
	val_cache:  map[string]Value,
	ctors:      map[string]int, // name → arity
	ctor_types: map[string]string, // ctor name → type name (runtime type heads for `e: PgError`)
	globals:    ^Env,
	root_caps:  ^Caps,
	serial:     u64,
	out:        strings.Builder,
	defect:     Maybe(Defect),
	fuel:       i64, // < 0: unlimited
	sched:      Sched,
	steps:      i64,
	file_of:    map[rawptr]int,
	cur_file:   int,
	cur_env:    ^Env, // the environment of the code running now
	spawn_span: diag.Span, // the expression performing the current operation (a spawn site)
	profiler:   ^Profiler, // `--profile` (profile.odin), or nil
}

// The machine running now (hand-written instances run from inside printing and comparison).
cur_machine: ^Machine

@(private)
t0_instance :: proc(a, b: Value, which: string, nargs: int) -> (Value, bool) {
	m := cur_machine
	if m == nil do return nil, false
	ca, ok := a.(^Ctor_V)
	if !ok do return nil, false
	tn := m.ctor_types[ca.name]
	if nargs == 2 {
		cb, okb := b.(^Ctor_V)
		if !okb || m.ctor_types[cb.name] != tn do return nil, false
	}
	decl, has := m.fns[fmt.tprintf("%s.%s", tn, which)]
	if !has || len(decl.params) != nargs do return nil, false
	env := new_env(m, m.globals, m.root_caps)
	env.file = m.file_of[decl]
	env_define(env, decl.params[0].name, a)
	if nargs == 2 do env_define(env, decl.params[1].name, b)
	syntax.ensure_body(decl) // a prelude body not parsed yet (register 163)
	return run(m, decl.body, env, nil)
}

@(private)
t0_show :: proc(v: Value) -> (string, bool) {
	r, ok := t0_instance(v, nil, "show", 1)
	if !ok do return "", cur_machine != nil && cur_machine.defect != nil
	s, _ := r.(string)
	return s, true
}

@(private)
t0_compare :: proc(a, b: Value) -> (int, bool) {
	r, ok := t0_instance(a, b, "compare", 2)
	if !ok do return 0, false
	n, _ := r.(i64)
	return int(n), true
}

@(private)
t0_eq :: proc(a, b: Value) -> (bool, bool) {
	if r, ok := t0_instance(a, b, "eq", 2); ok {
		x, _ := r.(bool)
		return x, true
	}
	if c, ok := t0_compare(a, b); ok do return c == 0, true
	return false, false
}

machine_init :: proc(m: ^Machine, modules: []^syntax.Module, ctor_arity: map[string]int, file_prefix: map[int]string = nil) {
	cur_machine = m
	t0_show_hook = t0_show
	t0_compare_hook = t0_compare
	t0_eq_hook = t0_eq
	m.out = strings.builder_make()
	m.fuel = -1
	m.ctors = ctor_arity
	m.globals = new_env(m, nil, nil)
	console := new(Instance)
	console^ = Instance{effect = "Console", native = true}
	async := new(Instance)
	async^ = Instance{effect = "Async", native = true}
	m.root_caps = push_cap(push_cap(nil, "Console", console), "Async", async)
	for name in ([]string{"Spawn", "Fs", "Env", "UiCells", "Stderr", "Stdin", "Clock", "Process", "Signal", "Net", "Eval", "Random", "Debug"}) {
		inst := new(Instance)
		inst^ = Instance{effect = name, native = true}
		m.root_caps = push_cap(m.root_caps, name, inst)
	}
	for mod in modules {
		for item in mod.items {
			#partial switch it in item {
			case ^syntax.Fn_Decl:
				key := it.owner != "" ? fmt.aprintf("%s.%s", it.owner, it.name) : fmt.aprintf("%s%s", file_prefix[mod.file], it.name)
				m.fns[key] = it
				m.file_of[it] = mod.file
			case ^syntax.Handler_Decl:
				m.handlers[it.name] = it
				m.file_of[it] = mod.file
			case ^syntax.Let_S:
				vkey := strings.contains(it.name, ".") ? it.name : fmt.aprintf("%s%s", file_prefix[mod.file], it.name) // `Float.pi` is keyed by its type
				m.vals[vkey] = it
				m.file_of[it] = mod.file
			}
		}
	}
}

new_env :: proc(m: ^Machine, parent: ^Env, caps: ^Caps, capacity := 4) -> ^Env {
	e := new(Env)
	m.serial += 1
	e.parent = parent
	e.serial = m.serial
	e.caps = caps
	if parent != nil do e.file = parent.file
	e.names = make([dynamic]string, 0, capacity)
	e.vals = make([dynamic]Value, 0, capacity)
	return e
}

push_cap :: proc(next: ^Caps, effect: string, inst: ^Instance) -> ^Caps {
	c := new(Caps)
	c^ = Caps{next = next, effect = effect, inst = inst}
	return c
}

env_define :: proc(e: ^Env, name: string, v: Value) {
	append(&e.names, name)
	append(&e.vals, v)
}

env_lookup :: proc(e: ^Env, name: string) -> (^Value, bool) {
	for x := e; x != nil; x = x.parent {
		for i := len(x.names) - 1; i >= 0; i -= 1 {
			if x.names[i] == name do return &x.vals[i], true
		}
	}
	return nil, false
}

// Popped frames are recycled: nothing can reference a frame after it is popped, because
// continuation capture copies frames by value and resumption builds fresh ones.
@(private)
frame_pool: ^Frame

@(private)
push :: proc(k: ^Frame, f: Frame) -> ^Frame {
	n := frame_pool
	if n != nil do frame_pool = n.next
	else do n = new(Frame)
	n^ = f
	n.next = k
	return n
}

@(private)
recycle :: proc(f: ^Frame) {
	f^ = {}
	f.next = frame_pool
	frame_pool = f
}

// Does this block declare anything (and therefore need its own environment)?
@(private)
block_declares :: proc(b: ^syntax.Block_E) -> bool {
	for st in b.stmts {
		switch x in st {
		case ^syntax.Let_S:
			if x.kind != .Assign do return true
		case ^syntax.Fn_Decl:
			return true
		case ^syntax.Expr:
		}
	}
	return false
}

// Stores the value just computed (element idx-1) into the frame's preallocated slice.
// Frames own their slice; capture and resume clone it, so continuations stay isolated.
@(private)
fill :: proc(f: ^Frame, v: Value, total: int) -> []Value {
	vals := f.vals
	if vals == nil do vals = make([]Value, total)
	vals[f.idx - 1] = v
	return vals
}

fail :: proc(m: ^Machine, code: string, span: diag.Span, format: string, args: ..any) {
	had := m.defect != nil
	defer if !had && m.defect != nil {
		d := &m.defect.?
		d.trace = t0_trace(m, d.span, d.file)
	}
	if m.defect == nil && m.cur_file == 0 && m.cur_env != nil {
		// inside a prelude function: report at the user's call, like the VM
		e := m.cur_env
		for e != nil {
			fe := e
			for fe != nil && fe.caller == nil do fe = fe.parent
			if fe == nil do break
			if fe.caller.file != 0 {
				m.defect = Defect{code = code, message = fmt.aprintf(format, ..args), span = fe.call_span, file = fe.caller.file}
				return
			}
			e = fe.caller
		}
	}
	if m.defect == nil {
		m.defect = Defect{code = code, message = fmt.aprintf(format, ..args), span = span, file = m.cur_file}
	}
}

// The stack where a defect arose: the functions that called each other (by the environments'
// caller links), innermost first, then the spawn sites of the fibers.
t0_trace :: proc(m: ^Machine, span: diag.Span, file: int) -> [dynamic]Trace_Frame {
	out := make([dynamic]Trace_Frame)
	loc, loc_file := span, file
	e := m.cur_env
	for e != nil && len(out) < 48 {
		// the environment of the call this code runs in: a function's or a lambda's
		fe := e
		for fe != nil && fe.caller == nil && fe.fn_name == "" && !fe.fiber_root do fe = fe.parent
		if fe == nil do break
		// lambdas are not shown, and prelude internals are noise here
		if fe.fn_name != "" && fe.file != 0 do append(&out, Trace_Frame{name = fe.fn_name, span = loc, file = loc_file})
		if h := fe.handled_by; h != nil && h.site_file != 0 {
			who := h.name != "" ? fmt.aprintf("handled by %s", h.name) : "handled by the `handle`"
			append(&out, Trace_Frame{name = who, span = h.site, file = h.site_file})
		}
		if fe.fiber_root || fe.caller == nil do break // a fiber's stack ends at its body
		loc, loc_file = fe.call_span, fe.caller.file
		e = fe.caller
	}
	for fb := m.sched.current; fb != nil && fb.parent != nil && len(out) < 48; fb = fb.parent {
		append(&out, Trace_Frame{name = "a fiber spawned", span = fb.spawn_span, file = fb.spawn_file, spawn = true})
	}
	return out
}

// ---------------------------------------------------------------- entry points

// Calls a top-level function with the root capabilities.
call_main :: proc(m: ^Machine, name: string) -> (Value, bool) {
	decl, ok := m.fns[name]
	if !ok {
		fail(m, "Z0910", {}, "no function `%s`", name)
		return nil, false
	}
	env := new_env(m, m.globals, m.root_caps)
	env.file = m.file_of[decl]
	env.fn_name = name
	syntax.ensure_body(decl) // a prelude body not parsed yet (register 163)
	return run_main_fiber(m, decl.body, env)
}

// Evaluates an expression (e.g. a test body) with the root capabilities.
eval_root :: proc(m: ^Machine, e: ^syntax.Expr) -> (Value, bool) {
	env := new_env(m, m.globals, m.root_caps)
	env.file = m.cur_file
	return run_main_fiber(m, e, env)
}

State :: struct {
	eval:  bool,
	expr:  ^syntax.Expr,
	env:   ^Env,
	val:   Value,
	k:     ^Frame,
}

run :: proc(m: ^Machine, e: ^syntax.Expr, env: ^Env, k: ^Frame) -> (Value, bool) {
	st := State{eval = true, expr = e, env = env, k = k}
	m.run_depth += 1
	defer m.run_depth -= 1
	for {
		if m.defect != nil {
			// spec §5.4: cleanups still run (only the outermost run does this)
			if m.run_depth == 1 do cleanup_after_defect(m, st.k)
			return nil, false
		}
		m.steps += 1
		if m.profiler != nil do profile_tick(m, st.eval ? st.env : m.cur_env, st.k)
		if sig := native.take_signal(); sig != 0 {
			// SIGINT/SIGTERM: cancel with cleanups, exit 128 + the signal (spec §20.1)
			fail(m, "exit", st.eval ? st.expr.span : {}, "%d", native.signal_status(sig))
			continue
		}
		if m.fuel >= 0 && m.steps > m.fuel {
			fail(m, "Z0908", st.eval ? st.expr.span : {}, "out of fuel after %d steps", m.fuel)
			return nil, false
		}
		if st.eval {
			eval_step(m, &st)
		} else {
			if st.k == nil do return st.val, true
			apply_step(m, &st)
		}
	}
}

@(private)
ret :: proc(st: ^State, v: Value) {
	st.eval = false
	st.val = v
}

@(private)
go :: proc(st: ^State, e: ^syntax.Expr, env: ^Env, k: ^Frame) {
	st.eval = true
	st.expr = e
	st.env = env
	st.k = k
}

// ---------------------------------------------------------------- eval

@(private)
eval_step :: proc(m: ^Machine, st: ^State) {
	e := st.expr
	env := st.env
	if env != nil {
		m.cur_file = env.file
		m.cur_env = env
	}
	k := st.k
	switch &v in e.v {
	case syntax.Int_E:
		ret(st, v.value)
	case syntax.Float_E:
		ret(st, v.value)
	case syntax.Str_E:
		ret(st, v.value)
	case syntax.Bool_E:
		ret(st, v.value)
	case syntax.Unit_E:
		ret(st, Unit_V{})
	case syntax.Hole_E:
		label := v.name != "" ? fmt.tprintf("?%s", v.name) : "?"
		fail(m, "Z0906", e.span, "reached hole `%s` at run time; fill it in", label)
	case syntax.Ident_E:
		ret(st, eval_ident(m, e, &v, env))
	case syntax.Interp_E:
		if len(v.parts) == 0 {
			ret(st, "")
			return
		}
		go(st, v.parts[0], env, push(k, Frame{kind = .Interp, env = env, expr = e, idx = 1}))
	case syntax.List_E:
		if len(v.elems) == 0 {
			l := new(List_V)
			ret(st, l)
			return
		}
		go(st, v.elems[0], env, push(k, Frame{kind = .List, env = env, expr = e, idx = 1}))
	case syntax.Record_E:
		if v.spread != nil {
			go(st, v.spread, env, push(k, Frame{kind = .Rec_Spread, env = env, expr = e}))
		} else if len(v.fields) > 0 {
			go(st, v.fields[0].value, env, push(k, Frame{kind = .Rec, env = env, expr = e, idx = 1}))
		} else {
			ret(st, build_record(nil, v.fields[:], nil))
		}
	case syntax.Field_E:
		go(st, v.object, env, push(k, Frame{kind = .Field, env = env, expr = e}))
	case syntax.Index_E:
		go(st, v.object, env, push(k, Frame{kind = .Index_Obj, env = env, expr = e}))
	case syntax.Lambda_E:
		c := new(Closure_V)
		c^ = Closure_V{kind = .Lambda, lambda = &v, env = env, caps = env.caps, arity = len(v.params)}
		ret(st, c)
	case syntax.Binary_E:
		go(st, v.lhs, env, push(k, Frame{kind = .Bin_L, env = env, expr = e}))
	case syntax.Unary_E:
		go(st, v.operand, env, push(k, Frame{kind = .Unary, env = env, expr = e}))
	case syntax.If_E:
		go(st, v.cond, env, push(k, Frame{kind = .If, env = env, expr = e}))
	case syntax.Match_E:
		go(st, v.scrutinee, env, push(k, Frame{kind = .Match, env = env, expr = e}))
	case syntax.Block_E:
		benv := env
		if block_declares(&v) do benv = new_env(m, env, env.caps)
		continue_block(m, st, e, &v, 0, benv, k)
	case syntax.Call_E:
		switch v.kind {
		case .Value, .Unresolved, .Resume:
			go(st, v.callee, env, push(k, Frame{kind = .Callee, env = env, expr = e}))
		case .Global, .Ctor, .Op, .Builtin, .Ability:
			if len(v.args) == 0 {
				dispatch_call(m, st, e, &v, nil, nil, env, k)
			} else {
				go(st, v.args[0], env, push(k, Frame{kind = .Args, env = env, expr = e, idx = 1}))
			}
		}
	case syntax.Handle_E:
		// evaluate arguments of named handlers first
		args: [dynamic]^syntax.Expr
		for item in v.items {
			if ref, ok := item.(syntax.Handler_Ref); ok do for a in ref.args do append(&args, a)
		}
		if len(args) == 0 {
			prepare_install(m, st, e, &v, nil, env, k)
		} else {
			go(st, args[0], env, push(k, Frame{kind = .Handle_Args, env = env, expr = e, idx = 1}))
		}
	}
}

@(private)
handle_arg_exprs :: proc(v: ^syntax.Handle_E) -> [dynamic]^syntax.Expr {
	args := make([dynamic]^syntax.Expr, context.temp_allocator)
	for item in v.items {
		if ref, ok := item.(syntax.Handler_Ref); ok do for a in ref.args do append(&args, a)
	}
	return args
}

@(private)
eval_ident :: proc(m: ^Machine, e: ^syntax.Expr, v: ^syntax.Ident_E, env: ^Env) -> Value {
	switch v.res {
	case .Local, .Unresolved:
		if p, ok := env_lookup(env, v.name); ok do return p^
		fail(m, "Z0911", e.span, "internal: unbound variable `%s`", v.name)
		return Unit_V{}
	case .Global_Fn:
		key := v.key != "" ? v.key : v.name
		decl := m.fns[key]
		c := new(Closure_V)
		c^ = Closure_V{kind = .Global, decl = decl, name = key, caps = env.caps, arity = len(decl.params)}
		return c
	case .Global_Val:
		key := v.key != "" ? v.key : v.name
		if cached, ok := m.val_cache[key]; ok do return cached
		l := m.vals[key]
		// a nested run must not disturb the current machine state; values are pure
		venv := new_env(m, m.globals, nil)
		venv.file = m.file_of[l]
		saved_file := m.cur_file
		val, ok := run(m, l.value, venv, nil)
		m.cur_file = saved_file
		if !ok do return Unit_V{}
		m.val_cache[key] = val
		return val
	case .Ctor:
		arity := m.ctors[v.name]
		if arity == 0 {
			c := new(Ctor_V)
			c.name = v.name
			return c
		}
		c := new(Closure_V)
		c^ = Closure_V{kind = .Ctor, name = v.name, arity = arity}
		return c
	case .Builtin:
		c := new(Closure_V)
		c^ = Closure_V{kind = .Builtin, name = v.name, arity = builtin_arity(v.name)}
		return c
	}
	return Unit_V{}
}

@(private)
continue_block :: proc(m: ^Machine, st: ^State, e: ^syntax.Expr, b: ^syntax.Block_E, i: int, env: ^Env, k: ^Frame) {
	if i >= len(b.stmts) {
		st.k = k
		ret(st, Unit_V{})
		return
	}
	last := i == len(b.stmts) - 1
	switch s in b.stmts[i] {
	case ^syntax.Expr:
		if last {
			go(st, s, env, k) // tail position: no frame
		} else {
			go(st, s, env, push(k, Frame{kind = .Seq, env = env, expr = e, idx = i + 1}))
		}
	case ^syntax.Let_S:
		go(st, s.value, env, push(k, Frame{kind = .Let_Bind, env = env, expr = e, idx = i + 1, name = s.name}))
	case ^syntax.Fn_Decl:
		c := new(Closure_V)
		lam := new(syntax.Lambda_E)
		lam.params = s.params
		lam.body = s.body
		c^ = Closure_V{kind = .Lambda, lambda = lam, env = env, caps = env.caps, arity = len(s.params)}
		env_define(env, s.name, c)
		continue_block(m, st, e, b, i + 1, env, k)
	}
}

// ---------------------------------------------------------------- apply

@(private)
apply_step :: proc(m: ^Machine, st: ^State) {
	f := st.k
	apply_frame(m, st, f)
	recycle(f)
}

@(private)
apply_frame :: proc(m: ^Machine, st: ^State, f: ^Frame) {
	k := f.next
	v := st.val
	e := f.expr
	st.k = k
	if f.env != nil {
		m.cur_file = f.env.file // back in the frame's code
		m.cur_env = f.env
	}
	switch f.kind {
	case .Seq:
		b := &e.v.(syntax.Block_E)
		continue_block(m, st, e, b, f.idx, f.env, k)
	case .Let_Bind:
		b := &e.v.(syntax.Block_E)
		let_s := b.stmts[f.idx - 1].(^syntax.Let_S)
		if let_s.kind == .Assign {
			if p, ok := env_lookup(f.env, let_s.name); ok do p^ = v
		} else if let_s.name != "_" {
			env_define(f.env, let_s.name, v)
		}
		continue_block(m, st, e, b, f.idx, f.env, k)
	case .Interp:
		parts := e.v.(syntax.Interp_E).parts
		vals := fill(f, v, len(parts))
		if f.idx < len(parts) {
			go(st, parts[f.idx], f.env, push(k, Frame{kind = .Interp, env = f.env, expr = e, idx = f.idx + 1, vals = vals}))
			return
		}
		b := strings.builder_make()
		for x in vals do write_value(&b, x, true)
		ret(st, strings.to_string(b))
	case .List:
		elems := e.v.(syntax.List_E).elems
		vals := fill(f, v, len(elems))
		if f.idx < len(elems) {
			go(st, elems[f.idx], f.env, push(k, Frame{kind = .List, env = f.env, expr = e, idx = f.idx + 1, vals = vals}))
			return
		}
		l := new(List_V)
		l.items = vals
		ret(st, l)
	case .Rec_Spread:
		r := e.v.(syntax.Record_E)
		if len(r.fields) == 0 {
			ret(st, v)
			return
		}
		go(st, r.fields[0].value, f.env, push(k, Frame{kind = .Rec, env = f.env, expr = e, idx = 1, val = v}))
	case .Rec:
		r := e.v.(syntax.Record_E)
		vals := fill(f, v, len(r.fields))
		if f.idx < len(r.fields) {
			go(st, r.fields[f.idx].value, f.env, push(k, Frame{kind = .Rec, env = f.env, expr = e, idx = f.idx + 1, vals = vals, val = f.val}))
			return
		}
		spread: ^Record_V
		if f.val != nil do spread = f.val.(^Record_V)
		ret(st, build_record(spread, r.fields[:], vals))
	case .Field:
		fe := e.v.(syntax.Field_E)
		rec, ok := v.(^Record_V)
		if !ok {
			fail(m, "Z0911", e.span, "internal: field access on a non-record")
			return
		}
		fv, found := record_get(rec, fe.name)
		if !found {
			fail(m, "Z0911", e.span, "internal: missing field `%s`", fe.name)
			return
		}
		ret(st, fv)
	case .Index_Obj:
		ie := e.v.(syntax.Index_E)
		go(st, ie.index, f.env, push(k, Frame{kind = .Index_Idx, env = f.env, expr = e, val = v}))
	case .Index_Idx:
		l := f.val.(^List_V)
		i := v.(i64)
		if i < 0 || i >= i64(len(l.items)) {
			fail(m, "Z0903", e.span, "index %d out of bounds for a list of length %d", i, len(l.items))
			return
		}
		ret(st, l.items[i])
	case .Bin_L:
		be := e.v.(syntax.Binary_E)
		if be.op == .And {
			if !v.(bool) {ret(st, false); return}
			go(st, be.rhs, f.env, k)
			return
		}
		if be.op == .Or {
			if v.(bool) {ret(st, true); return}
			go(st, be.rhs, f.env, k)
			return
		}
		go(st, be.rhs, f.env, push(k, Frame{kind = .Bin_R, env = f.env, expr = e, val = v}))
	case .Bin_R:
		be := e.v.(syntax.Binary_E)
		if method := arith_method(be.op); method != "" {
			if _, is_ctor := f.val.(^Ctor_V); is_ctor {
				// generic arithmetic on a type with the operator method (spec §3.8)
				arith_dispatch(m, st, e, method, {f.val, v}, f.env, k)
				return
			}
		}
		r, ok := binary_op(m, be.op, f.val, v, e.span)
		if ok do ret(st, r)
	case .Unary:
		ue := e.v.(syntax.Unary_E)
		if ue.op == .Not {
			ret(st, !v.(bool))
			return
		}
		if ue.op == .Tilde {
			ret(st, ~v.(i64))
			return
		}
		if _, is_ctor := v.(^Ctor_V); is_ctor && ue.op == .Minus {
			arith_dispatch(m, st, e, "neg", {v}, f.env, k)
			return
		}
		switch x in v {
		case i64:
			if x == min(i64) {
				fail(m, "Z0901", e.span, "integer overflow negating %d", x)
				return
			}
			ret(st, -x)
		case f64:
			ret(st, -x)
		case Unit_V, bool, string, ^List_V, ^Record_V, ^Ctor_V, ^Closure_V, ^Cont_V, ^Ref_V, ^Fiber_T, ^Chan_T:
			fail(m, "Z0911", e.span, "internal: negation of a non-number")
		}
	case .If:
		ie := e.v.(syntax.If_E)
		if v.(bool) {
			go(st, ie.then_b, f.env, k)
		} else if ie.else_b != nil {
			go(st, ie.else_b, f.env, k)
		} else {
			ret(st, Unit_V{})
		}
	case .Match:
		try_arms(m, st, e, v, 0, f.env, k)
	case .Cleanup:
		// the body finished normally: clean up, then deliver its value
		run_cleanup_value(m, f.val)
		if m.defect != nil do return
		st.k = k
		ret(st, v)
	case .Guard:
		// a guard returned: take the arm, or try the arms after it
		if b, ok := v.(bool); ok && b {
			go(st, e.v.(syntax.Match_E).arms[f.idx].body, f.env, k)
			return
		}
		try_arms(m, st, e, f.val, f.idx + 1, f.env.parent, k)
	case .Callee:
		ce := &e.v.(syntax.Call_E)
		if len(ce.args) == 0 {
			apply_value(m, st, e, v, nil, f.env, k)
			return
		}
		go(st, ce.args[0], f.env, push(k, Frame{kind = .Args, env = f.env, expr = e, idx = 1, val = v}))
	case .Args:
		ce := &e.v.(syntax.Call_E)
		vals := fill(f, v, len(ce.args))
		if f.idx < len(ce.args) {
			go(st, ce.args[f.idx], f.env, push(k, Frame{kind = .Args, env = f.env, expr = e, idx = f.idx + 1, vals = vals, val = f.val}))
			return
		}
		if ce.kind == .Value || ce.kind == .Unresolved || ce.kind == .Resume {
			apply_value(m, st, e, f.val, vals, f.env, k)
		} else {
			dispatch_call(m, st, e, ce, vals, f.val, f.env, k)
		}
	case .Handle_Args:
		he := &e.v.(syntax.Handle_E)
		args := handle_arg_exprs(he)
		vals := fill(f, v, len(args))
		if f.idx < len(args) {
			go(st, args[f.idx], f.env, push(k, Frame{kind = .Handle_Args, env = f.env, expr = e, idx = f.idx + 1, vals = vals}))
			return
		}
		prepare_install(m, st, e, he, vals, f.env, k)
	case .Handle_Init:
		// the initialization's record of locals: bind them for the clauses
		ins := f.install
		if rec, ok := v.(^Record_V); ok {
			for name in ins.decls[f.idx].init_names {
				if fv, has := record_get(rec, name); has do env_define(ins.named[f.idx].env, name, fv)
			}
		}
		continue_install(m, st, e, &e.v.(syntax.Handle_E), ins, f.idx + 1, f.env, k)
	case .Prompt:
		inst := f.inst
		if inst.value_clause != nil {
			cl := inst.value_clause
			cenv := new_env(m, inst.env, inst.clause_caps)
			if len(cl.params) > 0 do env_define(cenv, cl.params[0].name, v)
			go(st, cl.body, cenv, k)
			return
		}
		ret(st, v)
	case .Return_Global:
		ret(st, v)
	case .Fiber_Root:
		fiber_finished(m, st, v)
	}
}

@(private)
build_record :: proc(spread: ^Record_V, fields: []syntax.Field_Init, vals: []Value) -> ^Record_V {
	names: [dynamic]string
	out: [dynamic]Value
	if spread != nil {
		for n, i in spread.names {
			append(&names, n)
			append(&out, spread.vals[i])
		}
	}
	for fi, i in fields {
		found := false
		for n, j in names {
			if n == fi.name {
				out[j] = vals[i]
				found = true
				break
			}
		}
		if !found {
			append(&names, fi.name)
			append(&out, vals[i])
		}
	}
	// canonical order: sorted by name
	idx := make([]int, len(names), context.temp_allocator)
	for i in 0 ..< len(idx) do idx[i] = i
	for i in 1 ..< len(idx) {
		j := i
		for j > 0 && names[idx[j - 1]] > names[idx[j]] {
			idx[j - 1], idx[j] = idx[j], idx[j - 1]
			j -= 1
		}
	}
	r := new(Record_V)
	r.names = make([]string, len(names))
	r.vals = make([]Value, len(names))
	for p, i in idx {
		r.names[i] = names[p]
		r.vals[i] = out[p]
	}
	return r
}

// ---------------------------------------------------------------- calls

@(private)
dispatch_call :: proc(m: ^Machine, st: ^State, e: ^syntax.Expr, ce: ^syntax.Call_E, args: []Value, callee: Value, env: ^Env, k: ^Frame) {
	if ce.kind == .Global && ce.target == "ensure" && len(args) == 2 {
		// `ensure(cleanup, body)`: the body runs above a Cleanup frame
		apply_value(m, st, e, args[1], nil, env, push(k, Frame{kind = .Cleanup, env = env, expr = e, val = args[0]}))
		return
	}
	switch ce.kind {
	case .Ability:
		// dispatch on the receiver's type (spec §3.8)
		key := fmt.tprintf("%s.%s", runtime_head(m, args[0]), ce.target)
		decl, ok := m.fns[key]
		if !ok {
			fail(m, "Z0917", e.span, "no `%s` for `%s`", ce.target, show(args[0]))
			return
		}
		call_decl(m, st, decl, args, env.caps, k, e, env)
	case .Global:
		decl, ok := m.fns[ce.target]
		if !ok {
			fail(m, "Z0911", e.span, "internal: unknown function `%s`", ce.target)
			return
		}
		// A direct call: the callee receives the caller's capabilities.
		call_decl(m, st, decl, args, env.caps, k, e, env)
	case .Ctor:
		c := new(Ctor_V)
		c.name = ce.target
		c.args = args
		st.k = k
		ret(st, c)
	case .Builtin:
		v, ok := call_builtin(m, ce.target, args, e.span)
		if ok {
			st.k = k
			ret(st, v)
		}
	case .Op:
		perform(m, st, e, ce.effect, ce.op, args, env, k)
	case .Value, .Unresolved, .Resume:
		apply_value(m, st, e, callee, args, env, k)
	}
}

@(private)
call_decl :: proc(m: ^Machine, st: ^State, decl: ^syntax.Fn_Decl, args: []Value, caps: ^Caps, k: ^Frame, site: ^syntax.Expr, caller: ^Env) {
	fenv := new_env(m, m.globals, caps, len(decl.params))
	fenv.file = m.file_of[decl]
	fenv.caller = caller
	fenv.fn_name = decl.owner != "" ? fmt.tprintf("%s.%s", decl.owner, decl.name) : decl.name
	if site != nil do fenv.call_span = site.span
	for p, i in decl.params do env_define(fenv, p.name, args[i])
	syntax.ensure_body(decl) // a prelude body not parsed yet (register 163)
	go(st, decl.body, fenv, k)
}

@(private)
apply_value :: proc(m: ^Machine, st: ^State, e: ^syntax.Expr, f: Value, args: []Value, env: ^Env, k: ^Frame) {
	switch fv in f {
	case ^Closure_V:
		switch fv.kind {
		case .Lambda:
			// captured capabilities, plus latent effects supplied by this caller
			caps := fv.caps
			for label in fv.lambda.latent {
				if inst := lookup_cap(env.caps, label); inst != nil do caps = push_cap(caps, label, inst)
			}
			lenv := new_env(m, fv.env, caps, len(fv.lambda.params))
			lenv.caller = env // the dynamic caller, for stack traces
			if e != nil do lenv.call_span = e.span
			if k != nil && k.kind == .Fiber_Root do lenv.fiber_root = true
			for p, i in fv.lambda.params do env_define(lenv, p.name, i < len(args) ? args[i] : Unit_V{})
			go(st, fv.lambda.body, lenv, k)
		case .Global:
			call_decl(m, st, fv.decl, args, fv.caps, k, e, env)
		case .Builtin:
			v, ok := call_builtin(m, fv.name, args, e.span)
			if ok {
				st.k = k
				ret(st, v)
			}
		case .Ctor:
			c := new(Ctor_V)
			c.name = fv.name
			c.args = args
			st.k = k
			ret(st, c)
		case .Op:
			fail(m, "Z0911", e.span, "internal: op closure")
		}
	case ^Cont_V:
		resume(m, st, fv, len(args) > 0 ? args[0] : Unit_V{}, k)
	case Unit_V, i64, f64, bool, string, ^List_V, ^Record_V, ^Ctor_V, ^Ref_V, ^Fiber_T, ^Chan_T:
		fail(m, "Z0911", e.span, "internal: calling a non-function value `%s`", show(f))
	}
}

// ---------------------------------------------------------------- effects

// After a defect: the cleanups of the failing continuation (innermost first), then those of
// every suspended fiber. The first defect is the one reported.
cleanup_after_defect :: proc(m: ^Machine, k: ^Frame) {
	d := m.defect
	m.defect = nil
	for f := k; f != nil; f = f.next {
		if f.kind == .Cleanup && f.val != nil {
			cl := f.val
			f.val = nil
			run_cleanup_value(m, cl)
			m.defect = nil
		}
	}
	for fb in m.sched.live {
		c := fb.cont
		if c == nil do continue
		for &f in c.frames {
			if f.kind == .Cleanup && f.val != nil {
				cl := f.val
				f.val = nil
				run_cleanup_value(m, cl)
				m.defect = nil
			}
		}
	}
	m.defect = d
}

// Calls a function value to completion (a nested run).
call_value_sync :: proc(m: ^Machine, f: Value, args: []Value) -> (Value, bool) {
	fv, ok := f.(^Closure_V)
	if !ok do return nil, false
	#partial switch fv.kind {
	case .Lambda:
		lenv := new_env(m, fv.env, fv.caps, len(fv.lambda.params))
		for p, i in fv.lambda.params do env_define(lenv, p.name, i < len(args) ? args[i] : Unit_V{})
		return run(m, fv.lambda.body, lenv, nil)
	case .Global:
		fenv := new_env(m, m.globals, fv.caps, len(fv.decl.params))
		fenv.file = m.file_of[fv.decl]
		for p, i in fv.decl.params do env_define(fenv, p.name, i < len(args) ? args[i] : Unit_V{})
		syntax.ensure_body(fv.decl) // a prelude body not parsed yet (register 163)
		return run(m, fv.decl.body, fenv, nil)
	}
	return nil, false
}

// Runs an `ensure` cleanup to completion (a nested run; it may not wait).
run_cleanup_value :: proc(m: ^Machine, cl: Value) {
	fv, ok := cl.(^Closure_V)
	if !ok do return
	#partial switch fv.kind {
	case .Lambda:
		run(m, fv.lambda.body, new_env(m, fv.env, fv.caps, 0), nil)
	case .Global:
		syntax.ensure_body(fv.decl) // a prelude body not parsed yet (register 163)
		run(m, fv.decl.body, new_env(m, m.globals, fv.caps, 0), nil)
	}
}

// Runs the cleanups of Cleanup frames from `k` up to (not including) `stop`, innermost first.
run_cleanups_between :: proc(m: ^Machine, k: ^Frame, stop: ^Frame) {
	for f := k; f != nil && f != stop; f = f.next {
		if f.kind == .Cleanup && f.val != nil {
			cl := f.val
			f.val = nil
			run_cleanup_value(m, cl)
			if m.defect != nil do return
		}
	}
}

// Tries match arms from `from` on: the first whose pattern matches (and guard holds) runs.
@(private)
try_arms :: proc(m: ^Machine, st: ^State, e: ^syntax.Expr, v: Value, from: int, env: ^Env, k: ^Frame) {
	me := e.v.(syntax.Match_E)
	for i in from ..< len(me.arms) {
		arm := me.arms[i]
		aenv := new_env(m, env, env.caps, 2)
		if match_pattern(arm.pat, v, aenv) {
			if arm.guard != nil {
				go(st, arm.guard, aenv, push(k, Frame{kind = .Guard, env = aenv, expr = e, idx = i, val = v}))
				return
			}
			go(st, arm.body, aenv, k)
			return
		}
	}
	fail(m, "Z0909", e.span, "no match arm matched `%s` (a value from an older code generation?)", show(v))
}

// Builds the named handler instances (parameters bound), then runs their initializations.
@(private)
prepare_install :: proc(m: ^Machine, st: ^State, e: ^syntax.Expr, he: ^syntax.Handle_E, args: []Value, env: ^Env, k: ^Frame) {
	ins := new(Install)
	arg_i := 0
	for item in he.items {
		ref, ok := item.(syntax.Handler_Ref)
		if !ok do continue
		hd := m.handlers[ref.name]
		inst := new(Instance)
		inst.effect = hd.effect.v.(syntax.Named_T).name
		inst.name, inst.site, inst.site_file = ref.name, e.span, env.file
		henv := new_env(m, m.globals, nil)
		henv.file = m.file_of[hd]
		for p in hd.params {
			env_define(henv, p.name, args[arg_i])
			arg_i += 1
		}
		inst.env = henv
		for cl in hd.clauses {
			if cl.op == "value" do inst.value_clause = cl // `value` is reserved: never an op
			else {
				list := inst.clauses[cl.op]
				append(&list, cl)
				inst.clauses[cl.op] = list
			}
		}
		append(&ins.named, inst)
		append(&ins.decls, hd)
	}
	continue_install(m, st, e, he, ins, 0, env, k)
}

// Runs the next initialization (with the handle site's capabilities), or installs.
@(private)
continue_install :: proc(m: ^Machine, st: ^State, e: ^syntax.Expr, he: ^syntax.Handle_E, ins: ^Install, from: int, env: ^Env, k: ^Frame) {
	for i in from ..< len(ins.named) {
		hd := ins.decls[i]
		if hd.init_expr == nil do continue
		ienv := new_env(m, ins.named[i].env, env.caps)
		go(st, hd.init_expr, ienv, push(k, Frame{kind = .Handle_Init, env = env, expr = e, idx = i, install = ins}))
		return
	}
	install_handlers(m, st, e, he, ins.named[:], env, k)
}

@(private)
install_handlers :: proc(m: ^Machine, st: ^State, e: ^syntax.Expr, he: ^syntax.Handle_E, named: []^Instance, env: ^Env, k: ^Frame) {
	insts: [dynamic]^Instance
	named_i := 0
	inline: map[string]^Instance
	value_clause: ^syntax.Clause
	for item in he.items {
		switch it in item {
		case syntax.Handler_Ref:
			append(&insts, named[named_i])
			named_i += 1
		case syntax.Handler_Val:
			// a record of closures, one per operation; they keep their captured capabilities
			inst := new(Instance)
			inst.effect = it.effect
			inst.env = env
			if rec, ok := eval_ident(m, it.value, &it.value.v.(syntax.Ident_E), env).(^Record_V); ok {
				for name in rec.names {
					if fv, has := record_get(rec, name); has do inst.fns[name] = fv
				}
			}
			append(&insts, inst)
		case ^syntax.Clause:
			if it.effect == "" {
				value_clause = it
				continue
			}
			inst, ok := inline[it.effect]
			if !ok {
				inst = new(Instance)
				inst.effect = it.effect
				inst.env = env
				inst.site, inst.site_file = e.span, env.file
				inline[it.effect] = inst
				append(&insts, inst)
			}
			list := inst.clauses[it.op]
			append(&list, it)
			inst.clauses[it.op] = list
		}
	}
	// capabilities: the body sees all instances; each instance's clauses see the outer
	// context plus its siblings (dependency wiring), never itself (deep handlers).
	body_caps := env.caps
	for inst in insts do body_caps = push_cap(body_caps, inst.effect, inst)
	for inst in insts {
		caps := env.caps
		for other in insts do if other != inst do caps = push_cap(caps, other.effect, other)
		inst.clause_caps = caps
	}
	// An inline `value` clause gets its own innermost prompt: it transforms normal results
	// only, and runs in the handle-site environment.
	if value_clause != nil {
		vi := new(Instance)
		vi.env = env
		vi.clause_caps = env.caps
		vi.value_clause = value_clause
		inject_at(&insts, 0, vi)
	}
	// prompts: outermost first, so insts[0] (carrying the value clause) is innermost
	kk := k
	for i := len(insts) - 1; i >= 0; i -= 1 {
		kk = push(kk, Frame{kind = .Prompt, inst = insts[i], expr = e, idx = int(m.serial)})
	}
	benv := new_env(m, env, body_caps)
	go(st, he.body, benv, kk)
}

@(private)
perform :: proc(m: ^Machine, st: ^State, e: ^syntax.Expr, effect, op: string, args: []Value, env: ^Env, k: ^Frame) {
	perform_caps(m, st, e, effect, op, args, env.caps, k)
}

// The runtime type head of a value, matching the checker's `type_head`.
runtime_head :: proc(m: ^Machine, v: Value) -> string {
	switch x in v {
	case Unit_V:      return "Unit"
	case i64:         return "Int"
	case f64:         return "Float"
	case bool:        return "Bool"
	case string:      return "String"
	case ^List_V:     return "List"
	case ^Record_V:   return "{record}"
	case ^Ctor_V:     return m.ctor_types[x.name]
	case ^Closure_V:  return "fn"
	case ^Cont_V:     return "fn"
	case ^Ref_V:      return "Ref"
	case ^Fiber_T:    return "Fiber"
	case ^Chan_T:     return "Channel"
	}
	return ""
}

@(private)
clause_matches :: proc(m: ^Machine, cl: ^syntax.Clause, args: []Value, cenv: ^Env) -> bool {
	for p, i in cl.params {
		if i >= len(args) do return false
		if i < len(cl.heads) && cl.heads[i] != "" {
			h := runtime_head(m, args[i])
			// record types are structural: a record value fits a record error type
			if h != cl.heads[i] && !(h == "{record}" && !is_variant_type(m, cl.heads[i])) do return false
		}
		pat: ^syntax.Pattern = i < len(cl.pats) ? cl.pats[i] : nil
		if pat == nil {
			env_define(cenv, p.name, args[i])
		} else if !match_pattern(pat, args[i], cenv) {
			return false
		} else if _, isb := pat.v.(syntax.Bind_P); !isb {
			env_define(cenv, p.name, args[i])
		}
	}
	return true
}

@(private)
is_variant_type :: proc(m: ^Machine, name: string) -> bool {
	switch name {
	case "Int", "Float", "Bool", "String", "Unit", "List", "fn": return true
	}
	for _, t in m.ctor_types do if t == name do return true
	return false
}

@(private)
perform_caps :: proc(m: ^Machine, st: ^State, e: ^syntax.Expr, effect, op: string, args: []Value, caps: ^Caps, k: ^Frame) {
	inst := lookup_cap(caps, effect)
	if inst == nil {
		if effect == "Fail" && len(args) == 1 {
			if c, isc := args[0].(^Ctor_V); isc {
				switch c.name {
				case "ArgsError.HelpRequested":
					strings.write_string(&m.out, c.args[0].(string))
					fail(m, "exit", e.span, "0")
					return
				case "ArgsError.BadArgs":
					native.stderr_write(fmt.tprintf("error: %s\n\n%s", c.args[0].(string), c.args[1].(string)), false)
					fail(m, "exit", e.span, "2")
					return
				}
			}
			fail(m, "error", e.span, "%s", show(args[0])) // raised out of `main` (spec §20.1)
			return
		}
		fail(m, "Z0907", e.span, "`%s.%s` performed with no handler in scope", effect, op)
		return
	}
	if inst.native && (effect == "Async" || effect == "Spawn") {
		native_async(m, st, e, op, args, k, caps)
		return
	}
	if fn, isv := inst.fns[op]; isv {
		apply_value(m, st, e, fn, args, inst.clause_caps != nil ? new_env(m, m.globals, inst.clause_caps) : m.globals, k)
		return
	}
	if inst.native {
		v, ok := native_op(m, effect, op, args, e.span)
		if !ok do return
		if effect == "Fs" && fs_yields(m, op, k) {
			// the VM hands this to a helper thread and requeues the fiber as if it had yielded
			// (zvm/sched.odin, fs_offload): the same scheduling point here, done synchronously
			m.sched.current.resume_val = v
			suspend(m, st, k, .Ready, e.span)
			return
		}
		st.k = k
		ret(st, v)
		return
	}
	cl: ^syntax.Clause
	cenv: ^Env
	for cand in inst.clauses[op] {
		env := new_env(m, inst.env, inst.clause_caps)
		if clause_matches(m, cand, args, env) {
			cl = cand
			cenv = env
			break
		}
	}
	if cl == nil {
		// no clause matched: forward to the next handler outward (refutable clauses, §4.3)
		perform_caps(m, st, e, effect, op, args, inst.clause_caps, k)
		return
	}
	// for traces: the clause runs as `Effect.op`, called from the perform site, by this handler
	cenv.caller, cenv.call_span = m.cur_env, e.span
	cenv.fn_name = fmt.tprintf("%s.%s", effect, op)
	cenv.handled_by = inst
	if inst.env != nil do cenv.file = inst.env.file
	if cl.resume == "" && !cl.abortive {
		// tail-resumptive: runs like a call and returns to the perform site
		go(st, cl.body, cenv, k)
		return
	}
	// find the prompt of this instance
	prompt: ^Frame
	for f := k; f != nil; f = f.next {
		if f.kind == .Prompt && f.inst == inst {
			prompt = f
			break
		}
	}
	if prompt == nil {
		fail(m, "Z0907", e.span, "`%s.%s` was performed after its handler finished (a control effect escaped its `handle`)", effect, op)
		return
	}
	scopes_unwound(m, k, prompt)
	if cl.abortive {
		// the frames above the prompt are left for good: their cleanups run, innermost first
		run_cleanups_between(m, k, prompt)
		if m.defect != nil do return
		go(st, cl.body, cenv, prompt.next)
		return
	}
	cont := capture(m, k, prompt)
	env_define(cenv, cl.resume, cont)
	go(st, cl.body, cenv, prompt.next)
}

// Freezes frames from `k` down to and including `prompt`. A one-shot capture (a suspended
// fiber) shares its environments: it resumes exactly once, so assignments made before and
// after the suspension must reach the same variables, as the VM's fibers do (sched.odin).
@(private)
capture :: proc(m: ^Machine, k: ^Frame, prompt: ^Frame, one_shot := false) -> ^Cont_V {
	frames: [dynamic]Frame
	for f := k; f != nil; f = f.next {
		append(&frames, f^)
		if f == prompt do break
	}
	c := new(Cont_V)
	c.serial = one_shot ? max(u64) : u64(prompt.idx)
	// snapshot young environments so later mutation by the running clause can't leak in
	memo := make(map[^Env]^Env)
	for &f in frames {
		f.env = copy_env(m, f.env, c.serial, &memo)
		if f.vals != nil do f.vals = slice.clone(f.vals)
	}
	c.frames = frames[:]
	return c
}

@(private)
copy_env :: proc(m: ^Machine, e: ^Env, serial: u64, memo: ^map[^Env]^Env) -> ^Env {
	if e == nil || e.serial <= serial do return e
	if n, ok := memo[e]; ok do return n
	n := new(Env)
	memo[e] = n
	m.serial += 1
	n.serial = m.serial
	n.caps = e.caps
	n.parent = copy_env(m, e.parent, serial, memo)
	n.names = slice.clone_to_dynamic(e.names[:])
	n.vals = slice.clone_to_dynamic(e.vals[:])
	return n
}

// Thaws a fresh copy of the continuation on top of `k` and delivers `v` to it.
@(private)
resume :: proc(m: ^Machine, st: ^State, c: ^Cont_V, v: Value, k: ^Frame) {
	c.resumed = true
	st.k = thaw(m, c, k)
	ret(st, v)
}

// Thaws a fresh copy of the continuation's frames on top of `k`; returns the new top.
thaw :: proc(m: ^Machine, c: ^Cont_V, k: ^Frame) -> ^Frame {
	memo := make(map[^Env]^Env)
	top := k
	for i := len(c.frames) - 1; i >= 0; i -= 1 {
		f := c.frames[i]
		f.env = copy_env(m, f.env, c.serial, &memo)
		if f.vals != nil do f.vals = slice.clone(f.vals)
		f.next = top
		if f.kind == .Prompt do f.idx = int(m.serial) // re-installed prompt: younger serial
		n := new(Frame)
		n^ = f
		top = n
	}
	return top
}

// ---------------------------------------------------------------- patterns

match_pattern :: proc(p: ^syntax.Pattern, v: Value, env: ^Env) -> bool {
	switch pv in p.v {
	case syntax.Wild_P:
		return true
	case syntax.Bind_P:
		env_define(env, pv.name, v)
		return true
	case syntax.Int_P:
		x, ok := v.(i64)
		return ok && x == pv.value
	case syntax.Str_P:
		x, ok := v.(string)
		return ok && x == pv.value
	case syntax.Bool_P:
		x, ok := v.(bool)
		return ok && x == pv.value
	case syntax.Unit_P:
		return true
	case syntax.Ctor_P:
		c, ok := v.(^Ctor_V)
		if !ok || c.name != pv.name do return false
		for a, i in pv.args {
			if i >= len(c.args) || !match_pattern(a, c.args[i], env) do return false
		}
		return true
	case syntax.Record_P:
		r, ok := v.(^Record_V)
		if !ok do return false
		for f in pv.fields {
			fv, found := record_get(r, f.name)
			if !found || !match_pattern(f.pat, fv, env) do return false
		}
		return true
	case syntax.Or_P:
		for a in pv.alts do if match_pattern(a, v, env) do return true
		return false
	case syntax.List_P:
		l, ok := v.(^List_V)
		if !ok do return false
		if pv.rest == nil && len(l.items) != len(pv.elems) do return false
		if len(l.items) < len(pv.elems) do return false
		for x, i in pv.elems do if !match_pattern(x, l.items[i], env) do return false
		if pv.rest != nil {
			rest := new(List_V)
			rest.items = l.items[len(pv.elems):]
			return match_pattern(pv.rest, rest, env)
		}
		return true
	}
	return false
}

// ---------------------------------------------------------------- operators

@(private)
binary_op :: proc(m: ^Machine, op: syntax.Tok, a, b: Value, span: diag.Span) -> (Value, bool) {
	#partial switch op {
	case .Eq:  return values_equal(a, b), true
	case .Neq: return !values_equal(a, b), true
	case .Lt:  return compare(a, b) < 0, true
	case .Le:  return compare(a, b) <= 0, true
	case .Gt:  return compare(a, b) > 0, true
	case .Ge:  return compare(a, b) >= 0, true
	case .PlusPlus:
		if x, ok := a.(string); ok do return strings.concatenate({x, b.(string)}), true
		la := a.(^List_V)
		lb := b.(^List_V)
		l := new(List_V)
		items := make([]Value, len(la.items) + len(lb.items))
		copy(items, la.items)
		copy(items[len(la.items):], lb.items)
		l.items = items
		return l, true
	case .PlusWrap:  return a.(i64) + b.(i64), true
	case .MinusWrap: return a.(i64) - b.(i64), true
	case .StarWrap:  return a.(i64) * b.(i64), true
	case .Amp:       return a.(i64) & b.(i64), true
	case .Pipe:      return a.(i64) | b.(i64), true
	case .Caret:     return a.(i64) ~ b.(i64), true
	case .Shl, .Shr, .Ushr:
		x, k := a.(i64), b.(i64)
		if k < 0 || k >= 64 {
			fail(m, "Z0922", span, "shift by %d (the amount must be 0 to 63)", k)
			return nil, false
		}
		#partial switch op {
		case .Shl: return x << u64(k), true
		case .Shr: return x >> u64(k), true
		}
		return i64(u64(x) >> u64(k)), true
	}
	if x, ok := a.(i64); ok {
		y := b.(i64)
		#partial switch op {
		case .Plus:
			r, of := intrinsics.overflow_add(x, y)
			if of {fail(m, "Z0901", span, "integer overflow: %d + %d", x, y); return nil, false}
			return r, true
		case .Minus:
			r, of := intrinsics.overflow_sub(x, y)
			if of {fail(m, "Z0901", span, "integer overflow: %d - %d", x, y); return nil, false}
			return r, true
		case .Star:
			r, of := intrinsics.overflow_mul(x, y)
			if of {fail(m, "Z0901", span, "integer overflow: %d * %d", x, y); return nil, false}
			return r, true
		case .Slash, .Percent:
			if y == 0 {fail(m, "Z0902", span, "division by zero"); return nil, false}
			if x == min(i64) && y == -1 {fail(m, "Z0901", span, "integer overflow: %d / -1", x); return nil, false}
			return op == .Slash ? x / y : x % y, true
		}
	}
	x := a.(f64)
	y := b.(f64)
	#partial switch op {
	case .Plus:    return x + y, true
	case .Minus:   return x - y, true
	case .Star:    return x * y, true
	case .Slash:   return x / y, true
	case .Percent: return math.mod(x, y), true
	}
	fail(m, "Z0911", span, "internal: unknown operator")
	return nil, false
}

// The ability method an arithmetic operator calls on a type other than `Int` and `Float`.
@(private)
arith_method :: proc(op: syntax.Tok) -> string {
	#partial switch op {
	case .Plus:    return "add"
	case .Minus:   return "sub"
	case .Star:    return "mul"
	case .Slash:   return "div"
	case .Percent: return "rem"
	}
	return ""
}

// Generic arithmetic reaching a value of a type with the operator method: call `T.method`.
@(private)
arith_dispatch :: proc(m: ^Machine, st: ^State, e: ^syntax.Expr, method: string, args: []Value, env: ^Env, k: ^Frame) {
	key := fmt.tprintf("%s.%s", runtime_head(m, args[0]), method)
	decl, ok := m.fns[key]
	if !ok {
		fail(m, "Z0917", e.span, "no `%s` for `%s`", method, show(args[0]))
		return
	}
	owned := make([]Value, len(args))
	copy(owned, args)
	call_decl(m, st, decl, owned, env.caps, k, e, env)
}
