//! The time zone: what the variable `TZ` says, and the files of the zones.

const builtin = @import("builtin");
const std = @import("std");
const symbol = @import("../../c.sig").symbol;
const internal = @import("../internal.sig");
const locale_impl = @import("../locale/impl.sig");
const calendar = @import("calendar.sig");

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&__timezone, "__timezone");
        symbol(&__timezone, "timezone");
        symbol(&__daylight, "__daylight");
        symbol(&__daylight, "daylight");
        symbol(&__tzname, "__tzname");
        symbol(&__tzname, "tzname");
        symbol(&tzset, "__tzset");
        symbol(&tzset, "tzset");
        locale_impl.strongSymbol(&lock_ptr, "__timezone_lockptr");
    }
}

extern "c" fn getenv([*:0]const u8) ?[*:0]u8;

// What programs see. These times are seconds to the west, those of files to the east.
var __timezone: c_long = 0;
var __daylight: c_int = 0;
var __tzname: [2]?[*:0]const u8 = .{ null, null };

pub const utc = "UTC";
const name_max = 6;
var std_name: [name_max:0]u8 = @splat(0);
var dst_name: [name_max:0]u8 = @splat(0);
/// Like `__timezone`, in summer.
var dst_off: c_long = 0;
/// When summer starts and ends.
var rules: [2]Rule = .{ .{}, .{} };
var zone_file: ?File = null;

var lock: [1]c_int = .{0};
/// `fork` resets the locks that it finds through such pointers.
const lock_ptr: *[1]c_int = &lock;

/// A point in each year.
const Rule = struct {
    kind: enum {
        /// `n`: from day 0
        day,
        /// `Jn`: from day 1, and 29 February does not count
        julian,
        /// `Mm.w.d`: a day of the last week, which is 5, or another
        month,
    } = .day,
    day: i32 = 0,
    month: u4 = 1,
    week: i32 = 0,
    time: i32 = 0,

    /// In the seconds of a clock that is right before it.
    fn inYear(rule: Rule, year: i64) i64 {
        const leap = calendar.isLeap(year);
        var start = calendar.yearStart(year);
        switch (rule.kind) {
            .day => start += calendar.day_seconds * @as(i64, rule.day),
            .julian => {
                const before: i32 = if (rule.day < 60 or !leap) 1 else 0;
                start += calendar.day_seconds * (@as(i64, rule.day) - before);
            },
            .month => {
                const month: usize = rule.month - 1;
                start += calendar.day_seconds * calendar.daysBefore(month, leap);
                const weekday = @mod(@divFloor(start, calendar.day_seconds) + 4, 7);
                const first = @mod(@as(i64, rule.day) - weekday, 7);
                var week: i64 = rule.week;
                if (week == 5 and first + 28 >= calendar.daysIn(month, leap)) week = 4;
                start += calendar.day_seconds * (first + 7 * (week - 1));
            },
        }
        return start + rule.time;
    }
};

/// Reads what POSIX has as the value of `TZ`, such as `CET-1CEST,M3.5.0,M10.5.0/3`. There is no
/// text that is wrong; what is missing is 0.
const Parser = struct {
    rest: []const u8,

    fn peek(p: *const Parser) u8 {
        return if (p.rest.len != 0) p.rest[0] else 0;
    }

    fn skip(p: *Parser) void {
        if (p.rest.len != 0) p.rest = p.rest[1..];
    }

    fn take(p: *Parser, char: u8) bool {
        if (p.peek() != char or p.rest.len == 0) return false;
        p.skip();
        return true;
    }

    fn number(p: *Parser) i32 {
        var value: u32 = 0;
        while (std.ascii.isDigit(p.peek())) : (p.skip()) value = value *% 10 +% (p.peek() - '0');
        return @bitCast(value);
    }

    fn offset(p: *Parser) i32 {
        const negative = p.take('-');
        if (!negative) _ = p.take('+');
        var seconds = 3600 *% p.number();
        if (p.take(':')) {
            seconds +%= 60 *% p.number();
            if (p.take(':')) seconds +%= p.number();
        }
        return if (negative) 0 -% seconds else seconds;
    }

    fn startsOffset(p: *const Parser) bool {
        return switch (p.peek()) {
            '+', '-', '0'...'9' => true,
            else => false,
        };
    }

    fn name(p: *Parser, out: *[name_max:0]u8) void {
        const quoted = p.take('<');
        var len: usize = 0;
        while (len < p.rest.len) : (len += 1) {
            const char = p.rest[len];
            if (if (quoted) char == '>' else !std.ascii.isAlphabetic(char)) break;
        }
        const kept = @min(len, name_max);
        out.* = @splat(0);
        @memcpy(out[0..kept], p.rest[0..kept]);
        p.rest = p.rest[len..];
        if (quoted) p.skip();
    }

    fn rule(p: *Parser) Rule {
        var result: Rule = .{};
        if (p.take('M')) {
            result.kind = .month;
            result.month = @intCast(std.math.clamp(p.number(), 1, 12));
            p.skip();
            result.week = p.number();
            p.skip();
            result.day = p.number();
        } else {
            if (p.take('J')) result.kind = .julian;
            result.day = p.number();
        }
        result.time = if (p.take('/')) p.offset() else 2 * 3600;
        return result;
    }
};

