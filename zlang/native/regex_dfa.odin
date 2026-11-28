package native

import "base:runtime"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:unicode/utf8"

// A lazy DFA for `Regex` (spec §20.3), after RE2's: states are built on demand from the Pike
// program and cached, so text is scanned with one table lookup per character instead of per-
// thread bookkeeping. A search runs three passes, as RE2 does:
//
//   1. the forward DFA, leftmost-first, finds whether there is a match and where it ends;
//   2. a DFA of the reversed program, longest match, runs back from that end to find where it
//      starts (the leftmost start, since any earlier start would have been found first);
//   3. the Pike VM, anchored at that start, fills in the capture groups over just the match.
//
// Text with no match, the common case when filtering, never reaches the Pike VM. Characters
// are grouped into classes the program cannot tell apart (RE2's byte classes, over scalars),
// so a state's transitions are a small array. Assertions (`^ $ \b` …) are evaluated when the
// next character is known: a state holds the program counters to expand, not the expansion,
// and its transition on a class does the expansion and the step together. A state budget
// bounds memory; past it the cache is dropped and the search falls back to the Pike VM.

@(private)
DFA_MAX_STATES :: 4096

@(private)
Dfa_Mode :: enum u8 {
	Leftmost_First, // forward: unanchored, priorities cut lower threads at a match
	Longest,        // reverse: anchored at the match's end, every match position counts
}

// What a state knows about the character before its position (in the direction of travel).
@(private)
Dfa_Flag :: enum u8 {
	At_Start,   // no character before: the start of the text in this direction
	Prev_Word,
	Prev_NL,
	Searching,  // forward: no match yet, so a new attempt starts at every position
}

@(private)
Dfa_State :: struct {
	seeds: []int, // program counters to expand, in priority order
	flags: bit_set[Dfa_Flag; u8],
	trans: []i32, // per class, then one for the end of the text: next << 1 | matched; -1 unknown
}

@(private)
Dfa :: struct {
	prog:    ^Regex_Prog,
	mode:    Dfa_Mode,
	bounds:  []rune, // class i holds the runes from bounds[i] to bounds[i + 1] - 1
	ascii:   [128]u16,
	states:  [dynamic]Dfa_State,
	index:   map[string]i32,
	marks:   []u32,
	gen:     u32,
	stack:   [dynamic]int,
	alloc:   runtime.Allocator,
}

@(private)
dfa_new :: proc(prog: ^Regex_Prog, mode: Dfa_Mode, alloc: runtime.Allocator) -> ^Dfa {
	context.allocator = alloc
	d := new(Dfa)
	d.prog, d.mode, d.alloc = prog, mode, alloc
	// class boundaries: wherever some instruction, `\n` or a word character can start or stop
	// telling runes apart
	b := make([dynamic]rune, context.temp_allocator)
	append(&b, 0, '\n', '\n' + 1, '0', '9' + 1, 'A', 'Z' + 1, '_', '_' + 1, 'a', 'z' + 1)
	for inst in prog.insts {
		#partial switch inst.op {
		case .Char: append(&b, inst.r, inst.r + 1)
		case .Class:
			for r in prog.classes[inst.n].ranges do append(&b, r[0], r[1] + 1)
		}
	}
	slice.sort(b[:])
	bs := make([dynamic]rune)
	for r in b {
		if r > 0x10ffff do continue
		if len(bs) == 0 || bs[len(bs) - 1] != r do append(&bs, r)
	}
	d.bounds = bs[:]
	for c in 0 ..< 128 do d.ascii[c] = u16(dfa_class_slow(d, rune(c)))
	d.marks = make([]u32, len(prog.insts))
	d.index = make(map[string]i32)
	return d
}

@(private)
dfa_class_slow :: proc(d: ^Dfa, r: rune) -> int {
	lo, hi := 0, len(d.bounds)
	for hi - lo > 1 {
		mid := (lo + hi) / 2
		if d.bounds[mid] <= r do lo = mid
		else do hi = mid
	}
	return lo
}

