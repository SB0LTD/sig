/* A Solana program in C: calls, constants, a table of functions, a struct by value, a division of
   doubles by the compiler's library. See ci/test-sbpf-solana-target.sh. */
typedef unsigned char u8;
typedef unsigned long long u64;

extern void sol_log_(const char *text, u64 len);
extern void sol_log_64_(u64, u64, u64, u64, u64);

struct account { u64 lamports; int kind; };

/* Nothing uses it: a program may have no variable that it can write. */
int unused_variable = 5;

static __attribute__((noinline)) u64 fee(struct account a) { return a.lamports / 100 + (u64)a.kind; }
static __attribute__((noinline)) u64 none(struct account a) { return a.kind == 9; }
static u64 (*const rules[])(struct account) = { fee, none };

static __attribute__((noinline)) u64 sum(u64 a, u64 b, u64 c, u64 d, u64 e, u64 f, u64 g) { return a - b + c - d + e - f + g; }

u64 entrypoint(const u8 *input) {
    struct account a = { *(const u64 *)input, input[8] };
    sol_log_("hello from C", 12);
    if (input[9] == 77) __builtin_trap();
    double share = (double)a.lamports / 3.0;
    sol_log_64_(rules[input[10] & 1](a), sum(1, 2, 3, 4, 5, 6, a.lamports), (u64)share, 0, 0);
    return 0;
}
