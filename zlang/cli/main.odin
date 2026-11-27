// zl — the Zlang command-line tool. Every command that produces information has a `--json`
// form, so agents never parse prose.
package main

import "../check"
import "../diag"
import "../format"
import "../syntax"
import "../t0"
import "../zvm"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"

PRELUDE :: #load("../../std/prelude.zl", string)
IDIOMS :: #load("../../docs/idioms.md", string)
VERSION :: "0.2.0-bootstrap"

USAGE :: `zl — the Zlang toolchain (bootstrap: front end + T0 reference evaluator)

usage:
  zl run   <file.zl> [--json] [--fuel N] [--engine vm|t0] [--allow Console,Async] [--trace out.jsonl]
                                           type-check, then run fn main() (bytecode VM by default)
  zl dev   <file.zl>                       run with live reload: save the file to swap code in, state kept
  zl check <file.zl> [--json]              diagnostics only (holes are reported, not errors)
  zl sig   <file.zl> [--json]              inferred signatures of every declaration
  zl test  <file.zl> [--json]              run test("...") do ... end blocks
  zl type  <file.zl>:<line>:<col> [--json] type of the innermost expression at a position
  zl diff  <old.zl> <new.zl> | <file.zl> --git REV
                                           signature and authority (effects) changes, for review
  zl fmt   <file.zl>… [--check|--stdout]   rewrite in the canonical layout (no options, idempotent)
  zl mcp                                   Model Context Protocol server on stdio (tools for agents)
  zl explain <CODE>                        explanation and idiomatic fix for a diagnostic code
  zl codes [--json]                        list every diagnostic code
  zl idioms                                the canonical style guide (one way to do each thing)
  zl version
`

// Execution engine: "vm" (the bytecode VM, default) or "t0" (the reference evaluator).
engine := "vm"
real_time := false // `--real-time`: Async.sleep really sleeps (default: a virtual clock)

// Hot reload (spec §11). `--reload-with v2.zl --reload-at T` swaps in v2 when the virtual
// clock reaches T (deterministic; for tests). `zl dev` watches the file instead.
stream_output := false // human `zl run`/`zl dev`: print as the program runs
allow_list: [dynamic]string // `--allow Console,Async`: the only root effects the program may use
allow_set := false
git_rev := ""
trace_path := ""             // `--trace file.jsonl` (or `-` for stderr): every host-boundary effect
reload_with := ""
reload_at: i64 = -1
reload_done := false
dev_session: ^Session
dev_path := ""
dev_mtime: i64
dev_checked: time.Tick

@(private)
apply_reload :: proc(vm: ^zvm.VM, path: string, prev: ^zvm.Program) -> bool {
	s2, ok := load(path, false)
	if !ok do return false
	if s2.sink.error_count > 0 {
		fmt.eprintf("[zl] reload of %s failed; the running version continues:\n", path)
		print_diags(s2)
		return false
	}
	np := zvm.compile_program(&s2.checker, s2.modules[:], s2.checker.file_prefix, prev)
	r := zvm.reload(vm, np)
	fmt.eprintf("[zl] reloaded %s: %d updated, %d signature change(s), %d added (generation %d)\n", path, r.updated, r.signature, r.added, np.gen)
	return true
}

reload_hook_timed :: proc(vm: ^zvm.VM) {
	if reload_done || reload_with == "" || vm.sched.clock < reload_at do return
	reload_done = true
	apply_reload(vm, reload_with, vm.p)
}

file_mtime :: proc(path: string) -> i64 {
	fi, err := os.stat(path, context.temp_allocator)
	if err != nil do return 0
	return time.to_unix_nanoseconds(fi.modification_time)
}

reload_hook_watch :: proc(vm: ^zvm.VM) {
	if time.duration_milliseconds(time.tick_since(dev_checked)) < 150 do return
	dev_checked = time.tick_now()
	mt := file_mtime(dev_path)
	if mt == dev_mtime do return
	dev_mtime = mt
	apply_reload(vm, dev_path, vm.p)
}

Run_Result :: struct {
	out:    string,
	steps:  i64,
	defect: Maybe(t0.Defect),
	ok:     bool,
}

