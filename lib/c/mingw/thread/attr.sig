//! Attributes, priorities, and what else has no state to speak of in winpthreads (sched.c, parts
//! of thread.c, mutex.c, cond.c, rwlock.c and barrier.c).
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
        symbol(&pthread_attr_init, "pthread_attr_init");
        symbol(&pthread_attr_destroy, "pthread_attr_destroy");
        symbol(&_pthread_get_state, "_pthread_get_state");
        symbol(&_pthread_set_state, "_pthread_set_state");
        symbol(&pthread_attr_setdetachstate, "pthread_attr_setdetachstate");
        symbol(&pthread_attr_getdetachstate, "pthread_attr_getdetachstate");
        symbol(&pthread_attr_setinheritsched, "pthread_attr_setinheritsched");
        symbol(&pthread_attr_getinheritsched, "pthread_attr_getinheritsched");
        symbol(&pthread_attr_setscope, "pthread_attr_setscope");
        symbol(&pthread_attr_getscope, "pthread_attr_getscope");
        symbol(&pthread_attr_setstack, "pthread_attr_setstack");
        symbol(&pthread_attr_getstack, "pthread_attr_getstack");
        symbol(&pthread_attr_setstackaddr, "pthread_attr_setstackaddr");
        symbol(&pthread_attr_getstackaddr, "pthread_attr_getstackaddr");
        symbol(&pthread_attr_setstacksize, "pthread_attr_setstacksize");
        symbol(&pthread_attr_getstacksize, "pthread_attr_getstacksize");
        symbol(&pthread_attr_setschedparam, "pthread_attr_setschedparam");
        symbol(&pthread_attr_getschedparam, "pthread_attr_getschedparam");
        symbol(&pthread_attr_setschedpolicy, "pthread_attr_setschedpolicy");
        symbol(&pthread_attr_getschedpolicy, "pthread_attr_getschedpolicy");

        symbol(&pthread_getschedparam, "pthread_getschedparam");
        symbol(&pthread_setschedparam, "pthread_setschedparam");
        symbol(&sched_get_priority_min, "sched_get_priority_min");
        symbol(&sched_get_priority_max, "sched_get_priority_max");
        symbol(&sched_getscheduler, "sched_getscheduler");
        symbol(&sched_setscheduler, "sched_setscheduler");
        symbol(&sched_yield, "sched_yield");

        symbol(&pthread_num_processors_np, "pthread_num_processors_np");
        symbol(&pthread_set_num_processors_np, "pthread_set_num_processors_np");
        symbol(&pthread_get_concurrency, "pthread_get_concurrency");
        symbol(&pthread_set_concurrency, "pthread_set_concurrency");
        symbol(&pthread_getconcurrency, "pthread_getconcurrency");
        symbol(&pthread_setconcurrency, "pthread_setconcurrency");
        symbol(&pthread_timechange_handler_np, "pthread_timechange_handler_np");

        symbol(&pthread_mutexattr_init, "pthread_mutexattr_init");
        symbol(&pthread_mutexattr_destroy, "pthread_mutexattr_destroy");
        symbol(&pthread_mutexattr_gettype, "pthread_mutexattr_gettype");
        symbol(&pthread_mutexattr_settype, "pthread_mutexattr_settype");
        symbol(&pthread_mutexattr_getpshared, "pthread_mutexattr_getpshared");
        symbol(&pthread_mutexattr_setpshared, "pthread_mutexattr_setpshared");
        symbol(&pthread_mutexattr_getprotocol, "pthread_mutexattr_getprotocol");
        symbol(&pthread_mutexattr_setprotocol, "pthread_mutexattr_setprotocol");
        symbol(&pthread_mutexattr_getprioceiling, "pthread_mutexattr_getprioceiling");
        symbol(&pthread_mutexattr_setprioceiling, "pthread_mutexattr_setprioceiling");

        symbol(&intattr_init, "pthread_condattr_init");
        symbol(&pthread_condattr_destroy, "pthread_condattr_destroy");
        symbol(&intattr_getpshared, "pthread_condattr_getpshared");
        symbol(&pthread_condattr_setpshared, "pthread_condattr_setpshared");
        symbol(&pthread_condattr_getclock, "pthread_condattr_getclock");
        symbol(&pthread_condattr_setclock, "pthread_condattr_setclock");

        symbol(&intattr_init, "pthread_rwlockattr_init");
        symbol(&pthread_rwlockattr_destroy, "pthread_rwlockattr_destroy");
        symbol(&intattr_getpshared, "pthread_rwlockattr_getpshared");
        symbol(&pthread_rwlockattr_setpshared, "pthread_rwlockattr_setpshared");

        symbol(&pthread_barrierattr_init, "pthread_barrierattr_init");
        symbol(&pthread_barrierattr_destroy, "pthread_barrierattr_destroy");
        symbol(&pthread_barrierattr_getpshared, "pthread_barrierattr_getpshared");
        symbol(&pthread_barrierattr_setpshared, "pthread_barrierattr_setpshared");
    }
}

