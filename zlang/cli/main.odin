// zl — the Zlang command-line tool. Every command that produces information has a `--json`
// form, so agents never parse prose.
package main

import "../check"
import "../diag"
import "../driver"
import "../format"
import "../native"
import "../syntax"
import "../t0"
import "../zvm"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"

IDIOMS :: #load("../../docs/idioms.md", string)
VERSION :: "0.2.0-bootstrap"

USAGE :: `zl — the Zlang toolchain (compiler, bytecode VM with hot reload, T0 reference evaluator)

usage:
  zl run   <file.zl> [--json] [--fuel N] [--engine vm|t0] [--virtual-time] [--allow Console,Async,Fs,Env] [--trace out.jsonl] [--replay trace.jsonl] [--max-memory 64M] [-- args…]
                                           type-check, then run fn main() (bytecode VM by default)
  zl dev   <file.zl> [--upgrade]           run with live reload: save the file to swap code in, state kept
                                           (--upgrade also moves suspended fibers into the new code)
  zl check <file.zl> [--json]              diagnostics only (holes are reported, not errors)
  zl sig   <file.zl> [--json]              inferred signatures of every declaration
  zl test  <file.zl> [--json]              run test("...") do ... end blocks
  zl type  <file.zl>:<line>:<col> [--json] type of the innermost expression at a position
  zl diff  <old.zl> <new.zl> | <file.zl> --git REV
                                           signature and authority (effects) changes, for review
  zl fmt   <file.zl>… [--check|--stdout]   rewrite in the canonical layout (no options, idempotent)
  zl fix   <file.zl> [--json]              apply every machine-safe fix (foreign idioms, lints), then format
  zl build <file.zl> [-o out.zbc]          compile to a verified bytecode image; "zl run out.zbc" runs it
  zl dis   <file.zl>                       show the bytecode of the file's functions
  zl lsp                                   Language Server Protocol over stdio (editors)
  zl mcp                                   Model Context Protocol server on stdio (tools for agents)
  zl explain <CODE>                        explanation and idiomatic fix for a diagnostic code
  zl codes [--json]                        list every diagnostic code
  zl idioms                                the canonical style guide (one way to do each thing)
  zl repl  [--json] [--allow …]            an interactive session: declarations accumulate, expressions run
  zl add   <url> [--name n] [--key ed25519-…] [--accept-new]
                                           add a url dependency: download, pin its hash (and publisher key)
  zl fetch                                 download every pinned url dependency into the cache, verified
  zl key new <file>                        make a publisher key pair: the private key to <file>, the public printed
  zl sign  <archive> --key <file>          sign a package archive for its publisher key (writes <archive>.sig)
  zl version
`

// Execution engine: "vm" (the bytecode VM, default) or "t0" (the reference evaluator).
engine := "vm"
// Time (spec §6.6, §20.1): `zl run` waits for the wall clock, because a script's sleeps and
// timeouts meet real programs, pipes and people. Tests and replays use a virtual clock that
// jumps to the next deadline, so they are fast and reproducible. `--real-time` and
// `--virtual-time` choose explicitly.
time_mode := ""

// Whether this execution waits in real time (`body` is a test's, when set).
uses_real_time :: proc(body: ^syntax.Expr) -> bool {
	if time_mode != "" do return time_mode == "real"
	return body == nil && replay_path == ""
}

// Hot reload (spec §11). `--reload-with v2.zl --reload-at T` swaps in v2 when the virtual
// clock reaches T (deterministic; for tests). `zl dev` watches the file instead.
stream_output := false // human `zl run`/`zl dev`: print as the program runs
allow_list: [dynamic]string // `--allow Console,Async`: the only root effects the program may use
allow_set := false
extra_grants: [dynamic]string // `--allow +Process`: named grants added to the defaults
git_rev := ""
out_path := ""
trace_path := ""             // `--trace file.jsonl` (or `-` for stderr): every host-boundary effect
replay_path := ""            // `--replay file.jsonl`: inputs come from a recorded trace
max_memory := 0              // `--max-memory 64M`: live bytes allowed after a collection
profile_path := ""           // `--profile out.folded`: sampled stacks (spec §20.5)
build_exe := false           // `zl build --exe`: a self-contained executable (exe.odin)
sig_prelude := false         // `zl sig --prelude`: the prelude's signatures instead of the file's
native_paths: [dynamic]string  // `--allow +Native:./lib.so`: native libraries to load
native_exts: [dynamic]driver.Native_Ext
profile_alloc := 0           // `--profile-alloc 512K`: a stack every N bytes allocated
reload_with := ""
reload_at: i64 = -1
reload_done := false
reload_upgrade := false // `--upgrade`: move suspended fibers into the new code (spec §11.5)
dev_session: ^Session
dev_path := ""
dev_mtime: i64
dev_checked: time.Tick

