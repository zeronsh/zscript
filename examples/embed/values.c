/* Rich values across the C ABI (spec §20.4): lists, records, variants, options, maps and
   bytes, in both directions, with the boundary's shape check and handle lifetimes. */
#include <stdio.h>
#include <string.h>
#include "zlang.h"

static const char *script =
    "type Item = { name: String, qty: Int }\n"
    "type Status\n    Ready\n    Shipped(String)\nend\n"
    "fn total(items: List<Item>) -> Int\n    items.fold(0, (a, i) => a + i.qty)\nend\n"
    "fn describe(s: Status) -> String\n    match s with\n        Ready then \"ready\"\n        Shipped(c) then \"shipped by {c}\"\n    end\nend\n"
    "fn lookup(m: Map<String, Int>, k: String) -> Option<Int>\n    m.get(k)\nend\n"
    "fn inventory() -> Map<String, Int>\n    Map.new().set(\"apples\", 3).set(\"pears\", 5)\nend\n"
    "fn order() -> Item\n    { name: \"plum\", qty: 7 }\nend\n"
    "fn checksum(b: Bytes) -> Int\n    b.toList().fold(0, (a, x) => a + x)\nend\n"
    "fn shout(b: Bytes) -> Bytes\n    b.concat(\"!\".toBytes())\nend\n"
    "fn adder(n: Int) -> (Int) -> Int\n    x => x + n\nend\n"
    "fn remember(w: HostRef) -> List<HostRef>\n    [w, w]\nend\n"
    "fn label(w: HostRef) -> String\n    \"{w} ({w.kind()})\"\nend\n";

int main(void) {
    zl_vm *vm = zl_create();
    if (zl_load(vm, "values.zl", script) != 0) { printf("load failed: %s\n", zl_diagnostics(vm)); return 1; }
    zl_value r;

    /* a list of records in */
    const char *names[2] = {"name", "qty"};
    zl_value a[2] = {zl_str("apple"), zl_int(2)}, b[2] = {zl_str("pear"), zl_int(5)};
    zl_value items[2] = {zl_record(vm, names, a, 2), zl_record(vm, names, b, 2)};
    zl_value list = zl_list(vm, items, 2);
    zl_call(vm, "total", &list, 1, &r);
    printf("total = %lld\n", (long long)r.i);

    /* variants in, by constructor */
    zl_value carrier = zl_str("ups"), shipped;
    zl_variant(vm, "Shipped", &carrier, 1, &shipped);
    zl_call(vm, "describe", &shipped, 1, &r);
    printf("describe = %s\n", r.s);
    zl_value ready;
    zl_variant(vm, "Status.Ready", NULL, 0, &ready);
    zl_call(vm, "describe", &ready, 1, &r);
    printf("describe = %s\n", r.s);

    /* a map in, an option out */
    zl_value keys[2] = {zl_str("a"), zl_str("b")}, vals[2] = {zl_int(1), zl_int(2)};
    zl_value args[2] = {zl_map(vm, keys, vals, 2), zl_str("b")};
    zl_call(vm, "lookup", args, 2, &r);
    zl_value inner = zl_variant_arg(vm, r, 0);
    printf("lookup = %s(%lld)\n", r.s, (long long)inner.i);

    /* a map out: its entries, in key order */
    zl_call(vm, "inventory", NULL, 0, &r);
    zl_value inv = zl_retain(vm, r); /* kept past the next call */
    zl_value entries = zl_map_entries(vm, inv);
    for (int64_t i = 0; i < entries.i; i++) {
        zl_value e = zl_list_get(vm, entries, i), k, v;
        zl_record_get(vm, e, "_0", &k);
        zl_record_get(vm, e, "_1", &v);
        printf("  %s: %lld\n", k.s, (long long)v.i);
    }
    zl_call(vm, "order", NULL, 0, &r); /* a call in between: `inv` was retained, `entries` was not */
    zl_value pears, found;
    pears = zl_str("pears");
    int32_t has = zl_map_get(vm, inv, pears, &found);
    printf("retained map still answers: %d %lld\n", has, (long long)found.i);
    zl_release(vm, inv);

    /* a record out */
    zl_value name, qty;
    zl_record_get(vm, r, "name", &name);
    zl_record_get(vm, r, "qty", &qty);
    printf("order = %s x%lld (%lld fields: %s, %s)\n", name.s, (long long)qty.i, (long long)r.i,
           zl_record_name(vm, r, 0), zl_record_name(vm, r, 1));

    /* bytes both ways */
    const uint8_t raw[3] = {1, 2, 250};
    zl_value bytes = zl_bytes(vm, raw, 3);
    zl_call(vm, "checksum", &bytes, 1, &r);
    printf("checksum = %lld\n", (long long)r.i);
    const uint8_t hi[2] = {'h', 'i'};
    bytes = zl_bytes(vm, hi, 2);
    zl_call(vm, "shout", &bytes, 1, &r);
    printf("shout = %.*s (%lld bytes)\n", (int)r.i, r.s, (long long)r.i);

    /* the boundary checks shapes: a record where a list is expected, a record of other fields */
    int32_t rc = zl_call(vm, "total", &items[0], 1, &r);
    printf("refused: %d %s\n", rc, zl_last_defect(vm));
    const char *other[1] = {"label"};
    zl_value o = zl_str("x");
    zl_value wrong = zl_record(vm, other, &o, 1);
    zl_value one[1] = {wrong};
    zl_value as_list = zl_list(vm, one, 1);
    (void)as_list;
    rc = zl_call(vm, "describe", &wrong, 1, &r);
    printf("refused: %d %s\n", rc, zl_last_defect(vm));
    /* a callback: a Zlang function value, kept by the host and called later */
    zl_value ten = zl_int(10);
    zl_call(vm, "adder", &ten, 1, &r);
    zl_value add10 = zl_retain(vm, r);
    zl_call(vm, "order", NULL, 0, &r); /* another call in between */
    zl_value five = zl_int(5);
    rc = zl_call_value(vm, add10, &five, 1, &r);
    printf("callback: %d %lld\n", rc, (long long)r.i);
    rc = zl_call_value(vm, add10, NULL, 0, &r);
    printf("callback with no arguments: %d %s\n", rc, zl_last_defect(vm));
    zl_release(vm, add10);

    /* a host object: the program holds and returns it; the host gets its pointer back */
    static int window = 42;
    zl_value w = zl_host_ref(vm, &window, "window");
    zl_call(vm, "label", &w, 1, &r);
    printf("label = %s\n", r.s);
    zl_call(vm, "remember", &w, 1, &r);
    zl_value back = zl_list_get(vm, r, 1);
    printf("host ref back: tag %d, same pointer %d, kind %s\n", back.tag == ZL_HOSTREF, (int *)(intptr_t)back.i == &window, back.s);
    zl_destroy(vm);
    return 0;
}
