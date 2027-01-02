const builtin = @import("builtin");

const std = @import("std");
const linux = std.os.linux;

const symbol = @import("../c.sig").symbol;
const errno = @import("../c.sig").errno;

const sys = @import("sys/call.sig");
const call = sys.call;
const cancel = sys.cancel;
const has = sys.has;
const neg = sys.neg;
const Iovec = sys.Iovec;

extern "c" fn __block_all_sigs(?*anyopaque) void;
extern "c" fn __restore_sigs(*anyopaque) void;
extern "c" fn __synccall(*const fn (*anyopaque) callconv(.c) void, *anyopaque) void;
extern "c" fn getenv([*:0]const u8) ?[*:0]u8;
extern "c" fn strdup([*:0]const u8) ?[*:0]u8;
extern "c" fn getpriority(c_int, c_uint) c_int;
extern "c" fn setpriority(c_int, c_uint, c_int) c_int;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&_exit, "_exit");

        symbol(&accessLinux, "access");
        symbol(&acctLinux, "acct");
        symbol(&chdirLinux, "chdir");
        symbol(&chownLinux, "chown");
        symbol(&close, "close");
        symbol(&posix_close, "posix_close");
        symbol(&fchownatLinux, "fchownat");
        symbol(&lchownLinux, "lchown");
        symbol(&chrootLinux, "chroot");
        symbol(&ctermidLinux, "ctermid");
        symbol(&dupLinux, "dup");
        symbol(&dup2Linux, "dup2");
        symbol(&dup3Linux, "dup3");
        symbol(&dup3Linux, "__dup3");

        symbol(&getegidLinux, "getegid");
        symbol(&geteuidLinux, "geteuid");
        symbol(&getgidLinux, "getgid");
        symbol(&getgroupsLinux, "getgroups");
        symbol(&getpgidLinux, "getpgid");
        symbol(&getpgrpLinux, "getpgrp");
        symbol(&setpgidLinux, "setpgid");
        symbol(&setpgrpLinux, "setpgrp");
        symbol(&getsidLinux, "getsid");
        symbol(&getpidLinux, "getpid");
        symbol(&getppidLinux, "getppid");
        symbol(&getuidLinux, "getuid");
        symbol(&getresuidLinux, "getresuid");
        symbol(&getresgidLinux, "getresgid");

        symbol(&rmdirLinux, "rmdir");
        symbol(&linkLinux, "link");
        symbol(&linkatLinux, "linkat");
        symbol(&pipeLinux, "pipe");
        symbol(&renameatLinux, "renameat");
        symbol(&symlinkLinux, "symlink");
        symbol(&symlinkatLinux, "symlinkat");
        symbol(&syncLinux, "sync");
        symbol(&unlinkLinux, "unlink");
        symbol(&unlinkatLinux, "unlinkat");

        symbol(&execveLinux, "execve");
    }
    if (builtin.target.isMuslLibC()) {
        symbol(&swab, "swab");

        symbol(&read, "read");
        symbol(&readv, "readv");
        symbol(&pread, "pread");
        symbol(&preadv, "preadv");
        symbol(&write, "write");
        symbol(&writev, "writev");
        symbol(&pwrite, "pwrite");
        symbol(&pwritev, "pwritev");
        symbol(&lseek, "lseek");
        symbol(&lseek, "__lseek");
        symbol(&fsync, "fsync");
        symbol(&fdatasync, "fdatasync");
        symbol(&ftruncate, "ftruncate");
        symbol(&truncate, "truncate");
        symbol(&pipe2, "pipe2");

        symbol(&faccessat, "faccessat");
        symbol(&fchdir, "fchdir");
        symbol(&fchown, "fchown");
        symbol(&readlink, "readlink");
        symbol(&readlinkat, "readlinkat");
        symbol(&getcwd, "getcwd");

        symbol(&alarm, "alarm");
        symbol(&ualarm, "ualarm");
        symbol(&sleep, "sleep");
        symbol(&usleep, "usleep");
        symbol(&pause, "pause");
        symbol(&nice, "nice");

        symbol(&gethostname, "gethostname");
        symbol(&getlogin, "getlogin");
        symbol(&getlogin_r, "getlogin_r");
        symbol(&isatty, "isatty");
        symbol(&tcgetpgrp, "tcgetpgrp");
        symbol(&tcsetpgrp, "tcsetpgrp");
        symbol(&ttyname, "ttyname");
        symbol(&ttyname_r, "ttyname_r");

        symbol(&setsid, "setsid");
        symbol(&setuid, "setuid");
        symbol(&seteuid, "seteuid");
        symbol(&setreuid, "setreuid");
        symbol(&setresuid, "setresuid");
        symbol(&setgid, "setgid");
        symbol(&setegid, "setegid");
        symbol(&setregid, "setregid");
        symbol(&setresgid, "setresgid");
    }
}

