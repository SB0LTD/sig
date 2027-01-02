//! The gamma function and the logarithm of its absolute value.
//!
//! lgamma: from FreeBSD's e_lgamma_r.c by way of musl.
//! Copyright (C) 1993 by Sun Microsystems, Inc. All rights reserved.
//! Developed at SunSoft, a Sun Microsystems, Inc. business. Permission to use,
//! copy, modify, and distribute this software is freely granted, provided that
//! this notice is preserved.
//!
//! The long double parts: from OpenBSD's ld80 directory by way of musl.
//! Copyright (c) 2008 Stephen L. Moshier <steve@moshier.net>. Permission to
//! use, copy, modify, and distribute this software for any purpose with or
//! without fee is hereby granted, provided that the above copyright notice and
//! this permission notice appear in all copies. The software is provided "as
//! is", without any warranty.
//!
//! tgamma: from musl, which is MIT licensed.

const std = @import("std");
const math = std.math;

const symbol = @import("../../c.sig").symbol;
const fp = @import("fp.sig");
const LongDouble = fp.LongDouble;
const powLong = @import("pow.sig").powLong;

comptime {
    if (fp.is_musl or fp.is_mingw) {
        symbol(&signgam, "signgam");
        symbol(&lgamma, "lgamma");
        symbol(&lgammaf, "lgammaf");
        symbol(&lgammal, "lgammal");
        symbol(&lgamma_r, "__lgamma_r");
        symbol(&lgammaf_r, "__lgammaf_r");
        symbol(&lgammal_r, "__lgammal_r");
    }
    if (fp.is_musl) {
        symbol(&signgam, "__signgam");
        symbol(&lgamma_r, "lgamma_r");
        symbol(&lgammaf_r, "lgammaf_r");
        symbol(&lgammal_r, "lgammal_r");
        symbol(&tgamma, "tgamma");
        symbol(&tgammaf, "tgammaf");
    }
    if (fp.is_musl or fp.is_mingw_x87) {
        symbol(&tgammal, "tgammal");
    }
}

/// The sign of the gamma function at the argument of the last `lgamma`.
var signgam: c_int = 0;

fn lgamma(x: f64) callconv(.c) f64 {
    return fp.mingwReport(x, lgammaGeneric(f64, x, &signgam));
}

fn lgammaf(x: f32) callconv(.c) f32 {
    return fp.mingwReport(x, lgammaGeneric(f32, x, &signgam));
}

fn lgammal(x: c_longdouble) callconv(.c) c_longdouble {
    return fp.mingwReport(@as(LongDouble, x), lgammaLong(x, &signgam));
}

fn lgamma_r(x: f64, sign: *c_int) callconv(.c) f64 {
    return lgammaGeneric(f64, x, sign);
}

fn lgammaf_r(x: f32, sign: *c_int) callconv(.c) f32 {
    return lgammaGeneric(f32, x, sign);
}

fn lgammal_r(x: c_longdouble, sign: *c_int) callconv(.c) c_longdouble {
    return lgammaLong(x, sign);
}

fn lgammaLong(x: LongDouble, sign: *c_int) LongDouble {
    // No better one for f128 in musl either.
    if (LongDouble == f128) return lgammaGeneric(f64, @floatCast(x), sign);
    return lgammaGeneric(LongDouble, x, sign);
}

fn tgamma(x: f64) callconv(.c) f64 {
    return gamma64(x);
}

fn tgammaf(x: f32) callconv(.c) f32 {
    return @floatCast(gamma64(x));
}

fn tgammal(x: c_longdouble) callconv(.c) c_longdouble {
    return fp.mingwReport(@as(LongDouble, x), switch (LongDouble) {
        f80 => gamma80(x),
        else => gamma64(@floatCast(x)),
    });
}

