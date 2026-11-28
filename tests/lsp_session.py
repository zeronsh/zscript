#!/usr/bin/env python3
"""Drives `zl lsp` through a short session and checks the answers (spec §13.7)."""
import json, os, subprocess, sys

ZL = os.path.join(os.path.dirname(__file__), '..', 'bin', 'zl')
SRC = '''--- Doubles a number.
fn double(n)
    n * 2
end

fn main()
    x = double(21)
    print(x + "!")
end
'''

def frame(obj):
    body = json.dumps(obj).encode()
    return b'Content-Length: %d\r\n\r\n' % len(body) + body

def read_all(data):
    out = []
    while data:
        head, _, rest = data.partition(b'\r\n\r\n')
        n = int(head.split(b':')[1])
        out.append(json.loads(rest[:n]))
        data = rest[n:]
    return out

uri = 'file:///tmp/zl-lsp-test.zl'
msgs = [
    {'jsonrpc': '2.0', 'id': 1, 'method': 'initialize', 'params': {}},
    {'jsonrpc': '2.0', 'method': 'initialized', 'params': {}},
    {'jsonrpc': '2.0', 'method': 'textDocument/didOpen', 'params': {'textDocument': {'uri': uri, 'languageId': 'zlang', 'version': 1, 'text': SRC}}},
    {'jsonrpc': '2.0', 'id': 2, 'method': 'textDocument/hover', 'params': {'textDocument': {'uri': uri}, 'position': {'line': 6, 'character': 4}}},
    {'jsonrpc': '2.0', 'id': 3, 'method': 'textDocument/hover', 'params': {'textDocument': {'uri': uri}, 'position': {'line': 1, 'character': 4}}},
    {'jsonrpc': '2.0', 'id': 4, 'method': 'textDocument/definition', 'params': {'textDocument': {'uri': uri}, 'position': {'line': 6, 'character': 9}}},
    {'jsonrpc': '2.0', 'id': 5, 'method': 'textDocument/documentSymbol', 'params': {'textDocument': {'uri': uri}}},
    {'jsonrpc': '2.0', 'id': 6, 'method': 'shutdown'},
    {'jsonrpc': '2.0', 'method': 'exit'},
]
p = subprocess.run([ZL, 'lsp'], input=b''.join(frame(m) for m in msgs), capture_output=True, timeout=30)
replies = read_all(p.stdout)
by_id = {r['id']: r for r in replies if 'id' in r}
diags = [r for r in replies if r.get('method') == 'textDocument/publishDiagnostics']
checks = [
    ('initialize', by_id[1]['result']['capabilities']['hoverProvider'] is True),
    ('diagnostics', diags and diags[0]['params']['diagnostics'][0]['code'] == 'Z0305' and diags[0]['params']['diagnostics'][0]['range']['start']['line'] == 7),
    ('hover on x', 'Int' in by_id[2]['result']['contents']['value']),
    ('hover on fn name', 'fn double : (Int) -> Int' in by_id[3]['result']['contents']['value'] and 'Doubles' in by_id[3]['result']['contents']['value']),
    ('definition', by_id[4]['result']['range']['start']['line'] == 1),
    ('symbols', [s['name'] for s in by_id[5]['result']] == ['double', 'main']),
    ('shutdown', 'result' in by_id[6]),
]
bad = [name for name, ok in checks if not ok]
if bad:
    print('lsp session failed:', bad)
    print(json.dumps(replies, indent=1)[:3000])
    sys.exit(1)
print('lsp session ok')
