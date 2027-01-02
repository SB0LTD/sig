//! Signals: sets of them, handlers, sending and waiting.

const builtin = @import("builtin");
const arch = builtin.cpu.arch;
const std = @import("std");
const linux = std.os.linux;

const symbol = @import("../c.sig").symbol;
const internal = @import("internal.sig");
const sys = @import("sys/call.sig");
const misc = @import("thread/misc.sig");
const no = internal.no;
const __syscall = internal.__syscall;
const syscall = internal.syscall;
const fail = internal.fail;
const _NSIG = internal._NSIG;
const sigset_t = internal.sigset_t;
const struct_sigaction = internal.struct_sigaction;
const Handler = internal.SigactionHandler;

comptime {
    if (builtin.target.isMuslLibC()) {
        _ = @import("signal/sigsetjmp.sig");
        _ = @import("signal/timer.sig");

        symbol(&__block_all_sigs, "__block_all_sigs");
        symbol(&__block_app_sigs, "__block_app_sigs");
        symbol(&__restore_sigs, "__restore_sigs");

        symbol(&sigemptyset, "sigemptyset");
        symbol(&sigfillset, "sigfillset");
        symbol(&sigaddset, "sigaddset");
        symbol(&sigdelset, "sigdelset");
        symbol(&sigismember, "sigismember");
        symbol(&sigisemptyset, "sigisemptyset");
        symbol(&sigandset, "sigandset");
        symbol(&sigorset, "sigorset");

        symbol(&__restore, "__restore");
        symbol(&__restore_rt, "__restore_rt");
        symbol(&__get_handler_set, "__get_handler_set");
        symbol(&__eintr_valid_flag, "__eintr_valid_flag");
        symbol(&__libc_sigaction, "__libc_sigaction");
        symbol(&__sigaction, "__sigaction");
        symbol(&__sigaction, "sigaction");
        symbol(&signal, "signal");
        symbol(&signal, "bsd_signal");
        symbol(&signal, "__sysv_signal");
        symbol(&siginterrupt, "siginterrupt");
        symbol(&sigignore, "sigignore");
        symbol(&sigset, "sigset");
        symbol(&sigaltstack, "sigaltstack");

        symbol(&sigprocmask, "sigprocmask");
        symbol(&sighold, "sighold");
        symbol(&sigrelse, "sigrelse");
        symbol(&sigpending, "sigpending");

        symbol(&kill, "kill");
        symbol(&killpg, "killpg");
        symbol(&raise, "raise");
        symbol(&sigqueue, "sigqueue");

        symbol(&sigsuspend, "sigsuspend");
        symbol(&sigpause, "sigpause");
        symbol(&sigtimedwait, sys.timeName("sigtimedwait", "__sigtimedwait_time64"));
        symbol(&sigwaitinfo, "sigwaitinfo");
        symbol(&sigwait, "sigwait");

        symbol(&psignal, "psignal");
        symbol(&psiginfo, "psiginfo");
        symbol(&__libc_current_sigrtmin, "__libc_current_sigrtmin");
        symbol(&__libc_current_sigrtmax, "__libc_current_sigrtmax");

        symbol(&getitimer, sys.timeName("getitimer", "__getitimer_time64"));
        symbol(&setitimer, sys.timeName("setitimer", "__setitimer_time64"));
    }
}

// --------------------------------------------------------------- Blocking all for a short time

const word_bits = @bitSizeOf(c_ulong);
/// As many as the kernel knows.
const words = internal.kernel_sigset_size / @sizeOf(c_ulong);
/// SIGTIMER, SIGCANCEL and SIGSYNCCALL belong to the library.
fn isReserved(sig: c_int) bool {
    return sig >= internal.SIGTIMER and sig <= internal.SIGSYNCCALL;
}
fn bitOf(s: c_uint) c_ulong {
    return @as(c_ulong, 1) << @intCast(s % word_bits);
}

const all_mask: [words]c_ulong = @splat(~@as(c_ulong, 0));
const app_mask: [words]c_ulong = blk: {
    var mask = all_mask;
    for (internal.SIGTIMER - 1..internal.SIGSYNCCALL) |s| mask[s / word_bits] &= ~bitOf(s);
    break :blk mask;
};
const pt_mask: [words]c_ulong = blk: {
    var mask: [words]c_ulong = @splat(0);
    for (internal.SIGCANCEL - 1..internal.SIGSYNCCALL) |s| mask[s / word_bits] |= bitOf(s);
    break :blk mask;
};

