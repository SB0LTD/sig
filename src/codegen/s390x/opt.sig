//! s390x (z/Architecture, 64 bits, from the z10 on), in every mode of optimization:
//! the machine code of zpm's optimizer (`sig_opt`) and where its addresses go. The translation to
//! the optimizer's form is ../opt.sig; zpm's assembler reads inline assembly.

const std = @import("std");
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
const stack_protector = @import("../stack_protector.sig");
const Type = @import("../../Type.sig");
const link = @import("../../link.sig");
const Mir = @import("Mir.sig");

const ir = opt.ir;
const z = opt.s390x;
const as = z.as;
const M = as.M;
const Ty = ir.Ty;
const none = ir.none;
const no = front.no;
const Error = front.Error;

/// Arguments: r2 to r6. Results: r2 and, in the compiler's own convention, r3.
const a0 = 2;
/// The generator leaves it to the sequences below.
const t1 = 1;
const fp = 11;
const lr = as.ra;
const sp = as.sp;
/// Keeps the address of the error return trace between functions.
const kept = 13;

/// Floats have registers.
fn hasFloats(target: *const std.Target) bool {
    return target.abi.float() != .soft;
}

fn context(pt: Zcu.PerThread, mod: *const Module, func_ty: InternPool.Index, air: Air, liveness: Air.Liveness) front.Ctx {
    const target = &mod.resolved_target.result;
    const float = hasFloats(target);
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
            .round = float,
            .fma = float,
            .sqrt = float,
            .float = float,
            .double = float,
            .clz = true,
            .ctz = true,
            .popcnt = target.cpu.has(.s390x, .minste3),
        },
        .arch = .{ .s390x = .{ .float = float } },
        .registers = if (float) &registers else &soft_registers,
        .va_list = .{ .kind = .s390x },
        // As zpm wants it: r14, which the way out reads again.
        .tail = ir.Loc.gp(lr),
        .trace = .{ .loc = ir.Loc.gp(kept) },
    };
}
/// What no function can be made without, or null.
fn missing(mod: *const Module) ?[]const u8 {
    const target = &mod.resolved_target.result;
    if (target.ofmt != .elf) return "this object format";
    return switch (mod.code_model) {
        .default, .small, .medium => null,
        else => "this code model",
    };
}

/// The function's code. There is no other way: what cannot be translated is an error.
pub fn generate(lf: *link.File, pt: Zcu.PerThread, func_index: InternPool.Index, air: *const Air, liveness: *const ?Air.Liveness) codegen.Error!Mir {
    const zcu = pt.zcu;
    const func = zcu.funcInfo(func_index);
    const mod = zcu.navFileScope(func.owner_nav).mod.?;
    if (lf.cast(.elf2) == null) return zcu.codegenFail(func.owner_nav, "s390x: the linker {t} is not supported", .{lf.tag});
    if (missing(mod)) |x| return zcu.codegenFail(func.owner_nav, "s390x: {s} not supported", .{x});
    var cx = context(pt, mod, func.ty, air.*, liveness.*.?);
    var out: Mir = undefined;
    front.why = "too large";
    if (try front.driveVars(&cx, &func, Job{ .cx = &cx, .func = &func, .out = &out })) return out;
    return zcu.codegenFail(func.owner_nav, "s390x: not supported: {s}", .{front.why});
}

/// For `front.Inliner`: a function that is not being generated yet.
pub fn summarize(pt: Zcu.PerThread, func_index: InternPool.Index, air: Air, liveness: Air.Liveness, job: front.Inliner.Kept.Job) Error!void {
    const zcu = pt.zcu;
    const func = zcu.funcInfo(func_index);
    const mod = zcu.navFileScope(func.owner_nav).mod.?;
    const cx = context(pt, mod, func.ty, air, liveness);
    return job.run(&cx);
}

