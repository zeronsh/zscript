package check

import "../diag"
import "../syntax"
import "core:fmt"
import "core:slice"
import "core:strings"

// Constructor namespaces (spec §3.4). A constructor belongs to its type, and its identity is
// `Type.Ctor`, so modules can each declare `Timeout` and adding a module never changes the
// identity of a constructor that already exists (hot reload keys live values by it, §11.4).
//
// Source may write the bare name. It resolves, in order, to:
//   1. the only constructor with that name;
//   2. the expected type's constructor (`fn Fail.raise(Timeout(ms))` against a known error,
//      a pattern against its scrutinee, an argument against its parameter);
//   3. the constructor declared in the current file (local declarations shadow);
// otherwise it is ambiguous (Z0211) and the fix qualifies it: `NetError.Timeout`.
// The checker rewrites every reference to its key, so later phases see only keys.

ctor_key :: proc(type_name, name: string) -> string {
	return fmt.aprintf("%s.%s", type_name, name)
}

// The bare name of a key: `Option.Some` → `Some`.
ctor_short :: proc(key: string) -> string {
	if i := strings.index_byte(key, '.'); i >= 0 do return key[i + 1:]
	return key
}

// How diagnostics write a constructor: bare when that is unambiguous, qualified otherwise.
ctor_display :: proc(c: ^Checker, key: string) -> string {
	short := ctor_short(key)
	if len(c.ctor_names[short]) > 1 do return key
	return short
}

is_ctor_name :: proc(c: ^Checker, name: string) -> bool {
	if strings.index_byte(name, '.') >= 0 do return name in c.ctors
	return name in c.ctor_names
}

// Resolves a constructor reference to its key. `found` is false when no constructor has
// the name (the caller reports it); an ambiguity is reported here and resolves to the first
// candidate, so checking continues with one root cause. `span` covers the name alone (the
// fix replaces it).
resolve_ctor :: proc(c: ^Checker, name: string, span: Span, expected: Type_Id = 0) -> (key: string, found: bool) {
	key, found = resolve_ctor_name(c, name, span, expected)
	if found && c.cur_file != 0 {
		// a native resource's constructor wraps a host handle: only the prelude builds or
		// opens one, so user code can't forge or inspect handles (spec §12.4)
		if ci := c.ctors[key]; ci.file in c.native_files && ci.file != c.cur_file {
			// a native library's type (register 156): only its descriptor builds or takes apart
			// its values, so a handle can't be forged or closed twice
			d := err(c, "Z0452", span, "`%s` values come from a native library; `%s` can't be built or taken apart here", ci.type_name, ci.name)
			diag.with_help(d, "use the functions the library declares for `%s`", ci.type_name)
		} else if is_native_resource(c, ci.type_name) || is_opaque_type(c, ci.type_name) {
			d := err(c, "Z0452", span, "`%s` values come from the runtime; `%s` can't be built or taken apart here", ci.type_name, ci.name)
			if ci.type_name == "Bytes" do diag.with_help(d, "make one with `text.toBytes()`, `Bytes.fromList([...])`, `Bytes.fromHex(s)` or `Fs.readBytes(path)`")
			else do diag.with_help(d, "open one with `%s.open(path)` or `%s.create(path)`", ci.type_name, ci.type_name)
		}
	}
	return
}

@(private)
resolve_ctor_name :: proc(c: ^Checker, name: string, span: Span, expected: Type_Id = 0) -> (key: string, found: bool) {
	if dot := strings.index_byte(name, '.'); dot >= 0 {
		if _, ok := c.ctors[name]; ok do return name, true
		return resolve_qualified_ctor(c, name[:dot], name[dot + 1:], span, expected)
	}
	cands, has := c.ctor_names[name]
	if !has || len(cands) == 0 do return "", false
	if len(cands) == 1 do return cands[0], true
	if expected != 0 {
		if tn, ok := expected_type_name(c, expected); ok {
			k := fmt.tprintf("%s.%s", tn, name)
			if ci, ok2 := c.ctors[k]; ok2 do return ci.key, true
		}
	}
	local := ""
	nlocal := 0
	for k in cands {
		if c.ctors[k].file == c.cur_file {
			local = k
			nlocal += 1
		}
	}
	if nlocal == 1 do return local, true
	quoted := make([dynamic]string, context.temp_allocator)
	for k in cands do append(&quoted, fmt.tprintf("`%s`", k))
	d := err(c, "Z0211", span, "constructor `%s` is ambiguous: it could be %s", name, strings.join(quoted[:], " or ", context.temp_allocator))
	for k in cands do diag.with_fix(d, fmt.tprintf("use `%s`", k), span, k, .Review)
	diag.with_help(d, "qualify it with its type, or give the value a type the constructor can be read from")
	return cands[0], true
}

