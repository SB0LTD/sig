//! Bessel functions of the first and second kind.
//!
//! From musl's src/math/j0.c, j1.c and jn.c, which come from FreeBSD.
//!
//! Copyright (C) 1993 by Sun Microsystems, Inc. All rights reserved.
//! Developed at SunSoft, a Sun Microsystems, Inc. business. Permission to use,
//! copy, modify, and distribute this software is freely granted, provided that
//! this notice is preserved.

const std = @import("std");
const math = std.math;

const symbol = @import("../../c.sig").symbol;
const fp = @import("fp.sig");

comptime {
    if (fp.is_musl) {
        symbol(&j0, "j0");
        symbol(&j0f, "j0f");
        symbol(&j1, "j1");
        symbol(&j1f, "j1f");
        symbol(&jn, "jn");
        symbol(&jnf, "jnf");
        symbol(&y0, "y0");
        symbol(&y0f, "y0f");
        symbol(&y1, "y1");
        symbol(&y1f, "y1f");
        symbol(&yn, "yn");
        symbol(&ynf, "ynf");
    }
}

fn j0(x: f64) callconv(.c) f64 {
    return firstZero(f64, x);
}

fn j0f(x: f32) callconv(.c) f32 {
    return firstZero(f32, x);
}

fn j1(x: f64) callconv(.c) f64 {
    return firstOne(f64, x);
}

fn j1f(x: f32) callconv(.c) f32 {
    return firstOne(f32, x);
}

fn jn(n: c_int, x: f64) callconv(.c) f64 {
    return first(f64, n, x);
}

fn jnf(n: c_int, x: f32) callconv(.c) f32 {
    return first(f32, n, x);
}

fn y0(x: f64) callconv(.c) f64 {
    return secondZero(f64, x);
}

fn y0f(x: f32) callconv(.c) f32 {
    return secondZero(f32, x);
}

fn y1(x: f64) callconv(.c) f64 {
    return secondOne(f64, x);
}

fn y1f(x: f32) callconv(.c) f32 {
    return secondOne(f32, x);
}

fn yn(n: c_int, x: f64) callconv(.c) f64 {
    return second(f64, n, x);
}

fn ynf(n: c_int, x: f32) callconv(.c) f32 {
    return second(f32, n, x);
}

const inv_sqrt_pi = 5.64189583547756279280e-01;
const two_over_pi = 6.36619772367581382433e-01;

/// A quotient of two polynomials, lowest power first. The coefficients are for
/// f64, and the ones of the C code for f32 are these, rounded.
const Ratio = struct {
    p: []const comptime_float,
    q: []const comptime_float,

    inline fn at(comptime ratio: Ratio, comptime T: type, x: T) T {
        return fp.polyOf(T, x, ratio.p) / fp.polyOf(T, x, ratio.q);
    }
};

/// A function of 1/x^2 for x >= 2, in pieces: from 8 up, down to 4.5454, down
/// to 2.8570, and down to 2.
fn piecewise(comptime T: type, x: T, comptime pieces: [4]Ratio) T {
    const ix = fp.absWord(x);
    const z = 1.0 / (x * x);
    if (x >= 8.0) return pieces[0].at(T, z);
    if (ix >= if (T == f32) 0x409173eb else 0x40122e8b) return pieces[1].at(T, z);
    if (ix >= if (T == f32) 0x4036d917 else 0x4006db6d) return pieces[2].at(T, z);
    return pieces[3].at(T, z);
}

/// Above, x has no fraction bits that matter to the corrections P and Q.
fn correctionEnd(comptime T: type) comptime_float {
    return if (T == f32) 0x1p50 else 0x1p129;
}

/// Above, 2x overflows.
fn doubleEnd(comptime T: type) comptime_float {
    return if (T == f32) 0x1p127 else 0x1p1023;
}

// Order 0

