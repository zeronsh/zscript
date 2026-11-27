/* Embedding Zlang in a C host (spec §12.3): host-implemented effects, calls, hot reload. */
#include <stdio.h>
#include <string.h>
#include "zlang.h"

static char reply[256];

/* The script's `effect Host` is implemented here. */
static zl_value host_ops(void *ctx, const char *op, const zl_value *args, int32_t nargs) {
    (void)ctx; (void)nargs;
    if (strcmp(op, "greet") == 0) {
        snprintf(reply, sizeof reply, "Hello, %s, from C!", args[0].s);
        return zl_str(reply);
    }
    if (strcmp(op, "scale") == 0) return zl_int(args[0].i * 100);
    return zl_unit();
}

static void print_line(void *ctx, const char *text) { (void)ctx; fputs(text, stdout); }

static const char *v1 =
    "effect Host\n"
    "    greet(name: String) -> String\n"
    "    scale(n: Int) -> Int\n"
    "end\n"
    "\n"
    "fn welcome(name)\n"
    "    msg = Host.greet(name)\n"
    "    print(\"script: {msg}\")\n"
    "    msg.len()\n"
    "end\n"
    "\n"
    "fn score(n)\n"
    "    Host.scale(n) + 1\n"
    "end\n";

static const char *v2 =
    "effect Host\n"
    "    greet(name: String) -> String\n"
    "    scale(n: Int) -> Int\n"
    "end\n"
    "\n"
    "fn welcome(name)\n"
    "    msg = Host.greet(name)\n"
    "    print(\"script v2: {msg.upper()}\")\n"
    "    msg.len()\n"
    "end\n"
    "\n"
    "fn score(n)\n"
    "    Host.scale(n) * 2\n"
    "end\n"
    "\n"
    "fn ratio(a, b)\n"
    "    a / b\n"
    "end\n";

int main(void) {
    zl_vm *vm = zl_create();
    zl_register_effect(vm, "Host", host_ops, NULL);
    zl_set_print(vm, print_line, NULL);
    if (zl_load(vm, "script.zl", v1) != 0) { printf("load failed: %s\n", zl_diagnostics(vm)); return 1; }

    zl_value r, arg = zl_str("embedder");
    zl_call(vm, "welcome", &arg, 1, &r);
    printf("welcome returned %lld\n", (long long)r.i);
    arg = zl_int(4);
    zl_call(vm, "score", &arg, 1, &r);
    printf("score(4) = %lld\n", (long long)r.i);

    if (zl_reload(vm, v2) != 0) { printf("reload failed: %s\n", zl_diagnostics(vm)); return 1; }
    arg = zl_str("embedder");
    zl_call(vm, "welcome", &arg, 1, &r);
    arg = zl_int(4);
    zl_call(vm, "score", &arg, 1, &r);
    printf("score(4) after reload = %lld\n", (long long)r.i);

    /* a broken reload keeps the old code */
    printf("broken reload errors: %d\n", zl_reload(vm, "fn score(n) n + \"x\" end\n") > 0);
    arg = zl_int(1);
    zl_call(vm, "score", &arg, 1, &r);
    printf("score(1) still = %lld\n", (long long)r.i);

    /* the boundary is typed: a String where score expects an Int is refused */
    zl_value bad = zl_str("x");
    int32_t rc = zl_call(vm, "score", &bad, 1, &r); /* separate statement: C leaves argument order unspecified */
    printf("typed boundary: %d %s\n", rc, zl_last_defect(vm));
    /* a defect inside the script comes back as JSON, and the VM stays usable */
    zl_value two[2] = {zl_int(1), zl_int(0)};
    rc = zl_call(vm, "ratio", two, 2, &r);
    printf("defect: %d %s\n", rc, zl_last_defect(vm));
    arg = zl_int(2);
    zl_call(vm, "score", &arg, 1, &r);
    printf("after defect, score(2) = %lld\n", (long long)r.i);
    zl_destroy(vm);
    return 0;
}
