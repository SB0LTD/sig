//! C, C++ and Objective-C where only general registers may be used (../codegen/general_only.sig). If
//! that is so in the whole program, a float is the integer of its bits, in registers too, and
//! compiler_rt computes with it. If only the options of one file say it, the libraries still have
//! their floats in the other registers: then code with floats is an error (driver.sig, `checkGeneral`).

const std = @import("std");
const opt = @import("sig_opt");
const Loc = opt.ir.Loc;
const Lower = @import("Lower.sig");
const Module = @import("Module.sig");
const general_only = @import("../codegen/general_only.sig");
const cfront = @import("cfront.sig");
const Error = Module.Error;

/// The registers of the processor and the options of the file, when both are known.
pub fn set(job: *cfront.Job, x: *cfront.Flags) error{OutOfMemory}!void {
    const arch = x.cpu.arch;
    if (general_only.needed(job.target)) {
        x.o.soft = true;
        x.o.general_only = true;
    }
    if (!x.o.general_only) return;
    // Two operations in one step are instructions of these registers.
    x.o.contract = .none;
    if (arch == .x86_64 or arch == .x86) {
        for (arch.allFeaturesList()) |f| {
            if (general_only.isVector(@fromBackingInt(@intCast(f.index)))) x.cpu.features.removeFeature(f.index);
        }
        try x.text.appendSlice(job.arena, "#undef __MMX__\n#undef __SSE__\n#undef __SSE2__\n#undef __SSE_MATH__\n#undef __SSE2_MATH__\n");
    } else if (arch == .aarch64) {
        for ([_]std.Target.aarch64.Feature{
            .aes, .sha2, .sha3, .sm4, .dotprod, .rdm, .i8mm, .fullfp16, .fp16fml, .complxnum, .jsconv, .fptoint, .neon, .fp_armv8,
        }) |f| x.cpu.features.removeFeature(@intCast(@backingInt(f)));
        try x.text.appendSlice(job.arena, "#undef __ARM_NEON\n#undef __ARM_FP\n#undef __ARM_NEON_FP\n#undef __ARM_FEATURE_FMA\n");
    }
}

const Library = struct {
    m: *Module,

    pub fn symbol(x: Library, lib: opt.softfloat.Lib) Error!u32 {
        return x.m.library(lib.name());
    }
};

/// Turns the floats of a function into integers. After the passes of the optimizer, before anything
/// of the processor.
pub fn run(l: *Lower) Error!void {
    const m = l.m;
    const f = l.f;
    if (!m.o.soft) return;
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != opt.ir.none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            if (i.op == .nop or (!i.ty.isVec() and !i.from.isVec())) continue;
            m.why = "a value for a vector register, and the target allows only general ones";
            return error.Unsupported;
        }
    }
    const conv: opt.softfloat.Conv = switch (m.arch) {
        .x86_64 => if (m.abi == .win64) .{
            .args = .{ Loc.gp(1), Loc.gp(2), Loc.gp(8) },
            .ret = Loc.gp(0),
            .gp_clobber = 0x0f07,
        } else .{
            .args = .{ Loc.gp(7), Loc.gp(6), Loc.gp(2) },
            .ret = Loc.gp(0),
            .gp_clobber = 0x0fc7,
        },
        .aarch64 => .{
            .args = .{ Loc.gp(0), Loc.gp(1), Loc.gp(2) },
            .ret = Loc.gp(0),
            .gp_clobber = 0x4007_ffff,
        },
        .x86 => .{
            .args = @splat(opt.ir.none),
            .ret = Loc.gp(0),
            .gp_clobber = 7,
            .stack = true,
        },
        else => return error.Unsupported,
    };
    opt.softfloat.run(f, conv, Library{ .m = m }) catch |e| {
        if (e == error.Unsupported) m.why = "an operation on floats that the library has no function for";
        return e;
    };
}
/// Whether the code generator may keep to the general registers, and has to: also in a function
/// without floats of a program that wants to see where the others are used (-mno-implicit-float).
pub fn isGeneral(l: *const Lower) bool {
    return (l.m.o.general_only or !l.m.o.implicit_float) and !opt.softfloat.hasFloats(l.f);
}
