//! Release builds: the machine instructions of zpm's optimizer (`sig_opt`) become
//! `Mir`, so linking, relocations, unwind and debug information work as they do for all code.
//! The translation to the optimizer's form is ../opt.sig.

const std = @import("std");
const opt = @import("sig_opt");
const front = @import("../opt.sig");
const general_only = @import("../general_only.sig");
const Air = @import("../../Air.sig");
const Zcu = @import("../../Zcu.sig");
const InternPool = @import("../../InternPool.sig");
const Type = @import("../../Type.sig");
const CodeGen = @import("CodeGen.sig");
const Mir = @import("Mir.sig");
const Lower = @import("Lower.sig");
const abi = @import("abi.sig");
const stack_protector = @import("../stack_protector.sig");
const coverage = @import("../coverage.sig");
const debug_places = @import("../debug_places.sig");
const bits = @import("bits.sig");
const Register = bits.Register;

const ir = opt.ir;
const emit = opt.emit;
const Ty = ir.Ty;
const B = ir.B;
const none = ir.none;
const no = front.no;
const Error = front.Error;
const Sym = front.Sym;

fn context(cg: *CodeGen, call_info: *const CodeGen.CallMCValues) front.Ctx {
    return .{
        .gpa = cg.gpa,
        .pt = cg.pt,
        .air = cg.air,
        .liveness = cg.liveness,
        .mod = cg.mod,
        .target = cg.target,
        .fn_type = cg.fn_type,
        .follows = cg.mod.optimize_mode != .debug,
        .can = if (general_only.needed(cg.target)) .{
            .vec = false,
            .float = false,
            .double = false,
            .sqrt = false,
            .clz = cg.hasFeature(.lzcnt),
            .ctz = cg.hasFeature(.bmi),
            .popcnt = cg.hasFeature(.popcnt),
        } else .{
            .wide = cg.hasFeature(.avx2),
            .mul32 = cg.hasFeature(.sse4_1),
            .small = cg.hasFeature(.avx2),
            .masks = true,
            .eq64 = cg.hasFeature(.sse4_1),
            .cmp64 = cg.hasFeature(.sse4_2),
            .ends = cg.hasFeature(.sse4_1),
            .round = cg.hasFeature(.sse4_1),
            .fma = cg.hasFeature(.fma),
            .clz = cg.hasFeature(.lzcnt),
            .ctz = cg.hasFeature(.bmi),
            .popcnt = cg.hasFeature(.popcnt),
            .half = cg.hasFeature(.f16c),
        },
        .arch = .{ .x86_64 = .{ .cg = cg, .own = call_info } },
        .tail = ir.Loc.gp(opt.regalloc.scratch_gp),
        .trace = .{ .loc = ir.Loc.gp(traceReg().enc()), .back = true },
        .va_list = .{ .kind = if (cg.target.os.tag == .windows or cg.target.os.tag == .uefi) .pointer else .x86_64_sysv },
    };
}

/// `resolveCallingConventionValues` keeps it free.
fn traceReg() Register {
    const all = abi.getCAbiIntParamRegs(.auto);
    return all[all.len - 1];
}

/// Whether `cg`'s function has been generated.
pub fn generate(cg: *CodeGen, func: *const InternPool.Key.Func, call_info: *const CodeGen.CallMCValues) std.mem.Allocator.Error!bool {
    if (cg.target.cpu.arch != .x86_64 or !front.wants(cg.pt, cg.mod, func, &cg.air)) return false;
    var cx = context(cg, call_info);
    cx.func = func;
    return front.drive(&cx, func, Job{ .cg = cg, .cx = &cx, .func = func, .call_info = call_info });
}

/// For `front.Inliner`: a function that is not being generated yet.
pub fn summarize(pt: Zcu.PerThread, func_index: InternPool.Index, air: Air, liveness: Air.Liveness, job: front.Inliner.Kept.Job) Error!void {
    const zcu = pt.zcu;
    const func = zcu.funcInfo(func_index);
    const mod = zcu.navFileScope(func.owner_nav).mod.?;
    var cg: CodeGen = .{
        .gpa = zcu.gpa,
        .pt = pt,
        .air = air,
        .liveness = liveness,
        .target = &mod.resolved_target.result,
        .mod = mod,
        .owner = .{ .nav_index = func.owner_nav },
        .inline_func = func_index,
        .args = undefined,
        .va_info = undefined,
        .ret_mcv = undefined,
        .err_ret_trace_reg = undefined,
        .fn_type = .fromInterned(func.ty),
    };
    var ci = cg.resolveCallingConventionValues(zcu.typeToFunc(cg.fn_type).?, &.{}, .args_frame) catch |e| switch (e) {
        error.OutOfMemory => |x| return x,
        else => return,
    };
    defer ci.deinit(&cg);
    const cx = context(&cg, &ci);
    return job.run(&cx);
}

