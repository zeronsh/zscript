#!/usr/bin/env python3
"""Differential fuzzer (spec §15): random well-typed Zlang programs must behave identically
on the bytecode VM and on the T0 reference evaluator.

    tests/fuzz.py [count] [seed]

Programs are generated type-directed (Int / Bool / List<Int>) from a grammar that covers
arithmetic, comparisons, if/else-if, match on Option and lists, lambdas and closures, local
functions, records, list operations, loops with break/continue, escape, Fail handlers,
multi-shot Choose handlers, and recursion. Failing programs are saved to tests/fuzz-failures/.
"""
import os, random, subprocess, sys

ZL = os.path.join(os.path.dirname(__file__), '..', 'bin', 'zl')
OUT = os.path.join(os.path.dirname(__file__), 'fuzz-failures')

PRELUDE = '''type Err
    Boom(Int)
end

effect Choose
    pick() -> Bool
end

fn sq(x) x * x end

fn clampi(x: Int, lo: Int, hi: Int) if x < lo then lo else if x > hi then hi else x end end

fn countDown(n, acc) if n <= 0 then acc else countDown(n - 1, acc + n) end end

fn safeDiv(a, b)
    if b == 0 then fail(Boom(a)) end
    a / b
end
'''

class Gen:
    def __init__(self, rnd):
        self.r = rnd
        self.n = 0
        self.scope = []  # (name, type)

    def fresh(self, base='v'):
        self.n += 1
        return f'{base}{self.n}'

    def var(self, ty):
        cands = [n for n, t in self.scope if t == ty]
        return self.r.choice(cands) if cands else None

    def small(self):
        return str(self.r.randint(-9, 20))

    def int_e(self, d):
        r = self.r
        if d <= 0:
            v = self.var('Int')
            return v if v and r.random() < 0.6 else self.small()
        c = r.randint(0, 17)
        if c == 0: return f'({self.int_e(d-1)} + {self.int_e(d-1)})'
        if c == 1: return f'({self.int_e(d-1)} - {self.int_e(d-1)})'
        if c == 2: return f'({self.int_e(d-1)} * {self.small()})'
        if c == 3: return f'if {self.bool_e(d-1)} then {self.int_e(d-1)} else ({self.int_e(d-1)}) end'
        if c == 4: return f'sq(clampi({self.int_e(d-1)}, -50, 50))'
        if c == 5: return f'{self.list_e(d-1)}.len()'
        if c == 6: return f'{self.list_e(d-1)}.fold(0, (a, b) => a + b)'
        if c == 7:
            x = self.fresh('x')
            self.scope.append((x, 'Int'))
            body = self.int_e(d-1)
            self.scope.pop()
            return f'(({x}) => {body})({self.int_e(d-1)})'
        if c == 8:
            return (f'match {self.list_e(d-1)} with\n'
                    f'    [] then {self.int_e(d-1)}\n'
                    f'    [h, ...t] then h + t.len()\n'
                    f'end')
        if c == 9:
            return (f'match {self.list_e(d-1)}.find(q => q > {self.small()}) with\n'
                    f'    Some(q) then q\n'
                    f'    None then {self.int_e(d-1)}\n'
                    f'end')
        if c == 10:
            return f'countDown(clampi({self.int_e(d-1)}, 0, 30), 0)'
        if c == 11:
            return (f'handle safeDiv({self.int_e(d-1)}, clampi({self.int_e(d-1)}, -2, 2)) with\n'
                    f'    fn Fail.raise(Boom(z)) z + 1000 end\n'
                    f'end')
        if c == 12:
            ret, e = self.fresh('ret'), self.fresh('e')
            return (f'escape do |{ret}|\n'
                    f'    {self.list_e(d-1)}.each do |{e}|\n'
                    f'        if {e} > {self.small()} then {ret}({e}) end\n'
                    f'    end\n'
                    f'    {self.int_e(d-1)}\n'
                    f'end')
        if c == 13:
            # a record with an update
            return f'{{ ...{{ a: {self.int_e(d-1)}, b: {self.int_e(d-1)} }}, a: {self.small()} }}.a'
        if c == 14:
            return f'(handle {self.choose_fn(d-1)}() with\n    fn value(x) [x] end\n    fn Choose.pick() with resume resume(true) ++ resume(false) end\nend).fold(0, (a, b) => a + b)'
        if c == 15:
            return f'({self.int_e(d-1)} % {r.choice(["3", "7", "-4"])})'
        if c == 16:
            return f'{self.list_e(d-1)}.map(m => m * 2).filter(m => m > {self.small()}).sum()'
        v = self.var('Int')
        return v or self.small()

    def choose_fn(self, d):
        name = self.fresh('ch')
        saved, self.scope = self.scope, []  # a separate top-level fn sees no locals
        body = f'(if Choose.pick() then ({self.int_e(min(d, 1))}) else ({self.int_e(min(d, 1))}) end) + (if Choose.pick() then 1 else 2 end)'
        self.scope = saved
        self.extra_fns.append(f'fn {name}()\n    {body}\nend\n')
        return name

    def bool_e(self, d):
        r = self.r
        if d <= 0:
            v = self.var('Bool')
            return v if v and r.random() < 0.5 else r.choice(['true', 'false'])
        c = r.randint(0, 5)
        if c == 0: return f'{self.int_e(d-1)} < {self.int_e(d-1)}'
        if c == 1: return f'{self.int_e(d-1)} == {self.int_e(d-1)}'
        if c == 2: return f'({self.bool_e(d-1)} and {self.bool_e(d-1)})'
        if c == 3: return f'not {self.bool_e(d-1)}'
        if c == 4: return f'{self.list_e(d-1)}.contains({self.small()})'
        return f'({self.bool_e(d-1)} or {self.bool_e(d-1)})'

    def list_e(self, d):
        r = self.r
        if d <= 0:
            v = self.var('List')
            if v and r.random() < 0.5: return v
            return '[' + ', '.join(self.small() for _ in range(r.randint(0, 4))) + ']'
        c = r.randint(0, 6)
        if c == 0: return f'{self.list_e(d-1)}.map(y => y + {self.int_e(d-1)})'
        if c == 1: return f'{self.list_e(d-1)}.filter(y => y > {self.small()})'
        if c == 2: return f'({self.list_e(d-1)} ++ {self.list_e(d-1)})'
        if c == 3: return f'{self.list_e(d-1)}.reverse()'
        if c == 4: return f'{self.list_e(d-1)}.push({self.int_e(d-1)})'
        if c == 5: return f'{self.list_e(d-1)}.slice(1, 3)'
        return '[' + ', '.join(self.int_e(d-1) for _ in range(r.randint(0, 3))) + ']'

    def stmts(self, d, indent):
        r = self.r
        pad = '    ' * indent
        out = []
        for _ in range(r.randint(2, 6)):
            c = r.randint(0, 8)
            if c <= 1:
                name = self.fresh()
                ty = r.choice(['Int', 'Int', 'Bool', 'List'])
                e = {'Int': self.int_e, 'Bool': self.bool_e, 'List': self.list_e}[ty](d)
                out.append(f'{pad}{name} = {indent_expr(e, pad)}')
                self.scope.append((name, ty))
                out.append(f'{pad}print({name})')
            elif c == 2 and self.var('Int'):
                v = self.var('Int')
                out.append(f'{pad}{v} = {indent_expr(self.int_e(d), pad)}')
                out.append(f'{pad}print({v})')
            elif c == 3:
                acc = self.fresh('acc')
                lim = r.randint(0, 12)
                stop = r.randint(0, 14)
                out.append(f'{pad}{acc} = 0')
                out.append(f'{pad}for(0..{lim}) do |i|')
                out.append(f'{pad}    if i == {r.randint(0, 5)} then continue() end')
                out.append(f'{pad}    if i > {stop} then break() end')
                out.append(f'{pad}    {acc} = {acc} + i * {r.randint(1, 4)}')
                out.append(f'{pad}end')
                out.append(f'{pad}print({acc})')
                self.scope.append((acc, 'Int'))
            elif c == 4:
                lst = self.var('List')
                if lst:
                    s = self.fresh('s')
                    out.append(f'{pad}{s} = 0')
                    out.append(f'{pad}{lst}.each do |e|')
                    out.append(f'{pad}    {s} = {s} + e')
                    out.append(f'{pad}end')
                    out.append(f'{pad}print({s})')
                    self.scope.append((s, 'Int'))
            elif c == 5:
                fname = self.fresh('f')
                p = self.fresh('p')
                self.scope.append((p, 'Int'))
                body = self.int_e(max(d - 1, 0))
                self.scope.pop()
                out.append(f'{pad}fn {fname}({p}) {indent_expr(body, pad)} end')
                out.append(f'{pad}print({fname}({self.int_e(1)}))')
            elif c == 7:
                # a loop whose block suspends between reading and assigning an outer variable
                lst = self.var('List') or '[1, 2, 3]'
                s_ = self.fresh('w')
                wait = r.choice(['Async.yield()', 'Async.sleep(0.ms())', 'Async.sleep(1.ms())'])
                out.append(f'{pad}{s_} = {self.small()}')
                out.append(f'{pad}{lst}.each do |e|')
                out.append(f'{pad}    {s_} = {s_} + e')
                out.append(f'{pad}    {wait}')
                out.append(f'{pad}    {s_} = {s_} * 2 % 1000')
                out.append(f'{pad}end')
                out.append(f'{pad}print({s_})')
                self.scope.append((s_, 'Int'))
            elif c == 8:
                # fibers interleaving updates of a shared Ref under the deterministic scheduler
                ref, a, b = self.fresh('r'), self.fresh('fa'), self.fresh('fb')
                out.append(f'{pad}{ref} = Ref.new({self.small()})')
                out.append(f'{pad}Async.scope do')
                out.append(f'{pad}    {a} = Async.spawn do')
                out.append(f'{pad}        for(0..{r.randint(1, 4)}) do |i|')
                out.append(f'{pad}            {ref}.set({ref}.get() + i)')
                out.append(f'{pad}            Async.yield()')
                out.append(f'{pad}        end')
                out.append(f'{pad}    end')
                out.append(f'{pad}    {b} = Async.spawn do')
                out.append(f'{pad}        Async.sleep({r.randint(0, 2)}.ms())')
                out.append(f'{pad}        {ref}.set({ref}.get() * 3)')
                out.append(f'{pad}    end')
                out.append(f'{pad}    Async.join({a})')
                out.append(f'{pad}    Async.join({b})')
                out.append(f'{pad}end')
                out.append(f'{pad}print({ref}.get())')
            else:
                out.append(f'{pad}print({indent_expr(self.int_e(d), pad)})')
        return out

