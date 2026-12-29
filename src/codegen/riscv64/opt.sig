//! RISC-V, 64 bits, without LLVM, in every mode of optimization: the machine code of zpm's
//! optimizer (`sig_opt`) and where its addresses go. The translation to the optimizer's form is
//! ../opt.sig; inline assembly is asm.sig.

const std = @import("std");
const opt = @import("sig_opt");
const front = @import("../opt.sig");
const codegen = @import("../../codegen.sig");
const Air = @import("../../Air.sig");
const Zcu = @import("../../Zcu.sig");
const InternPool = @import("../../InternPool.sig");
const Module = @import("../../Module.sig");
const Type = @import("../../Type.sig");
const link = @import("../../link.sig");
const text = @import("asm.sig");

const ir = opt.ir;
const riscv = opt.riscv64;
const as = riscv.as;
const M = as.M;
const Ty = ir.Ty;
const none = ir.none;
const no = front.no;
const Error = front.Error;

const a0 = 10;
const t0 = 5;
const t1 = 6;
const tp = 4;
/// Keeps the address of the error return trace between functions.
const s11 = 27;

/// What a function becomes; part of `Mir`.
pub const Code = struct {
    bytes: []const u8,
    /// By `at`.
    relocs: []const Reloc,
    lines: []const Line,
    /// Of `Target.name` and `Var.name`.
    names: []const u8,
    frame: []const Frame = &.{},
    vars: []const Var = &.{},

    pub const Reloc = struct { at: u32, kind: text.Kind, target: Target, off: i64 = 0, hi: u32 = 0 };
    /// How to undo the stack frame, from `at` on.
    pub const Frame = struct { at: u32, op: riscv.Unwind.Op };
    /// What a debugger shows: a place in the frame, or a value that is known.
    pub const Var = struct {
        name: struct { at: u32, len: u32 },
        arg: bool,
        ty: InternPool.Index,
        at: union(enum) {
            /// From the stack pointer.
            stack: u32,
            /// The same, of its address.
            pointer: u32,
            known: InternPool.Index,
        },
    };
    pub const Target = union(enum) {
        nav: InternPool.Nav.Index,
        uav: InternPool.Key.Ptr.BaseAddr.Uav,
        lazy: link.File.LazySymbol,
        name: struct { at: u32, len: u32 },
    };
    /// Where the source goes on, or an inlined function begins or ends.
    pub const Line = struct {
        at: u32,
        what: union(enum) {
            stmt: struct { line: u32, column: u32 },
            enter: InternPool.Index,
            leave,
        },
    };

    pub fn deinit(c: *Code, gpa: std.mem.Allocator) void {
        gpa.free(c.bytes);
        gpa.free(c.relocs);
        gpa.free(c.lines);
        gpa.free(c.names);
        gpa.free(c.frame);
        gpa.free(c.vars);
        c.* = undefined;
    }

    /// The function in the debug information, apart from its lines.
    pub fn describe(c: *const Code, dw: *link.File.Dwarf.WipNav, varargs: bool) !void {
        // The table's writer does not go back to the old state itself.
        var now: riscv.Unwind.Op = .{ .cfa = .{ .reg = as.sp, .off = 0 } };
        var kept = now;
        for (c.frame) |x| {
            if (x.at == c.bytes.len) break;
            switch (x.op) {
                .cfa => |r| {
                    now = x.op;
                    try dw.genCfa(x.at, .{ .def_cfa = .{ .reg = r.reg, .off = r.off } });
                },
                .saved => |r| try dw.genCfa(x.at, .{ .offset = .{ .reg = r.reg, .off = r.off } }),
                .restored => |r| try dw.genCfa(x.at, .{ .restore = r }),
                .remember => {
                    kept = now;
                    try dw.genCfa(x.at, .remember_state);
                },
                .recall => {
                    now = kept;
                    try dw.genCfa(x.at, .restore_state);
                    try dw.genCfa(x.at, .{ .def_cfa = .{ .reg = kept.cfa.reg, .off = kept.cfa.off } });
                },
            }
        }
        for (0..2) |turn| {
            for (c.vars) |x| if (x.arg == (turn == 0)) {
                const name = c.names[x.name.at..][0..x.name.len];
                const Loc = link.File.Dwarf.Loc;
                const off: i64 = switch (x.at) {
                    .known => |v| {
                        try dw.genLocalConstDebugInfo(if (x.arg) .comptime_arg else .local_const, if (name.len == 0) null else name, .fromInterned(v));
                        continue;
                    },
                    .stack, .pointer => |n| n,
                };
                const base: Loc = .{ .breg = as.sp };
                const more: Loc = .{ .consts = off };
                const place: Loc = .{ .plus = .{ &base, &more } };
                try dw.genLocalVarDebugInfo(
                    if (x.arg) .arg else .local_var,
                    if (name.len == 0) null else name,
                    .fromInterned(x.ty),
                    if (x.at == .pointer) .{ .deref = &place } else place,
                );
            };
            if (turn == 0 and varargs) try dw.genVarArgsDebugInfo();
        }
    }

    /// Writes the function `atom_index` and tells the linker where its addresses go.
    pub fn emit(c: *const Code, lf: *link.File, pt: Zcu.PerThread, atom_index: link.File.AtomId, w: *std.Io.Writer) link.EmitError!void {
        const gpa = pt.zcu.gpa;
        const ef = lf.cast(.elf).?;
        const zo = ef.zigObjectPtr().?;
        const self = @backingInt(atom_index);
        try w.writeAll(c.bytes);
        // Names for the instructions with an upper half, which the lower halves refer to.
        const Label = struct { at: u32, sym: u32 };
        var labels: std.ArrayList(Label) = .empty;
        defer labels.deinit(gpa);
        for (c.relocs) |r| {
            const R = std.elf.R_RISCV;
            const kind: R = switch (r.kind) {
                .call => .CALL_PLT,
                .jal => .JAL,
                .branch => .BRANCH,
                .hi => .HI20,
                .lo_i => .LO12_I,
                .lo_s => .LO12_S,
                .pc_hi => .PCREL_HI20,
                .got_hi => .GOT_HI20,
                .tls_got_hi => .TLS_GOT_HI20,
                .tls_gd_hi => .TLS_GD_HI20,
                .pc_lo_i => .PCREL_LO12_I,
                .pc_lo_s => .PCREL_LO12_S,
                .tp_hi => .TPREL_HI20,
                .tp_add => .TPREL_ADD,
                .tp_lo_i => .TPREL_LO12_I,
                .tp_lo_s => .TPREL_LO12_S,
            };
            const low = r.kind == .pc_lo_i or r.kind == .pc_lo_s;
            const sym: u32 = if (low) blk: {
                var k = labels.items.len;
                while (k > 0) {
                    k -= 1;
                    if (labels.items[k].at == r.hi) break :blk labels.items[k].sym;
                }
                unreachable; // both halves are made together
            } else switch (r.target) {
                .nav => |x| @backingInt(try lf.navSymbol(x)),
                .uav => |x| @backingInt(try lf.uavSymbol(pt, x.val, Type.fromInterned(x.orig_ty).ptrAlignment(pt.zcu))),
                .lazy => |x| zo.getOrCreateMetadataForLazySymbol(ef, pt, x) catch |e|
                    return pt.zcu.comp.link_diags.fail("{t} creating lazy symbol", .{e}),
                .name => |x| try ef.getGlobalSymbol(c.names[x.at..][0..x.len], null),
            };
            switch (r.kind) {
                .pc_hi, .got_hi, .tls_got_hi, .tls_gd_hi => try labels.append(gpa, .{ .at = r.at, .sym = try zo.newLabel(gpa, self, r.at) }),
                else => {},
            }
            // Symbols may have moved the atoms.
            try zo.symbol(self).atom(ef).?.addReloc(gpa, .{
                .offset = r.at,
                .info = .{ .type = @intCast(@backingInt(kind)), .sym = @intCast(sym) },
                .addend = if (low) 0 else r.off,
            }, zo);
        }
    }
};

