//! Functions that work on the format of a number rather than compute a
//! function: classification, scaling, neighbours, rounding to an integer,
//! remainders and fused multiply-add.
//!
//! After musl, which is MIT licensed:
//! https://git.musl-libc.org/cgit/musl/tree/COPYRIGHT

const builtin = @import("builtin");
const std = @import("std");
const math = std.math;
const maxInt = math.maxInt;
const minInt = math.minInt;

const symbol = @import("../../c.sig").symbol;
const fp = @import("fp.sig");
const LongDouble = fp.LongDouble;
const Bits = fp.Bits;
const barrier = fp.barrier;
const forceEval = fp.forceEval;

comptime {
    if (fp.is_musl) {
        symbol(&scalbn, "scalbn");
        symbol(&scalbnf, "scalbnf");
        symbol(&scalbn, "ldexp");
        symbol(&scalbnf, "ldexpf");
        symbol(&scalbln, "scalbln");
        symbol(&scalblnf, "scalblnf");
        symbol(&scalb, "scalb");
        symbol(&scalbf, "scalbf");
        symbol(&significand, "significand");
        symbol(&significandf, "significandf");

        symbol(&ilogb, "ilogb");
        symbol(&ilogbf, "ilogbf");
        symbol(&logb, "logb");
        symbol(&logbf, "logbf");

        symbol(&nextafter, "nextafter");
        symbol(&nextafterf, "nextafterf");

        symbol(&nearbyint, "nearbyint");
        symbol(&nearbyintf, "nearbyintf");
        symbol(&llrint, "llrint");
        symbol(&llrintf, "llrintf");
        symbol(&llround, "llround");
        symbol(&llroundf, "llroundf");

        symbol(&remquo, "remquo");
        symbol(&remquof, "remquof");
        symbol(&remainder, "remainder");
        symbol(&remainderf, "remainderf");
        symbol(&remainder, "drem");
        symbol(&remainderf, "dremf");

        symbol(&fma, "fma");
        symbol(&fmaf, "fmaf");
    }
    if (fp.is_musl or fp.is_mingw) {
        symbol(&fpclassify, "__fpclassify");
        symbol(&fpclassifyf, "__fpclassifyf");
        symbol(&fpclassifyl, "__fpclassifyl");
        symbol(&signbit, "__signbit");
        symbol(&signbitf, "__signbitf");
        symbol(&signbitl, "__signbitl");
    }
    if (fp.is_musl or fp.is_mingw_x87) {
        symbol(&scalbnl, "scalbnl");
        symbol(&scalblnl, "scalblnl");
        symbol(&ilogbl, "ilogbl");
        symbol(&logbl, "logbl");
        symbol(&nextafterl, "nextafterl");
        symbol(&nextafterl, "nexttowardl");
        symbol(&nexttoward, "nexttoward");
        symbol(&nexttowardf, "nexttowardf");
        symbol(&nearbyintl, "nearbyintl");
        symbol(&llrintl, "llrintl");
        symbol(&llroundl, "llroundl");
        symbol(&remquol, "remquol");
        symbol(&remainderl, "remainderl");
        symbol(&fmal, "fmal");
    }
    if (fp.is_musl or fp.is_mingw) {
        symbol(&ldexpl, "ldexpl");
    }
    if (fp.is_mingw) {
        symbol(&signbit, "signbit");
        symbol(&signbitf, "signbitf");
        symbol(&signbitl, "signbitl");
        symbol(&ldexpf, "ldexpf");
    }
}

// Classification.

const Class = enum { nan, infinite, zero, subnormal, normal };

