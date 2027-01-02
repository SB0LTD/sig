//! The printf functions. One core serves formats of bytes and of wide characters.
//!
//! Floating point numbers are exact: the whole value is expanded into words of 9 decimal digits, and
//! then cut and rounded in the current rounding mode. That is musl's method.

const builtin = @import("builtin");
const std = @import("std");
const math = std.math;
const symbol = @import("../../c.sig").symbol;
const internal = @import("../internal.sig");
const io = @import("impl.sig");
const core = @import("core.sig");
const chars = @import("chars.sig");
const FILE = io.FILE;
const Flag = io.Flag;
const VaList = io.VaList;
const VaParam = io.VaParam;
const wchar_t = io.wchar_t;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&printf, "printf");
        symbol(&fprintf, "fprintf");
        symbol(&dprintf, "dprintf");
        symbol(&sprintf, "sprintf");
        symbol(&snprintf, "snprintf");
        symbol(&asprintf, "asprintf");
        symbol(&vprintf, "vprintf");
        symbol(&vfprintf, "vfprintf");
        symbol(&vdprintf, "vdprintf");
        symbol(&vsprintf, "vsprintf");
        symbol(&vsnprintf, "vsnprintf");
        symbol(&vasprintf, "vasprintf");

        symbol(&wprintf, "wprintf");
        symbol(&fwprintf, "fwprintf");
        symbol(&swprintf, "swprintf");
        symbol(&vwprintf, "vwprintf");
        symbol(&vfwprintf, "vfwprintf");
        symbol(&vswprintf, "vswprintf");
    }
}

/// No result is longer.
const max = math.maxInt(c_int);

/// Invalid sets EINVAL, Overflow EOVERFLOW; for Failed the error is known already.
const Error = error{ Invalid, Overflow, Failed };

// ------------------------------------------------------------------------------------- Arguments

const Kind = enum(u8) {
    none,
    pointer,
    int,
    uint,
    long,
    ulong,
    longlong,
    ulonglong,
    short,
    ushort,
    char,
    uchar,
    ptrdiff,
    size,
    double,
    longdouble,
    /// The conversion takes no argument.
    nothing,
};

const Value = extern union {
    i: u64,
    f: c_longdouble,
    p: ?*anyopaque,
};

fn signed(x: i64) Value {
    return .{ .i = @bitCast(x) };
}

fn unsigned(x: u64) Value {
    return .{ .i = x };
}

fn nextValue(kind: Kind, ap: *VaList) Value {
    return switch (kind) {
        .none, .nothing => unsigned(0),
        .pointer => .{ .p = @cVaArg(ap, ?*anyopaque) },
        .int => signed(@cVaArg(ap, c_int)),
        .uint => unsigned(@cVaArg(ap, c_uint)),
        .long => signed(@cVaArg(ap, c_long)),
        .ulong => unsigned(@cVaArg(ap, c_ulong)),
        .longlong => signed(@cVaArg(ap, c_longlong)),
        .ulonglong => unsigned(@cVaArg(ap, c_ulonglong)),
        // C passes what is smaller than an int as an int.
        .short => signed(@as(i16, @truncate(@cVaArg(ap, c_int)))),
        .ushort => unsigned(@as(u16, @truncate(@cVaArg(ap, c_uint)))),
        .char => signed(@as(i8, @truncate(@cVaArg(ap, c_int)))),
        .uchar => unsigned(@as(u8, @truncate(@cVaArg(ap, c_uint)))),
        .ptrdiff => signed(@cVaArg(ap, isize)),
        .size => unsigned(@cVaArg(ap, usize)),
        .double => .{ .f = @cVaArg(ap, f64) },
        .longdouble => .{ .f = @cVaArg(ap, c_longdouble) },
    };
}

// --------------------------------------------------------------------------------- The directives

/// The length modifiers. `z` and `t` are one.
const Size = enum { none, l, ll, h, hh, L, z, j };

const Flags = struct {
    /// `#`
    alternative: bool = false,
    /// `0`
    zeros: bool = false,
    /// `-`
    left: bool = false,
    /// A space.
    space: bool = false,
    /// `+`
    plus: bool = false,
};

const Spec = struct {
    flags: Flags = .{},
    width: usize = 0,
    /// -1: none.
    precision: c_int = -1,
};

fn argumentKind(size: Size, conversion: u8) ?Kind {
    return switch (conversion) {
        'd', 'i' => switch (size) {
            .none => .int,
            .l => .long,
            .ll, .j => .longlong,
            .h => .short,
            .hh => .char,
            .z => .ptrdiff,
            .L => null,
        },
        'o', 'u', 'x', 'X' => switch (size) {
            .none => .uint,
            .l => .ulong,
            .ll, .j => .ulonglong,
            .h => .ushort,
            .hh => .uchar,
            .z => .size,
            .L => null,
        },
        'e', 'f', 'g', 'a', 'E', 'F', 'G', 'A' => switch (size) {
            .none, .l => .double,
            .L => .longdouble,
            else => null,
        },
        'c' => switch (size) {
            .none => .int,
            .l => .uint,
            else => null,
        },
        's' => if (size == .none or size == .l) .pointer else null,
        'C' => if (size == .none) .uint else null,
        'S' => if (size == .none) .pointer else null,
        'p' => if (size == .none) .size else null,
        'm' => if (size == .none) .nothing else null,
        'n' => .pointer,
        else => null,
    };
}

fn storeCount(to: ?*anyopaque, size: Size, count: usize) void {
    switch (size) {
        .none => storeAs(c_int, to, count),
        .l => storeAs(c_long, to, count),
        .ll => storeAs(c_longlong, to, count),
        .h => storeAs(c_short, to, count),
        .hh => storeAs(i8, to, count),
        .z => storeAs(usize, to, count),
        .j => storeAs(u64, to, count),
        .L => {},
    }
}

fn storeAs(comptime T: type, to: ?*anyopaque, count: usize) void {
    const p: *T = @ptrCast(@alignCast(to.?));
    p.* = @truncate(@as(@Int(@typeInfo(T).int.signedness, 64), @intCast(count)));
}

