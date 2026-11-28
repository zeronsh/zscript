package zvm

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:sync"

// Precise mark-sweep collection at instruction safepoints.
//
// Bootstrap deviation from spec §10 (Perceus RC with reuse): Perceus needs ownership analysis
// on a Core IR that the bootstrap compiler does not have yet. This collector is exact (no
// conservative scanning): every VM object carries a header, roots are the live register
// window, frames, capability chains, continuations and cached top-level values, and it runs
// only between instructions, where no object is held outside those roots.

Obj_Kind :: enum u8 {
	Raw,     // bytes (string data): no children
	Vals,    // []Val backing array
	Ptrs,    // []rawptr to other objects (prompt instance lists)
	Frames,  // []Frame (continuation frames)
	Str,
	List,
	Rec,
	Ctor,
	Clo,
	Box,
	Ref,
	Cont,
	Caps,
	Inst,
	Fiber,
	Chan,
	Scope,
}

Header :: struct {
	next:   ^Header,
	count:  int, // element count for arrays
	kind:   Obj_Kind,
	marked: bool,
	perm:   bool, // compile-time constants: never collected
	class:  u8,   // a small block's size class (its bytes / 16), for the free lists; 0: large
	used:   u32,    // Vals blocks backing lists: the shared append frontier
	heap_id: u32,   // the heap (thread) that owns it: a collector marks only its own
	_:      [4]u8,  // pad to 32 bytes so objects stay 16-byte aligned
}

#assert(size_of(Header) % 16 == 0)

Heap :: struct {
	id:        u32, // 0 for the main thread; each parallel worker and each isolate gets its own
	objects:   ^Header,
	perms:     ^Header, // an isolate's permanent objects (its program's constants), freed with it
	allocated: int, // bytes since the last collection
	live:      int, // bytes surviving the last collection
	threshold: int,
	perm_mode: bool,
	marks:     [dynamic]^Header,
	collections: int,
	inhibit:   int, // > 0: no collection at safepoints (native code holding unrooted objects)
	// freed small blocks by size class (16-byte steps up to SMALL_MAX), reused before asking
	// malloc again: steady allocation then costs a pop and a clear, not a malloc and a free
	free_lists:  [SMALL_MAX / 16 + 1]^Header,
	free_counts: [SMALL_MAX / 16 + 1]int,
	// what loaded programs share across generations (register 166): names (traces and
	// profiler frames keep them after their generation goes) and constructor descriptions
	// (values made by old code point to them); each is stored once however often it reloads
	names:      map[string]string,
	ctor_infos: map[string]^Ctor_Info,
	shape_table: ^Shapes, // records' shapes (isolate_shapes)
}

SMALL_MAX :: 256       // blocks up to this many bytes (header included) go on free lists
FREE_LIST_CAP :: 4096  // per size class: at most 1 MiB of 256-byte blocks kept back

// A block the collector freed: kept for reuse when small, otherwise back to malloc.
@(private)
release_block :: proc(h: ^Header) {
	c := int(h.class)
	if c > 0 && heap.free_counts[c] < FREE_LIST_CAP {
		h.next = heap.free_lists[c]
		heap.free_lists[c] = h
		heap.free_counts[c] += 1
		return
	}
	mem.free(h, runtime.heap_allocator())
}

// Gives every block on a heap's free lists back to malloc (the heap is going away).
free_free_lists :: proc(hp: ^Heap) {
	for &first, c in hp.free_lists {
		for o := first; o != nil; {
			next := o.next
			mem.free(o, runtime.heap_allocator())
			o = next
		}
		first = nil
		hp.free_counts[c] = 0
	}
}

// Each thread has its own heap: parallel workers (spec §6.4) allocate and collect alone.
@(thread_local) heap: Heap
// Numbers collections, so marking can stamp each generation it finds in use.
@(thread_local) gc_epoch: u32
gc_debug: bool

@(private)
header_of :: #force_inline proc(p: rawptr) -> ^Header {
	return (^Header)(uintptr(p) - size_of(Header))
}

