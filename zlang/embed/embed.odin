// Package embed: the C ABI of the Zlang runtime (spec §12.3). Build with
//   odin build zlang/embed -build-mode:shared -out:bin/libzl.so
// and include include/zlang.h. Every function is safe to call from C.
package embed

import "../check"
import "../driver"
import "../diag"
import "../zvm"
import "base:runtime"
import "core:fmt"
import "core:strings"

Host :: struct {
	name: string,
	fn:   zvm.Host_Fn,
	ctx:  rawptr,
}

ZL :: struct {
	session:  ^driver.Session,
	vm:       ^zvm.VM,
	hosts:    [dynamic]Host,
	diags:    cstring,
	defect:   cstring,
	output:   cstring,
	print_fn: proc "c" (ctx: rawptr, text: cstring),
	print_ctx: rawptr,
	name:     string,
	fuel:       i64, // -1: unlimited
	max_memory: int,
}

@(export, link_name = "zl_create")
zl_create :: proc "c" () -> ^ZL {
	context = runtime.default_context()
	z := new(ZL)
	z.fuel = -1 // unlimited until zl_set_limits
	return z
}

@(export, link_name = "zl_destroy")
zl_destroy :: proc "c" (z: ^ZL) {
	context = runtime.default_context()
	if z == nil do return
	if z.vm != nil do zvm.vm_destroy(z.vm)
	free(z)
}

// Declares that `effect` (declared in the script with `effect Name … end`) is implemented by
// the host: each operation calls `fn(ctx, op, args, nargs)`. Call before zl_load.
@(export, link_name = "zl_register_effect")
zl_register_effect :: proc "c" (z: ^ZL, effect: cstring, fn: zvm.Host_Fn, ctx: rawptr) -> i32 {
	context = runtime.default_context()
	append(&z.hosts, Host{name = strings.clone_from_cstring(effect), fn = fn, ctx = ctx})
	return 0
}

@(export, link_name = "zl_set_print")
zl_set_print :: proc "c" (z: ^ZL, fn: proc "c" (ctx: rawptr, text: cstring), ctx: rawptr) {
	z.print_fn = fn
	z.print_ctx = ctx
}

@(private)
host_names :: proc(z: ^ZL) -> []string {
	out := make([]string, len(z.hosts))
	for h, i in z.hosts do out[i] = h.name
	return out
}

@(private)
diag_json :: proc(s: ^driver.Session) -> cstring {
	b := strings.builder_make()
	diag.render_json(&s.sink, &b)
	return strings.clone_to_cstring(strings.to_string(b))
}

// Compiles and loads `source` (named `name`). Returns the number of errors; on 0 the VM
// is ready. zl_diagnostics returns the JSON diagnostics either way.
@(export, link_name = "zl_load")
zl_load :: proc "c" (z: ^ZL, name: cstring, source: cstring) -> i32 {
	context = runtime.default_context()
	z.name = strings.clone_from_cstring(name)
	s := driver.load_text(z.name, strings.clone_from_cstring(source), true, host_names(z))
	z.diags = diag_json(s)
	if s.sink.error_count > 0 do return i32(s.sink.error_count)
	z.session = s
	p := zvm.compile_program(&s.checker, s.modules[:], s.checker.file_prefix)
	z.vm = new(zvm.VM)
	zvm.vm_init(z.vm, p)
	z.vm.fuel = z.fuel
	z.vm.max_memory = z.max_memory
	for h in z.hosts do zvm.register_host_effect(z.vm, h.name, h.fn, h.ctx)
	return 0
}

// Budgets for untrusted code (spec §12.4): `fuel` steps per call (-1: unlimited) and the
// bytes that may stay live after a collection (0: unlimited). Exceeding either is a defect.
@(export, link_name = "zl_set_limits")
zl_set_limits :: proc "c" (z: ^ZL, fuel: i64, max_bytes: i64) {
	context = runtime.default_context()
	z.fuel = fuel
	z.max_memory = int(max_bytes)
	if z.vm != nil {
		z.vm.fuel = fuel
		z.vm.max_memory = int(max_bytes)
	}
}

// Hot reload (spec §11): compiles `source` and publishes it; running state is kept.
// Returns the number of errors (0 = published; otherwise the old code keeps running).
@(export, link_name = "zl_reload")
zl_reload :: proc "c" (z: ^ZL, source: cstring) -> i32 {
	context = runtime.default_context()
	s := driver.load_text(z.name, strings.clone_from_cstring(source), true, host_names(z))
	z.diags = diag_json(s)
	if s.sink.error_count > 0 do return i32(s.sink.error_count)
	np := zvm.compile_program(&s.checker, s.modules[:], s.checker.file_prefix, z.vm.p)
	r := zvm.reload(z.vm, np)
	if r.refused {
		// live state can't be migrated (spec §11.4): report like diagnostics, keep the old code
		b := strings.builder_make()
		strings.write_string(&b, `{"diagnostics":[`)
		for msg, i in r.blockers {
			if i > 0 do strings.write_byte(&b, ',')
			strings.write_string(&b, `{"code":"Z0960","severity":"error","message":`)
			diag.json_string(&b, msg)
			strings.write_byte(&b, '}')
		}
		strings.write_string(&b, "]}")
		z.diags = strings.clone_to_cstring(strings.to_string(b))
		return i32(len(r.blockers))
	}
	z.session = s
	return 0
}

