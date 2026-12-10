//! Native executable regression for aarch64-sb0: ZPM durable_log's frame header checks (a
//! little-endian integer assembled byte by byte, `1 << kind` as a kind mask), as RAMSQL's WAL
//! recovery runs them, and its change-record op decoder (an error union of a two-byte struct whose
//! first byte is switched on, in a frame past 4 KiB). On Galaxy a valid WAL failed recovery with
//! UnsupportedLogVersion: the op byte was spilled to a stack slot past the store's immediate range,
//! and the scratch register for the slot address was the byte's own register.
//! The decoder here has that shape; whether its op byte lands in such a slot depends on
//! register allocation (it did not under this probe's frame).
//!
//! Build with -target aarch64-sb0 --script test/sb0_runner.ld and boot on QEMU virt.
//! Success is the runtime marker SB0-LOGHDR-PASS; every mismatch prints SB0-LOGHDR-FAIL <case>.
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

fn check(ok: bool, name: []const u8) void {
    if (ok) return;
    failures += 1;
    write("SB0-LOGHDR-FAIL ");
    write(name);
    write("\n");
}

fn get(comptime T: type, input: []const u8) T {
    var value: T = 0;
    for (0..@sizeOf(T)) |i| value |= @as(T, input[i]) << @intCast(i * 8);
    return value;
}
fn kindMask(kind: u16) !u32 {
    if (kind == 0 or kind > 31) return error.UnsupportedLogVersion;
    return @as(u32, 1) << @intCast(kind);
}
const Frame = struct { offset: u64, sequence: u64, kind: u16, payload_len: u32 };
fn readHeader(header: *const [32]u8, offset: u64, accepted_mask: u32) !Frame {
    const kind = get(u16, header[10..12]);
    if (get(u16, header[8..10]) != 1 or (try kindMask(kind)) & accepted_mask == 0) return error.UnsupportedLogVersion;
    if (get(u32, header[28..32]) != 0) return error.CorruptLogHeader;
    const payload_len = get(u32, header[12..16]);
    if (payload_len == 0) return error.InvalidPayloadLength;
    return .{ .offset = offset, .sequence = get(u64, header[16..24]), .kind = kind, .payload_len = payload_len };
}
const Outcome = enum { ok, unsupported, corrupt, length };
/// As durable_log's recoverImpl: readHeader inlined into a caller that switches on its error.
noinline fn recoverFirst(header: *const [32]u8, accepted_mask: u32) Outcome {
    const frame = readHeader(header, 0, accepted_mask) catch |err| switch (err) {
        error.UnsupportedLogVersion => return .unsupported,
        error.CorruptLogHeader => return .corrupt,
        error.InvalidPayloadLength => return .length,
    };
    return if (frame.kind == 3) .ok else .corrupt;
}
const Reader = struct {
    bytes: []const u8,
    position: usize = 0,
    fn take(self: *Reader, count: usize) error{Short}![]const u8 {
        if (count > self.bytes.len - self.position) return error.Short;
        const out = self.bytes[self.position..][0..count];
        self.position += count;
        return out;
    }
    fn int(self: *Reader, comptime T: type) error{Short}!T {
        return get(T, try self.take(@sizeOf(T)));
    }
};
const OpTag = struct { tag: u8, wide: bool = false };
noinline fn readOp(reader: *Reader) error{ Short, Bad }!OpTag {
    const tag = try reader.int(u8);
    return switch (tag) {
        26 => .{ .tag = 3, .wide = true },
        27 => .{ .tag = 4, .wide = true },
        31 => .{ .tag = 23, .wide = true },
        30 => blk: {
            const variant = try reader.int(u8);
            switch (variant) {
                7, 13, 21, 24 => {},
                else => return error.Bad,
            }
            break :blk .{ .tag = variant, .wide = true };
        },
        else => .{ .tag = tag },
    };
}
/// The op loop of a decoder with a large frame: every op byte must reach its switch.
noinline fn sumOps(record: []const u8, scratch: *volatile [12288]u8) error{ Short, Bad, Unknown }!u32 {
    var local: [12288]u8 = undefined;
    for (&local, 0..) |*b, i| b.* = scratch[i];
    var reader: Reader = .{ .bytes = record };
    var sum: u32 = 0;
    while (reader.position < record.len) {
        const op_tag = try readOp(&reader);
        const tag = op_tag.tag;
        if (tag == 7 or tag == 13 or tag == 21 or tag == 22 or tag == 24) {
            sum += 1000;
            continue;
        }
        switch (tag) {
            1 => sum += 1 + local[tag],
            2 => sum += 2 + local[@as(usize, tag) * 3],
            3 => sum += if (op_tag.wide) 30 else 3,
            4 => sum += if (op_tag.wide) 40 else 4,
            5 => sum += 5 + local[4097],
            9 => sum += 9,
            11 => sum += 11 + local[@as(usize, tag) + 8000],
            else => return error.Unknown,
        }
        scratch[@as(usize, tag) + 6000] = tag;
    }
    return sum + local[12000];
}
var decoder_scratch: [12288]u8 = @splat(0);

