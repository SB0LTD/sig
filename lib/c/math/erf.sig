//! erf and erfc.
//!
//! From musl's src/math/erf.c and erfl.c, which come from FreeBSD and OpenBSD.
//!
//! Copyright (C) 1993 by Sun Microsystems, Inc. All rights reserved.
//! Developed at SunPro, a Sun Microsystems, Inc. business. Permission to use,
//! copy, modify, and distribute this software is freely granted, provided that
//! this notice is preserved.
//!
//! The long double part: Copyright (c) 2008 Stephen L. Moshier
//! <steve@moshier.net>. Permission to use, copy, modify, and distribute this
//! software for any purpose with or without fee is hereby granted, provided
//! that the above copyright notice and this permission notice appear in all
//! copies. The software is provided "as is", without any warranty.

const std = @import("std");
const math = std.math;

const symbol = @import("../../c.sig").symbol;
const fp = @import("fp.sig");
const LongDouble = fp.LongDouble;

comptime {
    if (fp.is_musl) {
        symbol(&erf, "erf");
        symbol(&erff, "erff");
        symbol(&erfc, "erfc");
        symbol(&erfcf, "erfcf");
    }
    if (fp.is_musl or fp.is_mingw_x87) {
        symbol(&erfl, "erfl");
        symbol(&erfcl, "erfcl");
    }
}

fn erf(x: f64) callconv(.c) f64 {
    return erfGeneric(f64, x);
}

fn erff(x: f32) callconv(.c) f32 {
    return erfGeneric(f32, x);
}

fn erfl(x: c_longdouble) callconv(.c) c_longdouble {
    // No better one for f128 in musl either.
    if (LongDouble == f128) return erf(@floatCast(x));
    return erfGeneric(LongDouble, x);
}

fn erfc(x: f64) callconv(.c) f64 {
    return erfcGeneric(f64, x);
}

fn erfcf(x: f32) callconv(.c) f32 {
    return erfcGeneric(f32, x);
}

fn erfcl(x: c_longdouble) callconv(.c) c_longdouble {
    if (LongDouble == f128) return erfc(@floatCast(x));
    return erfcGeneric(LongDouble, x);
}

/// A quotient of two polynomials, lowest power first.
const Ratio = struct {
    p: []const comptime_float,
    q: []const comptime_float,

    inline fn at(comptime ratio: Ratio, comptime T: type, x: T) T {
        return fp.polyOf(T, x, ratio.p) / fp.polyOf(T, x, ratio.q);
    }
};

/// erf(x) = x + x * small(x^2) for |x| < 0.84375.
/// erf(x) = erx + middle(|x| - 1) below 1.25.
/// erfc(x) = exp(-x^2 - 0.5625 + large(1/x^2)) / x above, in several pieces.
const Tables = struct {
    /// erf(1), rounded to few bits.
    erx: comptime_float,
    /// 8 * (2/sqrt(pi) - 1)
    efx8: comptime_float,
    small: Ratio,
    middle: Ratio,
    /// The last one goes on to where erfc(x) vanishes.
    large: []const struct { end: comptime_float, ratio: Ratio },
};

/// For f64. The ones of the C code for f32 are these, rounded.
const tables64: Tables = .{
    .erx = 8.45062911510467529297e-01,
    .efx8 = 1.02703333676410069053e+00,
    .small = .{
        .p = &.{
            1.28379167095512558561e-01,
            -3.25042107247001499370e-01,
            -2.84817495755985104766e-02,
            -5.77027029648944159157e-03,
            -2.37630166566501626084e-05,
        },
        .q = &.{
            1.0,
            3.97917223959155352819e-01,
            6.50222499887672944485e-02,
            5.08130628187576562776e-03,
            1.32494738004321644526e-04,
            -3.96022827877536812320e-06,
        },
    },
    .middle = .{
        .p = &.{
            -2.36211856075265944077e-03,
            4.14856118683748331666e-01,
            -3.72207876035701323847e-01,
            3.18346619901161753674e-01,
            -1.10894694282396677476e-01,
            3.54783043256182359371e-02,
            -2.16637559486879084300e-03,
        },
        .q = &.{
            1.0,
            1.06420880400844228286e-01,
            5.40397917702171048937e-01,
            7.18286544141962662868e-02,
            1.26171219808761642112e-01,
            1.36370839120290507362e-02,
            1.19844998467991074170e-02,
        },
    },
    .large = &.{
        .{ .end = 0x1.6db6dp1, .ratio = .{ // ~ 1/0.35
            .p = &.{
                -9.86494403484714822705e-03,
                -6.93858572707181764372e-01,
                -1.05586262253232909814e+01,
                -6.23753324503260060396e+01,
                -1.62396669462573470355e+02,
                -1.84605092906711035994e+02,
                -8.12874355063065934246e+01,
                -9.81432934416914548592e+00,
            },
            .q = &.{
                1.0,
                1.96512716674392571292e+01,
                1.37657754143519042600e+02,
                4.34565877475229228821e+02,
                6.45387271733267880336e+02,
                4.29008140027567833386e+02,
                1.08635005541779435134e+02,
                6.57024977031928170135e+00,
                -6.04244152148580987438e-02,
            },
        } },
        .{ .end = 28.0, .ratio = .{
            .p = &.{
                -9.86494292470009928597e-03,
                -7.99283237680523006574e-01,
                -1.77579549177547519889e+01,
                -1.60636384855821916062e+02,
                -6.37566443368389627722e+02,
                -1.02509513161107724954e+03,
                -4.83519191608651397019e+02,
            },
            .q = &.{
                1.0,
                3.03380607434824582924e+01,
                3.25792512996573918826e+02,
                1.53672958608443695994e+03,
                3.19985821950859553908e+03,
                2.55305040643316442583e+03,
                4.74528541206955367215e+02,
                -2.24409524465858183362e+01,
            },
        } },
    },
};

