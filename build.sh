#!/usr/bin/env bash
# Builds the `zl` toolchain into bin/zl. Requires the Odin compiler on PATH (or $ODIN).
set -euo pipefail
cd "$(dirname "$0")"
ODIN="${ODIN:-odin}"
mkdir -p bin
"$ODIN" build zlang/cli -out:bin/zl "-o:${OPT:-speed}" "$@"
