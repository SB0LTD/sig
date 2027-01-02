//! What needs the instructions of each processor: the thread pointer, starting a thread, leaving
//! one without a stack, and system calls that can be cancelled.

const builtin = @import("builtin");
const std = @import("std");
const linux = std.os.linux;
const arch = builtin.cpu.arch;

const symbol = @import("../../c.sig").symbol;
const internal = @import("../internal.sig");
const __syscall = internal.__syscall;
const is_x32 = internal.is_x32;
const is_n32 = internal.is_n32;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&__clone, "__clone");
        symbol(&__unmapself, "__unmapself");
        symbol(&__set_thread_area, "__set_thread_area");
        symbol(&__tls_get_addr, "__tls_get_addr");
        switch (arch) {
            .x86 => symbol(&___tls_get_addr, "___tls_get_addr"),
            .s390x => symbol(&__tls_get_offset, "__tls_get_offset"),
            .m68k => symbol(&__m68k_read_tp, "__m68k_read_tp"),
            .arm, .armeb, .thumb, .thumbeb => _ = @import("arm.sig"),
            else => {},
        }
        asm (cancellable);
    }
}

// --------------------------------------------------------------------------- The thread pointer

/// Returns 0 or the negative number of an error.
pub fn __set_thread_area(p: ?*anyopaque) callconv(.c) c_int {
    const value = @intFromPtr(p);
    switch (arch) {
        .x86 => return setSegment(value),
        // arch_prctl(ARCH_SET_FS, p)
        .x86_64 => return @intCast(__syscall(.arch_prctl, .{ 0x1002, value })),
        .aarch64, .aarch64be => asm volatile ("msr tpidr_el0, %[v]"
            :
            : [v] "r" (value),
        ),
        .arm, .armeb, .thumb, .thumbeb => {
            const arm = @import("arm.sig");
            if (!arm.v7) arm.choose();
            return @intCast(__syscall(.set_tls, .{value}));
        },
        .hexagon => asm volatile ("ugp = %[v]"
            :
            : [v] "r" (value),
        ),
        .loongarch32, .loongarch64 => asm volatile ("move $tp, %[v]"
            :
            : [v] "r" (value),
        ),
        .powerpc, .powerpcle => asm volatile ("mr 2, %[v]"
            :
            : [v] "r" (value),
        ),
        .powerpc64, .powerpc64le => asm volatile ("mr 13, %[v]"
            :
            : [v] "r" (value),
        ),
        .riscv32, .riscv64 => asm volatile ("mv tp, %[v]"
            :
            : [v] "r" (value),
        ),
        .s390x => asm volatile (
            \\ sar %%a1, %[v]
            \\ srlg %%r0, %[v], 32
            \\ sar %%a0, %%r0
            :
            : [v] "r" (value),
            : .{ .r0 = true }),
        // MIPS, m68k
        else => return @intCast(__syscall(.set_thread_area, .{value})),
    }
    return 0;
}

/// The segment register gs, of a description of memory that starts at the thread pointer.
fn setSegment(base: usize) c_int {
    const Desc = extern struct { entry: c_int, base: usize, limit: u32 = 0xfffff, flags: u32 = 0x51 };
    const S = struct {
        /// The kernel gives a number to the first.
        var entry: c_int = -1;
    };
    var desc: Desc = .{ .entry = S.entry, .base = base };
    var selector: c_int = undefined;
    if (__syscall(.set_thread_area, .{&desc}) == 0) {
        S.entry = desc.entry;
        selector = desc.entry * 8 + 3;
    } else {
        // Linux before 2.6: modify_ldt(1, &desc, 16)
        desc.entry = 0;
        const r = __syscall(.modify_ldt, .{ 1, &desc, 16 });
        if (r != 0) return @intCast(r);
        selector = 7;
    }
    asm volatile ("movl %[v], %%gs"
        :
        : [v] "r" (selector),
    );
    return 0;
}

/// The address of a thread-local variable of a module, for code that does not know the distance.
pub fn __tls_get_addr(v: *const [2]internal.tls_mod_off_t) callconv(.c) ?*anyopaque {
    const block = internal.__pthread_self().dtv().*[@intCast(v[0])];
    return @ptrFromInt(block +% @as(usize, @truncate(v[1])));
}

