package check

import "../diag"
import "../syntax"
import "core:fmt"
import "core:strings"

// Typed errors (spec §5.3). `Fail`'s type argument is a *union row* keyed by the head
// constructor of each error type: raising `NotFound(3)` and `PgError.Timeout` gives
// `Fail<UserError | PgError>`. Handling subtracts a member when the clauses for it are
// exhaustive; anything not matched is forwarded to the outer handler.

UNION_EFFECT :: "Fail"

Pending_Member :: struct {
	u, t: Type_Id,
	span: Span,
	file: int,
}

Member :: struct {
	head: string,
	ty:   Type_Id,
}

type_head :: proc(c: ^Checker, t: Type_Id) -> (string, bool) {
	n := node(&c.s, t)
	#partial switch n.kind {
	case .Con:
		return n.name, true
	case .Record:
		for al in c.s.aliases do if types_equal(&c.s, t, al.ty) do return al.name, true
		return "{record}", true
	case .Fun:
		return "fn", true
	}
	return "", false
}

// Adds error type `t` to union row `u` (deferred while `t`'s head is unknown).
union_add :: proc(c: ^Checker, u, t: Type_Id, span: Span) {
	s := &c.s
	h, ok := type_head(c, t)
	if !ok {
		if node(s, t).kind != .Error do append(&c.pending_members, Pending_Member{u, t, span, c.cur_file})
		return
	}
	if !unify(s, u, row_ext(s, h, t, new_var(s, c.level, true))) {
		n: Namer
		d := err(c, "Z0301", span, "this raises `%s`, but `%s` is raised with different type arguments elsewhere in the same function", type_string(s, t, &n), h)
		_ = d
	}
}

solve_pending_members :: proc(c: ^Checker) {
	pending := c.pending_members
	c.pending_members = {}
	for pm in pending {
		if _, ok := type_head(c, pm.t); ok {
			union_add(c, pm.u, pm.t, pm.span)
			continue
		}
		saved := c.sink.current
		c.sink.current = pm.file
		d := err(c, "Z0411", pm.span, "the type of the error raised here is not known")
		diag.with_help(d, "errors are typed by their declaration: raise a constructor (`fail(NotFound(id))`) or annotate the parameter holding the error")
		c.sink.current = saved
	}
}

union_members :: proc(c: ^Checker, u: Type_Id) -> [dynamic]Member {
	out := make([dynamic]Member, context.temp_allocator)
	r := resolve(&c.s, u)
	for c.s.nodes[r].kind == .Row_Ext {
		append(&out, Member{c.s.nodes[r].name, c.s.nodes[r].a})
		r = resolve(&c.s, c.s.nodes[r].b)
	}
	return out
}

// Requires the context row `eff` to allow raising `t`.
require_fail :: proc(c: ^Checker, eff, t: Type_Id, span: Span) {
	s := &c.s
	u := new_var(s, c.level, true)
	payload := con(s, "$args", u)
	if !unify(s, eff, row_ext(s, UNION_EFFECT, payload, new_var(s, c.level, true))) {
		n: Namer
		d := err(c, "Z0404", span, "raising `%s` is not allowed here (effects in scope: `%s`)", type_string(s, t, &n), type_string(s, eff, &n))
		diag.with_help(d, "add `Fail<%s>` to the function's `! {...}` annotation, or remove the annotation", type_string(s, t, &n))
		return
	}
	pn := node(s, payload)
	tn := node(s, t)
	if tn.kind == .Con && tn.name == "Error" && len(tn.args) == 1 && node(s, tn.args[0]).is_row {
		// re-raising a caught union: every member flows outward (error polymorphism)
		merge_union(c, pn.args[0], tn.args[0], span)
		return
	}
	union_add(c, pn.args[0], t, span)
}

// Makes union row `into` contain every member of union row `from` (and its open tail).
merge_union :: proc(c: ^Checker, into, from: Type_Id, span: Span) {
	s := &c.s
	r := resolve(s, from)
	for s.nodes[r].kind == .Row_Ext {
		nd := s.nodes[r]
		if !unify(s, into, row_ext(s, nd.name, nd.a, new_var(s, c.level, true))) {
			err(c, "Z0301", span, "re-raising errors whose types conflict with this context's `Fail` (`%s`)", nd.name)
		}
		r = resolve(s, nd.b)
	}
	if s.nodes[r].kind == .Var && resolve(s, into) != r do unify(s, r, into)
}

