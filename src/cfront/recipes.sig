//! Functions of our own headers that are a few machine instructions (`arm_neon.h`): declarations
//! whose assembly label is a recipe. `machine.sig` of @zpm/opt says what is in one and builds it;
//! here are the arguments and results as C has them.

const std = @import("std");
const aro = @import("aro");
const opt = @import("sig_opt");
const Lower = @import("Lower.sig");
const Module = @import("Module.sig");
const Node = aro.Tree.Node;
const QualType = aro.QualType;
const ir = opt.ir;
const Ty = ir.Ty;
const V = ir.V;
const machine = opt.machine;
const Error = Lower.Error;
const Value = Lower.Value;
const Ref = Lower.Ref;


/// The recipe of a function that has one.
pub fn of(g: *const Module.Global) ?[]const u8 {
    return if (g.labelled) machine.recipeOf(g.link) else null;
}

pub fn call(l: *Lower, name: []const u8, recipe: []const u8, node: Node.Index, c: Node.Call, into: ?Ref) Error!Value {
    return switch (l.m.arch) {
        .aarch64 => callOf(opt.arm64.vector, l, name, recipe, node, c, into),
        .arm, .thumb => if (l.m.arm.neon) callOf(opt.arm32.vector, l, name, recipe, node, c, into) else l.m.fail(node.tok(l.tree), "'{s}' needs a processor with NEON", .{name}),
        .wasm32, .wasm64 => if (l.m.wasm.simd) callOf(opt.wasm.vector, l, name, recipe, node, c, into) else l.m.fail(node.tok(l.tree), "'{s}' needs the feature simd128", .{name}),
        else => l.m.fail(node.tok(l.tree), "not supported yet: '{s}' on this processor", .{name}),
    };
}
fn callOf(comptime P: type, l: *Lower, name: []const u8, recipe: []const u8, node: Node.Index, c: Node.Call, into: ?Ref) Error!Value {
    var args: [machine.max_args]machine.Arg = undefined;
    var n: usize = 0;
    var e: machine.For(P) = .{ .f = l.f, .args = &.{} };
    for (c.args) |x| {
        const qt = x.qt(l.tree);
        switch (try l.expr(x)) {
            .none => return error.Unsupported,
            .v => |v| {
                if (n == args.len) return error.Unsupported;
                args[n] = .{ .v = v, .imm = l.intConst(x) orelse l.f.constOf(v) };
                n += 1;
            },
            // __int128 as a polynomial
            .pair => |p| {
                if (n == args.len) return error.Unsupported;
                const lo = try e.coerce(l, p[0], .d);
                const hi = try e.coerce(l, p[1], .d);
                args[n] = .{ .v = try l.add(.{ .op = .machine, .ty = .v16i8, .a = lo, .b = hi, .imm = P.join_halves }) };
                n += 1;
            },
            .at => |r| {
                const w = l.vectorWord(qt) orelse return l.no(node, "an argument of this type here");
                var off: u32 = 0;
                while (off < qt.sizeof(l.comp)) : (off += w.size()) {
                    if (n == args.len) return error.Unsupported;
                    args[n] = .{ .v = try l.load(w, Lower.at(r, off), false) };
                    n += 1;
                }
            },
        }
    }
    e.args = args[0..n];
    var out: [machine.max_results]V = undefined;
    const got = e.build(l, recipe, &out) catch |err| {
        if (err != error.Unsupported) return err;
        return l.m.fail(node.tok(l.tree), "not supported: '{s}' with {s}", .{ name, e.problem });
    };
    const rep = l.repOf(c.qt);
    if (rep == .none) return .none;
    if (got == 0) return error.Unsupported;
    switch (rep) {
        .int => |i| {
            const x = try e.coerce(l, out[0], if (i.ty == .i64) .x else .w);
            return .{ .v = if (i.ty.size() < 4) try l.conv(.trunc, i.ty, .i32, x) else x };
        },
        .flt => |t| return .{ .v = try e.coerce(l, out[0], if (t == .f64) .d else .s) },
        .half => return .{ .v = try l.conv(.trunc, .i16, .i32, try e.coerce(l, out[0], .w)) },
        .wide => {
            const t = try l.temp(16, 16);
            try l.store(.v16i8, t, try e.coerce(l, out[0], .q), false);
            return l.readRep(rep, t, false);
        },
        .mem => {
            const w = l.vectorWord(c.qt) orelse return l.no(node, "a result of this type here");
            if (got * w.size() != c.qt.sizeof(l.comp)) return error.Unsupported;
            const dst = into orelse try l.tempFor(c.qt);
            for (out[0..got], 0..) |v, k| try l.store(w, Lower.at(dst, @intCast(k * w.size())), try e.coerce(l, v, if (w == .f64) .d else .q), false);
            return .{ .at = dst };
        },
        else => return error.Unsupported,
    }
}

