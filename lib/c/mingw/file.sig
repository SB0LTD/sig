//! What mingw adds to the C runtime's file functions: the helpers that its headers call around `stat` and
//! `fstat`, `truncate` and `ftruncate64`; and its names for the conversions of 64-bit integers.

const builtin = @import("builtin");
const std = @import("std");
const symbol = @import("../../c.sig").symbol;
const HANDLE = std.os.windows.HANDLE;

comptime {
    if (builtin.target.isMinGW() and (builtin.link_libc or !builtin.is_test)) {
        symbol(&__mingw_fix_stat_path, "__mingw_fix_stat_path");
        symbol(&__mingw_fix_wstat_path, "__mingw_fix_wstat_path");
        symbol(&__mingw_fix_stat_finish, "__mingw_fix_stat_finish");
        symbol(&__mingw_fix_fstat_finish, "__mingw_fix_fstat_finish");
        symbol(&__mingw_fix_stat_fallback_fd, "__mingw_fix_stat_fallback_fd");
        symbol(&__mingw_fix_wstat_fallback_fd, "__mingw_fix_wstat_fallback_fd");

        symbol(&truncate, "truncate");
        symbol(&truncate64, "truncate64");
        symbol(&ftruncate64, "ftruncate64");
        symbol(&__mingw_ftruncate64, "__mingw_ftruncate64");

        symbol(&lltoa, "lltoa");
        symbol(&lltow, "lltow");
        symbol(&ulltoa, "ulltoa");
        symbol(&ulltow, "ulltow");
        symbol(&wtoll, "wtoll");
    }
}

const off64_t = i64;

fn getErrno() c_int {
    return std.c._errno().*;
}

fn restoreErrno(code: c_int) void {
    std.c._errno().* = code;
}

fn fail(comptime code: std.c.E) c_int {
    std.c._errno().* = @backingInt(code);
    return -1;
}

// ------------------------------------------------------------------------------------------- stat

const S_IFMT = 0xf000;
const S_IFREG = 0x8000;
const S_IFDIR = 0x4000;

const BY_HANDLE_FILE_INFORMATION = extern struct {
    attributes: u32,
    /// Times, volume, size, links and index.
    others: [12]u32,
};

const FILE_ATTRIBUTE_DIRECTORY = 0x10;
const FILE_READ_ATTRIBUTES = 0x80;
const FILE_SHARE_VALID_FLAGS = 7;
const OPEN_EXISTING = 3;
const FILE_FLAG_BACKUP_SEMANTICS = 0x02000000;
const FILE_TYPE_DISK = 1;

extern "kernel32" fn GetFileInformationByHandle(HANDLE, *BY_HANDLE_FILE_INFORMATION) callconv(.winapi) c_int;
extern "kernel32" fn GetFileType(HANDLE) callconv(.winapi) u32;
extern "kernel32" fn CreateFileA([*:0]const u8, u32, u32, ?*anyopaque, u32, u32, ?HANDLE) callconv(.winapi) ?HANDLE;
extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*anyopaque, u32, u32, ?HANDLE) callconv(.winapi) ?HANDLE;
extern "kernel32" fn CloseHandle(HANDLE) callconv(.winapi) c_int;
extern "kernel32" fn SetFilePointerEx(HANDLE, i64, ?*i64, u32) callconv(.winapi) c_int;
extern "kernel32" fn SetEndOfFile(HANDLE) callconv(.winapi) c_int;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;

extern "c" fn _get_osfhandle(c_int) isize;
extern "c" fn _open_osfhandle(isize, c_int) c_int;
extern "c" fn _open([*:0]const u8, c_int, ...) c_int;
extern "c" fn _close(c_int) c_int;
extern "c" fn _telli64(c_int) i64;
extern "c" fn _lseeki64(c_int, i64, c_int) i64;
extern "c" fn _chsize_s(c_int, i64) c_int;

extern "c" fn __mingw_filename_cp() c_uint;
extern "c" fn __mingw_isleadbyte_cp(c_int, c_uint) c_int;

/// The handle of a descriptor; `_get_osfhandle` gives -1, or -2 for a standard stream without a file.
fn handleOf(fd: c_int) ?HANDLE {
    const handle = _get_osfhandle(fd);
    return if (handle == -1 or handle == -2 or handle == 0) null else @ptrFromInt(@as(usize, @bitCast(handle)));
}

fn isSeparator(char: u16) bool {
    return char == '/' or char == '\\';
}