/// sin(pi * x) for x >= 0, without the error of a rounded product.
fn sinPi(comptime T: type, x: T) T {
    const Wide = if (T == f32) f64 else T;
    const half = x * 0.5;
    const reduced = 2.0 * (half - @floor(half)); // in [0, 2)
    // The nearest multiple of pi/2, and what remains.
    const n = (@as(u32, @intFromFloat(reduced * 4.0)) + 1) / 2;
    const rest: Wide = reduced - @as(T, @floatFromInt(n)) * 0.5;
    const y = rest * math.pi;
    return @floatCast(switch (n) {
        1 => @cos(y),
        2 => @sin(-y),
        3 => -@cos(y),
        else => @sin(y),
    });
}

// lgamma

/// Where the minimum of gamma(x) for x > 0 is.
const tc = 1.4616321449683623412626595423257213284682E0;

/// Borders between approximations, as the top 32 bits of a number. Around 1
/// and 2, where the result is zero, and around the minimum.
const Borders = struct {
    /// Below, gamma(x) = 1/x.
    tiny: u32,
    one: u32,
    two: u32,
    eight: u32,
    /// Above, x * (log(x) - 1).
    large: u32,
    /// x up to here grows by one first.
    shifted: u32,
    shifted_near_two: u32,
    shifted_minimum: u32,
    near_two: u32,
    minimum: u32,
};

fn bordersFor(comptime T: type) Borders {
    return switch (T) {
        f32 => .{
            .tiny = 0x35000000,
            .one = 0x3f800000,
            .two = 0x40000000,
            .eight = 0x41000000,
            .large = 0x5c800000,
            .shifted = 0x3f666666,
            .shifted_near_two = 0x3f3b4a20,
            .shifted_minimum = 0x3e6d3308,
            .near_two = 0x3fdda618,
            .minimum = 0x3f9da620,
        },
        f64 => .{
            .tiny = (0x3ff - 70) << 20,
            .one = 0x3ff00000,
            .two = 0x40000000,
            .eight = 0x40200000,
            .large = 0x43900000,
            .shifted = 0x3feccccc,
            .shifted_near_two = 0x3fe76944,
            .shifted_minimum = 0x3fcda661,
            .near_two = 0x3ffbb4c3,
            .minimum = 0x3ff3b4c4,
        },
        f80 => .{
            .tiny = 0x3fc08000,
            .one = 0x3fff8000,
            .two = 0x40008000,
            .eight = 0x40028000,
            .large = 0x40418000,
            .shifted = 0x3ffee666,
            .shifted_near_two = 0x3ffebb4a,
            .shifted_minimum = 0x3ffced33,
            .near_two = 0x3fffdda6,
            .minimum = 0x3fff9da6,
        },
        else => unreachable,
    };
}

/// log(gamma(2 - y)), y in [0, 0.2684]. For f80 the argument is -y.
fn nearTwo(comptime T: type, y: T) T {
    if (T == f80) {
        const p = fp.polyOf(T, y, &.{
            -6.343246574721079391729402781192128239938E2,
            1.856560238672465796768677717168371401378E3,
            2.404733102163746263689288466865843408429E3,
            8.804188795790383497379532868917517596322E2,
            1.135361354097447729740103745999661157426E2,
            3.766956539107615557608581581190400021285E0,
        });
        const q = fp.polyOf(T, y, &.{
            8.214973713960928795704317259806842490498E3,
            1.026343508841367384879065363925870888012E4,
            4.553337477045763320522762343132210919277E3,
            8.506975785032585797446253359230031874803E2,
            6.042447899703295436820744186992189445813E1,
            1.0,
        });
        return 0.5 * y + y * p / q;
    }
    const z = y * y;
    const p1 = fp.polyOf(T, z, &.{
        7.72156649015328655494e-02,
        6.73523010531292681824e-02,
        7.38555086081402883957e-03,
        1.19270763183362067845e-03,
        2.20862790713908385557e-04,
        2.52144565451257326939e-05,
    });
    const p2 = z * fp.polyOf(T, z, &.{
        3.22467033424113591611e-01,
        2.05808084325167332806e-02,
        2.89051383673415629091e-03,
        5.10069792153511336608e-04,
        1.08011567247583939954e-04,
        4.48640949618915160150e-05,
    });
    const p = y * p1 + p2;
    return p - 0.5 * y;
}

