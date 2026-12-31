//! BPF: the code of zpm's optimizer (`sig_opt`) becomes `Mir`. The translation to the optimizer's
//! form is ../opt.sig.

const std = @import("std");
const opt = @import("sig_opt");
const front = @import("../opt.sig");
const debug_vars = @import("../debug_vars.sig");
const Air = @import("../../Air.sig");
const Zcu = @import("../../Zcu.sig");
const InternPool = @import("../../InternPool.sig");
const Module = @import("../../Module.sig");
const Type = @import("../../Type.sig");
const Mir = @import("Mir.sig");

const ir = opt.ir;
const bpf = opt.bpf;
const none = ir.none;
const no = front.no;
const Error = front.Error;

fn context(pt: Zcu.PerThread, mod: *const Module, func_ty: InternPool.Index, air: Air, liveness: Air.Liveness) front.Ctx {
    return .{
        .gpa = pt.zcu.gpa,
        .pt = pt,
        .air = air,
        .liveness = liveness,
        .mod = mod,
        .target = &mod.resolved_target.result,
        .fn_type = .fromInterned(func_ty),
        // Not in one or two instructions, but there is nobody else to do it.
        .can = .{ .vec = false, .round = true, .fma = true, .clz = true, .ctz = true, .popcnt = true },
        .arch = .{ .bpf = .{} },
    };
}

/// The function's code, or null when there is none; `reason` then says why.
pub fn generate(pt: Zcu.PerThread, func_index: InternPool.Index, air: *const Air, liveness: Air.Liveness) std.mem.Allocator.Error!?Mir {
    const zcu = pt.zcu;
    const func = zcu.funcInfo(func_index);
    const mod = zcu.navFileScope(func.owner_nav).mod.?;
    if (@import("../code_model.sig").refusal(&mod.resolved_target.result, mod.code_model, zcu.comp.config.pic)) |what| {
        front.why = what;
        return null;
    }
    var cx = context(pt, mod, func.ty, air.*, liveness);
    var out: ?Mir = null;
    if (try front.driveVars(&cx, &func, Job{ .cx = &cx, .func = &func, .out = &out, .inlined = zcu.inliner != null })) return out.?;
    // What was copied into it may have been too much for one frame.
    if (zcu.inliner != null and
        try front.drive(&cx, &func, Job{ .cx = &cx, .func = &func, .out = &out, .inlined = false })) return out.?;
    return null;
}

pub fn reason() []const u8 {
    return front.why;
}

/// For `front.Inliner`: a function that is not being generated yet.
pub fn summarize(pt: Zcu.PerThread, func_index: InternPool.Index, air: Air, liveness: Air.Liveness, job: front.Inliner.Kept.Job) Error!void {
    const zcu = pt.zcu;
    const func = zcu.funcInfo(func_index);
    const mod = zcu.navFileScope(func.owner_nav).mod.?;
    const cx = context(pt, mod, func.ty, air, liveness);
    return job.run(&cx);
}

/// r1 to r5 for the first five words, then 8 bytes each at the lower end of the callee's frame.
/// Results in r0, and r1 for the second word.
pub const Abi = struct {
    const registers = 5;

    pub fn convention(_: Abi, b: *front.Build, info: InternPool.Key.FuncType, out: *front.Conv) Error!void {
        const zcu = b.cg.pt.zcu;
        if (info.is_var_args) return no("variable arguments");
        const extend = info.cc != .auto;
        var next: u32 = 0;
        const ret: Type = .fromInterned(info.return_type);
        if (ret.hasRuntimeBits(zcu)) {
            if (words(b, ret)) |fl| {
                var r: front.Passed = .{ .extend = extend };
                for (fl.off[0..fl.n], fl.ty[0..fl.n], 0..) |o, t, i| try r.pieces.add(ir.Loc.gp(@intCast(i)), o, piece(t));
                out.ret = .{ .value = r };
            } else out.ret = .{ .memory = .{ .in = place(&next) } };
        }
        for (info.param_types.get(&zcu.intern_pool), out.args[0..info.param_types.len]) |t, *o| {
            const ty: Type = .fromInterned(t);
            if (!ty.hasRuntimeBits(zcu)) continue;
            var r: front.Passed = .{ .extend = extend };
            if (words(b, ty)) |fl| {
                for (fl.off[0..fl.n], fl.ty[0..fl.n]) |off, x| try r.pieces.add(place(&next), off, piece(x));
            } else {
                r.by_ref = true;
                try r.pieces.add(place(&next), 0, .i64);
            }
            o.* = r;
        }
        out.stack = 8 * (next -| registers);
        out.stack_align = 8;
    }
    /// The parts of a value that goes in one or two registers, one part in each.
    fn words(b: *front.Build, ty: Type) ?front.Flat {
        const fl = b.flat(ty) orelse return null;
        return if (fl.n <= 2) fl else null;
    }
    /// There are only whole registers, but a floating-point value keeps its type until the
    /// functions that calculate with it are known.
    fn piece(t: ir.Ty) ir.Ty {
        return if (t.isSse()) t else .i64;
    }
    fn place(next: *u32) u32 {
        const k = next.*;
        next.* += 1;
        return if (k < registers) ir.Loc.gp(k + 1) else ir.Loc.stack(8 * (k - registers));
    }
};

