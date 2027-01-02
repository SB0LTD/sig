//! The scanf functions of mingw: the ones with GNU rules, `__mingw_*scanf`, which use `sformat.sig`, and the
//! ones with Microsoft's. UCRT has no `scanf`, only the `__stdio_common_*` functions behind it.

const builtin = @import("builtin");
const std = @import("std");
const symbol = @import("../../c.sig").symbol;
const sformat = @import("sformat.sig");
const Arguments = sformat.Arguments;
const FILE = sformat.FILE;
const VaList = std.lang.VaList;

comptime {
    if (builtin.target.isMinGW() and (builtin.link_libc or !builtin.is_test)) {
        symbol(&mingwScanf, "__mingw_scanf");
        symbol(&mingwVscanf, "__mingw_vscanf");
        symbol(&mingwFscanf, "__mingw_fscanf");
        symbol(&mingwVfscanf, "__mingw_vfscanf");
        symbol(&mingwSscanf, "__mingw_sscanf");
        symbol(&mingwVsscanf, "__mingw_vsscanf");
        symbol(&mingwWscanf, "__mingw_wscanf");
        symbol(&mingwVwscanf, "__mingw_vwscanf");
        symbol(&mingwFwscanf, "__mingw_fwscanf");
        symbol(&mingwVfwscanf, "__mingw_vfwscanf");
        symbol(&mingwSwscanf, "__mingw_swscanf");
        symbol(&mingwVswscanf, "__mingw_vswscanf");

        symbol(&scanf, "scanf");
        symbol(&vscanf, "vscanf");
        symbol(&fscanf, "fscanf");
        symbol(&vfscanf, "vfscanf");
        symbol(&sscanf, "sscanf");
        symbol(&vsscanf, "vsscanf");
        symbol(&snscanf, "_snscanf");
        symbol(&wscanf, "wscanf");
        symbol(&vwscanf, "vwscanf");
        symbol(&fwscanf, "fwscanf");
        symbol(&vfwscanf, "vfwscanf");
        symbol(&swscanf, "swscanf");
        symbol(&localOptions, "__local_stdio_scanf_options");
    }
}

/// `va_list` as a value: Windows has a plain address on every processor.
inline fn arguments(ap: *const VaList) Arguments {
    return @ptrCast(@alignCast(if (@typeInfo(VaList) == .@"struct") ap.__ap else ap.*));
}

extern "c" fn __acrt_iob_func(c_uint) *FILE;

fn standardInput() *FILE {
    return __acrt_iob_func(0);
}

// ---------------------------------------------------------------------------------------- GNU rules

fn scan(comptime Char: type, input: ?sformat.Input(Char), format: ?[*:0]const Char, args: Arguments) c_int {
    if (input == null or format == null) {
        std.c._errno().* = @backingInt(std.c.E.INVAL);
        return -1;
    }
    return sformat.scan(Char, input.?, format.?, args);
}

fn scanStream(comptime Char: type, stream: ?*FILE, format: ?[*:0]const Char, args: Arguments) c_int {
    return scan(Char, if (stream) |s| .{ .stream = s } else null, format, args);
}

fn scanText(comptime Char: type, text: ?[*:0]const Char, format: ?[*:0]const Char, args: Arguments) c_int {
    return scan(Char, if (text) |t| .{ .text = t } else null, format, args);
}

