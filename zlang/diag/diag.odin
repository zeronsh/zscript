// Package diag: diagnostics designed to be consumed by agents first and humans second.
//
// Every diagnostic has a stable code (never reused), a one-line message that states the
// problem, an optional `help` line that states the fix, and zero or more structured fixes
// (text edits) marked with how safe they are to apply automatically. The same data renders
// as human text or as JSON (`--json`), so agents never have to scrape prose.
package diag

import "core:fmt"
import "core:strings"

Span :: struct {
	lo, hi: u32, // byte offsets, half-open
}

span_join :: proc(a, b: Span) -> Span {
	return Span{min(a.lo, b.lo), max(a.hi, b.hi)}
}

Severity :: enum u8 {
	Error,
	Warning,
	Info,
	Hole, // typed-hole report: not an error, tells the author what fits here
}

Applicability :: enum u8 {
	Machine, // safe to apply without review
	Review,  // probably right, but a human/agent should look
}

Edit :: struct {
	span:    Span,
	replace: string,
}

Fix :: struct {
	title:         string,
	edits:         [dynamic]Edit,
	applicability: Applicability,
}

Label :: struct {
	span:    Span,
	message: string,
}

Diagnostic :: struct {
	code:     string,
	severity: Severity,
	message:  string,
	file:     int,
	span:     Span,
	labels:   [dynamic]Label,
	help:     string,
	notes:    [dynamic]string,
	fixes:    [dynamic]Fix,
	sticky:   bool, // about code the checker rewrote: kept when that code is inferred again
}

Source :: struct {
	path:        string,
	text:        string,
	line_starts: [dynamic]u32,
}

Sink :: struct {
	sources:     [dynamic]Source,
	diags:       [dynamic]Diagnostic,
	error_count: int,
	current:     int, // file index new diagnostics are attributed to
}

add_source :: proc(s: ^Sink, path, text: string) -> int {
	src := Source{path = path, text = text}
	append(&src.line_starts, 0)
	for i in 0 ..< len(text) {
		if text[i] == '\n' do append(&src.line_starts, u32(i + 1))
	}
	append(&s.sources, src)
	return len(s.sources) - 1
}

emit :: proc(s: ^Sink, sev: Severity, code: string, span: Span, message: string) -> ^Diagnostic {
	// the same diagnostic twice (a body checked in two roles) is reported once
	for i := len(s.diags) - 1; i >= max(0, len(s.diags) - 256); i -= 1 {
		d := &s.diags[i]
		if d.code == code && d.span == span && d.file == s.current && d.message == message {
			scratch := new(Diagnostic) // fixes and notes added to a duplicate go nowhere
			scratch^ = d^
			scratch.fixes = nil
			scratch.notes = nil
			scratch.labels = nil
			return scratch
		}
	}
	append(&s.diags, Diagnostic{code = code, severity = sev, message = message, file = s.current, span = span})
	if sev == .Error do s.error_count += 1
	return &s.diags[len(s.diags) - 1]
}

// Messages without arguments are used verbatim: they often contain literal `{...}` code
// samples, which a formatter would misread.
@(private)
format_msg :: proc(format: string, args: []any) -> string {
	if len(args) == 0 do return strings.clone(format)
	return fmt.aprintf(format, ..args)
}

error :: proc(s: ^Sink, code: string, span: Span, format: string, args: ..any) -> ^Diagnostic {
	return emit(s, .Error, code, span, format_msg(format, args))
}

warning :: proc(s: ^Sink, code: string, span: Span, format: string, args: ..any) -> ^Diagnostic {
	return emit(s, .Warning, code, span, format_msg(format, args))
}

with_help :: proc(d: ^Diagnostic, format: string, args: ..any) -> ^Diagnostic {
	d.help = format_msg(format, args)
	return d
}

with_note :: proc(d: ^Diagnostic, format: string, args: ..any) -> ^Diagnostic {
	append(&d.notes, format_msg(format, args))
	return d
}

with_label :: proc(d: ^Diagnostic, span: Span, format: string, args: ..any) -> ^Diagnostic {
	append(&d.labels, Label{span, format_msg(format, args)})
	return d
}

with_fix :: proc(d: ^Diagnostic, title: string, span: Span, replace: string, app := Applicability.Machine) -> ^Diagnostic {
	f := Fix{title = title, applicability = app}
	append(&f.edits, Edit{span, replace})
	append(&d.fixes, f)
	return d
}

