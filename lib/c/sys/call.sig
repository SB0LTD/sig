//! What the files with the system calls of musl's libc share: how arguments become registers on
//! each processor, calls that are cancellation points, times of 64 bits on processors of 32 bits,
//! and the structures and numbers that several of them need.
//!
//! No function here is exported.

const builtin = @import("builtin");
const arch = builtin.cpu.arch;

const std = @import("std");
const linux = std.os.linux;

const internal = @import("../internal.sig");

/// A register of a system call. 64 bits on x32 and MIPS n32, where `c_long` has 32.
pub const Arg = linux.syscall_arg_t;
pub const SYS = linux.SYS;
pub const E = linux.E;

pub const long32 = @bitSizeOf(c_long) == 32;
/// A number of 64 bits takes two registers.
pub const split = @bitSizeOf(Arg) == 32;
/// ... which are an even one and the next.
const even_pairs = split and (arch.isArm() or arch.isMips32() or arch.isPowerpc() or arch == .hexagon);
pub const is_x32 = internal.is_x32;
pub const is_n32 = internal.is_n32;

/// How many bytes the system's sets of signals have.
pub const sigset_size = if (arch.isMips()) 16 else 8;
/// `sigset_t`: what programs have, larger than the system's.
pub const SigSet = extern struct { bits: [128 / @sizeOf(c_ulong)]c_ulong };

/// Whether the processor has a system call; the time calls of 32 bits are without the suffix that
/// musl gives them.
pub inline fn has(comptime name: []const u8) bool {
    return @hasField(SYS, name);
}

/// The first of `names` that the processor has.
pub fn first(comptime names: []const []const u8) SYS {
    inline for (names) |name| {
        if (@hasField(SYS, name)) return @field(SYS, name);
    }
    @compileError("no such system call: " ++ names[0]);
}

/// The numbers of what has had several versions: users of 16 bits, offsets of 32.
pub const nr = struct {
    pub const fcntl = first(&.{ "fcntl64", "fcntl" });
    pub const pread = SYS.pread64;
    pub const pwrite = SYS.pwrite64;
    pub const ftruncate = first(&.{ "ftruncate64", "ftruncate" });
    pub const truncate = first(&.{ "truncate64", "truncate" });
    pub const sendfile = first(&.{ "sendfile64", "sendfile" });

    pub const chown = first(&.{ "chown32", "chown" });
    pub const fchown = first(&.{ "fchown32", "fchown" });
    pub const getegid = first(&.{ "getegid32", "getegid" });
    pub const geteuid = first(&.{ "geteuid32", "geteuid" });
    pub const setfsgid = first(&.{ "setfsgid32", "setfsgid" });
    pub const setfsuid = first(&.{ "setfsuid32", "setfsuid" });
    pub const setgid = first(&.{ "setgid32", "setgid" });
    pub const setgroups = first(&.{ "setgroups32", "setgroups" });
    pub const setregid = first(&.{ "setregid32", "setregid" });
    pub const setresgid = first(&.{ "setresgid32", "setresgid" });
    pub const setresuid = first(&.{ "setresuid32", "setresuid" });
    pub const setreuid = first(&.{ "setreuid32", "setreuid" });
    pub const setuid = first(&.{ "setuid32", "setuid" });
};

/// The value as a register has it: numbers with a sign keep it, upper halves are dropped.
inline fn toArg(x: anytype) Arg {
    return switch (@typeInfo(@TypeOf(x))) {
        .null => 0,
        .pointer, .optional => @intFromPtr(x),
        .comptime_int => @truncate(@as(u64, @bitCast(@as(i64, x)))),
        .int => |info| if (info.signedness == .signed)
            @truncate(@as(u64, @bitCast(@as(i64, x))))
        else
            @truncate(@as(u64, x)),
        else => @compileError("not for a register: " ++ @typeName(@TypeOf(x))),
    };
}

