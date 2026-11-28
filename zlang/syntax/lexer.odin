package syntax

import "../diag"
import "core:fmt"
import "core:strings"

Span :: diag.Span

Tok :: enum u8 {
	EOF,
	Newline,
	Ident,   // lowercase-initial: values
	Upper,   // capital-initial: types, effects, constructors, handlers
	Int,
	Float,
	String,
	// 13 keywords
	Fn, Do, End, If, Then, Else, Match, With, Type, Effect, Handler, Handle, Use,
	// literal / operator words
	True, False, And, Or, Not,
	// punctuation
	LParen, RParen, LBracket, RBracket, LBrace, RBrace,
	Comma, Colon, Dot, DotDot, DotDotEq, Ellipsis,
	Arrow, FatArrow, Assign,
	Eq, Neq, Lt, Le, Gt, Ge,
	Plus, Minus, Star, Slash, Percent, PlusPlus,
	PlusWrap, MinusWrap, StarWrap,
	Pipe, Bang, Question, Hash,
	Amp, Caret, Tilde, Shl, Shr, Ushr, // bitwise (§2.1); `>>` and `>>>` are adjacent `>` tokens, joined by the parser
	// foreign tokens: lexed so the parser can explain them precisely
	PlusAssign, MinusAssign, StarAssign, SlashAssign,
}

Token :: struct {
	kind: Tok,
	span: Span,
}

keyword :: proc(w: string) -> (Tok, bool) {
	switch w {
	case "fn":      return .Fn, true
	case "do":      return .Do, true
	case "end":     return .End, true
	case "if":      return .If, true
	case "then":    return .Then, true
	case "else":    return .Else, true
	case "match":   return .Match, true
	case "with":    return .With, true
	case "type":    return .Type, true
	case "effect":  return .Effect, true
	case "handler": return .Handler, true
	case "handle":  return .Handle, true
	case "use":     return .Use, true
	case "true":    return .True, true
	case "false":   return .False, true
	case "and":     return .And, true
	case "or":      return .Or, true
	case "not":     return .Not, true
	}
	return .EOF, false
}

tok_text :: proc(k: Tok) -> string {
	#partial switch k {
	case .EOF:       return "end of file"
	case .Newline:   return "newline"
	case .Ident:     return "identifier"
	case .Upper:     return "capitalized name"
	case .Int:       return "integer"
	case .Float:     return "float"
	case .String:    return "string"
	case .Fn:        return "`fn`"
	case .Do:        return "`do`"
	case .End:       return "`end`"
	case .If:        return "`if`"
	case .Then:      return "`then`"
	case .Else:      return "`else`"
	case .Match:     return "`match`"
	case .With:      return "`with`"
	case .Type:      return "`type`"
	case .Effect:    return "`effect`"
	case .Handler:   return "`handler`"
	case .Handle:    return "`handle`"
	case .LParen:    return "`(`"
	case .RParen:    return "`)`"
	case .LBracket:  return "`[`"
	case .RBracket:  return "`]`"
	case .LBrace:    return "`{`"
	case .RBrace:    return "`}`"
	case .Comma:     return "`,`"
	case .Colon:     return "`:`"
	case .Dot:       return "`.`"
	case .Arrow:     return "`->`"
	case .FatArrow:  return "`=>`"
	case .Assign:    return "`=`"
	case .Pipe:      return "`|`"
	case .Bang:      return "`!`"
	case .Plus:      return "`+`"
	case .Minus:     return "`-`"
	case .Star:      return "`*`"
	case .Slash:     return "`/`"
	case .Percent:   return "`%`"
	case .PlusPlus:  return "`++`"
	case .Eq:        return "`==`"
	case .Neq:       return "`!=`"
	case .Lt:        return "`<`"
	case .Le:        return "`<=`"
	case .Gt:        return "`>`"
	case .Ge:        return "`>=`"
	case .DotDot:    return "`..`"
	case .DotDotEq:  return "`..=`"
	case .Ellipsis:  return "`...`"
	case .And:       return "`and`"
	case .Or:        return "`or`"
	case .Not:       return "`not`"
	case .Question:  return "`?`"
	case .Hash:      return "`#`"
	case .True:      return "`true`"
	case .False:     return "`false`"
	}
	return fmt.tprintf("`%v`", k)
}

Lexer :: struct {
	src:  string,
	pos:  int,
	toks: [dynamic]Token,
	sink: ^diag.Sink,
	base: u32, // offset added to spans (used when lexing interpolation fragments)
}

