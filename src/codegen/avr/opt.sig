//! AVR (8 bits, from AVR2 on) without LLVM, in every mode of optimization: the machine code of
//! zpm's optimizer (`sig_opt`) and where its addresses go. The translation to the optimizer's form
//! is ../opt.sig; zpm's assembler reads inline assembly. The library's functions are in
//! lib/compiler_rt/avr.sig.

const std = @import("std");
const elf = std.elf;
const opt = @import("sig_opt");
const front = @import("../opt.sig");
const debug_vars = @import("../debug_vars.sig");
const assembler = @import("../assembler.sig");
const codegen = @import("../../codegen.sig");
const Air = @import("../../Air.sig");
const Zcu = @import("../../Zcu.sig");
const InternPool = @import("../../InternPool.sig");
const Module = @import("../../Module.sig");
const Type = @import("../../Type.sig");
const Value = @import("../../Value.sig");
const link = @import("../../link.sig");
const Mir = @import("Mir.sig");

const ir = opt.ir;
const avr = opt.avr;
const as = avr.as;
const Item = avr.Item;
const Ty = ir.Ty;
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
        .can = .{
            .vec = false,
            .clz = true,
            .ctz = true,
            .popcnt = true,
            .sqrt = false,
            .float = false,
            .double = false,
        },
        .arch = .{ .avr = .{} },
        .registers = &registers,
        .va_list = .{ .kind = .pointer, .max_align = 1 },
    };
}
/// What no function can be made without, or null.
fn missing(mod: *const Module) ?[]const u8 {
    const target = &mod.resolved_target.result;
    const cpu = &target.cpu;
    if (cpu.has(.avr, .tinyencoding)) return "the reduced core with 16 registers";
    if (!cpu.has(.avr, .sram) or !cpu.has(.avr, .addsubiw)) return "the first core, without RAM";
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
    if (lf.cast(.elf2) == null) return zcu.codegenFail(func.owner_nav, "AVR without LLVM: the linker {t} is not supported", .{lf.tag});
    if (missing(mod)) |x| return zcu.codegenFail(func.owner_nav, "AVR without LLVM: {s} not supported", .{x});
    var cx = context(pt, mod, func.ty, air.*, liveness.*.?);
    var out: Mir = undefined;
    front.why = "too large";
    if (try front.driveVars(&cx, &func, Job{ .cx = &cx, .func = &func, .out = &out })) return out;
    return zcu.codegenFail(func.owner_nav, "AVR without LLVM: not supported: {s}", .{front.why});
}

/// For `front.Inliner`: a function that is not being generated yet.
pub fn summarize(pt: Zcu.PerThread, func_index: InternPool.Index, air: Air, liveness: Air.Liveness, job: front.Inliner.Kept.Job) Error!void {
    const zcu = pt.zcu;
    const func = zcu.funcInfo(func_index);
    const mod = zcu.navFileScope(func.owner_nav).mod.?;
    const cx = context(pt, mod, func.ty, air, liveness);
    return job.run(&cx);
}

