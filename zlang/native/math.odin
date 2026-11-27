package native

import "core:math"
import "core:math/bits"
import "core:strconv"
import "core:strings"

// Numeric library primitives for the prelude's `Float` and `Int` methods (spec §20.3), shared
// by both engines so they agree bit for bit.

float_op :: proc(x: f64, op: i64) -> f64 {
	switch op {
	case 1:  return math.sin(x)
	case 2:  return math.cos(x)
	case 3:  return math.tan(x)
	case 4:  return math.asin(x)
	case 5:  return math.acos(x)
	case 6:  return math.atan(x)
	case 7:  return math.sinh(x)
	case 8:  return math.cosh(x)
	case 9:  return math.tanh(x)
	case 10: return math.exp(x)
	case 11: return math.ln(x)
	case 12: return math.log2(x)
	case 13: return math.log10(x)
	case 14: return cbrt(x)
	case 15: return math.trunc(x)
	case 16: return abs(x)
	}
	return math.nan_f64()
}

@(private)
cbrt :: proc(x: f64) -> f64 {
	if x < 0 do return -math.pow(-x, 1.0 / 3.0)
	return math.pow(x, 1.0 / 3.0)
}

float_op2 :: proc(x, y: f64, op: i64) -> f64 {
	switch op {
	case 1: return math.atan2(x, y)
	case 2: return math.sqrt(x * x + y * y)
	case 3: return math.pow(x, y)
	}
	return math.nan_f64()
}

int_op :: proc(n: i64, op: i64) -> i64 {
	u := u64(n)
	switch op {
	case 1: return i64(bits.count_ones(u))
	case 2: return i64(bits.count_leading_zeros(u))
	case 3: return i64(bits.count_trailing_zeros(u))
	}
	return 0
}

int_op2 :: proc(n, k: i64, op: i64) -> i64 {
	u := u64(n)
	r := uint(k & 63)
	switch op {
	case 1: return i64(bits.rotate_left64(u, int(r)))
	case 2: return i64(bits.rotate_left64(u, -int(r)))
	}
	return 0
}

// `n.toString(radix)` for radix 2–36; "" when the radix is out of range.
int_to_string :: proc(n: i64, radix: i64, allocator := context.allocator) -> string {
	if radix < 2 || radix > 36 do return ""
	buf: [80]u8
	s := strconv.write_int(buf[:], n, int(radix))
	return strings.clone(s, allocator)
}

// `Int.parse(s, radix)`: ok is false for an invalid digit, an empty string or overflow.
int_parse :: proc(s: string, radix: i64) -> (i64, bool) {
	if radix < 2 || radix > 36 || len(s) == 0 do return 0, false
	neg := false
	t := s
	if t[0] == '-' || t[0] == '+' {
		neg = t[0] == '-'
		t = t[1:]
	}
	if len(t) == 0 do return 0, false
	acc: u64 = 0
	limit: u64 = neg ? u64(1) << 63 : (u64(1) << 63) - 1
	for c in transmute([]u8)t {
		d: u64
		switch {
		case c >= '0' && c <= '9': d = u64(c - '0')
		case c >= 'a' && c <= 'z': d = u64(c - 'a') + 10
		case c >= 'A' && c <= 'Z': d = u64(c - 'A') + 10
		case c == '_':             continue
		case:                      return 0, false
		}
		if d >= u64(radix) do return 0, false
		if acc > (limit - d) / u64(radix) do return 0, false
		acc = acc * u64(radix) + d
	}
	if neg do return i64(0 - acc), true
	return i64(acc), true
}
