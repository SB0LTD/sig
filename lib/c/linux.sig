//! musl's `linux` folder: the functions that only Linux has. Most are the system call and nothing
//! else.

const builtin = @import("builtin");
const arch = builtin.cpu.arch;

const std = @import("std");

const symbol = @import("../c.sig").symbol;

const files = @import("stat.sig");
const internal = @import("internal.sig");
const sys = @import("sys/call.sig");
const Iovec = sys.Iovec;
const Rusage = sys.Rusage;
const SigSet = sys.SigSet;
const Timespec = sys.Timespec;
const Timeval = sys.Timeval;
const call = sys.call;
const cancel = sys.cancel;
const has = sys.has;
const neg = sys.neg;

extern "c" fn __block_all_sigs(?*anyopaque) void;
extern "c" fn __block_app_sigs(?*anyopaque) void;
extern "c" fn __restore_sigs(*anyopaque) void;
extern "c" fn __synccall(*const fn (*anyopaque) callconv(.c) void, *anyopaque) void;
extern "c" fn __post_Fork(c_int) void;
extern "c" var __abort_lock: [1]c_int;
extern "c" fn __lock(*c_int) void;
extern "c" fn __tl_lock() void;
extern "c" fn __tl_unlock() void;
extern "c" fn __libc_sigaction(c_int, *const internal.struct_sigaction, ?*internal.struct_sigaction) c_int;
extern "c" fn sem_init(*internal.sem_t, c_int, c_uint) c_int;
extern "c" fn sem_post(*internal.sem_t) c_int;
extern "c" fn sem_wait(*internal.sem_t) c_int;
extern "c" fn sem_destroy(*internal.sem_t) c_int;

comptime {
    if (builtin.target.isMuslLibC()) {
        // Time.
        symbol(&adjtime, sys.timeName("adjtime", "__adjtime64"));
        symbol(&adjtimex, sys.timeName("adjtimex", "__adjtimex_time64"));
        symbol(&clock_adjtime, sys.timeName("clock_adjtime", "__clock_adjtime64"));
        symbol(&settimeofday, sys.timeName("settimeofday", "__settimeofday_time64"));
        symbol(&stime, sys.timeName("stime", "__stime64"));
        symbol(&timerfd_create, "timerfd_create");
        symbol(&timerfd_settime, sys.timeName("timerfd_settime", "__timerfd_settime64"));
        symbol(&timerfd_gettime, sys.timeName("timerfd_gettime", "__timerfd_gettime64"));
        symbol(&utimes, sys.timeName("utimes", "__utimes_time64"));

        // Memory.
        symbol(&brk, "brk");
        symbol(&sbrk, "sbrk");
        symbol(&memfd_create, "memfd_create");
        symbol(&mlock2, "mlock2");
        symbol(&remap_file_pages, "remap_file_pages");
        symbol(&process_vm_readv, "process_vm_readv");
        symbol(&process_vm_writev, "process_vm_writev");
        symbol(&membarrier, "membarrier");
        symbol(&membarrier, "__membarrier");
        symbol(&__membarrier_init, "__membarrier_init");
        if (has_cacheflush) {
            symbol(&cacheflush, "cacheflush");
            symbol(&cacheflush, "_flush_cache");
        }
        if (has("cachectl")) {
            symbol(&cachectl, "cachectl");
            symbol(&cachectl, "__cachectl");
        }
        if (has("riscv_flush_icache")) {
            symbol(&riscv_flush_icache, "riscv_flush_icache");
            symbol(&riscv_flush_icache, "__riscv_flush_icache");
        }

        // Events.
        symbol(&epoll_create, "epoll_create");
        symbol(&epoll_create1, "epoll_create1");
        symbol(&epoll_ctl, "epoll_ctl");
        symbol(&epoll_wait, "epoll_wait");
        symbol(&epoll_pwait, "epoll_pwait");
        symbol(&eventfd, "eventfd");
        symbol(&eventfd_read, "eventfd_read");
        symbol(&eventfd_write, "eventfd_write");
        symbol(&signalfd, "signalfd");
        symbol(&fanotify_init, "fanotify_init");
        symbol(&fanotify_mark, "fanotify_mark");
        symbol(&inotify_init, "inotify_init");
        symbol(&inotify_init1, "inotify_init1");
        symbol(&inotify_add_watch, "inotify_add_watch");
        symbol(&inotify_rm_watch, "inotify_rm_watch");

        // Files.
        symbol(&copy_file_range, "copy_file_range");
        symbol(&getdents, "getdents");
        symbol(&name_to_handle_at, "name_to_handle_at");
        symbol(&open_by_handle_at, "open_by_handle_at");
        symbol(&preadv2, "preadv2");
        symbol(&pwritev2, "pwritev2");
        symbol(&readahead, "readahead");
        symbol(&sendfile, "sendfile");
        symbol(&splice, "splice");
        symbol(&vmsplice, "vmsplice");
        symbol(&statx, "statx");
        symbol(&sync_file_range, "sync_file_range");
        symbol(&syncfs, "syncfs");

        symbol(&getxattr, "getxattr");
        symbol(&lgetxattr, "lgetxattr");
        symbol(&fgetxattr, "fgetxattr");
        symbol(&listxattr, "listxattr");
        symbol(&llistxattr, "llistxattr");
        symbol(&flistxattr, "flistxattr");
        symbol(&setxattr, "setxattr");
        symbol(&lsetxattr, "lsetxattr");
        symbol(&fsetxattr, "fsetxattr");
        symbol(&removexattr, "removexattr");
        symbol(&lremovexattr, "lremovexattr");
        symbol(&fremovexattr, "fremovexattr");

        // Processes.
        symbol(&clone, "clone");
        symbol(&gettid, "gettid");
        symbol(&personality, "personality");
        symbol(&prctl, "prctl");
        symbol(&prlimit, "prlimit");
        symbol(&ptrace, "ptrace");
        symbol(&setfsgid, "setfsgid");
        symbol(&setfsuid, "setfsuid");
        symbol(&setgroups, "setgroups");
        symbol(&setns, "setns");
        symbol(&unshare, "unshare");
        symbol(&wait3, sys.timeName("wait3", "__wait3_time64"));
        symbol(&wait4, sys.timeName("wait4", "__wait4_time64"));

        // The machine.
        if (has("arch_prctl")) symbol(&arch_prctl, "arch_prctl");
        if (has("ioperm")) symbol(&ioperm, "ioperm");
        if (has("iopl")) symbol(&iopl, "iopl");
        symbol(&getrandom, "getrandom");
        symbol(&klogctl, "klogctl");
        symbol(&init_module, "init_module");
        symbol(&delete_module, "delete_module");
        symbol(&mount, "mount");
        symbol(&umount, "umount");
        symbol(&umount2, "umount2");
        symbol(&pivot_root, "pivot_root");
        symbol(&quotactl, "quotactl");
        symbol(&sethostname, "sethostname");
        symbol(&swapon, "swapon");
        symbol(&swapoff, "swapoff");
        symbol(&sysinfo, "sysinfo");
        symbol(&sysinfo, "__lsysinfo");
        symbol(&vhangup, "vhangup");
    }
}