fn _exit(exit_code: c_int) callconv(.c) noreturn {
    std.c._Exit(exit_code);
}

fn accessLinux(path: [*:0]const c_char, amode: c_int) callconv(.c) c_int {
    return errno(linux.access(@ptrCast(path), @bitCast(amode)));
}

fn acctLinux(path: [*:0]const c_char) callconv(.c) c_int {
    return errno(linux.acct(@ptrCast(path)));
}

fn chdirLinux(path: [*:0]const c_char) callconv(.c) c_int {
    return errno(linux.chdir(@ptrCast(path)));
}

fn chownLinux(path: [*:0]const c_char, uid: linux.uid_t, gid: linux.gid_t) callconv(.c) c_int {
    return errno(linux.chown(@ptrCast(path), uid, gid));
}

fn fchownatLinux(fd: c_int, path: [*:0]const c_char, uid: linux.uid_t, gid: linux.gid_t, flags: c_int) callconv(.c) c_int {
    return errno(linux.fchownat(fd, @ptrCast(path), uid, gid, @bitCast(flags)));
}

fn lchownLinux(path: [*:0]const c_char, uid: linux.uid_t, gid: linux.gid_t) callconv(.c) c_int {
    return errno(linux.lchown(@ptrCast(path), uid, gid));
}

fn chrootLinux(path: [*:0]const c_char) callconv(.c) c_int {
    return errno(linux.chroot(@ptrCast(path)));
}

fn ctermidLinux(maybe_path: ?[*]c_char) callconv(.c) [*:0]c_char {
    const default_tty = "/dev/tty";

    return if (maybe_path) |path| blk: {
        path[0..(default_tty.len + 1)].* = @bitCast(default_tty.*);
        break :blk path[0..default_tty.len :0].ptr;
    } else @ptrCast(@constCast(default_tty));
}

fn dupLinux(fd: c_int) callconv(.c) c_int {
    return errno(linux.dup(fd));
}

fn dup2Linux(old: c_int, new: c_int) callconv(.c) c_int {
    const busy: usize = @bitCast(-@as(isize, @backingInt(linux.E.BUSY)));
    var res = busy;
    while (res == busy) res = linux.dup2(old, new);
    return errno(res);
}

fn dup3Linux(old: c_int, new: c_int, flags: c_int) callconv(.c) c_int {
    const busy: usize = @bitCast(-@as(isize, @backingInt(linux.E.BUSY)));
    var res = busy;

    if (@hasField(linux.SYS, "dup3")) {
        while (res == busy) res = linux.dup3(old, new, @intCast(flags));
    } else if (@hasField(linux.SYS, "dup2")) {
        const cloexec: c_int = @bitCast(linux.O{ .CLOEXEC = true });
        const inval: usize = @bitCast(-@as(isize, @backingInt(linux.E.INVAL)));
        if (old == new or (flags & ~cloexec != 0)) return errno(inval);
        while (res == busy) res = linux.dup2(old, new);
        _ = if (res >= 0 and (flags & cloexec == cloexec)) linux.fcntl(new, linux.F.SETFD, linux.FD_CLOEXEC);
    } else {
        return errno(@bitCast(-@as(isize, @backingInt(linux.E.NOSYS))));
    }
    return errno(res);
}

fn getegidLinux() callconv(.c) linux.gid_t {
    return linux.getegid();
}

fn geteuidLinux() callconv(.c) linux.uid_t {
    return linux.geteuid();
}

fn getgidLinux() callconv(.c) linux.gid_t {
    return linux.getgid();
}

fn getgroupsLinux(size: c_int, list: ?[*]linux.gid_t) callconv(.c) c_int {
    return errno(linux.getgroups(@intCast(size), list));
}

fn getpgidLinux(pid: linux.pid_t) callconv(.c) linux.pid_t {
    return errno(linux.getpgid(pid));
}

