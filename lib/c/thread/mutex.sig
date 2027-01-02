//! Mutexes, also those of C11. The type has the kind in two bits (0: normal, 1: recursive,
//! 2: with checks), and 4: robust, 8: with priority inheritance, 128: of several processes.
//! All but the normal ones have the number of their owner in the lock, and are in a list of it.

const builtin = @import("builtin");
const std = @import("std");

const symbol = @import("../../c.sig").symbol;
const timeName = @import("../sys/call.sig").timeName;
const internal = @import("../internal.sig");
const a_cas = internal.a_cas;
const a_load = internal.a_load;
const no = internal.no;
const __syscall = internal.__syscall;
const SYS_futex = internal.SYS_futex;
const timespec = internal.timespec;
const pthread_t = internal.pthread_t;
const pthread_mutex_t = internal.pthread_mutex_t;
const pthread_mutexattr_t = internal.pthread_mutexattr_t;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&pthread_mutex_init, "pthread_mutex_init");
        symbol(&pthread_mutex_destroy, "pthread_mutex_destroy");
        symbol(&pthread_mutex_consistent, "pthread_mutex_consistent");
        symbol(&pthread_mutex_getprioceiling, "pthread_mutex_getprioceiling");
        symbol(&pthread_mutex_setprioceiling, "pthread_mutex_setprioceiling");
        for ([_][]const u8{ "__pthread_mutex_", "pthread_mutex_" }) |prefix| {
            symbol(&__pthread_mutex_lock, prefix ++ "lock");
            symbol(&__pthread_mutex_trylock, prefix ++ "trylock");
            symbol(&__pthread_mutex_unlock, prefix ++ "unlock");
        }
        symbol(&__pthread_mutex_timedlock, "__pthread_mutex_timedlock");
        symbol(&__pthread_mutex_timedlock, timeName("pthread_mutex_timedlock", "__pthread_mutex_timedlock_time64"));
        symbol(&__pthread_mutex_trylock_owner, "__pthread_mutex_trylock_owner");
        symbol(&mtx_init, "mtx_init");
        symbol(&mtx_destroy, "mtx_destroy");
        symbol(&mtx_lock, "mtx_lock");
        symbol(&mtx_trylock, "mtx_trylock");
        symbol(&mtx_timedlock, timeName("mtx_timedlock", "__mtx_timedlock_time64"));
        symbol(&__pthread_mutex_unlock, "mtx_unlock");
    }
}

const NORMAL = 0;
const RECURSIVE = 1;
const ERRORCHECK = 2;
const EBUSY = no(.BUSY);
const CLOCK_REALTIME = 0;
/// The owner has ended without unlocking it.
const owner_died = 0x40000000;
const waiting: c_int = @bitCast(@as(c_uint, 0x80000000));

pub fn pthread_mutex_init(m: *pthread_mutex_t, a: ?*const pthread_mutexattr_t) callconv(.c) c_int {
    m.* = std.mem.zeroes(pthread_mutex_t);
    if (a) |attr| m._m_type().* = @bitCast(attr.__attr);
    return 0;
}
fn pthread_mutex_destroy(m: *pthread_mutex_t) callconv(.c) c_int {
    // Of several processes, and with an owner: a thread may be about to take it from its list.
    if (m._m_type().* > 128) internal.__vm_wait();
    return 0;
}

/// A place in the list of a thread points to the next place, which is a `_m_next` or the head of
/// the list. The `_m_prev` is the word before.
fn nextOf(place: *anyopaque) *?*anyopaque {
    return @ptrCast(@alignCast(place));
}
fn prevOf(place: *anyopaque) *?*anyopaque {
    return @ptrFromInt(@intFromPtr(place) - @sizeOf(usize));
}

