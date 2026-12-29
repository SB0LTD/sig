//! 32-bit ARM without LLVM, in every mode of optimization, as A32 (ARMv6 and later) or Thumb-2
//! (ARMv7 and later, microcontrollers too): zpm's optimizer (`sig_opt`) makes the machine code.
//! The translation to its form is ../opt.sig; here is what depends on the processor: ARM's
//! calling conventions, how symbols are reached, inline assembly. There is no other way of
//! generating code for this processor, so what cannot be translated is a compile error
//! (CodeGen.sig).

const std = @import("std");
const opt = @import("sig_opt");
const front = @import("../opt.sig");
const target_util = @import("../../target.sig");
const Air = @import("../../Air.sig");
const Zcu = @import("../../Zcu.sig");
const InternPool = @import("../../InternPool.sig");
const Module = @import("../../Module.sig");
const Type = @import("../../Type.sig");
const Value = @import("../../Value.sig");
const link = @import("../../link.sig");
const Mir = @import("Mir.sig");
const text_asm = @import("asm.sig");

const ir = opt.ir;
const arm32 = opt.arm32;
const as = arm32.as;
const Loc = ir.Loc;
const Ty = ir.Ty;
const none = ir.none;
const no = front.no;
const Error = front.Error;
const Allocator = std.mem.Allocator;

// The processor.

const Cpu = struct {
    thumb: bool,
    /// movw and movt.
    v7: bool,
    /// Exclusive loads and stores of less than 32 bits.
    narrow: bool,
    hdiv: bool,
    fpu: arm32.Fpu,
    vfp3: bool,
    fma: bool,
    round: bool,
    mclass: bool,

    fn of(target: *const std.Target) Cpu {
        const cpu = &target.cpu;
        const thumb = cpu.arch == .thumb or cpu.arch == .thumbeb;
        const v7 = cpu.has(.arm, .v7);
        const single = cpu.hasAny(.arm, &.{ .vfp2sp, .vfp3d16sp, .vfp4d16sp, .fp_armv8d16sp });
        const double = single and cpu.has(.arm, .fp64);
        return .{
            .thumb = thumb,
            .v7 = v7,
            .narrow = v7 or cpu.has(.arm, .v6k),
            .hdiv = cpu.has(.arm, if (thumb) .hwdiv else .hwdiv_arm),
            .fpu = if (double) .double else if (single) .single else .none,
            .vfp3 = cpu.hasAny(.arm, &.{ .vfp3d16sp, .vfp4d16sp, .fp_armv8d16sp }),
            .fma = cpu.hasAny(.arm, &.{ .vfp4d16sp, .fp_armv8d16sp }),
            .round = cpu.has(.arm, .fp_armv8d16sp),
            .mclass = cpu.has(.arm, .mclass),
        };
    }
};

/// What is in the way of any code for this processor or program; null: nothing.
fn missing(target: *const std.Target, zcu: *const Zcu) ?[]const u8 {
    const cpu = &target.cpu;
    if (cpu.arch.endian() != .little) return "big-endian memory";
    if (!cpu.has(.arm, .v6)) return "a processor before ARMv6";
    if ((cpu.arch == .thumb) and !cpu.has(.arm, .v7)) return "Thumb without the instructions of ARMv7 (Cortex-M0, M0+, M1 and M23)";
    if (cpu.has(.arm, .no_unaligned_access)) return "memory accesses that all have to be aligned";
    if (target.ofmt != .elf) return "an object format other than ELF";
    if (zcu.comp.config.pic) return "position-independent code (-fno-PIC -fno-PIE make programs without it)";
    return null;
}

/// Whether thread-local variables can be found.
pub fn hasThreadPointer(target: *const std.Target) bool {
    return target_util.armThreadPointer(target);
}

fn context(pt: Zcu.PerThread, mod: *const Module, func_ty: InternPool.Index, air: Air, liveness: Air.Liveness) front.Ctx {
    const target = &mod.resolved_target.result;
    const cpu: Cpu = .of(target);
    const double = cpu.fpu == .double;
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
            .round = cpu.round and double,
            .fma = cpu.fma and double,
            .clz = true,
            .ctz = true,
            .popcnt = true,
            // Those of floats need multiples of 4 even where others do not.
            .loose_float = false,
        },
        .arch = .{ .arm = .{ .fpu = cpu.fpu } },
        .tail = arm32.tail,
        .registers = if (cpu.fpu == .none) &soft_registers else &registers,
        .va_list = .{ .kind = .pointer, .max_align = 8 },
        // Calls keep it.
        .trace = .{ .loc = Loc.gp(10) },
    };
}

/// The function's code, or null when it cannot be translated: `front.why` says what is in the way.
pub fn generate(pt: Zcu.PerThread, func_index: InternPool.Index, air: *const Air, liveness: Air.Liveness) Allocator.Error!?Mir {
    const zcu = pt.zcu;
    const func = zcu.funcInfo(func_index);
    const mod = zcu.navFileScope(func.owner_nav).mod.?;
    if (missing(&mod.resolved_target.result, zcu)) |x| {
        front.why = x;
        return null;
    }
    const cx = context(pt, mod, func.ty, air.*, liveness);
    var out: ?Mir = null;
    return if (try front.drive(&cx, &func, Job{ .cx = &cx, .func = &func, .out = &out })) out.? else null;
}

