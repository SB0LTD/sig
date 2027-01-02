//! What the front end has to know about a processor besides its calling convention: registers in
//! fixed roles, and the few instructions that are written as text (the stack pointer, `alloca`,
//! thread-local variables).

const std = @import("std");
const opt = @import("sig_opt");
const sig_asm = @import("sig_asm");
const cabi = opt.cabi;
const ir = opt.ir;
const Loc = ir.Loc;
const none = ir.none;
const Module = @import("Module.sig");
const Error = Module.Error;
const Model = Module.TlsModel;

pub const Arch = sig_asm.Arch;

/// Bytes of a pointer and of a general register.
pub fn word(a: Arch) u32 {
    return if (a.is64()) 8 else if (a == .avr) 2 else 4;
}
/// The most that the stack, and with it a variable, is a multiple of without more work.
pub fn stackAlign(a: Arch) u32 {
    return switch (a) {
        .avr => 1,
        .m68k => 4,
        .sparc, .bpfel, .bpfeb => 8,
        else => 16,
    };
}
pub fn isX86(a: Arch) bool {
    return a == .x86 or a == .x86_64;
}
pub fn isArm32(a: Arch) bool {
    return a == .arm or a == .thumb;
}
/// No registers: a function counts its parameters and variables, and instructions have a stack.
pub fn isWasm(a: Arch) bool {
    return a == .wasm32 or a == .wasm64;
}
pub fn isRiscV(a: Arch) bool {
    return a == .riscv32 or a == .riscv64;
}
/// The registers of these can hold vectors.
pub fn hasVectors(a: Arch) bool {
    return a == .x86_64 or a == .aarch64 or a == .x86;
}
/// Integers in registers of 64 bits have the sign of their lower half above it, or `extendsZero`.
pub fn extends(a: Arch) bool {
    return switch (a) {
        .riscv64, .loongarch64, .mips64, .mips64el, .powerpc64, .powerpc64le, .s390x, .sparc64 => true,
        else => false,
    };
}
/// But those without a sign have zeros there.
pub fn extendsZero(a: Arch) bool {
    return switch (a) {
        .powerpc64, .powerpc64le, .s390x, .sparc64 => true,
        else => false,
    };
}

/// The general register the blobs below take their operand in and leave their result in: the
/// first one for arguments (on MIPS too, where functions leave theirs elsewhere), on x86 eax.
pub fn first(a: Arch) u8 {
    return switch (a) {
        .riscv64, .riscv32 => 10,
        .loongarch64, .loongarch32, .mips, .mipsel, .mips64, .mips64el => 4,
        .powerpc, .powerpc64, .powerpc64le => 3,
        .s390x => 2,
        .sparc64, .sparc => 8,
        .avr => 24,
        .bpfel, .bpfeb => 1,
        else => 0,
    };
}
pub fn framePointer(a: Arch) u8 {
    return switch (a) {
        .x86_64, .x86 => 5,
        .aarch64 => 29,
        .arm => 11,
        .thumb => 7,
        .riscv64, .riscv32 => 8,
        .loongarch64, .loongarch32 => 22,
        .mips, .mipsel, .mips64, .mips64el => 30,
        .powerpc, .powerpc64, .powerpc64le => 31,
        .s390x => 11,
        .sparc64, .sparc => 30,
        .m68k => 14,
        .avr => 28,
        // It only reads that one, which nobody has to save.
        .bpfel, .bpfeb => 10,
        // No register; this is none of the others.
        .wasm32, .wasm64 => 31,
        else => unreachable, // `missing` in cfront.sig refused it
    };
}
/// A register every function gives back. In functions that move the stack pointer it keeps the
/// place their variables are at; the backends that ask for it here know no such functions.
pub fn base(a: Arch) ?u8 {
    return switch (a) {
        // The backends of the last ones find the variables without it.
        .x86_64, .aarch64, .m68k, .avr, .wasm32, .wasm64 => null,
        // Its frames do not grow.
        .bpfel, .bpfeb => null,
        .x86 => 6,
        .arm, .thumb => 8,
        .riscv64, .riscv32 => 9,
        .loongarch64, .loongarch32 => 23,
        .mips, .mipsel, .mips64, .mips64el => 23,
        // Not r30, which the linker's jumps to other modules may want on 32 bits.
        .powerpc, .powerpc64, .powerpc64le => 29,
        .s390x => 10,
        // %l6
        .sparc64, .sparc => 22,
        else => unreachable, // `missing` in cfront.sig refused it
    };
}

pub const Clobbers = struct { gp: u32, sse: u32 };
/// The registers a call may change.
pub fn clobbers(a: Arch, abi: cabi.Abi) Clobbers {
    return switch (a) {
        .x86_64 => if (abi == .win64) .{ .gp = 0x0f07, .sse = 0x003f } else .{ .gp = 0x0fc7, .sse = 0xffff },
        .aarch64 => .{ .gp = 0x4007_ffff, .sse = 0xffff_00ff },
        .x86 => .{ .gp = 7, .sse = 0xff },
        .arm, .thumb => .{ .gp = 0x500f, .sse = 0x00ff },
        .riscv64, .riscv32 => .{ .gp = 0xf003_fce2, .sse = if (keepsDoubles(abi)) 0xf003_fcff else 0xffff_ffff },
        .loongarch64, .loongarch32 => .{ .gp = 0x001f_fff2, .sse = if (keepsDoubles(abi)) 0x00ff_ffff else 0xffff_ffff },
        .mips, .mipsel => .{ .gp = 0x8300_fffe, .sse = 0x000f_ffff },
        .mips64, .mips64el => .{ .gp = 0x8300_fffe, .sse = 0x00ff_ffff },
        .powerpc, .powerpc64, .powerpc64le => .{ .gp = 0x1ff9, .sse = 0x3fff },
        .s390x => .{ .gp = 0x403f, .sse = 0x00ff },
        .sparc64, .sparc => .{ .gp = 0xbf3e, .sse = 0xffff },
        .m68k => .{ .gp = 0x0303, .sse = 0x03 },
        .avr => .{ .gp = opt.avr.call_clobber, .sse = 0 },
        .bpfel, .bpfeb => .{ .gp = opt.bpf.clobbers, .sse = 0 },
        .wasm32, .wasm64 => .{ .gp = 0, .sse = 0 },
        else => unreachable, // `missing` in cfront.sig refused it
    };
}
/// On RISC-V and LoongArch: whether a function gives some registers for floats back whole.
fn keepsDoubles(abi: cabi.Abi) bool {
    return switch (abi) {
        .lp64, .lp64f, .ilp32, .ilp32f => false,
        else => true,
    };
}
/// The registers a function must give back: on SPARC none that its window does not.
pub fn saved(a: Arch) Clobbers {
    return switch (a) {
        .x86_64 => .{ .gp = 0xf008, .sse = 0 },
        .aarch64 => .{ .gp = 0x1ff8_0000, .sse = 0x0000_ff00 },
        .x86 => .{ .gp = 0xc8, .sse = 0 },
        .arm, .thumb => .{ .gp = 0x0ff0, .sse = 0xff00 },
        .riscv64, .riscv32 => .{ .gp = 0x0ffc_0200, .sse = 0x0ffc_0300 },
        .loongarch64, .loongarch32 => .{ .gp = 0xff80_0000, .sse = 0xff00_0000 },
        .mips, .mipsel => .{ .gp = 0x00ff_0000, .sse = 0x5550_0000 },
        .mips64, .mips64el => .{ .gp = 0x00ff_0000, .sse = 0xff00_0000 },
        .powerpc, .powerpc64, .powerpc64le => .{ .gp = 0xffff_c000, .sse = 0xffff_c000 },
        .s390x => .{ .gp = 0x3fc0, .sse = 0xff00 },
        .sparc64, .sparc => .{ .gp = 0, .sse = 0 },
        .m68k => .{ .gp = 0x3cfc, .sse = 0xfc },
        // Without Y, the frame pointer.
        .avr => .{ .gp = opt.avr.call_saved & 0x0fff_ffff, .sse = 0 },
        // The call itself does it.
        .bpfel, .bpfeb => .{ .gp = 0, .sse = 0 },
        .wasm32, .wasm64 => .{ .gp = 0, .sse = 0 },
        else => unreachable, // `missing` in cfront.sig refused it
    };
}

