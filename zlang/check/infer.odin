package check

import "../diag"
import "../native"
import "../syntax"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"

// Infers the type of `e`. `expected` (optional) drives bidirectional checking of lambdas:
// their parameter types and *latent* effects (spec §4.2 rule 3) come from the expected type.
infer :: proc(c: ^Checker, e: ^syntax.Expr, expected: Type_Id = 0) -> Type_Id {
	t := infer_inner(c, e, expected)
	e.ty = t
	return t
}

@(private)
infer_inner :: proc(c: ^Checker, e: ^syntax.Expr, expected: Type_Id) -> Type_Id {
	s := &c.s
	switch &v in e.v {
	case syntax.Int_E:
		// an `Int`, or a `Float` where the context needs one (Go's untyped constants, Swift's
		// literals): decided now when the expected type is known, else when the component is
		// (solve_num_constraints)
		if expected != 0 {
			if en := node(s, expected); en.kind == .Con {
				if en.name == "Float" {
					e.v = syntax.Float_E{value = f64(v.value)}
					return s.t_float
				}
				return s.t_int
			}
		}
		t := new_var(s, c.level)
		s.nodes[t].lit = true
		append(&c.num_cs, Num_C{t, e.span, .Lit, c.cur_file, e, c.cur_decl})
		return t
	case syntax.Float_E:
		return s.t_float
	case syntax.Str_E:
		return s.t_string
	case syntax.Bool_E:
		return s.t_bool
	case syntax.Unit_E:
		return s.t_unit
	case syntax.Interp_E:
		for p in v.parts do infer(c, p)
		return s.t_string
	case syntax.Hole_E:
		t := expected != 0 ? expected : new_var(s, c.level)
		h := Hole_Info{span = e.span, name = v.name, ty = t, eff = c.eff, file = c.cur_file, clause = c.plain_clause, decl = c.cur_decl}
		for l in c.locals do append(&h.in_scope, l)
		append(&c.holes, h)
		return t
	case syntax.Ident_E:
		if expected != 0 && eta_expand_latent(c, e, expected) do return infer_lambda(c, e, &e.v.(syntax.Lambda_E), expected)
		return infer_ident(c, e, &v, expected)
	case syntax.List_E:
		// the expected element type flows into the elements (a list of blocks gets its
		// blocks' latent effects from the parameter type, like a single block argument)
		elem := new_var(s, c.level)
		elem_expected: Type_Id
		if expected != 0 {
			if en := node(s, expected); en.kind == .Con && en.name == "List" && len(en.args) == 1 do elem_expected = en.args[0]
		}
		for x in v.elems {
			xt := infer(c, x, elem_expected)
			expect_type(c, xt, elem, x.span, "a list element (all elements must have the same type)")
		}
		return list_of(s, elem)
	case syntax.Record_E:
		if name := record_with_defaults(c, &v, expected); name != "" {
			// `{ status: 200 }` where a `Response` is expected: `Response({...})` fills the
			// fields the literal leaves out from their defaults (spec §3.3)
			inner := syntax.new_expr(e.span, e.v)
			call := syntax.Call_E{callee = syntax.new_expr(e.span, syntax.Ident_E{name = name})}
			append(&call.args, inner)
			e.v = call
			return infer_call(c, e, &e.v.(syntax.Call_E), expected)
		}
		return infer_record(c, e, &v, expected)
	case syntax.Field_E:
		return infer_field(c, e, &v)
	case syntax.Index_E:
		ot := infer(c, v.object)
		if on := node(s, ot); on.kind == .Con && on.name == "Bytes" {
			// `b[i]`: a byte, 0 to 255 (spec §20.3)
			call := syntax.Call_E{callee = syntax.new_expr(e.span, syntax.Ident_E{name = "Bytes.at"})}
			append(&call.args, v.object)
			append(&call.args, v.index)
			e.v = call
			return infer_call(c, e, &e.v.(syntax.Call_E), expected)
		}
		if on := node(s, ot); on.kind == .Con && (on.name == "Map" || on.name == "Vector") {
			// `m[k]`: the value at a key; a missing key is a defect, like `xs[i]` out of
			// bounds (`m.get(k)` is the `Option`); `v[i]` on a vector likewise
			call := syntax.Call_E{callee = syntax.new_expr(e.span, syntax.Ident_E{name = on.name == "Map" ? "Map.at" : "Vector.at"})}
			append(&call.args, v.object)
			append(&call.args, v.index)
			e.v = call
			return infer_call(c, e, &e.v.(syntax.Call_E), expected)
		}
		if lit, isstr := v.index.v.(syntax.Str_E); isstr {
			// `user["name"]` (a Python dict, a JS object): a record's field is `user.name`
			on := node(s, ot)
			fields := make([dynamic]string, context.temp_allocator)
			if on.kind == .Record {
				for l in row_labels(s, on.a) do append(&fields, l)
			} else if on.kind == .Con {
				if ti, ok := c.types[on.name]; ok && ti.decl != nil {
					for f in ti.decl.fields do append(&fields, f.name)
				}
			}
			if slice.contains(fields[:], lit.value) {
				d := rerr(c, "Z0208", v.index.span, "a record's field is read with `.%s`, not `[\"%s\"]`", lit.value, lit.value)
				diag.with_fix(d, fmt.tprintf("write `.%s`", lit.value), Span{v.object.span.hi, e.span.hi}, fmt.tprintf(".%s", lit.value), .Machine)
				e.v = syntax.Field_E{object = v.object, name = lit.value, name_span = v.index.span}
				return infer(c, e, expected)
			}
		}
		if on := node(s, ot); on.kind == .Record {
			// `pair[1]` on a tuple: its fields are written by number, `pair.1`
			if lit, isint := v.index.v.(syntax.Int_E); isint {
				labels := row_labels(s, on.a)
				if is_tuple_labels(labels[:]) && lit.value >= 0 && int(lit.value) < len(labels) {
					d := err(c, "Z0301", v.index.span, "a tuple's fields are written by number: `.%d`, not `[%d]`", lit.value, lit.value)
					diag.with_fix(d, fmt.tprintf("write `.%d`", lit.value), Span{v.object.span.hi, e.span.hi}, fmt.tprintf(".%d", lit.value), .Machine)
					e.v = syntax.Field_E{object = v.object, name = fmt.aprintf("_%d", lit.value), name_span = v.index.span}
					return infer(c, e, expected)
				}
			}
		}
		if on := node(s, ot); on.kind == .Con && on.name == "Json" {
			it := infer(c, v.index) // first: it may report, and `d` must stay valid
			d := err(c, "Z0301", v.object.span, "a `Json` value can't be indexed: it may not be an object or an array")
			txt := expr_text(c, v.index)
			diag.with_help(d, "read a field with `j.get(%s)` (an `Option<Json>`), an element with `j.at(i)`; or decode the whole value into a record type: `body: NewUser = Json.decode(text)`", txt)
			if node(s, it).kind == .Con && node(s, it).name == "String" {
				diag.with_fix(d, fmt.tprintf("write `.get(%s)`", txt), Span{v.object.span.hi, e.span.hi}, fmt.tprintf(".get(%s)", txt), .Review)
			}
			return s.t_error
		}
		elem := new_var(s, c.level)
		expect_type(c, ot, list_of(s, elem), v.object.span, "indexing (only lists can be indexed)")
		it := infer(c, v.index)
		expect_type(c, it, s.t_int, v.index.span, "a list index")
		return elem
	case syntax.Call_E:
		return infer_call(c, e, &v, expected)
	case syntax.Lambda_E:
		return infer_lambda(c, e, &v, expected)
	case syntax.Binary_E:
		return infer_binary(c, e, &v)
	case syntax.Unary_E:
		t := infer(c, v.operand)
		if v.op == .Not {
			expect_type(c, t, s.t_bool, v.operand.span, "`not`")
			return s.t_bool
		}
		if v.op == .Tilde {
			expect_type(c, t, s.t_int, v.operand.span, "`~` (bitwise not works on integers)")
			return s.t_int
		}
		append(&c.num_cs, Num_C{t, e.span, .Num, c.cur_file, e, c.cur_decl})
		return t
	case syntax.If_E:
		ct := infer(c, v.cond)
		expect_type(c, ct, s.t_bool, v.cond.span, "an `if` condition")
		if v.else_b == nil {
			c.discarding[v.then_b] = true // its value is dropped: `()` is required
			tt := infer(c, v.then_b)
			if !unify(s, tt, s.t_unit) {
				n: Namer
				d := err(c, "Z0306", last_expr_span(v.then_b), "an `if` without `else` must evaluate to `()`, but this branch is `%s`", type_string(s, tt, &n))
				diag.with_help(d, "add an `else` branch so the `if` produces a value in both cases")
			}
			return s.t_unit
		}
		tt := infer(c, v.then_b, expected)
		et := infer(c, v.else_b, expected)
		expect_type(c, et, tt, last_expr_span(v.else_b), "the `else` branch (both branches must have the same type)")
		return tt
	case syntax.Match_E:
		return infer_match(c, e, &v, expected)
	case syntax.Block_E:
		return infer_block(c, &v, expected, e in c.discarding)
	case syntax.Handle_E:
		return infer_handle(c, e, &v)
	}
	return s.t_error
}

// ---------------------------------------------------------------- names

@(private)
all_names :: proc(c: ^Checker) -> [dynamic]string {
	out := make([dynamic]string, context.temp_allocator)
	for l in c.locals do if l.name[0] != '$' do append(&out, l.name)
	for k, g in c.globals do if !strings.contains(k, ".") do append(&out, k)
	return out
}

@(private)
unknown_name :: proc(c: ^Checker, span: Span, name: string) -> Type_Id {
	is_upper := len(name) > 0 && name[0] >= 'A' && name[0] <= 'Z'
	if is_upper && strings.index_byte(name, '.') >= 0 do return unknown_qualified_ctor(c, span, name)
	if is_upper {
		if _, ok := c.effects[name]; ok {
			d := err(c, "Z0202", span, "`%s` is an effect; call one of its operations: `%s.op(...)`", name, name)
			_ = d
			return c.s.t_error
		}
		if _, ok := c.types[name]; ok {
			d := err(c, "Z0202", span, "`%s` is a type, not a value", name)
			if ti := c.types[name]; len(ti.ctors) > 0 {
				diag.with_help(d, "construct a value with one of its constructors: %s", strings.join(ti.ctors[:], ", ", context.temp_allocator))
			}
			return c.s.t_error
		}
		cands := make([dynamic]string, context.temp_allocator)
		for k in c.ctor_names do append(&cands, k)
		d := err(c, "Z0202", span, "unknown constructor `%s`", name)
		if name == "True" || name == "False" {
			// Python's booleans
			diag.with_fix(d, fmt.tprintf("write `%s`", name == "True" ? "true" : "false"), span, name == "True" ? "true" : "false", .Machine)
			return c.s.t_error
		}
		if sug := diag.suggest(name, cands[:]); sug != "" {
			diag.with_fix(d, fmt.tprintf("did you mean `%s`?", sug), span, sug, .Review)
		} else {
			diag.with_help(d, "declare it in a type: `type MyType %s(...) end`", name)
		}
		return c.s.t_error
	}
	d := err(c, "Z0201", span, "unknown name `%s`", display_type_name(name))
	switch name {
	case "assertEqual", "assertEquals", "assert_eq", "assert_equal", "assertEqualS", "AssertEqual":
		diag.with_fix(d, "use `assertEq`", span, "assertEq", .Machine)
		return c.s.t_error
	case "assertNotEqual", "assertNotEquals", "assert_ne", "assert_not_equal":
		diag.with_fix(d, "use `assertNe`", span, "assertNe", .Machine)
		return c.s.t_error
	case "assertTrue", "assert_true", "assertThat":
		diag.with_fix(d, "use `assert`", span, "assert", .Machine)
		return c.s.t_error
	case "assertRaises", "assertThrows", "assert_raises":
		diag.with_help(d, "Zlang's is `assertFails(=> code())`, or `assertFailsWith(=> code(), ExpectedError)`")
		return c.s.t_error
	case "readFile", "writeFile", "appendFile", "readBytes", "writeBytes", "listDir":
		// file functions live on `Fs`, with `Fs.mkdir`, `Fs.stat` and the rest
		to := "Fs.list"
		switch name {
		case "readFile":   to = "Fs.read"
		case "writeFile":  to = "Fs.write"
		case "appendFile": to = "Fs.append"
		case "readBytes":  to = "Fs.readBytes"
		case "writeBytes": to = "Fs.writeBytes"
		}
		diag.with_fix(d, fmt.tprintf("use `%s`", to), span, to, .Machine)
		return c.s.t_error
	case "println", "puts", "echo", "say":
		diag.with_fix(d, "use `print`", span, "print", .Machine) // the same: one value, then a newline
		return c.s.t_error
	case "console", "printf", "log":
		diag.with_fix(d, "use `print`", span, "print", .Review)
		return c.s.t_error
	case "len", "length", "size", "count":
		diag.with_help(d, "use the method: `xs.len()`")
		return c.s.t_error
	case "str", "String", "string", "toString":
		diag.with_help(d, "text from any value: interpolation `\"{x}\"`, `show(x)`, or `x.toString()` for numbers")
		return c.s.t_error
	case "await":
		diag.with_help(d, "Zlang has no `await`: a call that waits suspends its fiber by itself, so just call it")
		return c.s.t_error
	case "lambda":
		diag.with_help(d, "functions are written `x => x + 1` or `(a, b) => a + b`")
		return c.s.t_error
	case "async":
		diag.with_help(d, "Zlang has no `async` functions: any function may wait; run work concurrently with `Async.spawn` inside `Async.scope`")
		return c.s.t_error
	case "range":
		diag.with_help(d, "ranges are written `a..b` (exclusive) or `a..=b` (inclusive)")
		return c.s.t_error
	}
	if len(name) > 0 && name[0] >= 'a' && name[0] <= 'z' {
		// `log.line(…)` for the effect `Log`: the type namespace is capitalized
		up := fmt.tprintf("%c%s", name[0] - 32, name[1:])
		_, is_eff := c.effects[up]
		_, is_ty := c.types[up]
		if is_eff || is_ty {
			// for review: the name may be a module whose import failed, not the type
			diag.with_fix(d, fmt.tprintf("capitalize: `%s`", up), span, up, .Review)
			return c.s.t_error
		}
	}
	if sug := diag.suggest(name, all_names(c)[:]); sug != "" {
		diag.with_fix(d, fmt.tprintf("did you mean `%s`?", sug), span, sug, .Review)
	}
	return c.s.t_error
}

@(private)
infer_ident :: proc(c: ^Checker, e: ^syntax.Expr, v: ^syntax.Ident_E, expected: Type_Id = 0) -> Type_Id {
	s := &c.s
	if l := lookup_local(c, v.name); l != nil {
		l.used = true
		v.res = .Local
		if l.is_scheme do return instantiate(s, l.ty, c.level)
		return l.ty
	}
	if key, g, ok := resolve_global(c, v.name); ok {
		v.key = key
		t := instantiate_global(c, key, g.ty, e.span)
		switch g.kind {
		case .Fn:
			v.res = .Global_Fn
			// A named function used as a value captures the capabilities in scope here.
			fnode := node(s, t)
			if fnode.kind == .Fun {
				require_row(c, fnode.b, e.span, fmt.tprintf("the effects of `%s`", v.name))
				return fun(s, fnode.args, fnode.a, new_var(s, c.level, true)) // nothing latent (see infer_lambda)
			}
			return t
		case .Val:
			v.res = .Global_Val
			return t
		case .Builtin:
			v.res = .Builtin
			return t
		}
	}
	if _, ish := c.handlers[v.name]; ish {
		if !is_ctor_name(c, v.name) {
			// `cache = LiveUsers`: a handler with no parameters, used as a value
			callee := syntax.new_expr(e.span, syntax.Ident_E{name = v.name})
			e.v = syntax.Call_E{callee = callee}
			return infer_handler_value(c, e, &e.v.(syntax.Call_E), callee.v.(syntax.Ident_E).name)
		}
	}
	if key, ok := resolve_ctor(c, v.name, e.span, expected); ok {
		v.name = key
		v.res = .Ctor
		return instantiate(s, c.ctors[key].scheme, c.level)
	}
	v.res = .Unresolved
	return unknown_name(c, e.span, v.name)
}

// ---------------------------------------------------------------- records and fields

@(private)
infer_record :: proc(c: ^Checker, e: ^syntax.Expr, v: ^syntax.Record_E, expected: Type_Id = 0) -> Type_Id {
	s := &c.s
	seen := make(map[string]bool, 8, context.temp_allocator)
	for f in v.fields {
		if seen[f.name] do err(c, "Z0304", f.span, "field `%s` appears twice", f.name)
		seen[f.name] = true
	}
	if v.spread == nil {
		row := s.t_empty_row
		// a field's expected type, when the record's is known: a nested literal then gets its
		// own type's defaults (`tls: { roots: ca }` where a `TlsOptions` is expected)
		erow: Type_Id = 0
		if expected != 0 {
			if en := node(s, expected); en.kind == .Record do erow = en.a
		}
		for i := len(v.fields) - 1; i >= 0; i -= 1 {
			fexp: Type_Id = 0
			if erow != 0 {
				if t, ok := row_find(s, erow, v.fields[i].name); ok do fexp = t
			}
			ft := infer(c, v.fields[i].value, fexp)
			row = row_ext(s, v.fields[i].name, ft, row)
		}
		return record(s, row)
	}
	st := infer(c, v.spread)
	if sn := node(s, st); sn.kind == .Con {
		// `{ ...p, x: 1 }` on a type with one constructor that names its fields: the
		// constructor again, with the other fields from `p` (bound once):
		// `match p with $spread then Point(1, $spread.y) end`
		if ti, ok := c.types[sn.name]; ok && ti.decl != nil && len(ti.decl.ctors) == 1 && !ti.is_record && len(ti.decl.ctors[0].names) > 0 {
			cd := ti.decl.ctors[0]
			call := syntax.Call_E{callee = syntax.new_expr(e.span, syntax.Ident_E{name = fmt.aprintf("%s.%s", sn.name, cd.name)})}
			for fname in cd.names {
				value: ^syntax.Expr
				for f in v.fields do if f.name == fname do value = f.value
				if value == nil do value = syntax.new_expr(v.spread.span, syntax.Field_E{object = syntax.new_expr(v.spread.span, syntax.Ident_E{name = "$spread"}), name = fname, name_span = v.spread.span})
				append(&call.args, value)
			}
			for f in v.fields {
				if !slice.contains(cd.names[:], f.name) {
					n: Namer
					err(c, "Z0208", f.span, "type `%s` has no field `%s`", type_string(s, st, &n), f.name)
					return s.t_error
				}
			}
			m := syntax.Match_E{scrutinee = v.spread}
			append(&m.arms, syntax.Arm{pat = syntax.new_pat(v.spread.span, syntax.Bind_P{name = "$spread"}), body = syntax.new_expr(e.span, call)})
			e.v = m
			return infer(c, e)
		}
	}
	result := st
	for f in v.fields {
		ft := infer(c, f.value)
		sn := node(s, st)
		existing: Type_Id
		found := false
		if sn.kind == .Record do existing, found = row_find(s, sn.a, f.name)
		if found {
			expect_type(c, ft, existing, f.value.span, fmt.tprintf("field `%s` (an update keeps the field's type)", f.name))
		} else {
			if sn.kind == .Var {
				// unknown shape: require the field (update semantics)
				expect_type(c, st, record(s, row_ext(s, f.name, ft, new_var(s, c.level, true))), f.span, "a record update")
			} else if sn.kind == .Record {
				result = record(s, row_ext(s, f.name, ft, node(s, result).a))
			} else {
				n: Namer
				err(c, "Z0304", v.spread.span, "`...` spreads a record, found `%s`", type_string(s, st, &n))
				return s.t_error
			}
		}
	}
	return result
}

@(private)
field_type :: proc(c: ^Checker, obj: Type_Id, name: string, span: Span) -> Type_Id {
	s := &c.s
	on := node(s, obj)
	if on.kind == .Record {
		if ft, ok := row_find(s, on.a, name); ok do return ft
	}
	if on.kind == .Con {
		n: Namer
		shown := is_tuple_field(name) ? name[1:] : name // `.0`, as written
		d := err(c, "Z0208", span, "type `%s` has no field `%s`", type_string(s, obj, &n), shown)
		if ti, isd := c.types[on.name]; isd && ti.decl != nil && ti.decl.is_distinct {
			// `m.value`, `m.0`, `m.raw` (Swift, Rust, Python): a distinct value is unwrapped
			// with `value()`
			diag.with_help(d, "a `distinct` value is unwrapped with `value()`: `x.value()`")
			diag.with_fix(d, "use `.value()`", span, "value()", .Machine)
			return s.t_error
		}
		if zl, ok := foreign_method(c, on.name, name); ok {
			// `xs.length`: a property elsewhere, a method here
			diag.with_fix(d, fmt.tprintf("use `.%s()`", zl), span, fmt.tprintf("%s()", zl), .Machine)
			return s.t_error
		}
		add_method_list(c, d, on.name)
		return s.t_error
	}
	ft := new_var(s, c.level)
	if !unify(s, obj, record(s, row_ext(s, name, ft, new_var(s, c.level, true)))) {
		n: Namer
		if is_tuple_field(name) && on.kind == .Record {
			// `t.2` on a pair: say it in tuple terms
			labels := row_labels(s, on.a)
			d := err(c, "Z0208", span, "this tuple has %d fields, so it has no `.%s` (`%s`)", len(labels), name[1:], type_string(s, obj, &n))
			diag.with_help(d, "tuple fields are numbered from 0: `.0` to `.%d`", len(labels) - 1)
			return s.t_error
		}
		d := err(c, "Z0208", span, "no field `%s` on `%s`", name, type_string(s, obj, &n))
		if on.kind == .Record {
			labels := row_labels(s, on.a)
			// `p.Age` for the field `age` (Go's exported names): only the case differs
			for l in labels {
				if l != name && strings.to_lower(l, context.temp_allocator) == strings.to_lower(name, context.temp_allocator) {
					diag.with_fix(d, fmt.tprintf("write `%s`", l), span, l, .Machine)
					return s.t_error
				}
			}
			diag.with_note(d, "available fields: %s", strings.join(labels[:], ", ", context.temp_allocator))
			if sug := diag.suggest(name, labels[:]); sug != "" do diag.with_fix(d, fmt.tprintf("did you mean `%s`?", sug), span, sug, .Review)
		}
		return s.t_error
	}
	return ft
}

@(private)
add_method_list :: proc(c: ^Checker, d: ^diag.Diagnostic, owner: string) {
	ms := make([dynamic]string, context.temp_allocator)
	for k in c.globals {
		if strings.has_prefix(k, owner) && len(k) > len(owner) && k[len(owner)] == '.' && !(c.globals[k].file == 0 && is_private_name(k)) do append(&ms, k[len(owner) + 1:])
	}
	slice.sort(ms[:])
	if len(ms) > 0 do diag.with_note(d, "methods on `%s`: %s", owner, strings.join(ms[:], ", ", context.temp_allocator))
}

@(private)
infer_field :: proc(c: ^Checker, e: ^syntax.Expr, v: ^syntax.Field_E) -> Type_Id {
	s := &c.s
	if id, ok := v.object.v.(syntax.Ident_E); ok && (id.name == "math" || id.name == "Math") && lookup_local(c, id.name) == nil {
		// `math.pi`, `Math.PI` (Python, JavaScript): constants of `Float`
		zl := ""
		switch v.name {
		case "pi", "PI": zl = "Float.pi"
		case "e", "E":   zl = "Float.e"
		case "inf":      zl = "Float.inf"
		}
		if zl != "" && zl in c.globals {
			d := rerr(c, "Z0201", v.object.span, "unknown name `%s`: Zlang writes `%s`", id.name, zl)
			diag.with_fix(d, fmt.tprintf("write `%s`", zl), e.span, zl, .Machine)
			e.v = syntax.Ident_E{name = zl}
			return infer_ident(c, e, &e.v.(syntax.Ident_E))
		}
	}
	if id, ok := v.object.v.(syntax.Ident_E); ok && !is_upper(id.name) && lookup_local(c, id.name) == nil {
		if key, is_mod := module_member(c, id.name, v.name, v.name_span); is_mod {
			if key == "" do return s.t_error
			e.v = syntax.Ident_E{name = key}
			return infer_ident(c, e, &e.v.(syntax.Ident_E))
		}
	}
	if id, ok := v.object.v.(syntax.Ident_E); ok && is_upper(id.name) && lookup_local(c, id.name) == nil {
		// `String::length` (Java's method reference, `::` read as `.`): the function
		// `x => x.len()`, when the type has that method (by Zlang's name)
		key := dotkey(id.name, v.name)
		mname := v.name
		if !(key in c.globals) {
			if zl, okf := foreign_method(c, id.name, v.name); okf do mname = zl
		}
		mkey := dotkey(id.name, mname)
		if g, isg := c.globals[mkey]; isg && g.kind == .Fn && g.fn_decl != nil && len(g.fn_decl.params) == 1 && !(id.name in c.ctor_names) {
			repl := fmt.tprintf("x => x.%s()", mname)
			d := rerr(c, "Z0208", e.span, "a method as a function is a lambda: `%s`", repl)
			diag.with_fix(d, fmt.tprintf("write `%s`", repl), e.span, repl, .Machine)
			lam := syntax.Lambda_E{}
			append(&lam.params, syntax.Param{name = "$m", span = e.span})
			lam.body = syntax.new_expr(e.span, syntax.Call_E{callee = syntax.new_expr(e.span, syntax.Field_E{object = syntax.new_expr(e.span, syntax.Ident_E{name = "$m"}), name = mname, name_span = v.name_span})})
			e.v = lam
			return infer_lambda(c, e, &e.v.(syntax.Lambda_E), 0)
		}
	}
	if id, ok := v.object.v.(syntax.Ident_E); ok && is_upper(id.name) {
		// `Float.pi`: a constant that belongs to a type
		key := dotkey(id.name, v.name)
		if g, isg := c.globals[key]; isg && g.kind == .Val {
			e.v = syntax.Ident_E{name = strings.clone(key)}
			return infer_ident(c, e, &e.v.(syntax.Ident_E))
		}
		if ei, isfx := c.effects[id.name]; isfx {
			// `Effect.op` used as a value: rewrite to `(args) => Effect.op(args)`
			op, found := ei.ops[v.name]
			if !found {
				return unknown_op(c, v.name_span, id.name, v.name)
			}
			lam := syntax.Lambda_E{}
			call := syntax.Call_E{callee = syntax.new_expr(e.span, v^)}
			for i in 0 ..< len(op.params) {
				pname := fmt.aprintf("$a%d", i)
				append(&lam.params, syntax.Param{name = pname, span = e.span})
				append(&call.args, syntax.new_expr(e.span, syntax.Ident_E{name = pname}))
			}
			lam.body = syntax.new_expr(e.span, call)
			e.v = lam
			return infer_lambda(c, e, &e.v.(syntax.Lambda_E), 0)
		}
	}
	ot := unwrap_handler(c, infer(c, v.object))
	on := node(s, ot)
	if on.kind == .Con {
		// `p.x` on a type with one constructor that names its fields, `Point(x: Float, y: Float)`:
		// that field, read as the one-arm `match p with Point(x, _) then x end`
		if ti, ok := c.types[on.name]; ok && ti.decl != nil && len(ti.decl.ctors) == 1 && !ti.is_record {
			cd := ti.decl.ctors[0]
			for fname, i in cd.names {
				if fname != v.name do continue
				pat := syntax.Ctor_P{name = fmt.aprintf("%s.%s", on.name, cd.name)}
				for _, j in cd.fields {
					if j == i do append(&pat.args, syntax.new_pat(v.name_span, syntax.Bind_P{name = "$field"}))
					else do append(&pat.args, syntax.new_pat(v.name_span, syntax.Wild_P{}))
				}
				m := syntax.Match_E{scrutinee = v.object}
				append(&m.arms, syntax.Arm{pat = syntax.new_pat(v.name_span, pat), body = syntax.new_expr(v.name_span, syntax.Ident_E{name = "$field"})})
				e.v = m
				return infer(c, e)
			}
		}
		key := dotkey(on.name, v.name)
		if g, ok := c.globals[key]; ok {
			d := err(c, "Z0208", v.name_span, "`%s` is a method; call it: `.%s(...)`", v.name, v.name)
			if g.kind == .Fn && g.fn_decl != nil && len(g.fn_decl.params) == 1 {
				// the receiver is its only parameter: `75.seconds` is `75.seconds()`
				diag.with_fix(d, fmt.tprintf("call it: `%s()`", v.name), v.name_span, fmt.tprintf("%s()", v.name))
			} else {
				diag.with_fix(d, fmt.tprintf("call it: `%s(?)`", v.name), v.name_span, fmt.tprintf("%s(?)", v.name), .Review)
			}
			return s.t_error
		}
	}
	return field_type(c, ot, v.name, v.name_span)
}

