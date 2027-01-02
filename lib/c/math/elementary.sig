//! Exponentials, logarithms, and the hyperbolic and inverse functions, as far
//! as `std.math` does not have them for every type.
//!
//! After musl, which is MIT licensed:
//! https://git.musl-libc.org/cgit/musl/tree/COPYRIGHT
//!
//! expm1Extended, log1pExtended: from OpenBSD's ld80 directory.
//! Copyright (c) 2008 Stephen L. Moshier <steve@moshier.net>. Permission to
//! use, copy, modify, and distribute this software for any purpose with or
//! without fee is hereby granted, provided that this copyright notice and this
//! permission notice appear in all copies. The software is provided "as is",
//! without any warranty.
//!
//! cbrtLong: from FreeBSD's s_cbrtl.c. Copyright (C) 1993 by Sun Microsystems,
//! Inc., and Copyright (c) 2009-2011, Bruce D. Evans, Steven G. Kargl, David
//! Schultz. Permission to use, copy, modify, and distribute this software is
//! freely granted, provided that this notice is preserved.

const builtin = @import("builtin");
const std = @import("std");
const math = std.math;

const symbol = @import("../../c.sig").symbol;
const fp = @import("fp.sig");
const LongDouble = fp.LongDouble;
const mingwReport = fp.mingwReport;
const exponentOf = @import("basic.sig").exponentOf;
const scale = @import("basic.sig").scale;
const powLong = @import("pow.sig").powLong;

comptime {
    if (fp.is_musl) {
        symbol(&acosh, "acosh");
        symbol(&asinh, "asinh");
        symbol(&asinhf, "asinhf");
        symbol(&atanh, "atanh");
        symbol(&atanhf, "atanhf");
        symbol(&atan2, "atan2");
        symbol(&sinh, "sinh");
        symbol(&expm1, "expm1");
        symbol(&expm1f, "expm1f");
        symbol(&exp10, "exp10");
        symbol(&exp10, "pow10");
        symbol(&exp10f, "exp10f");
        symbol(&exp10f, "pow10f");
        symbol(&exp10l, "exp10l");
        symbol(&exp10l, "pow10l");
    }
    // The 32-bit ucrtbase.dll lacks these.
    if (fp.is_musl or (fp.is_mingw and builtin.cpu.arch == .x86)) {
        symbol(&asinf, "asinf");
        symbol(&atan2f, "atan2f");
        symbol(&sinhf, "sinhf");
    }
    if (fp.is_musl or fp.is_mingw_x87) {
        symbol(&acosl, "acosl");
        symbol(&asinl, "asinl");
        symbol(&atan2l, "atan2l");
        symbol(&acoshl, "acoshl");
        symbol(&asinhl, "asinhl");
        symbol(&atanhl, "atanhl");
        symbol(&cbrtl, "cbrtl");
        symbol(&expm1l, "expm1l");
        symbol(&log1pl, "log1pl");
    }
    if (fp.is_musl or fp.is_mingw) {
        symbol(&coshl, "coshl");
        symbol(&sinhl, "sinhl");
        symbol(&tanhl, "tanhl");
    }
}

// exp(x) - 1 and log(1 + x)

pub fn expm1Long(comptime T: type, x: T) T {
    return switch (T) {
        f64 => math.expm1(x),
        f80 => expm1Extended(x),
        f128 => math.expm1(@as(f64, @floatCast(x))),
        else => comptime unreachable,
    };
}

pub fn log1pLong(comptime T: type, x: T) T {
    return switch (T) {
        f64 => math.log1p(x),
        f80 => log1pExtended(x),
        f128 => math.log1p(@as(f64, @floatCast(x))),
        else => comptime unreachable,
    };
}

