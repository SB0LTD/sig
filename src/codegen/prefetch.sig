//! `@prefetch` for the processors whose instruction Sema writes as inline assembly.

const std = @import("std");

/// The instructions, for `@prefetch` and for C and C++.
pub const lib = if (@import("../Zcu.sig").have_optimizer) @import("sig_opt").prefetch else struct {
    pub const How = u4;
};

/// Whether the processor has the instruction of `lib.text`.
pub fn hasText(cpu: *const std.Target.Cpu) bool {
    return switch (cpu.arch) {
        .arm, .armeb => cpu.has(.arm, .v5te),
        .thumb, .thumbeb => cpu.hasAny(.arm, &.{ .thumb2, .v7 }),
        .x86 => cpu.has(.x86, .sse),
        .mips, .mipsel => cpu.hasAny(.mips, &.{ .mips32, .mips4 }),
        .mips64, .mips64el => cpu.hasAny(.mips, &.{ .mips4, .mips64, .mips32 }),
        .mipsr6, .mipsr6el, .mips64r6, .mips64r6el => true,
        // Of the hints that change x0: processors that do not know it do nothing.
        .riscv32, .riscv32be, .riscv64, .riscv64be => true,
        .powerpc, .powerpcle, .powerpc64, .powerpc64le, .s390x, .sparc64, .loongarch64 => true,
        .sparc => cpu.has(.sparc, .v9),
        else => false,
    };
}
