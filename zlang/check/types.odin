// Package check: Hindley–Milner inference with level-based generalization, row-polymorphic
// records and effects (scoped labels, Leijen 2005), and lexical capability semantics for
// effects (spec §4.2). Types are u32 handles into a struct-of-arrays-style store.
package check

import "../syntax"

Type_Id :: syntax.Type_Id

Kind :: enum u8 {
	Invalid,
	Var,       // unification variable (also row variables when is_row)
	Con,       // named constructor: Int, List<T>, user types; also internal tuples "$args"
	Fun,       // params → ret ! eff
	Record,    // { row }
	Row_Empty,
	Row_Ext,   // label: payload | rest
	Error,     // absorbs everything; prevents cascading diagnostics
}

GENERIC :: max(u32)

Node :: struct {
	kind:   Kind,
	is_row: bool,
	lit:    bool,     // Var: an integer literal's type (Int unless something makes it Float)
	level:  u32,      // Var: binding level (GENERIC once generalized)
	link:   Type_Id,  // Var: bound target, 0 if unbound
	name:   string,   // Con name / Row_Ext label
	args:   []Type_Id, // Con args / Fun params
	a, b:   Type_Id,   // Fun: ret, eff. Row_Ext: payload, rest. Record: row
}

Store :: struct {
	nodes: [dynamic]Node,
	// interned primitives
	t_int, t_float, t_bool, t_string, t_unit, t_empty_row, t_error: Type_Id,
	// declared record types without parameters, used to print `User` instead of its fields
	aliases: [dynamic]Alias,
}

Alias :: struct {
	name: string,
	ty:   Type_Id,
}

// Structural equality without binding (variables equal only to themselves).
types_equal :: proc(s: ^Store, a, b: Type_Id, depth := 0) -> bool {
	if depth > 32 do return false
	a := resolve(s, a)
	b := resolve(s, b)
	if a == b do return true
	na := s.nodes[a]
	nb := s.nodes[b]
	if na.kind != nb.kind do return false
	#partial switch na.kind {
	case .Con:
		if na.name != nb.name || len(na.args) != len(nb.args) do return false
		for i in 0 ..< len(na.args) do if !types_equal(s, na.args[i], nb.args[i], depth + 1) do return false
		return true
	case .Fun:
		if len(na.args) != len(nb.args) do return false
		for i in 0 ..< len(na.args) do if !types_equal(s, na.args[i], nb.args[i], depth + 1) do return false
		return types_equal(s, na.a, nb.a, depth + 1) && types_equal(s, na.b, nb.b, depth + 1)
	case .Record:
		return types_equal(s, na.a, nb.a, depth + 1)
	case .Row_Empty:
		return true
	case .Row_Ext:
		// order-insensitive for distinct labels
		p, rest, ok := row_find_rest(s, b, na.name)
		if !ok do return false
		return types_equal(s, na.a, p, depth + 1) && types_equal(s, na.b, rest, depth + 1)
	}
	return false
}

@(private)
row_find_rest :: proc(s: ^Store, r: Type_Id, l: string) -> (payload, rest: Type_Id, ok: bool) {
	r := resolve(s, r)
	n := s.nodes[r]
	if n.kind != .Row_Ext do return 0, 0, false
	if n.name == l do return n.a, n.b, true
	p, rest2, ok2 := row_find_rest(s, n.b, l)
	if !ok2 do return 0, 0, false
	// rebuild without l (display-only helper: allocation is fine)
	return p, row_ext(s, n.name, n.a, rest2), true
}

store_init :: proc(s: ^Store) {
	append(&s.nodes, Node{}) // index 0 = invalid
	s.t_int = con(s, "Int")
	s.t_float = con(s, "Float")
	s.t_bool = con(s, "Bool")
	s.t_string = con(s, "String")
	s.t_unit = con(s, "Unit")
	s.t_empty_row = add(s, Node{kind = .Row_Empty})
	s.t_error = add(s, Node{kind = .Error})
}

add :: proc(s: ^Store, n: Node) -> Type_Id {
	append(&s.nodes, n)
	return Type_Id(len(s.nodes) - 1)
}

