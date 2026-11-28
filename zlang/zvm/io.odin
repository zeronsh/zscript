package zvm

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import "../native"

// Host I/O root effects (`Fs`, `Env`). Results are `Result`/`Option` values built from the
// program's own constructors, so the prelude wrappers can turn failures into `Fail<IoError>`.

program_args: []string // set by the host (`zl run file.zl -- args…`)

@(private)
ctor_val :: proc(vm: ^VM, name: string, args: ..Val) -> Val {
	p := vm.p
	id, found := p.ctor_ids[name]
	// natives build the prelude's values, also when a program shadows the type's name
	if dot := strings.index_byte(name, '.'); dot > 0 && p.has_shadowed {
		if pid, ok := p.ctor_ids[strings.concatenate({name[:dot], "@prelude", name[dot:]}, context.temp_allocator)]; ok do id, found = pid, true
	}
	_ = found
	info := p.ctors[id]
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
			v, err := read_file_val(path)
			if err != nil do return ctor_val(vm, "Result.Err", io_error(vm, err, path)), true
			return ctor_val(vm, "Result.Ok", v), true
		case "tryWrite":
			path := as_str(args[0])
			err := os.write_entire_file(path, transmute([]u8)as_str(args[1]))
			if err != nil do return ctor_val(vm, "Result.Err", io_error(vm, err, path)), true
			return ctor_val(vm, "Result.Ok", UNIT), true
		case "exists":
			return vbool(os.exists(as_str(args[0]))), true
		case "tryReadBytes":
			path := as_str(args[0])
			v, err := read_file_val(path)
			if err != nil do return ctor_val(vm, "Result.Err", io_error(vm, err, path)), true
			return ctor_val(vm, "Result.Ok", ctor_val(vm, "Bytes.BytesData", v)), true
		case "tryWriteBytes":
			path := as_str(args[0])
			err := os.write_entire_file(path, transmute([]u8)as_str(as_ctor(args[1]).args[0]))
			if err != nil do return ctor_val(vm, "Result.Err", io_error(vm, err, path)), true
			return ctor_val(vm, "Result.Ok", UNIT), true
		case "tryAppend":
			k, m := native.fs_append(as_str(args[0]), as_str(args[1]))
			return unit_result(vm, k, m, as_str(args[0])), true
		case "tryStat":
			st, k, m := native.fs_stat(as_str(args[0]))
			if k != .None do return ctor_val(vm, "Result.Err", fs_err_val(vm, k, m, as_str(args[0]))), true
			data := ctor_val(vm, "StatData.StatData", vint(st.size), vint(i64(st.kind)), vint(st.modified), vint(st.mode))
			return ctor_val(vm, "Result.Ok", data), true
		case "tryMkdir":
			k, m := native.fs_mkdir(as_str(args[0]), args[1].b)
			return unit_result(vm, k, m, as_str(args[0])), true
		case "tryRemove":
			k, m := native.fs_remove(as_str(args[0]), args[1].b)
			return unit_result(vm, k, m, as_str(args[0])), true
		case "tryTempDir", "tryTempFile":
			path: string
			k: native.Fs_Error
			m: string
			if op == "tryTempDir" do path, k, m = native.fs_temp_dir(context.temp_allocator)
			else do path, k, m = native.fs_temp_file(context.temp_allocator)
			if k != .None do return unit_result(vm, k, m, "temporary"), true
			return ctor_val(vm, "Result.Ok", ctor_val(vm, op == "tryTempDir" ? "TempDir.TempDirHandle" : "TempFile.TempFileHandle", vstr(path))), true
		case "trySymlink":
			k, m := native.fs_symlink(as_str(args[0]), as_str(args[1]))
			return unit_result(vm, k, m, as_str(args[1])), true
		case "tryReadLink":
			t, k, m := native.fs_read_link(as_str(args[0]), context.temp_allocator)
			if k != .None do return unit_result(vm, k, m, as_str(args[0])), true
			return ctor_val(vm, "Result.Ok", vstr(t)), true
		case "tryWatch":
			id, k, m := native.watch_open(as_str(args[0]))
			if k != .None do return unit_result(vm, k, m, as_str(args[0])), true
			return ctor_val(vm, "Result.Ok", ctor_val(vm, "Watcher.WatcherHandle", vint(i64(id)))), true
		case "tryRename":
			k, m := native.fs_rename(as_str(args[0]), as_str(args[1]))
			return unit_result(vm, k, m, as_str(args[0])), true
		case "tryCopy":
			k, m := native.fs_copy(as_str(args[0]), as_str(args[1]))
			return unit_result(vm, k, m, as_str(args[0])), true
		case "cwd":
			return vstr(native.fs_cwd(context.temp_allocator)), true
		case "glob":
			paths, _, _ := native.fs_glob(as_str(args[0]), context.temp_allocator)
			items := gc_vals(len(paths))
			for p, i in paths do items[i] = vstr(p)
			return new_list(items), true
		case "tryOpen":
			path := as_str(args[0])
			id, kind, msg := native.open(path, as_str(args[1]))
			switch kind {
			case .None:          return ctor_val(vm, "Result.Ok", ctor_val(vm, "File.FileHandle", vint(i64(id)))), true
			case .Not_Found:     return ctor_val(vm, "Result.Err", ctor_val(vm, "IoError.FileNotFound", vstr(path))), true
			case .Access_Denied: return ctor_val(vm, "Result.Err", ctor_val(vm, "IoError.AccessDenied", vstr(path))), true
			case .Failed:        return ctor_val(vm, "Result.Err", ctor_val(vm, "IoError.IoFailed", vstr(strings.concatenate({path, ": ", msg}, context.temp_allocator)))), true
			}
		case "fileReadLine":
			line, ok, used := native.read_line(file_id(args[0]), context.temp_allocator)
			if !used do return closed_file(vm)
			if !ok do return ctor_val(vm, "Option.None"), true
			return ctor_val(vm, "Option.Some", vstr(line)), true
		case "fileRead":
			data, ok, used := native.read_bytes(file_id(args[0]), int(max(args[1].i, 1)), context.temp_allocator)
			if !used do return closed_file(vm)
			if !ok do return ctor_val(vm, "Option.None"), true
			return ctor_val(vm, "Option.Some", ctor_val(vm, "Bytes.BytesData", vstr(data))), true
		case "fileWrite":
			msg, used := native.write(file_id(args[0]), as_str(as_ctor(args[1]).args[0]))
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
			clear(&vm.ui_seen)
			return UNIT, true
		case "cell", "cellAt":
			// found by site (`cellAt`, which the compiler writes for every `cell` call of the
			// program), repeats at one site in this render by their order. A site is a constant
			// of the running code, alive through the render, so `ui_seen` borrows it.
			site := op == "cellAt" ? as_str(args[1]) : ""
			n := vm.ui_seen[site]
			vm.ui_seen[site] = n + 1
			key := n == 0 ? site : fmt.tprintf("%s#%d", site, n)
			cells := vm.ui_cells[vm.ui_key]
			if v, ok := cells[key]; ok do return v, true
			r := gc_new(Ref_O, .Ref)
			r.v = args[0]
			v := vptr(.Ref, r)
			if cells == nil do cells = make(map[string]Val, 8, runtime.heap_allocator())
			cells[strings.clone(key, runtime.heap_allocator())] = v
			vm.ui_cells[vm.ui_key] = cells
			return v, true
		}
	case "Eval":
		if op == "tryCompile" {
			if native.eval_compile == nil do return ctor_val(vm, "Result.Err", ctor_val(vm, "CompileError.CompileFailed", vstr("this host does not provide Eval"))), true
			id, diags := native.eval_compile(as_str(args[0]), as_str(args[1]))
			if id < 0 do return ctor_val(vm, "Result.Err", ctor_val(vm, "CompileError.CompileFailed", vstr(diags))), true
			return ctor_val(vm, "Result.Ok", ctor_val(vm, "Module.ModuleHandle", vint(i64(id)))), true
		}
	case "Net":
		switch op {
		case "tryConnect":
			id, err, msg := native.net_connect_start(as_str(args[0]), int(args[1].i))
			if err != .None do return ctor_val(vm, "Result.Err", net_error_val(vm, err, msg)), true
			return ctor_val(vm, "Result.Ok", vint(i64(id))), true
		case "tryListen":
			id, err, msg := native.net_listen(as_str(args[0]), int(args[1].i))
			if err != .None do return ctor_val(vm, "Result.Err", net_error_val(vm, err, msg)), true
			return ctor_val(vm, "Result.Ok", ctor_val(vm, "Listener.ListenerHandle", vint(i64(id)))), true
		case "tryListenTls":
			id, err, msg := native.net_listen_tls(as_str(args[0]), int(args[1].i), as_str(args[2]), as_str(args[3]), tls_config(args[4]))
			if err != .None do return ctor_val(vm, "Result.Err", net_error_val(vm, err, msg)), true
			return ctor_val(vm, "Result.Ok", ctor_val(vm, "Listener.ListenerHandle", vint(i64(id)))), true
		case "poolTake":
			return vint(i64(native.net_pool_take(as_str(args[0])))), true
		case "poolPut":
			return vbool(native.net_pool_put(int(args[0].i), as_str(args[1]))), true
		case "tryUnix":
			id, err, msg := native.unix_connect(as_str(args[0]))
			if err != .None do return ctor_val(vm, "Result.Err", net_error_val(vm, err, msg)), true
			return ctor_val(vm, "Result.Ok", ctor_val(vm, "Socket.SocketHandle", vint(i64(id)))), true
		case "tryListenUnix":
			id, err, msg := native.unix_listen(as_str(args[0]))
			if err != .None do return ctor_val(vm, "Result.Err", net_error_val(vm, err, msg)), true
			return ctor_val(vm, "Result.Ok", ctor_val(vm, "Listener.ListenerHandle", vint(i64(id)))), true
		case "tryUdp":
			id, err, msg := native.udp_bind(as_str(args[0]), int(args[1].i))
			if err != .None do return ctor_val(vm, "Result.Err", net_error_val(vm, err, msg)), true
			return ctor_val(vm, "Result.Ok", ctor_val(vm, "UdpSocket.UdpHandle", vint(i64(id)))), true
		}
	case "Process":
		switch op {
		case "pid":
			return vint(i64(os.get_pid())), true
		case "trySpawn":
			l := as_list(args[1])
			argv := make([]string, len(l.items), context.temp_allocator)
			for x, i in l.items do argv[i] = as_str(x)
			el := as_list(args[3])
			envs := make([]string, len(el.items), context.temp_allocator)
			for x, i in el.items do envs[i] = as_str(x)
			cmd := as_str(args[0])
			id, perr, msg := native.child_spawn(cmd, argv, as_str(args[2]), envs)
			switch perr {
			case .None:          return ctor_val(vm, "Result.Ok", ctor_val(vm, "Child.ChildHandle", vint(i64(id)))), true
			case .Not_Found:     return ctor_val(vm, "Result.Err", ctor_val(vm, "ProcessError.ProgramNotFound", vstr(cmd))), true
			case .Access_Denied: return ctor_val(vm, "Result.Err", ctor_val(vm, "ProcessError.NotPermitted", vstr(cmd))), true
			case .Timed_Out, .Failed: return ctor_val(vm, "Result.Err", ctor_val(vm, "ProcessError.SpawnFailed", vstr(strings.concatenate({cmd, ": ", msg}, context.temp_allocator)))), true
			}
		}
	case "Random":
		switch op {
		case "int":   return vint(native.random_int(args[0].i, args[1].i)), true
		case "float": return vfloat(native.random_float()), true
		case "secureBytes": return ctor_val(vm, "Bytes.BytesData", vstr(native.secure_bytes(args[0].i, context.temp_allocator))), true
		}
	case "Clock":
		switch op {
		case "now":       return ctor_val(vm, "Time.Time", vint(time.to_unix_nanoseconds(time.now()))), true
		case "monotonic": return ctor_val(vm, "Instant.Instant", vint(i64(time.tick_now()._nsec))), true
		case "utcOffset": return vint(native.utc_offset(as_ctor(args[0]).args[0].i)), true
		case "zoneData":
			data, ok := native.tz_load(as_str(args[0]), context.temp_allocator)
			if !ok do return ctor_val(vm, "Option.None"), true
			return ctor_val(vm, "Option.Some", ctor_val(vm, "Bytes.BytesData", vstr(data))), true
		}
	case "Stdin":
		switch op {
		case "readLine":
			line, ok := native.stdin_read_line(context.temp_allocator)
			if !ok do return ctor_val(vm, "Option.None"), true
			return ctor_val(vm, "Option.Some", vstr(line)), true
		case "readAll":
			return vstr(native.stdin_read_all(context.temp_allocator)), true
		case "read":
			data := native.stdin_read(int(max(args[0].i, 1)), context.temp_allocator)
			if data == "" do return ctor_val(vm, "Option.None"), true
			return ctor_val(vm, "Option.Some", ctor_val(vm, "Bytes.BytesData", vstr(data))), true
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
		switch c.ctor.name {
		case "TempDir.TempDirHandle":   native.fs_remove(as_str(c.args[0]), true); return
		case "TempFile.TempFileHandle": native.fs_remove(as_str(c.args[0]), false); return
		case "Watcher.WatcherHandle":   native.watch_close(int(c.args[0].i)); return
		case "Module.ModuleHandle":     if native.eval_close != nil do native.eval_close(int(c.args[0].i)); return
		}
		if c.ctor.name == "Child.ChildHandle" {
			native.child_close(int(c.args[0].i))
			return
		}
		if c.ctor.name == "Socket.SocketHandle" || c.ctor.name == "Listener.ListenerHandle" || c.ctor.name == "UdpSocket.UdpHandle" {
			native.sock_close(int(c.args[0].i))
			return
		}
		for a in c.args do close_resources(a)
	case .Rec:
		r := as_rec(v)
		for x in r.vals do close_resources(x)
	case .List:
		for x in as_list(v).items do close_resources(x)
	case .Ref:
		close_resources((^Ref_O)(v.p).v)
	case .Chan:
		// a channel's owner is done with it: resources still queued in it close with it
		ch := (^Chan_O)(v.p)
		for x in ch.items[min(ch.head, len(ch.items)):] do close_resources(x)
	}
}

