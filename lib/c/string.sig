const builtin = @import("builtin");
const std = @import("std");
const symbol = @import("../c.sig").symbol;
const c = std.c;

comptime {
    symbol(&strndup, "strndup");

    if (builtin.target.isMuslLibC()) {
        // memcpy implemented in compiler_rt
        // memmove implemented in compiler_rt
        // memset implemented in compiler_rt
        // memcmp implemented in compiler_rt
        symbol(&memchr, "memchr");
        symbol(&strcpy, "strcpy");
        symbol(&strncpy, "strncpy");
        symbol(&strcat, "strcat");
        symbol(&strncat, "strncat");
        symbol(&strcmp, "strcmp");
        symbol(&strncmp, "strncmp");
        symbol(&strcoll, "strcoll");
        symbol(&strxfrm, "strxfrm");
        symbol(&strchr, "strchr");
        symbol(&strrchr, "strrchr");
        symbol(&strcspn, "strcspn");
        symbol(&strspn, "strspn");
        symbol(&strpbrk, "strpbrk");
        symbol(&strstr, "strstr");
        symbol(&strtok, "strtok");
        symbol(&strdup, "strdup");
        // strlen is in compiler_rt

        symbol(&strtok_r, "strtok_r");
        symbol(&stpcpy, "stpcpy");
        symbol(&stpncpy, "stpncpy");
        symbol(&strnlen, "strnlen");
        symbol(&memmem, "memmem");

        symbol(&memccpy, "memccpy");

        symbol(&strsep, "strsep");
        symbol(&strlcat, "strlcat");
        symbol(&strlcpy, "strlcpy");
        symbol(&explicit_bzero, "explicit_bzero");

        symbol(&strchrnul, "strchrnul");
        symbol(&strcasestr, "strcasestr");
        symbol(&memrchr, "memrchr");
        symbol(&mempcpy, "mempcpy");

        symbol(&strcoll_l, "strcoll_l");
        symbol(&strxfrm_l, "strxfrm_l");

        symbol(&strverscmp, "strverscmp");
        symbol(&strerror_r, "strerror_r");
        symbol(&strerror_r, "__xpg_strerror_r");
        symbol(&strsignal, "strsignal");

        symbol(&wcscasecmp, "wcscasecmp");
        symbol(&wcsncasecmp, "wcsncasecmp");
        symbol(&wcscasecmp_l, "wcscasecmp_l");
        symbol(&wcsncasecmp_l, "wcsncasecmp_l");

        // These symbols are not in the public ABI of musl, however, it depends on these exports
        // internally. Once the internal dependencies are eliminated, these exports can be removed.
        symbol(&stpcpy, "__stpcpy");
        symbol(&stpncpy, "__stpncpy");
        symbol(&strchrnul, "__strchrnul");
        symbol(&memrchr, "__memrchr");
        symbol(&strcoll_l, "__strcoll_l");
        symbol(&strxfrm_l, "__strxfrm_l");
    }

    if (builtin.target.isMinGW()) {
        symbol(&strnlen, "strnlen");
        symbol(&mempcpy, "mempcpy");
        symbol(&strtok_r, "strtok_r");
    }
}

fn memchr(ptr: *const anyopaque, value: c_int, len: usize) callconv(.c) ?*anyopaque {
    const b: u8 = @truncate(@as(c_uint, @bitCast(value)));
    const bytes: [*]const u8 = @ptrCast(ptr);
    for (0..len) |i| {
        if (bytes[i] == b) return @constCast(&bytes[i]);
    }
    return null;
}

fn strcpy(noalias dst: [*]c_char, noalias src: [*:0]const c_char) callconv(.c) [*]c_char {
    _ = stpcpy(dst, src);
    return dst;
}

fn strncpy(noalias dst: [*]c_char, noalias src: [*]const c_char, max: usize) callconv(.c) [*]c_char {
    _ = stpncpy(dst, src, max);
    return dst;
}

fn strcat(noalias dst: [*:0]c_char, noalias src: [*:0]const c_char) callconv(.c) [*:0]c_char {
    return strncat(dst, src, std.math.maxInt(usize));
}

