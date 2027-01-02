//! What musl has in `src/internal`: the description of a thread, the state of the library, the
//! types whose layout programs see, system calls, atomics and the futex. The other files of the
//! C library import this one.
//!
//! Names and layouts are musl's (`pthread_impl.h`, `libc.h`), on every processor. The types of
//! `std.c` are not used where they differ: there `time_t` has 32 bits on processors with 32 bits.

const builtin = @import("builtin");
const std = @import("std");
const elf = std.elf;
const linux = std.os.linux;
const arch = builtin.cpu.arch;

const symbol = @import("../c.sig").symbol;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&__libc, "__libc");
        symbol(&__hwcap, "__hwcap");
        symbol(&__sysinfo, "__sysinfo");
        symbol(&__progname, "__progname");
        symbol(&__progname, "program_invocation_short_name");
        symbol(&__progname_full, "__progname_full");
        symbol(&__progname_full, "program_invocation_name");
        symbol(&__libc_version, "__libc_version");
        symbol(&__syscall_ret, "__syscall_ret");
        symbol(&__procfdname, "__procfdname");
        symbol(&__vdsosym, "__vdsosym");
        if (!@hasField(linux.SYS, "wait4")) symbol(&__emulate_wait4, "__emulate_wait4");
    }
}

pub const E = linux.E;
pub const big_endian = arch.endian() == .big;
pub const is_x32 = arch == .x86_64 and @sizeOf(usize) == 4;
pub const is_n32 = arch.isMips64() and @sizeOf(usize) == 4;
/// `time_t` is longer than `long`, so there are two kinds of most calls with a time.
pub const long32 = @sizeOf(c_long) == 4;
/// The kernel's `long` is shorter than `time_t`, in the calls that got no newer variant.
pub const kernel_time32 = long32 and !is_x32;
/// Programs of before musl 1.2 may be linked in. The functions with a time have a second name.
pub const redir_time64 = long32 and !is_x32 and !arch.isRiscv() and !arch.isLoongarch() and arch != .hexagon;

// ------------------------------------------------------------------------------------- Types

pub const time_t = i64;
pub const suseconds_t = i64;
pub const pid_t = c_int;
pub const clockid_t = c_int;
pub const timer_t = ?*anyopaque;
pub const clock_t = c_long;

pub const timespec = if (!long32) extern struct {
    tv_sec: time_t = 0,
    tv_nsec: c_long = 0,
} else if (big_endian) extern struct {
    tv_sec: time_t = 0,
    __pad: u32 = 0,
    tv_nsec: c_long = 0,
} else extern struct {
    tv_sec: time_t = 0,
    tv_nsec: c_long = 0,
    __pad: u32 = 0,
};
pub const timeval = extern struct { tv_sec: time_t = 0, tv_usec: suseconds_t = 0 };
pub const itimerval = extern struct { it_interval: timeval = .{}, it_value: timeval = .{} };
pub const itimerspec = extern struct { it_interval: timespec = .{}, it_value: timespec = .{} };

/// A set of signals, as programs have it. The kernel reads the first `kernel_sigset_size` bytes.
pub const sigset_t = extern struct {
    __bits: [128 / @sizeOf(c_ulong)]c_ulong = @splat(0),

    pub const all: sigset_t = .{ .__bits = @splat(~@as(c_ulong, 0)) };
};
pub const _NSIG = if (arch.isMips()) 128 else 65;
pub const kernel_sigset_size = _NSIG / 8;

/// Used by the library itself: programs cannot block them, or set a handler.
pub const SIGTIMER = 32;
pub const SIGCANCEL = 33;
pub const SIGSYNCCALL = 34;

/// SIG_IGN and others are numbers that no function could have as its address.
pub const SigactionHandler = ?*align(1) const fn (c_int) callconv(.c) void;
pub const struct_sigaction = extern struct {
    sa_handler: SigactionHandler = null,
    sa_mask: sigset_t = .{},
    sa_flags: c_int = 0,
    sa_restorer: ?*const fn () callconv(.c) void = null,
};

const long64 = @sizeOf(c_long) == 8;

pub const pthread_attr_t = extern struct {
    __u: extern union {
        __i: [if (long64) 14 else 9]c_int,
        __s: [if (long64) 7 else 9]c_ulong,
    },

    const su = @sizeOf(usize) / @sizeOf(c_int);
    pub inline fn _a_stacksize(a: *pthread_attr_t) *c_ulong {
        return &a.__u.__s[0];
    }
    pub inline fn _a_guardsize(a: *pthread_attr_t) *c_ulong {
        return &a.__u.__s[1];
    }
    pub inline fn _a_stackaddr(a: *pthread_attr_t) *c_ulong {
        return &a.__u.__s[2];
    }
    pub inline fn _a_detach(a: *pthread_attr_t) *c_int {
        return &a.__u.__i[3 * su + 0];
    }
    pub inline fn _a_sched(a: *pthread_attr_t) *c_int {
        return &a.__u.__i[3 * su + 1];
    }
    pub inline fn _a_policy(a: *pthread_attr_t) *c_int {
        return &a.__u.__i[3 * su + 2];
    }
    pub inline fn _a_prio(a: *pthread_attr_t) *c_int {
        return &a.__u.__i[3 * su + 3];
    }
};

