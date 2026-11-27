package native

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:unicode"
import "core:unicode/utf8"

// Regular expressions for the prelude's `Regex` (spec §20.3): RE2 syntax and semantics. A
// pattern compiles to a program for a Pike VM (Thompson's construction with captures, after
// Russ Cox's "Regular Expression Matching: the Virtual Machine Approach"), which runs in time
// linear in the input: no backreferences, no lookaround, nothing that backtracks. Matching
// is leftmost-first, like Perl and RE2, over Unicode scalar values. Positions given to the
// prelude count scalars, as `String` indexes do.
//
// Syntax: literals, `.`, `[...]`/`[^...]` with ranges, `\d \w \s \D \W \S \b \B`, escapes
// `\n \t \r \f \v \\ \.` and the like, `^ $ \A \z`, groups `( )`, `(?: )`, named
// `(?P<name> )` / `(?<name> )`, alternation `|`, `* + ? {n} {n,} {n,m}` and their lazy forms
// (`*?` …), and flags `(?i)` (case), `(?m)` (multi-line anchors), `(?s)` (dot matches `\n`),
// alone or scoped: `(?i:...)`.

@(private)
Op :: enum u8 {
	Char,
	Any,       // any scalar but \n
	Any_NL,    // any scalar
	Class,
	Split,     // try x first, then y
	Jmp,
	Save,
	Assert,
	Match,
}

@(private)
Assertion :: enum u8 {
	Line_Start,
	Line_End,
	Text_Start,
	Text_End,
	Word,
	Not_Word,
}

@(private)
Inst :: struct {
	op:     Op,
	r:      rune,
	fold:   bool,    // Char/Class: case-insensitive
	x, y:   int,
	n:      int,     // Save slot; Class index; Assertion
}

@(private)
Class :: struct {
	ranges:   [dynamic][2]rune,
	cats:     [dynamic]Unicode_Cat, // `\p{L}` inside the class
	neg_cats: [dynamic]Unicode_Cat, // `\P{L}` inside the class: everything not in L
	negated:  bool,
}

// The Unicode general categories RE2 accepts as `\p{…}` (major classes and the letter and
// number subclasses that matter most), tested with Odin's Unicode tables.
Unicode_Cat :: enum u8 {
	L, Lu, Ll, Lt, M, N, Nd, P, S, Z, C,
}

@(private)
unicode_cat :: proc(name: string) -> (Unicode_Cat, bool) {
	switch name {
	case "L":  return .L, true
	case "Lu": return .Lu, true
	case "Ll": return .Ll, true
	case "Lt": return .Lt, true
	case "M", "Mn": return .M, true
	case "N":  return .N, true
	case "Nd": return .Nd, true
	case "P":  return .P, true
	case "S":  return .S, true
	case "Z", "Zs": return .Z, true
	case "C", "Cc": return .C, true
	}
	return .L, false
}

@(private)
in_cat :: proc(cat: Unicode_Cat, r: rune, fold: bool) -> bool {
	switch cat {
	case .L:  return unicode.is_letter(r)
	case .Lu: return unicode.is_upper(r) || (fold && (unicode.is_lower(r) || unicode.is_title(r)))
	case .Ll: return unicode.is_lower(r) || (fold && (unicode.is_upper(r) || unicode.is_title(r)))
	case .Lt: return unicode.is_title(r) || (fold && (unicode.is_upper(r) || unicode.is_lower(r)))
	case .M:  return unicode.is_combining(r)
	case .N:  return unicode.is_number(r)
	case .Nd: return unicode.is_digit(r)
	case .P:  return unicode.is_punct(r)
	case .S:  return unicode.is_symbol(r)
	case .Z:  return unicode.is_space(r) && !(r >= 0x09 && r <= 0x0d) && r != 0x85 // separators, not controls
	case .C:  return unicode.is_control(r)
	}
	return false
}

// `\pL` or `\p{Lu}` after the `p` or `P`: the category.
@(private)
parse_unicode_cat :: proc(p: ^RP) -> (Unicode_Cat, bool) {
	name := ""
	if p.pos < len(p.src) && p.src[p.pos] == '{' {
		p.pos += 1
		start := p.pos
		for p.pos < len(p.src) && p.src[p.pos] != '}' do p.pos += 1
		if p.pos >= len(p.src) {
			p.err = "missing `}` in a Unicode class"
			return .L, false
		}
		b := strings.builder_make(context.temp_allocator)
		for r in p.src[start:p.pos] do strings.write_rune(&b, r)
		name = strings.to_string(b)
		p.pos += 1
	} else if p.pos < len(p.src) {
		b := strings.builder_make(context.temp_allocator)
		strings.write_rune(&b, p.src[p.pos])
		name = strings.to_string(b)
		p.pos += 1
	}
	cat, ok := unicode_cat(name)
	if !ok do p.err = fmt.aprintf("unknown Unicode class `%s` (general categories L Lu Ll Lt M N Nd P S Z C are supported; scripts such as Greek are not)", name)
	return cat, ok
}

