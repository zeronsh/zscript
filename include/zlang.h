/* Zlang embedding ABI (spec §12.3). Link with libzl. */
#ifndef ZLANG_H
#define ZLANG_H
#include <stdint.h>

/* Each zl_vm is an isolate: a heap of its own, collected, budgeted and freed apart from the
   others; a value (handle) from one VM is refused by another. */
typedef struct zl_vm zl_vm;

typedef enum {
    ZL_UNIT, ZL_INT, ZL_FLOAT, ZL_BOOL, ZL_STRING,
    ZL_OTHER,   /* any other value (a function, a fiber…): `s` is its printed form, `ref` passes it back */
    ZL_LIST,    /* `ref`; `i` = length */
    ZL_RECORD,  /* `ref`; `i` = number of fields */
    ZL_VARIANT, /* `ref`; `s` = constructor ("Option.Some"); `i` = number of arguments */
    ZL_MAP,     /* `ref` */
    ZL_BYTES,   /* `s` points at `i` bytes */
    ZL_HOSTREF, /* a host object (zl_host_ref): `i` is its pointer, `s` its kind */
    ZL_WAIT     /* returned by a host operation that isn't ready (zl_wait): its fiber waits
                   until descriptor `i` is readable (`ref` 0) or writable (`ref` 1), then the
                   operation is called again with the same arguments */
} zl_tag;

/* Scalars and strings cross the boundary by value; lists, records, variants, maps and other
   values by a handle (`ref`) into the VM, read with the accessors below (spec §20.4). What the
   VM returns (strings, bytes, handles) stays valid until the next call into the same VM, or
   longer for a handle passed to zl_retain (until zl_release). Strings and bytes passed in are
   copied. */
typedef struct {
    zl_tag      tag;
    int64_t     i;   /* ZL_INT, ZL_BOOL (0/1); a length or count for composites */
    double      f;   /* ZL_FLOAT */
    const char *s;   /* ZL_STRING, ZL_OTHER, ZL_VARIANT (constructor), ZL_BYTES (data) */
    int64_t     ref; /* a handle, for every tag from ZL_OTHER on */
} zl_value;

/* A host-implemented effect operation: `op` is the operation name. */
typedef zl_value (*zl_host_fn)(void *ctx, const char *op, const zl_value *args, int32_t nargs);

zl_vm      *zl_create(void);
void        zl_destroy(zl_vm *vm);
/* Before zl_load: operations of `effect` (declared in the script) call `fn`. */
int32_t     zl_register_effect(zl_vm *vm, const char *effect, zl_host_fn fn, void *ctx);
void        zl_set_print(zl_vm *vm, void (*print)(void *ctx, const char *text), void *ctx);
/* Loads a compiled image (`zl build app.zl -o app.zbc`) instead of source: no compiler runs,
   the image is verified as it loads, and the typed boundary comes from the image. 0 = loaded;
   otherwise zl_diagnostics holds Z0950. zl_reload_image publishes a new image (hot reload). */
int32_t     zl_load_image(zl_vm *vm, const uint8_t *data, int64_t n);
int32_t     zl_reload_image(zl_vm *vm, const uint8_t *data, int64_t n);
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
   0 = done, 1 = idle (call again within zl_next_deadline ms), 2 = budget spent (zl_step_budget
   only), 3 = defect. */
int32_t     zl_spawn(zl_vm *vm, const char *fn, const zl_value *args, int32_t nargs);
/* Budgets for untrusted code (spec §12.4): fuel = instructions per run (-1 unlimited),
   max_bytes = memory that may stay live after a collection (0 unlimited). Exceeding either
   is a defect (Z0908, Z0920) and the VM stays usable. */
void        zl_set_limits(zl_vm *vm, int64_t fuel, int64_t max_bytes);
int32_t     zl_step(zl_vm *vm);
/* zl_step for about `instructions` VM instructions: also returns 2 when the budget ran out with
   work left (the running fiber is preempted between two instructions and continues first on
   the next call), so a host can bound each frame's script time. */
int32_t     zl_step_budget(zl_vm *vm, int64_t instructions);
int64_t     zl_next_deadline(zl_vm *vm);
/* A descriptor that becomes readable when a fiber waiting on I/O (a socket, a child process)
   can go on: wait on it next to the host's own, with zl_next_deadline as the timeout, then
   call zl_step. -1 where the platform has none (Linux has one: an epoll instance). */