@(private)
dfa_class :: #force_inline proc(d: ^Dfa, r: rune) -> int {
	if r >= 0 && r < 128 do return int(d.ascii[r])
	return dfa_class_slow(d, r)
}

@(private)
dfa_reset :: proc(d: ^Dfa) {
	for st in d.states {
		delete(st.seeds, d.alloc)
		delete(st.trans, d.alloc)
	}
	clear(&d.states)
	for k in d.index do delete(k, d.alloc)
	clear(&d.index)
}

// The state for these seeds and flags, made if new; -1 when the budget is spent.
@(private)
dfa_state :: proc(d: ^Dfa, seeds: []int, flags: bit_set[Dfa_Flag; u8]) -> i32 {
	kb := strings.builder_make(context.temp_allocator)
	strings.write_byte(&kb, transmute(u8)flags)
	for s in seeds {
		x := u32(s)
		strings.write_byte(&kb, u8(x))
		strings.write_byte(&kb, u8(x >> 8))
		strings.write_byte(&kb, u8(x >> 16))
	}
	key := strings.to_string(kb)
	if id, ok := d.index[key]; ok do return id
	if len(d.states) >= DFA_MAX_STATES do return -1
	st := Dfa_State{flags = flags}
	st.seeds = slice.clone(seeds, d.alloc)
	st.trans = make([]i32, len(d.bounds) + 1, d.alloc)
	for &t in st.trans do t = -1
	append(&d.states, st)
	id := i32(len(d.states) - 1)
	d.index[strings.clone(key, d.alloc)] = id
	return id
}

// Expands the state's seeds at a position whose next character is in class `cls` (or the end
// of the text, `cls` = number of classes), then steps over that character: the next state, and
// whether a match ends at this position.
@(private)
dfa_step :: proc(d: ^Dfa, sid: i32, cls: int) -> (next: i32, matched: bool, ok: bool) {
	st := d.states[sid]
	prog := d.prog
	at_end := cls == len(d.bounds)
	r: rune = at_end ? -1 : d.bounds[cls] // every rune of the class behaves the same
	next_word := !at_end && is_word(r)
	next_nl := !at_end && r == '\n'
	prev_word := .Prev_Word in st.flags
	prev_nl := .Prev_NL in st.flags
	at_start := .At_Start in st.flags
	d.gen += 1
	if d.gen == 0 {
		for &m in d.marks do m = 0
		d.gen = 1
	}
	out := make([dynamic]int, context.temp_allocator)
	cut := false
	expand :: proc(d: ^Dfa, pc0: int, out: ^[dynamic]int, matched, cut: ^bool, r: rune, at_end, at_start, prev_word, prev_nl, next_word, next_nl: bool) {
		prog := d.prog
		clear(&d.stack)
		append(&d.stack, pc0)
		for len(d.stack) > 0 && !cut^ {
			pc := pop(&d.stack)
			if d.marks[pc] == d.gen do continue
			d.marks[pc] = d.gen
			inst := prog.insts[pc]
			#partial switch inst.op {
			case .Jmp:
				append(&d.stack, inst.x)
			case .Split:
				append(&d.stack, inst.y, inst.x) // x is explored first
			case .Save:
				append(&d.stack, pc + 1)
			case .Assert:
				ok := false
				switch Assertion(inst.n) {
				case .Text_Start: ok = at_start
				case .Text_End:   ok = at_end
				case .Line_Start: ok = at_start || prev_nl
				case .Line_End:   ok = at_end || next_nl
				case .Word:       ok = prev_word != next_word
				case .Not_Word:   ok = prev_word == next_word
				}
				if ok do append(&d.stack, pc + 1)
			case .Match:
				matched^ = true
				if d.mode == .Leftmost_First do cut^ = true // lower-priority threads can't win
			case:
				if !at_end {
					hit := false
					#partial switch inst.op {
					case .Char:   hit = r == inst.r
					case .Any:    hit = r != '\n'
					case .Any_NL: hit = true
					case .Class:  hit = in_class(&prog.classes[inst.n], r)
					}
					if hit do append(out, pc + 1)
				}
			}
		}
	}
	for s in st.seeds {
		if cut do break
		expand(d, s, &out, &matched, &cut, r, at_end, at_start, prev_word, prev_nl, next_word, next_nl)
	}
	if .Searching in st.flags && !cut {
		// a new attempt here, at the lowest priority (only while no match has been seen)
		expand(d, 0, &out, &matched, &cut, r, at_end, at_start, prev_word, prev_nl, next_word, next_nl)
	}
	if at_end do return 0, matched, true
	// the steps of one position may reach the same counter twice: the first one wins
	seen := make(map[int]bool, len(out), context.temp_allocator)
	seeds := make([dynamic]int, context.temp_allocator)
	for pc in out do if !(pc in seen) {
		seen[pc] = true
		append(&seeds, pc)
	}
	flags: bit_set[Dfa_Flag; u8]
	if next_word do flags += {.Prev_Word}
	if next_nl do flags += {.Prev_NL}
	if .Searching in st.flags && !matched do flags += {.Searching}
	n := dfa_state(d, seeds[:], flags)
	if n < 0 do return 0, false, false
	_ = prog
	return n, matched, true
}

