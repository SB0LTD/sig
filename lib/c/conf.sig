//! musl's `conf` folder: the limits and options of the system.

const builtin = @import("builtin");
const arch = builtin.cpu.arch;

const std = @import("std");

const symbol = @import("../c.sig").symbol;

const internal = @import("internal.sig");
const linux_functions = @import("linux.sig");
const sys = @import("sys/call.sig");

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&confstr, "confstr");
        symbol(&fpathconf, "fpathconf");
        symbol(&pathconf, "pathconf");
        symbol(&sysconf, "sysconf");
        symbol(&get_nprocs_conf, "get_nprocs_conf");
        symbol(&get_nprocs, "get_nprocs");
        symbol(&get_phys_pages, "get_phys_pages");
        symbol(&get_avphys_pages, "get_avphys_pages");
    }
}

fn confstr(name: c_int, buf: ?[*]u8, len: usize) callconv(.c) usize {
    const x: c_uint = @bitCast(name);
    const text: []const u8 = switch (x) {
        0 => "/bin:/usr/bin",
        // The environment and flags that programs need: none. The flags of POSIX V6 and V7.
        1, 5, 1116...1151 => "",
        else => {
            sys.setErrno(.INVAL);
            return 0;
        },
    };
    if (len != 0) {
        const n = @min(text.len, len - 1);
        @memcpy(buf.?[0..n], text[0..n]);
        buf.?[n] = 0;
    }
    return text.len + 1;
}

fn fpathconf(_: c_int, name: c_int) callconv(.c) c_long {
    return switch (name) {
        0 => 8, // _PC_LINK_MAX
        1, 2 => 255, // _PC_MAX_CANON, _PC_MAX_INPUT
        3 => 255, // _PC_NAME_MAX
        4 => 4096, // _PC_PATH_MAX
        5 => 4096, // _PC_PIPE_BUF
        6, 7 => 1, // _PC_CHOWN_RESTRICTED, _PC_NO_TRUNC
        8 => 0, // _PC_VDISABLE
        9 => 1, // _PC_SYNC_IO
        10, 11, 12 => -1, // _PC_ASYNC_IO, _PC_PRIO_IO, _PC_SOCK_MAXBUF
        13 => 64, // _PC_FILESIZEBITS
        // _PC_REC_INCR_XFER_SIZE, _PC_REC_MAX_XFER_SIZE, _PC_REC_MIN_XFER_SIZE,
        // _PC_REC_XFER_ALIGN, _PC_ALLOC_SIZE_MIN
        14...18 => 4096,
        19 => -1, // _PC_SYMLINK_MAX
        20 => 1, // _PC_2_SYMLINKS
        else => sys.fail(.INVAL),
    };
}

fn pathconf(_: [*:0]const u8, name: c_int) callconv(.c) c_long {
    return fpathconf(-1, name);
}

const posix_version = 200809;
const xopen_version = 700;

const signal_stack: struct { min: c_long, usual: c_long } = if (arch.isAarch64())
    .{ .min = 6144, .usual = 12288 }
else if (arch.isLoongarch())
    .{ .min = 4096, .usual = 16384 }
else if (arch.isPowerpc() or arch == .s390x)
    .{ .min = 4096, .usual = 10240 }
else
    .{ .min = 2048, .usual = 8192 };

