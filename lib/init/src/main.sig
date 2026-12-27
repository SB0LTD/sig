const std = @import("std");
const lib = @import("lib");

pub fn main() !void {
    // The caller owns the memory, so its cost is visible right here.
    var buf: [64]u8 = undefined;
    std.debug.print("{s}\n", .{try lib.greeting(&buf, "world")});
}
