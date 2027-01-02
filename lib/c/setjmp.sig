//! `setjmp` and `longjmp`: the registers that a function has to preserve, into a `jmp_buf` and back.
//! The layouts are musl's; `sigsetjmp` and programs compiled before depend on them.
//!
//! x86-64: Copyright 2011-2012 Nicholas J. Kain, licensed under standard MIT license

const builtin = @import("builtin");
const std = @import("std");
const symbol = @import("../c.sig").symbol;

comptime {
    if (builtin.target.isMuslLibC()) {
        if (whole_text) |text| {
            asm (text);
        } else {
            symbol(&code.setjmp, "setjmp");
            symbol(&code.setjmp, "_setjmp");
            symbol(&code.setjmp, "__setjmp");
            // For `sigsetjmp`.
            switch (arch) {
                .x86, .m68k, .s390x, .powerpc, .powerpcle => symbol(&code.setjmp, "___setjmp"),
                else => {},
            }
            symbol(&code.longjmp, "longjmp");
            symbol(&code.longjmp, "_longjmp");
            if (arch.isRiscv()) symbol(&code.longjmp, "__longjmp");
        }
    }
}

const arch = builtin.cpu.arch;
const soft = builtin.abi.float() == .soft;

const code = switch (arch) {
    .x86 => x86,
    .x86_64 => x86_64,
    .aarch64, .aarch64be => aarch64,
    .riscv32, .riscv32be, .riscv64, .riscv64be => riscv,
    .loongarch32, .loongarch64 => loongarch,
    .s390x => s390x,
    .m68k => m68k,
    .powerpc, .powerpcle => powerpc,
    .hexagon => hexagon,
    else => if (arch.isMips32()) mips32 else if (arch.isMips64()) mips64 else @compileError("no setjmp for this processor"),
};

/// What cannot be a function of Sig: it needs the distance to `__hwcap`, or has two entries.
const whole_text: ?[]const u8 = switch (arch) {
    .arm, .armeb, .thumb, .thumbeb => arm_text,
    .powerpc64, .powerpc64le => powerpc64_text,
    .powerpc, .powerpcle => if (soft) powerpc_soft_text else null,
    else => null,
};

/// A line for each register from `first` to `last`, at offsets that grow by `step`. `line` has a
/// place for the number of the register and one for the offset.
fn each(comptime line: []const u8, comptime first: usize, comptime last: usize, comptime offset: usize, comptime step: usize) []const u8 {
    comptime {
        @setEvalBranchQuota(20_000);
        var text: []const u8 = "";
        for (first..last + 1, 0..) |register, i|
            text = text ++ std.fmt.comptimePrint(line ++ "\n", .{ register, offset + i * step });
        return text;
    }
}
/// The floating-point registers that o32 and n32 preserve.
fn evenOf20To30(comptime access: []const u8, comptime offset: usize) []const u8 {
    comptime {
        @setEvalBranchQuota(20_000);
        var text: []const u8 = "";
        for (0..6) |i| text = text ++ std.fmt.comptimePrint(" {s} $f{d}, {d}($4)\n", .{ access, 20 + 2 * i, offset + 8 * i });
        return text;
    }
}

const x86 = struct {
    fn setjmp() callconv(.naked) void {
        asm volatile (
            \\ endbr32
            \\ movl 4(%%esp), %%eax
            \\ movl %%ebx, (%%eax)
            \\ movl %%esi, 4(%%eax)
            \\ movl %%edi, 8(%%eax)
            \\ movl %%ebp, 12(%%eax)
            \\ leal 4(%%esp), %%ecx
            \\ movl %%ecx, 16(%%eax)
            \\ movl (%%esp), %%ecx
            \\ movl %%ecx, 20(%%eax)
            \\ xorl %%eax, %%eax
            \\ retl
        );
    }
    // The jump has the prefix notrack: what is behind a call has no endbr.
    fn longjmp() callconv(.naked) void {
        asm volatile (
            \\ endbr32
            \\ movl 4(%%esp), %%edx
            \\ movl 8(%%esp), %%eax
            \\ cmpl $1, %%eax
            \\ adcl $0, %%eax
            \\ movl (%%edx), %%ebx
            \\ movl 4(%%edx), %%esi
            \\ movl 8(%%edx), %%edi
            \\ movl 12(%%edx), %%ebp
            \\ movl 16(%%edx), %%esp
            \\ .byte 0x3e
            \\ jmp *20(%%edx)
        );
    }
};

