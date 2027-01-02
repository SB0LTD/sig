//! What the files of this folder share: the format of `long double`, access to
//! the bits of a float, and operations whose only purpose is an exception flag.

const builtin = @import("builtin");
const std = @import("std");
const math = std.math;

/// The format of C's `long double` as a plain float type: f64, f80 or f128.
pub const LongDouble = switch (@typeInfo(c_longdouble).float.bits) {
    64 => f64,
    80 => f80,
    128 => f128,
    else => unreachable,
};

pub const is_musl = builtin.target.isMuslLibC();
pub const is_mingw = builtin.target.isMinGW();

/// mingw-w64 takes its `double` functions from ucrtbase.dll, and adds the
/// `long double` ones itself where that type is the x87 format.
pub const is_mingw_x87 = is_mingw and LongDouble == f80;

/// A test of this file without a C library cannot refer to C symbols.
const have_libc = builtin.link_libc or !builtin.is_test;

pub fn Bits(comptime T: type) type {
    return @Int(.unsigned, @typeInfo(T).float.bits);
}

pub inline fn toBits(x: anytype) Bits(@TypeOf(x)) {
    return @bitCast(x);
}

/// The top 32 bits: for f32 all of them, for f64 the high word, for the long
/// formats sign and exponent followed by the top 16 bits of the significand.
pub inline fn word(x: anytype) u32 {
    return @truncate(toBits(x) >> (@typeInfo(@TypeOf(x)).float.bits - 32));
}

pub inline fn absWord(x: anytype) u32 {
    return word(x) & 0x7fffffff;
}

/// Exponent field of infinities and NaNs.
pub fn maxExponent(comptime T: type) comptime_int {
    return (1 << math.floatExponentBits(T)) - 1;
}

pub inline fn exponentField(x: anytype) i32 {
    const T = @TypeOf(x);
    const field: u32 = @truncate(toBits(x) >> math.floatMantissaBits(T));
    return @intCast(field & maxExponent(T));
}

pub inline fn signBit(x: anytype) bool {
    return toBits(x) >> (@typeInfo(@TypeOf(x)).float.bits - 1) != 0;
}

/// 2^n for the exponent n of a normal number.
pub inline fn pow2(comptime T: type, n: i32) T {
    const biased: Bits(T) = @intCast(n + math.floatExponentMax(T));
    const integer_bit: Bits(T) = if (T == f80) 1 << 63 else 0;
    return @bitCast((biased << math.floatMantissaBits(T)) | integer_bit);
}

/// Returns x, but the optimizer knows nothing about the result.
pub inline fn barrier(x: anytype) @TypeOf(x) {
    var copy = x;
    const p: *volatile @TypeOf(x) = &copy;
    return p.*;
}

/// Makes the computation of x happen for its exception flags.
pub inline fn forceEval(x: anytype) void {
    var sink: @TypeOf(x) = undefined;
    const p: *volatile @TypeOf(x) = &sink;
    p.* = x;
}

/// Infinity of the given sign, raising divbyzero.
pub inline fn divByZero(comptime T: type, negative: bool) T {
    return @as(T, if (negative) -1.0 else 1.0) / barrier(@as(T, 0.0));
}

/// A NaN, raising invalid.
pub inline fn invalid(comptime T: type) T {
    const zero = barrier(@as(T, 0.0));
    return zero / zero;
}

pub inline fn raiseInvalid() void {
    forceEval(invalid(f32));
}

/// Too large for T: infinity or the largest number, as the rounding mode says.
pub inline fn overflow(comptime T: type, negative: bool) T {
    const big = pow2(T, math.floatExponentMax(T) - 1);
    return barrier(if (negative) -big else big) * big;
}

/// Too small for T: zero or the smallest number, as the rounding mode says.
pub inline fn underflow(comptime T: type, negative: bool) T {
    const small = pow2(T, math.floatExponentMin(T) + 1);
    return barrier(if (negative) -small else small) * small;
}

/// c[0] + x * (c[1] + x * (c[2] + ...)), evaluated from the inside.
pub inline fn poly(comptime T: type, x: T, c: []const T) T {
    var i = c.len - 1;
    var r = c[i];
    while (i > 0) {
        i -= 1;
        r = c[i] + x * r;
    }
    return r;
}

/// `poly` with coefficients that several float types share.
pub inline fn polyOf(comptime T: type, x: T, comptime c: []const comptime_float) T {
    const rounded = comptime r: {
        var r: [c.len]T = undefined;
        for (&r, c) |*to, from| to.* = from;
        break :r r;
    };
    return poly(T, x, &rounded);
}

