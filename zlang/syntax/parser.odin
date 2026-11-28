package syntax

import "../diag"
import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"

// A foreign `return value`: where it is, the value parsed after it, and whether it is a
// statement of the function body itself (`top`) or inside a nested block.
Return_Site :: struct {
	diag:    int,
	kw:      Span,
	expr:    ^Expr,
	top:     bool,
	guarded: bool, // rewritten by guard_return
}

// A `with … as name:` body's end, where `name.close()` goes (Python closes it there).
With_Close :: struct {
	at:    u32, // source offset of the first token after the body
	name:  string,
	span:  Span,
	depth: int, // the block the `with` is a statement of
}

// An arrow function with a brace body, `x => { … }` (JavaScript): its diagnostic's fix is
// rewritten as a trailing block when it turns out to be a call's last argument.
Arrow_Block :: struct {
	diag:   int,    // index of its diagnostic
	lo:     u32,    // where the arrow function starts (its parameters)
	brace:  Span,   // the `{`
	close:  Span,   // the `}`
	params: string, // the parameters' text, without parentheses
}

Parser :: struct {
	fn_ret:       string,        // the enclosing function's result annotation, as written
	extra_stmts:  [dynamic]Stmt, // more statements from one foreign statement (`[a, b] = xs`)
	arrow_blocks: map[^Expr]Arrow_Block,
	waitgroups:  map[string]bool, // Go `sync.WaitGroup` names: their calls go, a scope waits instead
	wg_opens:    [dynamic]Wg_Open, // `var wg sync.WaitGroup` scopes awaiting their `wg.Wait()`
	go_stmt:     ^Expr, // a statement `foreign_statement` read whole (`go f(x)`), for the block
	block_depth: int,
	with_closes: [dynamic]With_Close,
	src:   string,
	toks:  [dynamic]Token,
	pos:   int,
	sink:  ^diag.Sink,
	base:  u32,
	attrs: [dynamic]string,
	foreign_braces: int, // `{` opened by a skipped foreign construct, awaiting its `}`
	chain_end:      Span, // the `end` that closed the last `else if` chain
	open_brace_blocks: int, // foreign `{` blocks diagnosed and not yet closed
	next_block_is_clause: bool, // the next block parsed is a handler clause's body
	in_switch:     int,          // parsing a foreign `switch` body: `case`/`default` end a block
	fn_body:       bool,         // the next block parsed is a function's body
	return_diags:  [dynamic]int, // diagnostics (indices) of each foreign `return` met
	return_sites:  [dynamic]Return_Site, // each `return value`, for the function's rewrite
	indent_stops:  [dynamic]int, // Python blocks: a statement indented no deeper than the top ends the block
	extra_items:   [dynamic]Item, // more top-level items from one construct (Jest's `describe`)
	pending_return: int,         // 1 + the diagnostic of a `return` whose value comes next, or 0
	switch_breaks: [dynamic]Span, // `break`s dropped from that body (the rewrite deletes them)
	clause_cut:           bool, // that body was ended by the next clause's header (missing `end`)
	clause_start:         u32,  // where the clause being parsed starts (a one-line clause ends with its line)
	// deferred bodies (register 163): the top-level functions' body ranges, as (first token,
	// `end` token) pairs sorted by the first; set only for the prelude, whose ranges were
	// recorded when its call graph was generated
	lazy_table: []i32,
	lazy_src:   ^Lazy_Src,
}

parse_module :: proc(src: string, sink: ^diag.Sink, file: int, lazy: []i32 = nil) -> Module {
	p := Parser{src = src, sink = sink}
	p.toks = lex(src, sink)
	if len(lazy) > 0 {
		p.lazy_table = lazy
		p.lazy_src = new(Lazy_Src)
		p.lazy_src^ = Lazy_Src{src = src, sink = sink}
	}
	m := Module{file = file, toks_lexed = len(p.toks)}

	for {
		skip_nl(&p)
		if at(&p, .EOF) do break
		before := p.pos
		if item, ok := parse_item(&p); ok do append(&m.items, item)
		for x in p.extra_items do append(&m.items, x)
		clear(&p.extra_items)
		if p.pos == before do advance(&p) // guarantee progress
	}
	m.toks_parsed = len(p.toks)
	m.parsed_items = len(m.items)
	if p.lazy_src != nil do p.lazy_src.toks = p.toks
	return m
}

// ---------------------------------------------------------------- token helpers

@(private)
peek :: proc(p: ^Parser, n := 0) -> Token {
	i := min(p.pos + n, len(p.toks) - 1)
	return p.toks[i]
}
@(private)
at :: proc(p: ^Parser, k: Tok) -> bool {return peek(p).kind == k}
@(private)
advance :: proc(p: ^Parser) -> Token {
	t := peek(p)
	if p.pos < len(p.toks) - 1 do p.pos += 1
	return t
}
@(private)
text :: proc(p: ^Parser, t: Token) -> string {
	return p.src[t.span.lo - p.base:t.span.hi - p.base]
}
@(private)
skip_nl :: proc(p: ^Parser) {
	for at(p, .Newline) do p.pos += 1
}
@(private)
accept :: proc(p: ^Parser, k: Tok) -> bool {
	if at(p, k) {
		advance(p)
		return true
	}
	return false
}
@(private)
expect :: proc(p: ^Parser, k: Tok, ctx: string) -> Token {
	if at(p, k) do return advance(p)
	t := peek(p)
	found := tok_text(t.kind)
	if t.kind == .Ident || t.kind == .Upper do found = fmt.tprintf("`%s`", text(p, t))
	if k == .Ident && t.span.hi > t.span.lo && is_keyword_text(text(p, t)) {
		// `fn handle(...)`: the word is reserved; say so, and move past it as if it were a name
		w := text(p, t)
		d := diag.error(p.sink, "Z0110", t.span, "`%s` is a keyword, so it can't be used as a name here", w)
		diag.with_help(d, "choose another name, such as `%sIt` or `on%s%s`", w, strings.to_upper(w[:1], context.temp_allocator), w[1:])
		return advance(p)
	}
	d := diag.error(p.sink, "Z0110", t.span, "expected %s %s, found %s", tok_text(k), ctx, found)
	if surplus_chain_end(p, d, t) {
		advance(p) // recover: drop the surplus `end`
		if at(p, k) do return advance(p)
	}
	if k == .End {
		diag.with_help(d, "every `fn`, `if`, `match`, `handle`, `do`, `type`, `effect` and `handler` block is closed by `end`")
	}
	if k == .Then && t.kind == .LBrace {
		diag.with_help(d, "Zlang blocks are written `if cond then ... end`, not with braces")
	}
	return Token{kind = k, span = t.span}
}
@(private)
prev_span :: proc(p: ^Parser) -> Span {
	if p.pos == 0 do return peek(p).span
	return p.toks[p.pos - 1].span
}
@(private)
ident_is :: proc(p: ^Parser, t: Token, s: string) -> bool {
	return t.kind == .Ident && text(p, t) == s
}

// ---------------------------------------------------------------- items

@(private)
parse_item :: proc(p: ^Parser) -> (Item, bool) {
	t := peek(p)
	#partial switch t.kind {
	case .Hash:
		if peek(p, 1).kind == .LBracket || (peek(p, 1).kind == .Bang && peek(p, 2).kind == .LBracket) {
			// `#[derive(Debug, Clone)]`, `#![allow(…)]` (Rust): what they ask for is built in
			// (printing, `==`, ordering and copying are derived for every type)
			k := p.pos + 1
			depth := 0
			for k < len(p.toks) && p.toks[k].kind != .EOF {
				if p.toks[k].kind == .LBracket do depth += 1
				if p.toks[k].kind == .RBracket {
					depth -= 1
					if depth == 0 do break
				}
				k += 1
			}
			hi := p.toks[k].span.hi
			if k + 1 < len(p.toks) && p.toks[k + 1].kind == .Newline do hi = p.toks[k + 1].span.hi
			d := diag.error(p.sink, "Z0111", t.span, "Zlang has no attributes like this: printing, `==`, ordering and copying are derived for every type")
			diag.with_fix(d, "remove the attribute", Span{t.span.lo, hi}, "", .Machine)
			for p.pos <= k do advance(p)
			return nil, false
		}
		advance(p)
		name := expect(p, .Ident, "after `#`")
		append(&p.attrs, text(p, name))
		return nil, false
	case .Fn:
		f := parse_fn(p, false)
		return f, f != nil
	case .Type:
		return parse_type_decl(p), true
	case .Effect:
		return parse_effect_decl(p), true
	case .Handler:
		return parse_handler_decl(p), true
	case .Use:
		// Rust's and C#'s `use`/`using` import: Zlang imports modules as values. (`use` inside a
		// function body flattens a callback, spec §2.4.)
		d := diag.error(p.sink, "Z0111", t.span, "modules are imported as values: `name = import(\"path\")`")
		diag.with_help(d, "inside a function body, `use` flattens a callback (`use Async.scope()`); at the top level, import a module with `name = import(\"path\")`")
		if n1 := peek(p, 1); n1.kind == .Ident && (text(p, n1) == "std" || text(p, n1) == "core" || text(p, n1) == "alloc" || text(p, n1) == "System") {
			// `use std::collections::HashMap;` (Rust), `using System.Linq;` (C#): the standard
			// library is Zlang's prelude, always in scope
			k := p.pos
			for k < len(p.toks) && p.toks[k].kind != .Newline && p.toks[k].kind != .EOF do k += 1
			hi := k < len(p.toks) && p.toks[k].kind == .Newline ? p.toks[k].span.hi : p.toks[k - 1].span.hi
			diag.with_fix(d, "remove the import", Span{t.span.lo, hi}, "", .Machine)
			// the line's `::` paths go with it (removed last: `d` points into the list)
			for i := len(p.sink.diags) - 1; i >= 0; i -= 1 {
				x := p.sink.diags[i]
				if x.code == "Z0103" && x.span.lo > t.span.lo && x.span.hi <= hi {
					ordered_remove(&p.sink.diags, i)
					p.sink.error_count -= 1
				}
			}
		}
		skip_line(p)
		return nil, false
	case .Ident:
		if text(p, t) == "test" && peek(p, 1).kind == .LParen {
			return parse_test(p), true
		}
		if text(p, t) == "enum" && peek(p, 1).kind == .Upper {
			return foreign_enum(p), true
		}
		if text(p, t) == "def" && peek(p, 1).kind == .Ident && strings.has_prefix(text(p, peek(p, 1)), "test") && peek(p, 2).kind == .LParen && peek(p, 3).kind == .RParen && peek(p, 4).kind == .Colon && peek(p, 5).kind == .Newline {
			// `def test_divide():` (pytest): a test
			if td := python_test(p); td != nil do return td, true
		}
		if (text(p, t) == "it" || text(p, t) == "test" || text(p, t) == "describe") && peek(p, 1).kind == .LParen && peek(p, 2).kind == .String && peek(p, 3).kind == .Comma {
			// `it("adds", () => { … })` (Jest, Mocha, Vitest)
			if jest_block_ahead(p) do return jest_test(p, ""), true
		}
		if text(p, t) == "export" && peek(p, 1).kind == .Ident && (text(p, peek(p, 1)) == "interface" || text(p, peek(p, 1)) == "function" || text(p, peek(p, 1)) == "const") {
			// TypeScript's `export`: every top-level name of a Zlang module is visible to an
			// importer
			d := diag.error(p.sink, "Z0111", t.span, "Zlang has no `export`: a module's top-level names are what it exports")
			diag.with_fix(d, "remove `export`", Span{t.span.lo, peek(p, 1).span.lo}, "")
			advance(p)
			return parse_item(p)
		}
		{
			// Java/C#: `public class Main {`, `static int f(…) {`, `int main(void) {`
			k := p.pos
			for k < len(p.toks) && p.toks[k].kind == .Ident && is_modifier(text(p, p.toks[k])) do k += 1
			if k + 2 < len(p.toks) && p.toks[k].kind == .Ident && text(p, p.toks[k]) == "class" && p.toks[k + 1].kind == .Upper && p.toks[k + 2].kind == .LBrace && k + 3 < len(p.toks) && p.toks[k + 3].kind == .Newline {
				// a class with methods (a `struct`-like one with fields only is read below)
				q := k + 3
				depth := 1
				has_method := false
				for q < len(p.toks) && depth > 0 {
					if p.toks[q].kind == .LBrace do depth += 1
					if p.toks[q].kind == .RBrace do depth -= 1
					if depth == 1 && p.toks[q].kind == .LParen do has_method = true
					q += 1
				}
				if has_method do return java_static_class(p, p.pos)
			}
			if f := java_method(p); f != nil do return f, true
		}
		if text(p, t) == "impl" && (peek(p, 1).kind == .Upper || peek(p, 1).kind == .Lt) {
			// `impl Reading { fn level(&self) … }` (Rust): functions of the type
			if it, ok := rust_impl(p); ok do return it, true
			return nil, false
		}
		if text(p, t) == "pub" && (peek(p, 1).kind == .Fn || (peek(p, 1).kind == .Ident && (text(p, peek(p, 1)) == "struct" || text(p, peek(p, 1)) == "enum" || text(p, peek(p, 1)) == "const"))) {
			// `pub fn` (Rust): a module's top-level names are what it exports
			d := diag.error(p.sink, "Z0111", t.span, "Zlang has no `pub`: a module's top-level names are what it exports")
			diag.with_fix(d, "remove `pub`", Span{t.span.lo, peek(p, 1).span.lo}, "", .Machine)
			advance(p)
			return parse_item(p)
		}
		if text(p, t) == "main" && peek(p, 1).kind == .LParen && peek(p, 2).kind == .RParen && (peek(p, 3).kind == .Newline || peek(p, 3).kind == .EOF) {
			// `main()` at the end of a script (JavaScript, Python): Zlang calls it itself
			d := diag.error(p.sink, "Z0115", diag.span_join(t.span, peek(p, 2).span), "`main` runs by itself: the call goes")
			hi := peek(p, 3).kind == .Newline ? peek(p, 3).span.hi : peek(p, 2).span.hi
			diag.with_fix(d, "remove the call", Span{t.span.lo, hi}, "", .Machine)
			for _ in 0 ..< 3 do advance(p)
			return nil, false
		}
		if text(p, t) == "class" && peek(p, 1).kind == .Upper && (peek(p, 2).kind == .Colon || peek(p, 2).kind == .LParen) {
			// `class Point:` (Python)
			if it, ok := py_class(p); ok do return it, true
			return nil, false
		}
		if (text(p, t) == "struct" || text(p, t) == "class" || text(p, t) == "record" || text(p, t) == "interface") && peek(p, 1).kind == .Upper && peek(p, 2).kind == .LBrace {
			// Rust's, C's, Swift's `struct Person { name: String }`; TypeScript's
			// `interface Todo { id: number; title: string }`
			kw := advance(p)
			n := advance(p)
			td := new(Type_Decl)
			td.name = text(p, n)
			foreign_struct(p, td, kw.span)
			return td, true
		}
		if text(p, t) == "package" && peek(p, 1).kind == .Ident {
			// Go's `package main`: a Zlang file is its own module
			d := diag.error(p.sink, "Z0111", t.span, "Zlang has no `package` declaration: a file is a module, and `main` is where a program starts")
			lo := t.span.lo
			i := p.pos
			for i < len(p.toks) && p.toks[i].kind != .Newline && p.toks[i].kind != .EOF do i += 1
			hi := i < len(p.toks) ? p.toks[i].span.hi : prev_span(p).hi
			diag.with_fix(d, "remove the line", Span{lo, hi}, "", .Machine)
			skip_line(p)
			return nil, false
		}
		if text(p, t) == "test" && peek(p, 1).kind == .String {
			// `test "name"` (and `test "name" do`): Zlang writes `test("name") do`
			start := advance(p)
			name_tok := advance(p)
			has_do := accept(p, .Do)
			d := diag.error(p.sink, "Z0110", diag.span_join(start.span, name_tok.span), "a test is written `test(\"name\") do ... end`")
			diag.with_fix(d, "write `test(\"…\") do`", diag.Span{start.span.lo, has_do ? prev_span(p).hi : name_tok.span.hi}, fmt.tprintf("test(%s) do", text(p, name_tok)), .Machine)
			body := parse_block(p, {.End})
			e := expect(p, .End, "to close the test")
			td := new(Test_Decl)
			td^ = Test_Decl{name = decode_plain_string(p, name_tok), span = diag.span_join(start.span, e.span), body = body}
			return td, true
		}
		if text(p, t) == "export" && peek(p, 1).kind == .LParen {
			start := advance(p)
			ex := new(Export_Decl)
			arg := parse_expr(p)
			args: [dynamic]^Expr
			#partial switch a in arg.v {
			case Call_E:
				args = a.args
			case:
				append(&args, arg) // `export({ a, b })` parses as a parenthesized record
			}
			{
				for x in args {
					if r, isr := x.v.(Record_E); isr {
						for f in r.fields {
							append(&ex.names, f.name)
							append(&ex.spans, f.span)
						}
					} else if id, isid := x.v.(Ident_E); isid {
						append(&ex.names, id.name)
						append(&ex.spans, x.span)
					} else {
						diag.error(p.sink, "Z0232", x.span, "`export` lists names: `export({ a, b })`")
					}
				}
			}
			ex.span = diag.span_join(start.span, arg.span)
			end_of_stmt(p)
			return ex, true
		}
		if peek(p, 1).kind == .Assign || peek(p, 1).kind == .Colon {
			name := advance(p)
			ann: ^Type_Expr
			if accept(p, .Colon) do ann = parse_type(p)
			expect(p, .Assign, "after the annotated name (`limit: Int = 10`)")
			v := parse_expr(p)
			l := new(Let_S)
			l^ = Let_S{name = text(p, name), name_span = name.span, value = v, ann = ann, kind = .Declare, span = diag.span_join(name.span, v.span)}
			end_of_stmt(p)
			return l, true
		}
	}
	if t.kind == .Upper && peek(p, 1).kind == .Dot && peek(p, 2).kind == .Ident && (peek(p, 3).kind == .Assign || peek(p, 3).kind == .Colon) {
		// `Float.pi = 3.14…`: a constant that belongs to a type, read as `Float.pi`
		owner := advance(p)
		advance(p)
		name := advance(p)
		ann: ^Type_Expr
		if accept(p, .Colon) do ann = parse_type(p)
		expect(p, .Assign, "after the constant's name (`Config.port: Int = 8080`)")
		v := parse_expr(p)
		l := new(Let_S)
		l^ = Let_S{name = fmt.aprintf("%s.%s", text(p, owner), text(p, name)), name_span = diag.span_join(owner.span, name.span), value = v, ann = ann, kind = .Declare, span = diag.span_join(owner.span, v.span)}
		end_of_stmt(p)
		return l, true
	}
	if t.kind == .If && peek(p, 1).kind == .Ident && text(p, peek(p, 1)) == "__name__" {
		// `if __name__ == "__main__":` (Python): `main` is where every program starts
		kw := advance(p)
		d := diag.error(p.sink, "Z0111", kw.span, "Zlang needs no `if __name__ == \"__main__\"`: a program starts at `fn main()`")
		_ = d
		di := len(p.sink.diags) - 1
		for !at(p, .Newline) && !at(p, .EOF) do advance(p) // the header
		outer := line_indent(p, kw)
		hi := prev_span(p).hi
		for {
			// the indented body
			j := p.pos
			for j < len(p.toks) && p.toks[j].kind == .Newline do j += 1
			if j >= len(p.toks) || p.toks[j].kind == .EOF || line_indent(p, p.toks[j]) <= outer do break
			p.pos = j
			for !at(p, .Newline) && !at(p, .EOF) do advance(p)
			hi = prev_span(p).hi
		}
		if at(p, .Newline) do hi = peek(p).span.hi
		diag.with_fix(&p.sink.diags[di], "remove the block", Span{kw.span.lo, hi}, "", .Machine)
		return nil, false
	}
	before_pos, before_kind := p.pos, peek(p).kind
	if foreign_statement(p) {
		return nil, false
	}
	if p.pos != before_pos || peek(p).kind != before_kind {
		return parse_item(p) // the foreign keyword was stripped; parse what follows normally
	}
	e := parse_expr(p)
	if fd, is_mig := migration_decl(p, e); is_mig {
		end_of_stmt(p)
		if fd == nil do return nil, false
		return fd, true
	}
	d := diag.error(p.sink, "Z0115", e.span, "top-level code must be a declaration")
	diag.with_help(d, "put statements inside `fn main() ... end`; top-level bindings must be pure values")
	end_of_stmt(p)
	return nil, false
}

@(private)
doc_before :: proc(p: ^Parser, off: u32) -> string {
	// Collect contiguous `---` lines immediately above the declaration.
	src := p.src
	i := int(off - p.base)
	// move to start of current line
	for i > 0 && src[i - 1] != '\n' do i -= 1
	lines: [dynamic]string
	for i > 0 {
		e := i - 1 // the '\n' ending the previous line
		s := e
		for s > 0 && src[s - 1] != '\n' do s -= 1
		line := strings.trim_space(src[s:e])
		if strings.has_prefix(line, "---") {
			append(&lines, strings.trim_space(line[3:]))
			i = s
		} else do break
	}
	if len(lines) == 0 do return ""
	b := strings.builder_make()
	for j := len(lines) - 1; j >= 0; j -= 1 {
		strings.write_string(&b, lines[j])
		if j > 0 do strings.write_byte(&b, ' ')
	}
	return strings.to_string(b)
}

@(private)
parse_fn :: proc(p: ^Parser, local: bool) -> ^Fn_Decl {
	start := expect(p, .Fn, "")
	f := new(Fn_Decl)
	f.is_local = local
	f.doc = doc_before(p, start.span.lo)
	f.attrs = p.attrs
	p.attrs = {}
	if at(p, .Upper) && peek(p, 1).kind == .Dot {
		f.owner = text(p, advance(p))
		advance(p)
	}
	// component functions may be capitalized (`fn AgentPanel()`, spec §7): capitalization
	// only disambiguates patterns, where functions never appear
	name: Token
	if at(p, .Upper) && peek(p, 1).kind == .LParen do name = advance(p)
	else do name = expect(p, .Ident, "for the function name")
	f.name = text(p, name)
	f.name_span = name.span
	expect(p, .LParen, "after the function name")
	f.params = parse_params(p, .RParen)
	close_paren := expect(p, .RParen, "to close the parameter list")
	python_def :: proc(p: ^Parser, f: ^Fn_Decl, start: Token) -> bool {
		if !(text(p, start) == "def" && at(p, .Colon) && peek(p, 1).kind == .Newline && python_body_ahead(p, start)) do return false
		// `def f(x):`, `def f(x) -> int:` (Python): the body is the lines indented below it,
		// closed with `end`
		colon := advance(p)
		d := diag.error(p.sink, "Z0110", colon.span, "a function body runs until `end`")
		_ = d
		di := len(p.sink.diags) - 1
		fix := diag.Fix{title = "remove `:` and close the body with `end`", applicability = .Machine}
		append(&fix.edits, diag.Edit{colon.span, ""})
		p.fn_body = true
		sites_before := len(p.return_sites)
		body, close := python_block(p, line_indent(p, start), indent_text(p, start))
		f.body = body
		early_returns(p, f, sites_before)
		append(&fix.edits, close)
		append(&p.sink.diags[di].fixes, fix)
		f.span = diag.span_join(start.span, prev_span(p))
		return true
	}
	if python_def(p, f, start) do return f
	if at(p, .LParen) && peek(p).span.lo > close_paren.span.hi && go_results_ahead(p) {
		// `(Person, error)` (Go): one result; failure is raised, not returned
		open := advance(p)
		types := make([dynamic]^Type_Expr, context.temp_allocator)
		has_error := false
		for !at(p, .RParen) && !at(p, .EOF) && !at(p, .Newline) {
			if at(p, .Ident) && text(p, peek(p)) == "error" {
				advance(p)
				has_error = true
			} else {
				append(&types, parse_type(p))
			}
			if !accept(p, .Comma) do break
		}
		rp := expect(p, .RParen, "to close the result types")
		d := diag.error(p.sink, "Z0110", diag.span_join(open.span, rp.span), "a Zlang function returns one value%s", has_error ? "; an error is raised with `fail(…)`, not returned" : ": return a tuple `(a, b)` or a record")
		if has_error {
			diag.with_help(d, "write `-> T` and raise failures with `fail(MyError(…))`: the caller's `x = f()` gets the value, and the failure goes to the nearest `handle … with fn Fail.raise(e) … end` (or out of `main`), so `if err != nil` disappears")
		}
		if len(types) == 1 do f.ret_ann = types[0]
	} else if (at(p, .Ident) || at(p, .Upper)) && peek(p).span.lo > close_paren.span.hi && peek(p, 1).kind == .LBrace {
		// `func f(a int) int {` (Go): the result type follows `->`
		ty := advance(p)
		mapped := foreign_prim(text(p, ty))
		d := diag.error(p.sink, "Z0110", ty.span, "a function's result type follows `->`: `-> %s`", mapped)
		diag.with_fix(d, fmt.tprintf("write `-> %s`", mapped), ty.span, fmt.tprintf("-> %s", mapped), .Machine)
		te := new(Type_Expr)
		te^ = Type_Expr{span = ty.span, v = Named_T{name = mapped}}
		f.ret_ann = te
	} else if at(p, .Colon) {
		// `fn f(): Board` (TypeScript, Kotlin): the result type follows `->`
		colon := advance(p)
		d := diag.error(p.sink, "Z0110", colon.span, "a function's result type follows `->`")
		diag.with_fix(d, "write ` ->`", Span{close_paren.span.hi, colon.span.hi}, " ->", .Machine)
		f.ret_ann = parse_type(p)
		if accept(p, .Bang) do f.eff_ann = parse_row(p)
	} else if accept(p, .Arrow) {
		f.ret_ann = parse_type(p)
		if accept(p, .Bang) do f.eff_ann = parse_row(p)
		if python_def(p, f, start) do return f
	} else if at(p, .Bang) && peek(p, 1).kind == .LBrace {
		// `fn transfer(a, b) ! {Ledger, Fail<E>}`: the effects alone, the result inferred
		advance(p)
		f.eff_ann = parse_row(p)
	}
	stray_do(p, "a function")
	saved_ret := p.fn_ret
	p.fn_ret = f.ret_ann != nil ? p.src[f.ret_ann.span.lo - p.base:f.ret_ann.span.hi - p.base] : ""
	defer p.fn_ret = saved_ret
	brace_body := at(p, .LBrace) && (peek(p, 1).kind == .Newline || peek(p, 1).kind == .EOF)
	open_brace: Token
	brace_diag := -1
	if brace_body {
		// `fn f() {` … `}`: the body runs until `end`
		open_brace = advance(p)
		d := diag.error(p.sink, "Z0112", open_brace.span, "a function body runs until `end`, not between braces")
		_ = d
		brace_diag = len(p.sink.diags) - 1
	}
	body_lo := p.pos
	if p.lazy_src != nil && p.block_depth == 0 && !brace_body {
		// a prelude function: its body is parsed when the program reaches it (ensure_body)
		if hi, ok := lazy_lookup(p.lazy_table, body_lo); ok && hi < len(p.toks) && p.toks[hi].kind == .End {
			f.lazy, f.lazy_lo, f.lazy_hi = p.lazy_src, i32(body_lo), i32(hi)
			p.pos = hi
			end_tok := advance(p)
			f.span = diag.span_join(start.span, end_tok.span)
			return f
		}
	}
	p.fn_body = true
	sites_before := len(p.return_sites)
	f.body = parse_block(p, brace_body ? {.End, .RBrace} : {.End})
	early_returns(p, f, sites_before)
	end_tok: Token
	if !brace_body && at(p, .End) do f.lazy_lo, f.lazy_hi = i32(body_lo), i32(p.pos)
	if brace_body && at(p, .RBrace) {
		end_tok = advance(p)
		lo := open_brace.span.lo
		for lo > p.base && p.src[lo - p.base - 1] == ' ' do lo -= 1
		fix := diag.Fix{title = "remove `{` and close the body with `end`", applicability = .Machine}
		append(&fix.edits, diag.Edit{Span{lo, open_brace.span.hi}, ""})
		append(&fix.edits, diag.Edit{end_tok.span, "end"})
		append(&p.sink.diags[brace_diag].fixes, fix)
	} else {
		end_tok = expect(p, .End, "to close the `fn`")
	}
	f.span = diag.span_join(start.span, end_tok.span)
	return f
}

@(private)
parse_params :: proc(p: ^Parser, close: Tok) -> [dynamic]Param {
	ps: [dynamic]Param
	prev_param_hi: u32
	skip_nl(p)
	for !at(p, close) && !at(p, .EOF) {
		if p.block_depth > 0 || close == .Pipe {
			#partial switch p.toks[p.pos].kind {
			case .Type, .Effect, .Handler: p.toks[p.pos].kind = .Ident
			}
		}
		t := peek(p)
		if close == .RParen && java_param_ahead(p) {
			// `String s`, `int n`, `List<String> xs`, `String[] args` (Java, C#, C): the name, then
			// its type: `s: String`
			ty_lo := t.span.lo
			te := parse_type(p)
			name := expect(p, .Ident, "for the parameter name")
			ty_src := p.src[ty_lo - p.base:te.span.hi - p.base]
			d := diag.error(p.sink, "Z0110", Span{ty_lo, name.span.hi}, "a parameter is written `%s: %s`", text(p, name), ty_src)
			diag.with_fix(d, "write `name: Type`", Span{ty_lo, name.span.hi}, fmt.tprintf("%s: %s", text(p, name), ty_src), .Machine)
			append(&ps, Param{name = text(p, name), span = name.span, ann = te})
			prev_param_hi = name.span.hi
			skip_nl(p)
			if !accept(p, .Comma) do break
			skip_nl(p)
			continue
		}
		if t.kind == .Amp && (peek(p, 1).kind == .Ident) {
			// `&self`, `&mut self` (Rust): a method takes the value; one that changes it in
			// place returns the new value instead (Z0133)
			amp := advance(p)
			mutable := at(p, .Ident) && text(p, peek(p)) == "mut" && peek(p, 1).kind == .Ident
			hi := peek(p).span.lo
			if mutable {
				advance(p)
				hi = peek(p).span.lo
			}
			if mutable {
				e := diag.error(p.sink, "Z0133", Span{amp.span.lo, peek(p).span.hi}, "`&mut %s` changes the value in place, but Zlang values don't change", text(p, peek(p)))
				diag.with_help(e, "return the new value, `{{ ...self, f: … }}`, and have the caller keep it: `x = x.m(…)`")
			} else {
				d := diag.error(p.sink, "Z0110", amp.span, "a parameter is the value itself: `%s`", text(p, peek(p)))
				diag.with_fix(d, "remove `&`", Span{amp.span.lo, hi}, "", .Machine)
			}
			continue
		}
		if t.kind != .Ident {
			d := diag.error(p.sink, "Z0110", t.span, "expected a parameter name, found %s", tok_text(t.kind))
			if t.kind == .Upper do diag.with_help(d, "parameter names are lowercase; capitalized names are types and constructors")
			advance(p)
			continue
		}
		advance(p)
		pr := Param{name = text(p, t), span = t.span}
		if accept(p, .Colon) {
			pr.ann = parse_type(p)
		} else if close == .RParen && (at(p, .Ident) || at(p, .Upper) || at(p, .Star) || (at(p, .LBracket) && peek(p, 1).kind == .RBracket) || (at(p, .Lt) && peek(p, 1).kind == .Minus)) {
			// `line string`, `jobs <-chan int`, `wg *sync.WaitGroup` (Go): Zlang annotates
			// `line: String` (the type's own spelling is fixed where it is read)
			ty := peek(p)
			if (ty.kind == .Star && peek(p, 1).kind == .Ident && text(p, peek(p, 1)) == "sync" && peek(p, 3).kind == .Upper && text(p, peek(p, 3)) == "WaitGroup") || (ty.kind == .Ident && text(p, ty) == "sync" && peek(p, 2).kind == .Upper && text(p, peek(p, 2)) == "WaitGroup") {
				// `wg *sync.WaitGroup` (Go): the scope the fiber runs in counts it, so the
				// parameter (and the caller's `&wg`) goes
				p.waitgroups[pr.name] = true
				for !at(p, .Comma) && !at(p, close) && !at(p, .EOF) do advance(p)
				lo := t.span.lo
				hi := prev_span(p).hi
				if len(ps) > 0 {
					// `, wg *sync.WaitGroup`: from the end of the previous parameter
					lo = prev_param_hi
				} else if at(p, .Comma) {
					hi = peek(p, 1).span.lo
				}
				d := diag.error(p.sink, "Z0111", t.span, "Zlang has no `WaitGroup`: the scope a fiber runs in waits for it")
				diag.with_fix(d, "remove the parameter", Span{lo, hi}, "", .Machine)
				skip_nl(p)
				if !accept(p, .Comma) do break
				skip_nl(p)
				continue
			}
			d := diag.error(p.sink, "Z0110", ty.span, "a parameter's type follows a colon: `%s: …`", pr.name)
			diag.with_fix(d, "write `:`", Span{t.span.hi, ty.span.lo}, ": ", .Machine)
			pr.ann = parse_type(p)
		}
		append(&ps, pr)
		prev_param_hi = prev_span(p).hi
		skip_nl(p)
		if !accept(p, .Comma) do break
		skip_nl(p)
	}
	return ps
}

@(private)
parse_test :: proc(p: ^Parser) -> ^Test_Decl {
	start := advance(p) // `test`
	expect(p, .LParen, "after `test`")
	name_tok := expect(p, .String, "for the test name")
	expect(p, .RParen, "after the test name")
	expect(p, .Do, "to start the test body")
	body := parse_block(p, {.End})
	e := expect(p, .End, "to close the test")
	t := new(Test_Decl)
	t^ = Test_Decl{name = decode_plain_string(p, name_tok), span = diag.span_join(start.span, e.span), body = body}
	return t
}

@(private)
parse_type_decl :: proc(p: ^Parser) -> ^Type_Decl {
	start := advance(p)
	td := new(Type_Decl)
	td.doc = doc_before(p, start.span.lo)
	name, nm := decl_name(p, "type", "types")
	td.name = nm
	if at(p, .Ident) && (text(p, peek(p)) == "struct" || text(p, peek(p)) == "interface") && peek(p, 1).kind == .LBrace {
		// Go's `type Person struct { Name string }`
		advance(p)
		foreign_struct(p, td, start.span)
		return td
	}
	if accept(p, .Lt) {
		for !at(p, .Gt) && !at(p, .EOF) {
			t := advance(p)
			append(&td.params, text(p, t))
			if !accept(p, .Comma) do break
		}
		expect(p, .Gt, "to close the type parameters")
	}
	if accept(p, .Assign) {
		if at(p, .Ident) && text(p, peek(p)) == "distinct" {
			// `type UserId = distinct Int`: a nominal wrapper, built with UserId(5), unwrapped by matching
			advance(p)
			td.is_distinct = true
			cd := Ctor_Decl{name = td.name, span = name.span}
			append(&cd.fields, parse_type(p))
			append(&cd.names, "")
			append(&td.ctors, cd)
		} else {
			td.alias = parse_type(p)
			// `type Todo = { id: Int, done: Bool = false }` is the record declaration written on
			// one line: the same type as the block form, defaults included
			if rt, is_rec := td.alias.v.(Record_T); is_rec && len(td.params) == 0 {
				for f in rt.fields do append(&td.fields, f)
				td.is_record = true
				td.alias = nil
			}
		}
		td.span = diag.span_join(start.span, prev_span(p))
		return td
	}
	for {
		skip_nl(p)
		// a field may be named like a keyword (`end: Int`): a following `:` decides
		keyword_field := peek(p, 1).kind == .Colon && peek(p).kind != .Ident && peek(p).kind != .Upper && is_keyword_text(text(p, peek(p)))
		if (at(p, .End) && !keyword_field) || at(p, .EOF) do break
		t := peek(p)
		if t.kind == .Upper {
			advance(p)
			c := Ctor_Decl{name = text(p, t), span = t.span}
			if accept(p, .LParen) {
				for !at(p, .RParen) && !at(p, .EOF) {
					fname := ""
					if at(p, .Ident) && peek(p, 1).kind == .Colon {
						fname = text(p, advance(p))
						advance(p)
					}
					append(&c.fields, parse_type(p))
					append(&c.names, fname)
					if !accept(p, .Comma) do break
				}
				expect(p, .RParen, "to close the constructor fields")
			}
			append(&td.ctors, c)
		} else if t.kind == .Fn && !keyword_field {
			// an ability's method signature: `fn area(self) -> Float` (no body)
			advance(p)
			name := expect(p, .Ident, "for the method name")
			sig := Ability_Sig{name = text(p, name), span = name.span}
			expect(p, .LParen, "after the method name")
			sig.params = parse_params(p, .RParen)
			expect(p, .RParen, "to close the parameters")
			if accept(p, .Arrow) {
				sig.ret = parse_type(p)
				if accept(p, .Bang) do sig.eff = parse_row(p)
			}
			if len(sig.params) == 0 || sig.params[0].name != "self" {
				d := diag.error(p.sink, "Z0437", name.span, "an ability method takes `self` first: `fn %s(self, ...)`", sig.name)
				_ = d
			}
			append(&td.sigs, sig)
		} else if (t.kind == .Ident || keyword_field) && peek(p, 1).kind == .Colon {
			advance(p)
			advance(p)
			f := Field_T{name = text(p, t), ty = parse_type(p), span = t.span, doc = doc_before(p, t.span.lo)}
			if accept(p, .Assign) do f.default = parse_expr(p)
			append(&td.fields, f)
			td.is_record = true
		} else {
			d := diag.error(p.sink, "Z0110", t.span, "expected a constructor (`Name(...)`) or a field (`name: Type`) in type declaration")
			diag.with_help(d, "variants: `type Shape Circle(Float) Square(Float) end`; records: `type User name: String age: Int end`")
			for !at(p, .Newline) && !at(p, .EOF) do advance(p)
		}
	}
	e := expect(p, .End, "to close the `type`")
	td.span = diag.span_join(start.span, e.span)
	if td.is_record && len(td.ctors) > 0 {
		diag.error(p.sink, "Z0117", td.span, "a type is either a record (fields) or a variant (constructors), not both")
	}
	if len(td.sigs) > 0 && (td.is_record || len(td.ctors) > 0) {
		diag.error(p.sink, "Z0117", td.span, "an ability (method signatures) has no fields or constructors; implement it with `fn T.method(self, ...)` on each type")
	}
	return td
}

@(private)
parse_effect_decl :: proc(p: ^Parser) -> ^Effect_Decl {
	start := advance(p)
	ed := new(Effect_Decl)
	ed.doc = doc_before(p, start.span.lo)
	_, nm := decl_name(p, "effect", "effects")
	ed.name = nm
	if accept(p, .Lt) {
		for !at(p, .Gt) && !at(p, .EOF) {
			t := advance(p)
			append(&ed.params, text(p, t))
			if !accept(p, .Comma) do break
		}
		expect(p, .Gt, "to close the effect parameters")
	}
	for {
		skip_nl(p)
		if at(p, .End) || at(p, .EOF) do break
		t := expect(p, .Ident, "for an operation name")
		op := Op_Decl{name = text(p, t), span = t.span}
		expect(p, .LParen, "after the operation name")
		op.params = parse_params(p, .RParen)
		expect(p, .RParen, "to close the operation parameters")
		if accept(p, .Arrow) do op.ret = parse_type(p)
		append(&ed.ops, op)
		if !at(p, .Newline) && !at(p, .End) {
			for !at(p, .Newline) && !at(p, .EOF) do advance(p)
		}
	}
	e := expect(p, .End, "to close the `effect`")
	ed.span = diag.span_join(start.span, e.span)
	return ed
}

