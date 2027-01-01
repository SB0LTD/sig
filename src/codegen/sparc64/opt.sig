//! SPARC, in every mode of optimization: V9, and with addresses of 32 bits V8 and what
//! V9 processors do for such programs (V8+):
//! the machine code of zpm's optimizer (`sig_opt`) and where its addresses go. The translation to
//! the optimizer's form is ../opt.sig; zpm's assembler reads inline assembly.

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
const link = @import("../../link.sig");
const Mir = @import("Mir.sig");

const ir = opt.ir;
const z = opt.sparc64;
const as = z.as;
const M = as.M;
const Ty = ir.Ty;
const none = ir.none;
const no = front.no;
const Error = front.Error;

/// Arguments: %o0 to %o5, in its caller's names. Results: %o0 and %o1, and in functions of C
/// also %o2 and %o3.
const a0 = as.o0;
/// The generator leaves it to the sequences below.
const t1 = 5;
const g7 = 7;
/// Has the address of the error return trace on the way into a function.
const trace_reg = 3;

fn modelOf(target: *const std.Target) z.Model {
    if (target.cpu.arch == .sparc64) return .v9;
    return if (target.cpu.has(.sparc, .v9)) .v8plus else .v8;
}

/// Floats have registers.
fn hasFloats(target: *const std.Target) bool {
    return target.cpu.has(.sparc, .fpu) and target.abi.float() != .soft;
}

fn context(pt: Zcu.PerThread, mod: *const Module, func_ty: InternPool.Index, air: Air, liveness: Air.Liveness) front.Ctx {
    const target = &mod.resolved_target.result;
    const model = modelOf(target);
    const float = hasFloats(target);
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
            .round = false,
            .fma = float and model != .v8 and target.cpu.has(.sparc, .fmaf),
            .sqrt = float,
            .float = float,
            .double = float,
            // In a few instructions where the processor has none.
            .clz = true,
            .ctz = true,
            .popcnt = true,
            .strict = true,
            // V8 can only exchange a word. LEON processors have V9's instruction.
            .locks = model == .v8 and !target.cpu.has(.sparc, .hasleoncasa),
        },
        .arch = .{ .sparc64 = .{ .model = model, .float = float } },
        .registers = if (float) &registers else &soft_registers,
        .va_list = .{ .kind = .pointer, .max_align = if (model == .v9) 16 else 4 },
        .tail = ir.Loc.gp(z.target),
        .trace = .{ .loc = ir.Loc.gp(trace_reg) },
    };
}
/// What no function can be made without, or null.
fn missing(mod: *const Module) ?[]const u8 {
    const target = &mod.resolved_target.result;
    if (target.ofmt != .elf) return "this object format";
    if (target.cpu.arch == .sparc) {
        if (!target.cpu.has(.sparc, .v8) or target.cpu.has(.sparc, .soft_mul_div)) return "a processor before V8 (-mcpu=v8, leon3, v9 or one like them)";
        if (target.cpu.hasAny(.sparc, &.{
            .insertnopload, .fixallfdivsqrt, .no_fmuls,   .fix_tn0009,
            .fix_tn0010,    .fix_tn0011,     .fix_tn0012, .fix_tn0013,
        })) return "a processor whose faults the compiler has to work around";
    }
    return switch (mod.code_model) {
        // Everything below 4 GB, or not further from the code than 2 GB.
        .default, .small, .medium => null,
        else => "this code model",
    };
}

/// The function's code. There is no other way: what cannot be translated is an error.
pub fn generate(lf: *link.File, pt: Zcu.PerThread, func_index: InternPool.Index, air: *const Air, liveness: *const ?Air.Liveness) codegen.Error!Mir {
    const zcu = pt.zcu;
    const func = zcu.funcInfo(func_index);
    const mod = zcu.navFileScope(func.owner_nav).mod.?;
    if (lf.cast(.elf2) == null) return zcu.codegenFail(func.owner_nav, "SPARC: the linker {t} is not supported", .{lf.tag});
    if (missing(mod)) |x| return zcu.codegenFail(func.owner_nav, "SPARC: {s} not supported", .{x});
    var cx = context(pt, mod, func.ty, air.*, liveness.*.?);
    var out: Mir = undefined;
    front.why = "too large";
    if (try front.driveVars(&cx, &func, Job{ .cx = &cx, .func = &func, .out = &out })) return out;
    return zcu.codegenFail(func.owner_nav, "SPARC: not supported: {s}", .{front.why});
}

/// For `front.Inliner`: a function that is not being generated yet.
pub fn summarize(pt: Zcu.PerThread, func_index: InternPool.Index, air: Air, liveness: Air.Liveness, job: front.Inliner.Kept.Job) Error!void {
    const zcu = pt.zcu;
    const func = zcu.funcInfo(func_index);
    const mod = zcu.navFileScope(func.owner_nav).mod.?;
    const cx = context(pt, mod, func.ty, air, liveness);
    return job.run(&cx);
}