Regex_Prog :: struct {
	insts:   [dynamic]Inst,
	classes: [dynamic]Class,
	ngroups: int,            // capture groups, including group 0 (the whole match)
	names:   [dynamic]string, // names[i]: group i's name, or ""
	prefix:  []rune,          // a literal every match starts with (case-sensitive), or empty
}

// ---------------------------------------------------------------- parsing

@(private)
Node_Kind :: enum u8 {
	Empty,
	Lit,
	Any,
	Class,
	Cat,
	Alt,
	Star,
	Plus,
	Quest,
	Group,     // capturing: n
	Assert,
	Repeat,    // {min,max}; max -1: unbounded
}

@(private)
Node :: struct {
	kind:     Node_Kind,
	r:        rune,
	fold:     bool,
	dotall:   bool,
	class:    int,
	n:        int,
	min, max: int,
	lazy:     bool,
	subs:     [dynamic]^Node,
}

@(private)
Flags :: struct {
	i, m, s: bool,
}

@(private)
RP :: struct {
	src:   []rune,
	pos:   int,
	err:   string,
	prog:  ^Regex_Prog,
	flags: Flags,
}

// Compiles `pattern`, or returns an error message and the scalar offset where it was found.
regex_compile :: proc(pattern: string, allocator := context.allocator) -> (prog: ^Regex_Prog, err: string, at: int) {
	context.allocator = allocator
	prog = new(Regex_Prog)
	append(&prog.names, "")
	prog.ngroups = 1
	p := RP{src = utf8.string_to_runes(pattern), prog = prog}
	root := parse_alt(&p)
	if p.err == "" && p.pos < len(p.src) {
		if p.src[p.pos] == ')' do p.err = "unmatched `)`"
		else do p.err = "unexpected character"
	}
	if p.err != "" do return nil, p.err, p.pos
	// unanchored search is done by the VM; the program is group 0 around the pattern
	emit(prog, Inst{op = .Save, n = 0})
	compile_node(prog, root)
	emit(prog, Inst{op = .Save, n = 1})
	emit(prog, Inst{op = .Match})
	if len(prog.insts) > 100_000 do return nil, "the pattern is too large once repetitions are expanded", 0
	// the literal every match begins with: the `Char`s straight after the opening `Save`
	// (a split, a class, an assertion or a case-folded letter ends it)
	pre := make([dynamic]rune)
	for pc := 1; pc < len(prog.insts); pc += 1 {
		inst := prog.insts[pc]
		if inst.op == .Save do continue
		if inst.op != .Char || inst.fold do break
		append(&pre, inst.r)
	}
	prog.prefix = pre[:]
	return prog, "", 0
}

@(private)
peekr :: proc(p: ^RP) -> (rune, bool) {
	if p.pos < len(p.src) do return p.src[p.pos], true
	return 0, false
}

@(private)
mk :: proc(kind: Node_Kind) -> ^Node {
	n := new(Node)
	n.kind = kind
	return n
}

@(private)
parse_alt :: proc(p: ^RP) -> ^Node {
	first := parse_cat(p)
	r, ok := peekr(p)
	if !ok || r != '|' {
		return first
	}
	alt := mk(.Alt)
	append(&alt.subs, first)
	for {
		r2, ok2 := peekr(p)
		if !ok2 || r2 != '|' do break
		p.pos += 1
		// flags set by `(?m)` last to the end of the enclosing group, across `|` (RE2, Go)
		append(&alt.subs, parse_cat(p))
	}
	return alt
}

@(private)
parse_cat :: proc(p: ^RP) -> ^Node {
	cat := mk(.Cat)
	for p.err == "" {
		r, ok := peekr(p)
		if !ok || r == '|' || r == ')' do break
		atom := parse_atom(p)
		if atom == nil do continue
		atom = parse_quant(p, atom)
		append(&cat.subs, atom)
	}
	return cat
}