// Bits of `Attributes.state`.
pub const CANCEL_ENABLE = 0x01;
pub const CANCEL_ASYNCHRONOUS = 0x02;
pub const CREATE_DETACHED = 0x04;
pub const INHERIT_SCHED = 0x08;
const SCOPE_SYSTEM = 0x10;
pub const DEFAULT = CANCEL_ENABLE;

pub const SCHED_OTHER = 0;
const SCHED_RR = 2;
pub const DESTRUCTOR_ITERATIONS = 256;
pub const KEYS_MAX = 1 << 20;
pub const PROCESS_PRIVATE = 0;
pub const PROCESS_SHARED = 1;

pub const Attributes = extern struct {
    state: c_uint = DEFAULT,
    /// Its upper end.
    stack: usize = 0,
    stack_size: usize = 0,
    priority: c_int = 0,
};

// --------------------------------------------------------------------------- Of a new thread

fn pthread_attr_init(a: *Attributes) callconv(.c) c_int {
    a.* = .{};
    return 0;
}

fn pthread_attr_destroy(a: *Attributes) callconv(.c) c_int {
    a.* = .{ .state = 0 };
    return 0;
}

fn _pthread_get_state(a: *const Attributes, flag: c_uint) callconv(.c) c_uint {
    return a.state & flag;
}

fn _pthread_set_state(a: *Attributes, flag: c_uint, value: c_uint) callconv(.c) c_int {
    if (~flag & value != 0) return no(.INVAL);
    a.state = (a.state & ~flag) | value;
    return 0;
}

fn setFlag(a: *Attributes, flag: c_uint, value: c_int) c_int {
    return _pthread_set_state(a, flag, @bitCast(value));
}

fn pthread_attr_setdetachstate(a: *Attributes, value: c_int) callconv(.c) c_int {
    return setFlag(a, CREATE_DETACHED, value);
}
fn pthread_attr_getdetachstate(a: *const Attributes, value: *c_int) callconv(.c) c_int {
    value.* = @intCast(a.state & CREATE_DETACHED);
    return 0;
}

fn pthread_attr_setinheritsched(a: ?*Attributes, value: c_int) callconv(.c) c_int {
    return setFlag(a orelse return no(.INVAL), INHERIT_SCHED, value);
}
fn pthread_attr_getinheritsched(a: *const Attributes, value: *c_int) callconv(.c) c_int {
    value.* = @intCast(a.state & INHERIT_SCHED);
    return 0;
}

fn pthread_attr_setscope(a: *Attributes, value: c_int) callconv(.c) c_int {
    return setFlag(a, SCOPE_SYSTEM, value);
}
fn pthread_attr_getscope(a: *const Attributes, value: *c_int) callconv(.c) c_int {
    value.* = @intCast(a.state & SCOPE_SYSTEM);
    return 0;
}

/// Only remembered. Windows chooses where the stack is.
fn pthread_attr_setstack(a: *Attributes, stack: usize, size: usize) callconv(.c) c_int {
    a.stack_size = size;
    a.stack = stack +% size;
    return 0;
}
fn pthread_attr_getstack(a: *const Attributes, stack: *usize, size: *usize) callconv(.c) c_int {
    stack.* = a.stack -% a.stack_size;
    size.* = a.stack_size;
    return 0;
}

fn pthread_attr_setstackaddr(a: *Attributes, stack: usize) callconv(.c) c_int {
    a.stack = stack;
    return 0;
}
fn pthread_attr_getstackaddr(a: *const Attributes, stack: *usize) callconv(.c) c_int {
    stack.* = a.stack;
    return 0;
}

fn pthread_attr_setstacksize(a: *Attributes, size: usize) callconv(.c) c_int {
    a.stack_size = size;
    return 0;
}
fn pthread_attr_getstacksize(a: *const Attributes, size: *usize) callconv(.c) c_int {
    size.* = a.stack_size;
    return 0;
}

