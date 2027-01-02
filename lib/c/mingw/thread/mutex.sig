//! Mutexes of winpthreads (mutex.c), and `pthread_once`.
//!
//! The variable holds a static initializer or a pointer. Three states and an event that exists
//! only once somebody had to wait, as in the C: locking and unlocking take one atomic operation each.
//!
//! Copyright (c) 2011-2016 mingw-w64 project, MIT license.

const builtin = @import("builtin");
const std = @import("std");

const symbol = @import("../../../c.sig").symbol;
const win = @import("win.sig");
const time = @import("time.sig");
const core = @import("core.sig");
const MutexAttributes = @import("attr.sig").MutexAttributes;
const Timespec32 = time.Timespec32;
const Timespec64 = time.Timespec64;
const no = win.no;

comptime {
    if (builtin.target.isMinGW()) {
        symbol(&pthread_mutex_init, "pthread_mutex_init");
        symbol(&pthread_mutex_destroy, "pthread_mutex_destroy");
        symbol(&pthread_mutex_lock, "pthread_mutex_lock");
        symbol(&pthread_mutex_trylock, "pthread_mutex_trylock");
        symbol(&pthread_mutex_timedlock32, "pthread_mutex_timedlock32");
        symbol(&pthread_mutex_timedlock64, "pthread_mutex_timedlock");
        symbol(&pthread_mutex_timedlock64, "pthread_mutex_timedlock64");
        symbol(&pthread_mutex_unlock, "pthread_mutex_unlock");
        symbol(&pthread_once, "pthread_once");
    }
}

pub const pthread_mutex_t = isize;

const Kind = enum(isize) {
    normal = -1,
    errorcheck = -2,
    recursive = -3,
    /// Some programs rely on cleared memory being a mutex too. Destroyed ones are 0.
    cleared = 0,
    _,

    fn isInitializer(value: isize) bool {
        return value >= @backingInt(Kind.recursive) and value <= 0;
    }
};

const unlocked = 0;
const locked = 1;
/// Locked, and maybe somebody waits.
const contended = 2;
const nobody: u32 = 0xffff_ffff;

const Mutex = struct {
    state: u32 = unlocked,
    /// Not normal: `owner` and `depth` count.
    kind: Kind = .normal,
    owner: u32 = nobody,
    /// How many times more than once the owner has locked it.
    depth: u32 = 0,
    /// Resets itself. Null until somebody has to wait.
    event: ?win.HANDLE = null,

    fn isMine(m: *Mutex) bool {
        return m.kind != .normal and @atomicLoad(u32, &m.owner, .monotonic) == win.GetCurrentThreadId();
    }

    fn setOwner(m: *Mutex) void {
        if (m.kind != .normal) @atomicStore(u32, &m.owner, win.GetCurrentThreadId(), .monotonic);
    }

    fn take(m: *Mutex) bool {
        return @cmpxchgStrong(u32, &m.state, unlocked, locked, .acquire, .monotonic) == null;
    }

    fn eventToWait(m: *Mutex) ?win.HANDLE {
        if (@atomicLoad(?win.HANDLE, &m.event, .acquire)) |event| return event;
        const event = win.CreateEventW(null, 0, 0, null) orelse return null;
        const other = @cmpxchgStrong(?win.HANDLE, &m.event, null, event, .acq_rel, .acquire) orelse return event;
        _ = win.CloseHandle(event);
        return other;
    }
};

/// Null: no memory.
fn mutexOf(variable: *pthread_mutex_t) ?*Mutex {
    const value = @atomicLoad(isize, variable, .acquire);
    if (!Kind.isInitializer(value)) return @ptrFromInt(@as(usize, @bitCast(value)));
    const new: *Mutex = @ptrCast(@alignCast(win.malloc(@sizeOf(Mutex)) orelse return null));
    new.* = .{ .kind = if (value == 0) .normal else @fromBackingInt(value) };
    const other = @cmpxchgStrong(isize, variable, value, @bitCast(@intFromPtr(new)), .acq_rel, .acquire) orelse return new;
    win.free(new);
    return @ptrFromInt(@as(usize, @bitCast(other)));
}

/// Not a cancellation point.
fn lockUntil(variable: *pthread_mutex_t, limit: ?*const Timespec64) c_int {
    const m = mutexOf(variable) orelse return no(.NOMEM);
    if (!m.take()) {
        if (m.isMine()) {
            if (m.kind == .errorcheck) return no(.DEADLK);
            m.depth += 1;
            return 0;
        }
        const event = m.eventToWait() orelse
            return no(if (win.GetLastError() == win.ERROR_ACCESS_DENIED) .PERM else .NOMEM);
        const deadline: time.Deadline = if (limit) |t| time.until(t.*) else null;
        while (@atomicRmw(u32, &m.state, .Xchg, contended, .acquire) != unlocked) {
            const ms = time.millisecondsLeft(deadline);
            switch (win.WaitForSingleObject(event, ms)) {
                0 => {},
                win.WAIT_TIMEOUT => if (ms == 0) return no(.TIMEDOUT),
                else => return no(.INVAL),
            }
        }
    }
    m.setOwner();
    return 0;
}

