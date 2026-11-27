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
	ctor: string,
}

// One member of an error union: the error type, and for a variant type the set of its
// constructors that may be raised (restrictable variants, Flix; spec §5.3). The set is a row
// of constructor labels; an open tail means "and possibly others raised elsewhere".
Member :: struct {
	head:    string,
	ty:      Type_Id,
	set:     Type_Id, // 0: not a variant type
	payload: Type_Id, // `$member(ty, set)`
}

MEMBER :: "$member"

// The constructors of variant type `t` (nil for any other type).
type_ctors :: proc(c: ^Checker, t: Type_Id) -> []string {
	n := node(&c.s, t)
	if n.kind == .Con {
		if ti, ok := c.types[n.name]; ok && !ti.is_record && !ti.is_alias && len(ti.ctors) > 0 do return ti.ctors[:]
	}
	return nil
}

@(private)
closed_set :: proc(c: ^Checker, names: []string) -> Type_Id {
	r := c.s.t_empty_row
	for i := len(names) - 1; i >= 0; i -= 1 do r = row_ext(&c.s, names[i], c.s.t_unit, r)
	return r
}

// The union payload for raising a value of type `t`: constructor `ctor` when the raise names
// it (`fail(NotFound(id))`), every constructor of the type otherwise.
member_of :: proc(c: ^Checker, t: Type_Id, ctor_ref: string) -> Type_Id {
	s := &c.s
	ctor := ctor_short(ctor_ref) // set labels are bare: a set lives inside its type
	set := s.t_empty_row
	if cs := type_ctors(c, t); cs != nil {
		if ctor != "" do set = row_ext(s, ctor, s.t_unit, new_var(s, c.level, true))
		else do set = closed_set(c, cs)
	}
	return con(s, MEMBER, t, set)
}

