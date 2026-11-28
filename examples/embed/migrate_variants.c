/* Migrating live variant values across a hot reload (spec §11.4, register 145), driven by a
   C host. A constructor keeps its identity while its fields keep their types; one that is
   removed or changed with live values is refused, unless `Reload.migrate(T.Ctor)` says how
   its values become new ones. The block takes the old constructor's fields.
   Usage: embed_migrate_variants [shapes.zbc shapes_v2.zbc] -- with two images (built from
   examples/embed/image/shapes*.zl), the same migration also runs through zl_reload_image. */
#include <stdio.h>
#include <stdlib.h>
#include "zlang.h"

#define STORE \
    "fn store()\n" \
    "    UiCells.begin(1)\n" \
    "    UiCells.cell([Square(3.0), Circle(1.5), Square(0.5)])\n" \
    "end\n"

static const char *v1 =
    "type Shape\n"
    "    Circle(Float)\n"
    "    Square(Float)\n"
    "end\n"
    "fn Shape.area(s: Shape) -> Float\n"
    "    match s with\n"
    "        Circle(r) then 3.0 * r * r\n"
    "        Square(a) then a * a\n"
    "    end\n"
    "end\n"
    STORE
    "fn shapes() -> String\n"
    "    \"{store().get()} total {store().get().map(do |s| s.area() end).sum()}\"\n"
    "end\n";

/* v2 drops `Square` with no migration: refused, and v1 keeps running. */
static const char *v2 =
    "type Shape\n"
    "    Circle(Float)\n"
    "end\n"
    "fn store()\n"
    "    UiCells.begin(1)\n"
    "    UiCells.cell([Circle(1.5)])\n"
    "end\n"
    "fn shapes() -> String\n"
    "    \"{store().get()}\"\n"
    "end\n";

/* v3 replaces `Square` by `Rect` and says how live squares become rectangles. */
static const char *v3 =
    "type Shape\n"
    "    Circle(Float)\n"
    "    Rect(Float, Float)\n"
    "end\n"
    "Reload.migrate(Shape.Square) do |side|\n"
    "    Rect(side, side)\n"
    "end\n"
    "fn Shape.area(s: Shape) -> Float\n"
    "    match s with\n"
    "        Circle(r) then 3.0 * r * r\n"
    "        Rect(w, h) then w * h\n"
    "    end\n"
    "end\n"
    "fn store()\n"
    "    UiCells.begin(1)\n"
    "    UiCells.cell([Rect(1.0, 2.0)])\n"
    "end\n"
    "fn shapes() -> String\n"
    "    \"{store().get()} total {store().get().map(do |s| s.area() end).sum()}\"\n"
    "end\n";

/* v4 changes `Circle(Float)` to `Circle(Int)`, same arity: a different constructor, so the
   live circle is refused rather than read as an Int. */
static const char *v4 =
    "type Shape\n"
    "    Circle(Int)\n"
    "    Rect(Float, Float)\n"
    "end\n"
    "fn store()\n"
    "    UiCells.begin(1)\n"
    "    UiCells.cell([Circle(1)])\n"
    "end\n"
    "fn shapes() -> String\n"
    "    \"{store().get()}\"\n"
    "end\n";

/* v5 makes the same change with a migration whose block takes the old Float. */
static const char *v5 =
    "type Shape\n"
    "    Circle(Int)\n"
    "    Rect(Float, Float)\n"
    "end\n"
    "Reload.migrate(Shape.Circle) do |r: Float|\n"
    "    Circle((r * 10.0).round())\n"
    "end\n"
    "fn store()\n"
    "    UiCells.begin(1)\n"
    "    UiCells.cell([Circle(1)])\n"
    "end\n"
    "fn shapes() -> String\n"
    "    \"{store().get()}\"\n"
    "end\n";

/* v6 migrates `Rect` with a block that reads the fields as Ints: refused, the types differ. */
static const char *v6 =
    "type Shape\n"
    "    Circle(Int)\n"
    "    Box(Int)\n"
    "end\n"
    "Reload.migrate(Shape.Rect) do |w: Int, h: Int|\n"
    "    Box(w * h)\n"
    "end\n"
    "fn store()\n"
    "    UiCells.begin(1)\n"
    "    UiCells.cell([Box(1)])\n"
    "end\n"
    "fn shapes() -> String\n"
    "    \"{store().get()}\"\n"
    "end\n";

static void show(zl_vm *vm) {
    zl_value r;
    if (zl_call(vm, "shapes", NULL, 0, &r) != 0) { printf("defect: %s\n", zl_last_defect(vm)); return; }
    printf("%s\n", r.s);
}

static void reload(zl_vm *vm, const char *name, const char *src) {
    int32_t rc = zl_reload(vm, src);
    printf("reload %s: %d\n", name, rc);
    if (rc != 0) printf("%s\n", zl_diagnostics(vm));
    show(vm);
}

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

static int images(const char *p1, const char *p2) {
    int64_t n1, n2;
    uint8_t *i1 = slurp(p1, &n1), *i2 = slurp(p2, &n2);
    if (!i1 || !i2) { printf("cannot read the images\n"); return 1; }
    zl_vm *vm = zl_create();
    if (zl_load_image(vm, i1, n1) != 0) { printf("%s\n", zl_diagnostics(vm)); return 1; }
    printf("image v1:\n");
    show(vm);
    int32_t rc = zl_reload_image(vm, i2, n2);
    printf("reload image v2: %d\n", rc);
    if (rc != 0) printf("%s\n", zl_diagnostics(vm));
    show(vm);
    zl_destroy(vm);
    free(i1);
    free(i2);
    return 0;
}

int main(int argc, char **argv) {
    zl_vm *vm = zl_create();
    if (zl_load(vm, "shapes.zl", v1) != 0) { printf("load failed: %s\n", zl_diagnostics(vm)); return 1; }
    show(vm);
    reload(vm, "v2", v2);
    reload(vm, "v3", v3);
    reload(vm, "v4", v4);
    reload(vm, "v5", v5);
    reload(vm, "v6", v6);
    zl_destroy(vm);
    if (argc == 3) return images(argv[1], argv[2]);
    return 0;
}
