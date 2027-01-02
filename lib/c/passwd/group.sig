//! Groups: `grp.h`.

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
        symbol(&fgetgrent, "fgetgrent");
        symbol(&putgrent, "putgrent");
        symbol(&setgrent, "setgrent");
        symbol(&setgrent, "endgrent");
        symbol(&getgrent, "getgrent");
        symbol(&getgrnam, "getgrnam");
        symbol(&getgrnam_r, "getgrnam_r");
        symbol(&getgrgid, "getgrgid");
        symbol(&getgrgid_r, "getgrgid_r");
        symbol(&getgrouplist, "getgrouplist");
    }
}

const Group = extern struct {
    name: ?[*:0]u8,
    passwd: ?[*:0]u8,
    gid: c_uint,
    members: ?[*]?[*:0]u8,
};

/// Memory from `malloc` for an entry.
const Memory = struct {
    buf: Buffer = .{},
    list: ?[*]?[*:0]u8 = null,
    /// The list has at least one more place than this, or, if the daemon gave it, as many.
    list_len: usize = 0,

    fn clear(m: *Memory) void {
        m.buf.clear();
        c.free(@ptrCast(m.list));
        m.* = .{};
    }
};

/// Gives the members as one text.
fn parse(line: [:0]u8, gr: *Group) ?[:0]u8 {
    var f: common.Fields = .init(line);
    gr.* = .{
        .name = f.text(1) orelse return null,
        .passwd = f.text(0) orelse return null,
        .gid = f.number() orelse return null,
        .members = null,
    };
    return f.rest;
}

fn countMembers(text: []const u8) usize {
    return if (text.len == 0) 0 else std.mem.countScalar(u8, text, ',') + 1;
}

/// `list` has a place for all members and for the null at the end.
fn splitMembers(text: [:0]u8, list: []?[*:0]u8) void {
    var n: usize = 0;
    if (text.len != 0) {
        list[0] = text.ptr;
        n = 1;
        var i: usize = 0;
        while (i < text.len) : (i += 1) {
            if (text[i] != ',') continue;
            text[i] = 0;
            // The next name has at least one character, even if it is a comma.
            i += 1;
            list[n] = text[i..].ptr;
            n += 1;
        }
    }
    list[n] = null;
}

/// The next entry. At the end `found` is null without an error.
fn readEntry(file: *FILE, gr: *Group, memory: *Memory, found: *?*Group) E {
    const old_cancel = common.disableCancel();
    defer common.restoreCancel(old_cancel);
    found.* = null;
    const members = while (memory.buf.readLine(file)) |line| {
        if (parse(line, gr)) |members| break members;
    } else {
        const e = common.readError(file, .SUCCESS);
        memory.buf.clear();
        return e;
    };

    const count = countMembers(members);
    c.free(@ptrCast(memory.list));
    memory.list_len = count;
    memory.list = @ptrCast(@alignCast(c.calloc(@sizeOf(usize), count + 1)));
    const list = memory.list orelse {
        const e = common.getErrno();
        memory.list_len = 0;
        memory.buf.clear();
        return e;
    };
    splitMembers(members, list[0 .. count + 1]);
    gr.members = list;
    found.* = gr;
    return .SUCCESS;
}

fn search(key: Key, gr: *Group, memory: *Memory, found: *?*Group) E {
    const old_cancel = common.disableCancel();
    defer common.restoreCancel(old_cancel);
    found.* = null;
    {
        const file = c.fopen("/etc/group", "rbe") orelse return common.getErrno();
        defer _ = c.fclose(file);
        while (true) {
            switch (readEntry(file, gr, memory, found)) {
                .SUCCESS, .NOENT, .NOTDIR => {},
                else => |e| return e,
            }
            if (found.* == null) break;
            if (key.matches(gr.name.?, gr.gid)) return .SUCCESS;
        }
    }
    const reply = nscd.query(5, if (key == .name) .group_by_name else .group_by_id, key) orelse return common.getErrno();
    defer _ = c.fclose(reply.file);
    const have, const name_len, const passwd_len, const gid, const member_count = reply.numbers;
    if (have == 0) return .SUCCESS;

    var head_len: usize = undefined;
    const e = nscd.sumLengths(&.{ name_len, passwd_len }, &head_len);
    if (e != .SUCCESS) return e;
    const count = std.math.cast(usize, member_count) orelse return .IO;
    var members_len: usize = 0;
    for (0..count) |_| {
        var len: u32 = undefined;
        if (c.fread(&len, @sizeOf(u32), 1, reply.file) == 0) return common.readError(reply.file, .IO);
        if (reply.swapped) len = @byteSwap(len);
        members_len = std.math.add(usize, members_len, len) catch return .NOMEM;
    }
    const total = std.math.add(usize, head_len, members_len) catch return .NOMEM;
    const text = memory.buf.reserve(total) orelse return common.getErrno();
    if (c.fread(text, total, 1, reply.file) == 0) return common.readError(reply.file, .IO);

    if (memory.list == null or count + 1 > memory.list_len) {
        const size = std.math.mul(usize, count + 1, @sizeOf(usize)) catch return .NOMEM;
        const new = c.realloc(@ptrCast(memory.list), size) orelse return common.getErrno();
        memory.list = @ptrCast(@alignCast(new));
        memory.list_len = count + 1;
    }
    const list = memory.list.?;
    // Do not rely on the daemon for the zeros.
    if (!splitAtZeros(text[head_len..total], list[0 .. count + 1])) return .IO;
    const passwd = text + @as(usize, @intCast(name_len));
    if ((passwd - 1)[0] != 0 or text[head_len - 1] != 0) return .IO;
    gr.* = .{ .name = @ptrCast(text), .passwd = @ptrCast(passwd), .gid = @bitCast(gid), .members = list };
    if (!key.matches(gr.name.?, gr.gid)) return .IO;
    found.* = gr;
    return .SUCCESS;
}

