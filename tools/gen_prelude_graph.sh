#!/usr/bin/env bash
# Regenerates zlang/check/prelude_graph_gen.odin, the prelude's resolved call graph (register
# 160), after std/prelude.zl changes; then rebuilds. The suite fails while it is stale.
set -euo pipefail
cd "$(dirname "$0")/.."
ODIN="${ODIN:-odin}"
OPT=minimal ODIN="$ODIN" ./build.sh >/dev/null
bin/zl internal prelude-graph > zlang/check/prelude_graph_gen.odin.tmp
mv zlang/check/prelude_graph_gen.odin.tmp zlang/check/prelude_graph_gen.odin
ODIN="$ODIN" ./build.sh "$@"
echo "prelude graph: $(grep -c '|' zlang/check/prelude_graph_gen.odin) declarations"
