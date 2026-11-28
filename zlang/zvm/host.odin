package zvm

import "../native"
import "core:slice"
import "core:strings"

// Rich values across the C boundary (spec §20.4). Scalars and strings go by value; a list,
// record, variant, map or any other value goes as a *handle*: an index into this VM's table of
// values handed to the host, which the collector treats as roots. Handles the host receives
// stay valid until its next call into the VM (`host_release_temps`), or for good once retained
// (`zl_retain`, until `zl_release`). Bytes go by pointer and length, copied in both directions.

Host_Handles :: struct {
	vals:     [dynamic]Val,
	retained: [dynamic]bool,
	live:     [dynamic]bool,
	free:     [dynamic]int,
}

host_handle :: proc(vm: ^VM, v: Val) -> i64 {
	h := &vm.handles
	i: int
	if n := len(h.free); n > 0 {
		i = h.free[n - 1]
		pop(&h.free)
		h.vals[i], h.retained[i], h.live[i] = v, false, true
	} else {
		i = len(h.vals)
		append(&h.vals, v)
		append(&h.retained, false)
		append(&h.live, true)
	}
	return i64(vm.serial_id) << 32 | i64(i + 1) // 0 is "no handle"; the high half names the VM
}

// The table index of `ref`, or -1 when it is no handle of this VM's (another VM gave it).
@(private)
handle_index :: proc(vm: ^VM, ref: i64) -> int {
	if u32(ref >> 32) != vm.serial_id do return -1
	return int(ref & 0xffffffff) - 1
}

host_lookup :: proc(vm: ^VM, ref: i64) -> (Val, bool) {
	i := handle_index(vm, ref)
	h := &vm.handles
	if i < 0 || i >= len(h.vals) || !h.live[i] do return UNIT, false
	return h.vals[i], true
}

host_retain :: proc(vm: ^VM, ref: i64) -> bool {
	i := handle_index(vm, ref)
	if i < 0 || i >= len(vm.handles.vals) || !vm.handles.live[i] do return false
	vm.handles.retained[i] = true
	return true
}

host_release :: proc(vm: ^VM, ref: i64) {
	i := handle_index(vm, ref)
	h := &vm.handles
	if i < 0 || i >= len(h.vals) || !h.live[i] do return
	h.vals[i], h.retained[i], h.live[i] = UNIT, false, false
	append(&h.free, i)
}

// Called at each entry from the host: handles it was given before (and did not retain) end.
host_release_temps :: proc(vm: ^VM) {
	h := &vm.handles
	for i in 0 ..< len(h.vals) {
		if h.live[i] && !h.retained[i] {
			h.vals[i], h.live[i] = UNIT, false
			append(&h.free, i)
		}
	}
}

mark_host_handles :: proc(vm: ^VM) {
	for v, i in vm.handles.vals do if vm.handles.live[i] do mark_val(v)
}

is_bytes :: proc(v: Val) -> bool {
	return v.tag == .Ctor && as_ctor(v).ctor.type_name == "Bytes"
}

host_is_map :: proc(v: Val) -> bool {
	if v.tag != .Ctor do return false
	t := as_ctor(v).ctor.type_name
	return t == "Map" || t == "Map@prelude"
}

// A value for the host: by value, or as a handle.
to_host_vm :: proc(vm: ^VM, v: Val) -> Host_Value {
	#partial switch v.tag {
	case .Unit:  return Host_Value{tag = .Unit}
	case .Int:   return Host_Value{tag = .Int, i = v.i}
	case .Float: return Host_Value{tag = .Float, f = v.f}
	case .Bool:  return Host_Value{tag = .Bool, i = v.b ? 1 : 0}
	case .Str:   return Host_Value{tag = .String, s = strings.clone_to_cstring(as_str(v), context.temp_allocator)}
	case .List:  return Host_Value{tag = .List, i = i64(len(as_list(v).items)), ref = host_handle(vm, v)}
	case .Rec:   return Host_Value{tag = .Record, i = i64(len(as_rec(v).vals)), ref = host_handle(vm, v)}
	case .Ctor:
		c := as_ctor(v)
		if is_bytes(v) {
			raw := as_str(c.args[0])
			return Host_Value{tag = .Bytes, i = i64(len(raw)), s = cstring(raw_data(strings.clone(raw, context.temp_allocator))), ref = host_handle(vm, v)}
		}
		if host_is_map(v) do return Host_Value{tag = .Map, ref = host_handle(vm, v)}
		if c.ctor.type_name == "HostRef" || c.ctor.type_name == "HostRef@prelude" {
			return Host_Value{tag = .HostRef, i = c.args[0].i, s = strings.clone_to_cstring(as_str(c.args[1]), context.temp_allocator), ref = host_handle(vm, v)}
		}
		return Host_Value{tag = .Variant, i = i64(len(c.args)), s = strings.clone_to_cstring(c.ctor.name, context.temp_allocator), ref = host_handle(vm, v)}
	}
	return Host_Value{tag = .Other, s = strings.clone_to_cstring(show(v), context.temp_allocator), ref = host_handle(vm, v)}
}

