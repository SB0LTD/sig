//! A function's instructions, 8 bytes each, and where the linker has to complete them.
//! They are numbers as a little-endian processor reads them; `emit` turns them around for the
//! other one.

const Mir = @This();

const std = @import("std");
const InternPool = @import("../../InternPool.sig");
const Type = @import("../../Type.sig");
const Zcu = @import("../../Zcu.sig");
const link = @import("../../link.sig");
const debug_lines = @import("../debug_lines.sig");
const debug_vars = @import("../debug_vars.sig");

code: []const u64,
relocs: []const Reloc,
/// For debuggers, by `at`, without what the source does not say.
lines: []const Line = &.{},
vars: debug_vars.Vars = .{},

pub const Line = debug_lines.Line;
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
    const big = zcu.comp.getTarget().cpu.arch.endian() == .big;
    for (mir.code) |x| if (big) try w.writeAll(&bigEndian(x)) else try w.writeInt(u64, x, .little);
    const kernel = link.bpf_kernel.writes(lf.comp);
    for (mir.relocs) |r| {
        const sym = switch (r.target) {
            .nav => |x| try lf.navSymbol(x),
            .uav => |x| try lf.uavSymbol(pt, x.val, Type.fromInterned(x.orig_ty).ptrAlignment(zcu)),
            .lazy => |x| try elf.lazySymbol(x),
            .name => |x| try elf.externSymbol(.{ .name = x, .lib_name = null, .type = .FUNC }),
        };
        try elf.addAtomReloc(atom, start + 8 * @as(u64, r.at), sym, r.addend, .{ .BPF = switch (r.kind) {
            .lddw => .@"64_64",
            .call => .@"64_32",
        } });
        if (kernel and r.target == .nav and zcu.intern_pool.getNav(r.target.nav).getExtern(&zcu.intern_pool) != null)
            try elf.bpf.declare(zcu.gpa, sym, r.target.nav);
    }
    const func = zcu.funcInfo(func_index);
    if (kernel and mir.lines.len != 0) {
        try elf.bpf.describe(zcu.gpa, func.owner_nav, try own(zcu.gpa, mir.lines));
    }
    switch (debug_output) {
        // The machine itself keeps where a function was called and the registers: the frame has
        // nothing to say about them.
        .dwarf2 => |d| {
            try mir.vars.describe(d, zcu.typeToFunc(.fromInterned(func.ty)).?.is_var_args);
            try debug_lines.describe(mir.lines, d, func_index, 8, mir.code.len, null);
        },
        .eh_frame, .dwarf, .code_view, .none => {},
    }
}

/// The function's own lines, also for what was copied into it: there the line of the call.
fn own(gpa: std.mem.Allocator, lines: []const debug_lines.Line) std.mem.Allocator.Error![]link.bpf_kernel.State.Line {
    var list: std.ArrayList(link.bpf_kernel.State.Line) = .empty;
    defer list.deinit(gpa);
    var depth: u32 = 0;
    for (lines) |x| switch (x.what) {
        .enter => depth += 1,
        .leave => depth -= 1,
        .stmt => |to| {
            if (depth != 0) continue;
            // Of several at one place the last one is meant.
            if (list.items.len != 0 and list.items[list.items.len - 1].at == x.at) _ = list.pop();
            try list.append(gpa, .{ .at = x.at, .line = to.line, .column = to.column });
        },
    };
    return list.toOwnedSlice(gpa);
}
test own {
    const gpa = std.testing.allocator;
    const lines = try own(gpa, &.{
        .{ .at = 0, .what = .{ .stmt = .{ .line = 1, .column = 2 } } },
        .{ .at = 3, .what = .{ .stmt = .{ .line = 5, .column = 6 } } },
        .{ .at = 3, .what = .{ .enter = .none } },
        .{ .at = 3, .what = .{ .stmt = .{ .line = 90, .column = 1 } } },
        .{ .at = 4, .what = .leave },
        .{ .at = 4, .what = .{ .stmt = .{ .line = 7, .column = 0 } } },
    });
    defer gpa.free(lines);
    try std.testing.expectEqual(@as(usize, 3), lines.len);
    try std.testing.expectEqual(@as(u32, 5), lines[1].line);
    try std.testing.expectEqual(@as(u32, 4), lines[2].at);
}

/// The two registers change places, and every number has its upper byte first.
fn bigEndian(x: u64) [8]u8 {
    var b: [8]u8 = undefined;
    b[0] = @truncate(x);
    b[1] = std.math.rotl(u8, @as(u8, @truncate(x >> 8)), 4);
    std.mem.writeInt(u16, b[2..4], @truncate(x >> 16), .big);
    std.mem.writeInt(u32, b[4..8], @truncate(x >> 32), .big);
    return b;
}
test bigEndian {
    // r1 = *(u32 *)(r2 + 0x1234); r0 = 5
    try std.testing.expectEqual([8]u8{ 0x61, 0x12, 0x12, 0x34, 0, 0, 0, 0 }, bigEndian(0x0000_0000_1234_2161));
    try std.testing.expectEqual([8]u8{ 0xb7, 0, 0, 0, 0, 0, 0, 5 }, bigEndian(0x0000_0005_0000_00b7));
}
