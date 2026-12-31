//! The bytes of a variable with static storage, and the addresses in them.

const std = @import("std");
const aro = @import("aro");
const Tree = aro.Tree;
const Node = Tree.Node;
const QualType = aro.QualType;
const Module = @import("Module.sig");
const machine = @import("machine.sig");
const recipes = @import("recipes.sig");
const Error = Module.Error;

const Data = @This();

m: *Module,
bytes: std.ArrayList(u8) = .empty,
/// Sorted by place when written.
relocs: std.ArrayList(Reloc) = .empty,

const Reloc = struct { off: u64, size: u8, name: []const u8, addend: i64 };

/// An address known when the program is linked; `name` is null for a plain number.
pub const Address = struct { name: ?[]const u8, off: i64 };

pub fn deinit(d: *Data) void {
    d.bytes.deinit(d.m.gpa);
    d.relocs.deinit(d.m.gpa);
}

pub fn isZero(d: *const Data) bool {
    return d.relocs.items.len == 0 and std.mem.allEqual(u8, d.bytes.items, 0);
}

pub fn build(d: *Data, qt: QualType, init: ?Node.Index) Error!void {
    const size = qt.sizeofOrNull(d.m.comp) orelse return error.Unsupported;
    const n = std.math.cast(u32, size) orelse return error.Unsupported;
    try d.bytes.appendNTimes(d.m.gpa, 0, n);
    if (init) |x| try d.put(0, qt, x);
}

pub fn write(d: *Data) Error!void {
    std.mem.sort(Reloc, d.relocs.items, {}, struct {
        fn before(_: void, a: Reloc, b: Reloc) bool {
            return a.off < b.off;
        }
    }.before);
    var at: usize = 0;
    for (d.relocs.items) |r| {
        try d.m.writeBytes(d.bytes.items[at..@intCast(r.off)]);
        const name = try d.m.quoted(r.name);
        const what = switch (r.size) {
            2 => ".word",
            4 => ".long",
            else => ".quad",
        };
        if (d.m.isCode(r.name)) {
            if (r.addend != 0) return error.Unsupported;
            try d.m.print("\t{s} gs({s})\n", .{ what, name });
            at = @intCast(r.off + r.size);
            continue;
        }
        if (r.addend == 0) try d.m.print("\t{s} {s}\n", .{ what, name }) else try d.m.print("\t{s} {s}{s}{d}\n", .{ what, name, if (r.addend > 0) "+" else "", r.addend });
        at = @intCast(r.off + r.size);
    }
    try d.m.writeBytes(d.bytes.items[at..]);
}

fn no(d: *Data, node: Node.Index) Error {
    return d.m.fail(node.tok(d.m.tree), "this initializer is not a constant the compiler can compute", .{});
}

/// Room for a flexible array member, which `sizeof` does not count.
fn room(d: *Data, end: u64) Error!void {
    if (end > d.bytes.items.len) try d.bytes.appendNTimes(d.m.gpa, 0, std.math.cast(usize, end - d.bytes.items.len) orelse return error.Unsupported);
}

