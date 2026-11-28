// Package format: `zl fmt`, the canonical layout (spec §13.1: one obvious form, zero options).
//
// It re-derives indentation from block structure using the token stream, so comments and
// string contents are preserved exactly. Rules: four spaces per block level; `end`, `else`
// and match arms align with their opener; arm bodies are indented under the arm; lines that
// continue an expression (a leading binary operator or `.`) and lines inside open brackets
// get one extra level; at most one blank line in a row; no trailing whitespace; one final
// newline. Within a line, the spacing between tokens is canonical too (`respace`): one space
// around binary operators and `=`, after `,` and `:`, inside record braces; none inside
// parentheses and brackets, around `.` and `..`, before a call's `(`, or between a type and
// its `<…>`. Formatting is idempotent.
package format

import "../diag"
import "../syntax"
import "core:strings"

Kind :: enum u8 {
	Block,   // fn / do / if / type / effect / handler
	Match,   // until `with`; then arms follow
	Arm,     // the body of one match arm
	Handle,  // handle … with clauses
	Bracket, // ( [ {
	Type_Body, // a `type` declaration (whose `fn` lines are ability signatures)
}

Entry :: struct {
	kind:    Kind,
	indent:  int, // indentation level of the line that opened it
	in_arms: bool, // Match: `with` seen
	clauses: bool, // a `handler` declaration's body: its `fn`s are clauses
}

INDENT :: "    "

