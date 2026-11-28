package check

import "../diag"
import "../syntax"
import "core:fmt"
import "core:slice"
import "core:strings"

// Escape analysis and capability lifetimes (spec §2.4, §4.4), run after inference.
//
//  * A function-typed parameter is *first-class* when the function stores, returns, packs
//    or captures it; otherwise it is a *block*. Modes are part of a function's signature and
//    are computed to a fixpoint over all functions.
//  * A lambda (or local fn) is first-class when it appears in an escaping position, or the
//    variable holding it does.
//  * A first-class closure may not reassign variables of its enclosing function (Z0420) and
//    may not capture a *scoped control* capability — one whose handler aborts or resumes and
//    so lives on the stack (Z0421). When the handler is not visible in the function, the
//    requirement becomes part of the function's signature (`needs_first`) and is checked at
//    each caller's `handle` site.
//
// Boundary (documented in docs/status.md): arguments passed through *function values* are
// treated as blocks; such higher-order cases remain guarded by T0's dynamic check (Z0907).

Pos :: enum u8 {
	Neutral,
	Escaping,
	Block,
	Callee,
}

Hframe :: struct {
	effect: string,
	scoped: bool,
	span:   Span,
	name:   string, // handler name, or "" for inline clauses
}

Esc :: struct {
	c:        ^Checker,
	key:      string, // fn or handler key that collects `needs_first`; "" for roots
	params:   map[string]int,
	escaping: map[string]bool,
	handles:  [dynamic]Hframe,
	inner:    [dynamic]map[string]bool, // names declared inside enclosing first-class closures
	changed:  bool, // local: escaping names grew
	global:   bool, // signature facts (needs_first) grew
	report:   bool,
	reported: map[u32]bool,
	assigns:  [dynamic]Assign_Site,
	reads:    ^map[string]bool, // other bodies' facts this walk read (run_escape's worklist)
}

Needs :: struct {
	span: Span,
	file: int,
}

@(private)
esc_names :: proc(e: ^syntax.Expr, out: ^map[string]bool) {
	if e == nil do return
	switch v in e.v {
	case syntax.Ident_E, syntax.Int_E, syntax.Float_E, syntax.Str_E, syntax.Bool_E, syntax.Unit_E, syntax.Hole_E:
	case syntax.Interp_E:
		for p in v.parts do esc_names(p, out)
	case syntax.List_E:
		for x in v.elems do esc_names(x, out)
	case syntax.Record_E:
		esc_names(v.spread, out)
		for f in v.fields do esc_names(f.value, out)
	case syntax.Field_E:
		esc_names(v.object, out)
	case syntax.Index_E:
		esc_names(v.object, out)
		esc_names(v.index, out)
	case syntax.Call_E:
		esc_names(v.callee, out)
		for a in v.args do esc_names(a, out)
	case syntax.Lambda_E:
		for p in v.params do out[p.name] = true
		esc_names(v.body, out)
	case syntax.Binary_E:
		esc_names(v.lhs, out)
		esc_names(v.rhs, out)
	case syntax.Unary_E:
		esc_names(v.operand, out)
	case syntax.If_E:
		esc_names(v.cond, out)
		esc_names(v.then_b, out)
		esc_names(v.else_b, out)
	case syntax.Match_E:
		esc_names(v.scrutinee, out)
		for a in v.arms {
			pat_names(a.pat, out)
			esc_names(a.guard, out)
			esc_names(a.body, out)
		}
	case syntax.Block_E:
		for st in v.stmts {
			switch x in st {
			case ^syntax.Expr:
				esc_names(x, out)
			case ^syntax.Let_S:
				if x.kind == .Declare do out[x.name] = true
				esc_names(x.value, out)
			case ^syntax.Fn_Decl:
				out[x.name] = true
				for p in x.params do out[p.name] = true
				esc_names(x.body, out)
			}
		}
	case syntax.Handle_E:
		esc_names(v.body, out)
		for item in v.items {
			if cl, ok := item.(^syntax.Clause); ok {
				for p in cl.params do out[p.name] = true
				for pt in cl.pats do pat_names(pt, out)
				if cl.resume != "" do out[cl.resume] = true
				esc_names(cl.body, out)
			} else if ref, isr := item.(syntax.Handler_Ref); isr {
				for a in ref.args do esc_names(a, out)
			}
		}
	}
}

