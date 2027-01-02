//! Users: `pwd.h`.

const builtin = @import("builtin");
const std = @import("std");

const common = @import("common.sig");
const nscd = @import("nscd.sig");
const symbol = common.symbol;
const c = common.c;
const Buffer = common.Buffer;
const E = common.E;
const FILE = common.FILE;
const Key = common.Key;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&fgetpwent, "fgetpwent");
        symbol(&putpwent, "putpwent");
        symbol(&setpwent, "setpwent");
        symbol(&setpwent, "endpwent");
        symbol(&getpwent, "getpwent");
        symbol(&getpwnam, "getpwnam");
        symbol(&getpwnam_r, "getpwnam_r");
        symbol(&getpwuid, "getpwuid");
        symbol(&getpwuid_r, "getpwuid_r");
    }
}

const Passwd = extern struct {
    name: ?[*:0]u8,
    passwd: ?[*:0]u8,
    uid: c_uint,
    gid: c_uint,
    gecos: ?[*:0]u8,
    dir: ?[*:0]u8,
    shell: ?[*:0]u8,
};

fn parse(line: [:0]u8) ?Passwd {
    var f: common.Fields = .init(line);
    return .{
        .name = f.text(1) orelse return null,
        .passwd = f.text(0) orelse return null,
        .uid = f.number() orelse return null,
        .gid = f.number() orelse return null,
        .gecos = f.text(0) orelse return null,
        .dir = f.text(0) orelse return null,
        .shell = f.rest.ptr,
    };
}

/// The next entry. At the end `found` is null without an error.
fn readEntry(file: *FILE, pw: *Passwd, buf: *Buffer, found: *?*Passwd) E {
    const old_cancel = common.disableCancel();
    defer common.restoreCancel(old_cancel);
    while (buf.readLine(file)) |line| {
        pw.* = parse(line) orelse continue;
        found.* = pw;
        return .SUCCESS;
    }
    const e = common.readError(file, .SUCCESS);
    buf.clear();
    found.* = null;
    return e;
}

fn search(key: Key, pw: *Passwd, buf: *Buffer, found: *?*Passwd) E {
    const old_cancel = common.disableCancel();
    defer common.restoreCancel(old_cancel);
    found.* = null;
    {
        const file = c.fopen("/etc/passwd", "rbe") orelse return common.getErrno();
        defer _ = c.fclose(file);
        while (true) {
            switch (readEntry(file, pw, buf, found)) {
                .SUCCESS, .NOENT, .NOTDIR => {},
                else => |e| return e,
            }
            if (found.* == null) break;
            if (key.matches(pw.name.?, pw.uid)) return .SUCCESS;
        }
    }
    const reply = nscd.query(8, if (key == .name) .user_by_name else .user_by_id, key) orelse return common.getErrno();
    defer _ = c.fclose(reply.file);
    const have, const name_len, const passwd_len, const uid, const gid, const gecos_len, const dir_len, const shell_len =
        reply.numbers;
    if (have == 0) return .SUCCESS;

    const lengths = [5]i32{ name_len, passwd_len, gecos_len, dir_len, shell_len };
    var total: usize = undefined;
    const e = nscd.sumLengths(&lengths, &total);
    if (e != .SUCCESS) return e;
    const memory = buf.reserve(total) orelse return common.getErrno();
    if (c.fread(memory, total, 1, reply.file) == 0) return common.readError(reply.file, .IO);

    var texts: [5][*:0]u8 = undefined;
    var pos: usize = 0;
    for (&texts, lengths) |*text, len| {
        text.* = @ptrCast(memory + pos);
        pos += @intCast(len);
        // Do not rely on the daemon for the zeros.
        if (memory[pos - 1] != 0) return .IO;
    }
    pw.* = .{
        .name = texts[0],
        .passwd = texts[1],
        .uid = @bitCast(uid),
        .gid = @bitCast(gid),
        .gecos = texts[2],
        .dir = texts[3],
        .shell = texts[4],
    };
    if (!key.matches(texts[0], pw.uid)) return .IO;
    found.* = pw;
    return .SUCCESS;
}

