package t0

import "../diag"
import "../syntax"
import "core:fmt"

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
}

Scope_T :: struct {
	children: [dynamic]^Fiber_T,
	waiter:   ^Fiber_T,
}

Chan_T :: struct {
	items:   [dynamic]Value,
	head:    int,
	waiters: [dynamic]^Fiber_T,
}

Sched :: struct {
	current:     ^Fiber_T,
	main:        ^Fiber_T,
	queue:       [dynamic]^Fiber_T,
	timers:      [dynamic]^Fiber_T,
	live:        [dynamic]^Fiber_T,
	scopes:      [dynamic]^Scope_T,
	clock:       i64,
	next_id:     int,
	main_result: Value,
}

@(private)
new_fiber :: proc(m: ^Machine, body: Value) -> ^Fiber_T {
	fb := new(Fiber_T)
	fb^ = Fiber_T{id = m.sched.next_id, body = body}
	m.sched.next_id += 1
	append(&m.sched.live, fb)
	return fb
}

// Evaluates `e` as the main fiber; returns when every fiber has finished.
run_main_fiber :: proc(m: ^Machine, e: ^syntax.Expr, env: ^Env) -> (Value, bool) {
	fb := new_fiber(m, nil)
	fb.is_main = true
	fb.state = .Running
	m.sched.main = fb
	m.sched.current = fb
	root := push(nil, Frame{kind = .Fiber_Root})
	v, ok := run(m, e, env, root)
	if !ok do return nil, false
	_ = v
	return m.sched.main_result, true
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
	if sc := fb.scope; sc != nil && sc.waiter != nil && scope_finished(sc) {
		w := sc.waiter
		sc.waiter = nil
		make_ready(m, w, Unit_V{})
	}
	dispatch(m, st)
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
	if fb.state == .Done || fb.state == .Cancelled do return
	fb.resume_val = v
	fb.state = .Ready
	append(&m.sched.queue, fb)
}

@(private)
scope_finished :: proc(sc: ^Scope_T) -> bool {
	for ch in sc.children do if ch.state != .Done && ch.state != .Cancelled do return false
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
		if len(s.timers) > 0 {
			best := 0
			for t, i in s.timers do if t.wake_at < s.timers[best].wake_at do best = i
			fb := s.timers[best]
			ordered_remove(&s.timers, best)
			if fb.state != .Waiting do continue
			if fb.wake_at > s.clock do s.clock = fb.wake_at
			make_ready(m, fb, Unit_V{})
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
		fail(m, "Z0914", {}, "%s", fb.pending)
		return
	}
	if fb.cont == nil {
		root := push(nil, Frame{kind = .Fiber_Root})
		apply_value(m, st, nil, fb.body, nil, m.globals, root)
		return
	}
	k := fb.cont
	fb.cont = nil
	resume(m, st, k, fb.resume_val, nil)
}

// Freezes the running fiber (frames up to its root) and switches to another.
@(private)
suspend :: proc(m: ^Machine, st: ^State, k: ^Frame, state: Fiber_State, span: diag.Span) {
	fb := m.sched.current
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
native_async :: proc(m: ^Machine, st: ^State, e: ^syntax.Expr, op: string, args: []Value, k: ^Frame) {
	s := &m.sched
	done :: proc(st: ^State, k: ^Frame, v: Value) {
		st.k = k
		ret(st, v)
	}
	switch op {
	case "spawn":
		fb := new_fiber(m, args[0])
		fb.state = .New
		if cur := s.current; cur != nil && len(cur.scopes) > 0 {
			sc := cur.scopes[len(cur.scopes) - 1]
			append(&sc.children, fb)
			fb.scope = sc
		}
		append(&s.queue, fb)
		done(st, k, fb)
	case "join":
		fb := args[0].(^Fiber_T)
		switch fb.state {
		case .Done:
			done(st, k, fb.result)
			return
		case .Cancelled:
			fail(m, "Z0914", e.span, "joined fiber %d, which was cancelled", fb.id)
			return
		case .New, .Ready, .Running, .Waiting:
		}
		if fb == s.current {
			fail(m, "Z0915", e.span, "deadlock: a fiber joined itself")
			return
		}
		append(&fb.waiters, s.current)
		suspend(m, st, k, .Waiting, e.span)
	case "yield":
		suspend(m, st, k, .Ready, e.span)
	case "sleep":
		cur := s.current
		cur.wake_at = s.clock + max(args[0].(i64), 0)
		append(&s.timers, cur)
		suspend(m, st, k, .Waiting, e.span)
	case "now":
		done(st, k, s.clock)
	case "cancel":
		fb := args[0].(^Fiber_T)
		if fb.state == .Done || fb.state == .Cancelled {
			done(st, k, Unit_V{})
			return
		}
		fb.state = .Cancelled
		for w in fb.waiters {
			w.pending = fmt.aprintf("joined fiber %d, which was cancelled", fb.id)
			make_ready(m, w, Unit_V{})
		}
		clear(&fb.waiters)
		fb.cont = nil
		remove_live(m, fb)
		if sc := fb.scope; sc != nil && sc.waiter != nil && scope_finished(sc) {
			w := sc.waiter
			sc.waiter = nil
			make_ready(m, w, Unit_V{})
		}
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
		done(st, k, status)
	case "channel":
		done(st, k, new(Chan_T))
	case "send":
		ch := args[0].(^Chan_T)
		if len(ch.waiters) > 0 {
			w := ch.waiters[0]
			ordered_remove(&ch.waiters, 0)
			make_ready(m, w, args[1])
		} else {
			append(&ch.items, args[1])
		}
		done(st, k, Unit_V{})
	case "receive":
		ch := args[0].(^Chan_T)
		if ch.head < len(ch.items) {
			v := ch.items[ch.head]
			ch.head += 1
			if ch.head == len(ch.items) {
				clear(&ch.items)
				ch.head = 0
			}
			done(st, k, v)
			return
		}
		append(&ch.waiters, s.current)
		suspend(m, st, k, .Waiting, e.span)
	case "open":
		sc := new(Scope_T)
		append(&s.current.scopes, sc)
		append(&s.scopes, sc)
		done(st, k, i64(len(s.scopes) - 1))
	case "close":
		sc := s.scopes[args[0].(i64)]
		cur := s.current
		if n := len(cur.scopes); n > 0 && cur.scopes[n - 1] == sc do pop(&cur.scopes)
		if scope_finished(sc) {
			done(st, k, Unit_V{})
			return
		}
		sc.waiter = cur
		suspend(m, st, k, .Waiting, e.span)
	case:
		fail(m, "Z0911", e.span, "internal: unknown Async operation `%s`", op)
	}
}
