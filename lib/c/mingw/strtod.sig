//! Text to floating point for mingw: `__strtod`, `__mingw_strtod`, `strtold` and their relatives, for bytes
//! and wide characters. The scanf functions feed the same `Number` digit by digit.
//!
//! Only integers are used until the result is packed. The result is therefore the nearest number (ties to
//! even) whatever the precision and rounding bits of the x87 control word say: Windows starts threads with
//! 53 bits, and Direct3D 9 sets 24. gdtoa, which this replaces, rounded to nearest too.

const builtin = @import("builtin");
const std = @import("std");
const math = std.math;
const symbol = @import("../../c.sig").symbol;

comptime {
    if (builtin.target.isMinGW() and (builtin.link_libc or !builtin.is_test)) {
        symbol(&strtof, "__strtof");
        symbol(&strtof, "__mingw_strtof");
        symbol(&strtod, "__strtod");
        symbol(&strtod, "__mingw_strtod");
        symbol(&strtold, "__mingw_strtold");
        // The C runtime has a strtold of 64 bits only.
        symbol(&strtold, "strtold");

        symbol(&wcstof, "__mingw_wcstof");
        symbol(&wcstod, "__mingw_wcstod");
        symbol(&wcstold, "__mingw_wcstold");

        if (builtin.cpu.arch.isX86()) {
            symbol(&strtold, "__strtold");
            symbol(&wcstold, "wcstold");
        }
    }
}

/// C's `long double` as a plain type.
pub const Long = @import("../math/fp.sig").LongDouble;

// ------------------------------------------------------------------------------------------ Locale

const Lconv = extern struct {
    decimal_point: ?[*:0]const u8,
    thousands_sep: ?[*:0]const u8,
    strings: [8]?[*:0]const u8,
    numbers: [8]u8,
    wide_decimal_point: ?[*:0]const u16,
    wide_thousands_sep: ?[*:0]const u16,
    wide_strings: [6]?[*:0]const u16,
};

extern "c" fn localeconv() *const Lconv;

pub fn decimalPoint(comptime Char: type) []const Char {
    const lconv = localeconv();
    if (if (Char == u8) lconv.decimal_point else lconv.wide_decimal_point) |found| {
        if (found[0] != 0) return std.mem.span(found);
    }
    return &.{'.'};
}

/// Empty if the locale has none.
pub fn thousandsSeparator(comptime Char: type) []const Char {
    const lconv = localeconv();
    return std.mem.span((if (Char == u8) lconv.thousands_sep else lconv.wide_thousands_sep) orelse return &.{});
}

pub fn setErrno(comptime code: std.c.E) void {
    std.c._errno().* = @backingInt(code);
}

// --------------------------------------------------------------------------------- Packing a float

fn significantBits(comptime T: type) comptime_int {
    return math.floatFractionalBits(T) + 1;
}

/// The exponent of the last bit of denormal numbers.
fn minExponent(comptime T: type) comptime_int {
    return math.floatExponentMin(T) + 1 - significantBits(T);
}

/// `significand` includes the top bit, which only f80 stores.
fn pack(comptime T: type, negative: bool, exponent: u16, significand: u64) T {
    const bits = @typeInfo(T).float.bits;
    const Raw = @Int(.unsigned, bits);
    const stored = if (T == f80) 64 else significantBits(T) - 1;
    const fraction = if (T == f80) significand else significand & ((1 << stored) - 1);
    var raw = (@as(Raw, exponent) << stored) | @as(Raw, @intCast(fraction));
    if (negative) raw |= 1 << (bits - 1);
    return @bitCast(raw);
}

fn topBit(comptime T: type) u64 {
    return 1 << (significantBits(T) - 1);
}

pub fn infinity(comptime T: type, negative: bool) T {
    return pack(T, negative, 2 * math.floatExponentMax(T) + 1, topBit(T));
}

/// A quiet NaN, or the one with this payload, which can be a signalling one.
pub fn nan(comptime T: type, negative: bool, payload: u64) T {
    const kept = payload & (topBit(T) - 1);
    return pack(T, negative, 2 * math.floatExponentMax(T) + 1, topBit(T) | (if (kept != 0) kept else topBit(T) >> 1));
}

