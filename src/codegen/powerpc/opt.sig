//! PowerPC, in every mode of optimization: 64 bits with the ELFv2 convention and 32 bits
//! with that of System V, either order of bytes. The machine code comes from zpm's optimizer
//! (`sig_opt`); this file says where its addresses go. The translation to the optimizer's form is
//! ../opt.sig; zpm's assembler reads inline assembly.
//!
//! 64 bits: r2 is the address of the module's table of contents. Every function but a naked one
//! begins with two instructions that find it from r12, its own address; who has the same table
//! jumps behind them. Symbols of this module are a distance from r2, the others are in the
//! linker's table, which is a distance from r2 as well.

const std = @import("std");
const elf = std.elf;
const opt = @import("sig_opt");
const front = @import("../opt.sig");
const vector_calls = @import("../vector_calls.sig");
const debug_lines = @import("../debug_lines.sig");
const debug_vars = @import("../debug_vars.sig");
const assembler = @import("../assembler.sig");
const codegen = @import("../../codegen.sig");
const Air = @import("../../Air.sig");
const Zcu = @import("../../Zcu.sig");
const InternPool = @import("../../InternPool.sig");
const Module = @import("../../Module.sig");
const stack_protector = @import("../stack_protector.sig");
const Type = @import("../../Type.sig");
const Value = @import("../../Value.sig");
const link = @import("../../link.sig");
const Mir = @import("Mir.sig");

const ir = opt.ir;
const ppc = opt.ppc64;
const as = ppc.as;
const M = as.M;
const Ty = ir.Ty;
const none = ir.none;
const no = front.no;
const Error = front.Error;
/// Those of 32 bits have the same numbers as far as they are used here, but for the names in `R32`.
const R = elf.R_PPC64;
const R32 = elf.R_PPC;

/// Arguments: r3 to r10, f1 to f13 (32 bits: f8). Results: r3 and r4, f1.
const a0 = 3;
const words = 8;
const sp = as.sp;
/// The generator leaves them to the sequences below, and r0.
const t1 = 12;
const t2 = 11;
const fp = 31;
/// Keeps the address of the error return trace between functions.
const kept = 30;

const isElfv1 = @import("../../target.sig").isElfv1;
fn is64(target: *const std.Target) bool {
    return target.ptrBitWidth() == 64;
}
fn hasFloats(target: *const std.Target) bool {
    return target.cpu.has(.powerpc, .fpu) and target.abi.float() != .soft;
}
fn configOf(target: *const std.Target) ppc.Config {
    const cpu = &target.cpu;
    const float = hasFloats(target);
    const v206 = cpu.has(.powerpc, .isa_v206_instructions);
    const v207 = cpu.has(.powerpc, .isa_v207_instructions);
    return .{
        .ppc32 = !is64(target),
        .elfv1 = isElfv1(target),
        .f = float,
        .fsqrt = float and cpu.has(.powerpc, .fsqrt),
        .fprnd = float and cpu.has(.powerpc, .fprnd),
        .fpcvt = float and cpu.has(.powerpc, .fpcvt),
        // Their registers have 64 bits.
        .direct = float and is64(target) and cpu.has(.powerpc, .direct_move),
        .isel = v206 or cpu.has(.powerpc, .isel),
        .popcnt = v206 or cpu.has(.powerpc, .popcntd),
        .part = v207 or cpu.has(.powerpc, .partword_atomics),
        .ldbrx = is64(target) and (v206 or cpu.has(.powerpc, .ldbrx)),
        .p9 = cpu.has(.powerpc, .isa_v30_instructions),
    };
}

fn context(pt: Zcu.PerThread, mod: *const Module, func_ty: InternPool.Index, air: Air, liveness: Air.Liveness) front.Ctx {
    const target = &mod.resolved_target.result;
    const config = &pt.zcu.comp.config;
    const conf = configOf(target);
    const long = is64(target);
    return .{
        .gpa = pt.zcu.gpa,
        .pt = pt,
        .air = air,
        .liveness = liveness,
        .mod = mod,
        .target = target,
        .fn_type = .fromInterned(func_ty),
        .can = .{
            .vec = false,
            .round = conf.fprnd,
            .fma = conf.f,
            .sqrt = conf.fsqrt,
            .float = conf.f,
            .clz = true,
            .ctz = true,
            // Without the instruction it is a few more.
            .popcnt = true,
        },
        .arch = .{ .ppc = .{ .long = long, .float = conf.f, .elfv1 = conf.elfv1 } },
        .registers = if (conf.f) &registers else &soft_registers,
        .va_list = if (long) .{ .kind = .pointer } else .{ .kind = .powerpc, .max_align = 8 },
        // As zpm wants it. A jump cannot give the caller its table of contents back: only where
        // there is no other one.
        .tail = if (!long or (config.output_mode == .Exe and config.link_mode == .static)) ir.Loc.gp(t1) else null,
        .trace = .{ .loc = ir.Loc.gp(kept) },
    };
}
/// What no function can be made without, or null.
fn missing(mod: *const Module) ?[]const u8 {
    const target = &mod.resolved_target.result;
    if (target.ofmt != .elf) return "this object format";
    if (is64(target)) {
        if (target.cCallingConvention() == null) return "this system";
    }
    return switch (mod.code_model) {
        .default, .small, .medium => null,
        else => "this code model",
    };
}

/// The function's code. There is no other way: what cannot be translated is an error.
pub fn generate(lf: *link.File, pt: Zcu.PerThread, func_index: InternPool.Index, air: *const Air, liveness: *const ?Air.Liveness) codegen.Error!Mir {
    const zcu = pt.zcu;
    const func = zcu.funcInfo(func_index);
    const mod = zcu.navFileScope(func.owner_nav).mod.?;
    if (lf.cast(.elf2) == null) return zcu.codegenFail(func.owner_nav, "PowerPC: the linker {t} is not supported", .{lf.tag});
    if (missing(mod)) |x| return zcu.codegenFail(func.owner_nav, "PowerPC: {s} not supported", .{x});
    var cx = context(pt, mod, func.ty, air.*, liveness.*.?);
    var out: Mir = undefined;
    front.why = "too large";
    if (try front.driveVars(&cx, &func, Job{ .cx = &cx, .func = &func, .out = &out })) return out;
    return zcu.codegenFail(func.owner_nav, "PowerPC: not supported: {s}", .{front.why});
}

/// For `front.Inliner`: a function that is not being generated yet.
pub fn summarize(pt: Zcu.PerThread, func_index: InternPool.Index, air: Air, liveness: Air.Liveness, job: front.Inliner.Kept.Job) Error!void {
    const zcu = pt.zcu;
    const func = zcu.funcInfo(func_index);
    const mod = zcu.navFileScope(func.owner_nav).mod.?;
    const cx = context(pt, mod, func.ty, air, liveness);
    return job.run(&cx);
}