@(private)
parse_quant :: proc(p: ^RP, atom: ^Node) -> ^Node {
	a := atom
	for p.err == "" {
		r, ok := peekr(p)
		if !ok do break
		n: ^Node
		switch r {
		case '*': n = mk(.Star)
		case '+': n = mk(.Plus)
		case '?': n = mk(.Quest)
		case '{':
			save := p.pos
			min, max, okr := parse_range(p)
			if !okr {
				p.pos = save // a literal `{`, as RE2 allows
				return a
			}
			n = mk(.Repeat)
			n.min, n.max = min, max
			p.pos -= 1 // parse_range consumed through `}`; the shared advance below re-adds it
		case:
			return a
		}
		if a.kind == .Assert || a.kind == .Empty {
			p.err = "nothing to repeat"
			return a
		}
		p.pos += 1
		if r2, ok2 := peekr(p); ok2 && r2 == '?' {
			n.lazy = true
			p.pos += 1
		}
		append(&n.subs, a)
		a = n
	}
	return a
}

@(private)
parse_range :: proc(p: ^RP) -> (min, max: int, ok: bool) {
	p.pos += 1 // `{`
	num :: proc(p: ^RP) -> (int, bool) {
		v, got := 0, false
		for p.pos < len(p.src) && p.src[p.pos] >= '0' && p.src[p.pos] <= '9' {
			v = v * 10 + int(p.src[p.pos] - '0')
			if v > 1000 do v = 1001
			p.pos += 1
			got = true
		}
		return v, got
	}
	min, ok = num(p)
	if !ok do return
	max = min
	if p.pos < len(p.src) && p.src[p.pos] == ',' {
		p.pos += 1
		m, got := num(p)
		max = got ? m : -1
	}
	if p.pos >= len(p.src) || p.src[p.pos] != '}' do return 0, 0, false
	p.pos += 1
	if min > 1000 || max > 1000 {
		p.err = "repetition count above 1000"
		return 0, 0, false
	}
	if max >= 0 && max < min {
		p.err = "invalid repetition: the maximum is below the minimum"
		return 0, 0, false
	}
	return min, max, true
}

@(private)
parse_atom :: proc(p: ^RP) -> ^Node {
	r := p.src[p.pos]
	p.pos += 1
	switch r {
	case '.':
		n := mk(.Any)
		n.dotall = p.flags.s
		return n
	case '^':
		n := mk(.Assert)
		n.n = int(p.flags.m ? Assertion.Line_Start : Assertion.Text_Start)
		return n
	case '$':
		n := mk(.Assert)
		n.n = int(p.flags.m ? Assertion.Line_End : Assertion.Text_End)
		return n
	case '[':
		return parse_class(p)
	case '(':
		return parse_group(p)
	case '\\':
		return parse_escape(p, false)
	case '*', '+', '?':
		p.err = "nothing to repeat"
		return nil
	}
	n := mk(.Lit)
	n.r = r
	n.fold = p.flags.i
	return n
}

@(private)
parse_group :: proc(p: ^RP) -> ^Node {
	if r, ok := peekr(p); ok && r == '?' {
		p.pos += 1
		name := ""
		if r2, ok2 := peekr(p); ok2 && (r2 == 'P' || r2 == '<') {
			if r2 == 'P' do p.pos += 1
			if r3, ok3 := peekr(p); !ok3 || r3 != '<' {
				p.err = "expected `<name>` after `(?P`"
				return nil
			}
			p.pos += 1
			start := p.pos
			for p.pos < len(p.src) && p.src[p.pos] != '>' do p.pos += 1
			if p.pos >= len(p.src) || p.pos == start {
				p.err = "unterminated or empty group name"
				return nil
			}
			name = utf8.runes_to_string(p.src[start:p.pos])
			for c in name {
				if !(unicode.is_letter(c) || unicode.is_digit(c) || c == '_') {
					p.err = "a group name is letters, digits and `_`"
					return nil
				}
			}
			for existing in p.prog.names {
				if existing == name {
					p.err = "duplicate group name"
					return nil
				}
			}
			p.pos += 1
			return capture(p, name)
		}
		// flags: (?ims) or (?ims:...) or (?-i)
		f := p.flags
		on := true
		for p.pos < len(p.src) {
			c := p.src[p.pos]
			switch c {
			case 'i': f.i = on
			case 'm': f.m = on
			case 's': f.s = on
			case '-': on = false
			case ')':
				p.pos += 1
				p.flags = f // applies to the rest of the enclosing group
				return mk(.Empty)
			case ':':
				p.pos += 1
				saved := p.flags
				p.flags = f
				inner := parse_alt(p)
				p.flags = saved
				if r4, ok4 := peekr(p); !ok4 || r4 != ')' {
					p.err = "missing `)`"
					return nil
				}
				p.pos += 1
				return inner
			case:
				p.err = "unknown group flag (flags are i, m and s; lookaround is not supported)"
				return nil
			}
			p.pos += 1
		}
		p.err = "missing `)`"
		return nil
	}
	return capture(p, "")
}

