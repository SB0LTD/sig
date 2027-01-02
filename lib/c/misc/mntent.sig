//! Tables of mounted file systems, like /etc/fstab and /proc/mounts.

const builtin = @import("builtin");
const std = @import("std");

const symbol = @import("../../c.sig").symbol;

const sys = @import("../sys/call.sig");

const File = opaque {};
extern "c" fn fopen([*:0]const u8, [*:0]const u8) ?*File;
extern "c" fn fclose(*File) c_int;
extern "c" fn fgets([*]u8, c_int, *File) ?[*:0]u8;
extern "c" fn getline(*?[*:0]u8, *usize, *File) isize;
extern "c" fn getc(*File) c_int;
extern "c" fn ungetc(c_int, *File) c_int;
extern "c" fn feof(*File) c_int;
extern "c" fn ferror(*File) c_int;
extern "c" fn fseek(*File, c_long, c_int) c_int;
extern "c" fn fprintf(*File, [*:0]const u8, ...) c_int;
extern "c" fn strstr([*:0]const u8, [*:0]const u8) ?[*:0]u8;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&setmntent, "setmntent");
        symbol(&endmntent, "endmntent");
        symbol(&getmntent, "getmntent");
        symbol(&getmntent_r, "getmntent_r");
        symbol(&addmntent, "addmntent");
        symbol(&hasmntopt, "hasmntopt");
    }
}

const Mntent = extern struct {
    fsname: [*:0]u8,
    dir: [*:0]u8,
    type: [*:0]u8,
    opts: [*:0]u8,
    freq: c_int,
    passno: c_int,
};

fn setmntent(name: [*:0]const u8, mode: [*:0]const u8) callconv(.c) ?*File {
    return fopen(name, mode);
}

fn endmntent(file: ?*File) callconv(.c) c_int {
    if (file) |f| _ = fclose(f);
    return 1;
}

/// Spaces, tabs, line ends and backslashes of names are octal numbers in the table.
fn unescape(text: [*:0]u8) [*:0]u8 {
    var from: usize = 0;
    var to: usize = 0;
    while (text[from] != 0) : (to += 1) {
        if (text[from] == '\\') {
            if (text[from + 1] == '\\') {
                text[to] = '\\';
                from += 2;
                continue;
            }
            var byte: u8 = 0;
            var n: usize = 0;
            while (n < 3) : (n += 1) switch (text[from + 1 + n]) {
                '0'...'7' => |digit| byte = (byte << 3) +% (digit - '0'),
                else => break,
            };
            if (byte != 0) {
                text[to] = byte;
                from += 1 + n;
                continue;
            }
        }
        text[to] = text[from];
        from += 1;
    }
    text[to] = 0;
    return text;
}

fn isSpace(char: u8) bool {
    return char == ' ' or (char >= '\t' and char <= '\r');
}

/// Like scanf's `%d`. Advances `text` behind the number, or to its end when there is none.
fn readNumber(text: *[]const u8) ?c_int {
    var rest = text.*;
    while (rest.len != 0 and isSpace(rest[0])) rest = rest[1..];
    const negative = rest.len != 0 and rest[0] == '-';
    if (rest.len != 0 and (rest[0] == '-' or rest[0] == '+')) rest = rest[1..];
    var x: c_int = 0;
    var n: usize = 0;
    while (n < rest.len and rest[n] >= '0' and rest[n] <= '9') : (n += 1) x = x *% 10 +% (rest[n] - '0');
    text.* = rest[n..];
    if (n == 0) {
        text.* = "";
        return null;
    }
    return if (negative) -%x else x;
}

