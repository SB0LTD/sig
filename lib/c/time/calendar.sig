//! From seconds since 1970 to dates and back.

const std = @import("std");

/// `struct tm`
pub const Tm = extern struct {
    sec: c_int = 0,
    min: c_int = 0,
    hour: c_int = 0,
    mday: c_int = 0,
    /// From 0.
    mon: c_int = 0,
    /// Since 1900.
    year: c_int = 0,
    /// From Sunday.
    wday: c_int = 0,
    /// From 0.
    yday: c_int = 0,
    isdst: c_int = 0,
    gmtoff: c_long = 0,
    zone: ?[*:0]const u8 = null,
};

pub const day_seconds = 86400;

/// `year` is a whole one, such as 2000.
pub fn isLeap(year: i64) bool {
    return @mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0);
}

/// The days of the months before one, in a year that is no leap year.
const days_before_month = [12]u16{ 0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334 };

pub fn daysBefore(month: usize, leap: bool) i64 {
    return @as(i64, days_before_month[month]) + @intFromBool(leap and month >= 2);
}

pub fn daysIn(month: usize, leap: bool) i64 {
    const end = if (month == 11) 365 + @as(i64, @intFromBool(leap)) else daysBefore(month + 1, leap);
    return end - daysBefore(month, leap);
}

/// When a year starts, in seconds since 1970.
pub fn yearStart(year: i64) i64 {
    const last = year - 1;
    const leap_days = @divFloor(last, 4) - @divFloor(last, 100) + @divFloor(last, 400);
    const leap_days_1970 = 477;
    return ((year - 1970) * 365 + leap_days - leap_days_1970) * day_seconds;
}

/// `__tm_to_secs`. Each number may be outside of its range.
pub fn toSeconds(tm: *const Tm) i64 {
    const year = @as(i64, tm.year) + 1900 + @divFloor(tm.mon, 12);
    const month: usize = @intCast(@mod(tm.mon, 12));
    return yearStart(year) +
        (daysBefore(month, isLeap(year)) + @as(i64, tm.mday) - 1) * day_seconds +
        @as(i64, tm.hour) * 3600 + @as(i64, tm.min) * 60 + tm.sec;
}

/// Times whose year surely does not fit into an `int`.
pub fn isFar(t: i64) bool {
    const longest_year = 366 * day_seconds;
    return t < std.math.minInt(i32) * longest_year or t > std.math.maxInt(i32) * longest_year;
}

/// `__secs_to_tm`: sets the date and the time, but not what is about the time zone. It changes
/// nothing if the year does not fit.
pub fn fromSeconds(t: i64, tm: *Tm) error{Overflow}!void {
    if (isFar(t)) return error.Overflow;
    const days = @divFloor(t, day_seconds);
    const second: i32 = @intCast(@mod(t, day_seconds));

    const days_400_years = 365 * 400 + 97;
    // No year has more than 366 days, so this is at most the right one.
    var year = 1970 + @divFloor(days, days_400_years) * 400;
    var day = @mod(days, days_400_years);
    year += @divFloor(day, 366);
    day = days - @divExact(yearStart(year), day_seconds);
    while (true) {
        const len: i64 = if (isLeap(year)) 366 else 365;
        if (day < len) break;
        day -= len;
        year += 1;
    }
    const since_1900 = std.math.cast(c_int, year - 1900) orelse return error.Overflow;

    const leap = isLeap(year);
    var month: usize = 11;
    while (daysBefore(month, leap) > day) month -= 1;
    tm.year = since_1900;
    tm.yday = @intCast(day);
    tm.mon = @intCast(month);
    tm.mday = @intCast(day - daysBefore(month, leap) + 1);
    // 1 January 1970 was a Thursday.
    tm.wday = @intCast(@mod(days + 4, 7));
    tm.hour = @divTrunc(second, 3600);
    tm.min = @divTrunc(@rem(second, 3600), 60);
    tm.sec = @rem(second, 60);
}

test "dates" {
    const samples = [_]struct { t: i64, tm: Tm }{
        .{ .t = 0, .tm = .{ .mday = 1, .year = 70, .wday = 4 } },
        .{ .t = -1, .tm = .{ .sec = 59, .min = 59, .hour = 23, .mday = 31, .mon = 11, .year = 69, .wday = 3, .yday = 364 } },
        .{ .t = 951782400, .tm = .{ .mday = 29, .mon = 1, .year = 100, .wday = 2, .yday = 59 } },
        .{ .t = 1000000000, .tm = .{ .sec = 40, .min = 46, .hour = 1, .mday = 9, .mon = 8, .year = 101, .wday = 0, .yday = 251 } },
        .{ .t = 1735689599, .tm = .{ .sec = 59, .min = 59, .hour = 23, .mday = 31, .mon = 11, .year = 124, .wday = 2, .yday = 365 } },
        .{ .t = 4107542400, .tm = .{ .mday = 1, .mon = 2, .year = 200, .wday = 1, .yday = 59 } },
        .{ .t = -62135596800, .tm = .{ .mday = 1, .year = -1899, .wday = 1 } },
    };
    for (samples) |sample| {
        var tm: Tm = .{};
        try fromSeconds(sample.t, &tm);
        try std.testing.expectEqual(sample.tm, tm);
        try std.testing.expectEqual(sample.t, toSeconds(&tm));
    }
    var tm: Tm = .{};
    try std.testing.expectError(error.Overflow, fromSeconds(std.math.maxInt(i64), &tm));
    // 32 January, and 14 months before December.
    try std.testing.expectEqual(toSeconds(&.{ .mday = 1, .mon = 1, .year = 100 }), toSeconds(&.{ .mday = 32, .year = 100 }));
    try std.testing.expectEqual(toSeconds(&.{ .mday = 1, .mon = 9, .year = 98 }), toSeconds(&.{ .mday = 1, .mon = -3, .year = 99 }));

    var t: i64 = -86400 * 365 * 500;
    while (t < 86400 * 365 * 500) : (t += 86400 * 17 + 12345) {
        try fromSeconds(t, &tm);
        try std.testing.expectEqual(t, toSeconds(&tm));
    }
}
