package check

import "../diag"
import "../syntax"
import "core:fmt"
import "core:strings"

// Idiom lints (spec §13.1): one obvious way. Each lint is a warning with a stable code and,
// wherever the rewrite is exact, a machine-applicable fix. They run on user files only.

lint_module :: proc(c: ^Checker, m: ^syntax.Module, src: string) {
	c.sink.current = m.file
	for item in m.items {
		#partial switch it in item {
		case ^syntax.Fn_Decl:
			lint_expr(c, it.body, src)
		case ^syntax.Let_S:
			lint_expr(c, it.value, src)
		case ^syntax.Test_Decl:
			lint_expr(c, it.body, src)
		case ^syntax.Handler_Decl:
			lint_expr(c, it.init_expr, src)
			for cl in it.clauses do lint_expr(c, cl.body, src)
		}
	}
}

@(private)
text_of :: proc(src: string, e: ^syntax.Expr) -> string {
	return src[e.span.lo:e.span.hi]
}

// Builtins that have an idiomatic method form.
METHOD_FORMS := [?][2]string {
	{"list_len", "len"}, {"list_push", "push"}, {"list_slice", "slice"}, {"list_get", "get"},
	{"str_len", "len"}, {"str_split", "split"}, {"str_contains", "contains"}, {"str_trim", "trim"},
	{"str_chars", "chars"}, {"str_slice", "slice"}, {"str_to_upper", "upper"}, {"str_to_lower", "lower"},
	{"str_join", "join"}, {"to_float", "toFloat"}, {"to_int", "toInt"},
}

@(private)
lint_expr :: proc(c: ^Checker, e: ^syntax.Expr, src: string) {
	if e == nil do return
	switch &v in e.v {
	case syntax.Ident_E, syntax.Int_E, syntax.Float_E, syntax.Str_E, syntax.Bool_E, syntax.Unit_E, syntax.Hole_E:
	case syntax.Interp_E:
		for x in v.parts do lint_expr(c, x, src)
	case syntax.List_E:
		for x in v.elems do lint_expr(c, x, src)
	case syntax.Record_E:
		lint_expr(c, v.spread, src)
		for f in v.fields do lint_expr(c, f.value, src)
	case syntax.Field_E:
		// `t._0` → `t.0`: the tuple field's surface name
		if is_tuple_field(v.name) && int(v.name_span.hi) <= len(src) && v.name_span.lo < v.name_span.hi && src[v.name_span.lo] == '_' {
			d := diag.warning(c.sink, "Z0609", v.name_span, "tuple fields are written `.%s`", v.name[1:])
			diag.with_fix(d, fmt.tprintf("write `.%s`", v.name[1:]), v.name_span, v.name[1:])
		}
		lint_expr(c, v.object, src)
	case syntax.Index_E:
		lint_expr(c, v.object, src)
		lint_expr(c, v.index, src)
	case syntax.Call_E:
		lint_call(c, e, &v, src)
		lint_expr(c, v.callee, src)
		for a in v.args do lint_expr(c, a, src)
	case syntax.Lambda_E:
		lint_expr(c, v.body, src)
	case syntax.Binary_E:
		// x == true / x == false
		if v.op == .Eq || v.op == .Neq {
			if b, isb := v.rhs.v.(syntax.Bool_E); isb {
				keep := (v.op == .Eq) == b.value
				repl := keep ? text_of(src, v.lhs) : fmt.tprintf("not %s", text_of(src, v.lhs))
				d := diag.warning(c.sink, "Z0601", e.span, "comparing with `%v` is redundant", b.value)
				diag.with_fix(d, fmt.tprintf("write `%s`", repl), e.span, repl)
			}
		}
		lint_expr(c, v.lhs, src)
		lint_expr(c, v.rhs, src)
	case syntax.Unary_E:
		// not (a == b) → a != b
		if v.op == .Not {
			if inner, isb := v.operand.v.(syntax.Binary_E); isb && (inner.op == .Eq || inner.op == .Neq) {
				op := inner.op == .Eq ? "!=" : "=="
				repl := fmt.tprintf("%s %s %s", text_of(src, inner.lhs), op, text_of(src, inner.rhs))
				d := diag.warning(c.sink, "Z0602", e.span, "negated comparison")
				diag.with_fix(d, fmt.tprintf("write `%s`", repl), e.span, repl)
			}
		}
		lint_expr(c, v.operand, src)
	case syntax.If_E:
		// if c then true else false end → c
		if v.else_b != nil {
			t, tok := single_bool(v.then_b)
			f, fok := single_bool(v.else_b)
			if tok && fok && t != f {
				cond := text_of(src, v.cond)
				repl := t ? cond : fmt.tprintf("not (%s)", cond)
				if b, isb := v.cond.v.(syntax.Binary_E); t && isb && (b.op == .And || b.op == .Or) && cond[0] != '(' {
					repl = fmt.tprintf("(%s)", cond) // the `if` was atomic; `a or b` in its place may not be
				}
				d := diag.warning(c.sink, "Z0603", e.span, "this `if` just returns its condition")
				diag.with_fix(d, fmt.tprintf("write `%s`", repl), e.span, repl)
			}
		}
		lint_expr(c, v.cond, src)
		lint_expr(c, v.then_b, src)
		lint_expr(c, v.else_b, src)
	case syntax.Match_E:
		lint_unwrap_or(c, e, &v, src)
		lint_expr(c, v.scrutinee, src)
		for a in v.arms {
			lint_expr(c, a.guard, src)
			lint_expr(c, a.body, src)
		}
	case syntax.Block_E:
		for st in v.stmts {
			switch s in st {
			case ^syntax.Expr:    lint_expr(c, s, src)
			case ^syntax.Let_S:   lint_expr(c, s.value, src)
			case ^syntax.Fn_Decl: lint_expr(c, s.body, src)
			}
		}
	case syntax.Handle_E:
		lint_expr(c, v.body, src)
		for item in v.items {
			if cl, ok := item.(^syntax.Clause); ok do lint_expr(c, cl.body, src)
		}
	}
}