/// False if there are not as many texts as places, without that for null at the end.
fn splitAtZeros(bytes: []u8, list: []?[*:0]u8) bool {
    var start: usize = 0;
    for (list[0 .. list.len - 1]) |*place| {
        const end = std.mem.findScalarPos(u8, bytes, start, 0) orelse return false;
        place.* = bytes[start..end :0].ptr;
        start = end + 1;
    }
    list[list.len - 1] = null;
    return start == bytes.len;
}

fn searchInto(key: Key, gr: *Group, out: [*]u8, size: usize, found: *?*Group) c_int {
    const old_cancel = common.disableCancel();
    defer common.restoreCancel(old_cancel);
    var memory: Memory = .{};
    defer memory.clear();
    const e = search(key, gr, &memory, found);
    if (found.* == null) return common.finish(e);
    const list_size = (memory.list_len + 1) * @sizeOf(usize);
    if (size < memory.buf.size + list_size + 32) {
        found.* = null;
        return common.finish(.RANGE);
    }
    const list: [*]?[*:0]u8 = @ptrCast(@alignCast(out + (-%@intFromPtr(out) & 15)));
    const text = @as([*]u8, @ptrCast(list)) + list_size;
    @memcpy(text[0..memory.buf.size], memory.buf.ptr.?);
    gr.name = memory.buf.moved(gr.name, text);
    gr.passwd = memory.buf.moved(gr.passwd, text);
    var i: usize = 0;
    while (memory.list.?[i]) |member| : (i += 1) list[i] = memory.buf.moved(member, text);
    list[i] = null;
    gr.members = list;
    return common.finish(e);
}

fn getgrnam_r(name: [*:0]const u8, gr: *Group, buf: [*]u8, size: usize, found: *?*Group) callconv(.c) c_int {
    return searchInto(.{ .name = name }, gr, buf, size, found);
}

fn getgrgid_r(gid: c_uint, gr: *Group, buf: [*]u8, size: usize, found: *?*Group) callconv(.c) c_int {
    return searchInto(.{ .id = gid }, gr, buf, size, found);
}

/// Of the functions that have no memory from their caller.
const static = struct {
    var file: ?*FILE = null;
    var memory: Memory = .{};
    var entry: Group = undefined;

    var fgetgrent_memory: Memory = .{};
    var fgetgrent_entry: Group = undefined;
};

fn setgrent() callconv(.c) void {
    if (static.file) |file| _ = c.fclose(file);
    static.file = null;
}

fn getgrent() callconv(.c) ?*Group {
    if (static.file == null) static.file = c.fopen("/etc/group", "rbe");
    var found: ?*Group = undefined;
    _ = common.finish(readEntry(static.file orelse return null, &static.entry, &static.memory, &found));
    return found;
}

fn getgrgid(gid: c_uint) callconv(.c) ?*Group {
    var found: ?*Group = undefined;
    _ = common.finish(search(.{ .id = gid }, &static.entry, &static.memory, &found));
    return found;
}

fn getgrnam(name: [*:0]const u8) callconv(.c) ?*Group {
    var found: ?*Group = undefined;
    _ = common.finish(search(.{ .name = name }, &static.entry, &static.memory, &found));
    return found;
}

fn fgetgrent(file: *FILE) callconv(.c) ?*Group {
    var found: ?*Group = undefined;
    _ = common.finish(readEntry(file, &static.fgetgrent_entry, &static.fgetgrent_memory, &found));
    return found;
}

