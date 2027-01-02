//! Asynchronous input and output, with a thread for each request.
//!
//! Each file with requests has a queue, which the last thread that works on it frees. To use a
//! queue one needs its lock. To add or remove queues one needs the lock of the map for writing, and
//! to find one and take its lock that of the map for reading.
//!
//! Other threads only use some members of `Thread`: its places in the list, `op`, which does not
//! change, `running`, which is atomic, and `err`, which is valid once `running` is 0.
//!
//! These locks are only taken with all signals blocked: `close` uses them, and handlers may call it.

const builtin = @import("builtin");
const arch = builtin.cpu.arch;
const linux = @import("std").os.linux;

const symbol = @import("../c.sig").symbol;
const internal = @import("internal.sig");
const sys = @import("sys/call.sig");
const signal = @import("signal.sig");
const timer = @import("signal/timer.sig");
const attrs = @import("thread/attr.sig");
const cancel = @import("thread/cancel.sig");
const cond = @import("thread/cond.sig");
const create = @import("thread/create.sig");
const mutex = @import("thread/mutex.sig");
const rwlock = @import("thread/rwlock.sig");
const sem = @import("thread/sem.sig");
const pthread_sigmask = @import("thread/misc.sig").pthread_sigmask;
const no = internal.no;
const a_load = internal.a_load;
const a_swap = internal.a_swap;
const sigset_t = internal.sigset_t;
const sigevent = timer.sigevent;
const pthread_attr_t = internal.pthread_attr_t;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&aio_read, "aio_read");
        symbol(&aio_write, "aio_write");
        symbol(&aio_fsync, "aio_fsync");
        symbol(&aio_return, "aio_return");
        symbol(&aio_error, "aio_error");
        symbol(&aio_cancel, "aio_cancel");
        symbol(&aio_suspend, sys.timeName("aio_suspend", "__aio_suspend_time64"));
        symbol(&lio_listio, "lio_listio");
        symbol(&__aio_close, "__aio_close");
        symbol(&__aio_atfork, "__aio_atfork");
        symbol(&__aio_fut, "__aio_fut");
    }
}

extern "c" fn malloc(size: usize) ?*anyopaque;
extern "c" fn calloc(n: usize, size: usize) ?*anyopaque;
extern "c" fn free(p: ?*anyopaque) void;
extern "c" fn fcntl(fd: c_int, cmd: c_int, ...) c_int;
extern "c" fn lseek(fd: c_int, offset: i64, whence: c_int) i64;
extern "c" fn read(fd: c_int, buf: ?*anyopaque, len: usize) isize;
extern "c" fn write(fd: c_int, buf: ?*const anyopaque, len: usize) isize;
extern "c" fn pread(fd: c_int, buf: ?*anyopaque, len: usize, offset: i64) isize;
extern "c" fn pwrite(fd: c_int, buf: ?*const anyopaque, len: usize, offset: i64) isize;
extern "c" fn fsync(fd: c_int) c_int;
extern "c" fn fdatasync(fd: c_int) c_int;
extern "c" fn __clock_gettime(clk: c_int, ts: *internal.timespec) c_int;

const aiocb = extern struct {
    aio_fildes: c_int,
    aio_lio_opcode: c_int,
    aio_reqprio: c_int,
    aio_buf: ?*anyopaque,
    aio_nbytes: usize,
    aio_sigevent: sigevent,
    __td: ?*anyopaque,
    __lock: [2]c_int,
    __err: c_int,
    __ret: isize,
    aio_offset: i64,
    __next: ?*anyopaque,
    __prev: ?*anyopaque,
    __dummy4: [32 - 2 * @sizeOf(usize)]u8,
};

const LIO_READ = 0;
const LIO_WRITE = 1;
const O_APPEND = if (arch.isMips()) 0o10 else 0o2000;
const O_DSYNC = if (arch.isMips()) 0o20 else 0o10000;
const O_SYNC = if (arch.isMips()) 0o40020 else 0o4010000;
const EINPROGRESS = no(.INPROGRESS);

