# Differential test of the Regex engine against Go's regexp (RE2 semantics): random patterns
# and texts, comparing every match span (and, with CAPS=1, every capture group).
# Usage: python3 tests/regex_oracle/fuzz.py SEED OUT.zl ORACLE_BINARY
import random, sys, subprocess, os
seed, zl_path, goref = int(sys.argv[1]), sys.argv[2], sys.argv[3]
random.seed(seed)
atoms = ['a', 'b', 'c', '.', '[ab]', '[^a]', '\\d', '\\w', '\\s', '\\b', '\\B', '^', '$', '(a|b)', '(?:ab|a)', '(a*)', 'x?', '(?i)A', '(?m)^', '(?s).']
# Unicode general categories (\p{…}), alone, negated and inside classes
atoms += ['\\pL', '\\p{Lu}', '\\p{Ll}', '\\PN', '\\p{Nd}', '[\\p{Lu}1]', '[^\\p{L}]', '\\p{P}']
quants = ['', '', '', '*', '+', '?', '*?', '+?', '??', '{2}', '{1,2}', '{0,}', '{2,3}?']
def pat(d=0):
    out = ''
    for _ in range(random.randint(1, 4)):
        a = random.choice(atoms)
        if d < 2 and random.random() < 0.15:
            a = '(' + pat(d + 1) + ('|' + pat(d + 1) if random.random() < 0.5 else '') + ')'
        q = random.choice(quants) if a not in ('\\b', '\\B', '^', '$', '(?m)^') and not a.startswith('(?i)') else ''
        out += a + q
    return out
cases = [(pat(), ''.join(random.choice('abcAé 1x\nÉß٣Ω!') for _ in range(random.randint(0, 12)))) for _ in range(400)]
def goq(s):
    return '"' + ''.join('\\\\' if ch == '\\' else '\\"' if ch == '"' else '\\n' if ch == '\n' else ch for ch in s) + '"'
inp = ''.join(goq(p) + '\n' + goq(t) + '\n' for p, t in cases)
import os
exp = subprocess.run([goref], input=inp.encode(), capture_output=True, env=dict(os.environ)).stdout.decode().split('\n')
def zs(s):
    return '"' + s.replace('\\', '\\\\').replace('"', '\\"').replace('\n', '\\n').replace('{', '\\{').replace('}', '\\}') + '"'
lines = ['fn main()']
keep = []
for (p, t), e in zip(cases, exp):
    if e == 'ERR': continue
    keep.append((p, t, e))
    lines.append(f'    print(Regex.parse({zs(p)}).findAll({zs(t)}).map(m => m.groups))' if os.environ.get('CAPS') else f'    print(Regex.parse({zs(p)}).findAll({zs(t)}).map(m => (m.start, m.end)))')
lines.append('end')
open(zl_path, 'w').write('\n'.join(lines) + '\n')
got = subprocess.run(['bin/zl', 'run', zl_path], capture_output=True).stdout.decode().split('\n')
bad = [(p, t, g, e) for (p, t, e), g in zip(keep, got) if g != e]
for b in bad[:10]: print(repr(b))
print(f'seed {seed}: {len(bad)} mismatches of {len(keep)}')
