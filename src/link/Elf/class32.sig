//! 32-bit ELF files. The linker works with the structures of 64-bit ELF; here they are read from and
//! written to files of either class.

pub const Small = bool;

/// Whether the files for `target` are 32-bit ELF.
pub fn isSmall(target: *const std.Target) Small {
    return target.ptrBitWidth() == 32;
}

/// The structure of 32-bit ELF for `T`, one of `elf.Elf64`.
pub fn Narrow(comptime T: type) type {
    return switch (T) {
        elf.Elf64.Ehdr => elf.Elf32.Ehdr,
        elf.Elf64.Shdr => elf.Elf32.Shdr,
        elf.Elf64.Chdr => elf.Elf32.Chdr,
        elf.Elf64.Sym => elf.Elf32.Sym,
        elf.Elf64.Rela => elf.Elf32.Rela,
        elf.Elf64.Dyn => elf.Elf32.Dyn,
        else => @compileError("no 32-bit form of " ++ @typeName(T)),
    };
}

pub fn size(comptime T: type, small: Small) usize {
    return if (small) @sizeOf(Narrow(T)) else @sizeOf(T);
}

pub fn alignment(comptime T: type, small: Small) usize {
    return if (small) @alignOf(Narrow(T)) else @alignOf(T);
}

pub fn widen(comptime T: type, x: Narrow(T)) T {
    return switch (T) {
        elf.Elf64.Ehdr => .{
            .ident = x.ident,
            .type = x.type,
            .machine = x.machine,
            .version = x.version,
            .entry = x.entry,
            .phoff = x.phoff,
            .shoff = x.shoff,
            .flags = x.flags,
            .ehsize = x.ehsize,
            .phentsize = x.phentsize,
            .phnum = x.phnum,
            .shentsize = x.shentsize,
            .shnum = x.shnum,
            .shstrndx = x.shstrndx,
        },
        elf.Elf64.Shdr => .{
            .name = x.name,
            .type = x.type,
            .flags = .{ .shf = x.flags.shf },
            .addr = x.addr,
            .offset = x.offset,
            .size = x.size,
            .link = x.link,
            .info = x.info,
            .addralign = x.addralign,
            .entsize = x.entsize,
        },
        elf.Elf64.Chdr => .{ .type = x.type, .size = x.size, .addralign = x.addralign },
        elf.Elf64.Sym => .{
            .name = x.name,
            .info = x.info,
            .other = x.other,
            .shndx = x.shndx,
            .value = x.value,
            .size = x.size,
        },
        elf.Elf64.Rela => .{
            .offset = x.offset,
            .info = .{ .type = x.info.type, .sym = x.info.sym },
            .addend = x.addend,
        },
        elf.Elf64.Dyn => .{ .tag = .{ .dt = x.tag.dt }, .val = x.val },
        else => unreachable,
    };
}

pub fn narrow(comptime T: type, x: T) error{Overflow}!Narrow(T) {
    return switch (T) {
        elf.Elf64.Shdr => .{
            .name = x.name,
            .type = x.type,
            .flags = .{ .shf = x.flags.shf },
            .addr = try word(x.addr),
            .offset = try word(x.offset),
            .size = try word(x.size),
            .link = x.link,
            .info = x.info,
            .addralign = try word(x.addralign),
            .entsize = try word(x.entsize),
        },
        elf.Elf64.Chdr => .{ .type = x.type, .size = try word(x.size), .addralign = try word(x.addralign) },
        elf.Elf64.Sym => .{
            .name = x.name,
            .value = try word(x.value),
            .size = try word(x.size),
            .info = x.info,
            .other = x.other,
            .shndx = x.shndx,
        },
        elf.Elf64.Rela => .{
            .offset = try word(x.offset),
            .info = .{
                .type = math.cast(u8, x.info.type) orelse return error.Overflow,
                .sym = math.cast(u24, x.info.sym) orelse return error.Overflow,
            },
            .addend = @bitCast(try wrap(x.addend)),
        },
        elf.Elf64.Dyn => .{ .tag = .{ .dt = x.tag.dt }, .val = try word(x.val) },
        else => unreachable,
    };
}

fn word(x: u64) error{Overflow}!u32 {
    return math.cast(u32, x) orelse error.Overflow;
}

/// Addresses are taken modulo 2^32, as the processors do; the addend of one can have either sign.
pub fn wrap(x: i64) error{Overflow}!u32 {
    if (math.cast(u32, x)) |y| return y;
    return @bitCast(math.cast(i32, x) orelse return error.Overflow);
}

/// The structure at the start of `bytes`, which must be long enough.
pub fn read(comptime T: type, bytes: []const u8, small: Small) T {
    if (small) return widen(T, @as(*align(1) const Narrow(T), @ptrCast(bytes[0..@sizeOf(Narrow(T))])).*);
    return @as(*align(1) const T, @ptrCast(bytes[0..@sizeOf(T)])).*;
}

