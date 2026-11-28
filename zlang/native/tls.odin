package native

import "base:runtime"
import "core:c"
import "core:dynlib"
import "core:fmt"
import "core:strings"
import "core:sync"

// TLS for `Net.connectTls`, `Net.listenTls` and `https` (spec §20.2): the platform's library, loaded on first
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
	// servers
	TLS_server_method:              proc "c" () -> rawptr,
	SSL_CTX_free:                   proc "c" (ctx: rawptr),
	SSL_CTX_use_certificate:        proc "c" (ctx: rawptr, x509: rawptr) -> c.int,
	SSL_CTX_use_PrivateKey:         proc "c" (ctx: rawptr, pkey: rawptr) -> c.int,
	SSL_CTX_check_private_key:      proc "c" (ctx: rawptr) -> c.int,
	SSL_set_accept_state:           proc "c" (ssl: rawptr),
	SSL_set_connect_state:          proc "c" (ssl: rawptr),
	SSL_do_handshake:               proc "c" (ssl: rawptr) -> c.int,
	BIO_new_mem_buf:                proc "c" (buf: rawptr, len: c.int) -> rawptr,
	BIO_free:                       proc "c" (bio: rawptr) -> c.int,
	PEM_read_bio_X509:              proc "c" (bio: rawptr, x: rawptr, cb: rawptr, u: rawptr) -> rawptr,
	PEM_read_bio_PrivateKey:        proc "c" (bio: rawptr, x: rawptr, cb: rawptr, u: rawptr) -> rawptr,
	X509_free:                      proc "c" (x: rawptr),
	EVP_PKEY_free:                  proc "c" (k: rawptr),
	// ALPN, private roots, client certificates, the peer's certificate
	SSL_set_alpn_protos:            proc "c" (ssl: rawptr, protos: [^]u8, n: c.uint) -> c.int,
	SSL_CTX_set_alpn_select_cb:     proc "c" (ctx: rawptr, cb: rawptr, arg: rawptr),
	SSL_get0_alpn_selected:         proc "c" (ssl: rawptr, data: ^[^]u8, n: ^c.uint),
	SSL_CTX_get_cert_store:         proc "c" (ctx: rawptr) -> rawptr,
	X509_STORE_add_cert:            proc "c" (store: rawptr, x: rawptr) -> c.int,
	SSL_get_peer_certificate:       proc "c" (ssl: rawptr) -> rawptr, // SSL_get1_peer_certificate in OpenSSL 3
	X509_get_subject_name:          proc "c" (x: rawptr) -> rawptr,
	X509_get_issuer_name:           proc "c" (x: rawptr) -> rawptr,
	X509_NAME_print_ex:             proc "c" (bio: rawptr, name: rawptr, indent: c.int, flags: c.ulong) -> c.int,
	BIO_new:                        proc "c" (method: rawptr) -> rawptr,
	BIO_s_mem:                      proc "c" () -> rawptr,
	BIO_read:                       proc "c" (bio: rawptr, buf: rawptr, n: c.int) -> c.int,
	PEM_write_bio_X509:             proc "c" (bio: rawptr, x: rawptr) -> c.int,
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
SSL_VERIFY_FAIL_IF_NO_PEER_CERT :: 2
@(private = "file")
SSL_CTRL_MODE :: 33
@(private = "file")
SSL_CTRL_SET_TLSEXT_HOSTNAME :: 55
@(private = "file")
SSL_MODE_PARTIAL_AND_MOVING :: 1 | 2 // ENABLE_PARTIAL_WRITE | ACCEPT_MOVING_WRITE_BUFFER
@(private = "file")
TLSEXT_NAMETYPE_host_name :: 0
@(private = "file")
SSL_CTRL_EXTRA_CHAIN_CERT :: 14

