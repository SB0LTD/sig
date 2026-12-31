//! `__builtin_*`, `__atomic_*`, `__sync_*`, and the functions of the C library that a compiler
//! does itself where that is cheaper.

const std = @import("std");
const aro = @import("aro");
const opt = @import("sig_opt");
const ir = opt.ir;
const cabi = opt.cabi;
const V = ir.V;
const Ty = ir.Ty;
const Loc = ir.Loc;
const Node = aro.Tree.Node;
const QualType = aro.QualType;
const Lower = @import("Lower.sig");
const Module = @import("Module.sig");
const machine = @import("machine.sig");
const ubsan = @import("ubsan.sig");
const big_atomics = @import("big_atomics.sig");
const more_builtins = @import("more_builtins.sig");
const msvc = @import("msvc.sig");
const ms_intrinsics = @import("ms_intrinsics.sig");
const vectors = @import("x86_vectors.sig");
const Error = Lower.Error;
const Value = Lower.Value;
const Rep = Lower.Rep;
const Ref = Lower.Ref;

const eql = std.mem.eql;
const starts = std.mem.startsWith;
const ends = std.mem.endsWith;

pub fn call(l: *Lower, node: Node.Index, x: Node.BuiltinCall) Error!Value {
    const name = l.tree.tokSlice(x.builtin_tok);
    if (starts(u8, name, "__atomic_") or starts(u8, name, "__sync_") or starts(u8, name, "__c11_atomic_")) return atomic(l, node, x, name);
    if (std.mem.cutPrefix(u8, name, "__builtin_")) |base| {
        if (starts(u8, base, "__") and ends(u8, base, "_chk")) return checked(l, node, x, name, base);
        if (machine.isX86(l.m.arch)) {
            if (std.mem.cutPrefix(u8, base, "ia32_")) |what| if (try vectors.builtin(l, node, x.args, x.qt, what)) |v| return v;
            if (try vectors.general(l, node, x.args, x.qt, base)) |v| return v;
        }
        if (try more_builtins.own(l, node, x, base)) |v| return v;
        if (try own(l, node, x, base)) |v| return v;
        if (@TypeOf(l.comp.builtins).fromName(l.comp, base) != null) return external(l, name, base, x, x.args.len);
        return l.no(node, name);
    }
    if (eql(u8, name, "__debugbreak")) return breakpoint(l);
    // Nothing is reordered around it that would change the result.
    if (eql(u8, name, "__arithmetic_fence")) return l.expr(x.args[0]);
    if (eql(u8, name, "alloca") or eql(u8, name, "_alloca")) return (try own(l, node, x, "alloca")).?;
    if (try ms_intrinsics.code(l, name, node, x.args, x.qt)) |v| return v;
    if (try msvc.call(l, name, x.args, x.qt)) |v| return v;
    if (starts(u8, name, "__") or starts(u8, name, "_Interlocked")) return l.no(node, name);
    // A function of the library that the program did not declare.
    if (try simple(l, .{ .name = name }, x.args)) |v| return v;
    return external(l, name, name, x, x.args.len);
}

/// A declared function of the C library, or null to call it.
pub fn library(l: *Lower, name: []const u8, node: Node.Index, c: Node.Call) Error!?Value {
    if ((eql(u8, name, "alloca") or eql(u8, name, "_alloca")) and c.args.len == 1) {
        const n = try l.toInt(try l.expr(c.args[0]), l.repOf(c.args[0].qt(l.tree)), l.ptrInt());
        return .{ .v = try l.allocate(n, 16) };
    }
    if (starts(u8, name, "__builtin_")) return l.no(node, name);
    if (l.comp.target.abi == .msvc) if (try ms_intrinsics.code(l, name, node, c.args, node.qt(l.tree))) |v| return v;
    if (try vectors.library(l, node, name, c)) |v| return v;
    if (l.m.format == .coff) if (try msvc.call(l, name, c.args, c.qt)) |v| return v;
    if (l.m.isKernel() and c.args.len == 3 and (eql(u8, name, "memcmp") or eql(u8, name, "bcmp"))) return .{ .v = try compared(l, node, c.args) };
    const params: []const aro.Type.Func.Param = if (c.callee.qt(l.tree).get(l.comp, .pointer)) |p| if (p.child.get(l.comp, .func)) |f| f.params else &.{} else &.{};
    return simple(l, .{ .name = name, .callee = c.callee, .params = params }, c.args);
}

/// Copies whose size is known and small.
fn simple(l: *Lower, to: ubsan.Called, args: []const Node.Index) Error!?Value {
    const name = to.name.?;
    if (args.len != 3) return null;
    const copy = eql(u8, name, "memcpy") or eql(u8, name, "memmove");
    if (!copy and !eql(u8, name, "memset")) return null;
    const n = l.intConst(args[2]) orelse return null;
    const kernel = l.m.isKernel();
    if (n < 0 or n > @as(i64, if (kernel) Lower.most_in_place else 64) or !l.isPure(args[2])) return null;
    if (!args[0].qt(l.tree).isPointer(l.comp)) return null;
    const to_loose = looseOf(l, args[0]);
    if (copy) {
        if (!args[1].qt(l.tree).isPointer(l.comp)) return null;
        const from_loose = looseOf(l, args[1]);
        // More than this is not read before the first byte is written.
        const least: i64 = @min(@as(u8, if (to_loose == 0) 8 else to_loose), @as(u8, if (from_loose == 0) 8 else from_loose));
        if (eql(u8, name, "memmove") and l.m.o.strict_align and n > @min(64, 20 * least)) return null;
        const d = (try l.expr(args[0])).v;
        const s = (try l.expr(args[1])).v;
        try ubsan.arguments(l, to, args, &[_]Value{ .{ .v = d }, .{ .v = s } });
        // Everything is read before anything is written, so the two may overlap.
        // Of the places it is mostly known only what `char` needs.
        try l.copy(.{ .p = d, .loose = to_loose }, .{ .p = s, .loose = from_loose }, @intCast(n));
        return .{ .v = d };
    }
    const byte = l.intConst(args[1]) orelse return null;
    if ((byte != 0 and !kernel) or !l.isPure(args[1])) return null;
    const d = (try l.expr(args[0])).v;
    try ubsan.arguments(l, to, args, &[_]Value{.{ .v = d }});
    const at: Ref = .{ .p = d, .loose = to_loose };
    if (byte & 0xff == 0) {
        try l.clear(at, @intCast(n));
        return .{ .v = d };
    }
    var off: i64 = 0;
    while (off < n) {
        const w: u32 = if (n - off >= 8) 8 else if (n - off >= 4) 4 else if (n - off >= 2) 2 else 1;
        try l.store(.int(w), Lower.at(at, off), try l.con(.int(w), (byte & 0xff) *% 0x0101_0101_0101_0101), false);
        off += w;
    }
    return .{ .v = d };
}
/// What the place behind an argument of type `void *` is a multiple of: for BPF, where nothing else
/// may be loaded, the type without the conversion says it.
fn looseOf(l: *Lower, node0: Node.Index) u8 {
    if (!l.m.arch.isBpf()) return 1;
    var node = node0;
    while (true) {
        if (node.qt(l.tree).get(l.comp, .pointer)) |p| {
            if (!p.child.is(l.comp, .void) and !p.child.is(l.comp, .func) and p.child.sizeofOrNull(l.comp) != null) {
                const n = p.child.alignof(l.comp);
                if (n >= 8) return 0;
                if (n > 1) return @intCast(n);
            }
        }
        node = switch (node.get(l.tree)) {
            .paren_expr => |x| x.operand,
            .cast => |x| if (x.operand.qt(l.tree).isPointer(l.comp)) x.operand else return 1,
            else => return 1,
        };
    }
}
/// The kernel has no `memcmp` either: words from the last to the first one, each of which decides if
/// it differs.
fn compared(l: *Lower, node: Node.Index, args: []const Node.Index) Error!V {
    const n = l.intConst(args[2]) orelse return l.no(node, "for the kernel, memcmp with a size that is not constant");
    if (n < 0 or n > 256) return l.no(node, "for the kernel, memcmp of more than 256 bytes");
    const a: Ref = .{ .p = (try l.expr(args[0])).v, .loose = looseOf(l, args[0]) };
    const b: Ref = .{ .p = (try l.expr(args[1])).v, .loose = looseOf(l, args[1]) };
    var r = try l.con(.i32, 0);
    var end = n;
    while (end > 0) {
        const w: u32 = if (@mod(end, 8) == 0) 8 else if (@mod(end, 4) == 0) 4 else if (@mod(end, 2) == 0) 2 else 1;
        end -= w;
        const t: Ty = if (w == 8) .i64 else .i32;
        var x = try l.load(.int(w), Lower.at(a, end), false);
        var y = try l.load(.int(w), Lower.at(b, end), false);
        if (w < 4) {
            x = try l.conv(.zext, t, .int(w), x);
            y = try l.conv(.zext, t, .int(w), y);
        }
        const same = try l.cmp(.eq, t, x, y);
        // The first byte counts most.
        if (w > 1 and !l.isBig()) {
            x = try l.un(.bswap, t, x);
            y = try l.un(.bswap, t, y);
        }
        const other = try l.sel(.i32, try l.cmp(.ult, t, x, y), try l.con(.i32, -1), try l.con(.i32, 1));
        r = try l.sel(.i32, same, r, other);
    }
    return r;
}

/// The library's function `to` with the first `count` arguments of the builtin `name`.
fn external(l: *Lower, name: []const u8, to: []const u8, x: Node.BuiltinCall, count: usize) Error!Value {
    const fn_ty = l.comp.builtins.lookup(name).qt.get(l.comp, .func).?;
    const args = try l.arena.alloc(Lower.Arg, count);
    for (args, x.args[0..count], 0..) |*a, n, i| {
        const qt = n.qt(l.tree);
        a.* = .{ .x = try l.expr(n), .qt = qt, .t = try l.abiType(qt), .named = i < fn_ty.params.len };
    }
    const plain = std.mem.cutPrefix(u8, to, "__") orelse to;
    try ubsan.arguments(l, .{ .name = std.mem.cutSuffix(u8, plain, "_chk") orelse plain }, x.args[0..count], args);
    return l.call(.{ .sym = try l.m.library(to) }, l.m.abi, fn_ty.kind == .variadic, l.repOf(x.qt), try l.abiResult(x.qt), args, false, null);
}

/// With the size of the object behind the other arguments: the function without the check where the
/// size is not known, or where what is copied fits.
fn checked(l: *Lower, node: Node.Index, x: Node.BuiltinCall, name: []const u8, base: []const u8) Error!Value {
    const plain = base[2 .. base.len - 4];
    for ([_][]const u8{ "memcpy", "memmove", "memset", "mempcpy", "strcpy", "strncpy", "strcat", "strncat", "stpcpy", "stpncpy" }) |s| {
        if (!eql(u8, s, plain)) continue;
        const args = x.args[0 .. x.args.len - 1];
        if (roomOf(l, x.args[args.len])) |size| {
            const n: ?i64 = if (starts(u8, plain, "mem") and args.len == 3) l.intConst(args[2]) else null;
            if (n == null or n.? < 0 or n.? > size) return external(l, name, base, x, x.args.len);
        }
        if (try simple(l, .{ .name = plain }, args)) |v| return v;
        return external(l, name, plain, x, args.len);
    }
    if (ends(u8, plain, "printf")) return external(l, name, base, x, x.args.len);
    return l.no(node, name);
}

