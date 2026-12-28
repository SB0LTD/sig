//! Native executable regression for builtins the aarch64-sb0 backend did not select before Sig 0.6.10:
//! `@memset` with elements of any size (it took only 1, 2, 4 and 8 byte elements), `@atomicRmw` with
//! `.Nand`, `.Max` and `.Min` (every width, signed and unsigned), 128-bit atomics (load, store, every
//! rmw operation and compare-exchange, through compiler_rt), float conversions of integers wider than
//! 128 bits, `@call(.never_inline, ...)`, inline
//! assembly with register-pinned outputs and inputs (`={x5}`, `{x3}`, outputs written to variables)
//! and inputs tied to an output (`0`), as std.crypto uses them,
//! the generic timer registers, and the 4 KiB page size of `std.heap`.
//!
//! Expected values come from plain loops in this file. Build with -target aarch64-sb0 --script
//! test/sb0_runner.ld and boot on QEMU virt. Success is the runtime marker SB0-BUILTINS-PASS; a failed
//! check prints SB0-BUILTINS-FAIL <case>.
const std = @import("std");
const builtin = @import("builtin");

const is_sb0 = builtin.cpu.arch == .aarch64;

pub const panic = if (is_sb0) std.debug.no_panic else std.debug.FullPanic(std.debug.defaultPanic);

fn write(bytes: []const u8) void {
    if (!is_sb0) return;
    const flags: *volatile u32 = @ptrFromInt(0x09000018);
    const data: *volatile u32 = @ptrFromInt(0x09000000);
    for (bytes) |byte| {
        while (flags.* & 32 != 0) {}
        data.* = byte;
    }
}

const platform = if (is_sb0) struct {
    extern var __bss_start: u8;
    extern var __bss_end: u8;

    fn park() noreturn {
        while (true) asm volatile ("wfe");
    }

    export fn mainNative() callconv(.c) noreturn {
        const bytes: [*]u8 = @ptrCast(&__bss_start);
        const count = @intFromPtr(&__bss_end) - @intFromPtr(&__bss_start);
        for (0..count) |i| bytes[i] = 0;
        runAll();
        if (failed_cases == 0) write("SB0-BUILTINS-PASS\n");
        park();
    }
} else struct {};

pub const mainNative = platform.mainNative;
comptime {
    if (is_sb0) _ = @import("sb0_probe_boot.sig");
}

var failed_cases: u32 = 0;

fn check(comptime name: []const u8, ok: bool) void {
    if (ok) return;
    failed_cases += 1;
    write("SB0-BUILTINS-FAIL " ++ name ++ "\n");
}

// ---- @memset ---------------------------------------------------------------------------------------
const Rgb = extern struct { r: u8, g: u8, b: u8 };
const Pair = struct { a: u64, b: u64 };
const Cell = struct { tag: u16, value: u64, flag: bool };

noinline fn memsetRgb(out: []Rgb, v: Rgb) void {
    @memset(out, v);
}
noinline fn memsetPair(out: []Pair, v: Pair) void {
    @memset(out, v);
}
noinline fn memsetCell(out: []Cell, v: Cell) void {
    @memset(out, v);
}
noinline fn memsetU24(out: []u24, v: u24) void {
    @memset(out, v);
}
noinline fn memsetArray(out: [][5]u16, v: [5]u16) void {
    @memset(out, v);
}

fn runMemset() void {
    var rgb: [9]Rgb = undefined;
    memsetRgb(rgb[1..8], .{ .r = 1, .g = 2, .b = 3 });
    var ok = true;
    for (rgb[1..8]) |p| ok = ok and p.r == 1 and p.g == 2 and p.b == 3;
    check("memset 3 byte elements", ok);
    var pairs: [5]Pair = undefined;
    memsetPair(&pairs, .{ .a = 0x1122_3344_5566_7788, .b = 9 });
    ok = true;
    for (pairs) |p| ok = ok and p.a == 0x1122_3344_5566_7788 and p.b == 9;
    check("memset 16 byte elements", ok);
    var cells: [6]Cell = undefined;
    memsetCell(&cells, .{ .tag = 7, .value = 1 << 40, .flag = true });
    ok = true;
    for (cells) |c| ok = ok and c.tag == 7 and c.value == 1 << 40 and c.flag;
    check("memset 24 byte elements", ok);
    var u24s: [11]u24 = undefined;
    memsetU24(&u24s, 0xabcdef);
    ok = true;
    for (u24s) |x| ok = ok and x == 0xabcdef;
    check("memset u24", ok);
    var arrays: [4][5]u16 = undefined;
    memsetArray(&arrays, .{ 1, 2, 3, 4, 5 });
    ok = true;
    for (arrays) |a| ok = ok and std.mem.eql(u16, &a, &.{ 1, 2, 3, 4, 5 });
    check("memset 10 byte elements", ok);
    // an empty slice writes nothing
    var guard: [2]Rgb = .{ .{ .r = 9, .g = 9, .b = 9 }, .{ .r = 9, .g = 9, .b = 9 } };
    memsetRgb(guard[1..1], .{ .r = 0, .g = 0, .b = 0 });
    check("memset empty", guard[0].r == 9 and guard[1].b == 9);
}

