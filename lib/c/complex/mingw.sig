//! What mingw-w64 adds to the complex functions of Windows' own C library: `_cabs`, and the ones for
//! a `long double` of 80 bits.
//!
//! The algorithms are those of mingw-w64:
//! Copyright (c) 2009, 2010 by the mingw-w64 project, provided under the Zope Public License (ZPL)
//! Version 2.1. Redistribution and use in source and binary forms, with or without modification, are
//! permitted provided that the conditions of that license are met; this file is a changed version.
//! THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS "AS IS" AND ANY EXPRESSED OR IMPLIED WARRANTIES
//! ARE DISCLAIMED.

const builtin = @import("builtin");
const std = @import("std");
const math = std.math;
const symbol = @import("../../c.sig").symbol;
const abi = @import("abi.sig");
const product = @import("../complex.sig").product;

const T = c_longdouble;
const C = abi.Complex(T);

comptime {
    symbol(&_cabs, "_cabs");
    if (builtin.cpu.arch.isX86()) {
        symbol(abi.unary(T, acos), "cacosl");
        symbol(abi.unary(T, acosh), "cacoshl");
        symbol(abi.unary(T, asin), "casinl");
        symbol(abi.unary(T, asinh), "casinhl");
        symbol(abi.unary(T, atan), "catanl");
        symbol(abi.unary(T, atanh), "catanhl");
        symbol(abi.unary(T, cos), "ccosl");
        symbol(abi.unary(T, cosh), "ccoshl");
        symbol(abi.unary(T, exp), "cexpl");
        symbol(abi.unary(T, log), "clogl");
        symbol(abi.unary(T, log10), "clog10l");
        symbol(abi.unary(T, conj), "conjl");
        symbol(abi.unary(T, proj), "cprojl");
        symbol(abi.unary(T, sin), "csinl");
        symbol(abi.unary(T, sinh), "csinhl");
        symbol(abi.unary(T, sqrt), "csqrtl");
        symbol(abi.unary(T, tan), "ctanl");
        symbol(abi.unary(T, tanh), "ctanhl");
        symbol(abi.binary(T, pow), "cpowl");
        symbol(abi.real(T, abs), "cabsl");
        symbol(abi.real(T, arg), "cargl");
        symbol(abi.real(T, imag), "cimagl");
        symbol(abi.real(T, real), "creall");
    }
}

extern "c" fn hypot(x: f64, y: f64) f64;

/// Its argument is a struct, no complex number.
fn _cabs(z: extern struct { x: f64, y: f64 }) callconv(.c) f64 {
    return hypot(z.x, z.y);
}

const m = struct {
    extern "c" fn atan2l(y: T, x: T) T;
    extern "c" fn coshl(x: T) T;
    extern "c" fn expl(x: T) T;
    extern "c" fn fmodl(x: T, y: T) T;
    extern "c" fn hypotl(x: T, y: T) T;
    extern "c" fn log10l(x: T) T;
    extern "c" fn log1pl(x: T) T;
    extern "c" fn logl(x: T) T;
    extern "c" fn sincosl(x: T, s: *T, c: *T) void;
    extern "c" fn sinhl(x: T) T;
};

const pi: T = math.pi;
const ln_2: T = 0.693147180559945309417232121458176568;
const log10_e: T = 0.434294481903251827651128918916605082;
const eps: T = math.floatEps(T);
const inf: T = math.inf(T);
const nan: T = math.nan(T);

fn signed0(x: T) T {
    return math.copysign(@as(T, 0), x);
}
fn bothFinite(z: C) bool {
    return math.isFinite(z.re) and math.isFinite(z.im);
}

fn abs(z: C) T {
    return m.hypotl(z.re, z.im);
}
fn arg(z: C) T {
    return m.atan2l(z.im, z.re);
}
fn real(z: C) T {
    return z.re;
}
fn imag(z: C) T {
    return z.im;
}
fn conj(z: C) C {
    return .{ .re = z.re, .im = -z.im };
}
fn proj(z: C) C {
    return if (math.isInf(z.re) or math.isInf(z.im)) .{ .re = inf, .im = signed0(z.im) } else z;
}