/// The conventions of the ELFv2 ABI and of System V for 32 bits. The compiler's own one gives each
/// part of a value of up to two words a register, and passes larger ones by their address.
///
/// Not as C compilers do it, because there are no vector registers here: f128 and vectors (refused
/// in functions of the C convention) on 64 bits; an f128 takes two general registers.
pub const Abi = struct {
    /// Registers of 64 bits.
    long: bool,
    /// Floats have registers.
    float: bool,
    /// The first ABI for 64 bits: a function gives back a struct in memory, and one of several floats goes in
    /// general registers.
    elfv1: bool = false,

    const State = struct {
        /// Of the general registers. In ELFv2's convention all words of the arguments count, those
        /// beyond the registers too.
        gp: u32 = 0,
        fp: u8 = 0,
        stack: u32 = 0,
        /// Vector registers that arguments are in.
        vr: u32 = 0,
    };
    fn word(x: Abi) u32 {
        return if (x.long) 8 else 4;
    }
    fn wordTy(x: Abi) Ty {
        return if (x.long) .i64 else .i32;
    }

    pub fn convention(x: Abi, b: *front.Build, info: InternPool.Key.FuncType, more: []const Type, out: *front.Conv) Error!void {
        const zcu = b.cg.pt.zcu;
        const c = info.cc != .auto;
        var s: State = .{};
        const ret: Type = .fromInterned(info.return_type);
        if (!ret.isNoReturn(zcu) and ret.hasRuntimeBits(zcu)) {
            const back = if (c and vector_calls.isVector(b, ret)) try vector_calls.result(b, ret, x.cAbi()) else null;
            if (back) |r| {
                out.ret = .{ .value = r };
            } else if ((c and vector_calls.isVector(b, ret)) or try x.inMemory(b, ret, c)) {
                out.ret = .{ .memory = .{ .in = ir.Loc.gp(a0), .out = if (c) ir.Loc.gp(a0) else none } };
                s.gp = 1;
            } else {
                var r: State = .{};
                out.ret = .{ .value = try x.place(b, ret, &r, c, true) };
                if (out.ret.value.pieces.n > ir.Call.max_results) return no("a function of the C convention that returns more than eight floats");
            }
        }
        const types = info.param_types.get(&zcu.intern_pool);
        for (types, out.args[0..types.len]) |t, *o| {
            const ty: Type = .fromInterned(t);
            if (ty.hasRuntimeBits(zcu)) o.* = try x.place(b, ty, &s, c, true);
        }
        if (info.is_var_args and x.long) out.va = .{
            // Behind the header of the caller's frame, which has room for the registers as well.
            .stack = if (x.elfv1) 48 else 32,
            .named = 8 * s.gp,
            .gp = .{ .regs = &.{ 3, 4, 5, 6, 7, 8, 9, 10 }, .used = @min(s.gp, words) },
            .home = .stack,
        };
        if (info.is_var_args and !x.long) out.va = .{
            .stack = 8,
            .named = s.stack,
            .gp = .{ .regs = &.{ 3, 4, 5, 6, 7, 8, 9, 10 }, .used = @min(s.gp, words) },
            .sse = if (x.float) .{ .regs = &.{ 1, 2, 3, 4, 5, 6, 7, 8 }, .used = s.fp } else .{},
        };
        for (more, out.args[types.len..][0..more.len]) |ty, *o| {
            if (ty.hasRuntimeBits(zcu)) o.* = try x.place(b, ty, &s, c, false);
        }
        // Whether any float is in a register, those with a name too.
        if (info.is_var_args and !x.long) out.pop = if (s.fp != 0) 2 else 1;
        out.stack = if (!c or !x.long) s.stack else if (s.gp > words or info.is_var_args) 8 * @max(s.gp, words) else 0;
        out.stack_align = 8;
    }

    fn isAggregate(b: *front.Build, ty: Type) bool {
        const zcu = b.cg.pt.zcu;
        return switch (ty.zigTypeTag(zcu)) {
            .@"struct", .@"union" => ty.containerLayout(zcu) != .@"bitpack",
            .array => true,
            else => false,
        };
    }
    /// Whether a function gives `ty` back in memory.
    fn inMemory(x: Abi, b: *front.Build, ty: Type, c: bool) Error!bool {
        const size = b.tySize(ty);
        if (!c) return size > 2 * x.word();
        if (!x.long) return isAggregate(b, ty) or size > 8;
        if (isAggregate(b, ty)) {
            if (x.elfv1) return true;
            var h: Same = .{};
            if (!x.float) return size > 16;
            // Up to eight equal floats come back in as many registers.
            if (h.of(b, ty, 0) and h.n != 0 and h.n <= 8) return false;
        }
        return size > 16;
    }

    fn place(x: Abi, b: *front.Build, ty: Type, s: *State, c: bool, named: bool) Error!front.Passed {
        if (!c) return x.own(b, ty, s);
        const zcu = b.cg.pt.zcu;
        if (ty.zigTypeTag(zcu) == .vector) {
            var t = vector_calls.start(b, x.cAbi(), false);
            t.gp = s.gp;
            t.sse = s.fp;
            t.vr = s.vr;
            t.stack = s.stack;
            const v = try vector_calls.argument(b, ty, &t, named);
            s.gp = t.gp;
            s.fp = @intCast(t.sse);
            s.vr = t.vr;
            s.stack = t.stack;
            return v;
        }
        return if (x.long) x.elfv2(b, ty, s, named) else x.sysv(b, ty, s);
    }

    fn cAbi(x: Abi) vector_calls.cabi.Abi {
        return if (!x.long) .ppc32 else if (x.elfv1) .elfv1 else .elfv2;
    }

    /// The compiler's own convention.
    fn own(x: Abi, b: *front.Build, ty: Type, s: *State) Error!front.Passed {
        var r: front.Passed = .{ .extend = true };
        const size = b.tySize(ty);
        if (size > 2 * x.word()) {
            r.by_ref = true;
            try r.pieces.add(x.general(s), 0, x.wordTy());
            return r;
        }
        if (b.flat(ty)) |fl| if (fl.n != 0 and fl.n <= 2) {
            for (fl.ty[0..fl.n], fl.off[0..fl.n]) |t, off| {
                if (t.isVec()) return no("a vector as an argument");
                if (t.isSse()) {
                    try r.pieces.add(x.floating(s, 13), off, t);
                } else if (t == .i64 and !x.long) {
                    // Two registers that stand together.
                    try r.pieces.add(x.pair(s), off, .i64);
                } else {
                    // The one part of a value fills its register.
                    try r.pieces.add(x.general(s), off, if (fl.n == 1) x.wordTy() else t);
                }
            }
            return r;
        };
        // As it is in memory.
        var off: u32 = 0;
        while (off < size) : (off += x.word()) try r.pieces.add(x.general(s), off, x.wordTy());
        return r;
    }
    fn general(x: Abi, s: *State) u32 {
        if (s.gp < words) {
            s.gp += 1;
            return ir.Loc.gp(a0 + s.gp - 1);
        }
        s.stack += x.word();
        return ir.Loc.stack(s.stack - x.word());
    }
    fn floating(x: Abi, s: *State, most: u8) u32 {
        if (s.fp < most) {
            s.fp += 1;
            return ir.Loc.sse(s.fp);
        }
        return x.eight(s);
    }
    fn eight(_: Abi, s: *State) u32 {
        s.stack = std.mem.alignForward(u32, s.stack, 8) + 8;
        return ir.Loc.stack(s.stack - 8);
    }
    fn pair(x: Abi, s: *State) u32 {
        if (s.gp + 2 <= words) {
            s.gp += 2;
            return ir.Loc.gp(a0 + s.gp - 2);
        }
        return x.eight(s);
    }

    /// ELFv2: each argument takes words, from the first at r3 to the ninth on the stack, and a float
    /// takes its register besides.
    fn elfv2(x: Abi, b: *front.Build, ty: Type, s: *State, named: bool) Error!front.Passed {
        const size = b.tySize(ty);
        const float = ty.isRuntimeFloat();
        // Of a float's bits nothing is extended, unless it travels as a number does.
        var r: front.Passed = .{ .extend = !float or !x.float };
        // An integer of 128 bits may begin at any word.
        if (isAggregate(b, ty) and b.tyAlign(ty).compare(.gte, .@"16")) s.gp = std.mem.alignForward(u32, s.gp, 2);
        var h: Same = .{};
        if (named and x.float and h.of(b, ty, 0) and h.n != 0 and h.n <= @as(u32, if (x.elfv1) 1 else 8)) {
            if (s.fp + h.n <= 13) {
                for (0..h.n) |k| {
                    s.fp += 1;
                    try r.pieces.add(ir.Loc.sse(s.fp), k * h.bits / 8, if (h.bits == 32) .f32 else .f64);
                }
                s.gp += @intCast(@divCeil(size, 8));
                return r;
            }
            if (h.n > 1 and s.fp < 13) return no("a struct of floats for which there are not enough registers left");
        }
        if (size < 8 and !float and b.flat(ty) == null) switch (size) {
            // The last byte is the lowest of the register.
            1, 2, 4 => {
                var loc: ir.Loc = @bitCast(x.slot(s));
                if (loc.kind == .stack and b.f.big) loc.n += @intCast(8 - size);
                try r.pieces.add(@bitCast(loc), 0, Ty.int(@intCast(size)));
                return r;
            },
            else => if (b.f.big) return no("a struct of 3, 5, 6 or 7 bytes in a function of the C convention"),
        };
        // The last word of a larger one as in memory; a small one is the lower end of its word.
        r.pieces.left = b.f.big and size > 8 and isAggregate(b, ty);
        var off: u32 = 0;
        while (off < size) : (off += 8) try r.pieces.add(x.slot(s), off, .i64);
        return r;
    }
    fn slot(_: Abi, s: *State) u32 {
        s.gp += 1;
        return if (s.gp <= words) ir.Loc.gp(a0 + s.gp - 1) else ir.Loc.stack(8 * (s.gp - 1));
    }

    /// System V, 32 bits.
    fn sysv(x: Abi, b: *front.Build, ty: Type, s: *State) Error!front.Passed {
        const size = b.tySize(ty);
        const float = ty.isRuntimeFloat();
        var r: front.Passed = .{ .extend = !float };
        if (isAggregate(b, ty) or size > 8) {
            r.by_ref = true;
            r.extend = false;
            try r.pieces.add(x.general(s), 0, .i32);
            return r;
        }
        if (float and x.float and size >= 4) {
            const t: Ty = if (size == 4) .f32 else .f64;
            if (s.fp == words and size == 4) {
                s.stack += 4;
                try r.pieces.add(ir.Loc.stack(s.stack - 4), 0, t);
            } else try r.pieces.add(x.floating(s, words), 0, t);
            return r;
        }
        if (size > 4) {
            // From an odd register on, and none is used once one did not fit.
            s.gp = std.mem.alignForward(u32, s.gp, 2);
            try r.pieces.add(x.pair(s), 0, .i64);
            return r;
        }
        try r.pieces.add(x.general(s), 0, .i32);
        return r;
    }

    /// Whether a value is some equal floats and nothing else.
    const Same = struct {
        bits: u16 = 0,
        n: u32 = 0,

        fn of(h: *Same, b: *front.Build, ty: Type, depth: u32) bool {
            const zcu = b.cg.pt.zcu;
            if (depth > 16) return false;
            if (!ty.hasRuntimeBits(zcu)) return true;
            switch (ty.zigTypeTag(zcu)) {
                .float => {
                    const n = ty.floatBits(b.cg.target);
                    if ((n != 32 and n != 64) or (h.bits != 0 and h.bits != n)) return false;
                    h.bits = n;
                    h.n += 1;
                    return true;
                },
                .array => {
                    var one: Same = .{ .bits = h.bits };
                    if (!one.of(b, ty.childType(zcu), depth + 1)) return false;
                    const n = ty.arrayLenIncludingSentinel(zcu);
                    // More than there are registers.
                    if (n > 16) return false;
                    h.bits = one.bits;
                    h.n += one.n * @as(u32, @intCast(n));
                    return true;
                },
                .@"struct" => {
                    if (ty.containerLayout(zcu) == .@"bitpack") return false;
                    for (0..ty.structFieldCount(zcu)) |i| {
                        if (ty.structFieldIsComptime(i, zcu)) continue;
                        if (!h.of(b, ty.fieldType(i, zcu), depth + 1)) return false;
                    }
                    // Nothing between them, and nothing behind.
                    return depth != 0 or b.tySize(ty) == @as(u64, h.n) * h.bits / 8;
                },
                .@"union" => {
                    if (ty.containerLayout(zcu) == .@"bitpack") return false;
                    var most: Same = .{ .bits = h.bits };
                    for (0..ty.unionTagTypeHypothetical(zcu).enumFieldCount(zcu)) |i| {
                        var one: Same = .{ .bits = most.bits };
                        if (!one.of(b, ty.fieldType(i, zcu), depth + 1)) return false;
                        most = .{ .bits = one.bits, .n = @max(most.n, one.n) };
                    }
                    h.bits = most.bits;
                    h.n += most.n;
                    return depth != 0 or b.tySize(ty) == @as(u64, h.n) * h.bits / 8;
                },
                else => return false,
            }
        }
    };

    pub fn clobbers(x: Abi) front.Clobbers {
        // r0, r3 to r12; f0 to f13.
        return .{ .gp = 0x1ff9, .sse = if (x.float) 0x3fff else 0 };
    }
};

