//! Release code through the optimizer (`sig_opt`, @zpm/opt): a function's AIR becomes the
//! optimizer's form, and the machine instructions that come back become `Mir`, so linking,
//! relocations and line numbers work as they always did.
//!
//! What this file does not know yet it refuses (`error.Unsupported`), and the function takes
//! the way through CodeGen.sig. Nothing of a refused attempt remains.

const std = @import("std");
const assert = std.safety.assert;
const opt = @import("sig_opt");
const codegen = @import("../../codegen.sig");
const Air = @import("../../Air.sig");
const Zcu = @import("../../Zcu.sig");
const Module = @import("../../Module.sig");
const InternPool = @import("../../InternPool.sig");
const Type = @import("../../Type.sig");
const Value = @import("../../Value.sig");
const CodeGen = @import("CodeGen.sig");
const Mir = @import("Mir.sig");
const Lower = @import("Lower.sig");
const abi = @import("abi.sig");
const bits = @import("bits.sig");
const Register = bits.Register;
const log = std.log.scoped(.opt);

const ir = opt.ir;
const emit = opt.emit;
const Ty = ir.Ty;
const V = ir.V;
const B = ir.B;
const none = ir.none;

const Error = ir.Error || std.mem.Allocator.Error;

/// Whether `cg`'s function has been generated.
pub fn generate(cg: *CodeGen, func: *const InternPool.Key.Func, call_info: *const CodeGen.CallMCValues) std.mem.Allocator.Error!bool {
    const zcu = cg.pt.zcu;
    const comp = zcu.comp;
    if (cg.mod.optimize_mode == .debug) return false;
    if (comp.config.any_error_tracing or cg.mod.patchable_function_entry != 0 or cg.mod.fuzz) return false;
    if (cg.target.cpu.arch != .x86_64 or cg.mod.valgrind) return false;
    if (comp.environ_map.get("SIG_OPTIMIZER")) |x| if (!wanted(x, cg, func)) return false;
    const n = cg.air.instructions.len;
    if (n > 40_000) return false;

    const names = zcu.intern_pool.getNav(func.owner_nav).fqn.toSlice(&zcu.intern_pool);
    var insts: u32 = @intCast(n * 6 + 1000);
    if (zcu.inliner != null) insts += Inliner.max_growth;
    for (0..3) |_| {
        const size = @as(usize, insts) * 260 + (1 << 16);
        const mem = try cg.gpa.alignedAlloc(u8, .@"16", size);
        defer cg.gpa.free(mem);
        const before = cg.mir_instructions.len;
        const extra = cg.mir_extra.items.len;
        const strings = cg.mir_string_bytes.items.len;
        attempt(cg, func, call_info, mem, insts) catch |e| {
            cg.mir_instructions.shrinkRetainingCapacity(before);
            cg.mir_extra.shrinkRetainingCapacity(extra);
            cg.mir_string_bytes.shrinkRetainingCapacity(strings);
            cg.mir_strings.clearRetainingCapacity();
            switch (e) {
                error.OutOfMemory => |x| return x,
                error.NoSpace => {
                    insts *= 4;
                    continue;
                },
                error.Unsupported => {
                    log.debug("not optimized: {s} ({s})", .{ names, why });
                    return false;
                },
            }
        };
        log.debug("optimized: {s}", .{names});
        return true;
    }
    log.debug("not optimized: {s} (too large)", .{names});
    return false;
}

/// SIG_OPTIMIZER: `off`, or `a-b`: only functions whose name hashes into that range of 0-999.
fn wanted(x: []const u8, cg: *const CodeGen, func: *const InternPool.Key.Func) bool {
    if (std.mem.eql(u8, x, "off")) return false;
    const ip = &cg.pt.zcu.intern_pool;
    const h = std.hash.Wyhash.hash(0, ip.getNav(func.owner_nav).fqn.toSlice(ip)) % 1000;
    const dash = std.mem.indexOfScalar(u8, x, '-') orelse return true;
    const lo = std.fmt.parseInt(u64, x[0..dash], 10) catch return true;
    const hi = std.fmt.parseInt(u64, x[dash + 1 ..], 10) catch return true;
    return h >= lo and h <= hi;
}

threadlocal var why: []const u8 = "";
fn no(reason: []const u8) error{Unsupported} {
    why = reason;
    return error.Unsupported;
}

/// The function as the optimizer sees it first, with memory for its passes left in `s`.
fn start(cg: *CodeGen, call_info: *const CodeGen.CallMCValues, s: *ir.Scratch, f: *ir.Func, insts: u32) Error!Build {
    const cc = cg.fn_type.fnCallingConvention(cg.pt.zcu);
    switch (cc) {
        .auto, .x86_64_sysv, .x86_64_win => {},
        else => return no("calling convention"),
    }
    if (cg.pt.zcu.typeToFunc(cg.fn_type).?.is_var_args) return no("variable arguments");
    const airs = cg.air.instructions.len;
    f.* = try .init(s, .{ .insts = insts, .blocks = insts / 4, .extra = insts, .slots = insts / 4 });
    var b: Build = .{
        .cg = cg,
        .f = f,
        .val = try s.fill(u32, airs, none),
        .target = try s.fill(Build.Target, airs, .{ .block = none, .slot = none }),
        .leaves = try s.take(V, insts),
        .syms = try s.take(Sym, airs + 1024),
        .switches = try s.take(Build.Case, insts / 8),
        .args = call_info.args,
        .ret = &call_info.return_value,
        .cc = cc,
        .call_align = 8,
    };
    why = "?";
    try b.run();
    return b;
}

fn attempt(cg: *CodeGen, func: *const InternPool.Key.Func, call_info: *const CodeGen.CallMCValues, mem: []align(16) u8, insts: u32) Error!void {
    var s: ir.Scratch = .{ .mem = mem };
    var f: ir.Func = undefined;
    var b = try start(cg, call_info, &s, &f, insts);
    const cc = b.cc;
    if (cg.pt.zcu.inliner) |*in| try in.run(&b, func.owner_nav, &s);
    try opt.optimize(&f, &s, .{
        .bytes = if (cg.mod.optimize_mode == .small) 0 else if (cg.hasFeature(.avx2)) 32 else 16,
        .mul32 = cg.hasFeature(.sse4_1),
        .small = cg.hasFeature(.avx2),
    });
    var saved: u32 = 0;
    for (abi.getCalleePreservedRegs(cc)) |r| if (r.isClass(.general_purpose) and r.enc() != opt.regalloc.rbp) {
        saved |= @as(u32, 1) << @intCast(r.enc());
    };
    var saved_sse: u32 = 0;
    for (abi.getCalleePreservedRegs(cc)) |r| if (r.isClass(.sse)) {
        saved_sse |= @as(u32, 1) << @intCast(r.enc());
    };
    const avx = cg.hasFeature(.avx);
    const conf: emit.Config = .{
        .regs = .{ .saved_gp = saved, .saved_sse = saved_sse, .bmi2 = cg.hasFeature(.bmi2), .avx = avx },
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
        .call_align = b.call_align,
    };
    why = "selection";
    try opt.select.run(&f, &s, conf.feat);
    why = "registers";
    const r = try opt.regalloc.run(&f, &s, conf.regs);
    if (r.used_sse & saved_sse != 0) return no("vector registers to save");
    why = "emission";
    var sink: Sink = .{
        .cg = cg,
        .syms = b.syms[0..b.nsym],
        .labels = try s.fill(u32, f.nb, none),
        .fix = try s.take(Sink.Fix, 2 * @as(usize, f.nb) + 8),
        .avx = avx,
        .avx2 = cg.hasFeature(.avx2),
        .line = .{ .line = func.rbrace_line, .column = func.rbrace_column },
    };
    _ = try emit.run(&f, &s, conf, &r, &sink);
    try sink.patch();
}

/// Small functions, kept to be copied into their callers. The compiler collects every function
/// first (`defer_`), then looks at all of them (`summarize`, on many threads) and only then
/// generates code: what is inlined does not depend on which thread was faster.
pub const Inliner = struct {
    waiting: std.ArrayList(Waiting) = .empty,
    bodies: std.AutoHashMapUnmanaged(InternPool.Nav.Index, *const Kept) = .empty,
    lock: std.Io.Mutex = .init,

    pub const Waiting = struct { func: InternPool.Index, air: Air };
    const Kept = struct {
        body: opt.inliner.Body,
        syms: []const Sym,
        /// Instructions left after optimization.
        cost: u32,
        call_align: u32,
        mod: *const Module,
    };
    /// Instructions one function may gain.
    const max_growth = 6000;

    pub fn deinit(in: *Inliner, gpa: std.mem.Allocator) void {
        for (in.waiting.items) |*w| w.air.deinit(gpa);
        in.waiting.deinit(gpa);
        var it = in.bodies.valueIterator();
        while (it.next()) |k| {
            gpa.free(k.*.body.insts);
            gpa.free(k.*.body.blocks);
            gpa.free(k.*.body.extra);
            gpa.free(k.*.body.slots);
            gpa.free(k.*.syms);
            gpa.destroy(k.*);
        }
        in.bodies.deinit(gpa);
    }

    /// Keeps the function when it is one that callers may want. Runs on any thread.
    pub fn summarize(in: *Inliner, pt: Zcu.PerThread, func_index: InternPool.Index, whole: *const Air) std.mem.Allocator.Error!void {
        const zcu = pt.zcu;
        const gpa = zcu.gpa;
        const ip = &zcu.intern_pool;
        const func = zcu.funcInfo(func_index);
        const mod = zcu.navFileScope(func.owner_nav).mod.?;
        if (whole.instructions.len > 600 or !usable(mod)) return;
        const fn_type: Type = .fromInterned(func.ty);
        const info = zcu.typeToFunc(fn_type).?;
        if (info.is_noinline or info.cc != .auto or Type.fromInterned(info.return_type).isNoReturn(zcu)) return;
        // Legalizing changes the instructions, and code generation will do it again.
        var air: Air = .{ .instructions = (try whole.instructions.toMultiArrayList().clone(gpa)).slice(), .extra = try whole.extra.clone(gpa) };
        defer air.deinit(gpa);
        if (codegen.legalizeFeatures(pt, func.owner_nav)) |features| try air.legalize(pt, features);
        var liveness: Air.Liveness = try .analyze(zcu, air, ip);
        defer liveness.deinit(gpa);
        var cg: CodeGen = .{
            .gpa = gpa,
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
            .fn_type = fn_type,
        };
        var ci = cg.resolveCallingConventionValues(info, &.{}, .args_frame) catch |e| switch (e) {
            error.OutOfMemory => |x| return x,
            else => return,
        };
        defer ci.deinit(&cg);
        const insts: u32 = @intCast(air.instructions.len * 6 + 1000);
        const mem = try gpa.alignedAlloc(u8, .@"16", @as(usize, insts) * 260 + (1 << 16));
        defer gpa.free(mem);
        in.keep(&cg, &ci, func.owner_nav, mem, insts) catch |e| switch (e) {
            error.OutOfMemory => |x| return x,
            error.NoSpace, error.Unsupported => {},
        };
    }
    fn keep(in: *Inliner, cg: *CodeGen, ci: *const CodeGen.CallMCValues, nav: InternPool.Nav.Index, mem: []align(16) u8, insts: u32) Error!void {
        const gpa = cg.gpa;
        var s: ir.Scratch = .{ .mem = mem };
        var f: ir.Func = undefined;
        const b = try start(cg, ci, &s, &f, insts);
        if (f.n > 1200) return;
        const k = try gpa.create(Kept);
        errdefer gpa.destroy(k);
        const i = try gpa.dupe(ir.Inst, f.insts[0..f.n]);
        errdefer gpa.free(i);
        const bl = try gpa.dupe(ir.Block, f.blocks[0..f.nb]);
        errdefer gpa.free(bl);
        const x = try gpa.dupe(u32, f.extra[0..f.ne]);
        errdefer gpa.free(x);
        const sl = try gpa.dupe(ir.Slot, f.slots[0..f.ns]);
        errdefer gpa.free(sl);
        const sy = try gpa.dupe(Sym, b.syms[0..b.nsym]);
        errdefer gpa.free(sy);
        try opt.optimize(&f, &s, .{});
        var cost: u32 = 0;
        for (f.rpo[0..f.nr]) |bb| {
            var v = f.blocks[bb].first;
            while (v != none) : (v = f.insts[v].next) switch (f.insts[v].op) {
                .param, .slot, .iconst, .copy, .phi, .br, .ret, .callres => {},
                .call => cost += 3 + f.call(v).nargs,
                else => cost += 1,
            };
        }
        if (cost > 120) return no("large");
        k.* = .{ .body = .{ .insts = i, .blocks = bl, .extra = x, .slots = sl }, .syms = sy, .cost = cost, .call_align = b.call_align, .mod = cg.mod };
        const io = cg.pt.zcu.comp.io;
        in.lock.lockUncancelable(io);
        defer in.lock.unlock(io);
        try in.bodies.putNoClobber(gpa, nav, k);
    }

    const Call = struct { v: V, depth: u8, again: u8 };

    fn run(in: *const Inliner, b: *Build, self: InternPool.Nav.Index, s: *ir.Scratch) Error!void {
        if (!b.f.has_call) return;
        const f = b.f;
        const mark = s.pos;
        defer s.pos = mark;
        // Places the front end says are rare.
        const rare = try s.fill(bool, f.blocks.len, false);
        for (f.blocks[0..f.nb]) |*x| {
            if (x.hint == 1) rare[x.succ[0]] = true;
            if (x.hint == 2 and x.succ[1] != none) rare[x.succ[1]] = true;
        }
        const list = try s.take(Call, 1024);
        const symbols = try s.take(u32, 2048);
        var n: usize = 0;
        for (0..f.n) |v| if (f.insts[v].op == .call and n < list.len) {
            list[n] = .{ .v = @intCast(v), .depth = 0, .again = 0 };
            n += 1;
        };
        const small = b.cg.mod.optimize_mode == .small;
        const limit = f.n + max_growth - 200;
        var at: usize = 0;
        while (at < n) : (at += 1) {
            const c = list[at];
            const i = &f.insts[c.v];
            if (i.aux == none or b.syms[i.aux] != .nav) continue;
            const nav = b.syms[i.aux].nav;
            const k = in.bodies.get(nav) orelse continue;
            if (k.mod != b.cg.mod and !alike(k.mod, b.cg.mod)) continue;
            var most: u32 = if (small) 8 else if (rare[i.block]) 6 else 45;
            if (!small and !rare[i.block]) {
                // Known arguments make the copy smaller than the original.
                const ar = f.args(c.v);
                var j: usize = 0;
                while (j < ar.len) : (j += 2) switch (f.insts[ar[j]].op) {
                    .iconst => most += 6,
                    .sym => most += 10,
                    .slot => most += 6,
                    else => {},
                };
                most = @min(most, 110);
            }
            const again = c.again + @intFromBool(nav == self);
            if (again > 2 or c.depth > 8) continue;
            if (nav == self and k.cost > 25) continue;
            if (k.cost > most or f.n + k.body.insts.len > limit or k.syms.len > symbols.len) continue;
            if (!opt.inliner.possible(f, c.v, k.body)) continue;
            for (k.syms, symbols[0..k.syms.len]) |x, *y| y.* = try b.number(x);
            const first = f.n;
            const was_rare = rare[i.block];
            const blocks = f.nb;
            try opt.inliner.expand(f, c.v, k.body, symbols[0..k.syms.len]);
            @memset(rare[blocks..f.nb], was_rare);
            for (f.blocks[blocks..f.nb]) |*x| {
                if (x.hint == 1) rare[x.succ[0]] = true;
                if (x.hint == 2 and x.succ[1] != none) rare[x.succ[1]] = true;
            }
            b.call_align = @max(b.call_align, k.call_align);
            for (first..first + k.body.insts.len) |v| if (f.insts[v].op == .call and n < list.len) {
                list[n] = .{ .v = @intCast(v), .depth = c.depth + 1, .again = again };
                n += 1;
            };
        }
    }

    pub fn usable(mod: *const Module) bool {
        return mod.optimize_mode != .debug and !mod.fuzz and !mod.valgrind and mod.patchable_function_entry == 0;
    }
    fn alike(x: *const Module, y: *const Module) bool {
        return x.optimize_mode == y.optimize_mode and x.resolved_target.result.cpu.features.eql(y.resolved_target.result.cpu.features);
    }
};

const Sym = union(enum) {
    nav: InternPool.Nav.Index,
    uav: InternPool.Key.Ptr.BaseAddr.Uav,
    /// A function by name.
    name: []const u8,
    /// Data the compiler makes from a type.
    lazy: InternPool.Index,
    /// Code the compiler makes from a type.
    lazy_code: InternPool.Index,
    /// This thread's own copy of a variable. "Called": finding it takes registers.
    tls: InternPool.Nav.Index,
};

/// The parts of a value: each a piece of at most a register, at its place in memory.
const Flat = struct {
    n: usize = 0,
    off: [max]u32 = undefined,
    ty: [max]Ty = undefined,
    const max = 8;

    fn add(x: *Flat, off: u64, ty: Ty) bool {
        if (x.n == max) return false;
        x.off[x.n] = @intCast(off);
        x.ty[x.n] = ty;
        x.n += 1;
        return true;
    }
};