pub const Abi = struct {
    cg: *CodeGen,
    /// Of the function itself.
    own: *const CodeGen.CallMCValues,

    pub fn convention(x: Abi, b: *front.Build, info: InternPool.Key.FuncType, more: []const Type, call: bool, out: *front.Conv) Error!void {
        if (!call) return fill(b, info, more, x.own, out);
        var ci = x.cg.resolveCallingConventionValues(info, more, .call_frame) catch |e| switch (e) {
            error.OutOfMemory => |y| return y,
            else => return no("calling convention"),
        };
        defer ci.deinit(x.cg);
        try fill(b, info, more, &ci, out);
    }
    fn fill(b: *front.Build, info: InternPool.Key.FuncType, more: []const Type, ci: *const CodeGen.CallMCValues, out: *front.Conv) Error!void {
        const zcu = b.cg.pt.zcu;
        const c_abi = info.cc != .auto;
        out.stack = ci.stack_byte_count;
        out.stack_align = @intCast(ci.stack_align.toByteUnits().?);
        const params = info.param_types.get(&zcu.intern_pool);
        for (ci.args, out.args[0..ci.args.len], 0..) |m, *o, i| {
            const ty: Type = if (i < params.len) .fromInterned(params[i]) else more[i - params.len];
            if (m == .none or m == .unreach) continue;
            o.* = .{ .pieces = try pieces(b, ty, m), .extend = c_abi and m == .register, .by_ref = m == .indirect or m == .indirect_load_frame };
        }
        if (info.is_var_args and info.cc == .x86_64_sysv) out.told = .{ .loc = ir.Loc.gp(0), .n = ci.fp_count };
        if (info.is_var_args) out.va = switch (info.cc) {
            .x86_64_sysv => .{
                .stack = 16,
                .named = std.mem.alignForward(u32, @intCast(ci.stack_byte_count), 8),
                .gp = .{ .regs = &.{ 7, 6, 2, 1, 8, 9 }, .used = @intCast(ci.gp_count) },
                .sse = if (general_only.needed(b.cg.target)) .{} else .{ .regs = &.{ 0, 1, 2, 3, 4, 5, 6, 7 }, .used = @intCast(ci.fp_count) },
            },
            // Every argument has one register or one place on the stack, which begins with places
            // for the registers.
            .x86_64_win => .{
                .stack = 16,
                .named = @intCast(8 * params.len),
                .gp = .{ .regs = &.{ 1, 2, 8, 9 }, .used = @intCast(@min(4, params.len)) },
                .home = .stack,
            },
            else => null,
        };
        out.ret = switch (ci.return_value.long) {
            .indirect => |r| .{ .memory = .{ .in = ir.Loc.gp(r.reg.enc()), .out = ir.Loc.gp(ci.return_value.short.indirect.reg.enc()) } },
            else => .{ .value = .{ .pieces = try pieces(b, .fromInterned(info.return_type), ci.return_value.short), .extend = c_abi } },
        };
    }
    fn pieces(b: *front.Build, ty: Type, m: CodeGen.MCValue) Error!front.Pieces {
        var r: front.Pieces = .{};
        switch (m) {
            .none, .unreach => {},
            .register => |x| try piece(b, &r, x, 0, b.tySize(ty), ty),
            .register_pair => |x| try row(b, &r, &x, ty),
            .register_triple => |x| try row(b, &r, &x, ty),
            .register_quadruple => |x| try row(b, &r, &x, ty),
            // Variable arguments on Windows: a float in both kinds of register.
            .register_tee => |x| for (x) |y| if (y != .none) try piece(b, &r, y, 0, b.tySize(ty), ty),
            .load_frame => |fr| return b.onStack(ty, @intCast(fr.off)),
            // The address of the value.
            .indirect => |x| if (x.off == 0) try r.add(ir.Loc.gp(x.reg.enc()), 0, .i64) else return no("argument place"),
            .indirect_load_frame => |fr| try r.add(ir.Loc.stack(@intCast(fr.off)), 0, .i64),
            else => return no("argument place"),
        }
        return r;
    }
    /// Eight bytes in each.
    fn row(b: *front.Build, r: *front.Pieces, xs: []const Register, ty: Type) Error!void {
        const size = b.tySize(ty);
        if (size > 8 * xs.len or size <= 8 * (xs.len - 1)) return no("vector in several registers");
        for (xs, 0..) |x, i| try piece(b, r, x, 8 * i, @min(8, size - 8 * i), ty);
    }
    /// `size` bytes of the value from `off` on.
    fn piece(b: *front.Build, r: *front.Pieces, x: Register, off: u64, size: u64, ty: Type) Error!void {
        if (x.isClass(.general_purpose)) return r.add(ir.Loc.gp(x.enc()), off, .i64);
        if (!x.isClass(.sse)) return no("x87");
        const t: Ty = if (size > 16) blk: {
            if (b.flat(ty)) |fl| if (fl.n == 1) break :blk fl.ty[0];
            if (size > 32 or !b.cg.can.wide) return no("argument in a wide register");
            break :blk .v4i64;
        } else if (size > 8) blk: {
            if (b.flat(ty)) |fl| if (fl.n == 1) break :blk fl.ty[0];
            break :blk .v2i64;
        } else if (size > 4) .f64 else .f32;
        try r.add(ir.Loc.sse(x.enc()), off, t);
    }

    pub fn library(x: Abi, locs: []u32) front.Library {
        const cc: std.lang.CallingConvention.Tag = if (x.cg.target.os.tag == .windows) .x86_64_win else .x86_64_sysv;
        for (locs, abi.getCAbiIntParamRegs(cc)[0..locs.len]) |*l, r| l.* = ir.Loc.gp(r.enc());
        return .{ .cc = cc, .second = 2, .stack = if (cc == .x86_64_win) 32 else 0 };
    }
};

/// Where a function that names enum values takes the value and gives back the slice.
pub fn nameRegs(in: *[1]u32) [2]u32 {
    in[0] = ir.Loc.gp(abi.getCAbiIntParamRegs(.auto)[0].enc());
    const out = abi.getCAbiIntReturnRegs(.auto);
    return .{ ir.Loc.gp(out[0].enc()), ir.Loc.gp(out[1].enc()) };
}

pub fn clobbers(cc: std.lang.CallingConvention.Tag) front.Clobbers {
    var gp: u32 = 0xffff & ~@as(u32, (1 << opt.regalloc.rsp) | (1 << opt.regalloc.rbp));
    var sse: u32 = 0xffff;
    for (abi.getCalleePreservedRegs(cc)) |r| {
        const m = @as(u32, 1) << @intCast(r.enc());
        if (r.isClass(.general_purpose)) gp &= ~m else if (r.isClass(.sse)) sse &= ~m;
    }
    if (cc == .x86_64_win) sse |= gives_low;
    return .{ .gp = gp, .sse = sse };
}

/// xmm6 to xmm15: a function that C on Windows can call gives their lower halves back.
const low_sse: u32 = 0xffc0;
/// In `Clobbers.sse`, behind the registers: the callee does that. No value stays in them during the
/// call, since the upper halves are lost, but the caller does not have to save them for it.
const gives_low: u32 = 1 << 16;

/// Which of `low_sse` the calls of the function destroy.
fn lostLow(f: *const ir.Func) u32 {
    var lost: u32 = 0;
    for (f.rpo[0..f.nr]) |k| {
        var v = f.blocks[k].first;
        while (v != none) : (v = f.insts[v].next) {
            if (f.insts[v].op != .call) continue;
            const sse = f.call(v).sse_clobber;
            if (sse & gives_low == 0) lost |= sse & low_sse;
        }
    }
    return lost;
}

const Job = struct {
    cg: *CodeGen,
    cx: *const front.Ctx,
    func: *const InternPool.Key.Func,
    call_info: *const CodeGen.CallMCValues,

    pub fn attempt(j: Job, mem: []align(16) u8, insts: u32) Error!void {
        const cg = j.cg;
        const before = cg.mir_instructions.len;
        const extra = cg.mir_extra.items.len;
        const strings = cg.mir_string_bytes.items.len;
        const counted = cg.mir_coverage.items.len;
        errdefer {
            cg.mir_coverage.shrinkRetainingCapacity(counted);
            cg.mir_instructions.shrinkRetainingCapacity(before);
            cg.mir_extra.shrinkRetainingCapacity(extra);
            cg.mir_string_bytes.shrinkRetainingCapacity(strings);
            cg.mir_strings.clearRetainingCapacity();
        }
        try write(cg, j.cx, j.func, j.call_info, mem, insts);
    }
};