/// The convention of the ELF ABI. The compiler's own one is the same for what fits a register;
/// larger values travel in registers there while r2 to r5 last, and come back in r2 and r3.
pub const Abi = struct {
    /// Floats have registers. Without them they are numbers of the same size.
    float: bool,

    const State = struct {
        gp: u8 = 0,
        fp: u8 = 0,
        stack: u32 = 0,
        /// Vector registers that arguments are in.
        vr: u32 = 0,
        /// The arguments have a name in the function's type.
        named: bool = true,
        /// r6 belongs to the caller: a function that jumps to another at its end cannot fill it.
        most: u8,

        fn general(s: *State) u32 {
            if (s.gp < s.most) {
                s.gp += 1;
                return ir.Loc.gp(a0 + s.gp - 1);
            }
            return s.memory();
        }
        fn float(s: *State) u32 {
            if (s.fp < 4) {
                s.fp += 1;
                return ir.Loc.sse(2 * (s.fp - 1));
            }
            return s.memory();
        }
        fn memory(s: *State) u32 {
            s.stack += 8;
            return ir.Loc.stack(s.stack - 8);
        }
    };

    pub fn convention(x: Abi, b: *front.Build, info: InternPool.Key.FuncType, more: []const Type, out: *front.Conv) Error!void {
        const zcu = b.cg.pt.zcu;
        const c = info.cc != .auto;
        var s: State = .{ .most = if (c) 5 else 4 };
        const ret: Type = .fromInterned(info.return_type);
        if (!ret.isNoReturn(zcu) and ret.hasRuntimeBits(zcu)) {
            if (c and vector_calls.isVector(b, ret)) {
                out.ret = if (try vector_calls.result(b, ret, .s390x)) |r| .{ .value = r } else .{ .memory = .{ .in = s.general() } };
            } else if (if (c) inMemory(b, ret) else b.tySize(ret) > 16) {
                out.ret = .{ .memory = .{ .in = s.general() } };
            } else {
                var r: State = .{ .most = 2 };
                out.ret = .{ .value = try place(b, ret, &r, c) };
            }
        }
        const types = info.param_types.get(&zcu.intern_pool);
        for (types, out.args[0..types.len]) |t, *o| {
            const ty: Type = .fromInterned(t);
            if (ty.hasRuntimeBits(zcu)) o.* = try place(b, ty, &s, c);
        }
        if (info.is_var_args) out.va = .{
            .stack = area,
            .named = s.stack,
            .gp = .{ .regs = &.{ 2, 3, 4, 5, 6 }, .used = s.gp },
            .sse = if (x.float) .{ .regs = &.{ 0, 2, 4, 6 }, .used = s.fp } else .{},
            .home = .prologue,
        };
        s.named = false;
        for (more, out.args[types.len..][0..more.len]) |ty, *o| {
            if (ty.hasRuntimeBits(zcu)) o.* = try place(b, ty, &s, c);
        }
        out.stack = s.stack;
        out.stack_align = 8;
    }
    /// The caller's room for registers, below the stack's arguments.
    const area = 160;

    /// Whether a function of C gives `ty` back in memory.
    fn inMemory(b: *front.Build, ty: Type) bool {
        const zcu = b.cg.pt.zcu;
        return switch (ty.zigTypeTag(zcu)) {
            .@"struct", .@"union" => ty.containerLayout(zcu) != .@"bitpack" or b.tySize(ty) > 8,
            .array => true,
            else => b.tySize(ty) > 8,
        };
    }

    fn place(b: *front.Build, ty: Type, s: *State, c: bool) Error!front.Passed {
        var r: front.Passed = .{ .extend = true };
        const zcu = b.cg.pt.zcu;
        const size = b.tySize(ty);
        if (c) {
            if (ty.zigTypeTag(zcu) == .vector) {
                var t = vector_calls.start(b, .s390x, false);
                t.gp = s.gp;
                t.sse = s.fp;
                t.vr = s.vr;
                t.stack = s.stack;
                const v = try vector_calls.argument(b, ty, &t, s.named);
                s.gp = @intCast(t.gp);
                s.fp = @intCast(t.sse);
                s.vr = t.vr;
                s.stack = t.stack;
                return v;
            }
            if (b.cg.can.float) if (floatOf(b, ty)) |bits| {
                if (bits <= 64) {
                    // An f16 is in the upper half of an f32: `Build.boxed`.
                    try r.pieces.add(s.float(), 0, if (bits <= 32) .f32 else .f64);
                    return r;
                }
            };
            switch (size) {
                1, 2, 4, 8 => {
                    // As one integer, whatever is in it: the last byte is the lowest.
                    try r.pieces.add(s.general(), 0, whole(b, ty, Ty.int(@intCast(size))));
                    return r;
                },
                else => {},
            }
            r.by_ref = true;
            try r.pieces.add(s.general(), 0, .i64);
            return r;
        }
        if (size > 16) {
            r.by_ref = true;
            try r.pieces.add(s.general(), 0, .i64);
            return r;
        }
        // Each part as it is.
        if (b.flat(ty)) |fl| if (fl.n != 0 and fl.n <= 2) {
            for (fl.ty[0..fl.n], fl.off[0..fl.n]) |t, off| {
                if (t.isVec()) return no("a vector as an argument");
                try r.pieces.add(if (t.isSse()) s.float() else s.general(), off, if (t.isSse() or t == .i64) t else whole(b, ty, t));
            }
            return r;
        };
        switch (size) {
            1, 2, 4, 8 => try r.pieces.add(s.general(), 0, Ty.int(@intCast(size))),
            else => {
                // From memory, in pieces that a register can be loaded with.
                var off: u32 = 0;
                while (off < size) {
                    const n = @min(8, std.math.floorPowerOfTwo(u64, size - off));
                    try r.pieces.add(s.general(), off, Ty.int(@intCast(n)));
                    off += @intCast(n);
                }
            },
        }
        return r;
    }
    /// The one part of a value fills its register.
    fn whole(b: *front.Build, ty: Type, t: Ty) Ty {
        const fl = b.flat(ty) orelse return t;
        return if (fl.n == 1 and !fl.ty[0].isSse()) .i64 else t;
    }
    /// A float, or a struct of nothing else.
    fn floatOf(b: *front.Build, ty: Type) ?u16 {
        const zcu = b.cg.pt.zcu;
        switch (ty.zigTypeTag(zcu)) {
            .float => return ty.floatBits(b.cg.target),
            .@"struct" => {
                if (ty.containerLayout(zcu) == .@"bitpack") return null;
                var one: ?u16 = null;
                for (0..ty.structFieldCount(zcu)) |i| {
                    if (ty.structFieldIsComptime(i, zcu)) continue;
                    const f = ty.fieldType(i, zcu);
                    if (!f.hasRuntimeBits(zcu)) continue;
                    if (one != null) return null;
                    one = floatOf(b, f) orelse return null;
                }
                const bits = one orelse return null;
                return if (b.tySize(ty) == bits / 8) bits else null;
            },
            else => return null,
        }
    }

    pub fn clobbers(x: Abi) front.Clobbers {
        // r0 to r5, r14; f0 to f7.
        return .{ .gp = 0x403f, .sse = if (x.float) 0x00ff else 0 };
    }
};

