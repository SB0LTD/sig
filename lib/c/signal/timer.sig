//! `timer_create`. The kernel can only send a signal when a timer ends. For SIGEV_THREAD a thread
//! waits for that signal, and calls the program's function as if each time were a new thread.

const builtin = @import("builtin");
const arch = builtin.cpu.arch;
const linux = @import("std").os.linux;

const symbol = @import("../../c.sig").symbol;
const internal = @import("../internal.sig");
const signal = @import("../signal.sig");
const attrs = @import("../thread/attr.sig");
const cond = @import("../thread/cond.sig");
const cancel = @import("../thread/cancel.sig");
const create = @import("../thread/create.sig");
const jump = @import("sigsetjmp.sig");
const pthread_attr_t = internal.pthread_attr_t;
const sigval = signal.sigval;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&timer_create, "timer_create");
        if (arch.isPowerpc64()) {
            symbol(&serve, "__timer_thread_serve");
            asm (jump.powerpc64Text("__timer_thread_save", "__timer_thread_save_alias", "__timer_thread_serve"));
        }
    }
}

pub const SIGEV_SIGNAL = 0;
pub const SIGEV_NONE = 1;
pub const SIGEV_THREAD = 2;
pub const SIGEV_THREAD_ID = 4;

pub const Notify = *const fn (sigval) callconv(.c) void;
pub const sigevent = extern struct {
    sigev_value: sigval,
    sigev_signo: c_int,
    sigev_notify: c_int,
    fields: extern union {
        pad: [64 - 2 * @sizeOf(c_int) - @sizeOf(sigval)]u8,
        thread_id: c_int,
        thread: extern struct { function: Notify, attributes: ?*const pthread_attr_t },
    },
};
/// The kernel reads 64 bytes.
const KernelEvent = extern struct {
    sigev_value: sigval = .{ .sival_ptr = null },
    sigev_signo: c_int = 0,
    sigev_notify: c_int = 0,
    sigev_tid: c_int = 0,
    pad: [64 - 3 * @sizeOf(c_int) - @sizeOf(sigval)]u8 = @splat(0),
};

const timer_mask: internal.sigset_t = blk: {
    var mask: internal.sigset_t = .{};
    mask.__bits[0] = 1 << (internal.SIGTIMER - 1);
    break :blk mask;
};

const StartArgs = struct { barrier: internal.pthread_barrier_t, event: *const sigevent };

/// On the stack of the timer's thread.
const State = struct {
    /// As large as the largest `jmp_buf`, that of s390x or powerpc64.
    buf: [1024]u8 align(16),
    notify: Notify,
    value: sigval,
};

extern "c" fn longjmp(*anyopaque, c_int) noreturn;
extern "c" fn __timer_thread_save(*anyopaque, c_int) c_int;

/// The program's function is done, or called `pthread_exit`, or was cancelled. Makes the thread
/// like a new one, and goes back to `serve`.
fn renew(buf: ?*anyopaque) callconv(.c) void {
    const self = internal.__pthread_self();
    @import("../thread/key.sig").__pthread_tsd_run_dtors();
    self.cancel = 0;
    self.cancelbuf = null;
    self.canceldisable = 0;
    self.cancelasync = 0;
    @import("../env.sig").__reset_tls();
    longjmp(buf.?, 1);
}

/// Begins again after each call of the program's function, with a new frame.
fn serve(buf: *anyopaque, again: c_int) callconv(.c) c_int {
    const self = internal.__pthread_self();
    const state: *State = @alignCast(@fieldParentPtr("buf", @as(*align(16) [1024]u8, @ptrCast(@alignCast(buf)))));
    if (again != 0 and internal.a_load(&self.timer_id) < 0) return 0;
    while (true) {
        const SI_TIMER = if (arch.isMips()) -3 else -2;
        var si: signal.FullInfo = undefined;
        while (signal.sigtimedwait(&timer_mask, &si, null) < 0) {}
        if (si.info.code().* == SI_TIMER) {
            var cb: internal.struct___ptcb = undefined;
            cancel._pthread_cleanup_push(&cb, &renew, buf);
            state.notify(state.value);
            cancel._pthread_cleanup_pop(&cb, 1);
        }
        if (internal.a_load(&self.timer_id) < 0) return 0;
    }
}