/// An operator on two whole vectors in one or two instructions; null: lane by lane.
/// `lanes` of `rep` each, `size` bytes in all.
pub fn binary(l: *Lower, op: std.meta.Tag(Node), rep: Lower.Rep, lanes: u32, size: u64, x: Ref, y: Ref) Error!?Value {
    const wasm = l.m.wasm.simd;
    const neon32 = l.m.arm.neon;
    if ((l.m.arch != .aarch64 and !wasm and !neon32) or lanes < 2 or (size != 16 and (size != 8 or wasm))) return null;
    const float = rep == .flt;
    const int: Lower.Int = switch (rep) {
        .int => |i| if (i.bits == i.ty.bits()) i else return null,
        .flt => .{ .ty = .i32, .bits = 32, .signed = true },
        else => return null,
    };
    var buf: [48]u8 = undefined;
    if (wasm) {
        const what: []const u8 = switch (op) {
            .add_expr => "add",
            .sub_expr => "sub",
            .mul_expr => "mul",
            .div_expr => "div",
            .bit_and_expr => "and",
            .bit_or_expr => "or",
            .bit_xor_expr => "xor",
            .equal_expr => "eq",
            .not_equal_expr => "ne",
            .less_than_expr => "lt",
            .greater_than_expr => "gt",
            .less_than_equal_expr => "le",
            .greater_than_equal_expr => "ge",
            else => return null,
        };
        return try run(l, ofWasm(&buf, what, float, int.signed, size / lanes) orelse return null, .v16i8, x, y);
    }
    var turned = false;
    var not = false;
    const name: []const u8 = switch (op) {
        .add_expr => if (float) "fadd" else "add",
        .sub_expr => if (float) "fsub" else "sub",
        .mul_expr => if (float) "fmul" else if (int.ty == .i64) return null else "mul",
        .div_expr => if (float) "fdiv" else return null,
        .bit_and_expr => "and",
        .bit_or_expr => "orr",
        .bit_xor_expr => "eor",
        .equal_expr => if (float) "fcmeq" else "cmeq",
        .not_equal_expr => blk: {
            not = true;
            break :blk if (float) "fcmeq" else "cmeq";
        },
        .greater_than_expr => if (float) "fcmgt" else if (int.signed) "cmgt" else "cmhi",
        .greater_than_equal_expr => if (float) "fcmge" else if (int.signed) "cmge" else "cmhs",
        .less_than_expr => blk: {
            turned = true;
            break :blk if (float) "fcmgt" else if (int.signed) "cmgt" else "cmhi";
        },
        .less_than_equal_expr => blk: {
            turned = true;
            break :blk if (float) "fcmge" else if (int.signed) "cmge" else "cmhs";
        },
        else => return null,
    };
    const bits = op == .bit_and_expr or op == .bit_or_expr or op == .bit_xor_expr;
    if (bits and float) return null;
    // Of numbers of 64 bits this processor adds and subtracts integers; it divides nothing.
    if (neon32 and (op == .div_expr or (size / lanes == 8 and !bits and (float or (op != .add_expr and op != .sub_expr))))) return null;
    const w: Ty = if (size == 8) .f64 else .v16i8;
    const recipe = std.fmt.bufPrint(&buf, "{s}.{d}{s} {s}{s}", .{
        name,
        if (bits) size else lanes,
        if (bits) "b" else switch (size / lanes) {
            1 => "b",
            2 => "h",
            4 => "s",
            else => "d",
        },
        if (turned) "1 0" else "0 1",
        if (!not) "" else if (size == 8) ";not.8b a" else ";not.16b a",
    }) catch return null;
    return try run(l, recipe, w, x, y);
}
/// `recipe` with the vectors at `x` and `y`.
fn run(l: *Lower, recipe: []const u8, w: Ty, x: Ref, y: Ref) Error!Value {
    const args = [2]machine.Arg{ .{ .v = try l.load(w, x, false) }, .{ .v = try l.load(w, y, false) } };
    return switch (l.m.arch) {
        .aarch64 => try twoOf(opt.arm64.vector, l, recipe, &args, w),
        .arm, .thumb => try twoOf(opt.arm32.vector, l, recipe, &args, w),
        else => try twoOf(opt.wasm.vector, l, recipe, &args, w),
    };
}
fn twoOf(comptime P: type, l: *Lower, recipe: []const u8, args: []const machine.Arg, w: Ty) Error!Value {
    var e: machine.For(P) = .{ .f = l.f, .args = args };
    var out: [machine.max_results]V = undefined;
    if (try e.build(l, recipe, &out) != 1) return error.Unsupported;
    const t = try l.temp(w.size(), 16);
    try l.store(w, t, out[0], false);
    return .{ .at = t };
}

/// The instruction of WebAssembly for an operator on lanes of `size` bytes, which gives all bits set or
/// none where two are compared.
fn ofWasm(buf: []u8, op: []const u8, float: bool, signed: bool, size: u64) ?[]const u8 {
    const eql = std.mem.eql;
    for ([_][]const u8{ "and", "or", "xor" }) |x| if (eql(u8, op, x)) return if (float) null else std.fmt.bufPrint(buf, "v128.{s} 0 1", .{op}) catch null;
    const compares = for ([_][]const u8{ "lt", "gt", "le", "ge" }) |x| {
        if (eql(u8, op, x)) break true;
    } else false;
    if (!float and (eql(u8, op, "div") or (eql(u8, op, "mul") and size == 1) or (compares and size == 8 and !signed))) return null;
    return std.fmt.bufPrint(buf, "{s}{d}x{d}.{s}{s} 0 1", .{
        if (float) "f" else "i", 8 * size, 16 / size, op, if (float or !compares) "" else if (signed) "_s" else "_u",
    }) catch null;
}