pub fn pthread_mutex_lock(m: *pthread_mutex_t) callconv(.c) c_int {
    return lockUntil(m, null);
}

fn pthread_mutex_timedlock64(m: *pthread_mutex_t, limit: ?*const Timespec64) callconv(.c) c_int {
    return lockUntil(m, limit);
}

fn pthread_mutex_timedlock32(m: *pthread_mutex_t, limit: ?*const Timespec32) callconv(.c) c_int {
    const wide = if (limit) |t| t.wide() else return lockUntil(m, null);
    return lockUntil(m, &wide);
}

fn pthread_mutex_trylock(variable: *pthread_mutex_t) callconv(.c) c_int {
    const m = mutexOf(variable) orelse return no(.NOMEM);
    if (m.take()) {
        m.setOwner();
        return 0;
    }
    if (m.kind != .recursive or !m.isMine()) return no(.BUSY);
    m.depth += 1;
    return 0;
}

pub fn pthread_mutex_unlock(variable: *pthread_mutex_t) callconv(.c) c_int {
    const m = mutexOf(variable) orelse return no(.NOMEM);
    if (m.kind != .normal) {
        if (!m.isMine()) return no(.PERM);
        if (m.depth > 0) {
            m.depth -= 1;
            return 0;
        }
        @atomicStore(u32, &m.owner, nobody, .monotonic);
    }
    // Before the next owner can lock it, unlock it and destroy it.
    const event = @atomicLoad(?win.HANDLE, &m.event, .acquire);
    if (@atomicRmw(u32, &m.state, .Xchg, unlocked, .release) == contended) {
        // Made since: then its maker still waits, and the mutex is there.
        if (event orelse @atomicLoad(?win.HANDLE, &m.event, .acquire)) |e| _ = win.SetEvent(e);
    }
    return 0;
}

fn pthread_mutex_init(variable: *pthread_mutex_t, attributes: ?*const MutexAttributes) callconv(.c) c_int {
    var kind: Kind = .normal;
    if (attributes) |a| {
        if (a.shared) return no(.NOSYS);
        switch (a.kind) {
            MutexAttributes.ERRORCHECK => kind = .errorcheck,
            MutexAttributes.RECURSIVE => kind = .recursive,
            else => {},
        }
    }
    variable.* = @backingInt(kind);
    return 0;
}

fn pthread_mutex_destroy(variable: *pthread_mutex_t) callconv(.c) c_int {
    const value = variable.*;
    if (Kind.isInitializer(value)) return 0;
    const m: *Mutex = @ptrFromInt(@as(usize, @bitCast(value)));
    if (m.event) |event| _ = win.CloseHandle(event);
    win.free(m);
    variable.* = 0;
    return 0;
}

// -------------------------------------------------------------------------------------- Once

const once_init = 0;
const once_done = 1;
/// Between those two; programs do not see it unless they look while the function runs.
const once_running = 2;

/// Of all `pthread_once_t`. `Waiter.tag` is the address of the one.
var once_lock: win.Lock = .{};
var once_queue: core.Queue = .{};

fn pthread_once(once: ?*c_long, function: ?*const fn () callconv(.c) void) callconv(.c) c_int {
    const o = once orelse return no(.INVAL);
    const f = function orelse return no(.INVAL);
    if (@atomicLoad(c_long, o, .acquire) == once_done) return 0;
    const self = core.current() orelse return no(.NOMEM);
    self.enter();
    once_lock.acquire();
    while (o.* == once_running) {
        var w = core.Waiter.init(self) orelse {
            once_lock.release();
            self.leave();
            return no(.NOMEM);
        };
        w.tag = @intFromPtr(o);
        once_queue.pushBack(&w);
        once_lock.release();
        _ = w.sleep(null, false);
        once_lock.acquire();
    }
    // Anything else but the initial value counts as done.
    const mine = o.* == once_init;
    if (mine) o.* = once_running;
    once_lock.release();
    if (!mine) {
        self.leave();
        return 0;
    }
    var cleanup: core.Cleanup = .{ .func = &onceCancelled, .arg = o, .next = self.clean };
    self.clean = &cleanup;
    self.leave();
    f();
    self.clean = cleanup.next;
    settleOnce(o, once_done);
    return 0;
}

/// The next one that waits calls the function again.
fn onceCancelled(o: ?*anyopaque) callconv(.c) void {
    settleOnce(@ptrCast(@alignCast(o.?)), once_init);
}

fn settleOnce(o: *c_long, state: c_long) void {
    var woken: core.Queue = .{};
    once_lock.acquire();
    @atomicStore(c_long, o, state, .release);
    var rest = once_queue.head;
    while (rest) |w| {
        rest = w.next;
        if (w.tag != @intFromPtr(o)) continue;
        once_queue.remove(w);
        woken.pushBack(w);
    }
    once_lock.release();
    core.Waiter.wakeAll(woken.popAll());
}
