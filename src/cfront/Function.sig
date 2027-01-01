//! One function for the printers (`*_text.sig`): the optimizer's code, and what the prologue, the
//! epilogue and the tables around it depend on. cpp.sig fills it in.

const std = @import("std");
const opt = @import("sig_opt");
const model = @import("sig_pdb").model;
const Module = @import("Module.sig");
const cabi = opt.cabi;
const ir = opt.ir;
const none = ir.none;
pub const Error = Module.Error;

const Function = @This();

m: *Module,
/// For one function.
arena: std.mem.Allocator,
f: *ir.Func,
g: *Module.Global,
abi: cabi.Abi,
/// Places in the source: the instructions have one more than an index in here.
locs: std.ArrayList(Source) = .empty,
/// The same of the line the function begins at.
first_loc: u32 = 0,
/// For debuggers: the block of the program that is being written, and where the code goes from one
/// to another.
written: u32 = 0,
marks: std.ArrayList(model.Mark) = .empty,
/// Those of `ir.Func.vars`, once they are written.
points: std.ArrayList(model.Point) = .empty,

ret: cabi.Pass = .{ .kind = .ignore },
/// It has `...`.
va: struct { on: bool = false } = .{},
/// setjmp: values must be in memory when it returns again.
volatile_locals: bool = false,
dynamic: bool = false,
/// Registers that blobs and calls with another convention write.
touched_gp: u32 = 0,
touched_sse: u32 = 0,
/// Of a function that an exception may leave or be caught in.
pads: ?*Pads = null,
/// WebAssembly: the blob that gives a landing pad of C++ its exception.
pad_symbol: u32 = none,
/// ARM: what its unwinder is told about the function. A function that says nothing would share what
/// is said of the one before it, so without tables the unwinder ends there.
ehabi: Ehabi = .none,
/// Windows on x86 and hidden pointers of System V there: bytes of arguments that `ret` takes off.
pops: u32 = 0,

pub const Ehabi = enum { none, ends, tables };
pub const Source = struct { file: u32, line: u32, scope: u32 = 0 };
/// What the printers note for the tables of the unwinder.
pub const Pads = struct {
    /// Lines behind `.cfi_startproc` or `.seh_proc`.
    head: []const u8,
    /// Of the calls an exception may leave: action and landing pad, in the order of the code.
    calls: std.ArrayList([2]u32) = .empty,
    /// What the labels of the function are called.
    number: u32 = 0,
    first: []const u8 = "",
    last: []const u8 = "",
    /// 32-bit Visual C++: the table, of a function that is in the list of Windows (x86_text.sig).
    listed: ?[]const u8 = null,
    ctx: *anyopaque,
    table: *const fn (ctx: *anyopaque, pads: *const Pads) Module.Error!void,

    /// The label before a call, or behind it.
    pub fn mark(x: *Pads, m: *Module, number: u32, behind: bool) Module.Error!void {
        x.number = number;
        // Windows takes a return address with the end of a function behind it for one in there.
        if (behind and m.format == .coff) try m.print("\tnop\n", .{});
        try m.print("{s}G{c}{d}_{d}:\n", .{ if (m.format == .macho) "L" else ".L", @as(u8, if (behind) 'E' else 'B'), number, x.calls.items.len });
    }
};

/// The line of an instruction.
pub fn line(l: *Function, loc: u32) Error!void {
    const m = l.m;
    const s = l.locs.items[loc - 1];
    if (s.scope != l.written) {
        l.written = s.scope;
        const label = try m.localLabel("block");
        try m.print("{s}:\n", .{label});
        try l.marks.append(l.arena, .{ .scope = s.scope, .label = label });
    }
    const file = try m.fileNumber(s.file);
    if (m.o.codeview) return m.print("\t.cv_loc {d} {d} {d} 0\n", .{ m.ranges.items.len, file, s.line });
    try m.print("\t.loc {d} {d} 0\n", .{ file, s.line });
}

/// Of the printers: the next of the places in the code where a variable comes or goes.
pub fn point(l: *Function, less: bool) Error!void {
    const label = try l.m.localLabel("var");
    try l.m.print("{s}:\n", .{label});
    try l.points.append(l.arena, .{ .label = label, .less = less });
}