// Time.

/// `struct timex`, and the system's own. `Gap` is the space before numbers of 64 bits.
fn Timex(comptime Long: type, comptime Time: type, comptime Gap: type) type {
    return extern struct {
        modes: c_uint,
        _1: Gap,
        offset: Long,
        freq: Long,
        maxerror: Long,
        esterror: Long,
        status: c_int,
        _2: Gap,
        constant: Long,
        precision: Long,
        tolerance: Long,
        time_sec: Time,
        time_usec: Time,
        tick: Long,
        ppsfreq: Long,
        jitter: Long,
        shift: c_int,
        _3: Gap,
        stabil: Long,
        jitcnt: Long,
        calcnt: Long,
        errcnt: Long,
        stbcnt: Long,
        tai: c_int,
        _4: [11]c_int,
    };
}
const TimexC = Timex(c_long, c_longlong, [0]c_int);
const Timex64 = Timex(c_longlong, c_longlong, c_int);
const Timex32 = Timex(c_long, c_long, [0]c_int);

fn convertTimex(to: anytype, from: anytype) void {
    inline for (.{
        "modes",     "offset",    "freq",     "maxerror",  "esterror", "status",  "constant",
        "precision", "tolerance", "time_sec", "time_usec", "tick",     "ppsfreq", "jitter",
        "shift",     "stabil",    "jitcnt",   "calcnt",    "errcnt",   "stbcnt",  "tai",
    }) |name| {
        const x = @field(from, name);
        const To = @TypeOf(@field(to, name));
        @field(to, name) = if (@bitSizeOf(To) < @bitSizeOf(@TypeOf(x))) @truncate(x) else x;
    }
}

const ADJ_SETOFFSET = 0x0100;
const ADJ_OFFSET_SINGLESHOT = 0x8001;

fn clock_adjtime(clock: c_int, time: *TimexC) callconv(.c) c_int {
    if (!sys.long32) {
        if (clock == 0) return sys.int(call(.adjtimex, .{time}));
        return sys.int(call(.clock_adjtime, .{ clock, time }));
    }

    const numbers = sys.Timed("clock_adjtime", "clock_adjtime64");
    var wide = std.mem.zeroes(Timex64);
    convertTimex(&wide, time);
    var r = call(numbers.new, .{ clock, &wide });
    if (r >= 0) convertTimex(time, &wide);
    if (comptime numbers.old) |old| {
        if (r != neg(.NOSYS)) return sys.int(r);
        if (time.modes & ADJ_SETOFFSET != 0 and !sys.is32(time.time_sec)) return sys.fail(.OPNOTSUPP);
        var narrow = std.mem.zeroes(Timex32);
        convertTimex(&narrow, time);
        r = if (clock == 0) call(.adjtimex, .{&narrow}) else call(old, .{ clock, &narrow });
        if (r >= 0) convertTimex(time, &narrow);
    }
    return sys.int(r);
}

fn adjtimex(time: *TimexC) callconv(.c) c_int {
    return clock_adjtime(0, time);
}

