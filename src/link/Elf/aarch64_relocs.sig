//! ARM64 relocations that only hand-written assembly, the large and tiny code models, `-ffixed`
//! offsets of C compilers and unusual data use. The common ones are in `Atom.sig`.

pub const Scan = enum { unknown, none, absolute, pc_relative, got, plt, local_exec, local_dynamic };

/// What the relocation needs from the synthetic sections.
pub fn scan(r_type: elf.R_AARCH64) Scan {
    return switch (r_type) {
        .ABS16,
        .ABS32,
        .MOVW_UABS_G0,
        .MOVW_UABS_G0_NC,
        .MOVW_UABS_G1,
        .MOVW_UABS_G1_NC,
        .MOVW_UABS_G2,
        .MOVW_UABS_G2_NC,
        .MOVW_UABS_G3,
        .MOVW_SABS_G0,
        .MOVW_SABS_G1,
        .MOVW_SABS_G2,
        => .absolute,

        .PREL16,
        .LD_PREL_LO19,
        .MOVW_PREL_G0,
        .MOVW_PREL_G0_NC,
        .MOVW_PREL_G1,
        .MOVW_PREL_G1_NC,
        .MOVW_PREL_G2,
        .MOVW_PREL_G2_NC,
        .MOVW_PREL_G3,
        => .pc_relative,

        // `ADR_PREL_PG_HI21` without the range check.
        .ADR_PREL_PG_HI21_NC => .pc_relative,

        .TSTBR14, .PLT32 => .plt,
        .GOT_LD_PREL19, .GOTPCREL32 => .got,

        .TLSLE_MOVW_TPREL_G2,
        .TLSLE_MOVW_TPREL_G1,
        .TLSLE_MOVW_TPREL_G1_NC,
        .TLSLE_MOVW_TPREL_G0,
        .TLSLE_MOVW_TPREL_G0_NC,
        .TLSLE_ADD_TPREL_LO12,
        .TLSLE_LDST8_TPREL_LO12,
        .TLSLE_LDST8_TPREL_LO12_NC,
        .TLSLE_LDST16_TPREL_LO12,
        .TLSLE_LDST16_TPREL_LO12_NC,
        .TLSLE_LDST32_TPREL_LO12,
        .TLSLE_LDST32_TPREL_LO12_NC,
        .TLSLE_LDST64_TPREL_LO12,
        .TLSLE_LDST64_TPREL_LO12_NC,
        .TLSLE_LDST128_TPREL_LO12,
        .TLSLE_LDST128_TPREL_LO12_NC,
        => .local_exec,

        .TLSLD_ADR_PREL21, .TLSLD_ADR_PAGE21, .TLSLD_ADD_LO12_NC => .local_dynamic,

        // Offsets in the block of the module, which the code already has.
        .TLSLD_MOVW_DTPREL_G2,
        .TLSLD_MOVW_DTPREL_G1,
        .TLSLD_MOVW_DTPREL_G1_NC,
        .TLSLD_MOVW_DTPREL_G0,
        .TLSLD_MOVW_DTPREL_G0_NC,
        .TLSLD_ADD_DTPREL_HI12,
        .TLSLD_ADD_DTPREL_LO12,
        .TLSLD_ADD_DTPREL_LO12_NC,
        .TLSLD_LDST8_DTPREL_LO12,
        .TLSLD_LDST8_DTPREL_LO12_NC,
        .TLSLD_LDST16_DTPREL_LO12,
        .TLSLD_LDST16_DTPREL_LO12_NC,
        .TLSLD_LDST32_DTPREL_LO12,
        .TLSLD_LDST32_DTPREL_LO12_NC,
        .TLSLD_LDST64_DTPREL_LO12,
        .TLSLD_LDST64_DTPREL_LO12_NC,
        .TLSLD_LDST128_DTPREL_LO12,
        .TLSLD_LDST128_DTPREL_LO12_NC,
        => .none,

        else => .unknown,
    };
}

pub const Values = struct {
    /// S + A
    absolute: i64,
    /// S + A - P
    relative: i64,
    /// G + GOT + A
    got_entry: i64,
    /// GOT
    got: i64,
    P: i64,
    /// S + A - TP
    tp_relative: i64,
    /// S + A - DTP
    dtp_relative: i64,
    /// The GOT entries for the block of this module, if there are any.
    module: i64 = 0,
};