/// avr-gcc's convention, as its documentation gives it. An argument has an even number of
/// registers, the next ones below those of the argument before it, from r25 down to r8; from the
/// first one that finds no room on they are all on the stack. Results of up to 8 bytes end in r25.
/// The compiler's own convention passes the address of what has more than 16 bytes.
pub const Abi = struct {
    const State = struct {
        /// The register above the free ones.
        next: u32,
        stack: u32 = 0,

        fn pointer(s: *State) u32 {
            if (s.next == 0) {
                s.stack += 2;
                return ir.Loc.stack(s.stack - 2);
            }
            s.next -= 2;
            return ir.Loc.gp(@intCast(s.next));
        }
    };

    pub fn convention(_: Abi, b: *front.Build, info: InternPool.Key.FuncType, more: []const Type, out: *front.Conv) Error!void {
        const zcu = b.cg.pt.zcu;
        const c = info.cc != .auto;
        // Of variable arguments none is in a register, not even those with a name.
        var s: State = .{ .next = if (info.is_var_args) 0 else 26 };
        const ret: Type = .fromInterned(info.return_type);
        if (!ret.isNoReturn(zcu) and ret.hasRuntimeBits(zcu)) {
            const size = b.tySize(ret);
            if (size > 8) {
                // The first argument.
                out.ret = .{ .memory = .{ .in = s.pointer() } };
            } else {
                const n: u32 = std.math.ceilPowerOfTwoAssert(u32, @intCast(size));
                var r: front.Passed = .{};
                try r.pieces.add(ir.Loc.gp(resultAt(n)), 0, Ty.int(n));
                out.ret = .{ .value = r };
            }
        }
        const types = info.param_types.get(&zcu.intern_pool);
        for (types, out.args[0..types.len]) |t, *o| {
            const ty: Type = .fromInterned(t);
            if (ty.hasRuntimeBits(zcu)) o.* = try place(b, ty, &s, c);
        }
        if (info.is_var_args) out.va = .{ .stack = 0, .named = s.stack, .home = .prologue };
        for (more, out.args[types.len..][0..more.len]) |ty, *o| {
            if (ty.hasRuntimeBits(zcu)) o.* = try place(b, ty, &s, c);
        }
        out.stack = s.stack;
        out.stack_align = 1;
    }

    fn place(b: *front.Build, ty: Type, s: *State, c: bool) Error!front.Passed {
        var r: front.Passed = .{};
        var size = b.tySize(ty);
        r.by_ref = !c and size > 16;
        if (r.by_ref) size = 2;
        const even = std.mem.alignForward(u64, size, 2);
        if (s.next >= 8 + even) {
            s.next -= @intCast(even);
            if (size == 1) {
                try r.pieces.add(ir.Loc.gp(@intCast(s.next)), 0, .i8);
                return r;
            }
            var off: u32 = 0;
            while (off < even) {
                const n: u32 = @intCast(@min(8, std.math.floorPowerOfTwo(u64, even - off)));
                try r.pieces.add(ir.Loc.gp(@intCast(s.next + off)), off, Ty.int(n));
                off += n;
            }
            return r;
        }
        s.next = 0;
        var off: u32 = 0;
        while (off < size) {
            const n: u32 = @intCast(@min(8, std.math.floorPowerOfTwo(u64, size - off)));
            try r.pieces.add(ir.Loc.stack(s.stack + off), off, Ty.int(n));
            off += n;
        }
        s.stack += @intCast(size);
        return r;
    }

    pub fn clobbers(_: Abi) front.Clobbers {
        return .{ .gp = avr.call_clobber, .sse = 0 };
    }
};
/// The first register of a result of 1, 2, 4 or 8 bytes.
fn resultAt(size: u32) u8 {
    return switch (size) {
        1, 2 => 24,
        4 => 22,
        else => 18,
    };
}

/// memcpy and the like: words.
pub fn library(locs: []u32) front.Library {
    for (locs, 0..) |*l, i| l.* = ir.Loc.gp(@intCast(24 - 2 * i));
    return .{ .cc = .avr_gnu, .first = 24, .second = 22, .stack = 0 };
}
/// Where a function that names enum values takes the value, always 8 bytes, and gives back the
/// slice.
pub fn nameRegs(in: *[1]u32) [2]u32 {
    in[0] = ir.Loc.gp(name_in);
    return .{ ir.Loc.gp(24), ir.Loc.gp(22) };
}
const name_in = 18;