@(private)
is_upper :: proc(name: string) -> bool {
	n := name
	// a module-qualified identity (`net::Log`, register 140) is named by its last part
	if i := strings.last_index(n, "::"); i >= 0 do n = n[i + 2:]
	return len(n) > 0 && n[0] >= 'A' && n[0] <= 'Z'
}

// ---------------------------------------------------------------- calls

// Requires every effect of `row` to be available in the current context (row ⊆ c.eff).
// Equality would be wrong here: a callee with a closed row like `! {Break}` can be called
// from a context that has more effects.
require_row :: proc(c: ^Checker, row: Type_Id, span: Span, what: string) {
	s := &c.s
	r := resolve(s, row)
	for s.nodes[r].kind == .Row_Ext {
		nd := s.nodes[r]
		if nd.name == UNION_EFFECT {
			// a callee's errors join this context's union (constructor sets widen)
			u := new_var(s, c.level, true)
			if unify(s, c.eff, row_ext(s, UNION_EFFECT, con(s, "$args", u), new_var(s, c.level, true))) {
				if pn := node(s, nd.a); pn.kind == .Con && len(pn.args) == 1 do merge_union(c, u, pn.args[0], span)
				r = resolve(s, nd.b)
				continue
			}
		}
		if !unify(s, c.eff, row_ext(s, nd.name, nd.a, new_var(s, c.level, true))) {
			n: Namer
			d := err(c, "Z0404", span, "%s need `%s`, which is not available here (effects in scope: `%s`)", what, nd.name, type_string(s, c.eff, &n))
			if c.in_default != "" {
				diag.with_help(d, "`%s` is a field default: defaults are evaluated wherever a value is built, so they cannot perform effects", c.in_default)
			} else {
				diag.with_help(d, "a function annotated with `! {...}` may only perform the listed effects")
				// add it to the annotation (for review: the alternative is not to perform it)
				if g, ok := c.globals[c.cur_decl]; ok && g.fn_decl != nil && g.fn_decl.eff_ann != nil && nd.name != "" && nd.name[0] != '$' {
					row := g.fn_decl.eff_ann
					label := nd.name
					if an := node(s, nd.a); an.kind == .Con && len(an.args) > 0 && an.name == "$args" {
						n2: Namer
						parts := make([dynamic]string, context.temp_allocator)
						for x in an.args do append(&parts, type_string(s, x, &n2))
						label = fmt.tprintf("%s<%s>", nd.name, strings.join(parts[:], ", ", context.temp_allocator))
					}
					ins := len(row.labels) == 0 ? label : fmt.tprintf(", %s", label)
					diag.with_fix(d, fmt.tprintf("add `%s` to the function's `! {{…}}`", label), Span{row.span.hi - 1, row.span.hi - 1}, ins, .Review)
				}
			}
		}
		r = resolve(s, nd.b)
	}
	if s.nodes[r].kind == .Var {
		// the callee's open rest joins what this code may perform: inside a block, that is
		// what the block captured, not the labels its caller supplies (latent). Joining those
		// too would hand a recursive function, still monomorphic, its own call site's
		// `Break`/`Continue` (`fn walk … xs.each do |x| walk(x) end`).
		unify(s, r, len(c.latent_now) > 0 ? strip_labels(s, c.eff, c.latent_now) : c.eff)
	}
}

// `row` without the first occurrence of each label in `drop`, sharing its tail.
@(private)
strip_labels :: proc(s: ^Store, row: Type_Id, drop: []string) -> Type_Id {
	Entry :: struct {
		name: string,
		a:    Type_Id,
	}
	keep := make([dynamic]Entry, context.temp_allocator)
	skipped := make(map[string]bool, 4, context.temp_allocator)
	r := resolve(s, row)
	for s.nodes[r].kind == .Row_Ext {
		nd := s.nodes[r]
		if slice.contains(drop, nd.name) && !skipped[nd.name] {
			skipped[nd.name] = true
		} else {
			append(&keep, Entry{nd.name, nd.a})
		}
		r = resolve(s, nd.b)
	}
	out := r
	for i := len(keep) - 1; i >= 0; i -= 1 do out = row_ext(s, keep[i].name, keep[i].a, out)
	return out
}

@(private)
check_args :: proc(c: ^Checker, params: []Type_Id, args: []^syntax.Expr, span: Span, what: string, result: Type_Id = 0) {
	if len(params) != len(args) {
		d := err(c, "Z0303", span, "%s takes %d argument(s), but %d were given", what, len(params), len(args))
		_ = d
		for a in args do infer(c, a)
		return
	}
	if result != 0 do mark_discarding(c, params, result, args)
	adapt_tuple_blocks(c, params, args)
	for a, i in args {
		at := infer(c, a, params[i])
		expect_type(c, at, params[i], a.span, fmt.tprintf("argument %d of %s", i + 1, what))
	}
}

// Options records (spec §3.3, §20.2): when a function's last parameter has a declared record
// type with defaults, named arguments build that record with its defaults filled in
// (`Process.run("git", ["log"], cwd: repo)`), and the argument may be left out entirely when
// every field has a default (`Process.run("ls", [])`).
@(private)
elaborate_options :: proc(c: ^Checker, params: []Type_Id, args: ^[dynamic]^syntax.Expr, span: Span) {
	if len(params) == 0 do return
	last := params[len(params) - 1]
	if node(&c.s, last).kind != .Record do return
	name := ""
	for al in c.s.aliases do if types_equal(&c.s, last, al.ty) do name = al.name
	if name == "" do return
	ti, ok := c.types[name]
	if !ok || ti.decl == nil || !ti.is_record do return
	if len(args) == len(params) {
		a := args[len(args) - 1]
		if _, isr := a.v.(syntax.Record_E); isr {
			call := syntax.Call_E{callee = syntax.new_expr(a.span, syntax.Ident_E{name = name})}
			append(&call.args, syntax.new_expr(a.span, a.v))
			a.v = call
		}
	} else if len(args) == len(params) - 1 {
		for f in ti.decl.fields {
			if f.default != nil do continue
			if n, isn := f.ty.v.(syntax.Named_T); isn && n.name == "Option" do continue
			return // a required field: the caller must pass the record
		}
		pos := Span{span.hi - 1, span.hi - 1}
		append(args, syntax.new_expr(pos, syntax.Call_E{callee = syntax.new_expr(pos, syntax.Ident_E{name = name})}))
	}
}

@(private)
unknown_op :: proc(c: ^Checker, span: Span, effect, op: string) -> Type_Id {
	ei := c.effects[effect]
	d := err(c, "Z0203", span, "effect `%s` has no operation or function `%s`", effect, op)
	names := make([dynamic]string, context.temp_allocator)
	for o in ei.op_order do append(&names, o)
	statics := static_names(c, effect)
	for n in statics do append(&names, n)
	if len(statics) > 0 {
		diag.with_note(d, "functions of `%s`: %s", effect, strings.join(statics[:], ", ", context.temp_allocator))
	}
	diag.with_note(d, "operations of `%s`: %s", effect, strings.join(ei.op_order[:], ", ", context.temp_allocator))
	suggest_static(d, span, op, names[:])
	return c.s.t_error
}

// The static functions `T.f` declared for a type or effect `T`, sorted.
@(private)
static_names :: proc(c: ^Checker, owner: string) -> [dynamic]string {
	out := make([dynamic]string, context.temp_allocator)
	prefix := fmt.tprintf("%s.", owner)
	for k, g in c.globals {
		if g.kind != .Fn || !strings.has_prefix(k, prefix) do continue
		rest := k[len(prefix):]
		if strings.contains(rest, ".") || strings.has_prefix(rest, "_") do continue
		append(&out, rest)
	}
	slice.sort(out[:])
	return out
}

// The fix for an unknown `T.name`: another language's word for a function `T` has (machine:
// the meaning is the same), or the nearest spelling (for review).
@(private)
suggest_static :: proc(d: ^diag.Diagnostic, span: Span, name: string, names: []string) {
	if syn, ok := foreign_static(name); ok && slice.contains(names, syn) {
		diag.with_fix(d, fmt.tprintf("use `%s`", syn), span, syn, .Machine)
		return
	}
	if sug := diag.suggest(name, names); sug != "" do diag.with_fix(d, fmt.tprintf("did you mean `%s`?", sug), span, sug, .Review)
}

// Other languages' names for the static functions of `Fs`, `Map`, `Set`, `List` and the like.
@(private)
foreign_static :: proc(name: string) -> (string, bool) {
	switch name {
	case "readText", "readFile", "readAll", "read_to_string", "readToString", "readString", "load", "slurp", "cat":
		return "read", true
	case "writeText", "writeFile", "writeAll", "writeString", "save", "dump", "spit":
		return "write", true
	case "appendText", "appendFile", "appendString":
		return "append", true
	case "listDir", "readdir", "readDir", "read_dir", "listdir", "ls", "listFiles", "dir":
		return "list", true
	case "delete", "unlink", "rm", "del", "deleteFile", "removeFile":
		return "remove", true
	case "rmrf", "deleteAll", "removeDir", "rmdir", "rmtree":
		return "removeAll", true
	case "makeDir", "createDir", "create_dir", "mkdirs":
		return "mkdir", true
	case "makedirs", "mkdirp", "createDirAll", "create_dir_all", "mkdir_p":
		return "mkdirAll", true
	case "move", "mv":
		return "rename", true
	case "cp", "copyFile":
		return "copy", true
	case "isFile", "fileExists", "pathExists", "exist":
		return "exists", true
	case "empty", "create", "make", "init", "newEmpty":
		return "new", true
	case "stringify", "dumps", "toJson", "to_string", "serialize":
		return "encode", true
	case "loads", "fromJson", "deserialize", "from_str":
		return "decode", true
	case "allSettled", "gather", "whenAll", "join_all", "joinAll", "WhenAll":
		return "all", true
	case "any", "whenAny", "WhenAny", "firstOf":
		return "race", true
	case "currentTimeMillis", "nanoTime", "time", "utcnow", "UtcNow", "Now":
		return "now", true
	case "exec", "execSync", "check_output", "call", "spawnSync", "system", "popen":
		return "run", true
	case "of", "from", "fromEntries", "fromPairs", "fromArray", "fromSeq":
		return "fromList", true
	}
	return "", false
}

// Performs `effect.op`: the current function's row must contain the effect.
@(private)
perform_op :: proc(c: ^Checker, effect, op_name: string, args: []^syntax.Expr, span, name_span: Span) -> Type_Id {
	s := &c.s
	ei := c.effects[effect]
	op, ok := ei.ops[op_name]
	if !ok {
		for a in args do infer(c, a)
		return unknown_op(c, name_span, effect, op_name)
	}
	if effect == UNION_EFFECT && op_name == "raise" {
		if len(args) != 1 {
			err(c, "Z0303", span, "`fail` takes exactly one argument: the error value")
			for a in args do infer(c, a)
			return new_var(s, c.level)
		}
		// a constructor written out (`fail(TimedOut(url))`) is read against the error type the
		// function may raise, when its row names exactly one (an annotation's `Fail<NetError>`)
		expected: Type_Id
		if written_ctor(args[0]) do expected = single_raised_type(c)
		t := infer(c, args[0], expected)
		require_fail(c, c.eff, t, args[0].span, raised_ctor(args[0]))
		return new_var(s, c.level) // never returns: any type
	}
	m: Inst_Map
	eargs := make([]Type_Id, len(ei.param_vars))
	for p, i in ei.param_vars {
		eargs[i] = new_var(s, c.level, s.nodes[p].is_row) // a union parameter (`Spawn<E>`) stays a union
		inst_set(&m, p, eargs[i])
	}
	params := make([]Type_Id, len(op.params))
	for p, i in op.params do params[i] = inst_rec(s, p, c.level, &m)
	ret := inst_rec(s, op.ret, c.level, &m)
	if op.never do ret = new_var(s, c.level) // never returns: any type
	check_args(c, params, args, span, fmt.tprintf("`%s.%s`", effect, op_name))
	payload := con_slice(s, "$args", eargs)
	if !unify(s, c.eff, row_ext(s, effect, payload, new_var(s, c.level, true))) {
		n: Namer
		d := err(c, "Z0404", span, "`%s.%s` is not allowed here: the effects in scope are `%s`", effect, op_name, type_string(s, c.eff, &n))
		if c.in_default != "" do diag.with_help(d, "`%s` is a field default: defaults are evaluated wherever a value is built, so they cannot perform effects", c.in_default)
		else do diag.with_help(d, "a function annotated with `! {...}` may only perform the listed effects")
	}
	return ret
}

// The constructor a raised expression is built with, when it is written out (`NotFound(3)`).
@(private)
raised_ctor :: proc(e: ^syntax.Expr) -> string {
	#partial switch v in e.v {
	case syntax.Call_E:
		if v.kind == .Ctor do return v.target
	case syntax.Ident_E:
		if v.res == .Ctor do return v.name
	}
	return ""
}

