package zvm

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"

// Record and replay (spec §6.6, §13.6). Every nondeterministic input enters through an
// effect at the host boundary, so `--trace` records each one's result as well, and
// `--replay trace.jsonl` feeds the results back instead of performing the effects. A run
// that asks for something else (a different operation or arguments) is a divergence,
// reported at its first event: defect Z0919.

Replay_Event :: struct {
	effect, op: string,
	args:       []string, // shown, as in the trace
	result:     json.Value,
	line:       int,
}

// Effects whose results come from outside the program (and so are recorded and replayed).
recorded :: proc(vm: ^VM, effect: string) -> bool {
	switch effect {
	case "Fs", "Env": return true
	}
	return lookup_cap(vm.root_caps, effect) != nil && lookup_cap(vm.root_caps, effect).host != nil
}

// Loads the events with results from a trace file.
load_replay :: proc(vm: ^VM, path: string) -> string {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil do return fmt.tprintf("cannot read `%s`", path)
	for line, n in strings.split_lines(string(data)) {
		if strings.trim_space(line) == "" do continue
		v, perr := json.parse_string(line, .JSON, true)
		if perr != .None do return fmt.tprintf("%s:%d: not a trace line", path, n + 1)
		o, ok := v.(json.Object)
		if !ok do continue
		res, has := o["result"]
		if !has do continue
		ev := Replay_Event{line = n + 1, result = res}
		if s, iss := o["effect"].(json.String); iss do ev.effect = string(s)
		if s, iss := o["op"].(json.String); iss do ev.op = string(s)
		if arr, isa := o["args"].(json.Array); isa {
			args := make([]string, len(arr))
			for a, i in arr do if s, iss := a.(json.String); iss do args[i] = string(s)
			ev.args = args
		}
		append(&vm.replay, ev)
	}
	vm.replaying = true
	return ""
}

// The recorded result for this effect, or a divergence defect.
replay_next :: proc(vm: ^VM, effect, op: string, args: []Val) -> (Val, bool) {
	live := make([]string, len(args), context.temp_allocator)
	for a, i in args do live[i] = show(a)
	call := fmt.tprintf("%s.%s(%s)", effect, op, quoted(live))
	if vm.replay_pos >= len(vm.replay) {
		fail(vm, "Z0919", "replay diverged: this run performs `%s`, but the recording has no more events", call)
		return UNIT, false
	}
	ev := vm.replay[vm.replay_pos]
	recorded_call := fmt.tprintf("%s.%s(%s)", ev.effect, ev.op, quoted(ev.args))
	if ev.effect != effect || ev.op != op || !slice.equal(ev.args, live) {
		fail(vm, "Z0919", "replay diverged at event %d (trace line %d): the recording has `%s`, this run performs `%s`", vm.replay_pos + 1, ev.line, recorded_call, call)
		return UNIT, false
	}
	vm.replay_pos += 1
	v, ok := decode_val(vm, ev.result)
	if !ok {
		fail(vm, "Z0919", "replay: trace line %d has a result this program can't hold", ev.line)
		return UNIT, false
	}
	return v, true
}

@(private)
quoted :: proc(args: []string) -> string {
	parts := make([dynamic]string, context.temp_allocator)
	for a in args do append(&parts, fmt.tprintf("%q", a))
	return strings.join(parts[:], ", ", context.temp_allocator)
}

