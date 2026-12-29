//! Code for SPARC V9, and for V8 and V9 with addresses of 32 bits. All of it goes through the optimizer (sparc64/opt.sig): a compiler built without
//! it leaves this processor to LLVM.

const std = @import("std");
const Air = @import("../Air.sig");
const InternPool = @import("../InternPool.sig");
const Zcu = @import("../Zcu.sig");
const codegen = @import("../codegen.sig");
const link = @import("../link.sig");
pub const Mir = @import("sparc64/Mir.sig");

pub fn optimizes(target: *const std.Target) bool {
    return Zcu.have_optimizer and target.cpu.arch.isSparc();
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
    if (Zcu.have_optimizer) return @import("sparc64/opt.sig").generate(lf, pt, func_index, air, liveness);
    return pt.zcu.codegenFail(pt.zcu.funcInfo(func_index).owner_nav, "this compiler was built without the optimizer, which sparc64 needs", .{});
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
    if (Zcu.have_optimizer) return @import("sparc64/opt.sig").generateLazy(lf, pt, lazy_sym, atom_index, w, debug_output);
    return pt.zcu.codegenFailType(lazy_sym.ty, "this compiler was built without the optimizer, which sparc64 needs", .{});
}
