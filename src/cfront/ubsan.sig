//! `-fsanitize=undefined` for C: where the source is, what its types are called, and which of the
//! checks of the optimizer's ubsan.sig each expression gets. Lower.sig calls these functions where it
//! makes the instructions that a check is about.
//!
//! The checks are those of Clang, with its exceptions: an array at the end of a structure may be
//! longer than it says, and the address right behind an array is fine as long as nobody uses it.

const std = @import("std");
const aro = @import("aro");
const opt = @import("sig_opt");
const Lower = @import("Lower.sig");
const Module = @import("Module.sig");
const builtins = @import("builtins.sig");
const half16 = @import("half.sig");
const checks = opt.ubsan;
const ir = opt.ir;
const V = ir.V;
const Node = aro.Tree.Node;
const QualType = aro.QualType;
const Tag = std.meta.Tag(Node);
const Error = Lower.Error;
const Value = Lower.Value;
const Rep = Lower.Rep;
const Int = Lower.Int;
const none = ir.none;

/// What the function `g` is asked: the options without what its attributes leave out.
pub fn options(m: *const Module, g: *const Module.Global) checks.Options {
    var o = m.o.ubsan;
    o.on = o.on.without(g.no_ubsan);
    // -fwrapv gives these a meaning.
    if (m.o.wrapv) o.on = o.on.without(.of(&.{ .signed_integer_overflow, .shift_base, .pointer_overflow }));
    // -ftrapv is no sanitizer: no attribute leaves it out.
    if (m.o.trap_overflow and !o.on.has(.signed_integer_overflow)) {
        o.turn(.of(&.{.signed_integer_overflow}), true);
        o.turnTrap(.of(&.{.signed_integer_overflow}), true);
    }
    return o;
}

pub fn place(l: *Lower) Error!checks.Place {
    return tokenPlace(l, if (l.at_node) |n| n.tok(l.tree) else l.g.tok);
}
fn tokenPlace(l: *Lower, tok: aro.Tree.TokenIndex) checks.Place {
    const loc = l.tree.tokens.items(.loc)[tok];
    if (loc.id.index == .generated or loc.id.index == .unused) return .{};
    const x = loc.expand(l.comp);
    return .{ .path = x.path, .line = x.line_no, .column = x.col };
}

pub fn typeOf(l: *Lower, qt: QualType) Error!checks.Type {
    var out: std.Io.Writer.Allocating = .init(l.arena);
    qt.print(l.comp, &out.writer) catch return error.OutOfMemory;
    const name = out.written();
    switch (qt.base(l.comp).type) {
        .bool, .int, .bit_int, .@"enum", .atomic => switch (l.repOf(qt)) {
            .int, .wide => |i| return .int(i.bits, i.signed, name),
            else => {},
        },
        .float => |x| {
            const bits: u16 = switch (l.repOf(qt)) {
                .x87 => 80,
                .quad => 128,
                // The library knows only the other kind with 16 bits.
                .half => |k| if (k == .brain) return .other(name) else 16,
                else => @intCast(x.bits(l.comp)),
            };
            return .float(bits, name);
        },
        else => {},
    }
    return .other(name);
}

fn operationOf(op: Tag) ?checks.Operation {
    return switch (op) {
        .add_expr => .add,
        .sub_expr => .sub,
        .mul_expr => .mul,
        else => null,
    };
}

