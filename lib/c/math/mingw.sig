//! What mingw-w64 has in its math library beyond the functions of musl.
//!
//! After mingw-w64, whose files for these are in the public domain or under
//! the Zope Public License 2.1.

const builtin = @import("builtin");
const std = @import("std");
const math = std.math;

const symbol = @import("../../c.sig").symbol;
const fp = @import("fp.sig");
const LongDouble = fp.LongDouble;
const remainderOf = @import("basic.sig").remainderOf;
const atan2Long = @import("elementary.sig").atan2Long;

comptime {
    if (fp.is_mingw) {
        symbol(&acospi, "acospi");
        symbol(&acospif, "acospif");
        symbol(&acospil, "acospil");
        symbol(&asinpi, "asinpi");
        symbol(&asinpif, "asinpif");
        symbol(&asinpil, "asinpil");
        symbol(&atanpi, "atanpi");
        symbol(&atanpif, "atanpif");
        symbol(&atanpil, "atanpil");
        symbol(&atan2pi, "atan2pi");
        symbol(&atan2pif, "atan2pif");
        symbol(&atan2pil, "atan2pil");
        symbol(&cospi, "cospi");
        symbol(&cospif, "cospif");
        symbol(&cospil, "cospil");
        symbol(&sinpi, "sinpi");
        symbol(&sinpif, "sinpif");
        symbol(&sinpil, "sinpil");
        symbol(&tanpi, "tanpi");
        symbol(&tanpif, "tanpif");
        symbol(&tanpil, "tanpil");

        symbol(&powi, "__powi");
        symbol(&powif, "__powif");
        symbol(&powil, "__powil");

        // `_HUGE` looks like a variable imported from the C runtime, but
        // ucrtbase.dll has none.
        const prefix = if (builtin.cpu.arch == .x86) "_imp__" else "__imp_";
        symbol(&huge, prefix ++ "_HUGE");
        symbol(&huge, prefix ++ "HUGE");
    }
    if (fp.is_mingw_x87) {
        symbol(&chgsignl, "_chgsignl");
        symbol(&unorderedCompare, "__fp_unordered_compare");
    }
}

const infinity: f64 = math.inf(f64);
var huge: *const f64 = &infinity;

// In units of pi.

fn acospi(x: f64) callconv(.c) f64 {
    return math.acos(x) / math.pi;
}

fn acospif(x: f32) callconv(.c) f32 {
    return math.acos(x) / math.pi;
}

fn acospil(x: c_longdouble) callconv(.c) c_longdouble {
    return math.acos(@as(LongDouble, x)) / math.pi;
}

fn asinpi(x: f64) callconv(.c) f64 {
    return math.asin(x) / math.pi;
}

fn asinpif(x: f32) callconv(.c) f32 {
    return math.asin(x) / math.pi;
}

fn asinpil(x: c_longdouble) callconv(.c) c_longdouble {
    return math.asin(@as(LongDouble, x)) / math.pi;
}

fn atanpi(x: f64) callconv(.c) f64 {
    return math.atan(x) / math.pi;
}

fn atanpif(x: f32) callconv(.c) f32 {
    return math.atan(x) / math.pi;
}

fn atanpil(x: c_longdouble) callconv(.c) c_longdouble {
    return math.atan(@as(LongDouble, x)) / math.pi;
}

fn atan2pi(y: f64, x: f64) callconv(.c) f64 {
    return math.atan2(y, x) / math.pi;
}

fn atan2pif(y: f32, x: f32) callconv(.c) f32 {
    return math.atan2(y, x) / math.pi;
}

fn atan2pil(y: c_longdouble, x: c_longdouble) callconv(.c) c_longdouble {
    return atan2Long(LongDouble, y, x) / math.pi;
}

fn cosPi(x: anytype) @TypeOf(x) {
    if (!math.isFinite(x)) return x - x;
    return @cos(@rem(x, 2.0) * math.pi);
}

fn cospi(x: f64) callconv(.c) f64 {
    return cosPi(x);
}

fn cospif(x: f32) callconv(.c) f32 {
    return cosPi(x);
}

fn cospil(x: c_longdouble) callconv(.c) c_longdouble {
    return cosPi(@as(LongDouble, x));
}

fn sinPi(x: anytype) @TypeOf(x) {
    return @sin(remainderOf(@TypeOf(x), x, 2.0) * math.pi);
}

fn sinpi(x: f64) callconv(.c) f64 {
    return sinPi(x);
}

fn sinpif(x: f32) callconv(.c) f32 {
    return sinPi(x);
}

