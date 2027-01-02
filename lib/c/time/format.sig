//! Times as text: `strftime` and `asctime`, and back: `strptime`.

const builtin = @import("builtin");
const std = @import("std");
const wchar_t = std.c.wchar_t;
const symbol = @import("../../c.sig").symbol;
const internal = @import("../internal.sig");
const locale_impl = @import("../locale/impl.sig");
const nl_langinfo_l = @import("../locale.sig").nl_langinfo_l;
const mbstowcs = @import("../multibyte.sig").mbstowcs;
const calendar = @import("calendar.sig");
const Tm = calendar.Tm;
const zone = @import("zone.sig");

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&strftime, "strftime");
        symbol(&strftime_l, "__strftime_l");
        symbol(&strftime_l, "strftime_l");
        symbol(&wcsftime, "wcsftime");
        symbol(&wcsftime_l, "__wcsftime_l");
        symbol(&wcsftime_l, "wcsftime_l");
        symbol(&strptime, "strptime");
        symbol(&getdate, "getdate");
        symbol(&getdate_err, "getdate_err");
        symbol(&asctime, "asctime");
        symbol(&asctime_r, "__asctime_r");
        symbol(&asctime_r, "asctime_r");
    }
}

const Locale = *align(1) const locale_impl.Locale;

/// The items of `nl_langinfo`.
const item = struct {
    const day_short = 0x20000;
    const day = 0x20007;
    const month_short = 0x2000e;
    const month = 0x2001a;
    const am = 0x20026;
    const pm = 0x20027;
    const date_time = 0x20028;
    const date = 0x20029;
    const time = 0x2002a;
    const time_am_pm = 0x2002b;
};

fn langinfo(number: c_int, locale: Locale) [:0]const u8 {
    return std.mem.span(nl_langinfo_l(number, locale));
}

const Style = struct {
    width: usize = 0,
    /// Zeros come behind a sign, and spaces before it.
    pad: enum { space, zero } = .zero,
    plus: bool = false,
};

/// Numbers and most texts have room in this.
const Buffer = [100]u8;

fn writeNumber(buf: *Buffer, value: i64, style: Style) [:0]const u8 {
    var digits: [20]u8 = undefined;
    var first: usize = digits.len;
    var rest = @abs(value);
    while (true) {
        first -= 1;
        digits[first] = '0' + @as(u8, @intCast(rest % 10));
        rest /= 10;
        if (rest == 0) break;
    }
    const number = digits[first..];
    const sign: []const u8 = if (value < 0) "-" else if (style.plus) "+" else "";
    const padding = style.width -| (number.len + sign.len);
    var len: usize = 0;
    if (style.pad == .space) {
        @memset(buf[0..padding], ' ');
        len += padding;
    }
    @memcpy(buf[len..][0..sign.len], sign);
    len += sign.len;
    if (style.pad == .zero) {
        @memset(buf[len..][0..padding], '0');
        len += padding;
    }
    @memcpy(buf[len..][0..number.len], number);
    len += number.len;
    buf[len] = 0;
    return buf[0..len :0];
}

fn isoWeekYear(tm: *const Tm) i64 {
    const year = @as(i64, tm.year) + 1900;
    if (tm.yday < 3 and isoWeek(tm) != 1) return year - 1;
    if (tm.yday > 360 and isoWeek(tm) == 1) return year + 1;
    return year;
}

/// The days since Monday.
fn sinceMonday(wday: c_int) i64 {
    return @mod(@as(i64, wday) + 6, 7);
}

