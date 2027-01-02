//! What mingw-w64's own printf functions do with a format: one core for bytes and for UTF-16.
//!
//! It is ISO C's printf with Microsoft's additions (`I`, `I32`, `I64`, `w`, `%C`, `%S`, `%Z`). Numbers are
//! exact and rounded to the nearest, ties to even, whatever the processor's rounding mode is; only `%a`
//! rounds ties up. An invalid directive is printed as it stands.
//!
//! The behaviour follows mingw-w64's `mingw_pformat.c` by Keith Marshall, which is free software without
//! restriction of copyright. Nothing here calls the C runtime: `Crt` brings that.

const builtin = @import("builtin");
const std = @import("std");
const math = std.math;
const mem = std.mem;

/// `long double`.
pub const Long = if (@typeInfo(c_longdouble).float.bits == 80) f80 else f64;

// ------------------------------------------------------------------------------------- Arguments

/// Windows' `va_list`: on every processor the address of the next argument. Reading it here is the same
/// with each backend of the compiler.
pub const Arguments = struct {
    at: usize,

    fn next(args: *Arguments, comptime T: type) T {
        // Win64 passes the address of what does not fit into 8 bytes.
        if (T == f80 and builtin.cpu.arch == .x86_64) return args.next(*align(1) const f80).*;
        const from, const behind = place(T, args.at);
        args.at = behind;
        return @as(*align(1) const T, @ptrFromInt(from)).*;
    }
};

/// Where an argument is that comes at or after `at`, and where the next may be.
fn place(comptime T: type, at: usize) struct { usize, usize } {
    const slot = @sizeOf(usize);
    const pairs = switch (builtin.cpu.arch) {
        .arm, .armeb, .thumb, .thumbeb => @sizeOf(T) == 8,
        else => false,
    };
    const from = if (pairs) mem.alignForward(usize, at, 8) else at;
    const size = if (T == f80) 12 else @sizeOf(T);
    return .{ from, from + mem.alignForward(usize, size, slot) };
}

// --------------------------------------------------------------------------------- The directives

const Length = enum { int, short, char, long, llong };

/// `size_t`, `ptrdiff_t` and `I`.
const pointer_length: Length = if (@sizeOf(usize) == 8) .llong else .int;

/// How far a directive has been read.
const State = enum { start, width, point, precision, end };

const Spec = struct {
    /// `'`
    group: bool = false,
    /// `#`
    alternative: bool = false,
    /// `-`
    left: bool = false,
    /// `0`
    zero: bool = false,
    /// `+`
    plus: bool = false,
    /// A space.
    space: bool = false,
    /// `L`
    long_double: bool = false,
    /// -1: none.
    width: c_int = -1,
    /// -1: none.
    precision: c_int = -1,

    fn hasFlag(spec: Spec) bool {
        return spec.group or spec.alternative or spec.left or spec.zero or spec.plus or spec.space;
    }

    /// How much is missing to the width.
    fn missing(spec: Spec, len: usize) usize {
        return if (spec.width <= 0) 0 else @as(usize, @intCast(spec.width)) -| len;
    }

    fn sign(spec: Spec, negative: bool) []const u8 {
        return if (negative) "-" else if (spec.plus) "+" else if (spec.space) " " else "";
    }
};

fn readUnsigned(args: *Arguments, length: Length) u64 {
    return switch (length) {
        .int => args.next(c_uint),
        .short => @as(u16, @truncate(args.next(c_uint))),
        .char => @as(u8, @truncate(args.next(c_uint))),
        .long => args.next(c_ulong),
        .llong => args.next(u64),
    };
}

fn readSigned(args: *Arguments, length: Length) i64 {
    return switch (length) {
        .int => args.next(c_int),
        .short => @as(i16, @truncate(args.next(c_int))),
        .char => @as(i8, @truncate(args.next(c_int))),
        .long => args.next(c_long),
        .llong => args.next(i64),
    };
}

fn storeCount(args: *Arguments, length: Length, count: usize) void {
    switch (length) {
        .int => storeAs(c_uint, args, count),
        .short => storeAs(u16, args, count),
        .char => storeAs(u8, args, count),
        .long => storeAs(c_ulong, args, count),
        .llong => storeAs(u64, args, count),
    }
}

fn storeAs(comptime T: type, args: *Arguments, count: usize) void {
    args.next(*align(1) T).* = @truncate(@as(u64, count));
}

/// Windows' `ANSI_STRING` and `UNICODE_STRING`. The length is in bytes.
fn CountedString(comptime Unit: type) type {
    return extern struct {
        length: u16,
        maximum_length: u16,
        buffer: ?[*]const Unit,
    };
}

const wide_null = [_:0]u16{ '(', 'n', 'u', 'l', 'l', ')' };

