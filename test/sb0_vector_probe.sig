//! Native executable regression for `@Vector` on aarch64-sb0. The backend used to stop at the first vector
//! operation (`bad xor @Vector(16, u8)`, `unimplemented splat`, `unimplemented reduce`, `bad bit_cast u16
//! @Vector(16, bool)`, `CallAbiIterator.param(@Vector(16, u8))`, `FieldPartIterator.next(@Vector(4, u32))`),
//! so ZPM's scan kernels (`liveMask`, `offsetMask`: compare a loaded chunk with a splat, bit cast the bool
//! vector to an integer mask) only ran on LLVM.
//!
//! Covered: vectors as `noinline` parameters and results (8 and 16 byte vectors in SIMD registers, others
//! in general registers or by reference), loads from and stores to arrays (`values[i..][0..n].*`), every
//! arithmetic/bitwise/shift/comparison operator, `@splat`, `@reduce` with every operator, `@select`,
//! `@shuffle`, bool vectors bit cast to and from integers, element reads and writes with comptime and
//! run-time indices, float vectors, and vectors of 1 to 512 bytes. Expected values are computed with
//! scalar loops on arrays in this file; the same file runs as a host `test` with LLVM.
//!
//! Build with -target aarch64-sb0 --script test/sb0_runner.ld and boot on QEMU virt. Success is the
//! runtime marker SB0-VECTOR-PASS; a mismatch prints SB0-VECTOR-FAIL <case>.
const std = @import("std");
const builtin = @import("builtin");

const is_sb0 = builtin.cpu.arch == .aarch64;

pub const panic = if (is_sb0) std.debug.no_panic else std.debug.FullPanic(std.debug.defaultPanic);

// ---- platform ----------------------------------------------------------------------------------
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
        if (failed_cases != 0) park();
        write("SB0-VECTOR-PASS\n");
        park();
    }
} else struct {};

pub const mainNative = platform.mainNative;
comptime {
    if (is_sb0) _ = @import("sb0_probe_boot.sig");
}

var failed_cases: u32 = 0;
var checked_cases: u32 = 0;

fn check(comptime name: []const u8, ok: bool) void {
    checked_cases += 1;
    if (ok) return;
    failed_cases += 1;
    if (failed_cases <= 16) write("SB0-VECTOR-FAIL " ++ name ++ "\n");
}

var rng_state: u64 = 0x2545_f491_4f6c_dd1d;

fn nextRandom() u64 {
    var x = rng_state;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    rng_state = x;
    return x *% 0x9e37_79b9_7f4a_7c15;
}

fn fill(comptime T: type, out: []T) void {
    const U = @Int(.unsigned, @bitSizeOf(T));
    for (out) |*v| v.* = @bitCast(@as(U, @truncate(nextRandom())));
}

// ---- operations under test (noinline: vectors cross calls) -----------------------------------------
fn Ops(comptime T: type, comptime n: usize) type {
    return struct {
        const V = @Vector(n, T);
        noinline fn add(a: V, b: V) V {
            return a +% b;
        }
        noinline fn sub(a: V, b: V) V {
            return a -% b;
        }
        noinline fn mul(a: V, b: V) V {
            return a *% b;
        }
        noinline fn bitXor(a: V, b: V) V {
            return a ^ b;
        }
        noinline fn bitAnd(a: V, b: V) V {
            return a & b;
        }
        noinline fn bitOr(a: V, b: V) V {
            return a | b;
        }
        noinline fn bitNot(a: V) V {
            return ~a;
        }
        noinline fn shr(a: V) V {
            return a >> @splat(3);
        }
        noinline fn min(a: V, b: V) V {
            return @min(a, b);
        }
        noinline fn max(a: V, b: V) V {
            return @max(a, b);
        }
        noinline fn lt(a: V, b: V) @Vector(n, bool) {
            return a < b;
        }
        noinline fn eqSplat(a: V, k: T) @Vector(n, bool) {
            return a == @as(V, @splat(k));
        }
        noinline fn pick(mask: @Vector(n, bool), a: V, b: V) V {
            return @select(T, mask, a, b);
        }
        noinline fn sum(a: V) T {
            return @reduce(.Add, a);
        }
        noinline fn reduceXor(a: V) T {
            return @reduce(.Xor, a);
        }
        noinline fn reduceAnd(a: V) T {
            return @reduce(.And, a);
        }
        noinline fn reduceOr(a: V) T {
            return @reduce(.Or, a);
        }
        noinline fn reduceMin(a: V) T {
            return @reduce(.Min, a);
        }
        noinline fn reduceMax(a: V) T {
            return @reduce(.Max, a);
        }
        noinline fn reverse(a: V) V {
            comptime var mask: [n]i32 = undefined;
            inline for (0..n) |i| mask[i] = n - 1 - i;
            return @shuffle(T, a, undefined, mask);
        }
        noinline fn load(values: []const T, start: usize) V {
            return values[start..][0..n].*;
        }
        noinline fn store(out: []T, v: V) void {
            out[0..n].* = v;
        }
        noinline fn elem(v: V, i: usize) T {
            const array: [n]T = v;
            return array[i];
        }
        noinline fn setElems(v: V, x: T) V {
            var r = v;
            r[0] = x;
            r[n - 1] = x +% 1;
            return r;
        }
    };
}

