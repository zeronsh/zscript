package check

import "../diag"
import "../syntax"
import "core:fmt"
import "core:strings"

// Linearity, stage 1 (spec §5.5, §6.5): resources have one owner and close themselves.
//
// A type is *affine* when it is a native resource (`File`) or contains one; such values are
// tracked here, after each SCC is inferred and generalized. Values whose type is a generic
// variable are tracked too, because the variable might become a resource.
//
//  * Ownership. A `let`, a parameter the function consumes (a *sink*) and a binder that
//    destructures an owned value own their value. Pattern binders of a borrowed value,
//    lambda parameters and handler clause parameters borrow theirs.
//  * Moves. Returning, storing (constructor, record, list), binding to another name and
//    passing to a sink parameter move a value. Everything else lends it: method calls,
//    reads, `show`, comparisons. A parameter is a sink exactly when the function moves it on
//    some path (inferred per SCC, to a fixpoint).
//  * Errors (concrete resource types): use after move (Z0447); moving a lent, captured or
//    field value (Z0448); passing a resource where it would be copied or dropped (Z0449);
//    a resource that is never closed because nothing owns it (Z0450); reassigning a live
//    resource (Z0451).
//  * Generic code. The same situations on a value of type `a` add the hidden constraint
//    `a: $Unrestricted` to the function (an ability constraint, §3.8), which is checked where
//    `a` becomes concrete: a generic function that copies or drops its argument can't take
//    a `File`.
//  * Closing. An owned resource not moved on every path is closed where its scope ends, on
//    every exit path: the checker rewrites `f = open(); rest` to
//    `f = open(); ensure(() => resource_close(f)) do rest end` (with a drop flag when only
//    some paths move it) and re-infers the SCC, so both engines get the same code.
//
// Boundaries, documented in docs/status.md: moving out of a field or out of a borrowed
// pattern is not supported (whole values move); handlers can't own resources yet; values
// captured by first-class closures are checked after the escape pass, for concrete types.

RESOURCE_TYPES := [?]string{"File", "Child", "Socket", "Listener", "UdpSocket", "HttpStream", "TempDir", "TempFile", "Watcher", "Module"}
UNRESTRICTED :: "$Unrestricted"

Kind_Sum :: struct {
	affine: bool,
	params: u64, // the type is affine when any of these type parameters is
}

Lin :: struct {
	affine: bool,             // a resource whatever the variables become
	vars:   [dynamic]Type_Id, // variables that would make it one
}

@(private)
tracked :: proc(l: Lin) -> bool {
	return l.affine || len(l.vars) > 0
}

is_resource_type :: proc(c: ^Checker, name: string) -> bool {
	// a type with its own `fn T.close(x)` is a resource: its owner's scope ends with that call
	if user_close(c, name) != "" do return true
	return is_native_resource(c, name)
}

// A handle the runtime makes (`File`, `Socket`, …): a program can't build or take one apart.
is_native_resource :: proc(c: ^Checker, name: string) -> bool {
	for r in RESOURCE_TYPES {
		if r != name do continue
		ti, ok := c.types[name]
		if !ok || len(ti.ctors) == 0 do return false
		return c.ctors[fmt.tprintf("%s.%s", name, ti.ctors[0])].file == 0 // native: the prelude's
	}
	return false
}

@(private)
type_summary :: proc(c: ^Checker, name: string) -> Kind_Sum {
	if ks, ok := c.kind_sums[name]; ok do return ks
	ks: Kind_Sum
	if is_resource_type(c, name) {
		ks.affine = true
		c.kind_sums[name] = ks
		return ks
	}
	ti, ok := c.types[name]
	if !ok {
		// built-in containers (`List`, `Ref`, `Channel`, internal tuples): every argument counts
		ks.params = ~u64(0)
		c.kind_sums[name] = ks
		return ks
	}
	c.kind_sums[name] = ks // provisional, for recursive types
	pidx := make(map[Type_Id]int, 4, context.temp_allocator)
	for p, i in ti.params do pidx[resolve(&c.s, p)] = i
	if ti.is_record || ti.is_alias {
		if ti.record != 0 do sum_into(c, ti.record, pidx, &ks, 0)
	} else {
		for cn in ti.ctors {
			ci := c.ctors[fmt.tprintf("%s.%s", name, cn)]
			n := c.s.nodes[resolve(&c.s, ci.scheme)]
			if n.kind == .Fun do for f in n.args do sum_into(c, f, pidx, &ks, 0)
		}
	}
	c.kind_sums[name] = ks
	return ks
}

@(private)
sum_into :: proc(c: ^Checker, t: Type_Id, pidx: map[Type_Id]int, ks: ^Kind_Sum, depth: int) {
	if depth > 24 do return
	r := resolve(&c.s, t)
	nd := c.s.nodes[r]
	#partial switch nd.kind {
	case .Var:
		if i, ok := pidx[r]; ok && i < 64 do ks.params |= 1 << u64(i)
	case .Con:
		sub := type_summary(c, nd.name)
		if sub.affine do ks.affine = true
		for a, i in nd.args do if i < 64 && sub.params & (1 << u64(i)) != 0 do sum_into(c, a, pidx, ks, depth + 1)
	case .Record:
		row := resolve(&c.s, nd.a)
		for c.s.nodes[row].kind == .Row_Ext {
			sum_into(c, c.s.nodes[row].a, pidx, ks, depth + 1)
			row = resolve(&c.s, c.s.nodes[row].b)
		}
	}
}

lin_of :: proc(c: ^Checker, t: Type_Id) -> Lin {
	l := Lin{vars = make([dynamic]Type_Id, context.temp_allocator)}
	if t != 0 do lin_walk(c, t, &l, 0)
	return l
}