/// log(gamma(tc + y)). tf + tt is the value at the minimum.
fn nearMinimum(comptime T: type, y: T) T {
    if (T == f80) {
        const tf = -1.2148629053584961146050602565082954242826E-1;
        const tt = 3.3649914684731379602768989080467587736363E-18;
        const p = fp.polyOf(T, y, &.{
            3.645529916721223331888305293534095553827E-18,
            5.126654642791082497002594216163574795690E3,
            8.828603575854624811911631336122070070327E3,
            5.464186426932117031234820886525701595203E3,
            1.455427403530884193180776558102868592293E3,
            1.541735456969245924860307497029155838446E2,
            4.335498275274822298341872707453445815118E0,
        });
        const q = fp.polyOf(T, y, &.{
            1.059584930106085509696730443974495979641E4,
            2.147921653490043010629481226937850618860E4,
            1.643014770044524804175197151958100656728E4,
            5.869021995186925517228323497501767586078E3,
            9.764244777714344488787381271643502742293E2,
            6.442485441570592541741092969581997002349E1,
            1.0,
        });
        return tf + (tt + y * p / q);
    }
    const tf: T = if (T == f32) -1.2148628384e-01 else -1.21486290535849611461e-01;
    const tt: T = if (T == f32) 6.6971006518e-09 else -3.63867699703950536541e-18;
    const z = y * y;
    const w = z * y;
    const p1 = fp.polyOf(T, w, &.{
        4.83836122723810047042e-01,
        -3.27885410759859649565e-02,
        6.10053870246291332635e-03,
        -1.40346469989232843813e-03,
        3.15632070903625950361e-04,
    });
    const p2 = fp.polyOf(T, w, &.{
        -1.47587722994593911752e-01,
        1.79706750811820387126e-02,
        -3.68452016781138256760e-03,
        8.81081882437654011382e-04,
        -3.12754168375120860518e-04,
    });
    const p3 = fp.polyOf(T, w, &.{
        6.46249402391333854778e-02,
        -1.03142241298341437450e-02,
        2.25964780900612472250e-03,
        -5.38595305356740546715e-04,
        3.35529192635519073543e-04,
    });
    const p = z * p1 - (tt - w * (p2 + y * p3));
    return tf + p;
}

/// log(gamma(1 + y)), y in [0, 0.2316].
fn nearOne(comptime T: type, y: T) T {
    if (T == f80) {
        const p = y * fp.polyOf(T, y, &.{
            -8.886217500092090678492242071879342025627E1,
            6.840109978129177639438792958320783599310E2,
            2.042626104514127267855588786511809932433E3,
            1.911723903442667422201651063009856064275E3,
            7.447065275665887457628865263491667767695E2,
            1.132256494121790736268471016493103952637E2,
            4.484398885516614191003094714505960972894E0,
        });
        const q = fp.polyOf(T, y, &.{
            1.150830924194461522996462401210374632929E3,
            3.399692260848747447377972081399737098610E3,
            3.786631705644460255229513563657226008015E3,
            1.966450123004478374557778781564114347876E3,
            4.741359068914069299837355438370682773122E2,
            4.508989649747184050907206782117647852364E1,
            1.0,
        });
        return -0.5 * y + p / q;
    }
    const p = y * fp.polyOf(T, y, &.{
        -7.72156649015328655494e-02,
        6.32827064025093366517e-01,
        1.45492250137234768737e+00,
        9.77717527963372745603e-01,
        2.28963728064692451092e-01,
        1.33810918536787660377e-02,
    });
    const q = fp.polyOf(T, y, &.{
        1.0,
        2.45597793713041134822e+00,
        2.12848976379893395361e+00,
        7.69285150456672783825e-01,
        1.04222645593369134254e-01,
        3.21709242282423911810e-03,
    });
    return -0.5 * y + p / q;
}

