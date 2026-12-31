//! More of `__builtin_*`: those of whole vectors, of the processor's state, and the rarer ones.

const std = @import("std");
const aro = @import("aro");
const opt = @import("sig_opt");
const ir = opt.ir;
const V = ir.V;
const Ty = ir.Ty;
const Loc = ir.Loc;
const Node = aro.Tree.Node;
const QualType = aro.QualType;
const Lower = @import("Lower.sig");
const Module = @import("Module.sig");
const machine = @import("machine.sig");
const builtins = @import("builtins.sig");
const half16 = @import("half.sig");
const Error = Lower.Error;
const Value = Lower.Value;
const Rep = Lower.Rep;
const Int = Lower.Int;

const eql = std.mem.eql;
const cutPrefix = std.mem.cutPrefix;

const byte: Rep = .{ .int = .{ .ty = .i8, .bits = 8, .signed = false } };

fn is(name: []const u8, comptime list: []const []const u8) bool {
    inline for (list) |x| if (eql(u8, name, x)) return true;
    return false;
}
fn number(l: *Lower, qt: QualType, x: i64) Error!Value {
    return l.convert(.{ .v = try l.con(.i64, x) }, .{ .int = .{ .ty = .i64, .bits = 64, .signed = true } }, l.repOf(qt));
}
/// Without casts and parentheses.
fn object(l: *const Lower, node0: Node.Index) Node.Index {
    var node = node0;
    while (true) switch (node.get(l.tree)) {
        .paren_expr => |x| node = x.operand,
        .cast => |x| node = x.operand,
        else => return node,
    };
}

/// `name` is what follows `__builtin_`; null: not one of these.
pub fn own(l: *Lower, node: Node.Index, x: Node.BuiltinCall, name: []const u8) Error!?Value {
    const args = x.args;
    const qt = x.qt;
    if (cutPrefix(u8, name, "elementwise_")) |op| return try elementwise(l, node, x, op);
    if (cutPrefix(u8, name, "reduce_")) |op| return try reduce(l, node, args[0], op);
    if (eql(u8, name, "addressof")) return .{ .v = try l.addr((try l.lval(object(l, args[0]))).ref) };
    if (eql(u8, name, "nondeterministic_value")) {
        const t = try l.tempFor(qt);
        try l.clear(t, qt.sizeof(l.comp));
        return try l.read(qt.unqualified(), t);
    }
    if (eql(u8, name, "allow_runtime_check") or eql(u8, name, "allow_sanitize_check")) return try number(l, qt, 1);
    if (cutPrefix(u8, name, "bitreverse")) |_| {
        const v = (try l.expr(args[0])).v;
        return .{ .v = try reversed(l, l.f.typeOf(v), v) };
    }
    if (is(name, &.{ "bswapg", "bswap128" })) switch (l.repOf(qt)) {
        .int => |i| {
            if (i.bits % 16 != 0 and i.bits != 8) return l.no(node, "a number of this many bits here");
            return .{ .v = try swapped(l, i, (try l.expr(args[0])).v) };
        },
        .wide => |i| {
            if (i.bits != 128) return l.no(node, "a number of this many bits here");
            const p = (try l.expr(args[0])).pair;
            return .{ .pair = .{ try l.un(.bswap, .i64, p[1]), try l.un(.bswap, .i64, p[0]) } };
        },
        else => return l.no(node, "this type here"),
    };
    // Those with a type of their own, for 65 to 128 bits; the others are in builtins.sig.
    if (is(name, &.{ "clzg", "ctzg", "popcountg" }) and l.repOf(args[0].qt(l.tree)) == .wide) return try wideBits(l, x, name);
    if (eql(u8, name, "nontemporal_load")) return try l.read(qt.unqualified(), .{ .p = (try l.expr(args[0])).v });
    if (eql(u8, name, "nontemporal_store")) {
        const to = args[1].qt(l.tree).get(l.comp, .pointer) orelse return l.no(node, "this type here");
        const from = l.repOf(args[0].qt(l.tree));
        const rep = l.repOf(to.child);
        const v = try l.expr(args[0]);
        try l.write(to.child, .{ .p = (try l.expr(args[1])).v }, if (rep == .mem and from == .mem) v else try l.convert(v, from, rep));
        return .none;
    }
    if (is(name, &.{ "powi", "powif", "powil" })) {
        const rep = l.repOf(qt);
        const to: []const u8 = switch (rep) {
            .flt => |t| if (t == .f32) "__powisf2" else "__powidf2",
            .x87 => "__powixf2",
            .quad => "__powitf2",
            else => return l.no(node, "this builtin with this type"),
        };
        const a = try l.expr(args[0]);
        return try l.callNamed(to, rep, &.{ a, try l.expr(args[1]) }, &.{ rep, l.intRep() });
    }
    if (eql(u8, name, "char_memchr")) {
        const p = l.ptrRep();
        const a = try l.expr(args[0]);
        const b = try l.expr(args[1]);
        return try l.callNamed("memchr", p, &.{ a, b, try l.expr(args[2]) }, &.{ p, l.intRep(), p });
    }
    if (l.repOf(qt) == .half) if (std.mem.cutSuffix(u8, name, "f16")) |base| {
        // `float` is exact enough for the result of one function, but for a product and a sum.
        if (is(base, &.{ "fma", "fabs", "copysign" }) or args.len == 0 or args.len > 2) return null;
        var xs: [2]Value = undefined;
        const kind = l.repOf(qt).half;
        for (args, xs[0..args.len]) |a, *v| {
            if (l.repOf(a.qt(l.tree)) != .half) return null;
            v.* = try l.expr(a);
        }
        return try half16.through(l, kind, try l.m.fmtText("{s}f", .{base}), xs[0..args.len]);
    };

    if (is(name, &.{ "isfpclass", "issignaling" })) return try classOf(l, node, x);

    // The state of the processor.
    if (eql(u8, name, "flt_rounds")) return try rounding(l, qt);
    if (eql(u8, name, "readcyclecounter")) return try cycles(l, node);
    if (eql(u8, name, "thread_pointer")) return try threadPointer(l, node);
    if (eql(u8, name, "stack_address")) return .{ .v = try l.stackPointer() };
    if (eql(u8, name, "setjmp")) return try setJump(l, node, args[0]);
    if (eql(u8, name, "longjmp")) return try longJump(l, node, args[0]);
    if (is(name, &.{ "cpu_init", "cpu_supports", "cpu_is" })) return try cpu(l, node, x, name);
    return null;
}

