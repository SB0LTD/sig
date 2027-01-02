//! musl's `sched` folder: on which processors threads run, and when.

const builtin = @import("builtin");
const std = @import("std");

const symbol = @import("../c.sig").symbol;

const internal = @import("internal.sig");
const sys = @import("sys/call.sig");
const call = sys.call;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&sched_setaffinity, "sched_setaffinity");
        symbol(&sched_getaffinity, "sched_getaffinity");
        symbol(&pthread_setaffinity_np, "pthread_setaffinity_np");
        symbol(&pthread_getaffinity_np, "pthread_getaffinity_np");
        symbol(&__sched_cpucount, "__sched_cpucount");
        symbol(&sched_getcpu, "sched_getcpu");

        symbol(&sched_getparam, "sched_getparam");
        symbol(&sched_setparam, "sched_setparam");
        symbol(&sched_getscheduler, "sched_getscheduler");
        symbol(&sched_setscheduler, "sched_setscheduler");
        symbol(&sched_get_priority_max, "sched_get_priority_max");
        symbol(&sched_get_priority_min, "sched_get_priority_min");
        symbol(&sched_rr_get_interval, sys.timeName("sched_rr_get_interval", "__sched_rr_get_interval_time64"));
        symbol(&sched_yield, "sched_yield");
    }
}

fn sched_setaffinity(tid: c_int, size: usize, set: [*]const u8) callconv(.c) c_int {
    return sys.int(call(.sched_setaffinity, .{ tid, size, set }));
}

fn pthread_setaffinity_np(thread: internal.pthread_t, size: usize, set: [*]const u8) callconv(.c) c_int {
    return @intCast(-call(.sched_setaffinity, .{ thread.tid, size, set }));
}

/// The system fills in as much as it knows processors.
fn getAffinity(tid: c_int, set: []u8) isize {
    const r = call(.sched_getaffinity, .{ tid, set.len, set.ptr });
    if (r < 0) return r;
    const known: usize = @intCast(r);
    if (known < set.len) @memset(set[known..], 0);
    return 0;
}

fn sched_getaffinity(tid: c_int, size: usize, set: [*]u8) callconv(.c) c_int {
    return sys.int(getAffinity(tid, set[0..size]));
}

fn pthread_getaffinity_np(thread: internal.pthread_t, size: usize, set: [*]u8) callconv(.c) c_int {
    return @intCast(-getAffinity(thread.tid, set[0..size]));
}

fn __sched_cpucount(size: usize, set: [*]const u8) callconv(.c) c_int {
    var n: c_int = 0;
    for (set[0..size]) |bits| n += @popCount(bits);
    return n;
}

const GetCpu = *const fn (*c_uint, ?*c_uint, ?*anyopaque) callconv(.c) c_long;

/// The function that the system maps into the process, after the first call. Null: there is none.
var vdso_getcpu: ?GetCpu = &findGetCpu;

fn findGetCpu(cpu: *c_uint, node: ?*c_uint, unused: ?*anyopaque) callconv(.c) c_long {
    const f: ?GetCpu = @ptrCast(@alignCast(internal.__vdsosym("LINUX_2.6", "__vdso_getcpu")));
    @atomicStore(?GetCpu, &vdso_getcpu, f, .release);
    return if (f) |found| found(cpu, node, unused) else @intCast(sys.neg(.NOSYS));
}

fn sched_getcpu() callconv(.c) c_int {
    var cpu: c_uint = undefined;
    if (builtin.cpu.arch == .x86_64 and !sys.is_x32) {
        if (@atomicLoad(?GetCpu, &vdso_getcpu, .acquire)) |f| {
            const r = f(&cpu, null, null);
            if (r == 0) return @intCast(cpu);
            if (r != sys.neg(.NOSYS)) return sys.int(@intCast(r));
        }
    }
    const r = call(.getcpu, .{ &cpu, null, null });
    return if (r == 0) @intCast(cpu) else sys.int(r);
}

// The system's calls are about a thread, POSIX's functions about a process: there is no right
// answer. `pthread_setschedparam` is for threads.

fn sched_getparam(_: c_int, _: *anyopaque) callconv(.c) c_int {
    return sys.fail(.NOSYS);
}

fn sched_setparam(_: c_int, _: *const anyopaque) callconv(.c) c_int {
    return sys.fail(.NOSYS);
}

fn sched_getscheduler(_: c_int) callconv(.c) c_int {
    return sys.fail(.NOSYS);
}

fn sched_setscheduler(_: c_int, _: c_int, _: *const anyopaque) callconv(.c) c_int {
    return sys.fail(.NOSYS);
}

fn sched_get_priority_max(policy: c_int) callconv(.c) c_int {
    return sys.int(call(.sched_get_priority_max, .{policy}));
}

fn sched_get_priority_min(policy: c_int) callconv(.c) c_int {
    return sys.int(call(.sched_get_priority_min, .{policy}));
}

fn sched_rr_get_interval(pid: c_int, time: *sys.Timespec) callconv(.c) c_int {
    const numbers = sys.Timed("sched_rr_get_interval", "sched_rr_get_interval_time64");
    // An interval always fits into 32 bits.
    if (comptime numbers.old) |old| {
        var k: [2]c_long = undefined;
        const r = call(old, .{ pid, &k });
        if (r == 0) time.* = .{ .sec = k[0], .nsec = k[1] };
        return sys.int(r);
    }
    return sys.int(call(numbers.new, .{ pid, time }));
}

fn sched_yield() callconv(.c) c_int {
    return sys.int(call(.sched_yield, .{}));
}

test __sched_cpucount {
    try std.testing.expectEqual(0, __sched_cpucount(0, &.{0xff}));
    try std.testing.expectEqual(13, __sched_cpucount(3, &.{ 0xff, 0x80, 0x0f, 0xff }));
}