fn strncat(noalias dst: [*:0]c_char, noalias src: [*]const c_char, max: usize) callconv(.c) [*:0]c_char {
    var d: [*:0]u8 = @ptrCast(dst);
    var s: [*]const u8 = @ptrCast(src);
    var n = max;
    d += std.mem.findSentinel(u8, 0, d);
    while (n != 0 and s[0] != 0) {
        n -= 1;
        d[0] = s[0];
        d += 1;
        s += 1;
    }
    d[0] = 0;
    return dst;
}

fn strcmp(a: [*:0]const c_char, b: [*:0]const c_char) callconv(.c) c_int {
    return strncmp(a, b, std.math.maxInt(usize));
}

fn strncmp(a: [*]const c_char, b: [*]const c_char, max: usize) callconv(.c) c_int {
    return switch (std.mem.boundedOrderZ(u8, @ptrCast(a), @ptrCast(b), max)) {
        .eq => 0,
        .gt => 1,
        .lt => -1,
    };
}

fn strcoll(a: [*:0]const c_char, b: [*:0]const c_char) callconv(.c) c_int {
    return strcmp(a, b);
}

fn strcoll_l(a: [*:0]const c_char, b: [*:0]const c_char, locale: *anyopaque) callconv(.c) c_int {
    _ = locale;
    return strcoll(a, b);
}

fn strxfrm(noalias dest: ?[*]c_char, noalias src: [*:0]const c_char, n: usize) callconv(.c) usize {
    const l = std.c.strlen(src);
    if (n > l) _ = std.c.strcpy(dest.?, src);
    return l;
}

fn strxfrm_l(noalias dest: ?[*]c_char, noalias src: [*:0]const c_char, n: usize, locale: *anyopaque) callconv(.c) usize {
    _ = locale;
    return strxfrm(dest, src, n);
}

fn strchr(char_string: [*:0]const c_char, signed_large_char: c_int) callconv(.c) ?[*:0]c_char {
    const str: [*:0]const u8 = @ptrCast(char_string);
    const char: u8 = @truncate(@as(c_uint, @bitCast(signed_large_char)));
    const n = std.mem.findScalarSentinel(u8, 0, str, char);
    return if (str[n] == char) @ptrCast(@constCast(str + n)) else null;
}

fn strrchr(char_string: [*:0]const c_char, signed_large_char: c_int) callconv(.c) ?[*:0]c_char {
    const str: [*:0]const u8 = @ptrCast(char_string);
    const char: u8 = @truncate(@as(c_uint, @bitCast(signed_large_char)));
    const n = std.mem.findScalarLastSentinel(u8, 0, str, char);
    return if (str[n] == char) @ptrCast(@constCast(str[n..])) else null;
}

fn memrchr(ptr: *const anyopaque, signed_large_char: c_int, len: usize) callconv(.c) ?*anyopaque {
    const char: u8 = @truncate(@as(c_uint, @bitCast(signed_large_char)));
    const bytes: [*]const u8 = @ptrCast(ptr);
    return @constCast(bytes[std.mem.findScalarLast(u8, bytes[0..len], char) orelse return null ..]);
}

fn strcspn(p: [*:0]const c_char, values: [*:0]const c_char) callconv(.c) usize {
    return std.mem.findAnySentinel(u8, 0, @ptrCast(p), @ptrCast(values));
}

fn strspn(p: [*:0]const c_char, values: [*:0]const c_char) callconv(.c) usize {
    return std.mem.findNoneSentinel(u8, 0, @ptrCast(p), @ptrCast(values));
}

fn strpbrk(p: [*:0]const c_char, values: [*:0]const c_char) callconv(.c) ?[*:0]c_char {
    const index = std.c.strcspn(p, values);
    return if (p[index] == 0) null else @constCast(p[index..]);
}

fn strstr(haystack: [*:0]const c_char, needle: [*:0]const c_char) callconv(.c) ?[*:0]c_char {
    return @constCast(haystack[std.mem.find(u8, std.mem.span(@as([*:0]const u8, @ptrCast(haystack))), std.mem.span(@as([*:0]const u8, @ptrCast(needle)))) orelse return null ..]);
}

fn strtok(noalias maybe_str: ?[*:0]c_char, noalias values: [*:0]const c_char) callconv(.c) ?[*:0]c_char {
    const state = struct {
        var str: ?[*:0]c_char = null;
    };

    return strtok_r(maybe_str, values, &state.str);
}

