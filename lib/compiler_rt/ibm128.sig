//! PowerPC: a `long double` of C that is two of `double`. The first one is the number rounded, and the second
//! what is missing. No type of Sig is that, so all of it is here: what C code calls for sums, products and
//! quotients, conversions from and to integers and IEEE's numbers of 128 bits, and complex numbers.
//!
//! The arithmetic is exact to about 106 digits: each step also computes what its rounding took away.
//! The tests run everywhere.

const std = @import("std");
const builtin = @import("builtin");
const math = std.math;
const compiler_rt = @import("../compiler_rt.sig");
const symbol = compiler_rt.symbol;

/// Numbers come and go in f1 and f2.
const wanted = compiler_rt.want_ppc_abi and builtin.object_format == .elf and builtin.target.abi.float() != .soft;

comptime {
    if (wanted) {
        symbol(&__gcc_qadd, "__gcc_qadd");
        symbol(&__gcc_qsub, "__gcc_qsub");
        symbol(&__gcc_qmul, "__gcc_qmul");
        symbol(&__gcc_qdiv, "__gcc_qdiv");
        symbol(&__fixtfdi, "__fixtfdi");
        symbol(&__fixunstfdi, "__fixunstfdi");
        symbol(&__floatditf, "__floatditf");
        symbol(&__floatunditf, "__floatunditf");
        symbol(&__powitf2, "__powitf2");
        symbol(&__extendkftf2, "__extendkftf2");
        symbol(&__trunctfkf2, "__trunctfkf2");
        if (builtin.cpu.arch.isPowerpc64()) {
            symbol(&__fixtfti, "__fixtfti");
            symbol(&__fixunstfti, "__fixunstfti");
            symbol(&__floattitf, "__floattitf");
            symbol(&__floatuntitf, "__floatuntitf");
            symbol(&fourFloats(&mulTo).call, "__multc3");
            symbol(&fourFloats(&divTo).call, "__divtc3");
        } else {
            // The address of the result is the first argument there in any case.
            symbol(&mulTo, "__multc3");
            symbol(&divTo, "__divtc3");
        }
    }
}

const Pair = extern struct {
    high: f64,
    low: f64 = 0,

    fn neg(x: Pair) Pair {
        return .{ .high = -x.high, .low = -x.low };
    }
    fn isNan(x: Pair) bool {
        return math.isNan(x.high);
    }
};

// ---- how they come back ----

const together = !wanted or (builtin.cpu.arch.isPowerpc64() and builtin.target.cCallingConvention().? == .powerpc64_elf_v2);
/// A struct of two floats is in two registers only in ELFv2. Elsewhere the second one is put in f2 when
/// nothing else is left to do.
const Result = if (together) Pair else f64;
inline fn give(x: Pair) Result {
    if (together) return x;
    const high = x.high;
    asm volatile (""
        :
        : [low] "{f2}" (x.low),
    );
    return high;
}

fn __gcc_qadd(a: f64, b: f64, c: f64, d: f64) callconv(.c) Result {
    return give(add(.{ .high = a, .low = b }, .{ .high = c, .low = d }));
}
fn __gcc_qsub(a: f64, b: f64, c: f64, d: f64) callconv(.c) Result {
    return give(add(.{ .high = a, .low = b }, .{ .high = -c, .low = -d }));
}
fn __gcc_qmul(a: f64, b: f64, c: f64, d: f64) callconv(.c) Result {
    return give(mul(.{ .high = a, .low = b }, .{ .high = c, .low = d }));
}
fn __gcc_qdiv(a: f64, b: f64, c: f64, d: f64) callconv(.c) Result {
    return give(div(.{ .high = a, .low = b }, .{ .high = c, .low = d }));
}
fn __powitf2(a: f64, b: f64, n: i32) callconv(.c) Result {
    return give(powi(.{ .high = a, .low = b }, n));
}
fn __fixtfdi(a: f64, b: f64) callconv(.c) i64 {
    return toInt(i64, .{ .high = a, .low = b });
}
fn __fixunstfdi(a: f64, b: f64) callconv(.c) u64 {
    return toInt(u64, .{ .high = a, .low = b });
}
fn __fixtfti(a: f64, b: f64) callconv(.c) i128 {
    return toInt(i128, .{ .high = a, .low = b });
}
fn __fixunstfti(a: f64, b: f64) callconv(.c) u128 {
    return toInt(u128, .{ .high = a, .low = b });
}
fn __floatditf(x: i64) callconv(.c) Result {
    return give(fromInt(x));
}
fn __floatunditf(x: u64) callconv(.c) Result {
    return give(fromInt(x));
}
fn __floattitf(x: i128) callconv(.c) Result {
    return give(fromInt(x));
}
fn __floatuntitf(x: u128) callconv(.c) Result {
    return give(fromInt(x));
}
/// `x` as every function of Sig has it, which is how the C front end calls this.
fn __extendkftf2(x: compiler_rt.f128.Abi) callconv(.c) Result {
    return give(fromIeee(compiler_rt.f128.fromAbi(x)));
}
fn __trunctfkf2(a: f64, b: f64) callconv(.c) compiler_rt.f128.Abi {
    return compiler_rt.f128.toAbi(toIeee(.{ .high = a, .low = b }));
}

