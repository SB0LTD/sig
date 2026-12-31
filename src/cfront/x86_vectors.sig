//! C's vectors on an x86: whole registers instead of lane by lane, the `__builtin_ia32_*` that the
//! headers are made of, and which features of the processor a function may use.
//!
//! What this file has no instructions for gives null, and Lower.sig goes lane by lane as on other
//! processors.

const std = @import("std");
const aro = @import("aro");
const opt = @import("sig_opt");
const ir = opt.ir;
const x86 = opt.x86_lower;
const V = ir.V;
const Ty = ir.Ty;
const none = ir.none;
const Node = aro.Tree.Node;
const QualType = aro.QualType;
const Lower = @import("Lower.sig");
const Module = @import("Module.sig");
const machine = @import("machine.sig");
const Error = Lower.Error;
const Value = Lower.Value;
const Ref = Lower.Ref;
const Tag = std.meta.Tag(Node);

pub const Set = x86.Set;
const Make = x86.For(Lower, Error);
const Lane = x86.Lane;

/// Whether there are registers for vectors.
pub fn on(l: *const Lower) bool {
    return machine.isX86(l.m.arch) and l.m.x86.has(.sse2);
}
fn make(l: *Lower) Make {
    return .{ .l = l, .set = l.m.x86, .long = l.m.arch == .x86_64 };
}
/// The bytes of the largest register.
fn widest(l: *const Lower) u32 {
    return if (l.m.x86.has(.avx)) 32 else 16;
}

// Features.

/// Of the processor the command line names; `general`: without the registers for floats and vectors.
pub fn ofCpu(cpu: *const std.Target.Cpu, general_only: bool) Set {
    var s: Set = .{};
    if (cpu.arch != .x86_64 and cpu.arch != .x86) return s;
    for (std.enums.values(x86.Feature)) |f| {
        const g = std.meta.stringToEnum(std.Target.x86.Feature, @tagName(f)) orelse continue;
        if (cpu.has(.x86, g)) s.add(f);
    }
    if (general_only) s.remove(.sse);
    return s;
}
/// `__attribute__((target("...")))` of a function.
pub fn target(m: *Module, g: *Module.Global, options: []const aro.Value) Error!void {
    if (!machine.isX86(m.arch)) return;
    var s = m.x86_all;
    for (options) |o| {
        if (!o.is(.bytes, m.comp)) return m.fail(g.tok, "this must be a string literal", .{});
        const text = std.mem.trimEnd(u8, o.toBytes(m.comp), "\x00");
        var wrong: []const u8 = "";
        s = s.target(text, &wrong) orelse return m.fail(g.tok, "not supported: target(\"{s}\")", .{wrong});
        g.x86_text = try m.arena.dupe(u8, text);
    }
    g.x86 = s;
}
/// A feature as `target` calls it.
fn spelled(l: *Lower, f: x86.Feature) Error![]const u8 {
    var buf: [96]u8 = undefined;
    return l.arena.dupe(u8, x86.spelled(@tagName(f), &buf));
}
/// A function that must be put in place, and needs more than its caller has.
pub fn checkInline(l: *Lower, node: Node.Index, g: *const Module.Global) Error!void {
    const s = g.x86 orelse return;
    var f = l.m.x86.lacks(s) orelse return;
    // One the function names itself, where there is one.
    var it = std.mem.splitScalar(u8, g.x86_text, ',');
    while (it.next()) |x| {
        const y = Set.named(std.mem.trim(u8, x, " \t")) orelse continue;
        if (l.m.x86.has(y)) continue;
        f = y;
        break;
    }
    const name = try spelled(l, f);
    return l.m.fail(node.tok(l.tree), "always_inline function '{s}' requires target feature '{s}', but would be inlined into function '{s}' that is compiled without support for '{s}'", .{ g.name, name, l.g.name, name });
}

/// A function that has AVX where the others have not: their instructions would wait for the upper
/// halves of its registers.
pub fn leave(l: *Lower) Error!void {
    if (!machine.isX86(l.m.arch) or !l.m.x86.has(.avx) or l.m.x86_all.has(.avx)) return;
    for (l.ret.slice()) |p| if (p.size > 16) return;
    // vzeroupper
    _ = try l.blob("\t.byte 0xc5, 0xf8, 0x77\n", &.{}, .{});
}

// Moving.