fn write(cg: *CodeGen, cx: *const front.Ctx, func: *const InternPool.Key.Func, call_info: *const CodeGen.CallMCValues, mem: []align(16) u8, insts: u32) Error!void {
    var s: ir.Scratch = .{ .mem = mem };
    var f: ir.Func = undefined;
    var b = try front.start(cx, &s, &f, insts);
    const cc = b.cc;
    if (cg.pt.zcu.inliner) |*in| try in.run(&b, func.owner_nav, &s);
    const branches = cg.mod.branches();
    const general = general_only.needed(cg.target);
    try opt.optimize(&f, &s, if (general) .{
        .tables = !branches.landing,
        .unaligned = true,
        .widen = true,
        .off = front.passesOff(cg.pt.zcu.comp),
    } else .{
        .bytes = if (cg.mod.optimize_mode == .small) 0 else if (cg.hasFeature(.avx2)) 32 else 16,
        .mul32 = cg.hasFeature(.sse4_1),
        .small = cg.hasFeature(.avx2),
        // Jumps through tables would need marks at their targets too.
        .tables = !branches.landing,
        .masks = true,
        .cmp64 = cg.hasFeature(.sse4_2),
        .unaligned = true,
        .widen = true,
        .dot = true,
        .fma = cg.hasFeature(.fma),
        .off = front.passesOff(cg.pt.zcu.comp),
    });
    var saved: u32 = 0;
    for (abi.getCalleePreservedRegs(cc)) |r| if (r.isClass(.general_purpose) and r.enc() != opt.regalloc.rbp) {
        saved |= @as(u32, 1) << @intCast(r.enc());
    };
    const saved_sse: u32 = if (cc == .x86_64_win and !general) low_sse else 0;
    const avx = cg.hasFeature(.avx);
    const conf: emit.Config = .{
        .regs = .{ .saved_gp = saved, .saved_sse = saved_sse, .bmi2 = cg.hasFeature(.bmi2), .avx = avx, .general = general },
        .feat = .{
            .avx = avx,
            .avx2 = cg.hasFeature(.avx2),
            .fma = cg.hasFeature(.fma),
            .sse41 = cg.hasFeature(.sse4_1),
            .bmi2 = cg.hasFeature(.bmi2),
            .popcnt = cg.hasFeature(.popcnt),
            .lzcnt = cg.hasFeature(.lzcnt),
            .bmi = cg.hasFeature(.bmi),
        },
        .in_align = @intCast(call_info.stack_align.toByteUnits().?),
        .call_align = b.callAlign(),
        .landing = branches.landing,
    };
    front.why = "a value in a vector register";
    if (general and opt.softfloat.hasFloats(&f)) return error.Unsupported;
    front.why = "selection";
    try opt.select.run(&f, &s, conf.feat);
    front.why = "registers";
    const r = try opt.regalloc.run(&f, &s, conf.regs);
    front.why = "emission";
    var entries: usize = 0;
    for (f.rpo[0..f.nr]) |k| {
        const t = f.term(k);
        if (t != none and f.insts[t].op == .table) entries += f.entries(t).len;
    }
    var sink: Sink = .{
        .cg = cg,
        .f = &f,
        .syms = b.syms[0..b.nsym],
        .labels = try s.fill(u32, f.nb, none),
        .fix = try s.take(Sink.Fix, 2 * @as(usize, f.nb) + entries + 8),
        .avx = avx,
        .avx2 = cg.hasFeature(.avx2),
        .addresses = !cg.pt.zcu.comp.config.pic and cg.target.ofmt == .elf and cg.mod.code_model != .large,
        .first_entry = cg.mir_table.items.len,
        .line = .{ .line = func.rbrace_line, .column = func.rbrace_column },
        // On Windows the tables say what every function pushes (link/Coff/unwind.sig).
        .bare = cg.mod.omit_frame_pointer and cg.target.ofmt != .coff and !emit.hasCall(&f) and !emit.namesFrame(&f),
        .saves = if (saved_sse == 0) null else .{ .regs = lostLow(&f), .exits = try s.take(Mir.Inst.Index, f.nb) },
    };
    defer sink.points.deinit(cg.gpa);
    _ = try emit.run(&f, &s, conf, &r, &sink);
    try sink.patch();
    // The last thing that can fail.
    if (b.follow) cg.mir_places = try debug_places.collect(cg.gpa, cg.pt.zcu, &f, b.vars[0..b.nvar], sink.points.items);
}