/// The number a size argument is, if there is one: usually `__builtin_object_size(p, 0)`.
fn roomOf(l: *Lower, node0: Node.Index) ?i64 {
    var node = node0;
    while (true) switch (node.get(l.tree)) {
        .paren_expr => |x| node = x.operand,
        .cast => |x| node = x.operand,
        .builtin_call_expr => |x| {
            const name = l.tree.tokSlice(x.builtin_tok);
            if (!eql(u8, name, "__builtin_object_size") and !eql(u8, name, "__builtin_dynamic_object_size")) return null;
            const n = objectSize(l, x.args[0], l.intConst(x.args[1]) orelse 0);
            return if (n < 0) null else n;
        },
        else => {
            const n = l.intConst(node) orelse return null;
            return if (n < 0) null else n;
        },
    };
}

/// An object whose size is known, how far into it something is, and the same for the member or
/// array it is in.
const Room = struct { size: i64, off: i64 = 0, part: i64, part_off: i64 = 0 };

/// `__builtin_object_size`: the bytes from `node`, a pointer, to the end of its object; of the
/// member it points into if bit 0 of `kind` is set. Unknown: -1, or 0 if bit 1 is set.
fn objectSize(l: *Lower, node: Node.Index, kind: i64) i64 {
    const r = pointee(l, node, 0) orelse return if (kind & 2 != 0) 0 else -1;
    const left = if (kind & 1 != 0) r.part -| r.part_off else r.size -| r.off;
    return if (r.off < 0 or r.part_off < 0 or left < 0) 0 else left;
}
/// How many bytes the object still has from `node`, an lvalue, on; null: nobody knows.
pub fn bytesAt(l: *Lower, node: Node.Index) ?u64 {
    const r = placeOf(l, node, 0) orelse return null;
    return if (r.off < 0) 0 else @intCast(@max(0, r.size -| r.off));
}
fn entire(l: *Lower, qt: QualType) ?Room {
    if (qt.is(l.comp, .func)) return null;
    const n = std.math.cast(i64, qt.sizeofOrNull(l.comp) orelse return null) orelse return null;
    return .{ .size = n, .part = n };
}
fn pointee(l: *Lower, node: Node.Index, depth: u32) ?Room {
    if (depth > 50) return null;
    switch (node.get(l.tree)) {
        .paren_expr => |x| return pointee(l, x.operand, depth + 1),
        .generic_expr => |x| return pointee(l, x.chosen, depth + 1),
        .generic_association_expr => |x| return pointee(l, x.expr, depth + 1),
        .generic_default_expr => |x| return pointee(l, x.expr, depth + 1),
        .cast => |x| switch (x.kind) {
            .no_op, .bitcast => return pointee(l, x.operand, depth + 1),
            .array_to_pointer => return placeOf(l, x.operand, depth + 1),
            else => return null,
        },
        .addr_of_expr => |x| return placeOf(l, x.operand, depth + 1),
        .add_expr, .sub_expr => |x| {
            const swap = x.lhs.qt(l.tree).get(l.comp, .pointer) == null;
            const p = if (swap) x.rhs else x.lhs;
            const to = p.qt(l.tree).get(l.comp, .pointer) orelse return null;
            const n = l.intConst(if (swap) x.lhs else x.rhs) orelse return null;
            return moved(pointee(l, p, depth + 1) orelse return null, if (node.get(l.tree) == .add_expr) n else 0 -| n, to.child.sizeofOrNull(l.comp) orelse 1);
        },
        else => return null,
    }
}
fn moved(r0: Room, n: i64, size: u64) Room {
    var r = r0;
    const d = n *| (std.math.cast(i64, size) orelse std.math.maxInt(i64));
    r.off +|= d;
    r.part_off +|= d;
    return r;
}
fn placeOf(l: *Lower, node: Node.Index, depth: u32) ?Room {
    if (depth > 50) return null;
    switch (node.get(l.tree)) {
        .paren_expr => |x| return placeOf(l, x.operand, depth + 1),
        .decl_ref_expr => |x| switch (x.decl.get(l.tree)) {
            .variable => |v| {
                if (l.tree.attr_map.hasAttribute(x.decl, .weak)) return null;
                return entire(l, v.qt);
            },
            else => return null,
        },
        .string_literal_expr, .compound_literal_expr => return entire(l, node.qt(l.tree)),
        .deref_expr => |x| return pointee(l, x.operand, depth + 1),
        .member_access_expr => |x| return memberOf(l, placeOf(l, x.base, depth + 1) orelse return null, x.base.qt(l.tree), x.member_index),
        .member_access_ptr_expr => |x| return memberOf(l, pointee(l, x.base, depth + 1) orelse return null, x.base.qt(l.tree).childType(l.comp), x.member_index),
        .array_access_expr => |x| {
            const swap = x.base.qt(l.tree).get(l.comp, .pointer) == null;
            const n = l.intConst(if (swap) x.base else x.index) orelse return null;
            return moved(pointee(l, if (swap) x.index else x.base, depth + 1) orelse return null, n, x.qt.sizeofOrNull(l.comp) orelse return null);
        },
        else => return null,
    }
}
fn memberOf(l: *Lower, r: Room, qt: QualType, index: u32) ?Room {
    const fields = (qt.getRecord(l.comp) orelse return null).fields;
    const f = fields[index];
    if (f.bit_width.unpack() != null) return null;
    const off = r.off +| (std.math.cast(i64, f.layout.offset_bits / 8) orelse return null);
    const n = std.math.cast(i64, f.qt.sizeofOrNull(l.comp) orelse 0) orelse return null;
    // The last array of a struct may be longer than it says.
    const open = index + 1 == fields.len and f.qt.is(l.comp, .array);
    return .{ .size = r.size, .off = off, .part = if (open) r.size -| off else n };
}

fn breakpoint(l: *Lower) Error!Value {
    if (l.m.arch.isBpf()) return l.m.fail(l.g.tok, "this processor has no breakpoints", .{});
    _ = try l.blob(machine.breakpoint(l.m.arch), &.{}, .{});
    return .none;
}

/// Evaluated for what it does.
fn effects(l: *Lower, args: []const Node.Index) Error!void {
    for (args) |a| if (!l.isPure(a)) {
        _ = try l.expr(a);
    };
}

/// `__builtin_wasm_*`: one instruction each.
fn engine(l: *Lower, node: Node.Index, x: Node.BuiltinCall, name: []const u8) Error!Value {
    const w = &l.m.wasm;
    var text: []const u8 = "";
    var args = x.args;
    if (eql(u8, name, "throw")) {
        // What the engine catches with the tag of the same number.
        const tag = l.intConst(args[0]) orelse -1;
        if (tag != 0 and tag != 1) return l.no(node, "another tag than 0 of C++ and 1 of longjmp");
        const p = switch (try l.expr(args[1])) {
            .v => |v| v,
            else => return l.no(node, name),
        };
        _ = try l.blob(if (tag == 0) "\tthrow __cpp_exception\n" else "\tthrow __c_longjmp\n", &.{.{ p, Loc.gp(0) }}, .{ .noreturn_ = true });
        return .none;
    }
    if (is(name, &.{ "memory_size", "memory_grow" })) {
        if ((l.intConst(args[0]) orelse -1) != 0) return l.no(node, "another memory than the first");
        args = args[1..];
        text = if (name[7] == 's') "memory.size 0" else "memory.grow 0";
    } else if (std.mem.cutPrefix(u8, name, "memory_atomic_")) |rest| {
        if (!w.atomics) return l.no(node, "this builtin without the feature atomics");
        const eight = eql(u8, rest, "wait64");
        text = try l.m.fmtText("memory.atomic.{s} 0:p2align={d}", .{ rest, @as(u32, if (eight) 3 else 2) });
    } else if (std.mem.cutPrefix(u8, name, "tls_")) |rest| {
        // Without threads there is nothing to set up.
        if (!l.m.hasThreads()) return number(l, x.qt, @intFromBool(eql(u8, rest, "align")));
        text = try l.m.fmtText("global.get __tls_{s}", .{rest});
    } else if (is(name, &.{ "min_f32", "min_f64", "max_f32", "max_f64" })) {
        text = try l.m.fmtText("{s}.{s}", .{ name[4..], name[0..3] });
    } else if (std.mem.cutPrefix(u8, name, "trunc_")) |rest0| {
        const rest = std.mem.cutPrefix(u8, rest0, "saturate_") orelse rest0;
        const sat = rest.len != rest0.len;
        // `s_i32_f64`
        if (rest.len != 9 or rest[1] != '_' or rest[5] != '_') return l.no(node, name);
        if (sat and !w.sat_convert) return l.no(node, "this builtin without the feature nontrapping-fptoint");
        text = try l.m.fmtText("{s}.trunc_{s}{s}_{c}", .{ rest[2..5], if (sat) "sat_" else "", rest[6..9], rest[0] });
    } else return l.m.fail(node.tok(l.tree), "not supported yet: __builtin_wasm_{s}", .{name});
    var list: [3][2]u32 = undefined;
    if (args.len > list.len) return l.no(node, name);
    // They have the types of the parameters already.
    for (args, list[0..args.len], 0..) |a, *to, i| to.* = .{ switch (try l.expr(a)) {
        .v => |v| v,
        else => return l.no(node, name),
    }, Loc.gp(@intCast(i)) };
    const rep = l.repOf(x.qt);
    const v = (try l.blob(try l.m.fmtText("\t{s}\n", .{text}), list[0..args.len], .{ .ret = .{ .{ .loc = Loc.gp(0), .ty = switch (rep) {
        .int => |i| i.ty,
        .flt => |t| t,
        else => return l.no(node, name),
    } }, .{} } }))[0];
    return .{ .v = v };
}

/// A return address without the signature ARM64 may have put into it.
fn unsigned(l: *Lower, v: V) Error!V {
    if (l.m.o.branches.sign == .none) return v;
    // It is between bit 48 and the top, but for bit 55, which says what all of them were: programs
    // have addresses of 48 bits.
    const above: i64 = -1 << 48;
    const top = try l.binc(.sar, .i64, try l.binc(.shl, .i64, v, 8), 63);
    return l.bin(.@"or", .i64, try l.binc(.@"and", .i64, v, ~above), try l.binc(.@"and", .i64, top, above));
}
fn number(l: *Lower, qt: QualType, x: i64) Error!Value {
    const r = l.repOf(qt);
    if (r == .none) return .none;
    return l.convert(.{ .v = try l.con(.i64, x) }, .{ .int = .{ .ty = .i64, .bits = 64, .signed = true } }, r);
}
pub fn result(l: *Lower, qt: QualType, x: V, ty: Ty) Error!Value {
    return l.convert(.{ .v = x }, .{ .int = .{ .ty = ty, .bits = @intCast(ty.bits()), .signed = false } }, l.repOf(qt));
}

fn is(name: []const u8, comptime list: []const []const u8) bool {
    inline for (list) |x| if (eql(u8, name, x)) return true;
    return false;
}
/// The name without the letters that say how wide its argument is.
fn stem(name: []const u8, comptime base: []const u8) bool {
    return starts(u8, name, base) and is(name[base.len..], &.{ "", "l", "ll", "s", "g", "f", "f128", "f16" });
}

