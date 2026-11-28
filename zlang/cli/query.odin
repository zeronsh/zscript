package main

import "core:fmt"
import "core:strings"

import "../check"
import "../diag"
import "../driver"
import "../syntax"

// What is at a position, for `zl type`, the MCP `zl_type` tool and LSP hover: one answer,
// so an agent asking any of them learns the same thing.
//
//   declaration  a top-level declaration's name: its signature, as `zl sig` prints it
//   binding      a `name = value` name: the type it binds
//   reference    a name that refers to a declaration: the declaration's signature (its own
//                effects, which are the authority a call needs), and `here`, its instance at
//                this use when the declaration is generic in its types
//   expression   the innermost typed expression otherwise
//
// A reference's type at the use site isn't its signature: its effect row has been unified with
// the caller's, so a pure `area` used inside `main` would read `! {Console}`.
Type_Answer :: struct {
	kind:   string,
	text:   string, // the name, or the expression's source (shortened)
	type_s: string,
	here:   string, // reference: the instance at this use, without effects ("" when the same)
	doc:    string,
	span:   diag.Span,
	is_fn:  bool, // declaration: a function (hover writes `fn name : …`)
}

decl_signature :: proc(c: ^check.Checker, key: string) -> string {
	g, ok := c.globals[key]
	if !ok do return ""
	n: check.Namer
	t := check.type_string(&c.s, g.ty, &n)
	return fmt.tprintf("%s%s", t, check.constraint_suffix(c, key, &n))
}

type_at :: proc(s: ^driver.Session, off: u32) -> (a: Type_Answer, ok: bool) {
	c := &s.checker
	src := &s.sink.sources[s.user]
	// a declaration's name
	for item in s.user_module.items {
		#partial switch it in item {
		case ^syntax.Fn_Decl:
			if off >= it.name_span.lo && off <= it.name_span.hi {
				key := it.owner != "" ? fmt.tprintf("%s.%s", it.owner, it.name) : it.name
				if sig := decl_signature(c, key); sig != "" {
					return Type_Answer{kind = "declaration", text = key, type_s = sig, doc = it.doc, span = it.name_span, is_fn = true}, true
				}
			}
		case ^syntax.Let_S:
			if off >= it.name_span.lo && off <= it.name_span.hi {
				if g, okg := c.globals[it.name]; okg && g.ty != 0 {
					return Type_Answer{kind = "declaration", text = it.name, type_s = check.type_string(&c.s, g.ty), span = it.name_span}, true
				}
			}
		}
	}
	// a binding's name
	for item in s.user_module.items {
		l: ^syntax.Let_S
		#partial switch it in item {
		case ^syntax.Fn_Decl:     l = find_binding(it.body, off)
		case ^syntax.Test_Decl:   l = find_binding(it.body, off)
		case ^syntax.Handler_Decl: for cl in it.clauses do if l == nil do l = find_binding(cl.body, off)
		}
		if l != nil && l.value != nil && l.value.ty != 0 {
			return Type_Answer{kind = "binding", text = l.name, type_s = check.type_string(&c.s, l.value.ty), span = l.name_span}, true
		}
	}
	// the innermost expression
	best: Found
	for item in s.user_module.items {
		switch it in item {
		case ^syntax.Fn_Decl:      find_expr(it.body, off, &best)
		case ^syntax.Let_S:        find_expr(it.value, off, &best)
		case ^syntax.Test_Decl:    find_expr(it.body, off, &best)
		case ^syntax.Handler_Decl: for cl in it.clauses do find_expr(cl.body, off, &best)
		case ^syntax.Type_Decl, ^syntax.Effect_Decl, ^syntax.Export_Decl:
		}
	}
	if best.e == nil do return {}, false
	e := best.e
	text := one_line(src.text[e.span.lo:e.span.hi], 60)
	a = Type_Answer{kind = "expression", text = text, type_s = check.type_string(&c.s, e.ty), span = e.span}
	if id, isid := e.v.(syntax.Ident_E); isid && (id.res == .Global_Fn || id.res == .Global_Val) {
		key := id.key != "" ? id.key : id.name
		if g, okg := c.globals[key]; okg && g.ty != 0 {
			a.kind = "reference"
			a.type_s = g.kind == .Fn ? decl_signature(c, key) : check.type_string(&c.s, g.ty)
			if g.fn_decl != nil do a.doc = g.fn_decl.doc
			n1, n2: check.Namer
			n1.no_effects, n2.no_effects = true, true
			inst := check.type_string(&c.s, e.ty, &n1)
			if inst != check.type_string(&c.s, g.ty, &n2) do a.here = inst
		}
	}
	return a, true
}

