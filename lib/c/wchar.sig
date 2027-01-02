const builtin = @import("builtin");

const std = @import("std");
const wint_t = std.c.wint_t;
const wchar_t = std.c.wchar_t;

const symbol = @import("../c.sig").symbol;
const c = std.c;
const tableBit = @import("wctype.sig").tableBit;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&wmemchr, "wmemchr");
        symbol(&wmemcmp, "wmemcmp");
        symbol(&wmemcpy, "wmemcpy");
        symbol(&wmemmove, "wmemmove");
        symbol(&wmemset, "wmemset");
        symbol(&wcsnlen, "wcsnlen");
        symbol(&wcscmp, "wcscmp");
        symbol(&wcsncmp, "wcsncmp");
        symbol(&wcpcpy, "wcpcpy");
        symbol(&wcpncpy, "wcpncpy");
        symbol(&wcscpy, "wcscpy");
        symbol(&wcsncpy, "wcsncpy");
        symbol(&wcscat, "wcscat");
        symbol(&wcsncat, "wcsncat");
        symbol(&wcschr, "wcschr");
        symbol(&wcsrchr, "wcsrchr");
        symbol(&wcsspn, "wcsspn");
        symbol(&wcscspn, "wcscspn");
        symbol(&wcspbrk, "wcspbrk");
        symbol(&wcstok, "wcstok");
        symbol(&wcsstr, "wcsstr");
        symbol(&wcsdup, "wcsdup");
        symbol(&wcswcs, "wcswcs");
        symbol(&wcwidth, "wcwidth");
        symbol(&wcswidth, "wcswidth");
    }

    if (builtin.target.isMinGW()) {
        symbol(&wmemchr, "wmemchr");
        symbol(&wmemcmp, "wmemcmp");
        symbol(&wmemcpy, "wmemcpy");
        symbol(&wmempcpy, "wmempcpy");
        symbol(&wmemmove, "wmemmove");
        symbol(&wmemset, "wmemset");
        symbol(&wcsnlen, "wcsnlen");
    }
}

fn wmemchr(ptr: [*]const wchar_t, value: wchar_t, len: usize) callconv(.c) ?*wchar_t {
    for (0..len) |i| {
        if (ptr[i] == value) return @constCast(&ptr[i]);
    }
    return null;
}

fn wmemcmp(a: [*]const wchar_t, b: [*]const wchar_t, len: usize) callconv(.c) c_int {
    return switch (std.mem.order(wchar_t, a[0..len], b[0..len])) {
        .eq => 0,
        .gt => 1,
        .lt => -1,
    };
}

fn wmemcpy(noalias dest: [*]wchar_t, noalias src: [*]const wchar_t, len: usize) callconv(.c) [*]wchar_t {
    @memcpy(dest[0..len], src[0..len]);
    return dest;
}

fn wmempcpy(noalias dest: [*]wchar_t, noalias src: [*]const wchar_t, len: usize) callconv(.c) [*]wchar_t {
    @memcpy(dest[0..len], src[0..len]);
    return dest + len;
}

fn wmemmove(dest: [*]wchar_t, src: [*]const wchar_t, len: usize) callconv(.c) [*]wchar_t {
    @memmove(dest[0..len], src[0..len]);
    return dest;
}

fn wmemset(dest: [*]wchar_t, elem: wchar_t, len: usize) callconv(.c) [*]wchar_t {
    @memset(dest[0..len], elem);
    return dest;
}

fn wcsnlen(str: [*:0]const wchar_t, max: usize) callconv(.c) usize {
    for (0..max) |i| {
        if (str[i] == 0) return i;
    }
    return max;
}

fn wcscmp(a: [*:0]const wchar_t, b: [*:0]const wchar_t) callconv(.c) c_int {
    return wcsncmp(a, b, std.math.maxInt(usize));
}

fn wcsncmp(a: [*]const wchar_t, b: [*]const wchar_t, max: usize) callconv(.c) c_int {
    return switch (std.mem.boundedOrderZ(wchar_t, a, b, max)) {
        .eq => 0,
        .gt => 1,
        .lt => -1,
    };
}

fn wcpcpy(noalias dst: [*]wchar_t, noalias src: [*:0]const wchar_t) callconv(.c) [*]wchar_t {
    const src_len = std.mem.len(src);
    @memcpy(dst[0 .. src_len + 1], src[0 .. src_len + 1]);
    return dst + src_len;
}

fn wcpncpy(noalias dst: [*]wchar_t, noalias src: [*:0]const wchar_t, max: usize) callconv(.c) [*]wchar_t {
    const src_len = wcsnlen(src, max);
    const copying_len = @min(max, src_len);
    @memcpy(dst[0..copying_len], src[0..copying_len]);
    @memset(dst[copying_len..][0 .. max - copying_len], 0x00);
    return dst + copying_len;
}

fn wcscpy(noalias dst: [*]wchar_t, noalias src: [*:0]const wchar_t) callconv(.c) [*]wchar_t {
    _ = wcpcpy(dst, src);
    return dst;
}

fn wcsncpy(noalias dst: [*]wchar_t, noalias src: [*:0]const wchar_t, max: usize) callconv(.c) [*]wchar_t {
    _ = wcpncpy(dst, src, max);
    return dst;
}

fn wcscat(noalias dst: [*:0]wchar_t, noalias src: [*:0]const wchar_t) callconv(.c) [*:0]wchar_t {
    return wcsncat(dst, src, std.math.maxInt(usize));
}

