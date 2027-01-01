//! An object file for Linux' eBPF from the functions and the data that Elf2 collected: sections,
//! symbols and relocations as libbpf expects them, and the program's types (`Btf`).
//!
//! What libbpf asks for:
//! - a function in a section other than `.text` is a program, and visible; those in `.text` are
//!   called by programs. A call within a section needs no relocation.
//! - a map is a visible variable in `.maps`, its type a struct whose fields say what it is.
//! - what the kernel has (`extern`) is a type in `.ksyms`, or in `.kconfig` for `CONFIG_*` and
//!   `LINUX_*`.
//! - data has no addresses in it: nobody would complete them. (`.maps` and `.struct_ops` may name
//!   programs.)

const std = @import("std");
const Allocator = std.mem.Allocator;

const Btf = @import("../cfront/Btf.sig");
const bpf = @import("bpf.sig");
const link = @import("../link.sig");
const Compilation = @import("../Compilation.sig");
const InternPool = @import("../InternPool.sig");
const Type = @import("../Type.sig");
const Value = @import("../Value.sig");
const Zcu = @import("../Zcu.sig");

/// Whether the output is one of these files.
pub fn writes(comp: *const Compilation) bool {
    const target = comp.getTarget();
    return target.cpu.arch.isBpf() and target.os.tag != .solana and
        comp.config.output_mode == .Obj and comp.config.have_zcu;
}

/// What code generation leaves for the end.
pub const State = struct {
    /// By `link.File.SymbolId`: declarations of what the kernel has.
    externs: std.AutoHashMapUnmanaged(u32, InternPool.Nav.Index) = .empty,
    lines: std.AutoHashMapUnmanaged(InternPool.Nav.Index, []const Line) = .empty,

    /// The instructions from `at` (counted in places of 8 bytes) on come from there; lines from
    /// the function's declaration.
    pub const Line = struct { at: u32, line: u32, column: u32 };

    pub fn deinit(s: *State, gpa: Allocator) void {
        s.externs.deinit(gpa);
        var it = s.lines.valueIterator();
        while (it.next()) |x| gpa.free(x.*);
        s.lines.deinit(gpa);
        s.* = undefined;
    }
    pub fn declare(s: *State, gpa: Allocator, symbol: link.File.SymbolId, nav: InternPool.Nav.Index) Allocator.Error!void {
        try s.externs.put(gpa, @backingInt(symbol), nav);
    }
    /// Takes `lines`.
    pub fn describe(s: *State, gpa: Allocator, nav: InternPool.Nav.Index, lines: []const Line) Allocator.Error!void {
        errdefer gpa.free(lines);
        const gop = try s.lines.getOrPut(gpa, nav);
        if (gop.found_existing) gpa.free(gop.value_ptr.*);
        gop.value_ptr.* = lines;
    }
    /// Whether an undefined symbol is something of the kernel.
    pub fn knows(s: *const State, symbol: u32, name: []const u8) bool {
        return s.externs.contains(symbol) or std.mem.eql(u8, name, throw);
    }
};
/// The kernel's function that ends a program from inside of a function it called (since 6.7):
/// `@trap` there.
pub const throw = "bpf_throw";

/// A function, a constant or a variable.
pub const Piece = struct {
    /// Its own copy.
    bytes: []u8,
    code: bool,
    write: bool,
    alignment: u64,
    section: []const u8,
    name: []const u8,
    exported: enum { no, strong, weak } = .no,
    of: union(enum) { none, nav: InternPool.Nav.Index, value: InternPool.Index },

    section_index: u16 = 0,
    at: u64 = 0,
    symbol: u32 = 0,
};
pub const Other = struct {
    name: []const u8,
    nav: ?InternPool.Nav.Index,
    weak: bool,
};
pub const Ref = struct {
    /// Of the pieces.
    from: u32,
    at: u64,
    kind: std.elf.R_BPF,
    to: union(enum) { piece: u32, other: u32 },
    addend: i64,
};

