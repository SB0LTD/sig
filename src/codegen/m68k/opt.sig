//! Motorola's 68020 to 68060, in every mode of optimization: the machine code of zpm's
//! optimizer (`sig_opt`) and where its addresses go. The translation to the optimizer's form is
//! ../opt.sig; zpm's assembler reads inline assembly.
//!
//! Position-independent code reaches what is its own from the program counter, and the rest over
//! the linker's table, whose places it finds from there too: no register is kept for the table.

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
const m68k = opt.m68k;
const as = m68k.as;
const M = as.M;
const Ty = ir.Ty;
const none = ir.none;
const no = front.no;
const Error = front.Error;

const a0 = as.a0;
const a1 = as.a0 + 1;
/// Where the generator wants the target of a jump that ends a function, and where C passes the
/// address of a result in memory.
const target_loc = ir.Loc.gp(a1);
/// Keeps the address of the error return trace between functions: d7.
const kept = 7;

/// The processor has registers for floats.
pub fn hasFloat(target: *const std.Target) bool {
    return target.cpu.hasAny(.m68k, &.{ .isa_68881, .isa_68882 }) and target.abi.float() != .soft;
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
            .clz = true,
            .ctz = true,
            .popcnt = true,
        },
        .arch = .{ .m68k = abi },
        .registers = &registers,
        // Every argument begins at a multiple of 4 and no more.
        .va_list = .{ .kind = .pointer, .max_align = 4 },
        .tail = target_loc,
        .trace = .{ .loc = ir.Loc.gp(kept) },
    };
}
/// What no function can be made without, or null.
fn missing(mod: *const Module) ?[]const u8 {
    const target = &mod.resolved_target.result;
    if (target.ofmt != .elf) return "this object format";
    if (!target.cpu.has(.m68k, .isa_68020)) return "a processor before the 68020";
    return switch (mod.code_model) {
        .default, .small, .medium, .large => null,
        else => "this code model",
    };
}

/// The function's code. There is no other way: what cannot be translated is an error.
pub fn generate(lf: *link.File, pt: Zcu.PerThread, func_index: InternPool.Index, air: *const Air, liveness: *const ?Air.Liveness) codegen.Error!Mir {
    const zcu = pt.zcu;
    const func = zcu.funcInfo(func_index);
    const mod = zcu.navFileScope(func.owner_nav).mod.?;
    if (lf.cast(.elf2) == null) return zcu.codegenFail(func.owner_nav, "M68k: the linker {t} is not supported", .{lf.tag});
    if (shell.refusal(zcu, &mod.resolved_target.result, func.ty)) |x| return zcu.codegenFail(func.owner_nav, "not supported: {s}", .{x});
    if (missing(mod)) |x| return zcu.codegenFail(func.owner_nav, "M68k: {s} not supported", .{x});
    var cx = context(pt, mod, func.ty, air.*, liveness.*.?);
    var out: Mir = undefined;
    front.why = "too large";
    if (try front.driveVars(&cx, &func, Job{ .cx = &cx, .func = &func, .out = &out })) {
        errdefer out.deinit(zcu.gpa);
        try shell.wrap(zcu, mod, func.ty, &out);
        return out;
    }
    return zcu.codegenFail(func.owner_nav, "M68k: not supported: {s}", .{front.why});
}

/// For `front.Inliner`: a function that is not being generated yet.
pub fn summarize(pt: Zcu.PerThread, func_index: InternPool.Index, air: Air, liveness: Air.Liveness, job: front.Inliner.Kept.Job) Error!void {
    const zcu = pt.zcu;
    const func = zcu.funcInfo(func_index);
    const mod = zcu.navFileScope(func.owner_nav).mod.?;
    const cx = context(pt, mod, func.ty, air, liveness);
    return job.run(&cx);
}