@(private)
apply_reload :: proc(vm: ^zvm.VM, path: string, prev: ^zvm.Program) -> bool {
	s2, ok := load(path, false)
	if !ok do return false
	defer driver.free_session(s2) // a save's session goes once its program is detached (register 165)
	if s2.sink.error_count > 0 {
		fmt.eprintf("[zl] reload of %s failed; the running version continues:\n", path)
		print_diags(s2)
		return false
	}
	np, _, msg := driver.compile_detached(s2, prev)
	if np == nil {
		fmt.eprintf("[zl] reload of %s failed: %s\n", path, msg)
		return false
	}
	r := zvm.reload(vm, np)
	if r.refused {
		fmt.eprintf("[zl] error[Z0960]: reload of %s refused (live state, spec §11.4); the running version continues:\n", path)
		for b in r.blockers do fmt.eprintf("  - %s\n", b)
		return false
	}
	mode := r.immediate ? "running code picks it up now" : "snapshot: running code finishes on the previous version; new entries use this one"
	fmt.eprintf("[zl] reloaded %s: %d updated, %d signature change(s), %d added (generation %d; %s)\n", path, r.updated, r.signature, r.added, np.gen, mode)
	for m in r.migrated do fmt.eprintf("[zl]   %s\n", m)
	if r.upgrade != "" do fmt.eprintf("[zl]   %s\n", r.upgrade)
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
	status: int, // `main`'s `Int` result, the exit status (spec §20.1)
}

// Runs `main` (or, when `body` is set, a test body) on the selected engine.
execute :: proc(s: ^Session, body: ^syntax.Expr, fuel: i64) -> Run_Result {
	if engine == "t0" {
		m := make_machine(s)
		m.fuel = fuel
		if profile_path != "" do m.profiler = t0.profiler_new(time.Millisecond, profile_alloc)
		// (a context assignment lasts for its block, so not inside an `if`)
		counting := m.profiler != nil && profile_alloc > 0
		context.allocator = counting ? t0.profiler_allocator(m.profiler, context.allocator) : context.allocator
		defer if m.profiler != nil && body == nil {
			if !t0.profile_write(m.profiler, profile_path) do fmt.eprintf("error: cannot write the profile to `%s`\n", profile_path)
		}
		m.sched.real_time = uses_real_time(body)
		ok: bool
		v: t0.Value
		if body == nil do v, ok = t0.call_main(m, "main")
		else do v, ok = t0.eval_root(m, body)
		status := 0
		if n, isi := v.(i64); isi && body == nil do status = int(n)
		return Run_Result{out = strings.to_string(m.out), steps = m.steps, defect = m.defect, ok = ok, status = status}
	}
	if s.program == nil && body == nil {
		// a program run: detached from its session, which shrinks to its sources and
		// diagnostics, so a long run doesn't hold the parsed and typed program (register 165)
		if p, _, _ := driver.compile_detached(s, nil); p != nil {
			s.program = p
			driver.shrink_session(s)
		}
	}
	if s.program == nil do s.program = zvm.compile_program(&s.checker, s.modules[:], s.checker.file_prefix)
	vm := new(zvm.VM)
	zvm.vm_init(vm, s.program)
	for e in native_exts do zvm.register_host_effect(vm, e.effect, e.op, nil)
	vm.fuel = fuel
	vm.max_memory = max_memory
	if profile_path != "" do vm.profiler = zvm.profiler_new(time.Millisecond, profile_alloc)
	defer if vm.profiler != nil && body == nil {
		if !zvm.profile_write(vm.profiler, profile_path) do fmt.eprintf("error: cannot write the profile to `%s`\n", profile_path)
	}
	vm.sched.real_time = uses_real_time(body)
	vm.stream_out = stream_output
	if trace_path != "" {
		if trace_path == "-" {
			vm.trace = os.stderr
		} else {
			fh, terr := os.open(trace_path, {.Write, .Create, .Trunc}, os.Permissions_Read_All + {.Write_User})
			if terr == nil do vm.trace = fh
		}
	}
	if replay_path != "" {
		if msg := zvm.load_replay(vm, replay_path); msg != "" {
			fmt.eprintf("error[Z0919]: %s\n", msg)
			return Run_Result{ok = false}
		}
	}
	vm.upgrade = reload_upgrade
	if reload_with != "" do vm.reload_hook = reload_hook_timed
	if dev_path != "" {
		vm.reload_hook = reload_hook_watch
		vm.sched.real_time = true
		dev_mtime = file_mtime(dev_path)
		dev_checked = time.tick_now()
	}
	ok: bool
	status := 0
	if body == nil {
		v: zvm.Val
		v, ok = zvm.run_fn(vm, "main")
		if ok && v.tag == .Int do status = int(v.i)
	} else {
		pr := zvm.compile_entry(s.program, &s.checker, body, s.user, "test")
		_, ok = zvm.run_main_fiber(vm, pr, vm.root_caps)
	}
	r := Run_Result{out = strings.to_string(vm.out), steps = vm.steps, ok = ok, status = status}
	if d, has := vm.defect.?; has {
		td := t0.Defect{code = d.code, message = d.message, span = d.span, file = d.file}
		for tf in d.trace do append(&td.trace, t0.Trace_Frame{name = tf.name, span = tf.span, file = tf.file, spawn = tf.spawn})
		r.defect = td
	}
	return r
}

Session :: driver.Session

// Every exit of the CLI: a profile being taken (ZL_PROF) is written first, since the process
// ends with the exit system call directly.
zl_exit :: proc(code: int) -> ! {
	selfprof_stop()
	os.exit(code)
}

