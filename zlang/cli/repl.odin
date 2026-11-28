package main

import "../check"
import "../diag"
import "../driver"
import "../syntax"
import "../zvm"
import "core:bufio"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

// `zl repl` (spec §20.4): a session module that grows one declaration or expression at a time.
// Declarations accumulate (a redefinition replaces the old one). Each expression or binding
// becomes a function of the next version of the session, published to one long-lived VM
// through hot reload (§11), so values computed earlier stay valid and a redefined function
// takes effect in place. A binding's value lives in a VM cell; later inputs see it as a
// top-level value of its type. `--json` speaks one JSON object per line, for agents.

@(private = "file")
Repl_Decl :: struct {
	name: string,
	text: string,
}

@(private = "file")
Repl_Bind :: struct {
	name: string,
	ty:   string,
	cell: int,
}

@(private = "file")
Repl :: struct {
	decls: [dynamic]Repl_Decl,
	binds: [dynamic]Repl_Bind,
	vm:    ^zvm.VM,
	n:     int,
	json:  bool,
}

// What one input produced, for printing or for `--json`.
@(private = "file")
Repl_Result :: struct {
	output:  string,
	value:   string, // shown, "" for Unit or a declaration
	type:    string,
	defined: string, // a declaration's name
	errors:  string, // rendered diagnostics or a defect
	diags:   string, // `--json`: the diagnostics as a JSON array (codes, spans, fixes)
	ok:      bool,
}

cmd_repl :: proc(json_mode: bool) -> int {
	r := Repl{json = json_mode}
	reader: bufio.Reader
	bufio.reader_init(&reader, os.to_stream(os.stdin), 1 << 16)
	if !json_mode do fmt.println("Zlang REPL: declarations and expressions; `:quit` to leave, `:decls` to list what is defined.")
	pending := strings.builder_make()
	for {
		if !json_mode {
			fmt.print(strings.builder_len(pending) == 0 ? "zl> " : "... ")
		}
		line, err := bufio.reader_read_string(&reader, '\n')
		if err != nil && line == "" do break
		line = strings.trim_right(line, "\r\n")
		if json_mode {
			// one JSON string (or {"code": …}) per line
			v, perr := json.parse_string(line)
			code := ""
			if perr == .None {
				#partial switch x in v {
				case json.String: code = string(x)
				case json.Object: if c, ok := x["code"].(json.String); ok do code = string(c)
				}
			}
			res := repl_input(&r, code)
			repl_print_json(res)
			continue
		}
		if strings.builder_len(pending) == 0 {
			switch strings.trim_space(line) {
			case ":quit", ":q": return 0
			case ":decls":
				for d in r.decls do fmt.println(d.name)
				for b in r.binds do fmt.printf("%s : %s\n", b.name, b.ty)
				continue
			case "": continue
			}
		}
		strings.write_string(&pending, line)
		strings.write_byte(&pending, '\n')
		text := strings.to_string(pending)
		if repl_incomplete(text) do continue // a block still open: read on
		res := repl_input(&r, text)
		strings.builder_reset(&pending)
		if res.output != "" do fmt.print(res.output)
		if res.errors != "" do fmt.eprint(res.errors)
		else if res.defined != "" do fmt.printf("defined %s\n", res.defined)
		else if res.value != "" do fmt.printf("%s : %s\n", res.value, res.type)
	}
	return 0
}

// Whether the text ends inside a block (`fn ...` without its `end`).
@(private = "file")
repl_incomplete :: proc(text: string) -> bool {
	sink: diag.Sink
	f := diag.add_source(&sink, "<repl>", text)
	sink.current = f
	_ = syntax.parse_module(text, &sink, f)
	for d in sink.diags do if strings.contains(d.message, "found end of file") do return true
	return false
}

