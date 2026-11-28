#!/usr/bin/env python3
"""Flat profile from `ZL_PROF=out.txt zl ...` (zlang/cli/selfprof_linux.odin).

usage: tools/selfprof.py out.txt [more.txt ...] [--exe bin/zl] [--top N] [--inclusive]
Each file starts with the executable's load address, then its mappings ("#" lines), then one
sample per line: the interrupted address, the word at the stack pointer, the frame-pointer
chain. Several files (runs) are added up, each with its own load address. Symbols come from
`nm -n` of the binary, and of shared libraries for samples inside them.
"""
import bisect
import subprocess
import sys
from collections import Counter

argv = sys.argv[1:]
opts = {"--exe": "bin/zl", "--top": "40"}
files = []
i = 0
while i < len(argv):
    if argv[i] in opts:
        opts[argv[i]] = argv[i + 1]
        i += 2
    elif argv[i].startswith("--"):
        opts[argv[i]] = True
        i += 1
    else:
        files.append(argv[i])
        i += 1
exe, top = opts["--exe"], int(opts["--top"])

syms = []
for line in subprocess.run(["nm", "-n", "--defined-only", exe], capture_output=True, text=True).stdout.splitlines():
    parts = line.split(" ", 2)
    if len(parts) == 3 and parts[1] in "tTwW":
        syms.append((int(parts[0], 16), parts[2]))
addrs = [a for a, _ in syms]
lib_syms = {}


def lib_symbol(path, off):
    if path not in lib_syms:
        out = subprocess.run(["nm", "-D", "-n", "--defined-only", path], capture_output=True, text=True).stdout
        pairs = [(int(p[0], 16), p[2]) for p in (l.split(" ", 2) for l in out.splitlines()) if len(p) == 3 and p[1] in "tTwWiI"]
        lib_syms[path] = ([a for a, _ in pairs], [n for _, n in pairs])
    a, names = lib_syms[path]
    j = bisect.bisect_right(a, off) - 1
    return names[j] if j >= 0 else "?"


counts, callers, inclusive = Counter(), Counter(), Counter()
total = 0
for f in files:
    raw = open(f).read().splitlines()
    base = int(raw[0], 16)
    maps = []
    for line in raw[1:]:
        if line.startswith("#"):
            p = line[1:].split()
            lo, hi = (int(x, 16) for x in p[0].split("-"))
            maps.append((lo, hi, p[5] if len(p) > 5 else "[anonymous]", int(p[2], 16)))
    exe_path = maps[0][2] if maps else None

    def mapping(a):
        return next((m for m in maps if m[0] <= a < m[1]), None)

    def in_exe(a):
        m = mapping(a)
        return m is not None and m[2] == exe_path

    def name_of(a):
        m = mapping(a)
        if m is not None and m[2] != exe_path:
            return m[2].rsplit("/", 1)[-1] + ": " + (lib_symbol(m[2], a - m[0] + m[3]) if m[2].startswith("/") else "?")
        j = bisect.bisect_right(addrs, a - base) - 1
        return syms[j][1] if j >= 0 else "?"

    for line in raw[1:]:
        if not line or line.startswith("#"):
            continue
        rec = [int(v, 16) for v in line.split(",")]
        total += 1
        counts[name_of(rec[0])] += 1
        if not in_exe(rec[0]):
            caller = next((name_of(a) for a in rec[1:] if a and in_exe(a)), "?")
            callers[name_of(rec[0]).split(":")[0] + " <- " + caller] += 1
        seen = set()
        for a in rec:
            if a and in_exe(a):
                n = name_of(a)
                if n not in seen:
                    seen.add(n)
                    inclusive[n] += 1

total = total or 1
print(f"{total} samples ({total / 10:.1f} ms of CPU) from {len(files)} run(s)")
for name, n in counts.most_common(top):
    print(f"{100 * n / total:6.2f}%  {n:6d}  {name}")
if callers:
    print("\nlibraries, by the first caller in zl:")
    for name, n in callers.most_common(top // 2):
        print(f"{100 * n / total:6.2f}%  {n:6d}  {name}")
if "--inclusive" in opts:
    print("\ninclusive (on the stack, frame pointers permitting):")
    for name, n in inclusive.most_common(top):
        print(f"{100 * n / total:6.2f}%  {n:6d}  {name}")
