//! Test runner of `ci/test-sb0-behavior.sh`: runs the tests in an SB0K image under QEMU `virt` and
//! reports on the PL011. Each test prints `T name`, then `FAILED` if it did; `DONE` and `END` come last.
const std = @import("std");
const builtin = @import("builtin");
comptime {
    _ = @import("sb0_probe_boot.sig");
    _ = @import("compiler_rt");
}
const uart_data: *volatile u32 = @ptrFromInt(0x0900_0000);
const uart_flags: *volatile u32 = @ptrFromInt(0x0900_0018);
/// The number of tests to pass over. The script sets it through QEMU's loader to go on after a test that
/// stopped the image.
const first_test: *volatile u32 = @ptrFromInt(0x4700_0000);
fn put(s: []const u8) void {
    for (s) |c| {
        while (uart_flags.* & 32 != 0) {}
        uart_data.* = c;
    }
}
fn num(x: usize) void {
    var b: [20]u8 = undefined;
    var n: usize = 20;
    var v = x;
    while (true) {
        n -= 1;
        b[n] = @intCast('0' + v % 10);
        v /= 10;
        if (v == 0) break;
    }
    put(b[n..]);
}
pub const panic = std.debug.FullPanic(struct {
    fn f(msg: []const u8, _: ?usize) noreturn {
        put("PANIC ");
        put(msg);
        put("\nEND\n");
        while (true) {}
    }
}.f);
pub export fn mainNative() callconv(.c) noreturn {
    @setRuntimeSafety(false);
    const bss = @extern([*]volatile u8, .{ .name = "__bss_start" });
    const end = @extern([*]volatile u8, .{ .name = "__bss_end" });
    var i: usize = 0;
    while (i < @intFromPtr(end) - @intFromPtr(bss)) : (i += 1) bss[i] = 0;
    var ok: usize = 0;
    var skip: usize = 0;
    var bad: usize = 0;
    for (builtin.test_functions[first_test.*..]) |t| {
        put("T ");
        put(t.name);
        put("\n");
        if (t.func()) |_| {
            ok += 1;
        } else |e| if (e == error.SkipZigTest) {
            skip += 1;
        } else {
            bad += 1;
            put("FAILED\n");
        }
    }
    put("DONE ok ");
    num(ok);
    put(" skip ");
    num(skip);
    put(" bad ");
    num(bad);
    put("\nEND\n");
    while (true) {}
}