/// Also `mtx_t`.
pub const pthread_mutex_t = extern struct {
    __u: extern union {
        __i: [if (long64) 10 else 6]c_int,
        __p: [if (long64) 5 else 6]?*anyopaque,
    },

    pub inline fn _m_type(m: *pthread_mutex_t) *c_int {
        return &m.__u.__i[0];
    }
    pub inline fn _m_lock(m: *pthread_mutex_t) *c_int {
        return &m.__u.__i[1];
    }
    pub inline fn _m_waiters(m: *pthread_mutex_t) *c_int {
        return &m.__u.__i[2];
    }
    pub inline fn _m_prev(m: *pthread_mutex_t) *?*anyopaque {
        return &m.__u.__p[3];
    }
    pub inline fn _m_next(m: *pthread_mutex_t) *?*anyopaque {
        return &m.__u.__p[4];
    }
    pub inline fn _m_count(m: *pthread_mutex_t) *c_int {
        return &m.__u.__i[5];
    }
};

/// Also `cnd_t`.
pub const pthread_cond_t = extern struct {
    __u: extern union {
        __i: [12]c_int,
        __p: [12 * @sizeOf(c_int) / @sizeOf(usize)]?*anyopaque,
    },

    pub inline fn _c_shared(c: *pthread_cond_t) *?*anyopaque {
        return &c.__u.__p[0];
    }
    pub inline fn _c_seq(c: *pthread_cond_t) *c_int {
        return &c.__u.__i[2];
    }
    pub inline fn _c_waiters(c: *pthread_cond_t) *c_int {
        return &c.__u.__i[3];
    }
    pub inline fn _c_clock(c: *pthread_cond_t) *c_int {
        return &c.__u.__i[4];
    }
    pub inline fn _c_lock(c: *pthread_cond_t) *c_int {
        return &c.__u.__i[8];
    }
    pub inline fn _c_head(c: *pthread_cond_t) *?*anyopaque {
        return &c.__u.__p[1];
    }
    pub inline fn _c_tail(c: *pthread_cond_t) *?*anyopaque {
        return &c.__u.__p[5];
    }
};

pub const pthread_rwlock_t = extern struct {
    __u: extern union {
        __i: [if (long64) 14 else 8]c_int,
        __p: [if (long64) 7 else 8]?*anyopaque,
    },

    pub inline fn _rw_lock(rw: *pthread_rwlock_t) *c_int {
        return &rw.__u.__i[0];
    }
    pub inline fn _rw_waiters(rw: *pthread_rwlock_t) *c_int {
        return &rw.__u.__i[1];
    }
    pub inline fn _rw_shared(rw: *pthread_rwlock_t) *c_int {
        return &rw.__u.__i[2];
    }
};

pub const pthread_barrier_t = extern struct {
    __u: extern union {
        __i: [if (long64) 8 else 5]c_int,
        __p: [if (long64) 4 else 5]?*anyopaque,
    },

    pub inline fn _b_lock(b: *pthread_barrier_t) *c_int {
        return &b.__u.__i[0];
    }
    pub inline fn _b_waiters(b: *pthread_barrier_t) *c_int {
        return &b.__u.__i[1];
    }
    pub inline fn _b_limit(b: *pthread_barrier_t) *c_int {
        return &b.__u.__i[2];
    }
    pub inline fn _b_count(b: *pthread_barrier_t) *c_int {
        return &b.__u.__i[3];
    }
    pub inline fn _b_waiters2(b: *pthread_barrier_t) *c_int {
        return &b.__u.__i[4];
    }
    pub inline fn _b_inst(b: *pthread_barrier_t) *?*anyopaque {
        return &b.__u.__p[3];
    }
};

pub const pthread_mutexattr_t = extern struct { __attr: c_uint };
pub const pthread_condattr_t = extern struct { __attr: c_uint };
pub const pthread_barrierattr_t = extern struct { __attr: c_uint };
pub const pthread_rwlockattr_t = extern struct { __attr: [2]c_uint };
pub const pthread_once_t = c_int;
pub const pthread_key_t = c_uint;
pub const sem_t = extern struct { __val: [4 * @sizeOf(c_long) / @sizeOf(c_int)]c_int };

pub const LOCALE_NAME_MAX = 23;
pub const struct___locale_map = extern struct {
    map: ?*const anyopaque,
    map_size: usize,
    name: [LOCALE_NAME_MAX + 1]u8,
    next: ?*const struct___locale_map,
};
pub const struct___locale_struct = extern struct {
    cat: [6]?*const struct___locale_map = @splat(null),
};
pub const locale_t = ?*struct___locale_struct;

/// `FILE`
pub const struct__IO_FILE = extern struct {
    flags: c_uint,
    rpos: ?[*]u8,
    rend: ?[*]u8,
    close: ?*const fn (*struct__IO_FILE) callconv(.c) c_int,
    wend: ?[*]u8,
    wpos: ?[*]u8,
    mustbezero_1: ?[*]u8,
    wbase: ?[*]u8,
    read: ?*const fn (*struct__IO_FILE, [*]u8, usize) callconv(.c) usize,
    write: ?*const fn (*struct__IO_FILE, [*]const u8, usize) callconv(.c) usize,
    seek: ?*const fn (*struct__IO_FILE, i64, c_int) callconv(.c) i64,
    buf: ?[*]u8,
    buf_size: usize,
    prev: ?*struct__IO_FILE,
    next: ?*struct__IO_FILE,
    fd: c_int,
    pipe_pid: c_int,
    lockcount: c_long,
    mode: c_int,
    lock: c_int,
    lbf: c_int,
    cookie: ?*anyopaque,
    off: i64,
    getln_buf: ?[*]u8,
    mustbezero_2: ?*anyopaque,
    shend: ?[*]u8,
    shlim: i64,
    shcnt: i64,
    prev_locked: ?*struct__IO_FILE,
    next_locked: ?*struct__IO_FILE,
    locale: locale_t,
};
pub const FILE = struct__IO_FILE;

