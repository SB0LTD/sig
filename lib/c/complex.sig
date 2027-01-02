//! The functions of `<complex.h>`. What they compute is musl's, which has it from FreeBSD's msun
//! (cexp, ccosh, csinh, ctanh, csqrt) and OpenBSD's libm (catan).
//!
//! cexp, ccosh, csinh, ctanh: Copyright (c) 2005, 2011 Bruce D. Evans, Steven G. Kargl and David
//! Schultz; csqrt: Copyright (c) 2007 David Schultz. All rights reserved.
//! Redistribution and use in source and binary forms, with or without modification, are permitted
//! provided that the following conditions are met:
//! 1. Redistributions of source code must retain the above copyright notice, this list of conditions
//!    and the following disclaimer.
//! 2. Redistributions in binary form must reproduce the above copyright notice, this list of
//!    conditions and the following disclaimer in the documentation and/or other materials provided
//!    with the distribution.
//! THIS SOFTWARE IS PROVIDED BY THE AUTHOR AND CONTRIBUTORS "AS IS" AND ANY EXPRESS OR IMPLIED
//! WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS
//! FOR A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE AUTHOR OR CONTRIBUTORS BE LIABLE
//! FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT
//! NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR
//! BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT
//! LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS
//! SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
//!
//! catan: Copyright (c) 2008 Stephen L. Moshier <steve@moshier.net>
//! Permission to use, copy, modify, and distribute this software for any purpose with or without fee
//! is hereby granted, provided that the above copyright notice and this permission notice appear in
//! all copies. THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES WITH REGARD
//! TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS. IN NO EVENT
//! SHALL THE AUTHOR BE LIABLE FOR ANY SPECIAL, DIRECT, INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY
//! DAMAGES WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS, WHETHER IN AN ACTION OF CONTRACT,
//! NEGLIGENCE OR OTHER TORTIOUS ACTION, ARISING OUT OF OR IN CONNECTION WITH THE USE OR PERFORMANCE
//! OF THIS SOFTWARE.

const builtin = @import("builtin");
const std = @import("std");
const math = std.math;
const symbol = @import("../c.sig").symbol;
const abi = @import("complex/abi.sig");
const Complex = abi.Complex;

comptime {
    if (builtin.target.isMuslLibC()) {
        exportAll(f32, "f");
        exportAll(f64, "");
        // Where a `long double` is a double, the functions are the same.
        exportAll(if (@typeInfo(c_longdouble).float.bits == 64) f64 else c_longdouble, "l");
    }
    if (builtin.target.isMinGW()) _ = @import("complex/mingw.sig");
}

fn exportAll(comptime T: type, comptime suffix: []const u8) void {
    const F = Functions(T);
    inline for ([_][]const u8{
        "acos", "acosh", "asin", "asinh", "atan", "atanh", "cos",  "cosh", "exp",
        "log",  "proj",  "sin",  "sinh",  "sqrt", "tan",   "tanh",
    }) |name| symbol(abi.unary(T, @field(F, name)), "c" ++ name ++ suffix);
    symbol(abi.unary(T, F.conj), "conj" ++ suffix);
    symbol(abi.binary(T, F.pow), "cpow" ++ suffix);
    inline for ([_][]const u8{ "abs", "arg", "imag", "real" }) |name|
        symbol(abi.real(T, @field(F, name)), "c" ++ name ++ suffix);
}