const Thread = struct {
    td: internal.pthread_t,
    cb: *aiocb,
    next: ?*Thread,
    prev: ?*Thread,
    q: *Queue,
    /// 1, or -1 if somebody waits for 0.
    running: c_int,
    err: c_int,
    op: c_int,
    ret: isize,
};
const Queue = extern struct {
    fd: c_int,
    seekable: c_int,
    append: c_int,
    ref: c_int,
    init: c_int,
    lock: internal.pthread_mutex_t,
    cond: internal.pthread_cond_t,
    head: ?*Thread,
};

// --------------------------------------------------------------------------------- The map

const Level1 = [256]?*Queue;
const Level2 = [256]?*Level1;
const Level3 = [256]?*Level2;
const Map = [128]?*Level3;
var map: ?*Map = null;
var maplock: internal.pthread_rwlock_t = @import("std").mem.zeroes(internal.pthread_rwlock_t);
var aio_fd_cnt: c_int = 0;
/// For those that wait for several requests.
var __aio_fut: c_int = 0;
var io_thread_stack_size: usize = 0;

const Path = struct {
    a: u7,
    b: u8,
    c: u8,
    d: u8,

    fn of(fd: c_int) Path {
        const n: u32 = @intCast(fd);
        return .{ .a = @truncate(n >> 24), .b = @truncate(n >> 16), .c = @truncate(n >> 8), .d = @truncate(n) };
    }
};
fn find(at: Path) ?*?*Queue {
    const l3 = (map orelse return null)[at.a] orelse return null;
    const l2 = l3[at.b] orelse return null;
    const l1 = l2[at.c] orelse return null;
    return &l1[at.d];
}
fn fill(comptime T: type, place: *?*T) ?*T {
    if (place.* == null) place.* = @ptrCast(@alignCast(calloc(1, @sizeOf(T))));
    return place.*;
}
/// Like `find`, but adds what is missing.
fn findOrAdd(at: Path) ?*?*Queue {
    const l4 = fill(Map, &map) orelse return null;
    const l3 = fill(Level3, &l4[at.a]) orelse return null;
    const l2 = fill(Level2, &l3[at.b]) orelse return null;
    const l1 = fill(Level1, &l2[at.c]) orelse return null;
    return &l1[at.d];
}

/// The queue of a file, locked. Adds one if there is none and one is needed.
fn getQueue(fd: c_int, need: bool) ?*Queue {
    if (fd < 0) {
        internal.setErrno(no(.BADF));
        return null;
    }
    const at: Path = .of(fd);
    _ = rwlock.__pthread_rwlock_rdlock(&maplock);
    if (find(at)) |place| if (place.*) |q| {
        _ = mutex.__pthread_mutex_lock(&q.lock);
        _ = rwlock.__pthread_rwlock_unlock(&maplock);
        return q;
    };
    _ = rwlock.__pthread_rwlock_unlock(&maplock);
    if (!need) return null;

    if (fcntl(fd, sys.F.GETFD) < 0) return null;
    var allmask: sigset_t = .{};
    var origmask: sigset_t = undefined;
    _ = signal.sigfillset(&allmask);
    _ = pthread_sigmask(linux.SIG.BLOCK, &allmask, &origmask);
    defer _ = pthread_sigmask(linux.SIG.SETMASK, &origmask, null);
    _ = rwlock.__pthread_rwlock_wrlock(&maplock);
    defer _ = rwlock.__pthread_rwlock_unlock(&maplock);

    if (io_thread_stack_size == 0)
        io_thread_stack_size = @max(signal.MINSIGSTKSZ + 2048, minSignalStack() + 512);
    const place = findOrAdd(at) orelse return null;
    const q = place.* orelse new: {
        // All of it is 0, which also initializes the lock and the condition.
        const q = fill(Queue, place) orelse return null;
        q.fd = fd;
        internal.a_inc(&aio_fd_cnt);
        break :new q;
    };
    _ = mutex.__pthread_mutex_lock(&q.lock);
    return q;
}
/// Newer processors need more than the constant.
fn minSignalStack() usize {
    const AT_MINSIGSTKSZ = 51;
    const auxv = internal.__libc.auxv;
    var i: usize = 0;
    while (auxv[i] != 0) : (i += 2) if (auxv[i] == AT_MINSIGSTKSZ) return auxv[i + 1];
    return 0;
}

