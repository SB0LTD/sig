//! Release builds: the machine code of zpm's optimizer (`sig_opt`) becomes `Mir`, so
//! linking and relocations work as they do for all code. The translation to the optimizer's form
//! is ../opt.sig.

const std = @import("std");
const opt = @import("sig_opt");
const front = @import("../opt.sig");
const vector_calls = @import("../vector_calls.sig");
const cfront = @import("../../cfront/cfront.sig");
const Air = @import("../../Air.sig");
const Zcu = @import("../../Zcu.sig");
const InternPool = @import("../../InternPool.sig");
const Module = @import("../../Module.sig");
const Type = @import("../../Type.sig");
const Value = @import("../../Value.sig");
const link = @import("../../link.sig");
const Mir = @import("Mir.sig");
const Select = @import("Select.sig");
const isIndirect = @import("../aarch64.sig").isIndirect;
const hasTlsDescriptor = @import("../aarch64.sig").hasTlsDescriptor;
const stack_protector = @import("../stack_protector.sig");
const coverage = @import("../coverage.sig");
const general_only = @import("../general_only.sig");
const debug_places = @import("../debug_places.sig");
const Instruction = @import("encoding.sig").Instruction;
const Register = @import("encoding.sig").Register;
const Assemble = @import("Assemble.sig");
const text_asm = @import("assembler.sig");

const ir = opt.ir;
const arm64 = opt.arm64;
const Ty = ir.Ty;
const none = ir.none;
const no = front.no;
const Error = front.Error;

fn context(pt: Zcu.PerThread, mod: *const Module, func_ty: InternPool.Index, air: Air, liveness: Air.Liveness, abi: *Abi) front.Ctx {
    const floats = !general_only.needed(&mod.resolved_target.result);
    const big = mod.resolved_target.result.cpu.arch == .aarch64be;
    return .{
        .gpa = pt.zcu.gpa,
        .pt = pt,
        .air = air,
        .liveness = liveness,
        .mod = mod,
        .target = &mod.resolved_target.result,
        .fn_type = .fromInterned(func_ty),
        .follows = mod.optimize_mode != .debug,
        // With the most significant byte first the lanes of a vector are the other way round in a
        // register: those only hold whole ones.
        .can = if (big) .{ .vec = false, .quads = floats, .float = floats, .double = floats, .sqrt = floats, .round = floats, .fma = floats, .clz = true, .ctz = true } else .{ .mul32 = true, .small = true, .masks = true, .eq64 = true, .cmp64 = true, .ends = true, .vec = floats, .float = floats, .double = floats, .sqrt = floats, .round = floats, .fma = floats, .clz = true, .ctz = true, .popcnt = floats, .half = floats, .half_double = floats },
        .arch = .{ .aarch64 = abi },
        .tail = ir.Loc.gp(30),
        .trace = .{ .loc = ir.Loc.gp(number(Select.trace_ra)) },
        .va_list = .{ .kind = if (mod.resolved_target.result.os.tag == .windows or mod.resolved_target.result.os.tag.isDarwin()) .pointer else .aapcs64 },
    };
}

/// The function's code, or null when it has to go the usual way. `last`: that way has refused it, so it
/// comes here in every mode.
pub fn generate(pt: Zcu.PerThread, func_index: InternPool.Index, air: *const Air, last: bool) std.mem.Allocator.Error!?Mir {
    const zcu = pt.zcu;
    const func = zcu.funcInfo(func_index);
    const mod = zcu.navFileScope(func.owner_nav).mod.?;
    if (!mod.resolved_target.result.cpu.arch.isAarch64()) return null;
    if (!front.wants(pt, mod, &func, air) and !(mod.patchable_function_entry == 0 and (last or onlyHere(zcu, func.ty, air)))) return null;
    var liveness: Air.Liveness = try .analyze(zcu, air.*, &zcu.intern_pool);
    defer liveness.deinit(zcu.gpa);
    var abi: Abi = .{ .isel = .forTypes(pt, air, func.owner_nav, &mod.resolved_target.result) };
    defer abi.isel.deinit();
    var cx = context(pt, mod, func.ty, air.*, liveness, &abi);
    cx.func = &func;
    if (!cx.can.float) {
        if (mixed(&cx)) cx.registers = &registers;
    } else if (assembles(&cx)) cx.registers = &all_registers;
    var out: ?Mir = null;
    return if (try front.drive(&cx, &func, Job{ .cx = &cx, .func = &func, .out = &out })) out.? else null;
}

