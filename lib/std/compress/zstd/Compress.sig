//! A fast Zstandard encoder for data that is complete in memory.
//!
//! It finds repetitions with one hash table and writes them with the predefined tables of the format
//! (RFC 8878, 3.1.1.3.2.2); bytes that are not part of a repetition are stored as they are. That gives
//! about the ratio of LZ4, at a similar speed. Every decoder reads the result.
//!
//! Frames can follow each other, so large inputs can be cut into pieces that are compressed at the
//! same time.

const Compress = @This();
const std = @import("../../std.sig");
const assert = std.safety.assert;
const mem = std.mem;
const zstd = @import("../zstd.sig");
const Writer = std.Io.Writer;

/// The largest input of one frame.
pub const frame_len_max = 1 << 20;

const hash_bits = 16;
const match_len_min = 4;

/// For every hash the last place that had it, plus one.
table: [1 << hash_bits]u32,
sequences: [zstd.block_size_max / match_len_min]Sequence,
literals: [zstd.block_size_max]u8,
block: [zstd.block_size_max]u8,

const Sequence = struct {
    literal_len: u32,
    match_len: u32,
    offset: u32,
};

/// Writes `input` as one frame. The contents of `c` do not need to be initialized.
pub fn writeFrame(c: *Compress, w: *Writer, input: []const u8) Writer.Error!void {
    assert(input.len <= frame_len_max);
    @memset(&c.table, 0);
    try w.writeInt(u32, @backingInt(zstd.Decompress.Frame.Magic.zstandard), .little);
    // A single segment, whose size is a field of four bytes.
    try w.writeByte(0b10_1_0_0_0_00);
    try w.writeInt(u32, @intCast(input.len), .little);
    var start: usize = 0;
    while (true) {
        const end = @min(start + zstd.block_size_max, input.len);
        const last = end == input.len;
        const raw = input[start..end];
        if (c.compressBlock(input, start, end)) |compressed| {
            try writeBlockHeader(w, last, 2, compressed.len);
            try w.writeAll(compressed);
        } else {
            try writeBlockHeader(w, last, 0, raw.len);
            try w.writeAll(raw);
        }
        if (last) return;
        start = end;
    }
}

fn writeBlockHeader(w: *Writer, last: bool, kind: u24, size: usize) Writer.Error!void {
    try w.writeInt(u24, @intFromBool(last) | (kind << 1) | (@as(u24, @intCast(size)) << 3), .little);
}

/// Returns null if the block would not get smaller.
fn compressBlock(c: *Compress, input: []const u8, start: usize, end: usize) ?[]const u8 {
    var sequence_count: usize = 0;
    var literal_count: usize = 0;
    // The start of the bytes that are not written yet.
    var anchor = start;
    var pos = start;
    while (pos + 8 <= end) {
        const word = mem.readInt(u32, input[pos..][0..4], .little);
        const slot = &c.table[(word *% 2654435761) >> (32 - hash_bits)];
        const candidate = slot.*;
        slot.* = @intCast(pos + 1);
        if (candidate == 0 or mem.readInt(u32, input[candidate - 1 ..][0..4], .little) != word) {
            // Data without repetitions is passed with growing steps.
            pos += 1 + ((pos - anchor) >> 6);
            continue;
        }
        var from: usize = candidate - 1;
        var len: usize = 4;
        while (pos + len < end and input[from + len] == input[pos + len]) len += 1;
        while (pos > anchor and from > 0 and input[from - 1] == input[pos - 1]) {
            pos -= 1;
            from -= 1;
            len += 1;
        }
        const literals = input[anchor..pos];
        @memcpy(c.literals[literal_count..][0..literals.len], literals);
        literal_count += literals.len;
        c.sequences[sequence_count] = .{
            .literal_len = @intCast(literals.len),
            .match_len = @intCast(len),
            .offset = @intCast(pos - from),
        };
        sequence_count += 1;
        pos += len;
        anchor = pos;
    }
    if (sequence_count == 0) return null;
    const rest = input[anchor..end];
    @memcpy(c.literals[literal_count..][0..rest.len], rest);
    literal_count += rest.len;

    // With one byte less than the input, so that a full buffer means that it was not worth it.
    var w: Writer = .fixed(c.block[0 .. end - start - 1]);
    writeLiterals(&w, c.literals[0..literal_count]) catch return null;
    writeSequences(&w, c.sequences[0..sequence_count]) catch return null;
    return w.buffered();
}

fn writeLiterals(w: *Writer, literals: []const u8) Writer.Error!void {
    const len: u24 = @intCast(literals.len);
    if (len < 1 << 5)
        try w.writeByte(@intCast(len << 3))
    else if (len < 1 << 12)
        try w.writeInt(u16, @intCast((len << 4) | 0b01_00), .little)
    else
        try w.writeInt(u24, (len << 4) | 0b11_00, .little);
    try w.writeAll(literals);
}