fn wcsncat(noalias dst: [*:0]wchar_t, noalias src: [*:0]const wchar_t, max: usize) callconv(.c) [*:0]wchar_t {
    const dst_len = std.mem.len(dst);
    const src_len = std.mem.len(src);
    const copying_len = @min(max, src_len);

    @memcpy(dst[dst_len..][0..copying_len], src[0..copying_len]);
    dst[dst_len + copying_len] = 0;
    return dst[0..(dst_len + copying_len) :0].ptr;
}

fn wcschr(p: [*:0]const wchar_t, value: wchar_t) callconv(.c) ?[*:0]wchar_t {
    const n = std.mem.findScalarSentinel(wchar_t, 0, p, value);
    return if (p[n] == value) @constCast(p[n..]) else null;
}

fn wcsrchr(p: [*:0]const wchar_t, value: wchar_t) callconv(.c) ?[*:0]wchar_t {
    const n = std.mem.findScalarLastSentinel(wchar_t, 0, p, value);
    return if (p[n] == value) @constCast(p[n..]) else null;
}

fn wcsspn(p: [*:0]const wchar_t, values: [*:0]const wchar_t) callconv(.c) usize {
    return std.mem.findNoneSentinel(wchar_t, 0, p, values);
}

fn wcscspn(p: [*:0]const wchar_t, values: [*:0]const wchar_t) callconv(.c) usize {
    return std.mem.findAnySentinel(wchar_t, 0, p, values);
}

fn wcspbrk(p: [*:0]const wchar_t, values: [*:0]const wchar_t) callconv(.c) ?[*:0]wchar_t {
    const index = std.c.wcscspn(p, values);
    return if (p[index] == 0) null else @constCast(p[index..]);
}

fn wcstok(noalias maybe_str: ?[*:0]wchar_t, noalias values: [*:0]const wchar_t, noalias state: *?[*:0]wchar_t) callconv(.c) ?[*:0]wchar_t {
    const str = if (maybe_str) |str|
        str
    else if (state.*) |state_str|
        state_str
    else
        return null;

    const str_chars = std.mem.span(str);
    const values_chars = std.mem.span(values);
    const tok_start = std.mem.findNone(wchar_t, str_chars, values_chars) orelse return null;

    if (std.mem.findAnyPos(wchar_t, str_chars, tok_start, values_chars)) |tok_end| {
        str[tok_end] = 0;
        state.* = str[tok_end + 1 ..];
    } else {
        state.* = str[str_chars.len..];
    }

    return str[tok_start..];
}

fn wcsstr(noalias haystack: [*:0]const wchar_t, noalias needle: [*:0]const wchar_t) callconv(.c) ?[*:0]wchar_t {
    return @constCast(haystack[std.mem.find(wchar_t, std.mem.span(haystack), std.mem.span(needle)) orelse return null ..]);
}

fn wcswcs(noalias haystack: [*:0]const wchar_t, noalias needle: [*:0]const wchar_t) callconv(.c) ?[*:0]wchar_t {
    return wcsstr(haystack, needle);
}

fn wcsdup(str: [*:0]const wchar_t) callconv(.c) ?[*:0]wchar_t {
    const len = c.wcslen(str);
    const size = (len + 1) * @sizeOf(wchar_t);
    const d_opaque = c.malloc(size) orelse return null;
    const d: [*]wchar_t = @ptrCast(@alignCast(d_opaque));
    return @ptrCast(wmemcpy(d, str, len + 1));
}

const nonspacing_table = @embedFile("locale/data/nonspacing.bin");
const wide_table = @embedFile("locale/data/wide.bin");

fn wcwidth(wide: wchar_t) callconv(.c) c_int {
    const wc: u32 = @bitCast(wide);
    if (wc < 0xff) return if (((wc + 1) & 0x7f) >= 0x21) 1 else if (wc != 0) -1 else 0;
    if ((wc & 0xfffeffff) < 0xfffe) {
        if (tableBit(nonspacing_table, wc)) return 0;
        return if (tableBit(wide_table, wc)) 2 else 1;
    }
    if ((wc & 0xfffe) == 0xfffe) return -1;
    return switch (wc) {
        0x20000...0x3ffff => 2,
        0xe0001, 0xe0020...0xe007e, 0xe0100...0xe01ee => 0,
        else => 1,
    };
}

fn wcswidth(str: [*:0]const wchar_t, max: usize) callconv(.c) c_int {
    var width: c_int = 0;
    for (0..max) |i| {
        if (str[i] == 0) break;
        const w = wcwidth(str[i]);
        if (w < 0) return w;
        width += w;
    }
    return width;
}

test wcwidth {
    if (@bitSizeOf(wchar_t) != 32) return error.SkipZigTest;
    const expectEqual = std.testing.expectEqual;
    try expectEqual(1, wcwidth('a'));
    try expectEqual(0, wcwidth(0));
    try expectEqual(-1, wcwidth('\n'));
    try expectEqual(0, wcwidth(0x301));
    try expectEqual(2, wcwidth(0x4e00));
    try expectEqual(2, wcwidth(0x1f600));
    try expectEqual(2, wcwidth(0x20000));
    try expectEqual(-1, wcwidth(0x1ffff));
    const text = [_:0]wchar_t{ 'a', 0x4e00 };
    try expectEqual(3, wcswidth(&text, 10));
    try expectEqual(1, wcswidth(&text, 1));
}