@(private)
capture :: proc(p: ^RP, name: string) -> ^Node {
	idx := p.prog.ngroups
	p.prog.ngroups += 1
	append(&p.prog.names, name)
	saved := p.flags
	inner := parse_alt(p)
	p.flags = saved
	if r, ok := peekr(p); !ok || r != ')' {
		p.err = "missing `)`"
		return nil
	}
	p.pos += 1
	g := mk(.Group)
	g.n = idx
	append(&g.subs, inner)
	return g
}

@(private)
class_node :: proc(p: ^RP, c: Class) -> ^Node {
	append(&p.prog.classes, c)
	n := mk(.Class)
	n.class = len(p.prog.classes) - 1
	n.fold = p.flags.i
	return n
}

@(private)
perl_class :: proc(r: rune) -> (Class, bool) {
	c: Class
	switch r {
	case 'd', 'D':
		append(&c.ranges, [2]rune{'0', '9'})
	case 'w', 'W':
		append(&c.ranges, [2]rune{'0', '9'}, [2]rune{'A', 'Z'}, [2]rune{'_', '_'}, [2]rune{'a', 'z'})
	case 's', 'S':
		append(&c.ranges, [2]rune{'\t', '\n'}, [2]rune{'\f', '\r'}, [2]rune{' ', ' '})
	case:
		return c, false
	}
	c.negated = r == 'D' || r == 'W' || r == 'S'
	return c, true
}

@(private)
escape_rune :: proc(r: rune) -> (rune, bool) {
	switch r {
	case 'n': return '\n', true
	case 't': return '\t', true
	case 'r': return '\r', true
	case 'f': return '\f', true
	case 'v': return '\v', true
	case '0': return 0, true
	}
	if (r >= 0x21 && r <= 0x2f) || (r >= 0x3a && r <= 0x40) || (r >= 0x5b && r <= 0x60) || (r >= 0x7b && r <= 0x7e) do return r, true // punctuation
	return 0, false
}

@(private)
parse_escape :: proc(p: ^RP, in_class: bool) -> ^Node {
	if p.pos >= len(p.src) {
		p.err = "trailing `\\`"
		return nil
	}
	r := p.src[p.pos]
	p.pos += 1
	if c, ok := perl_class(r); ok do return class_node(p, c)
	if r == 'p' || r == 'P' {
		cat, ok := parse_unicode_cat(p)
		if !ok do return nil
		c: Class
		append(&c.cats, cat)
		c.negated = r == 'P'
		return class_node(p, c)
	}
	if !in_class {
		switch r {
		case 'b', 'B', 'A', 'z':
			n := mk(.Assert)
			switch r {
			case 'b': n.n = int(Assertion.Word)
			case 'B': n.n = int(Assertion.Not_Word)
			case 'A': n.n = int(Assertion.Text_Start)
			case 'z': n.n = int(Assertion.Text_End)
			}
			return n
		}
	}
	if r == 'x' {
		// \xHH or \x{HHHH}
		v: rune = 0
		if p.pos < len(p.src) && p.src[p.pos] == '{' {
			p.pos += 1
			start := p.pos
			for p.pos < len(p.src) && p.src[p.pos] != '}' {
				d, ok := hexval(p.src[p.pos])
				if !ok {p.err = "invalid hex escape"; return nil}
				v = v * 16 + d
				p.pos += 1
			}
			if p.pos >= len(p.src) || p.pos == start {p.err = "invalid hex escape"; return nil}
			p.pos += 1
		} else {
			for _ in 0 ..< 2 {
				if p.pos >= len(p.src) {p.err = "invalid hex escape"; return nil}
				d, ok := hexval(p.src[p.pos])
				if !ok {p.err = "invalid hex escape"; return nil}
				v = v * 16 + d
				p.pos += 1
			}
		}
		n := mk(.Lit)
		n.r = v
		n.fold = p.flags.i
		return n
	}
	lit, ok := escape_rune(r)
	if !ok {
		if r >= '1' && r <= '9' do p.err = "backreferences are not supported (matching stays linear in the input)"
		else do p.err = "unknown escape"
		return nil
	}
	n := mk(.Lit)
	n.r = lit
	n.fold = p.flags.i
	return n
}

