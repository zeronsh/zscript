package native

import "core:c"
import "core:dynlib"
import "core:fmt"
import "core:strings"
import "core:sync"

// TLS for `Net.connectTls` and `https` (spec §20.2): the platform's library, loaded on first
// use, so a binary that never speaks TLS carries none of it and the OS keeps it patched. On
// Linux and the BSDs that is OpenSSL 3 (or 1.1, or LibreSSL, which share this API), found with
// dlopen; the certificate store is the system's (`SSL_CERT_FILE` and `SSL_CERT_DIR` override
// it, as for every OpenSSL program). A TLS socket is non-blocking like any other: when the
// library wants the socket readable or writable, the fiber waits for exactly that.

@(private = "file")
Ssl_Api :: struct {
	TLS_client_method:              proc "c" () -> rawptr,
	SSL_CTX_new:                    proc "c" (method: rawptr) -> rawptr,
	SSL_CTX_set_default_verify_paths: proc "c" (ctx: rawptr) -> c.int,
	SSL_CTX_set_verify:             proc "c" (ctx: rawptr, mode: c.int, cb: rawptr),
	SSL_CTX_ctrl:                   proc "c" (ctx: rawptr, cmd: c.int, larg: c.long, parg: rawptr) -> c.long,
	SSL_new:                        proc "c" (ctx: rawptr) -> rawptr,
	SSL_free:                       proc "c" (ssl: rawptr),
	SSL_set_fd:                     proc "c" (ssl: rawptr, fd: c.int) -> c.int,
	SSL_ctrl:                       proc "c" (ssl: rawptr, cmd: c.int, larg: c.long, parg: rawptr) -> c.long,
	SSL_set1_host:                  proc "c" (ssl: rawptr, host: cstring) -> c.int,
	SSL_connect:                    proc "c" (ssl: rawptr) -> c.int,
	SSL_read:                       proc "c" (ssl: rawptr, buf: rawptr, num: c.int) -> c.int,
	SSL_write:                      proc "c" (ssl: rawptr, buf: rawptr, num: c.int) -> c.int,
	SSL_get_error:                  proc "c" (ssl: rawptr, ret: c.int) -> c.int,
	SSL_shutdown:                   proc "c" (ssl: rawptr) -> c.int,
	SSL_get_verify_result:          proc "c" (ssl: rawptr) -> c.long,
	X509_verify_cert_error_string:  proc "c" (n: c.long) -> cstring,
	ERR_get_error:                  proc "c" () -> c.ulong,
	ERR_error_string_n:             proc "c" (e: c.ulong, buf: [^]u8, len: c.size_t),
	ERR_clear_error:                proc "c" (),
}

@(private = "file")
api: Ssl_Api
@(private = "file")
api_state: int // 0 not tried, 1 loaded, -1 unavailable
@(private = "file")
api_error: string
@(private = "file")
client_ctx: rawptr
@(private = "file")
tls_lock: sync.Mutex

@(private = "file")
SSL_ERROR_SSL :: 1
@(private = "file")
SSL_ERROR_WANT_READ :: 2
@(private = "file")
SSL_ERROR_WANT_WRITE :: 3
@(private = "file")
SSL_ERROR_ZERO_RETURN :: 6
@(private = "file")
SSL_VERIFY_PEER :: 1
@(private = "file")
SSL_CTRL_MODE :: 33
@(private = "file")
SSL_CTRL_SET_TLSEXT_HOSTNAME :: 55
@(private = "file")
SSL_MODE_PARTIAL_AND_MOVING :: 1 | 2 // ENABLE_PARTIAL_WRITE | ACCEPT_MOVING_WRITE_BUFFER
@(private = "file")
TLSEXT_NAMETYPE_host_name :: 0

// Loads the library once. False (with a reason) when the system has none.
@(private = "file")
tls_load :: proc() -> bool {
	sync.mutex_lock(&tls_lock)
	defer sync.mutex_unlock(&tls_lock)
	if api_state != 0 do return api_state == 1
	api_state = -1
	ssl_names := []string{"libssl.so.3", "libssl.so.1.1", "libssl.so", "libssl.3.dylib", "libssl.dylib"}
	crypto_names := []string{"libcrypto.so.3", "libcrypto.so.1.1", "libcrypto.so", "libcrypto.3.dylib", "libcrypto.dylib"}
	ssl, crypto: dynlib.Library
	ok: bool
	for n in ssl_names {
		if ssl, ok = dynlib.load_library(n); ok do break
	}
	if !ok {
		api_error = "no TLS library on this system (libssl was not found)"
		return false
	}
	for n in crypto_names {
		if crypto, ok = dynlib.load_library(n); ok do break
	}
	if !ok {
		api_error = "no TLS library on this system (libcrypto was not found)"
		return false
	}
	missing := ""
	sym :: proc(libs: []dynlib.Library, name: string, missing: ^string) -> rawptr {
		for l in libs {
			if p, found := dynlib.symbol_address(l, name); found do return p
		}
		missing^ = name
		return nil
	}
	libs := []dynlib.Library{ssl, crypto}
	api.TLS_client_method = auto_cast sym(libs, "TLS_client_method", &missing)
	api.SSL_CTX_new = auto_cast sym(libs, "SSL_CTX_new", &missing)
	api.SSL_CTX_set_default_verify_paths = auto_cast sym(libs, "SSL_CTX_set_default_verify_paths", &missing)
	api.SSL_CTX_set_verify = auto_cast sym(libs, "SSL_CTX_set_verify", &missing)
	api.SSL_CTX_ctrl = auto_cast sym(libs, "SSL_CTX_ctrl", &missing)
	api.SSL_new = auto_cast sym(libs, "SSL_new", &missing)
	api.SSL_free = auto_cast sym(libs, "SSL_free", &missing)
	api.SSL_set_fd = auto_cast sym(libs, "SSL_set_fd", &missing)
	api.SSL_ctrl = auto_cast sym(libs, "SSL_ctrl", &missing)
	api.SSL_set1_host = auto_cast sym(libs, "SSL_set1_host", &missing)
	api.SSL_connect = auto_cast sym(libs, "SSL_connect", &missing)
	api.SSL_read = auto_cast sym(libs, "SSL_read", &missing)
	api.SSL_write = auto_cast sym(libs, "SSL_write", &missing)
	api.SSL_get_error = auto_cast sym(libs, "SSL_get_error", &missing)
	api.SSL_shutdown = auto_cast sym(libs, "SSL_shutdown", &missing)
	api.SSL_get_verify_result = auto_cast sym(libs, "SSL_get_verify_result", &missing)
	api.X509_verify_cert_error_string = auto_cast sym(libs, "X509_verify_cert_error_string", &missing)
	api.ERR_get_error = auto_cast sym(libs, "ERR_get_error", &missing)
	api.ERR_error_string_n = auto_cast sym(libs, "ERR_error_string_n", &missing)
	api.ERR_clear_error = auto_cast sym(libs, "ERR_clear_error", &missing)
	if missing != "" {
		api_error = fmt.aprintf("the system's TLS library is too old (no `%s`)", missing)
		return false
	}
	client_ctx = api.SSL_CTX_new(api.TLS_client_method())
	if client_ctx == nil {
		api_error = "the TLS library could not make a context"
		return false
	}
	api.SSL_CTX_set_default_verify_paths(client_ctx)
	api.SSL_CTX_set_verify(client_ctx, SSL_VERIFY_PEER, nil)
	api.SSL_CTX_ctrl(client_ctx, SSL_CTRL_MODE, SSL_MODE_PARTIAL_AND_MOVING, nil)
	api_state = 1
	return true
}

