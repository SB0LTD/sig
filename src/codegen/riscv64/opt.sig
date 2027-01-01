//! RISC-V, 64 and 32 bits, in every mode of optimization: the machine code of zpm's
//! optimizer (`sig_opt`) and where its addresses go. The translation to the optimizer's form is
//! ../opt.sig; inline assembly is asm.sig.

const std = @import("std");
const shell = @import("../shell.sig");
const opt = @import("sig_opt");
const front = @import("../opt.sig");
const codegen = @import("../../codegen.sig");
const Air = @import("../../Air.sig");
const Zcu = @import("../../Zcu.sig");
const InternPool = @import("../../InternPool.sig");
const Module = @import("../../Module.sig");
const stack_protector = @import("../stack_protector.sig");
const Type = @import("../../Type.sig");
const link = @import("../../link.sig");
const floatAbi = @import("../../link/riscv.sig").floatAbi;
const text = @import("asm.sig");
const coverage = @import("../coverage.sig");
const Dwarf2 = link.File.Dwarf2;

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
/// Keeps the address of the error return trace between functions; with sixteen registers s1 does.
const s11 = 27;
const s1 = 9;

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
    /// Where the code behind each counting for `-ffuzz` is.
    points: []const u32 = &.{},
    /// Nobody knows its frame: callers end there.
    naked: bool = false,

    pub const Reloc = struct { at: u32, kind: text.Kind, target: Target, off: i64 = 0, hi: u32 = 0, count: bool = false };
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
        gpa.free(c.points);
        c.* = undefined;
    }

    /// How a caller's registers are found from any place in the code. `dw`: a writer of either linker.
    pub fn unwinding(c: *const Code, dw: anytype) !void {
        if (c.naked) try dw.genCfa(0, .{ .undefined = as.ra });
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
    }
    /// The function in the debug information, apart from its lines.
    pub fn describe(c: *const Code, dw: anytype, varargs: bool) !void {
        try c.unwinding(dw);
        for (0..2) |turn| {
            for (c.vars) |x| if (x.arg == (turn == 0)) {
                const name = c.names[x.name.at..][0..x.name.len];
                const Loc = if (@TypeOf(dw) == *Dwarf2.WipFunc.Debug) Dwarf2.Loc else link.File.Dwarf.Loc;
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
        const ef = lf.cast(.elf) orelse return c.emit2(lf, pt, atom_index, w);
        const zo = ef.zigObjectPtr().?;
        const self = @backingInt(atom_index);
        const first_point = pt.zcu.fuzz_points.items.len;
        try w.writeAll(c.bytes);
        // Names for the instructions with an upper half, which the lower halves refer to.
        const Label = struct { at: u32, sym: u32 };
        var labels: std.ArrayList(Label) = .empty;
        defer labels.deinit(gpa);
        for (c.relocs) |r| {
            const kind = inFile(r.kind);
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
                .addend = if (low) 0 else if (r.count) r.off + @as(i64, @intCast(first_point)) else r.off,
            }, zo);
        }
    }
    /// As ELF calls it.
    fn inFile(kind: text.Kind) std.elf.R_RISCV {
        return switch (kind) {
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
    }
    /// The same for the newer linker.
    fn emit2(c: *const Code, lf: *link.File, pt: Zcu.PerThread, atom_index: link.File.AtomId, w: *std.Io.Writer) link.EmitError!void {
        const gpa = pt.zcu.gpa;
        const elf = lf.cast(.elf2).?;
        const first_point: i64 = @intCast(pt.zcu.fuzz_points.items.len);
        try w.writeAll(c.bytes);
        // The instructions with an upper half, and what stands for them in an object.
        const Upper = struct { at: u32, kind: std.elf.R_RISCV, sym: link.File.SymbolId, addend: i64, label: ?link.File.SymbolId };
        var uppers: std.ArrayList(Upper) = .empty;
        defer uppers.deinit(gpa);
        for (c.relocs) |r| {
            const kind = inFile(r.kind);
            if (r.kind == .pc_lo_i or r.kind == .pc_lo_s) {
                var k = uppers.items.len;
                const upper = while (k > 0) {
                    k -= 1;
                    if (uppers.items[k].at == r.hi) break uppers.items[k];
                } else unreachable; // both halves are made together
                if (upper.label) |label| {
                    try elf.addAtomReloc(atom_index, r.at, label, 0, .{ .RISCV = kind });
                } else {
                    try elf.addRiscvLowReloc(atom_index, r.at, @as(i64, r.at) - r.hi, upper.kind, upper.sym, upper.addend, r.kind == .pc_lo_s);
                }
                continue;
            }
            const sym: link.File.SymbolId = switch (r.target) {
                .nav => |x| try lf.navSymbol(x),
                .uav => |x| try lf.uavSymbol(pt, x.val, Type.fromInterned(x.orig_ty).ptrAlignment(pt.zcu)),
                .lazy => |x| try elf.lazySymbol(x),
                .name => |x| try elf.externSymbol(.{
                    .name = c.names[x.at..][0..x.len],
                    .lib_name = null,
                    .type = switch (r.kind) {
                        .call, .jal, .branch => .FUNC,
                        else => .NOTYPE,
                    },
                }),
            };
            const addend = if (r.count) r.off + first_point else r.off;
            switch (r.kind) {
                .pc_hi, .got_hi, .tls_got_hi, .tls_gd_hi => try uppers.append(gpa, .{
                    .at = r.at,
                    .kind = kind,
                    .sym = sym,
                    .addend = addend,
                    .label = if (elf.needsRiscvLabels()) try elf.riscvLabel(atom_index, r.at) else null,
                }),
                else => {},
            }
            try elf.addAtomReloc(atom_index, r.at, sym, addend, .{ .RISCV = kind });
        }
    }
};

