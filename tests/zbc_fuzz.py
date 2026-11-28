#!/usr/bin/env python3
"""ZBC robustness: corrupted bytecode images must be rejected or run, never crash the VM.
    tests/zbc_fuzz.py [count]"""
import os, random, subprocess, sys, tempfile
ZL = os.path.join(os.path.dirname(__file__), '..', 'bin', 'zl')
count = int(sys.argv[1]) if len(sys.argv) > 1 else 100
tmp = tempfile.mkdtemp()
good = os.path.join(tmp, 'good.zbc')
subprocess.run([ZL, 'build', os.path.join(os.path.dirname(__file__), '..', 'examples', 'effects.zl'), '-o', good], check=True, capture_output=True)
data = open(good, 'rb').read()
crashed = 0
for i in range(count):
    r = random.Random(i)
    x = bytearray(data)
    for _ in range(r.randint(1, 4)):
        x[r.randrange(len(x))] = r.randrange(256)
    if r.random() < 0.2:
        x = x[:r.randrange(len(x))]
    path = os.path.join(tmp, 'c.zbc')
    open(path, 'wb').write(x)
    p = subprocess.run([ZL, 'run', path, '--fuel', '2000000'], capture_output=True, timeout=30)
    if p.returncode not in (0, 1, 2, 70):  # 1: an error raised out of main; 70: a defect (spec §20.1)
        crashed += 1
        print(f'crash: seed {i}, exit {p.returncode}: {p.stderr.decode()[-400:]}')
        open(os.path.join(tmp, f'crash{i}.zbc'), 'wb').write(x)
        print(f'  kept as {os.path.join(tmp, f"crash{i}.zbc")}')
# semantic corruption (register 149): opcodes swapped after loading, so the structural
# verifier passes code that uses values as the wrong kind; that must be a defect, not a crash
for src in ['effects.zl', 'orders.zl']:
    img = os.path.join(tmp, 'sem.zbc')
    subprocess.run([ZL, 'build', os.path.join(os.path.dirname(__file__), '..', 'examples', src), '-o', img], check=True, capture_output=True)
    for i in range(count):
        p = subprocess.run([ZL, 'run', img, '--fuel', '2000000'], capture_output=True, timeout=30, env={**os.environ, 'ZVM_SCRAMBLE': str(i + 1)})
        if p.returncode not in (0, 1, 2, 70):
            crashed += 1
            print(f'crash: {src} scramble {i + 1}, exit {p.returncode}: {p.stderr.decode()[-300:]}')
print(f'{count} corrupted images, {crashed} crashes')
sys.exit(1 if crashed else 0)