// ------------------------------------------------------------------------ The state of the library

pub const struct_tls_module = extern struct {
    next: ?*struct_tls_module = null,
    image: ?[*]const u8 = null,
    len: usize = 0,
    size: usize = 0,
    @"align": usize = 0,
    offset: usize = 0,
};

pub const struct___libc = extern struct {
    can_do_threads: u8 = 0,
    threaded: u8 = 0,
    secure: u8 = 0,
    /// 1: take locks. 0: there is one thread. -1: there was one again, and the next lock sees it.
    need_locks: i8 = 0,
    threads_minus_1: c_int = 0,
    auxv: [*]usize = undefined,
    tls_head: ?*struct_tls_module = null,
    tls_size: usize = 0,
    tls_align: usize = 0,
    tls_cnt: usize = 0,
    page_size: usize = 0,
    global_locale: struct___locale_struct = .{},
};

pub var __libc: struct___libc = .{ .auxv = @constCast(&no_auxv) };
const no_auxv: [2]usize = .{ 0, 0 };

pub var __hwcap: usize = 0;
pub var __progname: ?[*:0]u8 = null;
pub var __progname_full: ?[*:0]u8 = null;
pub const __libc_version: [5:0]u8 = "1.2.5".*;

/// On x86, the function that programs call for a system call. The kernel's is faster.
pub var __sysinfo: ?*const anyopaque = if (arch == .x86) @ptrCast(&int80) else null;

fn int80() callconv(.naked) void {
    asm volatile (
        \\ int $128
        \\ ret
    );
}

// ---------------------------------------------------------------------------------- A thread

/// Where the thread-local variables are: above the thread pointer, with this description below
/// it; or below the thread pointer, which is the address of the description.
pub const TLS_ABOVE_TP = switch (arch) {
    .x86, .x86_64, .s390x, .hexagon => false,
    else => true,
};
/// Bytes between the thread pointer and the first variable, which the processor's ABI reserves.
pub const GAP_ABOVE_TP: usize = if (arch.isAarch64()) 16 else if (arch.isArm()) 8 else 0;
/// The thread pointer is so far behind the end of the description.
pub const TP_OFFSET: usize = if (arch.isMips() or arch.isPowerpc() or arch == .m68k) 0x7000 else 0;
/// The entries of the vector for dynamic access are so far behind the start of a module's block.
pub const DTP_OFFSET: usize = if (arch.isMips() or arch.isPowerpc() or arch == .m68k)
    0x8000
else if (arch.isRiscv())
    0x800
else
    0;
pub const tls_mod_off_t = if (is_x32) u64 else usize;

/// What `pthread_cleanup_push` puts on the stack of the program.
pub const struct___ptcb = extern struct {
    __f: ?*const fn (?*anyopaque) callconv(.c) void,
    __x: ?*anyopaque,
    __next: ?*struct___ptcb,
};

pub const DT_EXITED = 0;
pub const DT_EXITING = 1;
pub const DT_JOINABLE = 2;
pub const DT_DETACHED = 3;

const below = if (TLS_ABOVE_TP) 0 else 1;
const above = if (TLS_ABOVE_TP) 1 else 0;

/// `struct pthread`. Programs, compilers and the kernel know the places of some fields: of those
/// before `tid` from the start, of those behind `stdio_locks` from the end.
pub const struct_pthread = extern struct {
    self: *struct_pthread,
    dtv_below: [below][*]usize,
    /// Of the list of all threads, which is a ring.
    prev: *struct_pthread,
    next: *struct_pthread,
    sysinfo: usize,
    canary_pad: [if (is_x32) 1 else 0]usize,
    canary_below: [below]usize,

    tid: c_int,
    errno_val: c_int,
    detach_state: c_int,
    cancel: c_int,
    canceldisable: u8,
    cancelasync: u8,
    flags: Flags,
    map_base: ?[*]u8,
    map_size: usize,
    stack: ?*anyopaque,
    stack_size: usize,
    guard_size: usize,
    result: ?*anyopaque,
    cancelbuf: ?*struct___ptcb,
    tsd: [*]?*anyopaque,
    robust_list: extern struct {
        head: ?*anyopaque,
        off: c_long,
        pending: ?*anyopaque,
    },
    h_errno_val: c_int,
    timer_id: c_int,
    locale: locale_t,
    killlock: [1]c_int,
    dlerror_buf: ?[*:0]u8,
    stdio_locks: ?*anyopaque,

    canary_above: [above]usize,
    dtv_above: [above][*]usize,

    pub const Flags = if (big_endian) bitpack struct(u8) {
        _: u6 = 0,
        dlerror_flag: bool = false,
        tsd_used: bool = false,
    } else bitpack struct(u8) {
        tsd_used: bool = false,
        dlerror_flag: bool = false,
        _: u6 = 0,
    };

    pub inline fn dtv(td: *struct_pthread) *[*]usize {
        return if (TLS_ABOVE_TP) &td.dtv_above[0] else &td.dtv_below[0];
    }
    pub inline fn canary(td: *struct_pthread) *usize {
        return if (TLS_ABOVE_TP) &td.canary_above[0] else &td.canary_below[0];
    }
    /// What the thread pointer is for this description.
    pub inline fn tp(td: *struct_pthread) usize {
        return if (TLS_ABOVE_TP) @intFromPtr(td) + @sizeOf(struct_pthread) + TP_OFFSET else @intFromPtr(td);
    }
};
pub const pthread_t = *struct_pthread;