/// Only memcpy, memmove and memset: words, and nothing comes back but an address.
pub fn library(target: *const std.Target, locs: []u32) front.Library {
    for (locs, 0..) |*l, i| l.* = ir.Loc.gp(@intCast(a0 + i));
    return .{ .cc = if (isElfv1(target)) .powerpc64_elf else if (is64(target)) .powerpc64_elf_v2 else .powerpc_sysv, .first = a0, .second = a0 + 1, .stack = 0 };
}
/// Where a function that names enum values takes the value, always of 64 bits, and gives back the
/// slice.
pub fn nameRegs(in: *[1]u32) [2]u32 {
    in[0] = ir.Loc.gp(a0);
    return .{ ir.Loc.gp(a0), ir.Loc.gp(a0 + 1) };
}

/// What the library does for a processor of 32 bits with numbers of 64. Two registers hold one
/// from an odd one on, in the order they would have in memory.
fn halvesOf(b: *front.Build, abi: Abi) Error!ir.Halves {
    const T = ir.Halves.Helper;
    const S = struct {
        b: *front.Build,
        fn low(s: @This(), g: u32) u32 {
            return ir.Loc.gp(if (s.b.f.big) g + 1 else g);
        }
        fn high(s: @This(), g: u32) u32 {
            return ir.Loc.gp(if (s.b.f.big) g else g + 1);
        }
        fn helper(s: @This(), name: []const u8, args: [6]u32, back: bool) Error!T {
            return .{
                .sym = try s.b.number(.{ .name = name }),
                .args = args,
                .ret = if (back) .{ s.low(3), s.high(3) } else @splat(none),
            };
        }
    };
    const s: S = .{ .b = b };
    const reg = ir.Loc.gp;
    const c = abi.clobbers();
    const two = [6]u32{ s.low(3), s.high(3), s.low(5), s.high(5), none, none };
    const one = [6]u32{ reg(3), reg(4), none, none, none, none };
    const float = [6]u32{ ir.Loc.sse(1), none, none, none, none, none };
    const value = [6]u32{ reg(3), s.low(5), s.high(5), reg(7), none, none };
    return .{
        .gp_clobber = c.gp,
        .sse_clobber = c.sse,
        .udiv = try s.helper("__udivdi3", two, true),
        .sdiv = try s.helper("__divdi3", two, true),
        .urem = try s.helper("__umoddi3", two, true),
        .srem = try s.helper("__moddi3", two, true),
        .from_f32 = if (abi.float) try s.helper("__fixsfdi", float, true) else .{},
        .from_f64 = if (abi.float) try s.helper("__fixdfdi", float, true) else .{},
        .load = try s.helper("__atomic_load_8", one, true),
        .store = try s.helper("__atomic_store_8", value, false),
        .swap = try s.helper("__atomic_exchange_8", value, true),
        .fetchadd = try s.helper("__atomic_fetch_add_8", value, true),
        .cas = try s.helper("__atomic_compare_exchange_8", .{ reg(3), reg(4), s.low(5), s.high(5), reg(7), reg(8) }, false),
    };
}

