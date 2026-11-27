#!/usr/bin/env bash
# Regression suite: tests/run/*.zl compare stdout with *.out (and exit code / defect code
# when declared); tests/check/*.zl compare the set of diagnostic codes with `-- expect-codes:`.
set -uo pipefail
cd "$(dirname "$0")/.."
ZL=./bin/zl
pass=0; fail=0
# Differential: every program runs on the bytecode VM and on the T0 reference evaluator,
# and both must produce the golden output (spec §15: T0 is the oracle).
for f in tests/run/*.zl; do
  want_exit=$(grep -oP '^-- expect-exit: \K\d+' "$f" || echo 0)
  want_defect=$(grep -oP '^-- expect-defect: \K\S+' "$f" || true)
  want_stderr=$(grep -oP '^-- expect-stderr: \K.*' "$f" || true)
  run_args=$(grep -oP '^-- run-args: \K.*' "$f" || true)
  engines=$(grep -oP '^-- engines: \K.*' "$f" || echo "vm t0")
  for eng in $engines; do
    out=$($ZL run "$f" --engine $eng $run_args 2>/tmp/zl_stderr); code=$?
    ok=1
    [[ "$code" == "$want_exit" ]] || ok=0
    [[ "$out" == "$(cat "${f%.zl}.out")" ]] || ok=0
    if [[ -n "$want_defect" ]]; then grep -q "defect\[$want_defect\]" /tmp/zl_stderr || ok=0; fi
    if [[ -n "$want_stderr" ]]; then grep -qF "$want_stderr" /tmp/zl_stderr || ok=0; fi
    if [[ $ok == 1 ]]; then pass=$((pass+1)); echo "PASS $f [$eng]"; else fail=$((fail+1)); echo "FAIL $f [$eng] (exit $code)"; diff <(echo "$out") "${f%.zl}.out" | head -10; head -5 /tmp/zl_stderr; fi
  done
done
for f in tests/check/*.zl; do
  want=$(grep -oP '^-- expect-codes: \K.*' "$f" | tr ' ' '\n' | sort -u | tr '\n' ' ')
  got=$($ZL check "$f" --json | grep -oP '"code":"\KZ\d+' | sort -u | tr '\n' ' ')
  if [[ "$want" == "$got" ]]; then pass=$((pass+1)); echo "PASS $f"; else fail=$((fail+1)); echo "FAIL $f: want [$want] got [$got]"; fi
done
for f in examples/*.zl; do
  if $ZL check "$f" >/dev/null 2>&1; then pass=$((pass+1)); echo "PASS $f (checks)"; else fail=$((fail+1)); echo "FAIL $f (checks)"; fi
done
# docs must not lie: the README's first example and the idiom guide's tests must work
readme=$(mktemp --suffix=.zl)
awk '/^```$/{n++; next} n==1' README.md > "$readme"
if [[ "$($ZL run "$readme" 2>&1)" == "Hello, Ada" ]]; then pass=$((pass+1)); echo "PASS README example"; else fail=$((fail+1)); echo "FAIL README example"; fi
rm -f "$readme"
for eng in vm t0; do
  if $ZL test examples/idioms.zl --engine $eng >/dev/null 2>&1; then pass=$((pass+1)); echo "PASS examples/idioms.zl (tests) [$eng]"; else fail=$((fail+1)); echo "FAIL examples/idioms.zl (tests) [$eng]"; fi
done
for f in examples/*.zl; do
  if [[ "$($ZL run "$f" 2>&1)" == "$($ZL run "$f" --engine t0 2>&1)" ]]; then pass=$((pass+1)); echo "PASS $f (vm == t0)"; else fail=$((fail+1)); echo "FAIL $f (vm != t0)"; fi
done
# the repo's own Zlang is canonical, and formatting is idempotent
for f in std/prelude.zl examples/*.zl tests/run/*.zl tests/run/*/*.zl; do
  if $ZL fmt "$f" --check >/dev/null; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $f (not canonical: zl fmt $f)"; fi
done
echo "$pass passed, $fail failed"
[[ $fail == 0 ]]
