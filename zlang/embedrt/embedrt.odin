// Package embedrt: libzlrt, the C ABI of the Zlang runtime without the compiler (spec §12.3,
// §20.6). Build with
//   odin build zlang/embedrt -build-mode:shared -out:bin/libzlrt.so
// It exports everything include/zlang.h declares; programs come in as images (`zl build`,
// then `zl_load_image`), and `zl_load` answers Z0952. The ABI is `zlang/embedcore`.
package embedrt

import "../embedcore"

@(init)
images_only :: proc "contextless" () {
	embedcore.compiler = {}
}
