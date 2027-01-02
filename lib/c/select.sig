//! musl's `select` folder: waiting for files. All four are cancellation points.

const builtin = @import("builtin");
const std = @import("std");

const symbol = @import("../c.sig").symbol;

const sys = @import("sys/call.sig");
const Timespec = sys.Timespec;
const Timeval = sys.Timeval;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&poll, "poll");
        symbol(&ppoll, sys.timeName("ppoll", "__ppoll_time64"));
        symbol(&select, sys.timeName("select", "__select_time64"));
        symbol(&pselect, sys.timeName("pselect", "__pselect_time64"));
    }
}

const FdSet = opaque {};
const PollFd = opaque {};

const Ppoll = sys.Timed("ppoll", "ppoll_time64");
/// Also for `select`, whose own system call is not on every processor.
const Pselect = sys.Timed("pselect6", "pselect6_time64");

fn poll(fds: ?*PollFd, n: c_ulong, timeout: c_int) callconv(.c) c_int {
    if (comptime sys.has("poll")) return sys.int(sys.cancel(.poll, .{ fds, n, timeout }));
    if (timeout < 0) return ppoll(fds, n, null, null);
    return ppoll(fds, n, &.{ .sec = @divTrunc(timeout, 1000), .nsec = @rem(timeout, 1000) * 1000000 }, null);
}

fn ppoll(fds: ?*PollFd, n: c_ulong, timeout: ?*const Timespec, mask: ?*const sys.SigSet) callconv(.c) c_int {
    return sys.int(sys.timedWait(Ppoll, .{ fds, n }, timeout, .{ mask, sys.sigset_size }));
}

fn pselect(
    n: c_int,
    noalias rfds: ?*FdSet,
    noalias wfds: ?*FdSet,
    noalias efds: ?*FdSet,
    noalias timeout: ?*const Timespec,
    noalias mask: ?*const sys.SigSet,
) callconv(.c) c_int {
    const data: [2]sys.Arg = .{ @intFromPtr(mask), sys.sigset_size };
    return sys.int(sys.timedWait(Pselect, .{ n, rfds, wfds, efds }, timeout, .{&data}));
}

fn select(
    n: c_int,
    noalias rfds: ?*FdSet,
    noalias wfds: ?*FdSet,
    noalias efds: ?*FdSet,
    noalias timeout: ?*const Timeval,
) callconv(.c) c_int {
    const tv = timeout orelse return pselect(n, rfds, wfds, efds, null, null);
    const time = toTimespec(tv.*) orelse return sys.fail(.INVAL);
    return pselect(n, rfds, wfds, efds, &time, null);
}

/// Null for a time below 0. More than a second of microseconds is allowed; too great a time
/// becomes the greatest.
fn toTimespec(tv: Timeval) ?Timespec {
    if (tv.sec < 0 or tv.usec < 0) return null;
    const sec = std.math.add(c_longlong, tv.sec, @divTrunc(tv.usec, 1000000)) catch
        return .{ .sec = std.math.maxInt(c_longlong), .nsec = 999999999 };
    return .{ .sec = sec, .nsec = @intCast(@rem(tv.usec, 1000000) * 1000) };
}

test toTimespec {
    const max = std.math.maxInt(c_longlong);
    try std.testing.expectEqual(null, toTimespec(.{ .sec = 0, .usec = -1 }));
    try std.testing.expectEqual(Timespec{ .sec = 3, .nsec = 500000000 }, toTimespec(.{ .sec = 1, .usec = 2500000 }).?);
    try std.testing.expectEqual(Timespec{ .sec = max, .nsec = 999999999 }, toTimespec(.{ .sec = max, .usec = 1000000 }).?);
    try std.testing.expectEqual(Timespec{ .sec = max, .nsec = 1000 }, toTimespec(.{ .sec = max, .usec = 1 }).?);
}