fn runType(comptime T: type, comptime n: usize, comptime name: []const u8) void {
    const O = Ops(T, n);
    var round: usize = 0;
    while (round < 8) : (round += 1) {
        var a: [n]T = undefined;
        var b: [n]T = undefined;
        fill(T, &a);
        fill(T, &b);
        if (round == 0) {
            a = @splat(0);
            b[0] = 0;
        }
        if (round == 1) a = b;
        const va: O.V = O.load(&a, 0);
        const vb: O.V = O.load(&b, 0);
        var out: [n]T = undefined;

        var want: [n]T = undefined;
        for (0..n) |i| want[i] = a[i] +% b[i];
        O.store(&out, O.add(va, vb));
        check(name ++ " add", std.mem.eql(T, &out, &want));
        for (0..n) |i| want[i] = a[i] -% b[i];
        O.store(&out, O.sub(va, vb));
        check(name ++ " sub", std.mem.eql(T, &out, &want));
        for (0..n) |i| want[i] = a[i] *% b[i];
        O.store(&out, O.mul(va, vb));
        check(name ++ " mul", std.mem.eql(T, &out, &want));
        for (0..n) |i| want[i] = a[i] ^ b[i];
        O.store(&out, O.bitXor(va, vb));
        check(name ++ " xor", std.mem.eql(T, &out, &want));
        for (0..n) |i| want[i] = a[i] & b[i];
        O.store(&out, O.bitAnd(va, vb));
        check(name ++ " and", std.mem.eql(T, &out, &want));
        for (0..n) |i| want[i] = a[i] | b[i];
        O.store(&out, O.bitOr(va, vb));
        check(name ++ " or", std.mem.eql(T, &out, &want));
        for (0..n) |i| want[i] = ~a[i];
        O.store(&out, O.bitNot(va));
        check(name ++ " not", std.mem.eql(T, &out, &want));
        for (0..n) |i| want[i] = a[i] >> 3;
        O.store(&out, O.shr(va));
        check(name ++ " shr", std.mem.eql(T, &out, &want));
        for (0..n) |i| want[i] = @min(a[i], b[i]);
        O.store(&out, O.min(va, vb));
        check(name ++ " min", std.mem.eql(T, &out, &want));
        for (0..n) |i| want[i] = @max(a[i], b[i]);
        O.store(&out, O.max(va, vb));
        check(name ++ " max", std.mem.eql(T, &out, &want));

        // comparisons, bool vectors as integer masks, @select
        const Mask = @Int(.unsigned, n);
        var want_mask: Mask = 0;
        for (0..n) |i| if (a[i] < b[i]) {
            want_mask |= @as(Mask, 1) << @intCast(i);
        };
        const lt_vec = O.lt(va, vb);
        const lt_mask: Mask = @bitCast(lt_vec);
        check(name ++ " lt mask", lt_mask == want_mask);
        const k = a[round % n];
        var eq_mask: Mask = 0;
        for (0..n) |i| if (a[i] == k) {
            eq_mask |= @as(Mask, 1) << @intCast(i);
        };
        check(name ++ " eq splat mask", @as(Mask, @bitCast(O.eqSplat(va, k))) == eq_mask);
        for (0..n) |i| want[i] = if (a[i] < b[i]) a[i] else b[i];
        O.store(&out, O.pick(lt_vec, va, vb));
        check(name ++ " select", std.mem.eql(T, &out, &want));
        const from_mask: @Vector(n, bool) = @bitCast(want_mask);
        O.store(&out, O.pick(from_mask, va, vb));
        check(name ++ " select from int mask", std.mem.eql(T, &out, &want));

        // reductions
        var total: T = 0;
        var x: T = 0;
        var all: T = ~@as(T, 0);
        var any: T = 0;
        var lo: T = a[0];
        var hi: T = a[0];
        for (a) |v| {
            total +%= v;
            x ^= v;
            all &= v;
            any |= v;
            lo = @min(lo, v);
            hi = @max(hi, v);
        }
        check(name ++ " reduce add", O.sum(va) == total);
        check(name ++ " reduce xor", O.reduceXor(va) == x);
        check(name ++ " reduce and", O.reduceAnd(va) == all);
        check(name ++ " reduce or", O.reduceOr(va) == any);
        check(name ++ " reduce min", O.reduceMin(va) == lo);
        check(name ++ " reduce max", O.reduceMax(va) == hi);

        // shuffle, elements
        for (0..n) |i| want[i] = a[n - 1 - i];
        O.store(&out, O.reverse(va));
        check(name ++ " shuffle", std.mem.eql(T, &out, &want));
        const index = @as(usize, @truncate(nextRandom())) % n;
        check(name ++ " runtime elem", O.elem(va, index) == a[index]);
        want = a;
        want[0] = b[0];
        want[n - 1] = b[0] +% 1;
        O.store(&out, O.setElems(va, b[0]));
        check(name ++ " comptime elem set", std.mem.eql(T, &out, &want));
        // splat
        for (0..n) |i| want[i] = k;
        O.store(&out, @as(O.V, @splat(k)));
        check(name ++ " splat", std.mem.eql(T, &out, &want));
    }
}

