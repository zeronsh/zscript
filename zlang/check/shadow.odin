package check

import "../diag"
import "../syntax"
import "core:fmt"
import "core:slice"
import "core:strings"

// A program's own types shadow the prelude's (spec §20.3, register 90). The standard library
// keeps growing, and a type it adds (`Request`, `Response`, `Socket`) must never break a
// program that already declares one. Functions shadow by re-keying (`shadow_prelude`); a type
// is renamed in the prelude's syntax before anything is registered: `Response` becomes
// `Response@prelude` there, a name no program can write. Prelude code keeps meaning its own
// type, natives that build prelude values find it (zvm `ctor_val`, t0 `ctor`), and
// diagnostics print the plain name (`display_type_name`).

PRELUDE_SUFFIX :: "@prelude"

// The name to show for a type (a shadowed prelude type shows as the name it was declared with;
// a module-qualified one as `net.Error`).
display_type_name :: proc(name: string) -> string {
	n := strings.trim_suffix(name, PRELUDE_SUFFIX)
	if i := strings.index(n, "::"); i >= 0 {
		mod := n[:i]
		if slash := strings.last_index_byte(mod, '/'); slash >= 0 do mod = mod[slash + 1:] // `lib/net` → `net`
		return strings.concatenate({mod, ".", n[i + 2:]}, context.temp_allocator)
	}
	return n
}

// Module-level type namespaces (spec §20.6). A type's identity is its module plus its name.
// When two modules of a program declare the same type name, each imported module's type is
// renamed to `net::Error` (shown `net.Error`) in that module's syntax, before registration, and
// its own code keeps meaning it. Elsewhere `net.Error` names it through the import alias, and a
// bare `Error` means the current file's own type; when the file has none and several modules
// declare one, it is ambiguous (Z0212) and the fix qualifies it.
qualify_module_types :: proc(c: ^Checker, modules: []^syntax.Module) {
	// one module besides the prelude imports nothing: there is no `alias.T` to qualify and no
	// name two modules declare, so its syntax needn't be walked
	others := 0
	for m in modules do if m.file != 0 do others += 1
	if others <= 1 do return
	declared_in := make(map[string][dynamic]int, 16, context.temp_allocator) // name → module indices
	for m, i in modules {
		if m.file == 0 do continue
		// types, effects and handlers share one namespace per module (they are all `Name`s)
		for name in declares_types(m) {
			list := declared_in[name]
			append(&list, i)
			declared_in[name] = list
		}
	}
	// per module file: its renamed types; per module prefix: the same, for `alias.T`
	own := make(map[int]map[string]string, 8, context.temp_allocator)
	by_prefix := make(map[string]map[string]string, 8, context.temp_allocator)
	collided := make(map[string]bool, 8, context.temp_allocator)
	for name, list in declared_in {
		if len(list) < 2 do continue
		collided[name] = true
		for i in list {
			m := modules[i]
			prefix := c.file_prefix[m.file]
			if prefix == "" do continue // the program's own file keeps plain names
			key := strings.concatenate({strings.trim_suffix(prefix, "."), "::", name})
			o := own[m.file]
			if o == nil do o = make(map[string]string, 4, context.temp_allocator)
			o[name] = key
			own[m.file] = o
			bp := by_prefix[prefix]
			if bp == nil do bp = make(map[string]string, 4, context.temp_allocator)
			bp[name] = key
			by_prefix[prefix] = bp
		}
	}
	effects := make(map[string]bool, 8, context.temp_allocator)
	for m in modules {
		if m.file == 0 do continue
		for item in m.items {
			if ed, ok := item.(^syntax.Effect_Decl); ok {
				key := ed.name
				if o, has := own[m.file]; has {
					if k, renamed := o[ed.name]; renamed do key = k
				}
				effects[key] = true
			}
		}
	}
	// every module may write `alias.T`, so each is visited (cheap: a walk of its syntax)
	for m in modules {
		if m.file == 0 do continue
		r := Renamer{ren = own[m.file], c = c, file = m.file, by_prefix = by_prefix, collided = collided, declares = declares_types(m), effects = effects}
		r_module(&r, m)
	}
}

@(private = "file")
declares_types :: proc(m: ^syntax.Module) -> map[string]bool {
	out := make(map[string]bool, 8, context.temp_allocator)
	for item in m.items {
		#partial switch it in item {
		case ^syntax.Type_Decl:    out[it.name] = true
		case ^syntax.Effect_Decl:  out[it.name] = true
		case ^syntax.Handler_Decl: out[it.name] = true
		}
	}
	return out
}