@(private)
parse_handler_decl :: proc(p: ^Parser) -> ^Handler_Decl {
	start := advance(p)
	hd := new(Handler_Decl)
	hd.doc = doc_before(p, start.span.lo)
	name, nm := decl_name(p, "handler", "handlers")
	hd.name = nm
	if accept(p, .LParen) {
		hd.params = parse_params(p, .RParen)
		expect(p, .RParen, "to close the handler parameters")
	}
	if at(p, .Ident) && text(p, peek(p)) == "for" {
		// `handler MemStore for Store` (Rust's `impl … for`): Zlang writes `handler MemStore: Store`
		f := advance(p)
		d := diag.error(p.sink, "Z0110", f.span, "a handler names its effect after a colon: `handler %s: Effect`", hd.name)
		diag.with_fix(d, "write `:`", diag.Span{name.span.hi, f.span.hi}, ":", .Machine)
	} else {
		expect(p, .Colon, "followed by the effect this handler implements (`handler Name: Effect`)")
	}
	hd.effect = parse_type(p)
	eff_name := ""
	if n, ok := hd.effect.v.(Named_T); ok {
		eff_name = n.name
	} else {
		diag.error(p.sink, "Z0110", hd.effect.span, "a handler implements an effect, named with a capital: `handler %s: Store`", hd.name)
		te := new(Type_Expr)
		te^ = Type_Expr{span = hd.effect.span, v = Named_T{name = "?"}}
		hd.effect = te
	}
	// initialization: statements before the first clause
	init := Block_E{}
	init_start := peek(p).span
	for {
		skip_nl(p)
		if at(p, .End) || at(p, .EOF) || at(p, .Fn) do break
		before := p.pos
		st := parse_stmt(p)
		if st != nil do append(&init.stmts, st)
		if p.pos == before do advance(p)
		if l, isl := st.(^Let_S); isl {
			is_param := false
			for prm in hd.params do if prm.name == l.name do is_param = true
			if !is_param && !slice.contains(hd.init_names[:], l.name) && l.name != "_" do append(&hd.init_names, l.name)
		}
	}
	if len(init.stmts) > 0 {
		rec := Record_E{}
		for name in hd.init_names {
			ref := new_expr(init_start, Ident_E{name = name})
			append(&rec.fields, Field_Init{name = name, span = init_start, value = ref})
		}
		append(&init.stmts, new_expr(prev_span(p), rec))
		hd.init_expr = new_expr(diag.span_join(init_start, prev_span(p)), init)
	}
	for {
		skip_nl(p)
		if at(p, .End) || at(p, .EOF) do break
		if !at(p, .Fn) {
			d := diag.error(p.sink, "Z0110", peek(p).span, "expected `fn op(...) ... end` clause in handler")
			diag.with_help(d, "a handler body is a list of operation implementations")
			for !at(p, .Newline) && !at(p, .EOF) do advance(p)
			continue
		}
		c := parse_clause(p, eff_name)
		append(&hd.clauses, c)
	}
	e := expect(p, .End, "to close the `handler`")
	hd.span = diag.span_join(start.span, e.span)
	return hd
}

// Parses `fn op(params) [with resume] body end` (named handler) or
// `fn Effect.op(params) [with resume] body end` / `fn value(x) body end` (inline).
@(private)
parse_clause :: proc(p: ^Parser, default_effect: string) -> ^Clause {
	start := advance(p) // fn
	c := new(Clause)
	c.effect = default_effect
	if at(p, .Ident) && peek(p, 1).kind == .Dot && peek(p, 2).kind == .Upper && peek(p, 3).kind == .Dot {
		// `fn net.Log.line(t)`: an effect of an imported module
		a := advance(p)
		advance(p)
		c.effect = fmt.aprintf("%s.%s", text(p, a), text(p, advance(p)))
		advance(p)
	} else if at(p, .Upper) && peek(p, 1).kind == .Dot {
		c.effect = text(p, advance(p))
		advance(p)
	}
	name := expect(p, .Ident, "for the operation name")
	c.op = text(p, name)
	if c.op == "value" && c.effect == default_effect && default_effect == "" {
		c.effect = ""
	}
	expect(p, .LParen, "after the operation name")
	// clause parameters are patterns, optionally annotated: `e`, `NotFound(id)`, `e: PgError`
	skip_nl(p)
	for !at(p, .RParen) && !at(p, .EOF) {
		pat := parse_pattern(p)
		pr := Param{span = pat.span}
		if b, isb := pat.v.(Bind_P); isb do pr.name = b.name
		else do pr.name = fmt.aprintf("$cp%d", len(c.params))
		if accept(p, .Colon) do pr.ann = parse_type(p)
		append(&c.params, pr)
		append(&c.pats, pat)
		skip_nl(p)
		if !accept(p, .Comma) do break
		skip_nl(p)
	}
	expect(p, .RParen, "to close the clause parameters")
	if accept(p, .With) {
		r := expect(p, .Ident, "for the continuation name (conventionally `resume`)")
		c.resume = text(p, r)
	}
	stray_do(p, "a handler clause")
	p.next_block_is_clause = true
	saved_start := p.clause_start
	p.clause_start = start.span.lo
	c.body = parse_block(p, {.End})
	defer p.clause_start = saved_start
	if c.resume != "" && only_called(c.body, c.resume) {
		// resume or finalize (Koka's rule): a continuation that can't outlive its clause and
		// was never resumed when the clause ends is dropped, so the cleanups (`ensure`) of the
		// code it captured run then. `cont_finalize` does nothing once it has been resumed.
		sp := c.body.span
		fc := Call_E{callee = new_expr(sp, Ident_E{name = "cont_finalize"})}
		append(&fc.args, new_expr(sp, Ident_E{name = c.resume}))
		fin := new_expr(sp, fc)
		call := Call_E{callee = new_expr(sp, Ident_E{name = "ensure"})}
		append(&call.args, new_expr(sp, Lambda_E{body = fin, closer = true}), new_expr(sp, Lambda_E{body = c.body, is_block = true, once = true}))
		c.body = new_expr(sp, call)
	} else if c.resume != "" {
		// the continuation may outlive the clause (stored, passed on): if it hasn't been
		// resumed when the clause ends, it is registered, and the cleanups of the code it
		// captured run when the program ends unless something resumes it first (register 147)
		sp := c.body.span
		fc := Call_E{callee = new_expr(sp, Ident_E{name = "cont_escaped"})}
		append(&fc.args, new_expr(sp, Ident_E{name = c.resume}))
		call := Call_E{callee = new_expr(sp, Ident_E{name = "ensure"})}
		append(&call.args, new_expr(sp, Lambda_E{body = new_expr(sp, fc), closer = true}), new_expr(sp, Lambda_E{body = c.body, is_block = true, once = true}))
		c.body = new_expr(sp, call)
	}
	// a one-line clause followed by an `end` left of the clause's `fn`: that `end` closes the
	// `handle`, so the clause itself is missing one (layout only guides the diagnosis)
	if !p.clause_cut && at(p, .End) && same_line(p, start.span.lo, c.body.span.lo) && column(p, peek(p).span.lo) < column(p, start.span.lo) {
		// a clause on one line needs no `end` (like a `match` arm); one that runs onto more
		// lines does, and that is what is missing here
		missing_clause_end(p, "the `end` below closes the `handle`")
	}
	if p.clause_cut {
		// recovered: the next clause started before this one's `end` (reported already)
		p.clause_cut = false
		c.span = diag.span_join(start.span, c.body.span)
		return c
	}
	e := expect(p, .End, "to close the clause")
	c.span = diag.span_join(start.span, e.span)
	return c
}

// `Reload.migrate(Settings) do |old| ... end` (spec §11.4): how live values of an older
// `Settings` become new ones on reload. Becomes the function `Settings.$migrate(old)`, whose
// parameter type the checker infers structurally (the old declaration is not needed).
@(private)
migration_decl :: proc(p: ^Parser, e: ^Expr) -> (^Fn_Decl, bool) {
	call, isc := e.v.(Call_E)
	if !isc do return nil, false
	fe, isf := call.callee.v.(Field_E)
	if !isf || fe.name != "migrate" do return nil, false
	obj, iso := fe.object.v.(Ident_E)
	if !iso || obj.name != "Reload" do return nil, false
	bad :: proc(p: ^Parser, e: ^Expr) -> (^Fn_Decl, bool) {
		d := diag.error(p.sink, "Z0125", e.span, "a migration names a record type and takes a block with the old value, or names an old constructor and takes its fields")
		diag.with_help(d, "write `Reload.migrate(Settings) do |old| { ...old, animations: true } end`, or `Reload.migrate(Shape.Square) do |side| Rect(side, side) end`")
		return nil, true
	}
	if len(call.args) != 2 do return bad(p, e)
	lam, isl := call.args[1].v.(Lambda_E)
	if !isl do return bad(p, e)
	type_name, ctor := "", ""
	#partial switch t in call.args[0].v {
	case Ident_E:
		type_name = t.name
		if dot := strings.index_byte(t.name, '.'); dot > 0 do type_name, ctor = t.name[:dot], t.name[dot + 1:]
	case Field_E:
		if o, iso2 := t.object.v.(Ident_E); iso2 do type_name, ctor = o.name, t.name
	}
	upper :: proc(s: string) -> bool {return len(s) > 0 && s[0] >= 'A' && s[0] <= 'Z'}
	if !upper(type_name) || (ctor != "" && !upper(ctor)) || (ctor == "" && len(lam.params) != 1) {
		return bad(p, e)
	}
	fd := new(Fn_Decl)
	// `Reload.migrate(Shape.Square) do |side| Rect(side, side) end`: live values of an older
	// constructor (removed, or with other fields) become new ones; the block takes the old
	// constructor's fields, so the new code never needs its declaration (register 145)
	name := ctor == "" ? "$migrate" : fmt.aprintf("$migrate$%s", ctor)
	fd^ = Fn_Decl{name = name, owner = type_name, span = e.span, name_span = call.args[0].span, body = lam.body}
	for lp in lam.params do append(&fd.params, Param{name = lp.name, span = lp.span, ann = lp.ann})
	ret := new(Type_Expr)
	ret^ = Type_Expr{span = call.args[0].span, v = Named_T{name = type_name}}
	fd.ret_ann = ret
	fd.eff_ann = new(Row_T) // migrations are pure
	return fd, true
}

// `fn f(x) do` (Ruby/Elixir habit): the body follows the header directly.
@(private)
stray_do :: proc(p: ^Parser, what: string) {
	if !at(p, .Do) || peek(p, 1).kind != .Newline do return
	t := advance(p)
	lo := t.span.lo
	for lo > p.base && p.src[lo - p.base - 1] == ' ' do lo -= 1
	d := diag.error(p.sink, "Z0124", t.span, "`do` does not belong here: the body of %s follows its header directly", what)
	diag.with_help(d, "`do` starts a block passed to a call (`xs.each do |x| ... end`); write `fn f(x)` then the body")
	diag.with_fix(d, "remove `do`", Span{lo, t.span.hi}, "")
}

@(private)
missing_clause_end :: proc(p: ^Parser, why: string) {
	p.clause_cut = true
	i := p.pos - 1
	for i > 0 && p.toks[i].kind == .Newline do i -= 1
	at_ := p.toks[max(i, 0)].span.hi
	// `fn Fail.raise(e) "failed"`: a clause on one line is complete without `end` (register 136)
	if same_line(p, p.clause_start, at_) do return
	d := diag.error(p.sink, "Z0123", Span{at_, at_}, "this handler clause is missing its `end` (%s)", why)
	diag.with_help(d, "a clause whose body runs onto more lines is closed by `end` (a one-line clause needs none: `fn Fail.raise(e) \"failed\"`)")
	diag.with_fix(d, "add `end`", Span{at_, at_}, " end")
}

@(private)
column :: proc(p: ^Parser, off: u32) -> int {
	o := int(off - p.base)
	c := 0
	for o - c - 1 >= 0 && o - c - 1 < len(p.src) && p.src[o - c - 1] != '\n' do c += 1
	return c
}

@(private)
same_line :: proc(p: ^Parser, a, b: u32) -> bool {
	lo, hi := int(min(a, b) - p.base), int(max(a, b) - p.base)
	if hi > len(p.src) do return false
	return !strings.contains(p.src[lo:hi], "\n")
}

// ---------------------------------------------------------------- foreign idioms

// Recognizes constructs from other languages at statement start and explains the Zlang
// idiom. Returns true if it consumed the statement (after reporting).
@(private)
foreign_statement :: proc(p: ^Parser) -> bool {
	t := peek(p)
	if (t.kind == .LBracket || t.kind == .LBrace) && destructuring(p) do return true
	if typed_local(p) do return false // re-read as `name: Type = value`
	if t.kind == .LBrace && (peek(p, 1).kind == .Newline || peek(p, 1).kind == .EOF) {
		// `{` ending a line opens a foreign block; any other `{` starts a record literal.
		// Its body already continues until `end`, so deleting the `{` is exact (the matching
		// `}` becomes `end`).
		d := diag.error(p.sink, "Z0112", t.span, "Zlang has no brace blocks")
		// delete the brace and the space before it
		lo := t.span.lo
		for lo > p.base && p.src[lo - p.base - 1] == ' ' do lo -= 1
		diag.with_fix(d, "remove `{` (the block runs until `end`)", Span{lo, t.span.hi}, "")
		p.open_brace_blocks += 1
		diag.with_help(d, "blocks run until `end`: `if c then ... end`, `fn f() ... end`, `xs.each do |x| ... end`")
		skip_line(p)
		return true
	}
	if t.kind == .RBrace {
		if p.foreign_braces > 0 {
			// closes a foreign construct we already reported and skipped
			p.foreign_braces -= 1
			advance(p)
			return true
		}
		d := diag.error(p.sink, "Z0112", t.span, "unexpected `}`: Zlang blocks are closed with `end`")
		// exact when it closes a brace block whose `{` we diagnosed
		diag.with_fix(d, "use `end`", t.span, "end", p.open_brace_blocks > 0 ? .Machine : .Review)
		if p.open_brace_blocks > 0 do p.open_brace_blocks -= 1
		p.toks[p.pos].kind = .End // recover as if `end` had been written
		return false
	}
	if t.kind == .With {
		// `with open(path) as f:` (Python): a resource is closed when its owner's scope ends,
		// so the header is a binding, `f = open(path)`, and the body goes on in this block
		depth := 0
		as_at := -1
		for k := p.pos + 1; k < len(p.toks) && p.toks[k].kind != .Newline && p.toks[k].kind != .EOF; k += 1 {
			#partial switch p.toks[k].kind {
			case .LParen, .LBracket, .LBrace: depth += 1
			case .RParen, .RBracket, .RBrace: depth -= 1
			case .Ident:
				if depth == 0 && text(p, p.toks[k]) == "as" && k > p.pos + 1 {
					as_at = k
				}
			}
			if as_at >= 0 do break
		}
		if as_at < 0 || as_at + 2 >= len(p.toks) || p.toks[as_at + 1].kind != .Ident || p.toks[as_at + 2].kind != .Colon do return false
		if k3 := p.toks[as_at + 3].kind; k3 != .Newline && k3 != .EOF do return false
		name := p.toks[as_at + 1]
		value_lo := p.toks[p.pos + 1].span.lo
		value_hi := p.toks[as_at - 1].span.hi
		d := diag.error(p.sink, "Z0111", t.span, "Zlang has no `with` block: a resource is closed when the scope that owns it ends")
		diag.with_help(d, "bind it, `%s = …`, and use it in the same block; reading a whole file is `Fs.read(path)`", text(p, name))
		f := diag.Fix{title = fmt.tprintf("write `%s = …`", text(p, name)), applicability = .Machine}
		append(&f.edits, diag.Edit{Span{t.span.lo, value_lo}, fmt.tprintf("%s = ", text(p, name))}, diag.Edit{Span{value_hi, p.toks[as_at + 2].span.hi}, ""})
		append(&d.fixes, f)
		d = &p.sink.diags[len(p.sink.diags) - 1]
		// Python closes the resource where the body ends: so does `name.close()` there (the
		// body's lines are the ones indented deeper than the header)
		header_indent := line_indent(p, t)
		k := as_at + 3
		for k < len(p.toks) && p.toks[k].kind == .Newline do k += 1
		last := -1
		for k < len(p.toks) && p.toks[k].kind != .EOF {
			if p.toks[k].kind != .Newline && line_indent(p, p.toks[k]) <= header_indent && (k == 0 || p.toks[k - 1].kind == .Newline) do break
			if p.toks[k].kind != .Newline do last = k
			k += 1
		}
		if last >= 0 {
			body_indent := indent_text(p, p.toks[first_body_tok(p, as_at + 3)])
			if k < len(p.toks) && p.toks[k].kind != .EOF {
				// at the start of the line after the body: after any `end` a nested Python block
				// gets there (`zl fix` applies that edit and this one in separate passes)
				ls := int(p.toks[k].span.lo - p.base)
				for ls > 0 && p.src[ls - 1] != '\n' do ls -= 1
				append(&f.edits, diag.Edit{Span{u32(ls) + p.base, u32(ls) + p.base}, fmt.tprintf("%s%s.close()\n", body_indent, text(p, name))})
			} else {
				eol := int(p.toks[last].span.hi - p.base)
				for eol < len(p.src) && p.src[eol] != '\n' do eol += 1
				append(&f.edits, diag.Edit{Span{u32(eol) + p.base, u32(eol) + p.base}, fmt.tprintf("\n%s%s.close()", body_indent, text(p, name))})
			}
			d.fixes[len(d.fixes) - 1] = f
			at := k < len(p.toks) ? p.toks[k].span.lo : max(u32)
			append(&p.with_closes, With_Close{at = at, name = text(p, name), span = name.span, depth = p.block_depth})
		}
		// re-read as `name = value`
		eq := Token{kind = .Assign, span = t.span}
		p.toks[p.pos] = name
		ordered_remove(&p.toks, as_at + 2)
		ordered_remove(&p.toks, as_at + 1)
		ordered_remove(&p.toks, as_at)
		inject_at(&p.toks, p.pos + 1, eq)
		return false
	}
	if t.kind != .Ident do return false
	w := text(p, t)
	n1 := peek(p, 1)
	switch w {
	case "let", "var", "const", "local", "val", "mut", "auto":
		if n1.kind == .Ident || n1.kind == .LBrace || n1.kind == .LBracket {
			d := diag.error(p.sink, "Z0111", t.span, "Zlang has no `%s`: `name = value` declares a variable (or reassigns it if it already exists)", w)
			diag.with_fix(d, fmt.tprintf("remove `%s`", w), Span{t.span.lo, n1.span.lo}, "")
			advance(p)
			return false // continue parsing the binding normally
		}
	case "function", "def", "func", "fun", "proc", "function*":
		if n1.kind == .Ident {
			d := diag.error(p.sink, "Z0111", t.span, "functions are declared with `fn`, not `%s`", w)
			diag.with_fix(d, "use `fn`", t.span, "fn")
			p.toks[p.pos].kind = .Fn
			return false
		}
	case "continue", "break":
		// a bare `continue` (every C-family language, Python): Zlang's are calls of the loop's
		// effects, `continue()`
		if n1.kind == .Newline || n1.kind == .EOF || n1.kind == .End || n1.kind == .RBrace || n1.kind == .Else {
			d := diag.error(p.sink, "Z0111", t.span, "`%s` is called in Zlang: `%s()`", w, w)
			diag.with_fix(d, fmt.tprintf("write `%s()`", w), Span{t.span.hi, t.span.hi}, "()", .Machine)
			// re-read as the call
			at_end := Span{t.span.hi, t.span.hi}
			inject_at(&p.toks, p.pos + 1, Token{kind = .LParen, span = at_end}, Token{kind = .RParen, span = at_end})
			return false
		}
	case "return":
		d := diag.error(p.sink, "Z0111", t.span, "Zlang has no `return`: the last expression of a block is its value")
		diag.with_help(d, "for an early exit, wrap the body in `escape do |ret| ... ret(value) ... end`")
		if n1.kind != .Newline && n1.kind != .End {
			diag.with_fix(d, "remove `return` (valid when this is the last expression)", Span{t.span.lo, n1.span.lo}, "", .Review)
		}
		append(&p.return_diags, len(p.sink.diags) - 1)
		if n1.kind != .Newline && n1.kind != .End && n1.kind != .EOF do p.pending_return = len(p.sink.diags) // its value is the next statement
		advance(p)
		return false
	case "class", "struct", "interface", "enum", "trait", "impl", "record", "union", "object":
		d := diag.error(p.sink, "Z0111", t.span, "Zlang has no `%s`", w)
		diag.with_help(d, "data is a `type` (record fields or variant constructors); behaviour is plain `fn`s, e.g. `fn Point.norm(p) ... end`; interfaces you swap at runtime are `effect`s with `handler`s")
		skip_until_end(p)
		return true
	case "while":
		if foreign_while_header(p) do return false // parse_primary rewrites it
		if n1.kind != .LParen {
			d := diag.error(p.sink, "Z0111", t.span, "`while` is a library function in Zlang, not a keyword")
			diag.with_help(d, "write `while(=> condition) do ... end`")
			skip_until_end(p)
			return true
		}
	case "for":
		if _, _, _, isfe := for_each_header(p); isfe do return false // parse_primary rewrites it
		if _, isgo := go_for_header(p, t); isgo do return false // parse_primary rewrites it
		if n1.kind != .LParen {
			d := diag.error(p.sink, "Z0111", t.span, "`for` is a library function in Zlang, not a keyword")
			diag.with_help(d, "iterate a list with `xs.each do |x| ... end`, a range with `for(0..n) do |i| ... end`")
			skip_until_end(p)
			return true
		}
	case "switch", "case", "when":
		if w == "switch" && switch_opener(p) > p.pos + 1 do return false // parse_primary rewrites it
		d := diag.error(p.sink, "Z0111", t.span, "Zlang uses `match`, not `%s`", w)
		diag.with_help(d, "write `match value with Pattern then ... end`")
		skip_until_end(p)
		return true
	case "try", "catch", "except", "rescue", "finally":
		if w == "try" && n1.kind == .LBrace && peek(p, 2).kind == .Newline do return false // parse_primary rewrites it
		d := diag.error(p.sink, "Z0111", t.span, "Zlang has no `%s`: errors are effects", w)
		diag.with_help(d, "raise with `fail(MyError(...))`; recover with `handle expr() with fn Fail.raise(e) ... end end`")
		skip_until_end(p)
		return true
	case "throw", "raise":
		if n1.kind != .LParen || w == "throw" {
			d := diag.error(p.sink, "Z0111", t.span, "raise errors with `fail(...)`, not `%s`", w)
			diag.with_fix(d, "use `fail(...)`", t.span, "fail", .Review)
			skip_line(p)
			return true
		}
	case "select":
		if n1.kind == .LBrace && peek(p, 2).kind == .Newline {
			if go_select(p) do return true
		}
	case "go":
		// `go f(x)` and `go func() { … }()` (Go): a fiber, `Async.spawn(=> f(x))`, in the scope
		// that waits for it
		if n1.kind == .Newline || n1.kind == .EOF do return false
		if n1.kind == .Ident && text(p, n1) == "func" && peek(p, 2).kind == .LParen && peek(p, 3).kind == .RParen && peek(p, 4).kind == .LBrace {
			advance(p) // go
			advance(p) // func
			advance(p)
			advance(p)
			open := advance(p) // {
			body := parse_block(p, {.RBrace})
			close := expect(p, .RBrace, "to close the goroutine's body")
			last := close
			if at(p, .LParen) && peek(p, 1).kind == .RParen {
				advance(p)
				last = advance(p)
			}
			d := diag.error(p.sink, "Z0111", t.span, "Zlang starts a fiber with `Async.spawn do … end`")
			f := diag.Fix{title = "write `Async.spawn do … end`", applicability = .Machine}
			append(&f.edits, diag.Edit{Span{t.span.lo, open.span.hi}, "Async.spawn do"}, diag.Edit{Span{close.span.lo, last.span.hi}, "end"})
			append(&d.fixes, f)
			lam := Lambda_E{is_block = true, body = body}
			c := Call_E{callee = new_expr(t.span, Field_E{object = new_expr(t.span, Ident_E{name = "Async"}), name = "spawn", name_span = t.span})}
			append(&c.args, new_expr(body.span, lam))
			p.go_stmt = new_expr(diag.span_join(t.span, last.span), c)
			return true
		}
		advance(p) // go
		x := parse_expr(p)
		xs := p.src[x.span.lo - p.base:x.span.hi - p.base]
		d := diag.error(p.sink, "Z0111", t.span, "Zlang starts a fiber with `Async.spawn(=> %s)`", xs)
		diag.with_fix(d, fmt.tprintf("write `Async.spawn(=> %s)`", xs), diag.span_join(t.span, x.span), fmt.tprintf("Async.spawn(=> %s)", xs), .Machine)
		lam := Lambda_E{body = x}
		c := Call_E{callee = new_expr(t.span, Field_E{object = new_expr(t.span, Ident_E{name = "Async"}), name = "spawn", name_span = t.span})}
		append(&c.args, new_expr(x.span, lam))
		p.go_stmt = new_expr(diag.span_join(t.span, x.span), c)
		return true
	case "async", "await", "yield":
		d := diag.error(p.sink, "Z0111", t.span, "Zlang has no `%s`: suspension is transparent and there are no colored functions", w)
		diag.with_help(d, "call the function directly; use `Async.spawn do ... end` only when you want concurrency")
		if n1.kind != .Newline {
			diag.with_fix(d, fmt.tprintf("remove `%s`", w), Span{t.span.lo, n1.span.lo}, "", .Review)
		}
		advance(p)
		return false
	case "import", "require", "include", "use", "from":
		if w == "import" && (n1.kind == .String || n1.kind == .LParen) {
			// Go's `import "fmt"` and `import ( "fmt" "sync" )`: a standard-library path (no
			// domain in it) goes, as Zlang's library is always in scope
			std := true
			hi := n1.span.hi
			i := p.pos + 1
			if n1.kind == .LParen {
				i += 1
				for i < len(p.toks) && p.toks[i].kind != .RParen && p.toks[i].kind != .EOF {
					if p.toks[i].kind == .String && strings.contains(text(p, p.toks[i]), ".") do std = false
					i += 1
				}
				if i < len(p.toks) do hi = p.toks[i].span.hi
			} else if strings.contains(text(p, n1), ".") {
				std = false
			}
			d := diag.error(p.sink, "Z0111", t.span, "modules are imported as values: `name = import(\"path\")`")
			if std {
				diag.with_help(d, "Go's standard library is Zlang's prelude, always in scope: `Fs`, `Path`, `Process`, `Json`, `Clock`, `Channel`, `Async`")
				diag.with_fix(d, "remove the import", Span{t.span.lo, hi}, "", .Machine)
			}
			for p.pos < i && !at(p, .EOF) do advance(p)
			if n1.kind == .LParen do accept(p, .RParen)
			skip_line(p)
			return true
		}
		if n1.kind != .LParen {
			d := diag.error(p.sink, "Z0111", t.span, "modules are imported as values: `name = import(\"path\")`")
			if n1.kind == .Ident && foreign_stdlib_module(text(p, n1)) {
				// `import os`, `from pathlib import Path`: Zlang's standard library is the
				// prelude, always in scope, so the line goes
				diag.with_help(d, "`%s` is another language's standard library; Zlang's is always in scope: `Fs`, `Path`, `Env`, `Process`, `Json`, `Regex`, `Clock`, `Random`", text(p, n1))
				hi := t.span.hi
				i := p.pos
				for i < len(p.toks) && p.toks[i].kind != .Newline && p.toks[i].kind != .EOF do i += 1
				if i < len(p.toks) do hi = p.toks[i].span.hi
				diag.with_fix(d, "remove the import", Span{t.span.lo, hi}, "", .Machine)
			}
			skip_line(p)
			return true
		}
	}
	return false
}

@(private)
end_of_stmt :: proc(p: ^Parser) {
	if at(p, .Newline) || at(p, .EOF) do return
	t := peek(p)
	diag.error(p.sink, "Z0110", t.span, "expected a newline after this declaration, found %s", tok_text(t.kind))
	skip_line(p)
}

@(private)
skip_line :: proc(p: ^Parser) {
	for !at(p, .Newline) && !at(p, .EOF) do advance(p)
}

// Skips a foreign construct, balancing braces/`end` so recovery resumes at a sensible place.
@(private)
skip_until_end :: proc(p: ^Parser) {
	depth := 0
	for !at(p, .EOF) {
		k := peek(p).kind
		if k == .LBrace do depth += 1
		if k == .RBrace {
			depth -= 1
			if depth <= 0 {advance(p); return}
		}
		if k == .Newline {
			// a `{` left open on this line is closed by a later `}` line
			if depth > 0 do p.foreign_braces += depth
			return
		}
		advance(p)
	}
}

// ---------------------------------------------------------------- blocks and statements

Terminators :: bit_set[Tok]

// A line in a match arm body that is itself `Pattern then ...` starts the next arm.
@(private)
line_is_arm :: proc(p: ^Parser) -> bool {
	depth := 0
	guard := false
	for i := p.pos; i < len(p.toks); i += 1 {
		k := p.toks[i].kind
		#partial switch k {
		case .LParen, .LBracket, .LBrace: depth += 1
		case .RParen, .RBracket, .RBrace: depth -= 1
		case .Newline, .EOF: return false
		case .If:
			// `Pattern if cond then`: one guard, after the pattern (a line starting with `if`
			// is an expression)
			if depth == 0 {
				if i == p.pos || guard do return false
				guard = true
			}
		case .Assign, .Match, .Handle, .Do, .Fn, .FatArrow: if depth == 0 do return false
		case .Then: if depth == 0 do return true
		}
	}
	return false
}

// Go's `sync.WaitGroup` statements at the cursor, consumed with their fixes: `var wg
// sync.WaitGroup` opens a scope (`Async.scope do`, remembered in `b`'s statement count),
// `wg.Wait()` closes it (`end`: the scope waits for its fibers right there), and `wg.Add(n)`,
// `wg.Done()`, `defer wg.Done()` go. Returns the opening statement index when this closes a
// scope (else -1), and whether the statement was one of these.
@(private)
waitgroup_stmt :: proc(p: ^Parser, b: ^Block_E) -> (int, bool) {
	t := peek(p)
	line_span :: proc(p: ^Parser, from: Token) -> Span {
		// the whole line, its newline included
		ls := from.span.lo - p.base
		for ls > 0 && p.src[ls - 1] != '\n' do ls -= 1
		le := from.span.lo - p.base
		for int(le) < len(p.src) && p.src[le] != '\n' do le += 1
		if int(le) < len(p.src) do le += 1
		return Span{ls + p.base, le + p.base}
	}
	to_eol :: proc(p: ^Parser) {for !at(p, .Newline) && !at(p, .EOF) do advance(p)}
	if t.kind == .Ident && text(p, t) == "var" && peek(p, 1).kind == .Ident && peek(p, 2).kind == .Ident && text(p, peek(p, 2)) == "sync" && peek(p, 3).kind == .Dot && peek(p, 4).kind == .Upper && text(p, peek(p, 4)) == "WaitGroup" {
		name := text(p, peek(p, 1))
		p.waitgroups[name] = true
		ls := line_span(p, t)
		indent := indent_text(p, t)
		d := diag.error(p.sink, "Z0111", t.span, "Zlang has no `WaitGroup`: a scope waits for the fibers started in it")
		diag.with_help(d, "`Async.scope do … end` ends when every fiber spawned inside has; `%s.Wait()` is where it ends", name)
		diag.with_fix(d, "start the scope here (it ends at `Wait()`)", ls, fmt.tprintf("%sAsync.scope do\n", indent), .Machine)
		to_eol(p)
		append(&p.wg_opens, Wg_Open{name = name, at = len(b.stmts), depth = p.block_depth})
		return -1, true
	}
	is_defer := t.kind == .Ident && text(p, t) == "defer"
	k := is_defer ? 1 : 0
	nt := peek(p, k)
	if nt.kind != .Ident || !(text(p, nt) in p.waitgroups) || peek(p, k + 1).kind != .Dot || peek(p, k + 2).kind != .Upper do return -1, false
	method := text(p, peek(p, k + 2))
	if method != "Add" && method != "Done" && method != "Wait" do return -1, false
	ls := line_span(p, t)
	if method == "Wait" && !is_defer {
		for i := len(p.wg_opens) - 1; i >= 0; i -= 1 {
			o := p.wg_opens[i]
			if o.name != text(p, nt) || o.depth != p.block_depth do continue
			ordered_remove(&p.wg_opens, i)
			indent := indent_text(p, t)
			d := diag.error(p.sink, "Z0111", t.span, "the scope waits here: `%s.Wait()` is its `end`", text(p, nt))
			diag.with_fix(d, "end the scope", ls, fmt.tprintf("%send\n", indent), .Machine)
			to_eol(p)
			return o.at, true
		}
		return -1, false
	}
	d := diag.error(p.sink, "Z0111", t.span, "a scope counts its fibers itself: `%s.%s` goes", text(p, nt), method)
	diag.with_fix(d, "remove the line", ls, "", .Machine)
	to_eol(p)
	return -1, true
}

Wg_Open :: struct {
	name:  string,
	at:    int,
	depth: int,
}

// `class Point:` (Python) with an `__init__` that sets fields from its parameters: the record
// type `type Point = { x: Float, y: Float }`, the constructor `fn Point.new(x, y)` (a call
// `Point(0, 0)` becomes `Point.new(0, 0)`, in the checker), and each method `fn Point.m(self, …)`
// (`__str__` and `__repr__` are `show`). A method that assigns `self.f` can't be rewritten:
// Zlang values don't change in place, so it must return the new value (Z0133). Inheritance
// and class attributes are reported without a fix.
@(private)
py_class :: proc(p: ^Parser) -> (Item, bool) {
	kw := advance(p)
	name_tok := advance(p)
	name := text(p, name_tok)
	// the diagnostic comes first, so its rewrite is chosen before the methods' own fixes
	d := diag.error(p.sink, "Z0132", kw.span, "Zlang has no classes: `%s` is a record type with functions", name)
	di := len(p.sink.diags) - 1
	diag.with_help(d, "`type %s = {{ … }}` holds the data; `fn %s.new(…)` builds one; methods are `fn %s.m(self, …)`", name, name, name)
	convertible := true
	if accept(p, .LParen) {
		bases := ""
		for !at(p, .RParen) && !at(p, .EOF) do bases = fmt.tprintf("%s%s", bases, text(p, advance(p)))
		accept(p, .RParen)
		if bases != "" && bases != "object" {
			convertible = false
			diag.with_note(&p.sink.diags[di], "Zlang has no inheritance: give `%s` the fields it needs, and share behaviour through functions or an ability", name)
		}
	}
	header_end := peek(p).span.hi // the `:`
	if !accept(p, .Colon) || !at(p, .Newline) {
		skip_line(p)
		return nil, false
	}
	class_indent := line_indent(p, kw)
	methods := make([dynamic]^Fn_Decl, context.temp_allocator)
	for {
		skip_nl(p)
		if at(p, .EOF) || line_indent(p, peek(p)) <= class_indent do break
		t := peek(p)
		if t.kind == .String {
			advance(p) // a docstring
			continue
		}
		if t.kind == .Ident && text(p, t) == "pass" {
			advance(p)
			continue
		}
		if (t.kind == .Ident && text(p, t) == "def") || t.kind == .Fn {
			it, ok := parse_item(p)
			if fd, isfn := it.(^Fn_Decl); ok && isfn do append(&methods, fd)
			continue
		}
		// a class attribute, a decorator, a nested class
		convertible = false
		diag.with_note(&p.sink.diags[di], "`%s` isn't a method: class attributes become fields or top-level values", text(p, t))
		skip_line(p)
	}
	init: ^Fn_Decl
	for m in methods do if m.name == "__init__" do init = m
	// the fields, from `self.f = value` statements of `__init__` (desugared to `self = { ...self, f: value }`)
	Field :: struct {
		name:  string,
		value: ^Expr,
		ty:    string, // its type's source text
	}
	fields := make([dynamic]Field, context.temp_allocator)
	if init == nil || len(init.params) == 0 || init.params[0].name != "self" {
		convertible = false
	} else if blk, isb := init.body.v.(Block_E); isb {
		for st in blk.stmts {
			l, isl := st.(^Let_S)
			rec: Record_E
			isr := false
			if isl do rec, isr = l.value.v.(Record_E)
			if !isl || l.name != "self" || !isr || len(rec.fields) != 1 {
				convertible = false
				break
			}
			f := rec.fields[0]
			ty := ""
			#partial switch v in f.value.v {
			case Ident_E:
				for pr in init.params do if pr.name == v.name && pr.ann != nil do ty = p.src[pr.ann.span.lo - p.base:pr.ann.span.hi - p.base]
			case Int_E:   ty = "Int"
			case Float_E: ty = "Float"
			case Str_E:   ty = "String"
			case Bool_E:  ty = "Bool"
			}
			if ty == "" {
				convertible = false
				diag.with_note(&p.sink.diags[di], "the type of field `%s` isn't known: annotate the `__init__` parameter it comes from", f.name)
				break
			}
			append(&fields, Field{f.name, f.value, ty})
		}
	} else {
		convertible = false
	}
	// methods that change `self` (outside `__init__`)
	for m in methods {
		if m == init || m.body == nil do continue
		body := p.src[m.body.span.lo - p.base:m.body.span.hi - p.base]
		for i := 0; i + 5 < len(body); i += 1 {
			if !strings.has_prefix(body[i:], "self.") || (i > 0 && is_ident_byte(body[i - 1])) do continue
			j := i + 5
			for j < len(body) && is_ident_byte(body[j]) do j += 1
			k := j
			for k < len(body) && body[k] == ' ' do k += 1
			if k < len(body) && ((body[k] == '=' && (k + 1 >= len(body) || body[k + 1] != '=')) || (k + 1 < len(body) && body[k + 1] == '=' && (body[k] == '+' || body[k] == '-' || body[k] == '*' || body[k] == '/'))) {
				at := m.body.span.lo + u32(i)
				e := diag.error(p.sink, "Z0133", Span{at, at + u32(j - i)}, "`%s.%s` changes `self`, but Zlang values don't change in place", name, m.name)
				diag.with_help(e, "return the new value, `{{ ...self, %s: … }}`, and have the caller keep it: `x = x.%s(…)`", body[i + 5:j], m.name)
				convertible = false
				break
			}
		}
	}
	// `__init__` that only stores its parameters, in order, is the constructor itself:
	// `Point(0, 0)` stays as it is; any other needs `Point.new(…)` to compute the fields
	simple := init != nil && len(init.params) == len(fields) + 1
	if simple {
		for f, i in fields {
			id, isid := f.value.v.(Ident_E)
			if !isid || id.name != f.name || init.params[i + 1].name != f.name do simple = false
		}
	}
	// the AST, whatever the fix: a type with one constructor that names its fields (nominal,
	// so `print` uses its `show`), the constructor function if needed, the methods
	td := new(Type_Decl)
	td.name = name
	td.span = diag.span_join(kw.span, name_tok.span)
	cd := Ctor_Decl{name = name, span = name_tok.span}
	for f in fields {
		te: ^Type_Expr
		#partial switch v in f.value.v {
		case Ident_E:
			for pr in init.params do if pr.name == v.name do te = pr.ann
		}
		if te == nil {
			te = new(Type_Expr)
			te^ = Type_Expr{span = f.value.span, v = Named_T{name = f.ty}}
		}
		append(&cd.fields, te)
		append(&cd.names, f.name)
	}
	append(&td.ctors, cd)
	for m in methods {
		m.owner = name
		if m.name == "__str__" || m.name == "__repr__" do m.name = "show"
		if m == init && convertible {
			if simple do continue
			m.name = "new"
			ordered_remove(&m.params, 0)
			c := Call_E{callee = new_expr(m.body.span, Ident_E{name = name})}
			for f in fields do append(&c.args, f.value)
			m.body = new_expr(m.body.span, c)
			rt := new(Type_Expr)
			rt^ = Type_Expr{span = name_tok.span, v = Named_T{name = name}}
			m.ret_ann = rt
		}
		append(&p.extra_items, m)
	}
	if convertible {
		parts := make([dynamic]string, context.temp_allocator)
		for f in fields do append(&parts, fmt.tprintf("%s: %s", f.name, f.ty))
		ind := indent_text(p, kw)
		fx := diag.Fix{title = fmt.tprintf("write `type %s` with its functions", name), applicability = .Machine}
		append(&fx.edits, diag.Edit{Span{kw.span.lo, header_end}, fmt.tprintf("type %s\n%s    %s(%s)\n%send\n", name, ind, name, strings.join(parts[:], ", ", context.temp_allocator), ind)})
		if simple {
			// the constructor is the type's own: `__init__` goes, its line break too
			hi := init.span.hi
			if int(hi - p.base) < len(p.src) && p.src[hi - p.base] == '\n' do hi += 1
			lo := init.span.lo
			for lo > p.base && (p.src[lo - p.base - 1] == ' ' || p.src[lo - p.base - 1] == '\t') do lo -= 1
			append(&fx.edits, diag.Edit{Span{lo, hi}, ""})
		} else {
			params := make([dynamic]string, context.temp_allocator)
			for pr in init.params do params_src_append(p, &params, pr)
			vals := make([dynamic]string, context.temp_allocator)
			for f in fields do append(&vals, p.src[f.value.span.lo - p.base:f.value.span.hi - p.base])
			append(&fx.edits, diag.Edit{init.span, fmt.tprintf("fn %s.new(%s) -> %s\n%s    %s(%s)\n%send", name, strings.join(params[:], ", ", context.temp_allocator), name, ind, name, strings.join(vals[:], ", ", context.temp_allocator), ind)})
		}
		for m in methods {
			if m == init do continue
			if m.name == "show" {
				append(&fx.edits, diag.Edit{m.name_span, fmt.tprintf("%s.show", name)})
			} else {
				append(&fx.edits, diag.Edit{Span{m.name_span.lo, m.name_span.lo}, fmt.tprintf("%s.", name)})
			}
		}
		append(&p.sink.diags[di].fixes, fx)
	}
	return td, true
}

