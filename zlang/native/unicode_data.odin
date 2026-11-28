package native

import "core:slice"
import "core:sync"
import "core:unicode/utf8"

// Unicode classes for `Regex` (spec §20.3), exactly RE2's: every general category (`Lu`, and
// the one-letter unions `L`), every script (`Greek`), `Any`, and simple case folding, from the
// tables tools/ucdgen generates out of Go's unicode package (unicode_tables.odin). Go's regexp
// is the differential oracle, so both sides use Unicode 15.0.0.

Ucd_Kind :: enum u8 {
	Category,
	Script,
}

Ucd_Table :: struct {
	name:   string,
	kind:   Ucd_Kind,
	ranges: string, // varint-encoded ranges (gap, length, stride)
	fold:   string, // the runes outside the class that fold into it (RE2's FoldCategory/FoldScript)
}

Ucd_Major :: struct {
	name: string,
	subs: []string,
	fold: string,
}

Rune_Range :: [2]rune

@(private)
read_varint :: proc(s: string, i: ^int) -> u32 {
	v: u32
	shift: uint
	for i^ < len(s) {
		b := s[i^]
		i^ += 1
		v |= u32(b & 0x7f) << shift
		if b < 0x80 do break
		shift += 7
	}
	return v
}

// Appends the ranges of an encoded table, expanding strided runs.
@(private)
decode_ranges :: proc(out: ^[dynamic]Rune_Range, enc: string) {
	i := 0
	prev: u32 = 0
	for i < len(enc) {
		lo := prev + read_varint(enc, &i)
		hi := lo + read_varint(enc, &i)
		stride := read_varint(enc, &i)
		if stride <= 1 {
			append(out, Rune_Range{rune(lo), rune(hi)})
		} else {
			for r := lo; r <= hi; r += stride do append(out, Rune_Range{rune(r), rune(r)})
		}
		prev = hi + 1
	}
}

// Sorts and merges ranges in place (adjacent ones join).
normalize_ranges :: proc(rs: ^[dynamic]Rune_Range) {
	if len(rs) == 0 do return
	slice.sort_by(rs[:], proc(a, b: Rune_Range) -> bool {return a[0] < b[0]})
	w := 0
	for r in rs[1:] {
		if r[0] <= rs[w][1] + 1 {
			if r[1] > rs[w][1] do rs[w][1] = r[1]
		} else {
			w += 1
			rs[w] = r
		}
	}
	resize(rs, w + 1)
}

// The complement of normalized ranges within the Unicode code space.
complement_ranges :: proc(rs: []Rune_Range, allocator := context.allocator) -> [dynamic]Rune_Range {
	out := make([dynamic]Rune_Range, allocator)
	next: rune = 0
	for r in rs {
		if r[0] > next do append(&out, Rune_Range{next, r[0] - 1})
		next = r[1] + 1
	}
	if next <= utf8.MAX_RUNE do append(&out, Rune_Range{next, utf8.MAX_RUNE})
	return out
}

// Appends the runes of the named class (`Lu`, `L`, `Greek`, `Any`), and with `fold` the runes
// that fold into it, as RE2 does for `(?i)\p{…}`. False for an unknown name.
unicode_class :: proc(out: ^[dynamic]Rune_Range, name: string, fold: bool) -> bool {
	if name == "Any" {
		append(out, Rune_Range{0, utf8.MAX_RUNE})
		return true
	}
	for &t in UCD_TABLES {
		if t.name != name do continue
		decode_ranges(out, t.ranges)
		if fold do decode_ranges(out, t.fold)
		return true
	}
	for &m in UCD_MAJORS {
		if m.name != name do continue
		for sub in m.subs do for &t in UCD_TABLES do if t.name == sub do decode_ranges(out, t.ranges)
		if fold do decode_ranges(out, m.fold)
		return true
	}
	return false
}

// ---------------------------------------------------------------- simple case folding

@(private)
Fold_Pair :: struct {
	r, next: rune,
}

@(private)
fold_pairs: []Fold_Pair
@(private)
fold_once: sync.Once
// The first and last runes with a non-trivial orbit (Go's minFold and maxFold).
@(private)
fold_min, fold_max: rune

@(private)
load_folds :: proc() {
	pairs := make([]Fold_Pair, UCD_FOLD_COUNT)
	i := 0
	prev: rune = 0
	for k in 0 ..< UCD_FOLD_COUNT {
		r := prev + rune(read_varint(UCD_FOLD, &i))
		z := read_varint(UCD_FOLD, &i)
		d := i64(z >> 1) ~ -i64(z & 1)
		pairs[k] = Fold_Pair{r, rune(i64(r) + d)}
		prev = r
	}
	fold_pairs = pairs
	fold_min, fold_max = pairs[0].r, pairs[len(pairs) - 1].r
}

// The next rune in `r`'s case-folding orbit (Go's unicode.SimpleFold): `k` → `K` → U+212A
// KELVIN SIGN → `k`. A rune that folds to nothing else returns itself.
simple_fold :: proc(r: rune) -> rune {
	sync.once_do(&fold_once, load_folds)
	lo, hi := 0, len(fold_pairs)
	for lo < hi {
		mid := (lo + hi) / 2
		if fold_pairs[mid].r < r do lo = mid + 1
		else do hi = mid
	}
	if lo < len(fold_pairs) && fold_pairs[lo].r == r do return fold_pairs[lo].next
	return r
}

// Appends lo..hi and every rune its members fold to (Go's appendFoldedRange).
append_folded_range :: proc(out: ^[dynamic]Rune_Range, lo, hi: rune) {
	sync.once_do(&fold_once, load_folds)
	lo, hi := lo, hi
	if (lo <= fold_min && hi >= fold_max) || hi < fold_min || lo > fold_max {
		append(out, Rune_Range{lo, hi})
		return
	}
	if lo < fold_min {
		append(out, Rune_Range{lo, fold_min - 1})
		lo = fold_min
	}
	if hi > fold_max {
		append(out, Rune_Range{fold_max + 1, hi})
		hi = fold_max
	}
	append(out, Rune_Range{lo, hi})
	for c := lo; c <= hi; c += 1 {
		for f := simple_fold(c); f != c; f = simple_fold(f) do append(out, Rune_Range{f, f})
	}
}

// True if `r` is in normalized ranges.
in_ranges :: proc(rs: []Rune_Range, r: rune) -> bool {
	lo, hi := 0, len(rs)
	for lo < hi {
		mid := (lo + hi) / 2
		if rs[mid][1] < r do lo = mid + 1
		else do hi = mid
	}
	return lo < len(rs) && rs[lo][0] <= r
}
