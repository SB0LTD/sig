//! `sigsetjmp`: like `setjmp`, and also keeps the blocked signals if the second argument is not 0.
//!
//! It cannot just call `setjmp` and go on, because its frame is gone when `longjmp` comes. So it
//! keeps its return address and one register in the `jmp_buf`, behind what `setjmp` uses, and has
//! that register hold the `jmp_buf`. Each time `setjmp` returns, it puts both back and jumps to
//! `tail(buf, result)`, which returns to the caller.

const builtin = @import("builtin");
const arch = builtin.cpu.arch;
const linux = @import("std").os.linux;

const symbol = @import("../../c.sig").symbol;
const internal = @import("../internal.sig");

pub const Tail = fn (*anyopaque, c_int) callconv(.c) c_int;
extern "c" fn setjmp(*anyopaque) c_int;
extern "c" fn longjmp(*anyopaque, c_int) noreturn;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&siglongjmp, "siglongjmp");
        symbol(&__sigsetjmp_tail, "__sigsetjmp_tail");
        if (arch.isPowerpc64()) {
            asm (powerpc64Text("sigsetjmp", "__sigsetjmp", "__sigsetjmp_tail"));
        } else {
            symbol(&Save(__sigsetjmp_tail).save, "sigsetjmp");
            symbol(&Save(__sigsetjmp_tail).save, "__sigsetjmp");
        }
    }
}

/// Size of `__jmp_buf`, and where the signals are.
const jmp_size = switch (arch) {
    .x86 => 24,
    .x86_64 => 64,
    .aarch64, .aarch64be => 176,
    .arm, .armeb, .thumb, .thumbeb => 256,
    .hexagon => 64,
    .loongarch32, .loongarch64 => 184,
    .m68k => 156,
    .powerpc, .powerpcle => 448,
    .powerpc64, .powerpc64le => 512,
    .riscv32 => 152,
    .riscv64 => 208,
    .s390x => 144,
    else => if (arch.isMips64()) 184 else if (arch.isMips32()) 104 else @compileError("no sigsetjmp for this processor"),
};
const mask_offset = jmp_size + @sizeOf(c_ulong);

fn __sigsetjmp_tail(buf: *anyopaque, result: c_int) callconv(.c) c_int {
    const mask: *anyopaque = @ptrFromInt(@intFromPtr(buf) + mask_offset);
    _ = internal.__syscall(.rt_sigprocmask, .{
        linux.SIG.SETMASK,
        if (result != 0) mask else @as(?*anyopaque, null),
        if (result != 0) @as(?*anyopaque, null) else mask,
        internal.kernel_sigset_size,
    });
    return result;
}

fn siglongjmp(buf: *anyopaque, result: c_int) callconv(.c) noreturn {
    longjmp(buf, result);
}

