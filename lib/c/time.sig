//! Clocks, timers, and the functions between `time_t` and `struct tm`. `timer_create` is not here:
//! it makes threads.

const builtin = @import("builtin");
const arch = builtin.cpu.arch;
const std = @import("std");
const symbol = @import("../c.sig").symbol;
const internal = @import("internal.sig");
const sys = @import("sys/call.sig");
const calendar = @import("time/calendar.sig");
const Tm = calendar.Tm;
const zone = @import("time/zone.sig");
const asctime_r = @import("time/format.sig").asctime_r;
const time_t = internal.time_t;
const clockid_t = internal.clockid_t;
const timer_t = internal.timer_t;
const clock_t = internal.clock_t;
const timespec = internal.timespec;
const timeName = sys.timeName;

comptime {
    _ = zone;
    _ = @import("time/format.sig");
    if (internal.redir_time64) _ = @import("time/time32.sig");

    if (builtin.target.isMuslLibC()) {
        symbol(&clock_gettime, "__clock_gettime");
        symbol(&clock_gettime, timeName("clock_gettime", "__clock_gettime64"));
        symbol(&clock_settime, timeName("clock_settime", "__clock_settime64"));
        symbol(&clock_getres, timeName("clock_getres", "__clock_getres_time64"));
        symbol(&clock_nanosleep, "__clock_nanosleep");
        symbol(&clock_nanosleep, timeName("clock_nanosleep", "__clock_nanosleep_time64"));
        symbol(&nanosleep, timeName("nanosleep", "__nanosleep_time64"));
        symbol(&clock_getcpuclockid, "clock_getcpuclockid");
        symbol(&clock, "clock");
        symbol(&times, "times");
        symbol(&time, timeName("time", "__time64"));
        symbol(&gettimeofday, timeName("gettimeofday", "__gettimeofday_time64"));
        symbol(&ftime, timeName("ftime", "__ftime64"));
        symbol(&timespec_get, timeName("timespec_get", "__timespec_get_time64"));
        symbol(&utime, timeName("utime", "__utime64"));

        symbol(&timer_delete, "timer_delete");
        symbol(&timer_getoverrun, "timer_getoverrun");
        symbol(&timer_gettime, timeName("timer_gettime", "__timer_gettime64"));
        symbol(&timer_settime, timeName("timer_settime", "__timer_settime64"));

        symbol(&difftime, timeName("difftime", "__difftime64"));
        symbol(&mktime, timeName("mktime", "__mktime64"));
        symbol(&timegm, timeName("timegm", "__timegm_time64"));
        symbol(&gmtime, timeName("gmtime", "__gmtime64"));
        symbol(&gmtime_r, "__gmtime_r");
        symbol(&gmtime_r, timeName("gmtime_r", "__gmtime64_r"));
        symbol(&localtime, timeName("localtime", "__localtime64"));
        symbol(&localtime_r, "__localtime_r");
        symbol(&localtime_r, timeName("localtime_r", "__localtime64_r"));
        symbol(&ctime, timeName("ctime", "__ctime64"));
        symbol(&ctime_r, timeName("ctime_r", "__ctime64_r"));
    }
}

const CLOCK = struct {
    const REALTIME = 0;
    const PROCESS_CPUTIME_ID = 2;
    const THREAD_CPUTIME_ID = 3;
};
const TIMER_ABSTIME = 1;

// ------------------------------------------------------------------------------------- Clocks

/// The function of the kernel's that reads a clock without a system call. musl has none on
/// PowerPC, RISC-V, s390x and x32.
const Vdso = struct {
    version: [:0]const u8,
    name: [:0]const u8,
    /// One whose times are two `long`s, where that is not the same.
    name32: ?[:0]const u8 = null,
};
const vdso: ?Vdso = if (arch == .x86_64 and !internal.is_x32)
    .{ .version = "LINUX_2.6", .name = "__vdso_clock_gettime" }
else if (arch.isAarch64())
    .{ .version = "LINUX_2.6.39", .name = "__kernel_clock_gettime" }
else if (arch == .loongarch64)
    .{ .version = "LINUX_5.10", .name = "__vdso_clock_gettime" }
else if (arch.isMips64() and !internal.is_n32)
    .{ .version = "LINUX_2.6", .name = "__vdso_clock_gettime" }
