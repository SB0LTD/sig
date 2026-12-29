//! Release builds without LLVM: a function's AIR in the form of zpm's optimizer (`sig_opt`),
//! for every processor that has one. The backend gives what depends on the processor through
//! `Ctx` and writes the machine code (x86_64/opt.sig, aarch64/opt.sig).
//!
//! What cannot be translated is refused (`error.Unsupported`); such a function then goes the
//! usual way through the backend. Nothing of a refused attempt remains.

const std = @import("std");
const assert = std.safety.assert;
const opt = @import("sig_opt");
const codegen = @import("../codegen.sig");
const Air = @import("../Air.sig");
const Zcu = @import("../Zcu.sig");
const Module = @import("../Module.sig");
const InternPool = @import("../InternPool.sig");
const Type = @import("../Type.sig");
const Value = @import("../Value.sig");
const X86 = @import("x86_64/opt.sig");
const Arm = @import("aarch64/opt.sig");
const log = std.log.scoped(.opt);

const ir = opt.ir;
const Ty = ir.Ty;
const V = ir.V;
const B = ir.B;
const none = ir.none;

pub const Error = ir.Error || std.mem.Allocator.Error;

/// What the translation has to know of the function and the processor.
pub const Ctx = struct {
    gpa: std.mem.Allocator,
    pt: Zcu.PerThread,
    air: Air,
    liveness: Air.Liveness,
    mod: *const Module,
    target: *const std.Target,
    fn_type: Type,
    can: Can,
    arch: Arch,

    /// What takes one or two instructions.
    pub const Can = bitpack struct {
        /// Vectors of 32 bytes.
        wide: bool = false,
        /// Products of vectors of 32-bit integers.
        mul32: bool = false,
        /// The same value in all of many small lanes.
        small: bool = false,
        round: bool = false,
        fma: bool = false,
        /// Bit counts, right for zero too.
        clz: bool = false,
        ctz: bool = false,
        popcnt: bool = false,
    };
    pub const Arch = union(enum) { x86_64: X86.Abi, aarch64: *Arm.Abi };

    fn typeOf(cx: *const Ctx, ref: Air.Inst.Ref) Type {
        return cx.air.typeOf(ref, &cx.pt.zcu.intern_pool);
    }
    fn typeOfIndex(cx: *const Ctx, i: Air.Inst.Index) Type {
        return cx.air.typeOfIndex(i, &cx.pt.zcu.intern_pool);
    }
};

/// Where a convention puts everything.
pub const Conv = struct {
    /// null: takes no place.
    args: [48]?Passed = @splat(null),
    ret: Ret = .{ .value = .{} },
    stack: u32 = 0,
    stack_align: u32 = 1,

    pub const Ret = union(enum) {
        value: Passed,
        /// In memory: where its address comes in, and where the callee gives it back.
        memory: struct { in: u32, out: u32 = none },
    };
};
pub const Passed = struct {
    pieces: Pieces = .{},
    /// The one piece is the address of the value.
    by_ref: bool = false,
    /// Small integers fill 32 bits.
    extend: bool = false,
};
/// How a function of the library is called; `second`: where the upper half of its result is.
pub const Library = struct { cc: std.lang.CallingConvention.Tag, second: u8, stack: u32 };
/// What a call may change.
pub const Clobbers = struct { gp: u32, sse: u32 };
pub const Piece = struct { loc: u32, off: u32, ty: Ty };
pub const Pieces = struct {
    p: [40]Piece = undefined,
    n: usize = 0,
    pub fn add(x: *Pieces, loc: u32, off: u64, ty: Ty) Error!void {
        if (x.n == x.p.len) return no("large argument");
        x.p[x.n] = .{ .loc = loc, .off = @intCast(off), .ty = ty };
        x.n += 1;
    }
};

/// Whether functions of this module are optimized at all.
pub fn wants(pt: Zcu.PerThread, mod: *const Module, func: *const InternPool.Key.Func, airs: usize) bool {
    const comp = pt.zcu.comp;
    if (comp.config.any_error_tracing or !Inliner.usable(mod) or airs > 40_000) return false;
    if (comp.environ_map.get("SIG_OPTIMIZER")) |x| if (!wanted(x, pt, func)) return false;
    return true;
}

/// Bytes of memory for each instruction there may be.
const per_inst = 276;

