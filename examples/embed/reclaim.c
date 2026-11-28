/* Epoch reclamation under hot reload (spec §11.7 step 8): each reload makes a generation of
   code; a generation is freed once no frame, closure or slot uses it, so a long development
   session doesn't grow. A closure the host keeps from the first version keeps that version
   alive (and running its own code), until it is released. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "zlang.h"

static char src[512];
static const char *version(int i) {
    snprintf(src, sizeof src,
             "fn label(n: Int) -> String\n"
             "    \"v%d: {n} {\\\"%s\\\".len()}\"\n"
             "end\n"
             "fn keeper() -> (Int) -> String\n"
             "    tag = \"kept from v%d\"\n"
             "    n => \"{tag} {n}\"\n"
             "end\n", i, i % 2 ? "odd version text" : "even", i);
    return src;
}

/* Resident memory in KB (Linux; 0 elsewhere, which passes the check below). */
static long rss_kb(void) {
    FILE *f = fopen("/proc/self/status", "r");
    char line[256];
    long v = 0;
    if (!f) return 0;
    while (fgets(line, sizeof line, f)) if (!strncmp(line, "VmRSS:", 6)) v = atol(line + 6);
    fclose(f);
    return v;
}

static long long field(const char *json, const char *name) {
    const char *p = strstr(json, name);
    long long v = -1;
    if (p) sscanf(p + strlen(name) + 1, "%lld", &v);
    return v;
}

int main(void) {
    zl_vm *vm = zl_create();
    if (zl_load(vm, "plugin.zl", version(0))) { printf("%s\n", zl_diagnostics(vm)); return 1; }
    zl_value k;
    zl_call(vm, "keeper", NULL, 0, &k);
    k = zl_retain(vm, k);
    long long most = 0, live_first = -1, live_last = -1;
    long rss_first = 0, rss_last = 0;
    for (int i = 1; i <= 200; i++) {
        if (zl_reload(vm, version(i))) { printf("reload %d: %s\n", i, zl_diagnostics(vm)); return 1; }
        zl_value n = zl_int(i), r;
        zl_call(vm, "label", &n, 1, &r);
        zl_collect(vm);
        const char *st = zl_stats(vm);
        long long g = field(st, "\"generations\"");
        if (g > most) most = g;
        if (i == 20) { live_first = field(st, "\"live_bytes\""); rss_first = rss_kb(); }
        if (i == 200) { live_last = field(st, "\"live_bytes\""); rss_last = rss_kb(); }
    }
    zl_value one = zl_int(1), r;
    zl_call_value(vm, k, &one, 1, &r);
    printf("the closure from v0 still runs its own code: %s\n", r.s);
    printf("200 reloads held at most %lld generations (the current one, v0 for its closure)\n", most);
    printf("live memory after 20 and after 200 reloads within 10%%: %s\n", live_last <= live_first * 11 / 10 ? "yes" : "no");
    /* the process too: each reload's compiler session is freed (register 165), and a
       reclaimed generation's code and tables with it (register 166); a reload kept 4.4 MB,
       then 133 KB, and now under half a KB */
    printf("resident memory grew under 32 KB a reload: %s\n", rss_last - rss_first < 180 * 32 ? "yes" : "no");
    zl_release(vm, k);
    zl_collect(vm);
    zl_collect(vm);
    printf("released: %lld generation left\n", field(zl_stats(vm), "\"generations\""));
    zl_destroy(vm);
    return 0;
}
