//! WebAssembly: the code of zpm's optimizer (`sig_opt`) becomes `Mir`, in release builds. The
//! translation to the optimizer's form is ../opt.sig. What is refused goes through CodeGen.sig, as
//! everything does without optimization; both follow the same conventions (`convertZcuFnType` in
//! link/Wasm.sig has the types of functions), so that they can call each other.

const std = @import("std");
const opt = @import("sig_opt");
const front = @import("../opt.sig");
const abi = @import("abi.sig");
const assembly = @import("assembly.sig");
const Air = @import("../../Air.sig");
const Zcu = @import("../../Zcu.sig");
const InternPool = @import("../../InternPool.sig");
const Module = @import("../../Module.sig");
const Type = @import("../../Type.sig");
const CodeGen = @import("CodeGen.sig");
const Mir = @import("Mir.sig");

const ir = opt.ir;
const wasm = opt.wasm;
const M = wasm.as.M;
const none = ir.none;
const no = front.no;
const Error = front.Error;

fn context(pt: Zcu.PerThread, mod: *const Module, func_ty: InternPool.Index, air: Air, liveness: Air.Liveness) front.Ctx {
    const target = &mod.resolved_target.result;
    return .{
        .gpa = pt.zcu.gpa,
        .pt = pt,
        .air = air,
        .liveness = liveness,
        .mod = mod,
        .target = target,
        .fn_type = .fromInterned(func_ty),
        .can = .{
            .vec = target.cpu.has(.wasm, .simd128),
            .mul32 = true,
            .small = true,
            .round = true,
            .clz = true,
            .ctz = true,
            .popcnt = true,
        },
        .arch = .{ .wasm = .{} },
        .va_list = .{ .kind = .pointer },
        // Like every argument, on the operand stack.
        .tail = if (target.cpu.has(.wasm, .tail_call)) ir.Loc.gp(0) else null,
    };
}

/// Whether the function has been generated: into the lists of `cg`, which are empty otherwise.
/// Fails when its inline assembly is wrong.
pub fn generate(cg: *CodeGen, pt: Zcu.PerThread, func: *const InternPool.Key.Func) CodeGen.Error!bool {
    const zcu = pt.zcu;
    const mod = zcu.navFileScope(func.owner_nav).mod.?;
    if (!front.wants(pt, mod, func, &cg.air)) return false;
    var cx = context(pt, mod, func.ty, cg.air, cg.liveness);
    cx.func = func;
    var failed: ?CodeGen.Error = null;
    var job: Job = .{ .cg = cg, .cx = &cx, .func = func, .inlined = zcu.inliner != null, .failed = &failed };
    if (try front.drive(&cx, func, job)) return true;
    // What was copied into it may have been too much.
    if (job.inlined and failed == null) {
        job.inlined = false;
        if (try front.drive(&cx, func, job)) return true;
    }
    if (failed) |e| return e;
    reset(cg);
    return false;
}

/// For `front.Inliner`: a function that is not being generated yet.
pub fn summarize(pt: Zcu.PerThread, func_index: InternPool.Index, air: Air, liveness: Air.Liveness, job: front.Inliner.Kept.Job) Error!void {
    const zcu = pt.zcu;
    const func = zcu.funcInfo(func_index);
    const mod = zcu.navFileScope(func.owner_nav).mod.?;
    const cx = context(pt, mod, func.ty, air, liveness);
    return job.run(&cx);
}

/// Whether variables of a thread are its own: without atomics and bulk memory there is no second
/// one, whatever the module allows, nor without memory that is shared. An object does not know
/// what it becomes a part of.
pub fn hasThreads(cx: *const front.Ctx) bool {
    const config = &cx.pt.zcu.comp.config;
    const is_obj = config.output_mode == .Obj or (config.output_mode == .Lib and config.link_mode == .static);
    return !cx.mod.single_threaded and cx.target.cpu.hasAll(.wasm, &.{ .atomics, .bulk_memory }) and
        (config.shared_memory or is_obj);
}