fn charLen(comptime Char: type, rest: [*:0]const Char, code_page: c_uint) usize {
    if (Char == u16) return 1;
    return if (__mingw_isleadbyte_cp(rest[0], code_page) != 0 and rest[1] != 0) 2 else 1;
}

/// `_stat` fails for directories with a separator at the end. The result is the path, a copy without the
/// separator in new memory, or null if there is no memory. Roots keep theirs: `X:\` and `\\server\share\`.
fn fixPath(comptime Char: type, maybe_path: ?[*:0]const Char) ?[*:0]Char {
    const path = maybe_path orelse return null;
    const same: [*:0]Char = @constCast(path);
    const len = std.mem.len(path);
    if (len <= 1 or (len <= 3 and path[1] == ':')) return same;

    // In the code pages with two bytes for a character, the second one can be a backslash.
    const code_page: c_uint = if (Char == u8) __mingw_filename_cp() else 0;

    var i: usize = 0;
    if (isSeparator(path[0]) and isSeparator(path[1])) {
        i = 2;
        // The server, and the share.
        for (0..2) |_| {
            while (path[i] != 0 and !isSeparator(path[i])) i += charLen(Char, path + i, code_page);
            if (path[i] != 0) i += 1;
            if (path[i] == 0) return same;
        }
    }
    if (!isSeparator(path[len - 1])) return same;
    // To the start of the last character.
    while (i + 1 < len) i += charLen(Char, path + i, code_page);
    if (i == len) return same;

    const copy: [*]Char = @ptrCast(@alignCast(std.c.malloc(len * @sizeOf(Char)) orelse return null));
    @memcpy(copy[0 .. len - 1], path[0 .. len - 1]);
    copy[len - 1] = 0;
    return copy[0 .. len - 1 :0].ptr;
}

fn __mingw_fix_stat_path(path: ?[*:0]const u8) callconv(.c) ?[*:0]u8 {
    return fixPath(u8, path);
}

fn __mingw_fix_wstat_path(path: ?[*:0]const u16) callconv(.c) ?[*:0]u16 {
    return fixPath(u16, path);
}

/// Frees the copy that `fixPath` made. Only a directory may have had a separator at the end.
fn __mingw_fix_stat_finish(ret: c_int, original: ?*const anyopaque, used: ?*anyopaque, mode: c_ushort) callconv(.c) c_int {
    if (original == @as(?*const anyopaque, used)) return ret;
    const code = getErrno();
    std.c.free(used);
    restoreErrno(code);
    if (ret == 0 and (mode & S_IFMT) != S_IFDIR) return fail(.NOTDIR);
    return ret;
}