const soft_registers: front.AsmRegisters = without: {
    var r = registers;
    r.sse = &.{};
    break :without r;
};
const registers: front.AsmRegisters = .{
    .find = &find,
    // Never r0, which is no register in an address.
    .gp = &.{ 9, 8, 7, 6, 5, 4, 3, 10, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29 },
    .sse = &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13 },
    .general = "b",
    .memory = true,
    .saves = true,
};
fn find(name: []const u8) ?u32 {
    if (comptime !assembler.have) return null;
    const g = assembler.lib.powerpc.register(name) orelse return null;
    return if (g < 32) ir.Loc.gp(g) else ir.Loc.sse(g - 32);
}
const Name = [3]u8;
/// "r3", "f12"; `buf` keeps it.
fn nameOf(loc: u32, buf: *Name) []const u8 {
    const l: ir.Loc = @bitCast(loc);
    return std.mem.print(buf, "{c}{d}", .{ @as(u8, if (l.kind == .sse) 'f' else 'r'), l.n }) catch unreachable; // n is below 32
}
/// As zpm numbers them.
fn number(loc: u32) u8 {
    const l: ir.Loc = @bitCast(loc);
    return @intCast(if (l.kind == .sse) as.vec + l.n else l.n);
}

const Job = struct {
    cx: *const front.Ctx,
    func: *const InternPool.Key.Func,
    out: *Mir,

    pub fn attempt(j: Job, mem: []align(16) u8, insts: u32) Error!void {
        const cx = j.cx;
        const zcu = cx.pt.zcu;
        const gpa = cx.gpa;
        const long = is64(cx.target);
        var s: ir.Scratch = .{ .mem = mem };
        var f: ir.Func = undefined;
        var b = try front.start(cx, &s, &f, insts);
        const cc = cx.fn_type.fnCallingConvention(zcu);
        const naked = cc == .naked;
        try checkAssembly(&f, b.syms[0..b.nsym], naked);
        if (zcu.inliner) |*in| try in.run(&b, j.func.owner_nav, &s);
        const halves: ir.Halves = if (long) .{} else try halvesOf(&b, cx.arch.ppc);
        if (!long) f.halves = &halves;
        front.why = "optimization";
        try opt.optimize(&f, &s, .{ .off = front.passesOff(zcu.comp) });
        if (!long) {
            front.why = "a number of 64 bits on a processor of 32";
            try opt.split64.run(&f, &s);
            try opt.split64.simple(&f, &s);
        }

        const syms = b.syms[0..b.nsym];
        const each_sym = try gpa.alloc(u16, syms.len);
        defer gpa.free(each_sym);
        const each_call = try gpa.alloc(u16, syms.len);
        defer gpa.free(each_call);
        const behind = try gpa.alloc(bool, syms.len);
        defer gpa.free(behind);
        const texts = try gpa.alloc(?Text, syms.len);
        @memset(texts, null);
        defer {
            for (texts) |*x| if (x.*) |*t| t.deinit(gpa);
            gpa.free(texts);
        }
        for (syms, each_sym, each_call, behind, texts) |x, *n, *m, *more, *t| {
            const how = reach(cx, x);
            n.* = how.size();
            more.* = how.isTable();
            m.* = if (long and leaves(cx, x)) 8 else 4;
            switch (x) {
                .guard => {
                    var buf: [20]u8 = undefined;
                    m.* = @intCast((stack_protector.code(cx.target, &buf) orelse return no("a guard value")).len);
                },
                .assembly => |a| {
                    t.* = try assemble(cx, a, syms, if (naked) j.func.owner_nav else null);
                    m.* = std.math.cast(u16, t.*.?.bytes.len) orelse return no("long inline assembly");
                },
                else => {},
            }
        }

        front.why = "PowerPC";
        const conf0 = configOf(cx.target);
        // Its instructions and the constants, addresses and copies between them.
        const room = @as(usize, insts) * 4 + 1000;
        const list = try gpa.alloc(M, room);
        defer gpa.free(list);
        const at = try gpa.alloc(u32, room + 1);
        defer gpa.free(at);
        const size = try gpa.alloc(u16, room);
        defer gpa.free(size);
        // Blocks may be added on the way: labels last.
        const labels = try gpa.alloc(u32, @as(usize, f.nb) * 3 + 1000);
        defer gpa.free(labels);
        @memset(labels, none);
        const unwind = try gpa.alloc(ppc.Unwind, room);
        defer gpa.free(unwind);
        var sink: ppc.Code = .{
            .m = list,
            .at = at,
            .size = size,
            .labels = labels,
            .bytes = &.{},
            .refs = &.{},
            .big = f.big,
            .each_sym = each_sym,
            .each_call = each_call,
            .behind = behind,
            .unwind = unwind,
        };
        // In the first ABI who calls it has put the table there.
        const toc = long and !naked and !conf0.elfv1;
        if (toc) {
            // `finish` says how far the table is.
            try sink.inst(.{ .op = .addis, .d = as.toc, .a = t1 });
            try sink.inst(.{ .op = .addi, .d = as.toc, .a = as.toc });
        }
        for (0..cx.mod.patchable_function_entry) |_| try sink.inst(.{ .op = .nop });
        var conf = conf0;
        conf.frame = !naked and !cx.mod.omit_frame_pointer;
        conf.naked = naked;
        conf.probe = cx.mod.stack_check;
        try ppc.generate(&f, &s, conf, &sink);
        front.why = "a far jump, or a place far behind a symbol";
        var vars = try debug_vars.collect(cx.gpa, &f, b.vars[0..b.nvar]);
        errdefer vars.deinit(cx.gpa);
        j.out.* = try finish(cx, &f, &sink, syms, texts, naked, toc);
        j.out.vars = vars;
    }
};

