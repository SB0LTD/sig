//! Lets all threads do the same thing, one after the other, while none does anything else. That
//! is how the user of a process changes, which the kernel only does for one thread.

const builtin = @import("builtin");
const linux = @import("std").os.linux;

const symbol = @import("../../c.sig").symbol;
const internal = @import("../internal.sig");
const sem = @import("sem.sig");

comptime {
    if (builtin.target.isMuslLibC()) symbol(&__synccall, "__synccall");
}

const Callback = *const fn (?*anyopaque) callconv(.c) void;
var target_tid: c_int = 0;
var callback: Callback = undefined;
var context: ?*anyopaque = undefined;
var target_sem: internal.sem_t = undefined;
var caller_sem: internal.sem_t = undefined;
var exit_sem: internal.sem_t = undefined;

fn dummy(_: ?*anyopaque) callconv(.c) void {}

fn handler(_: c_int) callconv(.c) void {
    if (internal.__pthread_self().tid != internal.a_load(&target_tid)) return;
    const old_errno = internal.getErrno();

    // It is here; then it is told to go on.
    _ = sem.sem_post(&caller_sem);
    _ = sem.sem_wait(&target_sem);
    callback(context);
    // Done; then it may go back.
    _ = sem.sem_post(&caller_sem);
    _ = sem.sem_wait(&exit_sem);
    // It does not use the semaphores any more.
    _ = sem.sem_post(&caller_sem);

    internal.setErrno(old_errno);
}

pub fn __synccall(given: Callback, ctx: ?*anyopaque) callconv(.c) void {
    const SIG_IGN: internal.SigactionHandler = @ptrFromInt(1);
    var func = given;
    var oldmask: internal.sigset_t = undefined;
    var cs: c_int = undefined;
    var count: usize = 0;
    const self = internal.__pthread_self();

    // Two steps, so that handlers may call this. All at once would never end if several threads
    // call it; only after the lock, a handler could come while this thread has the lock.
    internal.__block_app_sigs(&oldmask);
    internal.__tl_lock();
    internal.__block_all_sigs(null);
    _ = internal.__pthread_setcancelstate(internal.PTHREAD_CANCEL_DISABLE, &cs);

    _ = sem.sem_init(&target_sem, 0, 0);
    _ = sem.sem_init(&caller_sem, 0, 0);
    _ = sem.sem_init(&exit_sem, 0, 0);

    // The second is for a child of `vfork`.
    if (internal.__libc.threads_minus_1 != 0 and internal.__syscall(.gettid, .{}) == self.tid) {
        callback = func;
        context = ctx;

        // No signal at all during the handler, above all not one that cancels the thread.
        var sa: internal.struct_sigaction = .{
            .sa_handler = &handler,
            .sa_mask = .{ .__bits = @splat(~@as(c_ulong, 0)) },
            .sa_flags = @bitCast(@as(c_uint, linux.SA.RESTART | linux.SA.ONSTACK)),
            .sa_restorer = null,
        };
        _ = internal.__libc_sigaction(internal.SIGSYNCCALL, &sa, null);

        var td = self.next;
        while (td != self) : (td = td.next) {
            internal.a_store(&target_tid, td.tid);
            var r: isize = undefined;
            while (true) {
                r = internal.__syscall(.tkill, .{ td.tid, internal.SIGSYNCCALL });
                if (r != internal.neg(.AGAIN)) break;
            }
            if (r != 0) {
                // Not all: then none does it, and those that are here go back.
                func = &dummy;
                callback = func;
                break;
            }
            _ = sem.sem_wait(&caller_sem);
            count += 1;
        }
        internal.a_store(&target_tid, 0);

        for (0..count) |_| {
            _ = sem.sem_post(&target_sem);
            _ = sem.sem_wait(&caller_sem);
        }

        sa.sa_handler = SIG_IGN;
        _ = internal.__libc_sigaction(internal.SIGSYNCCALL, &sa, null);
    }

    func(ctx);

    // Nobody goes back before all have done it, this thread too.
    for (0..count) |_| _ = sem.sem_post(&exit_sem);
    for (0..count) |_| _ = sem.sem_wait(&caller_sem);

    _ = internal.__pthread_setcancelstate(cs, null);
    internal.__tl_unlock();
    internal.__restore_sigs(&oldmask);
}
