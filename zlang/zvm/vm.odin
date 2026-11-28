package zvm

import "../diag"
import "../syntax"
import "base:intrinsics"
import "base:runtime"
import "../native"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strconv"
import "core:slice"
import "core:sync"
import "core:mem/virtual"
import "core:strings"
import "core:unicode/utf8"

Caps :: struct {
	next:   ^Caps,
	effect: string,
	inst:   ^Inst,
}

Inst_Clause :: struct {
	op:   string,
	clo:  ^Clo_O,
	kind: Clause_Kind,
	src:  ^syntax.Clause,
}

Inst :: struct {
	effect:      string,
	clauses:     [dynamic]Inst_Clause, // in source order; matched by op, then patterns
	clause_caps: ^Caps,
	native:      bool,
	host:        Host_Fn, // embedding: a host-implemented effect
	host_ctx:    rawptr,
	name:        string,    // a named handler's name ("" for inline clauses)
	site:        diag.Span, // where it was installed (its `handle`), for traces
	site_file:   int,
}

// The embedding ABI's value (C layout): scalars and strings cross the boundary by value.
Host_Tag :: enum i32 {
	Unit,
	Int,
	Float,
	Bool,
	String,
	Other,   // any other value: `s` holds its `show` text, `ref` a handle to pass it back
	List,    // `ref`, with `i` = length
	Record,  // `ref`, with `i` = number of fields
	Variant, // `ref`, `s` = constructor (`Option.Some`), `i` = number of arguments
	Map,     // `ref`
	Bytes,   // `s` points at `i` bytes (copied); `ref` also given
	HostRef, // a host object: `i` is the host's pointer, `s` its kind
	Wait,    // returned by a host operation: not ready, call me again when descriptor `i` is
	         // readable (`ref` = 0) or writable (`ref` = 1); the fiber waits on the poller
}

Host_Value :: struct {
	tag: Host_Tag,
	i:   i64,
	f:   f64,
	s:   cstring,
	ref: i64, // a handle (host.odin) for lists, records, variants, maps and other values
}

Host_Fn :: #type proc "c" (ctx: rawptr, op: cstring, args: [^]Host_Value, nargs: i32) -> Host_Value

// (Conversions across the C boundary are in host.odin: `to_host_vm`, `from_host_vm`.)

// Registers a host-implemented effect: its operations call `fn` (spec §12.2).
register_host_effect :: proc(vm: ^VM, effect: string, fn: Host_Fn, ctx: rawptr) {
	heap.perm_mode = true
	inst := gc_new(Inst, .Inst)
	inst^ = Inst{effect = effect, native = true, host = fn, host_ctx = ctx}
	vm.root_caps = push_cap(vm.root_caps, effect, inst)
	heap.perm_mode = false
}

// Calls top-level fn `key` with arguments, as the main fiber.
run_fn_args :: proc(vm: ^VM, key: string, args: []Val) -> (Val, bool) {
	id, ok := vm.p.fn_ids[key]
	if !ok {
		fail(vm, "Z0910", "no function `%s`", key)
		return UNIT, false
	}
	pr := resolve_fn(vm, vm.p.fns[id])
	if len(args) != pr.nparams {
		fail(vm, "Z0910", "`%s` takes %d argument(s), %d given", key, pr.nparams, len(args))
		return UNIT, false
	}
	return run_sync(vm, pr, nil, args)
}

// Calls a function value (a closure the host was handed, spec §20.4) to completion.
run_value_args :: proc(vm: ^VM, f: Val, args: []Val) -> (Val, bool) {
	if f.tag != .Clo {
		fail(vm, "Z0940", "this value is not a function")
		return UNIT, false
	}
	clo := as_clo(f)
	if len(args) != clo.proto.nparams {
		fail(vm, "Z0940", "this function takes %d argument(s), %d given", clo.proto.nparams, len(args))
		return UNIT, false
	}
	return run_sync(vm, clo.proto, clo, args)
}

@(private)
run_sync :: proc(vm: ^VM, pr: ^Proto, clo: ^Clo_O, args: []Val) -> (Val, bool) {
	// a synchronous call runs on its own scheduler; host-driven fibers wait meanwhile
	append(&vm.saved_scheds, vm.sched)
	defer {
		vm.sched = pop(&vm.saved_scheds)
	}
	saved_frames := len(vm.frames)
	vm.sched = {}
	vm.defect = nil
	if saved_frames > 0 && !vm.frames[saved_frames - 1].fiber_root do clear(&vm.frames) // left over from a defect
	s := &vm.sched
	fb := new_fiber(vm, nil)
	fb.is_main = true
	fb.state = .Running
	s.main = fb
	s.current = fb
	caps := clo != nil ? closure_caps(clo, vm.root_caps) : vm.root_caps
	if !push_frame(vm, pr, clo, args, -1, caps) do return UNIT, false
	vm.frames[len(vm.frames) - 1].fiber_root = true
	run(vm)
	return s.main_result, vm.defect == nil
}

// All live VMs: they share the process heap, so a collection marks every VM's roots.
@(thread_local) live_vms: [dynamic]^VM

vm_destroy :: proc(vm: ^VM) {
	for x, i in live_vms {
		if x == vm {
			unordered_remove(&live_vms, i)
			break
		}
	}
	if vm.regs_mapped do free_regs(vm.regs)
	else do delete(vm.regs)
	// an isolate takes its heap with it; a VM on a shared heap leaves its objects to the
	// next collection there
	if vm.isolated do isolate_free(&vm.own_heap, vm.programs[:])
}

next_vm_serial: u32 = 1 // updated atomically

Frame :: struct {
	proto:      ^Proto,
	clo:        ^Clo_O,
	pc:         int,
	base:       int,
	dest:       int, // result register relative to the caller's base; -1 discards
	caps:       ^Caps,
	prompt:     []^Inst, // non-nil: a prompt frame (a handle body)
	value_clo:  ^Clo_O,
	value_caps: ^Caps,
	serial:     u64, // prompt: boxes newer than this belong to the computation above it
	wait:       int, // register receiving a perform's result (relative)
	stop:       bool, // returning from this frame ends the current `run`
	fiber_root: bool, // the bottom frame of a fiber
	cleanup:    ^Clo_O, // `ensure`: runs when this frame is left (return, unwind, cancel)
	handled_by: ^Inst,  // a clause's frame: the handler instance that runs it (traces, §20.5)
	// the program's call that this prelude frame replaced by a tail call (`Async.spawn(…)` at
	// the end of a block): where a spawn or a defect in it is reported
	tail_span:  diag.Span,
	tail_file:  int,
}

Cont_O :: struct {
	frames: []Frame, // prompt first; bases relative to the segment
	regs:   []Val,
	serial: u64,
	resumed: bool, // resumed at least once, or finalized (its cleanups ran): see cont_finalize
	preempted: bool, // stopped between instructions (zl_step_budget): resuming delivers no value
}

Defect :: struct {
	code:    string,
	message: string,
	span:    diag.Span,
	file:    int,
	trace:   [dynamic]Trace_Frame, // innermost first (spec §20.5)
}

// One line of a stack trace: a function and where in it, or the spawn site of a fiber.
Trace_Frame :: struct {
	name:  string,
	span:  diag.Span,
	file:  int,
	spawn: bool,
}

TRACE_LIMIT :: 48

VM :: struct {
	p:         ^Program, // the current generation
	programs:  [dynamic]^Program, // every generation loaded (old code may still be running)
	slots:     map[string]int,    // fn key → slot
	slot_latest: [dynamic]^Proto, // slot → newest code
	slot_current: [dynamic]bool,
	build_time:   bool, // `zl build` computing values: what depends on the running system stays lazy
 // slot → its function is in the current program (a collection root)
	snapshot_gen: int,            // code from generations before this one never upgrades
	lambda_latest: map[string]^Proto, // the newest generation's lambda at each site
	reload_hook: proc(vm: ^VM),  // called between fibers and periodically (hot reload)
	upgrade:     bool,           // reload policy Upgrade (§11.5): move suspended fibers' frames
	worker:      bool,           // a Parallel.map worker: shares the main VM's code, read-only
	rec_plans:   [dynamic]Rec_Plan, // record migrations so far, for values built by draining code
	run_depth:   int,               // nested runs (instances, migrations) inside an outer run
	pinned:      [dynamic]Val,      // extra roots (a parallel worker's results)
	profiler:    ^Profiler,         // `--profile` (profile.odin), or nil
	repl_cells:  [dynamic]Val,      // `zl repl` bindings (`repl_cell(i)`)
	escaped:     [dynamic]Escaped,  // continuations that outlived their clause unresumed (weak)
	handles:     Host_Handles,      // values handed to an embedding host (host.odin)
	max_memory:  int,               // bytes live after a collection; 0 = no budget (spec §12.4)
	stack_regs:  int,               // register stack size (workers use a smaller one)
	regs_mapped: bool,              // regs came from the OS (alloc_regs), not the allocator
	replay:      [dynamic]Replay_Event, // `--replay`: recorded results of host-boundary inputs
	replay_pos:  int,
	replaying:   bool,
	stream_out:  bool,           // write Console output straight to stdout (else buffer it)
	trace:       ^os.File,       // JSON-lines log of every effect at the host boundary
	regs:      []Val,
	frames:    [dynamic]Frame,
	out:       strings.Builder,
	defect:    Maybe(Defect),
	fuel:      i64,
	slice_end: i64,  // zl_step_budget: preempt the running fiber when `steps` reaches this (-1: never)
	isolated:  bool, // an embedded VM with a heap of its own (gc.odin, isolates)
	own_heap:  Heap, // that heap, while another one is the thread's active heap
	heap_id:   u32,  // the heap this VM's objects live in: a collection marks only its VMs
	serial_id: u32,  // tags handles given to the host, so one VM's handle is refused by another
	preempted: bool, // the last run stopped because the budget was spent
	steps:     i64,
	root_caps: ^Caps,
	serial:    u64,
	high_water: int, // highest register window end since the last collection
	scratch:   [dynamic]Val,
	safepoints: int,
	sched:     Sched,
	ui_cells:    map[i64]map[string]Val, // UiCells: per-mount state cells, by call site
	ui_seen:     map[string]int,         // cells opened per site in this render (`begin` resets)
	ui_key:      i64,
	ui_next_key: i64,
	saved_scheds: [dynamic]Sched, // host-driven schedulers suspended during synchronous calls
}

// Gives every top-level fn of `p` a slot (new keys get new slots) and makes it the newest.
load_slots :: proc(vm: ^VM, p: ^Program) {
	append(&vm.programs, p)
	// closures find their site's newest code here; a site the new code dropped has none
	clear(&vm.lambda_latest)
	for site, pr in p.lambda_sites do vm.lambda_latest[site] = pr
	for pr, id in p.fns {
		key := pr.name
		slot, ok := vm.slots[key]
		if !ok {
			slot = len(vm.slot_latest)
			vm.slots[key] = slot
			append(&vm.slot_latest, pr)
		}
		pr.slot = slot
		vm.slot_latest[slot] = pr
		_ = id
	}
	// a function the program no longer has keeps its slot (old code may still call it) but
	// stops being a root: once nothing runs the generation holding its last code, the
	// generation goes and the slot is cleared (reclaim_generations), and a call through a
	// cleared slot runs the caller's own generation's code (resolve_fn)
	resize(&vm.slot_current, len(vm.slot_latest))
	for &c in vm.slot_current do c = false
	for pr in p.fns do vm.slot_current[pr.slot] = true
}

Reload_Report :: struct {
	updated:    int, // bodies that changed with the same signature
	signature:  int, // signature changed: existing callers keep the old version
	added:      int,
	immediate:  bool, // at most one body changed: running code picks it up at once (§11.3)
	refused:    bool, // live state can't be migrated automatically: nothing was published
	blockers:   [dynamic]string,
	migrated:   [dynamic]string, // one line per migrated type (§11.4)
	upgrade:    string,          // with the Upgrade policy: what moved into the new code (§11.5)
}

// Publishes a new generation (spec §11.3). Calls from any generation reach a function's
// newest body when its interface is unchanged; otherwise they stay on their own generation.
reload :: proc(vm: ^VM, np: ^Program) -> Reload_Report {
	r: Reload_Report
	// live state first (§11.4): a reload that would silently destroy or misread live values
	// is refused as a whole, and the running generation continues untouched
	pending, blockers := plan_migrations(vm, np)
	if len(blockers) > 0 {
		r.refused = true
		r.blockers = blockers
		return r
	}
	np.gen = vm.p.gen + 1
	for pr in np.fns {
		if slot, ok := vm.slots[pr.name]; ok {
			old := vm.slot_latest[slot]
			if old == nil do r.added += 1 // removed, reclaimed, and back
			else if old.iface != pr.iface do r.signature += 1
			else if old.body_hash != pr.body_hash do r.updated += 1
		} else {
			r.added += 1
		}
	}
	// Coherence (spec §11.3): a single body edit is provably harmless to mix with old code,
	// so it is published to running code at once. Several changed bodies may depend on each
	// other's new behaviour: frames from earlier generations then keep their own generation
	// (a snapshot), and only new entries (host calls, main, new fibers) run the new code.
	r.immediate = r.updated <= 1
	if !r.immediate do vm.snapshot_gen = np.gen
	relink_ctors(vm.p, np)
	load_slots(vm, np)
	vm.p = np
	if len(pending) > 0 do r.migrated = apply_migrations(vm, pending[:])
	if vm.upgrade do r.upgrade = upgrade_report_line(upgrade_fibers(vm))
	return r
}

// Constructor identity is stable across generations while a constructor keeps its type, arity
// and field types, so live values match the new code's patterns: the new program takes the
// old `Ctor_Info` (with the new declaration order, which the derived ordering follows). Runs
// only once a reload is accepted, so a refused one leaves the running version untouched.
relink_ctors :: proc(prev, np: ^Program) {
	for info, i in np.ctors {
		id, ok := prev.ctor_ids[info.name]
		if !ok do continue
		old := prev.ctors[id]
		if old == info || !ctor_same(old, info) do continue
		// an interned description (register 166) is keyed by its tag too: it moves to the key
		// of its new tag, which the new program's description had
		interned := heap.ctor_infos != nil && heap.ctor_infos[ctor_key(old^)] == old
		if interned {
			if k, _ := delete_key(&heap.ctor_infos, ctor_key(old^)); k != "" do delete(k, runtime.heap_allocator())
		}
		old.tag = info.tag
		if interned {
			key := ctor_key(old^)
			if _, has := heap.ctor_infos[key]; has do heap.ctor_infos[key] = old
			else do heap.ctor_infos[strings.clone(key, runtime.heap_allocator())] = old
		}
		np.ctors[i] = old
	}
}