/// The number of the week with the year's first Thursday is 1.
fn isoWeek(tm: *const Tm) i64 {
    const yday: i64 = tm.yday;
    const wday: i64 = tm.wday;
    const year = @as(i64, tm.year) + 1900;
    var week = @divFloor(yday + 7 - sinceMonday(tm.wday), 7);
    // 1 January was 1 to 3 days after a Monday: the week before it is also of this year.
    if (@mod(wday - yday - 2, 7) <= 2) week += 1;
    if (week == 0) {
        // The last week of the year before has the number 53 if that ended with a Thursday, or a
        // Friday in a leap year.
        const last = @mod(wday - yday - 1, 7);
        return if (last == 4 or (last == 5 and calendar.isLeap(year - 1))) 53 else 52;
    }
    if (week == 53) {
        const first = @mod(wday - yday, 7);
        if (first != 4 and (first != 3 or !calendar.isLeap(year))) return 1;
    }
    return week;
}

/// `__strftime_fmt_1`: what stands for a letter behind `%`. `pad` is the character that the
/// program wants for filling, or 0.
fn field(buf: *Buffer, letter: u8, tm: *const Tm, locale: Locale, pad: u8) ?[:0]const u8 {
    var width: usize = 2;
    var usual_pad: u8 = '0';
    const number: i64 = number: switch (letter) {
        'a', 'A' => {
            if (tm.wday < 0 or tm.wday > 6) return "-";
            return langinfo((if (letter == 'a') @as(c_int, item.day_short) else item.day) + tm.wday, locale);
        },
        'b', 'B', 'h' => {
            if (tm.mon < 0 or tm.mon > 11) return "-";
            return langinfo((if (letter == 'B') @as(c_int, item.month) else item.month_short) + tm.mon, locale);
        },
        'p' => return langinfo(if (tm.hour >= 12) item.pm else item.am, locale),

        'c' => return fields(buf, langinfo(item.date_time, locale), tm, locale),
        'r' => return fields(buf, langinfo(item.time_am_pm, locale), tm, locale),
        'x' => return fields(buf, langinfo(item.date, locale), tm, locale),
        'X' => return fields(buf, langinfo(item.time, locale), tm, locale),
        'D' => return fields(buf, "%m/%d/%y", tm, locale),
        'F' => return fields(buf, "%Y-%m-%d", tm, locale),
        'R' => return fields(buf, "%H:%M", tm, locale),
        'T' => return fields(buf, "%H:%M:%S", tm, locale),

        'n' => return "\n",
        't' => return "\t",
        '%' => return "%",
        'z' => {
            if (tm.isdst < 0) return "";
            const offset: i64 = tm.gmtoff;
            const hours = @divTrunc(offset, 3600);
            const minutes = @divTrunc(@rem(offset, 3600), 60);
            return writeNumber(buf, hours * 100 + minutes, .{ .width = 5, .plus = true });
        },
        'Z' => return if (tm.isdst < 0) "" else std.mem.span(zone.checkedName(tm.zone)),

        'C' => @divTrunc(@as(i64, tm.year) + 1900, 100),
        'd' => tm.mday,
        'e' => {
            usual_pad = '_';
            break :number tm.mday;
        },
        'g' => @rem(isoWeekYear(tm), 100),
        'G' => {
            width = 4;
            break :number isoWeekYear(tm);
        },
        'H' => tm.hour,
        'I' => if (tm.hour == 0) 12 else if (tm.hour > 12) @as(i64, tm.hour) - 12 else tm.hour,
        'j' => {
            width = 3;
            break :number @as(i64, tm.yday) + 1;
        },
        'm' => @as(i64, tm.mon) + 1,
        'M' => tm.min,
        's' => {
            width = 1;
            break :number calendar.toSeconds(tm) - tm.gmtoff;
        },
        'S' => tm.sec,
        'u' => {
            width = 1;
            break :number if (tm.wday == 0) 7 else tm.wday;
        },
        'U' => @divFloor(@as(i64, tm.yday) + 7 - tm.wday, 7),
        'V' => isoWeek(tm),
        'w' => {
            width = 1;
            break :number tm.wday;
        },
        'W' => @divFloor(@as(i64, tm.yday) + 7 - sinceMonday(tm.wday), 7),
        'y' => @intCast(@abs(@rem(@as(i64, tm.year) + 1900, 100))),
        'Y' => {
            const year = @as(i64, tm.year) + 1900;
            if (year >= 10000) return writeNumber(buf, year, .{ .plus = true });
            width = 4;
            break :number year;
        },
        else => return null,
    };
    return writeNumber(buf, number, switch (if (pad != 0) pad else usual_pad) {
        '-' => .{},
        '_' => .{ .width = width, .pad = .space },
        else => .{ .width = width },
    });
}

