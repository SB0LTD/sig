//! `__attribute__((always_inline))` on an x86: the body of the function in place of the call. Without
//! it every `_mm_*` of the headers would be a call, and a function for AVX would hand its vectors
//! over by other rules than one without.
//!
//! The function is lowered once, by itself, and kept as the front end built it; inline.sig of the
//! optimizer puts copies of it into its callers before any pass looks at them. Arguments and results
//! have places nobody else has: they never get to be registers. Where a function cannot be kept it
//! is called like any other.

const std = @import("std");
const aro = @import("aro");
const opt = @import("sig_opt");
const ir = opt.ir;
const V = ir.V;
const Ty = ir.Ty;
const Loc = ir.Loc;
const none = ir.none;
const Node = aro.Tree.Node;
const QualType = aro.QualType;
const Lower = @import("Lower.sig");
const Module = @import("Module.sig");
const machine = @import("machine.sig");
const vectors = @import("x86_vectors.sig");
const ubsan = @import("ubsan.sig");
const Error = Lower.Error;
const Value = Lower.Value;
const Ref = Lower.Ref;

pub const Kept = struct {
    body: opt.inliner.Body,
    how: How,
    ret: Shape,
    /// Registers its blobs write.
    gp: u32,
    sse: u32,
};
/// A call to replace.
pub const Site = struct { call: V, kept: *const Kept };

/// What the function itself has: both sides divide vectors alike.
const How = struct {
    sse: bool,
    avx: bool,
    fn of(l: *const Lower) How {
        return .{ .sse = vectors.on(l), .avx = l.m.x86.has(.avx) };
    }
};
/// How a value goes in or out.
const Shape = union(enum) {
    none,
    one: Ty,
    two,
    /// A vector in several registers.
    parts: struct { ty: Ty, n: u32 },
    /// The address of a copy, or of the place for the result.
    pointer,
};
fn shape(l: *const Lower, qt: QualType, how: How) Shape {
    switch (l.repOf(qt)) {
        .none => return .none,
        .int => |i| return .{ .one = i.ty },
        .flt => |t| return .{ .one = t },
        .half => return .{ .one = .i16 },
        .wide => return .two,
        .x87, .quad, .mem => {},
    }
    if (!how.sse or !qt.is(l.comp, .vector)) return .pointer;
    const size = qt.sizeofOrNull(l.comp) orelse return .pointer;
    if (size > 128) return .pointer;
    if (size <= 16) return if (opt.x86_lower.whole(@intCast(size))) |ty| .{ .one = ty } else .pointer;
    if (size % 16 != 0) return .pointer;
    const step: u32 = if (how.avx and size % 32 == 0) 32 else 16;
    if (size == step) return .{ .one = .v4i64 };
    return .{ .parts = .{ .ty = opt.x86_lower.whole(step).?, .n = @intCast(size / step) } };
}
fn resultShape(l: *const Lower, qt: QualType, how: How) Shape {
    const s = shape(l, qt, how);
    return if (s == .parts and s.parts.n > 2) .pointer else s;
}

/// Where argument or result `k` is.
fn argument(k: u32) u32 {
    return Loc.sse(1000 + k);
}
fn result(k: u32) u32 {
    return Loc.sse(900 + k);
}
const result_pointer = 902;

// The function itself.

/// The body of `g` for its callers. null: it has to be called.
fn keep(m: *Module, g: *Module.Global) Error!?*const Kept {
    if (g.placed) |k| return k;
    if (g.placing != .no) return null;
    g.placing = .now;
    const tokens = m.bodyTokens(g.def.?);
    const n = tokens[1] - tokens[0];
    var insts: u32 = @max(400, @min(n, 1 << 14) * 8);
    if (n < 6000 and !g.naked and !g.interrupt and !g.returns_twice) while (insts <= 1 << 18) : (insts *= 2) {
        const first = m.syms.items.len;
        // Data of reports would be taken back with the text of a caller that is made again.
        const text = m.out.writer.end;
        defer m.out.writer.end = text;
        const k = (build(m, g, insts) catch |e| switch (e) {
            error.NoSpace => continue,
            // It is told again when the function is compiled by itself.
            error.Unsupported => break,
            else => |x| return x,
        }) orelse break;
        // Their text has to last as long as the module.
        for (m.syms.items[first..]) |*s| {
            if (s.kind == .blob) s.keep = true;
        }
        try m.inl.data.appendSlice(m.gpa, m.out.written()[text..]);
        g.placed = k;
        g.placing = .no;
        return k;
    };
    g.placing = .never;
    return null;
}

