/* Plugins as isolates (spec §12.3): each VM has a heap of its own, so one plugin's live data
   doesn't count against another's memory budget, a value from one is refused by another, and
   destroying a plugin frees its heap while the others keep running. */
#include <stdio.h>
#include <string.h>
#include "zlang.h"

static const char *big =
    "fn build(n: Int) -> List<String>\n"
    "    (0..n).map(i => \"row {i} of a large table\")\n"
    "end\n"
    "fn count(rows: List<String>) -> Int\n"
    "    rows.len()\n"
    "end\n";

static const char *small =
    "fn work(n: Int) -> Int\n"
    "    (0..n).map(i => i * i).fold(0, (a, b) => (a + b) % 1000)\n"
    "end\n"
    "fn count(rows: List<String>) -> Int\n"
    "    rows.len()\n"
    "end\n";

int main(void) {
    zl_vm *a = zl_create(), *b = zl_create();
    if (zl_load(a, "big.zl", big) || zl_load(b, "small.zl", small)) { printf("load failed\n"); return 1; }
    /* plugin A keeps about 40 MB live (a retained list); B has a 4 MB budget */
    zl_value n = zl_int(400000), rows;
    if (zl_call(a, "build", &n, 1, &rows) != 0) { printf("%s\n", zl_last_defect(a)); return 1; }
    rows = zl_retain(a, rows);
    zl_set_limits(b, -1, 4 << 20);
    zl_value m = zl_int(20000), r;
    for (int i = 0; i < 20; i++) {
        if (zl_call(b, "work", &m, 1, &r) != 0) { printf("B failed: %s\n", zl_last_defect(b)); return 1; }
    }
    printf("B stays within its 4 MB budget while A holds %lld rows: %lld\n", (long long)rows.i, (long long)r.i);
    zl_value c;
    if (zl_call(a, "count", &rows, 1, &c) == 0) printf("A counts its own rows: %lld\n", (long long)c.i);
    /* A's handle means nothing in B */
    int st = zl_call(b, "count", &rows, 1, &c);
    printf("B refuses A's value: %d %s\n", st, strstr(zl_last_defect(b), "no longer valid") ? "(not a value of this plugin)" : zl_last_defect(b));
    /* unload A: its heap goes with it; B keeps working */
    zl_destroy(a);
    if (zl_call(b, "work", &m, 1, &r) == 0) printf("after A is destroyed, B still works: %lld\n", (long long)r.i);
    zl_destroy(b);
    return 0;
}
