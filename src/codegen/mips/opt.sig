//! MIPS, 32 and 64 bits, both byte orders, releases 1 to 6, in every mode of
//! optimization: the machine code of zpm's optimizer (`sig_opt`) and where its addresses go. The
//! translation to the optimizer's form is ../opt.sig; zpm's assembler reads inline assembly.
//!
//! Position-independent code finds everything in the table at $gp, which a function sets from its
//! own address in $t9. Other code has the addresses in its instructions; it calls functions that
//! somebody else may have compiled through $t9 all the same, because those want it there.

const std = @import("std");
const shell = @import("../shell.sig");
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
const Type = @import("../../Type.sig");
const link = @import("../../link.sig");
const Mir = @import("Mir.sig");

const ir = opt.ir;
const mips = opt.mips;
const as = mips.as;
const M = as.M;
const Ty = ir.Ty;
const none = ir.none;
const no = front.no;
const Error = front.Error;

const v0 = 2;
const a0 = 4;
const t9 = as.t9;
const gp = as.gp;
const sp = as.sp;
const fp = as.fp;
const lr = as.ra;
/// The generator leaves it to the sequences below.
const at1 = as.at;
/// Keeps the address of the error return trace between functions: s7.
const kept = 23;

/// How `sym` and `_gp` make the value of $gp from the address of a function: three relocations in
/// one, R_MIPS_GPREL16, R_MIPS_SUB and one half.
const gp_hi: elf.R_MIPS = .GPREL16_SUB_HI16;
const gp_lo: elf.R_MIPS = .GPREL16_SUB_LO16;

fn release(target: *const std.Target) u8 {
    const cpu = &target.cpu;
    if (cpu.arch.isMipsR6() or cpu.hasAny(.mips, &.{ .mips32r6, .mips64r6 })) return 6;
    return if (cpu.hasAny(.mips, &.{ .mips32r2, .mips64r2 })) 2 else 1;
}
fn hasFloat(target: *const std.Target) bool {
    return target.abi.float() != .soft;
}

fn context(pt: Zcu.PerThread, mod: *const Module, func_ty: InternPool.Index, air: Air, liveness: Air.Liveness) front.Ctx {
    const target = &mod.resolved_target.result;
    const abi: Abi = .of(target);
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
            .fma = false,
            .sqrt = abi.float,
            .float = abi.float,
            .double = abi.float,
            .strict = true,
            .clz = true,
            .ctz = true,
            .popcnt = true,
        },
        .arch = .{ .mips = abi },
        .registers = if (abi.wide) &registers else &registers32,
        .va_list = .{ .kind = .pointer, .max_align = if (abi.wide) 16 else 8 },
        .tail = ir.Loc.gp(t9),
        .trace = .{ .loc = ir.Loc.gp(kept) },
    };
}
/// What no function can be made without, or null.
fn missing(mod: *const Module) ?[]const u8 {
    const target = &mod.resolved_target.result;
    const cpu = &target.cpu;
    if (target.ofmt != .elf) return "this object format";
    if (cpu.arch.isMips64()) {
        if (target.ptrBitWidth() == 32) return "the n32 ABI";
        if (!cpu.has(.mips, .mips64)) return "a processor before MIPS64";
    } else if (!cpu.has(.mips, .mips32)) return "a processor before MIPS32";
    if (hasFloat(target) and (target.abi.float() == .hard32 or !cpu.has(.mips, .fpu_d))) return "a processor with only small floats";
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
    if (lf.cast(.elf2) == null) return zcu.codegenFail(func.owner_nav, "MIPS: the linker {t} is not supported", .{lf.tag});
    if (shell.refusal(zcu, &mod.resolved_target.result, func.ty)) |x| return zcu.codegenFail(func.owner_nav, "not supported: {s}", .{x});
    if (missing(mod)) |x| return zcu.codegenFail(func.owner_nav, "MIPS: {s} not supported", .{x});
    var cx = context(pt, mod, func.ty, air.*, liveness.*.?);
    var out: Mir = undefined;
    front.why = "too large";
    if (try front.driveVars(&cx, &func, Job{ .cx = &cx, .func = &func, .out = &out })) {
        errdefer out.deinit(zcu.gpa);
        try shell.wrap(zcu, mod, func.ty, &out);
        return out;
    }
    return zcu.codegenFail(func.owner_nav, "MIPS: not supported: {s}", .{front.why});
}

/// For `front.Inliner`: a function that is not being generated yet.
pub fn summarize(pt: Zcu.PerThread, func_index: InternPool.Index, air: Air, liveness: Air.Liveness, job: front.Inliner.Kept.Job) Error!void {
    const zcu = pt.zcu;
    const func = zcu.funcInfo(func_index);
    const mod = zcu.navFileScope(func.owner_nav).mod.?;
    const cx = context(pt, mod, func.ty, air, liveness);
    return job.run(&cx);
}

