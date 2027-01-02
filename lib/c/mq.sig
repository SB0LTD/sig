//! musl's `mq` folder: the message queues of POSIX.

const builtin = @import("builtin");
const std = @import("std");

const symbol = @import("../c.sig").symbol;

const internal = @import("internal.sig");
const sys = @import("sys/call.sig");
const call = sys.call;
const Timespec = sys.Timespec;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&mq_open, "mq_open");
        symbol(&mq_close, "mq_close");
        symbol(&mq_unlink, "mq_unlink");
        symbol(&mq_getattr, "mq_getattr");
        symbol(&mq_setattr, "mq_setattr");
        symbol(&mq_send, "mq_send");
        symbol(&mq_timedsend, sys.timeName("mq_timedsend", "__mq_timedsend_time64"));
        symbol(&mq_receive, "mq_receive");
        symbol(&mq_timedreceive, sys.timeName("mq_timedreceive", "__mq_timedreceive_time64"));
        symbol(&mq_notify, "mq_notify");
    }
}

const Attr = extern struct { flags: c_long, maxmsg: c_long, msgsize: c_long, curmsgs: c_long, _: [4]c_long };

/// The system wants names without the slash that POSIX wants.
fn systemName(name: [*:0]const u8) [*:0]const u8 {
    return if (name[0] == '/') name + 1 else name;
}

fn mq_open(name: [*:0]const u8, flags: c_int, ...) callconv(.c) c_int {
    var mode: c_uint = 0;
    var attr: ?*const Attr = null;
    if (flags & sys.O.CREAT != 0) {
        var ap = @cVaStart();
        mode = @cVaArg(&ap, c_uint);
        attr = @cVaArg(&ap, ?*const Attr);
        @cVaEnd(&ap);
    }
    return sys.int(call(.mq_open, .{ systemName(name), flags, mode, attr }));
}

fn mq_close(queue: c_int) callconv(.c) c_int {
    return sys.int(call(.close, .{queue}));
}

fn mq_unlink(name: [*:0]const u8) callconv(.c) c_int {
    const r = call(.mq_unlink, .{systemName(name)});
    return if (r == sys.neg(.PERM)) sys.fail(.ACCES) else sys.int(r);
}

fn mq_getattr(queue: c_int, attr: *Attr) callconv(.c) c_int {
    return mq_setattr(queue, null, attr);
}

fn mq_setattr(queue: c_int, noalias new: ?*const Attr, noalias old: ?*Attr) callconv(.c) c_int {
    return sys.int(call(.mq_getsetattr, .{ queue, new, old }));
}

fn mq_send(queue: c_int, message: [*]const u8, len: usize, priority: c_uint) callconv(.c) c_int {
    return mq_timedsend(queue, message, len, priority, null);
}

/// A cancellation point, like `mq_timedreceive`.
fn mq_timedsend(
    queue: c_int,
    message: [*]const u8,
    len: usize,
    priority: c_uint,
    at: ?*const Timespec,
) callconv(.c) c_int {
    const numbers = sys.Timed("mq_timedsend", "mq_timedsend_time64");
    return sys.int(sys.timedWait(numbers, .{ queue, message, len, priority }, at, .{}));
}

fn mq_receive(queue: c_int, message: [*]u8, len: usize, priority: ?*c_uint) callconv(.c) isize {
    return mq_timedreceive(queue, message, len, priority, null);
}

fn mq_timedreceive(
    queue: c_int,
    noalias message: [*]u8,
    len: usize,
    noalias priority: ?*c_uint,
    noalias at: ?*const Timespec,
) callconv(.c) isize {
    const numbers = sys.Timed("mq_timedreceive", "mq_timedreceive_time64");
    return sys.ret(sys.timedWait(numbers, .{ queue, message, len, priority }, at, .{}));
}

// Notification.

const Sigval = extern union { int: c_int, ptr: ?*const anyopaque };
const Callback = *const fn (Sigval) callconv(.c) void;
const Sigevent = extern struct {
    value: Sigval,
    signo: c_int,
    notify: c_int,
    fields: extern union {
        _: [64 - 2 * @sizeOf(c_int) - @sizeOf(Sigval)]u8,
        thread: extern struct { function: Callback, attributes: ?*const internal.pthread_attr_t },
    },

    const in_thread = 2;
};

