//! What POSIX, GNU and mingw-w64's own headers have and Microsoft's C library lacks: paths, temporary
//! files, time, aligned memory and a few small things.
//!
//! The functions of mingw-w64 that this replaces are in the public domain; the idea of the aligned
//! memory is from Wu Yongwei, mingw-w64's version of it from Steven G. Johnson.

const builtin = @import("builtin");
const std = @import("std");
const symbol = @import("../../c.sig").symbol;
const wide = @import("wide.sig");

comptime {
    if (builtin.target.isMinGW()) {
        symbol(&dirname, "dirname");
        symbol(&basename, "basename");
        symbol(&__mingw_access, "__mingw_access");
        // Microsoft's own fails for X_OK.
        symbol(&__mingw_access, "access");
        symbol(&mkdtemp, "mkdtemp");
        symbol(&mkstemp, "mkstemp");

        symbol(&alarm, "alarm");
        symbol(&sleep, "sleep");
        symbol(&usleep, "usleep");
        symbol(&gettimeofday, "gettimeofday");
        symbol(&gettimeofday, "mingw_gettimeofday");
        symbol(&ftime32, "ftime32");
        symbol(&ftime64, "ftime64");
        // These are for objects that do not say how long their time_t is.
        if (@sizeOf(usize) == 8) symbol(&ftime64, "ftime") else symbol(&ftime32, "ftime");
        symbol(&tzset, "tzset");
        symbol(&tzset, "_tzset");
        symbol(&names_pointer, wide.import_prefix ++ "tzname");
        symbol(&timezone_pointer, wide.import_prefix ++ "timezone");
        symbol(&daylight_pointer, wide.import_prefix ++ "daylight");

        symbol(&__mingw_aligned_malloc, "__mingw_aligned_malloc");
        symbol(&__mingw_aligned_offset_malloc, "__mingw_aligned_offset_malloc");
        symbol(&__mingw_aligned_realloc, "__mingw_aligned_realloc");
        symbol(&__mingw_aligned_offset_realloc, "__mingw_aligned_offset_realloc");
        symbol(&__mingw_aligned_msize, "__mingw_aligned_msize");
        symbol(&__mingw_aligned_free, "__mingw_aligned_free");
        symbol(&memalignment, "memalignment");
        symbol(&memset_explicit, "memset_explicit");

        symbol(&getlogin, "getlogin");
    }
}

extern "c" fn _mkdir(path: [*:0]const u8) c_int;
extern "c" fn _sopen(path: [*:0]const u8, flags: c_int, sharing: c_int, ...) c_int;
extern "c" fn rand_s(result: *c_uint) c_int;
extern "c" fn rand() c_int;
extern "c" fn _time32(result: ?*c_long) c_long;
extern "c" fn _ftime64(result: *Time(i64)) void;
extern "c" fn _msize(pointer: *anyopaque) usize;
extern "c" fn memmove(to: [*]u8, from: [*]const u8, len: usize) [*]u8;
extern "c" fn __tzname() [*]?[*:0]u8;
extern "c" fn __timezone() *c_long;
extern "c" fn __daylight() *c_int;

extern "kernel32" fn GetFileAttributesA(path: [*:0]const u8) callconv(.winapi) u32;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;
extern "kernel32" fn Sleep(milliseconds: u32) callconv(.winapi) void;
extern "kernel32" fn GetSystemTimePreciseAsFileTime(result: *align(4) u64) callconv(.winapi) void;
extern "kernel32" fn GetTimeZoneInformation(result: *TimeZoneInformation) callconv(.winapi) u32;
extern "advapi32" fn GetUserNameA(buffer: [*]u8, len: *u32) callconv(.winapi) c_int;

fn setErrno(code: std.c.E) void {
    std.c._errno().* = @backingInt(code);
}

fn fail(code: std.c.E) c_int {
    setErrno(code);
    return -1;
}

// Paths. A path is an optional drive ("C:") or share ("\\host\share"), then components with one or
// more separators between them.
//
//   path                dirname          basename
//   "", null            .                .
//   usr\                .                usr
//   \                   \                \
//   \usr\lib            \usr             lib
//   \home\\dwc\\test    \home\\dwc       test
//   \\host\usr          \\host\usr\      \
//   \\host\usr\lib      \\host\usr\      lib
//   C:                  C:.              .
//   C:usr\              C:.              usr
//   C:\\                C:\              \
//   C:\usr\lib          C:\usr           lib

