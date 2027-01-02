//! musl's `stat` folder: what the system knows about files, their times and modes, and directories,
//! pipes and devices by name.

const builtin = @import("builtin");
const arch = builtin.cpu.arch;

const std = @import("std");

const symbol = @import("../c.sig").symbol;

const sys = @import("sys/call.sig");
const AT = sys.AT;
const Timespec = sys.Timespec;
const Timeval = sys.Timeval;
const call = sys.call;
const has = sys.has;
const neg = sys.neg;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&chmod, "chmod");
        symbol(&fchmod, "fchmod");
        symbol(&fchmodat, "fchmodat");
        symbol(&lchmod, "lchmod");

        symbol(&fstatat, sys.timeName("fstatat", "__fstatat_time64"));
        symbol(&fstatat, "__fstatat");
        symbol(&fstat, sys.timeName("fstat", "__fstat_time64"));
        symbol(&fstat, "__fstat");
        symbol(&stat, sys.timeName("stat", "__stat_time64"));
        symbol(&lstat, sys.timeName("lstat", "__lstat_time64"));

        symbol(&utimensat, sys.timeName("utimensat", "__utimensat_time64"));
        symbol(&futimens, sys.timeName("futimens", "__futimens_time64"));
        symbol(&futimesat, sys.timeName("futimesat", "__futimesat_time64"));
        symbol(&futimesat, "__futimesat");

        symbol(&mkdir, "mkdir");
        symbol(&mkdirat, "mkdirat");
        symbol(&mkfifo, "mkfifo");
        symbol(&mkfifoat, "mkfifoat");
        symbol(&mknod, "mknod");
        symbol(&mknodat, "mknodat");

        symbol(&statfs, "statfs");
        symbol(&statfs, "__statfs");
        symbol(&fstatfs, "fstatfs");
        symbol(&fstatfs, "__fstatfs");
        symbol(&statvfs, "statvfs");
        symbol(&fstatvfs, "fstatvfs");
        symbol(&umask, "umask");

        // For programs that were built for glibc.
        if (!moved_times) {
            symbol(&__fxstat, "__fxstat");
            symbol(&__fxstatat, "__fxstatat");
            symbol(&__lxstat, "__lxstat");
            symbol(&__xstat, "__xstat");
        }
        symbol(&__xmknod, "__xmknod");
        symbol(&__xmknodat, "__xmknodat");
    }
}

/// The processor once had times of 32 bits in C.
const moved_times = @import("internal.sig").redir_time64;

const Nlink = switch (arch) {
    .x86_64, .powerpc64, .powerpc64le, .s390x => c_ulonglong,
    else => c_uint,
};
const Blksize = if (arch.isAarch64() or arch.isRiscv() or arch.isLoongarch()) c_int else c_long;
const Time32 = extern struct { sec: c_long, nsec: c_long };

