//! Native executable regression for aarch64-sb0 loads and stores through comptime-known
//! pointers to a field of a global: the length of a global slice (`s.len`, `g.bytes.len`), an
//! element of a global array reached through a many-item pointer, and a struct field; and for
//! fields at 16 MiB and more into a struct.
//!
//! Sema folds `&s.len` of a global `s: []u8` into a constant pointer whose base is the field
//! `len` of `s`. Instruction selection turned that pointer into `s + structFieldOffset(1)`, and a
//! slice type has no struct layout: the offset came out as 0, so every read of a global slice's
//! length read its pointer instead (RAMSQL on Galaxy saw a 98 MiB region as 0x82996000 bytes long
//! and faulted scanning it). Element pointers (`arr_elem`) of a many-item pointer to a global were
//! not handled at all.
//!
//! A field pointer adds the field's offset as `#lo12` and `#hi12, lsl #12`; the high part was
//! `@intCast` to 12 bits, so a field 16 MiB or more into a struct (RAMSQL's store is about
//! 100 MiB) was addressed modulo 16 MiB and its defaults landed in unrelated transactions.
//!
//! Build with -target aarch64-sb0 --script test/sb0_runner.ld and boot on QEMU virt.
//! Success is the runtime marker SB0-GFIELD-PASS; every mismatch prints SB0-GFIELD-FAIL <case>
//! and the PASS marker is then withheld.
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

const Region = struct { bytes: []u8 = &.{} };
const Wrapped = struct { tag: u64 = 0, bytes: []u8 = &.{}, count: u32 = 0 };
const Header = extern struct { magic: u32, flags: u32, size: u64 };

var backing: [64]u8 align(16) = @splat(0);
var plain: []u8 = &.{};
var region: Region = .{};
var wrapped: Wrapped = .{};
var words: [8]u64 = .{ 10, 11, 12, 13, 14, 15, 16, 17 };
var many: [*]u64 = &words;
var header: Header = .{ .magic = 0x5b0, .flags = 3, .size = 0 };
var failures: usize = 0;

/// Fields past 16 MiB, reached through a run-time pointer (`struct_field_ptr`). It lives in RAM
/// above the probe's stacks (QEMU virt with -m 128M: 0x40000000..0x48000000).
const Big = extern struct {
    head: u64,
    pad: [20 * 1024 * 1024]u8,
    deep: u64,
    pad2: [17 * 1024 * 1024 + 24]u8,
    deeper: u32,
};
const big_address: usize = 0x4200_0000;

fn check(ok: bool, name: []const u8) void {
    if (ok) return;
    failures += 1;
    write("SB0-GFIELD-FAIL ");
    write(name);
    write("\n");
}

noinline fn plainLen() usize {
    return plain.len;
}
noinline fn plainPtr() usize {
    return @intFromPtr(plain.ptr);
}
noinline fn regionLen() usize {
    return region.bytes.len;
}
noinline fn wrappedLen() usize {
    return wrapped.bytes.len;
}
noinline fn bothSum() usize {
    return plain.len + @intFromPtr(plain.ptr);
}
noinline fn setRegionLen(value: usize) void {
    region.bytes.len = value;
}
noinline fn manyThird() u64 {
    return many[3];
}
noinline fn wordsFifth() u64 {
    const p: [*]u64 = &words;
    return p[5];
}
noinline fn headerSize() u64 {
    return header.size;
}
noinline fn setDeep(big: *Big, value: u64) void {
    big.deep = value;
    big.deeper = @truncate(value >> 8);
}
noinline fn deepPtr(big: *Big) usize {
    return @intFromPtr(&big.deep);
}
noinline fn deeperPtr(big: *Big) usize {
    return @intFromPtr(&big.deeper);
}

pub export fn mainNative() callconv(.c) noreturn {
    const bytes: [*]u8 = @ptrCast(&__bss_start);
    const count = @intFromPtr(&__bss_end) - @intFromPtr(&__bss_start);
    for (0..count) |i| bytes[i] = 0;

    plain = backing[0..40];
    region = .{ .bytes = backing[8..32] };
    wrapped = .{ .tag = 7, .bytes = backing[0..13], .count = 2 };
    header.size = 0x1234_5678;

    check(plainLen() == 40, "plain.len");
    check(plainPtr() == @intFromPtr(&backing), "plain.ptr");
    check(regionLen() == 24, "region.bytes.len");
    check(wrappedLen() == 13, "wrapped.bytes.len");
    check(bothSum() == 40 + @intFromPtr(&backing), "plain.len + plain.ptr");
    setRegionLen(9);
    check(regionLen() == 9, "store region.bytes.len");
    check(@intFromPtr(region.bytes.ptr) == @intFromPtr(&backing) + 8, "region.bytes.ptr after the len store");
    check(manyThird() == 13, "many[3]");
    check(wordsFifth() == 15, "words[5] through a many-item pointer");
    check(headerSize() == 0x1234_5678, "header.size");

    const big: *Big = @ptrFromInt(big_address);
    big.head = 0x1111;
    setDeep(big, 0x2233_4455_6677);
    check(deepPtr(big) == big_address + @offsetOf(Big, "deep"), "&big.deep past 16 MiB");
    check(deeperPtr(big) == big_address + @offsetOf(Big, "deeper"), "&big.deeper past 32 MiB");
    const deep_word: *volatile u64 = @ptrFromInt(big_address + @offsetOf(Big, "deep"));
    const deeper_word: *volatile u32 = @ptrFromInt(big_address + @offsetOf(Big, "deeper"));
    check(deep_word.* == 0x2233_4455_6677, "store big.deep");
    check(deeper_word.* == 0x3344_5566, "store big.deeper");
    check(big.head == 0x1111, "big.head intact");

    if (failures != 0) park();
    write("SB0-GFIELD-PASS\n");
    park();
}
// `_start` (stack, FP access, exception vectors, MMU and caches) is shared by every probe.
comptime {
    _ = @import("sb0_probe_boot.sig");
}
