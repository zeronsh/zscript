package t0

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import "../native"

// Host I/O root effects for the reference evaluator (identical to zvm/io.odin).

program_args: []string

ui_cells: map[i64]map[string]Value // per mount, by call site (zvm/io.odin)
ui_seen: map[string]int
ui_key: i64
ui_next_key: i64

// Prelude types a program shadows (check/shadow.odin): natives build the prelude's values.
prelude_shadowed_types: map[string]string

@(private)
ctor :: proc(name: string, args: ..Value) -> Value {
	c := new(Ctor_V)
	c.name = name
	if len(prelude_shadowed_types) > 0 {
		if dot := strings.index_byte(name, '.'); dot > 0 {
			if nn, ok := prelude_shadowed_types[name[:dot]]; ok do c.name = strings.concatenate({nn, name[dot:]})
		}
	}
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
		case "tryReadBytes":
			path := args[0].(string)
			data, err := os.read_entire_file(path, context.allocator)
			if err != nil do return ctor("Result.Err", io_error(err, path)), true
			return ctor("Result.Ok", ctor("Bytes.BytesData", string(data))), true
		case "tryWriteBytes":
			path := args[0].(string)
			err := os.write_entire_file(path, transmute([]u8)args[1].(^Ctor_V).args[0].(string))
			if err != nil do return ctor("Result.Err", io_error(err, path)), true
			return ctor("Result.Ok", Unit_V{}), true
		case "tryAppend":
			k, m := native.fs_append(args[0].(string), args[1].(string))
			return unit_result(k, m, args[0].(string)), true
		case "tryStat":
			st, k, m := native.fs_stat(args[0].(string))
			if k != .None do return ctor("Result.Err", fs_err_val(k, m, args[0].(string))), true
			return ctor("Result.Ok", ctor("StatData.StatData", st.size, i64(st.kind), st.modified, st.mode)), true
		case "tryMkdir":
			k, m := native.fs_mkdir(args[0].(string), args[1].(bool))
			return unit_result(k, m, args[0].(string)), true
		case "tryRemove":
			k, m := native.fs_remove(args[0].(string), args[1].(bool))
			return unit_result(k, m, args[0].(string)), true
		case "tryTempDir", "tryTempFile":
			path: string
			k: native.Fs_Error
			m: string
			if op == "tryTempDir" do path, k, m = native.fs_temp_dir()
			else do path, k, m = native.fs_temp_file()
			if k != .None do return unit_result(k, m, "temporary"), true
			return ctor("Result.Ok", ctor(op == "tryTempDir" ? "TempDir.TempDirHandle" : "TempFile.TempFileHandle", path)), true
		case "trySymlink":
			k, m := native.fs_symlink(args[0].(string), args[1].(string))
			return unit_result(k, m, args[1].(string)), true
		case "tryReadLink":
			t, k, m := native.fs_read_link(args[0].(string))
			if k != .None do return unit_result(k, m, args[0].(string)), true
			return ctor("Result.Ok", t), true
		case "tryWatch":
			id, k, m := native.watch_open(args[0].(string))
			if k != .None do return unit_result(k, m, args[0].(string)), true
			return ctor("Result.Ok", ctor("Watcher.WatcherHandle", i64(id))), true
		case "tryRename":
			k, m := native.fs_rename(args[0].(string), args[1].(string))
			return unit_result(k, m, args[0].(string)), true
		case "tryCopy":
			k, m := native.fs_copy(args[0].(string), args[1].(string))
			return unit_result(k, m, args[0].(string)), true
		case "cwd":
			return native.fs_cwd(), true
		case "glob":
			paths, _, _ := native.fs_glob(args[0].(string))
			l := new(List_V)
			items := make([]Value, len(paths))
			for p, i in paths do items[i] = p
			l.items = items
			return l, true
		case "tryOpen":
			path := args[0].(string)
			id, kind, msg := native.open(path, args[1].(string))
			switch kind {
			case .None:          return ctor("Result.Ok", ctor("File.FileHandle", i64(id))), true
			case .Not_Found:     return ctor("Result.Err", ctor("IoError.FileNotFound", path)), true
			case .Access_Denied: return ctor("Result.Err", ctor("IoError.AccessDenied", path)), true
			case .Failed:        return ctor("Result.Err", ctor("IoError.IoFailed", strings.concatenate({path, ": ", msg}))), true
			}
		case "fileReadLine":
			line, ok, used := native.read_line(file_id(args[0]))
			if !used do return closed_file()
			if !ok do return ctor("Option.None"), true
			return ctor("Option.Some", line), true
		case "fileRead":
			data, ok, used := native.read_bytes(file_id(args[0]), int(max(args[1].(i64), 1)))
			if !used do return closed_file()
			if !ok do return ctor("Option.None"), true
			return ctor("Option.Some", ctor("Bytes.BytesData", data)), true
		case "fileWrite":
			msg, used := native.write(file_id(args[0]), args[1].(^Ctor_V).args[0].(string))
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
			clear(&ui_seen)
			return Unit_V{}, true
		case "cell", "cellAt":
			site := op == "cellAt" ? args[1].(string) : ""
			n := ui_seen[site]
			ui_seen[site] = n + 1
			key := n == 0 ? site : fmt.tprintf("%s#%d", site, n)
			cells := ui_cells[ui_key]
			if v, ok := cells[key]; ok do return v, true
			r := new(Ref_V)
			r.value = args[0]
			if cells == nil do cells = make(map[string]Value)
			cells[strings.clone(key)] = r
			ui_cells[ui_key] = cells
			return r, true
		}
	case "Eval":
		if op == "tryCompile" {
			if native.eval_compile == nil do return ctor("Result.Err", ctor("CompileError.CompileFailed", "this host does not provide Eval")), true
			id, diags := native.eval_compile(args[0].(string), args[1].(string))
			if id < 0 do return ctor("Result.Err", ctor("CompileError.CompileFailed", diags)), true
			return ctor("Result.Ok", ctor("Module.ModuleHandle", i64(id))), true
		}
	case "Net":
		switch op {
		case "tryConnect":
			id, err, msg := native.net_connect_start(args[0].(string), int(args[1].(i64)))
			if err != .None do return ctor("Result.Err", net_error_val(err, msg)), true
			return ctor("Result.Ok", i64(id)), true
		case "tryListen":
			id, err, msg := native.net_listen(args[0].(string), int(args[1].(i64)))
			if err != .None do return ctor("Result.Err", net_error_val(err, msg)), true
			return ctor("Result.Ok", ctor("Listener.ListenerHandle", i64(id))), true
		case "tryListenTls":
			id, err, msg := native.net_listen_tls(args[0].(string), int(args[1].(i64)), args[2].(string), args[3].(string), t0_tls_config(args[4]))
			if err != .None do return ctor("Result.Err", net_error_val(err, msg)), true
			return ctor("Result.Ok", ctor("Listener.ListenerHandle", i64(id))), true
		case "poolTake":
			return i64(native.net_pool_take(args[0].(string))), true
		case "poolPut":
			return native.net_pool_put(int(args[0].(i64)), args[1].(string)), true
		case "tryUnix":
			id, err, msg := native.unix_connect(args[0].(string))
			if err != .None do return ctor("Result.Err", net_error_val(err, msg)), true
			return ctor("Result.Ok", ctor("Socket.SocketHandle", i64(id))), true
		case "tryListenUnix":
			id, err, msg := native.unix_listen(args[0].(string))
			if err != .None do return ctor("Result.Err", net_error_val(err, msg)), true
			return ctor("Result.Ok", ctor("Listener.ListenerHandle", i64(id))), true
		case "tryUdp":
			id, err, msg := native.udp_bind(args[0].(string), int(args[1].(i64)))
			if err != .None do return ctor("Result.Err", net_error_val(err, msg)), true
			return ctor("Result.Ok", ctor("UdpSocket.UdpHandle", i64(id))), true
		}
	case "Process":
		switch op {
		case "pid":
			return i64(os.get_pid()), true
		case "trySpawn":
			l := args[1].(^List_V)
			argv := make([]string, len(l.items))
			for x, i in l.items do argv[i] = x.(string)
			el := args[3].(^List_V)
			envs := make([]string, len(el.items))
			for x, i in el.items do envs[i] = x.(string)
			cmd := args[0].(string)
			id, perr, msg := native.child_spawn(cmd, argv, args[2].(string), envs)
			switch perr {
			case .None:          return ctor("Result.Ok", ctor("Child.ChildHandle", i64(id))), true
			case .Not_Found:     return ctor("Result.Err", ctor("ProcessError.ProgramNotFound", cmd)), true
			case .Access_Denied: return ctor("Result.Err", ctor("ProcessError.NotPermitted", cmd)), true
			case .Timed_Out, .Failed: return ctor("Result.Err", ctor("ProcessError.SpawnFailed", strings.concatenate({cmd, ": ", msg}))), true
			}
		}
	case "Random":
		switch op {
		case "int":   return native.random_int(args[0].(i64), args[1].(i64)), true
		case "float": return native.random_float(), true
		case "secureBytes": return ctor("Bytes.BytesData", native.secure_bytes(args[0].(i64))), true
		}
	case "Clock":
		switch op {
		case "now":       return ctor("Time.Time", time.to_unix_nanoseconds(time.now())), true
		case "monotonic": return ctor("Instant.Instant", i64(time.tick_now()._nsec)), true
		case "utcOffset": return native.utc_offset(args[0].(^Ctor_V).args[0].(i64)), true
		case "zoneData":
			data, ok := native.tz_load(args[0].(string))
			if !ok do return ctor("Option.None"), true
			return ctor("Option.Some", ctor("Bytes.BytesData", data)), true
		}
	case "Stdin":
		switch op {
		case "readLine":
			line, ok := native.stdin_read_line()
			if !ok do return ctor("Option.None"), true
			return ctor("Option.Some", line), true
		case "readAll":
			return native.stdin_read_all(), true
		case "read":
			data := native.stdin_read(int(max(args[0].(i64), 1)))
			if data == "" do return ctor("Option.None"), true
			return ctor("Option.Some", ctor("Bytes.BytesData", data)), true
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
		switch x.name {
		case "TempDir.TempDirHandle":   native.fs_remove(x.args[0].(string), true); return
		case "TempFile.TempFileHandle": native.fs_remove(x.args[0].(string), false); return
		case "Watcher.WatcherHandle":   native.watch_close(int(x.args[0].(i64))); return
		case "Module.ModuleHandle":     if native.eval_close != nil do native.eval_close(int(x.args[0].(i64))); return
		}
		if x.name == "Child.ChildHandle" {
			native.child_close(int(x.args[0].(i64)))
			return
		}
		if x.name == "Socket.SocketHandle" || x.name == "Listener.ListenerHandle" || x.name == "UdpSocket.UdpHandle" {
			native.sock_close(int(x.args[0].(i64)))
			return
		}
		for a in x.args do close_resources(a)
	case ^Record_V:
		for f in x.vals do close_resources(f)
	case ^List_V:
		for e in x.items do close_resources(e)
	case ^Chan_T:
		for e in x.items[min(x.head, len(x.items)):] do close_resources(e)
	case ^Ref_V:
		close_resources(x.value)
	}
}

