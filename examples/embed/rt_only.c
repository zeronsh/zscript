/* libzlrt, the runtime without the compiler (register 150): it loads images only, so
   zl_load answers Z0952 and names the way to build an image. */
#include <stdio.h>
#include <string.h>
#include "zlang.h"

int main(void) {
    zl_vm *vm = zl_create();
    int32_t rc = zl_load(vm, "app.zl", "fn main() print(\"hi\") end\n");
    const char *d = zl_diagnostics(vm);
    printf("zl_load: %d, %s\n", rc, strstr(d, "Z0952") ? "Z0952 (images only)" : d);
    zl_destroy(vm);
    return 0;
}