/// Whether a float is of one of the kinds the bits of the second argument stand for.
fn classOf(l: *Lower, node: Node.Index, x: Node.BuiltinCall) Error!Value {
    const mask = if (x.args.len > 1) l.intConst(x.args[1]) orelse return l.no(node, "a kind of numbers that is not constant") else 1;
    const rep = l.repOf(x.args[0].qt(l.tree));
    const v = (try l.expr(x.args[0])).v;
    // The bits of the infinite one, of the smallest with an exponent, and the highest digit.
    const form: struct { t: Ty, inf: i64, least: i64 } = switch (rep) {
        .half => |k| if (k == .ieee) .{ .t = .i16, .inf = 0x7c00, .least = 0x0400 } else .{ .t = .i16, .inf = 0x7f80, .least = 0x0080 },
        .flt => |f| if (f == .f32) .{ .t = .i32, .inf = 0x7f80_0000, .least = 0x0080_0000 } else .{ .t = .i64, .inf = 0x7ff0_0000_0000_0000, .least = 0x0010_0000_0000_0000 },
        else => return l.no(node, "this builtin with this type"),
    };
    const t = form.t;
    const inf = form.inf;
    const least = form.least;
    const b = if (rep == .half) v else try l.conv(.bitcast, t, rep.flt, v);
    // A number of 64 bits is no operand of an instruction.
    const a = try l.bin(.@"and", t, b, try l.con(t, @as(i64, std.math.maxInt(i64)) >> @intCast(64 - t.bits())));
    const minus = try l.cmpc(.slt, t, b, 0);
    const plus = try l.binc(.xor, .i8, minus, 1);
    var r = try l.con(.i8, 0);
    for (0..10) |k| {
        if ((mask >> @intCast(k)) & 1 == 0) continue;
        // Signaling, quiet, then infinite, normal, small and 0 with a sign, and backwards without.
        const what: usize = if (k < 2) k else if (k < 6) k else 11 - k;
        const c = switch (what) {
            0, 1 => blk: {
                const nan = try l.cmpc(.ugt, t, a, inf);
                // MIPS of old means the other one by it.
                const set = (what == 1) != l.m.oldNan();
                break :blk try l.bin(.@"and", .i8, nan, try l.cmpc(if (set) .ne else .eq, t, try l.binc(.@"and", t, a, least >> 1), 0));
            },
            2 => try l.cmpc(.eq, t, a, inf),
            3 => try l.bin(.@"and", .i8, try l.cmpc(.uge, t, a, least), try l.cmpc(.ult, t, a, inf)),
            4 => try l.bin(.@"and", .i8, try l.cmpc(.ne, t, a, 0), try l.cmpc(.ult, t, a, least)),
            else => try l.cmpc(.eq, t, a, 0),
        };
        r = try l.bin(.@"or", .i8, r, if (k < 2) c else try l.bin(.@"and", .i8, c, if (k < 6) minus else plus));
    }
    return l.convert(.{ .v = r }, byte, l.repOf(x.qt));
}

