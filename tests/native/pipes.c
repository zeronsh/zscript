/* A native operation that suspends its fiber (spec §12.2, register 157): `Pipes.read` answers
   zl_wait(fd) while the pipe is empty, so the calling fiber waits on the VM's poller and the
   others run; when the pipe is readable the VM calls `read` again with the same arguments.
   Built by tests/run.sh: cc -shared -fPIC -Iinclude tests/native/pipes.c -o libpipes.so */
#include <fcntl.h>
#include <string.h>
#include <unistd.h>
#include "zlang.h"

const char *zl_native_effect(void) {
    return "--- A pipe kept in C, read without blocking the VM.\n"
           "effect Pipes\n"
           "    open() -> Unit\n"
           "    read() -> String\n"
           "    write(text: String) -> Unit\n"
           "    calls() -> Int\n"
           "end\n";
}

static int fds[2] = {-1, -1};
static int reads;
static char buf[256];

zl_value zl_native_op(void *ctx, const char *op, const zl_value *args, int32_t nargs) {
    (void)ctx; (void)nargs;
    if (strcmp(op, "open") == 0) {
        if (pipe(fds) == 0) fcntl(fds[0], F_SETFL, fcntl(fds[0], F_GETFL) | O_NONBLOCK);
        return zl_unit();
    }
    if (strcmp(op, "read") == 0) {
        reads++;
        ssize_t n = read(fds[0], buf, sizeof buf - 1);
        if (n < 0) return zl_wait(fds[0], 0); /* empty: call again when readable */
        buf[n] = 0;
        return zl_str(buf);
    }
    if (strcmp(op, "write") == 0) {
        if (write(fds[1], args[0].s, strlen(args[0].s)) < 0) return zl_unit();
        return zl_unit();
    }
    if (strcmp(op, "calls") == 0) return zl_int(reads);
    return zl_unit();
}