/// What needs no function; null: not one of these.
fn own(l: *Lower, node: Node.Index, x: Node.BuiltinCall, name: []const u8) Error!?Value {
    const args = x.args;
    const qt = x.qt;
    if (l.m.arch.isBpf()) {
        // The loader would put another number there.
        if (starts(u8, name, "preserve_") or eql(u8, name, "btf_type_id"))
            return l.m.fail(node.tok(l.tree), "'__builtin_{s}': relocations of fields and types for other kernels (CO-RE) are not supported without Clang", .{name});
        if (is(name, &.{ "memcmp", "bcmp" }) and l.m.isKernel()) return .{ .v = try compared(l, node, args) };
    }
    if (is(name, &.{ "expect", "expect_with_probability", "unpredictable" })) {
        const v = try l.expr(args[0]);
        try effects(l, args[1..]);
        return v;
    }
    if (is(name, &.{ "launder", "assume_aligned", "extract_return_addr", "frob_return_addr" })) {
        const v = try l.expr(args[0]);
        try effects(l, args[1..]);
        return v;
    }
    if (eql(u8, name, "unreachable")) {
        l.at_node = node;
        try opt.ubsan.never(l, .@"unreachable");
        return .none;
    }
    if (eql(u8, name, "trap") or eql(u8, name, "verbose_trap")) {
        try l.stop(.trap);
        return .none;
    }
    if (eql(u8, name, "debugtrap")) return try breakpoint(l);
    if (eql(u8, name, "assume") and opt.ubsan.on(l, .builtin) and l.isPure(args[0])) {
        const v = try l.truth(try l.expr(args[0]), l.repOf(args[0].qt(l.tree)));
        l.at_node = node;
        try opt.ubsan.assumption(l, try l.binc(.xor, .i8, v, 1));
        return .none;
    }
    if (is(name, &.{ "assume", "assume_separate_storage", "assume_dereferenceable" })) return .none;
    if (is(name, &.{ "va_end", "ms_va_end" })) {
        try effects(l, args);
        return .none;
    }
    if (eql(u8, name, "prefetch")) {
        const p = switch (try l.expr(args[0])) {
            .v => |v| v,
            else => return l.no(node, name),
        };
        try effects(l, args[1..]);
        // V8 has no such instruction.
        if (l.m.arch == .sparc and l.m.sparc.model == .v8) return .none;
        const locality = if (args.len > 2) l.intConst(args[2]) orelse 3 else 3;
        var buffer: [80]u8 = undefined;
        const line = (opt.prefetch.line(&buffer, l.m.arch, .{
            .write = args.len > 1 and (l.intConst(args[1]) orelse 0) == 1,
            .locality = @intCast(std.math.clamp(locality, 0, 3)),
        }) catch unreachable) orelse return .none;
        _ = try l.blob(line[1], &.{.{ p, Loc.gp(line[0]) }}, .{});
        return .none;
    }
    if (eql(u8, name, "constant_p")) return try number(l, qt, 0);
    if (is(name, &.{ "object_size", "dynamic_object_size" })) {
        const kind = l.intConst(args[1]) orelse 0;
        return try number(l, qt, objectSize(l, args[0], kind));
    }
    if (eql(u8, name, "classify_type")) return try number(l, qt, classify(l, args[0].qt(l.tree)));
    if (is(name, &.{ "offsetof", "bitoffsetof" })) {
        // No object is there, and none is used.
        const before = l.san;
        l.san.on = .none;
        const r = try l.lval(args[0]);
        l.san = before;
        const bytes = try l.addr(r.ref);
        if (name[0] == 'o') return try result(l, qt, bytes, l.ptr);
        return try result(l, qt, try l.binc(.add, l.ptr, try l.binc(.shl, l.ptr, bytes, 3), if (r.bits) |b| (if (l.isBig() and b.unit != .void) b.unit.bits() - b.shift - b.width else b.shift) else 0), l.ptr);
    }

    // Stack and frames.
    if (is(name, &.{ "alloca", "alloca_uninitialized", "alloca_with_align", "alloca_with_align_uninitialized" })) {
        const n = try l.toInt(try l.expr(args[0]), l.repOf(args[0].qt(l.tree)), l.ptrInt());
        const usual: i64 = 8 * machine.stackAlign(l.m.arch);
        const bits = if (args.len > 1) l.intConst(args[1]) orelse usual else usual;
        if (bits < 8 or bits > 1 << 20 or !std.math.isPowerOfTwo(bits)) return l.no(node, "this alignment");
        return .{ .v = try l.allocate(n, @intCast(@divExact(bits, 8))) };
    }
    if (is(name, &.{ "frame_address", "return_address" })) {
        const level = l.intConst(args[0]) orelse return l.no(node, "a level that is not constant");
        if (level < 0 or level > 64) return l.no(node, "this level");
        const ret = name[0] == 'r';
        if (ret and l.m.arch.isBpf()) return l.no(node, "a return address on this processor");
        if (ret and level == 0) return .{ .v = try unsigned(l, try l.add(.{ .op = .frame, .ty = l.ptr, .imm = 0 })) };
        if (level != 0 and (l.m.arch.isBpf() or l.m.arch.isMips() or l.m.arch.isSparc() or l.m.arch == .avr or machine.isWasm(l.m.arch))) return l.no(node, "the frame of a caller on this processor");
        var p = try l.add(.{ .op = .frame, .ty = l.ptr, .imm = 1 });
        // The frame pointer the caller had and the return address: at the frame pointer and behind
        // it, or, on RISC-V and LoongArch, below it the other way round.
        const w: i64 = l.word();
        // PowerPC: the word at the stack pointer is the caller's one, and that is where a function
        // keeps its return address.
        // z/Architecture: the same, and r14 is 112 bytes above.
        const link = if (l.m.arch.isPpc() and w == 8) 16 else if (l.m.arch == .s390x) 112 else w;
        const below = machine.isRiscV(l.m.arch) or l.m.arch == .loongarch64;
        for (0..@intCast(level)) |_| p = try l.load(l.ptr, .{ .p = p, .off = if (below) -2 * w else 0 }, false);
        return .{ .v = if (ret) try unsigned(l, try l.load(l.ptr, .{ .p = p, .off = if (below) -w else link }, false)) else p };
    }
    if (eql(u8, name, "dwarf_cfa") and (l.m.arch == .avr or l.m.arch.isBpf() or machine.isWasm(l.m.arch))) return l.no(node, "this builtin on this processor");
    if (eql(u8, name, "dwarf_cfa")) return .{ .v = try l.binc(.add, l.ptr, try l.add(.{ .op = .frame, .ty = l.ptr, .imm = 1 }), if (l.m.arch.isPpc() or l.m.arch.isSparc()) 0 else l.stackArguments(l.va.on)) };
    if (eql(u8, name, "eh_return_data_regno")) {
        const n = l.intConst(args[0]) orelse return l.no(node, name);
        if (n != 0 and n != 1) return try number(l, qt, -1);
        // DWARF numbers: rax and rdx, eax and edx, otherwise the first two for arguments.
        return try number(l, qt, if (l.m.arch == .x86) 2 * n else machine.first(l.m.arch) + n);
    }
    if (eql(u8, name, "__clear_cache")) {
        if (!machine.isX86(l.m.arch) and !machine.isWasm(l.m.arch) and !l.m.arch.isBpf()) return try external(l, "__builtin___clear_cache", "__clear_cache", x, 2);
        try effects(l, args);
        return .none;
    }
    if (eql(u8, name, "ia32_pause")) {
        _ = try l.blob("\tpause\n", &.{}, .{});
        return .none;
    }
    if (machine.isWasm(l.m.arch)) if (std.mem.cutPrefix(u8, name, "wasm_")) |rest| return try engine(l, node, x, rest);
    if (is(name, &.{ "va_start", "c23_va_start", "stdarg_start" })) {
        try vaStart(l, node, args[0], false);
        return .none;
    }
    if (starts(u8, name, "ms_va_")) {
        if (l.m.arch != .x86_64) return l.no(node, "this builtin on this processor");
        if (eql(u8, name, "ms_va_start") and args.len != 0) {
            try vaStart(l, node, args[0], true);
        } else if (eql(u8, name, "ms_va_copy") and args.len == 2) {
            try l.copy(try listOf(l, args[0], true), try listOf(l, args[1], true), 8);
        } else return l.no(node, name);
        return .none;
    }
    if (eql(u8, name, "va_copy")) {
        const size: u64 = switch (l.m.abi) {
            .sysv => 24,
            .aapcs64, .s390x => 32,
            .ppc32 => 12,
            else => l.word(),
        };
        try l.copy(try listOf(l, args[0], false), try listOf(l, args[1], false), size);
        return .none;
    }
    if (eql(u8, name, "va_arg")) return try vaArg(l, node, args[0], qt);

    // Bits.
    if (is(name, &.{ "bswap16", "bswap32", "bswap64" })) {
        const v = (try l.expr(args[0])).v;
        const t = l.f.typeOf(v);
        if (t == .i16) return .{ .v = try l.bin(.@"or", .i16, try l.binc(.shl, .i16, v, 8), try l.binc(.shr, .i16, v, 8)) };
        return .{ .v = try l.un(.bswap, t, v) };
    }
    if (starts(u8, name, "rotate")) {
        const v = (try l.expr(args[0])).v;
        const t = l.f.typeOf(v);
        const n = try l.toInt(try l.expr(args[1]), l.repOf(args[1].qt(l.tree)), .{ .ty = t, .bits = @intCast(t.bits()), .signed = false });
        const mask = t.bits() - 1;
        const a = try l.binc(.@"and", t, n, mask);
        const b = try l.binc(.@"and", t, try l.un(.neg, t, n), mask);
        const left = starts(u8, name, "rotateleft");
        return .{ .v = try l.bin(.@"or", t, try l.bin(if (left) .shl else .shr, t, v, a), try l.bin(if (left) .shr else .shl, t, v, b)) };
    }
    if (starts(u8, name, "clrsb")) {
        const v = (try l.expr(args[0])).v;
        const t = l.f.typeOf(v);
        // The bits like the sign: those of the number where they are zeros. One more makes sure of a 1.
        const y = try l.bin(.xor, t, v, try l.binc(.sar, t, v, t.bits() - 1));
        const z = try l.binc(.@"or", t, try l.binc(.shl, t, y, 1), 1);
        return try result(l, qt, try leading(l, t, z), t);
    }
    inline for (.{ "clz", "ctz", "popcount", "ffs", "parity" }, 0..) |base, which| if (stem(name, base)) {
        const rep = l.repOf(args[0].qt(l.tree));
        if (rep != .int) return l.no(node, "this builtin with more than 64 bits");
        const from = rep.int;
        const t: Ty = if (from.ty == .i64) .i64 else .i32;
        var v = (try l.expr(args[0])).v;
        // Narrow ones: extended with zeros whatever the sign says.
        if (from.ty.size() < 4) v = try l.conv(.zext, .i32, from.ty, v);
        if (from.bits < t.bits() and from.signed) v = try l.binc(.@"and", t, v, (@as(i64, 1) << @intCast(from.bits)) -% 1);
        if (which < 2 and args.len == 1) {
            l.at_node = node;
            try opt.ubsan.zeros(l, if (which == 0) .clz else .ctz, v);
        }
        const r = switch (which) {
            0 => try l.binc(.sub, t, try leading(l, t, v), t.bits() - from.bits),
            1 => try l.un(.ctz, t, v),
            2 => try ones(l, t, v),
            3 => try l.sel(t, try l.cmpc(.eq, t, v, 0), try l.con(t, 0), try l.binc(.add, t, try l.un(.ctz, t, v), 1)),
            else => try l.binc(.@"and", t, try ones(l, t, v), 1),
        };
        if (which < 2 and args.len > 1) {
            // clzg and ctzg say what 0 gives.
            const zero = try l.toInt(try l.expr(args[1]), l.repOf(args[1].qt(l.tree)), .{ .ty = t, .bits = @intCast(t.bits()), .signed = true });
            return try result(l, qt, try l.sel(t, try l.cmpc(.eq, t, v, 0), zero, r), t);
        }
        return try result(l, qt, r, t);
    };
    if (is(name, &.{ "align_up", "align_down", "is_aligned" })) {
        const v = try l.toInt(try l.expr(args[0]), l.repOf(args[0].qt(l.tree)), l.ptrInt());
        const a = try l.toInt(try l.expr(args[1]), l.repOf(args[1].qt(l.tree)), l.ptrInt());
        const t = l.ptr;
        const mask = try l.binc(.sub, t, a, 1);
        if (name[0] == 'i') return try result(l, qt, try l.cmpc(.eq, t, try l.bin(.@"and", t, v, mask), 0), .i8);
        const y = if (eql(u8, name, "align_up")) try l.bin(.add, t, v, mask) else v;
        return try result(l, qt, try l.bin(.@"and", t, y, try l.un(.not, t, mask)), t);
    }
    if (is(name, &.{ "abs", "labs", "llabs" })) {
        const v = (try l.expr(args[0])).v;
        const t = l.f.typeOf(v);
        return .{ .v = try l.sel(t, try l.cmpc(.slt, t, v, 0), try l.un(.neg, t, v), v) };
    }

    if (ends(u8, name, "_overflow")) return try overflow(l, node, x, name);
    if (starts(u8, name, "addc") or starts(u8, name, "subc")) {
        const a = (try l.expr(args[0])).v;
        const b = (try l.expr(args[1])).v;
        const in = (try l.expr(args[2])).v;
        const p = (try l.expr(args[3])).v;
        const t = l.f.typeOf(a);
        const up = name[0] == 'a';
        const o: ir.Op = if (up) .add else .sub;
        const s = try l.bin(o, t, a, b);
        const r = try l.bin(o, t, s, in);
        const c1 = if (up) try l.cmp(.ult, t, s, a) else try l.cmp(.ult, t, a, b);
        const c2 = if (up) try l.cmp(.ult, t, r, s) else try l.cmp(.ult, t, s, in);
        const c = try l.bin(.@"or", .i8, c1, c2);
        try l.store(t, .{ .p = p }, if (t == .i8) c else try l.conv(.zext, t, .i8, c), false);
        return .{ .v = r };
    }

    if (try floats(l, node, x, name)) |v| return v;

    if (is(name, &.{ "memcpy", "memmove", "memset", "memcpy_inline", "memset_inline" })) {
        const plain = if (starts(u8, name, "memset")) "memset" else if (starts(u8, name, "memcpy")) "memcpy" else "memmove";
        if (try simple(l, .{ .name = plain }, args)) |v| return if (l.repOf(qt) == .none) .none else v;
        if (plain.len != name.len) return try external(l, try std.fmt.allocPrint(l.arena, "__builtin_{s}", .{plain}), plain, x, args.len);
        return null;
    }
    return null;
}

