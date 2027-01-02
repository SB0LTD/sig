//! Cancelling threads. Most of the work is to know whether a signal came before or after a system
//! call did something: see `__cp_begin` in arch.sig.

const builtin = @import("builtin");
const std = @import("std");
const linux = std.os.linux;
const arch = builtin.cpu.arch;

const symbol = @import("../../c.sig").symbol;
const internal = @import("../internal.sig");
const at = @import("arch.sig");
const a_load = internal.a_load;
const struct___ptcb = internal.struct___ptcb;
const syscall_arg_t = linux.syscall_arg_t;
const ENABLE = internal.PTHREAD_CANCEL_ENABLE;
const DISABLE = internal.PTHREAD_CANCEL_DISABLE;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&__cancel, "__cancel");
        symbol(&__syscall_cp, "__syscall_cp");
        symbol(&__syscall_cp, "__syscall_cp_c");
        symbol(&__testcancel, "__testcancel");
        symbol(&__testcancel, "__pthread_testcancel");
        symbol(&__testcancel, "pthread_testcancel");
        symbol(&pthread_cancel, "pthread_cancel");
        symbol(&__pthread_setcancelstate, "__pthread_setcancelstate");
        symbol(&__pthread_setcancelstate, "pthread_setcancelstate");
        symbol(&pthread_setcanceltype, "pthread_setcanceltype");
        symbol(&_pthread_cleanup_push, "_pthread_cleanup_push");
        symbol(&_pthread_cleanup_pop, "_pthread_cleanup_pop");
        symbol(&__do_cleanup_push, "__do_cleanup_push");
        symbol(&__do_cleanup_pop, "__do_cleanup_pop");
    }
}

/// `(void *)-1`
const PTHREAD_CANCELED: ?*anyopaque = @ptrFromInt(~@as(usize, 0));

// Signal handlers change and read these.
inline fn getByte(p: *const u8) u8 {
    return @atomicLoad(u8, p, .monotonic);
}
inline fn setByte(p: *u8, v: u8) void {
    @atomicStore(u8, p, v, .monotonic);
}

/// Called with the stack as it was before `__syscall_cp_asm`, which returns what this returns.
fn __cancel() callconv(.c) c_long {
    const self = internal.__pthread_self();
    if (getByte(&self.canceldisable) == ENABLE or getByte(&self.cancelasync) != 0)
        @import("create.sig").__pthread_exit(PTHREAD_CANCELED);
    // PTHREAD_CANCEL_MASKED: the caller wants to see it as an error.
    setByte(&self.canceldisable, DISABLE);
    return @intCast(internal.neg(.CANCELED));
}

/// A system call that is a cancellation point.
pub fn __syscall_cp(
    nr: syscall_arg_t,
    u: syscall_arg_t,
    v: syscall_arg_t,
    w: syscall_arg_t,
    x: syscall_arg_t,
    y: syscall_arg_t,
    z: syscall_arg_t,
) callconv(.c) c_long {
    const self = internal.__pthread_self();
    const number: linux.SYS = @fromBackingInt(@as(usize, @intCast(nr)));
    const st = getByte(&self.canceldisable);
    if (st != ENABLE and (st == DISABLE or number == .close))
        return @intCast(@as(isize, @bitCast(@as(usize, @truncate(linux.syscall6(number, u, v, w, x, y, z))))));
    var r = at.__syscall_cp_asm(&self.cancel, nr, u, v, w, x, y, z);
    if (r == internal.neg(.INTR) and number != .close and a_load(&self.cancel) != 0 and
        getByte(&self.canceldisable) != DISABLE)
        r = __cancel();
    return r;
}

/// Where the kernel puts the program counter and the blocked signals of the interrupted code, in
/// bytes from the start of `ucontext_t`.
const ucontext: struct { pc: usize, sigmask: usize } = switch (arch) {
    .aarch64, .aarch64be => .{ .pc = 440, .sigmask = 40 },
    .arm, .armeb, .thumb, .thumbeb => .{ .pc = 92, .sigmask = 104 },
    .hexagon => .{ .pc = 192, .sigmask = 216 },
    .loongarch32 => .{ .pc = 160, .sigmask = 20 },
    .loongarch64 => .{ .pc = 176, .sigmask = 40 },
    .m68k => .{ .pc = 88, .sigmask = 524 },
    .powerpc, .powerpcle => .{ .pc = 320, .sigmask = 52 },
    .powerpc64, .powerpc64le => .{ .pc = 488, .sigmask = 40 },
    .riscv32 => .{ .pc = 160, .sigmask = 20 },
    .riscv64 => .{ .pc = 176, .sigmask = 40 },
    .s390x => .{ .pc = 48, .sigmask = 384 },
    .x86 => .{ .pc = 76, .sigmask = 108 },
    .x86_64 => if (internal.is_x32) .{ .pc = 152, .sigmask = 280 } else .{ .pc = 168, .sigmask = 296 },
    else => if (arch.isMips32())
        .{ .pc = 32, .sigmask = 616 }
    else if (internal.is_n32)
        .{ .pc = 600, .sigmask = 624 }
    else if (arch.isMips64())
        .{ .pc = 616, .sigmask = 640 }
    else
        @compileError("no ucontext_t for this processor"),
};
/// Some processors with 32 bits have registers of 64 there.
const Pc = if (internal.is_x32 or arch.isMips() or arch == .loongarch32) u64 else usize;