// `impl T { … }` or `impl Trait for T { … }` (Rust): each `fn` is a function of `T`,
// `fn T.m(self, …)`; the header and its closing brace go. A method taking `&mut self` changes
// the value in place, which Zlang values don't (Z0133).
@(private)
rust_impl :: proc(p: ^Parser) -> (Item, bool) {
	kw := advance(p)
	if at(p, .Lt) {
		// generic parameters, `impl<T>`
		for !at(p, .Gt) && !at(p, .EOF) do advance(p)
		accept(p, .Gt)
	}
	first := expect(p, .Upper, "after `impl`")
	owner := text(p, first)
	for at(p, .Lt) || at(p, .Gt) || at(p, .Upper) || at(p, .Comma) do advance(p) // `Foo<T>`
	if at(p, .Ident) && text(p, peek(p)) == "for" {
		advance(p)
		ty := expect(p, .Upper, "after `for`")
		owner = text(p, ty)
		for at(p, .Lt) || at(p, .Gt) || at(p, .Upper) || at(p, .Comma) do advance(p)
	}
	if !at(p, .LBrace) {
		skip_line(p)
		return nil, false
	}
	open := advance(p)
	d := diag.error(p.sink, "Z0132", kw.span, "Zlang has no `impl` blocks: `%s`'s functions are written `fn %s.m(self, …)`", owner, owner)
	di := len(p.sink.diags) - 1
	fx := diag.Fix{title = fmt.tprintf("write `fn %s.…`", owner), applicability = .Machine}
	// the header line goes
	hdr_hi := open.span.hi
	if at(p, .Newline) do hdr_hi = peek(p).span.hi
	append(&fx.edits, diag.Edit{Span{kw.span.lo, hdr_hi}, ""})
	count := 0
	for {
		skip_nl(p)
		if at(p, .RBrace) || at(p, .EOF) do break
		if at(p, .Ident) && text(p, peek(p)) == "pub" {
			pt := advance(p)
			append(&fx.edits, diag.Edit{Span{pt.span.lo, peek(p).span.lo}, ""})
		}
		if !at(p, .Fn) {
			// an associated type or constant
			skip_line(p)
			continue
		}
		it, ok := parse_item(p)
		fd, isfn := it.(^Fn_Decl)
		if !ok || !isfn do continue
		fd.owner = owner
		append(&fx.edits, diag.Edit{Span{fd.name_span.lo, fd.name_span.lo}, fmt.tprintf("%s.", owner)})
		append(&p.extra_items, fd)
		count += 1
	}
	close := expect(p, .RBrace, "to close the `impl` block")
	close_hi := close.span.hi
	if at(p, .Newline) do close_hi = peek(p).span.hi
	ls := close.span.lo
	for ls > p.base && (p.src[ls - p.base - 1] == ' ' || p.src[ls - p.base - 1] == '\t') do ls -= 1
	append(&fx.edits, diag.Edit{Span{ls, close_hi}, ""})
	append(&p.sink.diags[di].fixes, fx)
	if count == 0 do return nil, false
	// the first function is this item; the rest went to extra_items
	last := p.extra_items[len(p.extra_items) - 1]
	pop(&p.extra_items)
	return last, true
}

// A parameter's source text (`x: float`), without the `self` a method's first one is.
@(private)
params_src_append :: proc(p: ^Parser, out: ^[dynamic]string, pr: Param) {
	if pr.name == "self" do return
	if pr.ann == nil {
		append(out, pr.name)
		return
	}
	append(out, fmt.tprintf("%s: %s", pr.name, p.src[pr.ann.span.lo - p.base:pr.ann.span.hi - p.base]))
}

// `[...xs, y, ...zs]` (JavaScript, Python's `[*xs, y]`): lists joined with `++`, `xs ++ [y] ++ zs`.
// Restarts at the `[` (the elements before a spread are re-read).
@(private)
list_spread :: proc(p: ^Parser, open: Token) -> ^Expr {
	// back to just after `[`
	for p.pos > 0 && p.toks[p.pos].span.lo > open.span.lo do p.pos -= 1
	advance(p)
	parts := make([dynamic]string, context.temp_allocator)
	pending := make([dynamic]string, context.temp_allocator)
	out: ^Expr
	run := List_E{}
	join :: proc(acc, x: ^Expr) -> ^Expr {
		if acc == nil do return x
		return new_expr(diag.span_join(acc.span, x.span), Binary_E{op = .PlusPlus, lhs = acc, rhs = x})
	}
	flush :: proc(p: ^Parser, out: ^^Expr, run: ^List_E, pending: ^[dynamic]string, parts: ^[dynamic]string, span: Span) {
		if len(run.elems) == 0 do return
		out^ = join(out^, new_expr(span, run^))
		append(parts, fmt.tprintf("[%s]", strings.join(pending[:], ", ", context.temp_allocator)))
		run^ = List_E{}
		clear(pending)
	}
	skip_nl(p)
	for !at(p, .RBracket) && !at(p, .EOF) {
		if accept(p, .Ellipsis) {
			flush(p, &out, &run, &pending, &parts, open.span)
			x := parse_expr(p)
			out = join(out, x)
			xs := p.src[x.span.lo - p.base:x.span.hi - p.base]
			#partial switch _ in x.v {
			case Ident_E, Call_E, Field_E, List_E, Index_E:
			case: xs = fmt.tprintf("(%s)", xs)
			}
			append(&parts, xs)
		} else {
			x := parse_expr(p)
			append(&run.elems, x)
			append(&pending, p.src[x.span.lo - p.base:x.span.hi - p.base])
		}
		skip_nl(p)
		if !accept(p, .Comma) do break
		skip_nl(p)
	}
	flush(p, &out, &run, &pending, &parts, open.span)
	close := expect(p, .RBracket, "to close the list")
	span := diag.span_join(open.span, close.span)
	repl := strings.join(parts[:], " ++ ", context.temp_allocator)
	d := diag.error(p.sink, "Z0110", span, "Zlang joins lists with `++`: `%s`", repl)
	diag.with_fix(d, fmt.tprintf("write `%s`", repl), span, repl, .Machine)
	if out == nil do return new_expr(span, List_E{})
	out.span = span
	return out
}

// `m.entry(k).or_insert_with(Vec::new).push(v)` and `*m.entry(k).or_insert(0) += n` (Rust's
// HashMap entries): a map is updated in one step, `m = m.update(k, vs => vs.push(v), [v])`,
// `m = m.update(k, c => c + n, n)`. False when `e` isn't one.
@(private)
entry_update :: proc(p: ^Parser, e: ^Expr) -> (Stmt, bool) {
	chain :: proc(x: ^Expr) -> (m, k: ^Expr, ok: bool) {
		c, isc := x.v.(Call_E)
		if !isc do return
		f, isf := c.callee.v.(Field_E)
		if !isf || (f.name != "or_insert" && f.name != "or_insert_with" && f.name != "or_default") do return
		inner, isi := f.object.v.(Call_E)
		if !isi || len(inner.args) != 1 do return
		ef, isef := inner.callee.v.(Field_E)
		if !isef || ef.name != "entry" do return
		return ef.object, inner.args[0], true
	}
	src :: proc(p: ^Parser, x: ^Expr) -> string {return p.src[x.span.lo - p.base:x.span.hi - p.base]}
	repl := ""
	value: ^Expr
	target: ^Expr
	span := e.span
	if c, isc := e.v.(Call_E); isc && len(c.args) == 1 {
		if f, isf := c.callee.v.(Field_E); isf && f.name == "push" {
			if m, k, ok := chain(f.object); ok {
				target = m
				v := c.args[0]
				repl = fmt.tprintf("%s = %s.update(%s, vs => vs.push(%s), [%s])", src(p, m), src(p, m), src(p, k), src(p, v), src(p, v))
				lam := Lambda_E{}
				append(&lam.params, Param{name = "$vs", span = v.span})
				pc := Call_E{callee = new_expr(v.span, Field_E{object = new_expr(v.span, Ident_E{name = "$vs"}), name = "push", name_span = f.name_span})}
				append(&pc.args, v)
				lam.body = new_expr(v.span, pc)
				first := List_E{}
				append(&first.elems, v)
				up := Call_E{callee = new_expr(span, Field_E{object = m, name = "update", name_span = f.name_span})}
				append(&up.args, k, new_expr(v.span, lam), new_expr(v.span, first))
				value = new_expr(span, up)
			}
		}
	}
	if value == nil {
		#partial switch peek(p).kind {
		case .PlusAssign, .MinusAssign:
			m, k, ok := chain(e)
			if !ok do return nil, false
			op := advance(p)
			n := parse_expr(p)
			span = diag.span_join(e.span, n.span)
			target = m
			opch := op.kind == .PlusAssign ? "+" : "-"
			first_src := opch == "+" ? src(p, n) : fmt.tprintf("-%s", src(p, n))
			repl = fmt.tprintf("%s = %s.update(%s, c => c %s %s, %s)", src(p, m), src(p, m), src(p, k), opch, src(p, n), first_src)
			lam := Lambda_E{}
			append(&lam.params, Param{name = "$c", span = n.span})
			lam.body = new_expr(n.span, Binary_E{op = op.kind == .PlusAssign ? .Plus : .Minus, lhs = new_expr(n.span, Ident_E{name = "$c"}), rhs = n})
			first := n
			if opch == "-" do first = new_expr(n.span, Unary_E{op = .Minus, operand = n})
			up := Call_E{callee = new_expr(span, Field_E{object = m, name = "update", name_span = op.span})}
			append(&up.args, k, new_expr(n.span, lam), first)
			value = new_expr(span, up)
		case:
			return nil, false
		}
	}
	if value == nil do return nil, false
	// the whole statement, a `*` before it included
	lo := span.lo
	if lo > p.base && p.src[lo - p.base - 1] == '*' do lo -= 1
	d := diag.error(p.sink, "Z0208", span, "Zlang updates a map entry with `update`: `%s`", repl)
	diag.with_fix(d, "write the update", Span{lo, span.hi}, repl, .Machine)
	return desugar_assign(p, target, value, span), true
}

// A Java/C parameter at the cursor: a type (a primitive name, or a capitalized one with `<…>`
// or `[]`) and then the name, before `,` or `)`.
@(private)
java_param_ahead :: proc(p: ^Parser) -> bool {
	k := p.pos
	t := p.toks[k]
	if t.kind == .Ident {
		w := text(p, t)
		if foreign_prim(w) == w && w != "var" do return false
		k += 1
	} else if t.kind == .Upper {
		k += 1
		if p.toks[k].kind == .Lt {
			depth := 0
			for k < len(p.toks) && p.toks[k].kind != .Newline {
				if p.toks[k].kind == .Lt do depth += 1
				if p.toks[k].kind == .Gt do depth -= 1
				k += 1
				if depth == 0 do break
			}
		}
	} else {
		return false
	}
	for k + 1 < len(p.toks) && p.toks[k].kind == .LBracket && p.toks[k + 1].kind == .RBracket do k += 2
	return k + 1 < len(p.toks) && p.toks[k].kind == .Ident && (p.toks[k + 1].kind == .Comma || p.toks[k + 1].kind == .RParen)
}

// Java's and C#'s modifiers, which Zlang has no use for.
@(private)
is_modifier :: proc(w: string) -> bool {
	switch w {
	case "public", "private", "protected", "static", "final", "abstract", "synchronized", "override", "virtual", "internal", "sealed", "readonly", "inline":
		return true
	}
	return false
}

// `public static int count(String s) {` (Java, C#), `int main(void) {` (C): a function with its
// result type first, `fn count(s: String) -> Int`. Nil (nothing consumed) when the tokens at
// the cursor aren't one. `main`'s `String[] args` goes: Zlang's `main` takes none.
@(private)
java_method :: proc(p: ^Parser) -> ^Fn_Decl {
	start := p.pos
	k := p.pos
	for k < len(p.toks) && p.toks[k].kind == .Ident && is_modifier(text(p, p.toks[k])) do k += 1
	// the result type, as tokens: up to the name before `(`
	j := k
	if j < len(p.toks) && (p.toks[j].kind == .Upper || p.toks[j].kind == .Ident) {
		j += 1
		if j < len(p.toks) && p.toks[j].kind == .Lt {
			depth := 0
			for j < len(p.toks) && p.toks[j].kind != .Newline {
				if p.toks[j].kind == .Lt do depth += 1
				if p.toks[j].kind == .Gt do depth -= 1
				j += 1
				if depth == 0 do break
			}
		}
		for j + 1 < len(p.toks) && p.toks[j].kind == .LBracket && p.toks[j + 1].kind == .RBracket do j += 2
	}
	if j == k || j + 1 >= len(p.toks) || p.toks[j].kind != .Ident || p.toks[j + 1].kind != .LParen do return nil
	rt := p.toks[k]
	if rt.kind == .Ident && foreign_prim(text(p, rt)) == text(p, rt) && text(p, rt) != "void" do return nil
	name := p.toks[j]
	// the `)` and the `{` after it
	q := j + 1
	depth := 0
	for q < len(p.toks) {
		if p.toks[q].kind == .LParen do depth += 1
		if p.toks[q].kind == .RParen {
			depth -= 1
			if depth == 0 do break
		}
		q += 1
	}
	if q + 1 >= len(p.toks) || p.toks[q + 1].kind != .LBrace do return nil
	rparen := p.toks[q]
	void := rt.kind == .Ident && text(p, rt) == "void"
	ty_src := p.src[rt.span.lo - p.base:p.toks[j - 1].span.hi - p.base]
	is_main := text(p, name) == "main"
	d := diag.error(p.sink, "Z0111", Span{p.toks[start].span.lo, name.span.hi}, "functions are declared `fn %s(…)%s`", text(p, name), void ? "" : fmt.tprintf(" -> %s", ty_src))
	fx := diag.Fix{title = "write `fn`", applicability = .Machine}
	append(&fx.edits, diag.Edit{Span{p.toks[start].span.lo, name.span.lo}, "fn "})
	if is_main && q > j + 2 {
		append(&fx.edits, diag.Edit{Span{p.toks[j + 1].span.hi, rparen.span.lo}, ""})
	}
	if !void do append(&fx.edits, diag.Edit{Span{rparen.span.hi, rparen.span.hi}, fmt.tprintf(" -> %s", ty_src)})
	append(&d.fixes, fx)
	// the result type, parsed where it stands, then `fn` read in front of the name
	p.pos = k
	ret: ^Type_Expr
	if void {
		advance(p)
	} else {
		marks := len(p.sink.diags)
		ret = parse_type(p)
		resize(&p.sink.diags, marks) // its spelling is in this fix
	}
	for p.pos < j do advance(p)
	p.pos = j - 1
	p.toks[p.pos] = Token{kind = .Fn, span = p.toks[p.pos].span}
	f := parse_fn(p, false)
	if ret != nil do f.ret_ann = ret
	if is_main do clear(&f.params)
	return f
}

// `public class Main { static … }` (Java, C#): a class of static methods only, which are
// top-level functions in Zlang; the class and its braces go. Nil when it has instance fields or
// a constructor (reported, without a fix).
@(private)
java_static_class :: proc(p: ^Parser, start: int) -> (Item, bool) {
	k := start
	for k < len(p.toks) && p.toks[k].kind == .Ident && is_modifier(text(p, p.toks[k])) do k += 1
	kw := p.toks[k]
	name := p.toks[k + 1]
	open := p.toks[k + 2]
	for p.pos <= k + 2 do advance(p)
	d := diag.error(p.sink, "Z0132", kw.span, "Zlang has no classes: the methods of `%s` are top-level functions", text(p, name))
	di := len(p.sink.diags) - 1
	fx := diag.Fix{title = "remove the class around its functions", applicability = .Machine}
	hdr_hi := open.span.hi
	if at(p, .Newline) do hdr_hi = peek(p).span.hi
	append(&fx.edits, diag.Edit{Span{p.toks[start].span.lo, hdr_hi}, ""})
	ok := true
	count := 0
	for {
		skip_nl(p)
		if at(p, .RBrace) || at(p, .EOF) do break
		if f := java_method(p); f != nil {
			append(&p.extra_items, f)
			count += 1
			continue
		}
		ok = false
		diag.with_note(&p.sink.diags[di], "only static methods convert by themselves: give fields and constructors a `type` of their own")
		skip_line(p)
	}
	close := expect(p, .RBrace, "to close the class")
	ls := close.span.lo
	for ls > p.base && (p.src[ls - p.base - 1] == ' ' || p.src[ls - p.base - 1] == '\t') do ls -= 1
	hi := close.span.hi
	if at(p, .Newline) do hi = peek(p).span.hi
	append(&fx.edits, diag.Edit{Span{ls, hi}, ""})
	if ok do append(&p.sink.diags[di].fixes, fx)
	if count == 0 do return nil, false
	last := p.extra_items[len(p.extra_items) - 1]
	pop(&p.extra_items)
	return last, true
}

// `int count = 0;`, `List<String> words = new ArrayList<>();`, `String s = …` (Java, C#, C, C++):
// Zlang declares by assigning, with the type as an annotation, `count: Int = 0`. The tokens
// are put in that order for the parser; true when they were.
@(private)
typed_local :: proc(p: ^Parser) -> bool {
	t := peek(p)
	k := p.pos
	if t.kind == .Ident {
		w := text(p, t)
		if foreign_prim(w) == w || w == "string" do return false
		k += 1
	} else if t.kind == .Upper {
		k += 1
		for k + 1 < len(p.toks) && p.toks[k].kind == .Dot && p.toks[k + 1].kind == .Upper do k += 2
		if k < len(p.toks) && p.toks[k].kind == .Lt && p.toks[k].span.lo == p.toks[k - 1].span.hi {
			depth := 0
			for k < len(p.toks) {
				if p.toks[k].kind == .Lt do depth += 1
				if p.toks[k].kind == .Gt do depth -= 1
				if p.toks[k].kind == .Newline || p.toks[k].kind == .EOF do return false
				k += 1
				if depth == 0 do break
			}
		}
	} else {
		return false
	}
	// `int[]`, `String[]`
	for k + 1 < len(p.toks) && p.toks[k].kind == .LBracket && p.toks[k + 1].kind == .RBracket do k += 2
	if k + 1 >= len(p.toks) || p.toks[k].kind != .Ident || p.toks[k + 1].kind != .Assign do return false
	name := p.toks[k]
	type_lo, type_hi := t.span.lo, p.toks[k - 1].span.hi
	ty_src := p.src[type_lo - p.base:type_hi - p.base]
	d := diag.error(p.sink, "Z0110", Span{type_lo, name.span.hi}, "a variable is declared by assigning it, its type an annotation: `%s: %s = …`", text(p, name), ty_src)
	diag.with_fix(d, "write `name: Type`", Span{type_lo, name.span.hi}, fmt.tprintf("%s: %s", text(p, name), ty_src), .Machine)
	// reorder: name, `:`, the type's tokens, then `=` as before
	type_toks := make([dynamic]Token, context.temp_allocator)
	for q := p.pos; q < k; q += 1 do append(&type_toks, p.toks[q])
	p.toks[p.pos] = name
	p.toks[p.pos + 1] = Token{kind = .Colon, span = Span{name.span.hi, name.span.hi}}
	// the type's tokens fill the slots up to the name's old one
	need := len(type_toks) + 2
	have := k + 1 - p.pos
	if need > have do inject_at(&p.toks, p.pos + 2, ..type_toks[:need - have])
	for tt, q in type_toks do p.toks[p.pos + 2 + q] = tt
	return true
}

// `[a, b] = xs` and `{ name, price } = item` (JavaScript's destructuring, Python's unpacking):
// one assignment per name, `a = xs[0]`, `name = item.name`. A machine fix when the source is a
// name or a field path (reading it again is free); else for review. False when the statement
// isn't one.
@(private)
destructuring :: proc(p: ^Parser) -> bool {
	open := peek(p)
	close_kind: Tok = open.kind == .LBracket ? .RBracket : .RBrace
	k := p.pos + 1
	names := make([dynamic]Token, context.temp_allocator)
	for k < len(p.toks) && p.toks[k].kind == .Ident {
		append(&names, p.toks[k])
		k += 1
		if p.toks[k].kind != .Comma do break
		k += 1
	}
	if len(names) == 0 || p.toks[k].kind != close_kind || p.toks[k + 1].kind != .Assign do return false
	for k2 := p.pos; k2 <= k + 1; k2 += 1 do advance(p)
	src := parse_expr(p)
	src_text := p.src[src.span.lo - p.base:src.span.hi - p.base]
	simple := true
	#partial switch v in src.v {
	case Ident_E, Field_E:
	case Index_E:
		// `items[2]`: a variable indexed by a literal reads the same each time
		_, obj_id := v.object.v.(Ident_E)
		_, idx_lit := v.index.v.(Int_E)
		simple = obj_id && idx_lit
	case: simple = false
	}
	indent := indent_text(p, open)
	lines := make([dynamic]string, context.temp_allocator)
	for n, i in names {
		name := text(p, n)
		value: ^Expr
		line := ""
		if open.kind == .LBracket {
			line = fmt.tprintf("%s = %s[%d]", name, src_text, i)
			value = new_expr(n.span, Index_E{object = src, index = new_expr(n.span, Int_E{value = i64(i)})})
		} else {
			line = fmt.tprintf("%s = %s.%s", name, src_text, name)
			value = new_expr(n.span, Field_E{object = src, name = name, name_span = n.span})
		}
		append(&lines, line)
		l := new(Let_S)
		l^ = Let_S{name = name, name_span = n.span, value = value, span = diag.span_join(n.span, src.span)}
		append(&p.extra_stmts, l)
	}
	span := diag.span_join(open.span, src.span)
	d := diag.error(p.sink, "Z0118", span, "Zlang assigns one name at a time: %s", open.kind == .LBracket ? "`a = xs[0]`" : "`name = item.name`")
	diag.with_fix(d, "one assignment per name", span, strings.join(lines[:], fmt.tprintf("\n%s", indent), context.temp_allocator), simple ? .Machine : .Review)
	return true
}

// After `=>`: the arrow function's body. A `{` ending the line opens a block (JavaScript's
// `x => { …; return y; }`), parsed as a function body and reported with the fix to
// `fn(x) … end`; anything else is the expression.
@(private)
arrow_body :: proc(p: ^Parser, lam: ^Lambda_E, lo: u32, params_text: string) -> ^Expr {
	if !(at(p, .LBrace) && (peek(p, 1).kind == .Newline || peek(p, 1).kind == .EOF)) {
		skip_nl(p) // the body may start on the next line: `x =>⏎    long expression`
		lam.body = parse_expr(p)
		return nil
	}
	brace := advance(p)
	d := diag.error(p.sink, "Z0112", brace.span, "an arrow function's block is written `do |x| … end` (as a call's last argument) or `fn(x) … end`")
	_ = d
	di := len(p.sink.diags) - 1
	saved := p.fn_body
	p.fn_body = true
	sites_before := len(p.return_sites)
	lam.body = parse_block(p, {.RBrace})
	fd := Fn_Decl{body = lam.body}
	early_returns(p, &fd, sites_before)
	lam.body = fd.body
	p.fn_body = saved
	close := expect(p, .RBrace, "to close the arrow function's block")
	lam.is_block = true
	f := diag.Fix{title = "write `fn(…) … end`", applicability = .Machine}
	append(&f.edits, diag.Edit{Span{lo, brace.span.hi}, fmt.tprintf("fn(%s)", params_text)}, diag.Edit{close.span, "end"})
	append(&p.sink.diags[di].fixes, f)
	e := new_expr(Span{lo, close.span.hi}, lam^)
	p.arrow_blocks[e] = Arrow_Block{diag = di, lo = lo, brace = brace.span, close = close.span, params = params_text}
	return e
}

// The first token after the newlines following token `k`.
@(private)
first_body_tok :: proc(p: ^Parser, k: int) -> int {
	i := k
	for i < len(p.toks) - 1 && p.toks[i].kind == .Newline do i += 1
	return i
}

// Appends `name.close()` for each `with` whose body ended before the next token of this block
// (or, `all`, before the block's end).
@(private)
flush_with_closes :: proc(p: ^Parser, b: ^Block_E, all: bool) {
	for i := 0; i < len(p.with_closes); {
		w := p.with_closes[i]
		if w.depth == p.block_depth && (all || peek(p).span.lo >= w.at) {
			call := Call_E{callee = new_expr(w.span, Field_E{object = new_expr(w.span, Ident_E{name = w.name}), name = "close", name_span = w.span})}
			append(&b.stmts, new_expr(w.span, call))
			ordered_remove(&p.with_closes, i)
			continue
		}
		i += 1
	}
}

@(private)
parse_block_ex :: proc(p: ^Parser, terms: Terminators, arm_mode: bool) -> ^Expr {
	b := Block_E{}
	p.block_depth += 1
	defer p.block_depth -= 1
	start := peek(p).span
	is_clause_body := p.next_block_is_clause
	p.next_block_is_clause = false
	is_fn_body := p.fn_body
	p.fn_body = false
	for {
		skip_nl(p)
		if len(p.with_closes) > 0 do flush_with_closes(p, &b, false)
		k := peek(p).kind
		if k == .EOF || k in terms do break
		if .Else in terms && at_elif(p) do break // `elif`: parse_if_rest reports it and goes on
		if len(p.indent_stops) > 0 && line_indent(p, peek(p)) <= p.indent_stops[len(p.indent_stops) - 1] do break // a Python block ends where the indentation does
		if p.in_switch > 0 && at(p, .Ident) {
			w := text(p, peek(p))
			if w == "case" || w == "default" do break
			if w == "break" && (peek(p, 1).kind == .Newline || peek(p, 1).kind == .RBrace || peek(p, 1).kind == .EOF) {
				// a C `break` ends the case; in a `match` arm the arm just ends
				t := advance(p)
				prev := p.toks[p.pos - 2]
				append(&p.switch_breaks, prev.kind == .Newline ? Span{prev.span.lo, t.span.hi} : t.span)
				continue
			}
		}
		if is_clause_body && k == .Fn && peek(p, 1).kind == .Upper && peek(p, 2).kind == .Dot && len(b.stmts) > 0 {
			// `fn Fail.raise(e) "msg"` then the next clause: a clause on one line ends with it;
			// one that runs onto more lines is missing its `end`
			missing_clause_end(p, "the next clause starts on the following line")
			break
		}
		if arm_mode && line_is_arm(p) do break
		if k == .Use {
			// `use` takes the rest of the block (spec §2.4)
			if s := parse_use(p, terms, arm_mode); s != nil do append(&b.stmts, s)
			break
		}
		if wg_scope_start, is_wg := waitgroup_stmt(p, &b); is_wg {
			if wg_scope_start >= 0 {
				// `wg.Wait()`: the statements since `var wg` become the scope that waits
				inner := Block_E{}
				for st in b.stmts[wg_scope_start:] do append(&inner.stmts, st)
				resize(&b.stmts, wg_scope_start)
				span := prev_span(p)
				lam := Lambda_E{is_block = true, body = new_expr(span, inner)}
				c := Call_E{callee = new_expr(span, Field_E{object = new_expr(span, Ident_E{name = "Async"}), name = "scope", name_span = span})}
				append(&c.args, new_expr(span, lam))
				append(&b.stmts, new_expr(span, c))
			}
			continue
		}
		if pattern_binding_ahead(p) {
			// `(a, b) = e`, `{ name, price } = item`: the rest of the block is the body of a
			// one-arm `match` (ML's `let (a, b) = e in …`), so the pattern is checked like any
			// other: arity, field names, and that it can't fail (Z0313)
			pat := parse_pattern(p)
			expect(p, .Assign, "after the pattern")
			value := parse_expr(p)
			end_of_stmt(p)
			rest := parse_block_ex(p, terms, arm_mode)
			m := Match_E{scrutinee = value, binding = true}
			append(&m.arms, Arm{pat = pat, body = rest})
			append(&b.stmts, new_expr(diag.span_join(pat.span, value.span), m))
			break
		}
		kind_before := peek(p).kind
		returns_before := len(p.return_diags)
		if foreign_statement(p) {
			if p.go_stmt != nil {
				append(&b.stmts, p.go_stmt)
				p.go_stmt = nil
			}
			for st in p.extra_stmts do append(&b.stmts, st)
			clear(&p.extra_stmts)
			continue
		}
		if peek(p).kind != kind_before do continue // token rewritten during recovery: re-dispatch
		before := p.pos
		returns_own := len(p.return_diags) // a `return` that is this statement itself
		pending := p.pending_return
		p.pending_return = 0
		if pending > 0 do returns_before = returns_own - 1 // the `return` was consumed before a re-dispatch
		s := parse_stmt(p)
		if l, isl := s.(^Let_S); isl && strings.has_prefix(p.fn_ret, "Option") {
			if c, isc := l.value.v.(Call_E); isc && len(c.args) == 1 {
				if id, isid := c.callee.v.(Ident_E); isid && id.name == "$try" {
					// `value = parse(x)?` (Rust) in a function that returns an `Option`: the
					// rest of the block runs with the value, and a `None` returns `None`:
					// `match parse(x) with Some(value) then … None then None end`
					rest := parse_block_ex(p, terms, arm_mode)
					m := Match_E{scrutinee = c.args[0]}
					some := Ctor_P{name = "Some"}
					append(&some.args, new_pat(l.name_span, Bind_P{name = l.name}))
					append(&m.arms, Arm{pat = new_pat(l.name_span, some), body = rest}, Arm{pat = new_pat(l.name_span, Ctor_P{name = "None"}), body = new_expr(l.span, Ident_E{name = "None"})})
					append(&b.stmts, new_expr(diag.span_join(l.span, rest.span), m))
					ind := indent_text(p, p.toks[before])
					close := peek(p)
					e_src := p.src[c.args[0].span.lo - p.base:c.args[0].span.hi - p.base]
					d := diag.error(p.sink, "Z0111", Span{c.args[0].span.hi, l.span.hi}, "Zlang has no `?` operator: a `match` takes the value, or returns `None`")
					f := diag.Fix{title = "write the `match`", applicability = .Machine}
					append(&f.edits, diag.Edit{l.span, fmt.tprintf("match %s with\n%s    Some(%s) then", e_src, ind, l.name)})
					append(&f.edits, diag.Edit{Span{close.span.lo, close.span.lo}, fmt.tprintf("    None then None\n%send\n%s", ind, indent_text(p, close))})
					append(&d.fixes, f)
					break
				}
			}
		}
		if s != nil do append(&b.stmts, s)
		if pending > 0 {
			if x, isx := s.(^Expr); isx {
				kw := p.sink.diags[pending - 1].span
				append(&p.return_sites, Return_Site{diag = pending - 1, kw = kw, expr = x, top = is_fn_body})
			}
		}
		if is_fn_body && s != nil && guard_return(p, s, returns_before, terms, arm_mode) do break
		if is_fn_body && returns_own == returns_before + 1 && len(p.return_diags) == returns_own && at_block_end(p, terms) {
			// `return x` as the function's last statement: removing `return` is exact
			di := p.return_diags[returns_before]
			if di >= 0 && di < len(p.sink.diags) && p.sink.diags[di].code == "Z0111" && len(p.sink.diags[di].fixes) == 1 && len(p.sink.diags[di].fixes[0].edits) == 1 {
				if _, isif := s.(^Expr); isif {
					p.sink.diags[di].fixes[0].applicability = .Machine
					p.sink.diags[di].fixes[0].title = "remove `return`: the last expression is the function's value"
				}
			}
		}
		if p.pos == before {
			advance(p)
			continue
		}
		k = peek(p).kind
		if k != .Newline && k != .EOF && !(k in terms) && !(.Else in terms && at_elif(p)) {
			t := peek(p)
			d := diag.error(p.sink, "Z0110", t.span, "expected a newline after this expression, found %s", tok_text(t.kind))
			if t.kind == .LParen || t.kind == .LBracket {
				diag.with_help(d, "a call's `(` must be on the same line as the function name")
			}
			skip_line(p)
		}
	}
	if len(p.with_closes) > 0 do flush_with_closes(p, &b, true)
	end_span := prev_span(p)
	return new_expr(diag.span_join(start, end_span), b)
}

// `elif`, `elseif`, `elsif`: other languages' `else if`.
@(private)
at_elif :: proc(p: ^Parser) -> bool {
	if !at(p, .Ident) do return false
	w := text(p, peek(p))
	return w == "elif" || w == "elseif" || w == "elsif"
}

@(private)
parse_block :: proc(p: ^Parser, terms: Terminators) -> ^Expr {
	return parse_block_ex(p, terms, false)
}

// `type`, `effect` and `handler` begin only top-level declarations, so inside a function
// they are ordinary names (soft keywords): `type = json.get("type")`, `handler = make()`.
@(private)
soften :: proc(p: ^Parser) {
	if p.block_depth == 0 || p.pos >= len(p.toks) do return
	#partial switch p.toks[p.pos].kind {
	case .Type, .Effect, .Handler: p.toks[p.pos].kind = .Ident
	}
}

@(private)
parse_stmt :: proc(p: ^Parser) -> Stmt {
	soften(p)
	t := peek(p)
	if t.kind == .Fn && peek(p, 1).kind == .Ident {
		return parse_fn(p, true)
	}
	if t.kind == .Ident && peek(p, 1).kind == .Comma && peek(p, 2).kind == .Ident {
		// `value, err := f()` (Go), `a, b = pair` (Python): one name per assignment
		k := p.pos + 2
		for k + 2 < len(p.toks) && p.toks[k + 1].kind == .Comma && p.toks[k + 2].kind == .Ident do k += 2
		after := p.toks[k + 1].kind
		if after == .Assign || (after == .Colon && k + 2 < len(p.toks) && p.toks[k + 2].kind == .Assign) {
			second := text(p, p.toks[p.pos + 2])
			d := diag.error(p.sink, "Z0110", diag.span_join(t.span, p.toks[k].span), "Zlang assigns one name at a time")
			if second == "err" || second == "error" || second == "ok" {
				diag.with_help(d, "a function that can fail raises instead of returning an error: `%s = f()` gets the value, and `handle f() with fn Fail.raise(e) … end end` recovers (Go's `if err != nil`)", text(p, t))
			} else if after == .Assign {
				// `a, b = pair`: a tuple pattern
				diag.with_fix(d, "write the names as a tuple pattern", diag.span_join(t.span, p.toks[k].span), fmt.tprintf("(%s)", p.src[t.span.lo - p.base:p.toks[k].span.hi - p.base]), .Machine)
			} else {
				diag.with_help(d, "take a tuple apart with a pattern: `(a, b) = f()`")
			}
			for p.pos <= k do advance(p)
			advance(p)
			if at(p, .Assign) do advance(p)
			v := parse_expr(p)
			l := new(Let_S)
			l^ = Let_S{name = text(p, t), name_span = t.span, value = v, span = diag.span_join(t.span, v.span)}
			return l
		}
	}
	if t.kind == .Ident {
		n1 := peek(p, 1)
		if n1.kind == .Colon && peek(p, 2).kind == .Assign && n1.span.hi == peek(p, 2).span.lo {
			// `x := e` (Go): Zlang declares by assigning
			d := diag.error(p.sink, "Z0110", diag.span_join(n1.span, peek(p, 2).span), "Zlang declares a variable by assigning it: `%s = …`", text(p, t))
			diag.with_fix(d, "write `=`", diag.span_join(n1.span, peek(p, 2).span), "=", .Machine)
			p.toks[p.pos + 1].kind = .Newline // drop the `:` (re-read as `x = e`)
			p.toks[p.pos + 1] = p.toks[p.pos]
			advance(p)
			n1 = peek(p, 1)
		}
		if n1.kind == .Assign {
			advance(p)
			advance(p)
			v := parse_expr(p)
			if r, isr := v.v.(Record_E); isr && r.spread == nil && len(r.fields) == 0 && strings.contains(p.src[v.span.hi - p.base:], fmt.tprintf("%s[", text(p, t))) {
				// `counts = {}` then `counts[k] = …` (JavaScript's object as a dictionary): a map
				d := diag.error(p.sink, "Z0129", v.span, "`{{}}` is an empty record; `%s` is used as a map, which starts as `[:]`", text(p, t))
				diag.with_fix(d, "write `[:]`", v.span, "[:]", .Machine)
				v = new_expr(v.span, Call_E{callee = new_expr(v.span, Field_E{object = new_expr(v.span, Ident_E{name = "Map"}), name = "new", name_span = v.span})})
			}
			l := new(Let_S)
			l^ = Let_S{name = text(p, t), name_span = t.span, value = v, span = diag.span_join(t.span, v.span)}
			return l
		}
		if n1.kind == .Colon {
			// `name: Type = value`
			advance(p)
			advance(p)
			ann := parse_type(p)
			expect(p, .Assign, "after the annotated name (`total: Int = 0`)")
			v := parse_expr(p)
			l := new(Let_S)
			l^ = Let_S{name = text(p, t), name_span = t.span, value = v, ann = ann, span = diag.span_join(t.span, v.span)}
			return l
		}
		#partial switch n1.kind {
		case .PlusAssign, .MinusAssign, .StarAssign, .SlashAssign:
			name := text(p, t)
			opch := "+"
			op := Tok.Plus
			#partial switch n1.kind {
			case .MinusAssign: opch = "-"; op = .Minus
			case .StarAssign:  opch = "*"; op = .Star
			case .SlashAssign: opch = "/"; op = .Slash
			}
			d := diag.error(p.sink, "Z0103", n1.span, "Zlang has no `%s=`; write the assignment out", opch)
			diag.with_fix(d, fmt.tprintf("write `%s = %s %s ...`", name, name, opch), n1.span, fmt.tprintf("= %s %s", name, opch))
			advance(p)
			advance(p)
			rhs := parse_expr(p)
			lhs := new_expr(t.span, Ident_E{name = name})
			v := new_expr(diag.span_join(t.span, rhs.span), Binary_E{op = op, lhs = lhs, rhs = rhs})
			l := new(Let_S)
			l^ = Let_S{name = name, name_span = t.span, value = v, span = v.span}
			return l
		}
	}
	start := p.pos
	e := parse_expr(p)
	if m, ok := entry_update(p, e); ok do return m
	if c, isc := e.v.(Call_E); isc && len(c.args) == 1 {
		// `Collections.sort(words)` (Java): sorting in place is assigning the sorted list
		if f, isf := c.callee.v.(Field_E); isf && (f.name == "sort" || f.name == "reverse" || f.name == "shuffle") {
			if root, isr := f.object.v.(Ident_E); isr && root.name == "Collections" {
				if target, ist := c.args[0].v.(Ident_E); ist {
					repl := fmt.tprintf("%s = %s.%s()", target.name, target.name, f.name)
					d := diag.error(p.sink, "Z0111", e.span, "Zlang's lists don't change in place: `%s`", repl)
					diag.with_fix(d, fmt.tprintf("write `%s`", repl), e.span, repl, .Machine)
					value := new_expr(e.span, Call_E{callee = new_expr(e.span, Field_E{object = c.args[0], name = f.name, name_span = f.name_span})})
					return desugar_assign(p, c.args[0], value, e.span)
				}
			}
		}
	}
	if at(p, .Assign) {
		eq := advance(p)
		v := parse_expr(p)
		return desugar_assign(p, e, v, eq.span)
	}
	#partial switch peek(p).kind {
	case .PlusAssign, .MinusAssign, .StarAssign, .SlashAssign:
		// `counts[k] += 1`, `p.x -= dx`: the target written out, `counts[k] = counts[k] + 1`
		_, is_index := e.v.(Index_E)
		_, is_field := e.v.(Field_E)
		if !is_index && !is_field do break
		opt := advance(p)
		opch := "+"
		op := Tok.Plus
		#partial switch opt.kind {
		case .MinusAssign: opch = "-"; op = .Minus
		case .StarAssign:  opch = "*"; op = .Star
		case .SlashAssign: opch = "/"; op = .Slash
		}
		target := p.src[e.span.lo - p.base:e.span.hi - p.base]
		if !is_index {
			d := diag.error(p.sink, "Z0103", opt.span, "Zlang has no `%s=`; write the assignment out", opch)
			diag.with_fix(d, fmt.tprintf("write `%s = %s %s ...`", target, target, opch), opt.span, fmt.tprintf("= %s %s", target, opch))
		}
		rhs := parse_expr(p)
		// the target again, as the value read (its own nodes: the checker annotates them)
		after := p.pos
		marks := len(p.sink.diags)
		p.pos = start
		read := parse_expr(p)
		resize(&p.sink.diags, marks)
		p.pos = after
		v := new_expr(diag.span_join(e.span, rhs.span), Binary_E{op = op, lhs = read, rhs = rhs})
		if is_index {
			// `xs[i] += v` or `counts[k] += 1`: the checker writes it out by the target's type (a
			// map's missing key starts from zero, as in Python's counting idioms) and reports it
			ix := e.v.(Index_E)
			c := Call_E{callee = new_expr(e.span, Ident_E{name = "$index_compound"})}
			append(&c.args, ix.object, ix.index, v, new_expr(opt.span, Str_E{value = opch}))
			return desugar_assign(p, ix.object, new_expr(v.span, c), opt.span)
		}
		return desugar_assign(p, e, v, opt.span)
	}
	return e
}