@(private)
lin_walk :: proc(c: ^Checker, t: Type_Id, l: ^Lin, depth: int) {
	if depth > 24 do return
	r := resolve(&c.s, t)
	nd := c.s.nodes[r]
	#partial switch nd.kind {
	case .Var:
		if nd.is_row do return
		for v in l.vars do if v == r do return
		append(&l.vars, r)
	case .Con:
		ks := type_summary(c, nd.name)
		if ks.affine {
			l.affine = true
			return
		}
		for a, i in nd.args do if i < 64 && ks.params & (1 << u64(i)) != 0 do lin_walk(c, a, l, depth + 1)
	case .Record:
		row := resolve(&c.s, nd.a)
		for c.s.nodes[row].kind == .Row_Ext {
			lin_walk(c, c.s.nodes[row].a, l, depth + 1)
			row = resolve(&c.s, c.s.nodes[row].b)
		}
	}
}

// ---------------------------------------------------------------- the move checker

@(private)
Use :: enum u8 {
	Borrow,  // lent: read, then still owned by the same owner
	Consume, // moved: a new owner takes it
	Copy,    // duplicated or dropped by its receiver: only unrestricted values may go here
}

@(private)
Moved :: enum u8 {
	No,
	Maybe,
	Yes,
}

@(private)
Track :: struct {
	name:     string,
	lin:      Lin,
	ty:       Type_Id,
	owned:    bool,
	depth:    int,
	state:    Moved,
	at:       Span,
	intro:    int, // index into Lv.intros when closing it may need code; -1 otherwise
	consumed: bool,
	param:    int, // parameter index, or -1
	lent_to:  string, // a handler's parameter: the handler whose instance borrows it
}

@(private)
Intro_Kind :: enum u8 {
	Let,
	Param,
	Arm,
}

@(private)
Intro :: struct {
	kind:  Intro_Kind,
	name:  string,
	key:   rawptr, // the Let_S, Param or Bind_P pattern: rewritten once
	block: ^syntax.Block_E,
	index: int,
	fn:    ^syntax.Fn_Decl,
	arm:   ^syntax.Arm,
	span:  Span,
	moves: [dynamic]^syntax.Expr,
	final: Moved,
	close: bool,
	ty:    Type_Id, // the value's type: a type with its own `close` gets that call
}

@(private)
Lv :: struct {
	c:           ^Checker,
	vars:        [dynamic]Track,
	depth:       int,
	intros:      [dynamic]Intro,
	report:      bool,
	decl:        string,
	unreachable: bool,
	why:         string, // describes the current Copy position for messages
	firsts:      [dynamic]First_Frame, // the enclosing closures (escape flags set by the escape pass)
	scope_bodies: [dynamic]int, // depth of each enclosing `Async.scope` body; -1: a `handle` in between
	spawning:    int,           // the next lambda is spawned into a scope whose body is at this depth
	scoped_args: int,           // walking the arguments of a `#scoped` call at this depth − 1
}

// A closure being walked. `scoped` > 0: it is spawned into the `Async.scope` whose body is at
// that depth, so it ends before that scope returns (spec §6.2) and may borrow any resource
// owned outside the body.
First_Frame :: struct {
	flag:   ^bool,
	depth:  int,
	scoped: int,
}

Resource_Capture :: struct {
	first: ^bool,
	name:  string,
	span:  Span,
	file:  int,
}

@(private)
Saved :: struct {
	states:      []Moved,
	ats:         []Span,
	unreachable: bool,
}

@(private)
save :: proc(lv: ^Lv) -> Saved {
	s := Saved{states = make([]Moved, len(lv.vars), context.temp_allocator), ats = make([]Span, len(lv.vars), context.temp_allocator), unreachable = lv.unreachable}
	for t, i in lv.vars {
		s.states[i] = t.state
		s.ats[i] = t.at
	}
	return s
}

@(private)
restore :: proc(lv: ^Lv, s: Saved) {
	for i in 0 ..< min(len(s.states), len(lv.vars)) {
		lv.vars[i].state = s.states[i]
		lv.vars[i].at = s.ats[i]
	}
	lv.unreachable = s.unreachable
}

// The state after either of two paths.
@(private)
join :: proc(a, b: Saved) -> Saved {
	if a.unreachable do return b
	if b.unreachable do return a
	out := Saved{states = make([]Moved, len(a.states), context.temp_allocator), ats = make([]Span, len(a.states), context.temp_allocator)}
	for i in 0 ..< len(a.states) {
		x, y := a.states[i], b.states[i]
		out.states[i] = x == y ? x : .Maybe
		out.ats[i] = x != .No ? a.ats[i] : b.ats[i]
	}
	return out
}

@(private)
find_track :: proc(lv: ^Lv, name: string) -> ^Track {
	for i := len(lv.vars) - 1; i >= 0; i -= 1 do if lv.vars[i].name == name do return &lv.vars[i]
	return nil
}

@(private)
lerr :: proc(lv: ^Lv, code: string, span: Span, format: string, args: ..any) -> ^diag.Diagnostic {
	if !lv.report || lv.unreachable do return nil
	return err(lv.c, code, span, format, ..args)
}

// A generic value used where only unrestricted values may go: its variables get the hidden
// constraint, checked where they become concrete.
@(private)
require_unrestricted :: proc(lv: ^Lv, vars: []Type_Id, span: Span, why: string) {
	if !lv.report do return
	for v in vars {
		append(&lv.c.constraints, Constraint{ty = v, ability = UNRESTRICTED, span = span, file = lv.c.cur_file, decl = lv.decl, why = why})
	}
}

