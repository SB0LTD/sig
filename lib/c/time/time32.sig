//! For programs that were built when `time_t` had 32 bits: on processors where that was so, the
//! plain names of the functions with a time are these, and newer programs use the functions with
//! other names, such as `__time64`. A time of 32 bits is two `long`s.

const builtin = @import("builtin");
const std = @import("std");
const symbol = @import("../../c.sig").symbol;
const internal = @import("../internal.sig");
const sys = @import("../sys/call.sig");
const c_time = @import("../time.sig");
const Tm = @import("calendar.sig").Tm;
const Stat = @import("../stat.sig").Stat;
const timespec = internal.timespec;
const timeval = internal.timeval;
const itimerval = internal.itimerval;
const itimerspec = internal.itimerspec;

const Pair = [2]c_long;
/// The interval and the value of a timer.
const Timer32 = [2]Pair;
const time32_t = c_long;
const Any = ?*anyopaque;

comptime {
    if (builtin.target.isMuslLibC() and internal.redir_time64) {
        symbol(&adjtime, "adjtime");
        symbol(&adjtimex, "adjtimex");
        symbol(&aio_suspend, "aio_suspend");
        symbol(&clock_adjtime, "clock_adjtime");
        symbol(&clock_getres, "clock_getres");
        symbol(&clock_gettime, "clock_gettime");
        symbol(&clock_nanosleep, "clock_nanosleep");
        symbol(&clock_settime, "clock_settime");
        symbol(&cnd_timedwait, "cnd_timedwait");
        symbol(&ctime, "ctime");
        symbol(&ctime_r, "ctime_r");
        symbol(&difftime, "difftime");
        symbol(&fstat, "fstat");
        symbol(&fstatat, "fstatat");
        symbol(&ftime, "ftime");
        symbol(&futimens, "futimens");
        symbol(&futimes, "futimes");
        symbol(&futimesat, "futimesat");
        symbol(&getitimer, "getitimer");
        symbol(&getrusage, "getrusage");
        symbol(&gettimeofday, "gettimeofday");
        symbol(&gmtime, "gmtime");
        symbol(&gmtime_r, "gmtime_r");
        symbol(&localtime, "localtime");
        symbol(&localtime_r, "localtime_r");
        symbol(&lstat, "lstat");
        symbol(&lutimes, "lutimes");
        symbol(&mktime, "mktime");
        symbol(&mq_timedreceive, "mq_timedreceive");
        symbol(&mq_timedsend, "mq_timedsend");
        symbol(&mtx_timedlock, "mtx_timedlock");
        symbol(&nanosleep, "nanosleep");
        symbol(&ppoll, "ppoll");
        symbol(&pselect, "pselect");
        symbol(&pthread_cond_timedwait, "pthread_cond_timedwait");
        symbol(&pthread_mutex_timedlock, "pthread_mutex_timedlock");
        symbol(&pthread_rwlock_timedrdlock, "pthread_rwlock_timedrdlock");
        symbol(&pthread_rwlock_timedwrlock, "pthread_rwlock_timedwrlock");
        symbol(&pthread_timedjoin_np, "pthread_timedjoin_np");
        symbol(&recvmmsg, "recvmmsg");
        symbol(&sched_rr_get_interval, "sched_rr_get_interval");
        symbol(&select, "select");
        symbol(&sem_timedwait, "sem_timedwait");
        symbol(&semtimedop, "semtimedop");
        symbol(&setitimer, "setitimer");
        symbol(&settimeofday, "settimeofday");
        symbol(&sigtimedwait, "sigtimedwait");
        symbol(&stat, "stat");
        symbol(&stime, "stime");
        symbol(&thrd_sleep, "thrd_sleep");
        symbol(&time, "time");
        symbol(&timegm, "timegm");
        symbol(&timer_gettime, "timer_gettime");
        symbol(&timer_settime, "timer_settime");
        symbol(&timerfd_gettime, "timerfd_gettime");
        symbol(&timerfd_settime, "timerfd_settime");
        symbol(&timespec_get, "timespec_get");
        symbol(&utime, "utime");
        symbol(&utimensat, "utimensat");
        symbol(&utimes, "utimes");
        symbol(&wait3, "wait3");
        symbol(&wait4, "wait4");

        // For programs that were built for glibc.
        symbol(&__fxstat, "__fxstat");
        symbol(&__fxstatat, "__fxstatat");
        symbol(&__lxstat, "__lxstat");
        symbol(&__xstat, "__xstat");
    }
}