/// The same with the argument in eax.
fn ___tls_get_addr() callconv(.naked) void {
    asm volatile (
        \\ mov %%gs:4, %%edx
        \\ mov (%%eax), %%ecx
        \\ mov 4(%%eax), %%eax
        \\ add (%%edx,%%ecx,4), %%eax
        \\ ret
    );
}

/// The argument is a distance from r12. Returns the distance from the thread pointer.
fn __tls_get_offset() callconv(.naked) void {
    asm volatile (
        \\ ear %%r3, %%a0
        \\ sllg %%r3, %%r3, 32
        \\ ear %%r3, %%a1
        \\ la %%r1, 0(%%r2, %%r12)
        \\ lg %%r0, 0(%%r1)
        \\ sllg %%r4, %%r0, 3
        \\ lg %%r5, 8(%%r3)
        \\ lg %%r2, 0(%%r4, %%r5)
        \\ ag %%r2, 8(%%r1)
        \\ sgr %%r2, %%r3
        \\ br %%r14
    );
}

/// Compilers expect the result in a0, and that nothing but d0 changes besides.
fn __m68k_read_tp() callconv(.naked) void {
    asm volatile (
        \\ move.l #333, %%d0
        \\ trap #0
        \\ move.l %%d0, %%a0
        \\ rts
    );
}

// --------------------------------------------------------------------------------- Threads

/// Calls `func(arg)` in a new thread or process with its own stack, and ends it with the result.
/// Returns its number, or the negative number of an error.
pub fn __clone(
    func: *const fn (?*anyopaque) callconv(.c) c_int,
    stack: ?*anyopaque,
    flags: c_int,
    arg: ?*anyopaque,
    ptid: ?*c_int,
    tls: usize,
    ctid: ?*c_int,
) callconv(.c) c_int {
    if (arch == .x86) return @as(*const @TypeOf(__clone), @ptrCast(&clone386))(func, stack, flags, arg, ptid, tls, ctid);
    const r = linux.clone(@ptrCast(func), @intFromPtr(stack), @bitCast(flags), @intFromPtr(arg), @ptrCast(@alignCast(ptid)), tls, @ptrCast(@alignCast(ctid)));
    return @truncate(@as(isize, @bitCast(r)));
}

/// The kernel wants the description of a segment for the thread pointer; std.os.linux.clone
/// leaves that to its caller. It is of the entry that this thread has in gs.
fn clone386() callconv(.naked) void {
    asm volatile (
        \\ push %%ebp
        \\ mov %%esp, %%ebp
        \\ push %%ebx
        \\ push %%esi
        \\ push %%edi
        \\
        \\ xor %%eax, %%eax
        \\ push $0x51
        \\ mov %%gs, %%ax
        \\ push $0xfffff
        \\ shr $3, %%eax
        \\ push 28(%%ebp)
        \\ push %%eax
        \\ mov $120, %%al
        \\
        \\ mov 12(%%ebp), %%ecx
        \\ mov 16(%%ebp), %%ebx
        \\ and $-16, %%ecx
        \\ sub $16, %%ecx
        \\ mov 20(%%ebp), %%edi
        \\ mov %%edi, (%%ecx)
        \\ mov 24(%%ebp), %%edx
        \\ mov %%esp, %%esi
        \\ mov 32(%%ebp), %%edi
        \\ mov 8(%%ebp), %%ebp
        \\ int $128
        \\ test %%eax, %%eax
        \\ jz 1f
        \\
        \\ add $16, %%esp
        \\ pop %%edi
        \\ pop %%esi
        \\ pop %%ebx
        \\ pop %%ebp
        \\ ret
        \\
        \\1:
        \\ mov %%ebp, %%eax
        \\ xor %%ebp, %%ebp
        \\ call *%%eax
        \\ mov %%eax, %%ebx
        \\ xor %%eax, %%eax
        \\ inc %%eax
        \\ int $128
        \\ hlt
    );
}