/// A system call; an error is -errno.
pub inline fn call(number: SYS, args: anytype) isize {
    var a: [args.len]Arg = undefined;
    inline for (args, 0..) |x, i| a[i] = toArg(x);
    const r: usize = switch (args.len) {
        0 => linux.syscall0(number),
        1 => linux.syscall1(number, a[0]),
        2 => linux.syscall2(number, a[0], a[1]),
        3 => linux.syscall3(number, a[0], a[1], a[2]),
        4 => linux.syscall4(number, a[0], a[1], a[2], a[3]),
        5 => linux.syscall5(number, a[0], a[1], a[2], a[3], a[4]),
        6 => linux.syscall6(number, a[0], a[1], a[2], a[3], a[4], a[5]),
        // MIPS o32.
        7 => linux.syscall7(number, a[0], a[1], a[2], a[3], a[4], a[5], a[6]),
        else => comptime unreachable,
    };
    return @bitCast(r);
}

extern "c" fn __syscall_cp(Arg, Arg, Arg, Arg, Arg, Arg, Arg) c_long;

/// `call` as a cancellation point.
pub inline fn cancel(number: SYS, args: anytype) isize {
    var a: [6]Arg = @splat(0);
    inline for (args, 0..) |x, i| a[i] = toArg(x);
    return __syscall_cp(@backingInt(number), a[0], a[1], a[2], a[3], a[4], a[5]);
}

pub inline fn neg(comptime e: E) isize {
    return -@as(isize, @backingInt(e));
}

/// The result of a system call as C's functions give it: an error goes to `errno`.
pub fn ret(r: isize) c_long {
    if (r < 0 and r > -4096) {
        @branchHint(.unlikely);
        std.c._errno().* = @intCast(-r);
        return -1;
    }
    return r;
}

/// `ret` for the functions that return an `int`.
pub fn int(r: isize) c_int {
    return @truncate(ret(r));
}

pub fn fail(comptime e: E) c_int {
    setErrno(e);
    return -1;
}

pub inline fn setErrno(comptime e: E) void {
    std.c._errno().* = @backingInt(e);
}

pub inline fn errnoIs(comptime e: E) bool {
    return std.c._errno().* == @as(c_int, @backingInt(e));
}

/// The registers of a number of 64 bits, in the order of memory.
pub inline fn wide(x: i64) if (split) struct { Arg, Arg } else struct { Arg } {
    const bits: u64 = @bitCast(x);
    if (!split) return .{bits};
    const low: u32 = @truncate(bits);
    const high: u32 = @truncate(bits >> 32);
    return if (arch.endian() == .little) .{ low, high } else .{ high, low };
}

/// `wide` after an odd number of arguments: some processors leave a register out there.
pub inline fn wideOdd(x: i64) if (even_pairs) struct { Arg, Arg, Arg } else @TypeOf(wide(0)) {
    if (!even_pairs) return wide(x);
    const pair = wide(x);
    return .{ 0, pair[0], pair[1] };
}

/// The two `long`s of `preadv` and its like: the lower bits first, everywhere.
pub inline fn halves(x: i64) struct { c_long, c_long } {
    return .{ @truncate(x), @truncate(x >> 32) };
}

// Times.

pub const time_t = i64;

pub const Timespec = if (!long32) extern struct {
    sec: c_longlong,
    nsec: c_long,
} else if (arch.endian() == .little) extern struct {
    sec: c_longlong,
    nsec: c_long,
    _: c_int = 0,
} else extern struct {
    sec: c_longlong,
    _: c_int = 0,
    nsec: c_long,
};

pub const Timeval = extern struct { sec: c_longlong, usec: c_longlong };
pub const Itimerval = extern struct { interval: Timeval, value: Timeval };

/// The numbers of a system call with times.
pub fn Timed(comptime old_name: []const u8, comptime new_name: []const u8) type {
    return struct {
        /// Times are two numbers of 64 bits.
        pub const new: SYS = first(&.{ new_name, old_name });
        /// Times are two `long`s of 32 bits: for systems before Linux 5.1. Null where there is no
        /// such thing.
        pub const old: ?SYS = if (has(new_name) and has(old_name)) @field(SYS, old_name) else null;
    };
}

/// How a function with a time is called in a program: where C's times once had 32 bits, those with
/// 64 bits have a second name, and the first is that of the old function (musl's `compat/time32`).
pub fn timeName(comptime name: [:0]const u8, comptime new_name: [:0]const u8) [:0]const u8 {
    return if (internal.redir_time64) new_name else name;
}