// Runs `main` (or, when `body` is set, a test body) on the selected engine.
execute :: proc(s: ^Session, body: ^syntax.Expr, fuel: i64) -> Run_Result {
	if engine == "t0" {
		m := make_machine(s)
		m.fuel = fuel
		ok: bool
		if body == nil do _, ok = t0.call_main(m, "main")
		else do _, ok = t0.eval_root(m, body)
		return Run_Result{out = strings.to_string(m.out), steps = m.steps, defect = m.defect, ok = ok}
	}
	if s.program == nil do s.program = zvm.compile_program(&s.checker, s.modules[:], s.checker.file_prefix)
	vm := new(zvm.VM)
	zvm.vm_init(vm, s.program)
	vm.fuel = fuel
	vm.sched.real_time = real_time
	vm.stream_out = stream_output
	if trace_path != "" {
		if trace_path == "-" {
			vm.trace = os.stderr
		} else {
			fh, terr := os.open(trace_path, {.Write, .Create, .Trunc}, os.Permissions_Read_All + {.Write_User})
			if terr == nil do vm.trace = fh
		}
	}
	if reload_with != "" do vm.reload_hook = reload_hook_timed
	if dev_path != "" {
		vm.reload_hook = reload_hook_watch
		vm.sched.real_time = true
		dev_mtime = file_mtime(dev_path)
		dev_checked = time.tick_now()
	}
	ok: bool
	if body == nil {
		_, ok = zvm.run_fn(vm, "main")
	} else {
		pr := zvm.compile_entry(s.program, &s.checker, body, s.user, "test")
		_, ok = zvm.run_main_fiber(vm, pr, vm.root_caps)
	}
	r := Run_Result{out = strings.to_string(vm.out), steps = vm.steps, ok = ok}
	if d, has := vm.defect.?; has do r.defect = t0.Defect{code = d.code, message = d.message, span = d.span, file = d.file}
	return r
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

main :: proc() {
	// One growing arena for the whole process: the compiler and the T0 evaluator allocate
	// freely and release everything at exit (spec §7.6: bulk release, no per-object frees).
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) == nil {
		context.allocator = virtual.arena_allocator(&arena)
	}
	args := os.args[1:]
	if len(args) == 0 {
		fmt.print(USAGE)
		os.exit(2)
	}
	json := slice.contains(args, "--json")
	fuel: i64 = -1
	engine = "vm"
	positional: [dynamic]string
	for i := 1; i < len(args); i += 1 {
		a := args[i]
		if a == "--json" || a == "--check" || a == "--stdout" do continue
		if a == "--allow" && i + 1 < len(args) {
			allow_set = true
			for x in strings.split(args[i + 1], ",") do if x != "" do append(&allow_list, strings.trim_space(x))
			i += 1
			continue
		}
		if a == "--trace" && i + 1 < len(args) {
			trace_path = args[i + 1]
			i += 1
			continue
		}
		if a == "--git" && i + 1 < len(args) {
			git_rev = args[i + 1]
			i += 1
			continue
		}
		if a == "--reload-with" && i + 1 < len(args) {
			reload_with = args[i + 1]
			i += 1
			continue
		}
		if a == "--reload-at" && i + 1 < len(args) {
			v, ok := strconv.parse_i64(args[i + 1])
			if ok do reload_at = v
			i += 1
			continue
		}
		if a == "--real-time" {
			real_time = true
			continue
		}
		if a == "--engine" && i + 1 < len(args) {
			engine = args[i + 1]
			i += 1
			continue
		}
		if a == "--fuel" && i + 1 < len(args) {
			v, ok := strconv.parse_i64(args[i + 1])
			if ok do fuel = v
			i += 1
			continue
		}
		append(&positional, a)
	}
	switch args[0] {
	case "run":
		os.exit(cmd_run(positional[:], json, fuel))
	case "dev":
		// run with live reload: edit the file while it runs; state is preserved
		if len(positional) > 0 do dev_path = positional[0]
		os.exit(cmd_run(positional[:], json, fuel))
	case "check":
		os.exit(cmd_check(positional[:], json))
	case "sig":
		os.exit(cmd_sig(positional[:], json))
	case "test":
		os.exit(cmd_test(positional[:], json))
	case "type":
		os.exit(cmd_type(positional[:], json))
	case "explain":
		os.exit(cmd_explain(positional[:]))
	case "codes":
		os.exit(cmd_codes(json))
	case "diff":
		os.exit(cmd_diff(positional[:], json))
	case "mcp":
		os.exit(cmd_mcp())
	case "fmt":
		os.exit(cmd_fmt(positional[:], slice.contains(args, "--check"), slice.contains(args, "--stdout")))
	case "idioms":
		fmt.print(IDIOMS)
	case "version", "--version":
		fmt.println("zl", VERSION)
	case "help", "--help", "-h":
		fmt.print(USAGE)
	case:
		fmt.eprintf("unknown command `%s`\n\n%s", args[0], USAGE)
		os.exit(2)
	}
}