@(private)
declare_track :: proc(lv: ^Lv, name: string, ty: Type_Id, owned: bool, intro: Intro) -> ^Track {
	l := lin_of(lv.c, ty)
	if !tracked(l) do return nil
	t := Track{name = name, lin = l, ty = ty, owned = owned, depth = lv.depth, intro = -1, param = -1}
	if owned && l.affine && !(intro.key in lv.c.closed_intros) {
		in_ := intro
		in_.ty = ty
		in_.moves = make([dynamic]^syntax.Expr, context.temp_allocator)
		append(&lv.intros, in_)
		t.intro = len(lv.intros) - 1
	}
	append(&lv.vars, t)
	return &lv.vars[len(lv.vars) - 1]
}

// The end of a tracked value's scope: a resource that is not moved on every path closes
// here; a generic one would be dropped.
@(private)
end_scope :: proc(lv: ^Lv, mark: int) {
	for i in mark ..< len(lv.vars) {
		t := &lv.vars[i]
		if !t.owned || t.param >= 0 do continue
		finish_track(lv, t)
	}
	resize(&lv.vars, mark)
}

@(private)
finish_track :: proc(lv: ^Lv, t: ^Track) {
	if t.state == .Yes do return
	if t.lin.affine {
		if t.intro >= 0 {
			lv.intros[t.intro].final = t.state
			lv.intros[t.intro].close = true
		}
	} else {
		require_unrestricted(lv, t.lin.vars[:], intros_span(lv, t), "drops it")
	}
}

@(private)
use_track :: proc(lv: ^Lv, e: ^syntax.Expr, t: ^Track, pos: Use) {
	if lv.unreachable do return
	if t.state != .No {
		if t.lin.affine {
			d := lerr(lv, "Z0447", e.span, "`%s` was moved%s, so it can't be used here", t.name, t.state == .Maybe ? " on some paths" : "")
			if d != nil {
				diag.with_label(d, t.at, "moved here")
				diag.with_help(d, "a resource has one owner; use it before passing it on, or lend it to a function that doesn't keep it")
			}
		} else {
			require_unrestricted(lv, t.lin.vars[:], e.span, "uses it after moving it")
		}
		return
	}
	if t.depth < lv.depth && t.lin.affine && lv.report && pos != .Consume {
		// captured: fine for a block, an error for any closure between the owner and here that
		// outlives the owner (one spawned into an `Async.scope` inside the owner's scope doesn't)
		for fr in lv.firsts {
			if fr.depth <= t.depth do continue
			if fr.scoped > t.depth do continue
			append(&lv.c.resource_captures, Resource_Capture{first = fr.flag, name = t.name, span = e.span, file = lv.c.cur_file})
		}
	}
	switch pos {
	case .Borrow:
	case .Copy:
		if t.lin.affine {
			d := lerr(lv, "Z0449", e.span, "`%s` is a resource (`%s`), and %s", t.name, type_string(&lv.c.s, t.ty), lv.why)
			if d != nil do diag.with_help(d, "resources can't be copied or dropped; keep it with its owner and pass what you read from it")
		} else {
			require_unrestricted(lv, t.lin.vars[:], e.span, lv.why)
		}
	case .Consume:
		if t.lent_to != "" && t.lin.affine {
			d := lerr(lv, "Z0448", e.span, "`%s` is lent to the `%s` instance while its `handle` runs, so a clause can't move or close it", t.name, t.lent_to)
			if d != nil do diag.with_help(d, "the code that installs the handler owns it: it closes when the `handle` ends (pass `File.create(path)` in place to let the `handle` own it)")
			return
		}
		if t.depth < lv.depth {
			if t.lin.affine {
				d := lerr(lv, "Z0448", e.span, "`%s` is captured by this block, which may run more than once, so it can't be moved out of it", t.name)
				if d != nil do diag.with_help(d, "use it inside the block, and move it after the block, in the scope that owns it")
			} else {
				require_unrestricted(lv, t.lin.vars[:], e.span, "moves it out of a block")
			}
			return
		}
		if !t.owned {
			if t.lin.affine {
				d := lerr(lv, "Z0448", e.span, "`%s` is lent here, not owned, so it can't be moved", t.name)
				if d != nil do diag.with_help(d, "only the owner of a resource (the scope that opened it, or a function it was moved to) can move or close it")
			} else {
				require_unrestricted(lv, t.lin.vars[:], e.span, "moves a value it only borrows")
			}
			return
		}
		t.state = .Yes
		t.at = e.span
		t.consumed = true
		if t.intro >= 0 && lv.report do append(&lv.intros[t.intro].moves, e)
	}
}

// A value made here and not kept: a resource that nothing will close.
@(private)
drop_temp :: proc(lv: ^Lv, e: ^syntax.Expr) {
	l := lin_of(lv.c, e.ty)
	if !tracked(l) do return
	if l.affine {
		d := lerr(lv, "Z0450", e.span, "this `%s` is never closed: nothing owns it", type_string(&lv.c.s, e.ty))
		if d != nil {
			text := expr_text(lv.c, e)
			if len(text) > 60 || strings.contains_rune(text, '\n') do text = "…"
			name := strings.to_lower(type_string(&lv.c.s, e.ty), context.temp_allocator)
			if i := strings.index_any(name, "<[ "); i > 0 do name = name[:i]
			diag.with_help(d, fmt.tprintf("bind it to a name so its scope closes it: `%s = %s`, then use `%s`", name, text, name))
		}
	} else {
		require_unrestricted(lv, l.vars[:], e.span, "drops it")
	}
}

@(private)
is_temp :: proc(e: ^syntax.Expr) -> bool {
	#partial switch v in e.v {
	case syntax.Call_E, syntax.List_E, syntax.Record_E, syntax.Binary_E:
		return true
	}
	return false
}

