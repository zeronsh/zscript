// zlrt: the Zlang runtime without the compiler (spec §20.6). It runs verified ZBC images, the
// image appended to its own executable (`zl build --exe --runtime zlrt`) or one named on the
// command line, with the same grants, exit statuses, signals and reports as `zl run`.
package main

import "../diag"
import "../native"
import "../zvm"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

EXE_MAGIC :: "ZLEXE001"

main :: proc() {
	image, ok := embedded()
	args := os.args[1:]
	if ok {
		zvm.program_args = args
		native.program_name = filepath.base(os.args[0])
	} else {
		if len(args) < 1 {
			fmt.eprintln("usage: zlrt <app.zbc> [args…]  (runs a compiled Zlang image)")
			os.exit(2)
		}
		data, err := os.read_entire_file(args[0], context.allocator)
		if err != nil {
			fmt.eprintf("error: cannot read `%s`\n", args[0])
			os.exit(2)
		}
		image = data
		zvm.program_args = args[1:]
		native.program_name = strings.trim_suffix(filepath.base(args[0]), ".zbc")
	}
	os.exit(run(image))
}

@(private)
embedded :: proc() -> (data: []u8, ok: bool) {
	path, perr := os.get_executable_path(context.allocator)
	if perr != nil do return nil, false
	f, err := os.open(path)
	if err != nil do return nil, false
	defer os.close(f)
	size, serr := os.file_size(f)
	if serr != nil || size < 16 do return nil, false
	trailer: [16]u8
	if n, rerr := os.read_at(f, trailer[:], size - 16); rerr != nil || n != 16 do return nil, false
	if string(trailer[8:]) != EXE_MAGIC do return nil, false
	n := i64(0)
	for i in 0 ..< 8 do n |= i64(trailer[i]) << uint(8 * i)
	if n <= 0 || n > size - 16 do return nil, false
	data = make([]u8, int(n))
	if got, rerr := os.read_at(f, data, size - 16 - n); rerr != nil || i64(got) != n do return nil, false
	return data, true
}

@(private)
run :: proc(image: []u8) -> int {
	native.install_signal_handlers()
	p, srcs, msg := zvm.deserialize(image)
	if p == nil {
		fmt.eprintf("error[Z0950]: %s\n", msg)
		return 2
	}
	if !p.has_main {
		fmt.eprintln("error[Z0910]: the image has no `fn main()`")
		return 1
	}
	// authority: what the image was built with (named grants are decided at build time)
	for l in p.main_effects {
		named := l == "Process" || l == "Net" || l == "Signal" || l == "Native"
		if !named do continue
		granted := false
		for g in p.grants do if g == l do granted = true
		if !granted {
			fmt.eprintf("error[Z0430]: `main` needs %s, which this image was not built with (`zl build --allow +%s`)\n", l, l)
			return 4
		}
	}
	sink: diag.Sink
	for sf in srcs do diag.add_source(&sink, sf.path, sf.text)
	vm := new(zvm.VM)
	zvm.vm_init(vm, p)
	diag.phase("vm init")
	vm.stream_out = true
	vm.sched.real_time = true
	v, ok := zvm.run_fn(vm, "main")
	if d, has := vm.defect.?; has {
		if d.code == "exit" {
			n, _ := strconv.parse_int(d.message)
			return clamp(n, 0, 255)
		}
		at := ""
		if d.file < len(sink.sources) {
			src := &sink.sources[d.file]
			lc := diag.line_col(src, d.span.lo)
			at = fmt.tprintf("\n  --> %s:%d:%d", src.path, lc.line, lc.col)
		}
		if d.code == "error" do fmt.eprintf("error: %s%s\n", d.message, at)
		else do fmt.eprintf("defect[%s]: %s%s\n", d.code, d.message, at)
		for tf in d.trace {
			if tf.file >= len(sink.sources) do continue
			src := &sink.sources[tf.file]
			lc := diag.line_col(src, tf.span.lo)
			fmt.eprintf("    %s at %s:%d:%d\n", tf.spawn ? "in a fiber spawned" : tf.name, src.path, lc.line, lc.col)
		}
		return d.code == "error" ? 1 : 70
	}
	if !ok do return 70
	if v.tag == .Int do return clamp(int(v.i), 0, 255)
	return 0
}
