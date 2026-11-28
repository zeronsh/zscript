// Package driver: the front-end pipeline shared by the `zl` CLI and the embedding library:
// prelude + file + imports → parse → check.
package driver

import "../check"
import "../diag"
import "../syntax"
import "../zvm"
import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:strings"

PRELUDE :: #load("../../std/prelude.zl", string)
// check.prelude_text_hash(PRELUDE), at compile time: which prelude the generated tables match
PRELUDE_HASH :: #hash(PRELUDE, "fnv64a")


Session :: struct {
	program: ^zvm.Program,
	user_module: ^syntax.Module,
	sink:    diag.Sink,
	checker: check.Checker,
	modules: [dynamic]^syntax.Module,
	user:    int,
	json:    bool,
	// everything parsing and checking allocate (register 165): one arena, freed whole by
	// free_session when nothing compiled from the session outlives it (a language server's
	// previous check of a document)
	arena:      virtual.Arena,
	owns_arena: bool,
}

new_session :: proc() -> ^Session {
	s := new(Session, runtime.heap_allocator())
	s.owns_arena = virtual.arena_init_growing(&s.arena) == nil
	return s
}

// The program of a checked session, for a VM, detached from the session (register 165): it is
// compiled in the session's arena and goes through the image format, which copies everything a
// program keeps (as `zl build` and `zl_load_image` do), so the session can be freed as soon as
// the caller has read what it needs. The prelude's text stays out of the sources, as in an
// image. `p` is nil (with `msg`) only if the two disagree, which is a bug.
compile_detached :: proc(s: ^Session, prev: ^zvm.Program) -> (p: ^zvm.Program, files: []zvm.Source_File, msg: string) {
	image: []u8
	{
		context.allocator = session_allocator(s)
		built := zvm.compile_program(&s.checker, s.modules[:], s.checker.file_prefix, prev)
		fs := make([dynamic]zvm.Source_File)
		for src, i in s.sink.sources do append(&fs, zvm.Source_File{path = src.path, text = i == 0 ? "" : src.text})
		image = zvm.serialize(built, fs[:])
		zvm.discard_program(built) // its constants go back to the collector; the rest goes with the arena
	}
	return zvm.deserialize(image)
}

// Keeps only what a running program still needs from its session, its sink (sources, for
// defect locations, and diagnostics), copied to the heap, and frees the rest (register 165):
// a long VM run doesn't hold the parsed and typed program. Call it once the program is
// detached (compile_detached); afterwards only `s.sink`, `s.user`, `s.json` and `s.program`
// may be used.
shrink_session :: proc(s: ^Session) {
	if !s.owns_arena do return
	h := runtime.heap_allocator()
	kept := diag.Sink{error_count = s.sink.error_count, current = s.sink.current}
	kept.sources = make([dynamic]diag.Source, 0, len(s.sink.sources), h)
	for src in s.sink.sources {
		c := diag.Source{path = strings.clone(src.path, h)}
		// the prelude's text is the binary's own
		c.text = raw_data(src.text) == raw_data(PRELUDE) ? src.text : strings.clone(src.text, h)
		c.line_starts = make([dynamic]u32, len(src.line_starts), h)
		copy(c.line_starts[:], src.line_starts[:])
		append(&kept.sources, c)
	}
	kept.diags = make([dynamic]diag.Diagnostic, 0, len(s.sink.diags), h)
	for d in s.sink.diags {
		c := d
		c.code = strings.clone(d.code, h)
		c.message = strings.clone(d.message, h)
		c.help = strings.clone(d.help, h)
		c.labels = make([dynamic]diag.Label, 0, len(d.labels), h)
		for l in d.labels {
			cl := l
			cl.message = strings.clone(l.message, h)
			append(&c.labels, cl)
		}
		c.notes = make([dynamic]string, 0, len(d.notes), h)
		for n in d.notes do append(&c.notes, strings.clone(n, h))
		c.fixes = make([dynamic]diag.Fix, 0, len(d.fixes), h)
		for f in d.fixes {
			cf := diag.Fix{title = strings.clone(f.title, h), applicability = f.applicability}
			cf.edits = make([dynamic]diag.Edit, 0, len(f.edits), h)
			for e in f.edits do append(&cf.edits, diag.Edit{span = e.span, replace = strings.clone(e.replace, h)})
			append(&c.fixes, cf)
		}
		append(&kept.diags, c)
	}
	if check.printer_types == &s.checker.types do check.printer_types = nil
	virtual.arena_destroy(&s.arena)
	s.owns_arena = false
	s.sink = kept
	s.checker = {}
	s.modules = nil
	s.user_module = nil
}