/// Reads formats of `Char`, which is u8 or u16. `Crt` is a namespace with
/// - `File`: an output file, and `write(*File, [:0]const Char) void` for each `Char` in use;
/// - `errorNumber() c_int` and `errorText(c_int) [*:0]const u8`: `errno` and `strerror`;
/// - `decimalPoint() u16` and `thousandsSeparator() u16`: the locale's, 0 if it has none;
/// - `decode([]const u8) struct { u16, usize }`: the first character of the bytes, and its length, which
///   is 0 if they are no character;
/// - `EncodeState` and `encode(*[encoded_max]u8, u16, *EncodeState) usize`: the same the other way.
pub fn Formatter(comptime Char: type, comptime Crt: type) type {
    return struct {
        const Self = @This();
        const wide = switch (Char) {
            u8 => false,
            u16 => true,
            else => @compileError("no character of Windows"),
        };
        const buffered = 256;

        /// Without a file the characters go to `to`, as long as there is `room`.
        file: ?*Crt.File = null,
        to: [*]Char = undefined,
        room: usize = 0,
        /// All characters, also those that had no room.
        count: usize = 0,
        /// What the file does not have yet.
        buf: [buffered:0]Char = undefined,
        used: usize = 0,
        point: ?u16 = null,
        separator: u16 = 0,

        /// Returns the number of characters, as printf does.
        pub fn run(s: *Self, format: [*:0]const Char, args: *Arguments) c_int {
            const error_number = Crt.errorNumber();
            var at = format;
            while (at[0] != 0) {
                const char = at[0];
                at += 1;
                if (char != '%') {
                    s.put(char);
                } else if (s.directive(at, args, error_number)) |behind| {
                    at = behind;
                } else s.put('%');
            }
            s.flush();
            return @bitCast(@as(c_uint, @truncate(s.count)));
        }

        /// `start` is behind the percent sign. Returns where the text goes on, or null if this is no
        /// directive. One that the format's end cuts off prints nothing.
        fn directive(s: *Self, start: [*:0]const Char, args: *Arguments, error_number: c_int) ?[*:0]const Char {
            var at = start;
            var spec: Spec = .{};
            var state: State = .start;
            var length: Length = .int;
            // What the next digit or `*` belongs to.
            var number: ?*c_int = &spec.width;
            while (at[0] != 0) {
                const code = math.cast(u8, at[0]) orelse return null;
                at += 1;
                switch (code) {
                    // Flags. Behind the width they do nothing.
                    '#' => spec.alternative = spec.alternative or state == .start,
                    '+' => spec.plus = spec.plus or state == .start,
                    '-' => spec.left = spec.left or state == .start,
                    ' ' => spec.space = spec.space or state == .start,
                    '\'' => if (state == .start) {
                        spec.group = true;
                        s.separator = Crt.thousandsSeparator();
                    },

                    '0'...'9' => {
                        if (code == '0' and state == .start) {
                            spec.zero = true;
                            continue;
                        }
                        switch (state) {
                            .start => state = .width,
                            .point => state = .precision,
                            .width, .precision => {},
                            .end => return null,
                        }
                        const digit: c_int = code - '0';
                        if (number) |n| n.* = if (n.* < 0) digit else (n.* *| 10) +| digit;
                    },
                    '*' => {
                        if (number != null and state == .start) {
                            const given = args.next(c_int);
                            if (given < 0) spec.left = true;
                            spec.width = if (given < 0) 0 -| given else given;
                        } else if (number != null and state == .point) {
                            spec.precision = @max(args.next(c_int), -1);
                        } else state = .end;
                        number = null;
                    },
                    '.' => if (state == .start or state == .width) {
                        spec.precision = 0;
                        number = &spec.precision;
                        state = .point;
                    } else {
                        state = .end;
                    },

                    // Lengths.
                    'h', 'l' => {
                        const twice = at[0] == code;
                        if (twice) at += 1;
                        length = if (code == 'h') (if (twice) .char else .short) else (if (twice) .llong else .long);
                        state = .end;
                    },
                    'w' => {
                        length = .long;
                        state = .end;
                    },
                    'j' => {
                        length = .llong;
                        state = .end;
                    },
                    't', 'z' => {
                        length = pointer_length;
                        state = .end;
                    },
                    'I' => {
                        if (at[0] == '6' and at[1] == '4') {
                            length = .llong;
                            at += 2;
                        } else if (at[0] == '3' and at[1] == '2') {
                            length = .long;
                            at += 2;
                        } else length = pointer_length;
                        state = .end;
                    },
                    'L' => {
                        spec.long_double = true;
                        state = .end;
                    },

                    // Conversions.
                    '%' => {
                        s.put('%');
                        return at;
                    },
                    'c', 'C' => {
                        spec.precision = -1;
                        const char: u16 = @truncate(args.next(c_uint));
                        const byte: u8 = @truncate(char);
                        if (code == 'C' or length == .long or length == .llong)
                            s.putUnits(&.{char}, spec)
                        else
                            s.putBytes(&.{byte}, spec);
                        return at;
                    },
                    's', 'S' => {
                        if (code == 'S' or length == .long or length == .llong) {
                            const units = args.next(?[*]align(1) const u16) orelse &wide_null;
                            s.putUnits(units[0..lengthOf(u16, units, spec.precision)], spec);
                        } else {
                            const bytes = args.next(?[*]const u8) orelse "(null)";
                            if (wide) s.putText(bytes, spec) else s.putBytes(bytes[0..lengthOf(u8, bytes, spec.precision)], spec);
                        }
                        return at;
                    },
                    'Z' => {
                        // Without a length mingw-w64 takes a string of the other kind than the format.
                        const unicode = switch (length) {
                            .long, .llong => true,
                            .int => !wide,
                            .short, .char => false,
                        };
                        if (unicode) {
                            const string = args.next(?*align(1) const CountedString(u16));
                            const units: []const u16 = if (string) |one| (if (one.buffer) |p| p[0 .. one.length / 2] else &wide_null) else &wide_null;
                            s.putUnits(units, spec);
                        } else {
                            const string = args.next(?*align(1) const CountedString(u8));
                            const bytes: []const u8 = if (string) |one| (if (one.buffer) |p| p[0..one.length] else "(null)") else "(null)";
                            s.putBytes(bytes, spec);
                        }
                        return at;
                    },
                    'm' => {
                        const bytes = Crt.errorText(error_number);
                        if (wide) s.putText(bytes, spec) else s.putBytes(bytes[0..lengthOf(u8, bytes, spec.precision)], spec);
                        return at;
                    },
                    'd', 'i' => {
                        const value = readSigned(args, length);
                        s.putDecimal(@abs(value), value < 0, spec);
                        return at;
                    },
                    'u' => {
                        spec.plus = false;
                        s.putDecimal(readUnsigned(args, length), false, spec);
                        return at;
                    },
                    'o', 'x', 'X', 'b', 'B' => {
                        s.putBits(readUnsigned(args, length), code, spec);
                        return at;
                    },
                    'p' => {
                        // Alone it has all digits.
                        if (state == .start and !spec.hasFlag()) spec.precision = 2 * @sizeOf(usize);
                        s.putBits(args.next(usize), 'x', spec);
                        return at;
                    },
                    'a', 'e', 'f', 'g', 'A', 'E', 'F', 'G' => {
                        // The large frame is only there while it runs.
                        if (Long != f64 and spec.long_double)
                            @call(.never_inline, putFloat, .{ s, Long, args.next(Long), code, spec })
                        else
                            @call(.never_inline, putFloat, .{ s, f64, args.next(f64), code, spec });
                        return at;
                    },
                    'n' => {
                        storeCount(args, length, s.count);
                        return at;
                    },
                    else => return null,
                }
            }
            return at;
        }

        // ------------------------------------------------------------------------------ Output

        fn put(s: *Self, char: Char) void {
            if (s.file != null) {
                if (s.used == buffered) s.flush();
                s.buf[s.used] = char;
                s.used += 1;
            } else if (s.count < s.room) {
                s.to[s.count] = char;
            }
            s.count +%= 1;
        }

        fn flush(s: *Self) void {
            const file = s.file orelse return;
            if (s.used == 0) return;
            s.buf[s.used] = 0;
            Crt.write(file, s.buf[0..s.used :0]);
            s.used = 0;
        }

        fn fill(s: *Self, char: u8, n: usize) void {
            const seen = if (s.file != null) n else @min(n, s.room -| s.count);
            for (0..seen) |_| s.put(char);
            s.count +%= n - seen;
        }

        fn putAscii(s: *Self, ascii: []const u8) void {
            for (ascii) |char| s.put(char);
        }

        /// False if the character has no bytes.
        fn putUnit(s: *Self, unit: u16, state: *Crt.EncodeState) bool {
            if (wide) {
                s.put(unit);
                return true;
            }
            var bytes: [encoded_max]u8 = undefined;
            const n = Crt.encode(&bytes, unit, state);
            s.putAscii(bytes[0..n]);
            return n != 0;
        }

        fn putPoint(s: *Self) void {
            const unit = s.point orelse Crt.decimalPoint();
            s.point = unit;
            var state: Crt.EncodeState = .{};
            if (unit == 0 or !s.putUnit(unit, &state)) s.put('.');
        }

        // ----------------------------------------------------------------------------- Strings

        /// The precision and the width count UTF-16 units, also if the output is bytes.
        fn putUnits(s: *Self, all: []align(1) const u16, spec: Spec) void {
            const units = all[0..@min(all.len, limitOf(spec.precision))];
            const pad = spec.missing(units.len);
            if (!spec.left) s.fill(' ', pad);
            var state: Crt.EncodeState = .{};
            for (units) |unit| if (!s.putUnit(unit, &state)) break;
            if (spec.left) s.fill(' ', pad);
        }

        fn putBytes(s: *Self, all: []const u8, spec: Spec) void {
            if (wide) return s.putDecoded(all.ptr, all.len, spec);
            const bytes = all[0..@min(all.len, limitOf(spec.precision))];
            const pad = spec.missing(bytes.len);
            if (!spec.left) s.fill(' ', pad);
            s.putAscii(bytes);
            if (spec.left) s.fill(' ', pad);
        }

        /// A string that ends with a 0, for the wide functions.
        fn putText(s: *Self, bytes: [*]const u8, spec: Spec) void {
            s.putDecoded(bytes, null, spec);
        }

        /// The precision and the width count characters, not bytes.
        fn putDecoded(s: *Self, bytes: [*]const u8, len: ?usize, spec: Spec) void {
            const most = limitOf(spec.precision);
            const pad = spec.missing(s.decodeAll(bytes, len, most, false));
            if (!spec.left) s.fill(' ', pad);
            _ = s.decodeAll(bytes, len, most, true);
            if (spec.left) s.fill(' ', pad);
        }

        /// Returns the number of characters. Without `len` the bytes end with a 0.
        fn decodeAll(s: *Self, bytes: [*]const u8, len: ?usize, most: usize, show: bool) usize {
            var at: usize = 0;
            var n: usize = 0;
            while (n < most) : (n += 1) {
                if (len) |end| {
                    if (at >= end) break;
                } else if (bytes[at] == 0) break;
                var unit: u16 = bytes[at];
                var size: usize = 1;
                if (unit >= 0x80) {
                    // The decoder stops at a 0.
                    const room = if (len) |end| @min(end - at, encoded_max) else encoded_max;
                    const decoded, const taken = Crt.decode(bytes[at..][0..room]);
                    // A byte that is no character stands for itself.
                    if (taken != 0) {
                        unit = decoded;
                        size = taken;
                    }
                }
                if (show) s.put(@intCast(unit));
                at += size;
            }
            return n;
        }

        // ---------------------------------------------------------------------------- Integers

        /// `len` digits; those that `digits` does not have are 0.
        fn putGrouped(s: *Self, digits: []const u8, len: usize, grouped: bool) void {
            for (0..len) |i| {
                s.put(if (i < digits.len) digits[i] else '0');
                const left = len - 1 - i;
                if (!grouped or left == 0 or left % 3 != 0) continue;
                var state: Crt.EncodeState = .{};
                _ = s.putUnit(s.separator, &state);
            }
        }

        fn separators(s: *const Self, len: usize, spec: Spec) usize {
            return if (spec.group and s.separator != 0 and len != 0) (len - 1) / 3 else 0;
        }

        /// What both kinds of integers share. `prefix` is a sign or a base.
        fn putInteger(s: *Self, prefix: []const u8, digits: []const u8, zeros: usize, spec: Spec, grouped: usize) void {
            const pad = spec.missing(prefix.len + zeros + digits.len + grouped);
            const fill_zeros = spec.zero and !spec.left and spec.precision < 0;
            if (!spec.left and !fill_zeros) s.fill(' ', pad);
            s.putAscii(prefix);
            s.fill('0', if (fill_zeros) pad + zeros else zeros);
            s.putGrouped(digits, digits.len, grouped != 0);
            if (spec.left) s.fill(' ', pad);
        }

        fn putDecimal(s: *Self, value: u64, negative: bool, spec: Spec) void {
            var buf: [20]u8 = undefined;
            const digits = decimalText(&buf, value);
            const grouped = s.separators(digits.len, spec);
            s.putInteger(spec.sign(negative), digits, leadingZeros(digits.len + grouped, spec), spec, grouped);
        }

        fn putBits(s: *Self, value: u64, code: u8, spec: Spec) void {
            const shift: u6 = switch (code) {
                'o' => 3,
                'b', 'B' => 1,
                else => 4,
            };
            const figures = if (code == 'X') "0123456789ABCDEF" else "0123456789abcdef";
            var buf: [64]u8 = undefined;
            var at: usize = buf.len;
            var rest = value;
            while (rest != 0) : (rest >>= shift) {
                at -= 1;
                buf[at] = figures[@intCast(rest & ((@as(u64, 1) << shift) - 1))];
            }
            const digits = buf[at..];
            var zeros = leadingZeros(digits.len, spec);
            if (spec.alternative and value != 0 and code == 'o') zeros = @max(zeros, 1);
            const base = [_]u8{ '0', code };
            const has_base = spec.alternative and value != 0 and code != 'o';
            s.putInteger(if (has_base) &base else "", digits, zeros, spec, 0);
        }

        // ---------------------------------------------------------------------- Floating point

        fn putFloat(s: *Self, comptime T: type, value: T, code: u8, spec: Spec) void {
            const parts = split(T, value);
            const upper = code < 'a';
            if (parts.class != .finite) {
                // A NaN has no sign of its own.
                const sign = spec.sign(parts.negative and parts.class == .infinite);
                const name = if (parts.class == .nan) (if (upper) "NAN" else "nan") else (if (upper) "INF" else "inf");
                const pad = spec.missing(sign.len + name.len);
                if (!spec.left) s.fill(' ', pad);
                s.putAscii(sign);
                s.putAscii(name);
                if (spec.left) s.fill(' ', pad);
                return;
            }
            if ((code | 32) == 'a') return s.putHex(T, parts, upper, spec);

            var room: Room(T) = undefined;
            var precision: usize = if (spec.precision < 0) 6 else @intCast(spec.precision);
            switch (code | 32) {
                'f' => {
                    const number = toDecimal(parts, &room.words, &room.digits, .{ .fraction = precision });
                    s.putFixed(number, parts.negative, precision, "", spec);
                },
                'e' => {
                    const number = toDecimal(parts, &room.words, &room.digits, .{ .significant = precision + 1 });
                    s.putExponential(number, parts.negative, precision, upper, spec);
                },
                else => {
                    precision = @max(precision, 1);
                    const number = toDecimal(parts, &room.words, &room.digits, .{ .significant = precision });
                    const wanted: i64 = @intCast(if (spec.alternative) precision else number.digits.len);
                    if (-4 < number.point and number.point <= precision)
                        s.putFixed(number, parts.negative, @intCast(@max(wanted - number.point, 0)), "", spec)
                    else
                        s.putExponential(number, parts.negative, @intCast(wanted - 1), upper, spec);
                },
            }
        }

        /// `precision` digits behind the point, and then `tail`.
        fn putFixed(s: *Self, number: Decimal, negative: bool, precision: usize, tail: []const u8, spec: Spec) void {
            const sign = spec.sign(negative);
            const whole: usize = if (number.point > 0) @intCast(number.point) else 1;
            const grouped = s.separators(whole, spec);
            const has_point = precision != 0 or spec.alternative;
            const pad = spec.missing(sign.len + whole + grouped + @intFromBool(has_point) + precision + tail.len);

            if (!spec.left and !spec.zero) s.fill(' ', pad);
            s.putAscii(sign);
            if (!spec.left and spec.zero) s.fill('0', pad);

            var behind: []const u8 = number.digits;
            var zeros: usize = 0;
            if (number.point > 0) {
                s.putGrouped(number.digits, whole, grouped != 0);
                behind = behind[@min(whole, behind.len)..];
            } else {
                s.put('0');
                zeros = @min(precision, @abs(number.point));
            }
            if (has_point) s.putPoint();
            s.fill('0', zeros);
            const shown = behind[0..@min(behind.len, precision - zeros)];
            s.putAscii(shown);
            s.fill('0', precision - zeros - shown.len);
            s.putAscii(tail);
            if (spec.left) s.fill(' ', pad);
        }

        fn putExponential(s: *Self, number: Decimal, negative: bool, precision: usize, upper: bool, spec: Spec) void {
            var buf: [exponent_max]u8 = undefined;
            const tail = exponentText(&buf, if (upper) 'E' else 'e', number.point - 1, 2);
            s.putFixed(.{ .digits = number.digits, .point = 1 }, negative, precision, tail, spec);
        }

        /// An f64 begins with the digit 1, or 0 if it is denormal. An f80 begins with the first 4 bits of
        /// its mantissa, so mostly with 8 up to f.
        fn putHex(s: *Self, comptime T: type, parts: Binary, upper: bool, spec: Spec) void {
            // The first digit is in the upper 4 bits.
            const up = if (T == f64) 8 else 0;
            var mantissa = parts.mantissa << up;
            var exponent = if (mantissa == 0) 0 else parts.exponent + 60 - up;

            // The digits behind the point that `mantissa` has, and zeros after them.
            var len: usize = 15;
            var zeros: usize = 0;
            if (spec.precision < 0) {
                len = if (mantissa == 0) 0 else 15 - @ctz(mantissa) / 4;
            } else if (spec.precision >= 15) {
                zeros = @intCast(spec.precision - 15);
            } else {
                len = @intCast(spec.precision);
                const sum, const carry = @addWithOverflow(mantissa, @as(u64, 1) << @intCast(59 - 4 * len));
                mantissa = sum;
                if (carry != 0) {
                    mantissa = (sum >> 4) | (1 << 60);
                    exponent += 4;
                }
            }

            const figures = if (upper) "0123456789ABCDEF" else "0123456789abcdef";
            var digits: [16]u8 = undefined;
            for (&digits) |*digit| {
                digit.* = figures[@intCast(mantissa >> 60)];
                mantissa <<= 4;
            }
            var buf: [exponent_max]u8 = undefined;
            const tail = exponentText(&buf, if (upper) 'P' else 'p', exponent, 1);
            const sign = spec.sign(parts.negative);
            const has_point = len + zeros != 0 or spec.alternative;
            const pad = spec.missing(sign.len + 3 + @intFromBool(has_point) + len + zeros + tail.len);

            if (!spec.left and !spec.zero) s.fill(' ', pad);
            s.putAscii(sign);
            s.putAscii(if (upper) "0X" else "0x");
            if (!spec.left and spec.zero) s.fill('0', pad);
            s.put(digits[0]);
            if (has_point) s.putPoint();
            s.putAscii(digits[1..][0..len]);
            s.fill('0', zeros);
            s.putAscii(tail);
            if (spec.left) s.fill(' ', pad);
        }
    };
}

