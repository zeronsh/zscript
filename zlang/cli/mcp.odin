package main

import "../diag"
import "core:bufio"
import "core:encoding/json"
import "core:fmt"
import "core:io"
import "core:os"
import "core:strings"

// `zl mcp`: the toolchain as a Model Context Protocol server (JSON-RPC 2.0 over stdio, one
// message per line). Agents call the compiler directly (spec §13.7). Every tool delegates
// to the matching `zl … --json` command, so results are byte-identical to the CLI's.

MCP_PROTOCOL :: "2025-06-18"

Tool :: struct {
	name, description, schema: string,
}

TOOLS := []Tool {
	{"zl_check", "Type-check Zlang code. Returns JSON diagnostics: stable code, message, help, structured fixes (text edits; 'machine' fixes are safe to apply), and typed-hole reports.", `{"type":"object","properties":{"path":{"type":"string","description":"a .zl file"},"source":{"type":"string","description":"Zlang source, used instead of path"}}}`},
	{"zl_sig", "Inferred signatures (including effects = exact authority) and doc comments of every declaration.", `{"type":"object","properties":{"path":{"type":"string"},"source":{"type":"string"}}}`},
	{"zl_run", "Type-check and run fn main(). Returns output, steps and any defect. fuel bounds execution; allow lists the root effects granted (e.g. Console).", `{"type":"object","properties":{"path":{"type":"string"},"source":{"type":"string"},"fuel":{"type":"integer"},"allow":{"type":"string","description":"comma-separated, e.g. Console,Async"}}}`},
	{"zl_test", "Run test(\"…\") do … end blocks; per-test pass/fail, output and defect.", `{"type":"object","properties":{"path":{"type":"string"},"source":{"type":"string"}}}`},
	{"zl_type", "What is at line:col (1-based): a declaration's name gives its signature (as zl_sig), a binding's name the type it binds, a reference to a declaration that declaration's signature (its own effects, the authority a call needs) plus `here`, its instance at this use when generic; otherwise the innermost expression's type. `errors` > 0: the file has errors and the type is from the part that parsed.", `{"type":"object","properties":{"path":{"type":"string"},"source":{"type":"string"},"line":{"type":"integer"},"col":{"type":"integer"}},"required":["line","col"]}`},
	{"zl_fmt", "Canonical layout of the code (the one accepted form).", `{"type":"object","properties":{"path":{"type":"string"},"source":{"type":"string"}}}`},
	{"zl_fix", "Apply every machine-safe fix and format: a draft in another language's style (Python, TypeScript, JavaScript, Go, Rust) becomes idiomatic Zlang. Returns the fixed source, how many fixes applied, and the diagnostics that remain (review fixes and real errors). With `path`, the file is rewritten.", `{"type":"object","properties":{"path":{"type":"string"},"source":{"type":"string"}}}`},
	{"zl_diff", "Signature and authority (effects gained/lost) changes between two versions.", `{"type":"object","properties":{"old_source":{"type":"string"},"new_source":{"type":"string"},"old_path":{"type":"string"},"new_path":{"type":"string"}}}`},
	{"zl_explain", "Explanation and idiomatic fix for a diagnostic code such as Z0307.", `{"type":"object","properties":{"code":{"type":"string"}},"required":["code"]}`},
	{"zl_idioms", "The canonical Zlang style guide: the one idiomatic way to write each construct. Read this before writing Zlang.", `{"type":"object","properties":{}}`},
}

cmd_mcp :: proc() -> int {
	r: bufio.Reader
	bufio.reader_init(&r, os.to_stream(os.stdin), 1 << 16)
	for {
		line, err := bufio.reader_read_string(&r, '\n', context.temp_allocator)
		if err != nil && len(line) == 0 do break
		line = strings.trim_space(line)
		if line == "" do continue
		handle_message(line)
		free_all(context.temp_allocator)
		if err == io.Error.EOF do break
	}
	return 0
}

@(private)
reply :: proc(id: json.Value, result: string) {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"jsonrpc":"2.0","id":`)
	write_id(&b, id)
	fmt.sbprintf(&b, `,"result":%s}`, result)
	strings.write_byte(&b, '\n')
	os.write_string(os.stdout, strings.to_string(b))
}

@(private)
reply_error :: proc(id: json.Value, code: int, msg: string) {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"jsonrpc":"2.0","id":`)
	write_id(&b, id)
	fmt.sbprintf(&b, `,"error":{{"code":%d,"message":`, code)
	diag.json_string(&b, msg)
	strings.write_string(&b, "}}\n")
	os.write_string(os.stdout, strings.to_string(b))
}

@(private)
write_id :: proc(b: ^strings.Builder, id: json.Value) {
	#partial switch v in id {
	case json.Integer: fmt.sbprintf(b, "%d", v)
	case json.Float:   fmt.sbprintf(b, "%d", i64(v))
	case json.String:  diag.json_string(b, string(v))
	case:              strings.write_string(b, "null")
	}
}

@(private)
get_str :: proc(o: json.Object, key: string) -> string {
	if v, ok := o[key]; ok {
		if s, iss := v.(json.String); iss do return string(s)
	}
	return ""
}

@(private)
get_int :: proc(o: json.Object, key: string) -> (i64, bool) {
	if v, ok := o[key]; ok {
		#partial switch x in v {
		case json.Integer: return x, true
		case json.Float:   return i64(x), true
		}
	}
	return 0, false
}