new_var :: proc(s: ^Store, level: u32, is_row := false) -> Type_Id {
	return add(s, Node{kind = .Var, level = level, is_row = is_row})
}

con :: proc(s: ^Store, name: string, args: ..Type_Id) -> Type_Id {
	a := make([]Type_Id, len(args))
	copy(a, args)
	return add(s, Node{kind = .Con, name = name, args = a})
}

con_slice :: proc(s: ^Store, name: string, args: []Type_Id) -> Type_Id {
	a := make([]Type_Id, len(args)) // the node keeps its own copy (as `con` and `fun` do)
	copy(a, args)
	return add(s, Node{kind = .Con, name = name, args = a})
}

fun :: proc(s: ^Store, params: []Type_Id, ret, eff: Type_Id) -> Type_Id {
	// the node keeps its own copy: callers may pass a temporary (even a stack literal)
	args := make([]Type_Id, len(params))
	copy(args, params)
	return add(s, Node{kind = .Fun, args = args, a = ret, b = eff})
}

record :: proc(s: ^Store, row: Type_Id) -> Type_Id {
	return add(s, Node{kind = .Record, a = row})
}

row_ext :: proc(s: ^Store, label: string, payload, rest: Type_Id) -> Type_Id {
	return add(s, Node{kind = .Row_Ext, is_row = true, name = label, a = payload, b = rest})
}

list_of :: proc(s: ^Store, elem: Type_Id) -> Type_Id {
	return con(s, "List", elem)
}

resolve :: proc(s: ^Store, t: Type_Id) -> Type_Id {
	t := t
	for {
		n := &s.nodes[t]
		if n.kind != .Var || n.link == 0 do return t
		// path compression
		next := n.link
		nn := &s.nodes[next]
		if nn.kind == .Var && nn.link != 0 do n.link = nn.link
		t = next
	}
}

// Returns a *copy*: a pointer into `nodes` would dangle as soon as a new type is allocated
// (the array grows), and almost every caller allocates before it is done reading.
node :: proc(s: ^Store, t: Type_Id) -> Node {
	return s.nodes[resolve(s, t)]
}

// ---------------------------------------------------------------- unification

@(private)
occurs_adjust :: proc(s: ^Store, v: Type_Id, t: Type_Id, level: u32) -> bool {
	t := resolve(s, t)
	if t == v do return true
	n := &s.nodes[t]
	switch n.kind {
	case .Var:
		if n.level != GENERIC && n.level > level do n.level = level
	case .Con, .Fun:
		for a in n.args do if occurs_adjust(s, v, a, level) do return true
		if n.kind == .Fun {
			if occurs_adjust(s, v, n.a, level) do return true
			if occurs_adjust(s, v, n.b, level) do return true
		}
	case .Record:
		return occurs_adjust(s, v, n.a, level)
	case .Row_Ext:
		if occurs_adjust(s, v, n.a, level) do return true
		return occurs_adjust(s, v, n.b, level)
	case .Invalid, .Row_Empty, .Error:
	}
	return false
}

@(private)
bind :: proc(s: ^Store, v, t: Type_Id) -> bool {
	vn := &s.nodes[v]
	if vn.lit {
		// an integer literal is an `Int` or a `Float`, nothing else
		tn := s.nodes[t]
		if tn.kind != .Var && tn.kind != .Error && !(tn.kind == .Con && (tn.name == "Int" || tn.name == "Float")) do return false
	}
	if occurs_adjust(s, v, t, vn.level) do return false
	s.nodes[v].link = t
	// a literal's variable joined to another variable makes that one a literal's too
	if vn.lit && s.nodes[t].kind == .Var do s.nodes[t].lit = true
	return true
}