const registers: front.AsmRegisters = .{
    .find = &find,
    .gp = &.{},
    .memory = true,
    .pick = &pick,
};
fn find(name: []const u8) ?u32 {
    if (name.len == 1) return switch (name[0]) {
        'X', 'x' => ir.Loc.gp(as.x),
        'Y', 'y' => ir.Loc.gp(as.y),
        'Z', 'z' => ir.Loc.gp(as.z),
        else => null,
    };
    if (name.len < 2 or name.len > 3 or (name[0] != 'r' and name[0] != 'R')) return null;
    if (name[1] == '+' or (name[1] == '0' and name.len != 2)) return null;
    const n = std.fmt.parseInt(u8, name[1..], 10) catch return null;
    return if (n > 31) null else ir.Loc.gp(n);
}
/// The letters are those of avr-gcc. Y is the frame and only given to who asks for it.
fn pick(c: []const u8, bytes: u32, used: *front.Clobbers) ?u32 {
    if (c.len == 0 or bytes == 0) return null;
    const mixed = std.mem.eql(u8, c, "rm") or std.mem.eql(u8, c, "mr");
    if (c.len != 1 and !mixed) return null;
    const letter: u8 = if (mixed) 'r' else c[0];
    // `end`: what is above its registers; 0: only in one of these pairs.
    const Where = struct { from: []const u8, end: u32 = 0 };
    const where: Where = switch (letter) {
        'r', 'g', 'X' => .{ .from = any, .end = 32 },
        'd' => .{ .from = any[0..7], .end = 32 },
        'a' => .{ .from = &[_]u8{ 22, 20, 18, 16 }, .end = 24 },
        'l' => .{ .from = any[7..], .end = 16 },
        'w' => .{ .from = &[_]u8{ 24, as.z, as.x, as.y } },
        'e' => .{ .from = &[_]u8{ as.z, as.x, as.y } },
        'm' => .{ .from = &[_]u8{ as.z, as.x } },
        'b' => .{ .from = &[_]u8{ as.z, as.y } },
        'x' => .{ .from = &[_]u8{as.x} },
        'y' => .{ .from = &[_]u8{as.y} },
        'z' => .{ .from = &[_]u8{as.z} },
        else => return null,
    };
    const end = where.end;
    for (where.from) |g| {
        // One byte may have the upper register of a pair, too.
        const ways: u32 = if (bytes == 1) 2 else 1;
        for (0..ways) |k| {
            const first = g + @as(u32, @intCast(k));
            if (first + bytes > @as(u32, if (end == 0) @as(u32, g) + 2 else end)) continue;
            const mask: u32 = @intCast(((@as(u64, 1) << @intCast(bytes)) - 1) << @intCast(first));
            if (used.gp & mask != 0) continue;
            // Not across Y.
            if (end != 0 and mask & (@as(u32, 3) << as.y) != 0) continue;
            used.gp |= mask;
            return ir.Loc.gp(@intCast(first));
        }
    }
    return null;
}
/// Pairs, the preferred first: seven of the registers that constants go to, then the others.
const any: []const u8 = &.{ 24, 22, 20, 18, as.z, as.x, 16, 14, 12, 10, 8, 6, 4, 2 };

const names32 = [32][]const u8{
    "r0",  "r1",  "r2",  "r3",  "r4",  "r5",  "r6",  "r7",  "r8",  "r9",  "r10", "r11", "r12", "r13", "r14", "r15",
    "r16", "r17", "r18", "r19", "r20", "r21", "r22", "r23", "r24", "r25", "r26", "r27", "r28", "r29", "r30", "r31",
};
fn number(loc: u32) u8 {
    return @intCast(@as(ir.Loc, @bitCast(loc)).n);
}

/// What the device's program memory can do.
const Flash = struct {
    lpmx: bool,
    elpm: bool,
    elpmx: bool,
    xmega: bool,

    fn of(cpu: *const std.Target.Cpu) Flash {
        return .{
            .lpmx = cpu.has(.avr, .lpmx),
            .elpm = cpu.has(.avr, .elpm),
            .elpmx = cpu.has(.avr, .elpmx),
            .xmega = cpu.has(.avr, .xmega),
        };
    }
    /// Loads `n` bytes at Z of the 64 KB number `space` into the registers of a result, and moves
    /// Z behind them.
    fn load(x: Flash, space: u8, n: u32, buf: *[32]as.M) Error![]const as.M {
        const d = resultAt(n);
        var k: usize = 0;
        if (space != 0) {
            if (!x.elpm) return no("this device has no such program memory");
            buf[0] = .{ .op = .ldi, .d = d, .k = space };
            buf[1] = .{ .op = .out, .d = d, .k = as.io.rampz };
            k = 2;
        }
        for (0..n) |i| {
            const g: u8 = @intCast(d + i);
            if (if (space == 0) x.lpmx else x.elpmx) {
                buf[k] = .{ .op = if (space == 0) .lpm_inc else .elpm_inc, .d = g, .r = as.z };
                k += 1;
                continue;
            }
            buf[k] = .{ .op = if (space == 0) .lpm_r0 else .elpm_r0 };
            buf[k + 1] = .{ .op = .mov, .d = g, .r = 0 };
            buf[k + 2] = .{ .op = .adiw, .d = as.z, .k = 1 };
            k += 3;
        }
        if (space != 0 and x.xmega) {
            // Loads from the RAM through Z go by it as well.
            buf[k] = .{ .op = .out, .d = 1, .k = as.io.rampz };
            k += 1;
        }
        return buf[0..k];
    }
    /// Which 64 KB, and how many bytes, if it is one of `front.Build.flash_names`.
    fn named(name: []const u8) ?struct { u8, u32 } {
        if (name.len == 0 or name[0] != 0) return null;
        for (&front.Build.flash_names, 0..) |*row, space| for (row, 0..) |x, lg| {
            if (std.mem.eql(u8, x, name)) return .{ @intCast(space), @as(u32, 1) << @intCast(lg) };
        };
        return null;
    }
};

