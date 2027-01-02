//! Code that has only general registers: kernels, whose user's vector registers nobody saved.
//! Floats are integers of their size then, everywhere: in registers, as arguments and as results,
//! and compiler_rt computes with them. This is what `-msoft-float` and `-mgeneral-regs-only` mean
//! for x86 and ARM64, and what the ABI `sf` means, which is the default without an operating system.

const std = @import("std");

/// Whether code for this target must leave vector and floating-point registers alone.
pub fn needed(target: *const std.Target) bool {
    return switch (target.cpu.arch) {
        // Floats of 64 bits need SSE2; the older coprocessor is only used for `f80`.
        .x86_64 => target.abi.float() == .soft or !target.cpu.has(.x86, .sse2),
        .x86 => target.abi.float() == .soft,
        .aarch64, .aarch64be => target.abi.float() == .soft or !target.cpu.has(.aarch64, .fp_armv8),
        .mips, .mipsel, .mipsr6, .mipsr6el, .mips64, .mips64el, .mips64r6, .mips64r6el, .s390x => target.abi.float() == .soft,
        .powerpc, .powerpc64, .powerpc64le => target.abi.float() == .soft or !target.cpu.has(.powerpc, .fpu),
        .sparc, .sparc64 => target.abi.float() == .soft or !target.cpu.has(.sparc, .fpu),
        .m68k => target.abi.float() == .soft or !target.cpu.hasAny(.m68k, &.{ .isa_68881, .isa_68882 }),
        else => false,
    };
}

/// Bytes of the largest float that the C conventions of RISC-V and LoongArch pass in a register for
/// floats; 0: they are all in general ones. Such a processor may still compute with its own floats.
pub fn passed(target: *const std.Target) u8 {
    const cpu = &target.cpu;
    const f, const d = if (cpu.arch.isRiscv())
        .{ cpu.has(.riscv, .f) and !cpu.has(.riscv, .e), cpu.has(.riscv, .d) }
    else
        .{ cpu.has(.loongarch, .f), cpu.has(.loongarch, .d) };
    const abi = target.abi.float();
    if (abi == .soft or !f) return 0;
    return if (abi == .hard64 and d) 8 else 4;
}

/// Whether the instructions of an x86 feature have operands in other registers than the general ones.
pub fn isVector(feature: std.Target.x86.Feature) bool {
    const names = [_][]const u8{ "3dnow", "aes", "amx", "avx", "f16c", "fma", "gfni", "mmx", "pclmul", "sha", "sm3", "sm4", "sse", "ssse3", "vaes", "vpclmulqdq", "x87", "xop", "387", "287", "8087", "kl", "widekl" };
    switch (feature) {
        inline else => |x| {
            const vector = comptime blk: {
                @setEvalBranchQuota(100_000);
                for (names) |name| if (std.mem.startsWith(u8, @tagName(x), name)) break :blk true;
                break :blk false;
            };
            return vector;
        },
    }
}

/// Whether an instruction of ARM64 works with a vector or floating-point register. The groups of the
/// encoding are told apart by bits 25 to 28.
pub fn isVectorWord(w: u32) bool {
    const group = (w >> 25) & 0xf;
    // Loads and stores say it in bit 26; `prfm` of a literal and tags of memory do not have it.
    if (group & 0b0101 == 0b0100) return (w >> 26) & 1 != 0;
    return group & 0b0111 == 0b0111 or
        // SVE and SME.
        group == 0b0010 or (group == 0b0000 and w >> 31 != 0);
}

pub const what = "'{f}' needs a vector or floating-point register, and the target allows only general ones: {s}";

test needed {
    const t = std.testing;
    const query = struct {
        fn of(arch: std.Target.Cpu.Arch, abi: std.Target.Abi) std.Target {
            const os: std.Target.Os = .{ .tag = .freestanding, .version_range = .{ .none = {} } };
            return .{
                .cpu = std.Target.Cpu.baseline(arch, os, abi).?,
                .os = os,
                .abi = abi,
                .ofmt = .elf,
            };
        }
    }.of;
    for ([_]std.Target.Cpu.Arch{ .x86_64, .x86, .aarch64 }) |arch| {
        try t.expect(needed(&query(arch, .sf)));
        try t.expect(!needed(&query(arch, .none)));
    }
    for ([_]std.Target.Cpu.Arch{ .mips, .mipsel, .mips64, .mips64el, .powerpc64, .powerpc64le, .sparc64, .s390x }) |arch| {
        try t.expect(needed(&query(arch, .sf)));
        try t.expect(!needed(&query(arch, .none)));
    }
    for ([_]std.Target.Cpu.Arch{ .powerpc, .sparc, .m68k }) |arch| try t.expect(needed(&query(arch, .sf)));
    for ([_]std.Target.Cpu.Arch{ .riscv64, .riscv32, .loongarch64, .loongarch32 }) |arch| {
        try t.expectEqual(0, passed(&query(arch, .sf)));
        try t.expectEqual(8, passed(&query(arch, .none)));
        try t.expectEqual(4, passed(&query(arch, .f32)));
    }
    var kernel = query(.x86_64, .none);
    kernel.cpu.features.removeFeature(@intCast(@backingInt(std.Target.x86.Feature.sse2)));
    try t.expect(needed(&kernel));
}

test isVector {
    const t = std.testing;
    for ([_]std.Target.x86.Feature{ .sse, .sse2, .sse4_1, .avx, .avx512f, .fma, .sha, .aes, .mmx }) |x| try t.expect(isVector(x));
    for ([_]std.Target.x86.Feature{ .bmi, .bmi2, .popcnt, .lzcnt, .cmov, .cx16, .shstk, .fsrm, .crc32 }) |x| try t.expect(!isVector(x));
}

test isVectorWord {
    const t = std.testing;
    for ([_]u32{
        0x3dc0_0000, // ldr q0, [x0]
        0xfd40_0000, // ldr d0, [x0]
        0xad00_0400, // stp q0, q1, [x0]
        0x6d00_0400, // stp d0, d1, [x0]
        0x4c00_7000, // st1 {v0.16b}, [x0]
        0x1c00_0000, // ldr s0, a literal
        0x9e67_0000, // fmov d0, x0
        0x1e61_2800, // fadd d0, d0, d1
        0x4e20_5800, // cnt v0.16b, v0.16b
    }) |w| try t.expect(isVectorWord(w));
    for ([_]u32{
        0xf940_0000, // ldr x0, [x0]
        0xa900_0400, // stp x0, x1, [x0]
        0xc85f_fc00, // ldaxr x0, [x0]
        0x5800_0000, // ldr x0, a literal
        0x8b00_0000, // add x0, x0, x0
        0x9b00_7c00, // mul x0, x0, x0
        0xd503_201f, // nop
        0x9400_0000, // bl
        0xd53b_d040, // mrs x0, tpidr_el0
        0x9100_0000, // add x0, x0, #0
        0x9000_0000, // adrp x0
    }) |w| try t.expect(!isVectorWord(w));
}