fn classify(x: anytype) Class {
    const T = @TypeOf(x);
    const magnitude = fp.toBits(x) << 1;
    const e = fp.exponentField(x);
    if (T == f80) {
        // The integer bit is explicit. Without it, a number whose exponent is
        // not zero has no meaning to the x87.
        const m: u64 = @truncate(fp.toBits(x));
        const integer_bit = m >> 63 != 0;
        if (e == 0 and !integer_bit) return if (m != 0) .subnormal else .zero;
        if (e == fp.maxExponent(T)) {
            if (builtin.cpu.arch.endian() == .little and !integer_bit) return .nan;
            return if (m << 1 != 0) .nan else .infinite;
        }
        return if (integer_bit) .normal else .nan;
    }
    if (magnitude == 0) return .zero;
    if (e == 0) return .subnormal;
    if (e < fp.maxExponent(T)) return .normal;
    return if (magnitude == fp.toBits(math.inf(T)) << 1) .infinite else .nan;
}

/// The FP_* macros of math.h.
fn classNumber(class: Class) c_int {
    if (fp.is_mingw) return switch (class) {
        .nan => 0x0100,
        .infinite => 0x0500,
        .zero => 0x4000,
        .subnormal => 0x4400,
        .normal => 0x0400,
    };
    return switch (class) {
        .nan => 0,
        .infinite => 1,
        .zero => 2,
        .subnormal => 3,
        .normal => 4,
    };
}

fn fpclassify(x: f64) callconv(.c) c_int {
    return classNumber(classify(x));
}

fn fpclassifyf(x: f32) callconv(.c) c_int {
    return classNumber(classify(x));
}

fn fpclassifyl(x: c_longdouble) callconv(.c) c_int {
    return classNumber(classify(@as(LongDouble, x)));
}

fn signbit(x: f64) callconv(.c) c_int {
    return @intFromBool(fp.signBit(x));
}

fn signbitf(x: f32) callconv(.c) c_int {
    return @intFromBool(fp.signBit(x));
}

fn signbitl(x: c_longdouble) callconv(.c) c_int {
    return @intFromBool(fp.signBit(@as(LongDouble, x)));
}

// Scaling.

/// x * 2^n, rounded once. The multiplications raise overflow and underflow.
pub fn scale(x: anytype, exponent: c_int) @TypeOf(x) {
    const T = @TypeOf(x);
    const max = math.floatExponentMax(T);
    const min = math.floatExponentMin(T);
    // The steps down stay this many bits above the subnormal numbers, so that
    // only the last multiplication rounds.
    const guard = if (T == f80) 113 else math.floatFractionalBits(T) + 1;
    const step_down = min + guard;

    var y = x;
    var n = exponent;
    if (n > max) {
        y *= fp.pow2(T, max);
        n -= max;
        if (n > max) {
            y *= fp.pow2(T, max);
            n -= max;
            if (n > max) n = max;
        }
    } else if (n < min) {
        y *= fp.pow2(T, step_down);
        n -= step_down;
        if (n < min) {
            y *= fp.pow2(T, step_down);
            n -= step_down;
            if (n < min) n = min;
        }
    }
    return y * fp.pow2(T, n);
}

fn scalbn(x: f64, n: c_int) callconv(.c) f64 {
    return scale(x, n);
}

fn scalbnf(x: f32, n: c_int) callconv(.c) f32 {
    return scale(x, n);
}

fn scalbnl(x: c_longdouble, n: c_int) callconv(.c) c_longdouble {
    return scale(@as(LongDouble, x), n);
}

fn clampToInt(n: c_long) c_int {
    return @intCast(@min(@max(n, minInt(c_int)), maxInt(c_int)));
}

fn scalbln(x: f64, n: c_long) callconv(.c) f64 {
    return scale(x, clampToInt(n));
}

fn scalblnf(x: f32, n: c_long) callconv(.c) f32 {
    return scale(x, clampToInt(n));
}

fn scalblnl(x: c_longdouble, n: c_long) callconv(.c) c_longdouble {
    return scale(@as(LongDouble, x), clampToInt(n));
}

fn ldexpl(x: c_longdouble, n: c_int) callconv(.c) c_longdouble {
    return ldexpErrno(@as(LongDouble, x), n);
}

/// The C runtime of Windows has `ldexp`, but no `ldexpf`.
fn ldexpf(x: f32, n: c_int) callconv(.c) f32 {
    return ldexpErrno(x, n);
}

