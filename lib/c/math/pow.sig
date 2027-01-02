//! pow, powf and powl.
//!
//! pow and powf: Copyright (c) 2017-2018, Arm Limited. MIT licensed. From
//! musl's src/math/pow.c and powf.c, where the error analysis is written down.
//!
//! powl: from OpenBSD's /usr/src/lib/libm/src/ld80/e_powl.c by way of musl.
//! Copyright (c) 2008 Stephen L. Moshier <steve@moshier.net>
//!
//! Permission to use, copy, modify, and distribute this software for any
//! purpose with or without fee is hereby granted, provided that the above
//! copyright notice and this permission notice appear in all copies.
//!
//! THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES
//! WITH REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF
//! MERCHANTABILITY AND FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR
//! ANY SPECIAL, DIRECT, INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES
//! WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS, WHETHER IN AN
//! ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION, ARISING OUT OF
//! OR IN CONNECTION WITH THE USE OR PERFORMANCE OF THIS SOFTWARE.

const builtin = @import("builtin");
const std = @import("std");
const math = std.math;

const symbol = @import("../../c.sig").symbol;
const fp = @import("fp.sig");
const LongDouble = fp.LongDouble;
const scale = @import("basic.sig").scale;

comptime {
    if (fp.is_musl) {
        symbol(&pow, "pow");
    }
    // The 32-bit ucrtbase.dll has no powf.
    if (fp.is_musl or (fp.is_mingw and builtin.cpu.arch == .x86)) {
        symbol(&powf, "powf");
    }
    if (fp.is_musl or fp.is_mingw_x87) {
        symbol(&powl, "powl");
    }
}

pub fn pow(x: f64, y: f64) callconv(.c) f64 {
    return pow64(x, y);
}

pub fn powf(x: f32, y: f32) callconv(.c) f32 {
    return pow32(x, y);
}

pub fn powl(x: c_longdouble, y: c_longdouble) callconv(.c) c_longdouble {
    return powLong(LongDouble, x, y);
}

/// What `y` is for the sign of the result.
const Parity = enum { fraction, odd, even };

fn parity(y: anytype) Parity {
    const T = @TypeOf(y);
    const bias = math.floatExponentMax(T);
    const fraction_bits = math.floatFractionalBits(T);
    const e = fp.exponentField(y);
    if (e < bias) return .fraction;
    if (e > bias + fraction_bits) return .even;
    const ones = @as(fp.Bits(T), 1) << @intCast(bias + fraction_bits - e);
    if (fp.toBits(y) & (ones - 1) != 0) return .fraction;
    return if (fp.toBits(y) & ones != 0) .odd else .even;
}

/// With `i` the bits of a number: is it a zero, an infinity or a NaN?
fn isSpecial(comptime T: type, i: fp.Bits(T)) bool {
    return i *% 2 -% 1 >= comptime fp.toBits(math.inf(T)) * 2 - 1;
}

/// The results for x or y zero, infinite or NaN, which pow and powf share.
/// `y` is special, or else `x` is.
fn powSpecial(comptime T: type, x: T, y: T) T {
    const ix = fp.toBits(x);
    const iy = fp.toBits(y);
    const one = comptime fp.toBits(@as(T, 1));
    const infinity = comptime fp.toBits(math.inf(T));
    if (isSpecial(T, iy)) {
        if (iy *% 2 == 0) return 1;
        if (ix == one) return 1;
        if (ix *% 2 > 2 * infinity or iy *% 2 > 2 * infinity) return x + y;
        if (ix *% 2 == 2 * one) return 1;
        // |x| < 1 and y = inf, or |x| > 1 and y = -inf
        if ((ix *% 2 < 2 * one) != fp.signBit(y)) return 0;
        return y * y;
    }
    var x2 = x * x;
    if (fp.signBit(x) and parity(y) == .odd) x2 = -x2;
    // The barrier keeps the division, which can raise divbyzero, in its branch.
    return if (fp.signBit(y)) fp.barrier(1 / x2) else x2;
}

// double

const log_table_bits = 7;
const ln2_hi = 0x1.62e42fefa3800p-1;
const ln2_lo = 0x1.ef35793c76730p-45;

/// Relative error 0x1.11922ap-70 for |r| < 0x1.6bp-8. The coefficients are
/// scaled to match the evaluation.
const log_poly = [7]f64{
    -0x1p-1,
    0x1.555555555556p-2 * -2.0,
    -0x1.0000000000006p-2 * -2.0,
    0x1.999999959554ep-3 * 4.0,
    -0x1.555555529a47ap-3 * 4.0,
    0x1.2495b9b4845e9p-3 * -8.0,
    -0x1.0002b8b263fc3p-3 * -8.0,
};