fn cancelHandler(_: c_int, _: ?*anyopaque, ctx: *anyopaque) callconv(.c) void {
    const self = internal.__pthread_self();
    const start: [*]u8 = @ptrCast(ctx);
    const pc: *Pc = @ptrCast(@alignCast(start + ucontext.pc));
    const mask: *internal.sigset_t = @ptrCast(@alignCast(start + ucontext.sigmask));

    internal.a_barrier();
    if (a_load(&self.cancel) == 0 or getByte(&self.canceldisable) == DISABLE) return;

    const bits = @bitSizeOf(c_ulong);
    const n = internal.SIGCANCEL - 1;
    mask.__bits[n / bits] |= @as(c_ulong, 1) << (n % bits);

    if (getByte(&self.cancelasync) != 0) {
        _ = internal.__syscall(.rt_sigprocmask, .{ linux.SIG.SETMASK, mask, null, internal.kernel_sigset_size });
        _ = __cancel();
    }
    if (pc.* >= @intFromPtr(at.__cp_begin) and pc.* < @intFromPtr(at.__cp_end)) {
        pc.* = @intFromPtr(at.__cp_cancel);
        return;
    }
    // Again when the interrupted code goes on: then the signal is blocked until the next place
    // where it is not.
    _ = internal.__syscall(.tkill, .{ self.tid, @as(c_int, internal.SIGCANCEL) });
}

pub fn __testcancel() callconv(.c) void {
    const self = internal.__pthread_self();
    if (a_load(&self.cancel) != 0 and getByte(&self.canceldisable) == ENABLE) _ = __cancel();
}

var have_handler: bool = false;

pub fn pthread_cancel(t: internal.pthread_t) callconv(.c) c_int {
    if (!@atomicLoad(bool, &have_handler, .monotonic)) {
        const sa: internal.struct_sigaction = .{
            .sa_handler = @ptrCast(&cancelHandler),
            .sa_mask = .all,
            .sa_flags = @bitCast(@as(c_uint, linux.SA.SIGINFO | linux.SA.RESTART | linux.SA.ONSTACK)),
        };
        _ = internal.__libc_sigaction(internal.SIGCANCEL, &sa, null);
        @atomicStore(bool, &have_handler, true, .monotonic);
    }
    internal.a_store(&t.cancel, 1);
    if (t == internal.__pthread_self()) {
        if (getByte(&t.canceldisable) == ENABLE and getByte(&t.cancelasync) != 0)
            @import("create.sig").__pthread_exit(PTHREAD_CANCELED);
        return 0;
    }
    return @import("misc.sig").pthread_kill(t, internal.SIGCANCEL);
}

pub fn __pthread_setcancelstate(new: c_int, old: ?*c_int) callconv(.c) c_int {
    if (new < 0 or new > 2) return internal.no(.INVAL);
    const self = internal.__pthread_self();
    if (old) |o| o.* = getByte(&self.canceldisable);
    setByte(&self.canceldisable, @intCast(new));
    return 0;
}

fn pthread_setcanceltype(new: c_int, old: ?*c_int) callconv(.c) c_int {
    if (new < 0 or new > 1) return internal.no(.INVAL);
    const self = internal.__pthread_self();
    if (old) |o| o.* = getByte(&self.cancelasync);
    setByte(&self.cancelasync, @intCast(new));
    if (new != 0) __testcancel();
    return 0;
}

/// What `pthread_cleanup_push` and `pthread_cleanup_pop` expand to, with a place on the stack of
/// the caller.
pub fn _pthread_cleanup_push(cb: *struct___ptcb, f: ?*const fn (?*anyopaque) callconv(.c) void, x: ?*anyopaque) callconv(.c) void {
    cb.__f = f;
    cb.__x = x;
    __do_cleanup_push(cb);
}
pub fn _pthread_cleanup_pop(cb: *struct___ptcb, run: c_int) callconv(.c) void {
    __do_cleanup_pop(cb);
    if (run != 0) cb.__f.?(cb.__x);
}
fn __do_cleanup_push(cb: *struct___ptcb) callconv(.c) void {
    const self = internal.__pthread_self();
    cb.__next = self.cancelbuf;
    // A handler of this thread may run the list at any time.
    @atomicStore(?*struct___ptcb, &self.cancelbuf, cb, .release);
}
fn __do_cleanup_pop(cb: *struct___ptcb) callconv(.c) void {
    @atomicStore(?*struct___ptcb, &internal.__pthread_self().cancelbuf, cb.__next, .release);
}
