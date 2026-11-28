package zvm

import "base:runtime"
import "core:mem"
import "core:os"
import "core:sync"
import "core:thread"

// Parallel.map (spec §6.4): the function runs on worker threads, each with its own VM and
// its own heap, over contiguous chunks of the list. The checker guarantees the function is
// Send: it captures only immutable values and performs no effects. So a worker needs
// nothing from the main thread but copies of its inputs. Results are copied back into the
// main heap in order, and then the worker heaps are freed. Collectors never touch another
// heap's objects (Header.heap_id), so workers and the main thread never race.

@(private)
next_heap_id: u32 = 1 // updated atomically

@(private)
Par_Job :: struct {
	p:      ^Program,
	main:   ^VM,     // its slot tables are shared read-only
	f:      Val,   // in the main heap (read only)
	items:  []Val, // in the main heap (read only)
	out:    []Val, // in the worker heap
	wheap:  Heap,  // the worker's heap when it finished (freed by the main thread)
	vm:     ^VM,
	defect: Maybe(Defect),
	fuel:   i64,
}

// Fewer items than this per worker are not worth a thread.
PAR_MIN_CHUNK :: 64

parallel_map :: proc(vm: ^VM, xs: Val, f: Val) -> (Val, bool) {
	items := as_list(xs).items
	cores := max(os.get_processor_core_count(), 1)
	workers := min(cores, len(items) / PAR_MIN_CHUNK)
	if workers <= 1 do return map_here(vm, items, f)
	// top-level values are computed once, here, before any worker could ask for them
	for pr, i in vm.p.vals {
		// (a stub, prelude code the program can't reach, is never asked for)
		if vm.p.val_state[i] == 0 && !is_stub(pr) {
			vm.p.val_state[i] = 1
			v, ok := run_proto(vm, pr, vm.root_caps)
			if !ok do return UNIT, false
			vm.p.val_cache[i] = v
			vm.p.val_state[i] = 2
		}
	}
	jobs := make([]Par_Job, workers, context.temp_allocator)
	threads := make([]^thread.Thread, workers, context.temp_allocator)
	per := (len(items) + workers - 1) / workers
	for w in 0 ..< workers {
		lo := w * per
		hi := min(lo + per, len(items))
		jobs[w] = Par_Job{p = vm.p, main = vm, f = f, items = items[lo:hi], fuel = vm.fuel}
		threads[w] = thread.create(worker_main)
		threads[w].data = &jobs[w]
		thread.start(threads[w])
	}
	for t in threads {
		thread.join(t)
		thread.destroy(t)
	}
	// copy back in order (main heap), then free the worker heaps
	result := gc_vals(len(items))
	k := 0
	failed: Maybe(Defect)
	for &job in jobs {
		if d, has := job.defect.?; has && failed == nil do failed = d
		memo := make(map[rawptr]Val, 16, context.temp_allocator)
		for r in job.out {
			result[k] = copy_val(r, &memo)
			k += 1
		}
		free_heap(&job.wheap)
		if job.vm != nil {
			// its slot tables belong to the main VM; its register stack is its own
			if job.vm.regs_mapped do free_regs(job.vm.regs)
			else do delete(job.vm.regs)
			free(job.vm)
		}
	}
	if d, has := failed.?; has {
		vm.defect = d
		return UNIT, false
	}
	return new_list(result), true
}

// The sequential fallback (and the oracle's behaviour): f over the items, in order.
@(private)
map_here :: proc(vm: ^VM, items: []Val, f: Val) -> (Val, bool) {
	out := gc_vals(len(items))
	l := new_list(out)
	append(&vm.pinned, l) // results so far stay reachable
	defer pop(&vm.pinned)
	for x, i in items {
		r, ok := call_closure(vm, as_clo(f), x)
		if !ok do return UNIT, false
		out[i] = r
	}
	return l, true
}