/// The size of the largest vector in it, if it is one or has one in it; it is copied in such pieces.
pub fn grain(l: *const Lower, qt: QualType) ?u32 {
    if (!on(l)) return null;
    return inside(l, qt, 0);
}
fn inside(l: *const Lower, qt: QualType, depth: u32) ?u32 {
    if (depth > 8) return null;
    switch (qt.base(l.comp).type) {
        .vector => {
            const size = qt.sizeofOrNull(l.comp) orelse return null;
            return if (size >= 16) @intCast(@min(size, 64)) else if (depth == 0 and x86.whole(@intCast(size)) != null) @intCast(size) else null;
        },
        .array => |a| return inside(l, a.elem, depth + 1),
        .@"struct", .@"union" => |r| {
            var most: ?u32 = null;
            for (r.fields) |f| {
                if (f.bit_width.unpack() != null) continue;
                const n = inside(l, f.qt, depth + 1) orelse continue;
                most = @max(most orelse 0, n);
            }
            return most;
        },
        else => return null,
    }
}
fn piece(left: u64, most: u32) Ty {
    if (left >= 32 and most >= 32) return .v4i64;
    if (left >= 16) return .v2i64;
    if (left >= 8) return .f64;
    if (left >= 4) return .f32;
    return if (left >= 2) .i16 else .i8;
}
/// False: `Lower.copy` is as good.
pub fn copy(l: *Lower, qt: QualType, to: Ref, from: Ref, size: u64, vol: bool) Error!bool {
    const n = grain(l, qt) orelse return false;
    if (size > 128) return false;
    const most = @min(n, widest(l));
    var vals: [16]struct { ty: Ty, off: i64, v: V } = undefined;
    var k: usize = 0;
    var off: u64 = 0;
    while (off < size) : (k += 1) {
        if (k == vals.len) return false;
        const ty = piece(size - off, most);
        vals[k] = .{ .ty = ty, .off = @intCast(off), .v = try l.load(ty, Lower.at(from, @intCast(off)), false) };
        off += ty.size();
    }
    for (vals[0..k]) |x| try l.store(x.ty, Lower.at(to, x.off), x.v, vol);
    return true;
}
/// False: `Lower.clear` is as good.
pub fn clear(l: *Lower, qt: QualType, to: Ref, size: u64) Error!bool {
    const n = grain(l, qt) orelse return false;
    if (size > 128) return false;
    const most = @min(n, widest(l));
    var off: u64 = 0;
    while (off < size) {
        const ty = piece(size - off, most);
        try l.store(ty, Lower.at(to, @intCast(off)), try l.con(ty, 0), false);
        off += ty.size();
    }
    return true;
}

/// A vector of `bytes` bytes as one value.
fn value(l: *Lower, r: Ref, bytes: u32) Error!?V {
    const ty = x86.whole(bytes) orelse return null;
    if (bytes > widest(l)) return null;
    return try l.load(ty, r, false);
}
fn put(l: *Lower, v: V) Error!Value {
    const ty = l.f.typeOf(v);
    const t = try l.temp(ty.size(), 16);
    try l.store(ty, t, v, false);
    return .{ .at = t };
}

// Operators.