@(private)
gc_block :: proc(kind: Obj_Kind, size: int, count: int) -> rawptr {
	total := size_of(Header) + size
	raw: rawptr
	class: u8
	if total <= SMALL_MAX {
		rounded := (total + 15) &~ 15
		class = u8(rounded / 16)
		if f := heap.free_lists[class]; f != nil {
			heap.free_lists[class] = f.next
			heap.free_counts[class] -= 1
			mem.zero(f, rounded)
			raw = f
		} else {
			raw, _ = mem.alloc(rounded, 16, runtime.heap_allocator())
		}
	} else {
		raw, _ = mem.alloc(total, 16, runtime.heap_allocator())
	}
	h := (^Header)(raw)
	h.class = class
	h.kind = kind
	h.count = count
	h.perm = heap.perm_mode
	h.heap_id = heap.id
	h.next = nil
	h.marked = false
	if heap.perm_mode {
		// recorded: a program's constants go back to the collector when its generation is
		// reclaimed, and an isolate frees the rest with itself
		h.next = heap.perms
		heap.perms = h
	}
	if !heap.perm_mode {
		h.next = heap.objects
		heap.objects = h
		heap.allocated += total
		if cur_vm != nil && cur_vm.profiler != nil && cur_vm.profiler.alloc_every > 0 do profile_alloc(cur_vm, total)
	}
	return rawptr(uintptr(raw) + size_of(Header))
}

gc_new :: proc($T: typeid, kind: Obj_Kind) -> ^T {
	return (^T)(gc_block(kind, size_of(T), 1))
}

gc_vals :: proc(n: int) -> []Val {
	if n == 0 do return nil
	p := gc_block(.Vals, n * size_of(Val), n)
	header_of(p).used = u32(n)
	return ([^]Val)(p)[:n]
}

// A Vals block with room to grow: `used` elements are in use, `cap` allocated.
gc_vals_cap :: proc(used, cap: int) -> rawptr {
	p := gc_block(.Vals, cap * size_of(Val), cap)
	header_of(p).used = u32(used)
	return p
}

gc_ptrs :: proc($T: typeid, n: int) -> []T {
	if n == 0 do return nil
	p := gc_block(.Ptrs, n * size_of(T), n)
	return ([^]T)(p)[:n]
}

gc_frames :: proc(n: int) -> []Frame {
	if n == 0 do return nil
	p := gc_block(.Frames, n * size_of(Frame), n)
	return ([^]Frame)(p)[:n]
}

gc_string :: proc(s: string) -> string {
	if len(s) == 0 do return ""
	p := gc_block(.Raw, len(s), len(s))
	header_of(p).used = u32(len(s))
	mem.copy(p, raw_data(s), len(s))
	return string(([^]u8)(p)[:len(s)])
}

// `a ++ b` for strings (spec §20.3, frontier append): when `a` ends exactly where its block's
// bytes end (no other string has appended past it) and there is room, `b` is written in place
// and the result shares the block; `a` keeps its own length, so it is unchanged. Otherwise a
// block with room to grow is allocated. Building a string by repeated `++` is amortized O(1)
// per byte. Every string's bytes start at the start of their block.
gc_concat :: proc(a, b: string) -> string {
	if len(b) == 0 do return a
	if len(a) > 0 {
		h := header_of(raw_data(a))
		if h.kind == .Raw && !h.perm && h.heap_id == heap.id && int(h.used) == len(a) && h.count - len(a) >= len(b) {
			data := ([^]u8)(raw_data(a))
			mem.copy(&data[len(a)], raw_data(b), len(b))
			h.used += u32(len(b))
			return string(data[:len(a) + len(b)])
		}
	}
	n := len(a) + len(b)
	cap := max(2 * n, 32)
	p := gc_block(.Raw, cap, cap)
	header_of(p).used = u32(n)
	data := ([^]u8)(p)
	if len(a) > 0 do mem.copy(data, raw_data(a), len(a))
	mem.copy(&data[len(a)], raw_data(b), len(b))
	return string(data[:n])
}

// ---------------------------------------------------------------- marking

@(private)
mark_ptr :: #force_inline proc(p: rawptr) {
	if p == nil do return
	h := header_of(p)
	// another thread's object (a parallel worker reading the main heap) is never touched
	if h.perm || h.marked || h.heap_id != heap.id do return
	h.marked = true
	append(&heap.marks, h)
}

