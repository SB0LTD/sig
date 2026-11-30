//! A small test whose compile is a real compiler child: its peak is measured.
const std = @import("std");

test "unit a" {
    var total: u32 = 0;
    for (0..10) |i| total += @intCast(i);
    try std.testing.expectEqual(@as(u32, 45), total);
}