const avr_set = "\tin r0, 0x3f\n\tcli\n\tout 0x3e, r25\n\tout 0x3f, r0\n\tout 0x3d, r24\n";

/// The stack pointer from the first register.
pub fn setStack(a: Arch) []const u8 {
    return switch (a) {
        .x86_64 => "\tmovq %rax, %rsp\n",
        .x86 => "\tmovl %eax, %esp\n",
        .aarch64 => "\tmov sp, x0\n",
        .arm, .thumb => "\tmov sp, r0\n",
        .riscv64, .riscv32 => "\tmv sp, a0\n",
        .loongarch64, .loongarch32 => "\tmove $sp, $a0\n",
        .mips, .mipsel, .mips64, .mips64el => "\tmove $sp, $4\n",
        // What was at the place it goes to belonged to `alloca`, and there is the chain of frames.
        .powerpc => "\tlwz 0, 0(1)\n\tsubf 12, 1, 3\n\tstwux 0, 1, 12\n",
        .powerpc64, .powerpc64le => "\tld 0, 0(1)\n\tsubf 12, 1, 3\n\tstdux 0, 1, 12\n",
        .s390x => "\tlg %r0, 0(%r15)\n\tlgr %r15, %r2\n\tstg %r0, 0(%r15)\n",
        .sparc64, .sparc => "\tmov %o0, %sp\n",
        .m68k => "\tmove.l %d0, %sp\n",
        // An interrupt between the two halves would write anywhere. They are the same addresses on XMEGA.
        .avr => avr_set,
        // From the operand stack.
        .wasm32, .wasm64 => "\tglobal.set __stack_pointer\n",
        // Refused before: cpp.sig asks for none.
        .bpfel, .bpfeb => "",
        else => unreachable, // `missing` in cfront.sig refused it
    };
}
pub fn getStack(a: Arch) []const u8 {
    return switch (a) {
        .x86_64 => "\tmovq %rsp, %rax\n",
        .x86 => "\tmovl %esp, %eax\n",
        .aarch64 => "\tmov x0, sp\n",
        .arm, .thumb => "\tmov r0, sp\n",
        .riscv64, .riscv32 => "\tmv a0, sp\n",
        .loongarch64, .loongarch32 => "\tmove $a0, $sp\n",
        .mips, .mipsel, .mips64, .mips64el => "\tmove $4, $sp\n",
        .powerpc, .powerpc64, .powerpc64le => "\tmr 3, 1\n",
        .s390x => "\tlgr %r2, %r15\n",
        .sparc64, .sparc => "\tmov %sp, %o0\n",
        .m68k => "\tmove.l %sp, %d0\n",
        .avr => "\tin r24, 0x3d\n\tin r25, 0x3e\n",
        .wasm32, .wasm64 => "\tglobal.get __stack_pointer\n",
        .bpfel, .bpfeb => "",
        else => unreachable, // `missing` in cfront.sig refused it
    };
}
/// The stack pointer as the function had it at its beginning, from `base`. The printers look for
/// this text: what follows is the function's end.
pub fn endStack(a: Arch) []const u8 {
    return switch (a) {
        .x86_64, .aarch64, .m68k, .avr, .wasm32, .wasm64, .bpfel, .bpfeb => "",
        .x86 => "\tmovl %esi, %esp\n",
        .arm, .thumb => "\tmov sp, r8\n",
        .riscv64, .riscv32 => "\tmv sp, s1\n",
        .loongarch64, .loongarch32 => "\tmove $sp, $s0\n",
        .mips, .mipsel, .mips64, .mips64el => "\tmove $sp, $23\n",
        .powerpc => "\tlwz 0, 0(1)\n\tsubf 12, 1, 29\n\tstwux 0, 1, 12\n",
        .powerpc64, .powerpc64le => "\tld 0, 0(1)\n\tsubf 12, 1, 29\n\tstdux 0, 1, 12\n",
        .s390x => "\tlgr %r15, %r10\n",
        .sparc64, .sparc => "\tmov %l6, %sp\n",
        else => unreachable, // `missing` in cfront.sig refused it
    };
}
/// As many bytes as the first register says, a multiple of `stackAlign`. The arguments of later calls lie
/// below, so the memory starts above them: `@OUT@` is their size, which is known only when the
/// function is written.
/// `probe`: every page in order is touched, which a full stack needs to be noticed.
pub fn allocate(a: Arch, probe: bool) []const u8 {
    if (probe) switch (a) {
        .arm, .thumb => return "1:\tcmp r0, #4096\n\tblo 2f\n\tsub sp, sp, #4096\n\tstr r0, [sp]\n\tsub r0, r0, #4096\n\tb 1b\n2:\tsub sp, sp, r0\n\tadd r0, sp, #@OUT@\n",
        .riscv64, .riscv32 => return "\tlui t0, 1\n1:\tbltu a0, t0, 2f\n\tsub sp, sp, t0\n\tsb a0, 0(sp)\n\tsub a0, a0, t0\n\tj 1b\n2:\tsub sp, sp, a0\n\taddi a0, sp, @OUT@\n",
        .loongarch64 => return "\tlu12i.w $t6, 1\n1:\tbltu $a0, $t6, 2f\n\tsub.d $sp, $sp, $t6\n\tst.b $a0, $sp, 0\n\tsub.d $a0, $a0, $t6\n\tb 1b\n2:\tsub.d $sp, $sp, $a0\n\taddi.d $a0, $sp, @OUT@\n",
        .loongarch32 => return "\tlu12i.w $t6, 1\n1:\tbltu $a0, $t6, 2f\n\tsub.w $sp, $sp, $t6\n\tst.b $a0, $sp, 0\n\tsub.w $a0, $a0, $t6\n\tb 1b\n2:\tsub.w $sp, $sp, $a0\n\taddi.w $a0, $sp, @OUT@\n",
        .mips, .mipsel => return "\tli $15, 4096\n1:\tsltu $24, $4, $15\n\tbnez $24, 2f\n\tsubu $sp, $sp, $15\n\tsb $4, 0($sp)\n\tsubu $4, $4, $15\n\tb 1b\n2:\tsubu $sp, $sp, $4\n\taddiu $4, $sp, @OUT@\n",
        .mips64, .mips64el => return "\tli $15, 4096\n1:\tsltu $24, $4, $15\n\tbnez $24, 2f\n\tdsubu $sp, $sp, $15\n\tsb $4, 0($sp)\n\tdsubu $4, $4, $15\n\tb 1b\n2:\tdsubu $sp, $sp, $4\n\tdaddiu $4, $sp, @OUT@\n",
        .powerpc => return "\tlwz 0, 0(1)\n1:\tcmplwi 3, 4096\n\tblt 2f\n\tstwu 0, -4096(1)\n\taddi 3, 3, -4096\n\tb 1b\n2:\tneg 3, 3\n\tstwux 0, 1, 3\n\taddi 3, 1, @OUT@\n",
        .powerpc64, .powerpc64le => return "\tld 0, 0(1)\n1:\tcmpldi 3, 4096\n\tblt 2f\n\tstdu 0, -4096(1)\n\taddi 3, 3, -4096\n\tb 1b\n2:\tneg 3, 3\n\tstdux 0, 1, 3\n\taddi 3, 1, @OUT@\n",
        .s390x => return "\tlg %r0, 0(%r15)\n1:\tclgfi %r2, 4096\n\tjl 2f\n\taghi %r15, -4096\n\tstg %r0, 0(%r15)\n\taghi %r2, -4096\n\tj 1b\n2:\tsgr %r15, %r2\n\tstg %r0, 0(%r15)\n\tla %r2, @OUT@+160(%r15)\n",
        .sparc64 => return "1:\tsubcc %o0, 4095, %g0\n\tbleu %xcc, 2f\n\tnop\n\tadd %sp, -4096, %sp\n\tldub [%sp+2047], %g0\n\tadd %o0, -4096, %o0\n\tba 1b\n\tnop\n2:\tsub %sp, %o0, %sp\n\tadd %sp, @OUT@+2223, %o0\n",
        .sparc => return "1:\tsubcc %o0, 4095, %g0\n\tbleu 2f\n\tnop\n\tadd %sp, -4096, %sp\n\tldub [%sp], %g0\n\tadd %o0, -4096, %o0\n\tba 1b\n\tnop\n2:\tsub %sp, %o0, %sp\n\tadd %sp, @OUT@+96, %o0\n",
        .m68k => return "1:\tcmp.l #4096, %d0\n\tbcs 2f\n\tlea -4096(%sp), %sp\n\ttst.b (%sp)\n\tsub.l #4096, %d0\n\tbra 1b\n2:\tsub.l %d0, %sp\n\tmove.l %sp, %d0\n\tadd.l #@OUT@, %d0\n",
        // The others below, and AVR and WebAssembly, which have no pages.
        else => {},
    };
    return switch (a) {
        // Every page in order: Windows gives the stack out that way, and elsewhere a guard page may be there.
        .x86_64 => "1:\tcmpq $4096, %rax\n\tjb 2f\n\tsubq $4096, %rsp\n\torq $0, (%rsp)\n\tsubq $4096, %rax\n\tjmp 1b\n2:\tsubq %rax, %rsp\n\tleaq @OUT@(%rsp), %rax\n",
        .x86 => "1:\tcmpl $4096, %eax\n\tjb 2f\n\tsubl $4096, %esp\n\torl $0, (%esp)\n\tsubl $4096, %eax\n\tjmp 1b\n2:\tsubl %eax, %esp\n\tleal @OUT@(%esp), %eax\n",
        .aarch64 => if (probe)
            "1:\tcmp x0, #4096\n\tb.lo 2f\n\tsub sp, sp, #4096\n\tldr xzr, [sp]\n\tsub x0, x0, #4096\n\tb 1b\n2:\tsub sp, sp, x0\n\tadd x0, sp, #@OUT@\n"
        else
            "\tsub sp, sp, x0\n\tadd x0, sp, #@OUT@\n",
        .arm, .thumb => "\tsub sp, sp, r0\n\tadd r0, sp, #@OUT@\n",
        .riscv64, .riscv32 => "\tsub sp, sp, a0\n\taddi a0, sp, @OUT@\n",
        .loongarch64 => "\tsub.d $sp, $sp, $a0\n\taddi.d $a0, $sp, @OUT@\n",
        .loongarch32 => "\tsub.w $sp, $sp, $a0\n\taddi.w $a0, $sp, @OUT@\n",
        .mips, .mipsel => "\tsubu $sp, $sp, $4\n\taddiu $4, $sp, @OUT@\n",
        .mips64, .mips64el => "\tdsubu $sp, $sp, $4\n\tdaddiu $4, $sp, @OUT@\n",
        // The lowest word is the address of the caller's frame, at every moment.
        .powerpc => "\tlwz 0, 0(1)\n\tneg 3, 3\n\tstwux 0, 1, 3\n\taddi 3, 1, @OUT@\n",
        .powerpc64, .powerpc64le => "\tld 0, 0(1)\n\tneg 3, 3\n\tstdux 0, 1, 3\n\taddi 3, 1, @OUT@\n",
        .s390x => "\tlg %r0, 0(%r15)\n\tsgr %r15, %r2\n\tstg %r0, 0(%r15)\n\tla %r2, @OUT@+160(%r15)\n",
        // The window and room for six arguments, 2047 bytes above the stack pointer.
        .sparc64 => "\tsub %sp, %o0, %sp\n\tadd %sp, @OUT@+2223, %o0\n",
        // The same without those bytes: 92, and the next multiple of 8.
        .sparc => "\tsub %sp, %o0, %sp\n\tadd %sp, @OUT@+96, %o0\n",
        .m68k => "\tsub.l %d0, %sp\n\tmove.l %sp, %d0\n\tadd.l #@OUT@, %d0\n",
        // The stack pointer names the byte below the last one. No arguments lie there: see avr_text.sig.
        .avr => "\tcom r25\n\tneg r24\n\tsbci r25, 255\n\tin r0, 0x3d\n\tadd r24, r0\n\tin r0, 0x3e\n\tadc r25, r0\n" ++ avr_set ++ "\tadiw r24, 1\n",
        // The size is on the operand stack already: its negative, and the stack pointer added.
        .wasm32 => "\ti32.const -1\n\ti32.xor\n\ti32.const 1\n\ti32.add\n\tglobal.get __stack_pointer\n\ti32.add\n\tglobal.set __stack_pointer\n\tglobal.get __stack_pointer\n",
        .wasm64 => "\ti64.const -1\n\ti64.xor\n\ti64.const 1\n\ti64.add\n\tglobal.get __stack_pointer\n\ti64.add\n\tglobal.set __stack_pointer\n\tglobal.get __stack_pointer\n",
        .bpfel, .bpfeb => "",
        else => unreachable, // `missing` in cfront.sig refused it
    };
}
pub fn breakpoint(a: Arch) []const u8 {
    return switch (a) {
        .x86_64, .x86 => "\tint3\n",
        .aarch64 => "\tbrk #0xf000\n",
        .arm, .thumb => "\tbkpt #0\n",
        .riscv64, .riscv32 => "\tebreak\n",
        .loongarch64, .loongarch32 => "\tbreak 0\n",
        .mips, .mipsel, .mips64, .mips64el => "\tbreak\n",
        .powerpc, .powerpc64, .powerpc64le => "\ttrap\n",
        // No instruction: a system says so with the signal of a debugger.
        .s390x => "\t.short 1\n",
        .sparc64, .sparc => "\tta 1\n",
        .m68k => "\ttrap #15\n",
        .avr => "\tbreak\n",
        // What comes behind it is not reached, so it may want anything from the operand stack.
        .wasm32, .wasm64 => "\tunreachable\n",
        // None; see `breakpoint` in builtins.sig.
        .bpfel, .bpfeb => "",
        else => unreachable, // `missing` in cfront.sig refused it
    };
}