fn swapped(l: *Lower, i: Int, v: V) Error!V {
    const t = i.ty;
    if (i.bits == 8) return v;
    if (i.bits == 16) return l.bin(.@"or", .i16, try l.binc(.shl, .i16, v, 8), try l.binc(.shr, .i16, v, 8));
    const r = try l.un(.bswap, t, v);
    // An odd one is at the top now.
    const spare = t.bits() - i.bits;
    return if (spare == 0) r else l.binc(if (i.signed) .sar else .shr, t, r, spare);
}

/// The lowest bit first.
fn reversed(l: *Lower, t: Ty, v0: V) Error!V {
    var v = v0;
    for ([_]i64{ 0x5555_5555_5555_5555, 0x3333_3333_3333_3333, 0x0f0f_0f0f_0f0f_0f0f }, 0..) |mask, k| {
        const n = @as(i64, 1) << @intCast(k);
        const m = try l.con(t, mask);
        const up = try l.binc(.shl, t, try l.bin(.@"and", t, v, m), n);
        v = try l.bin(.@"or", t, up, try l.bin(.@"and", t, try l.binc(.shr, t, v, n), m));
    }
    return swapped(l, .{ .ty = t, .bits = @intCast(t.bits()), .signed = false }, v);
}

fn wideBits(l: *Lower, x: Node.BuiltinCall, name: []const u8) Error!Value {
    const i = l.repOf(x.args[0].qt(l.tree)).wide;
    const p = (try l.expr(x.args[0])).pair;
    const t: Ty = .i64;
    // Above an odd number there may be copies of its sign.
    const spare: i64 = 128 - @as(i64, i.bits);
    const hi = if (spare == 0 or !i.signed) p[1] else try l.binc(.shr, t, try l.binc(.shl, t, p[1], spare), spare);
    const lo = p[0];
    const r = if (name[0] == 'p')
        try l.bin(.add, t, try builtins.ones(l, t, lo), try builtins.ones(l, t, hi))
    else if (name[1] == 't')
        try l.sel(t, try l.cmpc(.ne, t, lo, 0), try l.un(.ctz, t, lo), try l.binc(.add, t, try l.un(.ctz, t, hi), 64))
    else
        try l.binc(.sub, t, try l.sel(t, try l.cmpc(.ne, t, hi, 0), try builtins.leading(l, t, hi), try l.binc(.add, t, try builtins.leading(l, t, lo), 64)), spare);
    const wide: Rep = .{ .int = .{ .ty = t, .bits = 64, .signed = true } };
    var v = r;
    if (x.args.len > 1) {
        const zero = try l.toInt(try l.expr(x.args[1]), l.repOf(x.args[1].qt(l.tree)), wide.int);
        v = try l.sel(t, try l.cmpc(.eq, t, try l.bin(.@"or", t, lo, hi), 0), zero, r);
    }
    return l.convert(.{ .v = v }, wide, l.repOf(x.qt));
}

