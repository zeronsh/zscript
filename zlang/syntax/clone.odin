package syntax

// A deep copy of an expression, for elaborations that need one piece of source checked and
// compiled more than once (`Row.map` checks its block at each field's type). What the checker
// writes into the tree (types, resolutions, flags) is reset, so the copy is checked afresh.
// Type annotations are shared: the checker reads them and never changes them.

clone_expr :: proc(e: ^Expr) -> ^Expr {
	if e == nil do return nil
	out := new(Expr)
	out.span = e.span
	switch v in e.v {
	case Ident_E:
		out.v = Ident_E{name = v.name}
	case Int_E:   out.v = v
	case Float_E: out.v = v
	case Str_E:   out.v = v
	case Bool_E:  out.v = v
	case Unit_E:  out.v = v
	case Hole_E:  out.v = v
	case Interp_E:
		n := Interp_E{}
		for x in v.parts do append(&n.parts, clone_expr(x))
		out.v = n
	case List_E:
		n := List_E{}
		for x in v.elems do append(&n.elems, clone_expr(x))
		out.v = n
	case Record_E:
		n := Record_E{spread = clone_expr(v.spread)}
		for f in v.fields do append(&n.fields, Field_Init{name = f.name, span = f.span, value = clone_expr(f.value)})
		out.v = n
	case Field_E:
		out.v = Field_E{object = clone_expr(v.object), name = v.name, name_span = v.name_span}
	case Index_E:
		out.v = Index_E{object = clone_expr(v.object), index = clone_expr(v.index)}
	case Call_E:
		n := Call_E{callee = clone_expr(v.callee)}
		for a in v.args do append(&n.args, clone_expr(a))
		out.v = n
	case Lambda_E:
		n := Lambda_E{body = clone_expr(v.body), is_block = v.is_block, from_use = v.from_use, once = v.once, closer = v.closer}
		for p in v.params do append(&n.params, Param{name = p.name, span = p.span, ann = p.ann})
		out.v = n
	case Binary_E:
		out.v = Binary_E{op = v.op, lhs = clone_expr(v.lhs), rhs = clone_expr(v.rhs)}
	case Unary_E:
		out.v = Unary_E{op = v.op, operand = clone_expr(v.operand)}
	case If_E:
		out.v = If_E{cond = clone_expr(v.cond), then_b = clone_expr(v.then_b), else_b = clone_expr(v.else_b)}
	case Match_E:
		n := Match_E{scrutinee = clone_expr(v.scrutinee), binding = v.binding}
		for a in v.arms do append(&n.arms, Arm{pat = clone_pattern(a.pat), guard = clone_expr(a.guard), body = clone_expr(a.body)})
		out.v = n
	case Block_E:
		n := Block_E{}
		for st in v.stmts {
			switch s in st {
			case ^Expr:
				append(&n.stmts, clone_expr(s))
			case ^Let_S:
				l := new(Let_S)
				l^ = Let_S{name = s.name, name_span = s.name_span, value = clone_expr(s.value), ann = s.ann, span = s.span}
				append(&n.stmts, l)
			case ^Fn_Decl:
				fd := new(Fn_Decl)
				fd^ = Fn_Decl{name = s.name, owner = s.owner, span = s.span, name_span = s.name_span, ret_ann = s.ret_ann, eff_ann = s.eff_ann, body = clone_expr(s.body), doc = s.doc, is_local = s.is_local}
				for p in s.params do append(&fd.params, Param{name = p.name, span = p.span, ann = p.ann})
				for a in s.attrs do append(&fd.attrs, a)
				append(&n.stmts, fd)
			}
		}
		out.v = n
	case Handle_E:
		n := Handle_E{body = clone_expr(v.body)}
		for it in v.items {
			switch x in it {
			case Handler_Ref:
				r := Handler_Ref{name = x.name, span = x.span}
				for a in x.args do append(&r.args, clone_expr(a))
				append(&n.items, r)
			case ^Clause:
				cl := new(Clause)
				cl^ = Clause{effect = x.effect, op = x.op, resume = x.resume, body = clone_expr(x.body), span = x.span}
				for p in x.params do append(&cl.params, Param{name = p.name, span = p.span, ann = p.ann})
				for pt in x.pats do append(&cl.pats, clone_pattern(pt))
				append(&n.items, cl)
			case Handler_Val:
				append(&n.items, Handler_Val{name = x.name, span = x.span, value = clone_expr(x.value)})
			}
		}
		out.v = n
	}
	return out
}

clone_pattern :: proc(p: ^Pattern) -> ^Pattern {
	if p == nil do return nil
	out := new(Pattern)
	out.span = p.span
	switch v in p.v {
	case Wild_P:  out.v = v
	case Bind_P:  out.v = v
	case Int_P:   out.v = v
	case Str_P:   out.v = v
	case Bool_P:  out.v = v
	case Unit_P:  out.v = v
	case Ctor_P:
		n := Ctor_P{name = v.name}
		for a in v.args do append(&n.args, clone_pattern(a))
		out.v = n
	case Record_P:
		n := Record_P{tuple = v.tuple}
		for f in v.fields do append(&n.fields, Field_Pat{name = f.name, pat = clone_pattern(f.pat)})
		out.v = n
	case List_P:
		n := List_P{rest = clone_pattern(v.rest)}
		for x in v.elems do append(&n.elems, clone_pattern(x))
		out.v = n
	case Or_P:
		n := Or_P{}
		for a in v.alts do append(&n.alts, clone_pattern(a))
		out.v = n
	}
	return out
}