const tables80: Tables = .{
    .erx = 0.845062911510467529296875,
    .efx8 = 1.0270333367641005911692712249723613735048E0,
    .small = .{
        .p = &.{
            1.122751350964552113068262337278335028553E6,
            -2.808533301997696164408397079650699163276E6,
            -3.314325479115357458197119660818768924100E5,
            -6.848684465326256109712135497895525446398E4,
            -2.657817695110739185591505062971929859314E3,
            -1.655310302737837556654146291646499062882E2,
        },
        .q = &.{
            8.745588372054466262548908189000448124232E6,
            3.746038264792471129367533128637019611485E6,
            7.066358783162407559861156173539693900031E5,
            7.448928604824620999413120955705448117056E4,
            4.511583986730994111992253980546131408924E3,
            1.368902937933296323345610240009071254014E2,
            1.0,
        },
    },
    .middle = .{
        .p = &.{
            -1.076952146179812072156734957705102256059E0,
            1.884814957770385593365179835059971587220E2,
            -5.339153975012804282890066622962070115606E1,
            4.435910679869176625928504532109635632618E1,
            1.683219516032328828278557309642929135179E1,
            -2.360236618396952560064259585299045804293E0,
            1.852230047861891953244413872297940938041E0,
            9.394994446747752308256773044667843200719E-2,
        },
        .q = &.{
            4.559263722294508998149925774781887811255E2,
            3.289248982200800575749795055149780689738E2,
            2.846070965875643009598627918383314457912E2,
            1.398715859064535039433275722017479994465E2,
            6.060190733759793706299079050985358190726E1,
            2.078695677795422351040502569964299664233E1,
            4.641271134150895940966798357442234498546E0,
            1.0,
        },
    },
    .large = &.{
        .{ .end = 0x1.6db6p1, .ratio = .{
            .p = &.{
                1.363566591833846324191000679620738857234E-1,
                1.018203167219873573808450274314658434507E1,
                1.862359362334248675526472871224778045594E2,
                1.411622588180721285284945138667933330348E3,
                5.088538459741511988784440103218342840478E3,
                8.928251553922176506858267311750789273656E3,
                7.264436000148052545243018622742770549982E3,
                2.387492459664548651671894725748959751119E3,
                2.220916652813908085449221282808458466556E2,
            },
            .q = &.{
                -1.382234625202480685182526402169222331847E1,
                -3.315638835627950255832519203687435946482E2,
                -2.949124863912936259747237164260785326692E3,
                -1.246622099070875940506391433635999693661E4,
                -2.673079795851665428695842853070996219632E4,
                -2.880269786660559337358397106518918220991E4,
                -1.450600228493968044773354186390390823713E4,
                -2.874539731125893533960680525192064277816E3,
                -1.402241261419067750237395034116942296027E2,
                1.0,
            },
        } },
        .{ .end = 0x1.aaaap2, .ratio = .{ // ~ 6.666
            .p = &.{
                -4.869587348270494309550558460786501252369E-5,
                -4.030199390527997378549161722412466959403E-3,
                -9.434425866377037610206443566288917589122E-2,
                -9.319032754357658601200655161585539404155E-1,
                -4.273788174307459947350256581445442062291E0,
                -8.842289940696150508373541814064198259278E0,
                -7.069215249419887403187988144752613025255E0,
                -1.401228723639514787920274427443330704764E0,
            },
            .q = &.{
                4.936254964107175160157544545879293019085E-3,
                1.583457624037795744377163924895349412015E-1,
                1.850647991850328356622940552450636420484E0,
                9.927611557279019463768050710008450625415E0,
                2.531667257649436709617165336779212114570E1,
                2.869752886406743386458304052862814690045E1,
                1.182059497870819562441683560749192539345E1,
                1.0,
            },
        } },
        .{ .end = 107.0, .ratio = .{
            .p = &.{
                -8.299617545269701963973537248996670806850E-5,
                -6.243845685115818513578933902532056244108E-3,
                -1.141667210620380223113693474478394397230E-1,
                -7.521343797212024245375240432734425789409E-1,
                -1.765321928311155824664963633786967602934E0,
                -1.029403473103215800456761180695263439188E0,
            },
            .q = &.{
                8.413244363014929493035952542677768808601E-3,
                2.065114333816877479753334599639158060979E-1,
                1.639064941530797583766364412782135680148E0,
                4.936788463787115555582319302981666347450E0,
                5.005177727208955487404729933261347679090E0,
                1.0,
            },
        } },
    },
};

