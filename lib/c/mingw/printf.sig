//! The printf functions of mingw-w64.
//!
//! There are two families. The ones with their usual names hand the work to ucrtbase.dll, which exports only
//! a few functions that take options. The `__mingw_` ones, which programs get with __USE_MINGW_ANSI_STDIO,
//! format here, in `pformat.sig`.

const builtin = @import("builtin");
const std = @import("std");
const symbol = @import("../../c.sig").symbol;
const pformat = @import("pformat.sig");

comptime {
    if (builtin.target.isMinGW() and (builtin.link_libc or !builtin.is_test)) {
        symbol(&printf, "printf");
        symbol(&fprintf, "fprintf");
        symbol(&sprintf, "sprintf");
        symbol(&snprintf, "snprintf");
        symbol(&snprintf, "__ms_snprintf");
        symbol(&vprintf, "vprintf");
        symbol(&vfprintf, "vfprintf");
        symbol(&vsprintf, "vsprintf");
        symbol(&vsnprintf, "vsnprintf");
        symbol(&vsnprintf, "__ms_vsnprintf");
        symbol(&asprintf, "asprintf");
        symbol(&vasprintf, "vasprintf");

        symbol(&wprintf, "wprintf");
        symbol(&fwprintf, "fwprintf");
        symbol(&fwprintf, "__ms_fwprintf");
        symbol(&swprintf, "swprintf");
        symbol(&snwprintf, "snwprintf");
        symbol(&snwprintf, "__ms_snwprintf");
        symbol(&vwprintf, "vwprintf");
        symbol(&vfwprintf, "vfwprintf");
        symbol(&vswprintf, "vswprintf");
        symbol(&vsnwprintf, "vsnwprintf");
        symbol(&vsnwprintf, "__ms_vsnwprintf");

        symbol(&_scprintf, "_scprintf");
        symbol(&_vscprintf, "_vscprintf");
        symbol(&_snprintf, "_snprintf");
        symbol(&_vsnprintf, "_vsnprintf");
        symbol(&_scwprintf, "_scwprintf");
        symbol(&_vscwprintf, "_vscwprintf");
        symbol(&_snwprintf, "_snwprintf");
        symbol(&_vsnwprintf, "_vsnwprintf");
        symbol(&_swprintf, "_swprintf");
        symbol(&_vswprintf, "_vswprintf");
        symbol(&localPrintfOptions, "__local_stdio_printf_options");

        // For callers that take them for functions of a DLL.
        const imp = if (builtin.cpu.arch == .x86) "_imp__" else "__imp_";
        symbol(&imported.vscprintf, imp ++ "_vscprintf");
        symbol(&imported.scwprintf, imp ++ "_scwprintf");
        symbol(&imported.vscwprintf, imp ++ "_vscwprintf");
        symbol(&imported.snwprintf, imp ++ "_snwprintf");
        symbol(&imported.vsnwprintf, imp ++ "_vsnwprintf");
        symbol(&imported.swprintf, imp ++ "_swprintf");
        symbol(&imported.vswprintf, imp ++ "_vswprintf");

        symbol(&mingw_printf, "__mingw_printf");
        symbol(&mingw_fprintf, "__mingw_fprintf");
        symbol(&mingw_sprintf, "__mingw_sprintf");
        symbol(&mingw_snprintf, "__mingw_snprintf");
        symbol(&mingw_asprintf, "__mingw_asprintf");
        symbol(&mingw_vprintf, "__mingw_vprintf");
        symbol(&mingw_vfprintf, "__mingw_vfprintf");
        symbol(&mingw_vsprintf, "__mingw_vsprintf");
        symbol(&mingw_vsnprintf, "__mingw_vsnprintf");
        symbol(&mingw_vasprintf, "__mingw_vasprintf");

        symbol(&mingw_wprintf, "__mingw_wprintf");
        symbol(&mingw_fwprintf, "__mingw_fwprintf");
        symbol(&mingw_swprintf, "__mingw_swprintf");
        symbol(&mingw_snwprintf, "__mingw_snwprintf");
        symbol(&mingw_vwprintf, "__mingw_vwprintf");
        symbol(&mingw_vfwprintf, "__mingw_vfwprintf");
        symbol(&mingw_vswprintf, "__mingw_vswprintf");
        symbol(&mingw_vsnwprintf, "__mingw_vsnwprintf");
    }
}