ctor_same :: proc(a, b: ^Ctor_Info) -> bool {
	if a.type_name != b.type_name || a.arity != b.arity || len(a.fields) != len(b.fields) do return false
	for f, i in a.fields do if f != b.fields[i] do return false
	return true
}

// The code a closure of lambda `pr`, made by older code, runs now (spec §11.4): its site's
// newest lambda when what it captures has the same layout, else its own (draining), and never
// newer code for frames of a snapshot (§11.3), as for functions.
@(private)
resolve_lambda :: #force_inline proc(vm: ^VM, pr: ^Proto) -> ^Proto {
	if pr.site == "" || pr.prog == vm.p do return pr
	if pr.up_gen == vm.p.gen && pr.up != nil do return pr.up
	res := pr
	if pr.prog.gen >= vm.snapshot_gen {
		if latest, ok := vm.lambda_latest[pr.site]; ok && latest.layout == pr.layout && latest.nparams == pr.nparams do res = latest
	}
	pr.up, pr.up_gen = res, vm.p.gen
	return res
}

// The code a call to `pr` (as compiled in its caller's generation) should run now.
@(private)
resolve_fn :: #force_inline proc(vm: ^VM, pr: ^Proto) -> ^Proto {
	latest := vm.slot_latest[pr.slot]
	if latest != nil && latest.iface == pr.iface && pr.prog.gen >= vm.snapshot_gen do return latest
	return pr
}

@(private)
note_top :: #force_inline proc(vm: ^VM, t: int) {
	if t > vm.high_water do vm.high_water = t
}

// ZVM_GC_STRESS=1 collects at every safepoint (for testing the collector's roots).
gc_initial_threshold :: proc() -> int {
	if v, ok := os.lookup_env("ZVM_GC_DEBUG", context.temp_allocator); ok && v == "1" do gc_debug = true
	if v, ok := os.lookup_env("ZVM_GC_STRESS", context.temp_allocator); ok && v == "1" do return 1
	// `ZVM_GC_THRESHOLD=<MiB>`: the first collection's threshold, for measuring the collector
	if v, ok := os.lookup_env("ZVM_GC_THRESHOLD", context.temp_allocator); ok {
		if mb, okp := strconv.parse_int(v); okp && mb > 0 do return mb << 20
	}
	return 8 << 20
}

// Extra GC roots: every fiber the scheduler knows about.
mark_extra_roots :: proc(vm: ^VM) {
	for _, cells in vm.ui_cells do for _, v in cells do mark_val(v)
	for v in vm.pinned do mark_val(v)
	for v in vm.repl_cells do mark_val(v)
	for e in vm.escaped do for cl in e.cleanups do mark_ptr(cl)
	mark_host_handles(vm)
	for &saved in vm.saved_scheds do mark_sched(&saved)
	mark_sched(&vm.sched)
}

@(private)
mark_sched :: proc(s: ^Sched) {
	mark_ptr(s.current)
	mark_ptr(s.main)
	mark_val(s.main_result)
	for fb in s.live do mark_ptr(fb)
	for fb in s.queue do mark_ptr(fb)
	for fb in s.timers do mark_ptr(fb)
	for w in s.io_waits {
		mark_ptr(w.fiber)
		for v in w.args do mark_val(v) // the slice itself is not a VM object
	}
	for sc in s.scopes do if sc != nil do mark_ptr(sc)
}

STACK_REGS :: 1 << 20 // 16 MiB of registers; exceeding it is a defect, never corruption

vm_init :: proc(vm: ^VM, p: ^Program, slots_of: ^VM = nil) {
	vm.p = p
	// set once (the main thread, before any worker exists): workers only read them
	if user_show_hook == nil {
		user_show_hook = instance_show
		user_compare_hook = instance_compare
		user_eq_hook = instance_eq
	}
	if slots_of != nil {
		// a parallel worker shares the main VM's slot tables, read-only: protos are not
		// renumbered, and calls resolve to the same generation
		vm.slots = slots_of.slots
		vm.slot_latest = slots_of.slot_latest
		vm.slot_current = slots_of.slot_current
		vm.lambda_latest = slots_of.lambda_latest
		vm.snapshot_gen = slots_of.snapshot_gen
		append(&vm.programs, p)
	} else {
		load_slots(vm, p)
	}
	append(&live_vms, vm)
	vm.heap_id = heap.id
	vm.serial_id = sync.atomic_add(&next_vm_serial, 1)
	vm.regs, vm.regs_mapped = alloc_regs(vm.stack_regs > 0 ? vm.stack_regs : STACK_REGS)
	vm.out = strings.builder_make()
	vm.fuel = -1
	vm.slice_end = -1
	heap.perm_mode = true
	console := gc_new(Inst, .Inst)
	console^ = Inst{effect = "Console", native = true}
	async := gc_new(Inst, .Inst)
	async^ = Inst{effect = "Async", native = true}
	vm.root_caps = push_cap(push_cap(nil, "Console", console), "Async", async)
	for name in ([]string{"Spawn", "Fs", "Env", "UiCells", "Stderr", "Stdin", "Clock", "Process", "Signal", "Net", "Eval", "Random", "Debug"}) {
		inst := gc_new(Inst, .Inst)
		inst^ = Inst{effect = name, native = true}
		vm.root_caps = push_cap(vm.root_caps, name, inst)
	}
	heap.perm_mode = false
	if heap.threshold == 0 do heap.threshold = gc_initial_threshold()
}

// The register stack comes straight from the OS: its pages arrive zeroed and cost nothing
// until a frame touches them, so a VM's 16 MiB stack is free to create (zeroing it through the
// allocator took about 0.6 ms per VM, most of a VM's creation).
alloc_regs :: proc(n: int) -> (regs: []Val, mapped: bool) {
	data, err := virtual.reserve_and_commit(uint(n * size_of(Val)))
	if err != nil do return make([]Val, n), false
	return ([^]Val)(raw_data(data))[:n], true
}

free_regs :: proc(regs: []Val) {
	if len(regs) == 0 do return
	virtual.release(raw_data(regs), uint(len(regs) * size_of(Val)))
}

push_cap :: proc(next: ^Caps, effect: string, inst: ^Inst) -> ^Caps {
	c := gc_new(Caps, .Caps)
	c^ = Caps{next = next, effect = effect, inst = inst}
	return c
}

lookup_cap :: proc(caps: ^Caps, effect: string) -> ^Inst {
	for c := caps; c != nil; c = c.next do if c.effect == effect do return c.inst
	return nil
}

@(private)
fail :: proc(vm: ^VM, code: string, format: string, args: ..any) {
	if vm.defect != nil do return
	span: diag.Span
	file := 0
	if n := len(vm.frames); n > 0 {
		// report at the innermost frame of user code: a defect inside a prelude function
		// (file 0) is the caller's mistake, so point at the call
		fi := n - 1
		tail_site := false
		for i := n - 1; i >= 0; i -= 1 {
			if vm.frames[i].proto.file != 0 {
				fi = i
				break
			}
			if vm.frames[i].tail_file != 0 {
				// the program called this prelude function in tail position: point at that call
				fi = i
				tail_site = true
				break
			}
		}
		f := &vm.frames[fi]
		pc := max(f.pc - 1, 0)
		if tail_site {
			span, file = f.tail_span, f.tail_file
		} else {
			if fi == n - 1 && pc < len(f.proto.spans) do span = f.proto.spans[pc]
			else if fi < n - 1 && f.pc - 1 >= 0 && f.pc - 1 < len(f.proto.spans) do span = f.proto.spans[f.pc - 1]
			file = f.proto.file
		}
	}
	vm.defect = Defect{code = code, message = fmt.aprintf(format, ..args), span = span, file = file}
	d := &vm.defect.?
	d.trace = vm_trace(vm)
}

// The current stack, innermost frame first, then the spawn sites of the fibers it runs in.
vm_trace :: proc(vm: ^VM) -> [dynamic]Trace_Frame {
	out := make([dynamic]Trace_Frame)
	n := len(vm.frames)
	lambda_at: diag.Span
	lambda_file := -1
	for i := n - 1; i >= 0 && len(out) < TRACE_LIMIT; i -= 1 {
		f := &vm.frames[i]
		if f.proto == nil do continue
		pc := max(f.pc - 1, 0)
		span: diag.Span
		if pc < len(f.proto.spans) do span = f.proto.spans[pc]
		if strings.has_suffix(f.proto.name, "<lambda>") {
			// lambdas are not shown, but where one stands is where its function stands (a
			// `handle` body or a block runs inside the function that wrote it)
			if f.proto.file != 0 do lambda_at, lambda_file = span, f.proto.file
		} else if f.proto.file != 0 { // prelude internals are noise here
			if lambda_file == f.proto.file do span = lambda_at
			append(&out, Trace_Frame{name = f.proto.name, span = span, file = f.proto.file})
			lambda_file = -1
		}
		// a clause: which handler ran it, and where that handler was installed
		if h := f.handled_by; h != nil && h.site_file != 0 {
			who := h.name != "" ? fmt.aprintf("handled by %s", h.name) : "handled by the `handle`"
			append(&out, Trace_Frame{name = who, span = h.site, file = h.site_file})
		}
	}
	for fb := vm.sched.current; fb != nil && fb.parent != nil && len(out) < TRACE_LIMIT; fb = fb.parent {
		append(&out, Trace_Frame{name = "a fiber spawned", span = fb.spawn_span, file = fb.spawn_file, spawn = true})
	}
	return out
}

@(private)
top_of :: #force_inline proc(vm: ^VM) -> int {
	n := len(vm.frames)
	if n == 0 do return 0
	f := &vm.frames[n - 1]
	return f.base + f.proto.nregs
}

// Pushes a frame for `proto` at the top of the register stack, copying `args` into it.
@(private)
push_frame :: proc(vm: ^VM, proto: ^Proto, clo: ^Clo_O, args: []Val, dest: int, caps: ^Caps) -> bool {
	base := top_of(vm)
	if base + proto.nregs + 1 >= len(vm.regs) {
		fail(vm, "Z0912", "stack overflow (recursion too deep)")
		return false
	}
	copy(vm.regs[base:], args)
	note_top(vm, base + proto.nregs)
	append(&vm.frames, Frame{proto = proto, clo = clo, base = base, dest = dest, caps = caps})
	return true
}

@(private)
closure_caps :: proc(clo: ^Clo_O, caller: ^Caps) -> ^Caps {
	caps := clo.caps
	if clo.proto != nil {
		for label in clo.proto.latent {
			if inst := lookup_cap(caller, label); inst != nil do caps = push_cap(caps, label, inst)
		}
	}
	return caps
}

// ---------------------------------------------------------------- entry points

// Calls top-level fn `key` with the root capabilities and runs it to completion.
run_fn :: proc(vm: ^VM, key: string) -> (Val, bool) {
	id, ok := vm.p.fn_ids[key]
	if !ok {
		fail(vm, "Z0910", "no function `%s`", key)
		return UNIT, false
	}
	return run_main_fiber(vm, resolve_fn(vm, vm.p.fns[id]), vm.root_caps)
}

// Runs an `ensure` cleanup now, to completion (it may not wait).
run_cleanup :: proc(vm: ^VM, cl: ^Clo_O) {
	if !push_frame(vm, cl.proto, cl, nil, -1, closure_caps(cl, cl.caps)) do return
	vm.frames[len(vm.frames) - 1].stop = true
	run(vm)
}

// A defect ends the program, but cleanups still run (spec §5.4): those on the failing stack
// (innermost first), then those of every suspended fiber. The defect reported is the first.
cleanup_after_defect :: proc(vm: ^VM) {
	d := vm.defect
	if d == nil do return
	vm.defect = nil
	run_cleanups_above(vm, 0)
	vm.defect = nil
	for fb in vm.sched.live {
		k := fb.cont
		if k == nil do continue
		for i := len(k.frames) - 1; i >= 0; i -= 1 {
			if cl := k.frames[i].cleanup; cl != nil {
				k.frames[i].cleanup = nil
				run_cleanup(vm, cl)
				vm.defect = nil
			}
		}
	}
	vm.defect = d
}

// An escaped continuation never resumed (register 147): registered by `cont_escaped`, held
// weakly. When the collector finds it unreachable, it is freed and only its cleanups are kept
// (innermost first); at the end of the program, `finalize_escaped` runs what remains.
Escaped :: struct {
	k:        ^Cont_O,   // nil once collected
	cleanups: []^Clo_O,  // a collected continuation's cleanups, innermost first
}

cont_has_cleanups :: proc(k: ^Cont_O) -> bool {
	for &f in k.frames do if f.cleanup != nil do return true
	return false
}

// The end of the program: every escaped continuation that nothing resumed gives up its
// cleanups, newest capture first, each innermost first, as stacks unwind.
finalize_escaped :: proc(vm: ^VM) {
	d := vm.defect
	vm.defect = nil
	for len(vm.escaped) > 0 {
		e := pop(&vm.escaped)
		if e.k != nil {
			if e.k.resumed do continue
			e.k.resumed = true
			for i := len(e.k.frames) - 1; i >= 0; i -= 1 {
				if cl := e.k.frames[i].cleanup; cl != nil {
					e.k.frames[i].cleanup = nil
					run_cleanup(vm, cl)
					if d == nil && vm.defect != nil do d = vm.defect
					vm.defect = nil
				}
			}
		} else {
			for cl in e.cleanups {
				run_cleanup(vm, cl)
				if d == nil && vm.defect != nil do d = vm.defect
				vm.defect = nil
			}
			delete(e.cleanups)
		}
	}
	vm.defect = d
}

// Runs the cleanups of frames[from..] (innermost first): they are being discarded.
run_cleanups_above :: proc(vm: ^VM, from: int) {
	for i := len(vm.frames) - 1; i >= from; i -= 1 {
		if i >= len(vm.frames) do continue
		if cl := vm.frames[i].cleanup; cl != nil {
			vm.frames[i].cleanup = nil
			run_cleanup(vm, cl)
			if vm.defect != nil do return
		}
	}
}

run_proto_args :: proc(vm: ^VM, proto: ^Proto, args: []Val, caps: ^Caps) -> (Val, bool) {
	if !push_frame(vm, proto, nil, args, -1, caps) do return UNIT, false
	vm.frames[len(vm.frames) - 1].stop = true
	v := run(vm)
	return v, vm.defect == nil
}

run_proto :: proc(vm: ^VM, proto: ^Proto, caps: ^Caps) -> (Val, bool) {
	if !push_frame(vm, proto, nil, nil, -1, caps) do return UNIT, false
	vm.frames[len(vm.frames) - 1].stop = true
	v := run(vm)
	return v, vm.defect == nil
}

