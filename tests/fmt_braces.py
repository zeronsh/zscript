# Odin's fmt reads `{` and `}` in a format string (write `{{` and `}}` for literal braces)
# whenever arguments follow; diag's format_msg uses fmt only then. A string literal in a
# formatting call that has a single brace and is followed by more arguments prints
# "%!(MISSING CLOSE BRACE)". This finds every such literal.
import glob, re, sys
CALL = re.compile(r'\b(fmt\.(?:tprintf|aprintf|sbprintf|eprintf|printf|bprintf)|diag\.(?:error|warning|with_help|with_note|with_label)|err|lerr)\(')
STR = re.compile(r'"((?:[^"\\]|\\.)*)"')
bad = 0
for path in sorted(glob.glob('zlang/**/*.odin', recursive=True)):
    src = open(path).read()
    for m in CALL.finditer(src):
        # walk the call's argument list to its closing parenthesis
        i, depth, lits = m.end(), 1, []
        while i < len(src) and depth > 0:
            ch = src[i]
            if ch == '"':
                s = STR.match(src, i)
                if not s:
                    break
                if depth == 1:
                    lits.append((s.group(1), s.end()))
                i = s.end()
                continue
            if ch == '`':
                j = src.find('`', i + 1)
                i = j + 1 if j > 0 else i + 1
                continue
            if ch == '(':
                depth += 1
            elif ch == ')':
                depth -= 1
            i += 1
        for text, end in lits:
            followed = src[end:end + 3].lstrip().startswith(',')
            t = text.replace('{{', '').replace('}}', '')
            if followed and ('{' in t or '}' in t):
                line = src[:m.start()].count('\n') + 1
                print(f"{path}:{line}: single brace in a format with arguments: {text[:80]}")
                bad += 1
sys.exit(1 if bad else 0)