/// The parts of a file of `tzfile(5)`, which are numbers with the highest byte first.
const File = struct {
    bytes: []align(4) const u8,
    /// How many bytes a time has: 4 or 8.
    time_size: u8,
    /// When something changes, in order; and for each of them the type that is valid then.
    times: []const u8,
    indices: []const u8,
    /// Six bytes each: the seconds to the east, whether it is summer, and where its name is.
    types: []const u8,
    names: []const u8,
    /// A value for `TZ` that is valid after the last change.
    rest: ?[]const u8,

    const header_size = 44;

    fn word(bytes: []const u8) u32 {
        return std.mem.readInt(u32, bytes[0..4], .big);
    }

    /// The counts at the end of a header.
    fn count(header: []const u8, comptime which: enum { universal, standard, leap, time, type, char }) usize {
        return word(header[20 + 4 * @as(usize, @backingInt(which)) ..]);
    }

    fn parse(bytes: []align(4) const u8) ?File {
        if (bytes.len < header_size or !std.mem.startsWith(u8, bytes, "TZif")) return null;
        var header: []const u8 = bytes;
        var time_size: u8 = 4;
        if (bytes[4] >= '2') {
            // The same follows with times of 64 bits.
            const size = @as(u64, count(header, .universal)) + count(header, .standard) +
                @as(u64, 8) * count(header, .leap) + @as(u64, 5) * count(header, .time) +
                @as(u64, 6) * count(header, .type) + count(header, .char);
            if (size > bytes.len - header_size or bytes.len - header_size - size < header_size) return null;
            header = bytes[header_size + @as(usize, @intCast(size)) ..];
            time_size = 8;
        }
        var file: File = .{
            .bytes = bytes,
            .time_size = time_size,
            .times = undefined,
            .indices = undefined,
            .types = undefined,
            .names = undefined,
            .rest = null,
        };
        var body = header[header_size..];
        const sizes = [_]u64{
            @as(u64, time_size) * count(header, .time),
            count(header, .time),
            @as(u64, 6) * count(header, .type),
            count(header, .char),
        };
        for ([_]*[]const u8{ &file.times, &file.indices, &file.types, &file.names }, sizes) |part, size| {
            if (size > body.len) return null;
            part.* = body[0..@intCast(size)];
            body = body[@intCast(size)..];
        }

        // No other function checks anything.
        const types = count(header, .type);
        if (types == 0 or file.names.len == 0 or file.names[file.names.len - 1] != 0) return null;
        for (file.indices) |index| if (index >= types) return null;
        for (0..types) |i| if (file.typeAt(i)[5] >= file.names.len) return null;

        if (bytes[bytes.len - 1] == '\n') {
            const text = bytes[0 .. bytes.len - 1];
            if (std.mem.findScalarLast(u8, text, '\n')) |at| file.rest = text[at + 1 ..];
        }
        return file;
    }

    fn typeAt(file: *const File, index: usize) *const [6]u8 {
        return file.types[index * 6 ..][0..6];
    }

    fn offset(file: *const File, index: usize) i32 {
        return @bitCast(word(file.typeAt(index)));
    }

    fn isSummer(file: *const File, index: usize) bool {
        return file.typeAt(index)[4] != 0;
    }

    fn nameOf(file: *const File, index: usize) [*:0]const u8 {
        return @ptrCast(file.names[file.typeAt(index)[5]..].ptr);
    }

    fn time(file: *const File, index: usize) i64 {
        if (file.time_size == 8) return std.mem.readInt(i64, file.times[index * 8 ..][0..8], .big);
        return std.mem.readInt(i32, file.times[index * 4 ..][0..4], .big);
    }

    /// The type that is valid at a time, and one that has summer if that has none or the other
    /// way around. `null` if it is after the last change.
    fn find(file: *const File, t: i64, local: bool) ?struct { now: usize, other: usize } {
        const changes = file.indices.len;
        if (changes == 0) return .{ .now = 0, .other = 0 };

        // The last change that is not after `t`, or the first change.
        var at: usize = 0;
        var n = changes;
        while (n > 1) {
            const middle = at + n / 2;
            const east = if (local) file.offset(file.indices[middle - 1]) else 0;
            if (t - east < file.time(middle)) {
                n /= 2;
            } else {
                at = middle;
                n -= n / 2;
            }
        }
        if (at == changes - 1) return null;
        if (at == 0) {
            // Before the first change the first type without summer is valid.
            var first: usize = 0;
            for (0..file.types.len / 6) |i| {
                if (!file.isSummer(i)) {
                    first = i;
                    break;
                }
            }
            const east = if (local) file.offset(first) else 0;
            if (t - east < file.time(0)) return .{ .now = first, .other = file.indices[0] };
        }

        const now = file.indices[at];
        const summer = file.isSummer(now);
        if (at > 0 and file.isSummer(file.indices[at - 1]) != summer) return .{ .now = now, .other = file.indices[at - 1] };
        if (at + 1 < changes and file.isSummer(file.indices[at + 1]) != summer) return .{ .now = now, .other = file.indices[at + 1] };
        return .{ .now = now, .other = now };
    }
};