unify :: proc(s: ^Store, a, b: Type_Id) -> bool {
	a := resolve(s, a)
	b := resolve(s, b)
	if a == b do return true
	na := s.nodes[a]
	nb := s.nodes[b]
	if na.kind == .Error || nb.kind == .Error do return true
	if na.kind == .Var do return bind(s, a, b)
	if nb.kind == .Var do return bind(s, b, a)
	#partial switch na.kind {
	case .Con:
		if nb.kind != .Con || na.name != nb.name || len(na.args) != len(nb.args) do return false
		for i in 0 ..< len(na.args) do if !unify(s, na.args[i], nb.args[i]) do return false
		return true
	case .Fun:
		if nb.kind != .Fun || len(na.args) != len(nb.args) do return false
		for i in 0 ..< len(na.args) do if !unify(s, na.args[i], nb.args[i]) do return false
		if !unify(s, na.a, nb.a) do return false
		return unify(s, na.b, nb.b)
	case .Record:
		if nb.kind != .Record do return false
		return unify(s, na.a, nb.a)
	case .Row_Empty:
		return nb.kind == .Row_Empty
	case .Row_Ext:
		if nb.kind != .Row_Ext && nb.kind != .Row_Empty do return false
		return unify_row(s, a, b)
	}
	return false
}

row_tail :: proc(s: ^Store, r: Type_Id) -> Type_Id {
	r := resolve(s, r)
	for s.nodes[r].kind == .Row_Ext do r = resolve(s, s.nodes[r].b)
	return r
}

// Rewrites `r` so that label `l` is at its head; returns the payload and remaining row.
@(private)
rewrite_row :: proc(s: ^Store, r: Type_Id, l: string) -> (payload, rest: Type_Id, ok: bool) {
	r := resolve(s, r)
	n := s.nodes[r]
	#partial switch n.kind {
	case .Row_Ext:
		if n.name == l do return n.a, n.b, true
		p, rest2, ok2 := rewrite_row(s, n.b, l)
		if !ok2 do return 0, 0, false
		return p, row_ext(s, n.name, n.a, rest2), true
	case .Var:
		beta := new_var(s, n.level)
		gamma := new_var(s, n.level, true)
		ext := row_ext(s, l, beta, gamma) // may grow s.nodes: never assign through an address taken before
		s.nodes[r].link = ext
		return beta, gamma, true
	case .Error:
		return s.t_error, s.t_error, true
	}
	return 0, 0, false
}

@(private)
unify_row :: proc(s: ^Store, a, b: Type_Id) -> bool {
	na := s.nodes[a]
	if s.nodes[b].kind == .Row_Empty do return false
	tail := row_tail(s, na.b)
	p2, rest2, ok := rewrite_row(s, b, na.name)
	if !ok do return false
	// side condition (Leijen): the rewrite must not have bound a's own tail
	if s.nodes[tail].kind == .Var && resolve(s, tail) != tail do return false
	if !unify(s, na.a, p2) do return false
	return unify(s, na.b, rest2)
}

// Does row `r` (resolved so far) contain label `l`? Returns its payload.
row_find :: proc(s: ^Store, r: Type_Id, l: string) -> (Type_Id, bool) {
	r := resolve(s, r)
	for s.nodes[r].kind == .Row_Ext {
		if s.nodes[r].name == l do return s.nodes[r].a, true
		r = resolve(s, s.nodes[r].b)
	}
	return 0, false
}

// ---------------------------------------------------------------- generalization

// Marks every unbound variable with level > `level` as generic, in place.
generalize :: proc(s: ^Store, t: Type_Id, level: u32) {
	t := resolve(s, t)
	n := &s.nodes[t]
	switch n.kind {
	case .Var:
		if n.level != GENERIC && n.level > level do n.level = GENERIC
	case .Con, .Fun:
		for a in n.args do generalize(s, a, level)
		if n.kind == .Fun {
			generalize(s, n.a, level)
			generalize(s, n.b, level)
		}
	case .Record:
		generalize(s, n.a, level)
	case .Row_Ext:
		generalize(s, n.a, level)
		generalize(s, n.b, level)
	case .Invalid, .Row_Empty, .Error:
	}
}

has_generic :: proc(s: ^Store, t: Type_Id) -> bool {
	t := resolve(s, t)
	n := s.nodes[t]
	switch n.kind {
	case .Var:
		return n.level == GENERIC
	case .Con, .Fun:
		for a in n.args do if has_generic(s, a) do return true
		if n.kind == .Fun do return has_generic(s, n.a) || has_generic(s, n.b)
	case .Record:
		return has_generic(s, n.a)
	case .Row_Ext:
		return has_generic(s, n.a) || has_generic(s, n.b)
	case .Invalid, .Row_Empty, .Error:
	}
	return false
}

