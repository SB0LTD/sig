//! Compiled Windows resources: reads `.res` files and lays out the `.rsrc` section of an image.
//!
//! A `.res` file is a flat list of resources. An image has them as a tree with three levels:
//! type, name and language. At every level the entries with names come first, then those with
//! numbers, each group sorted.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{ OutOfMemory, InvalidResource, DuplicateResource, ResourcesTooLarge };

/// The type or the name of a resource.
pub const Id = union(enum) {
    number: u16,
    /// UTF-16 little endian, without the terminator.
    name: []const u8,

    pub fn order(a: Id, b: Id) std.math.Order {
        switch (a) {
            .number => |a_number| switch (b) {
                .number => |b_number| return std.math.order(a_number, b_number),
                .name => return .gt,
            },
            .name => |a_name| switch (b) {
                .number => return .lt,
                .name => |b_name| {
                    const len = @min(a_name.len, b_name.len);
                    var i: usize = 0;
                    while (i + 2 <= len) : (i += 2) {
                        const result = std.math.order(read16(a_name, i), read16(b_name, i));
                        if (result != .eq) return result;
                    }
                    return std.math.order(a_name.len, b_name.len);
                },
            },
        }
    }
};

pub const Resource = struct {
    type: Id,
    name: Id,
    language: u16,
    data: []const u8,

    fn lessThan(_: void, a: Resource, b: Resource) bool {
        return order(a, b) == .lt;
    }

    fn order(a: Resource, b: Resource) std.math.Order {
        const by_type = a.type.order(b.type);
        if (by_type != .eq) return by_type;
        const by_name = a.name.order(b.name);
        if (by_name != .eq) return by_name;
        return std.math.order(a.language, b.language);
    }
};

/// The type number of application manifests, RT_MANIFEST.
pub const manifest_type = 24;

fn read16(bytes: []const u8, offset: usize) u16 {
    return std.mem.readInt(u16, bytes[offset..][0..2], .little);
}