const Four = [4]f64;
const FourTo = fn (*Four, f64, f64, f64, f64, f64, f64, f64, f64) callconv(.c) void;
fn mulTo(to: *Four, a: f64, a2: f64, b: f64, b2: f64, c: f64, c2: f64, d: f64, d2: f64) callconv(.c) void {
    const r = mulComplex(.{ .high = a, .low = a2 }, .{ .high = b, .low = b2 }, .{ .high = c, .low = c2 }, .{ .high = d, .low = d2 });
    to.* = .{ r[0].high, r[0].low, r[1].high, r[1].low };
}
fn divTo(to: *Four, a: f64, a2: f64, b: f64, b2: f64, c: f64, c2: f64, d: f64, d2: f64) callconv(.c) void {
    const r = divComplex(.{ .high = a, .low = a2 }, .{ .high = b, .low = b2 }, .{ .high = c, .low = c2 }, .{ .high = d, .low = d2 });
    to.* = .{ r[0].high, r[0].low, r[1].high, r[1].low };
}
/// 64 bits: the result is in f1 to f4, which no type of Sig is. The arguments stay where they are; behind the
/// header and the nine words of the call is room for the result.
fn fourFloats(comptime f: *const FourTo) type {
    return struct {
        fn call() callconv(.naked) void {
            if (together) asm volatile (
                \\ mflr 0
                \\ std 0, 16(1)
                \\ stdu 1, -144(1)
                \\ addi 3, 1, 104
                \\ bl %[f]
                \\ nop
                \\ lfd 1, 104(1)
                \\ lfd 2, 112(1)
                \\ lfd 3, 120(1)
                \\ lfd 4, 128(1)
                \\ addi 1, 1, 144
                \\ ld 0, 16(1)
                \\ mtlr 0
                \\ blr
                :
                : [f] "X" (f),
            ) else asm volatile (
                \\ mflr 0
                \\ std 0, 16(1)
                \\ stdu 1, -160(1)
                \\ addi 3, 1, 120
                \\ bl %[f]
                \\ nop
                \\ lfd 1, 120(1)
                \\ lfd 2, 128(1)
                \\ lfd 3, 136(1)
                \\ lfd 4, 144(1)
                \\ addi 1, 1, 160
                \\ ld 0, 16(1)
                \\ mtlr 0
                \\ blr
                :
                : [f] "X" (f),
            );
        }
    };
}

// ---- arithmetic ----

