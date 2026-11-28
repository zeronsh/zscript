#!/bin/sh
# Reproduces the measurements in docs/status.md: wall time and peak RSS, three runs each.
cd "$(dirname "$0")/.."
for b in fib loops higher_order parallel fields; do
    for i in 1 2 3; do /usr/bin/time -f "$b  %e s  %M KB" bin/zl run bench/$b.zl >/dev/null; done
done
command -v python3 >/dev/null && /usr/bin/time -f "fib.py (CPython)  %e s  %M KB" python3 bench/fib.py >/dev/null