/// The C runtime calls a directory a regular file.
fn __mingw_fix_fstat_finish(ret: c_int, fd: c_int, mode: *c_ushort) callconv(.c) c_int {
    if (ret != 0 or (mode.* & S_IFMT) != S_IFREG) return ret;
    const handle = handleOf(fd) orelse return ret;
    var info: BY_HANDLE_FILE_INFORMATION = undefined;
    if (GetFileInformationByHandle(handle, &info) != 0 and (info.attributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
        mode.* = (mode.* & ~@as(c_ushort, S_IFMT)) | S_IFDIR;
    }
    return ret;
}

/// The C runtime's `stat` does not find names with `?` and `*`, such as `\\?\C:\file`, and calls pipes and
/// devices regular files. For those, a descriptor that the caller gives to `fstat`, else -1.
fn fallback(comptime Char: type, ret: c_int, path: [*:0]const Char, mode: c_ushort) c_int {
    const is_refused = ret < 0 and getErrno() == @backingInt(std.c.E.NOENT) and
        std.mem.findAny(Char, std.mem.span(path), &.{ '?', '*' }) != null;
    if (!is_refused and !(ret == 0 and (mode & S_IFMT) == S_IFREG)) return -1;

    const create = if (Char == u8) CreateFileA else CreateFileW;
    const handle = create(
        path,
        FILE_READ_ATTRIBUTES,
        FILE_SHARE_VALID_FLAGS,
        null,
        OPEN_EXISTING,
        FILE_FLAG_BACKUP_SEMANTICS,
        null,
    ) orelse return -1;
    if (handle == std.os.windows.INVALID_HANDLE_VALUE) return -1;

    var fd: c_int = -1;
    if (ret < 0 or GetFileType(handle) != FILE_TYPE_DISK) {
        const code = getErrno();
        fd = _open_osfhandle(@bitCast(@intFromPtr(handle)), 0);
        restoreErrno(code);
    }
    if (fd < 0) _ = CloseHandle(handle);
    return fd;
}

fn __mingw_fix_stat_fallback_fd(ret: c_int, path: [*:0]const u8, mode: c_ushort) callconv(.c) c_int {
    return fallback(u8, ret, path, mode);
}

fn __mingw_fix_wstat_fallback_fd(ret: c_int, path: [*:0]const u16, mode: c_ushort) callconv(.c) c_int {
    return fallback(u16, ret, path, mode);
}

// --------------------------------------------------------------------------------------- truncate

fn ftruncate64(fd: c_int, len: off64_t) callconv(.c) c_int {
    // `_chsize_s` would call the handler for invalid parameters.
    if (fd < 0) return fail(.BADF);
    if (len < 0) return fail(.INVAL);
    const code = _chsize_s(fd, len);
    if (code == 0) return 0;
    restoreErrno(code);
    return -1;
}

fn truncate64(path: [*:0]const u8, len: off64_t) callconv(.c) c_int {
    const binary = 0x8000;
    const read_write = 2;
    const fd = _open(path, binary | read_write);
    if (fd == -1) return -1;
    const ret = ftruncate64(fd, len);
    const code = getErrno();
    _ = _close(fd);
    restoreErrno(code);
    return ret;
}

fn truncate(path: [*:0]const u8, len: c_long) callconv(.c) c_int {
    return truncate64(path, len);
}

/// The older way: through the handle, and the new part is not written with zeros by the C runtime.
fn __mingw_ftruncate64(fd: c_int, len: off64_t) callconv(.c) c_int {
    const negative_seek = 131;
    if (len < 0 or fd == -1) return fail(.INVAL);
    const handle = handleOf(fd) orelse return fail(.BADF);
    if (GetFileType(handle) != FILE_TYPE_DISK) return fail(.BADF);
    const position = _telli64(fd);
    if (position == -1) return fail(.INVAL);
    if (SetFilePointerEx(handle, len, null, 0) == 0) {
        return if (GetLastError() == negative_seek) fail(.FBIG) else fail(.INVAL);
    }
    if (SetEndOfFile(handle) == 0) return fail(.INVAL);
    if (_lseeki64(fd, position, 0) == -1) return fail(.INVAL);
    return 0;
}

// --------------------------------------------------------------------------------------- Integers

extern "c" fn _i64toa(i64, [*]u8, c_int) [*]u8;
extern "c" fn _i64tow(i64, [*]u16, c_int) [*]u16;
extern "c" fn _ui64toa(u64, [*]u8, c_int) [*]u8;
extern "c" fn _ui64tow(u64, [*]u16, c_int) [*]u16;
extern "c" fn _wtoi64([*:0]const u16) i64;

fn lltoa(number: c_longlong, buffer: [*]u8, base: c_int) callconv(.c) [*]u8 {
    return _i64toa(number, buffer, base);
}

fn lltow(number: c_longlong, buffer: [*]u16, base: c_int) callconv(.c) [*]u16 {
    return _i64tow(number, buffer, base);
}

fn ulltoa(number: c_ulonglong, buffer: [*]u8, base: c_int) callconv(.c) [*]u8 {
    return _ui64toa(number, buffer, base);
}

fn ulltow(number: c_ulonglong, buffer: [*]u16, base: c_int) callconv(.c) [*]u16 {
    return _ui64tow(number, buffer, base);
}

fn wtoll(text: [*:0]const u16) callconv(.c) c_longlong {
    return _wtoi64(text);
}

// ------------------------------------------------------------------------------------------ Tests

test fixPath {
    if (!builtin.target.isMinGW() or !builtin.link_libc) return error.SkipZigTest;
    for ([_]struct { [*:0]const u8, []const u8 }{
        .{ "", "" },
        .{ "/", "/" },
        .{ "C:\\", "C:\\" },
        .{ "C:\\dir", "C:\\dir" },
        .{ "C:\\dir\\", "C:\\dir" },
        .{ "dir/", "dir" },
        .{ "//server/", "//server/" },
        .{ "//server/share/", "//server/share/" },
        .{ "//server/share/dir/", "//server/share/dir" },
    }) |case| {
        const fixed = fixPath(u8, case[0]).?;
        try std.testing.expectEqualStrings(case[1], std.mem.span(fixed));
        if (@intFromPtr(fixed) != @intFromPtr(case[0])) std.c.free(@ptrCast(fixed));
    }
    const wide = fixPath(u16, &[_:0]u16{ 'a', 'b', '\\' }).?;
    defer std.c.free(@ptrCast(wide));
    try std.testing.expectEqualSlices(u16, &.{ 'a', 'b' }, std.mem.span(wide));
}
