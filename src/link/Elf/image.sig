//! `-ofmt=raw` and `-ofmt=hex`: a linked ELF file as what a programmer writes into a chip or a
//! loader copies into memory. Both ELF linkers call `rewrite` when their file is complete.
//!
//! Load addresses count (`p_paddr`), not those where the program looks for its data: the first
//! values of variables in RAM lie in flash.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Compilation = @import("../../Compilation.sig");

const Piece = struct {
    address: u64,
    bytes: []const u8,

    fn before(_: void, a: Piece, b: Piece) bool {
        return a.address < b.address;
    }
};

pub fn rewrite(comp: *Compilation, arena: Allocator, file: Io.File) !void {
    const io = comp.io;
    const diags = &comp.link_diags;
    const format = comp.config.image;

    const stat = file.stat(io) catch |err|
        return diags.fail("failed to stat the linked file: {t}", .{err});
    const size = std.math.cast(usize, stat.size) orelse
        return diags.fail("the linked file is too large: 0x{x} bytes", .{stat.size});
    const input = try arena.alloc(u8, size);
    const amount = file.readPositionalAll(io, input, 0) catch |err|
        return diags.fail("failed to read the linked file: {t}", .{err});
    if (amount != size) return diags.fail("failed to read the linked file: unexpected end", .{});

    const found = pieces(arena, input) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return diags.fail("the linked file is not valid ELF", .{}),
    };
    const output = switch (format) {
        .none => unreachable,
        .raw => raw(arena, found.pieces),
        .hex => hex(arena, found.pieces, found.entry),
    } catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Overlap => return diags.fail("-ofmt={t}: two sections have the same load address", .{format}),
        error.TooLarge => return diags.fail("-ofmt={t}: load addresses from 0x{x} to 0x{x} do not fit", .{
            format, found.pieces[0].address, found.pieces[found.pieces.len - 1].address,
        }),
    };

    file.writePositionalAll(io, output, 0) catch |err|
        return diags.fail("failed to write the {t} output: {t}", .{ format, err });
    file.setLength(io, output.len) catch |err|
        return diags.fail("failed to set the length of the {t} output: {t}", .{ format, err });
}

/// What the file puts into memory, by load address.
fn pieces(arena: Allocator, input: []const u8) !struct { pieces: []const Piece, entry: u64 } {
    var fixed: Io.Reader = .fixed(input);
    const header = std.elf.Header.read(&fixed) catch return error.InvalidElf;

    var list: std.ArrayList(Piece) = .empty;
    var sections = header.iterateSectionHeadersBuffer(input);
    while (sections.next() catch return error.InvalidElf) |section| {
        if (section.type == .NULL or section.type == .NOBITS or section.size == 0 or !section.flags.shf.ALLOC) continue;
        if (section.offset > input.len or section.size > input.len - section.offset) return error.InvalidElf;
        var address = section.addr;
        var segments = header.iterateProgramHeadersBuffer(input);
        while (segments.next() catch return error.InvalidElf) |segment| {
            if (segment.type != .LOAD or section.offset < segment.offset) continue;
            const in = section.offset - segment.offset;
            if (in >= segment.filesz or section.size > segment.filesz - in) continue;
            address = segment.paddr +% in;
            break;
        }
        if (address > std.math.maxInt(u64) - section.size) return error.InvalidElf;
        try list.append(arena, .{
            .address = address,
            .bytes = input[@intCast(section.offset)..][0..@intCast(section.size)],
        });
    }
    std.mem.sort(Piece, list.items, {}, Piece.before);
    return .{ .pieces = list.items, .entry = header.entry };
}

fn checkOverlap(list: []const Piece) error{Overlap}!void {
    for (list[1..], list[0 .. list.len - 1]) |b, a| {
        if (b.address - a.address < a.bytes.len) return error.Overlap;
    }
}