/// x = 2^k z, log(x) = k ln2 + log(c) + log(z/c), log(z/c) = poly(z/c - 1)
///
/// z is in [0x1.69555p-1; 0x1.69555p0], which is split into 128 subintervals.
/// For each, c is near its center and chosen such that 1/c has few bits, so
/// that z/c - 1 is exact. logc is log(c) rounded to a multiple of 0x1p-43,
/// logctail the rest of it.
const log_table = [1 << log_table_bits]struct { invc: f64, logc: f64, logctail: f64 }{
    .{ .invc = 0x1.6a00000000000p+0, .logc = -0x1.62c82f2b9c800p-2, .logctail = 0x1.ab42428375680p-48 },
    .{ .invc = 0x1.6800000000000p+0, .logc = -0x1.5d1bdbf580800p-2, .logctail = -0x1.ca508d8e0f720p-46 },
    .{ .invc = 0x1.6600000000000p+0, .logc = -0x1.5767717455800p-2, .logctail = -0x1.362a4d5b6506dp-45 },
    .{ .invc = 0x1.6400000000000p+0, .logc = -0x1.51aad872df800p-2, .logctail = -0x1.684e49eb067d5p-49 },
    .{ .invc = 0x1.6200000000000p+0, .logc = -0x1.4be5f95777800p-2, .logctail = -0x1.41b6993293ee0p-47 },
    .{ .invc = 0x1.6000000000000p+0, .logc = -0x1.4618bc21c6000p-2, .logctail = 0x1.3d82f484c84ccp-46 },
    .{ .invc = 0x1.5e00000000000p+0, .logc = -0x1.404308686a800p-2, .logctail = 0x1.c42f3ed820b3ap-50 },
    .{ .invc = 0x1.5c00000000000p+0, .logc = -0x1.3a64c55694800p-2, .logctail = 0x1.0b1c686519460p-45 },
    .{ .invc = 0x1.5a00000000000p+0, .logc = -0x1.347dd9a988000p-2, .logctail = 0x1.5594dd4c58092p-45 },
    .{ .invc = 0x1.5800000000000p+0, .logc = -0x1.2e8e2bae12000p-2, .logctail = 0x1.67b1e99b72bd8p-45 },
    .{ .invc = 0x1.5600000000000p+0, .logc = -0x1.2895a13de8800p-2, .logctail = 0x1.5ca14b6cfb03fp-46 },
    .{ .invc = 0x1.5600000000000p+0, .logc = -0x1.2895a13de8800p-2, .logctail = 0x1.5ca14b6cfb03fp-46 },
    .{ .invc = 0x1.5400000000000p+0, .logc = -0x1.22941fbcf7800p-2, .logctail = -0x1.65a242853da76p-46 },
    .{ .invc = 0x1.5200000000000p+0, .logc = -0x1.1c898c1699800p-2, .logctail = -0x1.fafbc68e75404p-46 },
    .{ .invc = 0x1.5000000000000p+0, .logc = -0x1.1675cababa800p-2, .logctail = 0x1.f1fc63382a8f0p-46 },
    .{ .invc = 0x1.4e00000000000p+0, .logc = -0x1.1058bf9ae4800p-2, .logctail = -0x1.6a8c4fd055a66p-45 },
    .{ .invc = 0x1.4c00000000000p+0, .logc = -0x1.0a324e2739000p-2, .logctail = -0x1.c6bee7ef4030ep-47 },
    .{ .invc = 0x1.4a00000000000p+0, .logc = -0x1.0402594b4d000p-2, .logctail = -0x1.036b89ef42d7fp-48 },
    .{ .invc = 0x1.4a00000000000p+0, .logc = -0x1.0402594b4d000p-2, .logctail = -0x1.036b89ef42d7fp-48 },
    .{ .invc = 0x1.4800000000000p+0, .logc = -0x1.fb9186d5e4000p-3, .logctail = 0x1.d572aab993c87p-47 },
    .{ .invc = 0x1.4600000000000p+0, .logc = -0x1.ef0adcbdc6000p-3, .logctail = 0x1.b26b79c86af24p-45 },
    .{ .invc = 0x1.4400000000000p+0, .logc = -0x1.e27076e2af000p-3, .logctail = -0x1.72f4f543fff10p-46 },
    .{ .invc = 0x1.4200000000000p+0, .logc = -0x1.d5c216b4fc000p-3, .logctail = 0x1.1ba91bbca681bp-45 },
    .{ .invc = 0x1.4000000000000p+0, .logc = -0x1.c8ff7c79aa000p-3, .logctail = 0x1.7794f689f8434p-45 },
    .{ .invc = 0x1.4000000000000p+0, .logc = -0x1.c8ff7c79aa000p-3, .logctail = 0x1.7794f689f8434p-45 },
    .{ .invc = 0x1.3e00000000000p+0, .logc = -0x1.bc286742d9000p-3, .logctail = 0x1.94eb0318bb78fp-46 },
    .{ .invc = 0x1.3c00000000000p+0, .logc = -0x1.af3c94e80c000p-3, .logctail = 0x1.a4e633fcd9066p-52 },
    .{ .invc = 0x1.3a00000000000p+0, .logc = -0x1.a23bc1fe2b000p-3, .logctail = -0x1.58c64dc46c1eap-45 },
    .{ .invc = 0x1.3a00000000000p+0, .logc = -0x1.a23bc1fe2b000p-3, .logctail = -0x1.58c64dc46c1eap-45 },
    .{ .invc = 0x1.3800000000000p+0, .logc = -0x1.9525a9cf45000p-3, .logctail = -0x1.ad1d904c1d4e3p-45 },
    .{ .invc = 0x1.3600000000000p+0, .logc = -0x1.87fa06520d000p-3, .logctail = 0x1.bbdbf7fdbfa09p-45 },
    .{ .invc = 0x1.3400000000000p+0, .logc = -0x1.7ab890210e000p-3, .logctail = 0x1.bdb9072534a58p-45 },
    .{ .invc = 0x1.3400000000000p+0, .logc = -0x1.7ab890210e000p-3, .logctail = 0x1.bdb9072534a58p-45 },
    .{ .invc = 0x1.3200000000000p+0, .logc = -0x1.6d60fe719d000p-3, .logctail = -0x1.0e46aa3b2e266p-46 },
    .{ .invc = 0x1.3000000000000p+0, .logc = -0x1.5ff3070a79000p-3, .logctail = -0x1.e9e439f105039p-46 },
    .{ .invc = 0x1.3000000000000p+0, .logc = -0x1.5ff3070a79000p-3, .logctail = -0x1.e9e439f105039p-46 },
    .{ .invc = 0x1.2e00000000000p+0, .logc = -0x1.526e5e3a1b000p-3, .logctail = -0x1.0de8b90075b8fp-45 },
    .{ .invc = 0x1.2c00000000000p+0, .logc = -0x1.44d2b6ccb8000p-3, .logctail = 0x1.70cc16135783cp-46 },
    .{ .invc = 0x1.2c00000000000p+0, .logc = -0x1.44d2b6ccb8000p-3, .logctail = 0x1.70cc16135783cp-46 },
    .{ .invc = 0x1.2a00000000000p+0, .logc = -0x1.371fc201e9000p-3, .logctail = 0x1.178864d27543ap-48 },
    .{ .invc = 0x1.2800000000000p+0, .logc = -0x1.29552f81ff000p-3, .logctail = -0x1.48d301771c408p-45 },
    .{ .invc = 0x1.2600000000000p+0, .logc = -0x1.1b72ad52f6000p-3, .logctail = -0x1.e80a41811a396p-45 },
    .{ .invc = 0x1.2600000000000p+0, .logc = -0x1.1b72ad52f6000p-3, .logctail = -0x1.e80a41811a396p-45 },
    .{ .invc = 0x1.2400000000000p+0, .logc = -0x1.0d77e7cd09000p-3, .logctail = 0x1.a699688e85bf4p-47 },
    .{ .invc = 0x1.2400000000000p+0, .logc = -0x1.0d77e7cd09000p-3, .logctail = 0x1.a699688e85bf4p-47 },
    .{ .invc = 0x1.2200000000000p+0, .logc = -0x1.fec9131dbe000p-4, .logctail = -0x1.575545ca333f2p-45 },
    .{ .invc = 0x1.2000000000000p+0, .logc = -0x1.e27076e2b0000p-4, .logctail = 0x1.a342c2af0003cp-45 },
    .{ .invc = 0x1.2000000000000p+0, .logc = -0x1.e27076e2b0000p-4, .logctail = 0x1.a342c2af0003cp-45 },
    .{ .invc = 0x1.1e00000000000p+0, .logc = -0x1.c5e548f5bc000p-4, .logctail = -0x1.d0c57585fbe06p-46 },
    .{ .invc = 0x1.1c00000000000p+0, .logc = -0x1.a926d3a4ae000p-4, .logctail = 0x1.53935e85baac8p-45 },
    .{ .invc = 0x1.1c00000000000p+0, .logc = -0x1.a926d3a4ae000p-4, .logctail = 0x1.53935e85baac8p-45 },
    .{ .invc = 0x1.1a00000000000p+0, .logc = -0x1.8c345d631a000p-4, .logctail = 0x1.37c294d2f5668p-46 },
    .{ .invc = 0x1.1a00000000000p+0, .logc = -0x1.8c345d631a000p-4, .logctail = 0x1.37c294d2f5668p-46 },
    .{ .invc = 0x1.1800000000000p+0, .logc = -0x1.6f0d28ae56000p-4, .logctail = -0x1.69737c93373dap-45 },
    .{ .invc = 0x1.1600000000000p+0, .logc = -0x1.51b073f062000p-4, .logctail = 0x1.f025b61c65e57p-46 },
    .{ .invc = 0x1.1600000000000p+0, .logc = -0x1.51b073f062000p-4, .logctail = 0x1.f025b61c65e57p-46 },
    .{ .invc = 0x1.1400000000000p+0, .logc = -0x1.341d7961be000p-4, .logctail = 0x1.c5edaccf913dfp-45 },
    .{ .invc = 0x1.1400000000000p+0, .logc = -0x1.341d7961be000p-4, .logctail = 0x1.c5edaccf913dfp-45 },
    .{ .invc = 0x1.1200000000000p+0, .logc = -0x1.16536eea38000p-4, .logctail = 0x1.47c5e768fa309p-46 },
    .{ .invc = 0x1.1000000000000p+0, .logc = -0x1.f0a30c0118000p-5, .logctail = 0x1.d599e83368e91p-45 },
    .{ .invc = 0x1.1000000000000p+0, .logc = -0x1.f0a30c0118000p-5, .logctail = 0x1.d599e83368e91p-45 },
    .{ .invc = 0x1.0e00000000000p+0, .logc = -0x1.b42dd71198000p-5, .logctail = 0x1.c827ae5d6704cp-46 },
    .{ .invc = 0x1.0e00000000000p+0, .logc = -0x1.b42dd71198000p-5, .logctail = 0x1.c827ae5d6704cp-46 },
    .{ .invc = 0x1.0c00000000000p+0, .logc = -0x1.77458f632c000p-5, .logctail = -0x1.cfc4634f2a1eep-45 },
    .{ .invc = 0x1.0c00000000000p+0, .logc = -0x1.77458f632c000p-5, .logctail = -0x1.cfc4634f2a1eep-45 },
    .{ .invc = 0x1.0a00000000000p+0, .logc = -0x1.39e87b9fec000p-5, .logctail = 0x1.502b7f526feaap-48 },
    .{ .invc = 0x1.0a00000000000p+0, .logc = -0x1.39e87b9fec000p-5, .logctail = 0x1.502b7f526feaap-48 },
    .{ .invc = 0x1.0800000000000p+0, .logc = -0x1.f829b0e780000p-6, .logctail = -0x1.980267c7e09e4p-45 },
    .{ .invc = 0x1.0800000000000p+0, .logc = -0x1.f829b0e780000p-6, .logctail = -0x1.980267c7e09e4p-45 },
    .{ .invc = 0x1.0600000000000p+0, .logc = -0x1.7b91b07d58000p-6, .logctail = -0x1.88d5493faa639p-45 },
    .{ .invc = 0x1.0400000000000p+0, .logc = -0x1.fc0a8b0fc0000p-7, .logctail = -0x1.f1e7cf6d3a69cp-50 },
    .{ .invc = 0x1.0400000000000p+0, .logc = -0x1.fc0a8b0fc0000p-7, .logctail = -0x1.f1e7cf6d3a69cp-50 },
    .{ .invc = 0x1.0200000000000p+0, .logc = -0x1.fe02a6b100000p-8, .logctail = -0x1.9e23f0dda40e4p-46 },
    .{ .invc = 0x1.0200000000000p+0, .logc = -0x1.fe02a6b100000p-8, .logctail = -0x1.9e23f0dda40e4p-46 },
    .{ .invc = 0x1.0000000000000p+0, .logc = 0x0.0000000000000p+0, .logctail = 0x0.0000000000000p+0 },
    .{ .invc = 0x1.0000000000000p+0, .logc = 0x0.0000000000000p+0, .logctail = 0x0.0000000000000p+0 },
    .{ .invc = 0x1.fc00000000000p-1, .logc = 0x1.0101575890000p-7, .logctail = -0x1.0c76b999d2be8p-46 },
    .{ .invc = 0x1.f800000000000p-1, .logc = 0x1.0205658938000p-6, .logctail = -0x1.3dc5b06e2f7d2p-45 },
    .{ .invc = 0x1.f400000000000p-1, .logc = 0x1.8492528c90000p-6, .logctail = -0x1.aa0ba325a0c34p-45 },
    .{ .invc = 0x1.f000000000000p-1, .logc = 0x1.0415d89e74000p-5, .logctail = 0x1.111c05cf1d753p-47 },
    .{ .invc = 0x1.ec00000000000p-1, .logc = 0x1.466aed42e0000p-5, .logctail = -0x1.c167375bdfd28p-45 },
    .{ .invc = 0x1.e800000000000p-1, .logc = 0x1.894aa149fc000p-5, .logctail = -0x1.97995d05a267dp-46 },
    .{ .invc = 0x1.e400000000000p-1, .logc = 0x1.ccb73cdddc000p-5, .logctail = -0x1.a68f247d82807p-46 },
    .{ .invc = 0x1.e200000000000p-1, .logc = 0x1.eea31c006c000p-5, .logctail = -0x1.e113e4fc93b7bp-47 },
    .{ .invc = 0x1.de00000000000p-1, .logc = 0x1.1973bd1466000p-4, .logctail = -0x1.5325d560d9e9bp-45 },
    .{ .invc = 0x1.da00000000000p-1, .logc = 0x1.3bdf5a7d1e000p-4, .logctail = 0x1.cc85ea5db4ed7p-45 },
    .{ .invc = 0x1.d600000000000p-1, .logc = 0x1.5e95a4d97a000p-4, .logctail = -0x1.c69063c5d1d1ep-45 },
    .{ .invc = 0x1.d400000000000p-1, .logc = 0x1.700d30aeac000p-4, .logctail = 0x1.c1e8da99ded32p-49 },
    .{ .invc = 0x1.d000000000000p-1, .logc = 0x1.9335e5d594000p-4, .logctail = 0x1.3115c3abd47dap-45 },
    .{ .invc = 0x1.cc00000000000p-1, .logc = 0x1.b6ac88dad6000p-4, .logctail = -0x1.390802bf768e5p-46 },
    .{ .invc = 0x1.ca00000000000p-1, .logc = 0x1.c885801bc4000p-4, .logctail = 0x1.646d1c65aacd3p-45 },
    .{ .invc = 0x1.c600000000000p-1, .logc = 0x1.ec739830a2000p-4, .logctail = -0x1.dc068afe645e0p-45 },
    .{ .invc = 0x1.c400000000000p-1, .logc = 0x1.fe89139dbe000p-4, .logctail = -0x1.534d64fa10afdp-45 },
    .{ .invc = 0x1.c000000000000p-1, .logc = 0x1.1178e8227e000p-3, .logctail = 0x1.1ef78ce2d07f2p-45 },
    .{ .invc = 0x1.be00000000000p-1, .logc = 0x1.1aa2b7e23f000p-3, .logctail = 0x1.ca78e44389934p-45 },
    .{ .invc = 0x1.ba00000000000p-1, .logc = 0x1.2d1610c868000p-3, .logctail = 0x1.39d6ccb81b4a1p-47 },
    .{ .invc = 0x1.b800000000000p-1, .logc = 0x1.365fcb0159000p-3, .logctail = 0x1.62fa8234b7289p-51 },
    .{ .invc = 0x1.b400000000000p-1, .logc = 0x1.4913d8333b000p-3, .logctail = 0x1.5837954fdb678p-45 },
    .{ .invc = 0x1.b200000000000p-1, .logc = 0x1.527e5e4a1b000p-3, .logctail = 0x1.633e8e5697dc7p-45 },
    .{ .invc = 0x1.ae00000000000p-1, .logc = 0x1.6574ebe8c1000p-3, .logctail = 0x1.9cf8b2c3c2e78p-46 },
    .{ .invc = 0x1.ac00000000000p-1, .logc = 0x1.6f0128b757000p-3, .logctail = -0x1.5118de59c21e1p-45 },
    .{ .invc = 0x1.aa00000000000p-1, .logc = 0x1.7898d85445000p-3, .logctail = -0x1.c661070914305p-46 },
    .{ .invc = 0x1.a600000000000p-1, .logc = 0x1.8beafeb390000p-3, .logctail = -0x1.73d54aae92cd1p-47 },
    .{ .invc = 0x1.a400000000000p-1, .logc = 0x1.95a5adcf70000p-3, .logctail = 0x1.7f22858a0ff6fp-47 },
    .{ .invc = 0x1.a000000000000p-1, .logc = 0x1.a93ed3c8ae000p-3, .logctail = -0x1.8724350562169p-45 },
    .{ .invc = 0x1.9e00000000000p-1, .logc = 0x1.b31d8575bd000p-3, .logctail = -0x1.c358d4eace1aap-47 },
    .{ .invc = 0x1.9c00000000000p-1, .logc = 0x1.bd087383be000p-3, .logctail = -0x1.d4bc4595412b6p-45 },
    .{ .invc = 0x1.9a00000000000p-1, .logc = 0x1.c6ffbc6f01000p-3, .logctail = -0x1.1ec72c5962bd2p-48 },
    .{ .invc = 0x1.9600000000000p-1, .logc = 0x1.db13db0d49000p-3, .logctail = -0x1.aff2af715b035p-45 },
    .{ .invc = 0x1.9400000000000p-1, .logc = 0x1.e530effe71000p-3, .logctail = 0x1.212276041f430p-51 },
    .{ .invc = 0x1.9200000000000p-1, .logc = 0x1.ef5ade4dd0000p-3, .logctail = -0x1.a211565bb8e11p-51 },
    .{ .invc = 0x1.9000000000000p-1, .logc = 0x1.f991c6cb3b000p-3, .logctail = 0x1.bcbecca0cdf30p-46 },
    .{ .invc = 0x1.8c00000000000p-1, .logc = 0x1.07138604d5800p-2, .logctail = 0x1.89cdb16ed4e91p-48 },
    .{ .invc = 0x1.8a00000000000p-1, .logc = 0x1.0c42d67616000p-2, .logctail = 0x1.7188b163ceae9p-45 },
    .{ .invc = 0x1.8800000000000p-1, .logc = 0x1.1178e8227e800p-2, .logctail = -0x1.c210e63a5f01cp-45 },
    .{ .invc = 0x1.8600000000000p-1, .logc = 0x1.16b5ccbacf800p-2, .logctail = 0x1.b9acdf7a51681p-45 },
    .{ .invc = 0x1.8400000000000p-1, .logc = 0x1.1bf99635a6800p-2, .logctail = 0x1.ca6ed5147bdb7p-45 },
    .{ .invc = 0x1.8200000000000p-1, .logc = 0x1.214456d0eb800p-2, .logctail = 0x1.a87deba46baeap-47 },
    .{ .invc = 0x1.7e00000000000p-1, .logc = 0x1.2bef07cdc9000p-2, .logctail = 0x1.a9cfa4a5004f4p-45 },
    .{ .invc = 0x1.7c00000000000p-1, .logc = 0x1.314f1e1d36000p-2, .logctail = -0x1.8e27ad3213cb8p-45 },
    .{ .invc = 0x1.7a00000000000p-1, .logc = 0x1.36b6776be1000p-2, .logctail = 0x1.16ecdb0f177c8p-46 },
    .{ .invc = 0x1.7800000000000p-1, .logc = 0x1.3c25277333000p-2, .logctail = 0x1.83b54b606bd5cp-46 },
    .{ .invc = 0x1.7600000000000p-1, .logc = 0x1.419b423d5e800p-2, .logctail = 0x1.8e436ec90e09dp-47 },
    .{ .invc = 0x1.7400000000000p-1, .logc = 0x1.4718dc271c800p-2, .logctail = -0x1.f27ce0967d675p-45 },
    .{ .invc = 0x1.7200000000000p-1, .logc = 0x1.4c9e09e173000p-2, .logctail = -0x1.e20891b0ad8a4p-45 },
    .{ .invc = 0x1.7000000000000p-1, .logc = 0x1.522ae0738a000p-2, .logctail = 0x1.ebe708164c759p-45 },
    .{ .invc = 0x1.6e00000000000p-1, .logc = 0x1.57bf753c8d000p-2, .logctail = 0x1.fadedee5d40efp-46 },
    .{ .invc = 0x1.6c00000000000p-1, .logc = 0x1.5d5bddf596000p-2, .logctail = -0x1.a0b2a08a465dcp-47 },
};