/// libm, as far as it is needed here.
fn Math(comptime T: type) type {
    return switch (T) {
        f32 => struct {
            extern "c" fn atan2f(y: f32, x: f32) f32;
            extern "c" fn cosf(x: f32) f32;
            extern "c" fn coshf(x: f32) f32;
            extern "c" fn expf(x: f32) f32;
            extern "c" fn hypotf(x: f32, y: f32) f32;
            extern "c" fn logf(x: f32) f32;
            extern "c" fn sinf(x: f32) f32;
            extern "c" fn sinhf(x: f32) f32;
            extern "c" fn tanf(x: f32) f32;
            const atan2 = atan2f;
            const cos = cosf;
            const cosh = coshf;
            const exp = expf;
            const hypot = hypotf;
            const log = logf;
            const sin = sinf;
            const sinh = sinhf;
            const tan = tanf;
        },
        f64 => struct {
            extern "c" fn atan2(y: f64, x: f64) f64;
            extern "c" fn cos(x: f64) f64;
            extern "c" fn cosh(x: f64) f64;
            extern "c" fn exp(x: f64) f64;
            extern "c" fn hypot(x: f64, y: f64) f64;
            extern "c" fn log(x: f64) f64;
            extern "c" fn sin(x: f64) f64;
            extern "c" fn sinh(x: f64) f64;
            extern "c" fn tan(x: f64) f64;
        },
        else => struct {
            extern "c" fn atan2l(y: c_longdouble, x: c_longdouble) c_longdouble;
            extern "c" fn hypotl(x: c_longdouble, y: c_longdouble) c_longdouble;
            extern "c" fn logl(x: c_longdouble) c_longdouble;
            const atan2 = atan2l;
            const hypot = hypotl;
            const log = logl;
        },
    };
}

