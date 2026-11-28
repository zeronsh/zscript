package zvm

import "../diag"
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
	// An embedding host's sampler (`zl_set_sampler`, spec §20.5): each sample is handed to
	// `host` as frame descriptors instead of being counted, so a host profiles each VM (each
	// plugin) separately. `sources` resolves spans to files and lines.
	host:        Sampler_Fn,
	host_ctx:    rawptr,
	sources:     ^[dynamic]diag.Source,
	names:       map[string]cstring, // function and file names handed to the host, kept
	frames:      [dynamic]Sample_Frame,
}

// What a host sampler receives per frame (`zl_frame` in include/zlang.h).
Sample_Frame :: struct {
	function: cstring,
	file:     cstring,
	line:     i32,
	col:      i32,
}

// kind: 0 = a time sample, 1 = an allocation sample. Frames are innermost first.
Sampler_Fn :: #type proc "c" (ctx: rawptr, kind: i32, frames: [^]Sample_Frame, n: i32)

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
host_name :: proc(p: ^Profiler, s: string) -> cstring {
	if c, ok := p.names[s]; ok do return c
	c := strings.clone_to_cstring(s)
	p.names[strings.clone(s)] = c
	return c
}

// Hands the running fiber's stack to the host's sampler, innermost frame first. Prelude
// frames are included (their file is the prelude's), so a host sees where library time goes.
@(private)
profile_host :: proc(vm: ^VM, kind: i32) {
	p := vm.profiler
	clear(&p.frames)
	n := len(vm.frames)
	for i := n - 1; i >= 0; i -= 1 {
		f := &vm.frames[i]
		if f.proto == nil do continue
		fr := Sample_Frame{function = host_name(p, f.proto.name == "" ? "?" : f.proto.name)}
		// the innermost frame is at its current instruction; callers at their call site
		pc := max(f.pc - 1, 0)
		if p.sources != nil && f.proto.file >= 0 && f.proto.file < len(p.sources) {
			src := &p.sources[f.proto.file]
			fr.file = host_name(p, src.path)
			if pc < len(f.proto.spans) {
				lc := diag.line_col(src, f.proto.spans[pc].lo)
				fr.line, fr.col = i32(lc.line), i32(lc.col)
			}
		}
		append(&p.frames, fr)
		if f.fiber_root do break
	}
	p.samples += 1
	p.host(p.host_ctx, kind, raw_data(p.frames), i32(len(p.frames)))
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
	if p.host != nil {
		profile_host(vm, 0)
		return
	}
	profile_count(p, profile_stack(vm))
}

// Called by the allocator with the bytes just allocated.
profile_alloc :: proc(vm: ^VM, bytes: int) {
	p := vm.profiler
	p.alloc_left -= bytes
	if p.alloc_left > 0 do return
	for p.alloc_left <= 0 do p.alloc_left += p.alloc_every
	if p.host != nil {
		profile_host(vm, 1)
		return
	}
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
