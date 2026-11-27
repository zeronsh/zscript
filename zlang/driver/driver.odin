// Package driver: the front-end pipeline shared by the `zl` CLI and the embedding library:
// prelude + file + imports → parse → check.
package driver

import "../check"
import "../diag"
import "../syntax"
import "../zvm"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

PRELUDE :: #load("../../std/prelude.zl", string)

// A standard module, unless a file at `target` shadows it.
std_module :: proc(rel, target: string) -> (string, bool) {
	if os.exists(target) do return "", false
	for sm in STD_MODULES {
		if sm[0] == rel || fmt.tprintf("%s.zl", sm[0]) == rel do return sm[1], true
	}
	return "", false
}

// Standard modules shipped inside the binary: `import("zeron/ui")` needs no file.
STD_MODULES := [?][2]string {
	{"zeron/ui", #load("../../std/zeron/ui.zl", string)},
}

Session :: struct {
	program: ^zvm.Program,
	user_module: ^syntax.Module,
	sink:    diag.Sink,
	checker: check.Checker,
	modules: [dynamic]^syntax.Module,
	user:    int,
	json:    bool,
}

load :: proc(path: string, json: bool) -> (^Session, bool) {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		s := new(Session)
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
	s := new(Session)
	s.json = json
	pf := diag.add_source(&s.sink, "<prelude>", PRELUDE)
	s.sink.current = pf
	pm := new(syntax.Module)
	pm^ = syntax.parse_module(PRELUDE, &s.sink, pf)
	append(&s.modules, pm)
	s.user = diag.add_source(&s.sink, path, text)
	s.sink.current = s.user
	um := new(syntax.Module)
	um^ = syntax.parse_module(text, &s.sink, s.user)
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
		abs, _ := filepath.abs(target)
		if _, is_std := std_module(rel, target); is_std do abs = fmt.aprintf("<std>/%s", rel) // one key per std module
		prefix, done := loaded[abs]
		if !done {
			if loading[abs] {
				s.sink.current = m.file
				d := diag.error(&s.sink, "Z0233", l.value.span, "import cycle: `%s` is already being loaded", rel)
				diag.with_help(d, "move the shared declarations into a third module both can import")
				continue
			}
			data, err := os.read_entire_file(target, context.allocator)
			if std_src, is_std := std_module(rel, target); is_std {
				data = transmute([]u8)std_src
				target = fmt.aprintf("<std>/%s.zl", strings.trim_suffix(rel, ".zl"))
				err = nil
			}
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
			prefix = fmt.aprintf("%s.", strings.trim_suffix(rel, ".zl"))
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
