//! Reading numbers from a stream: what the scanf functions and the strto* functions have in common.
//!
//! The stream is a real one, or a string: then `buf` and `rpos` point to its text and `rend` to the last
//! address. `limit` comes first and sets how many characters may be read, 0 for all. `next`, `back` and
//! `taken` work until something else uses the stream. A real stream can go back by one character, a
//! string by all.

const builtin = @import("builtin");
const std = @import("std");
const math = std.math;
const symbol = @import("../../c.sig").symbol;
const io = @import("impl.sig");
const FILE = io.FILE;
const off_t = io.off_t;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&limit, "__shlim");
        symbol(&refill, "__shgetc");
        symbol(&scanInteger, "__intscan");
        symbol(&scanFloat, "__floatscan");
    }
}

fn ahead(f: *const FILE) off_t {
    return @as(isize, @bitCast(io.distance(f.rend, f.rpos)));
}

/// What `shcnt` has to be, for `taken` to give `count`.
fn setTaken(f: *FILE, count: off_t) void {
    f.shcnt = count + @as(isize, @bitCast(io.distance(f.buf, f.rpos)));
}

pub fn limit(f: *FILE, most: off_t) callconv(.c) void {
    f.shlim = most;
    setTaken(f, 0);
    f.shend = if (most != 0 and ahead(f) > most) f.rpos + @as(usize, @intCast(most)) else f.rend;
}

pub inline fn taken(f: *const FILE) off_t {
    return f.shcnt + @as(isize, @bitCast(io.distance(f.rpos, f.buf)));
}

/// -1 at the end and at the limit.
pub inline fn next(f: *FILE) c_int {
    if (f.rpos == f.shend) return refill(f);
    const byte = f.rpos.*;
    f.rpos += 1;
    return byte;
}

/// Undoes `next`. After -1 there is nothing to undo.
pub inline fn back(f: *FILE) void {
    if (f.shlim >= 0) f.rpos -= 1;
}

fn refill(f: *FILE) callconv(.c) c_int {
    const count = taken(f);
    const char = if (f.shlim != 0 and count >= f.shlim) io.eof else io.underflow(f);
    if (char < 0) {
        setTaken(f, count);
        f.shend = f.rpos;
        f.shlim = -1;
        return io.eof;
    }
    const left = f.shlim - (count + 1);
    f.shend = if (f.shlim != 0 and ahead(f) > left) f.rpos + @as(usize, @intCast(left)) else f.rend;
    setTaken(f, count + 1);
    // A stream without a buffer: `back` has to find the character.
    if (@intFromPtr(f.rpos) <= @intFromPtr(f.buf)) (f.rpos - 1).* = @intCast(char);
    return char;
}

pub fn isSpace(char: c_int) bool {
    return char == ' ' or (char >= '\t' and char <= '\r');
}

fn isDigit(char: c_int) bool {
    return char >= '0' and char <= '9';
}

/// The value in base 36, or 255.
fn digitValue(char: c_int) u8 {
    return switch (char) {
        '0'...'9' => @intCast(char - '0'),
        'a'...'z' => @intCast(char - 'a' + 10),
        'A'...'Z' => @intCast(char - 'A' + 10),
        else => 255,
    };
}