// The last value of `TZ`. Programs may call `localtime` often.
var old_value: [4096 + 1]u8 = undefined;
var old_len: ?usize = null;

/// Has the lock. As in POSIX, every function with local time looks whether `TZ` has changed.
fn update() void {
    var value: []const u8 = if (getenv("TZ")) |s| std.mem.span(s) else "/etc/localtime";
    if (value.len == 0 or value.len > old_value.len) value = utc;
    if (old_len) |len| if (std.mem.eql(u8, value, old_value[0..len])) return;
    @memcpy(old_value[0..value.len], value);
    old_len = value.len;

    if (zone_file) |file| locale_impl.unmapFile(file.bytes);
    zone_file = null;
    rules = .{ .{}, .{} };

    if (!isRule(value)) {
        zone_file = openZone(value);
        if (zone_file) |*file| {
            value = file.rest orelse return useTypes(file);
        } else value = utc;
    }
    useRule(value);
}

/// Whether a value is no name of a file.
fn isRule(value: []const u8) bool {
    if (value[0] == ':') return false;
    var p: Parser = .{ .rest = value };
    var zone_name: [name_max:0]u8 = undefined;
    p.name(&zone_name);
    if (p.rest.len == value.len) return false;
    const text = std.mem.sliceTo(&zone_name, 0);
    return p.startsOffset() or std.mem.eql(u8, text, "UTC") or std.mem.eql(u8, text, "GMT");
}

fn openZone(value: []const u8) ?File {
    const path = if (value[0] == ':') value[1..] else value;
    const first = if (path.len != 0) path[0] else 0;
    if (first == '/' or first == '.') {
        // With the rights of another user a program must not open any file.
        if (internal.__libc.secure != 0 and !std.mem.eql(u8, path, "/etc/localtime")) return null;
        return openPath("", path);
    }
    if (path.len > 255 or std.mem.findScalar(u8, path, '.') != null) return null;
    for ([_][]const u8{ "/usr/share/zoneinfo/", "/share/zoneinfo/", "/etc/zoneinfo/" }) |dir| {
        if (openPath(dir, path)) |file| return file;
    }
    return null;
}