fn ldexpErrno(x: anytype, n: c_int) @TypeOf(x) {
    const r = scale(x, n);
    if (math.isFinite(x) and x != 0 and (!math.isFinite(r) or r == 0)) fp.mingwErrno(.RANGE);
    return r;
}

fn scalbGeneric(comptime T: type, x: T, n: T) T {
    if (math.isNan(x) or math.isNan(n)) return x * n;
    if (!math.isFinite(n)) return if (n > 0) x * n else x / -n;
    if (rint(n) != n) return fp.invalid(T);
    if (n > 65000) return scale(x, 65000);
    if (n < -65000) return scale(x, -65000);
    return scale(x, @intFromFloat(n));
}

fn scalb(x: f64, n: f64) callconv(.c) f64 {
    return scalbGeneric(f64, x, n);
}

fn scalbf(x: f32, n: f32) callconv(.c) f32 {
    return scalbGeneric(f32, x, n);
}

/// The values of FP_ILOGB0 and FP_ILOGBNAN in math.h.
const ilogb_zero = minInt(c_int);
const ilogb_nan = if (fp.is_mingw) maxInt(c_int) else minInt(c_int);

pub fn exponentOf(x: anytype) c_int {
    const T = @TypeOf(x);
    const e = fp.exponentField(x);
    if (e == 0) {
        const m = (fp.toBits(x) << 1) >> 1;
        if (m == 0) {
            fp.raiseInvalid();
            return ilogb_zero;
        }
        const top = @typeInfo(T).float.bits - 1 - @as(c_int, @clz(m));
        return top + math.floatExponentMin(T) - math.floatFractionalBits(T);
    }
    if (e == fp.maxExponent(T)) {
        fp.raiseInvalid();
        return if (math.isNan(x)) ilogb_nan else maxInt(c_int);
    }
    return e - math.floatExponentMax(T);
}

fn ilogb(x: f64) callconv(.c) c_int {
    return exponentOf(x);
}

fn ilogbf(x: f32) callconv(.c) c_int {
    return exponentOf(x);
}

fn ilogbl(x: c_longdouble) callconv(.c) c_int {
    return exponentOf(@as(LongDouble, x));
}

fn logbGeneric(x: anytype) @TypeOf(x) {
    if (!math.isFinite(x)) return x * x;
    if (x == 0) return -1 / (x * x);
    return @floatFromInt(exponentOf(x));
}

fn logb(x: f64) callconv(.c) f64 {
    return logbGeneric(x);
}

fn logbf(x: f32) callconv(.c) f32 {
    return logbGeneric(x);
}

fn logbl(x: c_longdouble) callconv(.c) c_longdouble {
    return logbGeneric(@as(LongDouble, x));
}

fn significand(x: f64) callconv(.c) f64 {
    return scale(x, 0 -% exponentOf(x));
}

fn significandf(x: f32) callconv(.c) f32 {
    return scale(x, 0 -% exponentOf(x));
}

// Neighbours.

/// The next number after x in the direction of y, whose type may be wider.
pub fn next(x: anytype, y: anytype) @TypeOf(x) {
    const T = @TypeOf(x);
    const wide: @TypeOf(y) = x;
    if (math.isNan(x) or math.isNan(y)) return @floatCast(wide + y);
    if (wide == y) return @floatCast(y);

    var u = fp.toBits(x);
    if (x == 0) {
        u = (@as(Bits(T), @intFromBool(fp.signBit(y))) << (@typeInfo(T).float.bits - 1)) | 1;
    } else if (T == f80) {
        u = nextExtended(u, (wide < y) != fp.signBit(x));
    } else if ((wide < y) != fp.signBit(x)) {
        u += 1;
    } else {
        u -= 1;
    }
    const r: T = @bitCast(u);
    const e = fp.exponentField(r);
    if (e == fp.maxExponent(T)) return x + x; // raises overflow
    if (e == 0) forceEval(x * x + r * r); // raises underflow
    return r;
}

