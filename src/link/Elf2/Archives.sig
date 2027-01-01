//! The members of static libraries that are not part of the link yet. A member is only linked when
//! it defines a symbol that something else needs, so what a program defines itself wins over the
//! same name in a library, and unused members need nothing.
//!
//! The names come from the symbol tables of the members, not from the index of the archive, which is
//! optional.

arena: std.heap.ArenaAllocator,
members: std.ArrayList(Member) = .empty,
/// The first member that defines the name. The keys are in `arena`.
definitions: std.array_hash_map.String(u32) = .empty,
/// The COMDAT groups that are part of the link. The keys are in `arena`.
groups: std.array_hash_map.String(void) = .empty,

const Archives = @This();

pub const Member = struct {
    path: std.Build.Cache.Path,
    /// None for a file of its own, which a thin archive names.
    name: ?[]const u8,
    offset: u64,
    size: u64,
    used: bool = false,
};

pub fn init(gpa: Allocator) Archives {
    return .{ .arena = .init(gpa) };
}

pub fn deinit(archives: *Archives, gpa: Allocator) void {
    archives.members.deinit(gpa);
    archives.definitions.deinit(gpa);
    archives.groups.deinit(gpa);
    archives.arena.deinit();
}

/// The member that defines `name`, unless it is part of the link already. The caller links it.
pub fn take(archives: *Archives, name: []const u8) ?Member {
    const index = archives.definitions.get(name) orelse return null;
    const member = &archives.members.items[index];
    if (member.used) return null;
    member.used = true;
    return member.*;
}

/// True for the first group with this signature.
pub fn addGroup(archives: *Archives, gpa: Allocator, signature: []const u8) Allocator.Error!bool {
    const gop = try archives.groups.getOrPut(gpa, signature);
    if (gop.found_existing) return false;
    errdefer _ = archives.groups.pop();
    gop.key_ptr.* = try archives.arena.allocator().dupe(u8, signature);
    return true;
}

pub const AddError = Allocator.Error || Io.File.SeekError || Io.Reader.Error || error{BadMember};

/// `path` lives as long as the link. The reader is anywhere in the file afterwards.
pub fn add(
    archives: *Archives,
    gpa: Allocator,
    comptime ElfN: type,
    endian: std.lang.Endian,
    path: std.Build.Cache.Path,
    name: ?[]const u8,
    fr: *Io.File.Reader,
    offset: u64,
    size: u64,
) AddError!void {
    const arena = archives.arena.allocator();
    const index: u32 = @intCast(archives.members.items.len);
    try archives.members.append(gpa, .{
        .path = path,
        .name = if (name) |n| try arena.dupe(u8, n) else null,
        .offset = offset,
        .size = size,
    });

    const r = &fr.interface;
    if (size < @sizeOf(ElfN.Ehdr)) return error.BadMember;
    try fr.seekTo(offset);
    if (!std.mem.eql(u8, try r.peek(std.elf.MAGIC.len), std.elf.MAGIC)) return error.BadMember;
    const ehdr = try r.peekStruct(ElfN.Ehdr, endian);
    // `loadObject` says what is wrong with the file once it is needed.
    if (ehdr.shoff == 0 or ehdr.shentsize < @sizeOf(ElfN.Shdr) or ehdr.shoff >= size) return;
    try fr.seekTo(offset + ehdr.shoff);
    const shnum: u64 = if (ehdr.shnum != 0) ehdr.shnum else (try r.peekStruct(ElfN.Shdr, endian)).size;
    const symtab: ElfN.Shdr = for (0..std.math.cast(usize, shnum) orelse return error.BadMember) |_| {
        const shdr = try r.peekStruct(ElfN.Shdr, endian);
        try r.discardAll(ehdr.shentsize);
        if (shdr.type == .SYMTAB) break shdr;
    } else return;
    if (symtab.link >= shnum or symtab.entsize < @sizeOf(ElfN.Sym) or symtab.offset > size or symtab.size > size - symtab.offset)
        return error.BadMember;
    try fr.seekTo(offset + ehdr.shoff + @as(u64, ehdr.shentsize) * symtab.link);
    const strtab_shdr = try r.peekStruct(ElfN.Shdr, endian);
    if (strtab_shdr.offset > size or strtab_shdr.size > size - strtab_shdr.offset) return error.BadMember;
    const strtab = try gpa.alloc(u8, @intCast(strtab_shdr.size));
    defer gpa.free(strtab);
    try fr.seekTo(offset + strtab_shdr.offset);
    try r.readSliceAll(strtab);

    // The global symbols come last.
    const count = symtab.size / symtab.entsize;
    if (symtab.info >= count) return;
    try fr.seekTo(offset + symtab.offset + @as(u64, symtab.entsize) * symtab.info);
    for (symtab.info..@intCast(count)) |_| {
        const sym = try r.peekStruct(ElfN.Sym, endian);
        try r.discardAll64(symtab.entsize);
        if (sym.shndx == std.elf.SHN_UNDEF or sym.info.bind == .LOCAL) continue;
        if (sym.name >= strtab.len) return error.BadMember;
        const full_name = std.mem.sliceTo(strtab[sym.name..], 0);
        // `name@@version` is what a reference to `name` finds.
        const plain_name = full_name[0 .. std.mem.findScalar(u8, full_name, '@') orelse full_name.len];
        const gop = try archives.definitions.getOrPut(gpa, plain_name);
        if (gop.found_existing) continue;
        errdefer _ = archives.definitions.pop();
        gop.key_ptr.* = try arena.dupe(u8, plain_name);
        gop.value_ptr.* = index;
    }
}

test addGroup {
    const gpa = std.testing.allocator;
    var archives: Archives = .init(gpa);
    defer archives.deinit(gpa);
    try std.testing.expect(try archives.addGroup(gpa, "_ZN1aC1Ev"));
    try std.testing.expect(try archives.addGroup(gpa, "_ZN1bC1Ev"));
    try std.testing.expect(!try archives.addGroup(gpa, "_ZN1aC1Ev"));
}

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