/// Operands in registers that have a purpose of their own.
fn checkAssembly(f: *const ir.Func, syms: []const front.Sym, naked: bool) Error!void {
    if (naked) return;
    // The stack, the thread or the table of contents, the thread, the frame.
    const own: u32 = (1 << sp) | (1 << as.toc) | (1 << as.tp) | (1 << fp);
    for (syms) |x| if (x == .assembly) for (x.assembly.places) |p| if (p == .reg) switch (number(p.reg.loc)) {
        sp, as.toc, as.tp, fp, t1, t2 => return no("operand of inline assembly in r1, r2, r11, r12, r13 or r31"),
        else => {},
    };
    for (f.insts[0..f.n], 0..) |*i, v| if (i.op == .call and i.aux != none and syms[i.aux] == .assembly) {
        if (f.call(@intCast(v)).gp_clobber & own != 0) return no("inline assembly that changes r1, r2, r13 or r31");
    };
}

/// Inline assembly as machine code.
const Text = struct {
    bytes: []u8,
    fixes: []Fix,
    names: []u8,
    /// It is only right where the function begins: it counts from there.
    first: bool,

    const Fix = struct {
        at: u32,
        kind: u32,
        off: i64,
        target: union(enum) {
            /// Of the function's symbols.
            sym: u32,
            /// In `names`.
            name: Mir.Name,
        },
    };
    fn deinit(t: *Text, gpa: std.mem.Allocator) void {
        gpa.free(t.bytes);
        gpa.free(t.fixes);
        gpa.free(t.names);
        t.* = undefined;
    }
};
/// Outlives the call: `front.why` ends up there.
threadlocal var message: assembler.Message = .{};
/// Operands that are symbols go by such names through the text.
const prefix = "sig.operand.";
/// And this one is the naked function around the text, which begins with it.
const itself = ".Lsig.itself";

/// Condition fields that every function gives back as it found them, and none here saves.
fn changesConditions(cx: *const front.Ctx, clobbers: InternPool.Index) bool {
    const zcu = cx.pt.zcu;
    const ip = &zcu.intern_pool;
    const val: Value = .fromInterned(clobbers);
    const names = val.typeOf(zcu);
    var space: Value.BigIntSpace = undefined;
    const set = val.toBigInt(&space, zcu);
    const limb = @bitSizeOf(std.math.big.Limb);
    for (0..names.structFieldCount(zcu)) |k| {
        if (k / limb >= set.limbs.len or (set.limbs[k / limb] >> @intCast(k % limb)) & 1 == 0) continue;
        const name = names.structFieldName(k, zcu).toSlice(ip).?;
        for ([_][]const u8{ "cr2", "cr3", "cr4" }) |x| if (std.mem.eql(u8, name, x)) return true;
    }
    return false;
}

/// `naked`: the function, if the text is all it has.
fn assemble(cx: *const front.Ctx, a: *const front.Assembly, syms: []const front.Sym, naked: ?InternPool.Nav.Index) Error!Text {
    const gpa = cx.gpa;
    const x = cx.air.unwrapAsm(a.inst);
    if (naked == null and changesConditions(cx, x.clobbers)) return no("inline assembly that changes cr2, cr3 or cr4");
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The unwind tables know the frame already; a naked function is where a backtrace ends.
    const text = try arena.dupe(u8, x.source);
    var start: usize = 0;
    while (start < text.len) {
        const end = std.mem.findScalarPos(u8, text, start, '\n') orelse text.len;
        const line = text[start..end];
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " \t"), ".cfi_")) @memset(line[0 .. std.mem.findScalar(u8, line, ';') orelse line.len], ' ');
        start = end + 1;
    }
    // Outputs that go to memory, behind the text.
    var tail: [32]M = undefined;
    var nt: usize = 0;
    for (a.places) |p| if (p == .reg) if (p.reg.save) |off| {
        if (nt == tail.len) return no("outputs of inline assembly");
        tail[nt] = .{ .op = switch (p.reg.ty) {
            .i8 => .stb,
            .i16 => .sth,
            .i32 => .stw,
            .i64 => .std,
            .f32 => .stfs,
            .f64 => .stfd,
            else => return no("outputs of inline assembly"),
        }, .b = number(p.reg.loc), .a = number(a.save_at), .imm = off };
        nt += 1;
    };
    // Without a text it is a barrier for the compiler.
    if (std.mem.trim(u8, text, " \t\r\n;").len == 0 and nt == 0) return .{ .bytes = &.{}, .fixes = &.{}, .names = &.{}, .first = false };
    if (comptime !assembler.have) return no("inline assembly (this compiler was built without zpm's assembler)");

    const operands = try arena.alloc(assembler.lib.inline_asm.Operand, a.places.len);
    const buffers = try arena.alloc(Name, a.places.len);
    var first = false;
    var n: usize = 0;
    for (0..2) |inputs| {
        var it = if (inputs == 1) x.iterateInputs() else x.iterateOutputs();
        while (it.next()) |o| : (n += 1) operands[n] = .{ .name = o.name, .value = switch (a.places[n]) {
            .reg => |r| if (r.mem) .{ .mem = .{ .base = nameOf(r.loc, &buffers[n]) } } else .{ .reg = nameOf(r.loc, &buffers[n]) },
            .imm => |v| .{ .imm = v },
            .sym => |v| value: {
                if (naked) |self| if (syms[v.id] == .nav and syms[v.id].nav == self) {
                    first = true;
                    break :value .{ .symbol = .{ .name = itself, .addend = v.off } };
                };
                break :value .{ .symbol = .{ .name = try arena.print(prefix ++ "{d}", .{v.id}), .addend = v.off } };
            },
        } };
    }
    const target = assembler.targetOf(cx.target) orelse return no("inline assembly for this processor");
    const source = if (first) try std.mem.concat(arena, u8, &.{ itself ++ ":\n", text }) else text;
    var code = assembler.inlined(gpa, source, operands[0..n], target, &message) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Refused => return no(message.text()),
    };
    defer code.deinit(gpa);
    const out = &code.out;
    const main: []const u8 = if (out.sections.len == 0) &.{} else out.sections[0].bytes;
    if (main.len % 4 != 0) return no("inline assembly that ends inside an instruction");

    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(gpa);
    try bytes.appendSlice(gpa, main);
    for (tail[0..nt]) |m| {
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, as.encode(m) catch return no("outputs of inline assembly"), cx.target.cpu.arch.endian());
        try bytes.appendSlice(gpa, &buf);
    }
    var fixes: std.ArrayList(Text.Fix) = .empty;
    defer fixes.deinit(gpa);
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(gpa);
    for (out.relocsOf(0)) |r| {
        if (r.minus != null or r.special != .none) return no("relocation of inline assembly");
        if (r.target != .symbol) return no("inline assembly with an address of its own");
        const y = &out.symbols[r.target.symbol];
        if (y.place != .undefined) return no("inline assembly with an address of its own");
        try fixes.append(gpa, .{ .at = @intCast(r.offset), .kind = r.kind, .off = r.addend, .target = target: {
            if (std.mem.startsWith(u8, y.name, prefix)) if (std.fmt.parseInt(u32, y.name[prefix.len..], 10) catch null) |id| if (id < syms.len) break :target .{ .sym = id };
            const at: u32 = @intCast(names.items.len);
            try names.appendSlice(gpa, y.name);
            break :target .{ .name = .{
                .at = at,
                .len = @intCast(y.name.len),
                .weak = y.binding == .weak,
                .hidden = y.visibility == .hidden or y.visibility == .internal,
            } };
        } });
    }
    const own_bytes = try bytes.toOwnedSlice(gpa);
    errdefer gpa.free(own_bytes);
    const own_fixes = try fixes.toOwnedSlice(gpa);
    errdefer gpa.free(own_fixes);
    return .{ .bytes = own_bytes, .fixes = own_fixes, .names = try names.toOwnedSlice(gpa), .first = first };
}