@(private)
mark_val :: #force_inline proc(v: Val) {
	#partial switch v.tag {
	case .Unit, .Int, .Float, .Bool:
		return
	}
	mark_ptr(v.p)
}

@(private)
mark_vals :: proc(vs: []Val) {
	if len(vs) == 0 do return
	mark_ptr(raw_data(vs))
}

@(private)
mark_frame :: proc(f: ^Frame) {
	if f.proto != nil && f.proto.prog != nil do f.proto.prog.reach = gc_epoch // its generation is in use
	mark_ptr(f.clo)
	mark_ptr(f.caps)
	if len(f.prompt) > 0 do mark_ptr(raw_data(f.prompt))
	mark_ptr(f.value_clo)
	mark_ptr(f.value_caps)
	mark_ptr(f.cleanup)
	mark_ptr(f.handled_by)
}

@(private)
trace :: proc(h: ^Header) {
	p := rawptr(uintptr(h) + size_of(Header))
	switch h.kind {
	case .Raw:
	case .Vals:
		for v in ([^]Val)(p)[:h.count] do mark_val(v)
	case .Ptrs:
		for x in ([^]rawptr)(p)[:h.count] do mark_ptr(x)
	case .Frames:
		for &f in ([^]Frame)(p)[:h.count] do mark_frame(&f)
	case .Str:
		s := (^Str_O)(p).s
		if len(s) > 0 do mark_ptr(raw_data(s))
	case .List:
		l := (^List_O)(p)
		mark_ptr(l.block)
	case .Rec:
		mark_vals((^Rec_O)(p).vals)
	case .Ctor:
		mark_vals((^Ctor_O)(p).args)
	case .Clo:
		c := (^Clo_O)(p)
		if c.proto != nil && c.proto.prog != nil do c.proto.prog.reach = gc_epoch
		mark_vals(c.captures)
		mark_ptr(c.caps)
	case .Box:
		mark_val((^Box_O)(p).v)
	case .Ref:
		mark_val((^Ref_O)(p).v)
	case .Cont:
		k := (^Cont_O)(p)
		mark_vals(k.regs)
		if len(k.frames) > 0 do mark_ptr(raw_data(k.frames))
	case .Caps:
		c := (^Caps)(p)
		mark_ptr(c.next)
		mark_ptr(c.inst)
	case .Inst:
		i := (^Inst)(p)
		mark_ptr(i.clause_caps)
		for cl in i.clauses do mark_ptr(cl.clo)
	case .Fiber:
		fb := (^Fiber)(p)
		mark_ptr(fb.body)
		mark_ptr(fb.cont)
		mark_val(fb.result)
		mark_val(fb.resume_val)
		for w in fb.waiters do mark_ptr(w)
		for sc in fb.scopes do mark_ptr(sc)
		mark_ptr(fb.scope)
		mark_vals(fb.args)
		mark_vals(fb.file_args)
		mark_ptr(fb.interrupt)
		mark_ptr(fb.wait_chan)
		mark_val(fb.send_val)
		mark_ptr(fb.wait_fiber)
		mark_ptr(fb.wait_scope)
	case .Chan:
		ch := (^Chan_O)(p)
		for v in ch.items do mark_val(v)
		for w in ch.waiters do mark_ptr(w)
	case .Scope:
		sc := (^Scope_O)(p)
		for ch in sc.children do mark_ptr(ch)
		mark_ptr(sc.waiter)
		mark_ptr(sc.owner)
		mark_ptr(sc.guard_caps)
		mark_ptr(sc.guard)
		mark_val(sc.error)
	}
}

// Collects if enough has been allocated. Call only between instructions.
gc_safepoint :: proc(vm: ^VM) {
	if heap.allocated < heap.threshold || heap.inhibit > 0 do return
	gc_collect(vm)
}