@(private)
fs_err_val :: proc(vm: ^VM, k: native.Fs_Error, msg, path: string) -> Val {
	switch k {
	case .None, .Failed:
	case .Not_Found:       return ctor_val(vm, "IoError.FileNotFound", vstr(path))
	case .Access_Denied:   return ctor_val(vm, "IoError.AccessDenied", vstr(path))
	case .Already_Exists:  return ctor_val(vm, "IoError.AlreadyExists", vstr(path))
	case .Not_A_Directory: return ctor_val(vm, "IoError.NotADirectory", vstr(path))
	}
	return ctor_val(vm, "IoError.IoFailed", vstr(strings.concatenate({path, ": ", msg}, context.temp_allocator)))
}

@(private)
unit_result :: proc(vm: ^VM, k: native.Fs_Error, msg, path: string) -> Val {
	if k == .None do return ctor_val(vm, "Result.Ok", UNIT)
	return ctor_val(vm, "Result.Err", fs_err_val(vm, k, msg, path))
}

@(private)
net_error_val :: proc(vm: ^VM, err: native.Net_Err, msg: string) -> Val {
	name := "NetError.ConnectFailed"
	#partial switch err {
	case .Dns:     name = "NetError.DnsFailed"
	case .Refused: name = "NetError.ConnectionRefused"
	case .Bind:    name = "NetError.BindFailed"
	case .Tls:     name = "NetError.TlsFailed"
	}
	return ctor_val(vm, name, vstr(msg))
}

