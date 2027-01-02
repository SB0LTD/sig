//! Attributes: of threads, mutexes, condition variables, barriers and locks for many readers.

const builtin = @import("builtin");
const std = @import("std");

const symbol = @import("../../c.sig").symbol;
const internal = @import("../internal.sig");
const create = @import("create.sig");
const no = internal.no;
const Attr = internal.pthread_attr_t;
const MutexAttr = internal.pthread_mutexattr_t;
const CondAttr = internal.pthread_condattr_t;
const BarrierAttr = internal.pthread_barrierattr_t;
const RwlockAttr = internal.pthread_rwlockattr_t;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&pthread_attr_init, "pthread_attr_init");
        symbol(&nothing, "pthread_attr_destroy");
        symbol(&pthread_attr_getdetachstate, "pthread_attr_getdetachstate");
        symbol(&pthread_attr_setdetachstate, "pthread_attr_setdetachstate");
        symbol(&pthread_attr_getguardsize, "pthread_attr_getguardsize");
        symbol(&pthread_attr_setguardsize, "pthread_attr_setguardsize");
        symbol(&pthread_attr_getinheritsched, "pthread_attr_getinheritsched");
        symbol(&pthread_attr_setinheritsched, "pthread_attr_setinheritsched");
        symbol(&pthread_attr_getschedparam, "pthread_attr_getschedparam");
        symbol(&pthread_attr_setschedparam, "pthread_attr_setschedparam");
        symbol(&pthread_attr_getschedpolicy, "pthread_attr_getschedpolicy");
        symbol(&pthread_attr_setschedpolicy, "pthread_attr_setschedpolicy");
        symbol(&pthread_attr_getscope, "pthread_attr_getscope");
        symbol(&pthread_attr_setscope, "pthread_attr_setscope");
        symbol(&pthread_attr_getstack, "pthread_attr_getstack");
        symbol(&pthread_attr_setstack, "pthread_attr_setstack");
        symbol(&pthread_attr_getstacksize, "pthread_attr_getstacksize");
        symbol(&pthread_attr_setstacksize, "pthread_attr_setstacksize");
        symbol(&pthread_getattr_np, "pthread_getattr_np");
        symbol(&pthread_getattr_default_np, "pthread_getattr_default_np");
        symbol(&pthread_setattr_default_np, "pthread_setattr_default_np");

        // These have one number, or two for the last.
        symbol(&initWord, "pthread_mutexattr_init");
        symbol(&initWord, "pthread_condattr_init");
        symbol(&initWord, "pthread_barrierattr_init");
        symbol(&pthread_rwlockattr_init, "pthread_rwlockattr_init");
        symbol(&nothing, "pthread_mutexattr_destroy");
        symbol(&nothing, "pthread_condattr_destroy");
        symbol(&nothing, "pthread_barrierattr_destroy");
        symbol(&nothing, "pthread_rwlockattr_destroy");

        symbol(&pthread_mutexattr_gettype, "pthread_mutexattr_gettype");
        symbol(&pthread_mutexattr_settype, "pthread_mutexattr_settype");
        symbol(&pthread_mutexattr_getrobust, "pthread_mutexattr_getrobust");
        symbol(&pthread_mutexattr_setrobust, "pthread_mutexattr_setrobust");
        symbol(&pthread_mutexattr_getprotocol, "pthread_mutexattr_getprotocol");
        symbol(&pthread_mutexattr_setprotocol, "pthread_mutexattr_setprotocol");
        symbol(&pthread_mutexattr_getpshared, "pthread_mutexattr_getpshared");
        symbol(&pthread_mutexattr_setpshared, "pthread_mutexattr_setpshared");
        symbol(&pthread_condattr_getclock, "pthread_condattr_getclock");
        symbol(&pthread_condattr_setclock, "pthread_condattr_setclock");
        symbol(&pthread_condattr_getpshared, "pthread_condattr_getpshared");
        symbol(&pthread_condattr_setpshared, "pthread_condattr_setpshared");
        symbol(&pthread_barrierattr_getpshared, "pthread_barrierattr_getpshared");
        symbol(&pthread_barrierattr_setpshared, "pthread_barrierattr_setpshared");
        symbol(&pthread_rwlockattr_getpshared, "pthread_rwlockattr_getpshared");
        symbol(&pthread_rwlockattr_setpshared, "pthread_rwlockattr_setpshared");
    }
}