/// log(gamma(2 + y)), y in [0, 1].
fn aboveTwo(comptime T: type, y: T) T {
    if (T == f80) {
        const p = y * fp.polyOf(T, y, &.{
            1.454726263410661942989109455292824853344E6,
            -3.901428390086348447890408306153378922752E6,
            -6.573568698209374121847873064292963089438E6,
            -3.319055881485044417245964508099095984643E6,
            -7.094891568758439227560184618114707107977E5,
            -6.263426646464505837422314539808112478303E4,
            -1.684926520999477529949915657519454051529E3,
        });
        const q = fp.polyOf(T, y, &.{
            -1.883978160734303518163008696712983134698E7,
            -2.815206082812062064902202753264922306830E7,
            -1.600245495251915899081846093343626358398E7,
            -4.310526301881305003489257052083370058799E6,
            -5.563807682263923279438235987186184968542E5,
            -3.027734654434169996032905158145259713083E4,
            -4.501995652861105629217250715790764371267E2,
            1.0,
        });
        return 0.5 * y + p / q;
    }
    const p = y * fp.polyOf(T, y, &.{
        -7.72156649015328655494e-02,
        2.14982415960608852501e-01,
        3.25778796408930981787e-01,
        1.46350472652464452805e-01,
        2.66422703033638609560e-02,
        1.84028451407337715652e-03,
        3.19475326584100867617e-05,
    });
    const q = fp.polyOf(T, y, &.{
        1.0,
        1.39200533467621045958e+00,
        7.21935547567138069525e-01,
        1.71933865632803078993e-01,
        1.86459191715652901344e-02,
        7.77942496381893596434e-04,
        7.32668430744625636189e-06,
    });
    return 0.5 * y + p / q;
}

/// What Stirling's formula leaves, as a function of z = 1/x.
fn stirlingRest(comptime T: type, z: T) T {
    const y = z * z;
    if (T == f80) {
        return 4.189385332046727417803e-1 + z * fp.polyOf(T, y, &.{
            8.333333333333331447505E-2,
            -2.777777777750349603440E-3,
            7.936507795855070755671E-4,
            -5.952345851765688514613E-4,
            8.412723297322498080632E-4,
            -1.880801938119376907179E-3,
            4.885026142432270781165E-3,
        });
    }
    return 4.18938533204672725052e-01 + z * fp.polyOf(T, y, &.{
        8.33333333333329678849e-02,
        -2.77777777728775536470e-03,
        7.93650558643019558500e-04,
        -5.95187557450339963135e-04,
        8.36339918996282139126e-04,
        -1.63092934096575273989e-03,
    });
}

fn lgammaGeneric(comptime T: type, x: T, sign: *c_int) T {
    const borders = comptime bordersFor(T);
    sign.* = 1;
    if (!math.isFinite(x)) return x * x;

    const ix = fp.absWord(x);
    const negative = fp.signBit(x);
    const ax = @abs(x);
    if (ix < borders.tiny) {
        if (negative) sign.* = -1;
        return -@log(ax); // raises divbyzero for a zero
    }
    if (!negative) return lgammaPositive(T, ax);

    // gamma(-x) gamma(x) = -pi / (x sin(pi x))
    const s = sinPi(T, ax);
    if (s == 0.0) return fp.divByZero(T, false); // an integer
    if (s > 0.0) sign.* = -1;
    return @log(math.pi / (@abs(s) * ax)) - lgammaPositive(T, ax);
}

fn lgammaPositive(comptime T: type, x: T) T {
    const borders = comptime bordersFor(T);
    const ix = fp.absWord(x);
    if (x == 1.0 or x == 2.0) return 0.0;
    if (ix < borders.two) {
        if (ix <= borders.shifted) {
            // gamma(x) = gamma(x + 1) / x
            const r = -@log(x);
            if (ix >= borders.shifted_near_two) return r + nearTwo(T, if (T == f80) x - 1.0 else 1.0 - x);
            if (ix >= borders.shifted_minimum) return r + nearMinimum(T, x - (@as(T, tc) - 1.0));
            return r + nearOne(T, x);
        }
        if (ix >= borders.near_two) return nearTwo(T, if (T == f80) x - 2.0 else 2.0 - x);
        if (ix >= borders.minimum) return nearMinimum(T, x - tc);
        return nearOne(T, x - 1.0);
    }
    if (ix < borders.eight) {
        // gamma(i + y) = gamma(2 + y) * (2 + y) * ... * (i - 1 + y)
        const i = @floor(x);
        const y = x - i;
        const r = aboveTwo(T, y);
        if (i < 3.0) return r;
        var product: T = 1.0;
        var k = i - 1.0;
        while (k >= 2.0) : (k -= 1.0) product *= y + k;
        return r + @log(product);
    }
    if (ix < borders.large) return (x - 0.5) * (@log(x) - 1.0) + stirlingRest(T, 1.0 / x);
    return x * (@log(x) - 1.0);
}