/// For `front.Inliner`: a function that is not being generated yet.
pub fn summarize(pt: Zcu.PerThread, func_index: InternPool.Index, air: Air, liveness: Air.Liveness, job: front.Inliner.Kept.Job) Error!void {
    const zcu = pt.zcu;
    const func = zcu.funcInfo(func_index);
    const mod = zcu.navFileScope(func.owner_nav).mod.?;
    const cx = context(pt, mod, func.ty, air, liveness);
    return job.run(&cx);
}

// Calling conventions: ARM's AAPCS32, and the compiler's own, which is like it.

/// `Loc.sse(32 + k)` is s`k`, `Loc.sse(k)` d`k`.
fn sreg(k: usize) u32 {
    return Loc.sse(@intCast(32 + k));
}
fn dreg(k: usize) u32 {
    return Loc.sse(@intCast(k));
}

/// Floats that are the whole of a value: AAPCS32's homogeneous aggregates, and one alone.
const Floats = struct { n: u32, bits: u16 };

fn floats(b: *front.Build, ty: Type) ?Floats {
    var bits: u16 = 0;
    const n = countFloats(b, ty, &bits) orelse return null;
    if (n == 0 or n > 4 or b.tySize(ty) != n * (bits / 8)) return null;
    return .{ .n = n, .bits = bits };
}
fn countFloats(b: *front.Build, ty: Type, bits: *u16) ?u32 {
    const zcu = b.cg.pt.zcu;
    const ip = &zcu.intern_pool;
    if (!ty.hasRuntimeBits(zcu)) return 0;
    switch (ty.zigTypeTag(zcu)) {
        .float => {
            const x = ty.floatBits(b.cg.target);
            if ((x != 32 and x != 64) or (bits.* != 0 and bits.* != x)) return null;
            bits.* = x;
            return 1;
        },
        .@"struct" => {
            if (ty.containerLayout(zcu) == .@"bitpack") return null;
            var n: u32 = 0;
            for (0..ty.structFieldCount(zcu)) |k| {
                if (ty.structFieldIsComptime(k, zcu)) continue;
                n += countFloats(b, ty.fieldType(k, zcu), bits) orelse return null;
                if (n > 4) return null;
            }
            return n;
        },
        .@"union" => {
            if (ty.containerLayout(zcu) == .@"bitpack") return null;
            var n: u32 = 0;
            for (zcu.typeToUnion(ty).?.field_types.get(ip)) |t| {
                n = @max(n, countFloats(b, .fromInterned(t), bits) orelse return null);
            }
            return n;
        },
        .array => {
            const len = ty.arrayLenIncludingSentinel(zcu);
            if (len > 4) return null;
            const n = countFloats(b, ty.childType(zcu), bits) orelse return null;
            return if (n * len > 4) null else @intCast(n * len);
        },
        else => return null,
    }
}

/// Where the next argument goes by AAPCS32's rules.
const Places = struct {
    /// r0 to r3 that are taken.
    n: u32 = 0,
    /// Bytes of the stack that are.
    at: u32 = 0,
    /// s0 to s15 that are free.
    s: u32 = 0xffff,

    /// `k` registers next to each other, the first a multiple of `step`; null: from now on
    /// floats go to the stack.
    fn some(p: *Places, k: u32, step: u32) ?u32 {
        const set = (@as(u32, 1) << @intCast(k)) - 1;
        var first: u32 = 0;
        while (first + k <= 16) : (first += step) {
            const m = set << @intCast(first);
            if (p.s & m != m) continue;
            p.s &= ~m;
            return first;
        }
        p.s = 0;
        return null;
    }
    fn onStack(p: *Places, b: *front.Build, ty: Type) Error!front.Pieces {
        const size = b.tySize(ty);
        if (size > 1 << 20) return no("a large argument");
        if (isWide(b, ty)) p.at = std.mem.alignForward(u32, p.at, 8);
        defer p.at += std.mem.alignForward(u32, @intCast(size), 4);
        return b.onStack(ty, p.at);
    }
    fn general(p: *Places, b: *front.Build, ty: Type) Error!front.Pieces {
        const size = b.tySize(ty);
        if (isWide(b, ty)) p.n = std.mem.alignForward(u32, p.n, 2);
        // What does not fit is divided, but only when nothing is on the stack yet.
        if (p.n >= 4 or (4 * (4 - p.n) < size and p.at != 0)) {
            p.n = 4;
            return p.onStack(b, ty);
        }
        if (size > 1 << 20) return no("a large argument");
        const words = std.mem.alignForward(u32, @intCast(size), 4) / 4;
        const first = p.n;
        p.n = @min(4, first + words);
        p.at += 4 * (first + words - p.n);
        return inWords(b, ty, first, words);
    }
};

/// Whether it begins at a multiple of 8.
fn isWide(b: *front.Build, ty: Type) bool {
    return b.tyAlign(ty).toByteUnits().? >= 8;
}