// Loads the prelude and `path`, parses and type-checks them.
load :: proc(path: string, json: bool) -> (^Session, bool) {
	s := new(Session)
	s.json = json
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		if json {
			fmt.printf(`{{"error":"cannot read file","file":%q}}` + "\n", path)
		} else {
			fmt.eprintf("error: cannot read `%s`\n", path)
		}
		return s, false
	}
	pf := diag.add_source(&s.sink, "<prelude>", PRELUDE)
	s.sink.current = pf
	pm := new(syntax.Module)
	pm^ = syntax.parse_module(PRELUDE, &s.sink, pf)
	append(&s.modules, pm)
	s.user = diag.add_source(&s.sink, path, string(data))
	s.sink.current = s.user
	um := new(syntax.Module)
	um^ = syntax.parse_module(string(data), &s.sink, s.user)
	loading := make(map[string]bool)
	loaded := make(map[string]string) // absolute path → module prefix
	load_imports(s, um, path, &loading, &loaded)
	append(&s.modules, um)
	s.user_module = um
	s.checker.sink = &s.sink
	check.check_program(&s.checker, s.modules[:], s.user)
	return s, true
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

cmd_check :: proc(args: []string, json: bool) -> int {
	if len(args) < 1 {fmt.eprint(USAGE); return 2}
	s, ok := load(args[0], json)
	if !ok do return 2
	print_diags(s)
	if !json && s.sink.error_count == 0 do fmt.eprintln("ok")
	return s.sink.error_count > 0 ? 1 : 0
}

// ---------------------------------------------------------------- run

defect_json :: proc(b: ^strings.Builder, s: ^Session, d: t0.Defect) {
	src := &s.sink.sources[d.file]
	strings.write_string(b, `{"code":`)
	diag.json_string(b, d.code)
	strings.write_string(b, `,"message":`)
	diag.json_string(b, d.message)
	strings.write_string(b, `,"file":`)
	diag.json_string(b, src.path)
	strings.write_string(b, `,"span":`)
	diag.json_span(b, src, d.span)
	strings.write_string(b, "}")
}

defect_human :: proc(s: ^Session, d: t0.Defect) {
	src := &s.sink.sources[d.file]
	lc := diag.line_col(src, d.span.lo)
	fmt.eprintf("defect[%s]: %s\n  --> %s:%d:%d\n", d.code, d.message, src.path, lc.line, lc.col)
	fmt.eprintf("%5d | %s\n", lc.line, diag.line_text(src, lc.line))
	fmt.eprintf("  explain: zl explain %s\n", d.code)
}

make_machine :: proc(s: ^Session) -> ^t0.Machine {
	m := new(t0.Machine)
	arity := make(map[string]int)
	for name, ci in s.checker.ctors do arity[name] = ci.arity
	t0.machine_init(m, s.modules[:], arity, s.checker.file_prefix)
	for name, ci in s.checker.ctors do m.ctor_types[name] = ci.type_name
	m.cur_file = s.user
	return m
}

cmd_run :: proc(args: []string, json: bool, fuel: i64) -> int {
	if len(args) < 1 {fmt.eprint(USAGE); return 2}
	s, ok := load(args[0], json)
	if !ok do return 2
	if s.sink.error_count > 0 {
		print_diags(s)
		return 1
	}
	if _, has_main := s.checker.globals["main"]; !has_main {
		if json {
			fmt.println(`{"error":"no fn main()","code":"Z0910"}`)
		} else {
			fmt.eprintln("error[Z0910]: no `fn main()` to run")
		}
		return 1
	}
	if allow_set {
		// capability-scoped run (spec §13.6): refuse before executing anything
		g := s.checker.globals["main"]
		fnode := check.node(&s.checker.s, g.ty)
		denied := make([dynamic]string, context.temp_allocator)
		for l in check.row_labels(&s.checker.s, fnode.b) do if !slice.contains(allow_list[:], l) do append(&denied, l)
		if len(denied) > 0 {
			msg := fmt.tprintf("`main` needs %s, which `--allow %s` does not grant", strings.join(denied[:], ", ", context.temp_allocator), strings.join(allow_list[:], ",", context.temp_allocator))
			if json {
				b := strings.builder_make()
				strings.write_string(&b, `{"error":`)
				diag.json_string(&b, msg)
				strings.write_string(&b, `,"code":"Z0430","denied":[`)
				for d, i in denied {
					if i > 0 do strings.write_byte(&b, ',')
					diag.json_string(&b, d)
				}
				strings.write_string(&b, "]}")
				fmt.println(strings.to_string(b))
			} else {
				fmt.eprintf("error[Z0430]: %s\n  help: grant them (`--allow %s,%s`) or remove the code that needs them; `zl sig` shows where each effect comes from\n", msg, strings.join(allow_list[:], ",", context.temp_allocator), strings.join(denied[:], ",", context.temp_allocator))
			}
			return 4
		}
	}
	if !json && len(s.sink.diags) > 0 do print_diags(s) // holes / warnings
	stream_output = !json && engine == "vm"
	r := execute(s, nil, fuel)
	out := r.out
	ran := r.ok
	if json {
		b := strings.builder_make()
		strings.write_string(&b, `{"output":`)
		diag.json_string(&b, out)
		fmt.sbprintf(&b, `,"steps":%d,"engine":%q`, r.steps, engine)
		if d, has := r.defect.?; has {
			strings.write_string(&b, `,"defect":`)
			defect_json(&b, s, d)
		}
		if len(s.sink.diags) > 0 {
			strings.write_string(&b, `,"diagnostics":[`)
			for &dg, i in s.sink.diags {
				if i > 0 do strings.write_byte(&b, ',')
				diag.render_json_diag(&s.sink, &b, &dg)
			}
			strings.write_string(&b, "]")
		}
		strings.write_string(&b, "}\n")
		fmt.print(strings.to_string(b))
	} else {
		fmt.print(out)
		if d, has := r.defect.?; has do defect_human(s, d)
	}
	return ran ? 0 : 3
}

