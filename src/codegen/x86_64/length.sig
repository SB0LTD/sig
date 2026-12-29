//! Where one instruction ends and the next one starts, for any 64-bit code: the tables of the
//! operand forms of the opcode maps, without the instructions themselves.

const std = @import("std");

/// The length of the first instruction in `code`, or null if it is cut off or not valid in 64-bit
/// mode.
pub fn instructionLength(code: []const u8) ?usize {
    var pos: usize = 0;
    var operand_16 = false;
    var address_32 = false;
    var rex_w = false;

    while (pos < code.len) : (pos += 1) {
        switch (code[pos]) {
            0x66 => operand_16 = true,
            0x67 => address_32 = true,
            0xf0, 0xf2, 0xf3, 0x2e, 0x36, 0x3e, 0x26, 0x64, 0x65 => {},
            else => break,
        }
    }
    if (pos >= code.len) return null;
    if (code[pos] & 0xf0 == 0x40) {
        rex_w = code[pos] & 8 != 0;
        pos += 1;
        if (pos >= code.len) return null;
    }

    const Map = enum { one, two, three_38, three_3a, other };
    var map: Map = .one;
    var vex = false;
    switch (code[pos]) {
        0xc5 => {
            vex = true;
            map = .two;
            pos += 2;
        },
        0xc4, 0x62 => |first| {
            if (pos + 1 >= code.len) return null;
            vex = true;
            const selector = code[pos + 1] & @as(u8, if (first == 0xc4) 0x1f else 0x07);
            map = switch (selector) {
                1 => .two,
                2 => .three_38,
                3 => .three_3a,
                5, 6 => .other,
                else => return null,
            };
            pos += if (first == 0xc4) 3 else 4;
        },
        0x0f => {
            pos += 1;
            if (pos >= code.len) return null;
            map = switch (code[pos]) {
                0x38 => .three_38,
                0x3a => .three_3a,
                else => .two,
            };
            if (map != .two) pos += 1;
        },
        else => {},
    }
    if (pos >= code.len) return null;
    const opcode = code[pos];
    pos += 1;

    const imm_z: usize = if (operand_16 and !rex_w) 2 else 4;
    const form: struct { modrm: bool, imm: usize } = switch (map) {
        .one => switch (opcode) {
            0x00...0x3f => switch (opcode & 7) {
                0...3 => .{ .modrm = true, .imm = 0 },
                4 => .{ .modrm = false, .imm = 1 },
                5 => .{ .modrm = false, .imm = imm_z },
                else => return null,
            },
            0x50...0x5f, 0x6c...0x6f, 0x90...0x99, 0x9b...0x9f, 0xa4...0xa7, 0xaa...0xaf => .{ .modrm = false, .imm = 0 },
            0x63, 0x84...0x8f, 0xd0...0xd3, 0xd8...0xdf, 0xf6, 0xf7, 0xfe, 0xff => .{ .modrm = true, .imm = 0 },
            0x68, 0xa9 => .{ .modrm = false, .imm = imm_z },
            0x69, 0x81, 0xc7 => .{ .modrm = true, .imm = imm_z },
            0x6a, 0x70...0x7f, 0xa8, 0xb0...0xb7, 0xcd, 0xe0...0xe7, 0xeb => .{ .modrm = false, .imm = 1 },
            0x6b, 0x80, 0x83, 0xc0, 0xc1, 0xc6 => .{ .modrm = true, .imm = 1 },
            0xa0...0xa3 => .{ .modrm = false, .imm = if (address_32) 4 else 8 },
            0xb8...0xbf => .{ .modrm = false, .imm = if (rex_w) 8 else imm_z },
            0xc2, 0xca => .{ .modrm = false, .imm = 2 },
            0xc3, 0xc9, 0xcb, 0xcc, 0xcf, 0xd7, 0xec...0xef, 0xf1, 0xf4, 0xf5, 0xf8...0xfd => .{ .modrm = false, .imm = 0 },
            0xc8 => .{ .modrm = false, .imm = 3 },
            // The displacement of a near branch has 32 bits with any operand size.
            0xe8, 0xe9 => .{ .modrm = false, .imm = 4 },
            else => return null,
        },
        .two => switch (opcode) {
            0x05...0x09, 0x0b, 0x0e, 0x30...0x37, 0xa0...0xa2, 0xa8...0xaa, 0xc8...0xcf => if (vex)
                .{ .modrm = true, .imm = 0 }
            else
                .{ .modrm = false, .imm = 0 },
            0x77 => .{ .modrm = false, .imm = 0 },
            0x80...0x8f => .{ .modrm = false, .imm = 4 },
            0x0f, 0x70...0x73, 0xa4, 0xac, 0xba, 0xc2, 0xc4...0xc6 => .{ .modrm = true, .imm = 1 },
            0x04, 0x0a, 0x0c, 0x24...0x27, 0x39, 0x3b...0x3f => return null,
            else => .{ .modrm = true, .imm = 0 },
        },
        .three_38, .other => .{ .modrm = true, .imm = 0 },
        .three_3a => .{ .modrm = true, .imm = 1 },
    };

    var imm = form.imm;
    if (form.modrm) {
        if (pos >= code.len) return null;
        const byte = code[pos];
        pos += 1;
        const mod = byte >> 6;
        const rm = byte & 7;
        if (map == .one and (byte >> 3) & 7 < 2) switch (opcode) {
            0xf6 => imm = 1,
            0xf7 => imm = imm_z,
            else => {},
        };
        if (mod != 3) {
            var base = rm;
            if (rm == 4) {
                if (pos >= code.len) return null;
                base = code[pos] & 7;
                pos += 1;
            }
            pos += switch (mod) {
                0 => if (base == 5) 4 else 0,
                1 => 1,
                else => 4,
            };
        }
    }
    pos += imm;
    return if (pos <= code.len and pos <= 15) pos else null;
}

