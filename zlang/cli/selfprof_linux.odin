#+build linux
package main

import "core:os"
import "core:strings"

// A sampling profiler for zl itself, for work on the compiler's speed where `perf` is not
// allowed: `ZL_PROF=out.txt zl check big.zl`. Every 100 µs of CPU time SIGPROF records the
// interrupted instruction's address; at exit the samples go to the file after the executable's
// load address, and `tools/selfprof.py` turns them into a flat profile by symbol (`nm`).
// x86-64 only (where the interrupted address sits in the signal's context is per-architecture).

when ODIN_ARCH == .amd64 {
	foreign import libc "system:c"

	@(private = "file")
	Itimerspec :: struct {
		interval_sec, interval_nsec, value_sec, value_nsec: i64,
	}
	@(private = "file")
	Sigevent :: struct {
		value:  u64,
		signo:  i32,
		notify: i32, // SIGEV_SIGNAL = 0
		_:      [48]u8,
	}
	@(private = "file")
	Sigaction :: struct {
		handler:  rawptr,
		mask:     [16]u64,
		flags:    i32,
		_:        i32,
		restorer: rawptr,
	}

	@(private = "file", default_calling_convention = "c")
	foreign libc {
		timer_create :: proc(clock: i32, ev: ^Sigevent, id: ^rawptr) -> i32 ---
		timer_settime :: proc(id: rawptr, flags: i32, new_value: ^Itimerspec, old: ^Itimerspec) -> i32 ---
		sigaction :: proc(sig: i32, act: ^Sigaction, old: ^Sigaction) -> i32 ---
	}

	@(private = "file")
	prof_samples: []u64
	@(private = "file")
	prof_count: int
	@(private = "file")
	prof_path: string
	@(private = "file")
	prof_timer: rawptr

	// each sample: the interrupted address, the word at the stack pointer (a leaf routine's
	// return address, as libc's memcpy has no frame), then the frame-pointer chain
	@(private = "file")
	DEPTH :: 8

	@(private = "file")
	on_sigprof :: proc "c" (sig: i32, info: rawptr, uc: rawptr) {
		// ucontext_t: uc_flags, uc_link, uc_stack (24 bytes), then mcontext's gregs:
		// RBP is 10, RSP 15, RIP 16
		gregs := ([^]u64)(uintptr(uc) + 40)
		if prof_count + DEPTH > len(prof_samples) do return
		rec := prof_samples[prof_count:][:DEPTH]
		for &r in rec do r = 0
		rec[0] = gregs[16]
		rsp, rbp := gregs[15], gregs[10]
		if rsp != 0 && rsp & 7 == 0 do rec[1] = (^u64)(uintptr(rsp))^
		for i in 2 ..< DEPTH {
			// a frame lies above the stack pointer and within 8 MiB of it, and frames grow up
			if rbp < rsp || rbp - rsp > 8 << 20 || rbp & 7 != 0 do break
			rec[i] = (^u64)(uintptr(rbp + 8))^
			next := (^u64)(uintptr(rbp))^
			if next <= rbp do break
			rbp = next
		}
		prof_count += DEPTH
	}

	selfprof_stop :: proc() {
		if prof_path != "" do write_profile()
	}

	@(private = "file")
	write_profile :: proc() {
		stop := Itimerspec{}
		timer_settime(prof_timer, 0, &stop, nil)
		hex :: proc(b: ^[dynamic]u8, v: u64, end: u8 = '\n') {
			hexdigits := "0123456789abcdef"
			digits: [16]u8
			n := 0
			for x := v; ; x >>= 4 {
				digits[15 - n] = hexdigits[x & 15]
				n += 1
				if x >> 4 == 0 do break
			}
			append(b, ..digits[16 - n:])
			append(b, end)
		}
		// the mappings, so samples outside the executable (libc) can be told apart; the first
		// one is the executable's, from file offset 0
		maps, err := os.read_entire_file("/proc/self/maps", context.allocator)
		if err != nil do return
		base: u64
		for c in maps {
			if c == '-' do break
			base = base * 16 + u64(c >= 'a' ? c - 'a' + 10 : c - '0')
		}
		out := make([dynamic]u8, 0, 18 * (prof_count + 1) + len(maps))
		hex(&out, base)
		for line in strings.split_lines(string(maps), context.temp_allocator) {
			if line == "" do continue
			append(&out, '#')
			append(&out, line)
			append(&out, '\n')
		}
		for i := 0; i < prof_count; i += DEPTH {
			for j in 0 ..< DEPTH do hex(&out, prof_samples[i + j], j < DEPTH - 1 ? ',' : '\n')
		}
		_ = os.write_entire_file(prof_path, out[:])
	}

	selfprof_start :: proc() {
		path, found := os.lookup_env("ZL_PROF", context.allocator)
		if !found || path == "" do return
		prof_path = path
		prof_samples = make([]u64, 1 << 23)
		act := Sigaction{handler = rawptr(on_sigprof), flags = 4 | 0x10000000} // SA_SIGINFO | SA_RESTART
		sigaction(27, &act, nil)                                                 // SIGPROF
		// a POSIX timer on the monotonic clock is high-resolution (ITIMER_PROF ticks with the
		// scheduler, about 1 ms); the front end runs on one thread, so wall time is CPU time
		ev := Sigevent{signo = 27}
		timer_create(1, &ev, &prof_timer) // CLOCK_MONOTONIC
		t := Itimerspec{interval_nsec = 100_000, value_nsec = 100_000}
		timer_settime(prof_timer, 0, &t, nil)
	}
} else {
	selfprof_start :: proc() {}
	selfprof_stop :: proc() {}
}