// ---------------------------------------------------------------- test

cmd_test :: proc(args: []string, json: bool) -> int {
	if len(args) < 1 {fmt.eprint(USAGE); return 2}
	s, ok := load(args[0], json)
	if !ok do return 2
	if s.sink.error_count > 0 {
		print_diags(s)
		return 1
	}
	b := strings.builder_make()
	failed := 0
	if json do strings.write_string(&b, `{"tests":[`)
	for t, i in s.checker.tests {
		r := execute(s, t.body, 50_000_000)
		passed := r.ok
		if !passed do failed += 1
		if json {
			if i > 0 do strings.write_byte(&b, ',')
			strings.write_string(&b, `{"name":`)
			diag.json_string(&b, t.name)
			fmt.sbprintf(&b, `,"passed":%v,"output":`, passed)
			diag.json_string(&b, r.out)
			if d, has := r.defect.?; has {
				strings.write_string(&b, `,"defect":`)
				defect_json(&b, s, d)
			}
			strings.write_byte(&b, '}')
		} else {
			fmt.printf("%s  %s\n", passed ? "PASS" : "FAIL", t.name)
			if d, has := r.defect.?; has do defect_human(s, d)
		}
	}
	if json {
		fmt.sbprintf(&b, `],"passed":%d,"failed":%d}}`, len(s.checker.tests) - failed, failed)
		fmt.println(strings.to_string(b))
	} else {
		fmt.printf("\n%d passed, %d failed\n", len(s.checker.tests) - failed, failed)
	}
	return failed > 0 ? 1 : 0
}

// ---------------------------------------------------------------- sig

Sig :: struct {
	kind, name, type_s, doc: string,
	effects:                 [dynamic]string,
}