comptime {
    // These places are known to compilers (the canary), to the kernel (`sysinfo`) and to the
    // assembly of thread-local access (`dtv`).
    const S = struct_pthread;
    const w = @sizeOf(usize);
    if (TLS_ABOVE_TP) {
        std.safety.assert(@sizeOf(S) - @offsetOf(S, "dtv_above") == w);
        std.safety.assert(@sizeOf(S) - @offsetOf(S, "canary_above") == 2 * w);
    } else {
        std.safety.assert(@offsetOf(S, "dtv_below") == w);
        std.safety.assert(@offsetOf(S, "sysinfo") == 4 * w);
        std.safety.assert(@offsetOf(S, "canary_below") == if (is_x32) 24 else 5 * w);
    }
}

/// ARM has the register since ARMv6K; before, the kernel keeps the value at a place of its own.
const arm_tp_register = arch.isArm() and
    (builtin.cpu.has(.arm, .v7) or (builtin.cpu.has(.arm, .v6k) and !arch.isThumb()));
/// A call through a register.
pub const arm_blx = if (arch.isArm() and builtin.cpu.has(.arm, .v5t)) "blx" else "mov lr, pc\nbx";

pub inline fn __get_tp() usize {
    return switch (arch) {
        .x86 => asm ("movl %%gs:0, %[ret]"
            : [ret] "=r" (-> usize),
        ),
        .x86_64 => if (is_x32) asm ("movl %%fs:0, %[ret]"
            : [ret] "=r" (-> usize),
        ) else asm ("movq %%fs:0, %[ret]"
            : [ret] "=r" (-> usize),
        ),
        .aarch64, .aarch64be => asm ("mrs %[ret], tpidr_el0"
            : [ret] "=r" (-> usize),
        ),
        .arm, .armeb, .thumb, .thumbeb => if (arm_tp_register) asm ("mrc p15, 0, %[ret], c13, c0, 3"
            : [ret] "=r" (-> usize),
        ) else asm (arm_blx ++ " %[f]"
            : [ret] "={r0}" (-> usize),
            : [f] "{r3}" (@import("thread/arm.sig").__a_gettp_ptr),
            : .{ .lr = true, .cpsr = true }),
        .hexagon => asm ("%[ret] = ugp"
            : [ret] "=r" (-> usize),
        ),
        .loongarch32, .loongarch64 => asm ("move %[ret], $tp"
            : [ret] "=r" (-> usize),
        ),
        .m68k => @as(usize, linux.syscall0(.get_thread_area)),
        .powerpc, .powerpcle => asm ("mr %[ret], 2"
            : [ret] "=r" (-> usize),
        ),
        .powerpc64, .powerpc64le => asm ("mr %[ret], 13"
            : [ret] "=r" (-> usize),
        ),
        .riscv32, .riscv64 => asm volatile ("mv %[ret], tp"
            : [ret] "=r" (-> usize),
        ),
        .s390x => asm (
            \\ ear %[ret], %%a0
            \\ sllg %[ret], %[ret], 32
            \\ ear %[ret], %%a1
            : [ret] "=r" (-> usize),
        ),
        // rdhwr $3, $29. Older kernels do it in this register only, for processors without it.
        else => if (comptime arch.isMips()) asm (".word 0x7c03e83b"
            : [ret] "={$3}" (-> usize),
        ) else @compileError("no thread pointer for this processor"),
    };
}

pub inline fn __pthread_self() pthread_t {
    const tp = __get_tp();
    return @ptrFromInt(if (TLS_ABOVE_TP) tp - @sizeOf(struct_pthread) - TP_OFFSET else tp);
}

/// `CURRENT_LOCALE`
pub inline fn currentLocale() *struct___locale_struct {
    return __pthread_self().locale.?;
}

pub const PTHREAD_CANCEL_ENABLE = 0;
pub const PTHREAD_CANCEL_DISABLE = 1;
pub const PTHREAD_CANCEL_MASKED = 2;
pub const DEFAULT_STACK_SIZE = 131072;
pub const DEFAULT_GUARD_SIZE = 8192;
pub const DEFAULT_STACK_MAX = 8 << 20;
pub const DEFAULT_GUARD_MAX = 1 << 20;
/// Instead of attributes: the thread is one of C11, whose function returns an `int`.
pub const __ATTRP_C11_THREAD: *const anyopaque = @ptrFromInt(~@as(usize, 0));

// ------------------------------------------------------------------------------- System calls

/// The number of a call that only some processors have.
pub fn sysNumber(comptime name: []const u8) ?linux.SYS {
    return if (@hasField(linux.SYS, name)) @field(linux.SYS, name) else null;
}

/// A time that the kernel's `long` can hold, with 32 bits.
pub inline fn fits32(t: time_t) bool {
    return t == @as(i32, @truncate(t));
}
/// The nearest such time.
pub inline fn clamp32(t: time_t) c_long {
    return if (fits32(t)) @as(i32, @truncate(t)) else if (t < 0) std.math.minInt(i32) else std.math.maxInt(i32);
}

/// Like C's conversion to `syscall_arg_t`. Where that is longer than `long`, a value with 64 bits
/// goes as it is, and a shorter one as musl extends it there.
pub inline fn scc(x: anytype) linux.syscall_arg_t {
    return switch (@typeInfo(@TypeOf(x))) {
        .comptime_int => if (x < 0) scc(@as(isize, x)) else x,
        .int => |int| if (int.bits > @bitSizeOf(usize))
            @bitCast(x)
        else if (int.signedness == .signed) blk: {
            const long: isize = x;
            break :blk if (is_x32) @as(usize, @bitCast(long)) else @bitCast(@as(@Int(.signed, @bitSizeOf(linux.syscall_arg_t)), long));
        } else x,
        .bool => @intFromBool(x),
        .null => 0,
        .pointer, .optional => @intFromPtr(x),
        else => @compileError("not an argument of a system call"),
    };
}