/// With 32 bits the convention of the older ABI: arguments are words, the first six in %o0 to %o5,
/// the others in a row behind the stack pointer, where all have a place. Two words may be parted
/// there. Floats are in general registers, structures and floats of 128 bits in memory. A function
/// that gives one of these back finds the address below the arguments, and its caller has one more
/// word behind the call.
///
/// The convention of the SPARC V9 ABI: every argument has a place of 8 bytes in a row, or two at an
/// even one. The first six stand for %o0 to %o5, the first sixteen for the doubles %d0 to %d30,
/// and all have memory behind the stack pointer. The compiler's own convention counts general and
/// floating-point registers apart.
pub const Abi = struct {
    model: z.Model,
    /// Floats have registers. Without them they are numbers of the same size.
    float: bool,

    const State = struct {
        /// Bytes of a register.
        w: u32,
        gp: u8 = 0,
        fp: u8 = 0,
        stack: u32 = 0,
        most: u8 = 6,

        fn general(s: *State) u32 {
            if (s.gp < s.most) {
                s.gp += 1;
                return ir.Loc.gp(a0 + s.gp - 1);
            }
            return s.memory();
        }
        /// 64 bits in registers of 32.
        fn pair(s: *State) u32 {
            if (s.gp + 2 <= s.most) {
                s.gp += 2;
                return ir.Loc.gp(a0 + s.gp - 2);
            }
            return s.eight();
        }
        fn float(s: *State, ty: Ty) u32 {
            if (s.fp < 8) {
                s.fp += 1;
                return ir.Loc.sse(s.fp - 1);
            }
            return if (ty == .f64) s.eight() else s.memory();
        }
        fn memory(s: *State) u32 {
            s.stack += s.w;
            return ir.Loc.stack(s.stack - s.w);
        }
        /// With 32 bits they begin 92 bytes behind the stack pointer: 4 more make a multiple of 8.
        fn eight(s: *State) u32 {
            if (s.w == 4) s.stack = std.mem.alignForward(u32, s.stack + 4, 8) - 4;
            s.stack += 8;
            return ir.Loc.stack(s.stack - 8);
        }
    };

    fn small(x: Abi) bool {
        return x.model != .v9;
    }
    pub fn convention(x: Abi, b: *front.Build, info: InternPool.Key.FuncType, more: []const Type, out: *front.Conv) Error!void {
        const zcu = b.cg.pt.zcu;
        const ret: Type = .fromInterned(info.return_type);
        const some = !ret.isNoReturn(zcu) and ret.hasRuntimeBits(zcu);
        const types = info.param_types.get(&zcu.intern_pool);
        out.stack_align = if (x.small()) 8 else 16;
        if (info.cc == .auto) {
            const w: u32 = b.ptr.size();
            var s: State = .{ .w = w };
            if (some) {
                if (b.tySize(ret) > 2 * w) {
                    out.ret = .{ .memory = .{ .in = s.general() } };
                } else {
                    var r: State = .{ .w = w, .most = 2 };
                    out.ret = .{ .value = try own(b, ret, &r) };
                    if (r.stack != 0) return no("return place");
                }
            }
            for (types, out.args[0..types.len]) |t, *o| {
                const ty: Type = .fromInterned(t);
                if (ty.hasRuntimeBits(zcu)) o.* = try own(b, ty, &s);
            }
            out.stack = s.stack;
            return;
        }
        if (x.small()) return conventionV8(b, info, more, out);
        // The number of the next place.
        var at: u32 = 0;
        if (some) {
            const back = if (vector_calls.isVector(b, ret)) try vector_calls.result(b, ret, .sparcv9) else null;
            if (back) |r| {
                out.ret = .{ .value = r };
            } else if (vector_calls.isVector(b, ret) or b.tySize(ret) > 32) {
                // The address comes back as well.
                out.ret = .{ .memory = .{ .in = place(0), .out = place(0) } };
                at = 1;
            } else {
                var n: u32 = 0;
                out.ret = .{ .value = try passed(b, ret, &n, .result) };
            }
        }
        for (types, out.args[0..types.len]) |t, *o| {
            const ty: Type = .fromInterned(t);
            if (ty.hasRuntimeBits(zcu)) o.* = try passed(b, ty, &at, .named);
        }
        if (info.is_var_args) out.va = .{
            .stack = 176,
            .named = (at -| 6) * 8,
            .gp = .{ .regs = &.{ 8, 9, 10, 11, 12, 13 }, .used = @min(at, 6) },
            .sse = .{ .regs = &.{}, .used = 0 },
            .home = .prologue,
        };
        for (more, out.args[types.len..][0..more.len]) |ty, *o| {
            if (ty.hasRuntimeBits(zcu)) o.* = try passed(b, ty, &at, .variable);
        }
        out.stack = (at -| 6) * 8;
    }
    /// Where place `n` is for what does not go to a floating-point register.
    fn place(n: u32) u32 {
        return if (n < 6) ir.Loc.gp(@intCast(a0 + n)) else ir.Loc.stack((n - 6) * 8);
    }

    fn conventionV8(b: *front.Build, info: InternPool.Key.FuncType, more: []const Type, out: *front.Conv) Error!void {
        const zcu = b.cg.pt.zcu;
        const ret: Type = .fromInterned(info.return_type);
        const types = info.param_types.get(&zcu.intern_pool);
        if (!ret.isNoReturn(zcu) and ret.hasRuntimeBits(zcu)) {
            const size = b.tySize(ret);
            const back = if (vector_calls.isVector(b, ret)) try vector_calls.result(b, ret, .sparcv8) else null;
            if (back) |v| {
                out.ret = .{ .value = v };
            } else if (vector_calls.isVector(b, ret) or isAggregate(b, ret) or size > 8) {
                out.ret = .{ .memory = .{ .in = ir.Loc.stack(z.hidden), .out = ir.Loc.gp(a0) } };
                // The word says how large it is, the lower 12 bits of that. It is never no word.
                const low: u32 = @intCast(size & 0xfff);
                out.pop = if (low == 0) 0x1000 else low;
            } else {
                var r: front.Passed = .{ .extend = true };
                if (b.cg.can.float and ret.isRuntimeFloat() and size >= 4) {
                    // %f0, or %f0 and %f1.
                    if (size == 4) try r.pieces.add(ir.Loc.sse(16), 0, .f32) else try r.pieces.add(ir.Loc.sse(0), 0, .f64);
                } else try r.pieces.add(ir.Loc.gp(a0), 0, if (size > 4) .i64 else .i32);
                out.ret = .{ .value = r };
            }
        }
        // The number of the next word.
        var at: u32 = 0;
        for (types, out.args[0..types.len]) |t, *o| {
            const ty: Type = .fromInterned(t);
            if (ty.hasRuntimeBits(zcu)) o.* = try passedV8(b, ty, &at);
        }
        if (info.is_var_args) out.va = .{
            .stack = 92,
            .named = (at -| 6) * 4,
            .gp = .{ .regs = &.{ 8, 9, 10, 11, 12, 13 }, .used = @min(at, 6) },
            .home = .prologue,
        };
        for (more, out.args[types.len..][0..more.len]) |ty, *o| {
            if (ty.hasRuntimeBits(zcu)) o.* = try passedV8(b, ty, &at);
        }
        out.stack = (at -| 6) * 4;
    }
    fn passedV8(b: *front.Build, ty: Type, at: *u32) Error!front.Passed {
        const zcu = b.cg.pt.zcu;
        if (ty.zigTypeTag(zcu) == .vector) return vector(b, ty, at, .sparcv8, true);
        var r: front.Passed = .{ .extend = true };
        const size = b.tySize(ty);
        const n = at.*;
        if (isAggregate(b, ty) or size > 8) {
            r.by_ref = true;
            r.extend = false;
            try r.pieces.add(word(n), 0, .i32);
            at.* += 1;
        } else if (size > 4) {
            const float = b.cg.can.float and ty.isRuntimeFloat();
            if (n + 2 <= 6) {
                try r.pieces.add(word(n), 0, if (float) .f64 else .i64);
            } else if (n >= 6 and !float) {
                try r.pieces.add(word(n), 0, .i64);
            } else {
                // One in %o5 and one behind it, or a float where no instruction reaches 8 bytes.
                try r.pieces.add(word(n), 0, .i32);
                try r.pieces.add(word(n + 1), 4, .i32);
            }
            at.* += 2;
        } else {
            try r.pieces.add(word(n), 0, .i32);
            at.* += 1;
        }
        return r;
    }
    fn word(n: u32) u32 {
        return if (n < 6) ir.Loc.gp(@intCast(a0 + n)) else ir.Loc.stack((n - 6) * 4);
    }
    fn isAggregate(b: *front.Build, ty: Type) bool {
        const zcu = b.cg.pt.zcu;
        return switch (ty.zigTypeTag(zcu)) {
            .@"struct", .@"union" => ty.containerLayout(zcu) != .@"bitpack",
            .array => true,
            else => false,
        };
    }

    fn vector(b: *front.Build, ty: Type, at: *u32, abi: vector_calls.cabi.Abi, named: bool) Error!front.Passed {
        var t = vector_calls.start(b, abi, false);
        t.gp = at.*;
        defer at.* = t.gp;
        return vector_calls.argument(b, ty, &t, named);
    }

    const Use = enum { named, variable, result };
    /// What a function of C gets or gives back, from place `at` on.
    fn passed(b: *front.Build, ty: Type, at: *u32, use: Use) Error!front.Passed {
        const zcu = b.cg.pt.zcu;
        var r: front.Passed = .{ .extend = true };
        const size = b.tySize(ty);
        const tag = ty.zigTypeTag(zcu);
        if (tag == .vector) return vector(b, ty, at, .sparcv9, use != .variable);
        if (use != .result and size > 16) {
            r.by_ref = true;
            try r.pieces.add(place(at.*), 0, .i64);
            at.* += 1;
            return r;
        }
        // Two places at a time for what wants to be at a multiple of 16.
        if (ty.abiAlignment(zcu).compare(.gte, .@"16")) at.* = std.mem.alignForward(u32, at.*, 2);
        const first = at.*;
        at.* += @intCast(std.math.divCeil(u64, size, 8) catch unreachable);
        if (tag == .float and b.cg.can.float) {
            const bits = ty.floatBits(b.cg.target);
            switch (bits) {
                32 => if (use == .result) {
                    // %f0, the first half.
                    try r.pieces.add(ir.Loc.sse(16), 0, .f32);
                } else if (use == .named and first < 16) {
                    try r.pieces.add(ir.Loc.sse(@intCast(first)), 0, .f32);
                } else try r.pieces.add(place(first), 0, if (first < 6) .i64 else .f32),
                64, 128 => for (0..bits / 64) |k| {
                    const n = first + @as(u32, @intCast(k));
                    if (use != .variable and n < 16) {
                        try r.pieces.add(ir.Loc.sse(@intCast(n)), 8 * k, .f64);
                    } else try r.pieces.add(place(n), 8 * k, if (n < 6) .i64 else .f64);
                },
                // C has no type for them: the bits, as a number.
                16 => try r.pieces.add(place(first), 0, .i64),
                else => for (0..2) |k| try r.pieces.add(place(first + @as(u32, @intCast(k))), 8 * k, .i64),
            }
            return r;
        }
        if (!isAggregate(b, ty)) {
            // A number fills its register, two of them if it is large.
            if (size <= 8) {
                if (!std.math.isPowerOfTwo(size)) return no("the size of a value in a function of the C convention");
                try r.pieces.add(place(first), 0, whole(b, ty, Ty.int(@intCast(size))));
            } else if (size > 16) {
                return no("the size of a value in a function of the C convention");
            } else for (0..2) |k| try r.pieces.add(place(first + @as(u32, @intCast(k))), 8 * k, .i64);
            return r;
        }
        // As in memory, floats in their own registers.
        r.pieces.left = true;
        var parts: [4]Part = @splat(.{});
        if (use != .variable and b.cg.can.float) try gather(b, ty, 0, &parts);
        for (parts[0..@intCast(at.* - first)], 0..) |x, k| {
            const n = first + @as(u32, @intCast(k));
            if (n >= 16 or !(x.double or x.first or x.second)) {
                try r.pieces.add(place(n), 8 * k, .i64);
                continue;
            }
            // The whole of it goes first: from its bytes only those without a float are looked at.
            if (x.other) try r.pieces.add(place(n), 8 * k, .i64);
            if (x.double or (x.first and x.second)) {
                try r.pieces.add(ir.Loc.sse(@intCast(n)), 8 * k, .f64);
            } else if (x.first) {
                try r.pieces.add(ir.Loc.sse(@intCast(16 + n)), 8 * k, .f32);
            } else try r.pieces.add(ir.Loc.sse(@intCast(n)), 8 * k + 4, .f32);
        }
        return r;
    }
    /// What there is in 8 bytes of a struct.
    const Part = struct { double: bool = false, first: bool = false, second: bool = false, other: bool = false };
    fn gather(b: *front.Build, ty: Type, off: u64, parts: *[4]Part) Error!void {
        const zcu = b.cg.pt.zcu;
        const size = b.tySize(ty);
        if (size == 0) return;
        switch (ty.zigTypeTag(zcu)) {
            .float => switch (ty.floatBits(b.cg.target)) {
                32 => if (off % 4 == 0) {
                    if (off % 8 == 0) parts[@intCast(off / 8)].first = true else parts[@intCast(off / 8)].second = true;
                    return;
                },
                64, 128 => |bits| if (off % 8 == 0) {
                    for (0..bits / 64) |k| parts[@intCast((off / 8) + k)].double = true;
                    return;
                },
                else => {},
            },
            .@"struct" => if (ty.containerLayout(zcu) != .@"bitpack") {
                for (0..ty.structFieldCount(zcu)) |i| {
                    if (ty.structFieldIsComptime(i, zcu)) continue;
                    try gather(b, ty.fieldType(i, zcu), off + ty.structFieldOffset(i, zcu), parts);
                }
                return;
            },
            .vector => return no("a vector in a function of the C convention"),
            else => {},
        }
        for (@intCast(off / 8)..@intCast(((off + size - 1) / 8) + 1)) |k| parts[k].other = true;
    }

    /// The compiler's own convention: each part as it is.
    fn own(b: *front.Build, ty: Type, s: *State) Error!front.Passed {
        var r: front.Passed = .{ .extend = true };
        const size = b.tySize(ty);
        const wt = Ty.int(s.w);
        if (size > 2 * s.w) {
            r.by_ref = true;
            try r.pieces.add(s.general(), 0, wt);
            return r;
        }
        if (b.flat(ty)) |fl| if (fl.n != 0 and fl.n <= 2) {
            for (fl.ty[0..fl.n], fl.off[0..fl.n]) |t, off| {
                if (t.isVec()) return no("a vector as an argument");
                if (t.isSse()) {
                    try r.pieces.add(s.float(t), off, t);
                } else if (t == .i64) {
                    try r.pieces.add(if (s.w == 4) s.pair() else s.general(), off, t);
                } else try r.pieces.add(s.general(), off, whole(b, ty, t));
            }
            return r;
        };
        if (size <= s.w) switch (size) {
            1, 2, 4, 8 => return addOne(&r, s, @intCast(size)),
            else => {},
        };
        // Whole registers, from a copy.
        r.pieces.left = true;
        var off: u32 = 0;
        while (off < size) : (off += s.w) try r.pieces.add(s.general(), off, wt);
        return r;
    }
    fn addOne(r: *front.Passed, s: *State, size: u32) Error!front.Passed {
        try r.pieces.add(s.general(), 0, Ty.int(size));
        return r.*;
    }
    /// The one part of a value fills its register.
    fn whole(b: *front.Build, ty: Type, t: Ty) Ty {
        const fl = b.flat(ty) orelse return t;
        return if (fl.n == 1 and !fl.ty[0].isSse()) b.ptr else t;
    }

    pub fn clobbers(x: Abi) front.Clobbers {
        // %g1 to %g5, %o0 to %o5, %o7; all floats.
        return .{ .gp = 0xbf3e, .sse = if (x.float) 0xffff else 0 };
    }
};

