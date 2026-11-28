package check

import "../diag"
import "../syntax"
import "../native"
import "core:fmt"
import "core:strconv"
import "core:slice"
import "core:strings"

Span :: diag.Span

Global_Kind :: enum u8 {
	Fn,
	Val,
	Builtin,
}

Global :: struct {
	kind:    Global_Kind,
	fn_decl: ^syntax.Fn_Decl,
	val:     ^syntax.Let_S,
	ty:      Type_Id,
	done:    bool,
	file:    int,
}

// A constructor's identity is its key `Type.Ctor` (spec §3.4): two types may each declare
// `Timeout`. `name` is the bare name written in source.
Ctor_Info :: struct {
	key:       string,
	name:      string,
	type_name: string,
	file:      int,
	tag:       int,
	arity:     int,
	scheme:    Type_Id, // Fun(fields) -> T, or T when nullary
}

Type_Info :: struct {
	decl:      ^syntax.Type_Decl,
	nparams:   int,
	ctors:     [dynamic]string,
	is_record: bool,
	is_alias:  bool,      // `type X = T`; `record` holds T
	params:    []Type_Id, // generic vars
	record:    Type_Id,   // record alias body (uses params)
	file:      int,       // the declaring file
}

Op_Info :: struct {
	name:   string,
	params: []Type_Id, // reference the effect's generic param vars
	ret:    Type_Id,
	never:  bool,      // declared `-> Never`: abortive
}

Effect_Info :: struct {
	decl:       ^syntax.Effect_Decl,
	param_vars: []Type_Id,
	ops:        map[string]Op_Info,
	op_order:   [dynamic]string,
}

Handler_Info :: struct {
	fail_heads: map[string]bool,
	fail_types: map[string]Type_Id,
	fail_all:   bool,
	fail_ctors: map[string]map[string]bool,
	decl:      ^syntax.Handler_Decl,
	scheme:    Type_Id, // Con("$handler", [$args, in, out, needs, $params])
	done:      bool,
	has_value: bool,
	file:      int,
}

Local :: struct {
	name:      string,
	ty:        Type_Id,
	is_scheme: bool,
	used:      bool,
	is_param:  bool,
	is_resume: bool,
	fn_param:  bool, // an unannotated parameter of a `fn` declaration (latent effects need a type)
	span:      Span,
}

Num_Kind :: enum u8 {
	Num,    // Int or Float
	Ord,    // Int, Float or String
	Concat, // String or List<_>
	Lit,    // an integer literal: Int, or Float where the context needs one (`total = 0` … `total + 2.5`)
}

Num_C :: struct {
	ty:   Type_Id,
	span: Span,
	kind: Num_Kind,
	file: int,
	expr: ^syntax.Expr, // .Num: the arithmetic expression (an operator method may replace it)
	decl: string,       // the declaration being inferred (generic arithmetic constrains it)
}

Ambiguous :: struct {
	receiver: Type_Id,
	name:     string,
	span_lo:  u32,
}

// A format spec written in an interpolation (`"{x:.2}"`), checked once the value's type is
// known (spec §2.8).
Format_Check :: struct {
	ty:   Type_Id,
	spec: string,
	span: Span,
	file: int,
	value: Span, // the formatted expression
}