// `Error.Timeout` where several modules declare `Error` and this file declares none: the
// candidates are the `Timeout`s of types named `Error` in any module. Like a bare constructor,
// it resolves to the only one, then the expected type's, then the current file's; otherwise it
// is ambiguous (Z0212) and the fixes qualify the type through an import alias.
@(private)
resolve_qualified_ctor :: proc(c: ^Checker, type_name, ctor: string, span: Span, expected: Type_Id) -> (key: string, found: bool) {
	cands := make([dynamic]string, context.temp_allocator)
	for k in c.ctor_names[ctor] {
		tn := c.ctors[k].type_name
		if i := strings.index(tn, "::"); i >= 0 && tn[i + 2:] == type_name do append(&cands, k)
	}
	if len(cands) == 0 do return "", false
	if len(cands) == 1 do return cands[0], true
	if expected != 0 {
		if tn, ok := expected_type_name(c, expected); ok {
			for k in cands do if c.ctors[k].type_name == tn do return k, true
		}
	}
	for k in cands do if c.ctors[k].file == c.cur_file do return k, true
	quoted := make([dynamic]string, context.temp_allocator)
	for k in cands do append(&quoted, fmt.tprintf("`%s`", display_type_name(c.ctors[k].type_name)))
	d := err(c, "Z0212", span, "type `%s` is ambiguous: several modules declare it (%s)", type_name, strings.join(quoted[:], ", ", context.temp_allocator))
	fixes := make([dynamic]string, context.temp_allocator)
	if fa, has := c.aliases[c.cur_file]; has {
		for k in cands {
			tn := c.ctors[k].type_name
			mod := tn[:strings.index(tn, "::")]
			for alias, prefix in fa do if strings.trim_suffix(prefix, ".") == mod do append(&fixes, fmt.tprintf("%s.%s.%s", alias, type_name, ctor))
		}
	}
	slice.sort(fixes[:])
	for f in fixes do diag.with_fix(d, fmt.tprintf("qualify it: `%s`", f), span, f, .Review)
	diag.with_help(d, "qualify the type through its module's import alias, or give the value a type the constructor can be read from (`x: net.Error = Error.Timeout`)")
	return cands[0], true
}

// The head of the expected type, looking through a constructor's function type to its result
// (a constructor used as a function value) and a raised member (`$member(T, set)`).
@(private)
expected_type_name :: proc(c: ^Checker, t: Type_Id) -> (string, bool) {
	n := node(&c.s, t)
	#partial switch n.kind {
	case .Con:
		if n.name == MEMBER && len(n.args) == 2 do return expected_type_name(c, n.args[0])
		return n.name, true
	case .Fun:
		return expected_type_name(c, n.a)
	}
	return "", false
}

// Resolves a constructor pattern against its scrutinee type and rewrites it to the key.
resolve_ctor_pattern :: proc(c: ^Checker, p: ^syntax.Pattern, scrutinee: Type_Id) -> (Ctor_Info, bool) {
	cp := &p.v.(syntax.Ctor_P)
	key, ok := resolve_ctor(c, cp.name, Span{p.span.lo, p.span.lo + u32(len(cp.name))}, scrutinee)
	if !ok do return {}, false
	cp.name = key
	return c.ctors[key], true
}

// A constructor by key, or by a bare name that only one type declares (no diagnostics: for
// passes that run before or beside the one that reports).
lookup_ctor :: proc(c: ^Checker, name: string) -> (Ctor_Info, bool) {
	if ci, ok := c.ctors[name]; ok do return ci, true
	if cands := c.ctor_names[name]; len(cands) == 1 do return c.ctors[cands[0]], true
	return {}, false
}

// `Type.Name` that names no constructor: the type's own constructors are the suggestions.
unknown_qualified_ctor :: proc(c: ^Checker, span: Span, name: string) -> Type_Id {
	dot := strings.index_byte(name, '.')
	tn, cn := name[:dot], name[dot + 1:]
	ti, ok := c.types[tn]
	if !ok {
		return unknown_name(c, span, tn)
	}
	d := err(c, "Z0202", span, "`%s` has no constructor `%s`", tn, cn)
	if sug := diag.suggest(cn, ti.ctors[:]); sug != "" {
		diag.with_fix(d, fmt.tprintf("did you mean `%s.%s`?", tn, sug), span, fmt.tprintf("%s.%s", tn, sug), .Review)
	} else if len(ti.ctors) > 0 {
		diag.with_help(d, "its constructors are: %s", strings.join(ti.ctors[:], ", ", context.temp_allocator))
	}
	return c.s.t_error
}

// Prelude types whose representation is private: `Bytes` holds raw bytes in a string, so
// building or matching `BytesData` would let a program forge an invalid `String`.
OPAQUE_TYPES := [?]string{"Bytes", "Regex", "HostRef"}

is_opaque_type :: proc(c: ^Checker, name: string) -> bool {
	for o in OPAQUE_TYPES {
		if o != name do continue
		ti, ok := c.types[name]
		if !ok || len(ti.ctors) == 0 do return false
		return c.ctors[fmt.tprintf("%s.%s", name, ti.ctors[0])].file == 0
	}
	return false
}
