/* What a host calls in a module without `_start`; program.mjs says how to build it. */
static int ready;

__attribute__((constructor)) static void prepare(void) { ready += 1; }

int shared[4] = {1, 2, 3, 4};

/* Only `--export=double_it` makes the host see it, though `add` refers to it first. */
__attribute__((visibility("hidden"))) int double_it(int x) { return 2 * x; }

__attribute__((export_name("add-things"))) int add(int a, int b) { return double_it(a) + b + ready; }

__attribute__((export_name("ready"))) int is_ready(void) { return ready; }

/* `--print-gc-sections` names it, and the output does not have it. */
int unused(int x) { return x - 1; }
