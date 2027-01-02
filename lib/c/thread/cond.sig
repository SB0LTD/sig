//! Condition variables, also those of C11, and barriers.

const builtin = @import("builtin");
const std = @import("std");

const symbol = @import("../../c.sig").symbol;
const timeName = @import("../sys/call.sig").timeName;
const internal = @import("../internal.sig");
const mutex = @import("mutex.sig");
const a_cas = internal.a_cas;
const a_load = internal.a_load;
const no = internal.no;
const __wake = internal.__wake;
const __wait = internal.__wait;
const timespec = internal.timespec;
const pthread_cond_t = internal.pthread_cond_t;
const pthread_mutex_t = internal.pthread_mutex_t;
const pthread_barrier_t = internal.pthread_barrier_t;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&pthread_cond_init, "pthread_cond_init");
        symbol(&pthread_cond_destroy, "pthread_cond_destroy");
        symbol(&pthread_cond_wait, "pthread_cond_wait");
        symbol(&__pthread_cond_timedwait, "__pthread_cond_timedwait");
        symbol(&__pthread_cond_timedwait, timeName("pthread_cond_timedwait", "__pthread_cond_timedwait_time64"));
        symbol(&pthread_cond_signal, "pthread_cond_signal");
        symbol(&pthread_cond_broadcast, "pthread_cond_broadcast");
        symbol(&__private_cond_signal, "__private_cond_signal");
        symbol(&cnd_init, "cnd_init");
        symbol(&cnd_destroy, "cnd_destroy");
        symbol(&cnd_wait, "cnd_wait");
        symbol(&cnd_timedwait, timeName("cnd_timedwait", "__cnd_timedwait_time64"));
        symbol(&cnd_signal, "cnd_signal");
        symbol(&cnd_broadcast, "cnd_broadcast");
        symbol(&pthread_barrier_init, "pthread_barrier_init");
        symbol(&pthread_barrier_destroy, "pthread_barrier_destroy");
        symbol(&pthread_barrier_wait, "pthread_barrier_wait");
    }
}

const sign: c_int = std.math.minInt(c_int);

// ------------------------------------------------------------------------------ Conditions

/// Lives on the stack of a thread that waits, in the list of the condition variable, which `c_lock`
/// protects. Who signals takes some off as a list of their own. That never changes, and is
/// followed by `prev` only: each has a lock, `barrier`, that the one before it opens, so that
/// they go on in their order.
///
/// Threads of other processes cannot see it; then it is not used.
const Waiter = struct {
    prev: ?*Waiter = null,
    next: ?*Waiter = null,
    state: c_int = WAITING,
    barrier: c_int = 2,
    /// Where to say that this one has left the list.
    notify: ?*c_int = null,

    const WAITING = 0;
    const SIGNALED = 1;
    const LEAVING = 2;
};

/// Locks that the next owner may destroy as soon as it has them.
fn lock(l: *c_int) void {
    if (a_cas(l, 0, 1) != 0) {
        _ = a_cas(l, 1, 2);
        while (true) {
            __wait(l, null, 2, 1);
            if (a_cas(l, 0, 2) == 0) return;
        }
    }
}
fn unlock(l: *c_int) void {
    if (internal.a_swap(l, 0) == 2) __wake(l, 1, 1);
}
/// Who waits for `l` is woken, or waits for `r` from now on.
fn unlockRequeue(l: *c_int, r: *c_int, wake: bool) void {
    internal.a_store(l, 0);
    if (wake) return __wake(l, 1, 1);
    const op: c_int = internal.FUTEX_REQUEUE;
    if (internal.__syscall(internal.SYS_futex, .{ l, op | internal.FUTEX_PRIVATE, 0, 1, r }) == internal.neg(.NOSYS))
        _ = internal.__syscall(internal.SYS_futex, .{ l, op, 0, 1, r });
}

fn headOf(c: *pthread_cond_t) *?*Waiter {
    return @ptrCast(c._c_head());
}
fn tailOf(c: *pthread_cond_t) *?*Waiter {
    return @ptrCast(c._c_tail());
}

