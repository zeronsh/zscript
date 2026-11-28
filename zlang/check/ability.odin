package check

import "../diag"
import "../syntax"
import "core:fmt"
import "core:strings"

// Abilities (spec §3.8). An ability is a `type` whose body is method signatures:
//
//     type Shape
//         fn area(self) -> Float
//     end
//
// A type implements it with ordinary methods (`fn Circle.area(c) ... end`). A method call on
// a receiver whose type is not known yet (`s.area()` in a generic function) becomes a
// *constraint* on that type variable: it is generalized with the function (`zl sig` shows
// `where a: Shape`), copied at every instantiation, and checked once the type is concrete.
// At run time the call dispatches on the value's type, which a variant or built-in value
// carries. A structural record carries none, so records can't implement abilities.

Ability_Info :: struct {
	decl:  ^syntax.Type_Decl,
	file:  int,
	sigs:  map[string]Type_Id, // method → generalized function type; its `self` is `self_vars`
	selfs: map[string]Type_Id, // method → the generic variable standing for `self`
}

Constraint :: struct {
	ty:      Type_Id,
	ability: string,
	span:    Span,
	file:    int,
	decl:    string, // the top-level declaration being inferred when it arose
	why:     string, // for `$Unrestricted`: what the code does with the value
}

Fn_Constraint :: struct {
	var:     Type_Id, // a generic variable of the function's type
	ability: string,
	why:     string,
}

// Gives every ability's methods their types (after all types are registered).
resolve_abilities :: proc(c: ^Checker) {
	s := &c.s
	for name, &ai in c.abilities {
		c.cur_file = ai.file
		c.sink.current = ai.file
		saved := c.level
		c.level = 1
		ai.sigs = make(map[string]Type_Id)
		ai.selfs = make(map[string]Type_Id)
		for sig in ai.decl.sigs {
			tvars := make(map[string]Type_Id, 4, context.temp_allocator)
			self := new_var(s, c.level)
			ps := make([]Type_Id, len(sig.params))
			for p, i in sig.params {
				if i == 0 {
					ps[i] = self
					continue
				}
				if p.ann == nil {
					d := err(c, "Z0437", p.span, "ability methods declare their parameter types: `%s: Type`", p.name)
					_ = d
					ps[i] = s.t_error
					continue
				}
				ps[i] = type_from_ann(c, p.ann, &tvars)
			}
			ret := s.t_unit
			if sig.ret != nil do ret = type_from_ann(c, sig.ret, &tvars)
			eff := s.t_empty_row
			if sig.eff != nil do eff = row_from_ann(c, sig.eff, &tvars)
			t := fun(s, ps, ret, eff)
			generalize(s, t, 0)
			ai.sigs[sig.name] = t
			ai.selfs[sig.name] = self
		}
		c.level = saved
		_ = name
	}
}

// `x.m(args)` where `x`'s type is still a variable and `m` is an ability method.
@(private)
infer_ability_call :: proc(c: ^Checker, e: ^syntax.Expr, v: ^syntax.Call_E, f: ^syntax.Field_E, ot: Type_Id, ability: string) -> Type_Id {
	s := &c.s
	ai := c.abilities[ability]
	sig := ai.sigs[f.name]
	m := make(map[Type_Id]Type_Id, 4, context.temp_allocator)
	m[ai.selfs[f.name]] = ot
	t := inst_rec(s, sig, c.level, &m)
	fn := node(s, t)
	obj := f.object
	inject_at(&v.args, 0, obj)
	v.injected = true
	v.kind = .Ability
	v.target = f.name
	rest := v.args[1:]
	if len(fn.args) - 1 != len(rest) {
		err(c, "Z0303", e.span, "`.%s` takes %d argument(s), but %d were given", f.name, len(fn.args) - 1, len(rest))
		for a in rest do infer(c, a)
	} else {
		for a, i in rest {
			at := infer(c, a, fn.args[i + 1])
			expect_type(c, at, fn.args[i + 1], a.span, fmt.tprintf("argument %d of `.%s`", i + 1, f.name))
		}
	}
	require_row(c, fn.b, e.span, fmt.tprintf("the effects of `%s.%s`", ability, f.name))
	append(&c.constraints, Constraint{ty = ot, ability = ability, span = f.name_span, file = c.cur_file, decl = c.cur_decl})
	return fn.a
}

// Instantiates a top-level function's type, carrying its ability constraints to the new
// type variables (they are checked where the types become known).
instantiate_global :: proc(c: ^Checker, key: string, ty: Type_Id, span: Span) -> Type_Id {
	if key in c.skipped do c.lazy_miss = true // not inferred (register 161): check again with everything
	cs, has := c.fn_constraints[key]
	if !has do return instantiate(&c.s, ty, c.level)
	m := make(map[Type_Id]Type_Id, 8, context.temp_allocator)
	t := inst_rec(&c.s, ty, c.level, &m)
	for fc in cs {
		if nv, ok := m[fc.var]; ok {
			why := fc.why
			if fc.ability == UNRESTRICTED {
				// A chain (`Ref.get` → `ref_get` → …) names the function called and the one
				// that keeps the value: "`Ref.get` (through `ref_get`) would copy or keep it".
				inner, rest := fc.why, ""
				if strings.has_prefix(inner, "`") {
					if e := strings.index_byte(inner[1:], '`'); e >= 0 {
						inner, rest = inner[:e + 2], inner[e + 2:]
						if strings.has_prefix(rest, " (through ") {
							// name only the direct callee, not the whole chain
							rest = rest[strings.index(rest, ")") + 1:]
						}
					}
				}
				why = rest != "" ? fmt.tprintf("`%s` (through %s)%s", key, inner, rest) : fmt.tprintf("`%s` %s", key, fc.why)
			}
			append(&c.constraints, Constraint{ty = nv, ability = fc.ability, span = span, file = c.cur_file, decl = c.cur_decl, why = why})
		}
	}
	return t
}

