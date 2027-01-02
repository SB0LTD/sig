//! Types, system calls and small text helpers shared by the files of `network`.

const builtin = @import("builtin");
const std = @import("std");
const linux = std.os.linux;
const arch = builtin.cpu.arch;

pub const symbol = @import("../../c.sig").symbol;

pub const E = linux.E;
pub const AF = linux.AF;
pub const SOCK = linux.SOCK;
pub const FD_CLOEXEC = 1;

pub const IPPROTO_TCP = 6;
pub const IPPROTO_UDP = 17;
pub const IPPROTO_IPV6 = 41;

/// `LONG_MAX > INT_MAX`. False for x32 and n32.
pub const long64 = @sizeOf(c_long) == 8;
const is_x32 = arch == .x86_64 and builtin.abi.isX32();

/// Processors whose C library had a 32-bit `time_t` once: functions that take a time have another symbol name there
/// (`_REDIR_TIME64` in `bits/alltypes.h`).
pub const redir_time64 = switch (arch) {
    .arm, .armeb, .thumb, .thumbeb, .x86, .m68k, .powerpc, .powerpcle => true,
    else => arch.isMips() and !long64,
};

pub const socklen_t = u32;

pub const Timespec = if (long64) extern struct {
    sec: i64,
    nsec: c_long,
} else if (arch.endian() == .big) extern struct {
    sec: i64,
    pad: c_int = 0,
    nsec: c_long,
} else extern struct {
    sec: i64,
    nsec: c_long,
    pad: c_int = 0,
};

pub const Timeval = extern struct {
    sec: i64,
    usec: i64,
};

pub const InAddr = extern struct {
    /// In network byte order.
    addr: u32 = 0,
};

pub const In6Addr = extern struct {
    bytes: [16]u8 align(4) = @splat(0),
};

/// Only the part that all kinds of address have.
pub const SockAddrAny = extern struct {
    family: u16,
    data: [14]u8,
};

pub const SockAddrIn = extern struct {
    family: u16 = AF.INET,
    port: u16 = 0,
    addr: [4]u8 align(4) = @splat(0),
    zero: [8]u8 = @splat(0),
};

pub const SockAddrIn6 = extern struct {
    family: u16 = AF.INET6,
    port: u16 = 0,
    flowinfo: u32 = 0,
    addr: [16]u8 align(4) = @splat(0),
    scope_id: u32 = 0,
};

pub const SockAddr = extern union {
    any: SockAddrAny,
    in: SockAddrIn,
    in6: SockAddrIn6,

    pub const zero: SockAddr = .{ .in6 = .{ .family = 0 } };
};

pub const Iovec = extern struct {
    base: ?[*]u8,
    len: usize,
};

/// The kernel has `size_t` where POSIX wants `int` and `socklen_t`: on 64-bit processors the other halves are padding
/// that must be zero in system calls.
pub const MsgHdr = if (!long64) extern struct {
    name: ?*anyopaque = null,
    namelen: socklen_t = 0,
    iov: ?[*]Iovec = null,
    iovlen: c_int = 0,
    control: ?[*]u8 = null,
    controllen: socklen_t = 0,
    flags: c_int = 0,
} else if (arch.endian() == .big) extern struct {
    name: ?*anyopaque = null,
    namelen: socklen_t = 0,
    iov: ?[*]Iovec = null,
    pad1: c_int = 0,
    iovlen: c_int = 0,
    control: ?[*]u8 = null,
    pad2: c_int = 0,
    controllen: socklen_t = 0,
    flags: c_int = 0,
} else extern struct {
    name: ?*anyopaque = null,
    namelen: socklen_t = 0,
    iov: ?[*]Iovec = null,
    iovlen: c_int = 0,
    pad1: c_int = 0,
    control: ?[*]u8 = null,
    controllen: socklen_t = 0,
    pad2: c_int = 0,
    flags: c_int = 0,
};

pub const MMsgHdr = extern struct {
    hdr: MsgHdr,
    len: c_uint,
};

