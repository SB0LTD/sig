//! Native executable regression for builtins the aarch64-sb0 backend did not select before Sig 0.6.10:
//! `@memset` with elements of any size (it took only 1, 2, 4 and 8 byte elements), `@atomicRmw` with
//! `.Nand`, `.Max` and `.Min` (every width, signed and unsigned), 128-bit atomics (load, store, every
//! rmw operation and compare-exchange, through compiler_rt), float conversions of integers wider than
//! 128 bits, `@call(.never_inline, ...)`, inline
//! assembly with register-pinned outputs and inputs (`={x5}`, `{x3}`, outputs written to variables)
//! and inputs tied to an output (`0`), as std.crypto uses them,
//! structs returned in memory with more parts than registers, the generic timer registers, and the 4 KiB page size of `std.heap`.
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

comptime {
    asm (
        \\.global global_asm_label
        \\global_asm_label:
        \\ret
    );
}
extern fn global_asm_label(value: u64) u64;

fn runTiedAsm() void {
    check("label in global asm", global_asm_label(42) == 42);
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

// ---- structs returned in memory --------------------------------------------------------------------------
/// As many parts as a value can have in registers.
const ManyParts = struct { u64, u24, u64, u8, u48, u64, u32, u16, bool, u64, u40, u64, u56, u64, u32, u64 };
noinline fn manyParts(v: u64) ManyParts {
    return .{
        @truncate(v *% 3),
        @truncate(v *% 5),
        @truncate(v *% 7),
        @truncate(v *% 9),
        @truncate(v *% 11),
        @truncate(v *% 13),
        @truncate(v *% 15),
        @truncate(v *% 17),
        v & 1 == 1,
        @truncate(v *% 21),
        @truncate(v *% 23),
        @truncate(v *% 25),
        @truncate(v *% 27),
        @truncate(v *% 29),
        @truncate(v *% 31),
        @truncate(v *% 33),
    };
}
/// Keeps `n` other values across the call and uses each value once, without a scratch register, so that
/// the most registers are needed right after the call. One of the values of `n` fills them exactly. The
/// slot of the result is so far away that every load from it needs a scratch register: another value
/// must leave its register meanwhile. That is one of the parts themselves if they are used last.
noinline fn useManyParts(comptime n: usize, comptime parts_last: bool, v: u64, keep: *const [24]u64) u64 {
    const k0 = keep[0];
    const k1 = keep[1];
    const k2 = keep[2];
    const k3 = keep[3];
    const k4 = keep[4];
    const k5 = keep[5];
    const k6 = keep[6];
    const k7 = keep[7];
    const k8 = keep[8];
    const k9 = keep[9];
    const k10 = keep[10];
    const k11 = keep[11];
    const k12 = keep[12];
    const k13 = keep[13];
    const k14 = keep[14];
    const k15 = keep[15];
    const k16 = keep[16];
    const k17 = keep[17];
    const k18 = keep[18];
    const k19 = keep[19];
    const k20 = keep[20];
    const k21 = keep[21];
    const k22 = keep[22];
    const k23 = keep[23];
    const r0, const r1, const r2, const r3, const r4, const r5, const r6, const r7, const r8, const r9, const r10, const r11, const r12, const r13, const r14, const r15 = manyParts(v);
    var far: [40000]u8 = undefined;
    const h = if (parts_last) h: {
        const a0 = if (n > 0) k0 -% v else v;
        const a1 = if (n > 1) k1 -% a0 else a0;
        const a2 = if (n > 2) k2 -% a1 else a1;
        const a3 = if (n > 3) k3 -% a2 else a2;
        const a4 = if (n > 4) k4 -% a3 else a3;
        const a5 = if (n > 5) k5 -% a4 else a4;
        const a6 = if (n > 6) k6 -% a5 else a5;
        const a7 = if (n > 7) k7 -% a6 else a6;
        const a8 = if (n > 8) k8 -% a7 else a7;
        const a9 = if (n > 9) k9 -% a8 else a8;
        const a10 = if (n > 10) k10 -% a9 else a9;
        const a11 = if (n > 11) k11 -% a10 else a10;
        const a12 = if (n > 12) k12 -% a11 else a11;
        const a13 = if (n > 13) k13 -% a12 else a12;
        const a14 = if (n > 14) k14 -% a13 else a13;
        const a15 = if (n > 15) k15 -% a14 else a14;
        const a16 = if (n > 16) k16 -% a15 else a15;
        const a17 = if (n > 17) k17 -% a16 else a16;
        const a18 = if (n > 18) k18 -% a17 else a17;
        const a19 = if (n > 19) k19 -% a18 else a18;
        const a20 = if (n > 20) k20 -% a19 else a19;
        const a21 = if (n > 21) k21 -% a20 else a20;
        const a22 = if (n > 22) k22 -% a21 else a21;
        const a23 = if (n > 23) k23 -% a22 else a22;
        const b0 = @as(u64, r0) -% a23;
        const b1 = @as(u64, r1) -% b0;
        const b2 = @as(u64, r2) -% b1;
        const b3 = @as(u64, r3) -% b2;
        const b4 = @as(u64, r4) -% b3;
        const b5 = @as(u64, r5) -% b4;
        const b6 = @as(u64, r6) -% b5;
        const b7 = @as(u64, r7) -% b6;
        const b8 = @as(u64, @intFromBool(r8)) -% b7;
        const b9 = @as(u64, r9) -% b8;
        const b10 = @as(u64, r10) -% b9;
        const b11 = @as(u64, r11) -% b10;
        const b12 = @as(u64, r12) -% b11;
        const b13 = @as(u64, r13) -% b12;
        const b14 = @as(u64, r14) -% b13;
        const b15 = @as(u64, r15) -% b14;
        break :h b15;
    } else h: {
        const a0 = @as(u64, r0) -% v;
        const a1 = @as(u64, r1) -% a0;
        const a2 = @as(u64, r2) -% a1;
        const a3 = @as(u64, r3) -% a2;
        const a4 = @as(u64, r4) -% a3;
        const a5 = @as(u64, r5) -% a4;
        const a6 = @as(u64, r6) -% a5;
        const a7 = @as(u64, r7) -% a6;
        const a8 = @as(u64, @intFromBool(r8)) -% a7;
        const a9 = @as(u64, r9) -% a8;
        const a10 = @as(u64, r10) -% a9;
        const a11 = @as(u64, r11) -% a10;
        const a12 = @as(u64, r12) -% a11;
        const a13 = @as(u64, r13) -% a12;
        const a14 = @as(u64, r14) -% a13;
        const a15 = @as(u64, r15) -% a14;
        const b0 = if (n > 0) k0 -% a15 else a15;
        const b1 = if (n > 1) k1 -% b0 else b0;
        const b2 = if (n > 2) k2 -% b1 else b1;
        const b3 = if (n > 3) k3 -% b2 else b2;
        const b4 = if (n > 4) k4 -% b3 else b3;
        const b5 = if (n > 5) k5 -% b4 else b4;
        const b6 = if (n > 6) k6 -% b5 else b5;
        const b7 = if (n > 7) k7 -% b6 else b6;
        const b8 = if (n > 8) k8 -% b7 else b7;
        const b9 = if (n > 9) k9 -% b8 else b8;
        const b10 = if (n > 10) k10 -% b9 else b9;
        const b11 = if (n > 11) k11 -% b10 else b10;
        const b12 = if (n > 12) k12 -% b11 else b11;
        const b13 = if (n > 13) k13 -% b12 else b12;
        const b14 = if (n > 14) k14 -% b13 else b13;
        const b15 = if (n > 15) k15 -% b14 else b14;
        const b16 = if (n > 16) k16 -% b15 else b15;
        const b17 = if (n > 17) k17 -% b16 else b16;
        const b18 = if (n > 18) k18 -% b17 else b17;
        const b19 = if (n > 19) k19 -% b18 else b18;
        const b20 = if (n > 20) k20 -% b19 else b19;
        const b21 = if (n > 21) k21 -% b20 else b20;
        const b22 = if (n > 22) k22 -% b21 else b21;
        const b23 = if (n > 23) k23 -% b22 else b22;
        break :h b23;
    };
    fillFar(&far, @truncate(h));
    return h +% far[39999];
}
noinline fn fillFar(bytes: []u8, value: u8) void {
    for (bytes) |*byte| @as(*volatile u8, byte).* = value;
}
fn expectManyParts(comptime n: usize, comptime parts_last: bool, v: u64, keep: *const [24]u64) u64 {
    var parts: [16]u64 = undefined;
    inline for (0..16) |i| {
        const T = @typeInfo(ManyParts).@"struct".field_types[i];
        const x: *volatile u64 = &parts[i];
        x.* = if (T == bool) v & 1 else (v *% (2 * i + 3)) & std.math.maxInt(T);
    }
    var h: u64 = v;
    if (parts_last) for (keep[0..n]) |x| {
        h = x -% h;
    };
    for (parts) |x| h = x -% h;
    if (!parts_last) for (keep[0..n]) |x| {
        h = x -% h;
    };
    return h +% (h & 0xff);
}

fn runReturnedStructs() void {
    var keep: [24]u64 = undefined;
    for (&keep, 0..) |*k, i| @as(*volatile u64, k).* = (i + 1) *% 0x9e37_79b9_7f4a_7c15;
    var ok = true;
    for ([_]u64{ 0, 1, 0x8182_8384_8586_8788, 0xffff_ffff_ffff_ffff }) |v| {
        inline for (0..24) |n| inline for (.{ false, true }) |parts_last| {
            ok = ok and useManyParts(n, parts_last, v, &keep) == expectManyParts(n, parts_last, v, &keep);
        };
    }
    check("returned struct with many parts", ok);
}

fn runAll() void {
    if (is_sb0) check("page size", std.heap.page_size_min == 4096 and std.heap.page_size_max == 4096);
    runMemset();
    runAtomics();
    runAtomic128Type(u128, "u128");
    runAtomic128Type(i128, "i128");
    runWideFloat();
    runCalls();
    runReturnedStructs();
    runAsm();
    if (is_sb0) runTiedAsm();
}

test "the builtins agree with the reference" {
    runAll();
    try std.testing.expectEqual(@as(u32, 0), failed_cases);
}