fn getpgrpLinux() callconv(.c) linux.pid_t {
    return @intCast(linux.getpgid(0)); // @intCast as it cannot fail
}

fn setpgidLinux(pid: linux.pid_t, pgid: linux.pid_t) callconv(.c) c_int {
    return errno(linux.setpgid(pid, pgid));
}

fn setpgrpLinux() callconv(.c) linux.pid_t {
    return @intCast(linux.setpgid(0, 0)); // @intCast as it cannot fail
}

fn getpidLinux() callconv(.c) linux.pid_t {
    return linux.getpid();
}

fn getppidLinux() callconv(.c) linux.pid_t {
    return linux.getppid();
}

fn getsidLinux(pid: linux.pid_t) callconv(.c) linux.pid_t {
    return errno(linux.getsid(pid));
}

fn getuidLinux() callconv(.c) linux.uid_t {
    return linux.getuid();
}

fn getresuidLinux(ruid: *linux.uid_t, euid: *linux.uid_t, suid: *linux.uid_t) callconv(.c) c_int {
    return errno(linux.getresuid(ruid, euid, suid));
}

fn getresgidLinux(rgid: *linux.gid_t, egid: *linux.gid_t, sgid: *linux.gid_t) callconv(.c) c_int {
    return errno(linux.getresgid(rgid, egid, sgid));
}

fn linkLinux(old: [*:0]const c_char, new: [*:0]const c_char) callconv(.c) c_int {
    return errno(linux.link(@ptrCast(old), @ptrCast(new)));
}

fn linkatLinux(old_fd: c_int, old: [*:0]const c_char, new_fd: c_int, new: [*:0]const c_char, flags: c_int) callconv(.c) c_int {
    return errno(linux.linkat(old_fd, @ptrCast(old), new_fd, @ptrCast(new), @bitCast(flags)));
}

fn pipeLinux(fd: *[2]c_int) callconv(.c) c_int {
    // On some processors the caller's numbers are less aligned than the system's.
    var ends: [2]i32 = undefined;
    const r = errno(linux.pipe(&ends));
    if (r == 0) fd.* = ends;
    return r;
}

fn renameatLinux(old_fd: c_int, old: [*:0]const c_char, new_fd: c_int, new: [*:0]const c_char) callconv(.c) c_int {
    return errno(linux.renameat(old_fd, @ptrCast(old), new_fd, @ptrCast(new)));
}

fn rmdirLinux(path: [*:0]const c_char) callconv(.c) c_int {
    return errno(linux.rmdir(@ptrCast(path)));
}

fn symlinkLinux(existing: [*:0]const c_char, new: [*:0]const c_char) callconv(.c) c_int {
    return errno(linux.symlink(@ptrCast(existing), @ptrCast(new)));
}

fn symlinkatLinux(existing: [*:0]const c_char, fd: c_int, new: [*:0]const c_char) callconv(.c) c_int {
    return errno(linux.symlinkat(@ptrCast(existing), fd, @ptrCast(new)));
}

fn syncLinux() callconv(.c) void {
    linux.sync();
}

fn unlinkLinux(path: [*:0]const c_char) callconv(.c) c_int {
    return errno(linux.unlink(@ptrCast(path)));
}

fn unlinkatLinux(fd: c_int, path: [*:0]const c_char, flags: c_int) callconv(.c) c_int {
    return errno(linux.unlinkat(fd, @ptrCast(path), @bitCast(flags)));
}

fn execveLinux(path: [*:0]const c_char, argv: [*:null]const ?[*:0]c_char, envp: [*:null]const ?[*:0]c_char) callconv(.c) c_int {
    return errno(linux.execve(@ptrCast(path), @ptrCast(argv), @ptrCast(envp)));
}

fn swab(noalias src_ptr: *const anyopaque, noalias dest_ptr: *anyopaque, n: isize) callconv(.c) void {
    var src: [*]const u8 = @ptrCast(src_ptr);
    var dest: [*]u8 = @ptrCast(dest_ptr);
    var i = n;

    while (i > 1) : (i -= 2) {
        dest[0] = src[1];
        dest[1] = src[0];
        dest += 2;
        src += 2;
    }
}