pub extern "c" fn __clone(
    *const fn (?*anyopaque) callconv(.c) c_int,
    ?*anyopaque,
    c_int,
    ?*anyopaque,
    ?*c_int,
    usize,
    ?*c_int,
) c_int;

const c = struct {
    extern "c" fn nanosleep(*const Timespec, ?*Timespec) c_int;
    extern "c" fn __nanosleep_time64(*const Timespec, ?*Timespec) c_int;
    extern "c" fn setitimer(c_int, *const Itimerval, ?*Itimerval) c_int;
    extern "c" fn __setitimer_time64(c_int, *const Itimerval, ?*Itimerval) c_int;
    extern "c" fn clock_gettime(c_int, *Timespec) c_int;
    extern "c" fn __clock_gettime64(c_int, *Timespec) c_int;
    extern "c" fn clock_settime(c_int, *const Timespec) c_int;
    extern "c" fn __clock_settime64(c_int, *const Timespec) c_int;
};
pub const nanosleep = if (internal.redir_time64) c.__nanosleep_time64 else c.nanosleep;
pub const setitimer = if (internal.redir_time64) c.__setitimer_time64 else c.setitimer;
pub const clock_gettime = if (internal.redir_time64) c.__clock_gettime64 else c.clock_gettime;
pub const clock_settime = if (internal.redir_time64) c.__clock_settime64 else c.clock_settime;

pub fn is32(seconds: i64) bool {
    return seconds == @as(i32, @truncate(seconds));
}

pub fn clamp32(seconds: i64) c_long {
    return @intCast(std.math.clamp(seconds, std.math.minInt(i32), std.math.maxInt(i32)));
}

/// A call that waits until or for a time, a cancellation point: `before` and `after` are the
/// arguments around it. Times too great for an old system become its greatest.
pub inline fn timedWait(comptime numbers: type, before: anytype, time: ?*const Timespec, after: anytype) isize {
    const new_time: [2]c_longlong = if (time) |t| .{ t.sec, t.nsec } else .{ 0, 0 };
    const new: ?*const [2]c_longlong = if (time != null) &new_time else null;
    if (comptime numbers.old == null) return cancel(numbers.new, before ++ .{new} ++ after);

    if (!is32(new_time[0])) {
        const r = cancel(numbers.new, before ++ .{new} ++ after);
        if (r != neg(.NOSYS)) return r;
    }
    const old_time: [2]c_long = .{ clamp32(new_time[0]), @intCast(new_time[1]) };
    const old: ?*const [2]c_long = if (time != null) &old_time else null;
    return cancel(numbers.old.?, before ++ .{old} ++ after);
}

// Structures.

pub const Iovec = extern struct { base: ?*anyopaque, len: usize };

pub const Rlimit = extern struct {
    cur: c_ulonglong,
    max: c_ulonglong,

    pub const infinity = ~@as(c_ulonglong, 0);
    /// What the system calls infinite.
    pub const system_infinity: c_ulonglong = if (arch.isMips()) std.math.maxInt(c_ulong) / 2 else infinity;

    /// Every value that the system means as infinite becomes C's.
    pub fn fix(limit: *Rlimit) void {
        if (limit.cur >= system_infinity) limit.cur = infinity;
        if (limit.max >= system_infinity) limit.max = infinity;
    }
};

pub const RLIMIT = struct {
    pub const FSIZE = 1;
    pub const NPROC = if (arch.isMips()) 8 else 6;
    pub const NOFILE = if (arch.isMips()) 5 else 7;
};