/// Everything that is no address, a number or a vector for which there is a type is in memory, and
/// its address is what is passed. C's convention also takes apart what C has as one or two numbers.
pub const Abi = struct {
    pub fn convention(_: Abi, b: *front.Build, info: InternPool.Key.FuncType, more: []const Type, out: *front.Conv) Error!void {
        const zcu = b.cg.pt.zcu;
        const target = b.cg.target;
        const c_abi = info.cc == .wasm_mvp;
        var next: u32 = 0;
        const ret: Type = .fromInterned(info.return_type);
        if (CodeGen.firstParamSRet(info.cc, ret, zcu, target)) {
            out.ret = .{ .memory = .{ .in = place(&next) } };
        } else if (ret.hasRuntimeBits(zcu)) {
            var r: front.Passed = .{};
            if (c_abi) try foreign(b, ret, &next, &r) else try single(b, ret, ret, 0, &r);
            for (r.pieces.p[0..r.pieces.n], 0..) |*p, k| p.loc = ir.Loc.gp(@intCast(k));
            if (r.pieces.n != 1 or r.by_ref) return no("return place");
            next = 0;
            out.ret = .{ .value = r };
        } else if (ret.isError(zcu)) {
            // The linker's types have an i32 here.
            return no("an error union without a payload or errors");
        }
        for (info.param_types.get(&zcu.intern_pool), out.args[0..info.param_types.len]) |t, *o| {
            const ty: Type = .fromInterned(t);
            if (!ty.hasRuntimeBits(zcu)) continue;
            var r: front.Passed = .{};
            if (c_abi) {
                try foreign(b, ty, &next, &r);
            } else if (CodeGen.isPair(ty, zcu)) {
                for (0..2) |k| try r.pieces.add(place(&next), b.ptr.size() * k, b.ptr);
            } else if (CodeGen.isByRef(ty, zcu, target)) {
                r.by_ref = true;
                try r.pieces.add(place(&next), 0, b.ptr);
            } else try single(b, ty, ty, place(&next), &r);
            o.* = r;
        }
        if (!info.is_var_args) return;
        out.va = .{ .stack = 0, .named = 0, .area = place(&next) };
        // Those without a name: one after the other in memory, at multiples of 4 bytes at least.
        var at: u32 = 0;
        for (more, out.args[info.param_types.len..][0..more.len]) |ty, *o| {
            if (!ty.hasRuntimeBits(zcu)) continue;
            var r: front.Passed = .{};
            var size: u32 = b.ptr.size();
            var al = size;
            switch (abi.classifyType(ty, zcu, target)) {
                .unrolled => return no("a vector as a variable argument"),
                .indirect => {
                    r.by_ref = true;
                    try r.pieces.add(ir.Loc.stack(std.mem.alignForward(u32, at, al)), 0, b.ptr);
                },
                .direct, .double_i64 => {
                    if (b.tySize(ty) > 16) return no("an integer above 128 bits as an argument");
                    size = @intCast(b.tySize(ty));
                    al = @intCast(@max(4, b.tyAlign(ty).toByteUnits().?));
                    const from = std.mem.alignForward(u32, at, al);
                    if (size < 4) {
                        try single(b, ty, ty, ir.Loc.stack(from), &r);
                    } else r.pieces = try b.onStack(ty, from);
                },
            }
            at = std.mem.alignForward(u32, at, al) + std.mem.alignForward(u32, size, 4);
            o.* = r;
        }
        out.stack = at;
    }
    fn place(next: *u32) u32 {
        const k = next.*;
        next.* += 1;
        return ir.Loc.gp(k);
    }
    /// `ty` as a value of the type that `as`, which is all of it, has here.
    fn single(b: *front.Build, ty: Type, as: Type, loc: u32, r: *front.Passed) Error!void {
        const t: ir.Ty = switch (CodeGen.typeToValtype(as, b.cg.pt.zcu, b.cg.target)) {
            .i32 => .i32,
            .i64 => .i64,
            .f32 => .f32,
            .f64 => .f64,
            .v128 => blk: {
                const fl = b.flat(as) orelse return no("a vector as an argument");
                if (fl.n != 1 or !fl.ty[0].isVec()) return no("a vector as an argument");
                break :blk fl.ty[0];
            },
        };
        if (b.tySize(ty) > t.size()) return no("an argument of another size");
        try r.pieces.add(loc, 0, t);
    }
    /// The convention of C, with `next` for the parameters.
    fn foreign(b: *front.Build, ty: Type, next: *u32, r: *front.Passed) Error!void {
        const zcu = b.cg.pt.zcu;
        switch (abi.classifyType(ty, zcu, b.cg.target)) {
            .direct => |x| {
                // A vector of 128 bits whose elements have no vectors here.
                if (x.zigTypeTag(zcu) == .vector and CodeGen.determineSimdStoreStrategy(x, zcu, b.cg.target) != .direct)
                    return no("a vector as an argument");
                try single(b, ty, x, place(next), r);
            },
            .double_i64 => {
                if (b.tySize(ty) != 16) return no("an integer above 128 bits as an argument");
                for (0..2) |k| try r.pieces.add(place(next), 8 * k, .i64);
            },
            .indirect => {
                r.by_ref = true;
                try r.pieces.add(place(next), 0, b.ptr);
            },
            .unrolled => |v| {
                const size = v.elem_type.abiSize(zcu);
                if (size < 4 or size > 8 or v.elem_type.toIntern() == .bool_type) return no("a vector as an argument");
                var e: front.Passed = .{};
                for (0..v.len) |k| {
                    e.pieces.n = 0;
                    try single(b, v.elem_type, v.elem_type, place(next), &e);
                    try r.pieces.add(e.pieces.p[0].loc, k * size, e.pieces.p[0].ty);
                }
            },
        }
    }
    /// The parameters of a function as the generator wants them.
    fn signature(b: *front.Build, info: InternPool.Key.FuncType, out: []wasm.as.Val) Error![]const wasm.as.Val {
        var cv: front.Conv = .{};
        try convention(.{}, b, info, &.{}, &cv);
        var n: usize = 0;
        if (cv.ret == .memory) try put(out, &n, b.ptr);
        for (cv.args[0..info.param_types.len]) |*a| if (a.*) |*x| {
            for (x.pieces.p[0..x.pieces.n]) |p| try put(out, &n, p.ty);
        };
        if (cv.va != null) try put(out, &n, b.ptr);
        return out[0..n];
    }
    fn put(out: []wasm.as.Val, n: *usize, ty: ir.Ty) Error!void {
        if (n.* == out.len) return no("many parameters");
        out[n.*] = wasm.valOf(ty) orelse return no("the type of a parameter");
        n.* += 1;
    }
};

