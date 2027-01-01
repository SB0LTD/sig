//! Runs on the host for the tests in `linux.sig`.
//!
//! elf_tool check <file> build-id <hex>|relocs|zlib <section>
//! elf_tool thin <archive> <member>

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 4) return error.MissingArguments;
    if (mem.eql(u8, args[1], "thin")) return makeThinArchive(init.io, arena, args[2], args[3]);
    if (!mem.eql(u8, args[1], "check")) return error.UnknownCommand;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, args[2], arena, .limited(1 << 30));
    switch (bytes[4]) {
        1 => try check(elf.Elf32, bytes, args[3..]),
        2 => try check(elf.Elf64, bytes, args[3..]),
        else => return error.UnknownClass,
    }
}

/// All targets of these tests are little-endian, like the hosts.
fn read(comptime T: type, bytes: []const u8, offset: usize) T {
    return mem.bytesToValue(T, bytes[offset..][0..@sizeOf(T)]);
}

fn check(comptime Class: type, bytes: []const u8, args: []const [:0]const u8) !void {
    const ehdr = read(Class.Ehdr, bytes, 0);
    const shoff: usize = @intCast(ehdr.shoff);
    const names = read(Class.Shdr, bytes, shoff + @as(usize, ehdr.shstrndx) * @sizeOf(Class.Shdr));
    var number_of_relocs: usize = 0;
    for (0..ehdr.shnum) |i| {
        const shdr = read(Class.Shdr, bytes, shoff + i * @sizeOf(Class.Shdr));
        const name = mem.sliceTo(bytes[@as(usize, @intCast(names.offset)) + shdr.name ..], 0);
        const offset: usize = @intCast(shdr.offset);
        const size: usize = @intCast(shdr.size);
        if (mem.eql(u8, args[0], "build-id") and mem.eql(u8, name, ".note.gnu.build-id")) {
            // Lengths of the name and of the ID, type 3, the name.
            var wanted: [32]u8 = undefined;
            const id = try std.fmt.hexToBytes(&wanted, args[1]);
            const note = bytes[offset..][0..size];
            if (read(u32, note, 4) != id.len or read(u32, note, 8) != 3) return error.WrongNote;
            if (!mem.eql(u8, note[12..16], "GNU\x00")) return error.WrongNote;
            if (!mem.eql(u8, note[16..][0..id.len], id)) return error.WrongBuildId;
            return;
        }
        if (mem.eql(u8, args[0], "relocs") and mem.startsWith(u8, name, ".rela.text")) {
            number_of_relocs += size / @as(usize, @intCast(shdr.entsize));
        }
        if (mem.eql(u8, args[0], "zlib") and mem.eql(u8, name, args[1])) {
            if (!shdr.flags.shf.COMPRESSED) return error.NotCompressed;
            const chdr = read(Class.Chdr, bytes, offset);
            if (chdr.type != .ZLIB) return error.WrongCompression;
            // That of the C library alone is tiny.
            if (chdr.size < 0x1_0000) return error.ProgramWithoutDebugInformation;
            var reader: std.Io.Reader = .fixed(bytes[offset + @sizeOf(Class.Chdr) ..][0 .. size - @sizeOf(Class.Chdr)]);
            var window: [std.compress.flate.max_window_len]u8 = undefined;
            var decompress: std.compress.flate.Decompress = .init(&reader, .zlib, &window);
            if (try decompress.reader.discardRemaining() != chdr.size) return error.WrongSize;
            return;
        }
    }
    if (number_of_relocs == 0) return error.NotFound;
}

fn makeThinArchive(io: std.Io, arena: mem.Allocator, path: []const u8, member: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const size = (try cwd.readFileAlloc(io, member, arena, .limited(1 << 30))).len;
    const table = try arena.print("{s}/\n", .{member});
    const data = try arena.print("!<thin>\n{s:<48}{d:<10}`\n{s}{s}{s:<16}{d:<12}{d:<6}{d:<6}{s:<8}{d:<10}`\n", .{
        "//", table.len, table, if (table.len % 2 != 0) "\n" else "",
        "/0", 0,         0,     0,
        "644", size,
    });
    try cwd.writeFile(io, .{ .sub_path = path, .data = data });
}

const std = @import("std");
const elf = std.elf;
const mem = std.mem;