fn fields(buf: *Buffer, format: [*:0]const u8, tm: *const Tm, locale: Locale) ?[:0]const u8 {
    const len = write(u8, buf, buf.len, format, tm, locale);
    return if (len == 0) null else buf[0..len :0];
}

fn strftime(noalias s: [*]u8, n: usize, noalias format: [*:0]const u8, noalias tm: *const Tm) callconv(.c) usize {
    return write(u8, s, n, format, tm, locale_impl.currentLocale());
}

fn strftime_l(noalias s: [*]u8, n: usize, noalias format: [*:0]const u8, noalias tm: *const Tm, locale: Locale) callconv(.c) usize {
    return write(u8, s, n, format, tm, locale);
}

fn wcsftime(noalias s: [*]wchar_t, n: usize, noalias format: [*:0]const wchar_t, noalias tm: *const Tm) callconv(.c) usize {
    return write(wchar_t, s, n, format, tm, locale_impl.currentLocale());
}

fn wcsftime_l(noalias s: [*]wchar_t, n: usize, noalias format: [*:0]const wchar_t, noalias tm: *const Tm, locale: Locale) callconv(.c) usize {
    return write(wchar_t, s, n, format, tm, locale);
}

fn isDigit(char: anytype) bool {
    return char >= '0' and char <= '9';
}

/// Returns the length, or 0 if there is not enough room, and then as much as there is room for
/// is written.
fn write(comptime Char: type, s: [*]Char, n: usize, format: [*:0]const Char, tm: *const Tm, locale: Locale) usize {
    var f = format;
    var len: usize = 0;
    while (len < n) : (f += 1) {
        if (f[0] == 0) {
            s[len] = 0;
            return len;
        }
        if (f[0] != '%') {
            s[len] = f[0];
            len += 1;
            continue;
        }
        f += 1;
        var pad: u8 = 0;
        if (f[0] == '-' or f[0] == '_' or f[0] == '0') {
            pad = @intCast(f[0]);
            f += 1;
        }
        const plus = f[0] == '+';
        if (plus) f += 1;
        var width: usize = 0;
        const has_width = isDigit(f[0]);
        while (isDigit(f[0])) : (f += 1) width = width *| 10 +| @as(usize, @intCast(f[0] - '0'));

        // Only years have a width.
        const letter = f[0];
        if (letter == 'C' or letter == 'F' or letter == 'G' or letter == 'Y') {
            if (has_width and width == 0) width = 1;
        } else width = 0;
        if (f[0] == 'E' or f[0] == 'O') f += 1;

        var buf: Buffer = undefined;
        const ascii = if (f[0] > 0 and f[0] < 0x80) @as(u8, @intCast(f[0])) else 0;
        const narrow = field(&buf, ascii, tm, locale, pad) orelse break;
        var wide: [100]wchar_t = undefined;
        var text: []const Char = undefined;
        if (Char == u8) {
            text = narrow;
        } else {
            const wide_len = mbstowcs(&wide, narrow, wide.len);
            if (wide_len > wide.len) return 0;
            text = wide[0..wide_len];
        }

        if (width != 0) {
            // The sign and the zeros at the start do not count, and are written again.
            if (text.len != 0 and (text[0] == '+' or text[0] == '-')) text = text[1..];
            while (text.len > 1 and text[0] == '0' and isDigit(text[1])) text = text[1..];
            width = @max(width, text.len);
            var digits: usize = 0;
            while (digits < text.len and isDigit(text[digits])) digits += 1;
            // A plus is for years with more digits than usual.
            const many: usize = if (letter == 'C') 3 else 5;
            if (tm.year < -1900 or (plus and digits + (width - text.len) >= many)) {
                s[len] = if (tm.year < -1900) '-' else '+';
                len += 1;
                width -= 1;
            }
            while (width > text.len and len < n) : (width -= 1) {
                s[len] = '0';
                len += 1;
            }
        }
        const fitting = @min(text.len, n - len);
        @memcpy(s[len..][0..fitting], text[0..fitting]);
        len += fitting;
    }
    if (n != 0) s[@min(len, n - 1)] = 0;
    return 0;
}

