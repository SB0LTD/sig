//! `posix_spawn`, its attributes and actions, and `system`.

const builtin = @import("builtin");
const std = @import("std");
const linux = std.os.linux;

const symbol = @import("../../c.sig").symbol;
const internal = @import("../internal.sig");
const sys = @import("../sys/call.sig");
const exec = @import("exec.sig");
const signal = @import("../signal.sig");
const no = internal.no;
const __syscall = internal.__syscall;
const sigset_t = internal.sigset_t;
const Args = exec.Args;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&posix_spawn, "posix_spawn");
        symbol(&posix_spawnp, "posix_spawnp");
        symbol(&system, "system");

        symbol(&posix_spawnattr_init, "posix_spawnattr_init");
        symbol(&posix_spawnattr_destroy, "posix_spawnattr_destroy");
        symbol(&posix_spawnattr_getflags, "posix_spawnattr_getflags");
        symbol(&posix_spawnattr_setflags, "posix_spawnattr_setflags");
        symbol(&posix_spawnattr_getpgroup, "posix_spawnattr_getpgroup");
        symbol(&posix_spawnattr_setpgroup, "posix_spawnattr_setpgroup");
        symbol(&posix_spawnattr_getsigdefault, "posix_spawnattr_getsigdefault");
        symbol(&posix_spawnattr_setsigdefault, "posix_spawnattr_setsigdefault");
        symbol(&posix_spawnattr_getsigmask, "posix_spawnattr_getsigmask");
        symbol(&posix_spawnattr_setsigmask, "posix_spawnattr_setsigmask");
        symbol(&noScheduling, "posix_spawnattr_getschedparam");
        symbol(&noScheduling, "posix_spawnattr_setschedparam");
        symbol(&noScheduling, "posix_spawnattr_getschedpolicy");
        symbol(&posix_spawnattr_setschedpolicy, "posix_spawnattr_setschedpolicy");

        symbol(&posix_spawn_file_actions_init, "posix_spawn_file_actions_init");
        symbol(&posix_spawn_file_actions_destroy, "posix_spawn_file_actions_destroy");
        symbol(&posix_spawn_file_actions_addclose, "posix_spawn_file_actions_addclose");
        symbol(&posix_spawn_file_actions_adddup2, "posix_spawn_file_actions_adddup2");
        symbol(&posix_spawn_file_actions_addopen, "posix_spawn_file_actions_addopen");
        symbol(&posix_spawn_file_actions_addchdir, "posix_spawn_file_actions_addchdir_np");
        symbol(&posix_spawn_file_actions_addfchdir, "posix_spawn_file_actions_addfchdir_np");
    }
}

extern "c" fn malloc(size: usize) ?*anyopaque;
extern "c" fn free(p: ?*anyopaque) void;
extern "c" fn execve(path: [*:0]const u8, argv: Args, envp: Args) c_int;
extern "c" fn _exit(code: c_int) noreturn;
extern "c" fn pipe2(fds: *[2]c_int, flags: c_int) c_int;
extern "c" fn close(fd: c_int) c_int;
extern "c" fn read(fd: c_int, buf: *anyopaque, len: usize) isize;

// ------------------------------------------------------------------------------ Attributes

const RESETIDS = 1;
const SETPGROUP = 2;
const SETSIGDEF = 4;
const SETSIGMASK = 8;
const SETSID = 128;
const all_flags = 255;

const Exec = *const fn ([*:0]const u8, Args, Args) callconv(.c) c_int;
const posix_spawnattr_t = extern struct {
    __flags: c_int = 0,
    __pgrp: c_int = 0,
    __def: sigset_t = .{},
    __mask: sigset_t = .{},
    __prio: c_int = 0,
    __pol: c_int = 0,
    /// For `posix_spawnp`.
    __fn: ?Exec = null,
    __pad: [64 - @sizeOf(usize)]u8 = @splat(0),
};