/// x = k ln2 + f, and then the Pade form
/// exp(f) - 1 = f + f^2/2 + f^3 P(f) / Q(f) for f in [-ln2/2, ln2/2].
/// Relative error 1.2e-19 for x in [-45, 11356].
fn expm1Extended(x_arg: f80) f80 {
    const p = [_]f80{
        -1.586135578666346600772998894928250240826E4,
        2.642771505685952966904660652518429479531E3,
        -3.423199068835684263987132888286791620673E2,
        1.800826371455042224581246202420972737840E1,
        -5.238523121205561042771939008061958820811E-1,
    };
    const q = [_]f80{
        -9.516813471998079611319047060563358064497E4,
        3.964866271411091674556850458227710004570E4,
        -7.207678383830091850230366618190187434796E3,
        7.206038318724600171970199625081491823079E2,
        -4.002027679107076077238836622982900945173E1,
        1.0,
    };
    const ln2_high: f80 = 6.93145751953125E-1;
    const ln2_low: f80 = 1.428606820309417232121458176568075500134E-6;
    const min_arg = -4.5054566736396445112120088E1;
    const max_arg = 1.1356523406294143949492E4;

    var x = x_arg;
    if (math.isNan(x)) return x;
    if (x > max_arg) return x * 0x1p16383; // overflows, unless x is infinite
    if (x == 0.0) return x;
    if (x < min_arg) return -1.0;

    const k = @floor(0.5 + x / (ln2_high + ln2_low));
    x -= k * ln2_high;
    x -= k * ln2_low;

    const numerator = fp.poly(f80, x, &p) * x;
    const denominator = fp.poly(f80, x, &q);
    const square = x * x;
    const f = x + (0.5 * square + square * numerator / denominator);

    // exp(x) - 1 = 2^k (exp(f) - 1) + (2^k - 1)
    const power = scale(@as(f80, 1.0), @intFromFloat(k));
    return power * f + (power - 1.0);
}

/// 1 + x = 2^e * m. For small e log(m) comes from a rational function of
/// m - 1, otherwise from one of 2 (m - 1) / (m + 1). Relative error 8.2e-20.
fn log1pExtended(x_arg: f80) f80 {
    const ln2_high: f80 = 6.9314575195312500000000E-1;
    const ln2_low: f80 = 1.4286068203094172321215E-6;
    const sqrt_half = 0.70710678118654752440;

    if (math.isNan(x_arg) or math.isPositiveInf(x_arg) or x_arg == 0.0) return x_arg;
    const sum = x_arg + 1.0;
    if (sum <= 0.0) {
        if (sum == 0.0) return fp.divByZero(f80, true);
        return fp.invalid(f80);
    }

    const split = math.frexp(sum);
    var m = split.significand;
    var e = split.exponent;
    if (e > 2 or e < -2) {
        const r = [_]f80{
            1.9757429581415468984296E-3,
            -7.1990767473014147232598E-1,
            1.0777257190312272158094E1,
            -3.5717684488096787370998E1,
        };
        const s = [_]f80{ -2.6201045551331104417768E1, 1.9361891836232102174846E2, -4.2861221385716144629696E2 };
        var z: f80 = undefined;
        var y: f80 = undefined;
        if (m < sqrt_half) {
            // 2 (2m - 1) / (2m + 1)
            e -= 1;
            z = m - 0.5;
            y = 0.5 * z + 0.5;
        } else {
            // 2 (m - 1) / (m + 1)
            z = m - 0.5;
            z -= 0.5;
            y = 0.5 * m + 0.5;
        }
        const k: f80 = @floatFromInt(e);
        const t = z / y;
        const t2 = t * t;
        z = t * (t2 * fp.polyDown(f80, t2, &r) / fp.polyDown1(f80, t2, &s));
        z = z + k * ln2_low;
        z = z + t;
        return z + k * ln2_high;
    }

    const p = [_]f80{
        4.5270000862445199635215E-5,
        4.9854102823193375972212E-1,
        6.5787325942061044846969E0,
        2.9911919328553073277375E1,
        6.0949667980987787057556E1,
        5.7112963590585538103336E1,
        2.0039553499201281259648E1,
    };
    const q = [_]f80{
        1.5062909083469192043167E1,
        8.3047565967967209469434E1,
        2.2176239823732856465394E2,
        3.0909872225312059774938E2,
        2.1642788614495947685003E2,
        6.0118660497603843919306E1,
    };
    if (m < sqrt_half) {
        e -= 1;
        m = if (e != 0) 2.0 * m - 1.0 else x_arg;
    } else {
        m = if (e != 0) m - 1.0 else x_arg;
    }
    const k: f80 = @floatFromInt(e);
    const square = m * m;
    const y = m * (square * fp.polyDown(f80, m, &p) / fp.polyDown1(f80, m, &q));
    return y + k * ln2_low - 0.5 * square + m + k * ln2_high;
}