@(private)
single_bool :: proc(e: ^syntax.Expr) -> (bool, bool) {
	x := e
	if b, isb := x.v.(syntax.Block_E); isb && len(b.stmts) == 1 {
		if inner, ise := b.stmts[0].(^syntax.Expr); ise do x = inner
	}
	if lit, ok := x.v.(syntax.Bool_E); ok do return lit.value, true
	return false, false
}

@(private)
lint_call :: proc(c: ^Checker, e: ^syntax.Expr, v: ^syntax.Call_E, src: string) {
	if v.kind == .Global && v.target == "dbg" {
		d := diag.warning(c.sink, "Z0607", e.span, "`dbg` is a debugging aid; remove it before committing")
		if len(v.args) > 0 do diag.with_fix(d, "keep only the expression", e.span, text_of(src, v.args[0]))
	}
	// `use x = xs.each()`: the rest of the block becomes a loop body, which a reader of the
	// flat code doesn't expect (spec §2.4)
	if n := len(v.args); n > 0 && v.kind == .Global {
		if lam, ok := v.args[n - 1].v.(syntax.Lambda_E); ok && lam.from_use {
			switch v.target {
			case "List.each", "List.map", "List.filter", "List.flatMap", "loop", "while", "for":
				d := diag.warning(c.sink, "Z0608", e.span, "`use` with `%s` runs the rest of the block once per iteration", v.target)
				diag.with_help(d, "write the loop with an explicit `do ... end` block, so the repeated code is visibly inside it")
			}
		}
	}
	// internal builtins called directly: use the method
	if v.kind == .Builtin && len(v.args) > 0 && !v.injected {
		for pair in METHOD_FORMS {
			if pair[0] != v.target do continue
			recv := text_of(src, v.args[0])
			rest := make([dynamic]string, context.temp_allocator)
			for a in v.args[1:] do append(&rest, text_of(src, a))
			repl := fmt.tprintf("%s.%s(%s)", recv, pair[1], strings.join(rest[:], ", ", context.temp_allocator))
			if pair[0] == "list_get" do repl = fmt.tprintf("%s[%s]", recv, strings.join(rest[:], ", ", context.temp_allocator))
			d := diag.warning(c.sink, "Z0604", e.span, "`%s` is an internal builtin; use the method", v.target)
			diag.with_fix(d, fmt.tprintf("write `%s`", repl), e.span, repl)
			return
		}
	}
	// xs.fold(0, (a, b) => a + b) → xs.sum()
	if v.kind == .Global && v.target == "List.fold" && v.injected && len(v.args) == 3 {
		init, isi := v.args[1].v.(syntax.Int_E)
		lam, isl := v.args[2].v.(syntax.Lambda_E)
		if isi && init.value == 0 && isl && len(lam.params) == 2 {
			if body, isb := lam.body.v.(syntax.Binary_E); isb && body.op == .Plus {
				l, lok := body.lhs.v.(syntax.Ident_E)
				r, rok := body.rhs.v.(syntax.Ident_E)
				if lok && rok && l.name == lam.params[0].name && r.name == lam.params[1].name {
					repl := fmt.tprintf("%s.sum()", text_of(src, v.args[0]))
					d := diag.warning(c.sink, "Z0605", e.span, "this fold is `.sum()`")
					diag.with_fix(d, fmt.tprintf("write `%s`", repl), e.span, repl)
				}
			}
		}
	}
}

