package driver

import "../diag"
import "../syntax"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

// Packages (spec §20.6). A package is a directory with a `package.zl`: a Zlang module whose
// only content is `export({ name, version, deps })`, a pure record. It is read from its syntax
// (literal strings and records, no evaluation), so it needs no second parser and no code runs
// to learn a package's dependencies. A dependency is `{ path: "../shared" }` or
// `{ url: "https://…/x.tar.gz", hash: "sha256-…" }`; a url dependency lives, unpacked, in the
// content-addressed cache (`$ZL_CACHE`, default `~/.cache/zl/pkg/<hash>`), put there by
// `zl add` or `zl fetch` and verified by its hash. `import("dep/module")` resolves into a
// dependency the importing file's package names; any other import is relative to the file.

Dependency :: struct {
	name: string,
	path: string, // a path dependency, relative to the package
	url:  string,
	hash: string, // `sha256-<hex>` of the archive
	key:  string, // `ed25519-<hex>`: the publisher's key; the archive must be signed with it (register 158)
}

Manifest :: struct {
	dir:     string, // the package's directory
	name:    string,
	version: string,
	deps:    [dynamic]Dependency,
	file:    string,
}

// The cache directory for url dependencies.
package_cache_dir :: proc() -> string {
	if d, ok := os.lookup_env("ZL_CACHE", context.allocator); ok && d != "" do return d
	home, _ := os.lookup_env("HOME", context.allocator)
	p, _ := filepath.join({home, ".cache", "zl", "pkg"})
	return p
}

// Where a url dependency with this hash is unpacked.
package_cache_path :: proc(hash: string) -> string {
	p, _ := filepath.join({package_cache_dir(), hash})
	return p
}

// The nearest `package.zl` at or above `dir`, if any.
find_manifest :: proc(dir: string) -> (path: string, ok: bool) {
	d, _ := filepath.abs(dir)
	for {
		p, _ := filepath.join({d, "package.zl"})
		if os.exists(p) do return p, true
		parent := filepath.dir(d)
		if parent == d || parent == "" do return "", false
		d = parent
	}
}

// Reads a manifest; errors go to `sink` (Z0235) when it is given.
read_manifest :: proc(path: string, sink: ^diag.Sink = nil) -> (m: Manifest, ok: bool) {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil do return m, false
	text := string(data)
	m.dir = filepath.dir(path)
	m.file = path
	bad :: proc(sink: ^diag.Sink, path, text: string, span: diag.Span, msg: string) {
		if sink == nil do return
		f := diag.add_source(sink, path, text)
		saved := sink.current
		sink.current = f
		d := diag.error(sink, "Z0235", span, "%s", msg)
		diag.with_help(d, "a manifest is `export({ name: \"app\", version: \"0.1.0\", deps: { http: { url: \"…\", hash: \"sha256-…\" }, shared: { path: \"../shared\" } } })`")
		sink.current = saved
	}
	open := strings.index(text, "export(")
	close := strings.last_index_byte(text, ')')
	if open < 0 || close < open {
		bad(sink, path, text, {0, 0}, "a package manifest is one `export({ ... })` of a record")
		return m, false
	}
	// parse the record as the value of a binding, at its own offsets
	inner_start := open + len("export(")
	src := strings.concatenate({strings.repeat(" ", inner_start - 4, context.temp_allocator), "m = ", text[inner_start:close]})
	scratch: diag.Sink
	f := diag.add_source(&scratch, path, src)
	scratch.current = f
	mod := syntax.parse_module(src, &scratch, f)
	if scratch.error_count > 0 || len(mod.items) != 1 {
		bad(sink, path, text, {u32(open), u32(close)}, "the manifest's record does not parse")
		return m, false
	}
	let, isl := mod.items[0].(^syntax.Let_S)
	rec: syntax.Record_E
	isr := false
	if isl do rec, isr = let.value.v.(syntax.Record_E)
	if !isl || !isr {
		bad(sink, path, text, {u32(open), u32(close)}, "a package manifest exports a record")
		return m, false
	}
	str :: proc(e: ^syntax.Expr) -> (string, bool) {
		s, ok := e.v.(syntax.Str_E)
		return s.value, ok
	}
	for fi in rec.fields {
		switch fi.name {
		case "name":    m.name, _ = str(fi.value)
		case "version": m.version, _ = str(fi.value)
		case "deps":
			deps, isd := fi.value.v.(syntax.Record_E)
			if !isd {
				bad(sink, path, text, fi.value.span, "`deps` is a record of dependencies")
				return m, false
			}
			for df in deps.fields {
				dep := Dependency{name = df.name}
				dr, isdr := df.value.v.(syntax.Record_E)
				if !isdr {
					bad(sink, path, text, df.value.span, fmt.tprintf("dependency `%s` is a record: `{{ path: \"…\" }}` or `{{ url: \"…\", hash: \"sha256-…\" }}`", df.name))
					return m, false
				}
				for x in dr.fields {
					v, iss := str(x.value)
					if !iss {
						bad(sink, path, text, x.value.span, "a dependency's fields are literal strings")
						return m, false
					}
					switch x.name {
					case "path": dep.path = v
					case "url":  dep.url = v
					case "hash": dep.hash = v
					case "key":  dep.key = v
					}
				}
				if dep.path == "" && (dep.url == "" || dep.hash == "") {
					bad(sink, path, text, df.value.span, fmt.tprintf("dependency `%s` needs a `path`, or a `url` with its `hash` (`zl add <url>` writes both)", df.name))
					return m, false
				}
				append(&m.deps, dep)
			}
		}
	}
	return m, true
}

// The directory of dependency `name` of the package around `dir`: ("", false) when the
// package names no such dependency; ok with `missing` set when a url dependency isn't fetched.
resolve_dependency :: proc(dir, name: string) -> (root: string, prefix: string, found: bool, missing: string) {
	mpath, has := find_manifest(dir)
	if !has do return "", "", false, ""
	m, ok := read_manifest(mpath)
	if !ok do return "", "", false, ""
	for d in m.deps {
		if d.name != name do continue
		if d.path != "" {
			p, _ := filepath.join({m.dir, d.path})
			abs, _ := filepath.abs(p)
			return abs, d.name, true, ""
		}
		root = package_cache_path(d.hash)
		if !os.exists(root) do return "", "", true, fmt.tprintf("`%s` (%s) is not fetched: run `zl fetch`", d.name, d.url)
		// two versions of one package are two packages: the hash is part of the identity
		return root, fmt.aprintf("%s@%s", d.name, d.hash[len("sha256-"):][:12]), true, ""
	}
	return "", "", false, ""
}