/// Also x32, where addresses have a slot of 8 bytes as well.
const x86_64 = struct {
    fn setjmp() callconv(.naked) void {
        asm volatile (
            \\ endbr64
            \\ movq %%rbx, (%%rdi)
            \\ movq %%rbp, 8(%%rdi)
            \\ movq %%r12, 16(%%rdi)
            \\ movq %%r13, 24(%%rdi)
            \\ movq %%r14, 32(%%rdi)
            \\ movq %%r15, 40(%%rdi)
            \\ leaq 8(%%rsp), %%rdx
            \\ movq %%rdx, 48(%%rdi)
            \\ movq (%%rsp), %%rdx
            \\ movq %%rdx, 56(%%rdi)
            \\ xorl %%eax, %%eax
            \\ retq
        );
    }
    // The jump has the prefix notrack: what is behind a call has no endbr.
    fn longjmp() callconv(.naked) void {
        asm volatile (
            \\ endbr64
            \\ xorl %%eax, %%eax
            \\ cmpl $1, %%esi
            \\ adcl %%esi, %%eax
            \\ movq (%%rdi), %%rbx
            \\ movq 8(%%rdi), %%rbp
            \\ movq 16(%%rdi), %%r12
            \\ movq 24(%%rdi), %%r13
            \\ movq 32(%%rdi), %%r14
            \\ movq 40(%%rdi), %%r15
            \\ movq 48(%%rdi), %%rsp
            \\ .byte 0x3e
            \\ jmp *56(%%rdi)
        );
    }
};

