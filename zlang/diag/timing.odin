package diag

import "core:fmt"
import "core:os"
import "core:time"

// Phase timings for the front end (`ZL_TIMINGS=1`): each `phase("name")` ends the phase before
// it and prints how long it took to stderr. Off, it is one branch on a flag read once.

@(private = "file")
timing_state: struct {
	on:      int, // 0 unknown, 1 on, 2 off
	last:    time.Tick,
	started: time.Tick,
}

phase :: proc(name: string) {
	if timing_on() do phase_print(name)
}

// `phase` with a formatted name, formatted only when timings are on.
phasef :: proc(format: string, args: ..any) {
	if timing_on() do phase_print(fmt.tprintf(format, ..args))
}

timing_on :: proc() -> bool {
	if timing_state.on == 0 {
		v, ok := os.lookup_env("ZL_TIMINGS", context.temp_allocator)
		timing_state.on = ok && v == "1" ? 1 : 2
		timing_state.last = time.tick_now()
		timing_state.started = timing_state.last
	}
	return timing_state.on == 1
}

@(private = "file")
phase_print :: proc(name: string) {
	now := time.tick_now()
	fmt.eprintf("[time] %-28s %8.2f ms  (total %8.2f)\n", name, time.duration_milliseconds(time.tick_diff(timing_state.last, now)), time.duration_milliseconds(time.tick_diff(timing_state.started, now)))
	timing_state.last = now
}