const p0 = [4]Ratio{
    .{
        .p = &.{
            0.00000000000000000000e+00,
            -7.03124999999900357484e-02,
            -8.08167041275349795626e+00,
            -2.57063105679704847262e+02,
            -2.48521641009428822144e+03,
            -5.25304380490729545272e+03,
        },
        .q = &.{
            1.0,
            1.16534364619668181717e+02,
            3.83374475364121826715e+03,
            4.05978572648472545552e+04,
            1.16752972564375915681e+05,
            4.76277284146730962675e+04,
        },
    },
    .{
        .p = &.{
            -1.14125464691894502584e-11,
            -7.03124940873599280078e-02,
            -4.15961064470587782438e+00,
            -6.76747652265167261021e+01,
            -3.31231299649172967747e+02,
            -3.46433388365604912451e+02,
        },
        .q = &.{
            1.0,
            6.07539382692300335975e+01,
            1.05125230595704579173e+03,
            5.97897094333855784498e+03,
            9.62544514357774460223e+03,
            2.40605815922939109441e+03,
        },
    },
    .{
        .p = &.{
            -2.54704601771951915620e-09,
            -7.03119616381481654654e-02,
            -2.40903221549529611423e+00,
            -2.19659774734883086467e+01,
            -5.80791704701737572236e+01,
            -3.14479470594888503854e+01,
        },
        .q = &.{
            1.0,
            3.58560338055209726349e+01,
            3.61513983050303863820e+02,
            1.19360783792111533330e+03,
            1.12799679856907414432e+03,
            1.73580930813335754692e+02,
        },
    },
    .{
        .p = &.{
            -8.87534333032526411254e-08,
            -7.03030995483624743247e-02,
            -1.45073846780952986357e+00,
            -7.63569613823527770791e+00,
            -1.11931668860356747786e+01,
            -3.23364579351335335033e+00,
        },
        .q = &.{
            1.0,
            2.22202997532088808441e+01,
            1.36206794218215208048e+02,
            2.70470278658083486789e+02,
            1.53875394208320329881e+02,
            1.46576176948256193810e+01,
        },
    },
};

const q0 = [4]Ratio{
    .{
        .p = &.{
            0.00000000000000000000e+00,
            7.32421874999935051953e-02,
            1.17682064682252693899e+01,
            5.57673380256401856059e+02,
            8.85919720756468632317e+03,
            3.70146267776887834771e+04,
        },
        .q = &.{
            1.0,
            1.63776026895689824414e+02,
            8.09834494656449805916e+03,
            1.42538291419120476348e+05,
            8.03309257119514397345e+05,
            8.40501579819060512818e+05,
            -3.43899293537866615225e+05,
        },
    },
    .{
        .p = &.{
            1.84085963594515531381e-11,
            7.32421766612684765896e-02,
            5.83563508962056953777e+00,
            1.35111577286449829671e+02,
            1.02724376596164097464e+03,
            1.98997785864605384631e+03,
        },
        .q = &.{
            1.0,
            8.27766102236537761883e+01,
            2.07781416421392987104e+03,
            1.88472887785718085070e+04,
            5.67511122894947329769e+04,
            3.59767538425114471465e+04,
            -5.35434275601944773371e+03,
        },
    },
    .{
        .p = &.{
            4.37741014089738620906e-09,
            7.32411180042911447163e-02,
            3.34423137516170720929e+00,
            4.26218440745412650017e+01,
            1.70808091340565596283e+02,
            1.66733948696651168575e+02,
        },
        .q = &.{
            1.0,
            4.87588729724587182091e+01,
            7.09689221056606015736e+02,
            3.70414822620111362994e+03,
            6.46042516752568917582e+03,
            2.51633368920368957333e+03,
            -1.49247451836156386662e+02,
        },
    },
    .{
        .p = &.{
            1.50444444886983272379e-07,
            7.32234265963079278272e-02,
            1.99819174093815998816e+00,
            1.44956029347885735348e+01,
            3.16662317504781540833e+01,
            1.62527075710929267416e+01,
        },
        .q = &.{
            1.0,
            3.03655848355219184498e+01,
            2.69348118608049844624e+02,
            8.44783757595320139444e+02,
            8.82935845112488550512e+02,
            2.12666388511798828631e+02,
            -5.31095493882666946917e+00,
        },
    },
};