@(private)
walk_lin :: proc(lv: ^Lv, e: ^syntax.Expr, pos: Use) {
	if e == nil do return
	c := lv.c
	switch &v in e.v {
	case syntax.Int_E, syntax.Float_E, syntax.Str_E, syntax.Bool_E, syntax.Unit_E, syntax.Hole_E:
	case syntax.Ident_E:
		if v.res == .Local {
			if t := find_track(lv, v.name); t != nil do use_track(lv, e, t, pos)
		}
		return
	case syntax.Interp_E:
		for p in v.parts do walk_lin(lv, p, .Borrow)
	case syntax.List_E:
		for x in v.elems do walk_lin(lv, x, .Consume)
	case syntax.Record_E:
		walk_lin(lv, v.spread, .Consume)
		for f in v.fields do walk_lin(lv, f.value, .Consume)
	case syntax.Field_E:
		walk_lin(lv, v.object, .Borrow)
		if pos != .Borrow {
			l := lin_of(c, e.ty)
			if l.affine {
				d := lerr(lv, "Z0448", e.span, "`.%s` is a resource inside another value; it can't be moved out on its own", v.name)
				if d != nil do diag.with_help(d, "take the value apart, which moves the field to its own name: `{{ %s }} = %s` (name its other resource fields too, so they keep an owner), or lend the field: `use(%s.%s)`", v.name, expr_text(lv.c, v.object), expr_text(lv.c, v.object), v.name)
			} else if tracked(l) {
				require_unrestricted(lv, l.vars[:], e.span, "copies a field")
			}
		}
		return
	case syntax.Index_E:
		walk_lin(lv, v.object, .Borrow)
		walk_lin(lv, v.index, .Borrow)
		l := lin_of(c, e.ty)
		if l.affine {
			lerr(lv, "Z0449", e.span, "indexing copies the element, and a `%s` is a resource", type_string(&c.s, e.ty))
		} else if tracked(l) {
			require_unrestricted(lv, l.vars[:], e.span, "copies an element")
		}
		return
	case syntax.Call_E:
		walk_call(lv, e, &v)
	case syntax.Lambda_E:
		if v.closer do return
		if v.once {
			// the rest of a scope that owns a resource: its value is the `ensure` call's,
			// whose own position is checked where the call is
			walk_lin(lv, v.body, .Consume)
			return
		}
		// a block given to a `#scoped` call (directly or in a list argument) ends before the call
		// returns, like one spawned into an inner scope
		scoped := max(lv.spawning, lv.scoped_args)
		append(&lv.firsts, First_Frame{flag = &v.first, depth = lv.depth + 1, scoped = scoped})
		lv.spawning = 0
		saved_args := lv.scoped_args
		lv.scoped_args = 0 // lambdas inside this one are on their own
		walk_fn_like(lv, v.params[:], v.body)
		lv.scoped_args = saved_args
		pop(&lv.firsts)
		return
	case syntax.Binary_E:
		walk_lin(lv, v.lhs, v.op == .PlusPlus ? .Consume : .Borrow)
		walk_lin(lv, v.rhs, v.op == .PlusPlus ? .Consume : .Borrow)
	case syntax.Unary_E:
		walk_lin(lv, v.operand, .Borrow)
	case syntax.If_E:
		walk_lin(lv, v.cond, .Borrow)
		s0 := save(lv)
		walk_lin(lv, v.then_b, pos)
		s1 := save(lv)
		restore(lv, s0)
		walk_lin(lv, v.else_b, pos)
		s2 := save(lv)
		restore(lv, join(s1, s2))
		return
	case syntax.Match_E:
		walk_match(lv, e, &v, pos)
		return
	case syntax.Block_E:
		walk_block(lv, &v, pos)
		return
	case syntax.Handle_E:
		// a `handle` that may serve `Spawn` stands between its body and any enclosing scope
		serves_spawn := false
		for item in v.items {
			switch it in item {
			case ^syntax.Clause:      if it.effect == "Spawn" do serves_spawn = true
			case syntax.Handler_Ref, syntax.Handler_Val: serves_spawn = true
			}
		}
		if serves_spawn do append(&lv.scope_bodies, -1)
		walk_lin(lv, v.body, pos)
		if serves_spawn do pop(&lv.scope_bodies)
		for item in v.items {
			switch it in item {
			case syntax.Handler_Ref:
				// an instance lives only while its `handle` runs, so it borrows its arguments;
				// one computed in place is owned by the `handle` (the parser binds it first)
				for a in it.args do walk_lin(lv, a, .Borrow)
			case ^syntax.Clause:
				walk_fn_like(lv, it.params[:], it.body)
			case syntax.Handler_Val:
				walk_lin(lv, it.value, .Borrow)
			}
		}
		return
	}
	if pos != .Consume && is_temp(e) do drop_temp(lv, e)
}