// Vectors, one lane after the other.

fn elementwise(l: *Lower, node: Node.Index, x: Node.BuiltinCall, op: []const u8) Error!Value {
    if (x.args.len == 0 or x.args.len > 3) return l.no(node, "this builtin");
    var xs: [3]Value = undefined;
    for (x.args, xs[0..x.args.len]) |a, *v| v.* = try l.expr(a);
    const args = xs[0..x.args.len];
    const qt = x.args[0].qt(l.tree);
    const c = l.vectorOf(qt) orelse return lane(l, node, op, qt, l.repOf(qt), args);
    if (c.bits) return l.no(node, "this builtin with vectors of bool");
    const t = try l.temp(x.qt.sizeof(l.comp), 16);
    for (0..c.len) |i| {
        const off = @as(i64, @intCast(i)) * c.size;
        var one: [3]Value = undefined;
        for (args, one[0..args.len]) |v, *to| to.* = try l.readRep(c.rep, Lower.at(v.at, off), false);
        try l.write(c.elem.unqualified(), Lower.at(t, off), try lane(l, node, op, c.elem, c.rep, one[0..args.len]));
    }
    return .{ .at = t };
}

fn lane(l: *Lower, node: Node.Index, op: []const u8, qt: QualType, rep: Rep, xs: []const Value) Error!Value {
    if (is(op, &.{ "max", "min" })) return extreme(l, node, qt, rep, xs[0], xs[1], op[1] == 'a');
    if (rep == .int) return intLane(l, node, op, rep.int, xs);
    if (eql(u8, op, "abs")) return function(l, node, qt, rep, "fabs", xs);
    if (eql(u8, op, "canonicalize")) return l.arith(.mul_expr, rep, xs[0], try l.convert(.{ .v = try l.con(.i32, 1) }, .{ .int = .{ .ty = .i32, .bits = 32, .signed = true } }, rep));
    if (eql(u8, op, "maxnum")) return function(l, node, qt, rep, "fmax", xs);
    if (eql(u8, op, "minnum")) return function(l, node, qt, rep, "fmin", xs);
    if (is(op, &.{ "acos", "asin", "atan", "atan2", "ceil", "copysign", "cos", "cosh", "exp", "exp10", "exp2", "floor", "fma", "fmod", "log", "log10", "log2", "nearbyint", "pow", "rint", "round", "roundeven", "sin", "sinh", "sqrt", "tan", "tanh", "trunc" })) return function(l, node, qt, rep, op, xs);
    return l.no(node, "this builtin with this type");
}
/// One of <math.h>.
fn function(l: *Lower, node: Node.Index, qt: QualType, rep: Rep, name: []const u8, xs: []const Value) Error!Value {
    const suffix: []const u8 = switch (rep) {
        .flt => |t| if (t == .f32) "f" else "",
        .x87 => "l",
        .quad => if (qt.base(l.comp).type.float == .long_double) "l" else "f128",
        .half => |k| {
            if (xs.len > 2) return l.no(node, "this builtin with 16-bit floats");
            return half16.through(l, k, try l.m.fmtText("{s}f", .{name}), xs);
        },
        else => return l.no(node, "this builtin with this type"),
    };
    const reps: [3]Rep = @splat(rep);
    return l.callNamed(try l.m.fmtText("{s}{s}", .{ name, suffix }), rep, xs, reps[0..xs.len]);
}
/// The larger or the smaller one; of floats the other one if one is no number.
fn extreme(l: *Lower, node: Node.Index, qt: QualType, rep: Rep, a: Value, b: Value, max: bool) Error!Value {
    switch (rep) {
        .int => |i| {
            const c = try l.compare(if (max) .greater_than_expr else .less_than_expr, rep, a, b);
            return .{ .v = try l.sel(i.ty, c, a.v, b.v) };
        },
        .wide => {
            const c = try l.compare(if (max) .greater_than_expr else .less_than_expr, rep, a, b);
            return .{ .pair = .{ try l.sel(.i64, c, a.pair[0], b.pair[0]), try l.sel(.i64, c, a.pair[1], b.pair[1]) } };
        },
        else => return function(l, node, qt, rep, if (max) "fmax" else "fmin", &.{ a, b }),
    }
}

