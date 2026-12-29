//! `libc_nonshared.a` of glibc: the functions a program has to bring itself because they depend on
//! which file calls them. Used when no C compiler is available to build glibc's own sources. See
//! also `crt.sig`.

const std = @import("std");
const builtin = @import("builtin");
const arch = builtin.cpu.arch;

pub const panic = std.debug.no_panic;

const version = builtin.os.versionRange().gnuLibCVersion().?;

comptime {
    symbol(&atexit, "atexit", .strong);
    symbol(&at_quick_exit, "at_quick_exit", .strong);
    symbol(&pthread_atfork, "__pthread_atfork", .strong);
    symbol(&pthread_atfork, "pthread_atfork", .weak);
    symbol(&stack_chk_fail_local, "__stack_chk_fail_local", .strong);

    // `stat` and its relatives were not in the shared library until glibc 2.33.
    if (version.order(.{ .major = 2, .minor = 33, .patch = 0 }) == .lt) {
        inline for (.{ "", "64" }) |suffix| {
            const f = Stat(suffix);
            symbol(&f.stat, "stat" ++ suffix, .weak);
            symbol(&f.fstat, "fstat" ++ suffix, .weak);
            symbol(&f.lstat, "lstat" ++ suffix, .weak);
            symbol(&f.fstatat, "fstatat" ++ suffix, .strong);
        }
        symbol(&mknod, "mknod", .weak);
        symbol(&mknodat, "mknodat", .strong);
    }

    // The program ran its own constructors until glibc 2.34.
    if (version.order(.{ .major = 2, .minor = 34, .patch = 0 }) == .lt) {
        symbol(&csuInit, "__libc_csu_init", .strong);
        symbol(&csuFini, "__libc_csu_fini", .strong);
    }
}

fn symbol(comptime func: *const anyopaque, comptime name: []const u8, comptime linkage: std.lang.GlobalLinkage) void {
    @export(func, .{ .name = name, .linkage = linkage, .visibility = .hidden });
}

const Callback = fn () callconv(.c) void;

/// The address tells the C library which file registered something.
const dso_handle = @extern(*anyopaque, .{ .name = "__dso_handle", .visibility = .hidden });

extern fn __cxa_atexit(func: *const anyopaque, arg: ?*anyopaque, dso: *anyopaque) callconv(.c) c_int;
extern fn __cxa_at_quick_exit(func: *const anyopaque, dso: *anyopaque) callconv(.c) c_int;
extern fn __register_atfork(prepare: ?*const Callback, parent: ?*const Callback, child: ?*const Callback, dso: *anyopaque) callconv(.c) c_int;
extern fn __stack_chk_fail() callconv(.c) noreturn;

fn atexit(func: *const Callback) callconv(.c) c_int {
    return __cxa_atexit(func, null, dso_handle);
}

fn at_quick_exit(func: *const Callback) callconv(.c) c_int {
    return __cxa_at_quick_exit(func, dso_handle);
}

fn pthread_atfork(
    prepare: ?*const Callback,
    parent: ?*const Callback,
    child: ?*const Callback,
) callconv(.c) c_int {
    return __register_atfork(prepare, parent, child, dso_handle);
}

fn stack_chk_fail_local() callconv(.c) noreturn {
    __stack_chk_fail();
}

/// Which layout of `struct stat` the program uses; each architecture numbers its own.
const stat_version: c_int = switch (arch) {
    .x86_64 => 1,
    .x86, .arm, .armeb, .thumb, .thumbeb => 3,
    .aarch64, .aarch64be, .riscv32, .riscv64 => 0,
    else => @compileError("the C runtime of glibc needs a C compiler on this architecture"),
};

const mknod_version: c_int = switch (arch) {
    .x86, .arm, .armeb, .thumb, .thumbeb => 1,
    else => 0,
};

fn Stat(comptime suffix: []const u8) type {
    return struct {
        const xstat = @extern(
            *const fn (c_int, [*:0]const u8, *anyopaque) callconv(.c) c_int,
            .{ .name = "__xstat" ++ suffix },
        );
        const fxstat = @extern(
            *const fn (c_int, c_int, *anyopaque) callconv(.c) c_int,
            .{ .name = "__fxstat" ++ suffix },
        );
        const lxstat = @extern(
            *const fn (c_int, [*:0]const u8, *anyopaque) callconv(.c) c_int,
            .{ .name = "__lxstat" ++ suffix },
        );
        const fxstatat = @extern(
            *const fn (c_int, c_int, [*:0]const u8, *anyopaque, c_int) callconv(.c) c_int,
            .{ .name = "__fxstatat" ++ suffix },
        );

        fn stat(file: [*:0]const u8, buf: *anyopaque) callconv(.c) c_int {
            return xstat(stat_version, file, buf);
        }

        fn fstat(fd: c_int, buf: *anyopaque) callconv(.c) c_int {
            return fxstat(stat_version, fd, buf);
        }

        fn lstat(file: [*:0]const u8, buf: *anyopaque) callconv(.c) c_int {
            return lxstat(stat_version, file, buf);
        }

        fn fstatat(fd: c_int, file: [*:0]const u8, buf: *anyopaque, flag: c_int) callconv(.c) c_int {
            return fxstatat(stat_version, fd, file, buf, flag);
        }
    };
}

extern fn __xmknod(ver: c_int, path: [*:0]const u8, mode: c_uint, dev: *const u64) callconv(.c) c_int;
extern fn __xmknodat(ver: c_int, fd: c_int, path: [*:0]const u8, mode: c_uint, dev: *const u64) callconv(.c) c_int;

fn mknod(path: [*:0]const u8, mode: c_uint, dev: u64) callconv(.c) c_int {
    return __xmknod(mknod_version, path, mode, &dev);
}

fn mknodat(fd: c_int, path: [*:0]const u8, mode: c_uint, dev: u64) callconv(.c) c_int {
    return __xmknodat(mknod_version, fd, path, mode, &dev);
}

const Init = *const fn (c_int, [*]?[*:0]u8, [*]?[*:0]u8) callconv(.c) void;
const init_array_start = @extern([*]const Init, .{ .name = "__init_array_start", .visibility = .hidden });
const init_array_end = @extern([*]const Init, .{ .name = "__init_array_end", .visibility = .hidden });

fn csuInit(argc: c_int, argv: [*]?[*:0]u8, envp: [*]?[*:0]u8) callconv(.c) void {
    @setRuntimeSafety(false);
    const n = (@intFromPtr(init_array_end) - @intFromPtr(init_array_start)) / @sizeOf(Init);
    for (init_array_start[0..n]) |init| init(argc, argv, envp);
}

/// The dynamic linker runs the destructors.
fn csuFini() callconv(.c) void {}