/// `param` is a `struct sched_param`, which has nothing but the priority.
fn pthread_attr_setschedparam(a: ?*Attributes, param: ?*const c_int) callconv(.c) c_int {
    const attributes = a orelse return no(.INVAL);
    attributes.priority = (param orelse return no(.INVAL)).*;
    return 0;
}
fn pthread_attr_getschedparam(a: ?*const Attributes, param: ?*c_int) callconv(.c) c_int {
    const attributes = a orelse return no(.INVAL);
    (param orelse return no(.INVAL)).* = attributes.priority;
    return 0;
}

fn isPolicy(policy: c_int) bool {
    return policy >= SCHED_OTHER and policy <= SCHED_RR;
}

fn pthread_attr_setschedpolicy(a: ?*Attributes, policy: c_int) callconv(.c) c_int {
    if (a == null or !isPolicy(policy)) return no(.INVAL);
    return if (policy == SCHED_OTHER) 0 else no(.NOTSUP);
}
fn pthread_attr_getschedpolicy(a: ?*const Attributes, policy: ?*c_int) callconv(.c) c_int {
    if (a == null) return no(.INVAL);
    (policy orelse return no(.INVAL)).* = SCHED_OTHER;
    return 0;
}

// --------------------------------------------------------------------------------- Priorities

const PRIORITY_IDLE = -15;
const PRIORITY_LOWEST = -2;
const PRIORITY_HIGHEST = 2;
const PRIORITY_TIME_CRITICAL = 15;

/// Windows has seven: -15, -2 to 2, and 15.
pub fn windowsPriority(priority: c_int) c_int {
    if (priority <= PRIORITY_IDLE) return PRIORITY_IDLE;
    if (priority >= PRIORITY_TIME_CRITICAL) return PRIORITY_TIME_CRITICAL;
    return @min(@max(priority, PRIORITY_LOWEST), PRIORITY_HIGHEST);
}

fn sched_get_priority_min(policy: c_int) callconv(.c) c_int {
    return if (isPolicy(policy)) PRIORITY_IDLE else fail(.INVAL);
}

fn sched_get_priority_max(policy: c_int) callconv(.c) c_int {
    return if (isPolicy(policy)) PRIORITY_TIME_CRITICAL else fail(.INVAL);
}

fn pthread_getschedparam(thread: core.pthread_t, policy: ?*c_int, param: ?*c_int) callconv(.c) c_int {
    const registry = core.registry;
    registry.lock.acquireShared();
    defer registry.lock.releaseShared();
    const t = registry.find(thread) orelse return no(.SRCH);
    const policy_out = policy orelse return no(.INVAL);
    const param_out = param orelse return no(.INVAL);
    policy_out.* = t.policy;
    param_out.* = t.priority;
    return 0;
}

fn pthread_setschedparam(thread: core.pthread_t, policy: c_int, param: ?*const c_int) callconv(.c) c_int {
    const registry = core.registry;
    registry.lock.acquire();
    defer registry.lock.release();
    const t = registry.find(thread) orelse return no(.SRCH);
    if (!isPolicy(policy)) return no(.INVAL);
    const priority = (param orelse return no(.INVAL)).*;
    if (policy != SCHED_OTHER) return no(.NOTSUP);
    if (priority < PRIORITY_IDLE or priority > PRIORITY_TIME_CRITICAL) return no(.INVAL);
    if (win.SetThreadPriority(t.handle, windowsPriority(priority)) == 0) return no(.INVAL);
    t.policy = policy;
    t.priority = priority;
    return 0;
}

/// Returns 0, or -1 if there is no such process or no `access` to it. `pid_t` has 64 bits for 64-bit programs.
fn checkProcess(pid: isize, access: u32) c_int {
    const number: u32 = @truncate(@as(usize, @bitCast(pid)));
    if (pid == 0 or number == win.GetCurrentProcessId()) return 0;
    const process = win.OpenProcess(access, 0, number) orelse
        return fail(if (win.GetLastError() == win.ERROR_ACCESS_DENIED) .PERM else .SRCH);
    _ = win.CloseHandle(process);
    return 0;
}

fn sched_getscheduler(pid: isize) callconv(.c) c_int {
    const PROCESS_QUERY_INFORMATION = 0x400;
    return if (checkProcess(pid, PROCESS_QUERY_INFORMATION) == 0) SCHED_OTHER else -1;
}

fn sched_setscheduler(pid: isize, policy: c_int, param: ?*const c_int) callconv(.c) c_int {
    if (param == null) return fail(.INVAL);
    const PROCESS_SET_INFORMATION = 0x200;
    if (checkProcess(pid, PROCESS_SET_INFORMATION) != 0) return -1;
    return if (policy == SCHED_OTHER) SCHED_OTHER else fail(.NOSYS);
}

fn sched_yield() callconv(.c) c_int {
    win.Sleep(0);
    return 0;
}

