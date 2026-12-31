//! `-gz`: sections for debuggers of a finished object, compressed as ELF has it (SHF_COMPRESSED with
//! a header in front of the contents). Relocations stay as they are: they count in what the contents
//! are afterwards. Linkers and debuggers undo it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const Kind = enum { none, zlib, zstd };

/// lib/std has the encoder.
pub const has_zstd = @hasDecl(std.compress.zstd, "Compress");

/// `file`: an object without segments. A section that does not get smaller stays.
pub fn elf(gpa: Allocator, file: []const u8, kind: Kind) error{ OutOfMemory, Invalid }![]u8 {
    const x: File = .{ .bytes = file, .wide = file.len > 5 and file[4] == 2, .order = if (file.len > 5 and file[5] == 2) .big else .little };
    const size: usize = if (x.wide) 64 else 40;
    if (file.len < 64 or !std.mem.eql(u8, file[0..4], "\x7fELF")) return error.Invalid;
    const table = try x.word(0, if (x.wide) 40 else 32);
    const count = try x.int(u16, if (x.wide) 60 else 48);
    const names = try x.int(u16, if (x.wide) 62 else 50);
    if (names >= count or table > file.len or count * size > file.len - table) return error.Invalid;

    var out: Writer.Allocating = try .initCapacity(gpa, file.len);
    defer out.deinit();
    const w = &out.writer;
    w.writeAll(file[0..(if (x.wide) @as(usize, 64) else 52)]) catch return error.OutOfMemory;
    const headers = try gpa.dupe(u8, file[table..][0 .. count * size]);
    defer gpa.free(headers);
    const h: File = .{ .bytes = headers, .wide = x.wide, .order = x.order };
    const strings = try contents(&h, file, names * size);
    for (0..count) |i| {
        const at = i * size;
        const kind_of = try h.int(u32, at + 4);
        // SHT_NULL, SHT_NOBITS.
        if (kind_of == 0) continue;
        const bytes = if (kind_of == 8) "" else try contents(&h, file, at);
        const name_at = try h.int(u32, at);
        if (name_at >= strings.len) return error.Invalid;
        const name = std.mem.sliceTo(strings[name_at..], 0);
        const flags = try h.word(at, 8);
        // SHF_ALLOC, SHF_COMPRESSED.
        const packed_: ?[]u8 = if (kind_of == 1 and flags & 0x802 == 0 and std.mem.startsWith(u8, name, ".debug_"))
            try compress(gpa, bytes, @max(1, try h.word(at, if (x.wide) 48 else 32)), kind, x.wide, x.order)
        else
            null;
        defer if (packed_) |p| gpa.free(p);
        if (packed_) |_| {
            put(&h, headers, at, 8, flags | 0x800);
            put(&h, headers, at, if (x.wide) 48 else 32, if (x.wide) 8 else 4);
        }
        const alignment = @max(1, try h.word(at, if (x.wide) 48 else 32));
        if (!std.math.isPowerOfTwo(alignment)) return error.Invalid;
        if (kind_of != 8) w.splatByteAll(0, std.mem.alignForward(usize, w.end, alignment) - w.end) catch return error.OutOfMemory;
        put(&h, headers, at, if (x.wide) 24 else 16, w.end);
        const now = packed_ orelse bytes;
        if (kind_of != 8) put(&h, headers, at, if (x.wide) 32 else 20, now.len);
        w.writeAll(now) catch return error.OutOfMemory;
    }
    w.splatByteAll(0, std.mem.alignForward(usize, w.end, 8) - w.end) catch return error.OutOfMemory;
    const place = w.end;
    w.writeAll(headers) catch return error.OutOfMemory;
    put(&x, w.buffered(), 0, if (x.wide) 40 else 32, place);
    return out.toOwnedSlice();
}

const File = struct {
    bytes: []const u8,
    wide: bool,
    order: std.lang.Endian,

    fn int(x: *const File, comptime T: type, at: usize) error{Invalid}!T {
        if (at > x.bytes.len or x.bytes.len - at < @sizeOf(T)) return error.Invalid;
        return std.mem.readInt(T, x.bytes[at..][0..@sizeOf(T)], x.order);
    }
    /// A number of the size of an address.
    fn word(x: *const File, start: usize, off: usize) error{Invalid}!usize {
        if (!x.wide) return try x.int(u32, start + off);
        return std.math.cast(usize, try x.int(u64, start + off)) orelse error.Invalid;
    }
};
fn put(x: *const File, bytes: []u8, start: usize, off: usize, value: usize) void {
    if (x.wide) {
        std.mem.writeInt(u64, bytes[start + off ..][0..8], value, x.order);
    } else std.mem.writeInt(u32, bytes[start + off ..][0..4], @intCast(value), x.order);
}
/// Of the section whose header is at `at`.
fn contents(h: *const File, file: []const u8, at: usize) error{Invalid}![]const u8 {
    const off = try h.word(at, if (h.wide) 24 else 16);
    const len = try h.word(at, if (h.wide) 32 else 20);
    if (off > file.len or len > file.len - off) return error.Invalid;
    return file[off..][0..len];
}

