//! One object file from several, which `ld -r` does for other formats, and from `.res` files.
//! `Linker.sig` reads the inputs and decides between COMDAT sections; this writes what is left. The
//! sections stay apart, so that whoever links the result can still leave some of them out.

const std = @import("std");
const mem = std.mem;
const Allocator = std.mem.Allocator;

pub const Linker = @import("Linker.sig");
pub const Machine = Linker.Machine;
pub const Input = Linker.Input;
const none = Linker.none;

const Merge = @This();

arena: Allocator,
l: *Linker,
/// What is in the file, by index in `Linker.sections`.
kept: std.ArrayList(u32) = .empty,
/// By index in `Linker.sections`: the number in the file, or 0.
numbers: []u32 = &.{},
/// By index in `Linker.sections`: the number of the symbol of the section.
section_symbols: []u32 = &.{},
/// By index in `Linker.symbols`: the number in the file.
symbols: []u32 = &.{},
records: std.ArrayList(Record) = .empty,
/// Weak symbols, whose auxiliary records need the numbers of others.
weak: std.ArrayList(Weak) = .empty,
/// Stands for symbols in sections that are not there anymore.
gone: u32 = none,
strings: std.ArrayList(u8) = .empty,

const Weak = struct { record: u32, fallback: u32 };

const Record = union(enum) {
    symbol: struct {
        name: []const u8,
        value: u32 = 0,
        /// From 1, 0 for undefined and common ones, -1 for numbers.
        section: i32 = 0,
        is_function: bool = false,
        class: Class,
        auxiliary: u8 = 0,
    },
    /// The auxiliary record of the symbol of a section, by index in `Linker.sections`.
    section: u32,
    /// That of a weak symbol: the number of its fallback.
    weak: u32,
};

const Class = enum(u8) { external = 2, static = 3, weak_external = 105 };

const flag = struct {
    const code: u32 = 0x20;
    const uninitialized: u32 = 0x80;
    const info: u32 = 0x200;
    const remove: u32 = 0x800;
    const comdat: u32 = 0x1000;
    const alignment: u32 = 0x00f0_0000;
    const more_relocs: u32 = 0x0100_0000;
};
const associative = 5;

/// More sections need the format of `/bigobj`.
const max_sections = 0xfeff;

const bigobj_class_id = [16]u8{
    0xc7, 0xa1, 0xba, 0xd1, 0xee, 0xba, 0xa9, 0x4b,
    0xaf, 0x20, 0xfa, 0xf6, 0x6a, 0xa4, 0xdc, 0xb8,
};

/// The bytes of the new object. `linker` was made with `makes_object`, and has all inputs.
pub fn merge(linker: *Linker) Linker.Error![]u8 {
    const arena = linker.arena;
    try linker.check();
    // Members of archives that the objects need.
    try linker.load();
    try linker.check();

    try leaveOutTypes(linker);
    for (linker.sections.items) |*section| section.live = section.state != .dropped;
    try linker.buildResources();
    try linker.check();

    var m: Merge = .{ .arena = arena, .l = linker };
    m.numbers = try arena.alloc(u32, linker.sections.items.len);
    @memset(m.numbers, 0);
    m.section_symbols = try arena.alloc(u32, linker.sections.items.len);
    @memset(m.section_symbols, none);
    m.symbols = try arena.alloc(u32, linker.symbols.items.len);
    @memset(m.symbols, none);
    for (linker.sections.items, 0..) |section, i| {
        if (!section.live or section.state == .dropped) continue;
        try m.kept.append(arena, @intCast(i));
        // One more is for the options, which come first.
        m.numbers[i] = @intCast(m.kept.items.len + m.firstNumber() - 1);
    }
    const bytes = try m.write();
    try linker.check();
    return bytes;
}

/// Types have numbers that start again in every object, and an object has one list of them.
fn leaveOutTypes(l: *Linker) Allocator.Error!void {
    var owner: ?usize = null;
    for (l.objects.items, 0..) |object, i| {
        const sections = l.sections.items[object.first_section..][0..object.section_count];
        const has_any = for (sections) |section| {
            if (section.state == .codeview and section.size > 0) break true;
        } else false;
        if (!has_any) continue;
        if (owner == null) {
            owner = i;
            continue;
        }
        try l.warn("{f}: its CodeView information is left out, because an object file can only have that of one source file", .{object});
        for (sections) |*section| {
            if (section.state == .codeview) section.state = .dropped;
        }
    }
}