fn build(m: *Module, g: *Module.Global, insts: u32) Error!?*const Kept {
    const features = m.features;
    const set = m.x86;
    defer {
        m.features = features;
        m.x86 = set;
    }
    m.x86 = g.x86 orelse m.x86_all;
    m.features = m.x86.generator();
    if (Lower.callsTwice(m, g)) return null;

    const mem = try m.gpa.alignedAlloc(u8, .@"16", @as(usize, insts) * 260 + (1 << 16));
    defer m.gpa.free(mem);
    var arena_state: std.heap.ArenaAllocator = .init(m.gpa);
    defer arena_state.deinit();
    const node = g.def.?.get(m.tree).function;
    const fn_ty = node.qt.get(m.comp, .func).?;
    if (fn_ty.kind == .variadic) return null;
    const first = m.syms.items.len;

    var s: ir.Scratch = .{ .mem = mem };
    var f: ir.Func = try .init(&s, .{ .insts = insts, .blocks = insts / 4, .extra = insts, .slots = insts / 4 });
    var l: Lower = .{
        .m = m,
        .tree = m.tree,
        .comp = m.comp,
        .arena = arena_state.allocator(),
        .f = &f,
        .g = g,
        .abi = try Lower.abiOf(m, fn_ty, g.tok),
        .ptr = .int(machine.word(m.arch)),
        .ret_qt = fn_ty.return_type,
        .body = node.body.?,
        .inlined = true,
        .san = ubsan.options(m, g),
    };
    f.ptr = l.ptr;
    var halves: ir.Halves = .{};
    if (l.ptr == .i32) {
        halves = try machine.halvesOf(m);
        f.halves = &halves;
    }
    l.cur = try f.newBlock();
    const how: How = .of(&l);
    const ret = resultShape(&l, l.ret_qt, how);
    try parameters(&l, fn_ty, how, ret);
    try l.finish(node.body.?);
    if (l.dynamic or l.goto_block != none) return null;
    // Two copies of a label would be one too many.
    for (m.syms.items[first..]) |*x| {
        if (x.kind == .blob and std.mem.findScalar(u8, x.text, ':') != null) return null;
    }
    for (f.insts[0..f.n]) |*i| if (i.op == .frame) return null;

    const a = m.arena;
    const k = try a.create(Kept);
    k.* = .{
        .body = .{
            .insts = try a.dupe(ir.Inst, f.insts[0..f.n]),
            .blocks = try a.dupe(ir.Block, f.blocks[0..f.nb]),
            .extra = try a.dupe(u32, f.extra[0..f.ne]),
            .slots = try a.dupe(ir.Slot, f.slots[0..f.ns]),
        },
        .how = how,
        .ret = ret,
        .gp = l.touched_gp,
        .sse = l.touched_sse,
    };
    return k;
}