@(private)
pat_names :: proc(p: ^syntax.Pattern, out: ^map[string]bool) {
	if p == nil do return
	#partial switch v in p.v {
	case syntax.Bind_P:
		out[v.name] = true
	case syntax.Ctor_P:
		for a in v.args do pat_names(a, out)
	case syntax.Record_P:
		for f in v.fields do pat_names(f.pat, out)
	case syntax.List_P:
		for x in v.elems do pat_names(x, out)
		pat_names(v.rest, out)
	case syntax.Or_P:
		pat_names(v.alts[0], out) // every alternative binds the same names
	}
}

// ---------------------------------------------------------------- resolution

@(private)
handler_scoped :: proc(clauses: []^syntax.Clause, effect: string) -> bool {
	if effect == UNION_EFFECT do return true
	for cl in clauses {
		if cl.effect != effect || cl.op == "value" do continue
		if cl.resume != "" || cl.abortive do return true
	}
	return false
}

// Resolves where capability `label`, required first-class at `span`, comes from.
@(private)
esc_resolve :: proc(x: ^Esc, label: string, span: Span, why: string, origin: Needs) {
	for i := len(x.handles) - 1; i >= 0; i -= 1 {
		h := x.handles[i]
		if h.effect != label do continue
		if h.scoped && x.report && !x.reported[span.lo] {
			x.reported[span.lo] = true
			c := x.c
			who := h.name != "" ? fmt.tprintf("the `%s` handler", h.name) : "the `handle` here"
			d := err(c, "Z0421", span, "%s, but it uses `%s`, which %s handles with control flow (abort or resume) that ends when the `handle` finishes", why, label, who)
			diag.with_label(d, h.span, "`%s` is handled here", label)
			if origin.span != {} {
				src := &c.sink.sources[origin.file]
				lc := diag.line_col(src, origin.span.lo)
				diag.with_note(d, "the stored callback that uses `%s` is at %s:%d:%d", label, src.path, lc.line, lc.col)
			}
			if label == UNION_EFFECT {
				diag.with_help(d, "handle the error inside the callback: `() => handle work() with fn Fail.raise(e) ... end end`")
			} else {
				diag.with_help(d, "handle `%s` inside the callback, or pass the callback where it is only called (as a block)", label)
			}
		}
		return
	}
	if x.key == "" do return
	nf := x.c.needs_first[x.key]
	if label in nf do return
	if nf == nil do nf = make(map[string]Needs)
	o := origin
	if o.span == {} do o = Needs{span, x.c.cur_file}
	nf[strings.clone(label)] = o
	x.c.needs_first[x.key] = nf
	x.global = true
}

// ---------------------------------------------------------------- walk

@(private)
esc_ident :: proc(x: ^Esc, name: string, pos: Pos) {
	if pos == .Escaping do esc_mark(x, name)
	// a name declared outside the innermost first-class closure is captured by it
	if len(x.inner) > 0 && !(name in x.inner[len(x.inner) - 1]) do esc_mark(x, name)
}

@(private)
esc_mark :: proc(x: ^Esc, name: string) {
	if !x.escaping[name] {
		x.escaping[name] = true
		x.changed = true
	}
}

@(private)
esc_closure :: proc(x: ^Esc, params: []syntax.Param, body: ^syntax.Expr, first: bool, captured: []string, span: Span, what: string) {
	if first {
		names := make(map[string]bool, 8, context.temp_allocator)
		for p in params do names[p.name] = true
		esc_names(body, &names)
		append(&x.inner, names)
		for l in captured do esc_resolve(x, l, span, fmt.tprintf("%s escapes (it is stored, returned or packed into data)", what), {})
		if x.report do esc_check_reassigned(x, body, names, span, what)
	}
	esc_expr(x, body, .Escaping)
	if first do pop(&x.inner)
}

