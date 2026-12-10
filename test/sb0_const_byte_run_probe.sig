//! Native executable regression for aarch64-sb0: byte-sized aggregate constants (`[N]u8` with
//! undefined elements, `[N]i8` with negative elements, a repeated element) materialized as one
//! multi-byte word. The byte-run fast path read `.int.storage.u64` off every element key: an
//! undefined element embedded a byte of unrelated InternPool state (RAMSQL's SB0X image changed
//! with the compiler's thread count), and `.i64` storage was read through the wrong field.
//! Undefined bytes now read as 0xaa (or are not stored at all), never another byte.
//!
//! Build with -target aarch64-sb0 --script test/sb0_runner.ld and boot on QEMU virt.
//! Success is the runtime marker SB0-CONSTBYTE-PASS; every mismatch prints SB0-CONSTBYTE-FAIL <case>.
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

var failures: usize = 0;
var sink6: [6]u8 = @splat(0);
var sink8: [8]u8 = @splat(0);
var sinki: [4]i8 = @splat(0);

fn check(ok: bool, name: []const u8) void {
    if (ok) return;
    failures += 1;
    write("SB0-CONSTBYTE-FAIL ");
    write(name);
    write("\n");
}
/// An undefined byte is either left untouched (the sink starts zeroed) or filled with 0xaa; any
/// other value is a byte of compiler state.
fn undefOk(byte: u8) bool {
    return byte == 0 or byte == 0xaa;
}
fn hex(byte: u8) void {
    const digits = "0123456789abcdef";
    write(&.{ digits[byte >> 4], digits[byte & 15], ' ' });
}
fn read(bytes: []const u8, index: usize) u8 {
    const volatile_bytes: [*]const volatile u8 = @ptrCast(bytes.ptr);
    return volatile_bytes[index];
}

const Header = struct {
    tag: u16 = 0x0102,
    mac: [6]u8 = .{ 0x11, undefined, 0x33, undefined, 0x55, 0x66 },
};

noinline fn storeUndef6() void {
    sink6 = .{ 0x11, undefined, 0x33, undefined, 0x55, 0x66 };
}
noinline fn storeUndef8() void {
    sink8 = .{ undefined, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, undefined };
}
noinline fn storeNegative() void {
    sinki = .{ -1, -2, 3, -128 };
}
noinline fn storeRepeated() void {
    sink6 = @as([6]u8, @splat(0x7e));
}
noinline fn headerMac() [6]u8 {
    const header: Header = .{};
    return header.mac;
}
noinline fn negativeWord() u32 {
    const values = [4]i8{ -1, -2, 3, -128 };
    return @bitCast(values);
}

pub export fn mainNative() callconv(.c) noreturn {
    const bytes: [*]u8 = @ptrCast(&__bss_start);
    const n = @intFromPtr(&__bss_end) - @intFromPtr(&__bss_start);
    for (0..n) |i| bytes[i] = 0;

    storeUndef6();
    check(read(&sink6, 0) == 0x11 and read(&sink6, 2) == 0x33 and read(&sink6, 4) == 0x55 and
        read(&sink6, 5) == 0x66, "[6]u8 with undefined elements: defined bytes");
    if (!undefOk(read(&sink6, 1)) or !undefOk(read(&sink6, 3))) {
        hex(read(&sink6, 1));
        hex(read(&sink6, 3));
    }
    check(undefOk(read(&sink6, 1)) and undefOk(read(&sink6, 3)), "[6]u8 undefined elements are 0 or 0xaa");
    storeUndef8();
    check(read(&sink8, 1) == 0x22 and read(&sink8, 4) == 0x55 and read(&sink8, 6) == 0x77,
        "[8]u8 with undefined ends: defined bytes");
    if (!undefOk(read(&sink8, 0)) or !undefOk(read(&sink8, 7))) {
        hex(read(&sink8, 0));
        hex(read(&sink8, 7));
    }
    check(undefOk(read(&sink8, 0)) and undefOk(read(&sink8, 7)), "[8]u8 undefined ends are 0 or 0xaa");
    storeNegative();
    const negative: [*]const volatile u8 = @ptrCast(&sinki);
    check(negative[0] == 0xff and negative[1] == 0xfe and negative[2] == 0x03 and negative[3] == 0x80,
        "[4]i8 negative elements");
    check(negativeWord() == 0x8003feff, "[4]i8 constant as one u32");
    storeRepeated();
    check(read(&sink6, 0) == 0x7e and read(&sink6, 5) == 0x7e, "repeated element");
    const mac = headerMac();
    check(read(&mac, 0) == 0x11 and read(&mac, 2) == 0x33 and read(&mac, 5) == 0x66, "struct field [6]u8 constant");

    if (failures != 0) park();
    write("SB0-CONSTBYTE-PASS\n");
    park();
}
// `_start` (stack, FP access, exception vectors, MMU and caches) is shared by every probe.
comptime {
    _ = @import("sb0_probe_boot.sig");
}