/// MB_LEN_MAX is smaller.
pub const encoded_max = 16;

fn limitOf(precision: c_int) usize {
    return if (precision < 0) math.maxInt(usize) else @intCast(precision);
}

/// Up to the 0, but not more than the precision.
fn lengthOf(comptime Unit: type, units: [*]align(1) const Unit, precision: c_int) usize {
    const most = limitOf(precision);
    var n: usize = 0;
    while (n < most and units[n] != 0) n += 1;
    return n;
}

/// Zeros in front of `len` digits. The number 0 has no digits: it gets a zero unless the precision is 0.
fn leadingZeros(len: usize, spec: Spec) usize {
    if (spec.precision < 0) return @intFromBool(len == 0);
    return @as(usize, @intCast(spec.precision)) -| len;
}

/// 0 has no digits.
fn decimalText(buf: []u8, value: u64) []const u8 {
    var at = buf.len;
    var rest = value;
    while (rest != 0) : (rest /= 10) {
        at -= 1;
        buf[at] = @intCast('0' + rest % 10);
    }
    return buf[at..];
}

const exponent_max = 8;

/// A letter, the sign and at least `least` digits.
fn exponentText(buf: *[exponent_max]u8, letter: u8, exponent: i32, least: usize) []const u8 {
    var at = buf.len - decimalText(buf, @abs(exponent)).len;
    while (buf.len - at < least) {
        at -= 1;
        buf[at] = '0';
    }
    at -= 2;
    buf[at] = letter;
    buf[at + 1] = if (exponent < 0) '-' else '+';
    return buf[at..];
}