gc_collect :: proc(current: ^VM) {
	gc_epoch += 1
	for vm in live_vms {
		if vm.heap_id != heap.id do continue // another isolate's: its heap is not this one
		// the code every slot names is in use, and the current generation always is
		vm.p.reach = gc_epoch
		for pr, si in vm.slot_latest {
			if pr != nil && pr.prog != nil && si < len(vm.slot_current) && vm.slot_current[si] do pr.prog.reach = gc_epoch
		}
		for _, pr in vm.lambda_latest do if pr != nil && pr.prog != nil do pr.prog.reach = gc_epoch
		top := top_of(vm)
		// registers above the live window are dead: clear them so they can never be traced later
		for i in top ..< vm.high_water do vm.regs[i] = UNIT
		// Any frame still on the stack may resume and write anywhere in its own window (a caller's
		// window extends past the call window of its callee), so the next collection must clear
		// up to the widest window, not just the current top. Returns stay free of bookkeeping.
		hw := top
		for &f in vm.frames do hw = max(hw, f.base + f.proto.nregs)
		vm.high_water = hw
		for v in vm.regs[:top] do mark_val(v)
		for &f in vm.frames do mark_frame(&f)
		for prog in vm.programs do for v in prog.val_cache do mark_val(v)
		mark_ptr(vm.root_caps)
		mark_extra_roots(vm)
	}
	for len(heap.marks) > 0 {
		h := pop(&heap.marks)
		trace(h)
	}
	// escaped continuations are held weakly (register 147): one that was resumed is forgotten;
	// an unreachable one is freed, keeping (and so marking) only its cleanups
	for vm in live_vms {
		if vm.heap_id != heap.id do continue
		kept := 0
		for e in vm.escaped {
			e := e
			if e.k != nil {
				if e.k.resumed do continue
				if !(^Header)(uintptr(rawptr(e.k)) - size_of(Header)).marked {
					cls := make([dynamic]^Clo_O, runtime.heap_allocator())
					for i := len(e.k.frames) - 1; i >= 0; i -= 1 do if cl := e.k.frames[i].cleanup; cl != nil do append(&cls, cl)
					e.cleanups = cls[:]
					e.k = nil
					for cl in e.cleanups do mark_ptr(cl)
				}
			}
			vm.escaped[kept] = e
			kept += 1
		}
		resize(&vm.escaped, kept)
	}
	for len(heap.marks) > 0 {
		h := pop(&heap.marks)
		trace(h)
	}
	// sweep
	live := 0
	prev: ^^Header = &heap.objects
	for h := heap.objects; h != nil; {
		next := h.next
		if h.marked {
			h.marked = false
			live += obj_size(h)
			prev = &h.next
		} else {
			prev^ = next
			obj := rawptr(uintptr(h) + size_of(Header))
			when ODIN_DEBUG {
				if gc_debug {
					for vm in live_vms {
						for r, i in vm.regs[:max(vm.high_water, top_of(vm)) + 64] {
							if r.tag != .Unit && r.tag != .Int && r.tag != .Float && r.tag != .Bool && r.p == obj {
								fmt.eprintf("gc-debug: freeing %v still referenced by register %d (top %d, high_water %d, frames %d)\n", h.kind, i, top_of(vm), vm.high_water, len(vm.frames))
								for f, fi in vm.frames do fmt.eprintf("   frame %d %s base %d nregs %d pc %d\n", fi, f.proto.name, f.base, f.proto.nregs, f.pc)
							}
						}
					}
				}
			}
			#partial switch h.kind {
			case .Inst:
				delete((^Inst)(obj).clauses)
			case .Fiber:
				delete((^Fiber)(obj).waiters)
				delete((^Fiber)(obj).scopes)
			case .Chan:
				delete((^Chan_O)(obj).items)
				delete((^Chan_O)(obj).waiters)
			case .Scope:
				delete((^Scope_O)(obj).children)
			}
			release_block(h)
		}
		h = next
	}
	heap.live = live
	for vm in live_vms do if vm.heap_id == heap.id do reclaim_generations(vm)
	// a memory budget (spec §12.4) is checked against what survives a collection
	if current != nil && current.max_memory > 0 && live > current.max_memory && current.defect == nil {
		fail(current, "Z0920", "memory budget exceeded: %d bytes live, the limit is %d", live, current.max_memory)
	}
	heap.allocated = 0
	heap.threshold = heap.threshold == 1 ? 1 : max(8 << 20, live * 2)
	heap.collections += 1
	// temporaries belong to the outermost run; a collection inside a nested run (an
	// instance called while a value is being printed) must leave the caller's alone
	if cur_vm == nil || cur_vm.run_depth <= 1 do free_all(context.temp_allocator)
}