// ---------------------------------------------------------------- the interpreter

@(private)
// The VM running now (instances are called from inside value printing and comparison).
@(thread_local) cur_vm: ^VM

// Runs a hand-written instance function of the value's type, if it has one.
@(private)
run_instance :: proc(a: Val, b: Val, which: int, nargs: int) -> (Val, bool) {
	vm := cur_vm
	if vm == nil || a.tag != .Ctor do return UNIT, false
	inst, ok := vm.p.instances[as_ctor(a).ctor.type_name]
	if !ok do return UNIT, false
	id := which == 0 ? inst.show : (which == 1 ? inst.compare : inst.eq)
	if id < 0 do return UNIT, false
	if nargs == 2 && (b.tag != .Ctor || as_ctor(b).ctor.type_name != as_ctor(a).ctor.type_name) do return UNIT, false
	args := [2]Val{a, b}
	depth := len(vm.frames)
	r, ran := run_proto_args(vm, resolve_fn(vm, vm.p.fns[id]), args[:nargs], vm.root_caps)
	if !ran do resize(&vm.frames, depth) // a defect: the caller stops at its next check
	return r, ran
}

@(private)
instance_show :: proc(v: Val) -> (string, bool) {
	r, ok := run_instance(v, UNIT, 0, 1)
	if !ok do return "", cur_vm != nil && cur_vm.defect != nil
	return r.tag == .Str ? as_str(r) : "", true
}

@(private)
instance_compare :: proc(a, b: Val) -> (int, bool) {
	r, ok := run_instance(a, b, 1, 2)
	if !ok do return 0, false
	return int(r.i), true
}

@(private)
instance_eq :: proc(a, b: Val) -> (bool, bool) {
	if r, ok := run_instance(a, b, 2, 2); ok do return r.b, true
	// with only `compare` written, equality follows it
	if c, ok := instance_compare(a, b); ok do return c == 0, true
	return false, false
}

// A value was used as the wrong kind (register 149): only a forged or corrupted image can do
// that, since the compiler's code is typed. The program stops with a defect; what ran after
// the fault used inert stand-ins, so nothing read memory as the wrong kind.
// A pattern's field or element read past what the value holds (only after a skipped test).
@(cold)
bad_index :: proc() -> Val {
	type_faults += 1
	return UNIT
}

@(cold)
type_fault :: proc(vm: ^VM) {
	type_faults = 0
	fail(vm, "Z0951", "the image used a value as the wrong kind of value (a corrupted or forged image): it was stopped before it could read memory as that kind")
}

run :: proc(vm: ^VM) -> Val {
	regs := vm.regs
	saved_vm := cur_vm
	cur_vm = vm
	vm.run_depth += 1
	defer {
		if type_faults != 0 do type_fault(vm)
		cur_vm = saved_vm
		vm.run_depth -= 1
	}
	for {
		if sig := native.take_signal(); sig != 0 {
			// SIGINT/SIGTERM: cancel with cleanups, exit 128 + the signal (spec §20.1)
			fail(vm, EXIT, "%d", native.signal_status(sig))
		}
		if type_faults != 0 do type_fault(vm)
		if vm.defect != nil do return UNIT
		if vm.profiler != nil do profile_tick(vm)
		gc_safepoint(vm)
		vm.safepoints += 1
		if vm.safepoints & 4095 == 0 && vm.run_depth == 1 {
			// only the outermost run owns the temporaries: a nested run (a hand-written
			// instance called from inside printing) must not free its caller's
			free_all(context.temp_allocator)
			if vm.reload_hook != nil do vm.reload_hook(vm)
		}
		fi := len(vm.frames) - 1
		f := &vm.frames[fi]
		p := f.proto.prog // each frame runs against its own generation's tables
		code := f.proto.code[:]
		base := f.base
		pc := f.pc
		// inner loop: runs until the frame changes
		counting := vm.fuel >= 0 // read once per entry: only the host changes it, between runs
		inner: for {
			if counting {
				vm.steps += 1
				if vm.steps > vm.fuel {
					f.pc = pc + 1
					fail(vm, "Z0908", "out of fuel after %d steps", vm.fuel)
					return UNIT
				}
				if vm.slice_end >= 0 && vm.steps >= vm.slice_end && vm.run_depth == 1 {
					// the host's budget is spent: the fiber stops before this instruction
					f.pc = pc
					if preempt(vm) do return UNIT
				}
			}
			when ODIN_DEBUG {
				if pc >= len(code) {
					fmt.eprintf("zvm: fell off the end of `%s` (%d instrs)\n", f.proto.name, len(code))
					for x, i in code do fmt.eprintf("  %3d %v a=%d b=%d c=%d\n", i, x.op, x.a, x.b, x.c)
					return UNIT
				}
			}
			ins := code[pc]
			pc += 1
			a := base + int(ins.a)
			switch ins.op {
			case .Nop:
			case .Move:
				regs[a] = regs[base + int(ins.b)]
			case .LoadK:
				regs[a] = f.proto.consts[ins.b]
			case .LoadInt:
				regs[a] = vint(i64(i32(ins.b)))
			case .LoadUnit:
				regs[a] = UNIT
			case .LoadBool:
				regs[a] = vbool(ins.b != 0)
			case .LoadGFn:
				c := gc_new(Clo_O, .Clo)
				c^ = Clo_O{kind = .Global, proto = resolve_fn(vm, p.fns[ins.b]), caps = f.caps, arity = p.fns[ins.b].nparams}
				regs[a] = vptr(.Clo, c)
			case .LoadGVal:
				id := int(ins.b)
				if p.val_state[id] != 2 {
					if p.val_state[id] == 1 {
						f.pc = pc
						fail(vm, "Z0913", "top-level value `%s` depends on itself", p.vals[id].name)
						return UNIT
					}
					p.val_state[id] = 1
					f.pc = pc
					v, ok := run_proto(vm, p.vals[id], nil)
					if !ok do return UNIT
					p.val_cache[id] = v
					p.val_state[id] = 2
					f = &vm.frames[fi] // frames may have grown and moved
				}
				regs[a] = p.val_cache[id]
			case .LoadBuiltin:
				c := gc_new(Clo_O, .Clo)
				c^ = Clo_O{kind = .Builtin, builtin = int(ins.b), arity = builtin_arity(p.builtins[ins.b])}
				regs[a] = vptr(.Clo, c)
			case .LoadCtorFn:
				c := gc_new(Clo_O, .Clo)
				c^ = Clo_O{kind = .Ctor, ctor = p.ctors[ins.b], arity = p.ctors[ins.b].arity}
				regs[a] = vptr(.Clo, c)
			case .LoadSelf:
				// only a local fn's code names itself; elsewhere (a forged image) it faults
				regs[a] = vptr(.Clo, f.clo != nil ? f.clo : fault_clo())
			case .LoadCap:
				regs[a] = f.clo.captures[ins.b]
			case .LoadCapBox:
				regs[a] = as_box(f.clo.captures[ins.b]).v
			case .StoreCapBox:
				as_box(f.clo.captures[ins.a]).v = regs[base + int(ins.b)]
			case .Box:
				b := gc_new(Box_O, .Box)
				vm.serial += 1
				b^ = Box_O{v = regs[a], serial = vm.serial}
				regs[a] = vptr(.Box, b)
			case .LoadBox:
				regs[a] = as_box(regs[base + int(ins.b)]).v
			case .StoreBox:
				as_box(regs[a]).v = regs[base + int(ins.b)]
			case .Closure:
				proto := p.protos[ins.b]
				c := gc_new(Clo_O, .Clo)
				c^ = Clo_O{kind = .Proto, proto = proto, caps = f.caps, arity = proto.nparams}
				c.captures = gc_vals(len(proto.caps))
				for src, i in proto.caps {
					if src.from_reg do c.captures[i] = regs[base + src.idx]
					else if src.idx < 0 do c.captures[i] = vptr(.Clo, f.clo)
					else do c.captures[i] = f.clo.captures[src.idx]
				}
				regs[a] = vptr(.Clo, c)
			case .AddIK:
				k := i64(i32(ins.c))
				r, of := intrinsics.overflow_add(regs[base + int(ins.b)].i, k)
				if of {f.pc = pc; fail(vm, "Z0901", "integer overflow: %d + %d", regs[base + int(ins.b)].i, k); return UNIT}
				regs[a] = vint(r)
			case .SubIK:
				k := i64(i32(ins.c))
				r, of := intrinsics.overflow_sub(regs[base + int(ins.b)].i, k)
				if of {f.pc = pc; fail(vm, "Z0901", "integer overflow: %d - %d", regs[base + int(ins.b)].i, k); return UNIT}
				regs[a] = vint(r)
			case .LtIK:
				regs[a] = vbool(regs[base + int(ins.b)].i < i64(i32(ins.c)))
			case .LeIK:
				regs[a] = vbool(regs[base + int(ins.b)].i <= i64(i32(ins.c)))
			case .GtIK:
				regs[a] = vbool(regs[base + int(ins.b)].i > i64(i32(ins.c)))
			case .GeIK:
				regs[a] = vbool(regs[base + int(ins.b)].i >= i64(i32(ins.c)))
			case .EqIK:
				regs[a] = vbool(regs[base + int(ins.b)].i == i64(i32(ins.c)))
			case .NeIK:
				regs[a] = vbool(regs[base + int(ins.b)].i != i64(i32(ins.c)))
			case .AddI:
				r, of := intrinsics.overflow_add(regs[base + int(ins.b)].i, regs[base + int(ins.c)].i)
				if of {f.pc = pc; fail(vm, "Z0901", "integer overflow: %d + %d", regs[base + int(ins.b)].i, regs[base + int(ins.c)].i); return UNIT}
				regs[a] = vint(r)
			case .SubI:
				r, of := intrinsics.overflow_sub(regs[base + int(ins.b)].i, regs[base + int(ins.c)].i)
				if of {f.pc = pc; fail(vm, "Z0901", "integer overflow: %d - %d", regs[base + int(ins.b)].i, regs[base + int(ins.c)].i); return UNIT}
				regs[a] = vint(r)
			case .MulI:
				r, of := intrinsics.overflow_mul(regs[base + int(ins.b)].i, regs[base + int(ins.c)].i)
				if of {f.pc = pc; fail(vm, "Z0901", "integer overflow: %d * %d", regs[base + int(ins.b)].i, regs[base + int(ins.c)].i); return UNIT}
				regs[a] = vint(r)
			case .DivI, .ModI:
				x := regs[base + int(ins.b)].i
				y := regs[base + int(ins.c)].i
				if y == 0 {f.pc = pc; fail(vm, "Z0902", "division by zero"); return UNIT}
				if x == min(i64) && y == -1 {f.pc = pc; fail(vm, "Z0901", "integer overflow: %d / -1", x); return UNIT}
				regs[a] = vint(ins.op == .DivI ? x / y : x % y)
			case .AddW:
				regs[a] = vint(regs[base + int(ins.b)].i + regs[base + int(ins.c)].i)
			case .SubW:
				regs[a] = vint(regs[base + int(ins.b)].i - regs[base + int(ins.c)].i)
			case .MulW:
				regs[a] = vint(regs[base + int(ins.b)].i * regs[base + int(ins.c)].i)
			case .BAnd:
				regs[a] = vint(regs[base + int(ins.b)].i & regs[base + int(ins.c)].i)
			case .BOr:
				regs[a] = vint(regs[base + int(ins.b)].i | regs[base + int(ins.c)].i)
			case .BXor:
				regs[a] = vint(regs[base + int(ins.b)].i ~ regs[base + int(ins.c)].i)
			case .BNot:
				regs[a] = vint(~regs[base + int(ins.b)].i)
			case .Shl, .Shr, .Ushr:
				x := regs[base + int(ins.b)].i
				k := regs[base + int(ins.c)].i
				if k < 0 || k >= 64 {f.pc = pc; fail(vm, "Z0922", "shift by %d (the amount must be 0 to 63)", k); return UNIT}
				#partial switch ins.op {
				case .Shl:  regs[a] = vint(x << u64(k))
				case .Shr:  regs[a] = vint(x >> u64(k))
				case .Ushr: regs[a] = vint(i64(u64(x) >> u64(k)))
				}
			case .NegI:
				x := regs[base + int(ins.b)].i
				if x == min(i64) {f.pc = pc; fail(vm, "Z0901", "integer overflow negating %d", x); return UNIT}
				regs[a] = vint(-x)
			case .AddF:
				regs[a] = vfloat(regs[base + int(ins.b)].f + regs[base + int(ins.c)].f)
			case .SubF:
				regs[a] = vfloat(regs[base + int(ins.b)].f - regs[base + int(ins.c)].f)
			case .MulF:
				regs[a] = vfloat(regs[base + int(ins.b)].f * regs[base + int(ins.c)].f)
			case .DivF:
				regs[a] = vfloat(regs[base + int(ins.b)].f / regs[base + int(ins.c)].f)
			case .ModF:
				regs[a] = vfloat(math.mod(regs[base + int(ins.b)].f, regs[base + int(ins.c)].f))
			case .NegF:
				regs[a] = vfloat(-regs[base + int(ins.b)].f)
			// Eq, Ne, LtV, LeV, Interp and CallB may run a hand-written instance (a nested run
			// that can grow vm.frames): they refresh `f`
			case .Eq:
				regs[a] = vbool(equal(regs[base + int(ins.b)], regs[base + int(ins.c)]))
				f = &vm.frames[fi]
				if vm.defect != nil do return UNIT
			case .Ne:
				regs[a] = vbool(!equal(regs[base + int(ins.b)], regs[base + int(ins.c)]))
				f = &vm.frames[fi]
				if vm.defect != nil do return UNIT
			case .LtI:
				regs[a] = vbool(regs[base + int(ins.b)].i < regs[base + int(ins.c)].i)
			case .LeI:
				regs[a] = vbool(regs[base + int(ins.b)].i <= regs[base + int(ins.c)].i)
			case .LtF:
				regs[a] = vbool(regs[base + int(ins.b)].f < regs[base + int(ins.c)].f)
			case .LeF:
				regs[a] = vbool(regs[base + int(ins.b)].f <= regs[base + int(ins.c)].f)
			case .LtV:
				regs[a] = vbool(compare(regs[base + int(ins.b)], regs[base + int(ins.c)]) < 0)
				f = &vm.frames[fi]
				if vm.defect != nil do return UNIT
			case .LeV:
				regs[a] = vbool(compare(regs[base + int(ins.b)], regs[base + int(ins.c)]) <= 0)
				f = &vm.frames[fi]
				if vm.defect != nil do return UNIT
			case .LtS:
				regs[a] = vbool(strings.compare(as_str(regs[base + int(ins.b)]), as_str(regs[base + int(ins.c)])) < 0)
			case .LeS:
				regs[a] = vbool(strings.compare(as_str(regs[base + int(ins.b)]), as_str(regs[base + int(ins.c)])) <= 0)
			case .ConcatS:
				o := gc_new(Str_O, .Str)
				o.s = gc_concat(as_str(regs[base + int(ins.b)]), as_str(regs[base + int(ins.c)]))
				regs[a] = vptr(.Str, o)
			case .ConcatL:
				// `xs ++ ys`: append ys at xs's frontier when possible (as `push` does)
				x := as_list(regs[base + int(ins.b)])
				y := as_list(regs[base + int(ins.c)])
				r := regs[base + int(ins.b)]
				if len(y.items) > 0 {
					r = list_push(x, y.items[0])
					for item in y.items[1:] do r = list_push(as_list(r), item)
				}
				regs[a] = r
			case .Not:
				regs[a] = vbool(!regs[base + int(ins.b)].b)
			case .Jmp:
				if int(ins.b) < pc {
					// a loop's back edge is a safepoint: collection, signals, hot reload
					vm.safepoints += 1
					if heap.allocated >= heap.threshold || vm.safepoints & 4095 == 0 {
						f.pc = int(ins.b)
						break inner
					}
				}
				pc = int(ins.b)
			case .JmpF:
				if !regs[a].b do pc = int(ins.b)
			case .JmpT:
				if regs[a].b do pc = int(ins.b)
			case .NewList:
				items := gc_vals(int(ins.c))
				copy(items, regs[base + int(ins.b):][:int(ins.c)])
				regs[a] = new_list(items)
			case .Index:
				l := as_list(regs[base + int(ins.b)])
				i := regs[base + int(ins.c)].i
				if i < 0 || i >= i64(len(l.items)) {
					f.pc = pc
					fail(vm, "Z0903", "index %d out of bounds for a list of length %d", i, len(l.items))
					return UNIT
				}
				regs[a] = l.items[i]
			case .NewRec:
				d := &p.recs[ins.c]
				r := gc_new(Rec_O, .Rec)
				r.shape = d.shape
				r.vals = gc_vals(len(d.perm))
				for src, i in d.perm do r.vals[i] = regs[base + int(ins.b) + src]
				regs[a] = vptr(.Rec, r)
			case .UpdRec:
				regs[a] = update_record(p, as_rec(regs[base + int(ins.b)]), &p.recs[ins.c], regs[base + int(ins.b) + 1:])
			case .GetField:
				r := as_rec(regs[base + int(ins.b)])
				// an inline cache per instruction: the last shape seen and its field's index, so a
				// field read is a compare and a load (Deutsch & Schiffman's inline caches). Parallel
				// workers share the code, so they skip it rather than race on it.
				if !vm.worker {
					ics := f.proto.field_ic
					if ics == nil {
						ics = make([]Field_IC, len(f.proto.code), runtime.heap_allocator()) // freed with its generation
						f.proto.field_ic = ics
					}
					ic := &ics[pc - 1]
					if ic.shape == r.shape && ic.shape != nil {
						regs[a] = r.vals[ic.idx]
						continue
					}
					name := as_str(f.proto.consts[ins.c])
					for nm, i in r.shape.names {
						if nm == name {
							ic^ = Field_IC{shape = r.shape, idx = i}
							regs[a] = r.vals[i]
							break
						}
					}
					if ic.shape == r.shape do continue
				}
				name := as_str(f.proto.consts[ins.c])
				v, ok := rec_get(r, name)
				if !ok && migrate_lazily(vm, r) do v, ok = rec_get(r, name)
				if !ok {f.pc = pc; fail(vm, "Z0909", "record has no field `%s` (a value from an older code generation? reload changed its type)", name); return UNIT}
				regs[a] = v
			case .NewCtor:
				info := p.ctors[ins.b]
				c := gc_new(Ctor_O, .Ctor)
				c.ctor = info
				if info.arity > 0 {
					c.args = gc_vals(info.arity)
					copy(c.args, regs[base + int(ins.c):][:info.arity])
				}
				regs[a] = vptr(.Ctor, c)
			case .TestCtor:
				v := regs[a]
				if v.tag != .Ctor || as_ctor(v).ctor != p.ctors[ins.b] do pc = int(ins.c)
			case .GetArg:
				// the compiler tests the constructor first (TestCtor); a forged image that
				// skips the test faults instead of reading past the fields (register 149)
				args := as_ctor(regs[base + int(ins.b)]).args
				if int(ins.c) < len(args) do #no_bounds_check regs[a] = args[ins.c]
				else do regs[a] = bad_index()
			case .TestLen:
				if len(as_list(regs[a]).items) != int(ins.b) do pc = int(ins.c)
			case .TestLenGe:
				if len(as_list(regs[a]).items) < int(ins.b) do pc = int(ins.c)
			case .ListGet:
				items := as_list(regs[base + int(ins.b)]).items
				if int(ins.c) < len(items) do #no_bounds_check regs[a] = items[ins.c]
				else do regs[a] = bad_index()
			case .ListRest:
				src := as_list(regs[base + int(ins.b)])
				l := gc_new(List_O, .List)
				l.items = src.items[min(int(ins.c), len(src.items)):]
				if int(ins.c) > len(src.items) do bad_index()
				l.block = src.block // shares the backing array
				regs[a] = vptr(.List, l)
			case .Interp:
				sb := strings.builder_make(context.temp_allocator)
				for i in 0 ..< int(ins.c) do write_val(&sb, regs[base + int(ins.b) + i], true)
				regs[a] = vstr(strings.to_string(sb))
				f = &vm.frames[fi]
				if vm.defect != nil do return UNIT
			case .CallA:
				// an ability method: the implementation for the receiver's type (spec §3.8)
				am := &p.ability_methods[ins.b]
				recv := regs[base + int(ins.c)]
				id, found := am.impls[val_type_name(recv)]
				if !found {f.pc = pc; fail(vm, "Z0917", "no `%s` for `%s`", am.name, show(recv)); return UNIT}
				callee := resolve_fn(vm, p.fns[id])
				nb := base + int(ins.c)
				if nb + callee.nregs + 1 >= len(regs) {f.pc = pc; fail(vm, "Z0912", "stack overflow (recursion too deep)"); return UNIT}
				f.pc = pc
				note_top(vm, nb + callee.nregs)
				append(&vm.frames, Frame{proto = callee, base = nb, dest = int(ins.a), caps = f.caps})
				break inner
			case .Call:
				callee := resolve_fn(vm, p.fns[ins.b])
				nb := base + int(ins.c)
				if nb + callee.nregs + 1 >= len(regs) {f.pc = pc; fail(vm, "Z0912", "stack overflow (recursion too deep)"); return UNIT}
				f.pc = pc
				note_top(vm, nb + callee.nregs)
				append(&vm.frames, Frame{proto = callee, base = nb, dest = int(ins.a), caps = f.caps})
				// fast path: keep dispatching in this loop (the outer loop only for safepoints)
				vm.safepoints += 1
				if heap.allocated >= heap.threshold || vm.safepoints & 4095 == 0 do break inner
				fi = len(vm.frames) - 1
				f = &vm.frames[fi]
				p = callee.prog
				code = callee.code[:]
				base = nb
				pc = 0
			case .TailCall:
				callee := resolve_fn(vm, p.fns[ins.b])
				n := callee.nparams
				copy(regs[base:][:n], regs[base + int(ins.c):][:n])
				if base + callee.nregs + 1 >= len(regs) {f.pc = pc; fail(vm, "Z0912", "stack overflow"); return UNIT}
				if f.proto.file != 0 && callee.file == 0 {
					if pc - 1 < len(f.proto.spans) do f.tail_span, f.tail_file = f.proto.spans[pc - 1], f.proto.file
				} else if callee.file != 0 {
					f.tail_file = 0
				}
				f.proto = callee
				f.clo = nil
				note_top(vm, base + callee.nregs)
				pc = 0
				code = f.proto.code[:]
				p = callee.prog // a reloaded callee runs against its own generation's tables
				// a tail call is a safepoint (a tail-recursive loop never leaves this frame)
				vm.safepoints += 1
				if heap.allocated >= heap.threshold || vm.safepoints & 4095 == 0 {
					f.pc = 0
					break inner
				}
			case .CallV, .TailCallV:
				f.pc = pc
				ok, ret_reg := call_value(vm, fi, int(ins.b), int(ins.c), int(ins.a), ins.op == .TailCallV)
				if !ok do return UNIT
				if ret_reg >= 0 {
					// a tail call of a builtin or constructor: return its value now
					done, result := return_from(vm, regs[base + ret_reg])
					if done do return result
				}
				break inner
			case .CallB:
				id := int(ins.b)
				n := builtin_arity_of(p.builtin_code[id])
				f.pc = pc
				v, ok := call_builtin(vm, id, regs[base + int(ins.c):][:n])
				if !ok do return UNIT
				regs[a] = v
				f = &vm.frames[fi]
				if vm.defect != nil do return UNIT
			case .Ret:
				v := regs[a]
				if fi > 0 && f.prompt == nil && !f.fiber_root && !f.stop && f.dest >= 0 && f.cleanup == nil {
					// fast path: an ordinary frame returning to its caller (dropped without copying it out)
					dest := f.dest
					(^runtime.Raw_Dynamic_Array)(&vm.frames).len -= 1
					fi -= 1
					f = &vm.frames[fi]
					base = f.base
					regs[base + dest] = v
					p = f.proto.prog
					code = f.proto.code[:]
					pc = f.pc
					continue
				}
				f.pc = pc
				done, result := return_from(vm, v)
				if done do return result
				break inner
			case .Perform:
				od := &p.ops[ins.b]
				n := op_arity(vm, od)
				args := make([]Val, n, context.temp_allocator)
				copy(args, regs[base + int(ins.c):][:n])
				f.pc = pc
				f.wait = int(ins.a)
				if !perform(vm, f.caps, od.effect, od.op, args, int(ins.a)) do return UNIT
				break inner
			case .Handle:
				f.pc = pc
				if !handle(vm, fi, int(ins.b), int(ins.c), int(ins.a)) do return UNIT
				break inner
			case .Hole:
				f.pc = pc
				if len(f.proto.consts) == 0 {
					// a function tree shaking removed (shake.odin): reaching it is a toolchain bug
					fail(vm, "Z0906", "`%s` was %s", f.proto.name, STUB_MESSAGE)
					return UNIT
				}
				fail(vm, "Z0906", "reached hole `%s` at run time; fill it in", as_str(f.proto.consts[ins.b]))
				return UNIT
			case .MatchFail:
				f.pc = pc
				fail(vm, "Z0909", "no match arm matched `%s` (a value from an older code generation?)", show(regs[a]))
				return UNIT
			}
		}
	}
}