fn lane(l: *const Lower, qt: QualType) ?Lane {
    const v = l.vectorOf(qt) orelse return null;
    // Those of `bool` have a bit for each element.
    return if (v.bits) null else laneOf(v.rep, v.size);
}
fn laneOf(rep: Lower.Rep, size: i64) ?Lane {
    return switch (rep) {
        .int => |i| if (i.bits == i.ty.bits() and size == i.ty.size()) .{ .size = @intCast(size), .signed = i.signed } else null,
        .flt => |t| .{ .size = @intCast(t.size()), .kind = .flt },
        // __bf16 has no conversions here.
        .half => |k| if (k == .ieee) .{ .size = 2, .kind = .half } else null,
        else => null,
    };
}
/// How many bytes one step takes, of vectors that are larger than a register.
fn stepOf(l: *const Lower, size: u64) ?u32 {
    if (size <= 16) return if (x86.whole(@intCast(size)) != null) @intCast(size) else null;
    if (size % 16 != 0 or size > 256) return null;
    return if (size % 32 == 0) widest(l) else 16;
}
fn binaryOf(op: Tag) ?x86.Binary {
    return switch (op) {
        .add_expr => .add,
        .sub_expr => .sub,
        .mul_expr => .mul,
        .div_expr => .div,
        .bit_and_expr => .@"and",
        .bit_or_expr => .@"or",
        .bit_xor_expr => .xor,
        .shl_expr => .shl,
        .shr_expr => .shr,
        .equal_expr => .eq,
        .not_equal_expr => .ne,
        .less_than_expr => .lt,
        .less_than_equal_expr => .le,
        .greater_than_expr => .gt,
        .greater_than_equal_expr => .ge,
        else => null,
    };
}
/// `qt`: the operands' type.
pub fn binary(l: *Lower, op: Tag, x: Ref, y: Ref, qt: QualType) Error!?Value {
    if (!on(l)) return null;
    const o = binaryOf(op) orelse return null;
    const e = lane(l, qt) orelse return null;
    const size = qt.sizeof(l.comp);
    const n = stepOf(l, size) orelse return null;
    var m = make(l);
    const t = try l.temp(size, 16);
    var off: u32 = 0;
    while (off < size) : (off += n) {
        const a = try l.load(x86.whole(n).?, Lower.at(x, off), false);
        const b = try l.load(x86.whole(n).?, Lower.at(y, off), false);
        const r = try m.binary(o, a, b, e, n) orelse return null;
        try l.store(l.f.typeOf(r), Lower.at(t, off), r, false);
    }
    return .{ .at = t };
}
/// A shift of all lanes by one number: null if `node` is no such count.
pub fn shift(l: *Lower, op: Tag, qt: QualType, x: Ref, node0: Node.Index) Error!?Value {
    if (!on(l) or (op != .shl_expr and op != .shr_expr)) return null;
    var node = node0;
    const count = while (true) switch (node.get(l.tree)) {
        .paren_expr => |p| node = p.operand,
        .cast => |c| switch (c.kind) {
            .vector_splat => break c.operand,
            .no_op => node = c.operand,
            else => return null,
        },
        else => return null,
    };
    const e = lane(l, qt) orelse return null;
    if (e.kind != .int or e.size == 1 or (op == .shr_expr and e.signed and e.size == 8)) return null;
    const size = qt.sizeof(l.comp);
    const n = stepOf(l, size) orelse return null;
    if (n == 32 and !l.m.x86.has(.avx2)) return null;
    const c = if (l.intConst(count)) |k| try l.con(.i32, k) else try l.toInt(try l.expr(count), l.repOf(count.qt(l.tree)), .{ .ty = .i32, .bits = 32, .signed = true });
    var m = make(l);
    const t = try l.temp(size, 16);
    var off: u32 = 0;
    while (off < size) : (off += n) {
        const a = try l.load(x86.whole(n).?, Lower.at(x, off), false);
        const r = try m.shift(if (op == .shl_expr) .shl else .shr, a, c, e, n) orelse return error.Unsupported;
        try l.store(l.f.typeOf(r), Lower.at(t, off), r, false);
    }
    return .{ .at = t };
}
pub fn unary(l: *Lower, o: x86.Unary, x: Ref, qt: QualType) Error!?Value {
    if (!on(l)) return null;
    const e = lane(l, qt) orelse return null;
    const size = qt.sizeof(l.comp);
    const n = stepOf(l, size) orelse return null;
    var m = make(l);
    const t = try l.temp(size, 16);
    var off: u32 = 0;
    while (off < size) : (off += n) {
        const r = try m.unary(o, try l.load(x86.whole(n).?, Lower.at(x, off), false), e, n) orelse return null;
        try l.store(l.f.typeOf(r), Lower.at(t, off), r, false);
    }
    return .{ .at = t };
}
/// `n`: a number of the lanes' type.
pub fn splat(l: *Lower, n: Value, qt: QualType) Error!?Value {
    if (!on(l) or n != .v) return null;
    const e = lane(l, qt) orelse return null;
    const size = qt.sizeof(l.comp);
    const step = stepOf(l, size) orelse return null;
    var m = make(l);
    const all = try m.splat(n.v, e, @max(16, step));
    const v = if (step < 16) try m.low(all, step) else all;
    const t = try l.temp(size, 16);
    var off: u32 = 0;
    while (off < size) : (off += step) try l.store(l.f.typeOf(v), Lower.at(t, off), v, false);
    return .{ .at = t };
}
pub fn convert(l: *Lower, x: Ref, from: QualType, to: QualType) Error!?Value {
    if (!on(l)) return null;
    const a = lane(l, from) orelse return null;
    const b = lane(l, to) orelse return null;
    var m = make(l);
    const len = l.vectorOf(from).?.len;
    const v = try value(l, x, @intCast(@min(256, from.sizeof(l.comp)))) orelse return null;
    if (to.sizeof(l.comp) > widest(l)) return null;
    return try put(l, try m.convert(v, len, a, b) orelse return null);
}
pub fn shuffle(l: *Lower, x: Ref, y: Ref, from: QualType, to: QualType, idx: []const i32) Error!?Value {
    if (!on(l)) return null;
    const e = lane(l, from) orelse return null;
    const size = from.sizeof(l.comp);
    if (size > 32 or to.sizeof(l.comp) > widest(l) or idx.len * e.size != to.sizeof(l.comp)) return null;
    var m = make(l);
    const a = try value(l, x, @intCast(size)) orelse return null;
    const b = try value(l, y, @intCast(size)) orelse return null;
    return try put(l, try m.shuffle(a, b, @intCast(size), idx, e) orelse return null);
}
/// A vector from the list of its lanes. False: one by one.
pub fn construct(l: *Lower, to: Ref, qt: QualType, items: []const Node.Index) Error!bool {
    if (!on(l)) return false;
    const e = lane(l, qt) orelse return false;
    const v = l.vectorOf(qt).?;
    const size = qt.sizeof(l.comp);
    const step = stepOf(l, size) orelse return false;
    if (v.len > 64 or @as(u64, v.len) * e.size != size) return false;
    for (items) |i| switch (i.get(l.tree)) {
        .array_filler_expr, .default_init_expr => {},
        else => if (std.meta.activeTag(l.repOf(i.qt(l.tree))) != std.meta.activeTag(v.rep)) return false,
    };
    var list: [64]V = undefined;
    var n: usize = 0;
    const zero = try l.con(e.ty(), 0);
    for (items) |i| {
        if (n == v.len) break;
        switch (i.get(l.tree)) {
            .array_filler_expr => |f| for (0..@intCast(@min(f.count, v.len - n))) |_| {
                list[n] = zero;
                n += 1;
            },
            .default_init_expr => {
                list[n] = zero;
                n += 1;
            },
            else => {
                const x = try l.expr(i);
                if (x != .v) return error.Unsupported;
                list[n] = if (l.f.typeOf(x.v) == e.ty()) x.v else return error.Unsupported;
                n += 1;
            },
        }
    }
    const per = @max(16, step) / e.size;
    const whole = std.mem.alignForward(usize, v.len, per);
    if (whole > list.len) return error.Unsupported;
    for (list[n..whole]) |*x| x.* = zero;
    var m = make(l);
    var k: usize = 0;
    while (k < whole) : (k += per) {
        var r = try m.construct(list[k..][0..per], e);
        if (step < 16) r = try m.low(r, step);
        try l.store(l.f.typeOf(r), Lower.at(to, @intCast(k * e.size)), r, false);
    }
    return true;
}

