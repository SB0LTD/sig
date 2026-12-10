//! Native executable regression for aarch64-sb0: byte-sized aggregate constants (`[N]u8` with
//! undefined elements, `[N]i8` with negative elements, `[N]enum(u8)`, `[N]bool`, repeated
//! elements) materialized as one multi-byte word. The byte-run fast path read `.int.storage.u64` off every element key: an
//! undefined element embedded a byte of unrelated InternPool state (RAMSQL's SB0X image changed
//! with the compiler's thread count), and `.i64` storage was read through the wrong field.
//! Undefined bytes now read as 0xaa (or are not stored at all), never another byte: each case
//! scrubs the stack first, so a byte of compiler state shows up as a nonzero, non-0xaa value.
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
var sink: [16]u8 = @splat(0);

fn check(ok: bool, name: []const u8) void {
    if (ok) return;
    failures += 1;
    write("SB0-CONSTBYTE-FAIL ");
    write(name);
    write("\n");
}
/// An undefined byte is either not stored (the stack was scrubbed to zero) or filled with 0xaa;
/// any other value is a byte of compiler state.
fn undefOk(byte: u8) bool {
    return byte == 0 or byte == 0xaa;
}
fn hex(byte: u8) void {
    const digits = "0123456789abcdef";
    write(&.{ digits[byte >> 4], digits[byte & 15], ' ' });
}
/// Zero the stack the next probe function's frame will occupy.
noinline fn scrub() void {
    var area: [1024]u8 = undefined;
    const out: [*]volatile u8 = @ptrCast(&area);
    for (0..area.len) |i| out[i] = 0;
}
noinline fn take(bytes: [*]const u8, len: usize) void {
    const input: [*]const volatile u8 = @ptrCast(bytes);
    for (0..len) |i| sink[i] = input[i];
}

const Header = extern struct {
    tag: u16 = 0x0102,
    mac: [6]u8 = .{ 0x11, undefined, 0x33, undefined, 0x55, 0x66 },
    pad: [8]u8 = .{ undefined, 0x22, undefined, undefined, undefined, undefined, 0x77, undefined },
};

// Each initializes a stack local from a constant; the backend materializes the bytes as words.
noinline fn local6() void {
    var bytes: [6]u8 = .{ 0x11, undefined, 0x33, undefined, 0x55, 0x66 };
    take(&bytes, bytes.len);
}
noinline fn local8() void {
    var bytes: [8]u8 = .{ undefined, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, undefined };
    take(&bytes, bytes.len);
}
noinline fn localHeader() void {
    var header: Header = .{};
    take(@ptrCast(&header), @sizeOf(Header));
}
noinline fn localNegative() void {
    var values: [4]i8 = .{ -1, -2, 3, -128 };
    take(@ptrCast(&values), values.len);
}
noinline fn localRepeated() void {
    var bytes: [6]u8 = @splat(0x7e);
    take(&bytes, bytes.len);
}
const Kind = enum(u8) { none = 0, alpha = 3, beta = 0x41, gamma = 0xc8 };
noinline fn localEnums() void {
    var kinds: [6]Kind = .{ .alpha, .beta, .none, .gamma, .beta, .alpha };
    take(@ptrCast(&kinds), kinds.len);
}
noinline fn localEnumSplat() void {
    var kinds: [6]Kind = @splat(.beta);
    take(@ptrCast(&kinds), kinds.len);
}
noinline fn localBools() void {
    var flags: [6]bool = .{ true, false, true, true, false, true };
    take(@ptrCast(&flags), flags.len);
}
noinline fn negativeWord() u32 {
    const values = [4]i8{ -1, -2, 3, -128 };
    return @bitCast(values);
}

fn expect(name: []const u8, expected: []const ?u8) void {
    var ok = true;
    for (expected, 0..) |want, i| {
        const got = sink[i];
        ok = ok and if (want) |byte| got == byte else undefOk(got);
    }
    if (!ok) for (expected, 0..) |_, i| hex(sink[i]);
    check(ok, name);
}

pub export fn mainNative() callconv(.c) noreturn {
    const bytes: [*]u8 = @ptrCast(&__bss_start);
    const n = @intFromPtr(&__bss_end) - @intFromPtr(&__bss_start);
    for (0..n) |i| bytes[i] = 0;

    scrub();
    local6();
    expect("[6]u8 local with undefined elements", &.{ 0x11, null, 0x33, null, 0x55, 0x66 });
    scrub();
    local8();
    expect("[8]u8 local with undefined ends", &.{ null, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, null });
    scrub();
    localHeader();
    expect("struct with undefined byte-array elements", &.{ 0x02, 0x01, 0x11, null, 0x33, null, 0x55, 0x66, null, 0x22, null, null, null, null, 0x77, null });
    scrub();
    localNegative();
    expect("[4]i8 negative elements", &.{ 0xff, 0xfe, 0x03, 0x80 });
    check(negativeWord() == 0x8003feff, "[4]i8 constant as one u32");
    scrub();
    localRepeated();
    expect("repeated element", &.{ 0x7e, 0x7e, 0x7e, 0x7e, 0x7e, 0x7e });

    scrub();
    localEnums();
    expect("[6]enum(u8) elements", &.{ 3, 0x41, 0, 0xc8, 0x41, 3 });
    scrub();
    localEnumSplat();
    expect("[6]enum(u8) repeated element", &.{ 0x41, 0x41, 0x41, 0x41, 0x41, 0x41 });
    scrub();
    localBools();
    expect("[6]bool elements", &.{ 1, 0, 1, 1, 0, 1 });

    if (failures != 0) park();
    write("SB0-CONSTBYTE-PASS\n");
    park();
}
// `_start` (stack, FP access, exception vectors, MMU and caches) is shared by every probe.
comptime {
    _ = @import("sb0_probe_boot.sig");
}