fn hasOptions(m: *const Merge) bool {
    return m.l.directive_texts.items.len > 0;
}

/// The number of the first section that is not for the options.
fn firstNumber(m: *const Merge) u32 {
    return if (m.hasOptions()) 2 else 1;
}

fn add(m: *Merge, record: Record) Allocator.Error!u32 {
    const number: u32 = @intCast(m.records.items.len);
    try m.records.append(m.arena, record);
    return number;
}

/// Writes down the symbol `index` of the linker, if it is not there yet. Returns its number.
fn need(m: *Merge, index: u32) Linker.Error!u32 {
    if (m.symbols[index] != none) return m.symbols[index];
    const symbol = m.l.symbols.items[index];
    const class: Class = if (symbol.is_global) .external else .static;
    const number: u32 = switch (symbol.kind) {
        .defined => defined: {
            if (symbol.section == none or m.numbers[symbol.section] == 0) {
                // Its section lost against an equal one, or is of no use for the new object.
                if (!symbol.is_global) return m.needGone();
                break :defined try m.add(.{ .symbol = .{ .name = symbol.name, .class = .external } });
            }
            if (isSectionSymbol(m.l, symbol)) break :defined m.section_symbols[symbol.section];
            break :defined try m.add(.{ .symbol = .{
                .name = symbol.name,
                .value = @truncate(symbol.value),
                .section = @intCast(m.numbers[symbol.section]),
                .is_function = symbol.is_function,
                .class = class,
            } });
        },
        .absolute => try m.add(.{ .symbol = .{
            .name = symbol.name,
            .value = @truncate(symbol.value),
            .section = -1,
            .class = class,
        } }),
        .common => common: {
            if (symbol.value > std.math.maxInt(u32)) try m.l.fail("symbol {s} is too large", .{symbol.name});
            break :common try m.add(.{ .symbol = .{
                .name = symbol.name,
                .value = @truncate(symbol.value),
                .class = .external,
            } });
        },
        .undefined, .lazy => undefined_symbol: {
            if (symbol.kind == .undefined and symbol.fallback != none) {
                const record = try m.add(.{ .symbol = .{
                    .name = symbol.name,
                    .class = .weak_external,
                    .auxiliary = 1,
                } });
                try m.weak.append(m.arena, .{ .record = try m.add(.{ .weak = 0 }), .fallback = symbol.fallback });
                break :undefined_symbol record;
            }
            break :undefined_symbol try m.add(.{ .symbol = .{ .name = symbol.name, .class = .external } });
        },
    };
    m.symbols[index] = number;
    return number;
}

fn needGone(m: *Merge) Allocator.Error!u32 {
    if (m.gone == none) m.gone = try m.add(.{ .symbol = .{ .name = ".gone", .section = -1, .class = .static } });
    return m.gone;
}

fn isSectionSymbol(l: *const Linker, symbol: Linker.Symbol) bool {
    return !symbol.is_global and symbol.value == 0 and
        (symbol.name.len == 0 or mem.eql(u8, symbol.name, l.sections.items[symbol.section].name));
}

fn addSymbols(m: *Merge) Linker.Error!void {
    const l = m.l;
    // What every object promises holds for the new one.
    var features: u32 = 0xffff_ffff;
    for (l.objects.items) |object| features &= object.features;
    if (l.objects.items.len > 0 and features != 0) {
        _ = try m.add(.{ .symbol = .{ .name = "@feat.00", .value = features, .section = -1, .class = .static } });
    }
    for (m.kept.items) |index| {
        const section = l.sections.items[index];
        m.section_symbols[index] = try m.add(.{ .symbol = .{
            .name = section.name,
            .section = @intCast(m.numbers[index]),
            .class = .static,
            .auxiliary = 1,
        } });
        _ = try m.add(.{ .section = index });
        // The second symbol of a COMDAT section is the one that says which others are the same.
        if (section.leader != none) _ = try m.need(section.leader);
    }
    for (l.symbols.items[0..m.symbols.len], 0..) |symbol, i| {
        const wanted = switch (symbol.kind) {
            .defined => symbol.section != none and m.numbers[symbol.section] != 0 and
                (symbol.is_global or !isSectionSymbol(l, symbol)),
            .absolute, .common => symbol.is_global,
            // Also those that no section refers to: `_fltused` loads a part of the C runtime.
            .undefined => symbol.is_global and (symbol.referenced or symbol.fallback != none),
            .lazy => symbol.referenced,
        };
        if (wanted) _ = try m.need(@intCast(i));
    }
}

