package zvm

import "../diag"
import "base:runtime"
import "core:fmt"
import "core:time"

// Fibers and structured concurrency (spec §6) as the native handler of the root `Async`
// effect. All fibers share the one register stack; a suspended fiber is a frozen
// continuation of its frames (spec §9.4 copy-out), resumed one-shot (its boxes are moved,
// never copied). Scheduling is deterministic: FIFO run queue, virtual clock for `sleep`.

Fiber_State :: enum u8 {
	New,
	Ready,
	Running,
	Waiting,
	Done,
	Cancelled,
}

Fiber :: struct {
	id:         int,
	body:       ^Clo_O,
	cont:       ^Cont_O,
	state:      Fiber_State,
	result:     Val,
	resume_val: Val,
	waiters:    [dynamic]^Fiber,
	wake_at:    i64,
	scopes:     [dynamic]^Scope_O, // scopes opened by this fiber, innermost last
	scope:      ^Scope_O,          // the scope this fiber was spawned into
	is_main:    bool,
	args:       []Val,             // arguments for a host-spawned fiber's function
	pending:    string,            // defect to raise when it next runs
	blocked_at: diag.Span,         // where it last suspended (for deadlock reports)
	blocked_in: int,               // file of blocked_at
}

Scope_O :: struct {
	children: [dynamic]^Fiber,
	waiter:   ^Fiber,
}

Chan_O :: struct {
	items:   [dynamic]Val,
	head:    int,
	waiters: [dynamic]^Fiber,
}

Sched :: struct {
	current:     ^Fiber,
	main:        ^Fiber,
	queue:       [dynamic]^Fiber,
	timers:      [dynamic]^Fiber,
	live:        [dynamic]^Fiber,
	scopes:      [dynamic]^Scope_O,
	clock:       i64,
	real_time:   bool,
	host_driven: bool, // embedding: never sleep; report idle and let the host call back
	idle:        bool, // set when dispatch stopped because only future timers remain
	next_id:     int,
	main_result: Val,
	start:       time.Tick,
}

@(private)
new_fiber :: proc(vm: ^VM, body: ^Clo_O) -> ^Fiber {
	fb := gc_new(Fiber, .Fiber)
	fb^ = Fiber{id = vm.sched.next_id, body = body}
	fb.waiters = make([dynamic]^Fiber, runtime.heap_allocator())
	fb.scopes = make([dynamic]^Scope_O, runtime.heap_allocator())
	vm.sched.next_id += 1
	append(&vm.sched.live, fb)
	return fb
}

// Runs `proto` as the main fiber; returns when every fiber has finished.
run_main_fiber :: proc(vm: ^VM, proto: ^Proto, caps: ^Caps) -> (Val, bool) {
	s := &vm.sched
	s.start = time.tick_now()
	fb := new_fiber(vm, nil)
	fb.is_main = true
	fb.state = .Running
	s.main = fb
	s.current = fb
	if !push_frame(vm, proto, nil, nil, -1, caps) do return UNIT, false
	vm.frames[len(vm.frames) - 1].fiber_root = true
	run(vm)
	return s.main_result, vm.defect == nil
}

@(private)
root_index :: proc(vm: ^VM) -> int {
	for i := len(vm.frames) - 1; i >= 0; i -= 1 do if vm.frames[i].fiber_root do return i
	return -1
}

// Freezes the running fiber and switches to the next runnable one.
@(private)
suspend :: proc(vm: ^VM, state: Fiber_State) -> bool {
	s := &vm.sched
	fb := s.current
	r := root_index(vm)
	if r < 0 {
		fail(vm, "Z0911", "internal: suspension outside a fiber")
		return false
	}
	// report the innermost frame of user code (file 0 is the prelude)
	site := len(vm.frames) - 1
	for i := len(vm.frames) - 1; i >= r; i -= 1 {
		if vm.frames[i].proto.file != 0 {
			site = i
			break
		}
	}
	top := &vm.frames[site]
	if pc := top.pc - 1; pc >= 0 && pc < len(top.proto.spans) {
		fb.blocked_at = top.proto.spans[pc]
		fb.blocked_in = top.proto.file
	}
	k := capture(vm, r)
	k.serial = max(u64) // one-shot: resuming a fiber moves its boxes, never copies them
	fb.cont = k
	fb.state = state
	resize(&vm.frames, r)
	done, _ := dispatch(vm)
	return !done && vm.defect == nil
}