fn context(pt: Zcu.PerThread, mod: *const Module, func_ty: InternPool.Index, air: Air, liveness: Air.Liveness) front.Ctx {
    const target = &mod.resolved_target.result;
    const cpu = &target.cpu;
    const abi: Abi = .of(target);
    const few = cpu.has(.riscv, .e);
    // Where a float has the registers of a convention without floats, a processor of 32 bits
    // needs two for an f64: such programs compute with the library.
    const float = cpu.has(.riscv, .f) and (abi.word == 8 or abi.float >= 4);
    const double = cpu.has(.riscv, .d) and (abi.word == 8 or abi.float >= 8);
    return .{
        .gpa = pt.zcu.gpa,
        .pt = pt,
        .air = air,
        .liveness = liveness,
        .mod = mod,
        .target = target,
        .fn_type = .fromInterned(func_ty),
        // What takes the Zbb extension is a few more instructions without it.
        .can = .{ .strict = @import("../../cfront/cfront.sig").strict(&target.cpu), .vec = false, .round = float, .fma = float, .sqrt = float, .float = float, .double = double, .clz = true, .ctz = true, .popcnt = true },
        .arch = .{ .riscv64 = abi },
        .registers = if (few) &few_registers else &registers,
        .va_list = .{ .kind = .pointer, .max_align = if (abi.word == 8) 16 else if (few) 4 else 8 },
        // As zpm wants it: the return address, which the epilogue reads again.
        .tail = ir.Loc.gp(as.ra),
        .trace = .{ .loc = ir.Loc.gp(if (few) s1 else s11) },
        .vars = mod.optimize_mode == .debug and !mod.strip,
    };
}
/// What makes any function impossible, or null.
fn missing(target: *const std.Target) ?[]const u8 {
    if (target.cpu.has(.riscv, .e) and target.cpu.has(.riscv, .d)) return "the extensions E and D together are";
    return null;
}
fn hasAtomics(target: *const std.Target) bool {
    return target.cpu.has(.riscv, .a) or (target.cpu.has(.riscv, .zaamo) and target.cpu.has(.riscv, .zalrsc));
}

