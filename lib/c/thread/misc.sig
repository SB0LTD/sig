//! What can be asked of or done to a thread: signals, priority, name. Also `pthread_once`,
//! `pthread_atfork`, and the rest of C11's threads.

const builtin = @import("builtin");
const std = @import("std");
const linux = std.os.linux;

const symbol = @import("../../c.sig").symbol;
const internal = @import("../internal.sig");
const cancel = @import("cancel.sig");
const numbered = @import("sem.sig").numbered;
const no = internal.no;
const __syscall = internal.__syscall;
const pthread_t = internal.pthread_t;
const pthread_once_t = internal.pthread_once_t;
const sigset_t = internal.sigset_t;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&pthread_self, "pthread_self");
        symbol(&pthread_self, "thrd_current");
        symbol(&pthread_equal, "pthread_equal");
        symbol(&pthread_equal, "thrd_equal");
        symbol(&pthread_kill, "pthread_kill");
        symbol(&pthread_sigmask, "pthread_sigmask");
        symbol(&pthread_getcpuclockid, "pthread_getcpuclockid");
        symbol(&pthread_setschedprio, "pthread_setschedprio");
        symbol(&pthread_setschedparam, "pthread_setschedparam");
        symbol(&pthread_getschedparam, "pthread_getschedparam");
        symbol(&pthread_setconcurrency, "pthread_setconcurrency");
        symbol(&pthread_getconcurrency, "pthread_getconcurrency");
        symbol(&pthread_setname_np, "pthread_setname_np");
        symbol(&pthread_getname_np, "pthread_getname_np");
        symbol(&__pthread_once, "__pthread_once");
        symbol(&__pthread_once, "pthread_once");
        symbol(&__pthread_once_full, "__pthread_once_full");
        symbol(&call_once, "call_once");
        symbol(&pthread_atfork, "pthread_atfork");
        symbol(&__fork_handler, "__fork_handler");
        symbol(&thrd_sleep, if (internal.redir_time64) "__thrd_sleep_time64" else "thrd_sleep");
        symbol(&thrd_yield, "thrd_yield");
    }
}

fn pthread_self() callconv(.c) pthread_t {
    return internal.__pthread_self();
}
fn pthread_equal(a: pthread_t, b: pthread_t) callconv(.c) c_int {
    return @intFromBool(a == b);
}

// --------------------------------------------------------------------------------- Signals

pub fn pthread_kill(t: pthread_t, sig: c_int) callconv(.c) c_int {
    var set: sigset_t = undefined;
    // All signals, also those of the C library: `pthread_cancel` uses this, and it has to work
    // when it is cancelled at any place.
    internal.__block_all_sigs(&set);
    internal.__lock(&t.killlock[0]);
    const r: c_int = if (t.tid != 0)
        @intCast(-__syscall(.tkill, .{ t.tid, sig }))
    else if (@as(c_uint, @bitCast(sig)) >= internal._NSIG) no(.INVAL) else 0;
    internal.__unlock(&t.killlock[0]);
    internal.__restore_sigs(&set);
    return r;
}

pub fn pthread_sigmask(how: c_int, noalias set: ?*const sigset_t, noalias old: ?*sigset_t) callconv(.c) c_int {
    if (set != null and @as(c_uint, @bitCast(how)) -% @as(c_uint, linux.SIG.BLOCK) > 2) return no(.INVAL);
    const r: c_int = @intCast(-__syscall(.rt_sigprocmask, .{ how, set, old, internal.kernel_sigset_size }));
    if (r == 0) if (old) |o| hideReserved(o);
    return r;
}
/// Nobody shall see that SIGTIMER, SIGCANCEL and SIGSYNCCALL are blocked.
fn hideReserved(set: *sigset_t) void {
    for (internal.SIGTIMER - 1..internal.SIGSYNCCALL) |bit|
        set.__bits[bit / @bitSizeOf(c_ulong)] &= ~(@as(c_ulong, 1) << @intCast(bit % @bitSizeOf(c_ulong)));
}

// -------------------------------------------------------------------------------- Priority

fn pthread_getcpuclockid(t: pthread_t, clockid: *internal.clockid_t) callconv(.c) c_int {
    clockid.* = @bitCast(@as(c_uint, @bitCast(-t.tid - 1)) *% 8 +% 6);
    return 0;
}

