const builtin = @import("builtin");

const std = @import("std");
const linux = std.os.linux;
const off_t = linux.off_t;

const symbol = @import("../c.sig").symbol;
const errno = @import("../c.sig").errno;

const sys = @import("sys/call.sig");
const F = sys.F;
const O = sys.O;
const call = sys.call;
const neg = sys.neg;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&fallocateLinux, "fallocate");
        symbol(&posix_fadviseLinux, "posix_fadvise");
        symbol(&posix_fallocateLinux, "posix_fallocate");
        symbol(&teeLinux, "tee");

        symbol(&creat, "creat");
        symbol(&open, "open");
        symbol(&openat, "openat");
        symbol(&fcntl, "fcntl");
    }
}

fn fallocateLinux(fd: c_int, mode: c_int, offset: off_t, len: off_t) callconv(.c) c_int {
    return errno(linux.fallocate(fd, @bitCast(mode), offset, len));
}

fn posix_fadviseLinux(fd: c_int, offset: off_t, len: off_t, advice: c_int) callconv(.c) c_int {
    return errorNumber(linux.fadvise(fd, offset, len, @as(c_uint, @bitCast(advice))));
}

fn posix_fallocateLinux(fd: c_int, offset: off_t, len: off_t) callconv(.c) c_int {
    return errorNumber(linux.fallocate(fd, 0, offset, len));
}

/// These functions return the error and leave `errno` alone.
fn errorNumber(r: usize) c_int {
    return @intCast(-@as(isize, @bitCast(r)));
}

fn teeLinux(src: c_int, dest: c_int, len: usize, flags: c_uint) callconv(.c) isize {
    return sys.ret(call(.tee, .{ src, dest, len, flags }));
}

/// `creat`, `open` and `openat` are cancellation points.
fn creat(path: [*:0]const u8, mode: c_uint) callconv(.c) c_int {
    return openFile(path, O.CREAT | O.WRONLY | O.TRUNC, mode);
}

fn hasMode(flags: c_int) bool {
    return flags & O.CREAT != 0 or flags & O.TMPFILE == O.TMPFILE;
}

fn openFile(path: [*:0]const u8, flags: c_int, mode: c_uint) c_int {
    const r = if (comptime sys.has("open"))
        sys.cancel(.open, .{ path, flags | O.LARGEFILE, mode })
    else
        sys.cancel(.openat, .{ sys.AT.FDCWD, path, flags | O.LARGEFILE, mode });
    // Old systems ignore the flag.
    if (r >= 0 and flags & O.CLOEXEC != 0) _ = call(sys.nr.fcntl, .{ r, F.SETFD, sys.FD_CLOEXEC });
    return sys.int(r);
}

fn open(path: [*:0]const u8, flags: c_int, ...) callconv(.c) c_int {
    var mode: c_uint = 0;
    if (hasMode(flags)) {
        var ap = @cVaStart();
        mode = @cVaArg(&ap, c_uint);
        @cVaEnd(&ap);
    }
    return openFile(path, flags, mode);
}

fn openat(fd: c_int, path: [*:0]const u8, flags: c_int, ...) callconv(.c) c_int {
    var mode: c_uint = 0;
    if (hasMode(flags)) {
        var ap = @cVaStart();
        mode = @cVaArg(&ap, c_uint);
        @cVaEnd(&ap);
    }
    return sys.int(sys.cancel(.openat, .{ fd, path, flags | O.LARGEFILE, mode }));
}

const Owner = extern struct { type: c_int, pid: c_int };

fn fcntl(fd: c_int, cmd: c_int, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    var arg = @cVaArg(&ap, c_ulong);
    @cVaEnd(&ap);
    const number = sys.nr.fcntl;

    switch (cmd) {
        F.SETFL => arg |= O.LARGEFILE,
        F.SETLKW => return sys.int(sys.cancel(number, .{ fd, cmd, arg })),
        F.GETOWN => {
            // The older command cannot tell a group from an error.
            var owner: Owner = undefined;
            const r = call(number, .{ fd, F.GETOWN_EX, &owner });
            if (r == neg(.INVAL)) return @intCast(call(number, .{ fd, cmd, arg }));
            if (r != 0) return sys.int(r);
            const of_group = 2;
            return if (owner.type == of_group) -owner.pid else owner.pid;
        },
        F.DUPFD_CLOEXEC => {
            var r = call(number, .{ fd, F.DUPFD_CLOEXEC, arg });
            if (r != neg(.INVAL)) {
                if (r >= 0) _ = call(number, .{ r, F.SETFD, sys.FD_CLOEXEC });
                return sys.int(r);
            }
            // Was it the number, or does the system not know the command?
            r = call(number, .{ fd, F.DUPFD_CLOEXEC, 0 });
            if (r != neg(.INVAL)) {
                if (r >= 0) _ = call(.close, .{r});
                return sys.fail(.INVAL);
            }
            r = call(number, .{ fd, F.DUPFD, arg });
            if (r >= 0) _ = call(number, .{ r, F.SETFD, sys.FD_CLOEXEC });
            return sys.int(r);
        },
        else => {},
    }
    return sys.int(call(number, .{ fd, cmd, arg }));
}