is_ident_start :: proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_'
}
is_ident_char :: proc(c: u8) -> bool {
	return is_ident_start(c) || (c >= '0' && c <= '9')
}
is_digit :: proc(c: u8) -> bool {return c >= '0' && c <= '9'}

lex :: proc(src: string, sink: ^diag.Sink, base: u32 = 0) -> [dynamic]Token {
	l := Lexer{src = src, sink = sink, base = base}
	// `#!/usr/bin/env zl` on the first line makes a script executable (spec §2.1)
	if base == 0 && strings.has_prefix(src, "#!") {
		for l.pos < len(src) && src[l.pos] != '\n' do l.pos += 1
	}
	for {
		if !lex_one(&l) do break
	}
	push(&l, .EOF, len(src), len(src))
	return l.toks
}

@(private)
push :: proc(l: ^Lexer, k: Tok, lo, hi: int) {
	if k == .Newline {
		n := len(l.toks)
		if n == 0 || l.toks[n - 1].kind == .Newline do return
	}
	append(&l.toks, Token{k, Span{u32(lo) + l.base, u32(hi) + l.base}})
}

@(private)
sp :: proc(l: ^Lexer, lo, hi: int) -> Span {
	return Span{u32(lo) + l.base, u32(hi) + l.base}
}

@(private)
peek_at :: proc(l: ^Lexer, off: int) -> u8 {
	i := l.pos + off
	if i < len(l.src) do return l.src[i]
	return 0
}

// Returns false at end of input.
@(private)
lex_one :: proc(l: ^Lexer) -> bool {
	src := l.src
	if l.pos >= len(src) do return false
	c := src[l.pos]
	start := l.pos

	switch {
	case c == ' ' || c == '\t' || c == '\r':
		l.pos += 1
	case c == '\n':
		push(l, .Newline, start, start + 1)
		l.pos += 1
	case c == '-' && peek_at(l, 1) == '-':
		for l.pos < len(src) && src[l.pos] != '\n' do l.pos += 1
	case c == '/' && peek_at(l, 1) == '/':
		e := l.pos
		for e < len(src) && src[e] != '\n' do e += 1
		d := diag.error(l.sink, "Z0104", sp(l, start, start + 2), "Zlang comments start with `--`, not `//`")
		diag.with_fix(d, "use `--`", sp(l, start, start + 2), "--")
		l.pos = e
	case c == '#' && (peek_at(l, 1) == ' ' || peek_at(l, 1) == '\t' || peek_at(l, 1) == '#' || peek_at(l, 1) == '\n' || peek_at(l, 1) == 0):
		// `# comment` (Python, shell, Ruby): an attribute is `#name`, with no space
		e := l.pos
		for e < len(src) && src[e] != '\n' do e += 1
		d := diag.error(l.sink, "Z0104", sp(l, start, start + 1), "Zlang comments start with `--`, not `#`")
		diag.with_fix(d, "use `--`", sp(l, start, start + 1), "--")
		l.pos = e
	case c == '/' && peek_at(l, 1) == '*':
		e := l.pos + 2
		for e + 1 < len(src) && !(src[e] == '*' && src[e + 1] == '/') do e += 1
		e = min(e + 2, len(src))
		d := diag.error(l.sink, "Z0104", sp(l, start, e), "Zlang has no block comments; use `--` on each line")
		diag.with_help(d, "prefix each line with `--`")
		l.pos = e
	case c == ';':
		d := diag.error(l.sink, "Z0105", sp(l, start, start + 1), "Zlang does not use semicolons; a newline ends an expression")
		// at the end of a line it just goes; in the middle (`a; b`, a C or Go `for` header)
		// deleting it would join two statements, so that one is a new line, for review
		rest := start + 1
		for rest < len(src) && (src[rest] == ' ' || src[rest] == '\t' || src[rest] == '\r') do rest += 1
		if rest >= len(src) || src[rest] == '\n' || (src[rest] == '-' && rest + 1 < len(src) && src[rest + 1] == '-') || (src[rest] == '/' && rest + 1 < len(src) && src[rest + 1] == '/') {
			diag.with_fix(d, "remove the semicolon", sp(l, start, start + 1), "")
		} else {
			ls := start
			for ls > 0 && src[ls - 1] != '\n' do ls -= 1
			ie := ls
			for ie < len(src) && (src[ie] == ' ' || src[ie] == '\t') do ie += 1
			diag.with_fix(d, "start a new line", sp(l, start, rest), fmt.tprintf("\n%s", src[ls:ie]), .Review)
		}
		push(l, .Newline, start, start + 1)
		l.pos += 1
	case is_ident_start(c):
		for l.pos < len(src) && is_ident_char(src[l.pos]) do l.pos += 1
		word := src[start:l.pos]
		if k, ok := keyword(word); ok {
			push(l, k, start, l.pos)
		} else if c >= 'A' && c <= 'Z' {
			push(l, .Upper, start, l.pos)
		} else {
			push(l, .Ident, start, l.pos)
		}
	case is_digit(c):
		lex_number(l)
	case c == '"':
		lex_string(l)
	case:
		lex_punct(l)
	}
	return true
}