fn Functions(comptime T: type) type {
    return struct {
        const C = Complex(T);
        const m = Math(T);
        const is_long = T != f32 and T != f64;
        const Bits = @Int(.unsigned, @typeInfo(T).float.bits);

        /// The upper 32 bits of a float or double at which something else has to be done.
        const limits = switch (T) {
            f32 => .{
                .cosh_is_exp = 0x41100000, // 9
                .tanh_is_1 = 0x41300000, // 11
                .exp_overflows = 0x42b17218, // 88.7
                .scaled_exp_overflows = 0x43400074, // 192
                .scaled_cosh_overflows = 0x4340b1e7, // 192.7
            },
            f64 => .{
                .cosh_is_exp = 0x40360000, // 22
                .tanh_is_1 = 0x40360000, // 22
                .exp_overflows = 0x40862e42, // 709.7
                .scaled_exp_overflows = 0x4096b8e4, // 1454.3
                .scaled_cosh_overflows = 0x4096bbaa, // 1455
            },
            else => unreachable,
        };
        const huge: T = switch (T) {
            f32 => 0x1p127,
            f64 => 0x1p1023,
            else => unreachable,
        };

        fn top(x: T) u32 {
            return @truncate(@as(Bits, @bitCast(x)) >> (@bitSizeOf(Bits) - 32));
        }
        /// musl has no function of its own for `long double`.
        fn asDouble(comptime name: []const u8, z: C) C {
            const r = @field(Functions(f64), name)(.{ .re = @floatCast(z.re), .im = @floatCast(z.im) });
            return .{ .re = r.re, .im = r.im };
        }

        fn real(z: C) T {
            return z.re;
        }
        fn imag(z: C) T {
            return z.im;
        }
        fn abs(z: C) T {
            return m.hypot(z.re, z.im);
        }
        fn arg(z: C) T {
            return m.atan2(z.im, z.re);
        }
        fn conj(z: C) C {
            return .{ .re = z.re, .im = -z.im };
        }
        fn proj(z: C) C {
            if (math.isInf(z.re) or math.isInf(z.im)) return .{ .re = math.inf(T), .im = math.copysign(@as(T, 0), z.im) };
            return z;
        }

        /// log(z) = log(|z|) + i arg(z)
        fn log(z: C) C {
            return .{ .re = m.log(abs(z)), .im = arg(z) };
        }
        /// pow(z, c) = exp(c log(z)), see C99 G.6.4.1.
        fn pow(z: C, c: C) C {
            return exp(product(T, c, log(z)));
        }

        fn exp(z: C) C {
            if (is_long) return asDouble("exp", z);
            const x = z.re;
            const y = z.im;
            // cexp(x + I 0) = exp(x) + I 0
            if (y == 0) return .{ .re = m.exp(x), .im = y };
            // cexp(0 + I y) = cos(y) + I sin(y)
            if (x == 0) return .{ .re = m.cos(y), .im = m.sin(y) };
            if (!math.isFinite(y)) {
                // cexp(finite|NaN +- I Inf|NaN) = NaN + I NaN
                if (!math.isInf(x)) return .{ .re = y - y, .im = y - y };
                // cexp(-Inf +- I Inf|NaN) = 0 + I 0
                if (x < 0) return .{ .re = 0, .im = 0 };
                // cexp(+Inf +- I Inf|NaN) = Inf + I NaN
                return .{ .re = x, .im = y - y };
            }
            // What is negative is above both.
            if (top(x) >= limits.exp_overflows and top(x) <= limits.scaled_exp_overflows) return expScaled(x, y, 0);
            // Also for x that is infinite or NaN, or so large that the result overflows for every y.
            const e = m.exp(x);
            return .{ .re = e * m.cos(y), .im = e * m.sin(y) };
        }

        /// exp(x + I y) * 2^scale, for x so large that exp(x) overflows, and exp(x) * 2^-(bits of
        /// the mantissa) does not. `scale` is 0 or -1.
        fn expScaled(x: T, y: T, scale: i32) C {
            const mantissa = math.floatMantissaBits(T);
            const bias = math.floatExponentMax(T);
            // exp(x) = exp(x - k ln2) * 2^k, with a k for which |exp(k ln2) - 2^k| is small.
            const k: i32 = if (T == f32) 235 else 1799;
            const k_ln2: T = if (T == f32) 162.88958740 else 1246.97177782734161156;
            const bits: Bits = @bitCast(m.exp(x - k_ln2));
            // With the largest exponent, a multiplication with a tiny number loses nothing.
            const e: T = @bitCast((bits & ((1 << mantissa) - 1)) | (@as(Bits, 2 * bias) << mantissa));
            const exponent = @as(i32, @intCast(bits >> mantissa)) - 2 * bias + k + scale;
            const half = @divTrunc(exponent, 2);
            const a = powerOfTwo(half);
            const b = powerOfTwo(exponent - half);
            return .{ .re = m.cos(y) * e * a * b, .im = m.sin(y) * e * a * b };
        }
        fn powerOfTwo(n: i32) T {
            return @bitCast(@as(Bits, @intCast(n + math.floatExponentMax(T))) << math.floatMantissaBits(T));
        }

        /// cosh(x + I y) = cosh(x) cos(y) + I sinh(x) sin(y)
        ///
        /// The exceptional values are those of C99 G.6.2.4. `d(NaN)` is a NaN made quiet, `dNaN` the
        /// one of an invalid operation.
        fn cosh(z: C) C {
            if (is_long) return asDouble("cosh", z);
            const x = z.re;
            const y = z.im;
            const ix = top(x) & 0x7fffffff;
            if (math.isFinite(x) and math.isFinite(y)) {
                if (y == 0) return .{ .re = m.cosh(x), .im = x * y };
                if (ix < limits.cosh_is_exp) return .{ .re = m.cosh(x) * m.cos(y), .im = m.sinh(x) * m.sin(y) };
                // cosh(x) ~= exp(|x|) / 2
                if (ix < limits.exp_overflows) {
                    const h = m.exp(@abs(x)) * 0.5;
                    return .{ .re = h * m.cos(y), .im = math.copysign(h, x) * m.sin(y) };
                }
                if (ix < limits.scaled_cosh_overflows) {
                    const r = expScaled(@abs(x), y, -1);
                    return .{ .re = r.re, .im = r.im * math.copysign(@as(T, 1), x) };
                }
                // The result always overflows.
                const h = huge * x;
                return .{ .re = h * h * m.cos(y), .im = h * m.sin(y) };
            }
            // cosh(+-0 +- I Inf) = dNaN + I sign(d(+-0, dNaN))0, invalid.
            // cosh(+-0 +- I NaN) = d(NaN) + I sign(d(+-0, NaN))0.
            if (x == 0) return .{ .re = y - y, .im = math.copysign(@as(T, 0), x * (y - y)) };
            if (y == 0) {
                // cosh(+-Inf +- I 0) = +Inf + I (+-)(+-)0.
                if (math.isInf(x)) return .{ .re = x * x, .im = math.copysign(@as(T, 0), x) * y };
                // cosh(NaN +- I 0) = d(NaN) + I sign(d(NaN, +-0))0.
                return .{ .re = x * x, .im = math.copysign(@as(T, 0), (x + x) * y) };
            }
            // cosh(x +- I Inf) = dNaN + I dNaN, invalid.
            // cosh(x + I NaN) = d(NaN) + I d(NaN).
            if (math.isFinite(x)) return .{ .re = y - y, .im = x * (y - y) };
            if (math.isInf(x)) {
                // cosh(+-Inf + I NaN) = +Inf + I d(NaN).
                // cosh(+-Inf +- I Inf) = +Inf + I dNaN, invalid.
                if (!math.isFinite(y)) return .{ .re = x * x, .im = x * (y - y) };
                // cosh(+-Inf + I y) = +Inf cos(y) +- I Inf sin(y)
                return .{ .re = (x * x) * m.cos(y), .im = x * m.sin(y) };
            }
            // cosh(NaN + I NaN|Inf|y) = d(NaN) + I d(NaN).
            return .{ .re = (x * x) * (y - y), .im = (x + x) * (y - y) };
        }

        /// sinh(x + I y) = sinh(x) cos(y) + I cosh(x) sin(y)
        fn sinh(z: C) C {
            if (is_long) return asDouble("sinh", z);
            const x = z.re;
            const y = z.im;
            const ix = top(x) & 0x7fffffff;
            if (math.isFinite(x) and math.isFinite(y)) {
                if (y == 0) return .{ .re = m.sinh(x), .im = y };
                if (ix < limits.cosh_is_exp) return .{ .re = m.sinh(x) * m.cos(y), .im = m.cosh(x) * m.sin(y) };
                if (ix < limits.exp_overflows) {
                    const h = m.exp(@abs(x)) * 0.5;
                    return .{ .re = math.copysign(h, x) * m.cos(y), .im = h * m.sin(y) };
                }
                if (ix < limits.scaled_cosh_overflows) {
                    const r = expScaled(@abs(x), y, -1);
                    return .{ .re = r.re * math.copysign(@as(T, 1), x), .im = r.im };
                }
                const h = huge * x;
                return .{ .re = h * m.cos(y), .im = h * h * m.sin(y) };
            }
            // sinh(+-0 +- I Inf) = sign(d(+-0, dNaN))0 + I dNaN, invalid.
            // sinh(+-0 +- I NaN) = sign(d(+-0, NaN))0 + I d(NaN).
            if (x == 0) return .{ .re = math.copysign(@as(T, 0), x * (y - y)), .im = y - y };
            // sinh(+-Inf +- I 0) = +-Inf + I +-0.
            // sinh(NaN +- I 0) = d(NaN) + I +-0.
            if (y == 0) return .{ .re = x, .im = y };
            // sinh(x +- I Inf) = dNaN + I dNaN, invalid.
            // sinh(x + I NaN) = d(NaN) + I d(NaN).
            if (math.isFinite(x)) return .{ .re = y - y, .im = x * (y - y) };
            if (math.isInf(x)) {
                // sinh(+-Inf + I NaN) = +Inf + I d(NaN).
                // sinh(+-Inf +- I Inf) = +Inf + I dNaN, invalid.
                if (!math.isFinite(y)) return .{ .re = x * x, .im = x * (y - y) };
                // sinh(+-Inf + I y) = +-Inf cos(y) + I Inf sin(y)
                return .{ .re = x * m.cos(y), .im = math.inf(T) * m.sin(y) };
            }
            // sinh(NaN + I NaN|Inf|y) = d(NaN) + I d(NaN).
            return .{ .re = (x * x) * (y - y), .im = (x + x) * (y - y) };
        }

        /// Kahan's algorithm ("Branch Cuts for Complex Elementary Functions or Much Ado About
        /// Nothing's Sign Bit", 1987), but for large x. With
        ///     t = tan(y), beta = 1 / cos^2(y), s = sinh(x), rho = cosh(x)
        /// it is
        ///     tanh(z) = (beta rho s + I t) / (1 + beta s^2)
        /// tan(y) cannot overflow in these precisions.
        fn tanh(z: C) C {
            if (is_long) return asDouble("tanh", z);
            const x = z.re;
            const y = z.im;
            // ctanh(NaN + I 0) = NaN + I 0
            // ctanh(NaN + I y) = NaN + I NaN for y != 0
            if (math.isNan(x)) return .{ .re = x, .im = if (y == 0) y else x * y };
            // ctanh(+-Inf +- I Inf) = +-1 +- 0
            // ctanh(+-Inf + I y) = +-1 + 0 sin(2y) for y finite
            // No sin(Inf), which would be invalid.
            if (math.isInf(x)) return .{
                .re = math.copysign(@as(T, 1), x),
                .im = math.copysign(@as(T, 0), if (math.isInf(y)) y else m.sin(y) * m.cos(y)),
            };
            // ctanh(+-0 + I NaN|Inf) = +-0 + I NaN
            // ctanh(x + I NaN|Inf) = NaN + I NaN
            if (!math.isFinite(y)) return .{ .re = if (x != 0) y - y else x, .im = y - y };
            if ((top(x) & 0x7fffffff) >= limits.tanh_is_1) {
                // +-1 + I 2 sin(2y) / exp(2x), because sinh^2(x) ~= exp(2x) / 4. So written nothing
                // overflows.
                const e = m.exp(-@abs(x));
                return .{ .re = math.copysign(@as(T, 1), x), .im = 4 * m.sin(y) * m.cos(y) * e * e };
            }
            const t = m.tan(y);
            const beta = 1 + t * t;
            const s = m.sinh(x);
            const rho = @sqrt(1 + s * s);
            const denominator = 1 + beta * s * s;
            return .{ .re = (beta * rho * s) / denominator, .im = t / denominator };
        }

        /// cos(z) = cosh(i z)
        fn cos(z: C) C {
            return cosh(z.timesI());
        }
        /// sin(z) = -i sinh(i z)
        fn sin(z: C) C {
            return sinh(z.timesI()).overI();
        }
        /// tan(z) = -i tanh(i z)
        fn tan(z: C) C {
            return tanh(z.timesI()).overI();
        }

        fn sqrt(z: C) C {
            if (is_long) return asDouble("sqrt", z);
            if (z.re == 0 and z.im == 0) return .{ .re = 0, .im = z.im };
            if (math.isInf(z.im)) return .{ .re = math.inf(T), .im = z.im };
            // Invalid if the imaginary part is not a NaN.
            if (math.isNan(z.re)) return .{ .re = z.re, .im = (z.im - z.im) / (z.im - z.im) };
            if (math.isInf(z.re)) {
                // csqrt(-inf + NaN i) = NaN +- inf i
                // csqrt(-inf + y i) = 0 + inf i
                if (z.re < 0) return .{ .re = @abs(z.im - z.im), .im = math.copysign(z.re, z.im) };
                // csqrt(inf + NaN i) = inf + NaN i
                // csqrt(inf + y i) = inf + 0 i
                return .{ .re = z.re, .im = math.copysign(z.im - z.im, z.im) };
            }
            // A NaN as imaginary part is right in what follows.

            // Algorithm 312, CACM vol 10, Oct 1967, in double precision also for a float: that
            // cannot overflow and is nearly always rounded right. A double overflows from
            // DBL_MAX / (1 + sqrt(2)) on.
            var a: f64 = z.re;
            var b: f64 = z.im;
            const threshold = 0x1.a827999fcef32p+1022;
            const large = T == f64 and (@abs(a) >= threshold or @abs(b) >= threshold);
            if (large) {
                a *= 0.25;
                b *= 0.25;
            }
            const t = @sqrt((@abs(a) + Math(f64).hypot(a, b)) * 0.5);
            const r: C = if (a >= 0)
                .{ .re = @floatCast(t), .im = @floatCast(b / (2 * t)) }
            else
                .{ .re = @floatCast(@abs(b) / (2 * t)), .im = math.copysign(@as(T, @floatCast(t)), z.im) };
            return if (large) .{ .re = r.re * 2, .im = r.im * 2 } else r;
        }

        /// asin(z) = -i log(i z + sqrt(1 - z*z))
        fn asin(z: C) C {
            const x = z.re;
            const y = z.im;
            const root = sqrt(.{ .re = 1 - (x - y) * (x + y), .im = -2 * x * y });
            return log(.{ .re = -y + root.re, .im = x + root.im }).overI();
        }
        /// acos(z) = pi/2 - asin(z)
        fn acos(z: C) C {
            const s = asin(z);
            return .{ .re = @as(T, math.pi / 2.0) - s.re, .im = -s.im };
        }
        /// acosh(z) = i acos(z)
        fn acosh(z: C) C {
            const r = acos(z);
            return if (math.signbit(z.im)) r.overI() else r.timesI();
        }
        /// asinh(z) = -i asin(i z)
        fn asinh(z: C) C {
            return asin(z.timesI()).overI();
        }

        /// With z = x + i y:
        ///     Re = 1/2 arctan(2x / (1 - x^2 - y^2)) + k pi
        ///     Im = 1/4 log((x^2 + (y+1)^2) / (x^2 + (y-1)^2))
        fn atan(z: C) C {
            const x = z.re;
            const y = z.im;
            const x2 = x * x;
            const angle = 0.5 * m.atan2(2 * x, 1 - x2 - (y * y));
            const below = y - 1;
            const above = y + 1;
            const quotient = (x2 + (above * above)) / (x2 + (below * below));
            return .{ .re = withoutPi(angle), .im = 0.25 * m.log(quotient) };
        }
        /// Takes off the nearest multiple of pi, which is subtracted in three pieces.
        fn withoutPi(x: T) T {
            const pieces: [3]comptime_float = switch (@typeInfo(T).float.bits) {
                32 => .{ 3.140625, 9.67502593994140625E-4, 1.509957990978376432E-7 },
                64 => .{ 3.14159265160560607910E0, 1.98418714791870343106E-9, 1.14423774522196636802E-17 },
                else => .{ 3.14159265358979323829596852490908531763125, 1.6667485837041756656403424829301998703007e-19, 1.8830410776607851167459095484560349402753e-39 },
            };
            // A float is reduced in double precision.
            const W = if (T == f32) f64 else T;
            const t = x / @as(T, math.pi);
            const nearest: T = @trunc(if (t >= 0) t + 0.5 else t - 0.5);
            // musl has an integer here: the zero has no sign.
            const multiple: W = nearest + 0.0;
            return @floatCast(((@as(W, x) - multiple * pieces[0]) - multiple * pieces[1]) - multiple * pieces[2]);
        }
        /// atanh(z) = -i atan(i z)
        fn atanh(z: C) C {
            return atan(z.timesI()).overI();
        }
    };
}

