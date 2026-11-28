package main

import "../driver"
import "../native"
import "../zvm"
import "core:compress/deflate"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"

// `zl add <url> [--name n]` and `zl fetch` (spec §20.6). A url dependency is a `.tar.gz`
// pinned by the SHA-256 of the archive: `zl add` downloads it, writes `{ url, hash }` into
// package.zl and unpacks it into the content-addressed cache; `zl fetch` brings back every
// dependency the manifest (and, transitively, each dependency's manifest) names, verifying
// each hash; `zl.lock` lists the whole transitive set. There is no version solver: two
// packages that pin different hashes of one dependency get two copies, with distinct types.
// Downloading runs a small Zlang program on the toolchain's own `Http` client.

FETCH_PROGRAM :: `fn main() -> Int
    args = Env.args()
    r = Http.get(args[0])
    if r.status != 200 then
        Stderr.print("{args[0]}: HTTP {r.status}")
        1
    else
        Fs.writeBytes(args[1], r.bytes())
        0
    end
end
`

@(private = "file")
download :: proc(url, to: string) -> bool {
	s := driver.load_text("<zl fetch>", FETCH_PROGRAM, false, nil)
	if s.sink.error_count > 0 {
		print_diags(s)
		return false
	}
	args := make([]string, 2)
	args[0], args[1] = url, to
	zvm.program_args = args
	saved := extra_grants
	extra_grants = make([dynamic]string)
	append(&extra_grants, "Net")
	defer extra_grants = saved
	r := execute(s, nil, -1)
	if d, has := r.defect.?; has {
		fmt.eprintf("error: fetching %s: %s\n", url, d.message)
		return false
	}
	return r.ok && r.status == 0
}

@(private = "file")
sha256_of :: proc(data: []u8) -> string {
	d := native.digest(string(data), 1, context.temp_allocator)
	return strings.concatenate({"sha256-", native.bytes_hex(d, context.temp_allocator)})
}

// Unpacks a .tar.gz into `dir`, dropping a single top-level directory if every entry is in one.
@(private = "file")
untar_gz :: proc(archive: []u8, dir: string) -> (msg: string) {
	out := make([dynamic]u8)
	if err := deflate.inflate_gzip(&out, archive); err != nil do return fmt.tprintf("not a gzip archive (%v)", err)
	data := out[:]
	Entry :: struct {
		name:  string,
		dir:   bool,
		body:  []u8,
	}
	entries := make([dynamic]Entry, context.temp_allocator)
	off := 0
	for off + 512 <= len(data) {
		h := data[off:off + 512]
		if slice.all_of(h, 0) do break
		cstr :: proc(b: []u8) -> string {
			n := 0
			for n < len(b) && b[n] != 0 do n += 1
			return string(b[:n])
		}
		name := cstr(h[0:100])
		if prefix := cstr(h[345:500]); prefix != "" do name = fmt.tprintf("%s/%s", prefix, name)
		size, _ := strconv.parse_int(strings.trim_space(cstr(h[124:136])), 8)
		kind := h[156]
		body_off := off + 512
		if body_off + size > len(data) do return "a truncated tar archive"
		if kind == '0' || kind == 0 || kind == '5' {
			if filepath.is_abs(name) || strings.contains(name, "..") do return fmt.tprintf("an unsafe path in the archive: %s", name)
			append(&entries, Entry{name = strings.trim_prefix(name, "./"), dir = kind == '5', body = data[body_off:body_off + size]})
		}
		off = body_off + (size + 511) / 512 * 512
	}
	// one top-level directory for everything: strip it (`pkg-1.0/src/x.zl` → `src/x.zl`)
	top := ""
	single := true
	for e in entries {
		first := e.name
		if i := strings.index_byte(e.name, '/'); i >= 0 {
			first = e.name[:i]
		} else if !e.dir {
			single = false // a file at the top level
			break
		}
		if top == "" {
			top = first
		} else if top != first {
			single = false
			break
		}
	}
	if !single do top = ""
	os.make_directory_all(dir)
	for e in entries {
		name := e.name
		if top != "" do name = strings.trim_prefix(strings.trim_prefix(name, top), "/")
		if name == "" do continue
		p, _ := filepath.join({dir, name})
		if e.dir {
			os.make_directory_all(p)
			continue
		}
		os.make_directory_all(filepath.dir(p))
		if os.write_entire_file(p, e.body) != nil do return fmt.tprintf("cannot write %s", p)
	}
	return ""
}

// Downloads `url`, checks it against `want` (when given) and, with a publisher `key`, its
// signature (`url.sig`), then records it in the first-use log and unpacks it into the cache.
@(private = "file")
fetch_into_cache :: proc(url, want: string, key := "", accept_new := false) -> (hash: string, ok: bool) {
	tmp := fmt.tprintf("%s.download", package_tmp())
	if !download(url, tmp) do return "", false
	data, err := os.read_entire_file(tmp, context.allocator)
	os.remove(tmp)
	if err != nil do return "", false
	hash = sha256_of(data)
	if want != "" && hash != want {
		fmt.eprintf("error[Z0237]: %s has hash %s, but the manifest pins %s; refusing it\n", url, hash, want)
		return "", false
	}
	if key != "" {
		// the publisher signed the archive's hash: `zl sign` writes `<archive>.sig` next to it
		stmp := fmt.tprintf("%s.sig", package_tmp())
		got_sig := download(fmt.tprintf("%s.sig", url), stmp)
		sig_data, serr := os.read_entire_file(stmp, context.allocator)
		os.remove(stmp)
		if !got_sig || serr != nil || !verify_signature(key, hash, strings.trim_space(string(sig_data))) {
			fmt.eprintf("error[Z0243]: %s is not signed by the key the manifest pins (%s); refusing it\n", url, key)
			return "", false
		}
	}
	if !first_use_check(url, hash, accept_new) do return "", false
	dest := driver.package_cache_path(hash)
	if os.exists(dest) do return hash, true
	if msg := untar_gz(data, dest); msg != "" {
		fmt.eprintf("error: %s: %s\n", url, msg)
		return "", false
	}
	return hash, true
}

