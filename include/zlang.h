/* Zlang embedding ABI (spec §12.3). Link with libzl. */
#ifndef ZLANG_H
#define ZLANG_H
#include <stdint.h>

typedef struct zl_vm zl_vm;

typedef enum { ZL_UNIT, ZL_INT, ZL_FLOAT, ZL_BOOL, ZL_STRING, ZL_OTHER } zl_tag;

/* Scalars and strings cross the boundary by value. Strings returned by Zlang stay valid
   until the next call into the same VM. ZL_OTHER carries a value's printed form in `s`. */
typedef struct {
    zl_tag      tag;
    int64_t     i;   /* ZL_INT, ZL_BOOL (0/1) */
    double      f;   /* ZL_FLOAT */
    const char *s;   /* ZL_STRING, ZL_OTHER */
} zl_value;

/* A host-implemented effect operation: `op` is the operation name. */
typedef zl_value (*zl_host_fn)(void *ctx, const char *op, const zl_value *args, int32_t nargs);

zl_vm      *zl_create(void);
void        zl_destroy(zl_vm *vm);
/* Before zl_load: operations of `effect` (declared in the script) call `fn`. */
int32_t     zl_register_effect(zl_vm *vm, const char *effect, zl_host_fn fn, void *ctx);
void        zl_set_print(zl_vm *vm, void (*print)(void *ctx, const char *text), void *ctx);
/* Returns the number of errors (0 = loaded). Diagnostics are JSON (see `zl check --json`). */
int32_t     zl_load(zl_vm *vm, const char *name, const char *source);
const char *zl_diagnostics(zl_vm *vm);
/* Calls a top-level function. 0 = ok (result filled), 1 = defect, 2 = refused because the
   arguments do not match the function's inferred parameter types (Z0940). In both error
   cases zl_last_defect returns JSON. */
int32_t     zl_call(zl_vm *vm, const char *fn, const zl_value *args, int32_t nargs, zl_value *result);
const char *zl_last_defect(zl_vm *vm);
const char *zl_output(zl_vm *vm);
/* Host-driven scheduling: the VM never blocks and starts no threads (spec §12.3).
   zl_spawn starts a function as a fiber; zl_step runs until nothing is runnable and returns
   0 = done, 1 = idle (call again within zl_next_deadline ms), 3 = defect. */
int32_t     zl_spawn(zl_vm *vm, const char *fn, const zl_value *args, int32_t nargs);
/* Budgets for untrusted code (spec §12.4): fuel = instructions per run (-1 unlimited),
   max_bytes = memory that may stay live after a collection (0 unlimited). Exceeding either
   is a defect (Z0908, Z0920) and the VM stays usable. */
void        zl_set_limits(zl_vm *vm, int64_t fuel, int64_t max_bytes);
int32_t     zl_step(zl_vm *vm);
int64_t     zl_next_deadline(zl_vm *vm);
/* Hot reload: compiles and publishes new source; running state is kept. 0 = published. */
int32_t     zl_reload(zl_vm *vm, const char *source);

static inline zl_value zl_int(int64_t i) { zl_value v = {ZL_INT, i, 0, 0}; return v; }
static inline zl_value zl_float(double f) { zl_value v = {ZL_FLOAT, 0, f, 0}; return v; }
static inline zl_value zl_str(const char *s) { zl_value v = {ZL_STRING, 0, 0, s}; return v; }
static inline zl_value zl_unit(void) { zl_value v = {ZL_UNIT, 0, 0, 0}; return v; }

#endif