/// The conventions o32 and n64. The compiler's own one passes up to eight words and eight floats
/// in registers, wherever they stand among the arguments.
pub const Abi = struct {
    /// Registers and addresses of 64 bits: n64.
    wide: bool,
    big: bool,
    float: bool,

    fn of(target: *const std.Target) Abi {
        return .{
            .wide = target.cpu.arch.isMips64(),
            .big = target.cpu.arch.endian() == .big,
            .float = hasFloat(target),
        };
    }
    fn word(x: Abi) u32 {
        return if (x.wide) 8 else 4;
    }
    fn wordTy(x: Abi) Ty {
        return if (x.wide) .i64 else .i32;
    }
    fn stackAlign(x: Abi) u32 {
        return if (x.wide) 16 else 8;
    }
    fn general(k: u32) u32 {
        return ir.Loc.gp(@intCast(a0 + k));
    }
    /// Of the `k`th float: f12 and on. With 32 bits only every second register is one.
    fn floating(x: Abi, k: u32) u32 {
        return ir.Loc.sse(@intCast(12 + (if (x.wide) k else 2 * k)));
    }

    pub fn convention(x: Abi, b: *front.Build, info: InternPool.Key.FuncType, more: []const Type, out: *front.Conv) Error!void {
        const zcu = b.cg.pt.zcu;
        const ret: Type = .fromInterned(info.return_type);
        const named = info.param_types.get(&zcu.intern_pool);
        const back = !ret.isNoReturn(zcu) and ret.hasRuntimeBits(zcu);
        out.stack_align = x.stackAlign();
        if (info.cc == .auto) {
            var s: Own = .{};
            if (back) {
                if (b.tySize(ret) > 2 * x.word()) {
                    out.ret = .{ .memory = .{ .in = general(0) } };
                    s.gp = 1;
                } else out.ret = .{ .value = try x.own(b, ret, &s, true) };
            }
            for (named, out.args[0..named.len]) |t, *o| {
                const ty: Type = .fromInterned(t);
                if (ty.hasRuntimeBits(zcu)) o.* = try x.own(b, ty, &s, false);
            }
            if (more.len != 0) return no("variable arguments");
            out.stack = std.mem.alignForward(u32, s.stack, x.stackAlign());
            return;
        }
        const abi: vector_calls.cabi.Abi = if (x.wide) .n64 else .o32;
        var s: C = .{ .hard = x.float };
        if (back) {
            if (if (vector_calls.isVector(b, ret)) try vector_calls.result(b, ret, abi) else try x.result(b, ret)) |r| {
                out.ret = .{ .value = r };
            } else {
                out.ret = .{ .memory = .{ .in = general(0), .out = ir.Loc.gp(v0) } };
                s.at = x.word();
                // The address counts as an argument.
                s.nf = 2;
            }
        }
        // All of them in general registers, in o32.
        if (!x.wide and info.is_var_args) s.hard = false;
        for (0..named.len + more.len) |k| {
            if (k == named.len and info.is_var_args) out.va = x.varArgs(s.at);
            const ty: Type = if (k < named.len) .fromInterned(named[k]) else more[k - named.len];
            if (!ty.hasRuntimeBits(zcu)) continue;
            if (ty.zigTypeTag(zcu) == .vector) {
                var t = vector_calls.start(b, abi, info.is_var_args);
                t.gp = s.at / x.word();
                t.sse = s.nf;
                out.args[k] = try vector_calls.argument(b, ty, &t, k < named.len);
                s.at = t.gp * x.word();
                if (!x.wide) s.nf = t.sse;
                continue;
            }
            out.args[k] = if (x.wide) try x.n64(b, ty, &s, k < named.len) else try x.o32(b, ty, &s);
        }
        if (more.len == 0 and info.is_var_args) out.va = x.varArgs(s.at);
        // In o32 the first four words belong to the registers, which a callee may store there.
        out.stack = if (x.wide)
            std.mem.alignForward(u32, s.at -| 64, 16)
        else
            std.mem.alignForward(u32, @max(16, s.at), 8);
    }
    /// `at`: bytes of the arguments with a name, those in registers too.
    fn varArgs(x: Abi, at: u32) front.VarArgs {
        const w = x.word();
        const inside: u32 = if (x.wide) 64 else 16;
        return .{
            .stack = inside,
            .named = at -| inside,
            .gp = .{
                .regs = if (x.wide) &.{ 4, 5, 6, 7, 8, 9, 10, 11 } else &.{ 4, 5, 6, 7 },
                .used = @min(at, inside) / w,
            },
            .home = .prologue,
        };
    }

    // The compiler's own.

    const Own = struct {
        gp: u32 = 0,
        fp: u32 = 0,
        stack: u32 = 0,

        fn memory(s: *Own, size: u32, slot: u32) u32 {
            s.stack = std.mem.alignForward(u32, s.stack, @max(size, slot));
            defer s.stack += @max(size, slot);
            return ir.Loc.stack(s.stack);
        }
    };
    fn own(x: Abi, b: *front.Build, ty: Type, s: *Own, back: bool) Error!front.Passed {
        var r: front.Passed = .{ .extend = true };
        const w = x.word();
        const size = b.tySize(ty);
        // The result's registers are counted from their own beginning.
        var rs: Own = .{};
        const p = if (back) &rs else s;
        if (size > 2 * w) {
            r.by_ref = true;
            try r.pieces.add(x.take(p, x.wordTy(), back), 0, x.wordTy());
            return r;
        }
        if (b.flat(ty)) |fl| if (fl.n == 1 or fl.n == 2) {
            for (fl.ty[0..fl.n], fl.off[0..fl.n]) |t, off| {
                if (t.isVec()) return no("a vector as an argument");
                const to: Ty = if (t.isSse() or t.size() >= w) t else x.wordTy();
                // An i32 stays one: the processor keeps those sign-extended.
                try r.pieces.add(x.take(p, to, back), off, if (t == .i32) .i32 else to);
            }
            return r;
        };
        var off: u32 = 0;
        while (off < size) : (off += w) try r.pieces.add(x.take(p, x.wordTy(), back), off, x.wordTy());
        return r;
    }
    /// Where the next part of type `t` goes.
    fn take(x: Abi, s: *Own, t: Ty, back: bool) u32 {
        const w = x.word();
        if (t.isSse()) {
            if (s.fp < @as(u32, if (back) 2 else if (x.wide) 8 else 4)) {
                defer s.fp += 1;
                return if (back) ir.Loc.sse(@intCast(2 * s.fp)) else x.floating(s.fp);
            }
            return s.memory(t.size(), w);
        }
        const n: u32 = if (t.size() > w) 2 else 1;
        if (s.gp + n <= @as(u32, if (back) 2 else 8)) {
            defer s.gp += n;
            return if (back) ir.Loc.gp(@intCast(v0 + s.gp)) else general(s.gp);
        }
        return s.memory(t.size(), w);
    }

    // C's.

    const C = struct {
        /// Bytes of arguments so far: the first ones are in registers.
        at: u32 = 0,
        /// Floats go to registers of their own.
        hard: bool,
        /// o32: how many of the first two arguments were floats; 2 once one was not.
        nf: u32 = 0,
    };
    /// Of a float that C has.
    fn floatBits(b: *front.Build, ty: Type) ?u16 {
        if (ty.zigTypeTag(b.cg.pt.zcu) != .float) return null;
        return switch (ty.floatBits(b.cg.target)) {
            32, 64, 128 => |n| n,
            else => null,
        };
    }
    /// What C passes as a piece of memory.
    fn isAggregate(b: *front.Build, ty: Type) bool {
        const zcu = b.cg.pt.zcu;
        return switch (ty.zigTypeTag(zcu)) {
            .@"struct", .@"union" => ty.containerLayout(zcu) != .@"bitpack",
            .array => true,
            else => false,
        };
    }
    /// null: in memory, and its address in v0 too.
    fn result(x: Abi, b: *front.Build, ty: Type) Error!?front.Passed {
        const zcu = b.cg.pt.zcu;
        var r: front.Passed = .{ .extend = true };
        const size = b.tySize(ty);
        const w = x.word();
        const aggregate = isAggregate(b, ty);
        if (size > 2 * w or (!x.wide and aggregate)) return null;
        if (floatBits(b, ty)) |bits| {
            if (bits == 128) {
                for ([2]u32{ 0, 2 }, 0..) |n, k| try r.pieces.add(
                    // Without float registers the second half comes in a0, not v1.
                    if (x.float) ir.Loc.sse(@intCast(n)) else ir.Loc.gp(@intCast(v0 + n)),
                    8 * k,
                    if (x.float) .f64 else .i64,
                );
                return r;
            }
            const t: Ty = if (x.float) (if (bits == 32) .f32 else .f64) else Ty.int(bits / 8);
            try r.pieces.add(if (x.float) ir.Loc.sse(0) else ir.Loc.gp(v0), 0, t);
            return r;
        }
        if (aggregate and x.float and ty.zigTypeTag(zcu) == .@"struct" and ty.containerLayout(zcu) != .@"bitpack") {
            // One or two fields, floats both.
            var n: usize = 0;
            const all = for (0..ty.structFieldCount(zcu)) |i| {
                if (ty.structFieldIsComptime(i, zcu)) continue;
                const f = ty.fieldType(i, zcu);
                if (!f.hasRuntimeBits(zcu)) continue;
                const bits = floatBits(b, f) orelse break false;
                if (n == 2 or bits == 128) break false;
                try r.pieces.add(ir.Loc.sse(@intCast(2 * n)), ty.structFieldOffset(i, zcu), if (bits == 32) .f32 else .f64);
                n += 1;
            } else true;
            if (all and n != 0) return r;
            r.pieces = .{};
        }
        if (!aggregate and size <= 8) {
            try r.pieces.add(ir.Loc.gp(v0), 0, if (size > w) .i64 else if (size > 4) .i64 else .i32);
            return r;
        }
        r.pieces.left = x.big and aggregate;
        var off: u32 = 0;
        while (off < size) : (off += w) try r.pieces.add(ir.Loc.gp(@intCast(v0 + (off / w))), off, x.wordTy());
        return r;
    }
    fn o32(x: Abi, b: *front.Build, ty: Type, s: *C) Error!front.Passed {
        var r: front.Passed = .{ .extend = true };
        const size = b.tySize(ty);
        if (size > 1 << 20) return no("a large argument");
        const al: u32 = if (b.tyAlign(ty).toByteUnits().? >= 8) 8 else 4;
        s.at = std.mem.alignForward(u32, s.at, al);
        const at = s.at;
        s.at += std.mem.alignForward(u32, @intCast(size), 4);
        const bits = floatBits(b, ty);
        if (s.hard and (bits == 32 or bits == 64)) {
            const t: Ty = if (bits == 32) .f32 else .f64;
            if (s.nf < 2) {
                try r.pieces.add(x.floating(s.nf), 0, t);
                s.nf += 1;
                return r;
            }
            if (at >= 16) {
                try r.pieces.add(ir.Loc.stack(at), 0, t);
                return r;
            }
        }
        s.nf = 2;
        const aggregate = isAggregate(b, ty);
        if (!aggregate and size <= 8) {
            const t: Ty = if (size > 4) .i64 else .i32;
            try r.pieces.add(if (at >= 16) ir.Loc.stack(at) else general(at / 4), 0, t);
            return r;
        }
        r.pieces.left = x.big and aggregate;
        var off: u32 = 0;
        while (off < size) : (off += 4) {
            const k = at + off;
            try r.pieces.add(if (k >= 16) ir.Loc.stack(k) else general(k / 4), off, .i32);
        }
        return r;
    }
    fn n64(x: Abi, b: *front.Build, ty: Type, s: *C, named: bool) Error!front.Passed {
        const zcu = b.cg.pt.zcu;
        var r: front.Passed = .{ .extend = true };
        const size = b.tySize(ty);
        if (size > 1 << 20) return no("a large argument");
        const bits = floatBits(b, ty);
        if (b.tyAlign(ty).toByteUnits().? >= 16) s.at = std.mem.alignForward(u32, s.at, 16);
        const at = s.at;
        s.at += std.mem.alignForward(u32, @intCast(size), 8);
        const hard = s.hard and named;
        const aggregate = isAggregate(b, ty);
        if (!aggregate and size <= 8) {
            const float = s.hard and bits != null;
            const t: Ty = if (float) (if (bits == 32) .f32 else .f64) else if (size > 4) .i64 else .i32;
            if (at >= 64) {
                // Integers fill their eight bytes there, floats begin them.
                try r.pieces.add(ir.Loc.stack(at - 64), 0, t);
            } else if (float and hard) {
                try r.pieces.add(x.floating(at / 8), 0, t);
            } else try r.pieces.add(general(at / 8), 0, if (size > 4) .i64 else .i32);
            return r;
        }
        r.pieces.left = x.big and aggregate;
        var off: u32 = 0;
        while (off < size) : (off += 8) {
            const k = at + off;
            if (k >= 64) {
                try r.pieces.add(ir.Loc.stack(k - 64), off, .i64);
            } else if (hard and (bits == 128 or (ty.zigTypeTag(zcu) == .@"struct" and isDouble(b, ty, off)))) {
                try r.pieces.add(x.floating(k / 8), off, .f64);
            } else try r.pieces.add(general(k / 8), off, .i64);
        }
        return r;
    }
    /// Whether an f64 is a field `off` bytes into the struct.
    fn isDouble(b: *front.Build, ty: Type, off: u32) bool {
        const zcu = b.cg.pt.zcu;
        if (ty.containerLayout(zcu) == .@"bitpack") return false;
        for (0..ty.structFieldCount(zcu)) |i| {
            if (ty.structFieldIsComptime(i, zcu)) continue;
            const f = ty.fieldType(i, zcu);
            if (!f.hasRuntimeBits(zcu) or ty.structFieldOffset(i, zcu) != off) continue;
            if (floatBits(b, f) == 64) return true;
        }
        return false;
    }

    pub fn clobbers(x: Abi) front.Clobbers {
        // at, v0, v1, a0-a7, t0-t9, ra; f0-f19, in n64 f0-f23.
        return .{ .gp = 0x8300_fffe, .sse = if (!x.float) 0 else if (x.wide) 0x00ff_ffff else 0x000f_ffff };
    }
    fn cc(x: Abi) std.lang.CallingConvention.Tag {
        return if (x.wide) .mips64_n64 else .mips_o32;
    }
    /// Memory functions, and __tls_get_addr.
    pub fn library(x: Abi, locs: []u32) front.Library {
        for (locs, 0..) |*l, i| l.* = general(@intCast(i));
        return .{ .cc = x.cc(), .first = v0, .second = v0 + 1, .stack = if (x.wide) 0 else 16 };
    }
};

