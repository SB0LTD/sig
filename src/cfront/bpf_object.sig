//! What an object for Linux' eBPF needs besides the assembler's work: the types of the program
//! (`Btf`), by which libbpf knows maps and what the kernel has, and the forms of relocations that
//! libbpf takes. What it would refuse, or read in another way, is refused here with its name.

const std = @import("std");
const Allocator = std.mem.Allocator;
const aro = @import("aro");
const sig_asm = @import("sig_asm");
const QualType = aro.QualType;
const Btf = @import("Btf.sig");
const Module = @import("Module.sig");

const eql = std.mem.eql;
const starts = std.mem.startsWith;

const alloc_flag = 2;
const exec_flag = 4;
/// R_BPF_64_64 and R_BPF_64_32
const address = 1;
const call = 10;

/// Who completes an object, between the assembler and the file. `run` gives what is wrong with the
/// program, or null; `error.NoSpace`: it has kept that its front end needs more memory.
pub const After = struct {
    ctx: *anyopaque,
    run: *const fn (ctx: *anyopaque, arena: Allocator, out: *sig_asm.Output) error{ OutOfMemory, NoSpace }!?[]const u8,
};

/// For a program that Aro read; null: nothing is missing.
pub fn after(m: *Module) ?After {
    return if (m.isKernel()) .{ .ctx = m, .run = completeAro } else null;
}
fn completeAro(ctx: *anyopaque, arena: Allocator, out: *sig_asm.Output) error{ OutOfMemory, NoSpace }!?[]const u8 {
    const m: *Module = @ptrCast(@alignCast(ctx));
    var globals: std.StringHashMapUnmanaged(Types.Known) = .empty;
    var it = m.statics.valueIterator();
    while (it.next()) |s| try globals.put(arena, s.*.link, .{ .kind = .variable, .section = null, .type = s.*.qt });
    for (m.globals.values()) |g| if (g.weakref == null) try globals.put(arena, g.link, .{ .kind = if (g.kind == .function) .function else .variable, .section = g.section, .type = g.qt });
    var t: Types = .{ .m = m, .arena = arena, .btf = try .init(arena, if (m.arch.isBig()) .big else .little) };
    return describe(&t, &globals, arena, out);
}