fn putgrent(gr: *const Group, file: *FILE) callconv(.c) c_int {
    c.flockfile(file);
    defer c.funlockfile(file);
    if (c.fprintf(file, "%s:%s:%u:", gr.name, gr.passwd, gr.gid) < 0) return -1;
    if (gr.members) |list| {
        var i: usize = 0;
        while (list[i]) |member| : (i += 1) {
            const comma: [*:0]const u8 = if (i == 0) "" else ",";
            if (c.fprintf(file, "%s%s", comma, member) < 0) return -1;
        }
    }
    return if (c.fputc('\n', file) < 0) -1 else 0;
}

/// The groups that fit, and a count of all of them.
const GroupList = struct {
    out: [*]c_uint,
    capacity: usize,
    len: usize = 0,

    fn append(list: *GroupList, gid: c_uint) void {
        if (list.len < list.capacity) list.out[list.len] = gid;
        list.len += 1;
    }
};

fn getgrouplist(user: [*:0]const u8, gid: c_uint, groups: [*]c_uint, count: *c_int) callconv(.c) c_int {
    var list: GroupList = .{ .out = groups, .capacity = if (count.* > 0) @intCast(count.*) else 0 };
    list.append(gid);

    // Those the daemon knows. The ones that are in the file too become `gid`, so that they are not given twice.
    var memory_known: ?[*]u32 = null;
    defer c.free(@ptrCast(memory_known));
    var known: []u32 = &.{};
    {
        const reply = nscd.query(2, .groups_of_user, .{ .name = user }) orelse return -1;
        defer _ = c.fclose(reply.file);
        const have, const known_count = reply.numbers;
        if (have != 0) {
            const n = std.math.cast(usize, known_count) orelse {
                common.setErrno(.IO);
                return -1;
            };
            memory_known = @ptrCast(@alignCast(c.calloc(n, @sizeOf(u32)) orelse return -1));
            known = memory_known.?[0..n];
            if (n != 0 and c.fread(known.ptr, n * @sizeOf(u32), 1, reply.file) == 0) {
                common.setErrno(common.readError(reply.file, .IO));
                return -1;
            }
            if (reply.swapped) for (known) |*x| {
                x.* = @byteSwap(x.*);
            };
        }
    }

    if (c.fopen("/etc/group", "rbe")) |file| {
        defer _ = c.fclose(file);
        var memory: Memory = .{};
        defer memory.clear();
        var gr: Group = undefined;
        var found: ?*Group = undefined;
        while (true) {
            const e = readEntry(file, &gr, &memory, &found);
            if (e != .SUCCESS) {
                common.setErrno(e);
                return -1;
            }
            if (found == null) break;
            for (known) |*x| {
                if (x.* == gr.gid) x.* = gid;
            }
            var i: usize = 0;
            while (gr.members.?[i]) |member| : (i += 1) {
                if (!std.mem.eql(u8, std.mem.span(member), std.mem.span(user))) continue;
                list.append(gr.gid);
                break;
            }
        }
    } else switch (common.getErrno()) {
        .NOENT, .NOTDIR => {},
        else => return -1,
    }
    for (known) |x| {
        if (x != gid) list.append(x);
    }

    count.* = @intCast(list.len);
    return if (list.len > list.capacity) -1 else count.*;
}

fn expectMembers(expected: []const []const u8, comptime line: []const u8) !void {
    var buf = (line ++ "\x00").*;
    const text = buf[0..line.len :0];
    var list: [8]?[*:0]u8 = undefined;
    splitMembers(text, list[0 .. countMembers(text) + 1]);
    for (expected, 0..) |name, i| try std.testing.expectEqualStrings(name, std.mem.span(list[i].?));
    try std.testing.expectEqual(null, list[expected.len]);
}

test splitMembers {
    try expectMembers(&.{}, "");
    try expectMembers(&.{"root"}, "root");
    try expectMembers(&.{ "a", "bc", "d" }, "a,bc,d");
    try expectMembers(&.{ "a", "" }, "a,");
    try expectMembers(&.{ "a", ",b" }, "a,,b");
}

test parse {
    var line = "wheel:x:10:root,admin\n".*;
    var gr: Group = undefined;
    try std.testing.expectEqualStrings("root,admin", parse(&line, &gr).?);
    try std.testing.expectEqual(10, gr.gid);
    try std.testing.expectEqualStrings("wheel", std.mem.span(gr.name.?));
}

test splitAtZeros {
    var bytes = "ab\x00c\x00".*;
    var list: [3]?[*:0]u8 = undefined;
    try std.testing.expect(splitAtZeros(&bytes, &list));
    try std.testing.expectEqualStrings("c", std.mem.span(list[1].?));
    try std.testing.expect(!splitAtZeros(&bytes, list[0..2]));
    try std.testing.expect(!splitAtZeros(bytes[0..4], &list));
}