test instructionLength {
    const cases = [_][]const u8{
        &.{0xc3}, // ret
        &.{ 0x48, 0x89, 0xe5 }, // mov rbp, rsp
        &.{ 0x48, 0x8b, 0x05, 1, 0, 0, 0 }, // mov rax, [rip + 1]
        &.{ 0x8b, 0x04, 0x25, 1, 0, 0, 0 }, // mov eax, [0x1]
        &.{ 0x8b, 0x44, 0x24, 0x08 }, // mov eax, [rsp + 8]
        &.{ 0x48, 0xb8, 1, 2, 3, 4, 5, 6, 7, 8 }, // mov rax, imm64
        &.{ 0x66, 0xc7, 0x00, 1, 0 }, // mov word [rax], 1
        &.{ 0xf7, 0xc1, 1, 0, 0, 0 }, // test ecx, 1
        &.{ 0xf7, 0xd9 }, // neg ecx
        &.{ 0xe8, 0, 0, 0, 0 }, // call
        &.{ 0x0f, 0x84, 0, 0, 0, 0 }, // je
        &.{ 0x66, 0x0f, 0x1f, 0x84, 0, 0, 0, 0, 0 }, // nop word [rax + rax]
        &.{ 0xf3, 0x0f, 0x10, 0x45, 0xfc }, // movss xmm0, [rbp - 4]
        &.{ 0xc5, 0xf8, 0x28, 0xc1 }, // vmovaps xmm0, xmm1
        &.{ 0xc4, 0xe3, 0x79, 0x0b, 0xc0, 0x09 }, // vroundsd
        &.{ 0x62, 0xf1, 0x7c, 0x48, 0x28, 0xc1 }, // vmovaps zmm0, zmm1
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.len, instructionLength(case).?);
        try std.testing.expectEqual(null, instructionLength(case[0 .. case.len - 1]));
    }
}