// A scheme's generic variables and their fresh instances: a scheme has a handful, so a small
// table searched in order (a map per instantiation was most of the checker's memory zeroing).
Inst_Map :: struct {
	keys, vals: [16]Type_Id,
	n:          int,
	more:       map[Type_Id]Type_Id, // past 16 (temporary memory)
}

inst_get :: proc(m: ^Inst_Map, k: Type_Id) -> (Type_Id, bool) {
	for i in 0 ..< m.n do if m.keys[i] == k do return m.vals[i], true
	if m.more != nil {
		if v, ok := m.more[k]; ok do return v, true
	}
	return 0, false
}

inst_set :: proc(m: ^Inst_Map, k, v: Type_Id) {
	for i in 0 ..< m.n do if m.keys[i] == k {m.vals[i] = v; return}
	if m.n < len(m.keys) {
		m.keys[m.n], m.vals[m.n] = k, v
		m.n += 1
		return
	}
	if m.more == nil do m.more = make(map[Type_Id]Type_Id, 16, context.temp_allocator)
	m.more[k] = v
}

instantiate :: proc(s: ^Store, t: Type_Id, level: u32) -> Type_Id {
	m: Inst_Map
	return inst_rec(s, t, level, &m)
}

@(private)
inst_rec :: proc(s: ^Store, t: Type_Id, level: u32, m: ^Inst_Map) -> Type_Id {
	t := resolve(s, t)
	if !has_generic(s, t) do return t
	n := s.nodes[t]
	#partial switch n.kind {
	case .Var:
		if v, ok := inst_get(m, t); ok do return v
		v := new_var(s, level, n.is_row)
		inst_set(m, t, v)
		return v
	case .Con:
		args := make([]Type_Id, len(n.args))
		for a, i in n.args do args[i] = inst_rec(s, a, level, m)
		return con_slice(s, n.name, args)
	case .Fun:
		args := make([]Type_Id, len(n.args))
		for a, i in n.args do args[i] = inst_rec(s, a, level, m)
		return fun(s, args, inst_rec(s, n.a, level, m), inst_rec(s, n.b, level, m))
	case .Record:
		return record(s, inst_rec(s, n.a, level, m))
	case .Row_Ext:
		return row_ext(s, n.name, inst_rec(s, n.a, level, m), inst_rec(s, n.b, level, m))
	}
	return t
}

// Structural compatibility without binding anything: used to rank typed-hole candidates.
compatible :: proc(s: ^Store, a, b: Type_Id, depth := 0) -> bool {
	if depth > 16 do return true
	a := resolve(s, a)
	b := resolve(s, b)
	if a == b do return true
	na := s.nodes[a]
	nb := s.nodes[b]
	if na.kind == .Var || nb.kind == .Var || na.kind == .Error || nb.kind == .Error do return true
	if na.kind != nb.kind do return false
	#partial switch na.kind {
	case .Con:
		if na.name != nb.name || len(na.args) != len(nb.args) do return false
		for i in 0 ..< len(na.args) do if !compatible(s, na.args[i], nb.args[i], depth + 1) do return false
		return true
	case .Fun:
		if len(na.args) != len(nb.args) do return false
		for i in 0 ..< len(na.args) do if !compatible(s, na.args[i], nb.args[i], depth + 1) do return false
		return compatible(s, na.a, nb.a, depth + 1)
	case .Record:
		return true
	}
	return true
}

// `a.b`, the key of a method, a constructor or an operation, in temporary memory: the checker
// builds tens of thousands per program, and this skips formatting.
dotkey :: proc(a, b: string) -> string {
	buf := make([]u8, len(a) + 1 + len(b), context.temp_allocator)
	copy(buf, a)
	buf[len(a)] = '.'
	copy(buf[len(a) + 1:], b)
	return string(buf)
}
