package zvm

import "base:runtime"
import "core:os"
import "core:slice"
import "core:strings"
import "../native"

// Host I/O root effects (`Fs`, `Env`). Results are `Result`/`Option` values built from the
// program's own constructors, so the prelude wrappers can turn failures into `Fail<IoError>`.

program_args: []string // set by the host (`zl run file.zl -- args…`)

@(private)
ctor_val :: proc(vm: ^VM, name: string, args: ..Val) -> Val {
	p := vm.p
	info := p.ctors[p.ctor_ids[name]]
	c := gc_new(Ctor_O, .Ctor)
	c.ctor = info
	if len(args) > 0 {
		c.args = gc_vals(len(args))
		copy(c.args, args)
	}
	return vptr(.Ctor, c)
}

@(private)
io_error :: proc(vm: ^VM, err: os.Error, path: string) -> Val {
	#partial switch e in err {
	case os.General_Error:
		#partial switch e {
		case .Not_Exist: return ctor_val(vm, "IoError.FileNotFound", vstr(path))
		}
	}
	if strings.contains(os.error_string(err), "ermission") do return ctor_val(vm, "IoError.AccessDenied", vstr(path))
	return ctor_val(vm, "IoError.IoFailed", vstr(strings.concatenate({path, ": ", os.error_string(err)}, context.temp_allocator)))
}

native_io :: proc(vm: ^VM, effect, op: string, args: []Val) -> (Val, bool) {
	switch effect {
	case "Fs":
		switch op {
		case "tryRead":
			path := as_str(args[0])
			data, err := os.read_entire_file(path, context.temp_allocator)
			if err != nil do return ctor_val(vm, "Result.Err", io_error(vm, err, path)), true
			return ctor_val(vm, "Result.Ok", vstr(string(data))), true
		case "tryWrite":
			path := as_str(args[0])
			err := os.write_entire_file(path, transmute([]u8)as_str(args[1]))
			if err != nil do return ctor_val(vm, "Result.Err", io_error(vm, err, path)), true
			return ctor_val(vm, "Result.Ok", UNIT), true
		case "exists":
			return vbool(os.exists(as_str(args[0]))), true
		case "tryOpen":
			path := as_str(args[0])
			id, kind, msg := native.open(path, as_str(args[1]))
			switch kind {
			case .None:          return ctor_val(vm, "Result.Ok", ctor_val(vm, "File.FileHandle", vint(i64(id)))), true
			case .Not_Found:     return ctor_val(vm, "Result.Err", ctor_val(vm, "IoError.FileNotFound", vstr(path))), true
			case .Access_Denied: return ctor_val(vm, "Result.Err", ctor_val(vm, "IoError.AccessDenied", vstr(path))), true
			case .Failed:        return ctor_val(vm, "Result.Err", ctor_val(vm, "IoError.IoFailed", vstr(strings.concatenate({path, ": ", msg}, context.temp_allocator)))), true
			}
		case "readLine":
			line, ok, used := native.read_line(file_id(args[0]), context.temp_allocator)
			if !used do return closed_file(vm)
			if !ok do return ctor_val(vm, "Option.None"), true
			return ctor_val(vm, "Option.Some", vstr(line)), true
		case "tryWriteTo":
			msg, used := native.write(file_id(args[0]), as_str(args[1]))
			if !used do return closed_file(vm)
			if msg != "" do return ctor_val(vm, "Result.Err", ctor_val(vm, "IoError.IoFailed", vstr(msg))), true
			return ctor_val(vm, "Result.Ok", UNIT), true
		case "tryList":
			dir := as_str(args[0])
			entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
			if err != nil do return ctor_val(vm, "Result.Err", io_error(vm, err, dir)), true
			names := make([]string, len(entries), context.temp_allocator)
			for e, i in entries do names[i] = e.name
			slice.sort(names)
			items := gc_vals(len(names))
			for n, i in names do items[i] = vstr(n)
			return ctor_val(vm, "Result.Ok", new_list(items)), true
		}
	case "UiCells":
		switch op {
		case "newKey":
			vm.ui_next_key += 1
			return vint(vm.ui_next_key), true
		case "begin":
			vm.ui_key = args[0].i
			vm.ui_cursor = 0
			return UNIT, true
		case "cell":
			list := vm.ui_cells[vm.ui_key]
			if vm.ui_cursor < len(list) {
				v := list[vm.ui_cursor]
				vm.ui_cursor += 1
				return v, true
			}
			r := gc_new(Ref_O, .Ref)
			r.v = args[0]
			v := vptr(.Ref, r)
			if list == nil do list = make([dynamic]Val, runtime.heap_allocator())
			append(&list, v)
			vm.ui_cells[vm.ui_key] = list
			vm.ui_cursor += 1
			return v, true
		}
	case "Stdin":
		switch op {
		case "readLine":
			line, ok := native.stdin_read_line(context.temp_allocator)
			if !ok do return ctor_val(vm, "Option.None"), true
			return ctor_val(vm, "Option.Some", vstr(line)), true
		case "readAll":
			return vstr(native.stdin_read_all(context.temp_allocator)), true
		case "isTty":
			return vbool(native.stdin_is_tty()), true
		}
	case "Env":
		switch op {
		case "args":
			items := gc_vals(len(program_args))
			for a, i in program_args do items[i] = vstr(a)
			return new_list(items), true
		case "get":
			v, found := os.lookup_env(as_str(args[0]), context.temp_allocator)
			if !found do return ctor_val(vm, "Option.None"), true
			return ctor_val(vm, "Option.Some", vstr(v)), true
		}
	}
	fail(vm, "Z0911", "internal: no native implementation of `%s.%s`", effect, op)
	return UNIT, false
}

// The handle number inside a `File` value (`FileHandle(Int)`).
file_id :: proc(v: Val) -> int {
	return int(as_ctor(v).args[0].i)
}

@(private)
closed_file :: proc(vm: ^VM) -> (Val, bool) {
	fail(vm, "Z0921", "this file is already closed")
	return UNIT, false
}

// Closes every native resource inside `v` (spec §6.5): a `File`, or one inside a record,
// variant or list. The checker inserts this where an owner's scope ends.
close_resources :: proc(v: Val) {
	#partial switch v.tag {
	case .Ctor:
		c := as_ctor(v)
		if c.ctor.name == "File.FileHandle" {
			native.close(int(c.args[0].i))
			return
		}
		for a in c.args do close_resources(a)
	case .Rec:
		r := as_rec(v)
		for x in r.vals do close_resources(x)
	case .List:
		for x in as_list(v).items do close_resources(x)
	}
}