// Built-in functions.

/// `name` without `__builtin_ia32_`; null: there is none.
pub fn builtin(l: *Lower, node: Node.Index, args: []const Node.Index, qt: QualType, name: []const u8) Error!?Value {
    return try run(l, node, args, qt, x86.find(name) orelse return null);
}
/// `_mm_pause` and the like, which the headers only declare.
pub fn library(l: *Lower, node: Node.Index, name: []const u8, c: Node.Call) Error!?Value {
    if (!machine.isX86(l.m.arch)) return null;
    return try run(l, node, c.args, c.qt, x86.library(name) orelse return null);
}
fn run(l: *Lower, node: Node.Index, args: []const Node.Index, qt: QualType, b: *const x86.Builtin) Error!Value {
    if (!x86.allows(l.m.x86, b.needs)) {
        var buf: [96]u8 = undefined;
        return l.m.fail(node.tok(l.tree), "'__builtin_ia32_{s}' needs target feature {s}", .{ b.name, x86.spelled(b.needs, &buf) });
    }
    var list: [10]V = undefined;
    var known: [10]?i64 = undefined;
    if (args.len > list.len) return l.no(node, b.name);
    var sig: x86.Sig = .{ .text = b.sig };
    const ret = sig.next() orelse return l.no(node, b.name);
    for (args, 0..) |a, i| {
        const t = sig.next() orelse return l.no(node, b.name);
        const x = try l.expr(a);
        known[i] = if (x == .v) l.intConst(a) else null;
        list[i] = if (t.lanes != 0 and !t.ptr) blk: {
            if (x != .at) return l.no(node, b.name);
            break :blk try value(l, x.at, t.bytes()) orelse return l.m.fail(node.tok(l.tree), "not supported yet: vectors of {d} bytes in '__builtin_ia32_{s}'", .{ t.bytes(), b.name });
        } else if (x == .v) x.v else return l.no(node, b.name);
    }
    var m = make(l);
    const r = m.builtin(b, list[0..args.len], known[0..args.len]) catch |e| switch (e) {
        error.Unsupported => return l.m.fail(node.tok(l.tree), "not supported yet: {s} ('__builtin_ia32_{s}')", .{ m.why orelse "this built-in function", b.name }),
        else => |x| return x,
    };
    if (ret.kind == .void) return .none;
    if (r == none) return l.no(node, b.name);
    if (ret.lanes != 0) return put(l, r);
    if (ret.kind != .int) return .{ .v = r };
    const ty = l.f.typeOf(r);
    return l.convert(.{ .v = r }, .{ .int = .{ .ty = ty, .bits = @intCast(ty.bits()), .signed = ret.signed } }, l.repOf(qt));
}