fn sinpil(x: c_longdouble) callconv(.c) c_longdouble {
    return sinPi(@as(LongDouble, x));
}

fn tanPi(x: anytype) @TypeOf(x) {
    return @tan(remainderOf(@TypeOf(x), x, 2.0) * math.pi);
}

fn tanpi(x: f64) callconv(.c) f64 {
    return tanPi(x);
}

fn tanpif(x: f32) callconv(.c) f32 {
    return tanPi(x);
}

fn tanpil(x: c_longdouble) callconv(.c) c_longdouble {
    return tanPi(@as(LongDouble, x));
}

// Integer powers, by repeated multiplication.

fn multiplyOut(x: anytype, n: c_uint) @TypeOf(x) {
    var square = x;
    var r: @TypeOf(x) = if (n % 2 != 0) x else 1.0;
    var rest = n >> 1;
    while (rest != 0) : (rest >>= 1) {
        square *= square;
        if (rest % 2 != 0) r *= square;
    }
    return r;
}

fn powInteger(x: anytype, n: c_int) @TypeOf(x) {
    if (n == 0 or x == 1.0) return 1.0;
    if (math.isNan(x)) {
        fp.mingwErrno(.DOM);
        return x;
    }
    const ax = @abs(x);
    const times = @abs(n);
    var r = multiplyOut(ax, times);
    if (n < 0) {
        // When the power overflows, its reciprocal may still be a subnormal
        // number, which the power of the reciprocal reaches.
        r = if (math.isInf(r) and math.isFinite(x) and ax > 1.0) multiplyOut(1.0 / ax, times) else 1.0 / r;
    }
    return if (fp.signBit(x) and times % 2 != 0) -r else r;
}

fn powi(x: f64, n: c_int) callconv(.c) f64 {
    return powInteger(x, n);
}

fn powif(x: f32, n: c_int) callconv(.c) f32 {
    return powInteger(x, n);
}

fn powil(x: c_longdouble, n: c_int) callconv(.c) c_longdouble {
    return powInteger(@as(LongDouble, x), n);
}

// x87

fn chgsignl(x: c_longdouble) callconv(.c) c_longdouble {
    return -x;
}

/// The condition bits that `fucom` leaves in the status word of the x87.
fn unorderedCompare(x: c_longdouble, y: c_longdouble) callconv(.c) c_int {
    if (math.isNan(x) or math.isNan(y)) return 0x4500;
    if (x == y) return 0x4000;
    return if (x < y) 0x0100 else 0;
}

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;

test "in units of pi" {
    try expectApproxEqAbs(@as(f64, 0.5), acospi(0.0), 1e-16);
    try expectApproxEqAbs(@as(f32, -0.5), asinpif(-1.0), 1e-7);
    try expectApproxEqAbs(@as(f64, 0.75), atan2pi(1.0, -1.0), 2e-16);
    try expectEqual(@as(f64, 1.0), cospi(4.0));
    try expectApproxEqAbs(@as(f64, -1.0), cospi(1e15 + 1.0), 1e-15);
    try expectApproxEqAbs(@as(f64, 1.0), sinpi(-1.5), 1e-15);
    try expectApproxEqAbs(@as(f64, 1.0), tanpi(0.25), 1e-15);
    try expect(math.isNan(sinpi(math.inf(f64))) and math.isNan(cospi(math.inf(f64))));
}

test powInteger {
    try expectEqual(@as(f64, 1024.0), powInteger(@as(f64, 2.0), 10));
    try expectEqual(@as(f64, -0.125), powInteger(@as(f64, -2.0), -3));
    try expectEqual(@as(f32, 0x1p-140), powInteger(@as(f32, 2.0), -140));
    try expectEqual(-math.inf(f64), powInteger(@as(f64, -0.0), -3));
    try expectEqual(@as(f64, 0.0), powInteger(-math.inf(f64), -2));
    try expect(fp.signBit(powInteger(-math.inf(f64), -3)));
    try expectEqual(@as(f64, 1.0), powInteger(math.nan(f64), 0));
}

test unorderedCompare {
    try expectEqual(@as(c_int, 0x4500), unorderedCompare(1.0, math.nan(c_longdouble)));
    try expectEqual(@as(c_int, 0x0100), unorderedCompare(1.0, 2.0));
    try expectEqual(@as(c_int, 0x4000), unorderedCompare(2.0, 2.0));
    try expectEqual(@as(c_int, 0), unorderedCompare(3.0, 2.0));
}