fn strdup(str: [*:0]const c_char) callconv(.c) ?[*:0]c_char {
    const len = std.mem.len(str);
    const d_opaque = c.malloc(len + 1) orelse return null;
    const d: [*]c_char = @ptrCast(d_opaque);
    @memcpy(d[0 .. len + 1], str[0 .. len + 1]);
    return @ptrCast(d);
}

fn strndup(str: [*]const c_char, n: usize) callconv(.c) ?[*:0]c_char {
    const len = strnlen(str, n);
    const d_opaque = c.malloc(len + 1) orelse return null;
    const d: [*]c_char = @ptrCast(d_opaque);
    @memcpy(d[0..len], str[0..len]);
    d[len] = 0;
    return @ptrCast(d);
}

fn strtok_r(
    noalias optional_string: ?[*:0]c_char,
    noalias values: [*:0]const c_char,
    noalias iterator: *?[*:0]c_char,
) callconv(.c) ?[*:0]c_char {
    const start = if (optional_string) |s| s else if (iterator.*) |s| s else return null;
    const end = start + strspn(start, values);
    if (end[0] == 0) {
        iterator.* = null;
        return null;
    }
    const it = end + std.c.strcspn(end, values);
    if (it[0] != 0) {
        it[0] = 0;
        iterator.* = it + 1;
    } else {
        iterator.* = null;
    }
    return end;
}

fn stpcpy(noalias dst: [*]c_char, noalias src: [*:0]const c_char) callconv(.c) [*]c_char {
    var d: [*:0]u8 = @ptrCast(dst);
    var s: [*:0]const u8 = @ptrCast(src);
    while (true) {
        const elem = s[0];
        d[0] = elem;
        if (elem == 0) return @ptrCast(d);
        d += 1;
        s += 1;
    }
}

fn stpncpy(noalias dst: [*]c_char, noalias src: [*]const c_char, max: usize) callconv(.c) [*]c_char {
    const src_len = strnlen(src, max);
    const copying_len = @min(max, src_len);
    @memcpy(dst[0..copying_len], src[0..copying_len]);
    @memset(dst[copying_len..][0 .. max - copying_len], 0x00);
    return dst + copying_len;
}

fn strnlen(str: [*]const c_char, max: usize) callconv(.c) usize {
    for (0..max) |i| {
        if (str[i] == 0) return i;
    }
    return max;
}

fn memmem(haystack: *const anyopaque, haystack_len: usize, needle: *const anyopaque, needle_len: usize) callconv(.c) ?*anyopaque {
    const haystack_bytes: [*:0]const u8 = @ptrCast(haystack);
    const needle_bytes: [*:0]const u8 = @ptrCast(needle);

    return @constCast(haystack_bytes[std.mem.find(u8, haystack_bytes[0..haystack_len], needle_bytes[0..needle_len]) orelse return null ..]);
}

fn strsep(string_pointer: *?[*:0]c_char, values: [*:0]const c_char) callconv(.c) ?[*]c_char {
    const string = string_pointer.* orelse return null;
    const span = std.c.strcspn(string, values);
    if (string[span] == 0) {
        string_pointer.* = null;
        return string;
    }
    string[span] = 0;
    string_pointer.* = string + span + 1;
    return string;
}

fn strlcat(dst: [*:0]c_char, src: [*:0]const c_char, dst_total_len: usize) callconv(.c) usize {
    const dst_len = strnlen(dst, dst_total_len);
    const src_bytes = std.mem.span(@as([*:0]const u8, @ptrCast(src)));

    if (dst_total_len == dst_len) return dst_len + src_bytes.len;

    const copying_len = @min(dst_total_len - (dst_len + 1), src_bytes.len);

    @memcpy(dst[dst_len..][0..copying_len], src[0..copying_len]);
    dst[dst_len + copying_len] = 0;
    return dst_len + src_bytes.len;
}

fn strlcpy(dst: [*]c_char, src: [*:0]const c_char, dst_total_len: usize) callconv(.c) usize {
    const src_bytes = std.mem.span(@as([*:0]const u8, @ptrCast(src)));
    if (dst_total_len != 0) {
        const copying_len = @min(src_bytes.len, dst_total_len - 1);
        @memcpy(dst[0..copying_len], src[0..copying_len]);
        dst[copying_len] = 0;
    }
    return src_bytes.len;
}

