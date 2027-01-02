//! Machine Intermediate Representation.
//! This data is produced by CodeGen.sig

instructions: std.MultiArrayList(Inst).Slice,
frame_locs: std.MultiArrayList(FrameLoc).Slice,
/// Finished code of the optimizer (opt.sig) instead of instructions.
code: ?Code = null,

/// Without the optimizer's module nothing is ever put there.
const Code = if (Zcu.have_optimizer) @import("opt.sig").Code else noreturn;

pub const Inst = struct {
    tag: Mnemonic,
    data: Data,

    pub const Index = u32;

    pub const Data = union(enum) {
        none: void,
        r_type: struct {
            rd: Register,
            rs1: Register,
            rs2: Register,
        },
        i_type: struct {
            rd: Register,
            rs1: Register,
            imm12: Immediate,
        },
        s_type: struct {
            rs1: Register,
            rs2: Register,
            imm5: Immediate,
            imm7: Immediate,
        },
        b_type: struct {
            rs1: Register,
            rs2: Register,
            inst: Inst.Index,
        },
        u_type: struct {
            rd: Register,
            imm20: Immediate,
        },
        j_type: struct {
            rd: Register,
            inst: Inst.Index,
        },
        rm: struct {
            r: Register,
            m: Memory,
        },
        reg_list: Mir.RegisterList,
        reg: Register,
        rr: struct {
            rd: Register,
            rs: Register,
        },
        compare: struct {
            rd: Register,
            rs1: Register,
            rs2: Register,
            op: enum {
                eq,
                neq,
                gt,
                gte,
                lt,
                lte,
            },
            ty: Type,
        },
        reloc: struct {
            register: Register,
            atom_index: link.File.AtomId,
            sym_index: link.File.SymbolId,
        },
        fence: struct {
            pred: Barrier,
            succ: Barrier,
        },
        amo: struct {
            rd: Register,
            rs1: Register,
            rs2: Register,
            aq: Barrier,
            rl: Barrier,
        },
        csr: struct {
            csr: CSR,
            rs1: Register,
            rd: Register,
        },
        pseudo_dbg_line_column: struct {
            line: u32,
            column: u32,
        },
    };

    pub fn format(inst: Inst, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("Tag: {s}, Data: {s}", .{ @tagName(inst.tag), @tagName(inst.data) });
    }
};

pub fn deinit(mir: *Mir, gpa: std.mem.Allocator) void {
    mir.instructions.deinit(gpa);
    mir.frame_locs.deinit(gpa);
    if (Zcu.have_optimizer) if (mir.code) |*c| c.deinit(gpa);
    mir.* = undefined;
}

pub fn emit(
    mir: Mir,
    lf: *link.File,
    pt: Zcu.PerThread,
    func_index: InternPool.Index,
    atom_index: link.File.AtomId,
    w: *std.Io.Writer,
    debug_output: link.File.DebugInfoOutput,
) link.EmitError!void {
    mir.emitAll(lf, pt, func_index, atom_index, w, debug_output) catch |err| switch (@as(anyerror, err)) {
        error.AlreadyReported, error.Canceled, error.OutOfMemory, error.WriteFailed => |e| return e,
        else => return pt.zcu.codegenFail(pt.zcu.funcInfo(func_index).owner_nav, "machine code: {t}", .{err}),
    };
}