else if (arch == .x86 or arch.isArm() or arch.isMips())
    .{ .version = "LINUX_2.6", .name = "__vdso_clock_gettime64", .name32 = "__vdso_clock_gettime" }
else
    null;

const ClockFn = fn (clockid_t, *timespec) callconv(.c) c_int;
const ClockFn32 = fn (clockid_t, *[2]c_long) callconv(.c) c_int;

/// `firstClock` until the first use, and null if the kernel has no such function.
var vdso_clock: ?*const ClockFn = &firstClock;
var vdso_clock32: ?*const ClockFn32 = null;

fn setClock(f: ?*const ClockFn) void {
    @atomicStore(?*const ClockFn, &vdso_clock, f, .release);
}

/// Threads may do this at the same time. They find the same.
fn firstClock(clk: clockid_t, ts: *timespec) callconv(.c) c_int {
    const v = vdso orelse return 0;
    var found: ?*const ClockFn = @ptrCast(@alignCast(internal.__vdsosym(v.version, v.name)));
    if (v.name32) |name32| {
        const found32: ?*const ClockFn32 = @ptrCast(@alignCast(internal.__vdsosym(v.version, name32)));
        // Some kernels for ARM removed only the older one if the clock has no register to read,
        // and left the newer one, which is slow then.
        if (arch.isArm() and found32 == null) found = null;
        if (found == null and found32 != null) {
            @atomicStore(?*const ClockFn32, &vdso_clock32, found32, .release);
            found = &clockWithTime32;
        }
    }
    setClock(found);
    const f = found orelse return -internal.no(.NOSYS);
    return f(clk, ts);
}

fn clockWithTime32(clk: clockid_t, ts: *timespec) callconv(.c) c_int {
    const f = @atomicLoad(?*const ClockFn32, &vdso_clock32, .acquire).?;
    var ts32: [2]c_long = undefined;
    const r = f(clk, &ts32);
    if (r != 0) return r;
    // After January 2038 only the system call is right.
    if (ts32[0] < 0) {
        setClock(null);
        return -internal.no(.NOSYS);
    }
    ts.* = .{ .tv_sec = ts32[0], .tv_nsec = ts32[1] };
    return 0;
}

pub fn clock_gettime(clk: clockid_t, ts: *timespec) callconv(.c) c_int {
    if (vdso != null) {
        if (@atomicLoad(?*const ClockFn, &vdso_clock, .acquire)) |f| {
            const r = f(clk, ts);
            if (r == 0) return 0;
            if (r == -internal.no(.INVAL)) return internal.fail(.INVAL);
            // Some kernels' functions refuse the clocks that they cannot read.
        }
    }
    const numbers = sys.Timed("clock_gettime", "clock_gettime64");
    const r = sys.call(numbers.new, .{ clk, ts });
    if (numbers.old) |old| if (r == sys.neg(.NOSYS)) {
        var ts32: [2]c_long = undefined;
        const r32 = sys.call(old, .{ clk, &ts32 });
        if (r32 == 0) ts.* = .{ .tv_sec = ts32[0], .tv_nsec = ts32[1] };
        return sys.int(r32);
    };
    return sys.int(r);
}

fn clock_settime(clk: clockid_t, ts: *const timespec) callconv(.c) c_int {
    const numbers = sys.Timed("clock_settime", "clock_settime64");
    const new = [2]c_longlong{ ts.tv_sec, ts.tv_nsec };
    const old = numbers.old orelse return sys.int(sys.call(numbers.new, .{ clk, &new }));
    if (!sys.is32(ts.tv_sec)) {
        const r = sys.call(numbers.new, .{ clk, &new });
        return if (r == sys.neg(.NOSYS)) sys.fail(.OPNOTSUPP) else sys.int(r);
    }
    return sys.int(sys.call(old, .{ clk, &[2]c_long{ @truncate(ts.tv_sec), ts.tv_nsec } }));
}

fn clock_getres(clk: clockid_t, maybe_ts: ?*timespec) callconv(.c) c_int {
    const numbers = sys.Timed("clock_getres", "clock_getres_time64");
    const old = numbers.old orelse return sys.int(sys.call(numbers.new, .{ clk, maybe_ts }));
    var ts32: [2]c_long = undefined;
    const r = sys.call(old, .{ clk, &ts32 });
    if (maybe_ts) |ts| if (r == 0) {
        ts.* = .{ .tv_sec = ts32[0], .tv_nsec = ts32[1] };
    };
    return sys.int(r);
}