// A value as tagged JSON: {"i":1} {"f":1.5} {"b":true} {"s":"…"} {"u":0} {"l":[…]}
// {"c":"Some","a":[…]} {"r":{"name":…}}.
encode_val :: proc(b: ^strings.Builder, v: Val) {
	switch v.tag {
	case .Unit:  strings.write_string(b, `{"u":0}`)
	case .Int:   fmt.sbprintf(b, `{{"i":%d}}`, v.i)
	case .Float: fmt.sbprintf(b, `{{"f":%v}}`, v.f)
	case .Bool:  fmt.sbprintf(b, `{{"b":%v}}`, v.b)
	case .Str:
		strings.write_string(b, `{"s":`)
		json_quote(b, as_str(v))
		strings.write_byte(b, '}')
	case .List:
		strings.write_string(b, `{"l":[`)
		for x, i in as_list(v).items {
			if i > 0 do strings.write_byte(b, ',')
			encode_val(b, x)
		}
		strings.write_string(b, "]}")
	case .Ctor:
		c := as_ctor(v)
		strings.write_string(b, `{"c":`)
		json_quote(b, c.ctor.name)
		strings.write_string(b, `,"a":[`)
		for x, i in c.args {
			if i > 0 do strings.write_byte(b, ',')
			encode_val(b, x)
		}
		strings.write_string(b, "]}")
	case .Rec:
		r := as_rec(v)
		strings.write_string(b, `{"r":{`)
		for name, i in r.shape.names {
			if i > 0 do strings.write_byte(b, ',')
			json_quote(b, name)
			strings.write_byte(b, ':')
			encode_val(b, r.vals[i])
		}
		strings.write_string(b, "}}")
	case .Clo, .Cont, .Ref, .Box, .Fiber, .Chan:
		strings.write_string(b, `{"u":0}`) // not data: never an input
	}
}

@(private)
json_quote :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for r in s {
		switch r {
		case '"':  strings.write_string(b, `\"`)
		case '\\': strings.write_string(b, `\\`)
		case '\n': strings.write_string(b, `\n`)
		case '\r': strings.write_string(b, `\r`)
		case '\t': strings.write_string(b, `\t`)
		case:
			if r < 0x20 do fmt.sbprintf(b, `\u%04x`, int(r))
			else do strings.write_rune(b, r)
		}
	}
	strings.write_byte(b, '"')
}

@(private)
decode_val :: proc(vm: ^VM, j: json.Value) -> (Val, bool) {
	o, ok := j.(json.Object)
	if !ok do return UNIT, false
	if x, has := o["i"]; has {
		#partial switch n in x {
		case json.Integer: return vint(n), true
		case json.Float:   return vint(i64(n)), true
		}
	}
	if x, has := o["f"]; has {
		#partial switch n in x {
		case json.Float:   return Val{tag = .Float, f = n}, true
		case json.Integer: return Val{tag = .Float, f = f64(n)}, true
		}
	}
	if x, has := o["b"]; has do if bv, isb := x.(json.Boolean); isb do return vbool(bool(bv)), true
	if x, has := o["s"]; has do if sv, iss := x.(json.String); iss do return vstr(string(sv)), true
	if _, has := o["u"]; has do return UNIT, true
	if x, has := o["l"]; has {
		arr, isa := x.(json.Array)
		if !isa do return UNIT, false
		items := gc_vals(len(arr))
		for a, i in arr {
			v, okv := decode_val(vm, a)
			if !okv do return UNIT, false
			items[i] = v
		}
		l := gc_new(List_O, .List)
		l.items = items
		return vptr(.List, l), true
	}
	if x, has := o["c"]; has {
		name, iss := x.(json.String)
		if !iss do return UNIT, false
		id, found := vm.p.ctor_ids[string(name)]
		if !found do return UNIT, false
		info := vm.p.ctors[id]
		c := gc_new(Ctor_O, .Ctor)
		c.ctor = info
		if arr, isa := o["a"].(json.Array); isa && info.arity > 0 {
			if len(arr) != info.arity do return UNIT, false
			c.args = gc_vals(info.arity)
			for a, i in arr {
				v, okv := decode_val(vm, a)
				if !okv do return UNIT, false
				c.args[i] = v
			}
		}
		return vptr(.Ctor, c), true
	}
	if x, has := o["r"]; has {
		fo, iso := x.(json.Object)
		if !iso do return UNIT, false
		names := make([dynamic]string, context.temp_allocator)
		for k in fo do append(&names, k)
		slice.sort(names[:])
		r := gc_new(Rec_O, .Rec)
		r.shape = intern_shape(&vm.p.shapes, names[:])
		r.vals = gc_vals(len(names))
		for name, i in names {
			v, okv := decode_val(vm, fo[name])
			if !okv do return UNIT, false
			r.vals[i] = v
		}
		return vptr(.Rec, r), true
	}
	_ = strconv.parse_int
	return UNIT, false
}