collect_sigs :: proc(s: ^Session) -> [dynamic]Sig {
	c := &s.checker
	out: [dynamic]Sig
	m := s.user_module
	for item in m.items {
		switch it in item {
		case ^syntax.Fn_Decl:
			key := it.owner != "" ? fmt.aprintf("%s.%s", it.owner, it.name) : it.name
			g, ok := c.globals[key]
			if !ok || g.fn_decl != it do continue
			sg := Sig{kind = "fn", name = key, doc = it.doc}
			sg.type_s = check.type_string(&c.s, g.ty)
			fnode := check.node(&c.s, g.ty)
			if fnode.kind == .Fun {
				for l in check.row_labels(&c.s, fnode.b) do append(&sg.effects, strings.clone(l))
			}
			append(&out, sg)
		case ^syntax.Handler_Decl:
			h, ok := c.handlers[it.name]
			if !ok || h.scheme == 0 do continue
			hn := check.node(&c.s, h.scheme)
			sg := Sig{kind = "handler", name = it.name, doc = it.doc}
			n: check.Namer
			eff_name := it.effect.v.(syntax.Named_T).name
			eb := strings.builder_make()
			strings.write_string(&eb, eff_name)
			if len(hn.args) >= 4 {
				ea := check.node(&c.s, hn.args[0])
				if len(ea.args) > 0 {
					strings.write_byte(&eb, '<')
					for a, i in ea.args {
						if i > 0 do strings.write_string(&eb, ", ")
						strings.write_string(&eb, check.type_string(&c.s, a, &n))
					}
					strings.write_byte(&eb, '>')
				}
				needs := check.row_labels(&c.s, hn.args[3])
				for l in needs do append(&sg.effects, strings.clone(l))
				if len(needs) > 0 {
					fmt.sbprintf(&eb, " needs %s", check.type_string(&c.s, hn.args[3], &n))
				}
			}
			sg.type_s = strings.to_string(eb)
			append(&out, sg)
		case ^syntax.Type_Decl:
			sg := Sig{kind = "type", name = it.name, doc = it.doc}
			tb := strings.builder_make()
			if it.is_record {
				strings.write_string(&tb, "{ ")
				for f, i in it.fields {
					if i > 0 do strings.write_string(&tb, ", ")
					fmt.sbprintf(&tb, "%s: %s", f.name, type_expr_string(f.ty))
				}
				strings.write_string(&tb, " }")
			} else {
				for cd, i in it.ctors {
					if i > 0 do strings.write_string(&tb, " | ")
					strings.write_string(&tb, cd.name)
					if len(cd.fields) > 0 {
						strings.write_byte(&tb, '(')
						for f, j in cd.fields {
							if j > 0 do strings.write_string(&tb, ", ")
							if cd.names[j] != "" do fmt.sbprintf(&tb, "%s: ", cd.names[j])
							strings.write_string(&tb, type_expr_string(f))
						}
						strings.write_byte(&tb, ')')
					}
				}
			}
			sg.type_s = strings.to_string(tb)
			if len(it.params) > 0 do sg.name = fmt.aprintf("%s<%s>", it.name, strings.join(it.params[:], ", "))
			append(&out, sg)
		case ^syntax.Effect_Decl:
			sg := Sig{kind = "effect", name = it.name, doc = it.doc}
			tb := strings.builder_make()
			for op, i in it.ops {
				if i > 0 do strings.write_string(&tb, "; ")
				strings.write_string(&tb, op.name)
				strings.write_byte(&tb, '(')
				for p, j in op.params {
					if j > 0 do strings.write_string(&tb, ", ")
					fmt.sbprintf(&tb, "%s: %s", p.name, p.ann != nil ? type_expr_string(p.ann) : "?")
				}
				fmt.sbprintf(&tb, ") -> %s", op.ret != nil ? type_expr_string(op.ret) : "Unit")
			}
			sg.type_s = strings.to_string(tb)
			if len(it.params) > 0 do sg.name = fmt.aprintf("%s<%s>", it.name, strings.join(it.params[:], ", "))
			append(&out, sg)
		case ^syntax.Let_S:
			if _, isimp := check.import_path(it); isimp {
				p, _ := check.import_path(it)
				append(&out, Sig{kind = "import", name = it.name, type_s = p})
				continue
			}
			g, ok := c.globals[it.name]
			if !ok do continue
			append(&out, Sig{kind = "value", name = it.name, type_s = check.type_string(&c.s, g.ty)})
		case ^syntax.Test_Decl, ^syntax.Export_Decl:
		}
	}
	return out
}

type_expr_string :: proc(te: ^syntax.Type_Expr) -> string {
	b := strings.builder_make()
	write_type_expr(&b, te)
	return strings.to_string(b)
}

write_type_expr :: proc(b: ^strings.Builder, te: ^syntax.Type_Expr) {
	switch t in te.v {
	case syntax.Named_T:
		strings.write_string(b, t.name)
		if len(t.args) > 0 {
			strings.write_byte(b, '<')
			for a, i in t.args {
				if i > 0 do strings.write_string(b, ", ")
				write_type_expr(b, a)
			}
			strings.write_byte(b, '>')
		}
	case syntax.Var_T:
		strings.write_string(b, t.name)
	case syntax.Unit_T:
		strings.write_string(b, "()")
	case syntax.Record_T:
		strings.write_string(b, "{ ")
		for f, i in t.fields {
			if i > 0 do strings.write_string(b, ", ")
			fmt.sbprintf(b, "%s: ", f.name)
			write_type_expr(b, f.ty)
		}
		strings.write_string(b, " }")
	case syntax.Fun_T:
		strings.write_byte(b, '(')
		for p, i in t.params {
			if i > 0 do strings.write_string(b, ", ")
			write_type_expr(b, p)
		}
		strings.write_string(b, ") -> ")
		write_type_expr(b, t.ret)
		if t.eff != nil {
			strings.write_string(b, " ! {")
			for l, i in t.eff.labels {
				if i > 0 do strings.write_string(b, ", ")
				write_type_expr(b, l)
			}
			strings.write_byte(b, '}')
		}
	}
}

