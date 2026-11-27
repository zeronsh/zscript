package native

import "core:os"
import "core:strings"

// Process support shared by `Process.spawn` (child.odin): error kinds, the environment of a
// child, and the `PATH` lookup. `Process.run` is written in the prelude on top of `spawn`,
// so waiting for a program suspends only its fiber (spec §20.2).

Proc_Error :: enum {
	None,
	Not_Found,
	Access_Denied,
	Timed_Out,
	Failed,
}

// The current environment with `overrides` ("KEY=VALUE") replacing or adding entries; nil
// (inherit) when there are none.
@(private)
merged_env :: proc(overrides: []string) -> []string {
	if len(overrides) == 0 do return nil
	base, _ := os.environ(context.temp_allocator)
	out := make([dynamic]string, context.temp_allocator)
	outer: for kv in base {
		k := kv[:max(strings.index_byte(kv, '='), 0)]
		for o in overrides do if strings.has_prefix(o, k) && len(o) > len(k) && o[len(k)] == '=' do continue outer
		append(&out, kv)
	}
	for o in overrides do append(&out, o)
	return out[:]
}

// Whether `name` is an executable file in a `PATH` directory.
@(private)
on_path :: proc(name: string) -> bool {
	path, _ := os.lookup_env("PATH", context.temp_allocator)
	for dir in strings.split(path, ":", context.temp_allocator) {
		full := strings.concatenate({dir == "" ? "." : dir, "/", name}, context.temp_allocator)
		fi, err := os.stat(full, context.temp_allocator)
		if err == nil && fi.type != .Directory do return true
	}
	return false
}
