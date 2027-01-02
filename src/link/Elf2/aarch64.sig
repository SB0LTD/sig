//! ARM64 for `Elf2.sig`: what its relocations mean and the entries of the PLT. How the unusual ones
//! are written is shared with the older linker, see `../Elf/aarch64_relocs.sig`.

const std = @import("std");
const relocs = @import("../Elf/aarch64_relocs.sig");
const R = std.elf.R_AARCH64;

/// What a relocation is about. All but the offsets are addresses, from which the distance to the
/// place of the relocation or that of their pages may be taken.
pub const Of = enum {
    /// The symbol, as a number that depends on where the program is loaded.
    absolute,
    /// How far it is, or the lower part of its address.
    relative,
    /// The function, or its entry in the PLT.
    call,
    got,
    got_tpoff,
    got_tlsgd,
    /// The entries in the GOT for the thread-local variables of this module.
    got_module,
    got_tlsdesc,
    tpoff,
    dtpoff,
};

const nop = 0xd503_201f;
const bti_c = 0xd503_245f;

/// Null: this linker does not do it. Whole words are not here.
pub fn of(r: R) ?Of {
    return switch (r) {
        .ADR_PREL_LO21,
        .ADR_PREL_PG_HI21,
        .ADD_ABS_LO12_NC,
        .LDST8_ABS_LO12_NC,
        .LDST16_ABS_LO12_NC,
        .LDST32_ABS_LO12_NC,
        .LDST64_ABS_LO12_NC,
        .LDST128_ABS_LO12_NC,
        => .relative,

        .CONDBR19, .JUMP26, .CALL26 => .call,

        .ADR_GOT_PAGE, .LD64_GOT_LO12_NC, .LD64_GOTPAGE_LO15 => .got,
        .TLSIE_ADR_GOTTPREL_PAGE21, .TLSIE_LD64_GOTTPREL_LO12_NC, .TLSIE_LD_GOTTPREL_PREL19 => .got_tpoff,
        .TLSGD_ADR_PREL21, .TLSGD_ADR_PAGE21, .TLSGD_ADD_LO12_NC => .got_tlsgd,
        .TLSDESC_ADR_PAGE21, .TLSDESC_LD64_LO12, .TLSDESC_ADD_LO12, .TLSDESC_CALL => .got_tlsdesc,

        .TLSLE_ADD_TPREL_HI12, .TLSLE_ADD_TPREL_LO12_NC => .tpoff,

        .TLSLD_ADR_PREL21, .TLSLD_ADR_PAGE21, .TLSLD_ADD_LO12_NC => .got_module,

        else => switch (relocs.scan(r)) {
            .unknown => null,
            .absolute => .absolute,
            .pc_relative => .relative,
            .got => .got,
            .plt => .call,
            .local_exec => .tpoff,
            .local_dynamic => .got_module,
            // Offsets in the block of the module are the only ones that need nothing.
            .none => .dtpoff,
        },
    };
}

/// The bytes of those that are numbers in data and not part of an instruction, which `apply` writes
/// with the least significant one first.
pub fn dataSize(r: R) ?u4 {
    return switch (r) {
        .ABS16, .PREL16 => 2,
        .ABS32 => 4,
        else => null,
    };
}

/// `value`: what `of` says, with the addend. `got`: the address of the GOT.
pub fn apply(r: R, value: u64, place: u64, got: u64, code: []u8) error{ RelocationMisaligned, RelocationOverflow }!void {
    applyInner(r, @bitCast(value), @bitCast(place), @bitCast(got), code) catch |err| return switch (err) {
        error.Overflow => error.RelocationOverflow,
        error.UnexpectedRemainder => error.RelocationMisaligned,
    };
}
fn applyInner(r: R, v: i64, place: i64, got: i64, code: []u8) error{ Overflow, UnexpectedRemainder }!void {
    const away = v -% place;
    switch (r) {
        .ADR_PREL_LO21, .TLSGD_ADR_PREL21 => relocs.writeAdr(code, try relocs.cast(i21, away)),
        .ADR_PREL_PG_HI21,
        .ADR_GOT_PAGE,
        .TLSIE_ADR_GOTTPREL_PAGE21,
        .TLSGD_ADR_PAGE21,
        .TLSDESC_ADR_PAGE21,
        => relocs.writeAdr(code, try relocs.cast(i21, (v >> 12) - (place >> 12))),

        .ADD_ABS_LO12_NC,
        .LDST8_ABS_LO12_NC,
        .TLSLE_ADD_TPREL_LO12_NC,
        .TLSGD_ADD_LO12_NC,
        .TLSDESC_ADD_LO12,
        => try relocs.low12(code, v, 1, false),
        .LDST16_ABS_LO12_NC => try relocs.low12(code, v, 2, false),
        .LDST32_ABS_LO12_NC => try relocs.low12(code, v, 4, false),
        .LDST64_ABS_LO12_NC,
        .LD64_GOT_LO12_NC,
        .TLSIE_LD64_GOTTPREL_LO12_NC,
        .TLSDESC_LD64_LO12,
        => try relocs.low12(code, v, 8, false),
        .LDST128_ABS_LO12_NC => try relocs.low12(code, v, 16, false),
        .TLSLE_ADD_TPREL_HI12 => relocs.setBits(code, 10, u12, try relocs.cast(u12, v >> 12)),

        .CONDBR19, .TLSIE_LD_GOTTPREL_PREL19 => relocs.setBits(code, 5, u19, @bitCast(try relocs.cast(i19, try relocs.scaled(away, 4)))),
        .JUMP26, .CALL26 => relocs.setBits(code, 0, u26, @bitCast(try relocs.cast(i26, try relocs.scaled(away, 4)))),

        // A mark for linkers that change the instruction.
        .TLSDESC_CALL => {},

        else => try relocs.apply(r, .{
            .absolute = v,
            .relative = away,
            .got_entry = v,
            .got = got,
            .P = place,
            .tp_relative = v,
            .dtp_relative = v,
            .module = v,
        }, code),
    }
}

