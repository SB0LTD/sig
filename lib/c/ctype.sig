const builtin = @import("builtin");
const std = @import("std");
const symbol = @import("../c.sig").symbol;
const locale_impl = @import("locale/impl.sig");

comptime {
    if (builtin.target.isMuslLibC()) {
        // Functions specific to musl.
        symbol(&isalnum, "isalnum");
        symbol(&isalpha, "isalpha");
        symbol(&isblank, "isblank");
        symbol(&iscntrl, "iscntrl");
        symbol(&isdigit, "isdigit");
        symbol(&isgraph, "isgraph");
        symbol(&islower, "islower");
        symbol(&isprint, "isprint");
        symbol(&ispunct, "ispunct");
        symbol(&isspace, "isspace");
        symbol(&isupper, "isupper");
        symbol(&isxdigit, "isxdigit");
        symbol(&tolower, "tolower");
        symbol(&toupper, "toupper");

        symbol(&__isalnum_l, "__isalnum_l");
        symbol(&__isalpha_l, "__isalpha_l");
        symbol(&__isblank_l, "__isblank_l");
        symbol(&__iscntrl_l, "__iscntrl_l");
        symbol(&__isdigit_l, "__isdigit_l");
        symbol(&__isgraph_l, "__isgraph_l");
        symbol(&__islower_l, "__islower_l");
        symbol(&__isprint_l, "__isprint_l");
        symbol(&__ispunct_l, "__ispunct_l");
        symbol(&__isspace_l, "__isspace_l");
        symbol(&__isupper_l, "__isupper_l");
        symbol(&__isxdigit_l, "__isxdigit_l");
        symbol(&__tolower_l, "__tolower_l");
        symbol(&__toupper_l, "__toupper_l");

        symbol(&__isalnum_l, "isalnum_l");
        symbol(&__isalpha_l, "isalpha_l");
        symbol(&__isblank_l, "isblank_l");
        symbol(&__iscntrl_l, "iscntrl_l");
        symbol(&__isdigit_l, "isdigit_l");
        symbol(&__isgraph_l, "isgraph_l");
        symbol(&__islower_l, "islower_l");
        symbol(&__isprint_l, "isprint_l");
        symbol(&__ispunct_l, "ispunct_l");
        symbol(&__isspace_l, "isspace_l");
        symbol(&__isupper_l, "isupper_l");
        symbol(&__isxdigit_l, "isxdigit_l");
        symbol(&__tolower_l, "tolower_l");
        symbol(&__toupper_l, "toupper_l");

        symbol(&isascii, "isascii");
        symbol(&toascii, "toascii");

        // For programs built against glibc, and for the macro `MB_CUR_MAX`.
        symbol(&__ctype_b_loc, "__ctype_b_loc");
        symbol(&__ctype_tolower_loc, "__ctype_tolower_loc");
        symbol(&__ctype_toupper_loc, "__ctype_toupper_loc");
        symbol(&__ctype_get_mb_cur_max, "__ctype_get_mb_cur_max");
    }
}

// NOTE: If the input is not representable as an unsigned char or is not EOF (which is a negative integer value) the behaviour is undefined.

fn isalnum(c: c_int) callconv(.c) c_int {
    return @intFromBool(std.ascii.isAlphanumeric(@truncate(@as(c_uint, @bitCast(c))))); // @truncate instead of @intCast as we have to handle EOF
}

fn __isalnum_l(c: c_int, locale: *anyopaque) callconv(.c) c_int {
    _ = locale;
    return isalnum(c);
}

fn isalpha(c: c_int) callconv(.c) c_int {
    return @intFromBool(std.ascii.isAlphabetic(@truncate(@as(c_uint, @bitCast(c)))));
}

fn __isalpha_l(c: c_int, locale: *anyopaque) callconv(.c) c_int {
    _ = locale;
    return isalpha(c);
}

fn isblank(c: c_int) callconv(.c) c_int {
    return @intFromBool(c == ' ' or c == '\t');
}

fn __isblank_l(c: c_int, locale: *anyopaque) callconv(.c) c_int {
    _ = locale;
    return isblank(c);
}

fn iscntrl(c: c_int) callconv(.c) c_int {
    return @intFromBool(std.ascii.isControl(@truncate(@as(c_uint, @bitCast(c)))));
}

fn __iscntrl_l(c: c_int, locale: *anyopaque) callconv(.c) c_int {
    _ = locale;
    return iscntrl(c);
}

fn isdigit(c: c_int) callconv(.c) c_int {
    return @intFromBool(std.ascii.isDigit(@truncate(@as(c_uint, @bitCast(c)))));
}

fn __isdigit_l(c: c_int, locale: *anyopaque) callconv(.c) c_int {
    _ = locale;
    return isdigit(c);
}

fn isgraph(c: c_int) callconv(.c) c_int {
    return @intFromBool(std.ascii.isGraphical(@truncate(@as(c_uint, @bitCast(c)))));
}

fn __isgraph_l(c: c_int, locale: *anyopaque) callconv(.c) c_int {
    _ = locale;
    return isgraph(c);
}

fn islower(c: c_int) callconv(.c) c_int {
    return @intFromBool(std.ascii.isLower(@truncate(@as(c_uint, @bitCast(c)))));
}

fn __islower_l(c: c_int, locale: *anyopaque) callconv(.c) c_int {
    _ = locale;
    return islower(c);
}

