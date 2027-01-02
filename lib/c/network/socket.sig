//! The socket functions.

const builtin = @import("builtin");
const std = @import("std");
const linux = std.os.linux;

const common = @import("common.sig");
const symbol = common.symbol;
const E = common.E;
const MMsgHdr = common.MMsgHdr;
const MsgHdr = common.MsgHdr;
const SOCK = common.SOCK;
const SockAddrAny = common.SockAddrAny;
const Timespec = common.Timespec;
const Timeval = common.Timeval;
const failure = common.failure;
const long64 = common.long64;
const result = common.result;
const resultInt = common.resultInt;
const so = common.so;
const socketcall = common.socketcall;
const socklen_t = common.socklen_t;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&accept, "accept");
        symbol(&accept4, "accept4");
        symbol(&bind, "bind");
        symbol(&connect, "connect");
        symbol(&getpeername, "getpeername");
        symbol(&getsockname, "getsockname");
        symbol(&getsockopt, "getsockopt");
        symbol(&listen, "listen");
        symbol(&recv, "recv");
        symbol(&recvfrom, "recvfrom");
        // `bits/alltypes.h` gives the name without the prefix to the version with a 32-bit time.
        symbol(&recvmmsg, if (common.redir_time64) "__recvmmsg_time64" else "recvmmsg");
        symbol(&recvmsg, "recvmsg");
        symbol(&send, "send");
        symbol(&sendmmsg, "sendmmsg");
        symbol(&sendmsg, "sendmsg");
        symbol(&sendto, "sendto");
        symbol(&setsockopt, "setsockopt");
        symbol(&shutdown, "shutdown");
        symbol(&sockatmark, "sockatmark");
        symbol(&socket, "socket");
        symbol(&socketpair, "socketpair");
    }
}

fn setDescriptorFlags(fd: c_int, flags: c_int) void {
    if (flags & SOCK.CLOEXEC != 0) _ = linux.fcntl(fd, linux.F.SETFD, common.FD_CLOEXEC);
    // SOCK_NONBLOCK is O_NONBLOCK on every processor.
    if (flags & SOCK.NONBLOCK != 0) _ = linux.fcntl(fd, linux.F.SETFL, SOCK.NONBLOCK);
}

const descriptor_flags: c_int = SOCK.CLOEXEC | SOCK.NONBLOCK;

pub fn socket(domain: c_int, kind: c_int, protocol: c_int) callconv(.c) c_int {
    var r = socketcall(.socket, false, .{ domain, kind, protocol });
    if ((r == failure(.INVAL) or r == failure(.PROTONOSUPPORT)) and kind & descriptor_flags != 0) {
        r = socketcall(.socket, false, .{ domain, kind & ~descriptor_flags, protocol });
        if (r >= 0) setDescriptorFlags(@intCast(r), kind);
    }
    return resultInt(r);
}

fn socketpair(domain: c_int, kind: c_int, protocol: c_int, fds: *[2]c_int) callconv(.c) c_int {
    var r = socketcall(.socketpair, false, .{ domain, kind, protocol, fds });
    if ((r == failure(.INVAL) or r == failure(.PROTONOSUPPORT)) and kind & descriptor_flags != 0) {
        r = socketcall(.socketpair, false, .{ domain, kind & ~descriptor_flags, protocol, fds });
        if (r >= 0) for (fds) |fd| setDescriptorFlags(fd, kind);
    }
    return resultInt(r);
}

fn accept(fd: c_int, noalias addr: ?*SockAddrAny, noalias len: ?*socklen_t) callconv(.c) c_int {
    return resultInt(socketcall(.accept, true, .{ fd, addr, len }));
}

fn accept4(fd: c_int, noalias addr: ?*SockAddrAny, noalias len: ?*socklen_t, flags: c_int) callconv(.c) c_int {
    if (flags == 0) return accept(fd, addr, len);
    const r = socketcall(.accept4, true, .{ fd, addr, len, flags });
    if (r != failure(.NOSYS) and r != failure(.INVAL)) return resultInt(r);
    if (flags & ~descriptor_flags != 0) return resultInt(failure(.INVAL));
    const new = accept(fd, addr, len);
    if (new >= 0) setDescriptorFlags(new, flags);
    return new;
}

pub fn bind(fd: c_int, addr: *const SockAddrAny, len: socklen_t) callconv(.c) c_int {
    return resultInt(socketcall(.bind, false, .{ fd, addr, len }));
}

pub fn connect(fd: c_int, addr: *const SockAddrAny, len: socklen_t) callconv(.c) c_int {
    return resultInt(socketcall(.connect, true, .{ fd, addr, len }));
}

