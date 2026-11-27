/* A native extension for `zl run` (spec §20.4): one effect, described in Zlang, implemented in
   C. Built by tests/run.sh: cc -shared -fPIC -Iinclude tests/native/mathx.c -o libmathx.so */
#include <stdio.h>
#include <string.h>
#include "zlang.h"

const char *zl_native_effect(void) {
    return "--- Arithmetic and text from C.\n"
           "effect MathX\n"
           "    cube(n: Int) -> Int\n"
           "    shout(text: String) -> String\n"
           "end\n";
}

static char buf[256];

zl_value zl_native_op(void *ctx, const char *op, const zl_value *args, int32_t nargs) {
    (void)ctx; (void)nargs;
    if (strcmp(op, "cube") == 0) return zl_int(args[0].i * args[0].i * args[0].i);
    if (strcmp(op, "shout") == 0) {
        snprintf(buf, sizeof buf, "%s!", args[0].s);
        for (char *c = buf; *c; c++) if (*c >= 'a' && *c <= 'z') *c -= 32;
        return zl_str(buf);
    }
    return zl_unit();
}
