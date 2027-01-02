//! Semaphores. The value is in the first number, whose sign bit says that somebody waits; the
//! second number counts those that wait, and the third is 128 if only this process uses it.

const builtin = @import("builtin");
const std = @import("std");

const symbol = @import("../../c.sig").symbol;
const timeName = @import("../sys/call.sig").timeName;
const internal = @import("../internal.sig");
const stat = @import("../stat.sig");
const a_cas = internal.a_cas;
const a_load = internal.a_load;
const no = internal.no;
const sem_t = internal.sem_t;
const timespec = internal.timespec;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&sem_init, "sem_init");
        symbol(&sem_destroy, "sem_destroy");
        symbol(&sem_getvalue, "sem_getvalue");
        symbol(&sem_post, "sem_post");
        symbol(&sem_trywait, "sem_trywait");
        symbol(&sem_wait, "sem_wait");
        symbol(&sem_timedwait, timeName("sem_timedwait", "__sem_timedwait_time64"));
        symbol(&sem_open, "sem_open");
        symbol(&sem_close, "sem_close");
        symbol(&sem_unlink, "sem_unlink");
        symbol(&__sem_open_lockptr, "__sem_open_lockptr");
    }
}

const max = 0x7fffffff;
const waiting: c_int = @bitCast(@as(c_uint, 0x80000000));

pub fn sem_init(sem: *sem_t, pshared: c_int, value: c_uint) callconv(.c) c_int {
    if (value > max) return internal.fail(.INVAL);
    sem.__val[0] = @intCast(value);
    sem.__val[1] = 0;
    sem.__val[2] = if (pshared != 0) 0 else 128;
    return 0;
}
fn sem_destroy(_: *sem_t) callconv(.c) c_int {
    return 0;
}
fn sem_getvalue(sem: *sem_t, valp: *c_int) callconv(.c) c_int {
    valp.* = a_load(&sem.__val[0]) & max;
    return 0;
}

/// May be called in signal handlers.
pub fn sem_post(sem: *sem_t) callconv(.c) c_int {
    const priv = sem.__val[2];
    while (true) {
        const val = a_load(&sem.__val[0]);
        const waiters = a_load(&sem.__val[1]);
        if (val & max == max) return internal.fail(.OVERFLOW);
        var new = val + 1;
        if (waiters <= 1) new &= max;
        if (a_cas(&sem.__val[0], val, new) != val) continue;
        if (val < 0) internal.__wake(&sem.__val[0], if (waiters > 1) 1 else -1, priv);
        return 0;
    }
}

fn sem_trywait(sem: *sem_t) callconv(.c) c_int {
    while (true) {
        const val = a_load(&sem.__val[0]);
        if (val & max == 0) return internal.fail(.AGAIN);
        if (a_cas(&sem.__val[0], val, val -% 1) == val) return 0;
    }
}

fn leave(waiters: ?*anyopaque) callconv(.c) void {
    internal.a_dec(@ptrCast(@alignCast(waiters)));
}

pub fn sem_timedwait(sem: *sem_t, at: ?*const timespec) callconv(.c) c_int {
    const CLOCK_REALTIME = 0;
    const cancel = @import("cancel.sig");
    internal.__testcancel();
    if (sem_trywait(sem) == 0) return 0;

    var spins: u32 = 100;
    while (spins != 0 and a_load(&sem.__val[0]) & max == 0 and a_load(&sem.__val[1]) == 0) : (spins -= 1) internal.a_spin();

    while (sem_trywait(sem) != 0) {
        const priv = sem.__val[2];
        internal.a_inc(&sem.__val[1]);
        _ = a_cas(&sem.__val[0], 0, waiting);
        var cb: internal.struct___ptcb = undefined;
        cancel._pthread_cleanup_push(&cb, &leave, &sem.__val[1]);
        const r = internal.__timedwait_cp(&sem.__val[0], waiting, CLOCK_REALTIME, at, priv);
        cancel._pthread_cleanup_pop(&cb, 1);
        if (r != 0) {
            internal.setErrno(r);
            return -1;
        }
    }
    return 0;
}
pub fn sem_wait(sem: *sem_t) callconv(.c) c_int {
    return sem_timedwait(sem, null);
}

// -------------------------------------------------------------------------- With a name

