//! From the settled trees of zpm's C front end to ctree.sig. The front end has to be run with
//! `features.Options.keep`: then `Unit.kept` has the names of typedefs, the order of declarations
//! and what expressions were before they were settled.
//!
//! Bodies of functions, values of variables and members of structs are read from a list after
//! everything that names them, so that no chain of names makes the stack deep.

const std = @import("std");
const Allocator = std.mem.Allocator;
const cxx = @import("sig_cxx");
const ctree = @import("ctree.sig");

const none = cxx.base.none;
const Unit = cxx.unit.Unit;
const Item = cxx.kept.Item;
const Source = cxx.unit.Tree;
const CastKind = cxx.unit.CastKind;
const Kind = cxx.lex.Kind;
const Type = cxx.types.Type;
const QualType = ctree.QualType;
const Node = ctree.Node;
const Index = Node.Index;
const TokenIndex = ctree.TokenIndex;
const Value = ctree.Value;

pub const Error = error{ OutOfMemory, NoSpace };

/// Fills `tree`. All of it is in `arena`, the names in the memory of the front end.
pub fn read(arena: Allocator, u: *Unit, tree: *ctree.Tree) Error!void {
    var r: Reader = .{ .arena = arena, .u = u, .tree = tree };
    try tree.tokens.append(arena, .{ .loc = 0, .text = "" });
    try r.findLiterals();
    try r.readMacros();
    for (u.kept.items.slice(), 0..) |*item, i| if (item.defines) try r.definitions.put(arena, item.a, @intCast(i));
    for (u.kept.items.slice()) |*item| if (item.scope == Unit.global) try tree.root_decls.append(arena, try r.itemNode(item, true));
    try r.finish();
}