format_source :: proc(src: string) -> (string, bool) {
	sink: diag.Sink
	diag.add_source(&sink, "<fmt>", src)
	toks := syntax.lex(src, &sink)
	if sink.error_count > 0 do return src, false

	// group tokens by line
	line_starts := make([dynamic]int, context.temp_allocator)
	append(&line_starts, 0)
	for i in 0 ..< len(src) do if src[i] == '\n' do append(&line_starts, i + 1)
	line_of :: proc(starts: []int, off: int) -> int {
		lo, hi := 0, len(starts) - 1
		for lo < hi {
			mid := (lo + hi + 1) / 2
			if starts[mid] <= off do lo = mid
			else do hi = mid - 1
		}
		return lo
	}
	nlines := len(line_starts)
	first_tok := make([]int, nlines, context.temp_allocator) // index of first token on line, -1 if none
	for i in 0 ..< nlines do first_tok[i] = -1
	// lines inside a raw string after its first are text, kept exactly as written
	verbatim := make([]bool, nlines, context.temp_allocator)
	for t, i in toks {
		if t.kind == .Newline || t.kind == .EOF do continue
		ln := line_of(line_starts[:], int(t.span.lo))
		if first_tok[ln] < 0 do first_tok[ln] = i
		if t.kind == .String {
			last := line_of(line_starts[:], max(int(t.span.hi) - 1, int(t.span.lo)))
			for x in ln + 1 ..= last do verbatim[x] = true
		}
	}

	stack := make([dynamic]Entry, context.temp_allocator)
	// a line goes one level deeper than the line that opened the innermost open construct
	// (two openers on one line, like `print(handle … with`, still indent once)
	level :: proc(stack: []Entry) -> int {
		if len(stack) == 0 do return 0
		return stack[len(stack) - 1].indent + 1
	}
	tok_text :: proc(src: string, t: syntax.Token) -> string {return src[t.span.lo:t.span.hi]}

	out := strings.builder_make()
	blank_run := 0
	wrote_any := false
	prev_comment := false
	prev_indent0_code := false
	ti := 0 // token cursor
	hang_next := false
	for ln in 0 ..< nlines {
		start := line_starts[ln]
		end_ := ln + 1 < nlines ? line_starts[ln + 1] - 1 : len(src)
		if end_ < start do end_ = start
		if verbatim[ln] {
			strings.write_string(&out, src[start:end_])
			strings.write_byte(&out, '\n')
			blank_run = 0
			continue
		}
		raw := strings.trim_right(src[start:end_], " \t\r")
		content := strings.trim_left(raw, " \t")
		if content == "" {
			blank_run += 1
			continue
		}
		// indentation for this line
		indent := level(stack[:])
		ft := first_tok[ln]
		// the line after one ending in `=>` or `=` continues that expression: one level deeper,
		// and so is whatever block it opens (its `end` lines up with it)
		if hang_next && ft >= 0 && toks[ft].kind != .End do indent += 1
		hang_next = false
		if ft >= 0 {
			t := toks[ft]
			#partial switch t.kind {
			case .End:
				// closes the innermost block (and any arm open inside a match); `end: Int` is a
				// field named `end`, not a close
				if ft + 1 < len(toks) && toks[ft + 1].kind == .Colon do break
				for len(stack) > 0 && (stack[len(stack) - 1].kind == .Arm || stack[len(stack) - 1].kind == .Bracket) do pop(&stack)
				if len(stack) > 0 do indent = stack[len(stack) - 1].indent
			case .Else:
				if len(stack) > 0 do indent = stack[len(stack) - 1].indent
			case .With:
				// `with` after a multi-line `handle` body lines up with `handle`
				if len(stack) > 0 && stack[len(stack) - 1].kind == .Handle do indent = stack[len(stack) - 1].indent
			case .RParen, .RBracket, .RBrace:
				if len(stack) > 0 && stack[len(stack) - 1].kind == .Bracket do indent = stack[len(stack) - 1].indent
			case:
				if is_arm_line(toks[:], ft) && in_match_arms(stack[:]) {
					for len(stack) > 0 && stack[len(stack) - 1].kind != .Match do pop(&stack)
					indent = level(stack[:])
				} else if continues_line(t.kind) {
					indent += 1
				}
			}
		}
		is_comment := strings.has_prefix(content, "--")
		// an attribute (`#tail`) belongs to the declaration below it, like a doc comment
		is_attr := strings.has_prefix(content, "#") && !strings.has_prefix(content, "#!")
		// top-level declarations are separated by exactly one blank line (doc comments attach)
		if indent == 0 && ft >= 0 && wrote_any && !prev_comment && starts_decl(src, toks[ft]) && prev_indent0_code do blank_run = max(blank_run, 1)
		if blank_run > 0 && wrote_any do strings.write_byte(&out, '\n')
		blank_run = 0
		prev_comment = (is_comment || is_attr) && indent == 0
		prev_indent0_code = true
		for _ in 0 ..< indent do strings.write_string(&out, INDENT)
		if ft >= 0 && !is_comment {
			if spaced, ok := respace(src, toks[:], ft, start, end_); ok do content = spaced
		}
		strings.write_string(&out, content)
		strings.write_byte(&out, '\n')
		wrote_any = true

		// advance the block structure over this line's tokens
		if ft < 0 do continue
		ti = ft
		depth_before := len(stack)
		prev: syntax.Tok = .Newline
		// on an arm line, an `if` before its `then` is a guard, not a block
		arm_line := in_match_arms(stack[:]) && is_arm_line(toks[:], ft)
		seen_then := false
		for ti < len(toks) && toks[ti].kind != .Newline && toks[ti].kind != .EOF {
			t := toks[ti]
			if arm_line && !seen_then && t.kind == .If {
				prev = t.kind
				ti += 1
				continue
			}
			if t.kind == .Then do seen_then = true
			// a keyword used as a field name (`{ type: 1 }`, `x.end`) is a name, not structure
			// (only a word: `)` before `:` in `handler H(x: Int): Log` is punctuation)
			is_word := t.span.hi > t.span.lo && ((src[t.span.lo] >= 'a' && src[t.span.lo] <= 'z') || (src[t.span.lo] >= 'A' && src[t.span.lo] <= 'Z'))
			if prev == .Dot || (ti + 1 < len(toks) && toks[ti + 1].kind == .Colon && t.kind != .Ident && t.kind != .Upper && is_word) {
				prev = t.kind
				ti += 1
				continue
			}
			#partial switch t.kind {
			case .Fn:
				// inside a `type`, `fn area(self) -> Float` is an ability's signature: no body;
				// a handler clause on one line (`fn Fail.raise(e) "failed"`) needs no `end`
				top := len(stack) > 0 ? stack[len(stack) - 1] : Entry{}
				in_clauses := len(stack) > 0 && (top.kind == .Handle || top.clauses)
				if !(len(stack) > 0 && top.kind == .Type_Body) && !(in_clauses && one_line_clause(src, toks[:], ti)) do append(&stack, Entry{kind = .Block, indent = indent})
			case .Handler:
				append(&stack, Entry{kind = .Block, indent = indent, clauses = true})
			case .Do, .Effect:
				append(&stack, Entry{kind = .Block, indent = indent})
			case .Type:
				// `type X = …` is a one-line alias; otherwise a block
				j := ti + 1
				alias := false
				for j < len(toks) && toks[j].kind != .Newline && toks[j].kind != .EOF {
					if toks[j].kind == .Assign {alias = true; break}
					j += 1
				}
				if !alias do append(&stack, Entry{kind = .Type_Body, indent = indent})
			case .If:
				if prev != .Else do append(&stack, Entry{kind = .Block, indent = indent})
			case .Match:
				append(&stack, Entry{kind = .Match, indent = indent})
			case .Handle:
				// `use handle H` opens nothing: the rest of the block is its body (spec §2.4)
				if prev != .Use do append(&stack, Entry{kind = .Handle, indent = indent})
			case .With:
				if len(stack) > 0 && stack[len(stack) - 1].kind == .Match do stack[len(stack) - 1].in_arms = true
			case .Then:
				// the `then` of an arm header opens the arm's body
				if in_match_arms(stack[:]) && is_arm_line(toks[:], ft) && top_is_match(stack[:]) {
					append(&stack, Entry{kind = .Arm, indent = indent})
				}
			case .End:
				if ti + 1 < len(toks) && toks[ti + 1].kind == .Colon do break // a field named `end`
				for len(stack) > 0 && (stack[len(stack) - 1].kind == .Arm || stack[len(stack) - 1].kind == .Bracket) do pop(&stack)
				if len(stack) > 0 do pop(&stack)
			case .LParen, .LBracket, .LBrace:
				append(&stack, Entry{kind = .Bracket, indent = indent})
			case .RParen, .RBracket, .RBrace:
				if len(stack) > 0 && stack[len(stack) - 1].kind == .Bracket do pop(&stack)
			}
			prev = t.kind
			ti += 1
		}
		// (inside a bracket the line opened, the bracket already gives that level)
		hang_next = (prev == .FatArrow || prev == .Assign) && len(stack) <= depth_before
		_ = tok_text
	}
	return strings.to_string(out), true
}