/// For x >= 2:
/// j0(x) = sqrt(2/(pi*x))*(p0(x)*cos(x-pi/4)-q0(x)*sin(x-pi/4))
/// y0(x) = sqrt(2/(pi*x))*(p0(x)*sin(x-pi/4)+q0(x)*cos(x-pi/4))
///
/// sin(x-pi/4) = (sin(x) - cos(x))/sqrt(2)
/// cos(x-pi/4) = (sin(x) + cos(x))/sqrt(2)
/// sin(x) +- cos(x) = -cos(2x)/(sin(x) -+ cos(x)), where that cancels less
fn largeZero(comptime T: type, x: T, kind: enum { first, second }) T {
    // f64 for f32 too: these sums cancel.
    const s: f64 = @sin(@as(f64, x));
    const c: f64 = if (kind == .second) -@cos(@as(f64, x)) else @cos(@as(f64, x));
    var cc = s + c;
    if (x < doubleEnd(T)) {
        var ss = s - c;
        const z = -@cos(2.0 * @as(f64, x));
        if (s * c < 0.0) {
            cc = z / ss;
        } else {
            ss = z / cc;
        }
        if (x < correctionEnd(T)) {
            if (kind == .second) ss = -ss;
            const p = 1.0 + piecewise(T, x, p0);
            const q = (-0.125 + piecewise(T, x, q0)) / x;
            cc = p * cc - q * ss;
        }
    }
    return @floatCast(@as(T, inv_sqrt_pi) * cc / @sqrt(x));
}

fn firstZero(comptime T: type, x: T) T {
    if (!math.isFinite(x)) return 1.0 / (x * x);
    const ax = @abs(x);
    if (ax >= 2.0) return largeZero(T, ax, .first);
    if (ax >= if (T == f32) 0x1p-11 else 0x1p-13) {
        const z = ax * ax;
        const ratio: Ratio = .{
            .p = &.{
                1.56249999999999947958e-02,
                -1.89979294238854721751e-04,
                1.82954049532700665670e-06,
                -4.61832688532103189199e-09,
            },
            .q = &.{
                1.0,
                1.56191029464890010492e-02,
                1.16926784663337450260e-04,
                5.13546550207318111446e-07,
                1.16614003333790000205e-09,
            },
        };
        const r = z * fp.polyOf(T, z, ratio.p);
        const s = fp.polyOf(T, z, ratio.q);
        return (1.0 + ax / 2.0) * (1.0 - ax / 2.0) + z * (r / s);
    }
    // 1 - x^2/4, and inexact for tiny x, without an underflow.
    if (ax >= if (T == f32) 0x1p-60 else 0x1p-127) return 1.0 - 0.25 * ax * ax;
    return 1.0 - ax;
}

/// The result of y0, y1 and yn where x is not a positive finite number.
fn secondSpecial(comptime T: type, x: T) T {
    if (x == 0.0) return fp.divByZero(T, true);
    if (fp.signBit(x)) return fp.invalid(T);
    return 1.0 / x;
}

fn secondZero(comptime T: type, x: T) T {
    if (!(x > 0.0 and math.isFinite(x))) return secondSpecial(T, x);
    if (x >= 2.0) return largeZero(T, x, .second);

    const ratio: Ratio = .{
        .p = &.{
            -7.38042951086872317523e-02,
            1.76666452509181115538e-01,
            -1.38185671945596898896e-02,
            3.47453432093683650238e-04,
            -3.81407053724364161125e-06,
            1.95590137035022920206e-08,
            -3.98205194132103398453e-11,
        },
        .q = &.{
            1.0,
            1.27304834834123699328e-02,
            7.60068627350353253702e-05,
            2.59150851840457805467e-07,
            4.41110311332675467403e-10,
        },
    };
    if (x >= if (T == f32) 0x1p-13 else 0x1p-27) {
        return ratio.at(T, x * x) + two_over_pi * (firstZero(T, x) * @log(x));
    }
    return ratio.p[0] + two_over_pi * @log(x);
}

