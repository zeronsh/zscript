package check

import "core:fmt"
import "core:slice"
import "core:strings"

// Names type variables a, b, c… and row variables e, e1, e2… by first occurrence, so a
// signature always prints the same way regardless of internal ids.
Namer :: struct {
	names:    map[Type_Id]string,
	next_ty:  int,
	next_row: int,
	// leave out effect rows: a use site's instance of a generic declaration, whose rows were
	// unified with the caller's and say nothing about the declaration's own authority
	no_effects: bool,
}

@(private)
var_name :: proc(n: ^Namer, s: ^Store, t: Type_Id) -> string {
	if name, ok := n.names[t]; ok do return name
	name: string
	if s.nodes[t].is_row {
		name = n.next_row == 0 ? "e" : fmt.aprintf("e%d", n.next_row)
		n.next_row += 1
	} else {
		i := n.next_ty
		n.next_ty += 1
		if i < 26 do name = fmt.aprintf("%c", rune('a' + i))
		else do name = fmt.aprintf("t%d", i)
	}
	n.names[t] = name
	return name
}

type_string :: proc(s: ^Store, t: Type_Id, n: ^Namer = nil) -> string {
	local: Namer
	n := n
	if n == nil do n = &local
	b := strings.builder_make()
	write_type(&b, s, t, n)
	return strings.to_string(b)
}

// A row whose only unknown part is a generic tail prints as closed (Koka-style display).
@(private)
write_row :: proc(b: ^strings.Builder, s: ^Store, r: Type_Id, n: ^Namer, braces: bool, is_record: bool) {
	r := resolve(s, r)
	if braces do strings.write_string(b, is_record ? "{ " : "{")
	first := true
	// an effect row's distinct labels commute, so it prints in label order (stable, so a label
	// repeated by scoping keeps its order): the same row prints the same however inference
	// built it, which signatures, interface hashes and `zl sig` diffs rely on (register 151)
	entries := make([dynamic]Type_Id, context.temp_allocator)
	tail := r
	for s.nodes[tail].kind == .Row_Ext {
		append(&entries, tail)
		tail = resolve(s, s.nodes[tail].b)
	}
	if !is_record {
		saved_store := cur_store
		cur_store = s
		slice.stable_sort_by(entries[:], proc(x, y: Type_Id) -> bool {
			return display_type_name(cur_store.nodes[x].name) < display_type_name(cur_store.nodes[y].name)
		})
		cur_store = saved_store
	}
	for e in entries {
		nd := s.nodes[e]
		if !is_record && empty_union_label(s, nd.a) {
			// `Fail` raising nothing, `Spawn` of fibers that cannot fail: `Spawn`, not `Spawn<?>`
			if nd.name == "Fail" do continue
			if !first do strings.write_string(b, ", ")
			first = false
			strings.write_string(b, display_type_name(nd.name))
			continue
		}
		if !first do strings.write_string(b, ", ")
		first = false
		if is_record {
			fmt.sbprintf(b, "%s: ", nd.name)
			write_type(b, s, nd.a, n)
		} else {
			strings.write_string(b, display_type_name(nd.name)) // `net::Log` shows as `net.Log`
			p := node(s, nd.a)
			if p.kind == .Con && len(p.args) > 0 {
				strings.write_byte(b, '<')
				for a, i in p.args {
					if i > 0 do strings.write_string(b, ", ")
					an := node(s, a)
					if an.is_row {
						// a union of error types: Fail<UserError | PgError>
						r2 := resolve(s, a)
						first2 := true
						for s.nodes[r2].kind == .Row_Ext {
							if !first2 do strings.write_string(b, " | ")
							first2 = false
							write_member(b, s, s.nodes[r2].a, n)
							r2 = resolve(s, s.nodes[r2].b)
						}
						if first2 do strings.write_string(b, "?")
					} else {
						write_type(b, s, a, n)
					}
				}
				strings.write_byte(b, '>')
			}
		}
	}
	r = tail
	tn := s.nodes[r]
	if tn.kind == .Var && tn.level != GENERIC {
		// an open, not-yet-generalized row: show its tail
		if !first do strings.write_string(b, " | ")
		strings.write_string(b, var_name(n, s, r))
	} else if tn.kind == .Var && is_record {
		if !first do strings.write_string(b, " | ")
		strings.write_string(b, var_name(n, s, r))
	}
	if braces do strings.write_string(b, is_record ? (first ? "}" : " }") : "}")
}

