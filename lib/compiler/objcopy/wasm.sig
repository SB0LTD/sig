//! WebAssembly modules for `sig objcopy`: sections are left out or added, and everything that stays is
//! copied as it is.

const std = @import("std");
const mem = std.mem;
const Writer = std.Io.Writer;

pub const Options = struct {
    /// Leaves out DWARF.
    strip_debug: bool = false,
    /// Leaves out names and producers as well.
    strip_all: bool = false,
    /// Only this custom section stays.
    only_section: ?[]const u8 = null,
    add_section: ?AddSection = null,

    pub const AddSection = struct {
        name: []const u8,
        contents: []const u8,
    };
};

pub const Error = error{
    /// Not a module, or a part of it reaches past its end.
    InvalidModule,
    /// The sections of an object refer to each other by number.
    ObjectFile,
    SectionNotFound,
    SectionTooBig,
    WriteFailed,
};

pub const magic = "\x00asm";

pub fn copy(module: []const u8, w: *Writer, options: Options) Error!void {
    if (module.len < 8 or !mem.startsWith(u8, module, magic)) return error.InvalidModule;
    if (mem.readInt(u32, module[4..8], .little) != 1) return error.InvalidModule; // also components
    const removes = options.strip_debug or options.strip_all or options.only_section != null;

    // Everything is checked before anything is written.
    var found = options.only_section == null;
    var it: Iterator = .{ .module = module, .pos = 8 };
    while (try it.next()) |section| {
        const name = section.custom_name orelse continue;
        if (removes and (mem.eql(u8, name, "linking") or mem.startsWith(u8, name, "reloc."))) return error.ObjectFile;
        if (options.only_section) |only| found = found or mem.eql(u8, name, only);
    }
    if (!found) return error.SectionNotFound;

    try w.writeAll(module[0..8]);
    it = .{ .module = module, .pos = 8 };
    while (try it.next()) |section| {
        if (keeps(section, options)) try w.writeAll(section.bytes);
    }

    if (options.add_section) |added| {
        var name_len_buffer: [5]u8 = undefined;
        var name_len: Writer = .fixed(&name_len_buffer);
        name_len.writeUleb128(std.math.cast(u32, added.name.len) orelse return error.SectionTooBig) catch unreachable;
        const size = name_len.buffered().len + added.name.len + added.contents.len;
        try w.writeByte(@backingInt(std.wasm.Section.custom));
        try w.writeUleb128(std.math.cast(u32, size) orelse return error.SectionTooBig);
        try w.writeAll(name_len.buffered());
        try w.writeAll(added.name);
        try w.writeAll(added.contents);
    }
}

fn keeps(section: Section, options: Options) bool {
    if (options.only_section) |only| {
        return mem.eql(u8, section.custom_name orelse return false, only);
    }
    const name = section.custom_name orelse return true;
    if ((options.strip_debug or options.strip_all) and mem.startsWith(u8, name, ".debug_")) return false;
    if (options.strip_all and (mem.eql(u8, name, "name") or mem.eql(u8, name, "producers"))) return false;
    return true;
}

const Section = struct {
    /// With its number and size.
    bytes: []const u8,
    custom_name: ?[]const u8,
};

const Iterator = struct {
    module: []const u8,
    pos: usize,

    fn next(it: *Iterator) error{InvalidModule}!?Section {
        const start = it.pos;
        if (start == it.module.len) return null;
        const size, const body = try readUleb(it.module, start + 1);
        if (size > it.module.len - body) return error.InvalidModule;
        it.pos = body + size;
        return .{
            .bytes = it.module[start..it.pos],
            .custom_name = if (it.module[start] != @backingInt(std.wasm.Section.custom)) null else name: {
                const name_len, const name_start = try readUleb(it.module[0..it.pos], body);
                if (name_len > it.pos - name_start) return error.InvalidModule;
                break :name it.module[name_start..][0..name_len];
            },
        };
    }
};

fn readUleb(bytes: []const u8, pos: usize) error{InvalidModule}!struct { u32, usize } {
    if (pos >= bytes.len) return error.InvalidModule;
    var reader: std.Io.Reader = .fixed(bytes[pos..]);
    const value = reader.takeLeb128(u32) catch return error.InvalidModule;
    return .{ value, pos + reader.seek };
}

const header = magic ++ "\x01\x00\x00\x00";
const type_section = "\x01\x04\x01\x60\x00\x00";
const name_section = "\x00\x07\x04name\x00\x00";
const debug_section = "\x00\x0d\x0b.debug_info\xaa";
const producers_section = "\x00\x0b\x09producers\x00";

fn expectCopy(expected: []const u8, module: []const u8, options: Options) !void {
    var buffer: [128]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    try copy(module, &w, options);
    try std.testing.expectEqualSlices(u8, expected, w.buffered());
}

test copy {
    const module = header ++ type_section ++ debug_section ++ name_section ++ producers_section;
    try expectCopy(module, module, .{});
    try expectCopy(header ++ type_section ++ name_section ++ producers_section, module, .{ .strip_debug = true });
    try expectCopy(header ++ type_section, module, .{ .strip_all = true });
    try expectCopy(header ++ name_section, module, .{ .only_section = "name" });
    try expectCopy(header ++ type_section ++ "\x00\x05\x02hi\x07\x08", module, .{
        .strip_all = true,
        .add_section = .{ .name = "hi", .contents = "\x07\x08" },
    });
}

test "copy refuses" {
    const expectError = std.testing.expectError;
    var buffer: [128]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    try expectError(error.InvalidModule, copy("\x7fELF\x01\x00\x00\x00", &w, .{}));
    try expectError(error.InvalidModule, copy(header ++ "\x01\x05\x00", &w, .{}));
    try expectError(error.InvalidModule, copy(header ++ "\x00\x02\x04n", &w, .{}));
    try expectError(error.SectionNotFound, copy(header ++ type_section, &w, .{ .only_section = "name" }));
    const object = header ++ "\x00\x09\x07linking\x02";
    try expectError(error.ObjectFile, copy(object, &w, .{ .strip_debug = true }));
    try std.testing.expectEqual(0, w.buffered().len);
}