// --------------------------------------------------------------------------------- Processors

fn affinity() usize {
    var process: usize = 0;
    var system: usize = 0;
    return if (win.GetProcessAffinityMask(win.GetCurrentProcess(), &process, &system) != 0) process else 0;
}

fn pthread_num_processors_np() callconv(.c) c_int {
    return @max(1, @popCount(affinity()));
}

/// Returns how many it uses now.
fn pthread_set_num_processors_np(wanted: c_int) callconv(.c) c_int {
    const r = lowest(affinity(), if (wanted == 0) 1 else wanted);
    if (r != 0) _ = win.SetProcessAffinityMask(win.GetCurrentProcess(), r);
    return @popCount(r);
}

/// The first `n` bits that are set in `mask`.
fn lowest(mask: usize, n: c_int) usize {
    var rest = mask;
    var i: c_int = 0;
    while (i < n and rest != 0) : (i += 1) rest &= rest - 1;
    return mask & ~rest;
}

/// Two separate numbers without any effect, as in the C.
var concurrency_np: c_int = 0;
var concurrency: c_int = 0;

fn pthread_get_concurrency(value: *c_int) callconv(.c) c_int {
    value.* = concurrency_np;
    return 0;
}
fn pthread_set_concurrency(value: c_int) callconv(.c) c_int {
    concurrency_np = value;
    return 0;
}
fn pthread_getconcurrency() callconv(.c) c_int {
    return concurrency;
}
fn pthread_setconcurrency(value: c_int) callconv(.c) c_int {
    concurrency = value;
    return 0;
}

fn pthread_timechange_handler_np(_: ?*anyopaque) callconv(.c) ?*anyopaque {
    return null;
}

// ----------------------------------------------------------------------------------- Mutexes

/// `pthread_mutexattr_t`
pub const MutexAttributes = packed struct(c_uint) {
    kind: u2 = NORMAL,
    shared: bool = false,
    protocol: u2 = 0,
    ceiling: @Int(.unsigned, @bitSizeOf(c_uint) - 5) = 0,

    pub const NORMAL = 0;
    pub const ERRORCHECK = 1;
    pub const RECURSIVE = 2;
};

fn pthread_mutexattr_init(a: *MutexAttributes) callconv(.c) c_int {
    a.* = .{};
    return 0;
}

fn pthread_mutexattr_destroy(a: ?*MutexAttributes) callconv(.c) c_int {
    return if (a == null) no(.INVAL) else 0;
}

fn pthread_mutexattr_gettype(a: ?*const MutexAttributes, kind: ?*c_int) callconv(.c) c_int {
    const attributes = a orelse return no(.INVAL);
    (kind orelse return no(.INVAL)).* = attributes.kind;
    return 0;
}

fn pthread_mutexattr_settype(a: ?*MutexAttributes, kind: c_int) callconv(.c) c_int {
    const attributes = a orelse return no(.INVAL);
    if (kind < MutexAttributes.NORMAL or kind > MutexAttributes.RECURSIVE) return no(.INVAL);
    attributes.kind = @intCast(kind);
    return 0;
}

fn pthread_mutexattr_getpshared(a: ?*const MutexAttributes, value: ?*c_int) callconv(.c) c_int {
    const attributes = a orelse return no(.INVAL);
    (value orelse return no(.INVAL)).* = @intFromBool(attributes.shared);
    return 0;
}

fn pthread_mutexattr_setpshared(a: ?*MutexAttributes, value: c_int) callconv(.c) c_int {
    const attributes = a orelse return no(.INVAL);
    if (value != PROCESS_PRIVATE and value != PROCESS_SHARED) return no(.INVAL);
    attributes.shared = false;
    return if (value == PROCESS_SHARED) no(.NOSYS) else 0;
}

fn pthread_mutexattr_getprotocol(a: *const MutexAttributes, value: *c_int) callconv(.c) c_int {
    value.* = @as(c_int, a.protocol) << 3;
    return 0;
}

/// Like the C, this refuses each single protocol, and accepts only both bits together.
fn pthread_mutexattr_setprotocol(a: *MutexAttributes, value: c_int) callconv(.c) c_int {
    const both = 8 + 16;
    if (value & both != both) return no(.INVAL);
    a.* = @bitCast(@as(c_uint, @bitCast(a.*)) | @as(c_uint, @bitCast(value)));
    return 0;
}

fn pthread_mutexattr_getprioceiling(a: *const MutexAttributes, value: *c_int) callconv(.c) c_int {
    value.* = a.ceiling;
    return 0;
}