@(private)
obj_size :: proc(h: ^Header) -> int {
	switch h.kind {
	case .Raw:    return size_of(Header) + h.count
	case .Vals:   return size_of(Header) + h.count * size_of(Val)
	case .Ptrs:   return size_of(Header) + h.count * size_of(rawptr)
	case .Frames: return size_of(Header) + h.count * size_of(Frame)
	case .Str:    return size_of(Header) + size_of(Str_O)
	case .List:   return size_of(Header) + size_of(List_O)
	case .Rec:    return size_of(Header) + size_of(Rec_O)
	case .Ctor:   return size_of(Header) + size_of(Ctor_O)
	case .Clo:    return size_of(Header) + size_of(Clo_O)
	case .Box:    return size_of(Header) + size_of(Box_O)
	case .Ref:    return size_of(Header) + size_of(Ref_O)
	case .Cont:   return size_of(Header) + size_of(Cont_O)
	case .Caps:   return size_of(Header) + size_of(Caps)
	case .Inst:   return size_of(Header) + size_of(Inst)
	case .Fiber:  return size_of(Header) + size_of(Fiber)
	case .Chan:   return size_of(Header) + size_of(Chan_O)
	case .Scope:  return size_of(Header) + size_of(Scope_O)
	}
	return size_of(Header)
}

// ---------------------------------------------------------------- isolates (spec §12.3)

// A heap of its own for an embedded VM, so each plugin collects, is budgeted and is freed on
// its own. The thread's active heap is swapped in by isolate_enter on every entry from the host.
isolate_new :: proc() -> Heap {
	return Heap{id = sync.atomic_add(&next_heap_id, 1), threshold = gc_initial_threshold()}
}

// Makes `vm`'s heap the thread's active one; returns the one to restore.
isolate_enter :: proc(vm: ^VM) -> (saved: Heap, swapped: bool) {
	if vm == nil || !vm.isolated || heap.id == vm.own_heap.id do return {}, false
	saved = heap
	heap = vm.own_heap
	return saved, true
}

isolate_leave :: proc(vm: ^VM, saved: Heap, swapped: bool) {
	if !swapped do return
	vm.own_heap = heap
	heap = saved
}

// Generations that no frame, closure, continuation or slot uses any more (found by the
// collection that just ran) give their code back, and their constants to the collector, which
// frees those that nothing live refers to. A parallel worker never reclaims: it shares its
// generations with the main VM.
reclaim_generations :: proc(vm: ^VM) {
	if heap.id != 0 && !vm.isolated do return
	i := 0
	for i < len(vm.programs) {
		prog := vm.programs[i]
		if prog == vm.p || prog.reach == gc_epoch || prog.reclaimed {
			i += 1
			continue
		}
		// a removed function's slot still names this code: nothing can call it now
		for &pr in vm.slot_latest do if pr != nil && pr.prog == prog do pr = nil
		reclaim_program(prog)
		ordered_remove(&vm.programs, i)
	}
}

// Releases a program no VM ever ran (one detached through an image, register 165): its
// constants go back to the collector and its code is freed.
discard_program :: proc(prog: ^Program) {
	reclaim_program(prog)
}