/// Null: it would not get smaller.
fn compress(gpa: Allocator, bytes: []const u8, alignment: usize, kind: Kind, wide: bool, order: std.lang.Endian) error{OutOfMemory}!?[]u8 {
    var out: Writer.Allocating = try .initCapacity(gpa, bytes.len / 2 + 64);
    defer out.deinit();
    write(gpa, &out.writer, bytes, alignment, kind, wide, order) catch return error.OutOfMemory;
    if (out.written().len >= bytes.len) return null;
    return try out.toOwnedSlice();
}
fn write(gpa: Allocator, w: *Writer, bytes: []const u8, alignment: usize, kind: Kind, wide: bool, order: std.lang.Endian) (Writer.Error || error{OutOfMemory})!void {
    try w.writeInt(u32, if (kind == .zstd) 2 else 1, order);
    if (wide) {
        try w.writeInt(u32, 0, order);
        try w.writeInt(u64, bytes.len, order);
        try w.writeInt(u64, alignment, order);
    } else {
        try w.writeInt(u32, @intCast(bytes.len), order);
        try w.writeInt(u32, @intCast(alignment), order);
    }
    if (kind == .zstd) {
        if (!has_zstd) unreachable;
        const Zstd = std.compress.zstd.Compress;
        const c = try gpa.create(Zstd);
        defer gpa.destroy(c);
        var at: usize = 0;
        while (true) {
            const part = bytes[at..][0..@min(Zstd.frame_len_max, bytes.len - at)];
            try c.writeFrame(w, part);
            at += part.len;
            if (at == bytes.len) return;
        }
    }
    const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(window);
    const c = try gpa.create(std.compress.flate.Compress);
    defer gpa.destroy(c);
    c.* = try .init(w, window, .zlib, .fastest);
    try c.writer.writeAll(bytes);
    try c.finish();
}

test elf {
    const gpa = std.testing.allocator;
    const sig_asm = @import("sig_asm");
    const line = "    .long .Lentry, 1, 2, 3, 4, 5, 6, 7\n";
    const source = "    .text\nf:  ret\n    .section .debug_info,\"\",%progbits\n.Lentry:\n" ++ line ** 40 ++ "    .section .debug_str,\"\",%progbits\n    .byte 1\n";
    for ([_]sig_asm.Target{ .{ .arch = .aarch64, .format = .elf }, .{ .arch = .x86, .format = .elf }, .{ .arch = .s390x, .format = .elf } }) |target| {
        const text = if (target.arch != .s390x) source else "    .text\nf:  br %r14\n" ++ source[comptime std.mem.find(u8, source, "    .section").?..];
        const mem = try gpa.alignedAlloc(u8, .@"16", 1 << 20);
        defer gpa.free(mem);
        const buffer = try gpa.alloc(u8, 1 << 16);
        defer gpa.free(buffer);
        var diag: sig_asm.Diag = .{};
        const out = try sig_asm.assemble(text, .{ .target = target }, mem, &diag);
        const plain = try sig_asm.object.write(&out, target, buffer);
        for ([_]Kind{ .zlib, .zstd }) |kind| {
            if (kind == .zstd and !has_zstd) continue;
            const file = try elf(gpa, plain, kind);
            defer gpa.free(file);
            try std.testing.expect(file.len < plain.len);
            const x: File = .{ .bytes = file, .wide = target.arch != .x86, .order = if (target.arch == .s390x) .big else .little };
            const old: File = .{ .bytes = plain, .wide = x.wide, .order = x.order };
            const size: usize = if (x.wide) 64 else 40;
            const table = try x.word(0, if (x.wide) 40 else 32);
            const before = try old.word(0, if (x.wide) 40 else 32);
            const count = try x.int(u16, if (x.wide) 60 else 48);
            const headers: File = .{ .bytes = file[table..], .wide = x.wide, .order = x.order };
            const olds: File = .{ .bytes = plain[before..], .wide = x.wide, .order = x.order };
            var seen: u32 = 0;
            for (1..count) |i| {
                if (try headers.int(u32, i * size + 4) == 8) continue;
                const was = try contents(&olds, plain, i * size);
                const is = try contents(&headers, file, i * size);
                if (try headers.word(i * size, 8) & 0x800 == 0) {
                    try std.testing.expectEqualSlices(u8, was, is);
                    continue;
                }
                seen += 1;
                const head: File = .{ .bytes = is, .wide = x.wide, .order = x.order };
                try std.testing.expectEqual(was.len, try head.word(0, if (x.wide) 8 else 4));
                var reader: std.Io.Reader = .fixed(is[(if (x.wide) @as(usize, 24) else 12)..]);
                var again: Writer.Allocating = .init(gpa);
                defer again.deinit();
                if (kind == .zlib) {
                    var d: std.compress.flate.Decompress = .init(&reader, .zlib, &.{});
                    _ = try d.reader.streamRemaining(&again.writer);
                } else {
                    var d: std.compress.zstd.Decompress = .init(&reader, &.{}, .{});
                    _ = try d.reader.streamRemaining(&again.writer);
                }
                try std.testing.expectEqualSlices(u8, was, again.written());
            }
            try std.testing.expectEqual(1, seen);
        }
    }
}