/// The functions for times of 64 bits. What they do not look at here is `?*anyopaque`.
const c = struct {
    const Spec = ?*const timespec;
    const Vals = ?*const [2]timeval;

    extern "c" fn __adjtime64(*const timeval, *timeval) c_int;
    extern "c" fn __aio_suspend_time64(Any, c_int, Spec) c_int;
    extern "c" fn __clock_adjtime64(c_int, *Timex(timeval)) c_int;
    extern "c" fn __clock_getres_time64(c_int, *timespec) c_int;
    extern "c" fn __clock_settime64(c_int, *const timespec) c_int;
    extern "c" fn __cnd_timedwait_time64(Any, Any, Spec) c_int;
    extern "c" fn __fstat_time64(c_int, *Stat) c_int;
    extern "c" fn __fstatat_time64(c_int, [*:0]const u8, *Stat, c_int) c_int;
    extern "c" fn __futimens_time64(c_int, ?*const [2]timespec) c_int;
    extern "c" fn __futimes_time64(c_int, Vals) c_int;
    extern "c" fn __futimesat_time64(c_int, ?[*:0]const u8, Vals) c_int;
    extern "c" fn __getitimer_time64(c_int, *itimerval) c_int;
    extern "c" fn __getrusage_time64(c_int, *sys.Rusage) c_int;
    extern "c" fn __lstat_time64([*:0]const u8, *Stat) c_int;
    extern "c" fn __lutimes_time64([*:0]const u8, Vals) c_int;
    extern "c" fn __mq_timedreceive_time64(c_int, Any, usize, ?*c_uint, Spec) isize;
    extern "c" fn __mq_timedsend_time64(c_int, Any, usize, c_uint, Spec) c_int;
    extern "c" fn __mtx_timedlock_time64(Any, Spec) c_int;
    extern "c" fn __nanosleep_time64(*const timespec, *timespec) c_int;
    extern "c" fn __ppoll_time64(Any, c_ulong, Spec, Any) c_int;
    extern "c" fn __pselect_time64(c_int, Any, Any, Any, Spec, Any) c_int;
    extern "c" fn __pthread_cond_timedwait_time64(Any, Any, Spec) c_int;
    extern "c" fn __pthread_mutex_timedlock_time64(Any, Spec) c_int;
    extern "c" fn __pthread_rwlock_timedrdlock_time64(Any, Spec) c_int;
    extern "c" fn __pthread_rwlock_timedwrlock_time64(Any, Spec) c_int;
    extern "c" fn __pthread_timedjoin_np_time64(Any, Any, Spec) c_int;
    extern "c" fn __recvmmsg_time64(c_int, Any, c_uint, c_uint, Spec) c_int;
    extern "c" fn __sched_rr_get_interval_time64(c_int, *timespec) c_int;
    extern "c" fn __select_time64(c_int, Any, Any, Any, ?*const timeval) c_int;
    extern "c" fn __sem_timedwait_time64(Any, Spec) c_int;
    extern "c" fn __semtimedop_time64(c_int, Any, usize, Spec) c_int;
    extern "c" fn __setitimer_time64(c_int, *const itimerval, *itimerval) c_int;
    extern "c" fn __settimeofday_time64(?*const timeval, Any) c_int;
    extern "c" fn __sigtimedwait_time64(Any, Any, Spec) c_int;
    extern "c" fn __stat_time64([*:0]const u8, *Stat) c_int;
    extern "c" fn __stime64(*const i64) c_int;
    extern "c" fn __thrd_sleep_time64(*const timespec, *timespec) c_int;
    extern "c" fn __timer_gettime64(Any, *itimerspec) c_int;
    extern "c" fn __timer_settime64(Any, c_int, *const itimerspec, ?*itimerspec) c_int;
    extern "c" fn __timerfd_gettime64(c_int, *itimerspec) c_int;
    extern "c" fn __timerfd_settime64(c_int, c_int, *const itimerspec, ?*itimerspec) c_int;
    extern "c" fn __timespec_get_time64(*timespec, c_int) c_int;
    extern "c" fn __utime64([*:0]const u8, ?*const [2]i64) c_int;
    extern "c" fn __utimensat_time64(c_int, ?[*:0]const u8, ?*const [2]timespec, c_int) c_int;
    extern "c" fn __utimes_time64([*:0]const u8, Vals) c_int;
    extern "c" fn __wait4_time64(c_int, ?*c_int, c_int, ?*sys.Rusage) c_int;
};

