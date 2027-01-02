//! 32-bit x86, in every mode of optimization: zpm's optimizer (`sig_opt`) makes the
//! machine code. The translation to its form is ../opt.sig; here is what depends on the
//! processor and its systems: calling conventions, how symbols are reached, inline assembly.
//! There is no other way of generating code for this processor, so what cannot be translated is
//! a compile error (CodeGen.sig).

const std = @import("std");
const shell = @import("../shell.sig");
const opt = @import("sig_opt");
const front = @import("../opt.sig");
const vector_calls = @import("../vector_calls.sig");
const cfront = @import("../../cfront/cfront.sig");
const general_only = @import("../general_only.sig");
const debug_lines = @import("../debug_lines.sig");
const debug_vars = @import("../debug_vars.sig");
const Air = @import("../../Air.sig");
const Zcu = @import("../../Zcu.sig");
const InternPool = @import("../../InternPool.sig");
const Module = @import("../../Module.sig");
const Type = @import("../../Type.sig");
const Value = @import("../../Value.sig");
const link = @import("../../link.sig");
const Mir = @import("Mir.sig");
const build_options = @import("build_options");

const ir = opt.ir;
const x86 = opt.x86_32;
const as = x86.as;
const Loc = ir.Loc;
const Ty = ir.Ty;
const none = ir.none;
const stack_protector = @import("../stack_protector.sig");
const no = front.no;
const Error = front.Error;

/// Whether this compiler was built with zpm's assembler (module `sig_asm`).
const have_assembler = @hasDecl(build_options, "have_assembler") and build_options.have_assembler;

fn context(pt: Zcu.PerThread, mod: *const Module, func_ty: InternPool.Index, air: Air, liveness: Air.Liveness) front.Ctx {
    const cpu = &mod.resolved_target.result.cpu;
    const vectors = !general_only.needed(&mod.resolved_target.result);
    return .{
        .gpa = pt.zcu.gpa,
        .pt = pt,
        .air = air,
        .liveness = liveness,
        .mod = mod,
        .target = &mod.resolved_target.result,
        .fn_type = .fromInterned(func_ty),
        .can = .{
            .vec = vectors,
            .float = vectors,
            .double = vectors,
            .sqrt = vectors,
            .round = vectors and cpu.has(.x86, .sse4_1),
            .popcnt = cpu.has(.x86, .popcnt),
            .clz = cpu.has(.x86, .lzcnt),
            .ctz = cpu.has(.x86, .bmi),
        },
        .arch = .x86,
        .tail = x86.tail,
        .registers = &registers,
        // A register that calls keep: a function that never fails passes it on for nothing.
        .trace = .{ .loc = Loc.gp(as.esi) },
        // C aligns nothing but vectors and `f128` to more than 4 bytes there, and the latter only
        // on some systems, see `convention`.
        .va_list = .{ .kind = .pointer, .max_align = if (wideArgs(&mod.resolved_target.result)) 16 else 4 },
    };
}
/// Whether variable arguments may be vectors and `f128`, which lie at multiples of 16 then.
fn wideArgs(target: *const std.Target) bool {
    return switch (target.os.tag) {
        .windows, .uefi => false,
        else => true,
    };
}

/// The function's code, or null when it cannot be translated: `front.why` says what is in the way.
pub fn generate(pt: Zcu.PerThread, func_index: InternPool.Index, air: *const Air, liveness: Air.Liveness) std.mem.Allocator.Error!?Mir {
    const zcu = pt.zcu;
    const func = zcu.funcInfo(func_index);
    const mod = zcu.navFileScope(func.owner_nav).mod.?;
    if (@import("../code_model.sig").refusal(&mod.resolved_target.result, mod.code_model, zcu.comp.config.pic)) |what| {
        front.why = what;
        return null;
    }
    if (!mod.resolved_target.result.cpu.has(.x86, .sse2) and !general_only.needed(&mod.resolved_target.result)) {
        front.why = "a processor without SSE2";
        return null;
    }
    if (shell.refusal(zcu, &mod.resolved_target.result, func.ty)) |x| {
        front.why = x;
        return null;
    }
    var cx = context(pt, mod, try shell.insideType(pt, &mod.resolved_target.result, func.ty), air.*, liveness);
    cx.func = &func;
    var out: ?Mir = null;
    if (!try front.driveVars(&cx, &func, Job{ .cx = &cx, .func = &func, .out = &out })) return null;
    errdefer out.?.deinit(zcu.gpa);
    try shell.wrap(zcu, mod, func.ty, &out.?);
    return out.?;
}

/// For `front.Inliner`: a function that is not being generated yet.
pub fn summarize(pt: Zcu.PerThread, func_index: InternPool.Index, air: Air, liveness: Air.Liveness, job: front.Inliner.Kept.Job) Error!void {
    const zcu = pt.zcu;
    const func = zcu.funcInfo(func_index);
    const mod = zcu.navFileScope(func.owner_nav).mod.?;
    const cx = context(pt, mod, func.ty, air, liveness);
    return job.run(&cx);
}

// Calling conventions.

const Cc = std.lang.CallingConvention;
const eax = Loc.gp(as.eax);
const edx = Loc.gp(as.edx);
const xmm0 = Loc.sse(0);

