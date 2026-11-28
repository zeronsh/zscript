package t0

import "../diag"
import "../native"
import "../syntax"
import "core:fmt"
import "core:time"

// Fibers for the reference evaluator, with exactly the VM's semantics (zvm/sched.odin):
// deterministic FIFO scheduling, a virtual clock, structured scopes, unbounded channels.
// A suspended fiber is its frozen frame list, resumed one-shot (environments are shared).

Fiber_State :: enum u8 {
	New,
	Ready,
	Running,
	Waiting,
	Done,
	Cancelled,
	Failed,
}

Fiber_T :: struct {
	id:         int,
	body:       Value,
	cont:       ^Cont_V,
	state:      Fiber_State,
	result:     Value,
	resume_val: Value,
	waiters:    [dynamic]^Fiber_T,
	wake_at:    i64,
	scopes:     [dynamic]^Scope_T,
	scope:      ^Scope_T,
	is_main:    bool,
	pending:    string,
	blocked_at: diag.Span,
	interrupt:  ^Scope_T,
	wait_chan:  ^Chan_T,
	wait_fiber: ^Fiber_T,
	wait_scope: ^Scope_T,
	wait_next:  bool,
	wait_io:    bool,
	send_val:   Value,
	pending_code: string,
	parent:     ^Fiber_T, // the fiber that spawned this one (stack traces cross fibers)
	spawn_span: diag.Span,
	spawn_file: int
}

// A supervision scope (spec §6.2); see zvm/sched.odin for the protocol.
Scope_T :: struct {
	children:   [dynamic]^Fiber_T,
	waiter:     ^Fiber_T,
	owner:      ^Fiber_T,
	guard_caps: ^Caps,
	guard:      ^Instance,
	guard_expr: ^syntax.Expr,
	error:      Value,
	failed:     bool,
	closed:     bool,
	id:         i64,
}

Chan_T :: struct {
	items:   [dynamic]Value,
	head:    int,
	waiters: [dynamic]^Fiber_T,
	senders: [dynamic]^Fiber_T,
	cap:     int,
	closed:  bool,
	rendezvous: bool, // `Channel.bounded(0)`: a send waits until a receiver takes it
}

Sched :: struct {
	current:     ^Fiber_T,
	main:        ^Fiber_T,
	queue:       [dynamic]^Fiber_T,
	timers:      [dynamic]^Fiber_T,
	live:        [dynamic]^Fiber_T,
	scopes:      [dynamic]^Scope_T,
	scope_gen:   [dynamic]u32,
	free_scopes: [dynamic]int,
	clock:       i64,
	next_id:     int,
	main_result: Value,
	io_waits:    [dynamic]Io_Wait, // fibers waiting on descriptors (child pipes, exits)
	real_time:   bool,             // timers wait for the wall clock (`zl run`); else virtual
	start:       time.Tick,
	started:     bool,
}

@(private)
new_fiber :: proc(m: ^Machine, body: Value) -> ^Fiber_T {
	fb := new(Fiber_T)
	fb^ = Fiber_T{id = m.sched.next_id, body = body, parent = m.sched.current, spawn_span = m.spawn_span, spawn_file = m.cur_file}
	if m.cur_file == 0 && m.cur_env != nil {
		// spawned from inside the prelude (`Async.spawn`): record the program's call instead
		for e := m.cur_env; e != nil; {
			fe := e
			for fe != nil && fe.caller == nil do fe = fe.parent
			if fe == nil do break
			if fe.caller.file != 0 {
				fb.spawn_span = fe.call_span
				fb.spawn_file = fe.caller.file
				break
			}
			e = fe.caller
		}
	}
	m.sched.next_id += 1
	append(&m.sched.live, fb)
	return fb
}

// Evaluates `e` as the main fiber; returns when every fiber has finished.
run_main_fiber :: proc(m: ^Machine, e: ^syntax.Expr, env: ^Env) -> (Value, bool) {
	fb := new_fiber(m, nil)
	fb.is_main = true
	fb.state = .Running
	m.sched.start, m.sched.started = time.tick_now(), true
	m.sched.main = fb
	m.sched.current = fb
	root := push(nil, Frame{kind = .Fiber_Root})
	v, ok := run(m, e, env, root)
	_ = v
	if !finalize_escaped(m) do ok = false
	if !ok do return nil, false
	return m.sched.main_result, true
}