fn context(pt: Zcu.PerThread, mod: *const Module, func_ty: InternPool.Index, air: Air, liveness: Air.Liveness) front.Ctx {
    const target = &mod.resolved_target.result;
    const float = hasFloat(target);
    return .{
        .gpa = pt.zcu.gpa,
        .pt = pt,
        .air = air,
        .liveness = liveness,
        .mod = mod,
        .target = target,
        .fn_type = .fromInterned(func_ty),
        // What takes the Zbb extension is a few more instructions without it.
        .can = .{ .vec = false, .round = float, .fma = float, .sqrt = float, .float = float, .clz = true, .ctz = true, .popcnt = true },
        .arch = .{ .riscv64 = .{ .hard = target.abi.float() != .soft } },
        .registers = &registers,
        .va_list = .{ .kind = .pointer },
        // As zpm wants it: the return address, which the epilogue reads again.
        .tail = ir.Loc.gp(as.ra),
        .trace = .{ .loc = ir.Loc.gp(s11) },
        .vars = mod.optimize_mode == .debug and !mod.strip,
    };
}
fn hasFloat(target: *const std.Target) bool {
    return target.cpu.has(.riscv, .f) and target.cpu.has(.riscv, .d);
}
/// What no function can be made without, or null.
fn missing(target: *const std.Target) ?[]const u8 {
    if (target.cpu.has(.riscv, .f) and !target.cpu.has(.riscv, .d)) return "processors with F and without D";
    if (target.abi.float() == .hard64 and !hasFloat(target)) return "the lp64d convention without the extension D";
    if (target.abi.float() == .hard32) return "the lp64f convention";
    if (target.cpu.has(.riscv, .e)) return "the extension E";
    return null;
}