fn close(fd: std.c.fd_t) callconv(.c) c_int {
    const signed: isize = if (comptime builtin.target.isMuslLibC())
        cancel(.close, .{@import("aio.sig").__aio_close(fd)})
    else
        @bitCast(linux.close(fd));
    if (signed < 0) {
        @branchHint(.unlikely);
        if (-signed == @backingInt(linux.E.INTR)) return 0;
        std.c._errno().* = @intCast(-signed);
        return -1;
    }
    return 0;
}

fn posix_close(fd: std.c.fd_t, _: c_int) callconv(.c) c_int {
    return close(fd);
}

// Reading and writing. The calls that can wait are cancellation points.

fn read(fd: c_int, buf: *anyopaque, count: usize) callconv(.c) isize {
    return sys.ret(cancel(.read, .{ fd, buf, count }));
}

fn readv(fd: c_int, iov: [*]const Iovec, count: c_int) callconv(.c) isize {
    return sys.ret(cancel(.readv, .{ fd, iov, count }));
}

fn pread(fd: c_int, buf: *anyopaque, size: usize, ofs: i64) callconv(.c) isize {
    return sys.ret(cancel(sys.nr.pread, .{ fd, buf, size } ++ sys.wideOdd(ofs)));
}

fn preadv(fd: c_int, iov: [*]const Iovec, count: c_int, ofs: i64) callconv(.c) isize {
    return sys.ret(cancel(.preadv, .{ fd, iov, count } ++ sys.halves(ofs)));
}

fn write(fd: c_int, buf: *const anyopaque, count: usize) callconv(.c) isize {
    return sys.ret(cancel(.write, .{ fd, buf, count }));
}

fn writev(fd: c_int, iov: [*]const Iovec, count: c_int) callconv(.c) isize {
    return sys.ret(cancel(.writev, .{ fd, iov, count }));
}

fn pwrite(fd: c_int, buf: *const anyopaque, size: usize, ofs: i64) callconv(.c) isize {
    return sys.ret(cancel(sys.nr.pwrite, .{ fd, buf, size } ++ sys.wideOdd(ofs)));
}

fn pwritev(fd: c_int, iov: [*]const Iovec, count: c_int, ofs: i64) callconv(.c) isize {
    return sys.ret(cancel(.pwritev, .{ fd, iov, count } ++ sys.halves(ofs)));
}

pub fn lseek(fd: c_int, offset: i64, whence: c_int) callconv(.c) i64 {
    if (comptime has("llseek")) {
        // The upper half first, on every processor.
        var result: i64 = undefined;
        const r = call(.llseek, .{ fd, @as(i32, @truncate(offset >> 32)), @as(i32, @truncate(offset)), &result, whence });
        return if (sys.ret(r) != 0) -1 else result;
    }
    // Where a `long` has 32 bits but a register 64, the result needs all of them.
    const r: i64 = if (sys.is_x32 or sys.is_n32)
        @bitCast(linux.syscall_lseek(fd, offset, @bitCast(whence)))
    else
        call(.lseek, .{ fd, offset, whence });
    if (r < 0 and r > -4096) return sys.ret(@intCast(r));
    return r;
}

fn fsync(fd: c_int) callconv(.c) c_int {
    return sys.int(cancel(.fsync, .{fd}));
}

fn fdatasync(fd: c_int) callconv(.c) c_int {
    return sys.int(cancel(.fdatasync, .{fd}));
}

fn ftruncate(fd: c_int, length: i64) callconv(.c) c_int {
    return sys.int(call(sys.nr.ftruncate, .{fd} ++ sys.wideOdd(length)));
}

fn truncate(path: [*:0]const u8, length: i64) callconv(.c) c_int {
    return sys.int(call(sys.nr.truncate, .{path} ++ sys.wideOdd(length)));
}

fn pipe2(fd: *[2]c_int, flags: c_int) callconv(.c) c_int {
    if (flags == 0) return pipeLinux(fd);
    const r = call(.pipe2, .{ fd, flags });
    if (r != neg(.NOSYS)) return sys.int(r);

    if (flags & ~@as(c_int, sys.O.CLOEXEC | sys.O.NONBLOCK) != 0) return sys.fail(.INVAL);
    const plain = pipeLinux(fd);
    if (plain != 0) return plain;
    for (fd) |end| {
        if (flags & sys.O.CLOEXEC != 0) _ = call(sys.nr.fcntl, .{ end, sys.F.SETFD, sys.FD_CLOEXEC });
        if (flags & sys.O.NONBLOCK != 0) _ = call(sys.nr.fcntl, .{ end, sys.F.SETFL, sys.O.NONBLOCK });
    }
    return 0;
}