@(private)
lex_number :: proc(l: ^Lexer) {
	src := l.src
	start := l.pos
	is_float := false
	if src[l.pos] == '0' && (peek_at(l, 1) == 'x' || peek_at(l, 1) == 'b' || peek_at(l, 1) == 'o') {
		l.pos += 2
		for l.pos < len(src) && (is_ident_char(src[l.pos])) do l.pos += 1
		push(l, .Int, start, l.pos)
		return
	}
	for l.pos < len(src) && (is_digit(src[l.pos]) || src[l.pos] == '_') do l.pos += 1
	if l.pos < len(src) && src[l.pos] == '.' && is_digit(peek_at(l, 1)) {
		is_float = true
		l.pos += 1
		for l.pos < len(src) && (is_digit(src[l.pos]) || src[l.pos] == '_') do l.pos += 1
	}
	if l.pos < len(src) && (src[l.pos] == 'e' || src[l.pos] == 'E') {
		n := peek_at(l, 1)
		if is_digit(n) || ((n == '-' || n == '+') && is_digit(peek_at(l, 2))) {
			is_float = true
			l.pos += 2
			for l.pos < len(src) && is_digit(src[l.pos]) do l.pos += 1
		}
	}
	push(l, is_float ? .Float : .Int, start, l.pos)
}

@(private)
lex_string :: proc(l: ^Lexer) {
	src := l.src
	start := l.pos
	l.pos += 1
	depth := 0 // interpolation brace depth
	for l.pos < len(src) {
		c := src[l.pos]
		if depth == 0 {
			if c == '"' {
				l.pos += 1
				push(l, .String, start, l.pos)
				return
			}
			if c == '\\' {l.pos += 2; continue}
			if c == '\n' do break
			if c == '{' && !brace_opens_hole(src, l.pos) {
				l.pos += 1 // a literal brace, as in `"{\"id\": 1}"` (see brace_opens_hole)
				continue
			}
			if c == '{' {
				if peek_at(l, 1) == '{' {l.pos += 2; continue}
				depth = 1
			}
			l.pos += 1
		} else {
			// inside an interpolation: skip nested strings, track braces
			if c == '"' {
				l.pos += 1
				for l.pos < len(src) && src[l.pos] != '"' && src[l.pos] != '\n' {
					if src[l.pos] == '\\' do l.pos += 1
					l.pos += 1
				}
				if l.pos >= len(src) || src[l.pos] != '"' do break // the nested string never closes
				l.pos += 1
				continue
			}
			if c == '{' do depth += 1
			if c == '}' do depth -= 1
			if c == '\n' do break
			l.pos += 1
		}
	}
	l.pos = min(l.pos, len(src)) // a trailing `\` may have stepped past the end
	d := diag.error(l.sink, "Z0102", sp(l, start, l.pos), "unterminated string literal")
	diag.with_help(d, "close the string with `\"` on the same line")
	push(l, .String, start, l.pos)
}