@(private)
op_arity :: #force_inline proc(vm: ^VM, od: ^Op_Desc) -> int {
	return od.nargs
}

@(private)
update_record :: proc(p: ^Program, base: ^Rec_O, d: ^Rec_Desc, vals: []Val) -> Val {
	// the common case: every updated field exists already, so the result has the base's shape
	// and only the updated slots differ (no merge, sort or shape lookup)
	same := true
	idxs: [16]int
	if len(d.names) <= len(idxs) {
		for name, i in d.names {
			idxs[i] = -1
			for n, j in base.shape.names do if n == name {idxs[i] = j; break}
			if idxs[i] < 0 {same = false; break}
		}
	} else do same = false
	if same {
		r := gc_new(Rec_O, .Rec)
		r.shape = base.shape
		r.vals = gc_vals(len(base.vals))
		copy(r.vals, base.vals)
		for i in 0 ..< len(d.names) do r.vals[idxs[i]] = vals[i]
		return vptr(.Rec, r)
	}
	names := make([dynamic]string, context.temp_allocator)
	out := make([dynamic]Val, context.temp_allocator)
	for n, i in base.shape.names {
		append(&names, n)
		append(&out, base.vals[i])
	}
	for name, i in d.names {
		found := false
		for n, j in names {
			if n == name {
				out[j] = vals[i]
				found = true
				break
			}
		}
		if !found {
			append(&names, name)
			append(&out, vals[i])
		}
	}
	// canonical order: sorted by name (insertion sort; records are small)
	idx := make([]int, len(names), context.temp_allocator)
	for i in 0 ..< len(idx) do idx[i] = i
	for i in 1 ..< len(idx) {
		j := i
		for j > 0 && names[idx[j - 1]] > names[idx[j]] {
			idx[j - 1], idx[j] = idx[j], idx[j - 1]
			j -= 1
		}
	}
	sorted := make([]string, len(names), context.temp_allocator)
	for k, i in idx do sorted[i] = names[k]
	r := gc_new(Rec_O, .Rec)
	r.shape = intern_shape(p.shapes, sorted)
	r.vals = gc_vals(len(names))
	for k, i in idx do r.vals[i] = out[k]
	return vptr(.Rec, r)
}

// Calls the function value at R[b] with `n` arguments at R[b+1 ..]. `fi` is the caller.
@(private)
call_value :: proc(vm: ^VM, fi: int, b: int, n: int, dest: int, tail: bool) -> (ok: bool, ret_reg: int) {
	ret_reg = -1
	f := &vm.frames[fi]
	regs := vm.regs
	callee := regs[f.base + b]
	args := regs[f.base + b + 1:][:n]
	if callee.tag == .Cont {
		arg := n > 0 ? args[0] : UNIT
		if tail && f.prompt == nil && !f.stop {
			// tail resume: the clause frame ends, the thawed computation returns to its caller
			d := f.dest
			pop(&vm.frames)
			return resume(vm, (^Cont_O)(callee.p), arg, d), -1
		}
		return resume(vm, (^Cont_O)(callee.p), arg, dest), -1
	}
	c := as_clo(callee)
	switch c.kind {
	case .Proto, .Global:
		caps := c.kind == .Proto ? closure_caps(c, f.caps) : c.caps
		target := c.kind == .Global ? resolve_fn(vm, c.proto) : resolve_lambda(vm, c.proto)
		if tail && f.prompt == nil {
			copy(regs[f.base:][:n], args)
			if f.base + target.nregs + 1 >= len(regs) {fail(vm, "Z0912", "stack overflow"); return false, -1}
			f.proto = target
			f.clo = c
			f.caps = caps
			f.pc = 0
			note_top(vm, f.base + target.nregs)
			return true, -1
		}
		nb := f.base + b + 1
		if nb + target.nregs + 1 >= len(regs) {fail(vm, "Z0912", "stack overflow (recursion too deep)"); return false, -1}
		note_top(vm, nb + target.nregs)
		append(&vm.frames, Frame{proto = target, clo = c, base = nb, dest = dest, caps = caps})
		return true, -1
	case .Builtin, .Ctor:
		v: Val
		if n != c.arity {
			// typed code always passes a builtin or constructor its arity; only a forged image
			// doesn't, and the builtin would read past its arguments (register 149)
			type_faults += 1
			regs[f.base + (tail ? b : dest)] = UNIT
			return true, tail ? b : -1
		}
		if c.kind == .Builtin {
			r, bok := call_builtin(vm, c.builtin, args)
			if !bok do return false, -1
			v = r
		} else {
			o := gc_new(Ctor_O, .Ctor)
			o.ctor = c.ctor
			o.args = gc_vals(n)
			copy(o.args, args)
			v = vptr(.Ctor, o)
		}
		if tail {
			regs[f.base + b] = v
			return true, b
		}
		regs[f.base + dest] = v
		return true, -1
	}
	return true, -1
}