/// Runs `job.attempt(mem, insts)` with more memory until it is enough. Whether it worked.
pub fn drive(cx: *const Ctx, func: *const InternPool.Key.Func, job: anytype) std.mem.Allocator.Error!bool {
    const zcu = cx.pt.zcu;
    const names = zcu.intern_pool.getNav(func.owner_nav).fqn.toSlice(&zcu.intern_pool);
    var insts: u32 = @intCast(cx.air.instructions.len * 6 + 1000);
    if (zcu.inliner != null) insts += Inliner.max_growth;
    for (0..3) |_| {
        const size = @as(usize, insts) * per_inst + (1 << 16);
        const mem = try cx.gpa.alignedAlloc(u8, .@"16", size);
        defer cx.gpa.free(mem);
        job.attempt(mem, insts) catch |e| switch (e) {
            error.OutOfMemory => |x| return x,
            error.NoSpace => {
                insts *= 4;
                continue;
            },
            error.Unsupported => {
                log.debug("not optimized: {s} ({s})", .{ names, why });
                return false;
            },
        };
        log.debug("optimized: {s}", .{names});
        return true;
    }
    log.debug("not optimized: {s} (too large)", .{names});
    return false;
}

/// SIG_OPTIMIZER: `off`, or `a-b`: only functions whose name hashes into that range of 0-999.
fn wanted(x: []const u8, pt: Zcu.PerThread, func: *const InternPool.Key.Func) bool {
    if (std.mem.eql(u8, x, "off")) return false;
    const ip = &pt.zcu.intern_pool;
    const h = std.hash.Wyhash.hash(0, ip.getNav(func.owner_nav).fqn.toSlice(ip)) % 1000;
    const dash = std.mem.indexOfScalar(u8, x, '-') orelse return true;
    const lo = std.fmt.parseInt(u64, x[0..dash], 10) catch return true;
    const hi = std.fmt.parseInt(u64, x[dash + 1 ..], 10) catch return true;
    return h >= lo and h <= hi;
}

pub threadlocal var why: []const u8 = "";
pub fn no(reason: []const u8) error{Unsupported} {
    why = reason;
    return error.Unsupported;
}

/// The function as the optimizer sees it first, with memory for its passes left in `s`.
pub fn start(cg: *const Ctx, s: *ir.Scratch, f: *ir.Func, insts: u32) Error!Build {
    const cc = cg.fn_type.fnCallingConvention(cg.pt.zcu);
    if (!speaks(cg, cc)) return no("calling convention");
    if (cg.pt.zcu.typeToFunc(cg.fn_type).?.is_var_args) return no("variable arguments");
    const airs = cg.air.instructions.len;
    f.* = try .init(s, .{ .insts = insts, .blocks = insts / 4, .extra = insts, .slots = insts / 4 });
    // With and without debug information alike: it must not decide what fits.
    f.places = try s.take(ir.Place, insts);
    f.scopes = try s.take(ir.Scope, insts / 4);
    var b: Build = .{
        .cg = cg,
        .f = f,
        .val = try s.fill(u32, airs, none),
        .target = try s.fill(Build.Target, airs, .{ .block = none, .slot = none }),
        .leaves = try s.take(V, insts),
        .syms = try s.take(Sym, airs + 1024),
        .switches = try s.take(Build.Case, insts / 8),
        .cc = cc,
        .call_align = 8,
    };
    why = "?";
    try b.run();
    return b;
}

fn speaks(cg: *const Ctx, cc: std.lang.CallingConvention.Tag) bool {
    return switch (cc) {
        .auto => true,
        .x86_64_sysv, .x86_64_win => cg.arch == .x86_64,
        .aarch64_aapcs, .aarch64_aapcs_darwin, .aarch64_aapcs_win => cg.arch == .aarch64,
        else => false,
    };
}

