//! The table `.gnu.hash`, with which a dynamic loader finds symbols by name.

pub const Layout = struct {
    /// Symbols in the table: the last ones of `.dynsym`, in the order of their buckets.
    count: u32,
    buckets: u32,
    /// Words of the filter that says which names are not there.
    filter: u32,
    word_size: u8,

    const header_size = 16;
    const shift = 26;

    pub fn init(count: u32, word_size: u8) Layout {
        return .{
            .count = count,
            .buckets = @max(1, count / 4),
            // 12 bits for each symbol.
            .filter = std.math.ceilPowerOfTwoAssert(u32, @max(1, count *| 12 / (@as(u32, word_size) * 8))),
            .word_size = word_size,
        };
    }

    pub fn size(layout: Layout) u64 {
        return header_size + @as(u64, layout.filter) * layout.word_size + 4 * (@as(u64, layout.buckets) + layout.count);
    }

    /// `hashes` has the names in the order of `.dynsym`; `first` is the number of the first one.
    pub fn write(layout: Layout, bytes: []u8, hashes: []const u32, first: u32, endian: std.lang.Endian) void {
        assert(hashes.len == layout.count);
        assert(bytes.len == layout.size());
        @memset(bytes, 0);
        for ([_]u32{ layout.buckets, first, layout.filter, shift }, 0..) |word, i| put(bytes, i * 4, word, endian);

        const filter = bytes[header_size..][0 .. @as(usize, layout.filter) * layout.word_size];
        const buckets = bytes[header_size + filter.len ..][0 .. @as(usize, layout.buckets) * 4];
        const chain = bytes[header_size + filter.len + buckets.len ..];
        const bits: u32 = @as(u32, layout.word_size) * 8;
        for (hashes, 0..) |h, i| {
            const word = (h / bits) % layout.filter;
            for ([_]u32{ h % bits, (h >> shift) % bits }) |bit| {
                const byte = switch (endian) {
                    .little => bit / 8,
                    .big => layout.word_size - 1 - bit / 8,
                };
                filter[word * layout.word_size + byte] |= @as(u8, 1) << @intCast(bit % 8);
            }
            const bucket = h % layout.buckets;
            if (i == 0 or hashes[i - 1] % layout.buckets != bucket) put(buckets, bucket * 4, first + @as(u32, @intCast(i)), endian);
            const is_last = i + 1 == hashes.len or hashes[i + 1] % layout.buckets != bucket;
            put(chain, i * 4, (h & ~@as(u32, 1)) | @intFromBool(is_last), endian);
        }
    }
};

fn put(bytes: []u8, offset: usize, value: u32, endian: std.lang.Endian) void {
    std.mem.writeInt(u32, bytes[offset..][0..4], value, endian);
}

pub fn hash(name: []const u8) u32 {
    var h: u32 = 5381;
    for (name) |c| h = h *% 33 +% c;
    return h;
}

test Layout {
    try std.testing.expectEqual(0x156b2bb8, hash("printf"));
    try std.testing.expectEqual(5381, hash(""));

    for ([_]std.lang.Endian{ .little, .big }) |endian| for ([_]u8{ 4, 8 }) |word_size| {
        const names = [_][]const u8{ "printf", "exit", "syscall", "flapenguin.me", "a", "b", "c", "d", "e" };
        const layout: Layout = .init(names.len, word_size);
        var hashes: [names.len]u32 = undefined;
        for (names, &hashes) |name, *h| h.* = hash(name);
        std.mem.sort(u32, &hashes, layout.buckets, struct {
            fn lessThan(buckets: u32, a: u32, b: u32) bool {
                return a % buckets < b % buckets;
            }
        }.lessThan);
        var buffer: [512]u8 = undefined;
        const bytes = buffer[0..@intCast(layout.size())];
        layout.write(bytes, &hashes, 3, endian);

        // As a loader looks for each.
        const chains = Layout.header_size + layout.filter * word_size + layout.buckets * 4;
        for (names) |name| {
            const h = hash(name);
            const bucket = std.mem.readInt(u32, bytes[Layout.header_size + layout.filter * word_size + (h % layout.buckets) * 4 ..][0..4], endian);
            try std.testing.expect(bucket >= 3);
            var i = bucket - 3;
            while (true) : (i += 1) {
                const entry = std.mem.readInt(u32, bytes[chains + i * 4 ..][0..4], endian);
                if ((entry | 1) == (h | 1)) break;
                try std.testing.expect((entry & 1) == 0);
            }
            try std.testing.expectEqual(h, hashes[i]);
        }
    };
}

const std = @import("std");
const assert = std.safety.assert;
