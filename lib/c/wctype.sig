const builtin = @import("builtin");

const std = @import("std");
const wint_t = std.c.wint_t;

const symbol = @import("../c.sig").symbol;

const wctype_t = c_ulong;
/// In C a pointer, which only ever holds the small numbers of `wctrans`.
const wctrans_t = ?*const anyopaque;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&iswalnum, "iswalnum");
        symbol(&iswblank, "iswblank");
        symbol(&iswdigit, "iswdigit");
        symbol(&iswgraph, "iswgraph");
        symbol(&iswprint, "iswprint");
        symbol(&iswspace, "iswspace");
        symbol(&iswxdigit, "iswxdigit");

        symbol(&__iswalnum_l, "__iswalnum_l");
        symbol(&__iswblank_l, "__iswblank_l");
        symbol(&__iswdigit_l, "__iswdigit_l");
        symbol(&__iswgraph_l, "__iswgraph_l");
        symbol(&__iswprint_l, "__iswprint_l");
        symbol(&__iswspace_l, "__iswspace_l");
        symbol(&__iswxdigit_l, "__iswxdigit_l");

        symbol(&__iswalnum_l, "iswalnum_l");
        symbol(&__iswblank_l, "iswblank_l");
        symbol(&__iswdigit_l, "iswdigit_l");
        symbol(&__iswgraph_l, "iswgraph_l");
        symbol(&__iswprint_l, "iswprint_l");
        symbol(&__iswspace_l, "iswspace_l");
        symbol(&__iswxdigit_l, "iswxdigit_l");

        symbol(&iswalpha, "iswalpha");
        symbol(&iswcntrl, "iswcntrl");
        symbol(&iswctype, "iswctype");
        symbol(&wctype, "wctype");
        symbol(&iswlower, "iswlower");
        symbol(&iswpunct, "iswpunct");
        symbol(&iswupper, "iswupper");
        symbol(&towlower, "towlower");
        symbol(&towupper, "towupper");
        symbol(&wctrans, "wctrans");
        symbol(&towctrans, "towctrans");

        symbol(&__iswalpha_l, "__iswalpha_l");
        symbol(&__iswcntrl_l, "__iswcntrl_l");
        symbol(&__iswctype_l, "__iswctype_l");
        symbol(&__wctype_l, "__wctype_l");
        symbol(&__iswlower_l, "__iswlower_l");
        symbol(&__iswpunct_l, "__iswpunct_l");
        symbol(&__iswupper_l, "__iswupper_l");
        symbol(&__towlower_l, "__towlower_l");
        symbol(&__towupper_l, "__towupper_l");
        symbol(&__wctrans_l, "__wctrans_l");
        symbol(&__towctrans_l, "__towctrans_l");

        symbol(&__iswalpha_l, "iswalpha_l");
        symbol(&__iswcntrl_l, "iswcntrl_l");
        symbol(&__iswctype_l, "iswctype_l");
        symbol(&__wctype_l, "wctype_l");
        symbol(&__iswlower_l, "iswlower_l");
        symbol(&__iswpunct_l, "iswpunct_l");
        symbol(&__iswupper_l, "iswupper_l");
        symbol(&__towlower_l, "towlower_l");
        symbol(&__towupper_l, "towupper_l");
        symbol(&__wctrans_l, "wctrans_l");
        symbol(&__towctrans_l, "towctrans_l");
    }
}

fn iswalnum(wc: wint_t) callconv(.c) c_int {
    if (0 != iswdigit(wc)) return 1;
    return iswalpha(wc);
}

fn __iswalnum_l(wc: wint_t, locale: *anyopaque) callconv(.c) c_int {
    _ = locale;
    return iswalnum(wc);
}

fn iswblank(wc: wint_t) callconv(.c) c_int {
    const c = std.math.cast(u8, wc) orelse return 0;
    return std.c.isblank(c);
}

fn __iswblank_l(wc: wint_t, locale: *anyopaque) callconv(.c) c_int {
    _ = locale;
    return iswblank(wc);
}