check_formats :: proc(c: ^Checker, from: int) {
	for i in from ..< len(c.format_checks) {
		fc := c.format_checks[i]
		c.sink.current = fc.file
		sp, perr := native.parse_spec(fc.spec)
		if perr != "" {
			d := err(c, "Z0127", fc.span, "invalid format specification `%s`: %s", fc.spec, perr)
			diag.with_help(d, "a spec is [[fill]align][+][0][width][.precision][kind]: `{x:.2}`, `{n:>8}`, `{id:08x}`")
			// Python's `f` (fixed point), `d` (integer) and `s` (string) are what Zlang does
			// without a kind: `{x:.2f}` is `{x:.2}`
			n := len(fc.spec)
			if n > 0 && strings.index_byte("fFds", fc.spec[n - 1]) >= 0 {
				if _, e2 := native.parse_spec(fc.spec[:n - 1]); e2 == "" {
					diag.with_fix(d, fmt.tprintf("write `%s`", fc.spec[:n - 1]), fc.span, fc.spec[:n - 1], .Machine)
				}
			}
			continue
		}
		class := native.Value_Class.Other
		n := node(&c.s, fc.ty)
		if n.kind == .Con {
			switch n.name {
			case "Int":    class = .Int
			case "Float":  class = .Float
			case "String": class = .String
			}
		}
		if why := native.check_spec(sp, class); why != "" {
			d := err(c, "Z0127", fc.span, "`%s` can't format a `%s`: %s", fc.spec, type_string(&c.s, fc.ty), why)
			if class == .Int && strings.contains(fc.spec, ".") {
				// decimal places of a whole number: convert it (and note that `/` on two
				// `Int`s has already dropped the fraction)
				src := c.sink.sources[fc.file].text
				if int(fc.value.hi) <= len(src) && fc.value.lo < fc.value.hi {
					txt := src[fc.value.lo:fc.value.hi]
					simple := true
					for ch in txt do if !(ch == '_' || ch == '.' || (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9')) do simple = false
					repl := simple ? fmt.tprintf("%s.toFloat()", txt) : fmt.tprintf("(%s).toFloat()", txt)
					diag.with_help(d, "`/` on two `Int`s keeps only the whole part, so convert before dividing to keep the fraction: `a.toFloat() / b.toFloat()`")
					diag.with_fix(d, fmt.tprintf("format `%s`", repl), fc.value, repl, .Review)
				}
			}
		}
	}
	resize(&c.format_checks, from)
}

Hole_Info :: struct {
	span:       Span,
	name:       string,
	ty:         Type_Id,
	eff:        Type_Id,
	in_scope:   [dynamic]Local,
	file:       int,
	clause:     string, // inside a plain operation clause: `Effect.op` (its value returns there)
	decl:       string, // the declaration it is in (not offered as a candidate for itself)
}

Checker :: struct {
	plain_clause: string, // inferring a plain operation clause's body: `Effect.op`
	in_default:   string, // inferring the default of this record field (`Settings.fontSize`)
	abilities:      map[string]Ability_Info,
	ability_methods: map[string]string, // method name → its ability
	constraints:    [dynamic]Constraint,
	fn_constraints: map[string][dynamic]Fn_Constraint, // generalized: `where a: Shape`
	cur_decl:       string, // the top-level declaration being inferred
	skipped:        map[string]bool, // prelude declarations the program can't reach: not inferred (register 161)
	lazy_miss:      bool,            // inference needed a skipped one: the driver checks again, inferring all
	native_files:   map[int]bool, // native libraries' descriptors: their types are opaque elsewhere
	in_union_ann: bool,   // reading a member of `Fail<...>`, where `T[A | B]` sets are allowed
	rec_fields:   [dynamic]string, // exhaustiveness: the field universe of the current match
	or_alt:       bool, // checking a later alternative of an or-pattern: its binders reuse the first's
	refine:       string, // a match arm's pattern may rebind this name (the scrutinee's) once
	discarding:   map[^syntax.Expr]bool, // block bodies whose value their callee drops (mark_discarding)
	latent_now:   []string, // the latent effect labels of the block being inferred
	modules:      []^syntax.Module,
	s:            Store,
	sink:         ^diag.Sink,
	level:        u32,
	globals:      map[string]Global,
	types:        map[string]Type_Info,
	ctors:        map[string]Ctor_Info,          // by key `Type.Ctor`
	ctor_names:   map[string][dynamic]string,    // bare name → keys
	// linearity (linear.odin)
	kind_sums:         map[string]Kind_Sum,
	sinks:             map[string][]bool, // fn key → which parameters it moves
	closed_intros:     map[rawptr]bool,   // owners whose closes were inserted
	resource_captures: [dynamic]Resource_Capture,
	prelude_types:     map[string]string, // prelude types a program shadows → their renamed keys (shadow.odin)
	dep_order:         map[string]int,    // declaration key → its component's place in dependency order (callees first)
	embedded:          map[^syntax.Expr]bool, // `embed(...)` arguments already replaced by the file's bytes
	linear_rewrote:    bool,
	// a `$cast` (`n as f64`) whose operand's type waits on an ambiguous method call: the pass
	// types it as the target and leaves it, and a further pass rewrites it (cast_final: even if
	// the operand is still unknown)
	cast_waiting: bool,
	cast_final:   bool,
	format_checks:     [dynamic]Format_Check,
	derive_requests:   [dynamic]Derive_Request,
	prelude_shadowed:  map[string]string,
	owned_fns:         map[string][dynamic]string, // name → owners of every `T.name`, methods and static functions // name → key of the prelude declaration a program shadows
	effects:      map[string]Effect_Info,
	handlers:     map[string]Handler_Info,
	ambiguous_names: map[string]bool, // bare names reported as ambiguous between modules (Z0212)
	multi_effects: map[string]bool, // effects some handler may resume more than once (multishot.odin)
	multi_done:    bool,
	multi_reported: map[string]bool,
	methods:      map[string][dynamic]string, // method name → owner type names
	locals:       [dynamic]Local,
	eff:          Type_Id,
	num_cs:       [dynamic]Num_C,
	holes:        [dynamic]Hole_Info,
	tests:        [dynamic]^syntax.Test_Decl,
	root_effects: []string,
	user_file:    int,
	cur_file:     int,
	pending_members: [dynamic]Pending_Member,
	syntax_broken: map[int]bool, // files with lexer/parser errors
	file_prefix:  map[int]string,            // file → key prefix of its fns and values ("" for the main file)
	aliases:      map[int]map[string]string, // file → import alias → module prefix
	exports:      map[string]map[string]bool, // module prefix → exported names (absent = everything)
	ambiguous:    [dynamic]Ambiguous,
	method_hints: map[u32]string, // span of `.name` → owner type, learned by an earlier pass
	modes:        map[string][]bool,          // fn key → which params are first-class
	needs_first:  map[string]map[string]Needs, // fn/handler key → capabilities its stored callbacks capture
}

SPAWN_EFFECT :: "Spawn"

ROOT_EFFECTS := []string{"Console", "Stderr", "Stdin", "Clock", "Async", "Spawn", "Fs", "Env", "UiCells", "Process", "Signal", "Net", "Eval", "Random", "Debug"}

// Root effects that `zl run` grants only when named in `--allow` (spec §20.2): new authority
// over the machine, not over the program's own streams and files.
NAMED_GRANTS := []string{"Process", "Net", "Signal", "Native"}

// ---------------------------------------------------------------- errors

@(private)
err :: proc(c: ^Checker, code: string, span: Span, format: string, args: ..any) -> ^diag.Diagnostic {
	return diag.error(c.sink, code, span, format, ..args)
}

// An error reported where the checker then rewrites the code it is about (`n.times` into a
// range loop, `append(xs, x)` into `xs.push(x)`): when the component is inferred again, the
// rewritten code no longer produces it, so it outlives the discarded pass (infer_scc).
rerr :: proc(c: ^Checker, code: string, span: Span, format: string, args: ..any) -> ^diag.Diagnostic {
	d := diag.error(c.sink, code, span, format, ..args)
	d.sticky = true
	return d
}

// Unifies `got` with `want`; on failure reports a mismatch at `span` and returns false.
expect_type :: proc(c: ^Checker, got, want: Type_Id, span: Span, what: string) -> bool {
	if unify(&c.s, got, want) do return true
	n: Namer
	ws := type_string(&c.s, want, &n)
	gs := type_string(&c.s, got, &n)
	d := err(c, "Z0301", span, "type mismatch in %s: expected `%s`, found `%s`", what, ws, gs)
	add_mismatch_help(c, d, got, want)
	g, w := node(&c.s, got), node(&c.s, want)
	if g.kind == .Con && g.name == "Int" && w.kind == .Con && w.name == "Duration" {
		// `Async.timeout(100, …)`: a duration carries its unit, and a bare number's unit is a
		// guess (JavaScript's timers count milliseconds, Python's `sleep` seconds)
		diag.with_help(d, "a `Duration` says its unit: `Duration.ms(n)`, `Duration.seconds(n)`, or `n.ms()`, `n.seconds()`")
		src := c.sink.sources[c.sink.current].text
		if int(span.hi) <= len(src) && span.lo < span.hi {
			txt := src[span.lo:span.hi]
			if _, isnum := strconv.parse_int(strings.trim_space(txt)); isnum {
				diag.with_fix(d, fmt.tprintf("milliseconds: `Duration.ms(%s)`", txt), span, fmt.tprintf("Duration.ms(%s)", txt), .Review)
				diag.with_fix(d, fmt.tprintf("seconds: `Duration.seconds(%s)`", txt), span, fmt.tprintf("Duration.seconds(%s)", txt), .Review)
			}
		}
	}
	return false
}

@(private)
add_mismatch_help :: proc(c: ^Checker, d: ^diag.Diagnostic, got, want: Type_Id) {
	g := node(&c.s, got)
	w := node(&c.s, want)
	if g.kind == .Con && w.kind == .Con && g.name == w.name && len(g.args) == len(w.args) && len(g.args) > 0 {
		// `Option<A>` against `Option<B>`: the help is about the first argument that differs
		for i in 0 ..< len(g.args) {
			n: Namer
			if type_string(&c.s, g.args[i], &n) != type_string(&c.s, w.args[i], &n) {
				add_mismatch_help(c, d, g.args[i], w.args[i])
				return
			}
		}
	}
	if g.kind == .Con && w.kind == .Con {
		if (g.name == "Int" && w.name == "Float") || (g.name == "Float" && w.name == "Int") {
			diag.with_help(d, "numbers never convert implicitly: use `n.toFloat()` or `x.toInt()`")
		} else if w.name == "String" && g.name != "String" {
			diag.with_help(d, "convert values to text with `show(x)` or interpolation: \"{x}\"")
		} else if w.name == "Option" && g.name != "Option" {
			diag.with_help(d, "wrap the value: `Some(x)`")
		} else if g.name == "Option" && w.name != "Option" {
			diag.with_help(d, "unwrap the Option with `match x with Some(v) then ... None then ... end` or `x.unwrapOr(default)`")
		}
	}
	if w.kind == .Con && w.name == "Unit" && g.kind != .Var {
		diag.with_help(d, "this place expects `()`: end the block with `()` to discard the value, or, if it is an `if` without `else`, add the `else` branch")
	}
	if g.kind == .Fun && w.kind != .Fun && w.kind != .Var {
		diag.with_help(d, "did you forget to call the function? add `()`")
	}
	if g.kind == .Record && w.kind == .Record {
		// which fields differ, and whether the declared type's defaults would close the gap
		have := row_labels(&c.s, g.a)
		need := row_labels(&c.s, w.a)
		missing := make([dynamic]string, context.temp_allocator)
		for f in need do if !slice.contains(have[:], f) do append(&missing, f)
		extra := make([dynamic]string, context.temp_allocator)
		// a wanted row that is open (`{ price: Int | e }`) takes any other fields
		tail := resolve(&c.s, w.a)
		for c.s.nodes[tail].kind == .Row_Ext do tail = resolve(&c.s, c.s.nodes[tail].b)
		if c.s.nodes[tail].kind != .Var {
			for f in have do if !slice.contains(need[:], f) do append(&extra, f)
		}
		if len(missing) == 0 && len(extra) == 0 {
			// same fields: name the first whose type differs
			for f in need {
				gt, _ := row_find(&c.s, g.a, f)
				wt, _ := row_find(&c.s, w.a, f)
				n: Namer
				gs, ws := type_string(&c.s, gt, &n), type_string(&c.s, wt, &n)
				gk, wk := node(&c.s, gt).kind, node(&c.s, wt).kind
				if gs == ws || gk == .Var || wk == .Var || gk == .Error || wk == .Error do continue
				diag.with_note(d, "field `%s`: expected `%s`, found `%s`", f, ws, gs)
				gn, wn := node(&c.s, gt), node(&c.s, wt)
				if gn.kind == .Con && gn.name == "Option" && !(wn.kind == .Con && wn.name == "Option") {
					diag.with_help(d, "`%s` is an `Option` here: take its value with `match`, `.unwrapOr(default)`, or `.unwrap()` when it must be there", f)
				}
				break
			}
		}
		name := ""
		for al in c.s.aliases do if types_equal(&c.s, want, al.ty) do name = al.name
		all_defaulted := len(missing) > 0 && len(extra) == 0
		if ti, ok := c.types[name]; ok && ti.decl != nil && all_defaulted {
			// the block form keeps fields on the declaration; `type T = { ... }` on its record
			fields := ti.decl.fields[:]
			if len(fields) == 0 && ti.decl.alias != nil {
				if rt, isr := ti.decl.alias.v.(syntax.Record_T); isr do fields = rt.fields[:]
			}
			for m in missing {
				has_default := false
				for f in fields do if f.name == m && f.default != nil do has_default = true
				if !has_default do all_defaulted = false
			}
		} else {
			all_defaulted = false
		}
		if all_defaulted {
			diag.with_help(d, "`%s` has defaults for `%s`: build the value as a `%s` where it is made (`%s({{ ... }})`, or annotate it: `x: %s = {{ ... }}`)", display_type_name(name), strings.join(missing[:], "`, `", context.temp_allocator), display_type_name(name), display_type_name(name), display_type_name(name))
		} else if len(missing) > 0 {
			diag.with_help(d, "the record lacks `%s`", strings.join(missing[:], "`, `", context.temp_allocator))
		} else if len(extra) > 0 {
			diag.with_help(d, "the record has fields the type doesn't: `%s`", strings.join(extra[:], "`, `", context.temp_allocator))
		}
	}
}

// ---------------------------------------------------------------- scopes

@(private)
push_scope :: proc(c: ^Checker) -> int {return len(c.locals)}

@(private)
pop_scope :: proc(c: ^Checker, mark: int) {
	for i in mark ..< len(c.locals) {
		l := c.locals[i]
		// in a file with syntax errors, "unused" is usually a recovery artifact: stay quiet
		if c.syntax_broken[c.cur_file] do continue
		if !l.used && !l.is_param && !l.is_resume && len(l.name) > 0 && l.name[0] != '_' && l.name[0] != '$' {
			d := err(c, "Z0205", l.span, "unused variable `%s`", l.name)
			diag.with_help(d, "remove it, or rename it to `_%s` to discard the value on purpose", l.name)
			diag.with_fix(d, "prefix with `_`", l.span, fmt.tprintf("_%s", l.name), .Review)
		}
	}
	resize(&c.locals, mark)
}

@(private)
lookup_local :: proc(c: ^Checker, name: string) -> ^Local {
	for i := len(c.locals) - 1; i >= 0; i -= 1 {
		if c.locals[i].name == name do return &c.locals[i]
	}
	return nil
}

@(private)
declare_local :: proc(c: ^Checker, name: string, ty: Type_Id, span: Span, is_param := false) -> ^Local {
	if name == "_" do return nil
	if name == c.refine && c.refine != "" {
		// `match m with Some(m) then`: the arm's `m` is what `m` held (refinement, spec §2.3)
		c.refine = ""
	} else if prev := lookup_local(c, name); prev != nil && name[0] != '$' {
		d := err(c, "Z0204", span, "`%s` is already defined in this scope; Zlang does not allow shadowing", name)
		diag.with_label(d, prev.span, "previous definition")
		diag.with_help(d, "pick a different name; to update the existing variable from a block, write `%s = ...` without redeclaring it in a pattern or parameter", name)
	}
	append(&c.locals, Local{name = name, ty = ty, span = span, is_param = is_param})
	return &c.locals[len(c.locals) - 1]
}

// ---------------------------------------------------------------- type annotations

type_from_ann :: proc(c: ^Checker, te: ^syntax.Type_Expr, tvars: ^map[string]Type_Id) -> Type_Id {
	s := &c.s
	switch t in te.v {
	case syntax.Unit_T:
		return s.t_unit
	case syntax.Var_T:
		if v, ok := tvars[t.name]; ok do return v
		v := new_var(s, c.level)
		tvars[t.name] = v
		return v
	case syntax.Record_T:
		row := s.t_empty_row
		for i := len(t.fields) - 1; i >= 0; i -= 1 {
			row = row_ext(s, t.fields[i].name, type_from_ann(c, t.fields[i].ty, tvars), row)
		}
		return record(s, row)
	case syntax.Fun_T:
		ps := make([]Type_Id, len(t.params))
		for p, i in t.params do ps[i] = type_from_ann(c, p, tvars)
		ret := type_from_ann(c, t.ret, tvars)
		eff := s.t_empty_row
		if t.eff != nil do eff = row_from_ann(c, t.eff, tvars)
		return fun(s, ps, ret, eff)
	case syntax.Named_T:
		if len(t.ctors) > 0 && !c.in_union_ann {
			d := err(c, "Z0436", te.span, "a constructor set (`%s[...]`) restricts the errors in `Fail<...>`; a value's type is always the whole `%s`", t.name, t.name)
			_ = d
		}
		if len(t.args) == 0 {
			if v, ok := tvars[t.name]; ok do return v // declared type parameter (`type Option<T>`)
		}
		args := make([]Type_Id, len(t.args))
		for a, i in t.args do args[i] = type_from_ann(c, a, tvars)
		switch t.name {
		case "Int", "Float", "Bool", "String", "Unit":
			if len(args) > 0 do err(c, "Z0207", te.span, "`%s` takes no type arguments", t.name)
			return con(s, t.name)
		case "Never":
			return new_var(s, c.level)
		case "Error", "Scope":
			// a program's own `type Error` is its type (the built-in is for the prelude's
			// signatures and clauses, which keep it)
			if _, declared := c.types[t.name]; declared && c.cur_file != 0 do break
			// `Error<e>`: a caught error of union `e` (only `show` and `fail` apply);
			// `Scope<e>`: a supervision scope whose fibers may fail with `e`
			if len(t.args) > 0 do return con(s, t.name, union_of_anns(c, t.args[:], tvars))
			return con(s, t.name, new_var(s, c.level, true))
		case "Fiber", "Channel":
			if len(args) != 1 {
				err(c, "Z0207", te.span, "`%s` takes one type argument: `%s<T>`", t.name, t.name)
				return con(s, t.name, new_var(s, c.level))
			}
			return con(s, t.name, args[0])
		case "Ref":
			if len(args) != 1 {
				err(c, "Z0207", te.span, "`Ref` takes one type argument: `Ref<T>`")
				return con(s, "Ref", new_var(s, c.level))
			}
			return con(s, "Ref", args[0])
		case "List":
			if len(args) != 1 {
				err(c, "Z0207", te.span, "`List` takes one type argument: `List<T>`")
				return list_of(s, new_var(s, c.level))
			}
			return list_of(s, args[0])
		}
		if ti, ok := c.types[t.name]; ok {
			if len(args) != ti.nparams {
				err(c, "Z0207", te.span, "`%s` expects %d type argument(s), found %d", t.name, ti.nparams, len(args))
				return s.t_error
			}
			if ti.is_record || ti.is_alias {
				if ti.record == 0 do return s.t_error // alias used before it is resolved
				m: Inst_Map
				for p, i in ti.params do inst_set(&m, p, args[i])
				return inst_rec(s, ti.record, c.level, &m)
			}
			return con_slice(s, t.name, args)
		}
		if _, ok := c.abilities[t.name]; ok {
			d := err(c, "Z0440", te.span, "`%s` is an ability, not a type", t.name)
			diag.with_help(d, "write a type variable (`x: a`): the `%s` requirement is inferred and shown by `zl sig` as `where a: %s`", t.name, t.name)
			return new_var(s, c.level)
		}
		if _, ok := c.effects[t.name]; ok {
			d := err(c, "Z0207", te.span, "`%s` is an effect, not a type", t.name)
			diag.with_help(d, "effects appear after `!` in a function type: `() -> Unit ! {{%s}}`", t.name)
			return s.t_error
		}
		cands := make([dynamic]string, context.temp_allocator)
		for k in c.types do append(&cands, k)
		append(&cands, "Int", "Float", "Bool", "String", "Unit", "List")
		d := err(c, "Z0207", te.span, "unknown type `%s`", t.name)
		if sug := diag.suggest(t.name, cands[:]); sug != "" {
			diag.with_fix(d, fmt.tprintf("did you mean `%s`?", sug), te.span, sug, .Review)
		}
		return s.t_error
	}
	return s.t_error
}

row_from_ann :: proc(c: ^Checker, r: ^syntax.Row_T, tvars: ^map[string]Type_Id) -> Type_Id {
	s := &c.s
	row := s.t_empty_row
	for i := len(r.labels) - 1; i >= 0; i -= 1 {
		te := r.labels[i]
		n, ok := te.v.(syntax.Named_T)
		if !ok {
			err(c, "Z0207", te.span, "expected an effect name")
			continue
		}
		ei, found := c.effects[n.name]
		if !found {
			err(c, "Z0203", te.span, "unknown effect `%s`", n.name)
			continue
		}
		if n.name == UNION_EFFECT {
			// `Fail<A, B>`: a union of error types; `Fail<e>` names an open union
			u := s.t_empty_row
			if len(n.args) == 0 do u = new_var(s, c.level, true)
			if len(n.args) > 0 do u = union_of_anns(c, n.args[:], tvars)
			row = row_ext(s, n.name, con(s, "$args", u), row)
			continue
		}
		args := make([]Type_Id, len(ei.param_vars))
		for j in 0 ..< len(args) {
			is_union := s.nodes[ei.param_vars[j]].is_row // e.g. `Spawn<E>`, used as `Fail<E>` by its operations
			if is_union && len(n.args) > j && len(ei.param_vars) == 1 {
				args[j] = union_of_anns(c, n.args[:], tvars)
			} else if j < len(n.args) {
				args[j] = type_from_ann(c, n.args[j], tvars)
			} else {
				args[j] = new_var(s, c.level, is_union)
			}
		}
		row = row_ext(s, n.name, con_slice(s, "$args", args), row)
	}
	return row
}

// `Fail<A, B>`: a closed union of the listed error types; `Fail<e>`: an open one.
@(private)
union_of_anns :: proc(c: ^Checker, args: []^syntax.Type_Expr, tvars: ^map[string]Type_Id) -> Type_Id {
	s := &c.s
	if len(args) == 1 {
		if _, isv := union_var_name(args[0], tvars); isv do return union_ann(c, args[0], tvars)
	}
	u := s.t_empty_row
	for j := len(args) - 1; j >= 0; j -= 1 {
		u = row_ext_member(c, args[j], tvars, u)
	}
	return u
}

// A type variable (`e`) or a declared type parameter (`E` in `effect Spawn<E>`).
@(private)
union_var_name :: proc(te: ^syntax.Type_Expr, tvars: ^map[string]Type_Id) -> (string, bool) {
	#partial switch t in te.v {
	case syntax.Var_T:
		return t.name, true
	case syntax.Named_T:
		if len(t.args) == 0 && t.name in tvars do return t.name, true
	}
	return "", false
}

// The union of error types named by a `Fail<…>`, `Error<…>` or `Scope<…>` argument. A type
// variable becomes a row variable (an open union); `A | B` lists members.
@(private)
union_ann :: proc(c: ^Checker, te: ^syntax.Type_Expr, tvars: ^map[string]Type_Id) -> Type_Id {
	s := &c.s
	if name, isv := union_var_name(te, tvars); isv {
		if existing, ok := tvars[name]; ok {
			// first seen elsewhere (`Scope<e>` before `Fail<e>`, or an effect parameter): a union
			r := resolve(s, existing)
			if s.nodes[r].kind == .Var do s.nodes[r].is_row = true
			return existing
		}
		u := new_var(s, c.level, true)
		tvars[name] = u
		return u
	}
	return row_ext_member(c, te, tvars, s.t_empty_row)
}

// One declared member of an error union: `UserError` (every constructor) or
// `UserError[InvalidId | UserNotFound]` (just those, spec §5.3).
@(private)
row_ext_member :: proc(c: ^Checker, te: ^syntax.Type_Expr, tvars: ^map[string]Type_Id, rest: Type_Id) -> Type_Id {
	s := &c.s
	c.in_union_ann = true
	t := type_from_ann(c, te, tvars)
	c.in_union_ann = false
	h, ok := type_head(c, t)
	if !ok do h = "?"
	payload := member_of(c, t, "")
	if n, isn := te.v.(syntax.Named_T); isn && len(n.ctors) > 0 {
		cs := type_ctors(c, t)
		valid := make([dynamic]string, context.temp_allocator)
		for name in n.ctors {
			known := false
			for x in cs do if x == name do known = true
			if !known {
				d := err(c, "Z0436", te.span, "`%s` is not a constructor of `%s`", name, h)
				if len(cs) > 0 do diag.with_note(d, "constructors of `%s`: %s", h, strings.join(cs, ", ", context.temp_allocator))
				continue
			}
			append(&valid, name)
		}
		payload = con(s, MEMBER, t, closed_set(c, valid[:]))
	}
	return row_ext(s, h, payload, rest)
}

// ---------------------------------------------------------------- declarations

@(private)
register_decls :: proc(c: ^Checker, m: ^syntax.Module) {
	c.cur_file = m.file
	c.sink.current = m.file
	dup :: proc(c: ^Checker, name: string, span: Span) -> bool {
		_, a := c.globals[name]
		_, b := c.types[name]
		_, d := c.effects[name]
		_, e := c.handlers[name]
		_, f := c.abilities[name]
		if a || b || d || e || f {
			if g := c.globals[name]; a && g.kind == .Builtin {
				d := err(c, "Z0206", span, "`%s` is built into the language and can't be redefined", name)
				switch name {
				case "show": diag.with_help(d, "pick another name; to change how a type prints, write `fn T.show(self) -> String` for it")
				case "compare": diag.with_help(d, "pick another name; to order a type your way, write `fn T.compare(a, b) -> Int` for it")
				case: diag.with_help(d, "pick another name")
				}
				return true
			}
			d := err(c, "Z0206", span, "`%s` is already declared", name)
			if g, isg := c.globals[name]; isg && g.fn_decl != nil && g.file == c.cur_file do diag.with_label(d, g.fn_decl.name_span, "first declared here")
			return true
		}
		return false
	}
	for item in m.items {
		switch it in item {
		case ^syntax.Fn_Decl:
			key := fmt.aprintf("%s%s", c.file_prefix[m.file], it.name)
			if it.owner != "" {
				key = fmt.aprintf("%s.%s", it.owner, it.name)
				// a method takes its owner as the first parameter (unannotated, or annotated
				// with the owner type); `fn Duration.ms(n: Int)` is a static function and must
				// not compete in `x.ms()` resolution
				is_method := len(it.params) > 0
				if is_method && it.params[0].ann != nil {
					if nt, isn := it.params[0].ann.v.(syntax.Named_T); !isn || nt.name != it.owner do is_method = false
				}
				if is_method {
					list := c.methods[it.name]
					append(&list, it.owner)
					c.methods[it.name] = list
				}
				all := c.owned_fns[it.name] // every `T.name`, static ones too: for dependency edges
				append(&all, it.owner)
				c.owned_fns[it.name] = all
			}
			if it.owner == "" do shadow_prelude(c, key, m.file)
			if dup(c, key, it.name_span) do continue
			c.globals[key] = Global{kind = .Fn, fn_decl = it, file = m.file}
		case ^syntax.Let_S:
			if _, isimp := import_path(it); isimp do continue // handled by the loader
			key := fmt.aprintf("%s%s", c.file_prefix[m.file], it.name)
			if strings.contains(it.name, ".") do key = it.name // `Float.pi`: keyed by its type, like methods
			else do shadow_prelude(c, key, m.file)
			if dup(c, key, it.name_span) do continue
			c.globals[key] = Global{kind = .Val, val = it, file = m.file}
		case ^syntax.Export_Decl:
			ex := c.exports[c.file_prefix[m.file]]
			if ex == nil do ex = make(map[string]bool)
			for n in it.names do ex[n] = true
			c.exports[c.file_prefix[m.file]] = ex
		case ^syntax.Type_Decl:
			if dup(c, it.name, it.span) do continue
			if len(it.sigs) > 0 {
				c.abilities[it.name] = Ability_Info{decl = it, file = m.file}
				for sig in it.sigs {
					if other, taken := c.ability_methods[sig.name]; taken {
						d := err(c, "Z0438", sig.span, "`%s` is already a method of the ability `%s`; a method name belongs to one ability", sig.name, other)
						_ = d
						continue
					}
					c.ability_methods[sig.name] = it.name
				}
				continue
			}
			c.types[it.name] = Type_Info{decl = it, nparams = len(it.params), is_record = it.is_record, is_alias = it.alias != nil, file = m.file}
		case ^syntax.Effect_Decl:
			if dup(c, it.name, it.span) do continue
			c.effects[it.name] = Effect_Info{decl = it}
		case ^syntax.Handler_Decl:
			if dup(c, it.name, it.span) do continue
			c.handlers[it.name] = Handler_Info{decl = it, file = m.file}
		case ^syntax.Test_Decl:
			append(&c.tests, it)
		}
	}
}

@(private)
resolve_type_decls :: proc(c: ^Checker, m: ^syntax.Module) {
	c.cur_file = m.file
	c.sink.current = m.file
	for item in m.items {
		td, ok := item.(^syntax.Type_Decl)
		if !ok || !(td.name in c.types) do continue // abilities are not types of values
		ti := &c.types[td.name]
		if ti.decl != td do continue
		saved := c.level
		c.level = GENERIC - 1 // vars created here become generic below
		tvars := make(map[string]Type_Id, 4, context.temp_allocator)
		params := make([]Type_Id, len(td.params))
		for p, i in td.params {
			v := new_var(&c.s, c.level)
			c.s.nodes[v].level = GENERIC
			params[i] = v
			tvars[p] = v
		}
		ti.params = params
		if td.alias != nil {
			ti.record = type_from_ann(c, td.alias, &tvars)
		} else if td.is_record {
			row := c.s.t_empty_row
			for i := len(td.fields) - 1; i >= 0; i -= 1 {
				row = row_ext(&c.s, td.fields[i].name, type_from_ann(c, td.fields[i].ty, &tvars), row)
			}
			ti.record = record(&c.s, row)
			if len(td.params) == 0 do append(&c.s.aliases, Alias{name = td.name, ty = ti.record})
		} else {
			result := con_slice(&c.s, td.name, params)
			for cd, tag in td.ctors {
				key := ctor_key(td.name, cd.name)
				if _, exists := c.ctors[key]; exists {
					err(c, "Z0206", cd.span, "constructor `%s` is declared twice in `%s`", cd.name, td.name)
					continue
				}
				fields := make([]Type_Id, len(cd.fields))
				for f, i in cd.fields do fields[i] = type_from_ann(c, f, &tvars)
				scheme := result
				if len(fields) > 0 do scheme = fun(&c.s, fields, result, c.s.t_empty_row)
				c.ctors[key] = Ctor_Info{key = key, name = cd.name, type_name = td.name, file = c.cur_file, tag = tag, arity = len(fields), scheme = scheme}
				keys := c.ctor_names[cd.name]
				append(&keys, key)
				c.ctor_names[cd.name] = keys
				append(&ti.ctors, cd.name)
			}
		}
		for _, v in tvars do c.s.nodes[resolve(&c.s, v)].level = GENERIC
		c.level = saved
	}
}

@(private)
resolve_effect_decls :: proc(c: ^Checker, m: ^syntax.Module) {
	c.cur_file = m.file
	c.sink.current = m.file
	for item in m.items {
		ed, ok := item.(^syntax.Effect_Decl)
		if !ok do continue
		ei := &c.effects[ed.name]
		if ei.decl != ed do continue
		saved := c.level
		c.level = GENERIC - 1
		tvars := make(map[string]Type_Id, 4, context.temp_allocator)
		ei.param_vars = make([]Type_Id, len(ed.params))
		for p, i in ed.params {
			v := new_var(&c.s, c.level)
			ei.param_vars[i] = v
			tvars[p] = v
		}
		for op in ed.ops {
			oi := Op_Info{name = op.name}
			oi.params = make([]Type_Id, len(op.params))
			for p, i in op.params {
				if p.ann == nil {
					d := err(c, "Z0207", p.span, "effect operation parameters need type annotations")
					diag.with_help(d, "write `%s(%s: Type)`", op.name, p.name)
					oi.params[i] = c.s.t_error
				} else {
					oi.params[i] = type_from_ann(c, p.ann, &tvars)
				}
			}
			if op.ret == nil {
				oi.ret = c.s.t_unit
			} else {
				if n, isn := op.ret.v.(syntax.Named_T); isn && n.name == "Never" do oi.never = true
				oi.ret = type_from_ann(c, op.ret, &tvars)
			}
			if op.name == "value" {
				d := err(c, "Z0206", op.span, "`value` is reserved for the return clause of handlers and cannot name an operation")
				diag.with_help(d, "rename the operation, e.g. `get`")
			}
			if _, exists := ei.ops[op.name]; exists {
				err(c, "Z0206", op.span, "operation `%s` is declared twice", op.name)
			}
			ei.ops[op.name] = oi
			append(&ei.op_order, op.name)
		}
		// everything created while declaring the effect is generic
		for i in 0 ..< len(c.s.nodes) {
			n := &c.s.nodes[i]
			if n.kind == .Var && n.level == GENERIC - 1 do n.level = GENERIC
		}
		c.level = saved
	}
}

// ---------------------------------------------------------------- builtins

@(private)
gv :: proc(c: ^Checker) -> Type_Id {
	v := new_var(&c.s, GENERIC)
	return v
}

@(private)
builtin :: proc(c: ^Checker, name: string, params: []Type_Id, ret: Type_Id) {
	ps := make([]Type_Id, len(params))
	copy(ps, params)
	c.globals[name] = Global{kind = .Builtin, ty = fun(&c.s, ps, ret, c.s.t_empty_row), done = true}
}

@(private)
register_builtins :: proc(c: ^Checker) {
	s := &c.s
	I, F, B, S, U := s.t_int, s.t_float, s.t_bool, s.t_string, s.t_unit
	a := gv(c)
	builtin(c, "show", {a}, S)
	cmp := gv(c)
	builtin(c, "compare", {cmp, cmp}, I)
	b := gv(c)
	builtin(c, "panic", {S}, b)
	builtin(c, "assert", {B}, U)
	l := gv(c)
	builtin(c, "list_len", {list_of(s, l)}, I)
	l2 := gv(c)
	builtin(c, "list_get", {list_of(s, l2), I}, l2)
	l3 := gv(c)
	builtin(c, "list_set", {list_of(s, l3), I, l3}, list_of(s, l3))
	l4 := gv(c)
	builtin(c, "list_push", {list_of(s, l4), l4}, list_of(s, l4))
	l5 := gv(c)
	builtin(c, "list_slice", {list_of(s, l5), I, I}, list_of(s, l5))
	l6 := gv(c)
	builtin(c, "list_sort", {list_of(s, l6)}, list_of(s, l6))
	l7, k7 := gv(c), gv(c)
	builtin(c, "list_sort_by_keys", {list_of(s, l7), list_of(s, k7), B}, list_of(s, l7))
	r1 := gv(c)
	builtin(c, "ref_new", {r1}, con(s, "Ref", r1))
	r2 := gv(c)
	builtin(c, "ref_get", {con(s, "Ref", r2)}, r2)
	r3 := gv(c)
	builtin(c, "ref_set", {con(s, "Ref", r3), r3}, U)
	r4 := gv(c)
	builtin(c, "ref_swap", {con(s, "Ref", r4), r4}, r4)
	// `ensure`'s primitive: the cleanup runs when the calling frame is left (spec §6.5)
	builtin(c, "cleanup_push", {fun(s, {}, U, new_var(s, c.level, true))}, U)
	// closes every native resource in a value: inserted where an owner's scope ends (§6.5)
	rc := gv(c)
	builtin(c, "resource_close", {rc}, U)
	// `"{x:spec}"` (spec §2.8)
	fv := gv(c)
	builtin(c, "format_value", {fv, S}, S)
	// numeric library primitives (spec §20.3): the prelude's methods pass an operation code
	builtin(c, "float_op", {F, I}, F)
	builtin(c, "float_op2", {F, F, I}, F)
	builtin(c, "int_op", {I, I}, I)
	builtin(c, "int_op2", {I, I, I}, I)
	builtin(c, "int_to_string", {I, I}, S)
	builtin(c, "int_parse", {S, I}, con(s, "Option", I))
	// digests, URLs, CSV (spec §20.3)
	builtin(c, "digest", {S, I}, S)
	builtin(c, "hmac_digest", {S, S, I}, S)
	builtin(c, "ct_equal", {S, S}, B)
	builtin(c, "url_encode", {S}, S)
	builtin(c, "url_decode", {S, B}, con(s, "Option", S))
	builtin(c, "url_parse", {S}, con(s, "Option", con(s, "UrlData")))
	builtin(c, "csv_parse", {S}, con(s, "Result", list_of(s, list_of(s, S)), con(s, "CsvError")))
	// decoding by type (spec §20.3): the schema argument is filled in by the checker
	jd := gv(c)
	builtin(c, "json_decode_as", {S, S}, con(s, "Result", jd, con(s, "JsonError")))
	ap := gv(c)
	builtin(c, "args_parse", {list_of(s, S), S, S, S}, con(s, "Result", ap, con(s, "ArgsError")))
	// regular expressions (spec §20.3): the pattern string identifies the compiled program
	builtin(c, "regex_validate", {S}, con(s, "Result", s.t_unit, con(s, "RegexError")))
	builtin(c, "regex_find_all", {S, S, I}, list_of(s, con(s, "MatchData")))
	builtin(c, "regex_matches", {S, S}, s.t_bool)
	builtin(c, "tz_offset", {S, I}, con(s, "ZoneOffset"))
	builtin(c, "hpack_huff_decode", {S}, con(s, "Option", S))
	builtin(c, "cont_finalize", {a}, U)
	builtin(c, "cont_escaped", {a}, U)
	// `Map.get` and `Map.set` in Odin (register 159)
	mk, mv := new_var(s, GENERIC), new_var(s, GENERIC)
	builtin(c, "map_get", {con(s, "Map", mk, mv), mk}, con(s, "Option", mv))
	mk2, mv2 := new_var(s, GENERIC), new_var(s, GENERIC)
	builtin(c, "map_set", {con(s, "Map", mk2, mv2), mk2, mv2}, con(s, "Map", mk2, mv2))
	builtin(c, "path_windows", {}, B) // Path follows Windows rules (register 168)
	lcap := gv(c)
	builtin(c, "list_empty_cap", {I}, list_of(s, lcap)) // an empty list with room for n pushes (register 169)
	builtin(c, "hpack_huff_encode", {S}, S)
	builtin(c, "regex_replace", {S, S, S, B}, S)
	builtin(c, "regex_split", {S, S}, list_of(s, S))
	// `x.pretty()` (spec §20.5)
	pv := gv(c)
	builtin(c, "pretty_value", {pv}, S)
	// JSON (spec §20.3)
	builtin(c, "json_parse", {S}, con(s, "Result", con(s, "Json"), con(s, "JsonError")))
	je := gv(c)
	builtin(c, "json_encode", {je}, S)
	builtin(c, "json_quote", {S}, S)
	builtin(c, "json_num", {F}, S)
	// byte strings (spec §20.3): `Bytes` wraps a string that may hold any bytes
	builtin(c, "bytes_len", {S}, I)
	builtin(c, "bytes_get", {S, I}, I)
	builtin(c, "bytes_slice", {S, I, I}, S)
	builtin(c, "bytes_index", {S, S, I}, I)
	cell := gv(c)
	builtin(c, "repl_cell", {I}, cell) // `zl repl` bindings: typed by the annotation the session writes
	builtin(c, "bytes_of_list", {list_of(s, I)}, S)
	builtin(c, "bytes_to_list", {S}, list_of(s, I))
	builtin(c, "utf8_valid", {S}, B)
	builtin(c, "bytes_hex", {S}, S)
	builtin(c, "bytes_unhex", {S}, con(s, "Option", S))
	builtin(c, "base64_enc", {S, B}, S)
	builtin(c, "base64_dec", {S, B}, con(s, "Option", S))
	builtin(c, "bytes_read_int", {S, I, I, B, B}, I)
	builtin(c, "int_to_bytes", {I, I, B}, S)
	builtin(c, "bytes_read_f64", {S, I, B}, F)
	builtin(c, "f64_to_bytes", {F, B}, S)
	builtin(c, "str_len", {S}, I)
	builtin(c, "str_slice", {S, I, I}, S)
	builtin(c, "str_split", {S, S}, list_of(s, S))
	builtin(c, "str_words", {S}, list_of(s, S))
	jx := gv(c)
	builtin(c, "str_join", {list_of(s, jx), S}, S) // any list: non-strings are shown
	builtin(c, "str_contains", {S, S}, B)
	builtin(c, "str_chars", {S}, list_of(s, S))
	builtin(c, "str_trim", {S}, S)
	builtin(c, "str_to_upper", {S}, S)
	builtin(c, "str_to_lower", {S}, S)
	opt :: proc(c: ^Checker, t: Type_Id) -> Type_Id {return con(&c.s, "Option", t)}
	builtin(c, "str_index_of", {S, S}, I)
	builtin(c, "str_replace", {S, S, S}, S)
	builtin(c, "str_starts_with", {S, S}, B)
	builtin(c, "str_ends_with", {S, S}, B)
	builtin(c, "str_to_int", {S}, opt(c, I))
	builtin(c, "str_to_float", {S}, opt(c, F))
	builtin(c, "to_float", {I}, F)
	builtin(c, "to_int", {F}, I)
	builtin(c, "sqrt", {F}, F)
	builtin(c, "floor", {F}, F)
	builtin(c, "str_codes", {S}, list_of(s, I))
	pa, pb := gv(c), gv(c)
	pf := make([]Type_Id, 1) // a type node keeps its argument slice: never a stack literal
	pf[0] = pa
	builtin(c, "parallel_map", {list_of(s, pa), fun(s, pf, pb, s.t_empty_row)}, list_of(s, pb))
	builtin(c, "str_from_codes", {list_of(s, I)}, S)
}

// ---------------------------------------------------------------- program

Program :: struct {
	modules: [dynamic]^syntax.Module,
}

check_program :: proc(c: ^Checker, modules: []^syntax.Module, user_file: int) {
	// the type store grows to about one node per 10 bytes of source checked; reserving it
	// saves the copies (and, in a session's arena, the abandoned blocks) of doubling
	{
		src_bytes := 0
		for src in c.sink.sources do src_bytes += len(src.text)
		reserve(&c.s.nodes, 4096 + src_bytes / 10)
	}
	store_init(&c.s)
	c.level = 0
	c.user_file = user_file
	if len(c.root_effects) == 0 do c.root_effects = ROOT_EFFECTS
	register_builtins(c)
	c.modules = modules
	printer_types = &c.types
	for d in c.sink.diags {
		if d.severity == .Error && len(d.code) >= 3 && d.code[:3] == "Z01" do c.syntax_broken[d.file] = true
	}
	diag.phase("check: setup")
	for m in modules do synthesize_defaults(m)
	for m in modules do synthesize_distinct_ops(c, m)
	shadow_prelude_types(c, modules)
	qualify_module_types(c, modules)
	for m in modules do register_decls(c, m)
	for m in modules do resolve_type_decls(c, m)
	for m in modules do resolve_effect_decls(c, m)
	resolve_abilities(c)
	diag.phase("check: declarations")

	// Dependency graph over fns, handlers and top-level values → SCCs in dependency order.
	nodes: [dynamic]Dep_Node
	index := make(map[string]int)
	for m in modules {
		for item in m.items {
			#partial switch it in item {
			case ^syntax.Fn_Decl:
				key := it.owner != "" ? fmt.aprintf("%s.%s", it.owner, it.name) : fmt.aprintf("%s%s", c.file_prefix[m.file], it.name)
				if g, ok := c.globals[key]; ok && g.fn_decl == it {
					index[key] = len(nodes)
					append(&nodes, Dep_Node{key = key, kind = .Fn, file = m.file})
				}
			case ^syntax.Handler_Decl:
				if h, ok := c.handlers[it.name]; ok && h.decl == it {
					index[it.name] = len(nodes)
					append(&nodes, Dep_Node{key = it.name, kind = .Handler, file = m.file})
				}
			case ^syntax.Let_S:
				key := fmt.aprintf("%s%s", c.file_prefix[m.file], it.name)
				if g, ok := c.globals[key]; ok && g.val == it {
					index[key] = len(nodes)
					append(&nodes, Dep_Node{key = key, kind = .Val, file = m.file})
				}
			}
		}
	}
	// the prelude's resolved call graph (register 160), unless the program renames some of it
	use_graph := len(c.prelude_shadowed) == 0 && len(c.prelude_types) == 0
	// deferred prelude bodies (register 163): the syntactic graph, tests and whole-prelude
	// checks read them all
	if !use_graph || infer_everything || len(c.tests) > 0 {
		for m in modules do if m.file == 0 do syntax.ensure_bodies(m)
	}
	edge_cache := make(map[Ref_Key]Ref_Edges, 256, context.temp_allocator)
	// one pair of maps, cleared for each node, instead of a fresh pair per node
	refs_buf := make(map[string]bool, 64, context.temp_allocator)
	bound_buf := make(map[string]int, 16, context.temp_allocator)
	for &n in nodes {
		if use_graph && n.file == 0 {
			if deps, ok := prelude_graph_edges(c, n.key); ok {
				for d in deps do if j, has := index[d]; has do append(&n.edges, j)
				if n.kind == .Fn {
					if j, has := index[prelude_key(c, "ensure")]; has do append(&n.edges, j)
				}
				continue
			}
		}
		clear(&refs_buf)
		refs := &refs_buf
		switch n.kind {
		case .Fn:
			fd := c.globals[n.key].fn_decl
			clear(&bound_buf)
			bound := &bound_buf
			for p in fd.params do bound[p.name] = 1
			collect_expr(fd.body, refs, bound)
			// a record literal typed by an annotation gets the type's defaults (infer.odin,
			// `record_with_defaults`): the defaults must be inferred first
			for p in fd.params do collect_type_refs(p.ann, refs)
			collect_type_refs(fd.ret_ann, refs)
		case .Handler:
			hd := c.handlers[n.key].decl
			if hd.init_expr != nil {
				clear(&bound_buf)
				bound := &bound_buf
				for p in hd.params do bound[p.name] = 1
				collect_expr(hd.init_expr, refs, bound)
			}
			for cl in hd.clauses {
				clear(&bound_buf)
				bound := &bound_buf
				for p in hd.params do bound[p.name] = 1
				for nm in hd.init_names do bound[nm] = 1
				for p in cl.params do bound[p.name] = 1
				if cl.resume != "" do bound[cl.resume] = 1
				collect_expr(cl.body, refs, bound)
			}
		case .Val:
			collect_expr(c.globals[n.key].val.value, refs)
		}
		if n.kind == .Fn {
			// closing a resource calls the prelude's `ensure` (linear.odin), which must be inferred first
			if j, ok := index[prelude_key(c, "ensure")]; ok do append(&n.edges, j)
		}
		// in a fixed order: the components' order (and so every diagnostic) must not depend on
		// map iteration
		ref_list := make([dynamic]string, 0, len(refs), context.temp_allocator)
		for r in refs do append(&ref_list, r)
		slice.sort(ref_list[:])
		// what a reference depends on is the same for every node of a file that mentions it
		// (a method name reaches each of its owners), so it is computed once per file and name
		found := make([]Ref_Edges, len(ref_list), context.temp_allocator)
		self := -1
		for r, i in ref_list {
			found[i] = ref_edges_cached(c, &edge_cache, index, n.file, r)
			if found[i].close >= 0 {
				if self == -1 do self = n_index(index, n.key)
				if found[i].close != self do append(&n.edges, found[i].close)
			}
		}
		for re in found do append(&n.edges, ..re.edges)
	}
	key_ui_cells(c)
	diag.phase("check: dependency graph")
	// Only the prelude the program can reach is inferred (register 161): the program's own
	// declarations are roots, and so are the instances printing and comparison call implicitly
	// and `ensure`, which the ownership pass inserts. The rest is compiled as stubs. With tests,
	// whose bodies are not nodes, everything is inferred.
	if !infer_everything && len(c.tests) == 0 {
		reach := make([]bool, len(nodes), context.temp_allocator)
		stack := make([dynamic]int, context.temp_allocator)
		ensure_key := prelude_key(c, "ensure")
		for n, i in nodes {
			root := n.file != 0
			if !root && n.kind == .Fn && (strings.has_suffix(n.key, ".show") || strings.has_suffix(n.key, ".compare") || strings.has_suffix(n.key, ".eq") || n.key == ensure_key) do root = true
			// an ability's implementations are checked against it wherever a type is used as one
			if !root && n.kind == .Fn {
				if dot := strings.last_index_byte(n.key, '.'); dot > 0 && n.key[dot + 1:] in c.ability_methods do root = true
			}
			if root {
				reach[i] = true
				append(&stack, i)
			}
		}
		for len(stack) > 0 {
			i := pop(&stack)
			for j in nodes[i].edges do if !reach[j] {
				reach[j] = true
				append(&stack, j)
			}
		}
		for n, i in nodes do if !reach[i] do c.skipped[n.key] = true
		// and only what is reached is parsed
		for m in modules {
			if m.file != 0 do continue
			for item in m.items {
				fd, isf := item.(^syntax.Fn_Decl)
				if !isf || fd.lazy == nil do continue
				key := fd.owner != "" ? dotkey(fd.owner, fd.name) : fmt.tprintf("%s%s", c.file_prefix[0], fd.name)
				if !(key in c.skipped) do syntax.ensure_body(fd)
			}
		}
	}
	sccs := tarjan(nodes[:])
	// the escape pass walks bodies in the same order, callees first (run_escape)
	c.dep_order = make(map[string]int, len(nodes))
	for scc, k in sccs do for i in scc do c.dep_order[nodes[i].key] = k
	diag.phasef("check: reach (%d of %d)", len(nodes) - len(c.skipped), len(nodes))
	for scc in sccs {
		if nodes[scc[0]].key in c.skipped do continue // a component is reached whole or not at all
		infer_scc(c, nodes[:], scc[:])
	}
	diag.phasef("check: inference (%d passes, %d components)", scc_passes, len(sccs))
	// what inference resolved must all have been inferred: otherwise the roots missed a way in
	// (a rewrite into a prelude function, say), and the driver checks again with everything
	if len(c.skipped) > 0 && !c.lazy_miss {
		targets := make(map[string]bool, 64, context.temp_allocator)
		for n in nodes {
			if n.key in c.skipped do continue
			switch n.kind {
			case .Fn:      resolved_refs(c.globals[n.key].fn_decl.body, &targets)
			case .Val:     resolved_refs(c.globals[n.key].val.value, &targets)
			case .Handler:
				h := c.handlers[n.key]
				resolved_refs(h.decl.init_expr, &targets)
				for cl in h.decl.clauses do resolved_refs(cl.body, &targets)
			}
		}
		for t in targets {
			if strings.has_prefix(t, ".") {
				for k in c.skipped do if strings.has_suffix(k, t) {c.lazy_miss = true; break}
			} else if t in c.skipped {
				c.lazy_miss = true
			}
			if c.lazy_miss do break
		}
	}
	if c.lazy_miss do return
	diag.phase("check: lazy scan")
	check_instances(c)
	if c.sink.error_count == 0 do check_attributes(c, modules)

	// tests
	for t in c.tests {
		for attempt in 0 ..< 2 {
			diag_mark := len(c.sink.diags)
			err_mark := c.sink.error_count
			c.sink.current = c.user_file
			c.cur_file = c.user_file
			c.level = 1
			c.eff = new_var(&c.s, c.level, true)
			clear(&c.num_cs)
			mark := push_scope(c)
			infer(c, t.body)
			pop_scope(c, mark)
			solve_num_constraints(c)
			check_formats(c, 0)
			derive_finish(c)
			// a test may raise, like `main`: an error out of it fails the test (spec §20.1)
			check_root_row(c, c.eff, t.span, fmt.tprintf("test \"%s\"", t.name), t.body, true)
			c.level = 0
			cmark := len(c.constraints)
			rewrote := linear_test(c, t.body)
			solve_constraints(c, cmark)
			if !rewrote || attempt == 1 do break
			// closes of resources were inserted: infer the test again
			resize(&c.sink.diags, diag_mark)
			c.sink.error_count = err_mark
		}
	}

	diag.phase("check: instances, tests")
	if c.sink.error_count == 0 {
		run_escape(c, modules)
		check_resource_captures(c)
	}
	diag.phasef("check: escape (%d bodies walked %d times, %d runs)", esc_bodies, esc_walks, esc_runs)
	if c.sink.error_count == 0 {
		for m in modules {
			if m.file == 0 do continue // the prelude may use builtins directly
			lint_module(c, m, c.sink.sources[m.file].text)
		}
	}

	diag.phase("check: lints")
	c.sink.current = c.user_file
	if g, ok := c.globals["main"]; ok && g.kind == .Fn && g.file == user_file {
		fnode := node(&c.s, g.ty)
		if fnode.kind == .Fun {
			if len(fnode.args) != 0 {
				err(c, "Z0402", g.fn_decl.name_span, "`main` takes no parameters")
			}
			check_root_row(c, fnode.b, g.fn_decl.name_span, "`main`", g.fn_decl.body, true)
			// the result is the exit status: `Unit` (0) or an `Int` (spec §20.1)
			ret := node(&c.s, fnode.a)
			if ret.kind != .Var && ret.kind != .Error && !(ret.kind == .Con && (ret.name == "Unit" || ret.name == "Int")) {
				d := err(c, "Z0453", last_expr_span(g.fn_decl.body), "`main` returns `%s`; it must return `Unit` or an `Int` exit status", type_string(&c.s, fnode.a))
				diag.with_help(d, "print the value (`print(x)`) and end `main` with `()`, or return an exit status: `0` for success")
			}
		}
	}
	report_holes(c)
}