/// All structures in `bytes`; bytes at the end that are not enough for one are left out.
/// Caller owns the memory.
pub fn readAll(comptime T: type, gpa: Allocator, bytes: []const u8, small: Small) error{OutOfMemory}![]T {
    const step = size(T, small);
    const out = try gpa.alloc(T, bytes.len / step);
    if (small) {
        for (out, 0..) |*x, i| x.* = read(T, bytes[i * step ..], true);
    } else {
        @memcpy(mem.sliceAsBytes(out), bytes[0 .. out.len * step]);
    }
    return out;
}

pub fn write(comptime T: type, writer: *Writer, x: T, small: Small) (Writer.Error || error{Overflow})!void {
    if (small) return writer.writeStruct(try narrow(T, x), .little);
    return writer.writeStruct(x, .little);
}

/// Processors whose 32-bit ABI keeps addends in the section contents (`SHT_REL`), not in the
/// relocations. Their dynamic linkers expect that of the PLT's relocations too.
pub fn hasImplicitAddends(arch: std.Target.Cpu.Arch) bool {
    return switch (arch) {
        .x86, .arm, .thumb => true,
        else => false,
    };
}

/// The size of one relocation in a file: `Elf32.Rel`, `Elf32.Rela` or `Elf64.Rela`.
pub fn relocSize(small: Small, implicit: bool) usize {
    return if (implicit) @sizeOf(elf.Elf32.Rel) else size(elf.Elf64.Rela, small);
}

/// Writes `relocs`; with `implicit` their addends have to be in the section contents already.
pub fn writeRelocs(
    writer: *Writer,
    relocs: []const elf.Elf64.Rela,
    small: Small,
    implicit: bool,
) (Writer.Error || error{Overflow})!void {
    if (!small) return writer.writeAll(mem.sliceAsBytes(relocs));
    for (relocs) |rel| {
        const x = try narrow(elf.Elf64.Rela, rel);
        if (implicit) {
            try writer.writeStruct(@as(elf.Elf32.Rel, .{ .offset = x.offset, .info = x.info }), .little);
        } else {
            try writer.writeStruct(x, .little);
        }
    }
}

test "structures of both classes" {
    const testing = std.testing;
    const sym: elf.Elf64.Sym = .{
        .name = 3,
        .info = .{ .type = .FUNC, .bind = .GLOBAL },
        .other = .{ .visibility = .HIDDEN },
        .shndx = 5,
        .value = 0x8001,
        .size = 12,
    };
    inline for (.{ true, false }) |small| {
        var buffer: [2 * @sizeOf(elf.Elf64.Sym) + 1]u8 = undefined;
        var writer: Writer = .fixed(&buffer);
        for (0..2) |_| try write(elf.Elf64.Sym, &writer, sym, small);
        try testing.expectEqual(2 * size(elf.Elf64.Sym, small), writer.end);
        const all = try readAll(elf.Elf64.Sym, testing.allocator, writer.buffered(), small);
        defer testing.allocator.free(all);
        try testing.expectEqual(2, all.len);
        for (all) |x| try testing.expectEqual(sym, x);
    }
    var too_big = sym;
    too_big.value = 0x1_0000_0000;
    try testing.expectError(error.Overflow, narrow(elf.Elf64.Sym, too_big));
}

test "relocations of 32-bit files" {
    const testing = std.testing;
    const relocs = [_]elf.Elf64.Rela{
        .{ .offset = 0x1000, .info = .{ .type = 8, .sym = 0 }, .addend = 0xc000_0000 },
        .{ .offset = 0x1004, .info = .{ .type = 1, .sym = 0x1_0000 }, .addend = -4 },
    };
    var buffer: [64]u8 = undefined;
    var writer: Writer = .fixed(&buffer);
    try writeRelocs(&writer, &relocs, true, false);
    try testing.expectEqual(2 * relocSize(true, false), writer.end);
    const all = try readAll(elf.Elf64.Rela, testing.allocator, writer.buffered(), true);
    defer testing.allocator.free(all);
    try testing.expectEqual(@as(i32, @bitCast(@as(u32, 0xc000_0000))), all[0].addend);
    try testing.expectEqual(relocs[1], all[1]);

    writer = .fixed(&buffer);
    try writeRelocs(&writer, &relocs, true, true);
    try testing.expectEqualSlices(u8, &.{ 0, 0x10, 0, 0, 8, 0, 0, 0, 4, 0x10, 0, 0, 1, 0, 0, 1 }, writer.buffered());

    var wide = relocs[1];
    wide.info.type = 0x100;
    try testing.expectError(error.Overflow, writeRelocs(&writer, &.{wide}, true, false));
    try testing.expectError(error.Overflow, wrap(0x1_0000_0000));
}

const elf = std.elf;
const math = std.math;
const mem = std.mem;
const std = @import("std");
const Allocator = mem.Allocator;
const Writer = std.Io.Writer;