/// Calls `f` with the number of a thread, which stays its number meanwhile.
fn withTid(t: pthread_t, context: anytype, comptime f: fn (c_int, @TypeOf(context)) isize) c_int {
    var set: sigset_t = undefined;
    internal.__block_app_sigs(&set);
    internal.__lock(&t.killlock[0]);
    const r: c_int = if (t.tid == 0) no(.SRCH) else @intCast(-f(t.tid, context));
    internal.__unlock(&t.killlock[0]);
    internal.__restore_sigs(&set);
    return r;
}
fn pthread_setschedprio(t: pthread_t, prio: c_int) callconv(.c) c_int {
    return withTid(t, &prio, struct {
        fn f(tid: c_int, p: *const c_int) isize {
            return __syscall(.sched_setparam, .{ tid, p });
        }
    }.f);
}
fn pthread_setschedparam(t: pthread_t, policy: c_int, param: *const anyopaque) callconv(.c) c_int {
    const Args = struct { policy: c_int, param: *const anyopaque };
    return withTid(t, Args{ .policy = policy, .param = param }, struct {
        fn f(tid: c_int, a: Args) isize {
            return __syscall(.sched_setscheduler, .{ tid, a.policy, a.param });
        }
    }.f);
}
fn pthread_getschedparam(t: pthread_t, noalias policy: *c_int, noalias param: *anyopaque) callconv(.c) c_int {
    const Args = struct { policy: *c_int, param: *anyopaque };
    return withTid(t, Args{ .policy = policy, .param = param }, struct {
        fn f(tid: c_int, a: Args) isize {
            const r = __syscall(.sched_getparam, .{ tid, a.param });
            if (r == 0) a.policy.* = @intCast(__syscall(.sched_getscheduler, .{tid}));
            return r;
        }
    }.f);
}
fn pthread_setconcurrency(val: c_int) callconv(.c) c_int {
    return if (val < 0) no(.INVAL) else if (val > 0) no(.AGAIN) else 0;
}
fn pthread_getconcurrency() callconv(.c) c_int {
    return 0;
}

// ------------------------------------------------------------------------------------ Name

extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
extern "c" fn close(fd: c_int) c_int;
extern "c" fn read(fd: c_int, buf: [*]u8, len: usize) isize;
extern "c" fn write(fd: c_int, buf: [*]const u8, len: usize) isize;
const PR_SET_NAME = 15;
const PR_GET_NAME = 16;

fn openName(t: pthread_t, how: linux.O) c_int {
    var buf: [48]u8 = undefined;
    return open(numbered(&buf, "/proc/self/task/", @intCast(t.tid), "/comm"), @bitCast(how));
}

fn pthread_setname_np(t: pthread_t, name: [*:0]const u8) callconv(.c) c_int {
    var len: usize = 0;
    while (name[len] != 0) {
        len += 1;
        if (len > 15) return no(.RANGE);
    }
    if (t == internal.__pthread_self())
        return @intCast(-__syscall(.prctl, .{ PR_SET_NAME, name, 0, 0, 0 }));

    var status: c_int = 0;
    var cs: c_int = undefined;
    _ = internal.__pthread_setcancelstate(internal.PTHREAD_CANCEL_DISABLE, &cs);
    const fd = openName(t, .{ .ACCMODE = .WRONLY, .CLOEXEC = true });
    if (fd < 0 or write(fd, name, len) < 0) status = internal.getErrno();
    if (fd >= 0) _ = close(fd);
    _ = internal.__pthread_setcancelstate(cs, null);
    return status;
}

