//! Functions of two modules with different optimization modes call each other. Different parts of the
//! compiler make the code for them, and have to agree about every bit of a register.
const std = @import("std");
const common = @import("common");
const one = @import("one");
const two = @import("two");

fn check(comptime T: type, comptime from: type, comptime to: type, n: u64) !void {
    common.dirt(n);
    try to.take(T, ~n, from.make(T, n), n);
    common.dirt(n);
    try std.testing.expectEqualDeep(common.value(T, n), from.make(T, n));
    if (@typeInfo(T) == .error_union) {
        common.dirt(n);
        const expected: common.E!u64 = if (common.value(T, n)) |_| n else |e| e;
        try std.testing.expectEqual(expected, to.pass(T, from, n));
    }
}

test "values that do not fill their registers" {
    inline for (common.types) |T| {
        var k: u64 = 0;
        while (k < 105) : (k += 1) for ([_]u64{ k, k *% 0x9E37_79B9_7F4A_7C15 }) |n| {
            try check(T, one, two, n);
            try check(T, two, one, n);
        };
    }
}