/// As `strtoull`, for results up to `most`. That is the largest number of an unsigned type, or the
/// magnitude of the smallest number of a signed one. `goes_back` is for strings: after "0x" without a
/// digit, the "0" is the number.
pub fn scanInteger(f: *FILE, given_base: c_uint, goes_back: c_int, most: c_ulonglong) callconv(.c) c_ulonglong {
    var base: u64 = given_base;
    if (base > 36 or base == 1) {
        io.fail(.INVAL);
        return 0;
    }
    var char = next(f);
    while (isSpace(char)) char = next(f);
    var negative = false;
    if (char == '+' or char == '-') {
        negative = char == '-';
        char = next(f);
    }
    if ((base == 0 or base == 16) and char == '0') {
        char = next(f);
        if ((char | 32) == 'x') {
            char = next(f);
            if (digitValue(char) >= 16) {
                back(f);
                if (goes_back != 0) back(f) else limit(f, 0);
                return 0;
            }
            base = 16;
        } else if (base == 0) base = 8;
    } else {
        if (base == 0) base = 10;
        if (digitValue(char) >= base) {
            back(f);
            limit(f, 0);
            io.fail(.INVAL);
            return 0;
        }
    }

    var value: u64 = 0;
    var too_large = false;
    while (true) : (char = next(f)) {
        const digit = digitValue(char);
        if (digit >= base) break;
        const product = @mulWithOverflow(value, base);
        const sum = @addWithOverflow(product[0], @as(u64, digit));
        if (product[1] != 0 or sum[1] != 0) too_large = true;
        if (!too_large) value = sum[0];
    }
    back(f);

    const is_signed = (most & 1) == 0;
    if (too_large) {
        value = most;
        if (!is_signed) negative = false;
        io.fail(.RANGE);
    }
    if (value >= most) {
        if (is_signed and !negative) {
            io.fail(.RANGE);
            return most - 1;
        }
        if (value > most) {
            io.fail(.RANGE);
            return most;
        }
    }
    return if (negative) 0 -% value else value;
}

// --------------------------------------------------------------------------------- Floating point

const Long = @import("printf.sig").Long;
const long_bits = math.floatFractionalBits(Long) + 1;
const billion = 1_000_000_000;

/// The type of the result: how many bits it has, and the exponent of its smallest number.
const Target = struct {
    bits: i32,
    min_exponent: i32,
    goes_back: bool,

    fn of(comptime T: type, goes_back: bool) Target {
        const bits = math.floatFractionalBits(T) + 1;
        return .{ .bits = bits, .min_exponent = math.floatExponentMin(T) + 1 - bits, .goes_back = goes_back };
    }

    /// Numbers are smaller than 2 to this power.
    fn maxExponent(t: Target) i32 {
        return 3 - t.min_exponent - t.bits;
    }
};

fn power(exponent: i32) Long {
    return math.ldexp(@as(Long, 1), exponent);
}

/// Too large and too small numbers, computed so that the rounding mode and the exception flags are right.
fn tooLarge(sign: Long) Long {
    io.fail(.RANGE);
    return sign * math.floatMax(Long) * math.floatMax(Long);
}

fn tooSmall(sign: Long) Long {
    io.fail(.RANGE);
    return sign * math.floatMin(Long) * math.floatMin(Long);
}

fn nothing(f: *FILE) Long {
    limit(f, 0);
    return 0;
}

/// The exponent behind the letter, or null.
fn scanExponent(f: *FILE, goes_back: bool) ?i64 {
    var char = next(f);
    var negative = false;
    if (char == '+' or char == '-') {
        negative = char == '-';
        char = next(f);
        if (!isDigit(char) and goes_back) back(f);
    }
    if (!isDigit(char)) {
        back(f);
        return null;
    }
    var value: i64 = 0;
    while (isDigit(char)) : (char = next(f)) {
        if (value < math.maxInt(i64) / 100) value = value * 10 + (char - '0');
    }
    back(f);
    return if (negative) -value else value;
}

/// The largest number of `long_bits` bits, in words of 9 digits.
const full = switch (long_bits) {
    53 => [_]u32{ 9007199, 254740991 },
    64 => [_]u32{ 18, 446744073, 709551615 },
    113 => [_]u32{ 10384593, 717069655, 257060992, 658440191 },
    else => unreachable,
};

const powers_of_ten = [_]u32{ 1, 10, 100, 1000, 10000, 100000, 1000000, 10000000, 100000000, billion };

