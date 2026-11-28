// Package embedcore: the C ABI of the Zlang runtime (spec §12.3), without the compiler.
// Two libraries export it (include/zlang.h): `zlang/embed` (libzl, which installs the compiler,
// so `zl_load` takes source) and `zlang/embedrt` (libzlrt, images only: `zl_load_image`).
// Every function is safe to call from C.
package embedcore

import "../diag"
import "../zvm"
import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:time"

Host :: struct {
	name: string,
	fn:   zvm.Host_Fn,
	ctx:  rawptr,
}

// Compiling source is a hook (register 150): libzl installs it, libzlrt has none. It returns
// the program, the diagnostics as JSON, the error count, and the sources defects point into.
Compiler :: struct {
	// the program and sources returned keep nothing of `source` or of the compiler's own state
	// (embed.compile detaches them, register 165), so a host can reload many times
	compile:      proc(name, source: string, hosts: []string, prev: ^zvm.Program) -> (p: ^zvm.Program, diags: cstring, errors: int, sources: ^[dynamic]diag.Source),
	install_eval: proc(), // `Eval.compile` inside programs needs the compiler too
}

compiler: Compiler

ZL :: struct {
	sources:  ^[dynamic]diag.Source, // the compiled program's (nil for an image)
	vm:       ^zvm.VM,
	hosts:    [dynamic]Host,
	diags:    cstring,
	defect:   cstring,
	output:   cstring,
	print_fn: proc "c" (ctx: rawptr, text: cstring),
	print_ctx: rawptr,
	name:     string,
	upgrade:  bool, // zl_set_upgrade
	fuel:       i64, // -1: unlimited
	max_memory: int,
	image_sources: [dynamic]diag.Source, // the sources a loaded image carries (zl_load_image)
	stats:         cstring,               // zl_stats's last answer
	sampler:     zvm.Sampler_Fn, // zl_set_sampler (spec §20.5)
	sampler_ctx: rawptr,
	sample_ns:   i64,
	sample_alloc: int,
}

// Each VM is an isolate (spec §12.3): a heap of its own, made the thread's active heap for the
// length of every call from the host, so plugins collect, are budgeted and are freed apart.
@(private)
Iso_Guard :: struct {
	vm:      ^zvm.VM,
	saved:   zvm.Heap,
	swapped: bool,
}

@(private, deferred_out = iso_leave)
iso :: proc(z: ^ZL) -> Iso_Guard {
	if z == nil || z.vm == nil do return {}
	saved, swapped := zvm.isolate_enter(z.vm)
	return {z.vm, saved, swapped}
}

@(private)
iso_leave :: proc(g: Iso_Guard) {
	zvm.isolate_leave(g.vm, g.saved, g.swapped)
}

// The sources defects and samples point into: the loaded program's, from its session or its image.
@(private)
sources_of :: proc(z: ^ZL) -> ^[dynamic]diag.Source {
	if z.sources != nil do return z.sources
	return &z.image_sources
}

// Installs (or, with no sampler, removes) the VM's profiler for the host's sampler.
@(private)
apply_sampler :: proc(z: ^ZL) {
	if z.vm == nil do return
	if z.sampler == nil {
		z.vm.profiler = nil
		return
	}
	p := z.vm.profiler
	if p == nil {
		p = zvm.profiler_new(0, 0)
		z.vm.profiler = p
	}
	p.period = z.sample_ns > 0 ? time.Duration(z.sample_ns) : time.Millisecond
	p.alloc_every = z.sample_alloc
	p.alloc_left = z.sample_alloc
	p.host, p.host_ctx = z.sampler, z.sampler_ctx
	p.sources = sources_of(z)
}

// Sampling profiler for hosts (spec §20.5): every `period_ns` of run time (1 ms if 0) the
// VM calls `fn` at a safepoint with the running fiber's stack, innermost frame first.
// Passing NULL removes it. Code costs nothing between samples.
@(export, link_name = "zl_set_sampler")
zl_set_sampler :: proc "c" (z: ^ZL, period_ns: i64, fn: zvm.Sampler_Fn, ctx: rawptr) {
	context = runtime.default_context()
	iso(z)
	z.sampler, z.sampler_ctx, z.sample_ns = fn, ctx, period_ns
	apply_sampler(z)
}

