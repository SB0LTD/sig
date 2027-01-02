//! What musl's `locale_impl.h` gives to functions that depend on the locale. Other parts of the C
//! library may import this file.

const std = @import("std");
const internal = @import("../internal.sig");
const sys = @import("../sys/call.sig");

pub const name_max = internal.LOCALE_NAME_MAX;

/// `struct __locale_map`
pub const LocaleMap = internal.struct___locale_map;
/// `struct __locale_struct`. A category of `null` is the "C" locale.
pub const Locale = internal.struct___locale_struct;
/// `locale_t`, for functions that also take `LC_GLOBAL_LOCALE`, whose address has all bits set.
pub const Handle = ?*align(1) Locale;
pub const global_locale: Handle = @ptrFromInt(std.math.maxInt(usize));

/// `LC_*`, as indices of `Locale.cat`.
pub const LC = struct {
    pub const CTYPE = 0;
    pub const NUMERIC = 1;
    pub const TIME = 2;
    pub const COLLATE = 3;
    pub const MONETARY = 4;
    pub const MESSAGES = 5;
    /// Also the number of categories.
    pub const ALL = 6;
};

const empty_mo = [5]u32{ 0x950412de, 0, std.math.maxInt(u32), std.math.maxInt(u32), std.math.maxInt(u32) };

fn padName(comptime name: []const u8) [name_max + 1]u8 {
    var padded: [name_max + 1]u8 = @splat(0);
    @memcpy(padded[0..name.len], name);
    return padded;
}

/// `__c_dot_utf8`
pub const c_dot_utf8: LocaleMap = .{
    .map = &empty_mo,
    .map_size = @sizeOf(@TypeOf(empty_mo)),
    .name = padName("C.UTF-8"),
    .next = null,
};

/// `C_LOCALE`. Nothing writes to it, although a `locale_t` is not `const`.
pub const c_locale: Locale = .{};

/// `UTF8_LOCALE`
pub const utf8_locale: Locale = .{ .cat = .{ &c_dot_utf8, null, null, null, null, null } };

/// `CURRENT_LOCALE`
pub const currentLocale = internal.currentLocale;

/// `CURRENT_UTF8`
pub inline fn currentUtf8() bool {
    return currentLocale().cat[LC.CTYPE] != null;
}

/// `MB_CUR_MAX`
pub inline fn mbCurMax() usize {
    return if (currentUtf8()) 4 else 1;
}

/// Maps a file, which is no longer open then. The caller owns the memory.
pub fn mapFile(path: [*:0]const u8) ?[]align(4) const u8 {
    const flags = sys.O.RDONLY | sys.O.CLOEXEC | sys.O.NONBLOCK | sys.O.LARGEFILE;
    const fd: c_int = @truncate(sys.call(.openat, .{ sys.AT.FDCWD, path, flags }));
    if (fd < 0) return null;
    defer _ = sys.call(.close, .{fd});

    const seek_end = 2;
    var size: i64 = 0;
    if (comptime sys.split and sys.has("llseek")) {
        if (sys.call(.llseek, .{ fd, 0, 0, &size, seek_end }) < 0) return null;
    } else {
        size = sys.call(.lseek, .{ fd, 0, seek_end });
    }
    const len = std.math.cast(usize, size) orelse return null;
    if (len == 0) return null;

    const address = std.os.linux.mmap(null, len, .{ .READ = true }, .{ .TYPE = .SHARED }, fd, 0);
    if (address > std.math.maxInt(usize) - 4095) return null;
    return @as([*]align(4) const u8, @ptrFromInt(address))[0..len];
}

pub fn unmapFile(file: []const u8) void {
    _ = sys.call(.munmap, .{ file.ptr, file.len });
}

/// Like `symbol` of `c.sig`, but strong: musl's `fork` has weak, empty definitions of these names,
/// which must lose whatever the order of the objects.
pub inline fn strongSymbol(comptime ptr: anytype, comptime name: []const u8) void {
    @export(ptr, .{ .name = name, .linkage = .strong, .visibility = .hidden });
}