pub fn speaks(cc: Cc.Tag) bool {
    return switch (cc) {
        .x86_sysv, .x86_win, .x86_mingw, .x86_stdcall, .x86_fastcall, .x86_thiscall, .x86_thiscall_mingw => true,
        else => false,
    };
}

/// Sig's own: integers up to 32 bits in eax, edx and ecx, floats and vectors in xmm0 to xmm3,
/// the rest on the stack in steps of 4 bytes; what has no simple parts by its address.
const Own = struct {
    const ints = [_]u8{ as.eax, as.edx, as.ecx };
    const floats = 4;
    ni: usize = 0,
    nf: u32 = 0,
    at: u32 = 0,

    fn add(o: *Own, ps: *front.Pieces, off: u64, ty: Ty) Error!void {
        if (ty.isSse()) {
            if (o.nf < floats) {
                try ps.add(Loc.sse(o.nf), off, ty);
                o.nf += 1;
                return;
            }
        } else if (ty.size() <= 4 and o.ni < ints.len) {
            try ps.add(Loc.gp(ints[o.ni]), off, .i32);
            o.ni += 1;
            return;
        }
        try ps.add(Loc.stack(o.at), off, ty);
        o.at += std.mem.alignForward(u32, ty.size(), 4);
    }
    fn back(b: *front.Build, ty: Type) Error!?front.Passed {
        var r: front.Passed = .{};
        const fl = b.flat(ty) orelse return null;
        if (fl.n == 1) {
            const t = fl.ty[0];
            if (t.isSse()) try r.pieces.add(xmm0, fl.off[0], t) else try r.pieces.add(eax, fl.off[0], if (t == .i64) .i64 else .i32);
            return r;
        }
        if (fl.n != 2) return null;
        var gp: u32 = 0;
        var sse: u32 = 0;
        for (fl.off[0..2], fl.ty[0..2]) |off, t| {
            if (t.isSse()) {
                try r.pieces.add(Loc.sse(sse), off, t);
                sse += 1;
            } else if (t.size() <= 4) {
                try r.pieces.add(if (gp == 0) eax else edx, off, .i32);
                gp += 1;
            } else return null;
        }
        return r;
    }
};

/// What differs between the conventions of C compilers.
const Rules = struct {
    /// Registers for integers up to 32 bits.
    ints: []const u8 = &.{},
    /// `regparm`: larger ones and structs may be there too, which is refused.
    more: bool = false,
    /// The function takes its arguments off the stack.
    pops: bool = false,
    /// The caller of a function that gives back a value in memory finds the hidden pointer gone.
    pops_hidden: bool = false,
    /// Structs come back in registers.
    small: enum { never, sizes, sizes_and_floats } = .never,

    fn of(b: *front.Build, cc: Cc) Error!Rules {
        const windows = b.cg.target.os.tag == .windows or b.cg.target.os.tag == .uefi;
        var r: Rules = switch (cc) {
            .x86_sysv => .{ .pops_hidden = true },
            .x86_win => .{ .small = .sizes },
            .x86_mingw => .{ .small = .sizes_and_floats },
            .x86_stdcall => .{ .pops = true, .small = if (!windows) .never else if (b.cg.target.abi.isGnu()) .sizes_and_floats else .sizes },
            .x86_fastcall => .{ .pops = true, .small = .sizes, .ints = &.{ as.ecx, as.edx } },
            .x86_thiscall => .{ .pops = true, .small = .sizes, .ints = &.{as.ecx} },
            .x86_thiscall_mingw => .{ .pops = true, .small = .sizes_and_floats, .ints = &.{as.ecx} },
            else => return no("calling convention"),
        };
        switch (cc) {
            .x86_sysv, .x86_win, .x86_mingw, .x86_stdcall => |o| if (o.register_params != 0) {
                r.ints = Own.ints[0..o.register_params];
                r.more = true;
                r.pops_hidden = false;
            },
            else => {},
        }
        return r;
    }
};

