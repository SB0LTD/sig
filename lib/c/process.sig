//! New processes: `fork`, `_Fork` and `vfork`. The rest is in `process/`.

const builtin = @import("builtin");
const arch = builtin.cpu.arch;

const symbol = @import("../c.sig").symbol;
const internal = @import("internal.sig");
const exit = @import("exit.sig");
const aio = @import("aio.sig");
const create = @import("thread/create.sig");
const key = @import("thread/key.sig");
const lock = @import("thread/lock.sig");
const sem = @import("thread/sem.sig");
const sys = @import("sys/call.sig");
const SIGCHLD = @import("process/exec.sig").SIGCHLD;
const libc = &internal.__libc;
const __syscall = internal.__syscall;

comptime {
    if (builtin.target.isMuslLibC()) {
        _ = @import("process/exec.sig");
        _ = @import("process/spawn.sig");
        symbol(&fork, "fork");
        symbol(&_Fork, "_Fork");
        symbol(&__post_Fork, "__post_Fork");
        symbol(&vfork, "vfork");
    }
}

/// Locks that `fork` takes, so that no thread has one that the child, which has no such thread,
/// would wait for. These are of other files of the library.
const others = struct {
    extern "c" const __gettext_lockptr: *c_int;
    extern "c" const __locale_lockptr: *c_int;
    extern "c" const __random_lockptr: *c_int;
    extern "c" const __stdio_ofl_lockptr: *c_int;
    extern "c" const __syslog_lockptr: *c_int;
    extern "c" const __timezone_lockptr: *c_int;
};
inline fn allLocks() [9]*c_int {
    return .{
        exit.__at_quick_exit_lockptr,
        exit.__atexit_lockptr,
        others.__gettext_lockptr,
        others.__locale_lockptr,
        others.__random_lockptr,
        sem.__sem_open_lockptr,
        others.__stdio_ofl_lockptr,
        others.__syslog_lockptr,
        others.__timezone_lockptr,
    };
}

/// An allocator may have this, called like `__fork_handler`.
fn mallocAtFork(who: c_int) void {
    if (@extern(?*const fn (c_int) callconv(.c) void, .{ .name = "__malloc_atfork", .linkage = .weak })) |f| f(who);
}

pub fn __post_Fork(r: c_int) callconv(.c) void {
    if (r == 0) {
        const self = internal.__pthread_self();
        self.tid = @intCast(__syscall(.set_tid_address, .{&create.__thread_list_lock}));
        self.robust_list.off = 0;
        internal.storePtr(&self.robust_list.pending, null);
        self.next = self;
        self.prev = self;
        internal.a_store(&create.__thread_list_lock, 0);
        libc.threads_minus_1 = 0;
        if (libc.need_locks != 0) libc.need_locks = -1;
    }
    internal.__unlock(&exit.__abort_lock[0]);
    if (r == 0) aio.__aio_atfork(1);
}

pub fn _Fork() callconv(.c) c_int {
    var set: internal.sigset_t = undefined;
    internal.__block_all_sigs(&set);
    internal.__lock(&exit.__abort_lock[0]);
    const r = rawFork();
    __post_Fork(@intCast(r));
    internal.__restore_sigs(&set);
    return @intCast(internal.ret(r));
}
inline fn rawFork() isize {
    if (comptime sys.has("fork")) return __syscall(.fork, .{});
    // The order of the two differs; nothing else is read.
    return if (arch == .s390x) __syscall(.clone, .{ 0, SIGCHLD }) else __syscall(.clone, .{ SIGCHLD, 0 });
}

fn fork() callconv(.c) c_int {
    const misc = @import("thread/misc.sig");
    var set: internal.sigset_t = undefined;
    misc.__fork_handler(-1);
    internal.__block_app_sigs(&set);
    const need_locks = libc.need_locks > 0;
    if (need_locks) {
        key.__pthread_key_atfork(-1);
        aio.__aio_atfork(-1);
        create.__inhibit_ptc();
        for (allLocks()) |l| internal.__lock(l);
        mallocAtFork(-1);
        internal.__tl_lock();
    }
    const self = internal.__pthread_self();
    const next = self.next;
    const r = _Fork();
    const e = internal.getErrno();
    const who: c_int = if (r == 0) 1 else 0;
    if (need_locks) {
        if (r == 0) {
            // The others are not here. Who still has one of them gets ESRCH.
            var td = next;
            while (td != self) : (td = td.next) td.tid = -1;
            const vmlock: *[2]c_int = @ptrCast(lock.__vmlock_lockptr);
            vmlock.* = .{ 0, 0 };
        }
        internal.__tl_unlock();
        mallocAtFork(who);
        for (allLocks()) |l| if (r != 0) internal.__unlock(l) else internal.a_store(l, 0);
        create.__release_ptc();
        if (r != 0) aio.__aio_atfork(0);
        key.__pthread_key_atfork(who);
    }
    internal.__restore_sigs(&set);
    misc.__fork_handler(who);
    if (r < 0) internal.setErrno(e);
    return r;
}

/// The child has the stack of its parent, and what it does there must not change what the parent
/// returns to. So this cannot be a normal function. Where musl has no such code, it is a `fork`.
const vfork = switch (arch) {
    .x86, .x86_64, .aarch64, .aarch64be, .arm, .armeb, .thumb, .thumbeb, .riscv32, .riscv64, .s390x => vforkNaked,
    else => vforkSlow,
};
fn vforkSlow() callconv(.c) c_int {
    return @intCast(internal.ret(rawFork()));
}
fn vforkNaked() callconv(.naked) void {
    switch (arch) {
        .x86 => asm volatile (
            \\ popl %%edx
            \\ movl $190, %%eax
            \\ int $128
            \\ pushl %%edx
            \\ pushl %%eax
            \\ calll %[ret:P]
            \\ popl %%edx
            \\ retl
            :
            : [ret] "X" (&internal.__syscall_ret),
        ),
        .x86_64 => asm volatile ((if (internal.is_x32)
                " endbr64\n popq %%rdx\n movl $0x4000003a, %%eax\n"
            else
                " endbr64\n popq %%rdx\n movl $58, %%eax\n") ++
                \\ syscall
                \\ pushq %%rdx
                \\ movq %%rax, %%rdi
                \\ jmp %[ret:P]
            :
            : [ret] "X" (&internal.__syscall_ret),
        ),
        .aarch64, .aarch64be => asm volatile (
            \\ hint #34
            \\ mov x8, #220
            \\ mov x0, #0x4111
            \\ mov x1, #0
            \\ svc #0
            \\ b %[ret]
            :
            : [ret] "X" (&internal.__syscall_ret),
        ),
        .arm, .armeb, .thumb, .thumbeb => asm volatile (
            \\ mov ip, r7
            \\ mov r7, #190
            \\ svc #0
            \\ mov r7, ip
            \\ b %[ret]
            :
            : [ret] "X" (&internal.__syscall_ret),
        ),
        // `clone` with CLONE_VM, CLONE_VFORK and SIGCHLD.
        .riscv32, .riscv64 => asm volatile (
            \\ li a7, 220
            \\ li a0, 0x4111
            \\ mv a1, sp
            \\ ecall
            \\ tail %[ret]
            :
            : [ret] "X" (&internal.__syscall_ret),
        ),
        .s390x => asm volatile (
            \\ svc 190
            \\ jg %[ret]
            :
            : [ret] "X" (&internal.__syscall_ret),
        ),
        else => comptime unreachable,
    }
}
