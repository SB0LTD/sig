//! Threads begin, end, and are waited for. The list of all threads and its lock.

const builtin = @import("builtin");
const std = @import("std");
const linux = std.os.linux;

const symbol = @import("../../c.sig").symbol;
const timeName = @import("../sys/call.sig").timeName;
const internal = @import("../internal.sig");
const arch = @import("arch.sig");
const key = @import("key.sig");
const libc = &internal.__libc;
const a_load = internal.a_load;
const no = internal.no;
const pthread_t = internal.pthread_t;
const pthread_attr_t = internal.pthread_attr_t;
const pthread_mutex_t = internal.pthread_mutex_t;
const sigset_t = internal.sigset_t;
const timespec = internal.timespec;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&__thread_list_lock, "__thread_list_lock");
        symbol(&__default_stacksize, "__default_stacksize");
        symbol(&__default_guardsize, "__default_guardsize");
        symbol(&__tl_lock, "__tl_lock");
        symbol(&__tl_unlock, "__tl_unlock");
        symbol(&__tl_sync, "__tl_sync");
        symbol(&__inhibit_ptc, "__inhibit_ptc");
        symbol(&__acquire_ptc, "__acquire_ptc");
        symbol(&__release_ptc, "__release_ptc");
        symbol(&__pthread_exit, "__pthread_exit");
        symbol(&__pthread_exit, "pthread_exit");
        symbol(&thrd_exit, "thrd_exit");
        symbol(&__pthread_create, "__pthread_create");
        symbol(&__pthread_create, "pthread_create");
        symbol(&thrd_create, "thrd_create");
        symbol(&__pthread_join, "__pthread_join");
        symbol(&__pthread_join, "pthread_join");
        symbol(&pthread_tryjoin_np, "pthread_tryjoin_np");
        symbol(&pthread_timedjoin_np, timeName("pthread_timedjoin_np", "__pthread_timedjoin_np_time64"));
        symbol(&thrd_join, "thrd_join");
        symbol(&pthread_detach, "pthread_detach");
        symbol(&pthread_detach, "thrd_detach");
    }
}

// ---------------------------------------------------------------------------- The list's lock

/// The number of the thread that has it. The kernel writes 0 here when a thread has ended, which
/// is how an ending thread gives it back.
pub var __thread_list_lock: c_int = 0;
var tl_lock_count: c_int = 0;
var tl_lock_waiters: c_int = 0;

pub fn __tl_lock() callconv(.c) void {
    const tid = internal.__pthread_self().tid;
    if (a_load(&__thread_list_lock) == tid) {
        tl_lock_count += 1;
        return;
    }
    while (true) {
        const val = internal.a_cas(&__thread_list_lock, 0, tid);
        if (val == 0) return;
        internal.__wait(&__thread_list_lock, &tl_lock_waiters, val, 0);
    }
}
pub fn __tl_unlock() callconv(.c) void {
    if (tl_lock_count != 0) {
        tl_lock_count -= 1;
        return;
    }
    internal.a_store(&__thread_list_lock, 0);
    if (a_load(&tl_lock_waiters) != 0) internal.__wake(&__thread_list_lock, 1, 0);
}
/// Until a thread that has ended does not run any more.
fn __tl_sync(_: pthread_t) callconv(.c) void {
    internal.a_barrier();
    const val = a_load(&__thread_list_lock);
    if (val == 0) return;
    internal.__wait(&__thread_list_lock, &tl_lock_waiters, val, 0);
    if (a_load(&tl_lock_waiters) != 0) internal.__wake(&__thread_list_lock, 1, 0);
}

// -------------------------------------------------------------------- What new threads get

pub var __default_stacksize: c_uint = internal.DEFAULT_STACK_SIZE;
pub var __default_guardsize: c_uint = internal.DEFAULT_GUARD_SIZE;

/// Creating threads reads, and who changes what they get, or wants none to start, writes.
var ptc_lock: internal.pthread_rwlock_t = std.mem.zeroes(internal.pthread_rwlock_t);
const rwlock = @import("rwlock.sig");