/// The characters of a format, and its output.
fn Format(comptime Char: type) type {
    return struct {
        const wide = Char != u8;

        fn code(char: Char) u32 {
            return if (wide) @bitCast(char) else char;
        }

        fn isDigit(char: Char) bool {
            return code(char) -% '0' < 10;
        }

        /// The argument's number in "3$", which `s` may begin with.
        fn position(s: [*:0]const Char) Error!?usize {
            if (!isDigit(s[0]) or s[1] != '$') return null;
            if (s[0] == '0') return error.Invalid;
            return code(s[0]) - '0';
        }

        /// -1 if it is larger than an int.
        fn number(s: *[*:0]const Char) c_int {
            var n: c_int = 0;
            while (isDigit(s.*[0])) : (s.* += 1) {
                if (n < 0) continue;
                const digit: c_int = @intCast(code(s.*[0]) - '0');
                const larger = @as(i64, n) * 10 + digit;
                n = math.cast(c_int, larger) orelse -1;
            }
            return n;
        }

        /// The value of a `*`, which `s` is behind.
        fn star(s: *[*:0]const Char, writing: bool, positional: *bool, ap: *VaList, values: *[10]Value, kinds: *[10]Kind) Error!c_int {
            if (try position(s.*)) |n| {
                positional.* = true;
                s.* += 2;
                if (writing) return if (kinds[n] == .none) error.Invalid else @truncate(@as(i64, @bitCast(values[n].i)));
                kinds[n] = .int;
                return 0;
            }
            if (positional.*) return error.Invalid;
            return if (writing) @cVaArg(ap, c_int) else 0;
        }

        /// Without a stream it checks the format. If that numbers its arguments, this fills `values`.
        fn run(stream: ?*FILE, format: [*:0]const Char, ap: *VaList, values: *[10]Value, kinds: *[10]Kind) Error!c_int {
            var s = format;
            var positional = false;
            var count: usize = 0;
            var added: usize = 0;
            while (true) {
                // C says this for snprintf only. Stopping at once keeps the result of %n right.
                if (added > max - count) return error.Overflow;
                count += added;
                if (s[0] == 0) break;

                // Text, in which "%%" is a percent sign.
                const start = s;
                while (s[0] != 0 and s[0] != '%') s += 1;
                var end = s;
                while (s[0] == '%' and s[1] == '%') : (s += 2) end += 1;
                const text = start[0 .. (@intFromPtr(end) - @intFromPtr(start)) / @sizeOf(Char)];
                if (text.len > max - count) return error.Overflow;
                added = text.len;
                if (added != 0) {
                    if (stream) |f| literal(f, text);
                    continue;
                }
                s += 1;

                const numbered = try position(s);
                if (numbered != null) {
                    positional = true;
                    s += 2;
                }

                var spec: Spec = .{};
                while (true) : (s += 1) switch (code(s[0])) {
                    '#' => spec.flags.alternative = true,
                    '0' => spec.flags.zeros = true,
                    '-' => spec.flags.left = true,
                    ' ' => spec.flags.space = true,
                    '+' => spec.flags.plus = true,
                    '\'' => {},
                    else => break,
                };

                if (s[0] == '*') {
                    s += 1;
                    const width = try star(&s, stream != null, &positional, ap, values, kinds);
                    if (width < 0) spec.flags.left = true;
                    spec.width = @abs(width);
                } else {
                    spec.width = math.cast(usize, number(&s)) orelse return error.Overflow;
                }

                var too_precise = false;
                if (s[0] == '.') {
                    s += 1;
                    if (s[0] == '*') {
                        s += 1;
                        spec.precision = @max(try star(&s, stream != null, &positional, ap, values, kinds), -1);
                    } else {
                        spec.precision = number(&s);
                        too_precise = spec.precision < 0;
                    }
                }

                const size: Size = switch (code(s[0])) {
                    'l' => if (s[1] == 'l') .ll else .l,
                    'h' => if (s[1] == 'h') .hh else .h,
                    'L' => .L,
                    'z', 't' => .z,
                    'j' => .j,
                    else => .none,
                };
                s += @as(usize, switch (size) {
                    .none => 0,
                    .ll, .hh => 2,
                    else => 1,
                });
                var conversion = math.cast(u8, code(s[0])) orelse return error.Invalid;
                const kind = argumentKind(size, conversion) orelse return error.Invalid;
                s += 1;

                var value: Value = undefined;
                if (kind == .nothing) {
                    if (numbered != null) return error.Invalid;
                } else if (numbered) |n| {
                    if (stream == null) kinds[n] = kind else if (kinds[n] == .none) return error.Invalid else value = values[n];
                } else {
                    // One format cannot have both kinds. The rest is only checked when its turn comes.
                    if (positional) return error.Invalid;
                    if (stream == null) return 0;
                    value = nextValue(kind, ap);
                }

                const f = stream orelse continue;
                if (f.hasFailed()) return error.Failed;
                if (spec.width > max - count) return error.Overflow;
                if (spec.flags.left) spec.flags.zeros = false;
                if (size == .l and (conversion == 'c' or conversion == 's')) conversion -= 32;

                switch (conversion) {
                    'n' => {
                        storeCount(value.p, size, count);
                        added = 0;
                    },
                    'c' => added = try character(f, @truncate(value.i), spec),
                    'C' => added = try wideCharacter(f, @truncate(value.i), spec),
                    's' => added = try string(f, if (value.p) |p| @ptrCast(p) else "(null)", spec),
                    'S' => added = try wideString(f, if (value.p) |p| @ptrCast(@alignCast(p)) else &wide_null, spec),
                    'm' => added = try string(f, strerror(internal.getErrno()), spec),
                    else => {
                        if (too_precise or spec.precision > max - @as(i64, @intCast(count))) return error.Overflow;
                        added = if (kind == .double or kind == .longdouble)
                            // Its large frame is only there while it runs.
                            try @call(.never_inline, formatFloat, .{ Long, f, @as(Long, @floatCast(value.f)), spec, conversion })
                        else
                            try formatInteger(f, value.i, spec, conversion);
                    },
                }
            }

            if (stream != null) return @intCast(count);
            if (!positional) return 0;
            // Every argument up to the last one needs a type.
            var n: usize = 1;
            while (n < kinds.len and kinds[n] != .none) : (n += 1) values[n] = nextValue(kinds[n], ap);
            while (n < kinds.len) : (n += 1) if (kinds[n] != .none) return error.Invalid;
            return 1;
        }

        fn literal(f: *FILE, text: []const Char) void {
            if (!wide) return write(f, text);
            for (text) |char| putWide(f, char);
        }

        fn character(f: *FILE, byte: u8, spec: Spec) Error!usize {
            if (wide) return wideCharacter(f, btowc(byte), spec);
            return padded(f, &.{byte}, spec);
        }

        fn wideCharacter(f: *FILE, char: u32, spec: Spec) Error!usize {
            if (!wide) {
                if (char == 0) return padded(f, &.{0}, spec);
                const text = [_:0]wchar_t{@bitCast(char)};
                return wideString(f, &text, .{ .flags = spec.flags, .width = spec.width });
            }
            const total = @max(spec.width, 1);
            if (!spec.flags.left) fill(f, ' ', total - 1);
            putWide(f, @bitCast(char));
            if (spec.flags.left) fill(f, ' ', total - 1);
            return total;
        }

        fn string(f: *FILE, text: [*:0]const u8, spec: Spec) Error!usize {
            const bound: usize = if (spec.precision < 0) max else @intCast(spec.precision);
            if (!wide) {
                var len: usize = 0;
                while (len < bound and text[len] != 0) len += 1;
                if (spec.precision < 0 and text[len] != 0) return error.Overflow;
                return padded(f, text[0..len], spec);
            }
            var char: wchar_t = undefined;
            var len: usize = 0;
            var at: usize = 0;
            while (len < bound) : (len += 1) {
                const n = chars.mbtowc(&char, text + at, io.mb_len_max);
                if (n < 0) return error.Failed;
                if (n == 0) break;
                at += @intCast(n);
            }
            if (spec.precision < 0 and text[at] != 0) return error.Overflow;
            const total = @max(spec.width, len);
            if (!spec.flags.left) fill(f, ' ', total - len);
            at = 0;
            for (0..len) |_| {
                const n = chars.mbtowc(&char, text + at, io.mb_len_max);
                if (n <= 0) return error.Failed;
                at += @intCast(n);
                putWide(f, char);
            }
            if (spec.flags.left) fill(f, ' ', total - len);
            return total;
        }

        fn wideString(f: *FILE, text: [*:0]const wchar_t, spec: Spec) Error!usize {
            const bound: usize = if (spec.precision < 0) max else @intCast(spec.precision);
            var len: usize = 0;
            if (wide) {
                while (len < bound and text[len] != 0) len += 1;
                if (spec.precision < 0 and text[len] != 0) return error.Overflow;
                const total = @max(spec.width, len);
                if (!spec.flags.left) fill(f, ' ', total - len);
                for (text[0..len]) |char| putWide(f, char);
                if (spec.flags.left) fill(f, ' ', total - len);
                return total;
            }

            // The width and the precision count bytes; no character is cut.
            var bytes: [io.mb_len_max]u8 = undefined;
            var n: usize = 0;
            while (len < bound and text[n] != 0) : (n += 1) {
                const one = chars.wctomb(&bytes, text[n]);
                if (one < 0) return error.Failed;
                if (one > bound - len) break;
                len += @intCast(one);
            }
            if (spec.precision < 0 and text[n] != 0) return error.Overflow;
            const total = @max(spec.width, len);
            if (!spec.flags.left) fill(f, ' ', total - len);
            for (text[0..n]) |char| {
                const one = chars.wctomb(&bytes, char);
                if (one > 0) write(f, bytes[0..@intCast(one)]);
            }
            if (spec.flags.left) fill(f, ' ', total - len);
            return total;
        }
    };
}

