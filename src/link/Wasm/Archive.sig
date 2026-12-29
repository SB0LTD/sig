/// A list of long file names, delimited by a LF character (0x0a).
/// This is stored as a single slice of bytes, as the header-names
/// point to the character index of a file name, rather than the index
/// in the list.
/// Points into `file_contents`.
long_file_names: RelativeSlice,

/// Parsed table of contents.
/// Each symbol name points to a list of all definition
/// sites within the current static archive.
toc: Toc,

/// The offsets of the headers of all members which are neither the table of contents nor the
/// long names, in ascending order.
members: std.ArrayList(u32),

/// Key points into `LazyArchive` `file_contents`.
/// Value is allocated with gpa.
const Toc = std.array_hash_map.String(std.ArrayList(u32));

const ARMAG = std.elf.ARMAG;
const ARFMAG = std.elf.ARFMAG;

const RelativeSlice = struct {
    off: u32,
    len: u32,
};

const Header = extern struct {
    /// Member file name, sometimes / terminated.
    name: [16]u8,
    /// File date, decimal seconds since Epoch.
    date: [12]u8,
    /// User ID, in ASCII format.
    uid: [6]u8,
    /// Group ID, in ASCII format.
    gid: [6]u8,
    /// File mode, in ASCII octal.
    mode: [8]u8,
    /// File size, in ASCII decimal.
    size: [10]u8,
    /// Always contains ARFMAG.
    fmag: [2]u8,

    const NameOrIndex = union(enum) {
        name: []const u8,
        index: u32,
    };

    fn nameOrIndex(archive: *align(1) const Header) !NameOrIndex {
        const value = getValue(&archive.name);
        const slash_index = mem.findScalar(u8, value, '/') orelse return .{ .name = value };
        const len = value.len;
        if (slash_index == len - 1) {
            // Name stored directly
            return .{ .name = value[0..slash_index] };
        } else if (slash_index != 0) {
            return error.MalformedArchive;
        } else {
            // Name follows the header directly and its length is encoded in
            // the name field.
            const index = try std.fmt.parseInt(u32, value[slash_index + 1 ..], 10);
            return .{ .index = index };
        }
    }

    fn parsedSize(archive: Header) !u32 {
        const value = mem.trimStart(u8, getValue(&archive.size), " ");
        return std.fmt.parseInt(u32, value, 10);
    }

    /// BSD puts a long name in front of the contents, and its length in the name field.
    fn bsdNameLen(archive: Header) !?u32 {
        const value = getValue(&archive.name);
        if (!mem.startsWith(u8, value, "#1/")) return null;
        return try std.fmt.parseInt(u32, value[3..], 10);
    }

    fn getValue(raw: []const u8) []const u8 {
        return mem.trimEnd(u8, raw, &[_]u8{@as(u8, 0x20)});
    }
};