fn nextExtended(x: u80, up: bool) u80 {
    const integer_bit = 1 << 63;
    var m: u64 = @truncate(x);
    var se: u16 = @truncate(x >> 64);
    if (up) {
        m +%= 1;
        if (m << 1 == 0) {
            m = integer_bit;
            se += 1;
        }
    } else {
        if (m << 1 == 0) {
            se -= 1;
            // From the smallest normal number down: no integer bit. (musl
            // forgets the sign here and keeps the bit for negative numbers.)
            if (se & 0x7fff != 0) m = 0;
        }
        m -%= 1;
    }
    return (@as(u80, se) << 64) | m;
}

fn nextafter(x: f64, y: f64) callconv(.c) f64 {
    return next(x, y);
}

fn nextafterf(x: f32, y: f32) callconv(.c) f32 {
    return next(x, y);
}

fn nextafterl(x: c_longdouble, y: c_longdouble) callconv(.c) c_longdouble {
    return next(@as(LongDouble, x), @as(LongDouble, y));
}

fn nexttoward(x: f64, y: c_longdouble) callconv(.c) f64 {
    return next(x, @as(LongDouble, y));
}

fn nexttowardf(x: f32, y: c_longdouble) callconv(.c) f32 {
    return next(x, @as(LongDouble, y));
}

// Rounding to an integer.

/// Rounds to an integer in the current rounding mode, raising inexact.
pub fn rint(x: anytype) @TypeOf(x) {
    const T = @TypeOf(x);
    const fraction_bits = math.floatFractionalBits(T);
    if (fp.exponentField(x) >= math.floatExponentMax(T) + fraction_bits) return x;
    // At this magnitude a number has no fraction bits left.
    const to_int = comptime fp.pow2(T, fraction_bits);
    const negative = fp.signBit(x);
    const y = if (negative) x - to_int + to_int else x + to_int - to_int;
    if (y == 0) return if (negative) -0.0 else 0.0;
    return y;
}

/// `rint` that does not raise inexact.
fn nearbyintGeneric(x: anytype) @TypeOf(x) {
    const was_inexact = fp.testInexact();
    // The barriers keep the rounding between the two calls.
    const y = barrier(rint(barrier(x)));
    if (!was_inexact) fp.clearInexact();
    return y;
}

fn nearbyint(x: f64) callconv(.c) f64 {
    return nearbyintGeneric(x);
}

fn nearbyintf(x: f32) callconv(.c) f32 {
    return nearbyintGeneric(x);
}

fn nearbyintl(x: c_longdouble) callconv(.c) c_longdouble {
    return nearbyintGeneric(@as(LongDouble, x));
}

fn llrint(x: f64) callconv(.c) c_longlong {
    return @intFromFloat(rint(x));
}

fn llrintf(x: f32) callconv(.c) c_longlong {
    return @intFromFloat(rint(x));
}

fn llrintl(x: c_longdouble) callconv(.c) c_longlong {
    return @intFromFloat(rint(@as(LongDouble, x)));
}

fn llround(x: f64) callconv(.c) c_longlong {
    return @intFromFloat(@round(x));
}

fn llroundf(x: f32) callconv(.c) c_longlong {
    return @intFromFloat(@round(x));
}

fn llroundl(x: c_longdouble) callconv(.c) c_longlong {
    const r = @round(@as(LongDouble, x));
    const limit: LongDouble = 0x1p63;
    if (!(r >= -limit and r < limit)) fp.mingwErrno(.RANGE);
    return @intFromFloat(r);
}

// Remainders.

/// The significand with its leading bit in place, and the exponent field it
/// would have if the exponent had no lower limit.
fn normalize(x: anytype) struct { Bits(@TypeOf(x)), i32 } {
    const T = @TypeOf(x);
    const precision = math.floatFractionalBits(T) + 1;
    const leading = @as(Bits(T), 1) << (precision - 1);
    const m = fp.toBits(x) & ((leading << 1) - 1);
    const e = fp.exponentField(x);
    if (e != 0) {
        const fraction = m & (leading - 1);
        return .{ fraction | leading, e };
    }
    const shift = precision - (@typeInfo(T).float.bits - @as(i32, @clz(m & fractionMask(T))));
    return .{ (m & fractionMask(T)) << @intCast(shift), 1 - shift };
}