/// The options of all objects, for whoever links the new one.
fn options(m: *Merge) Allocator.Error![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    for (m.l.directive_texts.items) |raw| {
        const without_mark = mem.cutPrefix(u8, raw, "\xef\xbb\xbf") orelse raw;
        const part = mem.trim(u8, without_mark, " \x00");
        if (part.len == 0) continue;
        try text.append(m.arena, ' ');
        try text.appendSlice(m.arena, part);
    }
    return text.items;
}

/// Tables for control flow guard and exception handlers are lists of numbers of symbols.
fn renumbered(m: *Merge, section: Linker.Section) Linker.Error![]const u8 {
    const object = m.l.objects.items[section.object];
    const out = try m.arena.alloc(u8, section.data.len);
    var len: usize = 0;
    var at: usize = 0;
    while (at + 4 <= section.data.len) : (at += 4) {
        const old = get32(section.data, at);
        if (old >= object.symbols.len or object.symbols[old] == none) {
            try m.l.fail("{f}: section {s} is damaged", .{ object, section.name });
            return "";
        }
        const index = object.symbols[old];
        const symbol = m.l.symbols.items[index];
        // A function of its own that is gone needs no entry.
        if (!symbol.is_global and symbol.kind == .defined and symbol.section != none and
            m.numbers[symbol.section] == 0) continue;
        put32(out, len, try m.need(index));
        len += 4;
    }
    return out[0..len];
}

const Written = struct {
    header: [40]u8 = @splat(0),
    data: []const u8 = "",
    relocs: []const u8 = "",
};

