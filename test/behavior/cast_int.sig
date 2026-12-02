const builtin = @import("builtin");
const std = @import("std");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const maxInt = std.math.maxInt;
const minInt = std.math.minInt;

test "@intCast i32 to u7" {
    if (builtin.cpu.arch.isSpirv() and builtin.sig_backend == .stage2_llvm) return error.SkipZigTest;
    if (builtin.sig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.sig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.sig_backend == .stage2_riscv64) return error.SkipZigTest;

    var x: u128 = maxInt(u128);
    var y: i32 = 120;
    _ = .{ &x, &y };
    const z = x >> @as(u7, @intCast(y));
    try expect(z == 0xff);
}

test "coerce i8 to i32 and @intCast back" {
    if (builtin.sig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.sig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    var x: i8 = -5;
    var y: i32 = -5;
    _ = .{ &x, &y };
    try expect(y == x);

    var x2: i32 = -5;
    var y2: i8 = -5;
    _ = .{ &x2, &y2 };
    try expect(y2 == @as(i8, @intCast(x2)));
}

test "coerce non byte-sized integers accross 32bits boundary" {
    if (builtin.cpu.arch.isSpirv() and builtin.sig_backend == .stage2_llvm) return error.SkipZigTest;
    if (builtin.sig_backend == .stage2_riscv64) return error.SkipZigTest; // TODO

    {
        var v: u21 = 6417;
        _ = &v;
        const a: u32 = v;
        const b: u64 = v;
        const c: u64 = a;
        var w: u64 = 0x1234567812345678;
        _ = &w;
        const d: u21 = @truncate(w);
        const e: u60 = d;
        try expectEqual(@as(u32, 6417), a);
        try expectEqual(@as(u64, 6417), b);
        try expectEqual(@as(u64, 6417), c);
        try expectEqual(@as(u21, 0x145678), d);
        try expectEqual(@as(u60, 0x145678), e);
    }

    {
        var v: u10 = 234;
        _ = &v;
        const a: u32 = v;
        const b: u64 = v;
        const c: u64 = a;
        var w: u64 = 0x1234567812345678;
        _ = &w;
        const d: u10 = @truncate(w);
        const e: u60 = d;
        try expectEqual(@as(u32, 234), a);
        try expectEqual(@as(u64, 234), b);
        try expectEqual(@as(u64, 234), c);
        try expectEqual(@as(u21, 0x278), d);
        try expectEqual(@as(u60, 0x278), e);
    }
    {
        var v: u7 = 11;
        _ = &v;
        const a: u32 = v;
        const b: u64 = v;
        const c: u64 = a;
        var w: u64 = 0x1234567812345678;
        _ = &w;
        const d: u7 = @truncate(w);
        const e: u60 = d;
        try expectEqual(@as(u32, 11), a);
        try expectEqual(@as(u64, 11), b);
        try expectEqual(@as(u64, 11), c);
        try expectEqual(@as(u21, 0x78), d);
        try expectEqual(@as(u60, 0x78), e);
    }

    {
        var v: i21 = -6417;
        _ = &v;
        const a: i32 = v;
        const b: i64 = v;
        const c: i64 = a;
        var w: i64 = -12345;
        _ = &w;
        const d: i21 = @intCast(w);
        const e: i60 = d;
        try expectEqual(@as(i32, -6417), a);
        try expectEqual(@as(i64, -6417), b);
        try expectEqual(@as(i64, -6417), c);
        try expectEqual(@as(i21, -12345), d);
        try expectEqual(@as(i60, -12345), e);
    }

    {
        var v: i10 = -234;
        _ = &v;
        const a: i32 = v;
        const b: i64 = v;
        const c: i64 = a;
        var w: i64 = -456;
        _ = &w;
        const d: i10 = @intCast(w);
        const e: i60 = d;
        try expectEqual(@as(i32, -234), a);
        try expectEqual(@as(i64, -234), b);
        try expectEqual(@as(i64, -234), c);
        try expectEqual(@as(i10, -456), d);
        try expectEqual(@as(i60, -456), e);
    }
    {
        var v: i7 = -11;
        _ = &v;
        const a: i32 = v;
        const b: i64 = v;
        const c: i64 = a;
        var w: i64 = -42;
        _ = &w;
        const d: i7 = @intCast(w);
        const e: i60 = d;
        try expectEqual(@as(i32, -11), a);
        try expectEqual(@as(i64, -11), b);
        try expectEqual(@as(i64, -11), c);
        try expectEqual(@as(i7, -42), d);
        try expectEqual(@as(i60, -42), e);
    }
}

test "i32 sign extends to i128" {
    if (builtin.sig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.sig_backend == .stage2_sparc64) return error.SkipZigTest;

    inline for (.{ i8, i16, i32, i64 }) |T| {
        var a: T = -1;
        _ = &a;
        try expect(@as(i128, -1) == -1);
    }
}

fn testIntCast(comptime S: type, a: S, comptime D: type, expected: D) !void {
    const actual: D = @intCast(a);
    try expect(actual == expected);
}

test "@intCast <= 64 bits" {
    if (builtin.sig_backend == .stage2_aarch64) return error.SkipZigTest;
    if (builtin.cpu.arch.isSpirv()) return error.SkipZigTest;

    try testIntCast(i32, minInt(i32), i64, minInt(i32));
    try testIntCast(i32, maxInt(i32), i64, maxInt(i32));
    try testIntCast(u32, maxInt(u32), u64, maxInt(u32));
    try testIntCast(u32, maxInt(i32), i64, maxInt(i32));
    try testIntCast(u32, maxInt(u32), i64, maxInt(u32));

    try testIntCast(i32, 0, u32, 0);
    try testIntCast(i32, maxInt(i32), u32, maxInt(i32));
    try testIntCast(i64, 0, u64, 0);
    try testIntCast(i64, maxInt(i64), u64, maxInt(i64));

    try testIntCast(u32, 0, i32, 0);
    try testIntCast(u32, maxInt(i32), i32, maxInt(i32));
    try testIntCast(u64, 0, i64, 0);
    try testIntCast(u64, maxInt(i64), i64, maxInt(i64));

    try testIntCast(i64, minInt(i32), i32, minInt(i32));
    try testIntCast(i64, maxInt(i32), i32, maxInt(i32));
    try testIntCast(u64, maxInt(u32), u32, maxInt(u32));
    try testIntCast(i64, maxInt(u32), u32, maxInt(u32));
}

test "@intCast > 128 bits" {
    if (builtin.sig_backend == .stage2_aarch64) return error.SkipZigTest;
    if (builtin.cpu.arch.isSpirv()) return error.SkipZigTest;

    try testIntCast(u8, 123, u140, 123);
    try testIntCast(u64, 1 << 63, u140, 1 << 63);
    try testIntCast(u127, maxInt(u127), u140, maxInt(u127));
    try testIntCast(i8, -42, i140, -42);
    try testIntCast(i64, minInt(i64), i140, minInt(i64));
    try testIntCast(i127, maxInt(i127), i140, maxInt(i127));
    try testIntCast(u127, 1 << 100, i140, 1 << 100);
    try testIntCast(i127, 1 << 100, u140, 1 << 100);

    try testIntCast(u140, 0, u128, 0);
    try testIntCast(u140, 1 << 100, u128, 1 << 100);
    try testIntCast(u140, maxInt(u128), u128, maxInt(u128));
    try testIntCast(i140, -1, i128, -1);
    try testIntCast(i140, minInt(i128), i128, minInt(i128));
    try testIntCast(i140, maxInt(i128), i128, maxInt(i128));
    try testIntCast(u140, 1 << 100, i128, 1 << 100);
    try testIntCast(i140, 1 << 100, u128, 1 << 100);

    try testIntCast(u16, 255, u256, 255);
    try testIntCast(u128, 1 << 127, u256, 1 << 127);
    try testIntCast(i16, -7, i256, -7);
    try testIntCast(i128, minInt(i128), i256, minInt(i128));
    try testIntCast(u128, maxInt(i128), i256, maxInt(i128));
    try testIntCast(i128, 1 << 100, u256, 1 << 100);

    try testIntCast(u256, 1 << 139, u140, 1 << 139);
    try testIntCast(u256, maxInt(u140), u140, maxInt(u140));
    try testIntCast(i256, -1, i140, -1);
    try testIntCast(i256, minInt(i140), i140, minInt(i140));
    try testIntCast(i256, maxInt(i140), i140, maxInt(i140));
    try testIntCast(u256, 1 << 120, i140, 1 << 120);
    try testIntCast(i256, 1 << 120, u140, 1 << 120);

    try testIntCast(i257, maxInt(i256), i256, maxInt(i256));
    try testIntCast(i257, minInt(i256), i256, minInt(i256));
    try testIntCast(u257, maxInt(u256), u256, maxInt(u256));
    try testIntCast(u257, 1 << 255, u256, 1 << 255);

    try testIntCast(u32, maxInt(u32), i255, maxInt(u32));
    try testIntCast(u64, maxInt(u64), i255, maxInt(u64));
    try testIntCast(u128, maxInt(u128), i255, maxInt(u128));
}

/// Casts every value of `values` from `Src` to `Dest` at run time, one lane at a time and as a
/// whole vector, in both cases out of line so that the optimizer sees nothing but the cast.
fn expectIntCast(comptime Src: type, comptime Dest: type, comptime values: anytype) !void {
    const len = values.len;
    const S = struct {
        noinline fn scalar(x: Src) Dest {
            return @intCast(x);
        }
        noinline fn vector(src: *const [len]Src, dest: *[len]Dest) void {
            const v: @Vector(len, Src) = src.*;
            const result: @Vector(len, Dest) = @intCast(v);
            dest.* = result;
        }
    };

    var src: [len]Src = undefined;
    var expected: [len]Dest = undefined;
    inline for (values, &src, &expected) |value, *s, *e| {
        s.* = value;
        e.* = value;
    }

    for (src, expected) |s, e| try expectEqual(e, S.scalar(s));

    var dest: [len]Dest = @splat(0);
    S.vector(&src, &dest);
    for (dest, expected) |d, e| try expectEqual(e, d);
}

/// Boundary values of `Dest` which `Src` can represent as well, filling 8 lanes.
fn intCastValues(comptime Src: type, comptime Dest: type) [8]comptime_int {
    const lo = @max(minInt(Src), minInt(Dest));
    const hi = @min(maxInt(Src), maxInt(Dest));
    return .{ lo, hi, 0, 1, hi / 2, hi / 2 + 1, hi - 1, @divTrunc(lo, 2) };
}

test "@intCast between signednesses and widths, scalars and vectors" {
    if (builtin.sig_backend == .stage2_aarch64) return error.SkipZigTest;
    if (builtin.sig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.sig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.sig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.sig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.sig_backend == .stage2_llvm and builtin.cpu.arch == .hexagon) return error.SkipZigTest;

    // Signed to unsigned: the upper half of the destination's range is negative when the
    // truncated bits are read as signed.
    try expectIntCast(i32, u8, [8]comptime_int{ 0, 1, 127, 128, 200, 254, 255, 129 });

    @setEvalBranchQuota(10_000);
    const widths = .{ 8, 16, 32, 64 };
    inline for (widths) |src_bits| {
        inline for (widths) |dest_bits| {
            inline for (.{ .signed, .unsigned }) |src_sign| {
                inline for (.{ .signed, .unsigned }) |dest_sign| {
                    const Src = @Int(src_sign, src_bits);
                    const Dest = @Int(dest_sign, dest_bits);
                    try expectIntCast(Src, Dest, intCastValues(Src, Dest));
                }
            }
        }
    }
}

test "upper half of the unsigned range after @intCast from signed" {
    if (builtin.sig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.sig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.sig_backend == .stage2_riscv64) return error.SkipZigTest;

    // Each use of the narrowed value is a place where the optimizer or instruction selection can
    // exploit a wrong claim that the top bit is clear.
    const S = struct {
        noinline fn maskTopBit(x: i32) bool {
            const narrowed: u8 = @intCast(x);
            return narrowed & 0x80 != 0;
        }
        noinline fn compare(x: i32) bool {
            const narrowed: u8 = @intCast(x);
            return narrowed >= 128;
        }
        noinline fn compareBits(x: i64) bool {
            const narrowed: u32 = @intCast(x);
            return @as(i32, @bitCast(narrowed)) < 0;
        }
        noinline fn floatFromBits(x: i64) f64 {
            const narrowed: u32 = @intCast(x);
            return @floatFromInt(@as(i32, @bitCast(narrowed)));
        }
    };

    var small: i32 = 200;
    var big: i64 = 0x9000_0000;
    _ = .{ &small, &big };
    try expect(S.maskTopBit(small));
    try expect(S.compare(small));
    try expect(S.compareBits(big));
    try expect(S.floatFromBits(big) == -0x7000_0000);

    small = 127;
    big = 0x7fff_ffff;
    try expect(!S.maskTopBit(small));
    try expect(!S.compare(small));
    try expect(!S.compareBits(big));
    try expect(S.floatFromBits(big) == 0x7fff_ffff);
}