// The session's arena, for more work whose results go when the session does.
session_allocator :: proc(s: ^Session) -> runtime.Allocator {
	return s.owns_arena ? virtual.arena_allocator(&s.arena) : context.allocator
}

// Frees a session and everything its load allocated. Only for a session nothing refers to any
// more: no program compiled from it runs, no type or syntax from it is kept.
free_session :: proc(s: ^Session) {
	if s == nil do return
	if check.printer_types == &s.checker.types do check.printer_types = nil
	if s.owns_arena do virtual.arena_destroy(&s.arena)
	free(s, runtime.heap_allocator())
}

load :: proc(path: string, json: bool) -> (^Session, bool) {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		s := new_session()
		s.json = json
		if json {
			fmt.printf(`{{"error":"cannot read file","file":%q}}` + "\n", path)
		} else {
			fmt.eprintf("error: cannot read `%s`\n", path)
		}
		return s, false
	}
	return load_text(path, string(data), json, nil), true
}

// Parses and checks `text` (named `path`, which also anchors relative imports).
// `host_effects` are effects the embedding host provides natively, like `Console`.
load_text :: proc(path, text: string, json: bool, host_effects: []string) -> ^Session {
	return load_text_extra(path, text, json, host_effects, nil)
}

load_text_extra :: proc(path, text: string, json: bool, host_effects: []string, natives: []Native_Ext) -> ^Session {
	s := new_session()
	// assigned at this procedure's scope, unconditionally: a `context` change lasts until the
	// end of the block it is made in, and `if … do` is a block
	context.allocator = s.owns_arena ? virtual.arena_allocator(&s.arena) : context.allocator
	// ZL_ALLOC_SITES=1: count this load's allocations by where they come from (diag/allocsites.odin)
	sites: diag.Alloc_Sites
	counting := diag.alloc_sites_on()
	sites.inner = context.allocator
	context.allocator = counting ? diag.alloc_sites_allocator(&sites) : context.allocator
	temp_sites: diag.Alloc_Sites
	temp_sites.inner = context.temp_allocator
	context.temp_allocator = counting ? diag.alloc_sites_allocator(&temp_sites) : context.temp_allocator
	defer if counting {
		diag.alloc_sites_report(&sites)
		fmt.eprintln("[alloc] the temporary allocator:")
		diag.alloc_sites_report(&temp_sites)
	}
	s.json = json
	pf := diag.add_source(&s.sink, "<prelude>", PRELUDE)
	s.sink.current = pf
	pm := new(syntax.Module)
	diag.phase("start")
	// the prelude's function bodies are parsed when the program reaches them (register 163),
	// unless every one will be inferred anyway
	lazy: []i32
	if !check.infer_everything && len(check.PRELUDE_BODIES) > 0 && check.PRELUDE_GRAPH_HASH == PRELUDE_HASH do lazy = check.PRELUDE_BODIES[:]
	pm^ = syntax.parse_module(PRELUDE, &s.sink, pf, lazy)
	diag.phase("parse prelude")
	append(&s.modules, pm)
	// native extensions' descriptors: their effects, declared for the program (spec §20.4)
	for e in natives {
		nf := diag.add_source(&s.sink, e.path, e.descriptor)
		s.checker.native_files[nf] = true
		s.sink.current = nf
		nm := new(syntax.Module)
		nm^ = syntax.parse_module(e.descriptor, &s.sink, nf)
		append(&s.modules, nm)
	}
	s.user = diag.add_source(&s.sink, path, text)
	s.sink.current = s.user
	um := new(syntax.Module)
	um^ = syntax.parse_module(text, &s.sink, s.user)
	diag.phase("parse program")
	loading := make(map[string]bool)
	loaded := make(map[string]string) // absolute path → module prefix
	load_imports(s, um, path, &loading, &loaded)
	append(&s.modules, um)
	s.user_module = um
	s.checker.sink = &s.sink
	roots := make([dynamic]string)
	for r in check.ROOT_EFFECTS do append(&roots, r)
	for h in host_effects do append(&roots, h)
	s.checker.root_effects = roots[:]
	check.check_program(&s.checker, s.modules[:], s.user)
	diag.phase("check (rest)")
	if s.checker.lazy_miss && !check.infer_everything {
		// the program reached prelude code the reachability pass left out (register 161):
		// check it again, inferring the whole prelude (correct, and as slow as before)
		if v, ok := os.lookup_env("ZL_DEBUG_LAZY", context.temp_allocator); ok && v == "1" do fmt.eprintf("[zl] %s: inference reached prelude code left out; checking again with all of it\n", path)
		check.infer_everything = true
		defer check.infer_everything = false
		again := load_text_extra(path, text, json, host_effects, natives)
		free_session(s)
		return again
	}
	return s
}