// A template literal (JavaScript): `` `total: ${n}` `` is the string `"total: {n}"`. Read as
// one string token (the parser decodes its `${…}` holes), with the fix to Zlang's spelling:
// `"` escaped, a literal `{` as `\{`, a line break as `\n`.
@(private)
template_literal :: proc(l: ^Lexer, s: int) {
	src := l.src
	b := strings.builder_make(context.temp_allocator)
	strings.write_byte(&b, '"')
	i := s + 1
	nested := false
	closed := false
	for i < len(src) {
		c := src[i]
		if c == '`' {
			closed = true
			break
		}
		if c == '\\' && i + 1 < len(src) {
			if src[i + 1] == '`' do strings.write_byte(&b, '`')
			else do strings.write_string(&b, src[i:i + 2])
			i += 2
			continue
		}
		if c == '$' && i + 1 < len(src) && src[i + 1] == '{' {
			// a hole: copied as it is up to its matching `}`
			j := i + 2
			depth := 1
			for j < len(src) && depth > 0 {
				switch src[j] {
				case '{': depth += 1
				case '}': depth -= 1
				case '`': nested = true
				case '"':
					j += 1
					for j < len(src) && src[j] != '"' && src[j] != '\n' {
						if src[j] == '\\' do j += 1
						j += 1
					}
				}
				if depth > 0 do j += 1
			}
			strings.write_byte(&b, '{')
			strings.write_string(&b, src[i + 2:min(j, len(src))])
			strings.write_byte(&b, '}')
			i = j + 1
			continue
		}
		switch c {
		case '"':  strings.write_string(&b, "\\\"")
		case '{':  strings.write_string(&b, "\\{")
		case '\n': strings.write_string(&b, "\\n")
		case '\r':
		case:      strings.write_byte(&b, c)
		}
		i += 1
	}
	if !closed {
		d := diag.error(l.sink, "Z0102", sp(l, s, s + 1), "this template literal is never closed with a backquote")
		diag.with_help(d, "Zlang strings use double quotes: \"total: {n}\"")
		l.pos = len(src)
		push(l, .String, s, l.pos)
		return
	}
	strings.write_byte(&b, '"')
	d := diag.error(l.sink, "Z0102", sp(l, s, i + 1), "strings use double quotes in Zlang, and interpolate with `{x}`, not `${x}`")
	diag.with_fix(d, "write a double-quoted string", sp(l, s, i + 1), strings.clone(strings.to_string(b)), nested ? .Review : .Machine)
	l.pos = i + 1
	push(l, .String, s, l.pos)
}

@(private)
foreign_op :: proc(l: ^Lexer, start, n: int, msg, replacement: string, k: Tok) {
	d := diag.error(l.sink, "Z0103", sp(l, start, start + n), "%s", msg)
	diag.with_fix(d, fmt.tprintf("use `%s`", replacement), sp(l, start, start + n), replacement)
	push(l, k, start, start + n)
	l.pos += n
}