@(private)
hexval :: proc(r: rune) -> (rune, bool) {
	switch r {
	case '0' ..= '9': return r - '0', true
	case 'a' ..= 'f': return r - 'a' + 10, true
	case 'A' ..= 'F': return r - 'A' + 10, true
	}
	return 0, false
}

@(private)
parse_class :: proc(p: ^RP) -> ^Node {
	c: Class
	if r, ok := peekr(p); ok && r == '^' {
		c.negated = true
		p.pos += 1
	}
	first := true
	for {
		if p.pos >= len(p.src) {
			p.err = "missing `]`"
			return nil
		}
		r := p.src[p.pos]
		if r == ']' && !first {
			p.pos += 1
			break
		}
		first = false
		lo: rune
		p.pos += 1
		if r == '\\' {
			if p.pos >= len(p.src) {p.err = "trailing `\\`"; return nil}
			e := p.src[p.pos]
			if e == 'p' || e == 'P' {
				p.pos += 1
				cat, ok := parse_unicode_cat(p)
				if !ok do return nil
				if e == 'p' do append(&c.cats, cat)
				else do append(&c.neg_cats, cat)
				continue
			}
			if pc, ok := perl_class(e); ok {
				p.pos += 1
				if pc.negated {
					// \D \W \S inside a class: add the complement's ranges
					prev: rune = 0
					for rg in pc.ranges {
						if rg[0] > prev do append(&c.ranges, [2]rune{prev, rg[0] - 1})
						prev = rg[1] + 1
					}
					append(&c.ranges, [2]rune{prev, utf8.MAX_RUNE})
				} else {
					for rg in pc.ranges do append(&c.ranges, rg)
				}
				continue
			}
			p.pos -= 1
			n := parse_escape(p, true)
			if n == nil do return nil
			lo = n.r
		} else {
			lo = r
		}
		hi := lo
		if p.pos + 1 < len(p.src) && p.src[p.pos] == '-' && p.src[p.pos + 1] != ']' {
			p.pos += 1
			h := p.src[p.pos]
			p.pos += 1
			if h == '\\' {
				p.pos -= 1
				n := parse_escape(p, true)
				if n == nil do return nil
				h = n.r
			}
			hi = h
			if hi < lo {
				p.err = "invalid class range"
				return nil
			}
		}
		append(&c.ranges, [2]rune{lo, hi})
	}
	return class_node(p, c)
}

// ---------------------------------------------------------------- compiling

@(private)
emit :: proc(prog: ^Regex_Prog, i: Inst) -> int {
	append(&prog.insts, i)
	return len(prog.insts) - 1
}