/// `__syscall`: a result between -4095 and -1 is an error.
pub inline fn __syscall(nr: linux.SYS, args: anytype) isize {
    const r: usize = @truncate(switch (args.len) {
        0 => @call(.always_inline, linux.syscall0, .{nr}),
        1 => @call(.always_inline, linux.syscall1, .{ nr, scc(args[0]) }),
        2 => @call(.always_inline, linux.syscall2, .{ nr, scc(args[0]), scc(args[1]) }),
        3 => @call(.always_inline, linux.syscall3, .{ nr, scc(args[0]), scc(args[1]), scc(args[2]) }),
        4 => @call(.always_inline, linux.syscall4, .{ nr, scc(args[0]), scc(args[1]), scc(args[2]), scc(args[3]) }),
        5 => @call(.always_inline, linux.syscall5, .{ nr, scc(args[0]), scc(args[1]), scc(args[2]), scc(args[3]), scc(args[4]) }),
        6 => @call(.always_inline, linux.syscall6, .{ nr, scc(args[0]), scc(args[1]), scc(args[2]), scc(args[3]), scc(args[4]), scc(args[5]) }),
        else => @compileError("too many arguments"),
    });
    return @bitCast(r);
}

/// `syscall`: sets `errno`, and returns -1 then.
pub inline fn syscall(nr: linux.SYS, args: anytype) isize {
    return ret(__syscall(nr, args));
}

/// `__syscall_cp`: like `__syscall`, but the thread can be cancelled in it. Then the call did
/// nothing yet. The result may be `-ECANCELED`.
pub inline fn syscall_cp_raw(nr: linux.SYS, args: anytype) isize {
    const f = @import("thread/cancel.sig").__syscall_cp;
    const n: linux.syscall_arg_t = @intCast(@backingInt(nr));
    return switch (args.len) {
        0 => f(n, 0, 0, 0, 0, 0, 0),
        1 => f(n, scc(args[0]), 0, 0, 0, 0, 0),
        2 => f(n, scc(args[0]), scc(args[1]), 0, 0, 0, 0),
        3 => f(n, scc(args[0]), scc(args[1]), scc(args[2]), 0, 0, 0),
        4 => f(n, scc(args[0]), scc(args[1]), scc(args[2]), scc(args[3]), 0, 0),
        5 => f(n, scc(args[0]), scc(args[1]), scc(args[2]), scc(args[3]), scc(args[4]), 0),
        6 => f(n, scc(args[0]), scc(args[1]), scc(args[2]), scc(args[3]), scc(args[4]), scc(args[5])),
        else => @compileError("too many arguments"),
    };
}

/// `syscall_cp`: a cancellation point that sets `errno`.
pub inline fn syscall_cp(nr: linux.SYS, args: anytype) isize {
    return ret(syscall_cp_raw(nr, args));
}

/// `__syscall_ret`
pub fn ret(r: isize) isize {
    if (r < 0 and r > -4096) {
        @branchHint(.unlikely);
        setErrno(@intCast(-r));
        return -1;
    }
    return r;
}

/// The number of an error.
pub inline fn no(comptime e: E) c_int {
    return @backingInt(e);
}
/// As a system call returns it.
pub inline fn neg(comptime e: E) isize {
    return -@as(isize, @backingInt(e));
}
pub inline fn setErrno(e: c_int) void {
    std.c._errno().* = e;
}
pub inline fn getErrno() c_int {
    return std.c._errno().*;
}
/// Sets `errno`; for `return fail(.INVAL);`.
pub fn fail(comptime e: E) c_int {
    setErrno(no(e));
    return -1;
}

pub fn __syscall_ret(r: c_ulong) callconv(.c) c_long {
    return @intCast(ret(@bitCast(@as(usize, r))));
}

// --------------------------------------------------------------------------------- Atomics

/// Most processors take the exclusive store of one place and a later load of another out of
/// order, even if the operation is sequentially consistent. musl's operations are full barriers.
const weak_end = arch.isAarch64();
/// ARM before version 6 (Thumb: 6T2) changes memory with the functions of `thread/arm.sig`.
const arm_cas_function = arch.isArm() and
    !builtin.cpu.has(.arm, .v7) and !builtin.cpu.has(.arm, .v6t2) and
    (arch.isThumb() or !builtin.cpu.has(.arm, .v6));