def indent_expr(e, pad):
    # continuation lines of multi-line expressions get the statement's indentation
    lines = e.split('\n')
    return lines[0] + ''.join('\n' + pad + '    ' + l for l in lines[1:])

def program(seed):
    g = Gen(random.Random(seed))
    g.extra_fns = []
    body = g.stmts(3, 1)
    return PRELUDE + '\n' + '\n'.join(g.extra_fns) + '\nfn main()\n' + '\n'.join(body) + '\nend\n'

def run(path, engine):
    p = subprocess.run([ZL, 'run', path, '--engine', engine, '--fuel', '20000000'], capture_output=True, text=True, timeout=60)
    return p.returncode, p.stdout, p.stderr

def main():
    count = int(sys.argv[1]) if len(sys.argv) > 1 else 200
    seed0 = int(sys.argv[2]) if len(sys.argv) > 2 else 1
    os.makedirs(OUT, exist_ok=True)
    tmp = os.path.join(OUT, '_current.zl')
    ok = bad = skipped = 0
    for s in range(seed0, seed0 + count):
        src = program(s)
        with open(tmp, 'w') as fh: fh.write(src)
        chk = subprocess.run([ZL, 'check', tmp], capture_output=True, text=True)
        if chk.returncode != 0:
            skipped += 1  # generator produced an ill-typed program (e.g. unused variable): not a VM bug
            continue
        a = run(tmp, 'vm')
        b = run(tmp, 't0')
        same_defect = a[0] == b[0] == 3 and a[2].split('\n')[0].split(']')[0] == b[2].split('\n')[0].split(']')[0]
        if a[1] == b[1] and (a[0] == b[0] == 0 or same_defect):
            ok += 1
        else:
            bad += 1
            path = os.path.join(OUT, f'seed{s}.zl')
            with open(path, 'w') as fh: fh.write(src)
            print(f'MISMATCH seed {s}: vm exit {a[0]} vs t0 exit {b[0]} -> {path}')
            print('  vm:', (a[1] + a[2])[-200:].replace('\n', ' | '))
            print('  t0:', (b[1] + b[2])[-200:].replace('\n', ' | '))
    os.remove(tmp)
    print(f'{ok} agree, {bad} mismatch, {skipped} skipped (ill-typed)')
    sys.exit(1 if bad else 0)

if __name__ == '__main__':
    main()
