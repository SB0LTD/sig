//! `LC_LINKER_OPTION`: options that an object file has for the linker. Compilers for C, Objective-C
//! and Swift ask for the libraries of imported modules this way.

const std = @import("std");
const macho = std.macho;
const mem = std.mem;

pub const Option = union(enum) {
    library: Library,
    framework: Library,
    /// Not an option that an object may have.
    unknown: []const u8,

    pub const Library = struct {
        name: []const u8,
        needed: bool = false,
        weak: bool = false,
    };
};

/// Size of the command without its strings: the type, the size and the number of strings.
const header_size = 12;

/// The options of one load command.
pub const Iterator = struct {
    strings: []const u8,
    count: u32,

    /// `command` is the whole load command.
    pub fn init(command: []const u8) error{InvalidMachO}!Iterator {
        if (command.len < header_size) return error.InvalidMachO;
        return .{
            .strings = command[header_size..],
            .count = mem.readInt(u32, command[8..12], .little),
        };
    }

    fn nextString(it: *Iterator) error{InvalidMachO}!?[]const u8 {
        if (it.count == 0) return null;
        const len = mem.findScalar(u8, it.strings, 0) orelse return error.InvalidMachO;
        defer it.strings = it.strings[len + 1 ..];
        it.count -= 1;
        return it.strings[0..len];
    }

    pub fn next(it: *Iterator) error{InvalidMachO}!?Option {
        const option = try it.nextString() orelse return null;
        inline for (.{
            .{ "-l", Option.Library{ .name = "" } },
            .{ "-needed-l", Option.Library{ .name = "", .needed = true } },
            .{ "-weak-l", Option.Library{ .name = "", .weak = true } },
        }) |entry| {
            if (mem.cutPrefix(u8, option, entry[0])) |name| {
                if (name.len == 0) return .{ .unknown = option };
                var library = entry[1];
                library.name = name;
                return .{ .library = library };
            }
        }
        inline for (.{
            .{ "-framework", Option.Library{ .name = "" } },
            .{ "-needed_framework", Option.Library{ .name = "", .needed = true } },
            .{ "-weak_framework", Option.Library{ .name = "", .weak = true } },
        }) |entry| {
            if (mem.eql(u8, option, entry[0])) {
                var library = entry[1];
                library.name = try it.nextString() orelse return .{ .unknown = option };
                return .{ .framework = library };
            }
        }
        return .{ .unknown = option };
    }
};

test Iterator {
    const expectEqualStrings = std.testing.expectEqualStrings;
    const header = "\x2d\x00\x00\x00\x40\x00\x00\x00";
    {
        var it: Iterator = try .init(header ++ "\x06\x00\x00\x00-lz\x00-framework\x00AppKit\x00-weak_framework\x00Metal\x00-needed-lc++\x00\x00\x00");
        try expectEqualStrings("z", (try it.next()).?.library.name);
        try expectEqualStrings("AppKit", (try it.next()).?.framework.name);
        const metal = (try it.next()).?.framework;
        try expectEqualStrings("Metal", metal.name);
        try std.testing.expect(metal.weak);
        const cxx = (try it.next()).?.library;
        try expectEqualStrings("c++", cxx.name);
        try std.testing.expect(cxx.needed);
        try std.testing.expect(try it.next() == null);
    }
    {
        var it: Iterator = try .init(header ++ "\x02\x00\x00\x00-force_load\x00-framework\x00");
        try expectEqualStrings("-force_load", (try it.next()).?.unknown);
        try expectEqualStrings("-framework", (try it.next()).?.unknown);
        try std.testing.expect(try it.next() == null);
    }
    {
        var it: Iterator = try .init(header ++ "\x02\x00\x00\x00-lz\x00-lx");
        try expectEqualStrings("z", (try it.next()).?.library.name);
        try std.testing.expectError(error.InvalidMachO, it.next());
    }
    try std.testing.expectError(error.InvalidMachO, Iterator.init(header));
}
