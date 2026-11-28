package driver

import "../check"
import "../diag"
import "../native"
import "../zvm"
import "core:fmt"
import "core:strings"

// `Eval.compile` and `module.call` (spec §20.4): source compiled while a program runs, into a
// module of its own with its own VM. The module receives no capabilities, so a function that
// would perform any effect (print, read a file, …) is refused when it compiles: it can't reach
// anything the caller didn't hand over. Calls cross a typed boundary: the arguments, as `Json`,
// are decoded against the function's inferred parameter types, and the result is encoded back.

@(private = "file")
Eval_Module :: struct {
	session: ^Session,
	vm:      ^zvm.VM,
	closed:  bool,
}

@(private = "file")
modules_eval: [dynamic]Eval_Module

install_eval_hooks :: proc() {
	native.eval_compile = eval_compile_impl
	native.eval_call = eval_call_impl
	native.eval_close = eval_close_impl
}

@(private = "file")
eval_compile_impl :: proc(source, name: string) -> (id: int, diagnostics: string) {
	s := load_text(name, source, false, nil)
	b := strings.builder_make()
	if s.sink.error_count > 0 {
		diag.render_human(&s.sink, &b)
		free_session(s)
		return -1, strings.to_string(b)
	}
	// no capabilities: every function of the module must be pure
	for key, g in s.checker.globals {
		if g.kind != .Fn || g.file != s.user do continue
		fnode := check.node(&s.checker.s, g.ty)
		labels := check.row_labels(&s.checker.s, fnode.b)
		if len(labels) > 0 {
			fmt.sbprintf(&b, "error: `%s` needs %s, and an evaluated module gets no capabilities (spec §20.4)\n", key, strings.join(labels[:], ", ", context.temp_allocator))
		}
	}
	if strings.builder_len(b) > 0 {
		free_session(s)
		return -1, strings.to_string(b)
	}
	// the module is an isolate, a heap of its own (as each embedding VM is): its values, its
	// garbage and the names and constructor descriptions its program interns stay apart from
	// the program that evaluated it (register 166)
	vm := new(zvm.VM)
	vm.isolated = true
	vm.own_heap = zvm.isolate_new()
	saved, swapped := zvm.isolate_enter(vm)
	defer zvm.isolate_leave(vm, saved, swapped)
	// the session stays while the module is open (calls decode arguments by its types); the
	// program is detached from it all the same, and both go at close
	p, _, msg := compile_detached(s, nil)
	if p == nil {
		free_session(s)
		return -1, msg
	}
	zvm.vm_init(vm, p)
	append(&modules_eval, Eval_Module{session = s, vm = vm})
	return len(modules_eval) - 1, ""
}

@(private = "file")
eval_call_impl :: proc(id: int, fn_name: string, args_json: string) -> (result_json: string, failure: int, msg: string) {
	if id < 0 || id >= len(modules_eval) || modules_eval[id].closed do return "", 3, "the module is closed"
	m := &modules_eval[id]
	saved, swapped := zvm.isolate_enter(m.vm)
	defer zvm.isolate_leave(m.vm, saved, swapped)
	c := &m.session.checker
	g, found := c.globals[fn_name]
	if !found || g.kind != .Fn || g.file != m.session.user do return "", 1, fn_name
	fnode := check.node(&c.s, g.ty)
	node, perr, _ := native.json_parse(args_json, context.temp_allocator)
	if perr != "" do return "", 2, perr
	items := node.items
	if node.kind != .Arr || len(items) != len(fnode.args) {
		return "", 2, fmt.aprintf("`%s` takes %d argument(s)", fn_name, len(fnode.args))
	}
	vals := make([]zvm.Val, len(items), context.temp_allocator)
	for a, i in fnode.args {
		schema := check.schema_for(c, a)
		if schema == "" do return "", 2, fmt.aprintf("argument %d of `%s` is not data (%s): it can't be passed from outside", i + 1, fn_name, check.type_string(&c.s, a))
		v, derr := zvm.decode_value(m.vm, items[i], schema)
		if derr != "" do return "", 2, fmt.aprintf("argument %d of `%s`: %s", i + 1, fn_name, derr)
		vals[i] = v
	}
	v, ok := zvm.run_fn_args(m.vm, fn_name, vals)
	if !ok {
		d := m.vm.defect.?
		m.vm.defect = nil
		return "", 3, fmt.aprintf("defect[%s]: %s", d.code, d.message)
	}
	out, eok := zvm.encode_value(m.vm, v)
	if !eok do return "", 3, fmt.aprintf("`%s` returned a value that isn't data", fn_name)
	return out, 0, ""
}

@(private = "file")
eval_close_impl :: proc(id: int) {
	if id < 0 || id >= len(modules_eval) || modules_eval[id].closed do return
	m := &modules_eval[id]
	saved, swapped := zvm.isolate_enter(m.vm)
	zvm.vm_destroy(m.vm)
	zvm.isolate_leave(m.vm, saved, swapped)
	free_session(m.session)
	m.session = nil
	m.closed = true
}