/// Gives the memory of its own stack back, and ends the thread. Nothing is on a stack after the
/// first system call, and all signals are blocked.
///
/// For x86_64: Copyright 2011-2012 Nicholas J. Kain, licensed under standard MIT license
/// Called as `fn (base: *anyopaque, size: usize) callconv(.c) noreturn`.
pub fn __unmapself() callconv(.naked) noreturn {
    switch (arch) {
        .x86 => asm volatile (
            \\ movl $91, %%eax
            \\ movl 4(%%esp), %%ebx
            \\ movl 8(%%esp), %%ecx
            \\ int $128
            \\ xorl %%ebx, %%ebx
            \\ movl $1, %%eax
            \\ int $128
        ),
        .x86_64 => if (is_x32) asm volatile (
            \\ movl $0x4000000b, %%eax
            \\ syscall
            \\ xor %%edi, %%edi
            \\ movl $0x4000003c, %%eax
            \\ syscall
        ) else asm volatile (
            \\ movl $11, %%eax
            \\ syscall
            \\ xor %%edi, %%edi
            \\ movl $60, %%eax
            \\ syscall
        ),
        .aarch64, .aarch64be => asm volatile (
            \\ mov x8, #215
            \\ svc #0
            \\ mov x8, #93
            \\ svc #0
        ),
        .arm, .armeb, .thumb, .thumbeb => asm volatile (
            \\ mov r7, #91
            \\ svc #0
            \\ mov r7, #1
            \\ svc #0
        ),
        .hexagon => asm volatile (
            \\ r6 = #215
            \\ trap0(#1)
            \\ r6 = #93
            \\ trap0(#1)
        ),
        .loongarch32, .loongarch64 => asm volatile (
            \\ ori $a7, $zero, 215
            \\ syscall 0
            \\ ori $a7, $zero, 93
            \\ syscall 0
        ),
        .riscv32, .riscv64 => asm volatile (
            \\ li a7, 215
            \\ ecall
            \\ li a7, 93
            \\ ecall
        ),
        .powerpc, .powerpcle, .powerpc64, .powerpc64le => asm volatile (
            \\ li 0, 91
            \\ sc
            \\ li 0, 1
            \\ sc
        ),
        .s390x => asm volatile (
            \\ svc 91
            \\ svc 1
        ),
        .m68k => asm volatile (
            \\ move.l 4(%%sp), %%d1
            \\ move.l 8(%%sp), %%d2
            \\ move.l #91, %%d0
            \\ trap #0
            \\ moveq #0, %%d1
            \\ move.l #1, %%d0
            \\ trap #0
        ),
        // For O32 the kernel reads arguments from the stack, used or not. These instructions are
        // memory that can be read.
        else => if (comptime is_n32) asm volatile (
            \\ li $2, 6011
            \\ syscall
            \\ li $4, 0
            \\ li $2, 6058
            \\ syscall
        ) else if (comptime arch.isMips64()) asm volatile (
            \\ li $2, 5011
            \\ syscall
            \\ li $4, 0
            \\ li $2, 5058
            \\ syscall
        ) else if (comptime arch.isMips()) asm volatile (
            \\ bal 1f
            \\1:
            \\ move $sp, $ra
            \\ li $2, 4091
            \\ syscall
            \\ li $4, 0
            \\ li $2, 4001
            \\ syscall
        ) else @compileError("no __unmapself for this processor"),
    }
}

// --------------------------------------------------------- System calls that can be cancelled

pub extern "c" fn __syscall_cp_asm(
    cancel: *c_int,
    nr: linux.syscall_arg_t,
    u: linux.syscall_arg_t,
    v: linux.syscall_arg_t,
    w: linux.syscall_arg_t,
    x: linux.syscall_arg_t,
    y: linux.syscall_arg_t,
    z: linux.syscall_arg_t,
) c_long;

/// Between these two places the thread has looked whether it is cancelled, and the system call
/// has not happened. A signal there continues at `__cp_cancel`.
pub const __cp_begin = @extern(*const [1]u8, .{ .name = "__cp_begin", .visibility = .hidden });
pub const __cp_end = @extern(*const [1]u8, .{ .name = "__cp_end", .visibility = .hidden });
pub const __cp_cancel = @extern(*const [1]u8, .{ .name = "__cp_cancel", .visibility = .hidden });

/// `__syscall_cp_asm` in assembly outside of functions, because the three places are symbols.
const cancellable = head ++ body ++ "\n.size __syscall_cp_asm, .-__syscall_cp_asm\n" ++
    (if (arch.isMips()) ".set reorder\n" else "") ++ ".text\n";

const head = (if (arch.isArm()) ".syntax unified\n" else "") ++
    (if (arch.isMips()) ".set noreorder\n" else "") ++
    ".section .text.__syscall_cp_asm,\"ax\",%progbits\n" ++
    (if (arch.isThumb()) ".thumb\n.thumb_func\n" else "") ++
    ".balign 16\n" ++
    hidden("__syscall_cp_asm") ++ hidden("__cp_begin") ++ hidden("__cp_end") ++ hidden("__cp_cancel") ++
    ".hidden __cancel\n" ++
    ".type __syscall_cp_asm, %function\n" ++
    "__syscall_cp_asm:\n";

fn hidden(comptime name: []const u8) []const u8 {
    return ".weak " ++ name ++ "\n.hidden " ++ name ++ "\n";
}

const body = switch (arch) {
    .x86 =>
    \\ mov 4(%esp), %ecx
    \\ pushl %ebx
    \\ pushl %esi
    \\ pushl %edi
    \\ pushl %ebp
    \\__cp_begin:
    \\ movl (%ecx), %eax
    \\ testl %eax, %eax
    \\ jnz .Lcancel
    \\ movl 24(%esp), %eax
    \\ movl 28(%esp), %ebx
    \\ movl 32(%esp), %ecx
    \\ movl 36(%esp), %edx
    \\ movl 40(%esp), %esi
    \\ movl 44(%esp), %edi
    \\ movl 48(%esp), %ebp
    \\ int $128
    \\__cp_end:
    \\ popl %ebp
    \\ popl %edi
    \\ popl %esi
    \\ popl %ebx
    \\ ret
    \\__cp_cancel:
    \\.Lcancel:
    \\ popl %ebp
    \\ popl %edi
    \\ popl %esi
    \\ popl %ebx
    \\ jmp __cancel
    ,
    .x86_64 =>
    \\ endbr64
    \\__cp_begin:
    \\ mov (%rdi), %eax
    \\ test %eax, %eax
    \\ jnz .Lcancel
    \\ mov %rdi, %r11
    \\ mov %rsi, %rax
    \\ mov %rdx, %rdi
    \\ mov %rcx, %rsi
    \\ mov %r8, %rdx
    \\ mov %r9, %r10
    \\ mov 8(%rsp), %r8
    \\ mov 16(%rsp), %r9
    \\ mov %r11, 8(%rsp)
    \\ syscall
    \\__cp_end:
    \\ ret
    \\__cp_cancel:
    \\.Lcancel:
    \\ jmp __cancel
    ,
    .aarch64, .aarch64be =>
    \\ hint #34
    \\__cp_begin:
    \\ ldr w0, [x0]
    \\ cbnz w0, .Lcancel
    \\ mov x8, x1
    \\ mov x0, x2
    \\ mov x1, x3
    \\ mov x2, x4
    \\ mov x3, x5
    \\ mov x4, x6
    \\ mov x5, x7
    \\ svc #0
    \\__cp_end:
    \\ ret
    \\__cp_cancel:
    \\.Lcancel:
    \\ b __cancel
    ,
    .arm, .armeb, .thumb, .thumbeb =>
    \\ mov ip, sp
    \\ stmfd sp!, {r4,r5,r6,r7}
    \\__cp_begin:
    \\ ldr r0, [r0]
    \\ cmp r0, #0
    \\ bne 1f
    \\ mov r7, r1
    \\ mov r0, r2
    \\ mov r1, r3
    \\ ldmfd ip, {r2,r3,r4,r5,r6}
    \\ svc #0
    \\__cp_end:
    \\ ldmfd sp!, {r4,r5,r6,r7}
    \\ bx lr
    \\1:
    \\__cp_cancel:
    \\.Lcancel:
    \\ ldmfd sp!, {r4,r5,r6,r7}
    \\ b __cancel
    ,
    .hexagon =>
    \\__cp_begin:
    \\ r0 = memw(r0+#0)
    \\ {
    \\   p0 = cmp.eq(r0, #0); if (!p0.new) jump:nt __cancel
    \\ }
    \\ { r6 = r1
    \\   r1:0 = combine(r3, r2)
    \\   r3:2 = combine(r5, r4) }
    \\ { r4 = memw(r29+#0)
    \\   r5 = memw(r29+#4) }
    \\ trap0(#1)
    \\__cp_end:
    \\ jumpr r31
    \\__cp_cancel:
    \\.Lcancel:
    \\ jump __cancel
    ,
    .loongarch32, .loongarch64 =>
    \\__cp_begin:
    \\ ld.w $a0, $a0, 0
    \\ bnez $a0, .Lcancel
    \\ move $t8, $a1
    \\ move $a0, $a2
    \\ move $a1, $a3
    \\ move $a2, $a4
    \\ move $a3, $a5
    \\ move $a4, $a6
    \\ move $a5, $a7
    \\ move $a7, $t8
    \\ syscall 0
    \\__cp_end:
    \\ jr $ra
    \\__cp_cancel:
    \\.Lcancel:
    \\ la.local $t8, __cancel
    \\ jr $t8
    ,
    .m68k =>
    \\ movem.l %d2-%d5,-(%sp)
    \\ movea.l 20(%sp),%a0
    \\__cp_begin:
    \\ move.l (%a0),%d0
    \\ bne .Lcancel
    \\ movem.l 24(%sp),%d0-%d5/%a0
    \\ trap #0
    \\__cp_end:
    \\ movem.l (%sp)+,%d2-%d5
    \\ rts
    \\__cp_cancel:
    \\.Lcancel:
    \\ movem.l (%sp)+,%d2-%d5
    \\ move.l __cancel-.-8,%a1
    \\ jmp (%pc,%a1)
    ,
    .powerpc, .powerpcle =>
    \\__cp_begin:
    \\ lwz 0, 0(3)
    \\ cmpwi cr7, 0, 0
    \\ beq+ cr7, 1f
    \\ b .Lcancel
    \\1:
    \\ mr 0, 4
    \\ mr 3, 5
    \\ mr 4, 6
    \\ mr 5, 7
    \\ mr 6, 8
    \\ mr 7, 9
    \\ mr 8, 10
    \\ sc
    \\__cp_end:
    \\ bnslr+
    \\ neg 3, 3
    \\ blr
    \\__cp_cancel:
    \\.Lcancel:
    \\ b __cancel
    ,
    .powerpc64, .powerpc64le =>
    \\__cp_begin:
    \\ lwz 0, 0(3)
    \\ cmpwi cr7, 0, 0
    \\ bne- cr7, .Lcancel
    \\ mr 0, 4
    \\ mr 3, 5
    \\ mr 4, 6
    \\ mr 5, 7
    \\ mr 6, 8
    \\ mr 7, 9
    \\ mr 8, 10
    \\ sc
    \\__cp_end:
    \\ bnslr+
    \\ neg 3, 3
    \\ blr
    \\__cp_cancel:
    \\.Lcancel:
    \\ mflr 0
    \\ bl 1f
    \\ .long .TOC.-.
    \\1:
    \\ mflr 3
    \\ lwa 2, 0(3)
    \\ add 2, 2, 3
    \\ mtlr 0
    \\ b __cancel
    ,
    .riscv32, .riscv64 => "__cp_begin:\n" ++
        \\ lw t0, 0(a0)
        \\ bnez t0, .Lcancel
        \\ mv t0, a1
        \\ mv a0, a2
        \\ mv a1, a3
        \\ mv a2, a4
        \\ mv a3, a5
        \\ mv a4, a6
        \\ mv a5, a7
        \\
    ++ (if (arch == .riscv32) " lw" else " ld") ++
        \\ a6, 0(sp)
        \\ mv a7, t0
        \\ ecall
        \\__cp_end:
        \\ ret
        \\__cp_cancel:
        \\.Lcancel:
        \\ tail __cancel
    ,
    .s390x =>
    \\__cp_begin:
    \\ icm %r2, 15, 0(%r2)
    \\ jne .Lcancel
    \\ stg %r6, 48(%r15)
    \\ stg %r7, 56(%r15)
    \\ lgr %r1, %r3
    \\ lgr %r2, %r4
    \\ lgr %r3, %r5
    \\ lgr %r4, %r6
    \\ lg %r5, 160(%r15)
    \\ lg %r6, 168(%r15)
    \\ lg %r7, 176(%r15)
    \\ svc 0
    \\__cp_end:
    \\ lg %r7, 56(%r15)
    \\ lg %r6, 48(%r15)
    \\ br %r14
    \\__cp_cancel:
    \\.Lcancel:
    \\ jg __cancel
    ,
    else => if (arch.isMips32())
    \\ subu $sp, $sp, 32
    \\__cp_begin:
    \\ lw $4, 0($4)
    \\ bne $4, $0, .Lcancel
    \\ move $2, $5
    \\ move $4, $6
    \\ move $5, $7
    \\ lw $6, 48($sp)
    \\ lw $7, 52($sp)
    \\ lw $8, 56($sp)
    \\ lw $9, 60($sp)
    \\ lw $10, 64($sp)
    \\ sw $8, 16($sp)
    \\ sw $9, 20($sp)
    \\ sw $10, 24($sp)
    \\ sw $2, 28($sp)
    \\ lw $2, 28($sp)
    \\ syscall
    \\__cp_end:
    \\ beq $7, $0, 1f
    \\ addu $sp, $sp, 32
    \\ subu $2, $0, $2
    \\1:
    \\ jr $ra
    \\ nop
    \\__cp_cancel:
    \\.Lcancel:
    \\ move $2, $ra
    \\ bal 1f
    \\ addu $sp, $sp, 32
    \\ .gpword .
    \\ .gpword __cancel
    \\1:
    \\ lw $3, ($ra)
    \\ subu $3, $ra, $3
    \\ lw $25, 4($ra)
    \\ addu $25, $25, $3
    \\ jr $25
    \\ move $ra, $2
    else if (arch.isMips64()) mips64 else @compileError("no __syscall_cp_asm for this processor"),
};

/// N64 and N32: these differ in the length of an address.
const mips64 = "__cp_begin:\n" ++
    \\ lw $4, 0($4)
    \\ bne $4, $0, .Lcancel
    \\ move $2, $5
    \\ move $4, $6
    \\ move $5, $7
    \\ move $6, $8
    \\ move $7, $9
    \\ move $8, $10
    \\ move $9, $11
    \\
++ (if (is_n32) " lw" else " ld") ++
    \\ $10, 0($sp)
    \\ syscall
    \\__cp_end:
    \\ beq $7, $0, 1f
    \\ nop
    \\
++ (if (is_n32) " subu" else " dsubu") ++
    \\ $2, $0, $2
    \\1:
    \\ jr $ra
    \\ nop
    \\__cp_cancel:
    \\.Lcancel:
    \\ move $2, $ra
    \\ .balign 8
    \\ bal 1f
    \\ nop
    \\2:
    \\
++ (if (is_n32)
    \\ .gpword 2b
    \\ .gpword __cancel
    \\1:
    \\ lw $3, 0($ra)
    \\ subu $3, $ra, $3
    \\ lw $25, 4($ra)
    \\ addu $25, $25, $3
    \\ jr $25
    \\ move $ra, $2
else
    \\ .gpdword 2b
    \\ .gpdword __cancel
    \\1:
    \\ ld $3, ($ra)
    \\ dsubu $3, $ra, $3
    \\ ld $25, 8($ra)
    \\ daddu $25, $25, $3
    \\ jr $25
    \\ move $ra, $2
);