@(private)
dfa_next :: #force_inline proc(d: ^Dfa, sid: i32, cls: int) -> (next: i32, matched: bool, ok: bool) {
	t := d.states[sid].trans[cls]
	if t >= 0 do return t >> 1, t & 1 == 1, true
	next, matched, ok = dfa_step(d, sid, cls)
	if !ok do return
	d.states[sid].trans[cls] = next << 1 | (matched ? 1 : 0)
	return
}

@(private)
dfa_dead :: #force_inline proc(d: ^Dfa, sid: i32) -> bool {
	st := &d.states[sid]
	return len(st.seeds) == 0 && .Searching not_in st.flags
}

// Forward, leftmost-first: where the leftmost-first match starting at or after `start` ends.
// `ran` is false when the state budget ran out (the caller uses the Pike VM).
@(private)
dfa_start_state :: proc(d: ^Dfa, text: []rune, at: int) -> i32 {
	flags: bit_set[Dfa_Flag; u8] = {.Searching}
	if at == 0 do flags += {.At_Start}
	else {
		if is_word(text[at - 1]) do flags += {.Prev_Word}
		if text[at - 1] == '\n' do flags += {.Prev_NL}
	}
	return dfa_state(d, nil, flags)
}

@(private)
dfa_forward :: proc(d: ^Dfa, text: []rune, start: int, earliest := false) -> (end: int, found: bool, ran: bool) {
	sid := dfa_start_state(d, text, start)
	if sid < 0 do return 0, false, false
	end = -1
	nend := len(d.bounds)
	prefix := d.prog.prefix
	for i := start; ; i += 1 {
		if len(prefix) > 0 && len(d.states[sid].seeds) == 0 && .Searching in d.states[sid].flags {
			// nothing under way: every match starts with the prefix, so skip to where it does
			k := i
			for k + len(prefix) <= len(text) {
				if text[k] == prefix[0] {
					same := true
					for q in 1 ..< len(prefix) do if text[k + q] != prefix[q] {same = false; break}
					if same do break
				}
				k += 1
			}
			if k + len(prefix) > len(text) do break
			if k != i {
				i = k
				sid = dfa_start_state(d, text, i)
				if sid < 0 do return 0, false, false
			}
		}
		cls := i < len(text) ? dfa_class(d, text[i]) : nend
		next, matched, ok := dfa_next(d, sid, cls)
		if !ok do return 0, false, false
		if matched {
			end = i
			if earliest do break // any match will do
		}
		if i >= len(text) do break
		sid = next
		if dfa_dead(d, sid) do break
	}
	return end, end >= 0, true
}