/// `struct stat`. C's types give the numbers the places they have in C, also where 64 bits are
/// aligned to less.
pub const Stat = switch (arch) {
    .x86_64 => extern struct {
        dev: c_ulonglong,
        ino: c_ulonglong,
        nlink: Nlink,
        mode: c_uint,
        uid: c_uint,
        gid: c_uint,
        _1: c_uint,
        rdev: c_ulonglong,
        size: c_longlong,
        blksize: Blksize,
        blocks: c_longlong,
        atim: Timespec,
        mtim: Timespec,
        ctim: Timespec,
        _2: [3]c_longlong,
    },
    .arm, .armeb, .thumb, .thumbeb, .x86, .m68k => extern struct {
        dev: c_ulonglong,
        _1: Gap,
        _ino: c_long,
        mode: c_uint,
        nlink: Nlink,
        uid: c_uint,
        gid: c_uint,
        rdev: c_ulonglong,
        _2: Gap,
        size: c_longlong,
        blksize: Blksize,
        blocks: c_longlong,
        atim32: Time32,
        mtim32: Time32,
        ctim32: Time32,
        ino: c_ulonglong,
        atim: Timespec,
        mtim: Timespec,
        ctim: Timespec,
    },
    .powerpc, .powerpcle => extern struct {
        dev: c_ulonglong,
        ino: c_ulonglong,
        mode: c_uint,
        nlink: Nlink,
        uid: c_uint,
        gid: c_uint,
        rdev: c_ulonglong,
        _1: c_short,
        size: c_longlong,
        blksize: Blksize,
        blocks: c_longlong,
        atim32: Time32,
        mtim32: Time32,
        ctim32: Time32,
        _2: [2]c_uint,
        atim: Timespec,
        mtim: Timespec,
        ctim: Timespec,
    },
    .powerpc64, .powerpc64le => extern struct {
        dev: c_ulonglong,
        ino: c_ulonglong,
        nlink: Nlink,
        mode: c_uint,
        uid: c_uint,
        gid: c_uint,
        rdev: c_ulonglong,
        size: c_longlong,
        blksize: Blksize,
        blocks: c_longlong,
        atim: Timespec,
        mtim: Timespec,
        ctim: Timespec,
        _1: [3]c_ulong,
    },
    .s390x => extern struct {
        dev: c_ulonglong,
        ino: c_ulonglong,
        nlink: Nlink,
        mode: c_uint,
        uid: c_uint,
        gid: c_uint,
        rdev: c_ulonglong,
        size: c_longlong,
        atim: Timespec,
        mtim: Timespec,
        ctim: Timespec,
        blksize: Blksize,
        blocks: c_longlong,
        _1: [3]c_ulong,
    },
    else => if (arch.isMips() and sys.long32) extern struct {
        dev: c_ulonglong,
        _1: [2]c_long,
        ino: c_ulonglong,
        mode: c_uint,
        nlink: Nlink,
        uid: c_uint,
        gid: c_uint,
        rdev: c_ulonglong,
        _2: [2]c_long,
        size: c_longlong,
        atim32: Time32,
        mtim32: Time32,
        ctim32: Time32,
        blksize: Blksize,
        _3: c_long,
        blocks: c_longlong,
        atim: Timespec,
        mtim: Timespec,
        ctim: Timespec,
        _4: [2]c_long,
    } else if (arch.isMips()) extern struct {
        dev: c_ulonglong,
        _1: [3]c_int,
        ino: c_ulonglong,
        mode: c_uint,
        nlink: Nlink,
        uid: c_uint,
        gid: c_uint,
        rdev: c_ulonglong,
        _2: [2]c_uint,
        size: c_longlong,
        _3: c_int,
        atim: Timespec,
        mtim: Timespec,
        ctim: Timespec,
        blksize: Blksize,
        _4: c_uint,
        blocks: c_longlong,
        _5: [14]c_int,
    } else extern struct {
        dev: c_ulonglong,
        ino: c_ulonglong,
        mode: c_uint,
        nlink: Nlink,
        uid: c_uint,
        gid: c_uint,
        rdev: c_ulonglong,
        _1: if (arch.isRiscv()) c_ulonglong else c_ulong,
        size: c_longlong,
        blksize: Blksize,
        _2: c_int,
        blocks: c_longlong,
        atim: Timespec,
        mtim: Timespec,
        ctim: Timespec,
        _3: [2]c_uint,
    },
};
const Gap = if (arch == .m68k) c_short else c_int;

