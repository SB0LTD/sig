//! What the shared libraries of a link need from others: for `--no-allow-shlib-undefined`, and to
//! know which parts of the program they use.

arena: std.heap.ArenaAllocator,
list: std.ArrayList(Library) = .empty,
/// Every name that a library uses without defining it. The keys are in `arena`.
used: std.array_hash_map.String(void) = .empty,

const Libraries = @This();

pub const Library = struct {
    path: std.Build.Cache.Path,
    name: []const u8,
    /// The names of the libraries that it loads.
    needed: std.ArrayList([]const u8) = .empty,
    /// What it cannot be without.
    undefined: std.ArrayList([]const u8) = .empty,
};

pub fn init(gpa: Allocator) Libraries {
    return .{ .arena = .init(gpa) };
}

pub fn deinit(libraries: *Libraries, gpa: Allocator) void {
    libraries.list.deinit(gpa);
    libraries.used.deinit(gpa);
    libraries.arena.deinit();
}

/// `path` lives as long as the link.
pub fn add(libraries: *Libraries, gpa: Allocator, path: std.Build.Cache.Path, name: []const u8) Allocator.Error!void {
    const copy = try libraries.arena.allocator().dupe(u8, name);
    try libraries.list.append(gpa, .{ .path = path, .name = copy });
}

/// For the library of the last call of `add`.
pub fn addNeeded(libraries: *Libraries, name: []const u8) Allocator.Error!void {
    const arena = libraries.arena.allocator();
    const library = &libraries.list.items[libraries.list.items.len - 1];
    try library.needed.append(arena, try arena.dupe(u8, name));
}

/// For the library of the last call of `add`.
pub fn addUndefined(libraries: *Libraries, gpa: Allocator, name: []const u8, weak: bool) Allocator.Error!void {
    const arena = libraries.arena.allocator();
    const gop = try libraries.used.getOrPut(gpa, name);
    if (!gop.found_existing) {
        errdefer _ = libraries.used.pop();
        gop.key_ptr.* = try arena.dupe(u8, name);
    }
    if (weak) return;
    const library = &libraries.list.items[libraries.list.items.len - 1];
    try library.undefined.append(arena, gop.key_ptr.*);
}

/// Without a library that this one loads nobody knows what is missing.
pub fn isComplete(libraries: *const Libraries, library: *const Library) bool {
    for (library.needed.items) |name| {
        for (libraries.list.items) |*other| {
            if (std.mem.eql(u8, other.name, name)) break;
        } else return false;
    }
    return true;
}

test Libraries {
    const gpa = std.testing.allocator;
    var libraries: Libraries = .init(gpa);
    defer libraries.deinit(gpa);
    const path: std.Build.Cache.Path = .{ .root_dir = undefined, .sub_path = "liba.so" };
    try libraries.add(gpa, path, "liba.so");
    try libraries.addNeeded("libb.so");
    try libraries.addUndefined(gpa, "b", false);
    try libraries.addUndefined(gpa, "maybe", true);
    try std.testing.expect(!libraries.isComplete(&libraries.list.items[0]));
    try libraries.add(gpa, path, "libb.so");
    try std.testing.expect(libraries.isComplete(&libraries.list.items[0]));
    try std.testing.expectEqual(1, libraries.list.items[0].undefined.items.len);
    try std.testing.expect(libraries.used.contains("maybe"));
}

const std = @import("std");
const Allocator = std.mem.Allocator;