/// musl's method: the digits are words of 9 in a ring, which is multiplied and divided by powers of 2
/// until the part before the point has exactly `long_bits` bits.
fn scanDecimal(f: *FILE, first: c_int, target: Target, sign: Long) Long {
    const size = if (long_bits == 53) 128 else 2048;
    const mask = size - 1;
    var x: [size]u32 = undefined;
    var char = first;

    // `digits` counts from the first one that is not 0. The point is behind `point` of them.
    var digits: i64 = 0;
    var point: i64 = 0;
    var last_nonzero: i64 = 0;
    var found = false;
    var found_point = false;

    while (char == '0') : (char = next(f)) found = true;
    if (char == '.') {
        found_point = true;
        char = next(f);
        while (char == '0') : (char = next(f)) {
            found = true;
            point -= 1;
        }
    }
    x[0] = 0;
    var k: usize = 0;
    var in_word: usize = 0;
    while (isDigit(char) or char == '.') : (char = next(f)) {
        if (char == '.') {
            if (found_point) break;
            found_point = true;
            point = digits;
            continue;
        }
        const digit: u32 = @intCast(char - '0');
        digits += 1;
        if (k < size - 3) {
            found = true;
            if (digit != 0) last_nonzero = digits;
            x[k] = if (in_word != 0) x[k] * 10 + digit else digit;
            in_word += 1;
            if (in_word == 9) {
                k += 1;
                in_word = 0;
            }
        } else if (digit != 0) {
            // So far behind only matters that something is there.
            last_nonzero = (size - 4) * 9;
            x[size - 4] |= 1;
        }
    }
    if (!found_point) point = digits;

    if (found and (char | 32) == 'e') {
        if (scanExponent(f, target.goes_back)) |exponent| {
            point += exponent;
        } else {
            if (!target.goes_back) return nothing(f);
            back(f);
        }
    } else if (char >= 0) back(f);
    if (!found) {
        io.fail(.INVAL);
        return nothing(f);
    }

    if (x[0] == 0) return sign * 0;
    var bits = target.bits;
    if (point == digits and digits < 10 and (bits > 30 or (x[0] >> @intCast(bits)) == 0))
        return sign * @as(Long, @floatFromInt(x[0]));
    if (point > @divTrunc(-target.min_exponent, 2)) return tooLarge(sign);
    if (point < target.min_exponent - 2 * long_bits) return tooSmall(sign);

    if (in_word != 0) {
        x[k] *= powers_of_ten[9 - in_word];
        k += 1;
    }
    var a: usize = 0;
    var z: usize = k;
    var e2: i32 = 0;
    var rp: i32 = @intCast(point);

    // Few digits need one exact operation.
    if (last_nonzero < 9 and last_nonzero <= rp and rp < 18) {
        const value = sign * @as(Long, @floatFromInt(x[0]));
        if (rp == 9) return value;
        // Not if the quotient would be rounded twice: to `Long` and then to the result.
        if (rp < 9 and (bits == long_bits or bits + 31 < long_bits)) {
            return value / @as(Long, @floatFromInt(powers_of_ten[@intCast(9 - rp)]));
        }
        const room = bits - 3 * (rp - 9);
        if (rp > 9 and (room > 30 or (room >= 0 and (x[0] >> @intCast(room)) == 0)))
            return value * @as(Long, @floatFromInt(powers_of_ten[@intCast(rp - 9)]));
    }

    while (x[z - 1] == 0) z -= 1;

    // The point between two words.
    const inside = @mod(rp, 9);
    if (inside != 0) {
        const unit = powers_of_ten[@intCast(9 - inside)];
        var carry: u32 = 0;
        k = a;
        while (k != z) : (k += 1) {
            const rest = x[k] % unit;
            x[k] = x[k] / unit + carry;
            carry = billion / unit * rest;
            if (k == a and x[k] == 0) {
                a += 1;
                rp -= 9;
            }
        }
        if (carry != 0) {
            x[z] = carry;
            z += 1;
        }
        rp += 9 - inside;
    }

    // Too few bits before the point.
    const whole = 9 * full.len;
    while (rp < whole or (rp == whole and x[a] < full[0])) {
        var carry: u32 = 0;
        e2 -= 29;
        k = (z -% 1) & mask;
        while (true) : (k = (k -% 1) & mask) {
            const product = (@as(u64, x[k]) << 29) + carry;
            x[k] = @intCast(product % billion);
            carry = @intCast(product / billion);
            if (k == ((z -% 1) & mask) and k != a and x[k] == 0) z = k;
            if (k == a) break;
        }
        if (carry != 0) {
            rp += 9;
            a = (a -% 1) & mask;
            if (a == z) {
                // The ring is full: the last word goes into the one before it.
                z = (z -% 1) & mask;
                x[(z -% 1) & mask] |= x[z];
            }
            x[a] = carry;
        }
    }

    // Too many.
    while (rp != whole or !fits(&x, a, z, mask)) {
        const shift: u5 = if (rp > 9 + whole) 9 else 1;
        e2 += shift;
        var carry: u32 = 0;
        k = a;
        while (k != z) : (k = (k + 1) & mask) {
            const rest = x[k] & ((@as(u32, 1) << shift) - 1);
            x[k] = (x[k] >> shift) + carry;
            carry = (@as(u32, billion) >> shift) * rest;
            if (k == a and x[k] == 0) {
                a = (a + 1) & mask;
                rp -= 9;
            }
        }
        if (carry != 0) {
            if (((z + 1) & mask) != a) {
                x[z] = carry;
                z = (z + 1) & mask;
            } else x[(z -% 1) & mask] |= 1;
        }
    }

    var y: Long = 0;
    for (0..full.len) |i| {
        const at = (a + i) & mask;
        if (at == z) {
            x[z] = 0;
            z = (z + 1) & mask;
        }
        y = billion * y + @as(Long, @floatFromInt(x[at]));
    }
    y *= sign;

    var denormal = false;
    if (bits > long_bits + e2 - target.min_exponent) {
        bits = @max(long_bits + e2 - target.min_exponent, 0);
        denormal = true;
    }

    // Move out the bits that the result has no room for. Adding them to a large number rounds, once.
    var bias: Long = 0;
    var low: Long = 0;
    if (bits < long_bits) {
        bias = math.copysign(power(2 * long_bits - bits - 1), y);
        low = @rem(y, power(long_bits - bits));
        y -= low;
        y += bias;
    }

    // What follows is below 1 and only matters as less than a half, a half, or more.
    const tail = (a + full.len) & mask;
    if (tail != z) {
        const is_last = ((tail + 1) & mask) == z;
        const part: Long = if (x[tail] > billion / 2)
            0.75
        else if (x[tail] == billion / 2)
            (if (is_last) 0.5 else 0.75)
        else if (x[tail] != 0 or !is_last)
            0.25
        else
            0;
        if (part != 0) {
            low += part * sign;
            // If `low` had no room for that, its last bit says it.
            if (long_bits - bits >= 2 and @rem(low, 1) == 0) low += sign;
        }
    }
    y += low;
    y -= bias;

    const top = e2 + long_bits;
    const max_exponent = target.maxExponent();
    if (top < 0 or top > max_exponent - 5) {
        if (@abs(y) >= comptime power(long_bits)) {
            if (denormal and bits == top - target.min_exponent) denormal = false;
            y *= 0.5;
            e2 += 1;
        }
        if (e2 + long_bits > max_exponent or (denormal and low != 0)) io.fail(.RANGE);
    }
    return math.ldexp(y, e2);
}