/// The bits of the significand that the format stores.
fn fractionMask(comptime T: type) Bits(T) {
    return (1 << math.floatMantissaBits(T)) - 1;
}

/// x - n * y for the integer n nearest to x / y, and the low 31 bits of n
/// with its sign. The result is exact.
fn remquoGeneric(comptime T: type, x: T, y: T, quo: *c_int) T {
    quo.* = 0;
    if (y == 0 or math.isNan(y) or !math.isFinite(x)) return (x * y) / (x * y);
    if (x == 0) return x;

    const leading = @as(Bits(T), 1) << math.floatFractionalBits(T);
    var mx, var ex = normalize(x);
    const my, const ey = normalize(y);
    if (ex + 1 < ey) return x;

    var q: u32 = 0;
    if (ex >= ey) {
        while (ex > ey) : (ex -= 1) {
            if (mx >= my) {
                mx -= my;
                q +%= 1;
            }
            mx <<= 1;
            q <<= 1;
        }
        if (mx >= my) {
            mx -= my;
            q +%= 1;
        }
        if (mx == 0) {
            ex = minInt(i16);
        } else while (mx < leading) : (ex -= 1) {
            mx <<= 1;
        }
    }

    // What is left, as a number, is |x| - q * |y| and below |y|.
    var r: T = 0;
    if (ex > 0) {
        const stored = if (T == f80) mx else mx - leading;
        r = @bitCast((@as(Bits(T), @intCast(ex)) << math.floatMantissaBits(T)) | stored);
    } else if (mx != 0) {
        r = @bitCast(mx >> @intCast(1 - ex));
    }
    const ay = @abs(y);
    if (ex == ey or (ex + 1 == ey and (2 * r > ay or (2 * r == ay and q % 2 != 0)))) {
        r -= ay;
        q +%= 1;
    }
    const n: c_int = @intCast(q & 0x7fffffff);
    quo.* = if (fp.signBit(x) != fp.signBit(y)) -n else n;
    return if (fp.signBit(x)) -r else r;
}

fn remquo(x: f64, y: f64, quo: *c_int) callconv(.c) f64 {
    return remquoGeneric(f64, x, y, quo);
}

fn remquof(x: f32, y: f32, quo: *c_int) callconv(.c) f32 {
    return remquoGeneric(f32, x, y, quo);
}

fn remquol(x: c_longdouble, y: c_longdouble, quo: *c_int) callconv(.c) c_longdouble {
    return remquoGeneric(LongDouble, x, y, quo);
}

pub fn remainderOf(comptime T: type, x: T, y: T) T {
    var quo: c_int = undefined;
    return remquoGeneric(T, x, y, &quo);
}

fn remainder(x: f64, y: f64) callconv(.c) f64 {
    return remainderOf(f64, x, y);
}

fn remainderf(x: f32, y: f32) callconv(.c) f32 {
    return remainderOf(f32, x, y);
}

fn remainderl(x: c_longdouble, y: c_longdouble) callconv(.c) c_longdouble {
    return remainderOf(LongDouble, x, y);
}

// Fused multiply-add.