const Parts = struct {
    /// The length of the drive or share, 0 without one.
    prefix: usize = 0,
    /// The separators before the last component that is not empty.
    before_base: ?struct { begin: usize, end: usize } = null,
    /// Where the separators after all components begin.
    trailing: ?usize = null,
    len: usize = 0,
};

/// Finds separators in a path of the code page of file names, where the second byte of a character
/// can look like one.
const Scanner = struct {
    code_page: c_uint,
    in_character: bool = false,

    fn isSeparator(scanner: *Scanner, byte: u8) bool {
        if (scanner.in_character) {
            scanner.in_character = false;
            return false;
        }
        if (wide.__mingw_isleadbyte_cp(byte, scanner.code_page) != 0) {
            scanner.in_character = true;
            return false;
        }
        return isSlash(byte);
    }
};

fn isSlash(byte: u8) bool {
    return byte == '/' or byte == '\\';
}

fn split(path: [*:0]const u8) Parts {
    const code_page = wide.__mingw_filename_cp();
    var parts: Parts = .{};
    var i: usize = 0;
    if (isSlash(path[0]) and isSlash(path[1])) {
        i = 2;
        var scanner: Scanner = .{ .code_page = code_page };
        var after_separator = false;
        var components: u32 = 0;
        while (path[i] != 0) : (i += 1) {
            const separator = scanner.isSeparator(path[i]);
            if (separator and !after_separator) {
                components += 1;
                // The host and the share. What follows is absolute.
                if (components == 2) break;
            }
            after_separator = separator;
        }
        parts.prefix = i;
    } else if (std.ascii.isAlphabetic(path[0]) and path[1] == ':') {
        i = 2;
        parts.prefix = i;
    }

    var scanner: Scanner = .{ .code_page = code_page };
    var after_separator = false;
    while (path[i] != 0) : (i += 1) {
        const separator = scanner.isSeparator(path[i]);
        if (separator and !after_separator) parts.trailing = i;
        if (!separator and after_separator) {
            parts.before_base = .{ .begin = parts.trailing.?, .end = i };
            parts.trailing = null;
        }
        after_separator = separator;
    }
    parts.len = i;
    return parts;
}

/// The last result of `dirname` that did not fit in its argument.
var dirname_copy: ?[*:0]u8 = null;

fn dirname(maybe_path: ?[*:0]u8) callconv(.c) [*:0]u8 {
    const path = maybe_path orelse return @constCast(".");
    if (path[0] == 0) return @constCast(".");
    const parts = split(path);
    const rest = path + parts.prefix;
    const absolute = isSlash(path[0]) or isSlash(rest[0]);

    if (parts.before_base) |separators| {
        path[separators.begin] = 0;
        if (rest[0] != 0) return path;
    }

    // Nothing remains but the prefix.
    const top: [*:0]u8 = @constCast(if (absolute) "\\" else ".");
    if (parts.prefix == 0) return top;
    if (parts.prefix != parts.len) {
        rest[0] = top[0];
        rest[1] = 0;
        return path;
    }
    const copy: [*:0]u8 = @ptrCast(std.c.realloc(dirname_copy, parts.prefix + 2) orelse return top);
    dirname_copy = copy;
    @memcpy(copy[0..parts.prefix], path[0..parts.prefix]);
    copy[parts.prefix] = top[0];
    copy[parts.prefix + 1] = 0;
    return copy;
}

fn basename(maybe_path: ?[*:0]u8) callconv(.c) [*:0]u8 {
    const path = maybe_path orelse return @constCast(".");
    if (path[0] == 0) return @constCast(".");
    const parts = split(path);
    const rest = path + parts.prefix;
    if (!isSlash(path[0]) and rest[0] == 0) return @constCast(".");
    if (parts.trailing) |begin| path[begin] = 0;
    if (parts.before_base) |separators| return path + separators.end;
    return if (rest[0] == 0) @constCast("\\") else rest;
}