const FILE = opaque {};

const VaList = std.lang.VaList;

/// `va_list` as a parameter of a C function: on Windows one pointer. It may be null if the format takes no
/// arguments.
const VaParam = ?[*]const u8;

inline fn asParam(ap: *const VaList) VaParam {
    return @ptrCast(if (@typeInfo(VaList) == .@"struct") ap.__ap else ap.*);
}

extern "c" fn __acrt_iob_func(index: c_uint) *FILE;
extern "c" fn malloc(size: usize) ?*anyopaque;

fn standardOutput() *FILE {
    return __acrt_iob_func(1);
}

// -------------------------------------------------------------------------- With the C runtime's core

/// The bits of `options`.
const Option = struct {
    /// `_snprintf`: no terminator if the text fills the memory, and -1 if it needs more.
    const legacy_termination: u64 = 1;
    /// C's `snprintf`: always a terminator, and the whole length as the result.
    const standard_snprintf: u64 = 2;
    /// `%s` in a wide format is a wide string.
    const legacy_wide_specifiers: u64 = 4;
    /// Round as the rounding mode says, and exact ties to even.
    const standard_rounding: u64 = 0x20;
};

extern "c" fn __stdio_common_vfprintf(options: u64, file: ?*FILE, format: [*:0]const u8, locale: ?*anyopaque, ap: VaParam) c_int;
extern "c" fn __stdio_common_vfwprintf(options: u64, file: ?*FILE, format: [*:0]const u16, locale: ?*anyopaque, ap: VaParam) c_int;
extern "c" fn __stdio_common_vsprintf(options: u64, out: ?[*]u8, size: usize, format: [*:0]const u8, locale: ?*anyopaque, ap: VaParam) c_int;
extern "c" fn __stdio_common_vswprintf(options: u64, out: ?[*]u16, size: usize, format: [*:0]const u16, locale: ?*anyopaque, ap: VaParam) c_int;

/// A program may change them through `__local_stdio_printf_options`.
var local_options: u64 = Option.legacy_wide_specifiers | Option.standard_rounding;

fn localPrintfOptions() callconv(.c) *u64 {
    return &local_options;
}

const unlimited = std.math.maxInt(usize);

fn toMemory(extra: u64, out: ?[*]u8, size: usize, format: [*:0]const u8, ap: VaParam) c_int {
    return __stdio_common_vsprintf(local_options | extra, out, size, format, null, ap);
}

fn toWideMemory(extra: u64, out: ?[*]u16, size: usize, format: [*:0]const u16, ap: VaParam) c_int {
    return __stdio_common_vswprintf(local_options | extra, out, size, format, null, ap);
}

fn vfprintf(file: ?*FILE, format: [*:0]const u8, ap: VaParam) callconv(.c) c_int {
    return __stdio_common_vfprintf(local_options, file, format, null, ap);
}