fn intLane(l: *Lower, node: Node.Index, op: []const u8, i: Int, xs: []const Value) Error!Value {
    const t = i.ty;
    const a = xs[0].v;
    if (i.bits != t.bits()) return l.no(node, "this builtin with a number of this many bits");
    const bits: i64 = t.bits();
    const last = bits - 1;
    if (eql(u8, op, "abs")) return .{ .v = try l.sel(t, try l.cmpc(.slt, t, a, 0), try l.un(.neg, t, a), a) };
    if (eql(u8, op, "bitreverse")) return .{ .v = try reversed(l, t, a) };
    if (is(op, &.{ "popcount", "clzg", "ctzg" })) {
        const w: Ty = if (t == .i64) .i64 else .i32;
        const v = if (t.size() < 4) try l.conv(.zext, .i32, t, a) else a;
        const r = switch (op[0]) {
            'p' => try builtins.ones(l, w, v),
            else => if (op[1] == 't') try l.un(.ctz, w, v) else try l.binc(.sub, w, try builtins.leading(l, w, v), w.bits() - bits),
        };
        const cut = if (w == t) r else try l.conv(.trunc, t, w, r);
        if (xs.len < 2) return .{ .v = cut };
        return .{ .v = try l.sel(t, try l.cmpc(.eq, t, a, 0), xs[1].v, cut) };
    }
    if (is(op, &.{ "add_sat", "sub_sat" })) {
        const add = op[0] == 'a';
        const b = xs[1].v;
        const r = try l.bin(if (add) .add else .sub, t, a, b);
        if (!i.signed) {
            const over = if (add) try l.cmp(.ult, t, r, a) else try l.cmp(.ult, t, a, b);
            return .{ .v = try l.sel(t, over, try l.con(t, if (add) -1 else 0), r) };
        }
        // The side the first one is on: the largest number with the bits turned over if it is negative.
        const most = try l.con(t, @as(i64, std.math.maxInt(i64)) >> @intCast(64 - bits));
        const edge = try l.bin(.xor, t, most, try l.binc(.sar, t, a, last));
        return .{ .v = try l.sel(t, try l.overflows(if (add) .add_expr else .sub_expr, i, a, b, r), edge, r) };
    }
    if (is(op, &.{ "fshl", "fshr" })) {
        const left = op[3] == 'l';
        const n = try l.binc(.@"and", t, xs[2].v, last);
        // By one less than the rest, and that one before: a count of 0 leaves nothing of the other.
        const rest = try l.binc(.xor, t, n, last);
        const b = xs[1].v;
        const up = if (left) try l.bin(.shl, t, a, n) else try l.bin(.shl, t, try l.binc(.shl, t, a, 1), rest);
        const down = if (left) try l.bin(.shr, t, try l.binc(.shr, t, b, 1), rest) else try l.bin(.shr, t, b, n);
        return .{ .v = try l.bin(.@"or", t, up, down) };
    }
    return l.no(node, "this builtin with this type");
}