fn __pthread_mutex_trylock_owner(m: *pthread_mutex_t) callconv(.c) c_int {
    const m_type = m._m_type().*;
    const self = internal.__pthread_self();
    const list = &self.robust_list;
    const head: *anyopaque = @ptrCast(&list.head);
    const place: *anyopaque = @ptrCast(m._m_next());
    var tid = self.tid;
    var old = a_load(m._m_lock());
    const own = old & 0x3fffffff;

    // Only then is the lock taken, by the kernel for this thread.
    const have = own == tid and m_type & 8 != 0 and m._m_count().* < 0;
    if (have) {
        old &= owner_died;
        m._m_count().* = 0;
    } else {
        if (own == tid and m_type & 3 == RECURSIVE) {
            const count = m._m_count();
            if (count.* < 0 or count.* == std.math.maxInt(c_int)) return no(.AGAIN);
            count.* += 1;
            return 0;
        }
        if (own == 0x3fffffff) return no(.NOTRECOVERABLE);
        if (own != 0 or (old != 0 and m_type & 4 == 0)) return EBUSY;

        if (m_type & 128 != 0) {
            if (list.off == 0) {
                list.off = @intCast(@as(isize, @bitCast(@intFromPtr(m._m_lock()) -% @intFromPtr(place))));
                _ = __syscall(.set_robust_list, .{ list, @as(usize, 3 * @sizeOf(c_long)) });
            }
            if (a_load(m._m_waiters()) != 0) tid |= waiting;
            internal.storePtr(&list.pending, place);
        }
        tid |= old & owner_died;

        if (a_cas(m._m_lock(), old, tid) != old) {
            internal.storePtr(&list.pending, null);
            if (m_type & 12 == 12 and a_load(m._m_waiters()) != 0) return no(.NOTRECOVERABLE);
            return EBUSY;
        }
    }

    if (m_type & 8 != 0 and a_load(m._m_waiters()) != 0) {
        const priv = (m_type & 128) ^ 128;
        _ = __syscall(SYS_futex, .{ m._m_lock(), internal.FUTEX_UNLOCK_PI | priv });
        internal.storePtr(&list.pending, null);
        return if (m_type & 4 != 0) no(.NOTRECOVERABLE) else EBUSY;
    }

    const next = internal.loadPtr(&list.head).?;
    internal.storePtr(m._m_next(), next);
    internal.storePtr(m._m_prev(), head);
    if (next != head) internal.storePtr(prevOf(next), place);
    // The kernel reads the list whenever this thread dies.
    @atomicStore(?*anyopaque, &list.head, place, .release);
    @atomicStore(?*anyopaque, &list.pending, null, .release);

    if (old != 0) {
        m._m_count().* = 0;
        return no(.OWNERDEAD);
    }
    return 0;
}

pub fn __pthread_mutex_trylock(m: *pthread_mutex_t) callconv(.c) c_int {
    if (m._m_type().* & 15 == NORMAL) return a_cas(m._m_lock(), 0, EBUSY) & EBUSY;
    return __pthread_mutex_trylock_owner(m);
}

pub fn __pthread_mutex_lock(m: *pthread_mutex_t) callconv(.c) c_int {
    return __pthread_mutex_timedlock(m, null);
}

fn timedlockPi(m: *pthread_mutex_t, at: ?*const timespec) c_int {
    const m_type = m._m_type().*;
    const priv = (m_type & 128) ^ 128;
    const list = &internal.__pthread_self().robust_list;
    var e: isize = undefined;

    if (priv == 0) internal.storePtr(&list.pending, @ptrCast(m._m_next()));
    while (true) {
        e = -internal.__futex4(m._m_lock(), internal.FUTEX_LOCK_PI | priv, 0, at);
        if (e != no(.INTR)) break;
    }
    if (e != 0) internal.storePtr(&list.pending, null);

    if (e == 0) {
        // The kernel also gives a mutex whose owner has ended, which only robust ones may be.
        if (m_type & 4 != 0 or (a_load(m._m_lock()) & owner_died == 0 and a_load(m._m_waiters()) == 0)) {
            m._m_count().* = -1;
            return __pthread_mutex_trylock(m);
        }
        internal.a_store(m._m_waiters(), -1);
        _ = __syscall(SYS_futex, .{ m._m_lock(), internal.FUTEX_UNLOCK_PI | priv });
        internal.storePtr(&list.pending, null);
    } else if (e == no(.TIMEDOUT) or (e == no(.DEADLK) and m_type & 3 == ERRORCHECK)) {
        return @intCast(e);
    }
    // Nobody will ever unlock it.
    var never: c_int = 0;
    while (internal.__timedwait(&never, 0, CLOCK_REALTIME, at, 1) != no(.TIMEDOUT)) {}
    return no(.TIMEDOUT);
}

pub fn __pthread_mutex_timedlock(m: *pthread_mutex_t, at: ?*const timespec) callconv(.c) c_int {
    const m_type = m._m_type().*;
    if (m_type & 15 == NORMAL and a_cas(m._m_lock(), 0, EBUSY) == 0) return 0;

    const priv = (m_type & 128) ^ 128;
    var r = __pthread_mutex_trylock(m);
    if (r != EBUSY) return r;
    if (m_type & 8 != 0) return timedlockPi(m, at);

    var spins: u32 = 100;
    while (spins != 0 and a_load(m._m_lock()) != 0 and a_load(m._m_waiters()) == 0) : (spins -= 1) internal.a_spin();

    while (true) {
        r = __pthread_mutex_trylock(m);
        if (r != EBUSY) return r;
        const val = a_load(m._m_lock());
        const own = val & 0x3fffffff;
        if (own == 0 and (val == 0 or m_type & 4 != 0)) continue;
        if (m_type & 3 == ERRORCHECK and own == internal.__pthread_self().tid) return no(.DEADLK);

        internal.a_inc(m._m_waiters());
        const t = val | waiting;
        _ = a_cas(m._m_lock(), val, t);
        r = internal.__timedwait(m._m_lock(), t, CLOCK_REALTIME, at, priv);
        internal.a_dec(m._m_waiters());
        if (r != 0 and r != no(.INTR)) return r;
    }
}