// Reports every effect in `row` that the runtime root does not provide.
@(private)
check_root_row :: proc(c: ^Checker, row: Type_Id, span: Span, who: string, body: ^syntax.Expr = nil, may_fail := false) {
	r := resolve(&c.s, row)
	// point at the call that brings the effect in, when it can be found
	at :: proc(c: ^Checker, body: ^syntax.Expr, label: string, fallback: Span) -> Span {
		if sp, ok := effect_origin(c, body, label); ok do return sp
		return fallback
	}
	for c.s.nodes[r].kind == .Row_Ext {
		nd := c.s.nodes[r]
		if nd.name == UNION_EFFECT && may_fail {
			// `main` may raise: the runtime's root handler prints the error and exits with
			// status 1 (spec §20.1)
			r = resolve(&c.s, nd.b)
			continue
		}
		if nd.name == UNION_EFFECT {
			// `Fail` with an empty union raises nothing: close it
			if pn := node(&c.s, nd.a); pn.kind == .Con && len(pn.args) == 1 && unify(&c.s, pn.args[0], c.s.t_empty_row) {
				r = resolve(&c.s, nd.b)
				continue
			}
		}
		if nd.name == SPAWN_EFFECT && slice.contains(c.root_effects, nd.name) {
			// the program's root scope supervises fibers that cannot fail: nothing could re-raise it
			if pn := node(&c.s, nd.a); pn.kind == .Con && len(pn.args) == 1 && !unify(&c.s, pn.args[0], c.s.t_empty_row) {
				n: Namer
				errs := type_string(&c.s, con(&c.s, "Error", pn.args[0]), &n)
				d := err(c, "Z0431", at(c, body, nd.name, span), "%s starts a fiber that may fail (`%s`), but no `Async.scope` supervises it", who, errs[len("Error<"):len(errs) - 1])
				diag.with_help(d, "start it inside `Async.scope do ... end`: the scope cancels the other fibers and re-raises the failure; or handle the failure inside the fiber")
			}
		} else if !slice.contains(c.root_effects, nd.name) {
			n: Namer
			eff_s := type_string(&c.s, row_ext(&c.s, nd.name, nd.a, c.s.t_empty_row), &n)
			d := err(c, "Z0401", at(c, body, nd.name, span), "%s performs %s, but nothing handles it", who, eff_s)
			switch nd.name {
			case "Fail":
				diag.with_help(d, "handle the failure: `handle work() with fn Fail.raise(e) ... end end`")
			case "Break", "Continue":
				diag.with_help(d, "`break()` and `continue()` only work inside blocks passed to `loop`, `while`, `for` and `each`")
			case "Escape":
				diag.with_help(d, "use the exit function that `escape do |exit| ... end` passes to its block")
			case:
				diag.with_help(d, "install a handler: `handle work() with Some%sHandler end`; the runtime only provides %v", short_name(nd.name), c.root_effects)
			}
		}
		r = resolve(&c.s, nd.b)
	}
	// close the row: nothing else may flow out of the root
	if c.s.nodes[r].kind == .Var do unify(&c.s, r, c.s.t_empty_row)
}