fn read32(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

fn write16(bytes: []u8, offset: usize, value: u16) void {
    std.mem.writeInt(u16, bytes[offset..][0..2], value, .little);
}

fn write32(bytes: []u8, offset: usize, value: u32) void {
    std.mem.writeInt(u32, bytes[offset..][0..4], value, .little);
}

/// The first entry of every `.res` file: an empty resource.
const signature = [_]u8{
    0, 0, 0, 0, 0x20, 0, 0, 0, 0xff, 0xff, 0, 0, 0xff, 0xff, 0, 0,
};

pub fn isRes(bytes: []const u8) bool {
    return bytes.len >= 32 and std.mem.startsWith(u8, bytes, &signature);
}

fn parseId(header: []const u8, offset: *usize) Error!Id {
    if (offset.* + 2 > header.len) return error.InvalidResource;
    if (read16(header, offset.*) == 0xffff) {
        if (offset.* + 4 > header.len) return error.InvalidResource;
        const number = read16(header, offset.* + 2);
        offset.* += 4;
        return .{ .number = number };
    }
    const start = offset.*;
    while (true) {
        if (offset.* + 2 > header.len) return error.InvalidResource;
        const unit = read16(header, offset.*);
        offset.* += 2;
        if (unit == 0) return .{ .name = header[start .. offset.* - 2] };
    }
}

/// Adds the resources of one `.res` file to `list`. They point into `bytes`.
pub fn parse(gpa: Allocator, bytes: []const u8, list: *std.ArrayList(Resource)) Error!void {
    if (!isRes(bytes)) return error.InvalidResource;
    var pos: usize = 32;
    while (pos + 8 <= bytes.len) {
        const data_size: usize = read32(bytes, pos);
        const header_size: usize = read32(bytes, pos + 4);
        if (header_size < 24 or header_size > bytes.len - pos) return error.InvalidResource;
        const header = bytes[pos..][0..header_size];
        const data_start = pos + header_size;
        if (data_size > bytes.len - data_start) return error.InvalidResource;

        var offset: usize = 8;
        const resource_type = try parseId(header, &offset);
        const name = try parseId(header, &offset);
        offset = std.mem.alignForward(usize, offset, 4);
        // Data version, memory flags, language, version, characteristics.
        if (offset + 16 > header.len) return error.InvalidResource;
        try list.append(gpa, .{
            .type = resource_type,
            .name = name,
            .language = read16(header, offset + 6),
            .data = bytes[data_start..][0..data_size],
        });
        pos = std.mem.alignForward(usize, data_start + data_size, 4);
    }
}

/// What the addresses in a tree of resources lead to, by the offsets of the addresses. Everything
/// from there to the end of the section.
pub const Targets = std.hash_map.Auto(u32, []const u8);

/// Adds the resources in the directory section of an object file to `list`. They point into
/// `bytes` and the contents of `targets`.
pub fn parseTree(gpa: Allocator, bytes: []const u8, targets: *const Targets, list: *std.ArrayList(Resource)) Error!void {
    var types: TreeTable = try .init(bytes, 0);
    while (try types.next()) |by_type| {
        if (!by_type.is_table) return error.InvalidResource;
        var names: TreeTable = try .init(bytes, by_type.offset);
        while (try names.next()) |by_name| {
            if (!by_name.is_table) return error.InvalidResource;
            var languages: TreeTable = try .init(bytes, by_name.offset);
            while (try languages.next()) |leaf| {
                if (leaf.is_table or leaf.id != .number or leaf.offset + 16 > bytes.len) return error.InvalidResource;
                const data = targets.get(@intCast(leaf.offset)) orelse return error.InvalidResource;
                const size = read32(bytes, leaf.offset + 4);
                if (size > data.len) return error.InvalidResource;
                try list.append(gpa, .{
                    .type = by_type.id,
                    .name = by_name.id,
                    .language = leaf.id.number,
                    .data = data[0..size],
                });
            }
        }
    }
}

/// One table of the tree, entry by entry.
const TreeTable = struct {
    bytes: []const u8,
    at: usize,
    left: usize,

    const Item = struct {
        id: Id,
        is_table: bool,
        offset: usize,
    };

    fn init(bytes: []const u8, offset: usize) Error!TreeTable {
        if (offset + 16 > bytes.len) return error.InvalidResource;
        const count = @as(usize, read16(bytes, offset + 12)) + read16(bytes, offset + 14);
        if (offset + 16 + (8 * count) > bytes.len) return error.InvalidResource;
        return .{ .bytes = bytes, .at = offset + 16, .left = count };
    }

    fn next(table: *TreeTable) Error!?Item {
        if (table.left == 0) return null;
        const bytes = table.bytes;
        const id = read32(bytes, table.at);
        const target = read32(bytes, table.at + 4);
        table.at += 8;
        table.left -= 1;
        const item_id: Id = if (id & 0x8000_0000 == 0)
            .{ .number = std.math.cast(u16, id) orelse return error.InvalidResource }
        else name: {
            const start: usize = id & 0x7fff_ffff;
            if (start + 2 > bytes.len) return error.InvalidResource;
            const len = 2 * @as(usize, read16(bytes, start));
            if (start + 2 + len > bytes.len) return error.InvalidResource;
            break :name .{ .name = bytes[start + 2 ..][0..len] };
        };
        return .{ .id = item_id, .is_table = target & 0x8000_0000 != 0, .offset = target & 0x7fff_ffff };
    }
};

pub const Built = struct {
    /// The contents of `.rsrc`. The addresses of the resources in it are relative to its start.
    bytes: []u8,
    /// Offsets of the 32-bit fields to which the address of the section has to be added.
    fixups: []u32,
};

fn idBytes(id: Id) usize {
    return switch (id) {
        .number => 0,
        .name => |name| 2 + name.len,
    };
}

const Layout = struct {
    bytes: []u8,
    string_pos: usize,

    fn directory(layout: *Layout, offset: usize, named: usize, numbered: usize) Error!void {
        write16(layout.bytes, offset + 12, std.math.cast(u16, named) orelse return error.ResourcesTooLarge);
        write16(layout.bytes, offset + 14, std.math.cast(u16, numbered) orelse return error.ResourcesTooLarge);
    }

    fn entry(layout: *Layout, offset: usize, id: Id, target: u32) void {
        switch (id) {
            .number => |number| write32(layout.bytes, offset, number),
            .name => |name| {
                write32(layout.bytes, offset, 0x8000_0000 | @as(u32, @intCast(layout.string_pos)));
                write16(layout.bytes, layout.string_pos, @intCast(name.len / 2));
                @memcpy(layout.bytes[layout.string_pos + 2 ..][0..name.len], name);
                layout.string_pos += 2 + name.len;
            },
        }
        write32(layout.bytes, offset + 4, target);
    }
};

/// Lays out the resource section. Sorts `list`.
/// After `error.DuplicateResource` the two equal resources are next to each other in it.
pub fn build(gpa: Allocator, list: []Resource) Error!Built {
    std.mem.sortUnstable(Resource, list, {}, Resource.lessThan);

    var types: usize = 0;
    var names: usize = 0;
    var strings: usize = 0;
    var data: usize = 0;
    for (list, 0..) |resource, i| {
        const same_type = i > 0 and list[i - 1].type.order(resource.type) == .eq;
        const same_name = same_type and list[i - 1].name.order(resource.name) == .eq;
        if (same_name and list[i - 1].language == resource.language) return error.DuplicateResource;
        if (!same_type) {
            types += 1;
            strings += idBytes(resource.type);
        }
        if (!same_name) {
            names += 1;
            strings += idBytes(resource.name);
        }
        data = std.mem.alignForward(usize, data, 8) + resource.data.len;
    }

    // The root, one table for each type, one for each name.
    const type_tables = 16 + (8 * types);
    const name_tables = type_tables + (16 * types) + (8 * names);
    const data_entries = name_tables + (16 * names) + (8 * list.len);
    const string_start = data_entries + (16 * list.len);
    const data_start = std.mem.alignForward(usize, string_start + strings, 8);
    const total = data_start + data;
    if (total > 0x7fff_ffff) return error.ResourcesTooLarge;

    var layout: Layout = .{ .bytes = try gpa.alloc(u8, total), .string_pos = string_start };
    @memset(layout.bytes, 0);
    const fixups = try gpa.alloc(u32, list.len);

    var root_entry: usize = 16;
    var type_table: usize = type_tables;
    var name_table: usize = name_tables;
    var data_pos: usize = data_start;
    var named_types: usize = 0;

    var t: usize = 0;
    while (t < list.len) {
        var t_end = t + 1;
        while (t_end < list.len and list[t_end].type.order(list[t].type) == .eq) t_end += 1;

        layout.entry(root_entry, list[t].type, 0x8000_0000 | @as(u32, @intCast(type_table)));
        root_entry += 8;
        if (list[t].type == .name) named_types += 1;

        var name_entry = type_table + 16;
        var named: usize = 0;
        var numbered: usize = 0;
        var n = t;
        while (n < t_end) {
            var n_end = n + 1;
            while (n_end < t_end and list[n_end].name.order(list[n].name) == .eq) n_end += 1;

            layout.entry(name_entry, list[n].name, 0x8000_0000 | @as(u32, @intCast(name_table)));
            name_entry += 8;
            if (list[n].name == .name) named += 1 else numbered += 1;

            try layout.directory(name_table, 0, n_end - n);
            for (list[n..n_end], n..) |resource, i| {
                const data_entry = data_entries + (16 * i);
                layout.entry(
                    name_table + 16 + (8 * (i - n)),
                    .{ .number = resource.language },
                    @intCast(data_entry),
                );
                data_pos = std.mem.alignForward(usize, data_pos, 8);
                write32(layout.bytes, data_entry, @intCast(data_pos));
                write32(layout.bytes, data_entry + 4, @intCast(resource.data.len));
                fixups[i] = @intCast(data_entry);
                @memcpy(layout.bytes[data_pos..][0..resource.data.len], resource.data);
                data_pos += resource.data.len;
            }
            name_table += 16 + (8 * (n_end - n));
            n = n_end;
        }
        try layout.directory(type_table, named, numbered);
        type_table = name_entry;
        t = t_end;
    }
    try layout.directory(0, named_types, types - named_types);
    return .{ .bytes = layout.bytes, .fixups = fixups };
}

const testing = std.testing;

fn testEntry(comptime data: []const u8, comptime type_number: u16, comptime language: u16) []const u8 {
    comptime {
        var bytes: [32 + ((data.len + 3) & ~@as(usize, 3))]u8 = @splat(0);
        write32(&bytes, 0, data.len);
        write32(&bytes, 4, 32);
        write16(&bytes, 8, 0xffff);
        write16(&bytes, 10, type_number);
        write16(&bytes, 12, 0xffff);
        write16(&bytes, 14, 1);
        write16(&bytes, 22, language);
        for (data, 0..) |byte, i| bytes[32 + i] = byte;
        const final = bytes;
        return &final;
    }
}

test "resources: a tree of types, names and languages" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    const file = comptime &signature ++ @as([16]u8, @splat(0)) ++
        testEntry("world", 24, 0x409) ++ testEntry("abc", 10, 0x409) ++ testEntry("hello", 24, 0x407);
    var list: std.ArrayList(Resource) = .empty;
    try parse(arena, file, &list);
    try testing.expectEqual(@as(usize, 3), list.items.len);

    const built = try build(arena, list.items);
    // Two types, both numbers.
    try testing.expectEqual(@as(u16, 0), read16(built.bytes, 12));
    try testing.expectEqual(@as(u16, 2), read16(built.bytes, 14));
    try testing.expectEqual(@as(u32, 10), read32(built.bytes, 16));
    try testing.expectEqual(@as(u32, 24), read32(built.bytes, 24));

    // Follow 24 / 1 / 0x409.
    const names: usize = read32(built.bytes, 28) & 0x7fff_ffff;
    try testing.expectEqual(@as(u32, 1), read32(built.bytes, names + 16));
    const languages: usize = read32(built.bytes, names + 20) & 0x7fff_ffff;
    try testing.expectEqual(@as(u16, 2), read16(built.bytes, languages + 14));
    try testing.expectEqual(@as(u32, 0x407), read32(built.bytes, languages + 16));
    try testing.expectEqual(@as(u32, 0x409), read32(built.bytes, languages + 24));
    const entry: usize = read32(built.bytes, languages + 28);
    const at: usize = read32(built.bytes, entry);
    try testing.expectEqual(@as(u32, 5), read32(built.bytes, entry + 4));
    try testing.expectEqualStrings("world", built.bytes[at..][0..5]);
}