/// x * y + z, rounded once in the current rounding mode.
///
/// The sum is an integer `r` times a power of two. Its bits beyond the
/// precision of T shrink to two: one for a half, one for anything less. One
/// addition of the two parts then rounds as the processor is told to round.
fn fusedMultiplyAdd(comptime T: type, x: T, y: T, z: T) T {
    if (!math.isFinite(x) or !math.isFinite(y)) return x * y + z;
    if (!math.isFinite(z)) return z;
    if (x == 0 or y == 0) return x * y + z;
    if (z == 0) return x * y;

    const fraction_bits = math.floatFractionalBits(T);
    const precision = fraction_bits + 1;
    // The exponent of the last bit of a number whose exponent field is zero.
    const bias = math.floatExponentMax(T) + fraction_bits;
    const Wide = @Int(.unsigned, 2 * precision + 6);
    const Significand = if (T == f80) u64 else Bits(T);

    const mx, const ex = normalize(x);
    const my, const ey = normalize(y);
    const mz, const ez = normalize(z);
    const negative_product = fp.signBit(x) != fp.signBit(y);

    // The two zero bits at the end leave room for the sticky bit of z.
    var r = (@as(Wide, @intCast(mx)) * @as(Wide, @intCast(my))) << 2;
    var e = (ex - bias) + (ey - bias) - 2;
    var addend: Wide = @intCast(mz);
    const distance = (ez - bias) - e;
    if (distance >= 0) {
        // Moving z by more than its own precision puts it above the product,
        // and then the product may lose bits.
        const up = @min(distance, precision + 4);
        addend <<= @intCast(up);
        r = shiftRightSticky(Wide, r, distance - up);
        e += distance - up;
    } else {
        addend = shiftRightSticky(Wide, addend, -distance);
    }

    var negative = negative_product;
    if (negative_product == fp.signBit(z)) {
        r += addend;
    } else if (r >= addend) {
        r -= addend;
    } else {
        r = addend - r;
        negative = !negative;
    }
    if (r == 0) return x * y + z; // exact, with the zero of the rounding mode

    const length = @typeInfo(Wide).int.bits - @as(i32, @clz(r));
    const lowest = math.floatExponentMin(T) - fraction_bits;
    const drop = @max(length - precision, lowest - e);
    if (drop <= 0) {
        const exact: T = @floatFromInt(@as(Significand, @intCast(r)));
        return scale(if (negative) -exact else exact, e);
    }

    const kept = shiftRightSticky(Wide, r, drop - 2);
    const rest: T = @floatFromInt(@as(u2, @truncate(kept)));
    var high: T = @floatFromInt(@as(Significand, @intCast(kept >> 2)));
    var low = rest * 0.25;
    // With a full significand the last bit of `high` is worth one. A
    // subnormal result borrows the missing leading bit for the addition.
    const offset: T = if (high < comptime fp.pow2(T, fraction_bits)) comptime fp.pow2(T, fraction_bits) else 0;
    high += offset;
    if (negative) {
        high = -high;
        low = -low;
    }
    const sum = high + low;
    if (offset != 0) {
        if (low != 0) forceEval(fp.underflow(T, false));
        const small = scale(@abs(sum) - offset, e + drop);
        return if (negative) -small else small;
    }
    return scale(sum, e + drop);
}

/// x >> n, where a bit that falls out leaves the last bit of the result set.
/// A negative n shifts to the left.
fn shiftRightSticky(comptime Int: type, x: Int, n: i32) Int {
    if (n <= 0) return x << @intCast(-n);
    if (n >= @typeInfo(Int).int.bits) return @intFromBool(x != 0);
    const shifted = x >> @intCast(n);
    return shifted | @intFromBool(shifted << @intCast(n) != x);
}

fn fma(x: f64, y: f64, z: f64) callconv(.c) f64 {
    if (comptime fp.hasFma(f64)) return @mulAdd(f64, x, y, z);
    return fusedMultiplyAdd(f64, x, y, z);
}

fn fmaf(x: f32, y: f32, z: f32) callconv(.c) f32 {
    if (comptime fp.hasFma(f32)) return @mulAdd(f32, x, y, z);
    return fusedMultiplyAdd(f32, x, y, z);
}

fn fmal(x: c_longdouble, y: c_longdouble, z: c_longdouble) callconv(.c) c_longdouble {
    if (LongDouble == f64) return fma(x, y, z);
    return fusedMultiplyAdd(LongDouble, x, y, z);
}

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const float_types = .{ f32, f64, f80, f128 };