// ------------------------------------------------------------------------------- Conversions

fn spec(t: Pair) timespec {
    return .{ .tv_sec = t[0], .tv_nsec = t[1] };
}

fn val(t: Pair) timeval {
    return .{ .tv_sec = t[0], .tv_usec = t[1] };
}

/// A time that a program may leave out. `out` is where it goes.
fn maybeSpec(t: ?*const Pair, out: *timespec) ?*const timespec {
    out.* = spec((t orelse return null).*);
    return out;
}

fn maybeSpecs(t: ?*const [2]Pair, out: *[2]timespec) ?*const [2]timespec {
    const pairs = t orelse return null;
    out.* = .{ spec(pairs[0]), spec(pairs[1]) };
    return out;
}

fn maybeVals(t: ?*const [2]Pair, out: *[2]timeval) ?*const [2]timeval {
    const pairs = t orelse return null;
    out.* = .{ val(pairs[0]), val(pairs[1]) };
    return out;
}

// These do not look whether the time fits: a call has already changed something, or it is the
// length of a time.

fn fromSpec(t: timespec) Pair {
    return .{ @truncate(t.tv_sec), t.tv_nsec };
}

fn fromVal(t: timeval) Pair {
    return .{ @truncate(t.tv_sec), @truncate(t.tv_usec) };
}

fn fromItimerval(t: itimerval) Timer32 {
    return .{ fromVal(t.it_interval), fromVal(t.it_value) };
}

fn fromItimerspec(t: itimerspec) Timer32 {
    return .{ fromSpec(t.it_interval), fromSpec(t.it_value) };
}

/// Seconds since 1970 end in January 2038.
fn fits(t: i64) bool {
    if (sys.is32(t)) return true;
    sys.setErrno(.OVERFLOW);
    return false;
}

// --------------------------------------------------------------------------------- Functions

fn adjtime(in: *const Pair, out32: ?*Pair) callconv(.c) c_int {
    var out: timeval = undefined;
    const r = c.__adjtime64(&val(in.*), &out);
    if (r == 0) {
        if (out32) |o| o.* = fromVal(out);
    }
    return r;
}

/// `struct timex`
fn Timex(comptime Time: type) type {
    return extern struct {
        modes: c_uint,
        offset: c_long,
        freq: c_long,
        maxerror: c_long,
        esterror: c_long,
        status: c_int,
        constant: c_long,
        precision: c_long,
        tolerance: c_long,
        time: Time,
        tick: c_long,
        ppsfreq: c_long,
        jitter: c_long,
        shift: c_int,
        stabil: c_long,
        jitcnt: c_long,
        calcnt: c_long,
        errcnt: c_long,
        stbcnt: c_long,
        tai: c_int,
        _: [11]c_int,
    };
}

fn copyTimex(to: anytype, from: anytype) void {
    inline for (.{
        "modes",     "offset",  "freq",   "maxerror", "esterror", "status", "constant", "precision",
        "tolerance", "tick",    "ppsfreq", "jitter",  "shift",    "stabil", "jitcnt",   "calcnt",
        "errcnt",    "stbcnt",  "tai",
    }) |field| @field(to, field) = @field(from, field);
}

fn clock_adjtime(clock: c_int, tx32: *Timex(Pair)) callconv(.c) c_int {
    var tx: Timex(timeval) = undefined;
    copyTimex(&tx, tx32);
    tx.time = val(tx32.time);
    tx._ = @splat(0);
    const r = c.__clock_adjtime64(clock, &tx);
    if (r < 0) return r;
    copyTimex(tx32, &tx);
    tx32.time = fromVal(tx.time);
    return r;
}

fn adjtimex(tx32: *Timex(Pair)) callconv(.c) c_int {
    const CLOCK_REALTIME = 0;
    return clock_adjtime(CLOCK_REALTIME, tx32);
}