pub fn __block_all_sigs(set: ?*sigset_t) callconv(.c) void {
    _ = __syscall(.rt_sigprocmask, .{ linux.SIG.BLOCK, &all_mask, set, internal.kernel_sigset_size });
}
pub fn __block_app_sigs(set: ?*sigset_t) callconv(.c) void {
    _ = __syscall(.rt_sigprocmask, .{ linux.SIG.BLOCK, &app_mask, set, internal.kernel_sigset_size });
}
pub fn __restore_sigs(set: *const sigset_t) callconv(.c) void {
    _ = __syscall(.rt_sigprocmask, .{ linux.SIG.SETMASK, set, null, internal.kernel_sigset_size });
}

// ------------------------------------------------------------------------------------ Sets

fn sigemptyset(set: *sigset_t) callconv(.c) c_int {
    set.__bits[0..words].* = @splat(0);
    return 0;
}
pub fn sigfillset(set: *sigset_t) callconv(.c) c_int {
    set.__bits[0..words].* = app_mask;
    return 0;
}
fn change(set: *sigset_t, sig: c_int, comptime add: bool) c_int {
    const s = @as(c_uint, @bitCast(sig)) -% 1;
    if (s >= _NSIG - 1 or isReserved(sig)) return fail(.INVAL);
    if (add) set.__bits[s / word_bits] |= bitOf(s) else set.__bits[s / word_bits] &= ~bitOf(s);
    return 0;
}
pub fn sigaddset(set: *sigset_t, sig: c_int) callconv(.c) c_int {
    return change(set, sig, true);
}
fn sigdelset(set: *sigset_t, sig: c_int) callconv(.c) c_int {
    return change(set, sig, false);
}
pub fn sigismember(set: *const sigset_t, sig: c_int) callconv(.c) c_int {
    const s = @as(c_uint, @bitCast(sig)) -% 1;
    if (s >= _NSIG - 1) return 0;
    return @intFromBool(set.__bits[s / word_bits] & bitOf(s) != 0);
}
fn sigisemptyset(set: *const sigset_t) callconv(.c) c_int {
    for (set.__bits[0..words]) |word| if (word != 0) return 0;
    return 1;
}
fn sigandset(to: *sigset_t, a: *const sigset_t, b: *const sigset_t) callconv(.c) c_int {
    for (0..words) |i| to.__bits[i] = a.__bits[i] & b.__bits[i];
    return 0;
}
fn sigorset(to: *sigset_t, a: *const sigset_t, b: *const sigset_t) callconv(.c) c_int {
    for (0..words) |i| to.__bits[i] = a.__bits[i] | b.__bits[i];
    return 0;
}

// -------------------------------------------------------------------------------- Handlers

/// Where a handler returns to, on processors whose kernel has no such code of its own. Debuggers
/// and unwinders know a signal's frame by exactly these instructions.
fn __restore_rt() callconv(.naked) void {
    switch (arch) {
        .x86 => asm volatile (
            \\ movl $173, %%eax
            \\ int $0x80
        ),
        // They look one byte before the return address, which has to be in this function.
        .x86_64 => asm volatile (if (internal.is_x32)
                " movq $0x40000201, %%rax\n syscall"
            else
                " movq $15, %%rax\n syscall"),
        .aarch64, .aarch64be => asm volatile (
            \\ mov x8, #139
            \\ svc #0
        ),
        .arm, .armeb, .thumb, .thumbeb => asm volatile (
            \\ mov r7, #173
            \\ svc #0
        ),
        .powerpc, .powerpcle, .powerpc64, .powerpc64le => asm volatile (
            \\ li 0, 172
            \\ sc
        ),
        .s390x => asm volatile ("svc 173"),
        .m68k => asm volatile ("rts"),
        .hexagon => asm volatile ("jumpr r31"),
        .riscv32, .riscv64 => asm volatile ("ret"),
        else => asm volatile (if (arch.isLoongarch()) "jr $ra" else if (arch.isMips()) "jr $ra" else @compileError("no __restore_rt for this processor")),
    }
}
/// For handlers without SA_SIGINFO, which have another frame on old processors.
const __restore = switch (arch) {
    .x86, .arm, .armeb, .thumb, .thumbeb, .powerpc, .powerpcle, .powerpc64, .powerpc64le, .s390x => restoreOld,
    else => __restore_rt,
};
fn restoreOld() callconv(.naked) void {
    switch (arch) {
        .x86 => asm volatile (
            \\ popl %%eax
            \\ movl $119, %%eax
            \\ int $0x80
        ),
        .arm, .armeb, .thumb, .thumbeb => asm volatile (
            \\ mov r7, #119
            \\ svc #0
        ),
        .powerpc, .powerpcle, .powerpc64, .powerpc64le => asm volatile (
            \\ li 0, 119
            \\ sc
        ),
        .s390x => asm volatile ("svc 119"),
        else => comptime unreachable,
    }
}