/// Only memcpy, memmove and memset: words, and nothing comes back but an address.
pub fn library(locs: []u32) front.Library {
    for (locs, 0..) |*l, i| l.* = ir.Loc.gp(@intCast(a0 + i));
    return .{ .cc = .s390x_sysv, .first = a0, .second = a0 + 1, .stack = 0 };
}
/// Where a function that names enum values takes the value and gives back the slice.
pub fn nameRegs(in: *[1]u32) [2]u32 {
    in[0] = ir.Loc.gp(a0);
    return .{ ir.Loc.gp(a0), ir.Loc.gp(a0 + 1) };
}

const soft_registers: front.AsmRegisters = without: {
    var r = registers;
    r.sse = &.{};
    break :without r;
};
const registers: front.AsmRegisters = .{
    .find = &find,
    // Never r0, which is no register in an address.
    .gp = &.{ 5, 4, 3, 2, 1, 6, 7, 8, 9, 10, 12 },
    .sse = &.{ 0, 2, 4, 6, 3, 5, 7, 8, 9, 10, 11, 12, 13, 14, 15 },
    .general = "ad",
    .memory = true,
    .saves = true,
};
fn find(name: []const u8) ?u32 {
    const x = if (name.len != 0 and name[0] == '%') name[1..] else name;
    if (x.len < 2 or x.len > 3) return null;
    const n = std.fmt.parseInt(u8, x[1..], 10) catch return null;
    if (n > 15 or x[1] == '+') return null;
    return switch (x[0]) {
        'r' => ir.Loc.gp(n),
        'f' => ir.Loc.sse(n),
        else => null,
    };
}
const gp_names = [16][]const u8{ "r0", "r1", "r2", "r3", "r4", "r5", "r6", "r7", "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15" };
const fp_names = [16][]const u8{ "f0", "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "f10", "f11", "f12", "f13", "f14", "f15" };
fn nameOf(loc: u32) []const u8 {
    const l: ir.Loc = @bitCast(loc);
    return if (l.kind == .sse) fp_names[l.n] else gp_names[l.n];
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
        const cpu = &cx.target.cpu;
        var s: ir.Scratch = .{ .mem = mem };
        var f: ir.Func = undefined;
        var b = try front.start(cx, &s, &f, insts);
        try checkAssembly(&f, b.syms[0..b.nsym], b.cc == .naked);
        if (zcu.inliner) |*in| try in.run(&b, j.func.owner_nav, &s);
        front.why = "optimization";
        try opt.optimize(&f, &s, .{ .off = front.passesOff(zcu.comp) });

        const syms = b.syms[0..b.nsym];
        const each_sym = try gpa.alloc(u16, syms.len);
        defer gpa.free(each_sym);
        const each_call = try gpa.alloc(u16, syms.len);
        defer gpa.free(each_call);
        const offsets = try gpa.alloc(z.Code.Offset, syms.len);
        defer gpa.free(offsets);
        const texts = try gpa.alloc(?Text, syms.len);
        @memset(texts, null);
        defer {
            for (texts) |*x| if (x.*) |*t| t.deinit(gpa);
            gpa.free(texts);
        }
        for (syms, each_sym, each_call, offsets, texts) |x, *n, *m, *how, *t| {
            n.*, how.* = switch (reach(cx, x)) {
                .relative => .{ 6, .half },
                .table => .{ 6, .behind },
                .thread => .{ 36, .inside },
                .thread_table => .{ 24, .behind },
            };
            m.* = 6;
            switch (x) {
                .breakpoint => m.* = 2,
                .guard => {
                    var buf: [20]u8 = undefined;
                    m.* = @intCast((stack_protector.code(cx.target, &buf) orelse return no("a guard value")).len);
                },
                .vector => m.* = 6,
                .assembly => |a| {
                    t.* = try assemble(cx, a, syms);
                    m.* = std.math.cast(u16, t.*.?.bytes.len) orelse return no("long inline assembly");
                },
                else => {},
            }
        }

        front.why = "s390x";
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
        const unwind = try gpa.alloc(z.Unwind, room);
        defer gpa.free(unwind);
        var sink: z.Code = .{
            .m = list,
            .at = at,
            .size = size,
            .labels = labels,
            .bytes = &.{},
            .refs = &.{},
            .each_sym = each_sym,
            .each_call = each_call,
            .offsets = offsets,
            .unwind = unwind,
        };
        // Two bytes each.
        for (0..cx.mod.patchable_function_entry) |_| try sink.inst(.{ .op = .bcr });
        const cc = cx.fn_type.fnCallingConvention(zcu);
        try z.generate(&f, &s, .{
            .distinct_ops = cpu.has(.s390x, .distops),
            .load_store_on_cond = cpu.has(.s390x, .loc),
            .miscellaneous_extensions_3 = cpu.has(.s390x, .minste3),
            .frame = cc != .naked and !cx.mod.omit_frame_pointer,
            .varargs = zcu.typeToFunc(cx.fn_type).?.is_var_args,
            .floats = cx.can.float,
            .naked = cc == .naked,
            .probe = cx.mod.stack_check,
        }, &sink);
        front.why = "a far jump";
        var vars = try debug_vars.collect(cx.gpa, &f, b.vars[0..b.nvar]);
        errdefer vars.deinit(cx.gpa);
        j.out.* = try finish(cx, &f, &sink, syms, texts, cc == .naked);
        j.out.vars = vars;
    }
};