/// Whether the function, or one it calls, is one of C whose arguments or result only this file has where C has
/// them: `Select.CallAbiIterator.differs`. It comes here in every mode.
pub fn onlyHere(zcu: *Zcu, func_ty: InternPool.Index, air: *const Air) bool {
    const ip = &zcu.intern_pool;
    const C = Select.CallAbiIterator;
    const own = ip.indexToKey(func_ty).func_type;
    if (C.anyDiffers(zcu, &own)) return true;
    for (air.instructions.items(.tag), 0..) |tag, i| switch (tag) {
        .call, .call_always_tail, .call_never_tail, .call_never_inline => {
            const x = air.unwrapCall(@fromBackingInt(@intCast(i)));
            const info = switch (ip.indexToKey(air.typeOf(x.callee, ip).toIntern())) {
                .func_type => |t| t,
                .ptr_type => |t| ip.indexToKey(t.child).func_type,
                else => continue,
            };
            if (C.anyDiffers(zcu, &info)) return true;
            if (info.is_var_args) for (x.args[info.param_types.len..]) |arg| if (C.differs(zcu, air.typeOf(arg, ip), false)) return true;
        },
        else => {},
    };
    return false;
}

/// For `front.Inliner`: a function that is not being generated yet.
pub fn summarize(pt: Zcu.PerThread, func_index: InternPool.Index, air: Air, liveness: Air.Liveness, job: front.Inliner.Kept.Job) Error!void {
    const zcu = pt.zcu;
    const func = zcu.funcInfo(func_index);
    const mod = zcu.navFileScope(func.owner_nav).mod.?;
    var abi: Abi = .{ .isel = .forTypes(pt, &air, func.owner_nav, &mod.resolved_target.result) };
    defer abi.isel.deinit();
    const cx = context(pt, mod, func.ty, air, liveness, &abi);
    return job.run(&cx);
}

/// Without registers for floats `Select` does not compute with floats, and inline assembly goes that
/// way otherwise: a function that has both comes here.
fn mixed(cx: *const front.Ctx) bool {
    const zcu = cx.pt.zcu;
    if (cx.can.float or !assembles(cx)) return false;
    const tags = cx.air.instructions.items(.tag);
    for (tags, 0..) |tag, i| switch (tag) {
        .inferred_alloc, .inferred_alloc_comptime => {},
        else => if (cx.air.typeOfIndex(@fromBackingInt(@intCast(i)), &zcu.intern_pool).scalarType(zcu).isRuntimeFloat()) return true,
    };
    return false;
}

/// Whether there is inline assembly between instructions of the compiler.
fn assembles(cx: *const front.Ctx) bool {
    return cx.fn_type.fnCallingConvention(cx.pt.zcu) != .naked and
        std.mem.findScalar(Air.Inst.Tag, cx.air.instructions.items(.tag), .assembly) != null;
}

/// Those a call keeps last.
const general_registers = [_]u8{ 9, 10, 11, 12, 13, 14, 15, 8, 7, 6, 5, 4, 3, 2, 1, 0, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28 };
/// Without those for floats: see `mixed`.
const registers: front.AsmRegisters = .{
    .find = &find,
    .gp = &general_registers,
    .memory = true,
    .saves = true,
};
/// With them.
const all_registers: front.AsmRegisters = .{
    .find = &find,
    .gp = &general_registers,
    // Calls keep only the halves of 8 to 15, and the generator needs the last two.
    .sse = &.{ 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 7, 6, 5, 4, 3, 2, 1, 0 },
    .memory = true,
    .saves = true,
};
fn find(name: []const u8) ?u32 {
    const r = (Register.parse(name) orelse return null).alias;
    return switch (r) {
        .zr, .pc => null,
        .sp => ir.Loc.gp(31),
        else => if (r.isVector()) ir.Loc.sse(number(r)) else ir.Loc.gp(number(r)),
    };
}

/// Operands and changes in registers that have a purpose of their own.
fn checkAssembly(f: *const ir.Func, syms: []const front.Sym) Error!void {
    for (syms) |x| if (x == .assembly) for (x.assembly.places) |p| if (p == .reg) {
        const at: ir.Loc = @bitCast(p.reg.loc);
        if (at.kind == .sse) {
            if (at.n >= 30) return no("operand of inline assembly in v30 or v31");
        } else switch (at.n) {
            16, 17, 29, 31 => return no("operand of inline assembly in x16, x17, x29 or sp"),
            else => {},
        }
    };
    for (f.insts[0..f.n], 0..) |*i, v| if (i.op == .call and i.aux != none and i.aux < syms.len and syms[i.aux] == .assembly) {
        if (f.call(@intCast(v)).gp_clobber & ((1 << 29) | (1 << 31)) != 0) return no("inline assembly that changes x29 or sp");
    };
}

/// Inline assembly as machine code.
const Text = struct {
    words: []const u32 = &.{},
    fixes: []const Fix = &.{},

    const Fix = struct {
        /// The word.
        at: u32,
        off: i64,
        target: union(enum) {
            /// Of the function's symbols.
            sym: u32,
            name: []const u8,
        },
    };
};
/// Outlives the call: `front.why` ends up there.
threadlocal var message: text_asm.Message = .{};
/// Operands that are symbols go by such names through the text.
const prefix = "sig.operand.";