/// GCC's numbers.
fn classify(l: *Lower, qt: QualType) i64 {
    return switch (qt.base(l.comp).type) {
        .void => 0,
        .pointer, .array, .func, .nullptr_t => 5,
        .float => 8,
        .complex => 9,
        .@"struct" => 12,
        .@"union" => 13,
        .atomic => |x| classify(l, x),
        else => 1,
    };
}

/// Zeros above the highest 1; for 0 anything.
pub fn leading(l: *Lower, t: Ty, v: V) Error!V {
    if (l.m.arch != .x86_64 or l.m.features.lzcnt) return l.un(.clz, t, v);
    const text = if (t == .i64) "\tbsrq %rcx, %rax\n\txorq $63, %rax\n" else "\tbsrl %ecx, %eax\n\txorl $31, %eax\n";
    return (try l.blob(text, &.{.{ v, Loc.gp(1) }}, .{ .ret = .{ .{ .ty = t, .loc = Loc.gp(0) }, .{} } }))[0];
}
pub fn ones(l: *Lower, t: Ty, v: V) Error!V {
    if (l.m.arch != .x86_64 or l.m.features.popcnt) return l.un(.popcnt, t, v);
    // Sums of 2, of 4 and of 8 bits next to each other; the product adds the bytes at the top.
    const pairs = try l.con(t, 0x5555_5555_5555_5555);
    const fours = try l.con(t, 0x3333_3333_3333_3333);
    const bytes = try l.con(t, 0x0f0f_0f0f_0f0f_0f0f);
    const a = try l.bin(.sub, t, v, try l.bin(.@"and", t, try l.binc(.shr, t, v, 1), pairs));
    const b = try l.bin(.add, t, try l.bin(.@"and", t, a, fours), try l.bin(.@"and", t, try l.binc(.shr, t, a, 2), fours));
    const c = try l.bin(.@"and", t, try l.bin(.add, t, b, try l.binc(.shr, t, b, 4)), bytes);
    return l.binc(.shr, t, try l.bin(.mul, t, c, try l.con(t, 0x0101_0101_0101_0101)), t.bits() - 8);
}

// Arithmetic that says when it does not fit.

fn overflow(l: *Lower, node: Node.Index, x: Node.BuiltinCall, name: []const u8) Error!Value {
    const op: std.meta.Tag(Node) = if (std.mem.find(u8, name, "add") != null) .add_expr else if (std.mem.find(u8, name, "sub") != null) .sub_expr else .mul_expr;
    const qa = x.args[0].qt(l.tree);
    const qb = x.args[1].qt(l.tree);
    const qr = x.args[2].qt(l.tree).childType(l.comp);
    const ra = l.repOf(qa);
    const rb = l.repOf(qb);
    const rr = l.repOf(qr);
    const a = try l.expr(x.args[0]);
    const b = try l.expr(x.args[1]);
    const p: Ref = .{ .p = (try l.expr(x.args[2])).v };
    var wrong: V = undefined;
    var value: Value = undefined;
    const same = ra == .int and std.meta.eql(ra, rb) and std.meta.eql(ra, rr);
    if (same and ra.int.ty.size() >= 4 and ra.int.bits == ra.int.ty.bits()) {
        const o: ir.Op = switch (op) {
            .add_expr => .add,
            .sub_expr => .sub,
            else => .mul,
        };
        const r = try l.bin(o, ra.int.ty, a.v, b.v);
        wrong = try l.overflows(op, ra.int, a.v, b.v, r);
        value = .{ .v = r };
    } else if (ra == .int and rb == .int and rr == .int and ra.int.bits <= 32 and rb.int.bits <= 32 and rr.int.bits <= 32) {
        // 64 bits hold every result. The largest product of two unsigned ones has the sign bit
        // set, but no result of 32 bits is that number.
        const wide: Lower.Int = .{ .ty = .i64, .bits = 64, .signed = true };
        const o: ir.Op = switch (op) {
            .add_expr => .add,
            .sub_expr => .sub,
            else => .mul,
        };
        const r = try l.bin(o, .i64, try l.toInt(a, ra, wide), try l.toInt(b, rb, wide));
        const cut = try l.toInt(.{ .v = r }, .{ .int = wide }, rr.int);
        wrong = try l.cmp(.ne, .i64, r, try l.toInt(.{ .v = cut }, rr, wide));
        value = .{ .v = cut };
    } else if (ra == .int and rb == .int and rr == .int) {
        // The same with 128 bits.
        const wide: Lower.Int = .{ .ty = .i64, .bits = 128, .signed = true };
        const w: Rep = .{ .wide = wide };
        const wa = (try l.convert(a, ra, w)).pair;
        const wb = (try l.convert(b, rb, w)).pair;
        const r = try l.wideArith(op, wide, wa, wb);
        const cut = try l.toInt(.{ .pair = r }, w, rr.int);
        const again = try l.convert(.{ .v = cut }, rr, w);
        wrong = try l.compare(.not_equal_expr, w, .{ .pair = r }, again);
        value = .{ .v = cut };
    } else if (ra == .wide and std.meta.eql(ra, rb) and std.meta.eql(ra, rr) and ra.wide.bits == 128 and op != .mul_expr) {
        const i = ra.wide;
        const r = try l.wideArith(op, i, a.pair, b.pair);
        if (i.signed) {
            const half: Lower.Int = .{ .ty = .i64, .bits = 64, .signed = true };
            wrong = try l.overflows(op, half, a.pair[1], b.pair[1], r[1]);
        } else wrong = if (op == .add_expr)
            try l.compare(.less_than_expr, ra, .{ .pair = r }, a)
        else
            try l.compare(.less_than_expr, ra, a, b);
        value = .{ .pair = r };
    } else if (ra == .wide and std.meta.eql(ra, rb) and std.meta.eql(ra, rr) and ra.wide.bits == 128) {
        wrong, value = try wideProduct(l, ra.wide, a.pair, b.pair);
    } else if ((ra == .int or ra == .wide) and (rb == .int or rb == .wide) and (rr == .int or rr == .wide)) {
        try l.write(qr, p, try mixed(l, node, op, .{ ra, rb, rr }, a, b, &wrong));
        return result(l, x.qt, wrong, .i8);
    } else return l.no(node, "overflow checks with these types");
    try l.write(qr, p, value);
    return result(l, x.qt, wrong, .i8);
}