// Calls top-level fn `name` with `nargs` arguments. Returns 0 and fills `result` on success;
// 1 on a defect (see zl_last_defect).
@(export, link_name = "zl_call")
zl_call :: proc "c" (z: ^ZL, name: cstring, args: [^]zvm.Host_Value, nargs: i32, result: ^zvm.Host_Value) -> i32 {
	context = runtime.default_context()
	if z.vm == nil do return 1
	// the boundary is typed: arguments must match the function's inferred parameter types
	fname := strings.clone_from_cstring(name, context.temp_allocator)
	g, found := z.session.checker.globals[fname]
	if !found || g.kind != .Fn {
		z.defect = strings.clone_to_cstring(fmt.tprintf(`{{"code":"Z0910","message":"no function %q"}}`, fname))
		return 2
	}
	fnode := check.node(&z.session.checker.s, g.ty)
	if len(fnode.args) != int(nargs) {
		z.defect = strings.clone_to_cstring(fmt.tprintf(`{{"code":"Z0940","message":"%s takes %d argument(s), %d given"}}`, fname, len(fnode.args), nargs))
		return 2
	}
	vals := make([]zvm.Val, nargs, context.temp_allocator)
	for i in 0 ..< int(nargs) {
		want := ""
		pn := check.node(&z.session.checker.s, fnode.args[i])
		if pn.kind == .Con do want = pn.name
		got := ""
		#partial switch args[i].tag {
		case .Int: got = "Int"
		case .Float: got = "Float"
		case .Bool: got = "Bool"
		case .String: got = "String"
		case .Unit: got = "Unit"
		case: got = "?"
		}
		if pn.kind != .Var && want != got {
			z.defect = strings.clone_to_cstring(fmt.tprintf(`{{"code":"Z0940","message":"argument %d of %s must be %s (the host passed %s)"}}`, i + 1, fname, want != "" ? want : check.type_string(&z.session.checker.s, fnode.args[i]), got))
			return 2
		}
		vals[i] = zvm.from_host(args[i])
	}
	strings.builder_reset(&z.vm.out)
	v, ok := zvm.run_fn_args(z.vm, strings.clone_from_cstring(name, context.temp_allocator), vals)
	out := strings.to_string(z.vm.out)
	if z.print_fn != nil && len(out) > 0 {
		z.print_fn(z.print_ctx, strings.clone_to_cstring(out, context.temp_allocator))
	}
	z.output = strings.clone_to_cstring(out)
	if !ok {
		d := z.vm.defect.?
		src := &z.session.sink.sources[d.file]
		lc := diag.line_col(src, d.span.lo)
		z.defect = strings.clone_to_cstring(fmt.tprintf(`{{"code":%q,"message":%q,"file":%q,"line":%d,"col":%d}}`, d.code, d.message, src.path, lc.line, lc.col))
		return 1
	}
	z.defect = nil
	if result != nil {
		h := zvm.to_host(v)
		if h.s != nil do h.s = strings.clone_to_cstring(string(h.s)) // owned until the next call
		result^ = h
	}
	return 0
}

@(export, link_name = "zl_diagnostics")
zl_diagnostics :: proc "c" (z: ^ZL) -> cstring {return z.diags}

@(export, link_name = "zl_last_defect")
zl_last_defect :: proc "c" (z: ^ZL) -> cstring {return z.defect}

@(export, link_name = "zl_output")
zl_output :: proc "c" (z: ^ZL) -> cstring {return z.output}

// Starts top-level fn `name` as a fiber without running it; returns its id or -1.
@(export, link_name = "zl_spawn")
zl_spawn :: proc "c" (z: ^ZL, name: cstring, args: [^]zvm.Host_Value, nargs: i32) -> i32 {
	context = runtime.default_context()
	if z.vm == nil do return -1
	vals := make([]zvm.Val, nargs, context.temp_allocator)
	for i in 0 ..< int(nargs) do vals[i] = zvm.from_host(args[i])
	id, ok := zvm.host_spawn(z.vm, strings.clone_from_cstring(name), vals)
	return ok ? i32(id) : -1
}

// Runs fibers until none is runnable; never blocks. 0 = done, 1 = idle (call again by
// zl_next_deadline), 3 = defect (zl_last_defect).
@(export, link_name = "zl_step")
zl_step :: proc "c" (z: ^ZL) -> i32 {
	context = runtime.default_context()
	if z.vm == nil do return 3
	strings.builder_reset(&z.vm.out)
	st := zvm.host_step(z.vm)
	out := strings.to_string(z.vm.out)
	if z.print_fn != nil && len(out) > 0 do z.print_fn(z.print_ctx, strings.clone_to_cstring(out, context.temp_allocator))
	if st == .Defect {
		if d, has := z.vm.defect.?; has {
			z.defect = strings.clone_to_cstring(fmt.tprintf(`{{"code":%q,"message":%q}}`, d.code, d.message))
		}
	}
	return i32(st)
}

// Milliseconds until the scheduler needs to run again: 0 = now, -1 = nothing pending.
@(export, link_name = "zl_next_deadline")
zl_next_deadline :: proc "c" (z: ^ZL) -> i64 {
	context = runtime.default_context()
	if z.vm == nil do return -1
	return zvm.host_next_deadline(z.vm)
}