// Returns `v` from the top frame. Reports `done` when a stop frame returned.
@(private)
return_from :: proc(vm: ^VM, v: Val) -> (done: bool, result: Val) {
	v := v
	if cl := vm.frames[len(vm.frames) - 1].cleanup; cl != nil {
		// `ensure`: the value goes to the caller's register first (a GC root), then the
		// cleanup runs, then the frame is gone
		top := &vm.frames[len(vm.frames) - 1]
		top.cleanup = nil
		if top.dest >= 0 && len(vm.frames) > 1 {
			caller := &vm.frames[len(vm.frames) - 2]
			vm.regs[caller.base + top.dest] = v
		}
		run_cleanup(vm, cl)
		if vm.defect != nil do return true, UNIT
		if top := &vm.frames[len(vm.frames) - 1]; top.dest >= 0 && len(vm.frames) > 1 {
			v = vm.regs[vm.frames[len(vm.frames) - 2].base + top.dest]
		}
	}
	f := pop(&vm.frames)
	if f.fiber_root do return fiber_finished(vm, v)
	if f.prompt != nil && f.value_clo != nil {
		// the handled computation finished normally: apply the `value` clause
		args := [1]Val{v}
		push_frame(vm, f.value_clo.proto, f.value_clo, args[:], f.dest, f.value_caps)
		vm.frames[len(vm.frames) - 1].stop = f.stop
		return false, UNIT
	}
	if f.stop do return true, v
	if f.dest >= 0 && len(vm.frames) > 0 {
		caller := &vm.frames[len(vm.frames) - 1]
		vm.regs[caller.base + f.dest] = v
	}
	return false, UNIT
}

// ---------------------------------------------------------------- effects

@(private)
handle :: proc(vm: ^VM, fi: int, desc_id: int, slot_base: int, dest: int) -> bool {
	f := &vm.frames[fi]
	p := f.proto.prog
	regs := vm.regs
	d := p.handles[desc_id]
	base := f.base + slot_base
	body := as_clo(regs[base])
	insts := gc_ptrs(^Inst, len(d.insts))
	value_clo: ^Clo_O
	value_caps := f.caps
	for &id, i in d.insts {
		inst := gc_new(Inst, .Inst)
		inst.effect = id.effect
		inst.clauses = make([dynamic]Inst_Clause, runtime.heap_allocator()) // freed when the Inst is collected
		if id.named != nil {
			nh := id.named
			args := regs[base + id.arg_slot:][:nh.nparams]
			for cd in nh.clauses {
				append(&inst.clauses, Inst_Clause{op = cd.op, clo = named_closure(nh.protos[cd.slot], args), kind = cd.kind, src = cd.src})
			}
			if nh.value != nil do value_clo = named_closure(nh.value, args)
		} else {
			for cd in id.clauses {
				append(&inst.clauses, Inst_Clause{op = cd.op, clo = as_clo(regs[base + cd.slot]), kind = cd.kind, src = cd.src})
			}
		}
		if id.named != nil do inst.name = id.named.name
		if f.pc - 1 >= 0 && f.pc - 1 < len(f.proto.spans) do inst.site = f.proto.spans[f.pc - 1]
		inst.site_file = f.proto.file
		insts[i] = inst
	}
	if d.value_slot >= 0 do value_clo = as_clo(regs[base + d.value_slot])
	body_caps := f.caps
	for inst in insts do body_caps = push_cap(body_caps, inst.effect, inst)
	for inst in insts {
		caps := f.caps
		for other in insts do if other != inst do caps = push_cap(caps, other.effect, other)
		inst.clause_caps = caps
	}
	// named value clauses see their siblings, like the other clauses
	for &id, i in d.insts {
		if id.named != nil && id.named.value != nil && d.value_slot < 0 do value_caps = insts[i].clause_caps
	}
	if !push_frame(vm, body.proto, body, nil, dest, body_caps) do return false
	nf := &vm.frames[len(vm.frames) - 1]
	nf.prompt = insts
	nf.value_clo = value_clo
	nf.value_caps = value_caps
	nf.serial = vm.serial
	return true
}

@(private)
named_closure :: proc(pr: ^Proto, args: []Val) -> ^Clo_O {
	c := gc_new(Clo_O, .Clo)
	c^ = Clo_O{kind = .Proto, proto = pr, arity = pr.nparams}
	c.captures = gc_vals(len(pr.caps))
	for src, i in pr.caps do if src.from_reg && src.idx < len(args) do c.captures[i] = args[src.idx]
	return c
}

@(private)
clause_matches :: proc(cl: ^syntax.Clause, args: []Val) -> bool {
	for _, i in cl.params {
		if i >= len(args) do return false
		if i < len(cl.heads) && cl.heads[i] != "" {
			h := runtime_head(args[i])
			if h != cl.heads[i] && h != "{record}" do return false
		}
		if i < len(cl.pats) && cl.pats[i] != nil && !match_value(cl.pats[i], args[i]) do return false
	}
	return true
}

// Pattern test without binding (binding happens in the clause's prologue).
match_value :: proc(p: ^syntax.Pattern, v: Val) -> bool {
	v := v
	if v.tag == .Box do v = as_box(v).v
	switch pv in p.v {
	case syntax.Wild_P, syntax.Bind_P, syntax.Unit_P:
		return true
	case syntax.Int_P:
		return v.tag == .Int && v.i == pv.value
	case syntax.Str_P:
		return v.tag == .Str && as_str(v) == pv.value
	case syntax.Bool_P:
		return v.tag == .Bool && v.b == pv.value
	case syntax.Ctor_P:
		if v.tag != .Ctor do return false
		c := as_ctor(v)
		if c.ctor.name != pv.name do return false
		for a, i in pv.args do if i < len(c.args) && !match_value(a, c.args[i]) do return false
		return true
	case syntax.Record_P:
		if v.tag != .Rec do return false
		for fp in pv.fields {
			fv, ok := rec_get(as_rec(v), fp.name)
			if !ok || !match_value(fp.pat, fv) do return false
		}
		return true
	case syntax.Or_P:
		for a in pv.alts do if match_value(a, v) do return true
		return false
	case syntax.List_P:
		if v.tag != .List do return false
		items := as_list(v).items
		if pv.rest == nil && len(items) != len(pv.elems) do return false
		if len(items) < len(pv.elems) do return false
		for x, i in pv.elems do if !match_value(x, items[i]) do return false
		return true
	}
	return false
}

// Performs `effect.op(args)`; the result goes to register `dest` of the top frame.
@(private)
perform :: proc(vm: ^VM, caps: ^Caps, effect, op: string, args: []Val, dest: int) -> bool {
	inst := lookup_cap(caps, effect)
	if inst == nil {
		if effect == "Fail" && len(args) == 1 {
			// an error that reached the top of `main` (spec §20.1): the root handler reports
			// it; cleanups run as the program unwinds. A command-line error prints its usage.
			if args[0].tag == .Ctor {
				c := as_ctor(args[0])
				switch c.ctor.name {
				case "ArgsError.HelpRequested":
					usage := as_str(c.args[0])
					if vm.stream_out do os.write_string(os.stdout, usage)
					else do strings.write_string(&vm.out, usage)
					fail(vm, EXIT, "0")
					return false
				case "ArgsError.BadArgs":
					native.stderr_write(fmt.tprintf("error: %s\n\n%s", as_str(c.args[0]), as_str(c.args[1])), false)
					fail(vm, EXIT, "2")
					return false
				}
			}
			fail(vm, UNCAUGHT, "%s", show(args[0]))
			return false
		}
		fail(vm, "Z0907", "`%s.%s` performed with no handler in scope", effect, op)
		return false
	}
	if inst.native && (effect == "Async" || effect == "Spawn") do return native_async(vm, op, args, dest, caps)
	if inst.host != nil {
		v: Val
		if vm.replaying {
			ok: bool
			v, ok = replay_next(vm, effect, op, args)
			if !ok do return false
		} else {
			r := call_host_op(vm, inst, op, args)
			if r.tag == .Wait && vm.run_depth <= 1 {
				// not ready (register 157): this fiber waits on the descriptor, the others run,
				// and the operation is called again with the same arguments when it is ready
				return host_wait(vm, inst, effect, op, args, r)
			}
			v = r.tag == .Wait ? UNIT : from_host_vm(vm, r)
			trace_effect(vm, effect, op, args, &v)
		}
		f := &vm.frames[len(vm.frames) - 1]
		vm.regs[f.base + dest] = v
		return true
	}
	if inst.native {
		if effect == "Fs" || effect == "Process" do fs_barrier(vm)
		if effect == "Fs" && fs_offloadable(op) && fs_should_offload(vm) do return fs_offload(vm, op, args)
		v, ok := native_op(vm, effect, op, args)
		if !ok do return false
		f := &vm.frames[len(vm.frames) - 1]
		vm.regs[f.base + dest] = v
		return true
	}
	cl: ^Inst_Clause
	for &cand in inst.clauses {
		if cand.op == op && clause_matches(cand.src, args) {
			cl = &cand
			break
		}
	}
	if cl == nil do return perform(vm, inst.clause_caps, effect, op, args, dest) // forward (§4.3)
	switch cl.kind {
	case .Tail:
		if !push_frame(vm, cl.clo.proto, cl.clo, args, dest, inst.clause_caps) do return false
		vm.frames[len(vm.frames) - 1].handled_by = inst
		return true
	case .Value:
		if !push_frame(vm, cl.clo.proto, cl.clo, args, dest, closure_caps(cl.clo, inst.clause_caps)) do return false
		vm.frames[len(vm.frames) - 1].handled_by = inst
		return true
	case .Abort, .Control:
		pi := -1
		search: for i := len(vm.frames) - 1; i >= 0; i -= 1 {
			for x in vm.frames[i].prompt {
				if x == inst {
					pi = i
					break search
				}
			}
		}
		if pi < 0 {
			fail(vm, "Z0907", "`%s.%s` was performed after its handler finished (a control effect escaped its `handle`)", effect, op)
			return false
		}
		scopes_unwound(vm, pi)
		// frames above the prompt are left for good by an abort (a control clause keeps them
		// in its continuation, so they are not left yet)
		// (the prompt frame itself is discarded too, and may be running `ensure` by tail calls)
		if cl.kind == .Abort do run_cleanups_above(vm, pi)
		if vm.defect != nil do return false
		prompt_dest := vm.frames[pi].dest
		prompt_stop := vm.frames[pi].stop
		full := args
		if cl.kind == .Control {
			k := capture(vm, pi)
			full = make([]Val, len(args) + 1, context.temp_allocator)
			copy(full, args)
			full[len(args)] = vptr(.Cont, k)
		}
		resize(&vm.frames, pi)
		if !push_frame(vm, cl.clo.proto, cl.clo, full, prompt_dest, inst.clause_caps) do return false
		vm.frames[len(vm.frames) - 1].stop = prompt_stop
		vm.frames[len(vm.frames) - 1].handled_by = inst
		return true
	}
	return true
}

// Freezes frames[pi..] and their registers.
@(private)
capture :: proc(vm: ^VM, pi: int) -> ^Cont_O {
	seg := vm.frames[pi].base
	end := top_of(vm)
	k := gc_new(Cont_O, .Cont)
	k.regs = gc_vals(end - seg)
	copy(k.regs, vm.regs[seg:end])
	k.frames = gc_frames(len(vm.frames) - pi)
	copy(k.frames, vm.frames[pi:])
	for &fr in k.frames do fr.base -= seg
	k.serial = vm.frames[pi].serial
	return k
}

// Thaws a fresh copy of `k` on top of the stack and delivers `v` to its perform site.
@(private)
resume :: proc(vm: ^VM, k: ^Cont_O, v: Val, dest: int) -> bool {
	nb := top_of(vm)
	if nb + len(k.regs) + 1 >= len(vm.regs) {
		fail(vm, "Z0912", "stack overflow while resuming a continuation")
		return false
	}
	start_serial := vm.serial
	k.resumed = true
	note_top(vm, nb + len(k.regs))
	memo := make(map[rawptr]rawptr, 8, context.temp_allocator)
	for x, i in k.regs do vm.regs[nb + i] = thaw_val(vm, x, k.serial, &memo)
	for fr, i in k.frames {
		nf := fr
		nf.base += nb
		if nf.clo != nil do nf.clo = thaw_clo(vm, nf.clo, k.serial, &memo)
		if i == 0 {
			nf.dest = dest
			nf.stop = false
			nf.serial = start_serial // boxes copied below belong to this resumed computation
		}
		append(&vm.frames, nf)
	}
	top := &vm.frames[len(vm.frames) - 1]
	if !k.preempted do vm.regs[top.base + top.wait] = v
	return true
}

// Boxes created inside the continuation are copied per resumption (spec §9.4 isolation);
// blocks referring to them are re-pointed. Older boxes are shared.
@(private)
thaw_val :: proc(vm: ^VM, x: Val, serial: u64, memo: ^map[rawptr]rawptr) -> Val {
	#partial switch x.tag {
	case .Box:
		b := as_box(x)
		if b.serial <= serial do return x
		if n, ok := memo[b]; ok do return vptr(.Box, n)
		nb := gc_new(Box_O, .Box)
		vm.serial += 1
		nb^ = Box_O{v = b.v, serial = vm.serial}
		memo[b] = nb
		return vptr(.Box, nb)
	case .Clo:
		return vptr(.Clo, thaw_clo(vm, as_clo(x), serial, memo))
	}
	return x
}

@(private)
thaw_clo :: proc(vm: ^VM, c: ^Clo_O, serial: u64, memo: ^map[rawptr]rawptr) -> ^Clo_O {
	if n, ok := memo[c]; ok do return (^Clo_O)(n)
	young := false
	for x in c.captures do if x.tag == .Box && as_box(x).serial > serial do young = true
	if !young do return c
	n := gc_new(Clo_O, .Clo)
	n^ = c^
	memo[c] = n
	n.captures = gc_vals(len(c.captures))
	for x, i in c.captures do n.captures[i] = thaw_val(vm, x, serial, memo)
	return n
}