pub fn pthread_cond_init(c: *pthread_cond_t, a: ?*const internal.pthread_condattr_t) callconv(.c) c_int {
    c.* = std.mem.zeroes(pthread_cond_t);
    if (a) |attr| {
        c._c_clock().* = @intCast(attr.__attr & 0x7fffffff);
        if (attr.__attr >> 31 != 0) c._c_shared().* = @ptrFromInt(~@as(usize, 0));
    }
    return 0;
}

fn pthread_cond_destroy(c: *pthread_cond_t) callconv(.c) c_int {
    const waiters = c._c_waiters();
    if (c._c_shared().* != null and a_load(waiters) != 0) {
        internal.a_or(waiters, sign);
        internal.a_inc(c._c_seq());
        __wake(c._c_seq(), -1, 0);
        while (true) {
            const cnt = a_load(waiters);
            if (cnt & 0x7fffffff == 0) break;
            __wait(waiters, null, cnt, 0);
        }
    }
    return 0;
}

pub fn __pthread_cond_timedwait(c: *pthread_cond_t, m: *pthread_mutex_t, ts: ?*const timespec) callconv(.c) c_int {
    const m_type = m._m_type().*;
    if (m_type & 15 != 0 and a_load(m._m_lock()) & 0x7fffffff != internal.__pthread_self().tid) return no(.PERM);
    if (ts) |t| if (t.tv_nsec < 0 or t.tv_nsec >= 1000000000) return no(.INVAL);
    internal.__testcancel();

    const clock = c._c_clock().*;
    const shared = c._c_shared().* != null;
    var node: Waiter = .{};
    var fut: *c_int = &node.barrier;
    var seq: c_int = 2;
    if (shared) {
        fut = c._c_seq();
        seq = a_load(fut);
        internal.a_inc(c._c_waiters());
    } else {
        lock(c._c_lock());
        const head = headOf(c);
        const tail = tailOf(c);
        node.next = head.*;
        head.* = &node;
        if (tail.* == null) tail.* = &node else node.next.?.prev = &node;
        unlock(c._c_lock());
    }

    _ = mutex.__pthread_mutex_unlock(m);

    var cs: c_int = undefined;
    _ = internal.__pthread_setcancelstate(internal.PTHREAD_CANCEL_MASKED, &cs);
    if (cs == internal.PTHREAD_CANCEL_DISABLE) _ = internal.__pthread_setcancelstate(cs, null);

    var e: c_int = undefined;
    while (true) {
        e = internal.__timedwait_cp(fut, seq, clock, ts, @intFromBool(!shared));
        if (a_load(fut) != seq or (e != 0 and e != no(.INTR))) break;
    }
    if (e == no(.INTR)) e = 0;

    var signaled = false;
    if (shared) {
        // A signal may have been for this thread: then it is not cancelled, but wakes.
        if (e == no(.CANCELED) and a_load(c._c_seq()) != seq) e = 0;
        if (internal.a_fetch_add(c._c_waiters(), -1) == -0x7fffffff) __wake(c._c_waiters(), 1, 0);
    } else if (a_cas(&node.state, Waiter.WAITING, Waiter.LEAVING) == Waiter.WAITING) {
        // The condition variable is still there: who signals now waits for the notice below.
        lock(c._c_lock());
        const head = headOf(c);
        const tail = tailOf(c);
        if (head.* == &node) head.* = node.next else if (node.prev) |p| p.next = node.next;
        if (tail.* == &node) tail.* = node.prev else if (node.next) |n| n.prev = node.prev;
        unlock(c._c_lock());
        if (node.notify) |ref| {
            if (internal.a_fetch_add(ref, -1) == 1) __wake(ref, 1, 1);
        }
    } else {
        signaled = true;
        // Only when it is this one's turn.
        lock(&node.barrier);
    }

    // An error here tells the caller about its mutex, which is more important than others.
    const locked = mutex.__pthread_mutex_lock(m);
    if (locked != 0) e = locked;

    if (signaled) {
        if (node.next == null and m_type & 8 == 0) internal.a_inc(m._m_waiters());
        // Now the next one: it can wait for the mutex, which this thread has.
        if (node.prev) |p| {
            const val = a_load(m._m_lock());
            if (val > 0) _ = a_cas(m._m_lock(), val, val | sign);
            unlockRequeue(&p.barrier, m._m_lock(), m_type & (8 | 128) != 0);
        } else if (m_type & 8 == 0) {
            internal.a_dec(m._m_waiters());
        }
        // It took a signal, so it must not be cancelled.
        if (e == no(.CANCELED)) e = 0;
    }

    _ = internal.__pthread_setcancelstate(cs, null);
    if (e == no(.CANCELED)) {
        internal.__testcancel();
        _ = internal.__pthread_setcancelstate(internal.PTHREAD_CANCEL_DISABLE, null);
    }
    return e;
}