@(private)
esc_expr :: proc(x: ^Esc, e: ^syntax.Expr, pos: Pos) {
	if e == nil do return
	c := x.c
	switch &v in e.v {
	case syntax.Int_E, syntax.Float_E, syntax.Str_E, syntax.Bool_E, syntax.Unit_E, syntax.Hole_E:
	case syntax.Ident_E:
		if v.res == .Local do esc_ident(x, v.name, pos)
	case syntax.Interp_E:
		for p in v.parts do esc_expr(x, p, .Neutral)
	case syntax.List_E:
		for el in v.elems do esc_expr(x, el, .Escaping)
	case syntax.Record_E:
		esc_expr(x, v.spread, .Escaping)
		for f in v.fields do esc_expr(x, f.value, .Escaping)
	case syntax.Field_E:
		esc_expr(x, v.object, .Neutral)
	case syntax.Index_E:
		esc_expr(x, v.object, .Neutral)
		esc_expr(x, v.index, .Neutral)
	case syntax.Lambda_E:
		v.first = pos == .Escaping
		esc_closure(x, v.params[:], v.body, v.first, v.captured[:], e.span, "this function value")
	case syntax.Binary_E:
		esc_expr(x, v.lhs, .Neutral)
		esc_expr(x, v.rhs, .Neutral)
	case syntax.Unary_E:
		esc_expr(x, v.operand, .Neutral)
	case syntax.If_E:
		esc_expr(x, v.cond, .Neutral)
		esc_expr(x, v.then_b, pos)
		esc_expr(x, v.else_b, pos)
	case syntax.Match_E:
		esc_expr(x, v.scrutinee, .Neutral)
		for a in v.arms {
			esc_expr(x, a.guard, .Neutral)
			esc_expr(x, a.body, pos)
		}
	case syntax.Block_E:
		esc_block(x, &v, pos)
	case syntax.Call_E:
		switch v.kind {
		case .Ability:
			// the implementation is chosen at run time: its arguments may be kept
			for a in v.args do esc_expr(x, a, .Escaping)
		case .Global:
			if x.reads != nil do x.reads[v.target] = true
			modes := c.modes[v.target]
			for a, i in v.args {
				first := i < len(modes) && modes[i]
				esc_expr(x, a, first ? .Escaping : .Block)
			}
			if nf, ok := c.needs_first[v.target]; ok {
				for l, origin in nf {
					what := fmt.tprintf("`%s` stores a callback", v.target)
					if strings.has_suffix(v.target, ".$new") {
						what = fmt.tprintf("the handler value `%s` keeps its operations", v.target[:len(v.target) - 5])
					}
					esc_resolve(x, l, e.span, what, origin)
				}
			}
		case .Value, .Unresolved:
			// a callee with latent `Break`/`Continue` needs the enclosing loop's handler as a
			// value, so that loop can't be compiled to jumps (is_inlinable_loop)
			if v.callee.ty != 0 {
				if fnode := c.s.nodes[resolve(&c.s, v.callee.ty)]; fnode.kind == .Fun {
					for l in row_labels(&c.s, fnode.b) do if l == "Break" || l == "Continue" do v.ctl_value = true
				}
			}
			esc_expr(x, v.callee, .Callee)
			for a in v.args do esc_expr(x, a, .Block) // see the boundary note above
		case .Resume, .Op, .Ctor:
			if v.kind == .Resume do esc_expr(x, v.callee, .Callee)
			for a in v.args do esc_expr(x, a, .Escaping)
		case .Builtin:
			for a in v.args do esc_expr(x, a, .Escaping)
		}
	case syntax.Handle_E:
		esc_handle(x, e, &v, pos)
	}
}