fn adjtime(in: ?*const Timeval, out: ?*Timeval) callconv(.c) c_int {
    var tx = std.mem.zeroes(TimexC);
    if (in) |tv| {
        if (tv.sec > 1000 or tv.usec > 1000000000) return sys.fail(.INVAL);
        tx.offset = @truncate(tv.sec *% 1000000 +% tv.usec);
        tx.modes = ADJ_OFFSET_SINGLESHOT;
    }
    if (adjtimex(&tx) < 0) return -1;
    if (out) |tv| tv.* = .{ .sec = @divFloor(tx.offset, 1000000), .usec = @mod(tx.offset, 1000000) };
    return 0;
}

fn settimeofday(time: ?*const Timeval, _: ?*const anyopaque) callconv(.c) c_int {
    const tv = time orelse return 0;
    if (tv.usec < 0 or tv.usec >= 1000000) return sys.fail(.INVAL);
    return sys.clock_settime(0, &.{ .sec = tv.sec, .nsec = @intCast(tv.usec * 1000) });
}

fn stime(time: *const sys.time_t) callconv(.c) c_int {
    return settimeofday(&.{ .sec = time.*, .usec = 0 }, null);
}

const Itimerspec = extern struct { interval: Timespec, value: Timespec };

fn timerfd_create(clock: c_int, flags: c_int) callconv(.c) c_int {
    return sys.int(call(.timerfd_create, .{ clock, flags }));
}

fn timerfd_settime(fd: c_int, flags: c_int, new: *const Itimerspec, old: ?*Itimerspec) callconv(.c) c_int {
    const numbers = sys.Timed("timerfd_settime", "timerfd_settime64");
    const time: [4]c_longlong = .{ new.interval.sec, new.interval.nsec, new.value.sec, new.value.nsec };
    if (comptime numbers.old == null) return sys.int(call(numbers.new, .{ fd, flags, &time, old }));

    const fits = sys.is32(time[0]) and sys.is32(time[2]);
    if (!fits or old != null) {
        const r = call(numbers.new, .{ fd, flags, &time, old });
        if (r != neg(.NOSYS)) return sys.int(r);
        if (!fits) return sys.fail(.OPNOTSUPP);
    }
    var narrow: [4]c_long = undefined;
    for (&narrow, time) |*to, from| to.* = @truncate(from);
    var was: [4]c_long = undefined;
    const r = call(numbers.old.?, .{ fd, flags, &narrow, &was });
    if (r == 0) if (old) |to| {
        to.* = widenItimer(was);
    };
    return sys.int(r);
}

fn widenItimer(k: [4]c_long) Itimerspec {
    return .{ .interval = .{ .sec = k[0], .nsec = k[1] }, .value = .{ .sec = k[2], .nsec = k[3] } };
}

fn timerfd_gettime(fd: c_int, now: *Itimerspec) callconv(.c) c_int {
    const numbers = sys.Timed("timerfd_gettime", "timerfd_gettime64");
    var r = call(numbers.new, .{ fd, now });
    if (comptime numbers.old) |old| {
        if (r != neg(.NOSYS)) return sys.int(r);
        var k: [4]c_long = undefined;
        r = call(old, .{ fd, &k });
        if (r == 0) now.* = widenItimer(k);
    }
    return sys.int(r);
}

fn utimes(path: [*:0]const u8, times: ?*const [2]Timeval) callconv(.c) c_int {
    return files.futimesat(sys.AT.FDCWD, path, times);
}

// Memory.

/// The break belongs to `malloc`.
fn brk(_: ?*anyopaque) callconv(.c) c_int {
    return sys.fail(.NOMEM);
}

fn sbrk(increment: isize) callconv(.c) ?*anyopaque {
    if (increment != 0) {
        sys.setErrno(.NOMEM);
        return @ptrFromInt(std.math.maxInt(usize));
    }
    return @ptrFromInt(@as(usize, @bitCast(call(.brk, .{0}))));
}

fn memfd_create(name: [*:0]const u8, flags: c_uint) callconv(.c) c_int {
    return sys.int(call(.memfd_create, .{ name, flags }));
}

fn mlock2(addr: *const anyopaque, len: usize, flags: c_uint) callconv(.c) c_int {
    if (flags == 0) return sys.int(call(.mlock, .{ addr, len }));
    return sys.int(call(.mlock2, .{ addr, len, flags }));
}

fn remap_file_pages(addr: *anyopaque, size: usize, prot: c_int, page: usize, flags: c_int) callconv(.c) c_int {
    return sys.int(call(.remap_file_pages, .{ addr, size, prot, page, flags }));
}

fn process_vm_readv(
    pid: c_int,
    local: [*]const Iovec,
    local_len: c_ulong,
    remote: [*]const Iovec,
    remote_len: c_ulong,
    flags: c_ulong,
) callconv(.c) isize {
    return sys.ret(call(.process_vm_readv, .{ pid, local, local_len, remote, remote_len, flags }));
}

fn process_vm_writev(
    pid: c_int,
    local: [*]const Iovec,
    local_len: c_ulong,
    remote: [*]const Iovec,
    remote_len: c_ulong,
    flags: c_ulong,
) callconv(.c) isize {
    return sys.ret(call(.process_vm_writev, .{ pid, local, local_len, remote, remote_len, flags }));
}

var barrier_sem: internal.sem_t = undefined;

fn onBarrier(_: c_int) callconv(.c) void {
    _ = sem_post(&barrier_sem);
}