// The library's latest error, as text.
@(private = "file")
tls_error_text :: proc(ssl: rawptr) -> string {
	if ssl != nil {
		if v := api.SSL_get_verify_result(ssl); v != 0 {
			return fmt.aprintf("certificate verification failed: %s", string(api.X509_verify_cert_error_string(v)))
		}
	}
	e := api.ERR_get_error()
	if e == 0 do return "the TLS handshake failed"
	buf: [256]u8
	api.ERR_error_string_n(e, raw_data(buf[:]), len(buf))
	return strings.clone(string(cstring(raw_data(buf[:]))))
}

// A client session over a connected socket, verifying `host`'s certificate. Nil with a reason
// when there is no TLS library.
tls_client_new :: proc(fd: int, host: string) -> (ssl: rawptr, msg: string) {
	if !tls_load() do return nil, api_error
	ssl = api.SSL_new(client_ctx)
	if ssl == nil do return nil, "the TLS library could not make a session"
	api.SSL_set_fd(ssl, c.int(fd))
	h := strings.clone_to_cstring(host, context.temp_allocator)
	// SNI names a host, never an address (RFC 6066 §3)
	is_ip := strings.contains_rune(host, ':') || strings.trim_left(host, "0123456789.") == ""
	if !is_ip do api.SSL_ctrl(ssl, SSL_CTRL_SET_TLSEXT_HOSTNAME, TLSEXT_NAMETYPE_host_name, rawptr(h))
	api.SSL_set1_host(ssl, h) // the certificate must name this host
	return ssl, ""
}

// Advances the handshake: .Got when done, .Would_Block (wait for the socket readable, or
// writable when `want_write`), or .Closed with the failure.
tls_handshake :: proc(ssl: rawptr) -> (st: Io_Status, want_write: bool, msg: string) {
	api.ERR_clear_error()
	r := api.SSL_connect(ssl)
	if r == 1 do return .Got, false, ""
	switch api.SSL_get_error(ssl, r) {
	case SSL_ERROR_WANT_READ:  return .Would_Block, false, ""
	case SSL_ERROR_WANT_WRITE: return .Would_Block, true, ""
	}
	return .Closed, false, tls_error_text(ssl)
}

// One read: n > 0 bytes, or 0 with: eof, or would-block (and its direction).
tls_read :: proc(ssl: rawptr, buf: []u8) -> (n: int, eof: bool, would_block: bool, want_write: bool) {
	api.ERR_clear_error()
	r := api.SSL_read(ssl, raw_data(buf), c.int(len(buf)))
	if r > 0 do return int(r), false, false, false
	switch api.SSL_get_error(ssl, r) {
	case SSL_ERROR_WANT_READ:  return 0, false, true, false
	case SSL_ERROR_WANT_WRITE: return 0, false, true, true
	}
	return 0, true, false, false // a clean close, or a reset: the end of the stream
}

// One write: n > 0 bytes taken, or 0 with would-block (and its direction), or failed.
tls_write :: proc(ssl: rawptr, data: []u8) -> (n: int, would_block: bool, want_write: bool, failed: bool) {
	api.ERR_clear_error()
	r := api.SSL_write(ssl, raw_data(data), c.int(len(data)))
	if r > 0 do return int(r), false, false, false
	switch api.SSL_get_error(ssl, r) {
	case SSL_ERROR_WANT_READ:  return 0, true, false, false
	case SSL_ERROR_WANT_WRITE: return 0, true, true, false
	}
	return 0, false, false, true
}

// Sends close_notify (best effort: the socket is non-blocking) and frees the session.
tls_free :: proc(ssl: rawptr) {
	if ssl == nil || api_state != 1 do return
	api.SSL_shutdown(ssl)
	api.SSL_free(ssl)
}