// For a bare constructor in a `Fail.raise` clause: the raised error type that declares it, when
// exactly one does (`fn Fail.raise(Timeout(ms))` picks `NetError` when only it is raised).
@(private)
raised_type_hint :: proc(c: ^Checker, name: string, members: []Member) -> Type_Id {
	hit: Type_Id
	for m in members {
		if fmt.tprintf("%s.%s", m.head, name) in c.ctors {
			if hit != 0 do return 0
			hit = m.ty
		}
	}
	return hit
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
union_add :: proc(c: ^Checker, u, t: Type_Id, span: Span, ctor_ref := "") {
	s := &c.s
	ctor := ctor_short(ctor_ref)
	h, ok := type_head(c, t)
	if !ok {
		if node(s, t).kind != .Error do append(&c.pending_members, Pending_Member{u, t, span, c.cur_file, ctor})
		return
	}
	payload := member_of(c, t, ctor)
	if !unify(s, u, row_ext(s, h, payload, new_var(s, c.level, true))) {
		n: Namer
		// the same type is in the union already: either its type arguments differ, or the
		// union is declared with a constructor set that excludes this one
		for m in union_members(c, u) {
			if m.head != h || !unify(s, m.ty, t) do continue
			allowed := type_string(s, con(s, "Error", row_ext(s, h, m.payload, s.t_empty_row)), &n)
			d := err(c, "Z0404", span, "raising `%s` is not allowed here: the declared errors are `%s`", ctor != "" ? ctor : h, allowed[len("Error<"):len(allowed) - 1])
			diag.with_help(d, "add `%s` to the constructor set in the `Fail<...>` annotation, or handle it here", ctor != "" ? ctor : h)
			return
		}
		if missing_from_declared(c, u, h, span) do return
		d := err(c, "Z0301", span, "this raises `%s`, but `%s` is raised with different type arguments elsewhere in the same function", type_string(s, t, &n), h)
		_ = d
	}
}

solve_pending_members :: proc(c: ^Checker) {
	pending := c.pending_members
	c.pending_members = {}
	for pm in pending {
		if _, ok := type_head(c, pm.t); ok {
			union_add(c, pm.u, pm.t, pm.span, pm.ctor)
			continue
		}
		saved := c.sink.current
		c.sink.current = pm.file
		d := err(c, "Z0411", pm.span, "the type of the error raised here is not known")
		diag.with_help(d, "errors are typed by their declaration: raise a constructor (`fail(NotFound(id))`) or annotate the parameter holding the error")
		c.sink.current = saved
	}
}

// When the closed union `u` (a declared `Fail<...>`) has no member `head` at all, reports that
// as Z0404, with a fix that adds it to the annotation; false when that isn't the problem.
missing_from_declared :: proc(c: ^Checker, u: Type_Id, head: string, span: Span) -> bool {
	s := &c.s
	r := resolve(s, u)
	names := make([dynamic]string, context.temp_allocator)
	for s.nodes[r].kind == .Row_Ext {
		if s.nodes[r].name == head do return false
		append(&names, s.nodes[r].name)
		r = resolve(s, s.nodes[r].b)
	}
	if s.nodes[r].kind == .Var do return false // open: anything may join
	declared := strings.join(names[:], " | ", context.temp_allocator)
	d := err(c, "Z0404", span, "`%s` is raised here, but the declared errors are `%s`", head, declared)
	diag.with_help(d, "handle it here, or add it to the `Fail<...>` annotation")
	if g, ok := c.globals[c.cur_decl]; ok && g.fn_decl != nil && g.fn_decl.eff_ann != nil {
		for l in g.fn_decl.eff_ann.labels {
			if nt, is := l.v.(syntax.Named_T); is && nt.name == "Fail" && l.span.hi > l.span.lo {
				diag.with_fix(d, fmt.tprintf("add `%s` to `Fail<…>`", head), Span{l.span.hi - 1, l.span.hi - 1}, fmt.tprintf(" | %s", head), .Review)
			}
		}
	}
	return true
}

union_members :: proc(c: ^Checker, u: Type_Id) -> [dynamic]Member {
	out := make([dynamic]Member, context.temp_allocator)
	r := resolve(&c.s, u)
	for c.s.nodes[r].kind == .Row_Ext {
		nd := c.s.nodes[r]
		m := Member{head = nd.name, ty = nd.a, payload = nd.a}
		if pn := node(&c.s, nd.a); pn.kind == .Con && pn.name == MEMBER && len(pn.args) == 2 {
			m.ty = pn.args[0]
			if type_ctors(c, m.ty) != nil do m.set = pn.args[1]
		}
		append(&out, m)
		r = resolve(&c.s, nd.b)
	}
	return out
}

// Requires the context row `eff` to allow raising union member `payload` (forwarding).
require_member :: proc(c: ^Checker, eff: Type_Id, head: string, payload: Type_Id, span: Span) {
	s := &c.s
	u := new_var(s, c.level, true)
	if !unify(s, eff, row_ext(s, UNION_EFFECT, con(s, "$args", u), new_var(s, c.level, true))) {
		n: Namer
		d := err(c, "Z0404", span, "the errors `%s` reach here, but `Fail` is not allowed (effects in scope: `%s`)", head, type_string(s, eff, &n))
		diag.with_help(d, "handle them, or add `Fail<%s>` to the function's `! {{...}}` annotation", head)
		return
	}
	if !unify(s, u, row_ext(s, head, payload, new_var(s, c.level, true))) {
		n: Namer
		pl := type_string(s, con(s, "Error", row_ext(s, head, payload, s.t_empty_row)), &n)
		d := err(c, "Z0404", span, "the errors `%s` reach here, but this context does not allow all of them", pl[len("Error<"):len(pl) - 1])
		diag.with_help(d, "handle them, or widen the `Fail<...>` annotation")
	}
}

// Requires the context row `eff` to allow raising `t`.
require_fail :: proc(c: ^Checker, eff, t: Type_Id, span: Span, ctor := "") {
	s := &c.s
	u := new_var(s, c.level, true)
	payload := con(s, "$args", u)
	if !unify(s, eff, row_ext(s, UNION_EFFECT, payload, new_var(s, c.level, true))) {
		n: Namer
		d := err(c, "Z0404", span, "raising `%s` is not allowed here (effects in scope: `%s`)", type_string(s, t, &n), type_string(s, eff, &n))
		diag.with_help(d, "add `Fail<%s>` to the function's `! {{...}}` annotation, or remove the annotation", type_string(s, t, &n))
		return
	}
	pn := node(s, payload)
	tn := node(s, t)
	if tn.kind == .Con && tn.name == "Error" && len(tn.args) == 1 && node(s, tn.args[0]).is_row {
		// re-raising a caught union: every member flows outward (error polymorphism)
		merge_union(c, pn.args[0], tn.args[0], span)
		return
	}
	union_add(c, pn.args[0], t, span, ctor)
}

// Makes union row `into` contain every member of union row `from` (and its open tail).
merge_union :: proc(c: ^Checker, into, from: Type_Id, span: Span) {
	s := &c.s
	r := resolve(s, from)
	for s.nodes[r].kind == .Row_Ext {
		nd := s.nodes[r]
		// the members' constructor sets join this union's (a declared, closed set of a
		// callee is "at most these" there, and widens here)
		if !unify(s, into, row_ext(s, nd.name, open_member(c, nd.a), new_var(s, c.level, true))) && !missing_from_declared(c, into, nd.name, span) {
			err(c, "Z0301", span, "re-raising errors whose types conflict with this context's `Fail` (`%s`)", nd.name)
		}
		r = resolve(s, nd.b)
	}
	if s.nodes[r].kind == .Var && resolve(s, into) != r do unify(s, r, into)
}

// A member payload whose constructor set is open: same labels, fresh tail.
@(private)
open_member :: proc(c: ^Checker, payload: Type_Id) -> Type_Id {
	s := &c.s
	pn := node(s, payload)
	if pn.kind != .Con || pn.name != MEMBER || len(pn.args) != 2 do return payload
	labels := row_labels(s, pn.args[1])
	set := new_var(s, c.level, true)
	for i := len(labels) - 1; i >= 0; i -= 1 do set = row_ext(s, labels[i], s.t_unit, set)
	return con(s, MEMBER, pn.args[0], set)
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
	ctors: map[string]map[string]bool, // variant members: constructors fully handled (§5.3)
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
	cov := Fail_Coverage{heads = make(map[string]bool), types = make(map[string]Type_Id), ctors = make(map[string]map[string]bool)}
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
		} else if cpat := clause_ctor(pat); cpat != nil {
			// a constructor, or alternatives of one error type: `NotFound(_) | Gone`
			if ci, ok := resolve_ctor_pattern(c, cpat, raised_type_hint(c, cpat.v.(syntax.Ctor_P).name, members)); ok {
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
				ctor := ""
				if cp := clause_ctor(pat); cp != nil && cp == pat do ctor = cp.v.(syntax.Ctor_P).name
				union_add(c, union_of(c, eargs), t, pat.span, ctor)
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
			if clause_ctor(pat) != nil do r[0] = lower_pat(c, pat)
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
		// which constructors the clauses cover completely: those leave the union (§5.3)
		t := cov.types[head]
		if cs := type_ctors(c, t); cs != nil {
			handled := make(map[string]bool)
			tn := node(s, t).name
			for name in cs {
				ci := c.ctors[fmt.tprintf("%s.%s", tn, name)]
				args := make([]^SPat, ci.arity, context.temp_allocator)
				for j in 0 ..< ci.arity do args[j] = &WILD
				q := make([]^SPat, 1, context.temp_allocator)
				q[0] = new(SPat, context.temp_allocator)
				q[0]^ = SPat{kind = .Ctor, name = ci.key, group = tn, args = args}
				if !useful(c, rs, q) do handled[name] = true
			}
			cov.ctors[strings.clone(head)] = handled
		}
	}
	return cov
}

// Forwards every raised member that `cov` does not fully handle to the outer row.
forward_fail :: proc(c: ^Checker, members: []Member, cov: Fail_Coverage, outer: Type_Id, span: Span) {
	s := &c.s
	if cov.all do return
	for m in members {
		if cov.heads[m.head] do continue
		handled, has := cov.ctors[m.head]
		if !has || m.set == 0 || len(handled) == 0 {
			require_member(c, outer, m.head, m.payload, span)
			continue
		}
		// subtract the handled constructors. Everything the handled code raises is known
		// now, so its set is closed before the rest is forwarded.
		tail := row_tail(s, m.set)
		if s.nodes[tail].kind == .Var do unify(s, tail, s.t_empty_row)
		remaining := make([dynamic]string, context.temp_allocator)
		for l in row_labels(s, m.set) do if !handled[l] do append(&remaining, l)
		if len(remaining) == 0 do continue
		set := new_var(s, c.level, true)
		for i := len(remaining) - 1; i >= 0; i -= 1 do set = row_ext(s, remaining[i], s.t_unit, set)
		require_member(c, outer, m.head, con(s, MEMBER, m.ty, set), span)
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

// The constructor pattern a `Fail.raise` clause names: the pattern itself, or the first
// alternative of an or-pattern whose alternatives are all constructors (checking the clause
// then holds them to one error type). nil for any other pattern.
@(private)
clause_ctor :: proc(pat: ^syntax.Pattern) -> ^syntax.Pattern {
	#partial switch v in pat.v {
	case syntax.Ctor_P: return pat
	case syntax.Or_P:
		for a in v.alts do if _, isc := a.v.(syntax.Ctor_P); !isc do return nil
		return v.alts[0]
	}
	return nil
}