/// log of the positive number with the bits ix, as a sum of two numbers.
inline fn logInline(ix: u64) [2]f64 {
    const offset = 0x3fe6955500000000;
    const tmp = ix -% offset;
    const entry = log_table[@as(u7, @truncate(tmp >> (52 - log_table_bits)))];
    const k: f64 = @floatFromInt(@as(i64, @bitCast(tmp)) >> 52);
    const iz = ix -% (tmp & (0xfff << 52));
    const z: f64 = @bitCast(iz);

    // r = z/c - 1, and its two parts when there is no fused multiply-add.
    const fused = comptime fp.hasFma(f64);
    const zhi: f64 = @bitCast((iz +% (1 << 31)) & (0xffffffff << 32));
    const rhi = zhi * entry.invc - 1.0;
    const rlo = (z - zhi) * entry.invc;
    const r = if (fused) @mulAdd(f64, z, entry.invc, -1.0) else rhi + rlo;

    const t1 = k * ln2_hi + entry.logc;
    const t2 = t1 + r;
    const lo1 = k * ln2_lo + entry.logctail;
    const lo2 = t1 - t2 + r;

    const c = log_poly;
    const ar = c[0] * r;
    const ar2 = r * ar;
    const ar3 = r * ar2;
    var hi: f64 = undefined;
    var lo3: f64 = undefined;
    var lo4: f64 = undefined;
    if (fused) {
        hi = t2 + ar2;
        lo3 = @mulAdd(f64, ar, r, -ar2);
        lo4 = t2 - hi + ar2;
    } else {
        const arhi = c[0] * rhi;
        const arhi2 = rhi * arhi;
        hi = t2 + arhi2;
        lo3 = rlo * (ar + arhi);
        lo4 = t2 - hi + arhi2;
    }
    const p = ar3 * (c[1] + r * c[2] + ar2 * (c[3] + r * c[4] + ar2 * (c[5] + r * c[6])));
    const lo = lo1 + lo2 + lo3 + lo4 + p;
    const y = hi + lo;
    return .{ y, hi - y + lo };
}

