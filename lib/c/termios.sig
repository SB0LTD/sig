//! musl's `termios` folder: the settings of terminals.

const builtin = @import("builtin");
const arch = builtin.cpu.arch;

const std = @import("std");

const symbol = @import("../c.sig").symbol;

const sys = @import("sys/call.sig");
const T = sys.T;
const call = sys.call;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&cfgetospeed, "cfgetospeed");
        symbol(&cfgetospeed, "cfgetispeed");
        symbol(&cfsetospeed, "cfsetospeed");
        symbol(&cfsetospeed, "cfsetspeed");
        symbol(&cfsetispeed, "cfsetispeed");
        symbol(&cfmakeraw, "cfmakeraw");

        symbol(&tcgetattr, "tcgetattr");
        symbol(&tcsetattr, "tcsetattr");
        symbol(&tcgetwinsize, "tcgetwinsize");
        symbol(&tcsetwinsize, "tcsetwinsize");
        symbol(&tcgetsid, "tcgetsid");
        symbol(&tcdrain, "tcdrain");
        symbol(&tcflow, "tcflow");
        symbol(&tcflush, "tcflush");
        symbol(&tcsendbreak, "tcsendbreak");
    }
}

pub const Termios = if (arch.isPowerpc()) extern struct {
    iflag: c_uint,
    oflag: c_uint,
    cflag: c_uint,
    lflag: c_uint,
    cc: [19]u8,
    line: u8,
    ispeed: c_uint,
    ospeed: c_uint,
} else extern struct {
    iflag: c_uint,
    oflag: c_uint,
    cflag: c_uint,
    lflag: c_uint,
    line: u8,
    cc: [32]u8,
    ispeed: c_uint,
    ospeed: c_uint,
};

/// The bits of the flags that the functions here change.
const Bits = struct {
    /// IGNBRK, BRKINT, PARMRK, ISTRIP, INLCR, IGNCR and ICRNL are the same everywhere.
    input: c_uint = 0o753,
    ixon: c_uint,
    opost: c_uint = 1,
    /// ECHO, ECHONL, ICANON, ISIG, IEXTEN.
    local: c_uint,
    csize: c_uint,
    cs8: c_uint,
    parenb: c_uint,
    speed: c_uint,
    vmin: usize,
    vtime: usize,
};
const bits: Bits = if (arch.isPowerpc()) .{
    .ixon = 0o1000,
    .local = 0x8 | 0x10 | 0x100 | 0x80 | 0x400,
    .csize = 0o1400,
    .cs8 = 0o1400,
    .parenb = 0o10000,
    .speed = 0o377,
    .vmin = 5,
    .vtime = 7,
} else .{
    .ixon = 0o2000,
    .local = 0o10 | 0o100 | 0o2 | 0o1 | @as(c_uint, if (arch.isMips()) 0o400 else 0o100000),
    .csize = 0o60,
    .cs8 = 0o60,
    .parenb = 0o400,
    .speed = 0o10017,
    .vmin = if (arch.isMips()) 4 else 6,
    .vtime = 5,
};

/// There is one speed, for both directions.
fn cfgetospeed(t: *const Termios) callconv(.c) c_uint {
    return t.cflag & bits.speed;
}

fn cfsetospeed(t: *Termios, speed: c_uint) callconv(.c) c_int {
    if (speed & ~bits.speed != 0) return sys.fail(.INVAL);
    t.cflag = (t.cflag & ~bits.speed) | speed;
    return 0;
}

fn cfsetispeed(t: *Termios, speed: c_uint) callconv(.c) c_int {
    return if (speed != 0) cfsetospeed(t, speed) else 0;
}

fn cfmakeraw(t: *Termios) callconv(.c) void {
    t.iflag &= ~(bits.input | bits.ixon);
    t.oflag &= ~bits.opost;
    t.lflag &= ~bits.local;
    t.cflag = (t.cflag & ~(bits.csize | bits.parenb)) | bits.cs8;
    t.cc[bits.vmin] = 1;
    t.cc[bits.vtime] = 0;
}

fn tcgetattr(fd: c_int, t: *Termios) callconv(.c) c_int {
    return sys.int(call(.ioctl, .{ fd, T.CGETS, t }));
}

pub fn tcsetattr(fd: c_int, when: c_int, t: *const Termios) callconv(.c) c_int {
    if (when < 0 or when > 2) return sys.fail(.INVAL);
    return sys.int(call(.ioctl, .{ fd, T.CSETS + when, t }));
}

fn tcgetwinsize(fd: c_int, size: *sys.Winsize) callconv(.c) c_int {
    return sys.int(call(.ioctl, .{ fd, T.IOCGWINSZ, size }));
}

pub fn tcsetwinsize(fd: c_int, size: *const sys.Winsize) callconv(.c) c_int {
    return sys.int(call(.ioctl, .{ fd, T.IOCSWINSZ, size }));
}

fn tcgetsid(fd: c_int) callconv(.c) c_int {
    var sid: c_int = undefined;
    if (sys.int(call(.ioctl, .{ fd, T.IOCGSID, &sid })) < 0) return -1;
    return sid;
}

/// A cancellation point.
fn tcdrain(fd: c_int) callconv(.c) c_int {
    return sys.int(sys.cancel(.ioctl, .{ fd, T.CSBRK, 1 }));
}

fn tcflow(fd: c_int, action: c_int) callconv(.c) c_int {
    return sys.int(call(.ioctl, .{ fd, T.CXONC, action }));
}

fn tcflush(fd: c_int, queue: c_int) callconv(.c) c_int {
    return sys.int(call(.ioctl, .{ fd, T.CFLSH, queue }));
}

/// What a duration other than 0 means is up to the library: nothing.
fn tcsendbreak(fd: c_int, _: c_int) callconv(.c) c_int {
    return sys.int(call(.ioctl, .{ fd, T.CSBRK, 0 }));
}

test cfmakeraw {
    var t = std.mem.zeroes(Termios);
    t.iflag = ~@as(c_uint, 0);
    t.cflag = 0o17;
    cfmakeraw(&t);
    try std.testing.expectEqual(0, t.iflag & 0o753);
    try std.testing.expectEqual(1, t.cc[bits.vmin]);
    try std.testing.expectEqual(bits.cs8, t.cflag & bits.csize);
    try std.testing.expectEqual(0o17, cfgetospeed(&t));
    try std.testing.expectEqual(0, cfsetospeed(&t, 0o15));
    try std.testing.expectEqual(0o15, cfgetospeed(&t));
}
