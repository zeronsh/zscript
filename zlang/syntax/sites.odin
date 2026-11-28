package syntax

import "base:runtime"
import "core:fmt"
import "core:strings"

// Stable site IDs for the lambdas of a function (spec §11.2), so a closure created by old code
// can find its counterpart in new code after a reload. A site is an *anchored path* from the
// function to the lambda: each step names what holds it (the `let` it is assigned to, the
// call and argument position, the field, the match arm, the handler clause), never a
// statement's position, so inserting or editing other statements, or editing the lambda's own
// body, keeps the site. Two lambdas on the same path are told apart by their order there.
// (The spec's GumTree matching of old and new trees refines this; an anchored path is what
// survives without keeping the old tree.)

lambda_sites :: proc(body: ^Expr, root: string, allocator := context.allocator) -> map[^Expr]string {
	return anchored_sites(body, root, false, allocator)
}

// The same anchored paths for the `UiCells.cell(init)` calls of a function: a state cell is
// found again by its site, not by its order in the render, so inserting, removing or
// reordering other cells (or skipping one behind an `if`) keeps each cell's state (§11.2).
// Calls on the same path (a loop's body) are told apart by their order there.
ui_cell_sites :: proc(body: ^Expr, root: string, allocator := context.allocator) -> map[^Expr]string {
	return anchored_sites(body, root, true, allocator)
}

is_ui_cell_call :: proc(v: Call_E) -> bool {
	fe, isf := v.callee.v.(Field_E)
	if !isf || fe.name != "cell" do return false
	obj, iso := fe.object.v.(Ident_E)
	return iso && obj.name == "UiCells"
}

@(private)
anchored_sites :: proc(body: ^Expr, root: string, cells: bool, allocator := context.allocator) -> map[^Expr]string {
	State :: struct {
		out:   map[^Expr]string,
		path:  [dynamic]string,
		seen:  map[string]int,
		cells: bool,
	}
	st: State
	st.cells = cells
	st.out = make(map[^Expr]string, 8, allocator)
	st.path = make([dynamic]string, context.temp_allocator)
	st.seen = make(map[string]int, 8, context.temp_allocator)
	append(&st.path, root)
	visit :: proc(st: ^State, e: ^Expr, allocator: runtime.Allocator) {
		if e == nil do return
		push :: proc(st: ^State, s: string) {append(&st.path, s)}
		pop_ :: proc(st: ^State) {pop(&st.path)}
		#partial switch &v in e.v {
		case Lambda_E:
			if !st.cells do st.out[e] = site_id(st.path[:], &st.seen, allocator)
			push(st, "λ")
			visit(st, v.body, allocator)
			pop_(st)
		case Call_E:
			if st.cells && is_ui_cell_call(v) {
				push(st, "cell")
				st.out[e] = site_id(st.path[:], &st.seen, allocator)
				pop_(st)
			}
			callee := "call"
			#partial switch c in v.callee.v {
			case Ident_E: callee = c.name
			case Field_E: callee = fmt.tprintf(".%s", c.name)
			}
			visit(st, v.callee, allocator)
			for a, i in v.args {
				push(st, fmt.tprintf("%s(%d)", callee, i))
				visit(st, a, allocator)
				pop_(st)
			}
		case Block_E:
			for s in v.stmts {
				switch x in s {
				case ^Expr: visit(st, x, allocator)
				case ^Let_S:
					push(st, fmt.tprintf("let %s", x.name))
					visit(st, x.value, allocator)
					pop_(st)
				case ^Fn_Decl:
					push(st, fmt.tprintf("fn %s", x.name))
					visit(st, x.body, allocator)
					pop_(st)
				}
			}
		case Record_E:
			visit(st, v.spread, allocator)
			for f in v.fields {
				push(st, fmt.tprintf("field %s", f.name))
				visit(st, f.value, allocator)
				pop_(st)
			}
		case If_E:
			visit(st, v.cond, allocator)
			push(st, "then")
			visit(st, v.then_b, allocator)
			pop_(st)
			push(st, "else")
			visit(st, v.else_b, allocator)
			pop_(st)
		case Match_E:
			visit(st, v.scrutinee, allocator)
			for a, i in v.arms {
				label := fmt.tprintf("arm %d", i)
				if a.pat != nil {
					#partial switch pv in a.pat.v {
					case Ctor_P: label = fmt.tprintf("arm %s", pv.name)
					}
				}
				push(st, label)
				visit(st, a.guard, allocator)
				visit(st, a.body, allocator)
				pop_(st)
			}
		case Handle_E:
			push(st, "handle")
			visit(st, v.body, allocator)
			pop_(st)
			for it in v.items {
				switch x in it {
				case ^Clause:
					push(st, fmt.tprintf("clause %s.%s", x.effect, x.op))
					visit(st, x.body, allocator)
					pop_(st)
				case Handler_Ref:
					for a in x.args do visit(st, a, allocator)
				case Handler_Val:
				}
			}
		case:
			// any other expression: its children, on the same path
			Ctx :: struct {
				st:    ^State,
				root:  ^Expr,
				alloc: runtime.Allocator,
			}
			ctx := Ctx{st, e, allocator}
			walk(e, proc(x: ^Expr, _: bool, data: rawptr) -> bool {
				c := (^Ctx)(data)
				if x == c.root do return true
				visit(c.st, x, c.alloc)
				return false
			}, &ctx)
		}
	}
	visit(&st, body, allocator)
	return st.out
}

@(private)
site_id :: proc(path: []string, seen: ^map[string]int, allocator: runtime.Allocator) -> string {
	key := strings.join(path, "/", context.temp_allocator)
	n := seen[key]
	seen[strings.clone(key, context.temp_allocator)] = n + 1
	return n == 0 ? strings.clone(key, allocator) : fmt.aprintf("%s#%d", key, n, allocator = allocator)
}