fn membarrier(cmd: c_int, flags: c_int) callconv(.c) c_int {
    const private_expedited = 8;
    const r = call(.membarrier, .{ cmd, flags });
    if (r == 0 or cmd != private_expedited or flags != 0) return sys.int(r);

    // The dynamic linker needs this command before it installs new thread-local storage. Where
    // the system does not have it, every other thread handles a signal. Unlike the system's,
    // this is not for other processes that share the memory.
    const self = internal.__pthread_self();
    var set: SigSet = undefined;
    __block_app_sigs(&set);
    defer __restore_sigs(&set);
    __tl_lock();
    defer __tl_unlock();
    _ = sem_init(&barrier_sem, 0, 0);
    defer _ = sem_destroy(&barrier_sem);

    const restart_on_stack = 0x18000000;
    var action: internal.struct_sigaction = .{
        .sa_handler = &onBarrier,
        .sa_flags = restart_on_stack,
        .sa_mask = .all,
    };
    if (__libc_sigaction(internal.SIGSYNCCALL, &action, null) != 0) return sys.int(r);
    var thread = self.next;
    while (thread != self) : (thread = thread.next) _ = call(.tkill, .{ thread.tid, internal.SIGSYNCCALL });
    thread = self.next;
    while (thread != self) : (thread = thread.next) _ = sem_wait(&barrier_sem);
    // SIG_IGN, an address that no function can have.
    @as(*usize, @ptrCast(&action.sa_handler)).* = 1;
    _ = __libc_sigaction(internal.SIGSYNCCALL, &action, null);
    return 0;
}

/// Before the process has threads, this costs almost nothing; later it can take very long.
fn __membarrier_init() callconv(.c) void {
    const register_private_expedited = 16;
    _ = call(.membarrier, .{ register_private_expedited, 0 });
}

/// ARM has a system call of this name with other arguments, which musl does not offer.
const has_cacheflush = arch.isMips() or arch == .m68k;

fn cacheflush(addr: *anyopaque, len: c_int, op: c_int) callconv(.c) c_int {
    return sys.int(call(.cacheflush, .{ addr, len, op }));
}

fn cachectl(addr: *anyopaque, len: c_int, op: c_int) callconv(.c) c_int {
    return sys.int(call(.cachectl, .{ addr, len, op }));
}

const FlushIcache = *const fn (*anyopaque, *anyopaque, c_ulong) callconv(.c) c_int;

/// The function that the system maps into the process, after the first call. Null: there is none.
var vdso_flush_icache: ?FlushIcache = &findFlushIcache;

fn findFlushIcache(start: *anyopaque, end: *anyopaque, flags: c_ulong) callconv(.c) c_int {
    const f: ?FlushIcache = @ptrCast(@alignCast(internal.__vdsosym("LINUX_4.15", "__vdso_flush_icache")));
    @atomicStore(?FlushIcache, &vdso_flush_icache, f, .release);
    return if (f) |found| found(start, end, flags) else @intCast(neg(.NOSYS));
}

fn riscv_flush_icache(start: *anyopaque, end: *anyopaque, flags: c_ulong) callconv(.c) c_int {
    if (@atomicLoad(?FlushIcache, &vdso_flush_icache, .acquire)) |f| {
        const r = f(start, end, flags);
        if (r == 0) return 0;
        if (r != neg(.NOSYS)) return sys.int(r);
    }
    return sys.int(call(.riscv_flush_icache, .{ start, end, flags }));
}

// Events.

/// Calls the newer system call; where there is none, and no flags, the older one.
fn callNewOrOld(r: isize, flags: c_int, comptime old: []const u8, args: anytype) c_int {
    if (comptime has(old)) {
        if (r == neg(.NOSYS) and flags == 0) return sys.int(call(@field(sys.SYS, old), args));
    }
    return sys.int(r);
}

fn epoll_create(size: c_int) callconv(.c) c_int {
    if (size <= 0) return sys.fail(.INVAL);
    return epoll_create1(0);
}

fn epoll_create1(flags: c_int) callconv(.c) c_int {
    return callNewOrOld(call(.epoll_create1, .{flags}), flags, "epoll_create", .{1});
}

const EpollEvent = opaque {};

fn epoll_ctl(fd: c_int, op: c_int, of: c_int, event: ?*EpollEvent) callconv(.c) c_int {
    return sys.int(call(.epoll_ctl, .{ fd, op, of, event }));
}

fn epoll_pwait(fd: c_int, events: *EpollEvent, count: c_int, timeout: c_int, mask: ?*const SigSet) callconv(.c) c_int {
    const r = cancel(.epoll_pwait, .{ fd, events, count, timeout, mask, sys.sigset_size });
    if (comptime has("epoll_wait")) {
        if (r == neg(.NOSYS) and mask == null)
            return sys.int(cancel(.epoll_wait, .{ fd, events, count, timeout }));
    }
    return sys.int(r);
}

fn epoll_wait(fd: c_int, events: *EpollEvent, count: c_int, timeout: c_int) callconv(.c) c_int {
    return epoll_pwait(fd, events, count, timeout, null);
}

fn eventfd(count: c_uint, flags: c_int) callconv(.c) c_int {
    return callNewOrOld(call(.eventfd2, .{ count, flags }), flags, "eventfd", .{count});
}