/// Takes a line apart. False for comments and empty lines.
fn parse(line: [:0]u8, entry: *Mntent) bool {
    // A field that is not there is empty.
    var fields: [4][*:0]u8 = @splat(line[line.len..].ptr);
    var ends: [4]usize = @splat(line.len);
    var at: usize = 0;
    while (at < line.len and isSpace(line[at])) at += 1;
    if (line[at] == '#') return false;
    for (&fields, &ends, 0..) |*field, *end, i| {
        field.* = line[at..].ptr;
        const start = at;
        while (at < line.len and line[at] != ' ' and line[at] != '\t') at += 1;
        if (at == start) break;
        end.* = at;
        // Only one word, and the end of the line in it.
        if (i == 0 and at == line.len) return false;
        while (at < line.len and isSpace(line[at])) at += 1;
    }
    if (ends[0] == line.len) return false;

    entry.freq = 0;
    entry.passno = 0;
    var rest: []const u8 = line[at..];
    if (readNumber(&rest)) |freq| {
        entry.freq = freq;
        if (readNumber(&rest)) |passno| entry.passno = passno;
    }

    for (ends) |end| line[end] = 0;
    entry.fsname = unescape(fields[0]);
    entry.dir = unescape(fields[1]);
    entry.type = unescape(fields[2]);
    entry.opts = unescape(fields[3]);
    return true;
}

var line_text: ?[*:0]u8 = null;
var line_size: usize = 0;
var shared_entry: Mntent = undefined;

fn getmntent(file: *File) callconv(.c) ?*Mntent {
    while (true) {
        _ = getline(&line_text, &line_size, file);
        if (feof(file) != 0 or ferror(file) != 0) return null;
        if (parse(std.mem.span(line_text orelse return null), &shared_entry)) return &shared_entry;
    }
}

fn getmntent_r(file: *File, entry: *Mntent, buf: [*:0]u8, size: c_int) callconv(.c) ?*Mntent {
    while (true) {
        _ = fgets(buf, size, file);
        if (feof(file) != 0 or ferror(file) != 0) return null;
        const line = std.mem.span(buf);
        if (std.mem.findScalar(u8, line, '\n') == null) {
            skipLine(file);
            sys.setErrno(.RANGE);
            return null;
        }
        if (parse(line, entry)) return entry;
    }
}

/// The rest of the line, and empty lines behind it.
fn skipLine(file: *File) void {
    var char = getc(file);
    while (char != '\n' and char >= 0) char = getc(file);
    while (char == '\n') char = getc(file);
    if (char >= 0) _ = ungetc(char, file);
}

fn addmntent(file: *File, entry: *const Mntent) callconv(.c) c_int {
    const SEEK_END = 2;
    if (fseek(file, 0, SEEK_END) != 0) return 1;
    const r = fprintf(
        file,
        "%s\t%s\t%s\t%s\t%d\t%d\n",
        entry.fsname,
        entry.dir,
        entry.type,
        entry.opts,
        entry.freq,
        entry.passno,
    );
    return @intFromBool(r < 0);
}

fn hasmntopt(entry: *const Mntent, opt: [*:0]const u8) callconv(.c) ?[*:0]u8 {
    return strstr(entry.opts, opt);
}

test parse {
    const expect = std.testing.expectEqualStrings;
    var entry: Mntent = undefined;
    var line = "/dev/sda1 /my\\040disk\text4  rw,noatime 1 2\n".*;
    try std.testing.expect(parse(&line, &entry));
    try expect("/dev/sda1", std.mem.span(entry.fsname));
    try expect("/my disk", std.mem.span(entry.dir));
    try expect("ext4", std.mem.span(entry.type));
    try expect("rw,noatime", std.mem.span(entry.opts));
    try std.testing.expectEqual(1, entry.freq);
    try std.testing.expectEqual(2, entry.passno);

    var comment = "  # a b c d\n".*;
    try std.testing.expect(!parse(&comment, &entry));
    var empty = " \n".*;
    try std.testing.expect(!parse(&empty, &entry));
    var short = "none /proc\n".*;
    try std.testing.expect(parse(&short, &entry));
    try expect("/proc\n", std.mem.span(entry.dir));
    try expect("", std.mem.span(entry.opts));
    try std.testing.expectEqual(0, entry.passno);
}

test unescape {
    var text = "a\\\\b\\011c\\x".*;
    try std.testing.expectEqualStrings("a\\b\tc\\x", std.mem.span(unescape(&text)));
}