fn memccpy(noalias dst: *anyopaque, noalias src: *const anyopaque, value: c_int, len: usize) callconv(.c) ?*anyopaque {
    const dst_bytes: [*]u8 = @ptrCast(dst);
    const src_bytes: [*]const u8 = @ptrCast(src);
    const value_u8: u8 = @truncate(@as(c_uint, @bitCast(value)));
    for (0..len) |i| {
        dst_bytes[i] = src_bytes[i];
        if (src_bytes[i] == value_u8) return dst_bytes + i + 1;
    }
    return null;
}

fn explicit_bzero(ptr: *anyopaque, len: usize) callconv(.c) void {
    const bytes: [*]u8 = @ptrCast(ptr);
    std.crypto.secureZero(u8, bytes[0..len]);
}

fn strchrnul(char_string: [*:0]const c_char, signed_large_char: c_int) callconv(.c) [*:0]c_char {
    const str: [*:0]const u8 = @ptrCast(char_string);
    const char: u8 = @truncate(@as(c_uint, @bitCast(signed_large_char)));
    return @ptrCast(@constCast(str + std.mem.findScalarSentinel(u8, 0, str, char)));
}

fn strcasestr(haystack: [*:0]const c_char, needle: [*:0]const c_char) callconv(.c) ?[*:0]c_char {
    return @constCast(haystack[std.ascii.findIgnoreCase(
        std.mem.span(@as([*:0]const u8, @ptrCast(haystack))),
        std.mem.span(@as([*:0]const u8, @ptrCast(needle))),
    ) orelse return null ..]);
}

fn mempcpy(noalias dst: *anyopaque, noalias src: *const anyopaque, len: usize) callconv(.c) *anyopaque {
    const dst_bytes: [*]u8 = @ptrCast(dst);
    const src_bytes: [*]const u8 = @ptrCast(src);
    @memcpy(dst_bytes[0..len], src_bytes[0..len]);
    return dst_bytes + len;
}

extern "c" fn strerror(c_int) [*:0]const c_char;
/// Translates a message to the language of the current locale.
extern "c" fn __lctrans_cur([*:0]const u8) [*:0]u8;
extern "c" fn towlower(std.c.wint_t) std.c.wint_t;

fn strerror_r(err: c_int, buf: [*]c_char, len: usize) callconv(.c) c_int {
    return if (strlcpy(buf, strerror(err), len) >= len) @backingInt(c.E.RANGE) else 0;
}

const signal_count = std.os.linux.NSIG;

/// The names of the signals one after another, each with a zero at the end. The standard signals come
/// in the order of their numbers on most processors.
const signal_names = blk: {
    @setEvalBranchQuota(100_000);
    const sixteen = if (builtin.cpu.arch.isMips()) "Emulator trap" else "Stack fault";
    var names: []const u8 = "Unknown signal\x00" ++
        "Hangup\x00" ++
        "Interrupt\x00" ++
        "Quit\x00" ++
        "Illegal instruction\x00" ++
        "Trace/breakpoint trap\x00" ++
        "Aborted\x00" ++
        "Bus error\x00" ++
        "Arithmetic exception\x00" ++
        "Killed\x00" ++
        "User defined signal 1\x00" ++
        "Segmentation fault\x00" ++
        "User defined signal 2\x00" ++
        "Broken pipe\x00" ++
        "Alarm clock\x00" ++
        "Terminated\x00" ++
        sixteen ++ "\x00" ++
        "Child process status\x00" ++
        "Continued\x00" ++
        "Stopped (signal)\x00" ++
        "Stopped\x00" ++
        "Stopped (tty input)\x00" ++
        "Stopped (tty output)\x00" ++
        "Urgent I/O condition\x00" ++
        "CPU time limit exceeded\x00" ++
        "File size limit exceeded\x00" ++
        "Virtual timer expired\x00" ++
        "Profiling timer expired\x00" ++
        "Window changed\x00" ++
        "I/O possible\x00" ++
        "Power failure\x00" ++
        "Bad system call\x00";
    for (32..signal_count) |number| names = names ++ std.fmt.comptimePrint("RT{d}\x00", .{number});
    break :blk names[0..names.len].*;
};

/// The place in `signal_names` of the signals 0 to 31 of MIPS, which has numbers of its own.
const mips_signals = [32]u8{
    0, 1, 2, 3, 4, 5, 6, 16, 8, 9, 7, 11, 31, 13, 14, 15, 10, 12, 17, 30, 28, 23, 29, 19, 20, 18, 21, 22, 26, 27, 24, 25,
};