fn reduce(l: *Lower, node: Node.Index, arg: Node.Index, op: []const u8) Error!Value {
    const c = l.vectorOf(arg.qt(l.tree)) orelse return l.no(node, "this builtin with this type");
    if (c.bits) return l.no(node, "this builtin with vectors of bool");
    const from = (try l.expr(arg)).at;
    const tag: std.meta.Tag(Node) = if (eql(u8, op, "add"))
        .add_expr
    else if (eql(u8, op, "mul"))
        .mul_expr
    else if (eql(u8, op, "and"))
        .bit_and_expr
    else if (eql(u8, op, "or"))
        .bit_or_expr
    else if (eql(u8, op, "xor"))
        .bit_xor_expr
    else if (is(op, &.{ "max", "min" }))
        .cond_expr
    else
        return l.no(node, "this builtin");
    // Their sums wrap: no check for a result that does not fit.
    const rep: Rep = switch (c.rep) {
        .int => |i| .{ .int = .{ .ty = i.ty, .bits = i.bits, .signed = if (tag == .cond_expr) i.signed else false } },
        else => |r| r,
    };
    var r = try l.readRep(c.rep, from, false);
    for (1..c.len) |i| {
        const v = try l.readRep(c.rep, Lower.at(from, @as(i64, @intCast(i)) * c.size), false);
        r = if (tag == .cond_expr) try extreme(l, node, c.elem, rep, r, v, op[1] == 'a') else try l.arith(tag, rep, r, v);
    }
    return if (r == .at) try private(l, c.elem, r) else r;
}
fn private(l: *Lower, qt: QualType, v: Value) Error!Value {
    const t = try l.tempFor(qt);
    try l.copy(t, v.at, qt.sizeof(l.comp));
    return .{ .at = t };
}

// The processor.

/// Instructions, and the register they leave their result in.
const Reads = struct { []const u8, u32 };

fn register(l: *Lower, text: []const u8, ty: Ty, n: u32) Error!V {
    return (try l.blob(text, &.{}, .{ .ret = .{ .{ .ty = ty, .loc = Loc.gp(n) }, .{} } }))[0];
}

/// `FLT_ROUNDS`: 0 to zero, 1 to the nearest, 2 up, 3 down.
fn rounding(l: *Lower, qt: QualType) Error!Value {
    const t: Ty = .i32;
    // For each number the processor has, two bits of the answer.
    const how: struct { V, i64 } = switch (l.m.arch) {
        .x86_64, .x86 => blk: {
            const place = try l.temp(8, 8);
            _ = try l.blob(if (l.m.arch == .x86_64) "\tfnstcw (%rax)\n" else "\tfnstcw (%eax)\n", &.{.{ try l.addr(place), Loc.gp(0) }}, .{});
            const w = try l.conv(.zext, t, .i16, try l.load(.i16, place, false));
            break :blk .{ try l.binc(.@"and", t, try l.binc(.shr, t, w, 10), 3), 0b00_10_11_01 };
        },
        .aarch64 => .{ try l.binc(.@"and", t, try l.binc(.shr, t, try l.conv(.trunc, t, .i64, try register(l, "\tmrs x0, fpcr\n", .i64, 0)), 22), 3), 0b00_11_10_01 },
        .riscv64, .riscv32 => blk: {
            if (!l.m.riscv.f) return number(l, qt, 1);
            break :blk .{ try l.binc(.@"and", t, try register(l, "\tfrrm a0\n", t, 10), 3), 0b10_11_00_01 };
        },
        .arm, .thumb => blk: {
            if (l.m.arm.fpu == .none) return number(l, qt, 1);
            break :blk .{ try l.binc(.@"and", t, try l.binc(.shr, t, try register(l, "\tvmrs r0, fpscr\n", t, 0), 22), 3), 0b00_11_10_01 };
        },
        // As with Clang: what a program begins with.
        else => return number(l, qt, 1),
    };
    const r = try l.binc(.@"and", t, try l.bin(.shr, t, try l.con(t, how[1]), try l.binc(.shl, t, how[0], 1)), 3);
    return l.convert(.{ .v = r }, .{ .int = .{ .ty = t, .bits = 32, .signed = true } }, l.repOf(qt));
}

