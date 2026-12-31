/* Programs for Linux' eBPF in C, without any header: maps by their types, a function that programs
   share, a callback, a tail call, what the kernel says of itself. See ci/test-bpf-kernel-target.sh. */
typedef unsigned int u32;
typedef unsigned long long u64;

#define SEC(name) __attribute__((section(name), used))
#define __uint(name, val) int (*name)[val]
#define __type(name, val) __typeof__(val) *name

struct seen {
    u64 count;
    u64 last;
    char name[16];
};
struct {
    __uint(type, 1); /* a hash */
    __uint(max_entries, 1024);
    __type(key, u32);
    __type(value, struct seen);
} c_counts SEC(".maps");
struct {
    __uint(type, 3); /* programs */
    __uint(max_entries, 4);
    __uint(key_size, sizeof(u32));
    __uint(value_size, sizeof(u32));
} c_next SEC(".maps");

static void *(*const bpf_map_lookup_elem)(void *map, const void *key) = (void *)1;
static long (*const bpf_map_update_elem)(void *map, const void *key, const void *value, u64 flags) = (void *)2;
static u64 (*const bpf_ktime_get_ns)(void) = (void *)5;
static long (*const bpf_tail_call)(void *ctx, void *map, u32 index) = (void *)12;
static u64 (*bpf_get_current_pid_tgid)(void) = (void *)14;
static long (*const bpf_get_current_comm)(void *buf, u32 size) = (void *)16;

const volatile u32 only = 0;
u64 c_total;

static __attribute__((noinline)) u64 mix(u64 a, u64 b, u64 c, u64 d, u64 e, u64 f) {
    return (a ^ b) + (c & d) + (e | f);
}

SEC("tracepoint/syscalls/sys_enter_execve") int c_count(void *ctx) {
    u32 pid = (u32)(bpf_get_current_pid_tgid() >> 32);
    if (only && pid != only) return 0;
    struct seen *s = bpf_map_lookup_elem(&c_counts, &pid);
    if (s) {
        __sync_fetch_and_add(&s->count, 1);
        s->last = bpf_ktime_get_ns();
    } else {
        struct seen fresh = { .count = 1 };
        bpf_get_current_comm(fresh.name, sizeof fresh.name);
        bpf_map_update_elem(&c_counts, &pid, &fresh, 0);
    }
    c_total += mix(pid, 2, 3, 4, 5, 6);
    bpf_tail_call(ctx, &c_next, 0);
    return 0;
}
char c_license[] SEC("license") = "GPL";