fn logOfSpecial(z: C) ?C {
    if (z.re == 0 and z.im == 0) return .{
        .re = @as(T, -1) / @abs(z.re),
        .im = math.copysign(if (math.signbit(z.re)) pi else @as(T, 0), z.im),
    };
    if (math.isNan(z.re) or math.isNan(z.im)) return .{
        .re = if (math.isInf(z.re) or math.isInf(z.im)) inf else nan,
        .im = nan,
    };
    return null;
}
fn log(z: C) C {
    return logOfSpecial(z) orelse .{ .re = m.logl(abs(z)), .im = arg(z) };
}
fn log10(z: C) C {
    return logOfSpecial(z) orelse .{ .re = m.log10l(abs(z)), .im = log10_e * arg(z) };
}
fn pow(z: C, x: C) C {
    return exp(product(T, x, log(z)));
}

fn exp(z: C) C {
    if (math.isInf(z.re)) {
        const down = z.re < 0;
        if (!math.isFinite(z.im)) return if (down) .{ .re = 0, .im = signed0(z.im) } else .{ .re = inf, .im = nan };
        const v: T = if (down) 0 else inf;
        if (z.im == 0) return .{ .re = v, .im = z.im };
        return towards(v, z.im);
    }
    if (math.isNan(z.re) or !math.isFinite(z.im)) return .{ .re = nan, .im = if (z.im == 0) z.im else nan };
    const e = m.expl(z.re);
    if (!math.isFinite(e)) return towards(e, z.im);
    var s: T = undefined;
    var c: T = undefined;
    m.sincosl(z.im, &s, &c);
    return .{ .re = e * c, .im = e * s };
}
/// `size`, which is 0 or infinite, with the signs of cos(y) and sin(y).
fn towards(size: T, y: T) C {
    var s: T = undefined;
    var c: T = undefined;
    m.sincosl(y, &s, &c);
    return .{ .re = math.copysign(size, c), .im = math.copysign(size, s) };
}

fn cosh(z: C) C {
    if (math.isNan(z.re)) return .{ .re = nan, .im = if (z.im == 0) z.im else nan };
    const sign = math.copysign(@as(T, 1), z.re);
    if (math.isInf(z.re)) {
        if (z.im == 0) return .{ .re = inf, .im = z.im * sign };
        if (!math.isFinite(z.im)) return .{ .re = inf, .im = nan };
        const r = towards(inf, z.im);
        return .{ .re = r.re, .im = r.im * sign };
    }
    if (!math.isFinite(z.im)) return .{ .re = nan, .im = if (z.re == 0) 0 else nan };
    var s: T = undefined;
    var c: T = undefined;
    m.sincosl(z.im, &s, &c);
    return .{ .re = m.coshl(z.re) * c, .im = m.sinhl(z.re) * s };
}
fn sinh(z: C) C {
    if (math.isNan(z.re)) return .{ .re = nan, .im = if (z.im == 0) z.im else nan };
    const sign = math.copysign(@as(T, 1), z.re);
    if (math.isInf(z.re)) {
        if (z.im == 0) return z;
        if (!math.isFinite(z.im)) return .{ .re = inf, .im = nan };
        const r = towards(inf, z.im);
        return .{ .re = r.re * sign, .im = r.im };
    }
    if (!math.isFinite(z.im)) return .{ .re = if (z.re == 0) z.re else nan, .im = nan };
    var s: T = undefined;
    var c: T = undefined;
    m.sincosl(z.im, &s, &c);
    return .{ .re = m.sinhl(@abs(z.re)) * c * sign, .im = m.coshl(z.re) * s };
}
fn tanh(z: C) C {
    if (math.isInf(z.re)) {
        // The sign of sin(2y), by halves of pi; that of an infinite y does not matter.
        const rest = m.fmodl(z.im, pi);
        const negative = if (math.signbit(z.im)) !(rest + pi / 2 < -eps) else rest - pi / 2 > eps;
        return .{ .re = math.copysign(@as(T, 1), z.re), .im = if (negative) -0.0 else 0.0 };
    }
    if (!bothFinite(z)) return if (z.im == 0) z else .{ .re = nan, .im = nan };
    var s: T = undefined;
    var c: T = undefined;
    m.sincosl(2 * z.im, &s, &c);
    const d = m.coshl(2 * z.re) + c;
    if (d != 0) return .{ .re = m.sinhl(2 * z.re) / d, .im = s / d };
    // (exp(z) - exp(-z)) / (exp(z) + exp(-z))
    const a = exp(z);
    const b = exp(.{ .re = -z.re, .im = -z.im });
    const top: C = .{ .re = a.re - b.re, .im = a.im - b.im };
    const bottom: C = .{ .re = a.re + b.re, .im = a.im + b.im };
    const square = bottom.re * bottom.re + bottom.im * bottom.im;
    if (square == 0) {
        const pole = math.copysign(inf, bottom.re);
        return .{ .re = pole * top.re, .im = pole * top.im };
    }
    return .{
        .re = (top.re * bottom.re + top.im * bottom.im) / square,
        .im = (top.im * bottom.re - top.re * bottom.im) / square,
    };
}