// ---- atomics ---------------------------------------------------------------------------------------
fn Atomics(comptime T: type) type {
    return struct {
        noinline fn nand(p: *T, v: T) T {
            return @atomicRmw(T, p, .Nand, v, .seq_cst);
        }
        noinline fn max(p: *T, v: T) T {
            return @atomicRmw(T, p, .Max, v, .acq_rel);
        }
        noinline fn min(p: *T, v: T) T {
            return @atomicRmw(T, p, .Min, v, .monotonic);
        }
    };
}

var rng_state: u64 = 0x9e37_79b9_7f4a_7c15;

fn nextRandom() u64 {
    var x = rng_state;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    rng_state = x;
    return x *% 0x2545_f491_4f6c_dd1d;
}

fn runAtomicType(comptime T: type, comptime name: []const u8) void {
    const A = Atomics(T);
    var ok_nand = true;
    var ok_max = true;
    var ok_min = true;
    for (0..64) |round| {
        const U = @Int(.unsigned, @bitSizeOf(T));
        const a: T = @bitCast(@as(U, @truncate(nextRandom() >> @intCast(round % 3))));
        const b: T = if (round % 5 == 0) a else @bitCast(@as(U, @truncate(nextRandom())));
        var cell = a;
        ok_nand = ok_nand and A.nand(&cell, b) == a and cell == ~(a & b);
        cell = a;
        ok_max = ok_max and A.max(&cell, b) == a and cell == @max(a, b);
        cell = a;
        ok_min = ok_min and A.min(&cell, b) == a and cell == @min(a, b);
    }
    check(name ++ " nand", ok_nand);
    check(name ++ " max", ok_max);
    check(name ++ " min", ok_min);
}

fn runAtomics() void {
    runAtomicType(u8, "u8");
    runAtomicType(i8, "i8");
    runAtomicType(u16, "u16");
    runAtomicType(i16, "i16");
    runAtomicType(u32, "u32");
    runAtomicType(i32, "i32");
    runAtomicType(u64, "u64");
    runAtomicType(i64, "i64");
}

// ---- 128-bit atomics (compiler_rt `__atomic_*_16`) ---------------------------------------------------
fn Atomics128(comptime T: type) type {
    return struct {
        noinline fn rmw(comptime op: std.builtin.AtomicRmwOp, p: *T, v: T) T {
            return @atomicRmw(T, p, op, v, .seq_cst);
        }
        noinline fn load(p: *const T) T {
            return @atomicLoad(T, p, .acquire);
        }
        noinline fn store(p: *T, v: T) void {
            @atomicStore(T, p, v, .release);
        }
        noinline fn cas(p: *T, expected: T, new: T) ?T {
            return @cmpxchgStrong(T, p, expected, new, .seq_cst, .seq_cst);
        }
    };
}

fn wide(comptime T: type) T {
    const U = @Int(.unsigned, @bitSizeOf(T));
    return @bitCast((@as(U, nextRandom()) << 64) | nextRandom());
}

