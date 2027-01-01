//! LoongArch, 64 bits and 32, in every mode of optimization: the machine code of zpm's
//! optimizer (`sig_opt`) and where its addresses go. The translation to the optimizer's form is
//! ../opt.sig; inline assembly is asm.sig.

const std = @import("std");
const opt = @import("sig_opt");
const front = @import("../opt.sig");
const debug_lines = @import("../debug_lines.sig");
const debug_vars = @import("../debug_vars.sig");
const Dwarf2 = link.File.Dwarf2;
const codegen = @import("../../codegen.sig");
const Air = @import("../../Air.sig");
const Zcu = @import("../../Zcu.sig");
const InternPool = @import("../../InternPool.sig");
const Module = @import("../../Module.sig");
const Type = @import("../../Type.sig");
const link = @import("../../link.sig");
const text = @import("asm.sig");
const coverage = @import("../coverage.sig");

const ir = opt.ir;
const loong = opt.loongarch64;
const as = loong.as;
const M = as.M;
const Ty = ir.Ty;
const none = ir.none;
const no = front.no;
const Error = front.Error;

const a0 = 4;
const t0 = 12;
const t1 = 13;
/// The generator's own; a tail call goes by way of it.
const t8 = 20;
const t6 = 18;
const t7 = 19;
/// Keeps the address of the error return trace between functions.
const s8 = 31;