const SA_RESTORER = 0x04000000;
/// musl's header also has the name on riscv32, whose kernel has no such member.
const has_restorer = switch (arch) {
    .x86, .x86_64, .aarch64, .aarch64be, .arm, .armeb, .thumb, .thumbeb => true,
    .powerpc, .powerpcle, .powerpc64, .powerpc64le, .s390x, .m68k => true,
    else => false,
};
pub const KernelAction = if (arch.isMips()) extern struct {
    flags: c_uint,
    handler: Handler,
    mask: [words]c_ulong,
    unused: ?*anyopaque = null,
} else if (has_restorer) extern struct {
    handler: Handler,
    flags: c_ulong,
    restorer: ?*const fn () callconv(.c) void,
    mask: [words]c_ulong,
} else extern struct {
    handler: Handler,
    flags: c_ulong,
    mask: [words]c_ulong,
    unused: ?*anyopaque = null,
};

/// All that ever had a handler. A process started by `posix_spawn` has to reset these.
var handler_set: [words]c_ulong = @splat(0);
pub fn __get_handler_set(set: *sigset_t) callconv(.c) void {
    for (set.__bits[0..words], &handler_set) |*to, *from| to.* = @atomicLoad(c_ulong, from, .monotonic);
}

/// Whether a system call may end with EINTR at all: 0 as long as all handlers have SA_RESTART.
pub var __eintr_valid_flag: c_int = 0;
var unmask_done = false;

pub fn __libc_sigaction(sig: c_int, noalias sa: ?*const struct_sigaction, noalias old: ?*struct_sigaction) callconv(.c) c_int {
    var ksa: KernelAction = undefined;
    var ksa_old: KernelAction = undefined;
    if (sa) |new| {
        if (@intFromPtr(new.sa_handler) > 1) {
            const s: c_uint = @intCast(sig - 1);
            _ = @atomicRmw(c_ulong, &handler_set[s / word_bits], .Or, bitOf(s), .seq_cst);
            // A handler gets the blocked signals, and these must not be among them. Starting a
            // thread unblocks them too, so without one it has not happened yet.
            if (internal.__libc.threaded == 0 and !unmask_done) {
                _ = __syscall(.rt_sigprocmask, .{ linux.SIG.UNBLOCK, &pt_mask, null, internal.kernel_sigset_size });
                unmask_done = true;
            }
            if (new.sa_flags & @as(c_int, linux.SA.RESTART) == 0) internal.a_store(&__eintr_valid_flag, 1);
        }
        // As C does it, with the sign.
        const flags = if (arch.isMips()) @as(c_uint, @bitCast(new.sa_flags)) else @as(c_ulong, @bitCast(@as(c_long, new.sa_flags)));
        ksa.handler = new.sa_handler;
        ksa.flags = if (has_restorer) flags | SA_RESTORER else flags;
        if (has_restorer) {
            const info = new.sa_flags & @as(c_int, linux.SA.SIGINFO) != 0;
            ksa.restorer = @ptrCast(if (info) &__restore_rt else &__restore);
        } else {
            ksa.unused = null;
        }
        ksa.mask = new.sa_mask.__bits[0..words].*;
    }
    const r = __syscall(.rt_sigaction, .{
        sig,
        if (sa != null) &ksa else @as(?*KernelAction, null),
        if (old != null) &ksa_old else @as(?*KernelAction, null),
        internal.kernel_sigset_size,
    });
    if (r == 0) if (old) |to| {
        to.sa_handler = ksa_old.handler;
        to.sa_flags = @bitCast(@as(c_uint, @truncate(ksa_old.flags)));
        to.sa_mask.__bits[0..words].* = ksa_old.mask;
    };
    return @intCast(internal.ret(r));
}

