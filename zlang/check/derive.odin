package check

import "../diag"
import "../syntax"
import "core:fmt"
import "core:strings"

// Decoding by type (spec §20.3): `user: User = Json.decode(text)` and `opts: Opts =
// Args.parse()`. The call is inferred like any other; the prelude function takes a hidden
// schema argument, which the checker fills in once the expected type is known (at the end
// of the component that contains the call). The schema (zlang/native/schema.odin) tells the
// engine how to build a value of that type, so there is no reflection at run time and no
// annotation on the type.

Derive_Request :: struct {
	call:   ^syntax.Call_E,
	result: Type_Id,
	span:   Span,
	file:   int,
	what:   string, // "Json.decode" or "Args.parse"
}

// At a call `Json.decode(text)` / `Args.parse()`: add the hidden arguments and remember the
// call. A re-inferred component's calls have them already.
derive_prepare :: proc(c: ^Checker, key: string, v: ^syntax.Call_E, span: Span) {
	want := key == "Args.parse" ? 0 : 1
	hidden := key == "Args.parse" ? 3 : 1 // Args: the schema, the usage, the arguments' order
	if v.derived do return // already prepared (re-inference)
	v.derived = true
	if len(v.args) != want {
		// say it in the caller's terms: the schema arguments are hidden
		if key == "Args.parse" {
			d := err(c, "Z0303", span, "`Args.parse` takes no arguments: it reads the command line into the expected record type")
			diag.with_help(d, "annotate the result: `opts: Options = Args.parse()`")
		} else {
			d := err(c, "Z0303", span, "`%s` takes 1 argument (the text), but %d were given", key, len(v.args))
			diag.with_help(d, "annotate the result: `user: User = Json.decode(text)`")
		}
		// keep what fits so check_args doesn't report it again in hidden-argument terms
		for len(v.args) > want do pop(&v.args)
		for len(v.args) < want do append(&v.args, syntax.new_expr(span, syntax.Str_E{value = ""}))
	}
	for _ in 0 ..< hidden do append(&v.args, syntax.new_expr(span, syntax.Str_E{value = ""}))
}

derive_record :: proc(c: ^Checker, key: string, v: ^syntax.Call_E, result: Type_Id, span: Span) {
	append(&c.derive_requests, Derive_Request{call = v, result = result, span = span, file = c.cur_file, what = key})
}

// Fills in every pending call's schema: run when a component's types are known.
derive_finish :: proc(c: ^Checker) {
	for r in c.derive_requests {
		c.sink.current = r.file
		b := Schema_Builder{c = c, span = r.span, what = r.what, defs = make(map[string]int, 4, context.temp_allocator)}
		strings.builder_init(&b.out, context.temp_allocator)
		ok := schema_write(&b, r.result, 0)
		if !ok do continue
		parts := make([dynamic]string, context.temp_allocator)
		append(&parts, strings.to_string(b.out))
		for d in b.def_list do append(&parts, d)
		schema := strings.concatenate(parts[:])
		// a malformed call (already reported by check_args) may lack the hidden schema slots
		if len(r.call.args) < (r.what == "Args.parse" ? 3 : 1) do continue
		r.call.args[len(r.call.args) - (r.what == "Args.parse" ? 3 : 1)].v = syntax.Str_E{value = strings.clone(schema)}
		if r.what == "Args.parse" {
			usage, order := args_usage(c, r.result)
			r.call.args[len(r.call.args) - 2].v = syntax.Str_E{value = usage}
			r.call.args[len(r.call.args) - 1].v = syntax.Str_E{value = order}
		}
	}
	clear(&c.derive_requests)
}

Schema_Builder :: struct {
	c:        ^Checker,
	span:     Span,
	what:     string,
	out:      strings.Builder,
	def_list: [dynamic]string, // variant definitions, by index of first reference
	defs:     map[string]int,
	failed:   bool,
}

@(private)
key_text :: proc(b: ^strings.Builder, s: string) {
	fmt.sbprintf(b, "%d:%s", len(s), s)
}

@(private)
schema_fail :: proc(b: ^Schema_Builder, t: Type_Id, why: string) -> bool {
	if b.failed do return false
	b.failed = true
	n: Namer
	d := err(b.c, "Z0218", b.span, "`%s` can't produce a `%s`: %s", b.what, type_string(&b.c.s, t, &n), why)
	diag.with_help(d, "annotate the binding with a type built from records, variants, numbers, strings, booleans, lists, string-keyed maps and options: `user: User = %s(...)`", b.what)
	return false
}