// tgamma

/// Lanczos approximation, with g = 6.024680040776729583740234375:
/// gamma(x) = S(x) * (x + g - 0.5)^(x - 0.5) * exp(-(x + g - 0.5))
/// where S is a quotient of polynomials of degree 12.
fn lanczosSum(x: f64) f64 {
    const numerator = [13]f64{
        23531376880.410759688572007674451636754734846804940,
        42919803642.649098768957899047001988850926355848959,
        35711959237.355668049440185451547166705960488635843,
        17921034426.037209699919755754458931112671403265390,
        6039542586.3520280050642916443072979210699388420708,
        1439720407.3117216736632230727949123939715485786772,
        248874557.86205415651146038641322942321632125127801,
        31426415.585400194380614231628318205362874684987640,
        2876370.6289353724412254090516208496135991145378768,
        186056.26539522349504029498971604569928220784236328,
        8071.6720023658162106380029022722506138218516325024,
        210.82427775157934587250973392071336271166969580291,
        2.5066282746310002701649081771338373386264310793408,
    };
    const denominator = [13]f64{
        0,
        39916800,
        120543840,
        150917976,
        105258076,
        45995730,
        13339535,
        2637558,
        357423,
        32670,
        1925,
        66,
        1,
    };
    var n: f64 = 0.0;
    var d: f64 = 0.0;
    if (x < 8.0) {
        var i: usize = numerator.len;
        while (i > 0) {
            i -= 1;
            n = n * x + numerator[i];
            d = d * x + denominator[i];
        }
    } else {
        // In powers of 1/x, which do not overflow.
        for (numerator, denominator) |a, b| {
            n = n / x + a;
            d = d / x + b;
        }
    }
    return n / d;
}

const factorials: [23]f64 = f: {
    var f: [23]f64 = undefined;
    f[0] = 1.0;
    for (1..f.len) |i| f[i] = f[i - 1] * @as(f64, @floatFromInt(i)); // all exact
    break :f f;
};

fn gamma64(x: f64) f64 {
    const g_less_half = 5.524680040776729583740234375;
    if (!math.isFinite(x)) return x + math.inf(f64);
    const ax = @abs(x);
    if (ax < 0x1p-54) return 1.0 / x; // raises divbyzero for a zero
    if (x == @floor(x)) {
        if (x < 0.0) return fp.invalid(f64);
        if (x <= 23.0) return factorials[@as(usize, @intFromFloat(x)) - 1];
    }
    if (ax >= 184.0) {
        if (x > 0.0) return fp.barrier(x) * 0x1p1023;
        fp.forceEval(fp.underflow(f64, false));
        return if (@floor(x) * 0.5 == @floor(x * 0.5)) 0.0 else -0.0;
    }

    // y is rounded, dy is its error.
    const y = ax + g_less_half;
    var dy = if (ax > g_less_half) y - ax - g_less_half else y - g_less_half - ax;
    var z = ax - 0.5;
    var r = lanczosSum(ax) * @exp(-y);
    if (x < 0.0) {
        r = -math.pi / (sinPi(f64, ax) * ax * r);
        dy = -dy;
        z = -z;
    }
    r += dy * (g_less_half + 0.5) * r / y;
    // The power in two steps, since it may overflow alone.
    z = powLong(f64, y, 0.5 * z);
    return r * z * z;
}