fn asctime(tm: *const Tm) callconv(.c) [*:0]u8 {
    const static = struct {
        var buf: [26]u8 = undefined;
    };
    return asctime_r(tm, &static.buf);
}

pub fn asctime_r(noalias tm: *const Tm, noalias out: *[26]u8) callconv(.c) [*:0]u8 {
    var text: [100]u8 = undefined;
    var len: usize = 0;
    const c_locale = &locale_impl.c_locale;
    var bufs: [5]Buffer = undefined;
    for ([_][]const u8{
        first3(langinfo(item.day_short +% tm.wday, c_locale)),
        " ",
        first3(langinfo(item.month_short +% tm.mon, c_locale)),
        writeNumber(&bufs[0], tm.mday, .{ .width = 3, .pad = .space }),
        " ",
        twoDigits(&bufs[1], tm.hour),
        ":",
        twoDigits(&bufs[2], tm.min),
        ":",
        twoDigits(&bufs[3], tm.sec),
        " ",
        writeNumber(&bufs[4], @as(i64, tm.year) + 1900, .{}),
        "\n",
    }) |part| {
        @memcpy(text[len..][0..part.len], part);
        len += part.len;
    }
    // C says what the text is, and that the buffer has 26 bytes, also if the year has five digits.
    // Then a crash is better than a write behind the end.
    if (len >= out.len) internal.a_crash();
    @memcpy(out[0..len], text[0..len]);
    out[len] = 0;
    return @ptrCast(out);
}

fn first3(text: []const u8) []const u8 {
    return text[0..@min(text.len, 3)];
}

fn twoDigits(buf: *Buffer, value: c_int) []const u8 {
    return writeNumber(buf, value, .{ .width = if (value < 0) 3 else 2 });
}

// ---------------------------------------------------------------------------------- From text

/// What a letter behind `%` reads.
const Input = union(enum) {
    /// A number with at most `max` digits, and maybe a sign. `less` is taken away from it.
    number: struct { to: *c_int, max: usize, less: c_int = 0 },
    /// A number from `min`, which is one of `count`.
    range: struct { to: *c_int, min: c_int, count: c_int, less: c_int = 0 },
    /// The first of `count` full names, in any case. The short ones are before them.
    name: struct { to: *c_int, first: c_int, count: u8 },
    format: [:0]const u8,
    space,
    am_pm,
    percent,
};

fn strptime(noalias s: [*:0]const u8, noalias format: [*:0]const u8, noalias tm: *Tm) callconv(.c) ?[*:0]const u8 {
    return read(s, format, tm, locale_impl.currentLocale());
}

fn skipSpace(s: *[*:0]const u8) void {
    while (std.ascii.isWhitespace(s.*[0])) s.* += 1;
}

/// Skips `prefix` in any case.
fn takeName(s: *[*:0]const u8, prefix: []const u8) bool {
    for (prefix, 0..) |char, i| {
        if (std.ascii.toLower(s.*[i]) != std.ascii.toLower(char)) return false;
    }
    s.* += prefix.len;
    return true;
}