// Renames the prelude's types that a program also declares. `modules[0]` is the prelude.
shadow_prelude_types :: proc(c: ^Checker, modules: []^syntax.Module) {
	if len(modules) < 2 || modules[0].file != 0 do return
	declared := make(map[string]bool, 16, context.temp_allocator)
	for m in modules[1:] {
		for item in m.items {
			if td, ok := item.(^syntax.Type_Decl); ok do declared[td.name] = true
		}
	}
	ren := make(map[string]string)
	for item in modules[0].items {
		if td, ok := item.(^syntax.Type_Decl); ok && declared[td.name] {
			ren[td.name] = strings.concatenate({td.name, PRELUDE_SUFFIX})
		}
	}
	if len(ren) == 0 do return
	c.prelude_types = ren
	syntax.ensure_bodies(modules[0]) // every body is renamed (and read by the syntactic graph)
	r := Renamer{ren = ren}
	r_module(&r, modules[0])
}

@(private = "file")
r_module :: proc(r: ^Renamer, m: ^syntax.Module) {
	for item in m.items {
		switch it in item {
		case ^syntax.Type_Decl:
			it.name = r_name(r, it.name)
			for &cd in it.ctors do for f in cd.fields do r_type(r, f)
			for &f in it.fields {
				r_type(r, f.ty)
				r_expr(r, f.default)
			}
			for &sg in it.sigs {
				for &p in sg.params do r_type(r, p.ann)
				r_type(r, sg.ret)
				r_row(r, sg.eff)
			}
			r_type(r, it.alias)
		case ^syntax.Fn_Decl:
			r_fn(r, it)
		case ^syntax.Effect_Decl:
			it.name = r_name(r, it.name)
			for &op in it.ops {
				for &p in op.params do r_type(r, p.ann)
				r_type(r, op.ret)
			}
		case ^syntax.Handler_Decl:
			it.name = r_name(r, it.name)
			for &p in it.params do r_type(r, p.ann)
			r_type(r, it.effect)
			for cl in it.clauses do r_clause(r, cl)
			r_expr(r, it.init_expr)
		case ^syntax.Let_S:
			r_let(r, it)
		case ^syntax.Export_Decl, ^syntax.Test_Decl:
		}
	}
}

@(private = "file")
Renamer :: struct {
	ren:       map[string]string, // this module's renamed types
	// module namespaces (nil for the prelude pass)
	c:         ^Checker,
	file:      int,
	by_prefix: map[string]map[string]string,
	collided:  map[string]bool,
	declares:  map[string]bool,
	effects:   map[string]bool, // every effect's identity (renamed or plain), for `alias.Effect`
}

// A type name in an annotation: this module's own (renamed) type, `alias.T` through an import,
// or a bare name that several modules declare (Z0212 when the current file declares none).
@(private = "file")
r_type_name :: proc(r: ^Renamer, name: string, span: Span) -> string {
	if nn, ok := r.ren[name]; ok do return nn
	if r.c == nil do return r_name(r, name)
	if dot := strings.index_byte(name, '.'); dot > 0 && name[0] >= 'a' && name[0] <= 'z' {
		alias, t := name[:dot], name[dot + 1:]
		file_aliases, has_aliases := r.c.aliases[r.file]
		if !has_aliases do return name // no imports here: the checker reports the unknown type
		if prefix, ok := file_aliases[alias]; ok {
			if key, renamed := r.by_prefix[prefix][t]; renamed do return key
			return t // the module's type has the plain name: nothing else declares it
		}
		return name // not an import alias: the checker reports the unknown type
	}
	ambiguous_name(r, name, span, "type")
	return name
}

// A bare name several modules declare, used where the current file declares none: Z0212, with
// a fix per import alias that names one.
@(private = "file")
ambiguous_name :: proc(r: ^Renamer, name: string, span: Span, what: string) {
	if r.c == nil do return
	if r.collided[name] && !r.declares[name] {
		cands := make([dynamic]string, context.temp_allocator)
		fixes := make([dynamic]string, context.temp_allocator)
		for prefix, names in r.by_prefix {
			if _, has := names[name]; !has do continue
			append(&cands, fmt.tprintf("`%s`", display_type_name(strings.concatenate({strings.trim_suffix(prefix, "."), "::", name}, context.temp_allocator))))
			if fa, has := r.c.aliases[r.file]; has {
				for alias, p in fa do if p == prefix do append(&fixes, fmt.tprintf("%s.%s", alias, name))
			}
		}
		saved := r.c.sink.current
		r.c.sink.current = r.file
		slice.sort(cands[:])
		slice.sort(fixes[:])
		r.c.ambiguous_names[strings.clone(name)] = true
		d := err(r.c, "Z0212", span, "%s `%s` is ambiguous: several modules declare it (%s)", what, name, strings.join(cands[:], ", ", context.temp_allocator))
		for f in fixes do diag.with_fix(d, fmt.tprintf("qualify it: `%s`", f), span, f, .Review)
		r.c.sink.current = saved
	}
}