const Thread = ?*anyopaque;
extern "c" fn pthread_attr_init(*internal.pthread_attr_t) c_int;
extern "c" fn pthread_attr_setdetachstate(*internal.pthread_attr_t, c_int) c_int;
extern "c" fn pthread_create(*Thread, *const internal.pthread_attr_t, *const fn (?*anyopaque) callconv(.c) ?*anyopaque, ?*anyopaque) c_int;
extern "c" fn pthread_detach(Thread) c_int;
extern "c" fn pthread_join(Thread, ?*?*anyopaque) c_int;
extern "c" fn pthread_self() Thread;
extern "c" fn pthread_setcancelstate(c_int, ?*c_int) c_int;
extern "c" fn pthread_sigmask(c_int, ?*const sys.SigSet, ?*sys.SigSet) c_int;
extern "c" fn sigfillset(*sys.SigSet) c_int;
extern "c" fn sem_init(*internal.sem_t, c_int, c_uint) c_int;
extern "c" fn sem_post(*internal.sem_t) c_int;
extern "c" fn sem_wait(*internal.sem_t) c_int;
extern "c" fn sem_destroy(*internal.sem_t) c_int;
extern "c" fn socket(c_int, c_int, c_int) c_int;
extern "c" fn recv(c_int, *anyopaque, usize, c_int) isize;
extern "c" fn close(c_int) c_int;

const Waiter = struct {
    started: internal.sem_t = undefined,
    socket: c_int,
    queue: c_int,
    err: c_int = 0,
    event: *const Sigevent,

    /// The system sends this to the socket, with a last byte that tells what happened.
    const cookie_size = 32;
    const cookie: [cookie_size]u8 = @splat(0);

    /// The thread. `waiter` is on the stack of `mq_notify` and gone after the semaphore.
    fn run(p: ?*anyopaque) callconv(.c) ?*anyopaque {
        const waiter: *Waiter = @ptrCast(@alignCast(p.?));
        const s = waiter.socket;
        const function = waiter.event.fields.thread.function;
        const value = waiter.event.value;

        var event = std.mem.zeroes(Sigevent);
        event.notify = Sigevent.in_thread;
        event.signo = s;
        event.value = .{ .ptr = &cookie };
        const err: c_int = @intCast(-call(.mq_notify, .{ waiter.queue, &event }));
        waiter.err = err;
        _ = sem_post(&waiter.started);
        if (err != 0) return null;

        _ = pthread_detach(pthread_self());
        const nosignal_waitall = 0x4100;
        var buf: [cookie_size]u8 = undefined;
        const n = recv(s, &buf, buf.len, nosignal_waitall);
        _ = close(s);
        const woken = 1;
        if (n == buf.len and buf[buf.len - 1] == woken) function(value);
        return null;
    }
};

fn mq_notify(queue: c_int, given: ?*const Sigevent) callconv(.c) c_int {
    if (given == null or given.?.notify != Sigevent.in_thread)
        return sys.int(call(.mq_notify, .{ queue, given }));
    const event = given.?;

    // The system sends the message of a notification to a netlink socket; a thread waits there.
    const netlink = 16;
    const raw = 3;
    const s = socket(netlink, raw | sys.O.CLOEXEC, 0);
    if (s < 0) return -1;

    var waiter: Waiter = .{ .socket = s, .queue = queue, .event = event };
    var attr: internal.pthread_attr_t = undefined;
    if (event.fields.thread.attributes) |a| attr = a.* else _ = pthread_attr_init(&attr);
    const joinable = 0;
    _ = pthread_attr_setdetachstate(&attr, joinable);
    _ = sem_init(&waiter.started, 0, 0);

    // The thread runs with all signals blocked.
    const mips = builtin.cpu.arch.isMips();
    const block = if (mips) 1 else 0;
    const setmask = if (mips) 3 else 2;
    var all: sys.SigSet = undefined;
    var old: sys.SigSet = undefined;
    _ = sigfillset(&all);
    _ = pthread_sigmask(block, &all, &old);
    var thread: Thread = undefined;
    const created = pthread_create(&thread, &attr, &Waiter.run, &waiter) == 0;
    _ = pthread_sigmask(setmask, &old, null);
    if (!created) {
        _ = call(.close, .{s});
        return sys.fail(.AGAIN);
    }

    var state: c_int = undefined;
    _ = pthread_setcancelstate(internal.PTHREAD_CANCEL_DISABLE, &state);
    _ = sem_wait(&waiter.started);
    _ = sem_destroy(&waiter.started);
    if (waiter.err != 0) {
        _ = call(.close, .{s});
        _ = pthread_join(thread, null);
    }
    _ = pthread_setcancelstate(state, null);
    if (waiter.err != 0) {
        std.c._errno().* = waiter.err;
        return -1;
    }
    return 0;
}

test systemName {
    try std.testing.expectEqualStrings("queue", std.mem.span(systemName("/queue")));
    try std.testing.expectEqualStrings("queue", std.mem.span(systemName("queue")));
}
