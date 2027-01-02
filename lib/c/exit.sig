//! The end of a process.

const builtin = @import("builtin");
const std = @import("std");
const linux = std.os.linux;

const symbol = @import("../c.sig").symbol;
const internal = @import("internal.sig");
const signal = @import("signal.sig");
const __syscall = internal.__syscall;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&_Exit, "_Exit");
        symbol(&exit, "exit");
        symbol(&quick_exit, "quick_exit");
        symbol(&abort, "abort");
        symbol(&__abort_lock, "__abort_lock");
        symbol(&__assert_fail, "__assert_fail");
        symbol(&atexit, "atexit");
        symbol(&at_quick_exit, "at_quick_exit");
        symbol(&__cxa_atexit, "__cxa_atexit");
        symbol(&__cxa_finalize, "__cxa_finalize");
        if (builtin.cpu.arch.isArm()) symbol(&__aeabi_atexit, "__aeabi_atexit");
        symbol(&__atexit_lockptr, "__atexit_lockptr");
        symbol(&__at_quick_exit_lockptr, "__at_quick_exit_lockptr");
        symbol(&__funcs_on_exit, "__funcs_on_exit");
        symbol(&__funcs_on_quick_exit, "__funcs_on_quick_exit");
        symbol(&__libc_exit_fini, "__libc_exit_fini");
    }
}

pub fn _Exit(code: c_int) callconv(.c) noreturn {
    _ = __syscall(.exit_group, .{code});
    while (true) _ = __syscall(.exit, .{code});
}

// ---------------------------------------------------------------------------- Functions to call

const COUNT = 32;
const Func = *const fn (?*anyopaque) callconv(.c) void;
const Plain = *const fn () callconv(.c) void;

/// The first 32 need no memory.
const List = extern struct { next: ?*List, f: [COUNT]Func, a: [COUNT]?*anyopaque };
var first_list: List = undefined;
var head: ?*List = null;
var slot: usize = 0;
var exit_lock: c_int = 0;
pub const __atexit_lockptr: *c_int = &exit_lock;

extern "c" fn calloc(n: usize, size: usize) ?*anyopaque;

fn __funcs_on_exit() callconv(.c) void {
    internal.__lock(&exit_lock);
    // A function may add others, which come next.
    while (head) |list| {
        if (slot == 0) {
            head = list.next;
            slot = COUNT;
            continue;
        }
        slot -= 1;
        const func = list.f[slot];
        const arg = list.a[slot];
        internal.__unlock(&exit_lock);
        func(arg);
        internal.__lock(&exit_lock);
    }
}

/// Nothing is ever unloaded.
fn __cxa_finalize(_: ?*anyopaque) callconv(.c) void {}

pub fn __cxa_atexit(func: Func, arg: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
    internal.__lock(&exit_lock);
    defer internal.__unlock(&exit_lock);
    if (head == null) {
        first_list.next = null;
        head = &first_list;
        // After `exit` has called all, the slot may be that of a list which is gone.
        slot = 0;
    }
    if (slot == COUNT) {
        const new: *List = @ptrCast(@alignCast(calloc(1, @sizeOf(List)) orelse return -1));
        new.next = head;
        head = new;
        slot = 0;
    }
    head.?.f[slot] = func;
    head.?.a[slot] = arg;
    slot += 1;
    return 0;
}
fn callPlain(p: ?*anyopaque) callconv(.c) void {
    @as(Plain, @ptrFromInt(@intFromPtr(p)))();
}
fn atexit(func: Plain) callconv(.c) c_int {
    return __cxa_atexit(&callPlain, @ptrFromInt(@intFromPtr(func)), null);
}
fn __aeabi_atexit(obj: ?*anyopaque, func: Func, dso: ?*anyopaque) callconv(.c) c_int {
    return __cxa_atexit(func, obj, dso);
}

var quick_funcs: [COUNT]Plain = undefined;
var quick_count: usize = 0;
var quick_lock: c_int = 0;
pub const __at_quick_exit_lockptr: *c_int = &quick_lock;

fn __funcs_on_quick_exit() callconv(.c) void {
    internal.__lock(&quick_lock);
    while (quick_count > 0) {
        quick_count -= 1;
        const func = quick_funcs[quick_count];
        internal.__unlock(&quick_lock);
        func();
        internal.__lock(&quick_lock);
    }
}
fn at_quick_exit(func: Plain) callconv(.c) c_int {
    internal.__lock(&quick_lock);
    defer internal.__unlock(&quick_lock);
    if (quick_count == COUNT) return -1;
    quick_funcs[quick_count] = func;
    quick_count += 1;
    return 0;
}

// ------------------------------------------------------------------------------- The normal end

/// Writes what is left in the buffers of files.
extern "c" fn __stdio_exit() void;

fn __libc_exit_fini() callconv(.c) void {
    const env = @import("env.sig");
    const begin = env.boundary("__fini_array_start");
    var a = env.boundary("__fini_array_end");
    while (a > begin) {
        a -= @sizeOf(Plain);
        @as(*const Plain, @ptrFromInt(a)).*();
    }
    if (@extern(?Plain, .{ .name = "_fini", .linkage = .weak })) |fini| fini();
}

pub fn exit(code: c_int) callconv(.c) noreturn {
    __funcs_on_exit();
    __libc_exit_fini();
    __stdio_exit();
    _Exit(code);
}
fn quick_exit(code: c_int) callconv(.c) noreturn {
    __funcs_on_quick_exit();
    _Exit(code);
}

// ---------------------------------------------------------------------------- The sudden end

/// Held while what SIGABRT does, or the process as a whole, changes.
pub var __abort_lock: [1]c_int = .{0};

pub fn abort() callconv(.c) noreturn {
    const SIGABRT = 6;
    const SIGKILL = 9;
    _ = signal.raise(SIGABRT);

    // There is a handler that returned, or the signal is blocked or ignored. The lock keeps
    // others from setting a handler again. It is never given back.
    internal.__block_all_sigs(null);
    internal.__lock(&__abort_lock[0]);
    const default = std.mem.zeroes(signal.KernelAction);
    _ = __syscall(.rt_sigaction, .{ SIGABRT, &default, null, internal.kernel_sigset_size });
    _ = __syscall(.tkill, .{ internal.__pthread_self().tid, SIGABRT });
    var mask: internal.sigset_t = .{};
    mask.__bits[0] = 1 << (SIGABRT - 1);
    _ = __syscall(.rt_sigprocmask, .{ linux.SIG.UNBLOCK, &mask, null, internal.kernel_sigset_size });

    // This cannot be reached.
    _ = signal.raise(SIGKILL);
    _Exit(127);
}

extern "c" const stderr: *internal.FILE;
extern "c" fn fprintf(noalias f: *internal.FILE, noalias format: [*:0]const u8, ...) c_int;

fn __assert_fail(expr: [*:0]const u8, file: [*:0]const u8, line: c_int, func: ?[*:0]const u8) callconv(.c) noreturn {
    _ = fprintf(stderr, "Assertion failed: %s (%s: %s: %d)\n", expr, file, func, line);
    abort();
}
