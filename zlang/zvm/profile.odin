package zvm

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

// Sampling profiler (spec §20.5). `zl run --profile out.folded` samples the running fiber's
// stack at safepoints, every `period` of run time (1 ms by default), and writes collapsed
// stacks (`main;load;parse 42`) for flame graphs, Brendan Gregg's format. With
// `--profile-alloc N` it also records a stack every N bytes allocated, under a root frame
// `[alloc]`, so one flame graph shows where time and where memory go. Sampling piggybacks on
// the safepoint the run loop already has, so code costs nothing between samples.

Profiler :: struct {
	period:      time.Duration,
	next:        time.Tick,
	alloc_every: int, // bytes between allocation samples, 0 = off
	alloc_left:  int,
	counts:      map[string]int,
	samples:     int,
}

profiler_new :: proc(period: time.Duration, alloc_every: int) -> ^Profiler {
	p := new(Profiler)
	p.period = period > 0 ? period : time.Millisecond
	p.next = time.tick_now()
	p.alloc_every = alloc_every
	p.alloc_left = alloc_every
	return p
}

// The stack of the running fiber, outermost first, as `a;b;c`.
@(private)
profile_stack :: proc(vm: ^VM, root: string = "") -> string {
	b := strings.builder_make(context.temp_allocator)
	if root != "" do strings.write_string(&b, root)
	start := 0
	// only the current fiber: frames above its root
	for i := len(vm.frames) - 1; i >= 0; i -= 1 {
		if vm.frames[i].fiber_root {
			start = i
			break
		}
	}
	for i in start ..< len(vm.frames) {
		name := vm.frames[i].proto.name
		if name == "" do name = "?"
		if strings.builder_len(b) > 0 do strings.write_byte(&b, ';')
		strings.write_string(&b, name)
	}
	if strings.builder_len(b) == 0 do strings.write_string(&b, "[idle]")
	return strings.to_string(b)
}

@(private)
profile_count :: proc(p: ^Profiler, stack: string) {
	if k, ok := p.counts[stack]; ok {
		p.counts[stack] = k + 1
	} else {
		p.counts[strings.clone(stack)] = 1
	}
	p.samples += 1
}

// Called at safepoints: a time sample when the period has passed.
profile_tick :: #force_inline proc(vm: ^VM) {
	p := vm.profiler
	now := time.tick_now()
	if time.tick_diff(p.next, now) < 0 do return
	p.next = time.tick_add(now, p.period)
	profile_count(p, profile_stack(vm))
}

// Called by the allocator with the bytes just allocated.
profile_alloc :: proc(vm: ^VM, bytes: int) {
	p := vm.profiler
	p.alloc_left -= bytes
	if p.alloc_left > 0 do return
	for p.alloc_left <= 0 do p.alloc_left += p.alloc_every
	profile_count(p, profile_stack(vm, "[alloc]"))
}

// Writes the collapsed stacks, heaviest first.
profile_write :: proc(p: ^Profiler, path: string) -> bool {
	keys := make([dynamic]string, context.temp_allocator)
	for k in p.counts do append(&keys, k)
	slice.sort_by(keys[:], proc(a, b: string) -> bool {return a < b})
	b := strings.builder_make(context.temp_allocator)
	for k in keys do fmt.sbprintf(&b, "%s %d\n", k, p.counts[k])
	return os.write_entire_file(path, transmute([]u8)strings.to_string(b)) == nil
}