// `a.b = v` → `a = { ...a, b: v }`;  `xs[i] = v` → `xs = list_set(xs, i, v)` (`m[k] = v` →
// `m = Map.set(m, k, v)`, chosen by the checker).
@(private)
desugar_assign :: proc(p: ^Parser, target, value: ^Expr, eq: Span) -> Stmt {
	#partial switch t in target.v {
	case Ident_E:
		l := new(Let_S)
		l^ = Let_S{name = t.name, name_span = target.span, value = value, span = diag.span_join(target.span, value.span)}
		return l
	case Field_E:
		r := Record_E{spread = t.object}
		append(&r.fields, Field_Init{name = t.name, span = t.name_span, value = value})
		return desugar_assign(p, t.object, new_expr(diag.span_join(target.span, value.span), r), eq)
	case Index_E:
		// `xs[i] = v` or `m[k] = v`: the checker picks `list_set` or `Map.set` by type
		c := Call_E{callee = new_expr(target.span, Ident_E{name = "$index_set"})}
		append(&c.args, t.object, t.index, value)
		return desugar_assign(p, t.object, new_expr(diag.span_join(target.span, value.span), c), eq)
	}
	d := diag.error(p.sink, "Z0118", eq, "only a variable, a field (`x.f = v`) or an index (`xs[i] = v`) can be assigned")
	diag.with_help(d, "use `==` to compare values")
	return target
}

// ---------------------------------------------------------------- expressions

@(private)
binary_prec :: proc(k: Tok) -> int {
	#partial switch k {
	case .Or: return 1
	case .And: return 2
	case .Eq, .Neq, .Lt, .Le, .Gt, .Ge: return 4
	case .PlusPlus: return 5
	case .DotDot, .DotDotEq: return 6
	case .Pipe: return 7
	case .Caret: return 8
	case .Amp: return 9
	case .Shl, .Shr, .Ushr: return 10
	case .Plus, .Minus, .PlusWrap, .MinusWrap: return 11
	case .Star, .Slash, .Percent, .StarWrap: return 12
	}
	return 0
}

// `>>` and `>>>` are lexed as adjacent `>` tokens, so that `List<List<Int>>` closes two
// type argument lists; in an expression they are shifts.
@(private)
shift_at :: proc(p: ^Parser) -> (Tok, int) {
	if peek(p).kind != .Gt || peek(p, 1).kind != .Gt || peek(p).span.hi != peek(p, 1).span.lo do return .EOF, 0
	if peek(p, 2).kind == .Gt && peek(p, 1).span.hi == peek(p, 2).span.lo do return .Ushr, 3
	return .Shr, 2
}

parse_expr :: proc(p: ^Parser) -> ^Expr {
	e := parse_binary(p, 1)
	if at(p, .Question) && peek(p, 1).kind == .Question && peek(p).span.hi == peek(p, 1).span.lo {
		// `a ?? b` (C#, JavaScript, Swift, Kotlin's `?:`): Zlang's absence is an `Option`,
		// and `xs[i] ?? d` means the index may be missing
		q := advance(p)
		advance(p)
		skip_nl(p)
		b := parse_binary(p, 1)
		src :: proc(p: ^Parser, x: ^Expr) -> string {return p.src[x.span.lo - p.base:x.span.hi - p.base]}
		recv := e
		repl: string
		if ix, isix := e.v.(Index_E); isix {
			get := Call_E{callee = new_expr(e.span, Field_E{object = ix.object, name = "get", name_span = e.span})}
			append(&get.args, ix.index)
			recv = new_expr(e.span, get)
			repl = fmt.tprintf("%s.get(%s).unwrapOr(%s)", src(p, ix.object), src(p, ix.index), src(p, b))
		} else {
			lhs := src(p, e)
			if _, isbin := e.v.(Binary_E); isbin do lhs = fmt.tprintf("(%s)", lhs)
			repl = fmt.tprintf("%s.unwrapOr(%s)", lhs, src(p, b))
		}
		d := diag.error(p.sink, "Z0110", Span{q.span.lo, q.span.lo + 2}, "Zlang has no `??`: a value that may be absent is an `Option`, and its default is `unwrapOr`")
		diag.with_fix(d, fmt.tprintf("write `%s`", repl), diag.span_join(e.span, b.span), repl, .Machine)
		c := Call_E{callee = new_expr(diag.span_join(e.span, b.span), Field_E{object = recv, name = "unwrapOr", name_span = q.span})}
		append(&c.args, b)
		return new_expr(diag.span_join(e.span, b.span), c)
	}
	if at(p, .Question) && peek(p, 1).kind != .Newline {
		// `c ? a : b` (C, JavaScript): Zlang's conditional is an expression already
		q := advance(p)
		a := parse_binary(p, 1)
		if !accept(p, .Colon) {
			diag.error(p.sink, "Z0110", q.span, "Zlang has no `?:`: write `if c then a else b end`")
			return e
		}
		b := parse_binary(p, 1)
		src :: proc(p: ^Parser, x: ^Expr) -> string {return p.src[x.span.lo - p.base:x.span.hi - p.base]}
		d := diag.error(p.sink, "Z0110", q.span, "Zlang has no `?:`: `if` is an expression")
		diag.with_fix(d, "write `if … then … else … end`", diag.span_join(e.span, b.span), fmt.tprintf("if %s then %s else %s end", src(p, e), src(p, a), src(p, b)), .Machine)
		return new_expr(diag.span_join(e.span, b.span), If_E{cond = e, then_b = a, else_b = b})
	}
	return e
}

@(private)
parse_binary :: proc(p: ^Parser, min_prec: int) -> ^Expr {
	lhs := parse_unary(p, min_prec)
	for {
		k := peek(p).kind
		// a line starting with a binary operator continues the expression
		if k == .Newline && binary_prec(peek(p, 1).kind) > 0 && peek(p, 1).kind != .Minus && !pipe_arm_line(p, p.pos + 1) {
			skip_nl(p)
			k = peek(p).kind
		}
		shift, ntok := shift_at(p)
		if ntok > 0 do k = shift
		if k == .Star && peek(p, 1).kind == .Star && peek(p).span.hi == peek(p, 1).span.lo && 13 >= min_prec {
			// `a ** b` (Python, JavaScript): a power is `a.pow(b)`
			star := advance(p)
			advance(p)
			rhs := parse_binary(p, 13) // right-associative, tighter than `*`
			lhs_src := p.src[lhs.span.lo - p.base:lhs.span.hi - p.base]
			// the parentheses the source had around the base are part of it
			if lhs.span.lo > p.base && p.src[lhs.span.lo - p.base - 1] == '(' && int(lhs.span.hi - p.base) < len(p.src) && p.src[lhs.span.hi - p.base] == ')' {
				lhs_src = fmt.tprintf("(%s)", lhs_src)
				lhs.span = Span{lhs.span.lo - 1, lhs.span.hi + 1}
			} else if !(strings.has_prefix(lhs_src, "(") && strings.has_suffix(lhs_src, ")")) {
				#partial switch _ in lhs.v {
				case Ident_E, Call_E, Field_E, Int_E, Float_E, Index_E:
				case: lhs_src = fmt.tprintf("(%s)", lhs_src)
				}
			}
			rhs_src := p.src[rhs.span.lo - p.base:rhs.span.hi - p.base]
			span := diag.span_join(lhs.span, rhs.span)
			repl := fmt.tprintf("%s.pow(%s)", lhs_src, rhs_src)
			d := diag.error(p.sink, "Z0103", Span{star.span.lo, star.span.hi + 1}, "Zlang has no `**`: a power is `%s`", repl)
			diag.with_fix(d, fmt.tprintf("write `%s`", repl), span, repl, .Machine)
			c := Call_E{callee = new_expr(span, Field_E{object = lhs, name = "pow", name_span = star.span})}
			append(&c.args, rhs)
			lhs = new_expr(span, c)
			continue
		}
		if k == .Lt && peek(p, 1).kind == .Minus && peek(p).span.hi == peek(p, 1).span.lo && min_prec <= 1 {
			// `ch <- v` (Go): sending is `ch.send(v)`
			lt := advance(p)
			advance(p)
			rhs := parse_expr(p)
			lhs_src := p.src[lhs.span.lo - p.base:lhs.span.hi - p.base]
			rhs_src := p.src[rhs.span.lo - p.base:rhs.span.hi - p.base]
			span := diag.span_join(lhs.span, rhs.span)
			d := diag.error(p.sink, "Z0103", Span{lt.span.lo, lt.span.hi + 1}, "Zlang sends to a channel with `%s.send(…)`", lhs_src)
			diag.with_fix(d, fmt.tprintf("write `%s.send(%s)`", lhs_src, rhs_src), span, fmt.tprintf("%s.send(%s)", lhs_src, rhs_src), .Machine)
			c := Call_E{callee = new_expr(span, Field_E{object = lhs, name = "send", name_span = lt.span})}
			append(&c.args, rhs)
			return new_expr(span, c)
		}
		if k == .Ident && text(p, peek(p)) == "as" && (peek(p, 1).kind == .Ident || peek(p, 1).kind == .Upper) && 14 >= min_prec {
			// `n as f64` (Rust): a conversion; which one depends on the value's type, so the
			// checker writes it (`n.toFloat()`, `x.toInt()`, or nothing)
			as_tok := advance(p)
			ty := advance(p)
			span := diag.span_join(lhs.span, ty.span)
			c := Call_E{callee = new_expr(as_tok.span, Ident_E{name = "$cast"})}
			append(&c.args, lhs, new_expr(ty.span, Str_E{value = foreign_prim(text(p, ty))}))
			lhs = new_expr(span, c)
			continue
		}
		if k == .Ident && text(p, peek(p)) == "is" && 4 >= min_prec {
			// `x is None`, `x is not None` (Python): Zlang compares values with `==` and `!=`
			is_tok := peek(p)
			negated := peek(p, 1).kind == .Not
			last := negated ? peek(p, 1) : is_tok
			span := diag.span_join(is_tok.span, last.span)
			op_text := negated ? "!=" : "=="
			d := diag.error(p.sink, "Z0103", span, "Zlang compares with `%s`, not `%s`", op_text, negated ? "is not" : "is")
			diag.with_fix(d, fmt.tprintf("write `%s`", op_text), span, op_text, .Machine)
			advance(p)
			if negated do advance(p)
			// re-read as the operator
			p.pos -= 1
			p.toks[p.pos] = Token{kind = negated ? .Neq : .Eq, span = span}
			k = p.toks[p.pos].kind
		}
		prec := binary_prec(k)
		if prec == 0 || prec < min_prec do break
		op := advance(p)
		if ntok > 0 {
			for _ in 1 ..< ntok do op.span = diag.span_join(op.span, advance(p).span)
			op.kind = shift
		}
		if op.kind == .PlusPlus && (at(p, .Newline) || at(p, .EOF) || at(p, .End)) {
			d := diag.error(p.sink, "Z0103", op.span, "Zlang has no `++` increment; `++` concatenates strings and lists")
			if id, ok := lhs.v.(Ident_E); ok {
				diag.with_fix(d, fmt.tprintf("write `%s = %s + 1`", id.name, id.name), diag.span_join(lhs.span, op.span), fmt.tprintf("%s = %s + 1", id.name, id.name))
			}
			return lhs
		}
		skip_nl(p)
		next_min := prec + 1
		rhs := parse_binary(p, next_min)
		if op.kind == .Star {
			// `10 * time.Millisecond` (Go): `Duration.ms(10)`
			if unit := go_time_unit(p, rhs); unit != "" {
				n_src := p.src[lhs.span.lo - p.base:lhs.span.hi - p.base]
				span := diag.span_join(lhs.span, rhs.span)
				repl := fmt.tprintf("Duration.%s(%s)", unit, n_src)
				d := diag.error(p.sink, "Z0201", rhs.span, "a duration is written `%s`", repl)
				diag.with_fix(d, fmt.tprintf("write `%s`", repl), span, repl, .Machine)
				c := Call_E{callee = new_expr(span, Field_E{object = new_expr(span, Ident_E{name = "Duration"}), name = unit, name_span = rhs.span})}
				append(&c.args, lhs)
				lhs = new_expr(span, c)
				continue
			}
		}
		if op.kind == .DotDot || op.kind == .DotDotEq {
			// a..b  →  Range(a, b)   (a..=b → Range(a, b + 1))
			hi := rhs
			if op.kind == .DotDotEq {
				one := new_expr(rhs.span, Int_E{value = 1})
				hi = new_expr(rhs.span, Binary_E{op = .Plus, lhs = rhs, rhs = one})
			}
			c := Call_E{callee = new_expr(op.span, Ident_E{name = "Range"})}
			append(&c.args, lhs, hi)
			lhs = new_expr(diag.span_join(lhs.span, rhs.span), c)
			continue
		}
		lhs = new_expr(diag.span_join(lhs.span, rhs.span), Binary_E{op = op.kind, lhs = lhs, rhs = rhs})
		if _, nshift := shift_at(p); prec == 4 && binary_prec(peek(p).kind) == 4 && nshift == 0 {
			d := diag.error(p.sink, "Z0119", peek(p).span, "comparisons do not chain")
			diag.with_help(d, "write `a < b and b < c`")
		}
	}
	return lhs
}

@(private)
parse_unary :: proc(p: ^Parser, min_prec: int) -> ^Expr {
	t := peek(p)
	#partial switch t.kind {
	case .Star:
		// `*m.entry(k).or_insert(0) += 1`, `*p` (Rust, C): a dereference is the value itself
		if peek(p, 1).kind == .Ident && t.span.hi == peek(p, 1).span.lo {
			advance(p)
			d := diag.error(p.sink, "Z0103", t.span, "Zlang has no dereference: a value is used as it is")
			diag.with_fix(d, "remove `*`", t.span, "", .Machine)
			return parse_unary(p, min_prec)
		}
	case .Amp:
		// `&x` (Go, C, Rust): Zlang passes values; a `WaitGroup` argument goes altogether
		advance(p)
		x := parse_unary(p, 9)
		d := diag.error(p.sink, "Z0103", t.span, "Zlang has no pointers: pass the value itself")
		diag.with_fix(d, "remove `&`", t.span, "", .Machine)
		return x
	case .Lt:
		// `<-ch` (Go): receiving from a channel is `ch.receive()`
		if peek(p, 1).kind == .Minus && t.span.hi == peek(p, 1).span.lo {
			advance(p)
			advance(p)
			ch := parse_unary(p, 9)
			chs := p.src[ch.span.lo - p.base:ch.span.hi - p.base]
			span := diag.span_join(t.span, ch.span)
			d := diag.error(p.sink, "Z0103", Span{t.span.lo, t.span.hi + 1}, "Zlang receives from a channel with `%s.receive()`", chs)
			diag.with_fix(d, fmt.tprintf("write `%s.receive()`", chs), span, fmt.tprintf("%s.receive()", chs), .Machine)
			return new_expr(span, Call_E{callee = new_expr(span, Field_E{object = ch, name = "receive", name_span = t.span})})
		}
	case .Not:
		advance(p)
		e := parse_binary(p, 3)
		return new_expr(diag.span_join(t.span, e.span), Unary_E{op = .Not, operand = e})
	case .Bang:
		advance(p)
		d := diag.error(p.sink, "Z0103", t.span, "Zlang uses `not`, not `!`")
		diag.with_fix(d, "use `not `", t.span, "not ")
		e := parse_binary(p, 3)
		return new_expr(diag.span_join(t.span, e.span), Unary_E{op = .Not, operand = e})
	case .Tilde:
		advance(p)
		e := parse_unary(p, 13)
		return new_expr(diag.span_join(t.span, e.span), Unary_E{op = .Tilde, operand = e})
	case .Minus:
		advance(p)
		e := parse_unary(p, 13)
		if lit, ok := e.v.(Int_E); ok {
			e.v = Int_E{value = -lit.value}
			e.span = diag.span_join(t.span, e.span)
			return e
		}
		if lit, ok := e.v.(Float_E); ok {
			e.v = Float_E{value = -lit.value}
			e.span = diag.span_join(t.span, e.span)
			return e
		}
		return new_expr(diag.span_join(t.span, e.span), Unary_E{op = .Minus, operand = e})
	}
	return parse_postfix(p)
}

@(private)
parse_postfix :: proc(p: ^Parser) -> ^Expr {
	e := parse_primary(p)
	for {
		k := peek(p).kind
		if k == .Newline && peek(p, 1).kind == .Dot {
			skip_nl(p)
			k = .Dot
		}
		#partial switch k {
		case .Dot:
			advance(p)
			if at(p, .Int) || (at(p, .Float) && tuple_path(text(p, peek(p)))) {
				// `pair.0`: a tuple's fields are `_0`, `_1`, … (`t.0.1` lexes `0.1` as one number)
				t := advance(p)
				parts := strings.split(text(p, t), ".", context.temp_allocator)
				lo := t.span.lo
				for part in parts {
					sp := Span{lo, lo + u32(len(part))}
					e = new_expr(diag.span_join(e.span, sp), Field_E{object = e, name = fmt.aprintf("_%s", part), name_span = sp})
					lo += u32(len(part)) + 1
				}
				continue
			}
			_, alias_obj := e.v.(Ident_E) // `net.Log.line(…)`: an imported module's effect
			if at(p, .Upper) && (peek(p, 1).kind != .Dot || alias_obj) {
				// `strings.Split(…)`, `p.Age` (Go's exported names are capitalized): read as
				// written, so the checker can name the Zlang form
				u := advance(p)
				e = new_expr(diag.span_join(e.span, u.span), Field_E{object = e, name = text(p, u), name_span = u.span})
				continue
			}
			name := expect_field_name(p, "after `.`")
			fname := text(p, name)
			if at(p, .Colon) && peek(p, 1).kind == .Colon && peek(p, 2).kind == .Lt {
				// `s.parse::<f64>()`, `collect::<Vec<_>>()` (Rust's turbofish): the type is
				// known from the value, or the method says it (`toFloat`)
				c1 := advance(p)
				advance(p)
				advance(p)
				ty_lo := peek(p).span.lo
				depth := 1
				for !at(p, .EOF) {
					if at(p, .Lt) do depth += 1
					if at(p, .Gt) {
						depth -= 1
						if depth == 0 do break
					}
					advance(p)
				}
				ty := strings.trim_space(p.src[ty_lo - p.base:peek(p).span.lo - p.base])
				gt := advance(p)
				repl_name := fname
				if fname == "parse" {
					switch foreign_prim(ty) {
					case "Float": repl_name = "toFloat"
					case "Int":   repl_name = "toInt"
					}
				}
				d := diag.error(p.sink, "Z0110", Span{c1.span.lo, gt.span.hi}, "Zlang has no turbofish: %s", repl_name != fname ? fmt.tprintf("`%s` gives the `%s`", repl_name, foreign_prim(ty)) : "the type is inferred")
				diag.with_fix(d, fmt.tprintf("write `.%s`", repl_name), Span{name.span.lo, gt.span.hi}, repl_name, .Machine)
				fname = repl_name
			}
			e = new_expr(diag.span_join(e.span, name.span), Field_E{object = e, name = fname, name_span = name.span})
		case .LParen:
			open := advance(p)
			c := Call_E{callee = e}
			prev_arg_hi: u32
			skip_nl(p)
			named := Record_E{}
			named_start: Span
			for !at(p, .RParen) && !at(p, .EOF) {
				if at(p, .Ident) && peek(p, 1).kind == .Assign && peek(p, 2).kind != .Assign {
					// `sort(key=f)` (Python's keyword arguments): Zlang names arguments with `:`
					eq := peek(p, 1)
					d := diag.error(p.sink, "Z0110", eq.span, "named arguments are written `%s: value`", text(p, peek(p)))
					diag.with_fix(d, "write `: `", Span{peek(p).span.hi, peek(p, 2).span.lo}, ": ", .Machine)
					p.toks[p.pos + 1].kind = .Colon // parse it as the named argument it is
				}
				if at(p, .Ident) && peek(p, 1).kind == .Colon {
					// named arguments are a trailing record: f(a, gap: 12) means f(a, { gap: 12 })
					n := advance(p)
					advance(p)
					if len(named.fields) == 0 do named_start = n.span
					append(&named.fields, Field_Init{name = text(p, n), span = n.span, value = parse_expr(p)})
				} else {
					if len(named.fields) > 0 {
						diag.error(p.sink, "Z0120", peek(p).span, "positional arguments must come before named ones")
					}
					arg_lo := peek(p).span.lo
					wg_arg := (at(p, .Amp) && peek(p, 1).kind == .Ident && text(p, peek(p, 1)) in p.waitgroups) || (at(p, .Ident) && text(p, peek(p)) in p.waitgroups && (peek(p, 1).kind == .Comma || peek(p, 1).kind == .RParen))
					marks := len(p.sink.diags)
					arg := parse_expr(p)
					if wg_arg {
						// `&wg` (Go): the callee's `WaitGroup` parameter is gone, and so is this
						resize(&p.sink.diags, marks)
						lo, hi := arg_lo, arg.span.hi
						if len(c.args) > 0 do lo = prev_arg_hi
						else if at(p, .Comma) do hi = peek(p, 1).span.lo
						d := diag.error(p.sink, "Z0111", Span{arg_lo, arg.span.hi}, "Zlang has no `WaitGroup`: the scope a fiber runs in waits for it")
						diag.with_fix(d, "remove the argument", Span{lo, hi}, "", .Machine)
					} else {
						append(&c.args, arg)
						prev_arg_hi = arg.span.hi
					}
				}
				skip_nl(p)
				if !accept(p, .Comma) do break
				skip_nl(p)
			}
			if len(named.fields) > 0 {
				append(&c.args, new_expr(diag.span_join(named_start, prev_span(p)), named))
			}
			if len(c.args) > 0 && len(named.fields) == 0 && at(p, .RParen) {
				// `xs.forEach(x => { … })`: the last argument's block is the call's `do` block
				last := c.args[len(c.args) - 1]
				if ab, isab := p.arrow_blocks[last]; isab && ab.diag < len(p.sink.diags) {
					rp := peek(p)
					// from the end of the argument before it (or the `(`), through the `{`
					start := len(c.args) > 1 ? c.args[len(c.args) - 2].span.hi : open.span.lo
					head := len(c.args) > 1 ? ")" : ""
					f := diag.Fix{title = "write the block as `do |…| … end`", applicability = .Machine}
					params := strings.trim_space(ab.params)
					header := params == "" ? " do" : fmt.tprintf(" do |%s|", params)
					append(&f.edits, diag.Edit{Span{start, ab.brace.hi}, fmt.tprintf("%s%s", head, header)}, diag.Edit{Span{ab.close.lo, rp.span.hi}, "end"})
					d := &p.sink.diags[ab.diag]
					clear(&d.fixes)
					append(&d.fixes, f)
				}
			}
			close := expect(p, .RParen, "to close the argument list")
			e = new_expr(diag.span_join(e.span, close.span), c)
		case .Question:
			// `f()?` (Rust): propagate a failure; a `?` with a space before it is a hole
			q := peek(p)
			if q.span.lo != e.span.hi do return e
			advance(p)
			c := Call_E{callee = new_expr(q.span, Ident_E{name = "$try"})}
			append(&c.args, e)
			e = new_expr(diag.span_join(e.span, q.span), c)
		case .LBracket:
			open := advance(p)
			if at(p, .Colon) || slice_ahead(p) {
				e = foreign_slice(p, e, open)
				continue
			}
			idx := parse_expr(p)
			close := expect(p, .RBracket, "to close the index")
			e = new_expr(diag.span_join(e.span, close.span), Index_E{object = e, index = idx})
		case .Do:
			blk := parse_do(p)
			if c, ok := &e.v.(Call_E); ok {
				append(&c.args, blk)
				e.span = diag.span_join(e.span, blk.span)
			} else {
				c := Call_E{callee = e}
				append(&c.args, blk)
				e = new_expr(diag.span_join(e.span, blk.span), c)
			}
		case:
			return e
		}
	}
}

// A handler reference (`Postgres(url)`) or a handler value (`db`, `makeDb(url)`).
@(private)
parse_handler_item :: proc(p: ^Parser, h: ^Handle_E) -> bool {
	if at(p, .Upper) {
		t := advance(p)
		r := Handler_Ref{name = text(p, t), span = t.span}
		if accept(p, .LParen) {
			for !at(p, .RParen) && !at(p, .EOF) {
				append(&r.args, parse_expr(p))
				if !accept(p, .Comma) do break
			}
			close := expect(p, .RParen, "")
			r.span = diag.span_join(t.span, close.span)
		}
		append(&h.items, r)
		return true
	}
	if at(p, .Ident) && peek(p, 1).kind == .Dot && peek(p, 2).kind == .Upper {
		// `with net.Quiet`: a named handler of an imported module
		a := advance(p)
		advance(p)
		t := advance(p)
		r := Handler_Ref{name = fmt.aprintf("%s.%s", text(p, a), text(p, t)), span = diag.span_join(a.span, t.span)}
		if accept(p, .LParen) {
			for !at(p, .RParen) && !at(p, .EOF) {
				append(&r.args, parse_expr(p))
				if !accept(p, .Comma) do break
			}
			close := expect(p, .RParen, "")
			r.span = diag.span_join(a.span, close.span)
		}
		append(&h.items, r)
		return true
	}
	if at(p, .Ident) {
		// a handler value: a name, a call or a field (`with db`, `with makeDb(url)`)
		t := peek(p)
		x := parse_postfix(p)
		append(&h.items, Handler_Val{name = text(p, t), span = x.span, value = x})
		return true
	}
	return false
}

// `use` flattens a callback (spec §2.4). It takes the rest of the enclosing block:
//   use expr               →  expr do <rest> end
//   use a, b = expr        →  expr do |a, b| <rest> end
//   use handle H1, h2      →  handle <rest> with H1 h2 end
@(private)
parse_use :: proc(p: ^Parser, terms: Terminators, arm_mode: bool) -> ^Expr {
	start := advance(p)
	if at(p, .Handle) {
		advance(p)
		h := Handle_E{}
		for !at(p, .Newline) && !at(p, .EOF) {
			if !parse_handler_item(p, &h) {
				d := diag.error(p.sink, "Z0110", peek(p).span, "`use handle` takes handler names and handler values: `use handle Postgres(url), cache`")
				diag.with_help(d, "inline clauses (`fn Fail.raise(e) ... end`) belong in a visible `handle ... with ... end`, where the handled code is in view")
				skip_line(p)
				break
			}
			accept(p, .Comma)
		}
		head_end := prev_span(p)
		rest := parse_use_rest(p, terms, arm_mode, start.span)
		h.body = rest
		return new_expr(diag.span_join(start.span, head_end), h)
	}
	params: [dynamic]Param
	// `use a, b = expr`: names, then `=`
	i := 0
	for peek(p, i).kind == .Ident && (peek(p, i + 1).kind == .Comma || peek(p, i + 1).kind == .Assign) {
		if peek(p, i + 1).kind == .Assign {
			for j := 0; j <= i; j += 2 {
				t := peek(p, j)
				append(&params, Param{name = text(p, t), span = t.span})
			}
			for _ in 0 ..= i + 1 do advance(p)
			break
		}
		i += 2
	}
	e := parse_expr(p)
	head_end := prev_span(p)
	rest := parse_use_rest(p, terms, arm_mode, start.span)
	lam := new_expr(rest.span, Lambda_E{params = params, body = rest, is_block = true, from_use = true})
	if c, ok := &e.v.(Call_E); ok {
		append(&c.args, lam)
	} else {
		c := Call_E{callee = e}
		append(&c.args, lam)
		e = new_expr(e.span, c)
	}
	e.span = diag.span_join(start.span, head_end)
	return e
}

@(private)
parse_use_rest :: proc(p: ^Parser, terms: Terminators, arm_mode: bool, use_span: Span) -> ^Expr {
	end_of_stmt(p)
	rest := parse_block_ex(p, terms, arm_mode)
	if b, ok := rest.v.(Block_E); ok && len(b.stmts) == 0 {
		d := diag.error(p.sink, "Z0128", use_span, "`use` needs code after it in the same block: that code becomes its body")
		diag.with_help(d, "call it directly instead: `f() do ... end`, or move the statements that should run inside it below the `use`")
	}
	return rest
}

is_keyword_text :: proc(w: string) -> bool {
	if _, is_kw := keyword(w); is_kw do return true
	return w == "true" || w == "false" || w == "and" || w == "or" || w == "not"
}

// A field name: an identifier, or a keyword, since data often has fields like `end`, `type`
// or `match` (JSON, protocols) and a field position can't be confused with the keyword.
@(private)
expect_field_name :: proc(p: ^Parser, what: string) -> Token {
	t := peek(p)
	if t.kind != .Ident {
		if is_keyword_text(text(p, t)) do return advance(p)
	}
	return expect(p, .Ident, what)
}

@(private)
parse_do :: proc(p: ^Parser) -> ^Expr {
	start := expect(p, .Do, "")
	lam := Lambda_E{is_block = true}
	// `|(path, size)|`: a tuple parameter destructured into names (Rust's closures)
	unpack: [dynamic]Let_S
	unpack.allocator = context.temp_allocator
	if accept(p, .Pipe) {
		if at(p, .LParen) {
			open := advance(p)
			hidden := fmt.aprintf("$tuple%d", open.span.lo)
			i := 0
			for at(p, .Ident) {
				n := advance(p)
				field := new_expr(n.span, Field_E{object = new_expr(n.span, Ident_E{name = hidden}), name = fmt.aprintf("_%d", i), name_span = n.span})
				append(&unpack, Let_S{name = text(p, n), name_span = n.span, value = field, span = n.span})
				i += 1
				if !accept(p, .Comma) do break
			}
			expect(p, .RParen, "to close the tuple parameter")
			append(&lam.params, Param{name = hidden, span = open.span})
		} else {
			lam.params = parse_params(p, .Pipe)
		}
		expect(p, .Pipe, "to close the block parameters")
	}
	lam.body = parse_block(p, {.End})
	if len(unpack) > 0 {
		if b, isb := &lam.body.v.(Block_E); isb {
			stmts: [dynamic]Stmt
			for u in unpack {
				l := new(Let_S)
				l^ = u
				append(&stmts, l)
			}
			for st in b.stmts do append(&stmts, st)
			b.stmts = stmts
		}
	}
	e := expect(p, .End, "to close the `do` block")
	return new_expr(diag.span_join(start.span, e.span), lam)
}

@(private)
is_lambda_parens :: proc(p: ^Parser) -> bool {
	return is_lambda_parens_at(p, p.pos)
}

// Whether token `start` is the `(` of a lambda's parameter list: `(a, b) =>`.
@(private)
is_lambda_parens_at :: proc(p: ^Parser, start: int) -> bool {
	if start >= len(p.toks) || p.toks[start].kind != .LParen do return false
	depth := 0
	for i := start; i < len(p.toks); i += 1 {
		#partial switch p.toks[i].kind {
		case .LParen: depth += 1
		case .RParen:
			depth -= 1
			if depth == 0 do return i + 1 < len(p.toks) && p.toks[i + 1].kind == .FatArrow
		case .EOF, .Newline: return false
		}
	}
	return false
}