// Loads every `alias = import("path")` of `m` (relative to `path`), dependencies first.
// Each module's functions and values live under a prefix (`path.`); aliases map to it.
load_imports :: proc(s: ^Session, m: ^syntax.Module, path: string, loading: ^map[string]bool, loaded: ^map[string]string) {
	dir := filepath.dir(path)
	for item in m.items {
		l, ok := item.(^syntax.Let_S)
		if !ok do continue
		rel, isimp := check.import_path(l)
		if !isimp do continue
		file := strings.has_suffix(rel, ".zl") ? rel : fmt.tprintf("%s.zl", rel)
		target := file
		if !filepath.is_abs(file) do target, _ = filepath.join({dir, file})
		module_name := strings.trim_suffix(rel, ".zl")
		// `import("dep/module")`: a dependency the package names (spec §20.6)
		if slash := strings.index_byte(rel, '/'); slash > 0 && !strings.has_prefix(rel, ".") {
			root, dep_prefix, found, missing := resolve_dependency(dir, rel[:slash])
			if found && missing != "" {
				s.sink.current = m.file
				d := diag.error(&s.sink, "Z0236", l.value.span, "dependency %s", missing)
				diag.with_help(d, "`zl fetch` downloads every dependency named in package.zl (and checks its hash)")
				continue
			}
			if found {
				target, _ = filepath.join({root, file[slash + 1:]})
				module_name = fmt.tprintf("%s/%s", dep_prefix, strings.trim_suffix(rel[slash + 1:], ".zl"))
			}
		}
		abs, _ := filepath.abs(target)
		prefix, done := loaded[abs]
		if !done {
			if loading[abs] {
				s.sink.current = m.file
				d := diag.error(&s.sink, "Z0233", l.value.span, "import cycle: `%s` is already being loaded", rel)
				diag.with_help(d, "move the shared declarations into a third module both can import")
				continue
			}
			data, err := os.read_entire_file(target, context.allocator)
			if err != nil {
				s.sink.current = m.file
				diag.error(&s.sink, "Z0234", l.value.span, "cannot read module `%s` (looked for %s)", rel, target)
				continue
			}
			loading[abs] = true
			f := diag.add_source(&s.sink, target, string(data))
			s.sink.current = f
			mm := new(syntax.Module)
			mm^ = syntax.parse_module(string(data), &s.sink, f)
			prefix = fmt.aprintf("%s.", module_name)
			s.checker.file_prefix[f] = prefix
			load_imports(s, mm, target, loading, loaded)
			append(&s.modules, mm)
			loading[abs] = false
			loaded[abs] = prefix
		}
		al := s.checker.aliases[m.file]
		if al == nil do al = make(map[string]string)
		al[l.name] = prefix
		s.checker.aliases[m.file] = al
	}
}

print_diags :: proc(s: ^Session) {
	b := strings.builder_make()
	if s.json {
		diag.render_json(&s.sink, &b)
		fmt.print(strings.to_string(b))
	} else {
		diag.render_human(&s.sink, &b)
		fmt.eprint(strings.to_string(b))
	}
}