fn eventfd_read(fd: c_int, value: *u64) callconv(.c) c_int {
    return if (sys.ret(cancel(.read, .{ fd, value, @sizeOf(u64) })) == @sizeOf(u64)) 0 else -1;
}

fn eventfd_write(fd: c_int, value: u64) callconv(.c) c_int {
    return if (sys.ret(cancel(.write, .{ fd, &value, @sizeOf(u64) })) == @sizeOf(u64)) 0 else -1;
}

fn signalfd(fd: c_int, sigs: *const SigSet, flags: c_int) callconv(.c) c_int {
    var r = call(.signalfd4, .{ fd, sigs, sys.sigset_size, flags });
    if (comptime !has("signalfd")) return sys.int(r);
    if (r != neg(.NOSYS)) return sys.int(r);
    r = call(.signalfd, .{ fd, sigs, sys.sigset_size });
    if (r >= 0) {
        if (flags & sys.O.CLOEXEC != 0) _ = call(sys.nr.fcntl, .{ r, sys.F.SETFD, sys.FD_CLOEXEC });
        if (flags & sys.O.NONBLOCK != 0) _ = call(sys.nr.fcntl, .{ r, sys.F.SETFL, sys.O.NONBLOCK });
    }
    return sys.int(r);
}

fn fanotify_init(flags: c_uint, event_flags: c_uint) callconv(.c) c_int {
    return sys.int(call(.fanotify_init, .{ flags, event_flags }));
}

fn fanotify_mark(fd: c_int, flags: c_uint, mask: c_ulonglong, dir: c_int, path: ?[*:0]const u8) callconv(.c) c_int {
    return sys.int(call(.fanotify_mark, .{ fd, flags } ++ sys.wide(@bitCast(mask)) ++ .{ dir, path }));
}

fn inotify_init() callconv(.c) c_int {
    return inotify_init1(0);
}

fn inotify_init1(flags: c_int) callconv(.c) c_int {
    return callNewOrOld(call(.inotify_init1, .{flags}), flags, "inotify_init", .{});
}

fn inotify_add_watch(fd: c_int, path: [*:0]const u8, mask: u32) callconv(.c) c_int {
    return sys.int(call(.inotify_add_watch, .{ fd, path, mask }));
}

fn inotify_rm_watch(fd: c_int, watch: c_int) callconv(.c) c_int {
    return sys.int(call(.inotify_rm_watch, .{ fd, watch }));
}

// Files.

fn copy_file_range(in: c_int, in_ofs: ?*i64, out: c_int, out_ofs: ?*i64, len: usize, flags: c_uint) callconv(.c) isize {
    return sys.ret(call(.copy_file_range, .{ in, in_ofs, out, out_ofs, len, flags }));
}

fn getdents(fd: c_int, buf: *anyopaque, len: usize) callconv(.c) c_int {
    return sys.int(call(.getdents64, .{ fd, buf, @min(len, std.math.maxInt(c_int)) }));
}

fn name_to_handle_at(
    fd: c_int,
    path: [*:0]const u8,
    handle: *anyopaque,
    mount_id: *c_int,
    flags: c_int,
) callconv(.c) c_int {
    return sys.int(call(.name_to_handle_at, .{ fd, path, handle, mount_id, flags }));
}

fn open_by_handle_at(mount_fd: c_int, handle: *anyopaque, flags: c_int) callconv(.c) c_int {
    return sys.int(call(.open_by_handle_at, .{ mount_fd, handle, flags }));
}

fn preadv2(fd: c_int, iov: [*]const Iovec, count: c_int, ofs: i64, flags: c_int) callconv(.c) isize {
    const at = sys.halves(ofs);
    return sys.ret(if (flags != 0)
        cancel(.preadv2, .{ fd, iov, count } ++ at ++ .{flags})
    else if (ofs == -1)
        cancel(.readv, .{ fd, iov, count })
    else
        cancel(.preadv, .{ fd, iov, count } ++ at));
}

fn pwritev2(fd: c_int, iov: [*]const Iovec, count: c_int, ofs: i64, flags: c_int) callconv(.c) isize {
    const at = sys.halves(ofs);
    return sys.ret(if (flags != 0)
        cancel(.pwritev2, .{ fd, iov, count } ++ at ++ .{flags})
    else if (ofs == -1)
        cancel(.writev, .{ fd, iov, count })
    else
        cancel(.pwritev, .{ fd, iov, count } ++ at));
}

fn readahead(fd: c_int, pos: i64, len: usize) callconv(.c) isize {
    return sys.ret(call(.readahead, .{fd} ++ sys.wideOdd(pos) ++ .{len}));
}

fn sendfile(out: c_int, in: c_int, ofs: ?*i64, count: usize) callconv(.c) isize {
    return sys.ret(call(sys.nr.sendfile, .{ out, in, ofs, count }));
}

fn splice(in: c_int, in_ofs: ?*i64, out: c_int, out_ofs: ?*i64, len: usize, flags: c_uint) callconv(.c) isize {
    return sys.ret(call(.splice, .{ in, in_ofs, out, out_ofs, len, flags }));
}

fn vmsplice(fd: c_int, iov: [*]const Iovec, count: usize, flags: c_uint) callconv(.c) isize {
    return sys.ret(call(.vmsplice, .{ fd, iov, count, flags }));
}