/// Where a function that names enum values takes the value, always of 64 bits, and gives back the
/// slice.
pub fn nameRegs(in: *[1]u32) [2]u32 {
    in[0] = ir.Loc.gp(a0);
    return .{ ir.Loc.gp(v0), ir.Loc.gp(v0 + 1) };
}

/// What the library does for integers of 64 bits, with o32.
fn halvesOf(b: *front.Build, abi: Abi) Error!ir.Halves {
    const T = ir.Halves.Helper;
    const S = struct {
        b: *front.Build,
        big: bool,
        /// A number in the registers `k` and `k + 1`: its lower half and its upper one.
        fn pair(x: @This(), k: u8) [2]u32 {
            return if (x.big) .{ ir.Loc.gp(k + 1), ir.Loc.gp(k) } else .{ ir.Loc.gp(k), ir.Loc.gp(k + 1) };
        }
        fn helper(x: @This(), name: []const u8, args: [6]u32, back: bool, stack: u32) Error!T {
            return .{
                .sym = try x.b.number(.{ .name = name }),
                .args = args,
                .ret = if (back) x.pair(v0) else @splat(none),
                .stack = stack,
            };
        }
    };
    const s: S = .{ .b = b, .big = abi.big };
    const first = s.pair(a0);
    const second = s.pair(a0 + 2);
    const two: [6]u32 = .{ first[0], first[1], second[0], second[1], none, none };
    const float: [6]u32 = .{ ir.Loc.sse(12), none, none, none, none, none };
    // An address, a number at an even register, how strong.
    const value: [6]u32 = .{ ir.Loc.gp(a0), second[0], second[1], ir.Loc.stack(16), none, none };
    const c = abi.clobbers();
    return .{
        .pack = abi.float,
        .gp_clobber = c.gp,
        .sse_clobber = c.sse,
        .udiv = try s.helper("__udivdi3", two, true, 16),
        .sdiv = try s.helper("__divdi3", two, true, 16),
        .urem = try s.helper("__umoddi3", two, true, 16),
        .srem = try s.helper("__moddi3", two, true, 16),
        // Without float registers the front end calls them itself.
        .from_f32 = if (abi.float) try s.helper("__fixsfdi", float, true, 16) else .{},
        .from_f64 = if (abi.float) try s.helper("__fixdfdi", float, true, 16) else .{},
        .load = try s.helper("__atomic_load_8", .{ ir.Loc.gp(a0), ir.Loc.gp(a0 + 1), none, none, none, none }, true, 16),
        .store = try s.helper("__atomic_store_8", value, false, 24),
        .swap = try s.helper("__atomic_exchange_8", value, true, 24),
        .fetchadd = try s.helper("__atomic_fetch_add_8", value, true, 24),
        .cas = try s.helper("__atomic_compare_exchange_8", .{
            ir.Loc.gp(a0), ir.Loc.gp(a0 + 1), second[0], second[1], ir.Loc.stack(16), ir.Loc.stack(20),
        }, false, 24),
    };
}