const wide_null = [_:0]wchar_t{ '(', 'n', 'u', 'l', 'l', ')' };

extern "c" fn strerror(c_int) [*:0]const u8;
extern "c" fn btowc(c_int) u32;

// ---------------------------------------------------------------------------------------- Output

fn write(f: *FILE, bytes: []const u8) void {
    if (!f.hasFailed()) _ = io.writeBuffered(bytes.ptr, bytes.len, f);
}

fn putWide(f: *FILE, char: wchar_t) void {
    if (!f.hasFailed()) _ = chars.putWideUnlocked(char, f);
}

fn fill(f: *FILE, byte: u8, count: usize) void {
    if (count == 0) return;
    var block: [256]u8 = undefined;
    @memset(block[0..@min(count, block.len)], byte);
    var left = count;
    while (left != 0) {
        const n = @min(left, block.len);
        write(f, block[0..n]);
        left -= n;
    }
}

fn padded(f: *FILE, text: []const u8, spec: Spec) usize {
    const total = @max(spec.width, text.len);
    if (!spec.flags.left) fill(f, ' ', total - text.len);
    write(f, text);
    if (spec.flags.left) fill(f, ' ', total - text.len);
    return total;
}

/// What is in front of a number of `len` characters: spaces, sign or base, zeros. Returns how long it
/// all is; `after` writes the spaces behind it.
fn before(f: *FILE, prefix: []const u8, len: usize, spec: Spec) usize {
    const own = prefix.len + len;
    const total = @max(spec.width, own);
    if (!spec.flags.left and !spec.flags.zeros) fill(f, ' ', total - own);
    write(f, prefix);
    if (spec.flags.zeros) fill(f, '0', total - own);
    return total;
}

fn after(f: *FILE, prefix: []const u8, len: usize, spec: Spec) void {
    if (spec.flags.left) fill(f, ' ', spec.width -| (prefix.len + len));
}

// --------------------------------------------------------------------------------------- Integers

/// Writes the digits before `end` and returns where they begin. 0 has none.
fn decimal(value: u64, buf: []u8) usize {
    var at = buf.len;
    var long = value;
    while (long > math.maxInt(usize)) : (long /= 10) {
        at -= 1;
        buf[at] = @intCast('0' + long % 10);
    }
    var x: usize = @intCast(long);
    while (x != 0) : (x /= 10) {
        at -= 1;
        buf[at] = @intCast('0' + x % 10);
    }
    return at;
}