/// Operands in registers that have a purpose of their own.
fn checkAssembly(f: *const ir.Func, syms: []const front.Sym, naked: bool) Error!void {
    if (naked) return;
    for (syms) |x| if (x == .assembly) for (x.assembly.places) |p| if (p == .reg) switch (number(p.reg.loc)) {
        fp, lr, sp => return no("operand of inline assembly in r11, r14 or r15"),
        else => {},
    };
    for (f.insts[0..f.n], 0..) |*i, v| if (i.op == .call and i.aux != none and syms[i.aux] == .assembly) {
        if (f.call(@intCast(v)).gp_clobber & ((1 << fp) | (1 << sp)) != 0) return no("inline assembly that changes r11 or r15");
    };
}

/// Inline assembly as machine code.
const Text = struct {
    bytes: []u8,
    fixes: []Fix,
    names: []u8,

    const Fix = struct {
        at: u32,
        kind: elf.R_390,
        off: i64,
        target: union(enum) {
            /// Of the function's symbols.
            sym: u32,
            /// In `names`.
            name: Mir.Name,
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
    // Outputs that go to memory, behind the text.
    var tail: [32]M = undefined;
    var nt: usize = 0;
    for (a.places) |p| if (p == .reg) if (p.reg.save) |off| {
        if (nt == tail.len) return no("outputs of inline assembly");
        tail[nt] = .{ .op = switch (p.reg.ty) {
            .i8 => .stc,
            .i16 => .sth,
            .i32 => .st,
            .i64 => .stg,
            .f32 => .ste,
            .f64 => .std,
            else => return no("outputs of inline assembly"),
        }, .d = number(p.reg.loc), .a = number(a.save_at), .imm = off };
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
            .reg => |r| if (r.mem) .{ .mem = .{ .base = nameOf(r.loc) } } else .{ .reg = nameOf(r.loc) },
            .imm => |v| .{ .imm = v },
            .sym => |v| .{ .symbol = .{ .name = try arena.print(prefix ++ "{d}", .{v.id}), .addend = v.off } },
        } };
    }
    var code = assembler.inlined(gpa, source, operands[0..n], .{ .arch = .s390x, .format = .elf }, &message) catch |e| switch (e) {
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
        const w = as.encode(m) catch return no("outputs of inline assembly");
        var buf: [6]u8 = undefined;
        as.put(w, &buf) catch return no("outputs of inline assembly");
        try bytes.appendSlice(gpa, buf[0..w.len]);
    }
    var fixes: std.ArrayList(Text.Fix) = .empty;
    defer fixes.deinit(gpa);
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(gpa);
    for (out.relocsOf(0)) |r| {
        if (r.minus != null or r.special != .none) return no("relocation of inline assembly");
        if (r.target != .symbol) return no("inline assembly with an address of its own");
        const y = &out.symbols[r.target.symbol];
        if (y.place != .undefined) return no("inline assembly with an address of its own");
        const kind: elf.R_390 = @fromBackingInt(r.kind);
        try fixes.append(gpa, .{ .at = @intCast(r.offset), .kind = kind, .off = r.addend, .target = target: {
            if (std.mem.startsWith(u8, y.name, prefix)) if (std.fmt.parseInt(u32, y.name[prefix.len..], 10) catch null) |id| if (id < syms.len) break :target .{ .sym = id };
            const at: u32 = @intCast(names.items.len);
            try names.appendSlice(gpa, y.name);
            break :target .{ .name = .{
                .at = at,
                .len = @intCast(y.name.len),
                .weak = y.binding == .weak,
                .hidden = y.visibility == .hidden or y.visibility == .internal,
            } };
        } });
    }
    const own = try bytes.toOwnedSlice(gpa);
    errdefer gpa.free(own);
    const own_fixes = try fixes.toOwnedSlice(gpa);
    errdefer gpa.free(own_fixes);
    return .{ .bytes = own, .fixes = own_fixes, .names = try names.toOwnedSlice(gpa) };
}