// Annex G.6.
fn cos(z: C) C {
    return cosh(z.timesI());
}
fn sin(z: C) C {
    return sinh(z.timesI()).overI();
}
fn tan(z: C) C {
    return tanh(z.timesI()).overI();
}
fn asin(z: C) C {
    return asinh(z.timesI()).overI();
}
fn atan(z: C) C {
    return atanh(z.timesI()).overI();
}
fn acos(z: C) C {
    const s = asin(z);
    return .{ .re = pi / 2 - s.re, .im = -s.im };
}

fn sqrt(z: C) C {
    if (math.isInf(z.im)) return .{ .re = inf, .im = z.im };
    if (math.isInf(z.re)) {
        const unknown = math.isNan(z.im);
        if (z.re < 0) return .{ .re = if (unknown) nan else 0, .im = math.copysign(inf, z.im) };
        return .{ .re = z.re, .im = if (unknown) nan else signed0(z.im) };
    }
    if (!bothFinite(z)) return .{ .re = nan, .im = nan };
    if (z.im == 0) {
        if (z.re < 0) return .{ .re = 0, .im = math.copysign(@sqrt(-z.re), z.im) };
        return .{ .re = @abs(@sqrt(z.re)), .im = signed0(z.im) };
    }
    if (z.re == 0) {
        const r = @sqrt(0.5 * @abs(z.im));
        return .{ .re = r, .im = math.copysign(r, z.im) };
    }
    const d = abs(z);
    if (z.re > 0) {
        const r = @sqrt(0.5 * d + 0.5 * z.re);
        return .{ .re = r, .im = math.copysign((0.5 * z.im) / r, z.im) };
    }
    const s = @sqrt(0.5 * d - 0.5 * z.re);
    return .{ .re = @abs((0.5 * z.im) / s), .im = math.copysign(s, z.im) };
}

fn acosh(z: C) C {
    if (math.isInf(z.im)) return .{
        .re = inf,
        .im = if (math.isNan(z.re)) nan else math.copysign(if (!math.isInf(z.re)) pi / 2 else if (z.re < 0) pi - pi / 4 else pi / 4, z.im),
    };
    if (math.isInf(z.re)) return .{
        .re = inf,
        .im = if (math.isNan(z.im)) nan else math.copysign(if (z.re < 0) pi else @as(T, 0), z.im),
    };
    if (!bothFinite(z)) return .{ .re = nan, .im = nan };
    if (z.re == 0 and z.im == 0) return .{ .re = 0, .im = math.copysign(pi / 2, z.im) };

    // log(z + sqrt(z*z - 1))
    if (@abs(z.re) >= 1 / eps or @abs(z.im) >= 1 / eps) {
        // About 2z, whose square could overflow; in the upper half plane.
        const r = log(.{ .re = z.re, .im = @abs(z.im) });
        return .{ .re = r.re + ln_2, .im = math.copysign(r.im, z.im) };
    }
    const root = sqrt(.{ .re = (z.re - z.im) * (z.re + z.im) - 1, .im = 2 * z.re * z.im });
    const r = log(if (math.signbit(z.re))
        .{ .re = z.re - root.re, .im = z.im - root.im }
    else
        .{ .re = z.re + root.re, .im = z.im + root.im });
    return if (math.signbit(r.re)) .{ .re = -r.re, .im = -r.im } else r;
}