/// Functions of the rest of the C library.
pub const c = struct {
    pub extern "c" fn malloc(size: usize) ?*anyopaque;
    pub extern "c" fn calloc(count: usize, size: usize) ?*anyopaque;
    pub extern "c" fn realloc(old: ?*anyopaque, size: usize) ?*anyopaque;
    pub extern "c" fn free(old: ?*anyopaque) void;
    pub extern "c" fn close(fd: c_int) c_int;
    pub extern "c" fn poll(fds: [*]PollFd, count: c_ulong, timeout: c_int) c_int;
    pub extern "c" fn mbstowcs(out: ?*anyopaque, in: [*:0]const u8, count: usize) usize;
    pub extern "c" fn pthread_setcancelstate(state: c_int, old: ?*c_int) c_int;
    pub extern "c" fn _pthread_cleanup_push(cb: *CleanupFrame, func: *const fn (?*anyopaque) callconv(.c) void, arg: ?*anyopaque) void;
    pub extern "c" fn _pthread_cleanup_pop(cb: *CleanupFrame, run: c_int) void;
    pub extern "c" fn __syscall_cp(Arg, Arg, Arg, Arg, Arg, Arg, Arg) isize;
    pub extern "c" fn __lctrans_cur(msg: [*:0]const u8) [*:0]const u8;
    pub extern "c" fn __lock(lock: *c_int) void;
    pub extern "c" fn __unlock(lock: *c_int) void;

    extern "c" fn clock_gettime(clock: c_int, ts: *Timespec) c_int;
    extern "c" fn __clock_gettime64(clock: c_int, ts: *Timespec) c_int;
};
pub const clockGettime = if (redir_time64) c.__clock_gettime64 else c.clock_gettime;
pub const CLOCK_REALTIME = 0;
pub const CLOCK_MONOTONIC = 1;

pub const PollFd = extern struct {
    fd: c_int,
    events: c_short = 0,
    revents: c_short = 0,
};

/// `struct __ptcb`
pub const CleanupFrame = extern struct {
    func: ?*const fn (?*anyopaque) callconv(.c) void,
    arg: ?*anyopaque,
    next: ?*CleanupFrame,
};

/// Turns cancellation off and gives back what `restoreCancel` needs.
pub fn disableCancel() c_int {
    var old: c_int = undefined;
    _ = c.pthread_setcancelstate(1, &old);
    return old;
}

pub fn restoreCancel(old: c_int) void {
    _ = c.pthread_setcancelstate(old, null);
}

pub fn getErrno() E {
    return @fromBackingInt(@intCast(std.c._errno().*));
}

pub fn setErrno(e: E) void {
    std.c._errno().* = @backingInt(e);
}

/// The value a system call gives for an error.
pub fn failure(e: E) isize {
    return -@as(isize, @backingInt(e));
}

/// `__syscall_ret`: sets `errno` and gives -1 for an error.
pub fn result(r: isize) isize {
    if (r < 0 and r > -4096) {
        @branchHint(.unlikely);
        std.c._errno().* = @intCast(-r);
        return -1;
    }
    return r;
}

pub fn resultInt(r: isize) c_int {
    return @truncate(result(r));
}

const Arg = linux.syscall_arg_t;

fn register(x: anytype) usize {
    return switch (@typeInfo(@TypeOf(x))) {
        .pointer, .optional => @intFromPtr(x),
        .comptime_int => x,
        .int => |info| if (info.signedness == .signed) @bitCast(@as(isize, x)) else x,
        else => comptime unreachable,
    };
}

fn rawSyscall(comptime nr: linux.SYS, comptime cancel_point: bool, a: [6]usize) isize {
    if (cancel_point) return c.__syscall_cp(@backingInt(nr), a[0], a[1], a[2], a[3], a[4], a[5]);
    return @bitCast(@as(usize, linux.syscall6(nr, a[0], a[1], a[2], a[3], a[4], a[5])));
}

/// A system call that is not one of the socket calls. Gives the kernel's value.
pub inline fn syscall(comptime nr: linux.SYS, comptime cancel_point: bool, args: anytype) isize {
    return rawSyscall(nr, cancel_point, registers(args));
}

inline fn registers(args: anytype) [6]usize {
    var regs: [6]usize = @splat(0);
    inline for (args, 0..) |arg, i| regs[i] = register(arg);
    return regs;
}

/// The numbers are those of `socketcall`.
pub const Call = enum(u8) {
    socket = 1,
    bind = 2,
    connect = 3,
    listen = 4,
    accept = 5,
    getsockname = 6,
    getpeername = 7,
    socketpair = 8,
    sendto = 11,
    recvfrom = 12,
    shutdown = 13,
    setsockopt = 14,
    getsockopt = 15,
    sendmsg = 16,
    recvmsg = 17,
    accept4 = 18,
};

