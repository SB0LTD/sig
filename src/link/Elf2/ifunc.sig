//! Functions that are chosen when the program starts (`STT_GNU_IFUNC`): the symbol belongs to a
//! resolver that returns the address of the function. `Elf2` makes a stub for each of them, which is
//! the function for everything in the program, and a word with the address that the stub jumps to. A
//! relocation of the kind `IRELATIVE` has the resolver's result written there at the start.

/// Of all stubs, each with this alignment.
pub const size = 32;

/// False if the processor's ABI has no such functions, or its stub is not known here.
pub fn supports(target: *const std.Target) bool {
    return switch (target.cpu.arch) {
        .x86_64, .x86, .s390x, .sparc64, .powerpc, .powerpcle, .powerpc64le => true,
        // The stub is for functions whose address is that of their code.
        .powerpc64 => if (target.cCallingConvention()) |c| c == .powerpc64_elf_v2 else false,
        .aarch64, .aarch64be, .riscv64, .riscv64be, .loongarch64 => target.ptrBitWidth() == 64,
        .riscv32, .riscv32be => true,
        // Those without ARM code cannot run the stub.
        .arm, .thumb => !target.cpu.has(.arm, .mclass),
        else => false,
    };
}

/// How far the function's address is from the start of the stub. On ARM the lowest bit says that the
/// code there is Thumb.
pub fn entryOffset(arch: std.Target.Cpu.Arch) u8 {
    return switch (arch) {
        // To the ARM code.
        .arm => 4,
        .thumb => 1,
        else => 0,
    };
}

/// The stub at the address `stub`, which jumps to where the word at `slot` says. `pic`: the program
/// can be anywhere. No register is changed that a caller could have put something into.
pub fn write(
    arch: std.Target.Cpu.Arch,
    code: *[size]u8,
    stub: u64,
    slot: u64,
    pic: bool,
) error{TooFar}!void {
    @memset(code, 0);
    switch (arch) {
        .x86_64 => {
            code[0..6].* = .{ 0xf3, 0x0f, 0x1e, 0xfa, 0xff, 0x25 }; // endbr64; jmp *slot(%rip)
            std.mem.writeInt(i32, code[6..10], try distance(slot, stub +% 10), .little);
        },
        .x86 => {
            code[0..4].* = .{ 0xf3, 0x0f, 0x1e, 0xfb }; // endbr32
            if (pic) {
                // The address of the function takes the place of the call's return address.
                code[4..15].* = .{
                    0xe8, 0, 0, 0, 0, // call the next instruction
                    0x50, // push %eax
                    0x8b, 0x44, 0x24, 0x04, // mov 4(%esp), %eax
                    0x8b, // mov slot(%eax), %eax
                };
                code[15] = 0x80;
                std.mem.writeInt(u32, code[16..20], @truncate(slot -% (stub +% 9)), .little);
                code[20..26].* = .{
                    0x89, 0x44, 0x24, 0x04, // mov %eax, 4(%esp)
                    0x58, // pop %eax
                    0xc3, // ret
                };
            } else {
                code[4..6].* = .{ 0xff, 0x25 }; // jmp *slot
                std.mem.writeInt(u32, code[6..10], @truncate(slot), .little);
            }
        },
        .aarch64, .aarch64be => code[0..24].* = aarch64.pltMarkedEntry(stub, slot) catch return error.TooFar,
        .arm, .thumb => {
            std.mem.writeInt(u16, code[0..2], 0x4778, .little); // bx pc: to the next word, as ARM code
            std.mem.writeInt(u16, code[2..4], 0x46c0, .little); // nop
            put(code[4..], &.{
                0xe59f_c008, // ldr ip, [pc, #8]
                0xe08f_c00c, // add ip, pc, ip
                0xe59c_c000, // ldr ip, [ip]
                0xe12f_ff1c, // bx ip
                @truncate(slot -% (stub +% 16)),
            }, .little);
        },
        .s390x => {
            code[0..14].* = .{
                0xc0, 0x10, 0x00, 0x00, 0x00, 0x00, // larl %r1, slot
                0xe3, 0x10, 0x10, 0x00, 0x00, 0x04, // lg %r1, 0(%r1)
                0x07, 0xf1, // br %r1
            };
            const halves = std.math.cast(i32, @as(i64, @bitCast(slot -% stub)) >> 1) orelse return error.TooFar;
            std.mem.writeInt(i32, code[2..6], halves, .big);
        },
        .riscv64, .riscv64be, .riscv32, .riscv32be => {
            const small = arch == .riscv32 or arch == .riscv32be;
            const away: i64 = @bitCast(slot -% stub);
            put(code, &(riscv.pltEntry(if (small) @as(i32, @truncate(away)) else away, small) catch return error.TooFar), .little);
        },
        .loongarch64 => {
            _ = try distance(slot, stub);
            put(code, &loongarch.pltEntry(slot, stub, false), .little);
        },
        .powerpc64, .powerpc64le => {
            const away: u32 = @bitCast(try distance(slot, stub +% 8));
            put(code, &.{
                0x7c08_02a6, // mflr r0
                0x429f_0005, // bcl 20,31,.+4
                0x7d88_02a6, // mflr r12
                0x7c08_03a6, // mtlr r0
                0x3d8c_0000 | high(away), // addis r12,r12,slot@ha
                0xe98c_0000 | (away & 0xffff), // ld r12,slot@l(r12)
                0x7d89_03a6, // mtctr r12
                0x4e80_0420, // bctr
            }, if (arch == .powerpc64) .big else .little);
        },
        .powerpc, .powerpcle => {
            const away: u32 = @truncate(slot -% (stub +% 8));
            put(code, &.{
                0x7c08_02a6, // mflr r0
                0x429f_0005, // bcl 20,31,.+4
                0x7d68_02a6, // mflr r11
                0x7c08_03a6, // mtlr r0
                0x3d6b_0000 | high(away), // addis r11,r11,slot@ha
                0x816b_0000 | (away & 0xffff), // lwz r11,slot@l(r11)
                0x7d69_03a6, // mtctr r11
                0x4e80_0420, // bctr
            }, if (arch == .powerpc) .big else .little);
        },
        .sparc64 => {
            // The words are behind the code.
            const away = std.math.cast(u32, slot -% stub) orelse return error.TooFar;
            put(code, &.{
                0x8341_4000, // rd %pc, %g1
                0x0b00_0000 | (away >> 10), // sethi %hi(slot - stub), %g5
                0x8a11_6000 | (away & 0x3ff), // or %g5, %lo(slot - stub), %g5
                0xc258_4005, // ldx [%g1 + %g5], %g1
                0x81c0_4000, // jmp %g1
                0x0100_0000, // nop
            }, .big);
        },
        else => unreachable, // see `supports`
    }
}