/// Wakes `n` threads, or all if it is negative.
pub fn __private_cond_signal(c: *pthread_cond_t, n: c_int) callconv(.c) c_int {
    var ref: c_int = 0;
    var left = n;
    var first: ?*Waiter = null;

    lock(c._c_lock());
    var p = tailOf(c).*;
    while (p) |w| : (p = w.prev) {
        if (left == 0) break;
        if (a_cas(&w.state, Waiter.WAITING, Waiter.SIGNALED) != Waiter.WAITING) {
            internal.a_set(&ref, a_load(&ref) + 1);
            w.notify = &ref;
        } else {
            left -%= 1;
            if (first == null) first = w;
        }
    }
    // The rest stays.
    if (p) |w| {
        if (w.next) |next| next.prev = null;
        w.next = null;
    } else {
        headOf(c).* = null;
    }
    tailOf(c).* = p;
    unlock(c._c_lock());

    // Those that leave by themselves must be off the list before the others go on.
    while (true) {
        const cur = a_load(&ref);
        if (cur == 0) break;
        __wait(&ref, null, cur, 1);
    }
    if (first) |w| unlock(&w.barrier);
    return 0;
}

fn wakeShared(c: *pthread_cond_t, n: c_int) c_int {
    if (c._c_shared().* == null) return __private_cond_signal(c, n);
    if (a_load(c._c_waiters()) == 0) return 0;
    internal.a_inc(c._c_seq());
    __wake(c._c_seq(), n, 0);
    return 0;
}
fn pthread_cond_signal(c: *pthread_cond_t) callconv(.c) c_int {
    return wakeShared(c, 1);
}
pub fn pthread_cond_broadcast(c: *pthread_cond_t) callconv(.c) c_int {
    return wakeShared(c, -1);
}
pub fn pthread_cond_wait(c: *pthread_cond_t, m: *pthread_mutex_t) callconv(.c) c_int {
    return __pthread_cond_timedwait(c, m, null);
}

// C11's results: 0 success, 2 error, 4 too late.
fn cnd_init(c: *pthread_cond_t) callconv(.c) c_int {
    c.* = std.mem.zeroes(pthread_cond_t);
    return 0;
}
fn cnd_destroy(_: *pthread_cond_t) callconv(.c) void {}
fn cnd_signal(c: *pthread_cond_t) callconv(.c) c_int {
    return __private_cond_signal(c, 1);
}
fn cnd_broadcast(c: *pthread_cond_t) callconv(.c) c_int {
    return __private_cond_signal(c, -1);
}
fn cnd_timedwait(c: *pthread_cond_t, m: *pthread_mutex_t, ts: ?*const timespec) callconv(.c) c_int {
    return switch (__pthread_cond_timedwait(c, m, ts)) {
        0 => 0,
        no(.TIMEDOUT) => 4,
        else => 2,
    };
}
fn cnd_wait(c: *pthread_cond_t, m: *pthread_mutex_t) callconv(.c) c_int {
    return cnd_timedwait(c, m, null);
}

// -------------------------------------------------------------------------------- Barriers

const PTHREAD_BARRIER_SERIAL_THREAD = -1;

pub fn pthread_barrier_init(b: *pthread_barrier_t, a: ?*const internal.pthread_barrierattr_t, count: c_uint) callconv(.c) c_int {
    if (count == 0 or count > std.math.maxInt(c_int)) return no(.INVAL);
    b.* = std.mem.zeroes(pthread_barrier_t);
    b._b_limit().* = @bitCast((count - 1) | (if (a) |attr| attr.__attr else 0));
    return 0;
}