// Order 1

const p1 = [4]Ratio{
    .{
        .p = &.{
            0.00000000000000000000e+00,
            1.17187499999988647970e-01,
            1.32394806593073575129e+01,
            4.12051854307378562225e+02,
            3.87474538913960532227e+03,
            7.91447954031891731574e+03,
        },
        .q = &.{
            1.0,
            1.14207370375678408436e+02,
            3.65093083420853463394e+03,
            3.69562060269033463555e+04,
            9.76027935934950801311e+04,
            3.08042720627888811578e+04,
        },
    },
    .{
        .p = &.{
            1.31990519556243522749e-11,
            1.17187493190614097638e-01,
            6.80275127868432871736e+00,
            1.08308182990189109773e+02,
            5.17636139533199752805e+02,
            5.28715201363337541807e+02,
        },
        .q = &.{
            1.0,
            5.92805987221131331921e+01,
            9.91401418733614377743e+02,
            5.35326695291487976647e+03,
            7.84469031749551231769e+03,
            1.50404688810361062679e+03,
        },
    },
    .{
        .p = &.{
            3.02503916137373618024e-09,
            1.17186865567253592491e-01,
            3.93297750033315640650e+00,
            3.51194035591636932736e+01,
            9.10550110750781271918e+01,
            4.85590685197364919645e+01,
        },
        .q = &.{
            1.0,
            3.47913095001251519989e+01,
            3.36762458747825746741e+02,
            1.04687139975775130551e+03,
            8.90811346398256432622e+02,
            1.03787932439639277504e+02,
        },
    },
    .{
        .p = &.{
            1.07710830106873743082e-07,
            1.17176219462683348094e-01,
            2.36851496667608785174e+00,
            1.22426109148261232917e+01,
            1.76939711271687727390e+01,
            5.07352312588818499250e+00,
        },
        .q = &.{
            1.0,
            2.14364859363821409488e+01,
            1.25290227168402751090e+02,
            2.32276469057162813669e+02,
            1.17679373287147100768e+02,
            8.36463893371618283368e+00,
        },
    },
};

const q1 = [4]Ratio{
    .{
        .p = &.{
            0.00000000000000000000e+00,
            -1.02539062499992714161e-01,
            -1.62717534544589987888e+01,
            -7.59601722513950107896e+02,
            -1.18498066702429587167e+04,
            -4.84385124285750353010e+04,
        },
        .q = &.{
            1.0,
            1.61395369700722909556e+02,
            7.82538599923348465381e+03,
            1.33875336287249578163e+05,
            7.19657723683240939863e+05,
            6.66601232617776375264e+05,
            -2.94490264303834643215e+05,
        },
    },
    .{
        .p = &.{
            -2.08979931141764104297e-11,
            -1.02539050241375426231e-01,
            -8.05644828123936029840e+00,
            -1.83669607474888380239e+02,
            -1.37319376065508163265e+03,
            -2.61244440453215656817e+03,
        },
        .q = &.{
            1.0,
            8.12765501384335777857e+01,
            1.99179873460485964642e+03,
            1.74684851924908907677e+04,
            4.98514270910352279316e+04,
            2.79480751638918118260e+04,
            -4.71918354795128470869e+03,
        },
    },
    .{
        .p = &.{
            -5.07831226461766561369e-09,
            -1.02537829820837089745e-01,
            -4.61011581139473403113e+00,
            -5.78472216562783643212e+01,
            -2.28244540737631695038e+02,
            -2.19210128478909325622e+02,
        },
        .q = &.{
            1.0,
            4.76651550323729509273e+01,
            6.73865112676699709482e+02,
            3.38015286679526343505e+03,
            5.54772909720722782367e+03,
            1.90311919338810798763e+03,
            -1.35201191444307340817e+02,
        },
    },
    .{
        .p = &.{
            -1.78381727510958865572e-07,
            -1.02517042607985553460e-01,
            -2.75220568278187460720e+00,
            -1.96636162643703720221e+01,
            -4.23253133372830490089e+01,
            -2.13719211703704061733e+01,
        },
        .q = &.{
            1.0,
            2.95333629060523854548e+01,
            2.52981549982190529136e+02,
            7.57502834868645436472e+02,
            7.39393205320467245656e+02,
            1.55949003336666123687e+02,
            -4.95949898822628210127e+00,
        },
    },
};