/// A value from r`first` on, and what is beyond r3 at the start of the stack.
fn inWords(b: *front.Build, ty: Type, first: u32, words: u32) Error!front.Pieces {
    var r: front.Pieces = .{};
    whole: {
        // Its parts as they are, where each has words of its own.
        const fl = b.flat(ty) orelse break :whole;
        for (fl.off[0..fl.n], fl.ty[0..fl.n], 0..) |off, t, i| {
            const w = first + (off / 4);
            if (off % 4 != 0 or (t.size() == 8 and w == 3) or t.size() > 8) break :whole;
            for (fl.off[0..fl.n], 0..) |o, j| {
                if (i != j and o / 4 >= off / 4 and o < off + @max(4, t.size())) break :whole;
            }
        }
        for (fl.off[0..fl.n], fl.ty[0..fl.n]) |off, t| {
            const w = first + (off / 4);
            if (w >= 4) try r.add(Loc.stack(4 * (w - 4)), off, t) else try r.add(Loc.gp(@intCast(w)), off, if (t.size() < 4) .i32 else t);
        }
        return r;
    }
    var k: u32 = 0;
    while (k < words) {
        const w = first + k;
        const two = w >= 4 and k + 2 <= words;
        try r.add(if (w < 4) Loc.gp(@intCast(w)) else Loc.stack(4 * (w - 4)), 4 * k, if (two) .i64 else .i32);
        k += if (two) 2 else 1;
    }
    return r;
}

/// A value C has in general registers: an integer, a pointer or what is one of them in memory.
fn scalar(b: *front.Build, ty: Type) bool {
    const zcu = b.cg.pt.zcu;
    return switch (ty.zigTypeTag(zcu)) {
        .bool, .int, .@"enum", .error_set => true,
        .pointer => !ty.isSlice(zcu),
        .optional => ty.optionalReprIsPayload(zcu) and scalar(b, ty.optionalChild(zcu)),
        .@"struct", .@"union" => ty.containerLayout(zcu) == .@"bitpack",
        else => false,
    };
}

pub const Abi = struct {
    fpu: arm32.Fpu,

    pub fn convention(x: Abi, b: *front.Build, info: InternPool.Key.FuncType, more: []const Type, out: *front.Conv) Error!void {
        const zcu = b.cg.pt.zcu;
        const ip = &zcu.intern_pool;
        const ret: Type = .fromInterned(info.return_type);
        const named = info.param_types.get(ip);
        out.stack_align = 8;
        if (info.cc == .auto) return x.own(b, ret, named, out);
        // A processor without float registers has the convention without them, whatever it is
        // called. So do functions with variable arguments.
        const hard = info.cc == .arm_aapcs_vfp and x.fpu != .none and !info.is_var_args;
        var p: Places = .{};
        if (ret.hasRuntimeBits(zcu)) if (try cBack(b, ret, hard)) |r| {
            out.ret = .{ .value = r };
        } else {
            out.ret = .{ .memory = .{ .in = Loc.gp(0) } };
            p.n = 1;
        };
        for (0..named.len + more.len) |k| {
            if (k == named.len and info.is_var_args) out.va = va(&p);
            const ty: Type = if (k < named.len) .fromInterned(named[k]) else more[k - named.len];
            if (!ty.hasRuntimeBits(zcu)) continue;
            out.args[k] = .{ .extend = true };
            const ps = &out.args[k].?.pieces;
            const kind = ty.zigTypeTag(zcu);
            if (kind == .vector) return no("a vector in a C call");
            if (hard and kind == .float and ty.floatBits(b.cg.target) == 16) {
                if (p.some(1, 1)) |s| try ps.add(sreg(s), 0, .f32) else ps.* = try p.onStack(b, ty);
                continue;
            }
            if (hard) if (floats(b, ty)) |f| {
                if (f.bits == 32) {
                    if (p.some(f.n, 1)) |s| {
                        for (0..f.n) |i| try ps.add(sreg(s + i), 4 * i, .f32);
                        continue;
                    }
                } else if (p.some(2 * f.n, 2)) |s| {
                    for (0..f.n) |i| try ps.add(dreg((s / 2) + i), 8 * i, .f64);
                    continue;
                }
                ps.* = try p.onStack(b, ty);
                continue;
            };
            ps.* = try p.general(b, ty);
        }
        if (info.is_var_args and more.len == 0) out.va = va(&p);
        out.stack = std.mem.alignForward(u32, p.at, 8);
    }
    /// Behind the arguments with a name. The prologue stores r0 to r3 below the stack arguments,
    /// and those are 24 bytes behind the frame's address then.
    fn va(p: *const Places) front.VarArgs {
        return .{ .stack = 24, .named = p.at, .gp = .{ .regs = &.{ 0, 1, 2, 3 }, .used = p.n }, .home = .prologue };
    }

    /// Where a C function gives back its result; null: in memory whose address the caller passes.
    fn cBack(b: *front.Build, ty: Type, hard: bool) Error!?front.Passed {
        const zcu = b.cg.pt.zcu;
        const size = b.tySize(ty);
        var r: front.Passed = .{ .extend = true };
        const kind = ty.zigTypeTag(zcu);
        if (kind == .vector) return no("a vector as the result of a C function");
        if (hard) {
            if (kind == .float and ty.floatBits(b.cg.target) == 16) {
                try r.pieces.add(sreg(0), 0, .f32);
                return r;
            }
            if (floats(b, ty)) |f| {
                if (f.n <= 2) {
                    for (0..f.n) |i| {
                        if (f.bits == 32) try r.pieces.add(sreg(i), 4 * i, .f32) else try r.pieces.add(dreg(i), 8 * i, .f64);
                    }
                    return r;
                }
                // Calls have two results: here two registers of twice the size.
                if (f.bits == 64) return no("a C function that gives back three or four f64");
                try r.pieces.add(dreg(0), 0, .f64);
                if (f.n == 4) try r.pieces.add(dreg(1), 8, .f64) else try r.pieces.add(sreg(2), 8, .f32);
                return r;
            }
        }
        if (kind == .float) switch (ty.floatBits(b.cg.target)) {
            32 => {
                try r.pieces.add(Loc.gp(0), 0, .f32);
                return r;
            },
            64 => {
                try r.pieces.add(Loc.gp(0), 0, .f64);
                return r;
            },
            else => {},
        };
        if (size <= 4) {
            try r.pieces.add(Loc.gp(0), 0, .i32);
        } else if (size <= 8 and scalar(b, ty)) {
            try r.pieces.add(Loc.gp(0), 0, .i64);
        } else return null;
        return r;
    }

    /// The compiler's own: the parts of a value in r0 to r3 and d0 to d7, the rest on the stack;
    /// what has no simple parts by its address.
    fn own(x: Abi, b: *front.Build, ret: Type, named: []const InternPool.Index, out: *front.Conv) Error!void {
        const zcu = b.cg.pt.zcu;
        var n: u32 = 0;
        var nf: u32 = 0;
        var at: u32 = 0;
        if (ret.hasRuntimeBits(zcu)) if (try x.back(b, ret)) |r| {
            out.ret = .{ .value = r };
        } else {
            out.ret = .{ .memory = .{ .in = Loc.gp(0) } };
            n = 1;
        };
        for (named, out.args[0..named.len]) |t, *a| {
            const ty: Type = .fromInterned(t);
            if (!ty.hasRuntimeBits(zcu)) continue;
            a.* = .{};
            const m = &a.*.?;
            var fl: front.Flat = .{};
            if (b.flat(ty)) |y| fl = y else {
                m.by_ref = true;
                fl.n = 1;
                fl.off[0] = 0;
                fl.ty[0] = .i32;
            }
            for (fl.off[0..fl.n], fl.ty[0..fl.n]) |off, p| {
                if (p.isSse() and x.fpu != .none) {
                    if (nf < 8) {
                        try m.pieces.add(dreg(nf), off, p);
                        nf += 1;
                        continue;
                    }
                } else {
                    const words = @max(1, p.size() / 4);
                    if (n + words <= 4) {
                        try m.pieces.add(Loc.gp(@intCast(n)), off, if (p.size() < 4) .i32 else p);
                        n += words;
                        continue;
                    }
                }
                at = std.mem.alignForward(u32, at, @max(4, p.size()));
                try m.pieces.add(Loc.stack(at), off, p);
                at += @max(4, p.size());
            }
        }
        out.stack = std.mem.alignForward(u32, at, 8);
    }
    fn back(x: Abi, b: *front.Build, ty: Type) Error!?front.Passed {
        var r: front.Passed = .{};
        const fl = b.flat(ty) orelse return null;
        const hard = x.fpu != .none;
        if (fl.n == 1) {
            const t = fl.ty[0];
            try r.pieces.add(if (t.isSse() and hard) dreg(0) else Loc.gp(0), fl.off[0], if (t.size() < 4) .i32 else t);
            return r;
        }
        if (fl.n != 2) return null;
        var n: u32 = 0;
        var nf: u32 = 0;
        for (fl.off[0..2], fl.ty[0..2]) |off, t| {
            if (t.isSse() and hard) {
                try r.pieces.add(dreg(nf), off, t);
                nf += 1;
            } else if (t.size() <= 4) {
                try r.pieces.add(Loc.gp(@intCast(n)), off, .i32);
                n += 1;
            } else return null;
        }
        return r;
    }
};

