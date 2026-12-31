//! The functions of Microsoft's compiler that no library has: its headers only declare them. Those
//! of MinGW bring their own bodies, which are taken then.

const std = @import("std");
const aro = @import("aro");
const ir = @import("sig_opt").ir;
const V = ir.V;
const Ty = ir.Ty;
const Loc = ir.Loc;
const Node = aro.Tree.Node;
const QualType = aro.QualType;
const Lower = @import("Lower.sig");
const machine = @import("machine.sig");
const builtins = @import("builtins.sig");
const Error = Lower.Error;
const Value = Lower.Value;
const Rep = Lower.Rep;

const eql = std.mem.eql;
const cutPrefix = std.mem.cutPrefix;

const byte: Rep = .{ .int = .{ .ty = .i8, .bits = 8, .signed = false } };

fn is(name: []const u8, comptime list: []const []const u8) bool {
    inline for (list) |x| if (eql(u8, name, x)) return true;
    return false;
}
/// The number the argument is, in the type of a result.
fn as(l: *Lower, node: Node.Index, t: Ty) Error!V {
    return l.toInt(try l.expr(node), l.repOf(node.qt(l.tree)), .{ .ty = t, .bits = @intCast(t.bits()), .signed = true });
}
fn back(l: *Lower, qt: QualType, t: Ty, v: V) Error!Value {
    return l.convert(.{ .v = v }, .{ .int = .{ .ty = t, .bits = @intCast(t.bits()), .signed = false } }, l.repOf(qt));
}

/// Null: not one of these.
pub fn call(l: *Lower, name: []const u8, args: []const Node.Index, qt: QualType) Error!?Value {
    if (name.len < 3 or name[0] != '_') return null;
    if (cutPrefix(u8, name, "_Interlocked")) |rest| return interlocked(l, rest, args, qt);
    if (cutPrefix(u8, name, "__iso_volatile_")) |rest| {
        const digits = cutPrefix(u8, rest, "load") orelse cutPrefix(u8, rest, "store") orelse return null;
        const bits = std.fmt.parseInt(u32, digits, 10) catch return null;
        if (bits != 8 and bits != 16 and bits != 32 and bits != 64) return null;
        const t: Ty = .int(bits / 8);
        const p: Lower.Ref = .{ .p = (try l.expr(args[0])).v };
        if (rest[0] == 'l') return try back(l, qt, t, try l.load(t, p, true));
        try l.store(t, p, try as(l, args[1], t), true);
        return .none;
    }
    if (args.len == 2 and is(name, &.{ "_rotl", "_rotr", "_rotl8", "_rotr8", "_rotl16", "_rotr16", "_rotl64", "_rotr64", "_lrotl", "_lrotr" })) {
        const t: Ty = .int(@intCast(qt.sizeofOrNull(l.comp) orelse return null));
        const v = try as(l, args[0], t);
        const n = try as(l, args[1], t);
        const mask: i64 = t.bits() - 1;
        const a = try l.binc(.@"and", t, n, mask);
        const b = try l.binc(.@"and", t, try l.un(.neg, t, n), mask);
        const left = std.mem.find(u8, name, "rotl") != null;
        const r = try l.bin(.@"or", t, try l.bin(if (left) .shl else .shr, t, v, a), try l.bin(if (left) .shr else .shl, t, v, b));
        return try back(l, qt, t, r);
    }
    if (args.len == 1 and is(name, &.{ "__popcnt", "__popcnt16", "__popcnt64", "__lzcnt", "__lzcnt16", "__lzcnt64" })) {
        const bits: i64 = if (std.mem.endsWith(u8, name, "16")) 16 else if (std.mem.endsWith(u8, name, "64")) 64 else 32;
        const t: Ty = if (bits == 64) .i64 else .i32;
        var v = try as(l, args[0], t);
        if (bits == 16) v = try l.binc(.@"and", t, v, 0xffff);
        if (name[2] == 'p') return try back(l, qt, t, try builtins.ones(l, t, v));
        const zeros = try l.binc(.sub, t, try builtins.leading(l, t, v), t.bits() - bits);
        return try back(l, qt, t, try l.sel(t, try l.cmpc(.eq, t, v, 0), try l.con(t, bits), zeros));
    }
    if (args.len == 2 and is(name, &.{ "_BitScanForward", "_BitScanReverse", "_BitScanForward64", "_BitScanReverse64" })) {
        const t: Ty = if (std.mem.endsWith(u8, name, "64")) .i64 else .i32;
        const p = (try l.expr(args[0])).v;
        const v = try as(l, args[1], t);
        const n = if (name[8] == 'F') try l.un(.ctz, t, v) else try l.binc(.xor, t, try builtins.leading(l, t, v), t.bits() - 1);
        const cut = if (t == .i64) try l.conv(.trunc, .i32, .i64, n) else n;
        const some = try l.cmpc(.ne, t, v, 0);
        // Of 0 the index says nothing; it stays as it was.
        const to: Lower.Ref = .{ .p = p };
        try l.store(.i32, to, try l.sel(.i32, some, cut, try l.load(.i32, to, false)), false);
        return try back(l, qt, .i8, some);
    }
    if (is(name, &.{ "_ReturnAddress", "_AddressOfReturnAddress" })) {
        if (name[1] == 'R') return .{ .v = try l.add(.{ .op = .frame, .ty = l.ptr, .imm = 0 }) };
        if (!machine.isX86(l.m.arch)) return null;
        return .{ .v = try l.binc(.add, l.ptr, try l.add(.{ .op = .frame, .ty = l.ptr, .imm = 1 }), l.word()) };
    }
    if (is(name, &.{ "_ReadWriteBarrier", "_ReadBarrier", "_WriteBarrier" })) {
        _ = try l.add(.{ .op = .fence });
        return .none;
    }
    if (eql(u8, name, "__faststorefence")) {
        _ = try l.add(.{ .op = .fence, .imm = 1 });
        return .none;
    }
    if (eql(u8, name, "__fastfail") and args.len == 1) {
        const v = try as(l, args[0], .i32);
        const x86 = machine.isX86(l.m.arch);
        if (!x86 and l.m.arch != .aarch64) return null;
        _ = try l.blob(if (x86) "\tint $0x29\n" else "\tbrk #0xf003\n", &.{.{ v, Loc.gp(if (x86) 1 else 0) }}, .{ .noreturn_ = true });
        return .none;
    }
    if (eql(u8, name, "__assume")) return .none;
    // Its arguments are not evaluated.
    if (eql(u8, name, "__noop")) return try back(l, qt, .i32, try l.con(.i32, 0));
    if (is(name, &.{ "__umulh", "__mulh" }) and args.len == 2) {
        const a = try as(l, args[0], .i64);
        return try back(l, qt, .i64, try l.bin(if (name[2] == 'u') .mulhu else .mulhs, .i64, a, try as(l, args[1], .i64)));
    }
    if (is(name, &.{ "_umul128", "_mul128" }) and args.len == 3) {
        const a = try as(l, args[0], .i64);
        const b = try as(l, args[1], .i64);
        const p = (try l.expr(args[2])).v;
        try l.store(.i64, .{ .p = p }, try l.bin(if (name[1] == 'u') .mulhu else .mulhs, .i64, a, b), false);
        return try back(l, qt, .i64, try l.bin(.mul, .i64, a, b));
    }
    if (eql(u8, name, "_byteswap_ushort") and args.len == 1) {
        const v = try as(l, args[0], .i16);
        return try back(l, qt, .i16, try l.bin(.@"or", .i16, try l.binc(.shl, .i16, v, 8), try l.binc(.shr, .i16, v, 8)));
    }
    if (is(name, &.{ "_byteswap_ulong", "_byteswap_uint64" }) and args.len == 1) {
        const t: Ty = if (name[name.len - 1] == '4') .i64 else .i32;
        return try back(l, qt, t, try l.un(.bswap, t, try as(l, args[0], t)));
    }
    return null;
}