/// For x >= 2:
/// j1(x) = sqrt(2/(pi*x))*(p1(x)*cos(x-3pi/4)-q1(x)*sin(x-3pi/4))
/// y1(x) = sqrt(2/(pi*x))*(p1(x)*sin(x-3pi/4)+q1(x)*cos(x-3pi/4))
///
/// sin(x-3pi/4) = -(sin(x) + cos(x))/sqrt(2)
/// cos(x-3pi/4) = (sin(x) - cos(x))/sqrt(2)
fn largeOne(comptime T: type, x: T, kind: enum { first, second }) T {
    // f64 for f32 too: these sums cancel.
    const s: f64 = if (kind == .second) -@sin(@as(f64, x)) else @sin(@as(f64, x));
    const c: f64 = @cos(@as(f64, x));
    var cc = s - c;
    if (x < doubleEnd(T)) {
        var ss = -s - c;
        const z: f64 = @cos(2.0 * @as(f64, x));
        if (s * c > 0.0) {
            cc = z / ss;
        } else {
            ss = z / cc;
        }
        if (x < correctionEnd(T)) {
            if (kind == .second) ss = -ss;
            const p = 1.0 + piecewise(T, x, p1);
            const q = (0.375 + piecewise(T, x, q1)) / x;
            cc = p * cc - q * ss;
        }
    }
    return @floatCast(@as(T, inv_sqrt_pi) * cc / @sqrt(x));
}

fn firstOne(comptime T: type, x: T) T {
    if (!math.isFinite(x)) return 1.0 / (x * x);
    if (@abs(x) >= 2.0) {
        const r = largeOne(T, @abs(x), .first);
        return if (x < 0.0) -r else r;
    }
    // Raises inexact for tiny x.
    var rest: T = if (T == f32) 0.0 else x;
    if (@abs(x) >= if (T == f32) 0x1p-13 else 0x1p-127) {
        const z = x * x;
        const r = z * fp.polyOf(T, z, &.{
            -6.25000000000000000000e-02,
            1.40705666955189706048e-03,
            -1.59955631084035597520e-05,
            4.96727999609584448412e-08,
        });
        const s = fp.polyOf(T, z, &.{
            1.0,
            1.91537599538363460805e-02,
            1.85946785588630915560e-04,
            1.17718464042623683263e-06,
            5.04636257076217042715e-09,
            1.23542274426137913908e-11,
        });
        rest = r / s;
    }
    return (0.5 + rest) * x;
}

fn secondOne(comptime T: type, x: T) T {
    if (!(x > 0.0 and math.isFinite(x))) return secondSpecial(T, x);
    if (x >= 2.0) return largeOne(T, x, .second);
    if (x < if (T == f32) 0x1p-25 else 0x1p-54) return -two_over_pi / x;
    const ratio: Ratio = .{
        .p = &.{
            -1.96057090646238940668e-01,
            5.04438716639811282616e-02,
            -1.91256895875763547298e-03,
            2.35252600561610495928e-05,
            -9.19099158039878874504e-08,
        },
        .q = &.{
            1.0,
            1.99167318236649903973e-02,
            2.02552581025135171496e-04,
            1.35608801097516229404e-06,
            6.22741452364621501295e-09,
            1.66559246207992079114e-11,
        },
    };
    return x * ratio.at(T, x * x) + two_over_pi * (firstOne(T, x) * @log(x) - 1.0 / x);
}

// Order n

