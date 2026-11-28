#!/usr/bin/env bash
# Builds the `zl` toolchain into bin/zl. Requires the Odin compiler on PATH (or $ODIN).
set -euo pipefail
cd "$(dirname "$0")"
ODIN="${ODIN:-odin}"
mkdir -p bin
"$ODIN" build zlang/cli -out:bin/zl "-o:${OPT:-speed}" "$@"
# the runtime without the compiler (spec §20.6): the base of `zl build --exe` executables
"$ODIN" build zlang/rt -out:bin/zlrt "-o:${OPT:-size}"
# the embedding library and the example C host (spec §12.3)
"$ODIN" build zlang/embed -build-mode:shared -out:bin/libzl.so "-o:${OPT:-speed}"
# the same ABI without the compiler, for hosts that load images only (register 150)
"$ODIN" build zlang/embedrt -build-mode:shared -out:bin/libzlrt.so "-o:${OPT:-size}"
if command -v "${CC:-cc}" >/dev/null 2>&1; then
  "${CC:-cc}" -Iinclude examples/embed/host.c -Lbin -lzl -Wl,-rpath,'$ORIGIN' -o bin/embed_host
  "${CC:-cc}" -Iinclude examples/embed/loop.c -Lbin -lzl -Wl,-rpath,'$ORIGIN' -o bin/embed_loop
  "${CC:-cc}" -Iinclude examples/embed/migrate.c -Lbin -lzl -Wl,-rpath,'$ORIGIN' -o bin/embed_migrate
  "${CC:-cc}" -Iinclude examples/embed/migrate_variants.c -Lbin -lzl -Wl,-rpath,'$ORIGIN' -o bin/embed_migrate_variants
  "${CC:-cc}" -Iinclude examples/embed/escaped.c -Lbin -lzl -Wl,-rpath,'$ORIGIN' -o bin/embed_escaped
  "${CC:-cc}" -Iinclude examples/embed/upgrade.c -Lbin -lzl -Wl,-rpath,'$ORIGIN' -o bin/embed_upgrade
  "${CC:-cc}" -Iinclude examples/embed/values.c -Lbin -lzl -Wl,-rpath,'$ORIGIN' -o bin/embed_values
  "${CC:-cc}" -Iinclude examples/embed/waithandle.c -Lbin -lzl -Wl,-rpath,'$ORIGIN' -o bin/embed_waithandle
  "${CC:-cc}" -Iinclude examples/embed/sampler.c -Lbin -lzl -Wl,-rpath,'$ORIGIN' -o bin/embed_sampler
  "${CC:-cc}" -Iinclude examples/embed/budget.c -Lbin -lzl -Wl,-rpath,'$ORIGIN' -o bin/embed_budget
  "${CC:-cc}" -Iinclude examples/embed/image.c -Lbin -lzl -Wl,-rpath,'$ORIGIN' -o bin/embed_image
  "${CC:-cc}" -Iinclude examples/embed/image.c -Lbin -lzlrt -Wl,-rpath,'$ORIGIN' -o bin/embed_image_rt
  "${CC:-cc}" -Iinclude examples/embed/rt_only.c -Lbin -lzlrt -Wl,-rpath,'$ORIGIN' -o bin/embed_rt_only
  "${CC:-cc}" -Iinclude examples/embed/isolates.c -Lbin -lzl -Wl,-rpath,'$ORIGIN' -o bin/embed_isolates
  "${CC:-cc}" -Iinclude examples/embed/reclaim.c -Lbin -lzl -Wl,-rpath,'$ORIGIN' -o bin/embed_reclaim
  "${CC:-cc}" -Iinclude examples/embed/reorder.c -Lbin -lzl -Wl,-rpath,'$ORIGIN' -o bin/embed_reorder
fi