Line_Col :: struct {
	line, col: int, // 1-based; col counts bytes
}

line_col :: proc(src: ^Source, off: u32) -> Line_Col {
	lo, hi := 0, len(src.line_starts) - 1
	for lo < hi {
		mid := (lo + hi + 1) / 2
		if src.line_starts[mid] <= off do lo = mid
		else do hi = mid - 1
	}
	return Line_Col{lo + 1, int(off - src.line_starts[lo]) + 1}
}

line_text :: proc(src: ^Source, line: int) -> string {
	start := int(src.line_starts[line - 1])
	end := len(src.text)
	if line < len(src.line_starts) do end = int(src.line_starts[line]) - 1
	if end < start do end = start
	t := src.text[start:end]
	return strings.trim_right(t, "\r")
}

severity_name :: proc(sev: Severity) -> string {
	switch sev {
	case .Error:   return "error"
	case .Warning: return "warning"
	case .Info:    return "info"
	case .Hole:    return "hole"
	}
	return "?"
}

// ---------------------------------------------------------------- human rendering

// Orders diagnostics by file and position, so output is deterministic and reads top-down.
sort_diags :: proc(s: ^Sink) {
	// insertion sort: stable, and diagnostic counts are small
	for i in 1 ..< len(s.diags) {
		j := i
		for j > 0 {
			a, b := &s.diags[j - 1], &s.diags[j]
			if a.file < b.file || (a.file == b.file && a.span.lo <= b.span.lo) do break
			s.diags[j - 1], s.diags[j] = s.diags[j], s.diags[j - 1]
			j -= 1
		}
	}
}

render_human :: proc(s: ^Sink, b: ^strings.Builder) {
	sort_diags(s)
	for &d in s.diags {
		src := &s.sources[d.file]
		lc := line_col(src, d.span.lo)
		fmt.sbprintf(b, "%s[%s]: %s\n", severity_name(d.severity), d.code, d.message)
		fmt.sbprintf(b, "  --> %s:%d:%d\n", src.path, lc.line, lc.col)
		text := line_text(src, lc.line)
		fmt.sbprintf(b, "%5d | %s\n", lc.line, text)
		// spans are unsigned: an inverted one (hi < lo) must not wrap to a huge width
		width := d.span.hi >= d.span.lo ? int(d.span.hi) - int(d.span.lo) : 1
		end_lc := line_col(src, max(d.span.hi, d.span.lo))
		if end_lc.line != lc.line do width = len(text) - (lc.col - 1)
		if width < 1 do width = 1
		strings.write_string(b, "      | ")
		for _ in 1 ..< lc.col do strings.write_byte(b, ' ')
		for _ in 0 ..< width do strings.write_byte(b, '^')
		strings.write_byte(b, '\n')
		for l in d.labels {
			llc := line_col(src, l.span.lo)
			fmt.sbprintf(b, "  note: %s:%d:%d: %s\n", src.path, llc.line, llc.col, l.message)
		}
		for n in d.notes do fmt.sbprintf(b, "  note: %s\n", n)
		if d.help != "" do fmt.sbprintf(b, "  help: %s\n", d.help)
		for f in d.fixes {
			fmt.sbprintf(b, "  fix:  %s", f.title)
			if len(f.edits) == 1 {
				fmt.sbprintf(b, "  (replace with `%s`)", f.edits[0].replace)
			}
			strings.write_byte(b, '\n')
		}
		fmt.sbprintf(b, "  explain: zl explain %s\n\n", d.code)
	}
	if s.error_count > 0 {
		fmt.sbprintf(b, "%d error(s)\n", s.error_count)
	}
}

// ---------------------------------------------------------------- JSON rendering

json_string :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for c in transmute([]u8)s {
		switch c {
		case '"':  strings.write_string(b, "\\\"")
		case '\\': strings.write_string(b, "\\\\")
		case '\n': strings.write_string(b, "\\n")
		case '\r': strings.write_string(b, "\\r")
		case '\t': strings.write_string(b, "\\t")
		case:
			if c < 0x20 {
				fmt.sbprintf(b, "\\u%04x", int(c))
			} else {
				strings.write_byte(b, c)
			}
		}
	}
	strings.write_byte(b, '"')
}

json_span :: proc(b: ^strings.Builder, src: ^Source, sp: Span) {
	lo := line_col(src, sp.lo)
	hi := line_col(src, sp.hi)
	fmt.sbprintf(b, `{{"start":{{"offset":%d,"line":%d,"col":%d}},"end":{{"offset":%d,"line":%d,"col":%d}}}}`,
		sp.lo, lo.line, lo.col, sp.hi, hi.line, hi.col)
}

