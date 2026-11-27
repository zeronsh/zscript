package driver

import "../diag"
import "../syntax"
import "../zvm"
import "core:dynlib"
import "core:fmt"
import "core:strings"

// Native extensions for `zl run` (spec §20.4). A native library provides one host effect: it
// exports `zl_native_effect`, which returns its descriptor as a Zlang `effect` declaration (the
// operations' types and the effect they belong to, so the checker types every call and the
// library can't do anything its signature hides), and `zl_native_op`, the same callback as
// `zl_register_effect` (include/zlang.h). Loading one is the `Native` capability, granted only
// by name and path: `--allow +Native:./libmathx.so`.

Native_Ext :: struct {
	path:       string,
	effect:     string, // the effect it provides
	descriptor: string, // its `effect …` declaration
	op:         zvm.Host_Fn,
}

// Loads a native library and reads its descriptor; "" error on success.
load_native_ext :: proc(path: string) -> (ext: Native_Ext, err: string) {
	lib, ok := dynlib.load_library(path)
	if !ok do return ext, fmt.aprintf("cannot load the native library `%s`", path)
	desc_fn, has_desc := dynlib.symbol_address(lib, "zl_native_effect")
	op_fn, has_op := dynlib.symbol_address(lib, "zl_native_op")
	if !has_desc || !has_op do return ext, fmt.aprintf("`%s` is not a Zlang native library (it must export zl_native_effect and zl_native_op)", path)
	describe := (proc "c" () -> cstring)(desc_fn)
	ext.path = path
	ext.descriptor = strings.clone(string(describe()))
	ext.op = zvm.Host_Fn(op_fn)
	// the effect's name: the descriptor's `effect Name`
	sink: diag.Sink
	f := diag.add_source(&sink, path, ext.descriptor)
	sink.current = f
	m := syntax.parse_module(ext.descriptor, &sink, f)
	for item in m.items {
		if e, is_eff := item.(^syntax.Effect_Decl); is_eff do ext.effect = e.name
		else do return ext, fmt.aprintf("the descriptor of `%s` may only declare its effect", path)
	}
	if sink.error_count > 0 || ext.effect == "" do return ext, fmt.aprintf("the descriptor of `%s` is not one `effect … end` declaration", path)
	return ext, ""
}

// `load_text`, with native extensions: each descriptor is a module of the program, and each
// effect a root effect the runtime provides.
load_text_with_natives :: proc(path, text: string, json: bool, exts: []Native_Ext) -> ^Session {
	names := make([dynamic]string)
	for e in exts do append(&names, e.effect)
	return load_text_extra(path, text, json, names[:], exts)
}
