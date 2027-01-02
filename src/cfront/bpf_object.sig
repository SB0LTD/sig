//! What an object for Linux' eBPF needs besides the assembler's work: the types of the program
//! (`Btf`), by which libbpf knows maps and what the kernel has, and the forms of relocations that
//! libbpf takes. What it would refuse, or read in another way, is refused here with its name.

const std = @import("std");
const Allocator = std.mem.Allocator;
const sig_asm = @import("sig_asm");
const Btf = @import("Btf.sig");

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

/// Changes `out`; everything new is in `arena`. Not null: what is wrong with the program. `t`: the
/// types of the front end, `Types` in `bpf_types.sig`; `globals`: what the names of the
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