@(private)
walk_call :: proc(lv: ^Lv, e: ^syntax.Expr, v: ^syntax.Call_E) {
	c := lv.c
	check_multi_shot(lv, e, v)
	switch v.kind {
	case .Ctor:
		for a in v.args do walk_lin(lv, a, .Consume)
	case .Global:
		if x := closes_after(v); x != nil {
			// `ensure(() => resource_close(x)) do body end`, written by hand (`Channel.each`):
			// the body may lend `x`, and the cleanup consumes it however the body ends
			walk_lin(lv, v.args[1], .Borrow)
			walk_lin(lv, x, .Consume)
			return
		}
		sinks := c.sinks[v.target]
		for a, i in v.args {
			lam, is_lam := a.v.(syntax.Lambda_E)
			switch {
			case v.target == "Async.scope" && is_lam && len(v.args) == 1:
				// its body: fibers it spawns end before the scope returns
				append(&lv.scope_bodies, lv.depth + 1)
				walk_lin(lv, a, .Borrow)
				pop(&lv.scope_bodies)
				continue
			case v.target == "Async.spawn" && is_lam && len(lv.scope_bodies) > 0:
				// the nearest `Spawn` handler is that scope's (when no `handle` is in between)
				if top := lv.scope_bodies[len(lv.scope_bodies) - 1]; top > 0 do lv.spawning = top
			}
			_ = lam
			if scoped_call(c, v.target) do lv.scoped_args = lv.depth + 1
			walk_lin(lv, a, i < len(sinks) && sinks[i] ? .Consume : .Borrow)
			lv.scoped_args = 0
			lv.spawning = 0
		}
	case .Builtin:
		switch v.target {
		case "resource_close":
			for a in v.args do walk_lin(lv, a, .Consume)
		case "ref_new":
			// a `Ref` takes its value (a resource in a `Ref` is the `Ref`'s, closed with it)
			for a in v.args do walk_lin(lv, a, .Consume)
		case "ref_swap":
			walk_lin(lv, v.args[0], .Borrow)
			walk_lin(lv, v.args[1], .Consume)
		case "show", "compare", "list_len", "panic", "assert", "cleanup_push", "str_join":
			for a in v.args do walk_lin(lv, a, .Borrow)
		case:
			saved := lv.why
			lv.why = fmt.tprintf("`%s` would copy or keep it", v.target)
			for a in v.args do walk_lin(lv, a, .Copy)
			lv.why = saved
		}
		if v.target == "panic" do lv.unreachable = true
	case .Op:
		ei, has := c.effects[v.effect]
		op: Op_Info
		if has do op = ei.ops[v.op]
		saved := lv.why
		lv.why = fmt.tprintf("`%s.%s` would pass it to a handler that may keep it", v.effect, v.op)
		for a, i in v.args {
			lent := i < len(op.params) && lin_of(c, op.params[i]).affine
			// a channel takes what is sent: ownership passes to whoever receives it (§6.5)
			if v.effect == "Async" && v.op == "send" && i == 1 {
				walk_lin(lv, a, .Consume)
				continue
			}
			// the runtime's own operations (channels, fibers, sockets) keep nothing they are
			// given: a channel of resources is lent to `send`, `next` and `close`
			if v.effect == "Async" {
				walk_lin(lv, a, .Borrow)
				continue
			}
			walk_lin(lv, a, lent ? .Borrow : .Copy)
		}
		lv.why = saved
		if op.never || v.effect == UNION_EFFECT do lv.unreachable = true
	case .Resume:
		for a in v.args do walk_lin(lv, a, .Consume)
	case .Value, .Unresolved, .Ability:
		walk_lin(lv, v.callee, .Borrow)
		for a in v.args do walk_lin(lv, a, .Borrow)
	}
}

// A lambda, local function or handler clause: its parameters are lent to it, and what it
// captures it may only borrow (it may run any number of times).
@(private)
walk_fn_like :: proc(lv: ^Lv, params: []syntax.Param, body: ^syntax.Expr) {
	saved_unreach := lv.unreachable
	lv.unreachable = false
	lv.depth += 1
	mark := len(lv.vars)
	for p in params do declare_track(lv, p.name, p.ty, false, {})
	walk_lin(lv, body, .Consume)
	resize(&lv.vars, mark)
	lv.depth -= 1
	lv.unreachable = saved_unreach
}

@(private)
walk_block :: proc(lv: ^Lv, b: ^syntax.Block_E, pos: Use) {
	mark := len(lv.vars)
	for st, i in b.stmts {
		last := i == len(b.stmts) - 1
		switch s in st {
		case ^syntax.Expr:
			walk_lin(lv, s, last ? pos : .Borrow)
		case ^syntax.Let_S:
			l := lin_of(lv.c, s.value.ty)
			walk_lin(lv, s.value, tracked(l) ? .Consume : .Borrow)
			if s.kind == .Assign {
				if t := find_track(lv, s.name); t != nil {
					if t.lin.affine && !lv.unreachable {
						d := lerr(lv, "Z0451", s.name_span, "`%s` names a resource, so it can't be reassigned", s.name)
						if d != nil do diag.with_help(d, "bind the new resource to a new name; each name owns one resource for its whole scope")
					} else if t.state == .No && !lv.unreachable {
						if t.lin.affine {
							d := lerr(lv, "Z0451", s.name_span, "`%s` still holds an open resource; reassigning it would leave that one unclosed", s.name)
							if d != nil do diag.with_help(d, "close it first (`%s.close()`), or bind the new value to a new name", s.name)
						} else {
							require_unrestricted(lv, t.lin.vars[:], s.name_span, "replaces it")
						}
					}
					t.state = .No
				}
			} else {
				declare_track(lv, s.name, s.value.ty, true, Intro{kind = .Let, name = s.name, key = s, block = b, index = i, span = s.name_span})
			}
		case ^syntax.Fn_Decl:
			append(&lv.firsts, First_Frame{flag = &s.first, depth = lv.depth + 1})
			walk_fn_like(lv, s.params[:], s.body)
			pop(&lv.firsts)
		}
	}
	end_scope(lv, mark)
}

@(private)
walk_match :: proc(lv: ^Lv, e: ^syntax.Expr, v: ^syntax.Match_E, pos: Use) {
	c := lv.c
	binds := false
	for arm in v.arms do if pattern_binds_tracked(c, arm.pat) do binds = true
	owned := false
	if binds {
		if id, ok := v.scrutinee.v.(syntax.Ident_E); ok && id.res == .Local {
			if t := find_track(lv, id.name); t != nil && t.owned && t.depth == lv.depth do owned = true
		} else if is_temp(v.scrutinee) {
			owned = true
		}
	}
	walk_lin(lv, v.scrutinee, owned ? .Consume : .Borrow)
	s0 := save(lv)
	acc: Saved
	first := true
	for &arm in v.arms {
		restore(lv, s0)
		mark := len(lv.vars)
		if owned do pattern_drops(lv, arm.pat)
		declare_binders(lv, arm.pat, owned, &arm)
		walk_lin(lv, arm.guard, .Borrow)
		walk_lin(lv, arm.body, pos)
		end_scope(lv, mark)
		cur := save(lv)
		acc = first ? cur : join(acc, cur)
		first = false
	}
	if !first do restore(lv, acc)
}