pub fn library(locs: []u32) front.Library {
    for (locs, 0..) |*l, i| l.* = ir.Loc.gp(@intCast(i));
    return .{ .cc = .wasm_mvp, .second = 1, .stack = 0 };
}

/// Nothing of an attempt, but the type of the function itself.
fn reset(cg: *CodeGen) void {
    cg.mir_instructions.shrinkRetainingCapacity(0);
    cg.mir_extra.clearRetainingCapacity();
    cg.mir_locals.clearRetainingCapacity();
    cg.mir_uavs.clearRetainingCapacity();
    cg.mir_indirect_function_set.clearRetainingCapacity();
    cg.mir_func_tys.shrinkRetainingCapacity(1);
    cg.error_name_table_ref_count = 0;
}

const Job = struct {
    cg: *CodeGen,
    cx: *const front.Ctx,
    func: *const InternPool.Key.Func,
    inlined: bool,
    failed: *?CodeGen.Error,

    pub fn attempt(j: Job, mem: []align(16) u8, insts: u32) Error!void {
        const cx = j.cx;
        const zcu = cx.pt.zcu;
        const cpu = &cx.target.cpu;
        reset(j.cg);
        var s: ir.Scratch = .{ .mem = mem };
        var f: ir.Func = undefined;
        var b = try front.start(cx, &s, &f, insts);
        if (j.inlined) if (zcu.inliner) |*in| try in.run(&b, j.func.owner_nav, &s);
        front.why = "WebAssembly";
        const simd = cpu.has(.wasm, .simd128);
        try opt.optimize(&f, &s, .{
            .bytes = if (simd) 16 else 0,
            .mul32 = simd,
            .small = simd,
            .tables = true,
            .masks = simd,
            .cmp64 = simd,
            .off = front.passesOff(zcu.comp),
        });
        var types: [256]wasm.as.Val = undefined;
        const params = try Abi.signature(&b, zcu.typeToFunc(cx.fn_type).?, &types);
        const bulk = cpu.has(.wasm, .bulk_memory_opt) or cpu.has(.wasm, .bulk_memory);
        const conf: wasm.Config = .{
            .params = params,
            .sign_ext = cpu.has(.wasm, .sign_ext),
            .sat_convert = cpu.has(.wasm, .nontrapping_fptoint),
            .bulk_memory = bulk,
            .len0 = cpu.has(.wasm, .nontrapping_bulk_memory_len0),
            .simd = simd,
            .atomics = cpu.has(.wasm, .atomics),
            // As link/Wasm.sig declares it.
            .table64 = cpu.arch == .wasm64,
            .library = if (bulk) @splat(none) else .{
                try b.number(.{ .name = "memcpy" }),
                try b.number(.{ .name = "memmove" }),
                try b.number(.{ .name = "memset" }),
            },
            .red_zone = cx.mod.red_zone,
            .why = &front.why,
        };
        var room: [4096]u8 = undefined;
        var sink: Sink = .{
            .cg = j.cg,
            .f = &f,
            .lines = !cx.mod.strip,
            .syms = b.syms[0..b.nsym],
            .params = @intCast(params.len),
            .wide = cpu.arch == .wasm64,
            .w = .{ .b = &room },
            .failed = j.failed,
        };
        try wasm.generate(&f, &s, conf, &sink);
        try sink.flush();
        // Its last `end` is the function's.
        try j.cg.addTag(.dbg_epilogue_begin);
    }
};