fn expm1(x: f64) callconv(.c) f64 {
    return math.expm1(x);
}

fn expm1f(x: f32) callconv(.c) f32 {
    return math.expm1(x);
}

fn expm1l(x: c_longdouble) callconv(.c) c_longdouble {
    return mingwReport(@as(LongDouble, x), expm1Long(LongDouble, x));
}

fn log1pl(x: c_longdouble) callconv(.c) c_longdouble {
    return log1pLong(LongDouble, x);
}

// 10^x

fn exp10Generic(comptime T: type, x: T) T {
    // The powers of ten that T has exactly, and a few small ones.
    const powers = switch (T) {
        f32 => [_]f32{ 1e-7, 1e-6, 1e-5, 1e-4, 1e-3, 1e-2, 1e-1, 1, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7 },
        else => [_]T{
            1e-15, 1e-14, 1e-13, 1e-12, 1e-11, 1e-10, 1e-9, 1e-8, 1e-7, 1e-6, 1e-5,
            1e-4,  1e-3,  1e-2,  1e-1,  1,     1e1,   1e2,  1e3,  1e4,  1e5,  1e6,
            1e7,   1e8,   1e9,   1e10,  1e11,  1e12,  1e13, 1e14, 1e15,
        },
    };
    const middle: i32 = powers.len / 2;
    const log2_10 = 3.32192809488736234787031942948939;

    const n = @trunc(x);
    // |n| is below the length of the table on either side, and x not a NaN.
    if (fp.exponentField(n) < math.floatExponentMax(T) + if (T == f32) 3 else 4) {
        const power = powers[@intCast(@as(i32, @intFromFloat(n)) + middle)];
        const y = x - n;
        if (y == 0) return power;
        return @exp2(log2_10 * y) * power;
    }
    return switch (T) {
        f32 => @floatCast(@exp2(@as(f64, log2_10) * x)),
        else => powLong(T, 10.0, x),
    };
}

pub fn exp10(x: f64) callconv(.c) f64 {
    return exp10Generic(f64, x);
}

pub fn exp10f(x: f32) callconv(.c) f32 {
    return exp10Generic(f32, x);
}

fn exp10l(x: c_longdouble) callconv(.c) c_longdouble {
    return exp10Generic(LongDouble, x);
}

// Hyperbolic functions

/// log(max(f80)), at half precision of the exponent: below it exp(x) is finite.
fn belowLogMax(ax: f80) bool {
    return ax < 0x1.62e42feep13;
}

fn cosh80(x: f80) f80 {
    const ax = @abs(x);
    if (ax < 0x1.62e42feep-1) { // log(2)
        if (ax < 0x1p-32) {
            fp.forceEval(ax + 0x1p120); // inexact if x != 0
            return 1.0;
        }
        const t = expm1Extended(ax);
        return 1.0 + t * t / (2.0 * (1.0 + t));
    }
    if (belowLogMax(ax)) {
        const t = @exp(ax);
        return 0.5 * (t + 1.0 / t);
    }
    const t = @exp(0.5 * ax);
    return 0.5 * t * t;
}

fn sinh80(x: f80) f80 {
    const ax = @abs(x);
    const h: f80 = if (fp.signBit(x)) -0.5 else 0.5;
    if (belowLogMax(ax)) {
        const t = expm1Extended(ax);
        if (ax < 1.0) {
            if (ax < 0x1p-32) return x;
            return h * (2.0 * t - t * t / (1.0 + t));
        }
        return h * (t + t / (t + 1.0));
    }
    const t = @exp(0.5 * ax);
    return h * t * t;
}