/// Those that are not for one processor: `__builtin_` and `name`.
pub fn general(l: *Lower, node: Node.Index, args: []const Node.Index, qt: QualType, name: []const u8) Error!?Value {
    const eql = std.mem.eql;
    if (eql(u8, name, "elementwise_fma")) return fused(l, args, qt);
    if (eql(u8, name, "nontemporal_store")) {
        if (!on(l)) return null;
        const vt = args[0].qt(l.tree).unqualified();
        const child = (args[1].qt(l.tree).get(l.comp, .pointer) orelse return null).child;
        if (std.meta.activeTag(l.repOf(vt)) != std.meta.activeTag(l.repOf(child)) or vt.sizeof(l.comp) != child.sizeof(l.comp)) return null;
        const size = vt.sizeof(l.comp);
        var m = make(l);
        switch (l.repOf(vt)) {
            .mem => {
                if (size < 16 or size > 64 or size % 16 != 0) return null;
                const from = (try l.expr(args[0])).at;
                const to: Ref = .{ .p = (try l.expr(args[1])).v };
                const step: u32 = if (size % widest(l) == 0) widest(l) else 16;
                var off: u32 = 0;
                while (off < size) : (off += step) _ = try m.stream(try l.addr(Lower.at(to, off)), try l.load(x86.whole(step).?, Lower.at(from, off), false));
            },
            .int => |i| {
                if (i.ty != .i32 and (i.ty != .i64 or !m.long)) return null;
                const v = (try l.expr(args[0])).v;
                const to = (try l.expr(args[1])).v;
                _ = try m.builtin(x86.find(if (i.ty == .i32) "movnti" else "movnti64").?, &.{ to, v }, &.{ null, null });
            },
            else => return null,
        }
        return .none;
    }
    if (eql(u8, name, "cpu_init")) {
        _ = try l.callNamed("__cpu_indicator_init", l.intRep(), &.{}, &.{});
        return .none;
    }
    if (eql(u8, name, "cpu_supports") or eql(u8, name, "cpu_is")) {
        const text = try textOf(l, args[0]);
        var word: struct { name: []const u8, off: i64 } = .{ .name = "__cpu_model", .off = 0 };
        var bit: u32 = 0;
        if (name[4] == 's') {
            bit = x86.cpuBit(text) orelse return l.m.fail(node.tok(l.tree), "invalid cpu feature string for builtin: \"{s}\"", .{text});
            word = if (bit < 32) .{ .name = "__cpu_model", .off = 12 } else .{ .name = "__cpu_features2", .off = 4 * (@as(i64, bit) / 32 - 1) };
        } else if (!eql(u8, text, "intel") and !eql(u8, text, "amd")) return l.m.fail(node.tok(l.tree), "not supported yet: __builtin_cpu_is with another name than \"intel\" or \"amd\"", .{});
        // Nobody has to ask before: it answers at once the second time.
        _ = try l.callNamed("__cpu_indicator_init", l.intRep(), &.{}, &.{});
        const sym = try l.m.symNamed(try l.m.linkName(word.name), l.m.format == .elf and (l.m.o.pic or l.m.o.pie));
        const v = try l.load(.i32, .{ .p = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = sym }), .off = word.off }, false);
        if (name[4] == 'i') return .{ .v = try l.conv(.zext, .i32, .i8, try l.cmpc(.eq, .i32, v, if (text[0] == 'i') 1 else 2)) };
        return .{ .v = try l.binc(.@"and", .i32, if (bit % 32 == 0) v else try l.binc(.shr, .i32, v, bit % 32), 1) };
    }
    return null;
}
fn textOf(l: *Lower, node0: Node.Index) Error![]const u8 {
    var node = node0;
    while (true) switch (node.get(l.tree)) {
        .paren_expr => |x| node = x.operand,
        .cast => |x| node = x.operand,
        else => return l.m.stringText(node),
    };
}

