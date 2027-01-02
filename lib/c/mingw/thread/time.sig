//! Clocks and sleeping of winpthreads (clock.c, nanosleep.c), and the points in time until which
//! the other files wait.
//!
//! Copyright (c) 2011-2016 mingw-w64 project, MIT license.

const builtin = @import("builtin");
const std = @import("std");

const symbol = @import("../../../c.sig").symbol;
const win = @import("win.sig");
const core = @import("core.sig");
const fail = win.fail;
const no = win.no;

comptime {
    if (builtin.target.isMinGW()) {
        symbol(&clock_getres32, "clock_getres32");
        symbol(&clock_getres64, "clock_getres");
        symbol(&clock_getres64, "clock_getres64");
        symbol(&clock_gettime32, "clock_gettime32");
        symbol(&clock_gettime64, "clock_gettime");
        symbol(&clock_gettime64, "clock_gettime64");
        symbol(&clock_settime32, "clock_settime32");
        symbol(&clock_settime64, "clock_settime");
        symbol(&clock_settime64, "clock_settime64");
        symbol(&clock_nanosleep32, "clock_nanosleep32");
        symbol(&clock_nanosleep64, "clock_nanosleep");
        symbol(&clock_nanosleep64, "clock_nanosleep64");
        symbol(&nanosleep32, "nanosleep32");
        symbol(&nanosleep64, "nanosleep");
        symbol(&nanosleep64, "nanosleep64");
        symbol(&pthread_delay32_np, "pthread_delay32_np");
        symbol(&pthread_delay64_np, "pthread_delay_np");
        symbol(&pthread_delay64_np, "pthread_delay64_np");
    }
}

pub const Timespec32 = extern struct {
    sec: i32 = 0,
    nsec: c_long = 0,

    pub fn wide(t: Timespec32) Timespec64 {
        return .{ .sec = t.sec, .nsec = t.nsec };
    }
};

pub const Timespec64 = extern struct {
    sec: i64 = 0,
    nsec: c_long = 0,

    /// 100 ns each, rounded up. Less than none is none.
    fn units(t: Timespec64) u64 {
        if (t.sec < 0) return 0;
        const seconds: u64 = @intCast(t.sec);
        const rest: u64 = @intCast(@max(t.nsec, 0));
        return seconds *| per_second +| (rest + 99) / 100;
    }

    fn fromUnits(n: u64) Timespec64 {
        return .{ .sec = @intCast(n / per_second), .nsec = @intCast((n % per_second) * 100) };
    }

    fn narrow(t: Timespec64) Timespec32 {
        return .{ .sec = @truncate(t.sec), .nsec = t.nsec };
    }
};

/// Units of 100 ns in a second.
const per_second = 10_000_000;
const ns_per_s = 1_000_000_000;
/// From 1601, where Windows begins to count, to 1970.
const epoch = 116_444_736_000_000_000;

// ------------------------------------------------------------------------------- Waiting until

/// As `monotonic` counts. Null: never.
pub const Deadline = ?u64;

/// In units of 100 ns. Waits use this clock, so that setting the time does not change them.
pub fn monotonic() u64 {
    var frequency: i64 = undefined;
    var counter: i64 = undefined;
    _ = win.QueryPerformanceFrequency(&frequency);
    _ = win.QueryPerformanceCounter(&counter);
    return scale(@intCast(counter), @intCast(frequency), per_second);
}

/// `counter / frequency * unit`, without overflow.
fn scale(counter: u64, frequency: u64, unit: u64) u64 {
    return counter / frequency * unit + (counter % frequency) * unit / frequency;
}

pub fn after(duration: Timespec64) Deadline {
    return monotonic() +| duration.units();
}

/// `t` is a time of `CLOCK_REALTIME`.
pub fn until(t: Timespec64) Deadline {
    return monotonic() +| (t.units() -| realtime());
}

/// The argument for a function of Windows that waits, rounded up.
pub fn millisecondsLeft(deadline: Deadline) u32 {
    const end = deadline orelse return win.INFINITE;
    const left = (end -| monotonic() +| 9_999) / 10_000;
    return @intCast(@min(left, win.INFINITE - 1));
}

// ----------------------------------------------------------------------------------- Clocks

const PreciseTime = *const fn (*win.FileTime) callconv(.winapi) void;

/// Windows 8 has a function for the time that is better than one tick. 0: not looked for yet.
var precise_time: usize = 0;

