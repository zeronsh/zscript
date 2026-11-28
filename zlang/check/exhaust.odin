package check

import "../diag"
import "../syntax"
import "core:fmt"
import "core:strings"

// Exhaustiveness via the classic "missing pattern" algorithm (Maranget 2007). Each pattern is
// lowered to a constructor/wildcard/literal form; the algorithm returns a witness of a value
// no arm matches, which goes straight into the diagnostic and its fix.

Pat_Kind :: enum u8 {
	Wild,
	Ctor, // includes Bool (true/false), List ([] and ::), user constructors
	Lit,  // infinite domains: Int, String
	Or,   // alternatives (args); expanded into one row each wherever it heads a row
}

SPat :: struct {
	kind:  Pat_Kind,
	name:  string,       // ctor name or literal text
	group: string,       // type the ctor belongs to ("Bool", "List", user type)
	args:  []^SPat,
}

WILD := SPat{kind = .Wild}

@(private)
lower_pat :: proc(c: ^Checker, p: ^syntax.Pattern) -> ^SPat {
	out := new(SPat, context.temp_allocator)
	switch v in p.v {
	case syntax.Wild_P, syntax.Bind_P, syntax.Unit_P:
		out.kind = .Wild
	case syntax.Int_P:
		out^ = SPat{kind = .Lit, name = fmt.tprintf("%d", v.value)}
	case syntax.Str_P:
		out^ = SPat{kind = .Lit, name = fmt.tprintf("%q", v.value)}
	case syntax.Bool_P:
		out^ = SPat{kind = .Ctor, name = v.value ? "true" : "false", group = "Bool"}
	case syntax.Ctor_P:
		ci, ok := lookup_ctor(c, v.name)
		if !ok {
			out.kind = .Wild
			return out
		}
		args := make([]^SPat, ci.arity, context.temp_allocator)
		for i in 0 ..< ci.arity {
			args[i] = i < len(v.args) ? lower_pat(c, v.args[i]) : &WILD
		}
		out^ = SPat{kind = .Ctor, name = ci.key, group = ci.type_name, args = args}
	case syntax.Record_P:
		// A record type has exactly one constructor. Its fields are aligned to the field
		// universe of the match (every field any record pattern in it names); a field this
		// pattern leaves out is a wildcard, which is what omitting it means.
		args := make([]^SPat, len(c.rec_fields), context.temp_allocator)
		for name, i in c.rec_fields {
			args[i] = &WILD
			for f in v.fields do if f.name == name do args[i] = lower_pat(c, f.pat)
		}
		out^ = SPat{kind = .Ctor, name = "{}", group = "$record", args = args}
	case syntax.List_P:
		tail: ^SPat = v.rest != nil ? lower_pat(c, v.rest) : nil
		if tail == nil {
			tail = new(SPat, context.temp_allocator)
			tail^ = SPat{kind = .Ctor, name = "[]", group = "List"}
		}
		for i := len(v.elems) - 1; i >= 0; i -= 1 {
			cons := new(SPat, context.temp_allocator)
			args := make([]^SPat, 2, context.temp_allocator)
			args[0] = lower_pat(c, v.elems[i])
			args[1] = tail
			cons^ = SPat{kind = .Ctor, name = "::", group = "List", args = args}
			tail = cons
		}
		return tail
	case syntax.Or_P:
		alts := make([]^SPat, len(v.alts), context.temp_allocator)
		for a, i in v.alts do alts[i] = lower_pat(c, a)
		out^ = SPat{kind = .Or, args = alts}
	}
	return out
}

// Rows with an or-pattern at their head become one row per alternative (Maranget's rule).
@(private)
expand_or :: proc(rows: [dynamic]Row) -> [dynamic]Row {
	has := false
	for r in rows do if len(r) > 0 && r[0].kind == .Or do has = true
	if !has do return rows
	out: [dynamic]Row
	out.allocator = context.temp_allocator
	add :: proc(out: ^[dynamic]Row, r: Row) {
		if r[0].kind != .Or {
			append(out, r)
			return
		}
		for alt in r[0].args {
			nr := make([]^SPat, len(r), context.temp_allocator)
			copy(nr, r)
			nr[0] = alt
			add(out, nr)
		}
	}
	for r in rows do add(&out, r)
	return out
}

BOOL_CTORS := [2]string{"false", "true"}
REC_CTOR := [1]string{"{}"}