// A host value in the VM: by value, or the value its handle stands for.
from_host_vm :: proc(vm: ^VM, h: Host_Value) -> Val {
	if h.ref != 0 && h.tag != .Bytes && h.tag != .HostRef {
		if v, ok := host_lookup(vm, h.ref); ok do return v
	}
	switch h.tag {
	case .Unit:  return UNIT
	case .Int:   return vint(h.i)
	case .Float: return vfloat(h.f)
	case .Bool:  return vbool(h.i != 0)
	case .String, .Other: return vstr(string(h.s))
	case .Bytes:
		raw := strings.clone(string(([^]u8)(h.s)[:max(h.i, 0)]), context.temp_allocator)
		return ctor_val(vm, "Bytes.BytesData", vstr(raw))
	case .HostRef:
		return ctor_val(vm, "HostRef.HostRefData", vint(h.i), vstr(strings.clone(string(h.s))))
	case .List, .Record, .Variant, .Map:
		return UNIT // a handle that is no longer valid
	case .Wait:
		return UNIT // only an operation's answer, never a value (perform handles it)
	}
	return UNIT
}

// A record from names and values (any order).
host_record :: proc(vm: ^VM, names: []string, vals: []Val) -> Val {
	order := make([]string, len(names), context.temp_allocator)
	copy(order, names)
	slice.sort(order)
	r := gc_new(Rec_O, .Rec)
	r.shape = intern_shape(&vm.p.shapes, order)
	r.vals = gc_vals(len(order))
	for name, i in order {
		for n, j in names do if n == name do r.vals[i] = vals[j]
	}
	return vptr(.Rec, r)
}

// A variant value by its constructor (`Option.Some`, or a bare `Some` when unambiguous).
host_variant :: proc(vm: ^VM, name: string, args: []Val) -> (Val, bool) {
	key := name
	if _, ok := vm.p.ctor_ids[key]; !ok {
		// a bare constructor name: the only constructor with that name
		found := ""
		for k in vm.p.ctor_ids {
			if short_ctor_name(k) == name {
				if found != "" do return UNIT, false // ambiguous
				found = k
			}
		}
		if found == "" do return UNIT, false
		key = found
	}
	info := vm.p.ctors[vm.p.ctor_ids[key]]
	if info.arity != len(args) do return UNIT, false
	c := gc_new(Ctor_O, .Ctor)
	c.ctor = info
	if len(args) > 0 {
		c.args = gc_vals(len(args))
		copy(c.args, args)
	}
	return vptr(.Ctor, c), true
}

// A list of these values (for the embedding API).
host_list :: proc(vals: []Val) -> Val {
	items := gc_vals(len(vals))
	copy(items, vals)
	return new_list(items)
}

// Decodes a JSON node against a schema (as `Json.decode` does), for values crossing a boundary.
decode_value :: proc(vm: ^VM, n: native.Json_Node, schema: string) -> (Val, string) {
	set := native.schema_get(schema)
	path: native.Path
	return decode_as(vm, n, set.root, set, &path)
}

// A value as JSON text (as `Json.encode` does); false when it isn't data.
encode_value :: proc(vm: ^VM, v: Val) -> (string, bool) {
	b := strings.builder_make()
	ok := write_json(vm, &b, v)
	return strings.to_string(b), ok
}
