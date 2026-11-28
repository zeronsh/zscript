package main

import "../check"
import "../diag"
import "../driver"
import "../syntax"
import "core:bufio"
import "core:encoding/json"
import "core:fmt"
import "core:io"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

// `zl lsp`: the Language Server Protocol over stdio (spec §13.7) for editors and agents.
// Full-document sync; diagnostics are published on every change, with codes and the same
// messages as `zl check`; hover shows the type of the innermost expression (or a
// declaration's signature and doc); go-to-definition jumps to top-level declarations;
// document symbols list them. Positions are converted to the protocol's UTF-16 columns.

@(private)
Lsp :: struct {
	docs:     map[string]string,          // uri → text
	sessions: map[string]^driver.Session, // uri → the last check
	out:      io.Writer,
}

cmd_lsp :: proc() -> int {
	r: bufio.Reader
	bufio.reader_init(&r, os.to_stream(os.stdin), 1 << 16)
	ls := Lsp{out = os.to_stream(os.stdout)}
	for {
		// headers, then a blank line, then exactly Content-Length bytes
		length := -1
		for {
			line, err := bufio.reader_read_string(&r, '\n', context.temp_allocator)
			if err != nil do return 0
			line = strings.trim_right(line, "\r\n")
			if line == "" do break
			if strings.has_prefix(strings.to_lower(line, context.temp_allocator), "content-length:") {
				n, _ := strconv.parse_int(strings.trim_space(line[len("content-length:"):]))
				length = n
			}
		}
		if length < 0 do continue
		body := make([]u8, length, context.temp_allocator)
		if _, err := io.read_full(bufio.reader_to_stream(&r), body); err != nil do return 0
		if !lsp_handle(&ls, string(body)) do return 0
		free_all(context.temp_allocator)
	}
}

@(private)
lsp_send :: proc(ls: ^Lsp, payload: string) {
	fmt.wprintf(ls.out, "Content-Length: %d\r\n\r\n%s", len(payload), payload)
}

@(private)
lsp_reply :: proc(ls: ^Lsp, id: json.Value, result: string) {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"jsonrpc":"2.0","id":`)
	write_id(&b, id)
	fmt.sbprintf(&b, `,"result":%s}`, result)
	lsp_send(ls, strings.to_string(b))
}

// Returns false on `exit`.
@(private)
lsp_handle :: proc(ls: ^Lsp, body: string) -> bool {
	val, err := json.parse_string(body, .JSON, true, context.temp_allocator)
	if err != .None do return true
	msg, ok := val.(json.Object)
	if !ok do return true
	id, has_id := msg["id"]
	method := get_str(msg, "method")
	params: json.Object
	if p, hp := msg["params"]; hp do params, _ = p.(json.Object)
	switch method {
	case "initialize":
		lsp_reply(ls, id, fmt.tprintf(`{{"capabilities":{{"textDocumentSync":1,"hoverProvider":true,"definitionProvider":true,"documentSymbolProvider":true}},"serverInfo":{{"name":"zl","version":%q}}}}`, VERSION))
	case "initialized", "$/cancelRequest", "workspace/didChangeConfiguration":
	case "shutdown":
		lsp_reply(ls, id, "null")
	case "exit":
		return false
	case "textDocument/didOpen":
		td, _ := params["textDocument"].(json.Object)
		uri := get_str(td, "uri")
		lsp_set_text(ls, uri, get_str(td, "text"))
		lsp_check(ls, uri)
	case "textDocument/didChange":
		td, _ := params["textDocument"].(json.Object)
		uri := get_str(td, "uri")
		if changes, isa := params["contentChanges"].(json.Array); isa && len(changes) > 0 {
			if last, iso := changes[len(changes) - 1].(json.Object); iso {
				lsp_set_text(ls, uri, get_str(last, "text"))
				lsp_check(ls, uri)
			}
		}
	case "textDocument/didSave":
	case "textDocument/didClose":
		td, _ := params["textDocument"].(json.Object)
		uri := get_str(td, "uri")
		if old, had := ls.sessions[uri]; had {
			driver.free_session(old)
			delete_key(&ls.sessions, uri)
		}
		if key, text, had := lsp_doc(ls, uri); had {
			delete_key(&ls.docs, uri)
			delete(text)
			delete(key)
		}
	case "textDocument/hover":
		lsp_reply(ls, id, lsp_hover(ls, params))
	case "textDocument/definition":
		lsp_reply(ls, id, lsp_definition(ls, params))
	case "textDocument/documentSymbol":
		lsp_reply(ls, id, lsp_symbols(ls, params))
	case:
		if has_id {
			b := strings.builder_make(context.temp_allocator)
			strings.write_string(&b, `{"jsonrpc":"2.0","id":`)
			write_id(&b, id)
			fmt.sbprintf(&b, `,"error":{{"code":-32601,"message":"method not found: %s"}}}}`, method)
			lsp_send(ls, strings.to_string(b))
		}
	}
	return true
}

// A document's stored key (owned by the server) and text.
@(private)
lsp_doc :: proc(ls: ^Lsp, uri: string) -> (key: string, text: string, ok: bool) {
	for k, t in ls.docs do if k == uri do return k, t, true
	return "", "", false
}

// Replaces a document's text; the key is cloned once, when the document opens, and the old
// text is freed (the session that read it is replaced right after, by lsp_check).
@(private)
lsp_set_text :: proc(ls: ^Lsp, uri: string, text: string) {
	key, old, had := lsp_doc(ls, uri)
	if !had do key = strings.clone(uri)
	ls.docs[key] = strings.clone(text)
	if had do delete(old)
}

@(private)
uri_path :: proc(uri: string) -> string {
	return strings.has_prefix(uri, "file://") ? uri[len("file://"):] : uri
}

// Checks a document and publishes its diagnostics.
@(private)
lsp_check :: proc(ls: ^Lsp, uri: string) {
	s := driver.load_text(uri_path(uri), ls.docs[uri], true, nil)
	// the previous check of this document goes, whole (register 165): nothing compiled from
	// it runs, and requests only ever read the latest
	if old, had := ls.sessions[uri]; had do driver.free_session(old)
	key, _, _ := lsp_doc(ls, uri)
	ls.sessions[key] = s
	src := &s.sink.sources[s.user]
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":`)
	diag.json_string(&b, uri)
	strings.write_string(&b, `,"diagnostics":[`)
	first := true
	for d in s.sink.diags {
		if d.file != s.user do continue
		if !first do strings.write_byte(&b, ',')
		first = false
		strings.write_string(&b, `{"range":`)
		write_range(&b, src, d.span)
		sev := 1
		#partial switch d.severity {
		case .Warning: sev = 2
		case .Hole:    sev = 3
		}
		fmt.sbprintf(&b, `,"severity":%d,"source":"zl","code":`, sev)
		diag.json_string(&b, d.code)
		strings.write_string(&b, `,"message":`)
		msg := d.message
		if d.help != "" do msg = fmt.tprintf("%s\nhelp: %s", d.message, d.help)
		diag.json_string(&b, msg)
		strings.write_byte(&b, '}')
	}
	strings.write_string(&b, "]}}")
	lsp_send(ls, strings.to_string(b))
}

