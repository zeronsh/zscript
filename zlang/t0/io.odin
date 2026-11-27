package t0

import "core:os"
import "core:slice"
import "core:strings"
import "../native"

// Host I/O root effects for the reference evaluator (identical to zvm/io.odin).

program_args: []string

ui_cells: map[i64][dynamic]Value
ui_key: i64
ui_cursor: int
ui_next_key: i64

@(private)
ctor :: proc(name: string, args: ..Value) -> Value {
	c := new(Ctor_V)
	c.name = name
	if len(args) > 0 {
		c.args = make([]Value, len(args))
		copy(c.args, args)
	}
	return c
}

@(private)
io_error :: proc(err: os.Error, path: string) -> Value {
	#partial switch e in err {
	case os.General_Error:
		#partial switch e {
		case .Not_Exist: return ctor("IoError.FileNotFound", path)
		}
	}
	if strings.contains(os.error_string(err), "ermission") do return ctor("IoError.AccessDenied", path)
	return ctor("IoError.IoFailed", strings.concatenate({path, ": ", os.error_string(err)}))
}

native_io :: proc(effect, op: string, args: []Value) -> (Value, bool) {
	switch effect {
	case "Fs":
		switch op {
		case "tryRead":
			path := args[0].(string)
			data, err := os.read_entire_file(path, context.allocator)
			if err != nil do return ctor("Result.Err", io_error(err, path)), true
			return ctor("Result.Ok", string(data)), true
		case "tryWrite":
			path := args[0].(string)
			err := os.write_entire_file(path, transmute([]u8)args[1].(string))
			if err != nil do return ctor("Result.Err", io_error(err, path)), true
			return ctor("Result.Ok", Unit_V{}), true
		case "exists":
			return os.exists(args[0].(string)), true
		case "tryOpen":
			path := args[0].(string)
			id, kind, msg := native.open(path, args[1].(string))
			switch kind {
			case .None:          return ctor("Result.Ok", ctor("File.FileHandle", i64(id))), true
			case .Not_Found:     return ctor("Result.Err", ctor("IoError.FileNotFound", path)), true
			case .Access_Denied: return ctor("Result.Err", ctor("IoError.AccessDenied", path)), true
			case .Failed:        return ctor("Result.Err", ctor("IoError.IoFailed", strings.concatenate({path, ": ", msg}))), true
			}
		case "readLine":
			line, ok, used := native.read_line(file_id(args[0]))
			if !used do return closed_file()
			if !ok do return ctor("Option.None"), true
			return ctor("Option.Some", line), true
		case "tryWriteTo":
			msg, used := native.write(file_id(args[0]), args[1].(string))
			if !used do return closed_file()
			if msg != "" do return ctor("Result.Err", ctor("IoError.IoFailed", msg)), true
			return ctor("Result.Ok", Unit_V{}), true
		case "tryList":
			dir := args[0].(string)
			entries, err := os.read_all_directory_by_path(dir, context.allocator)
			if err != nil do return ctor("Result.Err", io_error(err, dir)), true
			names := make([]string, len(entries))
			for e, i in entries do names[i] = strings.clone(e.name)
			slice.sort(names)
			l := new(List_V)
			l.items = make([]Value, len(names))
			for n, i in names do l.items[i] = n
			return ctor("Result.Ok", l), true
		}
	case "UiCells":
		switch op {
		case "newKey":
			ui_next_key += 1
			return ui_next_key, true
		case "begin":
			ui_key = args[0].(i64)
			ui_cursor = 0
			return Unit_V{}, true
		case "cell":
			list := ui_cells[ui_key]
			if ui_cursor < len(list) {
				v := list[ui_cursor]
				ui_cursor += 1
				return v, true
			}
			r := new(Ref_V)
			r.value = args[0]
			append(&list, r)
			ui_cells[ui_key] = list
			ui_cursor += 1
			return r, true
		}
	case "Stdin":
		switch op {
		case "readLine":
			line, ok := native.stdin_read_line()
			if !ok do return ctor("Option.None"), true
			return ctor("Option.Some", line), true
		case "readAll":
			return native.stdin_read_all(), true
		case "isTty":
			return native.stdin_is_tty(), true
		}
	case "Env":
		switch op {
		case "args":
			l := new(List_V)
			l.items = make([]Value, len(program_args))
			for a, i in program_args do l.items[i] = a
			return l, true
		case "get":
			v, found := os.lookup_env(args[0].(string), context.allocator)
			if !found do return ctor("Option.None"), true
			return ctor("Option.Some", v), true
		}
	}
	return nil, false
}

@(private)
file_id :: proc(v: Value) -> int {
	return int(v.(^Ctor_V).args[0].(i64))
}

// A use of a closed `File` (outside what the checker proves, spec §6.5): native_op turns it
// into defect Z0921.
CLOSED_FILE :: "$closed"

@(private)
closed_file :: proc() -> (Value, bool) {
	return CLOSED_FILE, true
}

// Closes every native resource inside `v` (spec §6.5), as zvm.close_resources does.
close_resources :: proc(v: Value) {
	#partial switch x in v {
	case ^Ctor_V:
		if x.name == "File.FileHandle" {
			native.close(int(x.args[0].(i64)))
			return
		}
		for a in x.args do close_resources(a)
	case ^Record_V:
		for f in x.vals do close_resources(f)
	case ^List_V:
		for e in x.items do close_resources(e)
	}
}
