//! Passwords: `shadow.h`.

const builtin = @import("builtin");
const std = @import("std");
const linux = std.os.linux;

const common = @import("common.sig");
const files = @import("../stat.sig");
const network = @import("../network/common.sig");
const symbol = common.symbol;
const c = common.c;
const Buffer = common.Buffer;
const E = common.E;
const FILE = common.FILE;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&setspent, "setspent");
        symbol(&setspent, "endspent");
        symbol(&getspent, "getspent");
        symbol(&fgetspent, "fgetspent");
        symbol(&putspent, "putspent");
        symbol(&getspnam, "getspnam");
        symbol(&getspnam_r, "getspnam_r");
        symbol(&lckpwdf, "lckpwdf");
        symbol(&lckpwdf, "ulckpwdf");
    }
}

/// Times are in days; -1 stands for an empty field.
const Shadow = extern struct {
    name: ?[*:0]u8,
    passwd: ?[*:0]u8,
    last_change: c_long,
    min: c_long,
    max: c_long,
    warn: c_long,
    inactive: c_long,
    expire: c_long,
    flag: c_ulong,
};

/// The line must have its newline.
fn parse(line: [:0]u8) ?Shadow {
    var f: common.Fields = .{ .rest = line };
    return .{
        .name = f.text(0) orelse return null,
        .passwd = f.text(0) orelse return null,
        .last_change = f.optionalNumber(':') orelse return null,
        .min = f.optionalNumber(':') orelse return null,
        .max = f.optionalNumber(':') orelse return null,
        .warn = f.optionalNumber(':') orelse return null,
        .inactive = f.optionalNumber(':') orelse return null,
        .expire = f.optionalNumber(':') orelse return null,
        .flag = @bitCast(f.optionalNumber('\n') orelse return null),
    };
}

fn setspent() callconv(.c) void {}

fn getspent() callconv(.c) ?*Shadow {
    return null;
}

fn lckpwdf() callconv(.c) c_int {
    return 0;
}

fn fgetspent(file: *FILE) callconv(.c) ?*Shadow {
    const static = struct {
        var buf: Buffer = .{};
        var entry: Shadow = undefined;
    };
    const old_cancel = common.disableCancel();
    defer common.restoreCancel(old_cancel);
    const line = static.buf.readLine(file) orelse return null;
    static.entry = parse(common.Fields.cString(line)) orelse return null;
    return &static.entry;
}

/// For "%.*ld": a precision of 0 makes nothing of a 0.
fn precision(x: c_long) c_int {
    return if (x == -1) 0 else -1;
}

fn shown(x: c_long) c_long {
    return if (x == -1) 0 else x;
}

fn putspent(sp: *const Shadow, file: *FILE) callconv(.c) c_int {
    const flag: c_long = @bitCast(sp.flag);
    const name: [*:0]const u8 = sp.name orelse "";
    const passwd: [*:0]const u8 = sp.passwd orelse "";
    const r = c.fprintf(
        file,
        "%s:%s:%.*ld:%.*ld:%.*ld:%.*ld:%.*ld:%.*ld:%.*lu\n",
        name,
        passwd,
        precision(sp.last_change),
        shown(sp.last_change),
        precision(sp.min),
        shown(sp.min),
        precision(sp.max),
        shown(sp.max),
        precision(sp.warn),
        shown(sp.warn),
        precision(sp.inactive),
        shown(sp.inactive),
        precision(sp.expire),
        shown(sp.expire),
        precision(flag),
        @as(c_ulong, @bitCast(shown(flag))),
    );
    return if (r < 0) -1 else 0;
}

fn getspnam(name: [*:0]const u8) callconv(.c) ?*Shadow {
    const static = struct {
        const size = 256;
        var line: ?[*]u8 = null;
        var entry: Shadow = undefined;
    };
    const old_errno = common.getErrno();
    if (static.line == null) static.line = @ptrCast(c.malloc(static.size));
    var found: ?*Shadow = undefined;
    const e = getspnam_r(name, &static.entry, static.line orelse return null, static.size, &found);
    if (e == 0) common.setErrno(old_errno);
    return found;
}

fn closeFile(file: ?*anyopaque) callconv(.c) void {
    _ = c.fclose(@ptrCast(file.?));
}