/// Only memcpy, memmove and memset: words, and nothing comes back but an address.
pub fn library(target: *const std.Target, locs: []u32) front.Library {
    for (locs, 0..) |*l, i| l.* = ir.Loc.gp(@intCast(a0 + i));
    return .{ .cc = if (target.cpu.arch == .sparc64) .sparc64_sysv else .sparc_sysv, .first = a0, .second = a0 + 1, .stack = 0 };
}
/// Where a function that names enum values takes the value, always of 64 bits, and gives back the
/// slice.
pub fn nameRegs(in: *[1]u32) [2]u32 {
    in[0] = ir.Loc.gp(a0);
    return .{ ir.Loc.gp(a0), ir.Loc.gp(a0 + 1) };
}

/// What the library does for a processor of 32 bits with numbers of 64: the upper half comes first,
/// and nothing is skipped to put it in an even register.
fn halvesOf(b: *front.Build, abi: Abi) Error!ir.Halves {
    const S = struct {
        b: *front.Build,
        fn helper(s: @This(), name: []const u8, places: []const u8, back: bool) Error!ir.Halves.Helper {
            var args: [6]u32 = @splat(none);
            for (places, args[0..places.len]) |n, *o| o.* = ir.Loc.gp(a0 + n);
            return .{
                .sym = try s.b.number(.{ .name = name }),
                .args = args,
                .ret = if (back) .{ ir.Loc.gp(a0 + 1), ir.Loc.gp(a0) } else @splat(none),
            };
        }
    };
    const s: S = .{ .b = b };
    const c = abi.clobbers();
    const two = [_]u8{ 1, 0, 3, 2 };
    // An address, a number, the order.
    const value = [_]u8{ 0, 2, 1, 3 };
    return .{
        .pack = true,
        .gp_clobber = c.gp,
        .sse_clobber = c.sse,
        .udiv = try s.helper("__udivdi3", &two, true),
        .sdiv = try s.helper("__divdi3", &two, true),
        .urem = try s.helper("__umoddi3", &two, true),
        .srem = try s.helper("__moddi3", &two, true),
        .from_f32 = if (abi.float) try s.helper("__fixsfdi", &.{0}, true) else .{},
        .from_f64 = if (abi.float) try s.helper("__fixdfdi", &.{0}, true) else .{},
        .load = try s.helper("__atomic_load_8", &.{ 0, 1 }, true),
        .store = try s.helper("__atomic_store_8", &value, false),
        .swap = try s.helper("__atomic_exchange_8", &value, true),
        .fetchadd = try s.helper("__atomic_fetch_add_8", &value, true),
        .cas = try s.helper("__atomic_compare_exchange_8", &.{ 0, 1, 3, 2, 4, 5 }, false),
    };
}