/// Small functions, kept to be copied into their callers. The compiler collects every function
/// first (`defer_`), then looks at all of them (`summarize`, on many threads) and only then
/// generates code: what is inlined does not depend on which thread was faster.
pub const Inliner = struct {
    waiting: std.ArrayList(Waiting) = .empty,
    bodies: std.AutoHashMapUnmanaged(InternPool.Nav.Index, *const Kept) = .empty,
    lock: std.Io.Mutex = .init,

    pub const Waiting = struct { func: InternPool.Index, air: Air };
    pub const Kept = struct {
        body: opt.inliner.Body,
        syms: []const Sym,
        /// Instructions left after optimization.
        cost: u32,
        call_align: u32,
        mod: *const Module,

        /// For the backend: `run` with what it knows.
        pub const Job = struct {
            in: *Inliner,
            func: InternPool.Index,
            mem: []align(16) u8,
            insts: u32,
            pub fn run(x: Job, cx: *const Ctx) Error!void {
                return x.in.keep(cx, x.func, x.mem, x.insts);
            }
        };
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
            gpa.free(k.*.body.places);
            gpa.free(k.*.body.scopes);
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
        const target = &mod.resolved_target.result;
        const insts: u32 = @intCast(air.instructions.len * 6 + 1000);
        const mem = try gpa.alignedAlloc(u8, .@"16", @as(usize, insts) * per_inst + (1 << 16));
        defer gpa.free(mem);
        const x: Kept.Job = .{ .in = in, .func = func_index, .mem = mem, .insts = insts };
        (switch (target.cpu.arch) {
            .x86_64 => X86.summarize(pt, func_index, air, liveness, x),
            .aarch64 => Arm.summarize(pt, func_index, air, liveness, x),
            else => return,
        }) catch |e| switch (e) {
            error.OutOfMemory => |y| return y,
            error.NoSpace, error.Unsupported => {},
        };
    }
    pub fn keep(in: *Inliner, cg: *const Ctx, func: InternPool.Index, mem: []align(16) u8, insts: u32) Error!void {
        const gpa = cg.gpa;
        var s: ir.Scratch = .{ .mem = mem };
        var f: ir.Func = undefined;
        const b = try start(cg, &s, &f, insts);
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
        const pl = try gpa.dupe(ir.Place, f.places[0..f.np]);
        errdefer gpa.free(pl);
        const sc = try gpa.dupe(ir.Scope, f.scopes[0..f.nsc]);
        errdefer gpa.free(sc);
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
        k.* = .{ .body = .{
            .insts = i,
            .blocks = bl,
            .extra = x,
            .slots = sl,
            .func = if (cg.mod.strip) none else @backingInt(func),
            .places = pl,
            .scopes = sc,
        }, .syms = sy, .cost = cost, .call_align = b.call_align, .mod = cg.mod };
        const io = cg.pt.zcu.comp.io;
        in.lock.lockUncancelable(io);
        defer in.lock.unlock(io);
        try in.bodies.putNoClobber(gpa, cg.pt.zcu.funcInfo(func).owner_nav, k);
    }

    const Call = struct { v: V, depth: u8, again: u8 };

    pub fn run(in: *const Inliner, b: *Build, self: InternPool.Nav.Index, s: *ir.Scratch) Error!void {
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

pub const Sym = union(enum) {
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
pub const Flat = struct {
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

pub const Build = struct {
    cg: *const Ctx,
    f: *ir.Func,
    cur: B = 0,
    done: bool = false,
    /// Where the source is now: `ir.Func.places`.
    loc: u32 = 0,
    /// The function inlined by the front end that it is in: `ir.Func.scopes`.
    scope: u32 = 0,
    /// Those around it without a scope: they stand where they are called.
    inlined: u32 = 0,
    val: []u32,
    target: []Target,
    leaves: []V,
    nleaf: u32 = 0,
    syms: []Sym,
    nsym: u32 = 0,
    switches: []Case,
    nswitch: usize = 0,
    args: [48][]const V = undefined,
    nargs: usize = 0,
    next_arg: usize = 0,
    ret: Conv.Ret = .{ .value = .{} },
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
    pub fn tyAlign(b: *Build, ty: Type) InternPool.Alignment {
        return ty.abiAlignment(b.cg.pt.zcu);
    }
    pub fn tySize(b: *Build, ty: Type) u64 {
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
    pub fn flat(b: *Build, ty: Type) ?Flat {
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
        if (size == 32 and !b.cg.can.wide) return null;
        if (size != 16 and size != 32) return null;
        return Ty.vec(e, @intCast(size));
    }
    /// The one part of a scalar or vector.
    pub fn one(b: *Build, ty: Type) Error!Ty {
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

    /// The pieces of a value of type `ty` that lies on the stack.
    pub fn onStack(b: *Build, ty: Type, at: u32) Error!Pieces {
        const size = b.tySize(ty);
        var r: Pieces = .{};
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
        return r;
    }
    fn convention(b: *Build, info: InternPool.Key.FuncType, call_: bool, out: *Conv) Error!void {
        out.* = .{};
        if (info.param_types.len > out.args.len) return no("many arguments");
        switch (b.cg.arch) {
            .x86_64 => |x| try x.convention(b, info, call_, out),
            .aarch64 => |x| try x.convention(b, info, out),
        }
    }
    /// A value as the pieces want it.
    fn split(b: *Build, ty: Type, x: []const V, ps: *const Pieces, room: []V, extend: bool) Error!void {
        const out = room[0..ps.n];
        if (b.flat(ty)) |fl| {
            const direct = fl.n == ps.n and for (ps.p[0..ps.n], fl.off[0..fl.n], fl.ty[0..fl.n]) |p, o, t| {
                if (p.off != o or p.ty.isSse() != t.isSse() or (t.isSse() and p.ty != t)) break false;
            } else true;
            if (direct) {
                for (x, out, fl.ty[0..fl.n]) |v, *o, t| {
                    o.* = v;
                    if (extend and fl.n == 1 and (t == .i8 or t == .i16)) o.* = try b.resize(v, t, b.num(ty).signed, .i32);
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

    fn emitCall(b: *Build, cc: std.lang.CallingConvention.Tag, sym: u32, reg: V, vals: []const V, locs: []const u32, stack: u32, ret: []const Piece) Error![2]V {
        const n: u32 = @intCast(vals.len);
        const at = try b.f.newExtra(ir.Call.words + 2 * n);
        const c = switch (b.cg.arch) {
            .x86_64 => X86.clobbers(cc),
            .aarch64 => Arm.clobbers(),
        };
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
        const s = try b.symbol(.{ .name = name }, 0);
        const id = b.f.insts[s].aux;
        b.f.remove(s);
        b.call_align = @max(b.call_align, 16);
        var locs: [4]u32 = undefined;
        const c = switch (b.cg.arch) {
            .x86_64 => |x| x.library(locs[0..vals.len]),
            .aarch64 => Arm.library(locs[0..vals.len]),
        };
        const ret = [2]Piece{ .{ .loc = ir.Loc.gp(0), .off = 0, .ty = .i64 }, .{ .loc = ir.Loc.gp(c.second), .off = 8, .ty = .i64 } };
        return b.emitCall(c.cc, id, none, vals, locs[0..vals.len], c.stack, ret[0..if (two) 2 else 1]);
    }

    fn threadLocal(b: *Build, nav: InternPool.Nav.Index) Error!V {
        const s = try b.symbol(.{ .tls = nav }, 0);
        if (b.cg.arch == .aarch64) {
            if (!@import("aarch64.sig").hasLocalExecTls(b.cg.target) or
                b.cg.pt.zcu.intern_pool.getNav(nav).getExtern(&b.cg.pt.zcu.intern_pool) != null)
                return no("thread-local variable");
            return s;
        }
        // The linker finds the variable with rax and rdi, or by a call of the system's convention.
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
        if (b.cg.arch != .x86_64) return no("tag name");
        var locs: [1]u32 = undefined;
        const out = X86.nameRegs(&locs);
        const r = try b.emitCall(.auto, id, none, &.{x}, &locs, 0, &.{
            .{ .loc = out[0], .off = 0, .ty = .i64 },
            .{ .loc = out[1], .off = 8, .ty = .i64 },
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
        if (!speaks(cg, info.cc)) return no("calling convention");
        var cv: Conv = undefined;
        try b.convention(info, true, &cv);
        var vals: [64]V = undefined;
        var locs: [64]u32 = undefined;
        var n: usize = 0;
        const ret_ty: Type = .fromInterned(info.return_type);
        var ret_mem: V = none;
        if (cv.ret == .memory) {
            ret_mem = try b.slotAddr(try b.slotFor(b.tySize(ret_ty), b.tyAlign(ret_ty)));
            vals[0] = ret_mem;
            locs[0] = cv.ret.memory.in;
            n = 1;
        }
        for (c.args, 0..) |a, k| {
            const ty = cg.typeOf(a);
            if (!ty.hasRuntimeBits(zcu)) continue;
            const m = &(cv.args[k] orelse return no("argument place"));
            const ps = &m.pieces;
            if (n + ps.n > vals.len) return no("many arguments");
            if (m.by_ref) {
                const x = try b.get(a);
                if (info.cc != .auto and b.flat(ty) == null) {
                    // Another language's function may write to it.
                    vals[n] = try b.slotAddr(try b.slotFor(b.tySize(ty), b.tyAlign(ty)));
                    try b.copy(vals[n], 0, x[0], 0, b.tySize(ty));
                } else vals[n] = try b.inMemory(ty, x);
            } else try b.split(ty, try b.get(a), ps, vals[n..], m.extend);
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
        b.call_align = @max(b.call_align, cv.stack_align);
        const rp: Pieces = if (ret_mem != none) .{} else cv.ret.value.pieces;
        if (rp.n > 2) return no("return place");
        const r = try b.emitCall(info.cc, sym, target, vals[0..n], locs[0..n], cv.stack, rp.p[0..rp.n]);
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
        if (ty.hasRuntimeBits(zcu)) switch (b.ret) {
            .memory => |m| {
                if (from == none) try b.write(ty, b.ret_ptr, 0, x, false);
                out[0] = b.ret_ptr;
                if (m.out != none) try ps.add(m.out, 0, .i64);
            },
            .value => |*m| {
                ps = m.pieces;
                const y = if (from == none) x else try b.read(ty, from, 0, false);
                try b.split(ty, y, &ps, &out, m.extend);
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
        const info = zcu.typeToFunc(cg.fn_type).?;
        var cv: Conv = undefined;
        try b.convention(info, false, &cv);
        b.ret = cv.ret;
        if (cv.ret == .memory) b.ret_ptr = try b.add(.{ .op = .param, .ty = .i64, .aux = cv.ret.memory.in });
        // All parameters now, as they arrive: their registers are free afterwards.
        const types = info.param_types.get(&zcu.intern_pool);
        var params: [64]V = undefined;
        var n: usize = 0;
        for (cv.args[0..types.len]) |*m| if (m.*) |*x| {
            const ps = &x.pieces;
            if (n + ps.n > params.len) return no("many parameters");
            for (ps.p[0..ps.n], params[n..][0..ps.n]) |p, *v| v.* = try b.add(.{ .op = .param, .ty = p.ty, .aux = p.loc });
            n += ps.n;
        };
        n = 0;
        for (cv.args[0..types.len], types) |*m, pty| if (m.*) |*x| {
            const ty: Type = .fromInterned(pty);
            const vs = params[n..][0..x.pieces.n];
            n += vs.len;
            b.args[b.nargs] = if (!x.by_ref)
                try b.join(ty, vs, &x.pieces)
            else if (b.flat(ty) == null) try b.keep(vs) else try b.read(ty, vs[0], 0, false);
            b.nargs += 1;
        };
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
        if (t.isVec() and (!vectorOp(t, op) or (op == .mul and t.elem() == .i32 and !b.cg.can.mul32))) return no("vector operation");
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
        if (order == .seq_cst and b.cg.arch == .x86_64) {
            _ = try b.add(.{ .op = .swap, .ty = t, .a = p, .c = x, .flags = .{ .ordered = true } });
            return;
        }
        const ordered = order == .release or order == .seq_cst;
        if (ordered) try b.fence(false);
        _ = try b.add(.{ .op = .store, .ty = t, .a = p, .c = x, .flags = .{ .@"volatile" = true, .ordered = ordered } });
    }
    fn strict(order: std.lang.AtomicOrder) bool {
        return order != .unordered and order != .monotonic;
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
        const flags: ir.Flags = .{ .ordered = strict(e.ordering()) };
        if (op == .Xchg) return b.set(i, &.{try b.rebit(try b.add(.{ .op = .swap, .ty = t, .a = p, .c = try b.rebit(x, vt, t), .flags = flags }), t, vt)});
        const n = b.num(ty);
        if (!vt.isFloat() and (op == .Add or op == .Sub)) {
            if (n.bits != t.bits()) return no("odd atomic");
            const y = if (op == .Add) x else try b.un(.neg, t, x);
            return b.set(i, &.{try b.add(.{ .op = .fetchadd, .ty = t, .a = p, .c = y, .flags = flags })});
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
        const was = try b.add(.{ .op = .cas, .ty = t, .a = p, .b = try b.rebit(new, vt, t), .c = old, .flags = flags });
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
        const was = try b.add(.{ .op = .cas, .ty = t, .a = try b.get1(e.ptr), .b = new, .c = want, .flags = .{ .ordered = strict(e.successOrder()) or strict(e.failureOrder()) } });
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
        if (!b.cg.can.round) return no("rounding");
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
            .clz => if (b.cg.can.clz)
                try b.imm(.sub, .i64, try b.un(.clz, .i64, x), 64 - @as(i64, n.bits))
            else
                return no("leading zeros"),
            .ctz => if (n.bits < 64)
                try b.un(.ctz, .i64, try b.imm(.@"or", .i64, x, @bitCast(@as(u64, 1) << @intCast(n.bits))))
            else if (b.cg.can.ctz)
                try b.un(.ctz, .i64, x)
            else
                try b.sel(.i64, try b.cmp(.eq, .i64, x, try b.con(.i64, 0)), try b.con(.i64, 64), try b.un(.ctz, .i64, x)),
            else => if (b.cg.can.popcnt) try b.un(.popcnt, .i64, x) else return no("bit count"),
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
                if (!b.cg.can.clz) return no("leading zeros");
                const low = try b.imm(.add, .i64, try b.un(.clz, .i64, x[0]), 64);
                const all = try b.sel(.i64, try b.cmp(.eq, .i64, hi, zero), low, try b.un(.clz, .i64, hi));
                break :blk try b.imm(.sub, .i64, all, 128 - @as(i64, n.bits));
            },
            .ctz => blk: {
                if (!b.cg.can.ctz) return no("trailing zeros");
                const top = if (n.bits < 128) try b.imm(.@"or", .i64, hi, @bitCast(@as(u64, 1) << @intCast(n.bits - 64))) else hi;
                const high = try b.imm(.add, .i64, try b.un(.ctz, .i64, top), 64);
                break :blk try b.sel(.i64, try b.cmp(.eq, .i64, x[0], zero), high, try b.un(.ctz, .i64, x[0]));
            },
            else => blk: {
                if (!b.cg.can.popcnt) return no("bit count");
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

    /// How far behind the pointer its value lies: one to a vector's element points at the
    /// vector, and its type knows which element.
    fn within(b: *Build, ty: Type) Error!i32 {
        const zcu = b.cg.pt.zcu;
        const info = ty.ptrInfo(zcu);
        const k = switch (info.flags.vector_index) {
            .none => {
                try b.plainPointer(ty);
                return 0;
            },
            else => |x| @backingInt(x),
        };
        if (info.flags.address_space != .generic) return no("address space");
        const child: Type = .fromInterned(info.child);
        if (!b.likeArray(try b.cg.pt.vectorType(.{ .len = info.packed_offset.host_size, .child = info.child }))) return no("packed pointer");
        return @intCast(k * child.abiSize(zcu));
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
                if (b.next_arg == b.nargs) return no("argument place");
                try b.set(i, b.args[b.next_arg]);
                b.next_arg += 1;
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
                const loc = b.loc;
                const scope = b.scope;
                const inner = if (cg.mod.strip or b.inlined > 0) null else b.f.newScope(.{ .parent = scope, .loc = loc, .func = @backingInt(x.func) });
                if (inner) |to| b.scope = to else b.inlined += 1;
                defer {
                    if (inner == null) b.inlined -= 1;
                    b.scope = scope;
                    b.loc = loc;
                }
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
                const ordered = switch (data.atomic_load.order) {
                    .unordered, .monotonic => false,
                    else => true,
                };
                const x = try b.add(.{ .op = .load, .ty = t, .a = try b.get1(data.atomic_load.ptr), .flags = .{ .@"volatile" = true, .ordered = ordered } });
                if (ordered) try b.fence(false);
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
                const at: ir.Place = .{ .line = data.dbg_stmt.line, .column = data.dbg_stmt.column, .scope = b.scope };
                if (b.loc == 0 or !std.meta.eql(b.f.places[b.loc - 1], at)) b.loc = b.f.newPlace(at) orelse b.loc;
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
                const off = try b.within(pty);
                if (!data.ty_op.ty.hasRuntimeBits(zcu)) return b.set(i, &.{});
                try b.set(i, try b.read(data.ty_op.ty, try b.get1(data.ty_op.operand), off, pty.isVolatilePtr(zcu)));
            },
            .store, .store_safe => {
                try b.set(i, &.{});
                const pty = cg.typeOf(data.bin_op.lhs);
                const off = try b.within(pty);
                const ty = cg.typeOf(data.bin_op.rhs);
                if (!ty.hasRuntimeBits(zcu)) return;
                const p = try b.plus(try b.get1(data.bin_op.lhs), off);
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
                if (t.elem().size() < 4 and !cg.can.small) return no("splat");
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
                if (!cg.can.fma) return no("fused multiplication");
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