// ---------------------------------------------------------------- builtins

// A builtin's argument count, by name (the verifier's view of an image's table).
builtin_arity :: proc(name: string) -> int {
	b, ok := builtin_of(name)
	return ok ? builtin_arity_of(b) : 0
}

builtin_arity_of :: proc(b: Builtin) -> int {
	#partial switch b {
	case .compare:
		return 2
	case .list_empty_cap, .show, .panic, .assert, .list_len, .str_len, .str_chars, .str_trim, .to_float, .to_int, .sqrt, .floor, .str_to_upper, .str_to_lower, .ref_new, .ref_get, .cleanup_push, .str_codes, .str_from_codes, .resource_close:
		return 1
	case .list_get, .list_push, .str_split, .str_join, .str_contains, .ref_set, .ref_swap, .str_index_of, .str_starts_with, .str_ends_with, .parallel_map, .format_value, .float_op, .int_op, .int_to_string, .int_parse:
		return 2
	case .float_op2, .int_op2:
		return 3
	case .json_parse, .json_encode, .json_quote, .json_num, .pretty_value, .regex_validate:
		return 1
	case .regex_split, .json_decode_as, .regex_matches, .tz_offset:
		return 2
	case .args_parse:
		return 4
	case .regex_find_all:
		return 3
	case .regex_replace:
		return 4
	case .url_encode, .url_parse, .csv_parse:
		return 1
	case .digest, .ct_equal, .url_decode:
		return 2
	case .hmac_digest:
		return 3
	case .bytes_len, .bytes_to_list, .utf8_valid, .bytes_hex, .bytes_unhex, .bytes_of_list, .hpack_huff_decode, .hpack_huff_encode, .cont_finalize, .cont_escaped:
		return 1
	case .bytes_get, .base64_enc, .base64_dec, .f64_to_bytes:
		return 2
	case .repl_cell:
		return 1
	case .bytes_slice, .bytes_index, .int_to_bytes, .bytes_read_f64:
		return 3
	case .bytes_read_int:
		return 5
	case .map_get:
		return 2
	case .map_set:
		return 3
	case .list_set, .list_slice, .str_slice, .str_replace, .list_sort_by_keys:
		return 3
	case .list_sort, .str_words:
		return 1
	case .str_to_int, .str_to_float:
		return 1
	}
	return 0
}

@(private)
clamp_range :: proc(lo, hi: i64, n: int) -> (int, int) {
	l := clamp(lo, 0, i64(n))
	h := clamp(hi, l, i64(n))
	return int(l), int(h)
}

// Appends with value semantics. A list is an immutable view over a shared backing block;
// when the view ends exactly at the block's append frontier, the element is written in
// place and a longer view is returned (amortized O(1)). Older views never look past their
// own length, so nobody can observe the write. Any other push copies.
list_push :: proc(l: ^List_O, x: Val) -> Val {
	n := len(l.items)
	if l.block != nil && raw_data(l.items) != nil { // an empty list may have room too (list_empty_cap)
		h := header_of(l.block)
		start := (uintptr(raw_data(l.items)) - uintptr(l.block)) / size_of(Val)
		if !h.perm && int(start) + n == int(h.used) && int(h.used) < h.count {
			data := ([^]Val)(l.block)
			data[h.used] = x
			h.used += 1
			nl := gc_new(List_O, .List)
			nl.items = data[start:int(start) + n + 1]
			nl.block = l.block
			return vptr(.List, nl)
		}
	}
	cap := max(2 * n + 2, 4)
	block := gc_vals_cap(n + 1, cap)
	data := ([^]Val)(block)
	copy(data[:n], l.items)
	data[n] = x
	nl := gc_new(List_O, .List)
	nl.items = data[:n + 1]
	nl.block = block
	return vptr(.List, nl)
}

// `items` must be a full collected Vals block (or nil).
@(private)
// A stable merge sort of `0..<n` by `keys` (descending when `desc`, equal keys in order).
sort_indices :: proc(n: int, keys: []Val, desc: bool) -> []int {
	// heap memory, not the temporary arena: a hand-written `compare` runs VM code, which may
	// reset that arena while the sort is under way. The caller frees the result.
	idx := make([]int, n, runtime.heap_allocator())
	tmp := make([]int, n, runtime.heap_allocator())
	defer delete(tmp, runtime.heap_allocator())
	for i in 0 ..< n do idx[i] = i
	for width := 1; width < n; width *= 2 {
		for lo := 0; lo < n; lo += 2 * width {
			mid := min(lo + width, n)
			hi := min(lo + 2 * width, n)
			i, j, k := lo, mid, lo
			for i < mid && j < hi {
				c := compare(keys[idx[j]], keys[idx[i]])
				if desc do c = -c
				// the right element goes first only when strictly smaller: stability
				if c < 0 {
					tmp[k] = idx[j]
					j += 1
				} else {
					tmp[k] = idx[i]
					i += 1
				}
				k += 1
			}
			for i < mid {tmp[k] = idx[i]; i += 1; k += 1}
			for j < hi {tmp[k] = idx[j]; j += 1; k += 1}
		}
		idx, tmp = tmp, idx
	}
	return idx
}

// ASCII whitespace: what `words` splits on.
is_space_byte :: proc(b: u8) -> bool {
	return b == ' ' || b == '\t' || b == '\n' || b == '\r' || b == '\v' || b == '\f'
}

new_list :: proc(items: []Val) -> Val {
	l := gc_new(List_O, .List)
	l.items = items
	l.block = raw_data(items)
	return vptr(.List, l)
}