/// Opens the file of a user's own as Openwall has it ("TCB"), or else /etc/shadow. The user can change the directory
/// of the former, so neither follow links nor wait for a pipe. Null and `errno` for errors.
fn openShadow(name: []const u8) ?*FILE {
    const directory = "/etc/tcb/";
    const file_name = "/shadow";
    var path_buf: [20 + 255]u8 = undefined;
    if (directory.len + name.len + file_name.len >= path_buf.len) {
        common.setErrno(.INVAL);
        return null;
    }
    var path: network.Text = .{ .buf = &path_buf };
    path.string(directory);
    path.string(name);
    path.string(file_name);

    var flags: linux.O = .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true };
    if (@hasField(linux.O, "LARGEFILE")) flags.LARGEFILE = true;
    const here: c_int = -100; // AT_FDCWD
    const r = network.syscall(.openat, true, .{ here, path.finish().ptr, @as(u32, @bitCast(flags)) });
    const fd = network.resultInt(r);
    if (fd < 0) return switch (common.getErrno()) {
        .NOENT, .NOTDIR => c.fopen("/etc/shadow", "rbe"),
        else => null,
    };

    var st: files.Stat = undefined;
    common.setErrno(.INVAL);
    if (files.fstat(fd, &st) == 0 and st.mode & 0o170000 == 0o100000) {
        if (c.fdopen(fd, "rb")) |file| return file;
    }
    const e = common.getErrno();
    const old_cancel = common.disableCancel();
    _ = c.close(fd);
    common.restoreCancel(old_cancel);
    common.setErrno(e);
    return null;
}

/// Uses no memory but that of the caller, however long the file's lines are.
fn getspnam_r(
    name_ptr: [*:0]const u8,
    sp: *Shadow,
    buf: [*]u8,
    size: usize,
    found: *?*Shadow,
) callconv(.c) c_int {
    const old_errno = common.getErrno();
    const name = std.mem.span(name_ptr);
    found.* = null;
    // The name becomes a part of a path.
    if (name.len == 0 or name[0] == '.' or std.mem.findScalar(u8, name, '/') != null) return common.finish(.INVAL);
    if (size < name.len + 100) return common.finish(.RANGE);

    const file = openShadow(name) orelse {
        const e = common.getErrno();
        // Without a file there is no such user. (The value of `errno` stays.)
        return if (e == .NOENT or e == .NOTDIR) 0 else @backingInt(e);
    };
    var cleanup: network.CleanupFrame = undefined;
    network.c._pthread_cleanup_push(&cleanup, closeFile, file);
    var e: E = .SUCCESS;
    var skip = false;
    const room: c_int = @intCast(@min(size, std.math.maxInt(c_int)));
    while (c.fgets(buf, room, file)) |text| {
        const line = std.mem.span(text);
        if (line.len == 0) break;
        const whole = line[line.len - 1] == '\n';
        if (skip or line.len <= name.len or line[name.len] != ':' or !std.mem.startsWith(u8, line, name)) {
            // What follows is the rest of this line.
            skip = !whole;
            continue;
        }
        if (!whole) {
            e = .RANGE;
            break;
        }
        sp.* = parse(line) orelse continue;
        found.* = sp;
        break;
    }
    network.c._pthread_cleanup_pop(&cleanup, 1);
    common.setErrno(if (e == .SUCCESS) old_errno else e);
    return @backingInt(e);
}

test parse {
    const expectEqual = std.testing.expectEqual;
    var line = "user:$6$x:19000:0:99999:7:::\n".*;
    const sp = parse(&line).?;
    try std.testing.expectEqualStrings("user", std.mem.span(sp.name.?));
    try std.testing.expectEqualStrings("$6$x", std.mem.span(sp.passwd.?));
    try expectEqual(19000, sp.last_change);
    try expectEqual(0, sp.min);
    try expectEqual(7, sp.warn);
    try expectEqual(-1, sp.inactive);
    try expectEqual(-1, sp.expire);
    try expectEqual(std.math.maxInt(c_ulong), sp.flag);

    var short = "user:x:1:2:3\n".*;
    try expectEqual(null, parse(&short));
}
