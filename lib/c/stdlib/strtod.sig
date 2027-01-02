//! Conversions between strings and floating point numbers. The work is in `__floatscan` and `printf`.

const builtin = @import("builtin");
const std = @import("std");
const wchar_t = std.c.wchar_t;
const symbol = @import("../../c.sig").symbol;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&atof, "atof");

        symbol(&strtof, "strtof");
        symbol(&strtod, "strtod");
        symbol(&strtold, "strtold");

        symbol(&wcstof, "wcstof");
        symbol(&wcstod, "wcstod");
        symbol(&wcstold, "wcstold");

        symbol(&ecvt, "ecvt");
        symbol(&fcvt, "fcvt");
        symbol(&gcvt, "gcvt");
    }
}

/// musl's struct _IO_FILE.
const File = extern struct {
    flags: c_uint,
    rpos: ?[*]u8,
    rend: ?[*]u8,
    close: ?*const fn (*File) callconv(.c) c_int,
    wend: ?[*]u8,
    wpos: ?[*]u8,
    mustbezero_1: ?[*]u8,
    wbase: ?[*]u8,
    read: ?*const fn (*File, [*]u8, usize) callconv(.c) usize,
    write: ?*const fn (*File, [*]const u8, usize) callconv(.c) usize,
    seek: ?*const fn (*File, i64, c_int) callconv(.c) i64,
    buf: ?[*]u8,
    buf_size: usize,
    prev: ?*File,
    next: ?*File,
    fd: c_int,
    pipe_pid: c_int,
    lockcount: c_long,
    mode: c_int,
    lock: c_int,
    lbf: c_int,
    cookie: ?*const anyopaque,
    off: i64,
    getln_buf: ?[*]u8,
    mustbezero_2: ?*anyopaque,
    shend: ?[*]u8,
    shlim: i64,
    shcnt: i64,
    prev_locked: ?*File,
    next_locked: ?*File,
    locale: ?*anyopaque,

    /// How many characters the scan has used.
    fn count(f: *const File) usize {
        const pending = @as(isize, @bitCast(@intFromPtr(f.rpos) -% @intFromPtr(f.buf)));
        return @intCast(f.shcnt + pending);
    }
};

extern "c" fn __shlim(*File, i64) void;
/// `precision` is 0 for float, 1 for double and 2 for long double.
extern "c" fn __floatscan(f: *File, precision: c_int, pushback: c_int) c_longdouble;
extern "c" fn sprintf([*]u8, [*:0]const u8, ...) c_int;

fn parse(comptime T: type, str: [*:0]const c_char, maybe_end: ?*[*:0]const c_char, precision: c_int) T {
    var f: File = std.mem.zeroes(File);
    f.buf = @ptrCast(@constCast(str));
    f.rpos = f.buf;
    f.rend = @ptrFromInt(std.math.maxInt(usize));
    __shlim(&f, 0);
    const value = __floatscan(&f, precision, 1);
    if (maybe_end) |end| end.* = str + f.count();
    return @floatCast(value);
}

fn strtof(noalias str: [*:0]const c_char, noalias end: ?*[*:0]const c_char) callconv(.c) f32 {
    return parse(f32, str, end, 0);
}

fn strtod(noalias str: [*:0]const c_char, noalias end: ?*[*:0]const c_char) callconv(.c) f64 {
    return parse(f64, str, end, 1);
}

fn strtold(noalias str: [*:0]const c_char, noalias end: ?*[*:0]const c_char) callconv(.c) c_longdouble {
    return parse(c_longdouble, str, end, 2);
}

fn atof(str: [*:0]const c_char) callconv(.c) f64 {
    return strtod(str, null);
}

/// Narrows the next wide characters into the buffer of the file. This knows that `len` is at most 1,
/// and that no character outside ASCII matters for a number, so each of them becomes '@'.
fn readWide(f: *File, out: [*]u8, len: usize) callconv(.c) usize {
    var source: [*]const wchar_t = @ptrCast(@alignCast(f.cookie.?));
    if (source[0] == 0) source = &[_]wchar_t{ '@', 0 };
    const buf = f.buf.?[0..f.buf_size];
    var n: usize = 0;
    while (n < buf.len and source[n] != 0) : (n += 1) {
        const byte = std.math.cast(u7, source[n]) orelse '@';
        buf[n] = byte;
    }
    f.rpos = buf.ptr;
    f.rend = buf.ptr + n;
    f.cookie = source + n;
    if (len == 0) return 0;
    out[0] = buf[0];
    f.rpos = buf.ptr + 1;
    return 1;
}