@(private)
parse_primary :: proc(p: ^Parser) -> ^Expr {
	soften(p)
	t := peek(p)
	#partial switch t.kind {
	case .Int:
		advance(p)
		s, _ := strings.replace_all(text(p, t), "_", "", context.temp_allocator)
		v, ok := strconv.parse_i64(s)
		if !ok && len(s) > 2 && s[0] == '0' && (s[1] == 'x' || s[1] == 'b' || s[1] == 'o') {
			// a hex, binary or octal literal is a 64-bit pattern: 0xffff_ffff_ffff_ffff is -1,
			// as in Java (spec §2.1); a decimal literal must fit in `Int`
			if u, uok := strconv.parse_u64(s); uok {
				v = i64(u)
				ok = true
			}
		}
		if !ok do diag.error(p.sink, "Z0106", t.span, "integer literal does not fit in 64 bits")
		return new_expr(t.span, Int_E{value = v})
	case .Float:
		advance(p)
		s, _ := strings.replace_all(text(p, t), "_", "", context.temp_allocator)
		v, _ := strconv.parse_f64(s)
		return new_expr(t.span, Float_E{value = v})
	case .String:
		advance(p)
		return parse_string_lit(p, t)
	case .True:
		advance(p)
		return new_expr(t.span, Bool_E{value = true})
	case .False:
		advance(p)
		return new_expr(t.span, Bool_E{value = false})
	case .Ident:
		w := text(p, t)
		if peek(p, 1).kind == .FatArrow {
			advance(p)
			advance(p)
			lam := Lambda_E{}
			append(&lam.params, Param{name = w, span = t.span})
			if blk := arrow_body(p, &lam, t.span.lo, w); blk != nil do return blk
			return new_expr(diag.span_join(t.span, lam.body.span), lam)
		}
		if w == "async" && (is_lambda_parens_at(p, p.pos + 1) || peek(p, 1).kind == .FatArrow) {
			// `async (x) => …`: any function may wait, so the marker just goes
			n := peek(p, 1)
			advance(p)
			d := diag.error(p.sink, "Z0111", t.span, "Zlang has no `async` functions: any function may wait")
			diag.with_fix(d, "remove `async`", Span{t.span.lo, n.span.lo}, "", .Machine)
			return parse_primary(p)
		}
		if w == "async" && starts_operand(peek(p, 1).kind) {
			// `async work(x)` (a promise): Zlang's deferred computation is the block `=> work(x)`,
			// which `Async.all`, `Async.spawn` and `Async.race` take
			n := peek(p, 1)
			advance(p)
			d := diag.error(p.sink, "Z0111", t.span, "Zlang has no `async` expressions: a computation to run later is a block, `=> …`")
			diag.with_help(d, "run blocks concurrently with `Async.all([=> a(), => b()])` or `Async.spawn(=> work())` inside `Async.scope`")
			diag.with_fix(d, "write `=>`", Span{t.span.lo, n.span.lo}, "=> ", .Machine)
			lam := Lambda_E{}
			lam.body = parse_expr(p)
			return new_expr(diag.span_join(t.span, lam.body.span), lam)
		}
		if w == "assert" && starts_operand(peek(p, 1).kind) && !(peek(p, 1).kind == .LParen && peek(p, 1).span.lo == t.span.hi) {
			// `assert a == b` (Python): Zlang's are calls, `assertEq(a, b)` (its failure shows both)
			return python_assert(p)
		}
		if w == "await" && starts_operand(peek(p, 1).kind) {
			// `x = await fetch()`: waiting is transparent in Zlang
			n := peek(p, 1)
			advance(p)
			d := diag.error(p.sink, "Z0111", t.span, "Zlang has no `await`: a call that waits suspends only its fiber, so just call it")
			diag.with_fix(d, "remove `await`", Span{t.span.lo, n.span.lo}, "", .Machine)
			return parse_primary(p)
		}
		if w == "lambda" && (peek(p, 1).kind == .Ident || peek(p, 1).kind == .Colon) {
			// Python's `lambda x, y: body` is `(x, y) => body`
			advance(p)
			lam := Lambda_E{}
			names: [dynamic]string
			names.allocator = context.temp_allocator
			for at(p, .Ident) {
				pt := advance(p)
				append(&lam.params, Param{name = text(p, pt), span = pt.span})
				append(&names, text(p, pt))
				if !accept(p, .Comma) do break
			}
			colon := expect(p, .Colon, "after the `lambda` parameters")
			head := "=>"
			if len(names) == 1 do head = fmt.tprintf("%s =>", names[0])
			else if len(names) > 1 do head = fmt.tprintf("(%s) =>", strings.join(names[:], ", ", context.temp_allocator))
			d := diag.error(p.sink, "Z0111", t.span, "Zlang has no `lambda`: write `%s ...`", head)
			diag.with_fix(d, fmt.tprintf("write `%s`", head), Span{t.span.lo, colon.span.hi}, head, .Machine)
			skip_nl(p)
			lam.body = parse_expr(p)
			return new_expr(diag.span_join(t.span, lam.body.span), lam)
		}
		if (w == "f" || w == "s" || w == "$") && peek(p, 1).kind == .String && peek(p, 1).span.lo == t.span.hi {
			// `f"x = {x}"` (Python), `s"…"` (Scala): every Zlang string interpolates
			advance(p)
			d := diag.error(p.sink, "Z0110", t.span, "Zlang strings interpolate by themselves: drop the `%s`", w)
			diag.with_fix(d, fmt.tprintf("remove `%s`", w), t.span, "", .Machine)
			return parse_primary(p)
		}
		if w == "for" {
			if _, _, _, isfe := for_each_header(p); isfe do return foreign_for_in(p)
		}
		if w == "switch" && switch_opener(p) > p.pos + 1 {
			return foreign_switch(p)
		}
		if w == "while" && peek(p, 1).kind != .LParen || w == "while" && peek(p, 1).kind == .LParen && foreign_while_ahead(p) {
			if e, ok := foreign_while(p); ok do return e
		}
		if w == "try" && peek(p, 1).kind == .LBrace && peek(p, 2).kind == .Newline {
			return foreign_try(p)
		}
		if w == "for" && peek(p, 1).kind != .LParen {
			// `for i := 0; i < n; i++ {` (Go): the same three clauses without parentheses
			if parts, base, ok := go_for_parts(p, t); ok {
				header := fmt.tprintf("for(%s%s%s) do |%s|", parts.lo, parts.op, parts.hi, parts.name)
				{
					kw := advance(p)
					d := diag.error(p.sink, "Z0110", kw.span, "Zlang has no three-clause `for`: write `%s`", header)
					diag.with_help(d, "over a list: `xs.each do |x| ... end`; while a condition holds: `while(=> cond) do ... end`")
					fix := diag.Fix{title = fmt.tprintf("rewrite as `%s`", header), applicability = .Machine}
					for !at(p, .LBrace) && !at(p, .EOF) do advance(p)
					open := advance(p)
					append(&fix.edits, diag.Edit{Span{kw.span.lo, open.span.hi}, header})
					// the body is parsed as the loop's (so what it holds is reported, and
					// rewritten, in this same pass)
					body := parse_block(p, {.RBrace})
					close := expect(p, .RBrace, "to close the `for` body")
					append(&fix.edits, diag.Edit{close.span, "end"})
					append(&d.fixes, fix)
					sub_expr :: proc(p: ^Parser, text: string, off: u32) -> ^Expr {
						sub := Parser{src = text, sink = p.sink, base = off}
						sub.toks = lex(text, p.sink, off)
						return parse_expr(&sub)
					}
					lo := sub_expr(p, parts.lo, p.base + u32(base + parts.lo_off))
					hi := sub_expr(p, parts.hi, p.base + u32(base + parts.hi_off))
					if parts.op == "..=" {
						one := new_expr(hi.span, Int_E{value = 1})
						hi = new_expr(hi.span, Binary_E{op = .Plus, lhs = hi, rhs = one})
					}
					r := Call_E{callee = new_expr(kw.span, Ident_E{name = "Range"})}
					append(&r.args, lo, hi)
					lam := Lambda_E{is_block = true, body = body}
					append(&lam.params, Param{name = parts.name, span = kw.span})
					loop := Call_E{callee = new_expr(kw.span, Ident_E{name = "for"})}
					append(&loop.args, new_expr(kw.span, r), new_expr(body.span, lam))
					// the header's semicolons are covered by this rewrite
					for i := len(p.sink.diags) - 1; i >= 0; i -= 1 {
						x := p.sink.diags[i]
						if x.code == "Z0105" && x.span.lo > kw.span.lo && x.span.hi <= open.span.lo {
							ordered_remove(&p.sink.diags, i)
							p.sink.error_count -= 1
						}
					}
					return new_expr(diag.span_join(kw.span, close.span), loop)
				}
			}
		}
		if w == "for" && peek(p, 1).kind == .LParen && c_style_for(p) {
			// `for (i = 0; i < n; i++) { … }`: report once, skip the header and the braces
			t := advance(p)
			d := diag.error(p.sink, "Z0110", t.span, "Zlang has no C-style `for`: write `for(0..n) do |i| ... end`")
			diag.with_help(d, "over a list: `xs.each do |x| ... end`; while a condition holds: `while(=> cond) do ... end`")
			lparen := peek(p).span
			rparen := lparen
			depth := 0
			for !at(p, .EOF) {
				tk := advance(p)
				if tk.kind == .LParen do depth += 1
				if tk.kind == .RParen {
					depth -= 1
					if depth == 0 {rparen = tk.span; break}
				}
			}
			header, ok := c_for_header(p.src[lparen.hi - p.base:rparen.lo - p.base])
			fix := diag.Fix{title = fmt.tprintf("rewrite as `%s`", header), applicability = .Machine}
			append(&fix.edits, diag.Edit{Span{t.span.lo, rparen.hi}, header})
			if at(p, .LBrace) {
				append(&fix.edits, diag.Edit{Span{rparen.hi, peek(p).span.hi}, ""}) // ` {`: the header has its `do`
				depth = 0
				for !at(p, .EOF) {
					tk := advance(p)
					if tk.kind == .LBrace do depth += 1
					if tk.kind == .RBrace {
						depth -= 1
						if depth == 0 {append(&fix.edits, diag.Edit{tk.span, "end"}); break}
					}
				}
			} else {
				ok = false
			}
			if ok do append(&d.fixes, fix)
			// the header's semicolons were reported by the lexer (Z0105): this diagnostic covers
			// them (removed last: `d` points into the list)
			for i := len(p.sink.diags) - 1; i >= 0; i -= 1 {
				x := p.sink.diags[i]
				if x.code == "Z0105" && x.span.lo > lparen.lo && x.span.hi < rparen.hi {
					ordered_remove(&p.sink.diags, i)
					p.sink.error_count -= 1
				}
			}
			return new_expr(t.span, Unit_E{})
		}
		if w == "resume" && peek(p, 1).kind != .LParen && peek(p, 1).kind != .Newline && peek(p, 1).kind != .End && peek(p, 1).kind != .EOF && peek(p, 1).kind != .RParen && peek(p, 1).kind != .Comma {
			// `resume 50` (Koka, OCaml): a tail clause's value is the operation's result
			advance(p)
			d := diag.error(p.sink, "Z0110", t.span, "a clause gives the operation's result by its value: write the value without `resume`")
			diag.with_help(d, "`fn Store.get(k) 50 end`; `resume` is for a clause that captures the rest (`with resume k`), and is called: `k(50)`")
			diag.with_fix(d, "remove `resume`", diag.Span{t.span.lo, peek(p).span.lo}, "", .Machine)
			return parse_expr(p)
		}
		if w == "make" && peek(p, 1).kind == .LParen {
			if m := go_make(p); m != nil do return m
		}
		if w == "new" && peek(p, 1).kind == .Upper {
			// `new ArrayList<>()`, `new HashMap<String, Integer>()`, `new Point(1, 2)` (Java, C#,
			// JavaScript): a collection's empty literal, or the constructor called as it is
			kw := advance(p)
			ty := peek(p)
			tname := text(p, ty)
			k := p.pos + 1
			if p.toks[k].kind == .Lt {
				depth := 0
				for k < len(p.toks) && p.toks[k].kind != .Newline {
					if p.toks[k].kind == .Lt do depth += 1
					if p.toks[k].kind == .Gt do depth -= 1
					k += 1
					if depth == 0 do break
				}
			}
			empty := ""
			switch foreign_type_name(tname) {
			case "List": empty = "[]"
			case "Map":  empty = "[:]"
			case "Set":  empty = "Set.new()"
			}
			if tname == "StringBuilder" do empty = "\"\""
			if empty != "" && k + 1 < len(p.toks) && p.toks[k].kind == .LParen && p.toks[k + 1].kind == .RParen {
				close := p.toks[k + 1]
				for p.pos <= k + 1 do advance(p)
				span := diag.span_join(kw.span, close.span)
				d := diag.error(p.sink, "Z0111", kw.span, "Zlang has no `new`: an empty %s is `%s`", tname, empty)
				diag.with_fix(d, fmt.tprintf("write `%s`", empty), span, empty, .Machine)
				switch empty {
				case "[]": return new_expr(span, List_E{})
				case "\"\"": return new_expr(span, Str_E{value = ""})
				}
				owner := empty == "[:]" ? "Map" : "Set"
				return new_expr(span, Call_E{callee = new_expr(span, Field_E{object = new_expr(span, Ident_E{name = owner}), name = "new", name_span = span})})
			}
			d := diag.error(p.sink, "Z0111", kw.span, "Zlang has no `new`: a value is built by calling its constructor")
			diag.with_fix(d, "remove `new`", Span{kw.span.lo, ty.span.lo}, "", .Machine)
			return parse_primary(p)
		}
		if peek(p, 1).kind == .Bang && t.span.hi == peek(p, 1).span.lo && (peek(p, 2).kind == .LParen || peek(p, 2).kind == .LBracket) {
			// `println!(…)`, `vec![…]`, `format!(…)` (Rust's macros)
			if m := rust_macro(p); m != nil do return m
		}
		switch w {
		case "null", "nil", "undefined", "None_":
			d := diag.error(p.sink, "Z0111", t.span, "Zlang has no `%s`: absence is `None` (of type `Option<T>`)", w)
			// compared with (`x != null`) it is exactly `None`; as a value it may change a type
			prev := p.pos > 0 ? p.toks[p.pos - 1].kind : .EOF
			compared := prev == .Eq || prev == .Neq || peek(p, 1).kind == .Eq || peek(p, 1).kind == .Neq
			diag.with_fix(d, "use `None`", t.span, "None", compared ? .Machine : .Review)
		case "this":
			d := diag.error(p.sink, "Z0111", t.span, "Zlang has no `this`; methods take the value as their first parameter (`fn Point.norm(p) ... end`)")
			_ = d
		}
		advance(p)
		return new_expr(t.span, Ident_E{name = w})
	case .Upper:
		advance(p)
		name, span := qualified_ctor(p, t)
		if at(p, .LBrace) && ((peek(p).span.lo == span.hi && peek(p, 1).kind == .RBrace) || ((peek(p, 1).kind == .Upper || peek(p, 1).kind == .Ident) && peek(p, 2).kind == .Colon && peek(p, 3).kind != .Newline)) {
			// `Person{Name: x, Age: 3}` (Go, Rust): a typed record is built `Person({ name: x, age: 3 })`
			return foreign_struct_literal(p, t, name, span)
		}
		return new_expr(span, Ident_E{name = name})
	case .LParen:
		if is_lambda_parens(p) {
			advance(p)
			lam := Lambda_E{}
			lam.params = parse_params(p, .RParen)
			rp := expect(p, .RParen, "")
			expect(p, .FatArrow, "")
			if blk := arrow_body(p, &lam, t.span.lo, p.src[t.span.hi - p.base:rp.span.lo - p.base]); blk != nil do return blk
			return new_expr(diag.span_join(t.span, lam.body.span), lam)
		}
		advance(p)
		skip_nl(p)
		if at(p, .RParen) {
			e := advance(p)
			return new_expr(diag.span_join(t.span, e.span), Unit_E{})
		}
		inner := parse_expr(p)
		skip_nl(p)
		if at(p, .Ident) && text(p, peek(p)) == "for" && peek(p, 1).kind == .Ident {
			// `(f(x) for x in xs if c)` (Python's generator expression): the list it yields
			return comprehension(p, t, inner, .RParen)
		}
		if at(p, .Comma) {
			// a tuple `(a, b)` is the record `{ _0: a, _1: b }`
			r := Record_E{}
			append(&r.fields, Field_Init{name = "_0", span = inner.span, value = inner})
			for accept(p, .Comma) {
				skip_nl(p)
				if at(p, .RParen) do break
				x := parse_expr(p)
				append(&r.fields, Field_Init{name = fmt.aprintf("_%d", len(r.fields)), span = x.span, value = x})
				skip_nl(p)
			}
			close := expect(p, .RParen, "to close the tuple")
			return new_expr(diag.span_join(t.span, close.span), r)
		}
		close := expect(p, .RParen, "to close the parenthesis")
		// the span covers the parentheses: a fix that splices this expression's text (or
		// replaces an expression containing it) keeps them balanced and keeps the grouping
		if close.kind == .RParen do inner.span = diag.span_join(t.span, close.span)
		return inner
	case .FatArrow:
		advance(p)
		lam := Lambda_E{}
		skip_nl(p)
		lam.body = parse_expr(p)
		return new_expr(diag.span_join(t.span, lam.body.span), lam)
	case .Pipe:
		// `|r| r.value`, `|a, b| a + b`, `|x| { … }` (Rust's closures): `x => …`
		open := advance(p)
		lam := Lambda_E{}
		names := make([dynamic]string, context.temp_allocator)
		for at(p, .Ident) || at(p, .Amp) {
			if accept(p, .Amp) do continue
			n := advance(p)
			append(&lam.params, Param{name = text(p, n), span = n.span})
			append(&names, text(p, n))
			if at(p, .Colon) {
				advance(p)
				lam.params[len(lam.params) - 1].ann = parse_type(p)
			}
			if !accept(p, .Comma) do break
		}
		close := expect(p, .Pipe, "to close the closure's parameters")
		params := strings.join(names[:], ", ", context.temp_allocator)
		if blk := arrow_body(p, &lam, open.span.lo, params); blk != nil do return blk
		head := len(names) == 1 ? fmt.tprintf("%s =>", names[0]) : fmt.tprintf("(%s) =>", params)
		d := diag.error(p.sink, "Z0110", Span{open.span.lo, close.span.hi}, "a lambda is written `%s …`", head)
		diag.with_fix(d, fmt.tprintf("write `%s`", head), Span{open.span.lo, close.span.hi}, head, .Machine)
		return new_expr(diag.span_join(open.span, lam.body.span), lam)
	case .Dot:
		// `.name` accessor function
		advance(p)
		name := expect_field_name(p, "after `.` (accessor functions are written `.field`)")
		lam := Lambda_E{}
		append(&lam.params, Param{name = "$it", span = name.span})
		obj := new_expr(name.span, Ident_E{name = "$it"})
		lam.body = new_expr(name.span, Field_E{object = obj, name = text(p, name), name_span = name.span})
		return new_expr(diag.span_join(t.span, name.span), lam)
	case .LBracket:
		advance(p)
		l := List_E{}
		skip_nl(p)
		if at(p, .Colon) && peek(p, 1).kind == .RBracket {
			// `[:]`: the empty map
			advance(p)
			e := advance(p)
			return map_literal(p, diag.span_join(t.span, e.span), nil, nil)
		}
		if at(p, .Ellipsis) do return list_spread(p, t)
		for !at(p, .RBracket) && !at(p, .EOF) {
			if at(p, .Ellipsis) do return list_spread(p, t)
			append(&l.elems, parse_expr(p))
			skip_nl(p)
			if len(l.elems) == 1 && at(p, .Colon) do return map_entries(p, t.span, l.elems[0], .RBracket)
			if len(l.elems) == 1 && at(p, .Ident) && text(p, peek(p)) == "for" && peek(p, 1).kind == .Ident {
				return comprehension(p, t, l.elems[0], .RBracket)
			}
			if !accept(p, .Comma) do break
			skip_nl(p)
		}
		e := expect(p, .RBracket, "to close the list")
		return new_expr(diag.span_join(t.span, e.span), l)
	case .LBrace:
		return parse_record(p)
	case .If:
		return parse_if(p)
	case .Match:
		return parse_match(p)
	case .Handle:
		return parse_handle(p)
	case .Do:
		return parse_do(p)
	case .Fn:
		// anonymous `fn(params) ... end`
		advance(p)
		lam := Lambda_E{is_block = false}
		expect(p, .LParen, "after `fn` (anonymous functions are `fn(x) ... end` or `x => ...`)")
		lam.params = parse_params(p, .RParen)
		expect(p, .RParen, "")
		lam.body = parse_block(p, {.End})
		e := expect(p, .End, "to close the `fn`")
		return new_expr(diag.span_join(t.span, e.span), lam)
	case .Question:
		advance(p)
		name := ""
		if at(p, .Ident) && peek(p).span.lo == t.span.hi {
			name = text(p, advance(p))
		}
		return new_expr(diag.span_join(t.span, prev_span(p)), Hole_E{name = name})
	}
	found := tok_text(t.kind)
	d := diag.error(p.sink, "Z0110", t.span, "expected an expression, found %s", found)
	if t.kind == .End && p.chain_end.hi != 0 && strings.trim_space(p.src[p.chain_end.hi - p.base:t.span.lo - p.base]) == "" {
		surplus_chain_end(p, d, t)
	} else if t.kind == .End {
		diag.with_help(d, "this `end` has nothing to close, or the block above is missing its expression")
	}
	if t.kind == .Else do diag.with_help(d, "`else` must follow `if cond then ...`")
	return new_expr(t.span, Unit_E{})
}

@(private)
parse_record :: proc(p: ^Parser) -> ^Expr {
	start := advance(p)
	r := Record_E{}
	skip_nl(p)
	if k := peek(p).kind; (k == .String || k == .Int || k == .Float) && peek(p, 1).kind == .Colon {
		// `{"a": 1}` (Python's dict, a JSON object): a map is `["a": 1]`, unless it is a
		// record in disguise, `{"name": "Ada", "age": 36}`: field names as keys and values of
		// different kinds, which no map can hold
		if r, ok := quoted_record(p, start); ok do return r
		key := parse_expr(p)
		return map_entries(p, start.span, key, .RBrace)
	}
	for !at(p, .RBrace) && !at(p, .EOF) {
		if accept(p, .Ellipsis) {
			if r.spread != nil || len(r.fields) > 0 {
				diag.error(p.sink, "Z0122", prev_span(p), "`...spread` must come first in a record literal")
			}
			r.spread = parse_expr(p)
		} else {
			name := expect_field_name(p, "for a field name")
			fi := Field_Init{name = text(p, name), span = name.span}
			if accept(p, .Colon) {
				fi.value = parse_expr(p)
			} else if at(p, .Assign) {
				eq := advance(p)
				d := diag.error(p.sink, "Z0110", eq.span, "record fields are written `name: value`")
				diag.with_fix(d, "use `:`", eq.span, ":")
				fi.value = parse_expr(p)
			} else {
				fi.value = new_expr(name.span, Ident_E{name = fi.name}) // punning: `{ name }`
			}
			append(&r.fields, fi)
		}
		skip_nl(p)
		if !accept(p, .Comma) do break
		skip_nl(p)
	}
	e := expect(p, .RBrace, "to close the record")
	return new_expr(diag.span_join(start.span, e.span), r)
}

// `{"name": "Ada", "age": 36}` read as the record `{ name: "Ada", age: 36 }`, with Z0129 and
// the fix that unquotes the names; false (nothing consumed) when it isn't one: some key is
// not a plain name, or every value is the same kind of literal (or not a literal at all).
@(private)
quoted_record :: proc(p: ^Parser, open: Token) -> (^Expr, bool) {
	save := p.pos
	marks := len(p.sink.diags)
	r := Record_E{}
	kinds: bit_set[Tok]
	unquote := make([dynamic]diag.Edit, context.temp_allocator)
	ok := true
	for !at(p, .RBrace) && !at(p, .EOF) {
		kt := peek(p)
		if kt.kind != .String || peek(p, 1).kind != .Colon {
			ok = false
			break
		}
		raw := text(p, kt)
		name := len(raw) >= 2 ? raw[1:len(raw) - 1] : ""
		plain := len(name) > 0 && (name[0] == '_' || (name[0] >= 'a' && name[0] <= 'z'))
		for ch in name do if !(ch == '_' || (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9')) do plain = false
		if !plain {
			ok = false
			break
		}
		advance(p)
		advance(p)
		skip_nl(p)
		vt := peek(p).kind
		v := parse_expr(p)
		#partial switch vt {
		case .String, .Int, .Float, .LBracket, .LBrace: kinds += {vt}
		case .True, .False:                           kinds += {.True}
		case .Minus:                                  kinds += {.Int}
		}
		append(&r.fields, Field_Init{name = name, span = kt.span, value = v})
		append(&unquote, diag.Edit{kt.span, name})
		skip_nl(p)
		if !accept(p, .Comma) do break
		skip_nl(p)
	}
	if !ok || card(kinds) < 2 || !at(p, .RBrace) {
		p.pos = save
		resize(&p.sink.diags, marks)
		return nil, false
	}
	e := advance(p)
	span := diag.span_join(open.span, e.span)
	d := diag.error(p.sink, "Z0129", span, "a record's field names are not quoted: `{{ %s: … }}`", r.fields[0].name)
	diag.with_help(d, "its values are of different kinds, so this is a record; a map (all values of one type) is written `[\"key\": value]`")
	f := diag.Fix{title = "unquote the field names", applicability = .Machine}
	// with the spaces inside the braces a record literal is written with (the first one joins
	// the first name's edit: two edits may not start at one offset)
	if p.src[open.span.hi - p.base] != ' ' {
		if unquote[0].span.lo == open.span.hi do unquote[0].replace = fmt.tprintf(" %s", unquote[0].replace)
		else do append(&f.edits, diag.Edit{Span{open.span.hi, open.span.hi}, " "})
	}
	for u in unquote do append(&f.edits, u)
	if p.src[e.span.lo - p.base - 1] != ' ' do append(&f.edits, diag.Edit{Span{e.span.lo, e.span.lo}, " "})
	append(&d.fixes, f)
	return new_expr(span, r), true
}

// A map literal's entries after its first key, up to `close` (`]`, or the `}` of a dict
// written with braces, which is reported with the fix to brackets).
@(private)
map_entries :: proc(p: ^Parser, open: Span, first: ^Expr, close: Tok) -> ^Expr {
	keys := make([dynamic]^Expr)
	vals := make([dynamic]^Expr)
	key := first
	for {
		expect(p, .Colon, "between a map key and its value (`[key: value]`)")
		skip_nl(p)
		append(&keys, key)
		append(&vals, parse_expr(p))
		skip_nl(p)
		if !accept(p, .Comma) do break
		skip_nl(p)
		if at(p, close) || at(p, .EOF) do break
		key = parse_expr(p)
		skip_nl(p)
	}
	e := expect(p, close, close == .RBracket ? "to close the map" : "to close the map (written `[…]`)")
	span := diag.span_join(open, e.span)
	if close == .RBrace {
		d := diag.error(p.sink, "Z0129", span, "a map literal is written with brackets: `[\"key\": value]`")
		diag.with_help(d, "braces hold a record, whose field names are unquoted: `{ name: \"Ada\" }`")
		f := diag.Fix{title = "write `[…]`", applicability = .Machine}
		append(&f.edits, diag.Edit{Span{open.lo, open.lo + 1}, "["}, diag.Edit{Span{e.span.hi - 1, e.span.hi}, "]"})
		append(&d.fixes, f)
	}
	return map_literal(p, span, keys[:], vals[:])
}

// `[k: v, …]` is `Map.fromList([(k, v), …])`; `[:]` is `Map.new()`.
@(private)
map_literal :: proc(p: ^Parser, span: Span, keys, vals: []^Expr) -> ^Expr {
	m := new_expr(span, Ident_E{name = "Map"})
	if len(keys) == 0 {
		return new_expr(span, Call_E{callee = new_expr(span, Field_E{object = m, name = "new", name_span = span})})
	}
	pairs := List_E{}
	for k, i in keys {
		r := Record_E{}
		append(&r.fields, Field_Init{name = "_0", span = k.span, value = k}, Field_Init{name = "_1", span = vals[i].span, value = vals[i]})
		append(&pairs.elems, new_expr(diag.span_join(k.span, vals[i].span), r))
	}
	c := Call_E{callee = new_expr(span, Field_E{object = m, name = "fromList", name_span = span})}
	append(&c.args, new_expr(span, pairs))
	return new_expr(span, c)
}

@(private)
parse_if :: proc(p: ^Parser) -> ^Expr {
	start := advance(p)
	cond := parse_expr(p)
	if at(p, .LBrace) && (peek(p, 1).kind == .Newline || peek(p, 1).kind == .EOF) do return brace_if(p, start.span, cond)
	if at(p, .Colon) && peek(p, 1).kind == .Newline && python_body_ahead(p, start) {
		// `if c:` (Python): the block is the lines indented below it
		d := diag.error(p.sink, "Z0110", peek(p).span, "`if` is written `if cond then ... end`")
		_ = d
		di := len(p.sink.diags) - 1
		fix := diag.Fix{title = "write `then` … `else` … `end`", applicability = .Machine}
		e := python_if(p, start, cond, &fix)
		append(&p.sink.diags[di].fixes, fix)
		return e
	}
	if at(p, .Do) || at(p, .LBrace) {
		t := peek(p)
		d := diag.error(p.sink, "Z0110", t.span, "`if` is written `if cond then ... end`")
		diag.with_fix(d, "use `then`", t.span, "then", t.kind == .Do ? .Machine : .Review)
		advance(p)
	} else {
		expect(p, .Then, "after the `if` condition")
	}
	then_b := parse_block(p, {.Else, .End})
	else_b: ^Expr
	if at(p, .Else) {
		advance(p)
		if at(p, .If) {
			// `else if` chains share one `end`
			else_b = parse_if_chain(p)
			return new_expr(diag.span_join(start.span, else_b.span), If_E{cond = cond, then_b = then_b, else_b = else_b})
		}
		else_b = parse_block(p, {.End})
	} else if at(p, .Ident) {
		if at_elif(p) {
			w := text(p, peek(p))
			t := advance(p)
			d := diag.error(p.sink, "Z0111", t.span, "Zlang writes `else if`, not `%s`", w)
			diag.with_fix(d, "use `else if`", t.span, "else if")
			else_b = parse_if_rest(p, t.span)
			return new_expr(diag.span_join(start.span, else_b.span), If_E{cond = cond, then_b = then_b, else_b = else_b})
		}
	}
	e := expect(p, .End, "to close the `if`")
	if m := narrowing_if(p, start, cond, then_b, else_b, e); m != nil do return m
	return new_expr(diag.span_join(start.span, e.span), If_E{cond = cond, then_b = then_b, else_b = else_b})
}

// `if x != None then … x.title … end` (TypeScript's and Kotlin's narrowing, `!= null`): the
// test doesn't make `x` a value in Zlang, a `match` does, rebinding it (refinement, spec
// §2.3). Only when the body reads something an `Option` doesn't have (`x.title`), so a
// presence test that just compares stays as it is. Nil when it isn't one.
@(private)
narrowing_if :: proc(p: ^Parser, start: Token, cond, then_b, else_b: ^Expr, close: Token) -> ^Expr {
	name := ""
	is_none :: proc(x: ^Expr) -> bool {
		id, ok := x.v.(Ident_E)
		return ok && (id.name == "None" || id.name == "null" || id.name == "undefined" || id.name == "nil")
	}
	local :: proc(x: ^Expr) -> string {
		if id, ok := x.v.(Ident_E); ok && len(id.name) > 0 && id.name[0] >= 'a' && id.name[0] <= 'z' && id.name != "null" && id.name != "undefined" && id.name != "nil" do return id.name
		return ""
	}
	#partial switch v in cond.v {
	case Binary_E:
		if v.op == .Neq && is_none(v.rhs) do name = local(v.lhs)
		if v.op == .Neq && is_none(v.lhs) do name = local(v.rhs)
	case Call_E:
		if f, isf := v.callee.v.(Field_E); isf && f.name == "isSome" && len(v.args) == 0 do name = local(f.object)
	}
	if name == "" do return nil
	// does the body read the value (`name.field`, not an Option method)?
	body := p.src[then_b.span.lo - p.base:then_b.span.hi - p.base]
	reads := false
	for i := 0; i + len(name) + 1 < len(body); i += 1 {
		if !strings.has_prefix(body[i:], name) || (body[i + len(name)] != '.' && body[i + len(name)] != '[') do continue
		if i > 0 && (is_ident_byte(body[i - 1]) || body[i - 1] == '.') do continue
		if body[i + len(name)] == '[' {
			reads = true // an `Option` can't be indexed: `user["name"]`
			continue
		}
		j := i + len(name) + 1
		k := j
		for k < len(body) && is_ident_byte(body[k]) do k += 1
		switch body[j:k] {
		case "", "map", "andThen", "unwrapOr", "unwrap", "expect", "isSome", "isNone", "orElse", "okOr", "orFail":
		case: reads = true
		}
	}
	if !reads do return nil
	span := diag.span_join(start.span, close.span)
	d := diag.error(p.sink, "Z0131", span, "`%s` is still an `Option` after this test: a `match` makes it the value", name)
	diag.with_help(d, "`match %s with Some(%s) then … end` rebinds `%s` to the value inside (refinement)", name, name, name)
	ls := start.span.lo - p.base
	for ls > 0 && p.src[ls - 1] != '\n' do ls -= 1
	indent := p.src[ls:start.span.lo - p.base]
	f := diag.Fix{title = fmt.tprintf("write `match %s with Some(%s) then … None then … end`", name, name), applicability = .Machine}
	// the header up to `then` becomes the match and its first arm
	then_tok := then_b.span.lo
	hdr_hi := cond.span.hi
	for q := int(cond.span.hi - p.base); q < len(p.src) && q < int(then_tok - p.base); q += 1 {
		if strings.has_prefix(p.src[q:], "then") {
			hdr_hi = u32(q + 4) + p.base
			break
		}
	}
	append(&f.edits, diag.Edit{Span{start.span.lo, hdr_hi}, fmt.tprintf("match %s with\n%s    Some(%s) then", name, indent, name)})
	m := Match_E{scrutinee = new_expr(cond.span, Ident_E{name = name})}
	some := Ctor_P{name = "Some"}
	append(&some.args, new_pat(cond.span, Bind_P{name = name}))
	append(&m.arms, Arm{pat = new_pat(cond.span, some), body = then_b})
	if else_b != nil {
		// `else` becomes the `None` arm
		for q := int(then_b.span.hi - p.base); q < len(p.src) && q < int(else_b.span.lo - p.base); q += 1 {
			if strings.has_prefix(p.src[q:], "else") {
				append(&f.edits, diag.Edit{Span{u32(q) + p.base, u32(q + 4) + p.base}, "None then"})
				break
			}
		}
		append(&m.arms, Arm{pat = new_pat(cond.span, Ctor_P{name = "None"}), body = else_b})
	} else {
		append(&f.edits, diag.Edit{Span{close.span.lo, close.span.lo}, fmt.tprintf("    None then ()\n%s", indent)})
		append(&m.arms, Arm{pat = new_pat(cond.span, Ctor_P{name = "None"}), body = new_expr(close.span, Unit_E{})})
	}
	append(&d.fixes, f)
	return new_expr(span, m)
}