const Build = struct {
    cg: *CodeGen,
    f: *ir.Func,
    cur: B = 0,
    done: bool = false,
    loc: u32 = 0,
    inlined: u32 = 0,
    val: []u32,
    target: []Target,
    leaves: []V,
    nleaf: u32 = 0,
    syms: []Sym,
    nsym: u32 = 0,
    switches: []Case,
    nswitch: usize = 0,
    args: []const CodeGen.MCValue,
    next_arg: usize = 0,
    params: [64]V = undefined,
    ret: *const CodeGen.InstTracking,
    ret_ptr: V = none,
    cc: std.lang.CallingConvention,
    call_align: u32,

    /// Of a block: where it ends and the slot of its result. Of a loop: its start.
    const Target = struct { block: B, slot: u32 };
    const Case = struct { x: u64, to: B };
    const Num = struct { bits: u32, signed: bool };

    // Small helpers.

    fn add(b: *Build, x: ir.Inst) Error!V {
        var i = x;
        i.loc = b.loc;
        return b.f.append(b.cur, i);
    }
    fn con(b: *Build, ty: Ty, x: i64) Error!V {
        return b.add(.{ .op = .iconst, .ty = ty, .imm = if (ty.isInt()) ir.signExtend(x, ty.bits()) else x });
    }
    fn bin(b: *Build, op: ir.Op, ty: Ty, x: V, y: V) Error!V {
        return b.add(.{ .op = op, .ty = ty, .a = x, .b = y });
    }
    fn imm(b: *Build, op: ir.Op, ty: Ty, x: V, y: i64) Error!V {
        return b.bin(op, ty, x, try b.con(ty, y));
    }
    fn un(b: *Build, op: ir.Op, ty: Ty, x: V) Error!V {
        return b.add(.{ .op = op, .ty = ty, .a = x });
    }
    fn conv(b: *Build, op: ir.Op, ty: Ty, from: Ty, x: V) Error!V {
        return b.add(.{ .op = op, .ty = ty, .from = from, .a = x });
    }
    fn cmp(b: *Build, cc: ir.Cc, ty: Ty, x: V, y: V) Error!V {
        return b.add(.{ .op = .icmp, .ty = ty, .cc = cc, .a = x, .b = y });
    }
    fn sel(b: *Build, ty: Ty, c: V, x: V, y: V) Error!V {
        return b.add(.{ .op = .select, .ty = ty, .a = c, .b = x, .c = y });
    }
    /// Any integer to another width.
    fn resize(b: *Build, x: V, from: Ty, signed: bool, to: Ty) Error!V {
        if (from == to) return x;
        if (from.size() > to.size()) return b.conv(.trunc, to, from, x);
        return b.conv(if (signed) .sext else .zext, to, from, x);
    }
    fn newBlock(b: *Build) Error!B {
        return b.f.newBlock();
    }
    fn goto(b: *Build, t: B) Error!void {
        _ = try b.add(.{ .op = .br });
        b.f.blocks[b.cur].succ = .{ t, none };
        b.done = true;
    }
    fn branch(b: *Build, c: V, t: B, e: B, hint: u8) Error!void {
        _ = try b.add(.{ .op = .cbr, .a = c });
        b.f.blocks[b.cur].succ = .{ t, e };
        b.f.blocks[b.cur].hint = hint;
        b.done = true;
    }
    fn enter(b: *Build, t: B) void {
        b.cur = t;
        b.done = false;
    }
    fn slotFor(b: *Build, size: u64, al: InternPool.Alignment) Error!u32 {
        if (size > 1 << 24) return no("large variable");
        const lg = @max(@as(u32, al.toLog2Units()), if (size >= 16) @as(u32, 4) else if (size >= 8) @as(u32, 3) else 0);
        if (lg > 7) return no("alignment");
        return b.f.newSlot(@intCast(@max(size, 1)), @intCast(lg));
    }
    fn slotAddr(b: *Build, s: u32) Error!V {
        return b.add(.{ .op = .slot, .ty = .i64, .aux = s });
    }
    fn tyAlign(b: *Build, ty: Type) InternPool.Alignment {
        return ty.abiAlignment(b.cg.pt.zcu);
    }
    fn tySize(b: *Build, ty: Type) u64 {
        return ty.abiSize(b.cg.pt.zcu);
    }
    fn plus(b: *Build, p: V, off: i64) Error!V {
        if (off == 0) return p;
        const d = b.f.insts[p];
        switch (d.op) {
            .slot, .sym => {
                var i = d;
                i.imm += off;
                i.prev = none;
                i.next = none;
                return b.add(i);
            },
            .add => if (b.f.constOf(d.b)) |x| return b.imm(.add, .i64, d.a, x + off),
            else => {},
        }
        return b.imm(.add, .i64, p, off);
    }
    fn load(b: *Build, ty: Ty, p: V, off: i64) Error!V {
        return b.add(.{ .op = .load, .ty = ty, .a = p, .imm = off });
    }
    fn store(b: *Build, ty: Ty, p: V, off: i64, x: V) Error!void {
        _ = try b.add(.{ .op = .store, .ty = ty, .a = p, .imm = off, .c = x });
    }
    fn symbol(b: *Build, x: Sym, off: i64) Error!V {
        return b.add(.{ .op = .sym, .ty = .i64, .aux = try b.number(x), .imm = off });
    }
    fn number(b: *Build, x: Sym) Error!u32 {
        for (b.syms[0..b.nsym], 0..) |y, i| {
            if (std.meta.activeTag(x) != std.meta.activeTag(y)) continue;
            if (switch (x) {
                .nav => |n| n == y.nav,
                .uav => |u| u.val == y.uav.val and u.orig_ty == y.uav.orig_ty,
                .name => |n| std.mem.eql(u8, n, y.name),
                .lazy => |n| n == y.lazy,
                .lazy_code => |n| n == y.lazy_code,
                .tls => |n| n == y.tls,
            }) return @intCast(i);
        }
        if (b.nsym == b.syms.len) return error.NoSpace;
        b.syms[b.nsym] = x;
        b.nsym += 1;
        return b.nsym - 1;
    }

    // Types.

    fn num(b: *Build, ty: Type) Num {
        const zcu = b.cg.pt.zcu;
        return switch (ty.zigTypeTag(zcu)) {
            .bool => .{ .bits = 1, .signed = false },
            .int, .@"enum", .error_set, .@"struct", .@"union" => blk: {
                switch (ty.zigTypeTag(zcu)) {
                    .@"struct", .@"union" => if (ty.containerLayout(zcu) != .@"bitpack") break :blk .{ .bits = @intCast(@min(64, 8 * ty.abiSize(zcu))), .signed = false },
                    else => {},
                }
                const i = ty.intInfo(zcu);
                break :blk .{ .bits = i.bits, .signed = i.signedness == .signed };
            },
            else => .{ .bits = 64, .signed = false },
        };
    }
    /// The parts of `ty`, or null when a value of it stays in memory.
    fn flat(b: *Build, ty: Type) ?Flat {
        var x: Flat = .{};
        return if (b.flatten(ty, 0, &x)) x else null;
    }
    /// An integer, or a type that is one in memory. Above 64 bits it has two parts.
    fn wholeInt(b: *Build, ty: Type, off: u64, out: *Flat) bool {
        const size = ty.abiSize(b.cg.pt.zcu);
        if (size == 16) return out.add(off, .i64) and out.add(off + 8, .i64);
        const t = Ty.int(if (size > 8) 3 else @intCast(size));
        return t != .void and out.add(off, t);
    }
    fn wide(b: *Build, ty: Type) bool {
        const zcu = b.cg.pt.zcu;
        if (!ty.hasRuntimeBits(zcu)) return false;
        return ty.abiSize(zcu) == 16 and switch (ty.zigTypeTag(zcu)) {
            .int, .@"enum" => true,
            .@"struct", .@"union" => ty.containerLayout(zcu) == .@"bitpack",
            else => false,
        };
    }
    fn flatten(b: *Build, ty: Type, off: u64, out: *Flat) bool {
        const zcu = b.cg.pt.zcu;
        const ip = &zcu.intern_pool;
        if (!ty.hasRuntimeBits(zcu)) return true;
        switch (ty.zigTypeTag(zcu)) {
            .bool, .int, .@"enum", .error_set => {
                return b.wholeInt(ty, off, out);
            },
            .float => return switch (ty.floatBits(b.cg.target)) {
                32 => out.add(off, .f32),
                64 => out.add(off, .f64),
                else => false,
            },
            .pointer => {
                if (!out.add(off, .i64)) return false;
                return !ty.isSlice(zcu) or out.add(off + 8, .i64);
            },
            .optional => {
                const child = ty.optionalChild(zcu);
                if (ty.optionalReprIsPayload(zcu)) return b.flatten(child, off, out);
                return b.flatten(child, off, out) and out.add(off + child.abiSize(zcu), .i8);
            },
            .error_union => {
                const p = ty.errorUnionPayload(zcu);
                return b.flatten(p, off + codegen.errUnionPayloadOffset(p, zcu), out) and
                    b.flatten(ty.errorUnionSet(zcu), off + codegen.errUnionErrorOffset(p, zcu), out);
            },
            .vector => {
                const t = b.vecTy(ty) orelse return false;
                return out.add(off, t);
            },
            .@"struct" => {
                if (ty.containerLayout(zcu) == .@"bitpack") {
                    return b.wholeInt(ty, off, out);
                }
                for (0..ty.structFieldCount(zcu)) |i| {
                    if (ty.structFieldIsComptime(i, zcu)) continue;
                    if (!b.flatten(ty.fieldType(i, zcu), off + ty.structFieldOffset(i, zcu), out)) return false;
                }
                return true;
            },
            .@"union" => {
                if (ty.containerLayout(zcu) == .@"bitpack") {
                    return b.wholeInt(ty, off, out);
                }
                const l = ty.unionGetLayout(zcu);
                if (l.payload_size != 0 or l.tag_size == 0) return false;
                return b.flatten(ty.unionTagTypeRuntime(zcu).?, off, out);
            },
            else => {
                _ = ip;
                return false;
            },
        }
    }
    /// A vector whose elements lie in memory as an array's do.
    fn likeArray(b: *Build, ty: Type) bool {
        const zcu = b.cg.pt.zcu;
        const child = ty.childType(zcu);
        return switch (child.zigTypeTag(zcu)) {
            .int => child.intInfo(zcu).bits == child.abiSize(zcu) * 8,
            .float => child.floatBits(b.cg.target) != 80,
            .pointer => true,
            else => false,
        };
    }
    fn vecTy(b: *Build, ty: Type) ?Ty {
        const zcu = b.cg.pt.zcu;
        const child = ty.childType(zcu);
        const e: Ty = switch (child.zigTypeTag(zcu)) {
            .int => if (child.intInfo(zcu).bits == child.abiSize(zcu) * 8) Ty.int(@intCast(@min(child.abiSize(zcu), 16))) else .void,
            .float => switch (child.floatBits(b.cg.target)) {
                32 => .f32,
                64 => .f64,
                else => .void,
            },
            else => .void,
        };
        if (e == .void) return null;
        const size = @as(u64, e.size()) * ty.vectorLen(zcu);
        if (size != ty.abiSize(zcu)) return null;
        if (size == 32 and !b.cg.hasFeature(.avx2)) return null;
        if (size != 16 and size != 32) return null;
        return Ty.vec(e, @intCast(size));
    }
    /// The one part of a scalar or vector.
    fn one(b: *Build, ty: Type) Error!Ty {
        const x = b.flat(ty) orelse return no("wide or odd type");
        if (x.n != 1) return no("a scalar was expected");
        return x.ty[0];
    }

    // Values.

    fn keep(b: *Build, vs: []const V) Error![]V {
        if (b.leaves.len - b.nleaf < vs.len) return error.NoSpace;
        const r = b.leaves[b.nleaf..][0..vs.len];
        @memcpy(r, vs);
        b.nleaf += @intCast(vs.len);
        return r;
    }
    fn set(b: *Build, i: Air.Inst.Index, vs: []const V) Error!void {
        const at = b.nleaf;
        _ = try b.keep(vs);
        b.val[@backingInt(i)] = at;
    }
    fn count(b: *Build, ty: Type) usize {
        return if (b.flat(ty)) |x| x.n else 1;
    }
    /// The parts of an operand; for a value that lives in memory, its address.
    fn get(b: *Build, ref: Air.Inst.Ref) Error![]const V {
        const ty = b.cg.typeOf(ref);
        if (ref.toInterned()) |val| return b.constant(.fromInterned(val), ty);
        const at = b.val[@backingInt(ref.toIndex().?)];
        if (at == none) return no("value from an unknown place");
        return b.leaves[at..][0..b.count(ty)];
    }
    fn get1(b: *Build, ref: Air.Inst.Ref) Error!V {
        const x = try b.get(ref);
        if (x.len != 1) return no("a scalar was expected");
        return x[0];
    }
    fn isUndef(b: *Build, ref: Air.Inst.Ref) bool {
        const v = ref.toInterned() orelse return false;
        return Value.fromInterned(v).isUndef(b.cg.pt.zcu);
    }

    fn constant(b: *Build, val: Value, ty: Type) Error![]const V {
        const at = b.nleaf;
        const x = b.flat(ty) orelse {
            if (val.isUndef(b.cg.pt.zcu)) return b.keep(&.{try b.slotAddr(try b.slotFor(b.tySize(ty), b.tyAlign(ty)))});
            return b.keep(&.{try b.symbol(.{ .uav = try b.uavOf(val, ty) }, 0)});
        };
        try b.parts(val, ty);
        if (b.nleaf - at != x.n) return no("constant");
        return b.leaves[at..b.nleaf];
    }
    fn uavOf(b: *Build, val: Value, ty: Type) Error!InternPool.Key.Ptr.BaseAddr.Uav {
        return .{ .val = val.toIntern(), .orig_ty = (try b.cg.pt.singleConstPtrType(ty)).toIntern() };
    }
    fn parts(b: *Build, val: Value, ty: Type) Error!void {
        const pt = b.cg.pt;
        const zcu = pt.zcu;
        const ip = &zcu.intern_pool;
        if (!ty.hasRuntimeBits(zcu)) return;
        const x = b.flat(ty) orelse return no("constant");
        if (val.isUndef(zcu)) {
            for (x.ty[0..x.n]) |t| _ = try b.keep(&.{try b.con(t, 0)});
            return;
        }
        if (b.wide(ty)) return b.wideConst(val);
        switch (ty.zigTypeTag(zcu)) {
            .float => {
                const r: i64 = if (x.ty[0] == .f32) @as(u32, @bitCast(val.toFloat(f32, zcu))) else @bitCast(val.toFloat(f64, zcu));
                _ = try b.keep(&.{try b.con(x.ty[0], r)});
            },
            .pointer => {
                if (ty.isSlice(zcu)) {
                    const s = ip.indexToKey(val.toIntern()).slice;
                    _ = try b.keep(&.{try b.pointer(.fromInterned(s.ptr), 0)});
                    try b.parts(.fromInterned(s.len), .usize);
                } else _ = try b.keep(&.{try b.pointer(val, 0)});
            },
            .optional => {
                const child = ty.optionalChild(zcu);
                const p = val.optionalValue(zcu);
                if (ty.optionalReprIsPayload(zcu)) {
                    if (p) |y| return b.parts(y, child);
                    for (x.ty[0..x.n]) |t| _ = try b.keep(&.{try b.con(t, 0)});
                    return;
                }
                if (p) |y| try b.parts(y, child) else for (x.ty[0 .. x.n - 1]) |t| {
                    _ = try b.keep(&.{try b.con(t, 0)});
                }
                _ = try b.keep(&.{try b.con(.i8, @intFromBool(p != null))});
            },
            .error_union => {
                const child = ty.errorUnionPayload(zcu);
                switch (ip.indexToKey(val.toIntern()).error_union.val) {
                    .err_name => |name| {
                        for (x.ty[0 .. x.n - 1]) |t| _ = try b.keep(&.{try b.con(t, 0)});
                        _ = try b.keep(&.{try b.con(x.ty[x.n - 1], ip.getErrorValueIfExists(name).?)});
                    },
                    .payload => |p| {
                        try b.parts(.fromInterned(p), child);
                        _ = try b.keep(&.{try b.con(x.ty[x.n - 1], 0)});
                    },
                }
            },
            .@"struct" => if (ty.containerLayout(zcu) != .@"bitpack") {
                for (0..ty.structFieldCount(zcu)) |i| {
                    if (ty.structFieldIsComptime(i, zcu)) continue;
                    try b.parts(try val.fieldValue(pt, i), ty.fieldType(i, zcu));
                }
            } else try b.simple(val, x.ty[0]),
            .@"union" => if (ty.containerLayout(zcu) != .@"bitpack") {
                try b.parts(.fromInterned(ip.indexToKey(val.toIntern()).un.tag), ty.unionTagTypeRuntime(zcu).?);
            } else try b.simple(val, x.ty[0]),
            .vector => {
                var bytes: [32]u8 = undefined;
                const n = x.ty[0].size();
                const each = x.ty[0].elem().size();
                for (0..n / each) |k| {
                    const e = try val.elemValue(pt, k);
                    e.writeToMemory(zcu, bytes[k * each ..][0..each]) catch return no("vector constant");
                }
                if (std.mem.allEqual(u8, bytes[0..n], 0)) {
                    _ = try b.keep(&.{try b.con(x.ty[0], 0)});
                    return;
                }
                const p = try b.symbol(.{ .uav = try b.uavOf(val, ty) }, 0);
                _ = try b.keep(&.{try b.add(.{ .op = .load, .ty = x.ty[0], .a = p, .flags = .{ .constant = true } })});
            },
            else => try b.simple(val, x.ty[0]),
        }
    }
    fn wideConst(b: *Build, val: Value) Error!void {
        var space: Value.BigIntSpace = undefined;
        const x = val.toBigInt(&space, b.cg.pt.zcu);
        const w: u128 = if (x.positive) x.toInt(u128) catch return no("constant") else @bitCast(x.toInt(i128) catch return no("constant"));
        _ = try b.keep(&.{ try b.con(.i64, @bitCast(@as(u64, @truncate(w)))), try b.con(.i64, @bitCast(@as(u64, @truncate(w >> 64)))) });
    }
    fn simple(b: *Build, val: Value, t: Ty) Error!void {
        switch (try codegen.lowerValue(b.cg.pt, val, b.cg.target)) {
            .immediate => |x| _ = try b.keep(&.{try b.con(t, @bitCast(x))}),
            .undef => _ = try b.keep(&.{try b.con(t, 0)}),
            else => return no("constant"),
        }
    }
    fn pointer(b: *Build, val: Value, off0: i64) Error!V {
        const pt = b.cg.pt;
        const zcu = pt.zcu;
        const ip = &zcu.intern_pool;
        var v = val;
        var off = off0;
        while (true) {
            if (v.isUndef(zcu)) return b.con(.i64, 0);
            const key = ip.indexToKey(v.toIntern());
            const p = switch (key) {
                .ptr => |p| p,
                .opt => |o| {
                    if (o.val == .none) return b.con(.i64, 0);
                    v = .fromInterned(o.val);
                    continue;
                },
                else => return no("pointer constant"),
            };
            off += @bitCast(p.byte_offset);
            switch (p.base_addr) {
                .int => return b.con(.i64, off),
                .nav => |nav| {
                    const n = ip.getNav(nav);
                    const nty: Type = .fromInterned(n.resolved.?.type);
                    if (nty.isRuntimeFnOrHasRuntimeBits(zcu) or n.getExtern(ip) != null) return b.symbol(.{ .nav = nav }, off);
                    const al = zcu.navAlignment(nav);
                    return b.con(.i64, @as(i64, @bitCast(al.forward(0xaaaa_aaaa_aaaa_aaa0))) + off);
                },
                .uav => |uav| {
                    if (Value.fromInterned(uav.val).typeOf(zcu).isRuntimeFnOrHasRuntimeBits(zcu)) return b.symbol(.{ .uav = uav }, off);
                    const al = Type.fromInterned(uav.orig_ty).ptrAlignment(zcu);
                    return b.con(.i64, @as(i64, @bitCast(al.forward(0xaaaa_aaaa_aaaa_aaa0))) + off);
                },
                .eu_payload => |x| {
                    v = .fromInterned(x);
                    off += @intCast(codegen.errUnionPayloadOffset(v.typeOf(zcu).childType(zcu).errorUnionPayload(zcu), zcu));
                },
                .opt_payload => |x| v = .fromInterned(x),
                .field => |field| {
                    v = .fromInterned(field.base);
                    const t = v.typeOf(zcu).childType(zcu);
                    if (t.isSlice(zcu)) {
                        off += if (field.index == Value.slice_len_index) 8 else 0;
                    } else off += @intCast(t.structFieldOffset(@intCast(field.index), zcu));
                },
                .arr_elem => |e| {
                    v = .fromInterned(e.base);
                    off += @intCast(v.typeOf(zcu).childType(zcu).abiSize(zcu) * e.index);
                },
                else => return no("pointer constant"),
            }
        }
    }

    /// Writes a value to memory.
    fn write(b: *Build, ty: Type, p: V, off: i64, x: []const V, vol: bool) Error!void {
        if (b.flat(ty)) |fl| {
            for (x, fl.off[0..fl.n], fl.ty[0..fl.n]) |v, o, t| {
                _ = try b.add(.{ .op = .store, .ty = t, .a = p, .imm = off + o, .c = v, .flags = .{ .@"volatile" = vol } });
            }
            return;
        }
        if (vol) return no("volatile");
        try b.copy(p, off, x[0], 0, b.tySize(ty));
    }
    fn read(b: *Build, ty: Type, p: V, off: i64, vol: bool) Error![]const V {
        const fl = b.flat(ty) orelse {
            if (vol) return no("volatile");
            const to = try b.slotAddr(try b.slotFor(b.tySize(ty), b.tyAlign(ty)));
            try b.copy(to, 0, p, off, b.tySize(ty));
            return b.keep(&.{to});
        };
        var vs: [Flat.max]V = undefined;
        for (vs[0..fl.n], fl.off[0..fl.n], fl.ty[0..fl.n]) |*v, o, t| {
            v.* = try b.add(.{ .op = .load, .ty = t, .a = p, .imm = off + o, .flags = .{ .@"volatile" = vol } });
        }
        return b.keep(vs[0..fl.n]);
    }
    fn copy(b: *Build, to: V, toff: i64, from: V, foff: i64, size: u64) Error!void {
        if (size > 128) {
            _ = try b.libcall("memcpy", &.{ try b.plus(to, toff), try b.plus(from, foff), try b.con(.i64, @intCast(size)) });
            return;
        }
        // Read all, then write: the places may be the same.
        var vs: [20]V = undefined;
        var ts: [20]Ty = undefined;
        var n: usize = 0;
        var at: u64 = 0;
        while (at < size) : (n += 1) {
            const left = size - at;
            const t: Ty = if (left >= 16 and size > 32) .v2i64 else if (left >= 8) .i64 else if (left >= 4) .i32 else if (left >= 2) .i16 else .i8;
            ts[n] = t;
            vs[n] = try b.load(t, from, foff + @as(i64, @intCast(at)));
            at += t.size();
        }
        at = 0;
        for (vs[0..n], ts[0..n]) |v, t| {
            try b.store(t, to, toff + @as(i64, @intCast(at)), v);
            at += t.size();
        }
    }
    /// The value somewhere in memory.
    fn inMemory(b: *Build, ty: Type, x: []const V) Error!V {
        if (b.flat(ty) == null) return x[0];
        const p = try b.slotAddr(try b.slotFor(b.tySize(ty), b.tyAlign(ty)));
        try b.write(ty, p, 0, x, false);
        return p;
    }

    // Calls and the function's own edges.

    const Piece = struct { loc: u32, off: u32, ty: Ty };
    const Pieces = struct {
        p: [40]Piece = undefined,
        n: usize = 0,
        fn add(x: *Pieces, loc: u32, off: u64, ty: Ty) Error!void {
            if (x.n == x.p.len) return no("large argument");
            x.p[x.n] = .{ .loc = loc, .off = @intCast(off), .ty = ty };
            x.n += 1;
        }
    };
    /// Where the convention puts a value of type `ty`.
    fn pieces(b: *Build, ty: Type, m: CodeGen.MCValue) Error!Pieces {
        const size = b.tySize(ty);
        var r: Pieces = .{};
        switch (m) {
            .none, .unreach => {},
            .register => |x| try b.piece(&r, x, 0, size, ty),
            .register_pair => |x| for (x, 0..) |y, i| try b.piece(&r, y, 8 * i, size, ty),
            .load_frame => |fr| {
                const at: u32 = @intCast(fr.off);
                if (b.flat(ty)) |fl| {
                    for (fl.off[0..fl.n], fl.ty[0..fl.n]) |o, t| try r.add(ir.Loc.stack(at + o), o, t);
                } else {
                    var o: u32 = 0;
                    while (o < size) {
                        const left = size - o;
                        const t: Ty = if (left >= 16) .v2i64 else if (left >= 8) .i64 else if (left >= 4) .i32 else if (left >= 2) .i16 else .i8;
                        try r.add(ir.Loc.stack(at + o), o, t);
                        o += t.size();
                    }
                }
            },
            else => return no("argument place"),
        }
        return r;
    }
    fn piece(b: *Build, r: *Pieces, x: Register, off: u64, size: u64, ty: Type) Error!void {
        if (x.isClass(.general_purpose)) return r.add(ir.Loc.gp(x.enc()), off, .i64);
        if (!x.isClass(.sse)) return no("x87");
        const t: Ty = if (size - off >= 16) try b.one(ty) else if (size - off > 4) .f64 else .f32;
        try r.add(ir.Loc.sse(x.enc()), off, t);
    }
    /// A value as the pieces want it.
    fn split(b: *Build, ty: Type, x: []const V, ps: *const Pieces, room: []V, c_abi: bool) Error!void {
        const out = room[0..ps.n];
        if (b.flat(ty)) |fl| {
            const direct = fl.n == ps.n and for (ps.p[0..ps.n], fl.off[0..fl.n], fl.ty[0..fl.n]) |p, o, t| {
                if (p.off != o or p.ty.isSse() != t.isSse() or (t.isSse() and p.ty != t)) break false;
            } else true;
            if (direct) {
                for (x, out, fl.ty[0..fl.n]) |v, *o, t| {
                    o.* = v;
                    if (c_abi and fl.n == 1 and (t == .i8 or t == .i16)) o.* = try b.resize(v, t, b.num(ty).signed, .i32);
                }
                return;
            }
            if (ps.n == 1 and ps.p[0].ty == .i64) {
                var r: V = none;
                for (x, fl.off[0..fl.n], fl.ty[0..fl.n]) |v, o, t| {
                    const it = Ty.int(t.size());
                    var y = if (t.isSse()) try b.conv(.bitcast, it, t, v) else v;
                    y = try b.resize(y, it, false, .i64);
                    if (o != 0) y = try b.imm(.shl, .i64, y, o * 8);
                    r = if (r == none) y else try b.bin(.@"or", .i64, r, y);
                }
                out[0] = r;
                return;
            }
        }
        if (ps.n != 0 and @as(ir.Loc, @bitCast(ps.p[0].loc)).kind == .stack) {
            for (ps.p[0..ps.n], out) |p, *o| o.* = try b.load(p.ty, x[0], p.off);
            return;
        }
        // Through memory, where whole registers can be read.
        const t = try b.slotAddr(try b.slotFor(std.mem.alignForward(u64, b.tySize(ty), 8), b.tyAlign(ty).max(.@"8")));
        try b.write(ty, t, 0, x, false);
        for (ps.p[0..ps.n], out) |p, *o| o.* = try b.load(p.ty, t, p.off);
    }
    fn join(b: *Build, ty: Type, vs: []const V, ps: *const Pieces) Error![]const V {
        const fl = b.flat(ty);
        if (fl) |g| {
            const direct = g.n == ps.n and for (ps.p[0..ps.n], g.off[0..g.n], g.ty[0..g.n]) |p, o, t| {
                if (p.off != o or p.ty.isSse() != t.isSse() or (t.isSse() and p.ty != t)) break false;
            } else true;
            var r: [Flat.max]V = undefined;
            if (direct) {
                for (vs, ps.p[0..ps.n], g.ty[0..g.n], r[0..g.n]) |v, p, t, *o| o.* = if (p.ty == t) v else try b.conv(.trunc, t, p.ty, v);
                return b.keep(r[0..g.n]);
            }
            if (ps.n == 1 and ps.p[0].ty == .i64) {
                for (g.off[0..g.n], g.ty[0..g.n], r[0..g.n]) |o, t, *d| {
                    const it = Ty.int(t.size());
                    const y = if (o != 0) try b.imm(.shr, .i64, vs[0], o * 8) else vs[0];
                    d.* = try b.resize(y, .i64, false, it);
                    if (t.isSse()) d.* = try b.conv(.bitcast, t, it, d.*);
                }
                return b.keep(r[0..g.n]);
            }
        }
        const t = try b.slotAddr(try b.slotFor(std.mem.alignForward(u64, b.tySize(ty), 8), b.tyAlign(ty).max(.@"8")));
        for (vs, ps.p[0..ps.n]) |v, p| try b.store(p.ty, t, p.off, v);
        if (fl == null) return b.keep(&.{t});
        return b.read(ty, t, 0, false);
    }

    fn clobbers(cc: std.lang.CallingConvention.Tag) struct { gp: u32, sse: u32 } {
        var gp: u32 = 0xffff & ~@as(u32, (1 << opt.regalloc.rsp) | (1 << opt.regalloc.rbp));
        var sse: u32 = 0xffff;
        for (abi.getCalleePreservedRegs(cc)) |r| {
            const m = @as(u32, 1) << @intCast(r.enc());
            if (r.isClass(.general_purpose)) gp &= ~m else if (r.isClass(.sse)) sse &= ~m;
        }
        return .{ .gp = gp, .sse = sse };
    }
    fn emitCall(b: *Build, cc: std.lang.CallingConvention.Tag, sym: u32, reg: V, vals: []const V, locs: []const u32, stack: u32, ret: []const Piece) Error![2]V {
        const n: u32 = @intCast(vals.len);
        const at = try b.f.newExtra(ir.Call.words + 2 * n);
        const c = clobbers(cc);
        const rty: Ty = if (ret.len == 0) .void else ret[0].ty;
        const v = try b.add(.{ .op = .call, .ty = rty, .a = reg, .aux = sym, .info = at });
        b.f.call(v).* = .{
            .gp_clobber = c.gp,
            .sse_clobber = c.sse,
            .ret = .{ if (ret.len > 0) ret[0].loc else none, if (ret.len > 1) ret[1].loc else none },
            .stack_size = stack,
            .noreturn_ = 0,
            .nargs = n,
        };
        for (vals, locs, 0..) |x, l, i| {
            b.f.args(v)[2 * i] = x;
            b.f.args(v)[2 * i + 1] = l;
        }
        b.f.has_call = true;
        const second = if (ret.len > 1) try b.add(.{ .op = .callres, .ty = ret[1].ty, .a = v }) else none;
        return .{ v, second };
    }
    fn libcall(b: *Build, name: []const u8, vals: []const V) Error!V {
        return (try b.libcall2(name, vals, false))[0];
    }
    fn libcall2(b: *Build, name: []const u8, vals: []const V, two: bool) Error![2]V {
        const cc: std.lang.CallingConvention.Tag = if (b.cg.target.os.tag == .windows) .x86_64_win else .x86_64_sysv;
        var locs: [4]u32 = undefined;
        for (locs[0..vals.len], abi.getCAbiIntParamRegs(cc)[0..vals.len]) |*l, r| l.* = ir.Loc.gp(r.enc());
        const s = try b.symbol(.{ .name = name }, 0);
        const id = b.f.insts[s].aux;
        b.f.remove(s);
        b.call_align = @max(b.call_align, 16);
        const ret = [2]Piece{ .{ .loc = ir.Loc.gp(0), .off = 0, .ty = .i64 }, .{ .loc = ir.Loc.gp(2), .off = 8, .ty = .i64 } };
        return b.emitCall(cc, id, none, vals, locs[0..vals.len], if (cc == .x86_64_win) 32 else 0, ret[0..if (two) 2 else 1]);
    }

    /// The linker finds the variable with rax and rdi, or by a call of the system's convention.
    fn threadLocal(b: *Build, nav: InternPool.Nav.Index) Error!V {
        const s = try b.symbol(.{ .tls = nav }, 0);
        const id = b.f.insts[s].aux;
        b.f.remove(s);
        const real = b.cg.target.ofmt == .elf and b.cg.pt.zcu.comp.config.pic;
        if (real or b.cg.target.ofmt == .macho) b.call_align = @max(b.call_align, 16);
        const r = try b.emitCall(.x86_64_sysv, id, none, &.{}, &.{}, 0, &.{.{ .loc = ir.Loc.gp(0), .off = 0, .ty = .i64 }});
        if (!real) {
            b.f.call(r[0]).gp_clobber = (1 << 0) | (1 << 7);
            b.f.call(r[0]).sse_clobber = 0;
        }
        return r[0];
    }
    fn tagName(b: *Build, i: Air.Inst.Index, ref: Air.Inst.Ref) Error!void {
        const ty = b.cg.typeOf(ref);
        const t = try b.one(ty);
        const x = try b.resize(try b.get1(ref), t, b.num(ty).signed, .i64);
        const s = try b.symbol(.{ .lazy_code = ty.toIntern() }, 0);
        const id = b.f.insts[s].aux;
        b.f.remove(s);
        b.call_align = @max(b.call_align, 16);
        const out = abi.getCAbiIntReturnRegs(.auto);
        const r = try b.emitCall(.auto, id, none, &.{x}, &.{ir.Loc.gp(abi.getCAbiIntParamRegs(.auto)[0].enc())}, 0, &.{
            .{ .loc = ir.Loc.gp(out[0].enc()), .off = 0, .ty = .i64 },
            .{ .loc = ir.Loc.gp(out[1].enc()), .off = 8, .ty = .i64 },
        });
        try b.set(i, &r);
    }
    /// Whether an enum's value is one of those with a name.
    fn named(b: *Build, ref: Air.Inst.Ref) Error!V {
        const zcu = b.cg.pt.zcu;
        const ty = b.cg.typeOf(ref);
        const t = try b.one(ty);
        const n = ty.enumFieldCount(zcu);
        if (n == 0 or n > 256) return no("large enum");
        var xs: [256]i64 = undefined;
        for (xs[0..n], 0..) |*x, k| x.* = switch (try codegen.lowerValue(b.cg.pt, try b.cg.pt.enumValueFieldIndex(ty, @intCast(k)), b.cg.target)) {
            .immediate => |y| @bitCast(y),
            else => return no("enum value"),
        };
        std.mem.sortUnstable(i64, xs[0..n], {}, std.sort.asc(i64));
        const span = @as(u64, @bitCast(xs[n - 1] -% xs[0]));
        if (span >= 64 and span != n - 1) return no("enum with gaps");
        const x = try b.imm(.sub, .i64, try b.resize(try b.get1(ref), t, b.num(ty).signed, .i64), xs[0]);
        if (span == n - 1) return b.cmp(.ule, .i64, x, try b.con(.i64, @bitCast(span)));
        var mask: u64 = 0;
        for (xs[0..n]) |y| mask |= @as(u64, 1) << @intCast(y -% xs[0]);
        const bit = try b.imm(.@"and", .i64, try b.bin(.shr, .i64, try b.con(.i64, @bitCast(mask)), try b.imm(.@"and", .i64, x, 63)), 1);
        return b.bin(.@"and", .i8, try b.cmp(.ule, .i64, x, try b.con(.i64, @bitCast(span))), try b.resize(bit, .i64, false, .i8));
    }

    fn call(b: *Build, at: Air.Inst.Index, alone: bool) Error!void {
        const cg = b.cg;
        const zcu = cg.pt.zcu;
        const ip = &zcu.intern_pool;
        const c = cg.air.unwrapCall(at);
        const callee_ty = cg.typeOf(c.callee);
        const fn_ty = if (callee_ty.zigTypeTag(zcu) == .pointer) callee_ty.childType(zcu) else callee_ty;
        const info = zcu.typeToFunc(fn_ty).?;
        if (info.is_var_args) return no("variable arguments");
        switch (info.cc) {
            .auto, .x86_64_sysv, .x86_64_win => {},
            else => return no("calling convention"),
        }
        const c_abi = info.cc != .auto;
        var ci = cg.resolveCallingConventionValues(info, &.{}, .call_frame) catch |e| switch (e) {
            error.OutOfMemory => |x| return x,
            else => return no("calling convention"),
        };
        defer ci.deinit(cg);
        var vals: [64]V = undefined;
        var locs: [64]u32 = undefined;
        var n: usize = 0;
        const ret_ty: Type = .fromInterned(info.return_type);
        var ret_mem: V = none;
        switch (ci.return_value.long) {
            .indirect => |r| {
                ret_mem = try b.slotAddr(try b.slotFor(b.tySize(ret_ty), b.tyAlign(ret_ty)));
                vals[0] = ret_mem;
                locs[0] = ir.Loc.gp(r.reg.enc());
                n = 1;
            },
            else => {},
        }
        for (c.args, ci.args) |a, m| {
            const ty = cg.typeOf(a);
            if (!ty.hasRuntimeBits(zcu)) continue;
            const ps = try b.pieces(ty, m);
            if (n + ps.n > vals.len) return no("many arguments");
            try b.split(ty, try b.get(a), &ps, vals[n..], c_abi and m == .register);
            for (ps.p[0..ps.n], locs[n..][0..ps.n]) |p, *l| l.* = p.loc;
            n += ps.n;
        }
        var target: V = none;
        var sym: u32 = none;
        known: {
            if (c.callee.toInterned()) |known| {
                const key = ip.indexToKey(known);
                const nav = switch (switch (key) {
                    else => key,
                    .ptr => |ptr| if (ptr.byte_offset == 0) switch (ptr.base_addr) {
                        .nav => |nav| ip.indexToKey(zcu.navValue(nav).toIntern()),
                        else => key,
                    } else key,
                }) {
                    .func => |x| x.owner_nav,
                    .@"extern" => |x| x.owner_nav,
                    else => break :known,
                };
                const s = try b.symbol(.{ .nav = nav }, 0);
                sym = b.f.insts[s].aux;
                b.f.remove(s);
            }
        }
        if (sym == none) target = try b.get1(c.callee);
        b.call_align = @max(b.call_align, @as(u32, @intCast(ci.stack_align.toByteUnits().?)));
        const rp = if (ret_mem != none) Pieces{} else try b.pieces(ret_ty, ci.return_value.short);
        if (rp.n > 2) return no("return place");
        const r = try b.emitCall(info.cc, sym, target, vals[0..n], locs[0..n], ci.stack_byte_count, rp.p[0..rp.n]);
        // Tells the inliner to leave it.
        if (alone or ret_ty.isNoReturn(zcu)) b.f.call(r[0]).noreturn_ = 1;
        if (ret_ty.isNoReturn(zcu)) {
            _ = try b.add(.{ .op = .unreach });
            b.done = true;
            return;
        }
        if (ret_mem != none) {
            if (b.flat(ret_ty) == null) return b.set(at, &.{ret_mem});
            return b.set(at, try b.read(ret_ty, ret_mem, 0, false));
        }
        if (!ret_ty.hasRuntimeBits(zcu)) return b.set(at, &.{});
        try b.set(at, try b.join(ret_ty, r[0..rp.n], &rp));
    }

    fn finish(b: *Build, ty: Type, x: []const V, from: V) Error!void {
        const zcu = b.cg.pt.zcu;
        var out: [40]V = undefined;
        var ps: Pieces = .{};
        if (ty.hasRuntimeBits(zcu)) switch (b.ret.long) {
            .indirect => {
                if (from == none) try b.write(ty, b.ret_ptr, 0, x, false);
                out[0] = b.ret_ptr;
                try ps.add(ir.Loc.gp(b.ret.short.indirect.reg.enc()), 0, .i64);
            },
            else => {
                ps = try b.pieces(ty, b.ret.short);
                const y = if (from == none) x else try b.read(ty, from, 0, false);
                try b.split(ty, y, &ps, &out, b.cc != .auto);
            },
        };
        const at = try b.f.newExtra(@intCast(1 + 2 * ps.n));
        b.f.extra[at] = @intCast(ps.n);
        for (out[0..ps.n], ps.p[0..ps.n], 0..) |v, p, i| {
            b.f.extra[at + 1 + 2 * i] = v;
            b.f.extra[at + 2 + 2 * i] = p.loc;
        }
        _ = try b.add(.{ .op = .ret, .aux = at });
        b.done = true;
    }

    fn run(b: *Build) Error!void {
        const cg = b.cg;
        const zcu = cg.pt.zcu;
        b.cur = try b.newBlock();
        switch (b.ret.long) {
            .indirect => |r| b.ret_ptr = try b.add(.{ .op = .param, .ty = .i64, .aux = ir.Loc.gp(r.reg.enc()) }),
            else => {},
        }
        // All parameters now, as they arrive: their registers are free afterwards.
        const info = zcu.typeToFunc(cg.fn_type).?;
        var n: usize = 0;
        for (info.param_types.get(&zcu.intern_pool), b.args) |pty, m| {
            if (m == .none or m == .unreach) continue;
            const ps = try b.pieces(.fromInterned(pty), m);
            if (n + ps.n > b.params.len) return no("many parameters");
            for (ps.p[0..ps.n], b.params[n..][0..ps.n]) |p, *v| v.* = try b.add(.{ .op = .param, .ty = p.ty, .aux = p.loc });
            n += ps.n;
        }
        try b.body(cg.air.getMainBody());
        if (!b.done) _ = try b.add(.{ .op = .unreach });
        // Blocks that nothing ended (no way leads there).
        for (0..b.f.nb) |i| {
            const t = b.f.blocks[i].last;
            if (t != none and b.f.insts[t].op.isTerm()) continue;
            b.cur = @intCast(i);
            _ = try b.add(.{ .op = .unreach });
        }
    }

    fn body(b: *Build, insts: []const Air.Inst.Index) Error!void {
        for (insts) |i| {
            if (b.done) return;
            if (b.cg.liveness.isUnused(i) and !b.cg.air.mustLower(i, &b.cg.pt.zcu.intern_pool)) {
                // Parameters are counted.
                if (b.cg.air.instructions.items(.tag)[@backingInt(i)] != .arg) continue;
            }
            try b.inst(i);
        }
        if (!b.done) {
            _ = try b.add(.{ .op = .unreach });
            b.done = true;
        }
    }

    fn block(b: *Build, i: Air.Inst.Index, ty: Type, insts: []const Air.Inst.Index) Error!void {
        const zcu = b.cg.pt.zcu;
        const end = try b.newBlock();
        const value = ty.hasRuntimeBits(zcu);
        const s = if (value) try b.slotFor(b.tySize(ty), b.tyAlign(ty)) else none;
        b.target[@backingInt(i)] = .{ .block = end, .slot = s };
        try b.body(insts);
        b.enter(end);
        if (!value) return b.set(i, &.{});
        const p = try b.slotAddr(s);
        // The slot is this value's own: no copy.
        if (b.flat(ty) == null) return b.set(i, &.{p});
        try b.set(i, try b.read(ty, p, 0, false));
    }

    /// Reduces to the type's width after an operation that may have left it.
    fn wrap(b: *Build, x: V, t: Ty, n: Num) Error!V {
        if (n.bits == t.bits()) return x;
        if (!n.signed) return b.imm(.@"and", t, x, ones(n.bits));
        const sh: i64 = t.bits() - n.bits;
        return b.imm(.sar, t, try b.imm(.shl, t, x, sh), sh);
    }

    /// Bitpacks are built on top of whatever was there: their unused bits mean nothing.
    fn loose(b: *Build, ty: Type) bool {
        const zcu = b.cg.pt.zcu;
        return switch (ty.zigTypeTag(zcu)) {
            .@"struct", .@"union" => ty.containerLayout(zcu) == .@"bitpack",
            .optional => b.loose(ty.optionalChild(zcu)),
            else => false,
        };
    }

    fn ones(n: u32) i64 {
        return @bitCast(if (n >= 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(n)) - 1);
    }

    fn isFloat(b: *Build, ty: Type) bool {
        return ty.scalarType(b.cg.pt.zcu).isRuntimeFloat();
    }

    const Over = struct { r: V, o: V };
    /// a op b and whether it left the type.
    fn overflow(b: *Build, op: ir.Op, ty: Type, x: V, y: V) Error!Over {
        const t = try b.one(ty);
        if (t.isVec()) return no("vector overflow");
        const n = b.num(ty);
        if (t != .i64 and (op == .mul or n.bits != t.bits())) {
            const wx = try b.resize(x, t, n.signed, .i64);
            const wy = try b.resize(y, t, n.signed, .i64);
            const w = try b.bin(op, .i64, wx, wy);
            const r = try b.wrap(try b.conv(.trunc, t, .i64, w), t, n);
            return .{ .r = r, .o = try b.cmp(.ne, .i64, try b.resize(r, t, n.signed, .i64), w) };
        }
        if (n.bits != t.bits()) {
            if (op == .mul) return no("wide odd multiplication");
            const w = try b.bin(op, t, x, y);
            const r = try b.wrap(w, t, n);
            return .{ .r = r, .o = try b.cmp(.ne, t, r, w) };
        }
        const r = try b.bin(op, t, x, y);
        if (op == .mul) {
            const hi = try b.bin(if (n.signed) .mulhs else .mulhu, t, x, y);
            const want = if (n.signed) try b.imm(.sar, t, r, 63) else try b.con(t, 0);
            return .{ .r = r, .o = try b.cmp(.ne, t, hi, want) };
        }
        if (!n.signed) return .{ .r = r, .o = if (op == .add) try b.cmp(.ult, t, r, x) else try b.cmp(.ult, t, x, y) };
        const p = try b.bin(.xor, t, x, if (op == .add) r else y);
        const q = try b.bin(.xor, t, if (op == .add) y else x, r);
        return .{ .r = r, .o = try b.cmp(.slt, t, try b.bin(.@"and", t, p, q), try b.con(t, 0)) };
    }

    fn vectorOp(t: Ty, op: ir.Op) bool {
        return switch (op) {
            .add, .sub, .@"and", .@"or", .xor => true,
            .mul => t.elem() == .i16 or t.elem() == .i32,
            else => t.isFloat(),
        };
    }

    fn arith(b: *Build, i: Air.Inst.Index, op: ir.Op, fop: ir.Op, fast: bool, may_wrap: bool) Error!void {
        const d = b.cg.air.instructions.items(.data)[@backingInt(i)].bin_op;
        const ty = b.cg.typeOf(d.lhs);
        if (b.wide(ty)) {
            const r = try b.wideOp(op, try b.pair(d.lhs), try b.pair(d.rhs));
            return b.set(i, &if (may_wrap) try b.wrapWide(r, b.num(ty)) else r);
        }
        const t = try b.one(ty);
        const x = try b.get1(d.lhs);
        const y = try b.get1(d.rhs);
        if (t.isFloat()) {
            return b.set(i, &.{try b.add(.{ .op = fop, .ty = t, .a = x, .b = y, .flags = .{ .fast = fast } })});
        }
        if (t.isVec() and (!vectorOp(t, op) or (op == .mul and t.elem() == .i32 and !b.cg.hasFeature(.sse4_1)))) return no("vector operation");
        const r = try b.bin(op, t, x, y);
        try b.set(i, &.{if (may_wrap and !t.isVec()) try b.wrap(r, t, b.num(ty)) else r});
    }

    fn shift(b: *Build, i: Air.Inst.Index, left: bool) Error!void {
        const d = b.cg.air.instructions.items(.data)[@backingInt(i)].bin_op;
        const ty = b.cg.typeOf(d.lhs);
        if (b.wide(ty)) {
            const n = b.num(ty);
            const r = try b.wideShift(if (left) .shl else if (n.signed) .sar else .shr, try b.pair(d.lhs), try b.amount(d.rhs));
            return b.set(i, &if (left) try b.wrapWide(r, n) else r);
        }
        const t = try b.one(ty);
        const st = try b.one(b.cg.typeOf(d.rhs));
        if (t.isVec() or st.isVec()) return no("vector shift");
        const n = b.num(ty);
        const y = try b.resize(try b.get1(d.rhs), st, false, t);
        const r = try b.bin(if (left) .shl else if (n.signed) .sar else .shr, t, try b.get1(d.lhs), y);
        try b.set(i, &.{if (left) try b.wrap(r, t, n) else r});
    }

    fn compare(b: *Build, i: Air.Inst.Index, op: std.math.CompareOperator) Error!void {
        const d = b.cg.air.instructions.items(.data)[@backingInt(i)].bin_op;
        const ty = b.cg.typeOf(d.lhs);
        const fl = b.flat(ty) orelse return no("comparison");
        if (fl.n == 0) return b.set(i, &.{try b.con(.i8, @intFromBool(op == .eq or op == .gte or op == .lte))});
        if (b.wide(ty)) {
            const n = b.num(ty);
            var p = try b.pair(d.lhs);
            var q = try b.pair(d.rhs);
            if (b.loose(ty)) {
                p = try b.wrapWide(p, n);
                q = try b.wrapWide(q, n);
            }
            return b.set(i, &.{switch (op) {
                .eq => try b.wideEq(.eq, p, q),
                .neq => try b.wideEq(.ne, p, q),
                .lt => try b.wideLess(n.signed, p, q),
                .gt => try b.wideLess(n.signed, q, p),
                .lte => try b.imm(.xor, .i8, try b.wideLess(n.signed, q, p), 1),
                .gte => try b.imm(.xor, .i8, try b.wideLess(n.signed, p, q), 1),
            }});
        }
        const zcu = b.cg.pt.zcu;
        if (ty.zigTypeTag(zcu) == .optional and !ty.optionalReprIsPayload(zcu)) {
            // Equal: both empty, or both full with equal contents.
            const c = ty.optionalChild(zcu);
            const p = try b.get(d.lhs);
            const q = try b.get(d.rhs);
            const last = fl.n - 1;
            const same = try b.cmp(.eq, .i8, p[last], q[last]);
            const inside = if (last == 0) none else if (b.wide(c)) blk: {
                const n = b.num(c);
                break :blk try b.wideEq(.eq, try b.wrapWide(p[0..2].*, n), try b.wrapWide(q[0..2].*, n));
            } else blk: {
                const t = fl.ty[0];
                if (last != 1 or !t.isInt()) return no("comparison");
                const n = b.num(c);
                break :blk try b.cmp(.eq, t, try b.wrap(p[0], t, n), try b.wrap(q[0], t, n));
            };
            var r = same;
            if (inside != none) r = try b.bin(.@"and", .i8, same, try b.bin(.@"or", .i8, try b.cmp(.eq, .i8, p[last], try b.con(.i8, 0)), inside));
            return b.set(i, &.{if (op == .eq) r else try b.imm(.xor, .i8, r, 1)});
        }
        if (fl.n != 1 or fl.ty[0].isVec()) return no("comparison");
        const t = fl.ty[0];
        var x = try b.get1(d.lhs);
        var y = try b.get1(d.rhs);
        if (b.loose(ty)) {
            x = try b.wrap(x, t, b.num(ty));
            y = try b.wrap(y, t, b.num(ty));
        }
        const signed = !t.isFloat() and b.num(ty).signed;
        const cc: ir.Cc = switch (op) {
            .eq => .eq,
            .neq => .ne,
            .lt => if (signed) .slt else .ult,
            .lte => if (signed) .sle else .ule,
            .gt => if (signed) .sgt else .ugt,
            .gte => if (signed) .sge else .uge,
        };
        try b.set(i, &.{try b.add(.{ .op = if (t.isFloat()) .fcmp else .icmp, .ty = t, .cc = cc, .a = x, .b = y })});
    }

    // Integers of two registers, the low one first.

    fn pair(b: *Build, ref: Air.Inst.Ref) Error![2]V {
        return (try b.get(ref))[0..2].*;
    }
    fn wrapWide(b: *Build, x: [2]V, n: Num) Error![2]V {
        return .{ x[0], try b.wrap(x[1], .i64, .{ .bits = n.bits - 64, .signed = n.signed }) };
    }
    fn selWide(b: *Build, c: V, x: [2]V, y: [2]V) Error![2]V {
        return .{ try b.sel(.i64, c, x[0], y[0]), try b.sel(.i64, c, x[1], y[1]) };
    }
    fn wideOp(b: *Build, op: ir.Op, x: [2]V, y: [2]V) Error![2]V {
        const lo = try b.bin(op, .i64, x[0], y[0]);
        const c = switch (op) {
            .@"and", .@"or", .xor => return .{ lo, try b.bin(op, .i64, x[1], y[1]) },
            .add => try b.cmp(.ult, .i64, lo, x[0]),
            .sub => try b.cmp(.ult, .i64, x[0], y[0]),
            .mul => {
                const cross = try b.bin(.add, .i64, try b.bin(.mul, .i64, x[0], y[1]), try b.bin(.mul, .i64, x[1], y[0]));
                return .{ lo, try b.bin(.add, .i64, try b.bin(.mulhu, .i64, x[0], y[0]), cross) };
            },
            else => return no("wide operation"),
        };
        return .{ lo, try b.bin(op, .i64, try b.bin(op, .i64, x[1], y[1]), try b.resize(c, .i8, false, .i64)) };
    }
    fn negWide(b: *Build, x: [2]V) Error![2]V {
        return b.wideOp(.sub, .{ try b.con(.i64, 0), try b.con(.i64, 0) }, x);
    }
    fn negative(b: *Build, x: [2]V) Error!V {
        return b.cmp(.slt, .i64, x[1], try b.con(.i64, 0));
    }
    fn wideEq(b: *Build, cc: ir.Cc, x: [2]V, y: [2]V) Error!V {
        const d = try b.bin(.@"or", .i64, try b.bin(.xor, .i64, x[0], y[0]), try b.bin(.xor, .i64, x[1], y[1]));
        return b.cmp(cc, .i64, d, try b.con(.i64, 0));
    }
    fn wideLess(b: *Build, signed: bool, x: [2]V, y: [2]V) Error!V {
        const same = try b.cmp(.eq, .i64, x[1], y[1]);
        return b.sel(.i8, same, try b.cmp(.ult, .i64, x[0], y[0]), try b.cmp(if (signed) .slt else .ult, .i64, x[1], y[1]));
    }
    /// How far to shift a wide integer, as 64 bits.
    fn amount(b: *Build, ref: Air.Inst.Ref) Error!V {
        return b.resize(try b.get1(ref), try b.one(b.cg.typeOf(ref)), false, .i64);
    }
    fn wideShift(b: *Build, op: ir.Op, x: [2]V, n: V) Error![2]V {
        const left = op == .shl;
        const near = x[if (left) 0 else 1]; // gives bits to the other
        const far = x[if (left) 1 else 0];
        const k = try b.imm(.@"and", .i64, n, 63);
        const back = try b.imm(.xor, .i64, k, 63);
        const other: ir.Op = if (left) .shr else .shl;
        const carried = try b.bin(other, .i64, try b.imm(other, .i64, near, 1), back);
        const moved = try b.bin(.@"or", .i64, try b.bin(if (left) .shl else .shr, .i64, far, k), carried);
        const stay = try b.bin(op, .i64, near, k);
        const fill = if (op == .sar) try b.imm(.sar, .i64, near, 63) else try b.con(.i64, 0);
        const long = try b.cmp(.ne, .i64, try b.imm(.@"and", .i64, n, 64), try b.con(.i64, 0));
        const f = try b.sel(.i64, long, stay, moved);
        const e = try b.sel(.i64, long, fill, stay);
        return if (left) .{ e, f } else .{ f, e };
    }
    const WideOver = struct { r: [2]V, o: V };
    fn wideOverflow(b: *Build, op: ir.Op, ty: Type, x: [2]V, y: [2]V) Error!WideOver {
        const n = b.num(ty);
        const zero = try b.con(.i64, 0);
        if (op == .mul) {
            const nx = try b.negative(x);
            const ny = try b.negative(y);
            const p = if (n.signed) try b.selWide(nx, try b.negWide(x), x) else x;
            const q = if (n.signed) try b.selWide(ny, try b.negWide(y), y) else y;
            const lo = try b.bin(.mul, .i64, p[0], q[0]);
            const cross = try b.bin(.add, .i64, try b.bin(.mul, .i64, p[0], q[1]), try b.bin(.mul, .i64, p[1], q[0]));
            const hi = try b.bin(.add, .i64, try b.bin(.mulhu, .i64, p[0], q[0]), cross);
            // Something above bit 127: both high halves, either cross product's top, or a carry.
            var o = try b.bin(.@"and", .i8, try b.cmp(.ne, .i64, p[1], zero), try b.cmp(.ne, .i64, q[1], zero));
            o = try b.bin(.@"or", .i8, o, try b.cmp(.ne, .i64, try b.bin(.@"or", .i64, try b.bin(.mulhu, .i64, p[0], q[1]), try b.bin(.mulhu, .i64, p[1], q[0])), zero));
            o = try b.bin(.@"or", .i8, o, try b.cmp(.ult, .i64, hi, cross));
            var r: [2]V = .{ lo, hi };
            if (n.signed) {
                const neg = try b.bin(.xor, .i8, nx, ny);
                r = try b.selWide(neg, try b.negWide(r), r);
                const wrong = try b.bin(.xor, .i8, neg, try b.negative(r));
                o = try b.bin(.@"or", .i8, o, try b.bin(.@"and", .i8, wrong, try b.wideEq(.ne, r, .{ zero, zero })));
            }
            if (n.bits == 128) return .{ .r = r, .o = o };
            const w = try b.wrapWide(r, n);
            return .{ .r = w, .o = try b.bin(.@"or", .i8, o, try b.wideEq(.ne, w, r)) };
        }
        const r = try b.wideOp(op, x, y);
        if (n.bits != 128) {
            const w = try b.wrapWide(r, n);
            return .{ .r = w, .o = try b.wideEq(.ne, w, r) };
        }
        if (!n.signed) return .{ .r = r, .o = if (op == .add) try b.wideLess(false, r, x) else try b.wideLess(false, x, y) };
        const p = try b.bin(.xor, .i64, x[1], if (op == .add) r[1] else y[1]);
        const q = try b.bin(.xor, .i64, if (op == .add) y[1] else x[1], r[1]);
        return .{ .r = r, .o = try b.cmp(.slt, .i64, try b.bin(.@"and", .i64, p, q), zero) };
    }
    fn wideDivide(b: *Build, name: []const u8, x: [2]V, y: [2]V) Error![2]V {
        if (b.cg.target.os.tag == .windows) return no("wide division");
        return b.libcall2(name, &.{ x[0], x[1], y[0], y[1] }, true);
    }

    // What other threads see.

    fn fence(b: *Build, hard: bool) Error!void {
        _ = try b.add(.{ .op = .fence, .imm = @intFromBool(hard) });
    }
    /// The integer that stands for `ty` in one step of memory.
    fn atom(b: *Build, ty: Type) Error!Ty {
        const t = try b.one(ty);
        if (t.isVec()) return no("wide atomic");
        return Ty.int(t.size());
    }
    fn rebit(b: *Build, x: V, from: Ty, to: Ty) Error!V {
        return if (from == to) x else b.conv(.bitcast, to, from, x);
    }
    fn atomicStore(b: *Build, i: Air.Inst.Index, order: std.lang.AtomicOrder) Error!void {
        const d = b.cg.air.instructions.items(.data)[@backingInt(i)].bin_op;
        const zcu = b.cg.pt.zcu;
        try b.set(i, &.{});
        const ty = b.cg.typeOf(d.rhs);
        try b.plainPointer(b.cg.typeOf(d.lhs));
        if (!ty.hasRuntimeBits(zcu)) return;
        const t = try b.atom(ty);
        const p = try b.get1(d.lhs);
        const x = try b.rebit(try b.get1(d.rhs), try b.one(ty), t);
        if (order == .seq_cst) {
            _ = try b.add(.{ .op = .swap, .ty = t, .a = p, .c = x });
            return;
        }
        if (order == .release) try b.fence(false);
        _ = try b.add(.{ .op = .store, .ty = t, .a = p, .c = x, .flags = .{ .@"volatile" = true } });
    }
    fn atomicRmw(b: *Build, i: Air.Inst.Index) Error!void {
        const d = b.cg.air.instructions.items(.data)[@backingInt(i)].pl_op;
        const e = b.cg.air.extraData(Air.AtomicRmw, d.payload).data;
        const ty = b.cg.typeOf(e.operand);
        try b.plainPointer(b.cg.typeOf(d.operand));
        if (!ty.hasRuntimeBits(b.cg.pt.zcu)) return b.set(i, &.{});
        const vt = try b.one(ty);
        const t = try b.atom(ty);
        const p = try b.get1(d.operand);
        const x = try b.get1(e.operand);
        const op = e.op();
        if (op == .Xchg) return b.set(i, &.{try b.rebit(try b.add(.{ .op = .swap, .ty = t, .a = p, .c = try b.rebit(x, vt, t) }), t, vt)});
        const n = b.num(ty);
        if (!vt.isFloat() and (op == .Add or op == .Sub)) {
            if (n.bits != t.bits()) return no("odd atomic");
            const y = if (op == .Add) x else try b.un(.neg, t, x);
            return b.set(i, &.{try b.add(.{ .op = .fetchadd, .ty = t, .a = p, .c = y })});
        }
        // Again until nobody was in between.
        const s = try b.slotFor(t.size(), .@"8");
        try b.store(t, try b.slotAddr(s), 0, try b.add(.{ .op = .load, .ty = t, .a = p, .flags = .{ .@"volatile" = true } }));
        const head = try b.newBlock();
        const end = try b.newBlock();
        try b.goto(head);
        b.enter(head);
        const old = try b.load(t, try b.slotAddr(s), 0);
        const o = try b.rebit(old, t, vt);
        const new = switch (op) {
            .And => try b.bin(.@"and", t, o, x),
            .Or => try b.bin(.@"or", t, o, x),
            .Xor => try b.bin(.xor, t, o, x),
            .Nand => try b.wrap(try b.un(.not, t, try b.bin(.@"and", t, o, x)), t, n),
            .Add => try b.bin(.fadd, vt, o, x),
            .Sub => try b.bin(.fsub, vt, o, x),
            .Max => try b.larger(true, vt, n.signed, o, x),
            .Min => try b.larger(false, vt, n.signed, o, x),
            .Xchg => unreachable,
        };
        const was = try b.add(.{ .op = .cas, .ty = t, .a = p, .b = try b.rebit(new, vt, t), .c = old });
        try b.store(t, try b.slotAddr(s), 0, was);
        try b.branch(try b.cmp(.eq, t, was, old), end, head, 2);
        b.enter(end);
        try b.set(i, &.{try b.rebit(try b.load(t, try b.slotAddr(s), 0), t, vt)});
    }
    fn compareSwap(b: *Build, i: Air.Inst.Index) Error!void {
        const d = b.cg.air.instructions.items(.data)[@backingInt(i)].ty_pl;
        const e = b.cg.air.extraData(Air.Cmpxchg, d.payload).data;
        const ty = b.cg.typeOf(e.expected_value);
        try b.plainPointer(b.cg.typeOf(e.ptr));
        if (!ty.hasRuntimeBits(b.cg.pt.zcu)) return no("empty atomic");
        const vt = try b.one(ty);
        const t = try b.atom(ty);
        const want = try b.rebit(try b.get1(e.expected_value), vt, t);
        const new = try b.rebit(try b.get1(e.new_value), vt, t);
        const was = try b.add(.{ .op = .cas, .ty = t, .a = try b.get1(e.ptr), .b = new, .c = want });
        const failed = try b.cmp(.ne, t, was, want);
        if (d.ty.optionalReprIsPayload(b.cg.pt.zcu)) return b.set(i, &.{try b.sel(t, failed, was, try b.con(t, 0))});
        try b.set(i, &.{ try b.rebit(was, t, vt), failed });
    }

    fn divide(b: *Build, i: Air.Inst.Index, kind: enum { div, floor, rem, mod }) Error!void {
        const d = b.cg.air.instructions.items(.data)[@backingInt(i)].bin_op;
        const ty = b.cg.typeOf(d.lhs);
        if (b.wide(ty)) {
            const p = try b.pair(d.lhs);
            const q = try b.pair(d.rhs);
            if (!b.num(ty).signed) return b.set(i, &try b.wideDivide(if (kind == .div or kind == .floor) "__udivti3" else "__umodti3", p, q));
            if (kind == .div) return b.set(i, &try b.wideDivide("__divti3", p, q));
            const r = try b.wideDivide("__modti3", p, q);
            if (kind == .rem) return b.set(i, &r);
            const none2: [2]V = .{ try b.con(.i64, 0), try b.con(.i64, 0) };
            const adjust = try b.bin(.@"and", .i8, try b.wideEq(.ne, r, none2), try b.cmp(.slt, .i64, try b.bin(.xor, .i64, r[1], q[1]), none2[0]));
            if (kind == .mod) return b.set(i, &try b.wideOp(.add, r, try b.selWide(adjust, q, none2)));
            const w = try b.wideDivide("__divti3", p, q);
            return b.set(i, &try b.wideOp(.sub, w, .{ try b.resize(adjust, .i8, false, .i64), none2[0] }));
        }
        const t = try b.one(ty);
        const x = try b.get1(d.lhs);
        const y = try b.get1(d.rhs);
        if (t.isFloat()) {
            if (kind == .rem or kind == .mod) return no("float remainder");
            return b.set(i, &.{try b.round(t, try b.bin(.fdiv, t, x, y), if (kind == .div) 3 else 1)});
        }
        if (t.isVec()) return no("vector division");
        const n = b.num(ty);
        if (!n.signed) return b.set(i, &.{try b.bin(if (kind == .div or kind == .floor) .udiv else .urem, t, x, y)});
        if (kind == .div) return b.set(i, &.{try b.bin(.sdiv, t, x, y)});
        const r = try b.bin(.srem, t, x, y);
        if (kind == .rem) return b.set(i, &.{r});
        const zero = try b.con(t, 0);
        const adjust = try b.bin(.@"and", .i8, try b.cmp(.ne, t, r, zero), try b.cmp(.slt, t, try b.bin(.xor, t, r, y), zero));
        if (kind == .mod) return b.set(i, &.{try b.bin(.add, t, r, try b.sel(t, adjust, y, zero))});
        const q = try b.bin(.sdiv, t, x, y);
        try b.set(i, &.{try b.bin(.sub, t, q, try b.resize(adjust, .i8, false, t))});
    }

    fn round(b: *Build, t: Ty, x: V, mode: i64) Error!V {
        if (!b.cg.hasFeature(.sse4_1)) return no("rounding");
        return b.add(.{ .op = .fround, .ty = t, .a = x, .imm = mode });
    }

    fn minMax(b: *Build, i: Air.Inst.Index, max: bool) Error!void {
        const d = b.cg.air.instructions.items(.data)[@backingInt(i)].bin_op;
        const ty = b.cg.typeOf(d.lhs);
        if (b.wide(ty)) {
            const p = try b.pair(d.lhs);
            const q = try b.pair(d.rhs);
            const less = try b.wideLess(b.num(ty).signed, p, q);
            return b.set(i, &if (max) try b.selWide(less, q, p) else try b.selWide(less, p, q));
        }
        const t = try b.one(ty);
        if (t.isVec()) return no("vector minimum");
        try b.set(i, &.{try b.larger(max, t, b.num(ty).signed, try b.get1(d.lhs), try b.get1(d.rhs))});
    }
    /// The larger of two numbers, or the smaller.
    fn larger(b: *Build, max: bool, t: Ty, s: bool, x: V, y: V) Error!V {
        if (t.isFloat()) {
            // The machine's gives y when either is NaN; the other operand is wanted.
            const r = try b.bin(if (max) .fmax else .fmin, t, x, y);
            const nan = try b.add(.{ .op = .fcmp, .ty = t, .cc = .ne, .a = y, .b = y });
            return b.sel(t, nan, x, r);
        }
        const cc: ir.Cc = if (max) (if (s) .sgt else .ugt) else if (s) .slt else .ult;
        return b.sel(t, try b.cmp(cc, t, x, y), x, y);
    }

    fn saturate(b: *Build, i: Air.Inst.Index, op: ir.Op) Error!void {
        const d = b.cg.air.instructions.items(.data)[@backingInt(i)].bin_op;
        const ty = b.cg.typeOf(d.lhs);
        if (b.wide(ty)) {
            const p = try b.pair(d.lhs);
            const q = try b.pair(d.rhs);
            const r = try b.wideOverflow(op, ty, p, q);
            const n = b.num(ty);
            const lim: [2]V = if (!n.signed) blk: {
                const all: i64 = if (op == .sub) 0 else -1;
                break :blk .{ try b.con(.i64, all), try b.con(.i64, if (op == .sub) 0 else ones(n.bits - 64)) };
            } else blk: {
                const sign = try b.imm(.sar, .i64, if (op == .mul) try b.bin(.xor, .i64, p[1], q[1]) else p[1], 63);
                break :blk .{ try b.imm(.xor, .i64, sign, -1), try b.imm(.xor, .i64, sign, ones(n.bits - 65)) };
            };
            return b.set(i, &try b.selWide(r.o, lim, r.r));
        }
        const t = try b.one(ty);
        const x = try b.get1(d.lhs);
        const y = try b.get1(d.rhs);
        if (t.isVec()) return no("vector saturation");
        const r = try b.overflow(op, ty, x, y);
        const n = b.num(ty);
        const lim = if (!n.signed)
            try b.con(t, if (op == .sub) 0 else if (n.bits == 64) -1 else ones(n.bits))
        else blk: {
            // Towards the sign of the true result.
            const sign = if (op == .mul) try b.bin(.xor, t, x, y) else x;
            const top = try b.con(t, @bitCast((@as(u64, 1) << @intCast(n.bits - 1)) - 1));
            break :blk try b.bin(.xor, t, try b.imm(.sar, t, sign, t.bits() - 1), top);
        };
        try b.set(i, &.{try b.sel(t, r.o, lim, r.r)});
    }

    fn shiftSaturate(b: *Build, i: Air.Inst.Index) Error!void {
        const d = b.cg.air.instructions.items(.data)[@backingInt(i)].bin_op;
        const ty = b.cg.typeOf(d.lhs);
        const t = try b.one(ty);
        const st = try b.one(b.cg.typeOf(d.rhs));
        if (t.isVec()) return no("vector saturation");
        const n = b.num(ty);
        if (b.num(b.cg.typeOf(d.rhs)).signed) return no("signed shift");
        const x = try b.get1(d.lhs);
        const full = try b.get1(d.rhs);
        // The amount may be anything here: from the width on, only zero stays.
        const far = try b.cmp(.uge, st, full, try b.con(st, n.bits));
        const y = try b.imm(.@"and", t, try b.resize(full, st, false, t), t.bits() - 1);
        const w = try b.wrap(try b.bin(.shl, t, x, y), t, n);
        const zero = try b.con(t, 0);
        const lost = try b.cmp(.ne, t, try b.bin(if (n.signed) .sar else .shr, t, w, y), x);
        const over = try b.bin(.@"or", .i8, lost, try b.bin(.@"and", .i8, far, try b.cmp(.ne, t, x, zero)));
        const top = try b.con(t, if (n.signed) @bitCast((@as(u64, 1) << @intCast(n.bits - 1)) - 1) else ones(n.bits));
        const lim = if (n.signed) try b.bin(.xor, t, try b.imm(.sar, t, x, t.bits() - 1), top) else top;
        try b.set(i, &.{try b.sel(t, over, lim, w)});
    }

    /// Leading zeros of a 64-bit value that is not zero, or of any with the instruction.
    fn countBits(b: *Build, i: Air.Inst.Index, op: ir.Op) Error!void {
        const d = b.cg.air.instructions.items(.data)[@backingInt(i)].ty_op;
        const ty = b.cg.typeOf(d.operand);
        if (b.wide(ty)) return b.countWide(i, op);
        const t = try b.one(ty);
        if (t.isVec()) return no("vector bit count");
        const rt = try b.one(d.ty);
        const n = b.num(ty);
        // As an unsigned 64-bit number.
        var x = try b.resize(try b.get1(d.operand), t, false, .i64);
        if (n.signed and n.bits < 64) x = try b.imm(.@"and", .i64, x, ones(n.bits));
        const r = switch (op) {
            .clz => if (b.cg.hasFeature(.lzcnt))
                try b.imm(.sub, .i64, try b.un(.clz, .i64, x), 64 - @as(i64, n.bits))
            else
                return no("leading zeros"),
            .ctz => if (n.bits < 64)
                try b.un(.ctz, .i64, try b.imm(.@"or", .i64, x, @bitCast(@as(u64, 1) << @intCast(n.bits))))
            else if (b.cg.hasFeature(.bmi))
                try b.un(.ctz, .i64, x)
            else
                try b.sel(.i64, try b.cmp(.eq, .i64, x, try b.con(.i64, 0)), try b.con(.i64, 64), try b.un(.ctz, .i64, x)),
            else => if (b.cg.hasFeature(.popcnt)) try b.un(.popcnt, .i64, x) else return no("bit count"),
        };
        try b.set(i, &.{try b.resize(r, .i64, false, rt)});
    }

    fn countWide(b: *Build, i: Air.Inst.Index, op: ir.Op) Error!void {
        const d = b.cg.air.instructions.items(.data)[@backingInt(i)].ty_op;
        const n = b.num(b.cg.typeOf(d.operand));
        const x = try b.pair(d.operand);
        const zero = try b.con(.i64, 0);
        const hi = if (n.signed) try b.wrap(x[1], .i64, .{ .bits = n.bits - 64, .signed = false }) else x[1];
        const r = switch (op) {
            .clz => blk: {
                if (!b.cg.hasFeature(.lzcnt)) return no("leading zeros");
                const low = try b.imm(.add, .i64, try b.un(.clz, .i64, x[0]), 64);
                const all = try b.sel(.i64, try b.cmp(.eq, .i64, hi, zero), low, try b.un(.clz, .i64, hi));
                break :blk try b.imm(.sub, .i64, all, 128 - @as(i64, n.bits));
            },
            .ctz => blk: {
                if (!b.cg.hasFeature(.bmi)) return no("trailing zeros");
                const top = if (n.bits < 128) try b.imm(.@"or", .i64, hi, @bitCast(@as(u64, 1) << @intCast(n.bits - 64))) else hi;
                const high = try b.imm(.add, .i64, try b.un(.ctz, .i64, top), 64);
                break :blk try b.sel(.i64, try b.cmp(.eq, .i64, x[0], zero), high, try b.un(.ctz, .i64, x[0]));
            },
            else => blk: {
                if (!b.cg.hasFeature(.popcnt)) return no("bit count");
                break :blk try b.bin(.add, .i64, try b.un(.popcnt, .i64, x[0]), try b.un(.popcnt, .i64, hi));
            },
        };
        try b.set(i, &.{try b.resize(r, .i64, false, try b.one(d.ty))});
    }
    /// The bits of a 64-bit value from the other end.
    fn reverse(b: *Build, x0: V) Error!V {
        var x = try b.un(.bswap, .i64, x0);
        for ([_]u6{ 4, 2, 1 }, [_]u64{ 0x0f0f0f0f0f0f0f0f, 0x3333333333333333, 0x5555555555555555 }) |k, m| {
            const hi = try b.imm(.@"and", .i64, try b.imm(.shr, .i64, x, k), @bitCast(m));
            const lo = try b.imm(.shl, .i64, try b.imm(.@"and", .i64, x, @bitCast(m)), k);
            x = try b.bin(.@"or", .i64, hi, lo);
        }
        return x;
    }

    fn intCast(b: *Build, i: Air.Inst.Index, narrow: bool) Error!void {
        const d = b.cg.air.instructions.items(.data)[@backingInt(i)].ty_op;
        const from = b.cg.typeOf(d.operand);
        if (!d.ty.hasRuntimeBits(b.cg.pt.zcu)) return b.set(i, &.{});
        if (b.wide(d.ty)) {
            const zero = try b.con(.i64, 0);
            if (!from.hasRuntimeBits(b.cg.pt.zcu)) return b.set(i, &.{ zero, zero });
            if (b.wide(from)) {
                const x = try b.pair(d.operand);
                return b.set(i, &if (narrow) try b.wrapWide(x, b.num(d.ty)) else x);
            }
            const ft = try b.one(from);
            if (ft.isVec()) return no("vector cast");
            const signed = b.num(from).signed;
            const lo = try b.resize(try b.get1(d.operand), ft, signed, .i64);
            return b.set(i, &.{ lo, if (signed) try b.imm(.sar, .i64, lo, 63) else zero });
        }
        const t = try b.one(d.ty);
        if (!from.hasRuntimeBits(b.cg.pt.zcu)) return b.set(i, &.{try b.con(t, 0)});
        if (b.wide(from)) {
            const r = try b.resize((try b.pair(d.operand))[0], .i64, false, t);
            return b.set(i, &.{if (narrow) try b.wrap(r, t, b.num(d.ty)) else r});
        }
        if (b.flat(from) == null) return b.lowPart(i, from, d.operand, narrow, d.ty);
        const ft = try b.one(from);
        if (t.isVec() or ft.isVec()) return no("vector cast");
        const r = try b.resize(try b.get1(d.operand), ft, b.num(from).signed, t);
        try b.set(i, &.{if (narrow) try b.wrap(r, t, b.num(d.ty)) else r});
    }
    /// An integer above 128 bits lives in memory; taking its low part is all that is known about it.
    fn lowPart(b: *Build, i: Air.Inst.Index, from: Type, ref: Air.Inst.Ref, narrow: bool, to: Type) Error!void {
        if (from.zigTypeTag(b.cg.pt.zcu) != .int) return no("wide integer");
        const t = try b.one(to);
        const r = try b.load(t, (try b.get(ref))[0], 0);
        try b.set(i, &.{if (narrow) try b.wrap(r, t, b.num(to)) else r});
    }

    /// The same bits as another type.
    fn cast(b: *Build, i: Air.Inst.Index, to: Type, ref: Air.Inst.Ref) Error!void {
        const from = b.cg.typeOf(ref);
        const x = try b.get(ref);
        const zcu = b.cg.pt.zcu;
        if (!to.hasRuntimeBits(zcu)) return b.set(i, &.{});
        const a = b.flat(from);
        const c = b.flat(to);
        if (a != null and c != null and a.?.n == c.?.n) same: {
            var r: [Flat.max]V = undefined;
            for (x, a.?.ty[0..x.len], c.?.ty[0..x.len], a.?.off[0..x.len], c.?.off[0..x.len], r[0..x.len]) |v, f1, t, o1, o2, *y| {
                if (f1.size() != t.size() or o1 != o2) break :same;
                y.* = if (f1 == t) v else try b.conv(.bitcast, t, f1, v);
            }
            if (x.len == 1 and c.?.ty[0].isInt()) {
                const m = b.num(to);
                const n = b.num(from);
                if (m.bits != c.?.ty[0].bits() and (m.signed != n.signed or m.bits != n.bits or b.loose(from))) r[0] = try b.wrap(r[0], c.?.ty[0], m);
            }
            if (b.wide(to)) {
                const m = b.num(to);
                const n = b.num(from);
                if (m.bits != 128 and (!b.wide(from) or m.signed != n.signed or m.bits != n.bits or b.loose(from))) r[0..2].* = try b.wrapWide(r[0..2].*, m);
            }
            return b.set(i, r[0..x.len]);
        }
        if (from.zigTypeTag(zcu) == .error_union and to.zigTypeTag(zcu) == .error_union) return b.set(i, x);
        if (from.abiSize(zcu) != to.abiSize(zcu)) return no("bit cast");
        for ([_]Type{ from, to }) |t| switch (t.zigTypeTag(zcu)) {
            .int, .@"enum" => if (t.intInfo(zcu).bits != t.abiSize(zcu) * 8) return no("bit cast"),
            .vector, .array => {
                const e = t.childType(zcu);
                if (e.bitSize(zcu) != e.abiSize(zcu) * 8) return no("bit cast");
            },
            .@"struct", .@"union" => if (t.containerLayout(zcu) == .@"bitpack" and t.bitSize(zcu) != t.abiSize(zcu) * 8) return no("bit cast"),
            .float => if (t.floatBits(b.cg.target) == 80) return no("bit cast"),
            .pointer => {},
            else => return no("bit cast"),
        };
        try b.set(i, try b.read(to, try b.inMemory(from, x), 0, false));
    }

    /// base + index * size: what a load or store can hold of it.
    const Place = struct { a: V, i: V = none, s: u8 = 0, o: i64 = 0 };
    fn element(b: *Build, p: V, index: Air.Inst.Ref, size: u64) Error!Place {
        const x = try b.get1(index);
        if (b.f.constOf(x)) |k| return .{ .a = p, .o = k *% @as(i64, @intCast(size)) };
        if (size == 1 or size == 2 or size == 4 or size == 8) return .{ .a = p, .i = x, .s = @intCast(@ctz(size)) };
        return .{ .a = p, .i = try b.imm(.mul, .i64, x, @intCast(size)) };
    }
    fn addrOf(b: *Build, p: Place) Error!V {
        if (p.i == none) return b.plus(p.a, p.o);
        const x = if (p.s == 0) p.i else try b.imm(.shl, .i64, p.i, p.s);
        return b.plus(try b.bin(.add, .i64, p.a, x), p.o);
    }
    fn readElement(b: *Build, i: Air.Inst.Index, ty: Type, p: Place, vol: bool) Error!void {
        if (!ty.hasRuntimeBits(b.cg.pt.zcu)) return b.set(i, &.{});
        if (b.flat(ty)) |fl| if (fl.n == 1) {
            return b.set(i, &.{try b.add(.{ .op = .load, .ty = fl.ty[0], .a = p.a, .b = p.i, .scale = p.s, .imm = p.o + fl.off[0], .flags = .{ .@"volatile" = vol } })});
        };
        try b.set(i, try b.read(ty, try b.addrOf(p), 0, vol));
    }

    fn plainPointer(b: *Build, ty: Type) Error!void {
        const info = ty.ptrInfo(b.cg.pt.zcu);
        if (info.packed_offset.host_size != 0 or info.flags.vector_index != .none) return no("packed pointer");
        if (info.flags.address_space != .generic) return no("address space");
    }

    fn fieldPtr(b: *Build, i: Air.Inst.Index, to: Type, ref: Air.Inst.Ref, index: u32) Error!void {
        const from = b.cg.typeOf(ref);
        const off = codegen.fieldOffset(from, to, index, b.cg.pt.zcu);
        try b.set(i, &.{try b.plus(try b.get1(ref), @intCast(off))});
    }

    fn slicePtr(b: *Build, ref: Air.Inst.Ref) Error!V {
        return (try b.get(ref))[0];
    }
    /// How many bytes a memcpy or memset destination has, constant or not.
    fn byteLen(b: *Build, ref: Air.Inst.Ref, size: u64) Error!V {
        const zcu = b.cg.pt.zcu;
        const ty = b.cg.typeOf(ref);
        if (ty.isSlice(zcu)) {
            const n = (try b.get(ref))[1];
            return if (size == 1) n else b.imm(.mul, .i64, n, @intCast(size));
        }
        const c = ty.childType(zcu);
        if (c.zigTypeTag(zcu) != .array) return no("length");
        return b.con(.i64, @intCast(c.arrayLen(zcu) * size));
    }

    fn setMemory(b: *Build, i: Air.Inst.Index, safe: bool) Error!void {
        const d = b.cg.air.instructions.items(.data)[@backingInt(i)].bin_op;
        const zcu = b.cg.pt.zcu;
        try b.set(i, &.{});
        const ety = b.cg.typeOf(d.rhs);
        if (!ety.hasRuntimeBits(zcu)) return;
        const size = ety.abiSize(zcu);
        const p = try b.slicePtr(d.lhs);
        const n = try b.byteLen(d.lhs, size);
        if (b.isUndef(d.rhs)) {
            if (!safe) return;
            _ = try b.libcall("memset", &.{ p, try b.con(.i32, 0xaa), n });
            return;
        }
        const fl = b.flat(ety) orelse return no("memset of a large element");
        const x = try b.get(d.rhs);
        // Every byte the same?
        var byte: ?u8 = null;
        for (x, fl.ty[0..fl.n]) |v, t| {
            const di = b.f.insts[v];
            if (di.op != .iconst or t.isVec()) break;
            const c: u64 = @bitCast(di.imm);
            const q: u8 = @truncate(c);
            if (byte != null and byte.? != q) break;
            byte = q;
            for (1..t.size()) |k| if (@as(u8, @truncate(c >> @intCast(8 * k))) != q) break;
            if (for (1..t.size()) |k| {
                if (@as(u8, @truncate(c >> @intCast(8 * k))) != q) break true;
            } else false) break;
        } else {
            const c = b.f.constOf(n);
            if (c != null and c.? <= 128) {
                const w = try b.con(.i64, @bitCast(@as(u64, byte.?) *% 0x0101010101010101));
                var at: i64 = 0;
                while (at < c.?) {
                    const left = c.? - at;
                    const t: Ty = if (left >= 8) .i64 else if (left >= 4) .i32 else if (left >= 2) .i16 else .i8;
                    try b.store(t, p, at, if (t == .i64) w else try b.con(t, b.f.insts[w].imm));
                    at += t.size();
                }
                return;
            }
            _ = try b.libcall("memset", &.{ p, try b.con(.i32, byte.?), n });
            return;
        }
        if (size == 1) {
            const w = try b.resize(if (fl.ty[0] == .i8) x[0] else return no("memset"), .i8, false, .i32);
            _ = try b.libcall("memset", &.{ p, w, n });
            return;
        }
        // One element after the other.
        const s = try b.f.newSlot(8, 3);
        const head = try b.newBlock();
        const in = try b.newBlock();
        const end = try b.newBlock();
        try b.store(.i64, try b.slotAddr(s), 0, p);
        const stop = try b.bin(.add, .i64, p, n);
        try b.goto(head);
        b.enter(head);
        const at = try b.load(.i64, try b.slotAddr(s), 0);
        try b.branch(try b.cmp(.ne, .i64, at, stop), in, end, 2);
        b.enter(in);
        try b.write(ety, at, 0, x, false);
        try b.store(.i64, try b.slotAddr(s), 0, try b.imm(.add, .i64, at, @intCast(size)));
        try b.goto(head);
        b.enter(end);
    }

    // Switches.

    fn caseLess(_: void, x: Case, y: Case) bool {
        return x.x < y.x;
    }
    fn tree(b: *Build, t: Ty, x: V, cs: []const Case, other: B) Error!void {
        if (cs.len <= 3) {
            for (cs) |c| {
                const on = try b.newBlock();
                try b.branch(try b.cmp(.eq, t, x, try b.con(t, @bitCast(c.x))), c.to, on, 0);
                b.enter(on);
            }
            return b.goto(other);
        }
        const mid = cs.len / 2;
        const lo = try b.newBlock();
        const hi = try b.newBlock();
        try b.branch(try b.cmp(.ult, t, x, try b.con(t, @bitCast(cs[mid].x))), lo, hi, 0);
        b.enter(lo);
        try b.tree(t, x, cs[0..mid], other);
        b.enter(hi);
        try b.tree(t, x, cs[mid..], other);
    }
    fn constItem(b: *Build, ref: Air.Inst.Ref, t: Ty) Error!i64 {
        const v = ref.toInterned() orelse return no("switch item");
        return switch (try codegen.lowerValue(b.cg.pt, .fromInterned(v), b.cg.target)) {
            .immediate => |x| ir.signExtend(@bitCast(x), t.bits()),
            else => no("switch item"),
        };
    }
    fn switchOn(b: *Build, i: Air.Inst.Index, x: V, ty: Type) Error!void {
        const sw = b.cg.air.unwrapSwitch(i);
        const t = try b.one(ty);
        if (!t.isInt()) return no("switch");
        const signed = b.num(ty).signed;
        const other = try b.newBlock();
        const first = b.nswitch;
        defer b.nswitch = first;
        const base = b.f.nb;
        for (0..sw.cases_len) |_| _ = try b.newBlock();
        var it = sw.iterateCases();
        while (it.next()) |c| {
            const to: B = @intCast(base + c.idx);
            for (c.items) |item| {
                if (b.nswitch == b.switches.len) return error.NoSpace;
                b.switches[b.nswitch] = .{ .x = @bitCast(ir.zeroExtend(try b.constItem(item, t), t.bits())), .to = to };
                b.nswitch += 1;
            }
            for (c.ranges) |r| {
                const lo = try b.con(t, try b.constItem(r[0], t));
                const hi = try b.con(t, try b.constItem(r[1], t));
                const two = try b.newBlock();
                const on = try b.newBlock();
                try b.branch(try b.cmp(if (signed) .sge else .uge, t, x, lo), two, on, 0);
                b.enter(two);
                try b.branch(try b.cmp(if (signed) .sle else .ule, t, x, hi), to, on, 0);
                b.enter(on);
            }
        }
        const cs = b.switches[first..b.nswitch];
        std.mem.sortUnstable(Case, cs, {}, caseLess);
        try b.tree(t, x, cs, other);
        it = sw.iterateCases();
        while (it.next()) |c| {
            b.enter(@intCast(base + c.idx));
            try b.body(c.body);
        }
        b.enter(other);
        try b.body(it.elseBody());
        b.done = true;
    }

    fn errPart(b: *Build, ref: Air.Inst.Ref) Error!struct { v: V, t: Ty } {
        const zcu = b.cg.pt.zcu;
        const ty = b.cg.typeOf(ref);
        const x = try b.get(ref);
        const et = try b.one(ty.errorUnionSet(zcu));
        if (b.flat(ty) != null) return .{ .v = x[x.len - 1], .t = et };
        return .{ .v = try b.load(et, x[0], @intCast(codegen.errUnionErrorOffset(ty.errorUnionPayload(zcu), zcu))), .t = et };
    }
    /// The part of a value that begins at part `from`, or the memory at `off`.
    fn sub(b: *Build, i: Air.Inst.Index, whole: Type, x: []const V, ty: Type, from: usize, off: u64) Error!void {
        if (!ty.hasRuntimeBits(b.cg.pt.zcu)) return b.set(i, &.{});
        if (b.flat(whole) != null) {
            const n = b.flat(ty).?.n;
            var r: [Flat.max]V = undefined;
            @memcpy(r[0..n], x[from..][0..n]);
            return b.set(i, r[0..n]);
        }
        if (b.flat(ty) == null) return b.set(i, &.{try b.plus(x[0], @intCast(off))});
        try b.set(i, try b.read(ty, x[0], @intCast(off), false));
    }
    fn isNull(b: *Build, i: Air.Inst.Index, ref: Air.Inst.Ref, ptr: bool, cc: ir.Cc) Error!void {
        const zcu = b.cg.pt.zcu;
        const ty = if (ptr) b.cg.typeOf(ref).childType(zcu) else b.cg.typeOf(ref);
        const x = try b.get(ref);
        const child = ty.optionalChild(zcu);
        const repr = ty.optionalReprIsPayload(zcu);
        const t: Ty = if (!repr) .i8 else (b.flat(ty) orelse return no("optional")).ty[0];
        const off: u64 = if (repr) 0 else child.abiSize(zcu);
        const v = if (ptr or b.flat(ty) == null) try b.load(t, x[0], @intCast(off)) else if (repr) x[0] else x[x.len - 1];
        try b.set(i, &.{try b.cmp(cc, t, v, try b.con(t, 0))});
    }

    fn inst(b: *Build, i: Air.Inst.Index) Error!void {
        const cg = b.cg;
        const zcu = cg.pt.zcu;
        const tag = cg.air.instructions.items(.tag)[@backingInt(i)];
        const data = cg.air.instructions.items(.data)[@backingInt(i)];
        switch (tag) {
            .arg => {
                while (b.next_arg < b.args.len and b.args[b.next_arg] == .none) b.next_arg += 1;
                var at: usize = 0;
                const ip = &zcu.intern_pool;
                const ptys = zcu.typeToFunc(cg.fn_type).?.param_types.get(ip);
                for (ptys[0..b.next_arg], b.args[0..b.next_arg]) |pty, m| {
                    if (m == .none or m == .unreach) continue;
                    at += (try b.pieces(.fromInterned(pty), m)).n;
                }
                const ty = cg.typeOfIndex(i);
                const ps = try b.pieces(ty, b.args[b.next_arg]);
                b.next_arg += 1;
                try b.set(i, try b.join(ty, b.params[at..][0..ps.n], &ps));
            },
            .add => try b.arith(i, .add, .fadd, false, false),
            .add_optimized => try b.arith(i, .add, .fadd, true, false),
            .add_wrap => try b.arith(i, .add, .fadd, false, true),
            .sub => try b.arith(i, .sub, .fsub, false, false),
            .sub_optimized => try b.arith(i, .sub, .fsub, true, false),
            .sub_wrap => try b.arith(i, .sub, .fsub, false, true),
            .mul => try b.arith(i, .mul, .fmul, false, false),
            .mul_optimized => try b.arith(i, .mul, .fmul, true, false),
            .mul_wrap => try b.arith(i, .mul, .fmul, false, true),
            .div_float => try b.arith(i, .sdiv, .fdiv, false, false),
            .div_float_optimized => try b.arith(i, .sdiv, .fdiv, true, false),
            .bit_and => try b.arith(i, .@"and", .nop, false, false),
            .bit_or => try b.arith(i, .@"or", .nop, false, false),
            .xor => try b.arith(i, .xor, .nop, false, false),
            .div_trunc => try b.divide(i, .div),
            .div_exact => if (b.isFloat(cg.typeOf(data.bin_op.lhs))) try b.arith(i, .sdiv, .fdiv, false, false) else try b.divide(i, .div),
            .div_floor => try b.divide(i, .floor),
            .rem => try b.divide(i, .rem),
            .mod => try b.divide(i, .mod),
            .min => try b.minMax(i, false),
            .max => try b.minMax(i, true),
            .add_sat => try b.saturate(i, .add),
            .sub_sat => try b.saturate(i, .sub),
            .mul_sat => try b.saturate(i, .mul),
            .shl_sat => try b.shiftSaturate(i),
            .shl, .shl_exact => try b.shift(i, true),
            .shr, .shr_exact => try b.shift(i, false),
            .add_with_overflow, .sub_with_overflow, .mul_with_overflow, .shl_with_overflow => {
                const e = cg.air.extraData(Air.Bin, data.ty_pl.payload).data;
                const ty = cg.typeOf(e.lhs);
                if (b.wide(ty)) {
                    const p = try b.pair(e.lhs);
                    if (tag == .shl_with_overflow) {
                        const n = b.num(ty);
                        const k = try b.amount(e.rhs);
                        const r = try b.wrapWide(try b.wideShift(.shl, p, k), n);
                        return b.set(i, &.{ r[0], r[1], try b.wideEq(.ne, try b.wideShift(if (n.signed) .sar else .shr, r, k), p) });
                    }
                    const r = try b.wideOverflow(switch (tag) {
                        .add_with_overflow => .add,
                        .sub_with_overflow => .sub,
                        else => .mul,
                    }, ty, p, try b.pair(e.rhs));
                    return b.set(i, &.{ r.r[0], r.r[1], r.o });
                }
                const x = try b.get1(e.lhs);
                var r: Over = undefined;
                if (tag == .shl_with_overflow) {
                    const t = try b.one(ty);
                    if (t.isVec()) return no("vector shift");
                    const n = b.num(ty);
                    const y = try b.resize(try b.get1(e.rhs), try b.one(cg.typeOf(e.rhs)), false, t);
                    r.r = try b.wrap(try b.bin(.shl, t, x, y), t, n);
                    r.o = try b.cmp(.ne, t, try b.bin(if (n.signed) .sar else .shr, t, r.r, y), x);
                } else r = try b.overflow(switch (tag) {
                    .add_with_overflow => .add,
                    .sub_with_overflow => .sub,
                    else => .mul,
                }, ty, x, try b.get1(e.rhs));
                // Fields in index order, as `flatten` names them.
                try b.set(i, &.{ r.r, r.o });
            },
            .ptr_add, .ptr_sub => {
                const e = cg.air.extraData(Air.Bin, data.ty_pl.payload).data;
                const pty = cg.typeOf(e.lhs);
                const size = pty.indexableElem(zcu).abiSize(zcu);
                const p = try b.slicePtr(e.lhs);
                var x = try b.element(p, e.rhs, size);
                if (tag == .ptr_sub) {
                    if (x.i == none) x.o = -x.o else {
                        const y = if (x.s == 0) x.i else try b.imm(.shl, .i64, x.i, x.s);
                        return b.set(i, &.{try b.bin(.sub, .i64, p, y)});
                    }
                }
                try b.set(i, &.{try b.addrOf(x)});
            },
            .alloc, .ret_ptr => {
                if (tag == .ret_ptr and b.ret_ptr != none) return b.set(i, &.{b.ret_ptr});
                const c = data.ty.childType(zcu);
                try b.set(i, &.{try b.slotAddr(try b.slotFor(c.abiSize(zcu), data.ty.ptrAlignment(zcu)))});
            },
            .not => {
                const ty = cg.typeOf(data.ty_op.operand);
                if (b.wide(ty)) {
                    const x = try b.pair(data.ty_op.operand);
                    return b.set(i, &try b.wrapWide(.{ try b.un(.not, .i64, x[0]), try b.un(.not, .i64, x[1]) }, b.num(ty)));
                }
                const t = try b.one(ty);
                if (t.isVec()) return no("vector not");
                const x = try b.get1(data.ty_op.operand);
                if (ty.zigTypeTag(zcu) == .bool) return b.set(i, &.{try b.imm(.xor, .i8, x, 1)});
                try b.set(i, &.{try b.wrap(try b.un(.not, t, x), t, b.num(ty))});
            },
            .bit_cast, .ptr_cast, .ptr_from_int, .int_from_ptr, .error_cast, .error_from_int, .int_from_error => try b.cast(i, data.ty_op.ty, data.ty_op.operand),
            .freeze => {
                // Any value will do, but it must be one of the type.
                const ty = cg.typeOf(data.un_op);
                const x = try b.get(data.un_op);
                const fl = b.flat(ty) orelse return b.set(i, x);
                if (b.wide(ty)) return b.set(i, &try b.wrapWide(x[0..2].*, b.num(ty)));
                if (fl.n == 1 and fl.ty[0].isInt()) return b.set(i, &.{try b.wrap(x[0], fl.ty[0], b.num(ty))});
                try b.set(i, x);
            },
            .union_from_enum => {
                const to = data.ty_op.ty;
                if (b.flat(to) == null) return no("union");
                try b.cast(i, to, data.ty_op.operand);
            },
            .block => {
                const x = cg.air.unwrapBlock(i);
                try b.block(i, x.ty, x.body);
            },
            .dbg_inline_block => {
                const x = cg.air.unwrapDbgBlock(i);
                b.inlined += 1;
                defer b.inlined -= 1;
                try b.block(i, x.ty, x.body);
            },
            .loop => {
                const x = cg.air.unwrapBlock(i);
                const head = try b.newBlock();
                b.target[@backingInt(i)] = .{ .block = head, .slot = none };
                try b.goto(head);
                b.enter(head);
                try b.body(x.body);
            },
            .repeat => try b.goto(b.target[@backingInt(data.repeat.loop_inst)].block),
            .br => {
                const t = b.target[@backingInt(data.br.block_inst)];
                if (t.slot != none) {
                    if (!b.isUndef(data.br.operand)) {
                        const x = try b.get(data.br.operand);
                        try b.write(cg.typeOf(data.br.operand), try b.slotAddr(t.slot), 0, x, false);
                    }
                }
                try b.goto(t.block);
            },
            .switch_br => try b.switchOn(i, try b.get1(data.pl_op.operand), cg.typeOf(data.pl_op.operand)),
            .loop_switch_br => {
                const ty = cg.typeOf(data.pl_op.operand);
                const t = try b.one(ty);
                const s = try b.f.newSlot(8, 3);
                const head = try b.newBlock();
                b.target[@backingInt(i)] = .{ .block = head, .slot = s };
                try b.store(t, try b.slotAddr(s), 0, try b.get1(data.pl_op.operand));
                try b.goto(head);
                b.enter(head);
                try b.switchOn(i, try b.load(t, try b.slotAddr(s), 0), ty);
            },
            .switch_dispatch => {
                const t = b.target[@backingInt(data.br.block_inst)];
                try b.store(try b.one(cg.typeOf(data.br.operand)), try b.slotAddr(t.slot), 0, try b.get1(data.br.operand));
                try b.goto(t.block);
            },
            .trap => {
                _ = try b.add(.{ .op = .trap });
                b.done = true;
            },
            .unreach => {
                _ = try b.add(.{ .op = .unreach });
                b.done = true;
            },
            .call, .call_never_tail => try b.call(i, false),
            .call_never_inline => try b.call(i, true),
            .clz => try b.countBits(i, .clz),
            .ctz => try b.countBits(i, .ctz),
            .popcount => try b.countBits(i, .popcnt),
            .byte_swap => {
                const ty = cg.typeOf(data.ty_op.operand);
                const n = b.num(ty);
                if (b.wide(ty)) {
                    const x = try b.pair(data.ty_op.operand);
                    const w: [2]V = .{ try b.un(.bswap, .i64, x[1]), try b.un(.bswap, .i64, x[0]) };
                    if (n.bits == 128) return b.set(i, &w);
                    return b.set(i, &try b.wideShift(if (n.signed) .sar else .shr, w, try b.con(.i64, 128 - @as(i64, n.bits))));
                }
                const t = try b.one(ty);
                if (t.isVec()) return no("byte swap");
                const x = try b.get1(data.ty_op.operand);
                if (n.bits != t.bits()) {
                    const w = try b.un(.bswap, .i64, try b.resize(x, t, false, .i64));
                    return b.set(i, &.{try b.resize(try b.imm(if (n.signed) .sar else .shr, .i64, w, 64 - @as(i64, n.bits)), .i64, false, t)});
                }
                if (t == .i8) return b.set(i, &.{x});
                if (t != .i16) return b.set(i, &.{try b.un(.bswap, t, x)});
                const w = try b.un(.bswap, .i32, try b.resize(x, .i16, false, .i32));
                try b.set(i, &.{try b.resize(try b.imm(.shr, .i32, w, 16), .i32, false, .i16)});
            },
            .bit_reverse => {
                const ty = cg.typeOf(data.ty_op.operand);
                const n = b.num(ty);
                const down: ir.Op = if (n.signed) .sar else .shr;
                if (b.wide(ty)) {
                    const x = try b.pair(data.ty_op.operand);
                    const w: [2]V = .{ try b.reverse(x[1]), try b.reverse(x[0]) };
                    return b.set(i, &try b.wideShift(down, w, try b.con(.i64, 128 - @as(i64, n.bits))));
                }
                const t = try b.one(ty);
                if (t.isVec()) return no("bit reversal");
                const w = try b.reverse(try b.resize(try b.get1(data.ty_op.operand), t, false, .i64));
                try b.set(i, &.{try b.resize(try b.imm(down, .i64, w, 64 - @as(i64, n.bits)), .i64, false, t)});
            },
            .tag_name => try b.tagName(i, data.un_op),
            .is_named_enum_value => try b.set(i, &.{try b.named(data.un_op)}),
            .legalize_vec_elem_val => {
                const ty = cg.typeOf(data.bin_op.lhs);
                if (!b.likeArray(ty)) return no("vector element");
                const ety = ty.childType(zcu);
                try b.readElement(i, ety, try b.element(try b.inMemory(ty, try b.get(data.bin_op.lhs)), data.bin_op.rhs, ety.abiSize(zcu)), false);
            },
            .legalize_vec_store_elem => {
                try b.set(i, &.{});
                const pty = cg.typeOf(data.pl_op.operand);
                const ty = pty.childType(zcu);
                if (!b.likeArray(ty) or pty.isVolatilePtr(zcu)) return no("vector element");
                const e = cg.air.extraData(Air.Bin, data.pl_op.payload).data;
                const ety = ty.childType(zcu);
                const p = try b.addrOf(try b.element(try b.get1(data.pl_op.operand), e.lhs, ety.abiSize(zcu)));
                try b.write(ety, p, 0, try b.get(e.rhs), false);
            },
            .ret_addr => try b.set(i, &.{try b.add(.{ .op = .frame, .ty = .i64, .imm = 0 })}),
            .frame_addr => try b.set(i, &.{try b.add(.{ .op = .frame, .ty = .i64, .imm = 1 })}),
            .error_name => {
                // Where each name begins, by number; each ends with a zero byte.
                const t = try b.one(cg.typeOf(data.un_op));
                const p = try b.symbol(.{ .lazy = .anyerror_type }, 0);
                const at = try b.resize(try b.get1(data.un_op), t, false, .i64);
                const from = try b.resize(try b.add(.{ .op = .load, .ty = .i32, .a = p, .b = at, .scale = 2, .imm = 0 }), .i32, false, .i64);
                const to = try b.resize(try b.add(.{ .op = .load, .ty = .i32, .a = p, .b = at, .scale = 2, .imm = 4 }), .i32, false, .i64);
                try b.set(i, &.{ try b.bin(.add, .i64, p, from), try b.imm(.sub, .i64, try b.bin(.sub, .i64, to, from), 1) });
            },
            .atomic_load => {
                const pty = cg.typeOf(data.atomic_load.ptr);
                try b.plainPointer(pty);
                const ty = pty.childType(zcu);
                if (!ty.hasRuntimeBits(zcu)) return b.set(i, &.{});
                const t = try b.atom(ty);
                const x = try b.add(.{ .op = .load, .ty = t, .a = try b.get1(data.atomic_load.ptr), .flags = .{ .@"volatile" = true } });
                switch (data.atomic_load.order) {
                    .unordered, .monotonic => {},
                    else => try b.fence(false),
                }
                try b.set(i, &.{try b.rebit(x, t, try b.one(ty))});
            },
            .atomic_store_unordered => try b.atomicStore(i, .unordered),
            .atomic_store_monotonic => try b.atomicStore(i, .monotonic),
            .atomic_store_release => try b.atomicStore(i, .release),
            .atomic_store_seq_cst => try b.atomicStore(i, .seq_cst),
            .atomic_rmw => try b.atomicRmw(i),
            .cmpxchg_weak, .cmpxchg_strong => try b.compareSwap(i),
            .sqrt => {
                const t = try b.one(cg.typeOf(data.un_op));
                try b.set(i, &.{try b.un(.fsqrt, t, try b.get1(data.un_op))});
            },
            .floor, .ceil, .trunc_float => {
                const t = try b.one(cg.typeOf(data.un_op));
                try b.set(i, &.{try b.round(t, try b.get1(data.un_op), if (tag == .floor) 1 else if (tag == .ceil) 2 else 3)});
            },
            .neg, .neg_optimized => {
                const t = try b.one(cg.typeOf(data.un_op));
                if (t.isVec()) return no("vector negation");
                try b.set(i, &.{try b.un(.fneg, t, try b.get1(data.un_op))});
            },
            .abs => {
                const ty = cg.typeOf(data.ty_op.operand);
                if (b.wide(ty)) {
                    const x = try b.pair(data.ty_op.operand);
                    return b.set(i, &try b.selWide(try b.negative(x), try b.negWide(x), x));
                }
                const t = try b.one(ty);
                if (t.isVec()) return no("vector absolute value");
                const x = try b.get1(data.ty_op.operand);
                if (t.isFloat()) return b.set(i, &.{try b.un(.fabs, t, x)});
                const neg = try b.un(.neg, t, x);
                try b.set(i, &.{try b.sel(t, try b.cmp(.slt, t, x, try b.con(t, 0)), neg, x)});
            },
            .cmp_lt, .cmp_lt_optimized => try b.compare(i, .lt),
            .cmp_lte, .cmp_lte_optimized => try b.compare(i, .lte),
            .cmp_eq, .cmp_eq_optimized => try b.compare(i, .eq),
            .cmp_gte, .cmp_gte_optimized => try b.compare(i, .gte),
            .cmp_gt, .cmp_gt_optimized => try b.compare(i, .gt),
            .cmp_neq, .cmp_neq_optimized => try b.compare(i, .neq),
            .cond_br => {
                const x = cg.air.unwrapCondBr(i);
                const t = try b.newBlock();
                const e = try b.newBlock();
                const h = x.branch_hints;
                const rare = h.true == .unlikely or h.true == .cold or h.false == .likely;
                const usual = h.true == .likely or h.false == .unlikely or h.false == .cold;
                try b.branch(try b.get1(x.condition), t, e, if (rare) 1 else if (usual) 2 else 0);
                b.enter(t);
                try b.body(x.then_body);
                b.enter(e);
                try b.body(x.else_body);
                b.done = true;
            },
            .@"try", .try_cold => {
                const x = cg.air.unwrapTry(i);
                const e = try b.errPart(x.error_union);
                const bad = try b.newBlock();
                const ok = try b.newBlock();
                try b.branch(try b.cmp(.ne, e.t, e.v, try b.con(e.t, 0)), bad, ok, 1);
                b.enter(bad);
                try b.body(x.else_body);
                b.enter(ok);
                const ty = cg.typeOf(x.error_union);
                const p = ty.errorUnionPayload(zcu);
                try b.sub(i, ty, try b.get(x.error_union), p, 0, codegen.errUnionPayloadOffset(p, zcu));
            },
            .try_ptr, .try_ptr_cold => {
                const x = cg.air.unwrapTryPtr(i);
                const ty = cg.typeOf(x.error_union_ptr).childType(zcu);
                const p = ty.errorUnionPayload(zcu);
                const et = try b.one(ty.errorUnionSet(zcu));
                const at = try b.get1(x.error_union_ptr);
                const e = try b.load(et, at, @intCast(codegen.errUnionErrorOffset(p, zcu)));
                const bad = try b.newBlock();
                const ok = try b.newBlock();
                try b.branch(try b.cmp(.ne, et, e, try b.con(et, 0)), bad, ok, 1);
                b.enter(bad);
                try b.body(x.else_body);
                b.enter(ok);
                try b.set(i, &.{try b.plus(at, @intCast(codegen.errUnionPayloadOffset(p, zcu)))});
            },
            .dbg_stmt => if (b.inlined == 0) {
                b.loc = ((@as(u32, @min(data.dbg_stmt.line, (1 << 20) - 2)) + 1) << 12) | @min(data.dbg_stmt.column, 4095);
            },
            .dbg_empty_stmt, .dbg_var_ptr, .dbg_var_val, .dbg_arg_inline, .prefetch => {},
            .is_null => try b.isNull(i, data.un_op, false, .eq),
            .is_non_null => try b.isNull(i, data.un_op, false, .ne),
            .is_null_ptr => try b.isNull(i, data.un_op, true, .eq),
            .is_non_null_ptr => try b.isNull(i, data.un_op, true, .ne),
            .is_err, .is_non_err => {
                const e = try b.errPart(data.un_op);
                try b.set(i, &.{try b.cmp(if (tag == .is_err) .ne else .eq, e.t, e.v, try b.con(e.t, 0))});
            },
            .is_err_ptr, .is_non_err_ptr => {
                const ty = cg.typeOf(data.un_op).childType(zcu);
                const et = try b.one(ty.errorUnionSet(zcu));
                const e = try b.load(et, try b.get1(data.un_op), @intCast(codegen.errUnionErrorOffset(ty.errorUnionPayload(zcu), zcu)));
                try b.set(i, &.{try b.cmp(if (tag == .is_err_ptr) .ne else .eq, et, e, try b.con(et, 0))});
            },
            .load => {
                const pty = cg.typeOf(data.ty_op.operand);
                try b.plainPointer(pty);
                if (!data.ty_op.ty.hasRuntimeBits(zcu)) return b.set(i, &.{});
                try b.set(i, try b.read(data.ty_op.ty, try b.get1(data.ty_op.operand), 0, pty.isVolatilePtr(zcu)));
            },
            .store, .store_safe => {
                try b.set(i, &.{});
                const pty = cg.typeOf(data.bin_op.lhs);
                try b.plainPointer(pty);
                const ty = cg.typeOf(data.bin_op.rhs);
                if (!ty.hasRuntimeBits(zcu)) return;
                const p = try b.get1(data.bin_op.lhs);
                if (b.isUndef(data.bin_op.rhs)) {
                    if (tag == .store_safe) _ = try b.libcall("memset", &.{ p, try b.con(.i32, 0xaa), try b.con(.i64, @intCast(ty.abiSize(zcu))) });
                    return;
                }
                try b.write(ty, p, 0, try b.get(data.bin_op.rhs), pty.isVolatilePtr(zcu));
            },
            .ret => try b.finish(cg.typeOf(data.un_op), try b.get(data.un_op), none),
            .ret_safe => {
                const ty = cg.typeOf(data.un_op);
                if (!b.isUndef(data.un_op) or !ty.hasRuntimeBits(zcu)) return b.finish(ty, try b.get(data.un_op), none);
                // Seen as such by whoever reads it.
                const p = if (b.ret_ptr != none) b.ret_ptr else try b.slotAddr(try b.slotFor(ty.abiSize(zcu), b.tyAlign(ty)));
                _ = try b.libcall("memset", &.{ p, try b.con(.i32, 0xaa), try b.con(.i64, @intCast(ty.abiSize(zcu))) });
                try b.finish(ty, &.{}, p);
            },
            .ret_load => try b.finish(cg.typeOf(data.un_op).childType(zcu), &.{}, try b.get1(data.un_op)),
            .fptrunc, .fpext => {
                const from = cg.typeOf(data.ty_op.operand);
                const t = try b.one(data.ty_op.ty);
                const ft = try b.one(from);
                if (t.isVec() or ft == t) return no("float cast");
                try b.set(i, &.{try b.conv(if (tag == .fptrunc) .fptrunc else .fpext, t, ft, try b.get1(data.ty_op.operand))});
            },
            .int_cast => try b.intCast(i, false),
            .trunc => try b.intCast(i, true),
            .optional_payload => {
                const ty = cg.typeOf(data.ty_op.operand);
                try b.sub(i, ty, try b.get(data.ty_op.operand), ty.optionalChild(zcu), 0, 0);
            },
            .optional_payload_ptr => try b.set(i, &.{try b.get1(data.ty_op.operand)}),
            .optional_payload_ptr_set => {
                const p = try b.get1(data.ty_op.operand);
                const ty = cg.typeOf(data.ty_op.operand).childType(zcu);
                if (!ty.optionalReprIsPayload(zcu)) try b.store(.i8, p, @intCast(ty.optionalChild(zcu).abiSize(zcu)), try b.con(.i8, 1));
                try b.set(i, &.{p});
            },
            .wrap_optional => {
                const to = data.ty_op.ty;
                const from = cg.typeOf(data.ty_op.operand);
                const x = try b.get(data.ty_op.operand);
                const fl = b.flat(to) orelse {
                    const p = try b.slotAddr(try b.slotFor(to.abiSize(zcu), b.tyAlign(to)));
                    try b.write(from, p, 0, x, false);
                    if (!to.optionalReprIsPayload(zcu)) try b.store(.i8, p, @intCast(from.abiSize(zcu)), try b.con(.i8, 1));
                    return b.set(i, &.{p});
                };
                var r: [Flat.max]V = undefined;
                @memcpy(r[0..x.len], x);
                if (fl.n > x.len) r[x.len] = try b.con(.i8, 1);
                try b.set(i, r[0..fl.n]);
            },
            .unwrap_errunion_payload => {
                const ty = cg.typeOf(data.ty_op.operand);
                const p = ty.errorUnionPayload(zcu);
                try b.sub(i, ty, try b.get(data.ty_op.operand), p, 0, codegen.errUnionPayloadOffset(p, zcu));
            },
            .unwrap_errunion_err => try b.set(i, &.{(try b.errPart(data.ty_op.operand)).v}),
            .unwrap_errunion_payload_ptr => {
                const p = cg.typeOf(data.ty_op.operand).childType(zcu).errorUnionPayload(zcu);
                try b.set(i, &.{try b.plus(try b.get1(data.ty_op.operand), @intCast(codegen.errUnionPayloadOffset(p, zcu)))});
            },
            .unwrap_errunion_err_ptr => {
                const ty = cg.typeOf(data.ty_op.operand).childType(zcu);
                const et = try b.one(ty.errorUnionSet(zcu));
                try b.set(i, &.{try b.load(et, try b.get1(data.ty_op.operand), @intCast(codegen.errUnionErrorOffset(ty.errorUnionPayload(zcu), zcu)))});
            },
            .errunion_payload_ptr_set => {
                const ty = cg.typeOf(data.ty_op.operand).childType(zcu);
                const p = ty.errorUnionPayload(zcu);
                const et = try b.one(ty.errorUnionSet(zcu));
                const at = try b.get1(data.ty_op.operand);
                try b.store(et, at, @intCast(codegen.errUnionErrorOffset(p, zcu)), try b.con(et, 0));
                try b.set(i, &.{try b.plus(at, @intCast(codegen.errUnionPayloadOffset(p, zcu)))});
            },
            .wrap_errunion_payload, .wrap_errunion_err => {
                const to = data.ty_op.ty;
                const p = to.errorUnionPayload(zcu);
                const et = try b.one(to.errorUnionSet(zcu));
                const x = try b.get(data.ty_op.operand);
                const good = tag == .wrap_errunion_payload;
                const e = if (good) try b.con(et, 0) else x[0];
                const fl = b.flat(to) orelse {
                    const m = try b.slotAddr(try b.slotFor(to.abiSize(zcu), b.tyAlign(to)));
                    if (good) try b.write(p, m, @intCast(codegen.errUnionPayloadOffset(p, zcu)), x, false);
                    try b.store(et, m, @intCast(codegen.errUnionErrorOffset(p, zcu)), e);
                    return b.set(i, &.{m});
                };
                var r: [Flat.max]V = undefined;
                for (r[0 .. fl.n - 1], fl.ty[0 .. fl.n - 1], 0..) |*y, t, k| y.* = if (good) x[k] else try b.con(t, 0);
                r[fl.n - 1] = e;
                try b.set(i, r[0..fl.n]);
            },
            .struct_field_ptr => {
                const e = cg.air.extraData(Air.StructField, data.ty_pl.payload).data;
                try b.fieldPtr(i, data.ty_pl.ty, e.struct_operand, e.field_index);
            },
            .struct_field_ptr_index_0 => try b.fieldPtr(i, data.ty_op.ty, data.ty_op.operand, 0),
            .struct_field_ptr_index_1 => try b.fieldPtr(i, data.ty_op.ty, data.ty_op.operand, 1),
            .struct_field_ptr_index_2 => try b.fieldPtr(i, data.ty_op.ty, data.ty_op.operand, 2),
            .struct_field_ptr_index_3 => try b.fieldPtr(i, data.ty_op.ty, data.ty_op.operand, 3),
            .agg_field_val => {
                const e = cg.air.extraData(Air.StructField, data.ty_pl.payload).data;
                const ty = cg.typeOf(e.struct_operand);
                const fty = data.ty_pl.ty;
                if (ty.containerLayout(zcu) == .@"bitpack") return no("packed field");
                if (!fty.hasRuntimeBits(zcu)) return b.set(i, &.{});
                var at: usize = 0;
                if (ty.zigTypeTag(zcu) == .@"struct" and b.flat(ty) != null) {
                    for (0..e.field_index) |k| if (!ty.structFieldIsComptime(k, zcu)) {
                        at += b.flat(ty.fieldType(k, zcu)).?.n;
                    };
                }
                try b.sub(i, ty, try b.get(e.struct_operand), fty, at, ty.structFieldOffset(e.field_index, zcu));
            },
            .set_union_tag => {
                try b.set(i, &.{});
                const ty = cg.typeOf(data.bin_op.lhs).childType(zcu);
                const l = ty.unionGetLayout(zcu);
                if (l.tag_size == 0) return;
                const tty = cg.typeOf(data.bin_op.rhs);
                try b.write(tty, try b.get1(data.bin_op.lhs), @intCast(l.tagOffset()), try b.get(data.bin_op.rhs), false);
            },
            .get_union_tag => {
                const ty = cg.typeOf(data.ty_op.operand);
                const l = ty.unionGetLayout(zcu);
                if (l.tag_size == 0) return b.set(i, &.{});
                try b.sub(i, ty, try b.get(data.ty_op.operand), data.ty_op.ty, 0, l.tagOffset());
            },
            .slice => {
                const e = cg.air.extraData(Air.Bin, data.ty_pl.payload).data;
                const p = try b.get1(e.lhs);
                try b.set(i, &.{ p, try b.get1(e.rhs) });
            },
            .slice_len => try b.set(i, &.{(try b.get(data.ty_op.operand))[1]}),
            .slice_ptr => try b.set(i, &.{(try b.get(data.ty_op.operand))[0]}),
            .ptr_slice_len_ptr => try b.set(i, &.{try b.plus(try b.get1(data.ty_op.operand), 8)}),
            .ptr_slice_ptr_ptr => try b.set(i, &.{try b.get1(data.ty_op.operand)}),
            .slice_elem_val, .ptr_elem_val => {
                const pty = cg.typeOf(data.bin_op.lhs);
                const ety = pty.indexableElem(zcu);
                if (!ety.hasRuntimeBits(zcu)) return b.set(i, &.{});
                try b.readElement(i, ety, try b.element(try b.slicePtr(data.bin_op.lhs), data.bin_op.rhs, ety.abiSize(zcu)), pty.isVolatilePtr(zcu));
            },
            .slice_elem_ptr, .ptr_elem_ptr => {
                const e = cg.air.extraData(Air.Bin, data.ty_pl.payload).data;
                const pty = cg.typeOf(e.lhs);
                if (data.ty_pl.ty.ptrInfo(zcu).flags.vector_index != .none) return no("packed pointer");
                const ety = pty.indexableElem(zcu);
                try b.set(i, &.{try b.addrOf(try b.element(try b.slicePtr(e.lhs), e.rhs, ety.abiSize(zcu)))});
            },
            .array_elem_val => {
                const ty = cg.typeOf(data.bin_op.lhs);
                const ety = ty.childType(zcu);
                if (!ety.hasRuntimeBits(zcu)) return b.set(i, &.{});
                const x = try b.get(data.bin_op.lhs);
                if (ty.zigTypeTag(zcu) == .vector) {
                    if (!b.likeArray(ty)) return no("vector element");
                    if (b.vecTy(ty)) |t| if (t.elem().size() >= 4) if (b.f.constOf(try b.get1(data.bin_op.rhs))) |k| return b.set(i, &.{try b.add(.{ .op = .extract, .ty = t.elem(), .from = t, .a = x[0], .imm = k })});
                }
                try b.readElement(i, ety, try b.element(try b.inMemory(ty, x), data.bin_op.rhs, ety.abiSize(zcu)), false);
            },
            .array_to_slice => {
                const p = try b.get1(data.ty_op.operand);
                const n = cg.typeOf(data.ty_op.operand).childType(zcu).arrayLen(zcu);
                try b.set(i, &.{ p, try b.con(.i64, @intCast(n)) });
            },
            .int_from_float, .int_from_float_optimized => {
                const to = data.ty_op.ty;
                const t = try b.one(to);
                const ft = try b.one(cg.typeOf(data.ty_op.operand));
                if (t.isVec()) return no("vector conversion");
                const n = b.num(to);
                const x = try b.get1(data.ty_op.operand);
                if (n.bits == 64 and !n.signed) {
                    // Above 2^63: less that, and the bit put back.
                    const two63 = try b.con(ft, if (ft == .f32) 0x5f000000 else 0x43e0000000000000);
                    const high = try b.add(.{ .op = .fcmp, .ty = ft, .cc = .uge, .a = x, .b = two63 });
                    const lo = try b.conv(.fptosi, .i64, ft, x);
                    const hi = try b.conv(.fptosi, .i64, ft, try b.bin(.fsub, ft, x, two63));
                    return b.set(i, &.{try b.sel(.i64, high, try b.imm(.xor, .i64, hi, std.math.minInt(i64)), lo)});
                }
                const w: Ty = if (n.bits > 32 or (n.bits == 32 and !n.signed)) .i64 else .i32;
                try b.set(i, &.{try b.resize(try b.conv(.fptosi, w, ft, x), w, true, t)});
            },
            .float_from_int => {
                const from = cg.typeOf(data.ty_op.operand);
                const t = try b.one(data.ty_op.ty);
                const ft = try b.one(from);
                if (t.isVec()) return no("vector conversion");
                const n = b.num(from);
                const x = try b.get1(data.ty_op.operand);
                if (n.bits == 64 and !n.signed) {
                    const half = try b.bin(.@"or", .i64, try b.imm(.shr, .i64, x, 1), try b.imm(.@"and", .i64, x, 1));
                    const h = try b.conv(.sitofp, t, .i64, half);
                    const lo = try b.conv(.sitofp, t, .i64, x);
                    return b.set(i, &.{try b.sel(t, try b.cmp(.slt, .i64, x, try b.con(.i64, 0)), try b.bin(.fadd, t, h, h), lo)});
                }
                const w: Ty = if (n.bits > 32 or (n.bits == 32 and !n.signed)) .i64 else .i32;
                try b.set(i, &.{try b.conv(.sitofp, t, w, try b.resize(x, ft, n.signed, w))});
            },
            .reduce, .reduce_optimized => {
                const ty = cg.typeOf(data.reduce.operand);
                const t = try b.one(ty);
                if (!t.isVec() or t.elem().size() < 4) return no("reduction");
                const e = t.elem();
                const op: ir.Op = switch (data.reduce.operation) {
                    .Add => if (t.isFloat()) .fadd else .add,
                    .Mul => if (t.isFloat()) .fmul else .mul,
                    .And => .@"and",
                    .Or => .@"or",
                    .Xor => .xor,
                    else => return no("reduction"),
                };
                const x = try b.get1(data.reduce.operand);
                var r: V = none;
                for (0..t.lanes()) |k| {
                    const y = try b.add(.{ .op = .extract, .ty = e, .from = t, .a = x, .imm = @intCast(k) });
                    r = if (r == none) y else try b.bin(op, e, r, y);
                }
                try b.set(i, &.{r});
            },
            .splat => {
                const t = try b.one(data.ty_op.ty);
                if (!t.isVec()) return no("splat");
                if (t.elem().size() < 4 and !cg.hasFeature(.avx2)) return no("splat");
                try b.set(i, &.{try b.add(.{ .op = .splat, .ty = t, .from = t.elem(), .a = try b.get1(data.ty_op.operand) })});
            },
            .select => {
                const e = cg.air.extraData(Air.Bin, data.pl_op.payload).data;
                const c = cg.typeOf(data.pl_op.operand);
                if (c.zigTypeTag(zcu) != .bool) return no("vector select");
                const t = try b.one(cg.typeOf(e.lhs));
                try b.set(i, &.{try b.sel(t, try b.get1(data.pl_op.operand), try b.get1(e.lhs), try b.get1(e.rhs))});
            },
            .memset => try b.setMemory(i, false),
            .memset_safe => try b.setMemory(i, true),
            .memcpy, .memmove => {
                try b.set(i, &.{});
                const size = cg.typeOf(data.bin_op.rhs).indexableElem(zcu).abiSize(zcu);
                if (size == 0) return;
                const to = try b.slicePtr(data.bin_op.lhs);
                const from = try b.slicePtr(data.bin_op.rhs);
                const lref = if (cg.typeOf(data.bin_op.lhs).isSlice(zcu) or cg.typeOf(data.bin_op.lhs).ptrSize(zcu) == .one) data.bin_op.lhs else data.bin_op.rhs;
                const n = try b.byteLen(lref, size);
                if (b.f.constOf(n)) |k| if (k <= 128) return b.copy(to, 0, from, 0, @intCast(k));
                _ = try b.libcall(if (tag == .memcpy) "memcpy" else "memmove", &.{ to, from, n });
            },
            .aggregate_init => {
                const ty = data.ty_pl.ty;
                if (!ty.hasRuntimeBits(zcu)) return b.set(i, &.{});
                const n: usize = @intCast(ty.arrayLen(zcu));
                const elems: []const Air.Inst.Ref = @ptrCast(cg.air.extra.items[data.ty_pl.payload..][0..n]);
                if (ty.zigTypeTag(zcu) == .@"struct" and ty.containerLayout(zcu) != .@"bitpack") {
                    if (b.flat(ty) != null) {
                        var r: [Flat.max]V = undefined;
                        var k: usize = 0;
                        for (elems, 0..) |e, j| {
                            if (ty.structFieldIsComptime(j, zcu)) continue;
                            if (!cg.typeOf(e).hasRuntimeBits(zcu)) continue;
                            const x = try b.get(e);
                            @memcpy(r[k..][0..x.len], x);
                            k += x.len;
                        }
                        return b.set(i, r[0..k]);
                    }
                    const p = try b.slotAddr(try b.slotFor(ty.abiSize(zcu), b.tyAlign(ty)));
                    for (elems, 0..) |e, j| {
                        if (ty.structFieldIsComptime(j, zcu) or b.isUndef(e)) continue;
                        const ety = cg.typeOf(e);
                        if (!ety.hasRuntimeBits(zcu)) continue;
                        try b.write(ety, p, @intCast(ty.structFieldOffset(j, zcu)), try b.get(e), false);
                    }
                    return b.set(i, &.{p});
                }
                switch (ty.zigTypeTag(zcu)) {
                    .array => {},
                    .vector => if (!b.likeArray(ty)) return no("vector"),
                    else => return no("packed value"),
                }
                const ety = ty.childType(zcu);
                const size = ety.abiSize(zcu);
                const p = try b.slotAddr(try b.slotFor(ty.abiSize(zcu), b.tyAlign(ty)));
                for (elems, 0..) |e, j| if (!b.isUndef(e)) try b.write(ety, p, @intCast(j * size), try b.get(e), false);
                if (ty.zigTypeTag(zcu) == .vector) return b.set(i, try b.read(ty, p, 0, false));
                if (ty.sentinel(zcu)) |x| try b.write(ety, p, @intCast(n * size), try b.constant(x, ety), false);
                try b.set(i, &.{p});
            },
            .union_init => {
                const e = cg.air.extraData(Air.UnionInit, data.ty_pl.payload).data;
                const ty = data.ty_pl.ty;
                if (ty.containerLayout(zcu) == .@"bitpack") return no("packed union");
                const l = ty.unionGetLayout(zcu);
                const tag_ty = ty.unionTagTypeRuntime(zcu);
                const t = if (l.tag_size > 0) try b.constant(try cg.pt.enumValueFieldIndex(tag_ty.?, e.field_index), tag_ty.?) else &.{};
                if (b.flat(ty) != null) return b.set(i, t);
                const p = try b.slotAddr(try b.slotFor(ty.abiSize(zcu), b.tyAlign(ty)));
                if (l.tag_size > 0) try b.write(tag_ty.?, p, @intCast(l.tagOffset()), t, false);
                const x = cg.typeOf(e.init);
                if (x.hasRuntimeBits(zcu) and !b.isUndef(e.init)) try b.write(x, p, @intCast(l.payloadOffset()), try b.get(e.init), false);
                try b.set(i, &.{p});
            },
            .mul_add => {
                const e = cg.air.extraData(Air.Bin, data.pl_op.payload).data;
                const t = try b.one(cg.typeOf(e.lhs));
                if (!cg.hasFeature(.fma)) return no("fused multiplication");
                try b.set(i, &.{try b.add(.{ .op = .fma, .ty = t, .a = try b.get1(e.lhs), .b = try b.get1(e.rhs), .c = try b.get1(data.pl_op.operand) })});
            },
            .field_parent_ptr => {
                const e = cg.air.extraData(Air.FieldParentPtr, data.ty_pl.payload).data;
                const off = codegen.fieldOffset(data.ty_pl.ty, cg.typeOf(e.field_ptr), e.field_index, zcu);
                try b.set(i, &.{try b.plus(try b.get1(e.field_ptr), -@as(i64, @intCast(off)))});
            },
            .runtime_nav_ptr => {
                const nav = zcu.intern_pool.getNav(data.ty_nav.nav);
                if (nav.resolved.?.@"threadlocal" and zcu.comp.config.any_non_single_threaded) return b.set(i, &.{try b.threadLocal(data.ty_nav.nav)});
                try b.set(i, &.{try b.symbol(.{ .nav = data.ty_nav.nav }, 0)});
            },
            else => return no(@tagName(tag)),
        }
    }
};