// The union row inside a `$args[U]` payload.
union_of :: proc(c: ^Checker, eargs: Type_Id) -> Type_Id {
	n := node(&c.s, eargs)
	if n.kind == .Con && len(n.args) == 1 do return n.args[0]
	return c.s.t_error
}

Fail_Coverage :: struct {
	heads: map[string]bool,   // members fully handled
	types: map[string]Type_Id, // member type each typed clause expects
	all:   bool,              // a catch-all clause exists
}

// `handle body() with fn Fail.raise(...)` where `body` is an unannotated parameter: its
// failures belong to whoever created it (lexical capabilities, §4.2), so this handler never
// sees them. Declaring the failure as latent in the parameter type moves it here.
@(private)
latent_param_fix :: proc(c: ^Checker, d: ^diag.Diagnostic, body: ^syntax.Expr) {
	if body == nil do return
	e := body
	if b, isb := e.v.(syntax.Block_E); isb && len(b.stmts) == 1 {
		if x, isx := b.stmts[0].(^syntax.Expr); isx do e = x
	}
	call, isc := e.v.(syntax.Call_E)
	if !isc do return
	id, isid := call.callee.v.(syntax.Ident_E)
	if !isid do return
	l := lookup_local(c, id.name)
	if l == nil || !l.fn_param do return
	ps := make([dynamic]string, context.temp_allocator)
	for _ in call.args do append(&ps, "_")
	ann := fmt.tprintf(": (%s) -> a ! {{Fail<e>}}", strings.join(ps[:], ", ", context.temp_allocator))
	if len(call.args) == 0 do ann = ": () -> a ! {Fail<e>}"
	diag.with_help(d, "`%s` is a parameter: failures of the function passed in are handled where that function was created, unless the parameter's type declares them latent", id.name)
	diag.with_fix(d, fmt.tprintf("declare them: `%s%s`", id.name, ann), Span{l.span.hi, l.span.hi}, ann, .Review)
}

// The handled code is a call of a function parameter (`handle body() with ...`).
@(private)
handles_param_call :: proc(c: ^Checker, body: ^syntax.Expr) -> bool {
	if body == nil do return false
	e := body
	if b, isb := e.v.(syntax.Block_E); isb && len(b.stmts) == 1 {
		if x, isx := b.stmts[0].(^syntax.Expr); isx do e = x
	}
	call, isc := e.v.(syntax.Call_E)
	if !isc do return false
	id, isid := call.callee.v.(syntax.Ident_E)
	if !isid do return false
	l := lookup_local(c, id.name)
	// an unannotated parameter is called with no latent effects (its failures are captured
	// where the function was created), so only a declared `Fail<e>` can gain members here
	return l != nil && l.is_param && !l.fn_param
}

