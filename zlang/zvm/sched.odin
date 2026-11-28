package zvm

import "../diag"
import "../native"
import "base:runtime"
import "core:fmt"
import "core:sync"
import "core:strings"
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
	Failed, // its failure was handed to its supervising scope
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
	interrupt:  ^Scope_O,          // a supervised child failed: raise its error here when next run
	wait_chan:  ^Chan_O,           // what a Waiting fiber waits on (so an interrupt can unhook it)
	wait_fiber: ^Fiber,
	wait_scope: ^Scope_O,
	wait_next:  bool,         // waiting in `next` (gets an Option), not `receive`
	wait_io:    bool,         // waiting in the scheduler's poller
	send_val:   Val,          // the value a sender blocked on a full channel will send
	pending_code: string,     // the code of `pending` ("" is Z0914)
	parent:     ^Fiber,    // the fiber that spawned this one (stack traces cross fibers)
	spawn_span: diag.Span,
	spawn_file: int,
	// a regular-file operation handed to the helper pool (spec §20.2): the fiber was requeued as
	// if it had yielded, and takes the result when it next runs (fs_offload)
	file_op:    string,
	file_args:  []Val,
	file_job:   ^native.File_Job, // nil under replay: the recording has the result
}

// A supervision scope (spec §6.2), opened by `Async.scope` in its owner fiber. `guard_caps`
// are the capabilities of the scope's own `handle`: a child's failure is raised in the owner
// through them, which unwinds the owner to the scope like any abortive operation.
Scope_O :: struct {
	children:   [dynamic]^Fiber,
	waiter:     ^Fiber,
	owner:      ^Fiber,
	guard_caps: ^Caps,
	guard:      ^Inst, // the scope's `Fail` instance (its prompt marks the scope on the stack)
	error:      Val,
	failed:     bool,
	closed:     bool,
	id:         i64,
}

Chan_O :: struct {
	items:   [dynamic]Val,
	head:    int,
	waiters: [dynamic]^Fiber,
	senders: [dynamic]^Fiber, // a bounded channel's blocked senders, oldest first
	cap:     int,             // 0: unbounded
	closed:  bool,
	rendezvous: bool,         // `Channel.bounded(0)`: a send waits until a receiver takes it
}

Sched :: struct {
	current:     ^Fiber,
	main:        ^Fiber,
	queue:       [dynamic]^Fiber,
	timers:      [dynamic]^Fiber,
	live:        [dynamic]^Fiber,
	scopes:      [dynamic]^Scope_O, // open scopes by slot; a Scope<e> value is slot | generation << 32
	scope_gen:   [dynamic]u32,
	free_scopes: [dynamic]int,
	clock:       i64,
	real_time:   bool,
	io_waits:    [dynamic]Io_Wait, // fibers waiting on descriptors (child pipes, exits)
	file_group:  sync.Wait_Group,  // file operations on the helper pool not finished yet
	poll_round:  int,              // completions of one poll resume together (record/replay)
	poller:      ^native.Poller,   // epoll on Linux (native/poller_linux.odin), made on first wait
	host_driven: bool, // embedding: never sleep; report idle and let the host call back
	idle:        bool, // set when dispatch stopped because only future timers remain
	next_id:     int,
	main_result: Val,
	start:       time.Tick,
}