pub fn __sigaction(sig: c_int, noalias sa: ?*const struct_sigaction, noalias old: ?*struct_sigaction) callconv(.c) c_int {
    const SIGABRT = 6;
    if (isReserved(sig) or @as(c_uint, @bitCast(sig)) -% 1 >= _NSIG - 1) return fail(.INVAL);
    if (sig != SIGABRT) return __libc_sigaction(sig, sa, old);

    // Nobody may change it, or see what `abort` changes, while `abort` ends the process.
    const abort_lock = &@import("exit.sig").__abort_lock[0];
    var set: sigset_t = undefined;
    __block_all_sigs(&set);
    internal.__lock(abort_lock);
    const r = __libc_sigaction(sig, sa, old);
    internal.__unlock(abort_lock);
    __restore_sigs(&set);
    return r;
}

const SIG_ERR: Handler = @ptrFromInt(~@as(usize, 0));
const SIG_IGN: Handler = @ptrFromInt(1);
const SIG_HOLD: Handler = @ptrFromInt(2);

fn signal(sig: c_int, func: Handler) callconv(.c) Handler {
    const sa: struct_sigaction = .{ .sa_handler = func, .sa_flags = linux.SA.RESTART };
    var old: struct_sigaction = undefined;
    return if (__sigaction(sig, &sa, &old) < 0) SIG_ERR else old.sa_handler;
}
fn siginterrupt(sig: c_int, flag: c_int) callconv(.c) c_int {
    const restart: c_int = linux.SA.RESTART;
    var sa: struct_sigaction = .{};
    _ = __sigaction(sig, null, &sa);
    if (flag != 0) sa.sa_flags &= ~restart else sa.sa_flags |= restart;
    return __sigaction(sig, &sa, null);
}
fn sigignore(sig: c_int) callconv(.c) c_int {
    const sa: struct_sigaction = .{ .sa_handler = SIG_IGN };
    return __sigaction(sig, &sa, null);
}
fn sigset(sig: c_int, handler: Handler) callconv(.c) Handler {
    var mask: sigset_t = .{};
    var mask_old: sigset_t = .{};
    var old: struct_sigaction = undefined;
    if (sigaddset(&mask, sig) < 0) return SIG_ERR;
    const hold = handler == SIG_HOLD;
    const sa: struct_sigaction = .{ .sa_handler = handler };
    if (__sigaction(sig, if (hold) null else &sa, &old) < 0) return SIG_ERR;
    if (sigprocmask(if (hold) linux.SIG.BLOCK else linux.SIG.UNBLOCK, &mask, &mask_old) < 0) return SIG_ERR;
    return if (sigismember(&mask_old, sig) != 0) SIG_HOLD else old.sa_handler;
}

const stack_t = if (arch.isMips()) extern struct {
    ss_sp: ?*anyopaque,
    ss_size: usize,
    ss_flags: c_int,
} else extern struct {
    ss_sp: ?*anyopaque,
    ss_flags: c_int,
    ss_size: usize,
};
pub const MINSIGSTKSZ = switch (arch) {
    .aarch64, .aarch64be => 6144,
    .powerpc, .powerpcle, .powerpc64, .powerpc64le, .s390x, .loongarch32, .loongarch64 => 4096,
    else => 2048,
};
fn sigaltstack(noalias ss: ?*const stack_t, noalias old: ?*stack_t) callconv(.c) c_int {
    const SS_ONSTACK = 1;
    const SS_DISABLE = 2;
    if (ss) |new| {
        if (new.ss_flags & SS_DISABLE == 0 and new.ss_size < MINSIGSTKSZ) return fail(.NOMEM);
        if (new.ss_flags & SS_ONSTACK != 0) return fail(.INVAL);
    }
    return @intCast(syscall(.sigaltstack, .{ ss, old }));
}

// -------------------------------------------------------------------------------- Blocking

pub fn sigprocmask(how: c_int, noalias set: ?*const sigset_t, noalias old: ?*sigset_t) callconv(.c) c_int {
    const r = misc.pthread_sigmask(how, set, old);
    if (r == 0) return 0;
    internal.setErrno(r);
    return -1;
}
fn sighold(sig: c_int) callconv(.c) c_int {
    var mask: sigset_t = .{};
    if (sigaddset(&mask, sig) < 0) return -1;
    return sigprocmask(linux.SIG.BLOCK, &mask, null);
}
fn sigrelse(sig: c_int) callconv(.c) c_int {
    var mask: sigset_t = .{};
    if (sigaddset(&mask, sig) < 0) return -1;
    return sigprocmask(linux.SIG.UNBLOCK, &mask, null);
}
fn sigpending(set: *sigset_t) callconv(.c) c_int {
    return @intCast(syscall(.rt_sigpending, .{ set, internal.kernel_sigset_size }));
}