main :: proc() {
	selfprof_start() // `ZL_PROF=out.txt`: a flat profile of zl itself (selfprof_linux.odin)
	// Memory: what the compiler allocates for a program belongs to its session, one arena
	// freed whole (driver.free_session, register 165); the VM's values belong to its collector,
	// and the rest uses the heap. (An arena for the whole process was set here, inside an `if`,
	// so it lasted only until that block's end and was never in effect.)
	driver.install_eval_hooks() // `Eval.compile` needs the compiler (spec §20.4)
	// an executable built with `zl build --exe` carries its program
	if image, ok := embedded_image(); ok do zl_exit(run_embedded(image))
	args := os.args[1:]
	if len(args) == 0 {
		fmt.print(USAGE)
		zl_exit(2)
	}
	// `#!/usr/bin/env zl` at the top of a `.zbc` image: `zl app.zbc args…` runs it
	if strings.has_suffix(args[0], ".zbc") {
		zvm.program_args = args[1:]
		zl_exit(run_zbc(args[0], false, -1))
	}
	// zl's own flags end at `--`: what follows belongs to the program (its own `--json`, …)
	own := args
	if dd, found := slice.linear_search(args, "--"); found {
		own = args[:dd]
	}
	json := slice.contains(own, "--json")
	fuel: i64 = -1
	engine = "vm"
	positional: [dynamic]string
	for i := 1; i < len(args); i += 1 {
		a := args[i]
		if a == "--" {
			// everything after `--` belongs to the program (Env.args)
			zvm.program_args = args[i + 1:]
			t0.program_args = args[i + 1:]
			break
		}
		if a == "--json" || a == "--check" || a == "--stdout" do continue
		if a == "--exe" {
			build_exe = true
			continue
		}
		if a == "--prelude" {
			sig_prelude = true
			// the standard library's every signature, not only what this program reaches
			// (register 161 infers only that)
			check.infer_everything = true
			continue
		}
		if (a == "-o" || a == "--out") && i + 1 < len(args) {
			out_path = args[i + 1]
			i += 1
			continue
		}
		if a == "--allow" && i + 1 < len(args) {
			// `--allow Console,Fs`: exactly these. `--allow +Process`: the defaults plus these. A
			// `+` anywhere makes the whole list additive (`+Net,Fs` adds both): a list of exactly
			// these grants never has one.
			additive := false
			for x in strings.split(args[i + 1], ",") do if strings.has_prefix(strings.trim_space(x), "+") do additive = true
			if !additive do allow_set = true
			for x in strings.split(args[i + 1], ",") {
				x := strings.trim_space(x)
				if x == "" do continue
				name := strings.trim_prefix(x, "+")
				if strings.has_prefix(name, "Native:") {
					// `Native:./libmathx.so`: load this native library (spec §20.4)
					append(&native_paths, name[len("Native:"):])
					name = "Native"
				}
				if additive do append(&extra_grants, name)
				else do append(&allow_list, name)
			}
			i += 1
			continue
		}
		if a == "--trace" && i + 1 < len(args) {
			trace_path = args[i + 1]
			i += 1
			continue
		}
		if a == "--replay" && i + 1 < len(args) {
			replay_path = args[i + 1]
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
		if a == "--upgrade" {
			reload_upgrade = true
			continue
		}
		if a == "--reload-at" && i + 1 < len(args) {
			v, ok := strconv.parse_i64(args[i + 1])
			if ok do reload_at = v
			i += 1
			continue
		}
		if a == "--real-time" || a == "--virtual-time" {
			time_mode = a == "--real-time" ? "real" : "virtual"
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
		if a == "--max-memory" && i + 1 < len(args) {
			max_memory = parse_size(args[i + 1])
			i += 1
			continue
		}
		if a == "--profile" && i + 1 < len(args) {
			profile_path = args[i + 1]
			i += 1
			continue
		}
		if a == "--profile-alloc" && i + 1 < len(args) {
			profile_alloc = parse_size(args[i + 1])
			i += 1
			continue
		}
		append(&positional, a)
	}
	switch args[0] {
	case "run":
		zl_exit(cmd_run(positional[:], json, fuel))
	case "dev":
		// run with live reload: edit the file while it runs; state is preserved
		if len(positional) > 0 do dev_path = positional[0]
		zl_exit(cmd_run(positional[:], json, fuel))
	case "check":
		zl_exit(cmd_check(positional[:], json))
	case "sig":
		zl_exit(cmd_sig(positional[:], json))
	case "test":
		zl_exit(cmd_test(positional[:], json))
	case "type":
		zl_exit(cmd_type(positional[:], json))
	case "explain":
		zl_exit(cmd_explain(positional[:]))
	case "codes":
		zl_exit(cmd_codes(json))
	case "diff":
		zl_exit(cmd_diff(positional[:], json))
	case "mcp":
		zl_exit(cmd_mcp())
	case "repl":
		zl_exit(cmd_repl(json))
	case "add":
		zl_exit(cmd_add(positional[:]))
	case "fetch":
		zl_exit(cmd_fetch())
	case "key":
		zl_exit(cmd_key(positional[:]))
	case "sign":
		zl_exit(cmd_sign(positional[:]))
	case "lsp":
		zl_exit(cmd_lsp())
	case "fix":
		zl_exit(cmd_fix(positional[:], json))
	case "build":
		zl_exit(cmd_build(positional[:], out_path))
	case "dis":
		zl_exit(cmd_dis(positional[:]))
	case "fmt":
		zl_exit(cmd_fmt(positional[:], slice.contains(args, "--check"), slice.contains(args, "--stdout")))
	case "idioms":
		fmt.print(IDIOMS)
	case "internal":
		// `zl internal prelude-graph`: regenerates zlang/check/prelude_graph_gen.odin (register 160)
		if len(positional) >= 1 && positional[0] == "prelude-graph" {
			check.infer_everything = true
			s := driver.load_text("<graph>", "fn main()\n    ()\nend\n", false, nil)
			if s.sink.error_count > 0 {print_diags(s); zl_exit(1)}
			fmt.print(check.prelude_graph_source(&s.checker))
			zl_exit(0)
		}
		if len(positional) >= 1 && positional[0] == "prelude-graph-current" {
			ok := check.PRELUDE_GRAPH_HASH == check.prelude_text_hash(driver.PRELUDE)
			fmt.println(ok ? "current" : "stale: run tools/gen_prelude_graph.sh")
			zl_exit(ok ? 0 : 1)
		}
		if len(positional) >= 1 && positional[0] == "prelude-bodies" {
			// every deferred prelude body (register 163) parses to what an eager parse gives
			zl_exit(check_prelude_bodies())
		}
		fmt.eprintln("usage: zl internal prelude-graph | prelude-graph-current | prelude-bodies")
		zl_exit(2)
	case "version", "--version":
		fmt.println("zl", VERSION)
	case "help", "--help", "-h":
		fmt.print(USAGE)
	case:
		fmt.eprintf("unknown command `%s`\n\n%s", args[0], USAGE)
		zl_exit(2)
	}
}

// Loads the prelude and `path`, parses and type-checks them.
// Loads a program, with the native extensions `--allow +Native:path` named (their effects).
load :: proc(path: string, json: bool) -> (^Session, bool) {
	if len(native_exts) == 0 do return driver.load(path, json)
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		fmt.eprintf("error: cannot read `%s`\n", path)
		return new(Session), false
	}
	return driver.load_text_with_natives(path, string(data), json, native_exts[:]), true
}

print_diags :: driver.print_diags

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
	strings.write_string(b, `,"trace":[`)
	for tf, i in d.trace {
		if tf.file >= len(s.sink.sources) do continue
		if i > 0 do strings.write_byte(b, ',')
		tsrc := &s.sink.sources[tf.file]
		strings.write_string(b, `{"function":`)
		diag.json_string(b, tf.name)
		fmt.sbprintf(b, `,"spawn":%v,"file":`, tf.spawn)
		diag.json_string(b, tsrc.path)
		strings.write_string(b, `,"span":`)
		diag.json_span(b, tsrc, tf.span)
		strings.write_byte(b, '}')
	}
	strings.write_string(b, "]}")
}