pub inline fn a_barrier() void {
    switch (arch) {
        .x86, .x86_64 => asm volatile (""
            :
            :
            : .{ .memory = true }),
        .aarch64, .aarch64be => asm volatile ("dmb ish"
            :
            :
            : .{ .memory = true }),
        .arm, .armeb, .thumb, .thumbeb => if (comptime builtin.cpu.has(.arm, .v7)) asm volatile ("dmb ish"
            :
            :
            : .{ .memory = true }) else asm volatile (arm_blx ++ " %[f]"
            :
            : [f] "{r3}" (@import("thread/arm.sig").__a_barrier_ptr),
            : .{ .memory = true, .lr = true, .r12 = true, .cpsr = true }),
        .hexagon => asm volatile ("barrier"
            :
            :
            : .{ .memory = true }),
        .loongarch32, .loongarch64 => asm volatile ("dbar 0"
            :
            :
            : .{ .memory = true }),
        // A compare-and-swap is one.
        .m68k => {
            var x: c_int = 0;
            _ = @cmpxchgStrong(c_int, &x, 0, 0, .seq_cst, .seq_cst);
        },
        .powerpc, .powerpcle, .powerpc64, .powerpc64le => asm volatile ("sync"
            :
            :
            : .{ .memory = true }),
        .riscv32, .riscv64 => asm volatile ("fence rw, rw"
            :
            :
            : .{ .memory = true }),
        .s390x => asm volatile ("bcr 15, 0"
            :
            :
            : .{ .memory = true }),
        else => if (comptime arch.isMips()) asm volatile ("sync"
            :
            :
            : .{ .memory = true }) else @compileError("no barrier for this processor"),
    }
}

/// Returns what was there.
pub inline fn a_cas(p: *c_int, t: c_int, s: c_int) c_int {
    if (arm_cas_function) return armCas(p, t, s);
    const old = @cmpxchgStrong(c_int, p, t, s, .seq_cst, .seq_cst) orelse t;
    if (weak_end) a_barrier();
    return old;
}
pub inline fn a_cas_p(p: *?*anyopaque, t: ?*anyopaque, s: ?*anyopaque) ?*anyopaque {
    if (arm_cas_function) return @ptrFromInt(@as(usize, @bitCast(armCas(@ptrCast(p), @bitCast(@intFromPtr(t)), @bitCast(@intFromPtr(s))))));
    const old = @cmpxchgStrong(?*anyopaque, p, t, s, .seq_cst, .seq_cst) orelse t;
    if (weak_end) a_barrier();
    return old;
}
inline fn rmw(p: *c_int, comptime op: std.builtin.AtomicRmwOp, v: c_int) c_int {
    if (arm_cas_function) {
        while (true) {
            const old = a_load(p);
            const new = switch (op) {
                .Xchg => v,
                .Add => old +% v,
                .And => old & v,
                .Or => old | v,
                else => comptime unreachable,
            };
            if (armCas(p, old, new) == old) return old;
        }
    }
    const old = @atomicRmw(c_int, p, op, v, .seq_cst);
    if (weak_end) a_barrier();
    return old;
}
pub inline fn a_swap(p: *c_int, v: c_int) c_int {
    return rmw(p, .Xchg, v);
}
pub inline fn a_fetch_add(p: *c_int, v: c_int) c_int {
    return rmw(p, .Add, v);
}
pub inline fn a_fetch_and(p: *c_int, v: c_int) c_int {
    return rmw(p, .And, v);
}
pub inline fn a_fetch_or(p: *c_int, v: c_int) c_int {
    return rmw(p, .Or, v);
}
pub inline fn a_and(p: *c_int, v: c_int) void {
    _ = rmw(p, .And, v);
}
pub inline fn a_or(p: *c_int, v: c_int) void {
    _ = rmw(p, .Or, v);
}
pub inline fn a_inc(p: *c_int) void {
    _ = rmw(p, .Add, 1);
}
pub inline fn a_dec(p: *c_int) void {
    _ = rmw(p, .Add, -1);
}
/// A store with a full barrier on both sides.
pub inline fn a_store(p: *c_int, v: c_int) void {
    switch (arch) {
        .x86, .x86_64, .s390x => @atomicStore(c_int, p, v, .seq_cst),
        else => {
            a_barrier();
            @atomicStore(c_int, p, v, .monotonic);
            a_barrier();
        },
    }
}
/// What C does with a `volatile int`.
pub inline fn a_load(p: *const c_int) c_int {
    return @atomicLoad(c_int, p, .monotonic);
}
pub inline fn a_set(p: *c_int, v: c_int) void {
    @atomicStore(c_int, p, v, .monotonic);
}
pub inline fn loadPtr(p: *const ?*anyopaque) ?*anyopaque {
    return @atomicLoad(?*anyopaque, p, .monotonic);
}
pub inline fn storePtr(p: *?*anyopaque, v: ?*anyopaque) void {
    @atomicStore(?*anyopaque, p, v, .monotonic);
}
pub inline fn a_spin() void {
    switch (arch) {
        .x86, .x86_64 => asm volatile ("pause"
            :
            :
            : .{ .memory = true }),
        else => a_barrier(),
    }
}
pub inline fn a_crash() noreturn {
    @trap();
}

fn armCas(p: *c_int, t: c_int, s: c_int) c_int {
    while (true) {
        // The functions change none of r1, r2; 0 means that it was stored.
        const r = asm volatile (arm_blx ++ " %[f]"
            : [r] "={r0}" (-> c_int),
            : [f] "{r3}" (@import("thread/arm.sig").__a_cas_ptr),
              [t] "{r0}" (t),
              [s] "{r1}" (s),
              [p] "{r2}" (p),
            : .{ .memory = true, .lr = true, .r3 = true, .r12 = true, .cpsr = true });
        if (r == 0) return t;
        const old = a_load(p);
        if (old != t) return old;
    }
}

// ---------------------------------------------------------------------------------- Futex

pub const FUTEX_WAIT = 0;
pub const FUTEX_WAKE = 1;
pub const FUTEX_REQUEUE = 3;
pub const FUTEX_LOCK_PI = 6;
pub const FUTEX_UNLOCK_PI = 7;
pub const FUTEX_PRIVATE = 128;

/// With a time it is that of the kernel's `long`, if there are two.
pub const SYS_futex: linux.SYS = if (@hasField(linux.SYS, "futex")) .futex else .futex_time64;