test "resources: duplicates and damaged files" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    var list: std.ArrayList(Resource) = .empty;
    const file = comptime &signature ++ @as([16]u8, @splat(0)) ++ testEntry("a", 24, 1) ++ testEntry("b", 24, 1);
    try parse(arena, file, &list);
    try testing.expectError(error.DuplicateResource, build(arena, list.items));

    try testing.expectError(error.InvalidResource, parse(arena, file[0 .. file.len - 4], &list));
    try testing.expectError(error.InvalidResource, parse(arena, "no resources", &list));
}

test "resources: a tree read back" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    var given = [_]Resource{
        .{ .type = .{ .number = 24 }, .name = .{ .number = 1 }, .language = 0x409, .data = "manifest" },
        .{ .type = .{ .name = "T\x00" }, .name = .{ .name = "N\x00M\x00" }, .language = 0, .data = "x" },
        .{ .type = .{ .number = 10 }, .name = .{ .number = 7 }, .language = 0x407, .data = "" },
    };
    const built = try build(arena, &given);
    var targets: Targets = .empty;
    for (built.fixups) |offset| try targets.put(arena, offset, built.bytes[read32(built.bytes, offset)..]);
    var list: std.ArrayList(Resource) = .empty;
    try parseTree(arena, built.bytes, &targets, &list);
    try testing.expectEqual(given.len, list.items.len);
    // `build` has sorted them.
    for (given, list.items) |a, b| {
        try testing.expectEqual(std.math.Order.eq, a.order(b));
        try testing.expectEqualStrings(a.data, b.data);
    }
    // A directory without the address of a resource, and one that is cut off.
    var no_targets: Targets = .empty;
    try testing.expectError(error.InvalidResource, parseTree(arena, built.bytes, &no_targets, &list));
    try testing.expectError(error.InvalidResource, parseTree(arena, built.bytes[0..20], &targets, &list));
}