// The field universe of a match: every field named by a record pattern in `pats`, sorted.
set_record_universe :: proc(c: ^Checker, pats: []^syntax.Pattern) {
	clear(&c.rec_fields)
	walk :: proc(c: ^Checker, p: ^syntax.Pattern) {
		if p == nil do return
		#partial switch v in p.v {
		case syntax.Record_P:
			for f in v.fields {
				found := false
				for n in c.rec_fields do if n == f.name do found = true
				if !found do append(&c.rec_fields, f.name)
				walk(c, f.pat)
			}
		case syntax.Ctor_P:
			for a in v.args do walk(c, a)
		case syntax.List_P:
			for x in v.elems do walk(c, x)
			walk(c, v.rest)
		case syntax.Or_P:
			for a in v.alts do walk(c, a)
		}
	}
	for p in pats do walk(c, p)
	for i in 1 ..< len(c.rec_fields) {
		for j := i; j > 0 && c.rec_fields[j] < c.rec_fields[j - 1]; j -= 1 {
			c.rec_fields[j], c.rec_fields[j - 1] = c.rec_fields[j - 1], c.rec_fields[j]
		}
	}
}
LIST_CTORS := [2]string{"[]", "::"}
ARITY_00 := [2]int{0, 0}
ARITY_02 := [2]int{0, 2}

@(private)
group_ctors :: proc(c: ^Checker, group: string) -> (names: []string, arities: []int) {
	switch group {
	case "Bool":
		return BOOL_CTORS[:], ARITY_00[:]
	case "List":
		return LIST_CTORS[:], ARITY_02[:]
	case "$record":
		ar := make([]int, 1, context.temp_allocator)
		ar[0] = len(c.rec_fields)
		return REC_CTOR[:], ar
	}
	ti := c.types[group]
	names = make([]string, len(ti.ctors), context.temp_allocator)
	ar := make([]int, len(names), context.temp_allocator)
	for n, i in ti.ctors {
		ci := c.ctors[dotkey(group, n)]
		names[i] = ci.key
		ar[i] = ci.arity
	}
	return names, ar
}

Row :: []^SPat

// Returns a witness vector of length n not matched by any row (found = true), or found =
// false if the rows are exhaustive.
@(private)
missing :: proc(c: ^Checker, rows0: [dynamic]Row, n: int) -> (witness: []^SPat, found: bool) {
	if n == 0 {
		return nil, len(rows0) == 0
	}
	rows := expand_or(rows0)
	// constructors present in the first column
	group := ""
	present: Name_Set
	has_lit := false
	for r in rows {
		h := r[0]
		if h.kind == .Ctor {
			group = h.group
			name_set_add(&present, h.name)
		} else if h.kind == .Lit {
			has_lit = true
		}
	}
	if group != "" {
		names, arities := group_ctors(c, group)
		complete := true
		for nm in names do if !name_set_has(&present, nm) do complete = false
		if complete {
			for nm, i in names {
				a := arities[i]
				spec: [dynamic]Row
				spec.allocator = context.temp_allocator
				for r in rows {
					h := r[0]
					if h.kind == .Ctor && h.name == nm {
						nr := make([]^SPat, a + len(r) - 1, context.temp_allocator)
						copy(nr[:a], h.args)
						copy(nr[a:], r[1:])
						append(&spec, nr)
					} else if h.kind == .Wild {
						nr := make([]^SPat, a + len(r) - 1, context.temp_allocator)
						for j in 0 ..< a do nr[j] = &WILD
						copy(nr[a:], r[1:])
						append(&spec, nr)
					}
				}
				if w, ok := missing(c, spec, a + n - 1); ok {
					head := new(SPat, context.temp_allocator)
					head^ = SPat{kind = .Ctor, name = nm, group = group, args = w[:a]}
					out := make([]^SPat, n, context.temp_allocator)
					out[0] = head
					copy(out[1:], w[a:])
					return out, true
				}
			}
			return nil, false
		}
	}
	// default matrix: rows whose head is a wildcard
	def: [dynamic]Row
	def.allocator = context.temp_allocator
	for r in rows do if r[0].kind == .Wild do append(&def, r[1:])
	w, ok := missing(c, def, n - 1)
	if !ok do return nil, false
	head := &WILD
	if group != "" {
		names, arities := group_ctors(c, group)
		for nm, i in names {
			if !name_set_has(&present, nm) {
				hp := new(SPat, context.temp_allocator)
				args := make([]^SPat, arities[i], context.temp_allocator)
				for j in 0 ..< arities[i] do args[j] = &WILD
				hp^ = SPat{kind = .Ctor, name = nm, group = group, args = args}
				head = hp
				break
			}
		}
	}
	_ = has_lit
	out := make([]^SPat, n, context.temp_allocator)
	out[0] = head
	copy(out[1:], w)
	return out, true
}