// --------------------------------------------------------------------------------- Sending

pub fn kill(pid: c_int, sig: c_int) callconv(.c) c_int {
    return @intCast(syscall(.kill, .{ pid, sig }));
}
fn killpg(pgid: c_int, sig: c_int) callconv(.c) c_int {
    return if (pgid < 0) fail(.INVAL) else kill(-pgid, sig);
}
pub fn raise(sig: c_int) callconv(.c) c_int {
    var set: sigset_t = undefined;
    __block_app_sigs(&set);
    const r = syscall(.tkill, .{ internal.__pthread_self().tid, sig });
    __restore_sigs(&set);
    return @intCast(r);
}

pub const sigval = extern union { sival_int: c_int, sival_ptr: ?*anyopaque };
/// The parts of a `siginfo_t` that signals sent by programs and timers have.
pub const siginfo_t = extern struct {
    si_signo: c_int = 0,
    /// On MIPS the code is first.
    second: c_int = 0,
    third: c_int = 0,
    fields: Fields = .{},

    const Fields = extern struct {
        /// The widest member of the union decides where it begins.
        _: [0]internal.clock_t = .{},
        _1: [0]usize = .{},
        si_pid: c_int = 0,
        si_uid: c_uint = 0,
        si_value: sigval = .{ .sival_ptr = null },
    };
    pub inline fn code(si: *siginfo_t) *c_int {
        return if (arch.isMips()) &si.second else &si.third;
    }
};
/// What the kernel reads and writes.
pub const FullInfo = extern union { info: siginfo_t, all: [128]u8 align(@alignOf(siginfo_t)) };

fn sigqueue(pid: c_int, sig: c_int, value: sigval) callconv(.c) c_int {
    const SI_QUEUE = -1;
    var si: FullInfo = .{ .all = @splat(0) };
    var set: sigset_t = undefined;
    si.info.si_signo = sig;
    si.info.code().* = SI_QUEUE;
    si.info.fields.si_value = value;
    si.info.fields.si_uid = @intCast(__syscall(sys.first(&.{ "getuid32", "getuid" }), .{}));
    // A handler that forks would make the next number wrong.
    __block_app_sigs(&set);
    si.info.fields.si_pid = @intCast(__syscall(.getpid, .{}));
    const r = syscall(.rt_sigqueueinfo, .{ pid, sig, &si });
    __restore_sigs(&set);
    return @intCast(r);
}

// --------------------------------------------------------------------------------- Waiting

fn sigsuspend(mask: *const sigset_t) callconv(.c) c_int {
    return @intCast(internal.syscall_cp(.rt_sigsuspend, .{ mask, internal.kernel_sigset_size }));
}
fn sigpause(sig: c_int) callconv(.c) c_int {
    var mask: sigset_t = .{};
    _ = sigprocmask(0, null, &mask);
    _ = sigdelset(&mask, sig);
    return sigsuspend(&mask);
}

fn waitOnce(mask: *const sigset_t, si: ?*anyopaque, ts: ?*const internal.timespec) isize {
    const Call = sys.Timed("rt_sigtimedwait", "rt_sigtimedwait_time64");
    const size = internal.kernel_sigset_size;
    const t = ts orelse return internal.syscall_cp_raw(Call.old orelse Call.new, .{ mask, si, null, size });
    if (Call.old == null and !internal.kernel_time32) return internal.syscall_cp_raw(Call.new, .{ mask, si, t, size });
    const old = Call.old orelse return internal.syscall_cp_raw(Call.new, .{ mask, si, &[2]i64{ t.tv_sec, t.tv_nsec }, size });
    if (!internal.fits32(t.tv_sec)) {
        const r = internal.syscall_cp_raw(Call.new, .{ mask, si, &[2]i64{ t.tv_sec, t.tv_nsec }, size });
        if (r != internal.neg(.NOSYS)) return r;
    }
    return internal.syscall_cp_raw(old, .{ mask, si, &[2]c_long{ internal.clamp32(t.tv_sec), t.tv_nsec }, size });
}
pub fn sigtimedwait(noalias mask: *const sigset_t, noalias si: ?*anyopaque, noalias ts: ?*const internal.timespec) callconv(.c) c_int {
    while (true) {
        const r = waitOnce(mask, si, ts);
        if (r != internal.neg(.INTR)) return @intCast(internal.ret(r));
    }
}
fn sigwaitinfo(noalias mask: *const sigset_t, noalias si: ?*anyopaque) callconv(.c) c_int {
    return sigtimedwait(mask, si, null);
}
fn sigwait(noalias mask: *const sigset_t, noalias sig: *c_int) callconv(.c) c_int {
    var si: FullInfo = undefined;
    if (sigtimedwait(mask, &si, null) < 0) return -1;
    sig.* = si.info.si_signo;
    return 0;
}

