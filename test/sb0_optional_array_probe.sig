//! Native executable regression for aarch64-sb0: an array of optionals (`[3]?u16`) built from
//! run-time values and walked by value with `orelse continue`, as RAMSQL's openListeners does.
//! On Galaxy every element read as null, so the server opened no listener.
//!
//! Build with -target aarch64-sb0 --script test/sb0_runner.ld and boot on QEMU virt.
//! Success is the runtime marker SB0-OPTARR-PASS; every mismatch prints SB0-OPTARR-FAIL <case>.
const std = @import("std");
const builtin = @import("builtin");
pub const panic = std.debug.no_panic;
comptime {
    if (builtin.mode == .safe) {
        @export(&testMemcpy, .{ .name = "memcpy" });
        @export(&testMemset, .{ .name = "memset" });
    }
}
fn testMemcpy(destination: [*]u8, source: [*]const u8, count: usize) callconv(.c) [*]u8 {
    const out: [*]volatile u8 = @ptrCast(destination);
    const input: [*]const volatile u8 = @ptrCast(source);
    var index: usize = 0;
    while (index < count) : (index += 1) out[index] = input[index];
    return destination;
}
fn testMemset(destination: [*]u8, value: c_int, count: usize) callconv(.c) [*]u8 {
    const out: [*]volatile u8 = @ptrCast(destination);
    var index: usize = 0;
    while (index < count) : (index += 1) out[index] = @truncate(@as(c_uint, @bitCast(value)));
    return destination;
}

extern var __bss_start: u8;
extern var __bss_end: u8;
fn write(bytes: []const u8) void {
    const flags: *volatile u32 = @ptrFromInt(0x09000018);
    const data: *volatile u32 = @ptrFromInt(0x09000000);
    for (bytes) |byte| {
        while (flags.* & 32 != 0) {}
        data.* = byte;
    }
}
fn park() noreturn {
    while (true) asm volatile ("wfe");
}

const Protocol = enum(u8) { postgres, mysql, mssql };
const Options = struct {
    protocol: Protocol = .postgres,
    port: ?u16 = null,
    mysql_port: ?u16 = null,
    mssql_port: ?u16 = null,
    tag: u64 = 0,
};
var failures: usize = 0;
var seen: [3]u16 = @splat(0);
var seen_protocols: [3]Protocol = @splat(.postgres);

fn check(ok: bool, name: []const u8) void {
    if (ok) return;
    failures += 1;
    write("SB0-OPTARR-FAIL ");
    write(name);
    write("\n");
}

/// RAMSQL's openListeners: an array literal of optionals built from run-time values, walked by
/// value with `orelse continue` beside a second array.
noinline fn countPorts(options: Options) usize {
    const default_port: u16 = switch (options.protocol) {
        .postgres => 5432,
        .mysql => 3306,
        .mssql => 1433,
    };
    const ports = [3]?u16{ options.port orelse default_port, options.mysql_port, options.mssql_port };
    const kinds = [3]Protocol{ options.protocol, .mysql, .mssql };
    var count: usize = 0;
    for (ports, kinds) |requested, protocol| {
        const port = requested orelse continue;
        seen[count] = port;
        seen_protocols[count] = protocol;
        count += 1;
    }
    return count;
}
noinline fn firstPort(options: Options) ?u16 {
    const ports = [3]?u16{ options.port orelse 5432, options.mysql_port, options.mssql_port };
    return ports[0];
}
noinline fn sumSlice(ports: []const ?u16) u32 {
    var sum: u32 = 0;
    for (ports) |port| sum += port orelse 0;
    return sum;
}
noinline fn sumMany(ports: [*]const ?u16, len: usize) u32 {
    var sum: u32 = 0;
    for (0..len) |i| sum += ports[i] orelse 0;
    return sum;
}
noinline fn sumPorts(ports: [4]?u16) u32 {
    var sum: u32 = 0;
    for (ports) |port| sum += port orelse 0;
    return sum;
}

pub export fn mainNative() callconv(.c) noreturn {
    const bytes: [*]u8 = @ptrCast(&__bss_start);
    const n = @intFromPtr(&__bss_end) - @intFromPtr(&__bss_start);
    for (0..n) |i| bytes[i] = 0;

    check(firstPort(.{}) == 5432, "ports[0] from orelse default");
    check(firstPort(.{ .port = 7 }) == 7, "ports[0] given");
    check(countPorts(.{}) == 1, "one default listener");
    check(seen[0] == 5432 and seen_protocols[0] == .postgres, "default listener port");
    check(countPorts(.{ .port = 15432, .mssql_port = 1433 }) == 2, "two listeners");
    check(seen[0] == 15432 and seen[1] == 1433 and seen_protocols[1] == .mssql, "two listener ports");
    check(sumPorts(.{ 1, null, 3, 40000 }) == 40004, "sum of an optional array");
    const list = [4]?u16{ 5, null, 7, 50000 };
    check(sumSlice(&list) == 50012, "sum of an optional slice");
    check(sumMany(&list, 4) == 50012, "sum through a many-item pointer");

    if (failures != 0) park();
    write("SB0-OPTARR-PASS\n");
    park();
}
// `_start` (stack, FP access, exception vectors, MMU and caches) is shared by every probe.
comptime {
    _ = @import("sb0_probe_boot.sig");
}