/// Newer kernels have a system call for each socket function on every processor; older ones only `socketcall` on some.
/// Gives the kernel's value.
pub inline fn socketcall(comptime call: Call, comptime cancel_point: bool, args: anytype) isize {
    return socketcallRegs(call, cancel_point, registers(args));
}

fn socketcallRegs(comptime call: Call, comptime cancel_point: bool, regs: [6]usize) isize {
    // accept4 with no flags is accept: unused registers are zero.
    const nr: linux.SYS = comptime if (call == .accept and !@hasField(linux.SYS, "accept"))
        .accept4
    else
        @field(linux.SYS, @tagName(call));
    const r = rawSyscall(nr, cancel_point, regs);
    if (@hasField(linux.SYS, "socketcall")) {
        if (r == failure(.NOSYS)) {
            var block = regs;
            return rawSyscall(.socketcall, cancel_point, .{ @backingInt(call), @intFromPtr(&block), 0, 0, 0, 0 });
        }
    }
    return r;
}

/// SO_* values that differ between processors.
pub const so = struct {
    pub const SOL_SOCKET = if (arch.isMips()) 65535 else 1;

    pub const RCVTIMEO_OLD = if (arch.isMips()) 0x1006 else if (arch.isPowerpc()) 18 else 20;
    pub const SNDTIMEO_OLD = if (arch.isMips()) 0x1005 else if (arch.isPowerpc()) 19 else 21;
    pub const TIMESTAMP_OLD = 29;
    pub const TIMESTAMPNS_OLD = 35;

    const time64 = !long64 and !is_x32;
    pub const RCVTIMEO = if (time64) 66 else RCVTIMEO_OLD;
    pub const SNDTIMEO = if (time64) 67 else SNDTIMEO_OLD;
    pub const TIMESTAMP = if (time64) 63 else TIMESTAMP_OLD;
    pub const TIMESTAMPNS = if (time64) 64 else TIMESTAMPNS_OLD;
};

pub const MSG = struct {
    pub const CTRUNC = 0x8;
    pub const TRUNC = 0x20;
    pub const DONTWAIT = 0x40;
    pub const NOSIGNAL = 0x4000;
    pub const FASTOPEN = 0x20000000;
};

pub const isSpace = std.ascii.isWhitespace;

/// The length of a C string, but not more than `max`.
pub fn lengthUpTo(s: [*:0]const u8, max: usize) usize {
    var n: usize = 0;
    while (n < max and s[n] != 0) n += 1;
    return n;
}

pub const Number = struct {
    value: c_ulong,
    /// Where the number ends; 0 if there is none.
    end: usize,
};

/// `strtoul` without `errno`.
pub fn parseNumber(s: []const u8, base: u8) Number {
    const start = for (s, 0..) |ch, i| {
        if (!isSpace(ch)) break i;
    } else return .{ .value = 0, .end = 0 };
    var i = start;
    const negative = s[i] == '-';
    if (negative or s[i] == '+') i += 1;

    var radix: u8 = base;
    if (base == 0 or base == 16) {
        const hex = i + 2 < s.len and s[i] == '0' and (s[i + 1] | 32) == 'x' and digit(s[i + 2], 16) != null;
        if (hex) {
            i += 2;
            radix = 16;
        } else if (base == 0) {
            radix = if (i < s.len and s[i] == '0') 8 else 10;
        }
    }

    const first = i;
    var value: c_ulong = 0;
    var overflow = false;
    while (i < s.len) : (i += 1) {
        const d = digit(s[i], radix) orelse break;
        const mul = @mulWithOverflow(value, radix);
        const add = @addWithOverflow(mul[0], d);
        if (mul[1] != 0 or add[1] != 0) overflow = true;
        value = add[0];
    }
    if (i == first) return .{ .value = 0, .end = 0 };
    if (overflow) return .{ .value = std.math.maxInt(c_ulong), .end = i };
    return .{ .value = if (negative) 0 -% value else value, .end = i };
}

pub fn digit(ch: u8, radix: u8) ?u8 {
    const d = switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'z' => ch - 'a' + 10,
        'A'...'Z' => ch - 'A' + 10,
        else => return null,
    };
    return if (d < radix) d else null;
}

