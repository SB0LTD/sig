const std = @import("std");
const sig = @import("sig");

/// Writes a greeting into `buf`. A buffer that is too small is an error, not a
/// reason to allocate.
pub fn greeting(buf: []u8, name: []const u8) sig.SigError![]u8 {
    return sig.fmt.formatInto(buf, "Hello, {s}!", .{name});
}

test "the greeting fits its buffer" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Hello, Sig!", try greeting(&buf, "Sig"));
}

test "a buffer that is too small is an error" {
    var buf: [8]u8 = undefined;
    try std.testing.expectError(error.BufferTooSmall, greeting(&buf, "Sig"));
}