// Files by name.

const AccessCheck = struct {
    fd: c_int,
    path: [*:0]const u8,
    mode: c_int,
    /// Where the result goes.
    pipe: c_int,
};

/// Runs as another process with the memory of this one, so that only it changes its user.
fn checkAccess(p: ?*anyopaque) callconv(.c) c_int {
    const check: *const AccessCheck = @ptrCast(@alignCast(p));
    if (call(sys.nr.setregid, .{ call(sys.nr.getegid, .{}), -1 }) != 0 or
        call(sys.nr.setreuid, .{ call(sys.nr.geteuid, .{}), -1 }) != 0)
        _ = call(.exit, .{1});
    const r: c_int = @truncate(call(.faccessat, .{ check.fd, check.path, check.mode, 0 }));
    _ = call(.write, .{ check.pipe, &r, @sizeOf(c_int) });
    return 0;
}

pub fn faccessat(fd: c_int, path: [*:0]const u8, mode: c_int, flags: c_int) callconv(.c) c_int {
    if (flags != 0) {
        const r = call(.faccessat2, .{ fd, path, mode, flags });
        if (r != neg(.NOSYS)) return sys.int(r);
    }
    if (flags & ~@as(c_int, sys.AT.EACCESS) != 0) return sys.fail(.INVAL);
    if (flags == 0 or (linux.getuid() == linux.geteuid() and linux.getgid() == linux.getegid()))
        return sys.int(call(.faccessat, .{ fd, path, mode }));

    // The system looks at the real user alone: ask it from a process whose real user is the
    // effective one.
    var ends: [2]c_int = undefined;
    if (pipe2(&ends, sys.O.CLOEXEC) != 0) return sys.fail(.BUSY);
    var check: AccessCheck = .{ .fd = fd, .path = path, .mode = mode, .pipe = ends[1] };
    var stack: [1024]u8 align(16) = undefined;
    var set: sys.SigSet = undefined;
    __block_all_sigs(&set);

    const pid = sys.__clone(&checkAccess, @as([*]u8, &stack) + stack.len, 0, &check, null, 0, null);
    _ = call(.close, .{ends[1]});
    var result: c_int = undefined;
    if (pid < 0 or call(.read, .{ ends[0], &result, @sizeOf(c_int) }) != @sizeOf(c_int))
        result = @intCast(neg(.BUSY));
    _ = call(.close, .{ends[0]});
    const wclone: u32 = 0x80000000;
    var status: c_int = undefined;
    if (comptime has("wait4")) {
        _ = call(.wait4, .{ pid, &status, @as(c_int, @bitCast(wclone)), null });
    } else {
        _ = @import("internal.sig").__emulate_wait4(pid, &status, @bitCast(wclone), null, 0);
    }

    __restore_sigs(&set);
    return sys.int(result);
}

fn fchdir(fd: c_int) callconv(.c) c_int {
    const r = call(.fchdir, .{fd});
    if (r != neg(.BADF) or !sys.isOpen(fd)) return sys.int(r);
    var buf: [sys.fd_path_len]u8 = undefined;
    return sys.int(call(.chdir, .{sys.fdPath(&buf, fd)}));
}

fn fchown(fd: c_int, uid: c_uint, gid: c_uint) callconv(.c) c_int {
    const r = call(sys.nr.fchown, .{ fd, uid, gid });
    if (r != neg(.BADF) or !sys.isOpen(fd)) return sys.int(r);
    var buf: [sys.fd_path_len]u8 = undefined;
    const name = sys.fdPath(&buf, fd);
    if (comptime has("chown")) return sys.int(call(sys.nr.chown, .{ name, uid, gid }));
    return sys.int(call(.fchownat, .{ sys.AT.FDCWD, name, uid, gid, 0 }));
}

fn readlink(noalias path: [*:0]const u8, noalias buf: [*]u8, size: usize) callconv(.c) isize {
    return readlinkat(sys.AT.FDCWD, path, buf, size);
}

fn readlinkat(fd: c_int, noalias path: [*:0]const u8, noalias buf: [*]u8, size: usize) callconv(.c) isize {
    // The system refuses an empty buffer, POSIX does not.
    var dummy: [1]u8 = undefined;
    if (size == 0) {
        const r = call(.readlinkat, .{ fd, path, &dummy, 1 });
        return sys.ret(@min(r, 0));
    }
    return sys.ret(call(.readlinkat, .{ fd, path, buf, size }));
}