@(private = "file")
repl_print_json :: proc(res: Repl_Result) {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"ok":`)
	strings.write_string(&b, res.ok ? "true" : "false")
	fields := [?][2]string{{"output", res.output}, {"value", res.value}, {"type", res.type}, {"defined", res.defined}, {"errors", res.errors}}
	for f in fields {
		if f[1] == "" do continue
		fmt.sbprintf(&b, `,"%s":`, f[0])
		diag.json_string(&b, f[1])
	}
	if res.diags != "" do fmt.sbprintf(&b, `,"diagnostics":%s`, res.diags)
	strings.write_string(&b, "}\n")
	fmt.print(strings.to_string(b))
	os.flush(os.stdout)
}

// The names an input declares, when it consists of declarations only.
@(private = "file")
repl_declared :: proc(text: string) -> (names: [dynamic]string, is_decl: bool) {
	sink: diag.Sink
	f := diag.add_source(&sink, "<repl>", text)
	sink.current = f
	m := syntax.parse_module(text, &sink, f)
	if sink.error_count > 0 || len(m.items) == 0 do return names, false
	for item in m.items {
		switch it in item {
		case ^syntax.Fn_Decl:      append(&names, it.owner != "" ? fmt.aprintf("%s.%s", it.owner, it.name) : it.name)
		case ^syntax.Type_Decl:    append(&names, it.name)
		case ^syntax.Effect_Decl:  append(&names, it.name)
		case ^syntax.Handler_Decl: append(&names, it.name)
		case ^syntax.Test_Decl:    append(&names, it.name)
		case ^syntax.Let_S, ^syntax.Export_Decl:
			return names, false // `x = e` is a binding, evaluated: not a declaration
		}
	}
	return names, true
}

// `name = expr` or `name: Type = expr` (not `==`): the name, the annotation, the expression.
@(private = "file")
repl_binding :: proc(text: string) -> (name, ann, expr: string, ok: bool) {
	t := strings.trim_space(text)
	i := 0
	for i < len(t) && (t[i] == '_' || (t[i] >= 'a' && t[i] <= 'z') || (t[i] >= 'A' && t[i] <= 'Z') || (i > 0 && t[i] >= '0' && t[i] <= '9')) do i += 1
	if i == 0 || t[0] < 'a' && t[0] != '_' do return "", "", "", false
	rest := strings.trim_left_space(t[i:])
	if strings.has_prefix(rest, ":") {
		// an annotation runs to the binding's `=` (types never contain one)
		eq := strings.index_byte(rest, '=')
		if eq < 0 || (eq + 1 < len(rest) && (rest[eq + 1] == '=' || rest[eq + 1] == '>')) do return "", "", "", false
		return t[:i], strings.trim_space(rest[1:eq]), strings.trim_space(rest[eq + 1:]), true
	}
	if !strings.has_prefix(rest, "=") || strings.has_prefix(rest, "==") || strings.has_prefix(rest, "=>") do return "", "", "", false
	return t[:i], "", strings.trim_space(rest[1:]), true
}

// The session's source: `first` (this input, so its lines come first in messages), then the
// declarations and the bindings as cells. Top-level order doesn't matter in Zlang.
@(private = "file")
repl_source :: proc(r: ^Repl, first: string) -> string {
	b := strings.builder_make()
	strings.write_string(&b, first)
	strings.write_byte(&b, '\n')
	for d in r.decls {
		strings.write_string(&b, d.text)
		if !strings.has_suffix(d.text, "\n") do strings.write_byte(&b, '\n')
		strings.write_byte(&b, '\n')
	}
	for bd in r.binds do fmt.sbprintf(&b, "%s: %s = repl_cell(%d)\n\n", bd.name, bd.ty, bd.cell)
	return strings.to_string(b)
}

@(private = "file")
indent :: proc(text: string) -> string {
	lines := strings.split_lines(strings.trim_right(text, "\n"), context.temp_allocator)
	for &l in lines do l = strings.concatenate({"    ", l}, context.temp_allocator)
	return strings.join(lines, "\n", context.temp_allocator)
}

@(private = "file")
repl_diags :: proc(s: ^Session) -> (human: string, as_json: string) {
	b := strings.builder_make()
	diag.render_human(&s.sink, &b)
	j := strings.builder_make()
	strings.write_byte(&j, '[')
	k := 0
	for &dg in s.sink.diags {
		if k > 0 do strings.write_byte(&j, ',')
		diag.render_json_diag(&s.sink, &j, &dg)
		k += 1
	}
	strings.write_byte(&j, ']')
	return strings.to_string(b), strings.to_string(j)
}

// Checks and publishes `src`; returns the session, or the errors.
@(private = "file")
repl_publish :: proc(r: ^Repl, src: string) -> (s: ^Session, errors: string, diags: string) {
	s = driver.load_text("<repl>", src, false, nil)
	if s.sink.error_count > 0 {
		errors, diags = repl_diags(s)
		driver.free_session(s)
		return nil, errors, diags
	}
	// detached, so the caller frees the session when it has read the input's types (register 165)
	p, _, msg := driver.compile_detached(s, r.vm != nil ? r.vm.p : nil)
	if p == nil {
		driver.free_session(s)
		return nil, fmt.aprintf("error: %s\n", msg), ""
	}
	if r.vm == nil {
		r.vm = new(zvm.VM)
		zvm.vm_init(r.vm, p)
		r.vm.stream_out = false
		r.vm.sched.real_time = true
	} else {
		res := zvm.reload(r.vm, p)
		if res.refused {
			b := strings.builder_make()
			strings.write_string(&b, "error[Z0960]: the session refused this change (live values depend on the old definition):\n")
			for x in res.blockers do fmt.sbprintf(&b, "  - %s\n", x)
			driver.free_session(s)
			return nil, strings.to_string(b), ""
		}
	}
	return s, "", ""
}

@(private = "file")
repl_input :: proc(r: ^Repl, text: string) -> Repl_Result {
	if strings.trim_space(text) == "" do return {ok = true}
	if names, is_decl := repl_declared(text); is_decl {
		// replace earlier definitions of the same names, keep the rest
		saved := slice.clone_to_dynamic(r.decls[:])
		kept := make([dynamic]Repl_Decl)
		for d in r.decls do if !slice.contains(names[:], d.name) do append(&kept, d)
		r.decls = kept
		published, errs, dj := repl_publish(r, repl_source(r, text))
		if errs != "" {
			r.decls = saved
			return {errors = errs, diags = dj}
		}
		driver.free_session(published)
		append(&r.decls, Repl_Decl{name = strings.join(names[:], ", "), text = strings.clone(text)})
		return {defined = strings.join(names[:], ", "), ok = true}
	}
	bind_name, ann, expr, is_bind := repl_binding(text)
	if !is_bind do expr = text
	r.n += 1
	fname := fmt.aprintf("repl_eval_%d", r.n)
	ret := ann != "" ? fmt.tprintf(" -> %s", ann) : "" // the annotation types the result (and fills a record's defaults)
	s, errs, dj := repl_publish(r, repl_source(r, fmt.tprintf("fn %s()%s\n%s\nend\n", fname, ret, indent(expr))))
	if errs != "" do return {errors = errs, diags = dj}
	defer driver.free_session(s) // what is kept below (types, output) is copied out of it
	g := s.checker.globals[fname]
	fnode := check.node(&s.checker.s, g.ty)
	// the same authority rule as `zl run`: new authority over the machine is granted by name
	for l in check.row_labels(&s.checker.s, fnode.b) {
		if slice.contains(check.NAMED_GRANTS, l) && !slice.contains(extra_grants[:], l) {
			return {errors = fmt.aprintf("error[Z0430]: this needs %s, which the REPL grants only when named: start it with `zl repl --allow +%s`\n", l, l)}
		}
	}
	n: check.Namer
	ty := check.type_string(&s.checker.s, fnode.a, &n)
	vm := r.vm
	strings.builder_reset(&vm.out)
	v, ok := zvm.run_fn(vm, fname)
	out := strings.clone(strings.to_string(vm.out))
	if d, has := vm.defect.?; has {
		vm.defect = nil
		clear(&vm.frames)
		msg := d.code == "error" ? fmt.aprintf("error: %s\n", d.message) : fmt.aprintf("defect[%s]: %s\n", d.code, d.message)
		return {output = out, errors = msg}
	}
	if !ok do return {output = out, errors = "error: the evaluation did not finish\n"}
	res := Repl_Result{output = out, ok = true, type = ty}
	if bind_name != "" {
		cell := zvm.repl_store(vm, v)
		kept := make([dynamic]Repl_Bind)
		for b in r.binds do if b.name != bind_name do append(&kept, b)
		r.binds = kept
		append(&r.binds, Repl_Bind{name = strings.clone(bind_name), ty = ty, cell = cell})
		res.value = fmt.aprintf("%s = %s", bind_name, zvm.show(v))
	} else if ty != "Unit" {
		res.value = zvm.show(v)
	}
	return res
}