/// The function's code. There is no other way: what cannot be translated is an error.
pub fn generate(lf: *link.File, pt: Zcu.PerThread, func_index: InternPool.Index, air: *const Air, liveness: *const ?Air.Liveness) codegen.Error!Code {
    const zcu = pt.zcu;
    const func = zcu.funcInfo(func_index);
    const mod = zcu.navFileScope(func.owner_nav).mod.?;
    if (lf.cast(.elf) == null and lf.cast(.elf2) == null) return zcu.codegenFail(func.owner_nav, "RISC-V: {t} files are not supported", .{lf.tag});
    if (shell.refusal(zcu, &mod.resolved_target.result, func.ty)) |x| return zcu.codegenFail(func.owner_nav, "not supported: {s}", .{x});
    if (missing(&mod.resolved_target.result)) |x| return zcu.codegenFail(func.owner_nav, "RISC-V: {s} not supported", .{x});
    var cx = context(pt, mod, func.ty, air.*, liveness.*.?);
    cx.func = &func;
    var out: Code = undefined;
    front.why = "too large";
    if (try front.drive(&cx, &func, Job{ .cx = &cx, .func = &func, .out = &out })) {
        errdefer out.deinit(zcu.gpa);
        try shell.wrap(zcu, mod, func.ty, &out);
        return out;
    }
    return zcu.codegenFail(func.owner_nav, "RISC-V: not supported: {s}", .{front.why});
}

/// For `front.Inliner`: a function that is not being generated yet.
pub fn summarize(pt: Zcu.PerThread, func_index: InternPool.Index, air: Air, liveness: Air.Liveness, job: front.Inliner.Kept.Job) Error!void {
    const zcu = pt.zcu;
    const func = zcu.funcInfo(func_index);
    const mod = zcu.navFileScope(func.owner_nav).mod.?;
    const cx = context(pt, mod, func.ty, air, liveness);
    return job.run(&cx);
}