@(private)
starts_decl :: proc(src: string, t: syntax.Token) -> bool {
	#partial switch t.kind {
	case .Fn, .Type, .Effect, .Handler, .Hash: return true
	case .Ident:
		w := src[t.span.lo:t.span.hi]
		return w == "test" || w == "export"
	}
	return false
}

@(private)
top_is_match :: proc(stack: []Entry) -> bool {
	return len(stack) > 0 && stack[len(stack) - 1].kind == .Match
}

@(private)
in_match_arms :: proc(stack: []Entry) -> bool {
	for i := len(stack) - 1; i >= 0; i -= 1 {
		#partial switch stack[i].kind {
		case .Arm: continue
		case .Match: return stack[i].in_arms
		case: return false
		}
	}
	return false
}

// `Pattern then …`: a `then` at bracket depth 0 before any `if`, `=`, `do`, `fn`, `=>`.
@(private)
is_arm_line :: proc(toks: []syntax.Token, from: int) -> bool {
	depth := 0
	guard := false
	for i := from; i < len(toks); i += 1 {
		#partial switch toks[i].kind {
		case .LParen, .LBracket, .LBrace: depth += 1
		case .RParen, .RBracket, .RBrace: depth -= 1
		case .Newline, .EOF: return false
		case .If:
			// a guard: `Pattern if cond then`
			if depth == 0 {
				if i == from || guard do return false
				guard = true
			}
		case .Assign, .Match, .Handle, .Do, .Fn, .FatArrow, .Else, .End: if depth == 0 do return false
		case .Then: if depth == 0 do return true
		}
	}
	return false
}

@(private)
continues_line :: proc(k: syntax.Tok) -> bool {
	#partial switch k {
	case .Dot, .Plus, .Star, .Slash, .Percent, .PlusPlus, .And, .Or, .Eq, .Neq, .Lt, .Le, .Gt, .Ge, .DotDot, .DotDotEq, .Arrow:
		return true
	}
	return false
}