// Writes the schema of `t` to b.out (and variant definitions to b.def_text).
schema_write :: proc(b: ^Schema_Builder, t: Type_Id, depth: int) -> bool {
	c := b.c
	s := &c.s
	if depth > 64 do return schema_fail(b, t, "the type is nested too deeply")
	r := resolve(s, t)
	nd := s.nodes[r]
	out := &b.out
	#partial switch nd.kind {
	case .Var:
		if b.failed do return false
		b.failed = true
		d := err(b.c, "Z0218", b.span, "`%s` needs to know which type to produce, and nothing here says", b.what)
		diag.with_help(d, "annotate the binding: `user: User = %s(...)`", b.what)
		return false
	case .Fun:
		return schema_fail(b, t, "functions have no JSON form")
	case .Record:
		names := make([dynamic]string, context.temp_allocator)
		types := make(map[string]Type_Id, 8, context.temp_allocator)
		row := resolve(s, nd.a)
		for s.nodes[row].kind == .Row_Ext {
			append(&names, s.nodes[row].name)
			types[s.nodes[row].name] = s.nodes[row].a
			row = resolve(s, s.nodes[row].b)
		}
		for i in 1 ..< len(names) {
			for j := i; j > 0 && names[j] < names[j - 1]; j -= 1 do names[j], names[j - 1] = names[j - 1], names[j]
		}
		// a tuple `(a, b)` is the record { _0, _1 }: an array in JSON
		tuple := len(names) > 0
		for n, i in names do if n != fmt.tprintf("_%d", i) do tuple = false
		if tuple {
			fmt.sbprintf(out, "t%d;", len(names))
			for n in names do if !schema_write(b, types[n], depth + 1) do return false
			return true
		}
		// a declared record type may give fields defaults
		decl: ^syntax.Type_Decl
		for al in s.aliases {
			if types_equal(s, r, al.ty) {
				if ti, ok := c.types[al.name]; ok && ti.decl != nil && ti.is_record do decl = ti.decl
				break
			}
		}
		fmt.sbprintf(out, "r%d;", len(names))
		for n in names {
			key_text(out, n)
			ft := types[n]
			has_default := false
			if decl != nil {
				for f in decl.fields do if f.name == n && f.default != nil do has_default = true
			}
			fn_ := node(s, ft)
			if has_default {
				strings.write_byte(out, 'd')
				key_text(out, default_key(decl.name, n))
			} else if fn_.kind == .Con && fn_.name == "Option" {
				strings.write_byte(out, 'o')
			} else {
				strings.write_byte(out, '-')
			}
			if !schema_write(b, ft, depth + 1) do return false
		}
		return true
	case .Con:
		switch nd.name {
		case "Int":    strings.write_byte(out, 'i'); return true
		case "Float":  strings.write_byte(out, 'f'); return true
		case "String": strings.write_byte(out, 's'); return true
		case "Bool":   strings.write_byte(out, 'b'); return true
		case "Unit":   strings.write_byte(out, 'u'); return true
		case "Json":   strings.write_byte(out, 'j'); return true
		case "Bytes":  strings.write_byte(out, 'y'); return true
		case "List":
			strings.write_byte(out, 'l')
			return schema_write(b, nd.args[0], depth + 1)
		case "Option":
			strings.write_byte(out, 'o')
			return schema_write(b, nd.args[0], depth + 1)
		case "Map":
			k := node(s, nd.args[0])
			if !(k.kind == .Con && k.name == "String") do return schema_fail(b, t, "only maps with `String` keys have a JSON form")
			strings.write_byte(out, 'm')
			return schema_write(b, nd.args[1], depth + 1)
		}
		ti, ok := c.types[nd.name]
		if !ok || ti.is_record || len(ti.ctors) == 0 || is_resource_type(c, nd.name) || is_opaque_type(c, nd.name) {
			return schema_fail(b, t, "it isn't data built from records, variants and primitives")
		}
		// the constructor field types at this instantiation
		inst :: proc(c: ^Checker, ti: Type_Info, args: []Type_Id, key: string) -> []Type_Id {
			m := make(map[Type_Id]Type_Id, 4, context.temp_allocator)
			for p, i in ti.params do if i < len(args) do m[resolve(&c.s, p)] = args[i]
			sch := node(&c.s, inst_rec(&c.s, c.ctors[key].scheme, c.level, &m))
			if sch.kind != .Fun do return nil
			return sch.args
		}
		if len(ti.ctors) == 1 && ti.ctors[0] == nd.name && c.ctors[ctor_key(nd.name, nd.name)].arity == 1 {
			// a distinct type (or a one-field wrapper of the same name): transparent in JSON
			k := fmt.tprintf("%s.%s", nd.name, nd.name)
			strings.write_byte(out, 'D')
			key_text(out, k)
			return schema_write(b, inst(c, ti, nd.args, k)[0], depth + 1)
		}
		id := type_string(s, r)
		if idx, seen := b.defs[id]; seen {
			fmt.sbprintf(out, "V%d;", idx)
			return true
		}
		// definitions are numbered by first reference; a recursive type refers to itself by
		// number while its definition is being written into its own buffer
		idx := len(b.def_list)
		append(&b.def_list, "")
		b.defs[strings.clone(id, context.temp_allocator)] = idx
		fmt.sbprintf(out, "V%d;", idx)
		saved := b.out
		strings.builder_init(&b.out, context.temp_allocator)
		strings.write_byte(&b.out, '|')
		key_text(&b.out, id)
		fmt.sbprintf(&b.out, "%d;", len(ti.ctors))
		for cn in ti.ctors {
			k := fmt.tprintf("%s.%s", nd.name, cn)
			key_text(&b.out, k)
			fields := inst(c, ti, nd.args, k)
			fmt.sbprintf(&b.out, "%d;", len(fields))
			for f in fields do if !schema_write(b, f, depth + 1) do return false
		}
		b.def_list[idx] = strings.to_string(b.out)
		b.out = saved
		return true
	}
	return schema_fail(b, t, "it has no JSON form")
}