/// C's convention, and the compiler's own: up to three numbers in d0, d2 and d3, two more in a0 and
/// a2, three floats in fp0, fp2 and fp3, the rest on the stack.
pub const Abi = struct {
    float: bool,

    fn of(target: *const std.Target) Abi {
        return .{ .float = hasFloat(target) };
    }

    /// `call_`: for the caller, who looks for a pointer in one place; a function leaves it in two.
    pub fn convention(x: Abi, b: *front.Build, info: InternPool.Key.FuncType, more: []const Type, call_: bool, out: *front.Conv) Error!void {
        const zcu = b.cg.pt.zcu;
        const ret: Type = .fromInterned(info.return_type);
        const named = info.param_types.get(&zcu.intern_pool);
        const back = !ret.isNoReturn(zcu) and ret.hasRuntimeBits(zcu);
        if (info.cc == .auto) {
            if (more.len != 0) return no("variable arguments");
            var o: Own = .{};
            if (back) if (try Own.result(b, ret)) |r| {
                out.ret = .{ .value = r };
            } else {
                out.ret = .{ .memory = .{ .in = ir.Loc.gp(a0) } };
                o.na = 1;
            };
            for (named, out.args[0..named.len]) |t, *a| {
                const ty: Type = .fromInterned(t);
                if (!ty.hasRuntimeBits(zcu)) continue;
                a.* = .{};
                const p = &a.*.?;
                if (b.flat(ty)) |fl| {
                    for (fl.off[0..fl.n], fl.ty[0..fl.n]) |off, part| try o.add(&p.pieces, off, part);
                } else {
                    p.by_ref = true;
                    try o.add(&p.pieces, 0, .i32);
                }
            }
            out.stack = o.at;
            return;
        }
        if (back) {
            if (x.float and ret.isRuntimeFloat() and ret.floatBits(b.cg.target) == 80) {
                out.fp0 = true;
            } else if (if (vector_calls.isVector(b, ret)) try vector_calls.result(b, ret, .m68k) else try x.result(b, ret, call_)) |r| {
                out.ret = .{ .value = r };
            } else out.ret = .{ .memory = .{ .in = target_loc, .out = ir.Loc.gp(a0) } };
        }
        var at: u32 = 0;
        for (0..named.len + more.len) |k| {
            if (k == named.len and info.is_var_args) out.va = .{ .stack = 8, .named = at };
            const ty: Type = if (k < named.len) .fromInterned(named[k]) else more[k - named.len];
            if (!ty.hasRuntimeBits(zcu)) continue;
            try check(b, ty);
            const size = b.tySize(ty);
            if (size > 1 << 20) return no("a large argument");
            if (vector_calls.isVector(b, ty)) {
                var t = vector_calls.start(b, .m68k, false);
                t.stack = at;
                out.args[k] = try vector_calls.argument(b, ty, &t, k < named.len);
                at = t.stack;
                continue;
            }
            out.args[k] = .{};
            const ps = &out.args[k].?.pieces;
            if (size < 4 and scalar(b, ty)) {
                out.args[k].?.extend = true;
                try ps.add(ir.Loc.stack(at), 0, .i32);
            } else {
                // What is smaller stands at the end of its 4 bytes.
                ps.* = try b.onStack(ty, at + (4 -| @as(u32, @intCast(size))));
            }
            at += std.mem.alignForward(u32, @intCast(size), 4);
        }
        // Behind the caller's frame pointer and the return address.
        if (more.len == 0 and info.is_var_args) out.va = .{ .stack = 8, .named = at };
        out.stack = at;
        if (info.cc == .m68k_rtd and !info.is_var_args) out.pop = at;
    }

    // The compiler's own.

    const Own = struct {
        const data = [_]u8{ 0, 2, 3 };
        const addresses = [_]u8{ a0, a0 + 2 };
        const floats = [_]u8{ 0, 2, 3 };
        /// Of `data`: which are taken.
        used: [data.len]bool = @splat(false),
        na: usize = 0,
        nf: usize = 0,
        at: u32 = 0,

        fn one(o: *Own) ?u8 {
            for (&o.used, data) |*u, g| if (!u.*) {
                u.* = true;
                return g;
            };
            return null;
        }
        fn add(o: *Own, ps: *front.Pieces, off: u64, ty: Ty) Error!void {
            if (ty.isVec()) return no("a vector as an argument");
            if (ty.isSse()) {
                if (o.nf < floats.len) {
                    try ps.add(ir.Loc.sse(floats[o.nf]), off, ty);
                    o.nf += 1;
                    return;
                }
            } else if (ty == .i64) {
                // The pair d2 and d3; d0 stays for another one.
                if (!o.used[1] and !o.used[2]) {
                    try ps.add(ir.Loc.gp(2), off, .i64);
                    o.used[1] = true;
                    o.used[2] = true;
                    return;
                }
            } else if (o.one()) |g| {
                try ps.add(ir.Loc.gp(g), off, .i32);
                return;
            } else if (o.na < addresses.len) {
                try ps.add(ir.Loc.gp(addresses[o.na]), off, .i32);
                o.na += 1;
                return;
            }
            // What is smaller stands at the end of its 4 bytes, as in C.
            try ps.add(ir.Loc.stack(o.at + (4 -| @as(u32, ty.size()))), off, ty);
            o.at += std.mem.alignForward(u32, ty.size(), 4);
        }
        /// null: in memory whose address the caller passes in a0.
        fn result(b: *front.Build, ty: Type) Error!?front.Passed {
            var r: front.Passed = .{};
            const fl = b.flat(ty) orelse return null;
            if (fl.n > 2) return null;
            var nd: usize = 0;
            var nf: usize = 0;
            for (fl.off[0..fl.n], fl.ty[0..fl.n]) |off, t| {
                if (t.isVec()) return null;
                if (t.isSse()) {
                    try r.pieces.add(ir.Loc.sse(floats[nf]), off, t);
                    nf += 1;
                } else if (t == .i64) {
                    if (fl.n != 1) return null;
                    try r.pieces.add(ir.Loc.gp(2), off, .i64);
                } else {
                    try r.pieces.add(ir.Loc.gp(data[nd]), off, .i32);
                    nd += 1;
                }
            }
            return r;
        }
    };

    // C's.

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
    fn pointer(b: *front.Build, ty: Type) bool {
        const zcu = b.cg.pt.zcu;
        return switch (ty.zigTypeTag(zcu)) {
            .pointer => !ty.isSlice(zcu),
            .optional => ty.optionalReprIsPayload(zcu) and pointer(b, ty.optionalChild(zcu)),
            else => false,
        };
    }
    /// What this compiler and C's would not understand alike.
    fn check(b: *front.Build, ty: Type) Error!void {
        const zcu = b.cg.pt.zcu;
        switch (ty.zigTypeTag(zcu)) {
            // Without the 68881 C has no type for it. The compiler's library is only called by code
            // that has them as Sig does.
            .float => if (ty.floatBits(b.cg.target) == 80 and !hasFloat(b.cg.target) and !b.of_library and !zcu.comp.skip_linker_dependencies)
                return no("f80 in a function of the C convention"),
            else => {},
        }
    }
    /// null: in memory whose address the caller passes in a1.
    fn result(x: Abi, b: *front.Build, ty: Type, call_: bool) Error!?front.Passed {
        try check(b, ty);
        const zcu = b.cg.pt.zcu;
        const size = b.tySize(ty);
        var r: front.Passed = .{ .extend = true };
        if (size > 8) return null;
        if (scalar(b, ty)) {
            if (pointer(b, ty)) {
                // Those who do not know that it is a pointer look for it in d0.
                try r.pieces.add(ir.Loc.gp(a0), 0, .i32);
                if (!call_) try r.pieces.add(ir.Loc.gp(0), 0, .i32);
                return r;
            }
            try r.pieces.add(ir.Loc.gp(0), 0, if (size > 4) .i64 else .i32);
            return r;
        }
        if (ty.zigTypeTag(zcu) != .float) {
            // A struct is a number of its size where that has no greater alignment.
            if (!std.math.isPowerOfTwo(size)) return null;
            if ((ty.abiAlignment(zcu).toByteUnits() orelse 1) < @min(size, 2)) return null;
        }
        // A struct with nothing but a float is one.
        if (x.float) if (b.flat(element(b, ty))) |fl| if (fl.n == 1 and fl.ty[0].isFloat()) {
            try r.pieces.add(ir.Loc.sse(0), 0, fl.ty[0]);
            return r;
        };
        r.extend = false;
        try r.pieces.add(ir.Loc.gp(0), 0, Ty.int(@intCast(size)));
        return r;
    }

    /// What a struct with one field, or an array of one element, consists of.
    fn element(b: *front.Build, ty: Type) Type {
        const zcu = b.cg.pt.zcu;
        var t = ty;
        while (true) switch (t.zigTypeTag(zcu)) {
            .array => {
                if (t.arrayLenIncludingSentinel(zcu) != 1) return t;
                t = t.childType(zcu);
            },
            .@"struct" => {
                if (t.containerLayout(zcu) != .@"extern") return t;
                var inner: ?Type = null;
                for (0..t.structFieldCount(zcu)) |i| {
                    const field = t.fieldType(i, zcu);
                    if (!field.hasRuntimeBits(zcu)) continue;
                    if (inner != null) return t;
                    inner = field;
                }
                // More alignment makes it larger than what it consists of.
                if (b.tySize(inner orelse return t) != b.tySize(t)) return t;
                t = inner.?;
            },
            else => return t,
        };
    }

    pub fn clobbers(_: Abi, cc: std.lang.CallingConvention.Tag) front.Clobbers {
        // d0-d3, a0-a2 and fp0-fp3; C keeps all but the first two of each.
        return if (cc == .auto) .{ .gp = 0x070f, .sse = 0x0f } else .{ .gp = 0x0303, .sse = 0x03 };
    }
};

