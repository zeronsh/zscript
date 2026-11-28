package zvm

// Build-time evaluation (spec §12.1, register 152): top-level values are pure (their effect
// row is empty), so `zl build` evaluates each one once and the image carries the result; a
// program loaded from it starts with them computed, as Smalltalk images and V8 and Dart
// snapshots start. A value is kept only when it is plain data (numbers, strings, lists,
// records, constructor values, maps) and its evaluation finished within the fuel bound;
// anything else (a function, a defect, a long computation) stays lazy and runs on first use,
// exactly as without an image.

PREEVAL_FUEL :: 10_000_000 // instructions per value

// Evaluates the program's top-level values in a VM of its own. Returns how many it computed.
preevaluate :: proc(p: ^Program) -> int {
	if len(p.vals) == 0 do return 0
	vm := new(VM)
	vm_init(vm, p)
	vm.build_time = true
	defer vm_destroy(vm)
	n := 0
	for pr, id in p.vals {
		if p.val_state[id] == 2 do continue
		if (pr.file != 0 && len(pr.code) == 0) || is_stub(pr) do continue
		vm.defect = nil
		vm.fuel = PREEVAL_FUEL
		resize(&vm.frames, 0)
		p.val_state[id] = 1
		v, ok := run_proto(vm, pr, nil)
		if ok {
			p.val_cache[id] = v
			p.val_state[id] = 2
		} else {
			// a defect, or out of fuel: this value and any it was computing stay lazy
			for &st, j in p.val_state do if st == 1 {st = 0; p.val_cache[j] = UNIT}
			vm.defect = nil
			resize(&vm.frames, 0)
		}
	}
	for st, id in p.val_state {
		if st == 2 && is_plain_data(p.val_cache[id]) do n += 1
		else if st != 0 {
			p.val_state[id] = 0
			p.val_cache[id] = UNIT
		}
	}
	return n
}

// Numbers, strings, lists, records and constructor values all the way down.
is_plain_data :: proc(v: Val, depth := 0) -> bool {
	if depth > 10_000 do return false
	#partial switch v.tag {
	case .Unit, .Int, .Float, .Bool, .Str:
		return true
	case .List:
		for x in as_list(v).items do if !is_plain_data(x, depth + 1) do return false
		return true
	case .Rec:
		for x in as_rec(v).vals do if !is_plain_data(x, depth + 1) do return false
		return true
	case .Ctor:
		for x in as_ctor(v).args do if !is_plain_data(x, depth + 1) do return false
		return true
	}
	return false
}
