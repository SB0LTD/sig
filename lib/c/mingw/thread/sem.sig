//! Semaphores and barriers of winpthreads (sem.c, barrier.c).
//!
//! Copyright (c) 2011-2016 mingw-w64 project, MIT license.

const builtin = @import("builtin");
const std = @import("std");

const symbol = @import("../../../c.sig").symbol;
const win = @import("win.sig");
const time = @import("time.sig");
const core = @import("core.sig");
const attr = @import("attr.sig");
const Timespec32 = time.Timespec32;
const Timespec64 = time.Timespec64;
const fail = win.fail;
const no = win.no;

comptime {
    if (builtin.target.isMinGW()) {
        symbol(&sem_init, "sem_init");
        symbol(&sem_destroy, "sem_destroy");
        symbol(&sem_wait, "sem_wait");
        symbol(&sem_trywait, "sem_trywait");
        symbol(&sem_timedwait32, "sem_timedwait32");
        symbol(&sem_timedwait64, "sem_timedwait64");
        symbol(&sem_post, "sem_post");
        symbol(&sem_post_multiple, "sem_post_multiple");
        symbol(&sem_getvalue, "sem_getvalue");
        symbol(&sem_open, "sem_open");
        symbol(&sem_close, "sem_close");
        symbol(&sem_unlink, "sem_unlink");

        symbol(&pthread_barrier_init, "pthread_barrier_init");
        symbol(&pthread_barrier_destroy, "pthread_barrier_destroy");
        symbol(&pthread_barrier_wait, "pthread_barrier_wait");
    }
}

// -------------------------------------------------------------------------------- Semaphores

const Semaphore = struct {
    object: core.Object = .{},
    /// Less than 0: that many threads wait. `sem_getvalue` says so.
    value: c_int = 0,
};

const sem_t = ?*Semaphore;
const value_max = std.math.maxInt(c_int);

fn semaphoreOf(variable: ?*sem_t) ?*Semaphore {
    return (variable orelse return null).*;
}

fn sem_init(variable: ?*sem_t, shared: c_int, value: c_uint) callconv(.c) c_int {
    const v = variable orelse return fail(.INVAL);
    if (value > value_max) return fail(.INVAL);
    if (shared != attr.PROCESS_PRIVATE) return fail(.PERM);
    const s = win.create(Semaphore) orelse return fail(.NOMEM);
    s.value = @intCast(value);
    v.* = s;
    return 0;
}

fn sem_destroy(variable: ?*sem_t) callconv(.c) c_int {
    const s = semaphoreOf(variable) orelse return fail(.INVAL);
    s.object.lock.acquire();
    const used = s.object.queue.head != null;
    s.object.lock.release();
    if (used) return fail(.BUSY);
    variable.?.* = null;
    s.object.awaitUsers();
    win.free(s);
    return 0;
}

fn sem_wait(variable: ?*sem_t) callconv(.c) c_int {
    return waitUntil(variable, null);
}

/// Without a time, like `sem_wait`.
fn sem_timedwait64(variable: ?*sem_t, limit: ?*const Timespec64) callconv(.c) c_int {
    return waitUntil(variable, if (limit) |t| time.until(t.*) else null);
}
fn sem_timedwait32(variable: ?*sem_t, limit: ?*const Timespec32) callconv(.c) c_int {
    return waitUntil(variable, if (limit) |t| time.until(t.wide()) else null);
}

fn waitUntil(variable: ?*sem_t, deadline: time.Deadline) c_int {
    const self = core.current() orelse return fail(.NOMEM);
    self.testCancel();
    const s = semaphoreOf(variable) orelse return fail(.INVAL);
    var w = core.Waiter.init(self) orelse return fail(.NOMEM);
    self.enter();
    s.object.enter();
    s.value -= 1;
    if (s.value >= 0) {
        s.object.leave();
        self.leave();
        return 0;
    }
    s.object.queue.pushBack(&w);
    // Stays one of its users.
    s.object.lock.release();
    var outcome = w.sleep(deadline, true);
    if (outcome != .signaled) {
        s.object.lock.acquire();
        const queued = w.queued;
        if (queued) {
            s.object.queue.remove(&w);
            s.value += 1;
        }
        s.object.lock.release();
        if (!queued) {
            w.expectWake();
            outcome = .signaled;
        }
    }
    s.object.forget();
    self.leave();
    switch (outcome) {
        .signaled => return 0,
        .timeout => return fail(.TIMEDOUT),
        .cancelled => {
            self.testCancel();
            return fail(.INTR);
        },
    }
}

