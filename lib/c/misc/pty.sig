//! Pseudo terminals.

const builtin = @import("builtin");
const std = @import("std");

const symbol = @import("../../c.sig").symbol;

const sys = @import("../sys/call.sig");
const termios = @import("../termios.sig");
const T = sys.T;
const call = sys.call;

extern "c" fn open([*:0]const u8, c_int, ...) c_int;
extern "c" fn pipe2(*[2]c_int, c_int) c_int;
extern "c" fn dup2(c_int, c_int) c_int;
extern "c" fn setsid() c_int;
extern "c" fn fork() c_int;
extern "c" fn _exit(c_int) noreturn;
extern "c" fn waitpid(c_int, *c_int, c_int) c_int;
extern "c" fn pthread_setcancelstate(c_int, ?*c_int) c_int;
extern "c" fn pthread_sigmask(c_int, ?*const sys.SigSet, ?*sys.SigSet) c_int;
extern "c" fn sigfillset(*sys.SigSet) c_int;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&posix_openpt, "posix_openpt");
        symbol(&grantpt, "grantpt");
        symbol(&unlockpt, "unlockpt");
        symbol(&ptsname, "ptsname");
        symbol(&ptsname_r, "ptsname_r");
        symbol(&ptsname_r, "__ptsname_r");
        symbol(&openpty, "openpty");
        symbol(&login_tty, "login_tty");
        symbol(&forkpty, "forkpty");
    }
}

const disable_cancel = 1;
const multiplexer = "/dev/ptmx";

/// Room for the name of every terminal.
const Name = [20]u8;

/// Writes the name of a terminal. The result is its length without the 0.
fn writeName(buf: *Name, number: c_uint) usize {
    const start = "/dev/pts/";
    buf[0..start.len].* = start.*;
    var end = start.len + 1;
    var left = number / 10;
    while (left != 0) : (left /= 10) end += 1;
    buf[end] = 0;
    left = number;
    var at = end;
    while (at != start.len) : (left /= 10) {
        at -= 1;
        buf[at] = @intCast('0' + left % 10);
    }
    return end;
}

fn posix_openpt(flags: c_int) callconv(.c) c_int {
    const r = open(multiplexer, flags);
    if (r < 0 and sys.errnoIs(.NOSPC)) sys.setErrno(.AGAIN);
    return r;
}

fn grantpt(_: c_int) callconv(.c) c_int {
    return 0;
}

fn unlockpt(fd: c_int) callconv(.c) c_int {
    const locked: c_int = 0;
    return sys.int(call(.ioctl, .{ fd, T.IOCSPTLCK, &locked }));
}

fn ptsname_r(fd: c_int, buf: ?[*]u8, size: usize) callconv(.c) c_int {
    var number: c_uint = undefined;
    const r = call(.ioctl, .{ fd, T.IOCGPTN, &number });
    if (r != 0) return @intCast(-r);

    var name: Name = undefined;
    const len = writeName(&name, number);
    const to = buf orelse return @backingInt(sys.E.RANGE);
    if (len < size) {
        @memcpy(to[0 .. len + 1], name[0 .. len + 1]);
        return 0;
    }
    if (size != 0) {
        @memcpy(to[0 .. size - 1], name[0 .. size - 1]);
        to[size - 1] = 0;
    }
    return @backingInt(sys.E.RANGE);
}

var shared_name: Name = undefined;

fn ptsname(fd: c_int) callconv(.c) ?[*:0]u8 {
    const err = ptsname_r(fd, &shared_name, shared_name.len);
    if (err != 0) {
        std.c._errno().* = err;
        return null;
    }
    return @ptrCast(&shared_name);
}