pub fn __inhibit_ptc() callconv(.c) void {
    _ = rwlock.__pthread_rwlock_wrlock(&ptc_lock);
}
pub fn __acquire_ptc() callconv(.c) void {
    _ = rwlock.__pthread_rwlock_rdlock(&ptc_lock);
}
pub fn __release_ptc() callconv(.c) void {
    _ = rwlock.__pthread_rwlock_unlock(&ptc_lock);
}

// --------------------------------------------------------------------------------- The end

extern "c" fn __do_orphaned_stdio_locks() void;

fn setNeedLocks(v: i8) void {
    @atomicStore(i8, &libc.need_locks, v, .monotonic);
}

pub fn __pthread_exit(result: ?*anyopaque) callconv(.c) noreturn {
    const self = internal.__pthread_self();
    var set: sigset_t = undefined;

    @atomicStore(u8, &self.canceldisable, 1, .monotonic);
    @atomicStore(u8, &self.cancelasync, 0, .monotonic);
    self.result = result;

    while (self.cancelbuf) |cb| {
        const f = cb.__f;
        const x = cb.__x;
        self.cancelbuf = cb.__next;
        f.?(x);
    }
    key.__pthread_tsd_run_dtors();

    internal.__block_app_sigs(&set);

    // `pthread_detach` may do the same at this moment. Who loses frees the memory.
    const state = internal.a_cas(&self.detach_state, internal.DT_JOINABLE, internal.DT_EXITING);

    // `__unmapself` does not go through `munmap`, so wait here for others that use memory. It has
    // to be before any lock.
    if (state == internal.DT_DETACHED and self.map_base != null) internal.__vm_wait();

    // Who uses the thread's number holds this lock. That may still happen to a thread that can be
    // joined. Signals are blocked because `pthread_kill` may be called in handlers.
    internal.__lock(&self.killlock[0]);

    // This lock too has to work in handlers.
    __tl_lock();

    // The last thread ends the process, and the functions of `atexit` see everything as before.
    if (self.next == self) {
        __tl_unlock();
        internal.__unlock(&self.killlock[0]);
        internal.a_set(&self.detach_state, state);
        internal.__restore_sigs(&set);
        @import("../exit.sig").exit(0);
    }

    // No way back from here. The kernel may give the number to another thread soon. No other lock
    // but that of the list is held below, because `need_locks` may change.
    self.tid = 0;
    internal.__unlock(&self.killlock[0]);

    // Mutexes that this thread leaves locked. The kernel would only do those of several processes.
    internal.__vm_lock();
    while (internal.loadPtr(&self.robust_list.head)) |rp| {
        if (rp == @as(*anyopaque, @ptrCast(&self.robust_list.head))) break;
        const m: *pthread_mutex_t = @ptrFromInt(@intFromPtr(rp) - 4 * @sizeOf(usize));
        const waiters = a_load(m._m_waiters());
        const priv = (m._m_type().* & 128) ^ 128;
        internal.storePtr(&self.robust_list.pending, rp);
        internal.storePtr(&self.robust_list.head, @as(*const ?*anyopaque, @ptrCast(@alignCast(rp))).*);
        const cont = internal.a_swap(m._m_lock(), 0x40000000);
        internal.storePtr(&self.robust_list.pending, null);
        if (cont < 0 or waiters != 0) internal.__wake(m._m_lock(), 1, priv);
    }
    internal.__vm_unlock();

    __do_orphaned_stdio_locks();
    @import("../ldso.sig").__dl_thread_cleanup();

    // Leave the list. Others see it when the kernel unlocks the list, after this thread has ended.
    // It comes after all uses of locks that are left out while there is one thread.
    libc.threads_minus_1 -= 1;
    if (libc.threads_minus_1 == 0) setNeedLocks(-1);
    self.next.prev = self.prev;
    self.prev.next = self.next;
    self.prev = self;
    self.next = self;

    if (state == internal.DT_DETACHED and self.map_base != null) {
        // Without a stack no signal at all may come.
        internal.__block_all_sigs(&set);
        // The list is done, and the kernel must not look at it.
        if (self.robust_list.off != 0)
            _ = internal.__syscall(.set_robust_list, .{ null, @as(usize, 3 * @sizeOf(c_long)) });
        const unmapself: *const fn (?*anyopaque, usize) callconv(.c) noreturn = @ptrCast(&arch.__unmapself);
        unmapself(self.map_base, self.map_size);
    }

    internal.a_store(&self.detach_state, internal.DT_EXITED);
    internal.__wake(&self.detach_state, 1, 1);
    while (true) _ = internal.__syscall(.exit, .{0});
}

