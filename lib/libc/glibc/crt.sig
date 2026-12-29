//! `Scrt1.o`/`crt1.o` of a dynamically linked glibc program, for when no C compiler is available to
//! build glibc's own `start.S` and `init.c`. See also `nonshared.sig`.

const std = @import("std");
const builtin = @import("builtin");

pub const panic = std.debug.no_panic;

const Main = fn (c_int, [*]?[*:0]u8, [*]?[*:0]u8) callconv(.c) c_int;
const Init = fn (c_int, [*]?[*:0]u8, [*]?[*:0]u8) callconv(.c) void;
const Fini = fn () callconv(.c) void;

const program = struct {
    extern fn main(c_int, [*]?[*:0]u8, [*]?[*:0]u8) callconv(.c) c_int;

    /// In `libc_nonshared.a`, only of glibc before 2.34.
    extern fn __libc_csu_init(c_int, [*]?[*:0]u8, [*]?[*:0]u8) callconv(.c) void;
    extern fn __libc_csu_fini() callconv(.c) void;
};

extern fn __libc_start_main(
    main: *const Main,
    argc: c_int,
    argv: [*]?[*:0]u8,
    init: ?*const Init,
    fini: ?*const Fini,
    rtld_fini: ?*const Fini,
    stack_end: *anyopaque,
) callconv(.c) c_int;

/// Until glibc 2.33 the program runs its own constructors; since then the C library does.
const old_init_fini = builtin.os.versionRange().gnuLibCVersion().?.order(.{ .major = 2, .minor = 34, .patch = 0 }) == .lt;

comptime {
    @export(&start, .{ .name = "_start" });
    @export(&stdin_used, .{ .name = "_IO_stdin_used" });
}

/// The C library looks whether the program has this symbol; its value is historical.
const stdin_used: c_int = 0x20001;

/// The dynamic linker passes a function to call at exit in a register, and `argc`, `argv` and the
/// environment on the stack.
fn start() callconv(.naked) noreturn {
    if (builtin.unwind_tables != .none or !builtin.strip_debug_info) asm volatile (switch (builtin.cpu.arch) {
            .aarch64, .aarch64be => ".cfi_undefined lr",
            .arm, .armeb, .thumb, .thumbeb => "",
            .riscv32, .riscv64 => if (builtin.zig_backend == .stage2_riscv64) "" else ".cfi_undefined ra",
            .x86 => ".cfi_undefined %%eip",
            .x86_64 => ".cfi_undefined %%rip",
            else => @compileError("the C runtime of glibc needs a C compiler on this architecture"),
        });

    if (builtin.cpu.arch.isRiscv() and builtin.zig_backend != .stage2_riscv64) asm volatile (
        \\ .weak __global_pointer$
        \\ .hidden __global_pointer$
        \\ .option push
        \\ .option norelax
        \\ lla gp, __global_pointer$
        \\ .option pop
    );

    asm volatile (switch (builtin.cpu.arch) {
            .x86_64 =>
            \\ xorl %%ebp, %%ebp
            \\ movq %%rdx, %%rsi
            \\ movq %%rsp, %%rdi
            \\ andq $-16, %%rsp
            \\ callq %[enter:P]
            ,
            .x86 =>
            \\ xorl %%ebp, %%ebp
            \\ movl %%esp, %%eax
            \\ andl $-16, %%esp
            \\ subl $8, %%esp
            \\ pushl %%edx
            \\ pushl %%eax
            \\ calll %[enter:P]
            ,
            .aarch64, .aarch64be =>
            \\ mov fp, #0
            \\ mov lr, #0
            \\ mov x1, x0
            \\ mov x0, sp
            \\ and sp, x0, #-16
            \\ b %[enter]
            ,
            .arm, .armeb, .thumb, .thumbeb =>
            \\ movs v1, #0
            \\ mov r7, v1
            \\ mov r11, v1
            \\ mov lr, v1
            \\ mov a2, a1
            \\ mov a1, sp
            \\ subs v1, #16
            \\ ands v1, a1
            \\ mov sp, v1
            \\ b %[enter]
            ,
            .riscv32, .riscv64 =>
            \\ li fp, 0
            \\ li ra, 0
            \\ mv a1, a0
            \\ mv a0, sp
            \\ andi sp, sp, -16
            \\ tail %[enter]
            ,
            else => @compileError("the C runtime of glibc needs a C compiler on this architecture"),
        }
        :
        : [enter] "X" (&enter),
    );
}

fn enter(stack: [*]usize, rtld_fini: ?*const Fini) callconv(.c) noreturn {
    @setRuntimeSafety(false);
    @disableInstrumentation();
    _ = __libc_start_main(
        &program.main,
        @intCast(stack[0]),
        @ptrCast(stack + 1),
        if (old_init_fini) &program.__libc_csu_init else null,
        if (old_init_fini) &program.__libc_csu_fini else null,
        rtld_fini,
        stack,
    );
    @trap();
}