fn assemble(cx: *const front.Ctx, arena: std.mem.Allocator, a: *const front.Assembly, nsym: usize) Error!Text {
    if (comptime !text_asm.have) return no("inline assembly next to floats (this compiler was built without zpm's assembler)");
    const zcu = cx.pt.zcu;
    const ip = &zcu.intern_pool;
    const x = cx.air.unwrapAsm(a.inst);
    var lines: Assemble = .{ .source = try arena.dupeSentinel(u8, x.source, 0), .operands = .empty };
    var n: usize = 0;
    for (0..2) |inputs| {
        var it = if (inputs == 1) x.iterateInputs() else x.iterateOutputs();
        while (it.next()) |o| {
            defer n += 1;
            if (std.mem.eql(u8, o.name, "_")) continue;
            const entry = try lines.operands.getOrPut(arena, o.name);
            if (entry.found_existing) return no("two operands of inline assembly with one name");
            entry.value_ptr.* = switch (a.places[n]) {
                .reg => |r| reg: {
                    if (isFloating(r.loc)) {
                        const v: Register.Alias = @fromBackingInt(@intCast(@backingInt(Register.Alias.v0) + @as(ir.Loc, @bitCast(r.loc)).n));
                        break :reg .{ .register = v.v() };
                    }
                    const alias: Register.Alias = @fromBackingInt(@intCast(@backingInt(Register.Alias.r0) + @as(ir.Loc, @bitCast(r.loc)).n));
                    // It is put into the text as it is, like a symbol.
                    if (r.mem) break :reg .{ .symbol = try arena.print("[{f}]", .{alias.x().fmt()}) };
                    break :reg .{ .register = if (r.ty.size() > 4) alias.x() else alias.w() };
                },
                .imm => |k| .{ .immediate = known: {
                    const ty = cx.air.typeOf(o.operand, ip);
                    const value = o.operand.toInternedAllowNone() orelse break :known k;
                    if (!ty.isAbiInt(zcu) or ty.intInfo(zcu).bits > 64) break :known k;
                    break :known switch (ty.intInfo(zcu).signedness) {
                        .signed => Value.fromInterned(value).toSignedInt(zcu),
                        .unsigned => Value.fromInterned(value).toUnsignedInt(zcu),
                    };
                } },
                .sym => |s| if (s.off != 0) return no("a place behind a symbol as an operand of inline assembly") else .{ .symbol = try arena.print(prefix ++ "{d}", .{s.id}) },
            };
        }
    }
    var words: std.ArrayList(u32) = .empty;
    var fixes: std.ArrayList(Text.Fix) = .empty;
    // Without a text it is a barrier for the compiler.
    if (std.mem.trim(u8, x.source, " \t\r\n;").len != 0) {
        var code = text_asm.whole(cx.gpa, &lines, cx.target.cpu.arch == .aarch64be, &message) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Refused => return no(message.text()),
        };
        defer code.deinit(cx.gpa);
        const out = &code.out;
        if (out.sections.len != 0) {
            const section = &out.sections[0];
            if (section.bytes.len % 4 != 0) return no("inline assembly that ends inside an instruction");
            if (section.alignment > 4) return no("inline assembly that aligns what follows");
            for (0..section.bytes.len / 4) |i| try words.append(arena, std.mem.readInt(u32, section.bytes[4 * i ..][0..4], .little));
            for (out.relocsOf(0)) |r| {
                if (r.minus != null or r.special != .none or r.target != .symbol) return no("relocation of inline assembly");
                const y = &out.symbols[r.target.symbol];
                if (y.place != .undefined) return no("inline assembly with an address of its own");
                // The others cannot be told from the instruction later.
                switch (@as(std.elf.R_AARCH64, @fromBackingInt(r.kind))) {
                    .CALL26, .JUMP26, .ADR_PREL_PG_HI21, .ADR_PREL_LO21, .ADD_ABS_LO12_NC => {},
                    else => return no("such a use of a symbol in inline assembly"),
                }
                try fixes.append(arena, .{ .at = @intCast(r.offset / 4), .off = r.addend, .target = target: {
                    if (std.mem.cutPrefix(u8, y.name, prefix)) |k| if (std.fmt.parseInt(u32, k, 10) catch null) |id| if (id < nsym) break :target .{ .sym = id };
                    break :target .{ .name = try arena.dupe(u8, y.name) };
                } });
            }
        }
    }
    // Outputs that go to memory, behind the text.
    for (a.places) |p| if (p == .reg) if (p.reg.save) |off| {
        try words.append(arena, arm64.as.encode(.{
            .op = .str,
            .ty = p.reg.ty,
            .d = @as(u8, if (isFloating(p.reg.loc)) arm64.as.vec else 0) + @as(u8, @intCast(@as(ir.Loc, @bitCast(p.reg.loc)).n)),
            .a = @intCast(@as(ir.Loc, @bitCast(a.save_at)).n),
            .imm = off,
        }, off) catch return no("outputs of inline assembly"));
    };
    return .{ .words = words.items, .fixes = fixes.items };
}