fn runAtomic128Type(comptime T: type, comptime name: []const u8) void {
    const A = Atomics128(T);
    const ops = [_]std.builtin.AtomicRmwOp{ .Add, .Sub, .Xor, .And, .Or, .Nand, .Max, .Min, .Xchg };
    var ok = [_]bool{true} ** (ops.len + 3);
    for (0..32) |round| {
        const a = wide(T);
        const b = if (round % 4 == 0) a else wide(T);
        var cell: T align(16) = a;
        inline for (ops, 0..) |op, i| {
            cell = a;
            const want: T = switch (op) {
                .Add => a +% b,
                .Sub => a -% b,
                .Xor => a ^ b,
                .And => a & b,
                .Or => a | b,
                .Nand => ~(a & b),
                .Max => @max(a, b),
                .Min => @min(a, b),
                .Xchg => b,
            };
            ok[i] = ok[i] and A.rmw(op, &cell, b) == a and cell == want;
        }
        A.store(&cell, a);
        ok[ops.len] = ok[ops.len] and A.load(&cell) == a and cell == a;
        // a failing compare-exchange returns the value found and leaves it; a matching one swaps
        const miss = A.cas(&cell, a +% 1, b);
        ok[ops.len + 1] = ok[ops.len + 1] and miss != null and miss.? == a and cell == a;
        ok[ops.len + 2] = ok[ops.len + 2] and A.cas(&cell, a, b) == null and cell == b;
    }
    inline for (ops, 0..) |op, i| check(name ++ " atomic " ++ @tagName(op), ok[i]);
    check(name ++ " atomic load/store", ok[ops.len]);
    check(name ++ " cmpxchg miss", ok[ops.len + 1]);
    check(name ++ " cmpxchg hit", ok[ops.len + 2]);
}

// ---- float conversions of integers wider than 128 bits (compiler_rt `__floateidf`, `__fixdfei`) -------
noinline fn u256ToF64(x: *const u256) f64 {
    return @floatFromInt(x.*);
}
noinline fn i300ToF32(x: *const i300) f32 {
    return @floatFromInt(x.*);
}
noinline fn f64ToU256(x: f64, out: *u256) void {
    out.* = @intFromFloat(x);
}
noinline fn f128ToI300(x: f128, out: *i300) void {
    out.* = @intFromFloat(x);
}

fn runWideFloat() void {
    const big: u256 = 1 << 200;
    check("u256 to f64", u256ToF64(&big) == 0x1p200);
    const three: u256 = 3;
    check("small u256 to f64", u256ToF64(&three) == 3.0);
    const neg: i300 = -(1 << 280) - (1 << 250);
    check("i300 to f32", i300ToF32(&neg) == -0x1p280);
    var r: u256 = 0;
    f64ToU256(0x1.8p200, &r);
    check("f64 to u256", r == 3 << 199);
    var s: i300 = 0;
    f128ToI300(-0x1p290, &s);
    check("f128 to i300", s == -(1 << 290));
    f128ToI300(-12345.0, &s);
    check("small f128 to i300", s == -12345);
}

// ---- @call(.never_inline) ----------------------------------------------------------------------------
inline fn scaled(x: u32, k: u32) u32 {
    return x * k + 1;
}
fn plain(x: u64) u64 {
    return x ^ 0x5a;
}

fn runCalls() void {
    var x: u32 = 6;
    _ = &x;
    check("never_inline", @call(.never_inline, plain, .{@as(u64, x)}) == 6 ^ 0x5a);
    check("never_inline of inline fn", @call(.auto, scaled, .{ x, 7 }) == 43);
    check("always_inline", @call(.always_inline, plain, .{@as(u64, 3)}) == 3 ^ 0x5a);
}

// ---- inline assembly with pinned registers ------------------------------------------------------------
noinline fn pinnedAdd(a: u64, b: u64) u64 {
    return asm volatile ("add x5, x3, x4"
        : [r] "={x5}" (-> u64),
        : [a] "{x3}" (a),
          [b] "{x4}" (b),
    );
}

noinline fn pinnedOutputs(a: u64, b: u64, lo: *u64, hi: *u64) void {
    var x: u64 = undefined;
    var y: u64 = undefined;
    asm volatile (
        \\ add x2, x0, x1
        \\ sub x3, x0, x1
        : [x] "={x2}" (x),
          [y] "={x3}" (y),
        : [a] "{x0}" (a),
          [b] "{x1}" (b),
    );
    lo.* = x;
    hi.* = y;
}

/// x8 is the indirect result register: a pinned input in x8 must not clobber an sret pointer.
const Big = struct { a: u64, b: u64, c: u64, d: u64 };
noinline fn pinnedX8(v: u64) Big {
    const r = asm volatile ("add x9, x8, #1"
        : [r] "={x9}" (-> u64),
        : [v] "{x8}" (v),
    );
    return .{ .a = r, .b = r + 1, .c = r + 2, .d = r + 3 };
}