/// Of 128 bits each, with or without a sign: whether it is wrong, and its lower 128 bits.
fn wideProduct(l: *Lower, i: Lower.Int, a0: [2]V, b0: [2]V) Error!struct { V, Value } {
    const t: Ty = .i64;
    const no_sign: Lower.Int = .{ .ty = t, .bits = 128, .signed = false };
    var a = a0;
    var b = b0;
    var minus: V = undefined;
    if (i.signed) {
        // The product of the numbers without their signs, and then its sign.
        minus = try l.cmpc(.slt, t, try l.bin(.xor, t, a[1], b[1]), 0);
        for ([_]*[2]V{ &a, &b }) |x| {
            const s = try l.binc(.sar, t, x[1], 63);
            x.* = try l.wideArith(.sub_expr, no_sign, .{ try l.bin(.xor, t, x[0], s), try l.bin(.xor, t, x[1], s) }, .{ s, s });
        }
    }
    // Of the four products of halves the one of both upper ones counts only for the overflow, and
    // the two in the middle may be no longer than 64 bits.
    const low: [2]V = .{ try l.bin(.mul, t, a[0], b[0]), try l.bin(.mulhu, t, a[0], b[0]) };
    var over = try l.bin(.@"and", .i8, try l.cmpc(.ne, t, a[1], 0), try l.cmpc(.ne, t, b[1], 0));
    over = try l.bin(.@"or", .i8, over, try l.cmpc(.ne, t, try l.bin(.mulhu, t, a[1], b[0]), 0));
    over = try l.bin(.@"or", .i8, over, try l.cmpc(.ne, t, try l.bin(.mulhu, t, a[0], b[1]), 0));
    const h1 = try l.bin(.add, t, low[1], try l.bin(.mul, t, a[1], b[0]));
    over = try l.bin(.@"or", .i8, over, try l.cmp(.ult, t, h1, low[1]));
    const h2 = try l.bin(.add, t, h1, try l.bin(.mul, t, a[0], b[1]));
    over = try l.bin(.@"or", .i8, over, try l.cmp(.ult, t, h2, h1));
    if (!i.signed) return .{ over, .{ .pair = .{ low[0], h2 } } };
    const s = try l.un(.neg, t, try l.conv(.zext, t, .i8, minus));
    const r = try l.wideArith(.sub_expr, no_sign, .{ try l.bin(.xor, t, low[0], s), try l.bin(.xor, t, h2, s) }, .{ s, s });
    // It has the sign it should have, or is 0.
    const other = try l.cmpc(.slt, t, try l.bin(.xor, t, r[1], s), 0);
    const some = try l.cmpc(.ne, t, try l.bin(.@"or", t, r[0], r[1]), 0);
    return .{ try l.bin(.@"or", .i8, over, try l.bin(.@"and", .i8, other, some)), .{ .pair = r } };
}

/// With types that differ, up to 128 bits: the sum or the product as if there were no end to it.
fn mixed(l: *Lower, node: Node.Index, op: std.meta.Tag(Node), reps: [3]Rep, a: Value, b: Value, wrong: *V) Error!Value {
    const t: Ty = .i64;
    const no_sign: Rep = .{ .wide = .{ .ty = t, .bits = 128, .signed = false } };
    // Each one as a number without a sign, and its sign.
    var x: [2][2]V = undefined;
    var minus: [2]V = undefined;
    for ([_]Value{ a, b }, reps[0..2], &x, &minus) |v, rep, *to, *m| {
        const i = switch (rep) {
            .int, .wide => |i| i,
            else => return l.no(node, "overflow checks with these types"),
        };
        const p = (try l.convert(v, rep, .{ .wide = .{ .ty = t, .bits = 128, .signed = i.signed } })).pair;
        if (!i.signed) {
            m.* = try l.con(t, 0);
            to.* = p;
            continue;
        }
        const s = try l.binc(.sar, t, p[1], 63);
        m.* = s;
        to.* = try l.wideArith(.sub_expr, no_sign.wide, .{ try l.bin(.xor, t, p[0], s), try l.bin(.xor, t, p[1], s) }, .{ s, s });
    }
    var over: V = undefined;
    var size: [2]V = undefined;
    var sign: V = undefined;
    if (op == .mul_expr) {
        const r = try wideProduct(l, no_sign.wide, x[0], x[1]);
        over = r[0];
        size = r[1].pair;
        sign = try l.bin(.xor, t, minus[0], minus[1]);
    } else {
        if (op == .sub_expr) minus[1] = try l.un(.not, t, minus[1]);
        // With one sign they add up; with two the smaller one goes from the larger one.
        const same = try l.cmp(.eq, t, minus[0], minus[1]);
        const sum = try l.wideArith(.add_expr, no_sign.wide, x[0], x[1]);
        const less = try l.compare(.less_than_expr, no_sign, .{ .pair = x[0] }, .{ .pair = x[1] });
        const d0 = try l.wideArith(.sub_expr, no_sign.wide, x[0], x[1]);
        const d1 = try l.wideArith(.sub_expr, no_sign.wide, x[1], x[0]);
        over = try l.bin(.@"and", .i8, same, try l.compare(.less_than_expr, no_sign, .{ .pair = sum }, .{ .pair = x[0] }));
        for (&size, 0..) |*to, k| to.* = try l.sel(t, same, sum[k], try l.sel(t, less, d1[k], d0[k]));
        sign = try l.sel(t, same, minus[0], try l.sel(t, less, minus[1], minus[0]));
    }
    // With its sign again, and cut to what the result can hold.
    const full = try l.wideArith(.sub_expr, no_sign.wide, .{ try l.bin(.xor, t, size[0], sign), try l.bin(.xor, t, size[1], sign) }, .{ sign, sign });
    const cut = try l.convert(.{ .pair = full }, no_sign, reps[2]);
    const signed = switch (reps[2]) {
        .int, .wide => |i| i.signed,
        else => return l.no(node, "overflow checks with these types"),
    };
    const back = (try l.convert(cut, reps[2], .{ .wide = .{ .ty = t, .bits = 128, .signed = signed } })).pair;
    const differs = try l.compare(.not_equal_expr, no_sign, .{ .pair = full }, .{ .pair = back });
    // The same 128 bits may still stand for the number with the other sign.
    const some = try l.cmpc(.ne, t, try l.bin(.@"or", t, size[0], size[1]), 0);
    const top = try l.cmpc(.slt, t, full[1], 0);
    const should = try l.bin(.@"and", .i8, some, try l.cmpc(.ne, t, sign, 0));
    const is_minus = if (signed) top else try l.con(.i8, 0);
    const other = try l.cmp(.ne, .i8, should, is_minus);
    wrong.* = try l.bin(.@"or", .i8, try l.bin(.@"or", .i8, over, differs), other);
    return cut;
}

// Floating point.

fn floatConstant(l: *Lower, rep: Rep, x: f128) Error!Value {
    var b: [16]u8 = @splat(0);
    if (std.math.isNan(x) and l.m.oldNan()) switch (rep) {
        .flt => |t| return .{ .v = try l.floatCon(t, @truncate(Module.quietNan(t.bits()))) },
        .quad => {
            std.mem.writeInt(u128, &b, Module.quietNan(128), .little);
            return .{ .at = .{ .p = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = try l.m.pooled(&b, 16) }) } };
        },
        else => {},
    };
    switch (rep) {
        .flt => |t| return .{ .v = try l.floatCon(t, if (t == .f32) @as(u32, @bitCast(@as(f32, @floatCast(x)))) else @bitCast(@as(f64, @floatCast(x)))) },
        .x87 => {
            std.mem.writeInt(u80, b[0..10], @bitCast(@as(f80, @floatCast(x))), .little);
            return .{ .at = .{ .p = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = try l.m.pooled80(b[0..10]) }) } };
        },
        .half => |k| {
            if (k == .ieee) return .{ .v = try l.con(.i16, @as(u16, @bitCast(@as(f16, @floatCast(x))))) };
            return .{ .v = try l.con(.i16, @as(u32, @bitCast(@as(f32, @floatCast(x)))) >> 16) };
        },
        .quad => std.mem.writeInt(u128, &b, @bitCast(x), .little),
        else => return error.Unsupported,
    }
    return .{ .at = .{ .p = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = try l.m.pooled(&b, 16) }) } };
}
/// The smallest number that is not subnormal.
fn smallest(rep: Rep) f128 {
    return switch (rep) {
        .flt => |t| if (t == .f32) std.math.floatMin(f32) else std.math.floatMin(f64),
        .half => |k| if (k == .ieee) std.math.floatMin(f16) else std.math.floatMin(f32),
        .x87 => std.math.floatMin(f80),
        else => std.math.floatMin(f128),
    };
}
pub fn magnitude(l: *Lower, rep: Rep, v: Value) Error!Value {
    switch (rep) {
        .flt => |t| return .{ .v = try l.un(.fabs, t, v.v) },
        .half => return .{ .v = try l.binc(.@"and", .i16, v.v, 0x7fff) },
        .x87, .quad => {
            const t = try l.temp(16, 16);
            try l.copy(t, v.at, l.longSize(rep));
            const top = Lower.at(t, signAt(l, rep));
            try l.store(.i8, top, try l.binc(.@"and", .i8, try l.load(.i8, top, false), 0x7f), false);
            return .{ .at = t };
        },
        else => return error.Unsupported,
    }
}
/// Where the sign of a long float is.
fn signAt(l: *const Lower, rep: Rep) i64 {
    return if (l.isBig()) 0 else if (rep == .x87) 9 else 15;
}
/// The byte with the sign.
fn signByte(l: *Lower, rep: Rep, v: Value) Error!V {
    switch (rep) {
        .flt => |t| {
            const i: Ty = .int(t.size());
            return l.conv(.trunc, .i8, i, try l.binc(.shr, i, try l.conv(.bitcast, i, t, v.v), t.bits() - 8));
        },
        .half => return l.conv(.trunc, .i8, .i16, try l.binc(.shr, .i16, v.v, 8)),
        .x87, .quad => return l.load(.i8, Lower.at(v.at, signAt(l, rep)), false),
        else => return error.Unsupported,
    }
}