noinline fn getU16(input: []const u8) u16 {
    return get(u16, input);
}
noinline fn getU32(input: []const u8) u32 {
    return get(u32, input);
}
noinline fn getU64(input: []const u8) u64 {
    return get(u64, input);
}
noinline fn mask(kind: u16) u32 {
    return kindMask(kind) catch 0;
}

/// RAMSQL's accepted kinds (2, 3, 4), read at run time.
var accepted_kinds: u32 = 0x1c;
var wal_header: [32]u8 = .{ 'R', 'A', 'M', 'S', 'Q', 'L', 'W', '1', 1, 0, 3, 0, 0x61, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };

pub export fn mainNative() callconv(.c) noreturn {
    const bytes: [*]u8 = @ptrCast(&__bss_start);
    const n = @intFromPtr(&__bss_end) - @intFromPtr(&__bss_start);
    for (0..n) |i| bytes[i] = 0;

    check(getU16(wal_header[8..10]) == 1, "version u16");
    check(getU16(wal_header[10..12]) == 3, "kind u16");
    check(getU32(wal_header[12..16]) == 0x61, "length u32");
    check(getU64(wal_header[16..24]) == 1, "sequence u64");
    check(getU32(&.{ 0x78, 0x56, 0x34, 0x12 }) == 0x1234_5678, "u32 bytes");
    check(getU64(&.{ 1, 2, 3, 4, 5, 6, 7, 8 }) == 0x0807_0605_0403_0201, "u64 bytes");
    check(mask(3) == 8, "1 << 3");
    check(mask(24) == 1 << 24, "1 << 24");
    check(mask(0) == 0, "kind 0 refused");
    const accepted: u32 = accepted_kinds;
    check(recoverFirst(&wal_header, accepted) == .ok, "inlined readHeader");
    if (readHeader(&wal_header, 0, accepted)) |frame| {
        check(frame.kind == 3 and frame.payload_len == 0x61 and frame.sequence == 1, "frame fields");
    } else |err| switch (err) {
        error.UnsupportedLogVersion => check(false, "readHeader UnsupportedLogVersion"),
        error.CorruptLogHeader => check(false, "readHeader CorruptLogHeader"),
        error.InvalidPayloadLength => check(false, "readHeader InvalidPayloadLength"),
    }

    const ops = [_]u8{ 1, 3, 26, 2, 27, 7, 9, 11, 5, 30, 13 };
    if (sumOps(&ops, &decoder_scratch)) |sum| {
        check(sum == 1 + 3 + 30 + 2 + 40 + 1000 + 9 + 11 + 5 + 1000, "op decoder sum");
    } else |err| switch (err) {
        error.Unknown => check(false, "op decoder: unknown op (a garbled op byte)"),
        error.Short => check(false, "op decoder: short"),
        error.Bad => check(false, "op decoder: bad variant"),
    }

    if (failures != 0) park();
    write("SB0-LOGHDR-PASS\n");
    park();
}
// `_start` (stack, FP access, exception vectors, MMU and caches) is shared by every probe.
comptime {
    _ = @import("sb0_probe_boot.sig");
}