/// `r` is the sum, difference or product, not yet cut to the bits of `i`.
pub fn result(l: *Lower, op: Tag, i: Int, a: V, b: V, r: V, qt: QualType) Error!void {
    const ty = i.ty;
    const full: Int = .{ .ty = ty, .bits = @intCast(ty.bits()), .signed = i.signed };
    var bad = if (i.bits == ty.bits() or (op == .mul_expr and 2 * @as(u32, i.bits) > ty.bits())) try l.overflows(op, full, a, b, r) else none;
    if (i.bits != ty.bits()) {
        const cut = try l.cmp(.ne, ty, try l.wrap(r, i, null), r);
        bad = if (bad == none) cut else try l.bin(.@"or", .i8, bad, cut);
    }
    const rep: Rep = .{ .int = i };
    try checks.overflow(l, operationOf(op).?, i.signed, .{ .x = .{ .v = a }, .rep = rep }, .{ .x = .{ .v = b }, .rep = rep }, bad, qt);
}
/// `a op b` with more than 64 bits.
pub fn wide(l: *Lower, op: Tag, i: Int, a: [2]V, b: [2]V, qt: QualType) Error![2]V {
    if (op == .div_expr or op == .mod_expr) try checks.wideDivision(l, i, a, b, qt);
    const o = operationOf(op) orelse return l.wideArith(op, i, a, b);
    if (checks.overflowCheck(l, i.signed) == null) return l.wideArith(op, i, a, b);
    const raw = try l.wideArith(op, .{ .ty = .i64, .bits = 128, .signed = i.signed }, a, b);
    const r = try l.wrapWide(raw, i);
    var bad = try checks.wideWrong(l, o, i.signed, a, b, raw);
    if (i.bits != 128) bad = try l.bin(.@"or", .i8, bad, try l.compare(.not_equal_expr, .{ .wide = i }, .{ .pair = raw }, .{ .pair = r }));
    const rep: Rep = .{ .wide = i };
    try checks.overflow(l, o, i.signed, .{ .x = .{ .pair = a }, .rep = rep }, .{ .x = .{ .pair = b }, .rep = rep }, bad, qt);
    return r;
}

fn width(r: Rep) ?u32 {
    return switch (r) {
        .int, .wide => |i| i.bits,
        else => null,
    };
}
/// In front of a shift of `a` (of type `qt` and kept as `r`) by `n`.
pub fn shiftCount(l: *Lower, a: Value, r: Rep, n: Value, from: Rep, tys: *const [2]QualType) Error!void {
    try checks.shiftCount(l, width(r) orelse return, .{ .x = a, .rep = r }, .{ .x = n, .rep = from }, tys);
}
/// Behind one to the left that gave `to`; `k` is the count as the shift took it.
pub fn shifted(l: *Lower, a: Value, r: Rep, n: Value, from: Rep, k: Value, to: Value, tys: *const [2]QualType) Error!void {
    if (!checks.on(l, .shift_base)) return;
    switch (r) {
        .int, .wide => |i| if (!i.signed) return,
        else => return,
    }
    const lost = try l.compare(.not_equal_expr, r, try l.arith(.shr_expr, r, to, k), a);
    try checks.shiftLeft(l, .{ .x = a, .rep = r }, .{ .x = n, .rep = from }, lost, tys);
}