// The line whose tokens start at `ft` (source range [start, end)) with canonical spacing, and
// its trailing comment as written. Not ok when a token runs past the line (a multi-line raw
// string), which is left as it is.
@(private)
respace :: proc(src: string, toks: []syntax.Token, ft: int, start, end_: int) -> (string, bool) {
	text :: proc(src: string, t: syntax.Token) -> string {return src[t.span.lo:t.span.hi]}
	last := ft
	for last + 1 < len(toks) && toks[last + 1].kind != .Newline && toks[last + 1].kind != .EOF do last += 1
	if int(toks[last].span.hi) > end_ do return "", false
	// a `;` the lexer read as a line break (only with errors) keeps the line as written
	if last + 1 < len(toks) && toks[last + 1].kind == .Newline && int(toks[last + 1].span.lo) < end_ && src[toks[last + 1].span.lo] == ';' do return "", false
	operand_end :: proc(k: syntax.Tok) -> bool {
		#partial switch k {
		case .Ident, .Upper, .Int, .Float, .String, .True, .False, .RParen, .RBracket, .RBrace, .Question, .End:
			return true
		}
		return false
	}
	// where a one-line `fn`'s body starts (after its parameters, `-> T` and `! {…}`): there an
	// expression begins, so `-` is a sign and `[` a list
	body_start := make([]bool, last - ft + 1, context.temp_allocator)
	match_close :: proc(toks: []syntax.Token, i, last: int, open, close: syntax.Tok) -> int {
		depth := 0
		for j := i; j <= last; j += 1 {
			if toks[j].kind == open do depth += 1
			if toks[j].kind == close {
				depth -= 1
				if depth == 0 do return j
			}
		}
		return last + 1
	}
	skip_type :: proc(toks: []syntax.Token, k, last: int) -> int {
		k := k
		if k > last do return k
		#partial switch toks[k].kind {
		case .LParen:
			k = match_close(toks, k, last, .LParen, .RParen) + 1
			if k <= last && toks[k].kind == .Arrow do k = skip_type(toks, k + 1, last)
			return k
		case .LBrace:
			return match_close(toks, k, last, .LBrace, .RBrace) + 1
		case .Upper, .Ident:
			k += 1
			for k + 1 <= last && toks[k].kind == .Dot && toks[k + 1].kind == .Upper do k += 2
			if k <= last && toks[k].kind == .Lt && toks[k].span.lo == toks[k - 1].span.hi do k = match_close(toks, k, last, .Lt, .Gt) + 1
			if k <= last && toks[k].kind == .LBracket do k = match_close(toks, k, last, .LBracket, .RBracket) + 1 // `E[A | B]`
			return k
		}
		return k + 1
	}
	for i := ft; i <= last; i += 1 {
		if toks[i].kind != .Fn do continue
		j := i + 1
		for j <= last && toks[j].kind != .LParen && toks[j].kind != .Newline do j += 1
		if j > last do continue
		k := match_close(toks, j, last, .LParen, .RParen) + 1
		if k <= last && toks[k].kind == .Arrow do k = skip_type(toks, k + 1, last)
		if k + 1 <= last && toks[k].kind == .Bang && toks[k + 1].kind == .LBrace do k = match_close(toks, k + 1, last, .LBrace, .RBrace) + 1
		if k <= last && toks[k].kind != .With do body_start[k - ft] = true
	}
	b := strings.builder_make(context.temp_allocator)
	braces := make([dynamic]bool, context.temp_allocator) // per open `{`: an effect row (`! {E}`)?
	type_depth := 0   // inside `List<…>` type arguments
	pipe_open := false // inside a block's `|…|` parameters
	unary := false     // the previous token was a prefix operator
	for i := ft; i <= last; i += 1 {
		t := toks[i]
		k := t.kind
		if i > ft {
			p := toks[i - 1]
			pk := p.kind
			adjacent := p.span.hi == t.span.lo
			space := true
			// what goes before this token
			#partial switch k {
			case .RParen, .RBracket, .Comma, .Dot, .DotDot, .DotDotEq, .Colon:
				space = false
			case .LParen:
				space = !(operand_end(pk) || pk == .Fn || pk == .Gt && type_depth == 0 && adjacent)
				if body_start[i - ft] do space = true
			case .LBracket:
				space = !operand_end(pk)
			case .Gt:
				if type_depth > 0 do space = false
				// `>>`, `>>>`: one operator written as adjacent `>`s
				if pk == .Gt && adjacent && type_depth == 0 do space = false
			case .Lt:
				if pk == .Upper && adjacent do space = false
			case .Pipe:
				if pipe_open do space = false
			case .Ident, .Upper, .Int, .Float, .String, .True, .False, .Question:
			}
			// what comes after the previous token
			#partial switch pk {
			case .LParen, .LBracket, .Dot, .DotDot, .DotDotEq, .Ellipsis, .Hash:
				space = false
			case .Lt:
				if type_depth > 0 && k != .Lt do space = false
			case .Pipe:
				if pipe_open do space = false
			case .Bang:
				space = true
			}
			if body_start[i - ft] {
				space = true // a body after a one-line header: `fn f(x) [x] end`
			}
			if unary do space = false
			// an effect row is written tight, `! {Async, Fail<E>}`
			if pk == .LBrace && len(braces) > 0 && braces[len(braces) - 1] do space = false
			if k == .RBrace && len(braces) > 0 && braces[len(braces) - 1] do space = false
			if k == .RBrace && pk == .LBrace do space = false // `{}`
			if pk == .LBracket && k == .Colon do space = false // `[:]`
			if pk == .Colon && k == .RBracket && i >= ft + 2 && toks[i - 2].kind == .LBracket do space = false
			if (k == .LBrace || k == .RBrace) && (pk == .LParen || pk == .LBracket) do space = false
			if k == .RBrace && (pk == .RParen || pk == .RBracket) do space = true
			if k == .LBrace && pk == .Dot do space = false
			if pk == .Dot && k == .LBrace do space = false
			if k == .Ge && type_depth > 0 do space = false
			if space do strings.write_byte(&b, ' ')
		}
		if k == .Ge && type_depth > 0 {
			// `Map<K, V>= v`: the type's `>` and the binding's `=`
			strings.write_string(&b, "> =")
			type_depth -= 1
			unary = false
			continue
		}
		strings.write_string(&b, text(src, t))
		// state for the next token
		unary = false
		#partial switch k {
		case .LBrace:
			append(&braces, i > ft && toks[i - 1].kind == .Bang)
		case .RBrace:
			if len(braces) > 0 do pop(&braces)
		case .Minus, .Tilde:
			// a prefix operator when nothing it could subtract from comes before it
			if i == ft || !operand_end(toks[i - 1].kind) || body_start[i - ft] do unary = true
		case .Not:
		case .Lt:
			if i > ft && toks[i - 1].kind == .Upper && toks[i - 1].span.hi == t.span.lo do type_depth += 1
		case .Gt:
			if type_depth > 0 do type_depth -= 1
		case .Pipe:
			if i > ft && toks[i - 1].kind == .Do do pipe_open = true
			else if pipe_open do pipe_open = false
		}
	}
	// the trailing comment, after the gap the source had (at least one space)
	tail := src[toks[last].span.hi:end_]
	tail = strings.trim_right(tail, " \t\r")
	if strings.trim_left(tail, " \t") != "" {
		gap := len(tail) - len(strings.trim_left(tail, " \t"))
		strings.write_string(&b, strings.repeat(" ", max(gap, 1), context.temp_allocator))
		strings.write_string(&b, strings.trim_left(tail, " \t"))
	}
	return strings.to_string(b), true
}