/// `_InterlockedExchange64_acq` and the like: always with the strictest order.
fn interlocked(l: *Lower, rest0: []const u8, args: []const Node.Index, qt: QualType) Error!?Value {
    var rest = rest0;
    for ([_][]const u8{ "_acq", "_rel", "_nf", "_np" }) |s| if (std.mem.cutSuffix(u8, rest, s)) |x| {
        rest = x;
    };
    var t: Ty = .i32;
    if (std.mem.cutSuffix(u8, rest, "Pointer")) |x| {
        rest = x;
        t = l.ptr;
    } else for ([_][]const u8{ "8", "16", "64" }, [_]Ty{ .i8, .i16, .i64 }) |s, ty| if (std.mem.cutSuffix(u8, rest, s)) |x| {
        rest = x;
        t = ty;
        break;
    };
    // `...128` is one of those with a number of its own at the end.
    if (std.mem.endsWith(u8, rest, "12") or args.len == 0) return null;
    const p = (try l.expr(args[0])).v;
    if (is(rest, &.{ "Increment", "Decrement" })) {
        const d = try l.con(t, if (rest[0] == 'I') 1 else -1);
        return try back(l, qt, t, try l.bin(.add, t, try builtins.modify(l, .add, t, p, d), d));
    }
    if (args.len < 2) return null;
    const v = try as(l, args[1], t);
    if (eql(u8, rest, "CompareExchange") and args.len == 3) {
        const want = try as(l, args[2], t);
        return try back(l, qt, t, try l.add(.{ .op = .cas, .ty = t, .a = p, .b = v, .c = want, .flags = .{ .ordered = true } }));
    }
    const op: builtins.Rmw = if (eql(u8, rest, "Exchange"))
        .swap
    else if (is(rest, &.{ "ExchangeAdd", "Add" }))
        .add
    else if (eql(u8, rest, "ExchangeSub"))
        .sub
    else if (eql(u8, rest, "And"))
        .@"and"
    else if (eql(u8, rest, "Or"))
        .@"or"
    else if (eql(u8, rest, "Xor"))
        .xor
    else
        return null;
    const old = try builtins.modify(l, op, t, p, v);
    return try back(l, qt, t, if (eql(u8, rest, "Add")) try l.bin(.add, t, old, v) else old);
}
