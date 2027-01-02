//! Multi-target implementation of libc, providing ABI compatibility with
//! bundled libcs.
//!
//! mingw-w64 libc is not fully statically linked, so some symbols don't need
//! to be exported.

const builtin = @import("builtin");
const std = @import("std");

// Avoid dragging in the runtime safety mechanisms into this .o file, unless
// we're trying to test zigc.
pub const panic = if (builtin.is_test)
    std.debug.FullPanic(std.debug.defaultPanic)
else
    std.debug.no_panic;

/// It is possible that this libc is being linked into a different test
/// compilation, as opposed to being tested itself. In such case,
/// `builtin.link_libc` will be `true` along with `builtin.is_test`.
///
/// When we don't have a complete libc, `builtin.link_libc` will be `false` and
/// we will be missing externally provided symbols, such as `_errno` from
/// ucrtbase.dll. In such case, we must avoid analyzing otherwise exported
/// functions because it would cause undefined symbol usage.
///
/// Unfortunately such logic cannot be automatically done in this function body
/// since `func` will always be analyzed by the time we get here, so `comptime`
/// blocks will need to each check for `builtin.link_libc` and skip exports
/// when the exported functions have libc dependencies not provided by this
/// compilation unit.
pub inline fn symbol(comptime func: anytype, comptime name: []const u8) void {
    @export(func, .{
        .name = name,
        // Normally, libc goes into a static archive, making all symbols
        // overridable. However, Sig supports including the libc functions as part
        // of the Sig Compilation Unit, so to support this use case we make all
        // symbols weak.
        .linkage = .weak,
        // For WebAssembly, hidden visibility allows the symbol to be resolved to
        // other modules, but will not export it to the host runtime.
        .visibility = .hidden,
    });
}

/// Given a low-level syscall return value, sets errno and returns `-1`, or on
/// success returns the result.
pub fn errno(syscall_return_value: usize) c_int {
    return switch (builtin.os.tag) {
        .linux => {
            const signed: isize = @bitCast(syscall_return_value);
            const casted: c_int = @intCast(signed);
            if (casted < 0) {
                @branchHint(.unlikely);
                std.c._errno().* = -casted;
                return -1;
            }
            return casted;
        },
        else => comptime unreachable,
    };
}

comptime {
    _ = @import("c/ctype.sig");
    _ = @import("c/fcntl.sig");
    _ = @import("c/inttypes.sig");
    if (!builtin.target.isMinGW()) {
        _ = @import("c/malloc.sig");
    }
    _ = @import("c/math.sig");
    _ = @import("c/pthread.sig");
    _ = @import("c/search.sig");
    _ = @import("c/stdlib.sig");
    _ = @import("c/string.sig");
    _ = @import("c/strings.sig");
    _ = @import("c/stropts.sig");

    _ = @import("c/sys/capability.sig");
    _ = @import("c/sys/file.sig");
    _ = @import("c/sys/mman.sig");
    _ = @import("c/sys/reboot.sig");
    _ = @import("c/sys/utsname.sig");

    _ = @import("c/unistd.sig");
    _ = @import("c/wchar.sig");
    _ = @import("c/wctype.sig");

    _ = @import("c/complex.sig");
    if (builtin.target.isMuslLibC()) _ = @import("c/crypt.sig");
    if (builtin.target.isMuslLibC()) _ = @import("c/fenv.sig");
    if (builtin.target.isMuslLibC()) _ = @import("c/locale.sig");
    if (builtin.target.isMuslLibC()) _ = @import("c/multibyte.sig");
    if (builtin.target.isMuslLibC()) _ = @import("c/network.sig");
    if (builtin.target.isMuslLibC()) _ = @import("c/passwd.sig");
    if (builtin.target.isMuslLibC()) _ = @import("c/prng.sig");
    if (builtin.target.isMuslLibC()) _ = @import("c/regex.sig");
    if (builtin.target.isMuslLibC()) _ = @import("c/setjmp.sig");
    if (builtin.target.isMuslLibC()) _ = @import("c/stdio.sig");
    if (builtin.target.isMuslLibC()) _ = @import("c/temp.sig");
    if (builtin.target.isMuslLibC()) _ = @import("c/time.sig");
    if (builtin.target.isMuslLibC()) _ = @import("c/internal.sig");
    if (builtin.target.isMuslLibC()) _ = @import("c/signal.sig");
    if (builtin.target.isMuslLibC()) _ = @import("c/process.sig");
    if (builtin.target.isMuslLibC()) _ = @import("c/env.sig");
    if (builtin.target.isMuslLibC()) _ = @import("c/exit.sig");
    if (builtin.target.isMuslLibC()) _ = @import("c/aio.sig");
    if (builtin.target.isMuslLibC()) _ = @import("c/ldso.sig");
    if (builtin.target.isMuslLibC()) _ = @import("c/conf.sig");
    if (builtin.target.isMuslLibC()) _ = @import("c/dirent.sig");
    if (builtin.target.isMuslLibC()) _ = @import("c/errno.sig");
    if (builtin.target.isMuslLibC()) _ = @import("c/ipc.sig");
    if (builtin.target.isMuslLibC()) _ = @import("c/legacy.sig");
    if (builtin.target.isMuslLibC()) _ = @import("c/linux.sig");
    if (builtin.target.isMuslLibC()) _ = @import("c/misc.sig");
    if (builtin.target.isMuslLibC()) _ = @import("c/mq.sig");
    if (builtin.target.isMuslLibC()) _ = @import("c/sched.sig");
    if (builtin.target.isMuslLibC()) _ = @import("c/select.sig");
    if (builtin.target.isMuslLibC()) _ = @import("c/stat.sig");
    if (builtin.target.isMuslLibC()) _ = @import("c/termios.sig");

    if (builtin.target.isMinGW()) _ = @import("c/mingw/crt.sig");
    if (builtin.target.isMinGW()) _ = @import("c/mingw/delay.sig");
    if (builtin.target.isMinGW()) _ = @import("c/mingw/dirent.sig");
    if (builtin.target.isMinGW()) _ = @import("c/mingw/fenv.sig");
    if (builtin.target.isMinGW()) _ = @import("c/mingw/getopt.sig");
    if (builtin.target.isMinGW()) _ = @import("c/mingw/misc.sig");
    if (builtin.target.isMinGW()) _ = @import("c/mingw/printf.sig");
    if (builtin.target.isMinGW()) _ = @import("c/mingw/scanf.sig");
    if (builtin.target.isMinGW()) _ = @import("c/mingw/strtod.sig");
    if (builtin.target.isMinGW()) _ = @import("c/mingw/thread.sig");
    if (builtin.target.isMinGW()) _ = @import("c/mingw/file.sig");
    if (builtin.target.isMinGW()) _ = @import("c/mingw/winsock.sig");
    if (builtin.target.isMinGW()) _ = @import("c/mingw/dxerr.sig");
    if (builtin.target.isMinGW()) _ = @import("c/mingw/libsrc.sig");
    if (builtin.target.isMinGW()) _ = @import("c/mingw/wide.sig");
}