fn sem_trywait(variable: ?*sem_t) callconv(.c) c_int {
    const s = semaphoreOf(variable) orelse return fail(.INVAL);
    s.object.enter();
    const free = s.value > 0;
    if (free) s.value -= 1;
    s.object.leave();
    return if (free) 0 else fail(.AGAIN);
}

fn sem_post(variable: ?*sem_t) callconv(.c) c_int {
    return sem_post_multiple(variable, 1);
}

fn sem_post_multiple(variable: ?*sem_t, count: c_int) callconv(.c) c_int {
    if (count <= 0) return fail(.INVAL);
    const s = semaphoreOf(variable) orelse return fail(.INVAL);
    var woken: core.Queue = .{};
    s.object.enter();
    if (s.value > value_max - count) {
        s.object.leave();
        return fail(.RANGE);
    }
    s.value += count;
    for (0..@intCast(count)) |_| woken.pushBack(s.object.queue.pop() orelse break);
    const first = woken.popAll();
    s.object.leave();
    core.Waiter.wakeAll(first);
    return 0;
}

fn sem_getvalue(variable: ?*sem_t, value: ?*c_int) callconv(.c) c_int {
    const out = value orelse return fail(.INVAL);
    const s = semaphoreOf(variable) orelse return fail(.INVAL);
    s.object.enter();
    out.* = s.value;
    s.object.leave();
    return 0;
}

// There are no semaphores with names.

fn sem_open(_: ?[*:0]const u8, _: c_int, _: c_ushort, _: c_uint) callconv(.c) ?*sem_t {
    _ = fail(.NOSYS);
    return null;
}

fn sem_close(_: ?*sem_t) callconv(.c) c_int {
    return fail(.NOSYS);
}

fn sem_unlink(_: ?[*:0]const u8) callconv(.c) c_int {
    return fail(.NOSYS);
}

// ---------------------------------------------------------------------------------- Barriers

const Barrier = struct {
    object: core.Object = .{},
    count: c_uint = 0,
    /// How many have to come yet.
    missing: c_uint = 0,
};

const pthread_barrier_t = ?*Barrier;
const PTHREAD_BARRIER_SERIAL_THREAD = 1;

/// Only for this process. As in the C, others cost an error that speaks of memory.
fn pthread_barrier_init(variable: ?*pthread_barrier_t, attributes: ?*const ?*const c_int, count: c_uint) callconv(.c) c_int {
    const v = variable orelse return no(.INVAL);
    if (count == 0) return no(.INVAL);
    if (attributes) |a| if (a.*) |shared| if (shared.* != attr.PROCESS_PRIVATE) return no(.NOMEM);
    const b = win.create(Barrier) orelse return no(.NOMEM);
    b.count = count;
    b.missing = count;
    v.* = b;
    return 0;
}

/// Waits until all threads have left it.
fn pthread_barrier_destroy(variable: ?*pthread_barrier_t) callconv(.c) c_int {
    const v = variable orelse return no(.INVAL);
    const b = v.* orelse return no(.INVAL);
    v.* = null;
    b.object.awaitUsers();
    win.free(b);
    return 0;
}

/// A cancellation point, as in the C. A thread that is cancelled here counts as if it never came.
fn pthread_barrier_wait(variable: ?*pthread_barrier_t) callconv(.c) c_int {
    const b = (variable orelse return no(.INVAL)).* orelse return no(.INVAL);
    const self = core.current() orelse return no(.NOMEM);
    var w = core.Waiter.init(self) orelse return no(.NOMEM);
    self.enter();
    b.object.enter();
    b.missing -= 1;
    if (b.missing == 0) {
        b.missing = b.count;
        const first = b.object.queue.popAll();
        b.object.leave();
        core.Waiter.wakeAll(first);
        self.leave();
        return PTHREAD_BARRIER_SERIAL_THREAD;
    }
    b.object.queue.pushBack(&w);
    b.object.lock.release();
    var cancelled = false;
    if (w.sleep(null, true) != .signaled) {
        b.object.lock.acquire();
        cancelled = w.queued;
        if (cancelled) {
            b.object.queue.remove(&w);
            b.missing += 1;
        }
        b.object.lock.release();
        if (!cancelled) w.expectWake();
    }
    b.object.forget();
    self.leave();
    if (cancelled) self.testCancel();
    return if (cancelled) no(.INTR) else 0;
}
