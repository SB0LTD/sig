//! Condition variables of winpthreads (cond.c).
//!
//! The C has two semaphores, three critical sections and five counters for each. Here every waiting
//! thread is in a list, and a signal takes the first one off: none can be lost or taken by a
//! thread that began to wait later.
//!
//! Copyright (c) 2011-2016 mingw-w64 project, MIT license.

const builtin = @import("builtin");

const symbol = @import("../../../c.sig").symbol;
const win = @import("win.sig");
const time = @import("time.sig");
const core = @import("core.sig");
const mutex = @import("mutex.sig");
const attr = @import("attr.sig");
const Timespec32 = time.Timespec32;
const Timespec64 = time.Timespec64;
const pthread_mutex_t = mutex.pthread_mutex_t;
const no = win.no;

comptime {
    if (builtin.target.isMinGW()) {
        symbol(&pthread_cond_init, "pthread_cond_init");
        symbol(&pthread_cond_destroy, "pthread_cond_destroy");
        symbol(&pthread_cond_signal, "pthread_cond_signal");
        symbol(&pthread_cond_broadcast, "pthread_cond_broadcast");
        symbol(&pthread_cond_wait, "pthread_cond_wait");
        symbol(&pthread_cond_timedwait32, "pthread_cond_timedwait32");
        symbol(&pthread_cond_timedwait64, "pthread_cond_timedwait");
        symbol(&pthread_cond_timedwait64, "pthread_cond_timedwait64");
        symbol(&pthread_cond_timedwait32_relative_np, "pthread_cond_timedwait32_relative_np");
        symbol(&pthread_cond_timedwait64_relative_np, "pthread_cond_timedwait_relative_np");
        symbol(&pthread_cond_timedwait64_relative_np, "pthread_cond_timedwait64_relative_np");
    }
}

/// -1 from the static initializer, 0 when destroyed, or else a pointer to a `Cond`.
const pthread_cond_t = isize;

const Cond = struct { object: core.Object = .{} };

fn pthread_cond_init(variable: ?*pthread_cond_t, attributes: ?*const c_int) callconv(.c) c_int {
    const v = variable orelse return no(.INVAL);
    if (attributes) |a| if (a.* == attr.PROCESS_SHARED) return no(.NOSYS);
    const c = win.create(Cond) orelse return no(.NOMEM);
    v.* = @bitCast(@intFromPtr(c));
    return 0;
}

fn pthread_cond_destroy(variable: ?*pthread_cond_t) callconv(.c) c_int {
    const v = variable orelse return no(.INVAL);
    // Most likely nobody ever waited.
    if (@cmpxchgStrong(pthread_cond_t, v, -1, 0, .acq_rel, .acquire) == null) return 0;
    const c = switch (core.objectOf(Cond, v)) {
        .err => |e| return e,
        .object => |o| o,
    };
    c.object.lock.acquire();
    const used = c.object.queue.head != null;
    c.object.lock.release();
    if (used) return no(.BUSY);
    v.* = 0;
    c.object.awaitUsers();
    win.free(c);
    return 0;
}

fn pthread_cond_signal(variable: ?*pthread_cond_t) callconv(.c) c_int {
    return wakeWaiters(variable, false);
}

fn pthread_cond_broadcast(variable: ?*pthread_cond_t) callconv(.c) c_int {
    return wakeWaiters(variable, true);
}

fn wakeWaiters(variable: ?*pthread_cond_t, all: bool) c_int {
    const v = variable orelse return no(.INVAL);
    // Nobody has waited yet.
    if (@atomicLoad(pthread_cond_t, v, .acquire) == -1) return 0;
    const c = switch (core.objectOf(Cond, v)) {
        .err => |e| return e,
        .object => |o| o,
    };
    c.object.enter();
    const first = if (all) c.object.queue.popAll() else c.object.queue.pop();
    c.object.leave();
    core.Waiter.wakeAll(first);
    return 0;
}

fn waitUntil(variable: ?*pthread_cond_t, external: *pthread_mutex_t, deadline: time.Deadline) c_int {
    const c = switch (core.objectOf(Cond, variable)) {
        .err => |e| return e,
        .object => |o| o,
    };
    const self = core.current() orelse return no(.NOMEM);
    var w = core.Waiter.init(self) orelse return no(.NOMEM);
    self.enter();
    c.object.enter();
    c.object.queue.pushBack(&w);
    // Stays one of its users.
    c.object.lock.release();

    var cancelled = false;
    var result = mutex.pthread_mutex_unlock(external);
    if (result != 0) {
        // Not the owner. The C locks the mutex now nevertheless.
        _ = c.object.giveUp(&w);
        c.object.forget();
    } else {
        // If a signal was faster than the time or the cancellation, it counts: no other thread got it.
        const outcome = w.sleep(deadline, true);
        if (outcome != .signaled and c.object.giveUp(&w)) {
            if (outcome == .cancelled) cancelled = true else result = no(.TIMEDOUT);
        }
        c.object.forget();
        const e = mutex.pthread_mutex_lock(external);
        if (e != 0) result = e;
    }
    self.leave();
    if (cancelled) {
        // The handlers find the mutex locked.
        self.testCancel();
        return no(.INVAL);
    }
    return result;
}

fn pthread_cond_wait(c: ?*pthread_cond_t, m: *pthread_mutex_t) callconv(.c) c_int {
    return waitUntil(c, m, null);
}

fn pthread_cond_timedwait64(c: ?*pthread_cond_t, m: *pthread_mutex_t, limit: *const Timespec64) callconv(.c) c_int {
    return waitUntil(c, m, time.until(limit.*));
}
fn pthread_cond_timedwait32(c: ?*pthread_cond_t, m: *pthread_mutex_t, limit: *const Timespec32) callconv(.c) c_int {
    return waitUntil(c, m, time.until(limit.wide()));
}
fn pthread_cond_timedwait64_relative_np(c: ?*pthread_cond_t, m: *pthread_mutex_t, duration: *const Timespec64) callconv(.c) c_int {
    return waitUntil(c, m, time.after(duration.*));
}
fn pthread_cond_timedwait32_relative_np(c: ?*pthread_cond_t, m: *pthread_mutex_t, duration: *const Timespec32) callconv(.c) c_int {
    return waitUntil(c, m, time.after(duration.wide()));
}