// LSP positions: 0-based line, UTF-16 column.
@(private)
write_pos :: proc(b: ^strings.Builder, src: ^diag.Source, off: u32) {
	line := 0
	for i := len(src.line_starts) - 1; i >= 0; i -= 1 {
		if src.line_starts[i] <= off {
			line = i
			break
		}
	}
	start := int(src.line_starts[line])
	col := 0
	for r in src.text[start:min(int(off), len(src.text))] do col += r > 0xFFFF ? 2 : 1
	fmt.sbprintf(b, `{{"line":%d,"character":%d}}`, line, col)
}

@(private)
write_range :: proc(b: ^strings.Builder, src: ^diag.Source, sp: diag.Span) {
	strings.write_string(b, `{"start":`)
	write_pos(b, src, sp.lo)
	strings.write_string(b, `,"end":`)
	write_pos(b, src, max(sp.hi, sp.lo))
	strings.write_byte(b, '}')
}

// The byte offset of an LSP position in a document.
@(private)
pos_offset :: proc(src: ^diag.Source, params: json.Object) -> (u32, bool) {
	pos, ok := params["position"].(json.Object)
	if !ok do return 0, false
	line, _ := get_int(pos, "line")
	ch, _ := get_int(pos, "character")
	if line < 0 || int(line) >= len(src.line_starts) do return 0, false
	off := int(src.line_starts[line])
	units := 0
	for off < len(src.text) && units < int(ch) {
		r, w := utf8.decode_rune_in_string(src.text[off:])
		if r == '\n' do break
		units += r > 0xFFFF ? 2 : 1
		off += w
	}
	return u32(off), true
}

@(private)
doc_session :: proc(ls: ^Lsp, params: json.Object) -> (^driver.Session, string) {
	td, _ := params["textDocument"].(json.Object)
	uri := get_str(td, "uri")
	s, ok := ls.sessions[uri]
	if !ok {
		if _, open := ls.docs[uri]; !open do return nil, uri
		lsp_check(ls, uri)
		s = ls.sessions[uri]
	}
	return s, uri
}

