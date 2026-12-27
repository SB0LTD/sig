//! Prints the optimize mode it was compiled in.
const std = @import("std");
const builtin = @import("builtin");

pub fn main() void {
    std.debug.print("{s}\n", .{@tagName(builtin.mode)});
}