/// `priv` is not 0: only this process waits there. A negative `cnt` wakes all.
pub inline fn __wake(addr: *const anyopaque, cnt: c_int, priv: c_int) void {
    const n: c_int = if (cnt < 0) std.math.maxInt(c_int) else cnt;
    const flag: c_int = if (priv != 0) FUTEX_PRIVATE else 0;
    if (__syscall(SYS_futex, .{ addr, FUTEX_WAKE | flag, n }) == neg(.NOSYS))
        _ = __syscall(SYS_futex, .{ addr, @as(c_int, FUTEX_WAKE), n });
}
/// Returns when it was woken, when `addr` has another value than `val`, and for signals.
pub inline fn __futexwait(addr: *const anyopaque, val: c_int, priv: c_int) void {
    const flag: c_int = if (priv != 0) FUTEX_PRIVATE else 0;
    if (__syscall(SYS_futex, .{ addr, FUTEX_WAIT | flag, val, 0 }) == neg(.NOSYS))
        _ = __syscall(SYS_futex, .{ addr, @as(c_int, FUTEX_WAIT), val, 0 });
}

// ------------------------------------------------------------------- Functions of other files

const lock_file = @import("thread/lock.sig");
pub const __lock = lock_file.__lock;
pub const __unlock = lock_file.__unlock;
pub const __wait = lock_file.__wait;
pub const __timedwait = lock_file.__timedwait;
pub const __timedwait_cp = lock_file.__timedwait_cp;
pub const __vm_wait = lock_file.__vm_wait;
pub const __vm_lock = lock_file.__vm_lock;
pub const __vm_unlock = lock_file.__vm_unlock;
pub const __futex4 = lock_file.__futex4;
pub const __tl_lock = @import("thread/create.sig").__tl_lock;
pub const __tl_unlock = @import("thread/create.sig").__tl_unlock;
pub const __synccall = @import("thread/synccall.sig").__synccall;
pub const __testcancel = @import("thread/cancel.sig").__testcancel;
pub const __pthread_setcancelstate = @import("thread/cancel.sig").__pthread_setcancelstate;
pub const __clone = @import("thread/arch.sig").__clone;
pub const __block_all_sigs = @import("signal.sig").__block_all_sigs;
pub const __block_app_sigs = @import("signal.sig").__block_app_sigs;
pub const __restore_sigs = @import("signal.sig").__restore_sigs;
pub const __libc_sigaction = @import("signal.sig").__libc_sigaction;

// ------------------------------------------------------------------------------ Small functions

/// Writes `/proc/self/fd/` and the number. `buf` has room for 15 + 3 * sizeof(int) bytes.
pub fn __procfdname(buf: [*]u8, fd: c_uint) callconv(.c) void {
    const start = "/proc/self/fd/";
    for (start, buf) |ch, *to| to.* = ch;
    var end: usize = start.len + 1;
    var left = fd / 10;
    while (left != 0) : (left /= 10) end += 1;
    buf[end] = 0;
    left = fd;
    while (end > start.len) : (left /= 10) {
        end -= 1;
        buf[end] = @intCast('0' + left % 10);
    }
}

/// A function that the kernel maps into the process.
pub fn __vdsosym(vername: [*:0]const u8, name: [*:0]const u8) callconv(.c) ?*anyopaque {
    const auxv = __libc.auxv;
    var i: usize = 0;
    while (auxv[i] != elf.AT.SYSINFO_EHDR) : (i += 2) if (auxv[i] == 0) return null;
    const start = auxv[i + 1];
    if (start == 0) return null;

    const eh: *const elf.ElfN.Ehdr = @ptrFromInt(start);
    var dynv: ?[*]const usize = null;
    var base: usize = ~@as(usize, 0);
    i = 0;
    while (i < eh.phnum) : (i += 1) {
        const ph: *const elf.ElfN.Phdr = @ptrFromInt(start + @as(usize, @intCast(eh.phoff)) + i * eh.phentsize);
        switch (ph.type) {
            .LOAD => base = start +% @as(usize, @intCast(ph.offset)) -% @as(usize, @intCast(ph.vaddr)),
            .DYNAMIC => dynv = @ptrFromInt(start + @as(usize, @intCast(ph.offset))),
            else => {},
        }
    }
    const dyn = dynv orelse return null;
    if (base == ~@as(usize, 0)) return null;

    var strings: ?[*]const u8 = null;
    var syms: ?[*]const elf.ElfN.Sym = null;
    var hashtab: ?[*]const linux.Elf_Symndx = null;
    var versym: ?[*]const u16 = null;
    var verdef: ?[*]const u8 = null;
    i = 0;
    while (dyn[i] != 0) : (i += 2) {
        const p = base +% dyn[i + 1];
        switch (dyn[i]) {
            elf.DT_STRTAB => strings = @ptrFromInt(p),
            elf.DT_SYMTAB => syms = @ptrFromInt(p),
            elf.DT_HASH => hashtab = @ptrFromInt(p),
            elf.DT_VERSYM => versym = @ptrFromInt(p),
            elf.DT_VERDEF => verdef = @ptrFromInt(p),
            else => {},
        }
    }
    const str = strings orelse return null;
    const sym = syms orelse return null;
    const hash = hashtab orelse return null;

    i = 0;
    while (i < hash[1]) : (i += 1) {
        const s = sym[i];
        switch (@backingInt(s.info.type)) {
            0, 1, 2, 5 => {}, // none, object, function, common
            else => continue,
        }
        switch (@backingInt(s.info.bind)) {
            1, 2, 10 => {}, // global, weak, unique
            else => continue,
        }
        if (s.shndx == 0) continue;
        if (!sameText(name, @ptrCast(str + s.name))) continue;
        if (versym) |v| if (verdef) |d| if (!sameVersion(d, v[i], vername, str)) continue;
        return @ptrFromInt(base +% @as(usize, @intCast(s.value)));
    }
    return null;
}

