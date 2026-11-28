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

// Compiles `source` for a VM. The program comes back detached from the compiler (register 165):
// it goes through the image format, which copies everything a program keeps, as `zl build`
// and `zl_load_image` do, so the session that checked it (the parsed and typed prelude
// included) is freed at once and a host that reloads many times keeps flat memory. Neither the
// program nor the sources returned refer to `source`.
@(private)
compile :: proc(name, source: string, hosts: []string, prev: ^zvm.Program) -> (p: ^zvm.Program, diags: cstring, errors: int, sources: ^[dynamic]diag.Source) {
	s := driver.load_text(name, source, true, hosts)
	defer driver.free_session(s)
	b := strings.builder_make(context.temp_allocator)
	diag.render_json(&s.sink, &b)
	diags = strings.clone_to_cstring(strings.to_string(b))
	if s.sink.error_count > 0 do return nil, diags, s.sink.error_count, nil
	image: []u8
	{
		// the program as compiled lives in the session's arena too, and goes with it; its
		// constants (collected objects) go back to the collector
		context.allocator = driver.session_allocator(s)
		built := zvm.compile_program(&s.checker, s.modules[:], s.checker.file_prefix, prev)
		files := make([dynamic]zvm.Source_File)
		// the prelude's text stays out, as in an image (a defect in it is reported at the program's call)
		for src, i in s.sink.sources do append(&files, zvm.Source_File{path = src.path, text = i == 0 ? "" : src.text})
		image = zvm.serialize(built, files[:])
		zvm.discard_program(built)
	}
	detached, kept, msg := zvm.deserialize(image)
	if detached == nil {
		// the compiler's own output always reads back; this is a bug in one of them
		bad := strings.builder_make(context.temp_allocator)
		strings.write_string(&bad, `{"diagnostics":[{"code":"Z0950","severity":"error","message":`)
		diag.json_string(&bad, msg)
		strings.write_string(&bad, `}],"errors":1}`)
		return nil, strings.clone_to_cstring(strings.to_string(bad)), 1, nil
	}
	sink: diag.Sink
	for f in kept do diag.add_source(&sink, f.path, f.text)
	sources = new([dynamic]diag.Source)
	sources^ = sink.sources
	return detached, diags, 0, sources
}
