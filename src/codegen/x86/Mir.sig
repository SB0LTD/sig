//! A function for 32-bit x86: its bytes, and the places in them that depend on symbols.

const std = @import("std");
const link = @import("../../link.sig");
const InternPool = @import("../../InternPool.sig");
const Type = @import("../../Type.sig");
const Zcu = @import("../../Zcu.sig");
const Dwarf2 = link.File.Dwarf2;
const debug_lines = @import("../debug_lines.sig");
const debug_vars = @import("../debug_vars.sig");

const Mir = @This();

code: []const u8,
refs: []const Ref,
/// Both in the order of the code.
lines: []const debug_lines.Line = &.{},
ways: []const Way = &.{},
/// Null for a function without one.
frame: ?Frame = null,
/// For debuggers.
vars: debug_vars.Vars = .{},

/// What unwinders are told about a place in the code.
pub const Way = struct {
    at: u32,
    what: enum {
        /// The frame is gone; a return comes next.
        left,
        /// Behind a return: other code of the function, with its frame.
        again,
    },
};
/// The function begins with `push ebp`, `mov ebp, esp` and a push of each saved register.
pub const Frame = struct {
    /// By the numbers that instructions use, which are also those of DWARF.
    saved: u8,
    /// The size of what is before the first push: a mark for indirect branches.
    head: u8 = 0,
    /// The end of the prologue.
    body: u32,
};

/// Four bytes that the linker writes. S: the target, A: the addend, P: the place.
pub const Ref = struct {
    at: u32,
    kind: Kind,
    addend: i32 = 0,
    target: Target,
};
pub const Kind = enum(u8) {
    /// S + A
    abs,
    /// S + A - P
    rel,
    /// The same for a call or a jump.
    call,
    /// The distance of the target's entry in the global offset table from the table, + A.
    got,
    /// The global offset table + A - P. No target.
    gotpc,
    /// S + A - the thread pointer.
    tls,
    /// The entry with that distance in the global offset table, for the dynamic loader.
    tls_ie,
    /// The distance of that entry from the table, + A.
    tls_got,
    /// The distance from the table of the two entries that `___tls_get_addr` reads, + A.
    tls_gd,
    /// `got` in a call through the table that linkers may change.
    got_call,
    /// S + A - the start of its section.
    secrel,
};
pub const Target = union(enum) {
    none,
    nav: InternPool.Nav.Index,
    uav: InternPool.Key.Ptr.BaseAddr.Uav,
    lazy: link.File.LazySymbol,
    /// A C symbol. The memory is this `Mir`'s.
    name: []const u8,
    /// A symbol as the object file has it. The memory is this `Mir`'s.
    raw: []const u8,
};

pub fn deinit(mir: *Mir, gpa: std.mem.Allocator) void {
    free(gpa, mir.refs);
    gpa.free(mir.refs);
    gpa.free(mir.lines);
    gpa.free(mir.ways);
    mir.vars.deinit(gpa);
    gpa.free(mir.code);
    mir.* = undefined;
}
/// The names of `refs`.
pub fn free(gpa: std.mem.Allocator, refs: []const Ref) void {
    for (refs) |r| switch (r.target) {
        .name, .raw => |x| gpa.free(x),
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
        error.Unsupported => return zcu.codegenFail(func.owner_nav, "32-bit x86 cannot be linked as {t} yet", .{lf.tag}),
    };
    switch (debug_output) {
        .eh_frame => |d| try mir.unwinding(d),
        .dwarf2 => |d| {
            try mir.unwinding(&d.wip_func);
            try mir.vars.describe(d, zcu.typeToFunc(.fromInterned(func.ty)).?.is_var_args);
            try debug_lines.describe(mir.lines, d, func_index, 1, mir.code.len, if (mir.frame) |f| f.body else 0);
        },
        .code_view => |view| {
            if (mir.frame) |f| view.setPrologueEnd(f.body);
            try mir.vars.describeCodeView(view);
            try debug_lines.describeCodeView(mir.lines, view, 1);
        },
        // No linker for this processor asks for the older tables.
        .dwarf, .none => {},
    }
}