fn preciseTime() PreciseTime {
    const known = @atomicLoad(usize, &precise_time, .monotonic);
    if (known != 0) return @ptrFromInt(known);
    const found: PreciseTime = if (core.optional("GetSystemTimePreciseAsFileTime")) |f| @ptrCast(@alignCast(f)) else &win.GetSystemTimeAsFileTime;
    @atomicStore(usize, &precise_time, @intFromPtr(found), .monotonic);
    return found;
}

/// In units of 100 ns since 1970.
fn realtime() u64 {
    var t: win.FileTime = .{};
    preciseTime()(&t);
    return t.units() -| epoch;
}

const CLOCK_REALTIME = 0;
const CLOCK_MONOTONIC = 1;
const CLOCK_PROCESS_CPUTIME_ID = 2;
const CLOCK_THREAD_CPUTIME_ID = 3;
const CLOCK_REALTIME_COARSE = 4;

fn clock_getres64(clock: c_int, res: *Timespec64) callconv(.c) c_int {
    const coarse = switch (clock) {
        CLOCK_REALTIME => preciseTime() == &win.GetSystemTimeAsFileTime,
        CLOCK_MONOTONIC => false,
        CLOCK_PROCESS_CPUTIME_ID, CLOCK_THREAD_CPUTIME_ID, CLOCK_REALTIME_COARSE => true,
        else => return fail(.INVAL),
    };
    if (coarse) {
        var adjustment: u32 = 0;
        var increment: u32 = 0;
        var disabled: c_int = 0;
        _ = win.GetSystemTimeAdjustment(&adjustment, &increment, &disabled);
        res.* = .{ .nsec = @bitCast(increment *% 100) };
        return 0;
    }
    var frequency: i64 = undefined;
    if (win.QueryPerformanceFrequency(&frequency) == 0) return fail(.INVAL);
    res.* = .{ .nsec = @intCast(@max(1, @divTrunc(ns_per_s + (frequency >> 1), frequency))) };
    return 0;
}

fn clock_gettime64(clock: c_int, tp: *Timespec64) callconv(.c) c_int {
    switch (clock) {
        CLOCK_REALTIME => tp.* = .fromUnits(realtime()),
        CLOCK_REALTIME_COARSE => {
            var t: win.FileTime = .{};
            win.GetSystemTimeAsFileTime(&t);
            tp.* = .fromUnits(t.units() -| epoch);
        },
        CLOCK_MONOTONIC => {
            var frequency: i64 = undefined;
            var counter: i64 = undefined;
            if (win.QueryPerformanceFrequency(&frequency) == 0) return fail(.INVAL);
            if (win.QueryPerformanceCounter(&counter) == 0) return fail(.INVAL);
            tp.* = ofCounter(@intCast(counter), @intCast(frequency));
        },
        CLOCK_PROCESS_CPUTIME_ID, CLOCK_THREAD_CPUTIME_ID => {
            var created: win.FileTime = .{};
            var ended: win.FileTime = .{};
            var kernel: win.FileTime = .{};
            var user: win.FileTime = .{};
            const ok = if (clock == CLOCK_PROCESS_CPUTIME_ID)
                win.GetProcessTimes(win.GetCurrentProcess(), &created, &ended, &kernel, &user)
            else
                win.GetThreadTimes(win.GetCurrentThread(), &created, &ended, &kernel, &user);
            if (ok == 0) return fail(.INVAL);
            tp.* = .fromUnits(kernel.units() + user.units());
        },
        else => return fail(.INVAL),
    }
    return 0;
}

/// Rounded to the nearest nanosecond.
fn ofCounter(counter: u64, frequency: u64) Timespec64 {
    const nsec = ((counter % frequency) * ns_per_s + (frequency >> 1)) / frequency;
    return .{
        .sec = @intCast(counter / frequency + nsec / ns_per_s),
        .nsec = @intCast(nsec % ns_per_s),
    };
}

fn clock_settime64(clock: c_int, tp: *const Timespec64) callconv(.c) c_int {
    if (clock != CLOCK_REALTIME) return fail(.INVAL);
    const t: u64 = @bitCast(tp.sec *% per_second +% @divTrunc(tp.nsec, 100) +% epoch);
    const file_time: win.FileTime = .{ .low = @truncate(t), .high = @intCast(t >> 32) };
    var system_time: win.SystemTime = undefined;
    if (win.FileTimeToSystemTime(&file_time, &system_time) == 0) return fail(.INVAL);
    if (win.SetSystemTime(&system_time) == 0) return fail(.PERM);
    return 0;
}

