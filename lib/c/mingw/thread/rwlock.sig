//! Locks for many readers or one writer, of winpthreads (rwlock.c).
//!
//! Who reads while a writer waits has to wait behind it, as in the C. A thread that writes gives
//! the lock to the readers that wait first, or wakes the first writer, which then has to be
//! faster than others that come just now: handing it over would cost a switch of threads each time.
//!
//! Copyright (c) 2011-2016 mingw-w64 project, MIT license.

const builtin = @import("builtin");

const symbol = @import("../../../c.sig").symbol;
const win = @import("win.sig");
const time = @import("time.sig");
const core = @import("core.sig");
const Timespec32 = time.Timespec32;
const Timespec64 = time.Timespec64;
const no = win.no;

comptime {
    if (builtin.target.isMinGW()) {
        symbol(&pthread_rwlock_init, "pthread_rwlock_init");
        symbol(&pthread_rwlock_destroy, "pthread_rwlock_destroy");
        symbol(&pthread_rwlock_rdlock, "pthread_rwlock_rdlock");
        symbol(&pthread_rwlock_tryrdlock, "pthread_rwlock_tryrdlock");
        symbol(&pthread_rwlock_timedrdlock32, "pthread_rwlock_timedrdlock32");
        symbol(&pthread_rwlock_timedrdlock64, "pthread_rwlock_timedrdlock");
        symbol(&pthread_rwlock_timedrdlock64, "pthread_rwlock_timedrdlock64");
        symbol(&pthread_rwlock_wrlock, "pthread_rwlock_wrlock");
        symbol(&pthread_rwlock_trywrlock, "pthread_rwlock_trywrlock");
        symbol(&pthread_rwlock_timedwrlock32, "pthread_rwlock_timedwrlock32");
        symbol(&pthread_rwlock_timedwrlock64, "pthread_rwlock_timedwrlock");
        symbol(&pthread_rwlock_timedwrlock64, "pthread_rwlock_timedwrlock64");
        symbol(&pthread_rwlock_unlock, "pthread_rwlock_unlock");
    }
}

/// -1 from the static initializer, 0 when destroyed, or else a pointer to an `RwLock`.
const pthread_rwlock_t = isize;

// `Waiter.tag`
const reader = 0;
const writer = 1;

const RwLock = struct {
    object: core.Object = .{},
    /// That have the lock.
    readers: u32 = 0,
    written: bool = false,
    /// Writers that want it, in the list or just woken.
    wanting: u32 = 0,

    fn tryRead(l: *RwLock) bool {
        if (l.written or l.wanting != 0) return false;
        l.readers += 1;
        return true;
    }

    fn tryWrite(l: *RwLock) bool {
        if (l.written or l.readers != 0) return false;
        l.written = true;
        return true;
    }

    /// Who may go on now: for `wakeAll`, without the lock.
    fn advance(l: *RwLock) ?*core.Waiter {
        var woken: core.Queue = .{};
        if (l.written) return null;
        while (l.object.queue.head) |w| {
            if (w.tag == writer) {
                if (l.readers != 0) break;
                l.object.queue.remove(w);
                woken.pushBack(w);
                break;
            }
            // It has the lock already when it wakes up.
            l.object.queue.remove(w);
            l.readers += 1;
            woken.pushBack(w);
        }
        return woken.popAll();
    }
};

fn pthread_rwlock_init(variable: ?*pthread_rwlock_t, _: ?*const c_int) callconv(.c) c_int {
    const v = variable orelse return no(.INVAL);
    v.* = 0;
    const l = win.create(RwLock) orelse return no(.NOMEM);
    v.* = @bitCast(@intFromPtr(l));
    return 0;
}

fn pthread_rwlock_destroy(variable: ?*pthread_rwlock_t) callconv(.c) c_int {
    const v = variable orelse return no(.INVAL);
    if (@cmpxchgStrong(pthread_rwlock_t, v, -1, 0, .acq_rel, .acquire) == null) return 0;
    const l = switch (core.objectOf(RwLock, v)) {
        .err => |e| return e,
        .object => |o| o,
    };
    l.object.lock.acquire();
    const used = l.written or l.readers != 0 or l.wanting != 0 or l.object.queue.head != null;
    l.object.lock.release();
    if (used) return no(.BUSY);
    v.* = 0;
    l.object.awaitUsers();
    win.free(l);
    return 0;
}