// `alias.T` where `alias` is an import of this file and `T` a capitalized name: the type's
// identity in that module (renamed when several modules declare it, plain otherwise).
@(private = "file")
r_alias_type :: proc(r: ^Renamer, alias, t: string) -> (string, bool) {
	if r.c == nil || len(t) == 0 || t[0] < 'A' || t[0] > 'Z' do return "", false
	fa, has := r.c.aliases[r.file]
	if !has do return "", false
	prefix, isal := fa[alias]
	if !isal do return "", false
	if key, renamed := r.by_prefix[prefix][t]; renamed do return key, true
	return t, true
}

// `T` or `T.member` with T renamed.
@(private = "file")
r_name :: proc(r: ^Renamer, name: string) -> string {
	if nn, ok := r.ren[name]; ok do return nn
	if dot := strings.index_byte(name, '.'); dot > 0 {
		if nn, ok := r.ren[name[:dot]]; ok do return strings.concatenate({nn, name[dot:]})
	}
	return name
}

@(private = "file")
r_type :: proc(r: ^Renamer, t: ^syntax.Type_Expr) {
	if t == nil do return
	switch &v in t.v {
	case syntax.Named_T:
		v.name = r_type_name(r, v.name, t.span)
		for a in v.args do r_type(r, a)
	case syntax.Fun_T:
		for p in v.params do r_type(r, p)
		r_type(r, v.ret)
		r_row(r, v.eff)
	case syntax.Record_T:
		for &f in v.fields {
			r_type(r, f.ty)
			r_expr(r, f.default)
		}
	case syntax.Unit_T, syntax.Var_T:
	}
}

@(private = "file")
r_row :: proc(r: ^Renamer, row: ^syntax.Row_T) {
	if row == nil do return
	for l in row.labels do r_type(r, l)
}

@(private = "file")
r_fn :: proc(r: ^Renamer, fd: ^syntax.Fn_Decl) {
	if fd.owner != "" do fd.owner = r_name(r, fd.owner)
	for &p in fd.params do r_type(r, p.ann)
	r_type(r, fd.ret_ann)
	r_row(r, fd.eff_ann)
	r_expr(r, fd.body)
}

@(private = "file")
r_let :: proc(r: ^Renamer, ls: ^syntax.Let_S) {
	if strings.contains(ls.name, ".") do ls.name = r_name(r, ls.name) // `Bytes.empty = …`
	r_type(r, ls.ann)
	r_expr(r, ls.value)
}

@(private = "file")
r_clause :: proc(r: ^Renamer, cl: ^syntax.Clause) {
	if cl.effect != "" {
		nn := r_effect_name(r, cl.effect)
		if nn == cl.effect do ambiguous_name(r, cl.effect, cl.span, "effect")
		cl.effect = nn
	}
	for &p in cl.params do r_type(r, p.ann)
	for p in cl.pats do r_pat(r, p)
	r_expr(r, cl.body)
}

@(private = "file")
r_pat :: proc(r: ^Renamer, p: ^syntax.Pattern) {
	if p == nil do return
	#partial switch &v in p.v {
	case syntax.Ctor_P:
		// `net.Error.Timeout(ms)` (the parser keeps the alias in the name)
		if len(v.name) > 0 && v.name[0] >= 'a' && v.name[0] <= 'z' {
			if d1 := strings.index_byte(v.name, '.'); d1 > 0 {
				rest := v.name[d1 + 1:]
				if d2 := strings.index_byte(rest, '.'); d2 > 0 {
					if key, ok := r_alias_type(r, v.name[:d1], rest[:d2]); ok do v.name = strings.concatenate({key, rest[d2:]})
				}
			}
		} else do v.name = r_name(r, v.name)
		for a in v.args do r_pat(r, a)
	case syntax.Record_P:
		for f in v.fields do r_pat(r, f.pat)
	case syntax.List_P:
		for x in v.elems do r_pat(r, x)
		r_pat(r, v.rest)
	case syntax.Or_P:
		for a in v.alts do r_pat(r, a)
	}
}