/// Machine instructions to Mir.
const Sink = struct {
    cg: *CodeGen,
    f: *const ir.Func,
    syms: []const Sym,
    labels: []u32,
    fix: []Fix,
    nfix: usize = 0,
    avx: bool,
    avx2: bool,
    /// Tables hold addresses; otherwise they are jumps, which need nothing from the linker.
    addresses: bool,
    first_entry: usize,
    line: struct { line: u32, column: u32 },
    frame: emit.Frame = undefined,
    /// Nothing is on the stack but the return address: no call, no frame, no frame pointer.
    bare: bool,
    /// The last place told, and the inlined function that is open: `ir.Func.places`, `scopes`.
    loc: u32 = 0,
    /// Vector registers to give back. Which ones is known at the end, `patch` writes the code.
    saves: ?struct {
        regs: u32,
        entry: Mir.Inst.Index = undefined,
        exits: []Mir.Inst.Index,
        n: usize = 0,
    },
    scope: u32 = 0,
    /// Those of `ir.Func.vars`. They are no instructions: these are the same without them.
    points: std.ArrayList(debug_places.Places.Point) = .empty,

    const Fix = struct { inst: Mir.Inst.Index, to: B };
    const Tag = Mir.Inst.FixedTag;

    fn r(n: u8, ty: Ty) Register {
        if (n >= 16) {
            const x: Register = @fromBackingInt(@intCast(@backingInt(Register.xmm0) + (n - 16)));
            return if (ty.size() == 32) x.to256() else x.to128();
        }
        const x: Register = @fromBackingInt(@intCast(@backingInt(Register.rax) + n));
        return switch (ty.size()) {
            1 => x.to8(),
            2 => x.to16(),
            4 => x.to32(),
            else => x.to64(),
        };
    }
    fn mem(m: emit.Mem, ty: Ty) bits.Memory {
        return .{
            .base = .{ .reg = r(m.base, .i64) },
            .mod = .{ .rm = .{
                .size = switch (ty.size()) {
                    1 => .byte,
                    2 => .word,
                    4 => .dword,
                    8 => .qword,
                    16 => .xword,
                    else => .yword,
                },
                .index = if (m.index == 0xff) .none else r(m.index, .i64),
                .scale = switch (m.scale) {
                    0 => .@"1",
                    1 => .@"2",
                    2 => .@"4",
                    else => .@"8",
                },
                .disp = m.disp,
            } },
        };
    }
    fn number(x: i64, ty: Ty) bits.Immediate {
        return switch (ty) {
            .i64 => if (x >= std.math.minInt(i32) and x <= std.math.maxInt(i32)) .s(@intCast(x)) else .u(@bitCast(x)),
            .i8 => .s(@as(i8, @truncate(x))),
            .i16 => .s(@as(i16, @truncate(x))),
            else => .s(@truncate(x)),
        };
    }
    /// reg <- reg, imm or mem
    fn rx(s: *Sink, tag: Tag, d: Register, b: emit.Arg, ty: Ty) !void {
        switch (b) {
            .reg => |x| try s.cg.asmRegisterRegister(tag, d, r(x, ty)),
            .imm => |x| try s.cg.asmRegisterImmediate(tag, d, number(x, ty)),
            .mem => |x| try s.cg.asmRegisterMemory(tag, d, mem(x, ty)),
            .none => return error.Unsupported,
        }
    }
    /// A float operation in its scalar and packed forms, with and without AVX.
    fn fl(s: *Sink, comptime op: Mir.Inst.Tag, ty: Ty) Tag {
        const v = s.avx;
        return switch (ty) {
            .f32 => if (v) .{ .v_ss, op } else .{ ._ss, op },
            .f64 => if (v) .{ .v_sd, op } else .{ ._sd, op },
            .v2f64, .v4f64 => if (v) .{ .v_pd, op } else .{ ._pd, op },
            else => if (v) .{ .v_ps, op } else .{ ._ps, op },
        };
    }
    fn three(s: *Sink, tag: Tag, m: *const emit.M) !void {
        const d = r(m.d, m.ty);
        if (s.avx) switch (m.b) {
            .reg => |x| try s.cg.asmRegisterRegisterRegister(tag, d, r(m.a, m.ty), r(x, m.ty)),
            .mem => |x| try s.cg.asmRegisterRegisterMemory(tag, d, r(m.a, m.ty), mem(x, m.ty)),
            else => return error.Unsupported,
        } else try s.rx(tag, d, m.b, m.ty);
    }
    fn ints(s: *Sink, comptime op: Mir.Inst.Tag, ty: Ty) Tag {
        const v = s.avx;
        return switch (ty.elem()) {
            .i8 => if (v) .{ .vp_b, op } else .{ .p_b, op },
            .i16 => if (v) .{ .vp_w, op } else .{ .p_w, op },
            .i32 => if (v) .{ .vp_d, op } else .{ .p_d, op },
            else => if (v) .{ .vp_q, op } else .{ .p_q, op },
        };
    }
    fn cond(cc: ir.Cc, float: bool) bits.Condition {
        return switch (cc) {
            .eq => if (float) .z_and_np else .e,
            .ne => if (float) .nz_or_p else .ne,
            .slt => .l,
            .sle => .le,
            .sgt => .g,
            .sge => .ge,
            .ult => .b,
            .ule => .be,
            .ugt => .a,
            .uge => .ae,
        };
    }

    pub fn begin(s: *Sink, fr: emit.Frame) !void {
        const cg = s.cg;
        s.frame = fr;
        if (cg.mod.branches().landing) try cg.asmOpOnly(.{ ._64, .endbr });
        s.bare = s.bare and fr.size == 0 and fr.realign == 0 and fr.saved_gp == 0 and s.saves == null;
        if (s.bare) {
            if (!cg.mod.strip) try cg.asmPseudo(.pseudo_dbg_prologue_end_none);
            return;
        }
        try cg.asmRegister(.{ ._, .push }, .rbp);
        try cg.asmPseudoImmediate(.pseudo_cfi_adjust_cfa_offset_i_s, .s(8));
        try cg.asmPseudoRegisterImmediate(.pseudo_cfi_rel_offset_ri_s, .rbp, .s(0));
        try cg.asmRegisterRegister(.{ ._, .mov }, .rbp, .rsp);
        try cg.asmPseudoRegister(.pseudo_cfi_def_cfa_register_r, .rbp);
        for (0..16) |n| if ((fr.saved_gp >> @intCast(n)) & 1 != 0) try cg.asmRegister(.{ ._, .push }, r(@intCast(n), .i64));
        if (s.saves) |*x| x.entry = try cg.asmVectorPlaceholders();
        if (fr.realign != 0) try cg.asmRegisterImmediate(.{ ._, .@"and" }, .rsp, .s(-@as(i32, @intCast(fr.realign))));
        const page = 1 << 12;
        if (fr.size == 0) {} else if (fr.size <= page) {
            try cg.asmRegisterImmediate(.{ ._, .sub }, .rsp, .s(@intCast(fr.size)));
        } else if (fr.size < page * Lower.pseudo_probe_adjust_unrolled_max_insts) {
            _ = try cg.addInst(.{ .tag = .pseudo, .ops = .pseudo_probe_adjust_unrolled_ri_s, .data = .{ .ri = .{ .r1 = .rsp, .i = fr.size } } });
        } else {
            _ = try cg.addInst(.{ .tag = .pseudo, .ops = .pseudo_probe_adjust_setup_rri_s, .data = .{ .rri = .{ .r1 = .rsp, .r2 = .r10, .i = fr.size } } });
            _ = try cg.addInst(.{ .tag = .pseudo, .ops = .pseudo_probe_adjust_loop_rr, .data = .{ .rr = .{ .r1 = .rsp, .r2 = .r10 } } });
        }
        if (!cg.mod.strip) try cg.asmPseudo(.pseudo_dbg_prologue_end_none);
    }
    /// Returns, or goes on in the function of a tail call.
    fn end(s: *Sink, m: *const emit.M) !void {
        const cg = s.cg;
        switch (m.imm) {
            0 => try cg.asmOpOnly(.{ ._, .ret }),
            1 => {
                // Through a register: an address is found in every kind of file.
                const to = r(opt.regalloc.scratch_gp, .i64);
                try cg.asmRegisterMemory(.{ ._, .lea }, to, .{
                    .base = .{ .nav = switch (s.syms[m.aux]) {
                        .nav => |x| x,
                        else => return error.Unsupported,
                    } },
                    .mod = .{ .rm = .{ .size = .qword } },
                });
                try cg.asmRegister(.{ ._mp, .j }, to);
            },
            else => try cg.asmRegister(.{ ._mp, .j }, r(m.a, .i64)),
        }
    }
    pub fn label(s: *Sink, b: B) !void {
        s.labels[b] = @intCast(s.cg.mir_instructions.len);
    }
    pub fn point(s: *Sink, _: u32, less: bool) !void {
        try s.points.append(s.cg.gpa, .{ .at = @intCast(s.cg.mir_instructions.len), .less = less });
    }
    fn jump(s: *Sink, i: Mir.Inst.Index, to: B) !void {
        if (s.nfix == s.fix.len) return error.NoSpace;
        s.fix[s.nfix] = .{ .inst = i, .to = to };
        s.nfix += 1;
    }
    fn patch(s: *Sink) !void {
        // A block that is never reached may be empty and last: jumps want an instruction.
        const last = s.cg.mir_instructions.len;
        const table = s.cg.mir_table.items[s.first_entry..];
        if (for (s.fix[0..s.nfix]) |x| {
            if (s.labels[x.to] == last) break true;
        } else for (table) |x| {
            if (s.labels[x] == last) break true;
        } else false) try s.cg.asmOpOnly(.{ ._2, .ud });
        for (table) |*x| x.* = s.labels[x.*];
        const data = s.cg.mir_instructions.items(.data);
        for (s.fix[0..s.nfix]) |x| data[x.inst].inst.inst = s.labels[x.to];
        if (s.saves) |x| if (x.regs & low_sse != 0) {
            const regs: u16 = @intCast(x.regs & low_sse);
            const pushed = 8 * @as(u32, @popCount(s.frame.saved_gp));
            try s.cg.setVectorSaves(x.entry, pushed, regs);
            for (x.exits[0..x.n]) |i| try s.cg.setVectorRestores(i, pushed, regs);
        };
        try s.goScope(0);
    }

    fn tell(s: *Sink, loc: u32) !void {
        const x = &s.f.places[loc - 1];
        _ = try s.cg.addInst(.{ .tag = .pseudo, .ops = .pseudo_dbg_line_stmt_line_column, .data = .{ .line_column = .{ .line = x.line, .column = x.column } } });
    }
    /// Leaves and enters inlined functions until the code is in this one. A function may be
    /// entered again and again: the optimizer mixes its instructions with others.
    fn goScope(s: *Sink, to: u32) !void {
        while (s.scope != to) {
            const next = s.f.nextScope(s.scope, to);
            const enters = next > s.scope;
            // The place of the call is the last line of the caller.
            if (enters) try s.tell(s.f.scopes[next - 1].loc);
            _ = try s.cg.addInst(.{
                .tag = .pseudo,
                .ops = if (enters) .pseudo_dbg_enter_inline_func else .pseudo_dbg_leave_inline_func,
                .data = .{ .ip_index = if (next == 0) s.cg.inline_func else @fromBackingInt(@intCast(s.f.scopes[next - 1].func)) },
            });
            s.scope = next;
        }
    }

    pub fn inst(s: *Sink, m: emit.M) !void {
        const cg = s.cg;
        if (m.loc != s.loc and m.loc != 0 and !cg.mod.strip) {
            s.loc = m.loc;
            try s.goScope(s.f.places[m.loc - 1].scope);
            try s.tell(m.loc);
        }
        const ty = m.ty;
        if (s.saves) |*x| if (m.d >= 16 and m.d < 32) {
            x.regs |= @as(u32, 1) << @intCast(m.d - 16);
        };
        switch (m.op) {
            .mov => {
                if (m.b == .imm and ty == .i64 and m.b.imm >= 0 and m.b.imm <= std.math.maxInt(u32)) {
                    return cg.asmRegisterImmediate(.{ ._, .mov }, r(m.d, .i32), .u(@intCast(m.b.imm)));
                }
                if (m.b == .imm and ty != .i64) {
                    // The whole register: constants of any narrow type.
                    return cg.asmRegisterImmediate(.{ ._, .mov }, r(m.d, .i32), .u(@as(u32, @truncate(@as(u64, @bitCast(m.b.imm))))));
                }
                try s.rx(.{ ._, .mov }, r(m.d, ty), m.b, ty);
            },
            .store => if (m.a == 0xff)
                try cg.asmMemoryImmediate(.{ ._, .mov }, mem(m.b.mem, ty), number(m.imm, ty))
            else
                try cg.asmMemoryRegister(.{ ._, .mov }, mem(m.b.mem, ty), r(m.a, ty)),
            .lea => try cg.asmRegisterMemory(.{ ._, .lea }, r(m.d, if (ty == .i32) .i32 else .i64), mem(m.b.mem, .i64)),
            .lea_sym => try cg.asmRegisterMemory(.{ ._, .lea }, r(m.d, .i64), .{
                .base = switch (s.syms[m.aux]) {
                    .nav => |x| .{ .nav = x },
                    .uav => |x| .{ .uav = x },
                    .lazy => |x| .{ .lazy_sym = .{ .kind = .const_data, .ty = x } },
                    .name, .tls, .lazy_code, .breakpoint, .assembly, .cas16, .count, .guard, .pause, .prefetch, .vector => return error.Unsupported,
                },
                .mod = .{ .rm = .{ .size = .qword } },
            }),
            .movzx => try s.rx(.{ ._, .movzx }, r(m.d, .i32), m.b, m.from),
            .movsx => try s.rx(if (m.from == .i32) .{ ._d, .movsx } else .{ ._, .movsx }, r(m.d, ty), m.b, m.from),
            .add => try s.rx(.{ ._, .add }, r(m.d, ty), m.b, ty),
            .sub => try s.rx(.{ ._, .sub }, r(m.d, ty), m.b, ty),
            .@"and" => try s.rx(.{ ._, .@"and" }, r(m.d, ty), m.b, ty),
            .@"or" => try s.rx(.{ ._, .@"or" }, r(m.d, ty), m.b, ty),
            .xor => try s.rx(.{ ._, .xor }, r(m.d, ty), m.b, ty),
            .imul => try s.rx(.{ .i_, .mul }, r(m.d, ty), m.b, ty),
            .imul3 => try cg.asmRegisterRegisterImmediate(.{ .i_, .mul }, r(m.d, ty), r(m.b.reg, ty), number(m.imm, ty)),
            .cmp => try s.rx(.{ ._, .cmp }, r(m.a, ty), m.b, ty),
            .@"test" => try s.rx(.{ ._, .@"test" }, r(m.a, ty), m.b, ty),
            .shl, .shr, .sar => {
                const tag: Tag = if (m.op == .shl) .{ ._l, .sh } else if (m.op == .shr) .{ ._r, .sh } else .{ ._r, .sa };
                switch (m.b) {
                    .imm => |x| try cg.asmRegisterImmediate(tag, r(m.d, ty), .u(@intCast(x & 63))),
                    else => try cg.asmRegisterRegister(tag, r(m.d, ty), .cl),
                }
            },
            .ror => switch (m.b) {
                .imm => |x| try cg.asmRegisterImmediate(.{ ._r, .ro }, r(m.d, ty), .u(@intCast(x))),
                else => try cg.asmRegisterRegister(.{ ._r, .ro }, r(m.d, ty), .cl),
            },
            .shlx => try cg.asmRegisterRegisterRegister(.{ ._lx, .sh }, r(m.d, ty), r(m.a, ty), r(m.b.reg, ty)),
            .shrx => try cg.asmRegisterRegisterRegister(.{ ._rx, .sh }, r(m.d, ty), r(m.a, ty), r(m.b.reg, ty)),
            .sarx => try cg.asmRegisterRegisterRegister(.{ ._rx, .sa }, r(m.d, ty), r(m.a, ty), r(m.b.reg, ty)),
            .neg => try cg.asmRegister(.{ ._, .neg }, r(m.d, ty)),
            .not => try cg.asmRegister(.{ ._, .not }, r(m.d, ty)),
            .bswap => try cg.asmRegister(.{ .b_, .swap }, r(m.d, ty)),
            .mul_hi => try cg.asmRegister(.{ ._, .mul }, r(m.a, ty)),
            .imul_hi => try cg.asmRegister(.{ .i_, .mul }, r(m.a, ty)),
            .cdq => try cg.asmOpOnly(if (ty == .i64) .{ ._, .cqo } else .{ ._, .cdq }),
            .div => try cg.asmRegister(.{ ._, .div }, r(m.a, ty)),
            .idiv => try cg.asmRegister(.{ .i_, .div }, r(m.a, ty)),
            .lzcnt => try s.rx(.{ ._, .lzcnt }, r(m.d, ty), m.b, ty),
            .tzcnt => try s.rx(if (cg.hasFeature(.bmi)) .{ ._, .tzcnt } else .{ ._f, .bs }, r(m.d, ty), m.b, ty),
            .popcnt => try s.rx(.{ ._, .popcnt }, r(m.d, ty), m.b, ty),
            .setcc => try cg.asmSetccRegister(cond(m.cc, m.float), r(m.d, .i8), if (m.float) .r10b else .none),
            .cmov => {
                const cc = cond(m.cc, m.float);
                var x = r(m.b.reg, ty);
                if (cc == .z_and_np) {
                    // This form writes its source.
                    const t = r(opt.regalloc.scratch_gp, ty);
                    try cg.asmRegisterRegister(.{ ._, .mov }, t, x);
                    x = t;
                }
                try cg.asmCmovccRegisterRegister(cc, r(m.d, ty), x);
            },
            .xchg_mem => try cg.asmMemoryRegister(.{ ._g, .xch }, mem(m.b.mem, ty), r(m.d, ty)),
            .xadd_mem => try cg.asmMemoryRegister(.{ .@"lock _", .xadd }, mem(m.b.mem, ty), r(m.d, ty)),
            .cas_mem => try cg.asmMemoryRegister(.{ .@"lock _", .cmpxchg }, mem(m.b.mem, ty), r(m.a, ty)),
            .mfence => try cg.asmOpOnly(.{ .m_, .fence }),
            .xchg => try cg.asmRegisterRegister(.{ ._g, .xch }, r(m.d, .i64), r(m.a, .i64)),
            .jmp => try s.jump(try cg.asmJmpReloc(0), m.aux),
            .jcc => try s.jump(try cg.asmJccReloc(cond(m.cc, m.float), 0), m.aux),
            .jump_table => if (s.addresses) {
                try cg.asmMemory(.{ ._mp, .j }, .{ .base = .table, .mod = .{ .rm = .{
                    .size = .ptr,
                    .index = r(m.a, .i64),
                    .scale = .fromFactor(8),
                    .disp = @intCast(8 * cg.mir_table.items.len),
                } } });
            } else {
                // Every entry is `jmp` with four bytes of distance: five bytes.
                const to = r(opt.regalloc.scratch_gp, .i64);
                const at: Mir.Inst.Index = @intCast(cg.mir_instructions.len + 4);
                try cg.asmRegisterMemory(.{ ._, .lea }, to, .{ .base = .{ .rip_inst = at }, .mod = .{ .rm = .{ .size = .qword } } });
                try cg.asmRegisterMemory(.{ ._, .lea }, to, .{ .base = .{ .reg = to }, .mod = .{ .rm = .{
                    .size = .qword,
                    .index = r(m.a, .i64),
                    .scale = .fromFactor(4),
                } } });
                try cg.asmRegisterRegister(.{ ._, .add }, to, r(m.a, .i64));
                try cg.asmRegister(.{ ._mp, .j }, to);
                std.debug.assert(cg.mir_instructions.len == at);
            },
            .jump_entry => if (s.addresses) {
                // The block, until `patch`.
                try cg.mir_table.append(cg.gpa, m.aux);
            } else try s.jump(try cg.asmJmpReloc(0), m.aux),
            .call_sym => switch (s.syms[m.aux]) {
                .nav => |x| try cg.asmImmediate(.{ ._, .call }, .{ .nav = .{ .index = x } }),
                .name => |x| try cg.asmImmediate(.{ ._, .call }, .{ .extern_func = try cg.addString(x) }),
                .tls => |x| try cg.asmRegisterMemory(.{ ._, .lea }, .rax, .{ .base = .{ .nav = x }, .mod = .{ .rm = .{ .size = .qword } } }),
                .lazy_code => |x| try cg.asmImmediate(.{ ._, .call }, .{ .lazy_sym = .{ .kind = .code, .ty = x } }),
                .breakpoint => try cg.asmOpOnly(.{ ._3, .int }),
                .cas16 => try cg.asmMemory(.{ .@"lock _16b", .cmpxchg }, .{ .base = .{ .reg = .rdi }, .mod = .{ .rm = .{ .size = .xword } } }),
                .count => {
                    const counters = r(opt.regalloc.scratch_gp, .i64);
                    try cg.asmRegisterMemory(.{ ._, .lea }, counters, if (cg.pt.zcu.coverage.counters) |x|
                        .{ .base = .{ .nav = x }, .mod = .{ .rm = .{ .size = .qword } } }
                    else
                        .{ .base = .{ .extern_func = try cg.addString(coverage.counters_name) } });
                    // `Emit` adds the number of the function's first one.
                    const nr = cg.mir_coverage.items.len;
                    try cg.mir_coverage.append(cg.gpa, @intCast(cg.mir_instructions.len));
                    try cg.asmMemoryImmediate(.{ .@"lock _", .add }, .{
                        .base = .{ .reg = counters },
                        .mod = .{ .rm = .{ .size = .byte, .disp = @intCast(nr) } },
                    }, .u(1));
                },
                .guard => try cg.asmRegisterMemory(.{ ._, .mov }, .rax, switch (stack_protector.guard(cg.target)) {
                    .thread => |offset| .{ .base = .{ .reg = if (cg.mod.code_model == .kernel) .gs else .fs }, .mod = .{ .rm = .{ .size = .qword, .disp = offset } } },
                    .symbol => |name| .{ .base = .{ .extern_func = try cg.addString(name) }, .mod = .{ .rm = .{ .size = .qword } } },
                }),
                .pause => try cg.asmOpOnly(.{ ._, .pause }),
                .prefetch => |how| {
                    const at: bits.Memory = .{ .base = .{ .reg = .rdi }, .mod = .{ .rm = .{ .size = .byte } } };
                    if (how.write and how.locality <= 2 and cg.hasFeature(.prefetchwt1))
                        try cg.asmMemory(.{ ._wt1, .prefetch }, at)
                    else if (how.write and cg.hasFeature(.prfchw))
                        try cg.asmMemory(.{ ._w, .prefetch }, at)
                    else
                        try cg.asmMemory(.{ switch (how.locality) {
                            0 => ._nta,
                            1 => ._t2,
                            2 => ._t1,
                            3 => ._t0,
                        }, .prefetch }, at);
                },
                .uav, .lazy, .assembly, .vector => return error.Unsupported,
            },
            .call_reg => try cg.asmRegister(.{ ._, .call }, r(m.a, .i64)),
            .ret => {
                try s.goScope(0);
                if (!cg.mod.strip) _ = try cg.addInst(.{ .tag = .pseudo, .ops = .pseudo_dbg_epilogue_begin_line_column, .data = .{ .line_column = .{ .line = s.line.line, .column = s.line.column } } });
                s.loc = 0;
                if (s.bare) return s.end(&m);
                const n: i32 = @popCount(s.frame.saved_gp);
                if (s.saves) |*x| {
                    if (x.n == x.exits.len) return error.NoSpace;
                    x.exits[x.n] = try cg.asmVectorPlaceholders();
                    x.n += 1;
                }
                if (s.frame.realign != 0 or s.frame.size != 0 or s.saves != null) {
                    if (n == 0) try cg.asmRegisterRegister(.{ ._, .mov }, .rsp, .rbp) else try cg.asmRegisterMemory(.{ ._, .lea }, .rsp, .{ .base = .{ .reg = .rbp }, .mod = .{ .rm = .{ .size = .qword, .disp = -8 * n } } });
                }
                var k: u8 = 16;
                while (k > 0) {
                    k -= 1;
                    if ((s.frame.saved_gp >> @intCast(k)) & 1 != 0) try cg.asmRegister(.{ ._, .pop }, r(k, .i64));
                }
                try cg.asmRegister(.{ ._, .pop }, .rbp);
                try cg.asmPseudoRegisterImmediate(.pseudo_cfi_def_cfa_ri_s, .rsp, .s(8));
                try s.end(&m);
                // Code of other blocks may follow: the frame is there again.
                try cg.asmPseudoRegisterImmediate(.pseudo_cfi_def_cfa_ri_s, .rbp, .s(16));
            },
            .ud2 => try cg.asmOpOnly(.{ ._2, .ud }),
            .endbr => try cg.asmOpOnly(.{ ._64, .endbr }),
            // Only C has these.
            .bytes => return error.Unsupported,
            .fmov => try cg.asmRegisterRegister(if (s.avx) .{ .v_ps, .mova } else .{ ._ps, .mova }, r(m.d, ty), r(m.b.reg, ty)),
            .fload => try cg.asmRegisterMemory(if (ty.isVec()) (if (s.avx) .{ .v_ps, .movu } else .{ ._ps, .movu }) else s.fl(.mov, ty), r(m.d, ty), mem(m.b.mem, ty)),
            .fstore => try cg.asmMemoryRegister(if (ty.isVec()) (if (s.avx) .{ .v_ps, .movu } else .{ ._ps, .movu }) else s.fl(.mov, ty), mem(m.b.mem, ty), r(m.a, ty)),
            .gp_to_sse => try cg.asmRegisterRegister(if (ty == .i64) (if (s.avx) .{ .v_q, .mov } else .{ ._q, .mov }) else if (s.avx) .{ .v_d, .mov } else .{ ._d, .mov }, r(m.d, .v4f32), r(m.b.reg, if (ty == .i64) .i64 else .i32)),
            .sse_to_gp => {
                const wide = ty.size() == 8;
                try cg.asmRegisterRegister(if (wide) (if (s.avx) .{ .v_q, .mov } else .{ ._q, .mov }) else if (s.avx) .{ .v_d, .mov } else .{ ._d, .mov }, r(m.d, if (wide) .i64 else .i32), r(m.a, .v4f32));
            },
            .fadd => try s.three(s.fl(.add, ty), &m),
            .fsub => try s.three(s.fl(.sub, ty), &m),
            .fmul => try s.three(s.fl(.mul, ty), &m),
            .fdiv => try s.three(s.fl(.div, ty), &m),
            .fmin => try s.three(s.fl(.min, ty), &m),
            .fmax => try s.three(s.fl(.max, ty), &m),
            .fand, .fxor => {
                var x = m;
                x.ty = .v4f32;
                try s.three(if (m.op == .fand) s.fl(.@"and", .v4f32) else s.fl(.xor, .v4f32), &x);
            },
            .fsqrt => if (s.avx and !ty.isVec())
                try cg.asmRegisterRegisterRegister(s.fl(.sqrt, ty), r(m.d, ty), r(m.b.reg, ty), r(m.b.reg, ty))
            else
                try cg.asmRegisterRegister(s.fl(.sqrt, ty), r(m.d, ty), r(m.b.reg, ty)),
            .fround => if (s.avx and !ty.isVec())
                try cg.asmRegisterRegisterRegisterImmediate(s.fl(.round, ty), r(m.d, ty), r(m.b.reg, ty), r(m.b.reg, ty), .u(@intCast(m.imm)))
            else
                try cg.asmRegisterRegisterImmediate(s.fl(.round, ty), r(m.d, ty), r(m.b.reg, ty), .u(@intCast(m.imm))),
            .fma213 => try cg.asmRegisterRegisterRegister(switch (m.imm) {
                0 => s.fl(.fmadd213, ty),
                1 => s.fl(.fnmadd213, ty),
                2 => s.fl(.fmsub213, ty),
                3 => s.fl(.fnmsub213, ty),
                else => return error.Unsupported,
            }, r(m.d, ty), r(m.a, ty), r(m.b.reg, ty)),
            .fcmp => try s.rx(s.fl(.ucomi, ty), r(m.a, ty), m.b, ty),
            .cvt_int_float => {
                const x = r(m.b.reg, m.from);
                if (s.avx) try cg.asmRegisterRegisterRegister(s.fl(.cvtsi2, ty), r(m.d, ty), r(m.d, ty), x) else try cg.asmRegisterRegister(s.fl(.cvtsi2, ty), r(m.d, ty), x);
            },
            .cvt_float_int => try cg.asmRegisterRegister(if (m.from == .f32)
                (if (s.avx) .{ .v_, .cvttss2si } else .{ ._, .cvttss2si })
            else if (s.avx) .{ .v_, .cvttsd2si } else .{ ._, .cvttsd2si }, r(m.d, ty), r(m.b.reg, m.from)),
            .cvt_float => {
                const x = r(m.b.reg, if (m.from == .i16) .f32 else m.from);
                // An f16 is an `.i16`, here at the lower end of a vector register.
                if (m.from == .i16) return cg.asmRegisterRegister(.{ .v_ps, .cvtph2 }, r(m.d, .f32), x);
                // Rounded as the processor is set.
                if (ty == .i16) return cg.asmRegisterRegisterImmediate(.{ .v_, .cvtps2ph }, r(m.d, .f32), x, .u(0b100));
                const tag = if (ty == .f64) s.fl(.cvtss2, .f64) else s.fl(.cvtsd2, .f32);
                if (s.avx) try cg.asmRegisterRegisterRegister(tag, r(m.d, ty), x, x) else try cg.asmRegisterRegister(tag, r(m.d, ty), x);
            },
            .vadd => try s.three(s.ints(.add, ty), &m),
            .vsub => try s.three(s.ints(.sub, ty), &m),
            .vmul => try s.three(s.ints(.mull, ty), &m),
            .vpairs => try s.three(s.ints(.maddw, ty), &m),
            .vand => try s.three(if (s.avx) .{ .vp_, .@"and" } else .{ .p_, .@"and" }, &m),
            .vor => try s.three(if (s.avx) .{ .vp_, .@"or" } else .{ .p_, .@"or" }, &m),
            .vxor => try s.three(if (s.avx) .{ .vp_, .xor } else .{ .p_, .xor }, &m),
            .vmins => try s.three(s.ints(.mins, ty), &m),
            .vmaxs => try s.three(s.ints(.maxs, ty), &m),
            .vminu => try s.three(s.ints(.minu, ty), &m),
            .vmaxu => try s.three(s.ints(.maxu, ty), &m),
            .vcmpeq => try s.three(s.ints(.cmpeq, ty), &m),
            .vcmpgt => try s.three(s.ints(.cmpgt, ty), &m),
            .lengthen => {
                const d = r(m.d, ty);
                const x = r(m.b.reg, .v4i32);
                const tag: Tag = switch (m.from) {
                    .i8 => if (m.imm != 0) s.ints(.movsxb, ty) else s.ints(.movzxb, ty),
                    .i16 => if (m.imm != 0) s.ints(.movsxw, ty) else s.ints(.movzxw, ty),
                    .i32 => if (m.imm != 0) s.ints(.movsxd, ty) else s.ints(.movzxd, ty),
                    else => return error.Unsupported,
                };
                try cg.asmRegisterRegister(tag, d, x);
            },
            .unpack => try s.three(if (s.avx) return error.Unsupported else switch (ty.elem()) {
                .i8 => .{ .p_, .unpcklbw },
                .i16 => .{ .p_, .unpcklwd },
                else => .{ .p_, .unpckldq },
            }, &m),
            .vandn => try s.three(if (s.avx) .{ .vp_, .andn } else .{ .p_, .andn }, &m),
            .vcmp => {
                const by: bits.Immediate = .u(@intCast(m.imm));
                if (s.avx)
                    try cg.asmRegisterRegisterRegisterImmediate(s.fl(.cmp, ty), r(m.d, ty), r(m.a, ty), r(m.b.reg, ty), by)
                else
                    try cg.asmRegisterRegisterImmediate(s.fl(.cmp, ty), r(m.d, ty), r(m.b.reg, ty), by);
            },
            .vbits => {
                const d = r(m.d, .i32);
                const a = r(m.a, m.from);
                switch (m.from.elem()) {
                    .i8 => try cg.asmRegisterRegister(if (s.avx) .{ .vp_b, .movmsk } else .{ .p_b, .movmsk }, d, a),
                    .i32, .f32 => try cg.asmRegisterRegister(if (s.avx) .{ .v_ps, .movmsk } else .{ ._ps, .movmsk }, d, a),
                    .i64, .f64 => try cg.asmRegisterRegister(if (s.avx) .{ .v_pd, .movmsk } else .{ ._pd, .movmsk }, d, a),
                    else => return error.Unsupported,
                }
            },
            .vpack => try s.three(if (s.avx) .{ .vp_b, .ackssw } else .{ .p_b, .ackssw }, &m),
            .vblend => try cg.asmRegisterRegisterRegisterRegister(.{ .vp_b, .blendv }, r(m.d, ty), r(m.a, ty), r(m.b.reg, ty), r(@intCast(m.imm), ty)),
            .splat => {
                const x = r(m.b.reg, .v4f32);
                const d = r(m.d, ty);
                switch (ty) {
                    .v8f32 => try cg.asmRegisterRegister(.{ .v_ss, .broadcast }, d, x),
                    .v4f64 => try cg.asmRegisterRegister(.{ .v_sd, .broadcast }, d, x),
                    .v8i32 => try cg.asmRegisterRegister(.{ .vp_d, .broadcast }, d, x),
                    .v4i64 => try cg.asmRegisterRegister(.{ .vp_q, .broadcast }, d, x),
                    .v16i8, .v32i8 => try cg.asmRegisterRegister(.{ .vp_b, .broadcast }, d, x),
                    .v8i16, .v16i16 => try cg.asmRegisterRegister(.{ .vp_w, .broadcast }, d, x),
                    .v4f32, .v4i32 => try cg.asmRegisterRegisterImmediate(if (s.avx) .{ .vp_d, .shuf } else .{ .p_d, .shuf }, d, x, .u(0)),
                    .v2f64, .v2i64 => try cg.asmRegisterRegisterImmediate(if (s.avx) .{ .vp_d, .shuf } else .{ .p_d, .shuf }, d, x, .u(0x44)),
                    else => return error.Unsupported,
                }
            },
            .extract_half => try cg.asmRegisterRegisterImmediate(.{ .v_f128, .extract }, r(m.d, .v4f32), r(m.a, .v8f32), .u(1)),
            .shuffle => try cg.asmRegisterRegisterImmediate(if (s.avx) .{ .vp_d, .shuf } else .{ .p_d, .shuf }, r(m.d, .v4f32), r(m.b.reg, .v4f32), .u(@intCast(m.imm))),
            .zero => if (s.avx)
                try cg.asmRegisterRegisterRegister(.{ .v_ps, .xor }, r(m.d, .v4f32), r(m.d, .v4f32), r(m.d, .v4f32))
            else
                try cg.asmRegisterRegister(.{ ._ps, .xor }, r(m.d, .v4f32), r(m.d, .v4f32)),
            .vshl, .vshr, .vsar => {
                if (ty.elem() == .i8 or (m.op == .vsar and ty.elem() == .i64)) return error.Unsupported;
                const tag = switch (m.op) {
                    .vshl => s.ints(.sll, ty),
                    .vshr => s.ints(.srl, ty),
                    else => s.ints(.sra, ty),
                };
                const by: bits.Immediate = .u(@intCast(m.b.imm));
                if (s.avx) try cg.asmRegisterRegisterImmediate(tag, r(m.d, ty), r(m.a, ty), by) else try cg.asmRegisterImmediate(tag, r(m.d, ty), by);
            },
        }
    }
};