fn listen(fd: c_int, backlog: c_int) callconv(.c) c_int {
    return resultInt(socketcall(.listen, false, .{ fd, backlog }));
}

fn shutdown(fd: c_int, how: c_int) callconv(.c) c_int {
    return resultInt(socketcall(.shutdown, false, .{ fd, how }));
}

fn getpeername(fd: c_int, noalias addr: *SockAddrAny, noalias len: *socklen_t) callconv(.c) c_int {
    return resultInt(socketcall(.getpeername, false, .{ fd, addr, len }));
}

pub fn getsockname(fd: c_int, noalias addr: *SockAddrAny, noalias len: *socklen_t) callconv(.c) c_int {
    return resultInt(socketcall(.getsockname, false, .{ fd, addr, len }));
}

fn sockatmark(fd: c_int) callconv(.c) c_int {
    const SIOCATMARK: c_int = if (builtin.cpu.arch.isMips()) 0x40047307 else 0x8905;
    var at_mark: c_int = undefined;
    if (result(common.syscall(.ioctl, false, .{ fd, SIOCATMARK, &at_mark })) < 0) return -1;
    return at_mark;
}

pub fn recv(fd: c_int, buf: ?*anyopaque, len: usize, flags: c_int) callconv(.c) isize {
    return recvfrom(fd, buf, len, flags, null, null);
}

fn recvfrom(
    fd: c_int,
    noalias buf: ?*anyopaque,
    len: usize,
    flags: c_int,
    noalias addr: ?*SockAddrAny,
    noalias addr_len: ?*socklen_t,
) callconv(.c) isize {
    return result(socketcall(.recvfrom, true, .{ fd, buf, len, flags, addr, addr_len }));
}

pub fn send(fd: c_int, buf: ?*const anyopaque, len: usize, flags: c_int) callconv(.c) isize {
    return sendto(fd, buf, len, flags, null, 0);
}

pub fn sendto(
    fd: c_int,
    buf: ?*const anyopaque,
    len: usize,
    flags: c_int,
    addr: ?*const SockAddrAny,
    addr_len: socklen_t,
) callconv(.c) isize {
    return result(socketcall(.sendto, true, .{ fd, buf, len, flags, addr, addr_len }));
}

// Options with a time in them. Kernels before 5.1 know only the old numbers, with the old layout, on 32-bit processors.

fn oldOption(level: c_int, option: c_int) ?struct { number: c_int, has_time: bool } {
    if (so.TIMESTAMP == so.TIMESTAMP_OLD or level != so.SOL_SOCKET) return null;
    return switch (option) {
        so.RCVTIMEO => .{ .number = so.RCVTIMEO_OLD, .has_time = true },
        so.SNDTIMEO => .{ .number = so.SNDTIMEO_OLD, .has_time = true },
        so.TIMESTAMP => .{ .number = so.TIMESTAMP_OLD, .has_time = false },
        so.TIMESTAMPNS => .{ .number = so.TIMESTAMPNS_OLD, .has_time = false },
        else => null,
    };
}

fn getsockopt(fd: c_int, level: c_int, option: c_int, noalias value: ?*anyopaque, noalias len: *socklen_t) callconv(.c) c_int {
    const r = socketcall(.getsockopt, false, .{ fd, level, option, value, len });
    if (r != failure(.NOPROTOOPT)) return resultInt(r);
    const old = oldOption(level, option) orelse return resultInt(r);
    if (!old.has_time) return resultInt(socketcall(.getsockopt, false, .{ fd, level, old.number, value, len }));

    if (len.* < @sizeOf(Timeval)) return resultInt(failure(.INVAL));
    var time: [2]c_long = undefined;
    var time_len: socklen_t = @sizeOf(@TypeOf(time));
    const again = socketcall(.getsockopt, false, .{ fd, level, old.number, &time, &time_len });
    if (again < 0) return resultInt(again);
    const tv: *align(1) Timeval = @ptrCast(value.?);
    tv.* = .{ .sec = time[0], .usec = time[1] };
    len.* = @sizeOf(Timeval);
    return resultInt(again);
}