fn floats(l: *Lower, node: Node.Index, x: Node.BuiltinCall, name: []const u8) Error!?Value {
    const args = x.args;
    const qt = x.qt;
    if (stem(name, "nans") or stem(name, "nan") or stem(name, "inf") or stem(name, "huge_val")) {
        const r = l.repOf(qt);
        if (!starts(u8, name, "nan")) return try floatConstant(l, r, std.math.inf(f128));
        if (!starts(u8, name, "nans") or name.len == 3) return try floatConstant(l, r, std.math.nan(f128));
        // Signaling: the bit below the exponent is 0 and another one is 1.
        if (l.m.oldNan()) switch (r) {
            .flt => |t| return .{ .v = try l.floatCon(t, if (t == .f32) 0x7fc0_0000 else 0x7ff8_0000_0000_0000) },
            .quad => return .{ .at = .{ .p = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = try l.m.pooled(&.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x80, 0xff, 0x7f }, 16) }) } },
            else => {},
        };
        switch (r) {
            .flt => |t| return .{ .v = try l.floatCon(t, if (t == .f32) 0x7fa0_0000 else 0x7ff4_0000_0000_0000) },
            .x87 => return .{ .at = .{ .p = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = try l.m.pooled80(&.{ 0, 0, 0, 0, 0, 0, 0, 0xa0, 0xff, 0x7f }) }) } },
            .half => |k| return .{ .v = try l.con(.i16, if (k == .ieee) 0x7d00 else 0x7fa0) },
            .quad => return .{ .at = .{ .p = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = try l.m.pooled(&.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x40, 0xff, 0x7f }, 16) }) } },
            else => return l.no(node, name),
        }
    }
    if (stem(name, "fabs")) {
        const r = l.repOf(qt);
        return try magnitude(l, r, try l.expr(args[0]));
    }
    if (stem(name, "copysign")) {
        const r = l.repOf(qt);
        const a = try l.expr(args[0]);
        const b = try l.expr(args[1]);
        switch (r) {
            .flt => |t| {
                const i: Ty = .int(t.size());
                const top = try l.con(i, @as(i64, std.math.minInt(i64)) >> @intCast(64 - t.bits()));
                const sign = try l.bin(.@"and", i, try l.conv(.bitcast, i, t, b.v), top);
                const rest = try l.bin(.@"and", i, try l.conv(.bitcast, i, t, a.v), try l.un(.not, i, top));
                return .{ .v = try l.conv(.bitcast, t, i, try l.bin(.@"or", i, rest, sign)) };
            },
            .half => {
                const m = try magnitude(l, r, a);
                return .{ .v = try l.bin(.@"or", .i16, m.v, try l.binc(.@"and", .i16, b.v, -0x8000)) };
            },
            .x87, .quad => {
                const m = (try magnitude(l, r, a)).at;
                const top = Lower.at(m, signAt(l, r));
                const sign = try l.binc(.@"and", .i8, try signByte(l, r, b), 0x80);
                try l.store(.i8, top, try l.bin(.@"or", .i8, try l.load(.i8, top, false), sign), false);
                return .{ .at = m };
            },
            else => return l.no(node, name),
        }
    }
    if (eql(u8, name, "complex")) {
        const c = l.complexOf(qt) orelse return l.no(node, name);
        const a = try l.expr(args[0]);
        return try l.join(c, a, try l.expr(args[1]));
    }
    if (stem(name, "signbit")) {
        const b = try signByte(l, l.repOf(args[0].qt(l.tree)), try l.expr(args[0]));
        return try result(l, qt, try l.binc(.shr, .i8, b, 7), .i8);
    }
    const one = is(name, &.{ "isnan", "isinf", "isfinite", "isnormal", "isinf_sign", "issubnormal", "iszero", "fpclassify", "isnanf", "isnanl", "isinff", "isinfl", "finite", "finitef", "finitel" });
    if (one) {
        const arg = args[args.len - 1];
        const r = l.repOf(arg.qt(l.tree));
        switch (r) {
            .flt, .x87, .quad, .half => {},
            else => return l.no(node, "this builtin with this type"),
        }
        const int_ = machine.int(l.m.arch);
        const v = try l.expr(arg);
        if (starts(u8, name, "isnan")) return try result(l, qt, try l.compare(.not_equal_expr, r, v, v), .i8);
        const m = try magnitude(l, r, v);
        const inf = try floatConstant(l, r, std.math.inf(f128));
        const infinite = try l.compare(.equal_expr, r, m, inf);
        if (eql(u8, name, "isinf_sign")) {
            const neg = try l.cmpc(.slt, .i8, try signByte(l, r, v), 0);
            const s = try l.sel(int_, neg, try l.con(int_, -1), try l.con(int_, 1));
            return .{ .v = try l.sel(int_, infinite, s, try l.con(int_, 0)) };
        }
        if (starts(u8, name, "isinf")) return try result(l, qt, infinite, .i8);
        const finite = try l.compare(.less_than_expr, r, m, inf);
        if (eql(u8, name, "isfinite") or starts(u8, name, "finite")) return try result(l, qt, finite, .i8);
        const zero = try l.compare(.equal_expr, r, m, try floatConstant(l, r, 0));
        if (eql(u8, name, "iszero")) return try result(l, qt, zero, .i8);
        const big = try l.compare(.greater_than_equal_expr, r, m, try floatConstant(l, r, smallest(r)));
        const normal = try l.bin(.@"and", .i8, big, finite);
        if (eql(u8, name, "isnormal")) return try result(l, qt, normal, .i8);
        if (eql(u8, name, "issubnormal")) {
            const small = try l.compare(.less_than_expr, r, m, try floatConstant(l, r, smallest(r)));
            return try result(l, qt, try l.bin(.@"and", .i8, small, try l.binc(.xor, .i8, zero, 1)), .i8);
        }
        // nan, infinite, normal, subnormal, zero, value
        if (args.len != 6) return l.no(node, name);
        var k: [5]V = undefined;
        for (&k, args[0..5]) |*to, n| to.* = (try l.expr(n)).v;
        const small = try l.sel(int_, zero, k[4], k[3]);
        const some = try l.sel(int_, normal, k[2], small);
        const known = try l.sel(int_, infinite, k[1], some);
        return .{ .v = try l.sel(int_, try l.compare(.not_equal_expr, r, v, v), k[0], known) };
    }
    if (is(name, &.{ "isgreater", "isgreaterequal", "isless", "islessequal", "islessgreater", "isunordered" })) {
        const r0 = l.repOf(args[0].qt(l.tree));
        const r1 = l.repOf(args[1].qt(l.tree));
        const r: Rep = if (r0 == .quad or r1 == .quad) .quad else if (r0 == .x87 or r1 == .x87) .x87 else .{ .flt = if (l.m.arch == .avr) .f32 else .f64 };
        const a = try l.convert(try l.expr(args[0]), r0, r);
        const b = try l.convert(try l.expr(args[1]), r1, r);
        const c = if (eql(u8, name, "isunordered"))
            try l.bin(.@"or", .i8, try l.compare(.not_equal_expr, r, a, a), try l.compare(.not_equal_expr, r, b, b))
        else if (eql(u8, name, "islessgreater"))
            try l.bin(.@"or", .i8, try l.compare(.less_than_expr, r, a, b), try l.compare(.greater_than_expr, r, a, b))
        else
            try l.compare(if (eql(u8, name, "isgreater")) .greater_than_expr else if (eql(u8, name, "isgreaterequal")) .greater_than_equal_expr else if (eql(u8, name, "isless")) .less_than_expr else .less_than_equal_expr, r, a, b);
        return try result(l, qt, c, .i8);
    }
    return null;
}

// Variable arguments.

/// `va_list` is an array of one struct.
fn isArray(abi: cabi.Abi) bool {
    return abi == .sysv or abi == .ppc32 or abi == .s390x;
}
/// Where the `va_list` is. It comes as an argument would: an array as a pointer, the others as
/// their value, of which the object is wanted. `ms`: `__builtin_ms_va_list`, one pointer.
fn listOf(l: *Lower, node0: Node.Index, ms: bool) Error!Ref {
    const array = isArray(l.m.abi) and !ms;
    var node = node0;
    while (true) switch (node.get(l.tree)) {
        .paren_expr => |x| node = x.operand,
        .cast => |c| switch (c.kind) {
            .no_op, .bitcast => node = c.operand,
            .array_to_pointer => return (try l.lval(c.operand)).ref,
            .lval_to_rval => {
                // System V: a parameter of this type is a pointer already.
                if (array) break;
                return (try l.lval(c.operand)).ref;
            },
            else => break,
        },
        else => break,
    };
    if (array and l.repOf(node.qt(l.tree)) == .int) return .{ .p = (try l.expr(node)).v };
    return (try l.lval(node)).ref;
}

fn vaStart(l: *Lower, node: Node.Index, list: Node.Index, ms: bool) Error!void {
    const va = l.va;
    if (!va.on) return l.no(node, "va_start in a function without variable arguments");
    const wanted: cabi.Abi = if (ms) .win64 else l.m.abi;
    if (l.abi != wanted) return l.no(node, "va_start with the calling convention of another system");
    const p = try listOf(l, list, ms);
    const stack = try l.vaStack();
    switch (l.abi) {
        .sysv => {
            try l.store(.i32, p, try l.con(.i32, 8 * @as(i64, va.gp)), false);
            try l.store(.i32, Lower.at(p, 4), try l.con(.i32, 48 + 16 * @as(i64, va.sse)), false);
            try l.store(.i64, Lower.at(p, 8), stack, false);
            try l.store(.i64, Lower.at(p, 16), (try l.slotRef(va.area)).p, false);
        },
        .aapcs64 => {
            const area = (try l.slotRef(va.area)).p;
            try l.store(.i64, p, stack, false);
            try l.store(.i64, Lower.at(p, 8), try l.binc(.add, .i64, area, 64), false);
            try l.store(.i64, Lower.at(p, 16), try l.binc(.add, .i64, area, 64 + 128), false);
            try l.store(.i32, Lower.at(p, 24), try l.con(.i32, -8 * (8 - @as(i64, @min(8, va.gp)))), false);
            // None of the others was stored where they may not be used.
            try l.store(.i32, Lower.at(p, 28), try l.con(.i32, if (l.m.o.general_only) 0 else -16 * (8 - @as(i64, @min(8, va.sse)))), false);
        },
        .ppc32 => {
            try l.store(.i8, p, try l.con(.i8, va.gp), false);
            try l.store(.i8, Lower.at(p, 1), try l.con(.i8, va.sse), false);
            try l.store(.i32, Lower.at(p, 4), stack, false);
            try l.store(.i32, Lower.at(p, 8), (try l.slotRef(va.area)).p, false);
        },
        .s390x => {
            // How many registers are used up, and where the caller has room for all of them.
            try l.store(.i64, p, try l.con(.i64, va.gp), false);
            try l.store(.i64, Lower.at(p, 8), try l.con(.i64, va.sse), false);
            try l.store(.i64, Lower.at(p, 16), stack, false);
            try l.store(.i64, Lower.at(p, 24), try l.add(.{ .op = .frame, .ty = .i64, .imm = 2 }), false);
        },
        else => try l.store(l.ptr, p, stack, false),
    }
}

