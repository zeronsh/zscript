/* A host that gives scripts a fixed slice of each frame (spec §12.3): zl_step_budget runs
   fibers for about N instructions, preempting a long computation between two instructions, so
   a busy script can't stall the host's loop, and the result is what an unbudgeted run gives. */
#include <stdio.h>
#include "zlang.h"

static char out[4096];
static int used = 0;
static void collect(void *ctx, const char *text) { (void)ctx; used += snprintf(out + used, sizeof out - used, "%s", text); }

static const char *script =
    "fn crunch(name: String, n: Int)\n"
    "    total = (0..n).fold(0) do |acc, i| (acc + i * i) % 1000003 end\n"
    "    print(\"{name} {total}\")\n"
    "end\n";

static int run(int64_t budget, int *slices) {
    zl_vm *vm = zl_create();
    zl_set_print(vm, collect, NULL);
    if (zl_load(vm, "budget.zl", script) != 0) { printf("%s\n", zl_diagnostics(vm)); return -1; }
    zl_value a[2] = {zl_str("first"), zl_int(200000)};
    zl_value b[2] = {zl_str("second"), zl_int(1000)};
    zl_spawn(vm, "crunch", a, 2);
    zl_spawn(vm, "crunch", b, 2);
    int status;
    *slices = 0;
    while ((status = budget < 0 ? zl_step(vm) : zl_step_budget(vm, budget)) == 2) (*slices)++;
    zl_destroy(vm);
    return status;
}

int main(void) {
    int slices;
    used = 0;
    int s1 = run(-1, &slices);
    char whole[4096];
    snprintf(whole, sizeof whole, "%s", out);
    used = 0;
    int s2 = run(10000, &slices);
    printf("unbudgeted: status %d\n%s", s1, whole);
    printf("10000 instructions a slice: status %d, %s slices, same output: %s\n", s2, slices > 10 ? "many" : "few", 0 == __builtin_strcmp(whole, out) ? "yes" : "no");
    return 0;
}