const maps = ".maps";

/// The file, for the caller to free.
pub fn write(comp: *Compilation, state: *const State, pieces: []Piece, others: []const Other, refs: []const Ref) (Allocator.Error || error{AlreadyReported})![]u8 {
    const gpa = comp.gpa;
    const diags = &comp.link_diags;
    const zcu = comp.zcu.?;
    const ip = &zcu.intern_pool;
    const endian = comp.getTarget().cpu.arch.endian();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var failed = false;

    // Sections, in the order they come up.
    const Section = struct { code: bool, write: bool = false, alignment: u64 = 1, size: u64 = 0, bytes: []u8 = &.{} };
    var sections: std.array_hash_map.String(Section) = .empty;
    for (pieces) |*p| {
        // Addresses in constants are refused below, so nobody has to write to them.
        if (std.mem.startsWith(u8, p.section, ".data.rel.ro")) p.section = ".rodata";
        // libbpf gives variables that start as zeros a map of their own, by this name.
        if (std.mem.eql(u8, p.section, ".data") and p.write and std.mem.allEqual(u8, p.bytes, 0)) p.section = ".bss";
        const gop = try sections.getOrPut(arena, p.section);
        const s = gop.value_ptr;
        if (!gop.found_existing) s.* = .{ .code = p.code };
        if (s.code != p.code) {
            diags.addError("eBPF: the section {q} has code and data", .{p.section});
            failed = true;
        }
        s.write = s.write or p.write;
        s.alignment = @max(s.alignment, p.alignment);
        p.section_index = @intCast(gop.index);
        p.at = std.mem.alignForward(u64, s.size, @max(p.alignment, 1));
        s.size = p.at + p.bytes.len;
        if (std.mem.eql(u8, p.section, maps)) switch (p.of) {
            // libbpf takes no other, and gives it this name.
            .nav => |nav| {
                if (p.exported == .no) p.name = ip.getNav(nav).name.toSlice(ip);
                p.exported = .strong;
            },
            else => {},
        };
    }

    // Symbols: the local ones first.
    var symbols: std.ArrayList(bpf.Object.Symbol) = .empty;
    // The address of a function that others do not see is a place in this section for libbpf: it
    // takes no local symbol of a function there.
    const text_symbol = 0;
    if (sections.getIndex(".text")) |k| try symbols.append(arena, .{ .name = "", .section = @intCast(k), .kind = .section, .bind = .local });
    for ([_]bool{ true, false }) |local| for (pieces) |*p| {
        const visible = p.exported != .no or (p.code and !std.mem.eql(u8, p.section, ".text"));
        if (visible == local) continue;
        p.symbol = @intCast(symbols.items.len);
        const buf = try arena.create([127]u8);
        try symbols.append(arena, .{
            .name = if (p.exported != .no) p.name else Btf.cName(p.name, buf),
            .section = p.section_index,
            .value = p.at,
            .size = p.bytes.len,
            .kind = if (p.code) .code else .data,
            .bind = if (local) .local else if (p.exported == .weak) .weak else .global,
        });
    };
    // They are found by their names.
    var seen: std.array_hash_map.String(void) = .empty;
    for (symbols.items) |x| if (x.bind != .local and (try seen.getOrPut(arena, x.name)).found_existing) {
        diags.addError("eBPF: two things are called {q}", .{x.name});
        failed = true;
    };
    const first_other: u32 = @intCast(symbols.items.len);
    for (others) |x| try symbols.append(arena, .{ .name = x.name, .section = null, .bind = if (x.weak) .weak else .global });

    var relocs: std.ArrayList(bpf.Object.Reloc) = .empty;
    for (refs) |r| {
        const from = &pieces[r.from];
        const place = from.bytes[@intCast(r.at)..];
        var addend = r.addend;
        var by_section = false;
        switch (r.to) {
            .piece => |k| {
                const to = &pieces[k];
                if (r.kind == .@"64_32") {
                    if (!to.code) {
                        diags.addError("eBPF: {q} calls {q}, which is no function", .{ from.name, to.name });
                        failed = true;
                        continue;
                    }
                    if (to.section_index == from.section_index) {
                        const far = @divExact(@as(i64, @intCast(to.at)) + r.addend - @as(i64, @intCast(from.at + r.at)), 8) - 1;
                        std.mem.writeInt(i32, place[4..8], @intCast(far), endian);
                        continue;
                    }
                } else if (!from.code) {
                    if (!std.mem.eql(u8, from.section, maps) and !std.mem.startsWith(u8, from.section, ".struct_ops")) {
                        diags.addError("eBPF: {q} has the address of {q} in it; only code can have addresses", .{ from.name, to.name });
                        failed = true;
                        continue;
                    }
                    // Only what is meant counts there, not a place in it.
                    if (r.addend != 0) {
                        diags.addError("eBPF: {q} looks into {q}, which only has an address as a whole there", .{ from.name, to.name });
                        failed = true;
                        continue;
                    }
                } else if (to.code and !std.mem.eql(u8, to.section, ".text")) {
                    diags.addError("eBPF: {q} uses the address of {q}, which is a program and no function (it has a section of its own)", .{ from.name, to.name });
                    failed = true;
                    continue;
                } else if (to.code) {
                    by_section = true;
                    addend += @intCast(to.at);
                } else if (std.mem.eql(u8, to.section, maps) and r.addend != 0) {
                    diags.addError("eBPF: {q} looks into the map {q}, which only has an address as a whole", .{ from.name, to.name });
                    failed = true;
                    continue;
                }
            },
            .other => |k| {
                const x = &others[k];
                const is_function = if (x.nav) |nav| ip.isFunctionType(ip.getNav(nav).resolved.?.type) else true;
                if (!from.code or (r.kind == .@"64_32") != is_function) {
                    diags.addError("eBPF: this use of the kernel's {q}, by {q}, is not supported", .{ x.name, from.name });
                    failed = true;
                    continue;
                }
            },
        }
        if (!bpf.putImplicitAddend(r.kind, place, addend, endian)) {
            diags.addError("eBPF: {q} has an address out of reach", .{from.name});
            failed = true;
            continue;
        }
        try relocs.append(arena, .{
            .section = from.section_index,
            .at = from.at + r.at,
            .symbol = switch (r.to) {
                .piece => |k| if (by_section) text_symbol else pieces[k].symbol,
                .other => |k| first_other + k,
            },
            .kind = r.kind,
        });
    }

    for (sections.values()) |*s| {
        s.bytes = try arena.alloc(u8, @intCast(s.size));
        @memset(s.bytes, 0);
    }
    for (pieces) |p| @memcpy(sections.values()[p.section_index].bytes[@intCast(p.at)..][0..p.bytes.len], p.bytes);

    var types: Types = .{ .btf = try .init(gpa, endian), .zcu = zcu, .arena = arena };
    defer types.btf.deinit();
    const btf = &types.btf;
    var described: std.ArrayList(Btf.Ext.Section) = .empty;
    for (sections.keys(), sections.values(), 0..) |name, s, k| {
        var funcs: std.ArrayList(Btf.Ext.Func) = .empty;
        var lines: std.ArrayList(Btf.Ext.Line) = .empty;
        var entries: std.ArrayList(Btf.Entry) = .empty;
        // The pieces of a section are in the order of their places.
        for (pieces) |*p| if (p.section_index == k and p.bytes.len != 0) {
            const symbol = &symbols.items[p.symbol];
            const linkage: Btf.Linkage = if (symbol.bind == .local) .static else .global;
            if (s.code) {
                try funcs.append(arena, .{ .at = @intCast(p.at), .type = try btf.function(symbol.name, try types.proto(p.of), linkage) });
                try addLines(zcu, state, btf, arena, p, &lines);
                continue;
            }
            const ty: ?Type = switch (p.of) {
                .none => null,
                .nav => |nav| .fromInterned(ip.getNav(nav).resolved.?.type),
                .value => |v| .fromInterned(ip.typeOf(v)),
            };
            const id = if (ty) |t| try types.of(t) else try types.hidden("data", p.bytes.len);
            if (std.mem.eql(u8, name, maps)) {
                if (ty == null or ty.?.zigTypeTag(zcu) != .@"struct") {
                    diags.addError("eBPF: the map {q} must be a struct", .{p.name});
                    failed = true;
                } else if (unknownSize(zcu, ty.?)) |t| {
                    diags.addError("eBPF: the map {q} names the type '{f}', whose size nothing asked for: use @sizeOf of it once (std.os.linux.BPF.kern.Map does)", .{ p.name, t.fmt(zcu) });
                    failed = true;
                }
            }
            try entries.append(arena, .{
                .type = try btf.variable(symbol.name, id, linkage),
                .at = @intCast(p.at),
                .size = @intCast(p.bytes.len),
            });
        };
        if (entries.items.len != 0) _ = try btf.section(name, @intCast(s.size), entries.items);
        if (funcs.items.len != 0) try described.append(arena, .{ .name = try btf.string(name), .funcs = funcs.items, .lines = lines.items });
    }
    // libbpf looks up what the kernel has by these.
    for ([_]bool{ false, true }) |config| {
        var entries: std.ArrayList(Btf.Entry) = .empty;
        for (others) |x| {
            if (isConfig(x.name) != config) continue;
            const ty: ?Type = if (x.nav) |nav| .fromInterned(ip.getNav(nav).resolved.?.type) else null;
            const is_function = ty == null or ty.?.zigTypeTag(zcu) == .@"fn";
            if (!Btf.isName(x.name) or (config and is_function)) {
                diags.addError("eBPF: {q} is no name for something of the kernel", .{x.name});
                failed = true;
                continue;
            }
            const id = if (is_function)
                try btf.function(x.name, if (ty) |t| try types.prototype(t) else try btf.prototype(Btf.void_id, &.{.{ .name = "cookie", .type = try btf.int("u64", 8, 64, .unsigned) }}), .external)
            else
                try btf.variable(x.name, if (config) try types.of(ty.?) else try btf.constant(try types.of(ty.?)), .external);
            try entries.append(arena, .{ .type = id, .at = 0, .size = if (is_function) 0 else @intCast(if (ty.?.zigTypeTag(zcu) == .@"opaque") 0 else ty.?.abiSize(zcu)) });
        }
        if (entries.items.len != 0) _ = try btf.section(if (config) ".kconfig" else ".ksyms", 0, entries.items);
    }
    if (failed) return error.AlreadyReported;

    // All lines, or none: the kernel wants one for every function then.
    for (described.items) |s| if (s.lines.len == 0) {
        for (described.items) |*x| x.lines = &.{};
        break;
    };
    const ext: []const u8 = if (described.items.len == 0) &.{} else try Btf.finishExt(arena, endian, described.items);
    const btf_bytes = try btf.finish();
    defer gpa.free(btf_bytes);
    const list = try arena.alloc(bpf.Object.Section, sections.count());
    for (list, sections.keys(), sections.values()) |*to, name, s| to.* = .{ .name = name, .code = s.code, .write = s.write, .alignment = s.alignment, .bytes = s.bytes };
    return bpf.object(gpa, .{
        .endian = endian,
        .sections = list,
        .symbols = symbols.items,
        .relocs = relocs.items,
        .btf = btf_bytes,
        .btf_ext = ext,
    });
}
fn isConfig(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "CONFIG_") or std.mem.startsWith(u8, name, "LINUX_");
}