fn tablesFor(comptime T: type) Tables {
    return if (T == f80) tables80 else tables64;
}

/// erfc for ax from 0.84375 to the end of the last table.
fn erfcTail(comptime T: type, ax: T) T {
    const tables = comptime tablesFor(T);
    if (ax < 1.25) return 1.0 - tables.erx - tables.middle.at(T, ax - 1.0);

    const s = 1.0 / (ax * ax);
    const r = r: {
        inline for (tables.large[0 .. tables.large.len - 1]) |piece| {
            if (ax < piece.end) break :r piece.ratio.at(T, s);
        }
        break :r tables.large[tables.large.len - 1].ratio.at(T, s);
    };
    // x^2 in two parts: z has so few bits that its square is exact.
    const mask = comptime ~@as(fp.Bits(T), (1 << switch (T) {
        f32 => 13,
        f64 => 32,
        else => 40,
    }) - 1);
    const z: T = @bitCast(fp.toBits(ax) & mask);
    return @exp(-z * z - 0.5625) * @exp((z - ax) * (z + ax) + r) / ax;
}

fn erfGeneric(comptime T: type, x: T) T {
    const tables = comptime tablesFor(T);
    const ax = @abs(x);
    const negative = fp.signBit(x);
    if (!math.isFinite(x)) return (if (negative) @as(T, -1.0) else 1.0) + 1.0 / x;
    if (ax < 0.84375) {
        if (ax < if (T == f80) 0x1p-33 else 0x1p-28) {
            // Written to avoid an underflow.
            return 0.125 * (8.0 * x + tables.efx8 * x);
        }
        return x + x * tables.small.at(T, x * x);
    }
    const end = if (T == f80) 0x1.aaaap2 else 6.0;
    // The subtraction raises inexact.
    const y = 1.0 - if (ax < end) erfcTail(T, ax) else fp.barrier(math.floatMin(T));
    return if (negative) -y else y;
}

fn erfcGeneric(comptime T: type, x: T) T {
    const tables = comptime tablesFor(T);
    const ax = @abs(x);
    const negative = fp.signBit(x);
    if (!math.isFinite(x)) return (if (negative) @as(T, 2.0) else 0.0) + 1.0 / x;
    if (ax < 0.84375) {
        if (ax < if (T == f80) 0x1p-65 else 0x1p-56) return 1.0 - x;
        const y = tables.small.at(T, x * x);
        if (x < 0.25) return 1.0 - (x + x * y);
        return 0.5 - (x - 0.5 + x * y);
    }
    if (ax < tables.large[tables.large.len - 1].end) {
        const y = erfcTail(T, ax);
        return if (negative) 2.0 - y else y;
    }
    return if (negative) 2.0 - fp.barrier(math.floatMin(T)) else fp.underflow(T, false);
}

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqRel = std.testing.expectApproxEqRel;

test "erf, erfc" {
    inline for (.{ f32, f64, f80 }) |T| {
        const eps = 4 * math.floatEps(T);
        try expectApproxEqRel(@as(T, 0.520499877813046537683), erfGeneric(T, 0.5), eps);
        try expectApproxEqRel(@as(T, -0.842700792949714869341), erfGeneric(T, -1.0), eps);
        try expectApproxEqRel(@as(T, 0.995322265018952734162), erfGeneric(T, 2.0), eps);
        try expectEqual(@as(T, 1.0), erfGeneric(T, 20.0));
        try expectEqual(@as(T, -1.0), erfGeneric(T, -math.inf(T)));
        try expect(fp.signBit(erfGeneric(T, -0.0)));
        try expect(math.isNan(erfGeneric(T, math.nan(T))));

        try expectApproxEqRel(@as(T, 0.479500122186953462317), erfcGeneric(T, 0.5), eps);
        try expectApproxEqRel(@as(T, 1.84270079294971486934), erfcGeneric(T, -1.0), eps);
        try expectApproxEqRel(@as(T, 0.00467773498104726583793), erfcGeneric(T, 2.0), eps);
        try expectApproxEqRel(@as(T, 2.20904969985854413728e-5), erfcGeneric(T, 3.0), eps);
        try expectEqual(@as(T, 1.0), erfcGeneric(T, 0.0));
        try expectEqual(@as(T, 2.0), erfcGeneric(T, -math.inf(T)));
        try expectEqual(@as(T, 0.0), erfcGeneric(T, 200.0));
    }
    try expectApproxEqRel(@as(f64, 2.088487583762545e-45), erfc(10.0), 1e-15);
}