@(private)
make_ready :: proc(vm: ^VM, fb: ^Fiber, v: Val) {
	if fb.state == .Done || fb.state == .Cancelled do return
	fb.resume_val = v
	fb.state = .Ready
	append(&vm.sched.queue, fb)
}

// Starts or resumes the next runnable fiber. `done` when no fiber is left.
@(private)
dispatch :: proc(vm: ^VM) -> (done: bool, result: Val) {
	s := &vm.sched
	s.idle = false
	for {
		if vm.reload_hook != nil do vm.reload_hook(vm)
		if s.host_driven do s.clock = max(s.clock, i64(time.duration_milliseconds(time.tick_since(s.start))))
		if len(s.queue) > 0 {
			fb := s.queue[0]
			ordered_remove(&s.queue, 0)
			if fb.state != .Ready && fb.state != .New do continue
			start_fiber(vm, fb)
			return false, UNIT
		}
		if len(s.timers) > 0 {
			best := 0
			for t, i in s.timers do if t.wake_at < s.timers[best].wake_at do best = i
			fb := s.timers[best]
			ordered_remove(&s.timers, best)
			if fb.state != .Waiting do continue
			if fb.wake_at > s.clock && s.host_driven {
				// the host drives time: hand control back until the deadline
				append(&s.timers, fb)
				s.idle = true
				return true, UNIT
			}
			if fb.wake_at > s.clock {
				if s.real_time {
					elapsed := i64(time.duration_milliseconds(time.tick_since(s.start)))
					if fb.wake_at > elapsed do time.sleep(time.Duration(fb.wake_at - elapsed) * time.Millisecond)
				}
				s.clock = fb.wake_at
			}
			make_ready(vm, fb, UNIT)
			continue
		}
		blocked := 0
		first: ^Fiber
		for fb in s.live {
			if fb.state == .Waiting {
				blocked += 1
				if first == nil do first = fb
			}
		}
		if blocked > 0 {
			msg := fmt.aprintf("deadlock: %d fiber(s) are waiting (on `join`, `receive` or a scope) and nothing can wake them; this one waits here", blocked)
			vm.defect = Defect{code = "Z0915", message = msg, span = first.blocked_at, file = first.blocked_in}
			return true, UNIT
		}
		return true, s.main_result
	}
}

@(private)
start_fiber :: proc(vm: ^VM, fb: ^Fiber) {
	s := &vm.sched
	s.current = fb
	if fb.pending != "" {
		fb.state = .Running
		fail(vm, "Z0914", "%s", fb.pending)
		return
	}
	if fb.cont == nil {
		fb.state = .Running
		body := fb.body
		target := body.kind == .Global ? resolve_fn(vm, body.proto) : body.proto
		if !push_frame(vm, target, body, fb.args, -1, body.caps) do return
		vm.frames[len(vm.frames) - 1].fiber_root = true
		return
	}
	k := fb.cont
	fb.cont = nil
	fb.state = .Running
	resume(vm, k, fb.resume_val, -1)
}

// The running fiber's root frame returned `v`.
fiber_finished :: proc(vm: ^VM, v: Val) -> (done: bool, result: Val) {
	s := &vm.sched
	fb := s.current
	fb.state = .Done
	fb.result = v
	if fb.is_main do s.main_result = v
	for w in fb.waiters do make_ready(vm, w, v)
	clear(&fb.waiters)
	for x, i in s.live {
		if x == fb {
			ordered_remove(&s.live, i)
			break
		}
	}
	if sc := fb.scope; sc != nil && sc.waiter != nil && scope_finished(sc) {
		w := sc.waiter
		sc.waiter = nil
		make_ready(vm, w, UNIT)
	}
	return dispatch(vm)
}

