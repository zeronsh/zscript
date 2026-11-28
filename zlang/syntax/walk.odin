package syntax

// A pre-order walk over an expression and everything inside it: `visit` is called on each
// expression with its parent's context, and returns false to skip that expression's children.
// Statements' expressions (a `let`'s value, a local `fn`'s body) and handler clauses' bodies
// are visited too; `inside_fn` tells `visit` that the expression is inside a lambda or a local
// function (code that may run after its surroundings are gone).
Walk_Visit :: #type proc(e: ^Expr, inside_fn: bool, data: rawptr) -> bool

walk :: proc(e: ^Expr, visit: Walk_Visit, data: rawptr, inside_fn := false) {
	if e == nil || !visit(e, inside_fn, data) do return
	switch &v in e.v {
	case Ident_E, Int_E, Float_E, Str_E, Bool_E, Unit_E, Hole_E:
	case Interp_E:
		for x in v.parts do walk(x, visit, data, inside_fn)
	case List_E:
		for x in v.elems do walk(x, visit, data, inside_fn)
	case Record_E:
		walk(v.spread, visit, data, inside_fn)
		for f in v.fields do walk(f.value, visit, data, inside_fn)
	case Field_E:
		walk(v.object, visit, data, inside_fn)
	case Index_E:
		walk(v.object, visit, data, inside_fn)
		walk(v.index, visit, data, inside_fn)
	case Call_E:
		walk(v.callee, visit, data, inside_fn)
		for x in v.args do walk(x, visit, data, inside_fn)
	case Lambda_E:
		walk(v.body, visit, data, true)
	case Binary_E:
		walk(v.lhs, visit, data, inside_fn)
		walk(v.rhs, visit, data, inside_fn)
	case Unary_E:
		walk(v.operand, visit, data, inside_fn)
	case If_E:
		walk(v.cond, visit, data, inside_fn)
		walk(v.then_b, visit, data, inside_fn)
		walk(v.else_b, visit, data, inside_fn)
	case Match_E:
		walk(v.scrutinee, visit, data, inside_fn)
		for a in v.arms {
			walk(a.guard, visit, data, inside_fn)
			walk(a.body, visit, data, inside_fn)
		}
	case Block_E:
		for st in v.stmts {
			switch s in st {
			case ^Expr:    walk(s, visit, data, inside_fn)
			case ^Let_S:   walk(s.value, visit, data, inside_fn)
			case ^Fn_Decl: walk(s.body, visit, data, true)
			}
		}
	case Handle_E:
		walk(v.body, visit, data, inside_fn)
		for it in v.items {
			switch x in it {
			case Handler_Ref: for a in x.args do walk(a, visit, data, inside_fn)
			case ^Clause:     walk(x.body, visit, data, true)
			case Handler_Val:
			}
		}
	}
}

// Whether `name` occurs in `e` only as the callee of calls (`resume(x)`), never as a value and
// never inside a lambda or local function: then whatever it names cannot outlive `e`.
only_called :: proc(e: ^Expr, name: string) -> bool {
	State :: struct {
		name:    string,
		ok:      bool,
		callees: map[^Expr]bool,
	}
	st := State{name = name, ok = true}
	st.callees.allocator = context.temp_allocator
	walk(e, proc(e: ^Expr, inside_fn: bool, data: rawptr) -> bool {
		st := (^State)(data)
		#partial switch v in e.v {
		case Call_E:
			if id, isid := v.callee.v.(Ident_E); isid && id.name == st.name do st.callees[v.callee] = true
		case Ident_E:
			if v.name == st.name && (inside_fn || !(e in st.callees)) do st.ok = false
		}
		return st.ok
	}, &st)
	return st.ok
}