/// Also unlocks it.
fn unrefQueue(q: *Queue) void {
    if (q.ref > 1) {
        q.ref -= 1;
        _ = mutex.__pthread_mutex_unlock(&q.lock);
        return;
    }
    // Perhaps the last one. The lock of the map has to come first, and meanwhile there may be
    // another reference.
    _ = mutex.__pthread_mutex_unlock(&q.lock);
    _ = rwlock.__pthread_rwlock_wrlock(&maplock);
    _ = mutex.__pthread_mutex_lock(&q.lock);
    const last = q.ref == 1;
    if (last) {
        find(.of(q.fd)).?.* = null;
        internal.a_dec(&aio_fd_cnt);
    } else {
        q.ref -= 1;
    }
    _ = rwlock.__pthread_rwlock_unlock(&maplock);
    _ = mutex.__pthread_mutex_unlock(&q.lock);
    if (last) free(q);
}

// --------------------------------------------------------------------------------- Requests

fn sendSignal(ev: *const sigevent) void {
    const SI_ASYNCIO = if (arch.isMips()) -2 else -4;
    var si: signal.FullInfo = .{ .all = @splat(0) };
    si.info.si_signo = ev.sigev_signo;
    si.info.code().* = SI_ASYNCIO;
    si.info.fields.si_value = ev.sigev_value;
    si.info.fields.si_pid = @intCast(internal.__syscall(.getpid, .{}));
    si.info.fields.si_uid = @intCast(internal.__syscall(comptime sys.first(&.{ "getuid32", "getuid" }), .{}));
    _ = internal.__syscall(.rt_sigqueueinfo, .{ si.info.fields.si_pid, ev.sigev_signo, &si });
}

/// The request is done, or was cancelled.
fn cleanup(ctx: ?*anyopaque) callconv(.c) void {
    const at: *Thread = @ptrCast(@alignCast(ctx));
    const q = at.q;
    const cb = at.cb;
    // `cb` may be gone as soon as others know.
    const ev = cb.aio_sigevent;

    // `aio_cancel` and `close`, then `aio_suspend` with one request, and with several.
    cb.__ret = at.ret;
    if (a_swap(&at.running, 0) < 0) internal.__wake(&at.running, -1, 1);
    if (a_swap(&cb.__err, at.err) != EINPROGRESS) internal.__wake(&cb.__err, -1, 1);
    if (a_swap(&__aio_fut, 0) != 0) internal.__wake(&__aio_fut, -1, 1);

    _ = mutex.__pthread_mutex_lock(&q.lock);
    if (at.next) |next| next.prev = at.prev;
    if (at.prev) |prev| prev.next = at.next else q.head = at.next;
    // Requests that have to come after this one.
    _ = cond.pthread_cond_broadcast(&q.cond);
    unrefQueue(q);

    switch (ev.sigev_notify) {
        timer.SIGEV_SIGNAL => sendSignal(&ev),
        timer.SIGEV_THREAD => {
            internal.a_store(&internal.__pthread_self().cancel, 0);
            ev.fields.thread.function(ev.sigev_value);
        },
        else => {},
    }
}

const Args = struct { cb: *aiocb, q: *Queue, op: c_int, sem: internal.sem_t };