fn thrd_exit(result: c_int) callconv(.c) noreturn {
    __pthread_exit(@ptrFromInt(@as(usize, @bitCast(@as(isize, result)))));
}

// ------------------------------------------------------------------------------- The start

const StartFunc = *const fn (?*anyopaque) callconv(.c) ?*anyopaque;
const StartArgs = extern struct {
    start_func: StartFunc,
    start_arg: ?*anyopaque,
    /// 0: start. 1: the creator still sets the priority. 2: the new thread waits for that.
    /// 3: it failed, and the new thread goes away.
    control: c_int,
    sig_mask: [internal.kernel_sigset_size / @sizeOf(c_ulong)]c_ulong,
};

fn start(p: ?*anyopaque) callconv(.c) c_int {
    const args: *StartArgs = @ptrCast(@alignCast(p));
    if (a_load(&args.control) != 0) {
        if (internal.a_cas(&args.control, 1, 2) == 1) internal.__wait(&args.control, null, 2, 1);
        if (a_load(&args.control) != 0) {
            // The kernel writes 0 there when this thread is gone, and wakes the creator.
            _ = internal.__syscall(.set_tid_address, .{&args.control});
            while (true) _ = internal.__syscall(.exit, .{0});
        }
    }
    _ = internal.__syscall(.rt_sigprocmask, .{ linux.SIG.SETMASK, &args.sig_mask, null, internal.kernel_sigset_size });
    __pthread_exit(args.start_func(args.start_arg));
}

fn startC11(p: ?*anyopaque) callconv(.c) c_int {
    const args: *StartArgs = @ptrCast(@alignCast(p));
    const func: *const fn (?*anyopaque) callconv(.c) c_int = @ptrCast(args.start_func);
    thrd_exit(func(args.start_arg));
}

const FILE = internal.FILE;
extern "c" fn __ofl_lock() *?*FILE;
extern "c" fn __ofl_unlock() void;
extern "c" fn __membarrier_init() void;
extern "c" var __stdin_used: ?*FILE;
extern "c" var __stdout_used: ?*FILE;
extern "c" var __stderr_used: ?*FILE;

/// Files have no lock until there are threads.
fn initFileLock(file: ?*FILE) void {
    if (file) |f| if (f.lock < 0) {
        f.lock = 0;
    };
}

fn round(x: usize) usize {
    return (x +% libc.page_size -% 1) & (0 -% libc.page_size);
}