/// Machine instructions to Mir.
const Sink = struct {
    cg: *CodeGen,
    syms: []const Sym,
    labels: []u32,
    fix: []Fix,
    nfix: usize = 0,
    avx: bool,
    avx2: bool,
    line: struct { line: u32, column: u32 },
    frame: emit.Frame = undefined,
    loc: u32 = 0,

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
        try cg.asmRegister(.{ ._, .push }, .rbp);
        try cg.asmPseudoImmediate(.pseudo_cfi_adjust_cfa_offset_i_s, .s(8));
        try cg.asmPseudoRegisterImmediate(.pseudo_cfi_rel_offset_ri_s, .rbp, .s(0));
        try cg.asmRegisterRegister(.{ ._, .mov }, .rbp, .rsp);
        try cg.asmPseudoRegister(.pseudo_cfi_def_cfa_register_r, .rbp);
        for (0..16) |n| if ((fr.saved_gp >> @intCast(n)) & 1 != 0) try cg.asmRegister(.{ ._, .push }, r(@intCast(n), .i64));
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
    pub fn label(s: *Sink, b: B) !void {
        s.labels[b] = @intCast(s.cg.mir_instructions.len);
    }
    fn jump(s: *Sink, i: Mir.Inst.Index, to: B) !void {
        if (s.nfix == s.fix.len) return error.NoSpace;
        s.fix[s.nfix] = .{ .inst = i, .to = to };
        s.nfix += 1;
    }
    fn patch(s: *Sink) !void {
        // A block that is never reached may be empty and last: jumps want an instruction.
        const end = s.cg.mir_instructions.len;
        for (s.fix[0..s.nfix]) |x| if (s.labels[x.to] == end) {
            try s.cg.asmOpOnly(.{ ._2, .ud });
            break;
        };
        const data = s.cg.mir_instructions.items(.data);
        for (s.fix[0..s.nfix]) |x| data[x.inst].inst.inst = s.labels[x.to];
    }

    pub fn inst(s: *Sink, m: emit.M) !void {
        const cg = s.cg;
        if (m.loc != s.loc and m.loc != 0 and !cg.mod.strip) {
            s.loc = m.loc;
            _ = try cg.addInst(.{ .tag = .pseudo, .ops = .pseudo_dbg_line_stmt_line_column, .data = .{ .line_column = .{ .line = (m.loc >> 12) - 1, .column = m.loc & 4095 } } });
        }
        const ty = m.ty;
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
                    .name, .tls, .lazy_code => return error.Unsupported,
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
            .call_sym => switch (s.syms[m.aux]) {
                .nav => |x| try cg.asmImmediate(.{ ._, .call }, .{ .nav = .{ .index = x } }),
                .name => |x| try cg.asmImmediate(.{ ._, .call }, .{ .extern_func = try cg.addString(x) }),
                .tls => |x| try cg.asmRegisterMemory(.{ ._, .lea }, .rax, .{ .base = .{ .nav = x }, .mod = .{ .rm = .{ .size = .qword } } }),
                .lazy_code => |x| try cg.asmImmediate(.{ ._, .call }, .{ .lazy_sym = .{ .kind = .code, .ty = x } }),
                .uav, .lazy => return error.Unsupported,
            },
            .call_reg => try cg.asmRegister(.{ ._, .call }, r(m.a, .i64)),
            .ret => {
                if (!cg.mod.strip) _ = try cg.addInst(.{ .tag = .pseudo, .ops = .pseudo_dbg_epilogue_begin_line_column, .data = .{ .line_column = .{ .line = s.line.line, .column = s.line.column } } });
                s.loc = 0;
                const n: i32 = @popCount(s.frame.saved_gp);
                if (s.frame.realign != 0 or s.frame.size != 0) {
                    if (n == 0) try cg.asmRegisterRegister(.{ ._, .mov }, .rsp, .rbp) else try cg.asmRegisterMemory(.{ ._, .lea }, .rsp, .{ .base = .{ .reg = .rbp }, .mod = .{ .rm = .{ .size = .qword, .disp = -8 * n } } });
                }
                var k: u8 = 16;
                while (k > 0) {
                    k -= 1;
                    if ((s.frame.saved_gp >> @intCast(k)) & 1 != 0) try cg.asmRegister(.{ ._, .pop }, r(k, .i64));
                }
                try cg.asmRegister(.{ ._, .pop }, .rbp);
                try cg.asmPseudoRegisterImmediate(.pseudo_cfi_def_cfa_ri_s, .rsp, .s(8));
                try cg.asmOpOnly(.{ ._, .ret });
                // Code of other blocks may follow: the frame is there again.
                try cg.asmPseudoRegisterImmediate(.pseudo_cfi_def_cfa_ri_s, .rbp, .s(16));
            },
            .ud2 => try cg.asmOpOnly(.{ ._2, .ud }),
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
            .fma213 => try cg.asmRegisterRegisterRegister(s.fl(.fmadd213, ty), r(m.d, ty), r(m.a, ty), r(m.b.reg, ty)),
            .fcmp => try s.rx(s.fl(.ucomi, ty), r(m.a, ty), m.b, ty),
            .cvt_int_float => {
                const x = r(m.b.reg, m.from);
                if (s.avx) try cg.asmRegisterRegisterRegister(s.fl(.cvtsi2, ty), r(m.d, ty), r(m.d, ty), x) else try cg.asmRegisterRegister(s.fl(.cvtsi2, ty), r(m.d, ty), x);
            },
            .cvt_float_int => try cg.asmRegisterRegister(if (m.from == .f32)
                (if (s.avx) .{ .v_, .cvttss2si } else .{ ._, .cvttss2si })
            else if (s.avx) .{ .v_, .cvttsd2si } else .{ ._, .cvttsd2si }, r(m.d, ty), r(m.b.reg, m.from)),
            .cvt_float => {
                const x = r(m.b.reg, m.from);
                const tag = if (ty == .f64) s.fl(.cvtss2, .f64) else s.fl(.cvtsd2, .f32);
                if (s.avx) try cg.asmRegisterRegisterRegister(tag, r(m.d, ty), x, x) else try cg.asmRegisterRegister(tag, r(m.d, ty), x);
            },
            .vadd => try s.three(s.ints(.add, ty), &m),
            .vsub => try s.three(s.ints(.sub, ty), &m),
            .vmul => try s.three(s.ints(.mull, ty), &m),
            .vand => try s.three(if (s.avx) .{ .vp_, .@"and" } else .{ .p_, .@"and" }, &m),
            .vor => try s.three(if (s.avx) .{ .vp_, .@"or" } else .{ .p_, .@"or" }, &m),
            .vxor => try s.three(if (s.avx) .{ .vp_, .xor } else .{ .p_, .xor }, &m),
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
            .vshl, .vshr, .vsar => return error.Unsupported,
        }
    }
};