fn emitAll(
    mir: Mir,
    lf: *link.File,
    pt: Zcu.PerThread,
    func_index: InternPool.Index,
    atom_index: link.File.AtomId,
    w: *std.Io.Writer,
    debug_output: link.File.DebugInfoOutput,
) !void {
    const zcu = pt.zcu;
    const comp = zcu.comp;
    const gpa = comp.gpa;
    const func = zcu.funcInfo(func_index);
    if (Zcu.have_optimizer) if (mir.code) |*c| {
        const start = w.end;
        try c.emit(lf, pt, atom_index, w);
        for (c.points) |at| @import("../coverage.sig").add(zcu, func.owner_nav, at) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.TooManyPoints => return zcu.codegenFail(func.owner_nav, "too much code for the counters of the fuzzer", .{}),
        };
        // The function's own variables stand before what is inlined in it.
        switch (debug_output) {
            .dwarf => |dw| c.describe(dw, zcu.typeToFunc(.fromInterned(func.ty)).?.is_var_args) catch |err| switch (err) {
                error.AlreadyReported, error.Canceled, error.OutOfMemory => |e| return e,
                else => return zcu.codegenFail(func.owner_nav, "debug information: {t}", .{err}),
            },
            .eh_frame => |d| try c.unwinding(d),
            .dwarf2 => |dw| try c.describe(dw, zcu.typeToFunc(.fromInterned(func.ty)).?.is_var_args),
            .code_view, .none => {},
        }
        switch (debug_output) {
            inline .dwarf, .dwarf2 => |dw| {
                var line = func.lbrace_line;
                var column = func.lbrace_column;
                var pc: usize = 0;
                var current = func_index;
                var callers: std.ArrayList(InternPool.Index) = .empty;
                defer callers.deinit(gpa);
                try dw.setPrologueEnd();
                for (c.lines) |x| {
                    const moved = switch (x.what) {
                        .stmt => |to| {
                            if (to.column != column) try dw.setColumn(to.column);
                            try dw.advanceLineAndPc(@as(i33, to.line) - @as(i33, line), x.at - pc, false);
                            line = to.line;
                            column = to.column;
                            pc = x.at;
                            continue;
                        },
                        .enter => |callee| moved: {
                            try callers.append(gpa, current);
                            current = callee;
                            break :moved try dw.enterInlineFunc(callee, x.at, line, column);
                        },
                        .leave => moved: {
                            current = callers.pop().?;
                            break :moved try dw.leaveInlineFunc(current, x.at);
                        },
                    };
                    // Lines count from the declaration; an incremental line table starts again there.
                    if (moved) {
                        line = 0;
                        column = 0;
                    }
                }
                try dw.advanceLineAndPc(0, w.end - start - pc, true);
            },
            .code_view, .eh_frame, .none => {},
        }
        return;
    };
    const fn_info = zcu.typeToFunc(.fromInterned(func.ty)).?;
    const nav = func.owner_nav;
    var e: Emit = .{
        .lower = .{
            .pt = pt,
            .allocator = gpa,
            .mir = mir,
            .cc = fn_info.cc,
            .src_loc = zcu.navSrcLoc(nav),
        },
        .bin_file = lf,
        .debug_output = debug_output,
        .w = w,
        .prev_di_pc = 0,
        .prev_di_line = func.lbrace_line,
        .prev_di_column = func.lbrace_column,
    };
    defer e.deinit();
    e.emitMir() catch |err| switch (err) {
        error.LowerFail, error.EmitFail => return zcu.codegenFailMsg(nav, e.lower.err_msg.?),
        error.InvalidInstruction => return zcu.codegenFail(nav, "emit MIR failed: {s} (Sig compiler bug)", .{@errorName(err)}),
        else => |err1| return err1,
    };
}

pub const FrameLoc = struct {
    base: Register,
    disp: i32,
};

pub const Barrier = enum(u4) {
    // Fence
    w = 0b0001,
    r = 0b0010,
    rw = 0b0011,

    // Amo
    none,
    aq,
    rl,
};

pub const AmoOp = enum(u5) {
    SWAP,
    ADD,
    AND,
    OR,
    XOR,
    MAX,
    MIN,
};

pub const FcvtOp = enum(u5) {
    w = 0b00000,
    wu = 0b00001,
    l = 0b00010,
    lu = 0b00011,
};

pub const LoadSymbolPayload = struct {
    register: u32,
    atom_index: link.File.AtomId,
    sym_index: link.File.SymbolId,
};

/// Used in conjunction with payload to transfer a list of used registers in a compact manner.
pub const RegisterList = struct {
    bitset: BitSet = .empty,

    const BitSet = IntegerBitSet(32);
    const Self = @This();

    fn getIndexForReg(registers: []const Register, reg: Register) BitSet.MaskInt {
        for (registers, 0..) |cpreg, i| {
            if (reg.id() == cpreg.id()) return @intCast(i);
        }
        unreachable; // register not in input register list!
    }

    pub fn push(self: *Self, registers: []const Register, reg: Register) void {
        const index = getIndexForReg(registers, reg);
        self.bitset.set(index);
    }

    pub fn isSet(self: Self, registers: []const Register, reg: Register) bool {
        const index = getIndexForReg(registers, reg);
        return self.bitset.isSet(index);
    }

    pub fn iterator(self: Self, comptime options: std.bit_set.IteratorOptions) BitSet.Iterator(options) {
        return self.bitset.iterator(options);
    }

    pub fn count(self: Self) i32 {
        return @intCast(self.bitset.count());
    }

    pub fn size(self: Self) i32 {
        return @intCast(self.bitset.count() * 8);
    }
};

const Mir = @This();
const std = @import("std");
const builtin = @import("builtin");
const Type = @import("../../Type.sig");
const bits = @import("bits.sig");

const assert = std.safety.assert;

const Register = bits.Register;
const CSR = bits.CSR;
const Immediate = bits.Immediate;
const Memory = bits.Memory;
const FrameIndex = bits.FrameIndex;
const FrameAddr = @import("CodeGen.sig").FrameAddr;
const IntegerBitSet = std.bit_set.Integer;
const Mnemonic = @import("mnem.sig").Mnemonic;

const InternPool = @import("../../InternPool.sig");
const Emit = @import("Emit.sig");
const codegen = @import("../../codegen.sig");
const link = @import("../../link.sig");
const Zcu = @import("../../Zcu.sig");