/// Changes `out`; everything new is in `arena`. Not null: what is wrong with the program. `t`: the
/// types of the front end, `Types` here or in `bpf_types.sig`; `globals`: what the names of the
/// object are in the program, a map to its `Known`.
pub fn describe(t: anytype, globals: anytype, arena: Allocator, out: *sig_asm.Output) @TypeOf(t.*).Error!?[]const u8 {
    if (try checkSymbols(arena, out, globals)) |what| return what;
    const relocs = try arena.dupe(sig_asm.Reloc, out.relocs);
    for (relocs) |*r| if (try completeReloc(arena, out, r)) |what| return what;
    out.relocs = relocs;

    var described: std.ArrayList(Btf.Ext.Section) = .empty;
    var order: std.ArrayList(*const sig_asm.Symbol) = .empty;
    for (out.sections, 0..) |*s, k| {
        if (s.flags & alloc_flag == 0) continue;
        const code = isCode(s);
        order.clearRetainingCapacity();
        for (out.symbols) |*x| {
            if (x.place != .section or x.section != k or x.temporary) continue;
            if (if (code) x.kind == .func else x.kind == .object) try order.append(arena, x);
        }
        std.mem.sort(*const sig_asm.Symbol, order.items, {}, struct {
            fn less(_: void, a: *const sig_asm.Symbol, b: *const sig_asm.Symbol) bool {
                return a.value < b.value;
            }
        }.less);
        var funcs: std.ArrayList(Btf.Ext.Func) = .empty;
        var entries: std.ArrayList(Btf.Entry) = .empty;
        // Where the last one ends: a second name of it says nothing new.
        var end: u64 = 0;
        for (order.items) |x| {
            if (x.size == 0 or x.value < end) continue;
            end = x.value + x.size;
            const g = globals.get(x.name);
            const linkage: Btf.Linkage = if (x.binding == .local) .static else .global;
            if (code) {
                const proto = if (g) |*y| try t.prototypeOf(y) else try t.btf.prototype(Btf.void_id, &.{});
                try funcs.append(arena, .{ .at = @intCast(x.value), .type = try t.btf.function(x.name, proto, linkage) });
                continue;
            }
            const id = if (g == null)
                try hidden(&t.btf, "data", x.size)
            else if (eql(u8, s.name, ".maps"))
                try t.mapOf(g.?.type) orelse return try arena.print("the map '{s}' must be a struct", .{x.name})
            else
                try t.of(g.?.type, false, false);
            try entries.append(arena, .{ .type = try t.btf.variable(x.name, id, linkage), .at = @intCast(x.value), .size = std.math.lossyCast(u32, x.size) });
        }
        if (entries.items.len != 0) _ = try t.btf.section(s.name, std.math.lossyCast(u32, s.size), entries.items);
        if (funcs.items.len != 0) try described.append(arena, .{ .name = try t.btf.string(s.name), .funcs = funcs.items, .lines = &.{} });
    }

    // What the kernel has: libbpf looks for it in these two.
    for ([_][]const u8{ ".ksyms", ".kconfig" }) |section| {
        var entries: std.ArrayList(Btf.Entry) = .empty;
        for (out.symbols) |*x| {
            if (x.place != .undefined or x.temporary or x.name.len == 0) continue;
            const g = globals.get(x.name) orelse {
                // Only `throw` comes here.
                if (section[2] != 's') continue;
                const cookie: Btf.Param = .{ .name = "cookie", .type = try t.btf.int("unsigned long long", 8, 64, .unsigned) };
                try entries.append(arena, .{ .type = try t.btf.function(x.name, try t.btf.prototype(Btf.void_id, &.{cookie}), .external), .at = 0, .size = 0 });
                continue;
            };
            const where = g.section orelse {
                // Another object has it, as far as anybody can tell.
                if (section[2] == 's') _ = try t.btf.function(x.name, try t.prototypeOf(&g), .external);
                continue;
            };
            if (!eql(u8, where, section)) continue;
            if (g.kind == .function) {
                try entries.append(arena, .{ .type = try t.btf.function(x.name, try t.prototypeOf(&g), .external), .at = 0, .size = 0 });
                continue;
            }
            const size = try t.sizeOf(g.type);
            try entries.append(arena, .{ .type = try t.btf.variable(x.name, try t.of(g.type, false, false), .external), .at = 0, .size = std.math.lossyCast(u32, size) });
        }
        if (entries.items.len != 0) _ = try t.btf.section(section, 0, entries.items);
    }
    try t.finish();

    const sections = try arena.alloc(sig_asm.Section, out.sections.len + 2);
    @memcpy(sections[0..out.sections.len], out.sections);
    var n = out.sections.len;
    const types = try t.btf.finish();
    sections[n] = added(".BTF", types, out);
    n += 1;
    if (described.items.len != 0) {
        sections[n] = added(".BTF.ext", try Btf.finishExt(arena, t.btf.endian, described.items), out);
        n += 1;
    }
    out.sections = sections[0..n];
    return null;
}
fn added(name: []const u8, bytes: []const u8, out: *const sig_asm.Output) sig_asm.Section {
    return .{ .name = name, .kind = 1, .alignment = 4, .size = bytes.len, .bytes = bytes, .first_reloc = @intCast(out.relocs.len) };
}
fn isCode(s: *const sig_asm.Section) bool {
    return s.flags & exec_flag != 0;
}
/// A function there is not called by a program: it is one.
fn isProgram(s: *const sig_asm.Section) bool {
    return isCode(s) and !eql(u8, s.name, ".text");
}

/// The kernel's function that ends a program from inside of a function it called.
pub const throw = "bpf_throw";

fn checkSymbols(arena: Allocator, out: *const sig_asm.Output, globals: anytype) Allocator.Error!?[]const u8 {
    for (out.symbols) |*x| {
        if (x.temporary) continue;
        switch (x.place) {
            .undefined => {
                if (x.name.len == 0) continue;
                const g = globals.get(x.name) orelse {
                    if (eql(u8, x.name, throw)) continue;
                    return try arena.print("this program needs the function '{s}' of a library (for floats, 128-bit numbers, or large copies), which the kernel does not have", .{x.name});
                };
                const section = g.section orelse {
                    if (g.kind == .function) continue;
                    return try arena.print("'{s}' is defined nowhere: what the kernel has is declared in the section '.ksyms' or '.kconfig'", .{x.name});
                };
                if (!eql(u8, section, ".ksyms") and !(eql(u8, section, ".kconfig") and g.kind == .variable))
                    return try arena.print("'{s}' is not defined, and '{s}' is no section for something of the kernel", .{ x.name, section });
                if (!Btf.isName(x.name)) return try arena.print("'{s}' is no name for something of the kernel", .{x.name});
            },
            .section => {
                const s = &out.sections[x.section];
                if (x.binding != .local) continue;
                if (x.kind == .func and isProgram(s)) return try arena.print("the function '{s}' is static, but in the section '{s}': a program must be visible", .{ x.name, s.name });
                if (x.kind == .object and eql(u8, s.name, ".maps")) return try arena.print("the map '{s}' is static: it must be visible", .{x.name});
            },
            else => {},
        }
    }
    return null;
}