@(private)
pattern_binds_tracked :: proc(c: ^Checker, p: ^syntax.Pattern) -> bool {
	if p == nil do return false
	#partial switch v in p.v {
	case syntax.Bind_P:
		return tracked(lin_of(c, p.ty))
	case syntax.Ctor_P:
		for a in v.args do if pattern_binds_tracked(c, a) do return true
	case syntax.Record_P:
		for f in v.fields do if pattern_binds_tracked(c, f.pat) do return true
	case syntax.List_P:
		for x in v.elems do if pattern_binds_tracked(c, x) do return true
		return pattern_binds_tracked(c, v.rest)
	case syntax.Or_P:
		for a in v.alts do if pattern_binds_tracked(c, a) do return true
	}
	return false
}

@(private)
declare_binders :: proc(lv: ^Lv, p: ^syntax.Pattern, owned: bool, arm: ^syntax.Arm) {
	if p == nil do return
	#partial switch v in p.v {
	case syntax.Bind_P:
		declare_track(lv, v.name, p.ty, owned, Intro{kind = .Arm, name = v.name, key = p, arm = arm, span = p.span})
	case syntax.Ctor_P:
		for a in v.args do declare_binders(lv, a, owned, arm)
	case syntax.Record_P:
		for f in v.fields do declare_binders(lv, f.pat, owned, arm)
	case syntax.List_P:
		for x in v.elems do declare_binders(lv, x, owned, arm)
		declare_binders(lv, v.rest, owned, arm)
	case syntax.Or_P:
		declare_binders(lv, v.alts[0], owned, arm) // every alternative binds the same names
	}
}

// Destructuring an owned value: a part matched by `_` (or a record field left out) would be
// dropped without being closed.
@(private)
pattern_drops :: proc(lv: ^Lv, p: ^syntax.Pattern) {
	if p == nil do return
	c := lv.c
	#partial switch v in p.v {
	case syntax.Wild_P:
		l := lin_of(c, p.ty)
		if l.affine {
			d := lerr(lv, "Z0450", p.span, "this pattern drops a `%s` without closing it", type_string(&c.s, p.ty))
			if d != nil do diag.with_help(d, "bind it to a name so the arm closes it (or moves it on)")
		} else if tracked(l) {
			require_unrestricted(lv, l.vars[:], p.span, "drops part of it")
		}
	case syntax.Ctor_P:
		for a in v.args do pattern_drops(lv, a)
	case syntax.Record_P:
		for f in v.fields do pattern_drops(lv, f.pat)
		r := node(&c.s, p.ty)
		if r.kind == .Record {
			row := resolve(&c.s, r.a)
			for c.s.nodes[row].kind == .Row_Ext {
				name := c.s.nodes[row].name
				listed := false
				for f in v.fields do if f.name == name do listed = true
				if !listed {
					l := lin_of(c, c.s.nodes[row].a)
					if l.affine {
						d := lerr(lv, "Z0450", p.span, "this pattern leaves out the field `%s`, a resource that would be dropped without closing", name)
						if d != nil do diag.with_help(d, "add `%s` to the pattern", name)
					} else if tracked(l) {
						require_unrestricted(lv, l.vars[:], p.span, "drops part of it")
					}
				}
				row = resolve(&c.s, c.s.nodes[row].b)
			}
		}
	case syntax.List_P:
		for x in v.elems do pattern_drops(lv, x)
		pattern_drops(lv, v.rest)
	case syntax.Or_P:
		for a in v.alts do pattern_drops(lv, a)
	}
}

@(private)
intros_span :: proc(lv: ^Lv, t: ^Track) -> Span {
	if t.intro >= 0 do return lv.intros[t.intro].span
	return t.at
}

// ---------------------------------------------------------------- functions and SCCs

// Analyzes one top-level function. Returns its parameters' sink flags.
@(private)
analyze_fn :: proc(lv: ^Lv, f: ^syntax.Fn_Decl) -> []bool {
	clear(&lv.vars)
	clear(&lv.intros)
	lv.depth = 0
	lv.unreachable = false
	is_own_close := f.name == "close" && f.owner != "" && len(f.params) == 1 && user_close(lv.c, f.owner) != ""
	for &p, i in f.params {
		// `fn T.close(x)` is where `x` ends: it doesn't own it (its cleanup would call itself)
		owned := !(is_own_close && i == 0)
		if t := declare_track(lv, p.name, p.ty, owned, Intro{kind = .Param, name = p.name, key = &p, fn = f, span = p.span}); t != nil do t.param = i
	}
	walk_lin(lv, f.body, .Consume)
	sinks := make([]bool, len(f.params))
	for t in lv.vars {
		if t.param < 0 do continue
		sinks[t.param] = t.consumed
		if t.consumed {
			tt := t
			finish_track(lv, &tt)
		}
	}
	return sinks
}