// Whether the clause whose `fn` is at `i` has its whole body on the same line, without `end`:
// the parser's rule (parse_clause), so the next line starts another clause, or an `end` left of
// this `fn` (the `handle`'s).
@(private)
one_line_clause :: proc(src: string, toks: []syntax.Token, i: int) -> bool {
	j := i + 1
	for j < len(toks) && toks[j].kind != .LParen && toks[j].kind != .Newline && toks[j].kind != .EOF do j += 1
	if j >= len(toks) || toks[j].kind != .LParen do return false
	depth := 0
	for j < len(toks) && toks[j].kind != .Newline && toks[j].kind != .EOF {
		if toks[j].kind == .LParen do depth += 1
		if toks[j].kind == .RParen {
			depth -= 1
			if depth == 0 do break
		}
		j += 1
	}
	j += 1
	if j < len(toks) && toks[j].kind == .With do j += 2 // `with resume`
	body := false
	for j < len(toks) && toks[j].kind != .Newline && toks[j].kind != .EOF {
		if toks[j].kind == .End do return false
		body = true
		j += 1
	}
	if !body do return false
	for j < len(toks) && toks[j].kind == .Newline do j += 1
	if j >= len(toks) do return true
	col :: proc(src: string, off: u32) -> int {
		c := 0
		for int(off) - c - 1 >= 0 && src[int(off) - c - 1] != '\n' do c += 1
		return c
	}
	if toks[j].kind == .Fn do return j + 2 < len(toks) && toks[j + 1].kind == .Upper && toks[j + 2].kind == .Dot
	if toks[j].kind == .End do return col(src, toks[j].span.lo) < col(src, toks[i].span.lo)
	return false
}