fn openPath(dir: []const u8, name: []const u8) ?File {
    var buf: [4096 + 32]u8 = undefined;
    @memcpy(buf[0..dir.len], dir);
    @memcpy(buf[dir.len..][0..name.len], name);
    buf[dir.len + name.len] = 0;
    const bytes = locale_impl.mapFile(@ptrCast(&buf)) orelse return null;
    return File.parse(bytes) orelse {
        locale_impl.unmapFile(bytes);
        return null;
    };
}

/// For a file without a rule for the future.
fn useTypes(file: *const File) void {
    __tzname = .{ null, null };
    __daylight = 0;
    __timezone = 0;
    dst_off = 0;
    for (0..file.types.len / 6) |i| {
        const summer = @intFromBool(file.isSummer(i));
        if (__tzname[summer] != null) continue;
        __tzname[summer] = file.nameOf(i);
        const west = 0 -% @as(c_long, file.offset(i));
        if (summer == 1) {
            dst_off = west;
            __daylight = 1;
        } else __timezone = west;
    }
    if (__tzname[0] == null) __tzname[0] = __tzname[1];
    if (__daylight == 0) {
        __tzname[1] = __tzname[0];
        dst_off = __timezone;
    }
}

fn useRule(value: []const u8) void {
    var p: Parser = .{ .rest = value };
    p.name(&std_name);
    __timezone = p.offset();
    p.name(&dst_name);
    __tzname = .{ &std_name, &dst_name };
    if (dst_name[0] != 0) {
        __daylight = 1;
        dst_off = if (p.startsOffset()) p.offset() else __timezone -% 3600;
    } else {
        __daylight = 0;
        dst_off = __timezone;
    }
    for (&rules) |*rule| {
        if (p.take(',')) rule.* = p.rule();
    }
}

pub const Zone = struct {
    summer: bool,
    /// In seconds to the east.
    offset: c_long,
    /// The offset in the other half of the year.
    other_offset: c_long,
    name: [*:0]const u8,
};

/// `__secs_to_zone`: what is valid at a time, which is in local or universal time. It must not be
/// too far for a year.
pub fn zoneAt(t: i64, local: bool) Zone {
    internal.__lock(&lock[0]);
    defer internal.__unlock(&lock[0]);
    update();

    if (zone_file) |*file| {
        if (file.find(t, local)) |found| return .{
            .summer = file.isSummer(found.now),
            .offset = file.offset(found.now),
            .other_offset = file.offset(found.other),
            .name = file.nameOf(found.now),
        };
    }
    const summer = __daylight != 0 and isSummer(t, local);
    return .{
        .summer = summer,
        .offset = 0 -% (if (summer) dst_off else __timezone),
        .other_offset = 0 -% (if (summer) __timezone else dst_off),
        .name = __tzname[@intFromBool(summer)] orelse "",
    };
}

fn isSummer(t: i64, local: bool) bool {
    var year = @divFloor(t, 31556952) + 1970;
    while (calendar.yearStart(year) > t) year -= 1;
    while (calendar.yearStart(year + 1) < t) year += 1;
    var start = rules[0].inYear(year);
    var end = rules[1].inYear(year);
    if (!local) {
        start += __timezone;
        end += dst_off;
    }
    // In the south the summer has the end of the year.
    return if (start < end) t >= start and t < end else t < end or t >= start;
}

/// `__tm_to_tzname`: the name in a `struct tm`, if it is one of ours. Many programs leave anything
/// there.
pub fn checkedName(name: ?[*:0]const u8) [*:0]const u8 {
    internal.__lock(&lock[0]);
    defer internal.__unlock(&lock[0]);
    update();

    const given = name orelse return "";
    if (given == @as([*:0]const u8, utc)) return given;
    for (__tzname) |own| if (own != null and given == own.?) return given;
    if (zone_file) |file| {
        if (@intFromPtr(given) -% @intFromPtr(file.names.ptr) < file.names.len) return given;
    }
    return "";
}