@(private = "file")
package_tmp :: proc() -> string {
	p, _ := filepath.join({driver.package_cache_dir(), fmt.tprintf("tmp-%d", os.get_pid())})
	os.make_directory_all(driver.package_cache_dir())
	return p
}

// The default name of a dependency: the archive's base name without its extension and version
// (`http_extra-0.4.tar.gz` → `http_extra`).
@(private = "file")
dep_name :: proc(url: string) -> string {
	base := url[strings.last_index_byte(url, '/') + 1:]
	for ext in ([]string{".tar.gz", ".tgz"}) do base = strings.trim_suffix(base, ext)
	if i := strings.last_index_byte(base, '-'); i > 0 && i + 1 < len(base) && base[i + 1] >= '0' && base[i + 1] <= '9' do base = base[:i]
	return base
}

cmd_add :: proc(args: []string) -> int {
	if len(args) < 1 {fmt.eprintln("usage: zl add <url> [--name name] [--key ed25519-…] [--accept-new]"); return 2}
	url := args[0]
	name := dep_name(url)
	key := ""
	accept_new := false
	for a, i in args {
		if a == "--name" && i + 1 < len(args) do name = args[i + 1]
		if a == "--key" && i + 1 < len(args) do key = args[i + 1]
		if a == "--accept-new" do accept_new = true
	}
	hash, ok := fetch_into_cache(url, "", key, accept_new)
	if !ok do return 1
	key_field := key != "" ? fmt.tprintf(", key: %q", key) : ""
	mpath, has := driver.find_manifest(".")
	if !has {
		mpath = "package.zl"
		base := filepath.base(os.get_working_directory(context.allocator) or_else ".")
		text := fmt.tprintf("export({{\n    name: %q,\n    version: \"0.1.0\",\n    deps: {{\n        %s: {{ url: %q, hash: %q%s }},\n    }},\n}})\n", base, name, url, hash, key_field)
		if os.write_entire_file(mpath, transmute([]u8)text) != nil {
			fmt.eprintln("error: cannot write package.zl")
			return 2
		}
	} else {
		data, _ := os.read_entire_file(mpath, context.allocator)
		text := string(data)
		entry := fmt.tprintf("\n        %s: {{ url: %q, hash: %q%s }},", name, url, hash, key_field)
		if i := strings.index(text, "deps: {"); i >= 0 {
			at := i + len("deps: {")
			text = strings.concatenate({text[:at], entry, text[at:]})
		} else if j := strings.last_index(text, "})"); j >= 0 {
			text = strings.concatenate({strings.trim_right_space(text[:j]), fmt.tprintf("\n    deps: {{%s\n    }},\n", entry), text[j:]})
		}
		if os.write_entire_file(mpath, transmute([]u8)text) != nil {
			fmt.eprintln("error: cannot write package.zl")
			return 2
		}
	}
	fmt.printf("added %s (%s)\n", name, hash)
	return write_lock(filepath.dir(mpath))
}

cmd_fetch :: proc() -> int {
	mpath, has := driver.find_manifest(".")
	if !has {fmt.eprintln("error: no package.zl here or above"); return 2}
	if !fetch_all(mpath) do return 1
	return write_lock(filepath.dir(mpath))
}

// Fetches every url dependency of the manifest and of theirs; true when all are in the cache.
@(private = "file")
fetch_all :: proc(mpath: string) -> bool {
	m, ok := driver.read_manifest(mpath)
	if !ok {
		fmt.eprintf("error[Z0235]: %s is not a valid manifest\n", mpath)
		return false
	}
	for d in m.deps {
		root := ""
		if d.path != "" {
			root, _ = filepath.join({m.dir, d.path})
		} else {
			root = driver.package_cache_path(d.hash)
			if !os.exists(root) {
				fmt.printf("fetching %s\n", d.url)
				if _, got := fetch_into_cache(d.url, d.hash, d.key); !got do return false
			}
		}
		sub, _ := filepath.join({root, "package.zl"})
		if os.exists(sub) && !fetch_all(sub) do return false
	}
	return true
}

// zl.lock: every url dependency of the package, transitively, with its hash.
@(private = "file")
write_lock :: proc(dir: string) -> int {
	lines := make([dynamic]string)
	collect :: proc(mpath: string, lines: ^[dynamic]string) {
		m, ok := driver.read_manifest(mpath)
		if !ok do return
		for d in m.deps {
			root := ""
			if d.path != "" {
				root, _ = filepath.join({m.dir, d.path})
			} else {
				line := fmt.aprintf("%s %s %s", d.name, d.hash, d.url)
				if !slice.contains(lines[:], line) do append(lines, line)
				root = driver.package_cache_path(d.hash)
			}
			sub, _ := filepath.join({root, "package.zl"})
			if os.exists(sub) do collect(sub, lines)
		}
	}
	mpath, _ := filepath.join({dir, "package.zl"})
	collect(mpath, &lines)
	slice.sort(lines[:])
	b := strings.builder_make()
	strings.write_string(&b, "# zl.lock: every url dependency, transitively (name hash url). Written by `zl add` and `zl fetch`.\n")
	for l in lines do fmt.sbprintf(&b, "%s\n", l)
	lp, _ := filepath.join({dir, "zl.lock"})
	if os.write_entire_file(lp, transmute([]u8)strings.to_string(b)) != nil {
		fmt.eprintln("error: cannot write zl.lock")
		return 2
	}
	return 0
}
