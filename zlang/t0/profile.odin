package t0

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

// Sampling profiler for the reference evaluator (spec §20.5), with the VM's output format:
// collapsed stacks (`main;load;parse 42`) every `period` of run time, and with an allocation
// budget a stack every N bytes allocated under a root `[alloc]` frame. T0 is the semantic
// oracle, so its profile shows where the *program* spends evaluation steps, not where a
// production tier would spend time; it is there so `--profile` means the same on both engines.
// Unlike the VM, T0 keeps the frame a tail call replaced (its caller links are lexical history),
// so its stacks can be deeper.

Profiler :: struct {
	period:      time.Duration,
	next:        time.Tick,
	alloc_every: int,
	alloc_left:  int,
	alloc_due:   int, // allocation samples owed, taken at the next step
	counts:      map[string]int,
	samples:     int,
	inner:       runtime.Allocator, // the allocator the counting one forwards to
}

profiler_new :: proc(period: time.Duration, alloc_every: int) -> ^Profiler {
	p := new(Profiler)
	p.period = period > 0 ? period : time.Millisecond
	p.next = time.tick_now()
	p.alloc_every = alloc_every
	p.alloc_left = alloc_every
	return p
}

// An allocator that counts the bytes T0 allocates and owes a sample every `alloc_every`.
profiler_allocator :: proc(p: ^Profiler, inner: runtime.Allocator) -> runtime.Allocator {
	p.inner = inner
	return runtime.Allocator{procedure = counting_alloc, data = p}
}

@(private)
counting_alloc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	p := (^Profiler)(data)
	if mode == .Alloc || mode == .Alloc_Non_Zeroed || (mode == .Resize && size > old_size) || (mode == .Resize_Non_Zeroed && size > old_size) {
		grown := mode == .Alloc || mode == .Alloc_Non_Zeroed ? size : size - old_size
		p.alloc_left -= grown
		for p.alloc_left <= 0 {
			p.alloc_left += p.alloc_every
			p.alloc_due += 1
		}
	}
	return p.inner.procedure(p.inner.data, mode, size, alignment, old_memory, old_size, loc)
}

// The running code's stack, outermost first. It is read from the continuation (the frames
// still waiting for a value), not from caller links, so a frame a tail call replaced is gone,
// as on the VM. Each frame's environment names its function; a block is named after the
// function that wrote it (`hot.<lambda>`), as on the VM.
@(private)
profile_stack :: proc(m: ^Machine, env: ^Env, k: ^Frame, root: string) -> string {
	names := make([dynamic]string, context.temp_allocator)
	last: ^Env
	add :: proc(names: ^[dynamic]string, last: ^^Env, e: ^Env) {
		fe := e
		for fe != nil && fe.caller == nil && fe.fn_name == "" && !fe.fiber_root do fe = fe.parent
		if fe == nil || fe == last^ do return
		last^ = fe
		if fe.fn_name != "" {
			append(names, fe.fn_name)
		} else if fe.caller != nil {
			owner := fe.parent
			for owner != nil && owner.fn_name == "" do owner = owner.parent
			append(names, owner != nil ? fmt.tprintf("%s.<lambda>", owner.fn_name) : "<lambda>")
		}
	}
	add(&names, &last, env)
	for f := k; f != nil && len(names) < 512; f = f.next {
		if f.kind == .Fiber_Root do break
		if f.env != nil do add(&names, &last, f.env)
	}
	b := strings.builder_make(context.temp_allocator)
	if root != "" do strings.write_string(&b, root)
	for i := len(names) - 1; i >= 0; i -= 1 {
		if strings.builder_len(b) > 0 do strings.write_byte(&b, ';')
		strings.write_string(&b, names[i])
	}
	if strings.builder_len(b) == 0 do strings.write_string(&b, "[idle]")
	return strings.to_string(b)
}

@(private)
profile_count :: proc(p: ^Profiler, stack: string) {
	if k, ok := p.counts[stack]; ok {
		p.counts[stack] = k + 1
	} else {
		p.counts[strings.clone(stack, p.inner)] = 1
	}
	p.samples += 1
}

// Called once per machine step.
profile_tick :: proc(m: ^Machine, env: ^Env, k: ^Frame) {
	p := m.profiler
	for p.alloc_due > 0 {
		p.alloc_due -= 1
		profile_count(p, profile_stack(m, env, k, "[alloc]"))
	}
	// reading the clock every step would dominate; every 256 steps is well under a period
	if m.steps & 255 != 0 do return
	now := time.tick_now()
	if time.tick_diff(p.next, now) < 0 do return
	p.next = time.tick_add(now, p.period)
	profile_count(p, profile_stack(m, env, k, ""))
}

// Writes the collapsed stacks, sorted.
profile_write :: proc(p: ^Profiler, path: string) -> bool {
	keys := make([dynamic]string, context.temp_allocator)
	for k in p.counts do append(&keys, k)
	slice.sort(keys[:])
	b := strings.builder_make(context.temp_allocator)
	for k in keys do fmt.sbprintf(&b, "%s %d\n", k, p.counts[k])
	return os.write_entire_file(path, transmute([]u8)strings.to_string(b)) == nil
}
