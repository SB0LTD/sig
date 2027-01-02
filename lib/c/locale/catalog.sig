//! `catopen`, `catgets` and `catclose`: POSIX's catalogs of messages with numbers. The files are
//! those of the `gencat` of glibc and NetBSD; their numbers have the highest byte first.
//!
//! A file starts with the magic number, the count of sets, the size of the rest, and where the
//! messages and the texts are. A set has its number, the count of its messages and the first of
//! them; a message its number, its length and where its text is.

const builtin = @import("builtin");
const std = @import("std");
const symbol = @import("../../c.sig").symbol;
const internal = @import("../internal.sig");
const impl = @import("impl.sig");
const nl_langinfo_l = @import("../locale.sig").nl_langinfo_l;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&catopen, "catopen");
        symbol(&catgets, "catgets");
        symbol(&catclose, "catclose");
    }
}

const nl_catd = ?*anyopaque;
const failed: nl_catd = @ptrFromInt(std.math.maxInt(usize));
const magic = 0xff88ff89;
const header_size = 20;
const path_max = 4096;

extern "c" fn getenv([*:0]const u8) ?[*:0]u8;

fn word(at: [*]const u8) u32 {
    return std.mem.readInt(u32, at[0..4], .big);
}

fn openFile(path: [*:0]const u8) ?*anyopaque {
    const file = impl.mapFile(path) orelse return null;
    // `catclose` needs the size, so it must be in the file.
    if (file.len >= header_size and word(file.ptr) == magic and
        file.len - header_size == word(file.ptr + 8)) return @ptrCast(@constCast(file.ptr));
    impl.unmapFile(file);
    return null;
}

fn catopen(name: [*:0]const u8, flag: c_int) callconv(.c) nl_catd {
    if (std.mem.findScalar(u8, std.mem.span(name), '/') != null) {
        if (openFile(name)) |file| return file;
    } else if (internal.__libc.secure == 0) {
        if (getenv("NLSPATH")) |path| {
            // NL_CAT_LOCALE
            const lang: [*:0]const u8 = if (flag != 0)
                nl_langinfo_l((impl.LC.MESSAGES << 16) | 0xffff, impl.currentLocale())
            else
                getenv("LANG") orelse "";
            var patterns = std.mem.splitScalar(u8, std.mem.span(path), ':');
            while (patterns.next()) |pattern| {
                var buf: [path_max]u8 = undefined;
                const file_name = fillPattern(&buf, pattern, std.mem.span(name), std.mem.span(lang)) orelse continue;
                if (openFile(file_name)) |file| return file;
            }
        }
    }
    _ = internal.fail(.NOENT);
    return failed;
}

/// Puts the name and the parts of the locale's name, `language_territory.encoding`, into a path of
/// `NLSPATH`.
fn fillPattern(buf: *[path_max]u8, pattern: []const u8, name: [:0]const u8, lang: []const u8) ?[*:0]const u8 {
    // An empty one is the same as %N.
    if (pattern.len == 0) return name;
    var len: usize = 0;
    var i: usize = 0;
    while (i < pattern.len) : (i += 1) {
        const text: []const u8 = if (pattern[i] != '%') pattern[i..][0..1] else text: {
            i += 1;
            if (i == pattern.len) return null;
            break :text switch (pattern[i]) {
                'N' => name,
                'L' => lang,
                'l' => before(lang, "_.@"),
                't' => before(if (std.mem.findScalar(u8, lang, '_')) |at| lang[at + 1 ..] else "", ".@"),
                'c' => "UTF-8",
                '%' => "%",
                else => return null,
            };
        };
        if (text.len >= buf.len - len) return null;
        @memcpy(buf[len..][0..text.len], text);
        len += text.len;
    }
    buf[len] = 0;
    return if (len == 0) name else @ptrCast(buf);
}

fn before(text: []const u8, ends: []const u8) []const u8 {
    return text[0 .. std.mem.findAny(u8, text, ends) orelse text.len];
}

/// Finds a set or a message, which both have 12 bytes and start with their number.
fn findEntry(entries: [*]const u8, count: u32, wanted: u32) ?[*]const u8 {
    var low: usize = 0;
    var high: usize = count;
    while (low < high) {
        const middle = low + (high - low) / 2;
        const entry = entries + middle * 12;
        const number = word(entry);
        if (number == wanted) return entry;
        if (number < wanted) low = middle + 1 else high = middle;
    }
    return null;
}

fn catgets(catd: nl_catd, set_id: c_int, msg_id: c_int, default: ?[*:0]const u8) callconv(.c) ?[*:0]const u8 {
    return findText(@ptrCast(catd.?), @bitCast(set_id), @bitCast(msg_id)) orelse {
        _ = internal.fail(.NOMSG);
        return default;
    };
}

fn findText(file: [*]const u8, set_id: u32, msg_id: u32) ?[*:0]const u8 {
    const body = file + header_size;
    const set = findEntry(body, word(file + 4), set_id) orelse return null;
    const messages = body + word(file + 12) + 12 * @as(usize, word(set + 8));
    const message = findEntry(messages, word(set + 4), msg_id) orelse return null;
    return @ptrCast(body + word(file + 16) + word(message + 8));
}

fn catclose(catd: nl_catd) callconv(.c) c_int {
    const file: [*]const u8 = @ptrCast(catd.?);
    impl.unmapFile(file[0 .. @as(usize, word(file + 8)) + header_size]);
    return 0;
}

test fillPattern {
    var buf: [path_max]u8 = undefined;
    const expect = std.testing.expectEqualStrings;
    try expect("/a/de_AT.UTF-8/prog.cat", std.mem.span(fillPattern(&buf, "/a/%L/%N.cat", "prog", "de_AT.UTF-8").?));
    try expect("de-AT-UTF-8%", std.mem.span(fillPattern(&buf, "%l-%t-%c%%", "prog", "de_AT.UTF-8").?));
    try expect("x", std.mem.span(fillPattern(&buf, "%tx", "prog", "de").?));
    try expect("prog", std.mem.span(fillPattern(&buf, "", "prog", "de").?));
    try std.testing.expect(fillPattern(&buf, "%q", "prog", "de") == null);
}

test findText {
    const words = [_]u32{
        magic, 1, 0, 12, 36, //
        3, 2, 0, // set 3: two messages from the first
        1, 2, 0, 5, 2, 3, // messages 1 and 5
    };
    var bytes: [words.len * 4 + 6]u8 = undefined;
    for (words, 0..) |value, i| std.mem.writeInt(u32, bytes[i * 4 ..][0..4], value, .big);
    bytes[words.len * 4 ..].* = "ab\x00cd\x00".*;
    try std.testing.expectEqualStrings("ab", std.mem.span(findText(&bytes, 3, 1).?));
    try std.testing.expectEqualStrings("cd", std.mem.span(findText(&bytes, 3, 5).?));
    try std.testing.expect(findText(&bytes, 3, 2) == null);
    try std.testing.expect(findText(&bytes, 1, 1) == null);
}