@(private)
is_ident_byte :: proc(b: u8) -> bool {
	return b == '_' || (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9')
}

// Parses `if cond then ... [else ...]` where the final `end` closes the whole chain.
@(private)
parse_if_chain :: proc(p: ^Parser) -> ^Expr {
	start := advance(p) // `if`
	e := parse_if_rest(p, start.span)
	p.chain_end = prev_span(p)
	return e
}

// An `end` right after an `else if` chain's `end` is the classic nested-if mistake.
@(private)
surplus_chain_end :: proc(p: ^Parser, d: ^diag.Diagnostic, t: Token) -> bool {
	if t.kind != .End || p.chain_end.hi == 0 do return false
	between := strings.trim_space(p.src[p.chain_end.hi - p.base:t.span.lo - p.base])
	if between != "" do return false
	diag.with_help(d, "`else if` chains share one `end`: `if a then x else if b then y else z end`")
	diag.with_fix(d, "remove the extra `end`", Span{p.chain_end.hi, t.span.hi}, "", .Machine)
	return true
}

@(private)
parse_if_rest :: proc(p: ^Parser, start: Span) -> ^Expr {
	cond := parse_expr(p)
	if at(p, .LBrace) && (peek(p, 1).kind == .Newline || peek(p, 1).kind == .EOF) do return brace_if(p, start, cond)
	expect(p, .Then, "after the `if` condition")
	then_b := parse_block(p, {.Else, .End})
	else_b: ^Expr
	if accept(p, .Else) {
		if at(p, .If) {
			else_b = parse_if_chain(p)
			return new_expr(diag.span_join(start, else_b.span), If_E{cond = cond, then_b = then_b, else_b = else_b})
		}
		else_b = parse_block(p, {.End})
	}
	e := expect(p, .End, "to close the `if`")
	return new_expr(diag.span_join(start, e.span), If_E{cond = cond, then_b = then_b, else_b = else_b})
}

@(private)
parse_match :: proc(p: ^Parser) -> ^Expr {
	start := advance(p)
	scrut := parse_expr(p)
	expect(p, .With, "after the `match` value (`match x with ... end`)")
	m := Match_E{scrutinee = scrut}
	for {
		skip_nl(p)
		if at(p, .End) || at(p, .EOF) do break
		if at(p, .Pipe) {
			// OCaml's and F#'s `| Pattern`: Zlang arms start with the pattern
			t := advance(p)
			d := diag.error(p.sink, "Z0110", t.span, "match arms start with their pattern, not `|`")
			diag.with_fix(d, "remove the `|`", Span{t.span.lo, peek(p).span.lo}, "", .Machine)
		}
		pat := parse_pattern(p)
		guard: ^Expr
		if accept(p, .If) do guard = parse_expr(p)
		if at(p, .FatArrow) || at(p, .Arrow) || at(p, .Colon) {
			t := advance(p)
			d := diag.error(p.sink, "Z0110", t.span, "match arms are written `Pattern then ...`")
			diag.with_fix(d, "use `then`", t.span, "then")
		} else {
			expect(p, .Then, "after the pattern")
		}
		body := parse_block_ex(p, {.End}, true)
		append(&m.arms, Arm{pat = pat, guard = guard, body = body})
	}
	e := expect(p, .End, "to close the `match`")
	return new_expr(diag.span_join(start.span, e.span), m)
}

@(private)
parse_handle :: proc(p: ^Parser) -> ^Expr {
	start := advance(p)
	// `handle expr with` on one line, or a multi-line body: `handle` NEWLINE stmts `with`
	body := at(p, .Newline) ? parse_block(p, {.With}) : parse_expr(p)
	expect(p, .With, "after the handled expression (`handle expr with ... end`)")
	h := Handle_E{body = body}
	for {
		skip_nl(p)
		if at(p, .End) || at(p, .EOF) do break
		if at(p, .Fn) {
			c := parse_clause(p, "")
			append(&h.items, c)
			continue
		}
		if parse_handler_item(p, &h) {
			accept(p, .Comma) // `with a.Quiet, b.Quiet`
			continue
		}
		d := diag.error(p.sink, "Z0110", peek(p).span, "expected a handler name or an `fn Effect.op(...) ... end` clause")
		diag.with_help(d, "e.g. `handle run() with LiveUsers fn Fail.raise(e) default end end`")
		skip_line(p)
	}
	e := expect(p, .End, "to close the `handle`")
	span := diag.span_join(start.span, e.span)
	// `with FileLog(File.create(path))`: an argument computed here is bound to a hidden name
	// in a block around the `handle`, so the `handle` owns it: a resource closes when the
	// handle ends, on every exit path, while the instance borrows it (spec §6.5, register 148).
	// Arguments are evaluated before the body either way.
	block := Block_E{}
	for &item in h.items {
		r, isr := &item.(Handler_Ref)
		if !isr do continue
		for &a in r.args {
			if _, isc := a.v.(Call_E); !isc do continue
			l := new(Let_S)
			name := fmt.aprintf("$harg%d", a.span.lo)
			l^ = Let_S{name = name, name_span = a.span, value = a, span = a.span}
			append(&block.stmts, l)
			a = new_expr(a.span, Ident_E{name = name})
		}
	}
	if len(block.stmts) == 0 do return new_expr(span, h)
	append(&block.stmts, new_expr(span, h))
	return new_expr(span, block)
}

// ---------------------------------------------------------------- strings

// The value of a raw string `'''…'''`: no escapes or interpolation. A newline right after the
// opening quotes is dropped, and when the closing quotes start their own line, that line's
// indentation is removed from every line (with the newline before it), so the code's
// indentation never leaks into the text.
raw_string_value :: proc(raw: string) -> string {
	if len(raw) < 6 do return ""
	content := raw[3:len(raw) - 3]
	if strings.has_prefix(content, "\r\n") do content = content[2:]
	else if strings.has_prefix(content, "\n") do content = content[1:]
	last := strings.last_index_byte(content, '\n')
	if last < 0 do return strings.clone(content)
	indent := content[last + 1:]
	if strings.trim_space(indent) != "" do return strings.clone(content)
	body := content[:last]
	b := strings.builder_make()
	lines := strings.split(body, "\n", context.temp_allocator)
	for line, i in lines {
		if i > 0 do strings.write_byte(&b, '\n')
		strings.write_string(&b, strings.has_prefix(line, indent) ? line[len(indent):] : strings.trim_left(line, " \t"))
	}
	return strings.to_string(b)
}

@(private)
decode_plain_string :: proc(p: ^Parser, t: Token) -> string {
	raw := text(p, t)
	if len(raw) >= 2 do raw = raw[1:len(raw) - 1]
	else do return ""
	b := strings.builder_make()
	for i := 0; i < len(raw); {
		if raw[i] == '\\' {
			i += decode_escape(p, raw, i, &b, t.span.lo + 1)
			continue
		}
		strings.write_byte(&b, raw[i])
		i += 1
	}
	return strings.to_string(b)
}

// Decodes the escape starting at raw[i] (a backslash) into b and returns its length
// (spec §2.1): \n \t \r \0 \\ \" \{ \} \$ and \u{hex}. Anything else is Z0126, with a
// fix when the intent is clear.
@(private)
decode_escape :: proc(p: ^Parser, raw: string, i: int, b: ^strings.Builder, base: u32) -> int {
	at_span :: proc(base: u32, i, n: int) -> Span {return Span{base + u32(i), base + u32(i + n)}}
	if i + 1 >= len(raw) {
		diag.error(p.sink, "Z0126", at_span(base, i, 1), "a string can't end with a lone `\\`; write `\\\\` for a backslash")
		return 1
	}
	c := raw[i + 1]
	switch c {
	case 'n': strings.write_byte(b, '\n')
	case 't': strings.write_byte(b, '\t')
	case 'r': strings.write_byte(b, '\r')
	case '0': strings.write_byte(b, 0)
	case '\\', '"', '{', '}', '$': strings.write_byte(b, c)
	case 'u':
		if i + 2 < len(raw) && raw[i + 2] == '{' {
			j := i + 3
			for j < len(raw) && raw[j] != '}' && j - (i + 3) <= 6 do j += 1
			hex := raw[i + 3:min(j, len(raw))]
			if j < len(raw) && raw[j] == '}' && len(hex) >= 1 && len(hex) <= 6 {
				if v, ok := strconv.parse_u64_of_base(hex, 16); ok && v <= 0x10FFFF && !(v >= 0xD800 && v <= 0xDFFF) {
					strings.write_rune(b, rune(v))
					return j + 1 - i
				}
			}
			d := diag.error(p.sink, "Z0126", at_span(base, i, min(j + 1, len(raw)) - i), "`\\u{{%s}}` is not a Unicode scalar value", hex)
			diag.with_help(d, "write one to six hex digits naming a code point outside the surrogate range: `\\u{1F600}`")
			return min(j + 1, len(raw)) - i
		}
		n := 0
		for i + 2 + n < len(raw) && n < 4 && is_hex(raw[i + 2 + n]) do n += 1
		d := diag.error(p.sink, "Z0126", at_span(base, i, 2 + n), "`\\u` takes the code point in braces")
		if n > 0 do diag.with_fix(d, "add braces", at_span(base, i, 2 + n), strings.concatenate({"\\u{", raw[i + 2:i + 2 + n], "}"}, context.temp_allocator))
		return 2 + n
	case 'x':
		n := 0
		for i + 2 + n < len(raw) && n < 2 && is_hex(raw[i + 2 + n]) do n += 1
		d := diag.error(p.sink, "Z0126", at_span(base, i, 2 + n), "Zlang has no `\\x` escape; use `\\u{...}`")
		if n == 2 do diag.with_fix(d, "use `\\u{...}`", at_span(base, i, 4), strings.concatenate({"\\u{", raw[i + 2:i + 4], "}"}, context.temp_allocator))
		return 2 + n
	case '\'':
		d := diag.error(p.sink, "Z0126", at_span(base, i, 2), "`'` needs no escape in a double-quoted string")
		diag.with_fix(d, "remove the backslash", at_span(base, i, 2), "'")
		strings.write_byte(b, '\'')
	case:
		d := diag.error(p.sink, "Z0126", at_span(base, i, 2), "unknown escape `\\%c`", rune(c))
		diag.with_help(d, "escapes: \\n \\t \\r \\0 \\\\ \\\" \\{ \\} \\u{1F600}; for a backslash write \\\\")
		diag.with_fix(d, "escape the backslash", at_span(base, i, 1), "\\\\")
		strings.write_byte(b, c)
	}
	return 2
}

@(private)
is_hex :: proc(c: u8) -> bool {
	return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')
}

@(private)
parse_string_lit :: proc(p: ^Parser, t: Token) -> ^Expr {
	raw := text(p, t)
	if strings.has_prefix(raw, "\'\'\'") do return new_expr(t.span, Str_E{value = raw_string_value(raw)})
	if len(raw) < 2 || raw[len(raw) - 1] != raw[0] {
		return new_expr(t.span, Str_E{value = ""})
	}
	inner_off := t.span.lo + 1
	template := raw[0] == '`'
	raw = raw[1:len(raw) - 1]
	parts: [dynamic]^Expr
	b := strings.builder_make()
	has_interp := false
	dollar := -1 // where the last plain `$` was written
	i := 0
	for i < len(raw) {
		c := raw[i]
		if template {
			// a template literal (reported by the lexer): `${…}` holes, every other
			// character as written
			if c == '\\' && i + 1 < len(raw) && raw[i + 1] == '`' {
				strings.write_byte(&b, '`')
				i += 2
				continue
			}
			if c == '$' && i + 1 < len(raw) && raw[i + 1] == '{' {
				i += 1 // the hole is read below, from its `{`
				c = '{'
			} else if c == '{' || c == '"' {
				strings.write_byte(&b, c)
				i += 1
				continue
			}
		}
		if c == '\\' {
			i += decode_escape(p, raw, i, &b, inner_off)
			continue
		}
		if c == '{' && !template && !brace_opens_hole(raw, i) {
			strings.write_byte(&b, '{') // a literal brace (lexer.odin, brace_opens_hole)
			i += 1
			continue
		}
		if c == '{' && !template && i + 1 < len(raw) && raw[i + 1] == '{' {
			// Python's and C#'s doubled brace: Zlang has one way, `\{`
			d := diag.error(p.sink, "Z0126", Span{inner_off + u32(i), inner_off + u32(i + 2)}, "a literal brace is written `\\{` in Zlang")
			diag.with_fix(d, "write `\\{`", Span{inner_off + u32(i), inner_off + u32(i + 2)}, "\\{")
			strings.write_byte(&b, '{')
			i += 2
			continue
		}
		if c == '{' {
			if !template && i > 0 && dollar == i - 1 {
				// `"${x}"`: Kotlin's, Dart's, Groovy's and the shell's interpolation (and
				// JavaScript's in a template literal). Here `{x}` alone interpolates and the `$`
				// would be printed, so the source must say which it means.
				ds := Span{inner_off + u32(i - 1), inner_off + u32(i)}
				d := diag.error(p.sink, "Z0134", ds, "`${…}` is not Zlang's interpolation: `{…}` interpolates, and this `$` would be printed")
				diag.with_help(d, "remove the `$` to interpolate; for a dollar sign before the value (a price), write `\\$`")
				diag.with_fix(d, "remove `$` (interpolate)", ds, "", .Review)
				diag.with_fix(d, "write `\\$` (print a dollar sign)", ds, "\\$", .Review)
			}
			// find the matching close brace, skipping nested strings
			j := i + 1
			depth := 1
			for j < len(raw) && depth > 0 {
				if raw[j] == '"' {
					j += 1
					for j < len(raw) && raw[j] != '"' {
						if raw[j] == '\\' do j += 1
						j += 1
					}
				} else if raw[j] == '{' {
					depth += 1
				} else if raw[j] == '}' {
					depth -= 1
					if depth == 0 do break
				}
				j += 1
			}
			if strings.builder_len(b) > 0 {
				append(&parts, new_expr(t.span, Str_E{value = strings.clone(strings.to_string(b))}))
				strings.builder_reset(&b)
			}
			frag := raw[i + 1:min(j, len(raw))]
			frag_base := inner_off + u32(i + 1)
			// `{expr:spec}`: the first `:` outside brackets and strings starts a format spec
			colon := spec_colon(frag)
			expr_src := colon >= 0 ? frag[:colon] : frag
			sub := Parser{src = expr_src, sink = p.sink, base = frag_base}
			sub.toks = lex(expr_src, p.sink, frag_base)
			sub.block_depth = max(p.block_depth, 1) // a hole is an expression: soft keywords are names
			e := parse_expr(&sub)
			if !at(&sub, .EOF) {
				diag.error(p.sink, "Z0107", peek(&sub).span, "unexpected tokens inside string interpolation")
			}
			if colon >= 0 {
				spec_span := Span{frag_base + u32(colon + 1), frag_base + u32(len(frag))}
				call := Call_E{callee = new_expr(spec_span, Ident_E{name = "format_value"})}
				append(&call.args, e)
				append(&call.args, new_expr(spec_span, Str_E{value = strings.clone(frag[colon + 1:])}))
				e = new_expr(diag.span_join(e.span, spec_span), call)
			}
			append(&parts, e)
			has_interp = true
			i = j + 1
			continue
		}
		if c == '$' do dollar = i
		strings.write_byte(&b, c)
		i += 1
	}
	if !has_interp {
		return new_expr(t.span, Str_E{value = strings.to_string(b)})
	}
	if strings.builder_len(b) > 0 {
		append(&parts, new_expr(t.span, Str_E{value = strings.to_string(b)}))
	}
	return new_expr(t.span, Interp_E{parts = parts})
}

// The offset of the `:` that starts a format spec in an interpolation hole, or -1.
@(private)
spec_colon :: proc(frag: string) -> int {
	depth := 0
	for i := 0; i < len(frag); i += 1 {
		switch frag[i] {
		case '(', '[', '{': depth += 1
		case ')', ']', '}': depth -= 1
		case '"':
			i += 1
			for i < len(frag) && frag[i] != '"' {
				if frag[i] == '\\' do i += 1
				i += 1
			}
		case ':':
			if depth == 0 do return i
		}
	}
	return -1
}

// ---------------------------------------------------------------- patterns

// `Type.Ctor`: a constructor qualified by its type (spec §3.4). Two capitalized names joined
// by a dot can't be anything else: methods and operations are lowercase.
@(private)
qualified_ctor :: proc(p: ^Parser, t: Token) -> (string, Span) {
	if peek(p).kind == .Dot && peek(p, 1).kind == .Upper {
		advance(p)
		c := advance(p)
		return fmt.aprintf("%s.%s", text(p, t), text(p, c)), diag.span_join(t.span, c.span)
	}
	return text(p, t), t.span
}

@(private)
parse_ctor_args :: proc(p: ^Parser, name: string, start, name_end: Span) -> ^Pattern {
	c := Ctor_P{name = name}
	end_span := name_end
	if accept(p, .LParen) {
		for !at(p, .RParen) && !at(p, .EOF) {
			append(&c.args, parse_pattern(p))
			if !accept(p, .Comma) do break
		}
		end_span = expect(p, .RParen, "to close the constructor pattern").span
	}
	return new_pat(diag.span_join(start, end_span), c)
}

// A pattern, with alternatives: `Red | Green`, `Some(1 | 2)` (spec §5).
@(private)
parse_pattern :: proc(p: ^Parser) -> ^Pattern {
	first := parse_pattern1(p)
	if !at(p, .Pipe) do return first
	o := Or_P{}
	append(&o.alts, first)
	for accept(p, .Pipe) {
		skip_nl(p) // a long alternative list may wrap after `|`
		append(&o.alts, parse_pattern1(p))
	}
	return new_pat(diag.span_join(first.span, o.alts[len(o.alts) - 1].span), o)
}

@(private)
parse_pattern1 :: proc(p: ^Parser) -> ^Pattern {
	soften(p)
	t := peek(p)
	#partial switch t.kind {
	case .Ident:
		// `net.Error.Timeout(ms)`: a constructor of an imported module's type, through its alias
		if peek(p, 1).kind == .Dot && peek(p, 2).kind == .Upper && peek(p, 3).kind == .Dot && peek(p, 4).kind == .Upper {
			advance(p)
			advance(p)
			ty := advance(p)
			name, end_span := qualified_ctor(p, ty)
			return parse_ctor_args(p, fmt.aprintf("%s.%s", text(p, t), name), t.span, end_span)
		}
		advance(p)
		w := text(p, t)
		if w == "_" do return new_pat(t.span, Wild_P{})
		return new_pat(t.span, Bind_P{name = w})
	case .Upper:
		advance(p)
		name, end_span := qualified_ctor(p, t)
		return parse_ctor_args(p, name, t.span, end_span)
	case .Int:
		advance(p)
		v, _ := strconv.parse_i64(text(p, t))
		return new_pat(t.span, Int_P{value = v})
	case .Minus:
		advance(p)
		n := expect(p, .Int, "after `-` in a pattern")
		v, _ := strconv.parse_i64(text(p, n))
		return new_pat(diag.span_join(t.span, n.span), Int_P{value = -v})
	case .String:
		advance(p)
		return new_pat(t.span, Str_P{value = decode_plain_string(p, t)})
	case .True:
		advance(p)
		return new_pat(t.span, Bool_P{value = true})
	case .False:
		advance(p)
		return new_pat(t.span, Bool_P{value = false})
	case .LParen:
		advance(p)
		if at(p, .RParen) {
			e := advance(p)
			return new_pat(diag.span_join(t.span, e.span), Unit_P{})
		}
		first := parse_pattern(p)
		if !at(p, .Comma) {
			expect(p, .RParen, "to close the pattern")
			return first
		}
		r := Record_P{}
		append(&r.fields, Field_Pat{name = "_0", pat = first})
		for accept(p, .Comma) {
			if at(p, .RParen) do break
			append(&r.fields, Field_Pat{name = fmt.aprintf("_%d", len(r.fields)), pat = parse_pattern(p)})
		}
		e := expect(p, .RParen, "to close the tuple pattern")
		r.tuple = true
		return new_pat(diag.span_join(t.span, e.span), r)
	case .LBrace:
		advance(p)
		r := Record_P{}
		for !at(p, .RBrace) && !at(p, .EOF) {
			n := expect_field_name(p, "for a field name")
			fp := Field_Pat{name = text(p, n)}
			if accept(p, .Colon) do fp.pat = parse_pattern(p)
			else {
				if n.kind != .Ident {
					d := diag.error(p.sink, "Z0110", n.span, "`%s` is a keyword, so it can't name a variable; bind the field to another name", fp.name)
					diag.with_fix(d, "bind it", n.span, fmt.tprintf("%s: %s_", fp.name, fp.name))
				}
				fp.pat = new_pat(n.span, Bind_P{name = fp.name})
			}
			append(&r.fields, fp)
			if !accept(p, .Comma) do break
		}
		e := expect(p, .RBrace, "to close the record pattern")
		return new_pat(diag.span_join(t.span, e.span), r)
	case .LBracket:
		advance(p)
		l := List_P{}
		for !at(p, .RBracket) && !at(p, .EOF) {
			if accept(p, .Ellipsis) {
				l.rest = parse_pattern(p)
				break
			}
			append(&l.elems, parse_pattern(p))
			if !accept(p, .Comma) do break
		}
		e := expect(p, .RBracket, "to close the list pattern")
		return new_pat(diag.span_join(t.span, e.span), l)
	}
	d := diag.error(p.sink, "Z0110", t.span, "expected a pattern, found %s", tok_text(t.kind))
	diag.with_help(d, "patterns: `_`, `name`, `Ctor(a, b)`, `42`, `\"s\"`, `{ field }`, `[first, ...rest]`")
	advance(p)
	return new_pat(t.span, Wild_P{})
}

// ---------------------------------------------------------------- type syntax

parse_type :: proc(p: ^Parser) -> ^Type_Expr {
	te := parse_type_base(p)
	// `Todo[]` (TypeScript, Java, C#): a list
	for at(p, .LBracket) && peek(p, 1).kind == .RBracket {
		advance(p)
		close := advance(p)
		inner := p.src[te.span.lo - p.base:te.span.hi - p.base]
		span := diag.span_join(te.span, close.span)
		d := diag.error(p.sink, "Z0130", span, "a list type is written `List<%s>`", inner)
		diag.with_fix(d, fmt.tprintf("write `List<%s>`", inner), span, fmt.tprintf("List<%s>", inner), .Machine)
		n := Named_T{name = "List"}
		append(&n.args, te)
		lt := new(Type_Expr)
		lt^ = Type_Expr{span = span, v = n}
		te = lt
	}
	return te
}

// A named type at the cursor (`Name`, `Name<Args>`, `mod.Name`, `Name[Ctors]`); `name`
// overrides the written name (a foreign one, already reported).
@(private)
parse_named_type :: proc(p: ^Parser, name: string) -> ^Type_Expr {
	t := peek(p)
	qualified := t.kind == .Ident && peek(p, 1).kind == .Dot && peek(p, 2).kind == .Upper
	advance(p)
	n := Named_T{name = name != "" ? name : text(p, t)}
	end_span := t.span
	if qualified {
		// `net.Error`: a type of the module imported as `net` (spec §20.6)
		advance(p)
		u := advance(p)
		n.name = fmt.aprintf("%s.%s", text(p, t), text(p, u))
		end_span = u.span
	}
	if accept(p, .Lt) {
		for !at(p, .Gt) && !at(p, .EOF) {
			append(&n.args, parse_type(p))
			// `Fail<A | B>` lists the members of an error union (the form `zl sig` prints)
			if !accept(p, .Comma) && !accept(p, .Pipe) do break
		}
		end_span = close_type_args(p)
	}
	if at(p, .LBracket) && peek(p, 1).kind != .RBracket { // `T[]` is a list (parse_type)
		advance(p)
		// a restricted constructor set: only these constructors (spec §5.3)
		for at(p, .Upper) {
			append(&n.ctors, text(p, advance(p)))
			if !accept(p, .Pipe) && !accept(p, .Comma) do break
		}
		end_span = expect(p, .RBracket, "to close the constructor set (`UserError[InvalidId | UserNotFound]`)").span
	}
	te := new(Type_Expr)
	te^ = Type_Expr{span = diag.span_join(t.span, end_span), v = n}
	return te
}

// The `>` that closes type arguments. A `>=` right after them (`m: Map<K, V>= [:]`) is that `>`
// followed by the binding's `=`: the token is split, as `>>` already is two `>`s.
@(private)
close_type_args :: proc(p: ^Parser) -> Span {
	if at(p, .Ge) {
		t := p.toks[p.pos]
		gt := Token{kind = .Gt, span = Span{t.span.lo, t.span.lo + 1}}
		eq := Token{kind = .Assign, span = Span{t.span.lo + 1, t.span.hi}}
		p.toks[p.pos] = eq
		inject_at(&p.toks, p.pos, gt)
	}
	return expect(p, .Gt, "to close the type arguments").span
}

// Other languages' names for Zlang's types (`string`, `number`, `Array`, `HashMap`).
@(private)
foreign_type_name :: proc(w: string) -> string {
	switch w {
	case "Array", "Vec", "ArrayList", "list", "Sequence", "IList", "ReadonlyArray": return "List"
	case "HashMap", "Dictionary", "dict", "Dict", "Record", "TreeMap", "BTreeMap", "IDictionary": return "Map"
	case "HashSet", "TreeSet", "BTreeSet", "set": return "Set"
	case "void", "None", "Void", "nil": return "()"
	}
	m := foreign_prim(w)
	return m == w ? "" : m
}

// Rust's macros at the cursor (`name!(…)`): `println!`/`print!`/`eprintln!` as `print` of the
// interpolated text, `format!` as that text, `vec![…]` as the list, `assert!`, `assert_eq!`,
// `assert_ne!`, `panic!`, and `matches!(x, P)` as `match x with P then true _ then false end`.
// Nil for any other.
@(private)
rust_macro :: proc(p: ^Parser) -> ^Expr {
	name_tok := peek(p)
	name := text(p, name_tok)
	switch name {
	case "println", "print", "eprintln", "eprint", "format", "panic", "vec", "assert", "assert_eq", "assert_ne", "matches", "write", "writeln":
	case: return nil
	}
	if name == "write" || name == "writeln" do return nil
	advance(p)
	bang := advance(p)
	open := advance(p)
	close_kind: Tok = open.kind == .LBracket ? .RBracket : .RParen
	src :: proc(p: ^Parser, x: ^Expr) -> string {return p.src[x.span.lo - p.base:x.span.hi - p.base]}
	if name == "vec" {
		l := List_E{}
		texts := make([dynamic]string, context.temp_allocator)
		skip_nl(p)
		for !at(p, close_kind) && !at(p, .EOF) {
			x := parse_expr(p)
			append(&l.elems, x)
			append(&texts, src(p, x))
			skip_nl(p)
			if !accept(p, .Comma) do break
			skip_nl(p)
		}
		close := expect(p, close_kind, "to close `vec!`")
		span := diag.span_join(name_tok.span, close.span)
		repl := fmt.tprintf("[%s]", strings.join(texts[:], ", ", context.temp_allocator))
		d := diag.error(p.sink, "Z0111", Span{name_tok.span.lo, bang.span.hi}, "a list is written `[…]`")
		diag.with_fix(d, fmt.tprintf("write `%s`", repl), span, repl, .Machine)
		return new_expr(span, l)
	}
	if name == "matches" {
		x := parse_expr(p)
		expect(p, .Comma, "after the value `matches!` tests")
		pat_lo := peek(p).span.lo
		pat := parse_pattern(p)
		pat_src := p.src[pat_lo - p.base:prev_span(p).hi - p.base]
		close := expect(p, close_kind, "to close `matches!`")
		span := diag.span_join(name_tok.span, close.span)
		// a constructor without fields is tested with `==` (equality is derived); anything else
		// needs the `match`, one arm per line
		repl := ""
		cp, is_ctor := pat.v.(Ctor_P)
		if is_ctor && len(cp.args) == 0 {
			repl = fmt.tprintf("%s == %s", src(p, x), pat_src)
		} else {
			ind := indent_text(p, name_tok)
			repl = fmt.tprintf("match %s with\n%s    %s then true\n%s    _ then false\n%send", src(p, x), ind, pat_src, ind, ind)
		}
		d := diag.error(p.sink, "Z0111", Span{name_tok.span.lo, bang.span.hi}, "Zlang has no `matches!`: write `%s`", repl)
		diag.with_fix(d, "write the `match`", span, repl, .Machine)
		m := Match_E{scrutinee = x}
		append(&m.arms, Arm{pat = pat, body = new_expr(span, Bool_E{value = true})}, Arm{pat = new_pat(span, Wild_P{}), body = new_expr(span, Bool_E{value = false})})
		return new_expr(span, m)
	}
	args := make([dynamic]^Expr, context.temp_allocator)
	skip_nl(p)
	for !at(p, close_kind) && !at(p, .EOF) {
		append(&args, parse_expr(p))
		skip_nl(p)
		if !accept(p, .Comma) do break
		skip_nl(p)
	}
	close := expect(p, close_kind, "to close the macro call")
	span := diag.span_join(name_tok.span, close.span)
	zl := ""
	switch name {
	case "println", "print":    zl = "print"
	case "eprintln", "eprint":  zl = "eprint"
	case "panic":               zl = "panic"
	case "assert":              zl = "assert"
	case "assert_eq":           zl = "assertEq"
	case "assert_ne":           zl = "assertNe"
	}
	// the format string, its `{}` holes filled with the arguments (`{:.1}` keeps its spec)
	text_arg := ""
	text_expr: ^Expr
	rest := 0
	if (name != "assert" && name != "assert_eq" && name != "assert_ne") && len(args) > 0 {
		lit, isl := args[0].v.(Str_E)
		raw := p.src[args[0].span.lo - p.base:args[0].span.hi - p.base]
		if isl || strings.has_prefix(raw, "\"") {
			_ = lit
			b := strings.builder_make(context.temp_allocator)
			parts := make([dynamic]^Expr)
			lit_b := strings.builder_make(context.temp_allocator)
			inner := len(raw) >= 2 ? raw[1:len(raw) - 1] : ""
			next := 1
			strings.write_byte(&b, '"')
			for i := 0; i < len(inner); i += 1 {
				ch := inner[i]
				if ch == '{' && i + 1 < len(inner) && inner[i + 1] == '{' {
					strings.write_string(&b, "\\{")
					strings.write_byte(&lit_b, '{')
					i += 1
					continue
				}
				if ch == '}' && i + 1 < len(inner) && inner[i + 1] == '}' {
					strings.write_byte(&b, '}')
					strings.write_byte(&lit_b, '}')
					i += 1
					continue
				}
				if ch == '{' {
					j := i + 1
					for j < len(inner) && inner[j] != '}' do j += 1
					hole := inner[i + 1:j]
					hname, spec := hole, ""
					if c := strings.index_byte(hole, ':'); c >= 0 {
						hname, spec = hole[:c], hole[c + 1:]
					}
					arg: ^Expr
					arg_src := hname
					if hname == "" {
						if next < len(args) {
							arg = args[next]
							arg_src = src(p, arg)
							next += 1
						}
					} else {
						arg = new_expr(args[0].span, Ident_E{name = strings.clone(hname)})
					}
					if arg == nil do return nil
					if strings.builder_len(lit_b) > 0 {
						append(&parts, new_expr(args[0].span, Str_E{value = strings.clone(strings.to_string(lit_b))}))
						strings.builder_reset(&lit_b)
					}
					if spec != "" {
						c := Call_E{callee = new_expr(args[0].span, Ident_E{name = "format_value"})}
						append(&c.args, arg, new_expr(args[0].span, Str_E{value = strings.clone(spec)}))
						append(&parts, new_expr(arg.span, c))
						fmt.sbprintf(&b, "{{%s:%s}}", arg_src, spec)
					} else {
						append(&parts, arg)
						fmt.sbprintf(&b, "{{%s}}", arg_src)
					}
					i = j
					continue
				}
				if ch == '\\' && i + 1 < len(inner) {
					strings.write_string(&b, inner[i:i + 2])
					switch inner[i + 1] {
					case 'n': strings.write_byte(&lit_b, '\n')
					case 't': strings.write_byte(&lit_b, '\t')
					case: strings.write_byte(&lit_b, inner[i + 1])
					}
					i += 1
					continue
				}
				strings.write_byte(&b, ch)
				strings.write_byte(&lit_b, ch)
			}
			strings.write_byte(&b, '"')
			if strings.builder_len(lit_b) > 0 do append(&parts, new_expr(args[0].span, Str_E{value = strings.clone(strings.to_string(lit_b))}))
			text_arg = strings.to_string(b)
			if len(parts) == 1 {
				if _, iss := parts[0].v.(Str_E); iss do text_expr = parts[0]
			}
			if text_expr == nil do text_expr = new_expr(args[0].span, Interp_E{parts = parts})
			rest = next
		}
	}
	repl := ""
	out: ^Expr
	if name == "format" {
		if text_expr == nil do return nil
		repl = text_arg
		out = text_expr
	} else {
		call_args := make([dynamic]string, context.temp_allocator)
		c := Call_E{callee = new_expr(name_tok.span, Ident_E{name = zl})}
		if text_expr != nil {
			append(&call_args, text_arg)
			append(&c.args, text_expr)
		} else {
			for a in args {
				append(&call_args, src(p, a))
				append(&c.args, a)
			}
		}
		_ = rest
		repl = fmt.tprintf("%s(%s)", zl, strings.join(call_args[:], ", ", context.temp_allocator))
		out = new_expr(span, c)
	}
	d := diag.error(p.sink, "Z0111", Span{name_tok.span.lo, bang.span.hi}, "Zlang has no macros: write `%s`", repl)
	diag.with_fix(d, "write it as a call", span, repl, .Machine)
	return out
}

// `make(chan T, n)`, `make(chan T)`, `make(map[K]V)`, `make([]T, 0)` (Go): `Channel.bounded(n)`,
// `Channel.new()`, `[:]`, `[]`. Nil (nothing consumed) for any other `make`.
@(private)
go_make :: proc(p: ^Parser) -> ^Expr {
	k2 := peek(p, 2)
	is_chan := k2.kind == .Ident && text(p, k2) == "chan"
	is_map := k2.kind == .Ident && text(p, k2) == "map"
	is_list := k2.kind == .LBracket && peek(p, 3).kind == .RBracket
	if !is_chan && !is_map && !is_list do return nil
	kw := advance(p)
	advance(p) // `(`
	marks := len(p.sink.diags)
	te := parse_type(p)
	resize(&p.sink.diags, marks) // the whole call is rewritten, type and all
	_ = te
	size: ^Expr
	if accept(p, .Comma) do size = parse_expr(p)
	if accept(p, .Comma) do parse_expr(p) // a capacity
	close := expect(p, .RParen, "to close `make`")
	span := diag.span_join(kw.span, close.span)
	repl := ""
	app := diag.Applicability.Machine
	out: ^Expr
	switch {
	case is_chan:
		m := new_expr(span, Ident_E{name = "Channel"})
		if size != nil {
			ss := p.src[size.span.lo - p.base:size.span.hi - p.base]
			repl = fmt.tprintf("Channel.bounded(%s)", ss)
			c := Call_E{callee = new_expr(span, Field_E{object = m, name = "bounded", name_span = kw.span})}
			append(&c.args, size)
			out = new_expr(span, c)
		} else {
			// unbuffered: a send waits for its receiver, a rendezvous
			repl = "Channel.bounded(0)"
			c := Call_E{callee = new_expr(span, Field_E{object = m, name = "bounded", name_span = kw.span})}
			append(&c.args, new_expr(span, Int_E{value = 0}))
			out = new_expr(span, c)
		}
	case is_map:
		repl = "[:]"
		out = new_expr(span, Call_E{callee = new_expr(span, Field_E{object = new_expr(span, Ident_E{name = "Map"}), name = "new", name_span = kw.span})})
	case:
		repl = "[]"
		if size != nil {
			if lit, isl := size.v.(Int_E); !isl || lit.value != 0 do app = .Review // `make([]int, n)` holds n zeros
		}
		out = new_expr(span, List_E{})
	}
	d := diag.error(p.sink, "Z0201", kw.span, "Zlang has no `make`: write `%s`", repl)
	diag.with_fix(d, fmt.tprintf("write `%s`", repl), span, repl, app)
	return out
}

// A Go duration's text as Zlang's: `time.Second` → `Duration.seconds(1)`, `500 * time.Millisecond`
// → `Duration.ms(500)`; "" when it is neither.
@(private)
go_duration_text :: proc(d: string) -> string {
	units := [][2]string{{"Nanosecond", "ns"}, {"Microsecond", "us"}, {"Millisecond", "ms"}, {"Second", "seconds"}, {"Minute", "minutes"}, {"Hour", "hours"}}
	d := strings.trim_space(d)
	for u in units {
		unit := fmt.tprintf("time.%s", u[0])
		if d == unit do return fmt.tprintf("Duration.%s(1)", u[1])
		if strings.has_suffix(d, unit) {
			n := strings.trim_space(d[:len(d) - len(unit)])
			if strings.has_suffix(n, "*") do return fmt.tprintf("Duration.%s(%s)", u[1], strings.trim_space(n[:len(n) - 1]))
		}
	}
	return ""
}

// `select { case v := <-ch: … case <-time.After(d): … }` (Go): a receive with a deadline, which
// is `match Async.timeout(d, => ch.receive()) with Some(v) then … None then … end`. Reported
// with that rewrite and skipped (the next pass reads the match); false for any other shape.
@(private)
go_select :: proc(p: ^Parser) -> bool {
	kw := peek(p)
	// find the cases: `case <header>:` lines up to the matching `}`
	Case :: struct {
		header:   string,
		body_lo:  int, // source offsets of the body (after the colon's line)
		body_hi:  int,
	}
	cases := make([dynamic]Case, context.temp_allocator)
	i := p.pos + 2
	depth := 1
	close := -1
	for i < len(p.toks) && p.toks[i].kind != .EOF {
		tk := p.toks[i]
		if tk.kind == .LBrace do depth += 1
		if tk.kind == .RBrace {
			depth -= 1
			if depth == 0 {close = i; break}
		}
		if depth == 1 && tk.kind == .Ident && (text(p, tk) == "case" || text(p, tk) == "default") && p.toks[i - 1].kind == .Newline {
			// the header runs to the line's last colon
			ls := int(tk.span.hi - p.base)
			le := ls
			for le < len(p.src) && p.src[le] != '\n' do le += 1
			line := strings.trim_right_space(p.src[ls:le])
			if !strings.has_suffix(line, ":") do return false
			if len(cases) > 0 {
				ls2 := int(tk.span.lo - p.base)
				for ls2 > 0 && p.src[ls2 - 1] != '\n' do ls2 -= 1
				cases[len(cases) - 1].body_hi = ls2
			}
			append(&cases, Case{header = text(p, tk) == "default" ? "default" : strings.trim_space(line[:len(line) - 1]), body_lo = le + 1})
		}
		i += 1
	}
	if close < 0 || len(cases) != 2 do return false
	cls := int(p.toks[close].span.lo - p.base)
	for cls > 0 && p.src[cls - 1] != '\n' do cls -= 1
	cases[1].body_hi = cls
	recv, timeout := -1, -1
	name, ch, dur := "_", "", ""
	for c, ci in cases {
		h := c.header
		if strings.has_prefix(h, "<-time.After(") && strings.has_suffix(h, ")") {
			timeout = ci
			dur = go_duration_text(h[len("<-time.After("):len(h) - 1])
			continue
		}
		rest := h
		if k := strings.index(h, ":="); k >= 0 {
			name = strings.trim_space(h[:k])
			rest = strings.trim_space(h[k + 2:])
		}
		if !strings.has_prefix(rest, "<-") do return false
		recv = ci
		ch = strings.trim_space(rest[2:])
	}
	if recv < 0 || timeout < 0 || dur == "" || ch == "" do return false
	indent := indent_text(p, kw)
	body :: proc(p: ^Parser, c: Case) -> string {
		if c.body_lo >= c.body_hi do return ""
		return strings.trim_right(p.src[c.body_lo:c.body_hi], " \t")
	}
	b1 := body(p, cases[recv])
	b2 := body(p, cases[timeout])
	repl := fmt.tprintf("match Async.timeout(%s, => %s.receive()) with\n%s    Some(%s) then\n%s%s    None then\n%s%send", dur, ch, indent, name, b1, indent, b2, indent)
	d := diag.error(p.sink, "Z0111", kw.span, "Zlang waits for a channel with a deadline using `Async.timeout`")
	diag.with_help(d, "`Async.timeout(d, => ch.receive())` is `Some(item)`, or `None` once `d` passes; `select` over several channels is `Async.race([…])`")
	diag.with_fix(d, "write the `match`", Span{kw.span.lo, p.toks[close].span.hi}, repl, .Machine)
	for p.pos <= close do advance(p)
	return true
}

// `time.Millisecond` and Go's other `time` units as `Duration`'s constructor names ("" if not).
@(private)
go_time_unit :: proc(p: ^Parser, e: ^Expr) -> string {
	f, isf := e.v.(Field_E)
	if !isf do return ""
	id, isid := f.object.v.(Ident_E)
	if !isid || id.name != "time" do return ""
	switch f.name {
	case "Nanosecond":  return "ns"
	case "Microsecond": return "us"
	case "Millisecond": return "ms"
	case "Second":      return "seconds"
	case "Minute":      return "minutes"
	case "Hour":        return "hours"
	}
	return ""
}

// A Go type form at the cursor: `*T`, `[]T`, `map[K]V`, `chan T`, `<-chan T`, `chan<- T`, read as
// Zlang's (`T`, `List<T>`, `Map<K, V>`, `Channel<T>`) with Z0130 and its fix. Nil when none.
@(private)
go_type :: proc(p: ^Parser) -> ^Type_Expr {
	t := peek(p)
	adjacent :: proc(a, b: Token) -> bool {return a.span.hi == b.span.lo}
	named :: proc(name: string, span: Span, args: ..^Type_Expr) -> ^Type_Expr {
		n := Named_T{name = name}
		for a in args do append(&n.args, a)
		te := new(Type_Expr)
		te^ = Type_Expr{span = span, v = n}
		return te
	}
	report :: proc(p: ^Parser, span: Span, msg: string, repl: string) {
		d := diag.error(p.sink, "Z0130", span, "%s", msg)
		diag.with_fix(d, fmt.tprintf("write `%s`", repl), span, repl, .Machine)
	}
	src :: proc(p: ^Parser, te: ^Type_Expr) -> string {return p.src[te.span.lo - p.base:te.span.hi - p.base]}
	#partial switch t.kind {
	case .Amp:
		// `&str`, `&mut Vec<T>` (Rust): a borrow is the value itself here
		advance(p)
		if at(p, .Ident) && text(p, peek(p)) == "mut" do advance(p)
		inner := parse_type(p)
		d := diag.error(p.sink, "Z0130", t.span, "a parameter is the value itself: no `&`")
		diag.with_fix(d, "remove `&`", Span{t.span.lo, inner.span.lo}, "", .Machine)
		inner.span = diag.span_join(t.span, inner.span)
		return inner
	case .Star:
		// a pointer: Zlang passes values (and shares through `Ref`)
		advance(p)
		inner := parse_type(p)
		span := diag.span_join(t.span, inner.span)
		report(p, span, "Zlang has no pointers: a value is passed as it is (share mutable state with a `Ref`)", src(p, inner))
		inner.span = span
		return inner
	case .LBracket:
		if peek(p, 1).kind != .RBracket {
			// `[T]` (Rust's slice): a list
			if !(peek(p, 1).kind == .Upper || peek(p, 1).kind == .Ident) do return nil
			advance(p)
			inner := parse_type(p)
			close := expect(p, .RBracket, "to close the slice type")
			span := diag.span_join(t.span, close.span)
			repl := fmt.tprintf("List<%s>", src(p, inner))
			report(p, span, fmt.tprintf("a list type is written `%s`", repl), repl)
			return named("List", span, inner)
		}
		advance(p)
		advance(p)
		inner := parse_type(p)
		span := diag.span_join(t.span, inner.span)
		repl := fmt.tprintf("List<%s>", src(p, inner))
		report(p, span, fmt.tprintf("a list type is written `%s`", repl), repl)
		return named("List", span, inner)
	case .Lt:
		// `<-chan T`: a channel this side only receives from
		if !(peek(p, 1).kind == .Minus && adjacent(t, peek(p, 1)) && peek(p, 2).kind == .Ident && text(p, peek(p, 2)) == "chan") do return nil
		advance(p)
		advance(p)
		advance(p)
		inner := parse_type(p)
		span := diag.span_join(t.span, inner.span)
		repl := fmt.tprintf("Channel<%s>", src(p, inner))
		report(p, span, fmt.tprintf("a channel type is written `%s`", repl), repl)
		return named("Channel", span, inner)
	case .Ident:
		w := text(p, t)
		if w == "map" && peek(p, 1).kind == .LBracket {
			advance(p)
			advance(p)
			k := parse_type(p)
			expect(p, .RBracket, "after the map's key type")
			v := parse_type(p)
			span := diag.span_join(t.span, v.span)
			repl := fmt.tprintf("Map<%s, %s>", src(p, k), src(p, v))
			report(p, span, fmt.tprintf("a map type is written `%s`", repl), repl)
			return named("Map", span, k, v)
		}
		if w == "chan" {
			advance(p)
			// `chan<- T`: a channel this side only sends to
			if at(p, .Lt) && peek(p, 1).kind == .Minus && adjacent(peek(p), peek(p, 1)) {
				advance(p)
				advance(p)
			}
			inner := parse_type(p)
			span := diag.span_join(t.span, inner.span)
			repl := fmt.tprintf("Channel<%s>", src(p, inner))
			report(p, span, fmt.tprintf("a channel type is written `%s`", repl), repl)
			return named("Channel", span, inner)
		}
	}
	return nil
}

@(private)
parse_type_base :: proc(p: ^Parser) -> ^Type_Expr {
	if g := go_type(p); g != nil do return g
	t := peek(p)
	if t.kind == .String {
		// `other: "Point"` (Python's forward reference): Zlang's types are known in any order
		raw := text(p, t)
		inner := len(raw) >= 2 ? raw[1:len(raw) - 1] : ""
		if len(inner) > 0 && inner[0] >= 'A' && inner[0] <= 'Z' {
			advance(p)
			d := diag.error(p.sink, "Z0130", t.span, "a type is named, not quoted: `%s`", inner)
			diag.with_fix(d, fmt.tprintf("write `%s`", inner), t.span, inner, .Machine)
			te := new(Type_Expr)
			te^ = Type_Expr{span = t.span, v = Named_T{name = inner}}
			return te
		}
	}
	if t.kind == .Ident || t.kind == .Upper {
		// `string`, `number`, `Array<T>`, `HashMap<K, V>`: Zlang's own names (a lowercase
		// type name is a type variable, so `string` would silently mean "any type")
		w := text(p, t)
		if zl := foreign_type_name(w); zl != "" && !(t.kind == .Ident && peek(p, 1).kind == .Dot) {
			d := diag.error(p.sink, "Z0130", t.span, "Zlang's name for `%s` is `%s`", w, zl)
			diag.with_fix(d, fmt.tprintf("write `%s`", zl), t.span, zl, .Machine)
			if zl == "()" {
				advance(p)
				te := new(Type_Expr)
				te^ = Type_Expr{span = t.span, v = Unit_T{}}
				return te
			}
			if t.kind == .Ident {
				// read the rest as the named type it is
				advance(p)
				n := Named_T{name = zl}
				end_span := t.span
				if accept(p, .Lt) {
					for !at(p, .Gt) && !at(p, .EOF) {
						append(&n.args, parse_type(p))
						if !accept(p, .Comma) do break
					}
					end_span = close_type_args(p)
				}
				te := new(Type_Expr)
				te^ = Type_Expr{span = diag.span_join(t.span, end_span), v = n}
				return te
			}
			p.toks[p.pos].kind = .Upper
			// an Upper foreign name continues below with its Zlang name
			res := parse_named_type(p, zl)
			return res
		}
	}
	qualified := t.kind == .Ident && peek(p, 1).kind == .Dot && peek(p, 2).kind == .Upper
	#partial switch t.kind {
	case .Upper, .Ident:
		if t.kind == .Ident && !qualified {
			advance(p)
			te := new(Type_Expr)
			te^ = Type_Expr{span = t.span, v = Var_T{name = text(p, t)}}
			return te
		}
		return parse_named_type(p, "")
	case .LParen:
		advance(p)
		params: [dynamic]^Type_Expr
		for !at(p, .RParen) && !at(p, .EOF) {
			append(&params, parse_type(p))
			if !accept(p, .Comma) do break
		}
		close := expect(p, .RParen, "to close the type")
		if accept(p, .Arrow) {
			f := Fun_T{params = params}
			f.ret = parse_type(p)
			if accept(p, .Bang) do f.eff = parse_row(p)
			te := new(Type_Expr)
			te^ = Type_Expr{span = diag.span_join(t.span, f.ret.span), v = f}
			return te
		}
		if len(params) == 0 {
			te := new(Type_Expr)
			te^ = Type_Expr{span = diag.span_join(t.span, close.span), v = Unit_T{}}
			return te
		}
		if len(params) == 1 do return params[0]
		r := Record_T{}
		for pt, i in params do append(&r.fields, Field_T{name = fmt.aprintf("_%d", i), ty = pt})
		te := new(Type_Expr)
		te^ = Type_Expr{span = diag.span_join(t.span, close.span), v = r}
		return te
	case .LBrace:
		advance(p)
		r := Record_T{}
		for !at(p, .RBrace) && !at(p, .EOF) {
			n := expect_field_name(p, "for a field name")
			expect(p, .Colon, "after the field name")
			ft := Field_T{name = text(p, n), ty = parse_type(p), span = n.span}
			// a default, as in the block form: `type Todo = { done: Bool = false }`
			if accept(p, .Assign) do ft.default = parse_expr(p)
			append(&r.fields, ft)
			if !accept(p, .Comma) do break
		}
		e := expect(p, .RBrace, "to close the record type")
		te := new(Type_Expr)
		te^ = Type_Expr{span = diag.span_join(t.span, e.span), v = r}
		return te
	}
	diag.error(p.sink, "Z0110", t.span, "expected a type, found %s", tok_text(t.kind))
	te := new(Type_Expr)
	te^ = Type_Expr{span = t.span, v = Unit_T{}}
	return te
}