/// What the system's own calls fill in. The same with most processors of 64 bits.
const KStat = switch (arch) {
    .arm, .armeb, .thumb, .thumbeb, .x86, .m68k => extern struct {
        dev: c_ulonglong,
        _1: Gap,
        _ino: c_long,
        mode: c_uint,
        nlink: Nlink,
        uid: c_uint,
        gid: c_uint,
        rdev: c_ulonglong,
        _2: Gap,
        size: c_longlong,
        blksize: Blksize,
        blocks: c_longlong,
        atim: Time32,
        mtim: Time32,
        ctim: Time32,
        ino: c_ulonglong,
    },
    .powerpc, .powerpcle => extern struct {
        dev: c_ulonglong,
        ino: c_ulonglong,
        mode: c_uint,
        nlink: Nlink,
        uid: c_uint,
        gid: c_uint,
        rdev: c_ulonglong,
        _1: c_short,
        size: c_longlong,
        blksize: Blksize,
        blocks: c_longlong,
        atim: Time32,
        mtim: Time32,
        ctim: Time32,
        _2: [2]c_uint,
    },
    .hexagon => extern struct {
        dev: c_ulonglong,
        ino: c_ulonglong,
        mode: c_uint,
        nlink: Nlink,
        uid: c_uint,
        gid: c_uint,
        rdev: c_ulonglong,
        _1: c_ulong,
        size: c_longlong,
        blksize: Blksize,
        _2: c_int,
        blocks: c_longlong,
        atim: Time32,
        mtim: Time32,
        ctim: Time32,
        _3: [2]c_uint,
    },
    else => if (arch.isMips()) extern struct {
        dev: c_uint,
        _1: [3]c_int,
        ino: c_ulonglong,
        mode: c_uint,
        nlink: c_uint,
        uid: c_uint,
        gid: c_uint,
        rdev: c_uint,
        _2: [3]c_int,
        size: c_longlong,
        atim: TimeMips,
        mtim: TimeMips,
        ctim: TimeMips,
        blksize: c_uint,
        _3: c_uint,
        blocks: c_longlong,
        /// Only the calls of 32 bits have these.
        _4: [14]c_int,
    } else Stat,
};
/// 32 bits also where a `long` has 64.
const TimeMips = extern struct { sec: c_int, nsec: c_int };

/// Processors that came late have `statx` alone.
pub const has_kstat = !arch.isLoongarch() and !arch.isRiscv32();

pub const Statx = extern struct {
    mask: u32,
    blksize: u32,
    attributes: u64,
    nlink: u32,
    uid: u32,
    gid: u32,
    mode: u16,
    _1: u16,
    ino: u64,
    size: u64,
    blocks: u64,
    attributes_mask: u64,
    atime: Time,
    btime: Time,
    ctime: Time,
    mtime: Time,
    rdev_major: u32,
    rdev_minor: u32,
    dev_major: u32,
    dev_minor: u32,
    _2: [14]u64,

    pub const Time = extern struct { sec: i64, nsec: u32, _: i32 = 0 };
};

fn makedev(major: u64, minor: u64) u64 {
    return ((major & 0xfffff000) << 32) | ((major & 0xfff) << 8) | ((minor & 0xffffff00) << 12) | (minor & 0xff);
}

fn statusStatx(fd: c_int, path: [*:0]const u8, st: *Stat, flags: c_int) isize {
    var stx: Statx = undefined;
    const r = call(.statx, .{ fd, path, flags | AT.NO_AUTOMOUNT, 0x7ff, &stx });
    if (r != 0) return r;
    st.* = std.mem.zeroes(Stat);
    st.dev = makedev(stx.dev_major, stx.dev_minor);
    st.ino = stx.ino;
    st.mode = stx.mode;
    st.nlink = stx.nlink;
    st.uid = stx.uid;
    st.gid = stx.gid;
    st.rdev = makedev(stx.rdev_major, stx.rdev_minor);
    st.size = @bitCast(stx.size);
    st.blksize = @intCast(stx.blksize);
    st.blocks = @bitCast(stx.blocks);
    setTimes(st, stx.atime, stx.mtime, stx.ctime);
    return 0;
}

fn setTimes(st: *Stat, a: anytype, m: anytype, c: anytype) void {
    inline for (.{ "atim", "mtim", "ctim" }, .{ a, m, c }) |name, t| {
        @field(st, name) = .{ .sec = t.sec, .nsec = @intCast(t.nsec) };
        if (@hasField(Stat, name ++ "32"))
            @field(st, name ++ "32") = .{ .sec = @truncate(t.sec), .nsec = @intCast(t.nsec) };
    }
}

