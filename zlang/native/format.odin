package native

import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

// Format specifications (spec §2.8): `[[fill]align][sign]['0'][width]['.' precision][kind]`,
// the mini-language Python and Rust share. Parsed once by the checker (to reject bad specs
// at compile time) and by both engines when they format.

Spec :: struct {
	fill:      rune,
	align:     u8, // 0 (the type's default), '<', '>', '^'
	plus:      bool,
	zero:      bool,
	width:     int,
	precision: int, // -1: none
	kind:      u8,  // 0, 'x', 'X', 'b', 'o', 'e', '?'
}

parse_spec :: proc(s: string) -> (sp: Spec, err: string) {
	sp = Spec{fill = ' ', precision = -1}
	i := 0
	is_align :: proc(c: u8) -> bool {return c == '<' || c == '>' || c == '^'}
	// [[fill]align]: a fill is any character followed by an alignment
	if len(s) > 0 {
		r, n := utf8.decode_rune_in_string(s)
		if n < len(s) && is_align(s[n]) {
			sp.fill = r
			sp.align = s[n]
			i = n + 1
		} else if is_align(s[0]) {
			sp.align = s[0]
			i = 1
		}
	}
	if i < len(s) && s[i] == '+' {
		sp.plus = true
		i += 1
	}
	if i < len(s) && s[i] == '0' {
		sp.zero = true
		i += 1
	}
	for i < len(s) && s[i] >= '0' && s[i] <= '9' {
		sp.width = sp.width * 10 + int(s[i] - '0')
		if sp.width > 1000 do return sp, "the width is larger than 1000"
		i += 1
	}
	if i < len(s) && s[i] == '.' {
		i += 1
		if i >= len(s) || s[i] < '0' || s[i] > '9' do return sp, "`.` must be followed by a precision: `.2`"
		sp.precision = 0
		for i < len(s) && s[i] >= '0' && s[i] <= '9' {
			sp.precision = sp.precision * 10 + int(s[i] - '0')
			if sp.precision > 100 do return sp, "the precision is larger than 100"
			i += 1
		}
	}
	if i < len(s) {
		switch s[i] {
		case 'x', 'X', 'b', 'o', 'e', '?':
			sp.kind = s[i]
			i += 1
		case:
			return sp, "unknown format kind; kinds are x X b o (integers), e (floats) and ? (debug)"
		}
	}
	if i != len(s) do return sp, "unexpected characters at the end of the format specification"
	return sp, ""
}

Value_Class :: enum u8 {
	Int,
	Float,
	String,
	Other,
}

// Why `sp` can't format a value of class `c`, or "".
check_spec :: proc(sp: Spec, c: Value_Class) -> string {
	switch sp.kind {
	case 'x', 'X', 'b', 'o':
		if c != .Int do return "`x`, `X`, `b` and `o` format integers"
	case 'e':
		if c != .Float do return "`e` formats floats"
	}
	if sp.precision >= 0 && c != .Float && c != .String do return "a precision (`.2`) applies to floats (decimal places) and strings (maximum length)"
	if (sp.plus || sp.zero) && c != .Int && c != .Float do return "`+` and `0` apply to numbers"
	return ""
}

format_int :: proc(x: i64, sp: Spec, allocator := context.allocator) -> string {
	buf: [80]u8
	digits: string
	neg := false
	switch sp.kind {
	case 'x', 'X', 'b', 'o':
		base := sp.kind == 'b' ? 2 : sp.kind == 'o' ? 8 : 16
		digits = strconv.write_uint(buf[:], u64(x), base) // two's complement, as Rust prints it
		if sp.kind == 'X' do digits = strings.to_upper(digits, context.temp_allocator)
	case:
		neg = x < 0
		digits = strconv.write_uint(buf[:], neg ? u64(0) - u64(x) : u64(x), 10)
	}
	sign := neg ? "-" : sp.plus ? "+" : ""
	return pad_number(sign, digits, sp, allocator)
}

format_float :: proc(x: f64, sp: Spec, shortest: string, allocator := context.allocator) -> string {
	buf: [400]u8
	digits: string
	if sp.precision >= 0 || sp.kind == 'e' {
		prec := sp.precision >= 0 ? sp.precision : 6
		digits = strconv.write_float(buf[:], x, sp.kind == 'e' ? 'e' : 'f', prec, 64)
	} else {
		digits = shortest
	}
	if len(digits) > 0 && (digits[0] == '+') do digits = digits[1:]
	sign := ""
	if len(digits) > 0 && digits[0] == '-' {
		sign = "-"
		digits = digits[1:]
	} else if sp.plus {
		sign = "+"
	}
	return pad_number(sign, digits, sp, allocator)
}

format_string :: proc(s: string, sp: Spec, allocator := context.allocator) -> string {
	t := s
	if sp.precision >= 0 && utf8.rune_count_in_string(s) > sp.precision {
		n := 0
		for _, i in s {
			if n == sp.precision {
				t = s[:i]
				break
			}
			n += 1
		}
	}
	return pad(t, sp, '<', allocator)
}

@(private)
pad_number :: proc(sign, digits: string, sp: Spec, allocator := context.allocator) -> string {
	if sp.zero && sp.align == 0 {
		n := len(sign) + len(digits)
		b := strings.builder_make(allocator)
		strings.write_string(&b, sign)
		for _ in n ..< sp.width do strings.write_byte(&b, '0')
		strings.write_string(&b, digits)
		return strings.to_string(b)
	}
	return pad(strings.concatenate({sign, digits}, context.temp_allocator), sp, '>', allocator)
}

@(private)
pad :: proc(s: string, sp: Spec, default_align: u8, allocator := context.allocator) -> string {
	n := utf8.rune_count_in_string(s)
	if n >= sp.width do return strings.clone(s, allocator)
	gap := sp.width - n
	align := sp.align != 0 ? sp.align : default_align
	left := align == '>' ? gap : align == '^' ? gap / 2 : 0
	b := strings.builder_make(allocator)
	for _ in 0 ..< left do strings.write_rune(&b, sp.fill)
	strings.write_string(&b, s)
	for _ in 0 ..< gap - left do strings.write_rune(&b, sp.fill)
	return strings.to_string(b)
}