fn formatInteger(f: *FILE, given: u64, asked: Spec, conversion: u8) error{Overflow}!usize {
    var spec = asked;
    if (spec.precision >= 0) spec.flags.zeros = false;
    var precision = spec.precision;
    var value = given;
    var prefix: []const u8 = "";
    var buf: [24]u8 = undefined;
    var at: usize = buf.len;

    switch (conversion) {
        'd', 'i', 'u' => {
            if (conversion != 'u') {
                if (@as(i64, @bitCast(value)) < 0) {
                    value = 0 -% value;
                    prefix = "-";
                } else if (spec.flags.plus) {
                    prefix = "+";
                } else if (spec.flags.space) {
                    prefix = " ";
                }
            }
            at = decimal(value, &buf);
        },
        'o' => {
            var x = value;
            while (x != 0) : (x >>= 3) {
                at -= 1;
                buf[at] = '0' + @as(u8, @as(u3, @truncate(x)));
            }
            // One zero in front.
            if (spec.flags.alternative) precision = @max(precision, @as(c_int, @intCast(buf.len - at + 1)));
        },
        else => {
            const upper = conversion == 'X';
            if (conversion == 'p') precision = @max(precision, 2 * @sizeOf(usize));
            const digits = if (upper) "0123456789ABCDEF" else "0123456789abcdef";
            var x = value;
            while (x != 0) : (x >>= 4) {
                at -= 1;
                buf[at] = digits[@as(u4, @truncate(x))];
            }
            if (value != 0 and (spec.flags.alternative or conversion == 'p')) prefix = if (upper) "0X" else "0x";
        },
    }

    const digits = buf[at..];
    // Without a precision 0 is one digit, with a precision of 0 it is none.
    const least: usize = if (precision < 0) 1 else @intCast(precision);
    const len = @max(digits.len, least);
    if (len > max - prefix.len) return error.Overflow;
    const total = before(f, prefix, len, spec);
    fill(f, '0', len - digits.len);
    write(f, digits);
    after(f, prefix, len, spec);
    return total;
}

// -------------------------------------------------------------------------------- Floating point

/// `c_longdouble` by its own name, which `std.math` wants.
pub const Long = switch (@typeInfo(c_longdouble).float.bits) {
    64 => f64,
    80 => f80,
    128 => f128,
    else => @compileError("unknown long double"),
};

const billion = 1_000_000_000;

fn signOf(negative: bool, flags: Flags) []const u8 {
    return if (negative) "-" else if (flags.plus) "+" else if (flags.space) " " else "";
}

/// A letter, the sign and at least `least` digits.
fn exponentText(buf: *[12]u8, letter: u8, exponent: i32, least: usize) []const u8 {
    var at = decimal(@abs(exponent), buf);
    while (buf.len - at < least) {
        at -= 1;
        buf[at] = '0';
    }
    at -= 2;
    buf[at] = letter;
    buf[at + 1] = if (exponent < 0) '-' else '+';
    return buf[at..];
}

fn formatFloat(comptime T: type, f: *FILE, given: T, asked: Spec, conversion: u8) error{Overflow}!usize {
    var spec = asked;
    const negative = math.signbit(given);
    const prefix = signOf(negative, spec.flags);
    const upper = (conversion & 32) == 0;
    if (!math.isFinite(given)) {
        spec.flags.zeros = false;
        const text = if (math.isNan(given)) (if (upper) "NAN" else "nan") else (if (upper) "INF" else "inf");
        const total = before(f, prefix, text.len, spec);
        write(f, text);
        after(f, prefix, text.len, spec);
        return total;
    }
    return if ((conversion | 32) == 'a')
        formatHex(T, f, given, negative, spec, upper)
    else
        formatDecimal(T, f, given, negative, prefix, spec, conversion);
}

/// The value as a number from 1 up to 2, and its exponent.
fn split(comptime T: type, given: T) struct { T, i32 } {
    const parts = math.frexp(@abs(given));
    return .{ parts.significand * 2, if (given == 0) 0 else parts.exponent - 1 };
}

fn formatHex(comptime T: type, f: *FILE, given: T, negative: bool, spec: Spec, upper: bool) error{Overflow}!usize {
    const bits = math.floatFractionalBits(T) + 1;
    var y: T, const e2: i32 = split(T, given);

    // The first digit is 1, and all bits behind it fit into `bits / 4` digits. To round to fewer, add a
    // number so large that the sum has no room for the bits to lose, and subtract it again.
    const wanted = spec.precision;
    if (wanted >= 0 and wanted < bits / 4 - 1) {
        const round = math.ldexp(@as(T, 8), bits % 4 + 4 * (bits / 4 - 1 - wanted));
        if (negative) {
            y = -y;
            y -= round;
            y += round;
            y = -y;
        } else {
            y += round;
            y -= round;
        }
    }

    const digits = if (upper) "0123456789ABCDEF" else "0123456789abcdef";
    var buf: [9 + bits / 4]u8 = undefined;
    var n: usize = 0;
    while (true) {
        const digit: u8 = @intFromFloat(y);
        buf[n] = digits[digit];
        n += 1;
        y = 16 * (y - @as(T, @floatFromInt(digit)));
        if (n == 1 and (y != 0 or wanted > 0 or spec.flags.alternative)) {
            buf[n] = '.';
            n += 1;
        }
        if (y == 0) break;
    }

    var ebuf: [12]u8 = undefined;
    const exponent = exponentText(&ebuf, if (upper) 'P' else 'p', e2, 1);
    var sign_buf: [3]u8 = undefined;
    const sign = signOf(negative, spec.flags);
    @memcpy(sign_buf[0..sign.len], sign);
    @memcpy(sign_buf[sign.len..][0..2], if (upper) "0X" else "0x");
    const prefix = sign_buf[0 .. sign.len + 2];

    // The first digit and the point, then `wanted` digits.
    const least: usize = if (wanted > 0) @as(usize, @intCast(wanted)) + 2 else 0;
    if (least > max - exponent.len - prefix.len) return error.Overflow;
    const zeros = least -| n;
    const len = n + zeros + exponent.len;
    const total = before(f, prefix, len, spec);
    write(f, buf[0..n]);
    fill(f, '0', zeros);
    write(f, exponent);
    after(f, prefix, len, spec);
    return total;
}