fn aio_suspend(blocks: Any, count: c_int, t: ?*const Pair) callconv(.c) c_int {
    var ts: timespec = undefined;
    return c.__aio_suspend_time64(blocks, count, maybeSpec(t, &ts));
}

fn clock_getres(clock: c_int, out: ?*Pair) callconv(.c) c_int {
    var ts: timespec = undefined;
    const r = c.__clock_getres_time64(clock, &ts);
    if (r == 0) {
        if (out) |o| o.* = fromSpec(ts);
    }
    return r;
}

fn clock_gettime(clock: c_int, out: *Pair) callconv(.c) c_int {
    var ts: timespec = undefined;
    const r = c_time.clock_gettime(clock, &ts);
    if (r != 0) return r;
    if (!fits(ts.tv_sec)) return -1;
    out.* = fromSpec(ts);
    return 0;
}

fn clock_settime(clock: c_int, t: *const Pair) callconv(.c) c_int {
    return c.__clock_settime64(clock, &spec(t.*));
}

fn clock_nanosleep(clock: c_int, flags: c_int, t: *const Pair, rem32: ?*Pair) callconv(.c) c_int {
    const TIMER_ABSTIME = 1;
    var rem: timespec = undefined;
    const r = c_time.clock_nanosleep(clock, flags, &spec(t.*), &rem);
    if (r == internal.no(.INTR) and flags & TIMER_ABSTIME == 0) {
        if (rem32) |o| o.* = fromSpec(rem);
    }
    return r;
}

fn sleepWith(comptime sleep: anytype, t: *const Pair, rem32: ?*Pair) c_int {
    var rem: timespec = undefined;
    const r = sleep(&spec(t.*), &rem);
    if (r < 0 and sys.errnoIs(.INTR)) {
        if (rem32) |o| o.* = fromSpec(rem);
    }
    return r;
}

fn nanosleep(t: *const Pair, rem: ?*Pair) callconv(.c) c_int {
    return sleepWith(c.__nanosleep_time64, t, rem);
}

fn thrd_sleep(t: *const Pair, rem: ?*Pair) callconv(.c) c_int {
    return sleepWith(c.__thrd_sleep_time64, t, rem);
}

fn cnd_timedwait(cond: Any, mutex: Any, t: ?*const Pair) callconv(.c) c_int {
    var ts: timespec = undefined;
    return c.__cnd_timedwait_time64(cond, mutex, maybeSpec(t, &ts));
}

fn mtx_timedlock(mutex: Any, t: ?*const Pair) callconv(.c) c_int {
    var ts: timespec = undefined;
    return c.__mtx_timedlock_time64(mutex, maybeSpec(t, &ts));
}

fn pthread_cond_timedwait(cond: Any, mutex: Any, t: ?*const Pair) callconv(.c) c_int {
    var ts: timespec = undefined;
    return c.__pthread_cond_timedwait_time64(cond, mutex, maybeSpec(t, &ts));
}

fn pthread_mutex_timedlock(mutex: Any, t: ?*const Pair) callconv(.c) c_int {
    var ts: timespec = undefined;
    return c.__pthread_mutex_timedlock_time64(mutex, maybeSpec(t, &ts));
}

fn pthread_rwlock_timedrdlock(rwlock: Any, t: ?*const Pair) callconv(.c) c_int {
    var ts: timespec = undefined;
    return c.__pthread_rwlock_timedrdlock_time64(rwlock, maybeSpec(t, &ts));
}

fn pthread_rwlock_timedwrlock(rwlock: Any, t: ?*const Pair) callconv(.c) c_int {
    var ts: timespec = undefined;
    return c.__pthread_rwlock_timedwrlock_time64(rwlock, maybeSpec(t, &ts));
}

fn pthread_timedjoin_np(thread: Any, result: Any, t: ?*const Pair) callconv(.c) c_int {
    var ts: timespec = undefined;
    return c.__pthread_timedjoin_np_time64(thread, result, maybeSpec(t, &ts));
}

fn sem_timedwait(sem: Any, t: ?*const Pair) callconv(.c) c_int {
    var ts: timespec = undefined;
    return c.__sem_timedwait_time64(sem, maybeSpec(t, &ts));
}