fn tanh80(x: f80) f80 {
    const ax = @abs(x);
    var t: f80 = undefined;
    if (!(ax <= 0x1.193ea7acp-1)) { // log(3)/2, and NaN
        if (!(ax < 32.0)) {
            t = 1.0 + @as(f80, 0.0) / (ax + 0x1p-120); // keeps a NaN
        } else {
            t = expm1Extended(2.0 * ax);
            t = 1.0 - 2.0 / (t + 2.0);
        }
    } else if (ax > 0x1.058aefaap-2) { // log(5/3)/2
        t = expm1Extended(2.0 * ax);
        t = t / (t + 2.0);
    } else {
        t = expm1Extended(-2.0 * ax);
        t = -t / (t + 2.0);
    }
    return if (fp.signBit(x)) -t else t;
}

fn sinh(x: f64) callconv(.c) f64 {
    return math.sinh(x);
}

fn sinhf(x: f32) callconv(.c) f32 {
    return math.sinh(x);
}

fn coshl(x: c_longdouble) callconv(.c) c_longdouble {
    return mingwReport(@as(LongDouble, x), switch (LongDouble) {
        f80 => cosh80(x),
        else => math.cosh(@as(f64, @floatCast(x))),
    });
}

fn sinhl(x: c_longdouble) callconv(.c) c_longdouble {
    return mingwReport(@as(LongDouble, x), switch (LongDouble) {
        f80 => sinh80(x),
        else => math.sinh(@as(f64, @floatCast(x))),
    });
}

fn tanhl(x: c_longdouble) callconv(.c) c_longdouble {
    return mingwReport(@as(LongDouble, x), switch (LongDouble) {
        f80 => tanh80(x),
        else => math.tanh(@as(f64, @floatCast(x))),
    });
}

// Inverse hyperbolic functions

const ln2 = 0.693147180559945309417232121458176568;

/// acosh(x) = log(x + sqrt(x*x-1))
fn acosh80(x: f80) f80 {
    if (x < 1.0) return fp.invalid(f80);
    if (x < 2.0) {
        const y = x - 1.0;
        return log1pExtended(y + @sqrt(y * y + 2.0 * y));
    }
    if (x < 0x1p32) return @log(2.0 * x - 1.0 / (x + @sqrt(x * x - 1.0)));
    return @log(x) + ln2;
}

/// asinh(x) = sign(x)*log(|x|+sqrt(x*x+1)) ~= x - x^3/6 + o(x^5)
fn asinh80(x: f80) f80 {
    const ax = @abs(x);
    var r = ax;
    if (ax < 0x1p-32) {
        fp.forceEval(ax + 0x1p120); // inexact if x != 0
    } else if (ax < 2.0) {
        r = log1pExtended(ax + ax * ax / (@sqrt(ax * ax + 1.0) + 1.0));
    } else if (ax < 0x1p32) {
        r = @log(2.0 * ax + 1.0 / (@sqrt(ax * ax + 1.0) + ax));
    } else {
        r = @log(ax) + ln2;
    }
    return if (fp.signBit(x)) -r else r;
}

/// atanh(x) = log((1+x)/(1-x))/2 = log1p(2x/(1-x))/2 ~= x + x^3/3 + o(x^5)
fn atanhGeneric(comptime T: type, x: T) T {
    const log1p = struct {
        fn f(y: T) T {
            return if (T == f32) math.log1p(y) else log1pLong(T, y);
        }
    }.f;
    const ax = @abs(x);
    var r = ax;
    if (T == f80 or T == f128) {
        // musl compares the exponent with the bias of double here. What stays
        // is that only tiny numbers leave the general formula.
        if (fp.exponentField(x) >= 0x3ff - math.floatMantissaBits(T) / 2) {
            r = 0.5 * log1p(2.0 * (ax / (1.0 - ax)));
        } else if (fp.exponentField(x) == 0) {
            fp.forceEval(@as(f32, @floatCast(ax)));
        }
    } else if (ax < 0.5) {
        if (ax < 0x1p-32) {
            // Raises underflow for a subnormal x.
            if (fp.exponentField(x) == 0) fp.forceEval(@as(f32, @floatCast(ax * if (T == f32) ax else 1.0)));
        } else {
            r = 0.5 * log1p(2.0 * ax + 2.0 * ax * ax / (1.0 - ax));
        }
    } else {
        // Raises divbyzero for 1, and invalid above.
        r = 0.5 * log1p(2.0 * (ax / (1.0 - ax)));
    }
    return if (fp.signBit(x)) -r else r;
}

