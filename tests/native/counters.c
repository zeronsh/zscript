/* A native library whose handles are resources (spec §12.2, register 156): the C side hands
   out `HostRef`s; the descriptor wraps each in `Counter`, a type with `fn Counter.close`, so the
   program's ownership checker closes every counter (and refuses copying one), and the program
   can't build or take apart a `Counter` itself. `live` counts the counters not yet released.
   Built by tests/run.sh: cc -shared -fPIC -Iinclude tests/native/counters.c -o libcounters.so */
#include <stdlib.h>
#include <string.h>
#include "zlang.h"

const char *zl_native_effect(void) {
    return "--- Counters kept in C.\n"
           "effect Counters\n"
           "    create(start: Int) -> HostRef\n"
           "    bump(h: HostRef) -> Int\n"
           "    release(h: HostRef) -> Unit\n"
           "    live() -> Int\n"
           "end\n"
           "\n"
           "--- A counter in C: closed (released) where its owner's scope ends.\n"
           "type Counter\n"
           "    CounterOf(HostRef)\n"
           "end\n"
           "\n"
           "fn Counter.open(start: Int) -> Counter ! {Counters}\n"
           "    CounterOf(Counters.create(start))\n"
           "end\n"
           "\n"
           "fn Counter.bump(c: Counter) -> Int ! {Counters}\n"
           "    match c with\n"
           "        CounterOf(h) then Counters.bump(h)\n"
           "    end\n"
           "end\n"
           "\n"
           "fn Counter.close(c: Counter) -> Unit ! {Counters}\n"
           "    match c with\n"
           "        CounterOf(h) then Counters.release(h)\n"
           "    end\n"
           "end\n";
}

static int live;

zl_value zl_native_op(void *ctx, const char *op, const zl_value *args, int32_t nargs) {
    (void)ctx; (void)nargs;
    if (strcmp(op, "create") == 0) {
        long *p = malloc(sizeof *p);
        *p = args[0].i;
        live++;
        zl_value v = {ZL_HOSTREF, (int64_t)(intptr_t)p, 0, "counter", 0};
        return v;
    }
    if (strcmp(op, "bump") == 0) return zl_int(++*(long *)(intptr_t)args[0].i);
    if (strcmp(op, "release") == 0) { free((void *)(intptr_t)args[0].i); live--; return zl_unit(); }
    if (strcmp(op, "live") == 0) return zl_int(live);
    return zl_unit();
}