/// The `bti c` at the beginning comes from the compiler, as in every function.
const aarch64 = struct {
    const floats = builtin.cpu.has(.aarch64, .fp_armv8);
    const save =
        \\ stp x19, x20, [x0, #0]
        \\ stp x21, x22, [x0, #16]
        \\ stp x23, x24, [x0, #32]
        \\ stp x25, x26, [x0, #48]
        \\ stp x27, x28, [x0, #64]
        \\ stp x29, x30, [x0, #80]
        \\ mov x2, sp
        \\ str x2, [x0, #104]
        \\
    ++ (if (floats)
        \\ stp d8, d9, [x0, #112]
        \\ stp d10, d11, [x0, #128]
        \\ stp d12, d13, [x0, #144]
        \\ stp d14, d15, [x0, #160]
        \\
    else
        "") ++
        \\ mov x0, #0
        \\ ret
    ;
    const restore =
        \\ ldp x19, x20, [x0, #0]
        \\ ldp x21, x22, [x0, #16]
        \\ ldp x23, x24, [x0, #32]
        \\ ldp x25, x26, [x0, #48]
        \\ ldp x27, x28, [x0, #64]
        \\ ldp x29, x30, [x0, #80]
        \\ ldr x2, [x0, #104]
        \\ mov sp, x2
        \\
    ++ (if (floats)
        \\ ldp d8, d9, [x0, #112]
        \\ ldp d10, d11, [x0, #128]
        \\ ldp d12, d13, [x0, #144]
        \\ ldp d14, d15, [x0, #160]
        \\
    else
        "") ++
        \\ cmp w1, #0
        \\ csinc w0, w1, wzr, ne
        \\ ret
    ;

    fn setjmp() callconv(.naked) void {
        asm volatile (save);
    }
    fn longjmp() callconv(.naked) void {
        asm volatile (restore);
    }
};

/// The floating-point registers have slots of 8 bytes, whatever their size.
const riscv = struct {
    const word = if (arch.isRiscv32()) 4 else 8;
    const size = if (word == 4) "w" else "d";
    const float_size: ?[]const u8 = switch (builtin.abi.float()) {
        .soft => null,
        .hard32 => "w",
        else => "d",
    };

    fn all(comptime access: []const u8) []const u8 {
        return each(" " ++ access ++ size ++ " s{d}, {d}(a0)", 0, 11, 0, word) ++
            std.fmt.comptimePrint(" {0s}{1s} sp, {2d}(a0)\n {0s}{1s} ra, {3d}(a0)\n", .{ access, size, 12 * word, 13 * word }) ++
            (if (float_size) |f| each(" f" ++ access ++ f ++ " fs{d}, {d}(a0)", 0, 11, 14 * word, 8) else "");
    }
    const save = all("s") ++
        \\ li a0, 0
        \\ ret
    ;
    const restore = all("l") ++
        \\ seqz a0, a1
        \\ add a0, a0, a1
        \\ ret
    ;

    fn setjmp() callconv(.naked) void {
        asm volatile (save);
    }
    fn longjmp() callconv(.naked) void {
        asm volatile (restore);
    }
};

/// All slots have 8 bytes, also where a register has 4.
const loongarch = struct {
    const size = if (arch == .loongarch32) ".w" else ".d";

    fn all(comptime access: []const u8) []const u8 {
        const first = " " ++ access ++ size;
        return first ++ " $ra, $a0, 0\n" ++
            first ++ " $sp, $a0, 8\n" ++
            first ++ " $r21, $a0, 16\n" ++
            first ++ " $fp, $a0, 24\n" ++
            each(first ++ " $s{d}, $a0, {d}", 0, 8, 32, 8) ++
            (if (soft) "" else each(" f" ++ access ++ ".d $fs{d}, $a0, {d}", 0, 7, 104, 8));
    }
    const save = all("st") ++
        \\ move $a0, $zero
        \\ jr $ra
    ;
    const restore = all("ld") ++ " sltui $a0, $a1, 1\n add" ++ size ++ " $a0, $a0, $a1\n jr $ra";

    fn setjmp() callconv(.naked) void {
        asm volatile (save);
    }
    fn longjmp() callconv(.naked) void {
        asm volatile (restore);
    }
};

// The assembler fills the slots behind the jumps of MIPS.

const mips32 = struct {
    fn all(comptime word: []const u8, comptime float: []const u8) []const u8 {
        return " " ++ word ++ " $ra, 0($4)\n " ++ word ++ " $sp, 4($4)\n" ++
            each(" " ++ word ++ " ${d}, {d}($4)", 16, 23, 8, 4) ++
            " " ++ word ++ " $30, 40($4)\n " ++ word ++ " $28, 44($4)\n" ++
            (if (soft) "" else evenOf20To30(float, 56));
    }
    const save = all("sw", "sdc1") ++
        \\ li $2, 0
        \\ jr $ra
    ;
    const restore = all("lw", "ldc1") ++
        \\ sltiu $2, $5, 1
        \\ addu $2, $2, $5
        \\ jr $ra
    ;

    fn setjmp() callconv(.naked) void {
        asm volatile (save);
    }
    fn longjmp() callconv(.naked) void {
        asm volatile (restore);
    }
};

/// n64 and n32, which differ in the floating-point registers that are preserved.
const mips64 = struct {
    const n32 = @sizeOf(usize) == 4;

    fn all(comptime word: []const u8, comptime float: []const u8) []const u8 {
        return " " ++ word ++ " $ra, 0($4)\n " ++ word ++ " $sp, 8($4)\n " ++ word ++ " $gp, 16($4)\n" ++
            each(" " ++ word ++ " ${d}, {d}($4)", 16, 23, 24, 8) ++
            " " ++ word ++ " $30, 88($4)\n" ++
            (if (soft) "" else if (n32)
                evenOf20To30(float, 96)
            else
                each(" " ++ float ++ " $f{d}, {d}($4)", 24, 31, 96, 8));
    }
    const save = all("sd", "sdc1") ++
        \\ li $2, 0
        \\ jr $ra
    ;
    const restore = all("ld", "ldc1") ++
        \\ sltiu $2, $5, 1
        \\ addu $2, $2, $5
        \\ jr $ra
    ;

    fn setjmp() callconv(.naked) void {
        asm volatile (save);
    }
    fn longjmp() callconv(.naked) void {
        asm volatile (restore);
    }
};

const s390x = struct {
    const save = " stmg %%r6, %%r15, 0(%%r2)\n" ++ each(" std %%f{d}, {d}(%%r2)", 8, 15, 80, 8) ++
        \\ lghi %%r2, 0
        \\ br %%r14
    ;
    const restore = " lmg %%r6, %%r15, 0(%%r2)\n" ++ each(" ld %%f{d}, {d}(%%r2)", 8, 15, 80, 8) ++
        \\ ltgr %%r2, %%r3
        \\ bnzr %%r14
        \\ lhi %%r2, 1
        \\ br %%r14
    ;

    fn setjmp() callconv(.naked) void {
        asm volatile (save);
    }
    fn longjmp() callconv(.naked) void {
        asm volatile (restore);
    }
};

const m68k = struct {
    const floats = builtin.cpu.hasAny(.m68k, &.{ .isa_68881, .isa_68882 });
    const save =
        \\ movea.l 4(%%sp), %%a0
        \\ movem.l %%d2-%%d7/%%a2-%%a7, (%%a0)
        \\ move.l (%%sp), 48(%%a0)
        \\
    ++ (if (floats) " fmovem.x %%fp2-%%fp7, 52(%%a0)\n" else "") ++
        \\ clr.l %%d0
        \\ rts
    ;
    const restore =
        \\ movea.l 4(%%sp), %%a0
        \\ move.l 8(%%sp), %%d0
        \\ bne 1f
        \\ move.l #1, %%d0
        \\1:
        \\ movem.l (%%a0), %%d2-%%d7/%%a2-%%a7
        \\
    ++ (if (floats) " fmovem.x 52(%%a0), %%fp2-%%fp7\n" else "") ++
        \\ move.l 48(%%a0), (%%sp)
        \\ rts
    ;

    fn setjmp() callconv(.naked) void {
        asm volatile (save);
    }
    fn longjmp() callconv(.naked) void {
        asm volatile (restore);
    }
};

const hexagon = struct {
    fn setjmp() callconv(.naked) void {
        asm volatile (
            \\ { memd(r0+#0)=r17:16
            \\   memd(r0+#8)=r19:18 }
            \\ { memd(r0+#16)=r21:20
            \\   memd(r0+#24)=r23:22 }
            \\ { memd(r0+#32)=r25:24
            \\   memd(r0+#40)=r27:26 }
            \\ { memd(r0+#48)=r29:28
            \\   memd(r0+#56)=r31:30 }
            \\ r0 = #0
            \\ jumpr r31
        );
    }
    fn longjmp() callconv(.naked) void {
        asm volatile (
            \\ { r17:16=memd(r0+#0)
            \\   r19:18=memd(r0+#8) }
            \\ { r21:20=memd(r0+#16)
            \\   r23:22=memd(r0+#24) }
            \\ { r25:24=memd(r0+#32)
            \\   r27:26=memd(r0+#40) }
            \\ { r29:28=memd(r0+#48)
            \\   r31:30=memd(r0+#56) }
            \\ r0 = r1
            \\ r1 = #0
            \\ p0 = cmp.eq(r0,r1)
            \\ if (!p0) jumpr r31
            \\ r0 = #1
            \\ jumpr r31
        );
    }
};

/// PowerPC of 32 bits: the return address, the stack, the condition register and r14 to r31, then the
/// floating-point registers.
const powerpc = struct {
    const save_general =
        \\ mflr 0
        \\ stw 0, 0(3)
        \\ stw 1, 4(3)
        \\ mfcr 0
        \\ stw 0, 8(3)
        \\
    ++ each(" stw {d}, {d}(3)", 14, 31, 12, 4);
    const saved =
        \\ li 3, 0
        \\ blr
    ;
    const restore_general =
        \\ lwz 0, 0(3)
        \\ mtlr 0
        \\ lwz 1, 4(3)
        \\ lwz 0, 8(3)
        \\ mtcr 0
        \\
    ++ each(" lwz {d}, {d}(3)", 14, 31, 12, 4);
    /// The second argument, or 1.
    const restored =
        \\ mr 3, 4
        \\ cmpwi 7, 4, 0
        \\ bne 7, 1f
        \\ li 3, 1
        \\1:
        \\ blr
    ;
    const save = save_general ++ each(" stfd {d}, {d}(3)", 14, 31, 88, 8) ++ saved;
    const restore = restore_general ++ each(" lfd {d}, {d}(3)", 14, 31, 88, 8) ++ restored;

    fn setjmp() callconv(.naked) void {
        asm volatile (save);
    }
    fn longjmp() callconv(.naked) void {
        asm volatile (restore);
    }
};

/// Without floating-point registers there may still be an SPE (bit 23 of `__hwcap`), whose registers
/// are the general ones with 64 bits. r13 is in the last slot.
const powerpc_soft_text = begin(&.{ "setjmp", "_setjmp", "__setjmp", "___setjmp" }, "@function") ++
    powerpc.save_general ++ speRegisters(0x10000321) ++ powerpc.saved ++ "\n" ++
    begin(&.{ "longjmp", "_longjmp" }, "@function") ++
    powerpc.restore_general ++ speRegisters(0x10000301) ++ powerpc.restored ++ "\n .text\n";

/// `instruction` is evstdd or evldd. They are numbers, since assemblers know them only for an SPE.
fn speRegisters(comptime instruction: u32) []const u8 {
    comptime {
        @setEvalBranchQuota(20_000);
        // r5 to r7 are free: r3 and r4 are the arguments.
        var text: []const u8 =
            \\ mflr 0
            \\ bl 1f
            \\ .hidden __hwcap
            \\ .long __hwcap-.
            \\1:
            \\ mflr 6
            \\ lwz 5, 0(6)
            \\ lwzx 6, 6, 5
            \\ andis. 6, 6, 0x80
            \\ beq 1f
            \\
        ;
        for (0..19) |i| {
            const register = if (i == 18) 13 else 14 + i;
            const in_r3 = 3 << 16;
            text = text ++ std.fmt.comptimePrint(" .long 0x{x}\n", .{instruction | (register << 21) | in_r3 | ((11 + i) << 11)});
        }
        return text ++
            \\1:
            \\ mtlr 0
            \\
        ;
    }
}

/// The start of a function with these names in a section of its own.
fn begin(comptime names: []const []const u8, comptime function: []const u8) []const u8 {
    comptime {
        var text: []const u8 = " .section .text." ++ names[0] ++ ",\"ax\"," ++ (if (function[0] == '%') "%" else "@") ++ "progbits\n .p2align 2\n";
        for (names) |name| text = text ++ " .weak " ++ name ++ "\n .hidden " ++ name ++ "\n .type " ++ name ++ "," ++ function ++ "\n";
        for (names) |name| text = text ++ name ++ ":\n";
        return text;
    }
}

/// Which registers there are beyond the general ones is known only at run time: `__hwcap` tells about
/// those of FPA (0x20), VFP (0x40) and iWMMXt (0x200). The first and the last are older than ARMv8.
const arm_text = " .syntax unified\n" ++ begin(&.{ "setjmp", "_setjmp", "__setjmp" }, "%function") ++
    \\ mov ip, r0
    \\ stmia ip!, {v1,v2,v3,v4,v5,v6,sl,fp}
    \\ mov r2, sp
    \\ stmia ip!, {r2,lr}
    \\ mov r0, #0
    \\
++ armCoprocessors("st") ++ begin(&.{ "longjmp", "_longjmp" }, "%function") ++
    \\ mov ip, r0
    \\ movs r0, r1
    \\ moveq r0, #1
    \\ ldmia ip!, {v1,v2,v3,v4,v5,v6,sl,fp}
    \\ ldmia ip!, {r2,lr}
    \\ mov sp, r2
    \\
++ armCoprocessors("ld") ++ " .text\n";

fn armCoprocessors(comptime access: []const u8) []const u8 {
    comptime {
        const old = !builtin.cpu.has(.arm, .v8);
        const coprocessor = " " ++ access ++ "c";
        var text: []const u8 =
            \\ adr r1, 1f
            \\ ldr r2, 1f
            \\ ldr r1, [r1, r2]
            \\
        ;
        if (old) text = text ++
            \\ tst r1, #0x260
            \\ beq 3f
            \\ tst r1, #0x20
            \\ beq 2f
            \\
        ++ coprocessor ++ " p2, cr4, [ip], #48\n";
        text = text ++
            \\2:
            \\ tst r1, #0x40
            \\ beq 2f
            \\
        ++ (if (soft) " .fpu vfp\n" else "") ++ " v" ++ access ++ "mia ip!, {d8-d15}\n";
        // The object must not claim to need VFP, or to pass arguments in it.
        if (soft) text = text ++
            \\ .fpu softvfp
            \\ .eabi_attribute 10, 0
            \\ .eabi_attribute 27, 0
            \\
        ;
        text = text ++ "2:\n";
        if (old) {
            text = text ++ " tst r1, #0x200\n beq 3f\n";
            for (10..16) |register| text = text ++ coprocessor ++ std.fmt.comptimePrint("l p1, cr{d}, [ip], #8\n", .{register});
        }
        return text ++
            \\3:
            \\ bx lr
            \\ .hidden __hwcap
            \\ .p2align 2
            \\1:
            \\ .word __hwcap-1b
            \\
        ;
    }
}

/// `setjmp` has two entries. A caller of another module has its TOC in its frame, one of this module
/// in r2. `sigsetjmp` calls `__setjmp_toc`, with the TOC in r5.
const powerpc64_text = begin(&.{ "setjmp", "_setjmp", "__setjmp" }, "@function") ++
    \\ ld 5, 24(1)
    \\ b __setjmp_toc
    \\ .localentry setjmp, .-setjmp
    \\ .localentry _setjmp, .-_setjmp
    \\ .localentry __setjmp, .-__setjmp
    \\ mr 5, 2
    \\ .weak __setjmp_toc
    \\ .hidden __setjmp_toc
    \\__setjmp_toc:
    \\ mflr 0
    \\ std 0, 0(3)
    \\ mfcr 0
    \\ std 0, 8(3)
    \\ std 1, 16(3)
    \\ std 5, 24(3)
    \\
++ each(" std {d}, {d}(3)", 14, 31, 32, 8) ++ each(" stfd {d}, {d}(3)", 14, 31, 176, 8) ++
    " addi 5, 3, 320\n" ++ each(" stvx {d}, 0, 5\n addi 5, 5, {d}", 20, 31, 16, 0) ++
    \\ li 3, 0
    \\ blr
    \\
++ begin(&.{ "longjmp", "_longjmp" }, "@function") ++
    \\ ld 0, 0(3)
    \\ mtlr 0
    \\ ld 0, 8(3)
    \\ mtcr 0
    \\ ld 1, 16(3)
    \\ ld 2, 24(3)
    \\ std 2, 24(1)
    \\
++ each(" ld {d}, {d}(3)", 14, 31, 32, 8) ++ each(" lfd {d}, {d}(3)", 14, 31, 176, 8) ++
    " addi 5, 3, 320\n" ++ each(" lvx {d}, 0, 5\n addi 5, 5, {d}", 20, 31, 16, 0) ++
    powerpc.restored ++ "\n .text\n";