/// The name of what is at this place, for a message.
fn nameAt(out: *const sig_asm.Output, section: u32, at: u64) []const u8 {
    for (out.symbols) |*x| {
        if (x.place != .section or x.section != section or x.temporary) continue;
        if (x.value == at or (at > x.value and at - x.value < x.size)) return x.name;
    }
    return out.sections[section].name;
}
fn completeReloc(arena: Allocator, out: *const sig_asm.Output, r: *sig_asm.Reloc) Allocator.Error!?[]const u8 {
    const from = &out.sections[r.section];
    // Tables for debuggers: nobody loads them.
    if (from.flags & alloc_flag == 0) return null;
    const user = nameAt(out, r.section, r.offset);
    const place: struct { section: u32, at: u64, symbol: ?*const sig_asm.Symbol } = switch (r.target) {
        .none => return try arena.print("'{s}' has an address that nobody completes", .{user}),
        .section => |k| .{ .section = k, .at = 0, .symbol = null },
        .symbol => |k| switch (out.symbols[k].place) {
            .section => .{ .section = out.symbols[k].section, .at = out.symbols[k].value, .symbol = &out.symbols[k] },
            // The loader knows it by its name.
            .undefined => {
                if (!isCode(from)) return try arena.print("'{s}' has the address of '{s}' in it, which only code can have", .{ user, out.symbols[k].name });
                return null;
            },
            else => return try arena.print("'{s}' uses '{s}', which has no place in the program", .{ user, out.symbols[k].name }),
        },
    };
    const to = &out.sections[place.section];
    const target = nameAt(out, place.section, @bitCast(@as(i64, @bitCast(place.at)) +% r.addend));
    if (!isCode(from)) {
        if (!eql(u8, from.name, ".maps") and !starts(u8, from.name, ".struct_ops")) return try arena.print("'{s}' has the address of '{s}' in it: nobody would complete it, only code can have addresses", .{ user, target });
        if (place.symbol == null or r.addend != 0) return try arena.print("'{s}' looks into '{s}', which only has an address as a whole there", .{ user, target });
        return null;
    }
    if (isProgram(to)) return try arena.print("'{s}' {s} '{s}', which is a program and no function (it has a section of its own)", .{ user, if (r.kind == call) "calls" else "uses the address of", target });
    if (r.kind == call and !isCode(to)) return try arena.print("'{s}' calls '{s}', which is no function", .{ user, target });
    if (r.kind == address and eql(u8, to.name, ".maps") and (place.symbol == null or r.addend != 0)) return try arena.print("'{s}' looks into the map '{s}', which only has an address as a whole", .{ user, target });
    // libbpf takes no local symbol of a function, but a place in the section.
    if (isCode(to)) if (place.symbol) |x| if (x.binding == .local) {
        r.target = .{ .section = place.section };
        r.addend += @intCast(place.at);
    };
    return null;
}

/// A type of which only the size is said.
pub fn hidden(btf: *Btf, name: []const u8, size: u64) Allocator.Error!Btf.Id {
    const id = try btf.reserve();
    try btf.setStruct(id, name, std.math.lossyCast(u32, size), false, &.{});
    return id;
}
pub fn number(btf: *Btf, name: []const u8, size: u64, bits: u32, signedness: std.lang.Signedness) Allocator.Error!Btf.Id {
    if (size > 16 or !std.math.isPowerOfTwo(size)) return hidden(btf, name, size);
    return btf.int(name, @intCast(size), bits, if (signedness == .signed) .signed else .unsigned);
}