parse_row :: proc(p: ^Parser) -> ^Row_T {
	start := expect(p, .LBrace, "to start the effect row (`! { Console, Fail<E> }`)")
	r := new(Row_T)
	for !at(p, .RBrace) && !at(p, .EOF) {
		append(&r.labels, parse_type(p))
		if !accept(p, .Comma) do break
	}
	e := expect(p, .RBrace, "to close the effect row")
	r.span = diag.span_join(start.span, e.span)
	return r
}

// `for (` … `;` … `)`: a C-style loop header.
@(private)
c_style_for :: proc(p: ^Parser) -> bool {
	depth := 0
	for i := p.pos + 1; i < len(p.toks); i += 1 {
		#partial switch p.toks[i].kind {
		case .LParen: depth += 1
		case .RParen:
			depth -= 1
			if depth == 0 do return false
		case .Newline:
			// the lexer reports `;` (Z0105) and hands it on as a newline
			t := p.toks[i]
			return depth > 0 && t.span.hi - t.span.lo == 1 && p.src[t.span.lo - p.base] == ';'
		case .EOF: return false
		}
	}
	return false
}

// The header of a foreign for-each loop at `for` (p.pos): the binder names, the token index
// where the iterable starts, and whether the iterable sits inside the header's parentheses.
// Forms: `x in` (Python, Rust, Swift, Lua, Ruby), `k, v in` (Python), `(k, v) in` (Rust),
// `(const x of` (JavaScript), `(String x :` (Java, C#'s `foreach (var x in`).
@(private)
for_each_header :: proc(p: ^Parser) -> (names: [dynamic]Token, start: int, parens: bool, ok: bool) {
	names = make([dynamic]Token, context.temp_allocator)
	tk :: proc(p: ^Parser, i: int) -> Token {return i < len(p.toks) ? p.toks[i] : Token{kind = .EOF}}
	word :: proc(p: ^Parser, i: int, w: string) -> bool {return tk(p, i).kind == .Ident && text(p, tk(p, i)) == w}
	i := p.pos + 1
	// `for _, x := range xs {` (Go): the value's name; `for x := range xs` too
	if tk(p, i).kind == .Ident && tk(p, i + 1).kind == .Comma && tk(p, i + 2).kind == .Ident && tk(p, i + 3).kind == .Colon && tk(p, i + 4).kind == .Assign && word(p, i + 5, "range") && text(p, tk(p, i)) == "_" {
		append(&names, tk(p, i + 2))
		return names, i + 6, false, true
	}
	if tk(p, i).kind == .Ident && tk(p, i + 1).kind == .Colon && tk(p, i + 2).kind == .Assign && word(p, i + 3, "range") {
		append(&names, tk(p, i))
		return names, i + 4, false, true
	}
	if tk(p, i).kind == .Ident && word(p, i + 1, "in") {
		append(&names, tk(p, i))
		return names, i + 2, false, true
	}
	// `a, b, c in` (Python): names separated by commas
	if tk(p, i).kind == .Ident && tk(p, i + 1).kind == .Comma {
		k := i
		for tk(p, k).kind == .Ident && tk(p, k + 1).kind == .Comma && tk(p, k + 2).kind == .Ident do k += 2
		if word(p, k + 1, "in") {
			for x := i; x <= k; x += 2 do append(&names, tk(p, x))
			return names, k + 2, false, true
		}
	}
	if tk(p, i).kind != .LParen do return names, 0, false, false
	j := i + 1
	// `(a, b, c) in` (Rust)
	if tk(p, j).kind == .Ident && tk(p, j + 1).kind == .Comma {
		k := j
		for tk(p, k).kind == .Ident && tk(p, k + 1).kind == .Comma && tk(p, k + 2).kind == .Ident do k += 2
		if tk(p, k + 1).kind == .RParen && word(p, k + 2, "in") {
			for x := j; x <= k; x += 2 do append(&names, tk(p, x))
			return names, k + 3, false, true
		}
	}
	// inside the parentheses: an optional declaration word or type, the name, then `of`/`in`/`:`
	if word(p, j, "const") || word(p, j, "let") || word(p, j, "var") || word(p, j, "final") || word(p, j, "auto") || tk(p, j).kind == .Upper || (tk(p, j).kind == .Ident && foreign_prim(text(p, tk(p, j))) != text(p, tk(p, j))) {
		// (`for (char c : s)`, `for (int v : xs)`: a primitive type names it too)
		if tk(p, j + 1).kind == .Ident do j += 1
	}
	if tk(p, j).kind == .Ident && (word(p, j + 1, "of") || word(p, j + 1, "in") || tk(p, j + 1).kind == .Colon) {
		append(&names, tk(p, j))
		return names, j + 2, true, true
	}
	return names, 0, false, false
}

// `for x in xs { … }`, `for (const x of xs) { … }`, `for k, v in m:` and the like: reported
// with a machine rewrite to `xs.each do |x| … end` (`m.each do |k, v|`; a range or Python's
// `range(n)` becomes `for(0..n) do |x| … end`), and parsed as that call, so the body is checked
// with the names bound instead of cascading.
@(private)
foreign_for_in :: proc(p: ^Parser) -> ^Expr {
	names, start, parens, _ := for_each_header(p)
	kw := advance(p) // `for`
	p.pos = start
	opener := -1
	saved: Tok
	iter: ^Expr
	head_hi: u32
	if parens {
		// the iterable runs to the header's closing `)`
		if at(p, .RParen) || at(p, .Newline) || at(p, .EOF) {
			d := diag.error(p.sink, "Z0111", kw.span, "Zlang has no `for … of`: write `xs.each do |x| ... end`")
			_ = d
			skip_until_end(p)
			return new_expr(kw.span, Unit_E{})
		}
		iter = parse_expr(p)
		close := expect(p, .RParen, "to close the `for` header")
		head_hi = close.span.hi
		if at(p, .LBrace) {
			opener = p.pos
			saved = .LBrace
			head_hi = advance(p).span.hi
		}
	} else {
		// the block opener: the last `{`, `do` or `:` on this line
		depth := 0
		for i := p.pos; i < len(p.toks); i += 1 {
			k := p.toks[i].kind
			if k == .Newline || k == .EOF do break
			#partial switch k {
			case .LParen, .LBracket: depth += 1
			case .RParen, .RBracket: depth -= 1
			case .LBrace, .Do, .Colon: if depth == 0 do opener = i
			}
		}
		if opener == p.pos || at(p, .Newline) || at(p, .EOF) {
			// no iterable to rewrite: report and skip the header
			d := diag.error(p.sink, "Z0111", kw.span, "Zlang has no `for … in`: write `xs.each do |x| ... end`")
			diag.with_help(d, "`for` is a library function over a range: `for(0..n) do |i| ... end`")
			skip_until_end(p)
			return new_expr(kw.span, Unit_E{})
		}
		if opener >= 0 {
			saved = p.toks[opener].kind
			p.toks[opener].kind = .Newline // the iterable ends here
		}
		iter = parse_expr(p)
		head_hi = iter.span.hi
		if opener >= 0 {
			p.toks[opener].kind = saved
			head_hi = p.toks[opener].span.hi
			p.pos = opener + 1
		}
	}
	iter_text := p.src[iter.span.lo - p.base:iter.span.hi - p.base]
	// Python's `range(n)` / `range(a, b)` is Zlang's `0..n` / `a..b`
	ranged := false
	if c, ok := iter.v.(Call_E); ok && len(names) == 1 {
		if id, isid := c.callee.v.(Ident_E); isid && id.name == "range" && (len(c.args) == 1 || len(c.args) == 2) {
			lo := len(c.args) == 2 ? c.args[0] : new_expr(iter.span, Int_E{value = 0})
			hi := c.args[len(c.args) - 1]
			r := Call_E{callee = new_expr(iter.span, Ident_E{name = "Range"})}
			append(&r.args, lo, hi)
			src_of :: proc(p: ^Parser, x: ^Expr) -> string {return p.src[x.span.lo - p.base:x.span.hi - p.base]}
			iter_text = len(c.args) == 2 ? fmt.tprintf("%s..%s", src_of(p, lo), src_of(p, hi)) : fmt.tprintf("0..%s", src_of(p, hi))
			iter = new_expr(iter.span, r)
			ranged = true
		}
	}
	if c, ok := iter.v.(Call_E); ok && len(names) == 1 {
		if id, isid := c.callee.v.(Ident_E); isid && id.name == "Range" do ranged = true
	}
	binders := make([dynamic]string, context.temp_allocator)
	for n in names do append(&binders, text(p, n))
	xs := strings.join(binders[:], ", ", context.temp_allocator)
	// three or more names unpack a tuple element (`|(a, b, c)|`); two are a map's key and
	// value (`|k, v|`; for a list of pairs the checker offers `|(k, v)|`)
	if len(names) >= 3 do xs = fmt.tprintf("(%s)", xs)
	recv := iter_text
	if _, isbin := iter.v.(Binary_E); isbin do recv = fmt.tprintf("(%s)", iter_text)
	header := ranged ? fmt.tprintf("for(%s) do |%s|", iter_text, xs) : fmt.tprintf("%s.each do |%s|", recv, xs)
	d := diag.error(p.sink, "Z0111", kw.span, "Zlang has no `for … %s`: write `%s ... end`", parens ? "of" : "in", header)
	diag.with_help(d, "`for` is a library function over a range; a list, map or set is iterated with `.each do |x| ... end` (a map's block takes the key and the value)")
	// the body's diagnostics may grow the list: hold an index, not `d`
	di := len(p.sink.diags) - 1
	fix := diag.Fix{title = fmt.tprintf("rewrite as `%s`", header), applicability = .Machine}
	append(&fix.edits, diag.Edit{Span{kw.span.lo, head_hi}, header})
	brace := opener >= 0 && saved == .LBrace
	if opener >= 0 && saved == .Colon && at(p, .Newline) && python_body_ahead(p, kw) {
		// `for x in xs:` (Python): the body is the lines indented below the header
		body, close := python_block(p, line_indent(p, kw), indent_text(p, kw))
		append(&fix.edits, close)
		append(&p.sink.diags[di].fixes, fix)
		lam := new_expr(body.span, Lambda_E{body = body, is_block = true})
		l := &lam.v.(Lambda_E)
		for n in names do append(&l.params, Param{name = text(p, n), span = n.span})
		callee := ranged ? new_expr(kw.span, Ident_E{name = "for"}) : new_expr(iter.span, Field_E{object = iter, name = "each", name_span = kw.span})
		c := Call_E{callee = callee}
		if ranged do append(&c.args, iter)
		append(&c.args, lam)
		return new_expr(diag.span_join(kw.span, prev_span(p)), c)
	}
	body := parse_block(p, brace ? {.RBrace} : {.End})
	close_tok := peek(p)
	if brace {
		if at(p, .RBrace) {
			advance(p)
			append(&fix.edits, diag.Edit{close_tok.span, "end"})
		} else {
			expect(p, .RBrace, "to close the `for` body")
		}
	} else {
		expect(p, .End, "to close the `for` body")
	}
	append(&p.sink.diags[di].fixes, fix)
	lam := new_expr(body.span, Lambda_E{body = body, is_block = true})
	l := &lam.v.(Lambda_E)
	if len(names) >= 3 {
		hidden := fmt.aprintf("$tuple%d", kw.span.lo)
		append(&l.params, Param{name = hidden, span = kw.span})
		if b, isb := &body.v.(Block_E); isb {
			stmts: [dynamic]Stmt
			for n, i in names {
				let := new(Let_S)
				field := new_expr(n.span, Field_E{object = new_expr(n.span, Ident_E{name = hidden}), name = fmt.aprintf("_%d", i), name_span = n.span})
				let^ = Let_S{name = text(p, n), name_span = n.span, value = field, span = n.span}
				append(&stmts, let)
			}
			for st in b.stmts do append(&stmts, st)
			b.stmts = stmts
		}
	} else {
		for n in names do append(&l.params, Param{name = text(p, n), span = n.span})
	}
	callee := ranged ? new_expr(kw.span, Ident_E{name = "for"}) : new_expr(iter.span, Field_E{object = iter, name = "each", name_span = kw.span})
	c := Call_E{callee = callee}
	if ranged do append(&c.args, iter)
	append(&c.args, lam)
	return new_expr(diag.span_join(kw.span, prev_span(p)), c)
}

// Whether a token of this kind can begin an operand (after a foreign prefix like `await`).
@(private)
starts_operand :: proc(k: Tok) -> bool {
	#partial switch k {
	case .Ident, .Upper, .Int, .Float, .String, .LParen, .LBracket: return true
	}
	return false
}

// The rewrite of a Go three-clause `for` header on the line of `kw` (ending in `{`).
@(private)
go_for_header :: proc(p: ^Parser, kw: Token) -> (string, bool) {
	parts, _, ok := go_for_parts(p, kw)
	if !ok do return "", false
	return fmt.tprintf("for(%s%s%s) do |%s|", parts.lo, parts.op, parts.hi, parts.name), true
}

// The parts of a Go three-clause header after `kw`, and the source offset its text starts at.
@(private)
go_for_parts :: proc(p: ^Parser, kw: Token) -> (C_For, int, bool) {
	ls := int(kw.span.hi - p.base)
	le := ls
	for le < len(p.src) && p.src[le] != '\n' do le += 1
	line := strings.trim_right_space(p.src[ls:le])
	if !strings.has_suffix(line, "{") || strings.count(line, ";") != 2 do return {}, 0, false
	inner := line[:len(line) - 1]
	parts, ok := c_for_parts(inner)
	return parts, ls, ok
}

// `i = a; i < b; i++` (or `<=`, `i += 1`, `++i`, with a `let`/`int`/`var` declaration) as
// `for(a..b) do |i|`. ok is false for any other loop shape.
@(private)
c_for_header :: proc(h: string) -> (header: string, ok: bool) {
	parts, found := c_for_parts(h)
	if !found do return "", false
	return fmt.tprintf("for(%s%s%s) do |%s|", parts.lo, parts.op, parts.hi, parts.name), true
}

C_For :: struct {
	name, lo, op, hi: string, // `for(lo..hi) do |name|` (op `..` or `..=`)
	lo_off, hi_off:   int,    // where lo and hi start in the header text
}

@(private)
c_for_parts :: proc(h: string) -> (result: C_For, ok: bool) {
	parts := strings.split(h, ";", context.temp_allocator)
	if len(parts) != 3 do return {}, false
	init := strings.trim_space(parts[0])
	for kw in ([]string{"let ", "var ", "int ", "auto ", "long ", "size_t ", "usize ", "mut "}) {
		init = strings.trim_space(strings.trim_prefix(init, kw))
	}
	eq := strings.index_byte(init, '=')
	if eq < 0 do return {}, false
	name := strings.trim_space(init[:eq])
	if c := strings.index_byte(name, ':'); c >= 0 do name = strings.trim_space(name[:c]) // `i: Int`
	lo := strings.trim_space(init[eq + 1:])
	cond := strings.trim_space(parts[1])
	op := ".."
	hi := ""
	if strings.has_prefix(cond, name) {
		rest := strings.trim_space(cond[len(name):])
		if strings.has_prefix(rest, "<=") {
			op = "..="
			hi = strings.trim_space(rest[2:])
		} else if strings.has_prefix(rest, "<") {
			hi = strings.trim_space(rest[1:])
		}
	}
	step := strings.trim_space(parts[2])
	step_ok := step == fmt.tprintf("%s++", name) || step == fmt.tprintf("++%s", name) || step == fmt.tprintf("%s += 1", name) || step == fmt.tprintf("%s = %s + 1", name, name)
	if name == "" || lo == "" || hi == "" || !step_ok do return {}, false
	lo_off := strings.index(h, lo)
	hi_off := len(parts[0]) + 1 + strings.index(parts[1], hi)
	return C_For{name = name, lo = lo, op = op, hi = hi, lo_off = lo_off, hi_off = hi_off}, true
}

// The `{` that ends a `switch x {` line (the token index), or -1.
@(private)
switch_opener :: proc(p: ^Parser) -> int {
	depth := 0
	for i := p.pos + 1; i < len(p.toks); i += 1 {
		#partial switch p.toks[i].kind {
		case .LParen, .LBracket: depth += 1
		case .RParen, .RBracket: depth -= 1
		case .Newline, .EOF:     return -1
		case .LBrace:
			if depth == 0 && i + 1 < len(p.toks) && p.toks[i + 1].kind == .Newline do return i
		}
	}
	return -1
}

// `switch x { case A: … break; case B, C: … default: … }` (C, Java, JavaScript, Go, Swift):
// parsed as `match x with A then … B | C then … _ then … end`, with that machine rewrite.
// Empty cases fall through into the next (`case 1: case 2:` is `1 | 2`), `break` lines are
// dropped, and a switch without `default` gets `_ then ()` (it did nothing on a miss) unless
// every case is a constructor, which usually covers the type.
@(private)
foreign_switch :: proc(p: ^Parser) -> ^Expr {
	opener := switch_opener(p)
	kw := advance(p)
	p.toks[opener].kind = .Newline // the scrutinee ends here
	scrut := parse_expr(p)
	p.toks[opener].kind = .LBrace
	p.pos = opener + 1
	brace := p.toks[opener].span
	src_of :: proc(p: ^Parser, lo, hi: u32) -> string {return strings.trim_space(p.src[lo - p.base:hi - p.base])}
	scrut_text := src_of(p, kw.span.hi, brace.lo)
	if len(scrut_text) >= 2 && scrut_text[0] == '(' && scrut_text[len(scrut_text) - 1] == ')' {
		if _, tuple := scrut.v.(Record_E); !tuple do scrut_text = strings.trim_space(scrut_text[1:len(scrut_text) - 1]) // `switch (x)`: the parentheses go
	}
	d := diag.error(p.sink, "Z0111", kw.span, "Zlang uses `match`, not `switch`: `match %s with Pattern then ... end`", scrut_text)
	diag.with_help(d, "arms don't fall through, so there is no `break`; `case A, B:` is the or-pattern `A | B then`; `default:` is `_ then`")
	di := len(p.sink.diags) - 1 // the arms' diagnostics may grow the list: hold an index, not `d`
	fix := diag.Fix{title = "rewrite as `match`", applicability = .Machine}
	append(&fix.edits, diag.Edit{Span{kw.span.lo, brace.hi}, fmt.tprintf("match %s with", scrut_text)})
	m := Match_E{scrutinee = scrut}
	ok := true
	has_default := false
	all_ctors := true
	group: [dynamic]^Pattern
	group.allocator = context.temp_allocator
	group_lo: u32
	saved_breaks := p.switch_breaks
	p.switch_breaks = make([dynamic]Span, context.temp_allocator)
	p.in_switch += 1
	end_span := brace
	for {
		skip_nl(p)
		if at(p, .RBrace) {
			close := advance(p)
			end_span = close.span
			if !has_default && (!all_ctors || len(m.arms) == 0) {
				append(&fix.edits, diag.Edit{close.span, "_ then ()\nend"})
				append(&m.arms, Arm{pat = new_pat(close.span, Wild_P{}), body = new_expr(close.span, Unit_E{})})
			} else {
				append(&fix.edits, diag.Edit{close.span, "end"})
			}
			break
		}
		if at(p, .EOF) {
			expect(p, .RBrace, "to close the `switch`")
			ok = false
			break
		}
		head := peek(p)
		w := at(p, .Ident) ? text(p, head) : ""
		if w != "case" && w != "default" {
			e := diag.error(p.sink, "Z0110", head.span, "expected `case` or `default` in the `switch`")
			_ = e
			ok = false
			skip_line(p)
			continue
		}
		advance(p)
		if len(group) == 0 do group_lo = head.span.lo
		if w == "default" {
			has_default = true
			append(&group, new_pat(head.span, Wild_P{}))
		} else {
			for {
				pat := parse_pattern(p)
				if _, isc := pat.v.(Ctor_P); !isc do all_ctors = false
				append(&group, pat)
				if !accept(p, .Comma) do break
			}
		}
		colon := expect(p, .Colon, "after the `case` patterns")
		breaks_before := len(p.switch_breaks)
		body := parse_block(p, {.RBrace})
		empty := false
		if b, isb := body.v.(Block_E); isb && len(b.stmts) == 0 {
			if len(p.switch_breaks) == breaks_before && !at(p, .RBrace) {
				continue // an empty case falls through: its patterns join the next case's
			}
			empty = true // `case 1: break`: does nothing
		}
		pat := group[0]
		texts := make([dynamic]string, context.temp_allocator)
		wild := false
		for g in group {
			if _, isw := g.v.(Wild_P); isw do wild = true
			append(&texts, src_of(p, g.span.lo, g.span.hi))
		}
		if wild {
			// `case 1: default:` is just `_`
			pat = new_pat(head.span, Wild_P{})
			clear(&texts)
			append(&texts, "_")
		} else if len(group) > 1 {
			o := Or_P{}
			for g in group do append(&o.alts, g)
			pat = new_pat(diag.span_join(group[0].span, group[len(group) - 1].span), o)
		}
		header := fmt.tprintf("%s then%s", strings.join(texts[:], " | ", context.temp_allocator), empty ? " ()" : "")
		append(&fix.edits, diag.Edit{Span{group_lo, colon.span.hi}, header})
		append(&m.arms, Arm{pat = pat, body = body})
		clear(&group)
	}
	p.in_switch -= 1
	for b in p.switch_breaks do append(&fix.edits, diag.Edit{b, ""})
	p.switch_breaks = saved_breaks
	if ok && len(m.arms) > 0 do append(&p.sink.diags[di].fixes, fix)
	return new_expr(diag.span_join(kw.span, end_span), m)
}

// Whether the line starting at token i is `| Pattern then ...`: an OCaml-style match arm (its
// `|` reported by parse_match), not a bitwise-or continuing the line before.
@(private)
pipe_arm_line :: proc(p: ^Parser, i: int) -> bool {
	if i >= len(p.toks) || p.toks[i].kind != .Pipe do return false
	depth := 0
	for j := i + 1; j < len(p.toks); j += 1 {
		#partial switch p.toks[j].kind {
		case .LParen, .LBracket, .LBrace: depth += 1
		case .RParen, .RBracket, .RBrace: depth -= 1
		case .Newline, .EOF:              return false
		case .Then:                       if depth == 0 do return true
		}
	}
	return false
}

// The capitalized name of a `type`, `effect` or `handler` declaration. A lowercase name
// (`effect log`) is reported with the capitalized form as a machine fix and declared under
// that form, so a lowercase word never becomes a type-namespace name (where it could collide
// with a function such as `for`).
@(private)
decl_name :: proc(p: ^Parser, what, plural: string) -> (Token, string) {
	if at(p, .Ident) {
		t := advance(p)
		w := text(p, t)
		up := fmt.aprintf("%s%s", strings.to_upper(w[:1], context.temp_allocator), w[1:])
		d := diag.error(p.sink, "Z0110", t.span, "%s names are capitalized: `%s %s`", what, what, up)
		diag.with_fix(d, fmt.tprintf("capitalize: `%s`", up), t.span, up, .Machine)
		return t, up
	}
	t := expect(p, .Upper, fmt.tprintf("for the %s name (%s are capitalized)", what, plural))
	if t.kind != .Upper do return t, fmt.aprintf("$bad%d", t.span.lo) // nothing usable: a name that clashes with nothing
	return t, text(p, t)
}

// `try { … } catch (e) { … } [finally { … }]` (JavaScript, Java, C#, Kotlin, Swift's `do`):
// parsed as `handle … with fn Fail.raise(e) … end end`, inside `ensure(=> cleanup) do … end`
// for a `finally`, with that rewrite. A typed catch (`catch (IOException e)`) becomes a
// catch-all, so its rewrite is for review; so is a `finally` of more than one statement,
// which is parsed but not rewritten.
@(private)
foreign_try :: proc(p: ^Parser) -> ^Expr {
	kw := advance(p)
	open1 := advance(p) // `{`
	d0 := diag.error(p.sink, "Z0111", kw.span, "Zlang has no `try`: errors are effects, recovered with `handle … with fn Fail.raise(e) … end end`")
	diag.with_help(d0, "raise with `fail(MyError(...))`; `fn Fail.raise(e: T)` recovers only errors of type `T`")
	di := len(p.sink.diags) - 1 // the blocks' diagnostics may grow the list: hold an index, not a pointer
	body := parse_block(p, {.RBrace})
	close1 := expect(p, .RBrace, "to close the `try` block")
	src_of :: proc(p: ^Parser, lo, hi: u32) -> string {return strings.trim_space(p.src[lo - p.base:hi - p.base])}
	if !(at(p, .Ident) && text(p, peek(p)) == "catch") {
		diag.with_note(&p.sink.diags[di], "a `try` without `catch` recovers nothing: write the body on its own")
		return body
	}
	advance(p) // `catch`
	// the binding: `(e)`, `(e: T)` (Kotlin, TypeScript), `(T e)` (Java, C#), `e`, or none
	name, ty_text := "", ""
	review := false
	if at(p, .LParen) {
		lp := advance(p)
		toks := make([dynamic]Token, context.temp_allocator)
		for !at(p, .RParen) && !at(p, .EOF) && !at(p, .Newline) do append(&toks, advance(p))
		rp := expect(p, .RParen, "to close the `catch` binding")
		n := len(toks)
		if n == 1 && toks[0].kind == .Ident {
			name = text(p, toks[0])
		} else if n >= 3 && toks[0].kind == .Ident && toks[1].kind == .Colon {
			name = text(p, toks[0])
			ty_text = src_of(p, toks[2].span.lo, rp.span.lo)
		} else if n >= 2 && toks[n - 1].kind == .Ident {
			name = text(p, toks[n - 1])
			ty_text = src_of(p, lp.span.hi, toks[n - 1].span.lo)
		} else if n > 0 {
			review = true
		}
	} else if at(p, .Ident) {
		name = text(p, advance(p))
	}
	switch ty_text {
	case "Exception", "Error", "Throwable", "BaseException", "Any", "any", "unknown", "Object", "object", "dynamic", "error":
		ty_text = "" // a catch-all
	}
	if strings.contains(ty_text, "|") || strings.contains(ty_text, "<") {
		review = true // a multi-catch or generic type: the rewrite catches everything
		ty_text = ""
	}
	open2 := expect(p, .LBrace, "to open the `catch` block")
	handler := parse_block(p, {.RBrace})
	close2 := expect(p, .RBrace, "to close the `catch` block")
	cleanup: ^Expr
	close3 := close2
	cleanup_text := ""
	if at(p, .Ident) && text(p, peek(p)) == "finally" && peek(p, 1).kind == .LBrace {
		advance(p)
		advance(p)
		cleanup = parse_block(p, {.RBrace})
		close3 = expect(p, .RBrace, "to close the `finally` block")
		if b, isb := cleanup.v.(Block_E); isb && len(b.stmts) == 1 do cleanup_text = src_of(p, cleanup.span.lo, cleanup.span.hi)
	}
	param := name != "" ? name : "_"
	if ty_text != "" do param = fmt.tprintf("%s: %s", param, ty_text)
	// indentation of the `try` line, so the rewrite reads right before `zl fmt` runs
	ls := kw.span.lo - p.base
	for ls > 0 && p.src[ls - 1] != '\n' do ls -= 1
	ind := p.src[ls:kw.span.lo - p.base]
	fix := diag.Fix{title = "rewrite as `handle … with fn Fail.raise(e) … end end`", applicability = review ? .Review : .Machine}
	head := cleanup != nil ? fmt.tprintf("ensure(=> %s) do\n%shandle", cleanup_text, ind) : "handle"
	append(&fix.edits, diag.Edit{Span{kw.span.lo, open1.span.hi}, head})
	append(&fix.edits, diag.Edit{Span{close1.span.lo, open2.span.hi}, fmt.tprintf("with\n%s    fn Fail.raise(%s)", ind, param)})
	tail := fmt.tprintf("    end\n%send", ind)
	if cleanup != nil do tail = fmt.tprintf("    end\n%send\n%send", ind, ind)
	append(&fix.edits, diag.Edit{Span{close2.span.lo, close3.span.hi}, tail})
	d := &p.sink.diags[di]
	if cleanup == nil || cleanup_text != "" do append(&d.fixes, fix)
	if review do diag.with_note(d, "the rewrite catches every error; narrow it with `fn Fail.raise(e: ErrorType)`")
	cl := new(Clause)
	cl.effect = "Fail"
	cl.op = "raise"
	cl.body = handler
	cl.span = diag.span_join(close1.span, close2.span)
	if name != "" {
		pr := Param{name = name, span = close1.span}
		if ty_text != "" {
			te := new(Type_Expr)
			te^ = Type_Expr{span = close1.span, v = Named_T{name = strings.clone(ty_text)}}
			pr.ann = te
		}
		append(&cl.params, pr)
		append(&cl.pats, new_pat(close1.span, Bind_P{name = name}))
	} else {
		append(&cl.params, Param{name = "$cp0", span = close1.span})
		append(&cl.pats, new_pat(close1.span, Wild_P{}))
	}
	h := Handle_E{body = body}
	append(&h.items, cl)
	e := new_expr(diag.span_join(kw.span, close2.span), h)
	if cleanup == nil do return e
	// `finally`: ensure(=> cleanup) do <handle> end
	clam := new_expr(cleanup.span, Lambda_E{body = cleanup})
	blam := new_expr(e.span, Lambda_E{body = e, is_block = true})
	c := Call_E{callee = new_expr(kw.span, Ident_E{name = "ensure"})}
	append(&c.args, clam, blam)
	return new_expr(diag.span_join(kw.span, close3.span), c)
}

// A number token that is a tuple field path: digits, or digits `.` digits (`0.1` in `t.0.1`).
@(private)
tuple_path :: proc(w: string) -> bool {
	if len(w) == 0 || w[0] == '.' || w[len(w) - 1] == '.' do return false
	dots := 0
	for c in w {
		if c == '.' {dots += 1; continue}
		if c < '0' || c > '9' do return false
	}
	return dots <= 1
}

// `if c then return v end` followed by more of a function's body (a guard clause): Zlang has
// no `return`, and `if c then v else <the rest> end` means the same, so the rest of the body
// is parsed as the `else` branch and the `return` diagnostic gets that rewrite as its fix.
// Only at the top of a function body, where the end of the block is the end of the function.
@(private)
guard_return :: proc(p: ^Parser, s: Stmt, returns_before: int, terms: Terminators, arm_mode: bool) -> bool {
	e, ise := s.(^Expr)
	if !ise do return false
	ife, isif := &e.v.(If_E)
	if !isif || ife.else_b != nil || len(p.return_diags) != returns_before + 1 do return false
	// more statements must follow
	i := p.pos
	for i < len(p.toks) && p.toks[i].kind == .Newline do i += 1
	if i >= len(p.toks) || p.toks[i].kind == .EOF || p.toks[i].kind in terms do return false
	end_lo := e.span.hi - 3
	if e.span.hi < 3 || e.span.hi - p.base > u32(len(p.src)) || p.src[end_lo - p.base:e.span.hi - p.base] != "end" do return false
	p.fn_body = true // the rest is still the function's body: more guards may follow
	rest := parse_block_ex(p, terms, arm_mode)
	// `if x == None then return v end` (or `x.isNone()`): the rest uses `x` as a value, as
	// narrowing languages allow, so the guard is a `match` that rebinds `x` (refinement)
	narrowed := none_test(p, ife.cond)
	cond_span := ife.cond.span
	if narrowed != "" {
		m := Match_E{scrutinee = new_expr(cond_span, Ident_E{name = narrowed})}
		append(&m.arms, Arm{pat = new_pat(cond_span, Ctor_P{name = "None"}), body = ife.then_b})
		some := Ctor_P{name = "Some"}
		append(&some.args, new_pat(cond_span, Bind_P{name = narrowed}))
		append(&m.arms, Arm{pat = new_pat(cond_span, some), body = rest})
		e.v = m
	} else {
		ife.else_b = rest
	}
	e.span = diag.span_join(e.span, rest.span)
	di := p.return_diags[returns_before]
	for &site in p.return_sites do if site.diag == di do site.guarded = true
	if di < 0 || di >= len(p.sink.diags) || p.sink.diags[di].code != "Z0111" || len(p.sink.diags[di].fixes) == 0 do return true
	// the fix: drop `return`, the guard's `end` becomes `else`, and the body gets one more `end`
	close := peek(p)
	ls := close.span.lo - p.base
	for ls > 0 && p.src[ls - 1] != '\n' do ls -= 1
	indent := p.src[ls:close.span.lo - p.base]
	f := &p.sink.diags[di].fixes[0]
	f.applicability = .Machine
	if narrowed != "" {
		f.title = fmt.tprintf("write the guard as `match %s with None then v Some(%s) then <rest of the body> end`", narrowed, narrowed)
		append(&f.edits, diag.Edit{Span{e.span.lo, cond_span.hi}, fmt.tprintf("match %s with\nNone", narrowed)})
		append(&f.edits, diag.Edit{Span{end_lo, end_lo + 3}, fmt.tprintf("\nSome(%s) then", narrowed)})
	} else {
		f.title = "write the guard as `if … then v else <rest of the body> end`"
		append(&f.edits, diag.Edit{Span{end_lo, end_lo + 3}, "else"})
	}
	append(&f.edits, diag.Edit{Span{close.span.lo, close.span.lo}, fmt.tprintf("end\n%s", indent)})
	return true
}

// `x == None`, `None == x` or `x.isNone()` for a local `x`: its name, else "".
@(private)
none_test :: proc(p: ^Parser, cond: ^Expr) -> string {
	is_none :: proc(x: ^Expr) -> bool {
		id, ok := x.v.(Ident_E)
		return ok && id.name == "None"
	}
	local :: proc(x: ^Expr) -> string {
		if id, ok := x.v.(Ident_E); ok && len(id.name) > 0 && id.name[0] >= 'a' && id.name[0] <= 'z' do return id.name
		return ""
	}
	#partial switch v in cond.v {
	case Binary_E:
		if v.op != .Eq do return ""
		if is_none(v.rhs) do return local(v.lhs)
		if is_none(v.lhs) do return local(v.rhs)
	case Call_E:
		if f, isf := v.callee.v.(Field_E); isf && f.name == "isNone" && len(v.args) == 0 do return local(f.object)
	}
	return ""
}

// Standard-library modules of Python, JavaScript (Node) and Go that agents import by habit.
@(private)
foreign_stdlib_module :: proc(name: string) -> bool {
	switch name {
	case "os", "sys", "json", "re", "time", "math", "subprocess", "pathlib", "shutil", "glob",
	     "random", "datetime", "collections", "itertools", "functools", "typing", "fs", "path",
	     "child_process", "util", "process", "io", "strings", "strconv", "fmt", "bufio", "csv",
	     "argparse", "logging", "asyncio", "threading", "dataclasses", "enum", "string",
	     "java", "javax", "kotlin", "scala":
		return true
	}
	return false
}

// `[f(x) for x in xs if p(x)]` (Python): a comprehension is `xs.filter(x => p(x)).map(x => f(x))`,
// reported with that machine rewrite and parsed as it.
@(private)
comprehension :: proc(p: ^Parser, open: Token, elem: ^Expr, close_kind: Tok) -> ^Expr {
	kw := advance(p) // `for`
	name := advance(p)
	src :: proc(p: ^Parser, x: ^Expr) -> string {return p.src[x.span.lo - p.base:x.span.hi - p.base]}
	if !(at(p, .Ident) && text(p, peek(p)) == "in") {
		d := diag.error(p.sink, "Z0111", kw.span, "Zlang has no list comprehensions: write `xs.map(x => …)`")
		_ = d
		for !at(p, close_kind) && !at(p, .EOF) && !at(p, .Newline) do advance(p)
		accept(p, close_kind)
		return new_expr(open.span, List_E{})
	}
	advance(p) // `in`
	iter := parse_expr(p)
	cond: ^Expr
	if accept(p, .If) do cond = parse_expr(p)
	close := expect(p, close_kind, close_kind == .RBracket ? "to close the list" : "to close the generator expression")
	x := text(p, name)
	recv := src(p, iter)
	if _, isbin := iter.v.(Binary_E); isbin do recv = fmt.tprintf("(%s)", recv)
	repl := recv
	if cond != nil do repl = fmt.tprintf("%s.filter(%s => %s)", repl, x, src(p, cond))
	identity := false
	if id, isid := elem.v.(Ident_E); isid && id.name == x do identity = true
	if !identity do repl = fmt.tprintf("%s.map(%s => %s)", repl, x, src(p, elem))
	whole := Span{open.span.lo, close.span.hi}
	d := diag.error(p.sink, "Z0111", kw.span, "Zlang has no list comprehensions: write `%s`", repl)
	diag.with_fix(d, fmt.tprintf("write `%s`", repl), whole, repl, .Machine)
	lambda :: proc(x: string, span: Span, body: ^Expr) -> ^Expr {
		lam := Lambda_E{body = body}
		append(&lam.params, Param{name = x, span = span})
		return new_expr(body.span, lam)
	}
	out := iter
	if cond != nil {
		c := Call_E{callee = new_expr(iter.span, Field_E{object = out, name = "filter", name_span = kw.span})}
		append(&c.args, lambda(x, name.span, cond))
		out = new_expr(whole, c)
	}
	if !identity {
		c := Call_E{callee = new_expr(iter.span, Field_E{object = out, name = "map", name_span = kw.span})}
		append(&c.args, lambda(x, name.span, elem))
		out = new_expr(whole, c)
	}
	return out
}

// Whether only newlines remain before the block's terminator.
@(private)
at_block_end :: proc(p: ^Parser, terms: Terminators) -> bool {
	i := p.pos
	for i < len(p.toks) && p.toks[i].kind == .Newline do i += 1
	return i >= len(p.toks) || p.toks[i].kind == .EOF || p.toks[i].kind in terms
}

