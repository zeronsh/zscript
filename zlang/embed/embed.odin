// Package embed: libzl, the C ABI of the Zlang runtime with the compiler (spec §12.3). Build with
//   odin build zlang/embed -build-mode:shared -out:bin/libzl.so
// and include include/zlang.h. The ABI itself is `zlang/embedcore`; this package installs the
// compiler, so `zl_load` and `zl_reload` take source. `zlang/embedrt` (libzlrt) is the same ABI
// for images only.
package embed

import "../diag"
import "../driver"
import "../embedcore"
import "../zvm"
import "core:strings"

@(init)
install_compiler :: proc "contextless" () {
	embedcore.compiler = embedcore.Compiler{compile = compile, install_eval = driver.install_eval_hooks}
}

@(private)
compile :: proc(name, source: string, hosts: []string, prev: ^zvm.Program) -> (p: ^zvm.Program, diags: cstring, errors: int, sources: ^[dynamic]diag.Source) {
	s := driver.load_text(name, source, true, hosts)
	b := strings.builder_make()
	diag.render_json(&s.sink, &b)
	diags = strings.clone_to_cstring(strings.to_string(b))
	if s.sink.error_count > 0 do return nil, diags, s.sink.error_count, nil
	p = zvm.compile_program(&s.checker, s.modules[:], s.checker.file_prefix, prev)
	return p, diags, 0, &s.sink.sources
}