fn isprint(c: c_int) callconv(.c) c_int {
    return @intFromBool(std.ascii.isPrint(@truncate(@as(c_uint, @bitCast(c)))));
}

fn __isprint_l(c: c_int, locale: *anyopaque) callconv(.c) c_int {
    _ = locale;
    return isprint(c);
}

fn ispunct(c: c_int) callconv(.c) c_int {
    return @intFromBool(std.ascii.isPunctuation(@truncate(@as(c_uint, @bitCast(c)))));
}

fn __ispunct_l(c: c_int, locale: *anyopaque) callconv(.c) c_int {
    _ = locale;
    return ispunct(c);
}

fn isspace(c: c_int) callconv(.c) c_int {
    return @intFromBool(std.ascii.isWhitespace(@truncate(@as(c_uint, @bitCast(c)))));
}

fn __isspace_l(c: c_int, locale: *anyopaque) callconv(.c) c_int {
    _ = locale;
    return isspace(c);
}

fn isupper(c: c_int) callconv(.c) c_int {
    return @intFromBool(std.ascii.isUpper(@truncate(@as(c_uint, @bitCast(c)))));
}

fn __isupper_l(c: c_int, locale: *anyopaque) callconv(.c) c_int {
    _ = locale;
    return isupper(c);
}

fn isxdigit(c: c_int) callconv(.c) c_int {
    return @intFromBool(std.ascii.isHex(@truncate(@as(c_uint, @bitCast(c)))));
}

fn __isxdigit_l(c: c_int, locale: *anyopaque) callconv(.c) c_int {
    _ = locale;
    return isxdigit(c);
}

fn tolower(c: c_int) callconv(.c) c_int {
    if (isupper(c) != 0) return std.ascii.toLower(@intCast(c));
    return c;
}

fn __tolower_l(c: c_int, locale: *anyopaque) callconv(.c) c_int {
    _ = locale;
    return tolower(c);
}

fn toupper(c: c_int) callconv(.c) c_int {
    if (islower(c) != 0) return std.ascii.toUpper(@intCast(c));
    return c;
}

fn __toupper_l(c: c_int, locale: *anyopaque) callconv(.c) c_int {
    _ = locale;
    return toupper(c);
}

fn isascii(c: c_int) callconv(.c) c_int {
    return @intFromBool(std.ascii.isAscii(@truncate(@as(c_uint, @bitCast(c)))));
}

fn toascii(c: c_int) callconv(.c) c_int {
    return c & 0x7F;
}

/// The tables of glibc's `ctype.h` have an entry for each value from -128 to 255.
const table_zero = 128;

/// The classes of a character, as glibc numbers them: the bits are in the order of a big-endian
/// processor's 16-bit number, and a little-endian processor has the bytes the other way around.
const class_table: [table_zero + 256]u16 = blk: {
    @setEvalBranchQuota(10_000);
    var table: [table_zero + 256]u16 = @splat(0);
    for (0..128) |ch| {
        const classes: u16 = switch (ch) {
            '\t' => 0x320,
            '\n'...'\r' => 0x220,
            0...'\t' - 1, '\r' + 1...0x1f, 0x7f => 0x200,
            ' ' => 0x160,
            '0'...'9' => 0x8d8,
            'A'...'F' => 0x8d5,
            'G'...'Z' => 0x8c5,
            'a'...'f' => 0x8d6,
            'g'...'z' => 0x8c6,
            else => 0x4c0,
        };
        table[table_zero + ch] = std.mem.nativeToBig(u16, classes);
    }
    break :blk table;
};

fn caseTable(comptime convert: fn (u8) u8) [table_zero + 256]i32 {
    @setEvalBranchQuota(10_000);
    var table: [table_zero + 256]i32 = @splat(0);
    for (0..128) |ch| table[table_zero + ch] = convert(@intCast(ch));
    return table;
}

const lower_table = caseTable(std.ascii.toLower);
const upper_table = caseTable(std.ascii.toUpper);

const class_ptr: [*]const u16 = class_table[table_zero..];
const lower_ptr: [*]const i32 = lower_table[table_zero..];
const upper_ptr: [*]const i32 = upper_table[table_zero..];

fn __ctype_b_loc() callconv(.c) *const [*]const u16 {
    return &class_ptr;
}

fn __ctype_tolower_loc() callconv(.c) *const [*]const i32 {
    return &lower_ptr;
}

fn __ctype_toupper_loc() callconv(.c) *const [*]const i32 {
    return &upper_ptr;
}

fn __ctype_get_mb_cur_max() callconv(.c) usize {
    return locale_impl.mbCurMax();
}

test "tables of ctype.h" {
    const expectEqual = std.testing.expectEqual;
    try expectEqual(std.mem.nativeToBig(u16, 0x8d5), __ctype_b_loc().*['A']);
    try expectEqual(std.mem.nativeToBig(u16, 0x4c0), __ctype_b_loc().*['~']);
    try expectEqual(std.mem.nativeToBig(u16, 0x320), __ctype_b_loc().*['\t']);
    try expectEqual(0, __ctype_b_loc().*[200]);
    try expectEqual('q', __ctype_tolower_loc().*['Q']);
    try expectEqual('[', __ctype_tolower_loc().*['[']);
    try expectEqual('Q', __ctype_toupper_loc().*['q']);
    try expectEqual(0, upper_table[0]);
}