fn write(m: *Merge) Linker.Error![]u8 {
    const arena = m.arena;
    const l = m.l;
    try m.addSymbols();
    try m.strings.appendNTimes(arena, 0, 4);

    var list: std.ArrayList(Written) = .empty;
    if (m.hasOptions()) {
        const text = try m.options();
        var written: Written = .{ .data = text };
        written.header[0..8].* = ".drectve".*;
        put32(&written.header, 16, @intCast(text.len));
        put32(&written.header, 36, flag.info | flag.remove | alignmentFlags(1));
        try list.append(arena, written);
    }
    for (m.kept.items) |index| {
        const section = l.sections.items[index];
        var written: Written = .{ .data = section.data };
        var size = section.size;
        if (section.state == .guard) {
            written.data = try m.renumbered(section);
            size = @intCast(written.data.len);
        }
        const count = Linker.relocCount(section);
        const is_long = count >= 0xffff;
        const relocs = try arena.alloc(u8, 10 * (count + @intFromBool(is_long)));
        written.relocs = relocs;
        // More of them than the header can count: the first one has the number.
        if (is_long) {
            @memset(relocs[0..10], 0);
            put32(relocs, 0, @intCast(count + 1));
        }
        for (0..count) |i| {
            const reloc = Linker.relocAt(section, i);
            const symbol = if (section.object == none)
                reloc.symbol
            else
                l.objects.items[section.object].symbols[reloc.symbol];
            const number = try m.need(symbol);
            if (number == m.gone and section.state == .active and !l.toleratesMissing(section)) {
                try l.fail("{f}: section {s} refers to {s}, which is in a section that is left out", .{
                    l.objects.items[section.object], section.name, l.symbols.items[symbol].name,
                });
            }
            const record = relocs[10 * (i + @intFromBool(is_long)) ..][0..10];
            put32(record, 0, reloc.offset);
            put32(record, 4, number);
            put16(record, 8, reloc.type);
        }
        try m.putName(written.header[0..8], section.name, true);
        put32(&written.header, 16, size);
        put16(&written.header, 32, @intCast(@min(count, 0xffff)));
        var flags = section.flags & ~(flag.alignment | flag.more_relocs | flag.comdat);
        flags |= alignmentFlags(section.alignment);
        if (section.selection != 0) flags |= flag.comdat;
        if (is_long) flags |= flag.more_relocs;
        put32(&written.header, 36, flags);
        try list.append(arena, written);
    }
    // More of them can come up here, and at the end every symbol has its number.
    var next_weak: usize = 0;
    while (next_weak < m.weak.items.len) : (next_weak += 1) {
        const weak = m.weak.items[next_weak];
        const number = try m.need(weak.fallback);
        m.records.items[weak.record] = .{ .weak = number };
    }

    const is_big = list.items.len > max_sections;
    var file: std.ArrayList(u8) = .empty;
    const header_size: usize = if (is_big) 56 else 20;
    try file.appendNTimes(arena, 0, header_size + (40 * list.items.len));
    for (list.items, 0..) |*written, i| {
        // Without contents in the file, that is all there is to say.
        if (written.data.len > 0) {
            try file.appendNTimes(arena, 0, mem.alignForward(usize, file.items.len, 4) - file.items.len);
            put32(&written.header, 20, try m.offset(file.items.len));
            try file.appendSlice(arena, written.data);
            // The file has all of it or nothing.
            const size = get32(&written.header, 16);
            if (written.data.len < size) try file.appendNTimes(arena, 0, size - written.data.len);
        }
        if (written.relocs.len > 0) {
            put32(&written.header, 24, try m.offset(file.items.len));
            try file.appendSlice(arena, written.relocs);
        }
        file.items[header_size + (40 * i) ..][0..40].* = written.header;
    }
    try file.appendNTimes(arena, 0, mem.alignForward(usize, file.items.len, 4) - file.items.len);

    const symbols_at = try m.offset(file.items.len);
    const machine = @backingInt(l.options.machine);
    if (is_big) {
        put16(file.items, 2, 0xffff);
        put16(file.items, 4, 2);
        put16(file.items, 6, machine);
        file.items[12..28].* = bigobj_class_id;
        put32(file.items, 44, @intCast(list.items.len));
        put32(file.items, 48, symbols_at);
        put32(file.items, 52, @intCast(m.records.items.len));
    } else {
        put16(file.items, 0, machine);
        put16(file.items, 2, @intCast(list.items.len));
        put32(file.items, 8, symbols_at);
        put32(file.items, 12, @intCast(m.records.items.len));
    }

    const record_size: usize = if (is_big) 20 else 18;
    const number_at: usize = if (is_big) 16 else 14;
    const start = file.items.len;
    try file.appendNTimes(arena, 0, record_size * m.records.items.len);
    for (m.records.items, 0..) |record, i| {
        const bytes = file.items[start + (record_size * i) ..][0..record_size];
        switch (record) {
            .symbol => |symbol| {
                try m.putName(bytes[0..8], symbol.name, false);
                put32(bytes, 8, symbol.value);
                if (is_big) put32(bytes, 12, @bitCast(symbol.section)) else put16(bytes, 12, @truncate(@as(u32, @bitCast(symbol.section))));
                put16(bytes, number_at, if (symbol.is_function) 0x20 else 0);
                bytes[number_at + 2] = @backingInt(symbol.class);
                bytes[number_at + 3] = symbol.auxiliary;
            },
            .section => |index| {
                const section = l.sections.items[index];
                const header = &list.items[m.numbers[index] - 1].header;
                put32(bytes, 0, get32(header, 16));
                put16(bytes, 4, get16(header, 32));
                put32(bytes, 8, section.checksum);
                bytes[14] = section.selection;
                if (section.selection != associative or section.parent == none) continue;
                const number = m.numbers[section.parent];
                put16(bytes, 12, @truncate(number));
                if (is_big) put16(bytes, 16, @truncate(number >> 16));
            },
            .weak => |fallback| {
                put32(bytes, 0, fallback);
                // The symbol is another name for its fallback.
                put32(bytes, 4, 3);
            },
        }
    }
    put32(m.strings.items, 0, try m.offset(m.strings.items.len));
    try file.appendSlice(arena, m.strings.items);
    return file.items;
}

