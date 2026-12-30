//! Finished machine code of a function for PowerPC, and what the linker has to know about it.

const std = @import("std");
const link = @import("../../link.sig");
const InternPool = @import("../../InternPool.sig");
const Type = @import("../../Type.sig");
const Zcu = @import("../../Zcu.sig");
const Dwarf2 = link.File.Dwarf2;
const debug_vars = @import("../debug_vars.sig");

const Mir = @This();

bytes: []const u8,
/// By `at`.
relocs: []const Reloc,
lines: []const Line,
/// How the frame is undone, by places in the code.
frame: []const Unwind,
/// Of `Target.name`.
names: []const u8,
/// Nobody knows its frame: callers end there.
naked: bool,
/// For debuggers.
vars: debug_vars.Vars = .{},
/// It begins with the two instructions that find the table of contents from r12. Who has the same
/// table calls it behind them.
toc: bool,

/// Without the optimizer's module nothing is ever put there.
const Unwind = if (Zcu.have_optimizer) @import("sig_opt").ppc64.Unwind else noreturn;

/// `kind`: `std.elf.R_PPC64` or, for 32 bits, `std.elf.R_PPC`.
pub const Reloc = struct { at: u32, kind: u32, target: Target, off: i64 = 0 };
pub const Name = struct { at: u32, len: u32, weak: bool = false, hidden: bool = false };
pub const Target = union(enum) {
    nav: InternPool.Nav.Index,
    uav: InternPool.Key.Ptr.BaseAddr.Uav,
    lazy: link.File.LazySymbol,
    name: Name,
};
/// The code from here on comes from there. Lines are relative to the function's declaration.
pub const Line = struct { at: u32, line: u32, column: u32 };

pub fn deinit(mir: *Mir, gpa: std.mem.Allocator) void {
    gpa.free(mir.bytes);
    gpa.free(mir.relocs);
    gpa.free(mir.lines);
    gpa.free(mir.frame);
    gpa.free(mir.names);
    mir.vars.deinit(gpa);
    mir.* = undefined;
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
    const func = pt.zcu.funcInfo(func_index);
    try mir.put(lf, pt, atom_id, w);
    switch (debug_output) {
        .eh_frame => |d| try mir.unwinding(d),
        .dwarf2 => |d| {
            try mir.unwinding(&d.wip_func);
            try mir.vars.describe(d, pt.zcu.typeToFunc(.fromInterned(func.ty)).?.is_var_args);
            try mir.positions(d, func.lbrace_line, func.lbrace_column);
        },
        // No linker for this processor asks for the older tables.
        .dwarf, .code_view, .none => {},
    }
}

/// Writes the code of `atom_id` and tells the linker where its addresses go.
pub fn put(mir: *const Mir, lf: *link.File, pt: Zcu.PerThread, atom_id: link.File.AtomId, w: *std.Io.Writer) link.EmitError!void {
    const out = lf.cast(.elf2).?;
    const long = pt.zcu.getTarget().ptrBitWidth() == 64;
    const start = w.end;
    try w.writeAll(mir.bytes);
    // Before the calls of the function itself find its address.
    if (long) out.setPpcLocalEntry(atom_id, mir.toc);
    for (mir.relocs) |r| {
        const sym: link.File.SymbolId = switch (r.target) {
            .nav => |x| try lf.navSymbol(x),
            .uav => |x| try lf.uavSymbol(pt, x.val, Type.fromInterned(x.orig_ty).ptrAlignment(pt.zcu)),
            .lazy => |x| try out.lazySymbol(x),
            .name => |x| try out.externSymbol(.{
                .name = mir.names[x.at..][0..x.len],
                .lib_name = null,
                // REL24 has the same number for both.
                .type = if (r.kind == @backingInt(std.elf.R_PPC64.REL24)) .FUNC else .NOTYPE,
                .linkage = if (x.weak) .weak else .strong,
                .visibility = if (x.hidden) .hidden else .default,
            }),
        };
        try out.addAtomReloc(atom_id, start + r.at, sym, r.off, if (long) .{ .PPC64 = @fromBackingInt(r.kind) } else .{ .PPC = @fromBackingInt(r.kind) });
    }
}

/// How a caller's registers are found from any place in the code.
fn unwinding(mir: *const Mir, d: *Dwarf2.WipFunc) link.Error!void {
    if (!Zcu.have_optimizer) return;
    if (mir.naked) return d.genCfa(0, .{ .undefined = Dwarf2.powerpc.lr });
    // The table's writer does not go back to the old state itself.
    const Cfa = struct { reg: u8 = Dwarf2.powerpc.r1, off: i64 = 0 };
    var now: Cfa = .{};
    var before = now;
    for (mir.frame) |x| {
        // Behind the last return there is nothing to say.
        if (x.at >= mir.bytes.len) break;
        switch (x.op) {
            .cfa => |r| {
                now = .{ .reg = r.reg, .off = r.off };
                try d.genCfa(x.at, .{ .def_cfa = .{ .reg = now.reg, .off = now.off } });
            },
            .saved => |r| try d.genCfa(x.at, .{ .offset = .{ .reg = number(r.reg), .off = r.off } }),
            .restored => |g| try d.genCfa(x.at, .{ .restore = number(g) }),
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
/// The registers' numbers in the tables are those of zpm but for the link register.
fn number(g: u8) u8 {
    return if (g == @import("sig_opt").ppc64.lr) Dwarf2.powerpc.lr else g;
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
    try d.advanceLineAndPc(0, mir.bytes.len - at, true);
}