/// `a` + `b` where `a` is the larger one, and what rounding took away.
fn quick(a: f64, b: f64) Pair {
    const s = a + b;
    if (!math.isFinite(s)) return .{ .high = s };
    return .{ .high = s, .low = b - (s - a) };
}
/// The same for any two.
fn exact(a: f64, b: f64) Pair {
    const s = a + b;
    const t = s - a;
    return .{ .high = s, .low = (a - (s - t)) + (b - t) };
}
fn add(a: Pair, b: Pair) Pair {
    const s = exact(a.high, b.high);
    if (!math.isFinite(s.high)) return .{ .high = s.high };
    const t = exact(a.low, b.low);
    const u = quick(s.high, s.low + t.high);
    if (u.high == 0) return .{ .high = s.high + t.high };
    return quick(u.high, u.low + t.low);
}
fn mul(a: Pair, b: Pair) Pair {
    const p = a.high * b.high;
    if (p == 0 or !math.isFinite(p)) return .{ .high = p };
    return quick(p, @mulAdd(f64, a.high, b.high, -p) + (a.high * b.low + a.low * b.high));
}
fn div(a: Pair, b: Pair) Pair {
    const first = a.high / b.high;
    if (first == 0 or !math.isFinite(first) or !math.isFinite(b.high)) return .{ .high = first };
    // What is left, twice.
    var r = add(a, mul(b, .{ .high = -first }));
    if (!math.isFinite(r.high)) return .{ .high = first };
    const second = r.high / b.high;
    r = add(r, mul(b, .{ .high = -second }));
    const third = r.high / b.high;
    return add(quick(first, second), .{ .high = third });
}
fn powi(a: Pair, n: i32) Pair {
    var x = a;
    var k: u32 = @abs(n);
    var r: Pair = .{ .high = 1 };
    while (true) {
        if (k & 1 != 0) r = mul(r, x);
        k >>= 1;
        if (k == 0) break;
        x = mul(x, x);
    }
    return if (n < 0) div(.{ .high = 1 }, r) else r;
}

// ---- conversions ----

/// Toward zero; what does not fit is the nearest one, and what is no number 0.
fn toInt(comptime I: type, x: Pair) I {
    const info = @typeInfo(I).int;
    const U = @Int(.unsigned, info.bits);
    if (x.isNan()) return 0;
    const negative = x.high < 0;
    const high = @abs(x.high);
    const low = if (negative) -x.low else x.low;
    const whole = @trunc(high);
    // The second one only counts where the first has no fraction: it is smaller than that.
    const rest = if (whole == high) @floor(low) else 0;
    const limit: f64 = comptime math.ldexp(@as(f64, 1), info.bits);
    const max: U = math.maxInt(U);
    const size: U = if (whole >= limit)
        (if (whole == limit and rest < 0) 0 -% @as(U, @intFromFloat(-rest)) else max)
    else if (rest < 0) @as(U, @intFromFloat(whole)) -% @as(U, @intFromFloat(-rest)) else @as(U, @intFromFloat(whole)) +% @as(U, @intFromFloat(rest));
    if (info.signedness == .unsigned) return if (negative) 0 else size;
    const half: U = 1 << (info.bits - 1);
    if (negative) return if (size >= half) math.minInt(I) else -@as(I, @intCast(size));
    return if (size >= half) math.maxInt(I) else @intCast(size);
}
/// `x` in pieces of 32 bits, each of which a `double` has with all its digits.
fn fromInt(x: anytype) Pair {
    const I = @TypeOf(x);
    const bits = @typeInfo(I).int.bits;
    var r: Pair = .{ .high = 0 };
    comptime var k = bits;
    inline while (k != 0) {
        k -= 32;
        // The upper one has the sign.
        const piece: f64 = if (k == bits - 32) @floatFromInt(@as(@Int(@typeInfo(I).int.signedness, 32), @intCast(x >> k))) else @floatFromInt(@as(u32, @truncate(@as(@Int(.unsigned, bits), @bitCast(x)) >> k)));
        r = add(r, .{ .high = piece * comptime math.ldexp(@as(f64, 1), k) });
    }
    return r;
}
fn fromIeee(x: f128) Pair {
    const high: f64 = @floatCast(x);
    if (!math.isFinite(high)) return .{ .high = high };
    return quick(high, @floatCast(x - high));
}
fn toIeee(x: Pair) f128 {
    if (!math.isFinite(x.high) or x.low == 0) return x.high;
    return @as(f128, x.high) + x.low;
}

// ---- complex numbers: the C standard, annex G ----