pub fn convention(b: *front.Build, info: InternPool.Key.FuncType, more: []const Type, call_: bool, out: *front.Conv) Error!void {
    const zcu = b.cg.pt.zcu;
    const ip = &zcu.intern_pool;
    const ret: Type = .fromInterned(info.return_type);
    const named = info.param_types.get(ip);
    // A call through a register that an argument may need keeps the address behind the arguments.
    const room: u32 = if (call_) 4 else 0;
    if (info.cc == .auto) {
        var o: Own = .{};
        if (ret.hasRuntimeBits(zcu)) if (try Own.back(b, ret)) |r| {
            out.ret = .{ .value = r };
        } else {
            out.ret = .{ .memory = .{ .in = eax } };
            o.ni = 1;
        };
        for (named, out.args[0..named.len]) |t, *a| {
            const ty: Type = .fromInterned(t);
            if (!ty.hasRuntimeBits(zcu)) continue;
            a.* = .{};
            const m = &a.*.?;
            if (b.flat(ty)) |fl| {
                for (fl.off[0..fl.n], fl.ty[0..fl.n]) |off, p| try o.add(&m.pieces, off, p);
            } else {
                m.by_ref = true;
                try o.add(&m.pieces, 0, .i32);
            }
        }
        out.stack = o.at + room;
        return;
    }
    var r: Rules = try .of(b, info.cc);
    if (info.is_var_args) {
        // All of them are on the stack then.
        r.ints = &.{};
        r.more = false;
    }
    var ni: usize = 0;
    var nv: u32 = 0;
    var at: u32 = 0;
    var hidden = false;
    if (ret.hasRuntimeBits(zcu)) {
        if (try cBack(b, &r, ret)) |x| {
            out.ret = x;
        } else {
            hidden = true;
            out.ret = .{ .memory = .{ .in = Loc.stack(0), .out = eax } };
            if (r.more or info.cc == .x86_thiscall_mingw) {
                out.ret.memory.in = Loc.gp(r.ints[0]);
                ni = 1;
            } else at = 4;
        }
    }
    for (0..named.len + more.len) |k| {
        const ty: Type = if (k < named.len) .fromInterned(named[k]) else more[k - named.len];
        if (!ty.hasRuntimeBits(zcu)) continue;
        out.args[k] = .{ .extend = true };
        const ps = &out.args[k].?.pieces;
        const size = b.tySize(ty);
        const kind = ty.zigTypeTag(zcu);
        if (info.is_var_args and k >= named.len) {
            // `va_arg` goes by the type's own alignment: where that is not what C does, neither
            // side knows what the other means.
            const wide = kind == .vector or (kind == .float and ty.floatBits(b.cg.target) == 128);
            if (wide != (b.tyAlign(ty).toByteUnits().? > 4) and wideArgs(b.cg.target)) return no("alignment of a variable argument");
            if (wide and !wideArgs(b.cg.target)) return no("variable argument of 16 bytes");
        }
        if (kind == .vector) {
            const t = b.one(ty) catch .void;
            // Windows passes the address of a fourth one.
            if (t == .void or (size == 16 and nv == 3 and !info.is_var_args)) {
                if (r.more) return no("a vector of this size in a function with regparm");
                var s = vector_calls.start(b, cAbi(b.cg.target, info.cc), info.is_var_args);
                s.gp = @intCast(ni);
                s.sse = nv;
                s.vectors = nv;
                s.stack = at;
                out.args[k] = try vector_calls.argument(b, ty, &s, k < named.len);
                ni = s.gp;
                nv = s.sse;
                at = s.stack;
                continue;
            }
            if (nv < 3 and !info.is_var_args) {
                try ps.add(Loc.sse(nv), 0, t);
                nv += 1;
                continue;
            }
            at = std.mem.alignForward(u32, at, t.size());
        } else if (kind == .float) {
            if (ty.floatBits(b.cg.target) == 128) at = std.mem.alignForward(u32, at, 16);
        } else if (ni < r.ints.len) {
            if (scalar(b, ty) and size <= 4) {
                try ps.add(Loc.gp(r.ints[ni]), 0, .i32);
                ni += 1;
                continue;
            }
            if (r.more) return no("a large value in the registers of regparm");
        }
        ps.* = try b.onStack(ty, at);
        if (size > 1 << 20) return no("large argument");
        at += @intCast(std.mem.alignForward(u64, size, 4));
    }
    out.stack = at + room;
    // Behind the caller's ebp and the return address.
    if (info.is_var_args) out.va = .{ .stack = 8, .named = at };
    if (r.pops and !info.is_var_args) out.pop = at else if (hidden and r.pops_hidden) out.pop = 4;
}

/// A value C has in one register: an integer, a pointer or what is one of them in memory.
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

fn cAbi(target: *const std.Target, cc: Cc) vector_calls.cabi.Abi {
    return cfront.abiOf(target).with(switch (cc) {
        .x86_fastcall => .fastcall,
        .x86_thiscall, .x86_thiscall_mingw => .thiscall,
        .x86_stdcall => .stdcall,
        else => .cdecl,
    });
}

/// What a struct is that has one float in it and nothing else, also as an array of one.
fn onlyFloat(b: *front.Build, whole: Type) ?Ty {
    const zcu = b.cg.pt.zcu;
    var ty = whole;
    while (true) switch (ty.zigTypeTag(zcu)) {
        .float => {
            if (ty.abiSize(zcu) != whole.abiSize(zcu)) return null;
            return switch (ty.floatBits(b.cg.target)) {
                32 => .f32,
                64 => .f64,
                else => null,
            };
        },
        .array => {
            if (ty.arrayLenIncludingSentinel(zcu) != 1) return null;
            ty = ty.childType(zcu);
        },
        .@"struct", .@"union" => {
            if (ty.containerLayout(zcu) == .@"bitpack") return null;
            const n = if (ty.zigTypeTag(zcu) == .@"union") zcu.typeToUnion(ty).?.field_types.len else ty.structFieldCount(zcu);
            var found: ?Type = null;
            for (0..n) |i| {
                const x = ty.fieldType(i, zcu);
                if (!x.hasRuntimeBits(zcu)) continue;
                if (found != null) return null;
                found = x;
            }
            ty = found orelse return null;
        },
        else => return null,
    };
}