fn statusOld(fd: c_int, path: [*:0]const u8, st: *Stat, flags: c_int) isize {
    const nr_fstat = comptime sys.first(&.{ "fstat64", "fstat" });
    const nr_fstatat = comptime sys.first(&.{ "newfstatat", "fstatat64" });
    const absolute = fd == AT.FDCWD or path[0] == '/';
    var k: KStat = undefined;
    const r = result: {
        if (flags == AT.EMPTY_PATH and fd >= 0 and path[0] == 0) {
            var of_fd = call(nr_fstat, .{ fd, &k });
            if (of_fd == neg(.BADF) and sys.isOpen(fd)) {
                of_fd = call(nr_fstatat, .{ fd, path, &k, flags });
                if (of_fd == neg(.INVAL)) {
                    var buf: [sys.fd_path_len]u8 = undefined;
                    const name = sys.fdPath(&buf, fd);
                    of_fd = if (comptime has("stat"))
                        call(comptime sys.first(&.{ "stat64", "stat" }), .{ name, &k })
                    else
                        call(nr_fstatat, .{ AT.FDCWD, name, &k, 0 });
                }
            }
            break :result of_fd;
        }
        if (comptime has("lstat")) {
            if (absolute and flags == AT.SYMLINK_NOFOLLOW)
                break :result call(comptime sys.first(&.{ "lstat64", "lstat" }), .{ path, &k });
        }
        if (comptime has("stat")) {
            if (absolute and flags == 0)
                break :result call(comptime sys.first(&.{ "stat64", "stat" }), .{ path, &k });
        }
        break :result call(nr_fstatat, .{ fd, path, &k, flags });
    };
    if (r != 0) return r;
    st.* = std.mem.zeroes(Stat);
    inline for (.{ "dev", "ino", "mode", "nlink", "uid", "gid", "rdev", "size", "blksize", "blocks" }) |name| {
        @field(st, name) = @intCast(@field(k, name));
    }
    setTimes(st, k.atim, k.mtim, k.ctim);
    return 0;
}

pub fn fstatat(fd: c_int, noalias path: [*:0]const u8, noalias st: *Stat, flags: c_int) callconv(.c) c_int {
    if (!has_kstat) return sys.int(statusStatx(fd, path, st, flags));
    // Times of 32 bits end in 2038.
    if (KStat != Stat) {
        const r = statusStatx(fd, path, st, flags);
        if (r != neg(.NOSYS)) return sys.int(r);
    }
    return sys.int(statusOld(fd, path, st, flags));
}

pub fn fstat(fd: c_int, st: *Stat) callconv(.c) c_int {
    if (fd < 0) return sys.fail(.BADF);
    return fstatat(fd, "", st, AT.EMPTY_PATH);
}

pub fn stat(noalias path: [*:0]const u8, noalias st: *Stat) callconv(.c) c_int {
    return fstatat(AT.FDCWD, path, st, 0);
}

pub fn lstat(noalias path: [*:0]const u8, noalias st: *Stat) callconv(.c) c_int {
    return fstatat(AT.FDCWD, path, st, AT.SYMLINK_NOFOLLOW);
}

fn __fxstat(_: c_int, fd: c_int, st: *Stat) callconv(.c) c_int {
    return fstat(fd, st);
}

fn __fxstatat(_: c_int, fd: c_int, path: [*:0]const u8, st: *Stat, flags: c_int) callconv(.c) c_int {
    return fstatat(fd, path, st, flags);
}

fn __lxstat(_: c_int, path: [*:0]const u8, st: *Stat) callconv(.c) c_int {
    return lstat(path, st);
}

fn __xstat(_: c_int, path: [*:0]const u8, st: *Stat) callconv(.c) c_int {
    return stat(path, st);
}

fn __xmknod(_: c_int, path: [*:0]const u8, mode: c_uint, dev: *const c_ulonglong) callconv(.c) c_int {
    return mknod(path, mode, dev.*);
}

