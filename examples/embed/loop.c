/* A host event loop driving Zlang fibers (spec §12.3): the VM never blocks or polls; the
   host sleeps exactly until zl_next_deadline and calls zl_step. */
#include <stdio.h>
#include <time.h>
#include "zlang.h"

static void print_line(void *ctx, const char *text) { (void)ctx; fputs(text, stdout); }

static const char *script =
    "fn ticker(name: String, every, n)\n"
    "    for(0..n) do |i|\n"
    "        Async.sleep(every.ms())\n"
    "        print(\"{name} {i}\")\n"
    "    end\n"
    "end\n";

int main(void) {
    zl_vm *vm = zl_create();
    zl_set_print(vm, print_line, NULL);
    if (zl_load(vm, "loop.zl", script) != 0) { printf("%s\n", zl_diagnostics(vm)); return 1; }
    zl_value a[3] = {zl_str("fast"), zl_int(20), zl_int(3)};
    zl_value b[3] = {zl_str("slow"), zl_int(35), zl_int(2)};
    zl_spawn(vm, "ticker", a, 3);
    zl_spawn(vm, "ticker", b, 3);
    int wakeups = 0, status;
    while ((status = zl_step(vm)) == 1) {
        int64_t ms = zl_next_deadline(vm);
        struct timespec ts = {ms / 1000, (ms % 1000) * 1000000L};
        nanosleep(&ts, NULL);
        wakeups++;
    }
    printf("status %d after %d host wakeups (one per timer, no polling)\n", status, wakeups);
    zl_destroy(vm);
    return 0;
}