/// Where a C function gives back its result; null: in memory whose address the caller passes.
fn cBack(b: *front.Build, r: *const Rules, ty: Type) Error!?front.Conv.Ret {
    const zcu = b.cg.pt.zcu;
    const target = b.cg.target;
    const size = b.tySize(ty);
    var p: front.Passed = .{ .extend = true };
    switch (ty.zigTypeTag(zcu)) {
        // The integer of its bits.
        .float => if (general_only.needed(target)) switch (ty.floatBits(target)) {
            16, 32 => try p.pieces.add(eax, 0, .i32),
            64 => try p.pieces.add(eax, 0, .i64),
            else => return null,
        } else switch (ty.floatBits(target)) {
            16 => try p.pieces.add(xmm0, 0, .f32),
            32 => try p.pieces.add(x86.top, 0, .f32),
            64 => try p.pieces.add(x86.top, 0, .f64),
            80 => {
                if (std.sig.target.compilerRtFloatAbi(target, 80) != .hard) return null;
                return .{ .memory = .{ .in = x86.top80, .out = x86.top80, .own = true } };
            },
            else => return null,
        },
        .vector => {
            const t = b.one(ty) catch return if (try vector_calls.result(b, ty, cfront.abiOf(target))) |x| .{ .value = x } else null;
            try p.pieces.add(xmm0, 0, t);
        },
        else => if (scalar(b, ty)) {
            if (size > 8) return null;
            try p.pieces.add(eax, 0, if (size > 4) .i64 else .i32);
        } else {
            if (r.small == .never) return null;
            if (r.small == .sizes_and_floats) if (onlyFloat(b, ty)) |x| {
                try p.pieces.add(x86.top, 0, x);
                return .{ .value = p };
            };
            switch (size) {
                1, 2, 4 => try p.pieces.add(eax, 0, .i32),
                8 => try p.pieces.add(eax, 0, .i64),
                else => return null,
            }
        },
    }
    return .{ .value = p };
}

/// The library's functions are C's.
pub fn library(target: *const std.Target, locs: []u32) front.Library {
    for (locs, 0..) |*l, i| l.* = Loc.stack(@intCast(4 * i));
    return .{ .cc = target.cCallingConvention().?, .second = as.edx, .stack = @intCast(4 * locs.len) };
}

pub fn clobbers() front.Clobbers {
    return .{ .gp = (1 << as.eax) | (1 << as.ecx) | (1 << as.edx), .sse = 0xff };
}

/// The function that names an enum's values (`emitLazy`): 8 bytes on the stack, a slice back.
pub const name_places = struct {
    pub const in = Loc.stack(0);
    pub const stack = 8;
    pub const ptr = eax;
    pub const len = edx;
};

/// How the address of a thread-local variable is found; null: not known for this system.
pub fn threadLocal(target: *const std.Target, zcu: *const Zcu, nav: InternPool.Nav.Index) ?as.How {
    if (target.ofmt == .coff) return .tls_fs;
    switch (target.os.tag) {
        .linux, .freebsd, .netbsd, .dragonfly, .illumos => {},
        else => return null,
    }
    const config = &zcu.comp.config;
    // Only the program itself has its variables at a distance from the thread pointer that is known
    // when it starts. An object file that is not position-independent can only become part of one.
    if (config.output_mode != .Exe and config.pic) return .tls_gd;
    if (zcu.intern_pool.getNav(nav).getExtern(&zcu.intern_pool) == null) return .tls_gs;
    return if (config.pic) .tls_ie_pic else .tls_ie;
}

// Inline assembly.

const gp_names = [_][4][]const u8{
    .{ "eax", "ax", "al", "ah" },
    .{ "ecx", "cx", "cl", "ch" },
    .{ "edx", "dx", "dl", "dh" },
    .{ "ebx", "bx", "bl", "bh" },
    .{ "esp", "sp", "", "" },
    .{ "ebp", "bp", "", "" },
    .{ "esi", "si", "", "" },
    .{ "edi", "di", "", "" },
};
const sse_names = [_][]const u8{ "xmm0", "xmm1", "xmm2", "xmm3", "xmm4", "xmm5", "xmm6", "xmm7" };

