/* A host that loads compiled images instead of source (spec §12.1, §12.3): zl_load_image runs
   no compiler, verifies the image, and keeps the typed boundary (the image carries each
   function's parameter types), defect locations (it carries its sources) and hot reload.
   Usage: embed_image plugin.zbc plugin_v2.zbc */
#include <stdio.h>
#include <stdlib.h>
#include "zlang.h"

static uint8_t *slurp(const char *path, int64_t *n) {
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    fseek(f, 0, SEEK_END);
    *n = ftell(f);
    fseek(f, 0, SEEK_SET);
    uint8_t *b = malloc(*n);
    if (fread(b, 1, *n, f) != (size_t)*n) { fclose(f); free(b); return NULL; }
    fclose(f);
    return b;
}

static void call_greet(zl_vm *vm) {
    zl_value a = zl_str("Ada"), r;
    if (zl_call(vm, "greet", &a, 1, &r) == 0) printf("greet: %s\n", r.s);
}

int main(int argc, char **argv) {
    if (argc < 3) return 2;
    int64_t n1, n2;
    uint8_t *v1 = slurp(argv[1], &n1), *v2 = slurp(argv[2], &n2);
    if (!v1 || !v2) { printf("cannot read the images\n"); return 1; }
    zl_vm *vm = zl_create();
    if (zl_load_image(vm, v1, n1) != 0) { printf("%s\n", zl_diagnostics(vm)); return 1; }
    call_greet(vm);
    /* a record crosses the boundary, checked against the image's types */
    const char *names[2] = {"w", "h"};
    zl_value dims[2] = {zl_int(6), zl_int(7)};
    zl_value rec = zl_record(vm, names, dims, 2), r;
    if (zl_call(vm, "area", &rec, 1, &r) == 0) printf("area: %lld\n", (long long)r.i);
    zl_value wrong = zl_str("six by seven");
    int st = zl_call(vm, "area", &wrong, 1, &r);
    printf("a string for the record: %d %s\n", st, zl_last_defect(vm));
    zl_value idx = zl_int(7);
    st = zl_call(vm, "fail", &idx, 1, &r);
    printf("a defect: %d %s\n", st, zl_last_defect(vm));
    /* hot reload from the second image; then a corrupted one is refused */
    printf("reload: %d\n", zl_reload_image(vm, v2, n2));
    call_greet(vm);
    printf("a truncated image is refused: %d\n", zl_reload_image(vm, v2, n2 / 2) != 0);
    call_greet(vm);
    zl_destroy(vm);
    return 0;
}