fn posix_spawnattr_init(attr: *posix_spawnattr_t) callconv(.c) c_int {
    attr.* = .{};
    return 0;
}
fn posix_spawnattr_destroy(_: *posix_spawnattr_t) callconv(.c) c_int {
    return 0;
}
fn posix_spawnattr_getflags(noalias attr: *const posix_spawnattr_t, noalias flags: *c_short) callconv(.c) c_int {
    flags.* = @truncate(attr.__flags);
    return 0;
}
fn posix_spawnattr_setflags(attr: *posix_spawnattr_t, flags: c_short) callconv(.c) c_int {
    if (flags & ~@as(c_short, all_flags) != 0) return no(.INVAL);
    attr.__flags = flags;
    return 0;
}
fn posix_spawnattr_getpgroup(noalias attr: *const posix_spawnattr_t, noalias pgrp: *c_int) callconv(.c) c_int {
    pgrp.* = attr.__pgrp;
    return 0;
}
fn posix_spawnattr_setpgroup(attr: *posix_spawnattr_t, pgrp: c_int) callconv(.c) c_int {
    attr.__pgrp = pgrp;
    return 0;
}
fn posix_spawnattr_getsigdefault(noalias attr: *const posix_spawnattr_t, noalias def: *sigset_t) callconv(.c) c_int {
    def.* = attr.__def;
    return 0;
}
fn posix_spawnattr_setsigdefault(noalias attr: *posix_spawnattr_t, noalias def: *const sigset_t) callconv(.c) c_int {
    attr.__def = def.*;
    return 0;
}
fn posix_spawnattr_getsigmask(noalias attr: *const posix_spawnattr_t, noalias mask: *sigset_t) callconv(.c) c_int {
    mask.* = attr.__mask;
    return 0;
}
fn posix_spawnattr_setsigmask(noalias attr: *posix_spawnattr_t, noalias mask: *const sigset_t) callconv(.c) c_int {
    attr.__mask = mask.*;
    return 0;
}
fn noScheduling(_: *const posix_spawnattr_t, _: *const anyopaque) callconv(.c) c_int {
    return no(.NOSYS);
}
fn posix_spawnattr_setschedpolicy(_: *posix_spawnattr_t, _: c_int) callconv(.c) c_int {
    return no(.NOSYS);
}

// --------------------------------------------------------------------------------- Actions

const posix_spawn_file_actions_t = extern struct {
    __pad0: [2]c_int,
    /// The last one. They are done in the order in which they were added.
    __actions: ?*Action,
    __pad: [16]c_int,
};
const Action = extern struct {
    next: ?*Action,
    prev: ?*Action,
    cmd: enum(c_int) { close = 1, dup2, open, chdir, fchdir },
    fd: c_int,
    srcfd: c_int = 0,
    oflag: c_int = 0,
    mode: c_uint = 0,

    /// Behind it in memory.
    fn path(op: *Action) [*:0]u8 {
        return @ptrFromInt(@intFromPtr(op) + @sizeOf(Action));
    }
};

fn posix_spawn_file_actions_init(fa: *posix_spawn_file_actions_t) callconv(.c) c_int {
    fa.__actions = null;
    return 0;
}
fn posix_spawn_file_actions_destroy(fa: *posix_spawn_file_actions_t) callconv(.c) c_int {
    var op = fa.__actions;
    while (op) |o| {
        op = o.next;
        free(o);
    }
    return 0;
}
fn add(fa: *posix_spawn_file_actions_t, action: Action, path: []const u8) c_int {
    const op: *Action = @ptrCast(@alignCast(malloc(@sizeOf(Action) + path.len + 1) orelse return no(.NOMEM)));
    op.* = action;
    op.next = fa.__actions;
    op.prev = null;
    if (op.next) |next| next.prev = op;
    const to = op.path();
    @memcpy(to[0..path.len], path);
    to[path.len] = 0;
    fa.__actions = op;
    return 0;
}
fn posix_spawn_file_actions_addclose(fa: *posix_spawn_file_actions_t, fd: c_int) callconv(.c) c_int {
    if (fd < 0) return no(.BADF);
    return add(fa, .{ .next = null, .prev = null, .cmd = .close, .fd = fd }, "");
}
fn posix_spawn_file_actions_adddup2(fa: *posix_spawn_file_actions_t, srcfd: c_int, fd: c_int) callconv(.c) c_int {
    if (srcfd < 0 or fd < 0) return no(.BADF);
    return add(fa, .{ .next = null, .prev = null, .cmd = .dup2, .fd = fd, .srcfd = srcfd }, "");
}
fn posix_spawn_file_actions_addopen(noalias fa: *posix_spawn_file_actions_t, fd: c_int, noalias path: [*:0]const u8, flags: c_int, mode: c_uint) callconv(.c) c_int {
    if (fd < 0) return no(.BADF);
    return add(fa, .{ .next = null, .prev = null, .cmd = .open, .fd = fd, .oflag = flags, .mode = mode }, std.mem.span(path));
}
fn posix_spawn_file_actions_addchdir(noalias fa: *posix_spawn_file_actions_t, noalias path: [*:0]const u8) callconv(.c) c_int {
    return add(fa, .{ .next = null, .prev = null, .cmd = .chdir, .fd = -1 }, std.mem.span(path));
}
fn posix_spawn_file_actions_addfchdir(fa: *posix_spawn_file_actions_t, fd: c_int) callconv(.c) c_int {
    if (fd < 0) return no(.BADF);
    return add(fa, .{ .next = null, .prev = null, .cmd = .fchdir, .fd = fd }, "");
}