/// Whether the words at `a` are at most `full`.
fn fits(x: []const u32, a: usize, z: usize, mask: usize) bool {
    for (full, 0..) |most, i| {
        const at = (a + i) & mask;
        if (at == z or x[at] < most) return true;
        if (x[at] > most) return false;
    }
    return true;
}

fn scanHex(f: *FILE, target: Target, sign: Long) Long {
    // The first 8 digits, and the others as a fraction.
    var x: u32 = 0;
    var y: Long = 0;
    var scale: Long = 1;
    var has_tail = false;
    var found = false;
    var found_point = false;
    var digits: i64 = 0;
    var point: i64 = 0;

    var char = next(f);
    while (char == '0') : (char = next(f)) found = true;
    if (char == '.') {
        found_point = true;
        char = next(f);
        while (char == '0') : (char = next(f)) {
            found = true;
            point -= 1;
        }
    }
    while (true) : (char = next(f)) {
        if (char == '.') {
            if (found_point) break;
            found_point = true;
            point = digits;
            continue;
        }
        const digit = digitValue(char);
        if (digit >= 16) break;
        found = true;
        if (digits < 8) {
            x = x * 16 + digit;
        } else if (digits < (long_bits + 3) / 4 + 1) {
            scale /= 16;
            y += @as(Long, @floatFromInt(digit)) * scale;
        } else if (digit != 0 and !has_tail) {
            y += 0.5 * scale;
            has_tail = true;
        }
        digits += 1;
    }
    if (!found) {
        back(f);
        if (target.goes_back) {
            back(f);
            if (found_point) back(f);
        } else limit(f, 0);
        return sign * 0;
    }
    if (!found_point) point = digits;
    while (digits < 8) : (digits += 1) x *= 16;

    var exponent: i64 = 0;
    if ((char | 32) == 'p') {
        if (scanExponent(f, target.goes_back)) |given| {
            exponent = given;
        } else {
            if (!target.goes_back) return nothing(f);
            back(f);
        }
    } else back(f);
    exponent += 4 * point - 32;

    if (x == 0) return sign * 0;
    if (exponent > -target.min_exponent) return tooLarge(sign);
    if (exponent < target.min_exponent - 2 * long_bits) return tooSmall(sign);
    var e2: i32 = @intCast(exponent);

    while (x < 0x80000000) {
        x *= 2;
        y *= 2;
        if (y >= 1) {
            x += 1;
            y -= 1;
        }
        e2 -= 1;
    }

    const bits = @min(target.bits, @max(32 + e2 - target.min_exponent, 0));
    var bias: Long = 0;
    if (bits < long_bits) bias = math.copysign(power(32 + long_bits - bits - 1), sign);
    if (bits < 32 and y != 0 and (x & 1) == 0) {
        x += 1;
        y = 0;
    }
    y = bias + sign * @as(Long, @floatFromInt(x)) + sign * y;
    y -= bias;

    const top = e2 + 32 + @intFromBool(@abs(y) >= comptime power(32));
    if (y == 0 or top > target.maxExponent()) io.fail(.RANGE);
    return math.ldexp(y, e2);
}

