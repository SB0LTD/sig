//! `-ofmt=raw`: a linked ELF file as the bytes that it puts into memory.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Compilation = @import("../../Compilation.sig");

/// Turns the linked file into its bare contents: what is loaded, from the lowest address on.
pub fn rewriteElfFileAsRaw(comp: *Compilation, arena: Allocator, output_file: Io.File) !void {
    const io = comp.io;
    const diags = &comp.link_diags;
    const stat = output_file.stat(io) catch |err|
        return diags.fail("failed to stat linked raw output: {t}", .{err});
    var reader_buffer: [1024]u8 = undefined;
    var reader: Io.File.Reader = .initSize(output_file, io, &reader_buffer, stat.size);
    const header = std.elf.Header.read(&reader.interface) catch |err| switch (err) {
        error.ReadFailed => return diags.fail("failed to read internal link output: {t}", .{reader.err.?}),
        else => |e| return diags.fail("internal link output is not valid ELF: {t}", .{e}),
    };

    var base_addr: u64 = std.math.maxInt(u64);
    var end_addr: u64 = 0;
    var sections = header.iterateSectionHeaders(&reader);
    while (try sections.next()) |section| {
        if (!rawSectionPayload(section)) continue;
        base_addr = @min(base_addr, section.addr);
        end_addr = @max(end_addr, std.math.add(u64, section.addr, section.size) catch
            return diags.fail("raw output address range overflows", .{}));
    }

    if (base_addr == std.math.maxInt(u64)) {
        return output_file.setLength(io, 0) catch |err|
            diags.fail("failed to truncate empty raw output: {t}", .{err});
    }

    const image_size_u64 = end_addr - base_addr;
    const image_size = std.math.cast(usize, image_size_u64) orelse
        return diags.fail("raw output is too large: 0x{x} bytes", .{image_size_u64});
    const image = try arena.alloc(u8, image_size);
    @memset(image, 0);

    sections = header.iterateSectionHeaders(&reader);
    while (try sections.next()) |section| {
        if (!rawSectionPayload(section)) continue;
        const output_offset: usize = @intCast(section.addr - base_addr);
        const section_size: usize = @intCast(section.size);
        const destination = image[output_offset..][0..section_size];
        const amount = output_file.readPositionalAll(io, destination, section.offset) catch |err|
            return diags.fail("failed to read linked section for raw output: {t}", .{err});
        if (amount != section_size) {
            return diags.fail("short read while producing raw output: expected {d} bytes, found {d}", .{
                section_size,
                amount,
            });
        }
    }

    output_file.writePositionalAll(io, image, 0) catch |err|
        return diags.fail("failed to write raw output: {t}", .{err});
    output_file.setLength(io, image_size_u64) catch |err|
        return diags.fail("failed to set raw output length: {t}", .{err});
}

fn rawSectionPayload(section: std.elf.Elf64.Shdr) bool {
    return section.type != .NULL and
        section.type != .NOBITS and
        section.size != 0 and
        section.flags.shf.ALLOC;
}