fn sign(x: f64, of: f64) f64 {
    return math.copysign(x, of);
}
/// 1 or 0 with the sign of `x`: whether it is infinite.
fn boxed(x: f64) f64 {
    return sign(if (math.isInf(x)) 1 else 0, x);
}
fn zeroed(x: f64) f64 {
    return if (math.isNan(x)) sign(0, x) else x;
}
/// (a + bi) * (c + di)
fn mulComplex(a: Pair, b: Pair, c: Pair, d: Pair) [2]Pair {
    const ac = mul(a, c);
    const bd = mul(b, d);
    const ad = mul(a, d);
    const bc = mul(b, c);
    const re = add(ac, bd.neg());
    const im = add(ad, bc);
    if (!re.isNan() or !im.isNan()) return .{ re, im };
    // Perhaps there was an infinity, which is one in the result.
    var w = a.high;
    var x = b.high;
    var y = c.high;
    var z = d.high;
    var again = false;
    if (math.isInf(w) or math.isInf(x)) {
        w = boxed(w);
        x = boxed(x);
        y = zeroed(y);
        z = zeroed(z);
        again = true;
    }
    if (math.isInf(y) or math.isInf(z)) {
        y = boxed(y);
        z = boxed(z);
        w = zeroed(w);
        x = zeroed(x);
        again = true;
    }
    if (!again and (math.isInf(ac.high) or math.isInf(bd.high) or math.isInf(ad.high) or math.isInf(bc.high))) {
        w = zeroed(w);
        x = zeroed(x);
        y = zeroed(y);
        z = zeroed(z);
        again = true;
    }
    if (!again) return .{ re, im };
    return .{ .{ .high = math.inf(f64) * (w * y - x * z) }, .{ .high = math.inf(f64) * (w * z + x * y) } };
}
/// (a + bi) / (c + di)
fn divComplex(a: Pair, b: Pair, c0: Pair, d0: Pair) [2]Pair {
    var c = c0;
    var d = d0;
    const most = @max(@abs(c.high), @abs(d.high));
    var by: i32 = 0;
    if (most != 0 and math.isFinite(most)) {
        // So that the squares are no larger or smaller than any number.
        by = -math.ilogb(most);
        c = scaled(c, by);
        d = scaled(d, by);
    }
    const under = add(mul(c, c), mul(d, d));
    const re = scaled(div(add(mul(a, c), mul(b, d)), under), by);
    const im = scaled(div(add(mul(b, c), mul(a, d).neg()), under), by);
    if (!re.isNan() or !im.isNan()) return .{ re, im };
    const inf = math.inf(f64);
    if (under.high == 0 and (!a.isNan() or !b.isNan())) return .{ .{ .high = sign(inf, c.high) * a.high }, .{ .high = sign(inf, c.high) * b.high } };
    if ((math.isInf(a.high) or math.isInf(b.high)) and math.isFinite(c.high) and math.isFinite(d.high)) {
        const w = boxed(a.high);
        const x = boxed(b.high);
        return .{ .{ .high = inf * (w * c.high + x * d.high) }, .{ .high = inf * (x * c.high - w * d.high) } };
    }
    if (math.isInf(most) and math.isFinite(a.high) and math.isFinite(b.high)) {
        const y = boxed(c.high);
        const z = boxed(d.high);
        return .{ .{ .high = 0 * (a.high * y + b.high * z) }, .{ .high = 0 * (b.high * y - a.high * z) } };
    }
    return .{ re, im };
}
fn scaled(x: Pair, by: i32) Pair {
    return .{ .high = math.scalbn(x.high, by), .low = math.scalbn(x.low, by) };
}

// ---- tests ----

const testing = std.testing;
/// `x` is what the exact number is, but for the last digits of 106.
fn near(want: f128, x: Pair) !void {
    try testing.expect(@abs(toIeee(x) - want) <= @abs(want) * 0x1p-102);
    // The first one is all of it, rounded.
    try testing.expectEqual(x.high, x.high + x.low);
}