fn vaArg(l: *Lower, node: Node.Index, list: Node.Index, qt: QualType) Error!Value {
    const t = try l.abiType(qt);
    if (!cabi.vectorInRow(l.m.abi, t)) return l.no(node, "va_arg for a vector of this kind on this processor");
    const pointer = list.qt(l.tree).get(l.comp, .pointer);
    const ms = l.m.abi == .sysv and pointer != null and !pointer.?.child.isInvalid() and pointer.?.child.sizeofOrNull(l.comp) == 1;
    const p = try listOf(l, list, ms);
    if (t.size == 0) return if (l.repOf(qt) == .none) .none else .{ .at = try l.temp(1, 1) };
    const abi: cabi.Abi = if (ms) .win64 else l.m.abi;
    var s = l.newState(abi, abi != .sysv and abi != .aapcs64);
    const pass = s.arg(t, abi != .apple_arm64);
    const plain = qt.unqualified();
    switch (abi) {
        .win64, .apple_arm64, .win_arm64 => {
            var cur = try l.load(.i64, p, false);
            const by_ref = pass.kind == .pointer;
            if (!by_ref and t.alignment > 8 and abi != .win64) cur = try l.binc(.@"and", .i64, try l.binc(.add, .i64, cur, 15), -16);
            const size = if (by_ref or abi == .win64) 8 else std.mem.alignForward(u32, t.size, 8);
            try l.store(.i64, p, try l.binc(.add, .i64, cur, size), false);
            if (by_ref) cur = try l.load(.i64, .{ .p = cur }, false);
            return private(l, plain, .{ .p = cur });
        },
        // One pointer over words, the first of which came in registers.
        else => {
            // AVR has no gaps between them.
            const wasm = machine.isWasm(l.m.arch);
            const w: u32 = if (l.m.arch == .avr) 1 else if (wasm) 4 else l.word();
            const by_ref = pass.kind == .pointer;
            var alignment: u32 = w;
            if (wasm) {
                // As `callWasm` puts it there.
                alignment = @max(4, if (by_ref) l.word() else t.alignment);
            } else if (l.m.arch == .x86) {
                for (t.leaves) |x| if (x.size == 16 and x.kind != .int) {
                    alignment = 16;
                };
            } else if (!by_ref and l.m.arch != .m68k and l.m.arch != .avr and l.m.arch != .sparc and t.alignment >= 2 * w and (abi != .elfv2 or t.aggregate)) alignment = 2 * w;
            var cur = try l.load(l.ptr, p, false);
            if (alignment > w) cur = try l.binc(.@"and", l.ptr, try l.binc(.add, l.ptr, cur, alignment - 1), -@as(i64, alignment));
            const size = if (by_ref) l.word() else std.mem.alignForward(u32, t.size, w);
            try l.store(l.ptr, p, try l.binc(.add, l.ptr, cur, size), false);
            if (by_ref) cur = try l.load(l.ptr, .{ .p = cur }, false);
            return private(l, plain, .{ .p = cur, .off = if (l.isBig() and !by_ref) cabi.State.inset(abi, t) else 0, .loose = if (l.m.arch == .sparc and !by_ref and t.size > w) 4 else 0 });
        },
        .s390x => {
            const by_ref = pass.kind == .pointer;
            const float = !by_ref and @as(Loc, @bitCast(pass.parts[0].loc)).kind == .sse;
            const inset: i64 = if (by_ref) 0 else cabi.State.inset(abi, t);
            const used = Lower.at(p, if (float) 8 else 0);
            const place = try l.newSlot(8, 8);
            const regs = try l.newBlock();
            const mem = try l.newBlock();
            const end = try l.newBlock();
            const k = try l.load(.i64, used, false);
            try l.branch(try l.cmpc(.ult, .i64, k, if (float) 4 else 5), regs, mem, 0);
            l.cur = regs;
            const area = try l.load(.i64, Lower.at(p, 24), false);
            const word = try l.bin(.add, .i64, area, try l.binc(.shl, .i64, k, 3));
            // A small float is at the beginning of its register, and of its place there.
            try l.store(.i64, try l.slotRef(place), try l.binc(.add, .i64, word, if (float) 128 else 16 + inset), false);
            try l.store(.i64, used, try l.binc(.add, .i64, k, 1), false);
            try l.enter(end);
            l.cur = mem;
            const next = try l.load(.i64, Lower.at(p, 16), false);
            try l.store(.i64, try l.slotRef(place), try l.binc(.add, .i64, next, inset), false);
            try l.store(.i64, Lower.at(p, 16), try l.binc(.add, .i64, next, 8), false);
            try l.enter(end);
            var from = try l.load(.i64, try l.slotRef(place), false);
            if (by_ref) from = try l.load(.i64, .{ .p = from }, false);
            return private(l, plain, .{ .p = from });
        },
        // How many registers are used up, and where all of them are.
        .ppc32 => {
            const by_ref = pass.kind == .pointer;
            const float = @as(Loc, @bitCast(pass.parts[0].loc)).kind == .sse;
            if (float and t.size != 8) return l.no(node, "this type of argument");
            const n: u32 = if (!float and !by_ref and t.size == 8) 2 else 1;
            const size: u32 = if (!by_ref and t.size == 8) 8 else 4;
            const used = Lower.at(p, if (float) 1 else 0);
            const place = try l.newSlot(4, 4);
            const regs = try l.newBlock();
            const mem = try l.newBlock();
            const end = try l.newBlock();
            var k = try l.conv(.zext, .i32, .i8, try l.load(.i8, used, false));
            if (n == 2) k = try l.binc(.@"and", .i32, try l.binc(.add, .i32, k, 1), -2);
            try l.branch(try l.cmpc(.ule, .i32, k, 8 - n), regs, mem, 0);
            l.cur = regs;
            const area = try l.load(.i32, Lower.at(p, 8), false);
            const off = try l.binc(.shl, .i32, k, if (float) 3 else 2);
            try l.store(.i32, try l.slotRef(place), try l.binc(.add, .i32, try l.bin(.add, .i32, area, off), if (float) 32 else 0), false);
            try l.store(.i8, used, try l.conv(.trunc, .i8, .i32, try l.binc(.add, .i32, k, n)), false);
            try l.enter(end);
            l.cur = mem;
            // A pair that did not fit leaves nothing for those behind it.
            try l.store(.i8, used, try l.con(.i8, 8), false);
            var next = try l.load(.i32, Lower.at(p, 4), false);
            if (size == 8) next = try l.binc(.@"and", .i32, try l.binc(.add, .i32, next, 7), -8);
            try l.store(.i32, try l.slotRef(place), next, false);
            try l.store(.i32, Lower.at(p, 4), try l.binc(.add, .i32, next, size), false);
            try l.enter(end);
            var from = try l.load(.i32, try l.slotRef(place), false);
            if (by_ref) from = try l.load(.i32, .{ .p = from }, false);
            return private(l, plain, .{ .p = from, .off = if (by_ref) 0 else cabi.State.inset(abi, t) });
        },
        .sysv => {
            var ng: u32 = 0;
            var nx: u32 = 0;
            if (pass.kind == .parts) for (pass.slice()) |part| {
                if (@as(Loc, @bitCast(part.loc)).kind == .gp) ng += 1 else nx += 1;
            };
            if (pass.kind != .parts) return private(l, plain, .{ .p = try overflowArea(l, Lower.at(p, 8), t) });
            const tmp = try l.newSlot(16, 16);
            const regs = try l.newBlock();
            const mem = try l.newBlock();
            const end = try l.newBlock();
            const gp = try l.load(.i32, p, false);
            const fp = try l.load(.i32, Lower.at(p, 4), false);
            var ok = try l.con(.i8, 1);
            if (ng != 0) ok = try l.cmpc(.ule, .i32, gp, 48 - 8 * @as(i64, ng));
            if (nx != 0) {
                const c = try l.cmpc(.ule, .i32, fp, 176 - 16 * @as(i64, nx));
                ok = if (ng != 0) try l.bin(.@"and", .i8, ok, c) else c;
            }
            try l.branch(ok, regs, mem, 0);
            l.cur = regs;
            const area = try l.load(.i64, Lower.at(p, 16), false);
            const g = try l.bin(.add, .i64, area, try l.conv(.zext, .i64, .i32, gp));
            const f = try l.bin(.add, .i64, area, try l.conv(.zext, .i64, .i32, fp));
            var ig: i64 = 0;
            var ix: i64 = 0;
            for (pass.slice()) |part| {
                const to = Lower.at(try l.slotRef(tmp), part.off);
                if (@as(Loc, @bitCast(part.loc)).kind == .gp) {
                    try l.store(.i64, to, try l.load(.i64, .{ .p = g, .off = 8 * ig }, false), false);
                    ig += 1;
                } else {
                    const ty: Ty = if (part.size == 16) .v2i64 else .i64;
                    try l.store(ty, to, try l.load(ty, .{ .p = f, .off = 16 * ix }, false), false);
                    ix += 1;
                }
            }
            if (ng != 0) try l.store(.i32, p, try l.binc(.add, .i32, gp, 8 * ig), false);
            if (nx != 0) try l.store(.i32, Lower.at(p, 4), try l.binc(.add, .i32, fp, 16 * ix), false);
            try l.enter(end);
            l.cur = mem;
            const from = try overflowArea(l, Lower.at(p, 8), t);
            try l.copy(try l.slotRef(tmp), .{ .p = from }, t.size);
            try l.enter(end);
            return l.read(plain, try l.slotRef(tmp));
        },
        .aapcs64 => {
            const by_ref = pass.kind == .pointer;
            if (pass.kind != .parts and !by_ref) return l.no(node, "this type of argument");
            const sse = @as(Loc, @bitCast(pass.parts[0].loc)).kind == .sse;
            const place = try l.newSlot(8, 8);
            const tmp = try l.newSlot(@max(16, t.size), 16);
            const offs = Lower.at(p, if (sse) 28 else 24);
            const maybe = try l.newBlock();
            const regs = try l.newBlock();
            const mem = try l.newBlock();
            const end = try l.newBlock();
            var off = try l.load(.i32, offs, false);
            try l.branch(try l.cmpc(.sge, .i32, off, 0), mem, maybe, 0);
            l.cur = maybe;
            if (!sse and !by_ref and t.alignment >= 16) off = try l.binc(.@"and", .i32, try l.binc(.add, .i32, off, 15), -16);
            const next = try l.binc(.add, .i32, off, if (sse) 16 * @as(i64, pass.n) else 8 * @as(i64, pass.n));
            try l.store(.i32, offs, next, false);
            try l.branch(try l.cmpc(.sgt, .i32, next, 0), mem, regs, 0);
            l.cur = regs;
            const top = try l.load(.i64, Lower.at(p, if (sse) 16 else 8), false);
            const at = try l.bin(.add, .i64, top, try l.conv(.sext, .i64, .i32, off));
            if (sse and pass.n > 1) {
                // Each in a register of its own.
                for (pass.slice(), 0..) |part, i| {
                    const ty: Ty = if (part.size == 16) .v2i64 else .int(part.size);
                    try l.store(ty, Lower.at(try l.slotRef(tmp), part.off), try l.load(ty, .{ .p = at, .off = 16 * @as(i64, @intCast(i)) }, false), false);
                }
                try l.store(.i64, try l.slotRef(place), (try l.slotRef(tmp)).p, false);
            } else try l.store(.i64, try l.slotRef(place), at, false);
            try l.enter(end);
            l.cur = mem;
            const st: cabi.Type = if (by_ref) .{ .size = 8, .alignment = 8, .leaves = &.{} } else t;
            try l.store(.i64, try l.slotRef(place), try overflowArea(l, p, st), false);
            try l.enter(end);
            var from = try l.load(.i64, try l.slotRef(place), false);
            if (by_ref) from = try l.load(.i64, .{ .p = from }, false);
            return private(l, plain, .{ .p = from });
        },
    }
}
/// The next argument on the stack, by the pointer at `p`, which moves on.
fn overflowArea(l: *Lower, p: Ref, t: cabi.Type) Error!V {
    var cur = try l.load(.i64, p, false);
    if (t.alignment > 8) cur = try l.binc(.@"and", .i64, try l.binc(.add, .i64, cur, 15), -16);
    try l.store(.i64, p, try l.binc(.add, .i64, cur, std.mem.alignForward(u32, t.size, 8)), false);
    return cur;
}
/// A record is copied: the memory it came in belongs to nobody for long.
fn private(l: *Lower, qt: QualType, r: Ref) Error!Value {
    if (!l.repOf(qt).isMem()) return l.read(qt, r);
    const t = try l.tempFor(qt);
    try l.copy(t, r, qt.sizeof(l.comp));
    return .{ .at = t };
}

// Atomics.

/// What a pointer argument points at, without _Atomic and qualifiers.
fn objectOf(l: *Lower, node: Node.Index) Error!QualType {
    const p = node.qt(l.tree).get(l.comp, .pointer) orelse return l.no(node, "an atomic operation on this type");
    return l.bare(p.child).unqualified();
}
fn sizeType(l: *Lower, node: Node.Index, qt: QualType) Error!Ty {
    const n = qt.sizeofOrNull(l.comp) orelse 0;
    return switch (n) {
        1, 2, 4, 8 => .int(@intCast(n)),
        else => l.no(node, "atomic operations on objects of this size"),
    };
}
/// An argument as the bits of the object's type.
fn operand(l: *Lower, node: Node.Index, qt: QualType, t: Ty) Error!V {
    const from = l.repOf(node.qt(l.tree));
    const to = l.repOf(qt);
    var v = try l.expr(node);
    if (!(from == .mem and to == .mem)) v = try l.convert(v, from, to);
    return l.toBits(qt, t, v);
}