/// How code finds the address of a symbol.
const Reach = enum {
    /// larl: not further than 4 GB, and even; the linker gives nothing an odd address.
    relative,
    /// lgrl, from the linker's table.
    table,
    /// The thread pointer from its access registers, and a known distance, which stands in the code.
    thread,
    /// The same with the distance in the linker's table.
    thread_table,
};
fn reach(cx: *const front.Ctx, sym: front.Sym) Reach {
    const zcu = cx.pt.zcu;
    const ip = &zcu.intern_pool;
    const config = &zcu.comp.config;
    switch (sym) {
        .tls => |nav| return if (ip.getNav(nav).getExtern(ip) != null or (config.pic and config.output_mode != .Exe)) .thread_table else .thread,
        .nav => |nav| if (ip.getNav(nav).getExtern(ip) != null) return .table,
        // A variable of C's library may be in another file.
        .name => return .table,
        else => {},
    }
    return .relative;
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
    /// Gives back where the next one goes.
    fn put(o: *Writer, at: u32, m: M) Error!u32 {
        const w = as.encode(m) catch return no("offset from a symbol");
        as.put(w, o.bytes[at..]) catch return no("offset from a symbol");
        return at + w.len;
    }
    fn reloc(o: *Writer, at: u32, kind: elf.R_390, to: Mir.Target, off: i64) Error!void {
        try o.relocs.append(o.gpa, .{ .at = at, .kind = kind, .target = to, .off = off });
    }
    fn name(o: *Writer, x: []const u8, weak: bool, hidden: bool) Error!Mir.Target {
        const at: u32 = @intCast(o.names.items.len);
        try o.names.appendSlice(o.gpa, x);
        return .{ .name = .{ .at = at, .len = @intCast(x.len), .weak = weak, .hidden = hidden } };
    }
    /// An instruction whose last four bytes are half the distance to `to`.
    fn long(o: *Writer, at: u32, first: u16, kind: elf.R_390, to: Mir.Target, off: i64) Error!u32 {
        std.mem.writeInt(u16, o.bytes[at..][0..2], first, .big);
        @memset(o.bytes[at + 2 ..][0..4], 0);
        // It counts from the instruction, the relocation from its own place.
        try o.reloc(at + 2, kind, to, off + 2);
        return at + 6;
    }
    /// `last`: a jump.
    fn call(o: *Writer, at: u32, to: Mir.Target, last: bool) Error!void {
        // brcl 15 or brasl r14
        _ = try o.long(at, if (last) 0xc0f4 else 0xc0e5, .PLT32DBL, to, 0);
    }
    fn larl(d: u8) u16 {
        return 0xc000 | (@as(u16, d) << 4);
    }
    fn lgrl(d: u8) u16 {
        return 0xc408 | (@as(u16, d) << 4);
    }
    /// Uses only r1 besides `d`, and keeps the condition code.
    fn address(o: *Writer, r: *const z.Code.Ref, how: Reach, to: Mir.Target) Error!void {
        const d = r.m.d;
        const off = r.m.imm;
        if (d == 0 or d == t1) return no("address of a symbol in r0 or r1");
        var at = r.at;
        switch (how) {
            .relative => {
                const odd = off & 1;
                at = try o.long(at, larl(d), .PC32DBL, to, off - odd);
                if (odd != 0) at = try o.put(at, .{ .op = .la, .d = d, .a = d, .imm = odd });
            },
            .table => {
                at = try o.long(at, lgrl(d), .GOTENT, to, 0);
                at = try o.behind(at, d, off);
            },
            .thread => {
                at = try o.pointer(at, d);
                // bras r1 over the number, which r1 is the address of then.
                @memcpy(o.bytes[at..][0..4], &[4]u8{ 0xa7, 0x15, 0, 6 });
                @memset(o.bytes[at + 4 ..][0..8], 0);
                try o.reloc(at + 4, .TLS_LE64, to, off);
                at = try o.put(at + 12, .{ .op = .lg, .d = t1, .a = t1 });
                at = try o.put(at, .{ .op = .la, .d = d, .a = t1, .b = d });
            },
            .thread_table => {
                at = try o.pointer(at, d);
                at = try o.long(at, lgrl(t1), .TLS_IEENT, to, 0);
                at = try o.put(at, .{ .op = .la, .d = d, .a = t1, .b = d });
                at = try o.behind(at, d, off);
            },
        }
        if (at != r.at + r.size) return no("the size of an address");
    }
    /// d <- the thread pointer
    fn pointer(o: *Writer, at0: u32, d: u8) Error!u32 {
        var at = try o.put(at0, .{ .op = .ear, .d = d, .a = 0 });
        at = try o.put(at, .{ .op = .sllg, .d = d, .a = d, .imm = 32 });
        return o.put(at, .{ .op = .ear, .d = d, .a = 1 });
    }
    /// As long as `z.Code.more` says.
    fn behind(o: *Writer, at0: u32, d: u8, off: i64) Error!u32 {
        if (off == 0) return at0;
        if (as.fits(off, 20)) {
            // lay, always the long form.
            const low: u16 = @intCast(off & 0xfff);
            const high: u16 = @intCast((off >> 12) & 0xff);
            const at = o.bytes[at0..];
            std.mem.writeInt(u16, at[0..2], 0xe300 | (@as(u16, d) << 4), .big);
            std.mem.writeInt(u16, at[2..4], (@as(u16, d) << 12) | low, .big);
            std.mem.writeInt(u16, at[4..6], (high << 8) | 0x71, .big);
            return at0 + 6;
        }
        const at = try o.put(at0, .{ .op = .lgfi, .d = t1, .imm = off });
        return o.put(at, .{ .op = .la, .d = d, .a = t1, .b = d });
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

fn finish(cx: *const front.Ctx, func: *const ir.Func, p: *z.Code, syms: []const front.Sym, texts: []const ?Text, naked: bool) Error!Mir {
    const gpa = cx.gpa;
    // As much as it can be: an opposite comparison over a long jump is the most.
    var most: usize = 0;
    var nrefs: usize = 0;
    for (p.m[0..p.n]) |m| switch (m.op) {
        .sym => {
            nrefs += 1;
            most += p.each_sym[m.aux] + 10;
        },
        .call, .tail => {
            nrefs += 1;
            most += p.each_call[m.aux];
        },
        else => most += 12,
    };
    const bytes = try gpa.alloc(u8, most);
    defer gpa.free(bytes);
    const refs = try gpa.alloc(z.Code.Ref, nrefs);
    defer gpa.free(refs);
    p.bytes = bytes;
    p.refs = refs;
    try p.finish();

    var o: Writer = .{ .gpa = gpa, .bytes = bytes[0..p.len] };
    defer o.deinit();
    for (refs[0..p.nr]) |*r| {
        const sym = syms[r.m.aux];
        if (r.m.op == .sym) {
            const to = switch (sym) {
                .name => |x| try o.name(x, false, false),
                else => dataOf(sym) orelse return no("address of something without one"),
            };
            try o.address(r, reach(cx, sym), to);
            continue;
        }
        const last = r.m.op == .tail;
        switch (sym) {
            .nav => |x| try o.call(r.at, .{ .nav = x }, last),
            .lazy_code => |x| try o.call(r.at, .{ .lazy = .{ .kind = .code, .ty = x } }, last),
            .name => |x| try o.call(r.at, try o.name(x, false, false), last),
            // What stops for a debugger.
            .breakpoint => std.mem.writeInt(u16, o.bytes[r.at..][0..2], 1, .big),
            .assembly => {
                const t = &texts[r.m.aux].?;
                @memcpy(o.bytes[r.at..][0..t.bytes.len], t.bytes);
                for (t.fixes) |x| try o.reloc(r.at + x.at, x.kind, switch (x.target) {
                    .name => |y| try o.name(t.names[y.at..][0..y.len], y.weak, y.hidden),
                    .sym => |id| to: {
                        if (syms[id] == .tls) switch (x.kind) {
                            .TLS_GD32, .TLS_GD64, .TLS_GOTIE12, .TLS_GOTIE20, .TLS_GOTIE32, .TLS_GOTIE64, .TLS_IE32, .TLS_IE64, .TLS_IEENT, .TLS_LE32, .TLS_LE64 => {},
                            else => return no("inline assembly: address of a thread-local variable"),
                        };
                        break :to dataOf(syms[id]) orelse return no("symbol in inline assembly");
                    },
                }, x.off);
            },
            .guard => {
                var buf: [20]u8 = undefined;
                const text = stack_protector.code(cx.target, &buf) orelse return no("a guard value");
                @memcpy(o.bytes[r.at..][0..text.len], text);
            },
            .uav, .lazy, .tls, .cas16, .count, .pause, .prefetch => return no("call of data"),
            .vector => |x| @memcpy(o.bytes[r.at..][0..6], &(x.code(cx.target) orelse return no("a vector register"))),
        }
    }

    var marks: debug_lines.Marks = .{};
    defer marks.deinit(gpa);
    if (!cx.mod.strip) for (p.m[0..p.n], p.at[0..p.n]) |m, at| try marks.step(gpa, func, at, m.loc);
    const lines = try marks.finish(gpa, func, @intCast(o.bytes.len));
    errdefer gpa.free(lines);
    const frame = try gpa.alloc(z.Unwind, p.nu);
    errdefer gpa.free(frame);
    for (frame, p.unwind[0..p.nu]) |*to, x| to.* = .{ .at = p.at[x.at], .op = x.op };
    const own = try gpa.dupe(u8, o.bytes);
    errdefer gpa.free(own);
    const relocs = try o.relocs.toOwnedSlice(gpa);
    errdefer gpa.free(relocs);
    const names = try o.names.toOwnedSlice(gpa);
    errdefer gpa.free(names);
    return .{ .bytes = own, .relocs = relocs, .names = names, .frame = frame, .naked = naked, .lines = lines };
}

/// Code the compiler makes from a type: the function that names the values of an enum. It takes
/// the value in r2 and gives back the name's address and length there and in r3, or a null address.
pub fn generateLazy(lf: *link.File, pt: Zcu.PerThread, lazy_sym: link.File.LazySymbol, atom_index: link.File.AtomId, w: *std.Io.Writer, debug_output: link.File.DebugInfoOutput) link.EmitError!void {
    const zcu = pt.zcu;
    const ty: Type = .fromInterned(lazy_sym.ty);
    if (lf.cast(.elf2) == null) return zcu.codegenFailType(lazy_sym.ty, "s390x: the linker {t} is not supported", .{lf.tag});
    if (ty.zigTypeTag(zcu) != .@"enum") return zcu.codegenFailType(lazy_sym.ty, "s390x: no code for {f}", .{ty.fmt(zcu)});
    var code = tagNames(pt, ty) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoSpace, error.Unsupported => return zcu.codegenFailType(lazy_sym.ty, "s390x: @tagName of {f}", .{ty.fmt(zcu)}),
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
    const mod = zcu.comp.root_mod;
    const target = &mod.resolved_target.result;
    const fields = ty.enumFields(zcu);
    const info = ty.intInfo(zcu);
    if (info.bits > 64) return error.Unsupported;
    const width: u32 = @intCast(8 * ty.abiSize(zcu));
    // Three constants, an addition, a comparison, a branch and a return for each, and the ends.
    const room = fields.len * (3 * as.li_max + 4) + 8;
    const list = try gpa.alloc(M, room);
    defer gpa.free(list);
    const at = try gpa.alloc(u32, room + 1);
    defer gpa.free(at);
    const size = try gpa.alloc(u16, room);
    defer gpa.free(size);
    const labels = try gpa.alloc(u32, fields.len);
    defer gpa.free(labels);
    @memset(labels, none);
    const bytes = try gpa.alloc(u8, room * 12);
    defer gpa.free(bytes);
    var refs: [1]z.Code.Ref = undefined;
    var p: z.Code = .{ .m = list, .at = at, .size = size, .labels = labels, .bytes = bytes, .refs = &refs };
    var buf: [as.li_max]M = undefined;
    const names = 4;
    if (fields.len != 0) try p.inst(.{ .op = .sym, .d = names, .aux = 0 });
    var off: i64 = 0;
    for (0..fields.len) |k| {
        const x: i64 = switch (try codegen.lowerValue(pt, try pt.enumValueFieldIndex(ty, @intCast(k)), target)) {
            .immediate => |y| @bitCast(y),
            .undef, .none => 0,
            else => return error.Unsupported,
        };
        const v = if (width >= 64) x else if (info.signedness == .signed) ir.signExtend(x, width) else ir.zeroExtend(x, width);
        for (as.li(t1, v, &buf)) |m| try p.inst(m);
        try p.inst(.{ .op = .cgr, .a = a0, .b = t1 });
        // Unless they are equal.
        try p.inst(.{ .op = .brc, .c = 6, .aux = @intCast(k) });
        for (as.li(a0, off, &buf)) |m| try p.inst(m);
        try p.inst(.{ .op = .agr, .d = a0, .a = names });
        const len = fields.get(ip)[k].length(ip);
        for (as.li(a0 + 1, len, &buf)) |m| try p.inst(m);
        try p.inst(.{ .op = .bcr, .c = 15, .a = lr });
        try p.label(@intCast(k));
        // The names stand in a row, each with a zero behind it.
        off += len + 1;
    }
    try p.inst(.{ .op = .lghi, .d = a0 });
    try p.inst(.{ .op = .bcr, .c = 15, .a = lr });
    try p.finish();

    var o: Writer = .{ .gpa = gpa, .bytes = bytes[0..p.len] };
    defer o.deinit();
    for (refs[0..p.nr]) |*r| try o.address(r, .relative, .{ .lazy = .{ .kind = .const_data, .ty = ty.toIntern() } });
    const own = try gpa.dupe(u8, o.bytes);
    errdefer gpa.free(own);
    return .{ .bytes = own, .relocs = try o.relocs.toOwnedSlice(gpa), .names = &.{}, .frame = &.{}, .naked = false, .lines = &.{} };
}