const Reader = struct {
    arena: Allocator,
    u: *Unit,
    tree: *ctree.Tree,
    /// (type, shape) to the type in `tree`; a pointer to one of those, by it and its number in the
    /// front end; a function with the names of its parameters, by its declaration.
    types: std.AutoHashMapUnmanaged([2]u32, QualType) = .empty,
    pointers: std.AutoHashMapUnmanaged([2]u32, QualType) = .empty,
    functions: std.AutoHashMapUnmanaged(u32, QualType) = .empty,
    /// By declaration: its node; its item with a body, value or members.
    nodes: std.AutoHashMapUnmanaged(u32, Index) = .empty,
    definitions: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    /// By position: the numbers and characters of the source, as places in `Unit.tokens`.
    literals: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    /// From the numbers of the preprocessor's macros to those of `tree`.
    macros: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    waiting: std.ArrayList(Waiting) = .empty,

    const Waiting = union(enum) {
        /// Declarations of a function and a variable.
        body: u32,
        initializer: u32,
        /// A struct and its type.
        members: struct { class: u32, index: u29 },
    };

    // ---- small things ----

    fn text(r: *const Reader, sym: u32) []const u8 {
        return if (sym == none) "" else r.u.text(sym);
    }
    fn token(r: *Reader, loc: u32, spelled: []const u8) Error!TokenIndex {
        try r.tree.tokens.append(r.arena, .{ .loc = loc, .text = spelled });
        return @intCast(r.tree.tokens.items.len - 1);
    }
    fn add(r: *Reader, node: Node, tok: TokenIndex, qt: ?QualType) Error!Index {
        try r.tree.nodes.append(r.arena, .{ .node = node, .tok = tok, .qt = qt });
        return @fromBackingInt(@as(u32, @intCast(r.tree.nodes.items.len - 1)));
    }
    fn entry(r: *Reader, i: Index) *ctree.Entry {
        return &r.tree.nodes.items[@backingInt(i)];
    }
    /// The same, with its value when that is known already.
    fn addFolded(r: *Reader, node: Node, tok: TokenIndex, qt: QualType) Error!Index {
        const i = try r.add(node, tok, qt);
        r.entry(i).value = fold(r.tree, node, qt);
        return i;
    }
    fn unsupported(r: *Reader, loc: u32, what: []const u8, ty: Type) Error!Index {
        const tok = try r.token(loc, "");
        return r.add(.{ .unsupported_expr = .{ .tok = tok, .what = what } }, tok, try r.typeOf(if (ty == cxx.types.no_type) .basic(.void) else ty, none));
    }

    fn findLiterals(r: *Reader) Error!void {
        for (r.u.tokens, 0..) |t, i| switch (t.kind) {
            .number, .char_lit, .kw_true, .kw_false => try r.literals.put(r.arena, t.loc, @intCast(i)),
            else => {},
        };
    }

    // ---- macros ----

    fn readMacros(r: *Reader) Error!void {
        const pp = r.tree.pp;
        var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
        for (pp.macros.slice()) |*first| {
            if ((try seen.getOrPut(r.arena, first.name)).found_existing) continue;
            const m = pp.current(first.name) orelse continue;
            if (m.special != .no) continue;
            try r.macros.put(r.arena, pp.symbols.list.at(m.name).macro, @intCast(r.tree.macros.items.len));
            const names = pp.paramNames(m);
            // `...` is no parameter that another language could have.
            const n = names.len - @intFromBool(m.variadic);
            const params = try r.arena.alloc([]const u8, n);
            for (params, names[0..n]) |*to, sym| to.* = r.text(sym);
            var tokens: std.ArrayList(ctree.CToken) = .empty;
            for (pp.bodyOf(m)) |*t| {
                if (t.flags.stringize) try tokens.append(r.arena, .{ .kind = .hash, .text = "#" });
                try tokens.append(r.arena, r.macroToken(t, names, n));
            }
            try r.tree.macros.append(r.arena, .{
                .name = r.text(m.name),
                // It was taken behind the name.
                .loc = m.loc -| @as(u32, @intCast(r.text(m.name).len)),
                .is_func = m.func,
                .params = params,
                .tokens = tokens.items,
            });
        }
    }
    fn macroToken(r: *const Reader, t: *const cxx.pp.Token, names: []const u32, n: usize) ctree.CToken {
        switch (t.kind) {
            .macro_param => {
                const name = r.text(names[t.sym]);
                if (t.sym >= n) return .{ .kind = .ellipsis, .text = name };
                return .{ .kind = .macro_param, .text = name, .param = t.sym, .raw = t.flags.raw };
            },
            .ident => {
                const k = r.tree.pp.symbols.list.at(t.sym).kind;
                return .{ .kind = if (k.isKeyword()) k else .ident, .text = r.text(t.sym) };
            },
            else => return .{ .kind = t.kind, .text = if (t.sym == none) t.kind.punct() else r.text(t.sym) },
        }
    }
    /// The macro that is only the literal at `loc`, when it still is what its name means.
    fn macroAt(r: *const Reader, loc: u32) ?u32 {
        const pp = r.tree.pp;
        const place = pp.placeAt(loc) orelse return null;
        const m = pp.macros.at(place.macro);
        if (m.func or m.body_len != 1) return null;
        return r.macros.get(place.macro);
    }

    // ---- types ----

    fn typeOf(r: *Reader, ty: Type, shape: u32) Error!QualType {
        var qt = try r.bareType(ty.bare(), shape);
        qt.@"const" = ty.is_const;
        qt.@"volatile" = ty.is_volatile;
        qt.restrict = ty.is_restrict;
        // `const A x;` of an array: its elements are const, and the typedef does not know it.
        if (qt.type(r.tree) == .typedef and r.u.types.kind(ty) == .array) {
            const cv = r.u.types.cvOf(ty);
            qt.@"const" = cv.is_const;
            qt.@"volatile" = cv.is_volatile;
        }
        return qt;
    }
    /// `qt` was the type of this before the front end said that it is `ty`.
    fn fitting(r: *Reader, qt: QualType, ty: Type) Error!QualType {
        if (r.tree.types.items[qt.index].same != ty.id) return r.typeOf(ty, none);
        return .{ .@"const" = ty.is_const, .@"volatile" = ty.is_volatile, .restrict = ty.is_restrict, .index = qt.index };
    }
    fn declared(r: *Reader, d: u32) Error!QualType {
        const x = r.u.decl(d);
        return switch (x.kind) {
            .function => r.functionType(d),
            // What `kept` has for them is what their name means.
            .class, .enumeration => r.typeOf(x.ty, none),
            else => r.typeOf(x.ty, r.u.kept.decls[d]),
        };
    }

    fn store(r: *Reader, ty: ctree.Type, from: Type) Error!QualType {
        const size = try r.sizeOf(from);
        try r.tree.types.append(r.arena, .{ .ty = ty, .size = size.size, .alignment = size.alignment, .same = from.id });
        return .{ .index = @intCast(r.tree.types.items.len - 1) };
    }
    fn sizeOf(r: *Reader, ty: Type) Error!cxx.types.Types.Size {
        r.u.log.quiet += 1;
        defer r.u.log.quiet -= 1;
        return cxx.layout.sizeOf(r.u, ty, 0) catch |e| if (e == error.NoSpace) return error.NoSpace else .{ .size = 0, .alignment = 1 };
    }

    fn bareType(r: *Reader, ty: Type, shape: u32) Error!QualType {
        const key: [2]u32 = .{ ty.id, shape };
        if (r.types.get(key)) |qt| return qt;
        const qt = if (shape == none) try r.plainType(ty) else try r.writtenType(ty, shape);
        try r.types.put(r.arena, key, qt);
        return qt;
    }
    /// The type as it was written, as far as it still is that type.
    fn writtenType(r: *Reader, ty: Type, shape: u32) Error!QualType {
        const t = &r.u.types;
        const s = r.u.kept.shapes.at(shape).*;
        const kind = t.kind(ty);
        switch (s.kind) {
            .alias => {
                const own = r.u.decl(s.a).ty;
                const same_array = kind == .array and t.kind(own) == .array and !t.node(ty).flags.unknown and !t.node(own).flags.unknown and
                    t.arrayLen(ty) == t.arrayLen(own) and t.node(ty).a.sameBare(t.node(own).a);
                if (own.sameBare(ty) or same_array) {
                    const node = try r.nodeOf(s.a);
                    return r.store(.{ .typedef = .{
                        .name = r.text(r.u.decl(s.a).name),
                        .decl_node = node,
                        .base = try r.typeOf(own, r.u.kept.decls[s.a]),
                    } }, ty);
                }
                if (kind == .pointer) switch (t.kind(own)) {
                    // As parameters they became pointers.
                    .func => if (t.pointee(ty).sameBare(own)) return r.pointerTo(try r.typeOf(t.pointee(ty), shape), ty),
                    .array => return r.bareType(ty, r.u.kept.decls[s.a]),
                    else => {},
                };
            },
            .value_of => {
                const e = r.u.tree(s.a);
                const usable = e.flags.checked and e.op != .nothing and e.op != .overloads;
                return r.store(.{ .typeof = .{
                    .expr = if (usable) try r.exprNode(s.a) else null,
                    .base = try r.bareType(ty, none),
                } }, ty);
            },
            .pointer => if (kind == .pointer) return r.pointerTo(try r.typeOf(t.pointee(ty), s.a), ty),
            .array => switch (kind) {
                .array => return r.arrayOf(ty, s.a),
                .pointer => return r.pointerTo(try r.typeOf(t.pointee(ty), s.a), ty),
                else => {},
            },
            .function => switch (kind) {
                .func => return r.functionOf(ty, s.a, r.u.list(s.b)),
                .pointer => if (t.kind(t.pointee(ty)) == .func) return r.pointerTo(try r.typeOf(t.pointee(ty), shape), ty),
                else => {},
            },
            .atomic => if (kind == .atomic) return r.store(.{ .atomic = try r.typeOf(t.node(ty).a, s.a) }, ty),
        }
        return r.bareType(ty, none);
    }

    fn pointerTo(r: *Reader, child: QualType, ty: Type) Error!QualType {
        const key: [2]u32 = .{ @bitCast(child), ty.id };
        if (r.pointers.get(key)) |qt| return qt;
        const qt = try r.store(.{ .pointer = .{ .child = child } }, ty);
        try r.pointers.put(r.arena, key, qt);
        return qt;
    }
    fn arrayOf(r: *Reader, ty: Type, shape: u32) Error!QualType {
        const n = r.u.types.node(ty).*;
        const len: ctree.Type.Array.Len = if (n.flags.unknown and n.flags.by_expr) .variable else if (n.flags.unknown) .incomplete else .{ .fixed = r.u.types.arrayLen(ty) };
        return r.store(.{ .array = .{ .elem = try r.typeOf(n.a, shape), .len = len } }, ty);
    }
    /// `params`: the declarations of the parameters, when they are known.
    fn functionOf(r: *Reader, ty: Type, result: u32, params: []const u32) Error!QualType {
        const t = &r.u.types;
        const n = t.params_of(ty).len;
        const info = t.funcInfo(ty);
        const by_decl = params.len == n or info.unsaid;
        const list = try r.arena.alloc(ctree.Type.Func.Param, if (by_decl) params.len else n);
        for (list, 0..) |*to, i| {
            if (by_decl) {
                const d = r.u.decl(params[i]).*;
                to.* = .{
                    .qt = try r.typeOf(d.ty, r.u.kept.decls[params[i]]),
                    .name = r.text(d.name),
                    .name_tok = if (d.name == none) 0 else try r.token(d.loc, r.text(d.name)),
                };
            } else to.* = .{ .qt = try r.typeOf(t.params_of(ty)[i], none), .name = "", .name_tok = 0 };
        }
        return r.store(.{ .func = .{
            .return_type = try r.typeOf(t.node(ty).a, result),
            .params = list,
            .kind = if (info.variadic) .variadic else if (info.unsaid) .old_style else .normal,
            .cc = switch (info.convention) {
                .usual, .cdecl => .default,
                .stdcall => .stdcall,
                .fastcall => .fastcall,
                .thiscall => .thiscall,
                .vectorcall => .vectorcall,
                .ms_abi => .ms_abi,
                .sysv_abi => .sysv_abi,
                .regparm1 => .regparm1,
                .regparm2 => .regparm2,
                .regparm3 => .regparm3,
                .aapcs => .arm_aapcs,
                // For who calls them they are like others: they only keep more registers.
                .vector_pcs, .sve_pcs => .default,
            },
        } }, ty);
    }
    /// Of the function `d`, with the names its body uses.
    fn functionType(r: *Reader, d: u32) Error!QualType {
        if (r.functions.get(d)) |qt| return qt;
        const u = r.u;
        const ty = u.decl(d).ty;
        const shape = u.kept.decls[d];
        const qt = blk: {
            var result: u32 = none;
            var params: []const u32 = u.paramsOf(d);
            if (shape != none) {
                const s = u.kept.shapes.at(shape).*;
                if (s.kind != .function) break :blk try r.typeOf(ty, shape);
                result = s.a;
                if (params.len != u.types.params_of(ty).len) params = u.list(s.b);
            }
            break :blk try r.functionOf(ty.bare(), result, params);
        };
        try r.functions.put(r.arena, d, qt);
        return qt;
    }

    fn plainType(r: *Reader, ty: Type) Error!QualType {
        const u = r.u;
        const t = &u.types;
        const n = t.node(ty).*;
        const made: ctree.Type = switch (n.kind) {
            .void => .void,
            .bool => .bool,
            .nullptr => .nullptr_t,
            .char => .{ .int = .char },
            .schar => .{ .int = .schar },
            .uchar, .char8 => .{ .int = .uchar },
            .short => .{ .int = .short },
            .ushort, .char16 => .{ .int = .ushort },
            .int => .{ .int = .int },
            .uint, .char32 => .{ .int = .uint },
            .wchar => .{ .int = if (u.target.wcharSize() == 2) .ushort else if (u.target.wcharSigned()) .int else .uint },
            .long => .{ .int = .long },
            .ulong => .{ .int = .ulong },
            .llong => .{ .int = .long_long },
            .ullong => .{ .int = .ulong_long },
            .int128 => .{ .int = .int128 },
            .uint128 => .{ .int = .uint128 },
            .bf16 => .{ .float = .bf16 },
            .fp16 => .{ .float = .fp16 },
            .float16 => .{ .float = .float16 },
            .float => .{ .float = .float },
            .double => .{ .float = .double },
            .ldouble => .{ .float = .long_double },
            .float128 => .{ .float = .float128 },
            .bitint => .{ .bit_int = .{ .bits = n.b, .signedness = if (n.flags.unsigned) .unsigned else .signed } },
            .complex => .{ .complex = try r.typeOf(n.a, none) },
            .atomic => .{ .atomic = try r.typeOf(n.a, none) },
            .vector => .{ .vector = .{ .elem = try r.typeOf(n.a, none), .len = n.b } },
            .pointer => return r.pointerTo(try r.typeOf(n.a, none), ty),
            .array => return r.arrayOf(ty, none),
            .func => return r.functionOf(ty, none, &.{}),
            .record => return r.recordType(ty, n.b),
            .enum_ => return r.enumType(ty, n.b),
            // The others are of C++.
            else => .void,
        };
        return r.store(made, ty);
    }

    /// `S`, or `(unnamed struct at x.c:1:2)`.
    fn tagName(r: *Reader, d: u32, what: []const u8) Error![]const u8 {
        const x = r.u.decl(d);
        if (x.name != none and !x.flags.names_unnamed) return r.text(x.name);
        const at = r.tree.pp.where(x.loc);
        return std.fmt.allocPrint(r.arena, "(unnamed {s} at {s}:{d}:{d})", .{ what, at.path, at.line, at.column });
    }

    fn recordType(r: *Reader, ty: Type, d: u32) Error!QualType {
        const is_union = r.u.classOf(d).key == .@"union";
        const name = try r.tagName(d, if (is_union) "union" else "struct");
        const size = try r.sizeOf(ty);
        const record: ctree.Type.Record = .{ .name = name, .layout = if (!r.u.classOf(d).complete) null else .{
            .size_bits = size.size * 8,
            .field_alignment_bits = size.alignment * 8,
            .pointer_alignment_bits = size.alignment * 8,
        } };
        const qt = try r.store(if (is_union) .{ .@"union" = record } else .{ .@"struct" = record }, ty);
        if (record.layout != null) try r.waiting.append(r.arena, .{ .members = .{ .class = d, .index = qt.index } });
        return qt;
    }
    fn members(r: *Reader, class: u32, index: u29) Error!void {
        const u = r.u;
        const list = try r.arena.alloc(ctree.Type.Record.Field, u.fieldsOf(class).len);
        for (list, u.fieldsOf(class)) |*to, f| {
            const x = u.decl(f).*;
            const at = u.fieldOf(f).*;
            const named = x.name != none and !x.flags.anonymous;
            to.* = .{
                .qt = try r.declared(f),
                .name = if (named) r.text(x.name) else "",
                .name_tok = if (named) try r.token(x.loc, r.text(x.name)) else 0,
                .bit_width = if (at.is_bits) at.bits else null,
                .layout = .{
                    .offset_bits = at.offset * 8 + at.bit,
                    .size_bits = if (at.is_bits) at.bits else (try r.sizeOf(x.ty)).size * 8,
                },
            };
        }
        switch (r.tree.types.items[index].ty) {
            .@"struct", .@"union" => |*record| record.fields = list,
            else => unreachable,
        }
    }

    fn enumType(r: *Reader, ty: Type, d: u32) Error!QualType {
        const u = r.u;
        const x = u.decl(d).*;
        var fields: std.ArrayList(ctree.Type.Enum.Field) = .empty;
        var e = u.scope(x.inner).first;
        while (e != none) : (e = u.decl(e).sibling) if (u.decl(e).kind == .enumerator) {
            const name = r.text(u.decl(e).name);
            try fields.append(r.arena, .{
                .qt = try r.typeOf(u.decl(e).ty, none),
                .name = name,
                .name_tok = try r.token(u.decl(e).loc, name),
                .value = r.enumerator(e),
            });
        };
        const name = try r.tagName(d, "enum");
        return r.store(.{ .@"enum" = .{
            .name = name,
            .tag = if (x.a == none or !(x.flags.defined or x.flags.static)) null else try r.typeOf(.of(x.a), none),
            .fields = fields.items,
            .name_tok = try r.token(x.loc, name),
        } }, ty);
    }
    fn enumerator(r: *const Reader, e: u32) Value {
        const x = r.u.decl(e);
        const low = x.a | (@as(u64, x.b) << 32);
        const signed = r.u.types.isSigned(x.ty);
        return .{ .int = .of(low, @min(64, r.u.types.intBits(x.ty)), signed) };
    }

    // ---- declarations ----

    /// The node that stands for declaration `d`, with its body or value if it has one anywhere.
    fn nodeOf(r: *Reader, d: u32) Error!Index {
        if (r.nodes.get(d)) |i| return i;
        const u = r.u;
        const i = try r.add(.null_stmt, 0, null);
        try r.nodes.put(r.arena, d, i);
        const x = u.decl(d).*;
        const defines = r.definitions.contains(d);
        switch (x.kind) {
            .alias => if (x.loc == 0) try r.tree.implicit_typedefs.append(r.arena, i),
            .function => if (u.funcOf(d).body != none) try r.waiting.append(r.arena, .{ .body = d }),
            .variable => if (defines and x.init != none) try r.waiting.append(r.arena, .{ .initializer = d }),
            else => {},
        }
        const made = try r.declNode(d, defines);
        r.entry(i).* = made;
        return i;
    }
    /// Of the functions that are `overloadable` there may be several: each has a number behind its name.
    fn nameOf(r: *Reader, d: u32) Error![]const u8 {
        const x = r.u.decl(d);
        const name = r.text(x.name);
        if (x.kind != .function or x.flags.c_linkage) return name;
        return std.fmt.allocPrint(r.arena, "{s}__{d}", .{ name, d });
    }
    fn declNode(r: *Reader, d: u32, defines: bool) Error!ctree.Entry {
        const u = r.u;
        const x = u.decl(d).*;
        const tok = try r.token(x.loc, try r.nameOf(d));
        const qt = try r.declared(d);
        const node: Node = switch (x.kind) {
            .alias => .{ .typedef = .{ .name_tok = tok, .qt = qt } },
            .class => if (u.classOf(d).key == .@"union")
                (if (defines) .{ .union_decl = .{ .container_qt = qt } } else .{ .union_forward_decl = .{ .container_qt = qt, .definition = null } })
            else if (defines) .{ .struct_decl = .{ .container_qt = qt } } else .{ .struct_forward_decl = .{ .container_qt = qt, .definition = null } },
            .enumeration => if (defines) .{ .enum_decl = .{ .container_qt = qt } } else .{ .enum_forward_decl = .{ .container_qt = qt, .definition = null } },
            .function => .{ .function = .{
                .name_tok = tok,
                .qt = qt,
                .static = x.flags.static,
                .@"inline" = x.flags.@"inline",
                .body = null,
                .definition = null,
                .attributes = r.attributesOf(d),
            } },
            else => .{ .variable = .{
                .name_tok = tok,
                .qt = qt,
                .storage_class = if (x.flags.static) .static else if (x.flags.@"extern" and !defines) .@"extern" else .auto,
                .thread_local = x.flags.thread_local,
                .initializer = null,
                .definition = null,
                .attributes = r.attributesOf(d),
            } },
        };
        return .{ .node = node, .tok = tok, .qt = qt };
    }
    fn attributesOf(r: *const Reader, d: u32) ctree.Attributes {
        const x = r.u.decl(d);
        var a: ctree.Attributes = .{
            .weak = x.flags.weak,
            .always_inline = x.flags.always_inline,
            .noreturn = x.flags.noreturn,
            .alignment = if (x.alignment == 0) null else x.alignment,
        };
        if (r.u.linkageOf(d)) |l| {
            if (l.section != none) a.section = r.text(l.section);
            if (l.cleanup != none) a.cleanup = r.text(r.u.decl(l.cleanup).name);
        }
        return a;
    }

    /// What stands at one place of the source. `outside`: of functions.
    fn itemNode(r: *Reader, item: *const Item, outside: bool) Error!Index {
        const u = r.u;
        switch (item.kind) {
            .static_assert => {
                const tok = try r.token(item.loc, "");
                const condition = try r.truth(item.a);
                const why = if (item.b == none) null else try r.message(item.loc, r.text(item.b));
                return r.add(.{ .static_assert = .{ .cond = condition, .message = why } }, tok, null);
            },
            .file_asm => {
                const tok = try r.token(item.loc, "");
                return r.add(.{ .global_asm = .{ .asm_str = try r.exprNode(item.a) } }, tok, null);
            },
            else => {},
        }
        const d = item.a;
        const own = try r.nodeOf(d);
        const elsewhere = r.definitions.contains(d) and !item.defines;
        const local_extern = !outside and u.decl(d).scope == Unit.global and (item.kind == .function or item.kind == .variable);
        if (!elsewhere and !local_extern) return own;
        var made = try r.declNode(d, false);
        switch (made.node) {
            .function => |*f| f.definition = if (elsewhere) own else null,
            .variable => |*v| {
                v.definition = if (elsewhere) own else null;
                if (local_extern) v.storage_class = .@"extern";
            },
            .struct_forward_decl, .union_forward_decl, .enum_forward_decl => |*f| f.definition = own,
            else => {},
        }
        return r.add(made.node, made.tok, made.qt);
    }
    /// The text of a static assertion, with its quotes.
    fn message(r: *Reader, loc: u32, quoted: []const u8) Error!?Index {
        const parts = cxx.literal.split(quoted) catch return null;
        var units: cxx.literal.Units = .{ .out = try r.arena.alloc(u8, parts.body.len * 2), .size = 1 };
        cxx.literal.decode(parts.body, parts.raw, &units) catch return null;
        const tok = try r.token(loc, quoted);
        const ty = r.u.types.array(.basic(.char), units.len + 1) catch return error.NoSpace;
        const qt = try r.typeOf(ty, none);
        const i = try r.add(.{ .string_literal_expr = .{ .qt = qt, .literal_tok = tok, .kind = .ascii } }, tok, qt);
        r.entry(i).value = .{ .bytes = units.out[0..units.len] };
        return i;
    }

    fn finish(r: *Reader) Error!void {
        while (r.waiting.pop()) |w| switch (w) {
            .members => |m| try r.members(m.class, m.index),
            .initializer => |d| {
                const e = try r.exprNode(r.u.decl(d).init);
                r.entry(r.nodes.get(d).?).node.variable.initializer = e;
            },
            .body => |d| {
                const b = try r.bodyOf(d);
                r.entry(r.nodes.get(d).?).node.function.body = b;
            },
        };
    }

    fn bodyOf(r: *Reader, d: u32) Error!Index {
        const u = r.u;
        var b = u.funcOf(d).body;
        // Hidden variables of the function stand around what was written.
        const list = u.list(u.tree(b).b);
        if (list.len == 2 and u.tree(list[0]).op == .decl_stmt and u.tree(list[0]).c == none and u.tree(list[1]).op == .compound) b = list[1];
        const i = try r.stmtNode(b);
        const how = r.ending(i);
        if (how == .never) return i;
        const result = u.types.node(u.decl(d).ty).a;
        const zero = how == .falls and u.types.kind(result) == .int and std.mem.eql(u8, r.text(u.decl(d).name), "main");
        const back = try r.add(.{ .return_stmt = .{ .operand = .{ .implicit = zero } } }, 0, null);
        const body = r.entry(i).node.compound_stmt.body;
        r.entry(i).node.compound_stmt.body = try std.mem.concat(r.arena, Index, &.{ body, &.{back} });
        return i;
    }

    /// Whether a function goes on behind a statement.
    const Ending = enum { falls, never, unclear };
    fn ending(r: *Reader, i: Index) Ending {
        switch (r.entry(i).node) {
            .break_stmt, .continue_stmt, .return_stmt => return .never,
            .if_stmt => |s| {
                const a = r.ending(s.then_body);
                const b = r.ending(s.else_body orelse return .falls);
                if (a == .unclear or b == .unclear) return .unclear;
                return if (a == .never and b == .never) .never else .falls;
            },
            .compound_stmt => |s| {
                for (s.body) |k| {
                    const how = r.ending(k);
                    if (how != .falls) return how;
                }
                return .falls;
            },
            .labeled_stmt => |s| return r.ending(s.body),
            .default_stmt => |s| return r.ending(s.body),
            .for_stmt, .while_stmt, .do_while_stmt, .switch_stmt, .goto_stmt => return .unclear,
            else => return .falls,
        }
    }

    // ---- statements ----

    fn stmtNode(r: *Reader, i: u32) Error!Index {
        const u = r.u;
        if (i == none) return r.add(.null_stmt, 0, null);
        const x = u.tree(i).*;
        if (x.op == .expr_stmt) return if (x.a == none) r.add(.null_stmt, try r.token(x.loc, ""), null) else r.exprNode(x.a);
        const tok = try r.token(x.loc, "");
        const node: Node = switch (x.op) {
            .empty => .null_stmt,
            .compound => blk: {
                const list = try r.arena.alloc(Index, u.list(x.b).len);
                for (list, 0..) |*to, k| to.* = try r.stmtNode(u.list(x.b)[k]);
                break :blk .{ .compound_stmt = .{ .body = list } };
            },
            .decl_stmt => blk: {
                if (x.a != none) return r.unsupported(x.loc, "a declaration as a condition", .basic(.void));
                var list: std.ArrayList(Index) = .empty;
                if (x.c != none) {
                    const items = u.kept.items.slice()[@as(u32, @truncate(x.value))..@as(u32, @intCast(x.value >> 32))];
                    for (items) |*item| if (item.scope == x.c) try list.append(r.arena, try r.itemNode(item, false));
                }
                break :blk .{ .decl_stmt = .{ .decls = list.items } };
            },
            .@"if" => .{ .if_stmt = .{
                .cond = try r.truth(x.a),
                .then_body = try r.stmtNode(x.b),
                .else_body = if (x.c == none) null else try r.stmtNode(x.c),
            } },
            .@"while" => .{ .while_stmt = .{ .cond = try r.truth(x.a), .body = try r.stmtNode(x.b) } },
            .do => .{ .do_while_stmt = .{ .cond = try r.truth(x.a), .body = try r.stmtNode(x.b) } },
            .@"for" => blk: {
                const parts = u.list(x.b);
                const first, const condition, const step, const body = .{ parts[0], parts[1], parts[2], parts[3] };
                break :blk .{ .for_stmt = .{
                    .init = if (first == none or u.tree(first).op == .empty) null else try r.stmtNode(first),
                    .cond = if (condition == none) null else try r.truth(condition),
                    .incr = if (step == none) null else try r.exprNode(step),
                    .body = try r.stmtNode(body),
                } };
            },
            .@"switch" => .{ .switch_stmt = .{ .switch_tok = tok, .cond = try r.exprNode(x.a), .body = try r.stmtNode(x.b) } },
            .case => .{ .case_stmt = .{
                .start = try r.exprNode(x.a),
                .end = if (x.b == none) null else try r.exprNode(x.b),
                .body = try r.stmtNode(x.c),
            } },
            .default => .{ .default_stmt = .{ .body = try r.stmtNode(x.c) } },
            .@"break" => .break_stmt,
            .@"continue" => .continue_stmt,
            .@"return" => .{ .return_stmt = .{ .operand = if (x.a == none) .none else .{ .expr = try r.exprNode(x.a) } } },
            .goto => .goto_stmt,
            .label => .{ .labeled_stmt = .{ .body = try r.stmtNode(x.c) } },
            .asm_stmt => .asm_stmt,
            else => return r.unsupported(x.loc, "this kind of statement", .basic(.void)),
        };
        return r.add(node, tok, null);
    }

    // ---- expressions ----

    /// A condition: what is asked, not its conversion to bool.
    fn truth(r: *Reader, i: u32) Error!Index {
        const u = r.u;
        const x = u.tree(i).*;
        if (x.op == .cast and x.sub == @backingInt(CastKind.implicit) and u.types.kind(x.ty) == .bool and u.types.kind(u.tree(x.a).ty) != .bool) {
            return (try r.loaded(x.a)).node;
        }
        return r.exprNode(i);
    }

    const Loaded = struct { node: Index, ty: Type };
    /// The value of the expression `i`: of a variable what is in it, of an array its address.
    fn loaded(r: *Reader, i: u32) Error!Loaded {
        const x = r.u.tree(i).*;
        const e = try r.exprNode(i);
        const t = &r.u.types;
        const qt = r.entry(e).qt.?;
        switch (t.kind(x.ty)) {
            .array => {
                const to = t.pointer(t.node(x.ty).a) catch return error.NoSpace;
                return .{ .node = try r.castTo(e, .array_to_pointer, if (qt.is(r.tree, .array)) try r.pointerTo(qt.childType(r.tree), to) else try r.typeOf(to, none), x.loc, true), .ty = to };
            },
            .func => {
                const to = t.pointer(x.ty) catch return error.NoSpace;
                return .{ .node = try r.castTo(e, .function_to_pointer, try r.pointerTo(qt, to), x.loc, true), .ty = to };
            },
            else => {},
        }
        const ty = x.ty.bare();
        if (x.category == .prvalue) return .{ .node = e, .ty = ty };
        return .{ .node = try r.castTo(e, .lval_to_rval, try r.fitting(qt, ty), x.loc, true), .ty = ty };
    }
    fn castTo(r: *Reader, operand: Index, kind: Node.Cast.Kind, qt: QualType, loc: u32, implicit: bool) Error!Index {
        const tok = try r.token(loc, "");
        return r.addFolded(.{ .cast = .{ .qt = qt, .l_paren = tok, .kind = kind, .operand = operand, .implicit = implicit } }, tok, qt);
    }
    /// `e` as a value of type `to`, whatever that takes.
    fn converted(r: *Reader, e: Loaded, to: Type, loc: u32) Error!Index {
        const kind = r.castKind(e, to, false) orelse return e.node;
        return r.castTo(e.node, kind, try r.typeOf(to.bare(), none), loc, true);
    }

    /// Null: nothing has to be done. `said`: a cast was written.
    fn castKind(r: *Reader, e: Loaded, to: Type, said: bool) ?Node.Cast.Kind {
        const t = &r.u.types;
        const a = t.kind(e.ty);
        const b = t.kind(to);
        if (b == .void) return .to_void;
        const null_constant = if (r.entry(e.node).value) |v| v == .int and v.isZero() else a == .nullptr;
        if (b == .pointer and null_constant and a != .pointer) return .null_to_pointer;
        if (e.ty.sameBare(to)) return if (said) .no_op else null;
        if (a == .complex or b == .complex) return .complex;
        if (a == .atomic) return .atomic_to_non_atomic;
        if (b == .atomic) return .non_atomic_to_atomic;
        if (a == .vector or b == .vector) return .bitcast;
        const a_int = t.isInteger(e.ty) or a == .enum_;
        const b_int = t.isInteger(to) or b == .enum_;
        if (b == .bool) return if (a == .pointer or a == .nullptr) .pointer_to_bool else if (t.isFloat(e.ty)) .float_to_bool else .int_to_bool;
        if (b_int) return if (a == .bool) .bool_to_int else if (a_int) .int_cast else if (t.isFloat(e.ty)) .float_to_int else .pointer_to_int;
        if (t.isFloat(to)) return if (a == .bool) .bool_to_float else if (a_int) .int_to_float else .float_cast;
        if (a == .bool) return .bool_to_pointer;
        if (a_int) return .int_to_pointer;
        if (a == .pointer and b == .pointer) {
            const x = t.pointee(e.ty);
            const y = t.pointee(to);
            if (x.sameBare(y) and y.covers(x)) return .no_op;
        }
        return .bitcast;
    }

    fn exprNode(r: *Reader, i: u32) Error!Index {
        const u = r.u;
        const x = u.tree(i).*;
        const before = u.kept.originals[i];
        if (before != none) if (try r.original(i, u.tree(before), &x, before)) |e| return e;
        switch (x.op) {
            .int => return r.integer(&x),
            .real => {
                const tok = try r.literalToken(&x);
                const qt = try r.typeOf(x.ty.bare(), none);
                const e = try r.add(.{ .float_literal = .{ .qt = qt, .literal_tok = tok } }, tok, qt);
                r.entry(e).value = .{ .float = u.reals.at(x.a).* };
                return e;
            },
            .string => {
                const tok = try r.token(x.loc, "");
                const qt = try r.typeOf(x.ty, none);
                const e = try r.add(.{ .string_literal_expr = .{ .qt = qt, .literal_tok = tok, .kind = literalKind(@fromBackingInt(x.sub)) } }, tok, qt);
                r.entry(e).value = .{ .bytes = u.strings.items[x.a..][0..x.b] };
                return e;
            },
            .null_ptr => return r.add(.nullptr_literal, try r.token(x.loc, ""), try r.typeOf(x.ty, none)),
            .name => {
                const d = u.decl(x.a).*;
                if (d.name == none) return r.unsupported(x.loc, "an expression that needs a hidden variable", x.ty);
                const tok = try r.token(x.loc, try r.nameOf(x.a));
                const qt = try r.declared(x.a);
                return r.add(.{ .decl_ref_expr = .{ .qt = qt, .name_tok = tok, .decl = try r.nodeOf(x.a) } }, tok, qt);
            },
            .member => {
                if (x.flags.set or u.decl(x.b).kind != .field) return r.unsupported(x.loc, "this kind of member", x.ty);
                const tok = try r.token(x.loc, r.text(u.decl(x.b).name));
                const qt = try r.fitting(try r.declared(x.b), x.ty);
                const access: Node.MemberAccess = .{ .qt = qt, .base = try r.exprNode(x.a), .access_tok = tok, .member_index = u.fieldOf(x.b).index };
                return r.add(if (x.flags.arrow) .{ .member_access_ptr_expr = access } else .{ .member_access_expr = access }, tok, qt);
            },
            .unary, .postfix => return r.unary(&x),
            .binary => return r.binary(&x),
            .assign => return r.assignment(&x),
            .conditional => {
                const tok = try r.token(x.loc, "");
                const yes = try r.exprNode(x.b);
                const qt = try r.fitting(r.entry(yes).qt.?, x.ty);
                return r.addFolded(.{ .cond_expr = .{ .qt = qt, .cond = try r.truth(x.a), .then_expr = yes, .else_expr = try r.exprNode(x.c) } }, tok, qt);
            },
            .call => {
                const callee = try r.loaded(x.a);
                const list = try r.nodesOf(x.b);
                const result = if (r.entry(callee.node).qt.?.childOfPointer(r.tree)) |f|
                    (if (f.get(r.tree, .func)) |func| func.return_type else null)
                else
                    null;
                const qt = if (result) |q| try r.fitting(q, x.ty) else try r.typeOf(x.ty, none);
                return r.add(.{ .call_expr = .{ .qt = qt, .callee = callee.node, .args = list } }, try r.token(x.loc, ""), qt);
            },
            .index => return r.element(&x, x.ty),
            .cast => return r.cast(i, &x),
            .construct, .braced => return r.aggregate(&x),
            .compound_literal => {
                const d = u.decl(x.a).*;
                const tok = try r.token(x.loc, "");
                const qt = try r.typeOf(x.ty, u.kept.trees[i]);
                return r.add(.{ .compound_literal_expr = .{
                    .qt = qt,
                    .l_paren_tok = tok,
                    .storage_class = if (d.flags.static) .static else .auto,
                    .thread_local = d.flags.thread_local,
                    .initializer = if (d.init == none) try r.nothing(qt, tok) else try r.exprNode(d.init),
                } }, tok, qt);
            },
            .statement_expr => {
                if (x.flags.alt) return r.unsupported(x.loc, "an expression that needs a hidden variable", x.ty);
                const list = u.list(x.b);
                const all = try r.arena.alloc(Index, list.len + @intFromBool(x.a != none));
                for (0..list.len) |k| all[k] = try r.stmtNode(u.list(x.b)[k]);
                if (x.a != none) all[list.len] = try r.exprNode(x.a);
                const tok = try r.token(x.loc, "");
                const qt = if (x.a == none) try r.typeOf(.basic(.void), none) else r.entry(all[list.len]).qt.?;
                const block = try r.add(.{ .compound_stmt = .{ .body = all } }, tok, null);
                return r.add(.{ .stmt_expr = .{ .qt = qt, .op_tok = tok, .operand = block } }, tok, qt);
            },
            .va_arg => {
                const tok = try r.token(x.loc, "__builtin_va_arg");
                const qt = try r.typeOf(x.ty, u.kept.trees[i]);
                const args = try r.arena.dupe(Index, &.{try r.exprNode(x.a)});
                return r.add(.{ .builtin_call_expr = .{ .qt = qt, .builtin_tok = tok, .args = args } }, tok, qt);
            },
            .materialize => return r.exprNode(x.a),
            .paren => {
                const inside = try r.exprNode(x.a);
                const tok = try r.token(x.loc, "(");
                const qt = r.entry(inside).qt.?;
                return r.addFolded(.{ .paren_expr = .{ .qt = qt, .op_tok = tok, .operand = inside } }, tok, qt);
            },
            .label_address => return r.unsupported(x.loc, "the address of a label", x.ty),
            else => return r.unsupported(x.loc, "this kind of expression", x.ty),
        }
    }

    fn nodesOf(r: *Reader, l: u32) Error![]Index {
        const list = try r.arena.alloc(Index, r.u.list(l).len);
        for (list, 0..) |*to, k| to.* = try r.exprNode(r.u.list(l)[k]);
        return list;
    }

    fn literalKind(e: cxx.literal.Encoding) Node.CharLiteral.Kind {
        return switch (e) {
            .char => .ascii,
            .wide => .wide,
            .utf8 => .utf8,
            .utf16 => .utf16,
            .utf32 => .utf32,
        };
    }
    /// The token of a literal, with the macro that is only this literal.
    fn literalToken(r: *Reader, x: *const Source) Error!TokenIndex {
        const at = r.literals.get(x.loc) orelse return r.token(x.loc, "");
        const tok = try r.token(x.loc, r.text(r.u.tokens[at].sym));
        r.tree.tokens.items[tok].macro = r.macroAt(x.loc);
        return tok;
    }
    fn word(x: *const Source) u128 {
        return x.value | (@as(u128, x.a) << 64) | (@as(u128, x.b) << 96);
    }
    fn integer(r: *Reader, x: *const Source) Error!Index {
        const t = &r.u.types;
        const qt = try r.typeOf(x.ty.bare(), none);
        const known: Value = .{ .int = .of(word(x), t.intBits(x.ty), t.isSigned(x.ty)) };
        var node: Node = if (t.kind(x.ty) == .bool) .bool_literal else .int_literal;
        var tok: ?TokenIndex = null;
        if (r.literals.get(x.loc)) |at| {
            const from = r.u.tokens[at];
            if (from.kind == .char_lit) {
                tok = try r.literalToken(x);
                const parts = cxx.literal.split(r.text(from.sym)) catch null;
                node = .{ .char_literal = .{ .qt = qt, .literal_tok = tok.?, .kind = if (parts) |p| literalKind(p.encoding) else .ascii } };
            } else if (from.kind == .number) {
                // A sum that was computed stands where its first number stands.
                const own = cxx.literal.number(r.text(from.sym), r.u.target.longDoubleBits()) catch null;
                if (own) |n| if (!n.float and n.int == known.int.raw()) {
                    tok = try r.literalToken(x);
                };
            }
        }
        const place = tok orelse try r.token(x.loc, "");
        const e = try r.add(node, place, qt);
        r.entry(e).value = known;
        return e;
    }

    fn unary(r: *Reader, x: *const Source) Error!Index {
        const kind: Kind = @fromBackingInt(x.sub);
        if (kind == .kw___real__ or kind == .kw___imag__) return r.unsupported(x.loc, "complex numbers", x.ty);
        const tok = try r.token(x.loc, "");
        const operand = if (kind == .bang) try r.truth(x.a) else try r.exprNode(x.a);
        const inner = r.entry(operand).qt.?;
        const qt = switch (kind) {
            .amp => try r.fitting(try r.pointerTo(inner, x.ty), x.ty),
            .star => if (inner.isPointer(r.tree)) try r.fitting(inner.childType(r.tree), x.ty) else try r.typeOf(x.ty, none),
            .bang => try r.typeOf(.basic(.int), none),
            else => try r.fitting(inner, x.ty),
        };
        const y: Node.Unary = .{ .qt = qt, .op_tok = tok, .operand = operand };
        return r.addFolded(switch (kind) {
            .amp => .{ .addr_of_expr = y },
            .star => .{ .deref_expr = y },
            .bang => .{ .bool_not_expr = y },
            .tilde => .{ .bit_not_expr = y },
            .plus => .{ .plus_expr = y },
            .minus => .{ .negate_expr = y },
            .plus_plus => if (x.op == .postfix) .{ .post_inc_expr = y } else .{ .pre_inc_expr = y },
            .minus_minus => if (x.op == .postfix) .{ .post_dec_expr = y } else .{ .pre_dec_expr = y },
            else => return r.unsupported(x.loc, "this operator", x.ty),
        }, tok, qt);
    }

    fn binary(r: *Reader, x: *const Source) Error!Index {
        const kind: Kind = @fromBackingInt(x.sub);
        const tok = try r.token(x.loc, "");
        const logic = kind == .amp_amp or kind == .pipe_pipe;
        const a = if (logic) try r.truth(x.a) else try r.exprNode(x.a);
        const b = if (logic) try r.truth(x.b) else try r.exprNode(x.b);
        const qt = switch (kind) {
            .less, .greater, .less_equal, .greater_equal, .equal_equal, .bang_equal, .amp_amp, .pipe_pipe => if (r.u.types.kind(x.ty) == .vector) try r.typeOf(x.ty, none) else try r.typeOf(.basic(.int), none),
            .comma => r.entry(b).qt.?,
            else => try r.fitting(r.entry(a).qt.?, x.ty),
        };
        const node = operation(kind, .{ .qt = qt, .op_tok = tok, .lhs = a, .rhs = b }) orelse return r.unsupported(x.loc, "this operator", x.ty);
        return r.addFolded(node, tok, qt);
    }
    fn operation(kind: Kind, y: Node.Binary) ?Node {
        return switch (kind) {
            .star => .{ .mul_expr = y },
            .slash => .{ .div_expr = y },
            .percent => .{ .mod_expr = y },
            .plus => .{ .add_expr = y },
            .minus => .{ .sub_expr = y },
            .less_less => .{ .shl_expr = y },
            .greater_greater => .{ .shr_expr = y },
            .amp => .{ .bit_and_expr = y },
            .caret => .{ .bit_xor_expr = y },
            .pipe => .{ .bit_or_expr = y },
            .less => .{ .less_than_expr = y },
            .greater => .{ .greater_than_expr = y },
            .less_equal => .{ .less_than_equal_expr = y },
            .greater_equal => .{ .greater_than_equal_expr = y },
            .equal_equal => .{ .equal_expr = y },
            .bang_equal => .{ .not_equal_expr = y },
            .amp_amp => .{ .bool_and_expr = y },
            .pipe_pipe => .{ .bool_or_expr = y },
            .comma => .{ .comma_expr = y },
            else => null,
        };
    }

    fn assignment(r: *Reader, x: *const Source) Error!Index {
        const u = r.u;
        const kind: Kind = @fromBackingInt(x.sub);
        const tok = try r.token(x.loc, "");
        const a = try r.exprNode(x.a);
        const left = u.tree(x.a).ty.bare();
        const own = try r.fitting(r.entry(a).qt.?, left);
        if (kind == .equal) {
            const b = try r.exprNode(x.b);
            return r.add(.{ .assign_expr = .{ .qt = own, .op_tok = tok, .lhs = a, .rhs = b } }, tok, own);
        }
        const plain: Kind = switch (kind) {
            .star_equal => .star,
            .slash_equal => .slash,
            .percent_equal => .percent,
            .plus_equal => .plus,
            .minus_equal => .minus,
            .less_less_equal => .less_less,
            .greater_greater_equal => .greater_greater,
            .amp_equal => .amp,
            .caret_equal => .caret,
            .pipe_equal => .pipe,
            else => return r.unsupported(x.loc, "this operator", x.ty),
        };
        // It is computed in the type `c` and then becomes that of the left side again.
        const common: Type = if (x.c == none) left else .of(x.c);
        const dummy: Loaded = .{ .node = try r.add(.compound_assign_dummy_expr, tok, own), .ty = left };
        const first = try r.converted(dummy, common, x.loc);
        const b = try r.exprNode(x.b);
        const qt = r.entry(first).qt.?;
        const result = try r.add(operation(plain, .{ .qt = qt, .op_tok = tok, .lhs = first, .rhs = b }).?, tok, qt);
        const back = if (r.castKind(.{ .node = result, .ty = common }, left, false)) |k| try r.castTo(result, k, own, x.loc, true) else result;
        const y: Node.Binary = .{ .qt = own, .op_tok = tok, .lhs = a, .rhs = back };
        return r.add(switch (plain) {
            .star => .{ .mul_assign_expr = y },
            .slash => .{ .div_assign_expr = y },
            .percent => .{ .mod_assign_expr = y },
            .plus => .{ .add_assign_expr = y },
            .minus => .{ .sub_assign_expr = y },
            .less_less => .{ .shl_assign_expr = y },
            .greater_greater => .{ .shr_assign_expr = y },
            .amp => .{ .bit_and_assign_expr = y },
            .caret => .{ .bit_xor_assign_expr = y },
            else => .{ .bit_or_assign_expr = y },
        }, tok, own);
    }

    /// `a[b]`, before one of them became a pointer.
    fn element(r: *Reader, x: *const Source, ty: Type) Error!Index {
        const t = &r.u.types;
        const tok = try r.token(x.loc, "");
        var a = x.a;
        var b = x.b;
        const first = t.kind(r.u.tree(a).ty);
        if (first != .array and first != .pointer and first != .vector) std.mem.swap(u32, &a, &b);
        const base = if (t.kind(r.u.tree(a).ty) == .vector) try r.exprNode(a) else (try r.loaded(a)).node;
        const at = (try r.loaded(b)).node;
        const qt = try r.fitting(r.entry(base).qt.?.childType(r.tree), ty);
        return r.add(.{ .array_access_expr = .{ .qt = qt, .base = base, .index = at } }, tok, qt);
    }

    fn cast(r: *Reader, i: u32, x: *const Source) Error!Index {
        const u = r.u;
        const t = &u.types;
        const sub: CastKind = @fromBackingInt(x.sub);
        if (sub == .lanes) {
            const tok = try r.token(x.loc, "");
            const qt = try r.typeOf(x.ty, u.kept.trees[i]);
            return r.add(.{ .builtin_convertvector = .{ .dest_qt = qt, .builtin_tok = tok, .operand = try r.exprNode(x.a) } }, tok, qt);
        }
        const said = sub != .implicit and sub != .reinterpret;
        const from = u.tree(x.a).*;
        const e = try r.loaded(x.a);
        const own = r.entry(e.node).qt.?;
        // A comparison is an int already.
        if (!said and t.kind(from.ty) == .bool and !own.is(r.tree, .bool)) {
            if (t.kind(x.ty) == .int or t.kind(x.ty) == .bool) return e.node;
            return r.converted(.{ .node = e.node, .ty = .basic(.int) }, x.ty, x.loc);
        }
        const kind = r.castKind(e, x.ty, said) orelse return e.node;
        const qt = try r.typeOf(x.ty.bare(), if (said) u.kept.trees[i] else none);
        return r.castTo(e.node, kind, qt, x.loc, !said);
    }

    // ---- values in braces ----

    fn nothing(r: *Reader, qt: QualType, tok: TokenIndex) Error!Index {
        return r.add(.{ .default_init_expr = .{ .qt = qt, .last_tok = tok } }, tok, qt);
    }
    /// Whether the front end put `i` there because nothing was written: then its place is that of
    /// the braces around.
    fn isAbsent(r: *const Reader, i: u32, loc: u32) bool {
        if (i == none) return true;
        const u = r.u;
        const x = u.tree(i);
        if (x.loc != loc) return false;
        return switch (x.op) {
            .int => x.value == 0,
            .real => u.reals.at(x.a).* == 0,
            .null_ptr => true,
            .cast => x.sub == @backingInt(CastKind.implicit) and r.isAbsent(x.a, loc),
            .construct, .braced => {
                if (x.op == .construct and x.a != none) return false;
                for (u.list(x.b)) |k| if (!r.isAbsent(k, loc)) return false;
                return true;
            },
            else => false,
        };
    }
    fn aggregate(r: *Reader, x: *const Source) Error!Index {
        const u = r.u;
        const t = &u.types;
        const tok = try r.token(x.loc, "{");
        const qt = try r.typeOf(x.ty.bare(), none);
        const n = u.list(x.b).len;
        switch (t.kind(x.ty)) {
            .record => {
                const class = u.classType(x.ty).?;
                // A copy of another object.
                if (x.a != none or !x.flags.braces) return if (n == 1) (try r.loaded(u.list(x.b)[0])).node else r.unsupported(x.loc, "this kind of object", x.ty);
                if (u.classOf(class).key == .@"union") {
                    for (0..n) |k| {
                        const e = u.list(x.b)[k];
                        if (r.isAbsent(e, x.loc)) continue;
                        return r.add(.{ .union_init_expr = .{ .union_qt = qt, .l_brace_tok = tok, .field_index = @intCast(k), .initializer = try r.exprNode(e) } }, tok, qt);
                    }
                    return r.nothing(qt, tok);
                }
                const list = try r.arena.alloc(Index, u.fieldsOf(class).len);
                for (list, 0..) |*to, k| {
                    const e = if (k < n) u.list(x.b)[k] else none;
                    to.* = if (r.isAbsent(e, x.loc)) try r.nothing(try r.declared(u.fieldsOf(class)[k]), tok) else try r.exprNode(e);
                }
                return r.add(.{ .struct_init_expr = .{ .container_qt = qt, .l_brace_tok = tok, .items = list } }, tok, qt);
            },
            .array, .vector => {
                const len: u64 = if (t.kind(x.ty) == .vector) t.node(x.ty).b else if (t.node(x.ty).flags.unknown) n else t.arrayLen(x.ty);
                var list: std.ArrayList(Index) = .empty;
                var zeros: u64 = 0;
                for (0..n) |k| {
                    const e = u.list(x.b)[k];
                    if (r.isAbsent(e, x.loc)) {
                        zeros += 1;
                        continue;
                    }
                    if (zeros != 0) try list.append(r.arena, try r.add(.{ .array_filler_expr = .{ .count = zeros } }, tok, null));
                    zeros = 0;
                    try list.append(r.arena, try r.exprNode(e));
                }
                zeros += len -| n;
                if (zeros != 0) try list.append(r.arena, try r.add(.{ .array_filler_expr = .{ .count = zeros } }, tok, null));
                return r.add(.{ .array_init_expr = .{ .container_qt = qt, .l_brace_tok = tok, .items = list.items } }, tok, qt);
            },
            .complex => return r.unsupported(x.loc, "complex numbers", x.ty),
            else => return r.unsupported(x.loc, "this kind of object", x.ty),
        }
    }

    // ---- what the front end has replaced ----

    /// Tree `i` was `x` and is `now`. Null: the new one says all that is needed.
    fn original(r: *Reader, i: u32, x: *const Source, now: *const Source, before: u32) Error!?Index {
        const u = r.u;
        switch (x.op) {
            .name => {
                if (u.decl(x.a).kind != .enumerator) return null;
                const tok = try r.token(x.loc, r.text(u.decl(x.a).name));
                const qt = try r.typeOf(u.decl(x.a).ty, none);
                const owner = u.scope(u.decl(x.a).scope).decl;
                const e = try r.add(.{ .enumeration_ref = .{ .qt = qt, .name_tok = tok, .decl = try r.nodeOf(owner) } }, tok, qt);
                r.entry(e).value = r.enumerator(x.a);
                return e;
            },
            .index => return try r.element(x, now.ty),
            .sizeof_value, .sizeof_type, .alignof_type => {
                const tok = try r.token(x.loc, "");
                const qt = try r.typeOf(now.ty.bare(), none);
                const operand = if (x.op == .sizeof_value) try r.exprNode(x.a) else null;
                const info: Node.TypeInfo = .{
                    .qt = qt,
                    .op_tok = tok,
                    .expr = operand,
                    .operand_qt = if (operand) |e| r.entry(e).qt.? else try r.typeOf(.of(x.a), u.kept.trees[i]),
                };
                const e = try r.add(if (x.op == .alignof_type) .{ .alignof_expr = info } else .{ .sizeof_expr = info }, tok, qt);
                if (now.op == .int) r.entry(e).value = .{ .int = .of(word(now), u.types.intBits(now.ty), false) };
                return e;
            },
            .conditional => {
                // Of a case.
                if (x.b != none) return try r.exprNode(before);
                const tok = try r.token(x.loc, "");
                const a = try r.converted(try r.loaded(x.a), now.ty, x.loc);
                const b = try r.converted(try r.loaded(x.c), now.ty, x.loc);
                const qt = try r.fitting(r.entry(a).qt.?, now.ty.bare());
                return try r.add(.{ .binary_cond_expr = .{ .qt = qt, .cond = a, .then_expr = a, .else_expr = b } }, tok, qt);
            },
            .call => return r.builtin(x, now),
            .offset_of => return try r.offsetOf(x, now, before),
            // The value of a case.
            else => return try r.exprNode(before),
        }
    }

    fn builtin(r: *Reader, x: *const Source, now: *const Source) Error!?Index {
        const u = r.u;
        var c = x.a;
        while (u.tree(c).op == .paren) c = u.tree(c).a;
        if (u.tree(c).op != .overloads) return null;
        const name = u.tree(c).c;
        if (now.op == .call) {
            // C90: a function that nobody declared.
            var f = now.a;
            while (u.tree(f).op == .cast or u.tree(f).op == .paren) f = u.tree(f).a;
            if (u.tree(f).op == .name and u.decl(u.tree(f).a).name == name) return null;
        }
        const tok = try r.token(x.loc, r.text(name));
        const qt = try r.typeOf(now.ty.bare(), none);
        const args = if (now.op == .call and u.list(now.b).len == u.list(x.b).len) try r.nodesOf(now.b) else blk: {
            const list = try r.arena.alloc(Index, u.list(x.b).len);
            for (list, 0..) |*to, k| to.* = (try r.loaded(u.list(x.b)[k])).node;
            break :blk list;
        };
        if (std.mem.eql(u8, r.text(name), "__builtin_shufflevector") and args.len >= 2) {
            return try r.add(.{ .builtin_shufflevector = .{ .qt = qt, .builtin_tok = tok, .lhs = args[0], .rhs = args[1], .indexes = args[2..] } }, tok, qt);
        }
        const e = try r.add(.{ .builtin_call_expr = .{ .qt = qt, .builtin_tok = tok, .args = args } }, tok, qt);
        if (now.op == .int) r.entry(e).value = .{ .int = .of(word(now), u.types.intBits(now.ty), u.types.isSigned(now.ty)) };
        return e;
    }

    /// `__builtin_offsetof(T, a.b[2])`: the way to the member, from an object that is not there.
    fn offsetOf(r: *Reader, x: *const Source, now: *const Source, before: u32) Error!Index {
        const u = r.u;
        const tok = try r.token(x.loc, "__builtin_offsetof");
        var ty: Type = Type.of(x.a).bare();
        var at = try r.nothing(try r.typeOf(ty, u.kept.trees[before]), tok);
        const steps = u.list(x.b);
        var k: usize = 0;
        while (k + 1 < steps.len) : (k += 2) {
            const step = u.list(x.b)[k + 1];
            if (u.list(x.b)[k] == 0) {
                at = try r.memberOf(at, u.classType(ty).?, step, tok);
                ty = u.decl(step).ty.bare();
                continue;
            }
            const elem = u.types.node(ty).a;
            const to = u.types.pointer(elem) catch return error.NoSpace;
            const own = r.entry(at).qt.?.childType(r.tree);
            const base = try r.castTo(at, .array_to_pointer, try r.pointerTo(own, to), x.loc, true);
            at = try r.add(.{ .array_access_expr = .{ .qt = own, .base = base, .index = (try r.loaded(step)).node } }, tok, own);
            ty = elem.bare();
        }
        const qt = try r.typeOf(now.ty.bare(), none);
        const e = try r.add(.{ .builtin_call_expr = .{ .qt = qt, .builtin_tok = tok, .args = try r.arena.dupe(Index, &.{at}) } }, tok, qt);
        if (now.op == .int) r.entry(e).value = .{ .int = .of(word(now), u.types.intBits(now.ty), false) };
        return e;
    }
    /// Field `f` of the object `base` of `class`, which may have it in a member without a name.
    fn memberOf(r: *Reader, base: Index, class: u32, f: u32, tok: TokenIndex) Error!Index {
        const u = r.u;
        const owner = u.memberOf(f).?;
        if (owner != class) for (0..u.fieldsOf(class).len) |k| {
            const inner = u.fieldsOf(class)[k];
            const c = u.classType(u.decl(inner).ty) orelse continue;
            if (!u.decl(inner).flags.anonymous or !holds(u, c, owner)) continue;
            return r.memberOf(try r.memberOf(base, class, inner, tok), c, f, tok);
        };
        const qt = try r.declared(f);
        return r.add(.{ .member_access_expr = .{ .qt = qt, .base = base, .access_tok = tok, .member_index = u.fieldOf(f).index } }, tok, qt);
    }
    fn holds(u: *const Unit, class: u32, owner: u32) bool {
        if (class == owner) return true;
        for (u.fieldsOf(class)) |f| {
            const c = u.classType(u.decl(f).ty) orelse continue;
            if (u.decl(f).flags.anonymous and holds(u, c, owner)) return true;
        }
        return false;
    }
};