// ------------------------------------------------------------------------------- The child

const Spawn = struct {
    pipe: [2]c_int,
    oldmask: sigset_t,
    path: [*:0]const u8,
    fa: ?*const posix_spawn_file_actions_t,
    attr: *const posix_spawnattr_t,
    argv: Args,
    envp: Args,
};

fn sysDup2(old: c_int, new: c_int) isize {
    return if (comptime sys.has("dup2")) __syscall(.dup2, .{ old, new }) else __syscall(.dup3, .{ old, new, 0 });
}
fn sysOpen(path: [*:0]const u8, flags: c_int, mode: c_uint) isize {
    const all = flags | @as(c_int, sys.O.LARGEFILE);
    return if (comptime sys.has("open"))
        __syscall(.open, .{ path, all, mode })
    else
        __syscall(.openat, .{ sys.AT.FDCWD, path, all, mode });
}

/// It has the memory of its parent, which sleeps, and a small stack.
fn child(arg: ?*anyopaque) callconv(.c) c_int {
    const args: *Spawn = @ptrCast(@alignCast(arg));
    var p = args.pipe[1];
    _ = close(args.pipe[0]);
    const r = prepare(args, &p);
    var e: c_int = @intCast(-r);
    if (r == 0) {
        _ = (args.attr.__fn orelse &execve)(args.path, args.argv, args.envp);
        e = internal.getErrno();
    }
    // Four bytes are written all at once.
    if (e != 0) while (true) {
        const written = __syscall(.write, .{ p, &e, @as(usize, @sizeOf(c_int)) });
        if (written >= 0 or written == internal.neg(.PIPE)) break;
    };
    _exit(127);
}