fn statx(fd: c_int, noalias path: [*:0]const u8, flags: c_int, mask: c_uint, noalias out: *files.Statx) callconv(.c) c_int {
    const r = call(.statx, .{ fd, path, flags, mask, out });
    if (!files.has_kstat or r != neg(.NOSYS)) return sys.int(r);

    var st: files.Stat = undefined;
    if (files.fstatat(fd, path, &st, flags) != 0) return -1;
    const basic = 0x7ff;
    out.mask = basic;
    out.dev_major = @truncate(((st.dev >> 32) & 0xfffff000) | ((st.dev >> 8) & 0xfff));
    out.dev_minor = @truncate(((st.dev >> 12) & 0xffffff00) | (st.dev & 0xff));
    out.ino = st.ino;
    out.mode = @truncate(st.mode);
    out.nlink = @truncate(st.nlink);
    out.uid = st.uid;
    out.gid = st.gid;
    out.size = @bitCast(@as(i64, st.size));
    out.blksize = @intCast(st.blksize);
    out.blocks = @bitCast(@as(i64, st.blocks));
    out.atime = .{ .sec = st.atim.sec, .nsec = @intCast(st.atim.nsec) };
    out.mtime = .{ .sec = st.mtim.sec, .nsec = @intCast(st.mtim.nsec) };
    out.ctime = .{ .sec = st.ctim.sec, .nsec = @intCast(st.ctim.nsec) };
    out.btime = .{ .sec = 0, .nsec = 0 };
    return 0;
}

fn sync_file_range(fd: c_int, pos: i64, len: i64, flags: c_uint) callconv(.c) c_int {
    // Where the numbers need even registers, the flags come before them, to have enough.
    if (comptime (has("sync_file_range2") or arch.isArm() or arch == .hexagon)) {
        const number = comptime sys.first(&.{ "sync_file_range2", "sync_file_range" });
        return sys.int(call(number, .{ fd, flags } ++ sys.wide(pos) ++ sys.wide(len)));
    }
    return sys.int(call(.sync_file_range, .{fd} ++ sys.wideOdd(pos) ++ sys.wide(len) ++ .{flags}));
}

fn syncfs(fd: c_int) callconv(.c) c_int {
    return sys.int(call(.syncfs, .{fd}));
}

fn getxattr(path: [*:0]const u8, name: [*:0]const u8, value: ?*anyopaque, size: usize) callconv(.c) isize {
    return sys.ret(call(.getxattr, .{ path, name, value, size }));
}

fn lgetxattr(path: [*:0]const u8, name: [*:0]const u8, value: ?*anyopaque, size: usize) callconv(.c) isize {
    return sys.ret(call(.lgetxattr, .{ path, name, value, size }));
}

fn fgetxattr(fd: c_int, name: [*:0]const u8, value: ?*anyopaque, size: usize) callconv(.c) isize {
    return sys.ret(call(.fgetxattr, .{ fd, name, value, size }));
}

fn listxattr(path: [*:0]const u8, list: ?[*]u8, size: usize) callconv(.c) isize {
    return sys.ret(call(.listxattr, .{ path, list, size }));
}

fn llistxattr(path: [*:0]const u8, list: ?[*]u8, size: usize) callconv(.c) isize {
    return sys.ret(call(.llistxattr, .{ path, list, size }));
}

fn flistxattr(fd: c_int, list: ?[*]u8, size: usize) callconv(.c) isize {
    return sys.ret(call(.flistxattr, .{ fd, list, size }));
}

fn setxattr(path: [*:0]const u8, name: [*:0]const u8, value: ?*const anyopaque, size: usize, flags: c_int) callconv(.c) c_int {
    return sys.int(call(.setxattr, .{ path, name, value, size, flags }));
}

fn lsetxattr(path: [*:0]const u8, name: [*:0]const u8, value: ?*const anyopaque, size: usize, flags: c_int) callconv(.c) c_int {
    return sys.int(call(.lsetxattr, .{ path, name, value, size, flags }));
}

fn fsetxattr(fd: c_int, name: [*:0]const u8, value: ?*const anyopaque, size: usize, flags: c_int) callconv(.c) c_int {
    return sys.int(call(.fsetxattr, .{ fd, name, value, size, flags }));
}

fn removexattr(path: [*:0]const u8, name: [*:0]const u8) callconv(.c) c_int {
    return sys.int(call(.removexattr, .{ path, name }));
}

fn lremovexattr(path: [*:0]const u8, name: [*:0]const u8) callconv(.c) c_int {
    return sys.int(call(.lremovexattr, .{ path, name }));
}

fn fremovexattr(fd: c_int, name: [*:0]const u8) callconv(.c) c_int {
    return sys.int(call(.fremovexattr, .{ fd, name }));
}

// Processes.

const CloneStart = struct {
    func: *const fn (?*anyopaque) callconv(.c) c_int,
    arg: ?*anyopaque,
    mask: SigSet,

    fn run(p: ?*anyopaque) callconv(.c) c_int {
        const start: *CloneStart = @ptrCast(@alignCast(p.?));
        __post_Fork(0);
        __restore_sigs(&start.mask);
        return start.func(start.arg);
    }
};

