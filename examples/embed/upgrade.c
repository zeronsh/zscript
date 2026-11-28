/* Upgrading a suspended fiber across a reload (spec §11.5, register 151), driven by a host.
   `worker` waits in `Async.sleep` inside its loop when the host reloads; with zl_set_upgrade
   on, its frame moves into the new code at the same call site, so the rest of the run is v2. */
#include <stdio.h>
#include <time.h>
#include "zlang.h"

static const char *v1 =
    "fn worker()\n"
    "    for(0..4) do |i|\n"
    "        Async.sleep(5.ms())\n"
    "        print(\"v1 step {i}\")\n"
    "    end\n"
    "    print(\"v1 worker done\")\n"
    "end\n";

static const char *v2 =
    "fn worker()\n"
    "    for(0..4) do |i|\n"
    "        Async.sleep(5.ms())\n"
    "        print(\"v2 step {i}\")\n"
    "    end\n"
    "    print(\"v2 worker done\")\n"
    "end\n";

static void out(void *ctx, const char *t) { (void)ctx; fputs(t, stdout); }

/* runs until the worker has printed `steps` lines or finished */
static int step_until(zl_vm *vm, int rounds) {
    for (int r = 0; r < rounds; r++) {
        int32_t s = zl_step(vm);
        if (s == 0) return 0;
        if (s == 3) { printf("defect: %s\n", zl_last_defect(vm)); return 3; }
        int64_t ms = zl_next_deadline(vm);
        struct timespec ts = {0, (ms > 0 ? ms : 1) * 1000000L};
        nanosleep(&ts, NULL);
    }
    return 1;
}

int main(void) {
    zl_vm *vm = zl_create();
    zl_set_print(vm, out, NULL);
    if (zl_load(vm, "worker.zl", v1) != 0) { printf("%s\n", zl_diagnostics(vm)); return 1; }
    zl_set_upgrade(vm, 1);
    zl_spawn(vm, "worker", NULL, 0);
    step_until(vm, 3); /* a couple of steps, then the worker waits in its sleep */
    printf("reload: %d\n", zl_reload(vm, v2));
    step_until(vm, 1000);
    zl_destroy(vm);
    return 0;
}
