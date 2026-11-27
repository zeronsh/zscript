/* State migration across a hot reload (spec §11.4), driven by a C host.
   Between host calls no Zlang code is active, so even a destructive change can migrate
   live state with `Reload.migrate`. State lives in runtime cells (`UiCells`), as UI state
   does, so it survives every reload. */
#include <stdio.h>
#include "zlang.h"

static const char *v1 =
    "type Settings\n"
    "    theme: String\n"
    "    count: Int = 0\n"
    "end\n"
    "\n"
    "fn store()\n"
    "    UiCells.begin(1)\n"
    "    UiCells.cell(Settings({ theme: \"dark\" }))\n"
    "end\n"
    "\n"
    "fn bump()\n"
    "    cell = store()\n"
    "    s = cell.get()\n"
    "    cell.set({ ...s, count: s.count + 1 })\n"
    "    \"{s.theme} #{s.count + 1}\"\n"
    "end\n";

/* v2 adds a field with a default: migrated automatically. */
static const char *v2 =
    "type Settings\n"
    "    theme: String\n"
    "    count: Int = 0\n"
    "    size: Int = 14\n"
    "end\n"
    "\n"
    "fn store()\n"
    "    UiCells.begin(1)\n"
    "    UiCells.cell(Settings({ theme: \"dark\" }))\n"
    "end\n"
    "\n"
    "fn bump()\n"
    "    cell = store()\n"
    "    s = cell.get()\n"
    "    cell.set({ ...s, count: s.count + 1 })\n"
    "    \"{s.theme} #{s.count + 1} at {s.size}pt\"\n"
    "end\n";

/* v3 renames and drops fields: only an explicit migration may do that. */
static const char *v3 =
    "type Settings\n"
    "    label: String\n"
    "    n: Int = 0\n"
    "    size: Int = 14\n"
    "end\n"
    "\n"
    "Reload.migrate(Settings) do |old|\n"
    "    { label: \"was {old.theme}\", n: old.count * 10, size: old.size + 2 }\n"
    "end\n"
    "\n"
    "fn store()\n"
    "    UiCells.begin(1)\n"
    "    UiCells.cell(Settings({ label: \"new\" }))\n"
    "end\n"
    "\n"
    "fn bump()\n"
    "    cell = store()\n"
    "    s = cell.get()\n"
    "    cell.set({ ...s, n: s.n + 1 })\n"
    "    \"{s.label} #{s.n + 1} at {s.size}pt\"\n"
    "end\n";

/* v4 drops `size` with no migration: refused, and v3 keeps running. */
static const char *v4 =
    "type Settings\n"
    "    label: String\n"
    "    n: Int = 0\n"
    "end\n"
    "\n"
    "fn store()\n"
    "    UiCells.begin(1)\n"
    "    UiCells.cell(Settings({ label: \"new\" }))\n"
    "end\n"
    "\n"
    "fn bump()\n"
    "    cell = store()\n"
    "    s = cell.get()\n"
    "    \"{s.label}\"\n"
    "end\n";

static void bump(zl_vm *vm) {
    zl_value r;
    if (zl_call(vm, "bump", NULL, 0, &r) != 0) { printf("defect: %s\n", zl_last_defect(vm)); return; }
    printf("%s\n", r.s);
}

int main(void) {
    zl_vm *vm = zl_create();
    if (zl_load(vm, "settings.zl", v1) != 0) { printf("load failed: %s\n", zl_diagnostics(vm)); return 1; }
    bump(vm);
    bump(vm);
    printf("reload v2: %d\n", zl_reload(vm, v2));
    bump(vm);
    printf("reload v3: %d\n", zl_reload(vm, v3));
    bump(vm);
    int32_t rc = zl_reload(vm, v4);
    printf("reload v4: %d refused\n", rc);
    printf("%s\n", zl_diagnostics(vm));
    bump(vm);
    zl_destroy(vm);
    return 0;
}
