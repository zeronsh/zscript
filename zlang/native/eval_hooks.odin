package native

// `Eval` (spec §20.4) needs the compiler, which the engines don't link; whoever has it (the
// driver, for `zl` and `libzl`) installs these. Modules are numbered; ids are never reused.

Eval_Compile :: #type proc(source, name: string) -> (id: int, diagnostics: string)
// The JSON result, or a failure kind (1 no such function, 2 bad arguments, 3 failed) and text.
Eval_Call :: #type proc(id: int, fn_name: string, args_json: string) -> (result_json: string, failure: int, msg: string)
Eval_Close :: #type proc(id: int)

eval_compile: Eval_Compile
eval_call: Eval_Call
eval_close: Eval_Close