defect_human :: proc(s: ^Session, d: t0.Defect) {
	if d.code == "exit" do return // `Process.exit`: not a failure
	src := &s.sink.sources[d.file]
	lc := diag.line_col(src, d.span.lo)
	if d.code == "error" {
		// raised out of `main` and handled by nothing (spec §20.1)
		fmt.eprintf("error: %s\n  --> raised at %s:%d:%d\n", d.message, src.path, lc.line, lc.col)
		fmt.eprintf("%5d | %s\n", lc.line, diag.line_text(src, lc.line))
		print_trace(s, d)
		return
	}
	fmt.eprintf("defect[%s]: %s\n  --> %s:%d:%d\n", d.code, d.message, src.path, lc.line, lc.col)
	fmt.eprintf("%5d | %s\n", lc.line, diag.line_text(src, lc.line))
	print_trace(s, d)
	fmt.eprintf("  explain: zl explain %s\n", d.code)
}

// The stack a defect or uncaught error arose in (spec §20.5), innermost first.
print_trace :: proc(s: ^Session, d: t0.Defect) {
	if len(d.trace) == 0 do return
	fmt.eprintln("  stack:")
	for tf in d.trace {
		if tf.file >= len(s.sink.sources) do continue
		src := &s.sink.sources[tf.file]
		lc := diag.line_col(src, tf.span.lo)
		if tf.spawn do fmt.eprintf("    in %s at %s:%d:%d\n", tf.name, src.path, lc.line, lc.col)
		else do fmt.eprintf("    %s at %s:%d:%d\n", tf.name, src.path, lc.line, lc.col)
	}
}

make_machine :: proc(s: ^Session) -> ^t0.Machine {
	m := new(t0.Machine)
	t0.prelude_shadowed_types = s.checker.prelude_types
	arity := make(map[string]int)
	for name, ci in s.checker.ctors do arity[name] = ci.arity
	t0.machine_init(m, s.modules[:], arity, s.checker.file_prefix)
	for name, ci in s.checker.ctors {
		m.ctor_types[name] = ci.type_name
		t0.ctor_tags[name] = ci.tag
	}
	m.cur_file = s.user
	return m
}