/// How a caller's registers are found from any place in the code.
fn unwinding(mir: *const Mir, d: *Dwarf2.WipFunc) link.Error!void {
    const esp = Dwarf2.x86.esp;
    const ebp = Dwarf2.x86.ebp;
    // A naked function has a stack of its own making: callers end there.
    const frame = mir.frame orelse return d.genCfa(0, .{ .undefined = Dwarf2.x86.eip });
    // At the start the return address is on top of the stack. push ebp is one byte, mov ebp, esp two.
    try d.genCfa(frame.head + 1, .{ .def_cfa_offset = 8 });
    try d.genCfa(frame.head + 1, .{ .offset = .{ .reg = ebp, .off = -8 } });
    try d.genCfa(frame.head + 3, .{ .def_cfa_register = ebp });
    var at: u32 = frame.head + 3;
    var off: i64 = -8;
    for (0..8) |g| if ((frame.saved >> @intCast(g)) & 1 != 0) {
        at += 1;
        off -= 4;
        try d.genCfa(at, .{ .offset = .{ .reg = @intCast(g), .off = off } });
    };
    for (mir.ways) |s| switch (s.what) {
        .left => try d.genCfa(s.at, .{ .def_cfa = .{ .reg = esp, .off = 4 } }),
        .again => if (s.at < mir.code.len) try d.genCfa(s.at, .{ .def_cfa = .{ .reg = ebp, .off = 8 } }),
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
    try w.writeAll(mir.code);
    if (lf.cast(.elf2)) |elf| {
        for (mir.refs) |r| {
            const symbol: link.File.SymbolId = switch (r.target) {
                // Nothing of the symbol is used, but there has to be one.
                .none => try elf.externSymbol(.{ .name = "_GLOBAL_OFFSET_TABLE_", .lib_name = null, .type = .NOTYPE }),
                .nav => |x| try lf.navSymbol(x),
                .uav => |x| try lf.uavSymbol(pt, x.val, Type.fromInterned(x.orig_ty).ptrAlignment(pt.zcu)),
                .lazy => |x| try elf.lazySymbol(x),
                .name, .raw => |x| try elf.externSymbol(.{ .name = x, .lib_name = null, .type = if (r.kind == .call) .FUNC else .NOTYPE }),
            };
            try elf.addAtomReloc(atom_id, start + r.at, symbol, r.addend, .{ .@"386" = switch (r.kind) {
                .abs => .@"32",
                .rel => .PC32,
                .call => .PLT32,
                .got => .GOT32,
                .got_call => .GOT32X,
                .gotpc => .GOTPC,
                .tls => .TLS_LE,
                .tls_ie => .TLS_IE,
                .tls_got => .TLS_GOTIE,
                .tls_gd => .TLS_GD,
                .secrel => return error.Unsupported,
            } });
        }
    } else if (lf.cast(.coff)) |coff| {
        for (mir.refs) |r| {
            const symbol: link.File.Coff.Symbol.Index = switch (r.target) {
                .none => return error.Unsupported,
                .nav => |x| @fromBackingInt(@intCast(@backingInt(try lf.navSymbol(x)))),
                .uav => |x| @fromBackingInt(@intCast(@backingInt(try lf.uavSymbol(pt, x.val, Type.fromInterned(x.orig_ty).ptrAlignment(pt.zcu))))),
                .lazy => |x| try coff.lazySymbol(x),
                .name => |x| try coff.cSymbol(x, if (r.kind == .call) .code else .unknown),
                .raw => |x| try coff.globalSymbol(.{ .name = x, .type = if (r.kind == .call) .code else .unknown }),
            };
            // In this format distances are from the end of the four bytes.
            const near = r.kind == .rel or r.kind == .call;
            try coff.addReloc(
                @fromBackingInt(@intCast(@backingInt(atom_id))),
                start + r.at,
                symbol,
                .{ .known = @as(i64, r.addend) + @as(i64, if (near) 4 else 0) },
                .{ .I386 = switch (r.kind) {
                    .abs => .DIR32,
                    .rel, .call => .REL32,
                    .secrel => .SECREL,
                    .got, .got_call, .gotpc, .tls, .tls_ie, .tls_got, .tls_gd => return error.Unsupported,
                } },
            );
        }
    } else return error.Unsupported;
}