// --------------------------------------------------------------------------------- Exact decimals

/// If it is finite, `mantissa` * 2^`exponent`.
const Binary = struct {
    negative: bool,
    class: enum { finite, infinite, nan },
    mantissa: u64,
    exponent: i32,
};

fn split(comptime T: type, value: T) Binary {
    if (T == f64) {
        const bits: u64 = @bitCast(value);
        const fraction = bits & ((1 << 52) - 1);
        const exponent: i32 = @intCast((bits >> 52) & 0x7ff);
        return .{
            .negative = (bits >> 63) != 0,
            .class = if (exponent != 0x7ff) .finite else if (fraction == 0) .infinite else .nan,
            .mantissa = if (exponent == 0) fraction else fraction | (1 << 52),
            .exponent = @as(i32, @max(exponent, 1)) - (1023 + 52),
        };
    }
    const bits: u80 = @bitCast(value);
    const mantissa: u64 = @truncate(bits);
    const exponent: i32 = @intCast((bits >> 64) & 0x7fff);
    return .{
        .negative = (bits >> 79) != 0,
        .class = if (exponent != 0x7fff) .finite else if ((mantissa << 1) == 0) .infinite else .nan,
        .mantissa = mantissa,
        .exponent = @as(i32, @max(exponent, 1)) - (16383 + 63),
    };
}