// Thread-local variables.

pub const Tls = struct {
    text: []const u8,
    /// Registers it changes besides the first one, which gets the address.
    changed: Clobbers = .{ .gp = 0, .sse = 0 },
    /// Bytes at the stack pointer that belong to a function it calls.
    stack: u32 = 0,
};

/// The address of the thread-local `name` (quoted where needed).
pub fn threadLocal(m: *Module, name: []const u8, model: Model) Error!Tls {
    const all = clobbers(m.arch, m.abi);
    const dynamic = model == .@"global-dynamic" or model == .@"local-dynamic";
    switch (m.format) {
        .macho => return .{ .changed = all, .text = if (m.arch == .x86_64)
            try m.fmtText("\tmovq {s}@TLVP(%rip), %rdi\n\tcall *(%rdi)\n", .{name})
        else
            try m.fmtText("\tadrp x0, {s}@TLVPPAGE\n\tldr x0, [x0, {s}@TLVPPAGEOFF]\n\tldr x1, [x0]\n\tblr x1\n", .{ name, name }) },
        .coff => return .{ .changed = .{ .gp = 2, .sse = 0 }, .text = switch (m.arch) {
            .x86_64 => try m.fmtText("\tmovl _tls_index(%rip), %ecx\n\tmovq %gs:88, %rax\n\tmovq (%rax,%rcx,8), %rax\n\tleaq {s}@SECREL32(%rax), %rax\n", .{name}),
            .x86 => try m.fmtText("\tmovl __tls_index, %ecx\n\tmovl %fs:44, %eax\n\tmovl (%eax,%ecx,4), %eax\n\tleal {s}@SECREL32(%eax), %eax\n", .{name}),
            .aarch64 => try m.fmtText("\tadrp x1, _tls_index\n\tldr w1, [x1, :lo12:_tls_index]\n\tldr x0, [x18, #88]\n\tldr x0, [x0, x1, lsl #3]\n\tadd x0, x0, :secrel_hi12:{s}\n\tadd x0, x0, :secrel_lo12:{s}\n", .{ name, name }),
            else => return error.Unsupported,
        } },
        .elf => {},
    }
    const local = model == .@"local-exec";
    const one: Clobbers = .{ .gp = @as(u32, 1) << @intCast(first(m.arch) + 1), .sse = 0 };
    switch (m.arch) {
        .x86_64 => {
            if (local) return .{ .text = try m.fmtText("\tmovq %fs:0, %rax\n\tleaq {s}@TPOFF(%rax), %rax\n", .{name}) };
            if (!dynamic) return .{ .text = try m.fmtText("\tmovq %fs:0, %rax\n\taddq {s}@GOTTPOFF(%rip), %rax\n", .{name}) };
            // The prefixes make room for what the linker may put here instead.
            return .{ .changed = all, .text = try m.fmtText("\t.byte 0x66\n\tleaq {s}@TLSGD(%rip), %rdi\n\t.byte 0x66, 0x66, 0x48\n\tcall __tls_get_addr@PLT\n", .{name}) };
        },
        .x86 => {
            if (local) return .{ .text = try m.fmtText("\tmovl %gs:0, %eax\n\tleal {s}@NTPOFF(%eax), %eax\n", .{name}) };
            if (!dynamic and !m.o.pic and !m.o.pie) return .{ .text = try m.fmtText("\tmovl %gs:0, %eax\n\taddl {s}@INDNTPOFF, %eax\n", .{name}) };
            const table = "\tcall 1f\n1:\tpopl %ecx\n\taddl $_GLOBAL_OFFSET_TABLE_+(.-1b), %ecx\n";
            if (!dynamic) return .{ .changed = one, .text = try m.fmtText(table ++ "\tmovl %gs:0, %eax\n\taddl {s}@GOTNTPOFF(%ecx), %eax\n", .{name}) };
            return .{ .changed = all, .text = try m.fmtText(table ++ "\tleal {s}@TLSGD(%ecx), %eax\n\tcall *___tls_get_addr@GOT(%ecx)\n", .{name}) };
        },
        .aarch64 => {
            if (local) return .{ .text = try m.fmtText("\tmrs x0, tpidr_el0\n\tadd x0, x0, :tprel_hi12:{s}, lsl #12\n\tadd x0, x0, :tprel_lo12_nc:{s}\n", .{ name, name }) };
            if (!dynamic) return .{ .changed = one, .text = try m.fmtText("\tmrs x0, tpidr_el0\n\tadrp x1, :gottprel:{s}\n\tldr x1, [x1, :gottprel_lo12:{s}]\n\tadd x0, x0, x1\n", .{ name, name }) };
            return .{ .changed = all, .text = try m.fmtText("\tadrp x0, :tlsdesc:{s}\n\tldr x1, [x0, :tlsdesc_lo12:{s}]\n\tadd x0, x0, :tlsdesc_lo12:{s}\n\t.tlsdesccall {s}\n\tblr x1\n\tmrs x1, tpidr_el0\n\tadd x0, x0, x1\n", .{ name, name, name, name }) };
        },
        .riscv64, .riscv32 => {
            if (local) return .{ .text = try m.fmtText("\tlui a0, %tprel_hi({s})\n\tadd a0, a0, tp, %tprel_add({s})\n\taddi a0, a0, %tprel_lo({s})\n", .{ name, name, name }) };
            if (!dynamic) return .{ .text = try m.fmtText("\tla.tls.ie a0, {s}\n\tadd a0, a0, tp\n", .{name}) };
            return .{ .changed = all, .text = try m.fmtText("\tla.tls.gd a0, {s}\n\tcall __tls_get_addr@plt\n", .{name}) };
        },
        .loongarch64, .loongarch32 => {
            const add: []const u8 = if (m.arch == .loongarch32) "add.w" else "add.d";
            const call: []const u8 = if (m.arch == .loongarch32) "bl" else "call36";
            if (local) return .{ .text = try m.fmtText("\tla.tls.le $a0, {s}\n\t{s} $a0, $a0, $tp\n", .{ name, add }) };
            if (!dynamic) return .{ .text = try m.fmtText("\tla.tls.ie $a0, {s}\n\t{s} $a0, $a0, $tp\n", .{ name, add }) };
            return .{ .changed = all, .text = try m.fmtText("\tla.tls.gd $a0, {s}\n\t{s} __tls_get_addr\n", .{ name, call }) };
        },
        .arm, .thumb => {
            // Where the program counter is when an instruction reads it.
            const ahead: u32 = if (m.arch == .thumb) 4 else 8;
            if (dynamic) return .{
                .changed = all,
                .text = try m.fmtText("\tldr r0, 1f\n2:\tadd r0, r0, pc\n\tbl __tls_get_addr\n\tb 3f\n\t.p2align 2\n1:\t.word {s}(TLSGD)+(.-2b-{d})\n3:\n", .{ name, ahead }),
            };
            const thread = if (m.arm.thread_register) "\tmrc p15, 0, r0, c13, c0, 3\n" else "\tbl __aeabi_read_tp\n";
            const changed: Clobbers = .{ .gp = 2 | (1 << 12) | (1 << 14), .sse = 0 };
            if (local) return .{ .changed = changed, .text = try m.fmtText("{s}\tldr r1, 1f\n\tadd r0, r0, r1\n\tb 2f\n\t.p2align 2\n1:\t.word {s}(TPOFF)\n2:\n", .{ thread, name }) };
            return .{
                .changed = changed,
                .text = try m.fmtText("{s}\tldr r1, 1f\n3:\tadd r1, r1, pc\n\tldr r1, [r1]\n\tadd r0, r0, r1\n\tb 2f\n\t.p2align 2\n1:\t.word {s}(GOTTPOFF)+(.-3b-{d})\n2:\n", .{ thread, name, ahead }),
            };
        },
        .mips, .mipsel, .mips64, .mips64el => {
            const wide = m.arch.is64();
            const add = if (wide) "daddu" else "addu";
            const addi = if (wide) "daddiu" else "addiu";
            const load = if (wide) "ld" else "lw";
            const pic = m.o.pic or m.o.pie;
            // Without a register that has the address of the table the program's own variables only.
            if (local or (!dynamic and !pic)) return .{ .text = try m.fmtText("\trdhwr $4, $29\n\tlui $1, %tprel_hi({s})\n\t{s} $4, $4, $1\n\t{s} $4, $4, %tprel_lo({s})\n", .{ name, add, addi, name }) };
            if (!pic) return error.Unsupported;
            if (!dynamic) return .{ .text = try m.fmtText("\trdhwr $4, $29\n\t{s} $1, %gottprel({s})($28)\n\t{s} $4, $4, $1\n", .{ load, name, add }) };
            return .{ .changed = all, .stack = if (wide) 0 else 16, .text = try m.fmtText("\t{s} $4, $28, %tlsgd({s})\n\t{s} $25, %call16(__tls_get_addr)($28)\n\tjalr $25\n\tmove $4, $2\n", .{ addi, name, load }) };
        },
        .powerpc64, .powerpc64le => {
            if (local) return .{ .text = try m.fmtText("\taddis 3, 13, {s}@tprel@ha\n\taddi 3, 3, {s}@tprel@l\n", .{ name, name }) };
            if (!dynamic) return .{ .text = try m.fmtText("\taddis 3, 2, {s}@got@tprel@ha\n\tld 3, {s}@got@tprel@l(3)\n\tadd 3, 3, 13\n", .{ name, name }) };
            return .{ .changed = all, .text = try m.fmtText("\taddis 3, 2, {s}@got@tlsgd@ha\n\taddi 3, 3, {s}@got@tlsgd@l\n\tbl __tls_get_addr({s}@tlsgd)\n\tnop\n", .{ name, name, name }) };
        },
        .powerpc => {
            if (local) return .{ .text = try m.fmtText("\taddis 3, 2, {s}@tprel@ha\n\taddi 3, 3, {s}@tprel@l\n", .{ name, name }) };
            const table = if (m.o.pic or m.o.pie)
                "\tmflr 0\n\tbcl 20, 31, 1f\n1:\tmflr 3\n\tmtlr 0\n\taddis 3, 3, _GLOBAL_OFFSET_TABLE_-1b@ha\n\taddi 3, 3, _GLOBAL_OFFSET_TABLE_-1b@l\n"
            else
                "\tlis 3, _GLOBAL_OFFSET_TABLE_@ha\n\taddi 3, 3, _GLOBAL_OFFSET_TABLE_@l\n";
            if (!dynamic) return .{ .text = try m.fmtText("{s}\taddis 3, 3, {s}@got@tprel@ha\n\tlwz 3, {s}@got@tprel@l(3)\n\tadd 3, 3, 2\n", .{ table, name, name }) };
            return .{ .changed = all, .text = try m.fmtText("{s}\taddis 3, 3, {s}@got@tlsgd@ha\n\taddi 3, 3, {s}@got@tlsgd@l\n\tbl __tls_get_addr@plt({s}@tlsgd)\n", .{ table, name, name, name }) };
        },
        .s390x => {
            // The thread pointer in two halves, and a word in the code behind a jump.
            const thread = "\tear %r2, %a0\n\tsllg %r2, %r2, 32\n\tear %r2, %a1\n";
            const link: Clobbers = .{ .gp = 2, .sse = 0 };
            if (local) return .{ .changed = link, .text = try m.fmtText(thread ++ "\tbras %r1, 1f\n\t.quad {s}@NTPOFF\n1:\tlg %r1, 0(%r1)\n\tla %r2, 0(%r1,%r2)\n", .{name}) };
            if (!dynamic) return .{ .changed = link, .text = try m.fmtText(thread ++ "\tlgrl %r1, {s}@INDNTPOFF\n\tla %r2, 0(%r1,%r2)\n", .{name}) };
            var c = all;
            // The table's address, for the function and the jumps to it.
            c.gp |= 1 << 12;
            return .{ .changed = c, .text = try m.fmtText("\tlarl %r12, _GLOBAL_OFFSET_TABLE_\n\tbras %r1, 1f\n\t.quad {s}@TLSGD\n1:\tlg %r2, 0(%r1)\n\tbrasl %r14, __tls_get_offset@PLT:tls_gdcall:{s}\n" ++
                "\tear %r1, %a0\n\tsllg %r1, %r1, 32\n\tear %r1, %a1\n\tla %r2, 0(%r1,%r2)\n", .{ name, name }) };
        },
        .sparc64, .sparc => {
            // %g7 is the thread's address.
            const old = m.sparc.model == .v8;
            const some: Clobbers = .{ .gp = if (old) (1 << 5) | (1 << 15) else 1 << 5, .sse = 0 };
            if (local) return .{ .text = try m.fmtText("\tsethi %tle_hix22({s}), %o0\n\txor %o0, %tle_lox10({s}), %o0\n\tadd %g7, %o0, %o0\n", .{ name, name }) };
            const near = "\tsethi %pc22(_GLOBAL_OFFSET_TABLE_+4), %o0\n\tor %o0, %pc10(_GLOBAL_OFFSET_TABLE_+8), %o0\n";
            const table: []const u8 = switch (m.sparc.model) {
                .v9 => "\trd %pc, %g5\n" ++ near ++ "\tsra %o0, 0, %o0\n\tadd %o0, %g5, %o0\n",
                .v8plus => "\trd %pc, %g5\n" ++ near ++ "\tadd %o0, %g5, %o0\n",
                // A call says where it is.
                .v8 => "\tcall .+8\n" ++ near ++ "\tadd %o0, %o7, %o0\n",
            };
            const load: []const u8 = if (m.arch == .sparc) "ld" else "ldx";
            if (!dynamic) return .{ .changed = some, .text = try m.fmtText("{s}\tsethi %tie_hi22({s}), %g5\n\tadd %g5, %tie_lo10({s}), %g5\n\t{s} [%o0+%g5], %o0, %tie_{s}({s})\n\tadd %g7, %o0, %o0, %tie_add({s})\n", .{ table, name, name, load, load, name, name }) };
            return .{ .changed = all, .text = try m.fmtText("{s}\tsethi %tgd_hi22({s}), %o1\n\tadd %o1, %tgd_lo10({s}), %o1\n\tadd %o0, %o1, %o0, %tgd_add({s})\n\tcall __tls_get_addr, %tgd_call({s})\n\tnop\n", .{ table, name, name, name, name }) };
        },
        .m68k => {
            const pic = m.o.pic or m.o.pie;
            // The system says where the thread's variables are, in %a0.
            const thread = if (pic) "\tbsr.l __m68k_read_tp@PLTPC\n\tmove.l %a0, %d0\n" else "\tjsr __m68k_read_tp\n\tmove.l %a0, %d0\n";
            const table = "\tlea (_GLOBAL_OFFSET_TABLE_@GOTPC,%pc), %a1\n";
            if (local) return .{ .changed = all, .text = try m.fmtText("{s}\tadd.l #{s}@TPOFF, %d0\n", .{ thread, name }) };
            if (!dynamic) return .{ .changed = all, .text = try m.fmtText("{s}" ++ table ++ "\tadd.l ({s}@GOTTPOFF,%a1), %d0\n", .{ thread, name }) };
            return .{ .changed = all, .text = try m.fmtText(table ++ "\tlea ({s}@TLSGD,%a1), %a0\n\tmove.l %a0, -(%sp)\n\tbsr.l __tls_get_addr@PLTPC\n\taddq.l #4, %sp\n\tmove.l %a0, %d0\n", .{name}) };
        },
        .wasm32, .wasm64 => {
            // One module: nobody else has variables of a thread.
            const w = if (m.arch == .wasm64) "i64" else "i32";
            return .{ .text = try m.fmtText("\tglobal.get __tls_base\n\t{s}.const {s}@TLSREL\n\t{s}.add\n", .{ w, name, w }) };
        },
        // One thread, no convention for more.
        .avr => return error.Unsupported,
        .bpfel, .bpfeb => {
            m.why = "thread-local variables";
            return error.Unsupported;
        },
        else => unreachable, // `missing` in cfront.sig refused it
    }
}