cmd_sig :: proc(args: []string, json: bool) -> int {
	if len(args) < 1 {fmt.eprint(USAGE); return 2}
	s, ok := load(args[0], json)
	if !ok do return 2
	sigs := collect_sigs(s)
	if json {
		b := strings.builder_make()
		strings.write_string(&b, `{"declarations":[`)
		for sg, i in sigs {
			if i > 0 do strings.write_byte(&b, ',')
			strings.write_string(&b, `{"kind":`)
			diag.json_string(&b, sg.kind)
			strings.write_string(&b, `,"name":`)
			diag.json_string(&b, sg.name)
			strings.write_string(&b, `,"type":`)
			diag.json_string(&b, sg.type_s)
			strings.write_string(&b, `,"effects":[`)
			for e, j in sg.effects {
				if j > 0 do strings.write_byte(&b, ',')
				diag.json_string(&b, e)
			}
			strings.write_string(&b, "]")
			if sg.doc != "" {
				strings.write_string(&b, `,"doc":`)
				diag.json_string(&b, sg.doc)
			}
			strings.write_byte(&b, '}')
		}
		fmt.sbprintf(&b, `],"errors":%d}}`, s.sink.error_count)
		fmt.println(strings.to_string(b))
	} else {
		for sg in sigs {
			if sg.doc != "" do fmt.printf("--- %s\n", sg.doc)
			switch sg.kind {
			case "fn":      fmt.printf("fn %s : %s\n", sg.name, sg.type_s)
			case "handler": fmt.printf("handler %s : %s\n", sg.name, sg.type_s)
			case "type":    fmt.printf("type %s = %s\n", sg.name, sg.type_s)
			case "effect":  fmt.printf("effect %s {{ %s }}\n", sg.name, sg.type_s)
			case "value":   fmt.printf("%s : %s\n", sg.name, sg.type_s)
			case "import":  fmt.printf("%s = import(%q)\n", sg.name, sg.type_s)
			}
		}
		if s.sink.error_count > 0 {
			fmt.eprintf("(%d error(s); run `zl check` for details — signatures may be incomplete)\n", s.sink.error_count)
		}
	}
	return s.sink.error_count > 0 ? 1 : 0
}

// ---------------------------------------------------------------- fmt

// `zl fmt file.zl…` rewrites files in the canonical layout; `--check` only reports.
cmd_fmt :: proc(args: []string, check_only, to_stdout: bool) -> int {
	if len(args) == 0 {
		fmt.eprintln("usage: zl fmt <file.zl>… [--check] [--stdout]")
		return 2
	}
	unformatted := 0
	for path in args {
		data, err := os.read_entire_file(path, context.allocator)
		if err != nil {
			fmt.eprintf("error: cannot read `%s`\n", path)
			return 2
		}
		out, ok := format.format_source(string(data))
		if !ok {
			fmt.eprintf("%s: has lexical errors; run `zl check` first\n", path)
			unformatted += 1
			continue
		}
		if to_stdout {
			fmt.print(out)
			continue
		}
		if out == string(data) do continue
		unformatted += 1
		if check_only {
			fmt.printf("%s: not in canonical form (run `zl fmt %s`)\n", path, path)
		} else {
			_ = os.write_entire_file(path, transmute([]u8)out)
			fmt.printf("formatted %s\n", path)
		}
	}
	return check_only && unformatted > 0 ? 1 : 0
}

// ---------------------------------------------------------------- capability diff