/// 0.`digits` * 10^`point`, so `point` is how many digits stand before the decimal point.
const Decimal = struct {
    /// Without zeros at the end.
    digits: []const u8,
    point: i32,
};

const billion = 1_000_000_000;

/// Enough for every digit of every value of `T`: 767 digits for an f64 and 11514 for an f80.
fn Room(comptime T: type) type {
    const words = (if (T == f64) 768 else 11520) / 9 + 1;
    return struct {
        words: [words]u32,
        digits: [9 * words]u8,
    };
}

/// How many digits stay: all together, or behind the point.
const Cut = union(enum) { significant: usize, fraction: usize };

/// Exact, and then rounded once, ties to even.
fn toDecimal(value: Binary, words: []u32, buf: []u8, cut: Cut) Decimal {
    if (value.mantissa == 0) return .{ .digits = "0", .point = 1 };
    const even = @ctz(value.mantissa);
    const exponent = value.exponent + @as(i32, even);

    // The digits of m / 2^n are those of m * 5^n, with the point n places further left. So there is only
    // one large integer, in words of 9 digits, the lowest first.
    var mantissa = value.mantissa >> @intCast(even);
    var len: usize = 0;
    while (mantissa != 0) : (mantissa /= billion) {
        words[len] = @intCast(mantissa % billion);
        len += 1;
    }
    var left: u32 = @abs(exponent);
    while (left != 0) {
        const most: u32 = if (exponent < 0) 12 else 29;
        const step = @min(left, most);
        left -= step;
        var factor: u32 = 1;
        for (0..step) |_| factor *= if (exponent < 0) 5 else 2;
        var carry: u32 = 0;
        for (words[0..len]) |*word| {
            const x = @as(u64, word.*) * factor + carry;
            word.* = @intCast(x % billion);
            carry = @intCast(x / billion);
        }
        if (carry != 0) {
            words[len] = carry;
            len += 1;
        }
    }

    for (0..len) |i| {
        var word = words[len - 1 - i];
        var k: usize = 9;
        while (k != 0) {
            k -= 1;
            buf[9 * i + k] = @intCast('0' + word % 10);
            word /= 10;
        }
    }
    var first: usize = 0;
    while (buf[first] == '0') first += 1;
    const digits = buf[first .. 9 * len];
    var point: i32 = @intCast(digits.len);
    if (exponent < 0) point += exponent;

    const keep: i64 = switch (cut) {
        .significant => |n| @intCast(n),
        .fraction => |n| @as(i64, @intCast(n)) + point,
    };
    var stay = digits.len;
    if (keep < 0) {
        stay = 0;
    } else if (keep < digits.len) {
        stay = @intCast(keep);
        const odd = stay != 0 and (digits[stay - 1] & 1) != 0;
        const more = digits[stay] > '5' or (digits[stay] == '5' and (odd or !mem.allEqual(u8, digits[stay + 1 ..], '0')));
        if (more) {
            while (stay != 0 and digits[stay - 1] == '9') stay -= 1;
            if (stay != 0) {
                digits[stay - 1] += 1;
            } else {
                digits[0] = '1';
                stay = 1;
                point += 1;
            }
        }
    }
    while (stay != 0 and digits[stay - 1] == '0') stay -= 1;
    // Nothing is left in front of the cut: a zero.
    if (stay == 0) return .{ .digits = "0", .point = 1 };
    return .{ .digits = digits[0..stay], .point = point };
}