fn read(text: [*:0]const u8, format: [*:0]const u8, tm: *Tm, locale: Locale) ?[*:0]const u8 {
    var s = text;
    var f = format;
    var century: ?c_int = null;
    var century_year: ?c_int = null;
    var ignored: c_int = 0;
    var value: c_int = 0;
    while (f[0] != 0) {
        if (f[0] != '%') {
            if (std.ascii.isWhitespace(f[0])) {
                skipSpace(&s);
            } else {
                if (s[0] != f[0]) return null;
                s += 1;
            }
            f += 1;
            continue;
        }
        f += 1;
        if (f[0] == '+') f += 1;
        var width: ?usize = null;
        while (isDigit(f[0])) : (f += 1) width = (width orelse 0) *| 10 +| (f[0] - '0');
        const letter = f[0];
        const input: Input = switch (letter) {
            'a', 'A' => .{ .name = .{ .to = &tm.wday, .first = item.day_short, .count = 7 } },
            'b', 'B', 'h' => .{ .name = .{ .to = &tm.mon, .first = item.month_short, .count = 12 } },
            'c' => .{ .format = langinfo(item.date_time, locale) },
            'C' => .{ .number = .{ .to = &value, .max = width orelse 2 } },
            'd', 'e' => .{ .range = .{ .to = &tm.mday, .min = 1, .count = 31 } },
            'D' => .{ .format = "%m/%d/%y" },
            'H' => .{ .range = .{ .to = &tm.hour, .min = 0, .count = 24 } },
            'I' => .{ .range = .{ .to = &tm.hour, .min = 1, .count = 12 } },
            'j' => .{ .range = .{ .to = &tm.yday, .min = 1, .count = 366, .less = 1 } },
            'm' => .{ .range = .{ .to = &tm.mon, .min = 1, .count = 12, .less = 1 } },
            'M' => .{ .range = .{ .to = &tm.min, .min = 0, .count = 60 } },
            'n', 't' => .space,
            'p' => .am_pm,
            'r' => .{ .format = langinfo(item.time_am_pm, locale) },
            'R' => .{ .format = "%H:%M" },
            'S' => .{ .range = .{ .to = &tm.sec, .min = 0, .count = 61 } },
            'T' => .{ .format = "%H:%M:%S" },
            'U', 'W' => .{ .range = .{ .to = &ignored, .min = 0, .count = 54 } },
            'w' => .{ .range = .{ .to = &tm.wday, .min = 0, .count = 7 } },
            'x' => .{ .format = langinfo(item.date, locale) },
            'X' => .{ .format = langinfo(item.time, locale) },
            'y' => .{ .number = .{ .to = &value, .max = 2 } },
            'Y' => .{ .number = .{ .to = &tm.year, .max = width orelse 4, .less = 1900 } },
            '%' => .percent,
            else => return null,
        };
        f += 1;

        switch (input) {
            .number => |wanted| {
                const negative = s[0] == '-';
                if (negative or s[0] == '+') s += 1;
                if (!isDigit(s[0])) return null;
                var number: c_int = 0;
                var count: usize = 0;
                while (count < wanted.max and isDigit(s[0])) : (count += 1) {
                    number = number *% 10 +% (s[0] - '0');
                    s += 1;
                }
                if (negative) number = 0 -% number;
                wanted.to.* = number -% wanted.less;
            },
            .range => |wanted| {
                if (!isDigit(s[0])) return null;
                var number: c_int = 0;
                var power: c_int = 1;
                while (power <= wanted.min + wanted.count and isDigit(s[0])) : (power *= 10) {
                    number = number * 10 + (s[0] - '0');
                    s += 1;
                }
                if (number < wanted.min or number >= wanted.min + wanted.count) return null;
                wanted.to.* = number - wanted.less;
            },
            .name => |wanted| {
                // The full names are first, as the short ones are their starts.
                var i: c_int = 2 * @as(c_int, wanted.count) - 1;
                while (!takeName(&s, langinfo(wanted.first + i, locale))) {
                    if (i == 0) return null;
                    i -= 1;
                }
                wanted.to.* = @rem(i, wanted.count);
            },
            .format => |inner| s = read(s, inner, tm, locale) orelse return null,
            .space => skipSpace(&s),
            .am_pm => {
                const afternoon = !takeName(&s, langinfo(item.am, locale));
                if (afternoon and !takeName(&s, langinfo(item.pm, locale))) return null;
                tm.hour = @rem(tm.hour, 12) + @as(c_int, if (afternoon) 12 else 0);
            },
            .percent => {
                if (s[0] != '%') return null;
                s += 1;
            },
        }
        switch (letter) {
            'C' => century = value,
            'y' => century_year = value,
            'Y' => {
                century = null;
                century_year = null;
            },
            else => {},
        }
    }
    if (century) |c| {
        tm.year = (century_year orelse 0) +% c *% 100 -% 1900;
    } else if (century_year) |year| {
        tm.year = if (year <= 68) year + 100 else year;
    }
    return s;
}