fn start(arg: ?*anyopaque) callconv(.c) ?*anyopaque {
    const self = internal.__pthread_self();
    const args: *StartArgs = @ptrCast(@alignCast(arg));
    var state: State = undefined;
    state.notify = args.event.fields.thread.function;
    state.value = args.event.sigev_value;

    // After this `args` is gone.
    _ = cond.pthread_barrier_wait(&args.barrier);
    if (internal.a_load(&self.cancel) != 0) return null;

    const save: *const fn (*anyopaque, c_int) callconv(.c) c_int = if (comptime arch.isPowerpc64())
        &__timer_thread_save
    else
        @ptrCast(&jump.Save(serve).save);
    _ = save(&state.buf, 1);
    _ = internal.__syscall(.timer_delete, .{internal.a_load(&self.timer_id) & 0x7fffffff});
    return null;
}

var ready: c_int = 0;

fn timer_create(clk: internal.clockid_t, noalias event: ?*const sigevent, noalias res: *internal.timer_t) callconv(.c) c_int {
    var timerid: c_int = undefined;
    var kernel_event: KernelEvent = .{};
    const how = if (event) |ev| ev.sigev_notify else SIGEV_SIGNAL;
    switch (how) {
        SIGEV_NONE, SIGEV_SIGNAL, SIGEV_THREAD_ID => {
            if (event) |ev| kernel_event = .{
                .sigev_value = ev.sigev_value,
                .sigev_signo = ev.sigev_signo,
                .sigev_notify = how,
                .sigev_tid = if (how == SIGEV_THREAD_ID) ev.fields.thread_id else 0,
            };
            const to_kernel: ?*const KernelEvent = if (event != null) &kernel_event else null;
            if (internal.syscall(.timer_create, .{ clk, to_kernel, &timerid }) < 0) return -1;
            res.* = @ptrFromInt(@as(usize, @intCast(timerid)));
            return 0;
        },
        SIGEV_THREAD => {},
        else => return internal.fail(.INVAL),
    }

    const ev = event.?;
    if (internal.a_load(&ready) == 0) {
        _ = internal.__libc_sigaction(internal.SIGTIMER, &.{}, null);
        internal.a_store(&ready, 1);
    }
    var attr: pthread_attr_t = undefined;
    if (ev.fields.thread.attributes) |given| attr = given.* else _ = attrs.pthread_attr_init(&attr);
    attr._a_detach().* = 1;
    var args: StartArgs = undefined;
    _ = cond.pthread_barrier_init(&args.barrier, null, 2);
    args.event = ev;

    var td: internal.pthread_t = undefined;
    var set: internal.sigset_t = undefined;
    internal.__block_app_sigs(&set);
    _ = internal.__syscall(.rt_sigprocmask, .{ linux.SIG.BLOCK, &timer_mask, null, internal.kernel_sigset_size });
    const r = create.__pthread_create(&td, &attr, &start, &args);
    internal.__restore_sigs(&set);
    if (r != 0) {
        internal.setErrno(r);
        return -1;
    }

    kernel_event = .{
        .sigev_signo = internal.SIGTIMER,
        .sigev_notify = SIGEV_THREAD_ID,
        .sigev_tid = td.tid,
    };
    if (internal.syscall(.timer_create, .{ clk, &kernel_event, &timerid }) < 0) {
        timerid = -1;
        internal.a_store(&td.cancel, 1);
    }
    internal.a_store(&td.timer_id, timerid);
    _ = cond.pthread_barrier_wait(&args.barrier);
    if (timerid < 0) return -1;
    // The sign tells it from a number of the kernel. Addresses of threads are even.
    const sign = @as(usize, 1) << (@bitSizeOf(usize) - 1);
    res.* = @ptrFromInt(sign | (@intFromPtr(td) >> 1));
    return 0;
}