fn iswdigit(wc: wint_t) callconv(.c) c_int {
    const c = std.math.cast(u8, wc) orelse return 0;
    return @intFromBool(std.ascii.isDigit(c));
}

fn __iswdigit_l(wc: wint_t, locale: *anyopaque) callconv(.c) c_int {
    _ = locale;
    return iswdigit(wc);
}

fn iswgraph(wc: wint_t) callconv(.c) c_int {
    return @intFromBool(iswspace(wc) == 0 and iswprint(wc) != 0);
}

fn __iswgraph_l(wc: wint_t, locale: *anyopaque) callconv(.c) c_int {
    _ = locale;
    return iswgraph(wc);
}

fn iswprint(wc: wint_t) callconv(.c) c_int {
    if (wc < 0xff)
        return @intFromBool(((wc +% 1) & 0x7f) >= 0x21);
    if (wc < 0x2028 or wc -% 0x202a < 0xd800 -% 0x202a or wc -% 0xe000 < 0xfff9 -% 0xe000)
        return 1;
    if (wc -% 0xfffc > 0x10ffff -% 0xfffc or (wc & 0xfffe) == 0xfffe)
        return 0;
    return 1;
}

fn __iswprint_l(wc: wint_t, locale: *anyopaque) callconv(.c) c_int {
    _ = locale;
    return iswprint(wc);
}

fn iswspace(wc: wint_t) callconv(.c) c_int {
    return switch (wc) {
        '\t', '\n'...'\r', ' ', 0x0085, 0x2000...0x2006, 0x2008...0x200a, 0x2028, 0x2029, 0x205f, 0x3000 => 1,
        else => 0,
    };
}

fn __iswspace_l(wc: wint_t, locale: *anyopaque) callconv(.c) c_int {
    _ = locale;
    return iswspace(wc);
}

fn iswxdigit(wc: wint_t) callconv(.c) c_int {
    const c = std.math.cast(u8, wc) orelse return 0;
    return @intFromBool(std.ascii.isHex(c));
}

fn __iswxdigit_l(wc: wint_t, locale: *anyopaque) callconv(.c) c_int {
    _ = locale;
    return iswxdigit(wc);
}

// The tables are musl's, made of Unicode's data: two levels, where the first 512 bytes give for
// each 256 characters the block of 32 bytes with a bit per character.
const alpha_table = @embedFile("locale/data/alpha.bin");
const punct_table = @embedFile("locale/data/punct.bin");

/// `wc` is below 0x20000.
pub fn tableBit(table: []const u8, wc: u32) bool {
    const block: usize = table[wc >> 8];
    return (table[block * 32 + ((wc & 255) >> 3)] >> @as(u3, @truncate(wc))) & 1 != 0;
}

fn iswalpha(wc: wint_t) callconv(.c) c_int {
    if (wc < 0x20000) return @intFromBool(tableBit(alpha_table, wc));
    return @intFromBool(wc < 0x2fffe);
}

fn __iswalpha_l(wc: wint_t, locale: *anyopaque) callconv(.c) c_int {
    _ = locale;
    return iswalpha(wc);
}

fn iswpunct(wc: wint_t) callconv(.c) c_int {
    return @intFromBool(wc < 0x20000 and tableBit(punct_table, wc));
}

fn __iswpunct_l(wc: wint_t, locale: *anyopaque) callconv(.c) c_int {
    _ = locale;
    return iswpunct(wc);
}

fn iswcntrl(wc: wint_t) callconv(.c) c_int {
    return switch (wc) {
        0...0x1f, 0x7f...0x9f, 0x2028, 0x2029, 0xfff9...0xfffb => 1,
        else => 0,
    };
}

fn __iswcntrl_l(wc: wint_t, locale: *anyopaque) callconv(.c) c_int {
    _ = locale;
    return iswcntrl(wc);
}

fn iswlower(wc: wint_t) callconv(.c) c_int {
    return @intFromBool(towupper(wc) != wc);
}

fn __iswlower_l(wc: wint_t, locale: *anyopaque) callconv(.c) c_int {
    _ = locale;
    return iswlower(wc);
}

