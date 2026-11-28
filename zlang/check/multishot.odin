package check

import "../syntax"
import "core:fmt"

// Linearity across multi-shot handlers (spec §5.5). A continuation resumed twice would close
// a resource it captured twice, so an owned resource may not be in scope across an operation
// that some handler may resume more than once. This is a whole-program approximation of the
// spec's `E¹` qualifiers: the multi-shot effects are those with a clause anywhere in the
// program that may call its continuation twice on one path, or lets it escape (stored, passed
// on, captured by a closure). Checked at each operation, and at each call whose inferred row
// performs such an effect, while an owned resource is in scope (its close at the end of the
// scope is a later use). Fallback criterion: a correct program rejected because an effect is
// multi-shot elsewhere than where the resource lives is the trigger for per-row qualifiers.

// The effects some handler may resume more than once (computed once, over every handler).
multi_shot_effects :: proc(c: ^Checker) -> map[string]bool {
	if c.multi_done do return c.multi_effects
	c.multi_done = true
	note :: proc(c: ^Checker, cl: ^syntax.Clause) {
		if cl.resume == "" || cl.effect == "" do return
		body := cl.body
		// the parser's resume-or-finalize wrapper, `ensure(() => cont_finalize(k)) do body end`
		if call, ok := body.v.(syntax.Call_E); ok && len(call.args) == 2 {
			if fin, isl := call.args[0].v.(syntax.Lambda_E); isl && fin.closer {
				if inner, isb := call.args[1].v.(syntax.Lambda_E); isb do body = inner.body
			}
		}
		if !syntax.only_called(body, cl.resume) || resume_count(body, cl.resume) > 1 do c.multi_effects[cl.effect] = true
	}
	for _, h in c.handlers {
		if h.decl == nil do continue
		for cl in h.decl.clauses do note(c, cl)
	}
	for _, g in c.globals {
		if g.kind != .Fn || g.fn_decl == nil do continue
		syntax.walk(g.fn_decl.body, proc(e: ^syntax.Expr, _: bool, data: rawptr) -> bool {
			c := (^Checker)(data)
			if h, ok := e.v.(syntax.Handle_E); ok {
				for it in h.items do if cl, isc := it.(^syntax.Clause); isc do note(c, cl)
			}
			return true
		}, c)
	}
	return c.multi_effects
}

// The most times `name` can be called on one path through `e` (2 means "more than once").
@(private)
resume_count :: proc(e: ^syntax.Expr, name: string) -> int {
	if e == nil do return 0
	#partial switch v in e.v {
	case syntax.Block_E:
		n := 0
		for st in v.stmts {
			switch s in st {
			case ^syntax.Expr:    n += resume_count(s, name)
			case ^syntax.Let_S:   n += resume_count(s.value, name)
			case ^syntax.Fn_Decl: n += resume_count(s.body, name) * 2
			}
		}
		return min(n, 2)
	case syntax.If_E:
		return min(resume_count(v.cond, name) + max(resume_count(v.then_b, name), resume_count(v.else_b, name)), 2)
	case syntax.Match_E:
		best := 0
		for a in v.arms do best = max(best, resume_count(a.guard, name) + resume_count(a.body, name))
		return min(resume_count(v.scrutinee, name) + best, 2)
	case syntax.Lambda_E:
		// a block may run any number of times (a loop body)
		return resume_count(v.body, name) > 0 ? 2 : 0
	case syntax.Call_E:
		n := 0
		if id, ok := v.callee.v.(syntax.Ident_E); ok && id.name == name do n = 1
		else do n = resume_count(v.callee, name)
		for a in v.args do n += resume_count(a, name)
		return min(n, 2)
	}
	// any other expression: the sum over its direct children
	Acc :: struct {
		root: ^syntax.Expr,
		name: string,
		n:    int,
	}
	acc := Acc{root = e, name = name}
	syntax.walk(e, proc(x: ^syntax.Expr, _: bool, data: rawptr) -> bool {
		a := (^Acc)(data)
		if x == a.root do return true
		a.n += resume_count(x, a.name)
		return false
	}, &acc)
	return min(acc.n, 2)
}

// The effect labels a call may perform: its operation, or the latent row of what it calls.
@(private)
call_effects :: proc(c: ^Checker, v: ^syntax.Call_E) -> [dynamic]string {
	out := make([dynamic]string, context.temp_allocator)
	s := &c.s
	row_labels_of :: proc(c: ^Checker, t: Type_Id, out: ^[dynamic]string) {
		s := &c.s
		n := node(s, t)
		if n.kind != .Fun do return
		r := n.b
		for {
			rn := node(s, r)
			if rn.kind != .Row_Ext do break
			append(out, rn.name)
			r = rn.b
		}
	}
	#partial switch v.kind {
	case .Op:
		append(&out, v.effect)
	case .Global:
		if g, ok := c.globals[v.target]; ok do row_labels_of(c, g.ty, &out)
	case .Value, .Ability:
		if v.callee.ty != 0 do row_labels_of(c, v.callee.ty, &out)
	}
	_ = s
	return out
}

// At a call: an owned resource in scope across an effect a handler may resume twice.
check_multi_shot :: proc(lv: ^Lv, e: ^syntax.Expr, v: ^syntax.Call_E) {
	if !lv.report do return
	c := lv.c
	multi := multi_shot_effects(c)
	if len(multi) == 0 do return
	labels := call_effects(c, v)
	for l in labels {
		if !multi[l] do continue
		for t in lv.vars {
			if !t.owned || t.state == .Yes || !t.lin.affine do continue
			key := fmt.tprintf("%s|%s|%s", lv.decl, t.name, l)
			if c.multi_reported[key] do continue
			c.multi_reported[fmt.aprintf("%s", key)] = true
			what := v.kind == .Op ? fmt.tprintf("`%s.%s`", v.effect, v.op) : fmt.tprintf("this call (it performs `%s`)", l)
			d := lerr(lv, "Z0454", e.span, "`%s` (a `%s`) is open across %s, which a handler may resume more than once: each resumption would close it", t.name, type_string(&c.s, t.ty), what)
			if d != nil do d.help = fmt.aprintf("close or move `%s` before this, or open it inside the code the handler resumes; a handler that resumes `%s` at most once is fine", t.name, l)
		}
	}
}