@(private = "file")
r_expr :: proc(r: ^Renamer, e: ^syntax.Expr) {
	if e == nil do return
	switch &v in e.v {
	case syntax.Ident_E:
		nn := r_name(r, v.name) // `Response.ofText`, `NetError.TimedOut` (qualified)
		if nn == v.name && len(v.name) > 0 && v.name[0] >= 'A' && v.name[0] <= 'Z' do ambiguous_name(r, v.name, e.span, "name")
		v.name = nn
	case syntax.Int_E, syntax.Float_E, syntax.Str_E, syntax.Bool_E, syntax.Unit_E, syntax.Hole_E:
	case syntax.Interp_E:
		for x in v.parts do r_expr(r, x)
	case syntax.List_E:
		for x in v.elems do r_expr(r, x)
	case syntax.Record_E:
		r_expr(r, v.spread)
		for f in v.fields do r_expr(r, f.value)
	case syntax.Field_E:
		// `net.Error.Timeout`, `net.Error.describe`: a member of an imported module's type,
		// through its alias, by the type's identity (`net::Error.Timeout` when renamed)
		if inner, isf := v.object.v.(syntax.Field_E); isf && len(v.name) > 0 {
			if id, isid := inner.object.v.(syntax.Ident_E); isid {
				if key, ok := r_alias_type(r, id.name, inner.name); ok {
					if _, is_eff := r.effects[key]; is_eff {
						v.object.v = syntax.Ident_E{name = key} // `net.Log.line(x)`: an operation
					} else {
						e.v = syntax.Ident_E{name = strings.concatenate({key, ".", v.name})}
					}
					return
				}
			}
		}
		if id, isid := v.object.v.(syntax.Ident_E); isid {
			if dot := strings.index_byte(v.name, '.'); dot > 0 {
				if key, ok := r_alias_type(r, id.name, v.name[:dot]); ok {
					if _, is_eff := r.effects[key]; !is_eff {
						e.v = syntax.Ident_E{name = strings.concatenate({key, v.name[dot:]})}
						return
					}
				}
			}
		}
		// `net.Log` (an import alias, then a capitalized name): that module's effect, handler or
		// type, by its identity (`net::Log` when renamed)
		if id, isid := v.object.v.(syntax.Ident_E); isid && r.c != nil && len(v.name) > 0 && v.name[0] >= 'A' && v.name[0] <= 'Z' {
			if fa, has := r.c.aliases[r.file]; has {
				if prefix, isal := fa[id.name]; isal {
					target := v.name
					if key, renamed := r.by_prefix[prefix][v.name]; renamed do target = key
					if _, is_eff := r.effects[target]; is_eff {
						e.v = syntax.Ident_E{name = target}
						return
					}
				}
			}
		}
		r_expr(r, v.object) // `Response.ofText(…)`: the object is the type's name
	case syntax.Index_E:
		r_expr(r, v.object)
		r_expr(r, v.index)
	case syntax.Call_E:
		r_expr(r, v.callee)
		for a in v.args do r_expr(r, a)
	case syntax.Lambda_E:
		for &p in v.params do r_type(r, p.ann)
		r_expr(r, v.body)
	case syntax.Binary_E:
		r_expr(r, v.lhs)
		r_expr(r, v.rhs)
	case syntax.Unary_E:
		r_expr(r, v.operand)
	case syntax.If_E:
		r_expr(r, v.cond)
		r_expr(r, v.then_b)
		r_expr(r, v.else_b)
	case syntax.Match_E:
		r_expr(r, v.scrutinee)
		for &a in v.arms {
			r_pat(r, a.pat)
			r_expr(r, a.guard)
			r_expr(r, a.body)
		}
	case syntax.Block_E:
		for st in v.stmts {
			switch x in st {
			case ^syntax.Expr:    r_expr(r, x)
			case ^syntax.Let_S:   r_let(r, x)
			case ^syntax.Fn_Decl: r_fn(r, x)
			}
		}
	case syntax.Handle_E:
		r_expr(r, v.body)
		for &item in v.items {
			switch &it in item {
			case ^syntax.Clause:      r_clause(r, it)
			case syntax.Handler_Ref:
				it.name = r_effect_name(r, it.name)
				for a in it.args do r_expr(r, a)
			case syntax.Handler_Val:  r_expr(r, it.value)
			}
		}
	}
}

// An effect or handler name where one is expected (a clause's `fn Log.info`, `with Quiet`):
// this module's own renamed one, `alias.Name` through an import, else unchanged.
@(private = "file")
r_effect_name :: proc(r: ^Renamer, name: string) -> string {
	if nn, ok := r.ren[name]; ok do return nn
	if r.c == nil do return name
	if dot := strings.index_byte(name, '.'); dot > 0 && name[0] >= 'a' && name[0] <= 'z' {
		alias, t := name[:dot], name[dot + 1:]
		if fa, ok := r.c.aliases[r.file]; ok {
			if prefix, isal := fa[alias]; isal {
				if key, renamed := r.by_prefix[prefix][t]; renamed do return key
				return t
			}
		}
	}
	return name
}