// `name = import("path")`: returns the path.
import_path :: proc(l: ^syntax.Let_S) -> (string, bool) {
	call, ok := l.value.v.(syntax.Call_E)
	if !ok || len(call.args) != 1 do return "", false
	id, isid := call.callee.v.(syntax.Ident_E)
	if !isid || id.name != "import" do return "", false
	str, iss := call.args[0].v.(syntax.Str_E)
	if !iss do return "", false
	return str.value, true
}

// Resolves an unqualified global name from the current file: its own module first.
// A program's own top-level function or value shadows a prelude one with the same name
// (spec §12.1): the program's code sees its own, and the prelude keeps using its own, under a
// key no program can write. So adding a function to the prelude never breaks a program.
shadow_prelude :: proc(c: ^Checker, key: string, file: int) {
	if file == 0 do return
	g, exists := c.globals[key]
	if !exists || g.file != 0 || (g.kind != .Fn && g.kind != .Val) do return
	nk := fmt.aprintf("$p.%s", key)
	if g.kind == .Fn do g.fn_decl.name = nk
	else do g.val.name = nk
	delete_key(&c.globals, key)
	c.globals[nk] = g
	c.prelude_shadowed[strings.clone(key)] = nk
}

resolve_global :: proc(c: ^Checker, name: string) -> (string, Global, bool) {
	if c.cur_file == 0 {
		if nk, shadowed := c.prelude_shadowed[name]; shadowed do return nk, c.globals[nk], true
	}
	prefix := c.file_prefix[c.cur_file]
	if prefix != "" {
		key := fmt.tprintf("%s%s", prefix, name)
		if g, ok := c.globals[key]; ok do return strings.clone(key), g, true
	}
	if g, ok := c.globals[name]; ok {
		// the prelude's `_names` are its private helpers
		if g.file == 0 && c.cur_file != 0 && is_private_name(name) do return "", {}, false
		// another module's private names are not visible unqualified
		qualified := strings.contains(name, ".")
		if !qualified && g.file != c.cur_file && g.kind != .Builtin && c.file_prefix[g.file] != "" do return "", {}, false
		return name, g, true
	}
	return "", {}, false
}

