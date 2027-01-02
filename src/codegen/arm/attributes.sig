//! `.ARM.attributes` of the objects this compiler writes for 32-bit ARM.

const std = @import("std");
const assembler = @import("../assembler.sig");

/// Whether an object gets the section. The writer is zpm's.
pub const have = assembler.have;

pub const Buffer = [256]u8;

/// The contents of the section, in `buf`.
pub fn contents(target: *const std.Target, buf: *Buffer) []const u8 {
    if (!have) return "";
    const lib = assembler.lib.arm_attributes;
    const cpu = &target.cpu;
    const m = cpu.has(.arm, .mclass);
    const v8 = cpu.has(.arm, .v8) or cpu.has(.arm, .v8m);

    var v: lib.Values = .{};
    v.attribute(67, null, "2.09") catch unreachable;
    const arch: lib.Arch = if (m)
        (if (cpu.has(.arm, .v8_1m_main)) .v8_1_m_main else if (cpu.has(.arm, .v8m_main)) .v8_m_main else if (cpu.has(.arm, .v8m)) .v8_m_base else if (cpu.has(.arm, .v7) and cpu.has(.arm, .dsp)) .v7e_m else if (cpu.has(.arm, .v7)) .v7 else .v6_m)
    else if (cpu.has(.arm, .v8)) (if (cpu.has(.arm, .rclass)) .v8_r else .v8_a) else if (cpu.has(.arm, .v7)) .v7 else if (cpu.has(.arm, .v6t2)) .v6t2 else if (cpu.has(.arm, .v6k)) .v6k else .v6;
    const profile: u8 = if (m) 'M' else if (cpu.has(.arm, .rclass)) 'R' else if (cpu.has(.arm, .v7) or v8) 'A' else 0;
    v.arch(arch, profile, @intFromBool(!m), if (cpu.has(.arm, .v8m)) 3 else if (cpu.has(.arm, .thumb2) or cpu.has(.arm, .v7)) 2 else 1);

    // The float unit.
    const single = cpu.hasAny(.arm, &.{ .vfp2sp, .vfp3d16sp, .vfp4d16sp, .fp_armv8d16sp });
    const wide = cpu.has(.arm, .d32);
    if (single) {
        v.put(.FP_arch, if (cpu.has(.arm, .fp_armv8d16sp)) @as(u32, if (wide) 7 else 8) else if (cpu.has(.arm, .vfp4d16sp)) @as(u32, if (wide) 5 else 6) else if (cpu.has(.arm, .vfp3d16sp)) @as(u32, if (wide) 3 else 4) else 2);
        if (!cpu.has(.arm, .fp64)) v.put(.ABI_HardFP_use, 1);
        if (cpu.has(.arm, .neon)) v.put(.Advanced_SIMD_arch, if (cpu.has(.arm, .fp_armv8d16sp)) 3 else if (cpu.has(.arm, .vfp4d16sp)) 2 else 1);
        if (target.abi.float() != .soft) v.put(.ABI_VFP_args, 1);
    }
    if (!m and cpu.has(.arm, .hwdiv_arm) and !v8) v.put(.DIV_use, 2);
    if (!cpu.has(.arm, .no_unaligned_access)) v.put(.CPU_unaligned_access, 1);

    // How programs of this compiler are.
    v.put(.ABI_PCS_wchar_t, 4);
    // Subnormal numbers, infinities and NaN count.
    v.put(.ABI_FP_denormal, 1);
    v.put(.ABI_FP_exceptions, 1);
    v.put(.ABI_FP_number_model, 3);
    v.put(.ABI_align_needed, 1);
    v.put(.ABI_align_preserved, 1);
    // An enum is as large as an int.
    v.put(.ABI_enum_size, 2);
    return v.writeIn(buf, cpu.arch.endian()) catch unreachable;
}