/// How code finds the address of a symbol. A pair of instructions adds an upper and a lower half
/// each time; what is behind the symbol is part of the halves unless the address is in a table.
const Reach = enum {
    /// 64 bits: a distance from r2.
    toc,
    /// ld from the linker's table, which is a distance from r2.
    table,
    /// 32 bits: the address itself.
    absolute,
    /// 32 bits: a distance from here, which `bcl` leaves in the link register. r0 keeps that.
    relative,
    /// The same to the linker's table, and lwz from it.
    relative_table,
    /// A known distance from the thread register.
    thread,
    /// The distance is in the linker's table: 64 bits; 32 bits at a known address; from here.
    thread_toc,
    thread_absolute,
    thread_relative,

    fn size(r: Reach) u16 {
        return switch (r) {
            .toc, .table, .absolute, .thread => 8,
            .thread_toc => 12,
            .thread_absolute => 20,
            .relative => 24,
            .relative_table => 32,
            .thread_relative => 36,
        };
    }
    fn isTable(r: Reach) bool {
        return switch (r) {
            .table, .relative_table, .thread_toc, .thread_absolute, .thread_relative => true,
            .toc, .absolute, .relative, .thread => false,
        };
    }
};
fn reach(cx: *const front.Ctx, sym: front.Sym) Reach {
    const zcu = cx.pt.zcu;
    const ip = &zcu.intern_pool;
    const config = &zcu.comp.config;
    const long = is64(cx.target);
    const far = switch (sym) {
        .nav => |nav| ip.getNav(nav).getExtern(ip) != null,
        .tls => |nav| {
            // A library that is there from the start has its variables at a distance as well.
            if (ip.getNav(nav).getExtern(ip) == null and !(config.pic and config.output_mode != .Exe)) return .thread;
            return if (long) .thread_toc else if (config.pic) .thread_relative else .thread_absolute;
        },
        // A variable of C's library may be in another file.
        .name => true,
        else => false,
    };
    if (long) return if (far) .table else .toc;
    if (!config.pic) return .absolute;
    return if (far) .relative_table else .relative;
}
/// Whether a call may go to another module, which has a table of contents of its own: the linker
/// needs a place behind it for the instruction that gets this one's back.
fn leaves(cx: *const front.Ctx, sym: front.Sym) bool {
    const ip = &cx.pt.zcu.intern_pool;
    return switch (sym) {
        .nav => |nav| ip.getNav(nav).getExtern(ip) != null,
        .name => true,
        else => false,
    };
}