// field names for printing record witnesses (the universe of the match being reported)
c_rec_fields_for_print: []string

@(private)
spat_string :: proc(c: ^Checker, b: ^strings.Builder, p: ^SPat) {
	switch p.kind {
	case .Wild, .Lit:
		strings.write_string(b, "_")
	case .Or:
		for a, i in p.args {
			if i > 0 do strings.write_string(b, " | ")
			spat_string(c, b, a)
		}
	case .Ctor:
		if p.group == "List" {
			if p.name == "[]" {
				strings.write_string(b, "[]")
				return
			}
			strings.write_byte(b, '[')
			cur := p
			first := true
			for cur.kind == .Ctor && cur.name == "::" {
				if !first do strings.write_string(b, ", ")
				first = false
				spat_string(c, b, cur.args[0])
				cur = cur.args[1]
			}
			if !(cur.kind == .Ctor && cur.name == "[]") {
				strings.write_string(b, ", ...")
				if cur.kind != .Wild do spat_string(c, b, cur)
				else do strings.write_string(b, "_")
			}
			strings.write_byte(b, ']')
			return
		}
		if p.group == "$record" {
			// a tuple `(a, b)` when the fields are `_0, _1, …`, else `{ f: …, … }`
			tuple := len(p.args) > 0
			for name, i in c_rec_fields_for_print do if name != fmt.tprintf("_%d", i) do tuple = false
			strings.write_string(b, tuple ? "(" : "{ ")
			for a, i in p.args {
				if i > 0 do strings.write_string(b, ", ")
				if !tuple do fmt.sbprintf(b, "%s: ", c_rec_fields_for_print[i])
				spat_string(c, b, a)
			}
			strings.write_string(b, tuple ? ")" : " }")
			return
		}
		strings.write_string(b, p.group == "Bool" ? p.name : ctor_display(c, p.name))
		if len(p.args) > 0 {
			strings.write_byte(b, '(')
			for a, i in p.args {
				if i > 0 do strings.write_string(b, ", ")
				spat_string(c, b, a)
			}
			strings.write_byte(b, ')')
		}
	}
}

check_exhaustive :: proc(c: ^Checker, e: ^syntax.Expr, v: ^syntax.Match_E, scrut: Type_Id) {
	rows: [dynamic]Row
	rows.allocator = context.temp_allocator
	pats := make([dynamic]^syntax.Pattern, context.temp_allocator)
	for arm in v.arms do append(&pats, arm.pat)
	set_record_universe(c, pats[:])
	c_rec_fields_for_print = c.rec_fields[:]
	for arm in v.arms {
		r := make([]^SPat, 1, context.temp_allocator)
		r[0] = lower_pat(c, arm.pat)
		// unreachable-arm check: is this arm useful given the previous ones?
		if len(rows) > 0 {
			if w := missing_with(c, rows, r); w == false {
				d := diag.warning(c.sink, "Z0308", arm.pat.span, "this arm can never match: earlier arms already cover it")
				diag.with_help(d, "remove it, or move it above the arm that covers it")
			}
		}
		// a guarded arm may decline any value, so it covers nothing
		if arm.guard == nil do append(&rows, r)
	}
	w, found := missing(c, rows, 1)
	if !found do return
	b := strings.builder_make()
	spat_string(c, &b, w[0])
	wit := strings.to_string(b)
	n: Namer
	if v.binding {
		d := err(c, "Z0313", v.arms[0].pat.span, "this pattern doesn't match every value: `%s` would bind nothing (the value has type `%s`)", wit, type_string(&c.s, scrut, &n))
		diag.with_help(d, "a binding's pattern must always match; use `match` with an arm for the other values, or `if x is %s then …`", spat_debug_hint(c, v.arms[0].pat))
		return
	}
	d := err(c, "Z0307", v.scrutinee.span, "`match` is not exhaustive: `%s` is not covered (scrutinee type `%s`)", wit, type_string(&c.s, scrut, &n))
	diag.with_help(d, "add an arm for `%s`, or a final `_ then ...` arm if the remaining cases share one behaviour", wit)
	diag.with_fix(d, fmt.tprintf("add an arm for `%s`", wit), Span{e.span.hi - 3, e.span.hi - 3}, fmt.tprintf("    %s then ?\n    ", wit), .Review)
}

