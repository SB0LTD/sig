//! A function for 32-bit ARM: its bytes, and the places in them that depend on symbols.

const std = @import("std");
const link = @import("../../link.sig");
const InternPool = @import("../../InternPool.sig");
const Type = @import("../../Type.sig");
const Zcu = @import("../../Zcu.sig");
const debug_lines = @import("../debug_lines.sig");
const debug_vars = @import("../debug_vars.sig");
const Dwarf2 = link.File.Dwarf2;

const Mir = @This();

code: []const u8,
refs: []const Ref,
/// Words in the code that are data, besides those of `refs`. They are in the target's order already;
/// instructions always have the least significant byte first here.
data: []const Range = &.{},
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
pub const Line = debug_lines.Line;
pub const Range = struct {
    at: u32,
    len: u32,

    fn lessThan(_: void, a: Range, b: Range) bool {
        return a.at < b.at;
    }
};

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

    /// Four bytes that the processor does not run.
    fn isData(k: Kind) bool {
        return switch (k) {
            .abs, .rel, .table, .tls, .tls_table, .tls_pair => true,
            .call, .jump, .movw, .movt, .movw_pc, .movt_pc => false,
        };
    }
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
    gpa.free(mir.data);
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
            try debug_lines.describe(mir.lines, d, func_index, 1, mir.code.len, null);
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

/// Objects have instructions in the order of data. Their symbols say where those are.
fn putTurned(mir: *const Mir, elf: *link.File.Elf2, atom_id: link.File.AtomId, start: u32, w: *std.Io.Writer) (error{OutOfMemory} || std.Io.Writer.Error)!void {
    const gpa = elf.base.comp.gpa;
    var words: std.ArrayList(Range) = .empty;
    defer words.deinit(gpa);
    try words.appendSlice(gpa, mir.data);
    for (mir.refs) |r| if (r.kind.isData()) try words.append(gpa, .{ .at = r.at, .len = 4 });
    std.mem.sort(Range, words.items, {}, Range.lessThan);

    elf.clearArmMarks(atom_id);
    const unit: usize = if (mir.thumb) 2 else 4;
    var at: u32 = 0;
    var in_data = false;
    for (0..words.items.len + 1) |k| {
        const end: u32 = @intCast(mir.code.len);
        const next: Range = if (k < words.items.len) words.items[k] else .{ .at = end, .len = 0 };
        if (at < next.at) {
            try elf.addArmMark(atom_id, start + at, if (mir.thumb) .thumb else .arm);
            in_data = false;
            while (at < next.at) : (at += @intCast(unit)) {
                var x: [4]u8 = undefined;
                @memcpy(x[0..unit], mir.code[at..][0..unit]);
                std.mem.reverse(u8, x[0..unit]);
                try w.writeAll(x[0..unit]);
            }
        }
        // A relocation may be in a word that is known as data already.
        const stop = @max(at, next.at + next.len);
        if (stop == at) continue;
        if (!in_data) try elf.addArmMark(atom_id, start + at, .data);
        in_data = true;
        try w.writeAll(mir.code[at..stop]);
        at = stop;
    }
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
    if (elf.isBigArmObject()) try mir.putTurned(elf, atom_id, start, w) else try w.writeAll(mir.code);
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