fn prepare(args: *const Spawn, p: *c_int) isize {
    const SIG_IGN: internal.SigactionHandler = @ptrFromInt(1);
    const attr = args.attr;
    const flags = attr.__flags;
    var r: isize = 0;

    // No handler may run here, where it would change the parent's memory. So all go before
    // signals are unblocked. Only those that ever had one have to be looked at.
    var hset: sigset_t = .{};
    signal.__get_handler_set(&hset);
    for (1..internal._NSIG) |number| {
        const sig: c_int = @intCast(number);
        var sa: internal.struct_sigaction = .{};
        if (flags & SETSIGDEF == 0 or signal.sigismember(&attr.__def, sig) == 0) {
            if (signal.sigismember(&hset, sig) == 0) continue;
            if (sig >= internal.SIGTIMER and sig <= internal.SIGSYNCCALL) {
                sa.sa_handler = SIG_IGN;
            } else {
                _ = internal.__libc_sigaction(sig, null, &sa);
                if (sa.sa_handler == SIG_IGN) continue;
                sa.sa_handler = null;
            }
        }
        _ = internal.__libc_sigaction(sig, &sa, null);
    }

    if (flags & SETSID != 0) {
        r = __syscall(.setsid, .{});
        if (r < 0) return r;
    }
    if (flags & SETPGROUP != 0) {
        r = __syscall(.setpgid, .{ 0, attr.__pgrp });
        if (r != 0) return r;
    }
    // Not the functions of C, which would change the user of all the parent's threads.
    if (flags & RESETIDS != 0) {
        r = __syscall(sys.nr.setgid, .{__syscall(comptime sys.first(&.{ "getgid32", "getgid" }), .{})});
        if (r != 0) return r;
        r = __syscall(sys.nr.setuid, .{__syscall(comptime sys.first(&.{ "getuid32", "getuid" }), .{})});
        if (r != 0) return r;
    }

    if (args.fa) |fa| if (fa.__actions) |last| {
        var first = last;
        while (first.next) |next| first = next;
        var action: ?*Action = first;
        while (action) |op| : (action = op.prev) {
            // The pipe to the parent goes out of the way.
            if (op.fd == p.*) {
                r = __syscall(.dup, .{p.*});
                if (r < 0) return r;
                _ = __syscall(.close, .{p.*});
                p.* = @intCast(r);
            }
            r = act(op, p.*);
            if (r < 0) return r;
        }
    };

    // A copy does not have this. F_DUPFD_CLOEXEC would not work on old kernels.
    _ = __syscall(sys.nr.fcntl, .{ p.*, sys.F.SETFD, sys.FD_CLOEXEC });

    const mask = if (flags & SETSIGMASK != 0) &attr.__mask else &args.oldmask;
    _ = @import("../thread/misc.sig").pthread_sigmask(linux.SIG.SETMASK, mask, null);
    return 0;
}

fn act(op: *Action, pipe: c_int) isize {
    switch (op.cmd) {
        .close => {
            _ = __syscall(.close, .{op.fd});
            return 0;
        },
        .dup2 => {
            if (op.srcfd == pipe) return internal.neg(.BADF);
            if (op.srcfd != op.fd) return sysDup2(op.srcfd, op.fd);
            // It only stays open.
            const old = __syscall(sys.nr.fcntl, .{ op.fd, sys.F.GETFD });
            return __syscall(sys.nr.fcntl, .{ op.fd, sys.F.SETFD, old & ~@as(isize, sys.FD_CLOEXEC) });
        },
        .open => {
            const fd = sysOpen(op.path(), op.oflag, op.mode);
            if (fd < 0 or fd == op.fd) return fd;
            const r = sysDup2(@intCast(fd), op.fd);
            if (r >= 0) _ = __syscall(.close, .{fd});
            return r;
        },
        .chdir => return __syscall(.chdir, .{op.path()}),
        .fchdir => return __syscall(.fchdir, .{op.fd}),
    }
}

// ------------------------------------------------------------------------------ The parent

pub fn posix_spawn(
    noalias res: ?*c_int,
    noalias path: [*:0]const u8,
    fa: ?*const posix_spawn_file_actions_t,
    noalias attr: ?*const posix_spawnattr_t,
    argv: Args,
    envp: Args,
) callconv(.c) c_int {
    const misc = @import("../thread/misc.sig");
    const CLONE_VM_VFORK_SIGCHLD = 0x4100 | exec.SIGCHLD;
    // `__execvpe` has a path on it.
    var stack: [4 * 4096]u8 align(16) = undefined;
    const default: posix_spawnattr_t = .{};
    var cs: c_int = undefined;
    _ = internal.__pthread_setcancelstate(internal.PTHREAD_CANCEL_DISABLE, &cs);
    defer _ = internal.__pthread_setcancelstate(cs, null);

    var args: Spawn = .{
        .pipe = undefined,
        .oldmask = undefined,
        .path = path,
        .fa = fa,
        .attr = attr orelse &default,
        .argv = argv,
        .envp = envp,
    };
    _ = misc.pthread_sigmask(linux.SIG.BLOCK, &sigset_t.all, &args.oldmask);
    defer _ = misc.pthread_sigmask(linux.SIG.SETMASK, &args.oldmask, null);

    // `abort` may not change what SIGABRT does now, and no fork may get the pipe.
    const abort_lock = &@import("../exit.sig").__abort_lock[0];
    internal.__lock(abort_lock);
    if (pipe2(&args.pipe, sys.O.CLOEXEC) != 0) {
        const e = internal.getErrno();
        internal.__unlock(abort_lock);
        return e;
    }
    const pid = internal.__clone(&child, @ptrFromInt(@intFromPtr(&stack) + stack.len), CLONE_VM_VFORK_SIGCHLD, &args, null, 0, null);
    _ = close(args.pipe[1]);
    internal.__unlock(abort_lock);

    var ec: c_int = 0;
    if (pid > 0) {
        if (read(args.pipe[0], &ec, @sizeOf(c_int)) != @sizeOf(c_int)) {
            ec = 0;
        } else {
            var status: c_int = undefined;
            _ = exec.waitpid(pid, &status, 0);
        }
    } else {
        ec = -pid;
    }
    _ = close(args.pipe[0]);
    if (ec == 0) if (res) |to| {
        to.* = pid;
    };
    return ec;
}