fn ioThread(ctx: ?*anyopaque) callconv(.c) ?*anyopaque {
    const args: *Args = @ptrCast(@alignCast(ctx));
    const q = args.q;
    const cb = args.cb;
    const op = args.op;
    const fd = cb.aio_fildes;
    const buf = cb.aio_buf;
    const len = cb.aio_nbytes;
    const off = cb.aio_offset;

    _ = mutex.__pthread_mutex_lock(&q.lock);
    // `args` is gone after this.
    _ = sem.sem_post(&args.sem);

    var at: Thread = .{
        .td = internal.__pthread_self(),
        .cb = cb,
        .next = q.head,
        .prev = null,
        .q = q,
        .running = 1,
        .err = no(.CANCELED),
        .op = op,
        .ret = -1,
    };
    if (at.next) |next| next.prev = &at;
    q.head = &at;

    if (q.init == 0) {
        const seekable = lseek(fd, 0, 1) >= 0;
        q.seekable = @intFromBool(seekable);
        q.append = @intFromBool(!seekable or fcntl(fd, sys.F.GETFL) & O_APPEND != 0);
        q.init = 1;
    }

    var ptcb: internal.struct___ptcb = undefined;
    cancel._pthread_cleanup_push(&ptcb, &cleanup, &at);

    // Writes that append, and `aio_fsync`, come after all writes before them.
    if (op != LIO_READ and (op != LIO_WRITE or q.append != 0)) while (true) {
        var p = at.next;
        while (p) |other| : (p = other.next) if (other.op == LIO_WRITE) break;
        if (p == null) break;
        _ = cond.pthread_cond_wait(&q.cond, &q.lock);
    };
    _ = mutex.__pthread_mutex_unlock(&q.lock);

    const ret: isize = switch (op) {
        LIO_WRITE => if (q.append != 0) write(fd, buf, len) else pwrite(fd, buf, len, off),
        LIO_READ => if (q.seekable == 0) read(fd, buf, len) else pread(fd, buf, len, off),
        O_SYNC => fsync(fd),
        else => fdatasync(fd),
    };
    at.ret = ret;
    at.err = if (ret < 0) internal.getErrno() else 0;
    cancel._pthread_cleanup_pop(&ptcb, 1);
    return null;
}

/// The attributes of a thread for an event, or of one that only works for the library.
fn attributes(ev: *const sigevent, stack_size: usize) pthread_attr_t {
    var a: pthread_attr_t = undefined;
    const given = if (ev.sigev_notify == timer.SIGEV_THREAD) ev.fields.thread.attributes else null;
    if (given) |g| {
        a = g.*;
    } else {
        _ = attrs.pthread_attr_init(&a);
        if (ev.sigev_notify != timer.SIGEV_THREAD) {
            a._a_stacksize().* = stack_size;
            a._a_guardsize().* = 0;
        }
    }
    a._a_detach().* = 1;
    return a;
}

fn submit(cb: *aiocb, op: c_int) c_int {
    const q = getQueue(cb.aio_fildes, true) orelse {
        if (internal.getErrno() != no(.BADF)) internal.setErrno(no(.AGAIN));
        cb.__ret = -1;
        internal.a_store(&cb.__err, internal.getErrno());
        return -1;
    };
    var args: Args = .{ .cb = cb, .q = q, .op = op, .sem = undefined };
    _ = sem.sem_init(&args.sem, 0, 0);
    q.ref += 1;
    _ = mutex.__pthread_mutex_unlock(&q.lock);

    const a = attributes(&cb.aio_sigevent, io_thread_stack_size);
    var allmask: sigset_t = .{};
    var origmask: sigset_t = undefined;
    _ = signal.sigfillset(&allmask);
    _ = pthread_sigmask(linux.SIG.BLOCK, &allmask, &origmask);
    internal.a_store(&cb.__err, EINPROGRESS);
    var td: internal.pthread_t = undefined;
    const failed = create.__pthread_create(&td, &a, &ioThread, &args) != 0;
    if (failed) {
        _ = mutex.__pthread_mutex_lock(&q.lock);
        unrefQueue(q);
        internal.setErrno(no(.AGAIN));
        cb.__ret = -1;
        internal.a_store(&cb.__err, no(.AGAIN));
    }
    _ = pthread_sigmask(linux.SIG.SETMASK, &origmask, null);
    if (failed) return -1;
    while (sem.sem_wait(&args.sem) != 0) {}
    return 0;
}

fn aio_read(cb: *aiocb) callconv(.c) c_int {
    return submit(cb, LIO_READ);
}
fn aio_write(cb: *aiocb) callconv(.c) c_int {
    return submit(cb, LIO_WRITE);
}
fn aio_fsync(op: c_int, cb: *aiocb) callconv(.c) c_int {
    return if (op != O_SYNC and op != O_DSYNC) internal.fail(.INVAL) else submit(cb, op);
}
fn aio_return(cb: *aiocb) callconv(.c) isize {
    return cb.__ret;
}
fn aio_error(cb: *const aiocb) callconv(.c) c_int {
    internal.a_barrier();
    return a_load(&cb.__err) & 0x7fffffff;
}

