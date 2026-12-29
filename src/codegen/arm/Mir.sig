//! A function for 32-bit ARM: its bytes, and the places in them that depend on symbols.

const std = @import("std");
const link = @import("../../link.sig");
const InternPool = @import("../../InternPool.sig");
const Type = @import("../../Type.sig");
const Zcu = @import("../../Zcu.sig");

const Mir = @This();

code: []const u8,
refs: []const Ref,
/// The other instruction set.
thumb: bool,

/// What the linker writes. S: the target, A: the addend, P: the place.
pub const Ref = struct {
    at: u32,
    kind: Kind,
    addend: i32 = 0,
    target: Target,
};
pub const Kind = enum(u8) {
    /// S + A in four bytes.
    abs,
    /// S + A - P in four bytes.
    rel,
    /// A `bl`, which may become a `blx`. A is less by what the processor adds to P.
    call,
    /// The same for a jump.
    jump,
    /// The lower half of S + A in a `movw`, and the upper one in a `movt`.
    movw,
    movt,
    /// The same of S + A - P.
    movw_pc,
    movt_pc,
    /// The place of the symbol's address in the linker's table + A - P, in four bytes.
    table,
    /// S + A - the thread pointer, in four bytes.
    tls,
    /// The place of that distance in the linker's table + A - P, in four bytes.
    tls_table,
    /// The same for the pair of module and distance that `__tls_get_addr` takes.
    tls_pair,
};
pub const Target = union(enum) {
    nav: InternPool.Nav.Index,
    uav: InternPool.Key.Ptr.BaseAddr.Uav,
    lazy: link.File.LazySymbol,
    /// A symbol by its name. The memory is this `Mir`'s.
    name: []const u8,
};

pub fn deinit(mir: *Mir, gpa: std.mem.Allocator) void {
    free(gpa, mir.refs);
    gpa.free(mir.refs);
    gpa.free(mir.code);
    mir.* = undefined;
}
/// The names of `refs`.
pub fn free(gpa: std.mem.Allocator, refs: []const Ref) void {
    for (refs) |r| switch (r.target) {
        .name => |x| gpa.free(x),
        else => {},
    };
}

pub fn emit(
    mir: *const Mir,
    lf: *link.File,
    pt: Zcu.PerThread,
    func_index: InternPool.Index,
    atom_id: link.File.AtomId,
    w: *std.Io.Writer,
    debug_output: link.File.DebugInfoOutput,
) link.EmitError!void {
    // There are no tables for debuggers yet.
    _ = debug_output;
    const zcu = pt.zcu;
    const nav = zcu.funcInfo(func_index).owner_nav;
    return mir.put(lf, pt, atom_id, w) catch |err| switch (err) {
        error.OutOfMemory, error.AlreadyReported, error.Canceled, error.WriteFailed => |e| return e,
        error.Unsupported => return zcu.codegenFail(nav, "32-bit ARM cannot be linked as {t} yet", .{lf.tag}),
    };
}

/// Writes the code and gives the linker its relocations.
pub fn put(
    mir: *const Mir,
    lf: *link.File,
    pt: Zcu.PerThread,
    atom_id: link.File.AtomId,
    w: *std.Io.Writer,
) (link.EmitError || error{Unsupported})!void {
    const start: u32 = @intCast(w.end);
    const elf = lf.cast(.elf2) orelse return error.Unsupported;
    try w.writeAll(mir.code);
    for (mir.refs) |r| {
        const symbol: link.File.SymbolId = switch (r.target) {
            .nav => |x| try lf.navSymbol(x),
            .uav => |x| try lf.uavSymbol(pt, x.val, Type.fromInterned(x.orig_ty).ptrAlignment(pt.zcu)),
            .lazy => |x| try elf.lazySymbol(x),
            .name => |x| try elf.externSymbol(.{ .name = x, .lib_name = null, .type = if (r.kind == .call or r.kind == .jump) .FUNC else .NOTYPE }),
        };
        try elf.addAtomReloc(atom_id, start + r.at, symbol, r.addend, .{ .ARM = switch (r.kind) {
            .abs => .ABS32,
            .rel => .REL32,
            .call => if (mir.thumb) .THM_CALL else .CALL,
            .jump => if (mir.thumb) .THM_JUMP24 else .JUMP24,
            .movw => if (mir.thumb) .THM_MOVW_ABS_NC else .MOVW_ABS_NC,
            .movt => if (mir.thumb) .THM_MOVT_ABS else .MOVT_ABS,
            .movw_pc => if (mir.thumb) .THM_MOVW_PREL_NC else .MOVW_PREL_NC,
            .movt_pc => if (mir.thumb) .THM_MOVT_PREL else .MOVT_PREL,
            .table => .GOT_PREL,
            .tls => .TLS_LE32,
            .tls_table => .TLS_IE32,
            .tls_pair => .TLS_GD32,
        } });
    }
}
