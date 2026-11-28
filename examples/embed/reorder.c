/* Constructor identity across reloads (registers 145, 166): values made by v1 keep their
   constructors through reloads that reorder the declaration (the derived ordering follows the
   newest order) and through a reload that puts the order back. Constructor descriptions are
   interned per isolate and retagged when a reload is accepted. */
#include <stdio.h>
#include "zlang.h"

static const char *version(int ab) {
    return ab ? "type Pick\n    Apple\n    Banana\nend\n"
                "fn make() -> List<Pick>\n    [Banana, Apple, Banana]\nend\n"
                "fn order(xs: List<Pick>) -> String\n    \"{xs.sort()}\"\nend\n"
              : "type Pick\n    Banana\n    Apple\nend\n"
                "fn make() -> List<Pick>\n    [Banana, Apple, Banana]\nend\n"
                "fn order(xs: List<Pick>) -> String\n    \"{xs.sort()}\"\nend\n";
}

int main(void) {
    zl_vm *vm = zl_create();
    if (zl_load(vm, "pick.zl", version(1))) { printf("%s\n", zl_diagnostics(vm)); return 1; }
    zl_value xs, r;
    zl_call(vm, "make", NULL, 0, &xs);
    xs = zl_retain(vm, xs);
    zl_call(vm, "order", &xs, 1, &r);
    printf("v1 (Apple first): %s\n", r.s);
    for (int i = 2; i <= 5; i++) {
        int ab = i % 2;
        if (zl_reload(vm, version(ab))) { printf("reload %d: %s\n", i, zl_diagnostics(vm)); return 1; }
        zl_collect(vm);
        zl_call(vm, "order", &xs, 1, &r);
        printf("v%d (%s first): %s\n", i, ab ? "Apple" : "Banana", r.s);
    }
    zl_release(vm, xs);
    zl_destroy(vm);
    return 0;
}