const exp_table_bits = 7;

/// 2^(k/128) ~= H[k] * (1 + T[k]): the bits of T[k], then those of H[k] less
/// (k << 52) / 128.
const exp_table = [2 << exp_table_bits]u64{
    0x0,
    0x3ff0000000000000,
    0x3c9b3b4f1a88bf6e,
    0x3feff63da9fb3335,
    0xbc7160139cd8dc5d,
    0x3fefec9a3e778061,
    0xbc905e7a108766d1,
    0x3fefe315e86e7f85,
    0x3c8cd2523567f613,
    0x3fefd9b0d3158574,
    0xbc8bce8023f98efa,
    0x3fefd06b29ddf6de,
    0x3c60f74e61e6c861,
    0x3fefc74518759bc8,
    0x3c90a3e45b33d399,
    0x3fefbe3ecac6f383,
    0x3c979aa65d837b6d,
    0x3fefb5586cf9890f,
    0x3c8eb51a92fdeffc,
    0x3fefac922b7247f7,
    0x3c3ebe3d702f9cd1,
    0x3fefa3ec32d3d1a2,
    0xbc6a033489906e0b,
    0x3fef9b66affed31b,
    0xbc9556522a2fbd0e,
    0x3fef9301d0125b51,
    0xbc5080ef8c4eea55,
    0x3fef8abdc06c31cc,
    0xbc91c923b9d5f416,
    0x3fef829aaea92de0,
    0x3c80d3e3e95c55af,
    0x3fef7a98c8a58e51,
    0xbc801b15eaa59348,
    0x3fef72b83c7d517b,
    0xbc8f1ff055de323d,
    0x3fef6af9388c8dea,
    0x3c8b898c3f1353bf,
    0x3fef635beb6fcb75,
    0xbc96d99c7611eb26,
    0x3fef5be084045cd4,
    0x3c9aecf73e3a2f60,
    0x3fef54873168b9aa,
    0xbc8fe782cb86389d,
    0x3fef4d5022fcd91d,
    0x3c8a6f4144a6c38d,
    0x3fef463b88628cd6,
    0x3c807a05b0e4047d,
    0x3fef3f49917ddc96,
    0x3c968efde3a8a894,
    0x3fef387a6e756238,
    0x3c875e18f274487d,
    0x3fef31ce4fb2a63f,
    0x3c80472b981fe7f2,
    0x3fef2b4565e27cdd,
    0xbc96b87b3f71085e,
    0x3fef24dfe1f56381,
    0x3c82f7e16d09ab31,
    0x3fef1e9df51fdee1,
    0xbc3d219b1a6fbffa,
    0x3fef187fd0dad990,
    0x3c8b3782720c0ab4,
    0x3fef1285a6e4030b,
    0x3c6e149289cecb8f,
    0x3fef0cafa93e2f56,
    0x3c834d754db0abb6,
    0x3fef06fe0a31b715,
    0x3c864201e2ac744c,
    0x3fef0170fc4cd831,
    0x3c8fdd395dd3f84a,
    0x3feefc08b26416ff,
    0xbc86a3803b8e5b04,
    0x3feef6c55f929ff1,
    0xbc924aedcc4b5068,
    0x3feef1a7373aa9cb,
    0xbc9907f81b512d8e,
    0x3feeecae6d05d866,
    0xbc71d1e83e9436d2,
    0x3feee7db34e59ff7,
    0xbc991919b3ce1b15,
    0x3feee32dc313a8e5,
    0x3c859f48a72a4c6d,
    0x3feedea64c123422,
    0xbc9312607a28698a,
    0x3feeda4504ac801c,
    0xbc58a78f4817895b,
    0x3feed60a21f72e2a,
    0xbc7c2c9b67499a1b,
    0x3feed1f5d950a897,
    0x3c4363ed60c2ac11,
    0x3feece086061892d,
    0x3c9666093b0664ef,
    0x3feeca41ed1d0057,
    0x3c6ecce1daa10379,
    0x3feec6a2b5c13cd0,
    0x3c93ff8e3f0f1230,
    0x3feec32af0d7d3de,
    0x3c7690cebb7aafb0,
    0x3feebfdad5362a27,
    0x3c931dbdeb54e077,
    0x3feebcb299fddd0d,
    0xbc8f94340071a38e,
    0x3feeb9b2769d2ca7,
    0xbc87deccdc93a349,
    0x3feeb6daa2cf6642,
    0xbc78dec6bd0f385f,
    0x3feeb42b569d4f82,
    0xbc861246ec7b5cf6,
    0x3feeb1a4ca5d920f,
    0x3c93350518fdd78e,
    0x3feeaf4736b527da,
    0x3c7b98b72f8a9b05,
    0x3feead12d497c7fd,
    0x3c9063e1e21c5409,
    0x3feeab07dd485429,
    0x3c34c7855019c6ea,
    0x3feea9268a5946b7,
    0x3c9432e62b64c035,
    0x3feea76f15ad2148,
    0xbc8ce44a6199769f,
    0x3feea5e1b976dc09,
    0xbc8c33c53bef4da8,
    0x3feea47eb03a5585,
    0xbc845378892be9ae,
    0x3feea34634ccc320,
    0xbc93cedd78565858,
    0x3feea23882552225,
    0x3c5710aa807e1964,
    0x3feea155d44ca973,
    0xbc93b3efbf5e2228,
    0x3feea09e667f3bcd,
    0xbc6a12ad8734b982,
    0x3feea012750bdabf,
    0xbc6367efb86da9ee,
    0x3fee9fb23c651a2f,
    0xbc80dc3d54e08851,
    0x3fee9f7df9519484,
    0xbc781f647e5a3ecf,
    0x3fee9f75e8ec5f74,
    0xbc86ee4ac08b7db0,
    0x3fee9f9a48a58174,
    0xbc8619321e55e68a,
    0x3fee9feb564267c9,
    0x3c909ccb5e09d4d3,
    0x3feea0694fde5d3f,
    0xbc7b32dcb94da51d,
    0x3feea11473eb0187,
    0x3c94ecfd5467c06b,
    0x3feea1ed0130c132,
    0x3c65ebe1abd66c55,
    0x3feea2f336cf4e62,
    0xbc88a1c52fb3cf42,
    0x3feea427543e1a12,
    0xbc9369b6f13b3734,
    0x3feea589994cce13,
    0xbc805e843a19ff1e,
    0x3feea71a4623c7ad,
    0xbc94d450d872576e,
    0x3feea8d99b4492ed,
    0x3c90ad675b0e8a00,
    0x3feeaac7d98a6699,
    0x3c8db72fc1f0eab4,
    0x3feeace5422aa0db,
    0xbc65b6609cc5e7ff,
    0x3feeaf3216b5448c,
    0x3c7bf68359f35f44,
    0x3feeb1ae99157736,
    0xbc93091fa71e3d83,
    0x3feeb45b0b91ffc6,
    0xbc5da9b88b6c1e29,
    0x3feeb737b0cdc5e5,
    0xbc6c23f97c90b959,
    0x3feeba44cbc8520f,
    0xbc92434322f4f9aa,
    0x3feebd829fde4e50,
    0xbc85ca6cd7668e4b,
    0x3feec0f170ca07ba,
    0x3c71affc2b91ce27,
    0x3feec49182a3f090,
    0x3c6dd235e10a73bb,
    0x3feec86319e32323,
    0xbc87c50422622263,
    0x3feecc667b5de565,
    0x3c8b1c86e3e231d5,
    0x3feed09bec4a2d33,
    0xbc91bbd1d3bcbb15,
    0x3feed503b23e255d,
    0x3c90cc319cee31d2,
    0x3feed99e1330b358,
    0x3c8469846e735ab3,
    0x3feede6b5579fdbf,
    0xbc82dfcd978e9db4,
    0x3feee36bbfd3f37a,
    0x3c8c1a7792cb3387,
    0x3feee89f995ad3ad,
    0xbc907b8f4ad1d9fa,
    0x3feeee07298db666,
    0xbc55c3d956dcaeba,
    0x3feef3a2b84f15fb,
    0xbc90a40e3da6f640,
    0x3feef9728de5593a,
    0xbc68d6f438ad9334,
    0x3feeff76f2fb5e47,
    0xbc91eee26b588a35,
    0x3fef05b030a1064a,
    0x3c74ffd70a5fddcd,
    0x3fef0c1e904bc1d2,
    0xbc91bdfbfa9298ac,
    0x3fef12c25bd71e09,
    0x3c736eae30af0cb3,
    0x3fef199bdd85529c,
    0x3c8ee3325c9ffd94,
    0x3fef20ab5fffd07a,
    0x3c84e08fd10959ac,
    0x3fef27f12e57d14b,
    0x3c63cdaf384e1a67,
    0x3fef2f6d9406e7b5,
    0x3c676b2c6c921968,
    0x3fef3720dcef9069,
    0xbc808a1883ccb5d2,
    0x3fef3f0b555dc3fa,
    0xbc8fad5d3ffffa6f,
    0x3fef472d4a07897c,
    0xbc900dae3875a949,
    0x3fef4f87080d89f2,
    0x3c74a385a63d07a7,
    0x3fef5818dcfba487,
    0xbc82919e2040220f,
    0x3fef60e316c98398,
    0x3c8e5a50d5c192ac,
    0x3fef69e603db3285,
    0x3c843a59ac016b4b,
    0x3fef7321f301b460,
    0xbc82d52107b43e1f,
    0x3fef7c97337b9b5f,
    0xbc892ab93b470dc9,
    0x3fef864614f5a129,
    0x3c74b604603a88d3,
    0x3fef902ee78b3ff6,
    0x3c83c5ec519d7271,
    0x3fef9a51fbc74c83,
    0xbc8ff7128fd391f0,
    0x3fefa4afa2a490da,
    0xbc8dae98e223747d,
    0x3fefaf482d8e67f1,
    0x3c8ec3bc41aa2008,
    0x3fefba1bee615a27,
    0x3c842b94c3a9eb32,
    0x3fefc52b376bba97,
    0x3c8a64a931d185ee,
    0x3fefd0765b6e4540,
    0xbc8e37bae43be3ed,
    0x3fefdbfdad9cbe14,
    0x3c77893b4d91cd9d,
    0x3fefe7c1819e90d8,
    0x3c5305c14160cc89,
    0x3feff3c22b8f71f1,
};