// The end of the program: escaped continuations that nothing resumed give up their cleanups,
// newest capture first, each innermost first (zvm/vm.odin, register 147).
finalize_escaped :: proc(m: ^Machine) -> bool {
	d := m.defect
	m.defect = nil
	for len(m.escaped) > 0 {
		c := pop(&m.escaped)
		if c.resumed do continue
		c.resumed = true
		for &f in c.frames {
			if f.kind == .Cleanup && f.val != nil {
				cl := f.val
				f.val = nil
				run_cleanup_value(m, cl)
				if d == nil && m.defect != nil do d = m.defect
				m.defect = nil
			}
		}
	}
	m.defect = d
	return d == nil
}

// The bottom frame of a fiber received its result.
fiber_finished :: proc(m: ^Machine, st: ^State, v: Value) {
	s := &m.sched
	fb := s.current
	fb.state = .Done
	fb.result = v
	if fb.is_main do s.main_result = v
	for w in fb.waiters do make_ready(m, w, v)
	clear(&fb.waiters)
	remove_live(m, fb)
	wake_scope_waiter(m, fb.scope)
	dispatch(m, st)
}

@(private)
ended :: #force_inline proc(fb: ^Fiber_T) -> bool {
	return fb.state == .Done || fb.state == .Cancelled || fb.state == .Failed
}

@(private)
wake_scope_waiter :: proc(m: ^Machine, sc: ^Scope_T) {
	if sc == nil || sc.waiter == nil || !scope_finished(sc) do return
	w := sc.waiter
	sc.waiter = nil
	release_scope(m, sc)
	make_ready(m, w, Unit_V{})
}

@(private)
remove_fiber :: proc(list: ^[dynamic]^Fiber_T, fb: ^Fiber_T) {
	for x, i in list {
		if x == fb {
			ordered_remove(list, i)
			return
		}
	}
}

@(private)
cancel_fiber :: proc(m: ^Machine, fb: ^Fiber_T, state: Fiber_State = .Cancelled) {
	if ended(fb) do return
	unhook(m, fb)
	fb.state = state
	fb.interrupt = nil
	why := state == .Failed ? "failed (its scope re-raised the failure)" : "was cancelled"
	// its `ensure` cleanups run: the fiber's frames are left for good
	if c := fb.cont; c != nil {
		for &f in c.frames {
			if f.kind == .Cleanup && f.val != nil {
				cl := f.val
				f.val = nil
				run_cleanup_value(m, cl)
			}
		}
	}
	for w in fb.waiters {
		w.pending = fmt.aprintf("joined fiber %d, which %s", fb.id, why)
		make_ready(m, w, Unit_V{})
	}
	clear(&fb.waiters)
	fb.cont = nil
	remove_live(m, fb)
	for i := len(fb.scopes) - 1; i >= 0; i -= 1 do cancel_scope(m, fb.scopes[i])
	clear(&fb.scopes)
	wake_scope_waiter(m, fb.scope)
}

@(private)
cancel_scope :: proc(m: ^Machine, sc: ^Scope_T, except: ^Fiber_T = nil) {
	for ch in sc.children do if ch != except do cancel_fiber(m, ch)
	if except == nil {
		sc.waiter = nil
		release_scope(m, sc)
	}
}