render_json_diag :: proc(s: ^Sink, b: ^strings.Builder, d: ^Diagnostic) {
	src := &s.sources[d.file]
	strings.write_string(b, `{"code":`)
	json_string(b, d.code)
	strings.write_string(b, `,"severity":`)
	json_string(b, severity_name(d.severity))
	strings.write_string(b, `,"message":`)
	json_string(b, d.message)
	strings.write_string(b, `,"file":`)
	json_string(b, src.path)
	strings.write_string(b, `,"span":`)
	json_span(b, src, d.span)
	if d.help != "" {
		strings.write_string(b, `,"help":`)
		json_string(b, d.help)
	}
	if len(d.notes) > 0 {
		strings.write_string(b, `,"notes":[`)
		for n, i in d.notes {
			if i > 0 do strings.write_byte(b, ',')
			json_string(b, n)
		}
		strings.write_byte(b, ']')
	}
	if len(d.labels) > 0 {
		strings.write_string(b, `,"labels":[`)
		for l, i in d.labels {
			if i > 0 do strings.write_byte(b, ',')
			strings.write_string(b, `{"span":`)
			json_span(b, src, l.span)
			strings.write_string(b, `,"message":`)
			json_string(b, l.message)
			strings.write_byte(b, '}')
		}
		strings.write_byte(b, ']')
	}
	strings.write_string(b, `,"fixes":[`)
	for f, i in d.fixes {
		if i > 0 do strings.write_byte(b, ',')
		strings.write_string(b, `{"title":`)
		json_string(b, f.title)
		strings.write_string(b, `,"applicability":`)
		json_string(b, f.applicability == .Machine ? "machine" : "review")
		strings.write_string(b, `,"edits":[`)
		for e, j in f.edits {
			if j > 0 do strings.write_byte(b, ',')
			strings.write_string(b, `{"span":`)
			json_span(b, src, e.span)
			strings.write_string(b, `,"replace":`)
			json_string(b, e.replace)
			strings.write_byte(b, '}')
		}
		strings.write_string(b, "]}")
	}
	strings.write_string(b, `],"explain":`)
	json_string(b, fmt.tprintf("zl explain %s", d.code))
	strings.write_byte(b, '}')
}

render_json :: proc(s: ^Sink, b: ^strings.Builder) {
	sort_diags(s)
	strings.write_string(b, `{"diagnostics":[`)
	for &d, i in s.diags {
		if i > 0 do strings.write_byte(b, ',')
		render_json_diag(s, b, &d)
	}
	fmt.sbprintf(b, `],"errors":%d}`, s.error_count)
	strings.write_byte(b, '\n')
}

// Optimal-string-alignment distance (Levenshtein + adjacent transpositions), used for
// "did you mean" suggestions: `lable` → `label` is one edit.
edit_distance :: proc(a, b: string) -> int {
	if len(a) == 0 do return len(b)
	if len(b) == 0 do return len(a)
	w := len(b) + 1
	d := make([]int, (len(a) + 1) * w, context.temp_allocator)
	for i in 0 ..= len(a) do d[i * w] = i
	for j in 0 ..= len(b) do d[j] = j
	for i in 1 ..= len(a) {
		for j in 1 ..= len(b) {
			cost := a[i - 1] == b[j - 1] ? 0 : 1
			v := min(d[(i - 1) * w + j] + 1, d[i * w + j - 1] + 1, d[(i - 1) * w + j - 1] + cost)
			if i > 1 && j > 1 && a[i - 1] == b[j - 2] && a[i - 2] == b[j - 1] {
				v = min(v, d[(i - 2) * w + j - 2] + 1)
			}
			d[i * w + j] = v
		}
	}
	return d[len(a) * w + len(b)]
}

// Best "did you mean" candidate, or "" if none is close enough.
suggest :: proc(name: string, candidates: []string) -> string {
	limit := len(name) <= 3 ? 1 : (len(name) <= 6 ? 2 : 3)
	best := ""
	best_d := limit + 1
	for c in candidates {
		if c == name do continue
		dist := edit_distance(name, c)
		if dist < best_d || (dist == best_d && best != "" && c < best) {
			best_d = dist
			best = c
		}
	}
	return best_d <= limit ? best : ""
}
