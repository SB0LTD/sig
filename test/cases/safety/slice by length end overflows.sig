const std = @import("std");

pub fn panic(message: []const u8, stack_trace: ?*std.builtin.StackTrace, _: ?usize) noreturn {
    _ = stack_trace;
    if (std.mem.eql(u8, message, "integer overflow")) {
        std.process.exit(0);
    }
    std.process.exit(1);
}
pub fn main() !void {
    var buf: [5]u8 = undefined;
    // start + 3 wraps around to 0, which is within bounds.
    _ = buf[foo(std.math.maxInt(usize) - 2)..][0..foo(3)];
    return error.TestFailed;
}
fn foo(a: usize) usize {
    return a;
}
// run
// backend=selfhosted,llvm
// target=x86_64-linux,aarch64-linux