fn __xmknodat(_: c_int, fd: c_int, path: [*:0]const u8, mode: c_uint, dev: *const c_ulonglong) callconv(.c) c_int {
    return mknodat(fd, path, mode, dev.*);
}

// Modes.

/// The kind of a file in its mode.
pub const S = struct {
    pub const IFMT = 0o170000;
    pub const IFIFO = 0o010000;
    pub const IFDIR = 0o040000;
    pub const IFLNK = 0o120000;
};

fn callChmod(path: [*:0]const u8, mode: c_uint) c_int {
    if (comptime has("chmod")) return sys.int(call(.chmod, .{ path, mode }));
    return sys.int(call(.fchmodat, .{ AT.FDCWD, path, mode }));
}

fn chmod(path: [*:0]const u8, mode: c_uint) callconv(.c) c_int {
    return callChmod(path, mode);
}

fn fchmod(fd: c_int, mode: c_uint) callconv(.c) c_int {
    const r = call(.fchmod, .{ fd, mode });
    if (r != neg(.BADF) or !sys.isOpen(fd)) return sys.int(r);
    var buf: [sys.fd_path_len]u8 = undefined;
    return callChmod(sys.fdPath(&buf, fd), mode);
}

fn fchmodat(fd: c_int, path: [*:0]const u8, mode: c_uint, flags: c_int) callconv(.c) c_int {
    if (flags == 0) return sys.int(call(.fchmodat, .{ fd, path, mode }));

    const r = call(.fchmodat2, .{ fd, path, mode, flags });
    if (r != neg(.NOSYS)) return sys.int(r);

    if (flags != AT.SYMLINK_NOFOLLOW) return sys.fail(.INVAL);

    var st: Stat = undefined;
    if (fstatat(fd, path, &st, flags) != 0) return -1;
    if (st.mode & S.IFMT == S.IFLNK) return sys.fail(.OPNOTSUPP);

    const file = call(.openat, .{
        fd, path, sys.O.RDONLY | sys.O.PATH | sys.O.NOFOLLOW | sys.O.NOCTTY | sys.O.CLOEXEC,
    });
    if (file == neg(.LOOP)) return sys.fail(.OPNOTSUPP);
    if (file < 0) return sys.int(file);
    defer _ = call(.close, .{file});

    var buf: [sys.fd_path_len]u8 = undefined;
    const name = sys.fdPath(&buf, @intCast(file));
    const again = stat(name, &st);
    if (again != 0) return again;
    if (st.mode & S.IFMT == S.IFLNK) return sys.fail(.OPNOTSUPP);
    return sys.int(call(.fchmodat, .{ AT.FDCWD, name, mode }));
}

fn lchmod(path: [*:0]const u8, mode: c_uint) callconv(.c) c_int {
    return fchmodat(AT.FDCWD, path, mode, AT.SYMLINK_NOFOLLOW);
}

fn umask(mode: c_uint) callconv(.c) c_uint {
    return @bitCast(sys.int(call(.umask, .{mode})));
}

// Times.

const UTIME_NOW = 0x3fffffff;
const UTIME_OMIT = 0x3ffffffe;

pub fn utimensat(fd: c_int, path: ?[*:0]const u8, given: ?*const [2]Timespec, flags: c_int) callconv(.c) c_int {
    return sys.int(setFileTimes(fd, path, given, flags));
}