// match o with Some(x) then x None then d end → o.unwrapOr(d)
@(private)
lint_unwrap_or :: proc(c: ^Checker, e: ^syntax.Expr, v: ^syntax.Match_E, src: string) {
	if len(v.arms) != 2 || v.arms[0].guard != nil || v.arms[1].guard != nil do return
	some_arm, none_arm := -1, -1
	for arm, i in v.arms {
		cp, ok := arm.pat.v.(syntax.Ctor_P)
		if !ok do return
		if cp.name == "Option.Some" && len(cp.args) == 1 do some_arm = i
		else if cp.name == "Option.None" do none_arm = i
	}
	if some_arm < 0 || none_arm < 0 do return
	bind, isb := v.arms[some_arm].pat.v.(syntax.Ctor_P).args[0].v.(syntax.Bind_P)
	if !isb do return
	body := v.arms[some_arm].body
	if b, isblk := body.v.(syntax.Block_E); isblk && len(b.stmts) == 1 {
		if inner, ise := b.stmts[0].(^syntax.Expr); ise do body = inner
	}
	id, isid := body.v.(syntax.Ident_E)
	if !isid || id.name != bind.name do return
	default_e := v.arms[none_arm].body
	if b, isblk := default_e.v.(syntax.Block_E); isblk && len(b.stmts) == 1 {
		if inner, ise := b.stmts[0].(^syntax.Expr); ise do default_e = inner
	}
	// `unwrapOr` evaluates its argument first: only a default with no effects and no cost
	// may move there (`None then fail(…)` must stay a `match`, or it fails every time)
	if !value_like(default_e) do return
	repl := fmt.tprintf("%s.unwrapOr(%s)", text_of(src, v.scrutinee), strings.trim_space(text_of(src, default_e)))
	if strings.contains(repl, "\n") do return
	d := diag.warning(c.sink, "Z0606", e.span, "this `match` is `.unwrapOr(...)`")
	diag.with_fix(d, fmt.tprintf("write `%s`", repl), e.span, repl)
}

// An expression whose evaluation can't be observed: literals, names, field reads, and
// constructors, lists and records of those. Moving it earlier changes nothing.
@(private)
value_like :: proc(e: ^syntax.Expr) -> bool {
	if e == nil do return false
	#partial switch v in e.v {
	case syntax.Int_E, syntax.Float_E, syntax.Str_E, syntax.Bool_E, syntax.Unit_E, syntax.Ident_E:
		return true
	case syntax.Field_E:
		return value_like(v.object)
	case syntax.List_E:
		for x in v.elems do if !value_like(x) do return false
		return true
	case syntax.Record_E:
		if v.spread != nil && !value_like(v.spread) do return false
		for f in v.fields do if !value_like(f.value) do return false
		return true
	case syntax.Call_E:
		id, isid := v.callee.v.(syntax.Ident_E)
		if !isid || len(id.name) == 0 || id.name[0] < 'A' || id.name[0] > 'Z' do return false // only constructors
		for a in v.args do if !value_like(a) do return false
		return true
	}
	return false
}