call_builtin :: proc(vm: ^VM, id: int, args: []Val) -> (Val, bool) {
	// on the builtin's code, a jump table: a switch on its name compared strings one by one
	#partial switch vm.p.builtin_code[id] {
	case .show:
		return vstr(show(args[0])), true
	case .compare:
		return vint(i64(compare(args[0], args[1]))), true
	case .panic:
		fail(vm, "Z0904", "panic: %s", as_str(args[0]))
		return UNIT, false
	case .assert:
		if !args[0].b {
			fail(vm, "Z0905", "assertion failed")
			return UNIT, false
		}
		return UNIT, true
	case .list_len:
		return vint(i64(len(as_list(args[0]).items))), true
	case .list_get:
		l := as_list(args[0])
		i := args[1].i
		if i < 0 || i >= i64(len(l.items)) {
			fail(vm, "Z0903", "index %d out of bounds for a list of length %d", i, len(l.items))
			return UNIT, false
		}
		return l.items[i], true
	case .list_set:
		l := as_list(args[0])
		i := args[1].i
		if i < 0 || i >= i64(len(l.items)) {
			fail(vm, "Z0903", "index %d out of bounds for a list of length %d", i, len(l.items))
			return UNIT, false
		}
		items := gc_vals(len(l.items))
		copy(items, l.items)
		items[i] = args[2]
		return new_list(items), true
	case .list_push:
		return list_push(as_list(args[0]), args[1]), true
	case .list_slice:
		l := as_list(args[0])
		lo, hi := clamp_range(args[1].i, args[2].i, len(l.items))
		items := gc_vals(hi - lo)
		copy(items, l.items[lo:hi])
		return new_list(items), true
	case .list_sort, .list_sort_by_keys:
		// a stable merge sort of an index array (native memory: a hand-written `compare` may
		// run code and collect garbage meanwhile; the lists themselves are arguments, rooted)
		l := as_list(args[0])
		keys := l.items
		desc := false
		if vm.p.builtins[id] == "list_sort_by_keys" {
			keys = as_list(args[1]).items
			desc = args[2].b
		}
		idx := sort_indices(len(keys), keys, desc)
		defer delete(idx, runtime.heap_allocator())
		items := gc_vals(len(idx))
		for k, i in idx do items[i] = l.items[k]
		return new_list(items), true
	case .str_len:
		return vint(i64(utf8.rune_count_in_string(as_str(args[0])))), true
	case .str_slice:
		runes := utf8.string_to_runes(as_str(args[0]), context.temp_allocator)
		lo, hi := clamp_range(args[1].i, args[2].i, len(runes))
		return vstr(utf8.runes_to_string(runes[lo:hi], context.temp_allocator)), true
	case .str_words:
		// the runs between whitespace, none empty (Python's `split()`)
		s := as_str(args[0])
		parts := make([dynamic]string, context.temp_allocator)
		i := 0
		for i < len(s) {
			for i < len(s) && is_space_byte(s[i]) do i += 1
			j := i
			for j < len(s) && !is_space_byte(s[j]) do j += 1
			if j > i do append(&parts, s[i:j])
			i = j
		}
		items := gc_vals(len(parts))
		for x, k in parts do items[k] = vstr(x)
		return new_list(items), true
	case .str_split:
		sep := as_str(args[1])
		parts := strings.split(as_str(args[0]), sep, context.temp_allocator)
		items := gc_vals(len(parts))
		for x, i in parts do items[i] = vstr(x)
		return new_list(items), true
	case .str_join:
		l := as_list(args[0])
		strs := make([]string, len(l.items), context.temp_allocator)
		for x, i in l.items do strs[i] = x.tag == .Str ? as_str(x) : strings.clone(show(x), context.temp_allocator)
		return vstr(strings.join(strs, as_str(args[1]), context.temp_allocator)), true
	case .str_contains:
		return vbool(strings.contains(as_str(args[0]), as_str(args[1]))), true
	case .str_chars:
		n := utf8.rune_count_in_string(as_str(args[0]))
		items := gc_vals(n)
		i := 0
		for r in as_str(args[0]) {
			buf, w := utf8.encode_rune(r)
			items[i] = vstr(string(buf[:w]))
			i += 1
		}
		return new_list(items), true
	case .str_trim:
		return vstr(strings.trim_space(as_str(args[0]))), true
	case .str_to_upper:
		return vstr(strings.to_upper(as_str(args[0]), context.temp_allocator)), true
	case .str_to_lower:
		return vstr(strings.to_lower(as_str(args[0]), context.temp_allocator)), true
	case .to_float:
		return vfloat(f64(args[0].i)), true
	case .to_int:
		x := args[0].f
		if math.is_nan(x) || x >= 9.2233720368547758e18 || x < -9.2233720368547758e18 {
			fail(vm, "Z0901", "`to_int` of %v does not fit in an Int", x)
			return UNIT, false
		}
		return vint(i64(x)), true
	case .sqrt:
		return vfloat(math.sqrt(args[0].f)), true
	case .floor:
		return vfloat(math.floor(args[0].f)), true
	case .str_codes:
		s := as_str(args[0])
		items := gc_vals(utf8.rune_count_in_string(s))
		i := 0
		for r in s {
			items[i] = vint(i64(r))
			i += 1
		}
		return new_list(items), true
	case .str_from_codes:
		b := strings.builder_make(context.temp_allocator)
		for x in as_list(args[0]).items {
			if x.i < 0 || x.i > 0x10FFFF || (x.i >= 0xD800 && x.i <= 0xDFFF) {
				fail(vm, "Z0904", "%d is not a Unicode code point", x.i)
				return UNIT, false
			}
			strings.write_rune(&b, rune(x.i))
		}
		return vstr(strings.to_string(b)), true
	case .str_index_of:
		i := strings.index(as_str(args[0]), as_str(args[1]))
		if i < 0 do return vint(-1), true
		return vint(i64(utf8.rune_count_in_string(as_str(args[0])[:i]))), true
	case .str_replace:
		r, _ := strings.replace_all(as_str(args[0]), as_str(args[1]), as_str(args[2]), context.temp_allocator)
		return vstr(r), true
	case .str_starts_with:
		return vbool(strings.has_prefix(as_str(args[0]), as_str(args[1]))), true
	case .str_ends_with:
		return vbool(strings.has_suffix(as_str(args[0]), as_str(args[1]))), true
	case .str_to_int:
		x, ok := strconv.parse_i64(strings.trim_space(as_str(args[0])))
		if !ok do return ctor_val(vm, "Option.None"), true
		return ctor_val(vm, "Option.Some", vint(x)), true
	case .str_to_float:
		x, ok := strconv.parse_f64(strings.trim_space(as_str(args[0])))
		if !ok do return ctor_val(vm, "Option.None"), true
		return ctor_val(vm, "Option.Some", vfloat(x)), true
	case .ref_new:
		r := gc_new(Ref_O, .Ref)
		r.v = args[0]
		return vptr(.Ref, r), true
	case .ref_get:
		return as_ref(args[0]).v, true
	case .ref_set:
		as_ref(args[0]).v = args[1]
		return UNIT, true
	case .map_get:
		v, ok := native_map_get(vm, args[0], args[1])
		if !ok do fail(vm, "Z0906", "internal: `Map` is not the prelude's")
		return v, ok
	case .list_empty_cap:
		// room for the pushes that follow (`List.map` knows how many): the frontier append
		// fills it in place instead of regrowing the block
		n := int(clamp(args[0].i, 0, 1 << 24))
		if n == 0 do return vptr(.List, gc_new(List_O, .List)), true
		block := gc_vals_cap(0, n)
		nl := gc_new(List_O, .List)
		nl.items = ([^]Val)(block)[:0]
		nl.block = block
		return vptr(.List, nl), true
	case .path_windows:
		// the system the program runs on, not the one that builds it: a value that asks
		// stays lazy in an image (preeval.odin keeps a value lazy when it defects)
		if vm.build_time {
			fail(vm, "Z0906", "the path style is the running system's")
			return UNIT, false
		}
		return vbool(native.path_windows()), true
	case .map_set:
		v, ok := native_map_set(vm, args[0], args[1], args[2])
		if !ok do fail(vm, "Z0906", "internal: `Map` is not the prelude's")
		return v, ok
	case .ref_swap:
		r := as_ref(args[0])
		old := r.v
		r.v = args[1]
		return old, true
	case .parallel_map:
		return parallel_map(vm, args[0], args[1])
	case .resource_close:
		close_resources(args[0])
		return UNIT, true
	case .bytes_len:
		return vint(i64(len(as_str(args[0])))), true
	case .bytes_get:
		n, ok := native.bytes_get(as_str(args[0]), args[1].i)
		if !ok {fail(vm, "Z0903", "byte index %d out of bounds (length %d)", args[1].i, len(as_str(args[0]))); return UNIT, false}
		return vint(n), true
	case .bytes_index:
		return vint(native.bytes_index(as_str(args[0]), as_str(args[1]), args[2].i)), true
	case .repl_cell:
		i := int(args[0].i)
		if i < 0 || i >= len(vm.repl_cells) {fail(vm, "Z0903", "no REPL value %d", i); return UNIT, false}
		return vm.repl_cells[i], true
	case .bytes_slice:
		r, ok := native.bytes_slice(as_str(args[0]), args[1].i, args[2].i)
		if !ok {fail(vm, "Z0903", "byte slice %d..%d out of bounds (length %d)", args[1].i, args[2].i, len(as_str(args[0]))); return UNIT, false}
		return vstr(r), true
	case .bytes_of_list:
		l := as_list(args[0])
		xs := make([]i64, len(l.items), context.temp_allocator)
		for x, i in l.items do xs[i] = x.i
		r, ok := native.bytes_of_list(xs, context.temp_allocator)
		if !ok {fail(vm, "Z0926", "a byte must be 0 to 255"); return UNIT, false}
		return vstr(r), true
	case .bytes_to_list:
		str := as_str(args[0])
		items := gc_vals(len(str))
		for i in 0 ..< len(str) do items[i] = vint(i64(str[i]))
		return new_list(items), true
	case .utf8_valid:
		return vbool(native.utf8_valid(as_str(args[0]))), true
	case .bytes_hex:
		return vstr(native.bytes_hex(as_str(args[0]), context.temp_allocator)), true
	case .cont_finalize:
		// a dropped continuation (never resumed by the time its clause ended): its cleanups
		// run now, innermost first, as they would have had its code been unwound
		if args[0].tag == .Cont {
			k := (^Cont_O)(args[0].p)
			if !k.resumed {
				k.resumed = true
				for i := len(k.frames) - 1; i >= 0; i -= 1 {
					if cl := k.frames[i].cleanup; cl != nil {
						k.frames[i].cleanup = nil
						run_cleanup(vm, cl)
						if vm.defect != nil do return UNIT, false
					}
				}
			}
		}
		return UNIT, true
	case .cont_escaped:
		// the clause ended without resuming a continuation that may outlive it: remember it
		// (weakly), so its cleanups run at the end of the program unless it is resumed first
		if args[0].tag == .Cont {
			k := (^Cont_O)(args[0].p)
			if !k.resumed && cont_has_cleanups(k) do append(&vm.escaped, Escaped{k = k})
		}
		return UNIT, true
	case .hpack_huff_decode:
		r, ok := native.hpack_huffman_decode(as_str(args[0]), context.temp_allocator)
		if !ok do return ctor_val(vm, "Option.None"), true
		return ctor_val(vm, "Option.Some", vstr(r)), true
	case .hpack_huff_encode:
		return vstr(native.hpack_huffman_encode(as_str(args[0]), context.temp_allocator)), true
	case .bytes_unhex:
		r, ok := native.bytes_unhex(as_str(args[0]), context.temp_allocator)
		if !ok do return ctor_val(vm, "Option.None"), true
		return ctor_val(vm, "Option.Some", vstr(r)), true
	case .base64_enc:
		return vstr(native.base64_encode(as_str(args[0]), args[1].b, context.temp_allocator)), true
	case .base64_dec:
		r, ok := native.base64_decode(as_str(args[0]), args[1].b, context.temp_allocator)
		if !ok do return ctor_val(vm, "Option.None"), true
		return ctor_val(vm, "Option.Some", vstr(r)), true
	case .bytes_read_int:
		n, ok := native.bytes_read_int(as_str(args[0]), args[1].i, args[2].i, args[3].b, args[4].b)
		if !ok {fail(vm, "Z0903", "reading %d bytes at %d is out of bounds (length %d)", args[2].i, args[1].i, len(as_str(args[0]))); return UNIT, false}
		return vint(n), true
	case .int_to_bytes:
		r, _ := native.int_to_bytes(args[0].i, args[1].i, args[2].b, context.temp_allocator)
		return vstr(r), true
	case .bytes_read_f64:
		x, ok := native.bytes_read_f64(as_str(args[0]), args[1].i, args[2].b)
		if !ok {fail(vm, "Z0903", "reading 8 bytes at %d is out of bounds (length %d)", args[1].i, len(as_str(args[0]))); return UNIT, false}
		return vfloat(x), true
	case .f64_to_bytes:
		return vstr(native.f64_to_bytes(args[0].f, args[1].b, context.temp_allocator)), true
	case .digest:
		return vstr(native.digest(as_str(args[0]), args[1].i, context.temp_allocator)), true
	case .hmac_digest:
		return vstr(native.hmac_digest(as_str(args[0]), as_str(args[1]), args[2].i, context.temp_allocator)), true
	case .ct_equal:
		return vbool(native.equal_constant_time(as_str(args[0]), as_str(args[1]))), true
	case .url_encode:
		return vstr(native.url_encode(as_str(args[0]), context.temp_allocator)), true
	case .url_decode:
		r, ok := native.url_decode(as_str(args[0]), args[1].b, context.temp_allocator)
		if !ok do return ctor_val(vm, "Option.None"), true
		return ctor_val(vm, "Option.Some", vstr(r)), true
	case .url_parse:
		u, ok := native.url_parse(as_str(args[0]))
		if !ok do return ctor_val(vm, "Option.None"), true
		return ctor_val(vm, "Option.Some", ctor_val(vm, "UrlData.UrlData", vstr(u.scheme), vstr(u.user), vstr(u.host), vint(u.port), vstr(u.path), vstr(u.query), vstr(u.fragment))), true
	case .csv_parse:
		rows, ok, at := native.csv_parse(as_str(args[0]), context.temp_allocator)
		if !ok do return ctor_val(vm, "Result.Err", ctor_val(vm, "CsvError.UnterminatedQuote", vint(i64(at)))), true
		out := gc_vals(len(rows))
		for r, i in rows {
			fs := gc_vals(len(r))
			for f, j in r do fs[j] = vstr(f)
			out[i] = new_list(fs)
		}
		return ctor_val(vm, "Result.Ok", new_list(out)), true
	case .json_decode_as:
		node, msg, at := native.json_parse(as_str(args[0]), context.temp_allocator)
		if msg != "" do return ctor_val(vm, "Result.Err", ctor_val(vm, "JsonError.JsonSyntax", vstr(msg), vint(i64(at)))), true
		set := native.schema_get(as_str(args[1]))
		path: native.Path
		v, err := decode_as(vm, node, set.root, set, &path)
		if err != "" do return ctor_val(vm, "Result.Err", ctor_val(vm, "JsonError.JsonShape", vstr(err))), true
		return ctor_val(vm, "Result.Ok", v), true
	case .args_parse:
		l := as_list(args[0])
		argv := make([]string, len(l.items), context.temp_allocator)
		for x, i in l.items do argv[i] = as_str(x)
		set := native.schema_get(as_str(args[1]))
		usage := native.usage_with_name(as_str(args[2]))
		node, outcome, msg := native.args_to_json(argv, set, as_str(args[3]), context.temp_allocator)
		switch outcome {
		case .Help: return ctor_val(vm, "Result.Err", ctor_val(vm, "ArgsError.HelpRequested", vstr(usage))), true
		case .Bad:  return ctor_val(vm, "Result.Err", ctor_val(vm, "ArgsError.BadArgs", vstr(msg), vstr(usage))), true
		case .Ok:
		}
		path: native.Path
		v, err := decode_as(vm, node, set.root, set, &path)
		if err != "" do return ctor_val(vm, "Result.Err", ctor_val(vm, "ArgsError.BadArgs", vstr(err), vstr(usage))), true
		return ctor_val(vm, "Result.Ok", v), true
	case .regex_validate:
		_, msg, at := native.regex_get(as_str(args[0]))
		if msg != "" do return ctor_val(vm, "Result.Err", ctor_val(vm, "RegexError.InvalidPattern", vstr(msg), vint(i64(at)))), true
		return ctor_val(vm, "Result.Ok", UNIT), true
	case .tz_offset:
		off, abbr, dst := native.tz_offset(as_str(args[0]), args[1].i)
		return ctor_val(vm, "ZoneOffset.ZoneOffset", vint(off), vstr(abbr), vbool(dst)), true
	case .regex_matches:
		prog, msg, _ := native.regex_get(as_str(args[0]))
		if msg != "" {fail(vm, "Z0928", "invalid regular expression: %s", msg); return UNIT, false}
		return vbool(native.regex_matches(prog, as_str(args[1]))), true
	case .regex_find_all:
		prog, msg, _ := native.regex_get(as_str(args[0]))
		if msg != "" {fail(vm, "Z0928", "invalid regular expression: %s", msg); return UNIT, false}
		text := utf8.string_to_runes(as_str(args[1]), context.temp_allocator)
		ms := native.regex_all(prog, text, int(args[2].i), context.temp_allocator)
		out := gc_vals(len(ms))
		// the group names are the same for every match: one list
		names := gc_vals(prog.ngroups)
		for g in 0 ..< prog.ngroups do names[g] = vstr(prog.names[g])
		names_list := new_list(names)
		for caps, i in ms {
			groups := gc_vals(prog.ngroups)
			for g in 0 ..< prog.ngroups {
				if caps[2 * g] < 0 do groups[g] = ctor_val(vm, "Option.None")
				else do groups[g] = ctor_val(vm, "Option.Some", vstr(native.runes_text(text, caps[2 * g], caps[2 * g + 1], context.temp_allocator)))
			}
			out[i] = ctor_val(vm, "MatchData.MatchData", vstr(native.runes_text(text, caps[0], caps[1], context.temp_allocator)), vint(i64(caps[0])), vint(i64(caps[1])), new_list(groups), names_list)
		}
		return new_list(out), true
	case .regex_replace:
		prog, msg, _ := native.regex_get(as_str(args[0]))
		if msg != "" {fail(vm, "Z0928", "invalid regular expression: %s", msg); return UNIT, false}
		return vstr(native.regex_replace(prog, as_str(args[1]), as_str(args[2]), args[3].b, context.temp_allocator)), true
	case .regex_split:
		prog, msg, _ := native.regex_get(as_str(args[0]))
		if msg != "" {fail(vm, "Z0928", "invalid regular expression: %s", msg); return UNIT, false}
		parts := native.regex_split(prog, as_str(args[1]), context.temp_allocator)
		items := gc_vals(len(parts))
		for p, i in parts do items[i] = vstr(p)
		return new_list(items), true
	case .pretty_value:
		b := strings.builder_make(context.temp_allocator)
		write_pretty(&b, args[0], 0)
		return vstr(strings.to_string(b)), true
	case .json_parse:
		node, msg, at := native.json_parse(as_str(args[0]), context.temp_allocator)
		if msg != "" do return ctor_val(vm, "Result.Err", ctor_val(vm, "JsonError.JsonSyntax", vstr(msg), vint(i64(at)))), true
		return ctor_val(vm, "Result.Ok", json_val(vm, node)), true
	case .json_encode:
		b := strings.builder_make(context.temp_allocator)
		if !write_json(vm, &b, args[0]) {fail(vm, "Z0927", "a function can't be encoded as JSON"); return UNIT, false}
		return vstr(strings.to_string(b)), true
	case .json_quote:
		b := strings.builder_make(context.temp_allocator)
		native.json_quote(&b, as_str(args[0]))
		return vstr(strings.to_string(b)), true
	case .json_num:
		b := strings.builder_make(context.temp_allocator)
		native.json_number(&b, args[0].f)
		return vstr(strings.to_string(b)), true
	case .float_op:      return vfloat(native.float_op(args[0].f, args[1].i)), true
	case .float_op2:     return vfloat(native.float_op2(args[0].f, args[1].f, args[2].i)), true
	case .int_op:        return vint(native.int_op(args[0].i, args[1].i)), true
	case .int_op2:       return vint(native.int_op2(args[0].i, args[1].i, args[2].i)), true
	case .int_to_string: return vstr(native.int_to_string(args[0].i, args[1].i, context.temp_allocator)), true
	case .int_parse:
		n, ok := native.int_parse(as_str(args[0]), args[1].i)
		if !ok do return ctor_val(vm, "Option.None"), true
		return ctor_val(vm, "Option.Some", vint(n)), true
	case .format_value:
		sp, perr := native.parse_spec(as_str(args[1]))
		v := args[0]
		class := v.tag == .Int ? native.Value_Class.Int : v.tag == .Float ? .Float : v.tag == .Str ? .String : .Other
		if perr == "" do perr = native.check_spec(sp, class)
		if perr != "" {
			fail(vm, "Z0924", "invalid format specification `%s`: %s", as_str(args[1]), perr)
			return UNIT, false
		}
		#partial switch v.tag {
		case .Int:
			if sp.kind != '?' do return vstr(native.format_int(v.i, sp, context.temp_allocator)), true
		case .Float:
			if sp.kind != '?' do return vstr(native.format_float(v.f, sp, show(v), context.temp_allocator)), true
		case .Str:
			if sp.kind != '?' do return vstr(native.format_string(as_str(v), sp, context.temp_allocator)), true
		}
		b := strings.builder_make(context.temp_allocator)
		write_val(&b, v, false) // the debug form: strings quoted
		return vstr(native.format_string(strings.to_string(b), sp, context.temp_allocator)), true
	case .cleanup_push:
		// the calling frame (`ensure`'s) runs this when it is left, however that happens
		vm.frames[len(vm.frames) - 1].cleanup = as_clo(args[0])
		return UNIT, true
	}
	fail(vm, "Z0911", "internal: unknown builtin `%s`", vm.p.builtins[id])
	return UNIT, false
}

// One JSON line per host-boundary effect: replayable, diffable, readable by agents (§13.6).
trace_effect :: proc(vm: ^VM, effect, op: string, args: []Val, result: ^Val = nil, extra := "") {
	if vm.trace == nil do return
	// inputs from outside are logged with their result, after it is known (record/replay)
	if result == nil && recorded(vm, effect) do return
	// showing the arguments may run a program's `show` (and so collect): keep the result alive
	pinned := len(vm.pinned)
	if result != nil do append(&vm.pinned, result^)
	defer resize(&vm.pinned, pinned)
	b := strings.builder_make(context.temp_allocator)
	fiber := vm.sched.current != nil ? vm.sched.current.id : 0
	fmt.sbprintf(&b, `{{"t":%d,"fiber":%d,"effect":%q,"op":%q,"args":[`, vm.sched.clock, fiber, effect, op)
	for a, i in args {
		if i > 0 do strings.write_byte(&b, ',')
		fmt.sbprintf(&b, "%q", show(a))
	}
	strings.write_byte(&b, ']')
	if result != nil {
		strings.write_string(&b, `,"result":`)
		encode_val(&b, result^)
	}
	strings.write_string(&b, extra) // scheduling facts (`,"pending":true` …), see sched.odin
	strings.write_string(&b, "}\n")
	os.write_string(vm.trace, strings.to_string(b))
}