fn sameVersion(first: [*]const u8, index: u16, vername: [*:0]const u8, strings: [*]const u8) bool {
    // version, flags, index, count: 2 bytes each; then hash, aux, next: 4 bytes each.
    const Verdef = extern struct { version: u16, flags: u16, ndx: u16, cnt: u16, hash: u32, aux: u32, next: u32 };
    var at = first;
    while (true) {
        const def: *const Verdef = @ptrCast(@alignCast(at));
        if (def.flags & elf.VER_FLG_BASE == 0 and def.ndx & 0x7fff == index & 0x7fff) {
            const name: *const u32 = @ptrCast(@alignCast(at + def.aux));
            return sameText(vername, @ptrCast(strings + name.*));
        }
        if (def.next == 0) return false;
        at += def.next;
    }
}

pub fn sameText(a: [*:0]const u8, b: [*:0]const u8) bool {
    var i: usize = 0;
    while (a[i] == b[i]) : (i += 1) if (a[i] == 0) return true;
    return false;
}

/// Memory with zeros, or null. Without `readable` nobody may touch it yet.
pub fn mapMemory(len: usize, readable: bool) ?[*]u8 {
    const r = linux.mmap(null, len, .{ .READ = readable, .WRITE = readable }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    return if (r > ~@as(usize, 0) - 4095) null else @ptrFromInt(r);
}
/// `munmap`, which waits for threads that are about to use some memory.
pub fn unmapMemory(p: *anyopaque, len: usize) void {
    __vm_wait();
    _ = __syscall(.munmap, .{ p, len });
}

/// The part of `siginfo_t` that is about a process or its child.
pub const child_siginfo = extern struct {
    si_signo: c_int = 0,
    /// On MIPS the code is first.
    second: c_int = 0,
    third: c_int = 0,
    pad: [if (long64) 1 else 0]c_int = @splat(0),
    si_pid: c_int = 0,
    si_uid: c_uint = 0,
    si_status: c_int = 0,
    rest: [128 - @as(usize, if (long64) 28 else 24)]u8 align(4) = undefined,

    pub inline fn si_code(info: *const child_siginfo) c_int {
        return if (arch.isMips()) info.second else info.third;
    }
};

/// Newer processors have no `wait4`. Programs of the library call this instead, and get its result.
pub fn __emulate_wait4(pid: c_int, status: ?*c_int, options: c_int, kru: ?*anyopaque, cp: c_int) callconv(.c) c_long {
    const WEXITED = 4;
    const kind: c_int, const id: c_int = if (pid < -1)
        .{ 2, -pid }
    else if (pid == -1)
        .{ 0, pid }
    else if (pid == 0)
        .{ 2, 0 }
    else
        .{ 1, pid };
    var info: child_siginfo = .{};
    const args = .{ kind, id, &info, options | WEXITED, kru };
    const r = if (cp != 0) syscall_cp_raw(.waitid, args) else __syscall(.waitid, args);
    if (r < 0) return @intCast(r);
    if (info.si_pid != 0) if (status) |to| {
        const st = info.si_status;
        to.* = switch (info.si_code()) {
            6 => 0xffff, // continued
            3 => (st & 0x7f) | 0x80, // killed, with a core file
            1 => (st & 0xff) << 8, // exited
            2 => st & 0x7f, // killed
            // Stopped or trapped. The high bits can have a value of ptrace, which stays.
            4, 5 => (st << 8) +% 0x7f,
            else => 0,
        };
    };
    return info.si_pid;
}

test __procfdname {
    var buf: [32]u8 = undefined;
    __procfdname(&buf, 0);
    try std.testing.expectEqualStrings("/proc/self/fd/0", std.mem.sliceTo(&buf, 0));
    __procfdname(&buf, 10);
    try std.testing.expectEqualStrings("/proc/self/fd/10", std.mem.sliceTo(&buf, 0));
    __procfdname(&buf, 4294967295);
    try std.testing.expectEqualStrings("/proc/self/fd/4294967295", std.mem.sliceTo(&buf, 0));
}

test sameText {
    try std.testing.expect(sameText("LINUX_2.6", "LINUX_2.6"));
    try std.testing.expect(!sameText("LINUX_2.6", "LINUX_2.6.39"));
    try std.testing.expect(!sameText("LINUX_2.6.39", "LINUX_2.6"));
}

test "sizes of the types of programs" {
    const expectEqual = std.testing.expectEqual;
    try expectEqual(128, @sizeOf(sigset_t));
    try expectEqual(128, @sizeOf(child_siginfo));
    try expectEqual(48, @sizeOf(pthread_cond_t));
    try expectEqual(16, @sizeOf(timespec));
    try expectEqual(if (long64) 40 else 24, @sizeOf(pthread_mutex_t));
    try expectEqual(if (long64) 56 else 32, @sizeOf(pthread_rwlock_t));
    try expectEqual(if (long64) 56 else 36, @sizeOf(pthread_attr_t));
    try expectEqual(if (long64) 32 else 20, @sizeOf(pthread_barrier_t));
    try expectEqual(if (long64) 32 else 16, @sizeOf(sem_t));
}