/// The result is scale + scale * tmp, where the bits of scale are in sbits,
/// but its exponent has left the range of the format.
fn expSpecial(tmp: f64, sbits: u64, ki: u64) f64 {
    if (ki & 0x80000000 == 0) {
        // k > 0: the exponent of scale may have overflowed by up to 460.
        const s: f64 = @bitCast(sbits -% (1009 << 52));
        return 0x1p1009 * (s + s * tmp);
    }
    // k < 0: the result may be subnormal and has to be rounded only once.
    const bits = sbits +% (1022 << 52);
    const s: f64 = @bitCast(bits);
    var y = s + s * tmp;
    if (@abs(y) < 1.0) {
        const one: f64 = if (y < 0.0) -1.0 else 1.0;
        var lo = s - y + s * tmp;
        const hi = one + y;
        lo = one - hi + y + lo;
        y = hi + lo - one;
        // The sign of a zero.
        if (y == 0.0) y = @bitCast(bits & (1 << 63));
        // Raises underflow.
        fp.forceEval(fp.barrier(@as(f64, 0x1p-1022)) * 0x1p-1022);
    }
    return 0x1p-1022 * y;
}

/// exp(x + xtail), with the sign flipped when `negative`.
inline fn expInline(x: f64, xtail: f64, negative: bool) f64 {
    const sign_bias: u64 = if (negative) 0x800 << exp_table_bits else 0;
    const ln2_inv_n = 0x1.71547652b82fep0 * (1 << exp_table_bits);
    const neg_ln2_hi_n = -0x1.62e42fefa0000p-8;
    const neg_ln2_lo_n = -0x1.cf79abc9e3b3ap-47;
    const shift = 0x1.8p52;
    const c = [4]f64{ 0x1.ffffffffffdbdp-2, 0x1.555555555543cp-3, 0x1.55555cf172b91p-5, 0x1.1111167a4d017p-7 };

    var abstop = fp.exponentField(x);
    if (abstop < 0x3ff - 54) {
        // Rounds as the rounding mode says, and no spurious underflow.
        const near_one = 1.0 + x;
        return if (negative) -near_one else near_one;
    }
    if (abstop >= 0x3ff + 9) {
        if (abstop >= 0x3ff + 10) {
            return if (fp.signBit(x)) fp.underflow(f64, negative) else fp.overflow(f64, negative);
        }
        abstop = 0; // large, a special case below
    }

    // exp(x) = 2^(k/N) * exp(r), with exp(r) in [2^(-1/2N), 2^(1/2N)]
    // x = ln2/N * k + r, with r in [-ln2/2N, ln2/2N]
    const shifted = ln2_inv_n * x + shift;
    const ki = fp.toBits(shifted);
    const kd = shifted - shift;
    const r = x + kd * neg_ln2_hi_n + kd * neg_ln2_lo_n + xtail;
    const entry = 2 * @as(usize, @as(u7, @truncate(ki)));
    const tail: f64 = @bitCast(exp_table[entry]);
    const sbits = exp_table[entry + 1] +% ((ki +% sign_bias) << (52 - exp_table_bits));
    const r2 = r * r;
    const tmp = tail + r + r2 * (c[0] + r * c[1]) + r2 * r2 * (c[2] + r * c[3]);
    if (abstop == 0) return expSpecial(tmp, sbits, ki);
    const s: f64 = @bitCast(sbits);
    return s + s * tmp;
}

