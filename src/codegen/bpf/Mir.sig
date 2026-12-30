//! A function's instructions, 8 bytes each, and where the linker has to complete them.

const Mir = @This();

const std = @import("std");
const InternPool = @import("../../InternPool.sig");
const Type = @import("../../Type.sig");
const Zcu = @import("../../Zcu.sig");
const link = @import("../../link.sig");
const debug_vars = @import("../debug_vars.sig");

code: []const u64,
relocs: []const Reloc,
/// For debuggers, by `at`, without what the source does not say.
lines: []const Line = &.{},
vars: debug_vars.Vars = .{},

/// The instructions from here on come from there. Lines are relative to the function's declaration.
pub const Line = struct { at: u32, line: u32, column: u32 };
pub const Reloc = struct {
    /// The instruction.
    at: u32,
    kind: Kind,
    target: Target,
    addend: i64 = 0,

    pub const Kind = enum {
        /// Two words that load an address.
        lddw,
        /// A call of a function of this program.
        call,
    };
    pub const Target = union(enum) {
        nav: InternPool.Nav.Index,
        uav: InternPool.Key.Ptr.BaseAddr.Uav,
        lazy: link.File.LazySymbol,
        /// Owned.
        name: [:0]const u8,
    };
};

const call_word: u64 = 0x85 | (1 << 12);
const exit_word: u64 = 0x95;

pub fn deinit(mir: *Mir, gpa: std.mem.Allocator) void {
    for (mir.relocs) |r| if (r.target == .name) gpa.free(r.target.name);
    gpa.free(mir.relocs);
    gpa.free(mir.code);
    gpa.free(mir.lines);
    mir.vars.deinit(gpa);
    mir.* = undefined;
}

/// Instead of a function that cannot be translated: a call of one that is nowhere.
pub fn refused(gpa: std.mem.Allocator, fqn: []const u8, why: []const u8) std.mem.Allocator.Error!Mir {
    const code = try gpa.dupe(u64, &.{ call_word, exit_word });
    errdefer gpa.free(code);
    const name = try std.fmt.allocPrintSentinel(gpa, "{s} (not supported for BPF without LLVM: {s})", .{ fqn, why }, 0);
    errdefer gpa.free(name);
    // Behind an '@' the linker looks for a version.
    std.mem.replaceScalar(u8, name, '@', '_');
    return .{ .code = code, .relocs = try gpa.dupe(Reloc, &.{.{ .at = 0, .kind = .call, .target = .{ .name = name } }}) };
}

pub fn emit(
    mir: Mir,
    lf: *link.File,
    pt: Zcu.PerThread,
    func_index: InternPool.Index,
    atom: link.File.AtomId,
    w: *std.Io.Writer,
    debug_output: link.File.DebugInfoOutput,
) link.EmitError!void {
    const zcu = pt.zcu;
    const elf = lf.cast(.elf2) orelse
        return zcu.codegenFail(zcu.funcInfo(func_index).owner_nav, "BPF without LLVM needs the new ELF linker", .{});
    const start = w.end;
    for (mir.code) |x| try w.writeInt(u64, x, .little);
    for (mir.relocs) |r| {
        const sym = switch (r.target) {
            .nav => |x| try lf.navSymbol(x),
            .uav => |x| try lf.uavSymbol(pt, x.val, Type.fromInterned(x.orig_ty).ptrAlignment(zcu)),
            .lazy => |x| try elf.lazySymbol(x),
            .name => |x| try elf.externSymbol(.{ .name = x, .lib_name = null, .type = .FUNC }),
        };
        try elf.addAtomReloc(atom, start + 8 * @as(u64, r.at), sym, r.addend, .{ .BPF = switch (r.kind) {
            .lddw => .@"64_64",
            .call => link.File.Elf2.sbf_call,
        } });
    }
    const func = zcu.funcInfo(func_index);
    switch (debug_output) {
        // The machine itself keeps where a function was called and the registers: the frame has
        // nothing to say about them.
        .dwarf2 => |d| {
            try mir.vars.describe(d, zcu.typeToFunc(.fromInterned(func.ty)).?.is_var_args);
            try mir.positions(d, func.lbrace_line, func.lbrace_column);
        },
        .eh_frame, .dwarf, .code_view, .none => {},
    }
}

/// The line table. It begins at the function's opening brace.
fn positions(mir: *const Mir, d: *link.File.Dwarf2.WipFunc.Debug, first_line: u32, first_column: u32) link.Error!void {
    var line = first_line;
    var column = first_column;
    var at: u32 = 0;
    for (mir.lines, 0..) |x, k| {
        // What the prologue does has no place of its own.
        if (k == 0) try d.setPrologueEnd();
        if (x.column != column) try d.setColumn(x.column);
        try d.advanceLineAndPc(@as(i33, x.line) - line, 8 * (x.at - at), false);
        line = x.line;
        column = x.column;
        at = x.at;
    }
    try d.advanceLineAndPc(0, 8 * (mir.code.len - at), true);
}