@(private)
lsp_hover :: proc(ls: ^Lsp, params: json.Object) -> string {
	s, _ := doc_session(ls, params)
	if s == nil do return "null"
	src := &s.sink.sources[s.user]
	off, ok := pos_offset(src, params)
	if !ok do return "null"
	a, found := type_at(s, off)
	if !found do return "null"
	// a bare block under the cursor is the space between statements, not something to show
	if a.kind == "expression" {
		best: Found
		for item in s.user_module.items do if fd, isf := item.(^syntax.Fn_Decl); isf do find_expr(fd.body, off, &best)
		if best.e != nil && best.e.span == a.span {
			if _, isblk := best.e.v.(syntax.Block_E); isblk do return "null"
		}
	}
	head := a.is_fn ? "fn " : ""
	text := fmt.tprintf("```zlang\n%s%s : %s\n```", head, a.text, a.type_s)
	if a.here != "" do text = fmt.tprintf("%s\nhere: `%s`", text, a.here)
	if a.doc != "" do text = fmt.tprintf("%s\n\n%s", text, a.doc)
	return hover_json(text)
}

@(private)
hover_json :: proc(markdown: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"contents":{"kind":"markdown","value":`)
	diag.json_string(&b, markdown)
	strings.write_string(&b, "}}")
	return strings.to_string(b)
}

@(private)
lsp_definition :: proc(ls: ^Lsp, params: json.Object) -> string {
	s, uri := doc_session(ls, params)
	if s == nil do return "null"
	src := &s.sink.sources[s.user]
	off, ok := pos_offset(src, params)
	if !ok do return "null"
	best: Found
	for item in s.user_module.items {
		#partial switch it in item {
		case ^syntax.Fn_Decl:   find_expr(it.body, off, &best)
		case ^syntax.Let_S:     find_expr(it.value, off, &best)
		case ^syntax.Test_Decl: find_expr(it.body, off, &best)
		}
	}
	if best.e == nil do return "null"
	id, isid := best.e.v.(syntax.Ident_E)
	if !isid do return "null"
	target: diag.Span
	file := -1
	#partial switch id.res {
	case .Global_Fn:
		if g, okg := s.checker.globals[id.key != "" ? id.key : id.name]; okg && g.fn_decl != nil {
			target, file = g.fn_decl.name_span, g.file
		}
	case .Global_Val:
		if g, okg := s.checker.globals[id.key != "" ? id.key : id.name]; okg && g.val != nil {
			target, file = g.val.name_span, g.file
		}
	case .Ctor:
		if ci, okc := s.checker.ctors[id.name]; okc {
			if ti, okt := s.checker.types[ci.type_name]; okt && ti.decl != nil {
				target = ti.decl.span
				for mi in s.modules do for item in mi.items do if td, ist := item.(^syntax.Type_Decl); ist && td == ti.decl do file = mi.file
			}
		}
	}
	if file < 0 do return "null"
	tsrc := &s.sink.sources[file]
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"uri":`)
	if file == s.user do diag.json_string(&b, uri)
	else do diag.json_string(&b, fmt.tprintf("file://%s", tsrc.path))
	strings.write_string(&b, `,"range":`)
	write_range(&b, tsrc, target)
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

@(private)
lsp_symbols :: proc(ls: ^Lsp, params: json.Object) -> string {
	s, _ := doc_session(ls, params)
	if s == nil do return "[]"
	src := &s.sink.sources[s.user]
	b := strings.builder_make(context.temp_allocator)
	strings.write_byte(&b, '[')
	first := true
	add :: proc(b: ^strings.Builder, first: ^bool, src: ^diag.Source, name: string, kind: int, whole, sel: diag.Span) {
		if !first^ do strings.write_byte(b, ',')
		first^ = false
		strings.write_string(b, `{"name":`)
		diag.json_string(b, name)
		fmt.sbprintf(b, `,"kind":%d,"range":`, kind)
		write_range(b, src, whole)
		strings.write_string(b, `,"selectionRange":`)
		write_range(b, src, sel)
		strings.write_byte(b, '}')
	}
	for item in s.user_module.items {
		#partial switch it in item {
		case ^syntax.Fn_Decl:
			if strings.has_prefix(it.name, "$") do continue
			name := it.owner != "" ? fmt.tprintf("%s.%s", it.owner, it.name) : it.name
			add(&b, &first, src, name, it.owner != "" ? 6 : 12, it.span, it.name_span) // Method / Function
		case ^syntax.Type_Decl:
			add(&b, &first, src, it.name, len(it.sigs) > 0 ? 11 : (it.is_record ? 23 : 10), it.span, it.span) // Interface / Struct / Enum
		case ^syntax.Effect_Decl:
			add(&b, &first, src, it.name, 11, it.span, it.span)
		case ^syntax.Handler_Decl:
			add(&b, &first, src, it.name, 5, it.span, it.span) // Class
		case ^syntax.Let_S:
			add(&b, &first, src, it.name, 14, it.span, it.name_span) // Constant
		}
	}
	strings.write_byte(&b, ']')
	return strings.to_string(b)
}