pub fn setsockopt(fd: c_int, level: c_int, option: c_int, value: ?*const anyopaque, len: socklen_t) callconv(.c) c_int {
    const r = socketcall(.setsockopt, false, .{ fd, level, option, value, len });
    if (r != failure(.NOPROTOOPT)) return resultInt(r);
    const old = oldOption(level, option) orelse return resultInt(r);
    if (!old.has_time) return resultInt(socketcall(.setsockopt, false, .{ fd, level, old.number, value, len }));

    if (len < @sizeOf(Timeval)) return resultInt(failure(.INVAL));
    const tv: *align(1) const Timeval = @ptrCast(value.?);
    const seconds = std.math.cast(i32, tv.sec) orelse return resultInt(failure(.OPNOTSUPP));
    const time = [2]c_long{ seconds, clamp(tv.usec) };
    return resultInt(socketcall(.setsockopt, false, .{ fd, level, old.number, &time, @sizeOf(@TypeOf(time)) }));
}

fn clamp(x: i64) i32 {
    return std.math.lossyCast(i32, x);
}

// Control messages

const CmsgHdr = if (!long64) extern struct {
    len: socklen_t,
    level: c_int,
    kind: c_int,
} else if (builtin.cpu.arch.endian() == .big) extern struct {
    pad1: c_int,
    len: socklen_t,
    level: c_int,
    kind: c_int,
} else extern struct {
    len: socklen_t,
    pad1: c_int,
    level: c_int,
    kind: c_int,
};

/// `CMSG_SPACE`
fn cmsgSpace(len: usize) usize {
    return std.mem.alignForward(usize, len, @sizeOf(usize)) + @sizeOf(CmsgHdr);
}

/// `CMSG_FIRSTHDR`
fn firstCmsg(msg: *const MsgHdr) ?*CmsgHdr {
    if (msg.controllen < @sizeOf(CmsgHdr)) return null;
    return @ptrCast(@alignCast(msg.control));
}

/// `CMSG_NXTHDR`
fn nextCmsg(msg: *const MsgHdr, cmsg: *CmsgHdr) ?*CmsgHdr {
    if (cmsg.len < @sizeOf(CmsgHdr)) return null;
    const step = std.mem.alignForward(usize, cmsg.len, @sizeOf(usize));
    const left = @intFromPtr(msg.control) + msg.controllen - @intFromPtr(cmsg);
    if (step + @sizeOf(CmsgHdr) >= left) return null;
    return @ptrFromInt(@intFromPtr(cmsg) + step);
}

fn cmsgData(cmsg: *CmsgHdr) [*]u8 {
    return @as([*]u8, @ptrCast(cmsg)) + @sizeOf(CmsgHdr);
}

/// Adds a 64-bit time stamp to a message of a kernel that only knows 32-bit ones. `size` is the room for control
/// messages that the caller had given.
fn convertScmTimestamps(msg: *MsgHdr, size: socklen_t) void {
    if (so.TIMESTAMP == so.TIMESTAMP_OLD) return;
    if (msg.control == null or msg.controllen == 0) return;

    var kind: c_int = 0;
    var stamp: [2]i64 = undefined;
    var last: ?*CmsgHdr = null;
    var it = firstCmsg(msg);
    while (it) |cmsg| : (it = nextCmsg(msg, cmsg)) {
        last = cmsg;
        if (cmsg.level != so.SOL_SOCKET) continue;
        switch (cmsg.kind) {
            so.TIMESTAMP_OLD => {
                if (kind != 0) continue;
                kind = so.TIMESTAMP;
            },
            so.TIMESTAMPNS_OLD => kind = so.TIMESTAMPNS,
            else => continue,
        }
        const old: *align(1) const [2]c_long = @ptrCast(cmsgData(cmsg));
        stamp = .{ old[0], old[1] };
    }
    const end = last orelse return;
    if (kind == 0) return;

    const space = comptime cmsgSpace(@sizeOf(@TypeOf(stamp)));
    if (space > size -% msg.controllen) {
        msg.flags |= common.MSG.CTRUNC;
        return;
    }
    msg.controllen += space;
    const cmsg = nextCmsg(msg, end) orelse return;
    cmsg.level = so.SOL_SOCKET;
    cmsg.kind = kind;
    cmsg.len = @sizeOf(CmsgHdr) + @sizeOf(@TypeOf(stamp));
    @memcpy(cmsgData(cmsg)[0..@sizeOf(@TypeOf(stamp))], std.mem.asBytes(&stamp));
}

pub fn recvmsg(fd: c_int, msg: *MsgHdr, flags: c_int) callconv(.c) isize {
    const size = msg.controllen;
    if (!long64) {
        const r = result(socketcall(.recvmsg, true, .{ fd, msg, flags }));
        if (r >= 0) convertScmTimestamps(msg, size);
        return r;
    }
    var copy = msg.*;
    copy.pad1 = 0;
    copy.pad2 = 0;
    const r = result(socketcall(.recvmsg, true, .{ fd, &copy, flags }));
    msg.* = copy;
    return r;
}