/// gamma(x) for x > 13 by Stirling's formula.
fn stirling80(x: f80) f80 {
    const sqrt_2pi = 2.50662827463100050242E0;
    const small = [_]f80{
        7.147391378143610789273E-4,
        -2.363848809501759061727E-5,
        -5.950237554056330156018E-4,
        6.989332260623193171870E-5,
        7.840334842744753003862E-4,
        -2.294719747873185405699E-4,
        -2.681327161876304418288E-3,
        3.472222222230075327854E-3,
        8.333333333333331800504E-2,
    };
    const large = [_]f80{
        6.97281375836585777429E-5,
        7.84039221720066627474E-4,
        -2.29472093621399176955E-4,
        -2.68132716049382716049E-3,
        3.47222222222222222222E-3,
        8.33333333333333333333E-2,
        1.0,
    };
    var w = 1.0 / x;
    w = if (x > 1024.0) fp.polyDown(f80, w, &large) else 1.0 + w * fp.polyDown(f80, w, &small);
    var y = @exp(x);
    if (x > 1024.0) {
        // x^(x - 0.5) alone would overflow.
        const v = powLong(f80, x, 0.5 * x - 0.25);
        y = v * (v / y);
    } else {
        y = powLong(f80, x, x - 0.5) / y;
    }
    return sqrt_2pi * y * w;
}

fn gamma80(x_arg: f80) f80 {
    const max_arg = 1755.455;
    const p = [_]f80{
        4.212760487471622013093E-5,
        4.542931960608009155600E-4,
        4.092666828394035500949E-3,
        2.385363243461108252554E-2,
        1.113062816019361559013E-1,
        3.629515436640239168939E-1,
        8.378004301573126728826E-1,
        1.000000000000000000009E0,
    };
    const q = [_]f80{
        -1.397148517476170440917E-5,
        2.346584059160635244282E-4,
        -1.237799246653152231188E-3,
        -7.955933682494738320586E-4,
        2.773706565840072979165E-2,
        -4.633887671244534213831E-2,
        -2.243510905670329164562E-1,
        4.150160950588455434583E-1,
        9.999999999999999999908E-1,
    };
    // 1 / (x gamma(x)) near zero, for positive and for negative x.
    const small = [_]f80{
        -1.193945051381510095614E-3,
        7.220599478036909672331E-3,
        -9.622023360406271645744E-3,
        -4.219773360705915470089E-2,
        1.665386113720805206758E-1,
        -4.200263503403344054473E-2,
        -6.558780715202540684668E-1,
        5.772156649015328608253E-1,
        1.000000000000000000000E0,
    };
    const small_negative = [_]f80{
        1.133374167243894382010E-3,
        7.220837261893170325704E-3,
        9.621911155035976733706E-3,
        -4.219773343731191721664E-2,
        -1.665386113944413519335E-1,
        -4.200263503402112910504E-2,
        6.558780715202536547116E-1,
        5.772156649015328608727E-1,
        -1.000000000000000000000E0,
    };

    var x = x_arg;
    if (!math.isFinite(x)) return x + math.inf(f80);

    const ax = @abs(x);
    if (ax > 13.0) {
        if (x > max_arg) return fp.barrier(x) * 0x1p16383;
        if (x > 0.0) return stirling80(x);

        var n = @floor(ax);
        // Of `n` as it is now. musl looks at it after the rounding below.
        const negative = 0.5 * n == @floor(ax * 0.5);
        var z = ax - n;
        if (z == 0.0) return fp.invalid(f80);
        if (ax > max_arg) {
            z = 0.0;
        } else {
            if (z > 0.5) {
                n += 1.0;
                z = ax - n;
            }
            z = ax * @sin(@as(f80, math.pi) * z);
            z = math.pi / (@abs(z) * stirling80(ax));
        }
        return if (negative) -z else z;
    }

    // Into [2, 3], or close to zero.
    var z: f80 = 1.0;
    while (x >= 3.0) {
        x -= 1.0;
        z *= x;
    }
    while (x < -0.03125) {
        z /= x;
        x += 1.0;
    }
    if (x <= 0.03125) {
        if (x == 0.0 and z != 1.0) return fp.invalid(f80); // a negative integer
        if (x < 0.0) return z / (-x * fp.polyDown(f80, -x, &small_negative));
        return z / (x * fp.polyDown(f80, x, &small));
    }
    while (x < 2.0) {
        z /= x;
        x += 1.0;
    }
    if (x == 2.0) return z;
    x -= 2.0;
    return z * fp.polyDown(f80, x, &p) / fp.polyDown(f80, x, &q);
}

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqRel = std.testing.expectApproxEqRel;