fn acosh(x: f64) callconv(.c) f64 {
    return math.acosh(x);
}

fn acoshl(x: c_longdouble) callconv(.c) c_longdouble {
    return mingwReport(@as(LongDouble, x), switch (LongDouble) {
        f80 => acosh80(x),
        else => math.acosh(@as(f64, @floatCast(x))),
    });
}

fn asinh(x: f64) callconv(.c) f64 {
    return math.asinh(x);
}

fn asinhf(x: f32) callconv(.c) f32 {
    return math.asinh(x);
}

fn asinhl(x: c_longdouble) callconv(.c) c_longdouble {
    return switch (LongDouble) {
        f80 => asinh80(x),
        else => math.asinh(@as(f64, @floatCast(x))),
    };
}

fn atanh(x: f64) callconv(.c) f64 {
    return atanhGeneric(f64, x);
}

fn atanhf(x: f32) callconv(.c) f32 {
    return atanhGeneric(f32, x);
}

fn atanhl(x: c_longdouble) callconv(.c) c_longdouble {
    return mingwReport(@as(LongDouble, x), atanhGeneric(LongDouble, x));
}

// Inverse trigonometric functions

fn asinf(x: f32) callconv(.c) f32 {
    return math.asin(x);
}

fn asinl(x: c_longdouble) callconv(.c) c_longdouble {
    return math.asin(@as(LongDouble, x));
}

fn acosl(x: c_longdouble) callconv(.c) c_longdouble {
    return math.acos(@as(LongDouble, x));
}

pub fn atan2Long(comptime T: type, y: T, x: T) T {
    if (T == f64) return math.atan2(y, x);

    const pio2_hi: T, const pio2_lo: T = switch (T) {
        f80 => .{ 1.57079632679489661926, -2.50827880633416601173e-20 },
        f128 => .{ 1.57079632679489661923132169163975140, 4.33590506506189051239852201302167613e-35 },
        else => comptime unreachable,
    };
    if (math.isNan(x) or math.isNan(y)) return x + y;
    if (x == 1.0) return math.atan(y);

    const minus_x = fp.signBit(x);
    const r = r: {
        if (y == 0.0) break :r if (minus_x) 2.0 * pio2_hi else 0.0;
        if (x == 0.0) break :r pio2_hi;
        const ex = fp.exponentField(x);
        const ey = fp.exponentField(y);
        if (math.isInf(x)) {
            if (math.isInf(y)) break :r if (minus_x) 1.5 * pio2_hi else pio2_hi / 2.0;
            break :r if (minus_x) 2.0 * pio2_hi else 0.0;
        }
        if (ex + 120 < ey or math.isInf(y)) break :r pio2_hi;
        // atan(|y/x|) without a spurious underflow
        const z = if (minus_x and ey + 120 < ex) 0.0 else math.atan(@abs(y / x));
        break :r if (minus_x) 2.0 * pio2_hi - (z - 2.0 * pio2_lo) else z;
    };
    return if (fp.signBit(y)) -r else r;
}

fn atan2(y: f64, x: f64) callconv(.c) f64 {
    return math.atan2(y, x);
}

fn atan2f(y: f32, x: f32) callconv(.c) f32 {
    return math.atan2(y, x);
}

fn atan2l(y: c_longdouble, x: c_longdouble) callconv(.c) c_longdouble {
    return atan2Long(LongDouble, y, x);
}

// Cube root