const SEM_NSEMS_MAX = 256;
const NAME_MAX = 255;
const MAP_FAILED = ~@as(usize, 0);
const Entry = extern struct { ino: u64, sem: ?*sem_t, refcnt: c_int };

/// All that this process has open. An `ino` opened twice is one semaphore.
var semtab: ?*[SEM_NSEMS_MAX]Entry = null;
var table_lock: c_int = 0;
pub const __sem_open_lockptr: *c_int = &table_lock;

const O = std.os.linux.O;
const O_CREAT: c_int = @bitCast(O{ .CREAT = true });
const O_EXCL: c_int = @bitCast(O{ .EXCL = true });
const open_flags: c_int = @bitCast(O{ .ACCMODE = .RDWR, .NOFOLLOW = true, .CLOEXEC = true, .NONBLOCK = true });

extern "c" fn __shm_mapname(name: [*:0]const u8, buf: [*]u8) ?[*:0]u8;
extern "c" fn shm_unlink(name: [*:0]const u8) c_int;
extern "c" fn calloc(n: usize, size: usize) ?*anyopaque;
extern "c" fn access(path: [*:0]const u8, mode: c_int) c_int;
extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
extern "c" fn close(fd: c_int) c_int;
extern "c" fn write(fd: c_int, buf: *const anyopaque, len: usize) isize;
extern "c" fn link(from: [*:0]const u8, to: [*:0]const u8) c_int;
extern "c" fn unlink(path: [*:0]const u8) c_int;
extern "c" fn mmap(addr: ?*anyopaque, len: usize, prot: c_int, flags: c_int, fd: c_int, off: i64) usize;
extern "c" fn munmap(addr: *anyopaque, len: usize) c_int;
extern "c" fn __clock_gettime(clk: c_int, ts: *timespec) c_int;

const SEM_FAILED: ?*sem_t = null;

fn sem_open(given: [*:0]const u8, flags_arg: c_int, ...) callconv(.c) ?*sem_t {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    const flags = flags_arg & (O_CREAT | O_EXCL);
    // Without O_CREAT nobody gave these.
    const mode: c_uint = if (flags & O_CREAT != 0) @cVaArg(&ap, c_uint) & 0o666 else 0;
    const value: c_uint = if (flags & O_CREAT != 0) @cVaArg(&ap, c_uint) else 0;

    var buf: [NAME_MAX + 10]u8 = undefined;
    const name = __shm_mapname(given, &buf) orelse return SEM_FAILED;

    internal.__lock(&table_lock);
    const table = semtab orelse blk: {
        const memory = calloc(SEM_NSEMS_MAX, @sizeOf(Entry)) orelse {
            internal.__unlock(&table_lock);
            return SEM_FAILED;
        };
        semtab = @ptrCast(@alignCast(memory));
        break :blk semtab.?;
    };
    // A place for this one, because there is no way back after the file exists.
    var slot: ?usize = null;
    var cnt: c_int = 0;
    for (table, 0..) |*e, i| {
        cnt += e.refcnt;
        if (e.sem == null and slot == null) slot = i;
    }
    if (cnt == max or slot == null) {
        internal.setErrno(no(.MFILE));
        internal.__unlock(&table_lock);
        return SEM_FAILED;
    }
    const reserved: *sem_t = @ptrFromInt(std.mem.alignBackward(usize, MAP_FAILED, @alignOf(sem_t)));
    table[slot.?].sem = reserved;
    internal.__unlock(&table_lock);

    var cs: c_int = undefined;
    _ = internal.__pthread_setcancelstate(internal.PTHREAD_CANCEL_DISABLE, &cs);
    var st: stat.Stat = undefined;
    const opened = openFile(name, flags, mode, value, &st);
    if (opened == null) {
        _ = internal.__pthread_setcancelstate(cs, null);
        internal.__lock(&table_lock);
        table[slot.?].sem = null;
        internal.__unlock(&table_lock);
        return SEM_FAILED;
    }

    var sem = opened.?;
    internal.__lock(&table_lock);
    for (table, 0..) |*e, i| if (e.ino == st.ino) {
        // It is there already.
        _ = munmap(sem, @sizeOf(sem_t));
        table[slot.?].sem = null;
        slot = i;
        sem = e.sem.?;
        break;
    };
    const entry = &table[slot.?];
    entry.refcnt += 1;
    entry.sem = sem;
    entry.ino = st.ino;
    internal.__unlock(&table_lock);
    _ = internal.__pthread_setcancelstate(cs, null);
    return sem;
}