test classify {
    inline for (float_types) |T| {
        try expectEqual(Class.zero, classify(@as(T, -0.0)));
        try expectEqual(Class.subnormal, classify(math.floatTrueMin(T)));
        try expectEqual(Class.normal, classify(math.floatMin(T)));
        try expectEqual(Class.normal, classify(-math.floatMax(T)));
        try expectEqual(Class.infinite, classify(-math.inf(T)));
        try expectEqual(Class.nan, classify(math.nan(T)));
    }
    // An x87 number without its integer bit.
    try expectEqual(Class.nan, classify(@as(f80, @bitCast(@as(u80, 0x3fff << 64)))));
}

test scale {
    inline for (float_types) |T| {
        const max = math.floatExponentMax(T);
        const lowest = math.floatExponentMin(T) - math.floatFractionalBits(T);
        try expectEqual(@as(T, 24), scale(@as(T, 3), 3));
        try expectEqual(math.floatTrueMin(T), scale(@as(T, 1), lowest));
        try expectEqual(@as(T, 1), scale(math.floatTrueMin(T), -lowest));
        try expectEqual(@as(T, 0), scale(@as(T, 1), lowest - 1)); // tie to even
        try expectEqual(math.floatTrueMin(T), scale(@as(T, 1.5), lowest - 1));
        try expectEqual(-math.inf(T), scale(@as(T, -1), max + 1));
        try expectEqual(math.inf(T), scale(@as(T, 1), maxInt(c_int)));
        try expectEqual(@as(T, 0), scale(@as(T, 1), minInt(c_int)));
    }
}

test exponentOf {
    inline for (float_types) |T| {
        try expectEqual(@as(c_int, 0), exponentOf(@as(T, -1.75)));
        try expectEqual(@as(c_int, -4), exponentOf(@as(T, 0.1)));
        try expectEqual(@as(c_int, math.floatExponentMin(T)), exponentOf(math.floatMin(T)));
        try expectEqual(
            @as(c_int, math.floatExponentMin(T) - math.floatFractionalBits(T)),
            exponentOf(math.floatTrueMin(T)),
        );
        try expectEqual(@as(c_int, maxInt(c_int)), exponentOf(-math.inf(T)));
        try expectEqual(@as(c_int, ilogb_zero), exponentOf(@as(T, 0)));
        try expectEqual(@as(c_int, ilogb_nan), exponentOf(math.nan(T)));
        try expectEqual(-math.inf(T), logbGeneric(@as(T, 0)));
        try expectEqual(@as(T, 3), logbGeneric(@as(T, -15)));
    }
    try expectEqual(@as(f64, 1.25), significand(0x1.4p-1060));
}

test next {
    inline for (float_types) |T| {
        const one: T = 1;
        const tiny = math.floatTrueMin(T);
        try expectEqual(one + math.floatEps(T), next(one, @as(T, 2)));
        try expectEqual(one - math.floatEps(T) / 2, next(one, @as(T, 0)));
        try expectEqual(-tiny, next(@as(T, 0), -one));
        try expectEqual(@as(T, 0), next(tiny, @as(T, 0)));
        try expectEqual(math.inf(T), next(math.floatMax(T), math.inf(T)));
        try expectEqual(math.floatMax(T), next(math.inf(T), @as(T, 0)));
        // Across the border of the subnormal numbers, and back.
        const below = next(-math.floatMin(T), @as(T, 0));
        try expectEqual(-(math.floatMin(T) - tiny), below);
        try expectEqual(-math.floatMin(T), next(below, -one));
    }
    try expectEqual(@as(f32, 1.0000001), next(@as(f32, 1), @as(f80, 1.0000000000000000001)));
}

test rint {
    inline for (float_types) |T| {
        try expectEqual(@as(T, 2), rint(@as(T, 2.5)));
        try expectEqual(@as(T, 4), rint(@as(T, 3.5)));
        try expectEqual(@as(T, -2), rint(@as(T, -1.5)));
        try expect(fp.signBit(rint(@as(T, -0.25))));
        try expectEqual(math.floatMax(T), rint(math.floatMax(T)));
        try expectEqual(@as(T, -3), nearbyintGeneric(@as(T, -2.75)));
    }
    try expectEqual(@as(c_longlong, -2), llrint(-2.5));
    try expectEqual(@as(c_longlong, -3), llround(-2.5));
    try expectEqual(@as(c_longlong, 1 << 62), llroundl(0x1p62));
}

