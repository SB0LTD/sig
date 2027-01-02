//! Questions to the name service cache daemon, which knows users and groups that are not in the files.

const std = @import("std");

const common = @import("common.sig");
const network = @import("../network/common.sig");
const sockets = @import("../network/socket.sig");
const c = common.c;
const FILE = common.FILE;

pub const Request = enum(i32) {
    user_by_name = 0,
    user_by_id = 1,
    group_by_name = 2,
    group_by_id = 3,
    groups_of_user = 15,
};

const version = 2;
/// LOGIN_NAME_MAX
const max_key = 256;

/// The start of an answer: numbers after the version, the first of which tells whether anything was found.
pub fn Reply(comptime count: usize) type {
    return struct {
        file: *FILE,
        numbers: [count]i32,
        /// The daemon has the other byte order.
        swapped: bool,
    };
}

/// Without a daemon the answer is that nothing was found. Null and `errno` for errors.
pub fn query(comptime count: usize, request: Request, key_or_id: common.Key) ?Reply(count) {
    var id_text: [11]u8 = undefined;
    const key: [*:0]const u8 = switch (key_or_id) {
        .name => |name| name,
        .id => |id| key: {
            var t: network.Text = .{ .buf = &id_text };
            t.number(id, 10);
            break :key t.finish().ptr;
        },
    };
    const old_errno = common.getErrno();
    var head = [3]i32{ version, @backingInt(request), @intCast(network.lengthUpTo(key, max_key) + 1) };
    var swapped = false;

    while (true) {
        var numbers: [count + 1]i32 = @splat(0);
        const fd = sockets.socket(network.AF.UNIX, network.SOCK.STREAM | network.SOCK.CLOEXEC, 0);
        if (fd < 0) {
            if (common.getErrno() != .AFNOSUPPORT) return null;
            const file = c.fopen("/dev/null", "re") orelse return null;
            common.setErrno(old_errno);
            return .{ .file = file, .numbers = @splat(0), .swapped = swapped };
        }
        const file = c.fdopen(fd, "r") orelse {
            _ = c.close(fd);
            return null;
        };
        const nothing: Reply(count) = .{ .file = file, .numbers = @splat(0), .swapped = swapped };
        // With the bytes swapped this is true for most keys.
        if (head[2] > max_key) return nothing;

        const Address = extern struct { family: u16, path: [22]u8 };
        const address: Address = .{ .family = network.AF.UNIX, .path = "/var/run/nscd/socket\x00\x00".* };
        // The socket without a connection is closed by the caller.
        if (sockets.connect(fd, @ptrCast(&address), @sizeOf(Address)) < 0) switch (common.getErrno()) {
            .ACCES, .CONNREFUSED, .NOENT => {
                common.setErrno(old_errno);
                return nothing;
            },
            else => return fail(count, file),
        };

        var iov = [2]network.Iovec{
            .{ .base = @ptrCast(&head), .len = @sizeOf(@TypeOf(head)) },
            .{ .base = @constCast(key), .len = std.mem.len(key) + 1 },
        };
        const msg: network.MsgHdr = .{ .iov = &iov, .iovlen = iov.len };
        if (sockets.sendmsg(fd, &msg, network.MSG.NOSIGNAL) < 0) return fail(count, file);

        if (c.fread(&numbers, @sizeOf(@TypeOf(numbers)), 1, file) == 0) {
            if (c.ferror(file) != 0) return fail(count, file);
            // The daemon closes the connection if the version is wrong, most likely because of the byte order.
            if (swapped) {
                common.setErrno(.IO);
                return fail(count, file);
            }
            _ = c.fclose(file);
            for (&head) |*x| x.* = @byteSwap(x.*);
            swapped = true;
            continue;
        }
        if (swapped) for (&numbers) |*x| {
            x.* = @byteSwap(x.*);
        };
        if (numbers[0] != version) {
            common.setErrno(.IO);
            return fail(count, file);
        }
        return .{ .file = file, .numbers = numbers[1..].*, .swapped = swapped };
    }
}

fn fail(comptime count: usize, file: *FILE) ?Reply(count) {
    _ = c.fclose(file);
    return null;
}

/// The sum of lengths that were sent, each with the zero at the end and so never 0.
pub fn sumLengths(lengths: []const i32, total: *usize) common.E {
    var sum: usize = 0;
    for (lengths) |len| if (len == 0) return .IO;
    for (lengths) |len| {
        if (len < 0 or len >= std.math.maxInt(usize) / 8) return .NOMEM;
        sum += @intCast(len);
    }
    total.* = sum;
    return .SUCCESS;
}

test sumLengths {
    var total: usize = 0;
    try std.testing.expectEqual(.SUCCESS, sumLengths(&.{ 5, 2, 1 }, &total));
    try std.testing.expectEqual(8, total);
    try std.testing.expectEqual(.IO, sumLengths(&.{ -1, 0 }, &total));
    try std.testing.expectEqual(.NOMEM, sumLengths(&.{ 1, -1 }, &total));
}