@(private)
reclaim_program :: proc(prog: ^Program) {
	prog.reclaimed = true
	// constants become ordinary objects: still referenced ones survive the next collection
	for o := prog.perm_objects; o != nil; {
		next := o.next
		o.perm = false
		o.marked = false
		o.next = heap.objects
		heap.objects = o
		o = next
	}
	prog.perm_objects = nil
	if prog.arena != nil {
		// a loaded program's code and tables are in its arena (register 166); its names and
		// constructor descriptions are the isolate's
		release_program_memory(prog)
		return
	}
	free_proto :: proc(pr: ^Proto) {
		delete(pr.field_ic, runtime.heap_allocator())
		pr.field_ic = nil
		if !is_shared_stub(pr) {
			delete(pr.code)
			delete(pr.spans)
		}
		delete(pr.consts)
		delete(pr.caps)
		pr.code, pr.spans, pr.consts, pr.caps = {}, {}, {}, {}
	}
	// nothing refers to these protos any more (that is what the collection found), so they go
	// too; their names stay, as a reported defect's trace may still show them
	seen := make(map[^Proto]bool, len(prog.protos) + len(prog.fns) + len(prog.vals), context.temp_allocator)
	for list in ([3][]^Proto{prog.protos[:], prog.fns[:], prog.vals[:]}) {
		for pr in list {
			if pr == nil || pr in seen do continue
			seen[pr] = true
			free_proto(pr)
			free(pr)
		}
	}
	delete(prog.protos)
	delete(prog.fns)
	delete(prog.vals)
	delete(prog.fn_ids)
	delete(prog.val_ids)
	delete(prog.op_ids)
	delete(prog.builtin_ids)
	delete(prog.strings)
	delete(prog.val_cache)
	delete(prog.val_state)
	prog.protos, prog.fns, prog.vals = nil, nil, nil
	prog.fn_ids, prog.val_ids, prog.op_ids, prog.builtin_ids, prog.strings = nil, nil, nil, nil, nil
	prog.val_cache, prog.val_state = nil, nil
}

// Frees the memory of a program loaded from an image: the inline caches it grew while running
// (on the heap), then its arena, which holds everything else it had.
release_program_memory :: proc(prog: ^Program) {
	if prog.arena == nil do return
	heap_alloc := runtime.heap_allocator()
	for list in ([3][]^Proto{prog.protos[:], prog.fns[:], prog.vals[:]}) {
		for pr in list do if pr != nil {
			delete(pr.field_ic, heap_alloc)
			pr.field_ic = nil
		}
	}
	for _, nh in prog.named do if nh != nil {
		for pr in nh.protos do if pr != nil {delete(pr.field_ic, heap_alloc); pr.field_ic = nil}
		if nh.value != nil {delete(nh.value.field_ic, heap_alloc); nh.value.field_ic = nil}
	}
	prog.protos, prog.fns, prog.vals = nil, nil, nil
	prog.fn_ids, prog.val_ids, prog.op_ids, prog.builtin_ids, prog.strings = nil, nil, nil, nil, nil
	prog.val_cache, prog.val_state = nil, nil
	virtual.arena_destroy(prog.arena)
	free(prog.arena, heap_alloc)
	prog.arena = nil
}

// Frees every object of an isolate's heap (its VM is being destroyed).
isolate_free :: proc(h: ^Heap, programs: []^Program = nil) {
	free_list :: proc(first: ^Header) {
		for o := first; o != nil; {
			next := o.next
			obj := rawptr(uintptr(o) + size_of(Header))
			#partial switch o.kind {
			case .Inst:  delete((^Inst)(obj).clauses)
			case .Fiber:
				delete((^Fiber)(obj).waiters)
				delete((^Fiber)(obj).scopes)
			case .Chan:
				delete((^Chan_O)(obj).items)
				delete((^Chan_O)(obj).waiters)
			case .Scope: delete((^Scope_O)(obj).children)
			}
			mem.free(o, runtime.heap_allocator())
			o = next
		}
	}
	free_list(h.objects)
	free_list(h.perms)
	for prog in programs do if !prog.reclaimed {
		free_list(prog.perm_objects)
		release_program_memory(prog)
	}
	free_free_lists(h)
	delete(h.marks)
	heap_alloc := runtime.heap_allocator()
	for k, info in h.ctor_infos {
		delete(info.fields, heap_alloc)
		free(info, heap_alloc)
		delete(k, heap_alloc)
	}
	delete(h.ctor_infos)
	for k in h.names do delete(k, heap_alloc)
	delete(h.names)
	if h.shape_table != nil {
		for k, sh in h.shape_table.by_key {
			for n in sh.names do delete(n, heap_alloc)
			delete(sh.names, heap_alloc)
			free(sh, heap_alloc)
			delete(k, heap_alloc)
		}
		delete(h.shape_table.by_key)
		free(h.shape_table, heap_alloc)
	}
	h^ = {}
}

// What zl_stats reports for the active heap and `vm`.
vm_stats :: proc(vm: ^VM) -> (live: int, collections: int, generations: int) {
	return heap.live, heap.collections, len(vm.programs)
}