/// As `strtof` (`precision` 0), `strtod` (1) or `strtold` (2); rounded to that type.
pub fn scanFloat(f: *FILE, precision: c_int, goes_back: c_int) callconv(.c) c_longdouble {
    const is_string = goes_back != 0;
    const target: Target = switch (precision) {
        0 => .of(f32, is_string),
        1 => .of(f64, is_string),
        2 => .of(Long, is_string),
        else => return 0,
    };
    return @floatCast(scanAny(f, target));
}

fn scanAny(f: *FILE, target: Target) Long {
    var char = next(f);
    while (isSpace(char)) char = next(f);
    var sign: Long = 1;
    if (char == '+' or char == '-') {
        if (char == '-') sign = -1;
        char = next(f);
    }

    var n: usize = 0;
    while (n < 8 and (char | 32) == "infinity"[n]) : (n += 1) {
        if (n < 7) char = next(f);
    }
    if (n == 3 or n == 8 or (n > 3 and target.goes_back)) {
        if (n != 8) {
            back(f);
            if (target.goes_back) for (3..n) |_| back(f);
        }
        return sign * math.inf(Long);
    }
    if (n == 0) {
        while (n < 3 and (char | 32) == "nan"[n]) : (n += 1) {
            if (n < 2) char = next(f);
        }
    }
    if (n == 3) {
        const nan = math.nan(Long);
        if (next(f) != '(') {
            back(f);
            return nan;
        }
        n = 1;
        while (true) : (n += 1) {
            char = next(f);
            if (digitValue(char) < 36 or char == '_') continue;
            if (char == ')') return nan;
            back(f);
            if (!target.goes_back) {
                io.fail(.INVAL);
                return nothing(f);
            }
            for (0..n) |_| back(f);
            return nan;
        }
    }
    if (n != 0) {
        back(f);
        io.fail(.INVAL);
        return nothing(f);
    }

    if (char == '0') {
        char = next(f);
        if ((char | 32) == 'x') return scanHex(f, target, sign);
        back(f);
        char = '0';
    }
    return scanDecimal(f, char, target, sign);
}