/// The upper half, for a lower one with a sign.
fn high(away: u32) u32 {
    return (away +% 0x8000) >> 16;
}

fn distance(to: u64, from: u64) error{TooFar}!i32 {
    // The upper halves of some instructions are rounded.
    const away: i64 = @bitCast(to -% from);
    if (away >= 0x7fff_0000 or away <= -0x7fff_0000) return error.TooFar;
    return @intCast(away);
}

fn put(code: []u8, words: []const u32, endian: std.lang.Endian) void {
    for (words, 0..) |word, i| std.mem.writeInt(u32, code[4 * i ..][0..4], word, endian);
}

test write {
    var code: [size]u8 = undefined;
    try write(.x86_64, &code, 0x1000, 0x3000, true);
    try std.testing.expectEqualSlices(u8, &.{ 0xf3, 0x0f, 0x1e, 0xfa, 0xff, 0x25, 0xf6, 0x1f, 0, 0 }, code[0..10]);
    try write(.x86, &code, 0x1000, 0x3000, true);
    try std.testing.expectEqual(0x3000 - 0x1009, std.mem.readInt(u32, code[16..20], .little));
    try std.testing.expectEqual(0xc3, code[25]);
    try write(.x86, &code, 0x1000, 0x3000, false);
    try std.testing.expectEqualSlices(u8, &.{ 0xff, 0x25, 0, 0x30, 0, 0 }, code[4..10]);
    try write(.arm, &code, 0x1000, 0x3000, true);
    try std.testing.expectEqual(0x3000 - 0x1010, std.mem.readInt(u32, code[20..24], .little));
    try write(.powerpc64le, &code, 0x1000, 0x1_a008, true);
    try std.testing.expectEqual(0x3d8c_0002, std.mem.readInt(u32, code[16..20], .little));
    try std.testing.expectEqual(0xe98c_9000, std.mem.readInt(u32, code[20..24], .little));
    try write(.sparc64, &code, 0x1000, 0x3408, true);
    try std.testing.expectEqual(0x0b00_0009, std.mem.readInt(u32, code[4..8], .big));
    try std.testing.expectEqual(0x8a11_6008, std.mem.readInt(u32, code[8..12], .big));
    try std.testing.expectError(error.TooFar, write(.x86_64, &code, 0x1000, 0x1_0000_0000, true));
}

const std = @import("std");
const aarch64 = @import("aarch64.sig");
const riscv = @import("riscv.sig");
const loongarch = @import("../loongarch.sig");