/// Returns the number of the error.
pub fn clock_nanosleep(clk: clockid_t, flags: c_int, req: *const timespec, rem: ?*timespec) callconv(.c) c_int {
    if (clk == CLOCK.THREAD_CPUTIME_ID) return internal.no(.INVAL);
    const numbers = sys.Timed("clock_nanosleep", "clock_nanosleep_time64");
    // Kernels before 2.6 had only this.
    const simple = clk == CLOCK.REALTIME and flags == 0;
    const old = numbers.old orelse {
        if (sys.has("nanosleep") and simple) return errorOf(sys.cancel(.nanosleep, .{ req, rem }));
        const new = [2]c_longlong{ req.tv_sec, req.tv_nsec };
        return errorOf(sys.cancel(numbers.new, .{ clk, flags, &new, rem }));
    };
    return sleep32(numbers.new, old, clk, flags, simple, req, rem);
}

fn sleep32(new_number: sys.SYS, old_number: sys.SYS, clk: clockid_t, flags: c_int, simple: bool, req: *const timespec, maybe_rem: ?*timespec) c_int {
    if (!sys.is32(req.tv_sec)) {
        const new = [2]c_longlong{ req.tv_sec, req.tv_nsec };
        const r = sys.cancel(new_number, .{ clk, flags, &new, maybe_rem });
        if (r != sys.neg(.NOSYS)) return errorOf(r);
    }
    var ts32 = [2]c_long{ sys.clamp32(req.tv_sec), req.tv_nsec };
    const extra = req.tv_sec - ts32[0];
    const r = if (simple)
        sys.cancel(.nanosleep, .{ &ts32, &ts32 })
    else
        sys.cancel(old_number, .{ clk, flags, &ts32, &ts32 });
    if (maybe_rem) |rem| if (r == sys.neg(.INTR) and flags & TIMER_ABSTIME == 0) {
        rem.* = .{ .tv_sec = ts32[0] + extra, .tv_nsec = ts32[1] };
    };
    return errorOf(r);
}

fn errorOf(r: isize) c_int {
    return @intCast(-r);
}

fn nanosleep(req: *const timespec, rem: ?*timespec) callconv(.c) c_int {
    return sys.int(-@as(isize, clock_nanosleep(CLOCK.REALTIME, 0, req, rem)));
}

fn clock_getcpuclockid(pid: internal.pid_t, clk: *clockid_t) callconv(.c) c_int {
    const id: clockid_t = (~pid *% 8) +% 2;
    var ts: timespec = undefined;
    const r = sys.call(comptime sys.first(&.{ "clock_getres", "clock_getres_time64" }), .{ id, &ts });
    if (r == sys.neg(.INVAL)) return internal.no(.SRCH);
    if (r != 0) return errorOf(r);
    clk.* = id;
    return 0;
}

fn clock() callconv(.c) clock_t {
    var ts: timespec = undefined;
    if (clock_gettime(CLOCK.PROCESS_CPUTIME_ID, &ts) != 0) return -1;
    const max = std.math.maxInt(c_long);
    if (ts.tv_sec > max / 1000000) return -1;
    const micros = ts.tv_sec * 1000000 + @divTrunc(ts.tv_nsec, 1000);
    return if (micros > max) -1 else @intCast(micros);
}

/// On x32 the kernel's numbers have 64 bits, and a program's `tms` has `long`s.
fn times(tms: ?*[4]c_long) callconv(.c) clock_t {
    if (!internal.is_x32) return @truncate(sys.call(.times, .{tms}));
    var wide: [4]c_longlong = undefined;
    const r: i64 = @bitCast(@as(u64, std.os.linux.syscall1(.times, @intFromPtr(&wide))));
    if (tms) |out| for (out, wide) |*to, from| {
        to.* = @truncate(from);
    };
    return @intCast(r);
}

pub fn time(out: ?*time_t) callconv(.c) time_t {
    var ts: timespec = undefined;
    _ = clock_gettime(CLOCK.REALTIME, &ts);
    if (out) |t| t.* = ts.tv_sec;
    return ts.tv_sec;
}

