//! What the parts of stdio share: the layout of `FILE`, its locks, and the steps between its two modes.
//! Other files of `lib/c` may import this one.

const builtin = @import("builtin");
const std = @import("std");
const linux = std.os.linux;
const symbol = @import("../../c.sig").symbol;
const internal = @import("../internal.sig");

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&lockfile, "__lockfile");
        symbol(&unlockfile, "__unlockfile");
        symbol(&toRead, "__toread");
        symbol(&toWrite, "__towrite");
        symbol(&underflow, "__uflow");
        symbol(&overflow, "__overflow");
        symbol(&writeBuffered, "__fwritex");
    }
}

/// For names that musl's C files also define as weak dummies: there a second weak symbol could lose.
pub inline fn strong(comptime item: anytype, comptime name: []const u8) void {
    @export(item, .{ .name = name, .linkage = .strong, .visibility = .hidden });
}

/// Room in front of each buffer for characters that are put back.
pub const unget = 8;
pub const buffer_size = 1024;
pub const eof = -1;
pub const off_t = linux.off_t;
pub const wchar_t = std.c.wchar_t;
pub const wint_t = std.c.wint_t;
pub const weof: wint_t = @bitCast(@as(c_int, -1));
pub const mb_len_max = 4;

/// Bits of `FILE.flags`.
pub const Flag = struct {
    /// Not from `malloc`: `fclose` does not free it.
    pub const permanent = 1;
    pub const no_read = 4;
    pub const no_write = 8;
    pub const at_end = 16;
    pub const failed = 32;
    /// `setvbuf` was called.
    pub const buffer_set = 64;
    pub const append = 128;
};

/// musl's `struct _IO_FILE`. While reading, `rpos..rend` is what the buffer still holds. While writing,
/// `wbase..wpos` is not written yet and the buffer ends at `wend`. The pointers of the other mode are null.
pub const FILE = extern struct {
    flags: c_uint = 0,
    rpos: [*c]u8 = null,
    rend: [*c]u8 = null,
    close: ?*const fn (*FILE) callconv(.c) c_int = null,
    wend: [*c]u8 = null,
    wpos: [*c]u8 = null,
    mustbezero_1: ?*anyopaque = null,
    wbase: [*c]u8 = null,
    read: ?*const fn (*FILE, [*c]u8, usize) callconv(.c) usize = null,
    write: ?*const fn (*FILE, [*c]const u8, usize) callconv(.c) usize = null,
    seek: ?*const fn (*FILE, off_t, c_int) callconv(.c) off_t = null,
    buf: [*c]u8 = null,
    buf_size: usize = 0,
    prev: ?*FILE = null,
    next: ?*FILE = null,
    fd: c_int = 0,
    pipe_pid: c_int = 0,
    lockcount: c_long = 0,
    /// Below 0 for bytes, above 0 for wide characters, 0 if not decided.
    mode: c_int = 0,
    /// The thread that holds the lock; below 0: only one thread exists, no lock is taken.
    lock: c_int = 0,
    /// The character that flushes the buffer, or -1.
    lbf: c_int = 0,
    cookie: ?*anyopaque = null,
    off: off_t = 0,
    getln_buf: [*c]u8 = null,
    mustbezero_2: ?*anyopaque = null,
    shend: [*c]u8 = null,
    shlim: off_t = 0,
    shcnt: off_t = 0,
    prev_locked: ?*FILE = null,
    next_locked: ?*FILE = null,
    locale: internal.locale_t = null,

    /// `const locked = f.acquire(); defer f.release(locked);`
    pub inline fn acquire(f: *FILE) bool {
        return internal.a_load(&f.lock) >= 0 and lockfile(f) != 0;
    }

    pub inline fn release(f: *FILE, locked: bool) void {
        if (locked) unlockfile(f);
    }

    pub inline fn get(f: *FILE) c_int {
        if (f.rpos == f.rend) return underflow(f);
        const byte = f.rpos.*;
        f.rpos += 1;
        return byte;
    }

    pub inline fn put(f: *FILE, byte: u8) c_int {
        if (byte == f.lbf or f.wpos == f.wend) return overflow(f, byte);
        f.wpos.* = byte;
        f.wpos += 1;
        return byte;
    }

    /// What can be read without a system call.
    pub inline fn readable(f: *const FILE) []u8 {
        const n = distance(f.rend, f.rpos);
        return if (n == 0) &.{} else f.rpos[0..n];
    }

    /// What is written but not flushed.
    pub inline fn pending(f: *const FILE) usize {
        return distance(f.wpos, f.wbase);
    }

    pub inline fn hasFailed(f: *const FILE) bool {
        return (f.flags & Flag.failed) != 0;
    }

    pub inline fn atEnd(f: *const FILE) bool {
        return (f.flags & Flag.at_end) != 0;
    }

    pub inline fn touch(f: *FILE) void {
        f.mode |= f.mode -% 1;
    }

    pub inline fn leaveWriting(f: *FILE) void {
        f.wpos = null;
        f.wbase = null;
        f.wend = null;
    }

    pub inline fn leaveReading(f: *FILE) void {
        f.rpos = null;
        f.rend = null;
    }
};

