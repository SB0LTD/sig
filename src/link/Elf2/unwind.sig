//! The entries of a section `.eh_frame`: what removing functions needs, and the table for searching
//! in `.eh_frame_hdr`.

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
    /// `DW_EH_PE_*` of the function's address.
    encoding: u8,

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
        if (distance == 0) return .{ .start = start, .body = body, .end = end, .common = start, .address_size = 0, .encoding = 0 };
        if (distance > body) return it.fail();
        const common = body - distance;
        const format = it.addressFormat(common) orelse return it.fail();
        if (4 + 2 * @as(usize, format.size) > length) return it.fail();
        return .{
            .start = start,
            .body = body,
            .end = end,
            .common = common,
            .address_size = format.size,
            .encoding = format.encoding,
        };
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
    fn addressFormat(it: *const Iterator, common: usize) ?AddressFormat {
        if (common + 9 > it.bytes.len) return null;
        const length = it.int(u32, common);
        if (length > it.bytes.len - common - 4) return null;
        var r: std.Io.Reader = .fixed(it.bytes[common + 4 ..][0..length]);
        return parseAddressFormat(&r, it.pointer_size) catch null;
    }
};

const AddressFormat = struct { size: u8, encoding: u8 };

fn parseAddressFormat(r: *std.Io.Reader, pointer_size: u8) !AddressFormat {
    const absolute: AddressFormat = .{ .size = pointer_size, .encoding = 0 };
    if (try r.takeInt(u32, .little) != 0) return error.NotCommon;
    const version = try r.takeByte();
    const augmentation = try r.takeSentinel(0);
    if (augmentation.len == 0) return absolute;
    if (augmentation[0] != 'z') return error.Unknown;
    _ = try r.takeLeb128(u64); // code alignment
    _ = try r.takeLeb128(i64); // data alignment
    if (version == 1) _ = try r.takeByte() else _ = try r.takeLeb128(u64); // return address
    _ = try r.takeLeb128(u64); // size of the augmentation
    for (augmentation[1..]) |c| switch (c) {
        'R' => {
            const encoding = try r.takeByte();
            return .{ .size = try sizeOf(encoding, pointer_size), .encoding = encoding };
        },
        'L' => _ = try r.takeByte(),
        'P' => try r.discardAll(try sizeOf(try r.takeByte(), pointer_size)),
        'S', 'B', 'G' => {},
        else => return error.Unknown,
    };
    return absolute;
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

/// The table in `.eh_frame_hdr`, with which unwinders find the entry of a function without reading
/// all others: a header with the address of `.eh_frame`, the number of functions, and for each of
/// these the distances of the function and of its entry from the header, in the order of addresses.
pub const Table = struct {
    /// The version, three formats, the address of `.eh_frame` and the number of functions.
    pub const header_size = 12;
    /// `DW_EH_PE_udata4`
    const count_encoding = 0x03;
    /// `DW_EH_PE_datarel | DW_EH_PE_sdata4`
    const row_encoding = 0x3b;

    pub fn size(functions: u32) u64 {
        return header_size + 8 * @as(u64, functions);
    }

    const Row = struct {
        function: u64,
        entry: u64,

        fn lessThan(_: void, a: Row, b: Row) bool {
            return a.function < b.function;
        }
    };

    pub const Input = struct {
        /// `.eh_frame`, with everything it refers to in its place.
        bytes: []u8,
        address: u64,
        endian: std.lang.Endian,
        pointer_size: u8,
        /// Addresses are not relocated when the program starts.
        fixed: bool,

        fn iterator(input: *const Input) Iterator {
            return .{ .bytes = input.bytes, .endian = input.endian, .pointer_size = input.pointer_size };
        }

        fn int(input: *const Input, at: usize, bytes: u8, signed: bool) u64 {
            return switch (bytes) {
                2 => if (signed)
                    @bitCast(@as(i64, std.mem.readInt(i16, input.bytes[at..][0..2], input.endian)))
                else
                    std.mem.readInt(u16, input.bytes[at..][0..2], input.endian),
                4 => if (signed)
                    @bitCast(@as(i64, std.mem.readInt(i32, input.bytes[at..][0..4], input.endian)))
                else
                    std.mem.readInt(u32, input.bytes[at..][0..4], input.endian),
                8 => std.mem.readInt(u64, input.bytes[at..][0..8], input.endian),
                else => unreachable,
            };
        }

        /// The address of the function, or null if it is only known when the program runs.
        fn functionAddress(input: *const Input, entry: Entry, raw: u64) ?u64 {
            const value = switch (entry.encoding & 0xf0) {
                0x00 => if (input.fixed) raw else return null,
                0x10 => raw +% input.address +% entry.address(),
                else => return null,
            };
            return if (input.pointer_size == 4) @as(u32, @truncate(value)) else value;
        }
    };

    /// How many functions there are at most, or null if something in the section is unknown.
    pub fn count(input: *const Input) ?u32 {
        var it = input.iterator();
        var functions: u32 = 0;
        while (nextAnywhere(&it)) |entry| functions += @intFromBool(!entry.isCommon());
        return if (it.failed) null else functions;
    }

    /// Writes everything but the address of `.eh_frame` to `table`. False if there can be no table;
    /// then `table` is as it was. Zeroes between entries become a part of the entry before them,
    /// because they would be the end for who reads one entry after the other.
    pub fn write(gpa: std.mem.Allocator, input: *const Input, table: []u8, table_address: u64) error{OutOfMemory}!bool {
        if (table.len < header_size) return false;
        const rows = try gpa.alloc(Row, (table.len - header_size) / 8);
        defer gpa.free(rows);
        var used: usize = 0;
        var it = input.iterator();
        var last: ?Entry = null;
        while (nextAnywhere(&it)) |entry| {
            if (last) |before| if (before.end != entry.start)
                std.mem.writeInt(u32, input.bytes[before.start..][0..4], @intCast(entry.start - before.body), input.endian);
            last = entry;
            if (entry.isCommon()) continue;
            const at = entry.address();
            const raw = input.int(at, entry.address_size, entry.encoding & 0x08 != 0);
            const length = input.int(at + entry.address_size, entry.address_size, false);
            // A function that was removed.
            if (raw == 0 and length == 0) continue;
            const function = input.functionAddress(entry, raw) orelse return false;
            if (used == rows.len) return false;
            rows[used] = .{ .function = function, .entry = input.address +% entry.start };
            if (input.pointer_size == 8 and
                (distance(function, table_address) == null or distance(rows[used].entry, table_address) == null)) return false;
            used += 1;
        }
        if (it.failed) return false;
        std.mem.sort(Row, rows[0..used], {}, Row.lessThan);

        table[2] = count_encoding;
        table[3] = row_encoding;
        std.mem.writeInt(u32, table[8..12], @intCast(used), input.endian);
        for (rows[0..used], 0..) |row, i| {
            const bytes = table[header_size + 8 * i ..][0..8];
            std.mem.writeInt(u32, bytes[0..4], @truncate(row.function -% table_address), input.endian);
            std.mem.writeInt(u32, bytes[4..8], @truncate(row.entry -% table_address), input.endian);
        }
        @memset(table[header_size + 8 * used ..], 0);
        return true;
    }

    fn distance(to: u64, from: u64) ?i32 {
        return std.math.cast(i32, @as(i64, @bitCast(to -% from)));
    }

    /// Goes on behind zeroes, which are between the parts of different files.
    fn nextAnywhere(it: *Iterator) ?Entry {
        while (true) {
            if (it.next()) |entry| return entry;
            if (it.failed or it.pos + 4 > it.bytes.len) return null;
            it.pos += 4;
        }
    }
};

test Table {
    const common = [_]u8{ 20, 0, 0, 0, 0, 0, 0, 0, 1, 'z', 'R', 0, 1, 0x78, 16, 1, 0x1b, 12, 7, 8, 0x90, 1, 0, 0 };
    // At 0x1018: the function is at 0x1020 + 0x5000.
    const second = [_]u8{ 16, 0, 0, 0, 28, 0, 0, 0, 0, 0x50, 0, 0, 9, 0, 0, 0, 0, 0, 0, 0 };
    const gap = [_]u8{ 0, 0, 0, 0 };
    // At 0x1030: the function is at 0x1038 + 0x100.
    const first = [_]u8{ 16, 0, 0, 0, 52, 0, 0, 0, 0, 1, 0, 0, 9, 0, 0, 0, 0, 0, 0, 0 };
    const removed = [_]u8{ 16, 0, 0, 0, 72, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    var bytes = common ++ second ++ gap ++ first ++ removed ++ gap;
    const input: Table.Input = .{ .bytes = &bytes, .address = 0x1000, .endian = .little, .pointer_size = 8, .fixed = false };
    try std.testing.expectEqual(3, Table.count(&input).?);
    var table: [Table.size(3)]u8 = @splat(0xaa);
    try std.testing.expect(try Table.write(std.testing.allocator, &input, &table, 0x800));
    try std.testing.expectEqual(0x03, table[2]);
    try std.testing.expectEqual(0x3b, table[3]);
    const expected = [_]u32{ 2, 0x1138 - 0x800, 0x1030 - 0x800, 0x6020 - 0x800, 0x1018 - 0x800, 0, 0 };
    for (expected, 0..) |value, i| try std.testing.expectEqual(value, std.mem.readInt(u32, table[8 + 4 * i ..][0..4], .little));
    // The gap belongs to the entry before it.
    try std.testing.expectEqual(20, bytes[common.len]);
    // Too far away.
    try std.testing.expect(!try Table.write(std.testing.allocator, &input, &table, 0x1_0000_0000));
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
