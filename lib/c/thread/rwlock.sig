//! Locks for many readers or one writer. The lock has the number of readers, or 0x7fffffff for a
//! writer; the sign bit says that somebody waits.

const builtin = @import("builtin");

const symbol = @import("../../c.sig").symbol;
const timeName = @import("../sys/call.sig").timeName;
const internal = @import("../internal.sig");
const a_cas = internal.a_cas;
const a_load = internal.a_load;
const no = internal.no;
const timespec = internal.timespec;
const pthread_rwlock_t = internal.pthread_rwlock_t;
const pthread_rwlockattr_t = internal.pthread_rwlockattr_t;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&pthread_rwlock_init, "pthread_rwlock_init");
        symbol(&pthread_rwlock_destroy, "pthread_rwlock_destroy");
        symbol(&__pthread_rwlock_timedrdlock, "__pthread_rwlock_timedrdlock");
        symbol(&__pthread_rwlock_timedwrlock, "__pthread_rwlock_timedwrlock");
        symbol(&__pthread_rwlock_timedrdlock, timeName("pthread_rwlock_timedrdlock", "__pthread_rwlock_timedrdlock_time64"));
        symbol(&__pthread_rwlock_timedwrlock, timeName("pthread_rwlock_timedwrlock", "__pthread_rwlock_timedwrlock_time64"));
        for ([_][]const u8{ "__pthread_rwlock_", "pthread_rwlock_" }) |prefix| {
            symbol(&__pthread_rwlock_rdlock, prefix ++ "rdlock");
            symbol(&__pthread_rwlock_wrlock, prefix ++ "wrlock");
            symbol(&__pthread_rwlock_tryrdlock, prefix ++ "tryrdlock");
            symbol(&__pthread_rwlock_trywrlock, prefix ++ "trywrlock");
            symbol(&__pthread_rwlock_unlock, prefix ++ "unlock");
        }
    }
}

const writer = 0x7fffffff;
const waiting: c_int = @bitCast(@as(c_uint, 0x80000000));

fn pthread_rwlock_init(rw: *pthread_rwlock_t, a: ?*const pthread_rwlockattr_t) callconv(.c) c_int {
    rw.* = @import("std").mem.zeroes(pthread_rwlock_t);
    if (a) |attr| rw._rw_shared().* = @bitCast(attr.__attr[0] *% 128);
    return 0;
}
fn pthread_rwlock_destroy(_: *pthread_rwlock_t) callconv(.c) c_int {
    return 0;
}

pub fn __pthread_rwlock_tryrdlock(rw: *pthread_rwlock_t) callconv(.c) c_int {
    while (true) {
        const val = a_load(rw._rw_lock());
        const cnt = val & 0x7fffffff;
        if (cnt == writer) return no(.BUSY);
        if (cnt == writer - 1) return no(.AGAIN);
        if (a_cas(rw._rw_lock(), val, val + 1) == val) return 0;
    }
}
pub fn __pthread_rwlock_trywrlock(rw: *pthread_rwlock_t) callconv(.c) c_int {
    return if (a_cas(rw._rw_lock(), 0, writer) != 0) no(.BUSY) else 0;
}

fn timed(rw: *pthread_rwlock_t, at: ?*const timespec, comptime write: bool) c_int {
    const CLOCK_REALTIME = 0;
    const attempt = if (write) __pthread_rwlock_trywrlock else __pthread_rwlock_tryrdlock;
    const first = attempt(rw);
    if (first != no(.BUSY)) return first;

    var spins: u32 = 100;
    while (spins != 0 and a_load(rw._rw_lock()) != 0 and a_load(rw._rw_waiters()) == 0) : (spins -= 1) internal.a_spin();

    while (true) {
        const r = attempt(rw);
        if (r != no(.BUSY)) return r;
        const val = a_load(rw._rw_lock());
        if (val == 0 or (!write and val & 0x7fffffff != writer)) continue;
        const t = val | waiting;
        internal.a_inc(rw._rw_waiters());
        _ = a_cas(rw._rw_lock(), val, t);
        const e = internal.__timedwait(rw._rw_lock(), t, CLOCK_REALTIME, at, rw._rw_shared().* ^ 128);
        internal.a_dec(rw._rw_waiters());
        if (e != 0 and e != no(.INTR)) return e;
    }
}
pub fn __pthread_rwlock_timedrdlock(rw: *pthread_rwlock_t, at: ?*const timespec) callconv(.c) c_int {
    return timed(rw, at, false);
}
pub fn __pthread_rwlock_timedwrlock(rw: *pthread_rwlock_t, at: ?*const timespec) callconv(.c) c_int {
    return timed(rw, at, true);
}
pub fn __pthread_rwlock_rdlock(rw: *pthread_rwlock_t) callconv(.c) c_int {
    return timed(rw, null, false);
}
pub fn __pthread_rwlock_wrlock(rw: *pthread_rwlock_t) callconv(.c) c_int {
    return timed(rw, null, true);
}

pub fn __pthread_rwlock_unlock(rw: *pthread_rwlock_t) callconv(.c) c_int {
    const priv = rw._rw_shared().* ^ 128;
    while (true) {
        const val = a_load(rw._rw_lock());
        const cnt = val & 0x7fffffff;
        const waiters = a_load(rw._rw_waiters());
        const new = if (cnt == writer or cnt == 1) 0 else val -% 1;
        if (a_cas(rw._rw_lock(), val, new) != val) continue;
        // After a writer all readers may come.
        if (new == 0 and (waiters != 0 or val < 0)) internal.__wake(rw._rw_lock(), cnt, priv);
        return 0;
    }
}