fn asinh(z: C) C {
    if (math.isInf(z.im)) return .{
        .re = math.copysign(inf, z.re),
        .im = if (math.isNan(z.re)) nan else math.copysign(if (math.isInf(z.re)) pi / 4 else pi / 2, z.im),
    };
    if (math.isInf(z.re)) return .{ .re = z.re, .im = if (math.isNan(z.im)) nan else signed0(z.im) };
    if (math.isNan(z.re)) return .{ .re = z.re, .im = if (z.im == 0) z.im else nan };
    if (math.isNan(z.im)) return .{ .re = nan, .im = nan };
    if (z.re == 0 and z.im == 0) return z;

    // log(z + sqrt(z*z + 1)), in the first quadrant.
    const x = @abs(z.re);
    const y = @abs(z.im);
    var r: C = undefined;
    if (x >= 1 / eps or y >= 1 / eps) {
        // About 2z, whose square could overflow.
        r = log(.{ .re = x, .im = y });
        r.re += ln_2;
    } else if (y < 1 and x <= eps) {
        // With c the argument of the logarithm, w = sqrt(1-y^2), and series around x = 0:
        //     |c| = 1 + x/w + O(x^2)
        //     c = (x + w)/w * (w + i y) + O(x^2)
        const w = @sqrt((1 + y) * (1 - y));
        r = .{ .re = m.log1pl(x / w), .im = m.atan2l(y, w) };
    } else if (y < 1 and x * x <= eps) {
        //     |c| = 1 + x/w + x^2/(2 w^2) + O(x^3)
        //     c = 1/w * (w^2 + x w + x^2/(2w) + i y (w + x)) + O(x^3)
        const w2 = (1 + y) * (1 - y);
        const w = @sqrt(w2);
        const second = x * x / 2 / w;
        r = .{ .re = m.log1pl((x + second) / w), .im = m.atan2l(y * (w + x), w2 + x * w + second) };
    } else {
        const root = sqrt(.{ .re = (x - y) * (x + y) + 1, .im = 2 * x * y });
        r = log(.{ .re = root.re + x, .im = root.im + y });
    }
    return .{ .re = math.copysign(r.re, z.re), .im = math.copysign(r.im, z.im) };
}

fn atanh(z: C) C {
    if (!bothFinite(z)) {
        if (math.isInf(z.im)) return .{ .re = signed0(z.re), .im = math.copysign(pi / 2, z.im) };
        if (math.isInf(z.re) or z.re == 0) return .{
            .re = signed0(z.re),
            .im = if (math.isNan(z.im)) nan else math.copysign(pi / 2, z.im),
        };
        return .{ .re = nan, .im = nan };
    }
    if (z.re == 0 and z.im == 0) return z;

    // 1/2 log((1+z)/(1-z)), the real part as 1/4 of the logarithm of
    //     |c|^2 = (y^2 + (1+x)^2) / (y^2 + (1-x)^2)
    const x = z.re;
    const y2 = z.im * z.im;
    const logarithm = if (@abs(x) <= eps)
        // |c|^2 = 1 + 4x/(1+y^2) + O(x^2)
        m.log1pl(4 * x / (1 + y2))
    else if (x * x <= eps) l: {
        // |c|^2 = 1 + 4x/(1+y^2) + 8x^2/(1+y^2)^2 + O(x^3)
        const d = x / (1 + y2);
        break :l m.log1pl(4 * d * (1 + 2 * d));
    } else m.logl(y2 + (1 + x) * (1 + x)) - m.logl(y2 + (1 - x) * (1 - x));
    return .{ .re = 0.25 * logarithm, .im = 0.5 * m.atan2l(2 * z.im, 1 - x * x - y2) };
}