fn put(d: *Data, off: u64, qt: QualType, node: Node.Index) Error!void {
    const m = d.m;
    const comp = m.comp;
    switch (node.get(m.tree)) {
        // The value may be known here only.
        .paren_expr => |x| if (m.tree.value_map.get(node) == null) return d.put(off, qt, x.operand),
        .generic_expr => |x| return d.put(off, qt, x.chosen),
        .generic_association_expr => |x| return d.put(off, qt, x.expr),
        .generic_default_expr => |x| return d.put(off, qt, x.expr),
        .default_init_expr => return,
        .compound_literal_expr => |x| return d.put(off, qt, x.initializer),
        .array_filler_expr => return,
        .array_init_expr => |x| {
            const elem = x.container_qt.childType(comp);
            // One bit for each.
            if (x.container_qt.is(comp, .vector) and elem.is(comp, .bool)) return d.no(node);
            const size = elem.sizeof(comp);
            var at = off;
            for (x.items) |i| {
                switch (i.get(m.tree)) {
                    .array_filler_expr => |f| {
                        at += f.count * size;
                        continue;
                    },
                    else => {},
                }
                try d.room(at + size);
                try d.put(at, elem, i);
                at += size;
            }
            return;
        },
        .struct_init_expr => |x| {
            const r = x.container_qt.getRecord(comp) orelse return d.no(node);
            // One item for every field, also for those without a name.
            for (x.items, r.fields) |i, f| try d.field(off, f, i);
            return;
        },
        .union_init_expr => |x| {
            const r = x.union_qt.getRecord(comp) orelse return d.no(node);
            if (x.initializer) |i| try d.field(off, r.fields[x.field_index], i);
            return;
        },
        .cast => |c| switch (c.kind) {
            .no_op, .bitcast, .non_atomic_to_atomic, .atomic_to_non_atomic => {
                if (m.tree.value_map.get(node) == null) if (qt.scalarKind(comp) == .none) return d.put(off, c.operand.qt(m.tree), c.operand);
            },
            .lval_to_rval => if (m.tree.value_map.get(node) == null) switch (strip(m, c.operand).get(m.tree)) {
                // A constant object as another one's value: GCC takes it.
                .compound_literal_expr => |x| return d.put(off, qt, x.initializer),
                .decl_ref_expr => |x| if (x.decl.get(m.tree) == .variable) if (x.decl.get(m.tree).variable.initializer) |i| {
                    if (m.isConst(x.qt)) return d.put(off, qt, i);
                },
                else => {},
            },
            .union_cast => return d.put(off, c.operand.qt(m.tree), c.operand),
            else => {},
        },
        .string_literal_expr => {
            // An array made from a string: cut to its size, or filled with zeros.
            const s = (try m.literal(node)) orelse return d.no(node);
            const have = if (qt.sizeofOrNull(comp)) |n| @min(n, s.len) else s.len;
            const len: usize = @intCast(have);
            try d.room(off + len);
            @memcpy(d.bytes.items[@intCast(off)..][0..len], s[0..len]);
            return;
        },
        else => {},
    }
    if (m.tree.value_map.get(node)) |v| if (try m.scalarBytes(v, qt, node)) |b0| {
        var b = b0;
        m.inMemory(&b, qt);
        try d.room(off + b.len);
        @memcpy(d.bytes.items[@intCast(off)..][0..b.len], b.slice());
        return;
    };
    const a = (try address(m, node)) orelse return d.no(node);
    const size: usize = @intCast(qt.sizeof(comp));
    try d.room(off + size);
    if (a.name) |name| {
        if (size != machine.word(m.arch) and size != 4) return d.no(node);
        return d.relocs.append(m.gpa, .{ .off = off, .size = @intCast(size), .name = name, .addend = a.off });
    }
    var buf: [8]u8 = undefined;
    if (size > 8) return d.no(node);
    const big = m.arch.isBig();
    std.mem.writeInt(i64, &buf, a.off, if (big) .big else .little);
    @memcpy(d.bytes.items[@intCast(off)..][0..size], if (big) buf[8 - size ..] else buf[0..size]);
}

fn field(d: *Data, base: u64, f: aro.Type.Record.Field, node: Node.Index) Error!void {
    const m = d.m;
    // Its place may not exist: a bit-field without a name.
    if (node.get(m.tree) == .default_init_expr) return;
    const width = f.bit_width.unpack() orelse return d.put(base + f.layout.offset_bits / 8, f.qt, node);
    const v = m.tree.value_map.get(node) orelse return d.no(node);
    const b = (try m.scalarBytes(v, f.qt, node)) orelse return d.no(node);
    const at = base * 8 + f.layout.offset_bits;
    try d.room((at + width + 7) / 8);
    const big = m.arch.isBig();
    for (0..width) |i| {
        const bit = (b.bytes[i / 8] >> @intCast(i % 8)) & 1;
        // The first bit of a byte is its highest one there, and of a number too.
        const to = if (big) at + width - 1 - i else at + i;
        const p = &d.bytes.items[@intCast(to / 8)];
        const mask = @as(u8, 1) << @intCast(if (big) 7 - to % 8 else to % 8);
        p.* = if (bit != 0) p.* | mask else p.* & ~mask;
    }
}