/// What a function becomes; part of `Mir`.
pub const Code = struct {
    bytes: []const u8,
    /// By `at`.
    relocs: []const Reloc,
    lines: []const Line,
    /// Of `Target.name`.
    names: []const u8,
    /// Where the code behind each counting for `-ffuzz` is.
    points: []const u32 = &.{},
    /// How the frame is undone, by places in the code.
    frame: []const Frame = &.{},
    naked: bool = false,
    /// For debuggers.
    vars: debug_vars.Vars = .{},

    pub const Frame = struct { at: u32, op: loong.Unwind.Op };
    pub const Reloc = struct { at: u32, kind: text.Kind, target: Target, off: i64 = 0, count: bool = false };
    pub const Target = union(enum) {
        nav: InternPool.Nav.Index,
        uav: InternPool.Key.Ptr.BaseAddr.Uav,
        lazy: link.File.LazySymbol,
        name: struct { at: u32, len: u32 },
    };
    pub const Line = debug_lines.Line;

    pub fn deinit(c: *Code, gpa: std.mem.Allocator) void {
        gpa.free(c.bytes);
        gpa.free(c.relocs);
        gpa.free(c.lines);
        gpa.free(c.names);
        gpa.free(c.points);
        gpa.free(c.frame);
        c.vars.deinit(gpa);
        c.* = undefined;
    }

    /// How a caller's registers are found from any place in the code.
    pub fn unwinding(c: *const Code, d: *Dwarf2.WipFunc) link.Error!void {
        if (c.naked) return d.genCfa(0, .{ .undefined = Dwarf2.loongarch.ra });
        // The table's writer does not go back to the old state itself.
        const Cfa = struct { reg: u8 = Dwarf2.loongarch.sp, off: i64 = 0 };
        var now: Cfa = .{};
        var before = now;
        for (c.frame) |x| {
            // Behind the last return there is nothing to say.
            if (x.at >= c.bytes.len) break;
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

    /// Writes the function `atom_index` and tells the linker where its addresses go.
    pub fn emit(c: *const Code, lf: *link.File, pt: Zcu.PerThread, atom_index: link.File.AtomId, w: *std.Io.Writer) link.EmitError!void {
        const elf = lf.cast(.elf2).?;
        try w.writeAll(c.bytes);
        const first_point: i64 = @intCast(pt.zcu.fuzz_points.items.len);
        for (c.relocs) |r| {
            const sym: link.File.SymbolId = switch (r.target) {
                .nav => |x| try lf.navSymbol(x),
                .uav => |x| try lf.uavSymbol(pt, x.val, Type.fromInterned(x.orig_ty).ptrAlignment(pt.zcu)),
                .lazy => |x| try elf.lazySymbol(x),
                .name => |x| try elf.externSymbol(.{
                    .name = c.names[x.at..][0..x.len],
                    .lib_name = null,
                    .type = switch (r.kind) {
                        .call, .b16, .b21, .b26 => .FUNC,
                        else => .NOTYPE,
                    },
                }),
            };
            try elf.addAtomReloc(atom_index, r.at, sym, if (r.count) r.off + first_point else r.off, .{ .LARCH = switch (r.kind) {
                .call => .CALL36,
                .b16 => .B16,
                .b21 => .B21,
                .b26 => .B26,
                .pc_hi => .PCALA_HI20,
                .pc_lo => .PCALA_LO12,
                .got_hi => .GOT_PC_HI20,
                .got_lo => .GOT_PC_LO12,
                .ie_hi => .TLS_IE_PC_HI20,
                .ie_lo => .TLS_IE_PC_LO12,
                .le_hi => .TLS_LE_HI20,
                .le_lo => .TLS_LE_LO12,
            } });
        }
    }
};

fn context(pt: Zcu.PerThread, mod: *const Module, func_ty: InternPool.Index, air: Air, liveness: Air.Liveness) front.Ctx {
    const target = &mod.resolved_target.result;
    const abi: Abi = .of(target);
    // Those of 32 bits may be all the processor computes with; the library does the others then.
    // Where a float has the registers of a convention without floats, a processor of 32 bits
    // needs two for an f64: such programs compute with the library.
    const float = target.cpu.has(.loongarch, .f) and (abi.word == 8 or abi.float >= 4);
    const double = hasDouble(target) and (abi.word == 8 or abi.float >= 8);
    return .{
        .gpa = pt.zcu.gpa,
        .pt = pt,
        .air = air,
        .liveness = liveness,
        .mod = mod,
        .target = target,
        .fn_type = .fromInterned(func_ty),
        // Counting ones takes a few more instructions than the others.
        .can = .{ .strict = @import("../../cfront/cfront.sig").strict(&target.cpu), .vec = false, .round = float, .fma = float, .sqrt = float, .float = float, .double = double, .clz = true, .ctz = true, .popcnt = true },
        .arch = .{ .loongarch64 = abi },
        .registers = &registers,
        .va_list = .{ .kind = .pointer, .max_align = if (abi.word == 8) 16 else 8 },
        // As zpm wants it: the return address, which the epilogue reads again.
        .tail = ir.Loc.gp(as.ra),
        .trace = .{ .loc = ir.Loc.gp(s8) },
    };
}
fn hasDouble(target: *const std.Target) bool {
    return target.cpu.has(.loongarch, .f) and target.cpu.has(.loongarch, .d);
}
/// Bytes of the largest float that has a register as an argument.
fn floatOf(target: *const std.Target) u8 {
    return switch (target.abi.float()) {
        .soft => 0,
        .hard32 => 4,
        .hard64 => 8,
    };
}
/// What no function can be made without, or null.
fn missing(mod: *const Module) ?[]const u8 {
    const target = &mod.resolved_target.result;
    if (target.abi.float() == .hard64 and !hasDouble(target)) return "a convention for floats of 64 bits without the feature d";
    if (target.abi.float() == .hard32 and !target.cpu.has(.loongarch, .f)) return "a convention for floats without the feature f";
    return switch (mod.code_model) {
        .large, .extreme => "the extreme code model",
        else => null,
    };
}

/// The function's code. There is no other way: what cannot be translated is an error.
pub fn generate(lf: *link.File, pt: Zcu.PerThread, func_index: InternPool.Index, air: *const Air, liveness: *const ?Air.Liveness) codegen.Error!Code {
    const zcu = pt.zcu;
    const func = zcu.funcInfo(func_index);
    const mod = zcu.navFileScope(func.owner_nav).mod.?;
    if (lf.cast(.elf2) == null) return zcu.codegenFail(func.owner_nav, "LoongArch: the linker {t} is not supported", .{lf.tag});
    if (missing(mod)) |x| return zcu.codegenFail(func.owner_nav, "LoongArch: {s} not supported", .{x});
    var cx = context(pt, mod, func.ty, air.*, liveness.*.?);
    cx.func = &func;
    var out: Code = undefined;
    front.why = "too large";
    if (try front.driveVars(&cx, &func, Job{ .cx = &cx, .func = &func, .out = &out })) return out;
    return zcu.codegenFail(func.owner_nav, "LoongArch: not supported: {s}", .{front.why});
}

/// For `front.Inliner`: a function that is not being generated yet.
pub fn summarize(pt: Zcu.PerThread, func_index: InternPool.Index, air: Air, liveness: Air.Liveness, job: front.Inliner.Kept.Job) Error!void {
    const zcu = pt.zcu;
    const func = zcu.funcInfo(func_index);
    const mod = zcu.navFileScope(func.owner_nav).mod.?;
    const cx = context(pt, mod, func.ty, air, liveness);
    return job.run(&cx);
}

/// The calling conventions lp64s, lp64f, lp64d, ilp32s, ilp32f and ilp32d of the psABI. The compiler's
/// own convention is the same.
pub const Abi = struct {
    /// Bytes of a general register.
    word: u8,
    /// Without the feature 32s: the smallest processor of 32 bits.
    reduced: bool,
    /// Floats of up to so many bytes travel in registers of their own.
    float: u8,

    fn of(target: *const std.Target) Abi {
        const small = target.ptrBitWidth() == 32;
        return .{
            .word = if (small) 4 else 8,
            .reduced = small and !target.cpu.has(.loongarch, .@"32s"),
            .float = floatOf(target),
        };
    }
    fn wordTy(x: Abi) Ty {
        return if (x.word == 4) .i32 else .i64;
    }

    const State = struct {
        gp: u8 = 0,
        fp: u8 = 0,
        stack: u32 = 0,
    };
    /// The one or two parts of a value as C sees it.
    const Parts = struct {
        n: usize = 0,
        off: [2]u32 = undefined,
        size: [2]u32 = undefined,
        float: [2]bool = undefined,

        fn add(x: *Parts, off: u64, size: u64, most: u8, float: bool) bool {
            if (x.n == 2 or size > most) return false;
            x.off[x.n] = @intCast(off);
            x.size[x.n] = @intCast(size);
            x.float[x.n] = float;
            x.n += 1;
            return true;
        }
    };

    pub fn convention(x: Abi, b: *front.Build, info: InternPool.Key.FuncType, more: []const Type, out: *front.Conv) Error!void {
        const zcu = b.cg.pt.zcu;
        const c = info.cc != .auto;
        var s: State = .{};
        const ret: Type = .fromInterned(info.return_type);
        if (!ret.isNoReturn(zcu) and ret.hasRuntimeBits(zcu)) {
            var p: Parts = .{};
            if (b.tySize(ret) > 2 * x.word and !x.inFloats(b, ret, &p)) {
                out.ret = .{ .memory = .{ .in = ir.Loc.gp(a0) } };
                s.gp = 1;
            } else {
                var r: State = .{};
                out.ret = .{ .value = try x.place(b, ret, &r, true, c) };
            }
        }
        const types = info.param_types.get(&zcu.intern_pool);
        for (types, out.args[0..types.len]) |t, *o| {
            const ty: Type = .fromInterned(t);
            if (ty.hasRuntimeBits(zcu)) o.* = try x.place(b, ty, &s, true, c);
        }
        if (info.is_var_args) out.va = .{
            .stack = 8 * @as(u32, x.word),
            .named = s.stack,
            .gp = .{ .regs = &.{ 4, 5, 6, 7, 8, 9, 10, 11 }, .used = s.gp },
            .home = .prologue,
        };
        for (more, out.args[types.len..][0..more.len]) |ty, *o| {
            if (ty.hasRuntimeBits(zcu)) o.* = try x.place(b, ty, &s, false, c);
        }
        out.stack = std.mem.alignForward(u32, s.stack, 16);
        out.stack_align = 16;
    }

    /// `named`: not a variable argument. `c`: another language's compiler has to agree.
    fn place(x: Abi, b: *front.Build, ty: Type, s: *State, named: bool, c: bool) Error!front.Passed {
        var r: front.Passed = .{ .extend = true };
        const size = b.tySize(ty);
        var p: Parts = .{};
        if (named and x.inFloats(b, ty, &p)) regs: {
            var floats: u8 = 0;
            for (p.float[0..p.n]) |f| floats += @intFromBool(f);
            const ints = @as(u8, @intCast(p.n)) - floats;
            if (s.fp + floats <= 8 and s.gp + ints <= 8) {
                // Whether the parts are those of `Build.flat`, so that each is a value already.
                const fl = b.flat(ty);
                var same = fl != null and fl.?.n == p.n;
                if (same) for (fl.?.off[0..p.n], p.off[0..p.n]) |m, n| {
                    if (m != n) same = false;
                };
                var halves = false;
                for (p.size[0..p.n], p.float[0..p.n]) |n, float| {
                    if (float and n == 2 and !same) halves = true;
                }
                // Not one value but memory: its upper half is not ones. Only another language
                // minds in which registers it goes.
                if (halves and !c) break :regs;
                for (p.off[0..p.n], p.size[0..p.n], p.float[0..p.n]) |off, n, float| {
                    if (float) {
                        // An f16 fills a register as an f32 whose upper half is ones: `Build` does
                        // that to a value, not to memory.
                        if (n == 2 and !same) return no("f16 in an array as an argument");
                        try r.pieces.add(ir.Loc.sse(s.fp), off, if (n == 8) .f64 else .f32);
                        s.fp += 1;
                    } else {
                        const t: Ty = if (same) x.wordTy() else Ty.int(@intCast(n));
                        if (t == .void) return no("argument of an odd size");
                        try r.pieces.add(ir.Loc.gp(a0 + s.gp), off, t);
                        s.gp += 1;
                    }
                }
                return r;
            }
        }
        if (size > 2 * x.word) {
            r.by_ref = true;
            try x.words(s, &r.pieces, x.word, x.word, false, named);
            return r;
        }
        // A number of 64 bits stays one where both halves of it are next to each other.
        const whole = x.word == 4 and size > 4 and if (b.flat(ty)) |fl| fl.n == 1 else false;
        try x.words(s, &r.pieces, size, b.tyAlign(ty).toByteUnits().?, whole, named);
        return r;
    }
    /// General registers, then the stack.
    fn words(x: Abi, s: *State, r: *front.Pieces, size: u64, al: u64, whole: bool, named: bool) Error!void {
        const two = al >= 2 * x.word;
        // Only variable arguments of two words begin at an even register.
        if (!named and two) s.gp = std.mem.alignForward(u8, s.gp, 2);
        if (s.gp >= 8 and two) s.stack = std.mem.alignForward(u32, s.stack, 2 * x.word);
        if (whole and s.gp + 2 <= 8) {
            try r.add(ir.Loc.gp(a0 + s.gp), 0, .i64);
            s.gp += 2;
            return;
        }
        if (whole and s.gp >= 8) {
            try r.add(ir.Loc.stack(s.stack), 0, .i64);
            s.stack += 8;
            return;
        }
        var off: u64 = 0;
        while (off < size) : (off += x.word) {
            if (s.gp < 8) {
                try r.add(ir.Loc.gp(a0 + s.gp), off, x.wordTy());
                s.gp += 1;
                continue;
            }
            try r.add(ir.Loc.stack(s.stack), off, x.wordTy());
            s.stack += x.word;
        }
    }
    /// Whether `ty` is one or two parts and a float among them: registers for floats may take it. With
    /// 32 bits that may be more than two general ones hold: two f64.
    fn inFloats(x: Abi, b: *front.Build, ty: Type, out: *Parts) bool {
        if (x.float == 0 or b.tySize(ty) > 16 or !x.parts(b, ty, 0, out) or out.n == 0) return false;
        return out.float[0] or (out.n == 2 and out.float[1]);
    }
    /// Whether `ty` has at most two parts.
    fn parts(x: Abi, b: *front.Build, ty: Type, off: u64, out: *Parts) bool {
        const zcu = b.cg.pt.zcu;
        if (!ty.hasRuntimeBits(zcu)) return true;
        const size = b.tySize(ty);
        switch (ty.zigTypeTag(zcu)) {
            .float => return switch (ty.floatBits(b.cg.target)) {
                16, 32, 64 => out.add(off, size, x.float, true),
                else => false,
            },
            .bool, .int, .@"enum", .error_set => return out.add(off, size, x.word, false),
            .pointer => return !ty.isSlice(zcu) and out.add(off, size, x.word, false),
            .optional => return ty.optionalReprIsPayload(zcu) and x.parts(b, ty.optionalChild(zcu), off, out),
            .@"struct" => {
                if (ty.containerLayout(zcu) == .@"bitpack") return out.add(off, size, x.word, false);
                for (0..ty.structFieldCount(zcu)) |i| {
                    if (ty.structFieldIsComptime(i, zcu)) continue;
                    if (!x.parts(b, ty.fieldType(i, zcu), off + ty.structFieldOffset(i, zcu), out)) return false;
                }
                return true;
            },
            .array => {
                const child = ty.childType(zcu);
                const n = ty.arrayLenIncludingSentinel(zcu);
                if (!child.hasRuntimeBits(zcu)) return true;
                if (n > 2) return false;
                for (0..@as(usize, @intCast(n))) |i| if (!x.parts(b, child, off + i * child.abiSize(zcu), out)) return false;
                return true;
            },
            else => return false,
        }
    }

    pub fn clobbers(x: Abi) front.Clobbers {
        // ra, a0-a7, t0-t8; fa0-fa7, ft0-ft15. Of the others a convention for floats of 32 bits only
        // keeps the lower half, and one without floats nothing.
        return .{ .gp = 0x001f_fff2, .sse = if (x.float == 8) 0x00ff_ffff else 0xffff_ffff };
    }
};

pub fn library(target: *const std.Target, locs: []u32) front.Library {
    for (locs, 0..) |*l, i| l.* = ir.Loc.gp(@intCast(a0 + i));
    return .{ .cc = if (target.ptrBitWidth() == 32) .loongarch32_ilp32 else .loongarch64_lp64, .first = a0, .second = a0 + 1, .stack = 0 };
}
/// Where a function that names enum values takes the value, always of 64 bits, and gives back the
/// slice.
pub fn nameRegs(in: *[1]u32) [2]u32 {
    in[0] = ir.Loc.gp(a0);
    return .{ ir.Loc.gp(a0), ir.Loc.gp(a0 + 1) };
}

const registers: front.AsmRegisters = .{
    .find = &find,
    .gp = &.{ 12, 13, 14, 15, 16, 17, 11, 10, 9, 8, 7, 6, 5, 4 },
    .sse = &.{ 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 7, 6, 5, 4, 3, 2, 1, 0 },
    .memory = true,
    .saves = true,
};
fn find(name: []const u8) ?u32 {
    const x = if (name.len != 0 and name[0] == '$') name[1..] else name;
    // A vector register is a float's, only longer.
    if (x.len > 2 and (x[0] == 'v' or x[0] == 'x') and x[1] == 'r') return ir.Loc.sse(text.register(x[1..]) orelse return null);
    const g = text.register(x) orelse return null;
    if (g < as.vec) return ir.Loc.gp(g);
    return if (g < 2 * as.vec) ir.Loc.sse(g - as.vec) else null;
}
/// As zpm numbers them.
fn number(loc: u32) u8 {
    const l: ir.Loc = @bitCast(loc);
    return @intCast(if (l.kind == .sse) as.vec + l.n else l.n);
}

const Job = struct {
    cx: *const front.Ctx,
    func: *const InternPool.Key.Func,
    out: *Code,

    pub fn attempt(j: Job, mem: []align(16) u8, insts: u32) Error!void {
        const cx = j.cx;
        const zcu = cx.pt.zcu;
        const gpa = cx.gpa;
        const cpu = &cx.target.cpu;
        var s: ir.Scratch = .{ .mem = mem };
        var f: ir.Func = undefined;
        var b = try front.start(cx, &s, &f, insts);
        try checkAssembly(b.syms[0..b.nsym]);
        if (zcu.inliner) |*in| try in.run(&b, j.func.owner_nav, &s);
        const abi = cx.arch.loongarch64;
        const halves: ir.Halves = if (abi.word == 4) try halvesOf(&b, abi, cx.can.double) else .{};
        if (abi.word == 4) f.halves = &halves;
        front.why = "optimization";
        try opt.optimize(&f, &s, .{ .off = front.passesOff(zcu.comp) });
        if (abi.word == 4) {
            front.why = "a number of 64 bits on a processor of 32";
            try opt.split64.run(&f, &s);
            try opt.split64.simple(&f, &s);
        }

        const syms = b.syms[0..b.nsym];
        const each_sym = try gpa.alloc(u16, syms.len);
        defer gpa.free(each_sym);
        const each_call = try gpa.alloc(u16, syms.len);
        defer gpa.free(each_call);
        const texts = try gpa.alloc(?text.Code, syms.len);
        @memset(texts, null);
        defer {
            for (texts) |*x| if (x.*) |*c| c.deinit(gpa);
            gpa.free(texts);
        }
        for (syms, each_sym, each_call, texts) |x, *n, *m, *t| {
            n.* = (if (x == .name) Reach.table else reach(cx, x)).size(abi);
            m.* = if (abi.word == 4) 4 else 8;
            switch (x) {
                .breakpoint => m.* = 4,
                .count => m.* = Reach.size(.relative, abi) + 12,
                .assembly => |a| {
                    t.* = try assemble(cx, a);
                    m.* = std.math.cast(u16, t.*.?.bytes.len) orelse return no("long inline assembly");
                },
                else => {},
            }
        }

        front.why = "LoongArch";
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
        const unwind = try gpa.alloc(loong.Unwind, room);
        defer gpa.free(unwind);
        var sink: loong.Code = .{
            .m = list,
            .at = at,
            .size = size,
            .unwind = unwind,
            .labels = labels,
            .bytes = &.{},
            .refs = &.{},
            .each_sym = each_sym,
            .each_call = each_call,
        };
        for (0..cx.mod.patchable_function_entry) |_| try sink.inst(.{ .op = .andi });
        const cc = cx.fn_type.fnCallingConvention(zcu);
        try loong.generate(&f, &s, .{
            .la32 = abi.word == 4,
            .s = !abi.reduced,
            .saved_sse = if (abi.float != 0) 0xff00_0000 else 0,
            .f = cpu.has(.loongarch, .f),
            .d = cpu.has(.loongarch, .d),
            .in_order = cpu.has(.loongarch, .ld_seq_sa),
            .frame = cc != .naked and (!cx.mod.strip or !cx.mod.omit_frame_pointer),
            .varargs = zcu.typeToFunc(cx.fn_type).?.is_var_args,
            .naked = cc == .naked,
            .probe = cx.mod.stack_check,
        }, &sink);
        front.why = "a far jump";
        var vars = try debug_vars.collect(gpa, &f, b.vars[0..b.nvar]);
        errdefer vars.deinit(gpa);
        j.out.* = try finish(cx, &f, &sink, syms, texts);
        j.out.vars = vars;
        j.out.naked = cc == .naked;
    }
};

/// What the library does for a processor of 32 bits with numbers of 64. `double`: the function may
/// compute with them, so the processor moves their halves.
fn halvesOf(b: *front.Build, abi: Abi, double: bool) Error!ir.Halves {
    const S = struct {
        fn helper(x: *front.Build, name: []const u8, arg0: u32, back: bool) Error!ir.Halves.Helper {
            var h: ir.Halves.Helper = .{ .sym = try x.number(.{ .name = name }) };
            for (&h.args, 0..) |*l, i| l.* = ir.Loc.gp(@intCast(a0 + i));
            h.args[0] = arg0;
            if (back) h.ret = .{ ir.Loc.gp(a0), ir.Loc.gp(a0 + 1) };
            return h;
        }
    };
    const first = ir.Loc.gp(a0);
    const float = ir.Loc.sse(0);
    const c = abi.clobbers();
    return .{
        .pack = double,
        .gp_clobber = c.gp,
        .sse_clobber = c.sse,
        .udiv = try S.helper(b, "__udivdi3", first, true),
        .sdiv = try S.helper(b, "__divdi3", first, true),
        .urem = try S.helper(b, "__umoddi3", first, true),
        .srem = try S.helper(b, "__moddi3", first, true),
        // `context` has no float that would be passed in general registers.
        .from_f32 = if (abi.float >= 4) try S.helper(b, "__fixsfdi", float, true) else .{},
        .from_f64 = if (abi.float >= 8) try S.helper(b, "__fixdfdi", float, true) else .{},
        // In registers in the order of `ir.Halves`: named arguments need no even one.
        .load = try S.helper(b, "__atomic_load_8", first, true),
        .store = try S.helper(b, "__atomic_store_8", first, false),
        .swap = try S.helper(b, "__atomic_exchange_8", first, true),
        .fetchadd = try S.helper(b, "__atomic_fetch_add_8", first, true),
        .cas = try S.helper(b, "__atomic_compare_exchange_8", first, false),
    };
}

/// Operands in registers that have a purpose of their own.
fn checkAssembly(syms: []const front.Sym) Error!void {
    for (syms) |x| if (x == .assembly) for (x.assembly.places) |p| if (p == .reg) switch (number(p.reg.loc)) {
        0...3, 18...22, as.vec + 22, as.vec + 23 => return no("operand of inline assembly in a reserved register"),
        else => {},
    };
}

fn assemble(cx: *const front.Ctx, a: *const front.Assembly) Error!text.Code {
    const gpa = cx.gpa;
    const x = cx.air.unwrapAsm(a.inst);
    var operands: [32]text.Operand = undefined;
    var n: usize = 0;
    // Behind the text: outputs that go to memory, and extensions.
    var tail: [40]M = undefined;
    var nt: usize = 0;
    for (0..2) |inputs| {
        var it = if (inputs == 1) x.iterateInputs() else x.iterateOutputs();
        while (it.next()) |o| : (n += 1) {
            operands[n] = .{ .name = o.name, .is = switch (a.places[n]) {
                .reg => |r| if (r.mem) .{ .mem = number(r.loc) } else .{ .reg = number(r.loc) },
                .imm => |v| .{ .imm = v },
                .sym => |v| .{ .sym = .{ .id = v.id, .off = v.off } },
            } };
            if (inputs == 1 or a.places[n] != .reg or a.places[n].reg.mem) continue;
            const r = a.places[n].reg;
            const g = number(r.loc);
            if (nt == tail.len) return no("outputs of inline assembly");
            if (r.save) |off| {
                tail[nt] = .{ .op = switch (r.ty) {
                    .i8 => .st_b,
                    .i16 => .st_h,
                    .i32 => .st_w,
                    .i64 => .st_d,
                    .f32 => .fst_s,
                    .f64 => .fst_d,
                    else => return no("outputs of inline assembly"),
                }, .b = g, .a = number(a.save_at), .imm = off };
                nt += 1;
            } else if (r.ty == .i32 and cx.arch.loongarch64.word == 8) {
                // The optimizer keeps these sign-extended; the text need not.
                tail[nt] = .{ .op = .addi_w, .d = g, .a = g };
                nt += 1;
            }
        }
    }
    // The second registers of integers of 64 bits.
    for (a.places[n..]) |p| if (p == .reg) if (p.reg.save) |off| {
        if (nt == tail.len) return no("outputs of inline assembly");
        tail[nt] = .{ .op = .st_w, .b = number(p.reg.loc), .a = number(a.save_at), .imm = off };
        nt += 1;
    };
    const abi = cx.arch.loongarch64;
    var c = text.assemble(gpa, x.source, operands[0..n], .{ .la32 = abi.word == 4, .reduced = abi.reduced }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unsupported => return no(text.why),
    };
    if (nt == 0) return c;
    errdefer c.deinit(gpa);
    const all = try gpa.alloc(u8, c.bytes.len + 4 * nt);
    errdefer gpa.free(all);
    @memcpy(all[0..c.bytes.len], c.bytes);
    for (tail[0..nt], 0..) |m, k| {
        const w = as.encode(m) catch return no("outputs of inline assembly");
        std.mem.writeInt(u32, all[c.bytes.len + 4 * k ..][0..4], w, .little);
    }
    gpa.free(c.bytes);
    c.bytes = all;
    return c;
}

/// How code finds the address of a symbol. A processor of 32 bits has the `.w` of each `.d`.
const Reach = enum {
    /// pcalau12i, addi.d: not further than 2 GB.
    relative,
    /// pcalau12i, ld.d, addi.d: from the linker's table.
    table,
    /// lu12i.w, ori, add.d: at a known distance from the thread pointer.
    thread,
    /// pcalau12i, ld.d, add.d, addi.d: the distance is in the linker's table.
    thread_table,

    /// Bytes of these instructions.
    fn size(how: Reach, abi: Abi) u16 {
        // See `Writer.page`.
        const more: u16 = if (abi.reduced) 8 else 0;
        return switch (how) {
            .relative => 8 + more,
            .table => 12 + more,
            .thread => 12,
            .thread_table => 16 + more,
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
        else => {},
    }
    return .relative;
}

const Writer = struct {
    gpa: std.mem.Allocator,
    abi: Abi,
    bytes: []u8,
    relocs: std.ArrayList(Code.Reloc) = .empty,
    names: std.ArrayList(u8) = .empty,

    fn deinit(o: *Writer) void {
        o.relocs.deinit(o.gpa);
        o.names.deinit(o.gpa);
    }
    fn put(o: *Writer, at: u32, m0: M) Error!void {
        var m = m0;
        if (o.abi.word == 4) m.op = as.narrow(m.op) orelse return no("an instruction for 64 bits");
        const w = as.encode(m) catch return no("offset from a symbol");
        std.mem.writeInt(u32, o.bytes[at..][0..4], w, .little);
    }
    fn reloc(o: *Writer, at: u32, kind: text.Kind, to: Code.Target, off: i64) Error!void {
        try o.relocs.append(o.gpa, .{ .at = at, .kind = kind, .target = to, .off = off });
    }
    fn name(o: *Writer, x: []const u8) Error!Code.Target {
        const at: u32 = @intCast(o.names.items.len);
        try o.names.appendSlice(o.gpa, x);
        return .{ .name = .{ .at = at, .len = @intCast(x.len) } };
    }
    /// `last`: a jump, with 64 bits by way of t8. With 32 one instruction reaches 128 MB, as far as a
    /// program of such a processor goes.
    fn call(o: *Writer, at: u32, to: Code.Target, last: bool) Error!void {
        if (o.abi.word == 4) {
            try o.put(at, .{ .op = if (last) .b else .bl });
            return o.reloc(at, .b26, to, 0);
        }
        const by: u8 = if (last) t8 else as.ra;
        try o.put(at, .{ .op = .pcaddu18i, .d = by });
        try o.put(at + 4, .{ .op = .jirl, .d = if (last) as.zero else as.ra, .a = by });
        try o.reloc(at, .call, to, 0);
    }
    /// d <- the page of `to`, or of its place in a table. Where the code goes on.
    fn page(o: *Writer, at: u32, d: u8, kind: text.Kind, to: Code.Target, off: i64) Error!u32 {
        try o.reloc(at, kind, to, off);
        if (!o.abi.reduced) {
            try o.put(at, .{ .op = .pcalau12i, .d = d });
            return at + 4;
        }
        // The same in three steps: the lowest 12 bits of the sum are the instruction's own.
        try o.put(at, .{ .op = .pcaddu12i, .d = d });
        try o.put(at + 4, .{ .op = .srli_w, .d = d, .a = d, .imm = 12 });
        try o.put(at + 8, .{ .op = .slli_w, .d = d, .a = d, .imm = 12 });
        return at + 12;
    }
    fn address(o: *Writer, at: u32, d: u8, how: Reach, to: Code.Target, off: i64) Error!void {
        switch (how) {
            .relative => {
                const low = try o.page(at, d, .pc_hi, to, off);
                try o.put(low, .{ .op = .addi_d, .d = d, .a = d });
                try o.reloc(low, .pc_lo, to, off);
            },
            .table, .thread_table => {
                const thread = how == .thread_table;
                const low = try o.page(at, d, if (thread) .ie_hi else .got_hi, to, 0);
                try o.put(low, .{ .op = if (o.abi.word == 4) .ld_w else .ld_d, .d = d, .a = d });
                try o.reloc(low, if (thread) .ie_lo else .got_lo, to, 0);
                if (thread) try o.put(low + 4, .{ .op = .add_d, .d = d, .a = d, .b = as.tp });
                try o.put(low + @as(u32, if (thread) 8 else 4), .{ .op = .addi_d, .d = d, .a = d, .imm = off });
            },
            .thread => {
                try o.put(at, .{ .op = .lu12i_w, .d = d });
                try o.put(at + 4, .{ .op = .ori, .d = d, .a = d });
                try o.put(at + 8, .{ .op = .add_d, .d = d, .a = d, .b = as.tp });
                try o.reloc(at, .le_hi, to, off);
                try o.reloc(at + 4, .le_lo, to, off);
            },
        }
    }
};

fn finish(cx: *const front.Ctx, func: *const ir.Func, p: *loong.Code, syms: []const front.Sym, texts: []const ?text.Code) Error!Code {
    const gpa = cx.gpa;
    // As much as it can be.
    var most: usize = 0;
    var nrefs: usize = 0;
    for (p.m[0..p.n]) |m| switch (m.op) {
        .sym, .call, .tail => {
            nrefs += 1;
            most += if (m.op == .sym) p.each_sym[m.aux] else p.each_call[m.aux];
        },
        else => most += 8,
    };
    const bytes = try gpa.alloc(u8, most);
    defer gpa.free(bytes);
    const refs = try gpa.alloc(loong.Code.Ref, nrefs);
    defer gpa.free(refs);
    p.bytes = bytes;
    p.refs = refs;
    try p.finish();

    var o: Writer = .{ .gpa = gpa, .abi = cx.arch.loongarch64, .bytes = bytes[0..p.len] };
    defer o.deinit();
    var points: std.ArrayList(u32) = .empty;
    defer points.deinit(gpa);
    for (refs[0..p.nr]) |r| {
        const sym = syms[r.m.aux];
        if (r.m.op == .sym) {
            const to: Code.Target = switch (sym) {
                .nav, .tls => |x| .{ .nav = x },
                .uav => |x| .{ .uav = x },
                .lazy => |x| .{ .lazy = .{ .kind = .const_data, .ty = x } },
                .name => |x| try o.name(x),
                .lazy_code, .breakpoint, .assembly, .cas16, .count, .guard, .pause, .prefetch, .vector => return no("address of a library function"),
            };
            // A variable of C's library may be in another file.
            try o.address(r.at, r.m.d, if (sym == .name) .table else reach(cx, sym), to, r.m.imm);
            continue;
        }
        const last = r.m.op == .tail;
        switch (sym) {
            .nav => |x| try o.call(r.at, .{ .nav = x }, last),
            .lazy_code => |x| try o.call(r.at, .{ .lazy = .{ .kind = .code, .ty = x } }, last),
            .name => |x| try o.call(r.at, try o.name(x), last),
            .breakpoint => try o.put(r.at, .{ .op = .@"break" }),
            .assembly => {
                const c = &texts[r.m.aux].?;
                @memcpy(o.bytes[r.at..][0..c.bytes.len], c.bytes);
                for (c.fixes) |x| try o.reloc(r.at + x.at, x.kind, switch (x.target) {
                    .name => |n| try o.name(n),
                    .sym => |id| switch (syms[id]) {
                        .nav => |n| .{ .nav = n },
                        .uav => |n| .{ .uav = n },
                        .lazy => |n| .{ .lazy = .{ .kind = .const_data, .ty = n } },
                        .tls => |n| switch (x.kind) {
                            .ie_hi, .ie_lo, .le_hi, .le_lo => .{ .nav = n },
                            else => return no("inline assembly: address of a thread-local variable"),
                        },
                        else => return no("symbol in inline assembly"),
                    },
                }, x.off);
            },
            .count => {
                // Its number is added when the function is written.
                const counters: Code.Target = if (cx.pt.zcu.coverage.counters) |x| .{ .nav = x } else try o.name(coverage.counters_name);
                try o.address(r.at, t6, .relative, counters, @intCast(points.items.len));
                for (o.relocs.items[o.relocs.items.len - 2 ..]) |*x| x.count = true;
                const next = r.at + Reach.size(.relative, o.abi);
                try o.put(next, .{ .op = .ld_bu, .d = t7, .a = t6 });
                try o.put(next + 4, .{ .op = .addi_d, .d = t7, .a = t7, .imm = 1 });
                try o.put(next + 8, .{ .op = .st_b, .b = t7, .a = t6 });
                try points.append(gpa, next + 12);
            },
            .uav, .lazy, .tls, .cas16, .guard, .pause, .prefetch, .vector => return no("call of data"),
        }
    }

    var marks: debug_lines.Marks = .{};
    defer marks.deinit(gpa);
    if (!cx.mod.strip) for (p.m[0..p.n], p.at[0..p.n]) |m, at| try marks.step(gpa, func, at, m.loc);
    const lines = try marks.finish(gpa, func, @intCast(o.bytes.len));
    errdefer gpa.free(lines);
    const own = try gpa.dupe(u8, o.bytes);
    errdefer gpa.free(own);
    const relocs = try o.relocs.toOwnedSlice(gpa);
    errdefer gpa.free(relocs);
    const names = try o.names.toOwnedSlice(gpa);
    errdefer gpa.free(names);
    const counted = try points.toOwnedSlice(gpa);
    errdefer gpa.free(counted);
    const frame = try gpa.alloc(Code.Frame, p.nu);
    errdefer gpa.free(frame);
    for (frame, p.unwind[0..p.nu]) |*to, x| to.* = .{ .at = p.at[x.at], .op = x.op };
    return .{ .bytes = own, .relocs = relocs, .names = names, .frame = frame, .points = counted, .lines = lines };
}

/// Code the compiler makes from a type: the function that names the values of an enum. It takes
/// the value in a0 and gives back the name's address and length there and in a1, or a null address.
pub fn generateLazy(lf: *link.File, pt: Zcu.PerThread, lazy_sym: link.File.LazySymbol, atom_index: link.File.AtomId, w: *std.Io.Writer) link.EmitError!void {
    const zcu = pt.zcu;
    const ty: Type = .fromInterned(lazy_sym.ty);
    if (lf.cast(.elf2) == null) return zcu.codegenFailType(lazy_sym.ty, "LoongArch: the linker {t} is not supported", .{lf.tag});
    if (ty.zigTypeTag(zcu) != .@"enum") return zcu.codegenFailType(lazy_sym.ty, "LoongArch: no code for {f}", .{ty.fmt(zcu)});
    var code = tagNames(pt, ty) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoSpace, error.Unsupported => return zcu.codegenFailType(lazy_sym.ty, "LoongArch: @tagName of {f}", .{ty.fmt(zcu)}),
    };
    defer code.deinit(zcu.gpa);
    try code.emit(lf, pt, atom_index, w);
}
fn tagNames(pt: Zcu.PerThread, ty: Type) Error!Code {
    const zcu = pt.zcu;
    const gpa = zcu.gpa;
    const ip = &zcu.intern_pool;
    const mod = zcu.comp.root_mod;
    const target = &mod.resolved_target.result;
    const fields = ty.enumFields(zcu);
    const info = ty.intInfo(zcu);
    if (info.bits > 64) return error.Unsupported;
    const width: u32 = @intCast(8 * ty.abiSize(zcu));
    // Three constants, an addition, a branch and a return for each, and the ends. With 32 bits the
    // second half takes one more branch, and every constant fewer instructions.
    const room = fields.len * (3 * as.li_max + 3) + 8;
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
    var refs: [1]loong.Code.Ref = undefined;
    const abi: Abi = .of(target);
    const small = abi.word == 4;
    var p: loong.Code = .{ .m = list, .at = at, .size = size, .labels = labels, .bytes = bytes, .refs = &refs, .sym_size = Reach.size(.relative, abi) };
    const S = struct {
        fn li(code: *loong.Code, d: u8, x: i64, narrow: bool) Error!void {
            var buf: [as.li_max]M = undefined;
            for (as.li(d, if (narrow) ir.signExtend(x, 32) else x, &buf)) |m0| {
                var m = m0;
                if (narrow) m.op = as.narrow(m.op) orelse return error.Unsupported;
                try code.inst(m);
            }
        }
    };
    const addi: as.Op = if (small) .addi_w else .addi_d;
    if (fields.len != 0) try p.inst(.{ .op = .sym, .d = t0, .aux = 0 });
    var off: i64 = 0;
    for (0..fields.len) |k| {
        const x: i64 = switch (try codegen.lowerValue(pt, try pt.enumValueFieldIndex(ty, @intCast(k)), target)) {
            .immediate => |y| @bitCast(y),
            .undef, .none => 0,
            else => return error.Unsupported,
        };
        const v = if (width >= 64) x else if (info.signedness == .signed) ir.signExtend(x, width) else ir.zeroExtend(x, width);
        try S.li(&p, t1, v, small);
        try p.inst(.{ .op = .bne, .a = a0, .b = t1, .aux = @intCast(k) });
        if (small and width > 32) {
            // The upper half is in the other one.
            try S.li(&p, t1, v >> 32, small);
            try p.inst(.{ .op = .bne, .a = a0 + 1, .b = t1, .aux = @intCast(k) });
        }
        if (as.fits12(off)) {
            try p.inst(.{ .op = addi, .d = a0, .a = t0, .imm = off });
        } else {
            try S.li(&p, a0, off, small);
            try p.inst(.{ .op = if (small) .add_w else .add_d, .d = a0, .a = a0, .b = t0 });
        }
        const len = fields.get(ip)[k].length(ip);
        try S.li(&p, a0 + 1, len, small);
        try p.inst(.{ .op = .jirl, .a = as.ra });
        try p.label(@intCast(k));
        // The names stand in a row, each with a zero behind it.
        off += len + 1;
    }
    try p.inst(.{ .op = addi, .d = a0 });
    try p.inst(.{ .op = .jirl, .a = as.ra });
    try p.finish();

    var o: Writer = .{ .gpa = gpa, .abi = abi, .bytes = bytes[0..p.len] };
    defer o.deinit();
    for (refs[0..p.nr]) |r| try o.address(r.at, r.m.d, .relative, .{ .lazy = .{ .kind = .const_data, .ty = ty.toIntern() } }, 0);
    const own = try gpa.dupe(u8, o.bytes);
    errdefer gpa.free(own);
    return .{ .bytes = own, .relocs = try o.relocs.toOwnedSlice(gpa), .names = &.{}, .lines = &.{} };
}
