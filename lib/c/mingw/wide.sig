//! Wide and multibyte characters for Windows: what the C standard, POSIX and mingw-w64's own headers
//! have and Microsoft's C library lacks or does differently.
//!
//! The functions of mingw-w64 that this replaces are in the public domain.

const builtin = @import("builtin");
const std = @import("std");
const symbol = @import("../../c.sig").symbol;

comptime {
    if (builtin.target.isMinGW()) {
        symbol(&_iscsym_l, "_iscsym_l");
        symbol(&_iscsymf_l, "_iscsymf_l");
        symbolAndImport(&iswctype, "iswctype");
        symbolAndImport(&towctrans, "towctrans");
        symbolAndImport(&_wcstok, "_wcstok");
        symbolAndImport(&btowc, "btowc");
        symbolAndImport(&wctob, "wctob");
        symbol(&mbsinit, "mbsinit");
        symbol(&fwide, "fwide");

        symbol(&__mingw_filename_cp, "__mingw_filename_cp");
        symbol(&__mingw_isleadbyte_cp, "__mingw_isleadbyte_cp");
        symbol(&__mingw_str_wide_utf8, "__mingw_str_wide_utf8");
        symbol(&__mingw_str_utf8_wide, "__mingw_str_utf8_wide");
        symbol(&__mingw_str_free, "__mingw_str_free");
    }
}

/// What precedes `name` in the C name of the pointer through which dllimport finds `name`. On x86
/// every C name gets one more underscore.
pub const import_prefix = if (builtin.cpu.arch == .x86) "_imp__" else "__imp_";

/// Exports a function, and the pointer to it that a header with dllimport uses.
pub inline fn symbolAndImport(comptime function: anytype, comptime name: []const u8) void {
    symbol(function, name);
    symbol(&ImportPointer(@TypeOf(function), function).pointer, import_prefix ++ name);
}

fn ImportPointer(comptime Function: type, comptime function: Function) type {
    return struct {
        var pointer: Function = function;
    };
}

const wchar_t = u16;
const wint_t = u16;
const WEOF: wint_t = 0xffff;
const EOF: c_int = -1;

/// mbstate_t
const State = extern struct { char: c_ulong = 0, byte: c_ushort = 0, state: c_ushort = 0 };

const Locale = ?*anyopaque;

extern "c" fn _isalnum_l(c: c_int, locale: Locale) c_int;
extern "c" fn _isalpha_l(c: c_int, locale: Locale) c_int;
extern "c" fn wcstok(string: ?[*:0]wchar_t, delimiters: [*:0]const wchar_t, context: ?*?[*:0]wchar_t) ?[*:0]wchar_t;
extern "c" fn mbrtowc(to: ?*wchar_t, from: ?[*]const u8, len: usize, state: *State) usize;
extern "c" fn wcrtomb(to: ?[*]u8, char: wchar_t, state: *State) usize;
extern "c" fn ___mb_cur_max_func() c_int;
extern "c" fn ___lc_codepage_func() c_uint;

extern "kernel32" fn AreFileApisANSI() callconv(.winapi) c_int;
extern "kernel32" fn IsDBCSLeadByteEx(code_page: c_uint, byte: u8) callconv(.winapi) c_int;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;
extern "kernel32" fn WideCharToMultiByte(
    code_page: c_uint,
    flags: u32,
    from: [*]const wchar_t,
    from_len: c_int,
    to: ?[*]u8,
    to_len: c_int,
    default: ?*const u8,
    used_default: ?*c_int,
) callconv(.winapi) c_int;
extern "kernel32" fn MultiByteToWideChar(
    code_page: c_uint,
    flags: u32,
    from: [*]const u8,
    from_len: c_int,
    to: ?[*]wchar_t,
    to_len: c_int,
) callconv(.winapi) c_int;

const CP_ACP = 0;
const CP_OEMCP = 1;
const CP_UTF8 = 65001;

fn _iscsym_l(c: wint_t, locale: Locale) callconv(.c) c_int {
    return @intFromBool(_isalnum_l(c, locale) != 0 or c == '_');
}

fn _iscsymf_l(c: wint_t, locale: Locale) callconv(.c) c_int {
    return @intFromBool(_isalpha_l(c, locale) != 0 or c == '_');
}

/// Windows' function of that name, which its import library renames.
fn Renamed(comptime Function: type, comptime name: []const u8) type {
    return struct {
        const pointer = @extern(*const Function, .{ .name = import_prefix ++ "__msvcrt_" ++ name });
    };
}

/// Windows says 0 for a tab with the class "blank".
fn iswctype(c: wint_t, class: c_ushort) callconv(.c) c_int {
    const blank = 0x40;
    // The class "print" also has the bit `blank`, but a tab is not printable.
    if (c == '\t' and class & blank != 0) return if (class == blank) blank else 0;
    return Renamed(*const fn (wint_t, c_ushort) callconv(.c) c_int, "iswctype").pointer.*(c, class);
}