fn setFileTimes(fd: c_int, path: ?[*:0]const u8, given: ?*const [2]Timespec, flags: c_int) isize {
    const numbers = sys.Timed("utimensat", "utimensat_time64");

    const times: ?*const [2]Timespec = if (given) |t| (if (t[0].nsec == UTIME_NOW and t[1].nsec == UTIME_NOW) null else t) else null;
    var new: [4]c_longlong = @splat(0);
    if (times) |t| {
        for (t, 0..) |x, i| {
            new[2 * i] = if (x.nsec == UTIME_NOW or x.nsec == UTIME_OMIT) 0 else x.sec;
            new[2 * i + 1] = x.nsec;
        }
    }
    const new_arg: ?*const [4]c_longlong = if (times != null) &new else null;

    var r = neg(.NOSYS);
    if (comptime numbers.old) |old_number| {
        const fits = sys.is32(new[0]) and sys.is32(new[2]);
        if (!fits) {
            r = call(numbers.new, .{ fd, path, new_arg, flags });
            return if (r == neg(.NOSYS)) neg(.OPNOTSUPP) else r;
        }
        var old: [4]c_long = undefined;
        for (&old, new) |*to, from| to.* = @intCast(from);
        r = call(old_number, .{ fd, path, if (times != null) @as(?*const [4]c_long, &old) else null, flags });
    } else {
        r = call(numbers.new, .{ fd, path, new_arg, flags });
    }

    // Before Linux 2.6.22.
    if (comptime !has("futimesat")) return r;
    if (r != neg(.NOSYS) or flags != 0) return r;
    var tv: [4]c_long = undefined;
    if (times) |t| {
        for (t, 0..) |x, i| {
            if (x.nsec < 0 or x.nsec >= 1000000000)
                return if (x.nsec == UTIME_NOW or x.nsec == UTIME_OMIT) neg(.NOSYS) else neg(.INVAL);
            tv[2 * i] = @truncate(x.sec);
            tv[2 * i + 1] = @divTrunc(x.nsec, 1000);
        }
    }
    const tv_arg: ?*const [4]c_long = if (times != null) &tv else null;
    r = call(.futimesat, .{ fd, path, tv_arg });
    if (r != neg(.NOSYS) or fd != AT.FDCWD) return r;
    return call(.utimes, .{ path, tv_arg });
}

pub fn futimens(fd: c_int, times: ?*const [2]Timespec) callconv(.c) c_int {
    return utimensat(fd, null, times, 0);
}

pub fn futimesat(fd: c_int, path: ?[*:0]const u8, times: ?*const [2]Timeval) callconv(.c) c_int {
    var ts: [2]Timespec = undefined;
    if (times) |tv| {
        for (&ts, tv) |*to, from| {
            if (from.usec < 0 or from.usec >= 1000000) return sys.fail(.INVAL);
            to.* = .{ .sec = from.sec, .nsec = @intCast(from.usec * 1000) };
        }
    }
    return utimensat(fd, path, if (times != null) &ts else null, 0);
}

// New names.

fn mkdir(path: [*:0]const u8, mode: c_uint) callconv(.c) c_int {
    if (comptime has("mkdir")) return sys.int(call(.mkdir, .{ path, mode }));
    return mkdirat(AT.FDCWD, path, mode);
}

fn mkdirat(fd: c_int, path: [*:0]const u8, mode: c_uint) callconv(.c) c_int {
    return sys.int(call(.mkdirat, .{ fd, path, mode }));
}

fn mkfifo(path: [*:0]const u8, mode: c_uint) callconv(.c) c_int {
    return mknod(path, mode | S.IFIFO, 0);
}

fn mkfifoat(fd: c_int, path: [*:0]const u8, mode: c_uint) callconv(.c) c_int {
    return mknodat(fd, path, mode | S.IFIFO, 0);
}

fn mknod(path: [*:0]const u8, mode: c_uint, dev: c_ulonglong) callconv(.c) c_int {
    if (comptime has("mknod")) return sys.int(call(.mknod, .{ path, mode, dev }));
    return mknodat(AT.FDCWD, path, mode, dev);
}

fn mknodat(fd: c_int, path: [*:0]const u8, mode: c_uint, dev: c_ulonglong) callconv(.c) c_int {
    return sys.int(call(.mknodat, .{ fd, path, mode, dev }));
}

// File systems.