// `zl diff old.zl new.zl` or `zl diff file.zl --git REV`: what a change does to every
// declaration's signature and, above all, to its *authority*: effects added or removed.
cmd_diff :: proc(args: []string, json: bool) -> int {
	old_path, new_path: string
	cleanup := ""
	defer if cleanup != "" do os.remove(cleanup)
	if git_rev != "" {
		if len(args) < 1 {fmt.eprintln("usage: zl diff <file.zl> --git <rev>"); return 2}
		new_path = args[0]
		desc := os.Process_Desc{command = {"git", "show", fmt.tprintf("%s:./%s", git_rev, new_path)}}
		state, out, errb, perr := os.process_exec(desc, context.allocator)
		if perr != nil || state.exit_code != 0 {
			fmt.eprintf("error: `git show %s:%s` failed: %s\n", git_rev, new_path, string(errb))
			return 2
		}
		tmp := fmt.tprintf("%s.at-%s.zl", new_path, git_rev)
		_ = os.write_entire_file(tmp, out)
		old_path = tmp
		cleanup = tmp
	} else {
		if len(args) < 2 {fmt.eprintln("usage: zl diff <old.zl> <new.zl>   or   zl diff <file.zl> --git <rev>"); return 2}
		old_path, new_path = args[0], args[1]
	}
	so, ok1 := load(old_path, json)
	sn, ok2 := load(new_path, json)
	if !ok1 || !ok2 do return 2
	olds := collect_sigs(so)
	news := collect_sigs(sn)
	find :: proc(list: []Sig, kind, name: string) -> (Sig, bool) {
		for x in list do if x.kind == kind && x.name == name do return x, true
		return {}, false
	}
	Change :: struct {
		kind, name, what, before, after: string,
		gained, lost: [dynamic]string,
	}
	changes: [dynamic]Change
	for n in news {
		o, existed := find(olds[:], n.kind, n.name)
		if !existed {
			ch := Change{kind = n.kind, name = n.name, what = "added", after = n.type_s}
			for e in n.effects do append(&ch.gained, e)
			append(&changes, ch)
			continue
		}
		if o.type_s == n.type_s do continue
		ch := Change{kind = n.kind, name = n.name, what = "changed", before = o.type_s, after = n.type_s}
		for e in n.effects do if !slice.contains(o.effects[:], e) do append(&ch.gained, e)
		for e in o.effects do if !slice.contains(n.effects[:], e) do append(&ch.lost, e)
		append(&changes, ch)
	}
	for o in olds {
		if _, still := find(news[:], o.kind, o.name); !still {
			append(&changes, Change{kind = o.kind, name = o.name, what = "removed", before = o.type_s})
		}
	}
	gained_total := 0
	for ch in changes do gained_total += len(ch.gained)
	if sn.sink.error_count > 0 && !json {
		fmt.printf("! the new version has %d error(s); run `zl check %s`\n", sn.sink.error_count, new_path)
	}
	if json {
		b := strings.builder_make()
		strings.write_string(&b, `{"changes":[`)
		for ch, i in changes {
			if i > 0 do strings.write_byte(&b, ',')
			fmt.sbprintf(&b, `{{"kind":%q,"name":%q,"change":%q,"before":`, ch.kind, ch.name, ch.what)
			diag.json_string(&b, ch.before)
			strings.write_string(&b, `,"after":`)
			diag.json_string(&b, ch.after)
			strings.write_string(&b, `,"effects_gained":[`)
			for e, j in ch.gained {
				if j > 0 do strings.write_byte(&b, ',')
				diag.json_string(&b, e)
			}
			strings.write_string(&b, `],"effects_lost":[`)
			for e, j in ch.lost {
				if j > 0 do strings.write_byte(&b, ',')
				diag.json_string(&b, e)
			}
			strings.write_string(&b, "]}")
		}
		fmt.sbprintf(&b, `],"authority_gained":%d,"new_errors":%d}}`, gained_total, sn.sink.error_count)
		fmt.println(strings.to_string(b))
		return 0
	}
	if len(changes) == 0 {
		fmt.println("no interface changes")
		return 0
	}
	for ch in changes {
		switch ch.what {
		case "added":   fmt.printf("+ %s %s : %s\n", ch.kind, ch.name, ch.after)
		case "removed": fmt.printf("- %s %s : %s\n", ch.kind, ch.name, ch.before)
		case:           fmt.printf("~ %s %s\n    before: %s\n    after:  %s\n", ch.kind, ch.name, ch.before, ch.after)
		}
		if len(ch.gained) > 0 do fmt.printf("    AUTHORITY GAINED: %s\n", strings.join(ch.gained[:], ", ", context.temp_allocator))
		if len(ch.lost) > 0 do fmt.printf("    authority dropped: %s\n", strings.join(ch.lost[:], ", ", context.temp_allocator))
	}
	if gained_total > 0 do fmt.printf("\n%d effect(s) gained: review what new authority this change grants\n", gained_total)
	return 0
}

// ---------------------------------------------------------------- type at position

Found :: struct {
	e:    ^syntax.Expr,
	size: u32,
}

find_expr :: proc(e: ^syntax.Expr, off: u32, best: ^Found) {
	if e == nil do return
	if off < e.span.lo || off > e.span.hi do return
	size := e.span.hi - e.span.lo
	if e.ty != 0 && (best.e == nil || size <= best.size) {
		best.e = e
		best.size = size
	}
	switch v in e.v {
	case syntax.Ident_E, syntax.Int_E, syntax.Float_E, syntax.Str_E, syntax.Bool_E, syntax.Unit_E, syntax.Hole_E:
	case syntax.Interp_E:
		for p in v.parts do find_expr(p, off, best)
	case syntax.List_E:
		for x in v.elems do find_expr(x, off, best)
	case syntax.Record_E:
		find_expr(v.spread, off, best)
		for f in v.fields do find_expr(f.value, off, best)
	case syntax.Field_E:
		find_expr(v.object, off, best)
	case syntax.Index_E:
		find_expr(v.object, off, best)
		find_expr(v.index, off, best)
	case syntax.Call_E:
		find_expr(v.callee, off, best)
		for a in v.args do find_expr(a, off, best)
	case syntax.Lambda_E:
		find_expr(v.body, off, best)
	case syntax.Binary_E:
		find_expr(v.lhs, off, best)
		find_expr(v.rhs, off, best)
	case syntax.Unary_E:
		find_expr(v.operand, off, best)
	case syntax.If_E:
		find_expr(v.cond, off, best)
		find_expr(v.then_b, off, best)
		find_expr(v.else_b, off, best)
	case syntax.Match_E:
		find_expr(v.scrutinee, off, best)
		for a in v.arms do find_expr(a.body, off, best)
	case syntax.Block_E:
		for st in v.stmts {
			switch x in st {
			case ^syntax.Expr:    find_expr(x, off, best)
			case ^syntax.Let_S:   find_expr(x.value, off, best)
			case ^syntax.Fn_Decl: find_expr(x.body, off, best)
			}
		}
	case syntax.Handle_E:
		find_expr(v.body, off, best)
		for item in v.items {
			if cl, ok := item.(^syntax.Clause); ok do find_expr(cl.body, off, best)
		}
	}
}