pub fn library(locs: []u32) front.Library {
    for (locs, 0..) |*l, i| l.* = ir.Loc.gp(@intCast(i + 1));
    return .{ .cc = .bpf_std, .second = 1, .stack = 0 };
}

pub fn clobbers() front.Clobbers {
    return .{ .gp = bpf.clobbers, .sse = 0 };
}

/// An `extern fn` without a library is one of the system's functions.
fn isSystem(ip: *const InternPool, nav: InternPool.Nav.Index) bool {
    const e = ip.getNav(nav).getExtern(ip) orelse return false;
    return e.lib_name == .none;
}

/// Before a call by name: if it is one of the system's functions, whether it can be called this
/// way, and its arguments as LLVM's way of generating code gives them (`castToSyscallReg`).
/// Solana's own headers have no signed argument under 64 bits, and nothing written about them.
pub fn system(b: *front.Build, nav: InternPool.Nav.Index, info: InternPool.Key.FuncType, cv: *const front.Conv, vals: []ir.V) Error!void {
    const zcu = b.cg.pt.zcu;
    if (!isSystem(&zcu.intern_pool, nav)) return;
    if (cv.ret == .memory or cv.ret.value.pieces.n > 1) return no("a Solana syscall with a large result");
    for (cv.args) |a| if (a) |x| if (x.by_ref) return no("a Solana syscall with an argument that is not in a register");
    if (cv.stack != 0) return no("a Solana syscall with more than 5 arguments");
    var at: usize = 0;
    for (info.param_types.get(&zcu.intern_pool), cv.args[0..info.param_types.len]) |t, a| {
        const x = a orelse continue;
        const n = b.num(.fromInterned(t));
        // They are filled up with their sign; there it is zeros.
        if (x.pieces.n == 1 and n.signed and n.bits < 64)
            vals[at] = try b.imm(.@"and", .i64, vals[at], (@as(i64, 1) << @intCast(n.bits)) - 1);
        at += x.pieces.n;
    }
}

const Libs = struct {
    b: *front.Build,
    pub fn symbol(x: Libs, l: opt.softfloat.Lib) Error!u32 {
        return x.b.number(.{ .name = l.name() });
    }
};