/// The digits of a word of 9. Returns them without zeros in front, or all 9.
fn wordText(buf: *[9]u8, word: u32, all: bool) []const u8 {
    var at = decimal(word, buf);
    if (all) {
        @memset(buf[0..at], '0');
        at = 0;
    } else if (at == buf.len) {
        at -= 1;
        buf[at] = '0';
    }
    return buf[at..];
}

fn formatDecimal(
    comptime T: type,
    f: *FILE,
    given: T,
    negative: bool,
    prefix: []const u8,
    spec: Spec,
    conversion: u8,
) error{Overflow}!usize {
    const bits = math.floatFractionalBits(T) + 1;
    const max_exponent = math.floatExponentMax(T) + 1;
    // Room for the mantissa, and for the exponent.
    const words = (bits + 28) / 29 + 1 + (max_exponent + bits + 28 + 8) / 9;
    const lower = conversion | 32;
    const alternative = spec.flags.alternative;

    // `big[a..z]` is the number in words of 9 digits; `big[r]` is the last before the point.
    var big: [words]u32 = undefined;
    var y: T, var e2: i32 = split(T, given);
    if (y != 0) {
        y *= 1 << 28;
        e2 -= 28;
    }
    const r: usize = if (e2 < 0) 0 else words - bits - 1;
    var a = r;
    var z = r;
    while (true) {
        const word: u32 = @intFromFloat(y);
        big[z] = word;
        z += 1;
        y = billion * (y - @as(T, @floatFromInt(word)));
        if (y == 0) break;
    }

    var p: i64 = if (spec.precision < 0) 6 else spec.precision;
    while (e2 > 0) {
        const shift: u5 = @intCast(@min(29, e2));
        var carry: u32 = 0;
        var d = z;
        while (d > a) {
            d -= 1;
            const x = (@as(u64, big[d]) << shift) + carry;
            big[d] = @intCast(x % billion);
            carry = @intCast(x / billion);
        }
        if (carry != 0) {
            a -= 1;
            big[a] = carry;
        }
        while (z > a and big[z - 1] == 0) z -= 1;
        e2 -= shift;
    }
    const need: u64 = 1 + (@as(u64, @intCast(p)) + bits / 3 + 8) / 9;
    // `a` gets to `z` when a tiny number has no digit within the precision.
    while (e2 < 0 and a < z) {
        const shift: u5 = @intCast(@min(9, -e2));
        const low = (@as(u32, 1) << shift) - 1;
        var carry: u32 = 0;
        for (big[a..z]) |*word| {
            const rest = word.* & low;
            word.* = (word.* >> shift) + carry;
            carry = (@as(u32, billion) >> shift) * rest;
        }
        if (big[a] == 0) a += 1;
        if (carry != 0) {
            big[z] = carry;
            z += 1;
        }
        // Nothing behind the precision is needed, and there can be much of it.
        const from = if (lower == 'f') r else a;
        if (z > from and z - from > need) z = from + @as(usize, @intCast(need));
        e2 += shift;
    }

    var e: i32 = if (a < z) decimalExponent(big[a], a, r) else 0;

    // Round. `j` is how many digits behind the point stay; below 0, how many before it go.
    const j = p - (if (lower == 'f') 0 else e) - @intFromBool(lower == 'g' and p != 0);
    if (j < 9 * (@as(i64, @intCast(z)) - @as(i64, @intCast(r)) - 1)) {
        var d: usize = @intCast(@as(i64, @intCast(r)) + 1 + @divFloor(j, 9));
        var unit: u32 = 10;
        for (@as(usize, @intCast(@mod(j, 9))) + 1..9) |_| unit *= 10;
        const rest = big[d] % unit;
        if (rest != 0 or d + 1 != z) {
            // The processor decides, so that its rounding mode counts: an odd or an even number of 2^bits,
            // and a part of its last place that is smaller than the half, the half or larger.
            var round: T = comptime math.ldexp(@as(T, 1), bits);
            if (((big[d] / unit) & 1) != 0 or (unit == billion and d > a and (big[d - 1] & 1) != 0)) round += 2;
            var small: T = if (rest < unit / 2) 0.5 else if (rest == unit / 2 and d + 1 == z) 1.0 else 1.5;
            if (negative) {
                round = -round;
                small = -small;
            }
            big[d] -= rest;
            if (round + small != round) {
                big[d] += unit;
                while (big[d] >= billion) {
                    big[d] = 0;
                    // `a` can be behind `d` when the digits that stay are all 0.
                    if (d <= a) {
                        a = d - 1;
                        big[a] = 0;
                    }
                    d -= 1;
                    big[d] += 1;
                }
                // The word that got the carry may be in front of the others.
                e = decimalExponent(big[a], a, r);
            }
        }
        if (z > d + 1) z = d + 1;
    }
    while (z > a and big[z - 1] == 0) z -= 1;

    var exponential = lower == 'e';
    if (lower == 'g') {
        if (p == 0) p = 1;
        exponential = !(p > e and e >= -4);
        p -= if (exponential) 1 else e + 1;
        if (!alternative) {
            var zeros: i64 = 9;
            if (z > a and big[z - 1] != 0) {
                zeros = 0;
                var unit: u32 = 10;
                while (big[z - 1] % unit == 0) : (unit *= 10) zeros += 1;
            }
            const behind = 9 * (@as(i64, @intCast(z)) - @as(i64, @intCast(r)) - 1) - zeros;
            p = @min(p, @max(0, behind + (if (exponential) e else 0)));
        }
    }

    const point = p != 0 or alternative;
    var len: i64 = 1 + p + @intFromBool(point);
    var ebuf: [12]u8 = undefined;
    var exponent: []const u8 = "";
    if (exponential) {
        exponent = exponentText(&ebuf, if ((conversion & 32) == 0) 'E' else 'e', e, 2);
        len += @intCast(exponent.len);
    } else if (e > 0) len += e;
    if (len > max - @as(i64, @intCast(prefix.len))) return error.Overflow;

    const total = before(f, prefix, @intCast(len), spec);
    var buf: [9]u8 = undefined;
    if (!exponential) {
        if (a > r) a = r;
        for (big[a .. r + 1], 0..) |word, k| write(f, wordText(&buf, word, k != 0));
        if (point) write(f, ".");
        var d = r + 1;
        while (d < z and p > 0) : (d += 1) {
            write(f, wordText(&buf, big[d], true)[0..@intCast(@min(9, p))]);
            p -= 9;
        }
        if (p > 0) fill(f, '0', @intCast(p));
    } else {
        const first = wordText(&buf, if (z > a) big[a] else 0, false);
        write(f, first[0..1]);
        if (point) write(f, ".");
        var text = first[1..];
        var d = a;
        while (true) {
            write(f, text[0..@intCast(@min(@as(i64, @intCast(text.len)), p))]);
            p -= @intCast(text.len);
            d += 1;
            if (d >= z or p <= 0) break;
            text = wordText(&buf, big[d], true);
        }
        if (p > 0) fill(f, '0', @intCast(p));
        write(f, exponent);
    }
    after(f, prefix, @intCast(len), spec);
    return total;
}