fn __mingw_access(maybe_path: ?[*:0]const u8, mode: c_int) callconv(.c) c_int {
    const write = 2;
    // R_OK, W_OK and X_OK; F_OK is 0.
    const all_modes = 7;
    const path = maybe_path orelse return fail(.INVAL);
    if (mode & ~@as(c_int, all_modes) != 0) return fail(.INVAL);

    const attributes = GetFileAttributesA(path);
    if (attributes == 0xffff_ffff) return fail(switch (GetLastError()) {
        2, 3 => .NOENT, // ERROR_FILE_NOT_FOUND, ERROR_PATH_NOT_FOUND
        5 => .ACCES, // ERROR_ACCESS_DENIED
        else => .INVAL,
    });
    const readonly = 0x1;
    const directory = 0x10;
    if (attributes & directory == 0 and attributes & readonly != 0 and mode & write != 0) return fail(.ACCES);
    return 0;
}

// Temporary files

fn mkdtemp(template: ?[*:0]u8) callconv(.c) ?[*:0]u8 {
    return if (createUnique(template, _mkdir) == 0) template else null;
}

fn mkstemp(template: ?[*:0]u8) callconv(.c) c_int {
    return createUnique(template, createFile);
}

fn createFile(path: [*:0]const u8) callconv(.c) c_int {
    const read_write_create_exclusive_binary = 0x8502;
    const deny_none = 0x40;
    const read_and_write: c_int = 0x180;
    return _sopen(path, read_write_create_exclusive_binary, deny_none, read_and_write);
}

/// Replaces all X at the end of the template, at least six, until `create` does not fail because the
/// name exists. Returns what it returned, or -1.
fn createUnique(maybe_template: ?[*:0]u8, comptime create: fn ([*:0]const u8) callconv(.c) c_int) c_int {
    const template = maybe_template orelse return fail(.INVAL);
    const len = std.mem.len(template);
    var begin = len;
    while (begin > 0 and template[begin - 1] == 'X') begin -= 1;
    if (len - begin < 6) return fail(.INVAL);

    const letters = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    // As often as OpenBSD.
    var attempts: u32 = 1 << 31;
    while (attempts > 0) : (attempts -= 1) {
        for (template[begin..len]) |*char| {
            var random: c_uint = undefined;
            if (rand_s(&random) != 0) random = @bitCast(rand() ^ @as(c_int, _time32(null)));
            char.* = letters[random % letters.len];
        }
        const result = create(template);
        if (result != -1 or std.c._errno().* != @backingInt(std.c.E.EXIST)) return result;
    }
    return -1;
}

// Time

/// There is no such signal on Windows.
fn alarm(seconds: c_uint) callconv(.c) c_uint {
    _ = seconds;
    return 0;
}

fn sleep(seconds: c_uint) callconv(.c) c_uint {
    Sleep(seconds *% 1000);
    return 0;
}

fn usleep(microseconds: c_uint) callconv(.c) c_int {
    if (microseconds != 0) Sleep(microseconds / 1000);
    return 0;
}

const TimeZoneInformation = extern struct {
    /// Minutes west of Greenwich.
    bias: i32,
    standard_name: [32]u16,
    standard_date: [8]u16,
    standard_bias: i32,
    daylight_name: [32]u16,
    daylight_date: [8]u16,
    daylight_bias: i32,
};

/// struct timezone
const Zone = extern struct { minutes_west: c_int, daylight: c_int };

/// struct timeval, whose seconds have 32 bits on Windows.
const TimeValue = extern struct { seconds: c_long, microseconds: c_long };

fn gettimeofday(noalias maybe_time: ?*TimeValue, noalias maybe_zone: ?*Zone) callconv(.c) c_int {
    if (maybe_zone) |zone| {
        const invalid = 0xffff_ffff;
        const in_daylight = 2;
        var information: TimeZoneInformation = undefined;
        const kind = GetTimeZoneInformation(&information);
        zone.* = if (kind == invalid)
            .{ .minutes_west = 0, .daylight = 0 }
        else
            .{ .minutes_west = information.bias, .daylight = @intFromBool(kind == in_daylight) };
    }
    if (maybe_time) |time| {
        // In units of 100 ns, since 1601.
        const per_second = 10_000_000;
        const at_1970 = 116_444_736_000_000_000;
        var now: u64 = undefined;
        GetSystemTimePreciseAsFileTime(&now);
        now -%= at_1970;
        time.* = .{
            .seconds = @bitCast(@as(c_ulong, @truncate(now / per_second))),
            .microseconds = @intCast((now % per_second) / 10),
        };
    }
    return 0;
}

