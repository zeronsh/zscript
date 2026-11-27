package native

import "core:crypto"
import "core:sync"

// The default `Random` handler (spec §20.2): xoshiro256** seeded once per run from the OS.
// Every result goes through the effect boundary, so `--trace` records it and `--replay`
// reproduces it. `Random.seeded(n)` (in the prelude) gives deterministic streams instead.

@(private)
rng: [4]u64
@(private)
rng_seeded: bool
@(private)
rng_lock: sync.Mutex

@(private)
rotl :: #force_inline proc(x: u64, k: u64) -> u64 {
	return (x << k) | (x >> (64 - k))
}

@(private)
next_u64 :: proc() -> u64 {
	if !rng_seeded {
		seed: [32]u8
		crypto.rand_bytes(seed[:])
		for i in 0 ..< 4 {
			w: u64
			for j in 0 ..< 8 do w = w << 8 | u64(seed[i * 8 + j])
			rng[i] = w
		}
		if rng == {} do rng[0] = 1 // xoshiro's one forbidden state
		rng_seeded = true
	}
	s := &rng
	result := rotl(s[1] * 5, 7) * 9
	t := s[1] << 17
	s[2] ~= s[0]
	s[3] ~= s[1]
	s[1] ~= s[2]
	s[0] ~= s[3]
	s[2] ~= t
	s[3] = rotl(s[3], 45)
	return result
}

// A uniform integer in [lo, hi), without modulo bias (Lemire's method). lo when hi <= lo.
random_int :: proc(lo, hi: i64) -> i64 {
	sync.mutex_lock(&rng_lock)
	defer sync.mutex_unlock(&rng_lock)
	if hi <= lo do return lo
	span := u64(hi) - u64(lo)
	for {
		x := next_u64()
		hi_bits, lo_bits := mul_u64(x, span)
		if lo_bits >= (0 - span) % span || lo_bits >= span {
			return lo + i64(hi_bits)
		}
	}
}

// A uniform float in [0, 1) with 53 random bits.
random_float :: proc() -> f64 {
	sync.mutex_lock(&rng_lock)
	defer sync.mutex_unlock(&rng_lock)
	return f64(next_u64() >> 11) * (1.0 / 9007199254740992.0)
}

@(private)
mul_u64 :: proc(a, b: u64) -> (hi, lo: u64) {
	p := u128(a) * u128(b)
	return u64(p >> 64), u64(p)
}