fn tzset() callconv(.c) void {
    internal.__lock(&lock[0]);
    defer internal.__unlock(&lock[0]);
    update();
}

test useRule {
    const expectEqual = std.testing.expectEqual;
    const time = struct {
        fn of(year: c_int, mon: c_int, mday: c_int, hour: c_int) i64 {
            return calendar.toSeconds(&.{ .year = year - 1900, .mon = mon - 1, .mday = mday, .hour = hour });
        }
    }.of;

    useRule("CET-1CEST,M3.5.0,M10.5.0/3");
    try std.testing.expectEqualStrings("CET", std.mem.span(__tzname[0].?));
    try std.testing.expectEqualStrings("CEST", std.mem.span(__tzname[1].?));
    try expectEqual(-3600, __timezone);
    try expectEqual(-7200, dst_off);
    // Summer was from 31 March to 27 October 2024, from 1:00 UTC to 1:00 UTC.
    try expectEqual(time(2024, 3, 31, 2), rules[0].inYear(2024));
    try expectEqual(time(2024, 10, 27, 3), rules[1].inYear(2024));
    try expectEqual(false, isSummer(time(2024, 3, 31, 1) - 1, false));
    try expectEqual(true, isSummer(time(2024, 3, 31, 1), false));
    try expectEqual(true, isSummer(time(2024, 10, 27, 1) - 1, false));
    try expectEqual(false, isSummer(time(2024, 10, 27, 1), false));

    useRule("<+1030>-10:30<+11>-11,M10.1.0,M4.1.0");
    try std.testing.expectEqualStrings("+1030", std.mem.span(__tzname[0].?));
    try expectEqual(-37800, __timezone);
    try expectEqual(-39600, dst_off);
    try expectEqual(true, isSummer(time(2024, 1, 15, 0), false));
    try expectEqual(false, isSummer(time(2024, 7, 15, 0), false));

    useRule("X5Y,J60,300/-1:30");
    try expectEqual(5 * 3600, __timezone);
    try expectEqual(4 * 3600, dst_off);
    try expectEqual(time(2024, 3, 1, 2), rules[0].inYear(2024));
    try expectEqual(time(2023, 3, 1, 2), rules[0].inYear(2023));
    try expectEqual(time(2024, 1, 301, 0) - 5400, rules[1].inYear(2024));

    try expectEqual(true, isRule("UTC"));
    try expectEqual(true, isRule("EST5EDT"));
    try expectEqual(false, isRule("Europe/Berlin"));
    try expectEqual(false, isRule(":UTC"));
}

test File {
    const expectEqual = std.testing.expectEqual;
    // Two changes, to summer at 1000 and back at 2000; then nothing is known.
    const body = "\x00\x00\x03\xe8" ++ "\x00\x00\x07\xd0" ++ "\x01\x00" ++
        "\x00\x00\x0e\x10\x00\x00" ++ "\x00\x00\x1c\x20\x01\x04" ++ "CET\x00CEST\x00";
    const zeros = "\x00" ++ "\x00\x00\x00\x00\x00" ++ "\x00\x00\x00\x00\x00\x00\x00\x00";
    const bytes align(4) = ("TZif" ++ zeros ++ zeros ++
        "\x00\x00\x00\x02\x00\x00\x00\x02\x00\x00\x00\x09" ++ body).*;
    const file = File.parse(&bytes).?;
    try std.testing.expect(file.rest == null);
    const before = file.find(999, false).?;
    try expectEqual(0, before.now);
    try expectEqual(1, before.other);
    const summer = file.find(1000, false).?;
    try expectEqual(1, summer.now);
    try expectEqual(0, summer.other);
    try expectEqual(7200, file.offset(summer.now));
    try std.testing.expectEqualStrings("CEST", std.mem.span(file.nameOf(summer.now)));
    try std.testing.expect(file.find(2000, false) == null);
    // A clock on the wall shows 1000 + 3600 at the first change.
    try expectEqual(0, file.find(4599, true).?.now);
    try expectEqual(1, file.find(4600, true).?.now);

    try std.testing.expect(File.parse(bytes[0..60]) == null);
}