pub fn __pthread_create(
    res: *pthread_t,
    attrp: ?*const anyopaque,
    entry: StartFunc,
    arg: ?*anyopaque,
) callconv(.c) c_int {
    if (libc.can_do_threads == 0) return no(.NOSYS);
    const self = internal.__pthread_self();
    const c11 = attrp == internal.__ATTRP_C11_THREAD;

    if (libc.threaded == 0) {
        var file = __ofl_lock().*;
        while (file) |f| : (file = f.next) initFileLock(f);
        __ofl_unlock();
        initFileLock(__stdin_used);
        initFileLock(__stdout_used);
        initFileLock(__stderr_used);
        // SIGCANCEL and SIGSYNCCALL
        const mask: [internal.kernel_sigset_size / @sizeOf(c_ulong)]c_ulong = comptime blk: {
            var m: [internal.kernel_sigset_size / @sizeOf(c_ulong)]c_ulong = @splat(0);
            m[32 / @bitSizeOf(c_ulong)] = 3 << (32 % @bitSizeOf(c_ulong));
            break :blk m;
        };
        _ = internal.__syscall(.rt_sigprocmask, .{ linux.SIG.UNBLOCK, &mask, null, internal.kernel_sigset_size });
        self.tsd = &key.__pthread_tsd_main;
        __membarrier_init();
        libc.threaded = 1;
    }
    var attr = std.mem.zeroes(pthread_attr_t);
    if (attrp != null and !c11) attr = @as(*const pthread_attr_t, @ptrCast(@alignCast(attrp))).*;

    __acquire_ptc();
    if (attrp == null or c11) {
        attr._a_stacksize().* = __default_stacksize;
        attr._a_guardsize().* = __default_guardsize;
    }

    const tsd_size = key.__pthread_tsd_size;
    var map: ?[*]u8 = null;
    var size: usize = undefined;
    var guard: usize = 0;
    var tsd: usize = 0;
    var stack: usize = 0;
    var stack_limit: usize = undefined;
    if (attr._a_stackaddr().* != 0) {
        const need = libc.tls_size + tsd_size;
        size = attr._a_stacksize().*;
        stack = attr._a_stackaddr().* & ~@as(usize, 15);
        stack_limit = attr._a_stackaddr().* -% size;
        // The program's memory also has the thread-local variables, if that takes little of it.
        if (need < size / 8 and need < 2048) {
            tsd = stack - tsd_size;
            stack = tsd - libc.tls_size;
            @memset(@as([*]u8, @ptrFromInt(stack))[0..need], 0);
        } else {
            size = round(need);
        }
    } else {
        guard = round(attr._a_guardsize().*);
        size = guard + round(attr._a_stacksize().* + libc.tls_size + tsd_size);
    }

    if (tsd == 0) {
        const memory = internal.mapMemory(size, guard == 0) orelse {
            __release_ptc();
            return no(.AGAIN);
        };
        if (guard != 0) {
            const PROT_READ_WRITE = 3;
            const r = internal.__syscall(.mprotect, .{ memory + guard, size - guard, PROT_READ_WRITE });
            if (r != 0 and r != internal.neg(.NOSYS)) {
                internal.unmapMemory(memory, size);
                __release_ptc();
                return no(.AGAIN);
            }
        }
        map = memory;
        tsd = @intFromPtr(memory) + size - tsd_size;
        if (stack == 0) {
            stack = tsd - libc.tls_size;
            stack_limit = @intFromPtr(memory) + guard;
        }
    }

    const new: pthread_t = @ptrCast(@alignCast(@import("../env.sig").__copy_tls(@ptrFromInt(tsd - libc.tls_size))));
    new.map_base = map;
    new.map_size = size;
    new.stack = @ptrFromInt(stack);
    new.stack_size = stack - stack_limit;
    new.guard_size = guard;
    new.self = new;
    new.tsd = @ptrFromInt(tsd);
    new.locale = &libc.global_locale;
    new.detach_state = if (attr._a_detach().* != 0) internal.DT_DETACHED else internal.DT_JOINABLE;
    new.robust_list.head = @ptrCast(&new.robust_list.head);
    new.canary().* = self.canary().*;
    new.sysinfo = self.sysinfo;

    // At the top of the new stack. The creator may use it while it holds the lock of the list.
    stack -= stack % @alignOf(StartArgs);
    stack -= @sizeOf(StartArgs);
    const args: *StartArgs = @ptrFromInt(stack);
    args.start_func = entry;
    args.start_arg = arg;
    args.control = if (attr._a_sched().* != 0) 1 else 0;

    // The lock of the list has to work in handlers.
    var set: sigset_t = undefined;
    internal.__block_app_sigs(&set);

    // The new thread has the signals of this one, but can always be cancelled.
    args.sig_mask = set.__bits[0..args.sig_mask.len].*;
    const bits = @bitSizeOf(c_ulong);
    args.sig_mask[(internal.SIGCANCEL - 1) / bits] &= ~(@as(c_ulong, 1) << ((internal.SIGCANCEL - 1) % bits));

    __tl_lock();
    if (libc.threads_minus_1 == 0) setNeedLocks(1);
    libc.threads_minus_1 += 1;
    // VM, FS, FILES, SIGHAND, THREAD, SYSVSEM, SETTLS, PARENT_SETTID, CHILD_CLEARTID, DETACHED
    const flags = 0x7d0f00;
    var r: c_int = arch.__clone(if (c11) &startC11 else &start, @ptrFromInt(stack), flags, args, &new.tid, new.tp(), &__thread_list_lock);

    if (r < 0) {
        r = -no(.AGAIN);
    } else if (attr._a_sched().* != 0) {
        // Before anybody can see the thread, so that it can go away if this fails.
        r = @intCast(internal.__syscall(.sched_setscheduler, .{ new.tid, attr._a_policy().*, attr._a_prio() }));
        if (internal.a_swap(&args.control, if (r != 0) 3 else 0) == 2) internal.__wake(&args.control, 1, 1);
        if (r != 0) internal.__wait(&args.control, null, 3, 0);
    }

    if (r >= 0) {
        new.next = self.next;
        new.prev = self;
        new.next.prev = new;
        new.prev.next = new;
    } else {
        libc.threads_minus_1 -= 1;
        if (libc.threads_minus_1 == 0) setNeedLocks(0);
    }
    __tl_unlock();
    internal.__restore_sigs(&set);
    __release_ptc();

    if (r < 0) {
        if (map) |m| internal.unmapMemory(m, size);
        return -r;
    }
    res.* = new;
    return 0;
}