fn semtimedop(id: c_int, ops: Any, count: usize, t: ?*const Pair) callconv(.c) c_int {
    var ts: timespec = undefined;
    return c.__semtimedop_time64(id, ops, count, maybeSpec(t, &ts));
}

fn mq_timedreceive(mqd: c_int, msg: Any, len: usize, prio: ?*c_uint, t: ?*const Pair) callconv(.c) isize {
    var ts: timespec = undefined;
    return c.__mq_timedreceive_time64(mqd, msg, len, prio, maybeSpec(t, &ts));
}

fn mq_timedsend(mqd: c_int, msg: Any, len: usize, prio: c_uint, t: ?*const Pair) callconv(.c) c_int {
    var ts: timespec = undefined;
    return c.__mq_timedsend_time64(mqd, msg, len, prio, maybeSpec(t, &ts));
}

fn recvmmsg(fd: c_int, msgs: Any, count: c_uint, flags: c_uint, t: ?*const Pair) callconv(.c) c_int {
    var ts: timespec = undefined;
    return c.__recvmmsg_time64(fd, msgs, count, flags, maybeSpec(t, &ts));
}

fn ppoll(fds: Any, count: c_ulong, t: ?*const Pair, mask: Any) callconv(.c) c_int {
    var ts: timespec = undefined;
    return c.__ppoll_time64(fds, count, maybeSpec(t, &ts), mask);
}

fn pselect(n: c_int, reads: Any, writes: Any, others: Any, t: ?*const Pair, mask: Any) callconv(.c) c_int {
    var ts: timespec = undefined;
    return c.__pselect_time64(n, reads, writes, others, maybeSpec(t, &ts), mask);
}

fn select(n: c_int, reads: Any, writes: Any, others: Any, t: ?*const Pair) callconv(.c) c_int {
    return c.__select_time64(n, reads, writes, others, if (t) |p| &val(p.*) else null);
}

fn sigtimedwait(set: Any, info: Any, t: ?*const Pair) callconv(.c) c_int {
    var ts: timespec = undefined;
    return c.__sigtimedwait_time64(set, info, maybeSpec(t, &ts));
}

fn sched_rr_get_interval(pid: c_int, out: *Pair) callconv(.c) c_int {
    var ts: timespec = undefined;
    const r = c.__sched_rr_get_interval_time64(pid, &ts);
    if (r == 0) out.* = fromSpec(ts);
    return r;
}

fn ctime(t: *const time32_t) callconv(.c) ?[*:0]u8 {
    return c_time.ctime(&@as(i64, t.*));
}

fn ctime_r(t: *const time32_t, buf: *[26]u8) callconv(.c) ?[*:0]u8 {
    return c_time.ctime_r(&@as(i64, t.*), buf);
}

fn gmtime(t: *const time32_t) callconv(.c) ?*Tm {
    return c_time.gmtime(&@as(i64, t.*));
}

fn gmtime_r(t: *const time32_t, tm: *Tm) callconv(.c) ?*Tm {
    return c_time.gmtime_r(&@as(i64, t.*), tm);
}

fn localtime(t: *const time32_t) callconv(.c) ?*Tm {
    return c_time.localtime(&@as(i64, t.*));
}

fn localtime_r(t: *const time32_t, tm: *Tm) callconv(.c) ?*Tm {
    return c_time.localtime_r(&@as(i64, t.*), tm);
}

fn mktime(tm: *Tm) callconv(.c) time32_t {
    var new = tm.*;
    const t = c_time.mktime(&new);
    if (!fits(t)) return -1;
    tm.* = new;
    return @truncate(t);
}

fn timegm(tm: *Tm) callconv(.c) time32_t {
    const t = c_time.timegm(tm);
    return if (fits(t)) @truncate(t) else -1;
}

fn time(out: ?*time32_t) callconv(.c) time32_t {
    const t = c_time.time(null);
    if (!fits(t)) return -1;
    if (out) |o| o.* = @truncate(t);
    return @truncate(t);
}

fn difftime(a: time32_t, b: time32_t) callconv(.c) f64 {
    return @floatFromInt(@as(i64, a) - b);
}