// A file's contents as a string value, read straight into its heap block: no intermediate
// buffer, so reading a file costs its size once. Files whose size `stat` doesn't know (`/proc`)
// are read the general way.
read_file_val :: proc(path: string) -> (Val, os.Error) {
	f, err := os.open(path)
	if err != nil do return UNIT, err
	defer os.close(f)
	size, serr := os.file_size(f)
	if serr != nil || size <= 0 || size > i64(max(u32)) {
		data, rerr := os.read_entire_file(f, context.temp_allocator)
		if rerr != nil do return UNIT, rerr
		return vstr(string(data)), nil
	}
	n := int(size)
	p := gc_block(.Raw, n, n)
	buf := ([^]u8)(p)[:n]
	got := 0
	for got < n {
		k, e := os.read(f, buf[got:])
		if e != nil && e != .EOF do return UNIT, e
		if k <= 0 do break
		got += k
	}
	header_of(p).used = u32(got)
	o := gc_new(Str_O, .Str)
	o.s = got == 0 ? "" : string(buf[:got])
	return vptr(.Str, o), nil
}

// A `TlsOptions` record as the native layer's configuration (its strings stay the VM's).
tls_config :: proc(v: Val) -> native.Tls_Config {
	cfg: native.Tls_Config
	if v.tag != .Rec do return cfg
	r := as_rec(v)
	if x, ok := rec_get(r, "alpn"); ok && x.tag == .List {
		items := as_list(x).items
		names := make([]string, len(items), context.temp_allocator)
		for it, i in items do names[i] = as_str(it)
		cfg.alpn = names
	}
	if x, ok := rec_get(r, "cert"); ok do cfg.cert = as_str(x)
	if x, ok := rec_get(r, "key"); ok do cfg.key = as_str(x)
	if x, ok := rec_get(r, "roots"); ok do cfg.roots = as_str(x)
	if x, ok := rec_get(r, "requireClientCert"); ok do cfg.require_client_cert = x.b
	return cfg
}
