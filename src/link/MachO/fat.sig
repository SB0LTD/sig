//! Universal files: the same library, archive or object for several processors.

const std = @import("std");
const Io = std.Io;
const macho = std.macho;
const mem = std.mem;

/// Where the part for one processor is.
pub const Arch = struct {
    offset: u64,
    size: u64,
};

/// The capabilities of a subtype, such as the version of the ABI for arm64e, do not say which processor.
const subtype_mask: u32 = 0x00ff_ffff;
const subtype_arm64_v8 = 1;
const subtype_arm64e = 2;
const subtype_x86_64_h = 8;

/// Whether the file starts like a universal file. Java classes do too, which are never an input.
pub fn isFat(magic: *const [4]u8) bool {
    return switch (mem.readInt(u32, magic, .big)) {
        macho.FAT_MAGIC, macho.FAT_MAGIC_64 => true,
        else => false,
    };
}

/// How well the part for this processor fits; null if it does not.
fn rank(cpu_arch: std.Target.Cpu.Arch, cputype: u32, cpusubtype: u32) ?u2 {
    const subtype = cpusubtype & subtype_mask;
    switch (cpu_arch) {
        .aarch64 => {
            if (cputype != macho.CPU_TYPE_ARM64) return null;
            return switch (subtype) {
                macho.CPU_SUBTYPE_ARM_ALL => 0,
                subtype_arm64_v8 => 1,
                // Many of the libraries of the system only have this one, with the same symbols.
                subtype_arm64e => 2,
                else => null,
            };
        },
        .x86_64 => {
            if (cputype != macho.CPU_TYPE_X86_64) return null;
            return switch (subtype) {
                macho.CPU_SUBTYPE_X86_64_ALL => 0,
                subtype_x86_64_h => 2,
                else => null,
            };
        },
        else => return null,
    }
}

pub const Error = error{ NotFat, MissingArch, EndOfStream };

/// Finds the best part in the header of a file with `file_size` bytes.
pub fn find(cpu_arch: std.Target.Cpu.Arch, header: []const u8, file_size: u64) Error!Arch {
    if (header.len < 8 or !isFat(header[0..4])) return error.NotFat;
    const is_64 = mem.readInt(u32, header[0..4], .big) == macho.FAT_MAGIC_64;
    const count = mem.readInt(u32, header[4..8], .big);
    const entry_size: usize = if (is_64) 32 else 20;

    var best: ?Arch = null;
    var best_rank: u2 = undefined;
    for (0..count) |i| {
        const start = 8 + i * entry_size;
        // The header has been read up to a limit that no real file reaches.
        if (header.len < start + entry_size) {
            if (best != null) break;
            return error.EndOfStream;
        }
        const entry = header[start..][0..entry_size];
        const this_rank = rank(cpu_arch, mem.readInt(u32, entry[0..4], .big), mem.readInt(u32, entry[4..8], .big)) orelse continue;
        if (best != null and best_rank <= this_rank) continue;
        const arch: Arch = if (is_64) .{
            .offset = mem.readInt(u64, entry[8..16], .big),
            .size = mem.readInt(u64, entry[16..24], .big),
        } else .{
            .offset = mem.readInt(u32, entry[8..12], .big),
            .size = mem.readInt(u32, entry[12..16], .big),
        };
        if (arch.offset > file_size or file_size - arch.offset < arch.size) return error.EndOfStream;
        best = arch;
        best_rank = this_rank;
    }
    return best orelse error.MissingArch;
}

/// `NotFat` for all other files.
pub fn read(io: Io, file: Io.File, cpu_arch: std.Target.Cpu.Arch) !Arch {
    var buffer: [8 + 32 * 64]u8 = undefined;
    const len = try file.readPositionalAll(io, &buffer, 0);
    if (len < 8 or !isFat(buffer[0..4])) return error.NotFat;
    return find(cpu_arch, buffer[0..len], (try file.stat(io)).size);
}

test find {
    const expectEqual = std.testing.expectEqual;
    const expectError = std.testing.expectError;

    var header: [8 + 4 * 20]u8 = undefined;
    const put = struct {
        fn put(out: []u8, values: []const u32) void {
            for (values, 0..) |value, i| mem.writeInt(u32, out[i * 4 ..][0..4], value, .big);
        }
    }.put;
    const x86_64: u32 = @intCast(macho.CPU_TYPE_X86_64);
    const arm64: u32 = @intCast(macho.CPU_TYPE_ARM64);
    put(&header, &.{
        macho.FAT_MAGIC, 4,
        x86_64,          0x8000_0008,
        0x1000,          0x10,
        12,              x86_64,
        3,               0x2000,
        0x20,            12,
        arm64,           0x8000_0002,
        0x4000,          0x30,
        14,              7,
        3,               0x8000,
        0x40,            12,
    });
    // The part for all processors is better than an earlier one for some.
    try expectEqual(@as(Arch, .{ .offset = 0x2000, .size = 0x20 }), try find(.x86_64, &header, 0x9000));
    try expectEqual(@as(Arch, .{ .offset = 0x4000, .size = 0x30 }), try find(.aarch64, &header, 0x9000));
    try expectError(error.EndOfStream, find(.aarch64, &header, 0x4020));
    try expectError(error.EndOfStream, find(.aarch64, header[0..40], 0x9000));
    put(&header, &.{ macho.FAT_MAGIC, 1 });
    try expectError(error.MissingArch, find(.aarch64, &header, 0x9000));

    put(&header, &.{ macho.FAT_MAGIC_64, 1, arm64, 0, 2, 0x4000, 1, 0x10, 14, 0 });
    try expectEqual(@as(Arch, .{ .offset = 0x2_0000_4000, .size = 0x1_0000_0010 }), try find(.aarch64, &header, 0x4_0000_0000));
    try expectError(error.NotFat, find(.aarch64, "\xcf\xfa\xed\xfe\x00\x00\x00\x00", 100));
}
