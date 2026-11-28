#+build windows
package native

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"

// Windows (register 167): the language, the compiler, both engines, files and paths build and
// run here; what the POSIX layer does (child processes and pipes, sockets and TLS, signals,
// the poller's descriptors) is not ported yet, and each operation says so instead of
// pretending. The interface is the one net.odin, stream.odin, child.odin, signals.odin and
// fs_extra.odin give elsewhere.

@(private = "file")
UNSUPPORTED :: "not available on Windows yet: Zlang's Windows build covers the language, the VM, files and paths; processes, sockets and signals come with the IOCP port"

Io_Status :: enum u8 {
	Got,
	Eof,
	Would_Block,
	Closed,
}

Net_Err :: enum u8 {
	None,
	Dns,
	Refused,
	Failed,
	Bind,
	Tls,
}

// ---------------------------------------------------------------- processes

child_spawn :: proc(cmd: string, args: []string, cwd: string, env: []string) -> (id: int, err: Proc_Error, msg: string) {
	return -1, .Failed, UNSUPPORTED
}
child_read_line :: proc(id: int, which: int, allocator := context.allocator) -> (line: string, st: Io_Status, fd: int) {return "", .Closed, -1}
child_read :: proc(id: int, which: int, max: int, allocator := context.allocator) -> (data: string, st: Io_Status, fd: int) {return "", .Closed, -1}
child_write :: proc(id: int, data: string, first: bool) -> (msg: string, st: Io_Status, fd: int) {return UNSUPPORTED, .Closed, -1}
child_close_stdin :: proc(id: int) {}
child_try_wait :: proc(id: int) -> (code: int, st: Io_Status, fd: int) {return -1, .Closed, -1}
child_kill :: proc(id: int) {}
child_close :: proc(id: int) {}

// No descriptor is ever waited on here: nothing is ready.
poll_readable :: proc(fds: []int, timeout_ms: int, allocator := context.temp_allocator) -> []bool {
	if timeout_ms > 0 do time.sleep(time.Duration(timeout_ms) * time.Millisecond)
	return make([]bool, len(fds), allocator)
}
poll_fds :: proc(fds: []int, writing: []bool, timeout_ms: int, allocator := context.temp_allocator) -> []bool {
	return poll_readable(fds, timeout_ms, allocator)
}

// ---------------------------------------------------------------- signals

install_signal_handlers :: proc() {}
signal_fd :: proc() -> int {return -1}
signal_received :: proc() -> int {return 0}
signal_status :: proc(sig: int) -> int {return 128 + sig}
take_signal :: proc() -> int {return 0}
listen_signals :: proc(mask: int) {}
take_delivered :: proc(mask: int) -> int {return 0}

// ---------------------------------------------------------------- sockets

net_connect_start :: proc(host: string, port: int) -> (id: int, err: Net_Err, msg: string) {return -1, .Failed, UNSUPPORTED}
net_connect_finish :: proc(id: int) -> (st: Io_Status, fd: int, err: Net_Err, msg: string) {return .Closed, -1, .Failed, UNSUPPORTED}
net_listen :: proc(host: string, port: int) -> (id: int, err: Net_Err, msg: string) {return -1, .Bind, UNSUPPORTED}
net_listen_tls :: proc(host: string, port: int, cert: string, key: string, cfg: Tls_Config = {}) -> (id: int, err: Net_Err, msg: string) {return -1, .Tls, UNSUPPORTED}
net_local_port :: proc(id: int) -> int {return 0}
net_accept :: proc(id: int) -> (conn: int, st: Io_Status, fd: int) {return -1, .Closed, -1}
net_tls_step :: proc(id: int, host: string, cfg: Tls_Config = {}) -> (st: Io_Status, fd: int, msg: string) {return .Closed, -1, UNSUPPORTED}
net_tls_accept_step :: proc(id: int) -> (st: Io_Status, fd: int, msg: string) {return .Closed, -1, UNSUPPORTED}
net_alpn :: proc(id: int) -> string {return ""}
net_peer_certificate :: proc(id: int, allocator := context.allocator) -> (subject, issuer, pem: string, ok: bool) {return}
net_pool_put :: proc(id: int, key: string) -> bool {return false}
net_pool_take :: proc(key: string) -> int {return -1}
sock_read_line :: proc(id: int, allocator := context.allocator) -> (line: string, st: Io_Status, fd: int) {return "", .Closed, -1}
sock_read :: proc(id: int, max: int, allocator := context.allocator) -> (data: string, st: Io_Status, fd: int) {return "", .Closed, -1}
sock_read_exact :: proc(id: int, n: int, allocator := context.allocator) -> (data: string, st: Io_Status, fd: int) {return "", .Closed, -1}
sock_write :: proc(id: int, data: string, first: bool) -> (msg: string, st: Io_Status, fd: int) {return UNSUPPORTED, .Closed, -1}
sock_shutdown_write :: proc(id: int) {}
sock_waits_writable :: proc(id: int) -> bool {return false}
sock_close :: proc(id: int) {}
udp_bind :: proc(host: string, port: int) -> (id: int, err: Net_Err, msg: string) {return -1, .Bind, UNSUPPORTED}
udp_send_to :: proc(id: int, host: string, port: int, data: string) -> (st: Io_Status, fd: int, msg: string) {return .Closed, -1, UNSUPPORTED}
udp_recv_from :: proc(id: int, max_bytes: int, allocator := context.allocator) -> (data: string, host: string, port: int, st: Io_Status, fd: int, msg: string) {
	return "", "", 0, .Closed, -1, UNSUPPORTED
}
unix_connect :: proc(path: string) -> (id: int, err: Net_Err, msg: string) {return -1, .Failed, UNSUPPORTED}
unix_listen :: proc(path: string) -> (id: int, err: Net_Err, msg: string) {return -1, .Bind, UNSUPPORTED}

// ---------------------------------------------------------------- files the POSIX layer makes

@(private = "file")
temp_counter: int
@(private = "file")
temp_lock: sync.Mutex

@(private = "file")
temp_name :: proc() -> string {
	root := os.get_env("TEMP", context.temp_allocator)
	if root == "" do root = os.get_env("TMP", context.temp_allocator)
	if root == "" do root = "."
	sync.mutex_lock(&temp_lock)
	temp_counter += 1
	n := temp_counter
	sync.mutex_unlock(&temp_lock)
	return fmt.tprintf("%s\\zl-%x-%x-%d", strings.trim_right(root, "\\/"), os.get_pid(), time.now()._nsec, n)
}

// A new, empty directory.
fs_temp_dir :: proc(allocator := context.allocator) -> (path: string, k: Fs_Error, msg: string) {
	p := temp_name()
	if err := os.make_directory(p); err != nil do return "", .Failed, fmt.tprintf("%v", err)
	return strings.clone(p, allocator), .None, ""
}

// A new, empty file.
fs_temp_file :: proc(allocator := context.allocator) -> (path: string, k: Fs_Error, msg: string) {
	p := temp_name()
	f, err := os.open(p, {.Write, .Create, .Excl})
	if err != nil do return "", .Failed, fmt.tprintf("%v", err)
	os.close(f)
	return strings.clone(p, allocator), .None, ""
}

fs_symlink :: proc(target, link: string) -> (Fs_Error, string) {
	return .Failed, UNSUPPORTED
}

fs_read_link :: proc(path: string, allocator := context.allocator) -> (target: string, k: Fs_Error, msg: string) {
	return "", .Failed, UNSUPPORTED
}