const Writer = struct {
    gpa: std.mem.Allocator,
    bytes: []u8,
    big: bool,
    /// Registers of 64 bits.
    long: bool,
    relocs: std.ArrayList(Mir.Reloc) = .empty,
    names: std.ArrayList(u8) = .empty,

    const nop = 0x6000_0000;

    fn deinit(o: *Writer) void {
        o.relocs.deinit(o.gpa);
        o.names.deinit(o.gpa);
    }
    fn word(o: *Writer, at: u32, x: u32) void {
        std.mem.writeInt(u32, o.bytes[at..][0..4], x, if (o.big) .big else .little);
    }
    /// Gives back where the next one goes.
    fn put(o: *Writer, at: u32, m: M) Error!u32 {
        o.word(at, as.encode(m) catch return no("offset from a symbol"));
        return at + 4;
    }
    fn reloc(o: *Writer, at: u32, kind: u32, to: Mir.Target, off: i64) Error!void {
        try o.relocs.append(o.gpa, .{ .at = at, .kind = kind, .target = to, .off = off });
    }
    fn name(o: *Writer, x: []const u8, weak: bool, hidden: bool) Error!Mir.Target {
        const at: u32 = @intCast(o.names.items.len);
        try o.names.appendSlice(o.gpa, x);
        return .{ .name = .{ .at = at, .len = @intCast(x.len), .weak = weak, .hidden = hidden } };
    }
    /// How far into an instruction its 16 bits of a number are.
    fn half(o: *const Writer) u32 {
        return if (o.big) 2 else 0;
    }
    /// addis d,a,upper; `second` d,lower(d)
    fn pair(o: *Writer, at0: u32, d: u8, a: u8, second: as.Op, kinds: [2]u32, to: Mir.Target, off: i64) Error!u32 {
        try o.reloc(at0 + o.half(), kinds[0], to, off);
        const at = try o.put(at0, .{ .op = .addis, .d = d, .a = a });
        try o.reloc(at + o.half(), kinds[1], to, off);
        return o.put(at, .{ .op = second, .d = d, .a = d });
    }
    /// d <- the address of `to`, by how far it is from here. r0 is lost.
    fn fromHere(o: *Writer, at0: u32, d: u8, to: Mir.Target, off: i64) Error!u32 {
        var at = try o.put(at0, .{ .op = .mflr, .d = 0 });
        // bcl 20,31,$+4: no call for the processor, which expects no return.
        o.word(at, 0x429f_0005);
        const here = at + 4;
        at = try o.put(here, .{ .op = .mflr, .d = d });
        at = try o.put(at, .{ .op = .mtlr, .a = 0 });
        // Each relocation counts from its own place.
        try o.reloc(at + o.half(), @backingInt(R32.REL16_HA), to, off + at + o.half() - here);
        at = try o.put(at, .{ .op = .addis, .d = d, .a = d });
        try o.reloc(at + o.half(), @backingInt(R32.REL16_LO), to, off + at + o.half() - here);
        return o.put(at, .{ .op = .addi, .d = d, .a = d });
    }
    /// `room`: with a place for the instruction behind a call that may leave the module.
    fn call(o: *Writer, at: u32, to: Mir.Target, last: bool, room: bool) Error!void {
        // b or bl
        o.word(at, if (last) 0x4800_0000 else 0x4800_0001);
        try o.reloc(at, @backingInt(R.REL24), to, 0);
        if (room) o.word(at + 4, nop);
    }
    /// Uses only r0 besides `d`.
    fn address(o: *Writer, r: *const ppc.Code.Ref, how: Reach, to: Mir.Target) Error!void {
        const d = r.m.d;
        const off = r.m.imm;
        if (d == 0 or d >= as.vec) return no("address of a symbol in r0");
        const table = "_GLOBAL_OFFSET_TABLE_";
        var at = r.at;
        switch (how) {
            .toc => at = try o.pair(at, d, as.toc, .addi, .{ @backingInt(R.TOC16_HA), @backingInt(R.TOC16_LO) }, to, off),
            .table => at = try o.pair(at, d, as.toc, .ld, .{ @backingInt(R.GOT16_HA), @backingInt(R.GOT16_LO_DS) }, to, 0),
            .absolute => at = try o.pair(at, d, 0, .addi, .{ @backingInt(R32.ADDR16_HA), @backingInt(R32.ADDR16_LO) }, to, off),
            .relative => at = try o.fromHere(at, d, to, off),
            .relative_table => {
                at = try o.fromHere(at, d, try o.name(table, false, true), 0);
                at = try o.pair(at, d, d, .lwz, .{ @backingInt(R32.GOT16_HA), @backingInt(R32.GOT16_LO) }, to, 0);
            },
            // The same numbers for both; the thread register is another one.
            .thread => at = try o.pair(at, d, if (o.long) as.tp else as.toc, .addi, .{ @backingInt(R.TPREL16_HA), @backingInt(R.TPREL16_LO) }, to, off),
            .thread_toc => {
                at = try o.pair(at, d, as.toc, .ld, .{ @backingInt(R.GOT_TPREL16_HA), @backingInt(R.GOT_TPREL16_LO_DS) }, to, 0);
                at = try o.put(at, .{ .op = .add, .d = d, .a = d, .b = as.tp });
            },
            .thread_absolute, .thread_relative => {
                const base = try o.name(table, false, true);
                at = if (how == .thread_absolute)
                    try o.pair(at, d, 0, .addi, .{ @backingInt(R32.ADDR16_HA), @backingInt(R32.ADDR16_LO) }, base, 0)
                else
                    try o.fromHere(at, d, base, 0);
                at = try o.pair(at, d, d, .lwz, .{ @backingInt(R32.GOT_TPREL16_HA), @backingInt(R32.GOT_TPREL16_LO) }, to, 0);
                at = try o.put(at, .{ .op = .add, .d = d, .a = d, .b = as.toc });
            },
        }
        if (how.isTable() and off != 0) {
            // As long as `ppc.Code.more` says.
            const hi = as.upper(off);
            const lo = ir.signExtend(off, 16);
            if (hi != 0) at = try o.put(at, .{ .op = .addis, .d = d, .a = d, .imm = hi });
            if (lo != 0) at = try o.put(at, .{ .op = .addi, .d = d, .a = d, .imm = lo });
        }
        if (at != r.at + r.size) return no("the size of an address");
    }
};

fn dataOf(sym: front.Sym) ?Mir.Target {
    return switch (sym) {
        .nav, .tls => |x| .{ .nav = x },
        .uav => |x| .{ .uav = x },
        .lazy => |x| .{ .lazy = .{ .kind = .const_data, .ty = x } },
        .lazy_code => |x| .{ .lazy = .{ .kind = .code, .ty = x } },
        .name, .breakpoint, .assembly, .cas16, .count, .guard, .pause, .prefetch, .vector => null,
    };
}

/// Relocations of a thread-local variable's offset, or of its place in the linker's table.
fn isThread(kind: u32, long: bool) bool {
    return switch (kind) {
        67, 69...73, 79...82, 87...90 => true,
        95...100 => long,
        else => false,
    };
}

fn finish(cx: *const front.Ctx, func: *const ir.Func, p: *ppc.Code, syms: []const front.Sym, texts: []const ?Text, naked: bool, toc: bool) Error!Mir {
    const gpa = cx.gpa;
    const long = is64(cx.target);
    // As much as it can be: an opposite branch over a long jump is the most.
    var most: usize = 0;
    var nrefs: usize = 0;
    for (p.m[0..p.n]) |m| switch (m.op) {
        .sym => {
            nrefs += 1;
            most += p.each_sym[m.aux] + 8;
        },
        .call, .tail => {
            nrefs += 1;
            most += p.each_call[m.aux];
        },
        else => most += 8,
    };
    const bytes = try gpa.alloc(u8, most);
    defer gpa.free(bytes);
    const refs = try gpa.alloc(ppc.Code.Ref, nrefs);
    defer gpa.free(refs);
    p.bytes = bytes;
    p.refs = refs;
    try p.finish();

    var o: Writer = .{ .gpa = gpa, .bytes = bytes[0..p.len], .big = p.big, .long = long };
    defer o.deinit();
    if (toc) {
        const base = try o.name(".TOC.", false, true);
        // From the start of the function, which is in r12.
        try o.reloc(o.half(), @backingInt(R.REL16_HA), base, o.half());
        try o.reloc(4 + o.half(), @backingInt(R.REL16_LO), base, 4 + @as(i64, o.half()));
    }
    for (refs[0..p.nr]) |*r| {
        const sym = syms[r.m.aux];
        if (r.m.op == .sym) {
            const to = switch (sym) {
                .name => |x| try o.name(x, false, false),
                else => dataOf(sym) orelse return no("address of something without one"),
            };
            try o.address(r, reach(cx, sym), to);
            continue;
        }
        const last = r.m.op == .tail;
        const room = long and leaves(cx, sym);
        switch (sym) {
            .nav => |x| try o.call(r.at, .{ .nav = x }, last, room),
            .lazy_code => |x| try o.call(r.at, .{ .lazy = .{ .kind = .code, .ty = x } }, last, room),
            .name => |x| try o.call(r.at, try o.name(x, false, false), last, room),
            // What stops for a debugger: trap.
            .breakpoint => o.word(r.at, 0x7fe0_0008),
            .assembly => {
                const t = &texts[r.m.aux].?;
                if (t.first and r.at != 0) return no("the function's own address in inline assembly that is not at its start");
                @memcpy(o.bytes[r.at..][0..t.bytes.len], t.bytes);
                for (t.fixes) |x| try o.reloc(r.at + x.at, x.kind, switch (x.target) {
                    .name => |y| try o.name(t.names[y.at..][0..y.len], y.weak, y.hidden),
                    .sym => |id| to: {
                        if (syms[id] == .tls and !isThread(x.kind, long)) return no("inline assembly: address of a thread-local variable");
                        break :to dataOf(syms[id]) orelse return no("symbol in inline assembly");
                    },
                }, x.off);
            },
            .guard => {
                var buf: [20]u8 = undefined;
                const text = stack_protector.code(cx.target, &buf) orelse return no("a guard value");
                @memcpy(o.bytes[r.at..][0..text.len], text);
            },
            .uav, .lazy, .tls, .cas16, .count, .pause, .prefetch => return no("call of data"),
            .vector => |x| o.word(r.at, x.word()),
        }
    }

    var marks: debug_lines.Marks = .{};
    defer marks.deinit(gpa);
    if (!cx.mod.strip) for (p.m[0..p.n], p.at[0..p.n]) |m, at| try marks.step(gpa, func, at, m.loc);
    const lines = try marks.finish(gpa, func, @intCast(o.bytes.len));
    errdefer gpa.free(lines);
    const frame = try gpa.alloc(ppc.Unwind, p.nu);
    errdefer gpa.free(frame);
    for (frame, p.unwind[0..p.nu]) |*to, x| to.* = .{ .at = p.at[x.at], .op = x.op };
    const own = try gpa.dupe(u8, o.bytes);
    errdefer gpa.free(own);
    const relocs = try o.relocs.toOwnedSlice(gpa);
    errdefer gpa.free(relocs);
    const names = try o.names.toOwnedSlice(gpa);
    errdefer gpa.free(names);
    return .{ .bytes = own, .relocs = relocs, .names = names, .frame = frame, .naked = naked, .toc = toc, .lines = lines };
}