// `alias.member` for an import alias in the current file.
module_member :: proc(c: ^Checker, alias, member: string, span: Span) -> (key: string, is_module: bool) {
	file_aliases, has := c.aliases[c.cur_file]
	if !has do return "", false
	prefix, ok := file_aliases[alias]
	if !ok do return "", false
	key = fmt.aprintf("%s%s", prefix, member)
	if _, exists := c.globals[key]; !exists {
		d := err(c, "Z0230", span, "module `%s` has no function or value `%s`", alias, member)
		names := make([dynamic]string, context.temp_allocator)
		for k in c.globals do if strings.has_prefix(k, prefix) do append(&names, k[len(prefix):])
		if sug := diag.suggest(member, names[:]); sug != "" do diag.with_fix(d, fmt.tprintf("did you mean `%s`?", sug), span, sug, .Review)
		return "", true
	}
	if ex, has := c.exports[prefix]; has && !ex[member] {
		d := err(c, "Z0231", span, "`%s` is not exported by module `%s`", member, alias)
		diag.with_help(d, "add it to the module's `export({ ... })`")
	}
	return key, true
}

// ---------------------------------------------------------------- SCCs

Dep_Kind :: enum u8 {
	Fn,
	Handler,
	Val,
}

Dep_Node :: struct {
	key:     string,
	kind:    Dep_Kind,
	file:    int,
	edges:   [dynamic]int,
	index:   int,
	low:     int,
	on:      bool,
	visited: bool,
}

@(private)
tarjan :: proc(nodes: []Dep_Node) -> [dynamic][dynamic]int {
	out: [dynamic][dynamic]int
	stack: [dynamic]int
	counter := 0
	strong :: proc(v: int, nodes: []Dep_Node, stack: ^[dynamic]int, counter: ^int, out: ^[dynamic][dynamic]int) {
		nodes[v].index = counter^
		nodes[v].low = counter^
		nodes[v].visited = true
		counter^ += 1
		append(stack, v)
		nodes[v].on = true
		for w in nodes[v].edges {
			if !nodes[w].visited {
				strong(w, nodes, stack, counter, out)
				nodes[v].low = min(nodes[v].low, nodes[w].low)
			} else if nodes[w].on {
				nodes[v].low = min(nodes[v].low, nodes[w].index)
			}
		}
		if nodes[v].low == nodes[v].index {
			comp: [dynamic]int
			for {
				w := pop(stack)
				nodes[w].on = false
				append(&comp, w)
				if w == v do break
			}
			slice.sort(comp[:])
			append(out, comp)
		}
	}
	for i in 0 ..< len(nodes) {
		if !nodes[i].visited do strong(i, nodes, &stack, &counter, &out)
	}
	return out
}

Ref_Key :: struct {
	file: int,
	ref:  string,
}

// The edges a reference `r` (collected by collect_expr: a name, or `.method`) adds from a node
// of `file`: `close`, the `T.close` a value of its type may be closed with (-1: none), and the
// rest, in a fixed order.
Ref_Edges :: struct {
	close: int,
	edges: []int,
}

@(private)
n_index :: proc(index: map[string]int, key: string) -> int {
	if j, ok := index[key]; ok do return j
	return -1
}

@(private)
ref_edges_cached :: proc(c: ^Checker, cache: ^map[Ref_Key]Ref_Edges, index: map[string]int, file: int, r: string) -> Ref_Edges {
	k := Ref_Key{file, r}
	if re, ok := cache[k]; ok do return re
	re := ref_edges(c, index, file, r)
	cache[k] = re
	return re
}

@(private)
ref_edges :: proc(c: ^Checker, index: map[string]int, file: int, r0: string) -> Ref_Edges {
	out := Ref_Edges{close = -1}
	edges := make([dynamic]int, context.temp_allocator)
	// a value of a type with its own `close` may be closed here (linear.odin inserts the
	// call): `T.close` must be inferred first. A mention of `T` or `T.f` stands for it.
	{
		owner := r0
		if dot := strings.index_byte(r0, '.'); dot > 0 do owner = r0[:dot]
		if len(owner) > 0 && owner[0] >= 'A' && owner[0] <= 'Z' {
			if j, ok := index[fmt.tprintf("%s.close", owner)]; ok do out.close = j
		}
	}
	r := r0
	is_method := len(r) > 1 && r[0] == '.'
	if is_method do r = r[1:]
	if is_method {
		if owners, ok := c.owned_fns[r]; ok {
			for o in owners {
				if j, ok2 := index[dotkey(o, r)]; ok2 do append(&edges, j)
			}
		}
	}
	if j, ok := index[fmt.tprintf("%s%s", c.file_prefix[file], r)]; ok do append(&edges, j)
	for _, prefix in c.aliases[file] {
		if j, ok := index[fmt.tprintf("%s%s", prefix, r)]; ok do append(&edges, j)
	}
	if j, ok := index[r]; ok && !(file == 0 && r in c.prelude_shadowed) do append(&edges, j)
	if file == 0 {
		if nk, shadowed := c.prelude_shadowed[r]; shadowed {
			if j, ok := index[nk]; ok do append(&edges, j)
		}
	}
	if ti, ok := c.types[r]; ok && ti.is_record && ti.decl != nil {
		for f in ti.decl.fields {
			if f.default == nil do continue
			if j, ok2 := index[default_key(r, f.name)]; ok2 do append(&edges, j)
		}
	}
	// a call may build the callee's options record from named arguments (or leave it
	// out), which uses that record type's defaults (elaborate_options)
	cands := make([dynamic]string, context.temp_allocator)
	append(&cands, r, fmt.tprintf("%s%s", c.file_prefix[file], r))
	if is_method {
		// `Process.run(…)` is collected as the method `.run`: its owners' options too
		if owners, ok := c.owned_fns[r]; ok do for o in owners do append(&cands, dotkey(o, r))
	}
	for key in cands {
		g, isg := c.globals[key]
		if !isg || g.kind != .Fn || g.fn_decl == nil || len(g.fn_decl.params) == 0 do continue
		ann := g.fn_decl.params[len(g.fn_decl.params) - 1].ann
		if ann == nil do continue
		nt, isn := ann.v.(syntax.Named_T)
		if !isn do continue
		if ti, ok := c.types[nt.name]; ok && ti.is_record && ti.decl != nil {
			for f in ti.decl.fields {
				if f.default == nil do continue
				if j, ok2 := index[default_key(nt.name, f.name)]; ok2 do append(&edges, j)
			}
		}
	}
	out.edges = edges[:]
	return out
}

// Collects the global names an expression may refer to (for SCC ordering), respecting
// scope: parameters, lets, pattern binders and lambda parameters shadow globals. Plain
// field accesses are not method references; only `x.f(...)` callees are.
@(private)
collect_expr :: proc(e: ^syntax.Expr, refs: ^map[string]bool, bound: ^map[string]int = nil) {
	if e == nil do return
	local: map[string]int
	b := bound
	if b == nil {
		local = make(map[string]int, 8, context.temp_allocator)
		b = &local
	}
	bind :: proc(b: ^map[string]int, name: string) {b[name] = b[name] + 1}
	unbind :: proc(b: ^map[string]int, name: string) {
		n := b[name] - 1
		if n <= 0 do delete_key(b, name)
		else do b[name] = n
	}
	pat_bind :: proc(p: ^syntax.Pattern, b: ^map[string]int, names: ^[dynamic]string) {
		if p == nil do return
		#partial switch v in p.v {
		case syntax.Bind_P:
			bind(b, v.name)
			append(names, v.name)
		case syntax.Ctor_P:
			for a in v.args do pat_bind(a, b, names)
		case syntax.Record_P:
			for f in v.fields do pat_bind(f.pat, b, names)
		case syntax.List_P:
			for x in v.elems do pat_bind(x, b, names)
			pat_bind(v.rest, b, names)
		case syntax.Or_P:
			pat_bind(v.alts[0], b, names) // every alternative binds the same names
		}
	}
	switch v in e.v {
	case syntax.Ident_E:
		if !(v.name in b^) do refs[v.name] = true
	case syntax.Int_E, syntax.Float_E, syntax.Str_E, syntax.Bool_E, syntax.Unit_E, syntax.Hole_E:
	case syntax.Interp_E:
		for p in v.parts do collect_expr(p, refs, b)
	case syntax.List_E:
		for x in v.elems do collect_expr(x, refs, b)
	case syntax.Record_E:
		collect_expr(v.spread, refs, b)
		for f in v.fields do collect_expr(f.value, refs, b)
	case syntax.Field_E:
		collect_expr(v.object, refs, b)
		// `Effect.op` / `module.fn` used as values still reference their target; `Type.fn`
		// references that method exactly
		if id, ok := v.object.v.(syntax.Ident_E); ok && !(id.name in b^) {
			refs[v.name] = true
			if len(id.name) > 0 && id.name[0] >= 'A' && id.name[0] <= 'Z' do refs[strings.concatenate({id.name, ".", v.name}, context.temp_allocator)] = true
		}
	case syntax.Index_E:
		collect_expr(v.object, refs, b)
		collect_expr(v.index, refs, b)
		refs[".at"] = true // `m[k]` on a map is `Map.at` (infer.odin)
	case syntax.Call_E:
		if f, isf := v.callee.v.(syntax.Field_E); isf {
			collect_expr(f.object, refs, b)
			// a method call may resolve to any `T.name` (or to the global `name`, UFCS); a
			// plain call `name(x)` never reaches a method, so it gets no such edges
			refs[strings.concatenate({".", f.name}, context.temp_allocator)] = true
			// and to whatever the checker rewrites it into (`append` → `push`,
			// `strings.Split(s, ",")` → `s.split(",")`, `Response.json(…)` → `ofJson`): those
			// targets must be inferred first like any other callee
			rewrite_targets(f.name, refs)
			if id, isid := f.object.v.(syntax.Ident_E); isid && len(id.name) > 0 && id.name[0] >= 'A' && id.name[0] <= 'Z' && len(f.name) > 0 {
				refs[fmt.tprintf("%s.of%c%s", id.name, f.name[0] >= 'a' && f.name[0] <= 'z' ? f.name[0] - 32 : f.name[0], f.name[1:])] = true
			}
		} else {
			collect_expr(v.callee, refs, b)
			if id, isid := v.callee.v.(syntax.Ident_E); isid {
				if id.name == "$index_set" do refs[".set"] = true // `m[k] = v` on a map
				if id.name == "append" {refs[".push"] = true; refs[".concat"] = true}
				if id.name == "assertFailsWith" || id.name == "expect" {
					// rewritten into assertions (infer.odin: assertFailsWith, jest_matcher)
					refs["assertEq"] = true; refs["assertNe"] = true; refs["assertFails"] = true
				}
			}
		}
		for a in v.args do collect_expr(a, refs, b)
	case syntax.Lambda_E:
		for p in v.params do bind(b, p.name)
		collect_expr(v.body, refs, b)
		for p in v.params do unbind(b, p.name)
	case syntax.Binary_E:
		collect_expr(v.lhs, refs, b)
		collect_expr(v.rhs, refs, b)
		// arithmetic may call a type's operator method (`T.add`, spec §3.8)
		if m := operator_method_ref(v.op); m != "" do refs[m] = true
	case syntax.Unary_E:
		collect_expr(v.operand, refs, b)
		if v.op == .Minus do refs[".neg"] = true
	case syntax.If_E:
		collect_expr(v.cond, refs, b)
		collect_expr(v.then_b, refs, b)
		collect_expr(v.else_b, refs, b)
	case syntax.Match_E:
		collect_expr(v.scrutinee, refs, b)
		for a in v.arms {
			names := make([dynamic]string, context.temp_allocator)
			pat_bind(a.pat, b, &names)
			collect_expr(a.guard, refs, b)
			collect_expr(a.body, refs, b)
			for n in names do unbind(b, n)
		}
	case syntax.Block_E:
		names := make([dynamic]string, context.temp_allocator)
		for st in v.stmts {
			switch s in st {
			case ^syntax.Expr:
				collect_expr(s, refs, b)
			case ^syntax.Let_S:
				collect_expr(s.value, refs, b)
				collect_type_refs(s.ann, refs)
				if s.kind != .Assign {
					bind(b, s.name)
					append(&names, s.name)
				}
			case ^syntax.Fn_Decl:
				bind(b, s.name)
				append(&names, s.name)
				for p in s.params do bind(b, p.name)
				collect_expr(s.body, refs, b)
				for p in s.params do unbind(b, p.name)
			}
		}
		for n in names do unbind(b, n)
	case syntax.Handle_E:
		collect_expr(v.body, refs, b)
		for item in v.items {
			switch it in item {
			case syntax.Handler_Ref:
				refs[it.name] = true
				for a in it.args do collect_expr(a, refs, b)
			case syntax.Handler_Val:
				collect_expr(it.value, refs, b)
			case ^syntax.Clause:
				names := make([dynamic]string, context.temp_allocator)
				for p in it.params {
					bind(b, p.name)
					append(&names, p.name)
				}
				for pt in it.pats do pat_bind(pt, b, &names)
				if it.resume != "" {
					bind(b, it.resume)
					append(&names, it.resume)
				}
				collect_expr(it.body, refs, b)
				for n in names do unbind(b, n)
			}
		}
	}
}