// `enum Cell { Empty, X, O }` (TypeScript, Rust, Java, Swift with `case`): a variant type,
// parsed as `type Cell  Empty  X  O end` with that machine rewrite. Payloads keep their types,
// with other languages' names for Zlang's primitives (`f64`, `number`, `string`) mapped.
@(private)
foreign_enum :: proc(p: ^Parser) -> ^Type_Decl {
	kw := advance(p)
	name := advance(p)
	td := new(Type_Decl)
	td.name = text(p, name)
	ok := true
	if !at(p, .LBrace) {
		d := diag.error(p.sink, "Z0111", kw.span, "Zlang has no `enum`: a variant type is `type %s  A  B end`", td.name)
		_ = d
		skip_until_end(p)
		td.span = diag.span_join(kw.span, name.span)
		return td
	}
	open := advance(p)
	lines := make([dynamic]string, context.temp_allocator)
	prim :: proc(w: string) -> string {
		switch w {
		case "f64", "f32", "double", "float", "number", "Double", "Number": return "Float"
		case "i8", "i16", "i32", "i64", "isize", "u8", "u16", "u32", "u64", "usize", "int", "long", "Integer", "Long": return "Int"
		case "bool", "boolean", "Boolean": return "Bool"
		case "string", "str", "String": return "String"
		}
		return w
	}
	for {
		skip_nl(p)
		if at(p, .RBrace) || at(p, .EOF) do break
		if at(p, .Ident) && text(p, peek(p)) == "case" do advance(p) // Swift
		if !at(p, .Upper) {
			ok = false
			skip_line(p)
			continue
		}
		v := advance(p)
		ctor := Ctor_Decl{name = text(p, v), span = v.span}
		line := text(p, v)
		if accept(p, .LParen) {
			parts := make([dynamic]string, context.temp_allocator)
			for !at(p, .RParen) && !at(p, .EOF) {
				if (at(p, .Ident) || at(p, .Upper)) && (peek(p, 1).kind == .Comma || peek(p, 1).kind == .RParen) {
					t := advance(p)
					w := prim(text(p, t))
					te := new(Type_Expr)
					te^ = Type_Expr{span = t.span, v = Named_T{name = w}}
					append(&ctor.fields, te)
					append(&parts, w)
				} else {
					te := parse_type(p)
					append(&ctor.fields, te)
					append(&parts, p.src[te.span.lo - p.base:te.span.hi - p.base])
				}
				if !accept(p, .Comma) do break
			}
			expect(p, .RParen, "to close the variant's fields")
			line = fmt.tprintf("%s(%s)", line, strings.join(parts[:], ", ", context.temp_allocator))
		}
		if at(p, .Assign) || at(p, .LBrace) {
			ok = false // raw values (`= 1`) and struct variants (`{ x: f64 }`) have no rewrite
			for !at(p, .Comma) && !at(p, .Newline) && !at(p, .RBrace) && !at(p, .EOF) do advance(p)
		}
		append(&td.ctors, ctor)
		append(&lines, line)
		accept(p, .Comma)
	}
	close := expect(p, .RBrace, "to close the `enum`")
	td.span = diag.span_join(kw.span, close.span)
	body := strings.join(lines[:], "\n    ", context.temp_allocator)
	repl := fmt.tprintf("type %s\n    %s\nend", td.name, body)
	d := diag.error(p.sink, "Z0111", kw.span, "Zlang has no `enum`: a variant type is `type %s` with one constructor per line", td.name)
	if ok && len(lines) > 0 do diag.with_fix(d, "rewrite as a `type`", Span{kw.span.lo, close.span.hi}, repl, .Machine)
	_ = open
	return td
}

// A function whose `return`s exit from inside nested blocks (`lines.each do |l| … return x …
// end`): Zlang's early exit is `escape do |done| … done(x) … end`. The body is parsed as
// that, and the first such `return`'s diagnostic gets the whole rewrite as its fix.
@(private)
early_returns :: proc(p: ^Parser, f: ^Fn_Decl, from: int) {
	if from >= len(p.return_sites) do return // no `return` in this function: nothing to rewrite
	sites := p.return_sites[from:]
	// a `return` in tail position (the last statement of a branch of the function's last
	// `if` or `match`, recursively) is exact without the keyword: no `escape` needed for it
	tails := make(map[^Expr]bool, 8, context.temp_allocator)
	mark_tails(f.body, &tails)
	for &s in sites {
		if s.guarded || !(s.expr in tails) do continue
		s.guarded = true // handled here: the keyword goes
		if s.diag >= 0 && s.diag < len(p.sink.diags) && len(p.sink.diags[s.diag].fixes) == 1 {
			fx := &p.sink.diags[s.diag].fixes[0]
			fx.applicability = .Machine
			fx.title = "remove `return`: this is where the function ends"
		}
	}
	nested := 0
	for s in sites do if !s.top && !s.guarded do nested += 1
	if nested == 0 do return
	// the exit's name: `done`, unless the function already uses that word
	fn_src := p.src[f.body.span.lo - p.base:min(int(f.body.span.hi - p.base), len(p.src))]
	name := strings.contains(fn_src, "done") ? "exitWith" : "done"
	first := -1
	edits := make([dynamic]diag.Edit, context.temp_allocator)
	last_stmt: ^Expr
	if b, isb := f.body.v.(Block_E); isb && len(b.stmts) > 0 {
		if x, isx := b.stmts[len(b.stmts) - 1].(^Expr); isx do last_stmt = x
	}
	for &s in sites {
		if s.guarded do continue
		if first < 0 && !s.top do first = s.diag
		if s.top && s.expr == last_stmt {
			// the final `return x`: just `x`
			append(&edits, diag.Edit{Span{s.kw.lo, s.expr.span.lo}, ""})
			continue
		}
		append(&edits, diag.Edit{Span{s.kw.lo, s.expr.span.lo}, fmt.tprintf("%s(", name)})
		append(&edits, diag.Edit{Span{s.expr.span.hi, s.expr.span.hi}, ")"})
		inner := new_expr(s.expr.span, s.expr.v)
		c := Call_E{callee = new_expr(s.kw, Ident_E{name = name})}
		append(&c.args, inner)
		s.expr.v = c
	}
	// wrap the body: `escape do |done|` before its first statement, `end` before the
	// function's own close, each on its own line with that line's indentation
	body_lo := f.body.span.lo
	if b, isb := f.body.v.(Block_E); isb && len(b.stmts) > 0 {
		switch x in b.stmts[0] {
		case ^Expr:    body_lo = x.span.lo
		case ^Let_S:   body_lo = x.name_span.lo
		case ^Fn_Decl: body_lo = x.span.lo
		}
	}
	indent_at :: proc(p: ^Parser, at: u32) -> string {
		ls := at - p.base
		for ls > 0 && p.src[ls - 1] != '\n' do ls -= 1
		ind := p.src[ls:at - p.base]
		for ch in ind do if ch != ' ' && ch != '\t' do return ""
		return ind
	}
	close := peek(p)
	append(&edits, diag.Edit{Span{body_lo, body_lo}, fmt.tprintf("escape do |%s|\n%s", name, indent_at(p, body_lo))})
	if close.kind == .Newline {
		// a Python body: the function's own `end` goes after this line break, so the escape's
		// goes before it, on its own line
		append(&edits, diag.Edit{Span{close.span.lo, close.span.lo}, fmt.tprintf("\n%send", indent_at(p, body_lo))})
	} else {
		append(&edits, diag.Edit{Span{close.span.lo, close.span.lo}, fmt.tprintf("end\n%s", indent_at(p, close.span.lo))})
	}
	lam := Lambda_E{body = f.body, is_block = true}
	append(&lam.params, Param{name = name, span = f.body.span})
	call := Call_E{callee = new_expr(f.body.span, Ident_E{name = "escape"})}
	append(&call.args, new_expr(f.body.span, lam))
	wrapped := Block_E{}
	append(&wrapped.stmts, new_expr(f.body.span, call))
	f.body = new_expr(f.body.span, wrapped)
	// one fix for the whole rewrite; the other `return`s' own fixes would overlap it
	for s in sites do if !s.guarded && s.diag >= 0 && s.diag < len(p.sink.diags) do clear(&p.sink.diags[s.diag].fixes)
	if first >= 0 {
		fix := diag.Fix{title = fmt.tprintf("exit early with `escape do |%s| … %s(value) … end`", name, name), applicability = .Machine}
		for e in edits do append(&fix.edits, e)
		append(&p.sink.diags[first].fixes, fix)
	}
}

// `if c {` … `} else if d {` … `} else {` … `}` (C, Java, JavaScript, Rust, Go): parsed as the
// chain `if c then … else if d then … else … end`, with that machine rewrite (`{` → `then`,
// `} else` → `else`, the last `}` → `end`).
@(private)
brace_if :: proc(p: ^Parser, start: Span, cond: ^Expr) -> ^Expr {
	open := advance(p)
	d := diag.error(p.sink, "Z0110", open.span, "`if` is written `if cond then ... end`, without braces")
	_ = d
	di := len(p.sink.diags) - 1 // the branches may report more: hold the index
	fix := diag.Fix{title = "write `then` … `else` … `end`", applicability = .Machine}
	append(&fix.edits, diag.Edit{open.span, "then"})
	then_b := parse_block(p, {.RBrace})
	close := expect(p, .RBrace, "to close the `if` block")
	else_b: ^Expr
	end_span := close.span
	if close.kind == .RBrace && at(p, .Else) {
		else_kw := advance(p)
		if at(p, .If) {
			// `} else if d {`: the chain shares the inner `if`'s closing `end`
			append(&fix.edits, diag.Edit{Span{close.span.lo, else_kw.span.hi}, "else"})
			else_b = parse_if_chain(p)
			end_span = else_b.span
		} else if at(p, .LBrace) && (peek(p, 1).kind == .Newline || peek(p, 1).kind == .EOF) {
			b2 := advance(p)
			append(&fix.edits, diag.Edit{Span{close.span.lo, b2.span.hi}, "else"})
			else_b = parse_block(p, {.RBrace})
			c2 := expect(p, .RBrace, "to close the `else` block")
			if c2.kind == .RBrace do append(&fix.edits, diag.Edit{c2.span, "end"})
			end_span = c2.span
		} else {
			fix.applicability = .Review
			else_b = parse_block(p, {.End})
			end_span = expect(p, .End, "to close the `if`").span
		}
	} else if close.kind == .RBrace {
		append(&fix.edits, diag.Edit{close.span, "end"})
	}
	if close.kind == .RBrace do append(&p.sink.diags[di].fixes, fix)
	return new_expr(diag.span_join(start, end_span), If_E{cond = cond, then_b = then_b, else_b = else_b})
}

// Other languages' primitive type names, as Zlang's.
foreign_prim :: proc(w: string) -> string {
	switch w {
	case "f64", "f32", "double", "float", "float64", "float32", "number", "Double", "Number": return "Float"
	case "i8", "i16", "i32", "i64", "isize", "u8", "u16", "u32", "u64", "usize", "int", "int64", "int32", "uint", "long", "Integer", "Long", "short": return "Int"
	case "bool", "boolean", "Boolean": return "Bool"
	case "string", "str", "String", "char": return "String"
	}
	return w
}

// A struct's body at `{` (Go, Rust, C, Swift, TypeScript): fields `Name string`, `name: Type`,
// `pub name: Type,` or `int age;` become the record type's `name: Type` fields (names
// lowercased, primitives mapped), with that machine rewrite to `type T … end`.
@(private)
foreign_struct :: proc(p: ^Parser, td: ^Type_Decl, start: Span) {
	open := advance(p) // `{`
	td.is_record = true
	ok := true
	lines := make([dynamic]string, context.temp_allocator)
	lower :: proc(w: string) -> string {
		if len(w) == 0 || w[0] < 'A' || w[0] > 'Z' do return w
		// `Name` → `name`, `ID` → `id`, `URLPath` → `urlPath`
		k := 0
		for k < len(w) && w[k] >= 'A' && w[k] <= 'Z' do k += 1
		if k > 1 && k < len(w) do k -= 1
		return fmt.aprintf("%s%s", strings.to_lower(w[:k], context.temp_allocator), w[k:])
	}
	for {
		skip_nl(p)
		if at(p, .RBrace) || at(p, .EOF) do break
		for at(p, .Ident) && (text(p, peek(p)) == "pub" || text(p, peek(p)) == "public" || text(p, peek(p)) == "let" || text(p, peek(p)) == "var" || text(p, peek(p)) == "readonly") do advance(p)
		names := make([dynamic]Token, context.temp_allocator)
		ty_name := ""
		te: ^Type_Expr
		t0, t1 := peek(p), peek(p, 1)
		if (t0.kind == .Ident || t0.kind == .Upper) && t1.kind == .Colon {
			// `name: Type` (Rust, Swift, TypeScript)
			append(&names, advance(p))
			advance(p)
			te = parse_type(p)
		} else if t0.kind == .Ident && foreign_prim(text(p, t0)) != text(p, t0) && (t1.kind == .Ident || t1.kind == .Upper) {
			// `int age` (C, Java)
			advance(p)
			ty_name = foreign_prim(text(p, t0))
			append(&names, advance(p))
		} else if (t0.kind == .Ident || t0.kind == .Upper) && (t1.kind == .Ident || t1.kind == .Upper || t1.kind == .Comma || t1.kind == .LBracket || t1.kind == .Star) {
			// `Name string`, `A, B int`, `Tags []string` (Go)
			append(&names, advance(p))
			for accept(p, .Comma) do if at(p, .Ident) || at(p, .Upper) do append(&names, advance(p))
			if accept(p, .LBracket) {
				expect(p, .RBracket, "in a slice type")
				inner := advance(p)
				ty_name = fmt.aprintf("List<%s>", foreign_prim(text(p, inner)))
			} else {
				accept(p, .Star) // a pointer is the value itself here
				w := advance(p)
				ty_name = foreign_prim(text(p, w))
			}
		} else {
			ok = false
			skip_line(p)
			continue
		}
		for !at(p, .Newline) && !at(p, .RBrace) && !at(p, .EOF) do advance(p) // `,`, `;`, tags
		for n in names {
			fname := lower(text(p, n))
			ty := te
			ty_text := ty_name
			if ty == nil {
				ty = new(Type_Expr)
				ty^ = Type_Expr{span = n.span, v = Named_T{name = ty_name}}
				if strings.has_prefix(ty_name, "List<") {
					inner := new(Type_Expr)
					inner^ = Type_Expr{span = n.span, v = Named_T{name = ty_name[5:len(ty_name) - 1]}}
					l := Named_T{name = "List"}
					append(&l.args, inner)
					ty^ = Type_Expr{span = n.span, v = l}
				}
			} else {
				ty_text = p.src[te.span.lo - p.base:te.span.hi - p.base]
				if nt, isn := te.v.(Named_T); isn && len(nt.args) == 0 {
					mapped := foreign_prim(nt.name)
					ty_text = mapped
					ty.v = Named_T{name = mapped}
				}
			}
			append(&td.fields, Field_T{name = fname, ty = ty, span = n.span})
			append(&lines, fmt.tprintf("%s: %s", fname, ty_text))
		}
	}
	close := expect(p, .RBrace, "to close the struct")
	td.span = diag.span_join(start, close.span)
	d := diag.error(p.sink, "Z0111", start, "Zlang has no `struct`: a record is `type %s` with one `name: Type` field per line", td.name)
	diag.with_help(d, "Zlang's field names start with a lowercase letter; a record value is `{ name: \"Ada\", age: 36 }`")
	if ok && len(lines) > 0 {
		repl := fmt.tprintf("type %s\n    %s\nend", td.name, strings.join(lines[:], "\n    ", context.temp_allocator))
		diag.with_fix(d, "rewrite as a record `type`", Span{start.lo, close.span.hi}, repl, .Machine)
	}
	_ = open
}

// `Person{Name: x}` at `{`: the record literal, typed by its constructor, field names in
// Zlang's lowercase: `Person({ name: x })`.
@(private)
foreign_struct_literal :: proc(p: ^Parser, t: Token, name: string, span: Span) -> ^Expr {
	open := advance(p)
	r := Record_E{}
	parts := make([dynamic]string, context.temp_allocator)
	src :: proc(p: ^Parser, x: ^Expr) -> string {return p.src[x.span.lo - p.base:x.span.hi - p.base]}
	skip_nl(p)
	for !at(p, .RBrace) && !at(p, .EOF) {
		f := advance(p)
		fname := text(p, f)
		if len(fname) > 0 && fname[0] >= 'A' && fname[0] <= 'Z' {
			k := 0
			for k < len(fname) && fname[k] >= 'A' && fname[k] <= 'Z' do k += 1
			if k > 1 && k < len(fname) do k -= 1
			fname = fmt.aprintf("%s%s", strings.to_lower(fname[:k], context.temp_allocator), fname[k:])
		}
		if !at(p, .Colon) && (at(p, .Comma) || at(p, .RBrace) || at(p, .Newline)) {
			// `Reading { sensor, value }` (Rust's shorthand): the variable of that name
			append(&r.fields, Field_Init{name = fname, span = f.span, value = new_expr(f.span, Ident_E{name = text(p, f)})})
			append(&parts, fname)
		} else {
			expect(p, .Colon, "after the field name")
			v := parse_expr(p)
			append(&r.fields, Field_Init{name = fname, span = f.span, value = v})
			append(&parts, fmt.tprintf("%s: %s", fname, src(p, v)))
		}
		skip_nl(p)
		if !accept(p, .Comma) do break
		skip_nl(p)
	}
	close := expect(p, .RBrace, "to close the record")
	repl := len(parts) == 0 ? fmt.tprintf("%s({{}})", name) : fmt.tprintf("%s({{ %s }})", name, strings.join(parts[:], ", ", context.temp_allocator))
	if len(parts) == 0 {
		// Go's zero value `Person{}`: a record with defaults is `Person({})`
	}
	d := diag.error(p.sink, "Z0110", open.span, "a typed record is built `%s({{ … }})`, with lowercase field names", name)
	diag.with_fix(d, fmt.tprintf("write `%s`", repl), Span{t.span.lo, close.span.hi}, repl, .Machine)
	c := Call_E{callee = new_expr(span, Ident_E{name = name})}
	append(&c.args, new_expr(diag.span_join(open.span, close.span), r))
	return new_expr(diag.span_join(span, close.span), c)
}

// Whether the bracket just opened holds a slice `a:b` (a `:` at depth 0 before `]`).
@(private)
slice_ahead :: proc(p: ^Parser) -> bool {
	depth := 0
	for i := p.pos; i < len(p.toks); i += 1 {
		#partial switch p.toks[i].kind {
		case .LParen, .LBracket, .LBrace: depth += 1
		case .RParen, .RBrace: depth -= 1
		case .RBracket:
			if depth == 0 do return false
			depth -= 1
		case .Colon: if depth == 0 do return true
		case .Newline, .EOF: return false
		}
	}
	return false
}

// `xs[a:b]`, `xs[a:]`, `xs[:b]` (Python, Go): `xs.slice(a, b)`, `xs.drop(a)`, `xs.take(b)`.
@(private)
foreign_slice :: proc(p: ^Parser, obj: ^Expr, open: Token) -> ^Expr {
	src :: proc(p: ^Parser, x: ^Expr) -> string {return p.src[x.span.lo - p.base:x.span.hi - p.base]}
	lo, hi: ^Expr
	if !at(p, .Colon) do lo = parse_expr(p)
	expect(p, .Colon, "in the slice")
	if !at(p, .RBracket) do hi = parse_expr(p)
	close := expect(p, .RBracket, "to close the slice")
	method := "slice"
	args := make([dynamic]^Expr)
	repl: string
	o := src(p, obj)
	switch {
	case lo != nil && hi != nil:
		append(&args, lo, hi)
		repl = fmt.tprintf("%s.slice(%s, %s)", o, src(p, lo), src(p, hi))
	case lo != nil:
		method = "drop"
		append(&args, lo)
		repl = fmt.tprintf("%s.drop(%s)", o, src(p, lo))
	case hi != nil:
		method = "take"
		append(&args, hi)
		repl = fmt.tprintf("%s.take(%s)", o, src(p, hi))
	case:
		d := diag.error(p.sink, "Z0110", open.span, "`[:]` copies nothing in Zlang: values are immutable, so the value itself is the copy")
		diag.with_fix(d, "remove `[:]`", Span{open.span.lo, close.span.hi}, "", .Machine)
		return obj
	}
	d := diag.error(p.sink, "Z0110", open.span, "Zlang has no slice syntax: write `%s`", repl)
	diag.with_fix(d, fmt.tprintf("write `%s`", repl), Span{obj.span.lo, close.span.hi}, repl, .Machine)
	c := Call_E{callee = new_expr(open.span, Field_E{object = obj, name = method, name_span = open.span}), args = args}
	return new_expr(diag.span_join(obj.span, close.span), c)
}

// Whether the `(` here opens Go's result list: its `)` is followed by the body's `{` (a body
// that is just `()`, as in `fn noop() () end`, is not one).
@(private)
go_results_ahead :: proc(p: ^Parser) -> bool {
	depth := 0
	for i := p.pos; i < len(p.toks); i += 1 {
		#partial switch p.toks[i].kind {
		case .LParen: depth += 1
		case .RParen:
			depth -= 1
			if depth == 0 do return i + 1 < len(p.toks) && p.toks[i + 1].kind == .LBrace
		case .Newline, .EOF: return false
		}
	}
	return false
}

// ---------------------------------------------------------------- Python blocks

// How far the line holding `t` is indented (a tab counts four).
@(private)
line_indent :: proc(p: ^Parser, t: Token) -> int {
	if t.kind == .EOF do return -1
	ls := int(t.span.lo - p.base)
	for ls > 0 && p.src[ls - 1] != '\n' do ls -= 1
	n := 0
	for i := ls; i < len(p.src) && (p.src[i] == ' ' || p.src[i] == '\t'); i += 1 do n += p.src[i] == '\t' ? 4 : 1
	return n
}

// The indentation text of the line holding `t`.
@(private)
indent_text :: proc(p: ^Parser, t: Token) -> string {
	ls := int(t.span.lo - p.base)
	for ls > 0 && p.src[ls - 1] != '\n' do ls -= 1
	e := ls
	for e < len(p.src) && (p.src[e] == ' ' || p.src[e] == '\t') do e += 1
	return p.src[ls:e]
}

// A Python block, after its `:`: the lines indented deeper than `outer`. Returns the block and
// the edit that closes it with `end` at `indent` (at the start of the first line after it).
@(private)
python_block :: proc(p: ^Parser, outer: int, indent: string) -> (^Expr, diag.Edit) {
	append(&p.indent_stops, outer)
	b := parse_block_ex(p, {}, false)
	pop(&p.indent_stops)
	// give back the newlines before the dedented line: the enclosing block sees this
	// statement end at a line break, and the `end` goes right after the block's last line
	for p.pos > 0 && p.toks[p.pos - 1].kind == .Newline do p.pos -= 1
	at_pos: u32
	text: string
	if at(p, .Newline) {
		at_pos = peek(p).span.hi
		text = fmt.tprintf("%send\n", indent)
	} else {
		at_pos = u32(len(p.src)) + p.base
		text = len(p.src) > 0 && p.src[len(p.src) - 1] == '\n' ? fmt.tprintf("%send\n", indent) : fmt.tprintf("\n%send\n", indent)
	}
	return b, diag.Edit{Span{at_pos, at_pos}, text}
}

// `if c:` … `elif d:` … `else:` … (Python): the chain `if c then … else if d then … else … end`,
// parsed as it, with that machine rewrite. `kw` is the `if` (or `elif`) token.
@(private)
python_if :: proc(p: ^Parser, kw: Token, cond: ^Expr, fix: ^diag.Fix) -> ^Expr {
	outer := line_indent(p, kw)
	ind := indent_text(p, kw)
	colon := advance(p)
	append(&fix.edits, diag.Edit{colon.span, " then"})
	then_b, close := python_block(p, outer, ind)
	else_b: ^Expr
	end_span := prev_span(p)
	// the chain goes on with `elif`/`else` at the `if`'s own indentation
	j := p.pos
	for j < len(p.toks) && p.toks[j].kind == .Newline do j += 1
	if j < len(p.toks) && line_indent(p, p.toks[j]) == outer && (p.toks[j].kind == .Else || p.toks[j].kind == .Ident && (text(p, p.toks[j]) == "elif" || text(p, p.toks[j]) == "elseif")) {
		skip_nl(p)
	}
	if at_elif(p) && line_indent(p, peek(p)) == outer {
		t := advance(p)
		append(&fix.edits, diag.Edit{t.span, "else if"})
		c2 := parse_expr(p)
		if at(p, .Colon) && peek(p, 1).kind == .Newline {
			else_b = python_if(p, t, c2, fix) // the chain's last block brings the `end`
			return new_expr(diag.span_join(kw.span, else_b.span), If_E{cond = cond, then_b = then_b, else_b = else_b})
		}
	} else if at(p, .Else) && line_indent(p, peek(p)) == outer && peek(p, 1).kind == .Colon {
		el := advance(p)
		c := advance(p)
		append(&fix.edits, diag.Edit{Span{el.span.lo, c.span.hi}, "else"})
		else_b, close = python_block(p, outer, ind)
		end_span = prev_span(p)
	}
	append(&fix.edits, close)
	return new_expr(diag.span_join(kw.span, end_span), If_E{cond = cond, then_b = then_b, else_b = else_b})
}

// Whether `while (` opens a C-style header (`while (c) {`), not Zlang's `while(=> c)`.
@(private)
foreign_while_ahead :: proc(p: ^Parser) -> bool {
	if peek(p, 2).kind == .FatArrow do return false
	depth := 0
	for i := p.pos + 1; i < len(p.toks); i += 1 {
		#partial switch p.toks[i].kind {
		case .LParen: depth += 1
		case .RParen:
			depth -= 1
			if depth == 0 do return i + 1 < len(p.toks) && p.toks[i + 1].kind == .LBrace
		case .Newline, .EOF: return false
		}
	}
	return false
}

// `while c:` (Python) and `while (c) {` … `}` (C, Java, JavaScript): Zlang's loop is the
// function `while(=> c) do … end`, parsed as that, with that machine rewrite.
@(private)
foreign_while :: proc(p: ^Parser) -> (^Expr, bool) {
	kw := peek(p)
	// the header ends at a line-ending `:` or `{`
	opener := -1
	depth := 0
	for i := p.pos + 1; i < len(p.toks); i += 1 {
		k := p.toks[i].kind
		if k == .Newline || k == .EOF do break
		#partial switch k {
		case .LParen, .LBracket: depth += 1
		case .RParen, .RBracket: depth -= 1
		case .Colon, .LBrace: if depth == 0 && i + 1 < len(p.toks) && p.toks[i + 1].kind == .Newline do opener = i
		}
	}
	if opener < 0 do return nil, false
	advance(p)
	saved := p.toks[opener].kind
	p.toks[opener].kind = .Newline
	cond := parse_expr(p)
	p.toks[opener].kind = saved
	p.pos = opener
	open := advance(p)
	src :: proc(p: ^Parser, x: ^Expr) -> string {return p.src[x.span.lo - p.base:x.span.hi - p.base]}
	ctext := src(p, cond)
	if len(ctext) >= 2 && ctext[0] == '(' && ctext[len(ctext) - 1] == ')' do ctext = ctext[1:len(ctext) - 1]
	header := fmt.tprintf("while(=> %s) do", ctext)
	d := diag.error(p.sink, "Z0111", kw.span, "`while` is a function in Zlang: `%s ... end`", header)
	_ = d
	di := len(p.sink.diags) - 1
	fix := diag.Fix{title = fmt.tprintf("write `%s`", header), applicability = .Machine}
	append(&fix.edits, diag.Edit{Span{kw.span.lo, open.span.hi}, header})
	body: ^Expr
	if saved == .Colon && python_body_ahead(p, kw) {
		b, close := python_block(p, line_indent(p, kw), indent_text(p, kw))
		body = b
		append(&fix.edits, close)
	} else if saved == .Colon {
		// `while c:` … `end`: the colon goes, the `end` stays
		body = parse_block(p, {.End})
		expect(p, .End, "to close the `while` body")
	} else {
		body = parse_block(p, {.RBrace})
		c := expect(p, .RBrace, "to close the `while` body")
		if c.kind == .RBrace do append(&fix.edits, diag.Edit{c.span, "end"})
	}
	append(&p.sink.diags[di].fixes, fix)
	cl := new_expr(cond.span, Lambda_E{body = cond})
	bl := new_expr(body.span, Lambda_E{body = body, is_block = true})
	c := Call_E{callee = new_expr(kw.span, Ident_E{name = "while"})}
	append(&c.args, cl, bl)
	return new_expr(diag.span_join(kw.span, prev_span(p)), c), true
}

// Whether the `while` here has a header ending in a line-ending `:` or `{`.
@(private)
foreign_while_header :: proc(p: ^Parser) -> bool {
	depth := 0
	for i := p.pos + 1; i < len(p.toks); i += 1 {
		k := p.toks[i].kind
		if k == .Newline || k == .EOF do return false
		#partial switch k {
		case .LParen, .LBracket: depth += 1
		case .RParen, .RBracket: depth -= 1
		case .FatArrow: if depth == 1 do return false // Zlang's `while(=> c)`
		case .Colon, .LBrace: if depth == 0 && i + 1 < len(p.toks) && p.toks[i + 1].kind == .Newline do return true
		}
	}
	return false
}

// The expressions in tail position of a function body: its last statement, through the
// branches of `if`, the arms of `match` and nested blocks.
@(private)
mark_tails :: proc(e: ^Expr, out: ^map[^Expr]bool) {
	if e == nil do return
	#partial switch v in e.v {
	case Block_E:
		if len(v.stmts) == 0 do return
		if x, isx := v.stmts[len(v.stmts) - 1].(^Expr); isx do mark_tails(x, out)
	case If_E:
		if v.else_b == nil do return // without `else`, the `if` itself is not the value
		mark_tails(v.then_b, out)
		mark_tails(v.else_b, out)
	case Match_E:
		for a in v.arms do mark_tails(a.body, out)
	case:
		out[e] = true
	}
}

// Whether the block after the line-ending `:` at `p.pos` is Python's, closed by its
// indentation: false when the first line back at the header's indentation is an `end`
// (a draft that wrote Python's colon and Zlang's `end`).
@(private)
python_body_ahead :: proc(p: ^Parser, header: Token) -> bool {
	outer := line_indent(p, header)
	i := p.pos
	for i < len(p.toks) && p.toks[i].kind != .Newline && p.toks[i].kind != .EOF do i += 1
	line_start := true
	for ; i < len(p.toks); i += 1 {
		t := p.toks[i]
		if t.kind == .EOF do return true
		if t.kind == .Newline {line_start = true; continue}
		// an `end` at the header's own indentation closes it; one further out closes
		// something else
		if line_start && line_indent(p, t) <= outer do return !(t.kind == .End && line_indent(p, t) == outer)
		line_start = false
	}
	return true
}

// `assert cond` and `assert a == b, "message"` (Python): `assert(cond)`, `assertEq(a, b)`.
@(private)
python_assert :: proc(p: ^Parser) -> ^Expr {
	kw := advance(p)
	cond := parse_expr(p)
	has_msg := false
	if accept(p, .Comma) {
		parse_expr(p) // the message: Zlang's assertions say what they found
		has_msg = true
	}
	src :: proc(p: ^Parser, x: ^Expr) -> string {return p.src[x.span.lo - p.base:x.span.hi - p.base]}
	repl: string
	c := Call_E{}
	if b, isb := cond.v.(Binary_E); isb && b.op == .Eq {
		repl = fmt.tprintf("assertEq(%s, %s)", src(p, b.lhs), src(p, b.rhs))
		c.callee = new_expr(kw.span, Ident_E{name = "assertEq"})
		append(&c.args, b.lhs, b.rhs)
	} else if b, isb := cond.v.(Binary_E); isb && b.op == .Neq {
		repl = fmt.tprintf("assertNe(%s, %s)", src(p, b.lhs), src(p, b.rhs))
		c.callee = new_expr(kw.span, Ident_E{name = "assertNe"})
		append(&c.args, b.lhs, b.rhs)
	} else {
		repl = fmt.tprintf("assert(%s)", src(p, cond))
		c.callee = new_expr(kw.span, Ident_E{name = "assert"})
		append(&c.args, cond)
	}
	d := diag.error(p.sink, "Z0110", kw.span, "Zlang's assertions are functions: `%s`", repl)
	if has_msg do diag.with_help(d, "the message goes: a failed assertion shows the values it compared")
	diag.with_fix(d, fmt.tprintf("write `%s`", repl), Span{kw.span.lo, prev_span(p).hi}, repl, has_msg ? .Review : .Machine)
	return new_expr(diag.span_join(kw.span, prev_span(p)), c)
}

// `def test_divide():` and its indented body (pytest): `test("divide") do … end`.
@(private)
python_test :: proc(p: ^Parser) -> ^Test_Decl {
	kw := advance(p)
	name_tok := advance(p)
	advance(p) // `(`
	advance(p) // `)`
	if !python_body_ahead(p, kw) do return nil
	colon := advance(p)
	name := strings.trim_left(strings.trim_prefix(text(p, name_tok), "test"), "_")
	name, _ = strings.replace_all(name, "_", " ", context.temp_allocator)
	if name == "" do name = text(p, name_tok)
	header := fmt.tprintf("test(\"%s\") do", name)
	d := diag.error(p.sink, "Z0110", kw.span, "a test is written `%s ... end`", header)
	_ = d
	di := len(p.sink.diags) - 1
	fix := diag.Fix{title = fmt.tprintf("write `%s`", header), applicability = .Machine}
	append(&fix.edits, diag.Edit{Span{kw.span.lo, colon.span.hi}, header})
	body, close := python_block(p, line_indent(p, kw), indent_text(p, kw))
	append(&fix.edits, close)
	append(&p.sink.diags[di].fixes, fix)
	td := new(Test_Decl)
	td^ = Test_Decl{name = strings.clone(name), span = diag.span_join(kw.span, prev_span(p)), body = body}
	return td
}

// Whether `it("…", () => {` / `function() {` follows: a Jest-style test block.
@(private)
jest_block_ahead :: proc(p: ^Parser) -> bool {
	i := p.pos + 4
	if i < len(p.toks) && p.toks[i].kind == .LParen && i + 1 < len(p.toks) && p.toks[i + 1].kind == .RParen {
		i += 2
		if i < len(p.toks) && p.toks[i].kind == .FatArrow do i += 1
	} else if i < len(p.toks) && p.toks[i].kind == .Ident && text(p, p.toks[i]) == "function" {
		i += 3 // `function` `(` `)`
	} else {
		return false
	}
	return i + 1 < len(p.toks) && p.toks[i].kind == .LBrace && p.toks[i + 1].kind == .Newline
}

// `it("adds", () => { … })` → `test("adds") do … end`; `describe("add", () => { it(…) … })`
// names the tests inside `add adds`, each its own `test`. Parsed as those tests.
@(private)
jest_test :: proc(p: ^Parser, prefix: string) -> ^Test_Decl {
	kw := advance(p) // `it` / `test` / `describe`
	advance(p) // `(`
	name_tok := advance(p)
	advance(p) // `,`
	for !at(p, .LBrace) && !at(p, .EOF) do advance(p) // `() =>` or `function()`
	open := advance(p)
	name := decode_plain_string(p, name_tok)
	full := prefix == "" ? name : fmt.aprintf("%s %s", prefix, name)
	d := diag.error(p.sink, "Z0110", kw.span, "a test is written `test(\"%s\") do ... end`", full)
	_ = d
	di := len(p.sink.diags) - 1
	fix := diag.Fix{applicability = .Machine}
	if text(p, kw) == "describe" {
		// the group: its tests are the items; the wrapper lines go
		fix.title = "make each test inside a `test` of its own"
		append(&fix.edits, diag.Edit{Span{kw.span.lo, open.span.hi}, ""})
		first: ^Test_Decl
		for {
			skip_nl(p)
			if at(p, .RBrace) || at(p, .EOF) do break
			if at(p, .Ident) && (text(p, peek(p)) == "it" || text(p, peek(p)) == "test" || text(p, peek(p)) == "describe") && peek(p, 1).kind == .LParen && peek(p, 2).kind == .String && jest_block_ahead(p) {
				td := jest_test(p, full)
				if first == nil do first = td
				else do append(&p.extra_items, td)
			} else {
				skip_line(p)
			}
		}
		close := expect(p, .RBrace, "to close the `describe` block")
		rp := peek(p)
		if close.kind == .RBrace && rp.kind == .RParen {
			advance(p)
			append(&fix.edits, diag.Edit{Span{close.span.lo, rp.span.hi}, ""})
			append(&p.sink.diags[di].fixes, fix)
		}
		if first == nil {
			first = new(Test_Decl)
			first^ = Test_Decl{name = full, span = kw.span, body = new_expr(kw.span, Block_E{})}
		}
		return first
	}
	header := fmt.tprintf("test(\"%s\") do", full)
	fix.title = fmt.tprintf("write `%s`", header)
	append(&fix.edits, diag.Edit{Span{kw.span.lo, open.span.hi}, header})
	body := parse_block(p, {.RBrace})
	close := expect(p, .RBrace, "to close the test")
	rp := peek(p)
	if close.kind == .RBrace && rp.kind == .RParen {
		advance(p)
		append(&fix.edits, diag.Edit{Span{close.span.lo, rp.span.hi}, "end"})
		append(&p.sink.diags[di].fixes, fix)
	}
	td := new(Test_Decl)
	td^ = Test_Decl{name = full, span = diag.span_join(kw.span, prev_span(p)), body = body}
	return td
}

// Whether the statement is a pattern binding: `(` or `{` at its start whose matching close is
// followed by `=` (not `==`).
@(private)
pattern_binding_ahead :: proc(p: ^Parser) -> bool {
	t := peek(p)
	start := p.pos
	if t.kind == .Upper {
		// `Some(v) = e`, `Point(x, y) = e`: a constructor pattern (Z0313 when it can fail)
		k := p.pos + 1
		for k + 1 < len(p.toks) && p.toks[k].kind == .Dot && p.toks[k + 1].kind == .Upper do k += 2 // `Shape.Circle`
		if k >= len(p.toks) || p.toks[k].kind != .LParen do return false
		start = k
	} else if t.kind != .LParen && t.kind != .LBrace {
		return false
	}
	depth := 0
	for k := start; k < len(p.toks); k += 1 {
		#partial switch p.toks[k].kind {
		case .LParen, .LBrace, .LBracket: depth += 1
		case .RParen, .RBrace, .RBracket:
			depth -= 1
			if depth == 0 do return k + 1 < len(p.toks) && p.toks[k + 1].kind == .Assign
		case .Newline, .EOF:
			if depth <= 0 do return false
		}
	}
	return false
}

@(private)
lazy_lookup :: proc(table: []i32, lo: int) -> (int, bool) {
	a, b := 0, len(table) / 2
	for a < b {
		m := (a + b) / 2
		if int(table[2 * m]) < lo do a = m + 1
		else do b = m
	}
	if a < len(table) / 2 && int(table[2 * a]) == lo do return int(table[2 * a + 1]), true
	return 0, false
}

// Parses a deferred prelude body (register 163), as parse_fn would have.
ensure_body :: proc(f: ^Fn_Decl) {
	if f == nil || f.lazy == nil do return
	ls := f.lazy
	f.lazy = nil
	p := Parser{src = ls.src, sink = ls.sink, toks = ls.toks, pos = int(f.lazy_lo)}
	p.fn_ret = f.ret_ann != nil ? p.src[f.ret_ann.span.lo:f.ret_ann.span.hi] : ""
	p.fn_body = true
	f.body = parse_block(&p, {.End})
	early_returns(&p, f, 0)
	assert(p.pos == int(f.lazy_hi), "a deferred prelude body ended somewhere other than its recorded `end`")
}

// Parses every deferred body of a module.
ensure_bodies :: proc(m: ^Module) {
	for item in m.items do if fd, ok := item.(^Fn_Decl); ok do ensure_body(fd)
}