fn readUntil(variable: ?*pthread_rwlock_t, deadline: time.Deadline) c_int {
    const l = switch (core.objectOf(RwLock, variable)) {
        .err => |e| return e,
        .object => |o| o,
    };
    l.object.enter();
    if (l.tryRead()) {
        l.object.leave();
        return 0;
    }
    const self = core.current() orelse {
        l.object.leave();
        return no(.NOMEM);
    };
    var w = core.Waiter.init(self) orelse {
        l.object.leave();
        return no(.NOMEM);
    };
    w.tag = reader;
    self.enter();
    l.object.queue.pushBack(&w);
    l.object.lock.release();
    const late = w.sleep(deadline, false) != .signaled and l.object.giveUp(&w);
    l.object.forget();
    self.leave();
    return if (late) no(.TIMEDOUT) else 0;
}

/// A cancellation point if it has to wait.
fn writeUntil(variable: ?*pthread_rwlock_t, deadline: time.Deadline) c_int {
    const l = switch (core.objectOf(RwLock, variable)) {
        .err => |e| return e,
        .object => |o| o,
    };
    l.object.enter();
    if (l.tryWrite()) {
        l.object.leave();
        return 0;
    }
    const self = core.current() orelse {
        l.object.leave();
        return no(.NOMEM);
    };
    var w = core.Waiter.init(self) orelse {
        l.object.leave();
        return no(.NOMEM);
    };
    w.tag = writer;
    self.enter();
    l.wanting += 1;
    l.object.queue.pushBack(&w);
    const outcome: core.Outcome = while (true) {
        l.object.lock.release();
        const slept = w.sleep(deadline, true);
        l.object.lock.acquire();
        const queued = w.queued;
        if (queued) l.object.queue.remove(&w);
        // Who took it off the list does not need the lock to wake it.
        if (!queued) w.expectWake();
        if (l.tryWrite()) break .signaled;
        if (slept != .signaled) break slept;
        // Another one was faster.
        w.woken = false;
        l.object.queue.pushFront(&w);
    };
    l.wanting -= 1;
    // Readers may have waited only for this writer.
    const first = if (outcome == .signaled) null else l.advance();
    l.object.leave();
    core.Waiter.wakeAll(first);
    self.leave();
    switch (outcome) {
        .signaled => return 0,
        .timeout => return no(.TIMEDOUT),
        .cancelled => {
            self.testCancel();
            return no(.INTR);
        },
    }
}

fn pthread_rwlock_rdlock(l: ?*pthread_rwlock_t) callconv(.c) c_int {
    return readUntil(l, null);
}
fn pthread_rwlock_timedrdlock64(l: ?*pthread_rwlock_t, limit: ?*const Timespec64) callconv(.c) c_int {
    return readUntil(l, if (limit) |t| time.until(t.*) else null);
}
fn pthread_rwlock_timedrdlock32(l: ?*pthread_rwlock_t, limit: ?*const Timespec32) callconv(.c) c_int {
    return readUntil(l, if (limit) |t| time.until(t.wide()) else null);
}

fn pthread_rwlock_wrlock(l: ?*pthread_rwlock_t) callconv(.c) c_int {
    return writeUntil(l, null);
}
fn pthread_rwlock_timedwrlock64(l: ?*pthread_rwlock_t, limit: ?*const Timespec64) callconv(.c) c_int {
    return writeUntil(l, time.until((limit orelse return no(.INVAL)).*));
}
fn pthread_rwlock_timedwrlock32(l: ?*pthread_rwlock_t, limit: ?*const Timespec32) callconv(.c) c_int {
    return writeUntil(l, time.until((limit orelse return no(.INVAL)).wide()));
}

fn pthread_rwlock_tryrdlock(variable: ?*pthread_rwlock_t) callconv(.c) c_int {
    return tryLock(variable, RwLock.tryRead);
}
fn pthread_rwlock_trywrlock(variable: ?*pthread_rwlock_t) callconv(.c) c_int {
    return tryLock(variable, RwLock.tryWrite);
}

fn tryLock(variable: ?*pthread_rwlock_t, comptime attempt: fn (*RwLock) bool) c_int {
    const l = switch (core.objectOf(RwLock, variable)) {
        .err => |e| return e,
        .object => |o| o,
    };
    l.object.enter();
    const ok = attempt(l);
    l.object.leave();
    return if (ok) 0 else no(.BUSY);
}

/// Any thread may do it.
fn pthread_rwlock_unlock(variable: ?*pthread_rwlock_t) callconv(.c) c_int {
    const v = variable orelse return no(.INVAL);
    if (@atomicLoad(pthread_rwlock_t, v, .acquire) == -1) return no(.PERM);
    const l = switch (core.objectOf(RwLock, v)) {
        .err => |e| return e,
        .object => |o| o,
    };
    l.object.enter();
    const held = l.written or l.readers != 0;
    if (l.written) l.written = false else if (held) l.readers -= 1;
    const first = if (held and l.readers == 0) l.advance() else null;
    l.object.leave();
    core.Waiter.wakeAll(first);
    return if (held) 0 else no(.PERM);
}
