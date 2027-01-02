//! The same as the other file, in a module with another optimization mode.
const std = @import("std");
const common = @import("common");

pub noinline fn make(comptime T: type, n: u64) T {
    common.dirt(n);
    var x: T = undefined;
    const p: *volatile T = &x;
    p.* = common.value(T, n);
    return p.*;
}

/// An error, flag or tag is looked at where the call left it.
pub noinline fn take(comptime T: type, before: u64, x: T, n: u64) !void {
    try std.testing.expectEqual(~n, before);
    try std.testing.expectEqualDeep(common.value(T, n), x);
}

pub noinline fn pass(comptime T: type, other: type, n: u64) common.E!u64 {
    _ = try other.make(T, n);
    return n;
}