fn mingwScanf(format: ?[*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return scanStream(u8, standardInput(), format, arguments(&ap));
}

fn mingwVscanf(format: ?[*:0]const u8, args: Arguments) callconv(.c) c_int {
    return scanStream(u8, standardInput(), format, args);
}

fn mingwFscanf(stream: ?*FILE, format: ?[*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return scanStream(u8, stream, format, arguments(&ap));
}

fn mingwVfscanf(stream: ?*FILE, format: ?[*:0]const u8, args: Arguments) callconv(.c) c_int {
    return scanStream(u8, stream, format, args);
}

fn mingwSscanf(text: ?[*:0]const u8, format: ?[*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return scanText(u8, text, format, arguments(&ap));
}

fn mingwVsscanf(text: ?[*:0]const u8, format: ?[*:0]const u8, args: Arguments) callconv(.c) c_int {
    return scanText(u8, text, format, args);
}

fn mingwWscanf(format: ?[*:0]const u16, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return scanStream(u16, standardInput(), format, arguments(&ap));
}

fn mingwVwscanf(format: ?[*:0]const u16, args: Arguments) callconv(.c) c_int {
    return scanStream(u16, standardInput(), format, args);
}

fn mingwFwscanf(stream: ?*FILE, format: ?[*:0]const u16, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return scanStream(u16, stream, format, arguments(&ap));
}

fn mingwVfwscanf(stream: ?*FILE, format: ?[*:0]const u16, args: Arguments) callconv(.c) c_int {
    return scanStream(u16, stream, format, args);
}

fn mingwSwscanf(text: ?[*:0]const u16, format: ?[*:0]const u16, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return scanText(u16, text, format, arguments(&ap));
}

fn mingwVswscanf(text: ?[*:0]const u16, format: ?[*:0]const u16, args: Arguments) callconv(.c) c_int {
    return scanText(u16, text, format, args);
}

// ---------------------------------------------------------------------------------- Microsoft's rules

const Locale = ?*anyopaque;

extern "c" fn __stdio_common_vfscanf(u64, ?*FILE, ?[*:0]const u8, Locale, Arguments) c_int;
extern "c" fn __stdio_common_vsscanf(u64, ?[*]const u8, usize, ?[*:0]const u8, Locale, Arguments) c_int;
extern "c" fn __stdio_common_vfwscanf(u64, ?*FILE, ?[*:0]const u16, Locale, Arguments) c_int;
extern "c" fn __stdio_common_vswscanf(u64, ?[*]const u16, usize, ?[*:0]const u16, Locale, Arguments) c_int;

/// _CRT_INTERNAL_SCANF_LEGACY_WIDE_SPECIFIERS: in the wide functions `%s` is a wide string.
var local_options: u64 = 2;

/// A program may change the options through this.
fn localOptions() callconv(.c) *u64 {
    return &local_options;
}

const unlimited = std.math.maxInt(usize);

fn scanf(format: ?[*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return vfscanf(standardInput(), format, arguments(&ap));
}

fn vscanf(format: ?[*:0]const u8, args: Arguments) callconv(.c) c_int {
    return vfscanf(standardInput(), format, args);
}

fn fscanf(stream: ?*FILE, format: ?[*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return vfscanf(stream, format, arguments(&ap));
}

fn vfscanf(stream: ?*FILE, format: ?[*:0]const u8, args: Arguments) callconv(.c) c_int {
    return __stdio_common_vfscanf(local_options, stream, format, null, args);
}

fn sscanf(text: ?[*:0]const u8, format: ?[*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return vsscanf(text, format, arguments(&ap));
}

fn vsscanf(text: ?[*:0]const u8, format: ?[*:0]const u8, args: Arguments) callconv(.c) c_int {
    return __stdio_common_vsscanf(local_options, text, unlimited, format, null, args);
}

fn snscanf(text: ?[*]const u8, len: usize, format: ?[*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return __stdio_common_vsscanf(local_options, text, len, format, null, arguments(&ap));
}

fn wscanf(format: ?[*:0]const u16, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return vfwscanf(standardInput(), format, arguments(&ap));
}

fn vwscanf(format: ?[*:0]const u16, args: Arguments) callconv(.c) c_int {
    return vfwscanf(standardInput(), format, args);
}

fn fwscanf(stream: ?*FILE, format: ?[*:0]const u16, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return vfwscanf(stream, format, arguments(&ap));
}

fn vfwscanf(stream: ?*FILE, format: ?[*:0]const u16, args: Arguments) callconv(.c) c_int {
    return __stdio_common_vfwscanf(local_options, stream, format, null, args);
}

fn swscanf(text: ?[*:0]const u16, format: ?[*:0]const u16, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return __stdio_common_vswscanf(local_options, text, unlimited, format, null, arguments(&ap));
}

// ------------------------------------------------------------------------------------------ Tests

test "variable arguments" {
    if (!builtin.target.isMinGW() or !builtin.link_libc) return error.SkipZigTest;
    var number: c_int = 0;
    var real: f64 = 0;
    var word: [8]u8 = undefined;
    for ([_]@TypeOf(&mingwSscanf){ &mingwSscanf, &sscanf }) |function| {
        number = 0;
        real = 0;
        try std.testing.expectEqual(3, function("-7 2.5 end", "%d %lf %7s", &number, &real, &word));
        try std.testing.expectEqual(-7, number);
        try std.testing.expectEqual(2.5, real);
        try std.testing.expectEqualStrings("end", std.mem.sliceTo(&word, 0));
    }
    try std.testing.expectEqual(1, snscanf("12345", 2, "%d", &number));
    try std.testing.expectEqual(12, number);
}