fn parameters(l: *Lower, fn_ty: aro.Type.Func, how: How, ret: Shape) Error!void {
    if (ret == .pointer) {
        l.ret_slot = try l.newSlot(8, 8);
        const p = try l.add(.{ .op = .param, .ty = l.ptr, .aux = Loc.sse(result_pointer) });
        try l.store(l.ptr, try l.slotRef(l.ret_slot), p, false);
    }
    var k: u32 = 0;
    for (fn_ty.params) |p| {
        const s = shape(l, p.qt, how);
        const local: Lower.Local = if (s == .pointer) blk: {
            const slot = try l.newSlot(8, 8);
            const v = try l.add(.{ .op = .param, .ty = l.ptr, .aux = argument(k) });
            k += 1;
            try l.store(l.ptr, try l.slotRef(slot), v, false);
            break :blk .{ .pointer = slot };
        } else blk: {
            const slot = try l.newSlot(p.qt.sizeofOrNull(l.comp) orelse 1, @max(8, @min(16, p.qt.alignof(l.comp))));
            const n: u32 = switch (s) {
                .none, .pointer => 0,
                .one => 1,
                .two => 2,
                .parts => |x| x.n,
            };
            const ty: Ty = switch (s) {
                .one => |x| x,
                .parts => |x| x.ty,
                else => .i64,
            };
            for (0..n) |i| {
                const v = try l.add(.{ .op = .param, .ty = ty, .aux = argument(k) });
                k += 1;
                try l.store(ty, Lower.at(try l.slotRef(slot), @intCast(i * ty.size())), v, false);
            }
            break :blk .{ .slot = slot };
        };
        if (p.node.unpack()) |n| try l.locals.put(l.arena, n, local);
    }
}

/// `Lower.returnValue` of such a function.
pub fn returnValue(l: *Lower, x: Value) Error!void {
    var parts: [2]V = undefined;
    var n: u32 = 0;
    switch (resultShape(l, l.ret_qt, .of(l))) {
        .none => {},
        .one => |ty| {
            parts[0] = switch (x) {
                .v => |v| v,
                .at => |r| try l.load(ty, r, false),
                else => return error.Unsupported,
            };
            n = 1;
        },
        .two => {
            parts = x.pair;
            n = 2;
        },
        .parts => |p| {
            for (parts[0..p.n], 0..) |*v, i| v.* = try l.load(p.ty, Lower.at(x.at, @intCast(i * p.ty.size())), false);
            n = p.n;
        },
        .pointer => {
            const p = try l.load(l.ptr, try l.slotRef(l.ret_slot), false);
            try l.write(l.ret_qt.unqualified(), .{ .p = p }, x);
        },
    }
    const e = try l.f.newExtra(1 + 2 * n);
    l.f.extra[e] = n;
    for (parts[0..n], 0..) |v, i| l.f.extra[e + 1 + 2 * i ..][0..2].* = .{ v, result(@intCast(i)) };
    _ = try l.add(.{ .op = .ret, .aux = e });
    l.cur = try l.newBlock();
}

// Its callers.