fn writeSequences(w: *Writer, sequences: []const Sequence) Writer.Error!void {
    const n = sequences.len;
    if (n < 128) {
        try w.writeByte(@intCast(n));
    } else if (n < 0x7f00) {
        try w.writeByte(@intCast((n >> 8) + 128));
        try w.writeByte(@truncate(n));
    } else {
        try w.writeByte(255);
        try w.writeInt(u16, @intCast(n - 0x7f00), .little);
    }
    try w.writeByte(0); // all three with the predefined tables

    // A decoder reads the bits from the last one to the first, so everything is written backwards.
    var bits: BitWriter = .{ .w = w };
    var i = n - 1;
    var codes: Codes = .init(sequences[i]);
    var literal_state = literal_table.start(codes.literal);
    var match_state = match_table.start(codes.match);
    var offset_state = offset_table.start(codes.offset);
    try codes.writeExtra(&bits);
    while (i > 0) {
        i -= 1;
        codes = .init(sequences[i]);
        try offset_table.encode(&bits, &offset_state, codes.offset);
        try match_table.encode(&bits, &match_state, codes.match);
        try literal_table.encode(&bits, &literal_state, codes.literal);
        try codes.writeExtra(&bits);
    }
    try match_table.finish(&bits, match_state);
    try offset_table.finish(&bits, offset_state);
    try literal_table.finish(&bits, literal_state);
    try bits.finish();
}

const Codes = struct {
    sequence: Sequence,
    literal: u6,
    match: u6,
    offset: u5,

    fn init(sequence: Sequence) Codes {
        return .{
            .sequence = sequence,
            .literal = literalCode(sequence.literal_len),
            .match = matchCode(sequence.match_len),
            .offset = @intCast(std.math.log2_int(u32, sequence.offset + 3)),
        };
    }

    fn writeExtra(codes: *const Codes, bits: *BitWriter) Writer.Error!void {
        const literal_base, const literal_bits = zstd.literals_length_code_table[codes.literal];
        try bits.write(codes.sequence.literal_len - literal_base, literal_bits);
        const match_base, const match_bits = zstd.match_length_code_table[codes.match];
        try bits.write(codes.sequence.match_len - match_base, match_bits);
        // The values one to three mean offsets that were used before.
        try bits.write(codes.sequence.offset + 3 - (@as(u32, 1) << codes.offset), codes.offset);
    }
};

fn literalCode(len: u32) u6 {
    if (len < 16) return @intCast(len);
    if (len >= 64) return @as(u6, std.math.log2_int(u32, len)) + 19;
    var code: u6 = 24;
    while (zstd.literals_length_code_table[code].@"0" > len) code -= 1;
    return code;
}

fn matchCode(len: u32) u6 {
    if (len < 35) return @intCast(len - 3);
    if (len >= 131) return @as(u6, std.math.log2_int(u32, len - 3)) + 36;
    var code: u6 = 42;
    while (zstd.match_length_code_table[code].@"0" > len) code -= 1;
    return code;
}

const BitWriter = struct {
    w: *Writer,
    pending: u64 = 0,
    count: u6 = 0,

    fn write(b: *BitWriter, value: u32, count: u5) Writer.Error!void {
        assert(value < @as(u64, 1) << count);
        b.pending |= @as(u64, value) << b.count;
        b.count += count;
        while (b.count >= 8) {
            try b.w.writeByte(@truncate(b.pending));
            b.pending >>= 8;
            b.count -= 8;
        }
    }

    /// The highest bit that is set in the last byte marks the end.
    fn finish(b: *BitWriter) Writer.Error!void {
        try b.write(1, 1);
        if (b.count > 0) try b.w.writeByte(@truncate(b.pending));
    }
};

const literal_table: EncodeTable(zstd.default_accuracy_log.literal, 36) = .init(&zstd.literals_length_default_distribution);
const match_table: EncodeTable(zstd.default_accuracy_log.match, 53) = .init(&zstd.match_lengths_default_distribution);
const offset_table: EncodeTable(zstd.default_accuracy_log.offset, 29) = .init(&zstd.offset_codes_default_distribution);