// Calls a one-argument function value to completion (a nested run).
@(private)
call_closure :: proc(vm: ^VM, clo: ^Clo_O, arg: Val) -> (Val, bool) {
	args := [1]Val{arg}
	if clo.kind == .Global {
		return run_proto_args(vm, resolve_fn(vm, clo.proto), args[:], vm.root_caps)
	}
	if !push_frame(vm, clo.proto, clo, args[:], -1, closure_caps(clo, vm.root_caps)) do return UNIT, false
	vm.frames[len(vm.frames) - 1].stop = true
	v := run(vm)
	return v, vm.defect == nil
}

@(private)
worker_main :: proc(t: ^thread.Thread) {
	job := (^Par_Job)(t.data)
	context = runtime.default_context()
	heap = Heap{id = sync.atomic_add(&next_heap_id, 1)}
	vm := new(VM)
	vm.stack_regs = 1 << 16
	vm.worker = true
	vm_init(vm, job.p, job.main)
	vm.fuel = job.fuel
	job.vm = vm
	memo := make(map[rawptr]Val, 16)
	f := copy_val(job.f, &memo)
	append(&vm.pinned, f)
	out := gc_vals(len(job.items))
	append(&vm.pinned, new_list(out))
	for x, i in job.items {
		clear(&memo)
		arg := copy_val(x, &memo)
		r, ok := call_closure(vm, as_clo(f), arg)
		if !ok {
			job.defect = vm.defect.?
			break
		}
		out[i] = r
	}
	job.out = out
	job.wheap = heap
	delete(memo)
	delete(live_vms) // this thread's list (the VM itself is freed by the main thread)
}

// Frees every object of a finished worker's heap.
@(private)
free_heap :: proc(h: ^Heap) {
	for o := h.objects; o != nil; {
		next := o.next
		#partial switch o.kind {
		case .Inst:
			delete((^Inst)(rawptr(uintptr(o) + size_of(Header))).clauses)
		}
		mem.free(o, runtime.heap_allocator())
		o = next
	}
	h.objects = nil
	free_free_lists(h)
	delete(h.marks)
}

// A deep copy of an immutable value into the current thread's heap. Constants (perm) are
// shared; shared structure stays shared (memo).
copy_val :: proc(v: Val, memo: ^map[rawptr]Val) -> Val {
	#partial switch v.tag {
	case .Unit, .Int, .Float, .Bool:
		return v
	}
	if v.p == nil do return v
	if header_of(v.p).perm do return v
	if c, ok := memo[v.p]; ok do return c
	out: Val
	#partial switch v.tag {
	case .Str:
		out = vstr(as_str(v))
	case .List:
		src := as_list(v)
		items := gc_vals(len(src.items))
		out = new_list(items)
		memo[v.p] = out
		for x, i in src.items do items[i] = copy_val(x, memo)
		return out
	case .Rec:
		src := as_rec(v)
		r := gc_new(Rec_O, .Rec)
		r.shape = src.shape
		r.vals = gc_vals(len(src.vals))
		out = vptr(.Rec, r)
		memo[v.p] = out
		for x, i in src.vals do r.vals[i] = copy_val(x, memo)
		return out
	case .Ctor:
		src := as_ctor(v)
		c := gc_new(Ctor_O, .Ctor)
		c.ctor = src.ctor
		out = vptr(.Ctor, c)
		memo[v.p] = out
		if len(src.args) > 0 {
			c.args = gc_vals(len(src.args))
			for x, i in src.args do c.args[i] = copy_val(x, memo)
		}
		return out
	case .Clo:
		src := as_clo(v)
		c := gc_new(Clo_O, .Clo)
		c^ = src^
		c.caps = nil // a Send function performs no effects: it needs no capabilities
		out = vptr(.Clo, c)
		memo[v.p] = out
		if len(src.captures) > 0 {
			c.captures = gc_vals(len(src.captures))
			for x, i in src.captures do c.captures[i] = copy_val(x, memo)
		}
		return out
	case:
		// Ref, Channel, Fiber, continuations: never Send (the checker rejects them)
		return UNIT
	}
	memo[v.p] = out
	return out
}