@(private)
handle_message :: proc(line: string) {
	val, err := json.parse_string(line, .JSON, true, context.temp_allocator)
	if err != .None {
		reply_error(nil, -32700, "parse error")
		return
	}
	msg, ok := val.(json.Object)
	if !ok do return
	id, has_id := msg["id"]
	method := get_str(msg, "method")
	params: json.Object
	if p, hp := msg["params"]; hp do params, _ = p.(json.Object)
	switch method {
	case "initialize":
		reply(id, fmt.tprintf(`{{"protocolVersion":%q,"capabilities":{{"tools":{{}}}},"serverInfo":{{"name":"zl","version":%q}},"instructions":"Zlang toolchain. Call zl_idioms first, then write code, then zl_check; apply 'machine' fixes (zl_fix applies them all at once, also to a draft in another language's style); use ? holes to ask what fits."}}`, MCP_PROTOCOL, VERSION))
	case "notifications/initialized", "notifications/cancelled":
		// notifications: no reply
	case "ping":
		reply(id, "{}")
	case "tools/list":
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, `{"tools":[`)
		for t, i in TOOLS {
			if i > 0 do strings.write_byte(&b, ',')
			strings.write_string(&b, `{"name":`)
			diag.json_string(&b, t.name)
			strings.write_string(&b, `,"description":`)
			diag.json_string(&b, t.description)
			fmt.sbprintf(&b, `,"inputSchema":%s}}`, t.schema)
		}
		strings.write_string(&b, "]}")
		reply(id, strings.to_string(b))
	case "tools/call":
		name := get_str(params, "name")
		args: json.Object
		if a, ha := params["arguments"]; ha do args, _ = a.(json.Object)
		text, is_error := call_tool(name, args)
		// the inline sources written for this call are not needed any more
		for t in mcp_temps do os.remove(t)
		clear(&mcp_temps)
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, `{"content":[{"type":"text","text":`)
		diag.json_string(&b, text)
		fmt.sbprintf(&b, `}],"isError":%v}`, is_error)
		reply(id, strings.to_string(b))
	case:
		if has_id do reply_error(id, -32601, fmt.tprintf("method not found: %s", method))
	}
}

@(private)
mcp_temps: [dynamic]string

// Writes inline source to a temp file when given; returns the path to use.
@(private)
source_path :: proc(args: json.Object, key_src := "source", key_path := "path", tag := "src") -> (string, bool) {
	if src := get_str(args, key_src); src != "" {
		path := fmt.tprintf("%s/zl-mcp-%d-%s.zl", os.get_env("TMPDIR", context.temp_allocator) != "" ? os.get_env("TMPDIR", context.temp_allocator) : "/tmp", os.get_pid(), tag)
		if os.write_entire_file(path, transmute([]u8)src) != nil do return "", false
		append(&mcp_temps, strings.clone(path))
		return path, true
	}
	if p := get_str(args, key_path); p != "" do return p, true
	return "", false
}

@(private)
run_self :: proc(argv: []string) -> (string, int) {
	cmd := make([dynamic]string, context.temp_allocator)
	append(&cmd, os.args[0])
	for a in argv do append(&cmd, a)
	state, out, errb, err := os.process_exec(os.Process_Desc{command = cmd[:]}, context.temp_allocator)
	if err != nil do return fmt.tprintf("failed to run zl: %v", err), 1
	text := string(out)
	if len(errb) > 0 && len(out) == 0 do text = string(errb)
	return text, state.exit_code
}

@(private)
call_tool :: proc(name: string, args: json.Object) -> (string, bool) {
	switch name {
	case "zl_idioms":
		return IDIOMS, false
	case "zl_explain":
		out, code := run_self({"explain", get_str(args, "code")})
		return out, code != 0
	case "zl_check", "zl_sig", "zl_test", "zl_fmt":
		path, ok := source_path(args)
		if !ok do return "provide `path` or `source`", true
		sub := name[3:]
		if sub == "fmt" {
			out, code := run_self({"fmt", path, "--stdout"})
			return out, code != 0
		}
		out, code := run_self({sub, path, "--json"})
		return out, code == 2
	case "zl_fix":
		path, ok := source_path(args)
		if !ok do return "provide `path` or `source`", true
		summary, _ := run_self({"fix", path, "--json"})
		fixed, err := os.read_entire_file(path, context.temp_allocator)
		if err != nil do return fmt.tprintf("cannot read `%s` after fixing", path), true
		remaining, code := run_self({"check", path, "--json"})
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, `{"source":`)
		diag.json_string(&b, string(fixed))
		fmt.sbprintf(&b, `,"summary":%s,"check":%s}`, strings.trim_space(summary), strings.trim_space(remaining))
		return strings.to_string(b), code == 2
	case "zl_run":
		path, ok := source_path(args)
		if !ok do return "provide `path` or `source`", true
		argv := make([dynamic]string, context.temp_allocator)
		append(&argv, "run", path, "--json")
		if fuel, has := get_int(args, "fuel"); has do append(&argv, "--fuel", fmt.tprintf("%d", fuel))
		else do append(&argv, "--fuel", "100000000")
		if allow := get_str(args, "allow"); allow != "" do append(&argv, "--allow", allow)
		out, code := run_self(argv[:])
		return out, code == 2
	case "zl_type":
		path, ok := source_path(args)
		if !ok do return "provide `path` or `source`", true
		line, _ := get_int(args, "line")
		col, _ := get_int(args, "col")
		out, code := run_self({"type", fmt.tprintf("%s:%d:%d", path, line, col), "--json"})
		return out, code == 2
	case "zl_diff":
		oldp, ok1 := source_path(args, "old_source", "old_path", "old")
		newp, ok2 := source_path(args, "new_source", "new_path", "new")
		if !ok1 || !ok2 do return "provide old_source/new_source or old_path/new_path", true
		out, code := run_self({"diff", oldp, newp, "--json"})
		return out, code == 2
	}
	return fmt.tprintf("unknown tool `%s`", name), true
}