pub const Builder = struct {
    file_names: std.ArrayList(u8) = .empty,
    members: std.ArrayList(u8) = .empty,
    symbol_names: std.ArrayList(u8) = .empty,
    symbol_offsets: std.ArrayList(u32) = .empty,

    pub fn deinit(b: *Builder, gpa: Allocator) void {
        b.file_names.deinit(gpa);
        b.members.deinit(gpa);
        b.symbol_names.deinit(gpa);
        b.symbol_offsets.deinit(gpa);
        b.* = undefined;
    }

    pub fn append(b: *Builder, gpa: Allocator, name: []const u8, data: []const u8) !void {
        const member_offset: u32 = @intCast(b.members.items.len);
        const name_offset = b.file_names.items.len;

        try b.file_names.appendSlice(gpa, name);
        try b.file_names.appendSlice(gpa, "/\n");

        var name_buf: [16]u8 = undefined;
        const header_name = try std.mem.print(&name_buf, "/{d}", .{name_offset});
        const member_size = @sizeOf(Header) + mem.alignForward(usize, data.len, 2);
        var w: std.Io.Writer = .fixed(try b.members.addManyAsSlice(gpa, member_size));
        try writeHeader(&w, header_name, data.len);
        try w.writeAll(data);
        if (data.len % 2 != 0) try w.writeByte('\n');

        try b.collectSymbols(gpa, data, member_offset);
    }

    pub fn write(b: *Builder, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const symtab_size = 4 + 4 * b.symbol_offsets.items.len + b.symbol_names.items.len;
        const members_offset = ARMAG.len + @sizeOf(Header) + mem.alignForward(usize, symtab_size, 2) +
            @sizeOf(Header) + mem.alignForward(usize, b.file_names.items.len, 2);

        try w.writeAll(ARMAG);

        try writeHeader(w, "/", symtab_size);
        try w.writeInt(u32, @intCast(b.symbol_offsets.items.len), .big);
        for (b.symbol_offsets.items) |offset| try w.writeInt(u32, @intCast(members_offset + offset), .big);
        try w.writeAll(b.symbol_names.items);
        if (symtab_size % 2 != 0) try w.writeByte('\n');

        try writeHeader(w, "//", b.file_names.items.len);
        try w.writeAll(b.file_names.items);
        if (b.file_names.items.len % 2 != 0) try w.writeByte('\n');

        try w.writeAll(b.members.items);
    }

    fn collectSymbols(b: *Builder, gpa: Allocator, data: []const u8, member_offset: u32) !void {
        var reader: std.Io.Reader = .fixed(data);
        if (!mem.eql(u8, try reader.take(4), &std.wasm.magic)) return error.BadObjectMagic;
        if (!mem.eql(u8, try reader.take(4), &std.wasm.version)) return error.UnsupportedVersion;

        while (reader.seek < data.len) {
            const section_tag = try reader.takeEnum(std.wasm.Section, .little);
            const section_len = try reader.takeLeb128(u32);
            var section: std.Io.Reader = .fixed(try reader.take(section_len));
            if (section_tag != .custom) continue;

            const section_name = try readBytes(&section);
            if (mem.eql(u8, section_name, "linking")) {
                const section_version = try section.takeLeb128(u32);
                if (section_version != 2) return error.UnsupportedVersion;

                while (section.seek < section.buffer.len) {
                    const sub_type = try section.takeLeb128(u8);
                    const payload_len = try section.takeLeb128(u32);

                    var symtab: std.Io.Reader = .fixed(try section.take(payload_len));
                    if (sub_type != @backingInt(Object.SubsectionType.symbol_table)) continue;

                    const count = try symtab.takeLeb128(u32);
                    for (0..count) |_| {
                        const tag = try symtab.takeEnum(Object.Symbol.Tag, .little);
                        const flags = try symtab.takeLeb128(u32);
                        const symbol_flags: Wasm.SymbolFlags = @bitCast(flags);

                        var name: []const u8 = undefined;
                        switch (tag) {
                            .data => {
                                name = try readBytes(&symtab);
                                if (!symbol_flags.undefined) {
                                    _ = try symtab.takeLeb128(u32);
                                    _ = try symtab.takeLeb128(u64);
                                    _ = try symtab.takeLeb128(u64);
                                }
                            },
                            .section => {
                                _ = try symtab.takeLeb128(u32);
                                continue;
                            },
                            .function, .global, .event, .table => {
                                _ = try symtab.takeLeb128(u32);
                                if (!symbol_flags.undefined or symbol_flags.explicit_name) {
                                    name = try readBytes(&symtab);
                                }
                            },
                        }

                        if (!symbol_flags.undefined and symbol_flags.binding != .local) {
                            try b.symbol_names.appendSlice(gpa, name);
                            try b.symbol_names.append(gpa, 0);
                            try b.symbol_offsets.append(gpa, member_offset);
                        }
                    }
                }
                return;
            }
        }
        return error.MissingLinkingSection;
    }
};

fn writeHeader(w: *std.Io.Writer, name: []const u8, size: usize) std.Io.Writer.Error!void {
    var header: Header = .{
        .name = @splat(' '),
        .date = "0           ".*,
        .uid = "0     ".*,
        .gid = "0     ".*,
        .mode = "644     ".*,
        .size = @splat(' '),
        .fmag = ARFMAG.*,
    };
    @memcpy(header.name[0..name.len], name);
    _ = std.mem.print(&header.size, "{d}", .{size}) catch unreachable;
    try w.writeAll(mem.asBytes(&header));
}

fn readBytes(reader: *std.Io.Reader) ![]const u8 {
    const len = try reader.takeLeb128(u32);
    return reader.take(len);
}

pub fn deinit(archive: *Archive, gpa: Allocator) void {
    deinitToc(gpa, &archive.toc);
    archive.members.deinit(gpa);
    archive.* = undefined;
}

fn deinitToc(gpa: Allocator, toc: *Toc) void {
    for (toc.values()) |*value| value.deinit(gpa);
    toc.deinit(gpa);
}