// The ZPM scan kernel shape (exec.sig `offsetMask`, `liveMask`).
noinline fn offsetMask(comptime T: type, values: [*]const T, start: usize, count: usize, k: T) u64 {
    var mask: u64 = 0;
    var i: usize = 0;
    const lanes = 64 / @sizeOf(T);
    const Bits = @Int(.unsigned, lanes);
    const rhs: @Vector(lanes, T) = @splat(k);
    while (i + lanes <= count) : (i += lanes) {
        const chunk: @Vector(lanes, T) = values[start + i ..][0..lanes].*;
        const bits: Bits = @bitCast(chunk < rhs);
        mask |= @as(u64, bits) << @intCast(i);
    }
    while (i < count) : (i += 1) mask |= @as(u64, @intFromBool(values[start + i] < k)) << @intCast(i);
    return mask;
}

noinline fn liveMask(live: [*]const u8, start: usize, count: usize) u64 {
    var mask: u64 = 0;
    var i: usize = 0;
    const zero: @Vector(8, u8) = @splat(0);
    while (i + 8 <= count) : (i += 8) {
        const flags: @Vector(8, u8) = live[start + i ..][0..8].*;
        const bits: u8 = @bitCast(flags != zero);
        mask |= @as(u64, bits) << @intCast(i);
    }
    while (i < count) : (i += 1) mask |= @as(u64, @intFromBool(live[start + i] != 0)) << @intCast(i);
    return mask;
}

fn runKernels() void {
    var values16: [80]u16 = undefined;
    var values64: [70]u64 = undefined;
    var live: [70]u8 = undefined;
    var round: usize = 0;
    while (round < 16) : (round += 1) {
        fill(u16, &values16);
        fill(u64, &values64);
        fill(u8, &live);
        for (&live) |*v| v.* &= 1;
        const k16: u16 = @truncate(nextRandom());
        const k64: u64 = nextRandom();
        const start = round % 5;
        const count = 64 - round % 3;
        var want16: u64 = 0;
        var want64: u64 = 0;
        var want_live: u64 = 0;
        for (0..count) |i| {
            if (values16[start + i] < k16) want16 |= @as(u64, 1) << @intCast(i);
            if (values64[start + i] < k64) want64 |= @as(u64, 1) << @intCast(i);
            if (live[start + i] != 0) want_live |= @as(u64, 1) << @intCast(i);
        }
        check("offsetMask u16", offsetMask(u16, &values16, start, count, k16) == want16);
        check("offsetMask u64", offsetMask(u64, &values64, start, count, k64) == want64);
        check("liveMask", liveMask(&live, start, count) == want_live);
    }
}

// Bit-packed vectors: elements of 1 to 7 bits (`v >> @splat(3)` makes a vector of u3 shift amounts),
// written and read at run-time indices.
/// Vectors take only comptime indices; a run-time index goes through the array (a bit-packed
/// vector is unpacked on the way).
fn elemAt(comptime T: type, comptime n: usize, v: @Vector(n, T), i: usize) T {
    const array: [n]T = v;
    return array[i];
}