/// Instructions go into `Mir` as bytes, but for those the linker has a part in.
const Sink = struct {
    cg: *CodeGen,
    f: *const ir.Func,
    /// Whether anybody wants to know them, and the place of the last instruction in `f.places`.
    lines: bool,
    loc: u32 = 0,
    syms: []const front.Sym,
    /// How many parameters the function has: the numbers of the first locals.
    params: u32,
    /// Addresses of 64 bits.
    wide: bool,
    w: wasm.as.Bytes,
    failed: *?CodeGen.Error,

    pub const Fail = Error;

    pub fn begin(x: *Sink, fr: wasm.Frame) Fail!void {
        const cg = x.cg;
        try cg.mir_locals.ensureUnusedCapacity(cg.gpa, fr.locals.len);
        for (fr.locals) |t| cg.mir_locals.appendAssumeCapacity(valtype(t));
    }
    pub fn inst(x: *Sink, m: M) Fail!void {
        const cg = x.cg;
        if (x.lines and m.loc != 0 and m.loc != x.loc) {
            x.loc = m.loc;
            const at = x.f.places[m.loc - 1];
            try x.flush();
            try cg.addInst(.{ .tag = .dbg_line, .data = .{ .payload = try cg.addExtra(@as(Mir.DbgLineColumn, .{
                .func = if (at.scope == 0) cg.func_index else @fromBackingInt(@intCast(x.f.scopes[at.scope - 1].func)),
                .line = at.line,
                .column = at.column,
            })) } });
        }
        switch (m.op) {
            .address => {
                try x.flush();
                return x.address(x.syms[m.aux], m.imm);
            },
            .stack_get, .stack_set => {
                try x.flush();
                return cg.addTag(if (m.op == .stack_get) .global_get_sp else .global_set_sp);
            },
            .call, .return_call => {
                try x.flush();
                return x.call(x.syms[m.aux], m.op == .return_call);
            },
            .call_indirect, .return_call_indirect => {
                try x.flush();
                const ty: InternPool.Index = @fromBackingInt(@intCast(m.aux));
                try cg.mir_func_tys.put(cg.gpa, ty, {});
                return cg.addInst(.{
                    .tag = if (m.op == .call_indirect) .call_indirect else .return_call_indirect,
                    .data = .{ .ip_index = ty },
                });
            },
            .br_table => {
                // As long as the program likes.
                try x.flush();
                const at: u32 = @intCast(cg.mir_extra.items.len);
                try cg.mir_extra.ensureUnusedCapacity(cg.gpa, 1 + m.labels.len);
                cg.mir_extra.appendAssumeCapacity(@intCast(m.labels.len));
                cg.mir_extra.appendSliceAssumeCapacity(m.labels);
                return cg.addInst(.{ .tag = .br_table, .data = .{ .payload = at } });
            },
            else => {
                // The longest one is a constant of 16 bytes.
                if (x.w.b.len - x.w.n < 32) try x.flush();
                return x.w.inst(m);
            },
        }
    }
    fn flush(x: *Sink) Fail!void {
        const n = x.w.n;
        if (n == 0) return;
        const cg = x.cg;
        const words = @divCeil(n, 4);
        @memset(x.w.b[n .. 4 * words], 0);
        const at: u32 = @intCast(cg.mir_extra.items.len);
        try cg.mir_extra.ensureUnusedCapacity(cg.gpa, 1 + words);
        cg.mir_extra.appendAssumeCapacity(@intCast(n));
        for (0..words) |k| cg.mir_extra.appendAssumeCapacity(std.mem.readInt(u32, x.w.b[4 * k ..][0..4], .little));
        x.w.n = 0;
        try cg.addInst(.{ .tag = .raw, .data = .{ .payload = at } });
    }

    fn address(x: *Sink, sym: front.Sym, off: i64) Fail!void {
        const cg = x.cg;
        const ip = &cg.zcu.intern_pool;
        // The linker adds what is inside of an object, and cannot do it below zero.
        const near: i32 = if (off > 0 and off <= std.math.maxInt(i32)) @intCast(off) else 0;
        switch (sym) {
            .nav => |nav| if (ip.isFunctionType(ip.getNav(nav).resolved.?.type)) {
                if (off != 0) return no("an address inside of a function");
                try cg.mir_indirect_function_set.put(cg.gpa, nav, {});
                return cg.addInst(.{ .tag = .func_ref, .data = .{ .nav_index = nav } });
            } else if (near == 0) {
                try cg.addInst(.{ .tag = .nav_ref, .data = .{ .nav_index = nav } });
            } else try cg.addInst(.{ .tag = .nav_ref_off, .data = .{
                .payload = try cg.addExtra(@as(Mir.NavRefOff, .{ .nav_index = nav, .offset = near })),
            } }),
            .uav => |uav| {
                if (ip.isFunctionType(ip.typeOf(uav.val))) return no("the address of a function without a name");
                try cg.useUav(uav.val, uav.orig_ty);
                if (near == 0) {
                    try cg.addInst(.{ .tag = .uav_ref, .data = .{ .ip_index = uav.val } });
                } else try cg.addInst(.{ .tag = .uav_ref_off, .data = .{
                    .payload = try cg.addExtra(@as(Mir.UavRefOff, .{ .value = uav.val, .offset = near })),
                } });
            },
            .lazy => |ty| {
                if (ty != .anyerror_type) return no("data made from a type");
                cg.error_name_table_ref_count += 1;
                try cg.addTag(.error_name_table_ref);
                return x.plus(off);
            },
            .lazy_code => |ty| {
                try cg.addInst(.{ .tag = .enum_tag_name_table_ref, .data = .{ .ip_index = ty } });
                return x.plus(off);
            },
            .tls => |nav| {
                try cg.addInst(.{ .tag = .nav_tls_addr, .data = .{ .nav_index = nav } });
                return x.plus(off);
            },
            else => return no("the address of a function of the library"),
        }
        try x.plus(off - near);
    }
    fn plus(x: *Sink, off: i64) Fail!void {
        if (off == 0) return;
        try x.w.inst(.{ .op = if (x.wide) .i64_const else .i32_const, .imm = off });
        try x.w.inst(.{ .op = if (x.wide) .i64_add else .i32_add });
    }

    fn call(x: *Sink, sym: front.Sym, tail: bool) Fail!void {
        const cg = x.cg;
        switch (sym) {
            .nav => |nav| try cg.addInst(.{ .tag = if (tail) .return_call_nav else .call_nav, .data = .{ .nav_index = nav } }),
            .name => |name| {
                const f = std.meta.stringToEnum(Mir.Intrinsic, name) orelse return no("a function of the library");
                try cg.addInst(.{ .tag = if (tail) .return_call_intrinsic else .call_intrinsic, .data = .{ .intrinsic = f } });
            },
            .lazy_code => |ty| try cg.addInst(.{ .tag = .call_tag_index, .data = .{ .ip_index = ty } }),
            .lazy => try cg.addTag(.errors_len),
            .assembly => |a| try x.text(a),
            else => return no(@tagName(sym)),
        }
    }
    /// Inline assembly, whose inputs are on the operand stack.
    fn text(x: *Sink, a: *const front.Assembly) Fail!void {
        const cg = x.cg;
        const u = cg.air.unwrapAsm(a.inst);
        const first = x.params + @as(u32, @intCast(cg.mir_locals.items.len));
        for (a.places) |p| try cg.mir_locals.append(cg.gpa, valtype(wasm.valOf(p.reg.ty) orelse return no("inline assembly")));
        var names: assembly.LocalMap = .empty;
        defer names.deinit(cg.gpa);
        var it = u.iterateOutputs();
        while (it.next()) |o| try names.put(cg.gpa, o.name, first + o.index);
        it = u.iterateInputs();
        while (it.next()) |o| {
            const r = try names.getOrPut(cg.gpa, o.name);
            if (r.found_existing) return no("two operands of inline assembly with one name");
            r.value_ptr.* = first + @as(u32, @intCast(u.outputs.len)) + o.index;
        }
        var k = a.places.len;
        while (k > u.outputs.len) {
            k -= 1;
            try cg.addLocal(.local_set, first + @as(u32, @intCast(k)));
        }
        // "0": it is in the output to begin with.
        it = u.iterateInputs();
        while (it.next()) |o| if (u.outputs.len != 0 and std.mem.eql(u8, o.constraint, "0")) {
            try cg.addLocal(.local_get, first + @as(u32, @intCast(u.outputs.len)) + o.index);
            try cg.addLocal(.local_set, first);
        };
        assembly.assemble(cg, u.source, &names) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            // It has been said what is wrong with it.
            else => |other| {
                x.failed.* = other;
                return no("inline assembly");
            },
        };
        if (u.outputs.len != 0) try cg.addLocal(.local_get, first);
    }
    fn valtype(t: wasm.as.Val) std.wasm.Valtype {
        return @fromBackingInt(@backingInt(t));
    }
};
