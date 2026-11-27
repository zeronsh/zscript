package check

import "../diag"
import "../syntax"
import "core:fmt"

// A prelude loop called with a literal block, whose `break()`/`continue()` calls aimed at it
// are all lexical (none inside a nested function, where they would be performed through the
// loop's handler), is compiled to a jump loop. Anything else keeps the library semantics.
LOOP_FNS :: []string{"for", "List.each", "while", "loop"}

loop_block_arity :: proc(target: string) -> int {
	switch target {
	case "for", "List.each": return 1
	}
	return 0
}

is_inlinable_loop :: proc(v: ^syntax.Call_E) -> bool {
	if v.kind != .Global || len(v.args) == 0 do return false
	ok := false
	for t in LOOP_FNS do if t == v.target do ok = true
	if !ok do return false
	lam, isl := v.args[len(v.args) - 1].v.(syntax.Lambda_E)
	if !isl || len(lam.params) != loop_block_arity(v.target) do return false
	if v.target == "while" {
		cond, isc := v.args[0].v.(syntax.Lambda_E)
		if !isc || len(cond.params) != 0 do return false
		if ctl_escapes(cond.body, false) do return false
	}
	return !ctl_escapes(lam.body, false)
}

// Does `e` contain a break()/continue() that targets the enclosing loop from inside a
// nested function? `nested` is true once inside one.
ctl_escapes :: proc(e: ^syntax.Expr, nested: bool) -> bool {
	if e == nil do return false
	switch &v in e.v {
	case syntax.Ident_E:
		// `break`/`continue` passed as a value could be called from anywhere
		if v.res == .Global_Fn && (v.name == "break" || v.name == "continue") do return true
	case syntax.Int_E, syntax.Float_E, syntax.Str_E, syntax.Bool_E, syntax.Unit_E, syntax.Hole_E:
	case syntax.Interp_E:
		for x in v.parts do if ctl_escapes(x, nested) do return true
	case syntax.List_E:
		for x in v.elems do if ctl_escapes(x, nested) do return true
	case syntax.Record_E:
		if ctl_escapes(v.spread, nested) do return true
		for f in v.fields do if ctl_escapes(f.value, nested) do return true
	case syntax.Field_E:
		return ctl_escapes(v.object, nested)
	case syntax.Index_E:
		return ctl_escapes(v.object, nested) || ctl_escapes(v.index, nested)
	case syntax.Call_E:
		if v.kind == .Global && (v.target == "break" || v.target == "continue") do return nested
		if v.ctl_value do return true // `body(x)` where `body` may `break()`: it needs a real handler
		if is_inlinable_loop(&v) {
			// an inner inlined loop owns the break/continue in its own block
			for a, i in v.args {
				if i == len(v.args) - 1 do continue
				if lam, isl := a.v.(syntax.Lambda_E); isl && v.target == "while" && i == 0 {
					if ctl_escapes(lam.body, nested) do return true
					continue
				}
				if ctl_escapes(a, nested) do return true
			}
			return false
		}
		if ctl_escapes(v.callee, nested) do return true
		for a in v.args do if ctl_escapes(a, nested) do return true
	case syntax.Lambda_E:
		return ctl_escapes(v.body, true)
	case syntax.Binary_E:
		return ctl_escapes(v.lhs, nested) || ctl_escapes(v.rhs, nested)
	case syntax.Unary_E:
		return ctl_escapes(v.operand, nested)
	case syntax.If_E:
		return ctl_escapes(v.cond, nested) || ctl_escapes(v.then_b, nested) || ctl_escapes(v.else_b, nested)
	case syntax.Match_E:
		if ctl_escapes(v.scrutinee, nested) do return true
		for a in v.arms do if ctl_escapes(a.guard, nested) || ctl_escapes(a.body, nested) do return true
	case syntax.Block_E:
		for st in v.stmts {
			switch s in st {
			case ^syntax.Expr:    if ctl_escapes(s, nested) do return true
			case ^syntax.Let_S:   if ctl_escapes(s.value, nested) do return true
			case ^syntax.Fn_Decl: if ctl_escapes(s.body, true) do return true
			}
		}
	case syntax.Handle_E:
		if ctl_escapes(v.body, true) do return true
		for item in v.items {
			if cl, ok := item.(^syntax.Clause); ok && ctl_escapes(cl.body, true) do return true
			if ref, isr := item.(syntax.Handler_Ref); isr do for a in ref.args do if ctl_escapes(a, nested) do return true
		}
	}
	return false
}