/// struct __timeb32 and __timeb64
fn Time(comptime Seconds: type) type {
    return extern struct {
        seconds: Seconds,
        milliseconds: c_ushort,
        minutes_west: c_short,
        daylight: c_short,
    };
}

/// Fills the struct also when the time does not fit, as programs for Microsoft's `ftime` expect.
fn ftime32(result: *Time(c_long)) callconv(.c) c_int {
    var time: Time(i64) = undefined;
    _ftime64(&time);
    result.* = .{
        .seconds = @truncate(time.seconds),
        .milliseconds = time.milliseconds,
        .minutes_west = time.minutes_west,
        .daylight = time.daylight,
    };
    return if (std.math.cast(c_long, time.seconds) == null) fail(.OVERFLOW) else 0;
}

fn ftime64(result: *Time(i64)) callconv(.c) c_int {
    _ftime64(result);
    return 0;
}

// The variables tzname, timezone and daylight, which the headers find through pointers as if they were
// in a DLL. Microsoft's library has functions instead. Until `tzset` runs, the pointers lead to what
// that library starts with.

var initial_standard = "PST".*;
var initial_daylight_name = "PDT".*;
var initial_names = [2]?[*:0]u8{ &initial_standard, &initial_daylight_name };
var initial_timezone: c_long = 8 * 60 * 60;
var initial_daylight: c_int = 1;

var names_pointer: [*]?[*:0]u8 = &initial_names;
var timezone_pointer: *c_long = &initial_timezone;
var daylight_pointer: *c_int = &initial_daylight;

const windows_tzset = struct {
    const pointer = @extern(*const *const fn () callconv(.c) void, .{ .name = wide.import_prefix ++ "_tzset" });
};

fn tzset() callconv(.c) void {
    windows_tzset.pointer.*();
    names_pointer = __tzname();
    timezone_pointer = __timezone();
    daylight_pointer = __daylight();
}

// Aligned memory. The pointer from malloc stands in the last aligned word before the block.

const word = @sizeOf(usize);

const Placement = struct {
    /// The alignment less 1.
    mask: usize,
    /// What is aligned is this far into the block.
    offset: usize,
    /// How much more than the block to ask malloc for.
    extra: usize,

    /// Null if the alignment is no power of two; 0 is one here.
    fn init(alignment: usize, offset: usize) ?Placement {
        if (alignment & (alignment -% 1) != 0) return null;
        const mask = @max(alignment, word) - 1;
        const gap = (0 -% offset) & (word - 1);
        return .{ .mask = mask, .offset = offset, .extra = mask +| (gap + word) };
    }

    fn blockIn(placement: Placement, memory: usize) usize {
        return ((memory +% placement.extra +% placement.offset) & ~placement.mask) -% placement.offset;
    }

    /// Returns the block in `memory`, from malloc, after noting that.
    fn finish(placement: Placement, memory: *anyopaque) *anyopaque {
        const block: *anyopaque = @ptrFromInt(placement.blockIn(@intFromPtr(memory)));
        memoryOf(block).* = memory;
        return block;
    }
};

fn memoryOf(block: *anyopaque) **anyopaque {
    return @ptrFromInt((@intFromPtr(block) & ~@as(usize, word - 1)) - word);
}

fn __mingw_aligned_malloc(size: usize, alignment: usize) callconv(.c) ?*anyopaque {
    return __mingw_aligned_offset_malloc(size, alignment, 0);
}

fn __mingw_aligned_offset_malloc(size: usize, alignment: usize, offset: usize) callconv(.c) ?*anyopaque {
    const placement = Placement.init(alignment, offset) orelse {
        setErrno(.INVAL);
        return null;
    };
    if (size == 0) return null;
    return placement.finish(std.c.malloc(size +| placement.extra) orelse return null);
}

fn __mingw_aligned_realloc(block: ?*anyopaque, size: usize, alignment: usize) callconv(.c) ?*anyopaque {
    return __mingw_aligned_offset_realloc(block, size, alignment, 0);
}