/// Code the compiler makes from a type: the function that names the values of an enum. It takes
/// the value in r3 (32 bits: and r4) and gives back the name's address and length in r3 and r4, or
/// a null address. Only this module calls it: r2 is right already.
pub fn generateLazy(lf: *link.File, pt: Zcu.PerThread, lazy_sym: link.File.LazySymbol, atom_index: link.File.AtomId, w: *std.Io.Writer, debug_output: link.File.DebugInfoOutput) link.EmitError!void {
    const zcu = pt.zcu;
    const ty: Type = .fromInterned(lazy_sym.ty);
    if (lf.cast(.elf2) == null) return zcu.codegenFailType(lazy_sym.ty, "PowerPC: the linker {t} is not supported", .{lf.tag});
    if (ty.zigTypeTag(zcu) != .@"enum") return zcu.codegenFailType(lazy_sym.ty, "PowerPC: no code for {f}", .{ty.fmt(zcu)});
    var code = tagNames(pt, ty) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoSpace, error.Unsupported => return zcu.codegenFailType(lazy_sym.ty, "PowerPC: @tagName of {f}", .{ty.fmt(zcu)}),
    };
    defer code.deinit(zcu.gpa);
    try code.put(lf, pt, atom_index, w);
    // Nothing to say about its frame: it has none.
    _ = debug_output;
}
fn tagNames(pt: Zcu.PerThread, ty: Type) Error!Mir {
    const zcu = pt.zcu;
    const gpa = zcu.gpa;
    const ip = &zcu.intern_pool;
    const target = zcu.getTarget();
    const long = is64(target);
    const big = target.cpu.arch.endian() == .big;
    const fields = ty.enumFields(zcu);
    const info = ty.intInfo(zcu);
    if (info.bits > 64) return error.Unsupported;
    const width: u32 = @intCast(8 * ty.abiSize(zcu));
    // For each a constant (32 bits: two) that is compared and branched on, two results and a return.
    const room = fields.len * 20 + 8;
    const list = try gpa.alloc(M, room);
    defer gpa.free(list);
    const at = try gpa.alloc(u32, room + 1);
    defer gpa.free(at);
    const size = try gpa.alloc(u16, room);
    defer gpa.free(size);
    const labels = try gpa.alloc(u32, fields.len);
    defer gpa.free(labels);
    @memset(labels, none);
    const bytes = try gpa.alloc(u8, room * 8);
    defer gpa.free(bytes);
    const how: Reach = if (long) .toc else if (zcu.comp.config.pic) .relative else .absolute;
    var refs: [1]ppc.Code.Ref = undefined;
    var p: ppc.Code = .{
        .m = list,
        .at = at,
        .size = size,
        .labels = labels,
        .bytes = bytes,
        .refs = &refs,
        .big = big,
        .sym_size = how.size(),
    };
    var buf: [as.li_max]M = undefined;
    const names = 5;
    if (fields.len != 0) try p.inst(.{ .op = .sym, .d = names, .aux = 0 });
    var off: i64 = 0;
    for (0..fields.len) |k| {
        const x: i64 = switch (try codegen.lowerValue(pt, try pt.enumValueFieldIndex(ty, @intCast(k)), target)) {
            .immediate => |y| @bitCast(y),
            .undef, .none => 0,
            else => return error.Unsupported,
        };
        const v = if (width >= 64) x else if (info.signedness == .signed) ir.signExtend(x, width) else ir.zeroExtend(x, width);
        const halves: u32 = if (long) 1 else 2;
        for (0..halves) |h| {
            // The lower half first, which is in r4 where the upper one comes first in memory.
            const g: u8 = if (long) a0 else if ((h == 0) == big) a0 + 1 else a0;
            for (as.li(t1, if (long) v else if (h == 0) ir.signExtend(v, 32) else v >> 32, &buf)) |m| try p.inst(m);
            try p.inst(.{ .op = if (long) .cmpld else .cmplw, .a = g, .b = t1 });
            try p.inst(.{ .op = .bf, .a = as.eq, .aux = @intCast(k) });
        }
        for (as.li(a0, off, &buf)) |m| try p.inst(m);
        try p.inst(.{ .op = .add, .d = a0, .a = a0, .b = names });
        const len = fields.get(ip)[k].length(ip);
        for (as.li(a0 + 1, len, &buf)) |m| try p.inst(m);
        try p.inst(.{ .op = .blr });
        try p.label(@intCast(k));
        // The names stand in a row, each with a zero behind it.
        off += len + 1;
    }
    try p.inst(.{ .op = .addi, .d = a0 });
    try p.inst(.{ .op = .blr });
    try p.finish();

    var o: Writer = .{ .gpa = gpa, .bytes = bytes[0..p.len], .big = big, .long = long };
    defer o.deinit();
    for (refs[0..p.nr]) |*r| try o.address(r, how, .{ .lazy = .{ .kind = .const_data, .ty = ty.toIntern() } });
    const own = try gpa.dupe(u8, o.bytes);
    errdefer gpa.free(own);
    const relocs = try o.relocs.toOwnedSlice(gpa);
    errdefer gpa.free(relocs);
    return .{ .bytes = own, .relocs = relocs, .names = try o.names.toOwnedSlice(gpa), .frame = &.{}, .naked = false, .toc = false, .lines = &.{} };
}