/// A call of `g`. null: it is a call like others.
pub fn call(l: *Lower, node: Node.Index, c: Node.Call, g: *Module.Global, into: ?Ref) Error!?Value {
    if (!g.always_inline or !machine.isX86(l.m.arch)) return null;
    try vectors.checkInline(l, node, g);
    // What the sanitizers leave out they leave out of a whole function.
    if (l.m.o.tsan and g.no_tsan != l.g.no_tsan) return null;
    if (l.m.o.coverage.places() and g.no_coverage != l.g.no_coverage) return null;
    const def = (g.def orelse return null).get(l.tree).function;
    const fn_ty = def.qt.get(l.comp, .func) orelse return null;
    if (fn_ty.params.len != c.args.len) return null;
    const k = try keep(l.m, g) orelse return null;
    // A function that has grown too large for what it is worth.
    l.inlined_size += k.body.insts.len;
    if (l.inlined_size > 1 << 18) return null;

    const args = try l.arena.alloc(Value, c.args.len);
    for (args, c.args, 0..) |*a, x, i| {
        a.* = try l.expr(x);
        // The value of a later argument may change what this one points at.
        if (a.* == .at and i + 1 < c.args.len and !l.isPure(x)) {
            const qt = x.qt(l.tree).unqualified();
            const t = try l.tempFor(qt);
            try l.write(qt, t, a.*);
            a.* = .{ .at = t };
        }
    }
    l.at_node = node;
    try ubsan.arguments(l, .{ .callee = c.callee, .params = fn_ty.params, .name = null }, c.args, args);
    var list: std.ArrayList([2]u32) = .empty;
    var dst: Ref = undefined;
    if (k.ret == .pointer) {
        dst = into orelse try l.tempFor(c.qt);
        try list.append(l.arena, .{ try l.addr(dst), Loc.sse(result_pointer) });
    }
    var at: u32 = 0;
    for (args, fn_ty.params) |a, p| switch (shape(l, p.qt, k.how)) {
        .none => {},
        .one => |ty| {
            try list.append(l.arena, .{ switch (a) {
                .v => |v| v,
                .at => |r| try l.load(ty, r, false),
                else => return error.Unsupported,
            }, argument(at) });
            at += 1;
        },
        .two => {
            for (a.pair) |v| {
                try list.append(l.arena, .{ v, argument(at) });
                at += 1;
            }
        },
        .parts => |x| for (0..x.n) |i| {
            try list.append(l.arena, .{ try l.load(x.ty, Lower.at(a.at, @intCast(i * x.ty.size())), false), argument(at) });
            at += 1;
        },
        .pointer => {
            const qt = p.qt.unqualified();
            const t = try l.tempFor(qt);
            try l.write(qt, t, a);
            try list.append(l.arena, .{ try l.addr(t), argument(at) });
            at += 1;
        },
    };

    const ty: Ty, const n: u32 = switch (k.ret) {
        .none, .pointer => .{ .void, 0 },
        .one => |t| .{ t, 1 },
        .two => .{ .i64, 2 },
        .parts => |x| .{ x.ty, x.n },
    };
    const count: u32 = @intCast(list.items.len);
    const info = try l.f.newExtra(ir.Call.words + 2 * count);
    l.f.extra[info..][0..ir.Call.words].* = .{ 0, 0, if (n > 0) result(0) else none, if (n > 1) result(1) else none, 0, 0, 0, count };
    for (list.items, 0..) |x, i| l.f.extra[info + ir.Call.words + 2 * i ..][0..2].* = x;
    var r: [2]V = .{ none, none };
    r[0] = try l.add(.{ .op = .call, .ty = ty, .aux = none, .info = info });
    if (n > 1) r[1] = try l.add(.{ .op = .callres, .ty = ty, .a = r[0] });
    try l.inlines.append(l.arena, .{ .call = r[0], .kept = k });
    l.touched_gp |= k.gp;
    l.touched_sse |= k.sse;
    if (g.noreturn_) try l.stop(.unreach);
    switch (k.ret) {
        .none => return .none,
        .pointer => return .{ .at = dst },
        .two => return .{ .pair = r },
        .one => if (!l.repOf(c.qt).isMem()) return .{ .v = r[0] },
        .parts => {},
    }
    const t = try l.temp(n * ty.size(), 16);
    for (r[0..n], 0..) |v, i| try l.store(ty, Lower.at(t, @intCast(i * ty.size())), v, false);
    return .{ .at = t };
}

/// Puts the bodies in, once the caller is complete.
pub fn expand(l: *Lower) Error!void {
    const list = l.inlines.items;
    if (list.len == 0) return;
    // Symbols are the module's: both sides have the same numbers.
    const same = try l.arena.alloc(u32, l.m.syms.items.len);
    for (same, 0..) |*x, i| x.* = @intCast(i);
    for (list) |x| {
        if (!opt.inliner.possible(l.f, x.call, x.kept.body)) return error.Unsupported;
        try opt.inliner.expand(l.f, x.call, x.kept.body, same);
        // Nobody looks at what is left in the caller (`Inline.needLeft`).
        if (!l.m.inl.later) for (x.kept.body.insts) |*i| {
            if ((i.op == .call or i.op == .sym) and i.aux != none) if (l.m.inl.globals.get(i.aux)) |g| try l.m.need(g);
        };
    }
    l.inlines.clearRetainingCapacity();
}
