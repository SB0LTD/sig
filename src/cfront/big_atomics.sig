//! Atomic objects no instruction does in one step: 16 bytes, records of 3 or 24. As with GCC and
//! Clang the functions of libatomic do them, which compiler_rt has too: they take a lock where
//! nothing better is there, so every access goes through them, whoever compiled it.

const std = @import("std");
const aro = @import("aro");
const ir = @import("sig_opt").ir;
const V = ir.V;
const Node = aro.Tree.Node;
const QualType = aro.QualType;
const Lower = @import("Lower.sig");
const Error = Lower.Error;
const Value = Lower.Value;
const Ref = Lower.Ref;

const eql = std.mem.eql;

/// Whether an object of this type is one of them.
pub fn needed(l: *const Lower, qt: QualType) bool {
    return switch (qt.sizeofOrNull(l.comp) orelse 0) {
        0, 1, 2, 4, 8 => false,
        else => true,
    };
}

/// `size`, the addresses, and once more the strictest order: compiler_rt knows no other either.
fn call(l: *Lower, name: []const u8, qt: QualType, places: []const Ref, orders: u32, answers: bool) Error!Value {
    var xs: [6]Value = undefined;
    var reps: [6]Lower.Rep = undefined;
    xs[0] = .{ .v = try l.con(l.ptr, @intCast(qt.sizeof(l.comp))) };
    reps[0] = l.ptrRep();
    var n: usize = 1;
    for (places) |r| {
        xs[n] = .{ .v = try l.addr(r) };
        reps[n] = l.ptrRep();
        n += 1;
    }
    for (0..orders) |_| {
        xs[n] = .{ .v = try l.con(l.intRep().int.ty, 5) };
        reps[n] = l.intRep();
        n += 1;
    }
    return l.callNamed(name, if (answers) l.intRep() else .none, xs[0..n], reps[0..n]);
}

fn plain(l: *const Lower, qt: QualType) QualType {
    return l.bare(qt).unqualified();
}
/// A place of its own for a value of the type, all of whose bytes are known.
fn room(l: *Lower, qt: QualType) Error!Ref {
    return l.temp(qt.sizeof(l.comp), @max(8, @min(16, qt.alignof(l.comp))));
}

pub fn loadTo(l: *Lower, qt: QualType, from: Ref, to: Ref) Error!void {
    _ = try call(l, "__atomic_load", qt, &.{ from, to }, 1, false);
}
pub fn storeFrom(l: *Lower, qt: QualType, to: Ref, from: Ref) Error!void {
    _ = try call(l, "__atomic_store", qt, &.{ to, from }, 1, false);
}
pub fn load(l: *Lower, qt: QualType, from: Ref) Error!Value {
    const t = try room(l, qt);
    try loadTo(l, qt, from, t);
    return l.read(plain(l, qt), t);
}
/// The value in memory with nothing left to chance between its parts: a comparison sees that too.
fn boxed(l: *Lower, qt: QualType, v: Value) Error!Ref {
    if (v == .at and l.repOf(qt) == .mem) return v.at;
    const t = try room(l, qt);
    try l.clear(t, qt.sizeof(l.comp));
    if (l.repOf(qt) == .x87) try l.copy(t, v.at, 10) else try l.write(plain(l, qt), t, v);
    return t;
}
pub fn store(l: *Lower, qt: QualType, to: Ref, v: Value) Error!void {
    try storeFrom(l, qt, to, try boxed(l, qt, v));
}
/// 0 or 1 in 8 bits; `expected` has what was found if it is 0.
fn exchangeIf(l: *Lower, qt: QualType, p: Ref, expected: Ref, new: Ref) Error!V {
    const r = try call(l, "__atomic_compare_exchange", qt, &.{ p, expected, new }, 2, true);
    return l.cmpc(.ne, l.intRep().int.ty, r.v, 0);
}

/// `Lower.atomicUpdate` for these.
pub fn update(l: *Lower, x: Lower.LVal, ctx: anytype) Error!Lower.Updated {
    const p: Ref = .{ .p = try l.addr(x.ref) };
    const old = try room(l, x.qt);
    const new = try room(l, x.qt);
    try loadTo(l, x.qt, p, old);
    const head = try l.newBlock();
    const end = try l.newBlock();
    try l.enter(head);
    const before = l.assign_to;
    l.assign_to = .{ .ref = old, .qt = plain(l, x.qt) };
    const made = try boxed(l, x.qt, try ctx.make(l));
    l.assign_to = before;
    try l.copy(new, made, x.qt.sizeof(l.comp));
    try l.branch(try exchangeIf(l, x.qt, p, old, new), end, head, 2);
    l.cur = end;
    return .{ .old = try l.read(plain(l, x.qt), old), .new = try l.read(plain(l, x.qt), new) };
}

const Op = enum { add, sub, @"and", @"or", xor, nand, max, min };

fn combine(l: *Lower, op: Op, rep: Lower.Rep, a: Value, b: Value) Error!Value {
    switch (op) {
        .add => return l.arith(.add_expr, rep, a, b),
        .sub => return l.arith(.sub_expr, rep, a, b),
        .@"and" => return l.arith(.bit_and_expr, rep, a, b),
        .@"or" => return l.arith(.bit_or_expr, rep, a, b),
        .xor => return l.arith(.bit_xor_expr, rep, a, b),
        .nand => {
            const r = try l.arith(.bit_and_expr, rep, a, b);
            return .{ .pair = .{ try l.un(.not, .i64, r.pair[0]), try l.un(.not, .i64, r.pair[1]) } };
        },
        .max, .min => {
            const c = try l.compare(if (op == .max) .greater_than_expr else .less_than_expr, rep, a, b);
            return .{ .pair = .{ try l.sel(.i64, c, a.pair[0], b.pair[0]), try l.sel(.i64, c, a.pair[1], b.pair[1]) } };
        },
    }
}