@(private)
// Infers one SCC. If a method call was ambiguous because its receiver's type was not known
// yet, and the pass learned that type later, the SCC is re-inferred with the resolution as
// a hint (spec §2.7: method constraints are solved once more is known, never by search).
infer_scc :: proc(c: ^Checker, nodes: []Dep_Node, scc: []int, refining := false) {
	if !refining do clear(&c.method_hints)
	c.cast_final = false
	cmark := len(c.constraints)
	scc_diag_mark := len(c.sink.diags)
	scc_err_mark := c.sink.error_count
	scc_hole_mark := len(c.holes)
	sticky := make([dynamic]diag.Diagnostic, context.temp_allocator)
	defer restore_sticky(c, sticky[:], scc_diag_mark)
	for _ in 0 ..< 6 {
		diag_mark := len(c.sink.diags)
		err_mark := c.sink.error_count
		hole_mark := len(c.holes)
		clear(&c.ambiguous)
		c.cast_waiting = false
		infer_scc_pass(c, nodes, scc)
		scc_passes += 1
		learned := false
		for a in c.ambiguous {
			n := node(&c.s, a.receiver)
			owner := ""
			#partial switch n.kind {
			case .Con:
				owner = n.name
			case .Record:
				if owners, ok := c.methods[a.name]; ok {
					for o in owners {
						if ti, isr := c.types[o]; isr && (ti.is_record || (ti.is_alias && ti.record != 0)) && record_fits(&c.s, a.receiver, owner_type(c, o)) do owner = o
					}
				}
			}
			if owner != "" && !(a.span_lo in c.method_hints) {
				c.method_hints[a.span_lo] = owner
				learned = true
			}
		}
		if !learned {
			// Nothing in the component determines these receivers. As numeric literals default
			// to `Int`, a receiver whose method `List` has defaults to `List` (the collection
			// almost every such call means), so a new std method of the same name on another
			// type never breaks code that inferred `List` before (spec §2.7).
			for a in c.ambiguous {
				if node(&c.s, a.receiver).kind != .Var || a.span_lo in c.method_hints do continue
				owners := c.methods[a.name]
				has_list := false
				for o in owners do if o == "List" do has_list = true
				if has_list {
					c.method_hints[a.span_lo] = "List"
					learned = true
				}
			}
		}
		rewrote := c.linear_rewrote
		c.linear_rewrote = false
		if !learned && !rewrote && c.cast_waiting && !c.cast_final {
			c.cast_final = true // nothing more will be learned: rewrite the casts as they stand
			rewrote = true
		}
		if !learned && !rewrote do break
		// discard the pass: its diagnostics and holes are recomputed (after a hint, or after
		// closes of resources were inserted into the code), except those about code it rewrote
		keep_sticky(c, &sticky, diag_mark)
		resize(&c.constraints, cmark)
		resize(&c.sink.diags, diag_mark)
		c.sink.error_count = err_mark
		resize(&c.holes, hole_mark)
		clear(&c.num_cs)
		clear(&c.pending_members)
	}
	if len(scc) > 1 && !refining {
		// The dependency graph links a method call `x.get()` to every `T.get`, so unrelated
		// methods can land in one component and be typed monomorphically together. Now that
		// every call is resolved, split the component by its real calls and infer the parts
		// separately, dependencies first; the method hints learned above carry over.
		if parts := split_by_resolved_calls(c, nodes, scc); len(parts) > 1 {
			keep_sticky(c, &sticky, scc_diag_mark)
			resize(&c.constraints, cmark)
			resize(&c.sink.diags, scc_diag_mark)
			c.sink.error_count = scc_err_mark
			resize(&c.holes, scc_hole_mark)
			clear(&c.num_cs)
			clear(&c.pending_members)
			for part in parts do infer_scc(c, nodes, part[:], true)
		}
	}
}

// Saves the sticky diagnostics a discarded pass reported after `mark`.
@(private)
keep_sticky :: proc(c: ^Checker, saved: ^[dynamic]diag.Diagnostic, mark: int) {
	for d in c.sink.diags[mark:] do if d.sticky do append(saved, d)
}

// Reports again each saved diagnostic the final passes did not (the code it is about was
// rewritten); once each.
@(private)
restore_sticky :: proc(c: ^Checker, saved: []diag.Diagnostic, mark: int) {
	outer: for d in saved {
		for x in c.sink.diags[mark:] do if x.code == d.code && x.span == d.span && x.file == d.file do continue outer
		append(&c.sink.diags, d)
		if d.severity == .Error do c.sink.error_count += 1
	}
}

// The components of `scc` under the calls inference actually resolved.
@(private)
split_by_resolved_calls :: proc(c: ^Checker, nodes: []Dep_Node, scc: []int) -> [dynamic][dynamic]int {
	local := make(map[string]int, len(scc), context.temp_allocator)
	for i, j in scc do local[nodes[i].key] = j
	sub := make([]Dep_Node, len(scc), context.temp_allocator)
	for i, j in scc {
		sub[j] = Dep_Node{key = nodes[i].key, kind = nodes[i].kind, file = nodes[i].file}
		targets := make(map[string]bool, 8, context.temp_allocator)
		switch nodes[i].kind {
		case .Fn:
			resolved_refs(c.globals[nodes[i].key].fn_decl.body, &targets)
		case .Handler:
			h := c.handlers[nodes[i].key]
			resolved_refs(h.decl.init_expr, &targets)
			for cl in h.decl.clauses do resolved_refs(cl.body, &targets)
		case .Val:
			resolved_refs(c.globals[nodes[i].key].val.value, &targets)
		}
		for t in targets {
			if strings.has_prefix(t, ".") {
				// a call dispatched at run time on an ability: any implementation may run
				for k, jj in local do if strings.has_suffix(k, t) do append(&sub[j].edges, jj)
			} else if jj, ok := local[t]; ok {
				append(&sub[j].edges, jj)
			}
		}
	}
	parts := tarjan(sub)
	out: [dynamic][dynamic]int
	for part in parts {
		mapped: [dynamic]int
		for j in part do append(&mapped, scc[j])
		append(&out, mapped)
	}
	return out
}

// The top-level declarations an inferred expression refers to: resolved call targets,
// function and value names, handlers, and `.m` for ability calls.
@(private)
resolved_refs :: proc(e: ^syntax.Expr, out: ^map[string]bool) {
	if e == nil do return
	switch &v in e.v {
	case syntax.Int_E, syntax.Float_E, syntax.Str_E, syntax.Bool_E, syntax.Unit_E, syntax.Hole_E:
	case syntax.Ident_E:
		if v.res == .Global_Fn || v.res == .Global_Val do out[v.key != "" ? v.key : v.name] = true
	case syntax.Interp_E:
		for x in v.parts do resolved_refs(x, out)
	case syntax.List_E:
		for x in v.elems do resolved_refs(x, out)
	case syntax.Record_E:
		resolved_refs(v.spread, out)
		for f in v.fields do resolved_refs(f.value, out)
	case syntax.Field_E:
		resolved_refs(v.object, out)
	case syntax.Index_E:
		resolved_refs(v.object, out)
		resolved_refs(v.index, out)
	case syntax.Call_E:
		#partial switch v.kind {
		case .Global:  out[v.target] = true
		case .Ability: out[fmt.tprintf(".%s", v.target)] = true
		}
		resolved_refs(v.callee, out)
		for a in v.args do resolved_refs(a, out)
	case syntax.Lambda_E:
		resolved_refs(v.body, out)
	case syntax.Binary_E:
		resolved_refs(v.lhs, out)
		resolved_refs(v.rhs, out)
	case syntax.Unary_E:
		resolved_refs(v.operand, out)
	case syntax.If_E:
		resolved_refs(v.cond, out)
		resolved_refs(v.then_b, out)
		resolved_refs(v.else_b, out)
	case syntax.Match_E:
		resolved_refs(v.scrutinee, out)
		for a in v.arms {
			resolved_refs(a.guard, out)
			resolved_refs(a.body, out)
		}
	case syntax.Block_E:
		for st in v.stmts {
			switch x in st {
			case ^syntax.Expr:    resolved_refs(x, out)
			case ^syntax.Let_S:   resolved_refs(x.value, out)
			case ^syntax.Fn_Decl: resolved_refs(x.body, out)
			}
		}
	case syntax.Handle_E:
		resolved_refs(v.body, out)
		for item in v.items {
			switch it in item {
			case syntax.Handler_Ref:
				out[it.name] = true
				for a in it.args do resolved_refs(a, out)
			case ^syntax.Clause:
				resolved_refs(it.body, out)
			case syntax.Handler_Val:
				resolved_refs(it.value, out)
			}
		}
	}
}

@(private)
infer_scc_pass :: proc(c: ^Checker, nodes: []Dep_Node, scc: []int) {
	c.level = 1
	// provisional monomorphic types for recursion within the component
	for i in scc {
		n := nodes[i]
		#partial switch n.kind {
		case .Fn:
			g := &c.globals[n.key]
			f := g.fn_decl
			ps := make([]Type_Id, len(f.params))
			for _, j in ps do ps[j] = new_var(&c.s, c.level)
			g.ty = fun(&c.s, ps, new_var(&c.s, c.level), new_var(&c.s, c.level, true))
		}
	}
	constraints_mark := len(c.constraints)
	for i in scc do delete_key(&c.fn_constraints, nodes[i].key) // recomputed by this pass
	for i in scc {
		n := nodes[i]
		c.cur_file = n.file
		c.sink.current = n.file
		c.cur_decl = n.key
		switch n.kind {
		case .Fn:
			g := &c.globals[n.key]
			infer_fn(c, g.fn_decl, g.ty)
		case .Handler:
			infer_handler_decl(c, &c.handlers[n.key])
		case .Val:
			g := &c.globals[n.key]
			c.eff = new_var(&c.s, c.level, true)
			mark := push_scope(c)
			if g.val.ann != nil {
				// `limit: Int = …`: the annotation is the binding's type (and the expected type)
				tvars := make(map[string]Type_Id, 4, context.temp_allocator)
				at := type_from_ann(c, g.val.ann, &tvars)
				vt := infer(c, g.val.value, at)
				expect_type(c, vt, at, g.val.value.span, fmt.tprintf("`%s` (annotated `%s`)", n.key, ann_text(c, g.val.ann)))
				g.ty = at
			} else {
				g.ty = infer(c, g.val.value)
			}
			pop_scope(c, mark)
			labels := row_labels(&c.s, c.eff)
			if len(labels) > 0 {
				d := err(c, "Z0402", g.val.name_span, "top-level binding `%s` performs effects (%v); top-level values must be pure", n.key, labels[:])
				diag.with_help(d, "move the work into a function (e.g. `fn main() ... end`) or into a handler")
			}
		}
	}
	solve_num_constraints(c)
	check_formats(c, 0)
	derive_finish(c)
	c.level = 0
	for i in scc {
		n := nodes[i]
		switch n.kind {
		case .Fn:
			g := &c.globals[n.key]
			generalize(&c.s, g.ty, 0)
			g.done = true
		case .Handler:
			h := &c.handlers[n.key]
			generalize(&c.s, h.scheme, 0)
			h.done = true
		case .Val:
			g := &c.globals[n.key]
			g.done = true
		}
	}
	if linear_scc(c, nodes, scc) do c.linear_rewrote = true
	solve_constraints(c, constraints_mark)
	c.cur_decl = ""
}

// Applies numeric defaulting (unresolved → Int) and validates operator constraints.
@(private)
solve_num_constraints :: proc(c: ^Checker) {
	// integer literals first: one nothing made a `Float` is an `Int` (so `fn inc(x) x + 1`
	// stays on `Int`s, as it always was), and one that became a `Float` is written as one
	// (`0` → `0.0`) for the engines
	for nc in c.num_cs {
		if nc.kind != .Lit do continue
		t := resolve(&c.s, nc.ty)
		nd := c.s.nodes[t]
		if nd.kind == .Var {
			unify(&c.s, t, c.s.t_int)
			continue
		}
		if nd.kind == .Con && nd.name == "Float" {
			if lit, is_int := nc.expr.v.(syntax.Int_E); is_int do nc.expr.v = syntax.Float_E{value = f64(lit.value)}
			continue
		}
		if nd.kind == .Error || (nd.kind == .Con && nd.name == "Int") do continue
		// `1 + "two"`: the arithmetic reports it (Z0305, with its fix), once
		reported := false
		for other in c.num_cs do if other.kind == .Num && resolve(&c.s, other.ty) == t do reported = true
		if reported do continue
		saved := c.sink.current
		c.sink.current = nc.file
		err(c, "Z0301", nc.span, "type mismatch: this integer is used as a `%s`", type_string(&c.s, t))
		c.sink.current = saved
	}
	for nc in c.num_cs {
		if nc.kind == .Lit do continue
		t := resolve(&c.s, nc.ty)
		nd := c.s.nodes[t]
		if nd.kind == .Var {
			#partial switch nc.kind {
			case .Num:
				if generic_arith(c, nc, t) do continue
				unify(&c.s, t, c.s.t_int)
			case .Concat: unify(&c.s, t, c.s.t_string)
			case .Ord:    // every type except functions is ordered (derived, spec §3.8): stay generic
			}
			continue
		}
		if nd.kind == .Error do continue
		ok := false
		name := nd.kind == .Con ? nd.name : ""
		if nc.kind == .Num && name != "Int" && name != "Float" && name != "" && nc.expr != nil {
			if operator_call(c, nc, t, name) do continue
		}
		#partial switch nc.kind {
		case .Num:    ok = name == "Int" || name == "Float"
		case .Ord:    ok = nd.kind != .Fun
		case .Concat: ok = name == "String" || name == "List"
		}
		if !ok {
			saved := c.sink.current
			c.sink.current = nc.file
			ts := type_string(&c.s, t)
			#partial switch nc.kind {
			case .Num:
				d := err(c, "Z0305", nc.span, "arithmetic needs `Int` or `Float`, found `%s`", ts)
				if name == "Time" || name == "Instant" {
					// points in time: the difference is a Duration, and a point moves by a Duration
					diag.with_help(d, "the time between two `%s`s is `later.since(earlier)` (a `Duration`); a `Time` moves by a duration with `t.add(Duration.seconds(5))`", name)
					if b, isb := nc.expr.v.(syntax.Binary_E); nc.expr != nil && isb && b.op == .Minus {
						src := c.sink.sources[nc.file].text
						repl := fmt.tprintf("%s.since(%s)", src[b.lhs.span.lo:b.lhs.span.hi], src[b.rhs.span.lo:b.rhs.span.hi])
						diag.with_fix(d, fmt.tprintf("write `%s`", repl), nc.expr.span, repl, .Machine)
					}
				} else if name == "String" {
					diag.with_help(d, "concatenate strings with `++` or interpolation: \"{a}{b}\"")
					if b, isb := nc.expr.v.(syntax.Binary_E); nc.expr != nil && isb && b.op == .Plus {
						if op, found := operator_span(c, b.lhs.span.hi, b.rhs.span.lo, '+'); found {
							diag.with_fix(d, "concatenate with `++`", op, "++", .Machine)
						}
					}
				}
				else if ti, isty := c.types[name]; isty && !ti.is_record && len(ti.ctors) > 0 && nc.expr != nil {
					m := ""
					unary := false
					#partial switch v in nc.expr.v {
					case syntax.Binary_E: m = operator_method(v.op, false)
					case syntax.Unary_E:  m = operator_method(v.op, true); unary = true
					}
					if m != "" {
						if unary do diag.with_help(d, "give `%s` the operator: `fn %s.%s(a) -> %s ... end` (spec §3.8)", name, name, m, name)
						else do diag.with_help(d, "give `%s` the operator: `fn %s.%s(a, b: %s) -> %s ... end` (spec §3.8)", name, name, m, name, name)
					}
				}
			case .Ord:
				err(c, "Z0305", nc.span, "functions cannot be ordered (found `%s`)", ts)
			case .Concat:
				d := err(c, "Z0305", nc.span, "`++` concatenates `String`s or `List`s, found `%s`", ts)
				diag.with_help(d, "to add numbers use `+`; to build text use interpolation: \"{x}\"")
			}
			c.sink.current = saved
		}
	}
	clear(&c.num_cs)
	solve_pending_members(c)
}

// ---------------------------------------------------------------- functions

@(private)
owner_type :: proc(c: ^Checker, owner: string) -> Type_Id {
	switch owner {
	case "List":
		return list_of(&c.s, new_var(&c.s, c.level))
	case "String", "Int", "Float", "Bool":
		return con(&c.s, owner)
	case "Ref", "Fiber", "Channel":
		return con(&c.s, owner, new_var(&c.s, c.level))
	}
	if ti, ok := c.types[owner]; ok {
		args := make([]Type_Id, ti.nparams)
		for i in 0 ..< ti.nparams do args[i] = new_var(&c.s, c.level)
		if ti.is_record || (ti.is_alias && ti.record != 0) {
			// a record type, in block form or as `type X = { ... }` (also any other alias)
			m: Inst_Map
			for p, i in ti.params do inst_set(&m, p, args[i])
			return inst_rec(&c.s, ti.record, c.level, &m)
		}
		return con_slice(&c.s, owner, args)
	}
	return 0
}

