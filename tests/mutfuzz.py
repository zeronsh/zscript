# Mutation fuzzer: random token edits of the test programs; `zl check` must answer every one
# with diagnostics, never crash. Usage: python3 tests/mutfuzz.py [count] [seed]
import glob, os, random, re, subprocess, sys
random.seed(int(sys.argv[2]) if len(sys.argv) > 2 else 1)
N = int(sys.argv[1]) if len(sys.argv) > 1 else 300
RUN = '--run' in sys.argv  # also run the mutants that type-check, on both engines
import tempfile
out = tempfile.mkdtemp(prefix='zl-mutfuzz-')
files = sorted(glob.glob('tests/run/*.zl') + glob.glob('tests/check/*.zl'))
words = ['fn', 'end', 'do', 'then', 'else', 'match', 'with', 'handle', 'type', 'effect', 'handler', 'for',
         '(', ')', '{', '}', '[', ']', '<', '>', ':', ',', '=', '=>', '|', '.', '!', '?', '_', '0', '"x"', 'Int',
         'x', 'Fail', 'resume', 'use', 'loop', 'Some', 'None', 'Async', '...', '-', '\n']
crashes = 0
for i in range(N):
    src = open(random.choice(files)).read()
    toks = re.findall(r'\w+|"[^"\n]*"|\S|\n', src)
    for _ in range(random.randint(1, 4)):
        if not toks: break
        j = random.randrange(len(toks))
        r = random.random()
        if r < 0.33: del toks[j]
        elif r < 0.66: toks.insert(j, random.choice(words))
        else: toks[j] = random.choice(words)
    text = ' '.join(t if t != '\n' else '\n' for t in toks)
    p = f'{out}/m{i}.zl'
    open(p, 'w').write(text)
    try:
        r = subprocess.run(['./bin/zl', 'check', p], capture_output=True, text=True, timeout=10)
    except subprocess.TimeoutExpired:
        print('TIMEOUT', p); crashes += 1; continue
    # a crash: killed by a signal, or a runtime check of the compiler itself failed
    bad = r.returncode < 0 or r.returncode >= 128 or 'type assertion' in r.stderr or 'Index out of bounds' in r.stderr or 'runtime assertion' in r.stderr
    if not bad and r.returncode == 0 and RUN:
        # it type-checks: both engines must run it (bounded by fuel) without crashing
        for eng in ('vm', 't0'):
            try:
                rr = subprocess.run(['./bin/zl', 'run', p, '--engine', eng, '--fuel', '200000', '--virtual-time'], capture_output=True, text=True, timeout=10, stdin=subprocess.DEVNULL)
            except subprocess.TimeoutExpired:
                continue  # a mutant may wait for input or a timer: not a crash
            if rr.returncode < 0 or rr.returncode >= 128 and rr.returncode not in (130, 143) or 'type assertion' in rr.stderr or 'Index out of bounds' in rr.stderr:
                bad = True
                r = rr
                break
    if bad:
        crashes += 1
        print('CRASH', p, r.returncode, (r.stderr.strip().splitlines() or [''])[0][:160])
    else:
        os.remove(p)
print(f'{N} mutants, {crashes} crashes')
if crashes == 0: os.rmdir(out)
sys.exit(1 if crashes else 0)