/// For x far above n^2, where the phase has no term of order n^2/x left:
/// jn(x) = cos(x-(2n+1)*pi/4)*sqrt(2/(pi*x))
/// yn(x) = sin(x-(2n+1)*pi/4)*sqrt(2/(pi*x))
/// `less_one` is n - 1.
fn hugeArgument(x: f64, less_one: u32, kind: enum { first, second }) f64 {
    const s = @sin(x);
    const c = @cos(x);
    const sum = switch (kind) {
        .first => switch (@as(u2, @truncate(less_one))) {
            0 => -c + s,
            1 => -c - s,
            2 => c - s,
            3 => c + s,
        },
        .second => switch (@as(u2, @truncate(less_one))) {
            0 => -s - c,
            1 => -s + c,
            2 => s + c,
            3 => s - c,
        },
    };
    return inv_sqrt_pi * sum / @sqrt(x);
}

const huge_argument = 0x1p302;

fn first(comptime T: type, n: c_int, x: T) T {
    if (math.isNan(x)) return x;
    if (n == 0) return firstZero(T, x);

    // J(-n, x) = (-1)^n J(n, x) and J(n, -x) = (-1)^n J(n, x)
    const negative = fp.signBit(x) != (n < 0);
    const order: u32 = @abs(n);
    if (order == 1) return firstOne(T, if (n < 0) -x else x);

    const ax = @abs(x);
    const r = if (ax == 0.0 or math.isInf(ax))
        0.0
    else if (@as(T, @floatFromInt(order - 1)) < ax)
        firstForward(T, order, ax)
    else
        firstBackward(T, order, ax);
    return if (negative and order % 2 != 0) -r else r;
}

/// J(n+1,x) = 2n/x * J(n,x) - J(n-1,x), which is stable for n <= x.
fn firstForward(comptime T: type, order: u32, x: T) T {
    if (T == f64 and x >= huge_argument) return hugeArgument(x, order - 1, .first);
    var a = firstZero(T, x);
    var b = firstOne(T, x);
    var i: u32 = 1;
    while (i < order) : (i += 1) {
        const next = b * (2.0 * @as(T, @floatFromInt(i)) / x) - a;
        a = b;
        b = next;
    }
    return b;
}

fn firstBackward(comptime T: type, order: u32, x: T) T {
    if (x < if (T == f32) 0x1p-20 else 0x1p-30) {
        // The first term of the series, (x/2)^n / n!
        if (order > if (T == f32) 9 else 33) return 0.0; // underflow
        const half = 0.5 * x;
        var power = half;
        var factorial: T = 1.0;
        for (2..order + 1) |i| {
            factorial *= @floatFromInt(i);
            power *= half;
        }
        return power / factorial;
    }

    // J(n,x)/J(n-1,x) as a continued fraction,
    //   1/(w - 1/(w+h - 1/(w+2h - ...))) with w = 2n/x and h = 2/x.
    // With q(0) = w, q(1) = w*(w+h) - 1 and q(k) = (w+k*h)*q(k-1) - q(k-2),
    // k terms suffice when q(k) is large enough.
    const nf: T = @floatFromInt(order);
    const w = 2.0 * nf / x;
    const h = 2.0 / x;
    var z = w + h;
    var previous = w;
    var current = w * z - 1.0;
    var k: u32 = 1;
    while (current < if (T == f32) 1.0e4 else 1.0e9) {
        k += 1;
        z += h;
        const next = z * current - previous;
        previous = current;
        current = next;
    }
    var t: T = 0.0;
    var i = k + 1;
    while (i > 0) {
        i -= 1;
        t = 1.0 / (2.0 * (@as(T, @floatFromInt(i)) + nf) / x - t);
    }

    // Down to J(0,x) from a first guess of 1. The values grow to about
    // (2n/x)^n, and have to be scaled when that exceeds the largest number.
    const overflows = nf * @log(w) >= if (T == f32) 88.721679688 else 7.09782712893383973096e+02;
    const limit = if (T == f32) 0x1p60 else 0x1p500;
    var a = t;
    var b: T = 1.0;
    i = order - 1;
    while (i > 0) : (i -= 1) {
        const next = b * (2.0 * @as(T, @floatFromInt(i))) / x - a;
        a = b;
        b = next;
        if (overflows and b > limit) {
            a /= b;
            t /= b;
            b = 1.0;
        }
    }
    // j0(x) and j1(x) have no common zero: use the larger one.
    const zero = firstZero(T, x);
    const one = firstOne(T, x);
    return if (@abs(zero) >= @abs(one)) t * zero / b else t * one / a;
}

