#!/usr/bin/env python3
"""A language server's memory stays flat while a document is edited (register 165): each
re-check replaces the document's session, and the old one is freed whole. Before, every edit
of a 5,000-line file kept about 12 MB."""
import json
import subprocess
import sys

zl = sys.argv[1] if len(sys.argv) > 1 else "bin/zl"
parts = []
for i in range(100):
    parts.append(f"""type Item{i}
    id: Int
    name: String
end

fn total{i}(items: List<Item{i}>, bonus)
    base = items.map(it => it.id * 2).sum()
    names = items.filter(it => it.name.len() > 0).map(it => it.name.upper())
    "{{base + bonus}} {{names.len()}}"
end
""")
parts.append('fn main()\n    print(total0([{ id: 1, name: "a" }], 3))\nend\n')
text = "\n".join(parts)

p = subprocess.Popen([zl, "lsp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)


def send(msg):
    b = json.dumps(msg).encode()
    p.stdin.write(b"Content-Length: %d\r\n\r\n" % len(b) + b)
    p.stdin.flush()


def read():
    hdr = b""
    while not hdr.endswith(b"\r\n\r\n"):
        c = p.stdout.read(1)
        if not c:
            sys.exit("the server exited")
        hdr += c
    n = int([l for l in hdr.split(b"\r\n") if l.lower().startswith(b"content-length")][0].split(b":")[1])
    return json.loads(p.stdout.read(n))


def rss_kb():
    for line in open(f"/proc/{p.pid}/status"):
        if line.startswith("VmRSS"):
            return int(line.split()[1])


uri = "file:///tmp/lsp_memory.zl"
send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}})
read()
send({"jsonrpc": "2.0", "method": "textDocument/didOpen", "params": {"textDocument": {"uri": uri, "languageId": "zlang", "version": 1, "text": text}}})
read()
for v in range(2, 6):  # settle: the first checks size the allocator's pools
    send({"jsonrpc": "2.0", "method": "textDocument/didChange", "params": {"textDocument": {"uri": uri, "version": v}, "contentChanges": [{"text": text + "\n" * (v % 2)}]}})
    read()
before = rss_kb()
for v in range(6, 36):
    send({"jsonrpc": "2.0", "method": "textDocument/didChange", "params": {"textDocument": {"uri": uri, "version": v}, "contentChanges": [{"text": text + "\n" * (v % 2)}]}})
    read()
after = rss_kb()
p.kill()
grew = after - before
print(f"resident {before} KB -> {after} KB over 30 edits")
if grew > 20 * 1024:
    sys.exit(f"memory grew by {grew} KB over 30 edits")