/// Reads the headers of all members. `ar` of GNU and of BSD (which is what `llvm-ar` writes on macOS)
/// name members and store the table of contents differently; both are understood.
pub fn parse(gpa: Allocator, file_contents: []const u8) !Archive {
    if (!mem.startsWith(u8, file_contents, ARMAG)) {
        if (mem.startsWith(u8, file_contents, "!<thin>\n")) return error.ThinArchiveUnsupported;
        return error.BadArchiveMagic;
    }

    var archive: Archive = .{ .long_file_names = .{ .off = 0, .len = 0 }, .toc = .empty, .members = .empty };
    errdefer archive.deinit(gpa);

    var pos: usize = ARMAG.len;
    while (pos < file_contents.len) {
        const header_offset = std.math.cast(u32, pos) orelse return error.FileTooBig;
        const header = try headerAt(file_contents, pos);
        pos += @sizeOf(Header);
        const size = try header.parsedSize();
        if (size > file_contents.len - pos) return error.MalformedArchive;
        const contents = file_contents[pos..][0..size];

        const name = Header.getValue(&header.name);
        if (mem.eql(u8, name, "/")) {
            try archive.parseGnuToc(gpa, u32, contents);
        } else if (mem.eql(u8, name, "/SYM64/")) {
            try archive.parseGnuToc(gpa, u64, contents);
        } else if (mem.eql(u8, name, "//")) {
            archive.long_file_names = .{ .off = @intCast(pos), .len = size };
        } else {
            const bsd_name = if (try header.bsdNameLen()) |name_len| n: {
                if (name_len > contents.len) return error.MalformedArchive;
                break :n mem.sliceTo(contents[0..name_len], 0);
            } else name;
            const bsd_contents = contents[(try header.bsdNameLen()) orelse 0 ..];
            if (mem.eql(u8, bsd_name, "__.SYMDEF") or mem.eql(u8, bsd_name, "__.SYMDEF SORTED")) {
                try archive.parseBsdToc(gpa, bsd_contents);
            } else {
                try archive.members.append(gpa, header_offset);
            }
        }
        pos = mem.alignForward(usize, pos + size, 2);
    }

    for (archive.toc.values()) |offsets| {
        for (offsets.items) |offset| {
            if (std.sort.binarySearch(u32, archive.members.items, offset, compareOffsets) == null)
                return error.MalformedArchive;
        }
    }

    return archive;
}

fn compareOffsets(a: u32, b: u32) std.math.Order {
    return std.math.order(a, b);
}

fn headerAt(file_contents: []const u8, offset: usize) !*align(1) const Header {
    if (offset > file_contents.len or file_contents.len - offset < @sizeOf(Header)) return error.MalformedArchive;
    const header = mem.bytesAsValue(Header, file_contents[offset..][0..@sizeOf(Header)]);
    if (!mem.eql(u8, &header.fmag, ARFMAG)) return error.BadHeaderDelimiter;
    return header;
}

fn addTocEntry(archive: *Archive, gpa: Allocator, name: []const u8, offset: u32) !void {
    if (name.len == 0) return;
    const gop = try archive.toc.getOrPut(gpa, name);
    if (!gop.found_existing) gop.value_ptr.* = .empty;
    try gop.value_ptr.append(gpa, offset);
}

/// A big-endian count, that many offsets, and as many null-terminated names.
fn parseGnuToc(archive: *Archive, gpa: Allocator, comptime Int: type, contents: []const u8) !void {
    if (contents.len == 0) return;
    if (contents.len < @sizeOf(Int)) return error.MalformedArchive;
    const count = std.math.cast(usize, mem.readInt(Int, contents[0..@sizeOf(Int)], .big)) orelse return error.MalformedArchive;
    if (count > (contents.len - @sizeOf(Int)) / @sizeOf(Int)) return error.MalformedArchive;
    const offsets = contents[@sizeOf(Int)..][0 .. count * @sizeOf(Int)];
    const names = contents[@sizeOf(Int) + offsets.len ..];
    var names_pos: usize = 0;
    for (0..count) |i| {
        if (names_pos >= names.len) return error.MalformedArchive;
        const name = mem.sliceTo(names[names_pos..], 0);
        names_pos += name.len + 1;
        const offset = mem.readInt(Int, offsets[i * @sizeOf(Int) ..][0..@sizeOf(Int)], .little);
        try archive.addTocEntry(gpa, name, std.math.cast(u32, @byteSwap(offset)) orelse return error.MalformedArchive);
    }
}