// The `name = value` whose name is at `off`, anywhere in `e`.
find_binding :: proc(e: ^syntax.Expr, off: u32) -> ^syntax.Let_S {
	if e == nil || off < e.span.lo || off > e.span.hi do return nil
	switch v in e.v {
	case syntax.Ident_E, syntax.Int_E, syntax.Float_E, syntax.Str_E, syntax.Bool_E, syntax.Unit_E, syntax.Hole_E:
	case syntax.Interp_E:
		for p in v.parts do if l := find_binding(p, off); l != nil do return l
	case syntax.List_E:
		for x in v.elems do if l := find_binding(x, off); l != nil do return l
	case syntax.Record_E:
		if l := find_binding(v.spread, off); l != nil do return l
		for f in v.fields do if l := find_binding(f.value, off); l != nil do return l
	case syntax.Field_E:
		return find_binding(v.object, off)
	case syntax.Index_E:
		if l := find_binding(v.object, off); l != nil do return l
		return find_binding(v.index, off)
	case syntax.Call_E:
		if l := find_binding(v.callee, off); l != nil do return l
		for x in v.args do if l := find_binding(x, off); l != nil do return l
	case syntax.Lambda_E:
		return find_binding(v.body, off)
	case syntax.Binary_E:
		if l := find_binding(v.lhs, off); l != nil do return l
		return find_binding(v.rhs, off)
	case syntax.Unary_E:
		return find_binding(v.operand, off)
	case syntax.If_E:
		if l := find_binding(v.cond, off); l != nil do return l
		if l := find_binding(v.then_b, off); l != nil do return l
		return find_binding(v.else_b, off)
	case syntax.Match_E:
		if l := find_binding(v.scrutinee, off); l != nil do return l
		for x in v.arms do if l := find_binding(x.body, off); l != nil do return l
	case syntax.Block_E:
		for st in v.stmts {
			switch x in st {
			case ^syntax.Let_S:
				if off >= x.name_span.lo && off <= x.name_span.hi do return x
				if l := find_binding(x.value, off); l != nil do return l
			case ^syntax.Expr:
				if l := find_binding(x, off); l != nil do return l
			case ^syntax.Fn_Decl:
				if l := find_binding(x.body, off); l != nil do return l
			}
		}
	case syntax.Handle_E:
		if l := find_binding(v.body, off); l != nil do return l
		for item in v.items do if cl, isc := item.(^syntax.Clause); isc do if l := find_binding(cl.body, off); l != nil do return l
	}
	return nil
}

type_answer_json :: proc(b: ^strings.Builder, src: ^diag.Source, a: Type_Answer, errors: int) {
	strings.write_string(b, `{"kind":`)
	diag.json_string(b, a.kind)
	strings.write_string(b, `,"type":`)
	diag.json_string(b, a.type_s)
	if a.here != "" {
		strings.write_string(b, `,"here":`)
		diag.json_string(b, a.here)
	}
	strings.write_string(b, `,"expr":`)
	diag.json_string(b, a.text)
	if a.doc != "" {
		strings.write_string(b, `,"doc":`)
		diag.json_string(b, a.doc)
	}
	strings.write_string(b, `,"span":`)
	diag.json_span(b, src, a.span)
	// types read from a file with errors come from a recovered tree: say so
	fmt.sbprintf(b, `,"errors":%d}`, errors)
}

// Source on one line: each run of whitespace (line breaks, indentation) as one space, and at
// most `limit` bytes, cut at a character boundary.
one_line :: proc(text: string, limit: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	space := false
	for r in strings.trim_space(text) {
		if r == ' ' || r == '\t' || r == '\n' || r == '\r' {
			space = true
			continue
		}
		if space do strings.write_byte(&b, ' ')
		space = false
		if strings.builder_len(b) >= limit {
			strings.write_string(&b, "…")
			break
		}
		strings.write_rune(&b, r)
	}
	return strings.to_string(b)
}