// The `--help` text for an options record: one line per field, from the declaration's docs.
@(private)
args_usage :: proc(c: ^Checker, t: Type_Id) -> (usage: string, order: string) {
	s := &c.s
	r := resolve(s, t)
	decl: ^syntax.Type_Decl
	for al in s.aliases {
		if types_equal(s, r, al.ty) {
			if ti, ok := c.types[al.name]; ok && ti.decl != nil do decl = ti.decl
			break
		}
	}
	b := strings.builder_make(context.temp_allocator)
	if decl != nil && decl.doc != "" do fmt.sbprintf(&b, "%s\n\n", decl.doc)
	// a required field (no default, not an `Option`, a `List` or a flag) is also an argument
	required :: proc(f: syntax.Field_T) -> bool {
		if f.default != nil || f.name == "paths" || f.name == "rest" do return false
		nt, ok := f.ty.v.(syntax.Named_T)
		return ok && nt.name != "Option" && nt.name != "List" && nt.name != "Bool"
	}
	positional := ""
	if decl != nil {
		for f in decl.fields do if required(f) do positional = fmt.tprintf("%s <%s>", positional, kebab(f.name))
		for f in decl.fields do if f.name == "paths" || f.name == "rest" do positional = fmt.tprintf("%s [%s...]", positional, f.name)
	}
	fmt.sbprintf(&b, "Usage: [options]%s\n", positional)
	if decl != nil {
		args_shown := false
		for f in decl.fields {
			if !required(f) do continue
			if !args_shown do fmt.sbprintf(&b, "\nArguments:\n")
			args_shown = true
			line := fmt.tprintf("  <%s>", kebab(f.name))
			if f.doc != "" do fmt.sbprintf(&b, "%-28s %s\n", line, f.doc)
			else do fmt.sbprintf(&b, "%s\n", line)
		}
	}
	fmt.sbprintf(&b, "\nOptions:\n")
	if decl != nil {
		for f in decl.fields {
			flag := kebab(f.name)
			ft := ""
			if nt, ok := f.ty.v.(syntax.Named_T); ok do ft = nt.name
			if f.name == "paths" || f.name == "rest" || required(f) do continue
			arg := ft == "Bool" ? "" : " <value>"
			line := fmt.tprintf("  --%s%s", flag, arg)
			doc := f.doc
			if f.default != nil {
				src := c.sink.sources[c.types[decl.name].file].text
				if int(f.default.span.hi) <= len(src) do doc = strings.trim_space(fmt.tprintf("%s (default: %s)", doc, src[f.default.span.lo:f.default.span.hi]))
			}
			if doc != "" do fmt.sbprintf(&b, "%-28s %s\n", line, doc)
			else do fmt.sbprintf(&b, "%s\n", line)
		}
	}
	fmt.sbprintf(&b, "  %-26s %s\n", "--help", "Show this help.")
	// the required fields in declaration order: positional arguments fill them in this order
	names := make([dynamic]string, context.temp_allocator)
	if decl != nil do for f in decl.fields do if required(f) do append(&names, f.name)
	return strings.clone(strings.to_string(b)), strings.join(names[:], ",")
}

// camelCase → kebab-case: `dryRun` → `dry-run`.
kebab :: proc(name: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for ch, i in name {
		if ch >= 'A' && ch <= 'Z' {
			if i > 0 do strings.write_byte(&b, '-')
			strings.write_rune(&b, ch + ('a' - 'A'))
		} else {
			strings.write_rune(&b, ch)
		}
	}
	return strings.to_string(b)
}


// The decoding schema of type `t` (as `Json.decode` uses), for checking values that cross a
// boundary at run time (`Eval`, spec §20.4); "" when the type isn't data (a function, …).
schema_for :: proc(c: ^Checker, t: Type_Id) -> string {
	b := Schema_Builder{c = c, what = "Eval", defs = make(map[string]int, 4, context.temp_allocator)}
	strings.builder_init(&b.out, context.temp_allocator)
	saved := c.sink.error_count
	saved_len := len(c.sink.diags)
	ok := schema_write(&b, t, 0)
	// a type that isn't data is reported by the caller, not as a diagnostic here
	resize(&c.sink.diags, saved_len)
	c.sink.error_count = saved
	if !ok || b.failed do return ""
	parts := make([dynamic]string, context.temp_allocator)
	append(&parts, strings.to_string(b.out))
	for d in b.def_list do append(&parts, d)
	return strings.concatenate(parts[:])
}