/// The size of an array of (name offset, member offset), the array, the size of the names, the names.
fn parseBsdToc(archive: *Archive, gpa: Allocator, contents: []const u8) !void {
    if (contents.len < 8) return;
    const array_size: usize = mem.readInt(u32, contents[0..4], .little);
    if (array_size > contents.len - 8 or array_size % 8 != 0) return error.MalformedArchive;
    const array = contents[4..][0..array_size];
    const names_size: usize = mem.readInt(u32, contents[4 + array_size ..][0..4], .little);
    if (names_size > contents.len - 8 - array_size) return error.MalformedArchive;
    const names = contents[8 + array_size ..][0..names_size];
    var i: usize = 0;
    while (i < array_size) : (i += 8) {
        const name_offset = mem.readInt(u32, array[i..][0..4], .little);
        if (name_offset >= names.len) return error.MalformedArchive;
        try archive.addTocEntry(gpa, mem.sliceTo(names[name_offset..], 0), mem.readInt(u32, array[i + 4 ..][0..4], .little));
    }
}

/// From a given file offset, starts reading for a file header.
/// When found, parses the object file into an `Object` and returns it.
pub fn parseObject(
    archive: *const Archive,
    wasm: *Wasm,
    file_contents: []const u8,
    object_offset: u32,
    path: Path,
    host_name: Wasm.OptionalString,
    scratch_space: *Object.ScratchSpace,
    inclusion: Object.Inclusion,
    gc_sections: bool,
) !Object {
    const header = try headerAt(file_contents, object_offset);
    const size = try header.parsedSize();
    const contents_start = @as(usize, object_offset) + @sizeOf(Header);
    if (size > file_contents.len - contents_start) return error.MalformedArchive;
    const contents = file_contents[contents_start..][0..size];

    if (try header.bsdNameLen()) |name_len| {
        if (name_len > contents.len) return error.MalformedArchive;
        const name = mem.sliceTo(contents[0..name_len], 0);
        return Object.parse(wasm, contents[name_len..], path, name, host_name, scratch_space, inclusion, gc_sections);
    }

    const object_name = switch (try header.nameOrIndex()) {
        .name => |name| name,
        .index => |index| n: {
            const long_file_names = file_contents[archive.long_file_names.off..][0..archive.long_file_names.len];
            if (index >= long_file_names.len) return error.MalformedArchive;
            const name = mem.sliceTo(long_file_names[index..], 0x0a);
            break :n mem.trimEnd(u8, name, "/");
        },
    };
    return Object.parse(wasm, contents, path, object_name, host_name, scratch_space, inclusion, gc_sections);
}

test "archives of GNU and BSD" {
    const gpa = std.testing.allocator;

    const gnu = "!<arch>\n" ++
        "/               0           0     0     644     12        `\n" ++
        "\x00\x00\x00\x01\x00\x00\x00\x50f\x00\x00\x00" ++
        "a.o/            0           0     0     644     3         `\nabc\n" ++
        "b.o/            0           0     0     644     2         `\nde";
    var a = try parse(gpa, gnu);
    defer a.deinit(gpa);
    try std.testing.expectEqualSlices(u32, &.{ 0x50, 0x90 }, a.members.items);
    try std.testing.expectEqualSlices(u32, &.{0x50}, a.toc.get("f").?.items);

    const bsd = "!<arch>\n" ++
        "#1/12           0           0     0     644     32        `\n__.SYMDEF\x00\x00\x00" ++
        "\x08\x00\x00\x00\x00\x00\x00\x00\x64\x00\x00\x00\x04\x00\x00\x00f\x00\x00\x00" ++
        "#1/4            0           0     0     644     6         `\na.o\x00de";
    var b = try parse(gpa, bsd);
    defer b.deinit(gpa);
    try std.testing.expectEqualSlices(u32, &.{0x64}, b.members.items);
    try std.testing.expectEqualSlices(u32, &.{0x64}, b.toc.get("f").?.items);

    try std.testing.expectError(error.MalformedArchive, parse(gpa, gnu[0 .. gnu.len - 1]));
}

const Archive = @This();

const std = @import("std");
const mem = std.mem;
const Allocator = std.mem.Allocator;
const Path = std.Build.Cache.Path;

const Wasm = @import("../Wasm.sig");
const Object = @import("Object.sig");