const soft_registers: front.AsmRegisters = without: {
    var r = registers;
    r.sse = &.{};
    break :without r;
};
const registers: front.AsmRegisters = .{
    .find = &find,
    // %o0 to %o4 and %g2 to %g4 first, then what a window gives.
    .gp = &.{ 12, 11, 10, 9, 8, 4, 3, 2, 13, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29 },
    .sse = &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14 },
    .general = "r",
    .memory = true,
    .saves = true,
};
fn find(name: []const u8) ?u32 {
    const x = if (name.len != 0 and name[0] == '%') name[1..] else name;
    for (gp_names, 0..) |y, n| if (std.mem.eql(u8, x, y)) return ir.Loc.gp(@intCast(n));
    if (std.mem.eql(u8, x, "sp")) return ir.Loc.gp(as.sp);
    if (std.mem.eql(u8, x, "fp")) return ir.Loc.gp(as.fp);
    if (x.len < 2 or x.len > 3 or x[1] == '+') return null;
    const n = std.fmt.parseInt(u8, x[1..], 10) catch return null;
    return switch (x[0]) {
        'r' => if (n < 32) ir.Loc.gp(n) else null,
        // Any part of it stands for the double.
        'f' => if (n < 64) ir.Loc.sse(n / 2) else null,
        'd' => if (n < 64 and n % 2 == 0) ir.Loc.sse(n / 2) else null,
        else => null,
    };
}
const gp_names = [32][]const u8{
    "g0", "g1", "g2", "g3", "g4", "g5", "g6", "g7", "o0", "o1", "o2", "o3", "o4", "o5", "o6", "o7",
    "l0", "l1", "l2", "l3", "l4", "l5", "l6", "l7", "i0", "i1", "i2", "i3", "i4", "i5", "i6", "i7",
};
const fp_names = blk: {
    @setEvalBranchQuota(20_000);
    var names: [64][]const u8 = undefined;
    for (&names, 0..) |*x, n| x.* = std.fmt.comptimePrint("f{d}", .{n});
    break :blk names;
};
/// A value of 32 bits is in the second half of its double, which only the first sixteen have.
fn nameOf(loc: u32, ty: Ty) Error![]const u8 {
    const l: ir.Loc = @bitCast(loc);
    if (l.kind != .sse) return gp_names[l.n];
    const n = @as(u32, l.n) * 2;
    if (ty == .f32 or ty == .i32) return if (n < 32) fp_names[n + 1] else no("operand of inline assembly");
    return fp_names[n];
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
        const cpu = &cx.target.cpu;
        const model = cx.arch.sparc64.model;
        var s: ir.Scratch = .{ .mem = mem };
        var f: ir.Func = undefined;
        var b = try front.start(cx, &s, &f, insts);
        try checkAssembly(&f, b.syms[0..b.nsym], b.cc == .naked);
        if (zcu.inliner) |*in| try in.run(&b, j.func.owner_nav, &s);
        const halves: ir.Halves = if (model == .v9) .{} else try halvesOf(&b, cx.arch.sparc64);
        if (model != .v9) f.halves = &halves;
        front.why = "optimization";
        try opt.optimize(&f, &s, .{ .off = front.passesOff(zcu.comp) });

        const syms = b.syms[0..b.nsym];
        const each_sym = try gpa.alloc(u16, syms.len);
        defer gpa.free(each_sym);
        const apart = try gpa.alloc(bool, syms.len);
        defer gpa.free(apart);
        const texts = try gpa.alloc(?Text, syms.len);
        @memset(texts, null);
        defer {
            for (texts) |*x| if (x.*) |*t| t.deinit(gpa);
            gpa.free(texts);
        }
        for (syms, each_sym, apart, texts) |x, *n, *far, *t| {
            const how = reach(cx, x);
            n.* = how.size(model);
            far.* = how == .table or how == .thread_table;
            if (x == .assembly) t.* = try assemble(cx, x.assembly, syms);
        }

        front.why = "SPARC";
        // Its instructions and the constants, addresses and copies between them.
        const room = @as(usize, insts) * 6 + 1000;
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
        const unwind = try gpa.alloc(z.Unwind, room);
        defer gpa.free(unwind);
        var sink: Sink = .{ .code = .{
            .m = list,
            .at = at,
            .size = size,
            .labels = labels,
            .bytes = &.{},
            .refs = &.{},
            .each_sym = each_sym,
            .apart = apart,
            .unwind = unwind,
        }, .syms = syms, .texts = texts };
        // Four bytes each.
        for (0..cx.mod.patchable_function_entry) |_| try sink.inst(.{ .op = .nop, .keep = true });
        const cc = cx.fn_type.fnCallingConvention(zcu);
        try z.generate(&f, &s, .{
            .model = model,
            .leon = cpu.has(.sparc, .hasleoncasa),
            .structure = model != .v9 and cc != .auto and cc != .naked and b.ret == .memory,
            .popc = model != .v8 and cpu.has(.sparc, .popc),
            .fmaf = model != .v8 and cpu.has(.sparc, .fmaf),
            .vis3 = model != .v8 and cpu.has(.sparc, .vis3),
            .frame = cc != .naked and !cx.mod.omit_frame_pointer,
            .varargs = zcu.typeToFunc(cx.fn_type).?.is_var_args,
            .naked = cc == .naked,
            .probe = cx.mod.stack_check,
        }, &sink);
        front.why = "a far jump";
        var vars = try debug_vars.collect(cx.gpa, &f, b.vars[0..b.nvar]);
        errdefer vars.deinit(cx.gpa);
        j.out.* = try finish(cx, &f, &sink.code, syms, texts, cc == .naked);
        j.out.vars = vars;
    }
};