fn pow64(x: f64, y: f64) f64 {
    const one = comptime fp.toBits(@as(f64, 1));
    var negative = false;
    var ix = fp.toBits(x);
    const ey = fp.exponentField(y);
    const extreme_y = ey < 0x3be or ey >= 0x43e;
    if (extreme_y or ix >> 52 == 0 or ix >> 52 >= 0x7ff) {
        if (isSpecial(f64, fp.toBits(y)) or isSpecial(f64, ix)) return powSpecial(f64, x, y);
        // x and y are finite and not zero.
        if (fp.signBit(x)) {
            switch (parity(y)) {
                .fraction => return fp.invalid(f64),
                .odd => negative = true,
                .even => {},
            }
            ix &= math.maxInt(u63);
        }
        if (extreme_y) {
            // y is so large or so small that its sign and |x| decide. A large
            // y is even, so the sign of the result is plus.
            if (ix == one) return 1.0;
            if (ey < 0x3be) return if (ix > one) 1.0 + y else 1.0 - y;
            return if ((ix > one) != fp.signBit(y)) fp.overflow(f64, false) else fp.underflow(f64, false);
        }
        if (ix >> 52 == 0) {
            // A subnormal x becomes normal, with an exponent below zero.
            ix = fp.toBits(x * 0x1p52) & math.maxInt(u63);
            ix -%= 52 << 52;
        }
    }

    const hi, const lo = logInline(ix);
    if (comptime fp.hasFma(f64)) {
        const ehi = y * hi;
        return expInline(ehi, y * lo + @mulAdd(f64, y, hi, -ehi), negative);
    }
    const upper = ~@as(u64, (1 << 27) - 1);
    const yhi: f64 = @bitCast(fp.toBits(y) & upper);
    const ylo = y - yhi;
    const lhi: f64 = @bitCast(fp.toBits(hi) & upper);
    const llo = hi - lhi + lo;
    return expInline(yhi * lhi, ylo * lhi + y * llo, negative);
}

// float

const log2f_table_bits = 4;

const log2f_table = [1 << log2f_table_bits]struct { invc: f64, logc: f64 }{
    .{ .invc = 0x1.661ec79f8f3bep+0, .logc = -0x1.efec65b963019p-2 },
    .{ .invc = 0x1.571ed4aaf883dp+0, .logc = -0x1.b0b6832d4fca4p-2 },
    .{ .invc = 0x1.49539f0f010bp+0, .logc = -0x1.7418b0a1fb77bp-2 },
    .{ .invc = 0x1.3c995b0b80385p+0, .logc = -0x1.39de91a6dcf7bp-2 },
    .{ .invc = 0x1.30d190c8864a5p+0, .logc = -0x1.01d9bf3f2b631p-2 },
    .{ .invc = 0x1.25e227b0b8eap+0, .logc = -0x1.97c1d1b3b7afp-3 },
    .{ .invc = 0x1.1bb4a4a1a343fp+0, .logc = -0x1.2f9e393af3c9fp-3 },
    .{ .invc = 0x1.12358f08ae5bap+0, .logc = -0x1.960cbbf788d5cp-4 },
    .{ .invc = 0x1.0953f419900a7p+0, .logc = -0x1.a6f9db6475fcep-5 },
    .{ .invc = 0x1p+0, .logc = 0x0p+0 },
    .{ .invc = 0x1.e608cfd9a47acp-1, .logc = 0x1.338ca9f24f53dp-4 },
    .{ .invc = 0x1.ca4b31f026aap-1, .logc = 0x1.476a9543891bap-3 },
    .{ .invc = 0x1.b2036576afce6p-1, .logc = 0x1.e840b4ac4e4d2p-3 },
    .{ .invc = 0x1.9c2d163a1aa2dp-1, .logc = 0x1.40645f0c6651cp-2 },
    .{ .invc = 0x1.886e6037841edp-1, .logc = 0x1.88e9c2c1b9ff8p-2 },
    .{ .invc = 0x1.767dcf5534862p-1, .logc = 0x1.ce0a44eb17bccp-2 },
};

const exp2f_table_bits = 5;

/// The bits of 2^(i/32) less (i << 52) / 32.
const exp2f_table = [1 << exp2f_table_bits]u64{
    0x3ff0000000000000,
    0x3fefd9b0d3158574,
    0x3fefb5586cf9890f,
    0x3fef9301d0125b51,
    0x3fef72b83c7d517b,
    0x3fef54873168b9aa,
    0x3fef387a6e756238,
    0x3fef1e9df51fdee1,
    0x3fef06fe0a31b715,
    0x3feef1a7373aa9cb,
    0x3feedea64c123422,
    0x3feece086061892d,
    0x3feebfdad5362a27,
    0x3feeb42b569d4f82,
    0x3feeab07dd485429,
    0x3feea47eb03a5585,
    0x3feea09e667f3bcd,
    0x3fee9f75e8ec5f74,
    0x3feea11473eb0187,
    0x3feea589994cce13,
    0x3feeace5422aa0db,
    0x3feeb737b0cdc5e5,
    0x3feec49182a3f090,
    0x3feed503b23e255d,
    0x3feee89f995ad3ad,
    0x3feeff76f2fb5e47,
    0x3fef199bdd85529c,
    0x3fef3720dcef9069,
    0x3fef5818dcfba487,
    0x3fef7c97337b9b5f,
    0x3fefa4afa2a490da,
    0x3fefd0765b6e4540,
};