@(private)
infer_fn :: proc(c: ^Checker, f: ^syntax.Fn_Decl, fty: Type_Id) {
	fnode := c.s.nodes[resolve(&c.s, fty)]
	mark := push_scope(c)
	tvars := make(map[string]Type_Id, 4, context.temp_allocator)
	for &p, i in f.params {
		if p.ann != nil do expect_type(c, fnode.args[i], type_from_ann(c, p.ann, &tvars), p.ann.span, fmt.tprintf("parameter `%s`", p.name))
		p.ty = fnode.args[i]
		if l := declare_local(c, p.name, fnode.args[i], p.span, true); l != nil && p.ann == nil do l.fn_param = true
	}
	_, owner_is_effect := c.effects[f.owner]
	if f.owner != "" && !owner_is_effect && len(f.params) > 0 && f.params[0].ann == nil && !strings.has_prefix(f.name, "$") {
		// a method: the first parameter is the receiver. (`fn T.new()` with no parameters,
		// an annotated first parameter, or an effect owner make a static function.)
		if ot := owner_type(c, f.owner); ot != 0 {
			expect_type(c, fnode.args[0], ot, f.params[0].span, "the receiver of a method")
			// an instance compares two values of its type: `fn Card.compare(a, b)` and `eq`
			if (f.name == "compare" || f.name == "eq") && len(f.params) == 2 && f.params[1].ann == nil {
				expect_type(c, fnode.args[1], ot, f.params[1].span, fmt.tprintf("the second operand of `%s.%s`", f.owner, f.name))
			}
		} else {
			err(c, "Z0207", f.name_span, "unknown type `%s` for method", f.owner)
		}
	}
	if f.ret_ann != nil do expect_type(c, fnode.a, type_from_ann(c, f.ret_ann, &tvars), f.ret_ann.span, "the declared return type")
	if f.eff_ann != nil do expect_type(c, fnode.b, row_from_ann(c, f.eff_ann, &tvars), f.eff_ann.span, "the declared effects")
	saved := c.eff
	c.eff = fnode.b
	is_default := strings.has_prefix(f.name, "$") && f.name != "$migrate"
	if is_default do c.in_default = dotkey(f.owner, f.name[1:])
	bt := infer(c, f.body, f.ret_ann != nil ? fnode.a : 0)
	what := is_default ? fmt.tprintf("the default of `%s`", c.in_default) : fmt.tprintf("the result of `%s`", f.name)
	expect_type(c, bt, fnode.a, last_expr_span(f.body), what)
	c.in_default = ""
	c.eff = saved
	pop_scope(c, mark)
	f.scheme = fty
}

last_expr_span :: proc(e: ^syntax.Expr) -> Span {
	if b, ok := e.v.(syntax.Block_E); ok && len(b.stmts) > 0 {
		#partial switch s in b.stmts[len(b.stmts) - 1] {
		case ^syntax.Expr: return last_expr_span(s)
		}
	}
	return e.span
}

// Set by `zl internal prelude-graph`: infer every declaration, reachable or not (register 161).
infer_everything: bool

// Passes over components (ZL_TIMINGS): one each, plus the reruns after a method hint or a rewrite.
@(private)
scc_passes: int

// ---------------------------------------------------------------- holes

@(private)
report_holes :: proc(c: ^Checker) {
	for &h in c.holes {
		c.sink.current = h.file
		n: Namer
		ts := type_string(&c.s, h.ty, &n)
		label := h.name != "" ? fmt.tprintf("?%s", h.name) : "?"
		d := diag.emit(c.sink, .Hole, "Z0501", h.span, fmt.aprintf("hole `%s` has type `%s`", label, ts))
		if node(&c.s, h.ty).kind == .Var {
			diag.with_note(d, "nothing constrains this hole yet: its type will be whatever the surrounding code needs")
		}
		labels := row_labels(&c.s, h.eff)
		if len(labels) > 0 {
			diag.with_note(d, "effects available here: %s", strings.join(labels[:], ", ", context.temp_allocator))
		}
		if h.clause != "" {
			// a plain clause answers the operation; ending the whole `handle` is another kind
			diag.with_note(d, "this clause's value is what `%s` returns to its caller; to end the whole `handle` with a value instead, write the clause `with resume` and leave `resume` uncalled where it should stop", h.clause)
		}
		fits: [dynamic]string
		others: [dynamic]string
		for l in h.in_scope {
			if l.name[0] == '$' do continue
			lt := l.ty
			if l.is_scheme do lt = instantiate(&c.s, l.ty, 99)
			entry := fmt.aprintf("%s: %s", l.name, type_string(&c.s, lt, &n))
			if compatible(&c.s, lt, h.ty) && node(&c.s, lt).kind != .Var do append(&fits, entry)
			else do append(&others, entry)
		}
		// global functions whose result fits
		calls: [dynamic]string
		keys := make([dynamic]string, context.temp_allocator)
		for k, g in c.globals {
			if g.kind == .Fn && g.done && g.file == c.user_file && k != "main" && k != h.decl do append(&keys, k)
		}
		slice.sort(keys[:])
		for k in keys {
			g := c.globals[k]
			ft := instantiate(&c.s, g.ty, 99)
			fn := node(&c.s, ft)
			if fn.kind == .Fun && node(&c.s, fn.a).kind != .Var && compatible(&c.s, fn.a, h.ty) {
				append(&calls, fmt.aprintf("%s : %s", k, type_string(&c.s, g.ty)))
			}
		}
		// a function of a record (`xs.maxBy(?)`): its fields' accessors, `.age`, each a fix
		if fn := node(&c.s, h.ty); fn.kind == .Fun && len(fn.args) == 1 {
			arg := node(&c.s, fn.args[0])
			fields: [dynamic]string
			ctor_types: map[string]string // a named constructor's field types, as declared
			if arg.kind == .Record {
				for l in row_labels(&c.s, arg.a) do if !is_tuple_field(l) do append(&fields, l)
			} else if arg.kind == .Con {
				if ti, ok := c.types[arg.name]; ok && ti.decl != nil && len(ti.decl.ctors) == 1 {
					cd := ti.decl.ctors[0]
					src := c.sink.sources[ti.file].text
					for nm, i in cd.names {
						append(&fields, nm)
						if i < len(cd.fields) && int(cd.fields[i].span.hi) <= len(src) do ctor_types[nm] = src[cd.fields[i].span.lo:cd.fields[i].span.hi]
					}
				}
			}
			ret := node(&c.s, fn.a)
			shown := make([dynamic]string, context.temp_allocator)
			for fname in fields {
				ft, found := Type_Id(0), false
				if arg.kind == .Record do ft, found = row_find(&c.s, arg.a, fname)
				// only accessors whose type fits the result the hole needs
				if found && ret.kind != .Var && !compatible(&c.s, ft, fn.a) do continue
				fts := found ? type_string(&c.s, ft, &n) : ctor_types[fname] if fname in ctor_types else "?"
				append(&shown, fmt.tprintf(".%s: %s", fname, fts))
				diag.with_fix(d, fmt.tprintf("use `.%s`", fname), h.span, fmt.tprintf(".%s", fname), .Review)
			}
			if len(shown) > 0 do diag.with_note(d, "field accessors that fit: %s", strings.join(shown[:], ", ", context.temp_allocator))
		}
		if len(fits) > 0 do diag.with_note(d, "values in scope that fit: %s", strings.join(fits[:], ", ", context.temp_allocator))
		// fields of values in scope that fit (`u.name` for a `String`), each a fix
		if hn := node(&c.s, h.ty); hn.kind != .Var {
			paths := make([dynamic]string, context.temp_allocator)
			for l in h.in_scope {
				if l.name[0] == '$' || l.is_scheme do continue
				ln := node(&c.s, l.ty)
				row: Type_Id
				if ln.kind == .Record {
					row = ln.a
				} else if ln.kind == .Con {
					if ti, ok := c.types[ln.name]; ok && ti.is_record && ti.record != 0 do row = node(&c.s, ti.record).a
				}
				if row == 0 do continue
				for f in row_labels(&c.s, row) {
					if is_tuple_field(f) do continue
					ft, _ := row_find(&c.s, row, f)
					if node(&c.s, ft).kind == .Var || !compatible(&c.s, ft, h.ty) do continue
					p := fmt.aprintf("%s.%s", l.name, f)
					append(&paths, fmt.tprintf("%s: %s", p, type_string(&c.s, ft, &n)))
					if len(paths) <= 3 do diag.with_fix(d, fmt.tprintf("use `%s`", p), h.span, p, .Review)
				}
			}
			if len(paths) > 0 do diag.with_note(d, "fields in scope that fit: %s", strings.join(paths[:], ", ", context.temp_allocator))
		}
		if len(calls) > 0 do diag.with_note(d, "functions returning a fitting type: %s", strings.join(calls[:], "; ", context.temp_allocator))
		if len(others) > 0 do diag.with_note(d, "other values in scope: %s", strings.join(others[:], ", ", context.temp_allocator))
	}
}

// ---------------------------------------------------------------- hand-written instances

// `fn Coin.show(self)`, `compare` and `eq` on a variant type replace the derived Show, Ord
// and Eq (spec §3.8): printing, interpolation, `==`, `<`, `compare` and sorting use them,
// generic code included, since a variant value carries its type. They run implicitly, so
// they must have exactly the instance's type and no effects.
@(private)
check_instances :: proc(c: ^Checker) {
	s := &c.s
	saved := c.level
	c.level = 1
	defer c.level = saved
	for name, ti in c.types {
		if ti.decl == nil || ti.is_alias do continue
		for which in ([]string{"show", "compare", "eq"}) {
			key := dotkey(name, which)
			g, ok := c.globals[key]
			if !ok || g.kind != .Fn || g.fn_decl == nil do continue
			c.cur_file = g.file
			c.sink.current = g.file
			if ti.is_record {
				d := diag.warning(c.sink, "Z0435", g.fn_decl.name_span, "`%s` is a structural record type, so its values don't know they are `%s`: `print`, `==` and `<` won't use `%s.%s`", name, name, name, which)
				diag.with_help(d, "call it explicitly (`x.%s()`), or make `%s` nominal, a variant with one constructor (`%s(cents: Int)` in its body), so the instance applies everywhere", which, name, name)
				continue
			}
			self := owner_type(c, name)
			want: Type_Id
			sig: string
			// the node keeps its argument slice: allocate it, never a stack literal
			one := make([]Type_Id, 1)
			one[0] = self
			two := make([]Type_Id, 2)
			two[0], two[1] = self, self
			switch which {
			case "show":
				want = fun(s, one, s.t_string, s.t_empty_row)
				sig = fmt.tprintf("fn %s.show(self) -> String", name)
			case "compare":
				want = fun(s, two, s.t_int, s.t_empty_row)
				sig = fmt.tprintf("fn %s.compare(a, b) -> Int", name)
			case "eq":
				want = fun(s, two, s.t_bool, s.t_empty_row)
				sig = fmt.tprintf("fn %s.eq(a, b) -> Bool", name)
			}
			got := instantiate(s, g.ty, c.level)
			if !unify(s, got, want) {
				n: Namer
				d := err(c, "Z0434", g.fn_decl.name_span, "`%s` is the instance used implicitly by %s, so it must be `%s` with no effects; it is `%s`", key, which == "show" ? "`print`, interpolation and `show`" : (which == "eq" ? "`==` and `!=`" : "`<`, `compare` and sorting"), sig, type_string(s, g.ty, &n))
				diag.with_help(d, "rename it if it is not meant as the instance")
			}
		}
	}
}

// ---------------------------------------------------------------- record field defaults

// `fontSize: Int = 14` in `type Settings` becomes the function `Settings.$fontSize`, so every
// construction evaluates the default afresh, a generic default is instantiated per use, and a
// reload's state migration can run the *new* generation's defaults (spec §3.3, §11.4).
synthesize_defaults :: proc(m: ^syntax.Module) {
	n := len(m.items)
	for i in 0 ..< n {
		td, ok := m.items[i].(^syntax.Type_Decl)
		if !ok || !td.is_record do continue
		for f in td.fields {
			if f.default == nil do continue
			fd := new(syntax.Fn_Decl)
			fd^ = syntax.Fn_Decl{name = fmt.aprintf("$%s", f.name), owner = td.name, span = f.default.span, name_span = f.span, body = f.default}
			fd.eff_ann = new(syntax.Row_T) // defaults are pure
			if len(td.params) == 0 do fd.ret_ann = f.ty
			append(&m.items, fd)
		}
	}
}

default_key :: proc(type_name, field: string) -> string {
	return fmt.aprintf("%s.$%s", type_name, field)
}

// ---------------------------------------------------------------- effect origins

// The first call in `e` (in evaluation order) whose effects include `label`: where an
// unhandled effect enters `main` or a test, so the diagnostic can point at it. Calls inside a
// `handle` that handles `label` are searched only when nothing outside is found.
effect_origin :: proc(c: ^Checker, e: ^syntax.Expr, label: string) -> (Span, bool) {
	if sp, ok := origin_walk(c, e, label, true); ok do return sp, true
	return origin_walk(c, e, label, false)
}

@(private)
origin_walk :: proc(c: ^Checker, e: ^syntax.Expr, label: string, skip_handled: bool) -> (Span, bool) {
	if e == nil do return {}, false
	walk :: proc(c: ^Checker, xs: []^syntax.Expr, label: string, skip: bool) -> (Span, bool) {
		for x in xs do if sp, ok := origin_walk(c, x, label, skip); ok do return sp, true
		return {}, false
	}
	switch &v in e.v {
	case syntax.Ident_E:
		// a named function used as a value captures its effects here
		if v.res == .Global_Fn {
			if g, ok := c.globals[v.key]; ok && has_label(c, g.ty, label) do return e.span, true
		}
	case syntax.Int_E, syntax.Float_E, syntax.Str_E, syntax.Bool_E, syntax.Unit_E, syntax.Hole_E:
	case syntax.Interp_E:
		return walk(c, v.parts[:], label, skip_handled)
	case syntax.List_E:
		return walk(c, v.elems[:], label, skip_handled)
	case syntax.Record_E:
		if sp, ok := origin_walk(c, v.spread, label, skip_handled); ok do return sp, true
		for f in v.fields do if sp, ok := origin_walk(c, f.value, label, skip_handled); ok do return sp, true
	case syntax.Field_E:
		return origin_walk(c, v.object, label, skip_handled)
	case syntax.Index_E:
		if sp, ok := origin_walk(c, v.object, label, skip_handled); ok do return sp, true
		return origin_walk(c, v.index, label, skip_handled)
	case syntax.Call_E:
		if sp, ok := walk(c, v.args[:], label, skip_handled); ok do return sp, true
		if _, plain := v.callee.v.(syntax.Ident_E); !plain {
			if sp, ok := origin_walk(c, v.callee, label, skip_handled); ok do return sp, true
		}
		#partial switch v.kind {
		case .Global:
			if g, ok := c.globals[v.target]; ok && has_label(c, g.ty, label) do return e.span, true
		case .Op:
			if v.effect == label do return e.span, true
		}
	case syntax.Lambda_E:
		return origin_walk(c, v.body, label, skip_handled)
	case syntax.Binary_E:
		if sp, ok := origin_walk(c, v.lhs, label, skip_handled); ok do return sp, true
		return origin_walk(c, v.rhs, label, skip_handled)
	case syntax.Unary_E:
		return origin_walk(c, v.operand, label, skip_handled)
	case syntax.If_E:
		if sp, ok := origin_walk(c, v.cond, label, skip_handled); ok do return sp, true
		if sp, ok := origin_walk(c, v.then_b, label, skip_handled); ok do return sp, true
		return origin_walk(c, v.else_b, label, skip_handled)
	case syntax.Match_E:
		if sp, ok := origin_walk(c, v.scrutinee, label, skip_handled); ok do return sp, true
		for a in v.arms {
			if sp, ok := origin_walk(c, a.guard, label, skip_handled); ok do return sp, true
			if sp, ok := origin_walk(c, a.body, label, skip_handled); ok do return sp, true
		}
	case syntax.Block_E:
		for st in v.stmts {
			switch s in st {
			case ^syntax.Expr:
				if sp, ok := origin_walk(c, s, label, skip_handled); ok do return sp, true
			case ^syntax.Let_S:
				if sp, ok := origin_walk(c, s.value, label, skip_handled); ok do return sp, true
			case ^syntax.Fn_Decl:
			}
		}
	case syntax.Handle_E:
		handles := false
		for item in v.items {
			switch h in item {
			case ^syntax.Clause:
				if h.effect == label do handles = true
				if sp, ok := origin_walk(c, h.body, label, skip_handled); ok do return sp, true
			case syntax.Handler_Val:
				if h.effect == label do handles = true
			case syntax.Handler_Ref:
				if hi, ok := c.handlers[h.name]; ok && hi.decl != nil {
					if n, isn := hi.decl.effect.v.(syntax.Named_T); isn && n.name == label do handles = true
					// the handler's initialization runs here: its effects enter at this reference
					if sn := node(&c.s, hi.scheme); sn.kind == .Con && len(sn.args) >= 6 {
						for l in row_labels(&c.s, sn.args[5]) do if l == label do return h.span, true
					}
				}
			}
		}
		if !(handles && skip_handled) do return origin_walk(c, v.body, label, skip_handled)
	}
	return {}, false
}