/// The function's code. There is no other way: what cannot be translated is an error.
pub fn generate(lf: *link.File, pt: Zcu.PerThread, func_index: InternPool.Index, air: *const Air, liveness: *const ?Air.Liveness) codegen.Error!Code {
    const zcu = pt.zcu;
    const func = zcu.funcInfo(func_index);
    const mod = zcu.navFileScope(func.owner_nav).mod.?;
    if (lf.cast(.elf) == null) return zcu.codegenFail(func.owner_nav, "RISC-V without LLVM: {t} files are not supported", .{lf.tag});
    if (missing(&mod.resolved_target.result)) |x| return zcu.codegenFail(func.owner_nav, "RISC-V without LLVM: {s} not supported", .{x});
    var cx = context(pt, mod, func.ty, air.*, liveness.*.?);
    cx.func = &func;
    var out: Code = undefined;
    front.why = "too large";
    if (try front.drive(&cx, &func, Job{ .cx = &cx, .func = &func, .out = &out })) return out;
    return zcu.codegenFail(func.owner_nav, "RISC-V without LLVM: not supported: {s}", .{front.why});
}

/// For `front.Inliner`: a function that is not being generated yet.
pub fn summarize(pt: Zcu.PerThread, func_index: InternPool.Index, air: Air, liveness: Air.Liveness, job: front.Inliner.Kept.Job) Error!void {
    const zcu = pt.zcu;
    const func = zcu.funcInfo(func_index);
    const mod = zcu.navFileScope(func.owner_nav).mod.?;
    const cx = context(pt, mod, func.ty, air, liveness);
    return job.run(&cx);
}