fn getcwd(buf: ?[*]u8, size: usize) callconv(.c) ?[*:0]u8 {
    const given = buf orelse {
        var path: [std.posix.PATH_MAX]u8 = undefined;
        return strdup(currentDir(&path) orelse return null);
    };
    if (size == 0) {
        sys.setErrno(.INVAL);
        return null;
    }
    return currentDir(given[0..size]);
}

fn currentDir(buf: []u8) ?[*:0]u8 {
    const r = sys.ret(call(.getcwd, .{ buf.ptr, buf.len }));
    if (r < 0) return null;
    // "(unreachable)", when the directory is outside the process's root.
    if (r == 0 or buf[0] != '/') {
        sys.setErrno(.NOENT);
        return null;
    }
    return @ptrCast(buf.ptr);
}

// Times and priorities.

fn setAlarm(value: sys.Timeval, interval: sys.Timeval) sys.Timeval {
    var old = std.mem.zeroes(sys.Itimerval);
    _ = sys.setitimer(0, &.{ .value = value, .interval = interval }, &old);
    return old.value;
}

fn alarm(seconds: c_uint) callconv(.c) c_uint {
    const old = setAlarm(.{ .sec = seconds, .usec = 0 }, .{ .sec = 0, .usec = 0 });
    return @truncate(@as(c_ulonglong, @bitCast(old.sec + @intFromBool(old.usec != 0))));
}

fn ualarm(value: c_uint, interval: c_uint) callconv(.c) c_uint {
    const old = setAlarm(.{ .sec = 0, .usec = value }, .{ .sec = 0, .usec = interval });
    return @truncate(@as(c_ulonglong, @bitCast(old.sec *% 1000000 +% old.usec)));
}

fn sleep(seconds: c_uint) callconv(.c) c_uint {
    var time: sys.Timespec = .{ .sec = seconds, .nsec = 0 };
    return if (sys.nanosleep(&time, &time) != 0) @intCast(time.sec) else 0;
}

fn usleep(useconds: c_uint) callconv(.c) c_int {
    var time: sys.Timespec = .{ .sec = useconds / 1000000, .nsec = @intCast((useconds % 1000000) * 1000) };
    return sys.nanosleep(&time, &time);
}

fn pause() callconv(.c) c_int {
    if (comptime has("pause")) return sys.int(cancel(.pause, .{}));
    return sys.int(cancel(comptime sys.first(&.{ "ppoll", "ppoll_time64" }), .{ null, 0, null, null }));
}

fn nice(inc: c_int) callconv(.c) c_int {
    const nzero = 20;
    // Only ask for the old priority when the result depends on it, and nothing overflows.
    const wanted = if (inc > -2 * nzero and inc < 2 * nzero) inc + getpriority(0, 0) else inc;
    const priority = std.math.clamp(wanted, -nzero, nzero - 1);
    if (setpriority(0, 0, priority) != 0) {
        if (sys.errnoIs(.ACCES)) sys.setErrno(.PERM);
        return -1;
    }
    return priority;
}

// Names of users, hosts and terminals.

fn gethostname(name: [*]u8, size: usize) callconv(.c) c_int {
    var uts: sys.Utsname = undefined;
    if (sys.int(call(.uname, .{&uts})) != 0) return -1;
    const len = @min(size, uts.nodename.len);
    for (name[0..len], uts.nodename[0..len]) |*to, from| {
        to.* = from;
        if (from == 0) return 0;
    }
    if (len != 0) name[len - 1] = 0;
    return 0;
}

fn getlogin() callconv(.c) ?[*:0]u8 {
    return getenv("LOGNAME");
}

fn getlogin_r(name: [*]u8, size: usize) callconv(.c) c_int {
    const login = std.mem.span(getlogin() orelse return @backingInt(linux.E.NXIO));
    if (login.len >= size) return @backingInt(linux.E.RANGE);
    @memcpy(name[0 .. login.len + 1], login.ptr[0 .. login.len + 1]);
    return 0;
}

pub fn isatty(fd: c_int) callconv(.c) c_int {
    var size: sys.Winsize = undefined;
    if (sys.int(call(.ioctl, .{ fd, sys.T.IOCGWINSZ, &size })) == 0) return 1;
    if (!sys.errnoIs(.BADF)) sys.setErrno(.NOTTY);
    return 0;
}