@(private)
has_label :: proc(c: ^Checker, fty: Type_Id, label: string) -> bool {
	fnode := node(&c.s, fty)
	if fnode.kind != .Fun do return false
	for l in row_labels(&c.s, fnode.b) do if l == label do return true
	return false
}

// ---------------------------------------------------------------- operators as abilities (spec §3.8)

// operator_method's name as a method reference (`.add`), without building the string.
operator_method_ref :: proc(op: syntax.Tok) -> string {
	#partial switch op {
	case .Plus:    return ".add"
	case .Minus:   return ".sub"
	case .Star:    return ".mul"
	case .Slash:   return ".div"
	case .Percent: return ".rem"
	}
	return ""
}

// The method an arithmetic operator calls on a type other than `Int` and `Float`.
operator_method :: proc(op: syntax.Tok, unary: bool) -> string {
	if unary do return op == .Minus ? "neg" : ""
	#partial switch op {
	case .Plus:    return "add"
	case .Minus:   return "sub"
	case .Star:    return "mul"
	case .Slash:   return "div"
	case .Percent: return "rem"
	}
	return ""
}

// `a + b` at a type with `fn T.add(a, b)`: becomes that call. The method must take and return
// the type and be pure (an operator never performs effects).
@(private)
operator_call :: proc(c: ^Checker, nc: Num_C, t: Type_Id, name: string) -> bool {
	e := nc.expr
	unary := false
	op: syntax.Tok
	args := make([dynamic]^syntax.Expr)
	#partial switch v in e.v {
	case syntax.Binary_E:
		op = v.op
		append(&args, v.lhs, v.rhs)
	case syntax.Unary_E:
		op = v.op
		unary = true
		append(&args, v.operand)
	case:
		return false
	}
	method := operator_method(op, unary)
	if method == "" do return false
	key := fmt.aprintf("%s.%s", name, method)
	g, ok := c.globals[key]
	if !ok || g.kind != .Fn do return false
	s := &c.s
	saved := c.sink.current
	c.sink.current = nc.file
	defer c.sink.current = saved
	ft := node(s, instantiate(s, g.ty, c.level))
	good := ft.kind == .Fun && len(ft.args) == len(args)
	if good {
		for a in ft.args do if !unify(s, a, t) do good = false
		if !unify(s, ft.a, t) do good = false
	}
	if !good {
		n: Namer
		d := err(c, "Z0219", nc.span, "`%s` can't be an operator: it must take %s `%s` and return one", key, unary ? "one" : "two", type_string(s, t, &n))
		_ = d
		return true
	}
	if len(row_labels(s, ft.b)) > 0 {
		d := err(c, "Z0219", nc.span, "`%s` performs effects, so it can't implement an operator", key)
		diag.with_help(d, "operators are pure; call the method by name where effects are needed: `a.%s(b)`", method)
		return true
	}
	call := syntax.Call_E{callee = syntax.new_expr(e.span, syntax.Ident_E{name = key, res = .Global_Fn, key = key}), kind = .Global, target = key}
	for a in args do append(&call.args, a)
	e.v = call
	return true
}

// `type Meters = distinct Float` keeps its base type's arithmetic (spec §3.7): `Meters.add`
// and the other operator methods are written for it, unless the program wrote its own.
synthesize_distinct_ops :: proc(c: ^Checker, m: ^syntax.Module) {
	has :: proc(m: ^syntax.Module, owner, name: string) -> bool {
		for it in m.items {
			if fd, isf := it.(^syntax.Fn_Decl); isf && fd.owner == owner && fd.name == name do return true
		}
		return false
	}
	add_synth :: proc(c: ^Checker, m: ^syntax.Module, td: ^syntax.Type_Decl, src: string) {
		// spans of synthesized code point at the type declaration
		sub := syntax.parse_module(strings.clone(src), c.sink, m.file)
		for it in sub.items {
			if fd, isf := it.(^syntax.Fn_Decl); isf {
				fd.span = td.span
				fd.name_span = td.span
				reset_spans(fd.body, td.span)
				append(&m.items, fd)
			}
		}
	}
	n := len(m.items)
	for i in 0 ..< n {
		td, ok := m.items[i].(^syntax.Type_Decl)
		if !ok || len(td.ctors) != 1 || td.ctors[0].name != td.name || len(td.ctors[0].fields) != 1 || len(td.params) > 0 do continue
		T := td.name
		if td.is_distinct && m.file != 0 && !has(m, T, "value") {
			// `m.value()`: the wrapped value, the one unwrapping every distinct type has
			add_synth(c, m, td, fmt.tprintf("fn %s.value(a: %s)\n    match a with\n        %s(x) then x\n    end\nend\n", T, T, T))
		}
		base, isn := td.ctors[0].fields[0].v.(syntax.Named_T)
		if !isn || (base.name != "Int" && base.name != "Float") do continue
		// `Time` and `Instant` are points, not quantities: their difference is a `Duration`
		// (`b.since(a)`) and a point moves by one (`t.add(d)`); adding two of them means nothing
		if m.file == 0 && (T == "Time" || T == "Instant") do continue
		src := ""
		bin := [?][2]string{{"add", "+"}, {"sub", "-"}, {"mul", "*"}, {"div", "/"}, {"rem", "%"}}
		for b in bin {
			if has(m, T, b[0]) do continue
			src = fmt.tprintf("%sfn %s.%s(a: %s, b: %s) -> %s\n    match a with\n        %s(x) then\n            match b with\n                %s(y) then %s(x %s y)\n            end\n    end\nend\n", src, T, b[0], T, T, T, T, T, T, b[1])
		}
		if !has(m, T, "neg") {
			src = fmt.tprintf("%sfn %s.neg(a: %s) -> %s\n    match a with\n        %s(x) then %s(-x)\n    end\nend\n", src, T, T, T, T, T)
		}
		if src != "" do add_synth(c, m, td, src)
	}
}

// Points every expression and pattern in `e` at `span` (for synthesized code).
@(private)
reset_spans :: proc(e: ^syntax.Expr, span: Span) {
	if e == nil do return
	e.span = span
	switch &v in e.v {
	case syntax.Ident_E, syntax.Int_E, syntax.Float_E, syntax.Str_E, syntax.Bool_E, syntax.Unit_E, syntax.Hole_E:
	case syntax.Interp_E:
		for x in v.parts do reset_spans(x, span)
	case syntax.List_E:
		for x in v.elems do reset_spans(x, span)
	case syntax.Record_E:
		reset_spans(v.spread, span)
		for f in v.fields do reset_spans(f.value, span)
	case syntax.Field_E:
		reset_spans(v.object, span)
	case syntax.Index_E:
		reset_spans(v.object, span)
		reset_spans(v.index, span)
	case syntax.Call_E:
		reset_spans(v.callee, span)
		for a in v.args do reset_spans(a, span)
	case syntax.Lambda_E:
		reset_spans(v.body, span)
	case syntax.Binary_E:
		reset_spans(v.lhs, span)
		reset_spans(v.rhs, span)
	case syntax.Unary_E:
		reset_spans(v.operand, span)
	case syntax.If_E:
		reset_spans(v.cond, span)
		reset_spans(v.then_b, span)
		reset_spans(v.else_b, span)
	case syntax.Match_E:
		reset_spans(v.scrutinee, span)
		for &a in v.arms {
			reset_pat(a.pat, span)
			reset_spans(a.guard, span)
			reset_spans(a.body, span)
		}
	case syntax.Block_E:
		for st in v.stmts {
			switch x in st {
			case ^syntax.Expr:    reset_spans(x, span)
			case ^syntax.Let_S:   x.span = span; x.name_span = span; reset_spans(x.value, span)
			case ^syntax.Fn_Decl: reset_spans(x.body, span)
			}
		}
	case syntax.Handle_E:
		reset_spans(v.body, span)
	}
	reset_pat :: proc(p: ^syntax.Pattern, span: Span) {
		if p == nil do return
		p.span = span
		#partial switch &v in p.v {
		case syntax.Ctor_P:
			for a in v.args do reset_pat(a, span)
		case syntax.Or_P:
			for a in v.alts do reset_pat(a, span)
		}
	}
}

// `_name` or `Type._name`: a private helper of the module that declares it.
is_private_name :: proc(name: string) -> bool {
	dot := strings.last_index_byte(name, '.')
	return strings.has_prefix(name[dot + 1:], "_")
}

// The key of the prelude's `name`, even when the program declares its own `name`.
prelude_key :: proc(c: ^Checker, name: string) -> string {
	if nk, shadowed := c.prelude_shadowed[name]; shadowed do return nk
	return name
}

// The type names an annotation mentions (dependency edges to their field defaults).
collect_type_refs :: proc(t: ^syntax.Type_Expr, refs: ^map[string]bool) {
	if t == nil do return
	switch v in t.v {
	case syntax.Named_T:
		refs[v.name] = true
		for a in v.args do collect_type_refs(a, refs)
	case syntax.Fun_T:
		for p in v.params do collect_type_refs(p, refs)
		collect_type_refs(v.ret, refs)
	case syntax.Record_T:
		for f in v.fields do collect_type_refs(f.ty, refs)
	case syntax.Unit_T, syntax.Var_T:
	}
}

// ---------------------------------------------------------------- generic arithmetic (spec §3.8)

// `fn double(x) x + x end`: when the operand type is a variable of the declaration's own type,
// the declaration stays generic, constrained to types with the operator (`Int`, `Float`, or a
// type with `T.add`), checked at every use. The operator dispatches on the value at run time to
// the type's method (`Int.add`, `Vec2.add`; zvm compile_binary, t0 eval). Returns false
// when the variable is local to the body (then it is `Int`, compiled to plain arithmetic).
@(private)
generic_arith :: proc(c: ^Checker, nc: Num_C, t: Type_Id) -> bool {
	if nc.decl == "" || nc.expr == nil do return false
	g, ok := c.globals[nc.decl]
	if !ok || g.kind != .Fn || !type_mentions(&c.s, g.ty, t) do return false
	method := ""
	args := make([dynamic]^syntax.Expr)
	#partial switch v in nc.expr.v {
	case syntax.Binary_E:
		method = operator_method(v.op, false)
		append(&args, v.lhs, v.rhs)
	case syntax.Unary_E:
		method = operator_method(v.op, true)
		append(&args, v.operand)
	}
	if method == "" do return false
	// the expression stays as written (a component may be inferred again); the compiler sees
	// an operand type that is a variable and dispatches on the value (zvm compile, t0 eval)
	append(&c.constraints, Constraint{ty = t, ability = strings.concatenate({"+", method}), span = nc.span, file = nc.file, decl = nc.decl})
	return true
}

// Whether variable `v` occurs in type `t`.
type_mentions :: proc(s: ^Store, t: Type_Id, v: Type_Id) -> bool {
	r := resolve(s, t)
	if r == v do return true
	n := s.nodes[r]
	#partial switch n.kind {
	case .Con:
		for a in n.args do if type_mentions(s, a, v) do return true
	case .Fun:
		for a in n.args do if type_mentions(s, a, v) do return true
		return type_mentions(s, n.a, v)
	case .Record:
		return type_mentions(s, n.a, v)
	case .Row_Ext:
		return type_mentions(s, n.a, v) || type_mentions(s, n.b, v)
	}
	return false
}

// A use of generic arithmetic at type `name`: `Int`, `Float`, or a type with the method.
@(private)
check_arith :: proc(c: ^Checker, name, method: string, span: Span) {
	if name == "Int" || name == "Float" do return
	if g, ok := c.globals[dotkey(name, method)]; ok && g.kind == .Fn do return
	sym := "+"
	switch method {
	case "sub": sym = "-"
	case "mul": sym = "*"
	case "div": sym = "/"
	case "rem": sym = "%"
	case "neg": sym = "unary -"
	}
	d := err(c, "Z0305", span, "this uses `%s` on `%s`, which has no `%s.%s`", sym, display_type_name(name), display_type_name(name), method)
	if method == "neg" do diag.with_help(d, "give `%s` the operator: `fn %s.neg(a) -> %s ... end` (spec §3.8)", name, name, name)
	else do diag.with_help(d, "give `%s` the operator: `fn %s.%s(a, b: %s) -> %s ... end` (spec §3.8)", name, name, method, name, name)
}

// The span of a one-character operator between two operands' spans, read from the source.
@(private)
operator_span :: proc(c: ^Checker, lo, hi: u32, ch: u8) -> (Span, bool) {
	src := c.sink.sources[c.sink.current].text
	for i := lo; i < hi && int(i) < len(src); i += 1 {
		if src[i] == ch do return Span{i, i + 1}, true
	}
	return {}, false
}

// The last part of a possibly module-qualified name: `Log` for `net::Log`.
short_name :: proc(name: string) -> string {
	n := display_type_name(name)
	if i := strings.last_index_byte(n, '.'); i >= 0 do return n[i + 1:]
	return n
}

// `UiCells.cell(init)` → `UiCells.cellAt(init, "<site>")` in the program's own functions: a
// state cell is keyed by its anchored call site (`syntax.ui_cell_sites`), rooted at the
// function's module-qualified name, so editing a component keeps each cell's state (§11.2,
// §11.4). Both engines run the rewritten call.
@(private)
key_ui_cells :: proc(c: ^Checker) {
	// keying walks every function, building a site name per block: only files that can hold
	// such a call (their text mentions `cell`) are walked
	maybe := make(map[int]bool, 8, context.temp_allocator)
	for src, f in c.sink.sources do if f != 0 && strings.contains(src.text, "cell") do maybe[f] = true
	if len(maybe) == 0 do return
	for key, g in c.globals {
		if g.kind != .Fn || g.file == 0 || g.fn_decl == nil || g.fn_decl.body == nil do continue
		if !(g.file in maybe) do continue
		sites := syntax.ui_cell_sites(g.fn_decl.body, key, context.temp_allocator)
		for e, site in sites {
			call := &e.v.(syntax.Call_E)
			fe := &call.callee.v.(syntax.Field_E)
			fe.name = "cellAt"
			append(&call.args, syntax.new_expr(e.span, syntax.Str_E{value = strings.clone(site)}))
		}
	}
}