/// The calling conventions lp64 and lp64d of the psABI. The compiler's own convention is the same.
pub const Abi = struct {
    /// Floats travel in registers of their own.
    hard: bool,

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

        fn add(x: *Parts, off: u64, size: u64, float: bool) bool {
            if (x.n == 2 or size > 8) return false;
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
            if (b.tySize(ret) > 16) {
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
            .stack = 64,
            .named = s.stack,
            .gp = .{ .regs = &.{ 10, 11, 12, 13, 14, 15, 16, 17 }, .used = s.gp },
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
        const zcu = b.cg.pt.zcu;
        if (c and ty.zigTypeTag(zcu) == .vector) return no("a vector in a function of the C convention");
        const size = b.tySize(ty);
        if (size > 16) {
            r.by_ref = true;
            try words(s, &r.pieces, 8, 8, named);
            return r;
        }
        var p: Parts = .{};
        if (x.hard and named and x.parts(b, ty, 0, &p) and p.n != 0 and (p.float[0] or (p.n == 2 and p.float[1]))) {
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
                for (p.off[0..p.n], p.size[0..p.n], p.float[0..p.n]) |off, n, float| {
                    if (float) {
                        // An f16 fills a register as an f32 whose upper half is ones: `Build` does
                        // that to a value, not to memory.
                        if (n == 2 and !same) return no("f16 in an array as an argument");
                        try r.pieces.add(ir.Loc.sse(a0 + s.fp), off, if (n == 8) .f64 else .f32);
                        s.fp += 1;
                    } else {
                        const t: Ty = if (same) .i64 else Ty.int(@intCast(n));
                        if (t == .void) return no("argument of an odd size");
                        try r.pieces.add(ir.Loc.gp(a0 + s.gp), off, t);
                        s.gp += 1;
                    }
                }
                return r;
            }
        }
        try words(s, &r.pieces, size, b.tyAlign(ty).toByteUnits().?, named);
        return r;
    }
    /// General registers, then the stack.
    fn words(s: *State, r: *front.Pieces, size: u64, al: u64, named: bool) Error!void {
        // Only variable arguments of 16 bytes begin at an even register.
        if (!named and al >= 16) s.gp = std.mem.alignForward(u8, s.gp, 2);
        var off: u64 = 0;
        while (off < size) : (off += 8) {
            if (s.gp < 8) {
                try r.add(ir.Loc.gp(a0 + s.gp), off, .i64);
                s.gp += 1;
                continue;
            }
            if (off == 0 and al >= 16) s.stack = std.mem.alignForward(u32, s.stack, 16);
            try r.add(ir.Loc.stack(s.stack), off, .i64);
            s.stack += 8;
        }
    }
    /// Whether `ty` has at most two parts.
    fn parts(x: Abi, b: *front.Build, ty: Type, off: u64, out: *Parts) bool {
        const zcu = b.cg.pt.zcu;
        if (!ty.hasRuntimeBits(zcu)) return true;
        const size = b.tySize(ty);
        switch (ty.zigTypeTag(zcu)) {
            .float => return switch (ty.floatBits(b.cg.target)) {
                16, 32, 64 => out.add(off, size, true),
                else => false,
            },
            .bool, .int, .@"enum", .error_set => return out.add(off, size, false),
            .pointer => return !ty.isSlice(zcu) and out.add(off, size, false),
            .optional => return ty.optionalReprIsPayload(zcu) and x.parts(b, ty.optionalChild(zcu), off, out),
            .@"struct" => {
                if (ty.containerLayout(zcu) == .@"bitpack") return out.add(off, size, false);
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
        // ra, t0-t6, a0-a7; ft0-ft11, fa0-fa7. Without a convention for them no float is kept.
        return .{ .gp = 0xf003_fce2, .sse = if (x.hard) 0xf003_fcff else 0xffff_ffff };
    }
};

pub fn library(locs: []u32) front.Library {
    for (locs, 0..) |*l, i| l.* = ir.Loc.gp(@intCast(a0 + i));
    return .{ .cc = .riscv64_lp64, .first = a0, .second = a0 + 1, .stack = 0 };
}
/// Where a function that names enum values takes the value and gives back the slice.
pub fn nameRegs(in: *[1]u32) [2]u32 {
    in[0] = ir.Loc.gp(a0);
    return .{ ir.Loc.gp(a0), ir.Loc.gp(a0 + 1) };
}

const registers: front.AsmRegisters = .{
    .find = &find,
    .gp = &.{ 28, 29, 30, 31, 17, 16, 15, 14, 13, 12, 11, 10 },
    .sse = &.{ 0, 1, 2, 3, 4, 5, 6, 7, 28, 29, 17, 16, 15, 14, 13, 12, 11, 10 },
    .memory = true,
    .saves = true,
};
fn find(name: []const u8) ?u32 {
    const g = text.register(name) orelse return null;
    return if (g < as.vec) ir.Loc.gp(g) else ir.Loc.sse(g - as.vec);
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
        try checkAssembly(&f, b.syms[0..b.nsym], b.cc == .naked);
        if (zcu.inliner) |*in| try in.run(&b, j.func.owner_nav, &s);
        front.why = "optimization";
        try opt.optimize(&f, &s, .{});

        const syms = b.syms[0..b.nsym];
        const short = cpu.has(.riscv, .c);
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
            n.* = switch (reach(cx, x)) {
                .absolute, .relative, .thread_pair => 8,
                .table, .thread => 12,
                .thread_table => 16,
            };
            m.* = 8;
            switch (x) {
                .breakpoint => m.* = if (short) 2 else 4,
                .assembly => |a| {
                    t.* = try assemble(cx, a, short);
                    m.* = std.math.cast(u16, t.*.?.bytes.len) orelse return no("long inline assembly");
                },
                else => {},
            }
        }

        front.why = "RISC-V";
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
        var sink: riscv.Code = .{
            .m = list,
            .at = at,
            .size = size,
            .labels = labels,
            .bytes = &.{},
            .refs = &.{},
            .short = short,
            .each_sym = each_sym,
            .each_call = each_call,
        };
        const unwind = try gpa.alloc(riscv.Unwind, if (cx.mod.strip) 0 else room);
        defer gpa.free(unwind);
        sink.unwind = unwind;
        for (0..cx.mod.patchable_function_entry) |_| try sink.inst(.{ .op = .addi, .wide = true });
        const cc = cx.fn_type.fnCallingConvention(zcu);
        try riscv.generate(&f, &s, .{
            .saved_sse = if (cx.arch.riscv64.hard) 0x0ffc_0300 else 0,
            .m = cpu.has(.riscv, .m),
            .a = cpu.has(.riscv, .a) or (cpu.has(.riscv, .zaamo) and cpu.has(.riscv, .zalrsc)),
            .f = cpu.has(.riscv, .f),
            .d = cpu.has(.riscv, .d),
            .zba = cpu.has(.riscv, .zba),
            .zbb = cpu.has(.riscv, .zbb),
            .zbs = cpu.has(.riscv, .zbs),
            .c = short,
            .frame = cc != .naked and (!cx.mod.strip or !cx.mod.omit_frame_pointer),
            .varargs = zcu.typeToFunc(cx.fn_type).?.is_var_args,
            .naked = cc == .naked,
        }, &sink);
        front.why = "a far jump";
        var code = try finish(cx, &f, &sink, syms, texts);
        errdefer code.deinit(gpa);
        try describeFrame(gpa, &sink, &code);
        try describeVars(gpa, &f, b.vars[0..b.nvar], &code);
        j.out.* = code;
    }
};

