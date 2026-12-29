//! Code for PowerPC, 64 and 32 bits. All of it goes through the optimizer (powerpc/opt.sig): a compiler built without
//! it leaves these processors to LLVM.

const std = @import("std");
const Air = @import("../Air.sig");
const InternPool = @import("../InternPool.sig");
const Zcu = @import("../Zcu.sig");
const codegen = @import("../codegen.sig");
const link = @import("../link.sig");
pub const Mir = @import("powerpc/Mir.sig");

pub fn optimizes(target: *const std.Target) bool {
    return Zcu.have_optimizer and switch (target.cpu.arch) {
        .powerpc64, .powerpc64le, .powerpc, .powerpcle => true,
        else => false,
    };
}

pub fn legalizeFeatures(_: *const std.Target) ?*const Air.Legalize.Features {
    return if (Zcu.have_optimizer) &@import("opt.sig").legalize else null;
}

pub fn generate(
    lf: *link.File,
    pt: Zcu.PerThread,
    func_index: InternPool.Index,
    air: *const Air,
    liveness: *const ?Air.Liveness,
) codegen.Error!Mir {
    if (Zcu.have_optimizer) return @import("powerpc/opt.sig").generate(lf, pt, func_index, air, liveness);
    return pt.zcu.codegenFail(pt.zcu.funcInfo(func_index).owner_nav, "this compiler was built without the optimizer, which PowerPC needs", .{});
}

/// Code made from a type.
pub fn generateLazy(
    lf: *link.File,
    pt: Zcu.PerThread,
    lazy_sym: link.File.LazySymbol,
    atom_index: link.File.AtomId,
    w: *std.Io.Writer,
    debug_output: link.File.DebugInfoOutput,
) link.EmitError!void {
    if (Zcu.have_optimizer) return @import("powerpc/opt.sig").generateLazy(lf, pt, lazy_sym, atom_index, w, debug_output);
    return pt.zcu.codegenFailType(lazy_sym.ty, "this compiler was built without the optimizer, which PowerPC needs", .{});
}