// ------------------------------------------------------------------------------------------ Tests

const testing = std.testing;

/// A runtime whose text is UTF-8 of two bytes at most, and whose locale is a comma and a point.
const TestCrt = struct {
    const File = struct {
        text: [600]u16 = undefined,
        len: usize = 0,
    };
    const EncodeState = struct {};

    var locale: struct { u16, u16 } = .{ '.', 0 };

    fn write(file: *File, text: anytype) void {
        for (text) |char| {
            file.text[file.len] = char;
            file.len += 1;
        }
    }

    fn errorNumber() c_int {
        return 2;
    }

    fn errorText(number: c_int) [*:0]const u8 {
        return if (number == 2) "No such file" else "?";
    }

    fn decimalPoint() u16 {
        return locale[0];
    }

    fn thousandsSeparator() u16 {
        return locale[1];
    }

    fn decode(bytes: []const u8) struct { u16, usize } {
        if (bytes.len < 2 or (bytes[0] & 0xe0) != 0xc0 or (bytes[1] & 0xc0) != 0x80) return .{ 0, 0 };
        return .{ (@as(u16, bytes[0] & 0x1f) << 6) | (bytes[1] & 0x3f), 2 };
    }

    fn encode(buf: *[encoded_max]u8, unit: u16, _: *EncodeState) usize {
        if (unit < 0x80) {
            buf[0] = @intCast(unit);
            return 1;
        }
        if (unit >= 0x800) return 0;
        buf[0] = @intCast(0xc0 | (unit >> 6));
        buf[1] = @intCast(0x80 | (unit & 0x3f));
        return 2;
    }
};

/// Lays arguments out as a caller does.
fn testArguments(store: []align(16) u8, values: anytype) Arguments {
    var at = @intFromPtr(store.ptr);
    inline for (values) |value| {
        const from, const behind = place(@TypeOf(value), at);
        @as(*align(1) @TypeOf(value), @ptrFromInt(from)).* = value;
        at = behind;
    }
    return .{ .at = @intFromPtr(store.ptr) };
}