fn stime(t: *const time32_t) callconv(.c) c_int {
    return c.__stime64(&@as(i64, t.*));
}

const Timeb32 = extern struct { time: i32, millitm: c_ushort, timezone: c_short = 0, dstflag: c_short = 0 };

fn ftime(tp: *Timeb32) callconv(.c) c_int {
    var t: Pair = undefined;
    if (clock_gettime(0, &t) != 0) return -1;
    tp.* = .{ .time = t[0], .millitm = @intCast(@divTrunc(t[1], 1000000)) };
    return 0;
}

fn gettimeofday(maybe_out: ?*Pair, tz: Any) callconv(.c) c_int {
    _ = tz;
    const out = maybe_out orelse return 0;
    var t: Pair = undefined;
    if (clock_gettime(0, &t) != 0) return -1;
    out.* = .{ t[0], @divTrunc(t[1], 1000) };
    return 0;
}

fn settimeofday(t: ?*const Pair, tz: Any) callconv(.c) c_int {
    _ = tz;
    return c.__settimeofday_time64(if (t) |p| &val(p.*) else null, null);
}

fn timespec_get(out: *Pair, base: c_int) callconv(.c) c_int {
    var ts: timespec = undefined;
    const r = c.__timespec_get_time64(&ts, base);
    if (r == 0 or !fits(ts.tv_sec)) return 0;
    out.* = fromSpec(ts);
    return r;
}

/// The structure for programs has the times of 64 bits at its end, so the old one is its start,
/// where the kernel's times of 32 bits still are.
fn copyStat(r: c_int, st: *const Stat, out: *anyopaque) c_int {
    const old_size = @offsetOf(Stat, "atim");
    if (r == 0) @memcpy(@as([*]u8, @ptrCast(out))[0..old_size], std.mem.asBytes(st)[0..old_size]);
    return r;
}

fn stat(noalias path: [*:0]const u8, noalias out: *anyopaque) callconv(.c) c_int {
    var st: Stat = undefined;
    return copyStat(c.__stat_time64(path, &st), &st, out);
}

fn lstat(noalias path: [*:0]const u8, noalias out: *anyopaque) callconv(.c) c_int {
    var st: Stat = undefined;
    return copyStat(c.__lstat_time64(path, &st), &st, out);
}

fn fstat(fd: c_int, out: *anyopaque) callconv(.c) c_int {
    var st: Stat = undefined;
    return copyStat(c.__fstat_time64(fd, &st), &st, out);
}

fn fstatat(fd: c_int, noalias path: [*:0]const u8, noalias out: *anyopaque, flags: c_int) callconv(.c) c_int {
    var st: Stat = undefined;
    return copyStat(c.__fstatat_time64(fd, path, &st, flags), &st, out);
}

fn __xstat(version: c_int, path: [*:0]const u8, out: *anyopaque) callconv(.c) c_int {
    _ = version;
    return stat(path, out);
}

fn __lxstat(version: c_int, path: [*:0]const u8, out: *anyopaque) callconv(.c) c_int {
    _ = version;
    return lstat(path, out);
}

fn __fxstat(version: c_int, fd: c_int, out: *anyopaque) callconv(.c) c_int {
    _ = version;
    return fstat(fd, out);
}

fn __fxstatat(version: c_int, fd: c_int, path: [*:0]const u8, out: *anyopaque, flags: c_int) callconv(.c) c_int {
    _ = version;
    return fstatat(fd, path, out, flags);
}

fn futimens(fd: c_int, t: ?*const [2]Pair) callconv(.c) c_int {
    var ts: [2]timespec = undefined;
    return c.__futimens_time64(fd, maybeSpecs(t, &ts));
}

fn utimensat(fd: c_int, path: ?[*:0]const u8, t: ?*const [2]Pair, flags: c_int) callconv(.c) c_int {
    var ts: [2]timespec = undefined;
    return c.__utimensat_time64(fd, path, maybeSpecs(t, &ts), flags);
}

fn futimes(fd: c_int, t: ?*const [2]Pair) callconv(.c) c_int {
    var tv: [2]timeval = undefined;
    return c.__futimes_time64(fd, maybeVals(t, &tv));
}