// Checks `fn Fail.raise(...)` clauses. `members` are the types the handled code raises
// (empty for a named handler, whose body is not known at its declaration).
check_fail_clauses :: proc(c: ^Checker, clauses: []^syntax.Clause, eargs: Type_Id, members: []Member, answer, clause_eff: Type_Id, named: bool, body: ^syntax.Expr = nil) -> Fail_Coverage {
	s := &c.s
	cov := Fail_Coverage{heads = make(map[string]bool), types = make(map[string]Type_Id)}
	rows := make(map[string][dynamic]Row, 4, context.temp_allocator)
	all_pats := make([dynamic]^syntax.Pattern, context.temp_allocator)
	for cl in clauses do for pt in cl.pats do append(&all_pats, pt)
	set_record_universe(c, all_pats[:])
	for cl in clauses {
		clear(&cl.heads)
		if cl.op != "raise" {
			unknown_op(c, cl.span, UNION_EFFECT, cl.op)
			continue
		}
		if len(cl.params) != 1 || len(cl.pats) != 1 {
			err(c, "Z0303", cl.span, "`Fail.raise` clauses take exactly one parameter")
			continue
		}
		p := &cl.params[0]
		pat := cl.pats[0]
		t: Type_Id
		invalid := false
		if p.ann != nil {
			tvars := make(map[string]Type_Id, 2, context.temp_allocator)
			t = type_from_ann(c, p.ann, &tvars)
		} else if cp, isc := pat.v.(syntax.Ctor_P); isc {
			if ci, ok := c.ctors[cp.name]; ok {
				inst := instantiate(s, ci.scheme, c.level)
				n := node(s, inst)
				t = n.kind == .Fun ? n.a : inst
			}
		} else {
			#partial switch _ in pat.v {
			case syntax.Bind_P, syntax.Wild_P:
			case:
				d := err(c, "Z0413", pat.span, "a `Fail.raise` clause matches a constructor, an annotated name or any error")
				diag.with_help(d, "write `fn Fail.raise(NotFound(id))`, `fn Fail.raise(e: PgError)` or `fn Fail.raise(e)`")
				invalid = true
			}
		}
		param_ty: Type_Id
		if t != 0 {
			head, _ := type_head(c, t)
			append(&cl.heads, strings.clone(head))
			found := false
			for m in members {
				if m.head == head {
					expect_type(c, t, m.ty, pat.span, "the error type of this clause")
					found = true
				}
			}
			if !found && !named && handles_param_call(c, body) {
				// the handled code calls a function parameter: its open union gains this type,
				// so the parameter's type declares it latent (inferred, as if annotated)
				union_add(c, union_of(c, eargs), t, pat.span)
				found = true
			}
			if !found && !named {
				n: Namer
				d := diag.warning(c.sink, "Z0412", pat.span, "this clause handles `%s`, but the handled code never raises it", type_string(s, t, &n))
				if len(members) > 0 {
					names := make([dynamic]string, context.temp_allocator)
					for m in members do append(&names, type_string(s, m.ty, &n))
					diag.with_note(d, "the handled code raises: %s", strings.join(names[:], ", ", context.temp_allocator))
				}
				latent_param_fix(c, d, body)
			}
			r := make([]^SPat, 1, context.temp_allocator)
			if _, isc := pat.v.(syntax.Ctor_P); isc do r[0] = lower_pat(c, pat)
			else do r[0] = &WILD
			list := rows[head]
			append(&list, r)
			rows[head] = list
			cov.types[strings.clone(head)] = t
			param_ty = t
		} else if invalid {
			append(&cl.heads, "")
			param_ty = s.t_error // absorbs: one root cause, one diagnostic
		} else {
			cov.all = true
			append(&cl.heads, "")
			if len(members) == 1 do param_ty = members[0].ty
			else do param_ty = con(s, "Error", union_of(c, eargs)) // the whole union: `fail(e)` re-raises it precisely
		}
		check_clause(c, cl, UNION_EFFECT, eargs, answer, clause_eff, param_ty)
	}
	for head, rs in rows {
		if _, missing_found := missing(c, rs, 1); !missing_found do cov.heads[head] = true
	}
	return cov
}

// Forwards every raised member that `cov` does not fully handle to the outer row.
forward_fail :: proc(c: ^Checker, members: []Member, cov: Fail_Coverage, outer: Type_Id, span: Span) {
	if cov.all do return
	for m in members {
		if cov.heads[m.head] do continue
		require_fail(c, outer, m.ty, span)
	}
}

// Are these clauses (for one non-Fail operation) exhaustive over its parameters?
clauses_exhaustive :: proc(c: ^Checker, clauses: []^syntax.Clause) -> bool {
	if len(clauses) == 0 do return false
	n := len(clauses[0].params)
	all_pats := make([dynamic]^syntax.Pattern, context.temp_allocator)
	for cl in clauses do for pt in cl.pats do append(&all_pats, pt)
	set_record_universe(c, all_pats[:])
	rows: [dynamic]Row
	rows.allocator = context.temp_allocator
	for cl in clauses {
		r := make([]^SPat, n, context.temp_allocator)
		for i in 0 ..< n {
			r[i] = &WILD
			if i < len(cl.pats) && cl.pats[i] != nil do r[i] = lower_pat(c, cl.pats[i])
		}
		append(&rows, r)
	}
	_, found := missing(c, rows, n)
	return !found
}

@(private)
fail_label :: proc() -> string {return fmt.tprintf("%s", UNION_EFFECT)}
