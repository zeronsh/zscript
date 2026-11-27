// Package format: `zl fmt`, the canonical layout (spec §13.1: one obvious form, zero options).
//
// It re-derives indentation from block structure using the token stream, so comments and
// string contents are preserved exactly. Rules: four spaces per block level; `end`, `else`
// and match arms align with their opener; arm bodies are indented under the arm; lines that
// continue an expression (a leading binary operator or `.`) and lines inside open brackets
// get one extra level; at most one blank line in a row; no trailing whitespace; one final
// newline. Formatting is idempotent.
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
		strings.write_string(&out, content)
		strings.write_byte(&out, '\n')
		wrote_any = true

		// advance the block structure over this line's tokens
		if ft < 0 do continue
		ti = ft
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
			if prev == .Dot || (ti + 1 < len(toks) && toks[ti + 1].kind == .Colon && t.kind != .Ident && t.kind != .Upper) {
				prev = t.kind
				ti += 1
				continue
			}
			#partial switch t.kind {
			case .Fn:
				// inside a `type`, `fn area(self) -> Float` is an ability's signature: no body
				if !(len(stack) > 0 && stack[len(stack) - 1].kind == .Type_Body) do append(&stack, Entry{kind = .Block, indent = indent})
			case .Do, .Effect, .Handler:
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
