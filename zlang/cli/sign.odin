package main

import "../native"
import "core:crypto"
import "core:crypto/ed25519"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

// Package trust (spec §20.6, register 158). A pinned hash says the archive is the one the
// manifest's author saw; it doesn't say who published it, and the first `zl add` of a url
// trusts whatever the server sends. Two additions close that:
//
//   - **Publisher keys.** A dependency may pin `key: "ed25519-<hex>"`. The archive must then
//     come with `<url>.sig`, an Ed25519 signature of its `sha256-…` hash by that key, which
//     `zl sign` makes (`zl key new` makes the key pair). A wrong or missing signature is Z0243.
//   - **A first-use log.** Every url fetched is recorded with its hash in the user's
//     configuration (`$ZL_CONFIG/first-use`, default `~/.config/zl`), not in the cache, which
//     may be cleared at any time; a later fetch of the same url, from any project, that brings
//     different content is refused (Z0244) unless `--accept-new` says the change is expected,
//     as SSH treats a host key that changed.

// "ed25519-<hex public key>", the hash string, and the hex signature: whether it verifies.
verify_signature :: proc(key, hash, sig_hex: string) -> bool {
	if !strings.has_prefix(key, "ed25519-") do return false
	pub_raw, ok1 := native.bytes_unhex(key[len("ed25519-"):], context.temp_allocator)
	sig_raw, ok2 := native.bytes_unhex(sig_hex, context.temp_allocator)
	if !ok1 || !ok2 || len(pub_raw) != ed25519.PUBLIC_KEY_SIZE || len(sig_raw) != ed25519.SIGNATURE_SIZE do return false
	pub: ed25519.Public_Key
	if !ed25519.public_key_set_bytes(&pub, transmute([]u8)pub_raw) do return false
	return ed25519.verify(&pub, transmute([]u8)hash, transmute([]u8)sig_raw)
}

@(private = "file")
config_dir :: proc() -> string {
	if d, ok := os.lookup_env("ZL_CONFIG", context.allocator); ok && d != "" do return d
	home, _ := os.lookup_env("HOME", context.allocator)
	p, _ := filepath.join({home, ".config", "zl"})
	return p
}

@(private = "file")
first_use_path :: proc() -> string {
	p, _ := filepath.join({config_dir(), "first-use"})
	return p
}

// Records `url` → `hash` the first time; refuses (Z0244) a url whose content changed since.
first_use_check :: proc(url, hash: string, accept_new: bool) -> bool {
	path := first_use_path()
	data, _ := os.read_entire_file(path, context.temp_allocator)
	lines := strings.split_lines(string(data), context.temp_allocator)
	out := make([dynamic]string, context.temp_allocator)
	seen := false
	for line in lines {
		if line == "" do continue
		sp := strings.index_byte(line, ' ')
		if sp < 0 do continue
		if line[:sp] == url {
			seen = true
			old := line[sp + 1:]
			if old != hash && !accept_new {
				fmt.eprintf("error[Z0244]: %s now serves %s, but it served %s when it was first fetched (%s); refusing it. If the change is expected, run `zl add %s --accept-new`\n", url, hash, old, path, url)
				return false
			}
			append(&out, fmt.tprintf("%s %s", url, hash))
			continue
		}
		append(&out, line)
	}
	if !seen do append(&out, fmt.tprintf("%s %s", url, hash))
	os.make_directory_all(config_dir())
	text := strings.concatenate({strings.join(out[:], "\n", context.temp_allocator), "\n"}, context.temp_allocator)
	return os.write_entire_file(path, transmute([]u8)text) == nil
}

// `zl key new <file>`: writes a private key (hex) to <file> and prints its public key.
cmd_key :: proc(args: []string) -> int {
	if len(args) < 2 || args[0] != "new" {fmt.eprintln("usage: zl key new <private-key-file>"); return 2}
	if !crypto.HAS_RAND_BYTES {fmt.eprintln("error: no system random source"); return 2}
	priv: ed25519.Private_Key
	if !ed25519.private_key_generate(&priv) {fmt.eprintln("error: key generation failed"); return 2}
	raw: [ed25519.PRIVATE_KEY_SIZE]u8
	ed25519.private_key_bytes(&priv, raw[:])
	pub: [ed25519.PUBLIC_KEY_SIZE]u8
	ed25519.private_key_public_bytes(&priv, pub[:])
	ed25519.private_key_clear(&priv)
	text := strings.concatenate({native.bytes_hex(string(raw[:]), context.temp_allocator), "\n"}, context.temp_allocator)
	if os.write_entire_file(args[1], transmute([]u8)text, {.Read_User, .Write_User}) != nil {fmt.eprintf("error: cannot write %s\n", args[1]); return 2}
	fmt.printf("ed25519-%s\n", native.bytes_hex(string(pub[:]), context.temp_allocator))
	return 0
}

// `zl sign <archive> --key <private-key-file>`: writes <archive>.sig.
cmd_sign :: proc(args: []string) -> int {
	archive, keyfile := "", ""
	for a, i in args {
		if a == "--key" && i + 1 < len(args) do keyfile = args[i + 1]
		else if archive == "" && !strings.has_prefix(a, "--") && (i == 0 || args[i - 1] != "--key") do archive = a
	}
	if archive == "" || keyfile == "" {fmt.eprintln("usage: zl sign <archive> --key <private-key-file>"); return 2}
	kd, kerr := os.read_entire_file(keyfile, context.temp_allocator)
	if kerr != nil {fmt.eprintf("error: cannot read %s\n", keyfile); return 2}
	raw, ok := native.bytes_unhex(strings.trim_space(string(kd)), context.temp_allocator)
	priv: ed25519.Private_Key
	if !ok || !ed25519.private_key_set_bytes(&priv, transmute([]u8)raw) {fmt.eprintf("error: %s is not a key from `zl key new`\n", keyfile); return 2}
	data, derr := os.read_entire_file(archive, context.temp_allocator)
	if derr != nil {fmt.eprintf("error: cannot read %s\n", archive); return 2}
	hash := strings.concatenate({"sha256-", native.bytes_hex(native.digest(string(data), 1, context.temp_allocator), context.temp_allocator)}, context.temp_allocator)
	sig: [ed25519.SIGNATURE_SIZE]u8
	ed25519.sign(&priv, transmute([]u8)hash, sig[:])
	ed25519.private_key_clear(&priv)
	out := strings.concatenate({archive, ".sig"}, context.temp_allocator)
	text := strings.concatenate({native.bytes_hex(string(sig[:]), context.temp_allocator), "\n"}, context.temp_allocator)
	if os.write_entire_file(out, transmute([]u8)text) != nil {fmt.eprintf("error: cannot write %s\n", out); return 2}
	fmt.printf("signed %s (%s) as %s\n", archive, hash, out)
	return 0
}