/// As C multiplies (C17, Annex G): infinities survive next to NaNs.
pub fn product(comptime T: type, x: Complex(T), y: Complex(T)) Complex(T) {
    var a = x.re;
    var b = x.im;
    var c = y.re;
    var d = y.im;
    const ac = a * c;
    const bd = b * d;
    const ad = a * d;
    const bc = b * c;
    const r: Complex(T) = .{ .re = ac - bd, .im = ad + bc };
    if (!math.isNan(r.re) or !math.isNan(r.im)) return r;

    var again = false;
    if (math.isInf(a) or math.isInf(b)) {
        a = unit(T, a);
        b = unit(T, b);
        c = numberOr0(T, c);
        d = numberOr0(T, d);
        again = true;
    }
    if (math.isInf(c) or math.isInf(d)) {
        c = unit(T, c);
        d = unit(T, d);
        a = numberOr0(T, a);
        b = numberOr0(T, b);
        again = true;
    }
    if (!again and (math.isInf(ac) or math.isInf(bd) or math.isInf(ad) or math.isInf(bc))) {
        a = numberOr0(T, a);
        b = numberOr0(T, b);
        c = numberOr0(T, c);
        d = numberOr0(T, d);
        again = true;
    }
    if (!again) return r;
    return .{ .re = math.inf(T) * (a * c - b * d), .im = math.inf(T) * (a * d + b * c) };
}
/// 1 for an infinity, else 0, with the sign.
fn unit(comptime T: type, x: T) T {
    return math.copysign(@as(T, if (math.isInf(x)) 1 else 0), x);
}
fn numberOr0(comptime T: type, x: T) T {
    return if (math.isNan(x)) math.copysign(@as(T, 0), x) else x;
}