fn iswupper(wc: wint_t) callconv(.c) c_int {
    return @intFromBool(towlower(wc) != wc);
}

fn __iswupper_l(wc: wint_t, locale: *anyopaque) callconv(.c) c_int {
    _ = locale;
    return iswupper(wc);
}

/// A `wctype_t` is the place in this list, counted from 1.
const Class = enum(wctype_t) {
    alnum = 1,
    alpha,
    blank,
    cntrl,
    digit,
    graph,
    lower,
    print,
    punct,
    space,
    upper,
    xdigit,
    _,
};

fn iswctype(wc: wint_t, class: wctype_t) callconv(.c) c_int {
    return switch (@as(Class, @fromBackingInt(class))) {
        .alnum => iswalnum(wc),
        .alpha => iswalpha(wc),
        .blank => iswblank(wc),
        .cntrl => iswcntrl(wc),
        .digit => iswdigit(wc),
        .graph => iswgraph(wc),
        .lower => iswlower(wc),
        .print => iswprint(wc),
        .punct => iswpunct(wc),
        .space => iswspace(wc),
        .upper => iswupper(wc),
        .xdigit => iswxdigit(wc),
        _ => 0,
    };
}

fn __iswctype_l(wc: wint_t, class: wctype_t, locale: *anyopaque) callconv(.c) c_int {
    _ = locale;
    return iswctype(wc, class);
}

fn wctype(name: [*:0]const u8) callconv(.c) wctype_t {
    const names = [_][]const u8{ "alnum", "alpha", "blank", "cntrl", "digit", "graph", "lower", "print", "punct", "space", "upper", "xdigit" };
    for (names, 1..) |known, class| {
        if (std.mem.eql(u8, std.mem.span(name), known)) return @intCast(class);
    }
    return 0;
}

fn __wctype_l(name: [*:0]const u8, locale: *anyopaque) callconv(.c) wctype_t {
    _ = locale;
    return wctype(name);
}

// The change of case of a character is a rule: the low byte 0 or 1 tells that the character is a
// lower or an upper case letter, and the rest is the distance to the other letter. With 2 or 3 in
// the low byte the rest tells where the exceptions of the block of 256 characters are.
const case_table = @embedFile("locale/data/casetab.bin");
const case_rules = @embedFile("locale/data/caserules.bin");
const case_rule_bases = @embedFile("locale/data/caserulebases.bin");
const case_exceptions = @embedFile("locale/data/caseexceptions.bin");

fn caseRule(index: usize) struct { kind: u8, delta: i32 } {
    const rule = std.mem.readInt(i32, case_rules[index * 4 ..][0..4], .little);
    return .{ .kind = @truncate(@as(u32, @bitCast(rule))), .delta = rule >> 8 };
}

fn changeCase(wc: u32, to: enum(u1) { lower, upper }) u32 {
    if (wc >= 0x20000) return wc;
    const block = wc >> 8;
    const low = wc & 255;

    // Each byte holds the numbers of three characters, in base 6.
    const packed_numbers: u32 = case_table[@as(usize, case_table[block]) * 86 + low / 3];
    const multiplier: u32 = switch (low % 3) {
        0 => 2048,
        1 => 342,
        else => 57,
    };
    const number = ((packed_numbers * multiplier) >> 11) % 6;

    var rule = caseRule(case_rule_bases[block] + number);
    if (rule.kind >= 2) {
        const range: u32 = @bitCast(rule.delta);
        var count = range & 0xff;
        var base = range >> 8;
        while (true) {
            if (count == 0) return wc;
            const middle = base + count / 2;
            const ch = case_exceptions[middle * 2];
            if (ch == low) {
                rule = caseRule(case_exceptions[middle * 2 + 1]);
                // The four characters in title case, between the other two.
                if (rule.kind >= 2) return if (to == .upper) wc - 1 else wc + 1;
                break;
            } else if (ch > low) {
                count /= 2;
            } else {
                base += count / 2;
                count -= count / 2;
            }
        }
    }
    // Rule 0 is a letter that changes to upper case, rule 1 one that changes to lower case.
    if (rule.kind == @backingInt(to)) return wc;
    return wc +% @as(u32, @bitCast(rule.delta));
}

