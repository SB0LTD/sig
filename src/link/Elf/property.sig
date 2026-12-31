//! `.note.gnu.property`: what all code of a program promises, so that the processor may check it:
//! where jumps lead (IBT, BTI), and return addresses (shadow stacks, signatures). The output has a
//! promise only if every input made it.

/// The promises that every place an indirect jump may lead to is marked.
fn branchTargets(arch: std.Target.Cpu.Arch) u32 {
    return switch (arch) {
        .riscv32, .riscv64 => 0b101, // landing pads without and with labels
        else => 0b1, // IBT, BTI
    };
}

/// The number of the property that all inputs need, or null for processors without one.
fn typeOf(arch: std.Target.Cpu.Arch) ?u32 {
    return switch (arch) {
        .x86, .x86_64 => 0xc000_0002, // GNU_PROPERTY_X86_FEATURE_1_AND
        .aarch64, .aarch64be, .riscv32, .riscv64 => 0xc000_0000, // FEATURE_1_AND
        else => null,
    };
}

const Layout = struct {
    endian: std.lang.Endian,
    /// The size of an address, which properties are aligned to.
    word: u8,

    fn of(target: *const std.Target) Layout {
        return .{
            .endian = target.cpu.arch.endian(),
            // The class of the file counts: x32 has 32-bit files too.
            .word = if (target.ptrBitWidth() == 64) 8 else 4,
        };
    }
};

/// The promises of an input, from its section `.note.gnu.property`.
pub fn read(target: *const std.Target, bytes: []const u8) error{InvalidProperty}!u32 {
    const wanted = typeOf(target.cpu.arch) orelse return 0;
    const layout: Layout = .of(target);
    var result: ?u32 = null;
    var rest = bytes;
    while (rest.len >= 16) {
        const name_size = mem.readInt(u32, rest[0..4], layout.endian);
        const size = mem.readInt(u32, rest[4..8], layout.endian);
        const kind = mem.readInt(u32, rest[8..12], layout.endian);
        if (name_size != 4 or !mem.eql(u8, rest[12..16], "GNU\x00") or kind != 5 or size > rest.len - 16)
            return error.InvalidProperty;
        var properties = rest[16..][0..size];
        while (properties.len >= 8) {
            const property = mem.readInt(u32, properties[0..4], layout.endian);
            const data_size = mem.readInt(u32, properties[4..8], layout.endian);
            if (data_size > properties.len - 8) return error.InvalidProperty;
            if (property == wanted) {
                if (data_size < 4) return error.InvalidProperty;
                result = (result orelse 0) | mem.readInt(u32, properties[8..12], layout.endian);
            }
            properties = properties[@min(properties.len, 8 + mem.alignForward(usize, data_size, layout.word))..];
        }
        rest = rest[@min(rest.len, 16 + mem.alignForward(usize, size, layout.word))..];
    }
    return result orelse 0;
}

pub const name = ".note.gnu.property";
pub const max_size = 32;

pub fn alignment(target: *const std.Target) u8 {
    return Layout.of(target).word;
}

pub fn sizeOf(target: *const std.Target) u8 {
    return if (alignment(target) == 8) 32 else 28;
}

/// The section of the output. The result is in `buffer`.
pub fn write(target: *const std.Target, promises: u32, buffer: *[max_size]u8) []const u8 {
    const layout: Layout = .of(target);
    const size: usize = 16 + mem.alignForward(usize, 12, layout.word);
    buffer.* = @splat(0);
    for ([_]u32{ 4, @intCast(size - 16), 5 }, 0..) |word, i| mem.writeInt(u32, buffer[4 * i ..][0..4], word, layout.endian);
    @memcpy(buffer[12..16], "GNU\x00");
    for ([_]u32{ typeOf(target.cpu.arch).?, 4, promises }, 0..) |word, i| mem.writeInt(u32, buffer[16 + 4 * i ..][0..4], word, layout.endian);
    return buffer[0..size];
}

/// What stays true with the code that the linker itself adds. `plt`: whether there are procedure
/// linkage tables. `unmarked`: indirect jumps lead to other places without a mark.
pub fn withLinkerCode(target: *const std.Target, promises: u32, plt: bool, unmarked: bool) u32 {
    const breaks = unmarked or switch (target.cpu.arch) {
        // The first entry begins with a mark. The others are only called directly, or `unmarked`.
        .aarch64, .aarch64be => false,
        .x86_64 => false,
        else => plt,
    };
    return if (breaks) promises & ~branchTargets(target.cpu.arch) else promises;
}

test read {
    const x86_64 = testTarget(.x86_64);
    const note = [_]u8{
        4, 0, 0, 0, 0x20, 0, 0, 0, 5, 0, 0, 0, 'G', 'N', 'U', 0,
        2, 0, 0, 0xc0, 4, 0, 0, 0, 3, 0, 0, 0, 0, 0, 0, 0, // both
        2, 0x80, 0, 0xc0, 4, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, // what the processor needs to have
    };
    try std.testing.expectEqual(3, try read(&x86_64, &note));
    try std.testing.expectEqual(0, try read(&x86_64, &.{}));
    try std.testing.expectError(error.InvalidProperty, read(&x86_64, note[0..40]));
    const arm64 = testTarget(.aarch64);
    try std.testing.expectEqual(0, try read(&arm64, &note));
}

test write {
    var buffer: [max_size]u8 = undefined;
    for ([_]std.Target.Cpu.Arch{ .x86_64, .x86, .aarch64, .aarch64be }, [_]usize{ 32, 28, 32, 32 }) |arch, size| {
        const target = testTarget(arch);
        const note = write(&target, 2, &buffer);
        try std.testing.expectEqual(size, note.len);
        try std.testing.expectEqual(2, try read(&target, note));
    }
}

test withLinkerCode {
    const x86 = testTarget(.x86);
    try std.testing.expectEqual(2, withLinkerCode(&x86, 3, true, false));
    const x86_64 = testTarget(.x86_64);
    try std.testing.expectEqual(3, withLinkerCode(&x86_64, 3, true, false));
    try std.testing.expectEqual(2, withLinkerCode(&x86_64, 3, true, true));
}

fn testTarget(arch: std.Target.Cpu.Arch) std.Target {
    return .{
        .cpu = .{ .arch = arch, .model = &std.Target.x86.cpu.generic, .features = .empty },
        .os = .{ .tag = .linux, .version_range = .{ .none = {} } },
        .abi = .none,
        .ofmt = .elf,
    };
}

const std = @import("std");
const mem = std.mem;