/// Without parentheses, casts that change nothing, and the like.
fn strip(m: *const Module, node0: Node.Index) Node.Index {
    var node = node0;
    while (true) switch (node.get(m.tree)) {
        .paren_expr => |x| node = x.operand,
        .generic_expr => |x| node = x.chosen,
        .generic_association_expr => |x| node = x.expr,
        .generic_default_expr => |x| node = x.expr,
        else => return node,
    };
}

fn intOf(m: *Module, node: Node.Index) ?i64 {
    const v = m.tree.value_map.get(node) orelse return null;
    if (v.toInt(i64, m.comp)) |x| return x;
    if (v.toInt(u64, m.comp)) |x| return @bitCast(x);
    if (!v.is(.pointer, m.comp) and !v.is(.bytes, m.comp) and v.isZero(m.comp)) return 0;
    return null;
}

/// The value of an expression that is an address, or null.
pub fn address(m: *Module, node: Node.Index) Error!?Address {
    const comp = m.comp;
    if (intOf(m, node)) |x| return .{ .name = null, .off = x };
    switch (node.get(m.tree)) {
        .paren_expr => |x| return address(m, x.operand),
        .generic_expr => |x| return address(m, x.chosen),
        .generic_association_expr => |x| return address(m, x.expr),
        .generic_default_expr => |x| return address(m, x.expr),
        .builtin_choose_expr, .cond_expr => |x| {
            const c = m.tree.value_map.get(x.cond) orelse return null;
            return address(m, if (c.toBool(comp)) x.then_expr else x.else_expr);
        },
        .cast => |c| switch (c.kind) {
            .no_op, .bitcast, .pointer_to_int, .int_to_pointer, .null_to_pointer, .non_atomic_to_atomic, .atomic_to_non_atomic => {
                const a = (try address(m, c.operand)) orelse return null;
                if (a.name != null and c.qt.sizeof(comp) < machine.word(m.arch)) return null;
                return a;
            },
            .int_cast => {
                const a = (try address(m, c.operand)) orelse return null;
                return if (a.name == null or c.qt.sizeof(comp) == machine.word(m.arch)) a else null;
            },
            .array_to_pointer, .function_to_pointer => return place(m, c.operand),
            else => return null,
        },
        .addr_of_expr => |x| return place(m, x.operand),
        .add_expr => |b| {
            const l = (try address(m, b.lhs)) orelse return null;
            const r = (try address(m, b.rhs)) orelse return null;
            if (l.name != null and r.name != null) return null;
            const lp = b.lhs.qt(m.tree).get(comp, .pointer);
            const rp = b.rhs.qt(m.tree).get(comp, .pointer);
            const lo = if (rp) |p| l.off *% unitSize(m, p.child) else l.off;
            const ro = if (lp) |p| r.off *% unitSize(m, p.child) else r.off;
            return .{ .name = l.name orelse r.name, .off = lo +% ro };
        },
        .sub_expr => |b| {
            const l = (try address(m, b.lhs)) orelse return null;
            const r = (try address(m, b.rhs)) orelse return null;
            const lp = b.lhs.qt(m.tree).get(comp, .pointer);
            if (b.rhs.qt(m.tree).get(comp, .pointer) != null) {
                // Two places in one object.
                const same = if (l.name) |x| (if (r.name) |y| std.mem.eql(u8, x, y) else false) else r.name == null;
                if (!same) return null;
                const n = unitSize(m, lp.?.child);
                return if (n == 0) null else .{ .name = null, .off = @divTrunc(l.off -% r.off, n) };
            }
            if (r.name != null) return null;
            return .{ .name = l.name, .off = l.off -% (if (lp) |p| r.off *% unitSize(m, p.child) else r.off) };
        },
        // A number that only a computed goto understands.
        .addr_of_label => |x| return .{ .name = null, .off = m.labelNumber(x.label_tok, m.tree.tokSlice(x.label_tok)) orelse return null },
        // A function or array named without the cast.
        .decl_ref_expr => |x| if (x.qt.is(comp, .func) or x.qt.is(comp, .array)) return place(m, node),
        .string_literal_expr => return place(m, node),
        else => {},
    }
    return null;
}
fn unitSize(m: *Module, qt: QualType) i64 {
    // `void` and functions count as 1.
    return @intCast(qt.sizeofOrNull(m.comp) orelse 1);
}