/// The lines of a function: one for its first instruction, then where they change.
fn addLines(zcu: *Zcu, state: *const State, btf: *Btf, arena: Allocator, p: *const Piece, out: *std.ArrayList(Btf.Ext.Line)) Allocator.Error!void {
    const nav = switch (p.of) {
        .nav => |x| x,
        else => return,
    };
    const file = zcu.navFileScope(nav);
    if (file.mod.?.strip) return;
    const name = try btf.string(file.sub_file_path);
    // Lines count from 1.
    const first = zcu.navSrcLine(nav) + 1;
    try out.append(arena, .{ .at = @intCast(p.at), .file = name, .line = first, .column = 1 });
    for (state.lines.get(nav) orelse &.{}) |x| {
        const at: u32 = @intCast(p.at + 8 * @as(u64, x.at));
        if (8 * @as(u64, x.at) >= p.bytes.len) break;
        const line: Btf.Ext.Line = .{ .at = at, .file = name, .line = first + x.line, .column = x.column + 1 };
        const last = &out.items[out.items.len - 1];
        // One for each place, the last that was said.
        if (last.at == at) last.* = line else try out.append(arena, line);
    }
}

/// The compiler's types as those of `Btf`.
const Types = struct {
    btf: Btf,
    zcu: *Zcu,
    arena: Allocator,
    known: std.AutoHashMapUnmanaged(InternPool.Index, Btf.Id) = .empty,

    const Error = Allocator.Error;

    fn print(t: *Types, ty: Type) Error![]const u8 {
        return t.arena.print("{f}", .{ty.fmt(t.zcu)});
    }
    /// Only its size.
    fn hidden(t: *Types, name: []const u8, size: u64) Error!Btf.Id {
        const id = try t.btf.reserve();
        try t.btf.setStruct(id, name, std.math.lossyCast(u32, size), false, &.{});
        return id;
    }
    /// Of a value in memory.
    fn of(t: *Types, ty: Type) Error!Btf.Id {
        if (t.known.get(ty.toIntern())) |id| return id;
        const id = try t.make(ty);
        try t.known.put(t.arena, ty.toIntern(), id);
        return id;
    }
    fn whole(t: *Types, ty: Type, info: InternPool.Key.IntType) Error!Btf.Id {
        const size = ty.abiSize(t.zcu);
        if (size > 16 or !std.math.isPowerOfTwo(size)) return t.hidden(try t.print(ty), size);
        return t.btf.int(try t.print(ty), @intCast(size), info.bits, if (info.signedness == .signed) .signed else .unsigned);
    }
    fn make(t: *Types, ty: Type) Error!Btf.Id {
        const zcu = t.zcu;
        const ip = &zcu.intern_pool;
        const btf = &t.btf;
        const tag = ty.zigTypeTag(zcu);
        switch (tag) {
            .void, .noreturn => return Btf.void_id,
            .@"opaque" => {
                if (ty.toIntern() == .anyopaque_type) return Btf.void_id;
                return btf.forward(ty.containerTypeName(ip).name.toSlice(ip), false);
            },
            .@"fn" => return t.prototype(ty),
            .pointer => {
                const pointee = ty.childType(zcu);
                var to = try t.of(pointee);
                if (ty.isConstPtr(zcu)) to = try btf.constant(to);
                const p = try btf.pointer(to);
                if (!ty.isSlice(zcu)) return p;
                const id = try btf.reserve();
                const size: u32 = @intCast(ty.abiSize(zcu));
                try btf.setStruct(id, try t.print(ty), size, false, &.{
                    .{ .name = "ptr", .type = p, .at = 0 },
                    .{ .name = "len", .type = try btf.int("usize", size / 2, size * 4, .unsigned), .at = size * 4 },
                });
                return id;
            },
            else => {},
        }
        if (!hasLayout(zcu, ty)) return switch (tag) {
            .@"struct", .@"union" => btf.forward(try t.nameOf(ty), tag == .@"union"),
            else => Btf.void_id,
        };
        if (!ty.hasRuntimeBits(zcu)) return switch (tag) {
            .@"struct" => t.hidden(try t.nameOf(ty), 0),
            else => Btf.void_id,
        };
        const size = ty.abiSize(zcu);
        switch (tag) {
            .bool => return btf.int("bool", 1, 8, .bool),
            .int => return t.whole(ty, ty.intInfo(zcu)),
            .float => return switch (size) {
                2, 4, 8, 12, 16 => btf.float(try t.print(ty), @intCast(size)),
                else => t.hidden(try t.print(ty), size),
            },
            .optional => if (ty.isPtrLikeOptional(zcu)) return t.of(ty.optionalChild(zcu)),
            .array => {
                const count = std.math.cast(u32, ty.arrayLenIncludingSentinel(zcu));
                if (count) |n| return btf.array(try t.of(ty.childType(zcu)), n);
            },
            .@"enum" => {
                const e = ip.loadEnumType(ty.toIntern());
                const info = ty.intInfo(zcu);
                if (size <= 8 and info.bits <= 32 and e.field_names.len <= Btf.max_members and e.field_names.len != 0) {
                    const values = try t.arena.alloc(Btf.Value, e.field_names.len);
                    for (values, e.field_names.get(ip), 0..) |*v, name, k| v.* = .{
                        .name = name.toSlice(ip),
                        .value = if (e.field_values.len == 0) @intCast(k) else number(zcu, .fromInterned(e.field_values.get(ip)[k]), info.signedness),
                    };
                    return btf.enumeration(try t.nameOf(ty), @intCast(size), info.signedness == .signed, values);
                }
                return t.whole(ty, info);
            },
            .@"struct" => {
                if (ty.containerLayout(zcu) == .@"bitpack") return t.whole(ty, ty.intInfo(zcu));
                const n = ty.structFieldCount(zcu);
                if (n > Btf.max_members or size > std.math.maxInt(u32) / 8) return t.hidden(try t.nameOf(ty), size);
                // It may lead back to itself.
                const id = try btf.reserve();
                try t.known.put(t.arena, ty.toIntern(), id);
                var members: std.ArrayList(Btf.Member) = .empty;
                for (0..n) |k| {
                    const field = ty.fieldType(k, zcu);
                    if (ty.structFieldIsComptime(k, zcu) or !field.hasRuntimeBits(zcu)) continue;
                    try members.append(t.arena, .{
                        .name = if (ty.structFieldName(k, zcu).unwrap()) |x| x.toSlice(ip) else try t.arena.print("_{d}", .{k}),
                        .type = try t.of(field),
                        .at = @intCast(8 * ty.structFieldOffset(k, zcu)),
                    });
                }
                std.mem.sort(Btf.Member, members.items, {}, struct {
                    fn less(_: void, a: Btf.Member, b: Btf.Member) bool {
                        return a.at < b.at;
                    }
                }.less);
                try btf.setStruct(id, try t.nameOf(ty), @intCast(size), false, members.items);
                return id;
            },
            .@"union" => {
                if (ty.containerLayout(zcu) == .@"bitpack") return t.whole(ty, ty.intInfo(zcu));
                const u = ip.loadUnionType(ty.toIntern());
                if (ty.unionTagTypeRuntime(zcu) != null or u.field_types.len > Btf.max_members or size > std.math.maxInt(u32)) return t.hidden(try t.nameOf(ty), size);
                const id = try btf.reserve();
                try t.known.put(t.arena, ty.toIntern(), id);
                const names = ip.loadEnumType(u.enum_tag_type).field_names.get(ip);
                var members: std.ArrayList(Btf.Member) = .empty;
                for (u.field_types.get(ip), names) |field, name| {
                    const x: Type = .fromInterned(field);
                    if (x.hasRuntimeBits(zcu)) try members.append(t.arena, .{ .name = name.toSlice(ip), .type = try t.of(x), .at = 0 });
                }
                try btf.setStruct(id, try t.nameOf(ty), @intCast(size), true, members.items);
                return id;
            },
            else => {},
        }
        return t.hidden(try t.print(ty), size);
    }
    /// The kernel's own types are known by the short name.
    fn nameOf(t: *Types, ty: Type) Error![]const u8 {
        const ip = &t.zcu.intern_pool;
        return switch (ip.indexToKey(ty.toIntern())) {
            .struct_type, .union_type, .enum_type => ty.containerTypeName(ip).name.toSlice(ip),
            else => t.print(ty),
        };
    }
    fn number(zcu: *Zcu, v: Value, signedness: std.lang.Signedness) i64 {
        return if (signedness == .signed) v.toSignedInt(zcu) else @bitCast(v.toUnsignedInt(zcu));
    }
    /// Of a function type.
    fn prototype(t: *Types, ty: Type) Error!Btf.Id {
        const zcu = t.zcu;
        const ip = &zcu.intern_pool;
        const info = zcu.typeToFunc(ty).?;
        const types = info.param_types.get(ip);
        var params: std.ArrayList(Btf.Param) = .empty;
        // The language's own convention takes values apart: only that there are arguments is true.
        const word = if (info.cc == .auto) try t.btf.int("u64", 8, 64, .unsigned) else 0;
        for (types, 0..) |x, k| {
            const p: Type = .fromInterned(x);
            if (!hasLayout(zcu, p) or !p.hasRuntimeBits(zcu)) continue;
            if (info.cc == .auto and params.items.len == 5) break;
            try params.append(t.arena, .{
                .name = try t.arena.print("arg{d}", .{k}),
                .type = if (info.cc == .auto) word else try t.of(p),
            });
        }
        const ret: Type = .fromInterned(info.return_type);
        const has = hasLayout(zcu, ret) and ret.hasRuntimeBits(zcu);
        if (info.is_var_args) try params.append(t.arena, .{ .type = Btf.void_id });
        return t.btf.prototype(if (!has) Btf.void_id else if (info.cc == .auto) word else try t.of(ret), params.items);
    }
    fn proto(t: *Types, x: @FieldType(Piece, "of")) Error!Btf.Id {
        return switch (x) {
            .nav => |nav| t.prototype(.fromInterned(t.zcu.intern_pool.getNav(nav).resolved.?.type)),
            else => t.btf.prototype(Btf.void_id, &.{}),
        };
    }
};