fn nothing(_: *anyopaque) callconv(.c) c_int {
    return 0;
}
fn initWord(a: *c_uint) callconv(.c) c_int {
    a.* = 0;
    return 0;
}
inline fn notBit(v: c_int) bool {
    return v != 0 and v != 1;
}

// --------------------------------------------------------------------------------- Threads

const PTHREAD_STACK_MIN = 2048;

pub fn pthread_attr_init(a: *Attr) callconv(.c) c_int {
    return pthread_getattr_default_np(a);
}
fn pthread_attr_getdetachstate(a: *Attr, state: *c_int) callconv(.c) c_int {
    state.* = a._a_detach().*;
    return 0;
}
fn pthread_attr_setdetachstate(a: *Attr, state: c_int) callconv(.c) c_int {
    if (notBit(state)) return no(.INVAL);
    a._a_detach().* = state;
    return 0;
}
fn pthread_attr_getguardsize(a: *Attr, size: *usize) callconv(.c) c_int {
    size.* = a._a_guardsize().*;
    return 0;
}
fn pthread_attr_setguardsize(a: *Attr, size: usize) callconv(.c) c_int {
    if (size > std.math.maxInt(usize) / 8) return no(.INVAL);
    a._a_guardsize().* = size;
    return 0;
}
fn pthread_attr_getinheritsched(a: *Attr, inherit: *c_int) callconv(.c) c_int {
    inherit.* = a._a_sched().*;
    return 0;
}
fn pthread_attr_setinheritsched(a: *Attr, inherit: c_int) callconv(.c) c_int {
    if (notBit(inherit)) return no(.INVAL);
    a._a_sched().* = inherit;
    return 0;
}
/// The first number of `struct sched_param` is the priority.
fn pthread_attr_getschedparam(a: *Attr, priority: *c_int) callconv(.c) c_int {
    priority.* = a._a_prio().*;
    return 0;
}
fn pthread_attr_setschedparam(a: *Attr, priority: *const c_int) callconv(.c) c_int {
    a._a_prio().* = priority.*;
    return 0;
}
fn pthread_attr_getschedpolicy(a: *Attr, policy: *c_int) callconv(.c) c_int {
    policy.* = a._a_policy().*;
    return 0;
}
fn pthread_attr_setschedpolicy(a: *Attr, policy: c_int) callconv(.c) c_int {
    a._a_policy().* = policy;
    return 0;
}
fn pthread_attr_getscope(_: *Attr, scope: *c_int) callconv(.c) c_int {
    scope.* = 0; // PTHREAD_SCOPE_SYSTEM
    return 0;
}
fn pthread_attr_setscope(_: *Attr, scope: c_int) callconv(.c) c_int {
    return switch (scope) {
        0 => 0,
        1 => no(.OPNOTSUPP), // PTHREAD_SCOPE_PROCESS
        else => no(.INVAL),
    };
}
fn pthread_attr_getstack(a: *Attr, addr: *?*anyopaque, size: *usize) callconv(.c) c_int {
    if (a._a_stackaddr().* == 0) return no(.INVAL);
    size.* = a._a_stacksize().*;
    addr.* = @ptrFromInt(a._a_stackaddr().* -% size.*);
    return 0;
}
fn badStackSize(size: usize) bool {
    return size -% PTHREAD_STACK_MIN > std.math.maxInt(usize) / 4;
}
fn pthread_attr_setstack(a: *Attr, addr: ?*anyopaque, size: usize) callconv(.c) c_int {
    if (badStackSize(size)) return no(.INVAL);
    a._a_stackaddr().* = @intFromPtr(addr) +% size;
    a._a_stacksize().* = size;
    return 0;
}
fn pthread_attr_getstacksize(a: *Attr, size: *usize) callconv(.c) c_int {
    size.* = a._a_stacksize().*;
    return 0;
}
fn pthread_attr_setstacksize(a: *Attr, size: usize) callconv(.c) c_int {
    if (badStackSize(size)) return no(.INVAL);
    a._a_stackaddr().* = 0;
    a._a_stacksize().* = size;
    return 0;
}

