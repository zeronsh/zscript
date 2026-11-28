package native

import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

// Filesystem operations behind the `Fs` root effect (spec §20.2), shared by both engines.
// Each returns an error kind and message the engines turn into `IoError` constructors.

Fs_Error :: enum {
	None,
	Not_Found,
	Access_Denied,
	Already_Exists,
	Not_A_Directory,
	Failed,
}

fs_error :: proc(err: os.Error) -> (Fs_Error, string) {
	if err == nil do return .None, ""
	#partial switch e in err {
	case os.General_Error:
		#partial switch e {
		case .Not_Exist:     return .Not_Found, ""
		case .Exist:         return .Already_Exists, ""
		case .Invalid_Dir:   return .Not_A_Directory, ""
		}
	}
	s := os.error_string(err)
	if strings.contains(s, "ermission") do return .Access_Denied, ""
	if strings.contains(s, "not a directory") || strings.contains(s, "Not a directory") do return .Not_A_Directory, ""
	if strings.contains(s, "exists") do return .Already_Exists, ""
	return .Failed, s
}

File_Kind :: enum {
	File,
	Dir,
	Symlink,
	Other,
}

Stat :: struct {
	size:     i64,
	kind:     File_Kind,
	modified: i64, // nanoseconds since the Unix epoch
	mode:     i64,
}

fs_stat :: proc(path: string) -> (Stat, Fs_Error, string) {
	fi, err := os.lstat(path, context.temp_allocator)
	if err != nil {
		k, m := fs_error(err)
		return {}, k, m
	}
	st := Stat{size = fi.size, modified = time.to_unix_nanoseconds(fi.modification_time), mode = i64(transmute(u32)fi.mode) & 0o7777}
	#partial switch fi.type {
	case .Regular:   st.kind = .File
	case .Directory: st.kind = .Dir
	case .Symlink:   st.kind = .Symlink
	case:            st.kind = .Other
	}
	return st, .None, ""
}

fs_mkdir :: proc(path: string, all: bool) -> (Fs_Error, string) {
	if all do return fs_error(os.make_directory_all(path))
	return fs_error(os.make_directory(path))
}

fs_remove :: proc(path: string, all: bool) -> (Fs_Error, string) {
	if all {
		if !os.exists(path) do return .None, "" // removing what isn't there is done
		return fs_error(os.remove_all(path))
	}
	return fs_error(os.remove(path))
}

fs_rename :: proc(from, to: string) -> (Fs_Error, string) {
	return fs_error(os.rename(from, to))
}

fs_copy :: proc(from, to: string) -> (Fs_Error, string) {
	return fs_error(os.copy_file(to, from))
}

fs_append :: proc(path, text: string) -> (Fs_Error, string) {
	f, err := os.open(path, {.Write, .Create, .Append})
	if err != nil do return fs_error(err)
	defer os.close(f)
	_, werr := os.write(f, transmute([]u8)text)
	return fs_error(werr)
}

fs_cwd :: proc(allocator := context.allocator) -> string {
	d, _ := os.get_working_directory(allocator)
	return d
}

// Paths matching `pattern`, sorted. Segments use `*`, `?` and `[...]` (os.match); a segment
// that is exactly `**` matches any number of directories, including none.
fs_glob :: proc(pattern: string, allocator := context.allocator) -> (out: [dynamic]string, kind: Fs_Error, msg: string) {
	out = make([dynamic]string, allocator)
	absolute := strings.has_prefix(pattern, "/")
	segs := strings.split(strings.trim_prefix(pattern, "/"), "/", context.temp_allocator)
	walk(absolute ? "/" : "", segs, &out, allocator)
	slice.sort(out[:])
	// `a/**/b` can reach the same path twice: keep each once
	w := 0
	for p, i in out {
		if i > 0 && p == out[w - 1] do continue
		out[w] = p
		w += 1
	}
	resize(&out, w)
	return out, .None, ""

	join :: proc(dir, name: string, allocator := context.allocator) -> string {
		if dir == "" do return strings.clone(name, allocator)
		if strings.has_suffix(dir, "/") do return strings.concatenate({dir, name}, allocator)
		return strings.concatenate({dir, "/", name}, allocator)
	}
	walk :: proc(dir: string, segs: []string, out: ^[dynamic]string, allocator := context.allocator) {
		if len(segs) == 0 {
			if dir != "" do append(out, strings.clone(dir, allocator))
			return
		}
		seg := segs[0]
		if seg == "" {
			walk(dir, segs[1:], out, allocator)
			return
		}
		if seg == "**" {
			walk(dir, segs[1:], out, allocator) // zero directories
			for name in list(dir) {
				p := join(dir, name, context.temp_allocator)
				if is_dir(p) do walk(p, segs, out, allocator)
			}
			return
		}
		if !strings.contains_any(seg, "*?[") {
			p := join(dir, seg, context.temp_allocator)
			if os.exists(p) do walk(p, segs[1:], out, allocator)
			return
		}
		for name in list(dir) {
			if strings.has_prefix(name, ".") && !strings.has_prefix(seg, ".") do continue // hidden files, as shells do
			if ok, _ := os.match(seg, name); ok do walk(join(dir, name, context.temp_allocator), segs[1:], out, allocator)
		}
	}
	list :: proc(dir: string) -> []string {
		entries, err := os.read_all_directory_by_path(dir == "" ? "." : dir, context.temp_allocator)
		if err != nil do return nil
		names := make([]string, len(entries), context.temp_allocator)
		for e, i in entries do names[i] = e.name
		slice.sort(names)
		return names
	}
	is_dir :: proc(p: string) -> bool {
		fi, err := os.lstat(p, context.temp_allocator)
		return err == nil && fi.type == .Directory
	}
}

// Whether `Path` follows Windows rules (register 168): on Windows, and elsewhere with
// `ZL_PATH_STYLE=windows`, which is how the rules are tested on other systems. Read once.
@(private = "file")
path_style: int // 0 unknown, 1 POSIX, 2 Windows

path_windows :: proc() -> bool {
	if path_style == 0 {
		when ODIN_OS == .Windows {
			path_style = 2
		} else {
			v, ok := os.lookup_env("ZL_PATH_STYLE", context.temp_allocator)
			path_style = ok && v == "windows" ? 2 : 1
		}
	}
	return path_style == 2
}