/// The address of an lvalue.
fn place(m: *Module, node: Node.Index) Error!?Address {
    const comp = m.comp;
    switch (node.get(m.tree)) {
        .paren_expr => |x| return place(m, x.operand),
        .generic_expr => |x| return place(m, x.chosen),
        .generic_association_expr => |x| return place(m, x.expr),
        .generic_default_expr => |x| return place(m, x.expr),
        .builtin_choose_expr => |x| {
            const c = m.tree.value_map.get(x.cond) orelse return null;
            return place(m, if (c.toBool(m.comp)) x.then_expr else x.else_expr);
        },
        .decl_ref_expr => |x| switch (x.decl.get(m.tree)) {
            .function => return named(m, (try m.globalOf(x.decl)) orelse return null),
            .variable => |v| {
                if (try m.globalOf(x.decl)) |g| {
                    if (g.thread_local) return null;
                    return named(m, g);
                }
                if (v.storage_class != .static) return null;
                const s = try m.staticOf(x.decl, m.tree.tokSlice(v.name_tok), v.qt, v.initializer, v.thread_local);
                return .{ .name = s.link, .off = 0 };
            },
            else => return null,
        },
        .string_literal_expr => {
            const s = try m.string(node);
            return .{ .name = m.syms.items[s].text, .off = 0 };
        },
        .compound_literal_expr => |x| {
            const s = try m.staticOf(node, "__compoundliteral", x.qt, x.initializer, false);
            return .{ .name = s.link, .off = 0 };
        },
        .member_access_expr => |x| {
            const a = (try place(m, x.base)) orelse return null;
            return member(m, a, x.base.qt(m.tree), x.member_index);
        },
        .member_access_ptr_expr => |x| {
            const a = (try address(m, x.base)) orelse return null;
            return member(m, a, x.base.qt(m.tree).childType(comp), x.member_index);
        },
        .array_access_expr => |x| {
            // Either operand may be the pointer.
            const swap = x.base.qt(m.tree).get(comp, .pointer) == null;
            const b = (try address(m, if (swap) x.index else x.base)) orelse return null;
            const i = intOf(m, if (swap) x.base else x.index) orelse return null;
            return .{ .name = b.name, .off = b.off +% i *% unitSize(m, x.qt) };
        },
        .deref_expr => |x| return address(m, x.operand),
        .cast => |c| switch (c.kind) {
            .no_op, .bitcast => return place(m, c.operand),
            else => return null,
        },
        .real_expr => |x| return place(m, x.operand),
        else => return null,
    }
}
fn named(m: *Module, g: *Module.Global) Error!?Address {
    if (recipes.of(g) != null) return m.fail(g.tok, "'{s}' has no address: it is no function but instructions", .{g.name});
    try m.need(g);
    return .{ .name = if (g.weakref) |x| try m.linkName(x) else g.link, .off = 0 };
}
fn member(m: *Module, a: Address, qt: QualType, index: u32) ?Address {
    const r = qt.getRecord(m.comp) orelse return null;
    if (r.fields[index].bit_width.unpack() != null) return null;
    return .{ .name = a.name, .off = a.off + @as(i64, @intCast(r.fields[index].layout.offset_bits / 8)) };
}