pub const Rusage = extern struct {
    utime: Timeval,
    stime: Timeval,
    /// `ru_maxrss` to `ru_nivcsw`.
    slots: [14]c_long,
    _: [16]c_long,

    /// From a system call that gives 18 numbers of 64 bits.
    pub fn fromWide(ru: *Rusage, k: *const [18]c_longlong) void {
        ru.utime = .{ .sec = k[0], .usec = k[1] };
        ru.stime = .{ .sec = k[2], .usec = k[3] };
        for (&ru.slots, k[4..]) |*slot, x| slot.* = @truncate(x);
    }

    /// Where to let the system write its structure, whose times are `long`s: the numbers after
    /// them come to their places.
    pub fn place(ru: *Rusage) *align(@alignOf(c_long)) [4]c_long {
        return @ptrFromInt(@intFromPtr(&ru.slots) - 4 * @sizeOf(c_long));
    }

    /// After the system has written to `place`.
    pub fn widen(ru: *Rusage) void {
        if (!long32) return;
        const k = ru.place().*;
        ru.utime = .{ .sec = k[0], .usec = k[1] };
        ru.stime = .{ .sec = k[2], .usec = k[3] };
    }
};

pub const Sysinfo = extern struct {
    uptime: c_ulong,
    loads: [3]c_ulong,
    totalram: c_ulong,
    freeram: c_ulong,
    sharedram: c_ulong,
    bufferram: c_ulong,
    totalswap: c_ulong,
    freeswap: c_ulong,
    procs: c_ushort,
    pad: c_ushort,
    totalhigh: c_ulong,
    freehigh: c_ulong,
    mem_unit: c_uint,
    _: [256]u8,
};

pub const Winsize = extern struct { row: c_ushort, col: c_ushort, xpixel: c_ushort, ypixel: c_ushort };

pub const Utsname = extern struct {
    sysname: [65]u8,
    nodename: [65]u8,
    release: [65]u8,
    version: [65]u8,
    machine: [65]u8,
    domainname: [65]u8,
};

/// C's `va_list` as a parameter: where it is an array, and where it is a structure that is passed
/// in memory, that is the address of the structure.
pub const VaArg = switch (@typeInfo(std.lang.VaList)) {
    .pointer => std.lang.VaList,
    else => if (arch.isArm()) std.lang.VaList else *std.lang.VaList,
};

pub inline fn vaArg(ap: *std.lang.VaList) VaArg {
    return if (VaArg == *std.lang.VaList) ap else ap.*;
}

// Numbers.

/// The flags of `open`. musl has `LARGEFILE` where the system ignores it, too.
pub const O = struct {
    pub const RDONLY = 0;
    pub const WRONLY = 1;
    pub const RDWR = 2;
    pub const CREAT = if (arch.isMips()) 0o400 else 0o100;
    pub const EXCL = if (arch.isMips()) 0o2000 else 0o200;
    pub const NOCTTY = if (arch.isMips()) 0o4000 else 0o400;
    pub const TRUNC = 0o1000;
    pub const NONBLOCK = if (arch.isMips()) 0o200 else 0o4000;
    pub const CLOEXEC = 0o2000000;
    pub const PATH = 0o10000000;
    pub const DIRECTORY = if (old_places) 0o40000 else 0o200000;
    pub const NOFOLLOW = if (old_places) 0o100000 else 0o400000;
    pub const TMPFILE = 0o20000000 | DIRECTORY;
    pub const LARGEFILE = if (arch.isMips())
        0o20000
    else if (arch.isPowerpc())
        0o200000
    else if (old_places)
        0o400000
    else
        0o100000;

    const old_places = arch.isAarch64() or arch.isArm() or arch == .m68k or arch.isPowerpc();
};

pub const F = struct {
    pub const DUPFD = 0;
    pub const GETFD = 1;
    pub const SETFD = 2;
    pub const GETFL = 3;
    pub const SETFL = 4;
    /// Locks with offsets of 64 bits.
    pub const GETLK = if (arch.isMips()) (if (long32) 33 else 14) else if (long32 and !is_x32) 12 else 5;
    pub const SETLK = if (arch.isMips() and long32) 34 else if (long32 and !is_x32) 13 else 6;
    pub const SETLKW = if (arch.isMips() and long32) 35 else if (long32 and !is_x32) 14 else 7;
    pub const GETOWN = if (arch.isMips()) 23 else 9;
    pub const SETOWN_EX = 15;
    pub const GETOWN_EX = 16;
    pub const DUPFD_CLOEXEC = 1030;

    pub const RDLCK = 0;
    pub const WRLCK = 1;
    pub const UNLCK = 2;
};
pub const FD_CLOEXEC = 1;