fn findRegister(name: []const u8) ?u32 {
    for (gp_names, 0..) |names, i| {
        // The frame's and the stack's are not for values.
        if (i == as.esp or i == as.ebp) continue;
        for (names) |x| if (x.len != 0 and std.mem.eql(u8, name, x)) return Loc.gp(@intCast(i));
    }
    for (sse_names, 0..) |x, i| if (std.mem.eql(u8, name, x)) return Loc.sse(@intCast(i));
    return null;
}
const registers: front.AsmRegisters = .{
    .find = findRegister,
    .gp = &.{ as.eax, as.ecx, as.edx, as.ebx, as.esi, as.edi },
    .sse = &.{ 0, 1, 2, 3, 4, 5 },
    .bytes = 0b1111,
    .stack = true,
    .memory = true,
    .saves = true,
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
        const gpa = cx.gpa;
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var s: ir.Scratch = .{ .mem = mem };
        var f: ir.Func = undefined;
        var b = try front.start(cx, &s, &f, insts);
        if (zcu.inliner) |*in| try in.run(&b, j.func.owner_nav, &s);
        var halves = try halvesOf(&b);
        f.halves = &halves;
        front.why = "the optimizer's own passes refused it";
        try opt.optimize(&f, &s, .{ .off = front.passesOff(zcu.comp) });
        const syms = b.syms[0..b.nsym];
        const how = try arena.alloc(as.How, syms.len);
        for (how, syms) |*h, x| h.* = reach(cx, x);
        const room = @as(usize, insts) * 4 + 1000;
        const jumps = try arena.alloc(as.Code.Jump, room);
        const refs = try arena.alloc(as.Ref, room);
        const bytes = try arena.alloc(u8, room * 8);
        // Blocks may be added on the way: labels last.
        const labels = try arena.alloc(u32, @as(usize, f.nb) * 3 + 1000);
        @memset(labels, none);
        var sink: Sink = .{
            .cx = cx,
            .arena = arena,
            .syms = syms,
            .code = .{ .b = bytes, .labels = labels, .jumps = jumps, .refs = refs },
        };
        const mod = zcu.navFileScope(j.func.owner_nav).mod.?;
        if (!mod.strip or mod.unwind_tables != .none) sink.code.lines = try arena.alloc(as.Code.Line, room);
        const cc = zcu.typeToFunc(cx.fn_type).?.cc;
        const cpu = &cx.target.cpu;
        const call_align: u32 = cx.target.stackAlignment();
        // The operation there is no code for.
        var refused: ir.Op = .nop;
        const landing = mod.branches().landing;
        // `x86.generate` writes it with the frame, which this one has not.
        if (landing and cc == .naked) try sink.code.bytes(&.{ 0xf3, 0x0f, 0x1e, 0xfb }); // endbr32
        const general = general_only.needed(cx.target);
        if (general and opt.softfloat.hasFloats(&f)) return no("a value in a vector register");
        const conf: x86.Config = .{
            .general = general,
            .sse41 = cpu.has(.x86, .sse4_1) and !general,
            .popcnt = cpu.has(.x86, .popcnt),
            .lzcnt = cpu.has(.x86, .lzcnt),
            .bmi = cpu.has(.x86, .bmi),
            .in_align = incoming(cc) orelse call_align,
            .call_align = call_align,
            .pop = b.pop,
            .naked = cc == .naked,
            .landing = landing,
            .how = how,
            .refused = &refused,
        };
        front.why = "more registers or a larger frame than the processor offers";
        const frame = x86.generate(&f, &s, conf, &sink) catch |e| {
            if (sink.why) |x| front.why = x else if (refused != .nop) front.why = @tagName(refused);
            return e;
        };
        try sink.code.finish();
        var vars = try debug_vars.collect(cx.gpa, &f, b.vars[0..b.nvar]);
        errdefer vars.deinit(cx.gpa);
        j.out.* = try finish(cx, &f, j.func.owner_nav, &sink, if (cc == .naked) null else .{
            .saved = @intCast(frame.saved_gp),
            .head = if (landing) 4 else 0,
            .body = if (labels[0] == none) 0 else labels[0],
        });
        j.out.*.?.vars = vars;
    }
};

/// The alignment of the stack that the convention promises, when it says one.
fn incoming(cc: Cc) ?u32 {
    const x: ?u64 = switch (cc) {
        .x86_sysv, .x86_win, .x86_mingw, .x86_stdcall => |o| o.incoming_stack_alignment,
        .x86_fastcall, .x86_thiscall, .x86_thiscall_mingw => |o| o.incoming_stack_alignment,
        else => null,
    };
    return @intCast(@max(1, @min(x orelse return null, 128)));
}

/// What the library does for integers of 64 bits.
fn halvesOf(b: *front.Build) Error!ir.Halves {
    const c = clobbers();
    const T = ir.Halves.Helper;
    const four = [6]u32{ Loc.stack(0), Loc.stack(4), Loc.stack(8), Loc.stack(12), none, none };
    const back = [2]u32{ eax, edx };
    const div: T = .{ .args = four, .ret = back, .stack = 16 };
    var h: ir.Halves = .{ .pack = true, .ret_hi = edx, .gp_clobber = c.gp, .sse_clobber = c.sse };
    h.udiv = div;
    h.udiv.sym = try b.number(.{ .name = "__udivdi3" });
    h.sdiv = div;
    h.sdiv.sym = try b.number(.{ .name = "__divdi3" });
    h.urem = div;
    h.urem.sym = try b.number(.{ .name = "__umoddi3" });
    h.srem = div;
    h.srem.sym = try b.number(.{ .name = "__moddi3" });
    h.from_f32 = .{ .sym = try b.number(.{ .name = "__fixsfdi" }), .args = four, .ret = back, .stack = 4 };
    h.from_f64 = .{ .sym = try b.number(.{ .name = "__fixdfdi" }), .args = four, .ret = back, .stack = 8 };
    return h;
}

fn reach(cx: *const front.Ctx, x: front.Sym) as.How {
    const zcu = cx.pt.zcu;
    const ip = &zcu.intern_pool;
    const coff = cx.target.ofmt == .coff;
    const pic = zcu.comp.config.pic and !coff;
    switch (x) {
        .tls => |nav| return threadLocal(cx.target, zcu, nav).?, // the front end has asked
        .nav => |nav| if (ip.getNav(nav).getExtern(ip)) |e| {
            if (coff and e.is_dll_import) return .import;
            if (pic and e.visibility == .default and e.relocation == .any) return .got;
        },
        // The function may be in a shared library.
        .name => |name| if (pic or (cx.target.ofmt == .elf and stack_protector.isVariable(name))) return .got,
        else => {},
    }
    return if (pic) .relative else .absolute;
}