/// `__atomic_*`, `__c11_atomic_*` and `__sync_*` on `obj`; `base` is the name behind that.
pub fn builtin(l: *Lower, node: Node.Index, name: []const u8, base: []const u8, sync: bool, x: Node.BuiltinCall, obj: QualType) Error!Value {
    const args = x.args;
    const p: Ref = .{ .p = (try l.expr(args[0])).v };
    const c11 = std.mem.startsWith(u8, name, "__c11_");
    // Those without `_n` get the addresses of their values, except in C11's own ones.
    const by_value = sync or c11 or std.mem.endsWith(u8, base, "_n");
    const Side = struct {
        fn get(b: *Lower, n: Node.Index, qt: QualType, value: bool) Error!Ref {
            const v = try b.expr(n);
            if (!value) return .{ .p = v.v };
            const from = b.repOf(n.qt(b.tree));
            const to = b.repOf(qt);
            return boxed(b, qt, if (from == .mem and to == .mem) v else try b.convert(v, from, to));
        }
    };
    if (eql(u8, base, "init") and args.len > 1) {
        const v = try Side.get(l, args[1], obj, true);
        try l.copy(p, v, obj.sizeof(l.comp));
        return .none;
    }
    if (eql(u8, base, "load_n") or (c11 and eql(u8, base, "load"))) return load(l, obj, p);
    if (eql(u8, base, "lock_release")) {
        const t = try room(l, obj);
        try l.clear(t, obj.sizeof(l.comp));
        try storeFrom(l, obj, p, t);
        return .none;
    }
    if (args.len < 2) return l.no(node, name);
    if (eql(u8, base, "load")) {
        try loadTo(l, obj, p, .{ .p = (try l.expr(args[1])).v });
        return .none;
    }
    if (eql(u8, base, "store_n") or eql(u8, base, "store")) {
        try storeFrom(l, obj, p, try Side.get(l, args[1], obj, by_value));
        return .none;
    }
    if (eql(u8, base, "exchange") and !c11) {
        if (args.len < 3) return l.no(node, name);
        const from: Ref = .{ .p = (try l.expr(args[1])).v };
        const to: Ref = .{ .p = (try l.expr(args[2])).v };
        _ = try call(l, "__atomic_exchange", obj, &.{ p, from, to }, 1, false);
        return .none;
    }
    if (eql(u8, base, "exchange") or eql(u8, base, "exchange_n") or eql(u8, base, "lock_test_and_set") or eql(u8, base, "swap")) {
        const from = try Side.get(l, args[1], obj, true);
        const to = try room(l, obj);
        _ = try call(l, "__atomic_exchange", obj, &.{ p, from, to }, 1, false);
        return l.read(obj, to);
    }
    if (std.mem.startsWith(u8, base, "compare_exchange") and args.len >= 3) {
        const expected: Ref = .{ .p = (try l.expr(args[1])).v };
        const ok = try exchangeIf(l, obj, p, expected, try Side.get(l, args[2], obj, by_value));
        return l.convert(.{ .v = ok }, .{ .int = .{ .ty = .i8, .bits = 8, .signed = false } }, l.repOf(x.qt));
    }
    if ((eql(u8, base, "bool_compare_and_swap") or eql(u8, base, "val_compare_and_swap")) and args.len >= 3) {
        const want = try Side.get(l, args[1], obj, true);
        // It is written to, and may be a variable.
        const expected = try room(l, obj);
        try l.copy(expected, want, obj.sizeof(l.comp));
        const ok = try exchangeIf(l, obj, p, expected, try Side.get(l, args[2], obj, true));
        // What was found is what was expected if it was exchanged.
        if (base[0] == 'v') return l.read(obj, expected);
        return l.convert(.{ .v = ok }, .{ .int = .{ .ty = .i8, .bits = 8, .signed = false } }, l.repOf(x.qt));
    }

    const rep = l.repOf(obj);
    if (rep != .wide) return l.no(node, "atomic arithmetic on this type");
    const cut = std.mem.cutPrefix;
    const end = std.mem.cutSuffix;
    const first = cut(u8, base, "fetch_and_") orelse cut(u8, base, "fetch_");
    const what = first orelse end(u8, base, "_and_fetch") orelse end(u8, base, "_fetch") orelse return l.no(node, name);
    // `umax` asks for a comparison without signs whatever the type says.
    const bare = if (what.len == 4 and what[0] == 'u') what[1..] else what;
    const op = std.meta.stringToEnum(Op, bare) orelse return l.no(node, name);
    var as = rep;
    if (bare.len != what.len) as.wide.signed = false;
    const v = try Side.get(l, args[1], obj, true);
    const Make = struct {
        op: Op,
        rep: Lower.Rep,
        qt: QualType,
        v: Ref,
        pub fn make(c: @This(), b: *Lower) Error!Value {
            const old = try b.read(c.qt, b.assign_to.?.ref);
            return combine(b, c.op, c.rep, old, try b.read(c.qt, c.v));
        }
    };
    const r = try update(l, .{ .ref = p, .qt = obj }, Make{ .op = op, .rep = as, .qt = obj, .v = v });
    return if (first != null) r.old else r.new;
}
