//! The types of C as zpm's front end has them for the object of Linux' eBPF: what `bpf_object.sig`
//! asks about the names of the program.

const std = @import("std");
const Allocator = std.mem.Allocator;
const cxx = @import("sig_cxx");
const sig_asm = @import("sig_asm");
const Btf = @import("Btf.sig");
const bpf_object = @import("bpf_object.sig");

const CxxModule = cxx.module.Module;
const none = cxx.base.none;

pub const Types = struct {
    m: *CxxModule,
    arena: Allocator,
    btf: Btf,
    /// Structs and unions by their declarations.
    known: std.AutoHashMapUnmanaged(u32, Btf.Id) = .empty,
    /// Those that so far only something points to: only their names are said.
    named: std.array_hash_map.Auto(u32, Btf.Id) = .empty,

    pub const Type = cxx.types.Type;
    pub const Error = error{ OutOfMemory, NoSpace };

    pub fn finish(t: *Types) Error!void {
        for (t.named.keys(), t.named.values()) |d, id| try t.btf.setForward(id, t.nameOf(d), t.isUnion(d));
    }
    fn isUnion(t: *const Types, d: u32) bool {
        return t.m.u.classOf(d).key == .@"union";
    }
    /// Of a struct, union or enumeration; empty: it has none.
    fn nameOf(t: *const Types, d: u32) []const u8 {
        const x = t.m.u.decl(d);
        return if (x.name == none or x.flags.anonymous) "" else t.m.u.text(x.name);
    }
    pub fn sizeOf(t: *Types, ty: Type) Error!u64 {
        const size = cxx.debug.Debug.sizeOf(t.m, ty) catch |e| return if (e == error.NoSpace) error.NoSpace else 0;
        return size orelse 0;
    }

    /// `far`: from inside of a struct. `pointed`: a pointer leads here.
    pub fn of(t: *Types, ty: Type, far: bool, pointed: bool) Error!Btf.Id {
        var id = try t.plain(ty, far, pointed);
        if (ty.is_volatile) id = try t.btf.volatileOf(id);
        if (ty.is_const) id = try t.btf.constant(id);
        return id;
    }
    fn plain(t: *Types, ty: Type, far: bool, pointed: bool) Error!Btf.Id {
        const btf = &t.btf;
        const c = &t.m.u.types;
        const n = c.node(ty).*;
        switch (n.kind) {
            .void => return Btf.void_id,
            .bool => return btf.int("_Bool", 1, 8, .bool),
            .nullptr => return btf.pointer(Btf.void_id),
            .pointer, .lref, .rref => return btf.pointer(try t.of(n.a, far, true)),
            .atomic => return t.of(n.a, far, pointed),
            .func => return t.prototype(ty, null, far),
            .complex => return btf.array(try t.of(n.a, far, false), 2),
            .vector => return btf.array(try t.of(n.a, far, false), n.b),
            .array => {
                const count: u64 = if (n.flags.unknown or n.flags.by_expr) 0 else c.arrayLen(ty);
                const short = std.math.cast(u32, count) orelse return bpf_object.hidden(btf, "array", try t.sizeOf(ty));
                return btf.array(try t.of(n.a, far, false), short);
            },
            .record => {
                const d = n.b;
                if (!(far and pointed)) return t.record(ty, d, true);
                if (t.known.get(d) orelse t.named.get(d)) |id| return id;
                // One without a name is known nowhere else.
                if (t.nameOf(d).len == 0) return t.record(ty, d, true);
                const id = try btf.reserve();
                try t.named.put(t.arena, d, id);
                return id;
            },
            .enum_ => return t.enumeration(n.b),
            else => {},
        }
        const size = try t.sizeOf(ty);
        const name = switch (n.kind) {
            .char => "char",
            .schar => "signed char",
            .uchar => "unsigned char",
            .wchar => "wchar_t",
            .char8 => "char8_t",
            .char16 => "char16_t",
            .char32 => "char32_t",
            .short => "short",
            .ushort => "unsigned short",
            .int => "int",
            .uint => "unsigned int",
            .long => "long",
            .ulong => "unsigned long",
            .llong => "long long",
            .ullong => "unsigned long long",
            .int128 => "__int128",
            .uint128 => "unsigned __int128",
            .bitint => try t.arena.print("{s}_BitInt({d})", .{ if (c.isSigned(ty)) "" else "unsigned ", c.intBits(ty) }),
            .bf16 => "__bf16",
            .fp16 => "__fp16",
            .float16 => "_Float16",
            .float => "float",
            .double => "double",
            .ldouble => "long double",
            .float128 => "__float128",
            else => return bpf_object.hidden(btf, "type", size),
        };
        if (c.isInteger(ty)) return bpf_object.number(btf, name, size, c.intBits(ty), if (c.isSigned(ty)) .signed else .unsigned);
        return switch (size) {
            2, 4, 8, 12, 16 => btf.float(name, @intCast(size)),
            else => bpf_object.hidden(btf, name, size),
        };
    }

    /// A map, which says with its members what is in it. Null: it is no struct.
    pub fn mapOf(t: *Types, ty: Type) Error!?Btf.Id {
        const d = t.m.u.classType(ty) orelse return null;
        return if (t.isUnion(d)) null else try t.record(ty, d, false);
    }

    /// `far`: whether what its fields point to is only named; in a map that says what is in it.
    fn record(t: *Types, ty: Type, d: u32, far: bool) Error!Btf.Id {
        const u = t.m.u;
        const btf = &t.btf;
        if (t.known.get(d)) |id| return id;
        const id = t.named.get(d) orelse try btf.reserve();
        _ = t.named.swapRemove(d);
        try t.known.put(t.arena, d, id);
        if (!u.classOf(d).complete) {
            // Only declared, as far as this file goes.
            try btf.setForward(id, t.nameOf(d), t.isUnion(d));
            return id;
        }
        const size = try t.sizeOf(ty.bare());
        const c = u.classOf(d).*;
        var has_bits = false;
        // What a class of C++ has besides its fields cannot be said, nor a field of so many bits.
        var whole = c.nbases == 0 and !c.own_vptr and c.nfields <= Btf.max_members;
        for (0..c.nfields) |k| {
            const at = u.fieldOf(u.fieldsOf(d)[k]).*;
            if (at.is_bits) has_bits = true;
            if (at.is_bits and at.bits > 255) whole = false;
        }
        // Beyond these a place cannot be written.
        const most: u64 = if (has_bits) 0xff_ffff else std.math.maxInt(u32);
        if (size > most / 8) whole = false;
        var members: std.ArrayList(Btf.Member) = .empty;
        if (whole) for (0..c.nfields) |k| {
            const f = u.fieldsOf(d)[k];
            // Without a name it is only room.
            if (!cxx.lower.isMember(u, f)) continue;
            const x = u.decl(f).*;
            const at = u.fieldOf(f).*;
            if (at.is_bits and at.bits == 0) continue;
            try members.append(t.arena, .{
                .name = if (x.name == none or x.flags.anonymous) "" else u.text(x.name),
                .type = try t.of(x.ty, far, false),
                .at = @intCast(at.offset * 8 + (if (at.is_bits) at.bit else 0)),
                .bits = if (at.is_bits) @intCast(at.bits) else 0,
            });
        };
        try btf.setStruct(id, t.nameOf(d), std.math.lossyCast(u32, size), t.isUnion(d), members.items);
        return id;
    }

    fn enumeration(t: *Types, d: u32) Error!Btf.Id {
        const u = t.m.u;
        const x = u.decl(d).*;
        const name = t.nameOf(d);
        if (x.a == none) return t.btf.int(if (name.len == 0) "int" else name, 4, 32, .signed);
        const under: Type = .of(x.a);
        const size = try t.sizeOf(under);
        const signed = u.types.isSigned(under);
        var values: std.ArrayList(Btf.Value) = .empty;
        var i = if (x.inner == none) none else u.scope(x.inner).first;
        while (i != none) : (i = u.decl(i).sibling) {
            const y = u.decl(i);
            if (y.kind != .enumerator) continue;
            const v: i64 = @bitCast(y.a | (@as(u64, y.b) << 32));
            // There is a kind for larger ones, but old kernels refuse all of it then.
            if (if (signed) v != @as(i32, @truncate(v)) else (v < 0 or v > std.math.maxInt(u32))) break;
            try values.append(t.arena, .{ .name = u.text(y.name), .value = v });
        } else if (values.items.len != 0 and values.items.len <= Btf.max_members and size <= 8 and size != 0)
            return t.btf.enumeration(name, @intCast(size), signed, values.items);
        return t.of(under, false, false);
    }

    /// `function`: the declaration whose type it is; then all parameters have names.
    fn prototype(t: *Types, ty: Type, function: ?u32, far: bool) Error!Btf.Id {
        const u = t.m.u;
        var params: std.ArrayList(Btf.Param) = .empty;
        const names: []const u32 = if (function) |f| u.paramsOf(f) else &.{};
        for (0..u.types.params_of(ty).len) |k| {
            const name = if (k < names.len and u.decl(names[k]).name != none) u.text(u.decl(names[k]).name) else "";
            try params.append(t.arena, .{
                .name = if (function == null) "" else if (name.len == 0) try t.arena.print("arg{d}", .{k}) else name,
                .type = try t.of(u.types.params_of(ty)[k], far, false),
            });
        }
        // `()` of C says nothing of them.
        if (u.types.funcInfo(ty).variadic and !cxx.old_c.isUnsaid(u, ty)) try params.append(t.arena, .{ .type = Btf.void_id });
        return t.btf.prototype(try t.of(u.types.node(ty).a, far, false), params.items);
    }
    pub fn prototypeOf(t: *Types, g: *const Known) Error!Btf.Id {
        if (t.m.u.types.kind(g.type) != .func) return t.btf.prototype(Btf.void_id, &.{});
        return t.prototype(g.type, g.decl, false);
    }

    /// One name of the program.
    pub const Known = struct {
        kind: enum { function, variable },
        section: ?[]const u8,
        type: Type,
        decl: u32,
    };
};

/// See `bpf_object.complete`. `error.NoSpace`: the front end needs more memory.
pub fn complete(m: *CxxModule, arena: Allocator, out: *sig_asm.Output) Types.Error!?[]const u8 {
    var globals: std.StringHashMapUnmanaged(Types.Known) = .empty;
    for (m.globals.slice()) |*g| {
        if (g.decl == none or (g.what != .function and g.what != .variable)) continue;
        const ty = m.u.decl(g.decl).ty;
        try globals.put(arena, g.link, .{ .kind = if (g.kind == .function) .function else .variable, .section = g.section, .type = ty, .decl = g.decl });
    }
    var t: Types = .{ .m = m, .arena = arena, .btf = try .init(arena, if (m.u.target.isBig()) .big else .little) };
    return bpf_object.describe(&t, &globals, arena, out);
}