/// The array that an index goes into, where its length is known.
pub const Array = struct {
    qt: QualType,
    len: union(enum) { fixed: u64, variable: Node.Index },
    /// Only an address is wanted: that of the end is fine.
    edge: bool,
};
/// The array whose first element `node`, a pointer, points at because arrays turn into pointers.
pub fn arrayOf(l: *Lower, node: Node.Index, edge: bool) ?Array {
    if (!checks.on(l, .array_bounds)) return null;
    const x = decayed(l, node) orelse return null;
    const qt = x.qt(l.tree);
    const a = qt.get(l.comp, .array) orelse return null;
    return .{ .qt = qt, .edge = edge, .len = switch (a.len) {
        .fixed, .static => |n| if (isLast(l, x)) return null else .{ .fixed = n },
        .variable => |n| .{ .variable = n },
        else => return null,
    } };
}
fn decayed(l: *const Lower, node0: Node.Index) ?Node.Index {
    var node = node0;
    while (true) switch (node.get(l.tree)) {
        .paren_expr => |x| node = x.operand,
        .cast => |x| {
            if (x.kind != .array_to_pointer) return null;
            node = x.operand;
            while (node.get(l.tree) == .paren_expr) node = node.get(l.tree).paren_expr.operand;
            return node;
        },
        else => return null,
    };
}
/// A member at the end of its structure, or of a union: programs give those more room than they say.
fn isLast(l: *const Lower, node: Node.Index) bool {
    const base, const k, const arrow = switch (node.get(l.tree)) {
        .member_access_expr => |x| .{ x.base, x.member_index, false },
        .member_access_ptr_expr => |x| .{ x.base, x.member_index, true },
        else => return false,
    };
    const qt = base.qt(l.tree);
    const record = if (arrow) qt.childType(l.comp) else qt;
    const r = record.getRecord(l.comp) orelse return true;
    return record.get(l.comp, .@"union") != null or k + 1 == r.fields.len;
}
/// A constant index: `off` bytes behind `p`, the value of `base`. False: not a plain offset.
pub fn constantIndex(l: *Lower, node: Node.Index, base: Node.Index, i: Node.Index, p: V, k: i64, off: i64, edge: bool) Error!bool {
    if (l.san.on.empty()) return true;
    if (arrayOf(l, base, edge)) |a| {
        if (isInside(&a, k)) return true;
        l.at_node = node;
        const qt = i.qt(l.tree);
        try index(l, &a, try l.con(l.ptr, k), try l.expr(i), qt);
        return true;
    }
    if (off == 0 or !checks.on(l, .pointer_overflow)) return true;
    l.at_node = node;
    try checks.offset(l, p, try l.binc(.add, l.ptr, p, off), if (off < 0) .down else .up, none);
    return true;
}
/// `r` is `p`, the value of `base`, plus or minus `n` bytes, which are `i` elements; `x`: the index
/// as the program has it.
pub fn moved(l: *Lower, node: Node.Index, base: Node.Index, p: V, r: V, i: V, n: V, x: Value, iq: QualType, elem: QualType, minus: bool, edge: bool) Error!void {
    if (l.san.on.empty()) return;
    if (arrayOf(l, base, edge)) |a| {
        l.at_node = node;
        return index(l, &a, if (minus) try l.un(.neg, l.ptr, i) else i, x, iq);
    }
    if (!checks.on(l, .pointer_overflow)) return;
    l.at_node = node;
    const from = switch (l.repOf(iq)) {
        .int, .wide => |k| k,
        else => return,
    };
    const size = l.fixedSize(elem);
    // Whether the number of bytes is right too; a narrow index cannot make it too large.
    const large = if (size == 1 or (size != null and size.? < 1 << 31 and from.bits < l.ptr.bits() and l.ptr == .i64)) none else blk: {
        const by = if (size) |s| try l.con(l.ptr, @bitCast(s)) else try l.sizeOf(elem);
        break :blk try l.overflows(.mul_expr, if (from.signed) l.ptrDiff() else l.ptrInt(), i, by, n);
    };
    const sign: checks.Sign = if (from.signed) .{ .value = try l.cmpc(if (minus) .sgt else .slt, l.ptr, i, 0) } else if (minus) .down else .up;
    try checks.offset(l, p, r, sign, large);
}
/// Whether index `k` is fine, seen without running the program.
fn isInside(a: *const Array, k: i64) bool {
    return switch (a.len) {
        .fixed => |n| k >= 0 and (@as(u64, @intCast(k)) < n or (a.edge and @as(u64, @intCast(k)) == n)),
        .variable => false,
    };
}
/// `k`: the index as an offset; `x`: as the program has it.
fn index(l: *Lower, a: *const Array, k: V, x: Value, qt: QualType) Error!void {
    const len = switch (a.len) {
        .fixed => |n| try l.con(l.ptr, @bitCast(n)),
        .variable => |n| try l.lengthOf(n),
    };
    try checks.bounds(l, k, len, a.edge, .{ .x = x, .rep = l.repOf(qt) }, &.{ a.qt, qt });
}

/// `r`, which `node` names, is about to be used. What is part of a variable is there; what a pointer
/// leads to has to be asked for.
pub fn reach(l: *Lower, node0: Node.Index, use: checks.Use, r: Lower.LVal) Error!void {
    if (r.bits != null or l.san.on.empty()) return;
    var node = node0;
    while (true) switch (node.get(l.tree)) {
        .paren_expr => |x| node = x.operand,
        .generic_expr => |x| node = x.chosen,
        .generic_association_expr => |x| node = x.expr,
        .generic_default_expr => |x| node = x.expr,
        .deref_expr => break,
        .array_access_expr => |x| {
            const bq = x.base.qt(l.tree);
            if (bq.is(l.comp, .vector)) return;
            // An element of an array that has a name, or is a member: the bounds say enough, and in a
            // packed structure it may be anywhere.
            if (decayed(l, if (bq.get(l.comp, .pointer) == null) x.index else x.base)) |a| if (a.get(l.tree) != .deref_expr) return;
            break;
        },
        else => return,
    };
    const qt = r.qt;
    if (qt.is(l.comp, .void) or qt.is(l.comp, .func)) return;
    const size = qt.sizeofOrNull(l.comp) orelse return;
    var alignment = qt.alignof(l.comp);
    if (r.ref.loose != 0) alignment = @min(alignment, r.ref.loose);
    const p = try l.addr(r.ref);
    l.at_node = node;
    try checks.address(l, use, p, alignment, qt);
    if (l.m.o.optimize and checks.on(l, .object_size)) if (builtins.bytesAt(l, node)) |n| {
        if (n < size) try checks.tooSmall(l, use, p, alignment, qt);
    };
}
/// A member of what the pointer `p` leads to is about to be named.
pub fn through(l: *Lower, node: Node.Index, p: V, record: QualType) Error!void {
    if (l.san.on.empty() or record.sizeofOrNull(l.comp) == null) return;
    l.at_node = node;
    try checks.address(l, .member_access, p, record.alignof(l.comp), record);
}