/// log2 of the positive number with the bits ix.
inline fn log2fInline(ix: u32) f64 {
    const c = [5]f64{
        0x1.27616c9496e0bp-2,
        -0x1.71969a075c67ap-2,
        0x1.ec70a6ca7baddp-2,
        -0x1.7154748bef6c8p-1,
        0x1.71547652ab82bp0,
    };
    const tmp = ix -% 0x3f330000;
    const entry = log2f_table[@as(u4, @truncate(tmp >> (23 - log2f_table_bits)))];
    const top = tmp & 0xff800000;
    const z: f64 = @as(f32, @bitCast(ix -% top));
    const k: f64 = @floatFromInt(@as(i32, @bitCast(top)) >> 23);

    const r = z * entry.invc - 1.0;
    const y0 = entry.logc + k;
    const r2 = r * r;
    const q = (c[2] * r + c[3]) * r2 + (c[4] * r + y0);
    return (c[0] * r + c[1]) * (r2 * r2) + q;
}

inline fn exp2fInline(x: f64, negative: bool) f32 {
    const sign_bias: u64 = if (negative) 1 << (exp2f_table_bits + 11) else 0;
    const shift = 0x1.8p52 / @as(f64, 1 << exp2f_table_bits);
    const c = [3]f64{ 0x1.c6af84b912394p-5, 0x1.ebfce50fac4f3p-3, 0x1.62e42ff0c52d6p-1 };

    const shifted = x + shift;
    const ki = fp.toBits(shifted);
    const r = x - (shifted - shift);
    const t = exp2f_table[@as(u5, @truncate(ki))] +% ((ki +% sign_bias) << (52 - exp2f_table_bits));
    const s: f64 = @bitCast(t);
    const y = (c[0] * r + c[1]) * (r * r) + (c[2] * r + 1.0);
    return @floatCast(y * s);
}

fn pow32(x: f32, y: f32) f32 {
    var negative = false;
    var ix = fp.toBits(x);
    if (ix -% 0x00800000 >= 0x7f800000 - 0x00800000 or isSpecial(f32, fp.toBits(y))) {
        if (isSpecial(f32, fp.toBits(y)) or isSpecial(f32, ix)) return powSpecial(f32, x, y);
        // x and y are finite and not zero.
        if (fp.signBit(x)) {
            switch (parity(y)) {
                .fraction => return fp.invalid(f32),
                .odd => negative = true,
                .even => {},
            }
            ix &= 0x7fffffff;
        }
        if (ix < 0x00800000) {
            ix = fp.toBits(x * 0x1p23) & 0x7fffffff;
            ix -%= 23 << 23;
        }
    }
    const ylogx = @as(f64, y) * log2fInline(ix);
    if (@abs(ylogx) >= 126.0) {
        if (ylogx > 0x1.fffffffd1d571p+6) return fp.overflow(f32, negative);
        if (ylogx <= -150.0) return fp.underflow(f32, negative);
    }
    return exp2fInline(ylogx, negative);
}

// long double

pub fn powLong(comptime T: type, x: T, y: T) T {
    return switch (T) {
        f64 => pow64(x, y),
        f80 => r: {
            const r = pow80(x, y);
            if (fp.is_mingw) {
                if (math.isNan(r)) {
                    fp.mingwErrno(.DOM);
                } else if (math.isInf(r) and math.isFinite(x) and math.isFinite(y)) {
                    fp.mingwErrno(.RANGE);
                }
            }
            break :r r;
        },
        // No better one in musl either.
        f128 => pow64(@floatCast(x), @floatCast(y)),
        else => comptime unreachable,
    };
}

/// 2^(-i/32), rounded to f80.
const root_table = [33]f80{
    1.0000000000000000000000E0,
    9.7857206208770013448287E-1,
    9.5760328069857364691013E-1,
    9.3708381705514995065011E-1,
    9.1700404320467123175367E-1,
    8.9735453750155359320742E-1,
    8.7812608018664974155474E-1,
    8.5930964906123895780165E-1,
    8.4089641525371454301892E-1,
    8.2287773907698242225554E-1,
    8.0524516597462715409607E-1,
    7.8799042255394324325455E-1,
    7.7110541270397041179298E-1,
    7.5458221379671136985669E-1,
    7.3841307296974965571198E-1,
    7.2259040348852331001267E-1,
    7.0710678118654752438189E-1,
    6.9195494098191597746178E-1,
    6.7712777346844636413344E-1,
    6.6261832157987064729696E-1,
    6.4841977732550483296079E-1,
    6.3452547859586661129850E-1,
    6.2092890603674202431705E-1,
    6.0762367999023443907803E-1,
    5.9460355750136053334378E-1,
    5.8186242938878875689693E-1,
    5.6939431737834582684856E-1,
    5.5719337129794626814472E-1,
    5.4525386633262882960438E-1,
    5.3357020033841180906486E-1,
    5.2213689121370692017331E-1,
    5.1094857432705833910408E-1,
    5.0000000000000000000000E-1,
};

/// What is missing in every second entry.
const root_table_rest = [17]f80{
    0.0000000000000000000000E0,
    2.6176170809902549338711E-20,
    -1.0126791927256478897086E-20,
    1.3438228172316276937655E-21,
    1.2207982955417546912101E-20,
    -6.3084814358060867200133E-21,
    1.3164426894366316434230E-20,
    -1.8527916071632873716786E-20,
    1.8950325588932570796551E-20,
    1.5564775779538780478155E-20,
    6.0859793637556860974380E-21,
    -2.0208749253662532228949E-20,
    1.4966292219224761844552E-20,
    3.3540909728056476875639E-21,
    -8.6987564101742849540743E-22,
    -1.2327176863327626135542E-20,
    0.0000000000000000000000E0,
};

/// Down to a multiple of 1/32.
inline fn reduce(x: f80) f80 {
    return @floor(x * 32.0) / 32.0;
}