// What the library does for integers of 64 bits where registers have 32.

/// `m`: the module, or whatever else has `arch`, `abi`, `arm` and gives symbols for `library`. `big`: the
/// highest byte comes first, which `arch` need not say.
pub fn halvesOf(m: anytype, big: bool) Error!ir.Halves {
    const T = ir.Halves.Helper;
    const Owner = @TypeOf(m);
    const c = clobbers(m.arch, m.abi);
    const S = struct {
        fn helper(x: Owner, name: []const u8, args: [6]u32, back: [2]u32, stack: u32) Error!T {
            return .{ .sym = try x.library(name), .args = args, .ret = back, .stack = stack };
        }
    };
    const nothing = [2]u32{ none, none };
    if (m.arch == .x86) {
        const four = [6]u32{ Loc.stack(0), Loc.stack(4), Loc.stack(8), Loc.stack(12), none, none };
        const back = [2]u32{ Loc.gp(0), Loc.gp(2) };
        // What several threads change goes through cmpxchg8b.
        return .{
            .pack = true,
            .ret_hi = Loc.gp(2),
            .gp_clobber = c.gp,
            .sse_clobber = c.sse,
            .udiv = try S.helper(m, "__udivdi3", four, back, 16),
            .sdiv = try S.helper(m, "__divdi3", four, back, 16),
            .urem = try S.helper(m, "__umoddi3", four, back, 16),
            .srem = try S.helper(m, "__moddi3", four, back, 16),
            .from_f32 = try S.helper(m, "__fixsfdi", four, back, 16),
            .from_f64 = try S.helper(m, "__fixdfdi", four, back, 16),
        };
    }
    if (isArm32(m.arch)) {
        // The lower half and the upper one; with the highest byte first this is in the first register.
        const low: [2]u32 = if (big) .{ Loc.gp(1), Loc.gp(0) } else .{ Loc.gp(0), Loc.gp(1) };
        const high: [2]u32 = if (big) .{ Loc.gp(3), Loc.gp(2) } else .{ Loc.gp(2), Loc.gp(3) };
        const four = [6]u32{ low[0], low[1], high[0], high[1], none, none };
        // An address, a value at an even register, how strong.
        const value = [6]u32{ Loc.gp(0), high[0], high[1], Loc.stack(0), none, none };
        // One number from its first register on, or an address and how strong.
        const one = [6]u32{ Loc.gp(0), Loc.gp(1), none, none, none, none };
        return .{
            .pack = m.arm.fpu != .none,
            .gp_clobber = c.gp,
            .sse_clobber = if (m.arm.fpu == .none) 0 else c.sse,
            .udiv = try S.helper(m, "__aeabi_uldivmod", four, low, 0),
            .sdiv = try S.helper(m, "__aeabi_ldivmod", four, low, 0),
            .urem = try S.helper(m, "__aeabi_uldivmod", four, high, 0),
            .srem = try S.helper(m, "__aeabi_ldivmod", four, high, 0),
            .from_f32 = try S.helper(m, "__aeabi_f2lz", one, low, 0),
            .from_f64 = try S.helper(m, "__aeabi_d2lz", one, low, 0),
            .load = try S.helper(m, "__atomic_load_8", one, low, 0),
            .store = try S.helper(m, "__atomic_store_8", value, nothing, 8),
            .swap = try S.helper(m, "__atomic_exchange_8", value, low, 8),
            .fetchadd = try S.helper(m, "__atomic_fetch_add_8", value, low, 8),
            .cas = try S.helper(m, "__atomic_compare_exchange_8", .{ Loc.gp(0), Loc.gp(1), high[0], high[1], Loc.stack(0), Loc.stack(4) }, nothing, 8),
        };
    }
    if (m.arch.isMips() or m.arch.isPpc()) {
        // A number of 64 bits is in two registers side by side, as in memory.
        const P = struct {
            fn pair(upper_first: bool, k: u32) [2]u32 {
                return if (upper_first) .{ Loc.gp(k + 1), Loc.gp(k) } else .{ Loc.gp(k), Loc.gp(k + 1) };
            }
        };
        const mips = m.arch.isMips();
        // The registers of the arguments, and of a result.
        const a: u32 = first(m.arch);
        const back = P.pair(big, if (mips) 2 else 3);
        const x = P.pair(big, a);
        const y = P.pair(big, a + 2);
        const two = [6]u32{ x[0], x[1], y[0], y[1], none, none };
        const one = [6]u32{ Loc.sse(if (mips) 12 else 1), none, none, none, none, none };
        // MIPS has room on the stack for the first four words as well.
        const room: u32 = if (mips) 16 else 0;
        const more: u32 = if (mips) 24 else 0;
        const fifth = if (mips) Loc.stack(16) else Loc.gp(7);
        const sixth = if (mips) Loc.stack(20) else Loc.gp(8);
        // An address, a value at an even place, how strong.
        const value = [6]u32{ Loc.gp(a), y[0], y[1], fifth, none, none };
        return .{
            .pack = mips,
            .gp_clobber = c.gp,
            .sse_clobber = c.sse,
            .udiv = try S.helper(m, "__udivdi3", two, back, room),
            .sdiv = try S.helper(m, "__divdi3", two, back, room),
            .urem = try S.helper(m, "__umoddi3", two, back, room),
            .srem = try S.helper(m, "__moddi3", two, back, room),
            .from_f32 = try S.helper(m, "__fixsfdi", one, back, room),
            .from_f64 = try S.helper(m, "__fixdfdi", one, back, room),
            .load = try S.helper(m, "__atomic_load_8", .{ Loc.gp(a), Loc.gp(a + 1), none, none, none, none }, back, room),
            .store = try S.helper(m, "__atomic_store_8", value, nothing, more),
            .swap = try S.helper(m, "__atomic_exchange_8", value, back, more),
            .fetchadd = try S.helper(m, "__atomic_fetch_add_8", value, back, more),
            .cas = try S.helper(m, "__atomic_compare_exchange_8", .{ Loc.gp(a), Loc.gp(a + 1), y[0], y[1], fifth, sixth }, nothing, more),
        };
    }
    if (m.arch == .sparc) {
        // The upper half comes first, and nothing is skipped to put it in an even register.
        const o0 = Loc.gp(8);
        const o1 = Loc.gp(9);
        const o2 = Loc.gp(10);
        const o3 = Loc.gp(11);
        const o4 = Loc.gp(12);
        const two = [6]u32{ o1, o0, o3, o2, none, none };
        const one = [6]u32{ o0, none, none, none, none, none };
        // An address, a number, how strong.
        const value = [6]u32{ o0, o2, o1, o3, none, none };
        const back = [2]u32{ o1, o0 };
        return .{
            .pack = true,
            .gp_clobber = c.gp,
            .sse_clobber = c.sse,
            .udiv = try S.helper(m, "__udivdi3", two, back, 0),
            .sdiv = try S.helper(m, "__divdi3", two, back, 0),
            .urem = try S.helper(m, "__umoddi3", two, back, 0),
            .srem = try S.helper(m, "__moddi3", two, back, 0),
            .from_f32 = try S.helper(m, "__fixsfdi", one, back, 0),
            .from_f64 = try S.helper(m, "__fixdfdi", one, back, 0),
            .load = try S.helper(m, "__atomic_load_8", .{ o0, o1, none, none, none, none }, back, 0),
            .store = try S.helper(m, "__atomic_store_8", value, nothing, 0),
            .swap = try S.helper(m, "__atomic_exchange_8", value, back, 0),
            .fetchadd = try S.helper(m, "__atomic_fetch_add_8", value, back, 0),
            .cas = try S.helper(m, "__atomic_compare_exchange_8", .{ o0, o1, o3, o2, o4, Loc.gp(13) }, nothing, 0),
        };
    }
    if (m.arch == .m68k) {
        // Everything on the stack, the upper half first.
        const St = Loc.stack;
        const two = [6]u32{ St(4), St(0), St(12), St(8), none, none };
        const one = [6]u32{ St(0), none, none, none, none, none };
        const value = [6]u32{ St(0), St(8), St(4), St(12), none, none };
        const back = [2]u32{ Loc.gp(1), Loc.gp(0) };
        return .{
            .gp_clobber = c.gp,
            .sse_clobber = c.sse,
            .udiv = try S.helper(m, "__udivdi3", two, back, 16),
            .sdiv = try S.helper(m, "__divdi3", two, back, 16),
            .urem = try S.helper(m, "__umoddi3", two, back, 16),
            .srem = try S.helper(m, "__moddi3", two, back, 16),
            .from_f32 = try S.helper(m, "__fixsfdi", one, back, 4),
            .from_f64 = try S.helper(m, "__fixdfdi", one, back, 8),
            .load = try S.helper(m, "__atomic_load_8", .{ St(0), St(4), none, none, none, none }, back, 8),
            .store = try S.helper(m, "__atomic_store_8", value, nothing, 16),
            .swap = try S.helper(m, "__atomic_exchange_8", value, back, 16),
            .fetchadd = try S.helper(m, "__atomic_fetch_add_8", value, back, 16),
            .cas = try S.helper(m, "__atomic_compare_exchange_8", .{ St(0), St(4), St(12), St(8), St(16), St(20) }, nothing, 24),
        };
    }
    const loong = m.arch == .loongarch32;
    const a: u32 = first(m.arch);
    var six: [6]u32 = undefined;
    for (&six, 0..) |*l, i| l.* = Loc.gp(a + @as(u32, @intCast(i)));
    if (big) {
        // The upper half of a number is in the first of its two registers.
        const x = [2]u32{ six[1], six[0] };
        const y = [2]u32{ six[3], six[2] };
        const two = [6]u32{ x[0], x[1], y[0], y[1], none, none };
        const one = [6]u32{ Loc.sse(10), none, none, none, none, none };
        // An address, a number, how strong.
        const value = [6]u32{ six[0], six[2], six[1], six[3], none, none };
        return .{
            .gp_clobber = c.gp,
            .sse_clobber = c.sse,
            .udiv = try S.helper(m, "__udivdi3", two, x, 0),
            .sdiv = try S.helper(m, "__divdi3", two, x, 0),
            .urem = try S.helper(m, "__umoddi3", two, x, 0),
            .srem = try S.helper(m, "__moddi3", two, x, 0),
            .from_f32 = try S.helper(m, "__fixsfdi", one, x, 0),
            .from_f64 = try S.helper(m, "__fixdfdi", one, x, 0),
            .load = try S.helper(m, "__atomic_load_8", .{ six[0], six[1], none, none, none, none }, x, 0),
            .store = try S.helper(m, "__atomic_store_8", value, nothing, 0),
            .swap = try S.helper(m, "__atomic_exchange_8", value, x, 0),
            .fetchadd = try S.helper(m, "__atomic_fetch_add_8", value, x, 0),
            .cas = try S.helper(m, "__atomic_compare_exchange_8", .{ six[0], six[1], y[0], y[1], six[4], six[5] }, nothing, 0),
        };
    }
    var float = six;
    // Never asked for where the other registers have the floats: soft.sig has made calls of them.
    float[0] = Loc.sse(if (loong) 0 else 10);
    const back = [2]u32{ six[0], six[1] };
    return .{
        // Registers for doubles exchange their halves with two others.
        .pack = loong and m.loong.d,
        .gp_clobber = c.gp,
        .sse_clobber = c.sse,
        .udiv = try S.helper(m, "__udivdi3", six, back, 0),
        .sdiv = try S.helper(m, "__divdi3", six, back, 0),
        .urem = try S.helper(m, "__umoddi3", six, back, 0),
        .srem = try S.helper(m, "__moddi3", six, back, 0),
        .from_f32 = try S.helper(m, "__fixsfdi", float, back, 0),
        .from_f64 = try S.helper(m, "__fixdfdi", float, back, 0),
        .load = try S.helper(m, "__atomic_load_8", six, back, 0),
        .store = try S.helper(m, "__atomic_store_8", six, nothing, 0),
        .swap = try S.helper(m, "__atomic_exchange_8", six, back, 0),
        .fetchadd = try S.helper(m, "__atomic_fetch_add_8", six, back, 0),
        .cas = try S.helper(m, "__atomic_compare_exchange_8", six, nothing, 0),
    };
}

test "roles do not collide" {
    for (std.enums.values(Arch)) |a| {
        // No C for these yet.
        if (a == .powerpcle) continue;
        // No registers at all.
        if (isWasm(a)) continue;
        const abi: cabi.Abi = if (a == .x86_64) .sysv else .aapcs64;
        const c = clobbers(a, abi);
        const s = saved(a);
        try std.testing.expectEqual(@as(u32, 0), c.gp & s.gp);
        try std.testing.expectEqual(@as(u32, 0), c.sse & s.sse);
        try std.testing.expect((c.gp >> @intCast(first(a))) & 1 != 0);
        if (base(a)) |b| {
            // SPARC: a window gives it.
            try std.testing.expect((s.gp >> @intCast(b)) & 1 != 0 or (a.isSparc() and b >= 16));
            try std.testing.expect(b != framePointer(a));
        }
    }
}