/// The calling conventions lp64, lp64f, lp64d, lp64e, ilp32, ilp32f, ilp32d and ilp32e of the
/// psABI. The compiler's own convention is the same.
pub const Abi = struct {
    /// Bytes of a general register.
    word: u8,
    /// Sixteen registers: six arguments.
    few: bool,
    /// Floats of up to so many bytes travel in registers of their own.
    float: u8,
    /// The float registers are not wider than that: what calls keep, they keep whole.
    keeps: bool,

    fn of(target: *const std.Target) Abi {
        const float: u8 = switch (floatAbi(target)) {
            .soft => 0,
            .single => 4,
            .double, .quad => 8,
        };
        return .{
            .word = if (target.ptrBitWidth() == 32) 4 else 8,
            .few = target.cpu.has(.riscv, .e),
            .float = float,
            .keeps = float == 8 or (float == 4 and !target.cpu.has(.riscv, .d)),
        };
    }
    fn args(x: Abi) u8 {
        return if (x.few) 6 else 8;
    }
    /// What the stack pointer is a multiple of.
    fn stackAlign(x: Abi) u32 {
        return if (x.few) x.word else 16;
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
            if (b.tySize(ret) > 2 * x.word and !x.inFloats(b, ret, c)) {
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
            .stack = @as(u32, x.args()) * x.word,
            .named = s.stack,
            .gp = .{ .regs = (&[_]u8{ 10, 11, 12, 13, 14, 15, 16, 17 })[0..x.args()], .used = s.gp },
            .home = .prologue,
        };
        for (more, out.args[types.len..][0..more.len]) |ty, *o| {
            if (ty.hasRuntimeBits(zcu)) o.* = try x.place(b, ty, &s, false, c);
        }
        out.stack = std.mem.alignForward(u32, s.stack, x.stackAlign());
        out.stack_align = x.stackAlign();
    }

    /// Whether a result has float registers. Two doubles do, and are four words of a processor of 32 bits.
    fn inFloats(x: Abi, b: *front.Build, ty: Type, c: bool) bool {
        var p: Parts = .{};
        if (x.float == 0 or !x.parts(b, ty, 0, &p) or p.n == 0) return false;
        for (p.size[0..p.n], p.float[0..p.n]) |n, float| if (float and n == 2 and !c) return false;
        return p.float[0] or (p.n == 2 and p.float[1]);
    }

    /// `named`: not a variable argument. `c`: another language's compiler has to agree.
    fn place(x: Abi, b: *front.Build, ty: Type, s: *State, named: bool, c: bool) Error!front.Passed {
        var r: front.Passed = .{ .extend = true };
        const zcu = b.cg.pt.zcu;
        const size = b.tySize(ty);
        // Only the size of a vector counts. One of a few bytes is a number, whose lowest byte C has at the
        // other end of the register then.
        if (c and ty.zigTypeTag(zcu) == .vector and b.f.big and (size < x.word or ty.childType(zcu).zigTypeTag(zcu) == .bool))
            return no("a vector of a few bytes or of bool in a function of the C convention");
        var p: Parts = .{};
        if (x.float != 0 and named and x.parts(b, ty, 0, &p) and p.n != 0 and (p.float[0] or (p.n == 2 and p.float[1]))) regs: {
            var floats: u8 = 0;
            for (p.float[0..p.n]) |f| floats += @intFromBool(f);
            const ints = @as(u8, @intCast(p.n)) - floats;
            if (s.fp + floats <= 8 and s.gp + ints <= x.args()) {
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
                        try r.pieces.add(ir.Loc.sse(a0 + s.fp), off, if (n == 8) .f64 else .f32);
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
        // Registers hold memory as a load of a whole register does; only numbers are at the lower end.
        r.pieces.left = b.f.big and isAggregate(b, ty);
        return r;
    }
    fn isAggregate(b: *front.Build, ty: Type) bool {
        const zcu = b.cg.pt.zcu;
        return switch (ty.zigTypeTag(zcu)) {
            .@"struct", .@"union" => ty.containerLayout(zcu) != .@"bitpack",
            .array => true,
            else => false,
        };
    }
    /// General registers, then the stack.
    fn words(x: Abi, s: *State, r: *front.Pieces, size: u64, al: u64, whole: bool, named: bool) Error!void {
        // ilp32e aligns nothing to more than 4 bytes.
        const two = al >= 2 * x.word and !(x.few and x.word == 4);
        // The stack of lp64e is only aligned to 8 bytes: `va_arg` would look elsewhere.
        if (!named and two and x.few) return no("a variable argument of 16 bytes in lp64e");
        // Only variable arguments of two words begin at an even register.
        if (!named and two) s.gp = std.mem.alignForward(u8, s.gp, 2);
        if (s.gp >= x.args() and two) s.stack = std.mem.alignForward(u32, s.stack, 2 * x.word);
        if (whole and s.gp + 2 <= x.args()) {
            try r.add(ir.Loc.gp(a0 + s.gp), 0, .i64);
            s.gp += 2;
            return;
        }
        if (whole and s.gp >= x.args()) {
            try r.add(ir.Loc.stack(s.stack), 0, .i64);
            s.stack += 8;
            return;
        }
        var off: u64 = 0;
        while (off < size) : (off += x.word) {
            if (s.gp < x.args()) {
                try r.add(ir.Loc.gp(a0 + s.gp), off, x.wordTy());
                s.gp += 1;
                continue;
            }
            try r.add(ir.Loc.stack(s.stack), off, x.wordTy());
            s.stack += x.word;
        }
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
        // ra, t0-t6, a0-a7; ft0-ft11, fa0-fa7. Of a register wider than the convention's floats
        // calls keep only the lower half, and without a convention for them no float at all.
        return .{ .gp = if (x.few) 0xfce2 else 0xf003_fce2, .sse = if (x.keeps) 0xf003_fcff else 0xffff_ffff };
    }
};

pub fn library(target: *const std.Target, locs: []u32) front.Library {
    for (locs, 0..) |*l, i| l.* = ir.Loc.gp(@intCast(a0 + i));
    return .{ .cc = if (target.ptrBitWidth() == 32) .riscv32_ilp32 else .riscv64_lp64, .first = a0, .second = a0 + 1, .stack = 0 };
}
/// Where a function that names enum values takes the value, always of 64 bits, and gives back the
/// slice.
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
const few_registers: front.AsmRegisters = .{
    .find = &findOfFew,
    .gp = &.{ 15, 14, 13, 12, 11, 10 },
    .sse = registers.sse,
    .memory = true,
    .saves = true,
};
fn findOfFew(name: []const u8) ?u32 {
    const g = text.register(name) orelse return null;
    return if (g >= 16 and g < as.vec) null else find(name);
}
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
        try checkAssembly(b.syms[0..b.nsym]);
        if (zcu.inliner) |*in| try in.run(&b, j.func.owner_nav, &s);
        if (!hasAtomics(cx.target)) try checkAtomics(&f);
        const abi = cx.arch.riscv64;
        const halves: ir.Halves = if (abi.word == 4) try halvesOf(&b, abi) else .{};
        if (abi.word == 4) f.halves = &halves;
        const lib: ?riscv.Lib = if (cpu.has(.riscv, .m)) null else try libOf(&b, abi);
        front.why = "optimization";
        try opt.optimize(&f, &s, .{ .bytes = 0, .off = front.passesOff(zcu.comp) });
        if (abi.word == 4) {
            front.why = "a number of 64 bits on a processor of 32";
            try opt.split64.run(&f, &s);
            try opt.split64.simple(&f, &s);
        }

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
            n.* = if (x == .name) 12 else switch (reach(cx, x)) {
                .absolute, .relative, .thread_pair => 8,
                .table, .thread => 12,
                .thread_table => 16,
            };
            m.* = 8;
            switch (x) {
                .breakpoint => m.* = if (short) 2 else 4,
                .count => m.* = 20,
                .guard => {
                    var buf: [20]u8 = undefined;
                    m.* = @intCast((stack_protector.code(cx.target, &buf) orelse return no("a guard value")).len);
                },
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
            .rv32 = abi.word == 4,
            .e = abi.few,
            .stack_align = abi.stackAlign(),
            .lib = if (lib) |*x| x else null,
            .saved_gp = if (abi.few) 1 << s1 else 0x0ffc_0200,
            .saved_sse = if (abi.float != 0) 0x0ffc_0300 else 0,
            .m = cpu.has(.riscv, .m),
            .a = hasAtomics(cx.target),
            .f = cpu.has(.riscv, .f),
            .d = cpu.has(.riscv, .d),
            .zba = cpu.has(.riscv, .zba),
            .zbb = cpu.has(.riscv, .zbb),
            .zbs = cpu.has(.riscv, .zbs),
            .c = short,
            .frame = cc != .naked and (!cx.mod.strip or !cx.mod.omit_frame_pointer),
            .varargs = zcu.typeToFunc(cx.fn_type).?.is_var_args,
            .naked = cc == .naked,
            .probe = cx.mod.stack_check,
        }, &sink);
        front.why = "a far jump";
        var code = try finish(cx, &f, &sink, syms, texts);
        errdefer code.deinit(gpa);
        try describeFrame(gpa, &sink, &code);
        try describeVars(gpa, &f, b.vars[0..b.nvar], &code);
        j.out.* = code;
    }
};

