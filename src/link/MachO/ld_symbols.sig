//! Symbols of dynamic libraries that are not there to be linked but tell the linker what the library
//! was like in older versions of the system: `$ld$ACTION$CONDITION$NAME`. Which of them count depends
//! on the oldest version that the output runs on.

const std = @import("std");
const macho = std.macho;
const mem = std.mem;

pub const prefix = "$ld$";

/// Encoded as in load commands: 16 bits, 8 bits and 8 bits.
pub const Version = u32;

pub const Directive = union(enum) {
    /// The library did not have the symbol.
    hide: []const u8,
    /// The library had a symbol that it does not have anymore.
    add: []const u8,
    /// The library did not always have the symbol on this version.
    weak: []const u8,
    /// The whole library was somewhere else.
    install_name: []const u8,
    compatibility_version: Version,
    /// The library or, with a symbol, only this one was in another library.
    previous: struct {
        install_name: []const u8,
        compatibility_version: ?Version,
        symbol: ?[]const u8,
    },
};

/// Null if the symbol says nothing about `min_version`, and for actions that are not known.
pub fn parse(name: []const u8, platform: macho.PLATFORM, min_version: Version) ?Directive {
    var rest = mem.cutPrefix(u8, name, prefix) orelse return null;
    const action = take(&rest) orelse return null;
    if (mem.eql(u8, action, "previous")) {
        const install_name = take(&rest) orelse return null;
        const compatibility_version = take(&rest) orelse return null;
        const this_platform = take(&rest) orelse return null;
        const start = parseVersion(take(&rest) orelse return null) orelse return null;
        const end = parseVersion(take(&rest) orelse return null) orelse return null;
        const platform_number = std.fmt.parseInt(u32, this_platform, 10) catch return null;
        if (platform_number != @backingInt(platform)) return null;
        if (min_version < start or min_version >= end) return null;
        const symbol = if (mem.endsWith(u8, rest, "$")) rest[0 .. rest.len - 1] else rest;
        return .{ .previous = .{
            .install_name = install_name,
            .compatibility_version = parseVersion(compatibility_version),
            .symbol = if (symbol.len == 0) null else symbol,
        } };
    }

    const condition = take(&rest) orelse return null;
    const version = parseVersion(mem.cutPrefix(u8, condition, "os") orelse return null) orelse return null;
    // The condition has no patch, and is about all of them.
    if (version & 0xffff_ff00 != min_version & 0xffff_ff00) return null;
    if (rest.len == 0) return null;
    const Action = enum { hide, add, weak, install_name, compatibility_version };
    return switch (std.meta.stringToEnum(Action, action) orelse return null) {
        .hide => .{ .hide = rest },
        .add => .{ .add = rest },
        .weak => .{ .weak = rest },
        .install_name => .{ .install_name = rest },
        .compatibility_version => .{ .compatibility_version = parseVersion(rest) orelse return null },
    };
}

fn take(rest: *[]const u8) ?[]const u8 {
    const end = mem.findScalar(u8, rest.*, '$') orelse return null;
    defer rest.* = rest.*[end + 1 ..];
    return rest.*[0..end];
}

fn parseVersion(text: []const u8) ?Version {
    var result: Version = 0;
    var parts = mem.splitScalar(u8, text, '.');
    for ([_]u5{ 16, 8, 0 }, 0..) |shift, i| {
        const part = parts.next() orelse return if (i == 0) null else result;
        const value = std.fmt.parseInt(u16, part, 10) catch return null;
        if (i != 0 and value > 0xff) return null;
        result |= @as(Version, value) << shift;
    }
    return if (parts.next() == null) result else null;
}

test parse {
    const expect = std.testing.expect;
    const expectEqual = std.testing.expectEqual;
    const expectEqualStrings = std.testing.expectEqualStrings;

    try expectEqualStrings("_close$UNIX2003", parse("$ld$hide$os10.4$_close$UNIX2003", .MACOS, 0xa0400).?.hide);
    try expectEqualStrings("_x", parse("$ld$add$os10.4$_x", .MACOS, 0xa0403).?.add);
    try expectEqualStrings("_x", parse("$ld$weak$os10.4$_x", .MACOS, 0xa0403).?.weak);
    try expect(parse("$ld$hide$os10.4$_x", .MACOS, 0xa0500) == null);
    try expect(parse("$ld$hide$10.4$_x", .MACOS, 0xa0400) == null);
    try expect(parse("$ld$paint$os10.4$_x", .MACOS, 0xa0400) == null);
    try expect(parse("$ld$hide$os10.4$", .MACOS, 0xa0400) == null);
    try expect(parse("_x", .MACOS, 0xa0400) == null);
    try expect(parse("$ld$", .MACOS, 0xa0400) == null);
    try expectEqualStrings("@rpath/libx.dylib", parse("$ld$install_name$os11.0$@rpath/libx.dylib", .MACOS, 0xb0000).?.install_name);
    try expectEqual(@as(Version, 0x10203), parse("$ld$compatibility_version$os11.0$1.2.3", .MACOS, 0xb0000).?.compatibility_version);

    const whole = "$ld$previous$@rpath/libx.dylib$1.2$1$10.9$12.0$$";
    try expectEqualStrings("@rpath/libx.dylib", parse(whole, .MACOS, 0xb0000).?.previous.install_name);
    try expectEqual(@as(?Version, 0x10200), parse(whole, .MACOS, 0xb0000).?.previous.compatibility_version);
    try expect(parse(whole, .MACOS, 0xb0000).?.previous.symbol == null);
    try expect(parse(whole, .MACOS, 0xc0000) == null);
    try expect(parse(whole, .MACOS, 0xa0800) == null);
    try expect(parse(whole, .IOS, 0xb0000) == null);
    try expectEqualStrings("_y", parse("$ld$previous$/usr/lib/liby.dylib$$1$10.9$12.0$_y$", .MACOS, 0xb0000).?.previous.symbol.?);
}