/// Finite state entropy coding of `symbol_count` symbols with `1 << log` states.
fn EncodeTable(comptime log: u4, comptime symbol_count: usize) type {
    return struct {
        /// The states that decode to a symbol, from low to high, one symbol after the other.
        states: [size]u16,
        symbols: [symbol_count]struct {
            /// Where the states of the symbol start in `states`.
            first: u16,
            /// How many there are.
            count: u16,
        },

        const Table = @This();
        const size = 1 << log;

        fn init(distribution: *const [symbol_count]i16) Table {
            @setEvalBranchQuota(50_000);
            // Which symbol each state stands for. Rare symbols (-1) have one state each, at the end.
            var symbol_of: [size]u8 = undefined;
            var end: usize = size;
            for (distribution, 0..) |probability, symbol| if (probability == -1) {
                end -= 1;
                symbol_of[end] = @intCast(symbol);
            };
            var state: usize = 0;
            for (distribution, 0..) |probability, symbol| {
                if (probability <= 0) continue;
                for (0..@intCast(probability)) |_| {
                    symbol_of[state] = @intCast(symbol);
                    while (true) {
                        state = (state + (size >> 1) + (size >> 3) + 3) % size;
                        if (state < end) break;
                    }
                }
            }
            assert(state == 0);

            var table: Table = undefined;
            var index: usize = 0;
            for (&table.symbols, 0..) |*entry, symbol| {
                entry.first = @intCast(index);
                for (symbol_of, 0..) |other, s| if (other == symbol) {
                    table.states[index] = @intCast(s);
                    index += 1;
                };
                entry.count = @intCast(index - entry.first);
            }
            return table;
        }

        /// A state in which a decoder has `symbol`.
        fn start(table: *const Table, symbol: usize) u16 {
            return table.states[table.symbols[symbol].first];
        }

        /// Goes from `state` to one in which a decoder has `symbol`, and which leads to `state` with
        /// the bits that this writes.
        fn encode(table: *const Table, bits: *BitWriter, state: *u16, symbol: usize) Writer.Error!void {
            // The states of a symbol share all following states: with the number `count + i` of the
            // `i`th state, a decoder reads as many bits as bring that number to at least `size`.
            const entry = table.symbols[symbol];
            const next = @as(u16, size) + state.*;
            var count: u4 = 0;
            while (next >> count >= 2 * entry.count) count += 1;
            assert(next >> count >= entry.count);
            try bits.write(next & ((@as(u16, 1) << count) - 1), count);
            state.* = table.states[entry.first + (next >> count) - entry.count];
        }

        fn finish(_: *const Table, bits: *BitWriter, state: u16) Writer.Error!void {
            try bits.write(state, log);
        }
    };
}

fn testRoundTrip(input: []const u8) !usize {
    const gpa = std.testing.allocator;
    const c = try gpa.create(Compress);
    defer gpa.destroy(c);
    var compressed: Writer.Allocating = .init(gpa);
    defer compressed.deinit();
    var rest = input;
    while (true) {
        const piece = rest[0..@min(rest.len, frame_len_max)];
        try c.writeFrame(&compressed.writer, piece);
        rest = rest[piece.len..];
        if (rest.len == 0) break;
    }
    var in: std.Io.Reader = .fixed(compressed.written());
    var stream: zstd.Decompress = .init(&in, &.{}, .{});
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    _ = try stream.reader.streamRemaining(&out.writer);
    try std.testing.expectEqualSlices(u8, input, out.written());
    return compressed.written().len;
}

test "round trip of small and repetitive data" {
    _ = try testRoundTrip("");
    _ = try testRoundTrip("a");
    _ = try testRoundTrip("abcdefghijklmnopqrstuvwxyz");
    _ = try testRoundTrip("abcabcabcabcabcabcabcabcabcabcabcabcabc");
    const zeroes: [300_000]u8 = @splat(0);
    try std.testing.expect(try testRoundTrip(&zeroes) < 200);
}

test "round trip of random data with repetitions" {
    const gpa = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(0x1234);
    const random = prng.random();
    const buffer = try gpa.alloc(u8, frame_len_max + 200_000);
    defer gpa.free(buffer);
    for (0..12) |round| {
        const input = buffer[0..if (round < 10) random.uintLessThan(usize, 200_000) + 1 else buffer.len];
        var end: usize = 0;
        while (end < input.len) {
            // Short, middle and long pieces: every kind of code.
            const len = @min(input.len - end, @as(usize, 1) + random.uintLessThan(usize, @as(usize, 1) << random.intRangeAtMost(u5, 0, 17)));
            if (end > 0 and random.boolean()) {
                const from = random.uintLessThan(usize, end);
                for (input[end..][0..len], input[from..][0..len]) |*to, byte| to.* = byte;
            } else random.bytes(input[end..][0..len]);
            end += len;
        }
        try std.testing.expect(try testRoundTrip(input) <= input.len + 64);
    }
}

test "codes of lengths" {
    for (16..70_000) |len| {
        const code = literalCode(@intCast(len));
        const base, const bits = zstd.literals_length_code_table[code];
        try std.testing.expect(len >= base and len - base < @as(usize, 1) << bits);
    }
    for (3..100_000) |len| {
        const code = matchCode(@intCast(len));
        const base, const bits = zstd.match_length_code_table[code];
        try std.testing.expect(len >= base and len - base < @as(usize, 1) << bits);
    }
}
