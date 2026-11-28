/* Profiling plugins from a host (spec §20.5): each VM gets its own sampler, so the host
   attributes time and allocation to each plugin separately. */
#include <stdio.h>
#include <string.h>
#include "zlang.h"

typedef struct {
    const char *plugin;
    int time_samples, alloc_samples;
    int in_hot;          /* time samples whose innermost program frame is `hot` */
    int hot_line;        /* the line it was sampled at */
    int deepest;         /* most frames seen in one sample */
    int saw_caller;      /* `main_loop` appeared below `hot` */
    int after_removal;   /* samples taken after the sampler was removed */
} Stats;

/* `hot` itself, or a block it wrote (`hot.<lambda>`): blocks are named after their function */
static int in_fn(const char *name, const char *fn) {
    size_t n = strlen(fn);
    return strncmp(name, fn, n) == 0 && (name[n] == 0 || name[n] == '.');
}

static void sample(void *ctx, int32_t kind, const zl_frame *frames, int32_t n) {
    Stats *s = ctx;
    if (kind == 1) { s->alloc_samples++; return; }
    s->time_samples++;
    if (n > s->deepest) s->deepest = n;
    for (int i = 0; i < n; i++) {
        if (frames[i].file && strcmp(frames[i].file, s->plugin) == 0 && in_fn(frames[i].function, "hot")) {
            s->in_hot++;
            s->hot_line = frames[i].line;
            for (int j = i + 1; j < n; j++)
                if (in_fn(frames[j].function, "main_loop")) s->saw_caller = 1;
            break;
        }
    }
}

static const char *script =
    "fn hot(n: Int) -> Int\n"
    "    (0..n).fold(0) do |acc, i| (acc * 31 + i) % 1000003 end\n"
    "end\n"
    "fn main_loop(rounds: Int) -> Int\n"
    "    (0..rounds).fold(0) do |acc, _| acc + hot(20000) end\n"
    "end\n"
    "fn build(n: Int) -> Int\n"
    "    (0..n).map(i => \"item {i}\").len()\n"
    "end\n";

static void run(const char *name, const char *fn, int64_t arg, Stats *s) {
    zl_vm *vm = zl_create();
    s->plugin = name;
    zl_set_sampler(vm, 200000 /* 0.2 ms */, sample, s);
    zl_set_alloc_sampling(vm, 64 * 1024);
    if (zl_load(vm, name, script) != 0) { printf("%s\n", zl_diagnostics(vm)); return; }
    zl_value a = zl_int(arg), r;
    if (zl_call(vm, fn, &a, 1, &r) != 0) printf("%s\n", zl_last_defect(vm));
    zl_set_sampler(vm, 0, NULL, NULL);
    int before = s->time_samples + s->alloc_samples;
    zl_call(vm, fn, &a, 1, &r); /* unsampled: the callback must not run */
    s->after_removal = s->time_samples + s->alloc_samples - before;
    zl_destroy(vm);
}

int main(void) {
    Stats cpu = {0}, mem = {0};
    run("cpu.zl", "main_loop", 400, &cpu);
    run("mem.zl", "build", 200000, &mem);
    printf("cpu plugin: time samples %s, most in `hot` %s, at line %d, called from main_loop %s\n",
           cpu.time_samples > 10 ? "yes" : "no", cpu.in_hot * 2 > cpu.time_samples ? "yes" : "no",
           cpu.hot_line, cpu.saw_caller ? "yes" : "no");
    printf("mem plugin: allocation samples %s, none attributed to `hot` %s\n",
           mem.alloc_samples > 5 ? "yes" : "no", mem.in_hot == 0 ? "yes" : "no");
    printf("removing the sampler stops sampling: %s\n", cpu.after_removal == 0 && mem.after_removal == 0 ? "yes" : "no");
    return 0;
}