@(private)
esc_block :: proc(x: ^Esc, b: ^syntax.Block_E, pos: Pos) {
	for st, i in b.stmts {
		last := i == len(b.stmts) - 1
		switch s in st {
		case ^syntax.Expr:
			esc_expr(x, s, last ? pos : .Neutral)
		case ^syntax.Let_S:
			if lam, ok := &s.value.v.(syntax.Lambda_E); ok {
				lam.first = x.escaping[s.name]
				esc_closure(x, lam.params[:], lam.body, lam.first, lam.captured[:], s.value.span, fmt.tprintf("`%s`", s.name))
			} else {
				esc_expr(x, s.value, .Escaping) // aliasing a value may store it
			}
			if s.kind == .Assign && x.report && len(x.inner) > 0 && !(s.name in x.inner[len(x.inner) - 1]) {
				if !x.reported[s.name_span.lo] {
					x.reported[s.name_span.lo] = true
					d := err(x.c, "Z0420", s.name_span, "this function value escapes, so it cannot assign `%s`, a variable of the enclosing function", s.name)
					diag.with_help(d, "keep shared mutable state in a `Ref`: `%s = Ref.new(...)`, then `%s.set(...)`; or pass the function directly to a function that only calls it", s.name, s.name)
				}
			}
		case ^syntax.Fn_Decl:
			s.first = x.escaping[s.name]
			esc_closure(x, s.params[:], s.body, s.first, s.captured[:], s.name_span, fmt.tprintf("local function `%s`", s.name))
		}
	}
}

@(private)
esc_handle :: proc(x: ^Esc, e: ^syntax.Expr, v: ^syntax.Handle_E, pos: Pos) {
	c := x.c
	frames := make([dynamic]Hframe, context.temp_allocator)
	inline_clauses := make([dynamic]^syntax.Clause, context.temp_allocator)
	for item in v.items {
		switch it in item {
		case syntax.Handler_Ref:
			h, ok := c.handlers[it.name]
			if !ok do continue
			eff := h.decl.effect.v.(syntax.Named_T).name
			append(&frames, Hframe{effect = eff, scoped = handler_scoped(h.decl.clauses[:], eff), span = it.span, name = it.name})
			for a in it.args do esc_expr(x, a, .Escaping)
		case syntax.Handler_Val:
			esc_expr(x, it.value, .Neutral)
			if it.effect != "" do append(&frames, Hframe{effect = it.effect, scoped = false, span = it.span, name = it.name})
		case ^syntax.Clause:
			if it.effect == "" do continue
			append(&inline_clauses, it)
			found := false
			for f in frames do if f.effect == it.effect && f.name == "" do found = true
			if !found do append(&frames, Hframe{effect = it.effect, span = e.span})
		}
	}
	for &f in frames {
		if f.name == "" do f.scoped = handler_scoped(inline_clauses[:], f.effect)
	}
	// named handlers' stored callbacks must find first-class siblings or context
	base := len(x.handles)
	for f in frames {
		if f.name == "" do continue
		hkey := fmt.tprintf("handler:%s", f.name)
		if x.reads != nil do x.reads[strings.clone(hkey)] = true
		if nf, ok := c.needs_first[hkey]; ok {
			for l, origin in nf {
				for g in frames do if g.effect != f.effect do append(&x.handles, g)
				esc_resolve(x, l, f.span, fmt.tprintf("the `%s` handler stores a callback", f.name), origin)
				resize(&x.handles, base)
			}
		}
	}
	for f in frames do append(&x.handles, f)
	esc_expr(x, v.body, pos)
	resize(&x.handles, base)
	for item in v.items {
		cl, ok := item.(^syntax.Clause)
		if !ok do continue
		for f in frames do if f.effect != cl.effect do append(&x.handles, f)
		esc_expr(x, cl.body, .Escaping)
		resize(&x.handles, base)
	}
}

// An escaping closure captures variables by value (spec §2.3), so a captured variable must
// not be reassigned after the capture — textually later, or anywhere in a loop body (a
// block) that also creates the closure, since a later iteration would reassign it.
Assign_Site :: struct {
	name:      string,
	span:      Span,
	in_lambda: [dynamic]Span, // spans of lambdas enclosing the assignment
}