/// The four instructions that ask a descriptor for the offset of a variable, which use x0 and x1 for
/// it: they are made from what they are for, as the variable may still come from elsewhere later.
pub fn applyDescriptor(r: R, code: []u8, what: union(enum) {
    /// The address of the descriptor.
    ask: struct { value: u64, place: u64 },
    /// The offset from the thread pointer is known.
    known: u64,
}) error{ RelocationMisaligned, RelocationOverflow }!void {
    std.mem.writeInt(u32, code[0..4], switch (what) {
        .ask => switch (r) {
            .TLSDESC_ADR_PAGE21 => 0x9000_0000, // adrp x0, 0
            .TLSDESC_LD64_LO12 => 0xf940_0001, // ldr x1, [x0]
            .TLSDESC_ADD_LO12 => 0x9100_0000, // add x0, x0, #0
            .TLSDESC_CALL => 0xd63f_0020, // blr x1
            else => unreachable,
        },
        .known => switch (r) {
            .TLSDESC_ADR_PAGE21 => 0xd2a0_0000, // movz x0, #0, lsl #16
            .TLSDESC_LD64_LO12 => 0xf280_0000, // movk x0, #0
            .TLSDESC_ADD_LO12, .TLSDESC_CALL => nop,
            else => unreachable,
        },
    }, .little);
    switch (what) {
        .ask => |x| try apply(r, x.value, x.place, 0, code),
        .known => |offset| switch (r) {
            .TLSDESC_ADR_PAGE21 => try apply(.TLSLE_MOVW_TPREL_G1, offset, 0, 0, code),
            .TLSDESC_LD64_LO12 => try apply(.TLSLE_MOVW_TPREL_G0_NC, offset, 0, 0, code),
            else => {},
        },
    }
}

/// The start of the PLT, for functions that are not found yet. x16 has the address of a slot, and the
/// jump that came here is an indirect one.
pub fn pltHeader(plt: u64, got_plt: u64) error{ RelocationMisaligned, RelocationOverflow }![32]u8 {
    var code: [32]u8 = undefined;
    for ([_]u32{
        bti_c,
        0xa9bf_7bf0, // stp x16, x30, [sp, #-16]!
        0x9000_0010, // adrp x16, .got.plt + 16
        0xf940_0211, // ldr x17, [x16, #:lo12:.got.plt + 16]
        0x9100_0210, // add x16, x16, #:lo12:.got.plt + 16
        0xd61f_0220, // br x17
        nop,
        nop,
    }, 0..) |word, i| std.mem.writeInt(u32, code[4 * i ..][0..4], word, .little);
    try slotAddress(code[8..], plt +% 8, got_plt +% 16);
    return code;
}
pub fn pltEntry(entry: u64, slot: u64) error{ RelocationMisaligned, RelocationOverflow }![16]u8 {
    var code: [16]u8 = undefined;
    for ([_]u32{
        0x9000_0010, // adrp x16, slot
        0xf940_0211, // ldr x17, [x16, #:lo12:slot]
        0x9100_0210, // add x16, x16, #:lo12:slot
        0xd61f_0220, // br x17
    }, 0..) |word, i| std.mem.writeInt(u32, code[4 * i ..][0..4], word, .little);
    try slotAddress(&code, entry, slot);
    return code;
}
/// The same where indirect branches only reach marks (`-mbranch-protection`): the address of an entry
/// may be that of the function for the program.
pub fn pltMarkedEntry(entry: u64, slot: u64) error{ RelocationMisaligned, RelocationOverflow }![24]u8 {
    var code: [24]u8 = undefined;
    std.mem.writeInt(u32, code[0..4], bti_c, .little);
    code[4..20].* = try pltEntry(entry +% 4, slot);
    std.mem.writeInt(u32, code[20..24], nop, .little);
    return code;
}
/// A jump to anywhere within 4 GiB, for calls that do not reach as far: calls may change x16.
pub const thunk_size = 16;
pub fn thunk(place: u64, target: u64) error{ RelocationMisaligned, RelocationOverflow }![thunk_size]u8 {
    var code: [thunk_size]u8 = undefined;
    for ([_]u32{
        0x9000_0010, // adrp x16, target
        0x9100_0210, // add x16, x16, #:lo12:target
        0xd61f_0200, // br x16
        nop,
    }, 0..) |word, i| std.mem.writeInt(u32, code[4 * i ..][0..4], word, .little);
    try apply(.ADR_PREL_PG_HI21, target, place, 0, &code);
    try apply(.ADD_ABS_LO12_NC, target, 0, 0, code[4..]);
    return code;
}