/// Applies a relocation for which `scan` does not return `unknown`, or `LD64_GOTPAGE_LO15`.
/// `code` starts at the place of the relocation.
pub fn apply(r_type: elf.R_AARCH64, v: Values, code: []u8) error{ Overflow, UnexpectedRemainder }!void {
    switch (r_type) {
        .ABS16 => mem.writeInt(u16, code[0..2], try either(u16, v.absolute), .little),
        .ABS32 => mem.writeInt(u32, code[0..4], try either(u32, v.absolute), .little),
        .PREL16 => mem.writeInt(u16, code[0..2], try either(u16, v.relative), .little),
        .PLT32 => mem.writeInt(i32, code[0..4], try cast(i32, v.relative), .little),
        .GOTPCREL32 => mem.writeInt(i32, code[0..4], try cast(i32, v.got_entry - v.P), .little),

        .TSTBR14 => setBits(code, 5, u14, @bitCast(try cast(i14, try scaled(v.relative, 4)))),
        .LD_PREL_LO19 => setBits(code, 5, u19, @bitCast(try cast(i19, try scaled(v.relative, 4)))),
        .GOT_LD_PREL19 => setBits(code, 5, u19, @bitCast(try cast(i19, try scaled(v.got_entry - v.P, 4)))),

        .ADR_PREL_PG_HI21_NC => {
            const pages: u21 = @truncate(@as(u64, @bitCast((v.absolute >> 12) - (v.P >> 12))));
            setBits(code, 5, u19, @truncate(pages >> 2));
            setBits(code, 29, u2, @truncate(pages));
        },
        .LD64_GOTPAGE_LO15 => {
            const offset = v.got_entry - (v.got & ~@as(i64, 0xfff));
            setBits(code, 10, u12, try cast(u12, try scaled(offset, 8)));
        },

        .MOVW_UABS_G0 => try moveUnsigned(code, v.absolute, 0),
        .MOVW_UABS_G1 => try moveUnsigned(code, v.absolute, 1),
        .MOVW_UABS_G2 => try moveUnsigned(code, v.absolute, 2),
        .MOVW_UABS_G0_NC => moveBits(code, v.absolute, 0),
        .MOVW_UABS_G1_NC => moveBits(code, v.absolute, 1),
        .MOVW_UABS_G2_NC => moveBits(code, v.absolute, 2),
        .MOVW_UABS_G3 => moveBits(code, v.absolute, 3),
        .MOVW_SABS_G0 => try moveSigned(code, v.absolute, 0),
        .MOVW_SABS_G1 => try moveSigned(code, v.absolute, 1),
        .MOVW_SABS_G2 => try moveSigned(code, v.absolute, 2),

        .MOVW_PREL_G0 => try moveSigned(code, v.relative, 0),
        .MOVW_PREL_G1 => try moveSigned(code, v.relative, 1),
        .MOVW_PREL_G2 => try moveSigned(code, v.relative, 2),
        .MOVW_PREL_G3 => try moveSigned(code, v.relative, 3),
        .MOVW_PREL_G0_NC => moveBits(code, v.relative, 0),
        .MOVW_PREL_G1_NC => moveBits(code, v.relative, 1),
        .MOVW_PREL_G2_NC => moveBits(code, v.relative, 2),

        .TLSLE_MOVW_TPREL_G0 => try moveSigned(code, v.tp_relative, 0),
        .TLSLE_MOVW_TPREL_G1 => try moveSigned(code, v.tp_relative, 1),
        .TLSLE_MOVW_TPREL_G2 => try moveSigned(code, v.tp_relative, 2),
        .TLSLE_MOVW_TPREL_G0_NC => moveBits(code, v.tp_relative, 0),
        .TLSLE_MOVW_TPREL_G1_NC => moveBits(code, v.tp_relative, 1),

        .TLSLE_ADD_TPREL_LO12, .TLSLE_LDST8_TPREL_LO12 => try low12(code, v.tp_relative, 1, true),
        .TLSLE_LDST8_TPREL_LO12_NC => try low12(code, v.tp_relative, 1, false),
        .TLSLE_LDST16_TPREL_LO12 => try low12(code, v.tp_relative, 2, true),
        .TLSLE_LDST16_TPREL_LO12_NC => try low12(code, v.tp_relative, 2, false),
        .TLSLE_LDST32_TPREL_LO12 => try low12(code, v.tp_relative, 4, true),
        .TLSLE_LDST32_TPREL_LO12_NC => try low12(code, v.tp_relative, 4, false),
        .TLSLE_LDST64_TPREL_LO12 => try low12(code, v.tp_relative, 8, true),
        .TLSLE_LDST64_TPREL_LO12_NC => try low12(code, v.tp_relative, 8, false),
        .TLSLE_LDST128_TPREL_LO12 => try low12(code, v.tp_relative, 16, true),
        .TLSLE_LDST128_TPREL_LO12_NC => try low12(code, v.tp_relative, 16, false),

        .TLSLD_ADR_PREL21 => writeAdr(code, try cast(i21, v.module - v.P)),
        .TLSLD_ADR_PAGE21 => writeAdr(code, try cast(i21, (v.module >> 12) - (v.P >> 12))),
        .TLSLD_ADD_LO12_NC => try low12(code, v.module, 1, false),
        .TLSLD_MOVW_DTPREL_G0 => try moveSigned(code, v.dtp_relative, 0),
        .TLSLD_MOVW_DTPREL_G1 => try moveSigned(code, v.dtp_relative, 1),
        .TLSLD_MOVW_DTPREL_G2 => try moveSigned(code, v.dtp_relative, 2),
        .TLSLD_MOVW_DTPREL_G0_NC => moveBits(code, v.dtp_relative, 0),
        .TLSLD_MOVW_DTPREL_G1_NC => moveBits(code, v.dtp_relative, 1),
        .TLSLD_ADD_DTPREL_HI12 => setBits(code, 10, u12, try cast(u12, v.dtp_relative >> 12)),
        .TLSLD_ADD_DTPREL_LO12 => try low12(code, v.dtp_relative, 1, true),
        .TLSLD_ADD_DTPREL_LO12_NC => try low12(code, v.dtp_relative, 1, false),
        .TLSLD_LDST8_DTPREL_LO12 => try low12(code, v.dtp_relative, 1, true),
        .TLSLD_LDST8_DTPREL_LO12_NC => try low12(code, v.dtp_relative, 1, false),
        .TLSLD_LDST16_DTPREL_LO12 => try low12(code, v.dtp_relative, 2, true),
        .TLSLD_LDST16_DTPREL_LO12_NC => try low12(code, v.dtp_relative, 2, false),
        .TLSLD_LDST32_DTPREL_LO12 => try low12(code, v.dtp_relative, 4, true),
        .TLSLD_LDST32_DTPREL_LO12_NC => try low12(code, v.dtp_relative, 4, false),
        .TLSLD_LDST64_DTPREL_LO12 => try low12(code, v.dtp_relative, 8, true),
        .TLSLD_LDST64_DTPREL_LO12_NC => try low12(code, v.dtp_relative, 8, false),
        .TLSLD_LDST128_DTPREL_LO12 => try low12(code, v.dtp_relative, 16, true),
        .TLSLD_LDST128_DTPREL_LO12_NC => try low12(code, v.dtp_relative, 16, false),

        else => unreachable,
    }
}