fn searchInto(key: Key, pw: *Passwd, out: [*]u8, size: usize, found: *?*Passwd) c_int {
    const old_cancel = common.disableCancel();
    defer common.restoreCancel(old_cancel);
    var buf: Buffer = .{};
    defer buf.clear();
    const e = search(key, pw, &buf, found);
    if (found.* == null) return common.finish(e);
    if (size < buf.size) {
        found.* = null;
        return common.finish(.RANGE);
    }
    @memcpy(out[0..buf.size], buf.ptr.?);
    pw.name = buf.moved(pw.name, out);
    pw.passwd = buf.moved(pw.passwd, out);
    pw.gecos = buf.moved(pw.gecos, out);
    pw.dir = buf.moved(pw.dir, out);
    pw.shell = buf.moved(pw.shell, out);
    return common.finish(e);
}

fn getpwnam_r(name: [*:0]const u8, pw: *Passwd, buf: [*]u8, size: usize, found: *?*Passwd) callconv(.c) c_int {
    return searchInto(.{ .name = name }, pw, buf, size, found);
}

fn getpwuid_r(uid: c_uint, pw: *Passwd, buf: [*]u8, size: usize, found: *?*Passwd) callconv(.c) c_int {
    return searchInto(.{ .id = uid }, pw, buf, size, found);
}

/// Of the functions that have no memory from their caller.
const static = struct {
    var file: ?*FILE = null;
    var buf: Buffer = .{};
    var entry: Passwd = undefined;

    var fgetpwent_buf: Buffer = .{};
    var fgetpwent_entry: Passwd = undefined;
};

fn setpwent() callconv(.c) void {
    if (static.file) |file| _ = c.fclose(file);
    static.file = null;
}

fn getpwent() callconv(.c) ?*Passwd {
    if (static.file == null) static.file = c.fopen("/etc/passwd", "rbe");
    var found: ?*Passwd = undefined;
    _ = common.finish(readEntry(static.file orelse return null, &static.entry, &static.buf, &found));
    return found;
}

fn getpwuid(uid: c_uint) callconv(.c) ?*Passwd {
    var found: ?*Passwd = undefined;
    _ = common.finish(search(.{ .id = uid }, &static.entry, &static.buf, &found));
    return found;
}

fn getpwnam(name: [*:0]const u8) callconv(.c) ?*Passwd {
    var found: ?*Passwd = undefined;
    _ = common.finish(search(.{ .name = name }, &static.entry, &static.buf, &found));
    return found;
}

fn fgetpwent(file: *FILE) callconv(.c) ?*Passwd {
    var found: ?*Passwd = undefined;
    _ = common.finish(readEntry(file, &static.fgetpwent_entry, &static.fgetpwent_buf, &found));
    return found;
}

fn putpwent(pw: *const Passwd, file: *FILE) callconv(.c) c_int {
    const r = c.fprintf(
        file,
        "%s:%s:%u:%u:%s:%s:%s\n",
        pw.name,
        pw.passwd,
        pw.uid,
        pw.gid,
        pw.gecos,
        pw.dir,
        pw.shell,
    );
    return if (r < 0) -1 else 0;
}

test parse {
    const expectEqualStrings = std.testing.expectEqualStrings;
    var line = "root:x:0:12:The root:/root:/bin/sh\n".*;
    const pw = parse(&line).?;
    try expectEqualStrings("root", std.mem.span(pw.name.?));
    try expectEqualStrings("x", std.mem.span(pw.passwd.?));
    try std.testing.expectEqual(0, pw.uid);
    try std.testing.expectEqual(12, pw.gid);
    try expectEqualStrings("The root", std.mem.span(pw.gecos.?));
    try expectEqualStrings("/root", std.mem.span(pw.dir.?));
    try expectEqualStrings("/bin/sh", std.mem.span(pw.shell.?));

    var bad = "root:x:0:z:::\n".*;
    try std.testing.expectEqual(null, parse(&bad));
}
