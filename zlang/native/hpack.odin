package native

import "core:strings"
import "core:sync"

// HPACK's Huffman code (RFC 7541 §5.2, Appendix B) for the HTTP/2 implementation in the
// prelude: header strings arrive Huffman-coded from most peers. Decoding walks a binary trie
// of the 256 symbols' codes, built once; the end must be fewer than eight bits of the EOS
// code's prefix (all ones), and EOS itself never appears.

@(private)
Huff_Node :: struct {
	next: [2]i16, // child per bit; -1 none
	sym:  i16,    // a leaf's byte, or -1
}

@(private)
huff_trie: [dynamic]Huff_Node
@(private)
huff_once: sync.Once

@(private)
huff_build :: proc() {
	append(&huff_trie, Huff_Node{next = {-1, -1}, sym = -1})
	for sym in 0 ..< 256 {
		code := HUFFMAN_CODES[sym]
		n := int(HUFFMAN_LENS[sym])
		at := 0
		for i := n - 1; i >= 0; i -= 1 {
			bit := (code >> uint(i)) & 1
			if huff_trie[at].next[bit] < 0 {
				append(&huff_trie, Huff_Node{next = {-1, -1}, sym = -1})
				huff_trie[at].next[bit] = i16(len(huff_trie) - 1)
			}
			at = int(huff_trie[at].next[bit])
		}
		huff_trie[at].sym = i16(sym)
	}
}

// Decodes a Huffman-coded string; false for invalid input (bad padding, EOS, a dead end).
hpack_huffman_decode :: proc(s: string, allocator := context.allocator) -> (string, bool) {
	sync.once_do(&huff_once, huff_build)
	b := strings.builder_make(allocator)
	at := 0
	pad := 0      // bits read since the last symbol
	ones := true  // and whether they were all ones
	for i in 0 ..< len(s) {
		c := s[i]
		for k := 7; k >= 0; k -= 1 {
			bit := (c >> uint(k)) & 1
			nx := huff_trie[at].next[bit]
			if nx < 0 do return "", false // only EOS's 30 ones run off the trie
			at = int(nx)
			pad += 1
			if bit == 0 do ones = false
			if huff_trie[at].sym >= 0 {
				strings.write_byte(&b, u8(huff_trie[at].sym))
				at = 0
				pad = 0
				ones = true
			}
		}
	}
	if pad >= 8 || !ones do return "", false
	return strings.to_string(b), true
}

// Encodes `s` with the Huffman code (what a sender uses when it is shorter than the raw bytes).
hpack_huffman_encode :: proc(s: string, allocator := context.allocator) -> string {
	out := make([dynamic]u8, allocator)
	acc: u64 = 0
	nbits: uint = 0
	for i in 0 ..< len(s) {
		sym := s[i]
		acc = acc << uint(HUFFMAN_LENS[sym]) | u64(HUFFMAN_CODES[sym])
		nbits += uint(HUFFMAN_LENS[sym])
		for nbits >= 8 {
			nbits -= 8
			append(&out, u8(acc >> nbits))
		}
		acc &= (1 << nbits) - 1
	}
	if nbits > 0 do append(&out, u8(acc << (8 - nbits)) | u8(0xff >> nbits)) // padded with EOS's ones
	return string(out[:])
}