pub inline fn distance(end: [*c]const u8, start: [*c]const u8) usize {
    return @intFromPtr(end) -% @intFromPtr(start);
}

pub const thread = internal.__pthread_self;

pub inline fn isThreaded() bool {
    return internal.__libc.threaded != 0;
}

pub fn fail(comptime code: linux.E) void {
    internal.setErrno(internal.no(code));
}

/// The result of a system call as C has it: -1 and `errno`, or the value.
pub fn result(rc: usize) isize {
    return internal.ret(@bitCast(rc));
}

// Locks.

pub const maybe_waiters = 0x40000000;

/// 0 if this thread had the lock already.
pub fn lockfile(f: *FILE) callconv(.c) c_int {
    const tid = thread().tid;
    if ((internal.a_load(&f.lock) & ~@as(c_int, maybe_waiters)) == tid) return 0;
    if (internal.a_cas(&f.lock, 0, tid) == 0) return 1;
    while (true) {
        const owner = internal.a_cas(&f.lock, 0, tid | maybe_waiters);
        if (owner == 0) return 1;
        const waited = owner | maybe_waiters;
        if (owner == waited or internal.a_cas(&f.lock, owner, waited) == owner) internal.__futexwait(&f.lock, waited, 1);
    }
}

pub fn unlockfile(f: *FILE) callconv(.c) void {
    if ((internal.a_swap(&f.lock, 0) & maybe_waiters) != 0) internal.__wake(&f.lock, 1, 1);
}

/// The lock for one character: it does not ask who the thread is unless it has to. False if this thread
/// has the lock, or none is needed.
pub inline fn acquireBriefly(f: *FILE) bool {
    const owner = internal.a_load(&f.lock);
    if (owner < 0 or (owner != 0 and (owner & ~@as(c_int, maybe_waiters)) == thread().tid)) return false;
    if (internal.a_cas(&f.lock, 0, maybe_waiters - 1) != 0) _ = lockfile(f);
    return true;
}

// Modes.

pub fn toRead(f: *FILE) callconv(.c) c_int {
    f.touch();
    if (f.wpos != f.wbase) _ = f.write.?(f, null, 0);
    f.leaveWriting();
    if ((f.flags & Flag.no_read) != 0) {
        f.flags |= Flag.failed;
        return eof;
    }
    f.rpos = f.buf + f.buf_size;
    f.rend = f.rpos;
    return if (f.atEnd()) eof else 0;
}

pub fn toWrite(f: *FILE) callconv(.c) c_int {
    f.touch();
    if ((f.flags & Flag.no_write) != 0) {
        f.flags |= Flag.failed;
        return eof;
    }
    f.leaveReading();
    f.wpos = f.buf;
    f.wbase = f.buf;
    f.wend = f.buf + f.buf_size;
    return 0;
}

/// The next character when the buffer is empty.
pub fn underflow(f: *FILE) callconv(.c) c_int {
    var byte: u8 = undefined;
    if (toRead(f) == 0 and f.read.?(f, &byte, 1) == 1) return byte;
    return eof;
}

/// Writes a character when the buffer is full, or it ends the line.
pub fn overflow(f: *FILE, char: c_int) callconv(.c) c_int {
    const byte: u8 = @truncate(@as(c_uint, @bitCast(char)));
    if (f.wend == null and toWrite(f) != 0) return eof;
    if (f.wpos != f.wend and byte != f.lbf) {
        f.wpos.* = byte;
        f.wpos += 1;
        return byte;
    }
    if (f.write.?(f, &byte, 1) != 1) return eof;
    return byte;
}

pub fn writeBuffered(bytes: [*c]const u8, len: usize, f: *FILE) callconv(.c) usize {
    if (f.wend == null and toWrite(f) != 0) return 0;
    if (len > distance(f.wend, f.wpos)) return f.write.?(f, bytes, len);
    if (len == 0) return 0;

    var done: usize = 0;
    if (f.lbf >= 0) {
        // Up to the last newline at once, the rest into the buffer.
        done = if (std.mem.findScalarLast(u8, bytes[0..len], '\n')) |at| at + 1 else 0;
        if (done != 0) {
            const n = f.write.?(f, bytes, done);
            if (n < done) return n;
        }
    }
    const rest = bytes[done..len];
    if (rest.len != 0) {
        @memcpy(f.wpos[0..rest.len], rest);
        f.wpos += rest.len;
    }
    return len;
}

// Variable arguments.

pub const VaList = std.lang.VaList;

const VaKind = enum { value, address, word };
const va_kind: VaKind = switch (builtin.cpu.arch) {
    .arm, .armeb, .thumb, .thumbeb => .word,
    else => if (@typeInfo(VaList) == .@"struct") .address else .value,
};

/// `va_list` as a parameter of a C function. Where it is an array in C, and on aarch64 where it is a
/// large structure, that is an address; on ARM the one pointer in it.
pub const VaParam = switch (va_kind) {
    .value => VaList,
    .address => *VaList,
    .word => *anyopaque,
};

pub inline fn vaCopy(ap: VaParam) VaList {
    return switch (va_kind) {
        .value => ap,
        .address => ap.*,
        .word => .{ .__ap = ap },
    };
}