fn tcgetpgrp(fd: c_int) callconv(.c) c_int {
    var group: c_int = undefined;
    if (sys.int(call(.ioctl, .{ fd, sys.T.IOCGPGRP, &group })) < 0) return -1;
    return group;
}

fn tcsetpgrp(fd: c_int, group: c_int) callconv(.c) c_int {
    return sys.int(call(.ioctl, .{ fd, sys.T.IOCSPGRP, &group }));
}

var tty_name: [32]u8 = undefined;

fn ttyname(fd: c_int) callconv(.c) ?[*:0]u8 {
    const result = ttyname_r(fd, &tty_name, tty_name.len);
    if (result != 0) {
        std.c._errno().* = result;
        return null;
    }
    return @ptrCast(&tty_name);
}

fn ttyname_r(fd: c_int, name: [*]u8, size: usize) callconv(.c) c_int {
    const files = @import("stat.sig");
    if (isatty(fd) == 0) return std.c._errno().*;

    var buf: [sys.fd_path_len]u8 = undefined;
    const len = readlink(sys.fdPath(&buf, fd), name, size);
    if (len < 0) return std.c._errno().*;
    if (len == size) return @backingInt(linux.E.RANGE);
    name[@intCast(len)] = 0;

    // The name can be from another namespace.
    var by_name: files.Stat = undefined;
    var by_fd: files.Stat = undefined;
    if (files.stat(@ptrCast(name), &by_name) != 0 or files.fstat(fd, &by_fd) != 0) return std.c._errno().*;
    if (by_name.dev != by_fd.dev or by_name.ino != by_fd.ino) return @backingInt(linux.E.NODEV);
    return 0;
}

// Users and groups. The system knows them for each thread, C for the process.

fn setsid() callconv(.c) c_int {
    return sys.int(call(.setsid, .{}));
}

const SetIds = struct {
    number: linux.SYS,
    ids: [3]c_uint,
    /// Above 0 as long as no thread has done it: then the first one may fail without harm.
    result: isize = 1,

    fn ofThread(p: *anyopaque) callconv(.c) void {
        const s: *SetIds = @ptrCast(@alignCast(p));
        if (s.result < 0) return;
        const r = call(s.number, .{ s.ids[0], s.ids[1], s.ids[2] });
        if (r != 0 and s.result == 0) {
            // Some threads have the new user, this one does not get it: nothing is safe but to
            // kill the process, with the signal that cannot be caught.
            __block_all_sigs(null);
            _ = call(.kill, .{ call(.getpid, .{}), 9 });
        }
        s.result = r;
    }
};

fn setIds(number: linux.SYS, a: c_uint, b: c_uint, d: c_uint) c_int {
    var s: SetIds = .{ .number = number, .ids = .{ a, b, d } };
    __synccall(&SetIds.ofThread, &s);
    return sys.int(if (s.result > 0) neg(.AGAIN) else s.result);
}

const keep = std.math.maxInt(c_uint);

fn setuid(uid: c_uint) callconv(.c) c_int {
    return setIds(sys.nr.setuid, uid, 0, 0);
}

fn seteuid(euid: c_uint) callconv(.c) c_int {
    return setIds(sys.nr.setresuid, keep, euid, keep);
}

fn setreuid(ruid: c_uint, euid: c_uint) callconv(.c) c_int {
    return setIds(sys.nr.setreuid, ruid, euid, 0);
}

fn setresuid(ruid: c_uint, euid: c_uint, suid: c_uint) callconv(.c) c_int {
    return setIds(sys.nr.setresuid, ruid, euid, suid);
}

fn setgid(gid: c_uint) callconv(.c) c_int {
    return setIds(sys.nr.setgid, gid, 0, 0);
}

fn setegid(egid: c_uint) callconv(.c) c_int {
    return setIds(sys.nr.setresgid, keep, egid, keep);
}

fn setregid(rgid: c_uint, egid: c_uint) callconv(.c) c_int {
    return setIds(sys.nr.setregid, rgid, egid, 0);
}

fn setresgid(rgid: c_uint, egid: c_uint, sgid: c_uint) callconv(.c) c_int {
    return setIds(sys.nr.setresgid, rgid, egid, sgid);
}