const Statfs = if (arch.isMips()) extern struct {
    type: c_ulong,
    bsize: c_ulong,
    frsize: c_ulong,
    blocks: c_ulonglong,
    bfree: c_ulonglong,
    files: c_ulonglong,
    ffree: c_ulonglong,
    bavail: c_ulonglong,
    fsid: [2]c_int,
    namelen: c_ulong,
    flags: c_ulong,
    _: [5]c_ulong,
} else if (sys.is_x32) extern struct {
    type: c_ulong,
    _1: c_ulong,
    bsize: c_ulong,
    _2: c_ulong,
    blocks: c_ulonglong,
    bfree: c_ulonglong,
    bavail: c_ulonglong,
    files: c_ulonglong,
    ffree: c_ulonglong,
    fsid: [2]c_int,
    namelen: c_ulong,
    _3: c_ulong,
    frsize: c_ulong,
    _4: c_ulong,
    flags: c_ulong,
    _5: c_ulong,
    _6: [4]c_ulonglong,
} else extern struct {
    type: Word,
    bsize: Word,
    blocks: c_ulonglong,
    bfree: c_ulonglong,
    bavail: c_ulonglong,
    files: c_ulonglong,
    ffree: c_ulonglong,
    fsid: [2]c_int,
    namelen: Word,
    frsize: Word,
    flags: Word,
    _: [4]Word,

    const Word = if (arch == .s390x) c_uint else c_ulong;
};

const fsid_gap = 2 * @sizeOf(c_int) - @sizeOf(c_long);
const Statvfs = extern struct {
    bsize: c_ulong,
    frsize: c_ulong,
    blocks: c_ulonglong,
    bfree: c_ulonglong,
    bavail: c_ulonglong,
    files: c_ulonglong,
    ffree: c_ulonglong,
    favail: c_ulonglong,
    _1: [if (arch.endian() == .big) fsid_gap else 0]u8,
    fsid: c_ulong,
    _2: [if (arch.endian() == .little) fsid_gap else 0]u8,
    flag: c_ulong,
    namemax: c_ulong,
    type: c_uint,
    _3: [5]c_int,
};

fn statfs(path: [*:0]const u8, buf: *Statfs) callconv(.c) c_int {
    buf.* = std.mem.zeroes(Statfs);
    return sys.int(if (comptime has("statfs64"))
        call(.statfs64, .{ path, @sizeOf(Statfs), buf })
    else
        call(.statfs, .{ path, buf }));
}

fn fstatfs(fd: c_int, buf: *Statfs) callconv(.c) c_int {
    buf.* = std.mem.zeroes(Statfs);
    return sys.int(if (comptime has("fstatfs64"))
        call(.fstatfs64, .{ fd, @sizeOf(Statfs), buf })
    else
        call(.fstatfs, .{ fd, buf }));
}

fn toStatvfs(out: *Statvfs, in: *const Statfs) void {
    out.* = std.mem.zeroes(Statvfs);
    out.bsize = in.bsize;
    out.frsize = if (in.frsize != 0) in.frsize else in.bsize;
    out.blocks = in.blocks;
    out.bfree = in.bfree;
    out.bavail = in.bavail;
    out.files = in.files;
    out.ffree = in.ffree;
    out.favail = in.ffree;
    out.fsid = @bitCast(@as(c_long, in.fsid[0]));
    out.flag = in.flags;
    out.namemax = in.namelen;
    out.type = @truncate(in.type);
}

fn statvfs(noalias path: [*:0]const u8, noalias buf: *Statvfs) callconv(.c) c_int {
    var k: Statfs = undefined;
    if (statfs(path, &k) < 0) return -1;
    toStatvfs(buf, &k);
    return 0;
}

fn fstatvfs(fd: c_int, buf: *Statvfs) callconv(.c) c_int {
    var k: Statfs = undefined;
    if (fstatfs(fd, &k) < 0) return -1;
    toStatvfs(buf, &k);
    return 0;
}

test makedev {
    try std.testing.expectEqual(0x0801, makedev(8, 1));
    // The parts that did not fit into 16 bits are apart.
    try std.testing.expectEqual(0xabcde000123fff45, makedev(0xabcdefff, 0x12345));
}