fn __mingw_aligned_offset_realloc(
    maybe_block: ?*anyopaque,
    size: usize,
    alignment: usize,
    offset: usize,
) callconv(.c) ?*anyopaque {
    const block = maybe_block orelse return __mingw_aligned_offset_malloc(size, alignment, offset);
    const placement = Placement.init(alignment, offset) orelse {
        setErrno(.INVAL);
        return null;
    };
    if (size == 0) {
        __mingw_aligned_free(block);
        return null;
    }
    const old = memoryOf(block).*;
    // The alignment must be the same as before.
    if (@intFromPtr(block) != placement.blockIn(@intFromPtr(old))) {
        setErrno(.INVAL);
        return null;
    }
    const old_shift = @intFromPtr(block) - @intFromPtr(old);
    const new = std.c.realloc(old, size +| placement.extra) orelse return null;
    const new_shift = placement.blockIn(@intFromPtr(new)) - @intFromPtr(new);
    const bytes: [*]u8 = @ptrCast(new);
    if (new_shift != old_shift) _ = memmove(bytes + new_shift, bytes + old_shift, size);
    return placement.finish(new);
}

fn __mingw_aligned_msize(maybe_block: ?*anyopaque, alignment: usize, offset: usize) callconv(.c) usize {
    if (maybe_block) |block| if (Placement.init(alignment, offset)) |placement| {
        const memory = memoryOf(block).*;
        if (@intFromPtr(block) == placement.blockIn(@intFromPtr(memory))) return _msize(memory) - placement.extra;
    };
    setErrno(.INVAL);
    return std.math.maxInt(usize);
}

fn __mingw_aligned_free(maybe_block: ?*anyopaque) callconv(.c) void {
    std.c.free(memoryOf(maybe_block orelse return).*);
}

/// The largest power of two that the address is a multiple of; 0 for null.
fn memalignment(pointer: ?*const anyopaque) callconv(.c) usize {
    const address = @intFromPtr(pointer);
    return address & (0 -% address);
}

/// A memset that the compiler does not drop when nobody reads the memory again.
fn memset_explicit(memory: *anyopaque, value: c_int, len: usize) callconv(.c) *anyopaque {
    const bytes: [*]u8 = @ptrCast(memory);
    @memset(bytes[0..len], @truncate(@as(c_uint, @bitCast(value))));
    asm volatile (""
        :
        : [bytes] "r" (bytes),
        : .{ .memory = true });
    return memory;
}

var user_name: [260]u8 = undefined;

fn getlogin() callconv(.c) ?[*:0]u8 {
    var len: u32 = user_name.len;
    return if (GetUserNameA(&user_name, &len) != 0) @ptrCast(&user_name) else null;
}

test "alignment" {
    const expectEqual = std.testing.expectEqual;
    try expectEqual(0, memalignment(null));
    try expectEqual(16, memalignment(@ptrFromInt(0x1230)));
    try expectEqual(null, Placement.init(24, 0));
    const placement = Placement.init(64, 12).?;
    for (0..100) |i| {
        const memory = 0x10000 + i * word;
        const block = placement.blockIn(memory);
        try expectEqual(0, (block + 12) % 64);
        // There is room for the pointer before the block, and for the block.
        try std.testing.expect((block & ~@as(usize, word - 1)) - word >= memory);
        try std.testing.expect(block <= memory + placement.extra);
    }
}

test "dirname and basename" {
    if (!builtin.target.isMinGW() or !builtin.link_libc) return error.SkipZigTest;
    const cases = [_][3][]const u8{
        .{ "", ".", "." },
        .{ "usr", ".", "usr" },
        .{ "usr\\", ".", "usr" },
        .{ "\\", "\\", "\\" },
        .{ "\\usr", "\\", "usr" },
        .{ "/usr/lib", "/usr", "lib" },
        .{ "\\home\\\\dwc\\\\test", "\\home\\\\dwc", "test" },
        .{ "\\\\host\\usr", "\\\\host\\usr\\", "\\" },
        .{ "\\\\host\\usr\\lib", "\\\\host\\usr\\", "lib" },
        .{ "C:", "C:.", "." },
        .{ "C:usr\\", "C:.", "usr" },
        .{ "C:\\\\", "C:\\", "\\" },
        .{ "C:\\usr", "C:\\", "usr" },
        .{ "C:\\\\usr\\\\lib\\\\", "C:\\\\usr", "lib" },
    };
    for (cases) |case| {
        for ([2]*const fn (?[*:0]u8) callconv(.c) [*:0]u8{ &dirname, &basename }, case[1..]) |function, expected| {
            var buffer: [64:0]u8 = @splat(0);
            @memcpy(buffer[0..case[0].len], case[0]);
            try std.testing.expectEqualStrings(expected, std.mem.span(function(&buffer)));
        }
    }
}