/// Whether the assembly of symbol `sym` only gives back what is in `loc`.
fn onlyResult(f: *const ir.Func, sym: u32, loc: u32) bool {
    for (f.insts[0..f.n], 0..) |*i, v| if (i.op == .call and i.aux == sym) {
        const c = f.call(@intCast(v));
        for (0..c.nargs) |k| if (f.args(@intCast(v))[2 * k + 1] == loc) return false;
        if (c.ret[0] != loc and c.ret[1] != loc) return false;
    };
    return true;
}
/// Operands in registers that have a purpose of their own.
fn checkAssembly(f: *const ir.Func, syms: []const front.Sym, naked: bool) Error!void {
    if (naked) return;
    for (syms, 0..) |x, k| if (x == .assembly) for (x.assembly.places) |p| if (p == .reg) switch (number(p.reg.loc)) {
        // Their value can be read.
        6, g7, as.sp, as.o7, as.fp, as.i7_ => if (p.reg.mem or !onlyResult(f, @intCast(k), p.reg.loc)) {
            return no("operand of inline assembly in a register with a purpose of its own");
        },
        0, t1, as.vec + 15 => return no("operand of inline assembly in a register with a purpose of its own"),
        else => {},
    };
    for (f.insts[0..f.n], 0..) |*i, v| if (i.op == .call and i.aux != none and syms[i.aux] == .assembly) {
        const c = f.call(@intCast(v));
        const own_ = (1 << as.fp) | (1 << as.sp) | (1 << as.i7_);
        // A result counts as changed, but one of these is only read.
        for (c.ret) |r| if (r != none and number(r) < 32) {
            c.gp_clobber &= ~(@as(u32, own_) & (@as(u32, 1) << @intCast(number(r))));
        };
        if (c.gp_clobber & own_ != 0) return no("inline assembly that changes %sp, %fp or %i7");
    };
}