/// The library's functions are C's.
pub fn library(target: *const std.Target, locs: []u32) front.Library {
    for (locs, 0..) |*l, i| l.* = ir.Loc.stack(@intCast(4 * i));
    return .{ .cc = target.cCallingConvention().?, .second = 1, .stack = @intCast(4 * locs.len) };
}

/// Where a function that names enum values takes the value, always of 64 bits, and gives back the
/// slice.
pub fn nameRegs(in: *[1]u32) [2]u32 {
    in[0] = ir.Loc.gp(2);
    return .{ ir.Loc.gp(0), ir.Loc.gp(2) };
}

/// How the address of a thread-local variable is found. `.thread_pair`: not the variable's address
/// but that of the pair that `__tls_get_addr` wants; else a distance from the thread pointer.
pub fn threadLocal(zcu: *const Zcu, nav: InternPool.Nav.Index) as.How {
    const ip = &zcu.intern_pool;
    if (zcu.comp.config.pic and zcu.comp.config.output_mode != .Exe) return .thread_pair;
    return if (ip.getNav(nav).getExtern(ip) != null) .thread_table else .thread;
}

/// What the library does for integers of 64 bits. Everything is on the stack, upper halves first.
fn halvesOf(b: *front.Build, abi: Abi) Error!ir.Halves {
    const S = struct {
        b: *front.Build,
        fn helper(x: @This(), name: []const u8, offsets: []const u8, back: bool) Error!ir.Halves.Helper {
            var h: ir.Halves.Helper = .{ .sym = try x.b.number(.{ .name = name }) };
            for (offsets, h.args[0..offsets.len]) |o, *a| a.* = ir.Loc.stack(o);
            if (back) h.ret = .{ ir.Loc.gp(1), ir.Loc.gp(0) };
            h.stack = @intCast(4 * offsets.len);
            return h;
        }
    };
    const s: S = .{ .b = b };
    const c = abi.clobbers(.m68k_gnu);
    const two = [_]u8{ 4, 0, 12, 8 };
    const value = [_]u8{ 0, 8, 4, 12 };
    var h: ir.Halves = .{
        .gp_clobber = c.gp,
        .sse_clobber = c.sse,
        .udiv = try s.helper("__udivdi3", &two, true),
        .sdiv = try s.helper("__divdi3", &two, true),
        .urem = try s.helper("__umoddi3", &two, true),
        .srem = try s.helper("__moddi3", &two, true),
        .load = try s.helper("__atomic_load_8", &.{ 0, 4 }, true),
        .store = try s.helper("__atomic_store_8", &value, false),
        .swap = try s.helper("__atomic_exchange_8", &value, true),
        .fetchadd = try s.helper("__atomic_fetch_add_8", &value, true),
        .cas = try s.helper("__atomic_compare_exchange_8", &.{ 0, 4, 12, 8, 16, 20 }, false),
    };
    // Without float registers the front end calls them itself.
    if (abi.float) {
        h.from_f32 = try s.helper("__fixsfdi", &.{0}, true);
        h.from_f64 = try s.helper("__fixdfdi", &.{0}, true);
        h.from_f64.stack = 8;
    }
    return h;
}