cmd_run :: proc(args: []string, json: bool, fuel: i64) -> int {
	if len(args) < 1 {fmt.eprint(USAGE); return 2}
	native.program_name = strings.trim_suffix(strings.trim_suffix(filepath.base(args[0]), ".zl"), ".zbc")
	// SIGINT/SIGTERM cancel the program with cleanups, then exit 128 + the signal (spec §20.1)
	native.install_signal_handlers()
	if strings.has_suffix(args[0], ".zbc") do return run_zbc(args[0], json, fuel)
	for p in native_paths {
		ext, err := driver.load_native_ext(p)
		if err != "" {
			fmt.eprintf("error[Z0241]: %s\n", err)
			return 2
		}
		append(&native_exts, ext)
		append(&allow_list, ext.effect) // granting the library grants the effect it provides
	}
	if len(native_exts) > 0 && engine == "t0" {
		fmt.eprintln("error: native extensions run on the VM (the reference evaluator has no host effects)")
		return 2
	}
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
	g := s.checker.globals["main"]
	fnode := check.node(&s.checker.s, g.ty)
	return run_session(s, check.row_labels(&s.checker.s, fnode.b)[:], json, fuel)
}

// Runs a loaded program's `main` (from source or a ZBC image) under the `--allow` grants
// checked against `labels`, the effects `main` performs; reports and returns the exit status.
run_session :: proc(s: ^Session, labels: []string, json: bool, fuel: i64) -> int {
	if !allow_set {
		// without `--allow`, everything is granted except new authority over the machine
		// (spec §20.2), which a script names: `#!/usr/bin/env -S zl run --allow Process`
		needed := make([dynamic]string, context.temp_allocator)
		for l in labels do if slice.contains(check.NAMED_GRANTS, l) && !slice.contains(extra_grants[:], l) do append(&needed, l)
		if len(needed) > 0 {
			list := strings.join(needed[:], ",", context.temp_allocator)
			if json {
				fmt.printf(`{{"error":"main needs %s, which zl run grants only by name","code":"Z0430","denied":["%s"]}}`+"\n", list, strings.join(needed[:], `","`, context.temp_allocator))
			} else {
				plus := strings.join(needed[:], ",+", context.temp_allocator)
				fmt.eprintf("error[Z0430]: `main` needs %s, which `zl run` grants only when named\n  help: add it to the default grants with `--allow +%s`; a script can say so on its first line: `#!/usr/bin/env -S zl run --allow +%s`\n", strings.join(needed[:], ", ", context.temp_allocator), plus, plus)
			}
			return 4
		}
	}
	if allow_set {
		// capability-scoped run (spec §13.6): refuse before executing anything
		denied := make([dynamic]string, context.temp_allocator)
		for l in labels {
			// starting fibers is part of the `Async` authority
			if l == "Spawn" && slice.contains(allow_list[:], "Async") do continue
			if l == "Fail" do continue // a checked `main` raises nothing (an empty union remains)
			name := l == "Spawn" ? "Async" : l
			if !slice.contains(allow_list[:], l) && !slice.contains(denied[:], name) do append(&denied, name)
		}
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
				// effects `zl run` grants by default were denied because `--allow` replaced the
				// defaults: `+Name` adds a grant instead (the usual intent for `Process`, `Net`)
				defaults_only := true
				plus_shown := false
				for d in denied do if slice.contains(check.NAMED_GRANTS, d) do defaults_only = false
				if defaults_only {
					plus := make([dynamic]string, context.temp_allocator)
					for a in allow_list do if slice.contains(check.NAMED_GRANTS, a) do append(&plus, fmt.tprintf("+%s", a))
					if len(plus) > 0 {
						fmt.eprintf("error[Z0430]: %s\n  help: `--allow %s` adds to the default grants instead of replacing them; or grant them all (`--allow %s,%s`)\n", msg, strings.join(plus[:], ",", context.temp_allocator), strings.join(allow_list[:], ",", context.temp_allocator), strings.join(denied[:], ",", context.temp_allocator))
						defaults_only = false
						plus_shown = true
					}
				}
				if !plus_shown do fmt.eprintf("error[Z0430]: %s\n  help: grant them (`--allow %s,%s`) or remove the code that needs them; `zl sig` shows where each effect comes from\n", msg, strings.join(allow_list[:], ",", context.temp_allocator), strings.join(denied[:], ",", context.temp_allocator))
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
	return exit_status(r)
}

// Exit statuses (spec §20.1): `main`'s `Int`, 1 for an error raised out of `main`, 70
// (EX_SOFTWARE) for a defect.
exit_status :: proc(r: Run_Result) -> int {
	if d, has := r.defect.?; has {
		if d.code == "exit" {
			n, _ := strconv.parse_int(d.message) // `Process.exit(code)`
			return clamp(n, 0, 255)
		}
		return d.code == "error" ? 1 : 70
	}
	if !r.ok do return 70
	if r.status < 0 || r.status > 255 {
		fmt.eprintf("defect[Z0923]: `main` returned %d; an exit status is 0 to 255\n", r.status)
		return 70
	}
	return r.status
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
	m := sig_prelude ? s.modules[0] : s.user_module // `zl sig --prelude`: the standard library's
	for item in m.items {
		switch it in item {
		case ^syntax.Fn_Decl:
			if strings.has_prefix(it.name, "$") do continue // synthesized (record field defaults)
			key := it.owner != "" ? fmt.aprintf("%s.%s", it.owner, it.name) : it.name
			g, ok := c.globals[key]
			if !ok || g.fn_decl != it do continue
			sg := Sig{kind = "fn", name = key, doc = it.doc}
			n: check.Namer
			sg.type_s = check.type_string(&c.s, g.ty, &n)
			sg.type_s = fmt.aprintf("%s%s", sg.type_s, check.constraint_suffix(c, key, &n))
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
			if len(hn.args) >= 5 {
				// parameters, as for a function: `Db(String)`
				pn := check.node(&c.s, hn.args[4])
				if len(pn.args) > 0 {
					strings.write_byte(&eb, '(')
					for a, i in pn.args {
						if i > 0 do strings.write_string(&eb, ", ")
						strings.write_string(&eb, check.type_string(&c.s, a, &n))
					}
					strings.write_string(&eb, ") -> ")
				}
			}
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
				// the initialization's effects: performed where the handler is installed
				if len(hn.args) >= 6 && len(check.row_labels(&c.s, hn.args[5])) > 0 {
					fmt.sbprintf(&eb, " ! %s", check.type_string(&c.s, hn.args[5], &n))
				}
			}
			sg.type_s = strings.to_string(eb)
			append(&out, sg)
		case ^syntax.Type_Decl:
			sg := Sig{kind = "type", name = it.name, doc = it.doc}
			tb := strings.builder_make()
			if len(it.sigs) > 0 {
				sg.kind = "ability"
				for sig, i in it.sigs {
					if i > 0 do strings.write_string(&tb, "; ")
					strings.write_string(&tb, sig.name)
					strings.write_byte(&tb, '(')
					for p, j in sig.params {
						if j > 0 do strings.write_string(&tb, ", ")
						if p.ann != nil do fmt.sbprintf(&tb, "%s: %s", p.name, type_expr_string(p.ann))
						else do strings.write_string(&tb, p.name)
					}
					fmt.sbprintf(&tb, ") -> %s", sig.ret != nil ? type_expr_string(sig.ret) : "Unit")
				}
			} else if it.is_record {
				strings.write_string(&tb, "{ ")
				for f, i in it.fields {
					if i > 0 do strings.write_string(&tb, ", ")
					fmt.sbprintf(&tb, "%s: %s", f.name, type_expr_string(f.ty))
					if f.default != nil {
						src := s.sink.sources[m.file].text
						if int(f.default.span.hi) <= len(src) do fmt.sbprintf(&tb, " = %s", src[f.default.span.lo:f.default.span.hi])
					}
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
			case "ability": fmt.printf("ability %s {{ %s }}\n", sg.name, sg.type_s)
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

// ---------------------------------------------------------------- build / run .zbc

// `zl build app.zl [-o app.zbc]`: check, compile, serialize (spec §8.7).
// `zl dis file.zl`: the bytecode of the file's functions (what the VM actually runs).
cmd_dis :: proc(args: []string) -> int {
	if len(args) < 1 {fmt.eprintln("usage: zl dis <file.zl>"); return 2}
	s, ok := load(args[0], false)
	if !ok do return 2
	if s.sink.error_count > 0 {
		print_diags(s)
		return 1
	}
	p := zvm.compile_program(&s.checker, s.modules[:], s.checker.file_prefix)
	b := strings.builder_make()
	zvm.disassemble(p, s.user_module.file, &b)
	fmt.print(strings.to_string(b))
	return 0
}

cmd_build :: proc(args: []string, out: string) -> int {
	if len(args) < 1 {fmt.eprintln("usage: zl build <file.zl> [-o out.zbc]"); return 2}
	s, ok := load(args[0], false)
	if !ok do return 2
	if s.sink.error_count > 0 {
		print_diags(s)
		return 1
	}
	p := zvm.compile_program(&s.checker, s.modules[:], s.checker.file_prefix)
	if g, has := s.checker.globals["main"]; has {
		// the image keeps what `main` needs, so running it checks the same grants
		fnode := check.node(&s.checker.s, g.ty)
		for l in check.row_labels(&s.checker.s, fnode.b) do append(&p.main_effects, l)
		p.has_main = true
	}
	srcs := make([dynamic]zvm.Source_File)
	for src in s.sink.sources do append(&srcs, zvm.Source_File{path = src.path, text = src.text})
	for gr in extra_grants do append(&p.grants, gr)
	// an image carries only the prelude code the program can reach, and not the prelude's
	// source text (traces leave the prelude out; a defect in it is reported at the program's call)
	zvm.shake_program(p)
	if len(srcs) > 0 do srcs[0].text = ""
	zvm.preevaluate(p) // pure top-level values, computed now (register 152)
	data := zvm.serialize(p, srcs[:])
	if build_exe {
		path := out != "" ? out : strings.trim_suffix(args[0], ".zl")
		if p.has_main {
			// the builder decides the executable's authority: named grants must be given now
			for l in p.main_effects {
				if slice.contains(check.NAMED_GRANTS, l) && !slice.contains(extra_grants[:], l) {
					fmt.eprintf("error[Z0430]: `main` needs %s, which an executable gets only when it is built with it: `zl build --exe --allow +%s`\n", l, l)
					return 4
				}
			}
		}
		if !write_exe(data, path) {
			fmt.eprintf("error: cannot write the executable `%s`\n", path)
			return 2
		}
		fmt.printf("wrote %s (an executable; image %d bytes, %d functions)\n", path, len(data), len(p.fns))
		return 0
	}
	path := out != "" ? out : fmt.tprintf("%s.zbc", strings.trim_suffix(args[0], ".zl"))
	if os.write_entire_file(path, data) != nil {
		fmt.eprintf("error: cannot write `%s`\n", path)
		return 2
	}
	fmt.printf("wrote %s (%d bytes, %d functions)\n", path, len(data), len(p.fns))
	return 0
}

// Runs a verified ZBC image (no parsing or type checking).
run_zbc :: proc(path: string, json: bool, fuel: i64) -> int {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		fmt.eprintf("error: cannot read `%s`\n", path)
		return 2
	}
	return run_image(data, path, json, fuel)
}

run_image :: proc(data: []u8, path: string, json: bool, fuel: i64) -> int {
	native.install_signal_handlers()
	p, srcs, msg := zvm.deserialize(data)
	if p == nil {
		fmt.eprintf("error[Z0950]: %s\n", msg)
		return 2
	}
	if !p.has_main {
		fmt.eprintln("error[Z0910]: no `fn main()` to run")
		return 1
	}
	// an image runs exactly like its source: same grants, exit statuses, time and reports; the
	// named grants it was built with (`zl build --exe --allow +Net`) come with it
	for gr in p.grants do if !slice.contains(extra_grants[:], gr) do append(&extra_grants, gr)
	s := new(Session)
	s.program = p
	for sf in srcs do diag.add_source(&s.sink, sf.path, sf.text)
	engine = "vm"
	return run_session(s, p.main_effects[:], json, fuel)
}

// ---------------------------------------------------------------- fix

// `zl fix file.zl`: applies every machine-applicable fix, re-checking until nothing changes
// (at most 8 passes), then formats. Review-level fixes are left for a person or agent.
cmd_fix :: proc(args: []string, json: bool) -> int {
	if len(args) < 1 {fmt.eprintln("usage: zl fix <file.zl>"); return 2}
	path := args[0]
	applied := 0
	for _ in 0 ..< 8 {
		s, ok := load(path, false)
		if !ok do return 2
		Edit :: struct {
			lo, hi: int,
			text:   string,
		}
		// A fix is applied whole or not at all: one whose edits overlap an edit already
		// chosen waits for the next pass (applying part of a multi-edit fix, such as a `for`
		// rewrite's header without its closing `end`, would break the program).
		edits := make([dynamic]Edit, context.temp_allocator)
		overlaps :: proc(chosen: []Edit, e: Edit) -> bool {
			for c in chosen {
				if e.lo < c.hi && c.lo < e.hi do return true
				// two inserts at one point: their order is ambiguous unless they are the same
				// text (two guard rewrites each closing the function body with `end`)
				if e.lo == c.lo && e.lo == e.hi && c.lo == c.hi && e.text == c.text do continue
				if e.lo == c.lo && (e.lo == e.hi || c.lo == c.hi) do return true
				if e.lo == e.hi && c.lo < e.lo && e.lo < c.hi do return true
				if c.lo == c.hi && e.lo < c.lo && c.lo < e.hi do return true
			}
			return false
		}
		for &d in s.sink.diags {
			if d.file != s.user do continue
			for f in d.fixes {
				if f.applicability != .Machine do continue
				fe := make([dynamic]Edit, context.temp_allocator)
				for e in f.edits do append(&fe, Edit{int(e.span.lo), int(e.span.hi), e.replace})
				clash := false
				for e in fe do if overlaps(edits[:], e) do clash = true
				if !clash {
					for e in fe do append(&edits, e)
					applied += 1
				}
				break
			}
		}
		if len(edits) == 0 do break
		// apply from the end (the chosen edits don't overlap); at one offset a replacement goes
		// before an insertion, so the inserted text lands in front of the replaced text instead
		// of the replacement being skipped
		slice.sort_by(edits[:], proc(a, b: Edit) -> bool {return a.lo > b.lo || (a.lo == b.lo && a.hi > b.hi)})
		text := s.sink.sources[s.user].text
		b := strings.builder_make()
		parts := make([dynamic]string, context.temp_allocator)
		cursor := len(text)
		for e in edits {
			if e.hi > cursor || e.hi > len(text) do continue
			append(&parts, text[e.hi:cursor], e.text)
			cursor = e.lo
		}
		append(&parts, text[:cursor])
		for i := len(parts) - 1; i >= 0; i -= 1 do strings.write_string(&b, parts[i])
		_ = os.write_entire_file(path, transmute([]u8)strings.to_string(b))
	}
	s, _ := load(path, json)
	syntax_ok := true
	for d in s.sink.diags do if d.severity == .Error && strings.has_prefix(d.code, "Z01") do syntax_ok = false
	if syntax_ok {
		// only well-formed code gets the canonical layout
		if data, err := os.read_entire_file(path, context.allocator); err == nil {
			if out, fok := format.format_source(string(data)); fok && out != string(data) {
				_ = os.write_entire_file(path, transmute([]u8)out)
				s, _ = load(path, json)
			}
		}
	}
	remaining := s.sink.error_count
	if json {
		fmt.printf(`{{"applied":%d,"errors":%d}}`+"\n", applied, remaining)
	} else {
		fmt.printf("applied %d fix(es); %d error(s) remain\n", applied, remaining)
		if remaining > 0 do print_diags(s)
	}
	return remaining > 0 ? 1 : 0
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
		users:        [dynamic]string, // declarations that refer to it: what to review (§13.7)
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
	for &ch in changes {
		if ch.kind != "fn" && ch.kind != "val" do continue
		switch ch.what {
		case "changed": ch.users = check.dependents(&sn.checker, ch.name)
		case "removed": ch.users = check.dependents(&so.checker, ch.name)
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
			strings.write_string(&b, `],"dependents":[`)
			for u, j in ch.users {
				if j > 0 do strings.write_byte(&b, ',')
				diag.json_string(&b, u)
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
		if len(ch.users) > 0 do fmt.printf("    review its users: %s\n", strings.join(ch.users[:], ", ", context.temp_allocator))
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
	a, found := type_at(s, off)
	if !found {
		if json do fmt.printf(`{"type":null,"errors":%d}`+"\n", s.sink.error_count)
		else do fmt.eprintln("no expression at that position")
		return 1
	}
	if json {
		b := strings.builder_make()
		type_answer_json(&b, src, a, s.sink.error_count)
		fmt.println(strings.to_string(b))
	} else {
		fmt.printf("%s : %s\n", a.text, a.type_s)
		if a.here != "" do fmt.printf("  here: %s\n", a.here)
		if a.doc != "" do fmt.printf("\n%s\n", a.doc)
		if s.sink.error_count > 0 do fmt.eprintf("note: the file has %d error(s) (`zl check`); this type is from the part that parsed\n", s.sink.error_count)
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

// `64M`, `512K`, `1G` or a number of bytes.
parse_size :: proc(text: string) -> int {
	txt := strings.to_upper(text, context.temp_allocator)
	mult: i64 = 1
	switch {
	case strings.has_suffix(txt, "K"): mult = 1 << 10
	case strings.has_suffix(txt, "M"): mult = 1 << 20
	case strings.has_suffix(txt, "G"): mult = 1 << 30
	}
	if mult > 1 do txt = txt[:len(txt) - 1]
	v, _ := strconv.parse_i64(txt)
	return int(v * mult)
}

// `zl internal prelude-bodies`: parses the prelude eagerly and with its bodies deferred, forces
// every deferred body, and compares each function (its span and its body's every node).
check_prelude_bodies :: proc() -> int {
	sink_a, sink_b: diag.Sink
	diag.add_source(&sink_a, "<prelude>", driver.PRELUDE)
	diag.add_source(&sink_b, "<prelude>", driver.PRELUDE)
	eager := syntax.parse_module(driver.PRELUDE, &sink_a, 0)
	lazy := syntax.parse_module(driver.PRELUDE, &sink_b, 0, check.PRELUDE_BODIES[:])
	if driver.PRELUDE_HASH != check.PRELUDE_GRAPH_HASH {
		fmt.eprintln("stale: run tools/gen_prelude_graph.sh")
		return 1
	}
	if len(eager.items) != len(lazy.items) {
		fmt.eprintf("%d items eagerly, %d deferred\n", len(eager.items), len(lazy.items))
		return 1
	}
	Print :: struct {
		h: u64,
		n: int,
	}
	print_of :: proc(e: ^syntax.Expr) -> Print {
		pr: Print
		syntax.walk(e, proc(x: ^syntax.Expr, _: bool, data: rawptr) -> bool {
			pr := (^Print)(data)
			pr.h = (pr.h ~ (u64(x.span.lo) << 32 | u64(x.span.hi))) * 1099511628211
			pr.n += 1
			return true
		}, &pr)
		return pr
	}
	deferred, bad := 0, 0
	for item, i in eager.items {
		a, isa := item.(^syntax.Fn_Decl)
		if !isa do continue
		b, isb := lazy.items[i].(^syntax.Fn_Decl)
		if !isb {bad += 1; continue}
		if b.lazy != nil do deferred += 1
		syntax.ensure_body(b)
		if a.span != b.span || print_of(a.body) != print_of(b.body) || len(a.attrs) != len(b.attrs) {
			fmt.eprintf("differs: fn %s\n", a.name)
			bad += 1
		}
	}
	if deferred == 0 {
		fmt.eprintln("no body was deferred: the table is empty or doesn't match")
		return 1
	}
	fmt.printf("%d prelude bodies deferred, each parses as it does eagerly\n", deferred)
	return bad > 0 ? 1 : 0
}