// Runs after an SCC is generalized: infers sink parameters to a fixpoint, then reports and
// records the closes to insert. Returns true when it rewrote the AST (the SCC is re-inferred).
linear_scc :: proc(c: ^Checker, nodes: []Dep_Node, scc: []int) -> bool {
	clear(&c.multi_reported) // a re-inferred component reports again (its old diagnostics are gone)
	lv := Lv{c = c, vars = make([dynamic]Track, context.temp_allocator), intros = make([dynamic]Intro, context.temp_allocator)}
	// sinks: a parameter becomes one when the function moves it; this only grows
	for _ in 0 ..< 8 {
		changed := false
		for i in scc {
			n := nodes[i]
			if n.kind != .Fn do continue
			g := c.globals[n.key]
			c.cur_file = n.file
			lv.decl = n.key
			sinks := analyze_fn(&lv, g.fn_decl)
			old := c.sinks[n.key]
			if len(old) != len(sinks) {
				changed = true
			} else {
				for s, j in sinks do if s != old[j] do changed = true
			}
			c.sinks[n.key] = sinks
		}
		if !changed do break
	}
	lv.report = true
	rewrote := false
	for i in scc {
		n := nodes[i]
		c.cur_file = n.file
		c.sink.current = n.file
		lv.decl = n.key
		switch n.kind {
		case .Fn:
			g := c.globals[n.key]
			analyze_fn(&lv, g.fn_decl)
			if insert_closes(c, &lv) do rewrote = true
		case .Handler:
			h := c.handlers[n.key]
			clear(&lv.vars)
			clear(&lv.intros)
			// the instance borrows its parameters for as long as its `handle` runs: clauses
			// may use them but not move or close them (register 148)
			for p in h.decl.params do if t := declare_track(&lv, p.name, p.ty, false, {}); t != nil do t.lent_to = h.decl.name
			// state the initialization opens would have no owner: the handle owns the
			// instance's resources through its arguments (register 148)
			if ie := h.decl.init_expr; ie != nil && ie.ty != 0 {
				if b, isb := ie.v.(syntax.Block_E); isb {
					for st in b.stmts {
						l, isl := st.(^syntax.Let_S)
						if !isl || l.value == nil || !lin_of(c, l.value.ty).affine do continue
						d := err(c, "Z0455", l.name_span, "`%s` is a resource opened in the `%s` handler's initialization, which nothing would close", l.name, h.decl.name)
						diag.with_help(d, "take it as a parameter, `handler %s(%s: %s, ...)`, and open it where the handler is installed: `with %s(%s)`, which closes it when the `handle` ends", h.decl.name, l.name, type_string(&c.s, l.value.ty), h.decl.name, expr_text(c, l.value))
					}
				}
			}
			for cl in h.decl.clauses do walk_fn_like(&lv, cl.params[:], cl.body)
			clear(&lv.vars)
		case .Val:
		}
	}
	return rewrote
}

// The same for a `test` body (inferred on its own).
linear_test :: proc(c: ^Checker, body: ^syntax.Expr) -> bool {
	lv := Lv{c = c, report = true, vars = make([dynamic]Track, context.temp_allocator), intros = make([dynamic]Intro, context.temp_allocator)}
	walk_lin(&lv, body, .Consume)
	return insert_closes(c, &lv)
}

// ---------------------------------------------------------------- inserting closes

@(private)
insert_closes :: proc(c: ^Checker, lv: ^Lv) -> bool {
	any := false
	// last first: rewriting an introduction moves the statements after it into a block,
	// so later introductions in the same block must be rewritten before earlier ones
	for i := len(lv.intros) - 1; i >= 0; i -= 1 {
		in_ := &lv.intros[i]
		if !in_.close || in_.key in c.closed_intros do continue
		c.closed_intros[in_.key] = true
		any = true
		flag := ""
		if in_.final == .Maybe {
			flag = fmt.aprintf("%s$own", in_.name)
			for site in in_.moves {
				// `x` → `(ref_set(x$own, false); x)`: the flag is a cell, because the cleanup
				// closure is created before the moves happen
				ident := syntax.new_expr(site.span, syntax.Ident_E{name = in_.name})
				set := syntax.Call_E{callee = syntax.new_expr(site.span, syntax.Ident_E{name = "ref_set"})}
				append(&set.args, syntax.new_expr(site.span, syntax.Ident_E{name = flag}))
				append(&set.args, syntax.new_expr(site.span, syntax.Bool_E{value = false}))
				blk := syntax.Block_E{}
				append(&blk.stmts, syntax.new_expr(site.span, set))
				append(&blk.stmts, ident)
				site.v = blk
			}
		}
		switch in_.kind {
		case .Let:
			b := in_.block
			rest := syntax.Block_E{}
			for st in b.stmts[in_.index + 1:] do append(&rest.stmts, st)
			resize(&b.stmts, in_.index + 1)
			span := in_.span
			if flag != "" do append(&b.stmts, flag_let(flag, span))
			body := len(rest.stmts) > 0 ? syntax.new_expr(span, rest) : syntax.new_expr(span, syntax.Unit_E{})
			append(&b.stmts, closing_call(c, in_.name, flag, body, span, in_.ty))
		case .Param:
			f := in_.fn
			f.body = wrap_body(c, in_.name, flag, f.body, in_.span, in_.ty)
		case .Arm:
			in_.arm.body = wrap_body(c, in_.name, flag, in_.arm.body, in_.span, in_.ty)
		}
	}
	return any
}

@(private)
flag_let :: proc(flag: string, span: Span) -> ^syntax.Let_S {
	s := new(syntax.Let_S)
	init := syntax.Call_E{callee = syntax.new_expr(span, syntax.Ident_E{name = "ref_new"})}
	append(&init.args, syntax.new_expr(span, syntax.Bool_E{value = true}))
	s^ = syntax.Let_S{name = flag, name_span = span, value = syntax.new_expr(span, init), span = span}
	return s
}

// `body` → `x$own = true; ensure(() => resource_close(x)) do body end`
@(private)
wrap_body :: proc(c: ^Checker, name, flag: string, body: ^syntax.Expr, span: Span, ty: Type_Id = 0) -> ^syntax.Expr {
	b := syntax.Block_E{}
	if flag != "" do append(&b.stmts, flag_let(flag, span))
	append(&b.stmts, closing_call(c, name, flag, body, span, ty))
	return syntax.new_expr(span, b)
}