/// What a running thread has.
fn pthread_getattr_np(t: internal.pthread_t, a: *Attr) callconv(.c) c_int {
    a.* = std.mem.zeroes(Attr);
    a._a_detach().* = @intFromBool(internal.a_load(&t.detach_state) >= internal.DT_DETACHED);
    a._a_guardsize().* = t.guard_size;
    if (t.stack) |stack| {
        a._a_stackaddr().* = @intFromPtr(stack);
        a._a_stacksize().* = t.stack_size;
    } else {
        // The first thread: from the page behind what the kernel put there, downwards as far as
        // there is memory. To make a page there longer fails with ENOMEM if there is one.
        const page = internal.__libc.page_size;
        const auxv = @intFromPtr(internal.__libc.auxv);
        const top = auxv +% ((0 -% auxv) & (page - 1));
        var size = page;
        while (internal.__syscall(.mremap, .{ top - size - page, page, 2 * page, 0 }) == internal.neg(.NOMEM)) size += page;
        a._a_stackaddr().* = top;
        a._a_stacksize().* = size;
    }
    return 0;
}

fn pthread_getattr_default_np(a: *Attr) callconv(.c) c_int {
    create.__acquire_ptc();
    a.* = std.mem.zeroes(Attr);
    a._a_stacksize().* = create.__default_stacksize;
    a._a_guardsize().* = create.__default_guardsize;
    create.__release_ptc();
    return 0;
}
/// Only grows them. Nothing else may be set.
fn pthread_setattr_default_np(a: *const Attr) callconv(.c) c_int {
    var rest = a.*;
    const stack: c_uint = @intCast(@min(rest._a_stacksize().*, internal.DEFAULT_STACK_MAX));
    const guard: c_uint = @intCast(@min(rest._a_guardsize().*, internal.DEFAULT_GUARD_MAX));
    rest._a_stacksize().* = 0;
    rest._a_guardsize().* = 0;
    for (rest.__u.__i) |x| if (x != 0) return no(.INVAL);

    create.__inhibit_ptc();
    create.__default_stacksize = @max(create.__default_stacksize, stack);
    create.__default_guardsize = @max(create.__default_guardsize, guard);
    create.__release_ptc();
    return 0;
}

// --------------------------------------------------------------------------------- Mutexes

fn pthread_mutexattr_gettype(a: *const MutexAttr, kind: *c_int) callconv(.c) c_int {
    kind.* = @intCast(a.__attr & 3);
    return 0;
}
fn pthread_mutexattr_settype(a: *MutexAttr, kind: c_int) callconv(.c) c_int {
    if (kind < 0 or kind > 2) return no(.INVAL);
    a.__attr = (a.__attr & ~@as(c_uint, 3)) | @as(c_uint, @intCast(kind));
    return 0;
}
fn pthread_mutexattr_getrobust(a: *const MutexAttr, robust: *c_int) callconv(.c) c_int {
    robust.* = @intFromBool(a.__attr & 4 != 0);
    return 0;
}

/// What the kernel says about these two: -1 not asked yet, 0 or an error.
var check_robust: c_int = -1;
var check_pi: c_int = -1;

fn pthread_mutexattr_setrobust(a: *MutexAttr, robust: c_int) callconv(.c) c_int {
    if (notBit(robust)) return no(.INVAL);
    if (robust == 0) {
        a.__attr &= ~@as(c_uint, 4);
        return 0;
    }
    var r = internal.a_load(&check_robust);
    if (r < 0) {
        var p: ?*anyopaque = undefined;
        var l: usize = undefined;
        r = @intCast(-internal.__syscall(.get_robust_list, .{ 0, &p, &l }));
        internal.a_store(&check_robust, r);
    }
    if (r == 0) a.__attr |= 4;
    return r;
}
fn pthread_mutexattr_getprotocol(a: *const MutexAttr, protocol: *c_int) callconv(.c) c_int {
    protocol.* = @intFromBool(a.__attr & 8 != 0);
    return 0;
}
fn pthread_mutexattr_setprotocol(a: *MutexAttr, protocol: c_int) callconv(.c) c_int {
    switch (protocol) {
        0 => { // PTHREAD_PRIO_NONE
            a.__attr &= ~@as(c_uint, 8);
            return 0;
        },
        1 => { // PTHREAD_PRIO_INHERIT
            var r = internal.a_load(&check_pi);
            if (r < 0) {
                var lk: c_int = 0;
                r = @intCast(-internal.__syscall(internal.SYS_futex, .{ &lk, internal.FUTEX_LOCK_PI, 0, 0 }));
                internal.a_store(&check_pi, r);
            }
            if (r == 0) a.__attr |= 8;
            return r;
        },
        2 => return no(.OPNOTSUPP), // PTHREAD_PRIO_PROTECT
        else => return no(.INVAL),
    }
}
fn pthread_mutexattr_getpshared(a: *const MutexAttr, pshared: *c_int) callconv(.c) c_int {
    pshared.* = @intFromBool(a.__attr & 128 != 0);
    return 0;
}
fn pthread_mutexattr_setpshared(a: *MutexAttr, pshared: c_int) callconv(.c) c_int {
    if (notBit(pshared)) return no(.INVAL);
    a.__attr = (a.__attr & ~@as(c_uint, 128)) | (@as(c_uint, @intCast(pshared)) << 7);
    return 0;
}