/// The bytes, and what is not an instruction of the optimizer.
const Sink = struct {
    cx: *const front.Ctx,
    arena: std.mem.Allocator,
    syms: []const front.Sym,
    code: as.Code,
    /// Symbols that only inline assembly knows: number `syms.len` and up.
    more: std.ArrayList(More) = .empty,
    texts: u32 = 0,
    why: ?[]const u8 = null,

    const More = union(enum) {
        raw: []const u8,
        /// A place in the text itself, `value` behind its start; the reference is `inside` it.
        own: struct { inside: u32, value: i64 },
    };

    pub fn label(s: *Sink, b: u32) ir.Error!void {
        return s.code.label(b);
    }
    pub fn inst(s: *Sink, m: as.M) ir.Error!void {
        try s.code.position(m.loc);
        if (m.op == .call_sym) switch (s.syms[m.aux]) {
            .breakpoint => return s.code.bytes(&.{0xcc}), // int3
            .guard => switch (stack_protector.guard(s.cx.target)) {
                // mov eax, gs:[offset]
                .thread => |offset| {
                    var x = [6]u8{ 0x65, 0xa1, 0, 0, 0, 0 };
                    std.mem.writeInt(i32, x[2..6], offset, .little);
                    return s.code.bytes(&x);
                },
                .symbol => return s.refuse("a guard value"), // the front end loads it
            },
            .assembly => |a| {
                s.assembly(a) catch |e| return switch (e) {
                    error.OutOfMemory => s.refuse("memory for inline assembly"),
                    else => |x| x,
                };
                return s.saves(a);
            },
            else => {},
        };
        return s.code.inst(m);
    }
    fn refuse(s: *Sink, reason: []const u8) ir.Error {
        s.why = reason;
        return error.Unsupported;
    }
    fn assembly(s: *Sink, a: *const front.Assembly) (ir.Error || std.mem.Allocator.Error)!void {
        const text = s.cx.air.unwrapAsm(a.inst);
        // The unwind tables find the frame through ebp, so the text has nothing to add; a naked
        // function is where a backtrace ends.
        const source = try s.arena.dupe(u8, text.source);
        var lines = std.mem.splitScalar(u8, source, '\n');
        while (lines.next()) |x| {
            const line = source[offsetIn(source, x)..][0..x.len];
            const begin = line.len - std.mem.trimStart(u8, line, " \t").len;
            if (!std.mem.startsWith(u8, line[begin..], ".cfi_")) continue;
            @memset(line[0 .. std.mem.indexOfScalar(u8, line, ';') orelse line.len], ' ');
        }
        // A barrier for the compiler.
        if (std.mem.trim(u8, source, " \t\r\n;").len == 0) return;
        if (comptime !have_assembler) return s.refuse("inline assembly (this compiler was built without zpm's assembler)");
        const zasm = @import("sig_asm");
        const inline_asm = zasm.inline_asm;
        const ops = try s.arena.alloc(inline_asm.Operand, text.outputs.len + text.inputs.len);
        for ([_]usize{ 0, text.outputs.len }, 0..) |first, inputs| {
            var it = if (inputs == 1) text.iterateInputs() else text.iterateOutputs();
            while (it.next()) |o| {
                const op = &ops[first + o.index];
                op.* = .{ .name = o.name, .value = undefined };
                switch (a.places[first + o.index]) {
                    .reg => |r| {
                        const loc: Loc = @bitCast(r.loc);
                        if (r.mem) {
                            if (loc.kind != .gp) return s.refuse("memory operand of inline assembly");
                            op.value = .{ .mem = .{ .base = gp_names[loc.n][0] } };
                            continue;
                        }
                        op.size = @intCast(r.ty.size());
                        op.value = switch (loc.kind) {
                            .gp => .{ .reg = gp_names[loc.n][0] },
                            .sse => .{ .reg = sse_names[loc.n] },
                            .stack => .{ .mem = .{ .base = "esp", .disp = loc.n } },
                        };
                    },
                    .imm => |x| op.value = .{ .imm = x },
                    .sym => |x| op.value = .{ .symbol = .{ .name = try s.arena.print(prefix ++ "{d}", .{x.id}), .addend = x.off } },
                }
            }
        }
        var size: usize = (1 << 16) + 64 * source.len;
        const out = while (true) : (size *= 2) {
            const mem = try s.arena.alignedAlloc(u8, .@"16", size);
            var diag: zasm.Diag = .{};
            break inline_asm.assembleInline(source, ops, .{
                .target = .{ .arch = .x86, .format = if (s.cx.target.ofmt == .coff) .coff else .elf },
                .style = .sig,
                .intel = false,
                .unique = s.texts,
            }, mem, &diag) catch |e| switch (e) {
                error.NoSpace => if (size > 1 << 28) return error.NoSpace else continue,
                error.Invalid, error.Unsupported => {
                    const x = diag.message();
                    const n = @min(x.len, message.len);
                    @memcpy(message[0..n], x[0..n]);
                    return s.refuse(message[0..n]);
                },
            };
        };
        s.texts += 1;
        for (out.sections, 0..) |x, i| if (i != 0 and x.size != 0) return s.refuse("a section of its own in inline assembly");
        if (out.sections.len == 0) return;
        const start = s.code.n;
        for (out.relocsOf(0)) |r| {
            if (r.minus != null) return s.refuse("difference of symbols in inline assembly");
            const kind: as.Ref.Kind = switch (r.special) {
                .none => switch (@as(std.elf.R_386, @fromBackingInt(r.kind))) {
                    .@"32" => .abs,
                    .PC32 => .rel,
                    .PLT32 => .call,
                    .GOT32, .GOT32X => .got,
                    .GOTPC => .gotpc,
                    .TLS_LE => .tls_gs,
                    .TLS_IE => .tls_ie,
                    .TLS_GOTIE => .tls_got,
                    .TLS_GD => .tls_gd,
                    else => return s.refuse("relocation of inline assembly"),
                },
                .secrel32 => .secrel,
                else => return s.refuse("relocation of inline assembly"),
            };
            const inside: u32 = @intCast(r.offset);
            const sym: u32 = if (kind == .gotpc) none else switch (r.target) {
                .none => return s.refuse("absolute address in inline assembly"),
                .section => |x| if (x == 0) try s.another(.{ .own = .{ .inside = inside, .value = 0 } }) else return s.refuse("a section of its own in inline assembly"),
                .symbol => |x| blk: {
                    const y = &out.symbols[x];
                    if (y.place == .section and y.section == 0) break :blk try s.another(.{ .own = .{ .inside = inside, .value = @intCast(y.value) } });
                    if (y.place != .undefined) return s.refuse("symbol of inline assembly");
                    if (std.mem.startsWith(u8, y.name, prefix)) if (std.fmt.parseInt(u32, y.name[prefix.len..], 10) catch null) |id| if (id < s.syms.len) break :blk id;
                    break :blk try s.another(.{ .raw = try s.arena.dupe(u8, y.name) });
                },
            };
            if (s.code.nr == s.code.refs.len) return error.NoSpace;
            s.code.refs[s.code.nr] = .{ .at = start + inside, .sym = sym, .kind = kind, .addend = std.math.cast(i32, r.addend) orelse return s.refuse("offset in inline assembly") };
            s.code.nr += 1;
        }
        try s.code.bytes(out.sections[0].bytes);
    }
    /// Outputs beyond the second go to memory.
    fn saves(s: *Sink, a: *const front.Assembly) ir.Error!void {
        for (a.places) |place| switch (place) {
            .reg => |r| if (r.save) |off| {
                const loc: Loc = @bitCast(r.loc);
                const at: Loc = @bitCast(a.save_at);
                const float = loc.kind == .sse;
                try s.code.inst(.{
                    .op = if (float) .fstore else .store,
                    .ty = r.ty,
                    .a = @intCast(if (float) as.vec + loc.n else loc.n),
                    .b = .{ .mem = .{ .base = @intCast(at.n), .disp = @intCast(off) } },
                });
            },
            else => {},
        };
    }
    fn offsetIn(all: []const u8, part: []const u8) usize {
        return @intFromPtr(part.ptr) - @intFromPtr(all.ptr);
    }
    /// Outlives the sink: `front.why` ends up there.
    threadlocal var message: [256]u8 = undefined;
    /// Operands that are symbols go by such names through the text.
    const prefix = "sig.operand.";
    fn another(s: *Sink, x: More) std.mem.Allocator.Error!u32 {
        try s.more.append(s.arena, x);
        return @intCast(s.syms.len + s.more.items.len - 1);
    }
};