pub const Rmw = enum { swap, add, sub, @"and", @"or", xor, nand, smax, smin, umax, umin, fadd, fsub };

fn combine(l: *Lower, op: Rmw, t: Ty, a: V, b: V) Error!V {
    return switch (op) {
        .swap => b,
        .add => l.bin(.add, t, a, b),
        .sub => l.bin(.sub, t, a, b),
        .@"and" => l.bin(.@"and", t, a, b),
        .@"or" => l.bin(.@"or", t, a, b),
        .xor => l.bin(.xor, t, a, b),
        .nand => l.un(.not, t, try l.bin(.@"and", t, a, b)),
        .smax => l.sel(t, try l.cmp(.sgt, t, a, b), a, b),
        .smin => l.sel(t, try l.cmp(.slt, t, a, b), a, b),
        .umax => l.sel(t, try l.cmp(.ugt, t, a, b), a, b),
        .umin => l.sel(t, try l.cmp(.ult, t, a, b), a, b),
        .fadd, .fsub => {
            const f: Ty = if (t == .i32) .f32 else if (t == .i64) .f64 else return error.Unsupported;
            const r = try l.bin(if (op == .fadd) .fadd else .fsub, f, try l.conv(.bitcast, f, t, a), try l.conv(.bitcast, f, t, b));
            return l.conv(.bitcast, t, f, r);
        },
    };
}
/// Gives the old value.
pub fn modify(l: *Lower, op: Rmw, t: Ty, p: V, v: V) Error!V {
    switch (op) {
        .swap => return l.add(.{ .op = .swap, .ty = t, .a = p, .c = v, .flags = .{ .ordered = true } }),
        .add => return l.add(.{ .op = .fetchadd, .ty = t, .a = p, .c = v, .flags = .{ .ordered = true } }),
        .sub => return l.add(.{ .op = .fetchadd, .ty = t, .a = p, .c = try l.un(.neg, t, v), .flags = .{ .ordered = true } }),
        else => {},
    }
    const slot = try l.newSlot(8, 8);
    try l.store(t, try l.slotRef(slot), try l.atomicLoadBits(t, .{ .p = p }), false);
    const head = try l.newBlock();
    const end = try l.newBlock();
    try l.enter(head);
    const old = try l.load(t, try l.slotRef(slot), false);
    const new = try combine(l, op, t, old, v);
    const was = try l.add(.{ .op = .cas, .ty = t, .a = p, .b = new, .c = old, .flags = .{ .ordered = true } });
    try l.store(t, try l.slotRef(slot), was, false);
    try l.branch(try l.cmp(.eq, t, was, old), end, head, 2);
    l.cur = end;
    return l.load(t, try l.slotRef(slot), false);
}
fn operation(rep: Rep, name: []const u8) ?Rmw {
    if (rep == .flt) return if (eql(u8, name, "add")) .fadd else if (eql(u8, name, "sub")) .fsub else null;
    if (rep != .int) return null;
    inline for (.{ "add", "sub", "and", "or", "xor", "nand", "umax", "umin" }) |x| if (eql(u8, name, x)) return @field(Rmw, x);
    if (eql(u8, name, "max")) return if (rep.int.signed) .smax else .umax;
    if (eql(u8, name, "min")) return if (rep.int.signed) .smin else .umin;
    return null;
}

/// Compares with `*expected`, stores there what was found if it is something else.
fn exchangeIf(l: *Lower, t: Ty, p: V, expected: V, new: V) Error!V {
    const want = try l.load(t, .{ .p = expected }, false);
    const was = try l.add(.{ .op = .cas, .ty = t, .a = p, .b = new, .c = want, .flags = .{ .ordered = true } });
    const ok = try l.cmp(.eq, t, was, want);
    const differs = try l.newBlock();
    const end = try l.newBlock();
    try l.branch(ok, end, differs, 0);
    l.cur = differs;
    try l.store(t, .{ .p = expected }, was, false);
    try l.enter(end);
    return ok;
}

fn atomic(l: *Lower, node: Node.Index, x: Node.BuiltinCall, name: []const u8) Error!Value {
    const args = x.args;
    const qt = x.qt;
    if (is(name, &.{ "__sync_synchronize", "__atomic_thread_fence", "__c11_atomic_thread_fence", "__atomic_signal_fence", "__c11_atomic_signal_fence" })) {
        try effects(l, args);
        _ = try l.add(.{ .op = .fence, .imm = if (std.mem.find(u8, name, "signal") == null) 1 else 0 });
        return .none;
    }
    if (ends(u8, name, "_lock_free")) {
        const n = l.intConst(args[0]) orelse return l.no(node, "a size that is not constant");
        // Without an instruction for it the library has locks.
        if (l.m.arch == .sparc and l.m.sparc.model == .v8 and !l.m.sparc.leon) return number(l, qt, 0);
        // With registers of 32 bits only x86 has an instruction for twice as many.
        return number(l, qt, @intFromBool(n == 1 or n == 2 or n == 4 or (n == 8 and (l.ptr == .i64 or l.m.arch == .x86 or machine.isWasm(l.m.arch)))));
    }
    if (args.len == 0) return l.no(node, name);

    if (std.mem.cutPrefix(u8, name, "__sync_")) |whole| {
        // The names with a size do the same: the pointer knows it.
        var base = whole;
        for ([_][]const u8{ "_1", "_2", "_4", "_8", "_16" }) |s| if (ends(u8, whole, s)) {
            base = whole[0 .. whole.len - s.len];
        };
        const obj = try objectOf(l, args[0]);
        if (big_atomics.needed(l, obj)) return big_atomics.builtin(l, node, name, base, true, x, obj);
        const t = try sizeType(l, args[0], obj);
        const p = (try l.expr(args[0])).v;
        if (eql(u8, base, "lock_release")) {
            try l.atomicStoreBits(t, .{ .p = p }, try l.con(t, 0), false);
            return .none;
        }
        if (args.len < 2) return l.no(node, name);
        const v = try operand(l, args[1], obj, t);
        if (is(base, &.{ "lock_test_and_set", "swap" })) return l.fromBits(obj, t, try modify(l, .swap, t, p, v));
        if (is(base, &.{ "bool_compare_and_swap", "val_compare_and_swap" })) {
            if (args.len < 3) return l.no(node, name);
            const new = try operand(l, args[2], obj, t);
            const was = try l.add(.{ .op = .cas, .ty = t, .a = p, .b = new, .c = v, .flags = .{ .ordered = true } });
            if (base[0] == 'b') return result(l, qt, try l.cmp(.eq, t, was, v), .i8);
            return l.fromBits(obj, t, was);
        }
        return fetch(l, node, name, base, t, obj, p, v);
    }

    const c11 = starts(u8, name, "__c11_atomic_");
    const base = name[if (c11) "__c11_atomic_".len else "__atomic_".len..];
    if (is(base, &.{ "test_and_set", "clear" })) {
        const p = (try l.expr(args[0])).v;
        if (base[0] == 'c') {
            try l.atomicStoreBits(.i8, .{ .p = p }, try l.con(.i8, 0), true);
            return .none;
        }
        return result(l, qt, try l.cmpc(.ne, .i8, try modify(l, .swap, .i8, p, try l.con(.i8, 1)), 0), .i8);
    }
    const obj = try objectOf(l, args[0]);
    if (big_atomics.needed(l, obj)) return big_atomics.builtin(l, node, name, base, false, x, obj);
    const t = try sizeType(l, args[0], obj);
    const p = (try l.expr(args[0])).v;
    if (eql(u8, base, "init")) {
        try l.store(t, .{ .p = p }, try operand(l, args[1], obj, t), false);
        return .none;
    }
    if (eql(u8, base, "load_n") or (c11 and eql(u8, base, "load"))) return l.fromBits(obj, t, try l.atomicLoadBits(t, .{ .p = p }));
    if (args.len < 2) return l.no(node, name);
    if (eql(u8, base, "load")) {
        const to = (try l.expr(args[1])).v;
        try l.store(t, .{ .p = to }, try l.atomicLoadBits(t, .{ .p = p }), false);
        return .none;
    }
    if (eql(u8, base, "store_n") or (c11 and eql(u8, base, "store"))) {
        // Relaxed and release (0 and 3) need no fence behind them.
        const order = if (args.len > 2) l.intConst(args[2]) orelse 5 else 5;
        try l.atomicStoreBits(t, .{ .p = p }, try operand(l, args[1], obj, t), order != 0 and order != 3);
        return .none;
    }
    if (eql(u8, base, "store")) {
        const from = (try l.expr(args[1])).v;
        try l.atomicStoreBits(t, .{ .p = p }, try l.load(t, .{ .p = from }, false), true);
        return .none;
    }
    if (eql(u8, base, "exchange_n") or (c11 and eql(u8, base, "exchange"))) {
        return l.fromBits(obj, t, try modify(l, .swap, t, p, try operand(l, args[1], obj, t)));
    }
    if (eql(u8, base, "exchange") and args.len >= 3) {
        const from = (try l.expr(args[1])).v;
        const to = (try l.expr(args[2])).v;
        try l.store(t, .{ .p = to }, try modify(l, .swap, t, p, try l.load(t, .{ .p = from }, false)), false);
        return .none;
    }
    if (starts(u8, base, "compare_exchange") and args.len >= 3) {
        const expected = (try l.expr(args[1])).v;
        const new = if (c11 or ends(u8, base, "_n")) try operand(l, args[2], obj, t) else try l.load(t, .{ .p = (try l.expr(args[2])).v }, false);
        return result(l, qt, try exchangeIf(l, t, p, expected, new), .i8);
    }
    if (l.repOf(obj) != .int and l.repOf(obj) != .flt) return l.no(node, "atomic arithmetic on this type");
    var v: V = undefined;
    if (obj.get(l.comp, .pointer)) |ptr| {
        v = try l.toInt(try l.expr(args[1]), l.repOf(args[1].qt(l.tree)), l.ptrDiff());
        // C11 counts objects, GCC bytes.
        if (c11) v = try l.bin(.mul, l.ptr, v, try l.sizeOf(ptr.child));
    } else v = try operand(l, args[1], obj, t);
    return fetch(l, node, name, base, t, obj, p, v);
}

/// `fetch_and_add`, `fetch_add` (the old value) and `add_and_fetch`, `add_fetch` (the new one).
fn fetch(l: *Lower, node: Node.Index, name: []const u8, base: []const u8, t: Ty, obj: QualType, p: V, v: V) Error!Value {
    if (std.mem.cutPrefix(u8, base, "fetch_and_") orelse std.mem.cutPrefix(u8, base, "fetch_")) |what| {
        // `fetch_and` itself was cut from `fetch_and_and` only where another word follows.
        const op = operation(l.repOf(obj), what) orelse return l.no(node, name);
        return l.fromBits(obj, t, try modify(l, op, t, p, v));
    }
    if (std.mem.cutSuffix(u8, base, "_and_fetch") orelse std.mem.cutSuffix(u8, base, "_fetch")) |what| {
        const op = operation(l.repOf(obj), what) orelse return l.no(node, name);
        return l.fromBits(obj, t, try combine(l, op, t, try modify(l, op, t, p, v), v));
    }
    return l.no(node, name);
}