/// x = 2^e * 2^(-i/32) * (1 + z). The logarithm of 1 + z comes from a rational
/// function. The product with y is kept in two parts, one of them a multiple
/// of 1/32. Relative error 2.8e-20 for |y log2 x| < 1000, 5.9e-20 below 16384.
fn pow80(x_arg: f80, y: f80) f80 {
    var x = x_arg;
    if (math.isNan(x)) return if (y == 0.0) 1.0 else x;
    if (math.isNan(y)) return if (x == 1.0) 1.0 else y;
    if (x == 1.0) return 1.0; // 1**y = 1, even if y is a NaN
    if (y == 0.0) return 1.0;
    if (y == 1.0) return x;
    // For such a large y the result is 0, 1 or infinity.
    if (@abs(y) > 2.0 * (16381.0 + 64.0 + 1.0) * 0x1p63) {
        if (x == -1.0) return 1.0;
        const grows = (@abs(x) > 1.0) == (y > 0.0);
        if (math.isInf(y)) return if (grows) math.inf(f80) else 0.0;
        return if (grows) fp.overflow(f80, false) else fp.underflow(f80, false);
    }
    if (math.isPositiveInf(x)) return if (y > 0.0) x else 0.0;

    const y_floor = @floor(y);
    const y_integer = y_floor == y;
    const y_odd = y_integer and @floor(0.5 * @abs(y)) != 0.5 * @abs(y_floor);
    if (math.isNegativeInf(x)) {
        if (y > 0.0) return if (y_odd) x else -x;
        return if (y_odd) -0.0 else 0.0;
    }

    var negative = false;
    if (x <= 0.0) {
        if (x == 0.0) {
            const minus = fp.signBit(x) and y_odd;
            if (y < 0.0) return fp.divByZero(f80, minus);
            return if (minus) -0.0 else 0.0;
        }
        if (!y_integer) return fp.invalid(f80);
        negative = y_odd;
        x = -x;
    }

    if (y_integer and @floor(x) == x and @abs(y) < 32768.0) {
        const r = powInteger(x, @intFromFloat(y));
        return if (negative) -r else r;
    }

    const p = [_]f80{
        8.3319510773868690346226E-4,
        4.9000050881978028599627E-1,
        1.7500123722550302671919E0,
        1.4000100839971580279335E0,
    };
    const q = [_]f80{ 5.2500282295834889175431E0, 8.4000598057587009834666E0, 4.2000302519914740834728E0 };
    const exp2_poly = [_]f80{
        1.5089970579127659901157E-5,
        1.5402715328927013076125E-4,
        1.3333556028915671091390E-3,
        9.6181291046036762031786E-3,
        5.5504108664798463044015E-2,
        2.4022650695910062854352E-1,
        6.9314718055994530931447E-1,
    };
    const log2_e_less_1 = 0.44269504088896340735992;

    const split = math.frexp(x);
    x = split.significand;

    // Find the antilog of x in the table, by bisection.
    var i: usize = 1;
    if (x <= root_table[17]) i = 17;
    if (x <= root_table[i + 8]) i += 8;
    if (x <= root_table[i + 4]) i += 4;
    if (x <= root_table[i + 2]) i += 2;
    i = if (x >= root_table[1]) 0 else i + 1;

    // (x - a) / a, where a = root_table[i] + root_table_rest[i / 2]
    x -= root_table[i];
    x -= root_table_rest[i / 2];
    x /= root_table[i];

    // log(1 + v) = v - v**2/2 + v**3 P(v) / Q(v), then from base e to base 2
    var z = x * x;
    var w = x * (z * fp.polyDown(f80, x, &p) / fp.polyDown1(f80, x, &q));
    w = w - 0.5 * z;
    z = log2_e_less_1 * w;
    z += w;
    z += log2_e_less_1 * x;
    z += x;

    w = -@as(f80, @floatFromInt(i));
    w /= 32.0;
    w += @as(f80, @floatFromInt(split.exponent));
    // The logarithm is z + w. Multiply by y in parts.
    const ya = reduce(y);
    const yb = y - ya;
    const f = z * y + w * yb;
    const fa = reduce(f);
    const g = fa + w * ya;
    const ga = reduce(g);
    const h = (f - fa) + (g - ga);
    const ha = reduce(h);
    w = (ga + ha) * 32.0;
    if (w > 32.0 * 16384.0) return fp.overflow(f80, negative);
    if (w < -32.0 * (16384.0 + 64.0)) return fp.underflow(f80, negative);

    var e: i32 = @intFromFloat(w);
    var hb = h - ha;
    if (hb > 0.0) {
        e += 1;
        hb -= 1.0 / 32.0;
    }
    // 2**hb - 1 for hb in [-1/32, 0], then the power from the table.
    z = hb * fp.polyDown(f80, hb, &exp2_poly);
    const n = @divTrunc(e, 32) + @intFromBool(e >= 0);
    w = root_table[@intCast(32 * n - e)];
    z = w * z;
    z = z + w;
    z = scale(z, n);
    return if (negative) -z else z;
}

/// x^n by repeated multiplication, for x > 0.
fn powInteger(x_arg: f80, n_arg: i32) f80 {
    const max_log = 1.1356523406294143949492E4;
    const min_log = -1.13994985314888605586758E4;
    const ln2 = 6.9314718055994530941723E-1;

    if (n_arg == 0) return 1.0;
    var x = x_arg;
    var reciprocal = n_arg < 0;
    var n: u32 = @abs(n_arg);

    // An estimate of the logarithm of the result.
    const split = math.frexp(x);
    const lx: f80 = @floatFromInt(split.exponent);
    const e = (split.exponent - 1) * @as(i32, @intCast(n));
    var s = split.significand;
    if (e == 0 or e > 64 or e < -64) {
        s = (s - 7.0710678118654752e-1) / (s + 7.0710678118654752e-1);
        s = (2.9142135623730950 * s - 0.5 + lx) * @as(f80, @floatFromInt(n_arg)) * ln2;
    } else {
        s = ln2 * @as(f80, @floatFromInt(e));
    }
    if (s > max_log) return fp.overflow(f80, false);
    if (s < min_log) return fp.underflow(f80, false);
    // A tiny result would overflow on the way when computed as a reciprocal.
    if (s < -max_log + 2.0) {
        x = 1.0 / x;
        reciprocal = !reciprocal;
    }

    var y: f80 = if (n & 1 != 0) x else 1.0;
    var square = x;
    n >>= 1;
    while (n != 0) : (n >>= 1) {
        square *= square;
        if (n & 1 != 0) y *= square;
    }
    return if (reciprocal) 1.0 / y else y;
}

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqRel = std.testing.expectApproxEqRel;

test "pow: values" {
    inline for (.{ f32, f64, f80, f128 }) |T| {
        try expectEqual(@as(T, 1024), powT(T, 2, 10));
        try expectEqual(@as(T, 0.125), powT(T, 2, -3));
        try expectEqual(@as(T, -27), powT(T, -3, 3));
        try expectEqual(@as(T, 81), powT(T, -3, 4));
        try expectApproxEqRel(@as(T, 1.5), powT(T, 2.25, 0.5), 2 * math.floatEps(T));
    }
    try expectApproxEqRel(@as(f64, 1.4142135623730951), pow64(2, 0.5), 3e-16);
    try expectApproxEqRel(@as(f64, 2.1544346900318838), pow64(10, 1.0 / 3.0), 3e-16);
    try expectEqual(@as(f64, 1e22), pow64(10, 22));
    try expectEqual(@as(f64, 0x1p-1074), pow64(2, -1074));
    try expectEqual(@as(f64, 0x1p-537), pow64(0x1p-1074, 0.5));
    try expectEqual(@as(f32, 0x1p-149), pow32(2, -149));
    try expectApproxEqRel(@as(f32, 1.4142135), pow32(2, 0.5), 2e-7);
    try expectApproxEqRel(@as(f80, 1.41421356237309504880), pow80(2, 0.5), 2e-19);
    try expectEqual(@as(f80, 0x1p-16445), pow80(2, -16445));
    try expectApproxEqRel(@as(f80, 2.15443469003188372176), pow80(10, 0.333333333333333333333), 5e-19);
}

test "pow: special cases" {
    inline for (.{ f32, f64, f80, f128 }) |T| {
        const inf = math.inf(T);
        const nan = math.nan(T);
        try expectEqual(@as(T, 1), powT(T, nan, 0));
        try expectEqual(@as(T, 1), powT(T, 1, nan));
        try expect(math.isNan(powT(T, 2, nan)));
        try expect(math.isNan(powT(T, -2, 0.5)));
        try expectEqual(@as(T, 1), powT(T, -1, inf));
        try expectEqual(@as(T, 0), powT(T, 0.5, inf));
        try expectEqual(inf, powT(T, 0.5, -inf));
        try expectEqual(-inf, powT(T, -inf, 3));
        try expectEqual(inf, powT(T, -inf, 2));
        try expect(fp.signBit(powT(T, -inf, -3)));
        try expectEqual(-inf, powT(T, -0.0, -3));
        try expectEqual(inf, powT(T, -0.0, -2));
        try expect(fp.signBit(powT(T, -0.0, 5)));
        try expectEqual(inf, powT(T, 10, 10000));
        try expectEqual(-inf, powT(T, -10, 10001));
        try expectEqual(@as(T, 0), powT(T, 10, -10000));
    }
}

fn powT(comptime T: type, x: T, y: T) T {
    return if (T == f32) pow32(x, y) else powLong(T, x, y);
}