@(private)
infer_call :: proc(c: ^Checker, e: ^syntax.Expr, v: ^syntax.Call_E, expected: Type_Id = 0) -> Type_Id {
	s := &c.s
	if v.injected {
		// re-inference (deferred method resolution): undo the receiver rewrite
		ordered_remove(&v.args, 0)
		v.injected = false
	}
	v.kind = .Unresolved
	#partial switch &cv in v.callee.v {
	case syntax.Ident_E:
		name := cv.name
		if (name == "Console.WriteLine" || name == "Console.Write") && lookup_local(c, "Console") == nil {
			// `Console.WriteLine(x)` (C#, read as a qualified name): `print(x)`; `Write` has no
			// newline, which `print` adds
			d := rerr(c, "Z0203", v.callee.span, "Zlang prints a line with `print`")
			diag.with_fix(d, "write `print`", v.callee.span, "print", name == "Console.WriteLine" ? .Machine : .Review)
			cv.name = "print"
			return infer_call(c, e, v, expected)
		}
		if name == "assertFailsWith" && len(v.args) == 2 && lookup_local(c, name) == nil {
			// `assertFailsWith(=> body, expected)`: rewritten here, like `orFail`, so the error
			// is compared at its concrete type:
			// `handle body; panic(…) with fn Fail.raise(e) assertEq(e, expected) end end`
			if lam, isl := v.args[0].v.(syntax.Lambda_E); isl && len(lam.params) == 0 {
				span := e.span
				blk := syntax.Block_E{}
				append(&blk.stmts, lam.body)
				msg := syntax.Call_E{callee = syntax.new_expr(span, syntax.Ident_E{name = "panic"})}
				append(&msg.args, syntax.new_expr(span, syntax.Str_E{value = "assertFailsWith failed: the block returned instead of raising"}))
				append(&blk.stmts, syntax.new_expr(span, msg))
				cmp := syntax.Call_E{callee = syntax.new_expr(span, syntax.Ident_E{name = "assertEq"})}
				append(&cmp.args, syntax.new_expr(span, syntax.Ident_E{name = "$failed"}), v.args[1])
				cl := new(syntax.Clause)
				cl.effect = "Fail"
				cl.op = "raise"
				cl.body = syntax.new_expr(span, cmp)
				cl.span = span
				append(&cl.params, syntax.Param{name = "$failed", span = span})
				append(&cl.pats, syntax.new_pat(span, syntax.Bind_P{name = "$failed"}))
				h := syntax.Handle_E{body = syntax.new_expr(span, blk)}
				append(&h.items, cl)
				e.v = h
				return infer(c, e, expected)
			}
		}
		if name == "for" && len(v.args) == 2 && lookup_local(c, name) == nil {
			// `for(xs) do |x| … end`: `for` counts over a range; a list (or a map) walks itself
			if _, isl := v.args[1].v.(syntax.Lambda_E); isl {
				obj := v.args[0]
				on := node(s, infer(c, obj))
				if on.kind == .Con && on.name != "Range" {
					if _, has := c.globals[fmt.tprintf("%s.each", on.name)]; has {
						txt := expr_text(c, obj)
						#partial switch _ in obj.v {
						case syntax.Ident_E, syntax.List_E, syntax.Call_E, syntax.Field_E, syntax.Index_E:
						case: txt = fmt.tprintf("(%s)", txt)
						}
						d := rerr(c, "Z0301", obj.span, "`for` counts over a range; a `%s` walks itself: `%s.each do |x| … end`", on.name, txt)
						src := c.sink.sources[c.cur_file].text
						close := int(obj.span.hi)
						for close < len(src) && (src[close] == ' ' || src[close] == '\t') do close += 1
						if close < len(src) && src[close] == ')' {
							diag.with_fix(d, fmt.tprintf("write `%s.each`", txt), Span{v.callee.span.lo, u32(close + 1)}, fmt.tprintf("%s.each", txt), .Machine)
						}
						v.callee = syntax.new_expr(obj.span, syntax.Field_E{object = obj, name = "each", name_span = obj.span})
						ordered_remove(&v.args, 0)
						return infer_call(c, e, v, expected)
					}
				}
			}
		}
		if name == "$try" && len(v.args) == 1 {
			// `r?` (Rust) where a `Result`'s error should go on to the caller: Zlang raises it,
			// `r.orFail()`
			x := v.args[0]
			xn := node(s, infer(c, x))
			xs := expr_text(c, x)
			if xn.kind == .Con && xn.name == "Result" {
				d := rerr(c, "Z0111", Span{x.span.hi, e.span.hi}, "Zlang has no `?` operator: `%s.orFail()` raises the error to the caller", xs)
				diag.with_fix(d, "write `.orFail()`", Span{x.span.hi, e.span.hi}, ".orFail()", .Machine)
				e.v = syntax.Call_E{callee = syntax.new_expr(e.span, syntax.Field_E{object = x, name = "orFail", name_span = e.span})}
				return infer(c, e, expected)
			}
			d := err(c, "Z0111", Span{x.span.hi, e.span.hi}, "Zlang has no `?` operator")
			diag.with_help(d, "an `Option` gives its value to a `match`: `match %s with Some(v) then … None then … end`; a `Result` raises its error with `.orFail()`", xs)
			return xn.kind == .Con && xn.name == "Option" && len(xn.args) == 1 ? xn.args[0] : s.t_error
		}
		if name == "$cast" && len(v.args) == 2 {
			// `n as f64` (Rust, parse_binary): `n.toFloat()`, `x.toInt()`, or the value itself
			x := v.args[0]
			want := v.args[1].v.(syntax.Str_E).value
			xn := node(s, infer(c, x))
			if ((xn.kind == .Var && !xn.lit) || xn.kind == .Error) && len(c.ambiguous) > 0 && !c.cast_final {
				// the operand's type may come from a method call resolved on the next pass
				c.cast_waiting = true
				return want == "Float" ? s.t_float : want == "Int" ? s.t_int : new_var(s, c.level)
			}
			method := ""
			if xn.kind == .Con || xn.lit {
				have := xn.lit ? "Int" : xn.name
				switch {
				case have == "Int" && want == "Float": method = "toFloat"
				case have == "Float" && want == "Int": method = "toInt"
				}
			}
			xs := expr_text(c, x)
			#partial switch _ in x.v {
			case syntax.Ident_E, syntax.Call_E, syntax.Field_E, syntax.Int_E, syntax.Float_E, syntax.Index_E:
			case: xs = fmt.tprintf("(%s)", xs)
			}
			repl := method == "" ? expr_text(c, x) : fmt.tprintf("%s.%s()", xs, method)
			d := rerr(c, "Z0103", Span{x.span.hi, e.span.hi}, "Zlang converts numbers with methods, not `as`: `%s`", repl)
			diag.with_fix(d, fmt.tprintf("write `%s`", repl), e.span, repl, .Machine)
			if method == "" {
				e.v = x.v
				return infer(c, e, expected)
			}
			e.v = syntax.Call_E{callee = syntax.new_expr(e.span, syntax.Field_E{object = x, name = method, name_span = v.callee.span})}
			return infer(c, e, expected)
		}
		if name == "$index_compound" && len(v.args) == 4 {
			// `t[k] op= x` (desugar_assign): on a map, `t.update(k, n => n op x, 0 op x)` (a missing
			// key starts from zero: Python's `defaultdict(int)`, `Counter`); otherwise
			// `t[k] = t[k] op x`
			obj, key, value := v.args[0], v.args[1], v.args[2]
			opch := v.args[3].v.(syntax.Str_E).value
			op_span := v.args[3].span
			bin := value.v.(syntax.Binary_E)
			on := node(s, infer(c, obj))
			target := expr_text(c, obj)
			if on.kind == .Con && on.name == "Map" && (opch == "+" || opch == "-") {
				rhs := expr_text(c, bin.rhs)
				used := fmt.tprintf("%s %s", expr_text(c, key), rhs)
				param := "n"
				for cand in ([]string{"n", "old", "prev", "acc"}) {
					if !strings.contains(used, cand) {
						param = cand
						break
					}
				}
				init := rhs
				if opch == "-" {
					#partial switch _ in bin.rhs.v {
					case syntax.Ident_E, syntax.Int_E, syntax.Float_E, syntax.Call_E, syntax.Field_E: init = fmt.tprintf("-%s", rhs)
					case: init = fmt.tprintf("-(%s)", rhs)
					}
				}
				repl := fmt.tprintf("%s = %s.update(%s, %s => %s %s %s, %s)", target, target, expr_text(c, key), param, param, opch, rhs, init)
				d := rerr(c, "Z0103", op_span, "Zlang has no `%s=`; a map entry is updated with `update`", opch)
				diag.with_help(d, "`update(k, f, initial)` applies `f` to the value, or stores `initial` when the key is missing, so a missing key counts from zero (Python's `defaultdict(int)`, `Counter`)")
				diag.with_fix(d, fmt.tprintf("write `%s`", repl), Span{obj.span.lo, e.span.hi}, repl, .Machine)
				lam := syntax.Lambda_E{}
				append(&lam.params, syntax.Param{name = "$old", span = op_span})
				lam.body = syntax.new_expr(bin.rhs.span, syntax.Binary_E{op = bin.op, lhs = syntax.new_expr(op_span, syntax.Ident_E{name = "$old"}), rhs = bin.rhs})
				first: ^syntax.Expr = bin.rhs
				if opch == "-" do first = syntax.new_expr(bin.rhs.span, syntax.Unary_E{op = .Minus, operand = bin.rhs})
				up := syntax.Call_E{callee = syntax.new_expr(e.span, syntax.Field_E{object = obj, name = "update", name_span = op_span})}
				append(&up.args, key, syntax.new_expr(e.span, lam), first)
				e.v = up
				return infer(c, e, expected)
			}
			d := rerr(c, "Z0103", op_span, "Zlang has no `%s=`; write the assignment out", opch)
			lhs := fmt.tprintf("%s[%s]", target, expr_text(c, key))
			diag.with_fix(d, fmt.tprintf("write `%s = %s %s ...`", lhs, lhs, opch), op_span, fmt.tprintf("= %s %s", lhs, opch))
			set := syntax.Call_E{callee = syntax.new_expr(e.span, syntax.Ident_E{name = "$index_set"})}
			append(&set.args, obj, key, value)
			e.v = set
			return infer(c, e, expected)
		}
		if name == "$index_set" && len(v.args) == 3 {
			// `m[k] = v` on a map, `xs[i] = v` on a list (desugar_assign)
			ot := infer(c, v.args[0])
			on := node(s, ot)
			cv.name = on.kind == .Con && on.name == "Map" ? "Map.set" : on.kind == .Con && on.name == "Vector" ? "Vector.set" : "list_set"
			name = cv.name
		}
		if foreign_append(c, e, v, name) do return infer_call(c, e, v, expected)
		if name == "sorted" && len(v.args) == 2 && lookup_local(c, name) == nil {
			// `sorted(xs, key=f, reverse=True)` (Python): `xs.sort(key: f, …)`, which is
			// rewritten in turn (into `sortBy`)
			if _, isr := v.args[1].v.(syntax.Record_E); isr {
				if _, _, ok := resolve_global(c, name); !ok {
					obj := v.args[0]
					recv := expr_text(c, obj)
					#partial switch _ in obj.v {
					case syntax.Ident_E, syntax.Call_E, syntax.Field_E, syntax.List_E, syntax.Index_E:
					case: recv = fmt.tprintf("(%s)", recv)
					}
					repl := fmt.tprintf("%s.sort(%s)", recv, expr_text(c, v.args[1]))
					d := rerr(c, "Z0201", v.callee.span, "unknown name `sorted`: Zlang writes `%s`", repl)
					diag.with_fix(d, fmt.tprintf("write `%s`", repl), e.span, repl, .Machine)
					v.callee = syntax.new_expr(v.callee.span, syntax.Field_E{object = obj, name = "sort", name_span = v.callee.span})
					ordered_remove(&v.args, 0)
					return infer_call(c, e, v, expected)
				}
			}
		}
		if (name == "print" || name == "eprint") && len(v.args) > 1 && lookup_local(c, name) == nil {
			// `print("sum:", total)` (Python, Go's `Println`, `console.log`): one line of the
			// values joined by spaces, which is the interpolation `"sum: {total}"`
			b := strings.builder_make(context.temp_allocator)
			strings.write_byte(&b, '"')
			parts := make([dynamic]^syntax.Expr)
			for a, i in v.args {
				if i > 0 do strings.write_byte(&b, ' ')
				if lit, isl := a.v.(syntax.Str_E); isl && !strings.contains_any(lit.value, "{\"\\\n") {
					strings.write_string(&b, lit.value)
					append(&parts, syntax.new_expr(a.span, syntax.Str_E{value = i > 0 ? fmt.aprintf(" %s", lit.value) : lit.value}))
				} else {
					fmt.sbprintf(&b, "{{%s}}", expr_text(c, a))
					if i > 0 do append(&parts, syntax.new_expr(a.span, syntax.Str_E{value = " "}))
					append(&parts, a)
				}
			}
			strings.write_byte(&b, '"')
			repl := strings.to_string(b)
			d := rerr(c, "Z0303", v.callee.span, "`%s` takes one value: the line is `%s`", name, repl)
			diag.with_fix(d, fmt.tprintf("write `%s(%s)`", name, repl), Span{v.args[0].span.lo, v.args[len(v.args) - 1].span.hi}, repl, .Machine)
			clear(&v.args)
			append(&v.args, syntax.new_expr(e.span, syntax.Interp_E{parts = parts}))
			return infer_call(c, e, v, expected)
		}
		if name == "next" && len(v.args) == 2 && lookup_local(c, name) == nil {
			// `next((x for x in xs if c), None)` (Python): the first such element, an `Option`
			if dflt, isid := v.args[1].v.(syntax.Ident_E); isid && dflt.name == "None" {
				if _, _, ok := resolve_global(c, name); !ok {
					obj := v.args[0]
					recv := expr_text(c, obj)
					#partial switch _ in obj.v {
					case syntax.Ident_E, syntax.Call_E, syntax.Field_E, syntax.List_E:
					case: recv = fmt.tprintf("(%s)", recv)
					}
					repl := fmt.tprintf("%s.first()", recv)
					// `xs.filter(p)` as written (not one a comprehension stands for): `xs.find(p)`
					if fc, isc := obj.v.(syntax.Call_E); isc && len(fc.args) == 1 {
						if ff, isf := fc.callee.v.(syntax.Field_E); isf && ff.name == "filter" && expr_text(c, &syntax.Expr{span = ff.name_span}) == "filter" {
							repl = fmt.tprintf("%s.find(%s)", expr_text(c, ff.object), expr_text(c, fc.args[0]))
							d := rerr(c, "Z0201", v.callee.span, "unknown name `next`: Zlang writes `%s`", repl)
							diag.with_fix(d, fmt.tprintf("write `%s`", repl), e.span, repl, .Machine)
							v.callee = syntax.new_expr(v.callee.span, syntax.Field_E{object = ff.object, name = "find", name_span = v.callee.span})
							clear(&v.args)
							append(&v.args, fc.args[0])
							return infer_call(c, e, v, expected)
						}
					}
					d := rerr(c, "Z0201", v.callee.span, "unknown name `next`: Zlang writes `%s`", repl)
					diag.with_fix(d, fmt.tprintf("write `%s`", repl), e.span, repl, .Machine)
					v.callee = syntax.new_expr(v.callee.span, syntax.Field_E{object = obj, name = "first", name_span = v.callee.span})
					clear(&v.args)
					return infer_call(c, e, v, expected)
				}
			}
		}
		if foreign_free_call(c, e, v, name) do return c.s.t_error
		if foreign_open(c, e, v, name) do return infer(c, e, expected)
		if foreign_collection(c, e, v, name) do return infer(c, e, expected)
		if l := lookup_local(c, name); l != nil {
			if l.is_resume {
				l.used = true
				v.kind = .Resume
				cv.res = .Local
				ft := l.ty
				fn := node(s, ft)
				check_args(c, fn.args, v.args[:], e.span, "`resume`")
				v.callee.ty = ft
				return fn.a
			}
			break // value call below
		}
		if name == "fail" {
			// a program may name its own function `fail`; the prelude's code still raises
			if _, _, user := resolve_global(c, name); !user || c.cur_file == 0 {
				// `fail(e)` is `Fail.raise(e)`, resolved here so the error's type is known
				v.kind = .Op
				v.effect = UNION_EFFECT
				v.op = "raise"
				cv.res = .Builtin
				return perform_op(c, UNION_EFFECT, "raise", v.args[:], e.span, v.callee.span)
			}
		}
		if name == "embed" && len(v.args) == 1 {
			if key, g, ok := resolve_global(c, name); ok && key == "embed" && g.file == 0 {
				embed_asset(c, v.args[0])
			}
		}
		if name == "dbg" && len(v.args) == 1 {
			if key, g, ok := resolve_global(c, name); ok && key == "dbg" && g.file == 0 {
				// `dbg(e)`: label it with where it is and what it says (spec §20.5)
				src := c.sink.sources[c.cur_file]
				lc := diag.line_col(&src, v.args[0].span.lo)
				text := src.text[v.args[0].span.lo:v.args[0].span.hi]
				label := fmt.aprintf("%s:%d: %s", src.path, lc.line, text)
				append(&v.args, syntax.new_expr(v.args[0].span, syntax.Str_E{value = label}))
			}
		}
		if key, g, ok := resolve_global(c, name); ok && (g.kind == .Fn || g.kind == .Builtin) {
			t := instantiate_global(c, key, g.ty, e.span)
			fn := node(s, t)
			v.kind = g.kind == .Fn ? .Global : .Builtin
			v.target = key
			cv.key = key
			cv.res = g.kind == .Fn ? .Global_Fn : .Builtin
			v.callee.ty = t
			elaborate_options(c, fn.args, &v.args, e.span)
			check_args(c, fn.args, v.args[:], e.span, fmt.tprintf("`%s`", name), fn.a)
			if key == "format_value" && len(v.args) == 2 {
				if lit, ok := v.args[1].v.(syntax.Str_E); ok {
					append(&c.format_checks, Format_Check{ty = v.args[0].ty, spec = lit.value, span = v.args[1].span, value = v.args[0].span, file = c.cur_file})
				}
			}
			if g.kind == .Fn {
				require_row(c, fn.b, e.span, fmt.tprintf("the effects of `%s`", name))
			}
			return fn.a
		}
		if ti, ok := c.types[name]; ok && ti.is_record {
			if !is_ctor_name(c, name) do return infer_record_construct(c, e, v, name, ti)
		}
		if _, ish := c.handlers[name]; ish {
			if !is_ctor_name(c, name) do return infer_handler_value(c, e, v, name)
		}
		if key, ok := resolve_ctor(c, name, v.callee.span, expected); ok {
			ci := c.ctors[key]
			v.kind = .Ctor
			v.target = key
			cv.name = key
			cv.res = .Ctor
			t := instantiate(s, ci.scheme, c.level)
			if ci.arity == 0 {
				d := err(c, "Z0303", e.span, "constructor `%s` takes no arguments; write `%s`", ci.name, ci.name)
				diag.with_fix(d, "remove the parentheses", e.span, ctor_display(c, key))
				return t
			}
			fn := node(s, t)
			check_args(c, fn.args, v.args[:], e.span, fmt.tprintf("constructor `%s`", ci.name))
			return fn.a
		}
	case syntax.Field_E:
		if jest_matcher(c, e, v) do return infer(c, e, expected)
		if foreign_format_call(c, e, v) do return infer(c, e, expected)
		if foreign_csv(c, e, v) do return infer(c, e, expected)
		if foreign_receiver_call(c, e, v) do return infer_call(c, e, v, expected)
		if zl, path, ok := foreign_module_call(c, v.callee); ok {
			// `os.path.join(a, b)`, `fs.readFileSync(p)`: another language's standard library
			root := path[:strings.index_byte(path, '.')]
			d := rerr(c, "Z0201", v.callee.span, "unknown name `%s`: `%s` is `%s` in Zlang's standard library, which is always in scope", root, path, zl)
			if strings.has_prefix(zl, "Fs.list") do diag.with_help(d, "a whole tree is `Fs.glob(\"root/**/*.txt\")`")
			diag.with_fix(d, fmt.tprintf("use `%s`", zl), v.callee.span, zl, .Machine)
			if dot := strings.index_byte(zl, '.'); dot >= 0 {
				v.callee = syntax.new_expr(v.callee.span, syntax.Field_E{object = syntax.new_expr(v.callee.span, syntax.Ident_E{name = zl[:dot]}), name = zl[dot + 1:], name_span = v.callee.span})
			} else {
				v.callee = syntax.new_expr(v.callee.span, syntax.Ident_E{name = zl}) // `print`, `eprint`
			}
			return infer_call(c, e, v, expected)
		}
		if id, ok := cv.object.v.(syntax.Ident_E); ok && !is_upper(id.name) && lookup_local(c, id.name) == nil {
			if key, is_mod := module_member(c, id.name, cv.name, cv.name_span); is_mod {
				if key == "" {
					for a in v.args do infer(c, a)
					return s.t_error
				}
				// `ui.heading(x)` → a direct call of the module's function
				v.callee = syntax.new_expr(v.callee.span, syntax.Ident_E{name = key})
				return infer_call(c, e, v)
			}
		}
		// `Time.now()`: `Time` is also its constructor, but a function has no methods, so this
		// is a static function that doesn't exist
		if id, ok := cv.object.v.(syntax.Ident_E); ok && is_upper(id.name) && id.name in c.ctor_names && id.name in c.types && !(dotkey(id.name, cv.name) in c.globals) && lookup_local(c, id.name) == nil {
			statics := static_names(c, id.name)
			d := err(c, "Z0203", cv.name_span, "`%s` has no function `%s`", id.name, cv.name)
			if len(statics) > 0 do diag.with_note(d, "functions of `%s`: %s", id.name, strings.join(statics[:], ", ", context.temp_allocator))
			if (id.name == "Time" || id.name == "Instant") && cv.name == "now" {
				repl := id.name == "Time" ? "Clock.now" : "Clock.monotonic"
				diag.with_help(d, "clocks are the `Clock` effect: `Clock.now()` is the wall-clock `Time`, `Clock.monotonic()` an `Instant` for measuring (`later.since(earlier)`)")
				diag.with_fix(d, fmt.tprintf("use `%s`", repl), Span{cv.object.span.lo, cv.name_span.hi}, repl, .Machine)
			} else {
				suggest_static(d, cv.name_span, cv.name, statics[:])
			}
			for a in v.args do infer(c, a)
			return s.t_error
		}
		// `T.f(args)`: a static function of type `T` (also when `T` names its constructor,
		// as in `type Semaphore  Semaphore(...) end` with `fn Semaphore.new`)
		// (a constructor's name may already be its full key, `Option.None`, when the component
		// is inferred a second time)
		if id, ok := cv.object.v.(syntax.Ident_E); ok && is_upper(id.name) && (!(id.name in c.ctor_names || id.name in c.ctors) || dotkey(id.name, cv.name) in c.globals) {
			if ei, isfx := c.effects[id.name]; isfx {
				if _, is_op := ei.ops[cv.name]; is_op || !(dotkey(id.name, cv.name) in c.globals) {
					v.kind = .Op
					v.effect = id.name
					v.op = cv.name
					return perform_op(c, id.name, cv.name, v.args[:], e.span, cv.name_span)
				}
				// otherwise a static library function on the effect, e.g. `Async.scope`
			}
			key := dotkey(id.name, cv.name)
			if (key == "Regex.new" || key == "Regex.parse") && len(v.args) == 2 {
				// `Regex.new(p, "i")` (JavaScript's `RegExp`, Python's `re.compile` flags): a Zlang
				// regex carries its flags in the pattern, `(?i)`
				d := rerr(c, "Z0303", e.span, "`%s` takes the pattern alone: its flags are part of it, `(?i)…`", key)
				diag.with_help(d, "`(?i)` ignores case, `(?m)` makes `^`/`$` match at lines, `(?s)` lets `.` match a newline")
				flags := ""
				if lit, isl := v.args[1].v.(syntax.Str_E); isl {
					ok := len(lit.value) > 0
					for ch in lit.value do if ch != 'i' && ch != 'm' && ch != 's' do ok = false
					if ok do flags = lit.value
				}
				if flags != "" {
					pat := v.args[0]
					repl := ""
					if pl, ispl := pat.v.(syntax.Str_E); ispl && expr_text(c, pat)[0] == '"' {
						_ = pl
						src := expr_text(c, pat)
						repl = fmt.tprintf("\"(?%s)%s", flags, src[1:])
					} else {
						repl = fmt.tprintf("\"(?%s)\" ++ %s", flags, expr_text(c, pat))
					}
					fix_span := Span{pat.span.lo, v.args[1].span.hi}
					if key == "Regex.new" && !strings.has_prefix(repl, "\"(?") || strings.contains(repl, "\" ++ ") {
						// a pattern known only at run time is parsed, and may fail: `Regex.parse`
						if strings.contains(repl, "\" ++ ") && key == "Regex.new" {
							cv.name = "parse"
							key = "Regex.parse"
							fix_span = Span{cv.name_span.lo, v.args[1].span.hi}
							repl = fmt.tprintf("parse(%s", repl)
						}
					}
					diag.with_fix(d, fmt.tprintf("write `%s(…)`", key), fix_span, repl, .Machine)
					prefix := syntax.new_expr(pat.span, syntax.Str_E{value = fmt.aprintf("(?%s)", flags)})
					joined := syntax.new_expr(pat.span, syntax.Binary_E{op = .PlusPlus, lhs = prefix, rhs = pat})
					clear(&v.args)
					append(&v.args, joined)
					return infer_call(c, e, v, expected)
				}
			}
			if (key == "Json.stringify" || key == "Json.parse") && len(v.args) == 1 {
				// `JSON.stringify(todos)`, `back: List<Todo> = JSON.parse(text)` (JavaScript): a
				// value that isn't `Json` is encoded with `Json.encode`, and text is decoded into
				// the type the context names with `Json.decode`
				other := ""
				if key == "Json.stringify" {
					an := node(s, infer(c, v.args[0]))
					if (an.kind == .Con && an.name != "Json") || an.kind == .Record do other = "encode"
				} else if expected != 0 {
					en := node(s, expected)
					if (en.kind == .Con && en.name != "Json") || en.kind == .Record do other = "decode"
				}
				if key == "Json.stringify" {
					// `Json.stringify(Json.encode(x))`: `encode` already gives the text, so the
					// wrapper goes, not the name
					if is_json_encode_call(v.args[0]) {
						d := rerr(c, "Z0301", cv.name_span, "`Json.encode` already gives the JSON text; `Json.stringify` would print a `Json` value")
						diag.with_fix(d, "drop `Json.stringify`", e.span, expr_text(c, v.args[0]), .Machine)
						e.v = v.args[0].v
						return infer(c, e, expected)
					}
				}
				if other != "" {
					d := rerr(c, "Z0301", cv.name_span, other == "encode" ? "`Json.stringify` prints a `Json` value; any other value is written with `Json.encode`" : "`Json.parse` gives a `Json` value; text is read into a type with `Json.decode`")
					diag.with_fix(d, fmt.tprintf("write `Json.%s`", other), cv.name_span, other, .Machine)
					cv.name = other
					return infer_call(c, e, v, expected)
				}
			}
			if (key == "Row.map" && len(v.args) == 2) || (key == "Row.fold" && len(v.args) == 3) {
				return infer_row_combinator(c, e, v, key == "Row.fold", expected)
			}
			if key == "Async.all" && len(v.args) == 1 {
				if rec, isrec := v.args[0].v.(syntax.Record_E); isrec && rec.spread == nil && len(rec.fields) > 0 {
					return infer_all_record(c, e, rec)
				}
			}
			if g, ok2 := c.globals[key]; ok2 && g.kind == .Fn {
				// static call `Type.fn(args)`
				t := instantiate_global(c, key, g.ty, e.span)
				fn := node(s, t)
				if fn.kind == .Fun && len(fn.args) != len(v.args) && len(cv.name) > 0 {
					// `Response.json(200, x)`: `json` reads one; `ofJson` builds one
					alt := fmt.tprintf("%s.of%c%s", id.name, cv.name[0] >= 'a' && cv.name[0] <= 'z' ? cv.name[0] - 32 : cv.name[0], cv.name[1:])
					if ag, okk := c.globals[alt]; okk && ag.kind == .Fn {
						at := instantiate_global(c, alt, ag.ty, e.span)
						if an := node(s, at); an.kind == .Fun && len(an.args) == len(v.args) {
							short := alt[len(id.name) + 1:]
							d := err(c, "Z0303", cv.name_span, "`%s` reads from a `%s`; `%s.%s(…)` builds one", key, id.name, id.name, short)
							diag.with_fix(d, fmt.tprintf("use `%s`", short), cv.name_span, short, .Machine)
							key = alt
							t = at
							fn = an
						}
					}
				}
				v.kind = .Global
				v.target = strings.clone(key)
				if key == "Regex.new" && len(v.args) == 1 do check_regex_literal(c, v.args[0])
				derived := key == "Json.decode" || key == "Args.parse"
				if derived do derive_prepare(c, key, v, e.span)
				elaborate_options(c, fn.args, &v.args, e.span)
				check_args(c, fn.args, v.args[:], e.span, fmt.tprintf("`%s`", key), fn.a)
				if derived do derive_record(c, key, v, fn.a, e.span)
				require_row(c, fn.b, e.span, fmt.tprintf("the effects of `%s`", key))
				if key == "Parallel.map" && len(v.args) == 2 do check_send(c, v.args[1])
				return fn.a
			}
			if lookup_local(c, id.name) == nil {
				if ti, isty := c.types[id.name]; isty && !ti.is_record || isty && len(static_names(c, id.name)) > 0 {
					// `Map.empty()`: the type exists; the function doesn't
					statics := static_names(c, id.name)
					d := err(c, "Z0203", cv.name_span, "`%s` has no function `%s`", id.name, cv.name)
					if len(statics) > 0 do diag.with_note(d, "functions of `%s`: %s", id.name, strings.join(statics[:], ", ", context.temp_allocator))
					suggest_static(d, cv.name_span, cv.name, statics[:])
					for a in v.args do infer(c, a)
					return s.t_error
				}
				if _, _, isg := resolve_global(c, id.name); !isg {
					if statics := static_names(c, id.name); len(statics) > 0 {
						// `Http.put(…)`: a namespace of functions without that one
						d := err(c, "Z0203", cv.name_span, "`%s` has no function `%s`", id.name, cv.name)
						diag.with_note(d, "functions of `%s`: %s", id.name, strings.join(statics[:], ", ", context.temp_allocator))
						suggest_static(d, cv.name_span, cv.name, statics[:])
						for a in v.args do infer(c, a)
						return s.t_error
					}
					if zl, known := foreign_type(id.name); known && (zl in c.types || zl in c.effects) {
						// `Promise.all(…)`, `JSON.parse(…)`, `Date.now()`: another language's name
						d := err(c, "Z0203", cv.object.span, "unknown effect or type `%s`: Zlang's is `%s`", id.name, zl)
						fname := cv.name
						exists :: proc(c: ^Checker, owner, f: string) -> bool {
							if ei, isfx := c.effects[owner]; isfx {
								if _, isop := ei.ops[f]; isop do return true
							}
							return dotkey(owner, f) in c.globals
						}
						if !exists(c, zl, fname) {
							if syn, oks := foreign_static(fname); oks && exists(c, zl, syn) do fname = syn
						}
						whole := Span{cv.object.span.lo, cv.name_span.hi}
						if exists(c, zl, fname) {
							diag.with_fix(d, fmt.tprintf("use `%s.%s`", zl, fname), whole, dotkey(zl, fname), .Machine)
						} else {
							statics := static_names(c, zl)
							if len(statics) > 0 do diag.with_note(d, "functions of `%s`: %s", zl, strings.join(statics[:], ", ", context.temp_allocator))
							diag.with_fix(d, fmt.tprintf("use `%s`", zl), cv.object.span, zl, .Review)
						}
						for a in v.args do infer(c, a)
						return s.t_error
					}
					cands := make([dynamic]string, context.temp_allocator)
					for k in c.effects do append(&cands, k)
					if id.name in c.ambiguous_names {
						for a in v.args do infer(c, a)
						return s.t_error
					}
					d := err(c, "Z0203", id.name == "" ? e.span : cv.object.span, "unknown effect or type `%s`", id.name)
					if sug := diag.suggest(id.name, cands[:]); sug != "" do diag.with_fix(d, fmt.tprintf("did you mean `%s`?", sug), cv.object.span, sug, .Review)
					for a in v.args do infer(c, a)
					return s.t_error
				}
			}
		}
		// `o.orFail(error)`: the value of a `Some`, or `fail(error)` (absence as a typed error);
		// rewritten in place like `r.orFail()`, so `fail` sees the concrete error type
		if cv.name == "orFail" && len(v.args) == 1 {
			span := e.span
			m := syntax.Match_E{scrutinee = cv.object}
			some_p := syntax.Ctor_P{name = "Option.Some"}
			append(&some_p.args, syntax.new_pat(span, syntax.Bind_P{name = "$some"}))
			raise := syntax.Call_E{callee = syntax.new_expr(span, syntax.Ident_E{name = "fail"})}
			append(&raise.args, v.args[0])
			append(&m.arms, syntax.Arm{pat = syntax.new_pat(span, some_p), body = syntax.new_expr(span, syntax.Ident_E{name = "$some"})})
			append(&m.arms, syntax.Arm{pat = syntax.new_pat(span, syntax.Ctor_P{name = "Option.None"}), body = syntax.new_expr(span, raise)})
			e.v = m
			return infer_match(c, e, &e.v.(syntax.Match_E), 0)
		}
		// `r.orFail()`: rewritten in place to a match, so `fail` sees the concrete error type
		if cv.name == "orFail" && len(v.args) == 0 {
			span := e.span
			m := syntax.Match_E{scrutinee = cv.object}
			ok_p := syntax.Ctor_P{name = "Result.Ok"}
			append(&ok_p.args, syntax.new_pat(span, syntax.Bind_P{name = "$ok"}))
			err_p := syntax.Ctor_P{name = "Result.Err"}
			append(&err_p.args, syntax.new_pat(span, syntax.Bind_P{name = "$err"}))
			raise := syntax.Call_E{callee = syntax.new_expr(span, syntax.Ident_E{name = "fail"})}
			append(&raise.args, syntax.new_expr(span, syntax.Ident_E{name = "$err"}))
			append(&m.arms, syntax.Arm{pat = syntax.new_pat(span, ok_p), body = syntax.new_expr(span, syntax.Ident_E{name = "$ok"})})
			append(&m.arms, syntax.Arm{pat = syntax.new_pat(span, err_p), body = syntax.new_expr(span, raise)})
			e.v = m
			return infer_match(c, e, &e.v.(syntax.Match_E), 0)
		}
		// method call: x.f(args)
		ot := infer(c, cv.object)
		if t, handled := try_method(c, e, v, &cv, unwrap_handler(c, ot)); handled do return t
	}
	// call of a function value
	if lam, is_lam := v.callee.v.(syntax.Lambda_E); is_lam && len(lam.params) == len(v.args) {
		// a lambda applied where it is written (`(x => body)(a)`, and Row.map's elaboration):
		// its arguments first, so the body is checked knowing its parameters' types
		arg_ts := make([]Type_Id, len(v.args), context.temp_allocator)
		for a, i in v.args do arg_ts[i] = infer(c, a)
		ret := new_var(s, c.level)
		ft := infer(c, v.callee, fun(s, arg_ts, ret, new_var(s, c.level, true)))
		v.kind = .Value
		fn := node(s, ft)
		if fn.kind == .Fun && len(fn.args) == len(v.args) {
			for a, i in v.args do expect_type(c, arg_ts[i], fn.args[i], a.span, fmt.tprintf("argument %d of this function", i + 1))
			require_row(c, fn.b, e.span, "the latent effects of this function value")
			return fn.a
		}
		return ret
	}
	ft := infer(c, v.callee)
	v.kind = .Value
	fn := node(s, ft)
	if fn.kind == .Fun {
		check_args(c, fn.args, v.args[:], e.span, "this function")
		require_row(c, fn.b, e.span, "the latent effects of this function value")
		return fn.a
	}
	if fn.kind == .Error {
		for a in v.args do infer(c, a)
		return s.t_error
	}
	params := make([]Type_Id, len(v.args))
	for a, i in v.args do params[i] = infer(c, a)
	ret := new_var(s, c.level)
	if !unify(s, ft, fun(s, params, ret, s.t_empty_row)) {
		n: Namer
		if fe, isf := v.callee.v.(syntax.Field_E); isf && len(v.args) == 0 {
			// `m.text()` where `text` is a field (a property elsewhere, a method in some
			// languages): the value is read without a call
			d := err(c, "Z0301", fe.name_span, "`%s` is a field (`%s`), not a method: write `.%s` without `()`", fe.name, type_string(s, ft, &n), fe.name)
			diag.with_fix(d, "remove `()`", Span{v.callee.span.hi, e.span.hi}, "", .Machine)
			return ft
		}
		err(c, "Z0301", v.callee.span, "this is not a function: it has type `%s`", type_string(s, ft, &n))
		return s.t_error
	}
	return ret
}