/// Element `perm[i]` of `0..n`: a fixed shuffled order, so writes land next to already written neighbours.
fn permutation(comptime n: usize) [n]usize {
    var order: [n]usize = undefined;
    for (&order, 0..) |*o, i| o.* = i;
    var state: u64 = 0x1234_5678;
    var i: usize = n;
    while (i > 1) {
        i -= 1;
        state = state *% 6364136223846793005 +% 1442695040888963407;
        const j: usize = @intCast((state >> 33) % (i + 1));
        const t = order[i];
        order[i] = order[j];
        order[j] = t;
    }
    return order;
}

noinline fn packedRoundTrip(comptime T: type, comptime n: usize, values: *const [n]T, index: usize) bool {
    @setEvalBranchQuota(100_000);
    var v: @Vector(n, T) = @splat(0);
    // element writes through vector element pointers (comptime indices), in a shuffled order
    inline for (comptime permutation(n)) |i| v[i] = values[i];
    const array: [n]T = v;
    for (0..n) |i| if (array[i] != values[i]) return false;
    // element reads at run-time indices
    var sum: i64 = 0;
    for (0..n) |i| sum += elemAt(T, n, v, i);
    var want: i64 = 0;
    for (values) |x| want += x;
    return sum == want and elemAt(T, n, v, index) == values[index];
}

fn runPacked(comptime T: type, comptime n: usize, comptime name: []const u8) void {
    var round: usize = 0;
    while (round < 8) : (round += 1) {
        var values: [n]T = undefined;
        fill(T, &values);
        check(name ++ " packed elements", packedRoundTrip(T, n, &values, @intCast(nextRandom() % n)));
    }
    // a constant vector of non-byte elements, and a literal from run-time elements
    const k: @Vector(5, T) = .{ 1, 0, 1, 1, 0 };
    var a: [5]T = k;
    check(name ++ " packed constant", a[0] == 1 and a[1] == 0 and a[2] == 1 and a[3] == 1 and a[4] == 0);
    a[4] = a[0];
    const lit: @Vector(5, T) = .{ a[4], a[3], a[2], a[1], a[0] };
    const back: [5]T = lit;
    check(name ++ " packed literal", back[0] == 1 and back[1] == 1 and back[2] == 1 and back[3] == 0 and back[4] == 1);
}

// Float vectors: a multiply-add and a comparison.
noinline fn axpy(a: @Vector(4, f32), x: @Vector(4, f32), y: @Vector(4, f32)) @Vector(4, f32) {
    return a * x + y;
}

fn runFloat() void {
    const a: [4]f32 = .{ 1.5, -2.0, 0.25, 8.0 };
    const x: [4]f32 = .{ 2.0, 3.0, -4.0, 0.5 };
    const y: [4]f32 = .{ 0.5, 1.0, 1.0, -4.0 };
    const r: [4]f32 = axpy(a, x, y);
    var ok = true;
    for (0..4) |i| ok = ok and r[i] == a[i] * x[i] + y[i];
    check("f32 axpy", ok);
    const big: @Vector(4, f32) = r;
    const positive: u4 = @bitCast(big > @as(@Vector(4, f32), @splat(0)));
    var want: u4 = 0;
    for (0..4) |i| if (r[i] > 0) {
        want |= @as(u4, 1) << @intCast(i);
    };
    check("f32 compare mask", positive == want);
}

fn runAll() void {
    runType(u8, 16, "u8x16");
    runType(u8, 8, "u8x8");
    runType(u16, 8, "u16x8");
    runType(u32, 4, "u32x4");
    runType(i32, 4, "i32x4");
    runType(u64, 2, "u64x2");
    runType(u8, 4, "u8x4");
    runType(u16, 3, "u16x3");
    runType(u32, 8, "u32x8");
    runType(i16, 32, "i16x32");
    runType(u64, 8, "u64x8");
    runType(u8, 64, "u8x64");
    runType(u64, 64, "u64x64");
    runPacked(u3, 16, "u3x16");
    runPacked(i5, 13, "i5x13");
    runPacked(u7, 40, "u7x40");
    runPacked(u1, 9, "u1x9");
    runPacked(i2, 33, "i2x33");
    runPacked(u4, 3, "u4x3");
    runKernels();
    runFloat();
}

test "the vector operations agree with the scalar reference" {
    runAll();
    try std.testing.expectEqual(@as(u32, 0), failed_cases);
}