// Inline assembly.

const registers: front.AsmRegisters = .{
    .find = &find,
    .gp = &.{ 12, 13, 14, 3, 2, 11, 10, 9, 8, 7, 6, 5, 4, 16, 17, 18, 19, 20, 21, 22 },
    .sse = &.{ 0, 1, 2, 3, 4, 5, 6, 7, 12, 13, 14, 15, 16, 17, 18, 19 },
    .general = "dy",
    .memory = true,
    .saves = true,
};
const registers32: front.AsmRegisters = blk: {
    var r = registers;
    r.find = &findEven;
    r.sse = &.{ 0, 2, 4, 6, 12, 14, 16, 18 };
    break :blk r;
};
/// With 32 bits an odd register is the upper half of a float.
fn findEven(name: []const u8) ?u32 {
    const loc = find(name) orelse return null;
    const l: ir.Loc = @bitCast(loc);
    return if (l.kind == .sse and l.n % 2 != 0) null else loc;
}
/// `$4`, `$f12`, `$sp`; the names of what assembly changes are `r4` and `f12`. HI and LO hold
/// nothing between two instructions of the generator.
fn find(name: []const u8) ?u32 {
    const x = if (name.len != 0 and name[0] == '$') name[1..] else name;
    const own = x.len != name.len;
    for ([_][]const u8{ "gp", "sp", "fp", "ra" }, 28..) |n, k| if (std.mem.eql(u8, x, n)) return ir.Loc.gp(@intCast(k));
    if (x.len == 0) return null;
    const float = x[0] == 'f';
    const digits = if (float or (x[0] == 'r' and !own)) x[1..] else if (own) x else return null;
    if (digits.len == 0 or digits.len > 2) return null;
    for (digits) |c| if (c < '0' or c > '9') return null;
    const n = std.fmt.parseInt(u8, digits, 10) catch return null;
    if (n > 31) return null;
    return if (float) ir.Loc.sse(n) else ir.Loc.gp(n);
}
fn regNames(comptime form: []const u8) [32][]const u8 {
    comptime {
        @setEvalBranchQuota(100_000);
        var r: [32][]const u8 = undefined;
        for (&r, 0..) |*o, n| o.* = std.fmt.comptimePrint(form, .{n});
        return r;
    }
}
const gp_names = regNames("${d}");
const fp_names = regNames("$f{d}");
fn nameOf(loc: u32) []const u8 {
    const l: ir.Loc = @bitCast(loc);
    return if (l.kind == .sse) fp_names[l.n] else gp_names[l.n];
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
        const abi = cx.arch.mips;
        const pic = zcu.comp.config.pic;
        var s: ir.Scratch = .{ .mem = mem };
        var f: ir.Func = undefined;
        var b = try front.start(cx, &s, &f, insts);
        try checkAssembly(&f, b.syms[0..b.nsym], b.cc == .naked);
        if (zcu.inliner) |*in| try in.run(&b, j.func.owner_nav, &s);
        const halves: ir.Halves = if (abi.wide) .{} else try halvesOf(&b, abi);
        if (!abi.wide) f.halves = &halves;
        front.why = "optimization";
        try opt.optimize(&f, &s, .{ .bytes = 0, .off = front.passesOff(zcu.comp) });
        if (!abi.wide) {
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
        const inlined = try gpa.alloc(bool, syms.len);
        defer gpa.free(inlined);
        const texts = try gpa.alloc(?Text, syms.len);
        @memset(texts, null);
        defer {
            for (texts) |*x| if (x.*) |*t| t.deinit(gpa);
            gpa.free(texts);
        }
        for (syms, each_sym, each_call, behind, inlined, texts) |x, *n, *m, *far, *in, *t| {
            const how = reach(cx, x);
            n.* = how.size();
            far.* = how == .table or how == .thread_table;
            // With what stands behind the jump.
            m.* = if (pic) 12 else if (isForeign(zcu, x)) 16 else 8;
            in.* = false;
            switch (x) {
                .breakpoint => {
                    m.* = 4;
                    in.* = true;
                },
                .assembly => |a| {
                    t.* = try assemble(cx, a, syms);
                    m.* = std.math.cast(u16, t.*.?.bytes.len) orelse return no("long inline assembly");
                    in.* = true;
                },
                else => {},
            }
        }

        front.why = "MIPS";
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
        const unwind = try gpa.alloc(mips.Unwind, room);
        defer gpa.free(unwind);
        const six = release(cx.target) == 6;
        var sink: mips.Code = .{
            .m = list,
            .at = at,
            .size = size,
            .labels = labels,
            .bytes = &.{},
            .refs = &.{},
            .big = abi.big,
            .wide = abi.wide,
            .six = six,
            .each_sym = each_sym,
            .each_call = each_call,
            .behind = behind,
            .inlined = inlined,
            .unwind = unwind,
        };
        for (0..cx.mod.patchable_function_entry) |_| try sink.inst(.{ .op = .nop });
        const cc = cx.fn_type.fnCallingConvention(zcu);
        try mips.generate(&f, &s, .{
            .wide = abi.wide,
            .release = release(cx.target),
            .even = !abi.wide,
            .float = abi.float,
            .stack_align = abi.stackAlign(),
            .saved_gp = 0x00ff_0000,
            .saved_sse = if (!abi.float) 0 else if (abi.wide) 0xff00_0000 else 0x5550_0000,
            .frame = cc != .naked and !cx.mod.omit_frame_pointer,
            .varargs = if (!zcu.typeToFunc(cx.fn_type).?.is_var_args) .no else if (abi.wide) .above else .home,
            .gp = if (!pic) .none else if (abi.wide) .kept else .lost,
            .naked = cc == .naked,
            .probe = cx.mod.stack_check,
        }, &sink);
        front.why = "a far jump";
        var vars = try debug_vars.collect(cx.gpa, &f, b.vars[0..b.nvar]);
        errdefer vars.deinit(cx.gpa);
        j.out.* = try finish(cx, j.func.owner_nav, &f, &sink, syms, texts, cc == .naked);
        j.out.vars = vars;
    }
};