fn cbrtLong(comptime T: type, x: T) T {
    if (T == f64) return math.cbrt(x);

    var m = @abs(x);
    var e = fp.exponentField(x);
    if (e == fp.maxExponent(T)) return x + x;
    if (e == 0) {
        m *= 0x1p120;
        e = fp.exponentField(m);
        if (e == 0) return x; // zero
        e -= 120;
    }
    // |x| = 2^e * m, with m in [1, 8) and e a multiple of 3.
    e -= math.floatExponentMax(T);
    m = scale(m, -exponentOf(m));
    const extra = @mod(e, 3);
    m = switch (extra) {
        0 => m,
        1 => 2.0 * m,
        else => 4.0 * m,
    };
    const third = @divExact(e - extra, 3);

    // 5 bits, as in cbrtf, then to 16 and 47 bits with Halley's method.
    const estimate = @as(u32, @bitCast(@as(f32, @floatCast(m)))) / 3 + 709958130;
    const dx: f64 = @floatCast(m);
    var dt: f64 = @as(f32, @bitCast(estimate));
    var dr = dt * dt * dt;
    dt = dt * (dx + dx + dr) / (dx + dr + dr);
    dr = dt * dt * dt;
    dt = dt * (dx + dx + dr) / (dx + dr + dr);

    // Rounded away from zero to so few bits that t * t is exact.
    var t: T = switch (T) {
        f80 => @as(f80, dt) + (0x1.0p32 + 0x1.0p-31) - 0x1.0p32,
        f128 => @as(f128, dt + 0x2.0p-46) + 0x1.0p60 - 0x1.0p60,
        else => comptime unreachable,
    };

    // One step of Newton's method, with an error below 0.667 ulps.
    const s = t * t;
    var r = m / s;
    const w = t + t;
    r = (r - t) / (w + r);
    t = t + t * r;
    t *= fp.pow2(T, third);
    return if (fp.signBit(x)) -t else t;
}

fn cbrtl(x: c_longdouble) callconv(.c) c_longdouble {
    return cbrtLong(LongDouble, x);
}

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqRel = std.testing.expectApproxEqRel;

test "expm1, log1p: f80" {
    try expectApproxEqRel(@as(f80, 1.71828182845904523536), expm1Extended(1.0), 3e-19);
    try expectApproxEqRel(@as(f80, -0.632120558828557678405), expm1Extended(-1.0), 3e-19);
    try expectApproxEqRel(@as(f80, 1.00000000005000000000167e-10), expm1Extended(1e-10), 3e-19);
    try expectEqual(@as(f80, -1.0), expm1Extended(-math.inf(f80)));
    try expectEqual(math.inf(f80), expm1Extended(12000.0));

    try expectApproxEqRel(@as(f80, 0.693147180559945309417), log1pExtended(1.0), 3e-19);
    try expectApproxEqRel(@as(f80, -0.693147180559945309417), log1pExtended(-0.5), 3e-19);
    try expectApproxEqRel(@as(f80, 4.61512051684125945088), log1pExtended(100.0), 3e-19);
    try expectApproxEqRel(@as(f80, 9.9999999995000000000333e-11), log1pExtended(1e-10), 3e-19);
    try expectEqual(-math.inf(f80), log1pExtended(-1.0));
    try expect(math.isNan(log1pExtended(-2.0)));
}

test exp10Generic {
    inline for (.{ f32, f64, f80, f128 }) |T| {
        try expectEqual(@as(T, 1000), exp10Generic(T, 3.0));
        try expectEqual(@as(T, 1e-5), exp10Generic(T, -5.0));
        try expectEqual(math.inf(T), exp10Generic(T, 1e6));
        try expectEqual(@as(T, 0), exp10Generic(T, -math.inf(T)));
        try expect(math.isNan(exp10Generic(T, math.nan(T))));
    }
    try expectApproxEqRel(@as(f64, 3.1622776601683795), exp10(0.5), 5e-16);
    try expectApproxEqRel(@as(f64, 1e20), exp10(20.0), 1e-15);
}