// ------------------------------------------------------------------------------------------ Tests

fn testString(text: [*:0]const u8) FILE {
    var f: FILE = .{ .buf = @constCast(text), .rpos = @constCast(text), .rend = @ptrFromInt(math.maxInt(usize)) };
    limit(&f, 0);
    return f;
}

fn expectDecimal(comptime T: type, text: [*:0]const u8, expected: T, len: off_t) !void {
    var f = testString(text);
    const precision: c_int = if (T == f32) 0 else if (T == f64) 1 else 2;
    const got: T = @floatCast(scanFloat(&f, precision, 1));
    try std.testing.expectEqual(expected, got);
    try std.testing.expectEqual(len, taken(&f));
}

test scanFloat {
    if (!builtin.target.isMuslLibC() or !builtin.link_libc) return error.SkipZigTest;
    try expectDecimal(f64, "  -1.5e3x", -1500, 8);
    try expectDecimal(f64, "0.1", 0.1, 3);
    try expectDecimal(f32, "0.1", 0.1, 3);
    try expectDecimal(Long, "0.1", 0.1, 3);
    try expectDecimal(f64, "1e", 1, 1);
    try expectDecimal(f64, "1e+", 1, 1);
    try expectDecimal(f64, "0x1.8p1", 3, 7);
    try expectDecimal(f64, "0xg", 0, 1);
    try expectDecimal(f64, "infinite", math.inf(f64), 3);
    try expectDecimal(f64, "1.7976931348623157e308", math.floatMax(f64), 22);
    try expectDecimal(f64, "4.9406564584124654e-324", math.floatTrueMin(f64), 23);
    try expectDecimal(f64, "2.2250738585072011e-308", 2.2250738585072011e-308, 23);
    try expectDecimal(f64, "1e400", math.inf(f64), 5);
    try expectDecimal(f64, "9007199254740993", 9007199254740992, 16);
    try expectDecimal(f64, "9007199254740993.00000000000000000001", 9007199254740994, 37);
    try expectDecimal(f64, "123456789012345678901234567890", 123456789012345678901234567890.0, 30);
}

test scanInteger {
    if (!builtin.target.isMuslLibC() or !builtin.link_libc) return error.SkipZigTest;
    const expectEqual = std.testing.expectEqual;
    const all = math.maxInt(c_ulonglong);
    for ([_]struct { [*:0]const u8, c_uint, c_ulonglong, c_ulonglong, off_t }{
        .{ " 42,", 10, all, 42, 3 },
        .{ "0x1F", 0, all, 31, 4 },
        .{ "0x1F", 16, all, 31, 4 },
        .{ "0xz", 0, all, 0, 1 },
        .{ "0755", 0, all, 0o755, 4 },
        .{ "zz", 36, all, 35 * 36 + 35, 2 },
        .{ "-1", 10, all, all, 2 },
        .{ "18446744073709551616", 10, all, all, 20 },
        .{ "-129", 10, 128, 128, 4 },
        .{ "128", 10, 128, 127, 3 },
        .{ "x", 10, all, 0, 0 },
    }) |case| {
        var f = testString(case[0]);
        try expectEqual(case[3], scanInteger(&f, case[1], 1, case[2]));
        try expectEqual(case[4], taken(&f));
    }
}