// Resolves `x.f(args)`: record field holding a function, `Type.f` method, or UFCS `f(x, args)`.
@(private)
try_method :: proc(c: ^Checker, e: ^syntax.Expr, v: ^syntax.Call_E, f: ^syntax.Field_E, ot: Type_Id) -> (Type_Id, bool) {
	s := &c.s
	on := node(s, ot)
	if on.kind == .Error {
		for a in v.args do infer(c, a)
		return s.t_error, true
	}
	// 1. field of a record
	if on.kind == .Record {
		if _, ok := row_find(s, on.a, f.name); ok do return 0, false
	}
	if on.kind == .Var && on.lit {
		// a method of an integer literal's value (`1.toString()`, `n.times`): it is an `Int`,
		// as it would be by default, now that a method needs to know
		unify(s, ot, s.t_int)
		on = node(s, ot)
	}
	target := ""
	if on.kind == .Record {
		// Records are structural: a method `fn Point.f` applies to any record that fits Point.
		if owners, ok := c.methods[f.name]; ok {
			cands := make([dynamic]string, context.temp_allocator)
			for o in owners {
				ti, isrec := c.types[o]
				if !isrec || !(ti.is_record || (ti.is_alias && ti.record != 0 && node(s, ti.record).kind == .Record)) do continue
				if record_fits(s, ot, owner_type(c, o)) do append(&cands, o)
			}
			if len(cands) == 1 do target = fmt.aprintf("%s.%s", cands[0], f.name)
		}
	}
	if on.kind == .Con {
		key := dotkey(on.name, f.name)
		if g, ok := c.globals[key]; ok && g.kind == .Fn do target = strings.clone(key)
	} else if on.kind == .Var {
		if ab, isab := c.ability_methods[f.name]; isab {
			if _, hinted := c.method_hints[f.name_span.lo]; !hinted do return infer_ability_call(c, e, v, f, ot, ab), true
		}
		if owners, ok := c.methods[f.name]; ok {
			if hint, ok2 := c.method_hints[f.name_span.lo]; ok2 {
				target = fmt.aprintf("%s.%s", hint, f.name)
			} else if len(owners) == 1 {
				target = fmt.aprintf("%s.%s", owners[0], f.name)
			} else {
				append(&c.ambiguous, Ambiguous{receiver = ot, name = f.name, span_lo = f.name_span.lo})
				// Ambiguous: several types have this method and the receiver's type is not
				// known yet. (Deferred resolution is planned; until then, ask for a hint.)
				cands := make([dynamic]string, context.temp_allocator)
				for o in owners do append(&cands, dotkey(o, f.name))
				d := err(c, "Z0210", f.name_span, "`.%s` is ambiguous here (%s): the type of the receiver is not known yet", f.name, strings.join(cands[:], ", ", context.temp_allocator))
				if id, isid := f.object.v.(syntax.Ident_E); isid {
					opts := make([dynamic]string, context.temp_allocator)
					for o in owners {
						ti, isty := c.types[o]
						arity := isty ? ti.nparams : (o == "List" || o == "Ref" || o == "Fiber" || o == "Channel" || o == "Option" ? 1 : 0)
						if arity == 0 do append(&opts, fmt.tprintf("`%s: %s`", id.name, o))
						else {
							vars := []string{"a", "b", "c", "d"}
							fmt_args := strings.join(vars[:min(arity, 4)], ", ", context.temp_allocator)
							append(&opts, fmt.tprintf("`%s: %s<%s>`", id.name, o, fmt_args))
						}
					}
					diag.with_help(d, "annotate where `%s` is introduced: %s", id.name, strings.join(opts[:], " or ", context.temp_allocator))
				} else {
					diag.with_help(d, "annotate the value's type where it is introduced")
				}
				for a in v.args do infer(c, a)
				return s.t_error, true
			}
		}
	}
	// `n.times do |i| … end` (Ruby): a range loop, `for(0..n) do |i| … end`
	if target == "" && f.name == "times" && len(v.args) == 1 && on.kind == .Con && on.name == "Int" {
		if _, isl := v.args[0].v.(syntax.Lambda_E); isl {
			n := expr_text(c, f.object)
			repl := fmt.tprintf("for(0..%s)", n)
			d := rerr(c, "Z0208", f.name_span, "Zlang counts with a range: `%s do |i| … end`", repl)
			diag.with_fix(d, fmt.tprintf("write `%s`", repl), Span{f.object.span.lo, f.name_span.hi}, repl, .Machine)
			r := syntax.Call_E{callee = syntax.new_expr(f.object.span, syntax.Ident_E{name = "Range"})}
			append(&r.args, syntax.new_expr(f.object.span, syntax.Int_E{value = 0}), f.object)
			lam := v.args[0]
			v.callee = syntax.new_expr(f.name_span, syntax.Ident_E{name = "for"})
			v.args = make([dynamic]^syntax.Expr)
			append(&v.args, syntax.new_expr(f.object.span, r), lam)
			return infer_call(c, e, v), true
		}
	}
	// `f.read()`, `f.readlines()`, `f.write(text)` (Python's files): a `Reader`'s `read` takes a
	// byte count, so the whole text is `readAll(f)`; a `Writer` writes `Bytes`, text with
	// `writeText(w, s)`
	if on.kind == .Con && on.name != "List" && on.name != "Map" && on.name != "String" {
		reader := fmt.tprintf("%s.read", on.name) in c.globals
		writer := fmt.tprintf("%s.write", on.name) in c.globals
		recv := expr_text(c, f.object)
		repl := ""
		switch {
		case reader && f.name == "read" && len(v.args) == 0:
			repl = fmt.tprintf("readAll(%s)", recv)
		case reader && (f.name == "readlines" || f.name == "readLines") && len(v.args) == 0:
			repl = fmt.tprintf("readAll(%s).lines()", recv)
		case writer && f.name == "write" && len(v.args) == 1:
			if an := node(s, infer(c, v.args[0])); an.kind == .Con && an.name == "String" {
				repl = fmt.tprintf("writeText(%s, %s)", recv, expr_text(c, v.args[0]))
			}
		}
		if repl != "" {
			d := rerr(c, "Z0303", f.name_span, "`%s.%s` %s: write `%s`", on.name, f.name, f.name == "write" ? "takes `Bytes`; text goes through `writeText`" : "reads a byte count at a time; the whole text is `readAll`", repl)
			diag.with_fix(d, fmt.tprintf("write `%s`", repl), e.span, repl, .Machine)
			obj := f.object
			call := syntax.Call_E{}
			if f.name == "write" {
				call.callee = syntax.new_expr(f.name_span, syntax.Ident_E{name = "writeText"})
				append(&call.args, obj, v.args[0])
				e.v = call
			} else {
				call.callee = syntax.new_expr(f.name_span, syntax.Ident_E{name = "readAll"})
				append(&call.args, obj)
				if f.name == "read" {
					e.v = call
				} else {
					outer := syntax.Call_E{callee = syntax.new_expr(f.name_span, syntax.Field_E{object = syntax.new_expr(e.span, call), name = "lines", name_span = f.name_span})}
					e.v = outer
				}
			}
			return infer(c, e), true
		}
	}
	// `xs.iter()`, `.collect()`, `.clone()`, `s.to_string()` (Rust): a Zlang list is eager and
	// every value immutable, so each is the value itself
	if len(v.args) == 0 && (on.kind == .Var || (on.kind == .Con && (on.name == "List" || on.name == "String" || on.name == "Map" || on.name == "Set" || on.name == "Option"))) {
		identity := false
		// a method the type really has is never dropped (`Set.toList` makes a list)
		has_own := on.kind == .Con && dotkey(on.name, f.name) in c.globals
		// a map's `iter()`, `toList()`, `stream()` are its entries (a foreign name, below)
		if on.kind == .Con && (on.name == "Map" || on.name == "Set") && f.name != "clone" && f.name != "cloned" && f.name != "to_owned" do has_own = true
		if !has_own do switch f.name {
		case "iter", "into_iter", "iter_mut", "collect", "cloned", "copied", "clone", "to_vec", "to_owned", "as_slice", "by_ref", "into", "as_ref", "deref", "stream", "toList", "asList":
			identity = on.kind == .Con || !(f.name in c.methods)
		case "to_string", "as_str", "toString":
			identity = on.kind == .Con && on.name == "String"
		}
		// `.ok()` (Rust's Result to Option) on what is already an `Option`
		if f.name == "ok" && on.kind == .Con && on.name == "Option" do identity = true
		if f.name == "count" && on.kind == .Con && on.name == "List" && !identity {
			// `.iter().count()` (Rust): the number of elements, `len()`
			d := rerr(c, "Z0303", f.name_span, "`count` takes a condition; the number of elements is `.len()`")
			diag.with_fix(d, "write `len`", f.name_span, "len", .Machine)
			f.name = "len"
			return try_method(c, e, v, f, ot)
		}
		if identity {
			src := c.sink.sources[c.cur_file].text
			dot := int(f.name_span.lo) - 1
			for dot > 0 && src[dot] != '.' do dot -= 1
			d := rerr(c, "Z0208", f.name_span, "`.%s()` is the value itself in Zlang: lists are eager and values don't change", f.name)
			diag.with_fix(d, fmt.tprintf("remove `.%s()`", f.name), Span{u32(dot), e.span.hi}, "", .Machine)
			e.v = f.object.v
			e.span = f.object.span
			return infer(c, e), true
		}
	}
	// `xs.max(Comparator.comparing(f))`, `sort(Comparator.comparing(f))` (Java): by a key,
	// `maxBy(f)`, `sortBy(f)`
	if on.kind == .Con && on.name == "List" && len(v.args) == 1 && (f.name == "max" || f.name == "min" || f.name == "sort" || f.name == "sorted") {
		if cc, iscc := v.args[0].v.(syntax.Call_E); iscc && len(cc.args) == 1 {
			if cf, iscf := cc.callee.v.(syntax.Field_E); iscf && cf.name == "comparing" {
				if cid, iscid := cf.object.v.(syntax.Ident_E); iscid && cid.name == "Comparator" {
					zl := f.name == "max" ? "maxBy" : f.name == "min" ? "minBy" : "sortBy"
					repl := fmt.tprintf("%s(%s)", zl, expr_text(c, cc.args[0]))
					d := rerr(c, "Z0208", f.name_span, "a key goes straight to `%s`: `.%s`", zl, repl)
					diag.with_fix(d, fmt.tprintf("write `.%s`", repl), Span{f.name_span.lo, e.span.hi}, repl, .Machine)
					f.name = zl
					v.args[0] = cc.args[0]
					return try_method(c, e, v, f, ot)
				}
			}
		}
	}
	// `opt.orElse(value)` (Java): the value when absent is `unwrapOr` (Zlang's `orElse` takes
	// another `Option`)
	if on.kind == .Con && on.name == "Option" && f.name == "orElse" && len(v.args) == 1 {
		an := node(s, infer(c, v.args[0]))
		if an.kind == .Con && an.name != "Option" {
			d := rerr(c, "Z0208", f.name_span, "`orElse` takes another `Option`; a plain value when absent is `unwrapOr`")
			diag.with_fix(d, "write `unwrapOr`", f.name_span, "unwrapOr", .Machine)
			f.name = "unwrapOr"
			return try_method(c, e, v, f, ot)
		}
	}
	// `xs.forEach((x, i) => …)`, `xs.map((x, i) => …)` (JavaScript): the index comes from
	// `indexed()`, whose pairs are `(i, x)`: `xs.indexed().each do |(i, x)| … end`
	if on.kind == .Con && on.name == "List" && len(v.args) == 1 && (f.name == "each" || f.name == "map" || f.name == "filter" || f.name == "any" || f.name == "all" || f.name == "find") {
		// (two parameters over a list of pairs take the pair apart, as `|(a, b)|` does)
		elem := len(on.args) == 1 ? node(s, on.args[0]) : Node{}
		pair_elems := elem.kind == .Record && len(row_labels(s, elem.a)) == 2 && is_tuple_labels(row_labels(s, elem.a)[:])
		if lam, isl := &v.args[0].v.(syntax.Lambda_E); isl && len(lam.params) == 2 && elem.kind != .Var && !pair_elems {
			x, i := lam.params[0], lam.params[1]
			src := c.sink.sources[c.cur_file].text
			d := rerr(c, "Z0301", Span{x.span.lo, i.span.hi}, "a `%s` block takes one element; the index comes from `.indexed()`: `|(%s, %s)|`", f.name, i.name, x.name)
			fx := diag.Fix{title = fmt.tprintf("write `.indexed().%s do |(%s, %s)| … end`", f.name, i.name, x.name), applicability = .Machine}
			append(&fx.edits, diag.Edit{Span{f.name_span.lo - 1, f.name_span.lo - 1}, ".indexed()"})
			if lam.is_block && int(x.span.lo) > 0 && src[x.span.lo - 1] == '|' {
				append(&fx.edits, diag.Edit{Span{x.span.lo, i.span.hi}, fmt.tprintf("(%s, %s)", i.name, x.name)})
			} else {
				// an arrow function: the block form, with the body as it is
				body_src := expr_text(c, lam.body)
				append(&fx.edits, diag.Edit{Span{f.name_span.hi, e.span.hi}, fmt.tprintf(" do |(%s, %s)| %s end", i.name, x.name, body_src)})
			}
			append(&d.fixes, fx)
			// check it as written that way
			hidden := fmt.aprintf("$pair%d", x.span.lo)
			blk := syntax.Block_E{}
			for prm, k in ([]syntax.Param{i, x}) {
				l := new(syntax.Let_S)
				l^ = syntax.Let_S{name = prm.name, name_span = prm.span, value = syntax.new_expr(prm.span, syntax.Field_E{object = syntax.new_expr(prm.span, syntax.Ident_E{name = hidden}), name = fmt.aprintf("_%d", k), name_span = prm.span}), span = prm.span}
				append(&blk.stmts, l)
			}
			append(&blk.stmts, lam.body)
			clear(&lam.params)
			append(&lam.params, syntax.Param{name = hidden, span = x.span})
			lam.body = syntax.new_expr(lam.body.span, blk)
			idx := syntax.Call_E{callee = syntax.new_expr(f.object.span, syntax.Field_E{object = f.object, name = "indexed", name_span = f.name_span})}
			f.object = syntax.new_expr(f.object.span, idx)
			return infer(c, e), true
		}
	}
	// `s.split()` (Python): splitting on whitespace is `words()`
	if target == "String.split" && len(v.args) == 0 {
		d := rerr(c, "Z0303", f.name_span, "`split` takes the separator; splitting on whitespace is `.words()`")
		diag.with_fix(d, "use `words`", f.name_span, "words", .Machine)
		target = "String.words"
		f.name = "words"
	}
	// `xs.sort(key: f, reverse: true)` (Python's keyword arguments): `sortBy(f)`
	if target == "List.sort" && len(v.args) == 1 {
		if rec, isr := v.args[0].v.(syntax.Record_E); isr && rec.spread == nil {
			key: ^syntax.Expr
			reverse := false
			for fi in rec.fields {
				if fi.name == "key" do key = fi.value
				if fi.name == "reverse" {
					// anything but a literal `false` may reverse (`True`, a variable): keep it
					reverse = true
					if b, isb := fi.value.v.(syntax.Bool_E); isb do reverse = b.value
				}
			}
			if key != nil {
				// Python's `reverse=True` keeps equal keys in order: `sortByDescending` (stable)
				method := reverse ? "sortByDescending" : "sortBy"
				repl := fmt.tprintf("%s(%s)", method, expr_text(c, key))
				d := rerr(c, "Z0303", f.name_span, "`sort` takes no key: sorting by one is `%s`", repl)
				diag.with_fix(d, fmt.tprintf("write `%s`", repl), Span{f.name_span.lo, e.span.hi}, repl, .Machine)
				if reverse {
					f.name = method
					clear(&v.args)
					append(&v.args, key)
					return infer(c, e), true
				}
				target = "List.sortBy"
				f.name = "sortBy"
				clear(&v.args)
				append(&v.args, key)
			}
		}
	}
	// `xs.sortBy((a, b) => …)`: a comparator where a key function goes
	if target == "List.sortBy" && len(v.args) == 1 {
		if lam, isl := v.args[0].v.(syntax.Lambda_E); isl && len(lam.params) == 2 {
			d := rerr(c, "Z0301", f.name_span, "`sortBy` takes a key function (`p => p.1`); a comparator `(a, b) => …` goes to `sortWith`")
			diag.with_help(d, "`sortWith` wants a negative, zero or positive `Int`, like `b.1 - a.1` for descending order; with a key, descending is `sortBy(p => 0 - p.1)`")
			diag.with_fix(d, "use `sortWith`", f.name_span, "sortWith", .Machine)
			target = "List.sortWith"
			f.name = "sortWith"
		}
	}
	// the prelude's `_methods` are its private helpers
	if target != "" && c.cur_file != 0 && is_private_name(target) {
		if g, ok := c.globals[target]; ok && g.file == 0 do target = ""
	}
	// 3. uniform call syntax: a global fn whose first parameter fits
	if target == "" {
		if key, g, ok := resolve_global(c, f.name); ok && (g.kind == .Fn || g.kind == .Builtin) {
			target = key
		}
	}
	if target == "" {
		// another language's method name, on a value whose type is known or not yet
		// (`list.reduce(f, 0)` on an unannotated parameter): Zlang's, checked as written
		if on.kind == .Con || (on.kind == .Var && !(f.name in c.methods)) {
			owner := on.kind == .Con ? on.name : ""
			zl, ok := foreign_method(c, owner, f.name)
			if !ok && owner == "" {
				for probe in ([]string{"List", "String", "Map"}) {
					if zl, ok = foreign_method(c, probe, f.name); ok do break
				}
			}
			if ok {
				foreign_rename(c, e, v, f, zl, ot)
				return try_method(c, e, v, f, ot)
			}
		}
		if on.kind == .Var || on.kind == .Record do return 0, false // treat as a field holding a function
		n: Namer
		d := err(c, "Z0208", f.name_span, "no method `%s` on type `%s`", f.name, type_string(s, ot, &n))
		if on.kind == .Con {
			add_method_list(c, d, on.name)
		}
		for a in v.args do infer(c, a)
		return s.t_error, true
	}
	if target == "List.sum" && on.kind == .Con && on.name == "List" && len(on.args) == 1 {
		// `.sum()` adds the list's own number type: from `0.0` for a `List<Float>` (the literal
		// `0` of the general definition is an `Int`)
		if en := node(s, on.args[0]); en.kind == .Con && en.name == "Float" do target = "List._sumFloat"
	}
	if on.kind == .Con && on.name == "Duration" && len(v.args) == 0 && (f.name == "ms" || f.name == "ns" || f.name == "seconds") {
		// `d.ms()`: `Duration.ms(n)` builds a duration from a number; a duration's length in
		// milliseconds is `d.toMs()`
		to := f.name == "ms" ? "toMs" : f.name == "ns" ? "toNs" : "toSeconds"
		d := rerr(c, "Z0208", f.name_span, "`Duration.%s(n)` makes a duration; its length in those units is `.%s()`", f.name, to)
		diag.with_fix(d, fmt.tprintf("write `.%s()`", to), f.name_span, to, .Machine)
		f.name = to
		target = fmt.tprintf("Duration.%s", to)
	}
	g := c.globals[target]
	t := instantiate_global(c, target, g.ty, e.span)
	fn := node(s, t)
	// rewrite into a direct call with the receiver as the first argument
	obj := f.object
	inject_at(&v.args, 0, obj)
	v.injected = true
	v.kind = g.kind == .Fn ? .Global : .Builtin
	v.target = target
	if len(fn.args) == 0 {
		err(c, "Z0303", e.span, "`%s` takes no receiver", target)
		return s.t_error, true
	}
	expect_type(c, ot, fn.args[0], obj.span, fmt.tprintf("the receiver of `.%s`", f.name))
	rest := v.args[1:]
	if len(fn.args) - 1 != len(rest) {
		err(c, "Z0303", e.span, "`.%s` takes %d argument(s), but %d were given", f.name, len(fn.args) - 1, len(rest))
		for a in rest do infer(c, a)
	} else {
		mark_discarding(c, fn.args[:], fn.a, v.args[:])
		adapt_tuple_blocks(c, fn.args[:], v.args[:])
		for a, i in rest {
			at := infer(c, a, fn.args[i + 1])
			expect_type(c, at, fn.args[i + 1], a.span, fmt.tprintf("argument %d of `.%s`", i + 1, f.name))
		}
	}
	if g.kind == .Fn do require_row(c, fn.b, e.span, fmt.tprintf("the effects of `%s`", target))
	return fn.a, true
}

// Could record type `recv` be the record type `want`? Closed rows need the same labels; open
// rows need their known labels to be a subset. Field types must be compatible.
@(private)
record_fits :: proc(s: ^Store, recv, want: Type_Id) -> bool {
	rn := node(s, recv)
	wn := node(s, want)
	if rn.kind != .Record || wn.kind != .Record do return false
	rl := row_labels(s, rn.a)
	wl := row_labels(s, wn.a)
	open := node(s, row_tail(s, rn.a)).kind == .Var
	if !open && len(rl) != len(wl) do return false
	for l in rl {
		wt, ok := row_find(s, wn.a, l)
		if !ok do return false
		rt, _ := row_find(s, rn.a, l)
		if !compatible(s, rt, wt) do return false
	}
	return true
}

// `Settings({ theme: "dark" })` / `Settings(theme: "dark")` / `Settings()`: a record of the
// named type with its field defaults filled in (spec §3.3). The call becomes the record
// literal (defaults are calls of `Settings.$field`), so the engines see nothing new.
@(private)
infer_record_construct :: proc(c: ^Checker, e: ^syntax.Expr, v: ^syntax.Call_E, name: string, ti: Type_Info) -> Type_Id {
	s := &c.s
	if len(v.args) > 1 {
		d := err(c, "Z0303", e.span, "`%s` takes one record: `%s({{ field: value }})`", name, name)
		_ = d
		for a in v.args do infer(c, a)
		return s.t_error
	}
	lit: syntax.Record_E
	if len(v.args) == 1 {
		if r, isr := v.args[0].v.(syntax.Record_E); isr do lit = r
		else do lit = syntax.Record_E{spread = v.args[0]}
	}
	default_call :: proc(field: string, type_name: string, span: Span) -> ^syntax.Expr {
		callee := new(syntax.Expr)
		callee^ = syntax.Expr{span = span, v = syntax.Ident_E{name = default_key(type_name, field)}}
		call := new(syntax.Expr)
		call^ = syntax.Expr{span = span, v = syntax.Call_E{callee = callee}}
		return call
	}
	none_expr :: proc(span: Span) -> ^syntax.Expr {
		x := new(syntax.Expr)
		x^ = syntax.Expr{span = span, v = syntax.Ident_E{name = "Option.None"}}
		return x
	}
	// an `Option` field without a default starts as `None` (as it does when a reload adds it)
	is_option :: proc(f: syntax.Field_T) -> bool {
		n, ok := f.ty.v.(syntax.Named_T)
		return ok && n.name == "Option"
	}
	given := make(map[string]bool, 8, context.temp_allocator)
	for f in lit.fields do given[f.name] = true
	reported := false
	if lit.spread == nil {
		missing := make([dynamic]string, context.temp_allocator)
		for f in ti.decl.fields {
			if given[f.name] do continue
			if f.default != nil {
				append(&lit.fields, syntax.Field_Init{name = f.name, span = e.span, value = default_call(f.name, name, e.span)})
			} else if is_option(f) {
				append(&lit.fields, syntax.Field_Init{name = f.name, span = e.span, value = none_expr(e.span)})
			} else {
				append(&missing, f.name)
			}
		}
		for f in lit.fields {
			known := false
			for df in ti.decl.fields do if df.name == f.name do known = true
			if !known {
				reported = true
				d := err(c, "Z0309", f.span, "`%s` has no field `%s`", name, f.name)
				cands := make([dynamic]string, context.temp_allocator)
				for df in ti.decl.fields do append(&cands, df.name)
				if sug := diag.suggest(f.name, cands[:]); sug != "" do diag.with_fix(d, fmt.tprintf("did you mean `%s`?", sug), f.span, sug, .Review)
			}
		}
		if len(missing) > 0 {
			reported = true
			holes := make([dynamic]string, context.temp_allocator)
			for m in missing do append(&holes, fmt.tprintf("%s: ?", m))
			d := err(c, "Z0310", e.span, "`%s` needs %s (no default)", name, strings.join(missing[:], ", ", context.temp_allocator))
			diag.with_help(d, "give the field a value, or a default in the type: `%s: Type = value`", missing[0])
			if len(v.args) == 1 {
				if r, isr := v.args[0].v.(syntax.Record_E); isr && len(r.fields) > 0 {
					at := r.fields[len(r.fields) - 1].value.span.hi
					diag.with_fix(d, "add the missing fields (each `?` is a typed hole)", Span{at, at}, fmt.tprintf(", %s", strings.join(holes[:], ", ", context.temp_allocator)), .Review)
				}
			}
		}
	}
	e.v = lit
	rec := &e.v.(syntax.Record_E)
	// the fields' declared types guide their values: a nested options literal gets its defaults
	t := infer_record(c, e, rec, ti.record)
	if rec.spread != nil {
		// the spread's fields are known now: fill the defaults it does not provide
		if rn := node(s, t); rn.kind == .Record {
			have := row_labels(s, rn.a)
			row := rn.a
			for f in ti.decl.fields {
				if (f.default == nil && !is_option(f)) || slice.contains(have[:], f.name) do continue
				call := f.default != nil ? default_call(f.name, name, e.span) : none_expr(e.span)
				append(&rec.fields, syntax.Field_Init{name = f.name, span = e.span, value = call})
				row = row_ext(s, f.name, infer(c, call), row)
			}
			t = record(s, row)
		}
	}
	want := instantiate_record_type(c, ti)
	if !reported do expect_type(c, t, want, e.span, fmt.tprintf("a `%s`", name))
	return want
}

// The source text of an expression, for fixes.
@(private)
expr_text :: proc(c: ^Checker, x: ^syntax.Expr) -> string {
	src := c.sink.sources[c.cur_file].text
	if int(x.span.hi) <= len(src) && x.span.lo <= x.span.hi do return src[x.span.lo:x.span.hi]
	return "?"
}

// `len(xs)`, `str(x)`, `sorted(xs)`: other languages' free functions, which Zlang spells as
// methods (or `show`). Reported with the call rewritten, when the name means nothing here.
@(private)
foreign_free_call :: proc(c: ^Checker, e: ^syntax.Expr, v: ^syntax.Call_E, name: string) -> bool {
	if len(v.args) != 1 do return false
	method := ""
	review := false
	switch name {
	case "parseInt", "int", "atoi", "Number", "toInt", "parse_int":
		method = "toInt().unwrap"
		review = true
	case "parseFloat", "float", "atof", "toFloat", "parse_float":
		method = "toFloat().unwrap"
		review = true
	case "len", "length", "size", "count": method = "len"
	case "close":                          method = "close"
	case "sum":                            method = "sum"
	case "sorted":                         method = "sort"
	case "reversed":                       method = "reverse"
	case "str", "string", "toString":      method = "show"
	case: return false
	}
	if lookup_local(c, name) != nil do return false
	if _, _, ok := resolve_global(c, name); ok do return false
	at := node(&c.s, infer(c, v.args[0]))
	// `sorted(m)` on a map (Python): its keys, which a Zlang map already keeps in order
	if method == "sort" && at.kind == .Con && at.name == "Map" do method = "keys"
	if at.kind == .Con && (method == "toInt().unwrap" || method == "toFloat().unwrap") {
		// a number converts without failing: `int(2.7)` truncates (Python's too), `float(3)`
		switch {
		case at.name == "Float" && method == "toInt().unwrap": method, review = "toInt", false
		case at.name == "Int" && method == "toFloat().unwrap": method, review = "toFloat", false
		}
	}
	arg := expr_text(c, v.args[0])
	recv := arg
	#partial switch _ in v.args[0].v {
	case syntax.Ident_E, syntax.Call_E, syntax.Field_E, syntax.List_E, syntax.Str_E, syntax.Int_E:
	case: recv = fmt.tprintf("(%s)", arg)
	}
	repl := method == "show" ? fmt.tprintf("show(%s)", arg) : fmt.tprintf("%s.%s()", recv, method)
	d := rerr(c, "Z0201", v.callee.span, "unknown name `%s`: Zlang writes `%s`", name, repl)
	if review {
		// a number from text may not be one: `toInt()` is an `Option`, and `unwrap` makes
		// bad input a defect (Python's `int` raises); `match` or `unwrapOr(d)` handle it
		diag.with_help(d, "`s.toInt()` is `None` for text that isn't a number; `unwrap()` makes that a defect, `unwrapOr(0)` or a `match` handles it")
		diag.with_fix(d, fmt.tprintf("write `%s`", repl), e.span, repl, .Review)
	} else {
		diag.with_fix(d, fmt.tprintf("write `%s`", repl), e.span, repl, .Machine)
	}
	return true
}