fn describeFrame(gpa: std.mem.Allocator, sink: *const riscv.Code, code: *Code) Error!void {
    const list = try gpa.alloc(Code.Frame, sink.nu);
    for (list, sink.unwind[0..sink.nu]) |*to, x| to.* = .{ .at = sink.at[x.at], .op = x.op };
    code.frame = list;
}
fn describeVars(gpa: std.mem.Allocator, f: *const ir.Func, vars: []const front.Build.Var, code: *Code) Error!void {
    if (vars.len == 0) return;
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(gpa);
    try names.appendSlice(gpa, code.names);
    var list: std.ArrayList(Code.Var) = .empty;
    defer list.deinit(gpa);
    for (vars) |x| {
        switch (x.at) {
            // Nothing in the code speaks of it: it is behind a return.
            .slot, .pointer => |n| if (!f.slots[n].used) continue,
            .known => {},
        }
        try list.append(gpa, .{
            .name = .{ .at = @intCast(names.items.len), .len = @intCast(x.name.len) },
            .arg = x.arg,
            .ty = x.ty.toIntern(),
            .at = switch (x.at) {
                .slot => |n| .{ .stack = f.slots[n].off },
                .pointer => |n| .{ .pointer = f.slots[n].off },
                .known => |v| .{ .known = v.toIntern() },
            },
        });
        try names.appendSlice(gpa, x.name);
    }
    const own = try names.toOwnedSlice(gpa);
    gpa.free(code.names);
    code.names = own;
    code.vars = try list.toOwnedSlice(gpa);
}

/// Operands in registers that have a purpose of their own.
fn checkAssembly(f: *const ir.Func, syms: []const front.Sym, naked: bool) Error!void {
    for (syms) |x| if (x == .assembly) {
        // t0 is free unless values have to change places.
        var regs: usize = 0;
        var t: usize = 0;
        for (x.assembly.places) |p| if (p == .reg) {
            regs += 1;
            switch (number(p.reg.loc)) {
                t0 => t += 1,
                0, 1, 2, 3, 4, t1, 7, 8, as.vec + 30, as.vec + 31 => return no("operand of inline assembly in a reserved register"),
                else => {},
            }
        };
        if (t != 0 and regs != 1) return no("operand of inline assembly in t0 besides others");
    };
    if (naked) return;
    for (f.insts[0..f.n], 0..) |*i, v| if (i.op == .call and i.aux != none and syms[i.aux] == .assembly) {
        // The stack and frame pointer. What else has a purpose (gp, tp) is never read back from
        // an older copy.
        if (f.call(@intCast(v)).gp_clobber & ((1 << 2) | (1 << 8)) != 0) return no("inline assembly that changes sp or fp");
    };
}