/// Windows' own does not leave `c` alone for the mapping 0, as POSIX wants.
fn towctrans(c: wint_t, mapping: wchar_t) callconv(.c) wint_t {
    if (mapping == 0) return c;
    return Renamed(*const fn (wint_t, wchar_t) callconv(.c) wint_t, "towctrans").pointer.*(c, mapping);
}

/// The `wcstok` of before C99, without a context.
fn _wcstok(noalias string: ?[*:0]wchar_t, noalias delimiters: [*:0]const wchar_t) callconv(.c) ?[*:0]wchar_t {
    return wcstok(string, delimiters, null);
}

fn btowc(c: c_int) callconv(.c) wint_t {
    if (c == EOF) return WEOF;
    // The zeros keep a lead byte from being an incomplete character.
    const string = [5]u8{ @truncate(@as(c_uint, @bitCast(c))), 0, 0, 0, 0 };
    var wide: wchar_t = WEOF;
    var state: State = .{};
    if (mbrtowc(&wide, &string, @intCast(___mb_cur_max_func()), &state) == std.math.maxInt(usize)) return WEOF;
    return wide;
}

fn wctob(c: wint_t) callconv(.c) c_int {
    if ((c >= 0xd800 and c <= 0xdfff) or c == WEOF) return EOF;
    var bytes: [5]u8 = undefined;
    var state: State = .{};
    if (wcrtomb(&bytes, c, &state) > 1) return EOF;
    return bytes[0];
}

fn mbsinit(state: ?*const State) callconv(.c) c_int {
    return @intFromBool(if (state) |s| s.char == 0 else true);
}

/// Streams have no orientation on Windows: this agrees to everything.
fn fwide(file: *anyopaque, mode: c_int) callconv(.c) c_int {
    _ = file;
    return mode;
}

/// The code page of the file names that `fopen` and the like take.
pub fn __mingw_filename_cp() callconv(.c) c_uint {
    if (___lc_codepage_func() == CP_UTF8) return CP_UTF8;
    return if (AreFileApisANSI() != 0) CP_ACP else CP_OEMCP;
}

pub fn __mingw_isleadbyte_cp(c: c_int, code_page: c_uint) callconv(.c) c_int {
    return IsDBCSLeadByteEx(code_page, @truncate(@as(c_uint, @bitCast(c))));
}

/// Both return the number of units that they wrote, with the zero at the end, or 0. `result` is from
/// malloc; `size` is its length in bytes.
fn __mingw_str_wide_utf8(string: [*:0]const wchar_t, result: *?[*]u8, size: ?*usize) callconv(.c) c_int {
    return convert(u8, string, result, size);
}

fn __mingw_str_utf8_wide(string: [*:0]const u8, result: *?[*]wchar_t, size: ?*usize) callconv(.c) c_int {
    return convert(wchar_t, string, result, size);
}

fn __mingw_str_free(pointer: ?*anyopaque) callconv(.c) void {
    std.c.free(pointer);
}

fn convert(comptime To: type, string: anytype, result: *?[*]To, size: ?*usize) c_int {
    result.* = null;
    if (size) |s| s.* = 0;

    const len = convertInto(To, string, null, 0);
    if (len <= 0) {
        const code = GetLastError();
        if (len < 0 or code != 0) {
            const invalid_parameter = 87;
            const invalid_flags = 1004;
            // These mean that Windows does not know UTF-8.
            return fail(if (code == invalid_parameter or code == invalid_flags) .NOSYS else .INVAL);
        }
    }
    const units: usize = @intCast(len);
    const buffer: [*]To = @ptrCast(@alignCast(std.c.calloc(units + 1, @sizeOf(To)) orelse return 0));
    var written: c_int = 0;
    if (len != 0) {
        written = convertInto(To, string, buffer, len);
        if (written < 0 or (written == 0 and GetLastError() != 0)) {
            std.c.free(buffer);
            return fail(.INVAL);
        }
    }
    buffer[units] = 0;
    result.* = buffer;
    if (size) |s| s.* = units * @sizeOf(To);
    return written;
}

fn convertInto(comptime To: type, string: anytype, buffer: ?[*]To, len: c_int) c_int {
    const invalid_chars = 8;
    return if (To == u8)
        WideCharToMultiByte(CP_UTF8, 0, string, -1, buffer, len, null, null)
    else
        MultiByteToWideChar(CP_UTF8, invalid_chars, string, -1, buffer, len);
}

fn fail(code: std.c.E) c_int {
    std.c._errno().* = @backingInt(code);
    return 0;
}