// `csv.DictReader(f)`, `csv.reader(f)` (Python): `Csv.records(readAll(f))` (a map per row, by
// the header) and `Csv.parse(readAll(f))` (lists of fields).
@(private)
foreign_csv :: proc(c: ^Checker, e: ^syntax.Expr, v: ^syntax.Call_E) -> bool {
	path := foreign_path(c, v.callee)
	fname := ""
	switch path {
	case "csv.DictReader": fname = "records"
	case "csv.reader":     fname = "parse"
	case: return false
	}
	if len(v.args) != 1 do return false
	src := v.args[0]
	// a file or other `Reader` is read whole; text is parsed as it is
	text := src
	src_text := expr_text(c, src)
	arg := src_text
	if an := node(&c.s, infer(c, src)); !(an.kind == .Con && an.name == "String") {
		arg = fmt.tprintf("readAll(%s)", src_text)
		rc := syntax.Call_E{callee = syntax.new_expr(src.span, syntax.Ident_E{name = "readAll"})}
		append(&rc.args, src)
		text = syntax.new_expr(src.span, rc)
	}
	repl := fmt.tprintf("Csv.%s(%s)", fname, arg)
	d := rerr(c, "Z0201", v.callee.span, "unknown name `csv`: Zlang writes `%s`", repl)
	diag.with_fix(d, fmt.tprintf("write `%s`", repl), e.span, repl, .Machine)
	call := syntax.Call_E{callee = syntax.new_expr(v.callee.span, syntax.Field_E{object = syntax.new_expr(v.callee.span, syntax.Ident_E{name = "Csv"}), name = fname, name_span = v.callee.span})}
	append(&call.args, text)
	e.v = call
	return true
}

// `defaultdict(int)`, `Counter()`, `dict()`, `list()`, `set()` (Python): `[:]`, `[]`,
// `Set.new()`. A counting map's `m[k] += 1` is an `update` that starts a missing key from zero.
@(private)
foreign_collection :: proc(c: ^Checker, e: ^syntax.Expr, v: ^syntax.Call_E, name: string) -> bool {
	repl := ""
	switch name {
	case "defaultdict":
		if len(v.args) != 1 do return false
		repl = "[:]"
	case "Counter", "dict", "OrderedDict":
		if len(v.args) != 0 do return false
		repl = "[:]"
	case "list":
		if len(v.args) != 0 do return false
		repl = "[]"
	case "set":
		if len(v.args) != 0 do return false
		repl = "Set.new()"
	case: return false
	}
	if lookup_local(c, name) != nil do return false
	if _, _, ok := resolve_global(c, name); ok do return false
	d := rerr(c, "Z0201", v.callee.span, "unknown name `%s`: Zlang writes `%s`", name, repl)
	if name == "defaultdict" || name == "Counter" {
		diag.with_help(d, "a map has no default value; `m[k] += x` on a map is written `m = m.update(k, n => n + x, x)`, which starts a missing key from zero")
	}
	diag.with_fix(d, fmt.tprintf("write `%s`", repl), e.span, repl, .Machine)
	switch repl {
	case "[:]":
		e.v = syntax.Call_E{callee = syntax.new_expr(e.span, syntax.Field_E{object = syntax.new_expr(e.span, syntax.Ident_E{name = "Map"}), name = "new", name_span = e.span})}
	case "[]":
		e.v = syntax.List_E{}
	case:
		e.v = syntax.Call_E{callee = syntax.new_expr(e.span, syntax.Field_E{object = syntax.new_expr(e.span, syntax.Ident_E{name = "Set"}), name = "new", name_span = e.span})}
	}
	return true
}

// `open(path)`, `open(path, "w")` (Python, C): `File.open`, `File.create`, `File.append`.
@(private)
foreign_open :: proc(c: ^Checker, e: ^syntax.Expr, v: ^syntax.Call_E, name: string) -> bool {
	if name != "open" && name != "fopen" do return false
	if len(v.args) < 1 || len(v.args) > 2 do return false
	if lookup_local(c, name) != nil do return false
	if _, _, ok := resolve_global(c, name); ok do return false
	fname := "open"
	if len(v.args) == 2 {
		mode, is_str := v.args[1].v.(syntax.Str_E)
		if !is_str do return false
		switch {
		case strings.contains(mode.value, "w"): fname = "create"
		case strings.contains(mode.value, "a"): fname = "append"
		case strings.contains(mode.value, "+") || strings.contains(mode.value, "x"): return false
		}
	}
	repl := fmt.tprintf("File.%s(%s)", fname, expr_text(c, v.args[0]))
	d := rerr(c, "Z0201", v.callee.span, "unknown name `%s`: Zlang writes `%s`", name, repl)
	diag.with_help(d, "a `File` is a resource, closed when its owner's scope ends; a whole file is `Fs.read(path)` (`Fs.write(path, text)` to write one)")
	diag.with_fix(d, fmt.tprintf("write `%s`", repl), e.span, repl, .Machine)
	v.callee = syntax.new_expr(v.callee.span, syntax.Field_E{object = syntax.new_expr(v.callee.span, syntax.Ident_E{name = "File"}), name = fname, name_span = v.callee.span})
	resize(&v.args, 1)
	return true
}

// The source text of an annotation, for messages.
@(private)
ann_text :: proc(c: ^Checker, te: ^syntax.Type_Expr) -> string {
	src := c.sink.sources[c.cur_file].text
	if int(te.span.hi) <= len(src) && te.span.lo <= te.span.hi do return src[te.span.lo:te.span.hi]
	return "?"
}

@(private)
instantiate_record_type :: proc(c: ^Checker, ti: Type_Info) -> Type_Id {
	if ti.record == 0 do return c.s.t_error
	m: Inst_Map
	for p in ti.params do inst_set(&m, p, new_var(&c.s, c.level))
	return inst_rec(&c.s, ti.record, c.level, &m)
}

// `Async.all({ users: => Users.list(), projects: => Projects.list() })` gives
// `{ users: List<User>, projects: List<Project> }`: the record form maps the row of thunks
// to the row of their results (spec §5.6). It is elaborated into a supervised scope that
// starts one fiber per field and joins them into a record of the same shape.
@(private)
infer_all_record :: proc(c: ^Checker, e: ^syntax.Expr, rec: syntax.Record_E) -> Type_Id {
	sp := e.span
	ident :: proc(sp: Span, name: string) -> ^syntax.Expr {return syntax.new_expr(sp, syntax.Ident_E{name = name})}
	field :: proc(sp: Span, obj: ^syntax.Expr, name: string) -> ^syntax.Expr {
		return syntax.new_expr(sp, syntax.Field_E{object = obj, name = name, name_span = sp})
	}
	blk := syntax.Block_E{}
	out := syntax.Record_E{}
	for f, i in rec.fields {
		tmp := fmt.aprintf("$all%d", i)
		spawn := syntax.Call_E{callee = field(sp, ident(sp, "Async"), "spawn")}
		append(&spawn.args, f.value)
		l := new(syntax.Let_S)
		l^ = syntax.Let_S{name = tmp, name_span = f.span, value = syntax.new_expr(f.value.span, spawn), span = f.span}
		append(&blk.stmts, l)
		join := syntax.Call_E{callee = field(sp, ident(sp, tmp), "join")}
		append(&out.fields, syntax.Field_Init{name = f.name, span = f.span, value = syntax.new_expr(f.span, join)})
	}
	append(&blk.stmts, syntax.new_expr(sp, out))
	lam := syntax.Lambda_E{body = syntax.new_expr(sp, blk), is_block = true}
	call := syntax.Call_E{callee = field(sp, ident(sp, "Async"), "scope")}
	append(&call.args, syntax.new_expr(sp, lam))
	e.v = call
	return infer_call(c, e, &e.v.(syntax.Call_E))
}

// A function that runs on another worker must be Send (spec §6.4): it performs no effects
// (their handlers live on this worker) and captures only immutable values: no `Ref`,
// `Channel` or `Fiber` (local to their fiber) and no function value (which could hold one).
@(private)
check_send :: proc(c: ^Checker, f: ^syntax.Expr) {
	s := &c.s
	#partial switch v in f.v {
	case syntax.Lambda_E:
		if len(v.captured) > 0 {
			d := err(c, "Z0446", f.span, "a parallel block runs on another worker, so it can't perform effects; this one uses %s", strings.join(v.captured[:], ", ", context.temp_allocator))
			diag.with_help(d, "compute in the block and do the effects afterwards, on the results")
		}
		refs := make(map[string]bool, 8, context.temp_allocator)
		bound := make(map[string]int, 8, context.temp_allocator)
		for p in v.params do bound[p.name] = 1
		collect_expr(v.body, &refs, &bound)
		for name in refs {
			l := lookup_local(c, name)
			if l == nil do continue
			if why := not_send(s, l.ty, 0); why != "" {
				n: Namer
				d := err(c, "Z0446", f.span, "a parallel block runs on another worker, so it can't capture `%s` (it holds a %s)", name, why)
				diag.with_help(d, "pass the data it needs as plain values: `%s` has type `%s`", name, type_string(s, l.ty, &n))
			}
		}
	case syntax.Ident_E:
		if v.res == .Global_Fn {
			if g, ok := c.globals[v.key != "" ? v.key : v.name]; ok {
				if fnode := node(s, g.ty); fnode.kind == .Fun && len(row_labels(s, fnode.b)) > 0 {
					d := err(c, "Z0446", f.span, "a parallel function can't perform effects; `%s` uses %s", v.name, strings.join(row_labels(s, fnode.b)[:], ", ", context.temp_allocator))
					_ = d
				}
			}
			return
		}
		d := err(c, "Z0446", f.span, "pass a block or a named function to `Parallel.map`: a function value may capture state local to this worker")
		_ = d
	case:
		d := err(c, "Z0446", f.span, "pass a block or a named function to `Parallel.map`: a function value may capture state local to this worker")
		_ = d
	}
}

// Why a value of type `t` can't cross to another worker ("" if it can).
@(private)
not_send :: proc(s: ^Store, t: Type_Id, depth: int) -> string {
	if depth > 16 do return ""
	n := node(s, t)
	#partial switch n.kind {
	case .Con:
		switch n.name {
		case "Ref":     return "`Ref`"
		case "Channel": return "`Channel`"
		case "Fiber":   return "`Fiber`"
		case "Handler": return "handler value"
		}
		for a in n.args do if w := not_send(s, a, depth + 1); w != "" do return w
	case .Fun:
		return "function"
	case .Record:
		r := resolve(s, n.a)
		for s.nodes[r].kind == .Row_Ext {
			if w := not_send(s, s.nodes[r].a, depth + 1); w != "" do return w
			r = resolve(s, s.nodes[r].b)
		}
	}
	return ""
}

// ---------------------------------------------------------------- handler values (§4.4)

// The record of closures inside a handler value: `primary.find(42)` calls one of them.
@(private)
unwrap_handler :: proc(c: ^Checker, t: Type_Id) -> Type_Id {
	n := node(&c.s, t)
	if n.kind == .Con && n.name == "Handler" && len(n.args) == 2 do return n.args[1]
	return t
}

// `Postgres(url)` used as a value: a service handler instance (`Handler<Database>`). It runs
// the handler's initialization now and captures what its operations need here, like a
// closure. Install it with `handle app() with primary end`, or call `primary.find(42)`.
@(private)
infer_handler_value :: proc(c: ^Checker, e: ^syntax.Expr, v: ^syntax.Call_E, name: string) -> Type_Id {
	s := &c.s
	h := c.handlers[name]
	hd := h.decl
	n, isn := hd.effect.v.(syntax.Named_T)
	ei, found := c.effects[n.name]
	if !isn || !found {
		for a in v.args do infer(c, a)
		return s.t_error
	}
	// only service handlers are first-class: control would outlive its prompt
	why := ""
	for cl in hd.clauses {
		if cl.resume != "" do why = fmt.tprintf("its `%s` clause resumes explicitly (`with resume`)", cl.op)
		if cl.op == "value" do why = "it has a `value` clause"
		for pt in cl.pats do if _, isb := pt.v.(syntax.Bind_P); !isb && pt != nil do why = fmt.tprintf("its `%s` clause matches a pattern", cl.op)
	}
	for op_name in ei.op_order do if ei.ops[op_name].never do why = fmt.tprintf("`%s.%s` never returns (it aborts)", n.name, op_name)
	if why != "" {
		d := err(c, "Z0432", e.span, "handler `%s` can't be a value: %s", name, why)
		diag.with_help(d, "only service handlers (every clause returns to the operation) are values; install this one where it is used: `handle work() with %s%s end`", name, len(hd.params) > 0 ? "(...)" : "")
		for a in v.args do infer(c, a)
		return s.t_error
	}
	key := ensure_handler_factory(c, name)
	v.callee.v = syntax.Ident_E{name = key}
	t := infer_call(c, e, v)
	return con(s, "Handler", con(s, n.name), t)
}

// `Postgres.$new(url)`: runs the initialization and returns a record with one closure per
// operation. Built and inferred the first time the handler is used as a value; its
// dependencies (the handler and what it calls) are already inferred by then.
@(private)
ensure_handler_factory :: proc(c: ^Checker, name: string) -> string {
	s := &c.s
	key := fmt.aprintf("%s.$new", name)
	if _, ok := c.globals[key]; ok do return key
	h := c.handlers[name]
	hd := h.decl
	eff := hd.effect.v.(syntax.Named_T).name
	ed := c.effects[eff].decl
	fd := new(syntax.Fn_Decl)
	fd^ = syntax.Fn_Decl{name = "$new", owner = name, span = hd.span, name_span = hd.span}
	for p in hd.params do append(&fd.params, syntax.Param{name = p.name, span = p.span, ann = p.ann})
	blk := syntax.Block_E{}
	if hd.init_expr != nil {
		ib := hd.init_expr.v.(syntax.Block_E)
		for st in ib.stmts[:len(ib.stmts) - 1] do append(&blk.stmts, st)
	}
	rec := syntax.Record_E{}
	for cl in hd.clauses {
		lam := syntax.Lambda_E{body = cl.body}
		for p, i in cl.params {
			prm := syntax.Param{name = p.name, span = p.span}
			// the operation's parameter types (when the effect has no type parameters)
			if ed != nil && len(ed.params) == 0 {
				for op in ed.ops do if op.name == cl.op && i < len(op.params) do prm.ann = op.params[i].ann
			}
			append(&lam.params, prm)
		}
		append(&rec.fields, syntax.Field_Init{name = cl.op, span = cl.span, value = syntax.new_expr(cl.span, lam)})
	}
	append(&blk.stmts, syntax.new_expr(hd.span, rec))
	fd.body = syntax.new_expr(hd.span, blk)
	c.globals[key] = Global{kind = .Fn, fn_decl = fd, file = h.file}
	for m in c.modules do if m.file == h.file do append(&m.items, fd)
	// inferred on its own: the caller's locals are invisible, and one level deeper so it
	// generalizes like any top-level function
	saved_locals := c.locals
	c.locals = make([dynamic]Local)
	saved_level, saved_eff, saved_file, saved_cur := c.level, c.eff, c.cur_file, c.sink.current
	c.level = saved_level + 1
	c.cur_file = h.file
	c.sink.current = h.file
	g := &c.globals[key]
	ps := make([]Type_Id, len(fd.params))
	for _, j in ps do ps[j] = new_var(s, c.level)
	g.ty = fun(s, ps, new_var(s, c.level), new_var(s, c.level, true))
	infer_fn(c, fd, g.ty)
	generalize(s, g.ty, saved_level)
	g.done = true
	delete(c.locals)
	c.locals = saved_locals
	c.level, c.eff, c.cur_file, c.sink.current = saved_level, saved_eff, saved_file, saved_cur
	return key
}

// ---------------------------------------------------------------- lambdas

// A named function passed where the expected function type declares latent effects
// (`report(work)` with `report(body: () -> a ! {Fail<e>})`) means the same as the block
// `(x) => work(x)`: the callee supplies those effects. Rewrites the reference into that block.
@(private)
eta_expand_latent :: proc(c: ^Checker, e: ^syntax.Expr, expected: Type_Id) -> bool {
	s := &c.s
	id := e.v.(syntax.Ident_E)
	if lookup_local(c, id.name) != nil do return false
	exp := node(s, expected)
	if exp.kind != .Fun || len(row_labels(s, exp.b)) == 0 do return false
	_, g, ok := resolve_global(c, id.name)
	if !ok || g.kind != .Fn do return false
	fnode := node(s, g.ty)
	if fnode.kind != .Fun || len(fnode.args) != len(exp.args) do return false
	callee := new(syntax.Expr)
	callee^ = syntax.Expr{span = e.span, v = syntax.Ident_E{name = id.name}}
	call := syntax.Call_E{callee = callee}
	lam := syntax.Lambda_E{}
	for i in 0 ..< len(exp.args) {
		name := fmt.aprintf("$eta%d", i)
		append(&lam.params, syntax.Param{name = name, span = e.span})
		arg := new(syntax.Expr)
		arg^ = syntax.Expr{span = e.span, v = syntax.Ident_E{name = name}}
		append(&call.args, arg)
	}
	body := new(syntax.Expr)
	body^ = syntax.Expr{span = e.span, v = call}
	lam.body = body
	e.v = lam
	return true
}

@(private)
infer_lambda :: proc(c: ^Checker, e: ^syntax.Expr, v: ^syntax.Lambda_E, expected: Type_Id) -> Type_Id {
	s := &c.s
	params := make([]Type_Id, len(v.params))
	exp_copy: Node
	exp_fn: ^Node // points at a local copy, never into the store
	if expected != 0 {
		exp_copy = node(s, expected)
		if exp_copy.kind == .Fun && len(exp_copy.args) == len(v.params) do exp_fn = &exp_copy
	}
	tvars := make(map[string]Type_Id, 4, context.temp_allocator)
	for &p, i in v.params {
		params[i] = new_var(s, c.level)
		if exp_fn != nil do unify(s, params[i], exp_fn.args[i])
		if p.ann != nil do expect_type(c, params[i], type_from_ann(c, p.ann, &tvars), p.ann.span, fmt.tprintf("parameter `%s`", p.name))
		p.ty = params[i]
	}
	// Latent effects: concrete labels in the expected function type are provided by the callee
	// when it calls this function. Everything else is captured from the creation site.
	// with no expected function type, nothing is latent: every effect is captured, so the
	// value fits any latent expectation later (an open row it never draws on)
	latent_row := exp_fn == nil ? new_var(s, c.level, true) : s.t_empty_row
	// captured effects get their own row so the escape pass knows exactly what was captured
	cap_row := new_var(s, c.level, true)
	body_eff := cap_row
	clear(&v.latent)
	if exp_fn != nil {
		labels: [dynamic]string
		payloads: [dynamic]Type_Id
		r := resolve(s, exp_fn.b)
		for s.nodes[r].kind == .Row_Ext {
			append(&labels, s.nodes[r].name)
			append(&payloads, s.nodes[r].a)
			r = resolve(s, s.nodes[r].b)
		}
		for i := len(labels) - 1; i >= 0; i -= 1 {
			latent_row = row_ext(s, labels[i], payloads[i], latent_row)
			body_eff = row_ext(s, labels[i], payloads[i], body_eff)
			append(&v.latent, labels[i])
		}
	}
	mark := push_scope(c)
	for p, i in v.params do declare_local(c, p.name, params[i], p.span, true)
	saved := c.eff
	saved_latent := c.latent_now
	c.eff = body_eff
	c.latent_now = v.latent[:]
	// the rest of a scope that owns a resource runs inline, exactly once: its operations are
	// the enclosing function's, and each one reports where it is written
	if v.once && len(v.latent) == 0 do c.eff = saved
	ret := new_var(s, c.level)
	if exp_fn != nil do unify(s, ret, exp_fn.a)
	bt := infer(c, v.body, exp_fn != nil ? exp_fn.a : 0)
	expect_type(c, bt, ret, last_expr_span(v.body), "the result of this function")
	c.eff = saved
	c.latent_now = saved_latent
	pop_scope(c, mark)
	clear(&v.captured)
	for l in row_labels(s, cap_row) do append(&v.captured, strings.clone(l))
	require_row(c, cap_row, e.span, "the effects this function captures")
	return fun(s, params, ret, latent_row)
}

// ---------------------------------------------------------------- operators

@(private)
infer_binary :: proc(c: ^Checker, e: ^syntax.Expr, v: ^syntax.Binary_E) -> Type_Id {
	s := &c.s
	if v.op == .Plus {
		if t, ok := concat_to_interp(c, e, v); ok do return t
	}
	if t, ok := index_of_test(c, e, v); ok do return t
	lt := infer(c, v.lhs)
	rt := infer(c, v.rhs)
	#partial switch v.op {
	case .And, .Or:
		expect_type(c, lt, s.t_bool, v.lhs.span, "`and`/`or`")
		expect_type(c, rt, s.t_bool, v.rhs.span, "`and`/`or`")
		return s.t_bool
	case .Eq, .Neq:
		expect_type(c, rt, lt, v.rhs.span, "a comparison (both sides must have the same type)")
		return s.t_bool
	case .Lt, .Le, .Gt, .Ge:
		expect_type(c, rt, lt, v.rhs.span, "a comparison (both sides must have the same type)")
		append(&c.num_cs, Num_C{lt, e.span, .Ord, c.cur_file, nil, ""})
		return s.t_bool
	case .PlusPlus:
		expect_type(c, rt, lt, v.rhs.span, "`++` (both sides must have the same type)")
		append(&c.num_cs, Num_C{lt, e.span, .Concat, c.cur_file, nil, ""})
		return lt
	case .PlusWrap, .MinusWrap, .StarWrap:
		expect_type(c, lt, s.t_int, v.lhs.span, "wrapping arithmetic")
		expect_type(c, rt, s.t_int, v.rhs.span, "wrapping arithmetic")
		return s.t_int
	case .Amp, .Pipe, .Caret, .Shl, .Shr, .Ushr:
		what := v.op == .Amp || v.op == .Pipe || v.op == .Caret ? "a bitwise operator (it works on integers)" : "a shift (it works on integers)"
		expect_type(c, lt, s.t_int, v.lhs.span, what)
		expect_type(c, rt, s.t_int, v.rhs.span, what)
		return s.t_int
	}
	if !unify(s, lt, rt) {
		n: Namer
		d := err(c, "Z0301", e.span, "arithmetic on different types: `%s` and `%s`", type_string(s, lt, &n), type_string(s, rt, &n))
		ln := node(s, lt)
		rn := node(s, rt)
		if ln.kind == .Con && rn.kind == .Con && (ln.name == "String" || rn.name == "String") {
			diag.with_help(d, "build text with interpolation: \"{a}{b}\" or `++` between strings")
		} else {
			diag.with_help(d, "numbers never convert implicitly: use `n.toFloat()` or `x.toInt()`")
		}
		return s.t_error
	}
	append(&c.num_cs, Num_C{lt, e.span, .Num, c.cur_file, e, c.cur_decl})
	return lt
}

// ---------------------------------------------------------------- blocks

@(private)
infer_block :: proc(c: ^Checker, v: ^syntax.Block_E, expected: Type_Id, discarded := false) -> Type_Id {
	s := &c.s
	mark := push_scope(c)
	result := s.t_unit
	for st, i in v.stmts {
		last := i == len(v.stmts) - 1
		switch x in st {
		case ^syntax.Expr:
			dropped := !last || discarded || (expected != 0 && node(s, expected).kind == .Con && node(s, expected).name == "Unit")
			if dropped do mark_branches_discarding(c, x)
			t := infer(c, x, last ? expected : 0)
			if dropped && discarded_update(c, x, t) do t = s.t_unit // reported; read as the update
			if last do result = t
		case ^syntax.Let_S:
			if l := lookup_local(c, x.name); l != nil && !l.is_scheme && x.name != "_" {
				if l.is_param && false {
					// parameters are variables too; reassignment is allowed
				}
				x.kind = .Assign
				vt := infer(c, x.value, l.ty)
				expect_type(c, vt, l.ty, x.value.span, fmt.tprintf("the assignment to `%s` (a variable keeps its type)", x.name))
			} else {
				x.kind = .Declare
				vt: Type_Id
				if x.ann != nil {
					tvars := make(map[string]Type_Id, 4, context.temp_allocator)
					at := type_from_ann(c, x.ann, &tvars)
					vt = infer(c, x.value, at)
					expect_type(c, vt, at, x.value.span, fmt.tprintf("`%s` (annotated `%s`)", x.name, ann_text(c, x.ann)))
					vt = at
				} else {
					vt = infer(c, x.value)
				}
				if x.name != "_" do declare_local(c, x.name, vt, x.name_span)
			}
			if last do result = s.t_unit
		case ^syntax.Fn_Decl:
			infer_local_fn(c, x)
			if last do result = s.t_unit
		}
	}
	pop_scope(c, mark)
	return result
}

@(private)
infer_local_fn :: proc(c: ^Checker, f: ^syntax.Fn_Decl) {
	s := &c.s
	c.level += 1
	ps := make([]Type_Id, len(f.params))
	for _, j in ps do ps[j] = new_var(s, c.level)
	ret := new_var(s, c.level)
	// A local fn is a closure: its body's effects are captured from the enclosing scope.
	fty := fun(s, ps, ret, s.t_empty_row)
	self := declare_local(c, f.name, fty, f.name_span)
	self_idx := len(c.locals) - 1
	mark := push_scope(c)
	tvars := make(map[string]Type_Id, 4, context.temp_allocator)
	for &p, i in f.params {
		if p.ann != nil do expect_type(c, ps[i], type_from_ann(c, p.ann, &tvars), p.ann.span, fmt.tprintf("parameter `%s`", p.name))
		p.ty = ps[i]
		declare_local(c, p.name, ps[i], p.span, true)
	}
	if f.ret_ann != nil do expect_type(c, ret, type_from_ann(c, f.ret_ann, &tvars), f.ret_ann.span, "the declared return type")
	cap_row := new_var(s, c.level, true)
	saved_eff := c.eff
	c.eff = cap_row
	bt := infer(c, f.body, f.ret_ann != nil ? ret : 0)
	c.eff = saved_eff
	expect_type(c, bt, ret, last_expr_span(f.body), fmt.tprintf("the result of `%s`", f.name))
	clear(&f.captured)
	for l in row_labels(s, cap_row) do append(&f.captured, strings.clone(l))
	require_row(c, cap_row, f.name_span, fmt.tprintf("the effects `%s` captures", f.name))
	used_self := c.locals[self_idx].used
	pop_scope(c, mark)
	c.level -= 1
	generalize(s, fty, c.level)
	_ = self
	c.locals[self_idx].is_scheme = true
	c.locals[self_idx].used = used_self
	f.scheme = fty
}

// ---------------------------------------------------------------- match