fn finish(cx: *const front.Ctx, func: *const ir.Func, owner: InternPool.Nav.Index, s: *Sink, frame: ?Mir.Frame) Error!Mir {
    const gpa = cx.gpa;
    var refs: std.ArrayList(Mir.Ref) = .empty;
    errdefer {
        Mir.free(gpa, refs.items);
        refs.deinit(gpa);
    }
    try refs.ensureTotalCapacity(gpa, s.code.nr);
    for (s.code.refs[0..s.code.nr]) |r| {
        var x: Mir.Ref = .{
            .at = r.at,
            .addend = r.addend,
            .kind = switch (r.kind) {
                .abs, .import, .tls_index => .abs,
                .rel => .rel,
                .call => .call,
                .got => .got,
                .gotpc => .gotpc,
                .tls_gs => .tls,
                .tls_ie => .tls_ie,
                .tls_got => .tls_got,
                .tls_gd => .tls_gd,
                .tls_call => .got_call,
                .secrel => .secrel,
            },
            .target = .none,
        };
        if (r.kind == .tls_index) {
            x.target = .{ .name = try gpa.dupe(u8, "_tls_index") };
        } else if (r.kind == .tls_call) {
            x.target = .{ .name = try gpa.dupe(u8, "___tls_get_addr") };
        } else if (r.sym == none) {
            // Only the global offset table has no symbol.
        } else if (r.sym < s.syms.len) switch (s.syms[r.sym]) {
            .nav, .tls => |nav| x.target = .{ .nav = nav },
            .uav => |uav| x.target = .{ .uav = uav },
            // Fastcall functions have the whole name of the object file here.
            .name => |name| x.target = if (name[0] == '@') .{ .raw = try gpa.dupe(u8, name) } else .{ .name = try gpa.dupe(u8, name) },
            .lazy => |ty| x.target = .{ .lazy = .{ .kind = .const_data, .ty = ty } },
            .lazy_code => |ty| x.target = .{ .lazy = .{ .kind = .code, .ty = ty } },
            .breakpoint, .assembly, .cas16, .count, .guard, .pause, .prefetch, .vector => return no("address of an instruction"),
        } else switch (s.more.items[r.sym - s.syms.len]) {
            .raw => |name| x.target = .{ .raw = try gpa.dupe(u8, name) },
            .own => |o| {
                x.target = .{ .nav = owner };
                x.addend = std.math.cast(i32, @as(i64, r.at) - o.inside + o.value + r.addend) orelse return no("offset in inline assembly");
            },
        }
        refs.appendAssumeCapacity(x);
    }
    const code = try gpa.dupe(u8, s.code.b[0..s.code.n]);
    errdefer gpa.free(code);
    var marks: debug_lines.Marks = .{};
    defer marks.deinit(gpa);
    var ways: std.ArrayList(Mir.Way) = .empty;
    defer ways.deinit(gpa);
    for (s.code.lines[0..s.code.nl]) |l| switch (l.what) {
        .position => try marks.step(gpa, func, l.at, l.loc),
        .left => try ways.append(gpa, .{ .at = l.at, .what = .left }),
        .again => try ways.append(gpa, .{ .at = l.at, .what = .again }),
    };
    const lines = try marks.finish(gpa, func, @intCast(code.len));
    errdefer gpa.free(lines);
    const own = try ways.toOwnedSlice(gpa);
    errdefer gpa.free(own);
    return .{ .code = code, .refs = try refs.toOwnedSlice(gpa), .lines = lines, .ways = own, .frame = frame };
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
    const gpa = zcu.gpa;
    const ty: Type = .fromInterned(lazy.ty);
    if (ty.zigTypeTag(zcu) != .@"enum") return error.Unsupported;
    const names = ip.loadEnumType(lazy.ty).field_names;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const labels = try arena.alloc(u32, names.len + 1);
    @memset(labels, none);
    var p: as.Code = .{
        .b = try arena.alloc(u8, 100 * (names.len + 1)),
        .labels = labels,
        .jumps = try arena.alloc(as.Code.Jump, 2 * names.len + 1),
        .refs = try arena.alloc(as.Ref, 2 * names.len + 1),
    };
    table(pt, ty, names, if (zcu.comp.config.pic and zcu.getTarget().ofmt != .coff) .relative else .absolute, &p) catch |e| switch (e) {
        error.NoSpace => unreachable, // more than enough above
        else => |x| return x,
    };
    const refs = try arena.alloc(Mir.Ref, p.nr);
    for (refs, p.refs[0..p.nr]) |*x, r| x.* = .{
        .at = r.at,
        .kind = if (r.kind == .rel) .rel else .abs,
        .addend = r.addend,
        .target = .{ .lazy = .{ .kind = .const_data, .ty = lazy.ty } },
    };
    const mir: Mir = .{ .code = p.b[0..p.n], .refs = refs };
    return mir.put(lf, pt, atom_id, w);
}
fn table(pt: Zcu.PerThread, ty: Type, names: anytype, how: as.How, p: *as.Code) (ir.Error || std.mem.Allocator.Error || error{Canceled})!void {
    const zcu = pt.zcu;
    const ip = &zcu.intern_pool;
    try p.inst(.{ .op = .mov, .d = as.eax, .b = .{ .mem = .{ .base = as.esp, .disp = 4 } } });
    try p.inst(.{ .op = .mov, .d = as.edx, .b = .{ .mem = .{ .base = as.esp, .disp = 8 } } });
    var off: i64 = 0;
    for (0..names.len) |k| {
        const len = names.get(ip)[k].length(ip);
        const val = try pt.enumValueFieldIndex(ty, @intCast(k));
        var space: Value.BigIntSpace = undefined;
        var both: [8]u8 = undefined;
        val.toBigInt(&space, zcu).writeTwosComplement(&both, .little);
        for ([_]u8{ as.eax, as.edx }, 0..) |g, half| {
            try p.inst(.{ .op = .cmp, .d = g, .b = .{ .imm = std.mem.readInt(i32, both[4 * half ..][0..4], .little) } });
            try p.inst(.{ .op = .jcc, .cc = .ne, .aux = @intCast(k) });
        }
        try p.inst(.{ .op = .sym, .d = as.eax, .aux = 0, .how = how, .imm = off });
        try p.inst(.{ .op = .mov, .d = as.edx, .b = .{ .imm = @intCast(len) } });
        try p.inst(.{ .op = .ret });
        try p.label(@intCast(k));
        off += @intCast(len + 1);
    }
    // Not reached: the caller has made sure that there is a name.
    try p.inst(.{ .op = .ud2 });
    return p.finish();
}