fn second(comptime T: type, n: c_int, x: T) T {
    if (math.isNan(x)) return x;
    if (x < 0.0) return fp.invalid(T);
    if (math.isInf(x)) return 0.0;
    if (n == 0) return secondZero(T, x);

    // Y(-n, x) = (-1)^n Y(n, x)
    const order: u32 = @abs(n);
    const negative = n < 0 and order % 2 != 0;
    const r = r: {
        if (T == f64 and order > 1 and x >= huge_argument) break :r hugeArgument(x, order - 1, .second);
        var b = secondOne(T, x);
        if (order == 1) break :r b;
        var a = secondZero(T, x);
        var i: u32 = 1;
        while (i < order and b != -math.inf(T)) : (i += 1) {
            const next = (2.0 * @as(T, @floatFromInt(i)) / x) * b - a;
            a = b;
            b = next;
        }
        break :r b;
    };
    return if (negative) -r else r;
}

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqRel = std.testing.expectApproxEqRel;

test "orders 0 and 1" {
    inline for (.{ f32, f64 }) |T| {
        const eps = 16 * math.floatEps(T);
        try expectApproxEqRel(@as(T, 0.7651976865579665514), firstZero(T, 1.0), eps);
        try expectApproxEqRel(@as(T, -0.2459357644513483352), firstZero(T, 10.0), eps);
        try expectApproxEqRel(@as(T, 0.4400505857449335160), firstOne(T, 1.0), eps);
        try expectApproxEqRel(@as(T, -0.04347274616886143667), firstOne(T, -10.0), eps);
        try expectApproxEqRel(@as(T, 0.08825696421567695798), secondZero(T, 1.0), eps);
        try expectApproxEqRel(@as(T, 0.05567116728359939142), secondZero(T, 10.0), 2 * eps);
        try expectApproxEqRel(@as(T, -0.7812128213002887165), secondOne(T, 1.0), eps);
        try expectApproxEqRel(@as(T, 0.2490154242069538839), secondOne(T, 10.0), eps);
        try expectEqual(@as(T, 1.0), firstZero(T, 0.0));
        try expectEqual(@as(T, 0.0), firstOne(T, 0.0));
        try expectEqual(@as(T, 0.0), firstZero(T, -math.inf(T)));
        try expectEqual(-math.inf(T), secondZero(T, 0.0));
        try expectEqual(-math.inf(T), secondOne(T, -0.0));
        try expect(math.isNan(secondOne(T, -1.0)));
        try expect(math.isNan(secondZero(T, math.nan(T))));
    }
}

test "order n" {
    inline for (.{ f32, f64 }) |T| {
        const eps = 32 * math.floatEps(T);
        try expectApproxEqRel(@as(T, 0.1149034849319004805), first(T, 2, 1.0), eps);
        try expectApproxEqRel(@as(T, 2.497577302112344314e-4), first(T, 5, 1.0), eps);
        try expectApproxEqRel(@as(T, -2.497577302112344314e-4), first(T, -5, 1.0), eps);
        try expectApproxEqRel(@as(T, 0.2546303136851206), first(T, 2, 10.0), eps);
        try expectApproxEqRel(@as(T, -1.650682606816254391), second(T, 2, 1.0), eps);
        try expectApproxEqRel(@as(T, -0.005868082442208615), second(T, 2, 10.0), 16 * eps);
        try expectEqual(firstOne(T, 3.0), first(T, 1, 3.0));
        try expectEqual(-firstOne(T, 3.0), first(T, -1, 3.0));
        try expectEqual(@as(T, 0.0), first(T, 40, 0x1p-40));
        try expectEqual(-math.inf(T), second(T, 100, 0x1p-40));
        try expect(math.isNan(second(T, 2, -1.0)));
    }
    try expect(@abs(first(f64, 3, 0x1p400)) <= 0x1p-200);
}
