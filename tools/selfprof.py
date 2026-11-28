#!/usr/bin/env python3
"""Flat profile from `ZL_PROF=out.txt zl ...` (zlang/cli/selfprof_linux.odin).

usage: tools/selfprof.py out.txt [bin/zl] [--top N]
The first line of the file is the executable's load address; each further line a sampled
instruction address. Symbols come from `nm -n` of the same binary.
"""
import bisect
import subprocess
import sys
from collections import Counter

args = [a for a in sys.argv[1:] if not a.startswith("--")]
top = 40
if "--top" in sys.argv:
    top = int(sys.argv[sys.argv.index("--top") + 1])
    args = [a for a in args if a != str(top)]
prof = args[0]
exe = args[1] if len(args) > 1 else "bin/zl"

raw = open(prof).read().splitlines()
base = int(raw[0], 16)
maps = []  # (lo, hi, path) of every mapping, from the "#" lines
for line in raw[1:]:
    if line.startswith("#"):
        f = line[1:].split()
        lo, hi = (int(x, 16) for x in f[0].split("-"))
        maps.append((lo, hi, f[5] if len(f) > 5 else "[anonymous]", int(f[2], 16)))
records = [[int(v, 16) for v in x.split(",")] for x in raw[1:] if x and not x.startswith("#")]
samples = [r[0] for r in records]
exe_path = maps[0][2] if maps else None
lib_syms = {}  # path -> (addrs, names), from the dynamic symbol table


def lib_symbol(path, off):
    if path not in lib_syms:
        out = subprocess.run(["nm", "-D", "-n", "--defined-only", path], capture_output=True, text=True).stdout
        pairs = [(int(p[0], 16), p[2]) for p in (l.split(" ", 2) for l in out.splitlines()) if len(p) == 3 and p[1] in "tTwWiI"]
        lib_syms[path] = ([a for a, _ in pairs], [n for _, n in pairs])
    addrs, names = lib_syms[path]
    i = bisect.bisect_right(addrs, off) - 1
    return names[i] if i >= 0 else "?"

syms = []
for line in subprocess.run(["nm", "-n", "--defined-only", exe], capture_output=True, text=True).stdout.splitlines():
    parts = line.split(" ", 2)
    if len(parts) == 3 and parts[1] in "tTwW":
        syms.append((int(parts[0], 16), parts[2]))
addrs = [a for a, _ in syms]

def name_of(s):
    m = next((m for m in maps if m[0] <= s < m[1]), None)
    if m is not None and m[2] != exe_path:
        return m[2].rsplit("/", 1)[-1] + ": " + (lib_symbol(m[2], s - m[0] + m[3]) if m[2].startswith("/") else "?")
    off = s - base
    i = bisect.bisect_right(addrs, off) - 1
    return syms[i][1] if i >= 0 else "?"


def in_exe(s):
    m = next((m for m in maps if m[0] <= s < m[1]), None)
    return m is not None and m[2] == exe_path


counts = Counter()
callers = Counter()  # samples outside the executable, by the first frame inside it
inclusive = Counter()  # every function on a sample's stack, once per sample
for r in records:
    if not in_exe(r[0]):
        caller = next((name_of(a) for a in r[1:] if a and in_exe(a)), "?")
        callers[name_of(r[0]).split(":")[0] + " <- " + caller] += 1
    seen = set()
    for a in r:
        if a and in_exe(a):
            n = name_of(a)
            if n not in seen:
                seen.add(n)
                inclusive[n] += 1
for s in samples:
    m = next((m for m in maps if m[0] <= s < m[1]), None)
    if m is not None and m[2] != exe_path:
        name = lib_symbol(m[2], s - m[0] + m[3]) if m[2].startswith("/") else "?"
        counts[m[2].rsplit("/", 1)[-1] + ": " + name] += 1
        continue
    off = s - base
    i = bisect.bisect_right(addrs, off) - 1
    counts[syms[i][1] if i >= 0 else "?"] += 1

total = len(samples) or 1
print(f"{len(samples)} samples ({len(samples) / 10:.1f} ms of CPU)")
for name, n in counts.most_common(top):
    print(f"{100 * n / total:6.2f}%  {n:6d}  {name}")

print("\nlibraries, by the first caller in zl:")
for name, n in callers.most_common(top // 2):
    print(f"{100 * n / total:6.2f}%  {n:6d}  {name}")
if "--inclusive" in sys.argv:
    print("\ninclusive (on the stack, frame pointers permitting):")
    for name, n in inclusive.most_common(top):
        print(f"{100 * n / total:6.2f}%  {n:6d}  {name}")