fn offset(m: *Merge, value: usize) Linker.Error!u32 {
    return std.math.cast(u32, value) orelse {
        try m.l.fail("the object file is larger than 4 GB", .{});
        return error.LinkFailure;
    };
}

fn alignmentFlags(alignment: u32) u32 {
    return (@as(u32, @min(@ctz(alignment), 13)) + 1) << 20;
}

/// Names over 8 bytes are in the table of strings.
fn putName(m: *Merge, out: *[8]u8, name: []const u8, is_section: bool) Linker.Error!void {
    if (name.len <= 8 and !(is_section and mem.startsWith(u8, name, "/"))) {
        @memcpy(out[0..name.len], name);
        return;
    }
    const at = try m.offset(m.strings.items.len);
    try m.strings.appendSlice(m.arena, name);
    try m.strings.append(m.arena, 0);
    if (!is_section) return put32(out, 4, at);
    if (at < 10_000_000) {
        const text = try m.arena.print("/{d}", .{at});
        @memcpy(out[0..text.len], text);
        return;
    }
    const digits = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    out[0..2].* = "//".*;
    var rest: u64 = at;
    var i: usize = 8;
    while (i > 2) {
        i -= 1;
        out[i] = digits[@intCast(rest % 64)];
        rest /= 64;
    }
}

fn get16(bytes: []const u8, at: usize) u16 {
    return mem.readInt(u16, bytes[at..][0..2], .little);
}

fn get32(bytes: []const u8, at: usize) u32 {
    return mem.readInt(u32, bytes[at..][0..4], .little);
}

fn put16(bytes: []u8, at: usize, value: u16) void {
    mem.writeInt(u16, bytes[at..][0..2], value, .little);
}

fn put32(bytes: []u8, at: usize, value: u32) void {
    mem.writeInt(u32, bytes[at..][0..4], value, .little);
}

/// Whether the file is one object, and not an archive or resources.
pub fn isObject(bytes: []const u8) bool {
    return bytes.len >= 20 and !mem.startsWith(u8, bytes, "!<") and
        // Resources start with an empty one, whose header has 32 bytes.
        !(get32(bytes, 0) == 0 and get32(bytes, 4) == 32);
}

/// Whether the file is a `.res` file.
pub fn isResources(bytes: []const u8) bool {
    return bytes.len >= 32 and get32(bytes, 0) == 0 and get32(bytes, 4) == 32;
}

/// Makes one object of `inputs`. Messages are in `linker`, which the caller has the memory for.
pub fn run(arena: Allocator, linker: *Linker, machine: Machine, name: []const u8, is_mingw: bool, inputs: []const Input) Linker.Error![]u8 {
    linker.* = try .init(arena, .{
        .machine = machine,
        .name = name,
        .is_mingw = is_mingw,
        .makes_object = true,
        .no_default_libs = true,
    });
    for (inputs) |input| try linker.addInput(input);
    return merge(linker);
}

const testing = std.testing;
const Built = Linker.testing_only.Built;

const text_flags = 0x6000_0020;

fn testRun(arena: Allocator, linker: *Linker, inputs: []const Input) ![]u8 {
    return run(arena, linker, .x86_64, "all.obj", false, inputs) catch |err| {
        if (err == error.LinkFailure) for (linker.errors.items) |message| std.debug.print("error: {s}\n", .{message});
        return err;
    };
}