/// A number becomes another one: `rf` and `rt` are how the two are kept.
pub fn conversion(l: *Lower, node: Node.Index, x: Value, rf: Rep, rt: Rep, from: QualType, to: QualType) Error!void {
    if (!checks.on(l, .float_cast_overflow)) return;
    const i = switch (rt) {
        .int, .wide => |i| i,
        else => return,
    };
    if (l.isBool(to)) return;
    l.at_node = node;
    const tys = [2]QualType{ from, to };
    switch (rf) {
        .flt => |t| try checks.floatToInt(l, x.v, t, .{ .x = x, .rep = rf }, i, &tys),
        .half => |k| try checks.floatToInt(l, try half16.widen(l, k, x.v), .f32, .{ .x = x, .rep = rf }, i, &tys),
        .x87, .quad => try checks.longToInt(l, .{ .x = x, .rep = rf }, i, .{ .gt = Tag.greater_than_expr, .ge = Tag.greater_than_equal_expr, .lt = Tag.less_than_expr, .minus = Tag.sub_expr }, &tys),
        else => {},
    }
}

/// Who is called with arguments that may have to be no null pointers.
pub const Called = struct {
    /// The function as the program names it, and its type.
    callee: ?Node.Index = null,
    params: []const aro.Type.Func.Param = &.{},
    /// Its name if it is one of the C library.
    name: ?[]const u8 = null,
};
/// The arguments of a call whose function wants no null pointers there. `args`: `Lower.Arg`s or
/// `Value`s, maybe not of all `nodes`.
pub fn arguments(l: *Lower, to: Called, nodes: []const Node.Index, args: anytype) Error!void {
    if (!checks.on(l, .nonnull_attribute)) return;
    const all = if (to.callee) |c| if (l.tree.calledFunctionAttr(c, .nonnull)) |x| x.attr else null else null;
    const wants: ?checks.Wanted = if (to.name) |x| checks.wanted(x) else null;
    for (nodes[0..args.len], args, 0..) |node, a, k| {
        const x: Value = if (@TypeOf(a) == Lower.Arg) a.x else a;
        if (x != .v or !node.qt(l.tree).isPointer(l.comp)) continue;
        var says: ?aro.Tree.TokenIndex = null;
        if (all) |y| {
            const list = y.args.nonnull;
            if (list.len == 0 or std.mem.findScalar(u32, list, @intCast(k + 1)) != null) says = y.tok;
        }
        if (says == null and k < to.params.len) if (l.tree.attr_map.getAttribute(to.params[k].node, .nonnull)) |y| {
            says = y.tok;
        };
        l.at_node = node;
        const n: u32 = @intCast(k + 1);
        if (says) |tok| {
            try checks.argument(l, x.v, n, tokenPlace(l, tok), none);
            continue;
        }
        const w = wants orelse continue;
        if (!w.has(k)) continue;
        const size: V = if (w.size) |s| blk: {
            if (s >= nodes.len) continue;
            if (l.intConst(nodes[s])) |c| if (c == 0) continue else break :blk none;
            if (s >= args.len) continue;
            const y: Value = if (@TypeOf(a) == Lower.Arg) args[s].x else args[s];
            break :blk if (y == .v) y.v else continue;
        } else none;
        try checks.argument(l, x.v, n, .{}, size);
    }
}
/// `v` is about to be returned.
pub fn returned(l: *Lower, node: Node.Index, v: Value) Error!void {
    const tok = l.g.returns_nonnull orelse return;
    if (v != .v or !checks.on(l, .returns_nonnull_attribute)) return;
    l.at_node = node;
    try checks.returned(l, v.v, tokenPlace(l, tok));
}