@(private)
closing_call :: proc(c: ^Checker, name, flag: string, body: ^syntax.Expr, span: Span, ty: Type_Id = 0) -> ^syntax.Expr {
	close := syntax.Call_E{callee = syntax.new_expr(span, syntax.Ident_E{name = "resource_close"})}
	append(&close.args, syntax.new_expr(span, syntax.Ident_E{name = name}))
	cleanup_body := syntax.new_expr(span, close)
	if key := user_close(c, con_name(c, ty)); key != "" {
		// the type's own `close` first, then the native handles it holds (Rust's Drop:
		// `drop`, then the fields)
		own := syntax.Call_E{callee = syntax.new_expr(span, syntax.Ident_E{name = key})}
		append(&own.args, syntax.new_expr(span, syntax.Ident_E{name = name}))
		both := syntax.Block_E{}
		append(&both.stmts, syntax.new_expr(span, own))
		append(&both.stmts, cleanup_body)
		cleanup_body = syntax.new_expr(span, both)
	}
	if flag != "" {
		get := syntax.Call_E{callee = syntax.new_expr(span, syntax.Ident_E{name = "ref_get"})}
		append(&get.args, syntax.new_expr(span, syntax.Ident_E{name = flag}))
		cleanup_body = syntax.new_expr(span, syntax.If_E{cond = syntax.new_expr(span, get), then_b = cleanup_body})
	}
	cleanup := syntax.new_expr(span, syntax.Lambda_E{body = cleanup_body, closer = true})
	rest := syntax.new_expr(span, syntax.Lambda_E{body = body, is_block = true, once = true})
	// the prelude's `ensure`, even where the program declares its own
	ek := prelude_key(c, "ensure")
	call := syntax.Call_E{callee = syntax.new_expr(span, syntax.Ident_E{name = ek, res = .Global_Fn, key = ek}), kind = .Global, target = ek}
	append(&call.args, cleanup)
	append(&call.args, rest)
	return syntax.new_expr(span, call)
}

// ---------------------------------------------------------------- constraints

// Checks `$Unrestricted` where the type became known (called from solve_constraints).
solve_unrestricted :: proc(c: ^Checker, k: Constraint) {
	l := lin_of(c, k.ty)
	if l.affine {
		d := err(c, "Z0449", k.span, "this passes a resource (`%s`) where %s", type_string(&c.s, k.ty), k.why != "" ? k.why : "may copy or drop it")
		switch {
		case strings.contains(k.why, "`ref_get`"):
			diag.with_help(d, "a `Ref` owns the resource it holds and `get` would copy it; take it out with `old = r.swap(replacement)` (then close or pass on `old`)")
		case strings.contains(k.why, "`ref_set`"):
			diag.with_help(d, "`set` would drop the resource the `Ref` holds; use `old = r.swap(replacement)` and close or pass on `old`")
		case:
			diag.with_help(d, "resources can't be copied or dropped; keep it with its owner, or pass what you read from it")
		}
		return
	}
	for v in l.vars {
		if c.s.nodes[v].level != GENERIC || k.decl == "" do continue
		list := c.fn_constraints[k.decl]
		dup := false
		for fc in list do if resolve(&c.s, fc.var) == v && fc.ability == UNRESTRICTED do dup = true
		if !dup do append(&list, Fn_Constraint{var = v, ability = UNRESTRICTED, why = k.why})
		c.fn_constraints[k.decl] = list
	}
}

// After the escape pass: a first-class closure (stored, returned, spawned) can't capture a
// resource, because it may run after the owner closed it.
check_resource_captures :: proc(c: ^Checker) {
	for rc in c.resource_captures {
		if !rc.first^ do continue
		c.sink.current = rc.file
		d := err(c, "Z0449", rc.span, "`%s` is a resource, and this closure outlives the scope that owns it", rc.name)
		diag.with_help(d, "use the resource where it is owned, or spawn the fiber into an `Async.scope` inside its owner's scope (the scope ends first): `Async.scope do Async.spawn do ... end end`; a closure that is stored or returned can't hold a resource")
	}
}

// A library function marked `#scoped`: its block parameters end before it returns (it spawns
// them only into an `Async.scope` it opens itself), so blocks passed to it may borrow the
// caller's resources (register 104). Only the prelude may say so.
@(private)
scoped_call :: proc(c: ^Checker, target: string) -> bool {
	g, ok := c.globals[target]
	if !ok || g.fn_decl == nil || g.file != 0 do return false
	for a in g.fn_decl.attrs do if a == "scoped" do return true
	return false
}

// The key of `T.close` when the type `T` declares one taking just the value, else "".
user_close :: proc(c: ^Checker, name: string) -> string {
	// the native handles' `close` (`File.close`) closes early, by ownership: not this rule
	for r in RESOURCE_TYPES do if r == name do return ""
	key := fmt.tprintf("%s.close", name)
	g, ok := c.globals[key]
	if !ok || g.kind != .Fn || g.fn_decl == nil || len(g.fn_decl.params) != 1 do return ""
	if _, isty := c.types[name]; !isty do return ""
	return key
}

// The type name of a resource value's type, if it is a named type.
@(private)
con_name :: proc(c: ^Checker, t: Type_Id) -> string {
	if t == 0 do return ""
	n := c.s.nodes[resolve(&c.s, t)]
	return n.kind == .Con ? n.name : ""
}

// The variable a hand-written `ensure(() => resource_close(x)) do … end` closes, or nil.
@(private)
closes_after :: proc(v: ^syntax.Call_E) -> ^syntax.Expr {
	if v.target != "ensure" || len(v.args) != 2 do return nil
	lam, ok := v.args[0].v.(syntax.Lambda_E)
	if !ok || lam.closer || len(lam.params) != 0 do return nil
	call, isc := lam.body.v.(syntax.Call_E)
	if !isc || len(call.args) != 1 do return nil
	id, isid := call.callee.v.(syntax.Ident_E)
	if !isid || id.name != "resource_close" do return nil
	if _, isvar := call.args[0].v.(syntax.Ident_E); !isvar do return nil
	return call.args[0]
}