/// The library's functions are C's: addresses and numbers in registers.
pub fn library(locs: []u32) front.Library {
    for (locs, 0..) |*l, i| l.* = Loc.gp(@intCast(i));
    return .{ .cc = .arm_aapcs, .second = 1, .stack = 0 };
}

pub fn clobbers() front.Clobbers {
    return .{ .gp = 0x500f, .sse = 0x00ff };
}

/// The function that names an enum's values (`emitLazy`): 64 bits in r0 and r1, a slice back.
pub const name_places = struct {
    pub const in = Loc.gp(0);
    pub const ptr = Loc.gp(0);
    pub const len = Loc.gp(1);
};

// Inline assembly.

fn findRegister(name: []const u8) ?u32 {
    if (text_asm.general(name)) |g| return Loc.gp(g);
    const f = text_asm.float(name) orelse return null;
    // Two of the 32-bit ones share a register of the optimizer, which knows them as one.
    const d = if (f.double) f.n else f.n / 2;
    return if (d < 16) Loc.sse(d) else null;
}
const registers: front.AsmRegisters = .{
    .find = findRegister,
    .gp = &.{ 3, 2, 1, 0, 4, 5, 6, 8, 9, 10 },
    .sse = &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 },
    .memory = true,
    .saves = true,
};
const soft_registers: front.AsmRegisters = .{
    .find = findRegister,
    .gp = registers.gp,
    .memory = true,
    .saves = true,
    .soft = true,
};

// Machine code.