pub fn cast(comptime T: type, value: i64) error{Overflow}!T {
    return math.cast(T, value) orelse error.Overflow;
}

/// Data relocations accept signed and unsigned values.
fn either(comptime U: type, value: i64) error{Overflow}!U {
    const I = @Int(.signed, @bitSizeOf(U));
    if (math.cast(U, value)) |x| return x;
    return @bitCast(try cast(I, value));
}

pub fn scaled(value: i64, scale: i64) error{UnexpectedRemainder}!i64 {
    if (@mod(value, scale) != 0) return error.UnexpectedRemainder;
    return @divFloor(value, scale);
}

pub fn setBits(code: []u8, comptime shift: u5, comptime T: type, value: T) void {
    const mask = @as(u32, math.maxInt(T)) << shift;
    const old = mem.readInt(u32, code[0..4], .little);
    mem.writeInt(u32, code[0..4], (old & ~mask) | (@as(u32, value) << shift), .little);
}

/// movz, movk
pub fn moveBits(code: []u8, value: i64, comptime group: u2) void {
    setBits(code, 5, u16, @truncate(@as(u64, @bitCast(value)) >> (@as(u6, group) * 16)));
}

fn moveUnsigned(code: []u8, value: i64, comptime group: u2) error{Overflow}!void {
    if (@as(u64, @bitCast(value)) >> (@as(u6, group) * 16 + 16) != 0) return error.Overflow;
    moveBits(code, value, group);
}