test lgammaGeneric {
    inline for (.{ f32, f64, f80 }) |T| {
        const eps = 8 * math.floatEps(T);
        var sign: c_int = 0;
        try expectApproxEqRel(@as(T, 0.572364942924700087072), lgammaGeneric(T, 0.5, &sign), eps);
        try expectEqual(@as(c_int, 1), sign);
        try expectApproxEqRel(@as(T, 1.26551212348464539649), lgammaGeneric(T, -0.5, &sign), eps);
        try expectEqual(@as(c_int, -1), sign);
        try expectApproxEqRel(@as(T, -0.120782237635245222346), lgammaGeneric(T, 1.5, &sign), eps);
        try expectEqual(@as(c_int, 1), sign);
        try expectApproxEqRel(@as(T, 0.284682870472919159633), lgammaGeneric(T, 2.5, &sign), eps);
        try expectApproxEqRel(@as(T, 3.17805383034794561965), lgammaGeneric(T, 5.0, &sign), eps);
        try expectApproxEqRel(@as(T, 12.8018274800814696112), lgammaGeneric(T, 10.0, &sign), eps);
        try expectApproxEqRel(@as(T, 359.134205369575398776), lgammaGeneric(T, 100.0, &sign), eps);
        try expectEqual(@as(T, 0.0), lgammaGeneric(T, 1.0, &sign));
        try expectEqual(@as(T, 0.0), lgammaGeneric(T, 2.0, &sign));
        try expectEqual(math.inf(T), lgammaGeneric(T, -3.0, &sign));
        try expectEqual(math.inf(T), lgammaGeneric(T, -math.inf(T), &sign));
        try expectEqual(math.inf(T), lgammaGeneric(T, -0.0, &sign));
        try expectEqual(@as(c_int, -1), sign);
    }
}

test "tgamma" {
    try expectEqual(@as(f64, 24.0), gamma64(5.0));
    try expectEqual(@as(f64, 1124000727777607680000.0), gamma64(23.0));
    try expectApproxEqRel(@as(f64, 1.7724538509055161), gamma64(0.5), 1e-15);
    try expectApproxEqRel(@as(f64, -3.5449077018110322), gamma64(-0.5), 1e-15);
    try expectApproxEqRel(@as(f64, 11.631728396567448), gamma64(4.5), 1e-15);
    try expectApproxEqRel(@as(f64, 7.257415615307994e306), gamma64(171.0), 1e-14);
    try expectApproxEqRel(@as(f80, 1.77245385090551602730), gamma80(0.5), 1e-18);
    try expectApproxEqRel(@as(f80, -3.54490770181103205460), gamma80(-0.5), 1e-18);
    try expectApproxEqRel(@as(f80, 24.0), gamma80(5.0), 1e-18);
    try expectApproxEqRel(@as(f80, 620448401733239439360000.0), gamma80(25.0), 1e-17);
    inline for (.{ .{ f64, gamma64 }, .{ f80, gamma80 } }) |case| {
        const T, const gamma = case;
        try expect(math.isNan(gamma(-3.0)));
        try expect(math.isNan(gamma(-math.inf(T))));
        try expectEqual(math.inf(T), gamma(math.inf(T)));
        try expectEqual(math.inf(T), gamma(0.0));
        try expectEqual(-math.inf(T), gamma(-0.0));
        try expectEqual(math.inf(T), gamma(2000.0));
        try expect(fp.signBit(gamma(-2000.5)));
        try expect(!fp.signBit(gamma(-2001.5)));
    }
}

test "sign of gamma80 between negative integers" {
    if (fp.LongDouble != f80) return error.SkipZigTest;
    for (14..40) |n| {
        for ([_]f80{ 0.25, 0.75 }) |part| {
            const x = -(@as(f80, @floatFromInt(n)) + part);
            try std.testing.expectEqual(n % 2 == 0, gamma80(x) < 0.0);
        }
    }
}