fn parseWide(comptime T: type, str: [*:0]const wchar_t, maybe_end: ?*[*:0]const wchar_t, precision: c_int) T {
    var start = str;
    while (std.c.iswspace(@bitCast(start[0])) != 0) start += 1;
    // Some bytes in front for characters that the scan puts back.
    var buf: [64]u8 = undefined;
    var f: File = std.mem.zeroes(File);
    f.buf = buf[4..];
    f.rpos = f.buf;
    f.rend = f.buf;
    f.buf_size = buf.len - 4;
    f.lock = -1;
    f.read = &readWide;
    f.cookie = start;
    __shlim(&f, 0);
    const value = __floatscan(&f, precision, 1);
    if (maybe_end) |end| {
        const used = f.count();
        end.* = if (used != 0) start + used else str;
    }
    return @floatCast(value);
}

fn wcstof(noalias str: [*:0]const wchar_t, noalias end: ?*[*:0]const wchar_t) callconv(.c) f32 {
    return parseWide(f32, str, end, 0);
}

fn wcstod(noalias str: [*:0]const wchar_t, noalias end: ?*[*:0]const wchar_t) callconv(.c) f64 {
    return parseWide(f64, str, end, 1);
}

fn wcstold(noalias str: [*:0]const wchar_t, noalias end: ?*[*:0]const wchar_t) callconv(.c) c_longdouble {
    return parseWide(c_longdouble, str, end, 2);
}

fn ecvt(x: f64, wanted: c_int, point: *c_int, sign: *c_int) callconv(.c) [*:0]u8 {
    const static = struct {
        // One more than musl has: 16 digits and the terminator.
        var digits: [17]u8 = undefined;
    };
    const n: c_int = if (wanted < 1 or wanted > 16) 15 else wanted;
    var buf: [32]u8 = undefined;
    const len: usize = @intCast(sprintf(&buf, "%.*e", n - 1, x));
    const negative = buf[0] == '-';
    sign.* = @intFromBool(negative);

    var used: usize = 0;
    var i: usize = @intFromBool(negative);
    while (i < len and buf[i] != 'e') : (i += 1) {
        if (buf[i] == '.') continue;
        static.digits[used] = buf[i];
        used += 1;
    }
    static.digits[used] = 0;
    // An infinity or a NaN has no exponent.
    point.* = if (i < len) (std.fmt.parseInt(c_int, buf[i + 1 .. len], 10) catch 0) + 1 else 0;
    return @ptrCast(&static.digits);
}

fn fcvt(x: f64, wanted: c_int, point: *c_int, sign: *c_int) callconv(.c) [*:0]u8 {
    var n: c_int = if (wanted < 0 or wanted > 1400) 1400 else wanted;
    var buf: [1500]u8 = undefined;
    const len: usize = @intCast(sprintf(&buf, "%.*f", n, x));
    const negative = buf[0] == '-';
    const digits = buf[@intFromBool(negative)..len];

    // How many digits after the point are zeros, or minus the number of those before it.
    var zeros: c_int = 0;
    if (digits[0] == '0') {
        for (digits[@min(2, digits.len)..]) |digit| {
            if (digit != '0') break;
            zeros += 1;
        }
    } else {
        zeros = -@as(c_int, @intCast(std.mem.findScalar(u8, digits, '.') orelse digits.len));
    }

    if (n <= zeros) {
        sign.* = @intFromBool(negative);
        point.* = 1;
        n = @min(n, 14);
        const all_zeros: [*:0]const u8 = "000000000000000";
        return @constCast(all_zeros + @as(usize, @intCast(14 - n)));
    }
    return ecvt(x, n - zeros, point, sign);
}

fn gcvt(x: f64, n: c_int, buf: [*]u8) callconv(.c) [*]u8 {
    _ = sprintf(buf, "%.*g", n, x);
    return buf;
}