/// The exponent of a number whose first word, at `a`, is this one.
fn decimalExponent(word: u32, a: usize, r: usize) i32 {
    var e: i32 = 9 * (@as(i32, @intCast(r)) - @as(i32, @intCast(a)));
    var unit: u32 = 10;
    while (word >= unit) : (unit *= 10) e += 1;
    return e;
}

// ------------------------------------------------------------------------------------ The functions

fn failure(e: Error) c_int {
    switch (e) {
        error.Invalid => io.fail(.INVAL),
        error.Overflow => io.fail(.OVERFLOW),
        error.Failed => {},
    }
    return -1;
}

fn print(comptime Char: type, f: *FILE, format: [*:0]const Char, ap: *VaList) c_int {
    var kinds: [10]Kind = @splat(.none);
    var values: [10]Value = undefined;
    _ = Format(Char).run(null, format, ap, &values, &kinds) catch |e| return failure(e);

    const locked = f.acquire();
    defer f.release(locked);
    if (Char != u8) _ = chars.fwide(f, 1);
    const old_error = f.flags & Flag.failed;
    f.flags &= ~@as(c_uint, Flag.failed);

    // A stream without a buffer gets one for this call.
    var buf: [80]u8 = undefined;
    const own = f.buf;
    const borrows = f.buf_size == 0;
    if (borrows) {
        f.buf = &buf;
        f.buf_size = buf.len;
        f.leaveWriting();
    }
    var result: c_int = -1;
    if (f.wend != null or io.toWrite(f) == 0)
        result = Format(Char).run(f, format, ap, &values, &kinds) catch |e| failure(e);
    if (borrows) {
        _ = f.write.?(f, null, 0);
        if (f.wpos == null) result = -1;
        f.buf = own;
        f.buf_size = 0;
        f.leaveWriting();
    }
    if (f.hasFailed()) result = -1;
    f.flags |= old_error;
    return result;
}

pub fn vfprintf(noalias f: *FILE, noalias format: [*:0]const u8, ap: VaParam) callconv(.c) c_int {
    var list = io.vaCopy(ap);
    return print(u8, f, format, &list);
}

fn vprintf(noalias format: [*:0]const u8, ap: VaParam) callconv(.c) c_int {
    return vfprintf(&core.standard_output, format, ap);
}