cmd_type :: proc(args: []string, json: bool) -> int {
	if len(args) < 1 {fmt.eprint(USAGE); return 2}
	parts := strings.split(args[0], ":")
	if len(parts) < 3 {
		fmt.eprintln("usage: zl type <file.zl>:<line>:<col>")
		return 2
	}
	path := strings.join(parts[:len(parts) - 2], ":")
	line, _ := strconv.parse_int(parts[len(parts) - 2])
	col, _ := strconv.parse_int(parts[len(parts) - 1])
	s, ok := load(path, json)
	if !ok do return 2
	src := &s.sink.sources[s.user]
	if line < 1 || line > len(src.line_starts) {
		fmt.eprintln("line out of range")
		return 2
	}
	off := src.line_starts[line - 1] + u32(max(col - 1, 0))
	best: Found
	for item in s.user_module.items {
		switch it in item {
		case ^syntax.Fn_Decl:     find_expr(it.body, off, &best)
		case ^syntax.Let_S:       find_expr(it.value, off, &best)
		case ^syntax.Test_Decl:   find_expr(it.body, off, &best)
		case ^syntax.Handler_Decl: for cl in it.clauses do find_expr(cl.body, off, &best)
		case ^syntax.Type_Decl, ^syntax.Effect_Decl, ^syntax.Export_Decl:
		}
	}
	if best.e == nil {
		if json do fmt.println(`{"type":null}`)
		else do fmt.eprintln("no expression at that position")
		return 1
	}
	ts := check.type_string(&s.checker.s, best.e.ty)
	text := src.text[best.e.span.lo:best.e.span.hi]
	if len(text) > 60 do text = fmt.tprintf("%s…", text[:60])
	if json {
		b := strings.builder_make()
		strings.write_string(&b, `{"type":`)
		diag.json_string(&b, ts)
		strings.write_string(&b, `,"expr":`)
		diag.json_string(&b, text)
		strings.write_string(&b, `,"span":`)
		diag.json_span(&b, src, best.e.span)
		strings.write_string(&b, "}")
		fmt.println(strings.to_string(b))
	} else {
		fmt.printf("%s : %s\n", text, ts)
	}
	return 0
}

// ---------------------------------------------------------------- explain

cmd_explain :: proc(args: []string) -> int {
	if len(args) < 1 {
		fmt.eprintln("usage: zl explain <CODE>   (e.g. zl explain Z0301; `zl codes` lists them all)")
		return 2
	}
	code := strings.to_upper(args[0])
	if !strings.has_prefix(code, "Z") do code = fmt.tprintf("Z%s", code)
	info, ok := diag.lookup_code(code)
	if !ok {
		fmt.eprintf("unknown code `%s`; `zl codes` lists them all\n", args[0])
		return 1
	}
	fmt.printf("%s: %s\n\n%s\n", info.code, info.title, info.explain)
	return 0
}

cmd_codes :: proc(json: bool) -> int {
	if json {
		b := strings.builder_make()
		strings.write_string(&b, `{"codes":[`)
		for c, i in diag.CODES {
			if i > 0 do strings.write_byte(&b, ',')
			strings.write_string(&b, `{"code":`)
			diag.json_string(&b, c.code)
			strings.write_string(&b, `,"title":`)
			diag.json_string(&b, c.title)
			strings.write_string(&b, `,"explain":`)
			diag.json_string(&b, c.explain)
			strings.write_byte(&b, '}')
		}
		strings.write_string(&b, "]}")
		fmt.println(strings.to_string(b))
		return 0
	}
	for c in diag.CODES do fmt.printf("%s  %s\n", c.code, c.title)
	return 0
}