@(private)
esc_check_reassigned :: proc(x: ^Esc, body: ^syntax.Expr, inside: map[string]bool, span: Span, what: string) {
	free := make(map[string]Span, 8, context.temp_allocator)
	collect_free(body, inside, &free)
	for site in x.assigns {
		use_span, captured := free[site.name]
		if !captured do continue
		later := site.span.lo > span.hi
		in_loop := false
		for l in site.in_lambda {
			if l.lo <= span.lo && span.hi <= l.hi && !(span.lo <= site.span.lo && site.span.hi <= span.hi) do in_loop = true
		}
		if (later || in_loop) && !x.reported[site.span.lo] {
			x.reported[site.span.lo] = true
			d := err(x.c, "Z0422", site.span, "`%s` is reassigned after %s captured it", site.name, what)
			diag.with_label(d, use_span, "captured here")
			diag.with_help(d, "an escaping function keeps the value it saw when it was created; to share a changing value, use a `Ref`: `%s = Ref.new(...)`", site.name)
		}
	}
}

@(private)
collect_free :: proc(e: ^syntax.Expr, inside: map[string]bool, out: ^map[string]Span) {
	if e == nil do return
	switch v in e.v {
	case syntax.Ident_E:
		if v.res == .Local && !(v.name in inside) && !(v.name in out) do out[v.name] = e.span
	case syntax.Int_E, syntax.Float_E, syntax.Str_E, syntax.Bool_E, syntax.Unit_E, syntax.Hole_E:
	case syntax.Interp_E:
		for p in v.parts do collect_free(p, inside, out)
	case syntax.List_E:
		for x in v.elems do collect_free(x, inside, out)
	case syntax.Record_E:
		collect_free(v.spread, inside, out)
		for f in v.fields do collect_free(f.value, inside, out)
	case syntax.Field_E:
		collect_free(v.object, inside, out)
	case syntax.Index_E:
		collect_free(v.object, inside, out)
		collect_free(v.index, inside, out)
	case syntax.Call_E:
		collect_free(v.callee, inside, out)
		for a in v.args do collect_free(a, inside, out)
	case syntax.Lambda_E:
		collect_free(v.body, inside, out)
	case syntax.Binary_E:
		collect_free(v.lhs, inside, out)
		collect_free(v.rhs, inside, out)
	case syntax.Unary_E:
		collect_free(v.operand, inside, out)
	case syntax.If_E:
		collect_free(v.cond, inside, out)
		collect_free(v.then_b, inside, out)
		collect_free(v.else_b, inside, out)
	case syntax.Match_E:
		collect_free(v.scrutinee, inside, out)
		for a in v.arms {
			collect_free(a.guard, inside, out)
			collect_free(a.body, inside, out)
		}
	case syntax.Block_E:
		for st in v.stmts {
			switch s in st {
			case ^syntax.Expr:    collect_free(s, inside, out)
			case ^syntax.Let_S:   collect_free(s.value, inside, out)
			case ^syntax.Fn_Decl: collect_free(s.body, inside, out)
			}
		}
	case syntax.Handle_E:
		collect_free(v.body, inside, out)
		for item in v.items {
			if cl, ok := item.(^syntax.Clause); ok do collect_free(cl.body, inside, out)
			else if ref, isr := item.(syntax.Handler_Ref); isr do for a in ref.args do collect_free(a, inside, out)
		}
	}
}