fn towlower(wc: wint_t) callconv(.c) wint_t {
    return changeCase(wc, .lower);
}

fn __towlower_l(wc: wint_t, locale: *anyopaque) callconv(.c) wint_t {
    _ = locale;
    return towlower(wc);
}

fn towupper(wc: wint_t) callconv(.c) wint_t {
    return changeCase(wc, .upper);
}

fn __towupper_l(wc: wint_t, locale: *anyopaque) callconv(.c) wint_t {
    _ = locale;
    return towupper(wc);
}

fn wctrans(name: [*:0]const u8) callconv(.c) wctrans_t {
    if (std.mem.eql(u8, std.mem.span(name), "toupper")) return @ptrFromInt(1);
    if (std.mem.eql(u8, std.mem.span(name), "tolower")) return @ptrFromInt(2);
    return null;
}

fn __wctrans_l(name: [*:0]const u8, locale: *anyopaque) callconv(.c) wctrans_t {
    _ = locale;
    return wctrans(name);
}

fn towctrans(wc: wint_t, mapping: wctrans_t) callconv(.c) wint_t {
    return switch (@intFromPtr(mapping)) {
        1 => towupper(wc),
        2 => towlower(wc),
        else => wc,
    };
}

fn __towctrans_l(wc: wint_t, mapping: wctrans_t, locale: *anyopaque) callconv(.c) wint_t {
    _ = locale;
    return towctrans(wc, mapping);
}

test "classes of wide characters" {
    if (@bitSizeOf(wint_t) < 21) return error.SkipZigTest; // Windows
    const expect = std.testing.expect;
    try expect(iswalpha('a') != 0 and iswalpha(0xe9) != 0 and iswalpha(0x4e00) != 0 and iswalpha(0x20000) != 0);
    try expect(iswalpha('!') == 0 and iswalpha(' ') == 0 and iswalpha(0x2fffe) == 0);
    try expect(iswpunct('!') != 0 and iswpunct(0x3001) != 0 and iswpunct('a') == 0);
    try expect(iswcntrl(0) != 0 and iswcntrl(0x9f) != 0 and iswcntrl(0xa0) == 0 and iswcntrl(0xfff8) == 0);
    try expect(iswlower('a') != 0 and iswupper('a') == 0 and iswupper('A') != 0);
    try expect(iswgraph(0x4e00) != 0 and iswgraph(0x3000) == 0);
    try expect(iswctype('7', wctype("xdigit")) != 0 and iswctype('x', wctype("digit")) == 0);
    try std.testing.expectEqual(12, wctype("xdigit"));
    try std.testing.expectEqual(0, wctype("alph"));
    try std.testing.expectEqual(0, iswctype('a', 13));
}

test "case of wide characters" {
    if (@bitSizeOf(wint_t) < 21) return error.SkipZigTest; // Windows
    const pairs = [_][2]wint_t{
        .{ 'A', 'a' },      .{ 'Z', 'z' },       .{ 0xc9, 0xe9 },     .{ 0x178, 0xff },
        .{ 0x391, 0x3b1 },  .{ 0x410, 0x430 },   .{ 0x531, 0x561 },   .{ 0x1e00, 0x1e01 },
        .{ 0x2160, 0x2170 }, .{ 0xff21, 0xff41 }, .{ 0x10400, 0x10428 },
    };
    for (pairs) |pair| {
        try std.testing.expectEqual(pair[1], towlower(pair[0]));
        try std.testing.expectEqual(pair[0], towupper(pair[1]));
        try std.testing.expectEqual(pair[0], towupper(pair[0]));
        try std.testing.expectEqual(pair[1], towlower(pair[1]));
    }
    // The three forms of a letter that is D and Z with a caron.
    try std.testing.expectEqual(0x1c4, towupper(0x1c5));
    try std.testing.expectEqual(0x1c6, towlower(0x1c5));
    try std.testing.expectEqual('1', towupper('1'));
    try std.testing.expectEqual('a', towctrans('A', wctrans("tolower")));
}