fn clone(func: *const fn (?*anyopaque) callconv(.c) c_int, stack: ?*anyopaque, flags: c_int, arg: ?*anyopaque, ...) callconv(.c) c_int {
    const vm = 0x100;
    const pidfd = 0x1000;
    const thread = 0x10000;
    const settls = 0x80000;
    const parent_settid = 0x100000;
    const child_cleartid = 0x200000;
    const child_settid = 0x1000000;

    // With these the child's description of its thread could not be right.
    if (flags & (thread | settls | child_cleartid) != 0 or stack == null) return sys.fail(.INVAL);

    var ptid: ?*c_int = null;
    var tls: ?*anyopaque = null;
    var ctid: ?*c_int = null;
    var ap = @cVaStart();
    if (flags & (pidfd | parent_settid | child_settid) != 0) ptid = @cVaArg(&ap, ?*c_int);
    if (flags & child_settid != 0) {
        tls = @cVaArg(&ap, ?*anyopaque);
        ctid = @cVaArg(&ap, ?*c_int);
    }
    @cVaEnd(&ap);

    // A child in the same memory can do as little as one of vfork.
    if (flags & vm != 0) return sys.int(sys.__clone(func, stack, flags, arg, ptid, @intFromPtr(tls), ctid));

    var start: CloneStart = .{ .func = func, .arg = arg, .mask = undefined };
    __block_all_sigs(&start.mask);
    __lock(&__abort_lock[0]);
    const r = sys.__clone(&CloneStart.run, stack, flags, &start, ptid, @intFromPtr(tls), ctid);
    __post_Fork(r);
    __restore_sigs(&start.mask);
    return sys.int(r);
}

fn gettid() callconv(.c) c_int {
    return internal.__pthread_self().tid;
}

fn personality(persona: c_ulong) callconv(.c) c_int {
    return sys.int(call(.personality, .{persona}));
}

fn prctl(op: c_int, ...) callconv(.c) c_int {
    var x: [4]c_ulong = undefined;
    var ap = @cVaStart();
    for (&x) |*to| to.* = @cVaArg(&ap, c_ulong);
    @cVaEnd(&ap);
    return sys.int(call(.prctl, .{ op, x[0], x[1], x[2], x[3] }));
}

fn prlimit(pid: c_int, resource: c_int, new: ?*const sys.Rlimit, old: ?*sys.Rlimit) callconv(.c) c_int {
    var fixed: sys.Rlimit = undefined;
    if (new) |limit| {
        fixed = limit.*;
        fixed.fix();
    }
    const new_arg: ?*const sys.Rlimit = if (new != null) &fixed else null;
    const r = call(.prlimit64, .{ pid, resource, new_arg, old });
    if (r == 0) if (old) |limit| limit.fix();
    return sys.int(r);
}

fn ptrace(req: c_int, ...) callconv(.c) c_long {
    var ap = @cVaStart();
    const pid = @cVaArg(&ap, c_int);
    const addr = @cVaArg(&ap, ?*anyopaque);
    var data = @cVaArg(&ap, ?*anyopaque);
    @cVaEnd(&ap);

    // C's function returns what the system stores.
    var result: c_long = undefined;
    const peek = req >= 1 and req <= 3;
    if (peek) data = &result;
    const r = sys.ret(call(.ptrace, .{ req, pid, addr, data, null }));
    return if (r < 0 or !peek) r else result;
}

fn setfsgid(gid: c_uint) callconv(.c) c_int {
    return sys.int(call(sys.nr.setfsgid, .{gid}));
}

fn setfsuid(uid: c_uint) callconv(.c) c_int {
    return sys.int(call(sys.nr.setfsuid, .{uid}));
}

const SetGroups = struct {
    count: usize,
    list: ?[*]const c_uint,
    /// Above 0 as long as no thread has done it: then the first one may fail without harm.
    result: isize = 1,

    fn ofThread(p: *anyopaque) callconv(.c) void {
        const s: *SetGroups = @ptrCast(@alignCast(p));
        if (s.result < 0) return;
        const r = call(sys.nr.setgroups, .{ s.count, s.list });
        if (r != 0 and s.result == 0) {
            // Some threads have the new groups, this one does not get them: nothing is safe but
            // to kill the process, with the signal that cannot be caught.
            __block_all_sigs(null);
            _ = call(.kill, .{ call(.getpid, .{}), 9 });
        }
        s.result = r;
    }
};

fn setgroups(count: usize, list: ?[*]const c_uint) callconv(.c) c_int {
    var s: SetGroups = .{ .count = count, .list = list };
    __synccall(&SetGroups.ofThread, &s);
    return sys.int(s.result);
}

fn setns(fd: c_int, kind: c_int) callconv(.c) c_int {
    return sys.int(call(.setns, .{ fd, kind }));
}

fn unshare(flags: c_int) callconv(.c) c_int {
    return sys.int(call(.unshare, .{flags}));
}

fn wait3(status: ?*c_int, options: c_int, usage: ?*Rusage) callconv(.c) c_int {
    return wait4(-1, status, options, usage);
}