@(private)
infer_match :: proc(c: ^Checker, e: ^syntax.Expr, v: ^syntax.Match_E, expected: Type_Id) -> Type_Id {
	s := &c.s
	st := infer(c, v.scrutinee)
	result := expected != 0 ? expected : new_var(s, c.level)
	// refinement: an arm may rebind the scrutinee's own name to what it matched,
	// `match m with Some(m) then …` (spec §2.3)
	refine := ""
	if id, isid := v.scrutinee.v.(syntax.Ident_E); isid && id.res == .Local do refine = id.name
	for arm in v.arms {
		mark := push_scope(c)
		c.refine = refine
		check_pattern(c, arm.pat, st)
		c.refine = ""
		if arm.guard != nil {
			gt := infer(c, arm.guard)
			expect_type(c, gt, s.t_bool, arm.guard.span, "a match guard (`Pattern if condition then …`)")
		}
		bt := infer(c, arm.body, result)
		expect_type(c, bt, result, last_expr_span(arm.body), "a match arm (all arms must have the same type)")
		pop_scope(c, mark)
	}
	// a scrutinee already reported as ill-typed has no constructor set to cover
	if node(s, st).kind != .Error do check_exhaustive(c, e, v, st)
	return result
}

check_pattern :: proc(c: ^Checker, p: ^syntax.Pattern, ty: Type_Id) {
	s := &c.s
	p.ty = ty
	switch v in p.v {
	case syntax.Wild_P:
	case syntax.Bind_P:
		if c.or_alt {
			// a later alternative binds the name the first one declared, at the same type
			if l := lookup_local(c, v.name); l != nil {
				expect_type(c, ty, l.ty, p.span, fmt.tprintf("`%s` in this alternative", v.name))
				return
			}
		}
		declare_local(c, v.name, ty, p.span)
	case syntax.Or_P:
		check_or_pattern(c, p, v, ty)
	case syntax.Int_P:
		expect_type(c, ty, s.t_int, p.span, "an integer pattern")
	case syntax.Str_P:
		expect_type(c, ty, s.t_string, p.span, "a string pattern")
	case syntax.Bool_P:
		expect_type(c, ty, s.t_bool, p.span, "a boolean pattern")
	case syntax.Unit_P:
		expect_type(c, ty, s.t_unit, p.span, "a `()` pattern")
	case syntax.Ctor_P:
		ci, ok := resolve_ctor_pattern(c, p, ty)
		if !ok {
			unknown_name(c, p.span, v.name)
			for a in v.args do check_pattern(c, a, s.t_error)
			return
		}
		t := instantiate(s, ci.scheme, c.level)
		if ci.arity == 0 {
			if len(v.args) > 0 do err(c, "Z0303", p.span, "constructor `%s` has no fields", v.name)
			expect_type(c, ty, t, p.span, fmt.tprintf("pattern `%s`", v.name))
			return
		}
		fn := node(s, t)
		expect_type(c, ty, fn.a, p.span, fmt.tprintf("pattern `%s`", v.name))
		if len(v.args) != ci.arity {
			d := err(c, "Z0303", p.span, "constructor `%s` has %d field(s), but the pattern has %d", v.name, ci.arity, len(v.args))
			diag.with_help(d, "use `_` for fields you don't need")
			for a in v.args do check_pattern(c, a, s.t_error)
			return
		}
		for a, i in v.args do check_pattern(c, a, fn.args[i])
	case syntax.Record_P:
		if v.tuple {
			// a tuple pattern names every field: a pair never matches a triple
			if tn := node(s, ty); tn.kind == .Record {
				n := 0
				r := tn.a
				for {
					rn := node(s, r)
					if rn.kind != .Row_Ext do break
					n += 1
					r = rn.b
				}
				if node(s, r).kind != .Var && n != len(v.fields) {
					d := err(c, "Z0301", p.span, "this pattern takes %d values apart, but the tuple holds %d", len(v.fields), n)
					diag.with_help(d, n > len(v.fields) ? "name every element, with `_` for the ones you don't need" : "remove the extra names")
					for f in v.fields do check_pattern(c, f.pat, s.t_error)
					return
				}
			}
			vars := make([]Type_Id, len(v.fields), context.temp_allocator)
			row := s.t_empty_row
			for i := len(v.fields) - 1; i >= 0; i -= 1 {
				vars[i] = new_var(s, c.level)
				row = row_ext(s, v.fields[i].name, vars[i], row)
			}
			expect_type(c, ty, record(s, row), p.span, fmt.tprintf("a tuple pattern of %d", len(v.fields)))
			for f, i in v.fields do check_pattern(c, f.pat, vars[i])
			return
		}
		for f in v.fields {
			ft := field_type(c, ty, f.name, p.span)
			check_pattern(c, f.pat, ft)
		}
	case syntax.List_P:
		elem := new_var(s, c.level)
		expect_type(c, ty, list_of(s, elem), p.span, "a list pattern")
		for x in v.elems do check_pattern(c, x, elem)
		if v.rest != nil do check_pattern(c, v.rest, list_of(s, elem))
	}
}

// `A | B`: every alternative matches the same type and binds the same names (at the same
// types), so the arm's body sees one set of variables whichever alternative matched.
@(private)
check_or_pattern :: proc(c: ^Checker, p: ^syntax.Pattern, v: syntax.Or_P, ty: Type_Id) {
	first := make([dynamic]string, context.temp_allocator)
	pattern_names(v.alts[0], &first)
	saved := c.or_alt
	defer c.or_alt = saved
	c.or_alt = saved
	check_pattern(c, v.alts[0], ty)
	for alt in v.alts[1:] {
		names := make([dynamic]string, context.temp_allocator)
		pattern_names(alt, &names)
		missing, extra: [dynamic]string
		missing.allocator, extra.allocator = context.temp_allocator, context.temp_allocator
		for n in first do if !slice.contains(names[:], n) do append(&missing, n)
		for n in names do if !slice.contains(first[:], n) do append(&extra, n)
		if len(missing) > 0 || len(extra) > 0 {
			which := len(missing) > 0 ? missing[0] : extra[0]
			d := err(c, "Z0311", alt.span, "every alternative of an or-pattern must bind the same names: `%s` is bound in %s", which, len(missing) > 0 ? "the first alternative but not this one" : "this alternative but not the first")
			diag.with_help(d, "bind it in every alternative, or replace it with `_` where it isn't needed")
		}
		c.or_alt = true
		check_pattern(c, alt, ty)
		c.or_alt = saved
	}
}

// The names a pattern binds, in order.
@(private)
pattern_names :: proc(p: ^syntax.Pattern, out: ^[dynamic]string) {
	if p == nil do return
	#partial switch v in p.v {
	case syntax.Bind_P:   append(out, v.name)
	case syntax.Ctor_P:   for a in v.args do pattern_names(a, out)
	case syntax.Record_P: for f in v.fields do pattern_names(f.pat, out)
	case syntax.List_P:
		for x in v.elems do pattern_names(x, out)
		pattern_names(v.rest, out)
	case syntax.Or_P:     pattern_names(v.alts[0], out)
	}
}

// ---------------------------------------------------------------- handlers

Instance :: struct {
	effect:   string,
	eargs:    Type_Id, // $args payload
	needs:    Type_Id, // row (named handlers)
	r_in:     Type_Id,
	r_out:    Type_Id,
	is_named: bool,
	has_value: bool,
	handler:  string,
}

@(private)
op_signature :: proc(c: ^Checker, effect: string, op: ^Op_Info, eargs: Type_Id) -> (params: []Type_Id, ret: Type_Id) {
	s := &c.s
	ei := c.effects[effect]
	m: Inst_Map
	an := node(s, eargs)
	for p, i in ei.param_vars do inst_set(&m, p, an.args[i])
	params = make([]Type_Id, len(op.params))
	for p, i in op.params do params[i] = inst_rec(s, p, c.level, &m)
	ret = inst_rec(s, op.ret, c.level, &m)
	return
}

// Checks one clause. `answer` is the type of the whole handle expression.
@(private)
check_clause :: proc(c: ^Checker, cl: ^syntax.Clause, effect: string, eargs: Type_Id, answer: Type_Id, clause_eff: Type_Id, param_override: Type_Id = 0) {
	s := &c.s
	ei := c.effects[effect]
	op, ok := ei.ops[cl.op]
	if !ok {
		unknown_op(c, cl.span, effect, cl.op)
		return
	}
	params, ret := op_signature(c, effect, &op, eargs)
	if param_override != 0 && len(params) > 0 do params[0] = param_override
	mark := push_scope(c)
	if len(cl.params) != len(params) {
		err(c, "Z0303", cl.span, "`%s.%s` takes %d parameter(s), but the clause has %d", effect, cl.op, len(params), len(cl.params))
	}
	for &p, i in cl.params {
		pt := i < len(params) ? params[i] : s.t_error
		if p.ann != nil && param_override == 0 {
			tvars := make(map[string]Type_Id, 2, context.temp_allocator)
			expect_type(c, pt, type_from_ann(c, p.ann, &tvars), p.ann.span, "a clause parameter")
		}
		p.ty = pt
		pat: ^syntax.Pattern = i < len(cl.pats) ? cl.pats[i] : nil
		if pat == nil {
			declare_local(c, p.name, pt, p.span, true)
		} else if _, isb := pat.v.(syntax.Bind_P); isb {
			declare_local(c, p.name, pt, p.span, true)
		} else {
			check_pattern(c, pat, pt)
		}
	}
	result_ty := ret
	if cl.resume != "" {
		rparams := make([]Type_Id, 1)
		rparams[0] = op.never ? new_var(s, c.level) : ret
		k := declare_local(c, cl.resume, fun(s, rparams, answer, s.t_empty_row), cl.span, true)
		if k != nil do k.is_resume = true
		result_ty = answer
	} else if op.never {
		cl.abortive = true
		result_ty = answer
	}
	saved := c.eff
	c.eff = clause_eff
	saved_clause := c.plain_clause
	c.plain_clause = cl.resume == "" && !op.never ? dotkey(effect, cl.op) : ""
	bt := infer(c, cl.body, result_ty)
	c.plain_clause = saved_clause
	what := cl.resume != "" || op.never ? "this clause (its value becomes the result of `handle`)" : fmt.tprintf("this clause (its value is returned to the caller of `%s.%s`)", effect, cl.op)
	expect_type(c, bt, result_ty, last_expr_span(cl.body), what)
	c.eff = saved
	pop_scope(c, mark)
}

@(private)
fresh_eargs :: proc(c: ^Checker, effect: string) -> Type_Id {
	if effect == UNION_EFFECT do return con(&c.s, "$args", new_var(&c.s, c.level, true))
	ei := c.effects[effect]
	args := make([]Type_Id, len(ei.param_vars))
	for i in 0 ..< len(args) do args[i] = new_var(&c.s, c.level, c.s.nodes[ei.param_vars[i]].is_row)
	return con_slice(&c.s, "$args", args)
}

@(private)
missing_ops_fix :: proc(c: ^Checker, d: ^diag.Diagnostic, effect: string, have: map[string]bool, insert_at: u32, qualified: bool) {
	ei := c.effects[effect]
	b := strings.builder_make()
	missing := make([dynamic]string, context.temp_allocator)
	for name in ei.op_order {
		if have[name] do continue
		append(&missing, name)
		op := ei.ops[name]
		params := make([dynamic]string, context.temp_allocator)
		for p in ei.decl.ops {
			if p.name == name {
				for pp in p.params do append(&params, pp.name)
			}
		}
		_ = op
		q := qualified ? fmt.tprintf("%s.", effect) : ""
		fmt.sbprintf(&b, "    fn %s%s(%s)\n        ?\n    end\n", q, name, strings.join(params[:], ", ", context.temp_allocator))
	}
	if len(missing) == 0 do return
	diag.with_note(d, "missing: %s", strings.join(missing[:], ", ", context.temp_allocator))
	diag.with_fix(d, "add stubs for the missing operations (each `?` is a typed hole)", Span{insert_at, insert_at}, strings.to_string(b), .Review)
}

@(private)
infer_handler_decl :: proc(c: ^Checker, h: ^Handler_Info) {
	s := &c.s
	hd := h.decl
	n, ok := hd.effect.v.(syntax.Named_T)
	ei, found := c.effects[n.name]
	if !ok || !found {
		d := err(c, "Z0203", hd.effect.span, "`%s` is not an effect", ok ? n.name : "?")
		_ = d
		h.scheme = con(s, "$handler", s.t_error, s.t_error, s.t_error, s.t_error, s.t_error, s.t_error)
		return
	}
	tvars := make(map[string]Type_Id, 4, context.temp_allocator)
	args := make([]Type_Id, len(ei.param_vars))
	for i in 0 ..< len(args) {
		if i < len(n.args) do args[i] = type_from_ann(c, n.args[i], &tvars)
		else do args[i] = new_var(s, c.level)
	}
	eargs := con_slice(s, "$args", args)
	if n.name == UNION_EFFECT do eargs = fresh_eargs(c, UNION_EFFECT)
	r_in := new_var(s, c.level)
	r_out := r_in
	needs := new_var(s, c.level, true)
	mark := push_scope(c)
	pts := make([]Type_Id, len(hd.params))
	for &p, i in hd.params {
		pts[i] = new_var(s, c.level)
		if p.ann != nil do expect_type(c, pts[i], type_from_ann(c, p.ann, &tvars), p.ann.span, "a handler parameter")
		p.ty = pts[i]
		declare_local(c, p.name, pts[i], p.span, true)
	}
	// initialization (spec §4.3): runs where the handler is installed, so its effects are the
	// installation's; its locals are in scope for every clause
	init_row := s.t_empty_row
	if hd.init_expr != nil {
		init_row = new_var(s, c.level, true)
		saved := c.eff
		c.eff = init_row
		it := infer(c, hd.init_expr)
		c.eff = saved
		if rn := node(s, it); rn.kind == .Record {
			for name in hd.init_names {
				ft, _ := row_find(s, rn.a, name)
				if l := declare_local(c, name, ft, hd.init_expr.span); l != nil do l.used = true
			}
		}
	}
	have := make(map[string]bool, 8, context.temp_allocator)
	named_fail := make([dynamic]^syntax.Clause, context.temp_allocator)
	for cl in hd.clauses {
		if cl.op == "value" && cl.effect == n.name {
			if _, isop := ei.ops["value"]; !isop {
				h.has_value = true
				r_out = new_var(s, c.level)
				break
			}
		}
	}
	for cl in hd.clauses {
		if h.has_value && cl.op == "value" {
			mark2 := push_scope(c)
			if len(cl.params) != 1 do err(c, "Z0303", cl.span, "the `value` clause takes exactly one parameter")
			for &p in cl.params {
				p.ty = r_in
				declare_local(c, p.name, r_in, p.span, true)
			}
			saved := c.eff
			c.eff = needs
			bt := infer(c, cl.body, r_out)
			expect_type(c, bt, r_out, last_expr_span(cl.body), "the `value` clause")
			c.eff = saved
			pop_scope(c, mark2)
			continue
		}
		have[cl.op] = true
		if n.name == UNION_EFFECT {
			append(&named_fail, cl)
			continue
		}
		check_clause(c, cl, n.name, eargs, r_out, needs)
	}
	if len(named_fail) > 0 {
		cov := check_fail_clauses(c, named_fail[:], eargs, nil, r_out, needs, true)
		h.fail_all = cov.all
		h.fail_types = cov.types
		h.fail_heads = cov.heads
		h.fail_ctors = cov.ctors
	}
	pop_scope(c, mark)
	if len(have) < len(ei.op_order) {
		d := err(c, "Z0405", hd.effect.span, "handler `%s` does not implement every operation of `%s`", hd.name, n.name)
		missing_ops_fix(c, d, n.name, have, hd.span.hi - 3, false)
	}
	h.scheme = con(s, "$handler", eargs, r_in, r_out, needs, con_slice(s, "$params", pts), init_row)
	hd.scheme = h.scheme
}

@(private)
infer_handle :: proc(c: ^Checker, e: ^syntax.Expr, v: ^syntax.Handle_E) -> Type_Id {
	s := &c.s
	outer := c.eff
	insts: [dynamic]Instance
	inst_index := make(map[string]int, 8, context.temp_allocator)
	value_clause: ^syntax.Clause

	// named handlers
	for &item in v.items {
		ref, ok := item.(syntax.Handler_Ref)
		if !ok do continue
		h, found := c.handlers[ref.name]
		if !found {
			cands := make([dynamic]string, context.temp_allocator)
			for k in c.handlers do append(&cands, k)
			d := err(c, "Z0203", ref.span, "unknown handler `%s`", ref.name)
			if _, isfx := c.effects[ref.name]; isfx {
				diag.with_help(d, "`%s` is an effect; list a handler that implements it, or write clauses `fn %s.op(...) ... end`", ref.name, ref.name)
			} else if sug := diag.suggest(ref.name, cands[:]); sug != "" {
				diag.with_fix(d, fmt.tprintf("did you mean `%s`?", sug), ref.span, sug, .Review)
			}
			continue
		}
		hd := h.decl
		hn, is_named := hd.effect.v.(syntax.Named_T)
		if !is_named do continue // the parser reported it
		sch := instantiate(s, h.scheme, c.level)
		sn := node(s, sch)
		if len(sn.args) < 5 do continue
		pn := node(s, sn.args[4])
		if len(pn.args) != len(ref.args) {
			err(c, "Z0303", ref.span, "handler `%s` takes %d argument(s), but %d were given", ref.name, len(pn.args), len(ref.args))
		} else {
			for a, i in ref.args {
				at := infer(c, a, pn.args[i])
				expect_type(c, at, pn.args[i], a.span, fmt.tprintf("argument %d of handler `%s`", i + 1, ref.name))
			}
		}
		// the handler's initialization runs here, with the capabilities of this site
		if len(sn.args) >= 6 do require_row(c, sn.args[5], ref.span, fmt.tprintf("the initialization of `%s`", ref.name))
		if _, dupe := inst_index[hn.name]; dupe {
			err(c, "Z0406", ref.span, "two handlers for `%s` in one `handle`; nest them in separate `handle` expressions to choose the order explicitly", hn.name)
			continue
		}
		inst_index[hn.name] = len(insts)
		append(&insts, Instance{effect = hn.name, eargs = sn.args[0], r_in = sn.args[1], r_out = sn.args[2], needs = sn.args[3], is_named = true, has_value = h.has_value, handler = ref.name})
	}
	// handler values (§4.4): service instances created earlier, whose needs they captured
	for &item in v.items {
		hv, ok := &item.(syntax.Handler_Val)
		if !ok do continue
		t := infer(c, hv.value)
		tn := node(s, t)
		if tn.kind == .Error do continue
		if tn.kind != .Con || tn.name != "Handler" || len(tn.args) != 2 {
			n: Namer
			d := err(c, "Z0433", hv.span, "this is not a handler value (it has type `%s`)", type_string(s, t, &n))
			diag.with_help(d, "a handler value comes from a service handler (`%s = LiveUsers`, `%s = Postgres(url)`); a handler is listed by its capitalized name: `with LiveUsers`", hv.name, hv.name)
			continue
		}
		effect := node(s, tn.args[0]).name
		hv.effect = effect
		if _, dupe := inst_index[effect]; dupe {
			err(c, "Z0406", hv.span, "two handlers for `%s` in one `handle`; nest them in separate `handle` expressions to choose the order explicitly", effect)
			continue
		}
		ei := c.effects[effect]
		eargs := fresh_eargs(c, effect)
		if rn := node(s, tn.args[1]); rn.kind == .Record {
			for op_name in ei.op_order {
				op := ei.ops[op_name]
				params, ret := op_signature(c, effect, &op, eargs)
				if ft, has := row_find(s, rn.a, op_name); has do unify(s, ft, fun(s, params, ret, new_var(s, c.level, true)))
			}
		}
		r := new_var(s, c.level)
		inst_index[effect] = len(insts)
		append(&insts, Instance{effect = effect, eargs = eargs, r_in = r, r_out = r, needs = s.t_empty_row, is_named = true, handler = hv.name})
	}
	// inline clauses, grouped by effect
	for &item in v.items {
		cl, ok := item.(^syntax.Clause)
		if !ok do continue
		if cl.effect == "" && cl.op == "value" {
			if value_clause != nil do err(c, "Z0206", cl.span, "only one `value` clause is allowed")
			value_clause = cl
			continue
		}
		if cl.effect == "" {
			d := err(c, "Z0403", cl.span, "inline clauses name their effect: `fn Effect.%s(...)`", cl.op)
			_ = d
			continue
		}
		if _, found := c.effects[cl.effect]; !found {
			cands := make([dynamic]string, context.temp_allocator)
			for k in c.effects do append(&cands, k)
			if cl.effect in c.ambiguous_names do continue // reported as ambiguous (Z0212) already
			d := err(c, "Z0203", cl.span, "unknown effect `%s`", cl.effect)
			if sug := diag.suggest(cl.effect, cands[:]); sug != "" do diag.with_help(d, "did you mean `%s`?", sug)
			continue
		}
		if idx, found := inst_index[cl.effect]; found {
			if insts[idx].is_named {
				err(c, "Z0406", cl.span, "`%s` is already handled by a named handler in this `handle`", cl.effect)
			}
			continue
		}
		inst_index[cl.effect] = len(insts)
		append(&insts, Instance{effect = cl.effect, eargs = fresh_eargs(c, cl.effect)})
	}

	// body: handled effects at the head of its row, everything else flows out
	// the body is inferred against an open row, so afterwards that row holds exactly the
	// effects it uses: those this list provides are wired to its instances (and so are
	// used); the rest pass outward
	body_eff := new_var(s, c.level, true)
	c.eff = body_eff
	bt := infer(c, v.body)
	c.eff = outer
	used := make([]bool, len(insts), context.temp_allocator)
	{
		r := resolve(s, body_eff)
		for s.nodes[r].kind == .Row_Ext {
			nd := s.nodes[r]
			if j, provided := inst_index[nd.name]; provided && !used[j] {
				used[j] = true
				if !unify(s, nd.a, insts[j].eargs) {
					n: Namer
					err(c, "Z0301", e.span, "the handled code uses `%s` with different type arguments than this handler provides", nd.name)
					_ = n
				}
			} else if !unify(s, outer, row_ext(s, nd.name, nd.a, new_var(s, c.level, true))) {
				n: Namer
				d := err(c, "Z0404", e.span, "the handled code needs `%s`, which is not available here (effects in scope: `%s`)", nd.name, type_string(s, outer, &n))
				diag.with_help(d, "a function annotated with `! {...}` may only perform the listed effects")
			}
			r = resolve(s, nd.b)
		}
		if s.nodes[r].kind == .Var do unify(s, r, outer)
	}

	answer := bt
	named_value := -1
	for inst, i in insts do if inst.has_value do named_value = i
	if value_clause != nil {
		answer = new_var(s, c.level)
		mark := push_scope(c)
		if len(value_clause.params) != 1 do err(c, "Z0303", value_clause.span, "the `value` clause takes exactly one parameter")
		for &p in value_clause.params {
			p.ty = bt
			declare_local(c, p.name, bt, p.span, true)
		}
		vt := infer(c, value_clause.body, answer)
		expect_type(c, vt, answer, last_expr_span(value_clause.body), "the `value` clause")
		pop_scope(c, mark)
	} else if named_value >= 0 {
		expect_type(c, bt, insts[named_value].r_in, v.body.span, "the handled expression")
		answer = insts[named_value].r_out
	}
	for inst in insts {
		if inst.is_named {
			if !inst.has_value {
				expect_type(c, inst.r_in, answer, e.span, fmt.tprintf("the answer type of the `%s` handler", inst.effect))
			}
			// wire requirements: satisfied by siblings in this list, otherwise by the context
			r := resolve(s, inst.needs)
			for s.nodes[r].kind == .Row_Ext {
				nd := s.nodes[r]
				if j, sib := inst_index[nd.name]; sib && insts[j].effect != inst.effect {
					unify(s, nd.a, insts[j].eargs)
				} else {
					if !unify(s, outer, row_ext(s, nd.name, nd.a, new_var(s, c.level, true))) {
						n: Namer
						err(c, "Z0404", e.span, "the `%s` handler needs `%s`, which is not available here", inst.effect, nd.name)
						_ = n
					}
				}
				r = resolve(s, nd.b)
			}
		}
	}
	// §4.6: a handler the code never uses (and no sibling needs) is a mistake; handlers that
	// need each other would recurse forever
	{
		needed_by := make([dynamic][dynamic]int, len(insts), context.temp_allocator) // i → siblings i needs
		for inst, i in insts {
			if !inst.is_named do continue
			r := resolve(s, inst.needs)
			for s.nodes[r].kind == .Row_Ext {
				if j, sib := inst_index[s.nodes[r].name]; sib && j != i {
					append(&needed_by[i], j)
					used[j] = true
				}
				r = resolve(s, s.nodes[r].b)
			}
		}
		state := make([]u8, len(insts), context.temp_allocator) // 0 new, 1 on the path, 2 done
		path := make([dynamic]int, context.temp_allocator)
		reported := false
		visit :: proc(c: ^Checker, i: int, needed_by: [dynamic][dynamic]int, state: []u8, path: ^[dynamic]int, insts: [dynamic]Instance, span: Span, reported: ^bool) {
			state[i] = 1
			append(path, i)
			for j in needed_by[i] {
				if state[j] == 1 && !reported^ {
					reported^ = true
					names := make([dynamic]string, context.temp_allocator)
					start := 0
					for x, k in path do if x == j do start = k
					for x in path[start:] do append(&names, insts[x].handler != "" ? insts[x].handler : insts[x].effect)
					append(&names, insts[j].handler != "" ? insts[j].handler : insts[j].effect)
					d := err(c, "Z0445", span, "these handlers need each other, so their operations would call each other forever: %s", strings.join(names[:], " → ", context.temp_allocator))
					diag.with_help(d, "break the cycle: one of them must get what it needs from outside this `handle` (nest the handles)")
				} else if state[j] == 0 {
					visit(c, j, needed_by, state, path, insts, span, reported)
				}
			}
			pop(path)
			state[i] = 2
		}
		for i in 0 ..< len(insts) do if state[i] == 0 do visit(c, i, needed_by, state, &path, insts, e.span, &reported)
		for inst, i in insts {
			if used[i] do continue
			who := inst.handler != "" ? fmt.tprintf("the `%s` handler is", inst.handler) : fmt.tprintf("the `%s` clauses are", inst.effect)
			d := diag.warning(c.sink, "Z0444", e.span, "%s never used: the handled code doesn't perform `%s`", who, inst.effect)
			diag.with_help(d, "remove it from the `with` list")
			if inst.effect == UNION_EFFECT do latent_param_fix(c, d, v.body)
		}
	}
	// inline clauses: run in the handle's context (deep handlers), may use sibling handlers
	have := make(map[string]map[string]bool, 4, context.temp_allocator)
	by_op := make(map[string][dynamic]^syntax.Clause, 8, context.temp_allocator)
	fail_clauses := make([dynamic]^syntax.Clause, context.temp_allocator)
	for &item in v.items {
		cl, ok := item.(^syntax.Clause)
		if !ok || cl == value_clause || cl.effect == "" do continue
		idx, found := inst_index[cl.effect]
		if !found || insts[idx].is_named do continue
		hs := have[cl.effect]
		if hs == nil do hs = make(map[string]bool, 4, context.temp_allocator)
		hs[cl.op] = true
		have[cl.effect] = hs
		if cl.effect == UNION_EFFECT {
			append(&fail_clauses, cl)
			continue
		}
		check_clause(c, cl, cl.effect, insts[idx].eargs, answer, outer)
		key := dotkey(cl.effect, cl.op)
		list := by_op[key]
		append(&list, cl)
		by_op[key] = list
	}
	// refutable clauses forward unmatched operations: the outer context must provide them
	for key, cls in by_op {
		if clauses_exhaustive(c, cls[:]) do continue
		eff := cls[0].effect
		idx := inst_index[eff]
		if !unify(s, outer, row_ext(s, eff, insts[idx].eargs, new_var(s, c.level, true))) {
			d := err(c, "Z0404", cls[0].span, "these `%s` clauses do not match every case, and no outer handler for `%s` exists to forward the rest to", key, eff)
			diag.with_help(d, "add a catch-all clause such as `fn %s(x) ... end`", key)
		}
	}
	for &inst in insts {
		if inst.effect != UNION_EFFECT do continue
		members := union_members(c, union_of(c, inst.eargs))
		cov: Fail_Coverage
		if inst.is_named {
			h := c.handlers[inst.handler]
			cov = Fail_Coverage{heads = h.fail_heads, types = h.fail_types, all = h.fail_all, ctors = h.fail_ctors}
			for m in members {
				if t, ok := cov.types[m.head]; ok do expect_type(c, m.ty, t, e.span, fmt.tprintf("the error type handled by `%s`", inst.handler))
			}
		} else {
			cov = check_fail_clauses(c, fail_clauses[:], inst.eargs, members[:], answer, outer, false, v.body)
		}
		forward_fail(c, members[:], cov, outer, e.span)
	}
	for inst in insts {
		if inst.is_named do continue
		hs := have[inst.effect]
		ei := c.effects[inst.effect]
		if len(hs) < len(ei.op_order) {
			d := err(c, "Z0405", e.span, "this `handle` does not implement every operation of `%s`", inst.effect)
			missing_ops_fix(c, d, inst.effect, hs, e.span.hi - 3, true)
		}
	}
	return answer
}

