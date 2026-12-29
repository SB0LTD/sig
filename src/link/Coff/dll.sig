//! Reads what a dynamic library exports, for programs that link with the library itself instead of
//! an import library.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Export = struct {
    name: []const u8,
    is_code: bool,
};

pub const Library = struct {
    machine: u16,
    /// The name that programs load it by. Empty if it exports nothing.
    name: []const u8 = "",
    exports: []const Export = &.{},
};

pub const Error = error{ OutOfMemory, InvalidLibrary };

pub fn isImage(bytes: []const u8) bool {
    return std.mem.startsWith(u8, bytes, "MZ");
}

const Section = struct { rva: u32, size: u32, file_offset: u32, file_size: u32, executable: bool };

const Reader = struct {
    bytes: []const u8,
    sections: []const Section,

    fn sectionAt(r: Reader, rva: u32) ?Section {
        for (r.sections) |section| {
            if (rva >= section.rva and rva - section.rva < @max(section.size, section.file_size)) return section;
        }
        return null;
    }

    fn at(r: Reader, rva: u32, len: usize) Error![]const u8 {
        const section = r.sectionAt(rva) orelse return error.InvalidLibrary;
        const offset = rva - section.rva;
        if (offset > section.file_size or section.file_size - offset < len) return error.InvalidLibrary;
        return slice(r.bytes, @as(u64, section.file_offset) + offset, len);
    }

    fn string(r: Reader, rva: u32) Error![]const u8 {
        const section = r.sectionAt(rva) orelse return error.InvalidLibrary;
        const offset = rva - section.rva;
        if (offset >= section.file_size) return error.InvalidLibrary;
        const rest = try slice(r.bytes, @as(u64, section.file_offset) + offset, section.file_size - offset);
        const end = std.mem.findScalar(u8, rest, 0) orelse return error.InvalidLibrary;
        return rest[0..end];
    }
};

fn slice(bytes: []const u8, offset: u64, len: usize) Error![]const u8 {
    if (offset > bytes.len or bytes.len - offset < len) return error.InvalidLibrary;
    return bytes[@intCast(offset)..][0..len];
}

fn int(comptime T: type, bytes: []const u8, offset: u64) Error!T {
    return std.mem.readInt(T, (try slice(bytes, offset, @sizeOf(T)))[0..@sizeOf(T)], .little);
}

/// The names point into `bytes`.
pub fn read(arena: Allocator, bytes: []const u8) Error!Library {
    const pe = try int(u32, bytes, 0x3c);
    if (!std.mem.eql(u8, try slice(bytes, pe, 4), "PE\x00\x00")) return error.InvalidLibrary;
    var library: Library = .{ .machine = try int(u16, bytes, pe + 4) };
    const section_count = try int(u16, bytes, pe + 6);
    const optional_size = try int(u16, bytes, pe + 20);
    const optional: u64 = @as(u64, pe) + 24;
    const directories: u64 = switch (try int(u16, bytes, optional)) {
        0x10b => 96,
        0x20b => 112,
        else => return error.InvalidLibrary,
    };
    if (optional_size < directories + 8) return library;

    const sections = try arena.alloc(Section, section_count);
    for (sections, 0..) |*section, i| {
        const header = try slice(bytes, optional + optional_size + (40 * i), 40);
        section.* = .{
            .size = try int(u32, header, 8),
            .rva = try int(u32, header, 12),
            .file_size = try int(u32, header, 16),
            .file_offset = try int(u32, header, 20),
            .executable = try int(u32, header, 36) & 0x2000_0000 != 0,
        };
    }
    const r: Reader = .{ .bytes = bytes, .sections = sections };
    const table_rva = try int(u32, bytes, optional + directories);
    const table_size = try int(u32, bytes, optional + directories + 4);
    if (table_rva == 0) return library;
    const table = try r.at(table_rva, 40);
    library.name = try r.string(try int(u32, table, 12));
    const function_count = try int(u32, table, 20);
    const name_count = try int(u32, table, 24);
    if (name_count == 0) return library;
    const functions = try r.at(try int(u32, table, 28), 4 * @as(usize, function_count));
    const names = try r.at(try int(u32, table, 32), 4 * @as(usize, name_count));
    const numbers = try r.at(try int(u32, table, 36), 2 * @as(usize, name_count));
    const exports = try arena.alloc(Export, name_count);
    for (exports, 0..) |*e, i| {
        const function = try int(u32, functions, 4 * @as(u64, try int(u16, numbers, 2 * i)));
        // An address within the table is the name of a function of another library.
        const is_forward = function >= table_rva and function - table_rva < table_size;
        const is_code = if (r.sectionAt(function)) |section| section.executable else false;
        e.* = .{ .name = try r.string(try int(u32, names, 4 * i)), .is_code = is_forward or is_code };
    }
    library.exports = exports;
    return library;
}

const testing = std.testing;

test "dll: refuses what is not an image" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    try testing.expectError(error.InvalidLibrary, read(arena_instance.allocator(), "MZ"));
    var bytes: [0x80]u8 = @splat(0);
    bytes[0..2].* = "MZ".*;
    bytes[0x3c] = 0x7e;
    try testing.expectError(error.InvalidLibrary, read(arena_instance.allocator(), &bytes));
}