const thrd_success = 0;
const thrd_error = 2;
const thrd_nomem = 3;

fn thrd_create(thr: *pthread_t, func: *const fn (?*anyopaque) callconv(.c) c_int, arg: ?*anyopaque) callconv(.c) c_int {
    return switch (__pthread_create(thr, internal.__ATTRP_C11_THREAD, @ptrCast(func), arg)) {
        0 => thrd_success,
        no(.AGAIN) => thrd_nomem,
        else => thrd_error,
    };
}

// --------------------------------------------------------------------------------- Waiting

fn pthread_timedjoin_np(t: pthread_t, res: ?*?*anyopaque, at: ?*const timespec) callconv(.c) c_int {
    const CLOCK_REALTIME = 0;
    var cs: c_int = undefined;
    var r: c_int = 0;
    internal.__testcancel();
    _ = internal.__pthread_setcancelstate(internal.PTHREAD_CANCEL_DISABLE, &cs);
    if (cs == internal.PTHREAD_CANCEL_ENABLE) _ = internal.__pthread_setcancelstate(cs, null);
    while (r != no(.TIMEDOUT) and r != no(.INVAL)) {
        const state = a_load(&t.detach_state);
        if (state == internal.DT_EXITED) break;
        if (state >= internal.DT_DETACHED) internal.a_crash();
        r = internal.__timedwait_cp(&t.detach_state, state, CLOCK_REALTIME, at, 1);
    }
    _ = internal.__pthread_setcancelstate(cs, null);
    if (r == no(.TIMEDOUT) or r == no(.INVAL)) return r;
    __tl_sync(t);
    if (res) |to| to.* = t.result;
    if (t.map_base) |map| internal.unmapMemory(map, t.map_size);
    return 0;
}

pub fn __pthread_join(t: pthread_t, res: ?*?*anyopaque) callconv(.c) c_int {
    return pthread_timedjoin_np(t, res, null);
}

fn pthread_tryjoin_np(t: pthread_t, res: ?*?*anyopaque) callconv(.c) c_int {
    return if (a_load(&t.detach_state) == internal.DT_JOINABLE) no(.BUSY) else __pthread_join(t, res);
}

fn thrd_join(t: pthread_t, res: ?*c_int) callconv(.c) c_int {
    var value: ?*anyopaque = null;
    _ = __pthread_join(t, &value);
    if (res) |to| to.* = @bitCast(@as(c_uint, @truncate(@intFromPtr(value))));
    return thrd_success;
}

fn pthread_detach(t: pthread_t) callconv(.c) c_int {
    // Otherwise it was detached before, which is an error that ends the program, or it has ended,
    // and its memory goes here.
    if (internal.a_cas(&t.detach_state, internal.DT_JOINABLE, internal.DT_DETACHED) != internal.DT_JOINABLE) {
        var cs: c_int = undefined;
        _ = internal.__pthread_setcancelstate(internal.PTHREAD_CANCEL_DISABLE, &cs);
        _ = __pthread_join(t, null);
        _ = internal.__pthread_setcancelstate(cs, null);
    }
    return 0;
}