fn assemble(cx: *const front.Ctx, a: *const front.Assembly, short: bool) Error!text.Code {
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
                    .i8 => .sb,
                    .i16 => .sh,
                    .i32 => .sw,
                    .i64 => .sd,
                    .f32 => .fsw,
                    .f64 => .fsd,
                    else => return no("outputs of inline assembly"),
                }, .b = g, .a = number(a.save_at), .imm = off };
                nt += 1;
            } else if (r.ty == .i32) {
                // The optimizer keeps these sign-extended; the text need not.
                tail[nt] = .{ .op = .addiw, .d = g, .a = g };
                nt += 1;
            }
        }
    }
    const cpu = &cx.target.cpu;
    var c = text.assemble(gpa, x.source, operands[0..n], .{
        .c = short,
        .zba = cpu.has(.riscv, .zba),
        .zbb = cpu.has(.riscv, .zbb),
        .pic = cx.pt.zcu.comp.config.pic,
    }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unsupported => return no(text.why),
    };
    if (nt == 0) return c;
    errdefer c.deinit(gpa);
    const all = try gpa.alloc(u8, c.bytes.len + 4 * nt);
    @memcpy(all[0..c.bytes.len], c.bytes);
    for (tail[0..nt], 0..) |m, k| std.mem.writeInt(u32, all[c.bytes.len + 4 * k ..][0..4], as.encode(m) catch unreachable, .little);
    gpa.free(c.bytes);
    c.bytes = all;
    return c;
}

/// How code finds the address of a symbol.
const Reach = enum {
    /// lui, addi: below 2 GB.
    absolute,
    /// auipc, addi: not further than 2 GB.
    relative,
    /// auipc, ld, addi: from the linker's table.
    table,
    /// lui, add, addi: at a known distance from the thread pointer.
    thread,
    /// auipc, ld, add, addi: the distance is in the linker's table.
    thread_table,
    /// auipc, addi: of what `__tls_get_addr` takes, in the linker's table.
    thread_pair,
};
/// Whether thread-local variables may be in a block that did not exist when the program began:
/// in code of a shared library, or that can become part of one.
pub fn threadPair(zcu: *const Zcu) bool {
    const config = &zcu.comp.config;
    return config.pic and config.output_mode != .Exe;
}
fn reach(cx: *const front.Ctx, sym: front.Sym) Reach {
    const zcu = cx.pt.zcu;
    const ip = &zcu.intern_pool;
    const config = &zcu.comp.config;
    switch (sym) {
        .tls => |nav| return if (threadPair(zcu)) .thread_pair else if (ip.getNav(nav).getExtern(ip) != null) .thread_table else .thread,
        .nav => |nav| if (ip.getNav(nav).getExtern(ip) != null) return .table,
        else => {},
    }
    if (config.pic) return .relative;
    return switch (cx.mod.code_model) {
        .default, .small, .medlow => .absolute,
        else => .relative,
    };
}

const Writer = struct {
    gpa: std.mem.Allocator,
    bytes: []u8,
    relocs: std.ArrayList(Code.Reloc) = .empty,
    names: std.ArrayList(u8) = .empty,

    fn deinit(o: *Writer) void {
        o.relocs.deinit(o.gpa);
        o.names.deinit(o.gpa);
    }
    fn put(o: *Writer, at: u32, m: M) Error!void {
        const w = as.encode(m) catch return no("offset from a symbol");
        std.mem.writeInt(u32, o.bytes[at..][0..4], w, .little);
    }
    fn reloc(o: *Writer, at: u32, kind: text.Kind, to: Code.Target, off: i64, hi: u32) Error!void {
        try o.relocs.append(o.gpa, .{ .at = at, .kind = kind, .target = to, .off = off, .hi = hi });
    }
    fn name(o: *Writer, x: []const u8) Error!Code.Target {
        const at: u32 = @intCast(o.names.items.len);
        try o.names.appendSlice(o.gpa, x);
        return .{ .name = .{ .at = at, .len = @intCast(x.len) } };
    }
    /// `last`: a jump, by way of t1.
    fn call(o: *Writer, at: u32, to: Code.Target, last: bool) Error!void {
        const by: u8 = if (last) t1 else as.ra;
        try o.put(at, .{ .op = .auipc, .d = by });
        try o.put(at + 4, .{ .op = .jalr, .d = if (last) as.zero else as.ra, .a = by });
        try o.reloc(at, .call, to, 0, 0);
    }
    fn address(o: *Writer, at: u32, d: u8, how: Reach, to: Code.Target, off: i64) Error!void {
        switch (how) {
            .absolute => {
                try o.put(at, .{ .op = .lui, .d = d });
                try o.put(at + 4, .{ .op = .addi, .d = d, .a = d });
                try o.reloc(at, .hi, to, off, 0);
                try o.reloc(at + 4, .lo_i, to, off, 0);
            },
            .relative, .thread_pair => {
                try o.put(at, .{ .op = .auipc, .d = d });
                try o.put(at + 4, .{ .op = .addi, .d = d, .a = d });
                if (how == .thread_pair and off != 0) return no("offset from a thread-local variable");
                try o.reloc(at, if (how == .relative) .pc_hi else .tls_gd_hi, to, off, 0);
                try o.reloc(at + 4, .pc_lo_i, to, 0, at);
            },
            .table, .thread_table => {
                const thread = how == .thread_table;
                try o.put(at, .{ .op = .auipc, .d = d });
                try o.put(at + 4, .{ .op = .ld, .d = d, .a = d });
                try o.reloc(at, if (thread) .tls_got_hi else .got_hi, to, 0, 0);
                try o.reloc(at + 4, .pc_lo_i, to, 0, at);
                if (thread) try o.put(at + 8, .{ .op = .add, .d = d, .a = d, .b = tp });
                try o.put(at + @as(u32, if (thread) 12 else 8), .{ .op = .addi, .d = d, .a = d, .imm = off });
            },
            .thread => {
                try o.put(at, .{ .op = .lui, .d = d });
                try o.put(at + 4, .{ .op = .add, .d = d, .a = d, .b = tp });
                try o.put(at + 8, .{ .op = .addi, .d = d, .a = d });
                try o.reloc(at, .tp_hi, to, off, 0);
                try o.reloc(at + 4, .tp_add, to, off, 0);
                try o.reloc(at + 8, .tp_lo_i, to, off, 0);
            },
        }
    }
};

