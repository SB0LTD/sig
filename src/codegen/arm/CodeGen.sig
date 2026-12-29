//! 32-bit ARM. The code comes from zpm's optimizer (opt.sig); a compiler built without it, and a
//! function it cannot translate, give a compile error.

const std = @import("std");
const Air = @import("../../Air.sig");
const Zcu = @import("../../Zcu.sig");
const InternPool = @import("../../InternPool.sig");
const Type = @import("../../Type.sig");
const link = @import("../../link.sig");
const codegen = @import("../../codegen.sig");
const Mir = @import("Mir.sig");

pub fn legalizeFeatures(_: *const std.Target) *const Air.Legalize.Features {
    return if (comptime Zcu.have_optimizer) &@import("../opt.sig").legalize else &Air.Legalize.all_features;
}

pub fn generate(
    bin_file: *link.File,
    pt: Zcu.PerThread,
    func_index: InternPool.Index,
    air: *const Air,
    liveness: *const ?Air.Liveness,
) codegen.Error!Mir {
    _ = bin_file;
    const zcu = pt.zcu;
    const nav = zcu.funcInfo(func_index).owner_nav;
    if (comptime !Zcu.have_optimizer) {
        return zcu.codegenFail(nav, "this compiler was built without zpm's optimizer, which 32-bit ARM needs when LLVM is not used", .{});
    } else {
        if (try @import("opt.sig").generate(pt, func_index, air, liveness.*.?)) |mir| return mir;
        return zcu.codegenFail(nav, "32-bit ARM without LLVM: '{f}' cannot be translated: {s}", .{
            zcu.intern_pool.getNav(nav).fqn.fmt(&zcu.intern_pool), @import("../opt.sig").why,
        });
    }
}

pub fn generateLazy(
    lf: *link.File,
    pt: Zcu.PerThread,
    lazy_sym: link.File.LazySymbol,
    atom_id: link.File.AtomId,
    w: *std.Io.Writer,
    debug_output: link.File.DebugInfoOutput,
) link.EmitError!void {
    _ = debug_output;
    const zcu = pt.zcu;
    if (comptime !Zcu.have_optimizer) {
        return zcu.codegenFailType(lazy_sym.ty, "this compiler was built without zpm's optimizer, which 32-bit ARM needs when LLVM is not used", .{});
    } else return @import("opt.sig").emitLazy(lf, pt, lazy_sym, atom_id, w) catch |e| switch (e) {
        error.Unsupported => return zcu.codegenFailType(lazy_sym.ty, "32-bit ARM without LLVM: no names for '{f}'", .{Type.fromInterned(lazy_sym.ty).fmt(zcu)}),
        else => |x| return x,
    };
}