@(private)
scope_finished :: proc(sc: ^Scope_O) -> bool {
	for ch in sc.children do if ch.state != .Done && ch.state != .Cancelled do return false
	return true
}

@(private)
fiber_status :: proc(fb: ^Fiber) -> string {
	switch fb.state {
	case .Done:      return "done"
	case .Cancelled: return "cancelled"
	case .New, .Ready, .Running, .Waiting:
	}
	return "running"
}

// Native implementation of `Async.op(args)`; the result goes to register `dest`.
native_async :: proc(vm: ^VM, op: string, args: []Val, dest: int) -> bool {
	s := &vm.sched
	trace_effect(vm, "Async", op, args)
	set :: proc(vm: ^VM, dest: int, v: Val) -> bool {
		f := &vm.frames[len(vm.frames) - 1]
		vm.regs[f.base + dest] = v
		return true
	}
	switch op {
	case "spawn":
		fb := new_fiber(vm, as_clo(args[0]))
		fb.state = .New
		if cur := s.current; cur != nil && len(cur.scopes) > 0 {
			sc := cur.scopes[len(cur.scopes) - 1]
			append(&sc.children, fb)
			fb.scope = sc
		}
		append(&s.queue, fb)
		return set(vm, dest, vptr(.Fiber, fb))
	case "join":
		fb := (^Fiber)(args[0].p)
		switch fb.state {
		case .Done:
			return set(vm, dest, fb.result)
		case .Cancelled:
			fail(vm, "Z0914", "joined fiber %d, which was cancelled", fb.id)
			return false
		case .New, .Ready, .Running, .Waiting:
		}
		if fb == s.current {
			fail(vm, "Z0915", "deadlock: a fiber joined itself")
			return false
		}
		append(&fb.waiters, s.current)
		return suspend(vm, .Waiting)
	case "yield":
		cur := s.current
		ok := suspend_then(vm, cur)
		return ok
	case "sleep":
		cur := s.current
		cur.wake_at = s.clock + max(args[0].i, 0)
		append(&s.timers, cur)
		return suspend(vm, .Waiting)
	case "now":
		return set(vm, dest, vint(s.clock))
	case "cancel":
		fb := (^Fiber)(args[0].p)
		if fb.state == .Done || fb.state == .Cancelled do return set(vm, dest, UNIT)
		if fb == s.current {
			// self-cancellation ends the fiber now
			r := root_index(vm)
			resize(&vm.frames, r)
			fb.state = .Cancelled
			for w in fb.waiters {
				w.pending = fmt.aprintf("joined fiber %d, which was cancelled", fb.id)
				make_ready(vm, w, UNIT)
			}
			done, _ := dispatch(vm)
			return !done && vm.defect == nil
		}
		fb.state = .Cancelled
		for w in fb.waiters {
			w.pending = fmt.aprintf("joined fiber %d, which was cancelled", fb.id)
			make_ready(vm, w, UNIT)
		}
		clear(&fb.waiters)
		fb.cont = nil
		for x, i in s.live {
			if x == fb {
				ordered_remove(&s.live, i)
				break
			}
		}
		if sc := fb.scope; sc != nil && sc.waiter != nil && scope_finished(sc) {
			w := sc.waiter
			sc.waiter = nil
			make_ready(vm, w, UNIT)
		}
		return set(vm, dest, UNIT)
	case "status":
		return set(vm, dest, vstr(fiber_status((^Fiber)(args[0].p))))
	case "channel":
		ch := gc_new(Chan_O, .Chan)
		ch.items = make([dynamic]Val, runtime.heap_allocator())
		ch.waiters = make([dynamic]^Fiber, runtime.heap_allocator())
		return set(vm, dest, vptr(.Chan, ch))
	case "send":
		ch := (^Chan_O)(args[0].p)
		if len(ch.waiters) > 0 {
			w := ch.waiters[0]
			ordered_remove(&ch.waiters, 0)
			make_ready(vm, w, args[1])
		} else {
			append(&ch.items, args[1])
		}
		return set(vm, dest, UNIT)
	case "receive":
		ch := (^Chan_O)(args[0].p)
		if ch.head < len(ch.items) {
			v := ch.items[ch.head]
			ch.head += 1
			if ch.head == len(ch.items) {
				clear(&ch.items)
				ch.head = 0
			}
			return set(vm, dest, v)
		}
		append(&ch.waiters, s.current)
		return suspend(vm, .Waiting)
	case "open":
		sc := gc_new(Scope_O, .Scope)
		sc.children = make([dynamic]^Fiber, runtime.heap_allocator())
		append(&s.current.scopes, sc)
		append(&s.scopes, sc)
		return set(vm, dest, vint(i64(len(s.scopes) - 1)))
	case "close":
		sc := s.scopes[args[0].i]
		cur := s.current
		if n := len(cur.scopes); n > 0 && cur.scopes[n - 1] == sc do pop(&cur.scopes)
		if scope_finished(sc) do return set(vm, dest, UNIT)
		sc.waiter = cur
		return suspend(vm, .Waiting)
	}
	fail(vm, "Z0911", "internal: unknown Async operation `%s`", op)
	return false
}