// After an SCC is generalized: concrete types must implement their abilities; generic ones
// become constraints of the declaration that raised them.
solve_constraints :: proc(c: ^Checker, from: int) {
	s := &c.s
	for i in from ..< len(c.constraints) {
		k := c.constraints[i]
		c.sink.current = k.file
		if k.ability == UNRESTRICTED {
			solve_unrestricted(c, k)
			continue
		}
		r := resolve(s, k.ty)
		nd := s.nodes[r]
		#partial switch nd.kind {
		case .Error:
		case .Con:
			if strings.has_prefix(k.ability, "+") {
				check_arith(c, nd.name, k.ability[1:], k.span)
				continue
			}
			check_implements(c, nd.name, k.ability, k.span)
		case .Var:
			if strings.has_prefix(k.ability, "+") && nd.level != GENERIC {
				// arithmetic on a type nothing else determines: `Int`, as everywhere
				unify(s, r, s.t_int)
				continue
			}
			if nd.level == GENERIC && k.decl != "" {
				list := c.fn_constraints[k.decl]
				dup := false
				for fc in list do if resolve(s, fc.var) == r && fc.ability == k.ability do dup = true
				if !dup do append(&list, Fn_Constraint{var = r, ability = k.ability})
				c.fn_constraints[k.decl] = list
			} else {
				d := err(c, "Z0439", k.span, "the type here is never determined, so it is unknown which `%s` implementation to use", k.ability)
				diag.with_help(d, "annotate the value's type where it is introduced")
			}
		case .Record, .Fun:
			n: Namer
			d := err(c, "Z0438", k.span, "`%s` can't implement the ability `%s`: only variant and built-in types can", type_string(s, r, &n), k.ability)
			diag.with_help(d, "records are structural, so a record value doesn't know which named type it is; wrap it in a variant: `type Box Box(...) end`")
		}
	}
}

@(private)
check_implements :: proc(c: ^Checker, type_name, ability: string, span: Span) {
	s := &c.s
	ai := c.abilities[ability]
	missing := make([dynamic]string, context.temp_allocator)
	for sig in ai.decl.sigs {
		key := fmt.tprintf("%s.%s", type_name, sig.name)
		g, ok := c.globals[key]
		if !ok || g.kind != .Fn {
			append(&missing, sig.name)
			continue
		}
		if key in c.skipped do c.lazy_miss = true
		// the implementation must have the ability's type for this `self`
		m := make(map[Type_Id]Type_Id, 4, context.temp_allocator)
		m[ai.selfs[sig.name]] = owner_type(c, type_name)
		want := inst_rec(s, ai.sigs[sig.name], c.level, &m)
		got := instantiate(s, g.ty, c.level)
		if !unify(s, got, want) {
			n: Namer
			d := err(c, "Z0438", span, "`%s` implements `%s.%s` with type `%s`, but the ability declares `%s`", type_name, ability, sig.name, type_string(s, g.ty, &n), type_string(s, ai.sigs[sig.name], &n))
			_ = d
		}
	}
	if len(missing) > 0 {
		d := err(c, "Z0438", span, "`%s` does not implement the ability `%s`: missing %s", type_name, ability, strings.join(missing[:], ", ", context.temp_allocator))
		b := strings.builder_make(context.temp_allocator)
		for name in missing do fmt.sbprintf(&b, "fn %s.%s(self) ... end ", type_name, name)
		diag.with_help(d, "add %s", strings.to_string(b))
	}
}

// ` where a: Shape, b: Hash` for a function's signature.
constraint_suffix :: proc(c: ^Checker, key: string, n: ^Namer) -> string {
	cs, has := c.fn_constraints[key]
	if !has || len(cs) == 0 do return ""
	b := strings.builder_make(context.temp_allocator)
	shown := 0
	for fc in cs {
		if strings.has_prefix(fc.ability, "$") do continue // hidden: linearity (§5.5) shows only in errors
		strings.write_string(&b, shown == 0 ? " where " : ", ")
		shown += 1
		fmt.sbprintf(&b, "%s: %s", type_string(&c.s, fc.var, n), ability_display(fc.ability))
	}
	return strings.to_string(b)
}

// How an ability shows in signatures: arithmetic's pseudo-abilities as `Add`, `Sub`, ….
ability_display :: proc(name: string) -> string {
	switch name {
	case "+add": return "Add"
	case "+sub": return "Sub"
	case "+mul": return "Mul"
	case "+div": return "Div"
	case "+rem": return "Rem"
	case "+neg": return "Neg"
	}
	return name
}