fn gettimeofday(noalias maybe_tv: ?*internal.timeval, noalias tz: ?*anyopaque) callconv(.c) c_int {
    _ = tz;
    const tv = maybe_tv orelse return 0;
    var ts: timespec = undefined;
    _ = clock_gettime(CLOCK.REALTIME, &ts);
    tv.* = .{ .tv_sec = ts.tv_sec, .tv_usec = @divTrunc(ts.tv_nsec, 1000) };
    return 0;
}

/// `struct timeb`
const Timeb = extern struct { time: time_t, millitm: c_ushort, timezone: c_short = 0, dstflag: c_short = 0 };

fn ftime(tp: *Timeb) callconv(.c) c_int {
    var ts: timespec = undefined;
    _ = clock_gettime(CLOCK.REALTIME, &ts);
    tp.* = .{ .time = ts.tv_sec, .millitm = @intCast(@divTrunc(ts.tv_nsec, 1000000)) };
    return 0;
}

fn timespec_get(ts: *timespec, base: c_int) callconv(.c) c_int {
    const TIME_UTC = 1;
    if (base != TIME_UTC) return 0;
    return if (clock_gettime(CLOCK.REALTIME, ts) < 0) 0 else base;
}

const utimensat = @extern(*const fn (c_int, [*:0]const u8, ?*const [2]timespec, c_int) callconv(.c) c_int, .{
    .name = timeName("utimensat", "__utimensat_time64"),
});

fn utime(path: [*:0]const u8, seconds: ?*const [2]time_t) callconv(.c) c_int {
    const s = seconds orelse return utimensat(sys.AT.FDCWD, path, null, 0);
    return utimensat(sys.AT.FDCWD, path, &.{ .{ .tv_sec = s[0] }, .{ .tv_sec = s[1] } }, 0);
}

// ------------------------------------------------------------------------------------- Timers

/// A timer that calls a function is a thread, which `timer_create` marks with the highest bit.
fn timerThread(t: timer_t) ?internal.pthread_t {
    const bits = @intFromPtr(t);
    if (@as(isize, @bitCast(bits)) >= 0) return null;
    return @ptrFromInt(bits << 1);
}

/// What the kernel knows the timer as.
fn timerNumber(t: timer_t) usize {
    const thread = timerThread(t) orelse return @intFromPtr(t);
    return @intCast(internal.a_load(&thread.timer_id) & std.math.maxInt(c_int));
}

fn timer_delete(t: timer_t) callconv(.c) c_int {
    const thread = timerThread(t) orelse return @intCast(sys.call(.timer_delete, .{t}));
    // The thread deletes it.
    internal.a_store(&thread.timer_id, internal.a_load(&thread.timer_id) | std.math.minInt(c_int));
    _ = sys.call(.tkill, .{ thread.tid, internal.SIGTIMER });
    return 0;
}

fn timer_getoverrun(t: timer_t) callconv(.c) c_int {
    return sys.int(sys.call(.timer_getoverrun, .{timerNumber(t)}));
}

fn fromTime32(t: [4]c_long) internal.itimerspec {
    return .{
        .it_interval = .{ .tv_sec = t[0], .tv_nsec = t[1] },
        .it_value = .{ .tv_sec = t[2], .tv_nsec = t[3] },
    };
}

fn timer_gettime(t: timer_t, value: *internal.itimerspec) callconv(.c) c_int {
    const number = timerNumber(t);
    const numbers = sys.Timed("timer_gettime", "timer_gettime64");
    const r = sys.call(numbers.new, .{ number, value });
    if (numbers.old) |old| if (r == sys.neg(.NOSYS)) {
        var value32: [4]c_long = undefined;
        const r32 = sys.call(old, .{ number, &value32 });
        if (r32 == 0) value.* = fromTime32(value32);
        return sys.int(r32);
    };
    return sys.int(r);
}