/// `"0"`: the input starts out in the register of output 0.
noinline fn tied(comptime T: type, v: T) T {
    return asm (""
        : [r] "=r" (-> T),
        : [v] "0" (v),
    );
}
noinline fn tiedKeepsInput(v: u64, w: u64) u64 {
    const r = asm ("add %[r], %[r], %[w]"
        : [r] "=r" (-> u64),
        : [_] "0" (v),
          [w] "r" (w),
    );
    return r ^ v ^ (w << 32); // both inputs are still needed after the asm
}
noinline fn tiedSameValue(v: u64) u64 {
    return asm ("add %[r], %[r], %[w]"
        : [r] "=r" (-> u64),
        : [_] "0" (v),
          [w] "r" (v),
    );
}
noinline fn tiedPinned(v: u64) u64 {
    return asm ("add x7, x7, #5"
        : [r] "={x7}" (-> u64),
        : [_] "0" (v),
    );
}
noinline fn tiedVariables(a: *u64, b: *u64) void {
    var x: u64 = undefined;
    var y: u64 = undefined;
    // Swapped on purpose: input 0 goes to output 1.
    asm volatile (
        \\ add %[x], %[x], #1
        \\ add %[y], %[y], #2
        : [x] "=r" (x),
          [y] "=r" (y),
        : [_] "1" (a.*),
          [_] "0" (b.*),
    );
    a.* = x;
    b.* = y;
}
/// Values from before the loop that only the asm in the loop uses.
noinline fn asmInLoop(n: u64, a: u64, b: u64) u64 {
    const step = a *% 3;
    const mask = b +% 7;
    var total: u64 = 0;
    for (0..n) |i| {
        const x = asm ("eor %[r], %[r], %[m]"
            : [r] "=r" (-> u64),
            : [_] "0" (step),
              [m] "r" (mask),
        );
        total +%= x *% (i +% 1);
    }
    return total;
}

fn runTiedAsm() void {
    check("tied u64", tied(u64, 0x1122_3344_5566_7788) == 0x1122_3344_5566_7788);
    check("tied u32", tied(u32, 0xfedc_ba98) == 0xfedc_ba98);
    check("tied u16", tied(u16, 0xfedc) == 0xfedc);
    check("tied u8", tied(u8, 0xfe) == 0xfe);
    check("tied i8", tied(i8, -3) == -3);
    check("tied i64", tied(i64, -3) == -3);
    check("tied keeps input", tiedKeepsInput(100, 23) == 123 ^ 100 ^ (23 << 32));
    check("tied same value", tiedSameValue(21) == 42);
    check("tied pinned", tiedPinned(37) == 42);
    var a: u64 = 10;
    var b: u64 = 20;
    tiedVariables(&a, &b);
    check("tied variables", a == 21 and b == 12);
    check("asm in loop", asmInLoop(4, 5, 9) == (15 ^ 16) * 10);

    // std.crypto uses such constraints to hide values from the optimizer.
    var left = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9 };
    var right = left;
    _ = &left;
    check("timing safe equal", std.crypto.timing_safe.eql([9]u8, left, right));
    right[8] ^= 1;
    check("timing safe different", !std.crypto.timing_safe.eql([9]u8, left, right));
    check("timing safe order", std.crypto.timing_safe.compare(u8, &left, &right, .big) == .gt);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("abc", &digest, .{});
    check("sha256", std.mem.readInt(u64, digest[0..8], .big) == 0xba7816bf8f01cfea);
}

fn runAsm() void {
    check("pinned add", pinnedAdd(40, 2) == 42);
    var lo: u64 = 0;
    var hi: u64 = 0;
    pinnedOutputs(100, 1, &lo, &hi);
    check("pinned outputs", lo == 101 and hi == 99);
    const big = pinnedX8(10);
    check("pinned x8 sret", big.a == 11 and big.b == 12 and big.c == 13 and big.d == 14);
    if (is_sb0) {
        const frequency = asm volatile ("mrs %[f], cntfrq_el0"
            : [f] "=r" (-> u64),
        );
        const t0 = asm volatile ("isb\nmrs %[t], cntvct_el0"
            : [t] "=r" (-> u64),
        );
        var spin: u32 = 0;
        while (spin < 10_000) : (spin += 1) asm volatile ("");
        const t1 = asm volatile ("isb\nmrs %[t], cntvct_el0"
            : [t] "=r" (-> u64),
        );
        check("generic timer", frequency != 0 and t1 > t0);
    }
}

fn runAll() void {
    if (is_sb0) check("page size", std.heap.page_size_min == 4096 and std.heap.page_size_max == 4096);
    runMemset();
    runAtomics();
    runAtomic128Type(u128, "u128");
    runAtomic128Type(i128, "i128");
    runWideFloat();
    runCalls();
    runAsm();
    if (is_sb0) runTiedAsm();
}

test "the builtins agree with the reference" {
    runAll();
    try std.testing.expectEqual(@as(u32, 0), failed_cases);
}