@(private)
new_fiber :: proc(vm: ^VM, body: ^Clo_O) -> ^Fiber {
	fb := gc_new(Fiber, .Fiber)
	fb^ = Fiber{id = vm.sched.next_id, body = body, parent = vm.sched.current}
	// the spawn site, for stack traces of whatever goes wrong in the new fiber: the innermost
	// frame of the program's own code (not the prelude's `Async.spawn`)
	for i := len(vm.frames) - 1; i >= 0; i -= 1 {
		f := &vm.frames[i]
		if f.proto == nil do continue
		if f.proto.file == 0 {
			if f.tail_file != 0 {
				// the program called the prelude in tail position: that call is the spawn site
				fb.spawn_span, fb.spawn_file = f.tail_span, f.tail_file
				break
			}
			continue
		}
		if pc := f.pc - 1; pc >= 0 && pc < len(f.proto.spans) do fb.spawn_span = f.proto.spans[pc]
		fb.spawn_file = f.proto.file
		break
	}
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
	// the main fiber has no parent: `current` may still name the previous run's fiber, which
	// a reload's collection has since freed (`zl repl` runs once per input)
	s.current = nil
	fb := new_fiber(vm, nil)
	fb.is_main = true
	fb.state = .Running
	s.main = fb
	s.current = fb
	if !push_frame(vm, proto, nil, nil, -1, caps) do return UNIT, false
	vm.frames[len(vm.frames) - 1].fiber_root = true
	run(vm)
	if vm.defect != nil do cleanup_after_defect(vm)
	finalize_escaped(vm)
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
	if vm.run_depth > 1 {
		// a nested run (a cleanup, an instance, a migration) can't be frozen mid-way
		fail(vm, "Z0918", "a cleanup or an instance tried to wait (`Async`); they must run to completion")
		return false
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
	if fb.state == .Done || fb.state == .Cancelled || fb.state == .Failed do return
	fb.wait_chan, fb.wait_fiber, fb.wait_scope = nil, nil, nil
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
		if len(s.timers) > 0 || len(s.io_waits) > 0 {
			if sig := native.take_signal(); sig != 0 {
				signal_waiter(vm, sig)
				continue
			}
			best := -1
			for t, i in s.timers do if best < 0 || t.wake_at < s.timers[best].wake_at do best = i
			if best >= 0 && s.timers[best].state != .Waiting {
				ordered_remove(&s.timers, best)
				continue
			}
			if vm.replaying {
				// the recording says what the outside world did next
				if ev := replay_peek_sched(vm); ev != nil {
					if !replay_sched_event(vm, ev) do return true, UNIT
					continue
				}
				if len(s.io_waits) > 0 && best < 0 {
					w := s.io_waits[0]
					vm.defect = Defect{code = "Z0919", message = fmt.aprintf("replay diverged: a fiber waits in `%s.%s`, but the recording has no completion for it", op_effect(w.op), w.op), span = w.fiber.blocked_at, file = w.fiber.blocked_in}
					return true, UNIT
				}
			}
			// real time: the clock follows the wall clock (a virtual clock only jumps)
			if s.real_time do s.clock = max(s.clock, elapsed_ms(s))
			due := best >= 0 && s.timers[best].wake_at <= s.clock
			if !due && best >= 0 && !s.real_time && !s.host_driven && len(s.io_waits) == 0 {
				// virtual time with nothing outside the program to wait for: jump to the deadline
				s.clock = s.timers[best].wake_at
				due = true
			}
			if due {
				fb := s.timers[best]
				ordered_remove(&s.timers, best)
				if vm.trace != nil {
					// which timer fired, and when: replay follows it exactly
					clock := vint(s.clock)
					trace_effect(vm, "Async", "wake", []Val{vint(i64(fb.id))}, &clock)
				}
				make_ready(vm, fb, UNIT)
				continue
			}
			// wait in real time, for a descriptor or the earliest deadline, whichever comes first;
			// a host that drives the loop is never blocked (it is told the VM is idle)
			timeout := best >= 0 ? int(s.timers[best].wake_at - s.clock) : -1
			if s.host_driven do timeout = 0
			before := len(s.queue)
			t0 := time.tick_now()
			if len(s.io_waits) > 0 do poll_io(vm, timeout)
			else if timeout > 0 do native.poll_readable(nil, timeout) // a signal ends it early
			// a virtual clock advances by the real time spent waiting on the outside world
			if !s.real_time && !s.host_driven do s.clock += i64(time.duration_milliseconds(time.tick_since(t0)))
			if s.host_driven && len(s.queue) == before {
				s.idle = true
				return true, UNIT
			}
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
		// reported where the fiber waited (its `join`)
		fb.state = .Running
		vm.defect = Defect{code = fb.pending_code != "" ? fb.pending_code : "Z0914", message = fb.pending, span = fb.blocked_at, file = fb.blocked_in}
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
	if fb.file_op != "" {
		// its file operation: the helper's result (waiting if it isn't done), or the recording's
		v, ok := fs_finish(vm, fb)
		if !ok do return
		fb.resume_val = v
	}
	resume(vm, k, fb.resume_val, -1)
	if sc := fb.interrupt; sc != nil {
		// a supervised child failed: unwind this owner to its scope by raising the failure
		// through the scope's own `Fail` (spec §6.2: cancellation is an abortive unwind)
		fb.interrupt = nil
		top := &vm.frames[len(vm.frames) - 1]
		args := [1]Val{sc.error}
		perform(vm, sc.guard_caps, "Fail", "raise", args[:], top.wait)
	}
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
	wake_scope_waiter(vm, fb.scope)
	return dispatch(vm)
}

@(private)
ended :: #force_inline proc(fb: ^Fiber) -> bool {
	return fb.state == .Done || fb.state == .Cancelled || fb.state == .Failed
}

@(private)
scope_finished :: proc(sc: ^Scope_O) -> bool {
	for ch in sc.children do if !ended(ch) do return false
	return true
}

@(private)
wake_scope_waiter :: proc(vm: ^VM, sc: ^Scope_O) {
	if sc == nil || sc.waiter == nil || !scope_finished(sc) do return
	w := sc.waiter
	sc.waiter = nil
	release_scope(vm, sc)
	make_ready(vm, w, UNIT)
}

@(private)
remove_fiber :: proc(list: ^[dynamic]^Fiber, fb: ^Fiber) {
	for x, i in list {
		if x == fb {
			ordered_remove(list, i)
			return
		}
	}
}

// Ends `fb` without running it further: its joiners get a defect, the scopes it owns are
// cancelled with all their fibers, and its own scope may now be finished.
@(private)
cancel_fiber :: proc(vm: ^VM, fb: ^Fiber, state: Fiber_State = .Cancelled) {
	if ended(fb) do return
	unhook(vm, fb)
	fs_drop(fb) // a file operation under way finishes on its helper, unobserved
	fb.state = state
	fb.interrupt = nil
	why := state == .Failed ? "failed (its scope re-raised the failure)" : "was cancelled"
	// its `ensure` cleanups run: the fiber's frames are left for good
	if k := fb.cont; k != nil {
		for i := len(k.frames) - 1; i >= 0; i -= 1 {
			if cl := k.frames[i].cleanup; cl != nil {
				k.frames[i].cleanup = nil
				run_cleanup(vm, cl)
			}
		}
	}
	for w in fb.waiters {
		w.pending = fmt.aprintf("joined fiber %d, which %s", fb.id, why)
		make_ready(vm, w, UNIT)
	}
	clear(&fb.waiters)
	fb.cont = nil
	remove_fiber(&vm.sched.live, fb)
	for i := len(fb.scopes) - 1; i >= 0; i -= 1 do cancel_scope(vm, fb.scopes[i])
	clear(&fb.scopes)
	wake_scope_waiter(vm, fb.scope)
}

// Cancels every fiber of `sc` and closes it.
@(private)
cancel_scope :: proc(vm: ^VM, sc: ^Scope_O, except: ^Fiber = nil) {
	for ch in sc.children do if ch != except do cancel_fiber(vm, ch)
	if except == nil {
		sc.waiter = nil
		release_scope(vm, sc)
	}
}

// The scope is finished: stale `Scope<e>` values no longer reach it.
@(private)
release_scope :: proc(vm: ^VM, sc: ^Scope_O) {
	if sc.closed do return
	sc.closed = true
	s := &vm.sched
	if o := sc.owner; o != nil {
		for x, i in o.scopes {
			if x == sc {
				ordered_remove(&o.scopes, i)
				break
			}
		}
	}
	slot := int(sc.id & 0xffff_ffff)
	s.scopes[slot] = nil
	s.scope_gen[slot] += 1
	append(&s.free_scopes, slot)
}

// Removes a waiting fiber from whatever it waits on.
@(private)
unhook :: proc(vm: ^VM, fb: ^Fiber) {
	if ch := fb.wait_chan; ch != nil {
		remove_fiber(&ch.waiters, fb)
		remove_fiber(&ch.senders, fb)
	}
	if f := fb.wait_fiber; f != nil do remove_fiber(&f.waiters, fb)
	if sc := fb.wait_scope; sc != nil && sc.waiter == fb do sc.waiter = nil
	remove_fiber(&vm.sched.timers, fb)
	remove_fiber(&vm.sched.queue, fb)
	if fb.wait_io {
		for w, i in vm.sched.io_waits {
			if w.fiber == fb {
				delete(w.args, runtime.heap_allocator())
				ordered_remove(&vm.sched.io_waits, i)
				break
			}
		}
		fb.wait_io = false
	}
	fb.wait_chan, fb.wait_fiber, fb.wait_scope = nil, nil, nil
}

// A child of `sc` failed: its owner stops what it is doing and unwinds to the scope.
@(private)
interrupt_owner :: proc(vm: ^VM, sc: ^Scope_O) {
	o := sc.owner
	if o == nil || ended(o) || o == vm.sched.current do return
	unhook(vm, o)
	o.pending = "" // the scope's failure supersedes a join on a sibling it cancelled
	o.interrupt = sc
	o.resume_val = UNIT
	o.state = .Ready
	append(&vm.sched.queue, o)
}

@(private)
scope_arg :: proc(vm: ^VM, v: Val) -> ^Scope_O {
	s := &vm.sched
	slot := int(v.i & 0xffff_ffff)
	gen := u32(v.i >> 32)
	if slot < 0 || slot >= len(s.scopes) || s.scope_gen[slot] != gen do return nil
	return s.scopes[slot]
}

// An abortive operation is about to discard frames[pi..]: supervision scopes whose `handle`
// is among them end here, so their fibers are cancelled (nothing outlives its scope).
scopes_unwound :: proc(vm: ^VM, pi: int) {
	cur := vm.sched.current
	if cur == nil || len(cur.scopes) == 0 do return
	for i := len(cur.scopes) - 1; i >= 0; i -= 1 {
		if i >= len(cur.scopes) do continue
		sc := cur.scopes[i]
		if sc.guard == nil do continue
		for fi in pi + 1 ..< len(vm.frames) {
			hit := false
			for x in vm.frames[fi].prompt do if x == sc.guard do hit = true
			if hit {
				cancel_scope(vm, sc)
				break
			}
		}
	}
}

@(private)
fiber_status :: proc(fb: ^Fiber) -> string {
	switch fb.state {
	case .Done:      return "done"
	case .Cancelled: return "cancelled"
	case .Failed:    return "failed"
	case .New, .Ready, .Running, .Waiting:
	}
	return "running"
}

// Native implementation of `Async.op(args)`; the result goes to register `dest`.
native_async :: proc(vm: ^VM, op: string, args: []Val, dest: int, caps: ^Caps) -> bool {
	s := &vm.sched
	trace_effect(vm, op == "start" ? "Spawn" : "Async", op, args)
	set :: proc(vm: ^VM, dest: int, v: Val) -> bool {
		f := &vm.frames[len(vm.frames) - 1]
		vm.regs[f.base + dest] = v
		return true
	}
	switch op {
	case "start":
		// the root `Spawn`: a fiber that cannot fail (the checker guarantees it), in no scope
		fb := new_fiber(vm, as_clo(args[0]))
		fb.state = .New
		append(&s.queue, fb)
		return set(vm, dest, vptr(.Fiber, fb))
	case "spawnIn":
		sc := scope_arg(vm, args[0])
		if sc == nil || sc.failed {
			fail(vm, "Z0916", "a fiber was started in a scope that has already finished (a `Spawn` capability outlived its `Async.scope`)")
			return false
		}
		fb := new_fiber(vm, as_clo(args[1]))
		fb.state = .New
		append(&sc.children, fb)
		fb.scope = sc
		append(&s.queue, fb)
		return set(vm, dest, vptr(.Fiber, fb))
	case "childRead", "childReadLine", "childWrite", "childCloseStdin", "childWait", "childKill", "signalNext", "netFinishConnect", "netAccept", "netLocalPort", "sockRead", "sockReadLine", "sockReadExact", "sockWrite", "sockShutdown", "netTls", "netTlsAccept", "watchNext", "sockSendTo", "sockReceiveFrom", "netAlpn", "netPeerCert":
		// a child's I/O (or a signal) is input from outside: recorded when it completes, replayed from the log
		if vm.replaying {
			v, waits, ok := replay_op(vm, op_effect(op), op, args)
			if !ok do return false
			if !waits do return set(vm, dest, v)
			// it waited in the recording: it waits now, and the log says when it resumes
			kept := make([]Val, len(args), runtime.heap_allocator())
			copy(kept, args)
			append(&s.io_waits, Io_Wait{fiber = s.current, fd = REPLAY_FD, op = op, args = kept})
			s.current.wait_io = true
			return suspend(vm, .Waiting)
		}
		v, done, fd := child_attempt(vm, op, args)
		if done {
			trace_effect(vm, op_effect(op), op, args, &v)
			return set(vm, dest, v)
		}
		if vm.trace != nil {
			pend := UNIT
			trace_effect(vm, op_effect(op), op, args, &pend, `,"pending":true`)
		}
		// nothing to read yet: this fiber waits on the poller; the others run
		kept := make([]Val, len(args), runtime.heap_allocator())
		copy(kept, args)
		append(&s.io_waits, Io_Wait{fiber = s.current, fd = fd, op = op, args = kept, writing = waits_writable(op, args)})
		s.current.wait_io = true
		return suspend(vm, .Waiting)
	case "evalCall":
		if native.eval_call == nil do return set(vm, dest, ctor_val(vm, "Result.Err", ctor_val(vm, "EvalError.EvalFailed", vstr("this host does not provide Eval"))))
		out, failure, msg := native.eval_call(int(args[0].i), as_str(args[1]), as_str(args[2]))
		switch failure {
		case 0: return set(vm, dest, ctor_val(vm, "Result.Ok", vstr(out)))
		case 1: return set(vm, dest, ctor_val(vm, "Result.Err", ctor_val(vm, "EvalError.NoSuchFunction", vstr(msg))))
		case 2: return set(vm, dest, ctor_val(vm, "Result.Err", ctor_val(vm, "EvalError.BadArguments", vstr(msg))))
		}
		return set(vm, dest, ctor_val(vm, "Result.Err", ctor_val(vm, "EvalError.EvalFailed", vstr(msg))))
	case "fileRead", "fileReadLine", "fileWrite", "stdinRead", "stdinReadLine":
		if op != "stdinRead" && op != "stdinReadLine" do fs_barrier(vm)
		// using a held handle (spec §20.2): authority comes from the handle, but the I/O is
		// recorded and replayed like the effect that opened it
		eff := "Fs"
		nop := op
		if op == "stdinRead" do eff, nop = "Stdin", "read"
		if op == "stdinReadLine" do eff, nop = "Stdin", "readLine"
		v, ok := native_op(vm, eff, nop, args)
		if !ok do return false
		return set(vm, dest, v)
	case "join":
		if args[0].tag != .Fiber {type_fault(vm); return false} // a forged image (register 149)
		fb := (^Fiber)(args[0].p)
		switch fb.state {
		case .Done:
			return set(vm, dest, fb.result)
		case .Cancelled, .Failed:
			fail(vm, "Z0914", "joined fiber %d, which %s", fb.id, fb.state == .Failed ? "failed (its scope re-raised the failure)" : "was cancelled")
			return false
		case .New, .Ready, .Running, .Waiting:
		}
		if fb == s.current {
			fail(vm, "Z0915", "deadlock: a fiber joined itself")
			return false
		}
		append(&fb.waiters, s.current)
		s.current.wait_fiber = fb
		return suspend(vm, .Waiting)
	case "yield":
		cur := s.current
		ok := suspend_then(vm, cur)
		return ok
	case "sleepMs":
		cur := s.current
		cur.wake_at = s.clock + max(args[0].i, 0)
		append(&s.timers, cur)
		return suspend(vm, .Waiting)
	case "now":
		return set(vm, dest, vint(s.clock))
	case "cancel":
		if args[0].tag != .Fiber {type_fault(vm); return false} // a forged image (register 149)
		fb := (^Fiber)(args[0].p)
		if ended(fb) do return set(vm, dest, UNIT)
		if fb == s.current {
			// self-cancellation ends the fiber now
			run_cleanups_above(vm, root_index(vm))
			resize(&vm.frames, root_index(vm))
			cancel_fiber(vm, fb)
			done, _ := dispatch(vm)
			return !done && vm.defect == nil
		}
		cancel_fiber(vm, fb)
		return set(vm, dest, UNIT)
	case "status":
		if args[0].tag != .Fiber {type_fault(vm); return false} // a forged image (register 149)
		return set(vm, dest, vstr(fiber_status((^Fiber)(args[0].p))))
	case "channel", "channelBounded":
		ch := gc_new(Chan_O, .Chan)
		ch.items = make([dynamic]Val, runtime.heap_allocator())
		ch.waiters = make([dynamic]^Fiber, runtime.heap_allocator())
		ch.senders = make([dynamic]^Fiber, runtime.heap_allocator())
		if op == "channelBounded" {
			if args[0].i < 0 {fail(vm, "Z0930", "a bounded channel holds 0 or more items, not %d", args[0].i); return false}
			ch.cap = int(args[0].i)
			ch.rendezvous = ch.cap == 0
		}
		return set(vm, dest, vptr(.Chan, ch))
	case "send":
		if args[0].tag != .Chan {type_fault(vm); return false} // a forged image (register 149)
		ch := (^Chan_O)(args[0].p)
		if ch.closed {fail(vm, "Z0925", "send on a closed channel"); return false}
		for len(ch.waiters) > 0 && ch.waiters[0].state != .Waiting do ordered_remove(&ch.waiters, 0)
		if len(ch.waiters) > 0 {
			w := ch.waiters[0]
			ordered_remove(&ch.waiters, 0)
			make_ready(vm, w, w.wait_next ? ctor_val(vm, "Option.Some", args[1]) : args[1])
			w.wait_next = false
		} else if ch.rendezvous || (ch.cap > 0 && len(ch.items) - ch.head >= ch.cap) {
			// full (a rendezvous channel always is): wait until a receiver makes room or, for a
			// rendezvous, takes the item itself (backpressure)
			s.current.send_val = args[1]
			append(&ch.senders, s.current)
			s.current.wait_chan = ch
			return suspend(vm, .Waiting)
		} else {
			append(&ch.items, args[1])
		}
		return set(vm, dest, UNIT)
	case "receive", "chanNext":
		if args[0].tag != .Chan {type_fault(vm); return false} // a forged image (register 149)
		ch := (^Chan_O)(args[0].p)
		if ch.head < len(ch.items) {
			v := ch.items[ch.head]
			ch.head += 1
			if ch.head == len(ch.items) {
				clear(&ch.items)
				ch.head = 0
			}
			// room for one blocked sender
			for len(ch.senders) > 0 {
				sd := ch.senders[0]
				ordered_remove(&ch.senders, 0)
				if sd.state != .Waiting do continue
				append(&ch.items, sd.send_val)
				sd.send_val = UNIT
				make_ready(vm, sd, UNIT)
				break
			}
			return set(vm, dest, op == "chanNext" ? ctor_val(vm, "Option.Some", v) : v)
		}
		if ch.rendezvous {
			// the item comes straight from a waiting sender, which goes on
			for len(ch.senders) > 0 {
				sd := ch.senders[0]
				ordered_remove(&ch.senders, 0)
				if sd.state != .Waiting do continue
				v := sd.send_val
				sd.send_val = UNIT
				make_ready(vm, sd, UNIT)
				return set(vm, dest, op == "chanNext" ? ctor_val(vm, "Option.Some", v) : v)
			}
		}
		if ch.closed {
			if op == "chanNext" do return set(vm, dest, ctor_val(vm, "Option.None"))
			fail(vm, "Z0929", "receive on a closed, empty channel")
			return false
		}
		append(&ch.waiters, s.current)
		s.current.wait_chan = ch
		s.current.wait_next = op == "chanNext"
		return suspend(vm, .Waiting)
	case "chanClose":
		if args[0].tag != .Chan {type_fault(vm); return false} // a forged image (register 149)
		ch := (^Chan_O)(args[0].p)
		if !ch.closed {
			ch.closed = true
			for w in ch.waiters {
				if w.state != .Waiting do continue
				if w.wait_next {
					w.wait_next = false
					make_ready(vm, w, ctor_val(vm, "Option.None"))
				} else {
					w.pending = "the channel this fiber was receiving from was closed"
					w.pending_code = "Z0929"
					make_ready(vm, w, UNIT)
				}
			}
			clear(&ch.waiters)
			for sd in ch.senders {
				if sd.state != .Waiting do continue
				sd.pending = "the channel this fiber was sending to was closed"
				sd.pending_code = "Z0925"
				sd.send_val = UNIT
				make_ready(vm, sd, UNIT)
			}
			clear(&ch.senders)
		}
		return set(vm, dest, UNIT)
	case "open":
		sc := gc_new(Scope_O, .Scope)
		sc.children = make([dynamic]^Fiber, runtime.heap_allocator())
		sc.owner = s.current
		slot: int
		if n := len(s.free_scopes); n > 0 {
			slot = pop(&s.free_scopes)
			s.scopes[slot] = sc
		} else {
			slot = len(s.scopes)
			append(&s.scopes, sc)
			append(&s.scope_gen, 0)
		}
		sc.id = i64(slot) | i64(s.scope_gen[slot]) << 32
		if s.current != nil do append(&s.current.scopes, sc)
		return set(vm, dest, vint(sc.id))
	case "guard":
		sc := scope_arg(vm, args[0])
		if sc != nil {
			sc.guard_caps = caps
			sc.guard = lookup_cap(caps, "Fail")
		}
		return set(vm, dest, UNIT)
	case "abandon":
		// a supervised fiber failed: first failure wins; cancel its siblings, interrupt the owner
		sc := scope_arg(vm, args[0])
		cur := s.current
		if sc != nil && !sc.failed {
			sc.failed = true
			sc.error = args[1]
			cancel_scope(vm, sc, cur)
			interrupt_owner(vm, sc)
		}
		run_cleanups_above(vm, root_index(vm))
		resize(&vm.frames, root_index(vm))
		cancel_fiber(vm, cur, .Failed)
		done, _ := dispatch(vm)
		return !done && vm.defect == nil
	case "fault":
		// the owner reached the scope's `Fail` clause: cancel everything, report the first failure
		sc := scope_arg(vm, args[0])
		if sc == nil do return set(vm, dest, args[1])
		if !sc.failed {
			sc.failed = true
			sc.error = args[1]
		}
		cancel_scope(vm, sc)
		return set(vm, dest, sc.error)
	case "close":
		sc := scope_arg(vm, args[0])
		if sc == nil || scope_finished(sc) {
			if sc != nil do release_scope(vm, sc)
			return set(vm, dest, UNIT)
		}
		sc.waiter = s.current
		s.current.wait_scope = sc
		return suspend(vm, .Waiting)
	}
	fail(vm, "Z0911", "internal: unknown Async operation `%s`", op)
	return false
}

// yield: the current fiber goes to the back of the queue.
@(private)
suspend_then :: proc(vm: ^VM, fb: ^Fiber) -> bool {
	s := &vm.sched
	if vm.run_depth > 1 {
		fail(vm, "Z0918", "a cleanup or an instance tried to wait (`Async`); they must run to completion")
		return false
	}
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
	Budget = 2, // the instruction budget ran out with work left: call again when convenient
	Defect = 3,
}

// Stops the running fiber between two instructions (the host's budget is spent): it goes back
// to the front of the queue, so the next step continues it before anything else, and the
// schedule is the one an unbudgeted run would have had.
preempt :: proc(vm: ^VM) -> bool {
	s := &vm.sched
	fb := s.current
	r := root_index(vm)
	if fb == nil || r < 0 do return false
	k := capture(vm, r)
	k.serial = max(u64) // one-shot: environments are shared, never copied
	k.preempted = true
	fb.cont = k
	resize(&vm.frames, r)
	fb.state = .Ready
	fb.resume_val = UNIT
	inject_at(&s.queue, 0, fb)
	s.current = nil
	vm.preempted = true
	return true
}

// Runs fibers for about `budget` instructions (zl_step_budget): like host_step, but returns
// .Budget when the budget is spent with work left. `budget` < 0 runs until idle.
host_step_budget :: proc(vm: ^VM, budget: i64) -> Step_Status {
	if budget < 0 do return host_step(vm)
	saved_fuel := vm.fuel
	if vm.fuel < 0 do vm.fuel = max(i64) // the counter runs only when fuel is set
	vm.slice_end = vm.steps + max(budget, 1)
	vm.preempted = false
	st := host_step(vm)
	vm.slice_end = -1
	vm.fuel = saved_fuel
	if vm.preempted && st != .Defect {
		vm.preempted = false
		return .Budget
	}
	return st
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
	if s.idle || len(s.timers) > 0 || len(s.io_waits) > 0 do return .Idle
	return .Done
}

// Milliseconds until the earliest timer, 0 if work is runnable, -1 if nothing is pending.
host_next_deadline :: proc(vm: ^VM) -> i64 {
	s := &vm.sched
	if len(s.queue) > 0 do return 0
	// waits on descriptors wake the host through zl_wait_handle; only a wait without one (a
	// child's exit where there is no pidfd), or a platform without a handle, needs a timed look
	needs_look := false
	if len(s.io_waits) > 0 {
		if native.poller_fd(s.poller) < 0 do needs_look = true
		for w in s.io_waits do if w.fd < 0 do needs_look = true
	}
	if len(s.timers) == 0 do return needs_look ? 10 : -1
	now := i64(time.duration_milliseconds(time.tick_since(s.start)))
	best := s.timers[0].wake_at
	for t in s.timers do best = min(best, t.wake_at)
	wait := max(best - now, 0)
	return needs_look ? min(wait, 10) : wait
}

// ---------------------------------------------------------------- child processes and the poller

// One attempt at a held-child operation: done with a value, or blocked on `fd` (-1: retry
// after a short wait).
child_attempt :: proc(vm: ^VM, op: string, args: []Val, retry := false) -> (v: Val, done: bool, fd: int) {
	id := int(args[0].i)
	switch op {
	case "signalNext":
		k := native.take_delivered(id) // args[0] is the mask here
		if k < 0 do return UNIT, false, native.signal_fd()
		return vint(i64(k)), true, -1
	case "watchNext":
		ev, st, wfd := native.watch_next(id, context.temp_allocator)
		switch st {
		case .Got:          return ctor_val(vm, "Option.Some", ctor_val(vm, "WatchData.WatchData", vstr(ev.name), vint(i64(ev.kind)))), true, -1
		case .Eof, .Closed: return ctor_val(vm, "Option.None"), true, -1
		case .Would_Block:  return UNIT, false, wfd
		}
	case "netFinishConnect":
		st, wfd, err, msg := native.net_connect_finish(id)
		switch st {
		case .Got, .Eof:   return ctor_val(vm, "Result.Ok", UNIT), true, -1
		case .Would_Block: return UNIT, false, wfd
		case .Closed:      return ctor_val(vm, "Result.Err", net_error_val(vm, err, msg)), true, -1
		}
	case "netAccept":
		conn, st, wfd := native.net_accept(id)
		if st == .Would_Block do return UNIT, false, wfd
		return vint(i64(conn)), true, -1
	case "netAlpn":
		return vstr(native.net_alpn(id)), true, -1
	case "netPeerCert":
		subject, issuer, pem, ok := native.net_peer_certificate(id, context.temp_allocator)
		if !ok do return ctor_val(vm, "Option.None"), true, -1
		return ctor_val(vm, "Option.Some", ctor_val(vm, "PeerCertData.PeerCertData", vstr(subject), vstr(issuer), vstr(pem))), true, -1
	case "netTls":
		st, wfd, msg := native.net_tls_step(id, as_str(args[1]), tls_config(args[2]))
		switch st {
		case .Got, .Eof:   return ctor_val(vm, "Result.Ok", UNIT), true, -1
		case .Would_Block: return UNIT, false, wfd
		case .Closed:      return ctor_val(vm, "Result.Err", ctor_val(vm, "NetError.TlsFailed", vstr(fmt.tprintf("%s: %s", as_str(args[1]), msg)))), true, -1
		}
	case "netTlsAccept":
		st, wfd, msg := native.net_tls_accept_step(id)
		switch st {
		case .Got, .Eof:   return ctor_val(vm, "Result.Ok", UNIT), true, -1
		case .Would_Block: return UNIT, false, wfd
		case .Closed:      return ctor_val(vm, "Result.Err", ctor_val(vm, "NetError.TlsFailed", vstr(fmt.tprintf("TLS handshake: %s", msg)))), true, -1
		}
	case "netLocalPort":
		return vint(i64(native.net_local_port(id))), true, -1
	case "sockReadLine":
		line, st, wfd := native.sock_read_line(id, context.temp_allocator)
		switch st {
		case .Got:          return ctor_val(vm, "Option.Some", vstr(line)), true, -1
		case .Eof, .Closed: return ctor_val(vm, "Option.None"), true, -1
		case .Would_Block:  return UNIT, false, wfd
		}
	case "sockRead", "sockReadExact":
		data: string
		st: native.Io_Status
		wfd: int
		if op == "sockRead" do data, st, wfd = native.sock_read(id, int(max(args[1].i, 1)), context.temp_allocator)
		else do data, st, wfd = native.sock_read_exact(id, int(max(args[1].i, 0)), context.temp_allocator)
		switch st {
		case .Got:          return ctor_val(vm, "Option.Some", ctor_val(vm, "Bytes.BytesData", vstr(data))), true, -1
		case .Eof, .Closed: return ctor_val(vm, "Option.None"), true, -1
		case .Would_Block:  return UNIT, false, wfd
		}
	case "sockWrite":
		msg, st, wfd := native.sock_write(id, as_str(as_ctor(args[1]).args[0]), !retry)
		if st == .Would_Block do return UNIT, false, wfd
		if st == .Closed do return ctor_val(vm, "Result.Err", ctor_val(vm, "IoError.IoFailed", vstr(msg))), true, -1
		return ctor_val(vm, "Result.Ok", UNIT), true, -1
	case "sockShutdown":
		native.sock_shutdown_write(id)
		return UNIT, true, -1
	case "sockSendTo":
		st, wfd, msg := native.udp_send_to(id, as_str(args[1]), int(args[2].i), as_str(as_ctor(args[3]).args[0]))
		if st == .Would_Block do return UNIT, false, wfd
		if st == .Closed do return ctor_val(vm, "Result.Err", ctor_val(vm, "IoError.IoFailed", vstr(msg))), true, -1
		return ctor_val(vm, "Result.Ok", UNIT), true, -1
	case "sockReceiveFrom":
		data, host, port, st, wfd, msg := native.udp_recv_from(id, int(args[1].i), context.temp_allocator)
		if st == .Would_Block do return UNIT, false, wfd
		if st == .Closed do return ctor_val(vm, "Result.Err", ctor_val(vm, "IoError.IoFailed", vstr(msg))), true, -1
		return ctor_val(vm, "Result.Ok", ctor_val(vm, "UdpData.UdpData", ctor_val(vm, "Bytes.BytesData", vstr(data)), vstr(host), vint(i64(port)))), true, -1
	case "childReadLine":
		line, st, wfd := native.child_read_line(id, int(args[1].i), context.temp_allocator)
		switch st {
		case .Got:         return ctor_val(vm, "Option.Some", vstr(line)), true, -1
		case .Eof, .Closed: return ctor_val(vm, "Option.None"), true, -1
		case .Would_Block: return UNIT, false, wfd
		}
	case "childRead":
		data, st, wfd := native.child_read(id, int(args[1].i), int(max(args[2].i, 1)), context.temp_allocator)
		switch st {
		case .Got:         return ctor_val(vm, "Option.Some", ctor_val(vm, "Bytes.BytesData", vstr(data))), true, -1
		case .Eof, .Closed: return ctor_val(vm, "Option.None"), true, -1
		case .Would_Block: return UNIT, false, wfd
		}
	case "childWrite":
		msg, st, wfd := native.child_write(id, as_str(as_ctor(args[1]).args[0]), !retry)
		if st == .Would_Block do return UNIT, false, wfd
		if st == .Closed do return ctor_val(vm, "Result.Err", ctor_val(vm, "IoError.IoFailed", vstr(msg != "" ? msg : "the child's stdin is closed"))), true, -1
		return ctor_val(vm, "Result.Ok", UNIT), true, -1
	case "childCloseStdin":
		native.child_close_stdin(id)
		return UNIT, true, -1
	case "childKill":
		native.child_kill(id)
		return UNIT, true, -1
	case "childWait":
		code, st, wfd := native.child_try_wait(id)
		if st == .Would_Block do return UNIT, false, wfd
		return vint(i64(code)), true, -1
	}
	return UNIT, true, -1
}

// A fiber suspended until a descriptor is readable (or, with fd -1, until the next poll).
Io_Wait :: struct {
	fiber:   ^Fiber,
	fd:      int,
	op:      string,
	args:    []Val,
	writing: bool, // waits for fd to be writable (else readable)
	host:    ^Inst,  // a host operation that answered `ZL_WAIT` (register 157), and its effect
	effect:  string,
}

// One call of a host-implemented operation.
call_host_op :: proc(vm: ^VM, inst: ^Inst, op: string, args: []Val) -> Host_Value {
	hargs := make([]Host_Value, len(args), context.temp_allocator)
	for a, i in args do hargs[i] = to_host_vm(vm, a)
	return inst.host(inst.host_ctx, strings.clone_to_cstring(op, context.temp_allocator), raw_data(hargs), i32(len(args)))
}

// A host operation that is not ready: the fiber waits on its descriptor (register 157).
host_wait :: proc(vm: ^VM, inst: ^Inst, effect, op: string, args: []Val, r: Host_Value) -> bool {
	s := &vm.sched
	if s.current == nil {
		fail(vm, "Z0918", "`%s.%s` waits on a descriptor, which only a fiber can do", effect, op)
		return false
	}
	kept := make([]Val, len(args), runtime.heap_allocator())
	copy(kept, args)
	append(&s.io_waits, Io_Wait{fiber = s.current, fd = int(r.i), op = strings.clone(op, runtime.heap_allocator()), args = kept, writing = r.ref == 1, host = inst, effect = effect})
	s.current.wait_io = true
	return suspend(vm, .Waiting)
}

// Called when nothing is runnable and fibers wait on I/O: blocks until some descriptor is
// ready, then retries those operations. Returns false when there was nothing to wait on.
poll_io :: proc(vm: ^VM, timeout_ms: int) -> bool {
	s := &vm.sched
	if len(s.io_waits) == 0 do return false
	fds := make([dynamic]int, context.temp_allocator)
	writing := make([dynamic]bool, context.temp_allocator)
	timed := false
	for w in s.io_waits {
		if w.fd >= 0 {
			append(&fds, w.fd)
			append(&writing, w.writing)
		} else do timed = true
	}
	timeout := timeout_ms
	if timed do timeout = timeout < 0 ? 20 : min(timeout, 20) // an exit without a pidfd: look again soon
	if s.poller == nil do s.poller = native.poller_new()
	ready := native.poller_wait(s.poller, fds[:], writing[:], timeout)
	if native.signal_received() != 0 do return true // the dispatcher handles it
	s.poll_round += 1
	if s.real_time do s.clock = max(s.clock, elapsed_ms(s)) // what resumes sees the time it resumed
	k := 0
	i := 0
	for i < len(s.io_waits) {
		w := s.io_waits[i]
		is_ready := w.fd < 0
		if w.fd >= 0 {
			is_ready = ready[k]
			k += 1
		}
		if w.fiber.state != .Waiting {
			delete(w.args, runtime.heap_allocator())
			ordered_remove(&s.io_waits, i)
			continue
		}
		if is_ready && w.host != nil {
			r := call_host_op(vm, w.host, w.op, w.args)
			if r.tag == .Wait {
				s.io_waits[i].fd = int(r.i)
				s.io_waits[i].writing = r.ref == 1
				i += 1
				continue
			}
			v := from_host_vm(vm, r)
			trace_effect(vm, w.effect, w.op, w.args, &v, fmt.tprintf(`,"resumed":true,"batch":%d`, s.poll_round))
			delete(w.args, runtime.heap_allocator())
			ordered_remove(&s.io_waits, i)
			w.fiber.wait_io = false
			make_ready(vm, w.fiber, v)
			continue
		}
		if is_ready {
			v, done, fd := child_attempt(vm, w.op, w.args, true)
			if done {
				trace_effect(vm, op_effect(w.op), w.op, w.args, &v, fmt.tprintf(`,"resumed":true,"batch":%d`, s.poll_round))
				delete(w.args, runtime.heap_allocator())
				ordered_remove(&s.io_waits, i)
				w.fiber.wait_io = false
				make_ready(vm, w.fiber, v)
				continue
			}
			s.io_waits[i].fd = fd
			s.io_waits[i].writing = waits_writable(w.op, w.args)
		}
		i += 1
	}
	return true
}

// Milliseconds of wall-clock time since the scheduler started.
elapsed_ms :: proc(s: ^Sched) -> i64 {
	return i64(time.duration_milliseconds(time.tick_since(s.start)))
}

// SIGINT/SIGTERM while every fiber waits (spec §20.1): one waiting fiber exits from where it
// waits (an I/O waiter, else a sleeper), so the program unwinds with every cleanup.
signal_waiter :: proc(vm: ^VM, sig: int) {
	s := &vm.sched
	victim: ^Fiber
	if len(s.io_waits) > 0 do victim = s.io_waits[0].fiber
	else if len(s.timers) > 0 do victim = s.timers[0]
	if victim == nil do return
	unhook(vm, victim)
	victim.pending = fmt.aprintf("%d", native.signal_status(sig))
	victim.pending_code = EXIT
	make_ready(vm, victim, UNIT)
}

// An Io_Wait under replay: no descriptor; the recording says when it completes.
REPLAY_FD :: -2

// Reproduces one recorded scheduling event: a timer firing, or a poll round's completions
// (all of them, as they were made ready together). False on divergence (a defect is set).
replay_sched_event :: proc(vm: ^VM, first: ^Replay_Event) -> bool {
	s := &vm.sched
	if first.effect == "Async" && first.op == "wake" {
		id := first.args[0]
		for t, i in s.timers {
			if fmt.tprint(t.id) == id {
				ordered_remove(&s.timers, i)
				if c, ok := decode_val(vm, first.result); ok && c.tag == .Int do s.clock = c.i
				vm.replay_pos += 1
				make_ready(vm, t, UNIT)
				return true
			}
		}
		vm.defect = Defect{code = "Z0919", message = fmt.aprintf("replay diverged at trace line %d: the recording wakes fiber %s, which is not sleeping in this run", first.line, id)}
		return false
	}
	batch := first.batch
	for vm.replay_pos < len(vm.replay) {
		ev := &vm.replay[vm.replay_pos]
		if !ev.resumed || ev.batch != batch do break
		found := -1
		for w, i in s.io_waits {
			if w.op != ev.op || len(w.args) != len(ev.args) do continue
			same := true
			for a, k in w.args do if show(a) != ev.args[k] do same = false
			if same {
				found = i
				break
			}
		}
		if found < 0 {
			vm.defect = Defect{code = "Z0919", message = fmt.aprintf("replay diverged at trace line %d: the recording resumes `%s.%s`, which no fiber waits on in this run", ev.line, ev.effect, ev.op)}
			return false
		}
		w := s.io_waits[found]
		v, ok := decode_val(vm, ev.result)
		if !ok {
			vm.defect = Defect{code = "Z0919", message = fmt.aprintf("replay: trace line %d has a result this program can't hold", ev.line)}
			return false
		}
		if ev.t > s.clock do s.clock = ev.t
		vm.replay_pos += 1
		ordered_remove(&s.io_waits, found)
		delete(w.args, runtime.heap_allocator())
		w.fiber.wait_io = false
		make_ready(vm, w.fiber, v)
	}
	return true
}

// The effect a waiting operation is recorded under: what the program was granted to do it.
op_effect :: proc(op: string) -> string {
	if op == "signalNext" do return "Signal"
	if op == "watchNext" do return "Fs"
	if op[0] == 'n' || op[0] == 's' do return "Net" // net…, sock…
	return "Process"
}

// Whether an operation that would block waits for its descriptor to be writable (else
// readable). A socket knows (TLS may need to send while reading); a child's stdin is written.
waits_writable :: proc(op: string, args: []Val) -> bool {
	if op[0] == 'n' || op[0] == 's' do return op != "signalNext" && native.sock_waits_writable(int(args[0].i))
	return op == "childWrite"
}

// The descriptor an embedding host waits on (spec §12.3): readable when a fiber waiting on I/O
// can go on. -1 where the platform has none. Registrations are brought up to date first.
host_wait_handle :: proc(vm: ^VM) -> int {
	s := &vm.sched
	if s.poller == nil do s.poller = native.poller_new()
	fds := make([dynamic]int, context.temp_allocator)
	writing := make([dynamic]bool, context.temp_allocator)
	for w in s.io_waits {
		if w.fd >= 0 {
			append(&fds, w.fd)
			append(&writing, w.writing)
		}
	}
	native.poller_wait(s.poller, fds[:], writing[:], 0) // level-triggered: looking consumes nothing
	return native.poller_fd(s.poller)
}

// ---------------------------------------------------------------- regular files on the helper pool

// The file operations that move data, which can take long on a slow or remote disk.
fs_offloadable :: proc(op: string) -> bool {
	switch op {
	case "tryRead", "tryReadBytes", "tryWrite", "tryWriteBytes", "tryAppend", "tryCopy": return true
	}
	return false
}

// Whether a file operation goes to the helper pool: only when another fiber is ready to use the
// time, from a fiber's own code (not a nested run such as a cleanup). The decision depends on
// the schedule alone, so a replay makes the same one.
fs_should_offload :: proc(vm: ^VM) -> bool {
	s := &vm.sched
	return s.current != nil && vm.run_depth <= 1 && len(s.queue) > 0 && root_index(vm) >= 0
}

// Starts `Fs.op(args)` on a helper thread and requeues the fiber as if it had yielded: the
// fibers ready now run, and this one continues on its next turn with the result (fs_finish).
fs_offload :: proc(vm: ^VM, op: string, args: []Val) -> bool {
	fb := vm.sched.current
	fb.file_op = op
	fb.file_args = make([]Val, len(args), runtime.heap_allocator())
	copy(fb.file_args, args)
	if !vm.replaying {
		path := as_str(args[0])
		switch op {
		case "tryRead":       fb.file_job = native.file_job_start(.Read, path, group = &vm.sched.file_group)
		case "tryReadBytes":  fb.file_job = native.file_job_start(.Read_Bytes, path, group = &vm.sched.file_group)
		case "tryWrite":      fb.file_job = native.file_job_start(.Write, path, data = as_str(args[1]), group = &vm.sched.file_group)
		case "tryWriteBytes": fb.file_job = native.file_job_start(.Write_Bytes, path, data = as_str(as_ctor(args[1]).args[0]), group = &vm.sched.file_group)
		case "tryAppend":     fb.file_job = native.file_job_start(.Append, path, data = as_str(args[1]), group = &vm.sched.file_group)
		case "tryCopy":       fb.file_job = native.file_job_start(.Copy, path, as_str(args[1]), group = &vm.sched.file_group)
		}
	}
	return suspend_then(vm, fb)
}

// The result of a fiber's file operation, recorded like the synchronous operation's.
fs_finish :: proc(vm: ^VM, fb: ^Fiber) -> (v: Val, ok: bool) {
	op, args := fb.file_op, fb.file_args
	defer {
		delete(fb.file_args, runtime.heap_allocator())
		fb.file_op, fb.file_args, fb.file_job = "", nil, nil
	}
	if vm.replaying do return replay_next(vm, "Fs", op, args)
	job := fb.file_job
	native.file_job_wait(job)
	defer native.file_job_free(job)
	path := as_str(args[0])
	switch job.op {
	case .Read:
		v = job.err != nil ? ctor_val(vm, "Result.Err", io_error(vm, job.err, path)) : ctor_val(vm, "Result.Ok", vstr(job.data))
	case .Read_Bytes:
		v = job.err != nil ? ctor_val(vm, "Result.Err", io_error(vm, job.err, path)) : ctor_val(vm, "Result.Ok", ctor_val(vm, "Bytes.BytesData", vstr(job.data)))
	case .Write, .Write_Bytes:
		v = job.err != nil ? ctor_val(vm, "Result.Err", io_error(vm, job.err, path)) : ctor_val(vm, "Result.Ok", UNIT)
	case .Append, .Copy:
		v = unit_result(vm, job.fs_err, job.fs_msg, path)
	}
	trace_effect(vm, "Fs", op, args, &v)
	return v, true
}

// A cancelled fiber's file operation: its helper finishes it and frees it.
fs_drop :: proc(fb: ^Fiber) {
	if fb.file_op == "" do return
	if fb.file_job != nil do native.file_job_abandon(fb.file_job)
	delete(fb.file_args, runtime.heap_allocator())
	fb.file_op, fb.file_args, fb.file_job = "", nil, nil
}

// File operations happen in program order: before the filesystem is touched again (by any `Fs`
// or `Process` operation, or a file handle), the jobs in flight finish. A helper only overlaps
// a file operation with other fibers' computation and network I/O, never with other file
// operations, so what a read sees doesn't depend on the disk's speed.
fs_barrier :: proc(vm: ^VM) {
	sync.wait_group_wait(&vm.sched.file_group)
}