test thunk {
    const code = try thunk(0x1000, 0x1000_1234);
    try std.testing.expectEqual(0x9008_0010, std.mem.readInt(u32, code[0..4], .little)); // adrp x16, .+0x10000000
    try std.testing.expectEqual(0x9108_d210, std.mem.readInt(u32, code[4..8], .little)); // add x16, x16, #0x234
    try std.testing.expectError(error.RelocationOverflow, thunk(0, 0x2_0000_0000));
}

fn slotAddress(code: []u8, place: u64, slot: u64) error{ RelocationMisaligned, RelocationOverflow }!void {
    try apply(.ADR_PREL_PG_HI21, slot, place, 0, code);
    try apply(.LDST64_ABS_LO12_NC, slot, 0, 0, code[4..]);
    try apply(.ADD_ABS_LO12_NC, slot, 0, 0, code[8..]);
}

fn testWord(r: R, inst: u32, value: u64, place: u64) !u32 {
    var code: [4]u8 = undefined;
    std.mem.writeInt(u32, &code, inst, .little);
    try apply(r, value, place, 0, &code);
    return std.mem.readInt(u32, &code, .little);
}

test "instructions" {
    const eql = std.testing.expectEqual;
    try eql(0x9400_0004, try testWord(.CALL26, 0x9400_0000, 0x1010, 0x1000)); // bl .+16
    try eql(0x17ff_ffff, try testWord(.JUMP26, 0x1400_0000, 0xffc, 0x1000)); // b .-4
    try eql(0x9000_0020, try testWord(.ADR_PREL_PG_HI21, 0x9000_0000, 0x5010, 0x1ffc)); // adrp x0, .+0x4000
    try eql(0xf940_0800, try testWord(.LDST64_ABS_LO12_NC, 0xf940_0000, 0x5010, 0)); // ldr x0, [x0, #16]
    try eql(0x9140_0400, try testWord(.TLSLE_ADD_TPREL_HI12, 0x9140_0000, 0x1234, 0)); // add x0, x0, #1, lsl #12
    try std.testing.expectError(error.RelocationOverflow, testWord(.CALL26, 0x9400_0000, 0x1000_0000, 0));
    try std.testing.expectError(error.RelocationMisaligned, testWord(.LDST64_ABS_LO12_NC, 0xf940_0000, 4, 0));
}

test "descriptors" {
    var code: [4]u8 = @splat(0xff);
    try applyDescriptor(.TLSDESC_ADR_PAGE21, &code, .{ .known = 0x1_0020 });
    try std.testing.expectEqual(0xd2a0_0020, std.mem.readInt(u32, &code, .little)); // movz x0, #1, lsl #16
    try applyDescriptor(.TLSDESC_LD64_LO12, &code, .{ .known = 0x1_0020 });
    try std.testing.expectEqual(0xf280_0400, std.mem.readInt(u32, &code, .little)); // movk x0, #0x20
    try applyDescriptor(.TLSDESC_LD64_LO12, &code, .{ .ask = .{ .value = 0x2008, .place = 0 } });
    try std.testing.expectEqual(0xf940_0401, std.mem.readInt(u32, &code, .little)); // ldr x1, [x0, #8]
}

test "PLT" {
    const entry = try pltEntry(0x1_0020, 0x3_0018);
    try std.testing.expectEqual(0x9000_0110, std.mem.readInt(u32, entry[0..4], .little)); // adrp x16, .+0x20000
    try std.testing.expectEqual(0xf940_0e11, std.mem.readInt(u32, entry[4..8], .little)); // ldr x17, [x16, #24]
    try std.testing.expectEqual(0x9100_6210, std.mem.readInt(u32, entry[8..12], .little)); // add x16, x16, #24
    const marked = try pltMarkedEntry(0x1_001c, 0x3_0018);
    try std.testing.expectEqualSlices(u8, &entry, marked[4..20]);
}