/// Into and out of inlined functions, from `scope` to `to`. One may be entered again and again: the
/// optimizer mixes its code with other code.
fn goScope(gpa: std.mem.Allocator, f: *const ir.Func, lines: *std.ArrayList(Code.Line), at: u32, scope: *u32, to: u32) Error!void {
    while (scope.* != to) {
        const next = f.nextScope(scope.*, to);
        if (next > scope.*) {
            const x = f.scopes[next - 1];
            // The place of the call is the last line of the caller.
            try lines.append(gpa, .{ .at = at, .what = stmt(f, x.loc) });
            try lines.append(gpa, .{ .at = at, .what = .{ .enter = @fromBackingInt(@intCast(x.func)) } });
        } else try lines.append(gpa, .{ .at = at, .what = .leave });
        scope.* = next;
    }
}
fn stmt(f: *const ir.Func, loc: u32) @FieldType(Code.Line, "what") {
    const x = f.places[loc - 1];
    return .{ .stmt = .{ .line = x.line, .column = x.column } };
}

fn finish(cx: *const front.Ctx, f: *const ir.Func, p: *riscv.Code, syms: []const front.Sym, texts: []const ?text.Code) Error!Code {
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
    const refs = try gpa.alloc(riscv.Code.Ref, nrefs);
    defer gpa.free(refs);
    p.bytes = bytes;
    p.refs = refs;
    try p.finish();

    var o: Writer = .{ .gpa = gpa, .bytes = bytes[0..p.len] };
    defer o.deinit();
    for (refs[0..p.nr]) |r| {
        const sym = syms[r.m.aux];
        if (r.m.op == .sym) {
            const to: Code.Target = switch (sym) {
                .nav, .tls => |x| .{ .nav = x },
                .uav => |x| .{ .uav = x },
                .lazy => |x| .{ .lazy = .{ .kind = .const_data, .ty = x } },
                .lazy_code, .name, .breakpoint, .assembly, .cas16 => return no("address of a library function"),
            };
            try o.address(r.at, r.m.d, reach(cx, sym), to, r.m.imm);
            continue;
        }
        const last = r.m.op == .tail;
        switch (sym) {
            .nav => |x| try o.call(r.at, .{ .nav = x }, last),
            .lazy_code => |x| try o.call(r.at, .{ .lazy = .{ .kind = .code, .ty = x } }, last),
            .name => |x| try o.call(r.at, try o.name(x), last),
            .breakpoint => if (r.size == 2)
                std.mem.writeInt(u16, o.bytes[r.at..][0..2], as.compress(.{ .op = .ebreak }).?, .little)
            else
                try o.put(r.at, .{ .op = .ebreak }),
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
                            .tls_got_hi, .tls_gd_hi, .pc_lo_i, .pc_lo_s, .tp_hi, .tp_add, .tp_lo_i, .tp_lo_s => .{ .nav = n },
                            else => return no("inline assembly: address of a thread-local variable"),
                        },
                        else => return no("symbol in inline assembly"),
                    },
                }, x.off, r.at + x.hi);
            },
            .uav, .lazy, .tls, .cas16 => return no("call of data"),
        }
    }

    var lines: std.ArrayList(Code.Line) = .empty;
    defer lines.deinit(gpa);
    if (!cx.mod.strip) {
        var last: u32 = 0;
        var scope: u32 = 0;
        for (p.m[0..p.n], p.at[0..p.n]) |m, at| if (m.loc != last and m.loc != 0) {
            last = m.loc;
            try goScope(gpa, f, &lines, at, &scope, f.places[last - 1].scope);
            try lines.append(gpa, .{ .at = at, .what = stmt(f, last) });
        };
        try goScope(gpa, f, &lines, p.len, &scope, 0);
    }
    const own = try gpa.dupe(u8, o.bytes);
    errdefer gpa.free(own);
    const relocs = try o.relocs.toOwnedSlice(gpa);
    errdefer gpa.free(relocs);
    const names = try o.names.toOwnedSlice(gpa);
    errdefer gpa.free(names);
    return .{ .bytes = own, .relocs = relocs, .names = names, .lines = try lines.toOwnedSlice(gpa) };
}