const Job = struct {
    cx: *const front.Ctx,
    func: *const InternPool.Key.Func,
    out: *?Mir,

    pub fn attempt(j: Job, mem: []align(16) u8, insts: u32) Error!void {
        return j.once(mem, insts) catch |e| {
            // What is reported when it was the last attempt.
            if (e == error.NoSpace) front.why = "a very large function";
            return e;
        };
    }
    fn once(j: Job, mem: []align(16) u8, insts: u32) Error!void {
        const cx = j.cx;
        const zcu = cx.pt.zcu;
        var arena_state: std.heap.ArenaAllocator = .init(cx.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const cpu: Cpu = .of(cx.target);
        const info = zcu.typeToFunc(cx.fn_type).?;
        const naked = info.cc == .naked;
        var s: ir.Scratch = .{ .mem = mem };
        var f: ir.Func = undefined;
        var b = try front.start(cx, &s, &f, insts);
        if (zcu.inliner) |*in| try in.run(&b, j.func.owner_nav, &s);
        var halves = try halvesOf(&b, cpu.fpu);
        f.halves = &halves;
        var soft: arm32.softfloat.Lib = .{
            .gp_clobber = clobbers().gp,
            .sse_clobber = if (cpu.fpu == .none) 0 else clobbers().sse,
            .single = cpu.fpu == .single,
            .hard = cpu.fpu != .none and cx.target.cCallingConvention().? == .arm_aapcs_vfp,
        };
        if (cpu.fpu != .double) for (std.enums.values(arm32.softfloat.Fn)) |x| {
            soft.syms[@backingInt(x)] = try b.number(.{ .name = softName(x) orelse continue });
        };
        const conf: arm32.Config = .{
            .thumb = cpu.thumb,
            .v7 = cpu.v7,
            .narrow_atomics = cpu.narrow,
            .hdiv = cpu.hdiv,
            .vfp3 = cpu.vfp3,
            .fma = cpu.fma,
            .round = cpu.round,
            .fpu = cpu.fpu,
            .frame = !cx.mod.strip or !cx.mod.omit_frame_pointer,
            .varargs = info.is_var_args,
            .naked = naked,
            .udiv = try b.number(.{ .name = "__aeabi_uidiv" }),
            .sdiv = try b.number(.{ .name = "__aeabi_idiv" }),
            .udivmod = try b.number(.{ .name = "__aeabi_uidivmod" }),
            .sdivmod = try b.number(.{ .name = "__aeabi_idivmod" }),
            .lib_gp = clobbers().gp,
            .lib_sse = clobbers().sse,
            .soft = &soft,
        };
        front.why = "the optimizer's own passes refused it";
        try opt.optimize(&f, &s, .{ .bytes = 0 });

        const syms = b.syms[0..b.nsym];
        const texts = try arena.alloc(?text_asm.Code, syms.len);
        const sizes = try arena.alloc(u16, syms.len);
        const calls = try arena.alloc(u16, syms.len);
        // Only a function of nothing else can promise where its text is.
        const aligned = !cpu.thumb or (naked and isAligned(cx, j.func.owner_nav));
        for (syms, texts, sizes, calls) |x, *t, *size, *call| {
            t.* = null;
            size.* = if (x == .tls) tlsSize(&cpu) else addressSize(&cpu);
            call.* = 4;
            if (x == .breakpoint and cpu.thumb) call.* = 2;
            if (x != .assembly) continue;
            t.* = try textOf(cx, arena, x.assembly, .{
                .thumb = cpu.thumb,
                .v7 = cpu.v7,
                .aligned = aligned,
                .mclass = cpu.mclass,
            }, conf.frame);
            call.* = std.math.cast(u16, t.*.?.bytes.len) orelse return no("a very long text of inline assembly");
        }
        // Its instructions and the constants and copies between them.
        const room = @as(usize, insts) * 4 + 1000;
        // Blocks may be added on the way: labels last.
        const labels = try arena.alloc(u32, @as(usize, f.nb) * 3 + 1000);
        @memset(labels, none);
        var words: arm32.Words = .{
            .b = try arena.alloc(u8, room * 8),
            .isa = .{ .thumb = cpu.thumb },
            .labels = labels,
            .starts = try arena.alloc(u32, room),
            .jumps = try arena.alloc(arm32.Words.Jump, room),
            .refs = try arena.alloc(arm32.Words.Ref, room),
            .sym_bytes = addressSize(&cpu),
            .each = sizes,
            .each_call = calls,
        };
        front.why = "an operation, a jump or a frame that the processor has no instructions for";
        try arm32.generate(&f, &s, conf, &words);
        front.why = "a far jump";
        try words.finish();
        j.out.* = try finish(cx, &cpu, &words, syms, texts, aligned);
    }
};

/// Whether a function of this name begins at a multiple of 4.
fn isAligned(cx: *const front.Ctx, nav: InternPool.Nav.Index) bool {
    const zcu = cx.pt.zcu;
    return switch (zcu.intern_pool.getNav(nav).resolved.?.@"align") {
        .none => cx.mod.optimize_mode != .small,
        else => |x| x.compare(.gte, .@"4"),
    };
}

/// ARM's names for the library's functions; null: it has none.
fn softName(x: arm32.softfloat.Fn) ?[]const u8 {
    return switch (x) {
        .fsqrt => "sqrtf",
        .dsqrt => "sqrt",
        .fneg, .fabs, .fmin, .fmax, .dneg, .dabs, .dmin, .dmax => null,
        inline else => |y| "__aeabi_" ++ @tagName(y),
    };
}

/// What the library does for integers of 64 bits.
fn halvesOf(b: *front.Build, fpu: arm32.Fpu) Error!ir.Halves {
    const T = ir.Halves.Helper;
    const four = [6]u32{ Loc.gp(0), Loc.gp(1), Loc.gp(2), Loc.gp(3), none, none };
    // An address, a value at an even register, how strong.
    const value = [6]u32{ Loc.gp(0), Loc.gp(2), Loc.gp(3), Loc.stack(0), none, none };
    const low = [2]u32{ Loc.gp(0), Loc.gp(1) };
    const high = [2]u32{ Loc.gp(2), Loc.gp(3) };
    const S = struct {
        fn helper(build: *front.Build, name: []const u8, args: [6]u32, ret: [2]u32, stack: u32) Error!T {
            return .{ .sym = try build.number(.{ .name = name }), .args = args, .ret = ret, .stack = stack };
        }
    };
    return .{
        .pack = fpu != .none,
        .gp_clobber = clobbers().gp,
        .sse_clobber = if (fpu == .none) 0 else clobbers().sse,
        .udiv = try S.helper(b, "__aeabi_uldivmod", four, low, 0),
        .sdiv = try S.helper(b, "__aeabi_ldivmod", four, low, 0),
        .urem = try S.helper(b, "__aeabi_uldivmod", four, high, 0),
        .srem = try S.helper(b, "__aeabi_ldivmod", four, high, 0),
        .from_f32 = try S.helper(b, "__aeabi_f2lz", four, low, 0),
        .from_f64 = try S.helper(b, "__aeabi_d2lz", four, low, 0),
        .load = try S.helper(b, "__atomic_load_8", four, low, 0),
        .store = try S.helper(b, "__atomic_store_8", value, .{ none, none }, 8),
        .swap = try S.helper(b, "__atomic_exchange_8", value, low, 8),
        .fetchadd = try S.helper(b, "__atomic_fetch_add_8", value, low, 8),
        .cas = try S.helper(b, "__atomic_compare_exchange_8", .{ Loc.gp(0), Loc.gp(1), Loc.gp(2), Loc.gp(3), Loc.stack(0), Loc.stack(4) }, .{ none, none }, 8),
    };
}

/// The machine code of inline assembly, with the stores of `reg.save` behind it.
fn textOf(cx: *const front.Ctx, arena: Allocator, a: *const front.Assembly, o: text_asm.Options, record: bool) Error!text_asm.Code {
    const text = cx.air.unwrapAsm(a.inst);
    const ops = try arena.alloc(text_asm.Operand, a.places.len);
    for ([_]usize{ 0, text.outputs.len }, 0..) |first, inputs| {
        var it = if (inputs == 1) text.iterateInputs() else text.iterateOutputs();
        while (it.next()) |x| {
            const op = &ops[first + x.index];
            op.* = .{ .name = x.name, .is = undefined };
            switch (a.places[first + x.index]) {
                .reg => |r| {
                    const loc: Loc = @bitCast(r.loc);
                    const n: u8 = @intCast(loc.n);
                    switch (loc.kind) {
                        .gp => {
                            // The optimizer keeps some for itself.
                            const frame: u8 = if (o.thumb) 7 else 11;
                            const last = if (r.ty == .f64) n + 1 else n;
                            if (last >= 12 or (record and (n == frame or last == frame))) return no("that register for an operand of inline assembly");
                            op.is = if (r.mem) .{ .mem = n } else .{ .reg = n };
                        },
                        .sse => {
                            // One with an odd number is the upper half of a register.
                            const name = std.mem.trimStart(u8, x.constraint, "=+&{");
                            if (std.mem.endsWith(u8, name, "}")) if (text_asm.float(name[0 .. name.len - 1])) |y| {
                                if (y.double != (r.ty == .f64) or (!y.double and y.n % 2 != 0)) return no("that register for an operand of inline assembly");
                            };
                            op.is = if (r.ty == .f64) .{ .double = as.vec + n } else .{ .reg = as.vec + n };
                        },
                        .stack => return no("an operand of inline assembly on the stack"),
                    }
                },
                .imm => |k| op.is = .{ .imm = k },
                .sym => |k| op.is = .{ .sym = .{ .id = k.id, .off = k.off } },
            }
        }
    }
    const c = text_asm.assemble(arena, text.source, ops, o) catch |e| switch (e) {
        error.OutOfMemory => |x| return x,
        error.Unsupported => return no(text_asm.why),
    };
    if (c.bytes.len % @as(usize, if (o.thumb) 2 else 4) != 0) return no("inline assembly that ends inside an instruction");
    var stores: std.ArrayList(u8) = .empty;
    for (a.places) |place| switch (place) {
        .reg => |r| if (r.save) |off| {
            const loc: Loc = @bitCast(r.loc);
            const at: Loc = @bitCast(a.save_at);
            // Without registers for floats one of 32 bits is where an integer would be.
            if (loc.kind == .gp and r.ty == .f64) return no("more than two outputs of inline assembly, one of them an f64");
            const x = try as.encode(.{
                .op = .str,
                .ty = if (loc.kind == .gp and r.ty == .f32) .i32 else r.ty,
                .d = @intCast(if (loc.kind == .sse) as.vec + loc.n else loc.n),
                .a = @intCast(at.n),
                .imm = off,
            }, 0, .{ .thumb = o.thumb });
            try stores.appendSlice(arena, x.b[0..x.n]);
        },
        else => {},
    };
    if (stores.items.len == 0) return c;
    return .{ .bytes = try std.mem.concat(arena, u8, &.{ c.bytes, stores.items }), .fixes = c.fixes };
}

// Addresses.

fn addressSize(cpu: *const Cpu) u16 {
    return if (cpu.v7) 8 else 12;
}
fn tlsSize(cpu: *const Cpu) u16 {
    return if (cpu.thumb) 18 else 20;
}
fn put32(b: []u8, x: u32) void {
    std.mem.writeInt(u32, b[0..4], x, .little);
}
/// A long Thumb instruction: two halves, the upper one first.
fn putHalves(b: []u8, x: u32) void {
    std.mem.writeInt(u16, b[0..2], @intCast(x >> 16), .little);
    std.mem.writeInt(u16, b[2..4], @truncate(x), .little);
}
fn put16(b: []u8, x: u16) void {
    std.mem.writeInt(u16, b[0..2], x, .little);
}

/// Where in the instructions the linker's part is.
const Hole = struct { at: u32, kind: Mir.Kind };
const Holes = struct { h: [2]Hole, n: usize };

/// Register `d` gets a symbol's address: `addressSize` bytes.
fn address(cpu: *const Cpu, b: []u8, d: u8) ir.Error!Holes {
    if (cpu.v7) {
        for ([_]as.Op{ .movw, .movt }, 0..) |op, k| {
            const x = try as.encode(.{ .op = op, .d = d, .imm = 0 }, 0, .{ .thumb = cpu.thumb });
            if (x.n != 4) return error.Unsupported;
            @memcpy(b[4 * k ..][0..4], x.b[0..4]);
        }
        return .{ .h = .{ .{ .at = 0, .kind = .movw }, .{ .at = 4, .kind = .movt } }, .n = 2 };
    }
    // ldr d, [pc]; b over it; the address
    put32(b, 0xe59f0000 | (@as(u32, d) << 12));
    put32(b[4..], 0xea000000);
    put32(b[8..], 0);
    return .{ .h = .{ .{ .at = 8, .kind = .abs }, undefined }, .n = 1 };
}
/// Register `d` gets the address of this thread's copy of a variable: `tlsSize` bytes. Changes r12.
fn threadLocal(cpu: *const Cpu, b: []u8, d: u8) Holes {
    const r: u32 = d;
    if (cpu.thumb) {
        // The number may stand at any even address: it is read as one that is not aligned.
        putHalves(b, 0xee1d0f70 | (r << 12)); // mrc p15, 0, d, c13, c0, 3
        put16(b[4..], 0x46fc); // mov ip, pc: 8 bytes from the start
        putHalves(b[6..], 0xf8dcc004); // ldr.w ip, [ip, #4]
        put16(b[10..], 0xe001); // b over the number
        put32(b[12..], 0);
        put16(b[16..], @intCast(0x4460 | ((r & 8) << 4) | (r & 7))); // add d, ip
        return .{ .h = .{ .{ .at = 12, .kind = .tls }, undefined }, .n = 1 };
    }
    put32(b, 0xee1d0f70 | (r << 12));
    put32(b[4..], 0xe59fc000); // ldr ip, [pc]
    put32(b[8..], 0xea000000);
    put32(b[12..], 0);
    put32(b[16..], 0xe080000c | (r << 16) | (r << 12)); // add d, d, ip
    return .{ .h = .{ .{ .at = 12, .kind = .tls }, undefined }, .n = 1 };
}

fn finish(cx: *const front.Ctx, cpu: *const Cpu, w: *arm32.Words, syms: []const front.Sym, texts: []const ?text_asm.Code, aligned: bool) Error!Mir {
    const gpa = cx.gpa;
    var refs: std.ArrayList(Mir.Ref) = .empty;
    errdefer {
        Mir.free(gpa, refs.items);
        refs.deinit(gpa);
    }
    const pipe: i64 = if (cpu.thumb) 4 else 8;
    for (w.refs[0..w.nr]) |r| {
        const bytes = w.b[r.at..w.n];
        const x = syms[r.m.aux];
        if (r.m.op == .tail) {
            try refs.append(gpa, .{ .at = r.at, .kind = .jump, .addend = @intCast(-pipe), .target = try targetOf(gpa, x) });
        } else if (r.m.op == .bl) switch (x) {
            .breakpoint => if (cpu.thumb) put16(bytes, 0xbe00) else put32(bytes, 0xe1200070),
            .assembly => {
                const c = &texts[r.m.aux].?;
                // `aligned` was said before it was known where the text stands.
                if (aligned and r.at % 4 != 0) return no("a second inline assembly that is not at a multiple of 4");
                @memcpy(bytes[0..c.bytes.len], c.bytes);
                for (c.fixes) |k| {
                    const near = k.kind == .call or k.kind == .jump;
                    try refs.append(gpa, .{
                        .at = r.at + k.at,
                        .kind = switch (k.kind) {
                            .call => .call,
                            .jump => .jump,
                            .movw => .movw,
                            .movt => .movt,
                            .abs => .abs,
                            .rel => .rel,
                        },
                        .addend = std.math.cast(i32, k.off - (if (near) pipe else 0)) orelse return no("an offset in inline assembly"),
                        .target = switch (k.target) {
                            .sym => |id| try targetOf(gpa, syms[id]),
                            .name => |name| .{ .name = try gpa.dupe(u8, name) },
                        },
                    });
                }
            },
            else => try refs.append(gpa, .{ .at = r.at, .kind = .call, .addend = @intCast(-pipe), .target = try targetOf(gpa, x) }),
        } else {
            // The way to it goes through that one.
            if (x == .tls and r.m.d == 12) return no("a thread-local variable in r12");
            const h = if (x == .tls) threadLocal(cpu, bytes, r.m.d) else try address(cpu, bytes, r.m.d);
            const off = std.math.cast(i32, r.m.imm) orelse return no("a far address");
            for (h.h[0..h.n]) |k| try refs.append(gpa, .{ .at = r.at + k.at, .kind = k.kind, .addend = off, .target = try targetOf(gpa, x) });
        }
    }
    const code = try gpa.dupe(u8, w.b[0..w.n]);
    errdefer gpa.free(code);
    return .{ .code = code, .refs = try refs.toOwnedSlice(gpa), .thumb = cpu.thumb };
}
fn targetOf(gpa: Allocator, x: front.Sym) Error!Mir.Target {
    return switch (x) {
        .nav, .tls => |nav| .{ .nav = nav },
        .uav => |uav| .{ .uav = uav },
        .name => |name| .{ .name = try gpa.dupe(u8, name) },
        .lazy => |ty| .{ .lazy = .{ .kind = .const_data, .ty = ty } },
        .lazy_code => |ty| .{ .lazy = .{ .kind = .code, .ty = ty } },
        .breakpoint, .assembly, .cas16 => no("the address of an instruction"),
    };
}

/// The function that finds the name of an enum's value, see `name_places`.
pub fn emitLazy(
    lf: *link.File,
    pt: Zcu.PerThread,
    lazy: link.File.LazySymbol,
    atom_id: link.File.AtomId,
    w: *std.Io.Writer,
) (link.EmitError || error{Unsupported})!void {
    const zcu = pt.zcu;
    const ip = &zcu.intern_pool;
    const ty: Type = .fromInterned(lazy.ty);
    const target = zcu.getTarget();
    if (ty.zigTypeTag(zcu) != .@"enum" or missing(target, zcu) != null) return error.Unsupported;
    const names = ip.loadEnumType(lazy.ty).field_names;
    var arena_state: std.heap.ArenaAllocator = .init(zcu.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cpu: Cpu = .of(target);
    const labels = try arena.alloc(u32, names.len + 1);
    @memset(labels, none);
    var p: arm32.Words = .{
        .b = try arena.alloc(u8, 100 * (names.len + 1)),
        .isa = .{ .thumb = cpu.thumb },
        .labels = labels,
        .starts = try arena.alloc(u32, 25 * (names.len + 1)),
        .jumps = try arena.alloc(arm32.Words.Jump, 2 * names.len + 1),
        .refs = try arena.alloc(arm32.Words.Ref, names.len + 1),
        .sym_bytes = addressSize(&cpu),
    };
    table(pt, ty, names, &cpu, &p) catch |e| switch (e) {
        error.NoSpace => unreachable, // more than enough above
        else => |x| return x,
    };
    var refs: std.ArrayList(Mir.Ref) = .empty;
    for (p.refs[0..p.nr]) |r| {
        const h = address(&cpu, p.b[r.at..p.n], r.m.d) catch return error.Unsupported;
        for (h.h[0..h.n]) |k| try refs.append(arena, .{
            .at = r.at + k.at,
            .kind = k.kind,
            .addend = std.math.cast(i32, r.m.imm) orelse return error.Unsupported,
            .target = .{ .lazy = .{ .kind = .const_data, .ty = lazy.ty } },
        });
    }
    const mir: Mir = .{ .code = p.b[0..p.n], .refs = refs.items, .thumb = cpu.thumb };
    return mir.put(lf, pt, atom_id, w);
}
fn table(pt: Zcu.PerThread, ty: Type, names: anytype, cpu: *const Cpu, p: *arm32.Words) (ir.Error || Allocator.Error || error{Canceled})!void {
    const zcu = pt.zcu;
    const ip = &zcu.intern_pool;
    var off: i64 = 0;
    for (0..names.len) |k| {
        const len = names.get(ip)[k].length(ip);
        const val = try pt.enumValueFieldIndex(ty, @intCast(k));
        var space: Value.BigIntSpace = undefined;
        var both: [8]u8 = undefined;
        val.toBigInt(&space, zcu).writeTwosComplement(&both, .little);
        for (0..2) |half| {
            try number(cpu, p, 2, std.mem.readInt(u32, both[4 * half ..][0..4], .little));
            try p.inst(.{ .op = .cmp, .a = @intCast(half), .b = 2 });
            try p.inst(.{ .op = .b, .cc = .ne, .aux = @intCast(k) });
        }
        try p.inst(.{ .op = .sym, .d = 0, .aux = 0, .imm = off });
        try number(cpu, p, 1, @intCast(len));
        try p.inst(.{ .op = .bx, .a = as.lr });
        try p.label(@intCast(k));
        off += @intCast(len + 1);
    }
    // Not reached: the caller has made sure that there is a name.
    try p.inst(.{ .op = .udf });
    return p.finish();
}
/// Register `d` gets a number.
fn number(cpu: *const Cpu, p: *arm32.Words, d: u8, x: u32) ir.Error!void {
    if (as.fits(x, cpu.thumb)) return p.inst(.{ .op = .mov, .d = d, .imm = x });
    if (cpu.v7) {
        try p.inst(.{ .op = .movw, .d = d, .imm = x & 0xffff });
        if (x >> 16 != 0) try p.inst(.{ .op = .movt, .d = d, .imm = x >> 16 });
        return;
    }
    try p.inst(.{ .op = .mov, .d = d, .imm = x & 0xff });
    for ([_]u5{ 8, 16, 24 }) |k| {
        const y = x & (@as(u32, 0xff) << k);
        if (y != 0) try p.inst(.{ .op = .orr, .d = d, .a = d, .imm = y });
    }
}