// Backward, longest: from `end` down to `lo`, the smallest position where the reversed
// program matches (so text[start:end] matches the pattern).
@(private)
dfa_backward :: proc(d: ^Dfa, text: []rune, end, lo: int) -> (start: int, found: bool, ran: bool) {
	flags: bit_set[Dfa_Flag; u8]
	if end == len(text) do flags += {.At_Start}
	else {
		if is_word(text[end]) do flags += {.Prev_Word}
		if text[end] == '\n' do flags += {.Prev_NL}
	}
	seeds := [1]int{0}
	sid := dfa_state(d, seeds[:], flags)
	if sid < 0 do return 0, false, false
	start = -1
	nend := len(d.bounds)
	for i := end; ; i -= 1 {
		// the character "after" position i going backwards is text[i - 1]; below `lo` the text
		// still counts for assertions, but no match may start there
		cls := i > 0 ? dfa_class(d, text[i - 1]) : nend
		if i == lo {
			// the last position allowed: expand with the real neighbour, record, stop
			_, matched, ok := dfa_next(d, sid, cls)
			if !ok do return 0, false, false
			if matched do start = i
			break
		}
		next, matched, ok := dfa_next(d, sid, cls)
		if !ok do return 0, false, false
		if matched do start = i
		sid = next
		if dfa_dead(d, sid) do break
	}
	return start, start >= 0, true
}

// The DFA pass of a search (regex_exec): no match at all, or the span of the leftmost-first
// match. `ran` is false when the DFA gave up and the Pike VM must search unaided.
@(private)
dfa_search :: proc(prog: ^Regex_Prog, text: []rune, start: int) -> (s, e: int, found: bool, ran: bool) {
	if prog.rev == nil || pike_only() do return 0, 0, false, false
	sync.mutex_lock(&prog.dfa_lock)
	defer sync.mutex_unlock(&prog.dfa_lock)
	a := runtime.heap_allocator()
	if prog.fwd_dfa == nil do prog.fwd_dfa = dfa_new(prog, .Leftmost_First, a)
	if prog.rev_dfa == nil do prog.rev_dfa = dfa_new(prog.rev, .Longest, a)
	end, ok, r1 := dfa_forward(prog.fwd_dfa, text, start)
	if !r1 {
		dfa_reset(prog.fwd_dfa)
		return 0, 0, false, false
	}
	if !ok do return 0, 0, false, true
	st, ok2, r2 := dfa_backward(prog.rev_dfa, text, end, start)
	if !r2 || !ok2 {
		if !r2 do dfa_reset(prog.rev_dfa)
		return 0, 0, false, false
	}
	return st, end, true, true
}

// `ZL_REGEX_PIKE=1` turns the DFA off, so the suite can compare both paths.
@(private)
pike_only_state: int // 0 unknown, 1 no, 2 yes
@(private)
pike_only :: proc() -> bool {
	if pike_only_state == 0 do pike_only_state = os.get_env("ZL_REGEX_PIKE", context.temp_allocator) == "1" ? 2 : 1
	return pike_only_state == 2
}

// Whether `s` contains a match (`Regex.matches`): the forward DFA alone, stopping at the first
// position where any match ends; no start, no captures, no match values.
regex_matches :: proc(prog: ^Regex_Prog, s: string) -> bool {
	text := utf8.string_to_runes(s, context.temp_allocator)
	if prog.rev != nil && !pike_only() {
		sync.mutex_lock(&prog.dfa_lock)
		if prog.fwd_dfa == nil do prog.fwd_dfa = dfa_new(prog, .Leftmost_First, runtime.heap_allocator())
		_, found, ran := dfa_forward(prog.fwd_dfa, text, 0, true)
		if !ran do dfa_reset(prog.fwd_dfa)
		sync.mutex_unlock(&prog.dfa_lock)
		if ran do return found
	}
	_, found := pike_exec(prog, text, 0, -1, context.temp_allocator)
	return found
}