/// Inline assembly as machine code.
const Text = struct {
    bytes: []u8,
    fixes: []Fix,
    names: []u8,

    const Fix = struct {
        at: u32,
        kind: elf.R_SPARC,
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

fn assemble(cx: *const front.Ctx, a: *const front.Assembly, syms: []const front.Sym) Error!Text {
    const gpa = cx.gpa;
    const x = cx.air.unwrapAsm(a.inst);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The unwind tables know the frame already; a naked function is where a backtrace ends.
    const source = try arena.dupe(u8, x.source);
    var start: usize = 0;
    while (start < source.len) {
        const end = std.mem.findScalarPos(u8, source, start, '\n') orelse source.len;
        const line = source[start..end];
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
            .i64 => .stx,
            .f32 => .st,
            .f64 => .std,
            else => return no("outputs of inline assembly"),
        }, .d = number(p.reg.loc), .a = number(a.save_at), .imm = off };
        nt += 1;
    };
    // Without a text it is a barrier for the compiler.
    if (std.mem.trim(u8, source, " \t\r\n;").len == 0 and nt == 0) return .{ .bytes = &.{}, .fixes = &.{}, .names = &.{} };
    if (comptime !assembler.have) return no("inline assembly (this compiler was built without zpm's assembler)");

    const operands = try arena.alloc(assembler.lib.inline_asm.Operand, a.places.len);
    var n: usize = 0;
    for (0..2) |inputs| {
        var it = if (inputs == 1) x.iterateInputs() else x.iterateOutputs();
        while (it.next()) |o| : (n += 1) operands[n] = .{ .name = o.name, .value = switch (a.places[n]) {
            .reg => |r| if (r.mem) .{ .mem = .{ .base = try nameOf(r.loc, .i64) } } else .{ .reg = try nameOf(r.loc, r.ty) },
            .imm => |v| .{ .imm = v },
            .sym => |v| .{ .symbol = .{ .name = try arena.print(prefix ++ "{d}", .{v.id}), .addend = v.off } },
        } };
    }
    var code = assembler.inlined(gpa, source, operands[0..n], assembler.targetOf(cx.target) orelse return no("inline assembly"), &message) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Refused => return no(message.text()),
    };
    defer code.deinit(gpa);
    const out = &code.out;
    const main: []const u8 = if (out.sections.len == 0) &.{} else out.sections[0].bytes;
    if (main.len % 4 != 0) return no("inline assembly of an odd length");

    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(gpa);
    try bytes.appendSlice(gpa, main);
    for (tail[0..nt]) |m| {
        const w = as.encode(m) catch return no("outputs of inline assembly");
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, w, .big);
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
        const kind: elf.R_SPARC = @fromBackingInt(r.kind);
        try fixes.append(gpa, .{ .at = @intCast(r.offset), .kind = kind, .off = r.addend, .target = target: {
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
    const own = try bytes.toOwnedSlice(gpa);
    errdefer gpa.free(own);
    const own_fixes = try fixes.toOwnedSlice(gpa);
    errdefer gpa.free(own_fixes);
    return .{ .bytes = own, .fixes = own_fixes, .names = try names.toOwnedSlice(gpa) };
}

/// How code finds the address of a symbol.
const Reach = enum {
    /// Everything is below 4 GB.
    absolute,
    /// From the program counter, not further than 2 GB.
    relative,
    /// From the linker's table, which is found like that.
    table,
    /// A known distance from the thread pointer.
    thread,
    /// The same with the distance in the linker's table.
    thread_table,

    /// Of the code of `Writer.address`, without what `z.Code.behind` adds.
    fn size(how: Reach, model: z.Model) u16 {
        const near: u16 = switch (model) {
            .v9 => 20,
            .v8plus => 16,
            .v8 => 24,
        };
        return switch (how) {
            .absolute => 8,
            .relative => near,
            .table => near + 12,
            .thread => 12,
            .thread_table => near + 16,
        };
    }
};
fn reach(cx: *const front.Ctx, sym: front.Sym) Reach {
    const zcu = cx.pt.zcu;
    const ip = &zcu.intern_pool;
    const config = &zcu.comp.config;
    switch (sym) {
        .tls => |nav| return if (ip.getNav(nav).getExtern(ip) != null or (config.pic and config.output_mode != .Exe)) .thread_table else .thread,
        .nav => |nav| if (ip.getNav(nav).getExtern(ip) != null) return .table,
        // A variable of C's library may be in another file.
        .name => return .table,
        else => {},
    }
    return if (config.pic) .relative else .absolute;
}

/// Inline assembly has more than the one instruction that a call is: words that nobody moves,
/// which `finish` puts the text over.
const Sink = struct {
    code: z.Code,
    syms: []const front.Sym,
    texts: []const ?Text,
    /// The place behind the last text is still to come: no instruction waits for it.
    skip: bool = false,
    /// A jump to another function that waits for what stands behind it.
    last: ?M = null,

    pub fn label(s: *Sink, b: ir.B) Error!void {
        return s.code.label(b);
    }
    pub fn frame(s: *Sink, op: z.Unwind.Op) Error!void {
        return s.code.frame(op);
    }
    pub fn inst(s: *Sink, m: M) Error!void {
        if (s.skip) {
            s.skip = false;
            if (m.op == .nop) return;
        }
        if (s.last) |x| {
            // A plain jump does not reach far. A call does, and the way back it leaves is not the
            // one that the other function needs.
            s.last = null;
            if (m.op != .nop) try s.code.inst(m);
            try s.code.inst(.{ .op = .@"or", .d = 1, .a = 0, .b = as.o7, .keep = true, .loc = x.loc });
            try s.code.inst(x);
            return s.code.inst(.{ .op = .@"or", .d = as.o7, .a = 0, .b = 1, .keep = true, .loc = x.loc });
        }
        if (m.op != .call and m.op != .tail) return s.code.inst(m);
        if (m.aux == none) return s.code.inst(m);
        switch (s.syms[m.aux]) {
            .assembly => {
                if (m.op == .tail) return no("a jump to inline assembly");
                const n = s.texts[m.aux].?.bytes.len / 4;
                if (n > 0xffff / 4) return no("long inline assembly");
                // `finish` finds the first by its symbol.
                for (0..n) |k| try s.code.inst(.{ .op = .nop, .keep = true, .aux = if (k == 0) m.aux else none, .loc = m.loc });
                s.skip = true;
            },
            .guard => {
                // One instruction, which `finish` writes.
                try s.code.inst(.{ .op = .nop, .keep = true, .aux = m.aux, .loc = m.loc });
                s.skip = true;
            },
            .breakpoint => {
                // ta 1
                try s.code.inst(.{ .op = .ta, .keep = true, .imm = 1, .loc = m.loc });
                s.skip = true;
            },
            else => if (m.op == .tail) {
                s.last = m;
            } else return s.code.inst(m),
        }
    }
};

const Writer = struct {
    gpa: std.mem.Allocator,
    model: z.Model,
    bytes: []u8,
    relocs: std.ArrayList(Mir.Reloc) = .empty,
    names: std.ArrayList(u8) = .empty,

    fn deinit(o: *Writer) void {
        o.relocs.deinit(o.gpa);
        o.names.deinit(o.gpa);
    }
    /// Gives back where the next one goes.
    fn put(o: *Writer, at: u32, m: M) Error!u32 {
        std.mem.writeInt(u32, o.bytes[at..][0..4], as.encode(m) catch return no("offset from a symbol"), .big);
        return at + 4;
    }
    /// An instruction that a relocation completes.
    fn part(o: *Writer, at: u32, m: M, kind: elf.R_SPARC, to: Mir.Target, off: i64) Error!u32 {
        try o.reloc(at, kind, to, off);
        return o.put(at, m);
    }
    fn reloc(o: *Writer, at: u32, kind: elf.R_SPARC, to: Mir.Target, off: i64) Error!void {
        try o.relocs.append(o.gpa, .{ .at = at, .kind = kind, .target = to, .off = off });
    }
    fn name(o: *Writer, x: []const u8, weak: bool, hidden: bool) Error!Mir.Target {
        const at: u32 = @intCast(o.names.items.len);
        try o.names.appendSlice(o.gpa, x);
        return .{ .name = .{ .at = at, .len = @intCast(x.len), .weak = weak, .hidden = hidden } };
    }
    /// What comes behind it is there already.
    fn call(o: *Writer, at: u32, to: Mir.Target) Error!void {
        std.mem.writeInt(u32, o.bytes[at..][0..4], 0x4000_0000, .big);
        try o.reloc(at, .WPLT30, to, 0);
    }
    /// Uses only %g5 besides `d`, and keeps the condition codes.
    fn address(o: *Writer, r: *const z.Code.Ref, how: Reach, to: Mir.Target) Error!void {
        const d = r.m.d;
        const off = r.m.imm;
        if (d == 0 or d == t1) return no("address of a symbol in %g0 or %g5");
        const high: M = .{ .op = .sethi, .d = d };
        const low: M = .{ .op = .@"or", .d = d, .a = d };
        var at = r.at;
        switch (how) {
            .absolute => {
                at = try o.part(at, high, .HI22, to, off);
                at = try o.part(at, low, .LO10, to, off);
            },
            .relative => at = try o.near(at, d, to, off),
            .table, .thread_table => {
                at = try o.near(at, d, try o.name("_GLOBAL_OFFSET_TABLE_", false, true), 0);
                const thread = how == .thread_table;
                at = try o.part(at, .{ .op = .sethi, .d = t1 }, if (thread) .TLS_IE_HI22 else .GOT22, to, 0);
                at = try o.part(at, .{ .op = .@"or", .d = t1, .a = t1 }, if (thread) .TLS_IE_LO10 else .GOT10, to, 0);
                at = try o.put(at, .{ .op = if (o.model == .v9) .ldx else .lduw, .d = d, .a = d, .b = t1 });
                if (thread) at = try o.put(at, .{ .op = .add, .d = d, .a = d, .b = g7 });
                var buf: [z.Code.behind_max]M = undefined;
                for (z.Code.behind(d, off, &buf)) |m| at = try o.put(at, m);
            },
            .thread => {
                at = try o.part(at, high, .TLS_LE_HIX22, to, off);
                at = try o.part(at, .{ .op = .xor, .d = d, .a = d }, .TLS_LE_LOX10, to, off);
                at = try o.put(at, .{ .op = .add, .d = d, .a = d, .b = g7 });
            },
        }
        if (at != r.at + r.size) return no("the size of an address");
    }
    /// d <- where `to` is, from where this is.
    fn near(o: *Writer, at0: u32, d: u8, to: Mir.Target, off: i64) Error!u32 {
        if (o.model == .v8) {
            // Only a call says where it is, in the register with the way back.
            var at = try o.put(at0, .{ .op = .@"or", .d = t1, .b = as.o7 });
            // call . + 8
            std.mem.writeInt(u32, o.bytes[at..][0..4], 0x4000_0002, .big);
            at = try o.part(at + 4, .{ .op = .sethi, .d = d }, .PC22, to, off + 4);
            at = try o.part(at, .{ .op = .@"or", .d = d, .a = d }, .PC10, to, off + 8);
            at = try o.put(at, .{ .op = .add, .d = d, .a = d, .b = as.o7 });
            return o.put(at, .{ .op = .@"or", .d = as.o7, .b = t1 });
        }
        // rd %pc, %g5
        std.mem.writeInt(u32, o.bytes[at0..][0..4], 0x8b41_4000, .big);
        var at = try o.part(at0 + 4, .{ .op = .sethi, .d = d }, .PC22, to, off + 4);
        at = try o.part(at, .{ .op = .@"or", .d = d, .a = d }, .PC10, to, off + 8);
        // It has a sign.
        if (o.model == .v9) at = try o.put(at, .{ .op = .sra, .d = d, .a = d });
        return o.put(at, .{ .op = .add, .d = d, .a = d, .b = t1 });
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

fn finish(cx: *const front.Ctx, func: *const ir.Func, p: *z.Code, syms: []const front.Sym, texts: []const ?Text, naked: bool) Error!Mir {
    const gpa = cx.gpa;
    // As much as it can be: a jump that is too short brings a long one.
    var most: usize = 0;
    var nrefs: usize = 0;
    for (p.m[0..p.n]) |m| switch (m.op) {
        .sym => {
            nrefs += 1;
            most += p.each_sym[m.aux] + 4 * z.Code.behind_max;
        },
        .call, .tail => {
            nrefs += 1;
            most += 8;
        },
        else => most += 8,
    };
    const bytes = try gpa.alloc(u8, most);
    defer gpa.free(bytes);
    const refs = try gpa.alloc(z.Code.Ref, nrefs);
    defer gpa.free(refs);
    p.bytes = bytes;
    p.refs = refs;
    try p.finish();

    var o: Writer = .{ .gpa = gpa, .model = cx.arch.sparc64.model, .bytes = bytes[0..p.len] };
    defer o.deinit();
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
        switch (sym) {
            .nav => |x| try o.call(r.at, .{ .nav = x }),
            .lazy_code => |x| try o.call(r.at, .{ .lazy = .{ .kind = .code, .ty = x } }),
            .name => |x| try o.call(r.at, try o.name(x, false, false)),
            // `Sink` took these.
            .breakpoint, .assembly, .guard => return no("a call of inline assembly"),
            .uav, .lazy, .tls, .cas16, .count, .pause, .prefetch, .vector => return no("call of data"),
        }
    }

    for (p.m[0..p.n], p.at[0..p.n]) |m, at| {
        if (m.op != .nop or m.aux == none) continue;
        if (syms[m.aux] == .guard) {
            var buf: [20]u8 = undefined;
            const text = stack_protector.code(cx.target, &buf) orelse return no("a guard value");
            @memcpy(o.bytes[at..][0..text.len], text);
            continue;
        }
        const t = &texts[m.aux].?;
        @memcpy(o.bytes[at..][0..t.bytes.len], t.bytes);
        for (t.fixes) |x| try o.reloc(at + x.at, x.kind, switch (x.target) {
            .name => |y| try o.name(t.names[y.at..][0..y.len], y.weak, y.hidden),
            .sym => |id| to: {
                if (syms[id] == .tls and @backingInt(x.kind) < @backingInt(elf.R_SPARC.TLS_GD_HI22)) return no("inline assembly: address of a thread-local variable");
                break :to dataOf(syms[id]) orelse return no("symbol in inline assembly");
            },
        }, x.off);
    }
    // The linker reads them in the order of the code.
    std.mem.sort(Mir.Reloc, o.relocs.items, {}, struct {
        fn before(_: void, x: Mir.Reloc, y: Mir.Reloc) bool {
            return x.at < y.at;
        }
    }.before);

    var marks: debug_lines.Marks = .{};
    defer marks.deinit(gpa);
    if (!cx.mod.strip) for (p.m[0..p.n], p.at[0..p.n]) |m, at| try marks.step(gpa, func, at, m.loc);
    const lines = try marks.finish(gpa, func, @intCast(o.bytes.len));
    errdefer gpa.free(lines);
    const frame = try gpa.alloc(z.Unwind, p.nu);
    errdefer gpa.free(frame);
    for (frame, p.unwind[0..p.nu]) |*to, x| to.* = .{ .at = p.at[x.at], .op = x.op };
    const own = try gpa.dupe(u8, o.bytes);
    errdefer gpa.free(own);
    const relocs = try o.relocs.toOwnedSlice(gpa);
    errdefer gpa.free(relocs);
    const names = try o.names.toOwnedSlice(gpa);
    errdefer gpa.free(names);
    return .{ .bytes = own, .relocs = relocs, .names = names, .frame = frame, .naked = naked, .small = o.model != .v9, .lines = lines };
}

/// Code the compiler makes from a type: the function that names the values of an enum. It takes
/// the value in %o0 (32 bits: and its lower half in %o1) and gives back the name's address and length there and in %o1, or a null address.
pub fn generateLazy(lf: *link.File, pt: Zcu.PerThread, lazy_sym: link.File.LazySymbol, atom_index: link.File.AtomId, w: *std.Io.Writer, debug_output: link.File.DebugInfoOutput) link.EmitError!void {
    const zcu = pt.zcu;
    const ty: Type = .fromInterned(lazy_sym.ty);
    if (lf.cast(.elf2) == null) return zcu.codegenFailType(lazy_sym.ty, "SPARC: the linker {t} is not supported", .{lf.tag});
    if (ty.zigTypeTag(zcu) != .@"enum") return zcu.codegenFailType(lazy_sym.ty, "SPARC: no code for {f}", .{ty.fmt(zcu)});
    var code = tagNames(pt, ty) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoSpace, error.Unsupported => return zcu.codegenFailType(lazy_sym.ty, "SPARC: @tagName of {f}", .{ty.fmt(zcu)}),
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
    const mod = zcu.comp.root_mod;
    const target = &mod.resolved_target.result;
    const fields = ty.enumFields(zcu);
    const info = ty.intInfo(zcu);
    if (info.bits > 64) return error.Unsupported;
    const width: u32 = @intCast(8 * ty.abiSize(zcu));
    const model = modelOf(target);
    // Three constants (32 bits: four), an addition, comparisons with their branches and a return for
    // each, and the ends.
    const room = fields.len * (4 * as.li_max + 9) + 8;
    const list = try gpa.alloc(M, room);
    defer gpa.free(list);
    const at = try gpa.alloc(u32, room + 1);
    defer gpa.free(at);
    const size = try gpa.alloc(u16, room);
    defer gpa.free(size);
    const labels = try gpa.alloc(u32, fields.len);
    defer gpa.free(labels);
    @memset(labels, none);
    const bytes = try gpa.alloc(u8, room * 8 + 64);
    defer gpa.free(bytes);
    var refs: [1]z.Code.Ref = undefined;
    // The names are the compiler's own.
    const how: Reach = if (zcu.comp.config.pic) .relative else .absolute;
    var p: z.Code = .{ .sym_size = how.size(model), .m = list, .at = at, .size = size, .labels = labels, .bytes = bytes, .refs = &refs };
    var buf: [as.li_max]M = undefined;
    const names = 4;
    if (fields.len != 0) try p.inst(.{ .op = .sym, .d = names, .aux = 0 });
    var off: i64 = 0;
    for (0..fields.len) |k| {
        const x: i64 = switch (try codegen.lowerValue(pt, try pt.enumValueFieldIndex(ty, @intCast(k)), target)) {
            .immediate => |y| @bitCast(y),
            .undef, .none => 0,
            else => return error.Unsupported,
        };
        const v = if (width >= 64) x else if (info.signedness == .signed) ir.signExtend(x, width) else ir.zeroExtend(x, width);
        if (model == .v9) {
            for (as.li(t1, v, &buf)) |m| try p.inst(m);
            try p.inst(.{ .op = .subcc, .d = 0, .a = a0, .b = t1 });
            try p.inst(.{ .op = .bpcc, .cc = .xcc, .c = as.cond.ne, .aux = @intCast(k) });
            try p.inst(.{ .op = .nop });
        } else for ([2]i64{ ir.signExtend(v, 32), v >> 32 }, [2]u8{ a0 + 1, a0 }) |half, g| {
            for (as.li(t1, half, &buf)) |m| try p.inst(m);
            try p.inst(.{ .op = .subcc, .d = 0, .a = g, .b = t1 });
            try p.inst(.{ .op = .bicc, .c = as.cond.ne, .aux = @intCast(k) });
            try p.inst(.{ .op = .nop });
        }
        for (as.li(a0, off, &buf)) |m| try p.inst(m);
        try p.inst(.{ .op = .add, .d = a0, .a = a0, .b = names });
        const len = fields.get(ip)[k].length(ip);
        for (as.li(a0 + 1, len, &buf)) |m| try p.inst(m);
        try p.inst(.{ .op = .jmpl, .d = 0, .a = as.o7, .imm = 8 });
        try p.inst(.{ .op = .nop });
        try p.label(@intCast(k));
        // The names stand in a row, each with a zero behind it.
        off += len + 1;
    }
    try p.inst(.{ .op = .@"or", .d = a0, .a = 0 });
    try p.inst(.{ .op = .jmpl, .d = 0, .a = as.o7, .imm = 8 });
    try p.inst(.{ .op = .nop });
    try p.finish();

    var o: Writer = .{ .gpa = gpa, .model = model, .bytes = bytes[0..p.len] };
    defer o.deinit();
    for (refs[0..p.nr]) |*r| try o.address(r, how, .{ .lazy = .{ .kind = .const_data, .ty = ty.toIntern() } });
    const own = try gpa.dupe(u8, o.bytes);
    errdefer gpa.free(own);
    return .{ .bytes = own, .relocs = try o.relocs.toOwnedSlice(gpa), .names = &.{}, .frame = &.{}, .naked = false, .small = model != .v9, .lines = &.{} };
}