/// movz for positive values, movn for negative ones.
pub fn moveSigned(code: []u8, value: i64, comptime group: u2) error{Overflow}!void {
    if (group < 3) {
        const rest = value >> (@as(u6, group) * 16 + 16);
        if (rest != 0 and rest != -1) return error.Overflow;
    }
    setBits(code, 29, u2, if (value < 0) 0b00 else 0b10);
    moveBits(code, if (value < 0) ~value else value, group);
}

pub fn writeAdr(code: []u8, value: i21) void {
    const bits: u21 = @bitCast(value);
    setBits(code, 5, u19, @truncate(bits >> 2));
    setBits(code, 29, u2, @truncate(bits));
}

pub fn low12(code: []u8, value: i64, scale: u12, checked: bool) error{ Overflow, UnexpectedRemainder }!void {
    if (checked and (value < 0 or value > 0xfff)) return error.Overflow;
    const low: u12 = @truncate(@as(u64, @bitCast(value)));
    if (low % scale != 0) return error.UnexpectedRemainder;
    setBits(code, 10, u12, low / scale);
}

fn testApply(r_type: elf.R_AARCH64, inst: u32, values: Values) !u32 {
    var code: [4]u8 = undefined;
    mem.writeInt(u32, &code, inst, .little);
    try apply(r_type, values, &code);
    return mem.readInt(u32, &code, .little);
}

const zero: Values = .{ .absolute = 0, .relative = 0, .got_entry = 0, .got = 0, .P = 0, .tp_relative = 0, .dtp_relative = 0 };

test "move wide" {
    const expectEqual = std.testing.expectEqual;
    var v = zero;
    v.absolute = 0x1122_3344_5566_7788;
    // movk x0, #0x5566, lsl #16
    try expectEqual(@as(u32, 0xf2a00000 | (0x5566 << 5)), try testApply(.MOVW_UABS_G1_NC, 0xf2a00000, v));
    try std.testing.expectError(error.Overflow, testApply(.MOVW_UABS_G1, 0xd2a00000, v));
    v.absolute = -2;
    // movz x0, #0 becomes movn x0, #1
    try expectEqual(@as(u32, 0x92800020), try testApply(.MOVW_SABS_G0, 0xd2800000, v));
    v.absolute = 5;
    try expectEqual(@as(u32, 0xd28000a0), try testApply(.MOVW_SABS_G0, 0xd2800000, v));
}

test "offsets" {
    const expectEqual = std.testing.expectEqual;
    var v = zero;
    v.relative = -4;
    // tbz w0, #0, .-4
    try expectEqual(@as(u32, 0x3607ffe0), try testApply(.TSTBR14, 0x36000000, v));
    v.relative = 6;
    try std.testing.expectError(error.UnexpectedRemainder, testApply(.TSTBR14, 0x36000000, v));
    v.tp_relative = 0x18;
    // ldr x0, [x0, #0x18]
    try expectEqual(@as(u32, 0xf9400c00), try testApply(.TLSLE_LDST64_TPREL_LO12, 0xf9400000, v));
    v.dtp_relative = 0x12340;
    // add x0, x0, #0x12, lsl #12; ldr x0, [x0, #0x340]
    try expectEqual(@as(u32, 0x91404800), try testApply(.TLSLD_ADD_DTPREL_HI12, 0x91400000, v));
    try expectEqual(@as(u32, 0xf941a000), try testApply(.TLSLD_LDST64_DTPREL_LO12_NC, 0xf9400000, v));
    v.module = 0x5010;
    v.P = 0x1004;
    // adrp x0, .+0x4000
    try expectEqual(@as(u32, 0x90000020), try testApply(.TLSLD_ADR_PAGE21, 0x90000000, v));
    v.absolute = 0xffff_ffff;
    try expectEqual(@as(u32, 0xffff_ffff), try testApply(.ABS32, 0, v));
    v.absolute = 0x1_0000_0000;
    try std.testing.expectError(error.Overflow, testApply(.ABS32, 0, v));
}

const std = @import("std");
const elf = std.elf;
const math = std.math;
const mem = std.mem;
