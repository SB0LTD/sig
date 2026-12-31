//! Writes a whole file from its parts, for programs whose layout does not come from `MappedFile`.

pub const Section = struct {
    name: []const u8,
    type: elf.SHT,
    flags: elf.SHF,
    address: u64 = 0,
    size: u64,
    alignment: u64,
    entsize: u64 = 0,
    link: Link = .none,
    info: u32 = 0,
    place: union(enum) {
        /// Where in `File.loaded` it is.
        loaded: u64,
        contents: []const u8,
    },

    pub const Link = union(enum) {
        none,
        symtab,
        strtab,
        /// Its number, from 1.
        section: u32,
    };
};

pub const File = struct {
    class: elf.CLASS,
    endian: std.lang.Endian,
    /// The header of another file for the same machine.
    ehdr: []const u8,
    entry: u64,
    program_headers: []const ProgramHeader,
    /// The start of the file, with room for its header and the program headers.
    loaded: []const u8,
    /// Without the first one, which is empty, and the names of the sections.
    sections: []const Section,
};

pub fn write(gpa: Allocator, file: File) Allocator.Error![]u8 {
    return switch (file.class) {
        .@"32" => writeClass(elf.Elf32, gpa, file),
        .@"64" => writeClass(elf.Elf64, gpa, file),
        .NONE, _ => unreachable, // no machine has another one
    };
}

fn writeClass(comptime ElfN: type, gpa: Allocator, file: File) Allocator.Error![]u8 {
    assert(file.loaded.len >= @sizeOf(ElfN.Ehdr) + file.program_headers.len * @sizeOf(ElfN.Phdr));
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(gpa);
    try names.append(gpa, 0);
    const shdrs = try gpa.alloc(ElfN.Shdr, file.sections.len + 2);
    defer gpa.free(shdrs);
    const empty: ElfN.Shdr = .{
        .name = 0,
        .type = .NULL,
        .flags = .{ .shf = .{} },
        .addr = 0,
        .offset = 0,
        .size = 0,
        .link = 0,
        .info = 0,
        .addralign = 0,
        .entsize = 0,
    };
    shdrs[0] = empty;

    w.writeAll(file.loaded) catch return error.OutOfMemory;
    for (file.sections, shdrs[1 .. 1 + file.sections.len]) |*section, *shdr| {
        shdr.* = .{
            .name = @intCast(names.items.len),
            .type = section.type,
            .flags = .{ .shf = section.flags },
            .addr = @intCast(section.address),
            .offset = @intCast(switch (section.place) {
                .loaded => |offset| offset,
                .contents => |bytes| offset: {
                    const offset = try pad(w, section.alignment);
                    w.writeAll(bytes) catch return error.OutOfMemory;
                    break :offset offset;
                },
            }),
            .size = @intCast(section.size),
            .link = switch (section.link) {
                .none => 0,
                .symtab => indexOf(file.sections, .SYMTAB),
                .strtab => indexOf(file.sections, .STRTAB),
                .section => |number| number,
            },
            .info = section.info,
            .addralign = @intCast(section.alignment),
            .entsize = @intCast(section.entsize),
        };
        try names.appendSlice(gpa, section.name);
        try names.append(gpa, 0);
    }
    const names_shdr = &shdrs[shdrs.len - 1];
    names_shdr.* = empty;
    names_shdr.name = @intCast(names.items.len);
    try names.appendSlice(gpa, ".shstrtab\x00");
    names_shdr.type = .STRTAB;
    names_shdr.addralign = 1;
    names_shdr.offset = @intCast(try pad(w, 1));
    names_shdr.size = @intCast(names.items.len);
    w.writeAll(names.items) catch return error.OutOfMemory;

    const shoff = try pad(w, @alignOf(ElfN.Shdr));
    for (shdrs) |shdr| w.writeStruct(shdr, file.endian) catch return error.OutOfMemory;

    const bytes = try out.toOwnedSlice();
    errdefer comptime unreachable;
    var r: std.Io.Reader = .fixed(file.ehdr);
    var ehdr = r.takeStruct(ElfN.Ehdr, file.endian) catch unreachable; // the caller has a whole one
    ehdr.entry = @intCast(file.entry);
    ehdr.phoff = if (file.program_headers.len == 0) 0 else @sizeOf(ElfN.Ehdr);
    ehdr.phnum = @intCast(file.program_headers.len);
    ehdr.shoff = @intCast(shoff);
    ehdr.shnum = @intCast(shdrs.len);
    ehdr.shstrndx = @intCast(shdrs.len - 1);
    var header_writer: std.Io.Writer = .fixed(bytes);
    header_writer.writeStruct(ehdr, file.endian) catch unreachable; // `loaded` has room, see above
    for (file.program_headers) |*ph| header_writer.writeStruct(@as(ElfN.Phdr, .{
        .type = ph.type,
        .flags = ph.flags,
        .offset = @intCast(ph.offset),
        .vaddr = @intCast(ph.address),
        .paddr = @intCast(ph.load_address),
        .filesz = @intCast(ph.file_size),
        .memsz = @intCast(ph.size),
        .@"align" = @intCast(ph.alignment),
    }), file.endian) catch unreachable;
    return bytes;
}

fn indexOf(sections: []const Section, @"type": elf.SHT) u32 {
    // `.dynstr` has the same type as `.strtab`.
    for (sections, 1..) |*section, i| if (section.type == @"type" and !section.flags.ALLOC) return @intCast(i);
    return 0;
}

fn pad(w: *std.Io.Writer, alignment: u64) Allocator.Error!u64 {
    // An `Allocating` writer keeps everything in its buffer.
    const offset = std.mem.alignForward(u64, w.end, @max(alignment, 1));
    w.splatByteAll(0, @intCast(offset - w.end)) catch return error.OutOfMemory;
    return offset;
}

const std = @import("std");
const elf = std.elf;
const assert = std.safety.assert;
const Allocator = std.mem.Allocator;
const ProgramHeader = @import("ScriptLayout.sig").ProgramHeader;