// The functions of libm come from the C library that the test is linked with.
const can_test = builtin.link_libc;
const expect = std.testing.expect;

fn expectNear(comptime T: type, re: T, im: T, z: Complex(T)) !void {
    const tolerance = 32 * math.floatEps(T);
    try std.testing.expectApproxEqAbs(re, z.re, tolerance * @max(1, @abs(re)));
    try std.testing.expectApproxEqAbs(im, z.im, tolerance * @max(1, @abs(im)));
}

test "elementary functions" {
    if (comptime !can_test) return error.SkipZigTest;
    inline for (.{ f32, f64 }) |T| {
        const F = Functions(T);
        // exp(1 + 2i)
        try expectNear(T, -1.1312043837568135, 2.4717266720048188, F.exp(.{ .re = 1, .im = 2 }));
        // (3 + 4i) = (2 + i)^2
        try expectNear(T, 2, 1, F.sqrt(.{ .re = 3, .im = 4 }));
        try expectNear(T, 1, -2, F.sqrt(.{ .re = -3, .im = -4 }));
        try expectNear(T, 1.6094379124341003, 0.9272952180016122, F.log(.{ .re = 3, .im = 4 }));
        try expect(F.abs(.{ .re = 3, .im = -4 }) == 5);
        // i^2
        try expectNear(T, -1, 0, F.pow(.{ .re = 0, .im = 1 }, .{ .re = 2, .im = 0 }));
        // cosh(1 + i), sinh(1 + i), tanh(1 + i)
        try expectNear(T, 0.8337300251311491, 0.9888977057628651, F.cosh(.{ .re = 1, .im = 1 }));
        try expectNear(T, 0.6349639147847361, 1.2984575814159773, F.sinh(.{ .re = 1, .im = 1 }));
        try expectNear(T, 1.0839233273386946, 0.2717525853195118, F.tanh(.{ .re = 1, .im = 1 }));
        // There and back.
        const z: Complex(T) = .{ .re = 0.25, .im = -0.5 };
        try expectNear(T, z.re, z.im, F.sin(F.asin(z)));
        try expectNear(T, z.re, z.im, F.cos(F.acos(z)));
        try expectNear(T, z.re, z.im, F.tan(F.atan(z)));
        try expectNear(T, z.re, z.im, F.sinh(F.asinh(z)));
        try expectNear(T, z.re, z.im, F.cosh(F.acosh(z)));
        try expectNear(T, z.re, z.im, F.tanh(F.atanh(z)));
    }
}