/// The same with the coefficient of the highest power first.
pub inline fn polyDown(comptime T: type, x: T, c: []const T) T {
    var r = c[0];
    for (c[1..]) |k| r = r * x + k;
    return r;
}

/// `polyDown` with a leading coefficient of one that is not in the table.
pub inline fn polyDown1(comptime T: type, x: T, c: []const T) T {
    var r = x + c[0];
    for (c[1..]) |k| r = r * x + k;
    return r;
}

/// The processor has a fused multiply-add for T, and `@mulAdd` becomes that
/// instruction. Anywhere else `@mulAdd` is a call of `fma`.
pub fn hasFma(comptime T: type) bool {
    if (T != f32 and T != f64) return false;
    const cpu = builtin.cpu;
    const llvm = builtin.zig_backend == .stage2_llvm;
    return switch (cpu.arch) {
        .aarch64, .aarch64_be => cpu.has(.aarch64, .fp_armv8),
        .x86, .x86_64 => cpu.has(.x86, .fma),
        .arm, .armeb, .thumb, .thumbeb => llvm and cpu.has(.arm, if (T == f32) .vfp4d16sp else .vfp4d16),
        .powerpc, .powerpcle, .powerpc64, .powerpc64le => llvm and cpu.has(.powerpc, .fpu),
        .riscv32, .riscv64 => llvm and cpu.has(.riscv, if (T == f32) .f else .d),
        .s390x => llvm,
        else => false,
    };
}

/// musl's math functions never touch errno, mingw-w64's do.
pub inline fn mingwErrno(e: enum { DOM, RANGE }) void {
    if (!is_mingw or !have_libc) return;
    std.c._errno().* = switch (e) {
        .DOM => 33,
        .RANGE => 34,
    };
}

/// The errno of a function of one argument, going by its result r.
pub inline fn mingwReport(x: anytype, r: @TypeOf(x)) @TypeOf(x) {
    if (!is_mingw) return r;
    if (math.isNan(r)) {
        mingwErrno(.DOM);
    } else if (math.isInf(r) and math.isFinite(x)) {
        mingwErrno(.RANGE);
    }
    return r;
}

pub const fe_inexact: c_int = switch (builtin.cpu.arch) {
    .aarch64, .aarch64_be, .arm, .armeb, .thumb, .thumbeb => 16,
    .loongarch32, .loongarch64 => 0x010000,
    .m68k => 8,
    .mips, .mipsel, .mips64, .mips64el => 4,
    .powerpc, .powerpcle, .powerpc64, .powerpc64le => 0x02000000,
    .riscv32, .riscv64 => 1,
    .s390x => 0x00080000,
    else => 32,
};

const fenv = struct {
    extern "c" fn fetestexcept(c_int) c_int;
    extern "c" fn feclearexcept(c_int) c_int;
};

pub inline fn testInexact() bool {
    if (!have_libc) return true;
    return fenv.fetestexcept(fe_inexact) != 0;
}

pub inline fn clearInexact() void {
    if (!have_libc) return;
    _ = fenv.feclearexcept(fe_inexact);
}

const expect = std.testing.expect;

test "bits" {
    try expect(word(@as(f32, 1.0)) == 0x3f800000);
    try expect(word(@as(f64, -1.0)) == 0xbff00000);
    try expect(word(@as(f80, 1.0)) == 0x3fff8000);
    try expect(word(@as(f128, 1.5)) == 0x3fff8000);
    inline for (.{ f32, f64, f80, f128 }) |T| {
        try expect(pow2(T, 0) == 1.0);
        try expect(pow2(T, -3) == 0.125);
        try expect(pow2(T, math.floatExponentMin(T)) == math.floatMin(T));
        try expect(exponentField(@as(T, -2.0)) == math.floatExponentMax(T) + 1);
        try expect(exponentField(math.inf(T)) == maxExponent(T));
        try expect(signBit(@as(T, -0.0)) and !signBit(@as(T, 0.0)));
        try expect(overflow(T, true) == -math.inf(T));
        try expect(underflow(T, false) == 0.0);
        try expect(math.isNan(invalid(T)));
        try expect(divByZero(T, true) == -math.inf(T));
    }
}

test "polynomials" {
    const c = [_]f64{ 1, 2, 3 };
    try expect(poly(f64, 2, &c) == 17);
    try expect(polyOf(f32, 2, &.{ 1.0, 2.0, 3.0 }) == 17);
    try expect(polyDown(f64, 2, &c) == 11);
    try expect(polyDown1(f64, 2, &c) == 19);
}
