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
const link = @import("../../link.sig");
const assembler = @import("../assembler.sig");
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
        .registers = &asm_registers,
    };
}

/// What code for this processor looks like, but for where a `@trap` goes.
fn config(target: *const std.Target) bpf.Config {
    if (link.bpf.solanaVersion(target)) |v| return .sbpf(v);
    var c: bpf.Config = .ebpf(link.bpf.kernelVersion(target) orelse 1);
    c.isa.big = target.cpu.arch.endian() == .big;
    return c;
}

const asm_registers: front.AsmRegisters = .{
    .find = &find,
    .gp = &.{ 1, 2, 3, 4, 5, 0, 6, 7, 8, 9 },
    .memory = true,
};
fn find(name: []const u8) ?u32 {
    if (name.len != 2 or (name[0] != 'r' and name[0] != 'w') or !std.ascii.isDigit(name[1])) return null;
    return ir.Loc.gp(name[1] - '0');
}
const names64 = [10][]const u8{ "r0", "r1", "r2", "r3", "r4", "r5", "r6", "r7", "r8", "r9" };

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

/// r1 to r5 for the first five words, then 8 bytes each in memory: `bpf.Config.stack_args` says
/// where. Where that is a place of the caller's frame, r5 has its address, and only four words are
/// in registers. Results in r0, and r1 for the second word.
pub const Abi = struct {
    const registers = 5;

    pub fn convention(_: Abi, b: *front.Build, info: InternPool.Key.FuncType, out: *front.Conv) Error!void {
        const zcu = b.cg.pt.zcu;
        if (info.is_var_args) return no("variable arguments");
        const extend = info.cc != .auto;
        var next: Next = .{};
        const ret: Type = .fromInterned(info.return_type);
        if (ret.hasRuntimeBits(zcu)) {
            // C gives every struct back in memory.
            const fl0 = if (extend and aggregate(zcu, ret)) null else words(b, ret);
            // Nobody may look at r1 after a call in the kernel.
            const one = b.cg.target.os.tag != .solana and !extend;
            if (if (fl0) |fl| !one or fl.n <= 1 else false) {
                const fl = fl0.?;
                var r: front.Passed = .{ .extend = extend };
                for (fl.off[0..fl.n], fl.ty[0..fl.n], 0..) |o, t, i| try r.pieces.add(ir.Loc.gp(@intCast(i)), o, piece(t));
                out.ret = .{ .value = r };
            } else out.ret = .{ .memory = .{ .in = place(&next) } };
        }
        for (info.param_types.get(&zcu.intern_pool), out.args[0..info.param_types.len]) |t, *o| {
            const ty: Type = .fromInterned(t);
            if (!ty.hasRuntimeBits(zcu)) continue;
            var r: front.Passed = .{ .extend = extend };
            const fl0 = words(b, ty);
            if (extend and aggregate(zcu, ty) and ty.abiSize(zcu) <= 16) {
                // In C its bytes are one or two words, whatever its fields are.
                const fl = fl0 orelse return no("this struct as an argument of a C function");
                for (fl.off[0..fl.n], 0..) |off, k| if (off != 8 * k) return no("this struct as an argument of a C function");
            }
            if (fl0) |fl| {
                for (fl.off[0..fl.n], fl.ty[0..fl.n]) |off, x| try r.pieces.add(place(&next), off, piece(x));
            } else {
                r.by_ref = true;
                try r.pieces.add(place(&next), 0, .i64);
            }
            o.* = r;
        }
        out.stack = 8 * (next.n -| registers);
        out.stack_align = 8;
        if (out.stack != 0 and config(b.cg.target).stack_args == .area) {
            // r5 is taken after all.
            out.stack += 8;
            if (out.ret == .memory) shift(&out.ret.memory.in);
            for (out.args[0..info.param_types.len]) |*o| if (o.*) |*x| {
                for (x.pieces.p[0..x.pieces.n]) |*p| shift(&p.loc);
            };
        }
    }
    fn aggregate(zcu: *Zcu, ty: Type) bool {
        return switch (ty.zigTypeTag(zcu)) {
            .@"struct", .@"union" => ty.containerLayout(zcu) != .@"bitpack",
            else => false,
        };
    }
    const Next = struct { n: u32 = 0 };
    fn shift(at: *u32) void {
        const l: ir.Loc = @bitCast(at.*);
        if (l.kind == .stack) at.* = ir.Loc.stack(l.n + 8) else if (l.n == registers) at.* = ir.Loc.stack(0);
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
    fn place(next: *Next) u32 {
        const k = next.n;
        next.n += 1;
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

/// An `extern fn` without a library is one of the system's functions, if it has the name of one.
fn isSystem(ip: *const InternPool, nav: InternPool.Nav.Index) bool {
    const e = ip.getNav(nav).getExtern(ip) orelse return false;
    return e.lib_name == .none and link.bpf.isSyscall(e.name.toSlice(ip));
}

/// Before a call by name: if it is one of the system's functions, whether it can be called this
/// way, and its arguments as LLVM's way of generating code gives them (`castToSyscallReg`).
/// Solana's own headers have no signed argument under 64 bits, and nothing written about them.
pub fn system(b: *front.Build, nav: InternPool.Nav.Index, info: InternPool.Key.FuncType, cv: *const front.Conv, vals: []ir.V) Error!void {
    const zcu = b.cg.pt.zcu;
    if (b.cg.target.os.tag != .solana or !isSystem(&zcu.intern_pool, nav)) return;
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
        const syms_in = b.syms[0..b.nsym];
        const texts = try gpa.alloc(?Text, syms_in.len);
        @memset(texts, null);
        defer {
            for (texts) |*x| if (x.*) |*t| t.deinit(gpa);
            gpa.free(texts);
        }
        const sizes = try gpa.alloc(u16, syms_in.len);
        defer gpa.free(sizes);
        @memset(sizes, 0xffff);
        for (syms_in, texts, sizes) |x, *t, *n| if (x == .assembly) {
            t.* = try assemble(cx, x.assembly, syms_in);
            n.* = std.math.cast(u16, t.*.?.code.len) orelse return no("long inline assembly");
        };
        front.why = "BPF";
        // Divisions cost what everything costs.
        f.cheap_div = true;
        try opt.optimize(&f, &s, .{ .off = front.passesOff(zcu.comp) });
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
        var conf = config(cx.target);
        conf.why = &front.why;
        if (cx.target.os.tag == .solana) {
            // Before version 3 the loader finds it by its name.
            if (!conf.isa.numbers) conf.trap = .{ .symbol = try b.number(.{ .name = "abort" }) };
        } else conf.trap = if (isProgram(zcu, j.func.owner_nav))
            .exit
        else
            .{ .symbol = try b.number(.{ .name = link.bpf_kernel.throw }) };
        var sink: bpf.Words = .{ .isa = conf.isa, .sizes = sizes, .w = words, .labels = labels, .jumps = jumps, .refs = refs, .lines = lines };
        try bpf.generate(&f, &s, conf, &sink);
        front.why = "a far jump";
        try sink.finish();
        var vars = try debug_vars.collect(cx.gpa, &f, b.vars[0..b.nvar]);
        errdefer vars.deinit(cx.gpa);
        j.out.* = try finish(cx, &f, &sink, b.syms[0..b.nsym], texts, conf.isa);
        j.out.*.?.vars = vars;
    }
};

/// Whether the kernel starts it: what it returns ends the program then.
fn isProgram(zcu: *const Zcu, nav: InternPool.Nav.Index) bool {
    const ip = &zcu.intern_pool;
    const section = ip.getNav(nav).resolved.?.@"linksection".toSlice(ip) orelse return false;
    return !std.mem.startsWith(u8, section, ".text");
}

/// Inline assembly as machine code.
const Text = struct {
    code: []u64,
    relocs: []Fix,
    names: []u8,

    const Fix = struct {
        /// The instruction.
        at: u32,
        kind: Mir.Reloc.Kind,
        addend: i64,
        target: union(enum) {
            /// Of the function's symbols.
            sym: u32,
            /// In `names`.
            name: struct { at: u32, len: u32 },
        },
    };
    fn deinit(t: *Text, gpa: std.mem.Allocator) void {
        gpa.free(t.code);
        gpa.free(t.relocs);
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
    // Without a text it is a barrier for the compiler.
    if (std.mem.trim(u8, x.source, " \t\r\n;").len == 0) return .{ .code = &.{}, .relocs = &.{}, .names = &.{} };
    if (comptime !assembler.have) return no("inline assembly (this compiler was built without zpm's assembler)");
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const operands = try arena.alloc(assembler.lib.inline_asm.Operand, a.places.len);
    var n: usize = 0;
    for (0..2) |inputs| {
        var it = if (inputs == 1) x.iterateInputs() else x.iterateOutputs();
        while (it.next()) |o| : (n += 1) operands[n] = .{ .name = o.name, .value = switch (a.places[n]) {
            .reg => |r| if (r.mem) .{ .mem = .{ .base = names64[number(r.loc)] } } else .{ .reg = names64[number(r.loc)] },
            .imm => |v| .{ .imm = v },
            .sym => |v| .{ .symbol = .{ .name = try arena.print(prefix ++ "{d}", .{v.id}), .addend = v.off } },
        } };
    }
    const target = assembler.targetOf(cx.target) orelse return no("inline assembly");
    var code = assembler.inlined(gpa, x.source, operands[0..n], target, &message) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Refused => return no(message.text()),
    };
    defer code.deinit(gpa);
    const out = &code.out;
    const main: []const u8 = if (out.sections.len == 0) &.{} else out.sections[0].bytes;
    if (main.len % 8 != 0) return no("inline assembly of an odd length");
    const big = cx.target.cpu.arch.endian() == .big;

    var fixes: std.ArrayList(Text.Fix) = .empty;
    defer fixes.deinit(gpa);
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(gpa);
    for (out.relocsOf(0)) |r| {
        if (r.minus != null or r.special != .none or r.offset % 8 != 0) return no("relocation of inline assembly");
        if (r.target != .symbol) return no("inline assembly with an address of its own");
        const y = &out.symbols[r.target.symbol];
        if (y.place != .undefined) return no("inline assembly with an address of its own");
        try fixes.append(gpa, .{
            .at = @intCast(r.offset / 8),
            .kind = switch (r.kind) {
                1 => .lddw,
                10 => .call,
                else => return no("relocation of inline assembly"),
            },
            .addend = r.addend,
            .target = target: {
                if (std.mem.startsWith(u8, y.name, prefix)) if (std.fmt.parseInt(u32, y.name[prefix.len..], 10) catch null) |id| if (id < syms.len) break :target .{ .sym = id };
                const at: u32 = @intCast(names.items.len);
                try names.appendSlice(gpa, y.name);
                break :target .{ .name = .{ .at = at, .len = @intCast(y.name.len) } };
            },
        });
    }
    const words = try gpa.alloc(u64, main.len / 8);
    errdefer gpa.free(words);
    for (words, 0..) |*w, k| w.* = bpf.as.word(main[8 * k ..][0..8].*, big);
    const own = try fixes.toOwnedSlice(gpa);
    errdefer gpa.free(own);
    return .{ .code = words, .relocs = own, .names = try names.toOwnedSlice(gpa) };
}
fn number(loc: u32) u8 {
    return @intCast(@as(ir.Loc, @bitCast(loc)).n);
}

/// The function's own line, also for what was copied into it.
fn placeOf(f: *const ir.Func, loc: u32) ir.Place {
    var p = f.places[loc - 1];
    while (p.scope != 0) {
        const s = &f.scopes[p.scope - 1];
        if (s.loc == 0) break;
        p = f.places[s.loc - 1];
    }
    return p;
}

fn finish(cx: *const front.Ctx, f: *const ir.Func, p: *bpf.Words, syms: []const front.Sym, texts: []const ?Text, isa: bpf.as.Isa) Error!Mir {
    const gpa = cx.gpa;
    const ip = &cx.pt.zcu.intern_pool;
    const solana = cx.target.os.tag == .solana;
    var relocs: std.ArrayList(Mir.Reloc) = .empty;
    defer {
        for (relocs.items) |r| if (r.target == .name) gpa.free(r.target.name);
        relocs.deinit(gpa);
    }
    for (p.refs[0..p.nr]) |r| {
        const sym = syms[r.m.aux];
        const called = r.m.op == .call;
        if (sym == .assembly) {
            const t = &texts[r.m.aux].?;
            @memcpy(p.w[r.at..][0..t.code.len], t.code);
            for (t.relocs) |x| {
                try relocs.ensureUnusedCapacity(gpa, 1);
                relocs.appendAssumeCapacity(.{ .at = r.at + x.at, .kind = x.kind, .addend = x.addend, .target = switch (x.target) {
                    .name => |y| .{ .name = try gpa.dupeSentinel(u8, t.names[y.at..][0..y.len], 0) },
                    .sym => |id| try targetOf(gpa, syms[id], x.kind == .call),
                } });
            }
            continue;
        }
        if (sym == .breakpoint) return no("a breakpoint");
        if (solana and sym == .nav and isSystem(ip, sym.nav)) {
            if (!called) return no("the address of a Solana syscall");
            const name = ip.getNav(sym.nav).getExtern(ip).?.name.toSlice(ip);
            // Before version 3 the loader completes it.
            if (isa.numbers) {
                p.w[r.at] = bpf.as.encode(.{ .op = .syscall, .imm = bpf.as.syscallNumber(name) }, isa) catch return no("a syscall");
                continue;
            }
        }
        try relocs.ensureUnusedCapacity(gpa, 1);
        relocs.appendAssumeCapacity(.{
            .at = r.at,
            .kind = if (called) .call else .lddw,
            .addend = if (called) 0 else r.m.imm,
            .target = try targetOf(gpa, sym, called),
        });
    }
    // Every function has to end with an `exit` or a jump, even where nothing comes back from its
    // last call. (The second word of a lddw is no instruction either.)
    const last: u8 = if (p.n == 0) 0 else @truncate(p.w[p.n - 1]);
    const ends = last == 0x95 or last == 0x05 or (last == 0x06 and isa.v4);
    // The kernel reads on, and wants to know what is in r0.
    const tail: []const u64 = if (ends) &.{} else if (solana) &.{0x95} else &.{ 0xb7, 0x95 };
    const code = try gpa.alloc(u64, p.n + tail.len);
    errdefer gpa.free(code);
    @memcpy(code[0..p.n], p.w[0..p.n]);
    @memcpy(code[p.n..], tail);
    const lines = try gpa.alloc(Mir.Line, p.nl);
    errdefer gpa.free(lines);
    for (lines, p.lines[0..p.nl]) |*to, x| {
        const place = placeOf(f, x.loc);
        to.* = .{ .at = x.at, .line = place.line, .column = place.column };
    }
    return .{ .code = code, .relocs = try relocs.toOwnedSlice(gpa), .lines = lines };
}
fn targetOf(gpa: std.mem.Allocator, sym: front.Sym, called: bool) Error!Mir.Reloc.Target {
    return switch (sym) {
        .nav => |x| .{ .nav = x },
        .uav => |x| if (called) no("call of data") else .{ .uav = x },
        .lazy => |x| if (called) no("call of data") else .{ .lazy = .{ .kind = .const_data, .ty = x } },
        .name => |x| .{ .name = try gpa.dupeSentinel(u8, x, 0) },
        .lazy_code => no("tag name"),
        .tls => no("thread-local variable"),
        .breakpoint => no("a breakpoint"),
        .assembly => no("inline assembly"),
        .cas16 => no("an atomic operation on 128 bits"),
        .count => no("counting for a fuzzer"),
        .guard => no("a guard value"),
        .pause, .prefetch => no("inline assembly"),
    };
}