fn pthread_getname_np(t: pthread_t, name: [*]u8, size: usize) callconv(.c) c_int {
    if (size < 16) return no(.RANGE);
    if (t == internal.__pthread_self())
        return @intCast(-__syscall(.prctl, .{ PR_GET_NAME, name, 0, 0, 0 }));

    var status: c_int = 0;
    var cs: c_int = undefined;
    _ = internal.__pthread_setcancelstate(internal.PTHREAD_CANCEL_DISABLE, &cs);
    const fd = openName(t, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    const len = if (fd < 0) -1 else read(fd, name, size);
    // The last one is the end of the line.
    if (len < 0) status = internal.getErrno() else if (len > 0) name[@intCast(len - 1)] = 0;
    if (fd >= 0) _ = close(fd);
    _ = internal.__pthread_setcancelstate(cs, null);
    return status;
}

// ------------------------------------------------------------------------------------ Once

/// The states: 0 not done, 1 a thread does it, 2 done, 3 a thread does it and others wait.
fn undo(control: ?*anyopaque) callconv(.c) void {
    const state: *c_int = @ptrCast(@alignCast(control));
    // All of them, because 0 does not say that somebody waits.
    if (internal.a_swap(state, 0) == 3) internal.__wake(state, -1, 1);
}

pub fn __pthread_once_full(control: *pthread_once_t, init: *const fn () callconv(.c) void) callconv(.c) c_int {
    while (true) {
        switch (internal.a_cas(control, 0, 1)) {
            0 => {
                var cb: internal.struct___ptcb = undefined;
                cancel._pthread_cleanup_push(&cb, &undo, control);
                init();
                cancel._pthread_cleanup_pop(&cb, 0);
                if (internal.a_swap(control, 2) == 3) internal.__wake(control, -1, 1);
                return 0;
            },
            1 => _ = internal.a_cas(control, 1, 3),
            2 => return 0,
            else => {},
        }
        internal.__wait(control, null, 3, 1);
    }
}
pub fn __pthread_once(control: *pthread_once_t, init: *const fn () callconv(.c) void) callconv(.c) c_int {
    // This thread has to see what `init` did.
    if (internal.a_load(control) == 2) {
        internal.a_barrier();
        return 0;
    }
    return __pthread_once_full(control, init);
}
fn call_once(flag: *pthread_once_t, func: *const fn () callconv(.c) void) callconv(.c) void {
    _ = __pthread_once(flag, func);
}

// ------------------------------------------------------------------------------------ Fork

const Hook = ?*const fn () callconv(.c) void;
const Hooks = extern struct { prepare: Hook, parent: Hook, child: Hook, prev: ?*Hooks, next: ?*Hooks };
var hooks: ?*Hooks = null;
var hooks_lock: c_int = 0;
extern "c" fn malloc(size: usize) ?*anyopaque;

/// -1 before a fork, 0 after it, 1 after it in the new process. The last ones come first before
/// it, and last after it; `hooks` is at the other end meanwhile.
pub fn __fork_handler(who: c_int) callconv(.c) void {
    if (hooks == null) return;
    if (who < 0) {
        internal.__lock(&hooks_lock);
        var p = hooks;
        while (p) |h| : (p = h.next) {
            if (h.prepare) |f| f();
            hooks = h;
        }
    } else {
        var p = hooks;
        while (p) |h| : (p = h.prev) {
            if (if (who == 0) h.parent else h.child) |f| f();
            hooks = h;
        }
        internal.__unlock(&hooks_lock);
    }
}

fn pthread_atfork(prepare: Hook, parent: Hook, child: Hook) callconv(.c) c_int {
    const new: *Hooks = @ptrCast(@alignCast(malloc(@sizeOf(Hooks)) orelse return no(.NOMEM)));
    internal.__lock(&hooks_lock);
    new.* = .{ .prepare = prepare, .parent = parent, .child = child, .prev = null, .next = hooks };
    if (hooks) |first| first.prev = new;
    hooks = new;
    internal.__unlock(&hooks_lock);
    return 0;
}

// ------------------------------------------------------------------------------------- C11

extern "c" fn __clock_nanosleep(clk: c_int, flags: c_int, req: *const internal.timespec, rem: ?*internal.timespec) c_int;

fn thrd_sleep(req: *const internal.timespec, rem: ?*internal.timespec) callconv(.c) c_int {
    return switch (__clock_nanosleep(0, 0, req, rem)) {
        0 => 0,
        no(.INTR) => -1, // C11 says so.
        else => -2,
    };
}
fn thrd_yield() callconv(.c) void {
    _ = __syscall(.sched_yield, .{});
}

test hideReserved {
    var set: sigset_t = .{ .__bits = @splat(~@as(c_ulong, 0)) };
    hideReserved(&set);
    if (@bitSizeOf(c_ulong) == 64) {
        try std.testing.expectEqual(~@as(c_ulong, 0x380000000), set.__bits[0]);
    } else {
        try std.testing.expectEqual(~@as(c_ulong, 0x80000000), set.__bits[0]);
        try std.testing.expectEqual(~@as(c_ulong, 3), set.__bits[1]);
    }
}
