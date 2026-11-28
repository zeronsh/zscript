package zvm

import "base:runtime"

// The builtins by code, in the order of `BUILTINS` (compile.odin), which only grows: a program
// maps its builtin table (names, as images carry them) to codes once, and calls dispatch on the
// code (register 169).
Builtin :: enum u8 {
	show,
	compare,
	panic,
	assert,
	list_len,
	list_get,
	list_set,
	list_push,
	list_slice,
	str_len,
	str_slice,
	str_split,
	str_join,
	str_contains,
	str_chars,
	str_trim,
	str_to_upper,
	str_to_lower,
	to_float,
	to_int,
	sqrt,
	floor,
	ref_new,
	ref_get,
	ref_set,
	str_index_of,
	str_replace,
	str_starts_with,
	str_ends_with,
	str_to_int,
	str_to_float,
	cleanup_push,
	str_codes,
	str_from_codes,
	parallel_map,
	resource_close,
	format_value,
	float_op,
	float_op2,
	int_op,
	int_op2,
	int_to_string,
	int_parse,
	json_decode_as,
	args_parse,
	regex_validate,
	regex_find_all,
	regex_replace,
	regex_split,
	pretty_value,
	json_parse,
	json_encode,
	json_quote,
	json_num,
	digest,
	hmac_digest,
	ct_equal,
	url_encode,
	url_decode,
	url_parse,
	csv_parse,
	bytes_len,
	bytes_get,
	bytes_slice,
	bytes_index,
	repl_cell,
	bytes_of_list,
	bytes_to_list,
	utf8_valid,
	bytes_hex,
	bytes_unhex,
	base64_enc,
	base64_dec,
	bytes_read_int,
	int_to_bytes,
	bytes_read_f64,
	f64_to_bytes,
	list_sort,
	list_sort_by_keys,
	str_words,
	regex_matches,
	tz_offset,
	hpack_huff_decode,
	hpack_huff_encode,
	cont_finalize,
	ref_swap,
	cont_escaped,
	map_get,
	map_set,
	path_windows,
	list_empty_cap,
}

@(private = "file")
builtin_by_name: map[string]Builtin

builtin_of :: proc(name: string) -> (Builtin, bool) {
	if builtin_by_name == nil {
		assert(len(BUILTINS) == len(Builtin), "BUILTINS (compile.odin) and the Builtin enum must list the same names")
		builtin_by_name = make(map[string]Builtin, len(BUILTINS), runtime.heap_allocator())
		for n, i in BUILTINS do builtin_by_name[n] = Builtin(i)
	}
	b, ok := builtin_by_name[name]
	return b, ok
}