test "two objects in one, which links as they do" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    const a: Built = .{
        .sections = &.{
            .{
                .name = ".text",
                .data = &.{ 0xe8, 0, 0, 0, 0, 0xe8, 0, 0, 0, 0, 0xc3 },
                .flags = text_flags,
                .relocs = &.{
                    .{ .offset = 1, .symbol = 7, .type = 4 },
                    .{ .offset = 6, .symbol = 8, .type = 4 },
                },
            },
            .{ .name = ".text$inline", .data = &.{ 0x90, 0xc3 }, .flags = text_flags, .selection = 2 },
            .{ .name = ".drectve", .data = "-include:other ", .flags = 0xa00 },
        },
        .symbols = &.{
            .{ .name = "mainCRTStartup", .section = 1, .is_function = true },
            .{ .name = "an_inline_function", .section = 2 },
            .{ .name = "other" },
        },
    };
    const b: Built = .{
        .sections = &.{
            .{ .name = ".text", .data = &.{0xc3}, .flags = text_flags },
            .{ .name = ".text$inline", .data = &.{ 0x90, 0xc3 }, .flags = text_flags, .selection = 2 },
            .{ .name = ".xdata", .data = "unwind", .selection = 5, .parent = 2 },
            .{ .name = ".data", .data = &.{ 0, 0, 0, 0, 0, 0, 0, 0 }, .flags = 0xc000_0040, .relocs = &.{
                .{ .offset = 0, .symbol = 9, .type = 1 },
            } },
        },
        .symbols = &.{
            .{ .name = "other", .section = 1 },
            .{ .name = "an_inline_function", .section = 2 },
            .{ .name = "perhaps", .fallback = 8 },
        },
    };
    const linker = try arena.create(Linker);
    const merged = try testRun(arena, linker, &.{
        .{ .path = "a.obj", .bytes = try a.build(arena) },
        .{ .path = "b.obj", .bytes = try b.build(arena) },
    });
    // The options, then .text and .text$inline of the first, .text and .data of the second.
    try testing.expectEqual(@as(u16, 0x8664), get16(merged, 0));
    try testing.expectEqual(@as(u16, 5), get16(merged, 2));
    try testing.expectEqualStrings(".drectve", merged[20..28]);
    try testing.expectEqualStrings(" -include:other", merged[get32(merged, 20 + 20)..][0..15]);

    var second: Linker = try .init(arena, .{ .machine = .x86_64, .name = "a.exe" });
    try second.addInput(.{ .path = "all.obj", .bytes = merged });
    const image = second.link() catch |err| {
        for (second.errors.items) |message| std.debug.print("error: {s}\n", .{message});
        return err;
    };
    try testing.expect(mem.startsWith(u8, image, "MZ"));
    const other = second.symbolRva(second.find("other").?);
    const inline_function = second.symbolRva(second.find("an_inline_function").?);
    const start = second.symbolRva(second.find("mainCRTStartup").?);
    const code = image[second.outputs.items[0].file_offset..];
    try testing.expectEqual(inline_function, start +% 5 +% get32(code, start - 0x1000 + 1));
    try testing.expectEqual(other, start +% 10 +% get32(code, start - 0x1000 + 6));
    // The weak symbol still falls back to the other one.
    try testing.expectEqual(other, second.symbolRva(second.find("perhaps").?));
}

test "what cannot be in one object" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const bytes = try Linker.testProgram(arena);
    const linker = try arena.create(Linker);
    try testing.expectError(error.LinkFailure, run(arena, linker, .x86_64, "all.obj", false, &.{
        .{ .path = "a.obj", .bytes = bytes },
        .{ .path = "b.obj", .bytes = bytes },
    }));
    try testing.expect(mem.find(u8, linker.errors.items[0], "mainCRTStartup is defined more than once") != null);
}

test "names in the table of strings" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    var linker: Linker = try .init(arena, .{ .machine = .x86_64, .name = "" });
    var m: Merge = .{ .arena = arena, .l = &linker };
    try m.strings.appendNTimes(arena, 0, 4);
    var name: [8]u8 = @splat(0);
    try m.putName(&name, ".a_long_name", true);
    try testing.expectEqualStrings("/4", mem.sliceTo(&name, 0));
    try m.strings.appendNTimes(arena, 0, 10_000_000);
    const at = m.strings.items.len;
    name = @splat(0);
    try m.putName(&name, ".another_name", true);
    var number: usize = 0;
    for (name[2..]) |byte| {
        const digit: usize = switch (byte) {
            'A'...'Z' => byte - 'A',
            'a'...'z' => byte - 'a' + 26,
            '0'...'9' => byte - '0' + 52,
            else => return error.TestUnexpectedResult,
        };
        number = (number * 64) + digit;
    }
    try testing.expectEqual(at, number);
}