fn posix_spawnp(
    noalias res: ?*c_int,
    noalias file: [*:0]const u8,
    fa: ?*const posix_spawn_file_actions_t,
    noalias attr: ?*const posix_spawnattr_t,
    argv: Args,
    envp: Args,
) callconv(.c) c_int {
    var with_path: posix_spawnattr_t = if (attr) |given| given.* else .{};
    with_path.__fn = &exec.__execvpe;
    return posix_spawn(res, file, fa, &with_path, argv, envp);
}

fn system(cmd: ?[*:0]const u8) callconv(.c) c_int {
    const SIGINT = 2;
    const SIGQUIT = 3;
    const SIG_IGN: internal.SigactionHandler = @ptrFromInt(1);
    internal.__testcancel();
    const command = cmd orelse return 1;

    var sa: internal.struct_sigaction = .{ .sa_handler = SIG_IGN };
    var oldint: internal.struct_sigaction = undefined;
    var oldquit: internal.struct_sigaction = undefined;
    var old: sigset_t = .{};
    _ = signal.__sigaction(SIGINT, &sa, &oldint);
    _ = signal.__sigaction(SIGQUIT, &sa, &oldquit);
    _ = signal.sigaddset(&sa.sa_mask, exec.SIGCHLD);
    _ = signal.sigprocmask(linux.SIG.BLOCK, &sa.sa_mask, &old);

    var attr: posix_spawnattr_t = .{ .__flags = SETSIGDEF | SETSIGMASK, .__mask = old };
    if (oldint.sa_handler != SIG_IGN) _ = signal.sigaddset(&attr.__def, SIGINT);
    if (oldquit.sa_handler != SIG_IGN) _ = signal.sigaddset(&attr.__def, SIGQUIT);
    const argv = [_:null]?[*:0]const u8{ "sh", "-c", command };
    var pid: c_int = undefined;
    var status: c_int = -1;
    const e = posix_spawn(&pid, "/bin/sh", null, &attr, &argv, @import("../env.sig").__environ);

    if (e == 0) while (exec.waitpid(pid, &status, 0) < 0 and internal.getErrno() == no(.INTR)) {};
    _ = signal.__sigaction(SIGINT, &oldint, null);
    _ = signal.__sigaction(SIGQUIT, &oldquit, null);
    _ = signal.sigprocmask(linux.SIG.SETMASK, &old, null);
    if (e != 0) internal.setErrno(e);
    return status;
}

test "flags" {
    var attr: posix_spawnattr_t = undefined;
    var flags: c_short = undefined;
    _ = posix_spawnattr_init(&attr);
    try std.testing.expectEqual(@as(c_int, 0), posix_spawnattr_setflags(&attr, SETSID | SETSIGDEF));
    try std.testing.expectEqual(no(.INVAL), posix_spawnattr_setflags(&attr, 256));
    _ = posix_spawnattr_getflags(&attr, &flags);
    try std.testing.expectEqual(@as(c_short, SETSID | SETSIGDEF), flags);
}