@(private)
compile_node :: proc(prog: ^Regex_Prog, n: ^Node) {
	if len(prog.insts) > 100_000 do return
	switch n.kind {
	case .Empty:
	case .Lit:
		emit(prog, Inst{op = .Char, r = n.r, fold = n.fold})
	case .Any:
		emit(prog, Inst{op = n.dotall ? .Any_NL : .Any})
	case .Class:
		emit(prog, Inst{op = .Class, n = n.class, fold = n.fold})
	case .Assert:
		emit(prog, Inst{op = .Assert, n = n.n})
	case .Cat:
		for s in n.subs do compile_node(prog, s)
	case .Alt:
		// split L1, next; L1: a; jmp end; next: split L2, … ; last branch plain
		jumps := make([dynamic]int, context.temp_allocator)
		for s, i in n.subs {
			if i < len(n.subs) - 1 {
				sp := emit(prog, Inst{op = .Split})
				prog.insts[sp].x = len(prog.insts)
				compile_node(prog, s)
				append(&jumps, emit(prog, Inst{op = .Jmp}))
				prog.insts[sp].y = len(prog.insts)
			} else {
				compile_node(prog, s)
			}
		}
		for j in jumps do prog.insts[j].x = len(prog.insts)
	case .Group:
		emit(prog, Inst{op = .Save, n = 2 * n.n})
		compile_node(prog, n.subs[0])
		emit(prog, Inst{op = .Save, n = 2 * n.n + 1})
	case .Star:
		if nullable(n.subs[0]) {
			// x* over an x that can match empty: compile as (x+)? so the priorities of
			// leftmost-first matching come out right (as Go does, golang.org/issue/46123)
			plus := Node{kind = .Plus, lazy = n.lazy}
			append(&plus.subs, n.subs[0])
			quest := Node{kind = .Quest, lazy = n.lazy}
			append(&quest.subs, &plus)
			compile_node(prog, &quest)
			return
		}
		sp := emit(prog, Inst{op = .Split})
		body := len(prog.insts)
		compile_node(prog, n.subs[0])
		emit(prog, Inst{op = .Jmp, x = sp})
		set_split(prog, sp, body, len(prog.insts), n.lazy)
	case .Plus:
		body := len(prog.insts)
		compile_node(prog, n.subs[0])
		sp := emit(prog, Inst{op = .Split})
		set_split(prog, sp, body, len(prog.insts), n.lazy)
	case .Quest:
		sp := emit(prog, Inst{op = .Split})
		body := len(prog.insts)
		compile_node(prog, n.subs[0])
		set_split(prog, sp, body, len(prog.insts), n.lazy)
	case .Repeat:
		for _ in 0 ..< n.min do compile_node(prog, n.subs[0])
		if n.max < 0 {
			star := Node{kind = .Star, lazy = n.lazy}
			append(&star.subs, n.subs[0])
			compile_node(prog, &star)
		} else {
			// up to max-min optional copies, nested: (x(x(x)?)?)?
			ends := make([dynamic]int, context.temp_allocator)
			for _ in n.min ..< n.max {
				sp := emit(prog, Inst{op = .Split})
				body := len(prog.insts)
				append(&ends, sp)
				prog.insts[sp].x = body
				compile_node(prog, n.subs[0])
			}
			for sp in ends do set_split(prog, sp, sp + 1, len(prog.insts), n.lazy)
		}
	}
}

// Whether `n` can match the empty string.
@(private)
nullable :: proc(n: ^Node) -> bool {
	switch n.kind {
	case .Empty, .Assert, .Star, .Quest: return true
	case .Lit, .Any, .Class:             return false
	case .Cat:
		for s in n.subs do if !nullable(s) do return false
		return true
	case .Alt:
		for s in n.subs do if nullable(s) do return true
		return false
	case .Plus, .Group:                  return nullable(n.subs[0])
	case .Repeat:                        return n.min == 0 || nullable(n.subs[0])
	}
	return false
}

@(private)
set_split :: proc(prog: ^Regex_Prog, sp, body, after: int, lazy: bool) {
	if lazy {
		prog.insts[sp].x = after
		prog.insts[sp].y = body
	} else {
		prog.insts[sp].x = body
		prog.insts[sp].y = after
	}
}

// ---------------------------------------------------------------- the Pike VM

@(private)
Thread :: struct {
	pc:   int,
	caps: []int, // shared until written (copy on write)
}

@(private)
in_class :: proc(c: ^Class, r: rune, fold: bool) -> bool {
	test :: proc(c: ^Class, r: rune) -> bool {
		for rg in c.ranges do if r >= rg[0] && r <= rg[1] do return true
		return false
	}
	hit := test(c, r)
	if !hit && fold {
		lr := unicode.to_lower(r)
		ur := unicode.to_upper(r)
		hit = test(c, lr) || test(c, ur)
	}
	if !hit do for cat in c.cats do if in_cat(cat, r, fold) {hit = true; break}
	if !hit do for cat in c.neg_cats do if !in_cat(cat, r, fold) {hit = true; break}
	return hit != c.negated
}