@(private)
fs_err_val :: proc(k: native.Fs_Error, msg, path: string) -> Value {
	switch k {
	case .None, .Failed:
	case .Not_Found:       return ctor("IoError.FileNotFound", path)
	case .Access_Denied:   return ctor("IoError.AccessDenied", path)
	case .Already_Exists:  return ctor("IoError.AlreadyExists", path)
	case .Not_A_Directory: return ctor("IoError.NotADirectory", path)
	}
	return ctor("IoError.IoFailed", strings.concatenate({path, ": ", msg}))
}

@(private)
unit_result :: proc(k: native.Fs_Error, msg, path: string) -> Value {
	if k == .None do return ctor("Result.Ok", Unit_V{})
	return ctor("Result.Err", fs_err_val(k, msg, path))
}

@(private)
net_error_val :: proc(err: native.Net_Err, msg: string) -> Value {
	name := "NetError.ConnectFailed"
	#partial switch err {
	case .Dns:     name = "NetError.DnsFailed"
	case .Refused: name = "NetError.ConnectionRefused"
	case .Bind:    name = "NetError.BindFailed"
	case .Tls:     name = "NetError.TlsFailed"
	}
	return ctor(name, msg)
}

// A `TlsOptions` record as the native layer's configuration.
t0_tls_config :: proc(v: Value) -> native.Tls_Config {
	cfg: native.Tls_Config
	r, ok := v.(^Record_V)
	if !ok do return cfg
	if x, has := record_get(r, "alpn"); has {
		if l, isl := x.(^List_V); isl {
			names := make([]string, len(l.items), context.temp_allocator)
			for it, i in l.items do names[i] = it.(string)
			cfg.alpn = names
		}
	}
	if x, has := record_get(r, "cert"); has do cfg.cert = x.(string)
	if x, has := record_get(r, "key"); has do cfg.key = x.(string)
	if x, has := record_get(r, "roots"); has do cfg.roots = x.(string)
	if x, has := record_get(r, "requireClientCert"); has do cfg.require_client_cert = x.(bool)
	return cfg
}