// Inline assembly.

const registers: front.AsmRegisters = .{
    .find = &find,
    // d7 may hold the address of the trace.
    .gp = &.{ 0, 2, 3, 4, 5, 6 },
    .addresses = &.{ a0, a0 + 2, a0 + 3, a0 + 4, a0 + 5 },
    .sse = &.{ 0, 2, 3, 4, 5, 6, 7 },
    .general = "d",
    .memory = true,
    .saves = true,
};
const names = [_][]const u8{
    "d0",  "d1",  "d2",  "d3",  "d4",  "d5",  "d6",  "d7",
    "a0",  "a1",  "a2",  "a3",  "a4",  "a5",  "a6",  "sp",
    "fp0", "fp1", "fp2", "fp3", "fp4", "fp5", "fp6", "fp7",
};
/// Either with a `%` or without one.
fn find(text: []const u8) ?u32 {
    const x = if (text.len != 0 and text[0] == '%') text[1..] else text;
    if (std.mem.eql(u8, x, "a7")) return ir.Loc.gp(as.sp);
    if (std.mem.eql(u8, x, "fp")) return ir.Loc.gp(as.fp);
    for (names, 0..) |n, k| if (std.mem.eql(u8, x, n)) return if (k >= as.vec) ir.Loc.sse(@intCast(k - as.vec)) else ir.Loc.gp(@intCast(k));
    return null;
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
        const abi = cx.arch.m68k;
        var s: ir.Scratch = .{ .mem = mem };
        var f: ir.Func = undefined;
        var b = try front.start(cx, &s, &f, insts);
        try checkAssembly(&f, b.syms[0..b.nsym], b.cc == .naked);
        if (zcu.inliner) |*in| try in.run(&b, j.func.owner_nav, &s);
        const halves = try halvesOf(&b, abi);
        f.halves = &halves;
        front.why = "optimization";
        try opt.optimize(&f, &s, .{ .off = front.passesOff(zcu.comp) });

        const syms = b.syms[0..b.nsym];
        const how = try gpa.alloc(as.How, syms.len);
        defer gpa.free(how);
        const each_call = try gpa.alloc(u16, syms.len);
        defer gpa.free(each_call);
        const inlined = try gpa.alloc(bool, syms.len);
        defer gpa.free(inlined);
        const texts = try gpa.alloc(?Text, syms.len);
        @memset(texts, null);
        defer {
            for (texts) |*x| if (x.*) |*t| t.deinit(gpa);
            gpa.free(texts);
        }
        for (syms, how, each_call, inlined, texts) |x, *h, *n, *in, *t| {
            h.* = reach(cx, x);
            n.* = 0;
            in.* = true;
            switch (x) {
                .breakpoint => n.* = 2,
                .assembly => |a| {
                    t.* = try assemble(cx, a, syms);
                    n.* = std.math.cast(u16, t.*.?.bytes.len) orelse return no("long inline assembly");
                },
                else => in.* = false,
            }
        }

        // Its instructions and the constants, addresses and copies between them.
        const room = @as(usize, insts) * 6 + 1000;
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
        const unwind = try gpa.alloc(m68k.Unwind, room);
        defer gpa.free(unwind);
        var sink: m68k.Code = .{
            .m = list,
            .at = at,
            .size = size,
            .labels = labels,
            .bytes = &.{},
            .refs = &.{},
            .each_call = each_call,
            .inlined = inlined,
            .unwind = unwind,
        };
        for (0..cx.mod.patchable_function_entry) |_| try sink.inst(.{ .op = .nop });
        const cc = cx.fn_type.fnCallingConvention(zcu);
        // The operation there is no code for.
        var refused: ir.Op = .nop;
        var conf: m68k.Config = .{
            .float = abi.float,
            .round = cx.target.cpu.hasAny(.m68k, &.{ .isa_68040, .isa_68060 }),
            .in_align = cx.target.stackAlignment(),
            .pop = b.pop,
            .frame = cc != .naked and !cx.mod.omit_frame_pointer,
            .naked = cc == .naked,
            .how = how,
            .refused = &refused,
            .probe = cx.mod.stack_check,
        };
        if (cc != .auto) {
            // d2-d7, a2-a5 and fp2-fp7.
            conf.saved_gp = 0x3cfc;
            conf.saved_sse = 0xfc;
        }
        front.why = "more registers or a larger frame than the processor offers";
        m68k.generate(&f, &s, conf, &sink) catch |e| {
            if (refused != .nop) front.why = @tagName(refused);
            return e;
        };
        front.why = "an instruction that the processor does not have";
        var vars = try debug_vars.collect(cx.gpa, &f, b.vars[0..b.nvar]);
        errdefer vars.deinit(cx.gpa);
        j.out.* = try finish(cx, j.func.owner_nav, &f, &sink, syms, texts, cc == .naked);
        j.out.vars = vars;
    }
};

