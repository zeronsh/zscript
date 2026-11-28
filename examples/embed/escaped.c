/* An escaped continuation in an embedded VM (spec §6.5, register 147): `park` stores its
   continuation in a state cell and returns; nothing resumes it, so its cleanup runs when the
   host destroys the VM, through the print callback still registered. */
#include <stdio.h>
#include "zlang.h"
static void out(void *ctx, const char *t) { printf("[print] %s", t); }
static const char *src =
"effect Pause\n    pause() -> Unit\nend\n"
"fn park()\n    handle (ensure(() => print(\"cleanup at destroy\")) do Pause.pause() end) with\n        fn Pause.pause() with k\n            UiCells.begin(1)\n            UiCells.cell([]).set([k])\n        end\n    end\n    \"parked\"\nend\n";
int main(void) {
    zl_vm *vm = zl_create();
    zl_set_print(vm, out, NULL);
    if (zl_load(vm, "esc.zl", src) != 0) { printf("%s\n", zl_diagnostics(vm)); return 1; }
    zl_value r;
    if (zl_call(vm, "park", NULL, 0, &r) == 0) printf("park: %s\n", r.s); else printf("defect %s\n", zl_last_defect(vm));
    printf("destroying\n");
    zl_destroy(vm);
    printf("destroyed\n");
    return 0;
}