// ---------------------------------------------------------------- attributes

// Attributes request guarantees (spec §2.1); each is proved here or reported. `#tail`: every
// call of the function to itself is in tail position (so it runs in constant stack).
// `#inline_blocks`: every prelude loop with a literal block in the body compiles to a jump
// loop (§8.5).
check_attributes :: proc(c: ^Checker, modules: []^syntax.Module) {
	for m in modules {
		if m.file == 0 do continue
		c.cur_file = m.file
		c.sink.current = m.file
		for item in m.items {
			fd, ok := item.(^syntax.Fn_Decl)
			if !ok do continue
			key := fd.owner != "" ? fmt.tprintf("%s.%s", fd.owner, fd.name) : fmt.tprintf("%s%s", c.file_prefix[m.file], fd.name)
			for a in fd.attrs {
				switch a {
				case "tail":
					tail_calls(c, fd.body, key, true)
				case "inline_blocks":
					inline_blocks(c, fd.body)
				case "scoped":
					d := err(c, "Z0441", fd.name_span, "`#scoped` is the library's promise that a function's blocks don't outlive the call; it can't be proved for a program's function yet (register 104)")
					diag.with_help(d, "spawn the blocks into an `Async.scope` written where the resources are owned: `Async.scope do Async.spawn do ... end end`")
				case "fip":
					d := err(c, "Z0441", fd.name_span, "`#fip` (functional in place) can't be proved yet: it needs Perceus reuse analysis (spec §10), which the bootstrap does not have")
					diag.with_help(d, "remove the attribute for now; attributes never change meaning, so the program is the same without it")
				case:
					d := err(c, "Z0441", fd.name_span, "unknown attribute `#%s`", a)
					diag.with_help(d, "attributes: `#tail` (self-calls in tail position), `#inline_blocks` (loops compile to jumps), `#fip`")
				}
			}
		}
	}
}

// Reports self-calls of `key` that are not in tail position.
@(private)
tail_calls :: proc(c: ^Checker, e: ^syntax.Expr, key: string, tail: bool) {
	if e == nil do return
	switch &v in e.v {
	case syntax.Ident_E, syntax.Int_E, syntax.Float_E, syntax.Str_E, syntax.Bool_E, syntax.Unit_E, syntax.Hole_E:
	case syntax.Interp_E:
		for x in v.parts do tail_calls(c, x, key, false)
	case syntax.List_E:
		for x in v.elems do tail_calls(c, x, key, false)
	case syntax.Record_E:
		tail_calls(c, v.spread, key, false)
		for f in v.fields do tail_calls(c, f.value, key, false)
	case syntax.Field_E:
		tail_calls(c, v.object, key, false)
	case syntax.Index_E:
		tail_calls(c, v.object, key, false)
		tail_calls(c, v.index, key, false)
	case syntax.Call_E:
		if v.kind == .Global && v.target == key && !tail {
			d := err(c, "Z0442", e.span, "`#tail`: this call of `%s` is not in tail position, so it uses stack", key)
			diag.with_help(d, "make it the last thing the function does, e.g. with an accumulator parameter: `fn count(n, acc) ... count(n - 1, acc + 1) end`")
		}
		tail_calls(c, v.callee, key, false)
		for a in v.args do tail_calls(c, a, key, false)
	case syntax.Lambda_E:
		tail_calls(c, v.body, key, false)
	case syntax.Binary_E:
		// `a and f(x)` / `a or f(x)`: the right operand is not a tail call (its result is tested)
		tail_calls(c, v.lhs, key, false)
		tail_calls(c, v.rhs, key, false)
	case syntax.Unary_E:
		tail_calls(c, v.operand, key, false)
	case syntax.If_E:
		tail_calls(c, v.cond, key, false)
		tail_calls(c, v.then_b, key, tail)
		tail_calls(c, v.else_b, key, tail)
	case syntax.Match_E:
		tail_calls(c, v.scrutinee, key, false)
		for a in v.arms {
			tail_calls(c, a.guard, key, false)
			tail_calls(c, a.body, key, tail)
		}
	case syntax.Block_E:
		for st, i in v.stmts {
			last := i == len(v.stmts) - 1
			switch s in st {
			case ^syntax.Expr:    tail_calls(c, s, key, tail && last)
			case ^syntax.Let_S:   tail_calls(c, s.value, key, false)
			case ^syntax.Fn_Decl: tail_calls(c, s.body, key, false)
			}
		}
	case syntax.Handle_E:
		// the handled body runs under a prompt: a call there returns through it
		tail_calls(c, v.body, key, false)
		for item in v.items {
			#partial switch it in item {
			case ^syntax.Clause:
				tail_calls(c, it.body, key, false)
			case syntax.Handler_Ref:
				for a in it.args do tail_calls(c, a, key, false)
			}
		}
	}
}