fn printf(noalias format: [*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return print(u8, &core.standard_output, format, &ap);
}

fn fprintf(noalias f: *FILE, noalias format: [*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return print(u8, f, format, &ap);
}

fn printToDescriptor(fd: c_int, format: [*:0]const u8, ap: *VaList) c_int {
    var unused: [1]u8 = undefined;
    var f: FILE = .{ .fd = fd, .lbf = io.eof, .write = &core.descriptorWrite, .buf = &unused, .lock = -1 };
    return print(u8, &f, format, ap);
}

fn vdprintf(fd: c_int, noalias format: [*:0]const u8, ap: VaParam) callconv(.c) c_int {
    var list = io.vaCopy(ap);
    return printToDescriptor(fd, format, &list);
}

fn dprintf(fd: c_int, noalias format: [*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return printToDescriptor(fd, format, &ap);
}

/// Memory for a string, and how many bytes of it are left before the terminator.
const Target = struct {
    to: [*]u8,
    left: usize,

    fn append(t: *Target, bytes: [*c]const u8, len: usize) void {
        const n = @min(len, t.left);
        if (n == 0) return;
        @memcpy(t.to[0..n], bytes[0..n]);
        t.to += n;
        t.left -= n;
    }

    fn write(f: *FILE, bytes: [*c]const u8, len: usize) callconv(.c) usize {
        const t: *Target = @ptrCast(@alignCast(f.cookie.?));
        t.append(f.wbase, f.pending());
        t.append(bytes, len);
        t.to[0] = 0;
        f.wpos = f.buf;
        f.wbase = f.buf;
        // As if all had been written: the result counts what did not fit.
        return len;
    }
};

fn printToString(out: ?[*]u8, size: usize, format: [*:0]const u8, ap: *VaList) c_int {
    var unused: [1]u8 = undefined;
    var nowhere: [1]u8 = undefined;
    var target: Target = .{ .to = if (size != 0) out.? else &nowhere, .left = size -| 1 };
    var f: FILE = .{ .lbf = io.eof, .write = &Target.write, .lock = -1, .buf = &unused, .cookie = &target };
    target.to[0] = 0;
    return print(u8, &f, format, ap);
}

fn vsnprintf(noalias out: ?[*]u8, size: usize, noalias format: [*:0]const u8, ap: VaParam) callconv(.c) c_int {
    var list = io.vaCopy(ap);
    return printToString(out, size, format, &list);
}

fn snprintf(noalias out: ?[*]u8, size: usize, noalias format: [*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return printToString(out, size, format, &ap);
}

fn vsprintf(noalias out: [*]u8, noalias format: [*:0]const u8, ap: VaParam) callconv(.c) c_int {
    return vsnprintf(out, max, format, ap);
}

fn sprintf(noalias out: [*]u8, noalias format: [*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return printToString(out, max, format, &ap);
}

fn printToNewMemory(out: *?[*]u8, format: [*:0]const u8, ap: *VaList) c_int {
    var first = @cVaCopy(ap);
    defer @cVaEnd(&first);
    const len = printToString(null, 0, format, &first);
    if (len < 0) return -1;
    const size = @as(usize, @intCast(len)) + 1;
    const memory = std.c.malloc(size) orelse return -1;
    out.* = @ptrCast(memory);
    return printToString(out.*, size, format, ap);
}

fn vasprintf(out: *?[*]u8, format: [*:0]const u8, ap: VaParam) callconv(.c) c_int {
    var list = io.vaCopy(ap);
    return printToNewMemory(out, format, &list);
}

fn asprintf(out: *?[*]u8, format: [*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return printToNewMemory(out, format, &ap);
}

fn vfwprintf(noalias f: *FILE, noalias format: [*:0]const wchar_t, ap: VaParam) callconv(.c) c_int {
    var list = io.vaCopy(ap);
    return print(wchar_t, f, format, &list);
}

fn fwprintf(noalias f: *FILE, noalias format: [*:0]const wchar_t, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return print(wchar_t, f, format, &ap);
}

fn vwprintf(noalias format: [*:0]const wchar_t, ap: VaParam) callconv(.c) c_int {
    return vfwprintf(&core.standard_output, format, ap);
}

fn wprintf(noalias format: [*:0]const wchar_t, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return print(wchar_t, &core.standard_output, format, &ap);
}

const WideTarget = struct {
    to: [*]wchar_t,
    left: usize,

    /// False if the bytes are no characters.
    fn append(t: *WideTarget, bytes: [*c]const u8, len: usize) bool {
        var at: usize = 0;
        while (t.left != 0 and at < len) {
            const n = chars.mbtowc(&t.to[0], bytes + at, len - at);
            if (n < 0) return false;
            at += @intCast(@max(n, 1));
            t.to += 1;
            t.left -= 1;
        }
        return true;
    }

    fn write(f: *FILE, bytes: [*c]const u8, len: usize) callconv(.c) usize {
        const t: *WideTarget = @ptrCast(@alignCast(f.cookie.?));
        const good = t.append(f.wbase, f.pending()) and t.append(bytes, len);
        t.to[0] = 0;
        if (!good) {
            f.leaveWriting();
            f.flags |= Flag.failed;
            return 0;
        }
        f.wpos = f.buf;
        f.wbase = f.buf;
        f.wend = f.buf + f.buf_size;
        return len;
    }
};

fn printToWideString(out: [*]wchar_t, size: usize, format: [*:0]const wchar_t, ap: *VaList) c_int {
    if (size == 0) return -1;
    // The stream encodes the characters, and the target decodes them.
    var buf: [256]u8 = undefined;
    var target: WideTarget = .{ .to = out, .left = size - 1 };
    var f: FILE = .{ .lbf = io.eof, .write = &WideTarget.write, .lock = -1, .buf = &buf, .buf_size = buf.len, .cookie = &target };
    const len = print(wchar_t, &f, format, ap);
    _ = WideTarget.write(&f, null, 0);
    return if (len >= 0 and @as(usize, @intCast(len)) >= size) -1 else len;
}

fn vswprintf(noalias out: [*]wchar_t, size: usize, noalias format: [*:0]const wchar_t, ap: VaParam) callconv(.c) c_int {
    var list = io.vaCopy(ap);
    return printToWideString(out, size, format, &list);
}

fn swprintf(noalias out: [*]wchar_t, size: usize, noalias format: [*:0]const wchar_t, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return printToWideString(out, size, format, &ap);
}

// ------------------------------------------------------------------------------------------ Tests

const TestOutput = struct {
    buf: [512]u8 = undefined,
    f: FILE = undefined,

    fn start(t: *TestOutput) void {
        t.f = .{ .lbf = io.eof, .lock = -1, .buf = &t.buf, .buf_size = t.buf.len };
        t.f.wbase = t.f.buf;
        t.f.wpos = t.f.buf;
        t.f.wend = t.f.buf + t.f.buf_size;
    }

    fn expect(t: *TestOutput, expected: []const u8, total: usize) !void {
        try std.testing.expectEqualStrings(expected, t.buf[0..t.f.pending()]);
        try std.testing.expectEqual(expected.len, total);
    }
};

fn expectFloat(comptime T: type, expected: []const u8, value: T, conversion: u8, spec: Spec) !void {
    var t: TestOutput = .{};
    t.start();
    try t.expect(expected, try formatFloat(T, &t.f, value, spec, conversion));
}

fn expectInteger(expected: []const u8, value: i64, conversion: u8, spec: Spec) !void {
    var t: TestOutput = .{};
    t.start();
    try t.expect(expected, try formatInteger(&t.f, @bitCast(value), spec, conversion));
}

test formatInteger {
    try expectInteger("0", 0, 'd', .{});
    try expectInteger("", 0, 'd', .{ .precision = 0 });
    try expectInteger("-42", -42, 'd', .{});
    try expectInteger("-9223372036854775808", math.minInt(i64), 'd', .{});
    try expectInteger("18446744073709551615", -1, 'u', .{});
    try expectInteger("+0042", 42, 'd', .{ .flags = .{ .plus = true }, .precision = 4 });
    try expectInteger("-0042", -42, 'd', .{ .flags = .{ .zeros = true }, .width = 5 });
    try expectInteger("  042", 42, 'd', .{ .flags = .{ .zeros = true }, .width = 5, .precision = 3 });
    try expectInteger(" 42  ", 42, 'd', .{ .flags = .{ .left = true, .space = true }, .width = 5 });
    try expectInteger("0xff", 255, 'x', .{ .flags = .{ .alternative = true } });
    try expectInteger("0X00FF", 255, 'X', .{ .flags = .{ .alternative = true, .zeros = true }, .width = 6 });
    try expectInteger("0", 0, 'x', .{ .flags = .{ .alternative = true } });
    try expectInteger("017", 15, 'o', .{ .flags = .{ .alternative = true } });
    try expectInteger("0", 0, 'o', .{ .flags = .{ .alternative = true }, .precision = 0 });
}

test "floating point of every format" {
    inline for (.{ f64, f80, f128 }) |T| {
        try expectFloat(T, "0.000000", 0, 'f', .{});
        try expectFloat(T, "-0", -@as(T, 0), 'g', .{});
        try expectFloat(T, "0.000000e+00", 0, 'e', .{});
        try expectFloat(T, "0", 0.5, 'f', .{ .precision = 0 });
        try expectFloat(T, "2", 1.5, 'f', .{ .precision = 0 });
        try expectFloat(T, "2", 2.5, 'f', .{ .precision = 0 });
        try expectFloat(T, "-4", -3.5, 'f', .{ .precision = 0 });
        try expectFloat(T, "1e+01", 9.5, 'e', .{ .precision = 0 });
        try expectFloat(T, "10.00", 9.9995, 'f', .{ .precision = 2 });
        try expectFloat(T, "999999999.5", 999999999.5, 'f', .{ .precision = 1 });
        try expectFloat(T, "1000000000", 999999999.5, 'f', .{ .precision = 0 });
        try expectFloat(T, "1.234568e+04", 12345.678, 'e', .{});
        try expectFloat(T, "12345.7", 12345.678, 'g', .{});
        try expectFloat(T, "100000", 100000, 'g', .{});
        try expectFloat(T, "1e+06", 1000000, 'g', .{});
        try expectFloat(T, "0.0001", 0.0001, 'g', .{});
        try expectFloat(T, "1E-05", 0.00001, 'G', .{});
        try expectFloat(T, "1.00000", 1, 'g', .{ .flags = .{ .alternative = true } });
        try expectFloat(T, "10000000000000000000000.0", 1e22, 'f', .{ .precision = 1 });
        try expectFloat(T, "0.0009765625000", 1.0 / 1024.0, 'f', .{ .precision = 13 });
        try expectFloat(T, "0001.5", 1.5, 'g', .{ .flags = .{ .zeros = true }, .width = 6 });
        try expectFloat(T, "+1.5  ", 1.5, 'g', .{ .flags = .{ .left = true, .plus = true }, .width = 6 });
        try expectFloat(T, "  -inf", -math.inf(T), 'f', .{ .flags = .{ .zeros = true }, .width = 6 });
        try expectFloat(T, "NAN", math.nan(T), 'F', .{});
        try expectFloat(T, "0x1p+0", 1, 'a', .{});
        try expectFloat(T, "0x0p+0", 0, 'a', .{});
        try expectFloat(T, "-0X1.8P-1", -0.75, 'A', .{});
        try expectFloat(T, "0x1.80p+1", 3, 'a', .{ .precision = 2 });
        try expectFloat(T, "0x1.ap+0", 1.65625 - 0.03125, 'a', .{ .precision = 1 });
    }
    try expectFloat(f64, "0.10000000000000001", 0.1, 'g', .{ .precision = 17 });
    try expectFloat(f64, "0.1000000000000000055511151231257827021181583404541015625", 0.1, 'f', .{ .precision = 55 });
    try expectFloat(f64, "0x1.999999999999ap-4", 0.1, 'a', .{});
    try expectFloat(f64, "4.940656e-324", math.floatTrueMin(f64), 'e', .{});
    try expectFloat(f64, "1.797693e+308", math.floatMax(f64), 'e', .{});
    try expectFloat(f80, "3.645200e-4951", math.floatTrueMin(f80), 'e', .{});
    try expectFloat(f80, "1.189731e+4932", math.floatMax(f80), 'e', .{});
    try expectFloat(f128, "6.475175e-4966", math.floatTrueMin(f128), 'e', .{});
    try expectFloat(f128, "1.189731e+4932", math.floatMax(f128), 'e', .{});
}

fn expectPrinted(expected: []const u8, result: c_int, buf: []const u8) !void {
    try std.testing.expectEqual(@as(c_int, @intCast(expected.len)), result);
    try std.testing.expectEqualStrings(expected, std.mem.sliceTo(buf, 0));
}

fn textArgument(text: [*:0]const u8) [*:0]const u8 {
    return text;
}

test snprintf {
    if (!builtin.target.isMuslLibC() or !builtin.link_libc) return error.SkipZigTest;
    var buf: [64]u8 = undefined;
    var n: c_int = 0;
    try expectPrinted("a%b 7 x str", snprintf(&buf, buf.len, "a%%b %d %c %s", @as(c_int, 7), @as(c_int, 'x'), textArgument("str")), &buf);
    try expectPrinted("two one", snprintf(&buf, buf.len, "%2$s %1$s", textArgument("one"), textArgument("two")), &buf);
    try expectPrinted("  1.50|3", snprintf(&buf, buf.len, "%*.*f|%d", @as(c_int, 6), @as(c_int, 2), @as(f64, 1.5), @as(c_int, 3)), &buf);
    try expectPrinted("abc", snprintf(&buf, buf.len, "abc%n", &n), &buf);
    try std.testing.expectEqual(3, n);
    try expectPrinted("-1 255", snprintf(&buf, buf.len, "%hhd %hhu", @as(c_int, 255), @as(c_int, 255)), &buf);
    try expectPrinted("2.5", snprintf(&buf, buf.len, "%Lg", @as(c_longdouble, 2.5)), &buf);
    try std.testing.expectEqual(5, snprintf(&buf, 3, "%s", textArgument("hello")));
    try std.testing.expectEqualStrings("he", std.mem.sliceTo(&buf, 0));
    try std.testing.expectEqual(-1, snprintf(&buf, buf.len, "%1$d %d", @as(c_int, 1), @as(c_int, 1)));
    try std.testing.expectEqual(-1, snprintf(&buf, buf.len, "%3$d", @as(c_int, 1), @as(c_int, 1), @as(c_int, 1)));
}
