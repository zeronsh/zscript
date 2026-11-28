#!/usr/bin/env python3
"""The REPL's memory stays flat over many inputs (registers 165, 166): each input's session is
freed once its program is detached, and each input's function, dropped by the next input,
stops holding its generation (a removed function's slot is not a collection root). Before,
every input kept about 4.8 MB, then about 480 KB."""
import json
import subprocess
import sys

zl = sys.argv[1] if len(sys.argv) > 1 else "bin/zl"
p = subprocess.Popen([zl, "repl", "--json"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)


def ask(code):
    p.stdin.write(json.dumps(code) + "\n")
    p.stdin.flush()
    line = p.stdout.readline()
    if not line:
        sys.exit("the REPL exited")
    return json.loads(line)


def rss_kb():
    for line in open(f"/proc/{p.pid}/status"):
        if line.startswith("VmRSS"):
            return int(line.split()[1])


ask("fn twice(n: Int) -> Int\n    n * 2\nend")
for i in range(20):
    ask(f"twice({i})")
before = rss_kb()
for i in range(200):
    r = ask(f"twice({i})")
after = rss_kb()
p.kill()
if r.get("value") != "398":
    sys.exit(f"wrong answer: {r}")
print(f"resident {before} KB -> {after} KB over 200 inputs")
if after - before > 10 * 1024:
    sys.exit(f"memory grew by {after - before} KB over 200 inputs")