// Allocation samples through the same sampler (kind 1): a stack every `bytes` allocated,
// 0 = off.
@(export, link_name = "zl_set_alloc_sampling")
zl_set_alloc_sampling :: proc "c" (z: ^ZL, bytes: i64) {
	context = runtime.default_context()
	iso(z)
	z.sample_alloc = int(max(bytes, 0))
	apply_sampler(z)
}

@(export, link_name = "zl_create")
zl_create :: proc "c" () -> ^ZL {
	context = runtime.default_context()
	if compiler.install_eval != nil do compiler.install_eval()
	z := new(ZL)
	z.fuel = -1 // unlimited until zl_set_limits
	return z
}

@(export, link_name = "zl_destroy")
zl_destroy :: proc "c" (z: ^ZL) {
	context = runtime.default_context()
	if z == nil do return
	if z.vm != nil {
		// the end of this VM's program: escaped continuations nothing resumed run their
		// cleanups now (register 147), with the host's effects still registered
		iso(z)
		if len(z.vm.escaped) > 0 {
			strings.builder_reset(&z.vm.out)
			zvm.finalize_escaped(z.vm)
			out := strings.to_string(z.vm.out)
			if z.print_fn != nil && len(out) > 0 do z.print_fn(z.print_ctx, strings.clone_to_cstring(out, context.temp_allocator))
		}
		zvm.vm_destroy(z.vm)
	}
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

// What zl_load and zl_reload answer when this library has no compiler (libzlrt).
@(private)
NO_COMPILER :: `{"diagnostics":[{"code":"Z0952","severity":"error","message":"this library runs images only (libzlrt): build the program with zl build app.zl -o app.zbc and load it with zl_load_image, or link libzl to load source"}],"errors":1}`

// Compiles and loads `source` (named `name`). Returns the number of errors; on 0 the VM
// is ready. zl_diagnostics returns the JSON diagnostics either way.
@(export, link_name = "zl_load")
zl_load :: proc "c" (z: ^ZL, name: cstring, source: cstring) -> i32 {
	context = runtime.default_context()
	z.name = strings.clone_from_cstring(name)
	if compiler.compile == nil {
		z.diags = NO_COMPILER
		return 1
	}
	vm := new(zvm.VM)
	vm.isolated = true
	vm.own_heap = zvm.isolate_new()
	saved, swapped := zvm.isolate_enter(vm)
	defer zvm.isolate_leave(vm, saved, swapped)
	text := strings.clone_from_cstring(source)
	defer delete(text) // the compiler's output keeps none of it (embed.compile)
	p, diags, errors, sources := compiler.compile(z.name, text, host_names(z), nil)
	z.diags = diags
	if errors > 0 do return i32(errors)
	z.sources = sources
	z.vm = vm
	zvm.vm_init(z.vm, p)
	z.vm.upgrade = z.upgrade
	z.vm.fuel = z.fuel
	z.vm.max_memory = z.max_memory
	for h in z.hosts do zvm.register_host_effect(z.vm, h.name, h.fn, h.ctx)
	apply_sampler(z)
	return 0
}

// Loads a compiled image (`zl build app.zl -o app.zbc`, spec §12.1) instead of source: no
// parser or checker runs, the image is verified as it loads, and the typed boundary comes from
// the image. 0 = loaded; otherwise zl_diagnostics says why (Z0950).
@(export, link_name = "zl_load_image")
zl_load_image :: proc "c" (z: ^ZL, data: [^]u8, n: i64) -> i32 {
	context = runtime.default_context()
	vm := new(zvm.VM)
	vm.isolated = true
	vm.own_heap = zvm.isolate_new()
	saved, swapped := zvm.isolate_enter(vm)
	defer zvm.isolate_leave(vm, saved, swapped)
	p, ok := load_image(z, data, n)
	if !ok do return 1
	z.vm = vm
	zvm.vm_init(z.vm, p)
	z.vm.upgrade = z.upgrade
	z.vm.fuel = z.fuel
	z.vm.max_memory = z.max_memory
	for h in z.hosts do zvm.register_host_effect(z.vm, h.name, h.fn, h.ctx)
	apply_sampler(z)
	return 0
}

// Publishes a new image to the running VM (hot reload, spec §11), as zl_reload does source.
@(export, link_name = "zl_reload_image")
zl_reload_image :: proc "c" (z: ^ZL, data: [^]u8, n: i64) -> i32 {
	context = runtime.default_context()
	iso(z)
	if z.vm == nil do return zl_load_image(z, data, n)
	np, ok := load_image(z, data, n)
	if !ok do return 1
	r := zvm.reload(z.vm, np)
	if r.refused {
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
	apply_sampler(z)
	return 0
}

@(private)
load_image :: proc(z: ^ZL, data: [^]u8, n: i64) -> (^zvm.Program, bool) {
	bytes := make([]u8, int(max(n, 0)))
	if n > 0 do copy(bytes, data[:n])
	p, srcs, msg := zvm.deserialize(bytes)
	if p == nil {
		b := strings.builder_make()
		strings.write_string(&b, `{"diagnostics":[{"code":"Z0950","severity":"error","message":`)
		diag.json_string(&b, msg)
		strings.write_string(&b, `}],"errors":1}`)
		z.diags = strings.clone_to_cstring(strings.to_string(b))
		return nil, false
	}
	z.sources = nil
	clear(&z.image_sources)
	sink: diag.Sink
	for sf in srcs do diag.add_source(&sink, sf.path, sf.text)
	for src in sink.sources do append(&z.image_sources, src)
	z.diags = `{"diagnostics":[],"errors":0}`
	return p, true
}

// Budgets for untrusted code (spec §12.4): `fuel` steps per call (-1: unlimited) and the
// bytes that may stay live after a collection (0: unlimited). Exceeding either is a defect.
// The reload policy for suspended fibers (spec §11.5): 0 = Drain (the default), 1 = Upgrade,
// which moves their frames into the new code where that is sound (register 151).
@(export, link_name = "zl_set_upgrade")
zl_set_upgrade :: proc "c" (z: ^ZL, on: i32) {
	z.upgrade = on != 0
	if z.vm != nil do z.vm.upgrade = z.upgrade
}

@(export, link_name = "zl_set_limits")
zl_set_limits :: proc "c" (z: ^ZL, fuel: i64, max_bytes: i64) {
	context = runtime.default_context()
	iso(z)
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
	if compiler.compile == nil {
		z.diags = NO_COMPILER
		return 1
	}
	iso(z)
	text := strings.clone_from_cstring(source)
	defer delete(text) // the compiler's output keeps none of it (embed.compile)
	np, diags, errors, sources := compiler.compile(z.name, text, host_names(z), z.vm.p)
	z.diags = diags
	if errors > 0 do return i32(errors)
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
	z.sources = sources
	apply_sampler(z) // the new program's sources
	return 0
}

// Calls top-level fn `name` with `nargs` arguments. Returns 0 and fills `result` on success;
// 1 on a defect (see zl_last_defect).
@(export, link_name = "zl_call")
zl_call :: proc "c" (z: ^ZL, name: cstring, args: [^]zvm.Host_Value, nargs: i32, result: ^zvm.Host_Value) -> i32 {
	context = runtime.default_context()
	iso(z)
	if z.vm == nil do return 1
	// the boundary is typed: arguments must match the function's inferred parameter types,
	// which the program carries (from its checker, or from its image)
	fname := strings.clone_from_cstring(name, context.temp_allocator)
	params, found := z.vm.p.boundary[fname]
	if !found {
		z.defect = strings.clone_to_cstring(fmt.tprintf(`{{"code":"Z0910","message":"no function %q"}}`, fname))
		return 2
	}
	if len(params) != int(nargs) {
		z.defect = strings.clone_to_cstring(fmt.tprintf(`{{"code":"Z0940","message":"%s takes %d argument(s), %d given"}}`, fname, len(params), nargs))
		return 2
	}
	vals := make([]zvm.Val, nargs, context.temp_allocator)
	for i in 0 ..< int(nargs) {
		vals[i] = zvm.from_host_vm(z.vm, args[i])
		if msg := boundary_mismatch(params[i], args[i], vals[i]); msg != "" {
			z.defect = strings.clone_to_cstring(fmt.tprintf(`{{"code":"Z0940","message":"argument %d of %s must be %s (the host passed %s)"}}`, i + 1, fname, params[i].text, msg))
			return 2
		}
	}
	zvm.host_release_temps(z.vm)
	strings.builder_reset(&z.vm.out)
	v, ok := zvm.run_fn_args(z.vm, strings.clone_from_cstring(name, context.temp_allocator), vals)
	out := strings.to_string(z.vm.out)
	if z.print_fn != nil && len(out) > 0 {
		z.print_fn(z.print_ctx, strings.clone_to_cstring(out, context.temp_allocator))
	}
	z.output = strings.clone_to_cstring(out)
	if !ok {
		d := z.vm.defect.?
		srcs := sources_of(z)
		if d.file < 0 || d.file >= len(srcs) {
			z.defect = strings.clone_to_cstring(fmt.tprintf(`{{"code":%q,"message":%q}}`, d.code, d.message))
			return 1
		}
		src := &srcs[d.file]
		lc := diag.line_col(src, d.span.lo)
		z.defect = strings.clone_to_cstring(fmt.tprintf(`{{"code":%q,"message":%q,"file":%q,"line":%d,"col":%d}}`, d.code, d.message, src.path, lc.line, lc.col))
		return 1
	}
	z.defect = nil
	if result != nil {
		h := zvm.to_host_vm(z.vm, v)
		if h.s != nil && h.tag != .Bytes do h.s = strings.clone_to_cstring(string(h.s)) // owned until the next call
		if h.tag == .Bytes do h.s = cstring(raw_data(strings.clone(string(([^]u8)(h.s)[:h.i]))))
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
	iso(z)
	if z.vm == nil do return -1
	vals := make([]zvm.Val, nargs, context.temp_allocator)
	for i in 0 ..< int(nargs) do vals[i] = zvm.from_host_vm(z.vm, args[i])
	zvm.host_release_temps(z.vm)
	id, ok := zvm.host_spawn(z.vm, strings.clone_from_cstring(name), vals)
	return ok ? i32(id) : -1
}

// Runs fibers until none is runnable; never blocks. 0 = done, 1 = idle (call again by
// zl_next_deadline), 3 = defect (zl_last_defect).
@(export, link_name = "zl_step")
zl_step :: proc "c" (z: ^ZL) -> i32 {
	context = runtime.default_context()
	iso(z)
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

// Runs fibers for about `instructions` VM instructions: 0 = done, 1 = idle, 2 = the budget
// ran out with work left (call again; the running fiber continues first), 3 = defect. For
// hosts that interleave scripts with their own frame or event loop (spec §12.3).
@(export, link_name = "zl_step_budget")
zl_step_budget :: proc "c" (z: ^ZL, instructions: i64) -> i32 {
	context = runtime.default_context()
	iso(z)
	if z.vm == nil do return 3
	strings.builder_reset(&z.vm.out)
	st := zvm.host_step_budget(z.vm, instructions)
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
	iso(z)
	if z.vm == nil do return -1
	return zvm.host_next_deadline(z.vm)
}

// ---------------------------------------------------------------- rich values (spec §20.4)

// Why a host value can't be the parameter type `want`, or "" when it can. The boundary checks
// the value's outer shape against the inferred type: scalars by kind, a list as a `List`, a
// variant by its type, a record by its field names; what is inside is the program's to trust
// no less than its own values.
@(private)
boundary_mismatch :: proc(want: zvm.Boundary_Param, h: zvm.Host_Value, v: zvm.Val) -> string {
	// the shape first (the more useful message), then that a handle names a live value of
	// this VM (not an expired one, nor another VM's)
	if msg := shape_mismatch(want, h, v); msg != "" do return msg
	stale := "a value that is no longer valid (a handle from an earlier call, not retained, or from another VM)"
	#partial switch h.tag {
	case .List:    if v.tag != .List do return stale
	case .Record:  if v.tag != .Rec do return stale
	case .Variant, .Map: if v.tag != .Ctor do return stale
	}
	return ""
}

@(private)
shape_mismatch :: proc(want: zvm.Boundary_Param, h: zvm.Host_Value, v: zvm.Val) -> string {
	if want.kind == .Any do return ""
	got := ""
	#partial switch h.tag {
	case .Int: got = "Int"
	case .Float: got = "Float"
	case .Bool: got = "Bool"
	case .String: got = "String"
	case .Unit: got = "Unit"
	case .List: got = "List"
	case .Map: got = "Map"
	case .Bytes: got = "Bytes"
	case .HostRef: got = "HostRef"
	case .Variant:
		if v.tag != .Ctor do return ""
		got = display_type_name(zvm.as_ctor(v).ctor.type_name)
	case .Record:
		if want.kind != .Record do return "a record"
		if v.tag != .Rec do return ""
		r := zvm.as_rec(v)
		names := make([]string, len(r.shape.names), context.temp_allocator)
		copy(names, r.shape.names)
		slice.sort(names)
		if strings.join(names, ",", context.temp_allocator) != want.name do return fmt.tprintf("a record with fields %v", r.shape.names)
		return ""
	case: return "a value that is no longer valid (a handle from an earlier call, not retained)"
	}
	if want.kind == .Record do return got
	if want.name != got do return got
	return ""
}

@(private)
hv :: proc(z: ^ZL, v: zvm.Val) -> zvm.Host_Value {
	return zvm.to_host_vm(z.vm, v)
}

@(export, link_name = "zl_list")
zl_list :: proc "c" (z: ^ZL, items: [^]zvm.Host_Value, n: i32) -> zvm.Host_Value {
	context = runtime.default_context()
	iso(z)
	vals := make([]zvm.Val, n, context.temp_allocator)
	for i in 0 ..< int(n) do vals[i] = zvm.from_host_vm(z.vm, items[i])
	return hv(z, zvm.host_list(vals))
}

@(export, link_name = "zl_list_get")
zl_list_get :: proc "c" (z: ^ZL, list: zvm.Host_Value, i: i64) -> zvm.Host_Value {
	context = runtime.default_context()
	iso(z)
	v, ok := zvm.host_lookup(z.vm, list.ref)
	if !ok || v.tag != .List do return {}
	items := zvm.as_list(v).items
	if i < 0 || int(i) >= len(items) do return {}
	return hv(z, items[i])
}

@(export, link_name = "zl_record")
zl_record :: proc "c" (z: ^ZL, names: [^]cstring, vals: [^]zvm.Host_Value, n: i32) -> zvm.Host_Value {
	context = runtime.default_context()
	iso(z)
	ns := make([]string, n, context.temp_allocator)
	vs := make([]zvm.Val, n, context.temp_allocator)
	for i in 0 ..< int(n) {
		ns[i] = strings.clone_from_cstring(names[i])
		vs[i] = zvm.from_host_vm(z.vm, vals[i])
	}
	return hv(z, zvm.host_record(z.vm, ns, vs))
}

// 1 and the field in `out`, or 0 when the record has no such field.
@(export, link_name = "zl_record_get")
zl_record_get :: proc "c" (z: ^ZL, rec: zvm.Host_Value, name: cstring, out: ^zvm.Host_Value) -> i32 {
	context = runtime.default_context()
	iso(z)
	v, ok := zvm.host_lookup(z.vm, rec.ref)
	if !ok || v.tag != .Rec do return 0
	f, has := zvm.rec_get(zvm.as_rec(v), string(name))
	if !has do return 0
	out^ = hv(z, f)
	return 1
}

// The name of field `i` (fields in sorted order), for iterating over a record.
@(export, link_name = "zl_record_name")
zl_record_name :: proc "c" (z: ^ZL, rec: zvm.Host_Value, i: i64) -> cstring {
	context = runtime.default_context()
	iso(z)
	v, ok := zvm.host_lookup(z.vm, rec.ref)
	if !ok || v.tag != .Rec do return nil
	names := zvm.as_rec(v).shape.names
	if i < 0 || int(i) >= len(names) do return nil
	return strings.clone_to_cstring(names[i], context.temp_allocator)
}

// A variant: `ctor` is `Type.Ctor` (or a constructor name no other type uses). 1 = made.
@(export, link_name = "zl_variant")
zl_variant :: proc "c" (z: ^ZL, ctor: cstring, args: [^]zvm.Host_Value, n: i32, out: ^zvm.Host_Value) -> i32 {
	context = runtime.default_context()
	iso(z)
	vals := make([]zvm.Val, n, context.temp_allocator)
	for i in 0 ..< int(n) do vals[i] = zvm.from_host_vm(z.vm, args[i])
	v, ok := zvm.host_variant(z.vm, string(ctor), vals)
	if !ok do return 0
	out^ = hv(z, v)
	return 1
}

@(export, link_name = "zl_variant_arg")
zl_variant_arg :: proc "c" (z: ^ZL, variant: zvm.Host_Value, i: i64) -> zvm.Host_Value {
	context = runtime.default_context()
	iso(z)
	v, ok := zvm.host_lookup(z.vm, variant.ref)
	if !ok || v.tag != .Ctor do return {}
	args := zvm.as_ctor(v).args
	if i < 0 || int(i) >= len(args) do return {}
	return hv(z, args[i])
}

@(export, link_name = "zl_some")
zl_some :: proc "c" (z: ^ZL, v: zvm.Host_Value) -> zvm.Host_Value {
	context = runtime.default_context()
	iso(z)
	x, _ := zvm.host_variant(z.vm, "Option.Some", {zvm.from_host_vm(z.vm, v)})
	return hv(z, x)
}

@(export, link_name = "zl_none")
zl_none :: proc "c" (z: ^ZL) -> zvm.Host_Value {
	context = runtime.default_context()
	iso(z)
	x, _ := zvm.host_variant(z.vm, "Option.None", {})
	return hv(z, x)
}

@(export, link_name = "zl_bytes")
zl_bytes :: proc "c" (z: ^ZL, data: [^]u8, n: i64) -> zvm.Host_Value {
	context = runtime.default_context()
	iso(z)
	return hv(z, zvm.from_host_vm(z.vm, zvm.Host_Value{tag = .Bytes, s = cstring(data), i = n}))
}

// A map from `n` keys and values (built with the program's own `Map`).
@(export, link_name = "zl_map")
zl_map :: proc "c" (z: ^ZL, keys: [^]zvm.Host_Value, vals: [^]zvm.Host_Value, n: i32) -> zvm.Host_Value {
	context = runtime.default_context()
	iso(z)
	m, ok := zvm.run_fn_args(z.vm, "Map.new", {})
	if !ok do return {}
	for i in 0 ..< int(n) {
		m, ok = zvm.run_fn_args(z.vm, "Map.set", {m, zvm.from_host_vm(z.vm, keys[i]), zvm.from_host_vm(z.vm, vals[i])})
		if !ok do return {}
	}
	return hv(z, m)
}

// 1 and the value for `key` in `out`, or 0 when the map has none.
@(export, link_name = "zl_map_get")
zl_map_get :: proc "c" (z: ^ZL, m: zvm.Host_Value, key: zvm.Host_Value, out: ^zvm.Host_Value) -> i32 {
	context = runtime.default_context()
	iso(z)
	mv, ok := zvm.host_lookup(z.vm, m.ref)
	if !ok do return 0
	r, rok := zvm.run_fn_args(z.vm, "Map.get", {mv, zvm.from_host_vm(z.vm, key)})
	if !rok || r.tag != .Ctor || len(zvm.as_ctor(r).args) == 0 do return 0
	out^ = hv(z, zvm.as_ctor(r).args[0])
	return 1
}

// The map's entries as a list of `(key, value)` records `{ _0, _1 }`, in key order.
@(export, link_name = "zl_map_entries")
zl_map_entries :: proc "c" (z: ^ZL, m: zvm.Host_Value) -> zvm.Host_Value {
	context = runtime.default_context()
	iso(z)
	mv, ok := zvm.host_lookup(z.vm, m.ref)
	if !ok do return {}
	r, rok := zvm.run_fn_args(z.vm, "Map.entries", {mv})
	if !rok do return {}
	return hv(z, r)
}

// Keeps a handle valid after the next call into the VM, until zl_release.
@(export, link_name = "zl_retain")
zl_retain :: proc "c" (z: ^ZL, v: zvm.Host_Value) -> zvm.Host_Value {
	context = runtime.default_context()
	iso(z)
	if v.ref != 0 do zvm.host_retain(z.vm, v.ref)
	return v
}

@(export, link_name = "zl_release")
zl_release :: proc "c" (z: ^ZL, v: zvm.Host_Value) {
	context = runtime.default_context()
	iso(z)
	if v.ref != 0 do zvm.host_release(z.vm, v.ref)
}

// Calls a function value the host was handed (a callback, spec §20.4): 0 = ok (result filled),
// 1 = defect, 2 = not a function or the wrong number of arguments. Retain the function's handle
// (zl_retain) to call it after later calls into the VM.
@(export, link_name = "zl_call_value")
zl_call_value :: proc "c" (z: ^ZL, f: zvm.Host_Value, args: [^]zvm.Host_Value, nargs: i32, result: ^zvm.Host_Value) -> i32 {
	context = runtime.default_context()
	iso(z)
	if z.vm == nil do return 1
	fv, ok := zvm.host_lookup(z.vm, f.ref)
	if !ok || fv.tag != .Clo {
		z.defect = strings.clone_to_cstring(`{"code":"Z0940","message":"not a function value (or its handle is no longer valid: retain it with zl_retain)"}`)
		return 2
	}
	vals := make([]zvm.Val, nargs, context.temp_allocator)
	for i in 0 ..< int(nargs) do vals[i] = zvm.from_host_vm(z.vm, args[i])
	zvm.host_release_temps(z.vm)
	strings.builder_reset(&z.vm.out)
	v, rok := zvm.run_value_args(z.vm, fv, vals)
	out := strings.to_string(z.vm.out)
	if z.print_fn != nil && len(out) > 0 do z.print_fn(z.print_ctx, strings.clone_to_cstring(out, context.temp_allocator))
	if !rok {
		d := z.vm.defect.?
		z.defect = strings.clone_to_cstring(fmt.tprintf(`{{"code":%q,"message":%q}}`, d.code, d.message))
		return d.code == "Z0940" ? 2 : 1
	}
	z.defect = nil
	if result != nil {
		h := zvm.to_host_vm(z.vm, v)
		if h.s != nil && h.tag != .Bytes do h.s = strings.clone_to_cstring(string(h.s))
		result^ = h
	}
	return 0
}

// A host object for the program (spec §20.4): it can hold `ptr` and pass it back (a `HostRef`
// whose kind is `kind`), never read or forge it.
@(export, link_name = "zl_host_ref")
zl_host_ref :: proc "c" (z: ^ZL, ptr: rawptr, kind: cstring) -> zvm.Host_Value {
	context = runtime.default_context()
	iso(z)
	return zvm.Host_Value{tag = .HostRef, i = i64(uintptr(ptr)), s = kind}
}

// The descriptor to wait on (with poll/epoll/select, alongside the host's own) before calling
// zl_step again: readable when a fiber waiting on I/O can go on. -1 where there is none (then
// use zl_next_deadline alone). Spec §12.3.
@(export, link_name = "zl_wait_handle")
zl_wait_handle :: proc "c" (z: ^ZL) -> i32 {
	context = runtime.default_context()
	iso(z)
	if z.vm == nil do return -1
	return i32(zvm.host_wait_handle(z.vm))
}

// Runs a full collection now (a host that just dropped a lot, or wants exact stats).
@(export, link_name = "zl_collect")
zl_collect :: proc "c" (z: ^ZL) {
	context = runtime.default_context()
	iso(z)
	if z.vm == nil do return
	zvm.gc_collect(z.vm)
}

// The VM's memory and code as JSON: bytes live after the last collection, collections so far,
// and generations of code still held (hot reload reclaims the ones nothing uses).
@(export, link_name = "zl_stats")
zl_stats :: proc "c" (z: ^ZL) -> cstring {
	context = runtime.default_context()
	iso(z)
	if z.vm == nil do return `{}`
	live, collections, generations := zvm.vm_stats(z.vm)
	z.stats = strings.clone_to_cstring(fmt.tprintf(`{{"live_bytes":%d,"collections":%d,"generations":%d}}`, live, collections, generations))
	return z.stats
}

// A type's name as the program wrote it (the checker's display_type_name, without the
// checker): a shadowed prelude type without its suffix, a module's type as `net.Error`.
@(private)
display_type_name :: proc(name: string) -> string {
	n := strings.trim_suffix(name, "@prelude")
	if i := strings.index(n, "::"); i >= 0 {
		mod := n[:i]
		if slash := strings.last_index_byte(mod, '/'); slash >= 0 do mod = mod[slash + 1:]
		return strings.concatenate({mod, ".", n[i + 2:]}, context.temp_allocator)
	}
	return n
}