/// Aro's types as those of `Btf`.
const Types = struct {
    m: *Module,
    arena: Allocator,
    btf: Btf,
    /// Structs and unions.
    known: std.AutoHashMapUnmanaged(u32, Btf.Id) = .empty,
    /// Those that so far only something points to. The kernel's types all hang together: what
    /// nobody looks into is only named.
    named: std.array_hash_map.Auto(u32, Named) = .empty,

    const Named = struct { id: Btf.Id, name: []const u8, is_union: bool };
    const Error = Allocator.Error;
    const Known = struct { kind: enum { function, variable }, section: ?[]const u8, type: QualType };

    fn sizeOf(t: *const Types, qt: QualType) Error!u64 {
        return if (qt.is(t.m.comp, .void)) 0 else qt.sizeofOrNull(t.m.comp) orelse 0;
    }
    fn prototypeOf(t: *Types, g: *const Known) Error!Btf.Id {
        return t.prototype(g.type, true, false);
    }
    fn mapOf(t: *Types, qt: QualType) Error!?Btf.Id {
        const base = qt.base(t.m.comp);
        return if (base.type == .@"struct") try t.record(base.qt, base.type.@"struct", false, false) else null;
    }
    fn key(qt: QualType) u32 {
        return @backingInt(qt._index);
    }
    fn finish(t: *Types) Error!void {
        for (t.named.values()) |x| try t.btf.setForward(x.id, x.name, x.is_union);
    }

    /// `far`: from inside of a struct. `pointed`: a pointer leads here.
    fn of(t: *Types, qt: QualType, far: bool, pointed: bool) Error!Btf.Id {
        var id = try t.plain(qt, far, pointed);
        if (qt.@"volatile") id = try t.btf.volatileOf(id);
        if (qt.@"const") id = try t.btf.constant(id);
        return id;
    }
    fn plain(t: *Types, qt: QualType, far: bool, pointed: bool) Error!Btf.Id {
        const comp = t.m.comp;
        const btf = &t.btf;
        switch (qt.type(comp)) {
            .void => return Btf.void_id,
            .bool => return btf.int("_Bool", 1, 8, .bool),
            .nullptr_t, .block => return btf.pointer(Btf.void_id),
            .int => |x| {
                const bits = x.bits(comp);
                const size = qt.sizeof(comp);
                const name = switch (x) {
                    .char => "char",
                    .schar => "signed char",
                    .uchar => "unsigned char",
                    .short => "short",
                    .ushort => "unsigned short",
                    .int => "int",
                    .uint => "unsigned int",
                    .long => "long",
                    .ulong => "unsigned long",
                    .long_long => "long long",
                    .ulong_long => "unsigned long long",
                    .int128 => "__int128",
                    .uint128 => "unsigned __int128",
                    .int24 => "__int24",
                    .uint24 => "__uint24",
                };
                return number(btf, name, size, bits, qt.signedness(comp));
            },
            .bit_int => |x| return number(btf, try t.arena.print("{s}_BitInt({d})", .{ if (x.signedness == .signed) "" else "unsigned ", x.bits }), qt.sizeof(comp), x.bits, x.signedness),
            .float => |x| {
                const size = qt.sizeof(comp);
                const name = switch (x) {
                    .double => "double",
                    .long_double => "long double",
                    else => try t.arena.print("{t}", .{x}),
                };
                return switch (size) {
                    2, 4, 8, 12, 16 => btf.float(name, @intCast(size)),
                    else => hidden(btf, name, size),
                };
            },
            .storage_float => |x| return hidden(btf, x.name(), 1),
            .atomic => |x| return t.of(x, far, pointed),
            .typeof => |x| return t.of(x.base, far, pointed),
            .typedef => |x| return btf.typedef(x.name.lookup(comp), try t.of(x.base, far, pointed)),
            .pointer => |x| return btf.pointer(try t.of(x.child, far, true)),
            .func => return t.prototype(qt, false, far),
            .complex => |x| return btf.array(try t.of(x, far, false), 2),
            .vector => |x| return btf.array(try t.of(x.elem, far, false), x.len),
            .array => |x| {
                const n = switch (x.len) {
                    .fixed, .static => |n| std.math.cast(u32, n) orelse return hidden(btf, "array", qt.sizeofOrNull(comp) orelse 0),
                    else => 0,
                };
                return btf.array(try t.of(x.elem, far, false), n);
            },
            .@"struct", .@"union" => |x| {
                if (!(far and pointed)) return t.record(qt, x, qt.type(comp) == .@"union", true);
                if (t.known.get(key(qt))) |id| return id;
                const gop = try t.named.getOrPut(t.arena, key(qt));
                // One without a name is known nowhere else.
                if (gop.found_existing) return gop.value_ptr.id;
                const name = recordName(x, comp);
                if (name.len == 0) {
                    _ = t.named.swapRemove(key(qt));
                    return t.record(qt, x, qt.type(comp) == .@"union", true);
                }
                gop.value_ptr.* = .{ .id = try btf.reserve(), .name = name, .is_union = qt.type(comp) == .@"union" };
                return gop.value_ptr.id;
            },
            .@"enum" => |x| return t.enumeration(x),
        }
    }
    fn recordName(x: aro.Type.Record, comp: *const aro.Compilation) []const u8 {
        const name = x.name.lookup(comp);
        return if (name.len != 0 and name[0] == '(') "" else name;
    }

    /// `far`: whether what its fields point to is only named; in a map that says what is in it.
    fn record(t: *Types, qt: QualType, x: aro.Type.Record, is_union: bool, far: bool) Error!Btf.Id {
        const comp = t.m.comp;
        const btf = &t.btf;
        const k = key(qt);
        if (t.known.get(k)) |id| return id;
        const layout = x.layout orelse {
            // Only declared, as far as this file goes.
            const name = recordName(x, comp);
            const id = if (t.named.get(k)) |y| y.id else try btf.reserve();
            _ = t.named.swapRemove(k);
            try btf.setForward(id, name, is_union);
            try t.known.put(t.arena, k, id);
            return id;
        };
        const id = if (t.named.get(k)) |y| y.id else try btf.reserve();
        _ = t.named.swapRemove(k);
        try t.known.put(t.arena, k, id);
        const size = layout.size_bits / 8;
        const has_bits = for (x.fields) |f| {
            if (f.bit_width.unpack() != null) break true;
        } else false;
        var members: std.ArrayList(Btf.Member) = .empty;
        // Beyond these a place cannot be written: only the size is said then.
        const most: u64 = if (has_bits) 0xff_ffff else std.math.maxInt(u32);
        if (layout.size_bits <= most and x.fields.len <= Btf.max_members) for (x.fields) |f| {
            const width = f.bit_width.unpack();
            // Without a name it is only room.
            if (width != null and (width.? == 0 or f.name_tok == 0 or f.layout.offset_bits == std.math.maxInt(u64))) continue;
            try members.append(t.arena, .{
                .name = if (f.name_tok == 0) "" else f.name.lookup(comp),
                .type = try t.of(f.qt, far, false),
                .at = @intCast(f.layout.offset_bits),
                .bits = @intCast(width orelse 0),
            });
        };
        try btf.setStruct(id, recordName(x, comp), std.math.lossyCast(u32, size), is_union, members.items);
        return id;
    }
    fn enumeration(t: *Types, x: aro.Type.Enum) Error!Btf.Id {
        const comp = t.m.comp;
        const tree = t.m.tree;
        const text = x.name.lookup(comp);
        const name = if (text.len != 0 and text[0] == '(') "" else text;
        const tag = x.tag orelse return t.btf.int(if (name.len == 0) "int" else name, 4, 32, .signed);
        const size = tag.sizeof(comp);
        const signed = tag.signedness(comp) == .signed;
        const nodes: []const aro.Tree.Node.Index = switch (x.decl_node.get(tree)) {
            .enum_decl => |d| d.fields,
            else => &.{},
        };
        var values: std.ArrayList(Btf.Value) = .empty;
        for (nodes) |n| {
            const f = switch (n.get(tree)) {
                .enum_field => |f| f,
                else => continue,
            };
            const v = tree.value_map.get(n) orelse break;
            const y: i64 = v.toInt(i64, comp) orelse break;
            // There is a kind for larger ones, but old kernels refuse all of it then.
            if (if (signed) y != @as(i32, @truncate(y)) else (y < 0 or y > std.math.maxInt(u32))) break;
            try values.append(t.arena, .{ .name = tree.tokSlice(f.name_tok), .value = y });
        } else if (values.items.len != 0 and values.items.len <= Btf.max_members and size <= 8)
            return t.btf.enumeration(name, @intCast(size), signed, values.items);
        return t.of(tag, false, false);
    }
    /// `whole`: of a function, whose parameters must have names.
    fn prototype(t: *Types, qt: QualType, whole: bool, far: bool) Error!Btf.Id {
        const comp = t.m.comp;
        const f = qt.get(comp, .func) orelse return t.btf.prototype(Btf.void_id, &.{});
        var params: std.ArrayList(Btf.Param) = .empty;
        for (f.params, 0..) |p, k| {
            if (p.qt.is(comp, .void)) continue;
            const name = p.name.lookup(comp);
            try params.append(t.arena, .{
                .name = if (!whole) "" else if (name.len == 0) try t.arena.print("arg{d}", .{k}) else name,
                .type = try t.of(p.qt, far, false),
            });
        }
        if (f.kind == .variadic) try params.append(t.arena, .{ .type = Btf.void_id });
        return t.btf.prototype(try t.of(f.return_type, far, false), params.items);
    }
};
