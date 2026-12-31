//! The entries of an input section `.eh_frame`, as far as removing functions needs them.

pub const Entry = struct {
    /// Offsets of the first byte, of the one after the length and of the one after the last.
    start: usize,
    body: usize,
    end: usize,
    /// Where the common part of this entry begins; `start` for a common part itself.
    common: usize,
    /// The size of the function's address, which is followed by the function's size in as many
    /// bytes. Zero for a common part.
    address_size: u8,

    pub fn isCommon(entry: Entry) bool {
        return entry.common == entry.start;
    }

    /// Offset of the function's address.
    pub fn address(entry: Entry) usize {
        return entry.body + 4;
    }

    /// The entry describes no function from now on. Loaders and unwinders skip it.
    pub fn clear(entry: Entry, bytes: []u8) void {
        assert(!entry.isCommon());
        @memset(bytes[entry.address()..][0 .. 2 * @as(usize, entry.address_size)], 0);
    }
};

/// Stops at the end or at the first entry that makes no sense: then `failed` is set.
pub const Iterator = struct {
    bytes: []const u8,
    endian: std.lang.Endian,
    pointer_size: u8,
    pos: usize = 0,
    failed: bool = false,

    pub fn next(it: *Iterator) ?Entry {
        if (it.pos + 4 > it.bytes.len) return null;
        const start = it.pos;
        const length = it.int(u32, start);
        if (length == 0) return null;
        const body = start + 4;
        // No compiler writes the format for more than 4 GiB here.
        if (length < 4 or length >= 0xffff_fff0 or length > it.bytes.len - body) return it.fail();
        const end = body + length;
        it.pos = end;
        const distance = it.int(u32, body);
        if (distance == 0) return .{ .start = start, .body = body, .end = end, .common = start, .address_size = 0 };
        if (distance > body) return it.fail();
        const common = body - distance;
        const size = it.addressSize(common) orelse return it.fail();
        if (4 + 2 * @as(usize, size) > length) return it.fail();
        return .{ .start = start, .body = body, .end = end, .common = common, .address_size = size };
    }

    fn fail(it: *Iterator) ?Entry {
        it.failed = true;
        it.pos = it.bytes.len;
        return null;
    }

    fn int(it: *const Iterator, comptime T: type, at: usize) T {
        return std.mem.readInt(T, it.bytes[at..][0..@sizeOf(T)], it.endian);
    }

    /// Reads the format of addresses in the common part at `common`.
    fn addressSize(it: *const Iterator, common: usize) ?u8 {
        if (common + 9 > it.bytes.len) return null;
        const length = it.int(u32, common);
        if (length > it.bytes.len - common - 4) return null;
        var r: std.Io.Reader = .fixed(it.bytes[common + 4 ..][0..length]);
        return parseAddressSize(&r, it.pointer_size) catch null;
    }
};

fn parseAddressSize(r: *std.Io.Reader, pointer_size: u8) !u8 {
    if (try r.takeInt(u32, .little) != 0) return error.NotCommon;
    const version = try r.takeByte();
    const augmentation = try r.takeSentinel(0);
    if (augmentation.len == 0) return pointer_size;
    if (augmentation[0] != 'z') return error.Unknown;
    _ = try r.takeLeb128(u64); // code alignment
    _ = try r.takeLeb128(i64); // data alignment
    if (version == 1) _ = try r.takeByte() else _ = try r.takeLeb128(u64); // return address
    _ = try r.takeLeb128(u64); // size of the augmentation
    for (augmentation[1..]) |c| switch (c) {
        'R' => return sizeOf(try r.takeByte(), pointer_size),
        'L' => _ = try r.takeByte(),
        'P' => try r.discardAll(try sizeOf(try r.takeByte(), pointer_size)),
        'S', 'B', 'G' => {},
        else => return error.Unknown,
    };
    return pointer_size;
}

/// `DW_EH_PE_*`
fn sizeOf(encoding: u8, pointer_size: u8) !u8 {
    return switch (encoding & 0x0f) {
        0x00, 0x08 => pointer_size,
        0x02, 0x0a => 2,
        0x03, 0x0b => 4,
        0x04, 0x0c => 8,
        else => error.Unknown,
    };
}

test Iterator {
    const common = [_]u8{ 20, 0, 0, 0, 0, 0, 0, 0, 1, 'z', 'R', 0, 1, 0x78, 16, 1, 0x1b, 12, 7, 8, 0x90, 1, 0, 0 };
    const function = [_]u8{ 16, 0, 0, 0, 28, 0, 0, 0, 5, 0, 0, 0, 9, 0, 0, 0, 0, 0, 0, 0 };
    var bytes = common ++ function ++ [_]u8{ 0, 0, 0, 0 };
    var it: Iterator = .{ .bytes = &bytes, .endian = .little, .pointer_size = 8 };
    try std.testing.expect(it.next().?.isCommon());
    const entry = it.next().?;
    try std.testing.expectEqual(0, entry.common);
    try std.testing.expectEqual(4, entry.address_size);
    try std.testing.expectEqual(common.len + 8, entry.address());
    try std.testing.expectEqual(null, it.next());
    try std.testing.expect(!it.failed);
    entry.clear(&bytes);
    try std.testing.expectEqual(0, bytes[common.len + 8]);
    try std.testing.expectEqual(0, bytes[common.len + 12]);

    bytes[common.len] = 200;
    it = .{ .bytes = &bytes, .endian = .little, .pointer_size = 8 };
    _ = it.next();
    try std.testing.expectEqual(null, it.next());
    try std.testing.expect(it.failed);
}

const std = @import("std");
const assert = std.safety.assert;
