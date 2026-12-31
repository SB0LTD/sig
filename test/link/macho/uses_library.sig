//! Linked with `library.sig` in one of its forms (ci/test-macho.sh).
const std = @import("std");

extern fn addInts(a: i32, b: i32) i32;
extern var calls: u32;
extern var pointers: [3]*const u32;
extern threadlocal var per_thread: u32;
extern fn perThreadPointsToCalls() bool;
extern fn setPerThread(value: u32) void;
extern fn timesInitialized() u32;
extern fn callHidden() u32;
extern fn weakFunction() u32;
extern fn imageStart() *const u32;

/// An address from the library in our own data.
var function: *const fn (i32, i32) callconv(.c) i32 = &addInts;
var variable: *u32 = &calls;

fn otherThread(result: *u32) void {
    result.* = per_thread;
    per_thread = 1;
}

pub fn main() !u8 {
    if (addInts(12, 34) != 46) return 1;
    if (function(1, 2) != 3) return 2;
    if (calls != 2 or variable.* != 2) return 3;
    if (pointers[0].* != 30 or pointers[1].* != 10 or pointers[2].* != 20) return 4;
    if (per_thread != 17) return 5;
    setPerThread(18);
    if (per_thread != 18) return 6;
    var in_thread: u32 = 0;
    const thread = try std.Thread.spawn(.{}, otherThread, .{&in_thread});
    thread.join();
    if (in_thread != 17 or per_thread != 18) return 7;
    if (!perThreadPointsToCalls()) return 8;
    if (timesInitialized() != 1) return 9;
    if (callHidden() != 99) return 10;
    if (weakFunction() != 3) return 11;
    if (imageStart().* != std.macho.MH_MAGIC_64) return 12;
    return 0;
}