// `Regex.new("...")` (spec §20.3): the pattern must be a literal, and it is compiled now, so a
// bad pattern is a compile-time error rather than a failure at run time.
@(private)
check_regex_literal :: proc(c: ^Checker, arg: ^syntax.Expr) {
	lit, ok := arg.v.(syntax.Str_E)
	if !ok {
		d := err(c, "Z0217", arg.span, "`Regex.new` takes a string literal, so the pattern can be checked at compile time")
		diag.with_help(d, "for a pattern computed at run time, use `Regex.parse(pattern)`, which raises `Fail<RegexError>`")
		return
	}
	if _, msg, at := native.regex_get(lit.value); msg != "" {
		d := err(c, "Z0216", arg.span, "invalid regular expression: %s (at character %d of the pattern)", msg, at)
		diag.with_help(d, "Zlang uses RE2 syntax, which matches in linear time: no backreferences or lookaround")
	}
}

// The declared record type `expected` names, when `v` leaves out some of its fields and every
// one left out has a default (or is an `Option`, which defaults to `None`); else "".
record_with_defaults :: proc(c: ^Checker, v: ^syntax.Record_E, expected: Type_Id) -> string {
	if expected == 0 || v.spread != nil do return ""
	s := &c.s
	en := node(s, expected)
	if en.kind != .Record do return ""
	name := ""
	for al in s.aliases do if types_equal(s, expected, al.ty) do name = al.name
	if name == "" do return ""
	ti, ok := c.types[name]
	if !ok || ti.decl == nil || !ti.is_record || len(ti.decl.params) > 0 do return ""
	given := make(map[string]bool, len(v.fields), context.temp_allocator)
	for f in v.fields do given[f.name] = true
	missing := false
	for f in ti.decl.fields {
		if given[f.name] do continue
		if f.default == nil {
			n, isn := f.ty.v.(syntax.Named_T)
			if !isn || n.name != "Option" do return "" // a required field is missing: the ordinary error says which
		}
		missing = true
	}
	return missing ? name : ""
}

// `embed("logo.png")` (spec §20.6): the file's bytes, read at compile time relative to the
// source file, become the argument, so an image or executable carries its assets. The path
// must be a literal (Z0238); a file that can't be read is Z0239.
embed_asset :: proc(c: ^Checker, arg: ^syntax.Expr) {
	lit, ok := arg.v.(syntax.Str_E)
	if !ok {
		d := err(c, "Z0238", arg.span, "`embed` takes a string literal: the file is read when the program is compiled")
		diag.with_help(d, "to read a file while the program runs, use `Fs.readBytes(path)`")
		return
	}
	if arg in c.embedded do return // already read (a component is inferred again after rewrites)
	src := c.sink.sources[c.cur_file]
	path := lit.value
	if !filepath.is_abs(path) do path, _ = filepath.join({filepath.dir(src.path), path})
	data, rerr := os.read_entire_file(path, context.allocator)
	if rerr != nil {
		err(c, "Z0239", arg.span, "`embed` cannot read `%s` (looked for %s)", lit.value, path)
		return
	}
	arg.v = syntax.Str_E{value = string(data)}
	c.embedded[arg] = true
}

// Method names other languages use for what Zlang calls otherwise (`xs.length`, `.forEach`).
foreign_method :: proc(c: ^Checker, owner, name: string) -> (string, bool) {
	// candidates in order of preference; the first `owner` has is the fix
	cands: []string
	switch name {
	case "length", "size", "count", "Count", "Length": cands = {"len"}
	case "forEach", "for_each", "foreach":              cands = {"each"}
	case "append", "add", "pushBack", "push_back":      cands = {"push", "insert"}
	case "toUpperCase", "toUpper", "uppercase":         cands = {"upper"}
	case "toLowerCase", "toLower", "lowercase":         cands = {"lower"}
	case "startswith", "hasPrefix":                     cands = {"startsWith"}
	case "endswith", "hasSuffix":                       cands = {"endsWith"}
	case "includes", "has", "contains_key", "containsKey", "hasKey", "contains", "has_key":
		cands = {"contains", "has"}
	case "substring", "substr":                         cands = {"slice"}
	case "strip":                                       cands = {"trim"}
	case "padLeft", "PadLeft", "rjust":                 cands = {"padStart"}
	case "splitlines", "lines":                         cands = {"lines"}
	case "toCharArray", "split('')":                    cands = {"chars"}
	case "millis", "asMillis", "as_millis", "Milliseconds", "toMillis", "inMilliseconds", "inWholeMilliseconds", "totalMilliseconds": cands = {"toMs"}
	case "as_secs", "as_secs_f64", "Seconds", "inSeconds", "total_seconds", "totalSeconds": cands = {"toSeconds"}
	case "as_nanos", "Nanoseconds", "inNanoseconds", "toNanos": cands = {"toNs"}
	case "padRight", "PadRight", "ljust":               cands = {"padEnd"}
	case "reduce", "foldLeft", "inject":                cands = {"fold"}
	case "some":                                        cands = {"any"}
	case "every":                                       cands = {"all"}
	case "toFixed":                                     cands = {"format"}
	case "head":                                        cands = {"first"}
	case "filter_map", "mapNotNull", "compactMap":      cands = {"filterMap"}
	case "flat_map", "flatten":                         cands = {"flatMap"}
	case "is_empty", "empty":                           cands = {"isEmpty"}
	case "reversed":                                    cands = {"reverse"}
	case "sorted":                                      cands = {"sort"}
	case "toList", "items", "toArray", "pairs", "iter", "entrySet", "asList", "to_list", "toVec":
		cands = {"entries", "toList"}
	case "put", "insert", "setItem":                    cands = {"set", "insert"}
	case "delete", "erase", "del", "discard":           cands = {"remove"}
	case "keySet", "allKeys":                           cands = {"keys"}
	case "extend", "addAll", "pushAll", "appendAll", "concatenate": cands = {"concat"}
	case "allValues":                                   cands = {"values"}
	case "getOrDefault", "getOr", "get_or":             cands = {"getOr", "get"}
	case "match", "exec", "search", "firstMatch", "matchEntire", "find_first":
		cands = {"find"}
	case "test", "isMatch", "fullmatch", "matchesIn", "is_match":
		cands = {"matches"}
	case "matchAll", "finditer", "findall", "allMatches", "scan", "find_iter":
		cands = {"findAll"}
	}
	for x in cands do if x != name && dotkey(owner, x) in c.globals do return x, true
	return "", false
}

// Reports another language's method name with Zlang's and renames the call, with the
// arguments in Zlang's order: JavaScript's `xs.reduce(f, init)` is `xs.fold(init, f)`.
@(private)
foreign_rename :: proc(c: ^Checker, e: ^syntax.Expr, v: ^syntax.Call_E, f: ^syntax.Field_E, zl: string, ot: Type_Id) {
	n: Namer
	d := rerr(c, "Z0208", f.name_span, "no method `%s` on type `%s`: Zlang's is `.%s`", f.name, type_string(&c.s, ot, &n), zl)
	swapped := false
	if zl == "fold" && len(v.args) == 2 {
		if _, isl := v.args[0].v.(syntax.Lambda_E); isl {
			if _, isl2 := v.args[1].v.(syntax.Lambda_E); !isl2 do swapped = true
		}
	}
	if zl == "format" && f.name == "toFixed" && len(v.args) == 1 {
		// `x.toFixed(2)` (JavaScript): two decimals is the spec `.2`
		if lit, isl := v.args[0].v.(syntax.Int_E); isl {
			repl := fmt.tprintf("format(\".%d\")", lit.value)
			diag.with_fix(d, fmt.tprintf("write `.%s`", repl), Span{f.name_span.lo, e.span.hi}, repl, .Machine)
			v.args[0] = syntax.new_expr(v.args[0].span, syntax.Str_E{value = fmt.aprintf(".%d", lit.value)})
			f.name = zl
			return
		}
	}
	if swapped {
		// the step function comes second in Zlang: `fold(init, step)`
		repl := fmt.tprintf("%s(%s, %s)", zl, expr_text(c, v.args[1]), expr_text(c, v.args[0]))
		diag.with_fix(d, fmt.tprintf("write `.%s`", repl), Span{f.name_span.lo, e.span.hi}, repl, .Machine)
		v.args[0], v.args[1] = v.args[1], v.args[0]
	} else {
		diag.with_fix(d, fmt.tprintf("did you mean `.%s`?", zl), f.name_span, zl, .Machine)
	}
	f.name = zl
}

// `s.indexOf(x) >= 0`, `!= -1`, `> -1` and `== -1`, `< 0` (Java, JavaScript): a containment test,
// `s.contains(x)` or `not s.contains(x)` (Zlang's `indexOf` is an `Option`).
@(private)
index_of_test :: proc(c: ^Checker, e: ^syntax.Expr, v: ^syntax.Binary_E) -> (Type_Id, bool) {
	call, isc := v.lhs.v.(syntax.Call_E)
	if !isc || len(call.args) != 1 do return 0, false
	f, isf := call.callee.v.(syntax.Field_E)
	if !isf || (f.name != "indexOf" && f.name != "find" && f.name != "IndexOf") do return 0, false
	n: i64
	#partial switch r in v.rhs.v {
	case syntax.Int_E: n = r.value
	case syntax.Unary_E:
		lit, isl := r.operand.v.(syntax.Int_E)
		if r.op != .Minus || !isl do return 0, false
		n = -lit.value
	case: return 0, false
	}
	present, absent := false, false
	#partial switch v.op {
	case .Ge:  present = n == 0
	case .Gt:  present = n == -1
	case .Neq: present = n == -1
	case .Eq:  absent = n == -1
	case .Lt:  absent = n == 0
	}
	if !present && !absent do return 0, false
	repl := fmt.tprintf("%s%s.contains(%s)", absent ? "not " : "", expr_text(c, f.object), expr_text(c, call.args[0]))
	d := rerr(c, "Z0301", e.span, "`%s` is an `Option` in Zlang; a containment test is `%s`", f.name, repl)
	diag.with_fix(d, fmt.tprintf("write `%s`", repl), e.span, repl, .Machine)
	contains := syntax.Call_E{callee = syntax.new_expr(f.name_span, syntax.Field_E{object = f.object, name = "contains", name_span = f.name_span})}
	append(&contains.args, call.args[0])
	if absent {
		e.v = syntax.Unary_E{op = .Not, operand = syntax.new_expr(e.span, contains)}
	} else {
		e.v = contains
	}
	return infer(c, e), true
}

// `"total: " + n + " items"` (Java, JavaScript, C#, Python): text built with `+` is one
// interpolation, `"total: {n} items"`, whatever the parts' types. Operands before the first
// text are added as numbers first, as those languages do (`1 + 2 + "x"` is `"{1 + 2}x"`).
@(private)
concat_to_interp :: proc(c: ^Checker, e: ^syntax.Expr, v: ^syntax.Binary_E) -> (Type_Id, bool) {
	s := &c.s
	ops := make([dynamic]^syntax.Expr, context.temp_allocator)
	flatten :: proc(x: ^syntax.Expr, ops: ^[dynamic]^syntax.Expr) {
		if b, isb := x.v.(syntax.Binary_E); isb && b.op == .Plus {
			flatten(b.lhs, ops)
			append(ops, b.rhs)
			return
		}
		append(ops, x)
	}
	flatten(e, &ops)
	first := -1
	for x, i in ops {
		#partial switch _ in x.v {
		case syntax.Str_E, syntax.Interp_E:
			if first < 0 do first = i
		}
	}
	if first < 0 do return 0, false
	src := c.sink.sources[c.cur_file].text
	b := strings.builder_make(context.temp_allocator)
	parts := make([dynamic]^syntax.Expr)
	strings.write_byte(&b, '"')
	add_expr :: proc(b: ^strings.Builder, parts: ^[dynamic]^syntax.Expr, x: ^syntax.Expr, text: string) {
		fmt.sbprintf(b, "{{%s}}", text)
		append(parts, x)
	}
	start := 0
	if first >= 2 {
		// the numbers before the text are added first
		sum := ops[0]
		for k in 1 ..< first do sum = syntax.new_expr(diag.span_join(sum.span, ops[k].span), syntax.Binary_E{op = .Plus, lhs = sum, rhs = ops[k]})
		add_expr(&b, &parts, sum, src[ops[0].span.lo:ops[first - 1].span.hi])
		start = first
	}
	for x in ops[start:] {
		#partial switch xv in x.v {
		case syntax.Str_E, syntax.Interp_E:
			raw := src[x.span.lo:x.span.hi]
			if len(raw) >= 2 && raw[0] == '"' do strings.write_string(&b, raw[1:len(raw) - 1])
			else do return 0, false // a raw or synthesized string: leave it to `++`
			if lit, isl := xv.(syntax.Str_E); isl {
				append(&parts, syntax.new_expr(x.span, syntax.Str_E{value = lit.value}))
			} else if ip, isi := xv.(syntax.Interp_E); isi {
				for q in ip.parts do append(&parts, q)
			}
		case:
			// `"total: " + show(n)`: a hole shows its value already
			inner := x
			if call, isc := x.v.(syntax.Call_E); isc && len(call.args) == 1 {
				if id, isid := call.callee.v.(syntax.Ident_E); isid && (id.name == "show" || id.name == "str" || id.name == "String") do inner = call.args[0]
			}
			add_expr(&b, &parts, inner, expr_text(c, inner))
		}
	}
	strings.write_byte(&b, '"')
	repl := strings.to_string(b)
	d := rerr(c, "Z0305", e.span, "text is built with interpolation: `%s`", repl)
	// text first is concatenation in every language; a number first is too in Java and
	// JavaScript, but a mistake in Python: that one is for review
	// (variables already known to hold text before it count as text)
	text_first := first == 0
	if !text_first {
		text_first = true
		for x in ops[:first] {
			id, isid := x.v.(syntax.Ident_E)
			l := isid ? lookup_local(c, id.name) : nil
			if l == nil || !(node(s, l.ty).kind == .Con && node(s, l.ty).name == "String") do text_first = false
		}
	}
	diag.with_fix(d, "write the interpolation", e.span, repl, text_first ? .Machine : .Review)
	e.v = syntax.Interp_E{parts = parts}
	return infer(c, e), true
}

// `_0`, `_1`, …: a tuple's field names (written `t.0`).
@(private)
is_tuple_field :: proc(name: string) -> bool {
	if len(name) < 2 || name[0] != '_' do return false
	for c in name[1:] do if c < '0' || c > '9' do return false
	return true
}

// Other languages' names for Zlang's types and effects.
@(private)
foreign_type :: proc(name: string) -> (string, bool) {
	switch name {
	case "Promise", "Task", "Future", "CompletableFuture", "Deferred", "Asyncio", "Concurrent":
		return "Async", true
	case "Date", "DateTime", "LocalDateTime", "System", "Stopwatch", "Timer", "Datetime":
		return "Clock", true
	case "JSON", "JSONSerializer", "JsonConvert", "Serde":
		return "Json", true
	case "HashMap", "Dictionary", "Dict", "TreeMap", "Hashtable", "Object":
		return "Map", true
	case "HashSet", "TreeSet":
		return "Set", true
	case "ArrayList", "Array", "Vec", "Vector", "Arrays", "Collections":
		return "List", true
	case "Subprocess", "ProcessBuilder", "Os", "Exec", "Command", "ChildProcess":
		return "Process", true
	case "File", "Files", "FileSystem", "Filesystem", "Io":
		return "Fs", true
	case "Paths", "PathLib", "Pathlib":
		return "Path", true
	case "Console", "Stdout":
		return "Console", true
	case "Math":
		return "Float", true
	case "Regexp", "RegExp", "Re", "Pattern":
		return "Regex", true
	}
	return "", false
}

// `xs.push(x)` as a statement: values are immutable, so a method of a variable that returns a
// new value of the variable's own type (`push`, `set`, `upper`, `replace`) does nothing when
// its result is dropped. The intent is the update `xs = xs.push(x)` (Python's, JavaScript's
// and Java's methods mutate in place, Zlang's variables are updated by assignment).
@(private)
discarded_update :: proc(c: ^Checker, e: ^syntax.Expr, t: Type_Id) -> bool {
	call, isc := e.v.(syntax.Call_E)
	if !isc do return false
	f, isf := call.callee.v.(syntax.Field_E)
	if !isf do return false
	// the chain's root: `stats.sortBy(k).reverse()` updates `stats` as much as one call does
	root := f.object
	for {
		rc, isrc := root.v.(syntax.Call_E)
		if !isrc do break
		rf, isrf := rc.callee.v.(syntax.Field_E)
		if !isrf do break
		root = rf.object
	}
	id, isid := root.v.(syntax.Ident_E)
	if !isid || id.res != .Local do return false
	l := lookup_local(c, id.name)
	if l == nil do return false
	s := &c.s
	rn := node(s, t)
	if rn.kind == .Var || rn.kind == .Error do return false
	if rn.kind == .Con && (rn.name == "Unit" || rn.name == "Never") do return false
	n: Namer
	if type_string(s, t, &n) != type_string(s, l.ty, &n) do return false
	call_text := expr_text(c, e)
	d := err(c, "Z0312", e.span, "`%s` returns a new `%s` and this drops it, so `%s` is unchanged", f.name, type_string(s, t, &n), id.name)
	diag.with_help(d, "values are immutable; a variable changes by assignment: `%s = %s`", id.name, call_text)
	diag.with_fix(d, fmt.tprintf("assign it: `%s = %s`", id.name, call_text), Span{e.span.lo, e.span.lo}, fmt.tprintf("%s = ", id.name), .Machine)
	return true
}

// A statement whose value is dropped drops its branches' values too: an `if`'s branches
// (through `else if` chains) and a `match`'s arms are checked for dropped updates.
@(private)
mark_branches_discarding :: proc(c: ^Checker, e: ^syntax.Expr) {
	if e == nil do return
	#partial switch v in e.v {
	case syntax.If_E:
		c.discarding[v.then_b] = true
		if v.else_b != nil {
			if _, isif := v.else_b.v.(syntax.If_E); isif do mark_branches_discarding(c, v.else_b)
			else do c.discarding[v.else_b] = true
		}
	case syntax.Match_E:
		for a in v.arms do c.discarding[a.body] = true
	}
}

// Marks the bodies of block arguments whose value the callee drops: a block whose return type
// is a type variable that occurs nowhere else in the signature (`each`'s `body: (a) -> r`;
// not `map`'s `(a) -> b`, which is in its result). Their last statement is checked like any
// other statement for a dropped update (Z0312).
@(private)
mark_discarding :: proc(c: ^Checker, params: []Type_Id, result: Type_Id, args: []^syntax.Expr) {
	s := &c.s
	for a, i in args {
		lam, isl := a.v.(syntax.Lambda_E)
		if !isl || i >= len(params) do continue
		pn := node(s, params[i])
		if pn.kind != .Fun do continue
		ret := resolve(s, pn.a)
		if s.nodes[ret].kind != .Var do continue
		if occurs_type(s, ret, result) do continue
		elsewhere := false
		for p, j in params {
			if j != i && occurs_type(s, ret, p) do elsewhere = true
		}
		for p in pn.args do if occurs_type(s, ret, p) do elsewhere = true
		if elsewhere do continue
		if _, isb := lam.body.v.(syntax.Block_E); isb do c.discarding[lam.body] = true
	}
}

// `pairs.each do |k, v| … end` where each element is one tuple: the block takes the tuple
// and unpacks it, `do |(k, v)|` (machine fix), and is checked as that.
@(private)
adapt_tuple_blocks :: proc(c: ^Checker, params: []Type_Id, args: []^syntax.Expr) {
	s := &c.s
	for a, i in args {
		lam, isl := &a.v.(syntax.Lambda_E)
		if !isl || len(lam.params) < 2 || i >= len(params) do continue
		pn := node(s, params[i])
		if pn.kind != .Fun || len(pn.args) != 1 do continue
		tn := node(s, pn.args[0])
		if tn.kind != .Record do continue
		labels := row_labels(s, tn.a)
		if len(labels) != len(lam.params) || !is_tuple_labels(labels[:]) do continue
		names := make([dynamic]string, context.temp_allocator)
		for prm in lam.params do append(&names, prm.name)
		first, last := lam.params[0].span, lam.params[len(lam.params) - 1].span
		joined := strings.join(names[:], ", ", context.temp_allocator)
		d := rerr(c, "Z0301", Span{first.lo, last.hi}, "each element here is one tuple, so the block takes one parameter: `|(%s)|` unpacks it", joined)
		diag.with_fix(d, fmt.tprintf("write `(%s)`", joined), Span{first.lo, last.hi}, fmt.tprintf("(%s)", joined), .Machine)
		// check it as the fixed form
		hidden := fmt.aprintf("$tuple%d", first.lo)
		stmts: [dynamic]syntax.Stmt
		for prm, k in lam.params {
			let := new(syntax.Let_S)
			field := syntax.new_expr(prm.span, syntax.Field_E{object = syntax.new_expr(prm.span, syntax.Ident_E{name = hidden}), name = fmt.aprintf("_%d", k), name_span = prm.span})
			let^ = syntax.Let_S{name = prm.name, name_span = prm.span, value = field, span = prm.span}
			append(&stmts, let)
		}
		if b, isb := &lam.body.v.(syntax.Block_E); isb {
			for st in b.stmts do append(&stmts, st)
			b.stmts = stmts
		} else {
			append(&stmts, lam.body)
			lam.body = syntax.new_expr(lam.body.span, syntax.Block_E{stmts = stmts})
		}
		clear(&lam.params)
		append(&lam.params, syntax.Param{name = hidden, span = first})
	}
}

// `os.path.join` and the like: a call through another language's standard-library module
// (an unknown lowercase name, not a local or an imported module) and its Zlang function.
@(private)
foreign_module_call :: proc(c: ^Checker, callee: ^syntax.Expr) -> (zl: string, path: string, ok: bool) {
	parts := make([dynamic]string, context.temp_allocator)
	cur := callee
	for {
		#partial switch v in cur.v {
		case syntax.Field_E:
			inject_at(&parts, 0, v.name)
			cur = v.object
			continue
		case syntax.Ident_E:
			if len(v.name) == 0 do return "", "", false
			if v.name[0] >= 'A' && v.name[0] <= 'Z' {
				// `System.out.println` (Java): a capitalized root that names nothing in Zlang
				if v.name in c.types || v.name in c.effects || v.name in c.ctor_names do return "", "", false
			} else if v.name[0] < 'a' || v.name[0] > 'z' {
				return "", "", false
			}
			if lookup_local(c, v.name) != nil do return "", "", false
			if _, _, g := resolve_global(c, v.name); g do return "", "", false
			if fa, hasf := c.aliases[c.cur_file]; hasf && v.name in fa do return "", "", false
			inject_at(&parts, 0, v.name)
		case:
			return "", "", false
		}
		break
	}
	if len(parts) < 2 do return "", "", false
	path = strings.join(parts[:], ".", context.temp_allocator)
	switch path {
	case "os.listdir", "fs.readdirSync", "fs.readdir", "os.scandir":         zl = "Fs.list"
	case "os.path.join", "path.join", "filepath.Join":                       zl = "Path.join"
	case "os.path.exists", "fs.existsSync", "os.path.lexists":               zl = "Fs.exists"
	case "os.path.isdir":                                                    zl = "Fs.isDir"
	case "os.path.isfile":                                                   zl = "Fs.isFile"
	case "os.path.basename", "path.basename", "filepath.Base":               zl = "Path.base"
	case "os.path.dirname", "path.dirname", "filepath.Dir":                  zl = "Path.dir"
	case "os.path.splitext", "path.extname", "filepath.Ext":                 zl = "Path.ext"
	case "os.path.isabs", "path.isAbsolute", "filepath.IsAbs":               zl = "Path.isAbsolute"
	case "os.path.normpath", "path.normalize", "filepath.Clean":             zl = "Path.normalize"
	case "os.path.relpath", "path.relative", "filepath.Rel":                 zl = "Path.relative"
	case "os.getcwd", "process.cwd", "os.Getwd":                             zl = "Fs.cwd"
	case "os.makedirs", "fs.mkdirpSync", "os.MkdirAll":                      zl = "Fs.mkdirAll"
	case "os.mkdir", "fs.mkdirSync", "os.Mkdir":                             zl = "Fs.mkdir"
	case "os.remove", "os.unlink", "fs.unlinkSync", "os.Remove":             zl = "Fs.remove"
	case "shutil.rmtree", "fs.rmSync", "os.RemoveAll":                       zl = "Fs.removeAll"
	case "os.rename", "shutil.move", "fs.renameSync", "os.Rename":           zl = "Fs.rename"
	case "shutil.copy", "shutil.copyfile", "fs.copyFileSync":                zl = "Fs.copy"
	case "fs.readFileSync", "os.ReadFile", "ioutil.ReadFile":                zl = "Fs.read"
	case "fs.writeFileSync", "os.WriteFile", "ioutil.WriteFile":             zl = "Fs.write"
	case "fs.appendFileSync":                                                zl = "Fs.append"
	case "glob.glob", "filepath.Glob":                                       zl = "Fs.glob"
	case "os.getenv", "os.Getenv", "os.environ.get":                         zl = "Env.get"
	case "json.dumps", "json.Marshal":                                       zl = "Json.encode"
	case "json.loads", "json.Unmarshal":                                     zl = "Json.parse"
	case "time.time", "time.Now", "datetime.now", "datetime.datetime.now":   zl = "Clock.now"
	case "time.Sleep", "time.sleep", "asyncio.sleep":                        zl = "Async.sleep"
	case "math.sqrt", "Math.sqrt", "math.Sqrt":                              zl = "sqrt"
	case "math.floor", "Math.floor", "math.Floor":                           zl = "Float.floor"
	case "math.ceil", "Math.ceil", "math.Ceil":                              zl = "Float.ceil"
	case "math.pow", "Math.pow", "math.Pow":                                 zl = "Float.pow"
	case "math.log", "Math.log", "math.Log":                                 zl = "Float.ln"
	case "sys.exit", "process.exit", "os.Exit":                              zl = "Process.exit"
	case "console.log", "console.info", "fmt.Println", "fmt.Print", "sys.stdout.write", "System.out.println", "System.out.print": zl = "print"
	case "System.err.println", "System.err.print":                        zl = "eprint"
	case "Math.max":                                                         zl = "max"
	case "Math.min":                                                         zl = "min"
	case "console.error", "console.warn", "fmt.Fprintln", "sys.stderr.write":         zl = "eprint"
	case:                                                                    return "", "", false
	}
	return zl, path, true
}