/// What the library does for a processor of 32 bits with numbers of 64.
fn halvesOf(b: *front.Build, abi: Abi) Error!ir.Halves {
    const T = ir.Halves.Helper;
    const S = struct {
        b: *front.Build,
        /// `pair`: the first argument that is the lower half of a number, before its upper one; the
        /// two after them are such a number again in a division.
        fn helper(x: @This(), name: []const u8, arg0: u32, pair: ?u8, back: bool) Error!T {
            var h: T = .{ .sym = try x.b.number(.{ .name = name }) };
            for (&h.args, 0..) |*l, i| l.* = ir.Loc.gp(@intCast(a0 + i));
            h.args[0] = arg0;
            if (back) h.ret = .{ ir.Loc.gp(a0), ir.Loc.gp(a0 + 1) };
            // Two registers next to each other hold a number as memory does.
            if (x.b.f.big) {
                if (pair) |k| std.mem.swap(u32, &h.args[k], &h.args[k + 1]);
                if (pair == 0) std.mem.swap(u32, &h.args[2], &h.args[3]);
                if (back) std.mem.swap(u32, &h.ret[0], &h.ret[1]);
            }
            return h;
        }
    };
    const s: S = .{ .b = b };
    const first = ir.Loc.gp(a0);
    const float = ir.Loc.sse(a0);
    const c = abi.clobbers();
    return .{
        .gp_clobber = c.gp,
        .sse_clobber = c.sse,
        .udiv = try s.helper("__udivdi3", first, 0, true),
        .sdiv = try s.helper("__divdi3", first, 0, true),
        .urem = try s.helper("__umoddi3", first, 0, true),
        .srem = try s.helper("__moddi3", first, 0, true),
        // `context` has no float that would be passed in general registers.
        .from_f32 = if (abi.float >= 4) try s.helper("__fixsfdi", float, null, true) else .{},
        .from_f64 = if (abi.float >= 8) try s.helper("__fixdfdi", float, null, true) else .{},
        // In registers in the order of `ir.Halves`: named arguments need no even one.
        .load = try s.helper("__atomic_load_8", first, null, true),
        .store = try s.helper("__atomic_store_8", first, 1, false),
        .swap = try s.helper("__atomic_exchange_8", first, 1, true),
        .fetchadd = try s.helper("__atomic_fetch_add_8", first, 1, true),
        .cas = try s.helper("__atomic_compare_exchange_8", first, 2, false),
    };
}
/// What it does for a processor without M.
fn libOf(b: *front.Build, abi: Abi) Error!riscv.Lib {
    const S = struct {
        fn two(build: *front.Build, small: []const u8, large: []const u8) Error![2]u32 {
            return .{ try build.number(.{ .name = small }), try build.number(.{ .name = large }) };
        }
    };
    const c = abi.clobbers();
    return .{
        .mul = try S.two(b, "__mulsi3", "__muldi3"),
        .udiv = try S.two(b, "__udivsi3", "__udivdi3"),
        .sdiv = try S.two(b, "__divsi3", "__divdi3"),
        .urem = try S.two(b, "__umodsi3", "__umoddi3"),
        .srem = try S.two(b, "__modsi3", "__moddi3"),
        .twice = try b.number(.{ .name = if (abi.word == 4) "__muldi3" else "__multi3" }),
        .gp_clobber = c.gp,
        .sse_clobber = c.sse,
    };
}
fn checkAtomics(f: *const ir.Func) Error!void {
    for (f.insts[0..f.n]) |i| switch (i.op) {
        .swap, .fetchadd, .cas => return no("an atomic change of memory without the extension A"),
        // The library needs a lock for these.
        .load, .store => if (f.ptr == .i32 and i.flags.ordered and (i.ty == .i64 or i.ty == .f64)) return no("an atomic number of 64 bits without the extension A"),
        else => {},
    };
}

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
fn checkAssembly(syms: []const front.Sym) Error!void {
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
            } else if (r.ty == .i32 and cx.arch.riscv64.word == 8) {
                // The optimizer keeps these sign-extended; the text need not.
                tail[nt] = .{ .op = .addiw, .d = g, .a = g };
                nt += 1;
            }
        }
    }
    // The second registers of integers of 64 bits.
    for (a.places[n..]) |p| if (p == .reg) if (p.reg.save) |off| {
        if (nt == tail.len) return no("outputs of inline assembly");
        tail[nt] = .{ .op = .sw, .b = number(p.reg.loc), .a = number(a.save_at), .imm = off };
        nt += 1;
    };
    const cpu = &cx.target.cpu;
    var c = text.assemble(gpa, x.source, operands[0..n], .{
        .c = short,
        .zba = cpu.has(.riscv, .zba),
        .zbb = cpu.has(.riscv, .zbb),
        .pic = cx.pt.zcu.comp.config.pic,
        .rv32 = cx.arch.riscv64.word == 4,
        .e = cx.arch.riscv64.few,
        .big = cpu.arch.endian() == .big,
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
    /// Addresses have 32 bits.
    small: bool,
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
                try o.put(at + 4, .{ .op = if (o.small) .lw else .ld, .d = d, .a = d });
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

    var o: Writer = .{ .gpa = gpa, .bytes = bytes[0..p.len], .small = cx.arch.riscv64.word == 4 };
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
            .count => {
                // Its number is added when the function is written.
                const counters: Code.Target = if (cx.pt.zcu.coverage.counters) |x| .{ .nav = x } else try o.name(coverage.counters_name);
                try o.address(r.at, t0, .relative, counters, @intCast(points.items.len));
                o.relocs.items[o.relocs.items.len - 2].count = true;
                try o.put(r.at + 8, .{ .op = .lbu, .d = t1, .a = t0 });
                try o.put(r.at + 12, .{ .op = .addi, .d = t1, .a = t1, .imm = 1 });
                try o.put(r.at + 16, .{ .op = .sb, .b = t1, .a = t0 });
                try points.append(gpa, r.at + 20);
            },
            .guard => {
                var buf: [20]u8 = undefined;
                const guard = stack_protector.code(cx.target, &buf) orelse return no("a guard value");
                @memcpy(o.bytes[r.at..][0..guard.len], guard);
            },
            .uav, .lazy, .tls, .cas16, .pause, .prefetch, .vector => return no("call of data"),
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
    const counted = try points.toOwnedSlice(gpa);
    errdefer gpa.free(counted);
    return .{ .bytes = own, .relocs = relocs, .names = names, .points = counted, .lines = try lines.toOwnedSlice(gpa) };
}

/// Code the compiler makes from a type: the function that names the values of an enum. It takes
/// the value in a0, with 32 bits in a0 and a1, and gives back the name's address and length there and in a1, or a null address.
pub fn generateLazy(lf: *link.File, pt: Zcu.PerThread, lazy_sym: link.File.LazySymbol, atom_index: link.File.AtomId, w: *std.Io.Writer) link.EmitError!void {
    const zcu = pt.zcu;
    const ty: Type = .fromInterned(lazy_sym.ty);
    if (lf.cast(.elf) == null and lf.cast(.elf2) == null) return zcu.codegenFailType(lazy_sym.ty, "RISC-V: {t} files are not supported", .{lf.tag});
    if (ty.zigTypeTag(zcu) != .@"enum") return zcu.codegenFailType(lazy_sym.ty, "RISC-V: no code for {f}", .{ty.fmt(zcu)});
    var code = tagNames(pt, ty) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoSpace, error.Unsupported => return zcu.codegenFailType(lazy_sym.ty, "RISC-V: @tagName of {f}", .{ty.fmt(zcu)}),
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
    const small = target.ptrBitWidth() == 32;
    // Where the lower half of the 64 bits is.
    const lower: u8 = if (small and target.cpu.arch.endian() == .big) a0 + 1 else a0;
    const S = struct {
        fn li(code: *riscv.Code, d: u8, x: i64, narrow: bool) Error!void {
            var buf: [as.li_max]M = undefined;
            for (as.li(d, if (narrow) ir.signExtend(x, 32) else x, &buf)) |m0| {
                var m = m0;
                if (narrow) m.op = as.narrow(m.op).?; // lui and addiw
                try code.inst(m);
            }
        }
    };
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
        try p.inst(.{ .op = .bne, .a = lower, .b = t1, .aux = @intCast(k) });
        if (small and width > 32) {
            // The upper half is in the other one.
            try S.li(&p, t1, v >> 32, small);
            try p.inst(.{ .op = .bne, .a = a0 + a0 + 1 - lower, .b = t1, .aux = @intCast(k) });
        }
        if (as.fits12(off)) {
            try p.inst(.{ .op = .addi, .d = a0, .a = t0, .imm = off });
        } else {
            try S.li(&p, a0, off, small);
            try p.inst(.{ .op = .add, .d = a0, .a = a0, .b = t0 });
        }
        const len = fields.get(ip)[k].length(ip);
        try S.li(&p, a0 + 1, len, small);
        try p.inst(.{ .op = .jalr, .a = as.ra });
        try p.label(@intCast(k));
        // The names stand in a row, each with a zero behind it.
        off += len + 1;
    }
    try p.inst(.{ .op = .addi, .d = a0 });
    try p.inst(.{ .op = .jalr, .a = as.ra });
    try p.finish();

    var o: Writer = .{ .gpa = gpa, .bytes = bytes[0..p.len], .small = small };
    defer o.deinit();
    for (refs[0..p.nr]) |r| try o.address(r.at, r.m.d, if (zcu.comp.config.pic) .relative else switch (mod.code_model) {
        .default, .small, .medlow => .absolute,
        else => .relative,
    }, .{ .lazy = .{ .kind = .const_data, .ty = ty.toIntern() } }, 0);
    const own = try gpa.dupe(u8, o.bytes);
    errdefer gpa.free(own);
    return .{ .bytes = own, .relocs = try o.relocs.toOwnedSlice(gpa), .names = &.{}, .lines = &.{} };
}