test "hyperbolic functions: f80" {
    try expectApproxEqRel(@as(f80, 1.54308063481524377848), cosh80(1.0), 4e-19);
    try expectApproxEqRel(@as(f80, 1.12762596520638078523), cosh80(-0.5), 4e-19);
    try expectApproxEqRel(@as(f80, 1.17520119364380145688), sinh80(1.0), 4e-19);
    try expectApproxEqRel(@as(f80, -0.521095305493747361622), sinh80(-0.5), 4e-19);
    try expectApproxEqRel(@as(f80, 0.761594155955764888119), tanh80(1.0), 4e-19);
    try expectApproxEqRel(@as(f80, 0.462117157260009758502), tanh80(0.5), 4e-19);
    try expectApproxEqRel(@as(f80, -0.0996679946249558171183), tanh80(-0.1), 4e-19);
    try expectEqual(@as(f80, -1.0), tanh80(-math.inf(f80)));
    try expect(math.isNan(tanh80(math.nan(f80))));
    try expectEqual(-math.inf(f80), sinh80(-12000.0));
    try expectEqual(math.inf(f80), cosh80(-12000.0));
    // exp(x) overflows, sinh(x) does not.
    try expect(math.isFinite(sinh80(11356.6)));

    try expectApproxEqRel(@as(f80, 1.31695789692481670863), acosh80(2.0), 4e-19);
    try expectApproxEqRel(@as(f80, 0.962423650119206894996), acosh80(1.5), 4e-19);
    try expect(math.isNan(acosh80(0.5)) and math.isNan(acosh80(-1e30)));
    try expectApproxEqRel(@as(f80, 0.881373587019543025233), asinh80(1.0), 4e-19);
    try expectApproxEqRel(@as(f80, -1.44363547517881034249), asinh80(-2.0), 4e-19);
}

test atanhGeneric {
    inline for (.{ f32, f64, f80 }) |T| {
        const eps = 4 * math.floatEps(T);
        try expectApproxEqRel(@as(T, 0.549306144334054845698), atanhGeneric(T, 0.5), eps);
        try expectApproxEqRel(@as(T, -0.255412811882995341604), atanhGeneric(T, -0.25), eps);
        try expectEqual(-math.inf(T), atanhGeneric(T, -1.0));
        try expect(math.isNan(atanhGeneric(T, 1.5)));
        try expectEqual(math.floatTrueMin(T), atanhGeneric(T, math.floatTrueMin(T)));
    }
}

test atan2Long {
    inline for (.{ f80, f128 }) |T| {
        const eps = 2 * math.floatEps(T);
        const pi: T = math.pi;
        const inf = math.inf(T);
        try expectApproxEqRel(pi / 4, atan2Long(T, 1.0, 1.0), eps);
        try expectApproxEqRel(-3 * pi / 4, atan2Long(T, -2.0, -2.0), eps);
        try expectApproxEqRel(3 * pi / 4, atan2Long(T, inf, -inf), eps);
        try expectApproxEqRel(pi, atan2Long(T, 0.0, -1.0), eps);
        try expectApproxEqRel(-pi, atan2Long(T, -0.0, -0.0), eps);
        try expectApproxEqRel(-pi / 2, atan2Long(T, -1.0, 0.0), eps);
        try expect(fp.signBit(atan2Long(T, -0.0, 3.0)));
        try expectEqual(@as(T, 0), atan2Long(T, 1.0, inf));
    }
}

test cbrtLong {
    inline for (.{ f80, f128 }) |T| {
        const eps = math.floatEps(T);
        try expectEqual(@as(T, -3), cbrtLong(T, -27.0));
        try expectEqual(@as(T, 0.5), cbrtLong(T, 0.125));
        try expectEqual(fp.pow2(T, 5000), cbrtLong(T, fp.pow2(T, 15000)));
        try expectApproxEqRel(@as(T, 1.25992104989487316476721060727822835), cbrtLong(T, 2.0), eps);
        try expectApproxEqRel(@as(T, 1.58740105196819947475170563927230826), cbrtLong(T, 4.0), eps);
        const r = cbrtLong(T, math.floatTrueMin(T));
        try expectApproxEqRel(math.floatTrueMin(T) * 0x1p10000, r * 0x1p4000 * r * 0x1p3000 * r * 0x1p3000, 4 * eps);
        try expect(fp.signBit(cbrtLong(T, -0.0)));
    }
}