fn expectFormat(expected: []const u8, comptime format: [:0]const u8, values: anytype) !void {
    var store: [256]u8 align(16) = undefined;

    var bytes: [600]u8 = undefined;
    var args = testArguments(&store, values);
    var narrow: Formatter(u8, TestCrt) = .{ .to = &bytes, .room = bytes.len };
    try testing.expectEqual(@as(c_int, @intCast(expected.len)), narrow.run(format, &args));
    try testing.expectEqualStrings(expected, bytes[0..expected.len]);

    // The same as UTF-16, to a file.
    var file: TestCrt.File = .{};
    args = testArguments(&store, values);
    var wide: Formatter(u16, TestCrt) = .{ .file = &file };
    _ = wide.run(std.unicode.utf8ToUtf16LeStringLiteral(format), &args);
    var wanted: [600]u16 = undefined;
    const n = try std.unicode.utf8ToUtf16Le(&wanted, expected);
    try testing.expectEqualSlices(u16, wanted[0..n], file.text[0..file.len]);
    try testing.expectEqual(n, wide.count);
}

fn int(value: c_int) c_int {
    return value;
}

fn real(value: f64) f64 {
    return value;
}

fn ptr(bytes: [*:0]const u8) [*:0]const u8 {
    return bytes;
}

test "integers" {
    try expectFormat("a%b 7", "a%%b %d", .{int(7)});
    try expectFormat("0||", "%d|%.0d|", .{ int(0), int(0) });
    try expectFormat("-0042|+42| 42| 5", "%05d|%+d|% d|% u", .{ int(-42), int(42), int(42), int(5) });
    try expectFormat("   42|42   |  042", "%5d|%-5d|%05.3d", .{ int(42), int(42), int(42) });
    try expectFormat("-1 255 -1 65535", "%hhd %hhu %hd %hu", .{ int(-1), int(-1), int(-1), int(-1) });
    try expectFormat("-9223372036854775808", "%I64d", .{@as(i64, math.minInt(i64))});
    try expectFormat("18446744073709551615 7", "%llu %I32u", .{ @as(i64, -1), @as(c_long, 7) });
    try expectFormat("-3 -4 -5", "%zd %Id %td", .{ @as(isize, -3), @as(isize, -4), @as(isize, -5) });
    try expectFormat("0xff|0XFF|017|0", "%#x|%#X|%#o|%#x", .{ int(255), int(255), int(15), int(0) });
    try expectFormat("0x00ff|  0xff|0xff  ", "%#06x|%#6x|%#-6x", .{ int(255), int(255), int(255) });
    try expectFormat("101|0b101", "%b|%#b", .{ int(5), int(5) });
    try expectFormat("  42|42  |", "%*d|%*d|", .{ int(4), int(42), int(-4), int(42) });
}

test "pointers" {
    const full = if (@sizeOf(usize) == 8) "00000000000012ab" else "000012ab";
    try expectFormat(full ++ "|  12ab|0x12ab", "%p|%6p|%#p", .{ @as(usize, 0x12ab), @as(usize, 0x12ab), @as(usize, 0x12ab) });
}

test "what is no directive" {
    try expectFormat("%y 1%", "%y %d%%", .{int(1)});
    try expectFormat("%l5d", "%l5d", .{});
    try expectFormat("end", "end%", .{});
    try expectFormat("end", "end%-5", .{});
}

test "strings" {
    try expectFormat("abc|  abc|abc  |ab", "%s|%5s|%-5s|%.2s", .{ ptr("abc"), ptr("abc"), ptr("abc"), ptr("abc") });
    try expectFormat("(null)|(n", "%s|%.2s", .{ @as(?*const u8, null), @as(?*const u8, null) });
    try expectFormat("x|  y|z", "%c|%3c|%C", .{ int('x'), int('y'), int('z') });
    const units: [*:0]const u16 = std.unicode.utf8ToUtf16LeStringLiteral("h\u{e9}!");
    try expectFormat("h\u{e9}!|h\u{e9}| h\u{e9}!", "%S|%.2ls|%4ls", .{ units, units, units });
    try expectFormat("No such file", "%m", .{});
    var n: c_int = 0;
    try expectFormat("abcd", "abc%nd", .{&n});
    try testing.expectEqual(3, n);
}

test "bytes in wide output" {
    var store: [64]u8 align(16) = undefined;
    var file: TestCrt.File = .{};
    var args = testArguments(&store, .{ ptr("\u{e9}x"), ptr("\u{e9}\u{e9}x"), ptr("\xff") });
    var wide: Formatter(u16, TestCrt) = .{ .file = &file };
    try testing.expectEqual(4 + 1 + 2 + 1, wide.run(std.unicode.utf8ToUtf16LeStringLiteral("%4s|%.2s%s"), &args));
    try testing.expectEqualSlices(u16, &.{ ' ', ' ', 0xe9, 'x', '|', 0xe9, 0xe9, 0xff }, file.text[0..file.len]);
}

test "counted strings" {
    const units = [_]u16{ 'a', 'b', 'c' };
    const unicode: CountedString(u16) = .{ .length = 4, .maximum_length = 6, .buffer = &units };
    const ansi: CountedString(u8) = .{ .length = 2, .maximum_length = 3, .buffer = "xyz" };
    try expectFormat("ab|xy", "%lZ|%hZ", .{ &unicode, &ansi });
}