@(private)
release_scope :: proc(m: ^Machine, sc: ^Scope_T) {
	if sc.closed do return
	sc.closed = true
	s := &m.sched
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

@(private)
unhook :: proc(m: ^Machine, fb: ^Fiber_T) {
	if ch := fb.wait_chan; ch != nil {
		remove_fiber(&ch.waiters, fb)
		remove_fiber(&ch.senders, fb)
	}
	if f := fb.wait_fiber; f != nil do remove_fiber(&f.waiters, fb)
	if sc := fb.wait_scope; sc != nil && sc.waiter == fb do sc.waiter = nil
	remove_fiber(&m.sched.timers, fb)
	remove_fiber(&m.sched.queue, fb)
	if fb.wait_io {
		for w, i in m.sched.io_waits {
			if w.fiber == fb {
				ordered_remove(&m.sched.io_waits, i)
				break
			}
		}
		fb.wait_io = false
	}
	fb.wait_chan, fb.wait_fiber, fb.wait_scope = nil, nil, nil
}

@(private)
interrupt_owner :: proc(m: ^Machine, sc: ^Scope_T) {
	o := sc.owner
	if o == nil || ended(o) || o == m.sched.current do return
	unhook(m, o)
	o.pending = ""
	o.interrupt = sc
	o.resume_val = Unit_V{}
	o.state = .Ready
	append(&m.sched.queue, o)
}

@(private)
scope_arg :: proc(m: ^Machine, v: Value) -> ^Scope_T {
	s := &m.sched
	id, ok := v.(i64)
	if !ok do return nil
	slot := int(id & 0xffff_ffff)
	gen := u32(id >> 32)
	if slot < 0 || slot >= len(s.scopes) || s.scope_gen[slot] != gen do return nil
	return s.scopes[slot]
}

// An abortive operation discards the frames from `k` up to (not including) `prompt`:
// supervision scopes whose `handle` is among them end, and their fibers are cancelled.
scopes_unwound :: proc(m: ^Machine, k: ^Frame, prompt: ^Frame) {
	cur := m.sched.current
	if cur == nil || len(cur.scopes) == 0 do return
	for i := len(cur.scopes) - 1; i >= 0; i -= 1 {
		if i >= len(cur.scopes) do continue
		sc := cur.scopes[i]
		if sc.guard == nil do continue
		for f := k; f != nil && f != prompt; f = f.next {
			if f.kind == .Prompt && f.inst == sc.guard {
				cancel_scope(m, sc)
				break
			}
		}
	}
}

@(private)
remove_live :: proc(m: ^Machine, fb: ^Fiber_T) {
	for x, i in m.sched.live {
		if x == fb {
			ordered_remove(&m.sched.live, i)
			return
		}
	}
}

@(private)
make_ready :: proc(m: ^Machine, fb: ^Fiber_T, v: Value) {
	if ended(fb) do return
	fb.wait_chan, fb.wait_fiber, fb.wait_scope = nil, nil, nil
	fb.resume_val = v
	fb.state = .Ready
	append(&m.sched.queue, fb)
}

@(private)
scope_finished :: proc(sc: ^Scope_T) -> bool {
	for ch in sc.children do if !ended(ch) do return false
	return true
}

// Switches the machine to the next runnable fiber, or ends the run when none is left.
@(private)
dispatch :: proc(m: ^Machine, st: ^State) {
	s := &m.sched
	for {
		if len(s.queue) > 0 {
			fb := s.queue[0]
			ordered_remove(&s.queue, 0)
			if fb.state != .Ready && fb.state != .New do continue
			start_fiber(m, st, fb)
			return
		}
		if len(s.timers) > 0 || len(s.io_waits) > 0 {
			// exactly the VM's protocol (zvm/sched.odin, `dispatch`)
			if sig := native.take_signal(); sig != 0 {
				signal_waiter(m, sig)
				continue
			}
			best := -1
			for t, i in s.timers do if best < 0 || t.wake_at < s.timers[best].wake_at do best = i
			if best >= 0 && s.timers[best].state != .Waiting {
				ordered_remove(&s.timers, best)
				continue
			}
			if s.real_time do s.clock = max(s.clock, elapsed_ms(s))
			due := best >= 0 && s.timers[best].wake_at <= s.clock
			if !due && best >= 0 && !s.real_time && len(s.io_waits) == 0 {
				s.clock = s.timers[best].wake_at
				due = true
			}
			if due {
				fb := s.timers[best]
				ordered_remove(&s.timers, best)
				make_ready(m, fb, Unit_V{})
				continue
			}
			timeout := best >= 0 ? int(s.timers[best].wake_at - s.clock) : -1
			t0 := time.tick_now()
			if len(s.io_waits) > 0 do poll_io(m, timeout)
			else if timeout > 0 do native.poll_readable(nil, timeout)
			if !s.real_time do s.clock += i64(time.duration_milliseconds(time.tick_since(t0)))
			continue
		}
		blocked := 0
		first: ^Fiber_T
		for fb in s.live {
			if fb.state == .Waiting {
				blocked += 1
				if first == nil do first = fb
			}
		}
		if blocked > 0 {
			fail(m, "Z0915", first.blocked_at, "deadlock: %d fiber(s) are waiting (on `join`, `receive` or a scope) and nothing can wake them; this one waits here", blocked)
			return
		}
		st.k = nil
		ret(st, s.main_result)
		return
	}
}

@(private)
start_fiber :: proc(m: ^Machine, st: ^State, fb: ^Fiber_T) {
	m.sched.current = fb
	fb.state = .Running
	if fb.pending != "" {
		// its frames are in fb.cont (cleanups run from there): the frames `st.k` still points
		// at belong to whatever ran last, and must not have their cleanups run a second time
		st.k = nil
		fail(m, fb.pending_code != "" ? fb.pending_code : "Z0914", fb.blocked_at, "%s", fb.pending)
		return
	}
	if fb.cont == nil {
		root := push(nil, Frame{kind = .Fiber_Root})
		apply_value(m, st, nil, fb.body, nil, m.globals, root)
		return
	}
	k := fb.cont
	fb.cont = nil
	if sc := fb.interrupt; sc != nil {
		// a supervised child failed: unwind this owner to its scope (see zvm/sched.odin)
		fb.interrupt = nil
		top := thaw(m, k, nil)
		args := make([]Value, 1)
		args[0] = sc.error
		perform_caps(m, st, sc.guard_expr, "Fail", "raise", args, sc.guard_caps, top)
		return
	}
	resume(m, st, k, fb.resume_val, nil)
}

// Freezes the running fiber (frames up to its root) and switches to another.
@(private)
suspend :: proc(m: ^Machine, st: ^State, k: ^Frame, state: Fiber_State, span: diag.Span) {
	fb := m.sched.current
	if m.run_depth > 1 {
		fail(m, "Z0918", span, "a cleanup or an instance tried to wait (`Async`); they must run to completion")
		return
	}
	root := k
	for root != nil && root.kind != .Fiber_Root do root = root.next
	if root == nil {
		fail(m, "Z0911", span, "internal: suspension outside a fiber")
		return
	}
	cont := capture(m, k, root)
	cont.serial = max(u64) // one-shot: share environments, never copy them
	fb.cont = cont
	fb.state = state
	fb.blocked_at = span
	if state == .Ready do append(&m.sched.queue, fb) // yield: back of the queue
	dispatch(m, st)
}

// Native handler of the root `Async` effect.
native_async :: proc(m: ^Machine, st: ^State, e: ^syntax.Expr, op: string, args: []Value, k: ^Frame, caps: ^Caps) {
	s := &m.sched
	m.spawn_span = e.span // a fiber started here records it
	done :: proc(st: ^State, k: ^Frame, v: Value) {
		st.k = k
		ret(st, v)
	}
	switch op {
	case "start":
		fb := new_fiber(m, args[0])
		fb.state = .New
		append(&s.queue, fb)
		done(st, k, fb)
	case "spawnIn":
		sc := scope_arg(m, args[0])
		if sc == nil || sc.failed {
			fail(m, "Z0916", e.span, "a fiber was started in a scope that has already finished (a `Spawn` capability outlived its `Async.scope`)")
			return
		}
		fb := new_fiber(m, args[1])
		fb.state = .New
		append(&sc.children, fb)
		fb.scope = sc
		append(&s.queue, fb)
		done(st, k, fb)
	case "childRead", "childReadLine", "childWrite", "childCloseStdin", "childWait", "childKill", "signalNext", "netFinishConnect", "netAccept", "netLocalPort", "sockRead", "sockReadLine", "sockReadExact", "sockWrite", "sockShutdown", "netTls", "netTlsAccept", "watchNext", "sockSendTo", "sockReceiveFrom", "netAlpn", "netPeerCert":
		v, ok, fd := child_attempt(m, op, args)
		if ok {
			done(st, k, v)
			return
		}
		append(&s.io_waits, Io_Wait{fiber = s.current, fd = fd, op = op, args = args, writing = waits_writable(op, args)})
		s.current.wait_io = true
		suspend(m, st, k, .Waiting, e.span)
	case "evalCall":
		if native.eval_call == nil {
			done(st, k, ctor("Result.Err", ctor("EvalError.EvalFailed", "this host does not provide Eval")))
			return
		}
		out, failure, msg := native.eval_call(int(args[0].(i64)), args[1].(string), args[2].(string))
		switch failure {
		case 0:  done(st, k, ctor("Result.Ok", out))
		case 1:  done(st, k, ctor("Result.Err", ctor("EvalError.NoSuchFunction", msg)))
		case 2:  done(st, k, ctor("Result.Err", ctor("EvalError.BadArguments", msg)))
		case:    done(st, k, ctor("Result.Err", ctor("EvalError.EvalFailed", msg)))
		}
	case "fileRead", "fileReadLine", "fileWrite", "stdinRead", "stdinReadLine":
		eff := "Fs"
		nop := op
		if op == "stdinRead" do eff, nop = "Stdin", "read"
		if op == "stdinReadLine" do eff, nop = "Stdin", "readLine"
		v, ok := native_op(m, eff, nop, args, e.span)
		if ok do done(st, k, v)
	case "join":
		fb := args[0].(^Fiber_T)
		switch fb.state {
		case .Done:
			done(st, k, fb.result)
			return
		case .Cancelled, .Failed:
			fail(m, "Z0914", e.span, "joined fiber %d, which %s", fb.id, fb.state == .Failed ? "failed (its scope re-raised the failure)" : "was cancelled")
			return
		case .New, .Ready, .Running, .Waiting:
		}
		if fb == s.current {
			fail(m, "Z0915", e.span, "deadlock: a fiber joined itself")
			return
		}
		append(&fb.waiters, s.current)
		s.current.wait_fiber = fb
		suspend(m, st, k, .Waiting, e.span)
	case "yield":
		suspend(m, st, k, .Ready, e.span)
	case "sleepMs":
		cur := s.current
		cur.wake_at = s.clock + max(args[0].(i64), 0)
		append(&s.timers, cur)
		suspend(m, st, k, .Waiting, e.span)
	case "now":
		done(st, k, s.clock)
	case "cancel":
		fb := args[0].(^Fiber_T)
		if ended(fb) {
			done(st, k, Unit_V{})
			return
		}
		if fb == s.current do run_cleanups_between(m, k, nil) // self-cancellation leaves these frames
		cancel_fiber(m, fb)
		if fb == s.current {
			dispatch(m, st)
			return
		}
		done(st, k, Unit_V{})
	case "status":
		fb := args[0].(^Fiber_T)
		status := "running"
		if fb.state == .Done do status = "done"
		if fb.state == .Cancelled do status = "cancelled"
		if fb.state == .Failed do status = "failed"
		done(st, k, status)
	case "channel", "channelBounded":
		ch := new(Chan_T)
		if op == "channelBounded" {
			if args[0].(i64) < 0 {
				fail(m, "Z0930", e.span, "a bounded channel holds 0 or more items, not %d", args[0].(i64))
				return
			}
			ch.cap = int(args[0].(i64))
			ch.rendezvous = ch.cap == 0
		}
		done(st, k, ch)
	case "send":
		ch := args[0].(^Chan_T)
		if ch.closed {
			fail(m, "Z0925", e.span, "send on a closed channel")
			return
		}
		for len(ch.waiters) > 0 && ch.waiters[0].state != .Waiting do ordered_remove(&ch.waiters, 0)
		if len(ch.waiters) > 0 {
			w := ch.waiters[0]
			ordered_remove(&ch.waiters, 0)
			make_ready(m, w, w.wait_next ? ctor("Option.Some", args[1]) : args[1])
			w.wait_next = false
		} else if ch.rendezvous || (ch.cap > 0 && len(ch.items) - ch.head >= ch.cap) {
			s.current.send_val = args[1]
			append(&ch.senders, s.current)
			s.current.wait_chan = ch
			suspend(m, st, k, .Waiting, e.span)
			return
		} else {
			append(&ch.items, args[1])
		}
		done(st, k, Unit_V{})
	case "receive", "chanNext":
		ch := args[0].(^Chan_T)
		if ch.head < len(ch.items) {
			v := ch.items[ch.head]
			ch.head += 1
			if ch.head == len(ch.items) {
				clear(&ch.items)
				ch.head = 0
			}
			for len(ch.senders) > 0 {
				sd := ch.senders[0]
				ordered_remove(&ch.senders, 0)
				if sd.state != .Waiting do continue
				append(&ch.items, sd.send_val)
				sd.send_val = nil
				make_ready(m, sd, Unit_V{})
				break
			}
			done(st, k, op == "chanNext" ? ctor("Option.Some", v) : v)
			return
		}
		if ch.rendezvous {
			// the item comes straight from a waiting sender, which goes on
			for len(ch.senders) > 0 {
				sd := ch.senders[0]
				ordered_remove(&ch.senders, 0)
				if sd.state != .Waiting do continue
				v := sd.send_val
				sd.send_val = nil
				make_ready(m, sd, Unit_V{})
				done(st, k, op == "chanNext" ? ctor("Option.Some", v) : v)
				return
			}
		}
		if ch.closed {
			if op == "chanNext" {
				done(st, k, ctor("Option.None"))
				return
			}
			fail(m, "Z0929", e.span, "receive on a closed, empty channel")
			return
		}
		append(&ch.waiters, s.current)
		s.current.wait_chan = ch
		s.current.wait_next = op == "chanNext"
		suspend(m, st, k, .Waiting, e.span)
	case "chanClose":
		ch := args[0].(^Chan_T)
		if !ch.closed {
			ch.closed = true
			for w in ch.waiters {
				if w.state != .Waiting do continue
				if w.wait_next {
					w.wait_next = false
					make_ready(m, w, ctor("Option.None"))
				} else {
					w.pending = "the channel this fiber was receiving from was closed"
					w.pending_code = "Z0929"
					make_ready(m, w, Unit_V{})
				}
			}
			clear(&ch.waiters)
			for sd in ch.senders {
				if sd.state != .Waiting do continue
				sd.pending = "the channel this fiber was sending to was closed"
				sd.pending_code = "Z0925"
				sd.send_val = nil
				make_ready(m, sd, Unit_V{})
			}
			clear(&ch.senders)
		}
		done(st, k, Unit_V{})
	case "open":
		sc := new(Scope_T)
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
		done(st, k, sc.id)
	case "guard":
		if sc := scope_arg(m, args[0]); sc != nil {
			sc.guard_caps = caps
			sc.guard = lookup_cap(caps, "Fail")
			sc.guard_expr = e
		}
		done(st, k, Unit_V{})
	case "abandon":
		sc := scope_arg(m, args[0])
		cur := s.current
		if sc != nil && !sc.failed {
			sc.failed = true
			sc.error = args[1]
			cancel_scope(m, sc, cur)
			interrupt_owner(m, sc)
		}
		run_cleanups_between(m, k, nil)
		cancel_fiber(m, cur, .Failed)
		dispatch(m, st)
	case "fault":
		sc := scope_arg(m, args[0])
		if sc == nil {
			done(st, k, args[1])
			return
		}
		if !sc.failed {
			sc.failed = true
			sc.error = args[1]
		}
		cancel_scope(m, sc)
		done(st, k, sc.error)
	case "close":
		sc := scope_arg(m, args[0])
		if sc == nil || scope_finished(sc) {
			if sc != nil do release_scope(m, sc)
			done(st, k, Unit_V{})
			return
		}
		sc.waiter = s.current
		s.current.wait_scope = sc
		suspend(m, st, k, .Waiting, e.span)
	case:
		fail(m, "Z0911", e.span, "internal: unknown Async operation `%s`", op)
	}
}

// ---------------------------------------------------------------- child processes and the poller

// One attempt at a held-child operation (see zvm/sched.odin): done with a value, or blocked
// on `fd` (-1: retry after a short wait).
child_attempt :: proc(m: ^Machine, op: string, args: []Value, retry := false) -> (v: Value, done: bool, fd: int) {
	id := int(args[0].(i64))
	switch op {
	case "signalNext":
		k := native.take_delivered(id) // args[0] is the mask here
		if k < 0 do return Unit_V{}, false, native.signal_fd()
		return i64(k), true, -1
	case "watchNext":
		ev, st, wfd := native.watch_next(id)
		switch st {
		case .Got:          return ctor("Option.Some", ctor("WatchData.WatchData", ev.name, i64(ev.kind))), true, -1
		case .Eof, .Closed: return ctor("Option.None"), true, -1
		case .Would_Block:  return Unit_V{}, false, wfd
		}
	case "netFinishConnect":
		st, wfd, err, msg := native.net_connect_finish(id)
		switch st {
		case .Got, .Eof:   return ctor("Result.Ok", Unit_V{}), true, -1
		case .Would_Block: return Unit_V{}, false, wfd
		case .Closed:      return ctor("Result.Err", net_error_val(err, msg)), true, -1
		}
	case "netAccept":
		conn, st, wfd := native.net_accept(id)
		if st == .Would_Block do return Unit_V{}, false, wfd
		return i64(conn), true, -1
	case "netAlpn":
		return native.net_alpn(id), true, -1
	case "netPeerCert":
		subject, issuer, pem, ok := native.net_peer_certificate(id)
		if !ok do return ctor("Option.None"), true, -1
		return ctor("Option.Some", ctor("PeerCertData.PeerCertData", subject, issuer, pem)), true, -1
	case "netTls":
		st, wfd, msg := native.net_tls_step(id, args[1].(string), t0_tls_config(args[2]))
		switch st {
		case .Got, .Eof:   return ctor("Result.Ok", Unit_V{}), true, -1
		case .Would_Block: return Unit_V{}, false, wfd
		case .Closed:      return ctor("Result.Err", ctor("NetError.TlsFailed", fmt.aprintf("%s: %s", args[1].(string), msg))), true, -1
		}
	case "netTlsAccept":
		st, wfd, msg := native.net_tls_accept_step(id)
		switch st {
		case .Got, .Eof:   return ctor("Result.Ok", Unit_V{}), true, -1
		case .Would_Block: return Unit_V{}, false, wfd
		case .Closed:      return ctor("Result.Err", ctor("NetError.TlsFailed", fmt.aprintf("TLS handshake: %s", msg))), true, -1
		}
	case "netLocalPort":
		return i64(native.net_local_port(id)), true, -1
	case "sockReadLine":
		line, st, wfd := native.sock_read_line(id)
		switch st {
		case .Got:          return ctor("Option.Some", line), true, -1
		case .Eof, .Closed: return ctor("Option.None"), true, -1
		case .Would_Block:  return Unit_V{}, false, wfd
		}
	case "sockRead", "sockReadExact":
		data: string
		st: native.Io_Status
		wfd: int
		if op == "sockRead" do data, st, wfd = native.sock_read(id, int(max(args[1].(i64), 1)))
		else do data, st, wfd = native.sock_read_exact(id, int(max(args[1].(i64), 0)))
		switch st {
		case .Got:          return ctor("Option.Some", ctor("Bytes.BytesData", data)), true, -1
		case .Eof, .Closed: return ctor("Option.None"), true, -1
		case .Would_Block:  return Unit_V{}, false, wfd
		}
	case "sockWrite":
		msg, st, wfd := native.sock_write(id, args[1].(^Ctor_V).args[0].(string), !retry)
		if st == .Would_Block do return Unit_V{}, false, wfd
		if st == .Closed do return ctor("Result.Err", ctor("IoError.IoFailed", msg)), true, -1
		return ctor("Result.Ok", Unit_V{}), true, -1
	case "sockShutdown":
		native.sock_shutdown_write(id)
		return Unit_V{}, true, -1
	case "sockSendTo":
		st, wfd, msg := native.udp_send_to(id, args[1].(string), int(args[2].(i64)), args[3].(^Ctor_V).args[0].(string))
		if st == .Would_Block do return Unit_V{}, false, wfd
		if st == .Closed do return ctor("Result.Err", ctor("IoError.IoFailed", msg)), true, -1
		return ctor("Result.Ok", Unit_V{}), true, -1
	case "sockReceiveFrom":
		data, host, port, st, wfd, msg := native.udp_recv_from(id, int(args[1].(i64)))
		if st == .Would_Block do return Unit_V{}, false, wfd
		if st == .Closed do return ctor("Result.Err", ctor("IoError.IoFailed", msg)), true, -1
		return ctor("Result.Ok", ctor("UdpData.UdpData", ctor("Bytes.BytesData", data), host, i64(port))), true, -1
	case "childReadLine":
		line, st, wfd := native.child_read_line(id, int(args[1].(i64)))
		switch st {
		case .Got:          return ctor("Option.Some", line), true, -1
		case .Eof, .Closed: return ctor("Option.None"), true, -1
		case .Would_Block:  return Unit_V{}, false, wfd
		}
	case "childRead":
		data, st, wfd := native.child_read(id, int(args[1].(i64)), int(max(args[2].(i64), 1)))
		switch st {
		case .Got:          return ctor("Option.Some", ctor("Bytes.BytesData", data)), true, -1
		case .Eof, .Closed: return ctor("Option.None"), true, -1
		case .Would_Block:  return Unit_V{}, false, wfd
		}
	case "childWrite":
		msg, st, wfd := native.child_write(id, args[1].(^Ctor_V).args[0].(string), !retry)
		if st == .Would_Block do return Unit_V{}, false, wfd
		if st == .Closed do return ctor("Result.Err", ctor("IoError.IoFailed", msg != "" ? msg : "the child's stdin is closed")), true, -1
		return ctor("Result.Ok", Unit_V{}), true, -1
	case "childCloseStdin":
		native.child_close_stdin(id)
	case "childKill":
		native.child_kill(id)
	case "childWait":
		code, st, wfd := native.child_try_wait(id)
		if st == .Would_Block do return Unit_V{}, false, wfd
		return i64(code), true, -1
	}
	return Unit_V{}, true, -1
}

Io_Wait :: struct {
	fiber:   ^Fiber_T,
	fd:      int,
	op:      string,
	args:    []Value,
	writing: bool, // waits for fd to be writable (else readable)
}

// Nothing is runnable and fibers wait on descriptors: block until one is ready and retry those
// operations (the VM's poller, exactly).
poll_io :: proc(m: ^Machine, timeout_ms: int) {
	s := &m.sched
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
	if timed do timeout = timeout < 0 ? 20 : min(timeout, 20)
	ready := native.poll_fds(fds[:], writing[:], timeout)
	if native.signal_received() != 0 do return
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
			ordered_remove(&s.io_waits, i)
			continue
		}
		if is_ready {
			v, done, fd := child_attempt(m, w.op, w.args, true)
			if done {
				ordered_remove(&s.io_waits, i)
				w.fiber.wait_io = false
				make_ready(m, w.fiber, v)
				continue
			}
			s.io_waits[i].fd = fd
			s.io_waits[i].writing = waits_writable(w.op, w.args)
		}
		i += 1
	}
}

