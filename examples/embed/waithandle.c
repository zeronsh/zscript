/* The embedding wait handle (spec §12.3): a host-driven fiber reads a child process's output;
   the host sleeps in poll() on zl_wait_handle (with zl_next_deadline as the timeout) and calls
   zl_step when it wakes, so the VM costs no CPU while it waits. */
#include <poll.h>
#include <stdio.h>
#include "zlang.h"

static void print_line(void *ctx, const char *text) { (void)ctx; fputs(text, stdout); }

int main(void) {
    zl_vm *vm = zl_create();
    zl_set_print(vm, print_line, NULL);
    const char *script =
        "fn watch()\n"
        "    c = Process.spawn(\"sh\", [\"-c\", \"sleep 0.2; echo from the child\"])\n"
        "    print(c.readLine().unwrapOr(\"?\"))\n"
        "end\n";
    if (zl_load(vm, "wait.zl", script) != 0) { printf("load failed: %s\n", zl_diagnostics(vm)); return 1; }
    zl_spawn(vm, "watch", NULL, 0);
    int wakeups = 0;
    for (;;) {
        int32_t st = zl_step(vm);
        if (st == 0) break;
        if (st == 3) { printf("defect: %s\n", zl_last_defect(vm)); return 1; }
        struct pollfd p = {zl_wait_handle(vm), POLLIN, 0};
        int64_t deadline = zl_next_deadline(vm);
        poll(&p, p.fd >= 0 ? 1 : 0, (int)deadline);
        wakeups++;
    }
    printf("handle: %s, woke few times: %s\n", zl_wait_handle(vm) >= 0 ? "yes" : "no", wakeups < 20 ? "yes" : "no");
    zl_destroy(vm);
    return 0;
}