fn recvmmsg(fd: c_int, msgs: [*]MMsgHdr, count: c_uint, flags: c_uint, timeout: ?*Timespec) callconv(.c) c_int {
    if (long64) for (msgs[0..count]) |*msg| {
        msg.hdr.pad1 = 0;
        msg.hdr.pad2 = 0;
    };
    if (!@hasField(linux.SYS, "recvmmsg_time64"))
        return resultInt(common.syscall(.recvmmsg, true, .{ fd, msgs, count, flags, timeout }));

    var time64: [2]i64 = undefined;
    if (timeout) |t| time64 = .{ t.sec, t.nsec };
    const time64_ptr: ?*[2]i64 = if (timeout != null) &time64 else null;
    const r = common.syscall(.recvmmsg_time64, true, .{ fd, msgs, count, flags, time64_ptr });
    if (!@hasField(linux.SYS, "recvmmsg") or r != failure(.NOSYS)) return resultInt(r);

    var sizes: [linux.IOV_MAX]socklen_t = undefined;
    const n = @min(count, sizes.len);
    for (sizes[0..n], msgs[0..n]) |*size, *msg| size.* = msg.hdr.controllen;
    var time32: [2]c_long = undefined;
    if (timeout) |t| time32 = .{ clamp(t.sec), t.nsec };
    const time32_ptr: ?*[2]c_long = if (timeout != null) &time32 else null;
    const old = common.syscall(.recvmmsg, true, .{ fd, msgs, n, flags, time32_ptr });
    if (old > 0) {
        const received: usize = @intCast(old);
        for (sizes[0..received], msgs[0..received]) |size, *msg| convertScmTimestamps(&msg.hdr, size);
    }
    return resultInt(old);
}

/// Kernels before 2.6.38 allow 255 descriptors in an SCM_RIGHTS message, newer ones 253.
const max_control = std.mem.alignForward(usize, cmsgSpace(255 * @sizeOf(c_int)) + 1, @sizeOf(CmsgHdr));

pub fn sendmsg(fd: c_int, msg: ?*const MsgHdr, flags: c_int) callconv(.c) isize {
    if (!long64) return result(socketcall(.sendmsg, true, .{ fd, msg, flags }));
    const orig = msg orelse return result(socketcall(.sendmsg, true, .{ fd, msg, flags }));

    var copy = orig.*;
    copy.pad1 = 0;
    copy.pad2 = 0;
    var control: [max_control]u8 align(@alignOf(usize)) = undefined;
    if (copy.controllen != 0) {
        if (copy.controllen > control.len) return result(failure(.NOMEM));
        @memcpy(control[0..copy.controllen], orig.control.?[0..copy.controllen]);
        copy.control = &control;
        var it = firstCmsg(&copy);
        while (it) |cmsg| : (it = nextCmsg(&copy, cmsg)) cmsg.pad1 = 0;
    }
    return result(socketcall(.sendmsg, true, .{ fd, &copy, flags }));
}

fn sendmmsg(fd: c_int, msgs: [*]MMsgHdr, count: c_uint, flags: c_uint) callconv(.c) c_int {
    if (!long64) return resultInt(common.syscall(.sendmmsg, true, .{ fd, msgs, count, flags }));

    // The system call cannot be used: the kernel reads padding, in control messages too, that the caller need not
    // have cleared and that cannot be cleared in place.
    const n = @min(count, linux.IOV_MAX);
    for (msgs[0..n], 0..) |*msg, i| {
        const r = sendmsg(fd, &msg.hdr, @bitCast(flags));
        if (r < 0) return if (i == 0) -1 else @intCast(i);
        msg.len = @intCast(r);
    }
    return @intCast(n);
}

test "control messages" {
    // Two messages, one with a length that is not a multiple of a word.
    var control: [64]u8 align(@alignOf(usize)) = @splat(0);
    var msg: MsgHdr = .{ .control = &control, .controllen = @intCast(2 * cmsgSpace(5) + 1) };
    const first = firstCmsg(&msg).?;
    first.len = @sizeOf(CmsgHdr) + 5;
    const second = nextCmsg(&msg, first).?;
    try std.testing.expectEqual(cmsgSpace(5), @intFromPtr(second) - @intFromPtr(first));
    second.len = @sizeOf(CmsgHdr) + 5;
    try std.testing.expectEqual(null, nextCmsg(&msg, second));
}