/// What a map's fields point to says the sizes of its keys and values: the first that has none.
fn unknownSize(zcu: *Zcu, map: Type) ?Type {
    for (0..map.structFieldCount(zcu)) |k| {
        var field = map.fieldType(k, zcu);
        if (field.zigTypeTag(zcu) == .optional) field = field.optionalChild(zcu);
        if (field.zigTypeTag(zcu) != .pointer) continue;
        const to = field.childType(zcu);
        switch (to.zigTypeTag(zcu)) {
            .@"opaque", .@"fn" => {},
            else => if (!hasLayout(zcu, to)) return to,
        }
    }
    return null;
}
/// Whether something asked for the size of this type.
fn hasLayout(zcu: *Zcu, ty: Type) bool {
    const ip = &zcu.intern_pool;
    return switch (ip.indexToKey(ty.toIntern())) {
        .array_type => |x| hasLayout(zcu, .fromInterned(x.child)),
        .vector_type => |x| hasLayout(zcu, .fromInterned(x.child)),
        .opt_type => |x| hasLayout(zcu, .fromInterned(x)),
        .error_union_type => |x| hasLayout(zcu, .fromInterned(x.payload_type)),
        .tuple_type => |x| for (x.types.get(ip)) |f| {
            if (!hasLayout(zcu, .fromInterned(f))) break false;
        } else true,
        .struct_type => ip.loadStructType(ty.toIntern()).want_layout,
        .union_type => ip.loadUnionType(ty.toIntern()).want_layout,
        .enum_type => ip.loadEnumType(ty.toIntern()).want_layout,
        .opaque_type => false,
        else => true,
    };
}