// yield: the current fiber goes to the back of the queue.
@(private)
suspend_then :: proc(vm: ^VM, fb: ^Fiber) -> bool {
	s := &vm.sched
	r := root_index(vm)
	k := capture(vm, r)
	k.serial = max(u64)
	fb.cont = k
	resize(&vm.frames, r)
	make_ready(vm, fb, UNIT)
	done, _ := dispatch(vm)
	_ = s
	return !done && vm.defect == nil
}

mark_fiber :: proc(fb: ^Fiber) {
	mark_ptr(fb)
}

// ---------------------------------------------------------------- host-driven scheduling

// Starts top-level fn `key` as a fiber without running it (embedding: zl_spawn).
host_spawn :: proc(vm: ^VM, key: string, args: []Val) -> (int, bool) {
	s := &vm.sched
	if !s.host_driven {
		s.host_driven = true
		s.start = time.tick_now()
	}
	id, ok := vm.p.fn_ids[key]
	if !ok do return -1, false
	pr := resolve_fn(vm, vm.p.fns[id])
	c := gc_new(Clo_O, .Clo)
	c^ = Clo_O{kind = .Global, proto = pr, caps = vm.root_caps, arity = pr.nparams}
	fb := new_fiber(vm, c)
	fb.state = .New
	fb.args = gc_vals(len(args))
	copy(fb.args, args)
	append(&s.queue, fb)
	return fb.id, true
}

Step_Status :: enum i32 {
	Done   = 0, // no fibers left
	Idle   = 1, // fibers wait on timers: call again by the deadline
	Defect = 3,
}

// Runs fibers until none is runnable (embedding: zl_step). Never blocks.
host_step :: proc(vm: ^VM) -> Step_Status {
	s := &vm.sched
	vm.defect = nil
	if len(vm.frames) == 0 {
		done, _ := dispatch(vm)
		if !done do run(vm)
	} else {
		run(vm)
	}
	if vm.defect != nil {
		clear(&vm.frames)
		return .Defect
	}
	if s.idle || len(s.timers) > 0 do return .Idle
	return .Done
}

// Milliseconds until the earliest timer, 0 if work is runnable, -1 if nothing is pending.
host_next_deadline :: proc(vm: ^VM) -> i64 {
	s := &vm.sched
	if len(s.queue) > 0 do return 0
	if len(s.timers) == 0 do return -1
	now := i64(time.duration_milliseconds(time.tick_since(s.start)))
	best := s.timers[0].wake_at
	for t in s.timers do best = min(best, t.wake_at)
	return max(best - now, 0)
}
