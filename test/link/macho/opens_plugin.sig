//! Linked with options of Apple's linker: a second name for a function and a section from a file.
//! Loads the bundles built from `plugin.sig`. The arguments are their paths (ci/test-macho.sh).
const std = @import("std");

export fn hostFunction(value: u32) u32 {
    return value * 2;
}
export var host_variable: u32 = 0;

/// Made by `-alias _hostFunction _hostAlias`.
extern fn hostAlias(value: u32) u32;

/// The section `__DATA,__created` has the contents of `created.txt`.
extern fn getsectiondata(header: *const anyopaque, segname: [*:0]const u8, sectname: [*:0]const u8, size: *usize) ?[*]const u8;

pub fn main(init: std.process.Init) !u8 {
    if (hostAlias(4) != 8) return 1;
    var size: usize = 0;
    const created = getsectiondata(&std.c._mh_execute_header, "__DATA", "__created", &size) orelse return 2;
    if (!std.mem.eql(u8, created[0..size], "contents of a created section\n")) return 3;

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) return 4;
    for (args[1..], 1..) |path, count| {
        var bundle = try std.DynLib.open(path);
        defer bundle.close();
        const pluginEntry = bundle.lookup(*const fn () callconv(.c) u32, "pluginEntry") orelse return 5;
        if (pluginEntry() != 42) return 6;
        if (host_variable != count) return 7;
        const other = bundle.lookup(*const fn () callconv(.c) u32, "pluginAlias") orelse return 8;
        if (other != pluginEntry) return 9;
        if (bundle.lookup(*const fn () callconv(.c) u32, "pluginSecret") != null) return 10;
    }
    return 0;
}
