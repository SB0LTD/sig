//! Waiting for a place in memory to change, and the two locks of the library that are made of it.

const builtin = @import("builtin");
const std = @import("std");
const linux = std.os.linux;
const minInt = std.math.minInt;

const symbol = @import("../../c.sig").symbol;
const internal = @import("../internal.sig");
const timespec = internal.timespec;
const a_cas = internal.a_cas;
const a_fetch_add = internal.a_fetch_add;
const a_load = internal.a_load;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&__lock, "__lock");
        symbol(&__unlock, "__unlock");
        symbol(&__wait, "__wait");
        symbol(&__timedwait, "__timedwait");
        symbol(&__timedwait_cp, "__timedwait_cp");
        symbol(&__vm_wait, "__vm_wait");
        symbol(&__vm_lock, "__vm_lock");
        symbol(&__vm_unlock, "__vm_unlock");
        symbol(&__vmlock_lockptr, "__vmlock_lockptr");
    }
}

const locked = minInt(c_int);

/// The sign bit says that it is locked; the rest counts the threads that have it or wait for it.
/// It does nothing while the process has one thread.
pub fn __lock(l: *c_int) callconv(.c) void {
    const libc = &internal.__libc;
    const need_locks = @atomicLoad(i8, &libc.need_locks, .monotonic);
    if (need_locks == 0) return;
    var current = a_cas(l, 0, locked + 1);
    if (need_locks < 0) @atomicStore(i8, &libc.need_locks, 0, .monotonic);
    if (current == 0) return;
    // For a few others: try again some times.
    for (0..10) |_| {
        if (current < 0) current -%= locked + 1;
        const val = a_cas(l, current, locked +% (current + 1));
        if (val == current) return;
        current = val;
    }
    // Now this thread counts as one of them.
    current = a_fetch_add(l, 1) +% 1;
    while (true) {
        // Somebody has it, and will wake this thread.
        if (current < 0) {
            internal.__futexwait(l, current, 1);
            current -%= locked + 1;
        }
        const val = a_cas(l, current, locked +% current);
        if (val == current) return;
        current = val;
    }
}

pub fn __unlock(l: *c_int) callconv(.c) void {
    // Not locked if there was one thread.
    if (a_load(l) < 0) {
        if (a_fetch_add(l, -(locked + 1)) != locked + 1) internal.__wake(l, 1, 1);
    }
}

/// Waits while `addr` has the value `val`.
pub fn __wait(addr: *c_int, waiters: ?*c_int, val: c_int, priv: c_int) callconv(.c) void {
    var spins: u32 = 100;
    while (spins != 0 and (waiters == null or a_load(waiters.?) == 0)) : (spins -= 1) {
        if (a_load(addr) != val) return;
        internal.a_spin();
    }
    if (waiters) |w| internal.a_inc(w);
    while (a_load(addr) == val) internal.__futexwait(addr, val, priv);
    if (waiters) |w| internal.a_dec(w);
}

/// An operation with a time for the kernel. `cancel`: the thread can be cancelled meanwhile.
inline fn futex(comptime cancel: bool, addr: *c_int, op: c_int, val: c_int, to: ?*const timespec) isize {
    const call = struct {
        inline fn f(nr: linux.SYS, args: anytype) isize {
            return if (cancel) internal.syscall_cp_raw(nr, args) else internal.__syscall(nr, args);
        }
    }.f;
    const nosys = internal.neg(.NOSYS);
    const SYS_futex = internal.SYS_futex;
    var short: [2]c_long = undefined;
    var time: ?*const anyopaque = to;
    if (comptime internal.sysNumber("futex_time64")) |SYS_futex_time64| {
        const s = if (to) |t| t.tv_sec else 0;
        const ns = if (to) |t| t.tv_nsec else 0;
        if (SYS_futex == SYS_futex_time64 or !internal.fits32(s)) {
            const long: [2]i64 = .{ s, ns };
            const r = call(SYS_futex_time64, .{ addr, op, val, if (to != null) &long else null });
            if (SYS_futex == SYS_futex_time64 or r != nosys) return r;
        }
        short = .{ internal.clamp32(s), ns };
        if (to != null) time = &short;
    }
    const r = call(SYS_futex, .{ addr, op, val, time });
    if (!cancel or r != nosys) return r;
    return call(SYS_futex, .{ addr, op & ~@as(c_int, internal.FUTEX_PRIVATE), val, time });
}

pub fn __futex4(addr: *c_int, op: c_int, val: c_int, to: ?*const timespec) isize {
    return futex(false, addr, op, val, to);
}

extern "c" fn __clock_gettime(clk: c_int, ts: *timespec) c_int;

/// Waits for a change of `val` until the time `at`. Returns 0 or an error, of EINTR, ETIMEDOUT,
/// ECANCELED and EINVAL.
pub fn __timedwait_cp(addr: *c_int, val: c_int, clk: c_int, at: ?*const timespec, priv: c_int) callconv(.c) c_int {
    const no = internal.no;
    var to: timespec = .{};
    if (at) |t| {
        if (t.tv_nsec < 0 or t.tv_nsec >= 1000000000) return no(.INVAL);
        if (__clock_gettime(clk, &to) != 0) return no(.INVAL);
        to.tv_sec = t.tv_sec -% to.tv_sec;
        to.tv_nsec = t.tv_nsec - to.tv_nsec;
        if (to.tv_nsec < 0) {
            to.tv_sec -%= 1;
            to.tv_nsec += 1000000000;
        }
        if (to.tv_sec < 0) return no(.TIMEDOUT);
    }
    const flag: c_int = if (priv != 0) internal.FUTEX_PRIVATE else 0;
    const r = -futex(true, addr, internal.FUTEX_WAIT | flag, val, if (at != null) &to else null);
    return switch (r) {
        // Old kernels also say so after a handler with SA_RESTART. Without any other handler it
        // cannot be right.
        @backingInt(internal.E.INTR) => if (a_load(&@import("../signal.sig").__eintr_valid_flag) == 0) 0 else no(.INTR),
        @backingInt(internal.E.TIMEDOUT), @backingInt(internal.E.CANCELED) => @intCast(r),
        else => 0,
    };
}

pub fn __timedwait(addr: *c_int, val: c_int, clk: c_int, at: ?*const timespec, priv: c_int) callconv(.c) c_int {
    var cs: c_int = undefined;
    _ = internal.__pthread_setcancelstate(internal.PTHREAD_CANCEL_DISABLE, &cs);
    const r = __timedwait_cp(addr, val, clk, at, priv);
    _ = internal.__pthread_setcancelstate(cs, null);
    return r;
}

/// How many threads use memory that `munmap` must not take away yet; who waits for that.
var vmlock: [2]c_int = .{ 0, 0 };
pub const __vmlock_lockptr: *c_int = &vmlock[0];

pub fn __vm_wait() callconv(.c) void {
    while (true) {
        const tmp = a_load(&vmlock[0]);
        if (tmp == 0) return;
        __wait(&vmlock[0], &vmlock[1], tmp, 1);
    }
}
pub fn __vm_lock() callconv(.c) void {
    internal.a_inc(&vmlock[0]);
}
pub fn __vm_unlock() callconv(.c) void {
    if (a_fetch_add(&vmlock[0], -1) == 1 and a_load(&vmlock[1]) != 0) internal.__wake(&vmlock[0], -1, 1);
}