/// A function that somebody else may have compiled: it may want its own address in $t9.
fn isForeign(zcu: *const Zcu, sym: front.Sym) bool {
    return switch (sym) {
        .name => true,
        .nav => |nav| zcu.intern_pool.getNav(nav).getExtern(&zcu.intern_pool) != null,
        else => false,
    };
}

/// Operands in registers that have a purpose of their own.
fn checkAssembly(f: *const ir.Func, syms: []const front.Sym, naked: bool) Error!void {
    if (naked) return;
    for (syms) |x| if (x == .assembly) for (x.assembly.places) |p| if (p == .reg) switch (number(p.reg.loc)) {
        0, at1, 15, 24, t9, 26, 27, gp, sp, fp, lr, as.vec + 8, as.vec + 10 => return no("operand of inline assembly in a reserved register"),
        else => {},
    };
    for (f.insts[0..f.n], 0..) |*i, v| if (i.op == .call and i.aux != none and syms[i.aux] == .assembly) {
        if (f.call(@intCast(v)).gp_clobber & ((1 << fp) | (1 << sp)) != 0) return no("inline assembly that changes $sp or $fp");
    };
}

/// Inline assembly as machine code.
const Text = struct {
    bytes: []u8,
    fixes: []Fix,
    names: []u8,

    const Fix = struct {
        at: u32,
        kind: elf.R_MIPS,
        off: i64,
        target: union(enum) {
            /// Of the function's symbols.
            sym: u32,
            /// In `names`.
            name: Mir.Name,
            /// The assembly itself, `off` behind its start.
            self,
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
    const wide = cx.arch.mips.wide;
    const big = cx.arch.mips.big;
    // Behind the text: outputs that go to memory, and extensions.
    var tail: [40]M = undefined;
    var nt: usize = 0;
    for (a.places) |p| if (p == .reg) if (p.reg.save) |off| {
        if (nt == tail.len) return no("outputs of inline assembly");
        tail[nt] = .{ .op = switch (p.reg.ty) {
            .i8 => .sb,
            .i16 => .sh,
            .i32 => .sw,
            .i64 => .sd,
            .f32 => .swc1,
            .f64 => .sdc1,
            else => return no("outputs of inline assembly"),
        }, .b = number(p.reg.loc), .a = number(a.save_at), .imm = off };
        nt += 1;
    };
    if (wide) {
        // The optimizer keeps these sign-extended; the text need not.
        var it = x.iterateOutputs();
        var k: usize = 0;
        while (it.next()) |_| : (k += 1) {
            const p = &a.places[k];
            if (p.* != .reg or p.reg.mem or p.reg.save != null or p.reg.ty != .i32) continue;
            if (nt == tail.len) return no("outputs of inline assembly");
            tail[nt] = .{ .op = .sll, .d = number(p.reg.loc), .a = number(p.reg.loc) };
            nt += 1;
        }
    }
    // Without a text it is a barrier for the compiler.
    if (std.mem.trim(u8, source, " \t\r\n;").len == 0 and nt == 0) return .{ .bytes = &.{}, .fixes = &.{}, .names = &.{} };
    if (comptime !assembler.have) return no("inline assembly (this compiler was built without zpm's assembler)");

    const operands = try arena.alloc(assembler.lib.inline_asm.Operand, a.places.len);
    var n: usize = 0;
    for (0..2) |inputs| {
        var it = if (inputs == 1) x.iterateInputs() else x.iterateOutputs();
        while (it.next()) |o| : (n += 1) operands[n] = .{ .name = o.name, .value = switch (a.places[n]) {
            .reg => |r| if (r.mem) .{ .mem = .{ .base = nameOf(r.loc) } } else .{ .reg = nameOf(r.loc) },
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
    if (main.len % 4 != 0) return no("inline assembly that ends inside an instruction");

    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(gpa);
    try bytes.appendSlice(gpa, main);
    for (tail[0..nt]) |m| {
        const w = as.encode(m) catch return no("outputs of inline assembly");
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, w, if (big) .big else .little);
        try bytes.appendSlice(gpa, &buf);
    }
    var fixes: std.ArrayList(Text.Fix) = .empty;
    defer fixes.deinit(gpa);
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(gpa);
    for (out.relocsOf(0)) |r| {
        if (r.minus != null or r.special != .none) return no("relocation of inline assembly");
        const kind: elf.R_MIPS = @fromBackingInt(r.kind);
        // It means two things, depending on the symbol and on the instruction behind it.
        if (kind == .GOT16) return no("%got in inline assembly (%got_disp is supported)");
        var off = r.addend;
        const target: @FieldType(Text.Fix, "target") = target: {
            const y = switch (r.target) {
                .symbol => |k| &out.symbols[k],
                .section => |k| {
                    if (k != 0) return no("inline assembly with an address of another section");
                    break :target .self;
                },
                .none => return no("inline assembly with an absolute address"),
            };
            if (y.place == .section and y.section == 0) {
                off += @intCast(y.value);
                break :target .self;
            }
            if (y.place != .undefined) return no("inline assembly with an address of its own");
            if (std.mem.startsWith(u8, y.name, prefix)) if (std.fmt.parseInt(u32, y.name[prefix.len..], 10) catch null) |id| if (id < syms.len) break :target .{ .sym = id };
            const at: u32 = @intCast(names.items.len);
            try names.appendSlice(gpa, y.name);
            break :target .{ .name = .{
                .at = at,
                .len = @intCast(y.name.len),
                .weak = y.binding == .weak,
                .hidden = y.visibility == .hidden or y.visibility == .internal,
            } };
        };
        try fixes.append(gpa, .{ .at = @intCast(r.offset), .kind = kind, .off = off, .target = target });
    }
    const own = try bytes.toOwnedSlice(gpa);
    errdefer gpa.free(own);
    const own_fixes = try fixes.toOwnedSlice(gpa);
    errdefer gpa.free(own_fixes);
    return .{ .bytes = own, .fixes = own_fixes, .names = try names.toOwnedSlice(gpa) };
}

/// How code finds the address of a symbol.
const Reach = enum {
    /// `lui` and an addition: below 2 GB.
    absolute,
    /// From the linker's table at $gp.
    table,
    /// The thread pointer and a known distance.
    thread,
    /// The same with the distance in the table.
    thread_table,
    /// Not the variable's address but that of the pair in the table that `__tls_get_addr` wants.
    thread_pair,

    fn size(r: Reach) u16 {
        return switch (r) {
            .absolute => 8,
            .table, .thread_pair => 4,
            .thread => 16,
            .thread_table => 12,
        };
    }
};
/// Whether a thread-local variable is a pair for `__tls_get_addr`.
pub fn threadPair(zcu: *const Zcu) bool {
    return zcu.comp.config.pic and zcu.comp.config.output_mode != .Exe;
}
fn reach(cx: *const front.Ctx, sym: front.Sym) Reach {
    const zcu = cx.pt.zcu;
    const ip = &zcu.intern_pool;
    const pic = zcu.comp.config.pic;
    return switch (sym) {
        .tls => |nav| if (threadPair(zcu))
            .thread_pair
        else if (pic and ip.getNav(nav).getExtern(ip) != null) .thread_table else .thread,
        else => if (pic) .table else .absolute,
    };
}

const Writer = struct {
    gpa: std.mem.Allocator,
    bytes: []u8,
    abi: Abi,
    pic: bool,
    six: bool,
    relocs: std.ArrayList(Mir.Reloc) = .empty,
    names: std.ArrayList(u8) = .empty,

    fn deinit(o: *Writer) void {
        o.relocs.deinit(o.gpa);
        o.names.deinit(o.gpa);
    }
    /// Gives back where the next one goes.
    fn put(o: *Writer, at: u32, m: M) Error!u32 {
        const w = as.encode(m) catch return no("offset from a symbol");
        std.mem.writeInt(u32, o.bytes[at..][0..4], w, if (o.abi.big) .big else .little);
        return at + 4;
    }
    fn reloc(o: *Writer, at: u32, kind: elf.R_MIPS, to: Mir.Target, off: i64) Error!void {
        try o.relocs.append(o.gpa, .{ .at = at, .kind = kind, .target = to, .off = off });
    }
    fn fixed(o: *Writer, at: u32, m: M, kind: elf.R_MIPS, to: Mir.Target, off: i64) Error!u32 {
        try o.reloc(at, kind, to, off);
        return o.put(at, m);
    }
    fn name(o: *Writer, x: []const u8, weak: bool, hidden: bool) Error!Mir.Target {
        const at: u32 = @intCast(o.names.items.len);
        try o.names.appendSlice(o.gpa, x);
        return .{ .name = .{ .at = at, .len = @intCast(x.len), .weak = weak, .hidden = hidden } };
    }
    fn addi(o: *const Writer) as.Op {
        return if (o.abi.wide) .daddiu else .addiu;
    }
    fn add(o: *const Writer) as.Op {
        return if (o.abi.wide) .daddu else .addu;
    }
    fn load(o: *const Writer) as.Op {
        return if (o.abi.wide) .ld else .lw;
    }
    /// `last`: a jump. The instruction behind it is there already, or it is a zero: `nop`.
    fn call(o: *Writer, at0: u32, to: Mir.Target, last: bool, foreign: bool) Error!void {
        var at = at0;
        if (!o.pic and !foreign) {
            try o.reloc(at, .@"26", to, 0);
            // j or jal
            std.mem.writeInt(u32, o.bytes[at..][0..4], @as(u32, if (last) 2 else 3) << 26, if (o.abi.big) .big else .little);
            return;
        }
        if (o.pic) {
            at = try o.fixed(at, .{ .op = o.load(), .d = t9, .a = gp }, if (foreign) .CALL16 else .GOT_DISP, to, 0);
        } else {
            at = try o.fixed(at, .{ .op = .lui, .d = t9 }, .HI16, to, 0);
            at = try o.fixed(at, .{ .op = o.addi(), .d = t9, .a = t9 }, .LO16, to, 0);
        }
        _ = try o.put(at, if (!last) .{ .op = .jalr, .d = lr, .a = t9 } else .{ .op = if (o.six) .jr6 else .jr, .a = t9 });
    }
    /// Uses only $at besides `d`.
    fn address(o: *Writer, r: *const mips.Code.Ref, how: Reach, to: Mir.Target) Error!void {
        const d = r.m.d;
        const off = r.m.imm;
        if (d == 0 or d == at1 or d >= as.vec) return no("address of a symbol in $at");
        var at = r.at;
        switch (how) {
            .absolute => {
                at = try o.fixed(at, .{ .op = .lui, .d = d }, .HI16, to, off);
                at = try o.fixed(at, .{ .op = o.addi(), .d = d, .a = d }, .LO16, to, off);
            },
            .table => {
                at = try o.fixed(at, .{ .op = o.load(), .d = d, .a = gp }, .GOT_DISP, to, 0);
                at = try o.behind(at, d, off);
            },
            .thread => {
                at = try o.put(at, .{ .op = .rdhwr, .d = d, .imm = 29 });
                at = try o.fixed(at, .{ .op = .lui, .d = at1 }, .TLS_TPREL_HI16, to, off);
                at = try o.put(at, .{ .op = o.add(), .d = d, .a = d, .b = at1 });
                at = try o.fixed(at, .{ .op = o.addi(), .d = d, .a = d }, .TLS_TPREL_LO16, to, off);
            },
            .thread_table => {
                at = try o.put(at, .{ .op = .rdhwr, .d = d, .imm = 29 });
                at = try o.fixed(at, .{ .op = o.load(), .d = at1, .a = gp }, .TLS_GOTTPREL, to, 0);
                at = try o.put(at, .{ .op = o.add(), .d = d, .a = d, .b = at1 });
                at = try o.behind(at, d, off);
            },
            .thread_pair => {
                if (off != 0) return no("offset from a thread-local variable");
                at = try o.fixed(at, .{ .op = o.addi(), .d = d, .a = gp }, .TLS_GD, to, 0);
            },
        }
        if (at != r.at + r.size) return no("the size of an address");
    }
    /// As long as `mips.Code.more` says.
    fn behind(o: *Writer, at0: u32, d: u8, off: i64) Error!u32 {
        if (off == 0) return at0;
        if (as.fits16(off)) return o.put(at0, .{ .op = o.addi(), .d = d, .a = d, .imm = off });
        if (off < -0x8000_0000 or off >= 0x7fff_8000) return no("offset from a symbol");
        var at = try o.put(at0, .{ .op = .lui, .d = at1, .imm = ((off + 0x8000) >> 16) & 0xffff });
        at = try o.put(at, .{ .op = o.addi(), .d = at1, .a = at1, .imm = ir.signExtend(off, 16) });
        return o.put(at, .{ .op = o.add(), .d = d, .a = d, .b = at1 });
    }
    /// $gp <- its value, from this function's address in $t9.
    fn pointer(o: *Writer, at0: u32, self: Mir.Target) Error!void {
        // For o32 the linker has a name: the distance from the instruction to `_gp`. $t9 is
        // `at0` in front of the first.
        const to = if (o.abi.wide) self else try o.name("_gp_disp", false, false);
        const off: i64 = if (o.abi.wide) 0 else at0;
        var at = try o.fixed(at0, .{ .op = .lui, .d = gp }, if (o.abi.wide) gp_hi else .HI16, to, off);
        at = try o.fixed(at, .{ .op = o.addi(), .d = gp, .a = gp }, if (o.abi.wide) gp_lo else .LO16, to, off);
        _ = try o.put(at, .{ .op = o.add(), .d = gp, .a = gp, .b = t9 });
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

fn finish(cx: *const front.Ctx, self: InternPool.Nav.Index, func: *const ir.Func, p: *mips.Code, syms: []const front.Sym, texts: []const ?Text, naked: bool) Error!Mir {
    const gpa = cx.gpa;
    // As much as it can be: a branch around a long jump is the most.
    var most: usize = 0;
    var nrefs: usize = 0;
    for (p.m[0..p.n]) |m| switch (m.op) {
        .sym => {
            nrefs += 1;
            most += p.each_sym[m.aux] + 12;
        },
        .call, .tail => {
            nrefs += 1;
            most += p.each_call[m.aux];
        },
        .gp => {
            nrefs += 1;
            most += p.gp_size;
        },
        else => most += if (as.isJump(m.op)) 40 else 4,
    };
    const bytes = try gpa.alloc(u8, most);
    defer gpa.free(bytes);
    const refs = try gpa.alloc(mips.Code.Ref, nrefs);
    defer gpa.free(refs);
    p.bytes = bytes;
    p.refs = refs;
    try p.finish();

    var o: Writer = .{
        .gpa = gpa,
        .bytes = bytes[0..p.len],
        .abi = cx.arch.mips,
        .pic = cx.pt.zcu.comp.config.pic,
        .six = p.six,
    };
    defer o.deinit();
    for (refs[0..p.nr]) |*r| {
        if (r.m.op == .gp) {
            try o.pointer(r.at, .{ .nav = self });
            continue;
        }
        const sym = syms[r.m.aux];
        if (r.m.op == .sym) {
            const to = if (sym == .name) try o.name(sym.name, false, false) else dataOf(sym);
            try o.address(r, reach(cx, sym), to orelse return no("address of a call"));
            continue;
        }
        const last = r.m.op == .tail;
        const foreign = isForeign(cx.pt.zcu, sym);
        switch (sym) {
            .nav => |x| try o.call(r.at, .{ .nav = x }, last, foreign),
            .lazy_code => |x| try o.call(r.at, .{ .lazy = .{ .kind = .code, .ty = x } }, last, foreign),
            .name => |x| try o.call(r.at, try o.name(x, false, false), last, foreign),
            // What stops for a debugger.
            .breakpoint => _ = try o.put(r.at, .{ .op = .@"break" }),
            .assembly => {
                const t = &texts[r.m.aux].?;
                @memcpy(o.bytes[r.at..][0..t.bytes.len], t.bytes);
                for (t.fixes) |x| try o.reloc(r.at + x.at, x.kind, switch (x.target) {
                    .name => |y| try o.name(t.names[y.at..][0..y.len], y.weak, y.hidden),
                    .sym => |id| to: {
                        if (syms[id] == .tls) switch (x.kind) {
                            .TLS_GD, .TLS_LDM, .TLS_DTPREL_HI16, .TLS_DTPREL_LO16, .TLS_GOTTPREL, .TLS_TPREL_HI16, .TLS_TPREL_LO16 => {},
                            else => return no("inline assembly: address of a thread-local variable"),
                        };
                        break :to dataOf(syms[id]) orelse return no("symbol in inline assembly");
                    },
                    .self => .{ .nav = self },
                }, x.off + @as(i64, if (x.target == .self) r.at else 0));
            },
            .uav, .lazy, .tls, .cas16, .count, .guard, .pause, .prefetch, .vector => return no("call of data"),
        }
    }

    var marks: debug_lines.Marks = .{};
    defer marks.deinit(gpa);
    if (!cx.mod.strip) for (p.m[0..p.n], p.at[0..p.n]) |m, at| try marks.step(gpa, func, at, m.loc);
    const lines = try marks.finish(gpa, func, @intCast(o.bytes.len));
    errdefer gpa.free(lines);
    const frame = try gpa.alloc(mips.Unwind, p.nu);
    errdefer gpa.free(frame);
    for (frame, p.unwind[0..p.nu]) |*to, x| to.* = .{ .at = p.at[x.at], .op = x.op };
    const own = try gpa.dupe(u8, o.bytes);
    errdefer gpa.free(own);
    const relocs = try o.relocs.toOwnedSlice(gpa);
    errdefer gpa.free(relocs);
    const names = try o.names.toOwnedSlice(gpa);
    errdefer gpa.free(names);
    return .{ .bytes = own, .relocs = relocs, .names = names, .frame = frame, .naked = naked, .lines = lines };
}

/// Code the compiler makes from a type: the function that names the values of an enum. It takes
/// the value in a0, with o32 in a0 and a1, and gives back the name's address and length in v0 and v1,
/// or a null address. $gp is the caller's, who has it whenever he names a symbol.
pub fn generateLazy(lf: *link.File, pt: Zcu.PerThread, lazy_sym: link.File.LazySymbol, atom_index: link.File.AtomId, w: *std.Io.Writer, debug_output: link.File.DebugInfoOutput) link.EmitError!void {
    const zcu = pt.zcu;
    const ty: Type = .fromInterned(lazy_sym.ty);
    if (lf.cast(.elf2) == null) return zcu.codegenFailType(lazy_sym.ty, "MIPS: the linker {t} is not supported", .{lf.tag});
    if (ty.zigTypeTag(zcu) != .@"enum") return zcu.codegenFailType(lazy_sym.ty, "MIPS: no code for {f}", .{ty.fmt(zcu)});
    var code = tagNames(pt, ty) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoSpace, error.Unsupported => return zcu.codegenFailType(lazy_sym.ty, "MIPS: @tagName of {f}", .{ty.fmt(zcu)}),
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
    const abi: Abi = .of(target);
    // Four constants, two branches with what is behind them, an addition and a return for each,
    // and the ends.
    const room = fields.len * (4 * as.li_max + 4) + 8;
    const list = try gpa.alloc(M, room);
    defer gpa.free(list);
    const at = try gpa.alloc(u32, room + 1);
    defer gpa.free(at);
    const size = try gpa.alloc(u16, room);
    defer gpa.free(size);
    const labels = try gpa.alloc(u32, fields.len);
    defer gpa.free(labels);
    @memset(labels, none);
    const bytes = try gpa.alloc(u8, room * 40);
    defer gpa.free(bytes);
    var refs: [1]mips.Code.Ref = undefined;
    const pic = zcu.comp.config.pic;
    const how: Reach = if (pic) .table else .absolute;
    const six = release(target) == 6;
    var p: mips.Code = .{
        .m = list,
        .at = at,
        .size = size,
        .labels = labels,
        .bytes = bytes,
        .refs = &refs,
        .big = abi.big,
        .wide = abi.wide,
        .six = six,
        .sym_size = how.size(),
    };
    var buf: [as.li_max]M = undefined;
    const lengths = 8;
    const lo: u8 = if (!abi.wide and abi.big) a0 + 1 else a0;
    const hi: u8 = if (abi.big) a0 else a0 + 1;
    if (fields.len != 0) try p.inst(.{ .op = .sym, .d = lengths, .aux = 0 });
    var off: i64 = 0;
    for (0..fields.len) |k| {
        const x: i64 = switch (try codegen.lowerValue(pt, try pt.enumValueFieldIndex(ty, @intCast(k)), target)) {
            .immediate => |y| @bitCast(y),
            .undef, .none => 0,
            else => return error.Unsupported,
        };
        const v = if (width >= 64) x else if (info.signedness == .signed) ir.signExtend(x, width) else ir.zeroExtend(x, width);
        for (as.li(at1, if (abi.wide) v else ir.signExtend(v, 32), &buf)) |m| try p.inst(m);
        try p.inst(.{ .op = .bne, .a = lo, .b = at1, .aux = @intCast(k) });
        if (!abi.wide and width > 32) {
            for (as.li(at1, v >> 32, &buf)) |m| try p.inst(m);
            try p.inst(.{ .op = .bne, .a = hi, .b = at1, .aux = @intCast(k) });
        }
        const len = fields.get(ip)[k].length(ip);
        for (as.li(v0 + 1, len, &buf)) |m| try p.inst(m);
        for (as.li(v0, off, &buf)) |m| try p.inst(m);
        try p.inst(.{ .op = if (abi.wide) .daddu else .addu, .d = v0, .a = v0, .b = lengths });
        try p.inst(.{ .op = if (six) .jr6 else .jr, .a = lr });
        try p.label(@intCast(k));
        // The names stand in a row, each with a zero behind it.
        off += len + 1;
    }
    try p.inst(.{ .op = .addiu, .d = v0 });
    try p.inst(.{ .op = if (six) .jr6 else .jr, .a = lr });
    try p.finish();

    var o: Writer = .{ .gpa = gpa, .bytes = bytes[0..p.len], .abi = abi, .pic = pic, .six = six };
    defer o.deinit();
    for (refs[0..p.nr]) |*r| try o.address(r, how, .{ .lazy = .{ .kind = .const_data, .ty = ty.toIntern() } });
    const own = try gpa.dupe(u8, o.bytes);
    errdefer gpa.free(own);
    return .{ .bytes = own, .relocs = try o.relocs.toOwnedSlice(gpa), .names = &.{}, .frame = &.{}, .naked = false, .lines = &.{} };
}
