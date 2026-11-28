package diag

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"

// `ZL_ALLOC_SITES=1`: counts the allocations a session makes by the source line that asked for
// them (Odin hands every allocation its caller's location), and prints the heaviest when the
// session's load ends: where the front end's memory and allocation time go.

Alloc_Sites :: struct {
	inner: runtime.Allocator,
	sites: map[runtime.Source_Code_Location]Alloc_Site,
}

Alloc_Site :: struct {
	count: int,
	bytes: int,
}

alloc_sites_on :: proc() -> bool {
	v, ok := os.lookup_env("ZL_ALLOC_SITES", context.temp_allocator)
	return ok && v == "1"
}

alloc_sites_allocator :: proc(a: ^Alloc_Sites) -> runtime.Allocator {
	return runtime.Allocator{procedure = alloc_sites_proc, data = a}
}

@(private = "file")
alloc_sites_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	a := (^Alloc_Sites)(data)
	if mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed {
		if a.sites == nil do a.sites = make(map[runtime.Source_Code_Location]Alloc_Site, 1024, runtime.heap_allocator())
		s := a.sites[loc]
		s.count += 1
		s.bytes += size
		a.sites[loc] = s
	}
	return a.inner.procedure(a.inner.data, mode, size, alignment, old_memory, old_size, loc)
}

alloc_sites_report :: proc(a: ^Alloc_Sites, top := 30) {
	Row :: struct {
		loc:  runtime.Source_Code_Location,
		site: Alloc_Site,
	}
	rows := make([dynamic]Row, 0, len(a.sites), context.temp_allocator)
	total: Alloc_Site
	for loc, s in a.sites {
		append(&rows, Row{loc, s})
		total.count += s.count
		total.bytes += s.bytes
	}
	slice.sort_by(rows[:], proc(x, y: Row) -> bool {return x.site.bytes > y.site.bytes})
	fmt.eprintf("[alloc] %d allocations, %.1f MB\n", total.count, f64(total.bytes) / 1e6)
	for r in rows[:min(top, len(rows))] {
		fmt.eprintf("[alloc] %8d %8.1f KB  %s:%d %s\n", r.site.count, f64(r.site.bytes) / 1e3, r.loc.file_path, r.loc.line, r.loc.procedure)
	}
}