fn signalName(signal: c_int) [*:0]const u8 {
    var skip: usize = if (signal > 0 and signal < signal_count) @intCast(signal) else 0;
    if (builtin.cpu.arch.isMips() and skip < mips_signals.len) skip = mips_signals[skip];
    const names: []const u8 = &signal_names;
    var start: usize = 0;
    while (skip != 0) : (skip -= 1) start = std.mem.findScalarPos(u8, names, start, 0).? + 1;
    return @ptrCast(names.ptr + start);
}

fn strsignal(signal: c_int) callconv(.c) [*:0]u8 {
    return __lctrans_cur(signalName(signal));
}

fn strverscmp(a_ptr: [*:0]const c_char, b_ptr: [*:0]const c_char) callconv(.c) c_int {
    const a: [*:0]const u8 = @ptrCast(a_ptr);
    const b: [*:0]const u8 = @ptrCast(b_ptr);
    const isDigit = std.ascii.isDigit;

    // Find the longest common prefix, where the digits at its end start, and whether all those are zeros.
    var i: usize = 0;
    var digits: usize = 0;
    var zeros = true;
    while (a[i] == b[i]) : (i += 1) {
        if (a[i] == 0) return 0;
        if (!isDigit(a[i])) {
            digits = i + 1;
            zeros = true;
        } else if (a[i] != '0') {
            zeros = false;
        }
    }

    if (a[digits] -% '1' < 9 and b[digits] -% '1' < 9) {
        // Two numbers without a zero in front: the one with more digits is greater.
        var j = i;
        while (isDigit(a[j])) : (j += 1) {
            if (!isDigit(b[j])) return 1;
        }
        if (isDigit(b[j])) return -1;
    } else if (zeros and digits < i and (isDigit(a[i]) or isDigit(b[i]))) {
        // After common zeros, digits come before everything else.
        return @as(c_int, a[i] -% '0') - (b[i] -% '0');
    }
    return @as(c_int, a[i]) - b[i];
}

fn wcscasecmp(a: [*:0]const c.wchar_t, b: [*:0]const c.wchar_t) callconv(.c) c_int {
    return wcsncasecmp(a, b, std.math.maxInt(usize));
}

fn wcsncasecmp(a: [*]const c.wchar_t, b: [*]const c.wchar_t, max: usize) callconv(.c) c_int {
    for (0..max) |i| {
        const l = towlower(@bitCast(a[i]));
        const r = towlower(@bitCast(b[i]));
        if (l != r or a[i] == 0) return @bitCast(l -% r);
    }
    return 0;
}

fn wcscasecmp_l(a: [*:0]const c.wchar_t, b: [*:0]const c.wchar_t, locale: *anyopaque) callconv(.c) c_int {
    _ = locale;
    return wcscasecmp(a, b);
}

fn wcsncasecmp_l(a: [*]const c.wchar_t, b: [*]const c.wchar_t, max: usize, locale: *anyopaque) callconv(.c) c_int {
    _ = locale;
    return wcsncasecmp(a, b, max);
}

test strverscmp {
    const cases = [_]struct { [:0]const u8, [:0]const u8, c_int }{
        // From the manual of glibc.
        .{ "no digit", "no digit", 0 },
        .{ "item#99", "item#100", -1 },
        .{ "alpha1", "alpha001", 1 },
        .{ "part1_f012", "part1_f01", 1 },
        .{ "foo.009", "foo.0", -1 },
        .{ "000", "00", -1 },
        .{ "00", "01", -1 },
        .{ "01", "010", -1 },
        .{ "09", "0", -1 },
        .{ "9", "10", -1 },
    };
    for (cases) |case| {
        const result = strverscmp(@ptrCast(case[0]), @ptrCast(case[1]));
        try std.testing.expectEqual(case[2], std.math.sign(result));
    }
}

test memccpy {
    var buf: [8]u8 = @splat('-');
    try std.testing.expectEqual(@as(?*anyopaque, buf[3..]), memccpy(&buf, "ab:cd", ':', 5));
    try std.testing.expectEqualStrings("ab:-", buf[0..4]);
    try std.testing.expectEqual(null, memccpy(&buf, "ab:cd", 'x', 5));
    try std.testing.expectEqualStrings("ab:cd-", buf[0..6]);
}