pub const AT = struct {
    pub const FDCWD = -100;
    pub const SYMLINK_NOFOLLOW = 0x100;
    pub const EACCESS = 0x200;
    pub const NO_AUTOMOUNT = 0x800;
    pub const EMPTY_PATH = 0x1000;
};

/// The requests of `ioctl` for terminals.
pub const T = struct {
    pub const CGETS: c_int = if (arch.isPowerpc()) ior('t', 19, 44) else if (arch.isMips()) 0x540d else 0x5401;
    /// The first of three: now, after the output, and with the input thrown away.
    pub const CSETS: c_int = if (arch.isPowerpc()) iow('t', 20, 44) else if (arch.isMips()) 0x540e else 0x5402;
    pub const CSBRK: c_int = if (arch.isPowerpc()) io('t', 29) else if (arch.isMips()) 0x5405 else 0x5409;
    pub const CXONC: c_int = if (arch.isPowerpc()) io('t', 30) else if (arch.isMips()) 0x5406 else 0x540a;
    pub const CFLSH: c_int = if (arch.isPowerpc()) io('t', 31) else if (arch.isMips()) 0x5407 else 0x540b;
    pub const IOCSCTTY: c_int = if (arch.isMips()) 0x5480 else 0x540e;
    pub const IOCGPGRP: c_int = if (old_numbers) ior('t', 119, 4) else 0x540f;
    pub const IOCSPGRP: c_int = if (old_numbers) iow('t', 118, 4) else 0x5410;
    pub const IOCGWINSZ: c_int = if (old_numbers) ior('t', 104, 8) else 0x5413;
    pub const IOCSWINSZ: c_int = if (old_numbers) iow('t', 103, 8) else 0x5414;
    pub const IOCGSID: c_int = if (arch.isMips()) 0x7416 else 0x5429;
    pub const IOCGPTN: c_int = ior('T', 0x30, 4);
    pub const IOCSPTLCK: c_int = iow('T', 0x31, 4);

    const old_numbers = arch.isMips() or arch.isPowerpc();
};

const old_ioc = arch.isMips() or arch.isPowerpc();

/// A request with a kind, a number and the size of what it reads or writes.
fn ioc(dir: u32, kind: u32, number: u32, size: u32) c_int {
    return @bitCast((dir << if (old_ioc) 29 else 30) | (size << 16) | (kind << 8) | number);
}
const ioc_read: u32 = 2;
const ioc_write: u32 = if (old_ioc) 4 else 1;

pub fn io(kind: u32, number: u32) c_int {
    return ioc(if (old_ioc) 1 else 0, kind, number, 0);
}
pub fn ior(kind: u32, number: u32, size: u32) c_int {
    return ioc(ioc_read, kind, number, size);
}
pub fn iow(kind: u32, number: u32, size: u32) c_int {
    return ioc(ioc_write, kind, number, size);
}
pub fn iowr(kind: u32, number: u32, size: u32) c_int {
    return ioc(ioc_read | ioc_write, kind, number, size);
}

// Names of files.

pub const fd_path_len = 15 + 3 * @sizeOf(c_int);

/// The name of an open file in /proc.
pub fn fdPath(buf: *[fd_path_len]u8, fd: c_int) [*:0]const u8 {
    internal.__procfdname(buf, @bitCast(fd));
    return @ptrCast(buf);
}

/// Whether `fd` is open: some calls refuse files that are only open as places (`O.PATH`), and then
/// their name in /proc helps.
pub fn isOpen(fd: c_int) bool {
    return call(nr.fcntl, .{ fd, F.GETFD }) >= 0;
}

test clamp32 {
    try std.testing.expect(is32(0x7fffffff) and is32(-0x80000000));
    try std.testing.expect(!is32(0x80000000) and !is32(-0x80000001));
    try std.testing.expectEqual(@as(c_long, 0x7fffffff), clamp32(1 << 40));
    try std.testing.expectEqual(@as(c_long, -0x80000000), clamp32(-(1 << 40)));
    try std.testing.expectEqual(@as(c_long, -5), clamp32(-5));
}