@(private)
collect_assigns :: proc(e: ^syntax.Expr, lambdas: ^[dynamic]Span, out: ^[dynamic]Assign_Site) {
	if e == nil do return
	switch v in e.v {
	case syntax.Ident_E, syntax.Int_E, syntax.Float_E, syntax.Str_E, syntax.Bool_E, syntax.Unit_E, syntax.Hole_E:
	case syntax.Interp_E:
		for p in v.parts do collect_assigns(p, lambdas, out)
	case syntax.List_E:
		for x in v.elems do collect_assigns(x, lambdas, out)
	case syntax.Record_E:
		collect_assigns(v.spread, lambdas, out)
		for f in v.fields do collect_assigns(f.value, lambdas, out)
	case syntax.Field_E:
		collect_assigns(v.object, lambdas, out)
	case syntax.Index_E:
		collect_assigns(v.object, lambdas, out)
		collect_assigns(v.index, lambdas, out)
	case syntax.Call_E:
		collect_assigns(v.callee, lambdas, out)
		for a in v.args do collect_assigns(a, lambdas, out)
	case syntax.Lambda_E:
		append(lambdas, e.span)
		collect_assigns(v.body, lambdas, out)
		pop(lambdas)
	case syntax.Binary_E:
		collect_assigns(v.lhs, lambdas, out)
		collect_assigns(v.rhs, lambdas, out)
	case syntax.Unary_E:
		collect_assigns(v.operand, lambdas, out)
	case syntax.If_E:
		collect_assigns(v.cond, lambdas, out)
		collect_assigns(v.then_b, lambdas, out)
		collect_assigns(v.else_b, lambdas, out)
	case syntax.Match_E:
		collect_assigns(v.scrutinee, lambdas, out)
		for a in v.arms {
			collect_assigns(a.guard, lambdas, out)
			collect_assigns(a.body, lambdas, out)
		}
	case syntax.Block_E:
		for st in v.stmts {
			switch s in st {
			case ^syntax.Expr:
				collect_assigns(s, lambdas, out)
			case ^syntax.Let_S:
				collect_assigns(s.value, lambdas, out)
				if s.kind == .Assign {
					site := Assign_Site{name = s.name, span = s.name_span}
					for l in lambdas do append(&site.in_lambda, l)
					append(out, site)
				}
			case ^syntax.Fn_Decl:
				append(lambdas, s.span)
				collect_assigns(s.body, lambdas, out)
				pop(lambdas)
			}
		}
	case syntax.Handle_E:
		append(lambdas, v.body.span) // a handle body runs as its own function
		collect_assigns(v.body, lambdas, out)
		pop(lambdas)
		for item in v.items {
			if cl, ok := item.(^syntax.Clause); ok {
				append(lambdas, cl.span)
				collect_assigns(cl.body, lambdas, out)
				pop(lambdas)
			}
		}
	}
}

// ---------------------------------------------------------------- driver

// Counts for ZL_TIMINGS: walks of a body (each to its local fixpoint) and runs over its syntax.
esc_walks, esc_runs, esc_bodies: int