@(private)
lex_punct :: proc(l: ^Lexer) {
	c := l.src[l.pos]
	c1 := peek_at(l, 1)
	c2 := peek_at(l, 2)
	s := l.pos
	one :: proc(l: ^Lexer, k: Tok, n: int) {
		push(l, k, l.pos, l.pos + n)
		l.pos += n
	}
	switch c {
	case '(': one(l, .LParen, 1)
	case ')': one(l, .RParen, 1)
	case '[': one(l, .LBracket, 1)
	case ']': one(l, .RBracket, 1)
	case '{': one(l, .LBrace, 1)
	case '}': one(l, .RBrace, 1)
	case ',': one(l, .Comma, 1)
	case ':':
		if c1 == ':' && (c2 == '_' || (c2 >= 'a' && c2 <= 'z') || (c2 >= 'A' && c2 <= 'Z')) {
			// `Level::High`, `HashMap::new()` (Rust, C++): a path is written with `.`
			foreign_op(l, s, 2, "Zlang's paths use `.`, not `::`", ".", .Dot)
		} else {
			one(l, .Colon, 1)
		}
	case '?': one(l, .Question, 1)
	case '#': one(l, .Hash, 1)
	case '.':
		if c1 == '.' && c2 == '.' do one(l, .Ellipsis, 3)
		else if c1 == '.' && c2 == '=' do one(l, .DotDotEq, 3)
		else if c1 == '.' do one(l, .DotDot, 2)
		else do one(l, .Dot, 1)
	case '-':
		if c1 == '>' do one(l, .Arrow, 2)
		else if c1 == '%' do one(l, .MinusWrap, 2)
		else if c1 == '=' do one(l, .MinusAssign, 2)
		else if c1 == '-' do one(l, .Minus, 1) // unreachable: `--` is a comment
		else do one(l, .Minus, 1)
	case '+':
		if c1 == '+' do one(l, .PlusPlus, 2)
		else if c1 == '%' do one(l, .PlusWrap, 2)
		else if c1 == '=' do one(l, .PlusAssign, 2)
		else do one(l, .Plus, 1)
	case '*':
		if c1 == '%' do one(l, .StarWrap, 2)
		else if c1 == '=' do one(l, .StarAssign, 2)
		else do one(l, .Star, 1)
	case '/':
		if c1 == '=' do one(l, .SlashAssign, 2)
		else do one(l, .Slash, 1)
	case '%': one(l, .Percent, 1)
	case '=':
		if c1 == '=' && c2 == '=' do foreign_op(l, s, 3, "Zlang equality is `==` (it is always structural; there is no `===`)", "==", .Eq)
		else if c1 == '=' do one(l, .Eq, 2)
		else if c1 == '>' do one(l, .FatArrow, 2)
		else do one(l, .Assign, 1)
	case '!':
		if c1 == '=' && c2 == '=' do foreign_op(l, s, 3, "Zlang inequality is `!=` (there is no `!==`)", "!=", .Neq)
		else if c1 == '=' do one(l, .Neq, 2)
		else do one(l, .Bang, 1)
	case '<':
		if c1 == '=' do one(l, .Le, 2)
		else if c1 == '<' do one(l, .Shl, 2)
		else do one(l, .Lt, 1)
	case '>':
		if c1 == '=' do one(l, .Ge, 2)
		else do one(l, .Gt, 1)
	case '&':
		if c1 == '&' do foreign_op(l, s, 2, "Zlang uses `and`, not `&&`", "and", .And)
		else do one(l, .Amp, 1)
	case '^': one(l, .Caret, 1)
	case '~': one(l, .Tilde, 1)
	case '|':
		if c1 == '|' do foreign_op(l, s, 2, "Zlang uses `or`, not `||`", "or", .Or)
		else do one(l, .Pipe, 1)
	case '`':
		template_literal(l, s)
	case '\'':
		if c1 == '\'' && l.pos + 2 < len(l.src) && l.src[l.pos + 2] == '\'' {
			// a raw string: `'''` to `'''`, any lines, no escapes, no interpolation
			e := strings.index(l.src[l.pos + 3:], "\'\'\'")
			if e < 0 {
				diag.error(l.sink, "Z0102", sp(l, s, s + 3), "this raw string is never closed (with \'\'\')")
				l.pos = len(l.src)
				push(l, .String, s, l.pos)
				return
			}
			l.pos = l.pos + 3 + e + 3
			push(l, .String, s, l.pos)
			return
		}
		d := diag.error(l.sink, "Z0102", sp(l, s, s + 1), "strings use double quotes in Zlang")
		diag.with_help(d, "write \"text\" instead of 'text'")
		e := l.pos + 1
		for e < len(l.src) && l.src[e] != '\'' && l.src[e] != '\n' do e += 1
		if e < len(l.src) && l.src[e] == '\'' {
			// the same text in double quotes, its own `"` escaped; a `{` would start a hole there,
			// so that one is for review
			content := l.src[l.pos + 1:e]
			quoted, _ := strings.replace_all(content, "\"", "\\\"", context.temp_allocator)
			diag.with_fix(d, "use double quotes", sp(l, s, e + 1), fmt.tprintf("\"%s\"", quoted), strings.contains_rune(content, '{') ? .Review : .Machine)
		}
		l.pos = min(e + 1, len(l.src))
		push(l, .String, s, l.pos)
	case:
		diag.error(l.sink, "Z0101", sp(l, s, s + 1), "unexpected character `%c`", rune(c))
		l.pos += 1
	}
}

// Whether the `{` at `s[i]` in a string literal starts an interpolation hole. A `{` followed
// (after spaces) by `\`, `}` or the end of the line is a literal brace: no expression starts
// that way, and it is how JSON is written in a string, where its quotes are escaped:
// `"{\"id\": 1}"` needs no brace escapes (spec §2.8). A bare `"` does start a hole, a string
// literal inside it (`{"abc".len()}`, `{"x":>5}`). A counted repetition, `{3}`, `{2,}` or
// `{2,5}`, is literal too: interpolating a bare number literal says nothing, and this is how
// regular expressions are written (`"\\d{3}-\\d{4}"`).
brace_opens_hole :: proc(s: string, i: int) -> bool {
	j := i + 1
	for j < len(s) && (s[j] == ' ' || s[j] == '\t') do j += 1
	if j >= len(s) do return false
	switch s[j] {
	case '\\', '}', '\n', '\r': return false
	}
	// `{digits}`, `{digits,}`, `{digits,digits}`
	k := i + 1
	d0 := k
	for k < len(s) && s[k] >= '0' && s[k] <= '9' do k += 1
	if k > d0 && k < len(s) {
		if s[k] == '}' do return false
		if s[k] == ',' {
			k += 1
			for k < len(s) && s[k] >= '0' && s[k] <= '9' do k += 1
			if k < len(s) && s[k] == '}' do return false
		}
	}
	return true
}