fn wait4(pid: c_int, status: ?*c_int, options: c_int, usage: ?*Rusage) callconv(.c) c_int {
    if (sys.is_x32) {
        var k: [18]c_longlong = undefined;
        const r = call(.wait4, .{ pid, status, options, if (usage != null) @as(?*[18]c_longlong, &k) else null });
        if (r > 0) if (usage) |ru| ru.fromWide(&k);
        return sys.int(r);
    }
    const place: ?*anyopaque = if (usage) |ru| ru.place() else null;
    const r = if (comptime has("wait4"))
        call(.wait4, .{ pid, status, options, place })
    else
        internal.__emulate_wait4(pid, status, options, place, 0);
    if (r > 0) if (usage) |ru| ru.widen();
    return sys.int(r);
}

// The machine.

fn arch_prctl(code: c_int, addr: c_ulong) callconv(.c) c_int {
    return sys.int(call(.arch_prctl, .{ code, addr }));
}

fn ioperm(from: c_ulong, num: c_ulong, on: c_int) callconv(.c) c_int {
    return sys.int(call(.ioperm, .{ from, num, on }));
}

fn iopl(level: c_int) callconv(.c) c_int {
    return sys.int(call(.iopl, .{level}));
}

fn getrandom(buf: *anyopaque, len: usize, flags: c_uint) callconv(.c) isize {
    return sys.ret(cancel(.getrandom, .{ buf, len, flags }));
}

fn klogctl(kind: c_int, buf: ?[*]u8, len: c_int) callconv(.c) c_int {
    return sys.int(call(.syslog, .{ kind, buf, len }));
}

fn init_module(image: *anyopaque, len: c_ulong, params: [*:0]const u8) callconv(.c) c_int {
    return sys.int(call(.init_module, .{ image, len, params }));
}

fn delete_module(name: [*:0]const u8, flags: c_uint) callconv(.c) c_int {
    return sys.int(call(.delete_module, .{ name, flags }));
}

fn mount(
    special: ?[*:0]const u8,
    dir: [*:0]const u8,
    kind: ?[*:0]const u8,
    flags: c_ulong,
    data: ?*const anyopaque,
) callconv(.c) c_int {
    return sys.int(call(.mount, .{ special, dir, kind, flags, data }));
}

fn umount(special: [*:0]const u8) callconv(.c) c_int {
    return umount2(special, 0);
}

fn umount2(special: [*:0]const u8, flags: c_int) callconv(.c) c_int {
    return sys.int(call(.umount2, .{ special, flags }));
}

fn pivot_root(new: [*:0]const u8, old: [*:0]const u8) callconv(.c) c_int {
    return sys.int(call(.pivot_root, .{ new, old }));
}

fn quotactl(cmd: c_int, special: ?[*:0]const u8, id: c_int, addr: ?*anyopaque) callconv(.c) c_int {
    return sys.int(call(.quotactl, .{ cmd, special, id, addr }));
}

fn sethostname(name: [*]const u8, len: usize) callconv(.c) c_int {
    return sys.int(call(.sethostname, .{ name, len }));
}

fn swapon(path: [*:0]const u8, flags: c_int) callconv(.c) c_int {
    return sys.int(call(.swapon, .{ path, flags }));
}

fn swapoff(path: [*:0]const u8) callconv(.c) c_int {
    return sys.int(call(.swapoff, .{path}));
}

/// The system's structure where a `long` has 32 bits but the system's numbers have 64.
const WideSysinfo = extern struct {
    uptime: c_longlong,
    loads: [3]c_ulonglong,
    totalram: c_ulonglong,
    freeram: c_ulonglong,
    sharedram: c_ulonglong,
    bufferram: c_ulonglong,
    totalswap: c_ulonglong,
    freeswap: c_ulonglong,
    procs: c_ushort,
    pad: c_ushort,
    totalhigh: c_ulonglong,
    freehigh: c_ulonglong,
    mem_unit: c_uint,
};

pub fn sysinfo(info: *sys.Sysinfo) callconv(.c) c_int {
    if (!sys.is_x32) return sys.int(call(.sysinfo, .{info}));
    var k: WideSysinfo = undefined;
    const r = sys.int(call(.sysinfo, .{&k}));
    if (r == 0) narrowSysinfo(info, &k);
    return r;
}

/// Counts the memory in units that are large enough for 32 bits.
fn narrowSysinfo(info: *sys.Sysinfo, k: *const WideSysinfo) void {
    const bits = 64 - @clz(k.totalram | k.totalswap);
    const shift: u5 = @intCast(bits -| 32);
    info.uptime = @truncate(@as(u64, @bitCast(k.uptime)));
    for (&info.loads, k.loads) |*to, from| to.* = @truncate(from);
    inline for (.{
        "totalram", "freeram", "sharedram", "bufferram", "totalswap", "freeswap", "totalhigh", "freehigh",
    }) |name| @field(info, name) = @truncate(@field(k, name) >> shift);
    info.procs = k.procs;
    info.mem_unit = @max(k.mem_unit, 1) << shift;
}

fn vhangup() callconv(.c) c_int {
    return sys.int(call(.vhangup, .{}));
}

test narrowSysinfo {
    var k = std.mem.zeroes(WideSysinfo);
    k.totalram = 6 << 32;
    k.freeram = 1 << 20;
    var info: sys.Sysinfo = undefined;
    narrowSysinfo(&info, &k);
    try std.testing.expectEqual(8, info.mem_unit);
    try std.testing.expectEqual(6 << 29, info.totalram);
    try std.testing.expectEqual(1 << 17, info.freeram);
}