// Reports prelude loops with a literal block that can't be compiled to jumps.
@(private)
inline_blocks :: proc(c: ^Checker, e: ^syntax.Expr) {
	if e == nil do return
	switch &v in e.v {
	case syntax.Ident_E, syntax.Int_E, syntax.Float_E, syntax.Str_E, syntax.Bool_E, syntax.Unit_E, syntax.Hole_E:
	case syntax.Interp_E:
		for x in v.parts do inline_blocks(c, x)
	case syntax.List_E:
		for x in v.elems do inline_blocks(c, x)
	case syntax.Record_E:
		inline_blocks(c, v.spread)
		for f in v.fields do inline_blocks(c, f.value)
	case syntax.Field_E:
		inline_blocks(c, v.object)
	case syntax.Index_E:
		inline_blocks(c, v.object)
		inline_blocks(c, v.index)
	case syntax.Call_E:
		is_loop := false
		for t in LOOP_FNS do if t == v.target do is_loop = true
		if v.kind == .Global && is_loop && len(v.args) > 0 {
			if _, isl := v.args[len(v.args) - 1].v.(syntax.Lambda_E); isl && !is_inlinable_loop(&v) {
				d := err(c, "Z0443", e.span, "`#inline_blocks`: this `%s` can't become a jump loop: a `break()` or `continue()` for it is inside a nested function, so it must stay an effect", v.target == "List.each" ? "each" : v.target)
				diag.with_help(d, "move the `break()`/`continue()` out of the nested function (e.g. compute a flag there and test it in the block)")
			}
		}
		inline_blocks(c, v.callee)
		for a in v.args do inline_blocks(c, a)
	case syntax.Lambda_E:
		inline_blocks(c, v.body)
	case syntax.Binary_E:
		inline_blocks(c, v.lhs)
		inline_blocks(c, v.rhs)
	case syntax.Unary_E:
		inline_blocks(c, v.operand)
	case syntax.If_E:
		inline_blocks(c, v.cond)
		inline_blocks(c, v.then_b)
		inline_blocks(c, v.else_b)
	case syntax.Match_E:
		inline_blocks(c, v.scrutinee)
		for a in v.arms {
			inline_blocks(c, a.guard)
			inline_blocks(c, a.body)
		}
	case syntax.Block_E:
		for st in v.stmts {
			switch s in st {
			case ^syntax.Expr:    inline_blocks(c, s)
			case ^syntax.Let_S:   inline_blocks(c, s.value)
			case ^syntax.Fn_Decl: inline_blocks(c, s.body)
			}
		}
	case syntax.Handle_E:
		inline_blocks(c, v.body)
		for item in v.items {
			if cl, ok := item.(^syntax.Clause); ok do inline_blocks(c, cl.body)
		}
	}
}