const Job = struct {
    cx: *const front.Ctx,
    func: *const InternPool.Key.Func,
    out: *?Mir,
    inlined: bool,

    pub fn attempt(j: Job, mem: []align(16) u8, insts: u32) Error!void {
        const cx = j.cx;
        const zcu = cx.pt.zcu;
        const gpa = cx.gpa;
        var s: ir.Scratch = .{ .mem = mem };
        var f: ir.Func = undefined;
        var b = try front.start(cx, &s, &f, insts);
        if (j.inlined) if (zcu.inliner) |*in| try in.run(&b, j.func.owner_nav, &s);
        front.why = "BPF";
        // Divisions cost what everything costs.
        f.cheap_div = true;
        try opt.optimize(&f, &s, .{});
        try opt.softfloat.run(&f, .{
            .args = .{ ir.Loc.gp(1), ir.Loc.gp(2), ir.Loc.gp(3) },
            .ret = ir.Loc.gp(0),
            .gp_clobber = bpf.clobbers,
        }, Libs{ .b = &b });
        // Its instructions and the constants and copies between them.
        const room = @as(usize, insts) * 4 + 1000;
        const words = try gpa.alloc(u64, room);
        defer gpa.free(words);
        const jumps = try gpa.alloc(bpf.Words.Jump, room);
        defer gpa.free(jumps);
        const refs = try gpa.alloc(bpf.Words.Ref, room);
        defer gpa.free(refs);
        // Blocks may be added on the way: labels last.
        const labels = try gpa.alloc(u32, @as(usize, f.nb) * 3 + 1000);
        defer gpa.free(labels);
        @memset(labels, none);
        const lines = try gpa.alloc(bpf.Words.Line, if (cx.mod.strip) 0 else room);
        defer gpa.free(lines);
        var sink: bpf.Words = .{ .w = words, .labels = labels, .jumps = jumps, .refs = refs, .lines = lines };
        var conf: bpf.Config = .solana;
        conf.why = &front.why;
        try bpf.generate(&f, &s, conf, &sink);
        front.why = "a far jump";
        try sink.finish();
        var vars = try debug_vars.collect(cx.gpa, &f, b.vars[0..b.nvar]);
        errdefer vars.deinit(cx.gpa);
        j.out.* = try finish(cx, f.places, &sink, b.syms[0..b.nsym]);
        j.out.*.?.vars = vars;
    }
};

fn finish(cx: *const front.Ctx, places: []const ir.Place, p: *bpf.Words, syms: []const front.Sym) Error!Mir {
    const gpa = cx.gpa;
    const ip = &cx.pt.zcu.intern_pool;
    var relocs: std.ArrayList(Mir.Reloc) = .empty;
    defer {
        for (relocs.items) |r| if (r.target == .name) gpa.free(r.target.name);
        relocs.deinit(gpa);
    }
    for (p.refs[0..p.nr]) |r| {
        const sym = syms[r.m.aux];
        const called = r.m.op == .call;
        if (sym == .nav and isSystem(ip, sym.nav)) {
            if (!called) return no("the address of a Solana syscall");
            const name = ip.getNav(sym.nav).getExtern(ip).?.name.toSlice(ip);
            p.w[r.at] = try bpf.as.encode(.{ .op = .syscall, .imm = bpf.as.syscallNumber(name) });
            continue;
        }
        try relocs.ensureUnusedCapacity(gpa, 1);
        relocs.appendAssumeCapacity(.{
            .at = r.at,
            .kind = if (called) .call else .lddw,
            .addend = if (called) 0 else r.m.imm,
            .target = switch (sym) {
                .nav => |x| .{ .nav = x },
                .uav => |x| if (called) return no("call of data") else .{ .uav = x },
                .lazy => |x| if (called) return no("call of data") else .{ .lazy = .{ .kind = .const_data, .ty = x } },
                .name => |x| .{ .name = try gpa.dupeSentinel(u8, x, 0) },
                .lazy_code => return no("tag name"),
                .tls => return no("thread-local variable"),
                .breakpoint => return no("a breakpoint"),
                .assembly => return no("inline assembly"),
                .cas16 => return no("an atomic operation on 128 bits"),
                .count => return no("counting for a fuzzer"),
                .guard => return no("a guard value"),
                .pause, .prefetch => return no("inline assembly"),
            },
        });
    }
    // Every function has to end with an `exit` or a jump, even where nothing comes back from its
    // last call. (The second word of a lddw is no instruction either.)
    const last: u8 = if (p.n == 0) 0 else @truncate(p.w[p.n - 1]);
    const ends = last == 0x95 or last == 0x05;
    const code = try gpa.alloc(u64, p.n + @intFromBool(!ends));
    errdefer gpa.free(code);
    @memcpy(code[0..p.n], p.w[0..p.n]);
    if (!ends) code[p.n] = 0x95;
    const lines = try gpa.alloc(Mir.Line, p.nl);
    errdefer gpa.free(lines);
    for (lines, p.lines[0..p.nl]) |*to, x| {
        const place = places[x.loc - 1];
        to.* = .{ .at = x.at, .line = place.line, .column = place.column };
    }
    return .{ .code = code, .relocs = try relocs.toOwnedSlice(gpa), .lines = lines };
}
