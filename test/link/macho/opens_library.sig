//! Opens `library.sig`, built as a dynamic library, while it runs. The argument is its path
//! (ci/test-macho.sh).
const std = @import("std");

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var lib = try std.DynLib.open(args[1]);
    defer lib.close();

    const addInts = lib.lookup(*const fn (i32, i32) callconv(.c) i32, "addInts") orelse return 1;
    if (addInts(12, 34) != 46) return 2;
    const calls = lib.lookup(*u32, "calls") orelse return 3;
    if (calls.* != 1) return 4;
    const pointers = lib.lookup(*[3]*const u32, "pointers") orelse return 5;
    if (pointers[0].* != 30 or pointers[1].* != 10 or pointers[2].* != 20) return 6;
    const timesInitialized = lib.lookup(*const fn () callconv(.c) u32, "timesInitialized") orelse return 7;
    if (timesInitialized() != 1) return 8;
    const perThread = lib.lookup(*const fn () callconv(.c) bool, "perThreadPointsToCalls") orelse return 9;
    if (!perThread()) return 10;
    if (lib.lookup(*const fn () callconv(.c) u32, "hiddenFunction") != null) return 11;
    const imageStart = lib.lookup(*const fn () callconv(.c) *const u32, "imageStart") orelse return 12;
    if (imageStart().* != std.macho.MH_MAGIC_64) return 13;
    return 0;
}