// The dotted name of a call through an unknown lowercase module (`strings.Split`), or "".
@(private)
foreign_path :: proc(c: ^Checker, callee: ^syntax.Expr) -> string {
	// most callees are a name or a method of a local value: settled before building anything
	{
		if _, isf := callee.v.(syntax.Field_E); !isf do return ""
		root := callee
		for {
			f, isf := root.v.(syntax.Field_E)
			if !isf do break
			root = f.object
		}
		id, isid := root.v.(syntax.Ident_E)
		if !isid || len(id.name) == 0 do return ""
		if id.name[0] >= 'a' && id.name[0] <= 'z' && lookup_local(c, id.name) != nil do return ""
	}
	parts := make([dynamic]string, context.temp_allocator)
	cur := callee
	for {
		#partial switch v in cur.v {
		case syntax.Field_E:
			inject_at(&parts, 0, v.name)
			cur = v.object
			continue
		case syntax.Ident_E:
			if len(v.name) == 0 do return ""
			if v.name[0] >= 'A' && v.name[0] <= 'Z' {
				// `System.out.println`, `Collections.sort`, `Math.max` (Java, C#, JavaScript): a
				// capitalized root that names nothing in Zlang
				if v.name in c.types || v.name in c.effects || v.name in c.ctor_names do return ""
			} else if v.name[0] < 'a' || v.name[0] > 'z' {
				return ""
			}
			if lookup_local(c, v.name) != nil do return ""
			if _, _, g := resolve_global(c, v.name); g do return ""
			if fa, hasf := c.aliases[c.cur_file]; hasf && v.name in fa do return ""
			inject_at(&parts, 0, v.name)
		case:
			return ""
		}
		break
	}
	if len(parts) < 2 do return ""
	return strings.join(parts[:], ".", context.temp_allocator)
}

// `strings.Split(s, ",")` (Go) and the like: a module function whose first argument is the
// value it works on is a method of that value in Zlang: `s.split(",")`. Rewritten in place.
@(private)
foreign_receiver_call :: proc(c: ^Checker, e: ^syntax.Expr, v: ^syntax.Call_E) -> bool {
	path := foreign_path(c, v.callee)
	if path == "" || len(v.args) == 0 do return false
	method := ""
	switch path {
	case "strings.Split", "str.split":                     method = "split"
	case "strings.TrimSpace", "str.strip":                 method = "trim"
	case "strings.Contains":                               method = "contains"
	case "strings.HasPrefix", "str.startswith":            method = "startsWith"
	case "strings.HasSuffix", "str.endswith":              method = "endsWith"
	case "strings.ToUpper", "str.upper":                   method = "upper"
	case "strings.ToLower", "str.lower":                   method = "lower"
	case "strings.Join":                                   method = "join"
	case "strings.ReplaceAll", "strings.Replace":          method = "replace"
	case "strings.Index":                                  method = "indexOf"
	case "strings.Repeat":                                 method = "repeat"
	case "strings.Fields":                                 method = "words"
	case "strconv.Atoi", "strconv.ParseInt":               method = "toInt"
	case "strconv.ParseFloat":                             method = "toFloat"
	case "strconv.Itoa", "strconv.FormatInt":              method = "show"
	case: return false
	}
	args := v.args[:]
	if path == "strings.Replace" && len(args) == 4 do args = args[:3] // Go's count: Zlang replaces all
	if (path == "strconv.ParseInt" || path == "strconv.ParseFloat" || path == "strconv.FormatInt") && len(args) > 1 do args = args[:1]
	recv := expr_text(c, args[0])
	#partial switch _ in args[0].v {
	case syntax.Ident_E, syntax.Call_E, syntax.Field_E, syntax.Str_E, syntax.Index_E:
	case: recv = fmt.tprintf("(%s)", recv)
	}
	rest := make([dynamic]string, context.temp_allocator)
	for a in args[1:] do append(&rest, expr_text(c, a))
	repl := method == "show" ? fmt.tprintf("show(%s)", expr_text(c, args[0])) : fmt.tprintf("%s.%s(%s)", recv, method, strings.join(rest[:], ", ", context.temp_allocator))
	root := path[:strings.index_byte(path, '.')]
	d := rerr(c, "Z0201", v.callee.span, "unknown name `%s`: `%s(…)` is a method in Zlang, `%s`", root, path, repl)
	diag.with_fix(d, fmt.tprintf("write `%s`", repl), e.span, repl, .Machine)
	if method == "toInt" || method == "toFloat" do diag.with_help(d, "`%s` is an `Option`: `None` when the text isn't a number (Go's `err`)", method)
	if method == "show" {
		v.callee = syntax.new_expr(v.callee.span, syntax.Ident_E{name = "show"})
		resize(&v.args, 1)
		return true
	}
	v.callee = syntax.new_expr(v.callee.span, syntax.Field_E{object = args[0], name = method, name_span = v.callee.span})
	newargs := make([dynamic]^syntax.Expr)
	for a in args[1:] do append(&newargs, a)
	v.args = newargs
	return true
}

// `fmt.Printf("%s: %d\n", name, n)` and `fmt.Sprintf`: Zlang strings interpolate, so the
// verbs become holes (`%d` → `{n}`, `%.2f` → `{x:.2}`, `%5d` → `{n:>5}`, `%q` → `{s:?}`).
// Printf becomes `print("…")` (exact when the format ends in a newline, which `print` adds).
@(private)
foreign_format_call :: proc(c: ^Checker, e: ^syntax.Expr, v: ^syntax.Call_E) -> bool {
	path := foreign_path(c, v.callee)
	if f, isf := v.callee.v.(syntax.Field_E); isf && f.name == "format" && len(v.args) >= 2 {
		// `String.format("%s: %d", a, b)` (Java): the same verbs as Go's `Sprintf`
		if id, isid := f.object.v.(syntax.Ident_E); isid && id.name == "String" do path = "fmt.Sprintf"
	}
	is_printf := path == "fmt.Printf"
	is_sprintf := path == "fmt.Sprintf"
	if (!is_printf && !is_sprintf) || len(v.args) == 0 do return false
	lit, islit := v.args[0].v.(syntax.Str_E)
	if !islit do return false
	f := lit.value
	text := strings.builder_make(context.temp_allocator)
	parts := make([dynamic]^syntax.Expr)
	piece := strings.builder_make(context.temp_allocator)
	next := 1
	ok := true
	flush :: proc(piece: ^strings.Builder, parts: ^[dynamic]^syntax.Expr, span: Span) {
		if strings.builder_len(piece^) > 0 {
			append(parts, syntax.new_expr(span, syntax.Str_E{value = strings.clone(strings.to_string(piece^))}))
			strings.builder_reset(piece)
		}
	}
	i := 0
	trailing_nl := strings.has_suffix(f, "\n")
	body := is_printf && trailing_nl ? f[:len(f) - 1] : f
	for i < len(body) {
		ch := body[i]
		if ch != '%' {
			switch ch {
			case '\n': strings.write_string(&text, "\\n")
			case '\t': strings.write_string(&text, "\\t")
			case '"':  strings.write_string(&text, "\\\"")
			case '\\': strings.write_string(&text, "\\\\")
			case '{':  strings.write_string(&text, "\\{")
			case:      strings.write_byte(&text, ch)
			}
			strings.write_byte(&piece, ch)
			i += 1
			continue
		}
		if i + 1 < len(body) && body[i + 1] == '%' {
			strings.write_byte(&text, '%')
			strings.write_byte(&piece, '%')
			i += 2
			continue
		}
		// %[-][0][width][.prec]verb
		j := i + 1
		left := false
		zero := false
		if j < len(body) && body[j] == '-' {left = true; j += 1}
		if j < len(body) && body[j] == '0' {zero = true; j += 1}
		w0 := j
		for j < len(body) && body[j] >= '0' && body[j] <= '9' do j += 1
		width := body[w0:j]
		prec := ""
		if j < len(body) && body[j] == '.' {
			p0 := j
			j += 1
			for j < len(body) && body[j] >= '0' && body[j] <= '9' do j += 1
			prec = body[p0:j]
		}
		if j >= len(body) || next >= len(v.args) {ok = false; break}
		verb := body[j]
		spec := ""
		switch verb {
		case 'v', 's', 'd', 'f', 'g':
		case 'q': spec = "?"
		case 'x', 'X', 'b', 'o': spec = body[j:j + 1]
		case: ok = false
		}
		if !ok do break
		if width != "" do spec = fmt.tprintf("%s%s%s%s", left ? "<" : (zero ? "0" : ">"), width, prec, spec)
		else if prec != "" do spec = fmt.tprintf("%s%s", prec, spec)
		arg := v.args[next]
		next += 1
		strings.write_byte(&text, '{')
		strings.write_string(&text, expr_text(c, arg))
		if spec != "" {strings.write_byte(&text, ':'); strings.write_string(&text, spec)}
		strings.write_byte(&text, '}')
		flush(&piece, &parts, v.args[0].span)
		if spec == "" {
			append(&parts, arg)
		} else {
			fc := syntax.Call_E{callee = syntax.new_expr(arg.span, syntax.Ident_E{name = "format_value"})}
			append(&fc.args, arg, syntax.new_expr(arg.span, syntax.Str_E{value = strings.clone(spec)}))
			append(&parts, syntax.new_expr(arg.span, fc))
		}
		i = j + 1
	}
	if !ok || next != len(v.args) do return false
	flush(&piece, &parts, v.args[0].span)
	str := fmt.tprintf("\"%s\"", strings.to_string(text))
	repl := is_printf ? fmt.tprintf("print(%s)", str) : str
	d := rerr(c, "Z0201", v.callee.span, "unknown name `fmt`: Zlang strings interpolate, `%s`", repl)
	diag.with_fix(d, fmt.tprintf("write `%s`", repl), e.span, repl, is_printf && !trailing_nl ? .Review : .Machine)
	if is_printf && !trailing_nl do diag.with_help(d, "`print` ends the line; this format didn't")
	interp := syntax.new_expr(v.args[0].span, syntax.Interp_E{parts = parts})
	if is_sprintf {
		e.v = interp.v
	} else {
		pc := syntax.Call_E{callee = syntax.new_expr(v.callee.span, syntax.Ident_E{name = "print"})}
		append(&pc.args, interp)
		e.v = pc
	}
	return true
}

// `append(xs, x)` (Go): `xs.push(x)`; several elements, `xs.concat([a, b])`. Rewritten in place.
@(private)
foreign_append :: proc(c: ^Checker, e: ^syntax.Expr, v: ^syntax.Call_E, name: string) -> bool {
	if name != "append" || len(v.args) < 2 || lookup_local(c, name) != nil do return false
	if _, _, ok := resolve_global(c, name); ok do return false
	recv := expr_text(c, v.args[0])
	rest := make([dynamic]string, context.temp_allocator)
	for a in v.args[1:] do append(&rest, expr_text(c, a))
	repl := len(v.args) == 2 ? fmt.tprintf("%s.push(%s)", recv, rest[0]) : fmt.tprintf("%s.concat([%s])", recv, strings.join(rest[:], ", ", context.temp_allocator))
	d := rerr(c, "Z0201", v.callee.span, "unknown name `append`: Zlang writes `%s`", repl)
	diag.with_fix(d, fmt.tprintf("write `%s`", repl), e.span, repl, .Machine)
	obj := v.args[0]
	args := make([dynamic]^syntax.Expr)
	if len(v.args) == 2 {
		append(&args, v.args[1])
		v.callee = syntax.new_expr(v.callee.span, syntax.Field_E{object = obj, name = "push", name_span = v.callee.span})
	} else {
		l := syntax.List_E{}
		for a in v.args[1:] do append(&l.elems, a)
		append(&args, syntax.new_expr(e.span, l))
		v.callee = syntax.new_expr(v.callee.span, syntax.Field_E{object = obj, name = "concat", name_span = v.callee.span})
	}
	v.args = args
	return true
}

// What a call of method `name` may be rewritten into by the checker (foreign names): method
// references (`.push`) and static functions (`Fs.read`) the dependency graph must include.
rewrite_targets :: proc(name: string, refs: ^map[string]bool) {
	switch name {
	case "length", "size", "count", "Count", "Length": for t in ([]string{".len"}) do refs[t] = true
	case "forEach", "for_each", "foreach":              for t in ([]string{".each"}) do refs[t] = true
	case "append", "add", "pushBack", "push_back":      for t in ([]string{".push", ".insert"}) do refs[t] = true
	case "toUpperCase", "toUpper", "uppercase", "ToUpper": for t in ([]string{".upper"}) do refs[t] = true
	case "toLowerCase", "toLower", "lowercase", "ToLower": for t in ([]string{".lower"}) do refs[t] = true
	case "includes", "has", "contains_key", "containsKey", "hasKey", "contains", "has_key", "Contains": for t in ([]string{".contains", ".has"}) do refs[t] = true
	case "toList", "items", "toArray", "pairs", "iter", "entrySet", "asList", "to_list", "toVec": for t in ([]string{".entries", ".toList"}) do refs[t] = true
	case "put", "insert", "setItem":                    for t in ([]string{".set", ".insert"}) do refs[t] = true
	case "delete", "erase", "del", "discard":           for t in ([]string{".remove"}) do refs[t] = true
	case "extend", "addAll", "pushAll", "appendAll", "concatenate": for t in ([]string{".concat"}) do refs[t] = true
	case "match", "exec", "search", "firstMatch":       for t in ([]string{".find"}) do refs[t] = true
	case "test", "isMatch", "fullmatch":                for t in ([]string{".matches"}) do refs[t] = true
	case "matchAll", "finditer", "findall", "allMatches", "scan": for t in ([]string{".findAll"}) do refs[t] = true
	case "sort", "sorted":                              for t in ([]string{".sortBy", ".sort"}) do refs[t] = true
	case "sum":                                         refs["List._sumFloat"] = true // a list of floats sums with it
	case "sortBy":                                      for t in ([]string{".sortWith"}) do refs[t] = true
	case "split", "Split":                              for t in ([]string{".words", ".split"}) do refs[t] = true
	case "Fields":                                      for t in ([]string{".words"}) do refs[t] = true
	case "TrimSpace", "strip":                          for t in ([]string{".trim"}) do refs[t] = true
	case "padLeft", "PadLeft", "rjust":                 for t in ([]string{".padStart"}) do refs[t] = true
	case "some":                                        for t in ([]string{".any"}) do refs[t] = true
	case "every":                                       for t in ([]string{".all"}) do refs[t] = true
	case "toFixed":                                     for t in ([]string{".format"}) do refs[t] = true
	case "reduce", "foldLeft", "inject":                for t in ([]string{".fold"}) do refs[t] = true
	case "splitlines":                                  for t in ([]string{".lines"}) do refs[t] = true
	case "padRight", "PadRight", "ljust":               for t in ([]string{".padEnd"}) do refs[t] = true
	case "HasPrefix", "startswith":                     for t in ([]string{".startsWith"}) do refs[t] = true
	case "HasSuffix", "endswith":                       for t in ([]string{".endsWith"}) do refs[t] = true
	case "Join":                                        for t in ([]string{".join"}) do refs[t] = true
	case "ReplaceAll", "Replace":                       for t in ([]string{".replace"}) do refs[t] = true
	case "Index":                                       for t in ([]string{".indexOf"}) do refs[t] = true
	case "Repeat":                                      for t in ([]string{".repeat"}) do refs[t] = true
	case "Atoi", "ParseInt":                            for t in ([]string{".toInt"}) do refs[t] = true
	case "ParseFloat":                                  for t in ([]string{".toFloat"}) do refs[t] = true
	case "listdir", "readdirSync", "readdir", "scandir": for t in ([]string{"Fs.list"}) do refs[t] = true
	case "ReadFile", "readFileSync":                    for t in ([]string{"Fs.read"}) do refs[t] = true
	case "WriteFile", "writeFileSync":                  for t in ([]string{"Fs.write"}) do refs[t] = true
	case "appendFileSync":                              for t in ([]string{"Fs.append"}) do refs[t] = true
	case "exists", "existsSync":                        for t in ([]string{"Fs.exists"}) do refs[t] = true
	case "isdir":                                       for t in ([]string{"Fs.isDir"}) do refs[t] = true
	case "isfile":                                      for t in ([]string{"Fs.isFile"}) do refs[t] = true
	case "makedirs", "MkdirAll", "mkdirpSync":          for t in ([]string{"Fs.mkdirAll"}) do refs[t] = true
	case "rmtree", "RemoveAll", "rmSync":               for t in ([]string{"Fs.removeAll"}) do refs[t] = true
	case "join", "Glob", "glob", "basename", "dirname", "splitext", "extname", "Base", "Dir", "Ext":
		for t in ([]string{"Path.join", "Path.base", "Path.dir", "Path.ext", "Fs.glob"}) do refs[t] = true
	case "getenv", "Getenv":                            for t in ([]string{"Env.get"}) do refs[t] = true
	case "dumps", "Marshal", "stringify":               for t in ([]string{"Json.encode"}) do refs[t] = true
	case "loads", "Unmarshal":                          for t in ([]string{"Json.parse"}) do refs[t] = true
	case "json":                                        for t in ([]string{"Response.ofJson"}) do refs[t] = true
	case "times":                                       for t in ([]string{"for"}) do refs[t] = true
	case "text":                                        for t in ([]string{"Response.ofText"}) do refs[t] = true
	}
	for t in ([]string{}) do refs[t] = true
}

// `expect(x).toBe(y)` (Jest, Vitest, Chai-ish): Zlang's assertions are functions:
// `assertEq(x, y)`, `assertNe`, `assert(x)`, `assertFails(f)`. Rewritten in place.
@(private)
jest_matcher :: proc(c: ^Checker, e: ^syntax.Expr, v: ^syntax.Call_E) -> bool {
	f, isf := v.callee.v.(syntax.Field_E)
	if !isf do return false
	negated := false
	obj := f.object
	if nf, isn := obj.v.(syntax.Field_E); isn && nf.name == "not" {
		negated = true
		obj = nf.object
	}
	ec, isc := obj.v.(syntax.Call_E)
	if !isc || len(ec.args) != 1 do return false
	id, isid := ec.callee.v.(syntax.Ident_E)
	if !isid || id.name != "expect" || lookup_local(c, "expect") != nil do return false
	if _, _, g := resolve_global(c, "expect"); g do return false
	actual := ec.args[0]
	a := expr_text(c, actual)
	fname := ""
	args := make([dynamic]^syntax.Expr)
	repl := ""
	switch f.name {
	case "toBe", "toEqual", "toStrictEqual", "equal", "eq":
		if len(v.args) != 1 do return false
		fname = negated ? "assertNe" : "assertEq"
		append(&args, actual, v.args[0])
		repl = fmt.tprintf("%s(%s, %s)", fname, a, expr_text(c, v.args[0]))
	case "toBeTruthy", "toBeTrue":
		fname = "assert"
		if negated {
			n := syntax.new_expr(actual.span, syntax.Unary_E{op = .Not, operand = actual})
			append(&args, n)
			repl = fmt.tprintf("assert(not %s)", a)
		} else {
			append(&args, actual)
			repl = fmt.tprintf("assert(%s)", a)
		}
	case "toBeFalsy", "toBeFalse":
		fname = "assert"
		if negated {
			append(&args, actual)
			repl = fmt.tprintf("assert(%s)", a)
		} else {
			append(&args, syntax.new_expr(actual.span, syntax.Unary_E{op = .Not, operand = actual}))
			repl = fmt.tprintf("assert(not %s)", a)
		}
	case "toThrow", "toThrowError":
		if negated do return false
		fname = "assertFails"
		append(&args, actual)
		repl = fmt.tprintf("assertFails(%s)", a)
	case:
		return false
	}
	d := rerr(c, "Z0201", ec.callee.span, "unknown name `expect`: Zlang's assertions are functions, `%s`", repl)
	diag.with_fix(d, fmt.tprintf("write `%s`", repl), e.span, repl, .Machine)
	v.callee = syntax.new_expr(ec.callee.span, syntax.Ident_E{name = fname})
	v.args = args
	return true
}

// `Row.map(r, x => body)` and `Row.fold(r, init, (acc, x) => body)` (spec §5.6): mapping and
// folding over a record's row, each field at its own type. They are elaborated, as `Async.all`
// is: the record's fields are known where the call is, so `Row.map` becomes the record
// `{ a: f(r.a), b: f(r.b) }` and `Row.fold` the chain `f(f(init, r.a), r.b)` (fields in label
// order), with the block copied for each field and checked at that field's type. No
// higher-rank inference is needed, and any block works (Rose's fixed set of type functions is
// not a limit). The fields must be known at the call (Z0242 otherwise: generic code over an
// open row can't be elaborated).
@(private)
infer_row_combinator :: proc(c: ^Checker, e: ^syntax.Expr, v: ^syntax.Call_E, fold: bool, expected: Type_Id) -> Type_Id {
	s := &c.s
	fn_arg := v.args[fold ? 2 : 1]
	lam, is_lam := fn_arg.v.(syntax.Lambda_E)
	want := fold ? 2 : 1
	if !is_lam || len(lam.params) != want {
		d := err(c, "Z0242", fn_arg.span, "`%s` takes a block written at the call, with %s, because it runs at each field's own type", fold ? "Row.fold" : "Row.map", fold ? "two parameters (`(acc, x) => …`)" : "one parameter (`x => …`)")
		diag.with_help(d, "a function value has one type for every field; write the block inline: `Row.map(r, x => f(x))`")
		for a in v.args do infer(c, a)
		return s.t_error
	}
	// the record's fields, from its type (inferred once here; the elaboration binds it to a name)
	mark := len(c.sink.diags)
	errs := c.sink.error_count
	rt := infer(c, v.args[0])
	rn := node(s, rt)
	labels: [dynamic]string
	closed := false
	if rn.kind == .Record {
		labels = row_labels(s, rn.a, context.temp_allocator)
		r := rn.a
		for node(s, r).kind == .Row_Ext do r = node(s, r).b
		closed = node(s, r).kind == .Row_Empty
	}
	// the elaboration infers the record again: this pass's diagnostics would repeat
	resize(&c.sink.diags, mark)
	c.sink.error_count = errs
	if rn.kind == .Error do return s.t_error
	if !closed {
		d := err(c, "Z0242", v.args[0].span, "`%s` needs a record whose fields are known here; this one has type `%s`", fold ? "Row.fold" : "Row.map", type_string(s, rt))
		diag.with_help(d, "annotate the record's type, or call `%s` where it is built", fold ? "Row.fold" : "Row.map")
		return s.t_error
	}
	slice.sort(labels[:])
	sp := e.span
	tmp := fmt.aprintf("$row%d", sp.lo)
	blk := syntax.Block_E{}
	l := new(syntax.Let_S)
	l^ = syntax.Let_S{name = tmp, name_span = v.args[0].span, value = v.args[0], span = v.args[0].span}
	append(&blk.stmts, l)
	field_of :: proc(sp: Span, tmp: string, name: string) -> ^syntax.Expr {
		return syntax.new_expr(sp, syntax.Field_E{object = syntax.new_expr(sp, syntax.Ident_E{name = tmp}), name = name, name_span = sp})
	}
	if !fold {
		out := syntax.Record_E{}
		for name in labels {
			call := syntax.Call_E{callee = syntax.clone_expr(fn_arg)}
			append(&call.args, field_of(sp, tmp, name))
			append(&out.fields, syntax.Field_Init{name = name, span = sp, value = syntax.new_expr(sp, call)})
		}
		append(&blk.stmts, syntax.new_expr(sp, out))
	} else {
		acc := v.args[1]
		for name in labels {
			call := syntax.Call_E{callee = syntax.clone_expr(fn_arg)}
			append(&call.args, acc, field_of(sp, tmp, name))
			acc = syntax.new_expr(sp, call)
		}
		append(&blk.stmts, acc)
	}
	e.v = blk
	return infer(c, e, expected)
}

// `Json.encode(x)` as written (before or after resolution).
@(private)
is_json_encode_call :: proc(e: ^syntax.Expr) -> bool {
	call, isc := e.v.(syntax.Call_E)
	if !isc do return false
	#partial switch cv in call.callee.v {
	case syntax.Field_E:
		id, isid := cv.object.v.(syntax.Ident_E)
		return isid && id.name == "Json" && cv.name == "encode"
	case syntax.Ident_E:
		return cv.name == "Json.encode"
	}
	return false
}

// The one error type the current row's `Fail` names, instantiated (0 when none or several).
@(private)
single_raised_type :: proc(c: ^Checker) -> Type_Id {
	s := &c.s
	payload, ok := row_find(s, c.eff, UNION_EFFECT)
	if !ok do return 0
	pn := node(s, payload)
	if pn.kind != .Con || len(pn.args) != 1 do return 0
	labels := row_labels(s, pn.args[0])
	if len(labels) != 1 do return 0
	if _, known := c.types[labels[0]]; !known do return 0
	return owner_type(c, labels[0])
}

// `TimedOut(url)` or `Empty` as written, before inference (a capitalized callee or name).
@(private)
written_ctor :: proc(e: ^syntax.Expr) -> bool {
	upper :: proc(n: string) -> bool {return len(n) > 0 && n[0] >= 'A' && n[0] <= 'Z'}
	#partial switch v in e.v {
	case syntax.Call_E:
		if id, isid := v.callee.v.(syntax.Ident_E); isid do return upper(id.name)
	case syntax.Ident_E:
		return upper(v.name)
	}
	return false
}