pub fn __pthread_mutex_unlock(m: *pthread_mutex_t) callconv(.c) c_int {
    const waiters = a_load(m._m_waiters());
    const m_type = m._m_type().* & 15;
    const priv = (m._m_type().* & 128) ^ 128;

    if (m_type == NORMAL) {
        const cont = internal.a_swap(m._m_lock(), 0);
        if (waiters != 0 or cont < 0) internal.__wake(m._m_lock(), 1, priv);
        return 0;
    }

    const self = internal.__pthread_self();
    const list = &self.robust_list;
    const old = a_load(m._m_lock());
    if (old & 0x3fffffff != self.tid) return no(.PERM);
    if (m_type & 3 == RECURSIVE and m._m_count().* != 0) {
        m._m_count().* -= 1;
        return 0;
    }
    // Not made consistent after its owner died: nobody gets it any more.
    const new: c_int = if (m_type & 4 != 0 and old & owner_died != 0) 0x7fffffff else 0;
    if (priv == 0) {
        internal.storePtr(&list.pending, @ptrCast(m._m_next()));
        internal.__vm_lock();
    }
    const prev = internal.loadPtr(m._m_prev()).?;
    const next = internal.loadPtr(m._m_next()).?;
    @atomicStore(?*anyopaque, nextOf(prev), next, .release);
    if (next != @as(*anyopaque, @ptrCast(&list.head))) internal.storePtr(prevOf(next), prev);

    var cont: c_int = 0;
    if (m_type & 8 != 0) {
        if (old < 0 or a_cas(m._m_lock(), old, new) != old) {
            if (new != 0) internal.a_store(m._m_waiters(), -1);
            _ = __syscall(SYS_futex, .{ m._m_lock(), internal.FUTEX_UNLOCK_PI | priv });
        }
    } else {
        cont = internal.a_swap(m._m_lock(), new);
    }
    if (priv == 0) {
        internal.storePtr(&list.pending, null);
        internal.__vm_unlock();
    }
    if (m_type & 8 == 0 and (waiters != 0 or cont < 0)) internal.__wake(m._m_lock(), 1, priv);
    return 0;
}

fn pthread_mutex_consistent(m: *pthread_mutex_t) callconv(.c) c_int {
    const old = a_load(m._m_lock());
    const own = old & 0x3fffffff;
    if (m._m_type().* & 4 == 0 or own == 0 or old & owner_died == 0) return no(.INVAL);
    if (own != internal.__pthread_self().tid) return no(.PERM);
    internal.a_and(m._m_lock(), ~@as(c_int, owner_died));
    return 0;
}
fn pthread_mutex_getprioceiling(_: *const pthread_mutex_t, _: *c_int) callconv(.c) c_int {
    return no(.INVAL);
}
fn pthread_mutex_setprioceiling(_: *pthread_mutex_t, _: c_int, _: ?*c_int) callconv(.c) c_int {
    return no(.INVAL);
}

// ------------------------------------------------------------------------------------- C11

const thrd_success = 0;
const thrd_busy = 1;
const thrd_error = 2;
const thrd_timedout = 4;

fn mtx_init(m: *pthread_mutex_t, kind: c_int) callconv(.c) c_int {
    const mtx_recursive = 1;
    m.* = std.mem.zeroes(pthread_mutex_t);
    m._m_type().* = if (kind & mtx_recursive != 0) RECURSIVE else NORMAL;
    return thrd_success;
}
fn mtx_destroy(_: *pthread_mutex_t) callconv(.c) void {}
fn mtx_lock(m: *pthread_mutex_t) callconv(.c) c_int {
    return mtx_timedlock(m, null);
}
fn mtx_trylock(m: *pthread_mutex_t) callconv(.c) c_int {
    return switch (__pthread_mutex_trylock(m)) {
        0 => thrd_success,
        EBUSY => thrd_busy,
        else => thrd_error,
    };
}
fn mtx_timedlock(m: *pthread_mutex_t, at: ?*const timespec) callconv(.c) c_int {
    return switch (__pthread_mutex_timedlock(m, at)) {
        0 => thrd_success,
        no(.TIMEDOUT) => thrd_timedout,
        else => thrd_error,
    };
}
