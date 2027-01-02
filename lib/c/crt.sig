//! `crt1.o` and `Scrt1.o`: what the kernel or the dynamic linker starts. `rcrt1.sig` makes `rcrt1.o`
//! of the same. An object of its own, not a part of `c.sig`.

const std = @import("std");
const builtin = @import("builtin");
const arch = builtin.cpu.arch;
const elf = std.elf;

pub const panic = std.debug.no_panic;

/// Whether the program is position-independent and there is no dynamic linker to relocate it.
const static_pie = @hasDecl(@import("root"), "relocates_itself");

const program = struct {
    extern fn main(c_int, [*:null]?[*:0]u8, ?[*:null]?[*:0]u8) callconv(.c) c_int;
};
extern fn __libc_start_main(
    main: *const @TypeOf(program.main),
    argc: c_int,
    argv: [*:null]?[*:0]u8,
    init: ?*const fn () callconv(.c) void,
    fini: ?*const fn () callconv(.c) void,
    rtld_fini: ?*const fn () callconv(.c) void,
) callconv(.c) c_int;

comptime {
    @export(&start, .{ .name = "_start" });
    // Linkers look for this name there.
    if (arch.isMips()) @export(&start, .{ .name = "__start" });
}

/// The stack has `argc`, `argv`, the environment and the auxiliary vector. See also `std.start`.
fn start() callconv(.naked) noreturn {
    // Nothing called this.
    if (builtin.unwind_tables != .none or !builtin.strip_debug_info) asm volatile (switch (arch) {
            .aarch64, .aarch64be, .powerpc, .powerpcle, .powerpc64, .powerpc64le => ".cfi_undefined lr",
            .hexagon => ".cfi_undefined r31",
            .loongarch32, .loongarch64 => ".cfi_undefined 1",
            .m68k => ".cfi_undefined %%pc",
            .riscv32, .riscv64 => ".cfi_undefined ra",
            .s390x => ".cfi_undefined %%r14",
            .x86 => ".cfi_undefined %%eip",
            .x86_64 => ".cfi_undefined %%rip",
            else => if (arch.isMips()) ".cfi_undefined $ra" else "",
        });

    if (builtin.cpu.arch.isRiscv()) asm volatile (
        \\ .weak __global_pointer$
        \\ .hidden __global_pointer$
        \\ .option push
        \\ .option norelax
        \\ lla gp, __global_pointer$
        \\ .option pop
    );

    asm volatile (switch (arch) {
            .x86_64 =>
            \\ xorl %%ebp, %%ebp
            \\ movq %%rsp, %%rdi
            \\ andq $-16, %%rsp
            \\ callq %[enter:P]
            ,
            .x86 =>
            \\ xorl %%ebp, %%ebp
            \\ movl %%esp, %%eax
            \\ andl $-16, %%esp
            \\ subl $12, %%esp
            \\ pushl %%eax
            \\ calll %[enter:P]
            ,
            .aarch64, .aarch64be =>
            \\ mov fp, #0
            \\ mov lr, #0
            \\ mov x0, sp
            \\ and sp, x0, #-16
            \\ b %[enter]
            ,
            .arm, .armeb, .thumb, .thumbeb =>
            // Note that this code must work for Thumb-1.
            // r7 = FP (local), r11 = FP (unwind)
            \\ movs v1, #0
            \\ mov r7, v1
            \\ mov r11, v1
            \\ mov lr, v1
            \\ mov a1, sp
            \\ subs v1, #16
            \\ ands v1, a1
            \\ mov sp, v1
            \\ b %[enter]
            ,
            .hexagon =>
            // r29 = SP, r30 = FP, r31 = LR
            \\ r30 = #0
            \\ r31 = #0
            \\ r0 = r29
            \\ r29 = and(r29, #-8)
            \\ memw(r29 + #-8) = r29
            \\ r29 = add(r29, #-8)
            \\ jump %[enter]
            ,
            .loongarch32 =>
            \\ move $fp, $zero
            \\ move $ra, $zero
            \\ move $a0, $sp
            \\ srli.w $sp, $sp, 4
            \\ slli.w $sp, $sp, 4
            \\ b %[enter]
            ,
            .loongarch64 =>
            \\ move $fp, $zero
            \\ move $ra, $zero
            \\ move $a0, $sp
            \\ bstrins.d $sp, $zero, 3, 0
            \\ b %[enter]
            ,
            .riscv32, .riscv32be, .riscv64, .riscv64be =>
            \\ li fp, 0
            \\ li ra, 0
            \\ mv a0, sp
            \\ andi sp, sp, -16
            \\ tail %[enter]
            ,
            .m68k =>
            // Note that the - 8 is needed because pc in the jsr instruction points into the middle
            // of the jsr instruction. (The lea is 6 bytes, the jsr is 4 bytes.)
            \\ suba.l %%fp, %%fp
            \\ move.l %%sp, %%a0
            \\ move.l %%a0, %%d0
            \\ and.l #-4, %%d0
            \\ move.l %%d0, %%sp
            \\ move.l %%a0, -(%%sp)
            \\ lea %[enter] - . - 8, %%a0
            \\ jsr (%%pc, %%a0)
            ,
            .mips,
            .mipsel,
            .mipsf32,
            .mipsf32el,
            .mipsf64,
            .mipsf64el,
            .mipsf64n8,
            .mipsf64n8el,
            .mipsn8,
            .mipsn8el,
            .mipsr6,
            .mipsr6el,
            =>
            \\ move $fp, $zero
            \\ bal 1f
            \\ .gpword .
            \\ .gpword %[enter]
            \\1:
            // The `gp` register on MIPS serves a similar purpose to `r2` (ToC pointer) on PPC64.
            \\ lw $gp, 0($ra)
            \\ nop
            \\ subu $gp, $ra, $gp
            \\ lw $t9, 4($ra)
            \\ nop
            \\ addu $t9, $t9, $gp
            \\ move $ra, $zero
            \\ move $a0, $sp
            \\ and $sp, -8
            \\ subu $sp, $sp, 16
            \\ jr $t9
            ,
            .mips64,
            .mips64el,
            .mips64n8,
            .mips64n8el,
            .mips64r6,
            .mips64r6el,
            => if (builtin.target.abi.isN32())
                \\ move $fp, $zero
                \\ bal 1f
                \\ .gpword .
                \\ .gpword %[enter]
                \\1:
                // The `gp` register on MIPS serves a similar purpose to `r2` (ToC pointer) on PPC64.
                \\ lw $gp, 0($ra)
                \\ subu $gp, $ra, $gp
                \\ lw $t9, 4($ra)
                \\ addu $t9, $t9, $gp
                \\ move $ra, $zero
                \\ move $a0, $sp
                \\ and $sp, -16
                \\ subu $sp, $sp, 16
                \\ jr $t9
            else
                \\ move $fp, $zero
                // This is needed because early MIPS versions don't support misaligned loads. Without
                // this directive, the hidden `nop` inserted to fill the delay slot after `bal` would
                // cause the two doublewords to be aligned to 4 bytes instead of 8.
                \\ .balign 8
                \\ bal 1f
                \\ .gpdword .
                \\ .gpdword %[enter]
                \\1:
                // The `gp` register on MIPS serves a similar purpose to `r2` (ToC pointer) on PPC64.
                \\ ld $gp, 0($ra)
                \\ dsubu $gp, $ra, $gp
                \\ ld $t9, 8($ra)
                \\ daddu $t9, $t9, $gp
                \\ move $ra, $zero
                \\ move $a0, $sp
                \\ and $sp, -16
                \\ dsubu $sp, $sp, 16
                \\ jr $t9
            ,
            .powerpc, .powerpcle =>
            // Set up the initial stack frame, and clear the back chain pointer.
            // r1 = SP, r31 = FP
            \\ mr 3, 1
            \\ clrrwi 1, 1, 4
            \\ li 0, 0
            \\ stwu 1, -16(1)
            \\ stw 0, 0(1)
            \\ li 31, 0
            \\ mtlr 31
            \\ b %[enter]
            ,
            .powerpc64, .powerpc64le => if (builtin.target.cCallingConvention().? != .powerpc64_elf_v2)
            // The kernel has read the ToC from the description of this function.
            // r1 = SP, r2 = ToC, r31 = FP
            \\ mr 3, 1
            \\ clrrdi 1, 1, 4
            \\ li 0, 0
            \\ stdu 0, -112(1)
            \\ li 31, 0
            \\ mtlr 31
            \\ b %[enter]
            \\ nop
            else
            // Set up the ToC and initial stack frame, and clear the back chain pointer.
            // r1 = SP, r2 = ToC, r31 = FP
            \\ addis 2, 12, .TOC. - %[start]@ha
            \\ addi 2, 2, .TOC. - %[start]@l
            \\ mr 3, 1
            \\ clrrdi 1, 1, 4
            \\ li 0, 0
            \\ stdu 0, -32(1)
            \\ li 31, 0
            \\ mtlr 31
            \\ b %[enter]
            \\ nop
            ,
            .s390x =>
            // Set up the stack frame (register save area and cleared back-chain slot).
            // r11 = FP, r14 = LR, r15 = SP
            \\ lghi %%r11, 0
            \\ lghi %%r14, 0
            \\ lgr %%r2, %%r15
            \\ lghi %%r0, -16
            \\ ngr %%r15, %%r0
            \\ aghi %%r15, -160
            \\ lghi %%r0, 0
            \\ stg  %%r0, 0(%%r15)
            \\ jg %[enter]
            ,
            else => @compileError("unsupported arch"),
        }
        :
        : [start] "X" (&start),
          [enter] "X" (&enter),
    );
}

/// Nothing may need a relocation here, if this is to do them.
fn enter(stack: [*]usize) callconv(.c) noreturn {
    @setRuntimeSafety(false);
    @disableInstrumentation();
    if (static_pie) {
        // After the null pointers that end the arguments and the environment.
        var i = stack[0] + 2;
        while (stack[i] != 0) i += 1;
        i += 1;
        var phdrs: usize = 0;
        var count: usize = 0;
        while (stack[i] != 0) : (i += 2) {
            // Not a `switch`, which could become a table of addresses.
            if (stack[i] == elf.AT.PHDR) phdrs = stack[i + 1];
            if (stack[i] == elf.AT.PHNUM) count = stack[i + 1];
        }
        @call(.always_inline, std.pie.relocate, .{@as([*]const elf.ElfN.Phdr, @ptrFromInt(phdrs))[0..count]});
    }
    // A call, so that no address is read before the relocations.
    @call(.never_inline, run, .{stack});
}

fn run(stack: [*]usize) callconv(.c) noreturn {
    @setRuntimeSafety(false);
    @disableInstrumentation();
    // The library finds `_init` and `_fini` itself.
    _ = __libc_start_main(&program.main, @intCast(stack[0]), @ptrCast(stack + 1), null, null, null);
    @trap();
}