fn pthread_barrier_destroy(b: *pthread_barrier_t) callconv(.c) c_int {
    if (b._b_limit().* < 0) {
        const l = b._b_lock();
        if (a_load(l) != 0) {
            internal.a_or(l, sign);
            while (true) {
                const v = a_load(l);
                if (v & 0x7fffffff == 0) break;
                __wait(l, null, v, 0);
            }
        }
        internal.__vm_wait();
    }
    return 0;
}

fn sharedBarrierWait(b: *pthread_barrier_t) c_int {
    const limit = (b._b_limit().* & 0x7fffffff) +% 1;
    const l = b._b_lock();
    const count = b._b_count();
    var result: c_int = 0;
    if (limit == 1) return PTHREAD_BARRIER_SERIAL_THREAD;

    while (true) {
        const v = a_cas(l, 0, limit);
        if (v == 0) break;
        __wait(l, b._b_waiters(), v, 0);
    }
    // Until `limit` threads are here.
    const here = a_load(count) + 1;
    internal.a_set(count, here);
    if (here == limit) {
        internal.a_store(count, 0);
        result = PTHREAD_BARRIER_SERIAL_THREAD;
        if (a_load(b._b_waiters2()) != 0) __wake(count, -1, 0);
    } else {
        internal.a_store(l, 0);
        if (a_load(b._b_waiters()) != 0) __wake(l, 1, 0);
        while (true) {
            const v = a_load(count);
            if (v <= 0) break;
            __wait(count, b._b_waiters2(), v, 0);
        }
    }
    internal.__vm_lock();
    // Until all have that lock.
    if (internal.a_fetch_add(count, -1) == 1 - limit) {
        internal.a_store(count, 0);
        if (a_load(b._b_waiters2()) != 0) __wake(count, -1, 0);
    } else {
        while (true) {
            const v = a_load(count);
            if (v == 0) break;
            __wait(count, b._b_waiters2(), v, 0);
        }
    }
    // Each takes one off the lock. After the last one the barrier may be destroyed.
    while (true) {
        const v = a_load(l);
        const w = a_load(b._b_waiters());
        if (a_cas(l, v, if (v == sign + 1) 0 else v -% 1) != v) continue;
        if (v == sign + 1 or (v == 1 and w != 0)) __wake(l, 1, 0);
        break;
    }
    internal.__vm_unlock();
    return result;
}

/// On the stack of the first thread that comes.
const Instance = struct { count: c_int = 0, last: c_int = 0, waiters: c_int = 0, finished: c_int = 0 };

pub fn pthread_barrier_wait(b: *pthread_barrier_t) callconv(.c) c_int {
    const limit = b._b_limit().*;
    if (limit == 0) return PTHREAD_BARRIER_SERIAL_THREAD;
    if (limit < 0) return sharedBarrierWait(b);

    const l = b._b_lock();
    while (internal.a_swap(l, 1) != 0) __wait(l, b._b_waiters(), 1, 1);
    const place: *?*Instance = @ptrCast(b._b_inst());

    const inst = place.* orelse {
        var new: Instance = .{};
        place.* = &new;
        internal.a_store(l, 0);
        if (a_load(b._b_waiters()) != 0) __wake(l, 1, 1);
        var spins: u32 = 200;
        while (spins != 0 and a_load(&new.finished) == 0) : (spins -= 1) internal.a_spin();
        internal.a_inc(&new.finished);
        while (a_load(&new.finished) == 1) internal.__futexwait(&new.finished, 1, 1);
        return PTHREAD_BARRIER_SERIAL_THREAD;
    };

    // The last one that comes wakes the others, but not the first.
    const here = a_load(&inst.count) + 1;
    internal.a_set(&inst.count, here);
    if (here == limit) {
        place.* = null;
        internal.a_store(l, 0);
        if (a_load(b._b_waiters()) != 0) __wake(l, 1, 1);
        internal.a_store(&inst.last, 1);
        if (a_load(&inst.waiters) != 0) __wake(&inst.last, -1, 1);
    } else {
        internal.a_store(l, 0);
        if (a_load(b._b_waiters()) != 0) __wake(l, 1, 1);
        __wait(&inst.last, &inst.waiters, 0, 1);
    }
    // The last one that goes wakes the first.
    if (internal.a_fetch_add(&inst.count, -1) == 1 and internal.a_fetch_add(&inst.finished, 1) != 0)
        __wake(&inst.finished, 1, 1);
    return 0;
}