// ---- values ----

/// The integer an expression is, from those of its parts.
fn fold(tree: *const ctree.Tree, node: Node, qt: QualType) ?Value {
    const bits: u32 = @intCast(@min(qt.bitSizeof(tree), 128));
    const signed = switch (qt.base(tree).type) {
        .@"enum" => |e| (e.tag orelse return null).isSigned(tree),
        else => qt.isSigned(tree),
    };
    switch (node) {
        .paren_expr => |x| return tree.valueOf(x.operand),
        .cast => |x| {
            const v = whole(tree, x.operand) orelse return null;
            return switch (x.kind) {
                .no_op, .int_cast, .bool_to_int => .{ .int = .of(v.raw(), bits, signed) },
                .int_to_bool => .{ .int = .{ .magnitude = @intFromBool(v.magnitude != 0) } },
                else => null,
            };
        },
        .plus_expr => |x| return .{ .int = whole(tree, x.operand) orelse return null },
        .negate_expr => |x| return .{ .int = .of(0 -% (whole(tree, x.operand) orelse return null).raw(), bits, signed) },
        .bit_not_expr => |x| return .{ .int = .of(~(whole(tree, x.operand) orelse return null).raw(), bits, signed) },
        .bool_not_expr => |x| return .{ .int = .{ .magnitude = @intFromBool((whole(tree, x.operand) orelse return null).magnitude == 0) } },
        .cond_expr => |x| {
            const c = whole(tree, x.cond) orelse return null;
            return .{ .int = whole(tree, if (c.magnitude != 0) x.then_expr else x.else_expr) orelse return null };
        },
        else => {},
    }
    const x: Node.Binary = switch (node) {
        .mul_expr, .div_expr, .mod_expr, .add_expr, .sub_expr, .shl_expr, .shr_expr, .bit_and_expr, .bit_xor_expr, .bit_or_expr => |y| y,
        .less_than_expr, .greater_than_expr, .less_than_equal_expr, .greater_than_equal_expr, .equal_expr, .not_equal_expr => |y| y,
        .bool_and_expr, .bool_or_expr => |y| y,
        else => return null,
    };
    const a = whole(tree, x.lhs) orelse return null;
    const b = whole(tree, x.rhs) orelse return null;
    const order = a.order(b);
    const result: u128 = switch (node) {
        .mul_expr => a.raw() *% b.raw(),
        .add_expr => a.raw() +% b.raw(),
        .sub_expr => a.raw() -% b.raw(),
        .div_expr, .mod_expr => blk: {
            if (b.magnitude == 0) return null;
            const y: Value.Int = if (node == .div_expr)
                .{ .negative = a.negative != b.negative, .magnitude = a.magnitude / b.magnitude }
            else
                .{ .negative = a.negative, .magnitude = a.magnitude % b.magnitude };
            break :blk y.raw();
        },
        .shl_expr => if (b.negative or b.magnitude >= bits) return null else a.raw() << @intCast(b.magnitude),
        .shr_expr => blk: {
            if (b.negative or b.magnitude >= bits) return null;
            const n: u7 = @intCast(b.magnitude);
            break :blk if (a.negative) ~(~a.raw() >> n) else a.raw() >> n;
        },
        .bit_and_expr => a.raw() & b.raw(),
        .bit_xor_expr => a.raw() ^ b.raw(),
        .bit_or_expr => a.raw() | b.raw(),
        .less_than_expr => @intFromBool(order == .lt),
        .greater_than_expr => @intFromBool(order == .gt),
        .less_than_equal_expr => @intFromBool(order != .gt),
        .greater_than_equal_expr => @intFromBool(order != .lt),
        .equal_expr => @intFromBool(order == .eq),
        .not_equal_expr => @intFromBool(order != .eq),
        .bool_and_expr => @intFromBool(a.magnitude != 0 and b.magnitude != 0),
        .bool_or_expr => @intFromBool(a.magnitude != 0 or b.magnitude != 0),
        else => unreachable,
    };
    return .{ .int = .of(result, bits, signed) };
}
fn whole(tree: *const ctree.Tree, i: Index) ?Value.Int {
    const v = tree.valueOf(i) orelse return null;
    return if (v == .int) v.int else null;
}