fn isFloating(loc: u32) bool {
    return @as(ir.Loc, @bitCast(loc)).kind == .sse;
}
fn number(r: anytype) u8 {
    return @intCast(@backingInt(r) - @backingInt(@as(@TypeOf(r), if (r.isVector()) .v0 else .r0)));
}

pub const Abi = struct {
    /// Only for its rules about types: both ways of generating code must agree on every place.
    isel: Select,

    pub fn convention(x: *Abi, b: *front.Build, info: InternPool.Key.FuncType, more: []const Type, out: *front.Conv) Error!void {
        const zcu = b.cg.pt.zcu;
        const isel = &x.isel;
        isel.values.clearRetainingCapacity();
        const c = info.cc != .auto and info.cc != .naked;
        var it: Select.CallAbiIterator = .init;
        it.unions = c;
        if (info.is_var_args and b.cg.target.os.tag == .windows) it.windows_var_args = .caller;
        for (info.param_types.get(&zcu.intern_pool), out.args[0..info.param_types.len]) |t, *o| {
            const ty: Type = .fromInterned(t);
            if (c and vector_calls.isVector(b, ty) and Select.CallAbiIterator.differs(zcu, ty, false)) {
                o.* = try vector(&it, b, ty, info.is_var_args, true);
                continue;
            }
            o.* = try place(isel, b, ty, (param(&it, isel, ty, false) catch |e| return failed(e)) orelse continue);
        }
        // Where the callee looks for them depends on the system.
        const darwin = b.cg.target.os.tag.isDarwin();
        const windows = b.cg.target.os.tag == .windows;
        const apart = windows or darwin;
        if (info.is_var_args) {
            const all: []const u8 = &.{ 0, 1, 2, 3, 4, 5, 6, 7 };
            out.va = .{ .stack = 16, .named = std.mem.alignForward(u32, it.nsaa, 8), .home = if (windows) .prologue else .none };
            if (!darwin) out.va.?.gp = .{ .regs = all, .used = @intCast(@backingInt(it.ngrn) - @backingInt(Select.CallAbiIterator.ngrn_start)) };
            if (!apart and !isel.only_general) out.va.?.sse = .{ .regs = all, .used = @intCast(@backingInt(it.nsrn) - @backingInt(Select.CallAbiIterator.nsrn_start)) };
        }
        for (more, out.args[info.param_types.len..][0..more.len]) |ty, *o| {
            if (c and vector_calls.isVector(b, ty) and Select.CallAbiIterator.differs(zcu, ty, false)) {
                o.* = try vector(&it, b, ty, true, false);
                continue;
            }
            const vi = (if (apart) it.nonSysvVarArg(isel, ty) else it.param(isel, ty)) catch |e| return failed(e);
            o.* = try place(isel, b, ty, vi orelse continue);
        }
        out.stack = std.mem.alignForward(u32, it.nsaa, 16);
        out.stack_align = 16;
        var ret_it: Select.CallAbiIterator = .init;
        ret_it.unions = c;
        const ty: Type = .fromInterned(info.return_type);
        if (c and ty.zigTypeTag(zcu) == .vector and Select.CallAbiIterator.differs(zcu, ty, true)) {
            out.ret = if (try vector_calls.result(b, ty, cfront.abiOf(b.cg.target))) |r| .{ .value = r } else .{ .memory = .{ .in = ir.Loc.gp(8) } };
            return;
        }
        const r = (param(&ret_it, isel, ty, true) catch |e| return failed(e)) orelse return;
        out.ret = switch (r.parent(isel)) {
            .address => |a| .{ .memory = .{ .in = ir.Loc.gp(number(a.hint(isel).?)) } },
            else => .{ .value = try place(isel, b, ty, r) },
        };
    }
    /// One of the vectors that `Select` does not know.
    fn vector(it: *Select.CallAbiIterator, b: *front.Build, ty: Type, variadic: bool, named: bool) Error!front.Passed {
        const C = Select.CallAbiIterator;
        var s = vector_calls.start(b, cfront.abiOf(b.cg.target), variadic);
        s.gp = @backingInt(it.ngrn) - @backingInt(C.ngrn_start);
        s.sse = @backingInt(it.nsrn) - @backingInt(C.nsrn_start);
        s.stack = it.nsaa;
        const r = try vector_calls.argument(b, ty, &s, named);
        it.ngrn = @fromBackingInt(@intCast(@backingInt(C.ngrn_start) + s.gp));
        it.nsrn = @fromBackingInt(@intCast(@backingInt(C.nsrn_start) + s.sse));
        it.nsaa = @intCast(s.stack);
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
    /// Whether `Select` reads an error or a flag of it in the register.
    fn isWhole(b: *front.Build, ty: Type) bool {
        return switch (ty.zigTypeTag(b.cg.pt.zcu)) {
            .error_union, .optional => true,
            else => isAggregate(b, ty),
        };
    }
    fn param(it: *Select.CallAbiIterator, isel: *Select, ty: Type, ret: bool) !?Select.Value.Index {
        return if (ret) it.ret(isel, ty) else it.param(isel, ty);
    }
    fn failed(e: anyerror) Error {
        return if (e == error.OutOfMemory) error.OutOfMemory else no("calling convention");
    }
    fn place(isel: *Select, b: *front.Build, ty: Type, vi: Select.Value.Index) Error!front.Passed {
        var r: front.Passed = .{ .extend = true };
        switch (vi.parent(isel)) {
            .address => |a| {
                r.by_ref = true;
                try r.pieces.add(if (a.hint(isel)) |x| ir.Loc.gp(number(x)) else ir.Loc.stack(@intCast(a.parent(isel).stack_slot.offset)), 0, .i64);
            },
            .stack_slot => |s| {
                // A number is at the end of its eight bytes, a structure at the start.
                const size = b.tySize(ty);
                const before: i25 = if (b.f.big and size < 8 and !isAggregate(b, ty)) @intCast(8 - @max(4, size)) else 0;
                if (b.f.big and size < 4 and !isAggregate(b, ty)) {
                    // Extended to four bytes.
                    try r.pieces.add(ir.Loc.stack(@intCast(s.offset + before)), 0, .i32);
                    return r;
                }
                r.pieces = try b.onStack(ty, @intCast(s.offset + before));
                r.pieces.left = b.f.big and isAggregate(b, ty);
            },
            .unallocated => {
                // As `ldr` of eight bytes brings it.
                r.pieces.left = b.f.big and isAggregate(b, ty);
                var it = vi.parts(isel);
                while (it.next()) |p| {
                    const x = p.hint(isel) orelse return no("argument place");
                    const off, const size = if (p == vi) .{ 0, b.tySize(ty) } else p.position(isel);
                    if (!x.isVector()) {
                        try r.pieces.add(ir.Loc.gp(number(x)), off, .i64);
                        if (size < 8 and !r.pieces.left and isWhole(b, ty)) r.pieces.p[r.pieces.n - 1].clean = @intCast(size);
                        continue;
                    }
                    try r.pieces.add(ir.Loc.sse(number(x)), off, switch (size) {
                        2, 4 => .f32,
                        8 => .f64,
                        16 => if (b.flat(ty)) |fl| (if (fl.n == 1) fl.ty[0] else .v2i64) else .v2i64,
                        else => return no("argument in a vector register"),
                    });
                }
            },
            .value, .constant => return no("argument place"),
        }
        return r;
    }
};

pub fn library(locs: []u32) front.Library {
    for (locs, 0..) |*l, i| l.* = ir.Loc.gp(@intCast(i));
    return .{ .cc = .aarch64_aapcs, .second = 1, .stack = 0 };
}

pub fn clobbers() front.Clobbers {
    return .{ .gp = 0x4007_ffff, .sse = 0xffff_00ff };
}

const Job = struct {
    cx: *const front.Ctx,
    func: *const InternPool.Key.Func,
    out: *?Mir,

    pub fn attempt(j: Job, mem: []align(16) u8, insts: u32) Error!void {
        const cx = j.cx;
        const zcu = cx.pt.zcu;
        const gpa = cx.gpa;
        var s: ir.Scratch = .{ .mem = mem };
        var f: ir.Func = undefined;
        var b = try front.start(cx, &s, &f, insts);
        if (zcu.inliner) |*in| try in.run(&b, j.func.owner_nav, &s);
        const general = general_only.needed(cx.target);
        // Those that make vectors are for the other order of bytes.
        try opt.optimize(&f, &s, if (general or f.big) .{
            .tables = true,
            .unaligned = true,
            .widen = true,
            .fma = !general,
            .off = front.passesOff(zcu.comp),
        } else .{
            .bytes = if (cx.mod.optimize_mode == .small) 0 else 16,
            .mul32 = true,
            .small = true,
            .tables = true,
            .masks = true,
            .cmp64 = true,
            .unaligned = true,
            .widen = true,
            .fma = true,
            .off = front.passesOff(zcu.comp),
        });
        // Its instructions and the constants and copies between them.
        const room = @as(usize, insts) * 4 + 1000;
        const words = try gpa.alloc(u32, room);
        defer gpa.free(words);
        const jumps = try gpa.alloc(arm64.Words.Jump, room);
        defer gpa.free(jumps);
        const refs = try gpa.alloc(arm64.Words.Ref, room);
        defer gpa.free(refs);
        const each = try gpa.alloc(u8, b.nsym);
        defer gpa.free(each);
        const each_call = try gpa.alloc(u8, b.nsym);
        defer gpa.free(each_call);
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const texts = try arena_state.allocator().alloc(Text, b.nsym);
        if (cx.registers != null) try checkAssembly(&f, b.syms[0..b.nsym]);
        for (each, each_call, b.syms[0..b.nsym], texts) |*n, *c, x, *text| {
            text.* = if (x == .assembly) try assemble(cx, arena_state.allocator(), x.assembly, b.nsym) else .{};
            n.* = switch (x) {
                .tls => |nav| if (hasTlsDescriptor(zcu, nav)) @import("../aarch64.sig").tlsDescriptorCode(0).len + 1 else 3,
                .nav => |nav| if (isIndirect(cx.target, &zcu.intern_pool, nav)) 3 else 2,
                else => 2,
            };
            c.* = switch (x) {
                .count => 5,
                .guard => if (stack_protector.guard(cx.target) == .symbol and cx.target.ofmt != .coff) 3 else 2,
                .assembly => std.math.cast(u8, text.words.len) orelse return no("a very long text of inline assembly next to floats"),
                else => 1,
            };
        }
        front.why = "a value in a vector register";
        if (general and opt.softfloat.hasFloats(&f)) return error.Unsupported;
        front.why = "ARM64";
        // Blocks may be added on the way: labels last.
        const labels = try gpa.alloc(u32, @as(usize, f.nb) * 3 + 1000);
        defer gpa.free(labels);
        @memset(labels, none);
        var sink: arm64.Words = .{ .w = words, .labels = labels, .jumps = jumps, .refs = refs, .sym_words = 2, .each = each, .each_call = each_call };
        const lines = try gpa.alloc(arm64.Words.Line, if (cx.mod.strip) 0 else room);
        defer gpa.free(lines);
        sink.lines = lines;
        const points = try gpa.alloc(arm64.Words.Point, if (b.follow) room else 0);
        defer gpa.free(points);
        sink.points = points;
        const branches = cx.mod.branches();
        try arm64.generate(&f, &s, .{
            .general = general,
            .saved_sse = if (general) 0 else 0xff00,
            .landing = branches.landing,
            .sign = switch (branches.sign) {
                .none => .none,
                .stored => .stored,
                .all => .all,
            },
            .key_b = branches.key_b,
            .lse = cx.target.cpu.has(.aarch64, .lse),
            .frame = !cx.mod.strip or !cx.mod.omit_frame_pointer,
            .probe = cx.target.os.tag == .windows or cx.mod.stack_check,
            .adjacent = cx.target.os.tag == .windows,
            .varargs = cx.target.os.tag == .windows and zcu.typeToFunc(cx.fn_type).?.is_var_args,
        }, &sink);
        front.why = "a far jump";
        try sink.finish();
        // The texts of the program are not there yet: they may.
        if (general) for (words[0..sink.n]) |w| if (general_only.isVectorWord(w)) return no("an instruction with a vector register");
        var mir = try finish(cx, &f, &sink, b.syms[0..b.nsym], texts);
        if (b.follow) {
            errdefer mir.deinit(gpa);
            // More than there is room for: only what stays in one place is shown.
            if (sink.np > points.len) f.vars.locations = &.{};
            const told = points[0..@min(sink.np, points.len)];
            const kept = try gpa.alloc(debug_places.Places.Point, told.len);
            defer gpa.free(kept);
            for (told, kept) |x, *y| y.* = .{ .at = x.at, .less = x.less };
            mir.places = try debug_places.collect(gpa, zcu, &f, b.vars[0..b.nvar], kept);
        }
        j.out.* = mir;
    }
};

/// Where lines change and inlined functions start and end, from the last to the first.
fn marksOf(cx: *const front.Ctx, f: *const ir.Func, p: *const arm64.Words) Error![]Mir.Mark {
    const gpa = cx.gpa;
    var out: std.ArrayList(Mir.Mark) = .empty;
    defer out.deinit(gpa);
    var scope: u32 = 0;
    for (0..p.nl + 1) |i| {
        // After the last one, out of everything.
        const loc = if (i < p.nl) p.lines[i].loc else 0;
        const label = if (i < p.nl) p.n - p.lines[i].at else 0;
        const to = if (loc != 0) f.places[loc - 1].scope else 0;
        // A function may be entered again and again: the optimizer mixes its code with other code.
        while (scope != to) {
            const next = f.nextScope(scope, to);
            if (next > scope) {
                const x = f.scopes[next - 1];
                // The place of the call is the last line of the caller.
                try out.append(gpa, .{ .label = label, .what = stmt(f, x.loc) });
                try out.append(gpa, .{ .label = label, .what = .{ .enter_inline = @fromBackingInt(@intCast(x.func)) } });
            } else try out.append(gpa, .{ .label = label, .what = .leave_inline });
            scope = next;
        }
        if (loc != 0) try out.append(gpa, .{ .label = label, .what = stmt(f, loc) });
    }
    std.mem.reverse(Mir.Mark, out.items);
    return out.toOwnedSlice(gpa);
}
fn stmt(f: *const ir.Func, loc: u32) @FieldType(Mir.Mark, "what") {
    const x = f.places[loc - 1];
    return .{ .stmt = .{ .line = x.line, .column = x.column } };
}

/// `Mir` keeps the instructions of the body from the last to the first.
fn finish(cx: *const front.Ctx, f: *const ir.Func, p: *arm64.Words, syms: []const front.Sym, texts: []const Text) Error!Mir {
    const gpa = cx.gpa;
    var navs: std.ArrayList(Mir.Reloc.Nav) = .empty;
    defer navs.deinit(gpa);
    var uavs: std.ArrayList(Mir.Reloc.Uav) = .empty;
    defer uavs.deinit(gpa);
    var lazies: std.ArrayList(Mir.Reloc.Lazy) = .empty;
    defer lazies.deinit(gpa);
    var globals: std.ArrayList(Mir.Reloc.Global) = .empty;
    defer globals.deinit(gpa);
    var counts: std.ArrayList(u32) = .empty;
    defer counts.deinit(gpa);
    var names: std.ArrayList([*:0]const u8) = .empty;
    defer {
        for (names.items) |x| gpa.free(std.mem.span(x));
        names.deinit(gpa);
    }
    for (p.refs[0..p.nr]) |r| {
        const sym = syms[r.m.aux];
        if (sym == .assembly) {
            const text = &texts[r.m.aux];
            @memcpy(p.w[r.at..][0..text.words.len], text.words);
            for (text.fixes) |fix| {
                const reloc: Mir.Reloc = .{ .label = p.n - 1 - (r.at + fix.at), .addend = @bitCast(fix.off) };
                switch (fix.target) {
                    .name => |x| {
                        try names.ensureUnusedCapacity(gpa, 1);
                        const name = try gpa.dupeSentinel(u8, x, 0);
                        names.appendAssumeCapacity(name.ptr);
                        try globals.append(gpa, .{ .name = name.ptr, .reloc = reloc });
                    },
                    .sym => |id| switch (syms[id]) {
                        .nav => |x| try navs.append(gpa, .{ .nav = x, .reloc = reloc }),
                        .uav => |x| try uavs.append(gpa, .{ .uav = x, .reloc = reloc }),
                        else => return no("such a symbol in inline assembly"),
                    },
                }
            }
            continue;
        }
        const last = p.n - 1 - r.at;
        if (r.m.op != .sym) {
            if (sym == .breakpoint) {
                p.w[r.at] = 0xd43e_0000; // brk #0xf000
                continue;
            }
            if (sym == .pause) {
                p.w[r.at] = 0xd503_3fdf; // isb
                continue;
            }
            if (sym == .prefetch) {
                const how = sym.prefetch.arm64() orelse return no("a prefetch of instructions for writing");
                p.w[r.at] = 0xf980_0000 | @as(u32, how); // prfm how, [x0]
                continue;
            }
            if (sym == .count) {
                p.w[r.at..][0..5].* = .{
                    0x9000_0010, // adrp x16, the counter
                    0x9100_0210, // add x16, x16, its place in the page
                    0x3940_0211, // ldrb w17, [x16]
                    0x1100_0631, // add w17, w17, #1
                    0x3900_0211, // strb w17, [x16]
                };
                try counts.append(gpa, last - 4);
                continue;
            }
            if (sym == .guard) {
                switch (stack_protector.guard(cx.target)) {
                    .thread => |offset| {
                        p.w[r.at] = 0xd53b_d040; // mrs x0, tpidr_el0
                        p.w[r.at + 1] = 0xf940_0000 | (@as(u32, @intCast(@divExact(offset, 8))) << 10); // ldr x0, [x0, #offset]
                    },
                    .symbol => |x| {
                        const indirect = cx.target.ofmt != .coff;
                        p.w[r.at] = 0x9000_0000; // adrp x0
                        p.w[r.at + 1] = 0xf940_0000; // ldr x0, [x0]
                        if (indirect) p.w[r.at + 2] = 0xf940_0000;
                        for (0..2) |k| {
                            try names.ensureUnusedCapacity(gpa, 1);
                            const name = try gpa.dupeSentinel(u8, x, 0);
                            names.appendAssumeCapacity(name.ptr);
                            try globals.append(gpa, .{ .name = name.ptr, .reloc = .{ .label = last - @as(u32, @intCast(k)) }, .indirect = indirect });
                        }
                    },
                }
                continue;
            }
            if (r.m.op == .bl) p.w[r.at] = 0x9400_0000 else p.w[r.at] = 0x1400_0000; // b
            const reloc: Mir.Reloc = .{ .label = last };
            switch (sym) {
                .nav => |x| try navs.append(gpa, .{ .nav = x, .reloc = reloc }),
                .lazy_code => |x| try lazies.append(gpa, .{ .symbol = .{ .kind = .code, .ty = x }, .reloc = reloc }),
                .name => |x| {
                    try names.ensureUnusedCapacity(gpa, 1);
                    const name = try gpa.dupeSentinel(u8, x, 0);
                    names.appendAssumeCapacity(name.ptr);
                    try globals.append(gpa, .{ .name = name.ptr, .reloc = reloc });
                },
                .uav, .lazy, .tls, .breakpoint, .assembly, .cas16, .count, .guard, .pause, .prefetch, .vector => return no("call of data"),
            }
            continue;
        }
        const d: u32 = r.m.d;
        const w = p.w[r.at..];
        var at: u32 = 0;
        var off = r.m.imm;
        if (sym == .tls and hasTlsDescriptor(cx.pt.zcu, sym.tls)) {
            if (off < 0 or off > 4095) return no("offset from a symbol");
            const words = @import("../aarch64.sig").tlsDescriptorCode(@intCast(d));
            w[0..words.len].* = words;
            w[words.len] = if (off == 0) 0xd503_201f // nop
            else arm64.as.encode(.{ .op = .add_imm, .d = r.m.d, .a = r.m.d, .imm = off }, 0) catch return no("offset from a symbol");
            const range = @import("../aarch64.sig").tls_descriptor_relocs;
            for (range[0]..range[1]) |k| try navs.append(gpa, .{ .nav = sym.tls, .reloc = .{ .label = last - @as(u32, @intCast(k)) } });
            continue;
        }
        if (sym == .tls) {
            w[0] = 0xd53b_d040 | d; // mrs d, tpidr_el0
            w[1] = 0x9140_0000 | (d << 5) | d; // add d, d, #0, lsl #12
            w[2] = 0x9100_0000 | (d << 5) | d;
            at = 1;
        } else {
            w[0] = 0x9000_0000 | d; // adrp
            w[1] = 0x9100_0000 | (d << 5) | d;
            if (sym == .nav and isIndirect(cx.target, &cx.pt.zcu.intern_pool, sym.nav)) {
                w[1] = 0xf940_0000 | (d << 5) | d; // ldr d, [d]
                if (off < 0 or off > 4095) return no("offset from a symbol");
                if (off != 0) w[2] = arm64.as.encode(.{ .op = .add_imm, .d = r.m.d, .a = r.m.d, .imm = off }, 0) catch return no("offset from a symbol");
                off = 0;
            }
        }
        for (at..at + 2) |k| {
            const reloc: Mir.Reloc = .{ .label = last - @as(u32, @intCast(k)), .addend = @bitCast(off) };
            switch (sym) {
                .nav, .tls => |x| try navs.append(gpa, .{ .nav = x, .reloc = reloc }),
                .uav => |x| try uavs.append(gpa, .{ .uav = x, .reloc = reloc }),
                .lazy => |x| try lazies.append(gpa, .{ .symbol = .{ .kind = .const_data, .ty = x }, .reloc = reloc }),
                .lazy_code, .name, .breakpoint, .assembly, .cas16, .count, .guard, .pause, .prefetch, .vector => return no("address of a library function"),
            }
        }
    }
    const marks = try marksOf(cx, f, p);
    errdefer gpa.free(marks);
    const code = try gpa.alloc(Instruction, p.n);
    errdefer gpa.free(code);
    for (code, 0..) |*x, i| x.* = @bitCast(p.w[p.n - 1 - i]);
    const nav_relocs = try navs.toOwnedSlice(gpa);
    errdefer gpa.free(nav_relocs);
    const uav_relocs = try uavs.toOwnedSlice(gpa);
    errdefer gpa.free(uav_relocs);
    const lazy_relocs = try lazies.toOwnedSlice(gpa);
    errdefer gpa.free(lazy_relocs);
    const global_relocs = try globals.toOwnedSlice(gpa);
    errdefer gpa.free(global_relocs);
    // The last one first.
    std.mem.reverse(u32, counts.items);
    const counted = try counts.toOwnedSlice(gpa);
    errdefer gpa.free(counted);
    return .{
        .body = code,
        .prologue = code[p.n..],
        .epilogue = code[p.n..],
        .literals = &.{},
        .nav_relocs = nav_relocs,
        .uav_relocs = uav_relocs,
        .lazy_relocs = lazy_relocs,
        .global_relocs = global_relocs,
        .literal_relocs = &.{},
        .coverage = counted,
        .owned_reloc_names = try names.toOwnedSlice(gpa),
        .marks = marks,
    };
}