// --------------------------------------------------------------------------------- Others

fn pthread_condattr_getclock(a: *const CondAttr, clk: *c_int) callconv(.c) c_int {
    clk.* = @intCast(a.__attr & 0x7fffffff);
    return 0;
}
fn pthread_condattr_setclock(a: *CondAttr, clk: c_int) callconv(.c) c_int {
    // Not the times of the processor.
    if (clk < 0 or clk == 2 or clk == 3) return no(.INVAL);
    a.__attr = (a.__attr & 0x80000000) | @as(c_uint, @intCast(clk));
    return 0;
}
fn pthread_condattr_getpshared(a: *const CondAttr, pshared: *c_int) callconv(.c) c_int {
    pshared.* = @intCast(a.__attr >> 31);
    return 0;
}
fn pthread_condattr_setpshared(a: *CondAttr, pshared: c_int) callconv(.c) c_int {
    if (notBit(pshared)) return no(.INVAL);
    a.__attr = (a.__attr & 0x7fffffff) | (@as(c_uint, @intCast(pshared)) << 31);
    return 0;
}
fn pthread_barrierattr_getpshared(a: *const BarrierAttr, pshared: *c_int) callconv(.c) c_int {
    pshared.* = @intFromBool(a.__attr != 0);
    return 0;
}
fn pthread_barrierattr_setpshared(a: *BarrierAttr, pshared: c_int) callconv(.c) c_int {
    if (notBit(pshared)) return no(.INVAL);
    a.__attr = if (pshared != 0) 0x80000000 else 0;
    return 0;
}
fn pthread_rwlockattr_init(a: *RwlockAttr) callconv(.c) c_int {
    a.* = .{ .__attr = .{ 0, 0 } };
    return 0;
}
fn pthread_rwlockattr_getpshared(a: *const RwlockAttr, pshared: *c_int) callconv(.c) c_int {
    pshared.* = @bitCast(a.__attr[0]);
    return 0;
}
fn pthread_rwlockattr_setpshared(a: *RwlockAttr, pshared: c_int) callconv(.c) c_int {
    if (notBit(pshared)) return no(.INVAL);
    a.__attr[0] = @intCast(pshared);
    return 0;
}

test "attributes of mutexes" {
    var a: MutexAttr = undefined;
    var v: c_int = undefined;
    _ = initWord(&a.__attr);
    try std.testing.expectEqual(@as(c_int, 0), pthread_mutexattr_settype(&a, 2));
    try std.testing.expectEqual(no(.INVAL), pthread_mutexattr_settype(&a, 3));
    try std.testing.expectEqual(@as(c_int, 0), pthread_mutexattr_setpshared(&a, 1));
    _ = pthread_mutexattr_gettype(&a, &v);
    try std.testing.expectEqual(@as(c_int, 2), v);
    _ = pthread_mutexattr_getpshared(&a, &v);
    try std.testing.expectEqual(@as(c_int, 1), v);
    try std.testing.expectEqual(@as(c_uint, 130), a.__attr);
}
test "attributes of conditions" {
    var a: CondAttr = .{ .__attr = 0 };
    var v: c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), pthread_condattr_setclock(&a, 1));
    try std.testing.expectEqual(no(.INVAL), pthread_condattr_setclock(&a, 2));
    try std.testing.expectEqual(@as(c_int, 0), pthread_condattr_setpshared(&a, 1));
    _ = pthread_condattr_getclock(&a, &v);
    try std.testing.expectEqual(@as(c_int, 1), v);
    _ = pthread_condattr_getpshared(&a, &v);
    try std.testing.expectEqual(@as(c_int, 1), v);
}