pub fn sysconf(name: c_int) callconv(.c) c_long {
    const ilp32: c_long = if (sys.long32) 1 else -1;
    const no = -1;
    return switch (name) {
        0 => 131072, // _SC_ARG_MAX
        1 => resourceLimit(sys.RLIMIT.NPROC), // _SC_CHILD_MAX
        2 => 100, // _SC_CLK_TCK
        3 => 32, // _SC_NGROUPS_MAX
        4 => resourceLimit(sys.RLIMIT.NOFILE), // _SC_OPEN_MAX
        5 => no, // _SC_STREAM_MAX
        6 => 6, // _SC_TZNAME_MAX
        7, 8 => 1, // _SC_JOB_CONTROL, _SC_SAVED_IDS
        9 => posix_version, // _SC_REALTIME_SIGNALS
        10 => no, // _SC_PRIORITY_SCHEDULING
        11, 12 => posix_version, // _SC_TIMERS, _SC_ASYNCHRONOUS_IO
        13, 14 => no, // _SC_PRIORITIZED_IO, _SC_SYNCHRONIZED_IO
        // _SC_FSYNC, _SC_MAPPED_FILES, _SC_MEMLOCK, _SC_MEMLOCK_RANGE, _SC_MEMORY_PROTECTION,
        // _SC_MESSAGE_PASSING, _SC_SEMAPHORES, _SC_SHARED_MEMORY_OBJECTS
        15...22 => posix_version,
        23, 24 => no, // _SC_AIO_LISTIO_MAX, _SC_AIO_MAX
        25 => 0, // _SC_AIO_PRIO_DELTA_MAX
        26 => 0x7fffffff, // _SC_DELAYTIMER_MAX
        27 => no, // _SC_MQ_OPEN_MAX
        28 => 32768, // _SC_MQ_PRIO_MAX
        29 => posix_version, // _SC_VERSION
        30 => @intCast(internal.__libc.page_size), // _SC_PAGE_SIZE
        31 => internal._NSIG - 1 - 31 - 3, // _SC_RTSIG_MAX
        32 => 256, // _SC_SEM_NSEMS_MAX
        33 => 0x7fffffff, // _SC_SEM_VALUE_MAX
        34, 35 => no, // _SC_SIGQUEUE_MAX, _SC_TIMER_MAX
        36 => 99, // _SC_BC_BASE_MAX
        37 => 2048, // _SC_BC_DIM_MAX
        38 => 99, // _SC_BC_SCALE_MAX
        39 => 1000, // _SC_BC_STRING_MAX
        40 => 2, // _SC_COLL_WEIGHTS_MAX
        42, 43 => no, // _SC_EXPR_NEST_MAX, _SC_LINE_MAX
        44 => 255, // _SC_RE_DUP_MAX
        46, 47 => posix_version, // _SC_2_VERSION, _SC_2_C_BIND
        48...52 => no, // _SC_2_C_DEV to _SC_2_LOCALEDEF
        60 => 1024, // _SC_IOV_MAX
        67, 68 => posix_version, // _SC_THREADS, _SC_THREAD_SAFE_FUNCTIONS
        69, 70 => no, // _SC_GETGR_R_SIZE_MAX, _SC_GETPW_R_SIZE_MAX
        71 => 256, // _SC_LOGIN_NAME_MAX
        72 => 32, // _SC_TTY_NAME_MAX
        73 => 4, // _SC_THREAD_DESTRUCTOR_ITERATIONS
        74 => 128, // _SC_THREAD_KEYS_MAX
        75 => 2048, // _SC_THREAD_STACK_MIN
        76 => no, // _SC_THREAD_THREADS_MAX
        // _SC_THREAD_ATTR_STACKADDR, _SC_THREAD_ATTR_STACKSIZE, _SC_THREAD_PRIORITY_SCHEDULING
        77, 78, 79 => posix_version,
        80, 81 => no, // _SC_THREAD_PRIO_INHERIT, _SC_THREAD_PRIO_PROTECT
        82 => posix_version, // _SC_THREAD_PROCESS_SHARED
        83, 84 => processors(), // _SC_NPROCESSORS_CONF, _SC_NPROCESSORS_ONLN
        85, 86 => memoryPages(name == 86), // _SC_PHYS_PAGES, _SC_AVPHYS_PAGES
        87, 88 => no, // _SC_ATEXIT_MAX, _SC_PASS_MAX
        89, 90 => xopen_version, // _SC_XOPEN_VERSION, _SC_XOPEN_XCU_VERSION
        91 => 1, // _SC_XOPEN_UNIX
        92 => no, // _SC_XOPEN_CRYPT
        93, 94 => 1, // _SC_XOPEN_ENH_I18N, _SC_XOPEN_SHM
        // _SC_2_CHAR_TERM, _SC_2_UPE, _SC_XOPEN_XPG2, _SC_XOPEN_XPG3, _SC_XOPEN_XPG4
        95, 97...100 => no,
        109 => 20, // _SC_NZERO
        // _SC_XBS5_*, _SC_V6_* and _SC_V7_*: ILP32_OFF32, ILP32_OFFBIG, LP64_OFF64, LPBIG_OFFBIG
        125, 176, 237 => no,
        126, 177, 238 => ilp32,
        127, 178, 239 => -ilp32,
        128, 179, 240 => no,
        // _SC_XOPEN_LEGACY, _SC_XOPEN_REALTIME, _SC_XOPEN_REALTIME_THREADS
        129, 130, 131 => no,
        // _SC_ADVISORY_INFO, _SC_BARRIERS, _SC_CLOCK_SELECTION, _SC_CPUTIME, _SC_THREAD_CPUTIME,
        // _SC_MONOTONIC_CLOCK, _SC_READER_WRITER_LOCKS, _SC_SPIN_LOCKS
        132, 133, 137, 138, 139, 149, 153, 154 => posix_version,
        155, 157 => 1, // _SC_REGEXP, _SC_SHELL
        159 => posix_version, // _SC_SPAWN
        160, 161 => no, // _SC_SPORADIC_SERVER, _SC_THREAD_SPORADIC_SERVER
        164 => posix_version, // _SC_TIMEOUTS
        165, 168...172 => no, // _SC_TYPED_MEMORY_OBJECTS, _SC_2_PBS to _SC_2_PBS_TRACK
        173 => 40, // _SC_SYMLOOP_MAX
        174, 246 => 0, // _SC_STREAMS, _SC_XOPEN_STREAMS
        175 => no, // _SC_2_PBS_CHECKPOINT
        180 => 255, // _SC_HOST_NAME_MAX
        181...184 => no, // _SC_TRACE to _SC_TRACE_LOG
        235, 236 => posix_version, // _SC_IPV6, _SC_RAW_SOCKETS
        // _SC_SS_REPL_MAX, _SC_TRACE_*_MAX, _SC_THREAD_ROBUST_PRIO_INHERIT and _PROTECT
        241...245, 247, 248 => no,
        249 => minSignalStack(), // _SC_MINSIGSTKSZ
        250 => minSignalStack() + signal_stack.usual - signal_stack.min, // _SC_SIGSTKSZ
        else => sys.fail(.INVAL),
    };
}