// How many function types `write_type` is inside (the `Never` rule applies at depth 0).
@(private = "file")
fun_depth: int

// The store `write_row`'s sort reads (a sort comparator can't capture).
@(private = "file")
cur_store: ^Store

// The declared types, for printing restricted constructor sets (set by the checker).
printer_types: ^map[string]Type_Info

// An error union member: `UserError`, or `UserError[InvalidId | UserNotFound]` when only some
// of its constructors may be raised (spec §5.3).
@(private)
write_member :: proc(b: ^strings.Builder, s: ^Store, payload: Type_Id, n: ^Namer) {
	pn := node(s, payload)
	if pn.kind != .Con || pn.name != MEMBER || len(pn.args) != 2 {
		write_type(b, s, payload, n)
		return
	}
	write_type(b, s, pn.args[0], n)
	tn := node(s, pn.args[0])
	if tn.kind != .Con || printer_types == nil do return
	ti, ok := printer_types[tn.name]
	if !ok || ti.is_record || len(ti.ctors) == 0 do return
	labels := row_labels(s, pn.args[1])
	if len(labels) == 0 || len(labels) == len(ti.ctors) do return
	// in declaration order
	strings.write_byte(b, '[')
	first := true
	for ctor in ti.ctors {
		found := false
		for l in labels do if l == ctor do found = true
		if !found do continue
		if !first do strings.write_string(b, " | ")
		first = false
		strings.write_string(b, ctor)
	}
	strings.write_byte(b, ']')
}

// A union-of-errors payload with no members whose tail is closed or generic.
@(private)
empty_union_label :: proc(s: ^Store, payload: Type_Id) -> bool {
	p := node(s, payload)
	if p.kind != .Con || len(p.args) != 1 do return false
	a := node(s, p.args[0])
	if !a.is_row && a.kind != .Row_Empty do return false
	return row_is_empty(s, p.args[0])
}

row_is_empty :: proc(s: ^Store, r: Type_Id) -> bool {
	r := resolve(s, r)
	nd := s.nodes[r]
	if nd.kind == .Row_Empty do return true
	if nd.kind == .Var && nd.level == GENERIC do return true
	return false
}