/// `save(buf, mask)` is `setjmp(buf)` if `mask` is 0, or else what this file's first lines say.
/// Not for powerpc64.
pub fn Save(comptime tail: Tail) type {
    return struct {
        pub fn save() callconv(.naked) void {
            switch (arch) {
                .x86 => asm volatile (
                    \\ movl 8(%%esp), %%ecx
                    \\ jecxz 1f
                    \\ movl 4(%%esp), %%eax
                    \\ popl 24(%%eax)
                    \\ movl %%ebx, 36(%%eax)
                    \\ movl %%eax, %%ebx
                    \\ calll %[setjmp:P]
                    \\ pushl 24(%%ebx)
                    \\ movl %%ebx, 4(%%esp)
                    \\ movl %%eax, 8(%%esp)
                    \\ movl 36(%%ebx), %%ebx
                    \\ jmp %[tail:P]
                    \\1:
                    \\ jmp %[setjmp:P]
                    :
                    : [setjmp] "X" (&setjmp),
                      [tail] "X" (&tail),
                ),
                // The upper half of a return address of x32 has to be 0.
                .x86_64 => asm volatile (
                    \\ endbr64
                    \\ testl %%esi, %%esi
                    \\ jz 1f
                    \\ popq 64(%%rdi)
                    \\ movq %%rbx, 80(%%rdi)
                    \\ movq %%rdi, %%rbx
                    \\ callq %[setjmp:P]
                    \\ pushq 64(%%rbx)
                    \\
                    ++ (if (internal.is_x32) " movl $0, 4(%%rsp)\n" else "") ++
                        \\ movq %%rbx, %%rdi
                        \\ movl %%eax, %%esi
                        \\ movq 80(%%rbx), %%rbx
                        \\ jmp %[tail:P]
                        \\1:
                        \\ jmp %[setjmp:P]
                    :
                    : [setjmp] "X" (&setjmp),
                      [tail] "X" (&tail),
                ),
                .aarch64, .aarch64be => asm volatile (
                    \\ hint #34
                    \\ cbnz w1, 1f
                    \\ b %[setjmp]
                    \\1:
                    \\ str x30, [x0, #176]
                    \\ str x19, [x0, #192]
                    \\ mov x19, x0
                    \\ bl %[setjmp]
                    \\ mov w1, w0
                    \\ mov x0, x19
                    \\ ldr x30, [x0, #176]
                    \\ ldr x19, [x0, #192]
                    \\ b %[tail]
                    :
                    : [setjmp] "X" (&setjmp),
                      [tail] "X" (&tail),
                ),
                .arm, .armeb, .thumb, .thumbeb => asm volatile (
                    \\ cmp r1, #0
                    \\ bne 1f
                    \\ b %[setjmp]
                    \\1:
                    \\ str lr, [r0, #256]
                    \\ str r4, [r0, #268]
                    \\ mov r4, r0
                    \\ bl %[setjmp]
                    \\ mov r1, r0
                    \\ mov r0, r4
                    \\ ldr lr, [r0, #256]
                    \\ ldr r4, [r0, #268]
                    \\ b %[tail]
                    :
                    : [setjmp] "X" (&setjmp),
                      [tail] "X" (&tail),
                ),
                .hexagon => asm volatile (
                    \\ p0 = cmp.eq(r1, #0)
                    \\ if (!p0) jump 1f
                    \\ jump ##%[setjmp]
                    \\1:
                    \\ memw(r0 + #76) = r16
                    \\ memw(r0 + #64) = r31
                    \\ r16 = r0
                    \\ call ##%[setjmp]
                    \\ r1 = r0
                    \\ r0 = r16
                    \\ r31 = memw(r16 + #64)
                    \\ r16 = memw(r16 + #76)
                    \\ jump ##%[tail]
                    :
                    : [setjmp] "X" (&setjmp),
                      [tail] "X" (&tail),
                ),
                .loongarch32, .loongarch64 => asm volatile ((if (arch == .loongarch32) loongarch(".w") else loongarch(".d"))
                    :
                    : [setjmp] "X" (&setjmp),
                      [tail] "X" (&tail),
                ),
                // `lea` has 6 bytes, and the address in the instruction after it is 2 bytes further.
                .m68k => asm volatile (
                    \\ move.l 8(%%sp), %%d0
                    \\ beq 1f
                    \\ movea.l 4(%%sp), %%a1
                    \\ move.l (%%sp)+, 156(%%a1)
                    \\ move.l %%a2, 168(%%a1)
                    \\ movea.l %%a1, %%a2
                    \\ lea %[setjmp] - . - 8, %%a1
                    \\ jsr (%%pc, %%a1)
                    \\ move.l 156(%%a2), -(%%sp)
                    \\ move.l %%a2, 4(%%sp)
                    \\ move.l %%d0, 8(%%sp)
                    \\ movea.l 168(%%a2), %%a2
                    \\ lea %[tail] - . - 8, %%a1
                    \\ jmp (%%pc, %%a1)
                    \\1:
                    \\ lea %[setjmp] - . - 8, %%a1
                    \\ jmp (%%pc, %%a1)
                    :
                    : [setjmp] "X" (&setjmp),
                      [tail] "X" (&tail),
                ),
                .powerpc, .powerpcle => asm volatile (
                    \\ cmpwi 7, 4, 0
                    \\ bne 7, 1f
                    \\ b %[setjmp]
                    \\1:
                    \\ mflr 5
                    \\ stw 5, 448(3)
                    \\ stw 16, 460(3)
                    \\ mr 16, 3
                    \\ bl %[setjmp]
                    \\ mr 4, 3
                    \\ mr 3, 16
                    \\ lwz 5, 448(3)
                    \\ mtlr 5
                    \\ lwz 16, 460(3)
                    \\ b %[tail]
                    :
                    : [setjmp] "X" (&setjmp),
                      [tail] "X" (&tail),
                ),
                .riscv32 => asm volatile (
                    \\ bnez a1, 1f
                    \\ tail %[setjmp]
                    \\1:
                    \\ sw ra, 152(a0)
                    \\ sw s0, 164(a0)
                    \\ mv s0, a0
                    \\ call %[setjmp]
                    \\ mv a1, a0
                    \\ mv a0, s0
                    \\ lw s0, 164(a0)
                    \\ lw ra, 152(a0)
                    \\ tail %[tail]
                    :
                    : [setjmp] "X" (&setjmp),
                      [tail] "X" (&tail),
                ),
                .riscv64 => asm volatile (
                    \\ bnez a1, 1f
                    \\ tail %[setjmp]
                    \\1:
                    \\ sd ra, 208(a0)
                    \\ sd s0, 224(a0)
                    \\ mv s0, a0
                    \\ call %[setjmp]
                    \\ mv a1, a0
                    \\ mv a0, s0
                    \\ ld s0, 224(a0)
                    \\ ld ra, 208(a0)
                    \\ tail %[tail]
                    :
                    : [setjmp] "X" (&setjmp),
                      [tail] "X" (&tail),
                ),
                .s390x => asm volatile (
                    \\ ltgr %%r3, %%r3
                    \\ jnz 1f
                    \\ jg %[setjmp]
                    \\1:
                    \\ stg %%r14, 144(%%r2)
                    \\ stg %%r6, 160(%%r2)
                    \\ lgr %%r6, %%r2
                    \\ brasl %%r14, %[setjmp]
                    \\ lgr %%r3, %%r2
                    \\ lgr %%r2, %%r6
                    \\ lg %%r14, 144(%%r2)
                    \\ lg %%r6, 160(%%r2)
                    \\ jg %[tail]
                    :
                    : [setjmp] "X" (&setjmp),
                      [tail] "X" (&tail),
                ),
                // A function of MIPS has to have its address in $25. The distances of both from the
                // value for `gp` are in the code; that of `tail` is also kept, behind the signals.
                else => if (comptime arch.isMips32()) asm volatile (
                    \\ move $8, $ra
                    \\ bal 1f
                    \\ .gpword .
                    \\ .gpword %[setjmp]
                    \\ .gpword %[tail]
                    \\1:
                    \\ lw $9, 0($ra)
                    \\ subu $9, $ra, $9
                    \\ lw $25, 4($ra)
                    \\ addu $25, $25, $9
                    \\ lw $10, 8($ra)
                    \\ addu $10, $10, $9
                    \\ move $ra, $8
                    \\ bnez $5, 2f
                    \\ jr $25
                    \\2:
                    \\ sw $ra, 104($4)
                    \\ sw $16, 124($4)
                    \\ sw $10, 128($4)
                    \\ move $16, $4
                    \\ jalr $25
                    \\ move $5, $2
                    \\ move $4, $16
                    \\ lw $25, 128($4)
                    \\ lw $ra, 104($4)
                    \\ lw $16, 124($4)
                    \\ jr $25
                    :
                    : [setjmp] "X" (&setjmp),
                      [tail] "X" (&tail),
                ) else if (comptime internal.is_n32) asm volatile (
                    \\ move $8, $ra
                    \\ bal 1f
                    \\ .gpword .
                    \\ .gpword %[setjmp]
                    \\ .gpword %[tail]
                    \\1:
                    \\ lw $9, 0($ra)
                    \\ subu $9, $ra, $9
                    \\ lw $25, 4($ra)
                    \\ addu $25, $25, $9
                    \\ lw $10, 8($ra)
                    \\ addu $10, $10, $9
                    \\
                    ++ mips64_rest
                    :
                    : [setjmp] "X" (&setjmp),
                      [tail] "X" (&tail),
                ) else asm volatile (
                    \\ move $8, $ra
                    \\ .balign 8
                    \\ bal 1f
                    \\ .gpdword .
                    \\ .gpdword %[setjmp]
                    \\ .gpdword %[tail]
                    \\1:
                    \\ ld $9, 0($ra)
                    \\ dsubu $9, $ra, $9
                    \\ ld $25, 8($ra)
                    \\ daddu $25, $25, $9
                    \\ ld $10, 16($ra)
                    \\ daddu $10, $10, $9
                    \\
                    ++ mips64_rest
                    :
                    : [setjmp] "X" (&setjmp),
                      [tail] "X" (&tail),
                ),
            }
        }
    };
}

/// The last three places of `__jmp_buf` are free.
const mips64_rest =
    \\ move $ra, $8
    \\ bnez $5, 2f
    \\ jr $25
    \\2:
    \\ sd $ra, 160($4)
    \\ sd $16, 168($4)
    \\ sd $10, 176($4)
    \\ move $16, $4
    \\ jalr $25
    \\ move $5, $2
    \\ move $4, $16
    \\ ld $25, 176($4)
    \\ ld $ra, 160($4)
    \\ ld $16, 168($4)
    \\ jr $25
;

fn loongarch(comptime size: []const u8) []const u8 {
    return " bnez $a1, 1f\n b %[setjmp]\n1:\n" ++
        " st" ++ size ++ " $ra, $a0, 184\n" ++
        " st" ++ size ++ " $s0, $a0, 200\n" ++
        \\ move $s0, $a0
        \\ bl %[setjmp]
        \\ move $a1, $a0
        \\ move $a0, $s0
        \\
        ++ " ld" ++ size ++ " $ra, $a0, 184\n" ++
        " ld" ++ size ++ " $s0, $a0, 200\n" ++
        " b %[tail]";
}

/// It has two entries, like `setjmp`, whose inner part takes the caller's TOC in r5.
pub fn powerpc64Text(comptime name: []const u8, comptime alias: []const u8, comptime tail: []const u8) []const u8 {
    return " .section .text." ++ name ++ ",\"ax\",@progbits\n .p2align 2\n" ++
        " .weak " ++ name ++ "\n .hidden " ++ name ++ "\n .type " ++ name ++ ",@function\n" ++
        " .weak " ++ alias ++ "\n .hidden " ++ alias ++ "\n .type " ++ alias ++ ",@function\n" ++
        " .hidden __setjmp_toc\n .hidden " ++ tail ++ "\n" ++
        name ++ ":\n" ++ alias ++ ":\n" ++
        " addis 2, 12, .TOC.-" ++ name ++ "@ha\n" ++
        " addi 2, 2, .TOC.-" ++ name ++ "@l\n" ++
        \\ ld 5, 24(1)
        \\ b 1f
        \\
        ++ " .localentry " ++ name ++ ", .-" ++ name ++ "\n .localentry " ++ alias ++ ", .-" ++ alias ++ "\n" ++
        \\ mr 5, 2
        \\1:
        \\ cmpwi 7, 4, 0
        \\ bne 7, 2f
        \\ b __setjmp_toc
        \\2:
        \\ mflr 6
        \\ std 6, 512(3)
        \\ std 2, 528(3)
        \\ std 16, 536(3)
        \\ mr 16, 3
        \\ bl __setjmp_toc
        \\ mr 4, 3
        \\ mr 3, 16
        \\ ld 5, 512(3)
        \\ mtlr 5
        \\ ld 2, 528(3)
        \\ ld 16, 536(3)
        \\
        ++ " b " ++ tail ++ "\n .size " ++ name ++ ", .-" ++ name ++ "\n .text\n";
}