run_escape :: proc(c: ^Checker, modules: []^syntax.Module) {
	Body :: struct {
		key:  string,
		decl: ^syntax.Fn_Decl,
		hd:   ^syntax.Handler_Decl,
		test: ^syntax.Test_Decl,
		file: int,
	}
	bodies: [dynamic]Body
	for m in modules {
		for item in m.items {
			#partial switch it in item {
			case ^syntax.Fn_Decl:
				key := it.owner != "" ? fmt.aprintf("%s.%s", it.owner, it.name) : it.name
				if m.file == 0 && key in c.skipped do continue // not inferred (register 161)
				append(&bodies, Body{key = key, decl = it, file = m.file})
			case ^syntax.Handler_Decl:
				if m.file == 0 && it.name in c.skipped do continue
				append(&bodies, Body{key = fmt.aprintf("handler:%s", it.name), hd = it, file = m.file})
			case ^syntax.Test_Decl:
				append(&bodies, Body{test = it, file = m.file})
			}
		}
	}
	// `state` is the body's escaping names from its last walk: they only grow (as the facts
	// they come from do), so a walk resumes from them, and the reporting walk, made when every
	// fact is final, needs only its one reporting run
	walk :: proc(c: ^Checker, b: Body, report: bool, state: ^map[string]bool, reads: ^map[string]bool = nil) -> bool {
		esc_walks += 1
		x := Esc{c = c, key = b.key, reads = reads}
		if state^ != nil do x.escaping = state^
		c.cur_file = b.file
		c.sink.current = b.file
		if b.decl != nil && b.key == "main" do x.key = ""
		run :: proc(x: ^Esc, b: Body) {
			esc_runs += 1
			if b.decl != nil {
				esc_expr(x, b.decl.body, .Escaping)
			} else if b.hd != nil {
				esc_expr(x, b.hd.init_expr, .Neutral)
				for cl in b.hd.clauses do esc_expr(x, cl.body, .Escaping)
			} else if b.test != nil {
				esc_expr(x, b.test.body, .Neutral)
			}
		}
		// whether a lambda escapes depends on names discovered later in the body
		if !report || state^ == nil {
			for _ in 0 ..< 6 {
				x.changed = false
				run(&x, b)
				if !x.changed do break
			}
		}
		state^ = x.escaping
		if report {
			x.report = true
			lambdas: [dynamic]Span
			if b.decl != nil do collect_assigns(b.decl.body, &lambdas, &x.assigns)
			else if b.test != nil do collect_assigns(b.test.body, &lambdas, &x.assigns)
			else if b.hd != nil do for cl in b.hd.clauses do collect_assigns(cl.body, &lambdas, &x.assigns)
			run(&x, b)
		}
		changed := x.global
		if b.decl != nil {
			modes := make([]bool, len(b.decl.params))
			old := c.modes[b.key]
			for p, i in b.decl.params {
				modes[i] = x.escaping[p.name]
				// a mode not known yet reads as "doesn't escape" (esc_expr), so only a
				// difference from that is news for the bodies that call this one
				before := i < len(old) && old[i]
				if before != modes[i] do changed = true
			}
			c.modes[b.key] = modes
		}
		return changed
	}
	// to a fixpoint, walking again only the bodies that read a fact that changed: a body's
	// facts are its parameters' modes and what it needs first-class (`needs_first`), and the
	// first walk records whose facts each body reads (they only grow, so the fixpoint is the
	// same as walking everything each round)
	// callees first, as inference went: a body then reads its callees' final facts, and the
	// worklist below has little left to redo (tests, not declarations, go last)
	order :: proc(c: ^Checker, b: Body) -> int {
		if b.test != nil do return max(int)
		key := b.hd != nil ? b.hd.name : b.key // a handler's node is keyed by its name
		if k, ok := c.dep_order[key]; ok do return k
		return max(int) - 1
	}
	Keyed :: struct {
		b: Body,
		k: int,
	}
	keyed := make([]Keyed, len(bodies), context.temp_allocator)
	for b, i in bodies do keyed[i] = Keyed{b, order(c, b)}
	slice.stable_sort_by(keyed, proc(x, y: Keyed) -> bool {return x.k < y.k})
	for kb, i in keyed do bodies[i] = kb.b
	esc_bodies = len(bodies)
	readers := make(map[string][dynamic]int, len(bodies), context.temp_allocator)
	dirty := make([]bool, len(bodies), context.temp_allocator)
	for &d in dirty do d = true
	states := make([]map[string]bool, len(bodies), context.temp_allocator)
	fact_key :: proc(b: Body) -> string {
		if b.decl != nil do return b.key
		if b.hd != nil do return b.key // "handler:name"
		return ""
	}
	// a reader walked after a fact changed has read it already: only those walked before the
	// change (or the body itself) go again
	walked_at := make([]int, len(bodies), context.temp_allocator)
	Change :: struct {
		key: string,
		at:  int,
	}
	clock := 0
	for round in 0 ..< 32 {
		changed := make([dynamic]Change, context.temp_allocator)
		for b, i in bodies {
			if !dirty[i] do continue
			dirty[i] = false
			clock += 1
			walked_at[i] = clock
			if round == 0 {
				reads := make(map[string]bool, 8, context.temp_allocator)
				if walk(c, b, false, &states[i], &reads) do append(&changed, Change{fact_key(b), clock})
				for k in reads {
					list := readers[k]
					append(&list, i)
					readers[k] = list
				}
			} else if walk(c, b, false, &states[i]) {
				append(&changed, Change{fact_key(b), clock})
			}
		}
		if len(changed) == 0 do break
		for ch in changed do if list, ok := readers[ch.key]; ok do for j in list do if walked_at[j] <= ch.at do dirty[j] = true
	}
	for b, i in bodies do walk(c, b, true, &states[i])
}