// Loads the library once. False (with a reason) when the system has none.
@(private = "file")
tls_load :: proc() -> bool {
	sync.mutex_lock(&tls_lock)
	defer sync.mutex_unlock(&tls_lock)
	if api_state != 0 do return api_state == 1
	api_state = -1
	ssl, crypto: dynlib.Library
	ok: bool
	when ODIN_OS == .Darwin {
		// macOS aborts a process that loads the unversioned system `libssl.dylib` or
		// `libcrypto.dylib` (they have no stable ABI), so those are never tried. OpenSSL where
		// Homebrew (Apple silicon, Intel) or MacPorts puts it, each libssl with the libcrypto of
		// the same installation; then the system's versioned LibreSSL, whose libcrypto symbols
		// come through the libssl handle (dlsym searches a library's dependencies), so they are
		// the ones it was built with.
		pairs := [][2]string{
			{"/opt/homebrew/opt/openssl@3/lib/libssl.3.dylib", "/opt/homebrew/opt/openssl@3/lib/libcrypto.3.dylib"},
			{"/usr/local/opt/openssl@3/lib/libssl.3.dylib", "/usr/local/opt/openssl@3/lib/libcrypto.3.dylib"},
			{"/opt/local/lib/libssl.3.dylib", "/opt/local/lib/libcrypto.3.dylib"},
			{"/opt/homebrew/opt/openssl@1.1/lib/libssl.1.1.dylib", "/opt/homebrew/opt/openssl@1.1/lib/libcrypto.1.1.dylib"},
			{"/usr/local/opt/openssl@1.1/lib/libssl.1.1.dylib", "/usr/local/opt/openssl@1.1/lib/libcrypto.1.1.dylib"},
			{"libssl.3.dylib", "libcrypto.3.dylib"}, // DYLD_LIBRARY_PATH or /usr/local/lib
		}
		for pr in pairs {
			if ssl, ok = dynlib.load_library(pr[0]); !ok do continue
			if crypto, ok = dynlib.load_library(pr[1]); ok do break
			dynlib.unload_library(ssl)
		}
		if !ok {
			for name in ([]string{"/usr/lib/libssl.53.dylib", "/usr/lib/libssl.50.dylib", "/usr/lib/libssl.48.dylib", "/usr/lib/libssl.46.dylib", "/usr/lib/libssl.44.dylib"}) {
				if ssl, ok = dynlib.load_library(name); ok do break
			}
			crypto = ssl
		}
		if !ok {
			api_error = "no TLS library found: install OpenSSL (`brew install openssl@3`)"
			return false
		}
	} else {
		ssl_names := []string{"libssl.so.3", "libssl.so.1.1", "libssl.so"}
		crypto_names := []string{"libcrypto.so.3", "libcrypto.so.1.1", "libcrypto.so"}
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
	api.TLS_server_method = auto_cast sym(libs, "TLS_server_method", &missing)
	api.SSL_CTX_free = auto_cast sym(libs, "SSL_CTX_free", &missing)
	api.SSL_CTX_use_certificate = auto_cast sym(libs, "SSL_CTX_use_certificate", &missing)
	api.SSL_CTX_use_PrivateKey = auto_cast sym(libs, "SSL_CTX_use_PrivateKey", &missing)
	api.SSL_CTX_check_private_key = auto_cast sym(libs, "SSL_CTX_check_private_key", &missing)
	api.SSL_set_accept_state = auto_cast sym(libs, "SSL_set_accept_state", &missing)
	api.SSL_set_connect_state = auto_cast sym(libs, "SSL_set_connect_state", &missing)
	api.SSL_do_handshake = auto_cast sym(libs, "SSL_do_handshake", &missing)
	api.BIO_new_mem_buf = auto_cast sym(libs, "BIO_new_mem_buf", &missing)
	api.BIO_free = auto_cast sym(libs, "BIO_free", &missing)
	api.PEM_read_bio_X509 = auto_cast sym(libs, "PEM_read_bio_X509", &missing)
	api.PEM_read_bio_PrivateKey = auto_cast sym(libs, "PEM_read_bio_PrivateKey", &missing)
	api.X509_free = auto_cast sym(libs, "X509_free", &missing)
	api.EVP_PKEY_free = auto_cast sym(libs, "EVP_PKEY_free", &missing)
	api.SSL_set_alpn_protos = auto_cast sym(libs, "SSL_set_alpn_protos", &missing)
	api.SSL_CTX_set_alpn_select_cb = auto_cast sym(libs, "SSL_CTX_set_alpn_select_cb", &missing)
	api.SSL_get0_alpn_selected = auto_cast sym(libs, "SSL_get0_alpn_selected", &missing)
	api.SSL_CTX_get_cert_store = auto_cast sym(libs, "SSL_CTX_get_cert_store", &missing)
	api.X509_STORE_add_cert = auto_cast sym(libs, "X509_STORE_add_cert", &missing)
	api.X509_get_subject_name = auto_cast sym(libs, "X509_get_subject_name", &missing)
	api.X509_get_issuer_name = auto_cast sym(libs, "X509_get_issuer_name", &missing)
	api.X509_NAME_print_ex = auto_cast sym(libs, "X509_NAME_print_ex", &missing)
	api.BIO_new = auto_cast sym(libs, "BIO_new", &missing)
	api.BIO_s_mem = auto_cast sym(libs, "BIO_s_mem", &missing)
	api.BIO_read = auto_cast sym(libs, "BIO_read", &missing)
	api.PEM_write_bio_X509 = auto_cast sym(libs, "PEM_write_bio_X509", &missing)
	{
		// renamed in OpenSSL 3 (the old name is a macro there)
		none := ""
		api.SSL_get_peer_certificate = auto_cast sym(libs, "SSL_get1_peer_certificate", &none)
		if api.SSL_get_peer_certificate == nil do api.SSL_get_peer_certificate = auto_cast sym(libs, "SSL_get_peer_certificate", &missing)
	}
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
tls_client_new :: proc(fd: int, host: string, cfg: Tls_Config = {}) -> (ssl: rawptr, msg: string) {
	if !tls_load() do return nil, api_error
	ctx := client_ctx
	own := false
	if cfg.cert != "" || cfg.key != "" || cfg.roots != "" {
		// a client certificate or private roots: a context of its own, which the session keeps
		// alive (SSL_new takes a reference), so it is released right after
		api.ERR_clear_error()
		ctx = api.SSL_CTX_new(api.TLS_client_method())
		if ctx == nil do return nil, "the TLS library could not make a context"
		own = true
		api.SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER, nil)
		api.SSL_CTX_ctrl(ctx, SSL_CTRL_MODE, SSL_MODE_PARTIAL_AND_MOVING, nil)
		if cfg.roots != "" {
			if m := ctx_add_roots(ctx, cfg.roots); m != "" {
				api.SSL_CTX_free(ctx)
				return nil, m
			}
		} else {
			api.SSL_CTX_set_default_verify_paths(ctx)
		}
		if cfg.cert != "" || cfg.key != "" {
			if m := ctx_use_pem(ctx, cfg.cert, cfg.key, "client "); m != "" {
				api.SSL_CTX_free(ctx)
				return nil, m
			}
		}
	}
	ssl = api.SSL_new(ctx)
	if own do api.SSL_CTX_free(ctx)
	if ssl == nil do return nil, "the TLS library could not make a session"
	if len(cfg.alpn) > 0 {
		wire := alpn_wire(cfg.alpn, context.temp_allocator)
		if api.SSL_set_alpn_protos(ssl, raw_data(wire), c.uint(len(wire))) != 0 {
			api.SSL_free(ssl)
			return nil, "the TLS library refused the ALPN protocol list"
		}
	}
	api.SSL_set_fd(ssl, c.int(fd))
	api.SSL_set_connect_state(ssl)
	h := strings.clone_to_cstring(host, context.temp_allocator)
	// SNI names a host, never an address (RFC 6066 §3)
	is_ip := strings.contains_rune(host, ':') || strings.trim_left(host, "0123456789.") == ""
	if !is_ip do api.SSL_ctrl(ssl, SSL_CTRL_SET_TLSEXT_HOSTNAME, TLSEXT_NAMETYPE_host_name, rawptr(h))
	api.SSL_set1_host(ssl, h) // the certificate must name this host
	return ssl, ""
}

// A server context from PEM text: `cert` holds the certificate and then any intermediates
// (the chain sent to clients), `key` its private key. Nil with a reason when the library is
// missing or the PEM doesn't hold a matching pair.
tls_server_ctx :: proc(cert: string, key: string, cfg: Tls_Config = {}) -> (ctx: rawptr, msg: string) {
	if !tls_load() do return nil, api_error
	api.ERR_clear_error()
	ctx = api.SSL_CTX_new(api.TLS_server_method())
	if ctx == nil do return nil, "the TLS library could not make a context"
	api.SSL_CTX_ctrl(ctx, SSL_CTRL_MODE, SSL_MODE_PARTIAL_AND_MOVING, nil)
	if m := ctx_use_pem(ctx, cert, key, ""); m != "" {
		api.SSL_CTX_free(ctx)
		return nil, m
	}
	if cfg.roots != "" || cfg.require_client_cert {
		// ask for a client certificate, verified against `roots` (or the system's)
		if cfg.roots != "" {
			if m := ctx_add_roots(ctx, cfg.roots); m != "" {
				api.SSL_CTX_free(ctx)
				return nil, m
			}
		} else {
			api.SSL_CTX_set_default_verify_paths(ctx)
		}
		mode: c.int = SSL_VERIFY_PEER
		if cfg.require_client_cert do mode |= SSL_VERIFY_FAIL_IF_NO_PEER_CERT
		api.SSL_CTX_set_verify(ctx, mode, nil)
	}
	if len(cfg.alpn) > 0 {
		// the server's preference order, kept with the context (alpn_by_ctx) for the callback
		prefs := new(Alpn_Prefs, runtime.heap_allocator())
		prefs.wire = alpn_wire(cfg.alpn, runtime.heap_allocator())
		sync.mutex_lock(&tls_lock)
		alpn_by_ctx[ctx] = prefs
		sync.mutex_unlock(&tls_lock)
		api.SSL_CTX_set_alpn_select_cb(ctx, rawptr(alpn_select), prefs)
	}
	return ctx, ""
}

// Loads a certificate (then its chain) and its key from PEM text into a context. "" or why not.
@(private = "file")
ctx_use_pem :: proc(ctx: rawptr, cert: string, key: string, who: string) -> string {
	for text, what in ([2]string{cert, key}) {
		if !strings.contains(text, "-----BEGIN ") {
			name := what == 0 ? "certificate" : "key"
			if len(text) < 256 && !strings.contains_rune(text, '\n') {
				return fmt.aprintf("the %s%s is PEM text, not a file name: read it first (Fs.read(%q))", who, name, text)
			}
			return fmt.aprintf("the %s%s is not PEM text (no -----BEGIN line)", who, name)
		}
	}
	api.ERR_clear_error()
	bio := api.BIO_new_mem_buf(raw_data(cert), c.int(len(cert)))
	leaf := api.PEM_read_bio_X509(bio, nil, nil, nil)
	if leaf == nil {
		api.BIO_free(bio)
		return fmt.aprintf("the %scertificate: %s", who, tls_error_text(nil))
	}
	ok := api.SSL_CTX_use_certificate(ctx, leaf) == 1
	api.X509_free(leaf) // the context holds its own reference
	if !ok {
		api.BIO_free(bio)
		return fmt.aprintf("the %scertificate: %s", who, tls_error_text(nil))
	}
	// the rest of the text is the chain; the context owns each certificate it is given
	for {
		extra := api.PEM_read_bio_X509(bio, nil, nil, nil)
		if extra == nil do break
		if api.SSL_CTX_ctrl(ctx, SSL_CTRL_EXTRA_CHAIN_CERT, 0, extra) != 1 {
			api.X509_free(extra)
			api.BIO_free(bio)
			return fmt.aprintf("the %scertificate chain: %s", who, tls_error_text(nil))
		}
	}
	api.BIO_free(bio)
	api.ERR_clear_error() // reading past the last certificate leaves a "no start line" behind
	bio = api.BIO_new_mem_buf(raw_data(key), c.int(len(key)))
	pkey := api.PEM_read_bio_PrivateKey(bio, nil, nil, nil)
	api.BIO_free(bio)
	if pkey == nil do return fmt.aprintf("the %skey (an encrypted key needs decrypting first): %s", who, tls_error_text(nil))
	ok = api.SSL_CTX_use_PrivateKey(ctx, pkey) == 1
	api.EVP_PKEY_free(pkey)
	if !ok do return fmt.aprintf("the %skey: %s", who, tls_error_text(nil))
	if api.SSL_CTX_check_private_key(ctx) != 1 do return fmt.aprintf("the %skey does not match the certificate", who)
	return ""
}

// Trusts the certificates of PEM text in a context (instead of the system's).
@(private = "file")
ctx_add_roots :: proc(ctx: rawptr, pem: string) -> string {
	if !strings.contains(pem, "-----BEGIN ") {
		if len(pem) < 256 && !strings.contains_rune(pem, '\n') do return fmt.aprintf("the roots are PEM text, not a file name: read it first (Fs.read(%q))", pem)
		return "the roots are not PEM text (no -----BEGIN line)"
	}
	store := api.SSL_CTX_get_cert_store(ctx)
	bio := api.BIO_new_mem_buf(raw_data(pem), c.int(len(pem)))
	defer api.BIO_free(bio)
	n := 0
	for {
		x := api.PEM_read_bio_X509(bio, nil, nil, nil)
		if x == nil do break
		api.X509_STORE_add_cert(store, x) // the store takes its own reference
		api.X509_free(x)
		n += 1
	}
	api.ERR_clear_error()
	if n == 0 do return "the roots hold no certificate"
	return ""
}

// ---------------------------------------------------------------- ALPN (RFC 7301)

// TLS settings beyond the defaults (`TlsOptions` in the prelude).
Tls_Config :: struct {
	alpn:                []string, // offered (a client) or accepted in preference order (a server)
	cert, key:           string,   // a client's certificate and key
	roots:               string,   // trusted certificates instead of the system's
	require_client_cert: bool,     // a server: refuse clients without a trusted certificate
}

@(private = "file")
Alpn_Prefs :: struct {
	wire: []u8,
}

@(private = "file")
alpn_by_ctx: map[rawptr]^Alpn_Prefs

// Protocol names in ALPN's wire form: each prefixed by its length.
@(private = "file")
alpn_wire :: proc(names: []string, allocator: runtime.Allocator) -> []u8 {
	out := make([dynamic]u8, allocator)
	for n in names {
		if len(n) == 0 || len(n) > 255 do continue
		append(&out, u8(len(n)))
		append(&out, ..transmute([]u8)n)
	}
	return out[:]
}

@(private = "file")
SSL_TLSEXT_ERR_OK :: 0
@(private = "file")
SSL_TLSEXT_ERR_ALERT_FATAL :: 2

// The server's choice: its first preference the client offered. No common protocol fails the
// handshake with `no_application_protocol`, as RFC 7301 §3.2 says (and Go's server does).
@(private = "file")
alpn_select :: proc "c" (ssl: rawptr, out: ^[^]u8, outlen: ^u8, input: [^]u8, inlen: c.uint, arg: rawptr) -> c.int {
	prefs := (^Alpn_Prefs)(arg)
	w := prefs.wire
	i := 0
	for i < len(w) {
		n := int(w[i])
		want := w[i + 1:i + 1 + n]
		j := 0
		for j < int(inlen) {
			m := int(input[j])
			if j + 1 + m > int(inlen) do break
			if m == n {
				same := true
				for k in 0 ..< n do if input[j + 1 + k] != want[k] {same = false; break}
				if same {
					out^ = &input[j + 1]
					outlen^ = u8(n)
					return SSL_TLSEXT_ERR_OK
				}
			}
			j += 1 + m
		}
		i += 1 + n
	}
	return SSL_TLSEXT_ERR_ALERT_FATAL
}

// The protocol the handshake agreed on, or "".
tls_alpn :: proc(ssl: rawptr) -> string {
	if ssl == nil || api_state != 1 do return ""
	data: [^]u8
	n: c.uint
	api.SSL_get0_alpn_selected(ssl, &data, &n)
	if data == nil || n == 0 do return ""
	return string(data[:n])
}

// The peer's certificate: its subject and issuer (RFC 2253 text) and PEM. False when the peer
// sent none.
tls_peer_certificate :: proc(ssl: rawptr, allocator := context.allocator) -> (subject, issuer, pem: string, ok: bool) {
	if ssl == nil || api_state != 1 do return
	x := api.SSL_get_peer_certificate(ssl)
	if x == nil do return
	defer api.X509_free(x)
	read_all :: proc(bio: rawptr, allocator: runtime.Allocator) -> string {
		b := strings.builder_make(allocator)
		buf: [512]u8
		for {
			k := api.BIO_read(bio, raw_data(buf[:]), c.int(len(buf)))
			if k <= 0 do break
			strings.write_bytes(&b, buf[:k])
		}
		return strings.to_string(b)
	}
	XN_FLAG_RFC2253 :: 0x1110317
	name_text :: proc(name: rawptr, allocator: runtime.Allocator, read_all: proc(rawptr, runtime.Allocator) -> string) -> string {
		bio := api.BIO_new(api.BIO_s_mem())
		defer api.BIO_free(bio)
		api.X509_NAME_print_ex(bio, name, 0, XN_FLAG_RFC2253)
		return read_all(bio, allocator)
	}
	subject = name_text(api.X509_get_subject_name(x), allocator, read_all)
	issuer = name_text(api.X509_get_issuer_name(x), allocator, read_all)
	bio := api.BIO_new(api.BIO_s_mem())
	api.PEM_write_bio_X509(bio, x)
	pem = read_all(bio, allocator)
	api.BIO_free(bio)
	return subject, issuer, pem, true
}

// A server session over an accepted socket; its handshake runs with tls_handshake.
tls_server_new :: proc(ctx: rawptr, fd: int) -> rawptr {
	ssl := api.SSL_new(ctx)
	if ssl == nil do return nil
	api.SSL_set_fd(ssl, c.int(fd))
	api.SSL_set_accept_state(ssl)
	return ssl
}

tls_ctx_free :: proc(ctx: rawptr) {
	if ctx == nil || api_state != 1 do return
	sync.mutex_lock(&tls_lock)
	if prefs, ok := alpn_by_ctx[ctx]; ok {
		delete_key(&alpn_by_ctx, ctx)
		delete(prefs.wire, runtime.heap_allocator())
		free(prefs, runtime.heap_allocator())
	}
	sync.mutex_unlock(&tls_lock)
	api.SSL_CTX_free(ctx)
}

// Advances the handshake: .Got when done, .Would_Block (wait for the socket readable, or
// writable when `want_write`), or .Closed with the failure.
tls_handshake :: proc(ssl: rawptr) -> (st: Io_Status, want_write: bool, msg: string) {
	api.ERR_clear_error()
	r := api.SSL_do_handshake(ssl)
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