write_type :: proc(b: ^strings.Builder, s: ^Store, t: Type_Id, n: ^Namer) {
	t := resolve(s, t)
	nd := s.nodes[t]
	switch nd.kind {
	case .Invalid:
		strings.write_string(b, "?")
	case .Error:
		strings.write_string(b, "<error>")
	case .Var:
		// an integer literal's type: `Int` unless something makes it a `Float`
		if nd.lit do strings.write_string(b, "Int")
		else do strings.write_string(b, var_name(n, s, t))
	case .Con:
		if nd.name == "Handler" && len(nd.args) == 2 {
			// a handler value: `Handler<Database>` (its record of operations is an implementation detail)
			fmt.sbprintf(b, "Handler<%s>", node(s, nd.args[0]).name)
			return
		}
		strings.write_string(b, display_type_name(nd.name))
		if nd.name == "Error" {
			// Error<A | B>: the union of error types a catch-all clause received
			if len(nd.args) == 1 && len(row_labels(s, nd.args[0])) > 0 {
				strings.write_byte(b, '<')
				r := resolve(s, nd.args[0])
				first := true
				for s.nodes[r].kind == .Row_Ext {
					if !first do strings.write_string(b, " | ")
					first = false
					write_member(b, s, s.nodes[r].a, n)
					r = resolve(s, s.nodes[r].b)
				}
				strings.write_byte(b, '>')
			}
			return
		}
		if len(nd.args) > 0 {
			strings.write_byte(b, '<')
			for a, i in nd.args {
				if i > 0 do strings.write_string(b, ", ")
				write_type(b, s, a, n)
			}
			strings.write_byte(b, '>')
		}
	case .Fun:
		outermost := fun_depth == 0
		fun_depth += 1
		defer fun_depth -= 1
		strings.write_byte(b, '(')
		for a, i in nd.args {
			if i > 0 do strings.write_string(b, ", ")
			write_type(b, s, a, n)
		}
		strings.write_string(b, ") -> ")
		// a generic result that occurs nowhere else can only be "returned" by diverging; that
		// holds for the function itself, not for a function it takes (`f: (a) -> b`), whose
		// result its caller chooses
		rn := s.nodes[resolve(s, nd.a)]
		if outermost && rn.kind == .Var && rn.level == GENERIC && !rn.is_row && !occurs_in_params(s, resolve(s, nd.a), nd.args, nd.b) {
			strings.write_string(b, "Never")
		} else {
			write_type(b, s, nd.a, n)
		}
		if !n.no_effects && !row_is_empty(s, nd.b) {
			strings.write_string(b, " ! ")
			write_row(b, s, nd.b, n, true, false)
		}
	case .Record:
		if labels := row_labels(s, nd.a); is_tuple_labels(labels[:]) && s.nodes[row_tail(s, nd.a)].kind == .Row_Empty {
			strings.write_byte(b, '(')
			for i in 0 ..< len(labels) {
				if i > 0 do strings.write_string(b, ", ")
				ft, _ := row_find(s, nd.a, fmt.tprintf("_%d", i))
				write_type(b, s, ft, n)
			}
			strings.write_byte(b, ')')
			return
		}
		for al in s.aliases {
			if types_equal(s, t, al.ty) {
				strings.write_string(b, al.name)
				return
			}
		}
		write_row(b, s, nd.a, n, true, true)
	case .Row_Empty, .Row_Ext:
		write_row(b, s, t, n, true, false)
	}
}

// Labels of a row (in order), ignoring the tail.
row_labels :: proc(s: ^Store, r: Type_Id, allocator := context.temp_allocator) -> [dynamic]string {
	out := make([dynamic]string, allocator)
	r := resolve(s, r)
	for s.nodes[r].kind == .Row_Ext {
		append(&out, s.nodes[r].name)
		r = resolve(s, s.nodes[r].b)
	}
	return out
}

// `_0, _1, …` in some order: the record is a tuple.
is_tuple_labels :: proc(labels: []string) -> bool {
	if len(labels) < 2 do return false
	seen := make([]bool, len(labels), context.temp_allocator)
	for l in labels {
		if len(l) < 2 || l[0] != '_' do return false
		i := 0
		for ch in l[1:] {
			if ch < '0' || ch > '9' do return false
			i = i * 10 + int(ch - '0')
		}
		if i >= len(labels) || seen[i] do return false
		seen[i] = true
	}
	return true
}

@(private)
occurs_in_params :: proc(s: ^Store, v: Type_Id, params: []Type_Id, eff: Type_Id) -> bool {
	for p in params do if occurs_type(s, v, p) do return true
	return occurs_type(s, v, eff)
}

@(private)
occurs_type :: proc(s: ^Store, v, t: Type_Id) -> bool {
	t := resolve(s, t)
	if t == v do return true
	n := s.nodes[t]
	#partial switch n.kind {
	case .Con, .Fun:
		for a in n.args do if occurs_type(s, v, a) do return true
		if n.kind == .Fun do return occurs_type(s, v, n.a) || occurs_type(s, v, n.b)
	case .Record:
		return occurs_type(s, v, n.a)
	case .Row_Ext:
		return occurs_type(s, v, n.a) || occurs_type(s, v, n.b)
	}
	return false
}
