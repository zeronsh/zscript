package main

import "../native"
import "../zvm"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

// Self-contained executables (spec §20.6). `zl build --exe -o app file.zl` writes a copy of
// this runtime binary with the program's ZBC image appended, then a trailer: the image's
// length (8 bytes, little-endian) and the magic `ZLEXE001`. At startup `zl` looks at the end
// of its own executable: with a trailer, it runs the image, and every command-line argument
// belongs to the program (Deno's `compile`, Bun's `--compile` and Node's single-executable
// applications work this way). The named grants given at build time (`--allow +Net`) are
// recorded in the image: whoever builds the executable decides its authority, once.

EXE_MAGIC :: "ZLEXE001"

// The image appended to this executable, if any.
embedded_image :: proc() -> (data: []u8, ok: bool) {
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

// Writes `image` appended to a copy of the runtime as the executable `out`. The runtime is
// `zlrt` (the runtime without the compiler) when it sits next to this `zl`; otherwise `zl`
// itself, which runs images the same way.
write_exe :: proc(image: []u8, out: string) -> bool {
	path, perr := os.get_executable_path(context.allocator)
	if perr != nil do return false
	rt := strings.concatenate({strings.trim_suffix(path, "zl"), "zlrt"})
	if strings.has_suffix(path, "/zl") && os.exists(rt) do path = rt
	runtime_bytes, err := os.read_entire_file(path, context.allocator)
	if err != nil do return false
	// a runtime that is itself a built executable: keep only the runtime part
	if len(runtime_bytes) >= 16 && string(runtime_bytes[len(runtime_bytes) - 8:]) == EXE_MAGIC {
		n := 0
		for i in 0 ..< 8 do n |= int(runtime_bytes[len(runtime_bytes) - 16 + i]) << uint(8 * i)
		runtime_bytes = runtime_bytes[:len(runtime_bytes) - 16 - n]
	}
	b := make([dynamic]u8, 0, len(runtime_bytes) + len(image) + 16)
	append(&b, ..runtime_bytes)
	append(&b, ..image)
	n := len(image)
	for i in 0 ..< 8 do append(&b, u8(n >> uint(8 * i)))
	append(&b, ..transmute([]u8)string(EXE_MAGIC))
	if os.write_entire_file(out, b[:]) != nil do return false
	return os.chmod(out, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User}) == nil
}

// Runs the image embedded in this executable; every argument is the program's.
run_embedded :: proc(image: []u8) -> int {
	zvm.program_args = os.args[1:]
	native.program_name = filepath.base(os.args[0])
	return run_image(image, "<embedded>", false, -1)
}
