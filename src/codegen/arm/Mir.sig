//! A function for 32-bit ARM: its bytes, and the places in them that depend on symbols.

const std = @import("std");
const link = @import("../../link.sig");
const InternPool = @import("../../InternPool.sig");
const Type = @import("../../Type.sig");
const Zcu = @import("../../Zcu.sig");
const debug_vars = @import("../debug_vars.sig");
const Dwarf2 = link.File.Dwarf2;

const Mir = @This();

code: []const u8,
refs: []const Ref,
/// The other instruction set.
thumb: bool,
/// What follows is for debuggers; exceptions and unwinding have tables of their own there.
///
/// By `at`, without what the source does not say.
lines: []const Line = &.{},
/// How the frame is undone, by places in the code.
frame: []const Unwind = &.{},
/// Whether `frame` says that, if only that there is none.
framed: bool = false,
vars: debug_vars.Vars = .{},

/// Without the optimizer's module nothing is ever put there.
const Unwind = if (Zcu.have_optimizer) @import("sig_opt").arm32.Unwind else noreturn;
/// The code from here on comes from there. Lines are relative to the function's declaration.
pub const Line = struct { at: u32, line: u32, column: u32 };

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
    gpa.free(mir.lines);
    gpa.free(mir.frame);
    mir.vars.deinit(gpa);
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
    const zcu = pt.zcu;
    const func = zcu.funcInfo(func_index);
    mir.put(lf, pt, atom_id, w) catch |err| switch (err) {
        error.OutOfMemory, error.AlreadyReported, error.Canceled, error.WriteFailed => |e| return e,
        error.Unsupported => return zcu.codegenFail(func.owner_nav, "32-bit ARM cannot be linked as {t} yet", .{lf.tag}),
    };
    switch (debug_output) {
        .dwarf2 => |d| {
            try mir.unwinding(&d.wip_func);
            try mir.vars.describe(d, zcu.typeToFunc(.fromInterned(func.ty)).?.is_var_args);
            try mir.positions(d, func.lbrace_line, func.lbrace_column);
        },
        // The linker does not ask for `eh_frame` on this processor, nor for the older tables.
        .eh_frame, .dwarf, .code_view, .none => {},
    }
}

/// How a caller's registers are found from any place in the code.
fn unwinding(mir: *const Mir, d: *Dwarf2.WipFunc) link.Error!void {
    if (!Zcu.have_optimizer) return;
    if (!mir.framed) return d.genCfa(0, .{ .undefined = Dwarf2.arm.lr });
    // The table's writer does not go back to the old state itself.
    const Cfa = struct { reg: u8 = Dwarf2.arm.sp, off: i64 = 0 };
    var now: Cfa = .{};
    var before = now;
    for (mir.frame) |x| {
        // Behind the last return there is nothing to say.
        if (x.at >= mir.code.len) break;
        switch (x.op) {
            .cfa => |r| {
                now = .{ .reg = r.reg, .off = r.off };
                try d.genCfa(x.at, .{ .def_cfa = .{ .reg = now.reg, .off = now.off } });
            },
            .saved => |r| try d.genCfa(x.at, .{ .offset = .{ .reg = r.reg, .off = r.off } }),
            .restored => |g| try d.genCfa(x.at, .{ .restore = g }),
            .remember => {
                before = now;
                try d.genCfa(x.at, .remember_state);
            },
            .recall => {
                now = before;
                try d.genCfa(x.at, .restore_state);
                try d.genCfa(x.at, .{ .def_cfa = .{ .reg = now.reg, .off = now.off } });
            },
        }
    }
}

/// The line table. It begins at the function's opening brace.
fn positions(mir: *const Mir, d: *Dwarf2.WipFunc.Debug, first_line: u32, first_column: u32) link.Error!void {
    var line = first_line;
    var column = first_column;
    var at: u32 = 0;
    for (mir.lines, 0..) |x, k| {
        // What the prologue does has no place of its own.
        if (k == 0) try d.setPrologueEnd();
        if (x.column != column) try d.setColumn(x.column);
        try d.advanceLineAndPc(@as(i33, x.line) - line, x.at - at, false);
        line = x.line;
        column = x.column;
        at = x.at;
    }
    try d.advanceLineAndPc(0, mir.code.len - at, true);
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