int32_t     zl_wait_handle(zl_vm *vm);
/* Sampling profiler (spec §20.5). Every `period_ns` of run time (1 ms if 0) the VM calls
   `fn` at a safepoint with the running fiber's stack, innermost frame first; kind 0 is a time
   sample, kind 1 an allocation sample (zl_set_alloc_sampling: one every `bytes` allocated,
   0 = off). Strings in frames stay valid while the VM lives. NULL removes the sampler. */
typedef struct {
    const char *function;
    const char *file;
    int32_t     line, col;
} zl_frame;
typedef void (*zl_sampler_fn)(void *ctx, int32_t kind, const zl_frame *frames, int32_t n);
void        zl_set_sampler(zl_vm *vm, int64_t period_ns, zl_sampler_fn fn, void *ctx);
void        zl_set_alloc_sampling(zl_vm *vm, int64_t bytes);
/* Memory: zl_collect runs a full collection now; zl_stats gives JSON with "live_bytes" (after
   the last collection), "collections" and "generations" (code generations still held: hot
   reload frees those that no frame, closure or slot uses). */
void        zl_collect(zl_vm *vm);
const char *zl_stats(zl_vm *vm);
/* Hot reload: compiles and publishes new source; running state is kept. 0 = published. */
int32_t     zl_reload(zl_vm *vm, const char *source);
/* Reload policy for suspended fibers (spec §11.5): 0 = Drain (they finish on their own code,
   the default), 1 = Upgrade (each frame moves into the new code at the same call site when its
   live locals match by name and type; others drain). */
void        zl_set_upgrade(zl_vm *vm, int32_t on);

/* Rich values (spec §20.4). Builders copy what they are given; accessors return values that
   follow the lifetime rule above. The boundary checks a value's outer shape against the
   called function's inferred parameter type (Z0940). */
zl_value    zl_list(zl_vm *vm, const zl_value *items, int32_t n);
zl_value    zl_list_get(zl_vm *vm, zl_value list, int64_t i);
zl_value    zl_record(zl_vm *vm, const char **names, const zl_value *vals, int32_t n);
int32_t     zl_record_get(zl_vm *vm, zl_value record, const char *name, zl_value *out); /* 1 = found */
const char *zl_record_name(zl_vm *vm, zl_value record, int64_t i);   /* fields in sorted order */
int32_t     zl_variant(zl_vm *vm, const char *ctor, const zl_value *args, int32_t n, zl_value *out);
zl_value    zl_variant_arg(zl_vm *vm, zl_value variant, int64_t i);
zl_value    zl_some(zl_vm *vm, zl_value v);
zl_value    zl_none(zl_vm *vm);
zl_value    zl_bytes(zl_vm *vm, const uint8_t *data, int64_t n);
zl_value    zl_map(zl_vm *vm, const zl_value *keys, const zl_value *vals, int32_t n);
int32_t     zl_map_get(zl_vm *vm, zl_value map, zl_value key, zl_value *out);  /* 1 = found */
zl_value    zl_map_entries(zl_vm *vm, zl_value map);  /* a list of { _0: key, _1: value } */
/* Calls a function value the host was handed (a callback): 0 = ok, 1 = defect, 2 = not a
   function or the wrong number of arguments. Retain it to call it after later calls. */
/* A host object the program can hold and pass back, never read or forge (a `HostRef`). */
zl_value    zl_host_ref(zl_vm *vm, void *ptr, const char *kind);
int32_t     zl_call_value(zl_vm *vm, zl_value fn, const zl_value *args, int32_t nargs, zl_value *result);
zl_value    zl_retain(zl_vm *vm, zl_value v);
void        zl_release(zl_vm *vm, zl_value v);

static inline zl_value zl_int(int64_t i) { zl_value v = {ZL_INT, i, 0, 0, 0}; return v; }
static inline zl_value zl_float(double f) { zl_value v = {ZL_FLOAT, 0, f, 0, 0}; return v; }
static inline zl_value zl_bool(int b) { zl_value v = {ZL_BOOL, b ? 1 : 0, 0, 0, 0}; return v; }
static inline zl_value zl_str(const char *s) { zl_value v = {ZL_STRING, 0, 0, s, 0}; return v; }
static inline zl_value zl_unit(void) { zl_value v = {ZL_UNIT, 0, 0, 0, 0}; return v; }
/* From a host operation: not ready yet; wait for `fd` (readable, or writable if `writing`). */
static inline zl_value zl_wait(int fd, int writing) { zl_value v = {ZL_WAIT, fd, 0, 0, writing ? 1 : 0}; return v; }

#endif