@(private)
is_word :: proc(r: rune) -> bool {
	return (r >= '0' && r <= '9') || (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || r == '_'
}

// Finds the leftmost-first match at or after scalar `start` in `text` (as scalars). Returns
// the capture slots (pairs of scalar offsets, -1 for groups that didn't take part).
regex_exec :: proc(prog: ^Regex_Prog, text: []rune, start: int, allocator := context.allocator) -> (caps: []int, found: bool) {
	n := len(prog.insts)
	nslots := 2 * prog.ngroups
	clist := make([dynamic]Thread, 0, 16, context.temp_allocator)
	nlist := make([dynamic]Thread, 0, 16, context.temp_allocator)
	on := make([]int, n, context.temp_allocator) // generation marks: added at this step
	gen := 0
	best: []int

	add :: proc(prog: ^Regex_Prog, list: ^[dynamic]Thread, on: []int, gen: int, pc: int, caps: []int, text: []rune, i: int, nslots: int) {
		if on[pc] == gen do return
		on[pc] = gen
		inst := prog.insts[pc]
		#partial switch inst.op {
		case .Jmp:
			add(prog, list, on, gen, inst.x, caps, text, i, nslots)
		case .Split:
			add(prog, list, on, gen, inst.x, caps, text, i, nslots)
			add(prog, list, on, gen, inst.y, caps, text, i, nslots)
		case .Save:
			c := make([]int, nslots, context.temp_allocator)
			copy(c, caps)
			if inst.n < nslots do c[inst.n] = i
			add(prog, list, on, gen, pc + 1, c, text, i, nslots)
		case .Assert:
			prev: rune = i > 0 ? text[i - 1] : -1
			next: rune = i < len(text) ? text[i] : -1
			ok := false
			switch Assertion(inst.n) {
			case .Text_Start: ok = i == 0
			case .Text_End:   ok = i == len(text)
			case .Line_Start: ok = i == 0 || prev == '\n'
			case .Line_End:   ok = i == len(text) || next == '\n'
			case .Word:       ok = is_word(prev) != is_word(next)
			case .Not_Word:   ok = is_word(prev) == is_word(next)
			}
			if ok do add(prog, list, on, gen, pc + 1, caps, text, i, nslots)
		case:
			append(list, Thread{pc = pc, caps = caps})
		}
	}

	init := make([]int, nslots, context.temp_allocator)
	for &x in init do x = -1
	gen = 1 // the generation `clist` was built in (marks start at 0)
	for i := start; i <= len(text); i += 1 {
		if best == nil && len(clist) == 0 && len(prog.prefix) > 0 {
			// nothing under way: every match starts with the prefix, so skip to where it does
			k := i
			found_at := -1
			for k + len(prog.prefix) <= len(text) {
				if text[k] == prog.prefix[0] {
					same := true
					for q in 1 ..< len(prog.prefix) do if text[k + q] != prog.prefix[q] {same = false; break}
					if same {found_at = k; break}
				}
				k += 1
			}
			if found_at < 0 do break
			i = found_at
		}
		if best == nil {
			// no match yet: start a new attempt here (lower priority than running threads)
			add(prog, &clist, on, gen, 0, init, text, i, nslots)
		}
		if len(clist) == 0 {
			if best != nil do break
			gen += 1 // a fresh generation: the empty list has nothing to deduplicate against
			continue // nothing alive here; a later position may still start a match
		}
		gen += 1
		clear(&nlist)
		r: rune = i < len(text) ? text[i] : -1
		loop: for t in clist {
			inst := prog.insts[t.pc]
			#partial switch inst.op {
			case .Match:
				best = t.caps
				break loop // lower-priority threads can't win (leftmost-first)
			case .Char:
				if r >= 0 && (r == inst.r || (inst.fold && unicode.to_lower(r) == unicode.to_lower(inst.r))) {
					add(prog, &nlist, on, gen, t.pc + 1, t.caps, text, i + 1, nslots)
				}
			case .Any:
				if r >= 0 && r != '\n' do add(prog, &nlist, on, gen, t.pc + 1, t.caps, text, i + 1, nslots)
			case .Any_NL:
				if r >= 0 do add(prog, &nlist, on, gen, t.pc + 1, t.caps, text, i + 1, nslots)
			case .Class:
				if r >= 0 && in_class(&prog.classes[inst.n], r, inst.fold) do add(prog, &nlist, on, gen, t.pc + 1, t.caps, text, i + 1, nslots)
			}
		}
		clist, nlist = nlist, clist
		if best != nil && len(clist) == 0 do break
	}
	if best == nil do return nil, false
	out := make([]int, nslots, allocator)
	copy(out, best)
	return out, true
}

// ---------------------------------------------------------------- a cache of compiled patterns

@(private)
cache: map[string]^Regex_Prog
@(private)
cache_lock: sync.Mutex

// The compiled program for `pattern` (compiled once per process), or the error.
regex_get :: proc(pattern: string) -> (prog: ^Regex_Prog, err: string, at: int) {
	sync.mutex_lock(&cache_lock)
	defer sync.mutex_unlock(&cache_lock)
	if p, ok := cache[pattern]; ok do return p, "", 0
	a := runtime.heap_allocator()
	if cache == nil do cache = make(map[string]^Regex_Prog, 16, a)
	prog, err, at = regex_compile(pattern, a)
	if err != "" do return nil, err, at
	cache[strings.clone(pattern, a)] = prog
	return prog, "", 0
}