/// From the lowest address on, with zeroes between the pieces.
fn raw(arena: Allocator, list: []const Piece) ![]const u8 {
    if (list.len == 0) return "";
    try checkOverlap(list);
    const last = list[list.len - 1];
    const size = std.math.cast(usize, last.address + last.bytes.len - list[0].address) orelse return error.TooLarge;
    const image = try arena.alloc(u8, size);
    @memset(image, 0);
    for (list) |p| @memcpy(image[@intCast(p.address - list[0].address)..][0..p.bytes.len], p.bytes);
    return image;
}

/// Intel's format: lines with 16 bytes, an address of 16 bits and a check sum. Other lines say the
/// upper half of the addresses that follow, and where the program starts.
fn hex(arena: Allocator, list: []const Piece, entry: u64) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (list.len != 0) {
        try checkOverlap(list);
        const last = list[list.len - 1];
        if (last.address + last.bytes.len > 1 << 32) return error.TooLarge;
        var upper: u16 = 0;
        for (list) |p| {
            var at: usize = 0;
            while (at < p.bytes.len) {
                const address: u32 = @intCast(p.address + at);
                const half: u16 = @intCast(address >> 16);
                if (half != upper) {
                    upper = half;
                    try record(arena, &out, .upper, 0, &.{ @intCast(half >> 8), @truncate(half) });
                }
                // Not over the end of what `upper` reaches.
                const n = @min(16, p.bytes.len - at, @as(usize, 0x1_0000) - (address & 0xffff));
                try record(arena, &out, .data, @truncate(address), p.bytes[at..][0..n]);
                at += n;
            }
        }
    }
    if (entry != 0 and list.len != 0) {
        const start = std.math.cast(u32, entry) orelse return error.TooLarge;
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, start, .big);
        try record(arena, &out, .start, 0, &bytes);
    }
    try record(arena, &out, .end, 0, &.{});
    return out.items;
}

const Kind = enum(u8) { data = 0, end = 1, upper = 4, start = 5 };

fn record(arena: Allocator, out: *std.ArrayList(u8), kind: Kind, address: u16, bytes: []const u8) Allocator.Error!void {
    var buffer: [4 + 16 + 1]u8 = undefined;
    buffer[0] = @intCast(bytes.len);
    std.mem.writeInt(u16, buffer[1..3], address, .big);
    buffer[3] = @backingInt(kind);
    @memcpy(buffer[4..][0..bytes.len], bytes);
    var sum: u8 = 0;
    for (buffer[0 .. 4 + bytes.len]) |b| sum +%= b;
    buffer[4 + bytes.len] = 0 -% sum;

    const digits = "0123456789ABCDEF";
    try out.append(arena, ':');
    for (buffer[0 .. 5 + bytes.len]) |b| try out.appendSlice(arena, &.{ digits[b >> 4], digits[b & 15] });
    try out.appendSlice(arena, "\r\n");
}

test "hex" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The first line is the example of Intel's description.
    try std.testing.expectEqualStrings(
        ":10010000214601360121470136007EFE09D2190140\r\n" ++
            ":020000040800F2\r\n" ++
            ":02FFFE00AABB9C\r\n" ++
            ":020000040801F1\r\n" ++
            ":01000000CC33\r\n" ++
            ":0400000508000101ED\r\n" ++
            ":00000001FF\r\n",
        try hex(arena, &.{
            .{ .address = 0x100, .bytes = "\x21\x46\x01\x36\x01\x21\x47\x01\x36\x00\x7e\xfe\x09\xd2\x19\x01" },
            .{ .address = 0x0800_fffe, .bytes = "\xaa\xbb\xcc" },
        }, 0x0800_0101),
    );
    try std.testing.expectEqualStrings(":00000001FF\r\n", try hex(arena, &.{}, 0));
    try std.testing.expectError(error.TooLarge, hex(arena, &.{.{ .address = 0xffff_ffff, .bytes = "ab" }}, 0));
}

test "raw" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("ab\x00\x00c", try raw(arena, &.{
        .{ .address = 0x1000, .bytes = "ab" },
        .{ .address = 0x1004, .bytes = "c" },
    }));
    try std.testing.expectError(error.Overlap, raw(arena, &.{
        .{ .address = 0x1000, .bytes = "ab" },
        .{ .address = 0x1001, .bytes = "c" },
    }));
}