test remquoGeneric {
    inline for (float_types) |T| {
        var q: c_int = undefined;
        try expectEqual(@as(T, -1), remquoGeneric(T, 5, 3, &q));
        try expectEqual(@as(c_int, 2), q);
        try expectEqual(@as(T, 1), remquoGeneric(T, -5, 3, &q));
        try expectEqual(@as(c_int, -2), q);
        try expectEqual(@as(T, 1), remquoGeneric(T, 3, 2, &q) + 2); // tie: 2 * 2
        try expectEqual(@as(c_int, 2), q);
        try expectEqual(@as(T, 1), remquoGeneric(T, 5, 2, &q)); // tie: 2 * 2
        try expectEqual(@as(c_int, 2), q);
        try expectEqual(@as(T, 0), remquoGeneric(T, 1000, 8, &q));
        try expectEqual(@as(c_int, 125), q);
        const tiny = math.floatTrueMin(T);
        try expectEqual(-tiny, remquoGeneric(T, 11 * tiny, 3 * tiny, &q));
        try expectEqual(@as(c_int, 4), q);
        try expectEqual(@as(T, 2), remquoGeneric(T, 2, 5, &q));
        try expectEqual(@as(c_int, 0), q);
        try expectEqual(@as(T, -2), remquoGeneric(T, 3, 5, &q));
        try expectEqual(@as(c_int, 1), q);
        try expect(math.isNan(remquoGeneric(T, 1, 0, &q)));
        try expect(math.isNan(remquoGeneric(T, math.inf(T), 1, &q)));
        try expectEqual(@as(T, 1), remquoGeneric(T, 1, math.inf(T), &q));
    }
}

test fusedMultiplyAdd {
    inline for (float_types) |T| {
        const eps = math.floatEps(T);
        const tiny = math.floatTrueMin(T);
        const max = math.floatMax(T);
        try expectEqual(@as(T, 10), fusedMultiplyAdd(T, 2, 3, 4));
        try expectEqual(@as(T, -2), fusedMultiplyAdd(T, 2, -3, 4));
        // The part of the product that a multiplication rounds away.
        const a = 1 + eps;
        try expectEqual(eps * eps, fusedMultiplyAdd(T, a, a, -(1 + 2 * eps)));
        // Just over and just under a tie.
        try expectEqual(1 + eps, fusedMultiplyAdd(T, eps / 2, 1 + eps, 1));
        try expectEqual(@as(T, 1), fusedMultiplyAdd(T, eps / 2, 1 - eps, 1));
        try expectEqual(@as(T, 1), fusedMultiplyAdd(T, eps / 2, 1, 1));
        try expectEqual(@as(T, 1), fusedMultiplyAdd(T, tiny, tiny, 1));
        // The last bits of the addend decide, below those of the product.
        try expectEqual(1 + 3 * eps, fusedMultiplyAdd(T, a, a, eps / 2 * (1 - eps / 2)));
        try expectEqual(@as(T, 1), fusedMultiplyAdd(T, tiny, -tiny, 1));
        // The product overflows, the sum does not.
        try expectEqual(max, fusedMultiplyAdd(T, max, 2, -max));
        try expectEqual(math.inf(T), fusedMultiplyAdd(T, max, 2, max));
        // Subnormal results, rounded once.
        try expectEqual(2 * tiny, fusedMultiplyAdd(T, tiny, 0.5, tiny));
        try expectEqual(tiny, fusedMultiplyAdd(T, tiny, 0.25, tiny));
        try expectEqual(3 * tiny, fusedMultiplyAdd(T, tiny, 1.75, tiny));
        try expectEqual(@as(T, 0), fusedMultiplyAdd(T, 1, 1, -1));
    }
}