/// Code the compiler makes from a type: the function that names the values of an enum. It takes
/// the value in a0 and gives back the name's address and length there and in a1, or a null address.
pub fn generateLazy(lf: *link.File, pt: Zcu.PerThread, lazy_sym: link.File.LazySymbol, atom_index: link.File.AtomId, w: *std.Io.Writer) link.EmitError!void {
    const zcu = pt.zcu;
    const ty: Type = .fromInterned(lazy_sym.ty);
    if (lf.cast(.elf) == null) return zcu.codegenFailType(lazy_sym.ty, "RISC-V without LLVM: {t} files are not supported", .{lf.tag});
    if (ty.zigTypeTag(zcu) != .@"enum") return zcu.codegenFailType(lazy_sym.ty, "RISC-V without LLVM: no code for {f}", .{ty.fmt(zcu)});
    var code = tagNames(pt, ty) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoSpace, error.Unsupported => return zcu.codegenFailType(lazy_sym.ty, "RISC-V without LLVM: @tagName of {f}", .{ty.fmt(zcu)}),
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
    // Three constants, an addition, a branch and a return for each, and the ends.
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
    var refs: [1]riscv.Code.Ref = undefined;
    var p: riscv.Code = .{ .m = list, .at = at, .size = size, .labels = labels, .bytes = bytes, .refs = &refs, .short = target.cpu.has(.riscv, .c) };
    var buf: [as.li_max]M = undefined;
    if (fields.len != 0) try p.inst(.{ .op = .sym, .d = t0, .aux = 0 });
    var off: i64 = 0;
    for (0..fields.len) |k| {
        const x: i64 = switch (try codegen.lowerValue(pt, try pt.enumValueFieldIndex(ty, @intCast(k)), target)) {
            .immediate => |y| @bitCast(y),
            .undef, .none => 0,
            else => return error.Unsupported,
        };
        const v = if (width >= 64) x else if (info.signedness == .signed) ir.signExtend(x, width) else ir.zeroExtend(x, width);
        for (as.li(t1, v, &buf)) |m| try p.inst(m);
        try p.inst(.{ .op = .bne, .a = a0, .b = t1, .aux = @intCast(k) });
        if (as.fits12(off)) {
            try p.inst(.{ .op = .addi, .d = a0, .a = t0, .imm = off });
        } else {
            for (as.li(a0, off, &buf)) |m| try p.inst(m);
            try p.inst(.{ .op = .add, .d = a0, .a = a0, .b = t0 });
        }
        const len = fields.get(ip)[k].length(ip);
        for (as.li(a0 + 1, len, &buf)) |m| try p.inst(m);
        try p.inst(.{ .op = .jalr, .a = as.ra });
        try p.label(@intCast(k));
        // The names stand in a row, each with a zero behind it.
        off += len + 1;
    }
    try p.inst(.{ .op = .addi, .d = a0 });
    try p.inst(.{ .op = .jalr, .a = as.ra });
    try p.finish();

    var o: Writer = .{ .gpa = gpa, .bytes = bytes[0..p.len] };
    defer o.deinit();
    for (refs[0..p.nr]) |r| try o.address(r.at, r.m.d, if (zcu.comp.config.pic) .relative else switch (mod.code_model) {
        .default, .small, .medlow => .absolute,
        else => .relative,
    }, .{ .lazy = .{ .kind = .const_data, .ty = ty.toIntern() } }, 0);
    const own = try gpa.dupe(u8, o.bytes);
    errdefer gpa.free(own);
    return .{ .bytes = own, .relocs = try o.relocs.toOwnedSlice(gpa), .names = &.{}, .lines = &.{} };
}