// ---------------------------------------------------------------- drivers

// Successive non-overlapping matches (at most `limit`, or all when negative). An empty match
// right where the previous match ended is skipped, as in RE2 and Go.
regex_all :: proc(prog: ^Regex_Prog, text: []rune, limit: int, allocator := context.allocator) -> [dynamic][]int {
	out := make([dynamic][]int, allocator)
	pos := 0
	prev_end := -1
	for pos <= len(text) && (limit < 0 || len(out) < limit) {
		caps, found := regex_exec(prog, text, pos, allocator)
		if !found do break
		s, e := caps[0], caps[1]
		if s == e && s == prev_end {
			// an empty match abutting the last one: try one scalar further
			if s >= len(text) do break
			caps2, found2 := regex_exec(prog, text, s + 1, allocator)
			if !found2 do break
			caps = caps2
			s, e = caps[0], caps[1]
		}
		append(&out, caps)
		prev_end = e
		pos = e > s ? e : e + 1
	}
	return out
}

// The text of scalar range [lo, hi).
runes_text :: proc(text: []rune, lo, hi: int, allocator := context.allocator) -> string {
	return utf8.runes_to_string(text[lo:hi], allocator)
}

// `template` for one match: `$1`, `${1}`, `$name`, `${name}` and `$$`; an unknown group is "".
expand_template :: proc(b: ^strings.Builder, prog: ^Regex_Prog, text: []rune, caps: []int, template: string) {
	t := template
	group_text :: proc(b: ^strings.Builder, prog: ^Regex_Prog, text: []rune, caps: []int, g: int) {
		if g < 0 || g >= prog.ngroups || caps[2 * g] < 0 do return
		strings.write_string(b, runes_text(text, caps[2 * g], caps[2 * g + 1], context.temp_allocator))
	}
	lookup :: proc(prog: ^Regex_Prog, name: string) -> int {
		allnum := len(name) > 0
		n := 0
		for c in name {
			if c < '0' || c > '9' {allnum = false; break}
			n = n * 10 + int(c - '0')
		}
		if allnum do return n
		for nm, i in prog.names do if nm == name && nm != "" do return i
		return -1
	}
	for i := 0; i < len(t); i += 1 {
		if t[i] != '$' || i + 1 >= len(t) {
			strings.write_byte(b, t[i])
			continue
		}
		if t[i + 1] == '$' {
			strings.write_byte(b, '$')
			i += 1
			continue
		}
		if t[i + 1] == '{' {
			j := strings.index_byte(t[i + 2:], '}')
			if j < 0 {
				strings.write_byte(b, '$')
				continue
			}
			group_text(b, prog, text, caps, lookup(prog, t[i + 2:i + 2 + j]))
			i += 2 + j
			continue
		}
		j := i + 1
		for j < len(t) && (t[j] == '_' || (t[j] >= '0' && t[j] <= '9') || (t[j] >= 'a' && t[j] <= 'z') || (t[j] >= 'A' && t[j] <= 'Z')) do j += 1
		if j == i + 1 {
			strings.write_byte(b, '$')
			continue
		}
		group_text(b, prog, text, caps, lookup(prog, t[i + 1:j]))
		i = j - 1
	}
}

regex_replace :: proc(prog: ^Regex_Prog, s: string, template: string, all: bool, allocator := context.allocator) -> string {
	text := utf8.string_to_runes(s, context.temp_allocator)
	ms := regex_all(prog, text, all ? -1 : 1, context.temp_allocator)
	b := strings.builder_make(allocator)
	last := 0
	for caps in ms {
		strings.write_string(&b, runes_text(text, last, caps[0], context.temp_allocator))
		expand_template(&b, prog, text, caps, template)
		last = caps[1]
	}
	strings.write_string(&b, runes_text(text, last, len(text), context.temp_allocator))
	return strings.to_string(b)
}

regex_split :: proc(prog: ^Regex_Prog, s: string, allocator := context.allocator) -> [dynamic]string {
	text := utf8.string_to_runes(s, context.temp_allocator)
	ms := regex_all(prog, text, -1, context.temp_allocator)
	out := make([dynamic]string, allocator)
	last := 0
	for caps in ms {
		if caps[1] == 0 && caps[0] == 0 do continue // an empty match at the start splits nothing
		append(&out, runes_text(text, last, caps[0], allocator))
		last = caps[1]
	}
	append(&out, runes_text(text, last, len(text), allocator))
	return out
}