const Job = struct {
    cx: *const front.Ctx,
    func: *const InternPool.Key.Func,
    out: *Mir,

    pub fn attempt(j: Job, mem: []align(16) u8, insts: u32) Error!void {
        const cx = j.cx;
        const zcu = cx.pt.zcu;
        const gpa = cx.gpa;
        const cpu = &cx.target.cpu;
        const flash: Flash = .of(cpu);
        var s: ir.Scratch = .{ .mem = mem };
        var f: ir.Func = undefined;
        var b = try front.start(cx, &s, &f, insts);
        try checkAssembly(b.syms[0..b.nsym], b.cc == .naked);
        if (zcu.inliner) |*in| try in.run(&b, j.func.owner_nav, &s);
        front.why = "optimization";
        try opt.optimize(&f, &s, .{ .off = front.passesOff(zcu.comp) });

        // Only those that are called end up in the file.
        var lib: avr.Lib = .{};
        inline for (.{
            .{ "mulqi", "__mulqi3" },         .{ "mulhi", "__mulhi3" },
            .{ "mulsi", "__mulsi3" },         .{ "muldi", "__muldi3" },
            .{ "umulh", "__sig_umulh64" },    .{ "smulh", "__sig_smulh64" },
            .{ "udivmodqi", "__udivmodqi4" }, .{ "divmodqi", "__divmodqi4" },
            .{ "udivmodhi", "__udivmodhi4" }, .{ "divmodhi", "__divmodhi4" },
            .{ "udivmodsi", "__udivmodsi4" }, .{ "divmodsi", "__divmodsi4" },
            .{ "udivdi", "__udivdi3" },       .{ "umoddi", "__umoddi3" },
            .{ "divdi", "__divdi3" },         .{ "moddi", "__moddi3" },
            .{ "memcpy", "memcpy" },          .{ "memmove", "memmove" },
            .{ "memset", "memset" },
        }) |x| @field(lib, x[0]) = try b.number(.{ .name = x[1] });

        const syms = b.syms[0..b.nsym];
        const each_call = try gpa.alloc(u16, syms.len);
        defer gpa.free(each_call);
        const texts = try gpa.alloc(?Text, syms.len);
        @memset(texts, null);
        defer {
            for (texts) |*x| if (x.*) |*t| t.deinit(gpa);
            gpa.free(texts);
        }
        for (syms, each_call, texts) |x, *n, *t| {
            // The processor's own call.
            n.* = 0xffff;
            switch (x) {
                .breakpoint => n.* = 2,
                .assembly => |a| {
                    t.* = try assemble(cx, a, syms);
                    n.* = std.math.cast(u16, t.*.?.bytes.len) orelse return no("long inline assembly");
                },
                .name => |name| if (Flash.named(name)) |y| {
                    var buf: [32]as.M = undefined;
                    n.* = @intCast(2 * (try flash.load(y[0], y[1], &buf)).len);
                },
                else => {},
            }
        }

        front.why = "AVR";
        // Each of the optimizer's instructions becomes one for every byte, or a few.
        const room = @as(usize, insts) * 8 + 1000;
        const list = try gpa.alloc(Item, room);
        defer gpa.free(list);
        const at = try gpa.alloc(u32, room + 1);
        defer gpa.free(at);
        const size = try gpa.alloc(u16, room);
        defer gpa.free(size);
        // Blocks are added on the way.
        const labels = try gpa.alloc(u32, @as(usize, f.nb) + @as(usize, f.n) * 2 + 8);
        defer gpa.free(labels);
        @memset(labels, none);
        const unwind = try gpa.alloc(avr.Unwind, room);
        defer gpa.free(unwind);
        const far = cpu.has(.avr, .jmpcall);
        var sink: avr.Code = .{
            .m = list,
            .at = at,
            .size = size,
            .labels = labels,
            .bytes = &.{},
            .refs = &.{},
            .far = far,
            .each_call = each_call,
            .unwind = unwind,
        };
        for (0..cx.mod.patchable_function_entry) |_| try sink.item(.{ .op = .nop });
        const cc = cx.fn_type.fnCallingConvention(zcu);
        try avr.generate(&f, &s, .{
            .mul = cpu.has(.avr, .mul),
            .movw = cpu.has(.avr, .movw),
            .far = far,
            .long_pc = cpu.has(.avr, .eijmpcall),
            .io = if (flash.xmega) 0 else 0x20,
            .low_first = cpu.has(.avr, .lowbytefirst),
            .rampz = flash.elpm,
            .kind = switch (cc) {
                .naked => .naked,
                .avr_signal => .signal,
                .avr_interrupt => .interrupt,
                else => .normal,
            },
            .lib = lib,
        }, &sink);
        front.why = "an address out of reach";
        var vars = try debug_vars.collect(cx.gpa, &f, b.vars[0..b.nvar]);
        errdefer vars.deinit(cx.gpa);
        j.out.* = try finish(cx, j.func.owner_nav, f.places, &sink, syms, texts, flash, cc == .naked);
        j.out.vars = vars;
    }
};