test "large arguments" {
    if (comptime !can_test) return error.SkipZigTest;
    // exp(710) overflows, half of it does not.
    const z = Functions(f64).exp(.{ .re = 710, .im = math.pi / 3.0 });
    try expect(math.isFinite(z.re));
    try std.testing.expectApproxEqRel(@as(f64, 1.1169973830808557e308), z.re, 1e-12);
    const large = Functions(f64).sqrt(.{ .re = math.floatMax(f64), .im = math.floatMax(f64) });
    try expect(math.isFinite(large.re) and math.isFinite(large.im));
    try expect(Functions(f64).tanh(.{ .re = 1000, .im = 1 }).re == 1);
}

test "infinities, NaNs and the signs of zeros" {
    if (comptime !can_test) return error.SkipZigTest;
    inline for (.{ f32, f64 }) |T| {
        const F = Functions(T);
        const inf = math.inf(T);
        const nan = math.nan(T);
        const a = F.sqrt(.{ .re = nan, .im = -inf });
        try expect(a.re == inf and a.im == -inf);
        const b = F.sqrt(.{ .re = -4, .im = -0.0 });
        try expect(b.re == 0 and b.im == -2);
        const c = F.exp(.{ .re = -inf, .im = nan });
        try expect(c.re == 0 and c.im == 0);
        const d = F.proj(.{ .re = nan, .im = -inf });
        try expect(d.re == inf and math.isNegativeZero(d.im));
        const e = F.tanh(.{ .re = -inf, .im = inf });
        try expect(e.re == -1 and e.im == 0);
        const f = F.cosh(.{ .re = -inf, .im = 0 });
        try expect(f.re == inf and math.isNegativeZero(f.im));
        const g = product(T, .{ .re = inf, .im = nan }, .{ .re = 1, .im = 1 });
        try expect(math.isInf(g.re) or math.isInf(g.im));
    }
}