fn cycles(l: *Lower, node: Node.Index) Error!Value {
    const how: Reads = switch (l.m.arch) {
        .x86_64 => {
            const r = try l.blob("\trdtsc\n\tshlq $32, %rdx\n\torq %rdx, %rax\n", &.{}, .{ .gp = 1 << 2, .ret = .{ .{ .ty = .i64, .loc = Loc.gp(0) }, .{} } });
            return .{ .v = r[0] };
        },
        .x86 => {
            const r = try l.blob("\trdtsc\n", &.{}, .{ .ret = .{ .{ .ty = .i32, .loc = Loc.gp(0) }, .{ .ty = .i32, .loc = Loc.gp(2) } } });
            const hi = try l.binc(.shl, .i64, try l.conv(.zext, .i64, .i32, r[1]), 32);
            return .{ .v = try l.bin(.@"or", .i64, hi, try l.conv(.zext, .i64, .i32, r[0])) };
        },
        .aarch64 => .{ "\tmrs x0, pmccntr_el0\n", 0 },
        .riscv64 => .{ "\trdcycle a0\n", 10 },
        .powerpc64, .powerpc64le => .{ "\tmftb 3\n", 3 },
        else => return l.no(node, "the counter of cycles on this processor"),
    };
    return .{ .v = try register(l, how[0], .i64, how[1]) };
}

fn threadPointer(l: *Lower, node: Node.Index) Error!Value {
    if (l.m.format != .elf) return l.no(node, "the thread pointer of this system");
    const how: Reads = switch (l.m.arch) {
        .x86_64 => .{ "\tmovq %fs:0, %rax\n", 0 },
        .x86 => .{ "\tmovl %gs:0, %eax\n", 0 },
        .aarch64 => .{ "\tmrs x0, tpidr_el0\n", 0 },
        .arm, .thumb => if (l.m.arm.thread_register) .{ "\tmrc p15, 0, r0, c13, c0, 3\n", 0 } else return .{ .v = (try l.callNamed("__aeabi_read_tp", l.ptrRep(), &.{}, &.{})).v },
        .riscv64, .riscv32 => .{ "\tmv a0, tp\n", 10 },
        .loongarch64 => .{ "\tmove $a0, $tp\n", 4 },
        .mips, .mipsel, .mips64, .mips64el => .{ "\trdhwr $3, $29\n", 3 },
        .powerpc64, .powerpc64le => .{ "\tmr 3, 13\n", 3 },
        .powerpc => .{ "\tmr 3, 2\n", 3 },
        .s390x => .{ "\tear %r2, %a0\n\tsllg %r2, %r2, 32\n\tear %r2, %a1\n", 2 },
        .sparc64, .sparc => .{ "\tmov %g7, %o0\n", 8 },
        else => return l.no(node, "the thread pointer of this processor"),
    };
    return .{ .v = try register(l, how[0], l.ptr, how[1]) };
}

/// Five words: the frame pointer, where to go on, the stack pointer. No register keeps anything:
/// whoever comes back finds the function's own variables in memory (`callsTwice`), and what it has
/// to give back to its caller in the places it saved them to.
fn setJump(l: *Lower, node: Node.Index, arg: Node.Index) Error!Value {
    const x86_64 = "\tmovq %rbp, (%rax)\n\tleaq 1f(%rip), %rcx\n\tmovq %rcx, 8(%rax)\n\tmovq %rsp, 16(%rax)\n\txorl %eax, %eax\n\tjmp 2f\n1:\tmovl $1, %eax\n2:\n";
    const x86 = "\tmovl %ebp, (%eax)\n\tmovl $1f, 4(%eax)\n\tmovl %esp, 8(%eax)\n\txorl %eax, %eax\n\tjmp 2f\n1:\tmovl $1, %eax\n2:\n";
    const aarch64 = "\tadr x1, 1f\n\tmov x2, sp\n\tstr x29, [x0]\n\tstr x1, [x0, #8]\n\tstr x2, [x0, #16]\n\tmov w0, #0\n\tb 2f\n1:\tmov w0, #1\n2:\n";
    const p = (try l.expr(arg)).v;
    const sse: u32 = if (l.m.o.general_only) 0 else std.math.maxInt(u32);
    const how: struct { []const u8, u32 } = switch (l.m.arch) {
        .x86_64 => .{ x86_64, 0xffff & ~@as(u32, (1 << 4) | (1 << 5)) },
        .x86 => if (l.m.o.pic or l.m.o.pie) return l.no(node, "__builtin_setjmp in code for any address on this processor") else .{ x86, 0xff & ~@as(u32, (1 << 4) | (1 << 5)) },
        .aarch64 => .{ aarch64, 0x5fff_ffff & ~@as(u32, 1 << 18) },
        else => return l.no(node, "__builtin_setjmp on this processor; setjmp of the C library works"),
    };
    const r = try l.blob(how[0], &.{.{ p, Loc.gp(0) }}, .{ .gp = how[1], .sse = switch (l.m.arch) {
        .x86_64 => sse & 0xffff,
        .x86 => sse & 0xff,
        else => sse,
    }, .ret = .{ .{ .ty = .i32, .loc = Loc.gp(0) }, .{} } });
    return .{ .v = r[0] };
}
fn longJump(l: *Lower, node: Node.Index, arg: Node.Index) Error!Value {
    const p = (try l.expr(arg)).v;
    const text: []const u8 = switch (l.m.arch) {
        .x86_64 => "\tmovq 8(%rax), %rcx\n\tmovq (%rax), %rbp\n\tmovq 16(%rax), %rsp\n\tjmp *%rcx\n",
        .x86 => "\tmovl 4(%eax), %ecx\n\tmovl (%eax), %ebp\n\tmovl 8(%eax), %esp\n\tjmp *%ecx\n",
        .aarch64 => "\tldr x1, [x0, #8]\n\tldr x29, [x0]\n\tldr x2, [x0, #16]\n\tmov sp, x2\n\tbr x1\n",
        else => return l.no(node, "__builtin_longjmp on this processor; longjmp of the C library works"),
    };
    _ = try l.blob(text, &.{.{ p, Loc.gp(0) }}, .{ .gp = 0b110, .noreturn_ = true });
    return .none;
}