var getdate_err: c_int = 0;

const FILE = anyopaque;
extern "c" fn getenv([*:0]const u8) ?[*:0]u8;
extern "c" fn fopen(noalias [*:0]const u8, noalias [*:0]const u8) ?*FILE;
extern "c" fn fgets(noalias [*]u8, c_int, noalias *FILE) ?[*:0]u8;
extern "c" fn ferror(*FILE) c_int;
extern "c" fn fclose(*FILE) c_int;
extern "c" fn pthread_setcancelstate(c_int, ?*c_int) c_int;

/// The lines of the file `DATEMSK` are the formats that a date may have.
fn getdate(s: [*:0]const u8) callconv(.c) ?*Tm {
    const static = struct {
        var tm: Tm = .{};
    };
    var old_state: c_int = undefined;
    // musl gives PTHREAD_CANCEL_DEFERRED, which has the number of PTHREAD_CANCEL_ENABLE.
    _ = pthread_setcancelstate(0, &old_state);
    defer _ = pthread_setcancelstate(old_state, null);

    const path = getenv("DATEMSK") orelse {
        getdate_err = 1;
        return null;
    };
    const file = fopen(path, "rbe") orelse {
        getdate_err = if (internal.getErrno() == internal.no(.NOMEM)) 6 else 2;
        return null;
    };
    defer _ = fclose(file);
    var format: [100]u8 = undefined;
    while (fgets(&format, format.len, file)) |line| {
        if (strptime(s, line, &static.tm)) |rest| if (rest[0] == 0) return &static.tm;
    }
    getdate_err = if (ferror(file) != 0) 5 else 7;
    return null;
}

test write {
    const c_locale = &locale_impl.c_locale;
    // 2024-12-30 is in the first week of 2025.
    const tm: Tm = .{ .sec = 5, .min = 4, .hour = 15, .mday = 30, .mon = 11, .year = 124, .wday = 1, .yday = 364, .gmtoff = -12600 };
    const samples = [_][2][:0]const u8{
        .{ "%a %A %b %B %h", "Mon Monday Dec December Dec" },
        .{ "%c", "Mon Dec 30 15:04:05 2024" },
        .{ "%D %F %R %T %r", "12/30/24 2024-12-30 15:04 15:04:05 03:04:05 PM" },
        .{ "%C %y %Y %G %g %V %u %w %U %W", "20 24 2024 2025 25 01 1 1 52 53" },
        .{ "%j %m %d %e %H %I %M %S %p", "365 12 30 30 15 03 04 05 PM" },
        .{ "%-M %_M %0e %-I", "4  4 30 3" },
        .{ "%+5Y %+4Y %6Y %010Y", "+2024 2024 002024 0000002024" },
        .{ "%z %s%%%n%t", "-0330 1735583645%\n\t" },
        .{ "%EY %Od", "2024 30" },
    };
    for (samples) |sample| {
        var buf: [100]u8 = undefined;
        const len = write(u8, &buf, buf.len, sample[0], &tm, c_locale);
        try std.testing.expectEqualStrings(sample[1], buf[0..len]);
    }
    var small: [5]u8 = undefined;
    try std.testing.expectEqual(4, write(u8, &small, 5, "%Y", &tm, c_locale));
    try std.testing.expectEqual(0, write(u8, &small, 4, "%Y", &tm, c_locale));
    try std.testing.expectEqual(0, write(u8, &small, 5, "%Q", &tm, c_locale));

    const years = [_]struct { year: c_int, format: [:0]const u8, text: []const u8 }{
        .{ .year = 12345, .format = "%Y", .text = "+12345" },
        .{ .year = -5, .format = "%Y", .text = "-005" },
        .{ .year = -5, .format = "%5Y", .text = "-0005" },
        .{ .year = 7, .format = "%Y %1Y", .text = "0007 7" },
    };
    for (years) |sample| {
        var buf: [100]u8 = undefined;
        const other: Tm = .{ .year = sample.year - 1900 };
        const len = write(u8, &buf, buf.len, sample.format, &other, c_locale);
        try std.testing.expectEqualStrings(sample.text, buf[0..len]);
    }
}