// ---------------------------------------------------------------------------------- Digits to a number

const billion = 1_000_000_000;

const powers_of_ten = blk: {
    var table: [20]u64 = undefined;
    var power: u64 = 1;
    for (&table, 0..) |*entry, i| {
        entry.* = power;
        if (i != table.len - 1) power *= 10;
    }
    break :blk table;
};

/// The ring of words that `Number.exactly` works in.
const size = 2048;
const mask = size - 1;

/// A number whose digits come one by one.
pub const Number = struct {
    is_hex: bool = false,
    /// There was a digit.
    found: bool = false,
    /// Set by the caller. The digits that follow are behind the point.
    found_point: bool = false,
    exponent: i64 = 0,
    /// Set by `value`: the result overflowed, or is denormal or 0 and not exact.
    out_of_range: bool = false,

    /// How many digits there were, from the first one that is not 0.
    digits: i64 = 0,
    /// The point is behind this many of them; below 0: that many zeros follow the point.
    point: i64 = 0,
    /// The first 31 hexadecimal digits, and whether a digit behind them is not 0.
    hex: u128 = 0,
    hex_tail: bool = false,
    /// The first 19 decimal digits.
    short: u64 = 0,
    /// All decimal digits, 9 in a word. `in_word` are in the one at `word`.
    word: usize = 0,
    in_word: usize = 0,
    words: [size]u32 = undefined,

    pub fn add(n: *Number, digit: u8) void {
        n.found = true;
        if (n.digits == 0 and digit == 0) {
            if (n.found_point) n.point -= 1;
            return;
        }
        n.digits += 1;
        if (!n.found_point) n.point += 1;
        if (n.is_hex) {
            if (n.digits <= 31) {
                n.hex = (n.hex << 4) | digit;
            } else if (digit != 0) n.hex_tail = true;
            return;
        }
        if (n.digits <= 19) n.short = n.short * 10 + digit;
        if (n.word < size - 3) {
            n.words[n.word] = if (n.in_word != 0) n.words[n.word] * 10 + digit else digit;
            n.in_word += 1;
            if (n.in_word == 9) {
                n.word += 1;
                n.in_word = 0;
            }
        } else if (digit != 0) {
            // So far behind only matters that something is there.
            n.words[size - 4] |= 1;
        }
    }

    pub fn addExponentDigit(n: *Number, digit: u8) void {
        if (n.exponent < 1 << 40) n.exponent = n.exponent * 10 + digit;
    }

    /// Call it once: it uses up the digits.
    pub fn value(n: *Number, comptime T: type, negative: bool) T {
        if (n.digits == 0) return pack(T, negative, 0, 0);
        return n.round(T, negative, if (n.is_hex) .{
            .significand = n.hex,
            .exponent = 4 * (n.point - @min(n.digits, 31)) + n.exponent,
            .has_tail = n.hex_tail,
        } else n.decimal());
    }

    /// `significand * 2^exponent`, and a bit more if `has_tail`. Then the significand has more than 65 bits.
    const Scaled = struct {
        significand: u128,
        exponent: i64,
        has_tail: bool = false,
    };

    fn round(n: *Number, comptime T: type, negative: bool, x: Scaled) T {
        const bits = significantBits(T);
        const max_top = math.floatExponentMax(T) + 1;
        const min = minExponent(T);

        // x < 2^top
        const top = @as(i64, 128 - @as(i64, @clz(x.significand))) + x.exponent;
        if (top > max_top) {
            n.out_of_range = true;
            return infinity(T, negative);
        }
        // The exponent of the last bit of the result.
        var last: i64 = @max(top - bits, min);
        const shift = last - x.exponent;
        var result: u128 = 0;
        var exact = false;
        if (shift <= 0) {
            result = x.significand << @intCast(-shift);
            exact = true;
        } else if (shift <= 128) {
            const half = @as(u128, 1) << @intCast(shift - 1);
            const rest = x.significand & ((half << 1) -% 1);
            if (shift < 128) result = x.significand >> @intCast(shift);
            exact = rest == 0 and !x.has_tail;
            if (rest > half or (rest == half and (x.has_tail or (result & 1) != 0))) result += 1;
        }
        if (result == @as(u128, 1) << bits) {
            result >>= 1;
            last += 1;
            if (last + bits > max_top) {
                n.out_of_range = true;
                return infinity(T, negative);
            }
        }
        if (result < topBit(T)) {
            if (!exact) n.out_of_range = true;
            return pack(T, negative, 0, @intCast(result));
        }
        return pack(T, negative, @intCast(last - min + 1), @intCast(result));
    }

    fn decimal(n: *Number) Scaled {
        // 10^(total - 1) <= x < 10^total
        const total = n.point + n.exponent;
        if (total > 5000) return .{ .significand = 1, .exponent = 1 << 20 };
        if (total < -5000) return .{ .significand = 1, .exponent = -(1 << 20) };

        // Most numbers need one multiplication or division.
        const scale = total - n.digits;
        if (n.digits <= 19 and scale >= -18 and scale <= 19) {
            if (scale >= 0) {
                return .{ .significand = @as(u128, n.short) * powers_of_ten[@intCast(scale)], .exponent = 0 };
            }
            const divisor: u128 = powers_of_ten[@intCast(-scale)];
            const shift = @clz(n.short);
            const dividend = @as(u128, n.short) << (64 + @as(u7, shift));
            const quotient = dividend / divisor;
            return .{
                .significand = quotient,
                .exponent = -64 - @as(i64, shift),
                .has_tail = quotient * divisor != dividend,
            };
        }
        return n.exactly(@intCast(total));
    }

    /// musl's method: the words are multiplied and divided by powers of 2 until the part before the point
    /// has exactly 64 bits.
    fn exactly(n: *Number, total: i32) Scaled {
        const full = [_]u32{ 18, 446744073, 709551615 }; // 2^64 - 1
        const whole = 9 * full.len;
        const x = &n.words;
        var rp = total; // The point is behind this many digits.
        var e2: i32 = 0;
        // The words are at a..z.
        var a: usize = 0;
        var z = n.word;
        if (n.in_word != 0) {
            x[z] *= @intCast(powers_of_ten[9 - n.in_word]);
            z += 1;
        }
        while (x[z - 1] == 0) z -= 1;

        // The point between two words.
        const inside = @mod(rp, 9);
        if (inside != 0) {
            const unit: u32 = @intCast(powers_of_ten[@intCast(9 - inside)]);
            var carry: u32 = 0;
            var k = a;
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
        while (rp < whole or (rp == whole and x[a] < full[0])) {
            e2 -= 29;
            var carry: u32 = 0;
            var k = (z -% 1) & mask;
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
        while (rp != whole or !fits(x, &full, a, z)) {
            const shift: u5 = if (rp > 9 + whole) 9 else 1;
            e2 += shift;
            var carry: u32 = 0;
            var k = a;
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

        var before: u64 = 0;
        for (0..full.len) |i| {
            const at = (a + i) & mask;
            if (at == z) {
                x[z] = 0;
                z = (z + 1) & mask;
            }
            before = before * billion + x[at];
        }
        // Behind the point: whether it is at least a half, and whether there is more than 0 or a half.
        var low: u2 = 0;
        const tail = (a + full.len) & mask;
        if (tail != z) {
            var rest = x[tail];
            if (rest >= billion / 2) {
                low = 2;
                rest -= billion / 2;
            }
            if (rest != 0 or ((tail + 1) & mask) != z) low |= 1;
        }
        return .{ .significand = (@as(u128, before) << 2) | low, .exponent = e2 - 2 };
    }

    /// Whether the words at `a` are at most `full`.
    fn fits(x: *const [size]u32, full: []const u32, a: usize, z: usize) bool {
        for (full, 0..) |most, i| {
            const at = (a + i) & mask;
            if (at == z or x[at] < most) return true;
            if (x[at] > most) return false;
        }
        return true;
    }
};

// ------------------------------------------------------------------------------------ Strings

/// The value of a hexadecimal digit, or 255.
pub fn digitValue(char: i32) u8 {
    return switch (char) {
        '0'...'9' => @intCast(char - '0'),
        'a'...'f' => @intCast(char - 'a' + 10),
        'A'...'F' => @intCast(char - 'A' + 10),
        else => 255,
    };
}

/// For ASCII.
pub fn lower(char: i32) i32 {
    return if (char >= 'A' and char <= 'Z') char + 32 else char;
}

fn startsWith(comptime Char: type, text: [*:0]const Char, start: []const Char) bool {
    for (start, 0..) |char, i| if (text[i] != char) return false;
    return true;
}

fn startsWithWord(comptime Char: type, text: [*:0]const Char, word: []const u8) bool {
    for (word, 0..) |char, i| if (lower(text[i]) != char) return false;
    return true;
}

fn Parsed(comptime T: type) type {
    return struct {
        value: T,
        /// How many characters it has; 0 if there is no number.
        len: usize,
        out_of_range: bool = false,
    };
}

fn parse(comptime T: type, comptime Char: type, text: [*:0]const Char, point: []const Char) Parsed(T) {
    var i: usize = 0;
    while (text[i] == ' ' or (text[i] >= '\t' and text[i] <= '\r')) i += 1;
    const negative = text[i] == '-';
    if (negative or text[i] == '+') i += 1;

    const start = i;
    var number: Number = .{};
    if (text[i] == '0' and lower(text[i + 1]) == 'x') {
        number.is_hex = true;
        i += 2;
    }
    const base: u8 = if (number.is_hex) 16 else 10;
    while (true) {
        const digit = digitValue(text[i]);
        if (digit < base) {
            number.add(digit);
            i += 1;
        } else if (!number.found_point and startsWith(Char, text + i, point)) {
            number.found_point = true;
            i += point.len;
        } else break;
    }
    if (!number.found) {
        // Of "0x" without a digit, the 0 is the number.
        if (number.is_hex) return .{ .value = pack(T, negative, 0, 0), .len = start + 1 };
        if (startsWithWord(Char, text + start, "inf")) {
            const len: usize = if (startsWithWord(Char, text + start + 3, "inity")) 8 else 3;
            return .{ .value = infinity(T, negative), .len = start + len };
        }
        if (startsWithWord(Char, text + start, "nan")) {
            const payload = parsePayload(Char, text + start + 3, (significantBits(T) + 31) / 32);
            return .{ .value = nan(T, negative, payload.value), .len = start + 3 + payload.len };
        }
        return .{ .value = 0, .len = 0 };
    }

    if (lower(text[i]) == @as(i32, if (number.is_hex) 'p' else 'e')) {
        var at = i + 1;
        const is_negative = text[at] == '-';
        if (is_negative or text[at] == '+') at += 1;
        if (digitValue(text[at]) < 10) {
            while (digitValue(text[at]) < 10) : (at += 1) number.addExponentDigit(digitValue(text[at]));
            if (is_negative) number.exponent = -number.exponent;
            i = at;
        }
    }
    const value = number.value(T, negative);
    return .{ .value = value, .len = i, .out_of_range = number.out_of_range };
}

/// gdtoa's "nan(1234abcd 5678)": hexadecimal digits for the low bits of the NaN. Spaces end a group, which
/// fills whole words of 32 bits. At most `limit` words count. Other text in parentheses says nothing.
fn parsePayload(comptime Char: type, text: [*:0]const Char, limit: usize) Parsed(u64) {
    const none: Parsed(u64) = .{ .value = 0, .len = 0 };
    if (text[0] != '(') return none;
    var payload: u64 = 0;
    var words: usize = 0;
    var group: u64 = 0;
    var group_words: usize = 0;
    var in_word: usize = 0;
    var found = false;

    var i: usize = 1;
    var is_start = true;
    while (true) {
        if (is_start) {
            while (text[i] != 0 and text[i] <= ' ') i += 1;
            if (text[i] == '0' and lower(text[i + 1]) == 'x' and text[i + 2] > ' ') i += 2;
            is_start = false;
        }
        const char = text[i];
        const digit = digitValue(char);
        if (digit < 16) {
            i += 1;
            found = true;
            if (group_words == 0 or in_word == 8) {
                if (words + group_words == limit) continue;
                group_words += 1;
                in_word = 0;
            }
            group = (group << 4) | digit;
            in_word += 1;
            continue;
        }
        if (group_words != 0) {
            payload = if (words == 0) group else (payload << 32) | group;
            words += group_words;
            group = 0;
            group_words = 0;
            in_word = 0;
        }
        if (char != 0 and char <= ' ') {
            is_start = true;
            continue;
        }
        while (text[i] != ')') : (i += 1) if (text[i] == 0) return none;
        return .{ .value = if (found) @max(payload, 1) else 0, .len = i + 1 };
    }
}

fn convert(comptime T: type, comptime Char: type, text: [*:0]const Char, maybe_end: ?*[*:0]const Char) T {
    const parsed = parse(T, Char, text, decimalPoint(Char));
    if (parsed.out_of_range) setErrno(.RANGE);
    if (maybe_end) |end| end.* = text + parsed.len;
    return parsed.value;
}

fn strtof(text: [*:0]const u8, end: ?*[*:0]const u8) callconv(.c) f32 {
    return convert(f32, u8, text, end);
}

fn strtod(text: [*:0]const u8, end: ?*[*:0]const u8) callconv(.c) f64 {
    return convert(f64, u8, text, end);
}

fn strtold(text: [*:0]const u8, end: ?*[*:0]const u8) callconv(.c) c_longdouble {
    return @floatCast(convert(Long, u8, text, end));
}

fn wcstof(text: [*:0]const u16, end: ?*[*:0]const u16) callconv(.c) f32 {
    return convert(f32, u16, text, end);
}

fn wcstod(text: [*:0]const u16, end: ?*[*:0]const u16) callconv(.c) f64 {
    return convert(f64, u16, text, end);
}

fn wcstold(text: [*:0]const u16, end: ?*[*:0]const u16) callconv(.c) c_longdouble {
    return @floatCast(convert(Long, u16, text, end));
}

// ------------------------------------------------------------------------------------------ Tests

fn expectParsed(comptime T: type, text: [*:0]const u8, expected: T, len: usize, out_of_range: bool) !void {
    const parsed = parse(T, u8, text, ".");
    try std.testing.expectEqual(expected, parsed.value);
    try std.testing.expectEqual(len, parsed.len);
    try std.testing.expectEqual(out_of_range, parsed.out_of_range);
}

test "decimal" {
    try expectParsed(f64, "  -1.5e3x", -1500, 8, false);
    try expectParsed(f64, "0.1", 0.1, 3, false);
    try expectParsed(f32, "0.1", 0.1, 3, false);
    try expectParsed(f80, "0.1", 0.1, 3, false);
    try expectParsed(f64, "1.", 1, 2, false);
    try expectParsed(f64, ".5", 0.5, 2, false);
    try expectParsed(f64, "1e", 1, 1, false);
    try expectParsed(f64, "1e+", 1, 1, false);
    try expectParsed(f64, "00012.3400", 12.34, 10, false);
    try expectParsed(f64, "0e99999999999999999999", 0, 22, false);
    try expectParsed(f64, "1e23", 1e23, 4, false);
    try expectParsed(f64, "123456789012345678901234567890", 123456789012345678901234567890.0, 30, false);
    // Half-way, and just above it.
    try expectParsed(f64, "9007199254740993", 9007199254740992, 16, false);
    try expectParsed(f64, "9007199254740993.00000000000000000001", 9007199254740994, 37, false);
    try expectParsed(f32, "16777217", 16777216, 8, false);
    try expectParsed(f32, "16777219", 16777220, 8, false);
    // No number.
    for ([_][*:0]const u8{ "", " ", "-", "+", ".", ".e5", "e5", "x", "- 1", "in", "na" }) |text| {
        try expectParsed(f64, text, 0, 0, false);
    }
}

test "the ends of the range" {
    try expectParsed(f64, "1.7976931348623157e308", math.floatMax(f64), 22, false);
    try expectParsed(f64, "1.7976931348623159e308", math.inf(f64), 22, true);
    try expectParsed(f64, "-1e400", -math.inf(f64), 6, true);
    try expectParsed(f64, "1e99999999999999999999", math.inf(f64), 22, true);
    try expectParsed(f64, "2.2250738585072014e-308", math.floatMin(f64), 23, false);
    try expectParsed(f64, "4.9406564584124654e-324", math.floatTrueMin(f64), 23, true);
    try expectParsed(f64, "2.4703282292062328e-324", math.floatTrueMin(f64), 23, true);
    try expectParsed(f64, "2.4703282292062327e-324", 0, 23, true);
    try expectParsed(f64, "1e-99999999999999999999", 0, 23, true);
    try expectParsed(f32, "3.4028235e38", math.floatMax(f32), 12, false);
    try expectParsed(f32, "3.4028236e38", math.inf(f32), 12, true);
    try expectParsed(f32, "1.4e-45", math.floatTrueMin(f32), 7, true);
    try expectParsed(f80, "1.18973149535723176502e4932", math.floatMax(f80), 27, false);
    try expectParsed(f80, "1e4933", math.inf(f80), 6, true);
    try expectParsed(f80, "3.6451995318824746025e-4951", math.floatTrueMin(f80), 27, true);
}

test "hexadecimal" {
    try expectParsed(f64, "0x1.8p1", 3, 7, false);
    try expectParsed(f64, "-0X.8P+1z", -1, 8, false);
    try expectParsed(f64, "0x1p", 1, 3, false);
    try expectParsed(f64, "0xg", 0, 1, false);
    try expectParsed(f64, "0x.p1", 0, 1, false);
    try expectParsed(f64, "0x1p-1074", math.floatTrueMin(f64), 9, false);
    try expectParsed(f64, "0x1p-1075", 0, 9, true);
    try expectParsed(f64, "0x1.00000000000008p0", 1, 20, false);
    try expectParsed(f64, "0x1.000000000000080000000000000000000000001p0", 1 + math.floatEps(f64), 45, false);
    try expectParsed(f64, "0x1.fffffffffffffp1023", math.floatMax(f64), 22, false);
    try expectParsed(f64, "0x1.fffffffffffff8p1023", math.inf(f64), 23, true);
    try expectParsed(f80, "0xffffffffffffffffp0", 0xffffffffffffffff, 20, false);
}

test "infinity and NaN" {
    try expectParsed(f64, "infinite", math.inf(f64), 3, false);
    try expectParsed(f80, "-INFINITYx", -math.inf(f80), 9, false);
    for ([_]struct { [*:0]const u8, u64, usize }{
        .{ "nan", 0x7ff8000000000000, 3 },
        .{ "-NaN", 0xfff8000000000000, 4 },
        .{ "nan()", 0x7ff8000000000000, 5 },
        .{ "nan(xyz)", 0x7ff8000000000000, 8 },
        .{ "nan(12", 0x7ff8000000000000, 3 },
        .{ "nan(0x12)", 0x7ff0000000000012, 9 },
        .{ "nan(1 2)", 0x7ff0000100000002, 8 },
        .{ "nan(8000000000001)", 0x7ff8000000000001, 18 },
    }) |case| {
        const parsed = parse(f64, u8, case[0], ".");
        try std.testing.expectEqual(case[1], @as(u64, @bitCast(parsed.value)));
        try std.testing.expectEqual(case[2], parsed.len);
    }
}

test "other points and wide characters" {
    const comma = parse(f64, u8, "1,5.", ",");
    try std.testing.expectEqual(@as(f64, 1.5), comma.value);
    try std.testing.expectEqual(@as(usize, 3), comma.len);
    const long = parse(f64, u8, "1<>25<", "<>");
    try std.testing.expectEqual(@as(f64, 1.25), long.value);
    try std.testing.expectEqual(@as(usize, 5), long.len);
    const wide = parse(f32, u16, &[_:0]u16{ ' ', '2', '.', '5', 'E', '1', 0x661 }, &.{'.'});
    try std.testing.expectEqual(@as(f32, 25), wide.value);
    try std.testing.expectEqual(@as(usize, 6), wide.len);
}
