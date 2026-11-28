#+build !windows
package native

import "core:os"
import "core:strings"
import "core:sys/posix"

// Temporary files and directories, symbolic links (spec §20.2). `TempDir` and `TempFile` are
// resources: closing one deletes it, so a script's scratch space never outlives its scope.

@(private)
temp_root :: proc() -> string {
	if d, ok := os.lookup_env("TMPDIR", context.temp_allocator); ok && d != "" do return strings.trim_right(d, "/")
	return "/tmp"
}

// A new, empty, private directory.
fs_temp_dir :: proc(allocator := context.allocator) -> (path: string, k: Fs_Error, msg: string) {
	tmpl := strings.clone_to_cstring(strings.concatenate({temp_root(), "/zl-XXXXXX"}, context.temp_allocator), context.temp_allocator)
	r := posix.mkdtemp(([^]byte)(tmpl))
	if r == nil do return "", .Failed, string(posix.strerror(posix.errno()))
	return strings.clone(string(r), allocator), .None, ""
}

// A new, empty file only this process can read and write.
fs_temp_file :: proc(allocator := context.allocator) -> (path: string, k: Fs_Error, msg: string) {
	tmpl := strings.clone_to_cstring(strings.concatenate({temp_root(), "/zl-XXXXXX"}, context.temp_allocator), context.temp_allocator)
	fd := posix.mkstemp(tmpl)
	if fd < 0 do return "", .Failed, string(posix.strerror(posix.errno()))
	posix.close(fd)
	return strings.clone(string(tmpl), allocator), .None, ""
}

fs_symlink :: proc(target, link: string) -> (Fs_Error, string) {
	t := strings.clone_to_cstring(target, context.temp_allocator)
	l := strings.clone_to_cstring(link, context.temp_allocator)
	if posix.symlink(t, l) == .OK do return .None, ""
	return errno_error(posix.errno())
}

fs_read_link :: proc(path: string, allocator := context.allocator) -> (target: string, k: Fs_Error, msg: string) {
	buf: [4096]u8
	p := strings.clone_to_cstring(path, context.temp_allocator)
	n := posix.readlink(p, raw_data(buf[:]), len(buf))
	if n < 0 {
		k, msg = errno_error(posix.errno())
		return "", k, msg
	}
	return strings.clone(string(buf[:n]), allocator), .None, ""
}

@(private)
errno_error :: proc(e: posix.Errno) -> (Fs_Error, string) {
	#partial switch e {
	case .ENOENT:  return .Not_Found, ""
	case .EACCES, .EPERM: return .Access_Denied, ""
	case .EEXIST:  return .Already_Exists, ""
	case .ENOTDIR: return .Not_A_Directory, ""
	}
	return .Failed, string(posix.strerror(e))
}