fn aio_cancel(fd: c_int, cb: ?*aiocb) callconv(.c) c_int {
    const AIO_CANCELED = 0;
    const AIO_ALLDONE = 2;
    if (cb) |one| if (fd != one.aio_fildes) return internal.fail(.INVAL);

    var allmask: sigset_t = .{};
    var origmask: sigset_t = undefined;
    _ = signal.sigfillset(&allmask);
    _ = pthread_sigmask(linux.SIG.BLOCK, &allmask, &origmask);
    defer _ = pthread_sigmask(linux.SIG.SETMASK, &origmask, null);

    internal.setErrno(no(.NOENT));
    const q = getQueue(fd, false) orelse
        return if (internal.getErrno() == no(.BADF)) -1 else AIO_ALLDONE;
    var ret: c_int = AIO_ALLDONE;
    var p = q.head;
    while (p) |t| : (p = t.next) {
        if (cb != null and cb != t.cb) continue;
        if (internal.a_cas(&t.running, 1, -1) != 0) {
            _ = cancel.pthread_cancel(t.td);
            internal.__wait(&t.running, null, -1, 1);
            if (t.err == no(.CANCELED)) ret = AIO_CANCELED;
        }
    }
    _ = mutex.__pthread_mutex_unlock(&q.lock);
    return ret;
}

/// For `close`.
pub fn __aio_close(fd: c_int) callconv(.c) c_int {
    internal.a_barrier();
    if (a_load(&aio_fd_cnt) != 0) _ = aio_cancel(fd, null);
    return fd;
}

/// Called like `__fork_handler`.
pub fn __aio_atfork(who: c_int) callconv(.c) void {
    if (who < 0) {
        _ = rwlock.__pthread_rwlock_rdlock(&maplock);
        return;
    }
    if (who == 0) {
        _ = rwlock.__pthread_rwlock_unlock(&maplock);
        return;
    }
    internal.a_store(&aio_fd_cnt, 0);
    if (rwlock.__pthread_rwlock_tryrdlock(&maplock) != 0) {
        // `_Fork`, while another thread changed the map. The child cannot have requests then.
        map = null;
        return;
    }
    // No such threads are here.
    if (map) |l4| for (l4) |l3| for (l3 orelse continue) |l2| for (l2 orelse continue) |l1| {
        if (l1) |queues| queues.* = @splat(null);
    };
    // The lock is not this thread's, and there may be several readers.
    maplock = @import("std").mem.zeroes(internal.pthread_rwlock_t);
}

// --------------------------------------------------------------------------------- Waiting

fn aio_suspend(cbs: [*]const ?*const aiocb, count: c_int, ts: ?*const internal.timespec) callconv(.c) c_int {
    const CLOCK_MONOTONIC = 1;
    internal.__testcancel();
    if (count < 0) return internal.fail(.INVAL);
    const list = cbs[0..@intCast(count)];

    var several: usize = 0;
    var one: ?*const aiocb = null;
    for (list) |given| if (given) |cb| {
        if (aio_error(cb) != EINPROGRESS) return 0;
        several += 1;
        one = cb;
    };

    var at: internal.timespec = .{};
    if (ts) |t| {
        _ = __clock_gettime(CLOCK_MONOTONIC, &at);
        at.tv_sec +%= t.tv_sec;
        at.tv_nsec += t.tv_nsec;
        if (at.tv_nsec >= 1000000000) {
            at.tv_nsec -= 1000000000;
            at.tv_sec +%= 1;
        }
    }

    var never: c_int = 0;
    while (true) {
        if (oneIsDone(list)) return 0;
        var fut: *c_int = &never;
        var expect: c_int = 0;
        if (several == 1) {
            fut = @constCast(&one.?.__err);
            expect = @bitCast(@as(c_uint, EINPROGRESS) | 0x80000000);
            _ = internal.a_cas(fut, EINPROGRESS, expect);
        } else if (several > 1) {
            const tid = internal.__pthread_self().tid;
            fut = &__aio_fut;
            expect = internal.a_cas(fut, 0, tid);
            if (expect == 0) expect = tid;
            // One may have been done before that.
            if (oneIsDone(list)) return 0;
        }
        const r = internal.__timedwait_cp(fut, expect, CLOCK_MONOTONIC, if (ts != null) &at else null, 1);
        if (r == no(.TIMEDOUT)) return internal.fail(.AGAIN);
        if (r == no(.CANCELED) or r == no(.INTR)) {
            internal.setErrno(r);
            return -1;
        }
    }
}
fn oneIsDone(list: []const ?*const aiocb) bool {
    for (list) |given| if (given) |cb| if (aio_error(cb) != EINPROGRESS) return true;
    return false;
}