test "memory that is too small" {
    var store: [64]u8 align(16) = undefined;
    var bytes: [8]u8 = @splat('-');
    var args = testArguments(&store, .{ ptr("hello"), int(1_000_000), int(1) });
    var s: Formatter(u8, TestCrt) = .{ .to = &bytes, .room = 7 };
    try testing.expectEqual(1_000_005, s.run("%s%*d", &args));
    try testing.expectEqualStrings("hello  -", &bytes);
    args = testArguments(&store, .{int(12)});
    var none: Formatter(u8, TestCrt) = .{};
    try testing.expectEqual(2, none.run("%d", &args));
}

test "a file gets more than the buffer" {
    try expectFormat(" " ** 499 ++ "7", "%500d", .{int(7)});
}

test "floating point" {
    try expectFormat("0.000000|-0|0.000000e+00", "%f|%g|%e", .{ real(0), real(-0.0), real(0) });
    try expectFormat("0|2|2|-4", "%.0f|%.0f|%.0f|%.0f", .{ real(0.5), real(1.5), real(2.5), real(-3.5) });
    try expectFormat("1e+01|9.5e+00", "%.0e|%.1e", .{ real(9.5), real(9.5) });
    try expectFormat("10.00|999999999.5|1000000000", "%.2f|%.1f|%.0f", .{ real(9.9995), real(999999999.5), real(999999999.5) });
    try expectFormat("0.00|0.01|0.0|1.0", "%.2f|%.2f|%.1f|%.1f", .{ real(0.004), real(0.006), real(0.04), real(0.96) });
    try expectFormat("1.234568e+04|12345.7|1.23457E+10", "%e|%g|%G", .{ real(12345.678), real(12345.678), real(12345678901) });
    try expectFormat("100000|1e+06|0.0001|1e-05", "%g|%g|%g|%g", .{ real(100000), real(1000000), real(0.0001), real(0.00001) });
    try expectFormat("1.00000|1.|1", "%#g|%#.0f|%g", .{ real(1), real(1), real(1) });
    try expectFormat("10000000000000000000000.0", "%.1f", .{real(1e22)});
    try expectFormat("0.1000000000000000055511151231257827021181583404541015625", "%.55f", .{real(0.1)});
    try expectFormat("0.10000000000000001", "%.17g", .{real(0.1)});
    try expectFormat("4.940656e-324|1.797693e+308", "%e|%e", .{ real(math.floatTrueMin(f64)), real(math.floatMax(f64)) });
    try expectFormat("0001.5|+1.5  |   1.5|-01.5", "%06g|%+-6g|%6g|%05g", .{ real(1.5), real(1.5), real(1.5), real(-1.5) });
    try expectFormat("  -inf|nan|INF |+nan", "%06f|%f|%-4F|%+g", .{ -math.inf(f64), -math.nan(f64), math.inf(f64), math.nan(f64) });
    try expectFormat("  1.5e+00|1.5e+00  ", "%9.1e|%-9.1e", .{ real(1.5), real(1.5) });
}

test "hexadecimal floating point" {
    try expectFormat("0x1p+0|0x0p+0|-0X1.8P-1", "%a|%a|%A", .{ real(1), real(0), real(-0.75) });
    try expectFormat("0x1.999999999999ap-4", "%a", .{real(0.1)});
    try expectFormat("0x1.80p+1|0x1.ap+0|0x2p+0|0x0.0p+0", "%.2a|%.1a|%.0a|%.1a", .{ real(3), real(1.625), real(1.5), real(0) });
    try expectFormat("0x0.0000000000001p-1022", "%a", .{real(math.floatTrueMin(f64))});
    try expectFormat("0x0001p+0|   0x1p+0|0x1p+0   |0x1.p+0", "%09a|%9a|%-9a|%#a", .{ real(1), real(1), real(1), real(1) });
    try expectFormat("0x1.0000000000000000p+0", "%.16a", .{real(1)});
}

test "long double" {
    const Output = struct {
        fn expect(expected: []const u8, value: f80, code: u8, spec: Spec) !void {
            var bytes: [64]u8 = undefined;
            var s: Formatter(u8, TestCrt) = .{ .to = &bytes, .room = bytes.len };
            s.putFloat(f80, value, code, spec);
            try testing.expectEqualStrings(expected, bytes[0..s.count]);
        }
    };
    try Output.expect("0xc.90fdaa22168c235p-2", 3.14159265358979323846264338327950288, 'a', .{});
    try Output.expect("0xc.91p-2", 3.14159265358979323846264338327950288, 'a', .{ .precision = 2 });
    try Output.expect("0x8p-3", 1, 'a', .{});
    try Output.expect("0x1p+1", 1.9999, 'a', .{ .precision = 0 });
    try Output.expect("3.645200e-4951", math.floatTrueMin(f80), 'e', .{});
    try Output.expect("1.189731e+4932", math.floatMax(f80), 'e', .{});
    try Output.expect("3.14159265358979323851", 3.14159265358979323846264338327950288, 'g', .{ .precision = 21 });
}

test "the locale" {
    TestCrt.locale = .{ ',', '.' };
    defer TestCrt.locale = .{ '.', 0 };
    try expectFormat("1,5|1.234.567|-12|123", "%g|%'d|%'d|%'d", .{ @as(f64, 1.5), int(1234567), int(-12), int(123) });
    try expectFormat("1.234.567,25|  1.000", "%'.2f|%'7.0f", .{ @as(f64, 1234567.25), @as(f64, 1000) });
}