fn fprintf(file: ?*FILE, format: [*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return vfprintf(file, format, asParam(&ap));
}

fn vprintf(format: [*:0]const u8, ap: VaParam) callconv(.c) c_int {
    return vfprintf(standardOutput(), format, ap);
}

fn printf(format: [*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return vprintf(format, asParam(&ap));
}

fn vsnprintf(out: ?[*]u8, size: usize, format: [*:0]const u8, ap: VaParam) callconv(.c) c_int {
    return toMemory(Option.standard_snprintf, out, size, format, ap);
}

fn snprintf(out: ?[*]u8, size: usize, format: [*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return vsnprintf(out, size, format, asParam(&ap));
}

fn vsprintf(out: ?[*]u8, format: [*:0]const u8, ap: VaParam) callconv(.c) c_int {
    return vsnprintf(out, unlimited, format, ap);
}

fn sprintf(out: ?[*]u8, format: [*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return vsprintf(out, format, asParam(&ap));
}

fn _vscprintf(format: [*:0]const u8, ap: VaParam) callconv(.c) c_int {
    return vsnprintf(null, 0, format, ap);
}

fn _scprintf(format: [*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return _vscprintf(format, asParam(&ap));
}

fn _vsnprintf(out: ?[*]u8, size: usize, format: [*:0]const u8, ap: VaParam) callconv(.c) c_int {
    return toMemory(Option.legacy_termination, out, size, format, ap);
}

fn _snprintf(out: ?[*]u8, size: usize, format: [*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return _vsnprintf(out, size, format, asParam(&ap));
}

const Print = fn (?[*]u8, usize, [*:0]const u8, VaParam) callconv(.c) c_int;

/// Prints into memory from `malloc`. `ap` is an address, so it can be used twice.
fn toNewMemory(comptime print: Print, out: *?[*]u8, format: [*:0]const u8, ap: VaParam) c_int {
    const len = print(null, 0, format, ap);
    if (len < 0) return len;
    const size = @as(usize, @intCast(len)) + 1;
    const memory: ?[*]u8 = @ptrCast(malloc(size));
    out.* = memory;
    if (memory == null) return -1;
    _ = print(memory, size, format, ap);
    return len;
}

fn vasprintf(out: *?[*]u8, format: [*:0]const u8, ap: VaParam) callconv(.c) c_int {
    return toNewMemory(vsnprintf, out, format, ap);
}

fn asprintf(out: *?[*]u8, format: [*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return vasprintf(out, format, asParam(&ap));
}

fn vfwprintf(file: ?*FILE, format: [*:0]const u16, ap: VaParam) callconv(.c) c_int {
    return __stdio_common_vfwprintf(local_options, file, format, null, ap);
}

fn fwprintf(file: ?*FILE, format: [*:0]const u16, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return vfwprintf(file, format, asParam(&ap));
}

fn vwprintf(format: [*:0]const u16, ap: VaParam) callconv(.c) c_int {
    return vfwprintf(standardOutput(), format, ap);
}

fn wprintf(format: [*:0]const u16, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return vwprintf(format, asParam(&ap));
}

/// C's: a result that does not fit is an error.
fn vswprintf(out: ?[*]u16, size: usize, format: [*:0]const u16, ap: VaParam) callconv(.c) c_int {
    // The C runtime would return the length.
    if (out == null and size == 0) return -1;
    return @max(toWideMemory(0, out, size, format, ap), -1);
}

fn swprintf(out: ?[*]u16, size: usize, format: [*:0]const u16, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return vswprintf(out, size, format, asParam(&ap));
}

fn vsnwprintf(out: ?[*]u16, size: usize, format: [*:0]const u16, ap: VaParam) callconv(.c) c_int {
    return toWideMemory(Option.standard_snprintf, out, size, format, ap);
}

fn snwprintf(out: ?[*]u16, size: usize, format: [*:0]const u16, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return vsnwprintf(out, size, format, asParam(&ap));
}

fn _vscwprintf(format: [*:0]const u16, ap: VaParam) callconv(.c) c_int {
    return vsnwprintf(null, 0, format, ap);
}

fn _scwprintf(format: [*:0]const u16, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return _vscwprintf(format, asParam(&ap));
}

fn _vsnwprintf(out: ?[*]u16, size: usize, format: [*:0]const u16, ap: VaParam) callconv(.c) c_int {
    return toWideMemory(Option.legacy_termination, out, size, format, ap);
}

fn _snwprintf(out: ?[*]u16, size: usize, format: [*:0]const u16, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return _vsnwprintf(out, size, format, asParam(&ap));
}

/// The old `swprintf`, without a size.
fn _vswprintf(out: ?[*]u16, format: [*:0]const u16, ap: VaParam) callconv(.c) c_int {
    return toWideMemory(0, out, unlimited, format, ap);
}

fn _swprintf(out: ?[*]u16, format: [*:0]const u16, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return _vswprintf(out, format, asParam(&ap));
}

const imported = struct {
    var vscprintf: *const @TypeOf(_vscprintf) = &_vscprintf;
    var scwprintf: *const @TypeOf(_scwprintf) = &_scwprintf;
    var vscwprintf: *const @TypeOf(_vscwprintf) = &_vscwprintf;
    var snwprintf: *const @TypeOf(_snwprintf) = &_snwprintf;
    var vsnwprintf: *const @TypeOf(_vsnwprintf) = &_vsnwprintf;
    var swprintf: *const @TypeOf(_swprintf) = &_swprintf;
    var vswprintf: *const @TypeOf(_vswprintf) = &_vswprintf;
};

// --------------------------------------------------------------------------- With mingw-w64's core

/// What `pformat.Formatter` needs from ucrtbase.dll.
const Crt = struct {
    pub const File = FILE;

    /// `mbstate_t`.
    pub const EncodeState = extern struct {
        wchar: c_ulong = 0,
        byte: c_ushort = 0,
        state: c_ushort = 0,
    };

    /// The beginning of `struct lconv`.
    const Conventions = extern struct {
        decimal_point: [*:0]const u8,
        thousands_sep: [*:0]const u8,
    };

    extern "c" fn _errno() *c_int;
    extern "c" fn strerror(number: c_int) [*:0]const u8;
    extern "c" fn localeconv() *const Conventions;
    extern "c" fn mbrtowc(out: ?*u16, bytes: [*]const u8, len: usize, state: *EncodeState) usize;
    extern "c" fn wcrtomb(out: ?[*]u8, unit: u16, state: *EncodeState) usize;
    extern "c" fn fwrite(bytes: [*]const u8, size: usize, count: usize, file: *FILE) usize;
    extern "c" fn fputws(units: [*:0]const u16, file: *FILE) c_int;
    extern "c" fn fputwc(unit: u16, file: *FILE) u16;

    /// Errors only show in `ferror`.
    pub fn write(file: *FILE, text: anytype) void {
        if (@TypeOf(text[0]) == u8) {
            _ = fwrite(text.ptr, 1, text.len, file);
            return;
        }
        // The parts between characters that are 0.
        var rest: [:0]const u16 = text;
        while (true) {
            const n = std.mem.findScalar(u16, rest, 0) orelse rest.len;
            if (n != 0) _ = fputws(rest.ptr, file);
            if (n == rest.len) return;
            _ = fputwc(0, file);
            rest = rest[n + 1 ..];
        }
    }

    pub fn errorNumber() c_int {
        return _errno().*;
    }

    pub fn errorText(number: c_int) [*:0]const u8 {
        return strerror(number);
    }

    pub fn decimalPoint() u16 {
        return decode(localeconv().decimal_point[0..pformat.encoded_max])[0];
    }

    pub fn thousandsSeparator() u16 {
        return decode(localeconv().thousands_sep[0..pformat.encoded_max])[0];
    }

    /// Looks at nothing behind a 0.
    pub fn decode(bytes: []const u8) struct { u16, usize } {
        var unit: u16 = 0;
        var state: EncodeState = .{};
        const n = mbrtowc(&unit, bytes.ptr, bytes.len, &state);
        return if (n <= bytes.len) .{ unit, n } else .{ 0, 0 };
    }

    pub fn encode(buf: *[pformat.encoded_max]u8, unit: u16, state: *EncodeState) usize {
        const n = wcrtomb(buf, unit, state);
        return if (n <= buf.len) n else 0;
    }
};

extern "c" fn _lock_file(file: *FILE) void;
extern "c" fn _unlock_file(file: *FILE) void;

fn formatToFile(comptime Char: type, file: *FILE, format: [*:0]const Char, ap: VaParam) c_int {
    _lock_file(file);
    defer _unlock_file(file);
    var output: pformat.Formatter(Char, Crt) = .{ .file = file };
    var args: pformat.Arguments = .{ .at = @intFromPtr(ap) };
    return output.run(format, &args);
}

/// Cuts off what does not fit into `size` characters with the terminator, and returns the whole length.
fn formatToMemory(comptime Char: type, out: ?[*]Char, size: usize, format: [*:0]const Char, ap: VaParam) c_int {
    var output: pformat.Formatter(Char, Crt) = .{ .room = size -| 1 };
    if (size != 0) output.to = out.?;
    var args: pformat.Arguments = .{ .at = @intFromPtr(ap) };
    const len = output.run(format, &args);
    if (size != 0) output.to[@min(output.count, size - 1)] = 0;
    return len;
}

fn mingw_vfprintf(file: *FILE, format: [*:0]const u8, ap: VaParam) callconv(.c) c_int {
    return formatToFile(u8, file, format, ap);
}

fn mingw_fprintf(file: *FILE, format: [*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return mingw_vfprintf(file, format, asParam(&ap));
}

fn mingw_vprintf(format: [*:0]const u8, ap: VaParam) callconv(.c) c_int {
    return mingw_vfprintf(standardOutput(), format, ap);
}

fn mingw_printf(format: [*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return mingw_vprintf(format, asParam(&ap));
}

fn mingw_vsnprintf(out: ?[*]u8, size: usize, format: [*:0]const u8, ap: VaParam) callconv(.c) c_int {
    return formatToMemory(u8, out, size, format, ap);
}

fn mingw_snprintf(out: ?[*]u8, size: usize, format: [*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return mingw_vsnprintf(out, size, format, asParam(&ap));
}

fn mingw_vsprintf(out: ?[*]u8, format: [*:0]const u8, ap: VaParam) callconv(.c) c_int {
    return mingw_vsnprintf(out, unlimited, format, ap);
}

fn mingw_sprintf(out: ?[*]u8, format: [*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return mingw_vsprintf(out, format, asParam(&ap));
}

fn mingw_vasprintf(out: *?[*]u8, format: [*:0]const u8, ap: VaParam) callconv(.c) c_int {
    return toNewMemory(mingw_vsnprintf, out, format, ap);
}

fn mingw_asprintf(out: *?[*]u8, format: [*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return mingw_vasprintf(out, format, asParam(&ap));
}

fn mingw_vfwprintf(file: *FILE, format: [*:0]const u16, ap: VaParam) callconv(.c) c_int {
    return formatToFile(u16, file, format, ap);
}

fn mingw_fwprintf(file: *FILE, format: [*:0]const u16, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return mingw_vfwprintf(file, format, asParam(&ap));
}

fn mingw_vwprintf(format: [*:0]const u16, ap: VaParam) callconv(.c) c_int {
    return mingw_vfwprintf(standardOutput(), format, ap);
}

fn mingw_wprintf(format: [*:0]const u16, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return mingw_vwprintf(format, asParam(&ap));
}

fn mingw_vsnwprintf(out: ?[*]u16, size: usize, format: [*:0]const u16, ap: VaParam) callconv(.c) c_int {
    return formatToMemory(u16, out, size, format, ap);
}

fn mingw_snwprintf(out: ?[*]u16, size: usize, format: [*:0]const u16, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return mingw_vsnwprintf(out, size, format, asParam(&ap));
}

/// C's: a result that does not fit is an error.
fn mingw_vswprintf(out: ?[*]u16, size: usize, format: [*:0]const u16, ap: VaParam) callconv(.c) c_int {
    if (size == 0) return -1;
    const len = formatToMemory(u16, out, size, format, ap);
    return if (len >= 0 and @as(usize, @intCast(len)) >= size) -1 else len;
}

fn mingw_swprintf(out: ?[*]u16, size: usize, format: [*:0]const u16, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return mingw_vswprintf(out, size, format, asParam(&ap));
}

test {
    _ = pformat;
}