test isoWeek {
    const weeks = [_]struct { y: c_int, m: c_int, d: c_int, week: i64, year: i64 }{
        .{ .y = 2005, .m = 1, .d = 1, .week = 53, .year = 2004 },
        .{ .y = 2006, .m = 1, .d = 1, .week = 52, .year = 2005 },
        .{ .y = 2007, .m = 1, .d = 1, .week = 1, .year = 2007 },
        .{ .y = 2008, .m = 12, .d = 29, .week = 1, .year = 2009 },
        .{ .y = 2010, .m = 1, .d = 3, .week = 53, .year = 2009 },
        .{ .y = 2020, .m = 12, .d = 31, .week = 53, .year = 2020 },
    };
    for (weeks) |sample| {
        var tm: Tm = .{};
        try calendar.fromSeconds(calendar.toSeconds(&.{ .year = sample.y - 1900, .mon = sample.m - 1, .mday = sample.d }), &tm);
        try std.testing.expectEqual(sample.week, isoWeek(&tm));
        try std.testing.expectEqual(sample.year, isoWeekYear(&tm));
    }
}

test asctime_r {
    var buf: [26]u8 = undefined;
    const tm: Tm = .{ .sec = 52, .min = 3, .hour = 1, .mday = 6, .mon = 8, .year = 73, .wday = 0 };
    try std.testing.expectEqualStrings("Sun Sep  6 01:03:52 1973\n", std.mem.span(asctime_r(&tm, &buf)));
}

test read {
    const c_locale = &locale_impl.c_locale;
    const expectEqual = std.testing.expectEqual;
    var tm: Tm = .{};
    try expectEqual(0, read("Mon, 30 december 2024 03:04:05 pm", "%a, %d %b %Y %r", &tm, c_locale).?[0]);
    try expectEqual(Tm{ .sec = 5, .min = 4, .hour = 15, .mday = 30, .mon = 11, .year = 124, .wday = 1 }, tm);
    try expectEqual('x', read("69 1x", "%y %H", &tm, c_locale).?[0]);
    try expectEqual(69, tm.year);
    _ = read("68", "%y", &tm, c_locale).?;
    try expectEqual(168, tm.year);
    _ = read("2105", "%C%y", &tm, c_locale).?;
    try expectEqual(205, tm.year);
    _ = read("2024-060", "%Y-%j", &tm, c_locale).?;
    try expectEqual(59, tm.yday);
    for ([_][2][:0]const u8{ .{ "13", "%m" }, .{ "0", "%d" }, .{ "x", "%H" }, .{ "Mun", "%a" }, .{ "5", "%Q" }, .{ "a", "b" } }) |wrong| {
        try std.testing.expect(read(wrong[0], wrong[1], &tm, c_locale) == null);
    }
}
