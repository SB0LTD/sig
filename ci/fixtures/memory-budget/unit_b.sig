//! A second small test, so two compiler steps are ready at the same time.
const std = @import("std");

test "unit b" {
    var product: u32 = 1;
    for (1..6) |i| product *= @intCast(i);
    try std.testing.expectEqual(@as(u32, 120), product);
}