/// Operands in registers that have a purpose of their own.
fn checkAssembly(syms: []const front.Sym, naked: bool) Error!void {
    if (naked) return;
    for (syms) |x| if (x == .assembly) for (x.assembly.places) |p| if (p == .reg) {
        if (number(p.reg.loc) < 2) return no("operand of inline assembly in r0 or r1");
    };
}

/// Inline assembly as machine code.
const Text = struct {
    bytes: []u8,
    fixes: []Fix,
    names: []u8,

    const Fix = struct {
        at: u32,
        kind: elf.R_AVR,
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
    // Without a text it is a barrier for the compiler.
    if (std.mem.trim(u8, source, " \t\r\n;").len == 0) return .{ .bytes = &.{}, .fixes = &.{}, .names = &.{} };
    if (comptime !assembler.have) return no("inline assembly (this compiler was built without zpm's assembler)");

    const operands = try arena.alloc(assembler.lib.inline_asm.Operand, a.places.len);
    var n: usize = 0;
    for (0..2) |inputs| {
        var it = if (inputs == 1) x.iterateInputs() else x.iterateOutputs();
        while (it.next()) |o| : (n += 1) operands[n] = .{ .name = o.name, .value = switch (a.places[n]) {
            .reg => |r| if (r.mem) .{ .mem = .{ .base = names32[number(r.loc)] } } else .{ .reg = names32[number(r.loc)] },
            .imm => |v| .{ .imm = v },
            .sym => |v| .{ .symbol = .{ .name = try arena.print(prefix ++ "{d}", .{v.id}), .addend = v.off } },
        } };
    }
    var code = assembler.inlined(gpa, source, operands[0..n], .{ .arch = .avr, .format = .elf }, &message) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Refused => return no(message.text()),
    };
    defer code.deinit(gpa);
    const out = &code.out;
    const main: []const u8 = if (out.sections.len == 0) &.{} else out.sections[0].bytes;
    if (main.len % 2 != 0) return no("inline assembly of an odd length");

    var fixes: std.ArrayList(Text.Fix) = .empty;
    defer fixes.deinit(gpa);
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(gpa);
    for (out.relocsOf(0)) |r| {
        if (r.minus != null or r.special != .none) return no("relocation of inline assembly");
        if (r.target != .symbol) return no("inline assembly with an address of its own");
        const y = &out.symbols[r.target.symbol];
        if (y.place != .undefined) return no("inline assembly with an address of its own");
        try fixes.append(gpa, .{ .at = @intCast(r.offset), .kind = @fromBackingInt(@intCast(r.kind)), .off = r.addend, .target = target: {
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
    const own = try gpa.dupe(u8, main);
    errdefer gpa.free(own);
    const own_fixes = try fixes.toOwnedSlice(gpa);
    errdefer gpa.free(own_fixes);
    return .{ .bytes = own, .fixes = own_fixes, .names = try names.toOwnedSlice(gpa) };
}

const Writer = struct {
    gpa: std.mem.Allocator,
    bytes: []u8,
    /// eijmp and eicall: addresses in registers go over the linker's jumps in the first 128 KB.
    wide: bool,
    relocs: std.ArrayList(Mir.Reloc) = .empty,
    names: std.ArrayList(u8) = .empty,

    fn deinit(o: *Writer) void {
        o.relocs.deinit(o.gpa);
        o.names.deinit(o.gpa);
    }
    fn reloc(o: *Writer, at: u32, kind: elf.R_AVR, to: Mir.Target, off: i64) Error!void {
        try o.relocs.append(o.gpa, .{ .at = at, .kind = kind, .target = to, .off = off });
    }
    fn name(o: *Writer, x: []const u8, weak: bool, hidden: bool) Error!Mir.Target {
        const at: u32 = @intCast(o.names.items.len);
        try o.names.appendSlice(o.gpa, x);
        return .{ .name = .{ .at = at, .len = @intCast(x.len), .weak = weak, .hidden = hidden } };
    }
    fn call(o: *Writer, r: *const avr.Code.Ref, to: Mir.Target) Error!void {
        const m: as.M = .{ .op = if (r.size == 4) .call else .rcall };
        const w = as.encode(m) catch return no("a call");
        for (w.slice(), 0..) |x, k| std.mem.writeInt(u16, o.bytes[r.at + 2 * k ..][0..2], x, .little);
        try o.reloc(r.at, if (r.size == 4) .CALL else .@"13_PCREL", to, 0);
    }
    /// The instruction is there but for its number.
    fn address(o: *Writer, r: *const avr.Code.Ref, to: Mir.Target, code: bool) Error!void {
        const m = &r.m;
        switch (m.op) {
            .ldi => try o.reloc(r.at, if (!code)
                (if (m.part == 0) .LO8_LDI else .HI8_LDI)
            else if (o.wide)
                (if (m.part == 0) .LO8_LDI_GS else .HI8_LDI_GS)
            else
                (if (m.part == 0) .LO8_LDI_PM else .HI8_LDI_PM), to, m.k),
            .lds, .sts => {
                if (code) return no("a load from the address of a function");
                try o.reloc(r.at + 2, .@"16", to, m.k);
            },
            else => return no("the address of a symbol"),
        }
    }
};

fn dataOf(sym: front.Sym) ?Mir.Target {
    return switch (sym) {
        .nav => |x| .{ .nav = x },
        .uav => |x| .{ .uav = x },
        .lazy => |x| .{ .lazy = .{ .kind = .const_data, .ty = x } },
        .lazy_code => |x| .{ .lazy = .{ .kind = .code, .ty = x } },
        .tls, .name, .breakpoint, .assembly, .cas16, .count, .guard, .pause, .prefetch => null,
    };
}
/// Its address counts words.
fn isCode(zcu: *const Zcu, sym: front.Sym) bool {
    const ip = &zcu.intern_pool;
    return switch (sym) {
        .nav => |x| ip.isFunctionType(ip.getNav(x).resolved.?.type),
        .lazy_code => true,
        else => false,
    };
}

fn finish(cx: *const front.Ctx, own_nav: InternPool.Nav.Index, places: []const ir.Place, p: *avr.Code, syms: []const front.Sym, texts: []const ?Text, flash: Flash, naked: bool) Error!Mir {
    const gpa = cx.gpa;
    const zcu = cx.pt.zcu;
    // As much as it can be: a branch around a long jump is the most.
    var most: usize = 0;
    var nrefs: usize = 0;
    for (p.m[0..p.n]) |*m| switch (m.kind) {
        .plain => most += 4,
        .sym => {
            nrefs += 1;
            most += 4;
        },
        .jump => {
            nrefs += 1;
            most += 6;
        },
        .call => {
            nrefs += 1;
            most += if (p.each_call[m.sym] == 0xffff) 4 else p.each_call[m.sym];
        },
    };
    const bytes = try gpa.alloc(u8, most);
    defer gpa.free(bytes);
    const refs = try gpa.alloc(avr.Code.Ref, nrefs);
    defer gpa.free(refs);
    p.bytes = bytes;
    p.refs = refs;
    try p.finish();

    var o: Writer = .{ .gpa = gpa, .bytes = bytes[0..p.len], .wide = cx.target.cpu.has(.avr, .eijmpcall) };
    defer o.deinit();
    for (refs[0..p.nr]) |*r| {
        if (r.m.kind == .jump) {
            // Of the function itself, from its start.
            try o.reloc(r.at, .CALL, .{ .nav = own_nav }, r.to);
            continue;
        }
        const sym = syms[r.m.sym];
        if (sym == .tls) return no("a thread-local variable");
        if (r.m.kind == .sym) {
            if (sym == .uav and Type.fromInterned(sym.uav.orig_ty).ptrAddressSpace(zcu) != .generic)
                return no("a constant without a name in the program memory");
            try o.address(r, dataOf(sym) orelse return no("address of a library function"), isCode(zcu, sym));
            continue;
        }
        switch (sym) {
            .nav => |x| try o.call(r, .{ .nav = x }),
            .lazy_code => |x| try o.call(r, .{ .lazy = .{ .kind = .code, .ty = x } }),
            .name => |x| if (Flash.named(x)) |y| {
                var buf: [32]as.M = undefined;
                for (try flash.load(y[0], y[1], &buf), 0..) |m, k| {
                    const w = as.encode(m) catch return no("a load from the program memory");
                    std.mem.writeInt(u16, o.bytes[r.at + 2 * k ..][0..2], w.w[0], .little);
                }
            } else try o.call(r, try o.name(x, false, false)),
            // What stops for a debugger.
            .breakpoint => std.mem.writeInt(u16, o.bytes[r.at..][0..2], 0x9598, .little),
            .assembly => {
                const t = &texts[r.m.sym].?;
                @memcpy(o.bytes[r.at..][0..t.bytes.len], t.bytes);
                for (t.fixes) |x| try o.reloc(r.at + x.at, x.kind, switch (x.target) {
                    .name => |y| try o.name(t.names[y.at..][0..y.len], y.weak, y.hidden),
                    .sym => |id| dataOf(syms[id]) orelse return no("symbol in inline assembly"),
                }, x.off);
            },
            .count => return no("counters for the fuzzer"),
            .guard => return no("a stack protector"),
            .uav, .lazy, .tls, .cas16, .pause, .prefetch => return no("call of data"),
        }
    }

    var lines: std.ArrayList(Mir.Line) = .empty;
    defer lines.deinit(gpa);
    if (!cx.mod.strip) {
        var last: u32 = 0;
        for (p.m[0..p.n], p.at[0..p.n]) |*m, at| if (m.loc != last and m.loc != 0) {
            last = m.loc;
            const x = places[last - 1];
            try lines.append(gpa, .{ .at = at, .line = x.line, .column = x.column });
        };
    }
    const frame = try gpa.alloc(avr.Unwind, p.nu);
    errdefer gpa.free(frame);
    for (frame, p.unwind[0..p.nu]) |*to, x| to.* = .{ .at = p.at[x.at], .op = x.op };
    const own = try gpa.dupe(u8, o.bytes);
    errdefer gpa.free(own);
    const relocs = try o.relocs.toOwnedSlice(gpa);
    errdefer gpa.free(relocs);
    const names = try o.names.toOwnedSlice(gpa);
    errdefer gpa.free(names);
    return .{ .bytes = own, .relocs = relocs, .names = names, .frame = frame, .naked = naked, .lines = try lines.toOwnedSlice(gpa) };
}

/// Code the compiler makes from a type: the function that names the values of an enum. It takes
/// the value from r18 on and gives back the name's address in r24 and its length in r22, or a null
/// address.
pub fn generateLazy(lf: *link.File, pt: Zcu.PerThread, lazy_sym: link.File.LazySymbol, atom_index: link.File.AtomId, w: *std.Io.Writer, debug_output: link.File.DebugInfoOutput) link.EmitError!void {
    const zcu = pt.zcu;
    const ty: Type = .fromInterned(lazy_sym.ty);
    if (lf.cast(.elf2) == null) return zcu.codegenFailType(lazy_sym.ty, "AVR without LLVM: the linker {t} is not supported", .{lf.tag});
    if (ty.zigTypeTag(zcu) != .@"enum") return zcu.codegenFailType(lazy_sym.ty, "AVR without LLVM: no code for {f}", .{ty.fmt(zcu)});
    var code = tagNames(pt, ty) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoSpace, error.Unsupported => return zcu.codegenFailType(lazy_sym.ty, "AVR without LLVM: @tagName of {f}", .{ty.fmt(zcu)}),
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
    const fields = ty.enumFields(zcu);
    if (ty.intInfo(zcu).bits > 64) return error.Unsupported;
    const width: u8 = @intCast(ty.abiSize(zcu));
    // Two for every byte of the value, a branch, two results and a return.
    const room = fields.len * (2 * @as(usize, width) + 6) + 4;
    const list = try gpa.alloc(Item, room);
    defer gpa.free(list);
    const at = try gpa.alloc(u32, room + 1);
    defer gpa.free(at);
    const size = try gpa.alloc(u16, room);
    defer gpa.free(size);
    const labels = try gpa.alloc(u32, fields.len);
    defer gpa.free(labels);
    @memset(labels, none);
    const bytes = try gpa.alloc(u8, room * 4);
    defer gpa.free(bytes);
    const refs = try gpa.alloc(avr.Code.Ref, fields.len * 2);
    defer gpa.free(refs);
    var p: avr.Code = .{ .m = list, .at = at, .size = size, .labels = labels, .bytes = bytes, .refs = refs };
    var off: i32 = 0;
    for (0..fields.len) |k| {
        const val = try pt.enumValueFieldIndex(ty, @intCast(k));
        var buffer: [8]u8 = @splat(0);
        val.writeToMemory(zcu, buffer[0..width]) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Unsupported,
        };
        try p.item(.{ .op = .cpi, .d = name_in, .k = buffer[0] });
        for (buffer[1..width], 1..) |x, i| {
            // `ldi` keeps the flags.
            try p.item(.{ .op = .ldi, .d = 31, .k = x });
            try p.item(.{ .op = .cpc, .d = @intCast(name_in + i), .r = 31 });
        }
        // To the next one, unless they are equal.
        try p.item(.{ .kind = .jump, .op = .brbc, .r = as.flag.z, .sym = @intCast(k) });
        for (0..2) |part| try p.item(.{ .kind = .sym, .op = .ldi, .d = @intCast(24 + part), .k = off, .part = @intCast(part) });
        const len = fields.get(ip)[k].length(ip);
        for (0..2) |part| try p.item(.{ .op = .ldi, .d = @intCast(22 + part), .k = @as(u8, @truncate(len >> @intCast(8 * part))) });
        try p.item(.{ .op = .ret });
        try p.label(@intCast(k));
        // The names stand in a row, each with a zero behind it.
        off += @intCast(len + 1);
    }
    for (0..2) |part| try p.item(.{ .op = .ldi, .d = @intCast(24 + part) });
    try p.item(.{ .op = .ret });
    try p.finish();

    var o: Writer = .{ .gpa = gpa, .bytes = bytes[0..p.len], .wide = false };
    defer o.deinit();
    for (refs[0..p.nr]) |*r| try o.address(r, .{ .lazy = .{ .kind = .const_data, .ty = ty.toIntern() } }, false);
    const own = try gpa.dupe(u8, o.bytes);
    errdefer gpa.free(own);
    return .{ .bytes = own, .relocs = try o.relocs.toOwnedSlice(gpa), .names = &.{}, .frame = &.{}, .naked = false, .lines = &.{} };
}