native_op :: proc(vm: ^VM, effect, op: string, args: []Val) -> (Val, bool) {
	trace_effect(vm, effect, op, args)
	if effect == "Stderr" || effect == "Debug" {
		native.stderr_write(as_str(args[0]), op == "print" || op == "log")
		return UNIT, true
	}
	if effect == "Signal" && op == "listen" {
		native.listen_signals(int(args[0].i)) // the script handles these from now on
		return UNIT, true
	}
	if effect == "Process" && op == "exit" {
		// `Process.exit(code)`: unwind every fiber, running cleanups, then exit (spec §20.1)
		fail(vm, EXIT, "%d", args[0].i)
		return UNIT, false
	}
	if effect == "Fs" || effect == "Env" || effect == "Stdin" || effect == "Clock" || effect == "Process" || effect == "Net" || effect == "Random" {
		// an input from outside: replayed from a recording, or performed and recorded
		if vm.replaying do return replay_next(vm, effect, op, args)
		v, ok := native_io(vm, effect, op, args)
		if ok do trace_effect(vm, effect, op, args, &v)
		return v, ok
	}
	if effect == "UiCells" || effect == "Eval" do return native_io(vm, effect, op, args)
	if effect == "Console" && (op == "print" || op == "write") {
		nl := op == "print"
		if vm.stream_out {
			os.write_string(os.stdout, as_str(args[0]))
			if nl do os.write_string(os.stdout, "\n")
			return UNIT, true
		}
		strings.write_string(&vm.out, as_str(args[0]))
		if nl do strings.write_byte(&vm.out, '\n')
		return UNIT, true
	}
	fail(vm, "Z0911", "internal: no native implementation of `%s.%s`", effect, op)
	return UNIT, false
}

// The defect code of an error that `main` raised and nothing handled (spec §20.1): the CLI
// prints it as `error: …` and exits with status 1.
UNCAUGHT :: "error"

// The defect code of `Process.exit(code)`: the message is the status; the CLI exits with it
// silently.
EXIT :: "exit"

// ---------------------------------------------------------------- JSON (spec §20.3)

// A parsed JSON tree as `Json` values; an object's `Map` is built balanced from its sorted keys.
json_val :: proc(vm: ^VM, n: native.Json_Node) -> Val {
	switch n.kind {
	case .Null: return ctor_val(vm, "Json.Null")
	case .Bool: return ctor_val(vm, "Json.Bool", vbool(n.b))
	case .Num:  return ctor_val(vm, "Json.Num", vfloat(n.n))
	case .Str:  return ctor_val(vm, "Json.Str", vstr(n.s))
	case .Arr:
		items := gc_vals(len(n.items))
		for x, i in n.items do items[i] = json_val(vm, x)
		return ctor_val(vm, "Json.Arr", new_list(items))
	case .Obj:
		build :: proc(vm: ^VM, n: native.Json_Node, lo, hi: int) -> (Val, i64) {
			if lo >= hi do return ctor_val(vm, "Map.MapEmpty"), 0
			mid := (lo + hi) / 2
			l, hl := build(vm, n, lo, mid)
			r, hr := build(vm, n, mid + 1, hi)
			h := 1 + max(hl, hr)
			return ctor_val(vm, "Map.MapNode", l, vstr(n.keys[mid]), json_val(vm, n.items[mid]), r, vint(h)), h
		}
		m, _ := build(vm, n, 0, len(n.keys))
		return ctor_val(vm, "Json.Obj", m)
	}
	return UNIT
}

// `Json.encode(value)`: any value but a function (false), structurally (spec §20.3).
write_json :: proc(vm: ^VM, b: ^strings.Builder, v: Val) -> bool {
	#partial switch v.tag {
	case .Unit: strings.write_string(b, "null")
	case .Bool: strings.write_string(b, v.b ? "true" : "false")
	case .Int:  fmt.sbprintf(b, "%d", v.i)
	case .Float: native.json_number(b, v.f)
	case .Str:  native.json_quote(b, as_str(v))
	case .List:
		strings.write_byte(b, '[')
		for x, i in as_list(v).items {
			if i > 0 do strings.write_byte(b, ',')
			if !write_json(vm, b, x) do return false
		}
		strings.write_byte(b, ']')
	case .Rec:
		r := as_rec(v)
		if is_tuple(r) {
			strings.write_byte(b, '[')
			for i in 0 ..< len(r.shape.names) {
				if i > 0 do strings.write_byte(b, ',')
				x, _ := rec_get(r, fmt.tprintf("_%d", i))
				if !write_json(vm, b, x) do return false
			}
			strings.write_byte(b, ']')
			return true
		}
		strings.write_byte(b, '{')
		for name, i in r.shape.names {
			if i > 0 do strings.write_byte(b, ',')
			native.json_quote(b, name)
			strings.write_byte(b, ':')
			if !write_json(vm, b, r.vals[i]) do return false
		}
		strings.write_byte(b, '}')
	case .Ctor:
		c := as_ctor(v)
		key := c.ctor.name
		switch key {
		case "Json.Null", "Option.None": strings.write_string(b, "null"); return true
		case "Json.Bool", "Json.Num", "Json.Str", "Json.Arr", "Json.Obj", "Option.Some": return write_json(vm, b, c.args[0])
		case "Bytes.BytesData":
			strings.write_byte(b, '"')
			strings.write_string(b, native.base64_encode(as_str(c.args[0]), false, context.temp_allocator))
			strings.write_byte(b, '"')
			return true
		case "Map.MapEmpty", "Map.MapNode":
			strings.write_byte(b, '{')
			es := map_entries(v)
			for i := 0; i < len(es); i += 2 {
				if i > 0 do strings.write_byte(b, ',')
				if es[i].tag == .Str do native.json_quote(b, as_str(es[i]))
				else do native.json_quote(b, show(es[i]))
				strings.write_byte(b, ':')
				if !write_json(vm, b, es[i + 1]) do return false
			}
			strings.write_byte(b, '}')
			return true
		}
		short := short_ctor_name(key)
		if len(c.args) == 0 {
			native.json_quote(b, short)
			return true
		}
		if len(c.args) == 1 && c.ctor.type_name == short do return write_json(vm, b, c.args[0]) // a distinct type
		strings.write_byte(b, '{')
		native.json_quote(b, short)
		strings.write_string(b, ":[")
		for x, i in c.args {
			if i > 0 do strings.write_byte(b, ',')
			if !write_json(vm, b, x) do return false
		}
		strings.write_string(b, "]}")
	case:
		return false
	}
	return true
}


// ---------------------------------------------------------------- decoding by type (spec §20.3)

// A value of the schema's type from a JSON tree; on failure, a message with the path.
decode_as :: proc(vm: ^VM, n: native.Json_Node, sch: ^native.Schema, set: ^native.Schema_Set, path: ^native.Path) -> (Val, string) {
	// the values being built live in Odin locals until they are returned, and a field default
	// runs Zlang code that reaches safepoints: no collection meanwhile
	heap.inhibit += 1
	defer heap.inhibit -= 1
	expected :: proc(path: ^native.Path, what: string, n: native.Json_Node) -> string {
		return fmt.tprintf("at %s: expected %s, found %s", native.path_string(path, context.temp_allocator), what, native.json_kind_name(n))
	}
	switch sch.kind {
	case .Int:
		if n.kind != .Num || n.n != f64(i64(n.n)) || n.n < -9007199254740992 || n.n > 9007199254740992 do return UNIT, expected(path, "a whole number", n)
		return vint(i64(n.n)), ""
	case .Float:
		if n.kind != .Num do return UNIT, expected(path, "a number", n)
		return vfloat(n.n), ""
	case .String:
		if n.kind != .Str do return UNIT, expected(path, "a string", n)
		return vstr(n.s), ""
	case .Bool:
		if n.kind != .Bool do return UNIT, expected(path, "a boolean", n)
		return vbool(n.b), ""
	case .Unit:
		if n.kind != .Null do return UNIT, expected(path, "null", n)
		return UNIT, ""
	case .Json:
		return json_val(vm, n), ""
	case .Bytes:
		if n.kind != .Str do return UNIT, expected(path, "a Base64 string", n)
		raw, ok := native.base64_decode(n.s, false, context.temp_allocator)
		if !ok do return UNIT, expected(path, "a Base64 string", n)
		return ctor_val(vm, "Bytes.BytesData", vstr(raw)), ""
	case .List:
		if n.kind != .Arr do return UNIT, expected(path, "an array", n)
		items := gc_vals(len(n.items))
		for x, i in n.items {
			append(&path.parts, fmt.tprintf("[%d]", i))
			v, msg := decode_as(vm, x, sch.elem, set, path)
			pop(&path.parts)
			if msg != "" do return UNIT, msg
			items[i] = v
		}
		return new_list(items), ""
	case .Option:
		if n.kind == .Null do return ctor_val(vm, "Option.None"), ""
		v, msg := decode_as(vm, n, sch.elem, set, path)
		if msg != "" do return UNIT, msg
		return ctor_val(vm, "Option.Some", v), ""
	case .Map:
		if n.kind != .Obj do return UNIT, expected(path, "an object", n)
		vals := make([]Val, len(n.keys), context.temp_allocator)
		for k, i in n.keys {
			append(&path.parts, fmt.tprintf(".%s", k))
			v, msg := decode_as(vm, n.items[i], sch.elem, set, path)
			pop(&path.parts)
			if msg != "" do return UNIT, msg
			vals[i] = v
		}
		build :: proc(vm: ^VM, keys: []string, vals: []Val, lo, hi: int) -> (Val, i64) {
			if lo >= hi do return ctor_val(vm, "Map.MapEmpty"), 0
			mid := (lo + hi) / 2
			l, hl := build(vm, keys, vals, lo, mid)
			r, hr := build(vm, keys, vals, mid + 1, hi)
			h := 1 + max(hl, hr)
			return ctor_val(vm, "Map.MapNode", l, vstr(keys[mid]), vals[mid], r, vint(h)), h
		}
		m, _ := build(vm, n.keys, vals, 0, len(n.keys))
		return m, ""
	case .Tuple:
		if n.kind != .Arr || len(n.items) != len(sch.items) do return UNIT, expected(path, fmt.tprintf("an array of %d", len(sch.items)), n)
		names := make([]string, len(sch.items), context.temp_allocator)
		for i in 0 ..< len(names) do names[i] = fmt.tprintf("_%d", i)
		sorted := make([]string, len(names), context.temp_allocator)
		copy(sorted, names)
		slice.sort(sorted)
		r := gc_new(Rec_O, .Rec)
		r.shape = intern_shape(vm.p.shapes, sorted)
		r.vals = gc_vals(len(sorted))
		for name, i in sorted {
			idx, _ := strconv.parse_int(name[1:])
			append(&path.parts, fmt.tprintf("[%d]", idx))
			v, msg := decode_as(vm, n.items[idx], sch.items[idx], set, path)
			pop(&path.parts)
			if msg != "" do return UNIT, msg
			r.vals[i] = v
		}
		return vptr(.Rec, r), ""
	case .Record:
		if n.kind != .Obj do return UNIT, expected(path, "an object", n)
		r := gc_new(Rec_O, .Rec)
		r.shape = intern_shape(vm.p.shapes, sch.names[:])
		r.vals = gc_vals(len(sch.names))
		for name, i in sch.names {
			x, present := native.json_member(n, name)
			if !present {
				switch sch.flags[i] {
				case 'o':
					r.vals[i] = ctor_val(vm, "Option.None")
					continue
				case 'd':
					id, ok := vm.p.fn_ids[sch.defaults[i]]
					if !ok do return UNIT, fmt.tprintf("internal: no default `%s`", sch.defaults[i])
					v, ok2 := run_proto_args(vm, resolve_fn(vm, vm.p.fns[id]), nil, vm.root_caps)
					if !ok2 do return UNIT, "a field default failed"
					r.vals[i] = v
					continue
				}
				return UNIT, fmt.tprintf("at %s: missing field `%s`", native.path_string(path, context.temp_allocator), name)
			}
			append(&path.parts, fmt.tprintf(".%s", name))
			v, msg := decode_as(vm, x, sch.items[i], set, path)
			pop(&path.parts)
			if msg != "" do return UNIT, msg
			r.vals[i] = v
		}
		return vptr(.Rec, r), ""
	case .Distinct:
		v, msg := decode_as(vm, n, sch.elem, set, path)
		if msg != "" do return UNIT, msg
		return ctor_val(vm, sch.key, v), ""
	case .Variant:
		def := &set.defs[sch.def]
		name := ""
		payload: native.Json_Node
		has_payload := false
		if n.kind == .Str {
			name = n.s
		} else if n.kind == .Obj && len(n.keys) == 1 {
			name = n.keys[0]
			payload = n.items[0]
			has_payload = true
		} else {
			return UNIT, expected(path, fmt.tprintf("a `%s` (a constructor name, or an object with one constructor)", def.name), n)
		}
		for &c in def.ctors {
			if c.short != name do continue
			if len(c.args) == 0 {
				if has_payload && !(payload.kind == .Arr && len(payload.items) == 0) do return UNIT, expected(path, fmt.tprintf("`%s` without fields", name), payload)
				return ctor_val(vm, c.key), ""
			}
			if !has_payload do return UNIT, fmt.tprintf("at %s: `%s` needs its fields: {{\"%s\": [...]}}", native.path_string(path, context.temp_allocator), name, name)
			elems := payload.items
			single := [1]native.Json_Node{payload}
			if payload.kind != .Arr {
				if len(c.args) != 1 do return UNIT, expected(path, fmt.tprintf("an array of %d fields for `%s`", len(c.args), name), payload)
				elems = single[:]
			} else if len(payload.items) != len(c.args) {
				return UNIT, expected(path, fmt.tprintf("an array of %d fields for `%s`", len(c.args), name), payload)
			}
			args := make([]Val, len(c.args), context.temp_allocator)
			for a, i in c.args {
				append(&path.parts, fmt.tprintf(".%s[%d]", name, i))
				v, msg := decode_as(vm, elems[i], a, set, path)
				pop(&path.parts)
				if msg != "" do return UNIT, msg
				args[i] = v
			}
			return ctor_val(vm, c.key, ..args), ""
		}
		return UNIT, fmt.tprintf("at %s: `%s` has no constructor `%s`", native.path_string(path, context.temp_allocator), def.name, name)
	}
	return UNIT, "internal: unknown schema"
}

// Keeps a value for `zl repl` (a binding); `repl_cell(i)` reads it back.
repl_store :: proc(vm: ^VM, v: Val) -> int {
	append(&vm.repl_cells, v)
	return len(vm.repl_cells) - 1
}