fn resourceLimit(resource: c_int) c_long {
    var limit: sys.Rlimit = undefined;
    if (@import("misc.sig").getrlimit(resource, &limit) != 0 or limit.cur == sys.Rlimit.infinity) return -1;
    return std.math.cast(c_long, limit.cur) orelse std.math.maxInt(c_long);
}

fn processors() c_long {
    var set: [128]u8 = @splat(0);
    set[0] = 1;
    _ = sys.call(.sched_getaffinity, .{ 0, set.len, &set });
    var n: c_long = 0;
    for (set) |bits| n += @popCount(bits);
    return n;
}

fn memoryPages(available: bool) c_long {
    var info = std.mem.zeroes(sys.Sysinfo);
    _ = linux_functions.sysinfo(&info);
    const units: u64 = if (available) @as(u64, info.freeram) + info.bufferram else info.totalram;
    const pages = units *% @max(info.mem_unit, 1) / internal.__libc.page_size;
    return std.math.cast(c_long, pages) orelse std.math.maxInt(c_long);
}

/// Processors with large registers need more than C's constant; the system tells.
fn minSignalStack() c_long {
    const AT_MINSIGSTKSZ = 51;
    const auxv = internal.__libc.auxv;
    var i: usize = 0;
    while (auxv[i] != 0) : (i += 2) {
        if (auxv[i] == AT_MINSIGSTKSZ) return @max(@as(c_long, @bitCast(auxv[i + 1])), signal_stack.min);
    }
    return signal_stack.min;
}

fn get_nprocs_conf() callconv(.c) c_int {
    return @intCast(processors());
}

fn get_nprocs() callconv(.c) c_int {
    return @intCast(processors());
}

fn get_phys_pages() callconv(.c) c_long {
    return memoryPages(false);
}

fn get_avphys_pages() callconv(.c) c_long {
    return memoryPages(true);
}

test confstr {
    var buf: [6]u8 = undefined;
    try std.testing.expectEqual(14, confstr(0, &buf, buf.len));
    try std.testing.expectEqualStrings("/bin:", std.mem.sliceTo(&buf, 0));
    try std.testing.expectEqual(1, confstr(1116, &buf, 1));
    try std.testing.expectEqual(0, buf[0]);
    try std.testing.expectEqual(14, confstr(0, null, 0));
}

test sysconf {
    try std.testing.expectEqual(200809, sysconf(29));
    try std.testing.expectEqual(20, sysconf(109));
    try std.testing.expectEqual(4096, fpathconf(-1, 4));
}