fn timer_settime(
    t: timer_t,
    flags: c_int,
    noalias value: *const internal.itimerspec,
    noalias old_value: ?*internal.itimerspec,
) callconv(.c) c_int {
    const number = timerNumber(t);
    const interval = value.it_interval;
    const first = value.it_value;
    const numbers = sys.Timed("timer_settime", "timer_settime64");
    const new = [4]c_longlong{ interval.tv_sec, interval.tv_nsec, first.tv_sec, first.tv_nsec };
    const old = numbers.old orelse
        return sys.int(sys.call(numbers.new, .{ number, flags, &new, old_value }));

    const fits = sys.is32(interval.tv_sec) and sys.is32(first.tv_sec);
    if (!fits or old_value != null) {
        const r = sys.call(numbers.new, .{ number, flags, &new, old_value });
        if (r != sys.neg(.NOSYS)) return sys.int(r);
        if (!fits) return sys.fail(.OPNOTSUPP);
    }
    const new32 = [4]c_long{ @truncate(interval.tv_sec), interval.tv_nsec, @truncate(first.tv_sec), first.tv_nsec };
    var old32: [4]c_long = undefined;
    const r = sys.call(old, .{ number, flags, &new32, &old32 });
    if (old_value) |out| if (r == 0) {
        out.* = fromTime32(old32);
    };
    return sys.int(r);
}

// -------------------------------------------------------------------------------------- Dates

fn difftime(a: time_t, b: time_t) callconv(.c) f64 {
    return @floatFromInt(a -% b);
}

fn overflow() void {
    _ = internal.fail(.OVERFLOW);
}

pub fn mktime(tm: *Tm) callconv(.c) time_t {
    const local = calendar.toSeconds(tm);
    const then = zone.zoneAt(local, true);
    // The program may say that the time is one of summer, or is not.
    const other = tm.isdst >= 0 and then.summer != (tm.isdst != 0);
    const t = local - (if (other) then.other_offset else then.offset);

    const now = zone.zoneAt(t, false);
    var new: Tm = .{ .isdst = @intFromBool(now.summer), .gmtoff = now.offset, .zone = now.name };
    calendar.fromSeconds(t + now.offset, &new) catch {
        overflow();
        return -1;
    };
    tm.* = new;
    return t;
}

pub fn timegm(tm: *Tm) callconv(.c) time_t {
    const t = calendar.toSeconds(tm);
    return if (gmtime_r(&t, tm) == null) -1 else t;
}

pub fn gmtime_r(noalias t: *const time_t, noalias tm: *Tm) callconv(.c) ?*Tm {
    calendar.fromSeconds(t.*, tm) catch {
        overflow();
        return null;
    };
    tm.isdst = 0;
    tm.gmtoff = 0;
    tm.zone = zone.utc;
    return tm;
}

pub fn gmtime(t: *const time_t) callconv(.c) ?*Tm {
    const static = struct {
        var tm: Tm = .{};
    };
    return gmtime_r(t, &static.tm);
}

pub fn localtime_r(noalias t: *const time_t, noalias tm: *Tm) callconv(.c) ?*Tm {
    if (calendar.isFar(t.*)) {
        overflow();
        return null;
    }
    const now = zone.zoneAt(t.*, false);
    tm.isdst = @intFromBool(now.summer);
    tm.gmtoff = now.offset;
    tm.zone = now.name;
    calendar.fromSeconds(t.* + now.offset, tm) catch {
        overflow();
        return null;
    };
    return tm;
}

pub fn localtime(t: *const time_t) callconv(.c) ?*Tm {
    const static = struct {
        var tm: Tm = .{};
    };
    return localtime_r(t, &static.tm);
}

pub fn ctime_r(t: *const time_t, buf: *[26]u8) callconv(.c) ?[*:0]u8 {
    var tm: Tm = undefined;
    return if (localtime_r(t, &tm) == null) null else asctime_r(&tm, buf);
}

/// C lets it change what `localtime` and `asctime` have returned.
pub fn ctime(t: *const time_t) callconv(.c) ?[*:0]u8 {
    return asctime(localtime(t) orelse return null);
}
extern "c" fn asctime(*const Tm) [*:0]u8;

test timegm {
    var tm: Tm = .{ .year = 101, .mon = 8, .mday = 9, .hour = 1, .min = 46, .sec = 40, .isdst = 1 };
    try std.testing.expectEqual(1000000000, timegm(&tm));
    try std.testing.expectEqual(251, tm.yday);
    try std.testing.expectEqual(0, tm.isdst);
    try std.testing.expectEqualStrings("UTC", std.mem.span(tm.zone.?));
}