/// Maps a semaphore of an open file, and closes the file.
fn mapFile(fd: c_int, st: *stat.Stat) ?*sem_t {
    const PROT_READ_WRITE = 3;
    const MAP_SHARED = 1;
    defer _ = close(fd);
    if (stat.fstat(fd, st) < 0) return null;
    const map = mmap(null, @sizeOf(sem_t), PROT_READ_WRITE, MAP_SHARED, fd, 0);
    return if (map == MAP_FAILED) null else @ptrFromInt(map);
}

fn openFile(name: [*:0]const u8, flags: c_int, mode: c_uint, value: c_uint, st: *stat.Stat) ?*sem_t {
    const exclusive = flags == O_CREAT | O_EXCL;
    // To know it early is cheaper.
    if (exclusive and access(name, 0) == 0) {
        internal.setErrno(no(.EXIST));
        return null;
    }
    var have_value = false;
    var new: sem_t = std.mem.zeroes(sem_t);
    while (true) {
        if (!exclusive) {
            const fd = open(name, open_flags);
            if (fd >= 0) return mapFile(fd, st);
            if (internal.getErrno() != no(.NOENT)) return null;
        }
        if (flags & O_CREAT == 0) return null;
        if (!have_value) {
            have_value = true;
            if (sem_init(&new, 1, value) != 0) return null;
        }
        // The file gets its name when it has its contents, and if no other has the name.
        var ts: timespec = .{};
        _ = __clock_gettime(0, &ts);
        var tmp: [64]u8 = undefined;
        const path = numbered(&tmp, "/dev/shm/tmp-", @intCast(ts.tv_nsec), "");
        const fd = open(path, O_CREAT | O_EXCL | open_flags, mode);
        if (fd < 0) {
            if (internal.getErrno() == no(.EXIST)) continue;
            return null;
        }
        if (write(fd, &new, @sizeOf(sem_t)) != @sizeOf(sem_t)) {
            _ = close(fd);
            _ = unlink(path);
            return null;
        }
        const sem = mapFile(fd, st) orelse {
            _ = unlink(path);
            return null;
        };
        const e = if (link(path, name) != 0) internal.getErrno() else 0;
        _ = unlink(path);
        if (e == 0) return sem;
        _ = munmap(sem, @sizeOf(sem_t));
        // Somebody else made it meanwhile: then that one.
        if (e != no(.EXIST) or exclusive) return null;
    }
}

/// `before`, a number, `after`.
pub fn numbered(buf: []u8, before: []const u8, number: c_uint, after: []const u8) [*:0]u8 {
    var n: usize = 0;
    for (before) |ch| {
        buf[n] = ch;
        n += 1;
    }
    var digits: [10]u8 = undefined;
    var at: usize = digits.len;
    var left = number;
    while (true) {
        at -= 1;
        digits[at] = @intCast('0' + left % 10);
        left /= 10;
        if (left == 0) break;
    }
    for ([_][]const u8{ digits[at..], after }) |part| for (part) |ch| {
        buf[n] = ch;
        n += 1;
    };
    buf[n] = 0;
    return @ptrCast(buf.ptr);
}

fn sem_close(sem: *sem_t) callconv(.c) c_int {
    internal.__lock(&table_lock);
    for (semtab.?) |*e| if (e.sem == sem) {
        e.refcnt -= 1;
        if (e.refcnt != 0) break;
        e.sem = null;
        e.ino = 0;
        internal.__unlock(&table_lock);
        _ = munmap(sem, @sizeOf(sem_t));
        return 0;
    };
    internal.__unlock(&table_lock);
    return 0;
}

fn sem_unlink(name: [*:0]const u8) callconv(.c) c_int {
    return shm_unlink(name);
}

test numbered {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("/proc/self/task/4711/comm", std.mem.span(numbered(&buf, "/proc/self/task/", 4711, "/comm")));
    try std.testing.expectEqualStrings("a0", std.mem.span(numbered(&buf, "a", 0, "")));
}