// Is `r` useful with respect to `rows` (i.e. matches some value none of `rows` matches)?
// Implemented by asking whether rows ∪ {} misses something that r covers: we check that
// `rows` alone misses a value of r's shape by specializing the matrix to r's constructors.
@(private)
missing_with :: proc(c: ^Checker, rows: [dynamic]Row, r: Row) -> bool {
	return useful(c, rows, r)
}

@(private)
useful :: proc(c: ^Checker, rows0: [dynamic]Row, q: Row) -> bool {
	if len(q) == 0 do return len(rows0) == 0
	rows := expand_or(rows0)
	h := q[0]
	switch h.kind {
	case .Or:
		for alt in h.args {
			nq := make([]^SPat, len(q), context.temp_allocator)
			copy(nq, q)
			nq[0] = alt
			if useful(c, rows, nq) do return true
		}
		return false
	case .Ctor:
		spec := specialize(c, rows, h.name, len(h.args))
		nq := make([]^SPat, len(h.args) + len(q) - 1, context.temp_allocator)
		copy(nq[:len(h.args)], h.args)
		copy(nq[len(h.args):], q[1:])
		return useful(c, spec, nq)
	case .Lit:
		spec: [dynamic]Row
		spec.allocator = context.temp_allocator
		for r in rows {
			if r[0].kind == .Wild || (r[0].kind == .Lit && r[0].name == h.name) do append(&spec, r[1:])
		}
		return useful(c, spec, q[1:])
	case .Wild:
		group := ""
		present: Name_Set
		for r in rows {
			if r[0].kind == .Ctor {
				group = r[0].group
				name_set_add(&present, r[0].name)
			}
		}
		if group != "" {
			names, arities := group_ctors(c, group)
			complete := true
			for nm in names do if !name_set_has(&present, nm) do complete = false
			if complete {
				for nm, i in names {
					spec := specialize(c, rows, nm, arities[i])
					nq := make([]^SPat, arities[i] + len(q) - 1, context.temp_allocator)
					for j in 0 ..< arities[i] do nq[j] = &WILD
					copy(nq[arities[i]:], q[1:])
					if useful(c, spec, nq) do return true
				}
				return false
			}
		}
		def: [dynamic]Row
		def.allocator = context.temp_allocator
		for r in rows do if r[0].kind == .Wild do append(&def, r[1:])
		return useful(c, def, q[1:])
	}
	return true
}

@(private)
specialize :: proc(c: ^Checker, rows: [dynamic]Row, name: string, arity: int) -> [dynamic]Row {
	out: [dynamic]Row
	out.allocator = context.temp_allocator
	for r in rows {
		h := r[0]
		if h.kind == .Ctor && h.name == name {
			nr := make([]^SPat, arity + len(r) - 1, context.temp_allocator)
			copy(nr[:arity], h.args)
			copy(nr[arity:], r[1:])
			append(&out, nr)
		} else if h.kind == .Wild {
			nr := make([]^SPat, arity + len(r) - 1, context.temp_allocator)
			for j in 0 ..< arity do nr[j] = &WILD
			copy(nr[arity:], r[1:])
			append(&out, nr)
		}
	}
	return out
}

// The pattern's source-like text for a hint.
@(private)
spat_debug_hint :: proc(c: ^Checker, p: ^syntax.Pattern) -> string {
	b := strings.builder_make(context.temp_allocator)
	spat_string(c, &b, lower_pat(c, p))
	return strings.to_string(b)
}

// The constructor names seen in a column: a handful, so kept in place and searched in order
// (a map per step of the matrix recursion was most of what this checker allocated).
@(private)
Name_Set :: struct {
	names: [16]string,
	n:     int,
	more:  map[string]bool, // past 16 (temporary memory)
}

@(private)
name_set_add :: proc(s: ^Name_Set, name: string) {
	if name_set_has(s, name) do return
	if s.n < len(s.names) {
		s.names[s.n] = name
		s.n += 1
		return
	}
	if s.more == nil do s.more = make(map[string]bool, 16, context.temp_allocator)
	s.more[name] = true
}

@(private)
name_set_has :: proc(s: ^Name_Set, name: string) -> bool {
	for i in 0 ..< s.n do if s.names[i] == name do return true
	return s.more != nil && name in s.more
}