/// `-x`: x.
fn negated(l: *const Lower, node0: Node.Index) ?Node.Index {
    var node = node0;
    while (true) switch (node.get(l.tree)) {
        .paren_expr => |x| node = x.operand,
        .cast => |x| if (x.kind == .no_op) {
            node = x.operand;
        } else return null,
        .negate_expr => |x| return x.operand,
        else => return null,
    };
}

/// `__builtin_elementwise_fma` with the instructions for it; a minus in front of a factor or of the
/// third number is part of them.
fn fused(l: *Lower, args: []const Node.Index, qt: QualType) Error!?Value {
    if (args.len != 3 or !on(l) or !l.m.x86.has(.fma)) return null;
    const size = qt.sizeof(l.comp);
    const vector = l.vectorOf(qt) != null;
    const e = (if (vector) lane(l, qt) else laneOf(l.repOf(qt), @intCast(size))) orelse return null;
    if (e.kind != .flt) return null;
    const n: u32 = if (vector) stepOf(l, size) orelse return null else e.size;
    var minus: [3]bool = undefined;
    var x: [3]Value = undefined;
    for (args, &x, &minus) |a, *v, *neg| {
        const inner = negated(l, a);
        neg.* = inner != null;
        v.* = try l.expr(inner orelse a);
    }
    var m = make(l);
    if (!vector) return .{ .v = try m.fma(x[0].v, x[1].v, x[2].v, minus[0] != minus[1], minus[2], e, n) orelse return error.Unsupported };
    const t = try l.temp(size, 16);
    var off: u32 = 0;
    while (off < size) : (off += n) {
        var v: [3]V = undefined;
        for (&v, x) |*a, b| a.* = try l.load(x86.whole(n).?, Lower.at(b.at, off), false);
        const r = try m.fma(v[0], v[1], v[2], minus[0] != minus[1], minus[2], e, n) orelse return error.Unsupported;
        try l.store(l.f.typeOf(r), Lower.at(t, off), r, false);
    }
    return .{ .at = t };
}
/// `__builtin_elementwise_` and `what`, of vectors of type `qt` with whole registers. null:
/// more_builtins.sig goes lane by lane.
pub fn elementwise(l: *Lower, what: []const u8, qt: QualType, x: []const Value) Error!?Value {
    if (!on(l) or x.len > 3) return null;
    const e = lane(l, qt) orelse return null;
    const size = qt.sizeof(l.comp);
    const n = stepOf(l, size) orelse return null;
    var m = make(l);
    const t = try l.temp(size, 16);
    var off: u32 = 0;
    while (off < size) : (off += n) {
        var v: [3]V = undefined;
        for (v[0..x.len], x) |*a, b| a.* = try l.load(x86.whole(n).?, Lower.at(b.at, off), false);
        const r = try m.elementwise(what, v[0..x.len], e, n) orelse return null;
        try l.store(l.f.typeOf(r), Lower.at(t, off), r, false);
    }
    return .{ .at = t };
}
/// The same of numbers, where there is an instruction, or a few.
pub fn number(l: *Lower, what: []const u8, rep: Lower.Rep, size: u64, x: []const Value) Error!?Value {
    if (!on(l) or x.len > 3) return null;
    const e = laneOf(rep, @intCast(size)) orelse return null;
    var v: [3]V = undefined;
    for (v[0..x.len], x) |*a, b| a.* = b.v;
    var m = make(l);
    return .{ .v = try m.scalar(what, v[0..x.len], e) orelse return null };
}
/// `__builtin_reduce_` and `what` of the vector of type `qt` at `x`. null: lane by lane.
pub fn reduce(l: *Lower, what: []const u8, qt: QualType, x: Ref) Error!?Value {
    if (!on(l)) return null;
    const e = lane(l, qt) orelse return null;
    const size = qt.sizeof(l.comp);
    if (e.kind != .int or size < 16) return null;
    const n = stepOf(l, size) orelse return null;
    var m = make(l);
    // Whole registers first, then what is in one.
    var v = try l.load(x86.whole(n).?, x, false);
    var off: u32 = n;
    while (off < size) : (off += n) v = try m.elementwise(what, &.{ v, try l.load(x86.whole(n).?, Lower.at(x, off), false) }, e, n) orelse return null;
    return .{ .v = try m.reduce(what, v, e, n) orelse return null };
}
