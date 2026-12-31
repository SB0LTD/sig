//! The sections `.sig_lto` of an object file (Lto.sig). Anything that is no object, or a damaged one, is
//! `Invalid` and never read past its end; the linker says what is wrong with it.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{ OutOfMemory, Invalid };

const View = struct {
    b: []const u8,
    big: bool = false,

    fn at(v: View, off: u64, n: u64) error{Invalid}![]const u8 {
        if (off > v.b.len or n > v.b.len - off) return error.Invalid;
        return v.b[@intCast(off)..][0..@intCast(n)];
    }
    fn int(v: View, comptime T: type, off: u64) error{Invalid}!T {
        return std.mem.readInt(T, (try v.at(off, @sizeOf(T)))[0..@sizeOf(T)], if (v.big) .big else .little);
    }
};

/// Appends what `bytes` has to `out`.
pub fn collect(gpa: Allocator, out: *std.ArrayList(u8), bytes: []const u8, format: std.Target.ObjectFormat) Error!void {
    var v: View = .{ .b = bytes };
    switch (format) {
        .elf => {
            if (!std.mem.startsWith(u8, bytes, "\x7fELF") or bytes.len < 52) return error.Invalid;
            const wide = bytes[4] == 2;
            v.big = bytes[5] == 2;
            const table: u64 = if (wide) try v.int(u64, 40) else try v.int(u32, 32);
            if (table == 0) return;
            const size: u64 = try v.int(u16, if (wide) 58 else 46);
            var count: u64 = try v.int(u16, if (wide) 60 else 48);
            var names: u64 = try v.int(u16, if (wide) 62 else 50);
            if (size < @as(u64, if (wide) 64 else 40)) return error.Invalid;
            _ = try v.at(table, size);
            // Too many for 16 bits: the first entry says how many.
            if (count == 0) count = if (wide) try v.int(u64, table + 32) else try v.int(u32, table + 20);
            if (names == 0xffff) names = try v.int(u32, table + @as(u64, if (wide) 40 else 24));
            if (count > bytes.len / size or names >= count) return error.Invalid;
            _ = try v.at(table, count * size);
            const text = try content(v, table + names * size, wide);
            for (0..@intCast(count)) |i| {
                const h = table + i * size;
                const name = try v.int(u32, h);
                if (name > text.len) return error.Invalid;
                const kind = try v.int(u32, h + 4);
                if (kind != 1 or !std.mem.startsWith(u8, text[name..], ".sig_lto\x00")) continue;
                try out.appendSlice(gpa, try content(v, h, wide));
            }
        },
        .coff => {
            // More than 65279 sections: a longer header.
            const large = bytes.len >= 56 and std.mem.startsWith(u8, bytes, "\x00\x00\xff\xff");
            const count: u64 = if (large) try v.int(u32, 44) else try v.int(u16, 2);
            const table: u64 = if (large) 56 else 20 + @as(u64, try v.int(u16, 16));
            _ = try v.at(table, count * 40);
            for (0..@intCast(count)) |i| {
                const h = table + i * 40;
                if (!std.mem.eql(u8, try v.at(h, 8), ".sig_lto")) continue;
                try out.appendSlice(gpa, try v.at(try v.int(u32, h + 20), try v.int(u32, h + 16)));
            }
        },
        .macho => {
            if (try v.int(u32, 0) != 0xfeed_facf) return error.Invalid;
            const commands = try v.int(u32, 16);
            var at: u64 = 32;
            for (0..commands) |_| {
                const size = try v.int(u32, at + 4);
                if (size < 8) return error.Invalid;
                _ = try v.at(at, size);
                if (try v.int(u32, at) == 0x19) {
                    const count: u64 = try v.int(u32, at + 64);
                    if (72 + count * 80 > size) return error.Invalid;
                    for (0..@intCast(count)) |i| {
                        const h = at + 72 + i * 80;
                        if (!std.mem.startsWith(u8, try v.at(h, 16), "__sig_lto\x00")) continue;
                        try out.appendSlice(gpa, try v.at(try v.int(u32, h + 48), try v.int(u64, h + 40)));
                    }
                }
                at += size;
            }
        },
        .wasm => {
            if (!std.mem.startsWith(u8, bytes, "\x00asm") or bytes.len < 8) return error.Invalid;
            var at: u64 = 8;
            while (at < bytes.len) {
                const kind = (try v.at(at, 1))[0];
                at += 1;
                const size = try leb(v, &at);
                const end = at + size;
                _ = try v.at(at, size);
                if (kind == 0) {
                    const len = try leb(v, &at);
                    if (at > end or len > end - at) return error.Invalid;
                    if (std.mem.eql(u8, try v.at(at, len), ".sig_lto")) try out.appendSlice(gpa, try v.at(at + len, end - at - len));
                }
                at = end;
            }
        },
        else => {},
    }
}

/// A number of WebAssembly, of at most 32 bits.
fn leb(v: View, at: *u64) error{Invalid}!u32 {
    var r: u64 = 0;
    for (0..5) |k| {
        const b = (try v.at(at.*, 1))[0];
        at.* += 1;
        r |= @as(u64, b & 0x7f) << @intCast(7 * k);
        if (b < 0x80) return std.math.cast(u32, r) orelse error.Invalid;
    }
    return error.Invalid;
}

/// Of the ELF section whose header is at `h`.
fn content(v: View, h: u64, wide: bool) error{Invalid}![]const u8 {
    return if (wide) v.at(try v.int(u64, h + 24), try v.int(u64, h + 32)) else v.at(try v.int(u32, h + 16), try v.int(u32, h + 20));
}

test "a damaged object is an error" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var bytes: [300]u8 = undefined;
    var prng: std.Random.DefaultPrng = .init(1);
    const starts = [_][]const u8{ "\x7fELF\x02\x01", "\x7fELF\x01\x02", "\x64\x86\x02\x00", "\xcf\xfa\xed\xfe", "\x00asm\x01\x00\x00\x00" };
    for (starts, [_]std.Target.ObjectFormat{ .elf, .elf, .coff, .macho, .wasm }) |start, format| {
        for (0..300) |_| {
            for (&bytes) |*b| b.* = if (prng.random().boolean()) prng.random().int(u8) else 0;
            @memcpy(bytes[0..start.len], start);
            collect(gpa, &out, bytes[0..prng.random().uintAtMost(usize, bytes.len)], format) catch |e| try std.testing.expectEqual(error.Invalid, e);
        }
    }
}
