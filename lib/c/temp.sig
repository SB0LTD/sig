//! Files and directories with new names.

const builtin = @import("builtin");
const std = @import("std");
const linux = std.os.linux;
const symbol = @import("../c.sig").symbol;
const internal = @import("internal.sig");

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&randomName, "__randname");
        symbol(&mktemp, "mktemp");
        symbol(&mkdtemp, "mkdtemp");
        symbol(&mkostemps, "__mkostemps");
        symbol(&mkostemps, "mkostemps");
        symbol(&mkostemp, "mkostemp");
        symbol(&mkstemps, "mkstemps");
        symbol(&mkstemp, "mkstemp");
    }
}

const placeholder = "XXXXXX";
const tries = 100;

extern "c" fn __clock_gettime(c_int, *internal.timespec) c_int;

/// Writes 6 letters, without a terminator.
pub fn randomName(out: [*]u8) callconv(.c) [*]u8 {
    var now: internal.timespec = .{};
    _ = __clock_gettime(0, &now); // CLOCK_REALTIME
    const tid: c_ulong = @intCast(internal.__pthread_self().tid);
    var r = @as(c_ulong, @truncate(@as(u64, @bitCast(now.tv_sec +% now.tv_nsec)))) +% tid *% 65537;
    for (out[0..6]) |*letter| {
        // A to P, or a to p.
        letter.* = @intCast('A' + (r & 15) + (r & 16) * 2);
        r >>= 5;
    }
    return out;
}

/// The letters to replace, which end `suffix` characters before the end; null and EINVAL without them.
fn find(template: [*:0]u8, suffix: c_int) ?*[6]u8 {
    const path = std.mem.span(template);
    const after = std.math.cast(usize, suffix) orelse path.len;
    if (path.len >= 6 and after <= path.len - 6) {
        const letters = path[path.len - after - 6 ..][0..6];
        if (std.mem.eql(u8, letters, placeholder)) return letters;
    }
    internal.setErrno(internal.no(.INVAL));
    return null;
}

fn mkostemps(template: [*:0]u8, suffix: c_int, flags: c_int) callconv(.c) c_int {
    const letters = find(template, suffix) orelse return -1;
    var wanted: linux.O = @bitCast(flags & ~@as(c_int, 3)); // Without O_ACCMODE.
    wanted.ACCMODE = .RDWR;
    wanted.CREAT = true;
    wanted.EXCL = true;
    for (0..tries) |_| {
        _ = randomName(letters);
        const fd = open(template, @bitCast(wanted), @as(c_uint, 0o600));
        if (fd >= 0) return fd;
        if (internal.getErrno() != internal.no(.EXIST)) break;
    }
    letters.* = placeholder.*;
    return -1;
}

/// A cancellation point, as in musl.
extern "c" fn open([*:0]const u8, c_int, ...) c_int;

fn mkostemp(template: [*:0]u8, flags: c_int) callconv(.c) c_int {
    return mkostemps(template, 0, flags);
}

fn mkstemps(template: [*:0]u8, suffix: c_int) callconv(.c) c_int {
    return mkostemps(template, suffix, 0);
}

fn mkstemp(template: [*:0]u8) callconv(.c) c_int {
    return mkostemps(template, 0, 0);
}

fn mkdtemp(template: [*:0]u8) callconv(.c) ?[*:0]u8 {
    const letters = find(template, 0) orelse return null;
    for (0..tries) |_| {
        _ = randomName(letters);
        if (internal.ret(@bitCast(linux.mkdir(template, 0o700))) == 0) return template;
        if (internal.getErrno() != internal.no(.EXIST)) break;
    }
    letters.* = placeholder.*;
    return null;
}

/// Only finds a name. An empty one is the failure.
fn mktemp(template: [*:0]u8) callconv(.c) [*:0]u8 {
    const letters = find(template, 0) orelse {
        template[0] = 0;
        return template;
    };
    for (0..tries) |_| {
        _ = randomName(letters);
        var ignored: [1]u8 = undefined;
        const rc: isize = @bitCast(linux.readlink(template, &ignored, 1));
        // It exists, and EINVAL says that it is no symbolic link.
        if (rc >= 0 or rc == internal.neg(.INVAL)) continue;
        internal.setErrno(@intCast(-rc));
        if (rc != internal.neg(.NOENT)) template[0] = 0;
        return template;
    }
    template[0] = 0;
    internal.setErrno(internal.no(.EXIST));
    return template;
}

test find {
    if (!builtin.link_libc) return error.SkipZigTest;
    const expect = std.testing.expect;
    var good = "/tmp/aXXXXXX".*;
    try expect(find(&good, 0).? == good[6..12]);
    var behind = "XXXXXX.c".*;
    try expect(find(&behind, 2).? == behind[0..6]);
    try expect(find(&behind, 0) == null);
    try expect(find(&behind, 3) == null);
    try expect(find(&behind, -1) == null);
    var short = "XXXXX".*;
    try expect(find(&short, 0) == null);
}