/// Operands in registers that have a purpose of their own.
fn checkAssembly(f: *const ir.Func, syms: []const front.Sym, naked: bool) Error!void {
    if (naked) return;
    for (syms) |x| if (x == .assembly) for (x.assembly.places) |p| if (p == .reg) switch (number(p.reg.loc)) {
        as.fp, as.sp => return no("operand of inline assembly in the stack or frame pointer"),
        else => {},
    };
    for (f.insts[0..f.n], 0..) |*i, v| if (i.op == .call and i.aux != none and syms[i.aux] == .assembly) {
        if (f.call(@intCast(v)).gp_clobber & ((1 << as.fp) | (1 << as.sp)) != 0) return no("inline assembly that changes the stack or frame pointer");
    };
}

/// Inline assembly as machine code.
const Text = struct {
    bytes: []u8,
    fixes: []Fix,
    names: []u8,

    const Fix = struct {
        at: u32,
        kind: elf.R_68K,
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
    // Behind the text: outputs that go to memory.
    var tail: [40]M = undefined;
    var nt: usize = 0;
    for (a.places) |p| if (p == .reg) if (p.reg.save) |off| {
        if (nt == tail.len) return no("outputs of inline assembly");
        const float = p.reg.ty.isSse();
        tail[nt] = .{
            .op = if (float) .fmove else .move,
            .size = switch (p.reg.ty) {
                .i8 => .b,
                .i16 => .w,
                .i32 => .l,
                .f32 => .s,
                .f64 => .d,
                else => return no("outputs of inline assembly"),
            },
            .s = .{ .reg = number(p.reg.loc) },
            .d = .{ .mem = .{ .base = number(a.save_at), .disp = @intCast(off) } },
        };
        nt += 1;
    };
    // Without a text it is a barrier for the compiler.
    if (std.mem.trim(u8, source, " \t\r\n;").len == 0 and nt == 0) return .{ .bytes = &.{}, .fixes = &.{}, .names = &.{} };
    if (comptime !assembler.have) return no("inline assembly (this compiler was built without zpm's assembler)");

    const operands = try arena.alloc(assembler.lib.inline_asm.Operand, a.places.len);
    var n: usize = 0;
    for (0..2) |inputs| {
        var it = if (inputs == 1) x.iterateInputs() else x.iterateOutputs();
        while (it.next()) |o| : (n += 1) operands[n] = .{ .name = o.name, .value = switch (a.places[n]) {
            .reg => |r| if (r.mem) .{ .mem = .{ .base = names[number(r.loc)] } } else .{ .reg = names[number(r.loc)] },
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
    if (main.len % 2 != 0) return no("inline assembly of an odd length");

    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(gpa);
    try bytes.appendSlice(gpa, main);
    for (tail[0..nt]) |m| {
        const o = as.encode(m) catch return no("outputs of inline assembly");
        for (o.w[0..o.n]) |w| {
            var buf: [2]u8 = undefined;
            std.mem.writeInt(u16, &buf, w, .big);
            try bytes.appendSlice(gpa, &buf);
        }
    }
    var fixes: std.ArrayList(Text.Fix) = .empty;
    defer fixes.deinit(gpa);
    var strings: std.ArrayList(u8) = .empty;
    defer strings.deinit(gpa);
    for (out.relocsOf(0)) |r| {
        if (r.minus != null or r.special != .none) return no("relocation of inline assembly");
        const kind: elf.R_68K = @fromBackingInt(r.kind);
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
            const at: u32 = @intCast(strings.items.len);
            try strings.appendSlice(gpa, y.name);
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
    return .{ .bytes = own, .fixes = own_fixes, .names = try strings.toOwnedSlice(gpa) };
}

/// How code reaches a symbol.
fn reach(cx: *const front.Ctx, sym: front.Sym) as.How {
    const zcu = cx.pt.zcu;
    const ip = &zcu.intern_pool;
    const pic = zcu.comp.config.pic;
    switch (sym) {
        .tls => |nav| return threadLocal(zcu, nav),
        .nav => |nav| if (ip.getNav(nav).getExtern(ip)) |e| {
            if (pic and e.visibility == .default and e.relocation == .any) return .got;
        },
        // The function may be in a shared library.
        .name => if (pic) return .got,
        else => {},
    }
    return if (pic) .relative else .absolute;
}

const Writer = struct {
    gpa: std.mem.Allocator,
    bytes: []u8,
    relocs: std.ArrayList(Mir.Reloc) = .empty,
    names: std.ArrayList(u8) = .empty,

    fn deinit(o: *Writer) void {
        o.relocs.deinit(o.gpa);
        o.names.deinit(o.gpa);
    }
    fn reloc(o: *Writer, at: u32, kind: elf.R_68K, to: Mir.Target, off: i64) Error!void {
        try o.relocs.append(o.gpa, .{ .at = at, .kind = kind, .target = to, .off = off });
    }
    fn name(o: *Writer, x: []const u8, weak: bool, hidden: bool) Error!Mir.Target {
        const at: u32 = @intCast(o.names.items.len);
        try o.names.appendSlice(o.gpa, x);
        return .{ .name = .{ .at = at, .len = @intCast(x.len), .weak = weak, .hidden = hidden } };
    }
    /// `to`: null for the table itself.
    fn address(o: *Writer, r: *const m68k.Code.Ref, to: ?Mir.Target) Error!void {
        const kind: elf.R_68K = switch (r.how) {
            .absolute => .@"32",
            .relative => .PC32,
            .plt => .PLT32,
            .got, .table => .GOT32,
            .thread => .TLS_LE32,
            .thread_table => .TLS_IE32,
            .thread_pair => .TLS_GD32,
            else => return no("address of a symbol"),
        };
        if (r.how == .table) return o.reloc(r.at, kind, try o.name("_GLOBAL_OFFSET_TABLE_", false, false), r.off);
        try o.reloc(r.at, kind, to orelse return no("address of a call"), r.off);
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

fn finish(cx: *const front.Ctx, self: InternPool.Nav.Index, func: *const ir.Func, p: *m68k.Code, syms: []const front.Sym, texts: []const ?Text, naked: bool) Error!Mir {
    const gpa = cx.gpa;
    // As much as it can be: an instruction has at most 11 words.
    var most: usize = @as(usize, p.n) * 22;
    var nrefs: usize = 0;
    for (p.m[0..p.n]) |*m| {
        if (m.op == .call_sym or m.op == .jmp_sym) {
            nrefs += 1;
            most += p.each_call[m.aux];
        }
        for ([_]as.Ea{ m.s, m.d }) |x| switch (x) {
            .name => nrefs += 1,
            .mem => |y| if (y.sym != none or y.how == .table) {
                nrefs += 1;
            },
            else => {},
        };
    }
    const bytes = try gpa.alloc(u8, most);
    defer gpa.free(bytes);
    const refs = try gpa.alloc(m68k.Code.Ref, nrefs);
    defer gpa.free(refs);
    p.bytes = bytes;
    p.refs = refs;
    try p.finish();

    var o: Writer = .{ .gpa = gpa, .bytes = bytes[0..p.len] };
    defer o.deinit();
    for (refs[0..p.nr]) |*r| {
        if (r.sym == none) {
            try o.address(r, null);
            continue;
        }
        const sym = syms[r.sym];
        if (!r.whole) {
            try o.address(r, if (sym == .name) try o.name(sym.name, false, false) else dataOf(sym));
            continue;
        }
        switch (sym) {
            // What stops for a debugger: trap #15.
            .breakpoint => std.mem.writeInt(u16, o.bytes[r.at..][0..2], 0x4e4f, .big),
            .assembly => {
                const t = &texts[r.sym].?;
                @memcpy(o.bytes[r.at..][0..t.bytes.len], t.bytes);
                for (t.fixes) |x| try o.reloc(r.at + x.at, x.kind, switch (x.target) {
                    .name => |y| try o.name(t.names[y.at..][0..y.len], y.weak, y.hidden),
                    .sym => |id| to: {
                        if (syms[id] == .tls and (@backingInt(x.kind) < @backingInt(elf.R_68K.TLS_GD32) or @backingInt(x.kind) > @backingInt(elf.R_68K.TLS_LE8)))
                            return no("inline assembly: address of a thread-local variable");
                        break :to dataOf(syms[id]) orelse return no("symbol in inline assembly");
                    },
                    .self => .{ .nav = self },
                }, x.off + @as(i64, if (x.target == .self) r.at else 0));
            },
            else => return no("call of data"),
        }
    }

    var marks: debug_lines.Marks = .{};
    defer marks.deinit(gpa);
    if (!cx.mod.strip) for (p.m[0..p.n], p.at[0..p.n]) |m, at| try marks.step(gpa, func, at, m.loc);
    const lines = try marks.finish(gpa, func, @intCast(o.bytes.len));
    errdefer gpa.free(lines);
    const frame = try gpa.alloc(m68k.Unwind, p.nu);
    errdefer gpa.free(frame);
    for (frame, p.unwind[0..p.nu]) |*to, x| to.* = .{ .at = p.at[x.at], .op = x.op };
    const own = try gpa.dupe(u8, o.bytes);
    errdefer gpa.free(own);
    const relocs = try o.relocs.toOwnedSlice(gpa);
    errdefer gpa.free(relocs);
    const strings = try o.names.toOwnedSlice(gpa);
    errdefer gpa.free(strings);
    return .{ .bytes = own, .relocs = relocs, .names = strings, .frame = frame, .naked = naked, .lines = lines };
}

/// Code the compiler makes from a type: the function that names the values of an enum. It takes
/// the value in d2 and d3 and gives back the name's address and length in d0 and d2, or a null
/// address.
pub fn generateLazy(lf: *link.File, pt: Zcu.PerThread, lazy_sym: link.File.LazySymbol, atom_index: link.File.AtomId, w: *std.Io.Writer, debug_output: link.File.DebugInfoOutput) link.EmitError!void {
    const zcu = pt.zcu;
    const ty: Type = .fromInterned(lazy_sym.ty);
    if (lf.cast(.elf2) == null) return zcu.codegenFailType(lazy_sym.ty, "M68k: the linker {t} is not supported", .{lf.tag});
    if (ty.zigTypeTag(zcu) != .@"enum") return zcu.codegenFailType(lazy_sym.ty, "M68k: no code for {f}", .{ty.fmt(zcu)});
    var code = tagNames(pt, ty) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoSpace, error.Unsupported => return zcu.codegenFailType(lazy_sym.ty, "M68k: @tagName of {f}", .{ty.fmt(zcu)}),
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
    const target = &zcu.comp.root_mod.resolved_target.result;
    const fields = ty.enumFields(zcu);
    const info = ty.intInfo(zcu);
    if (info.bits > 64) return error.Unsupported;
    const width: u32 = @intCast(8 * ty.abiSize(zcu));
    // Two comparisons, two jumps, three instructions for the name and the return for each, and
    // the ends.
    const room = fields.len * 8 + 4;
    const list = try gpa.alloc(M, room);
    defer gpa.free(list);
    const at = try gpa.alloc(u32, room + 1);
    defer gpa.free(at);
    const size = try gpa.alloc(u16, room);
    defer gpa.free(size);
    const labels = try gpa.alloc(u32, fields.len);
    defer gpa.free(labels);
    @memset(labels, none);
    const bytes = try gpa.alloc(u8, room * 22);
    defer gpa.free(bytes);
    var refs: [1]m68k.Code.Ref = undefined;
    var p: m68k.Code = .{ .m = list, .at = at, .size = size, .labels = labels, .bytes = bytes, .refs = &refs };
    const how: as.How = if (zcu.comp.config.pic) .relative else .absolute;
    if (fields.len != 0) try p.inst(.{ .op = .lea, .s = .{ .mem = .{ .sym = 0, .how = how } }, .d = .{ .reg = a0 } });
    var off: i64 = 0;
    for (0..fields.len) |k| {
        const x: i64 = switch (try codegen.lowerValue(pt, try pt.enumValueFieldIndex(ty, @intCast(k)), target)) {
            .immediate => |y| @bitCast(y),
            .undef, .none => 0,
            else => return error.Unsupported,
        };
        const v = if (width >= 64) x else if (info.signedness == .signed) ir.signExtend(x, width) else ir.zeroExtend(x, width);
        try p.inst(.{ .op = .cmp, .s = .{ .imm = ir.signExtend(v, 32) }, .d = .{ .reg = 3 } });
        try p.inst(.{ .op = .bcc, .cc = as.ne, .aux = @intCast(k) });
        if (width > 32) {
            try p.inst(.{ .op = .cmp, .s = .{ .imm = v >> 32 }, .d = .{ .reg = 2 } });
            try p.inst(.{ .op = .bcc, .cc = as.ne, .aux = @intCast(k) });
        }
        const len = fields.get(ip)[k].length(ip);
        try p.inst(.{ .op = .move, .s = .{ .imm = len }, .d = .{ .reg = 2 } });
        try p.inst(.{ .op = .move, .s = .{ .imm = off }, .d = .{ .reg = 0 } });
        try p.inst(.{ .op = .add, .s = .{ .reg = a0 }, .d = .{ .reg = 0 } });
        try p.inst(.{ .op = .rts });
        try p.label(@intCast(k));
        // The names stand in a row, each with a zero behind it.
        off += len + 1;
    }
    try p.inst(.{ .op = .move, .s = .{ .imm = 0 }, .d = .{ .reg = 0 } });
    try p.inst(.{ .op = .rts });
    try p.finish();

    var o: Writer = .{ .gpa = gpa, .bytes = bytes[0..p.len] };
    defer o.deinit();
    for (refs[0..p.nr]) |*r| try o.address(r, .{ .lazy = .{ .kind = .const_data, .ty = ty.toIntern() } });
    const own = try gpa.dupe(u8, o.bytes);
    errdefer gpa.free(own);
    return .{ .bytes = own, .relocs = try o.relocs.toOwnedSlice(gpa), .names = &.{}, .frame = &.{}, .naked = false, .lines = &.{} };
}