// -------------------------------------------------------------------------------- Messages

const FILE = internal.FILE;
extern "c" const stderr: *FILE;
extern "c" fn strsignal(sig: c_int) [*:0]u8;
extern "c" fn fprintf(noalias f: *FILE, noalias format: [*:0]const u8, ...) c_int;
extern "c" fn __lockfile(f: *FILE) c_int;
extern "c" fn __unlockfile(f: *FILE) void;

fn psignal(sig: c_int, msg: ?[*:0]const u8) callconv(.c) void {
    const f = stderr;
    const text = strsignal(sig);
    const need_unlock = f.lock >= 0 and __lockfile(f) != 0;

    // This must change neither how `stderr` encodes, nor `errno` if it works.
    const old_locale = f.locale;
    const old_mode = f.mode;
    const old_errno = internal.getErrno();
    const before: [*:0]const u8 = msg orelse "";
    const colon: [*:0]const u8 = if (msg != null) ": " else "";
    if (fprintf(f, "%s%s%s\n", before, colon, text) >= 0) internal.setErrno(old_errno);
    f.mode = old_mode;
    f.locale = old_locale;

    if (need_unlock) __unlockfile(f);
}
fn psiginfo(si: *const siginfo_t, msg: ?[*:0]const u8) callconv(.c) void {
    psignal(si.si_signo, msg);
}
fn __libc_current_sigrtmin() callconv(.c) c_int {
    return internal.SIGSYNCCALL + 1;
}
fn __libc_current_sigrtmax() callconv(.c) c_int {
    return _NSIG - 1;
}

// ---------------------------------------------------------------------------------- Timers

const itimerval = internal.itimerval;
fn fromOld(t: [4]c_long) itimerval {
    return .{
        .it_interval = .{ .tv_sec = t[0], .tv_usec = t[1] },
        .it_value = .{ .tv_sec = t[2], .tv_usec = t[3] },
    };
}
fn getitimer(which: c_int, old: *itimerval) callconv(.c) c_int {
    if (!internal.kernel_time32) return @intCast(syscall(.getitimer, .{ which, old }));
    var old32: [4]c_long = undefined;
    const r = __syscall(.getitimer, .{ which, &old32 });
    if (r == 0) old.* = fromOld(old32);
    return @intCast(internal.ret(r));
}
fn setitimer(which: c_int, noalias new: *const itimerval, noalias old: ?*itimerval) callconv(.c) c_int {
    if (!internal.kernel_time32) return @intCast(syscall(.setitimer, .{ which, new, old }));
    if (!internal.fits32(new.it_interval.tv_sec) or !internal.fits32(new.it_value.tv_sec)) return fail(.OPNOTSUPP);
    const new32 = [4]c_long{
        @intCast(new.it_interval.tv_sec), @truncate(new.it_interval.tv_usec),
        @intCast(new.it_value.tv_sec),    @truncate(new.it_value.tv_usec),
    };
    var old32: [4]c_long = undefined;
    const r = __syscall(.setitimer, .{ which, &new32, &old32 });
    if (r == 0) if (old) |to| {
        to.* = fromOld(old32);
    };
    return @intCast(internal.ret(r));
}

test "sets" {
    var set: sigset_t = undefined;
    _ = sigemptyset(&set);
    try std.testing.expectEqual(@as(c_int, 1), sigisemptyset(&set));
    try std.testing.expectEqual(@as(c_int, 0), sigaddset(&set, 40));
    try std.testing.expectEqual(@as(c_int, 1), sigismember(&set, 40));
    try std.testing.expectEqual(@as(c_int, 0), sigismember(&set, 39));
    try std.testing.expectEqual(@as(c_int, 0), sigisemptyset(&set));
    _ = sigdelset(&set, 40);
    try std.testing.expectEqual(@as(c_int, 1), sigisemptyset(&set));
    _ = sigfillset(&set);
    for (1.._NSIG) |sig| {
        const s: c_int = @intCast(sig);
        try std.testing.expectEqual(@as(c_int, @intFromBool(!isReserved(s))), sigismember(&set, s));
    }
}