fn clock_getres32(clock: c_int, res: *Timespec32) callconv(.c) c_int {
    var t: Timespec64 = .{};
    if (clock_getres64(clock, &t) != 0) return -1;
    res.* = t.narrow();
    return 0;
}

fn clock_gettime32(clock: c_int, tp: *Timespec32) callconv(.c) c_int {
    var t: Timespec64 = .{};
    if (clock_gettime64(clock, &t) != 0) return -1;
    if (t.sec > std.math.maxInt(i32)) return fail(.OVERFLOW);
    tp.* = t.narrow();
    return 0;
}

fn clock_settime32(clock: c_int, tp: *const Timespec32) callconv(.c) c_int {
    return clock_settime64(clock, &tp.wide());
}

// --------------------------------------------------------------------------------- Sleeping

/// Whole milliseconds, rounded down: less than one does not sleep at all. A cancellation point
/// otherwise. Nothing interrupts it, so the time that remains is never stored.
fn nanosleep64(request: *const Timespec64, remain: ?*Timespec64) callconv(.c) c_int {
    _ = remain;
    if (request.sec < 0 or request.nsec < 0 or request.nsec >= ns_per_s) return fail(.INVAL);
    const whole: Timespec64 = .{ .sec = request.sec, .nsec = @divTrunc(request.nsec, 1_000_000) * 1_000_000 };
    if (whole.sec != 0 or whole.nsec != 0) pause(whole);
    return 0;
}

fn nanosleep32(request: *const Timespec32, remain: ?*Timespec32) callconv(.c) c_int {
    if (nanosleep64(&request.wide(), null) != 0) return -1;
    if (remain) |r| r.* = .{};
    return 0;
}

/// With any `flags`, `request` is a point in time.
fn clock_nanosleep64(clock: c_int, flags: c_int, request: *const Timespec64, remain: ?*Timespec64) callconv(.c) c_int {
    if (clock != CLOCK_REALTIME) return fail(.INVAL);
    if (flags == 0) return nanosleep64(request, remain);
    const now: Timespec64 = .fromUnits(realtime());
    var left: Timespec64 = .{ .sec = request.sec -| now.sec, .nsec = request.nsec -% now.nsec };
    if (left.nsec < 0) {
        left.nsec +%= ns_per_s;
        left.sec -|= 1;
    }
    return nanosleep64(&left, remain);
}

fn clock_nanosleep32(clock: c_int, flags: c_int, request: *const Timespec32, remain: ?*Timespec32) callconv(.c) c_int {
    if (clock_nanosleep64(clock, flags, &request.wide(), null) != 0) return -1;
    if (remain) |r| r.* = .{};
    return 0;
}

fn pthread_delay64_np(interval: ?*const Timespec64) callconv(.c) c_int {
    pause(if (interval) |i| i.* else .{});
    return 0;
}

fn pthread_delay32_np(interval: ?*const Timespec32) callconv(.c) c_int {
    pause(if (interval) |i| i.wide() else .{});
    return 0;
}

/// A cancellation point. Without a duration, other threads may run.
fn pause(duration: Timespec64) void {
    const end = after(duration);
    const self = core.current() orelse {
        while (true) {
            const ms = millisecondsLeft(end);
            win.Sleep(ms);
            if (ms == 0) return;
        }
    };
    self.testCancel();
    if (duration.units() == 0) win.Sleep(0) else _ = self.wait(null, end, true);
    self.testCancel();
}

test "times" {
    const expectEqual = std.testing.expectEqual;
    try expectEqual(@as(u64, 15_000_001), (Timespec64{ .sec = 1, .nsec = 500_000_001 }).units());
    try expectEqual(@as(u64, 0), (Timespec64{ .sec = -1, .nsec = 5 }).units());
    try expectEqual(@as(u64, std.math.maxInt(u64)), (Timespec64{ .sec = std.math.maxInt(i64) }).units());
    try expectEqual(Timespec64{ .sec = 2, .nsec = 300 }, Timespec64.fromUnits(20_000_003));
    try expectEqual(Timespec64{ .sec = -3, .nsec = 7 }, (Timespec32{ .sec = -3, .nsec = 7 }).wide());
    // 2.5 s at 3 MHz, and a fraction that rounds up to the next second.
    try expectEqual(@as(u64, 25_000_000), scale(7_500_000, 3_000_000, per_second));
    try expectEqual(Timespec64{ .sec = 2, .nsec = 500_000_000 }, ofCounter(7_500_000, 3_000_000));
    try expectEqual(Timespec64{ .sec = 2, .nsec = 0 }, ofCounter(2 * 4_000_000_000 - 1, 4_000_000_000));
}