/// Behind it in memory are the requests.
const ListState = extern struct {
    sev: ?*const sigevent,
    cnt: c_int,

    fn requests(st: *ListState) []?*aiocb {
        const all: [*]?*aiocb = @ptrFromInt(@intFromPtr(st) + @sizeOf(ListState));
        return all[0..@intCast(st.cnt)];
    }
};

fn waitForAll(st: *ListState) c_int {
    const list = st.requests();
    var got_err = false;
    while (true) {
        const busy = for (list) |*place| {
            const err = aio_error(place.* orelse continue);
            if (err == EINPROGRESS) break true;
            if (err != 0) got_err = true;
            place.* = null;
        } else false;
        if (!busy) return if (got_err) internal.fail(.IO) else 0;
        if (aio_suspend(@ptrCast(list.ptr), st.cnt, null) != 0) return -1;
    }
}

fn waitThread(p: ?*anyopaque) callconv(.c) ?*anyopaque {
    const st: *ListState = @ptrCast(@alignCast(p));
    const ev = st.sev.?;
    _ = waitForAll(st);
    free(st);
    switch (ev.sigev_notify) {
        timer.SIGEV_SIGNAL => sendSignal(ev),
        timer.SIGEV_THREAD => ev.fields.thread.function(ev.sigev_value),
        else => {},
    }
    return null;
}

fn lio_listio(mode: c_int, noalias cbs: [*]const ?*aiocb, cnt: c_int, noalias sev: ?*sigevent) callconv(.c) c_int {
    const LIO_WAIT = 0;
    if (cnt < 0) return internal.fail(.INVAL);
    const list = cbs[0..@intCast(cnt)];
    const notify = if (sev) |ev| ev.sigev_notify != timer.SIGEV_NONE else false;

    var state: ?*ListState = null;
    if (mode == LIO_WAIT or notify) {
        const memory = malloc(@sizeOf(ListState) + list.len * @sizeOf(usize)) orelse return internal.fail(.AGAIN);
        const st: *ListState = @ptrCast(@alignCast(memory));
        st.* = .{ .sev = sev, .cnt = cnt };
        @memcpy(st.requests(), list);
        state = st;
    }

    for (list) |given| if (given) |cb| {
        const op = cb.aio_lio_opcode;
        if (op != LIO_READ and op != LIO_WRITE) continue;
        if (submit(cb, op) != 0) {
            free(state);
            return internal.fail(.AGAIN);
        }
    };

    const st = state orelse return 0;
    if (mode == LIO_WAIT) {
        const r = waitForAll(st);
        free(st);
        return r;
    }

    const a = attributes(sev.?, internal.__libc.page_size);
    var set: sigset_t = .{};
    var set_old: sigset_t = undefined;
    _ = signal.sigfillset(&set);
    _ = pthread_sigmask(linux.SIG.BLOCK, &set, &set_old);
    defer _ = pthread_sigmask(linux.SIG.SETMASK, &set_old, null);
    var td: internal.pthread_t = undefined;
    if (create.__pthread_create(&td, &a, &waitThread, st) != 0) {
        free(st);
        return internal.fail(.AGAIN);
    }
    return 0;
}

test "map" {
    const std = @import("std");
    const at: Path = .of(0x12345678);
    try std.testing.expectEqual(Path{ .a = 0x12, .b = 0x34, .c = 0x56, .d = 0x78 }, at);
}