/// What libgcc and compiler_rt number the features as, from 0.
const cpu_features = [_][]const u8{
    "cmov",            "mmx",        "popcnt",     "sse",             "sse2",       "sse3",         "ssse3",        "sse4.1",
    "sse4.2",          "avx",        "avx2",       "sse4a",           "fma4",       "xop",          "fma",          "avx512f",
    "bmi",             "bmi2",       "aes",        "pclmul",          "avx512vl",   "avx512bw",     "avx512dq",     "avx512cd",
    "avx512er",        "avx512pf",   "avx512vbmi", "avx512ifma",      "avx5124vnniw", "avx5124fmaps", "avx512vpopcntdq", "avx512vbmi2",
    "gfni",            "vpclmulqdq", "avx512vnni", "avx512bitalg",
};
fn cpu(l: *Lower, node: Node.Index, x: Node.BuiltinCall, name: []const u8) Error!Value {
    if (!machine.isX86(l.m.arch)) return l.no(node, "this builtin on this processor");
    if (eql(u8, name, "cpu_init")) {
        _ = try l.callNamed("__cpu_indicator_init", l.intRep(), &.{}, &.{});
        return .none;
    }
    const str = object(l, x.args[0]);
    if (str.get(l.tree) != .string_literal_expr) return l.no(node, "a name that is not a string here");
    const what = try l.m.stringText(str);
    const model: Lower.Ref = .{ .p = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = try l.m.library("__cpu_model") }) };
    if (eql(u8, name, "cpu_is")) {
        const vendor: i64 = if (eql(u8, what, "intel")) 1 else if (eql(u8, what, "amd")) 2 else return l.no(node, "this name of a processor");
        return l.convert(.{ .v = try l.cmpc(.eq, .i32, try l.load(.i32, model, false), vendor) }, byte, l.repOf(x.qt));
    }
    const n = for (cpu_features, 0..) |f, i| {
        if (eql(u8, f, what)) break i;
    } else return l.no(node, "this name of a feature");
    const place: Lower.Ref = if (n < 32) Lower.at(model, 12) else .{ .p = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = try l.m.library("__cpu_features2") }) };
    const bit = try l.binc(.@"and", .i32, try l.binc(.shr, .i32, try l.load(.i32, place, false), @intCast(n % 32)), 1);
    return l.convert(.{ .v = bit }, .{ .int = .{ .ty = .i32, .bits = 32, .signed = true } }, l.repOf(x.qt));
}
