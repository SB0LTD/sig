const std = @import("std");

pub const E = error{ One, Two, Three };
pub const Small = struct { a: u32, b: u8 };
pub const Large = struct { a: u64, b: u16, c: bool };
pub const Either = union(enum) { x: u64, y: u8 };

/// Most of them go in two registers, and the error, flag or tag does not fill its own.
pub const types = .{
    E!u64,  E!?u32, ?u64,   E!u32,   E!u16,    E!u8,      E!i8,     E!void, E!bool,  E!f64,
    ?u16,   ?u8,    ?i8,    ?bool,   ?u48,     E!u48,     E!u5,     u5,     i8,      i16,
    ?[5]u8, E![4]u8, E![9]u8, E![4]i16, E![3]u32, E!usize, E!?u8, Small,  E!Small, Large,
    Either, ?i64,
};

/// The value that `n` stands for.
pub fn value(comptime T: type, n: u64) T {
    return switch (@typeInfo(T)) {
        .error_union => |x| if (n % 5 == 4) error.Two else if (n % 7 == 6) error.Three else value(x.payload, n),
        .optional => |x| if (n % 3 == 2) null else value(x.child, n),
        .int => |x| @bitCast(@as(@Int(.unsigned, x.bits), @truncate(n))),
        .float => @floatFromInt(n & 0xffff),
        .bool => n % 2 == 0,
        .void => {},
        .array => |x| @splat(value(x.child, n)),
        else => switch (T) {
            Small => .{ .a = @truncate(n), .b = @truncate(n >> 8) },
            Large => .{ .a = n, .b = @truncate(n), .c = n % 2 == 0 },
            Either => if (n % 3 == 0) .{ .x = n } else .{ .y = @truncate(n) },
            else => comptime unreachable,
        },
    };
}

/// Leaves something other than zeros where the next functions have their variables and registers.
pub noinline fn dirt(n: u64) void {
    var room: [256]u64 = undefined;
    for (&room, 0..) |*x, i| @as(*volatile u64, x).* = ~(n +% i);
}