test "sums, products and quotients" {
    const third: f128 = 1.0 / @as(f128, 3.0);
    const seventh: f128 = -1.0e10 / @as(f128, 7.0);
    const numbers = [_]f128{ 1, third, seventh, 1.0e300 * third, 1.0e-200 * seventh, 0x1p60 + 0x1p-40, -3 };
    for (numbers) |x| for (numbers) |y| {
        const a = fromIeee(x);
        const b = fromIeee(y);
        if (x != -y) try near(toIeee(a) + toIeee(b), add(a, b));
        const p = x * y;
        if (@abs(p) < 1.0e300 and @abs(p) > 1.0e-250) try near(toIeee(a) * toIeee(b), mul(a, b));
        const q = x / y;
        if (@abs(q) < 1.0e300 and @abs(q) > 1.0e-250) try near(toIeee(a) / toIeee(b), div(a, b));
    };
    const one: Pair = .{ .high = 1 };
    const inf = math.inf(f64);
    try testing.expectEqual(@as(f64, 0), add(one, one.neg()).high);
    try testing.expectEqual(inf, add(.{ .high = inf }, one).high);
    try testing.expectEqual(inf, div(one, .{ .high = 0 }).high);
    try testing.expectEqual(@as(f64, 0), div(one, .{ .high = inf }).high);
    try testing.expect(mul(.{ .high = inf }, .{ .high = 0 }).isNan());
    try near(1.0 / @as(f128, 1024), powi(.{ .high = 2 }, -10));
    try near(third * third * third, powi(fromIeee(third), 3));
}

test "integers" {
    try testing.expectEqual(@as(i64, 2), toInt(i64, .{ .high = 3, .low = -0x1p-60 }));
    try testing.expectEqual(@as(i64, -2), toInt(i64, .{ .high = -3, .low = 0x1p-60 }));
    try testing.expectEqual(@as(i64, 3), toInt(i64, .{ .high = 3.5, .low = -0x1p-60 }));
    try testing.expectEqual(@as(i64, math.maxInt(i64)), toInt(i64, .{ .high = 0x1p63, .low = -1 }));
    try testing.expectEqual(@as(i64, math.maxInt(i64)), toInt(i64, .{ .high = 0x1p70 }));
    try testing.expectEqual(@as(i64, math.minInt(i64)), toInt(i64, .{ .high = -0x1p63 }));
    try testing.expectEqual(@as(u64, math.maxInt(u64)), toInt(u64, .{ .high = 0x1p64, .low = -1 }));
    try testing.expectEqual(@as(u64, 0), toInt(u64, .{ .high = -5 }));
    inline for (.{ i64, u64, i128, u128 }) |I| {
        for ([_]I{ 0, 1, 12345678901234567, math.maxInt(I), math.minInt(I), math.maxInt(I) / 3 }) |x| {
            const back = toInt(I, fromInt(x));
            // 106 digits, and those of a number of 64 bits are all there.
            const lost = @max(back, x) - @min(back, x);
            try testing.expect(lost <= if (@typeInfo(I).int.bits == 64) 0 else (@as(I, 1) << 24));
        }
    }
}

test "complex numbers" {
    const a: Pair = .{ .high = 3 };
    const b: Pair = .{ .high = -4 };
    const c: Pair = .{ .high = 1 };
    const d: Pair = .{ .high = 2 };
    const p = mulComplex(a, b, c, d);
    try near(11, p[0]);
    try near(2, p[1]);
    const q = divComplex(p[0], p[1], c, d);
    try near(3, q[0]);
    try near(-4, q[1]);
    const huge = divComplex(.{ .high = 0x1p1000 }, .{ .high = 0 }, .{ .high = 0x1p1000 }, .{ .high = 0x1p1000 });
    try near(0.5, huge[0]);
    try near(-0.5, huge[1]);
    const inf = math.inf(f64);
    try testing.expect(math.isInf(mulComplex(.{ .high = inf }, .{ .high = math.nan(f64) }, c, d)[0].high));
    try testing.expect(math.isInf(divComplex(a, b, .{ .high = 0 }, .{ .high = 0 })[0].high));
    try testing.expectEqual(@as(f64, 0), @abs(divComplex(a, b, .{ .high = inf }, .{ .high = 0 })[0].high));
}
