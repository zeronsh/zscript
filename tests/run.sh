#!/usr/bin/env bash
# Regression suite: tests/run/*.zl compare stdout with *.out (and exit code / defect code
# when declared); tests/check/*.zl compare the set of diagnostic codes with `-- expect-codes:`.
set -uo pipefail
cd "$(dirname "$0")/.."
ZL=./bin/zl
pass=0; fail=0
for f in tests/run/*.zl; do
  want_exit=$(grep -oP '^-- expect-exit: \K\d+' "$f" || echo 0)
  want_defect=$(grep -oP '^-- expect-defect: \K\S+' "$f" || true)
  out=$($ZL run "$f" 2>/tmp/zl_stderr); code=$?
  ok=1
  [[ "$code" == "$want_exit" ]] || ok=0
  [[ "$out" == "$(cat "${f%.zl}.out")" ]] || ok=0
  if [[ -n "$want_defect" ]]; then grep -q "defect\[$want_defect\]" /tmp/zl_stderr || ok=0; fi
  if [[ $ok == 1 ]]; then pass=$((pass+1)); echo "PASS $f"; else fail=$((fail+1)); echo "FAIL $f (exit $code)"; diff <(echo "$out") "${f%.zl}.out" | head -10; head -5 /tmp/zl_stderr; fi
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
if $ZL test examples/idioms.zl >/dev/null 2>&1; then pass=$((pass+1)); echo "PASS examples/idioms.zl (tests)"; else fail=$((fail+1)); echo "FAIL examples/idioms.zl (tests)"; fi
echo "$pass passed, $fail failed"
[[ $fail == 0 ]]
