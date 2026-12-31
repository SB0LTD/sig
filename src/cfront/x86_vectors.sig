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

/// Of the processor the command line names.
pub fn ofCpu(cpu: *const std.Target.Cpu) Set {
    var s: Set = .{};
    if (cpu.arch != .x86_64 and cpu.arch != .x86) return s;
    for (std.enums.values(x86.Feature)) |f| {
        const g = std.meta.stringToEnum(std.Target.x86.Feature, @tagName(f)) orelse continue;
        if (cpu.has(.x86, g)) s.add(f);
    }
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
    const name = try l.arena.dupe(u8, @tagName(f));
    if (std.mem.startsWith(u8, name, "sse4_") or std.mem.startsWith(u8, name, "avx10_")) {
        for (name) |*c| if (c.* == '_') {
            c.* = '.';
        };
    } else for (name) |*c| if (c.* == '_') {
        c.* = '-';
    };
    return name;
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
    return laneOf(v.rep, v.size);
}
fn laneOf(rep: Lower.Rep, size: i64) ?Lane {
    return switch (rep) {
        .int => |i| if (i.bits == i.ty.bits() and size == i.ty.size()) .{ .size = @intCast(size), .signed = i.signed } else null,
        .flt => |t| .{ .size = @intCast(t.size()), .kind = .flt },
        .half => .{ .size = 2, .kind = .half },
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
    if (!x86.allows(l.m.x86, b.needs)) return l.m.fail(node.tok(l.tree), "'__builtin_ia32_{s}' needs target feature {s}", .{ b.name, b.needs });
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
    if (std.mem.cutPrefix(u8, name, "elementwise_")) |what| return elementwise(l, node, args, qt, what);
    if (std.mem.cutPrefix(u8, name, "reduce_")) |what| return reduce(l, node, args, what);
    if (eql(u8, name, "nondeterministic_value")) {
        // Any value will do.
        if (!l.repOf(qt).isMem()) return try l.convert(.{ .v = try l.con(.i32, 0) }, .{ .int = .{ .ty = .i32, .bits = 32, .signed = true } }, l.repOf(qt));
        const t = try l.tempFor(qt);
        if (!try clear(l, qt, t, qt.sizeof(l.comp))) try l.clear(t, qt.sizeof(l.comp));
        return .{ .at = t };
    }
    if (eql(u8, name, "nontemporal_load")) {
        const p = (try l.expr(args[0])).v;
        const r: Ref = .{ .p = p };
        if (!l.repOf(qt).isMem()) return try l.read(qt.unqualified(), r);
        const t = try l.tempFor(qt);
        try l.write(qt.unqualified(), t, .{ .at = r });
        return .{ .at = t };
    }
    if (eql(u8, name, "nontemporal_store")) {
        const x = try l.expr(args[0]);
        const vt = args[0].qt(l.tree).unqualified();
        const p = (try l.expr(args[1])).v;
        const to: Ref = .{ .p = p };
        if (on(l)) {
            var m = make(l);
            if (x == .at) {
                const size: u32 = @intCast(vt.sizeof(l.comp));
                const n = widest(l);
                if (size >= 16 and size <= 64 and size % 16 == 0) {
                    const step = if (size % n == 0) n else 16;
                    var off: u32 = 0;
                    while (off < size) : (off += step) _ = try m.stream(try l.addr(Lower.at(to, off)), try l.load(x86.whole(step).?, Lower.at(x.at, off), false));
                    return .none;
                }
            } else if (x == .v and (l.f.typeOf(x.v) == .i32 or (l.f.typeOf(x.v) == .i64 and m.long))) {
                _ = try m.builtin(x86.find(if (l.f.typeOf(x.v) == .i32) "movnti" else "movnti64").?, &.{ p, x.v }, &.{ null, null });
                return .none;
            }
        }
        // Only a hint how to write.
        try l.write(vt, to, x);
        return .none;
    }
    if (!machine.isX86(l.m.arch)) return null;
    if (eql(u8, name, "readcyclecounter")) return try run(l, node, &.{}, qt, x86.find("rdtsc").?);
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
fn elementwise(l: *Lower, node: Node.Index, args: []const Node.Index, qt: QualType, what: []const u8) Error!?Value {
    if (args.len == 0 or args.len > 3) return null;
    var minus: [3]bool = @splat(false);
    var x: [3]Value = undefined;
    const fused = std.mem.eql(u8, what, "fma") and args.len == 3 and on(l) and l.m.x86.has(.fma);
    for (args, 0..) |a, i| {
        const inner = if (fused) negated(l, a) else null;
        minus[i] = inner != null;
        x[i] = try l.expr(inner orelse a);
    }
    var m = make(l);
    const c = l.vectorOf(qt) orelse {
        // A number.
        const rep = l.repOf(qt);
        const e = laneOf(rep, @intCast(qt.sizeof(l.comp))) orelse return l.no(node, "this builtin with this type");
        var v: [3]V = undefined;
        for (v[0..args.len], x[0..args.len]) |*a, b| a.* = b.v;
        const r = if (fused) try m.fma(v[0], v[1], v[2], minus[0] != minus[1], minus[2], e, e.size) else try one(l, &m, what, v[0..args.len], e);
        return .{ .v = r orelse return l.no(node, "this builtin with this type") };
    };
    const size = qt.sizeof(l.comp);
    const e = laneOf(c.rep, c.size) orelse return l.no(node, "this builtin with this type");
    const t = try l.temp(size, 16);
    if (on(l)) if (stepOf(l, size)) |n| {
        var off: u32 = 0;
        const done = while (off < size) : (off += n) {
            var v: [3]V = undefined;
            for (v[0..args.len], x[0..args.len]) |*a, b| a.* = try l.load(x86.whole(n).?, Lower.at(b.at, off), false);
            const r = (if (fused) try m.fma(v[0], v[1], v[2], minus[0] != minus[1], minus[2], e, n) else try m.elementwise(what, v[0..args.len], e, n)) orelse break false;
            try l.store(l.f.typeOf(r), Lower.at(t, off), r, false);
        } else true;
        if (done) return .{ .at = t };
    };
    for (0..c.len) |i| {
        const off = @as(i64, @intCast(i)) * c.size;
        var v: [3]V = undefined;
        for (v[0..args.len], x[0..args.len], minus[0..args.len]) |*a, b, neg| {
            a.* = try l.load(e.ty(), Lower.at(b.at, off), false);
            if (neg) a.* = (try l.negate(c.rep, .{ .v = a.* })).v;
        }
        try l.store(e.ty(), Lower.at(t, off), try one(l, &m, what, v[0..args.len], e) orelse return l.no(node, "this builtin with this type"), false);
    }
    return .{ .at = t };
}
/// One lane; what the processor has no instruction for is a function of the library.
fn one(l: *Lower, m: *Make, what: []const u8, v: []const V, e: Lane) Error!?V {
    if (machine.isX86(l.m.arch) or e.kind == .int) if (counted(l, what)) if (try m.scalar(what, v, e)) |r| return r;
    if (e.kind != .flt or v.len > 3) return null;
    const names = [_][2][]const u8{
        .{ "fma", "fma" },     .{ "min", "fmin" },   .{ "max", "fmax" },     .{ "minnum", "fmin" }, .{ "maxnum", "fmax" },
        .{ "sqrt", "sqrt" },   .{ "abs", "fabs" },   .{ "ceil", "ceil" },    .{ "floor", "floor" }, .{ "trunc", "trunc" },
        .{ "round", "round" }, .{ "rint", "rint" },  .{ "nearbyint", "nearbyint" }, .{ "roundeven", "roundeven" }, .{ "copysign", "copysign" },
        .{ "pow", "pow" },     .{ "fmod", "fmod" },  .{ "exp", "exp" },      .{ "exp2", "exp2" },   .{ "log", "log" },
        .{ "log2", "log2" },   .{ "log10", "log10" }, .{ "sin", "sin" },     .{ "cos", "cos" },     .{ "tan", "tan" },
    };
    for (names) |n| {
        if (!std.mem.eql(u8, n[0], what)) continue;
        const rep: Lower.Rep = .{ .flt = e.ty() };
        var x: [3]Value = undefined;
        for (x[0..v.len], v) |*a, b| a.* = .{ .v = b };
        const reps: [3]Lower.Rep = @splat(rep);
        return (try l.callNamed(if (e.size == 4) try std.fmt.allocPrint(l.arena, "{s}f", .{n[1]}) else n[1], rep, x[0..v.len], reps[0..v.len])).v;
    }
    return null;
}
/// Counting zeros is written with the instructions of an x86.
fn counted(l: *const Lower, what: []const u8) bool {
    return machine.isX86(l.m.arch) or !(std.mem.eql(u8, what, "clzg") or std.mem.eql(u8, what, "ctzg"));
}
fn reduce(l: *Lower, node: Node.Index, args: []const Node.Index, what: []const u8) Error!?Value {
    const from = args[0].qt(l.tree);
    const c = l.vectorOf(from) orelse return null;
    const e = laneOf(c.rep, c.size) orelse return l.no(node, "this builtin with this type");
    const x = (try l.expr(args[0])).at;
    const size = from.sizeof(l.comp);
    var m = make(l);
    if (on(l) and e.kind == .int and size >= 16) if (stepOf(l, size)) |n| {
        // Whole registers first, then what is in one.
        var v = try l.load(x86.whole(n).?, x, false);
        var off: u32 = n;
        const ok = while (off < size) : (off += n) {
            v = try m.elementwise(what, &.{ v, try l.load(x86.whole(n).?, Lower.at(x, off), false) }, e, n) orelse break false;
        } else true;
        if (ok) if (try m.reduce(what, v, e, n)) |r| return .{ .v = r };
    };
    var r = try l.load(e.ty(), x, false);
    for (1..c.len) |i| {
        r = try one(l, &m, what, &.{ r, try l.load(e.ty(), Lower.at(x, @as(i64, @intCast(i)) * c.size), false) }, e) orelse return l.no(node, "this builtin with this type");
    }
    return .{ .v = r };
}