elapsed_ms :: proc(s: ^Sched) -> i64 {
	if !s.started {
		s.start = time.tick_now()
		s.started = true
	}
	return i64(time.duration_milliseconds(time.tick_since(s.start)))
}

// See zvm/sched.odin, `signal_waiter`.
signal_waiter :: proc(m: ^Machine, sig: int) {
	s := &m.sched
	victim: ^Fiber_T
	if len(s.io_waits) > 0 do victim = s.io_waits[0].fiber
	else if len(s.timers) > 0 do victim = s.timers[0]
	if victim == nil do return
	unhook(m, victim)
	victim.pending = fmt.aprintf("%d", native.signal_status(sig))
	victim.pending_code = "exit"
	make_ready(m, victim, Unit_V{})
}

// See zvm/sched.odin, `waits_writable`.
waits_writable :: proc(op: string, args: []Value) -> bool {
	if op[0] == 'n' || op[0] == 's' do return op != "signalNext" && native.sock_waits_writable(int(args[0].(i64)))
	return op == "childWrite"
}

// Whether a file operation is a scheduling point: as in the VM (fs_should_offload), the
// operations that move data, from a fiber's own code, when another fiber is ready.
fs_yields :: proc(m: ^Machine, op: string, k: ^Frame) -> bool {
	switch op {
	case "tryRead", "tryReadBytes", "tryWrite", "tryWriteBytes", "tryAppend", "tryCopy":
	case: return false
	}
	s := &m.sched
	if s.current == nil || m.run_depth > 1 || len(s.queue) == 0 do return false
	for f := k; f != nil; f = f.next do if f.kind == .Fiber_Root do return true
	return false
}