fn pthread_mutexattr_setprioceiling(a: *MutexAttributes, value: c_int) callconv(.c) c_int {
    a.ceiling = @truncate(@as(c_uint, @bitCast(value)));
    return 0;
}

// ------------------------------------------------- Conditions and locks for readers and writers

/// `pthread_condattr_t` and `pthread_rwlockattr_t`: only whether other processes may use it.
fn intattr_init(a: ?*c_int) callconv(.c) c_int {
    (a orelse return no(.INVAL)).* = PROCESS_PRIVATE;
    return 0;
}

fn intattr_getpshared(a: ?*const c_int, value: ?*c_int) callconv(.c) c_int {
    const attributes = a orelse return no(.INVAL);
    (value orelse return no(.INVAL)).* = attributes.*;
    return 0;
}

fn pthread_condattr_destroy(a: ?*c_int) callconv(.c) c_int {
    return intattr_init(a);
}

fn pthread_condattr_setpshared(a: ?*c_int, value: c_int) callconv(.c) c_int {
    const attributes = a orelse return no(.INVAL);
    if (value != PROCESS_PRIVATE and value != PROCESS_SHARED) return no(.INVAL);
    attributes.* = PROCESS_PRIVATE;
    return if (value == PROCESS_SHARED) no(.NOSYS) else 0;
}

/// Only CLOCK_REALTIME.
fn pthread_condattr_getclock(a: ?*const c_int, clock: ?*c_int) callconv(.c) c_int {
    if (a == null) return no(.INVAL);
    (clock orelse return no(.INVAL)).* = 0;
    return 0;
}
fn pthread_condattr_setclock(a: ?*c_int, clock: c_int) callconv(.c) c_int {
    return if (a == null or clock != 0) no(.INVAL) else 0;
}

fn pthread_rwlockattr_destroy(a: ?*c_int) callconv(.c) c_int {
    return if (a == null) no(.INVAL) else 0;
}

/// Accepts both, although the lock does not work for other processes.
fn pthread_rwlockattr_setpshared(a: ?*c_int, value: c_int) callconv(.c) c_int {
    const attributes = a orelse return no(.INVAL);
    if (value != PROCESS_PRIVATE and value != PROCESS_SHARED) return no(.INVAL);
    attributes.* = value;
    return 0;
}

// ----------------------------------------------------------------------------------- Barriers

/// `pthread_barrierattr_t` is a pointer to one number.
fn pthread_barrierattr_init(a: *?*c_int) callconv(.c) c_int {
    const number: *c_int = @ptrCast(@alignCast(win.calloc(1, @sizeOf(c_int)) orelse return no(.NOMEM)));
    number.* = PROCESS_PRIVATE;
    a.* = number;
    return 0;
}

fn pthread_barrierattr_destroy(a: ?*?*c_int) callconv(.c) c_int {
    const attributes = a orelse return no(.INVAL);
    const number = attributes.* orelse return no(.INVAL);
    attributes.* = null;
    win.free(number);
    return 0;
}

fn pthread_barrierattr_setpshared(a: ?*?*c_int, value: c_int) callconv(.c) c_int {
    const number = (a orelse return no(.INVAL)).* orelse return no(.INVAL);
    if (value != PROCESS_PRIVATE and value != PROCESS_SHARED) return no(.INVAL);
    number.* = value;
    return 0;
}

fn pthread_barrierattr_getpshared(a: ?*?*c_int, value: ?*c_int) callconv(.c) c_int {
    const number = (a orelse return no(.INVAL)).* orelse return no(.INVAL);
    (value orelse return no(.INVAL)).* = number.*;
    return 0;
}

test "attributes" {
    const expectEqual = std.testing.expectEqual;
    try expectEqual(@sizeOf(c_uint), @sizeOf(MutexAttributes));
    try expectEqual(@as(c_uint, 2 + 8 + 16 + 32 * 5), @as(c_uint, @bitCast(MutexAttributes{ .kind = MutexAttributes.RECURSIVE, .protocol = 3, .ceiling = 5 })));
    for ([_][2]c_int{ .{ -20, -15 }, .{ -15, -15 }, .{ -14, -2 }, .{ -1, -1 }, .{ 0, 0 }, .{ 9, 2 }, .{ 15, 15 }, .{ 99, 15 } }) |case|
        try expectEqual(case[1], windowsPriority(case[0]));
    try expectEqual(@as(usize, 0b10100), lowest(0b1110100, 2));
    try expectEqual(@as(usize, 0b101), lowest(0b101, 7));
    try expectEqual(@as(usize, 0), lowest(0b101, -1));
}