fn openpty(
    master: *c_int,
    slave: *c_int,
    name: ?*Name,
    settings: ?*const termios.Termios,
    size: ?*const sys.Winsize,
) callconv(.c) c_int {
    const m = open(multiplexer, sys.O.RDWR | sys.O.NOCTTY);
    if (m < 0) return -1;
    var state: c_int = undefined;
    _ = pthread_setcancelstate(disable_cancel, &state);
    defer _ = pthread_setcancelstate(state, null);

    const s = openSlave(m, name);
    if (s < 0) {
        _ = call(.close, .{m});
        return -1;
    }
    if (settings) |t| _ = termios.tcsetattr(s, 0, t);
    if (size) |ws| _ = termios.tcsetwinsize(s, ws);
    master.* = m;
    slave.* = s;
    return 0;
}

fn openSlave(master: c_int, name: ?*Name) c_int {
    if (unlockpt(master) != 0) return -1;
    var number: c_uint = undefined;
    if (sys.int(call(.ioctl, .{ master, T.IOCGPTN, &number })) != 0) return -1;
    var own: Name = undefined;
    const to = name orelse &own;
    _ = writeName(to, number);
    return open(@ptrCast(to), sys.O.RDWR | sys.O.NOCTTY);
}

fn login_tty(fd: c_int) callconv(.c) c_int {
    _ = setsid();
    if (sys.int(call(.ioctl, .{ fd, T.IOCSCTTY, null })) != 0) return -1;
    for (0..3) |to| _ = dup2(fd, @intCast(to));
    if (fd > 2) _ = call(.close, .{fd});
    return 0;
}

fn forkpty(
    master: *c_int,
    name: ?*Name,
    settings: ?*const termios.Termios,
    size: ?*const sys.Winsize,
) callconv(.c) c_int {
    var m: c_int = undefined;
    var s: c_int = undefined;
    if (openpty(&m, &s, name, settings, size) < 0) return -1;

    const mips = builtin.cpu.arch.isMips();
    const block = if (mips) 1 else 0;
    const setmask = if (mips) 3 else 2;
    var all: sys.SigSet = undefined;
    var old: sys.SigSet = undefined;
    var state: c_int = undefined;
    _ = sigfillset(&all);
    _ = pthread_sigmask(block, &all, &old);
    _ = pthread_setcancelstate(disable_cancel, &state);
    defer {
        _ = pthread_setcancelstate(state, null);
        _ = pthread_sigmask(setmask, &old, null);
    }

    const pid = forkWithTerminal(m, s);
    if (pid > 0) master.* = m else if (pid < 0) _ = call(.close, .{m});
    return pid;
}

/// The new process says over a pipe when it does not get its terminal.
fn forkWithTerminal(m: c_int, s: c_int) c_int {
    var ends: [2]c_int = undefined;
    if (pipe2(&ends, sys.O.CLOEXEC) != 0) {
        _ = call(.close, .{s});
        return -1;
    }
    const pid = fork();
    if (pid == 0) {
        _ = call(.close, .{m});
        _ = call(.close, .{ends[0]});
        if (login_tty(s) != 0) {
            _ = call(.write, .{ ends[1], std.c._errno(), @sizeOf(c_int) });
            _exit(127);
        }
        _ = call(.close, .{ends[1]});
        return 0;
    }
    _ = call(.close, .{s});
    _ = call(.close, .{ends[1]});
    defer _ = call(.close, .{ends[0]});
    var err: c_int = 0;
    if (call(.read, .{ ends[0], &err, @sizeOf(c_int) }) > 0) {
        var status: c_int = undefined;
        _ = waitpid(pid, &status, 0);
        std.c._errno().* = err;
        return -1;
    }
    return pid;
}

test writeName {
    var buf: Name = undefined;
    try std.testing.expectEqual(10, writeName(&buf, 0));
    try std.testing.expectEqualStrings("/dev/pts/0", std.mem.sliceTo(&buf, 0));
    try std.testing.expectEqual(13, writeName(&buf, 1048));
    try std.testing.expectEqualStrings("/dev/pts/1048", std.mem.sliceTo(&buf, 0));
}