fn futimesat(fd: c_int, path: ?[*:0]const u8, t: ?*const [2]Pair) callconv(.c) c_int {
    var tv: [2]timeval = undefined;
    return c.__futimesat_time64(fd, path, maybeVals(t, &tv));
}

fn lutimes(path: [*:0]const u8, t: ?*const [2]Pair) callconv(.c) c_int {
    var tv: [2]timeval = undefined;
    return c.__lutimes_time64(path, maybeVals(t, &tv));
}

fn utimes(path: [*:0]const u8, t: ?*const [2]Pair) callconv(.c) c_int {
    var tv: [2]timeval = undefined;
    return c.__utimes_time64(path, maybeVals(t, &tv));
}

fn utime(path: [*:0]const u8, t: ?*const Pair) callconv(.c) c_int {
    return c.__utime64(path, if (t) |p| &[2]i64{ p[0], p[1] } else null);
}

fn getitimer(which: c_int, out: *Timer32) callconv(.c) c_int {
    var old: itimerval = undefined;
    const r = c.__getitimer_time64(which, &old);
    if (r == 0) out.* = fromItimerval(old);
    return r;
}

fn setitimer(which: c_int, noalias t: *const Timer32, noalias out: ?*Timer32) callconv(.c) c_int {
    var old: itimerval = undefined;
    const r = c.__setitimer_time64(which, &.{ .it_interval = val(t[0]), .it_value = val(t[1]) }, &old);
    if (r == 0) {
        if (out) |o| o.* = fromItimerval(old);
    }
    return r;
}

fn timer_gettime(timer: Any, out: *Timer32) callconv(.c) c_int {
    var old: itimerspec = undefined;
    const r = c.__timer_gettime64(timer, &old);
    if (r == 0) out.* = fromItimerspec(old);
    return r;
}

fn timerfd_gettime(fd: c_int, out: *Timer32) callconv(.c) c_int {
    var old: itimerspec = undefined;
    const r = c.__timerfd_gettime64(fd, &old);
    if (r == 0) out.* = fromItimerspec(old);
    return r;
}

fn timer_settime(timer: Any, flags: c_int, noalias t: *const Timer32, noalias out: ?*Timer32) callconv(.c) c_int {
    var old: itimerspec = undefined;
    const new: itimerspec = .{ .it_interval = spec(t[0]), .it_value = spec(t[1]) };
    const r = c.__timer_settime64(timer, flags, &new, if (out != null) &old else null);
    if (r == 0) {
        if (out) |o| o.* = fromItimerspec(old);
    }
    return r;
}

fn timerfd_settime(fd: c_int, flags: c_int, noalias t: *const Timer32, noalias out: ?*Timer32) callconv(.c) c_int {
    var old: itimerspec = undefined;
    const new: itimerspec = .{ .it_interval = spec(t[0]), .it_value = spec(t[1]) };
    const r = c.__timerfd_settime64(fd, flags, &new, if (out != null) &old else null);
    if (r == 0) {
        if (out) |o| o.* = fromItimerspec(old);
    }
    return r;
}

const Rusage32 = extern struct {
    utime: Pair,
    stime: Pair,
    slots: [14]c_long,

    fn from(usage: *const sys.Rusage) Rusage32 {
        return .{
            .utime = .{ @truncate(usage.utime.sec), @truncate(usage.utime.usec) },
            .stime = .{ @truncate(usage.stime.sec), @truncate(usage.stime.usec) },
            .slots = usage.slots,
        };
    }
};

fn getrusage(who: c_int, out: *Rusage32) callconv(.c) c_int {
    var usage: sys.Rusage = undefined;
    const r = c.__getrusage_time64(who, &usage);
    if (r == 0) out.* = .from(&usage);
    return r;
}

// musl fills in the usage only if there was no child (the result is 0), which cannot be meant.

fn wait3(status: ?*c_int, options: c_int, out: ?*Rusage32) callconv(.c) c_int {
    return wait4(-1, status, options, out);
}

fn wait4(pid: c_int, status: ?*c_int, options: c_int, out: ?*Rusage32) callconv(.c) c_int {
    var usage: sys.Rusage = undefined;
    const r = c.__wait4_time64(pid, status, options, if (out != null) &usage else null);
    if (r > 0) {
        if (out) |o| o.* = .from(&usage);
    }
    return r;
}