/// Text put together in a buffer that is known to be large enough.
pub const Text = struct {
    buf: []u8,
    len: usize = 0,

    pub fn char(t: *Text, ch: u8) void {
        t.buf[t.len] = ch;
        t.len += 1;
    }

    pub fn string(t: *Text, s: []const u8) void {
        @memcpy(t.buf[t.len..][0..s.len], s);
        t.len += s.len;
    }

    /// In lower case, without leading zeros.
    pub fn number(t: *Text, value: u32, radix: u8) void {
        var digits: [10]u8 = undefined;
        var i: usize = digits.len;
        var rest = value;
        while (true) {
            i -= 1;
            digits[i] = "0123456789abcdef"[rest % radix];
            rest /= radix;
            if (rest == 0) break;
        }
        t.string(digits[i..]);
    }

    /// Ends the text with a zero and gives it back without.
    pub fn finish(t: *Text) [:0]u8 {
        t.buf[t.len] = 0;
        return t.buf[0..t.len :0];
    }
};

/// Reads a text file line by line from a file descriptor, as `fgets` on a `FILE` of its own does.
pub const Lines = struct {
    fd: c_int,
    pos: usize = 0,
    end: usize = 0,
    at_end: bool = false,
    failed: bool = false,
    buf: [1024]u8 = undefined,

    /// Null and `errno` if the file cannot be opened.
    pub fn open(path: [*:0]const u8) ?Lines {
        var flags: linux.O = .{ .CLOEXEC = true };
        if (@hasField(linux.O, "LARGEFILE")) flags.LARGEFILE = true;
        const fd = result(@bitCast(@as(usize, linux.open(path, flags, 0))));
        if (fd < 0) return null;
        return .{ .fd = @intCast(fd) };
    }

    pub fn close(f: *Lines) void {
        _ = linux.close(f.fd);
    }

    pub fn getc(f: *Lines) ?u8 {
        if (f.pos == f.end) {
            if (f.at_end or f.failed) return null;
            const n = result(@bitCast(@as(usize, linux.read(f.fd, &f.buf, f.buf.len))));
            if (n <= 0) {
                if (n == 0) f.at_end = true else f.failed = true;
                return null;
            }
            f.pos = 0;
            f.end = @intCast(n);
        }
        defer f.pos += 1;
        return f.buf[f.pos];
    }

    /// A line with its newline, or the part of it that fits. Text after a zero byte is left out, as C would.
    pub fn next(f: *Lines, line: []u8) ?[]u8 {
        var n: usize = 0;
        while (n + 1 < line.len) {
            line[n] = f.getc() orelse {
                if (n == 0 or f.failed) return null;
                break;
            };
            n += 1;
            if (line[n - 1] == '\n') break;
        }
        const text = line[0..n];
        return text[0 .. std.mem.findScalar(u8, text, 0) orelse n];
    }

    /// The same, where a comment after '#' is replaced by a newline.
    pub fn nextWithoutComment(f: *Lines, line: []u8) ?[]u8 {
        const text = f.next(line) orelse return null;
        const hash = std.mem.findScalar(u8, text, '#') orelse return text;
        text[hash] = '\n';
        return text[0 .. hash + 1];
    }
};

/// The first index from `start` on that holds a space (or none), or the length.
pub fn skipTo(text: []const u8, start: usize, space: bool) usize {
    var i = start;
    while (i < text.len and isSpace(text[i]) != space) i += 1;
    return i;
}

test parseNumber {
    const expectEqual = std.testing.expectEqual;
    try expectEqual(Number{ .value = 80, .end = 3 }, parseNumber(" 80/tcp", 10));
    try expectEqual(Number{ .value = 0x7f, .end = 4 }, parseNumber("0x7F.1", 0));
    try expectEqual(Number{ .value = 8, .end = 3 }, parseNumber("010", 0));
    try expectEqual(Number{ .value = 0, .end = 1 }, parseNumber("0xg", 0));
    try expectEqual(Number{ .value = 0, .end = 0 }, parseNumber("x", 10));
    try expectEqual(Number{ .value = 0, .end = 0 }, parseNumber("  ", 10));
    try expectEqual(Number{ .value = 0xab, .end = 2 }, parseNumber("ab:", 16));
    try expectEqual(std.math.maxInt(c_ulong), parseNumber("99999999999999999999999", 10).value);
}

test Text {
    var buf: [32]u8 = undefined;
    var t: Text = .{ .buf = &buf };
    t.number(0, 10);
    t.char('.');
    t.number(255, 16);
    t.string(" ok ");
    t.number(4294967295, 10);
    try std.testing.expectEqualStrings("0.ff ok 4294967295", t.finish());
}
