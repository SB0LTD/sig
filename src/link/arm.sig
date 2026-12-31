//! Relocations of 32-bit ARM, as A32 and as Thumb: where the addend is before linking, and how
//! the instructions and words change. The numbers and rules are those of "ELF for the Arm
//! Architecture" (AAELF32).
//!
//! The lowest bit of a Thumb function's address is set, in the symbol table too: `value` below
//! has it when the target is one.
//!
//! Instructions have the least significant byte first in every program. With the other order for
//! data (BE8), objects have their instructions in that order as well.

const std = @import("std");
const R = std.elf.R_ARM;

pub const Error = error{ RelocationOverflow, RelocationMisaligned };

/// What these functions do; the linker does the rest itself.
pub const Kind = enum {
    /// bl, blx, b of A32.
    branch,
    /// bl, blx, b.w of Thumb.
    thumb_branch,
    /// b<cond>.w
    thumb_jump19,
    /// b, b<cond> of 2 bytes.
    thumb_jump11,
    thumb_jump8,
    /// movw, movt.
    movw,
    movt,
    movw_pc,
    movt_pc,
    thumb_movw,
    thumb_movt,
    thumb_movw_pc,
    thumb_movt_pc,
    /// A distance of 31 bits.
    prel31,

    /// It depends on where it is, too.
    pub fn relative(k: Kind) bool {
        return switch (k) {
            .movw, .movt, .thumb_movw, .thumb_movt => false,
            else => true,
        };
    }
    /// Where a stub may stand for the target.
    pub fn calls(k: Kind) bool {
        return switch (k) {
            .branch, .thumb_branch, .thumb_jump19 => true,
            else => false,
        };
    }
    /// How far the processor is ahead of a branch.
    pub fn ahead(k: Kind) u64 {
        return if (k.isThumb()) 4 else 8;
    }
    pub fn isThumb(k: Kind) bool {
        return switch (k) {
            .thumb_branch, .thumb_jump19, .thumb_jump11, .thumb_jump8 => true,
            .thumb_movw, .thumb_movt, .thumb_movw_pc, .thumb_movt_pc => true,
            .branch, .movw, .movt, .movw_pc, .movt_pc, .prel31 => false,
        };
    }
    pub fn size(k: Kind) usize {
        return switch (k) {
            .thumb_jump11, .thumb_jump8 => 2,
            else => 4,
        };
    }
};

pub fn kind(r: R) ?Kind {
    return switch (r) {
        .PC24, .PLT32, .CALL, .JUMP24 => .branch,
        .THM_CALL, .THM_JUMP24 => .thumb_branch,
        .THM_JUMP19 => .thumb_jump19,
        .THM_JUMP11 => .thumb_jump11,
        .THM_JUMP8 => .thumb_jump8,
        .MOVW_ABS_NC => .movw,
        .MOVT_ABS => .movt,
        .MOVW_PREL_NC => .movw_pc,
        .MOVT_PREL => .movt_pc,
        .THM_MOVW_ABS_NC => .thumb_movw,
        .THM_MOVT_ABS => .thumb_movt,
        .THM_MOVW_PREL_NC => .thumb_movw_pc,
        .THM_MOVT_PREL => .thumb_movt_pc,
        .PREL31 => .prel31,
        else => null,
    };
}

fn read16(b: []const u8) u32 {
    return std.mem.readInt(u16, b[0..2], .little);
}
fn read32(b: []const u8) u32 {
    return std.mem.readInt(u32, b[0..4], .little);
}
/// A jump to anywhere, at a multiple of 4, for calls that do not reach as far: calls may change ip.
/// `target` has the lowest bit of a Thumb function.
pub const thunk_size = 16;
pub fn thunk(from_thumb: bool, place: u32, target: u32, code: *[thunk_size]u8) void {
    if (from_thumb) {
        writeThumb(code[0..], 0xf8df_c008); // ldr.w ip, [pc, #8]
        std.mem.writeInt(u16, code[4..6], 0x44fc, .little); // add ip, pc
        std.mem.writeInt(u16, code[6..8], 0x4760, .little); // bx ip
        writeThumb(code[8..], 0xbf00_bf00); // nop; nop
        write32(code[12..], target -% (place +% 8));
    } else {
        write32(code[0..], 0xe59f_c004); // ldr ip, [pc, #4]
        write32(code[4..], 0xe08c_c00f); // add ip, ip, pc
        write32(code[8..], 0xe12f_ff1c); // bx ip
        write32(code[12..], target -% (place +% 12));
    }
}
fn write32(b: []u8, x: u32) void {
    std.mem.writeInt(u32, b[0..4], x, .little);
}
/// The two halves of a Thumb instruction, the first in the upper bits.
fn readThumb(b: []const u8) u32 {
    return (read16(b) << 16) | read16(b[2..]);
}
fn writeThumb(b: []u8, x: u32) void {
    std.mem.writeInt(u16, b[0..2], @intCast(x >> 16), .little);
    std.mem.writeInt(u16, b[2..4], @truncate(x), .little);
}
fn signed(x: u32, comptime bits: u6) i32 {
    const n: u5 = 32 - bits;
    return @as(i32, @bitCast(x << n)) >> n;
}

/// The addend of a relocation in an `SHT.REL` section: what its bytes hold now, `at` in `bytes`.
/// null: that is not inside them. `order`: the target's.
pub fn implicitAddend(r: R, bytes: []const u8, at: u64, order: std.lang.Endian) ?i64 {
    const k = kind(r);
    const n: usize = switch (r) {
        .NONE, .V4BX => return 0,
        .ABS16 => 2,
        .ABS8 => 1,
        else => if (k) |x| x.size() else 4,
    };
    if (at > bytes.len or bytes.len - at < n) return null;
    var turned: [4]u8 = undefined;
    const b: []const u8 = if (order == .little) bytes[@intCast(at)..] else b: {
        @memcpy(turned[0..n], bytes[@intCast(at)..][0..n]);
        // Thumb code consists of halves of a word.
        const unit: usize = if (k != null and k.?.isThumb()) 2 else n;
        var i: usize = 0;
        while (i < n) : (i += unit) std.mem.reverse(u8, turned[i..][0..unit]);
        break :b turned[0..n];
    };
    switch (r) {
        .ABS16 => return std.mem.readInt(i16, b[0..2], .little),
        .ABS8 => return @as(i8, @bitCast(b[0])),
        else => {},
    }
    return switch (k orelse return std.mem.readInt(i32, b[0..4], .little)) {
        .branch => blk: {
            const x = read32(b);
            const h: i32 = if (x >> 28 == 0xf) @intCast((x >> 23) & 2) else 0;
            break :blk (signed(x, 24) << 2) + h;
        },
        .thumb_branch => blk: {
            const x = readThumb(b);
            const s = (x >> 26) & 1;
            const first = ((x >> 13) & 1) ^ s ^ 1;
            const second = ((x >> 11) & 1) ^ s ^ 1;
            break :blk signed((s << 24) | (first << 23) | (second << 22) | (((x >> 16) & 0x3ff) << 12) | ((x & 0x7ff) << 1), 25);
        },
        .thumb_jump19 => blk: {
            const x = readThumb(b);
            break :blk signed((((x >> 26) & 1) << 20) | (((x >> 11) & 1) << 19) | (((x >> 13) & 1) << 18) | (((x >> 16) & 0x3f) << 12) | ((x & 0x7ff) << 1), 21);
        },
        .thumb_jump11 => signed((read16(b) & 0x7ff) << 1, 12),
        .thumb_jump8 => signed((read16(b) & 0xff) << 1, 9),
        .movw, .movt, .movw_pc, .movt_pc => blk: {
            const x = read32(b);
            break :blk signed(((x >> 4) & 0xf000) | (x & 0xfff), 16);
        },
        .thumb_movw, .thumb_movt, .thumb_movw_pc, .thumb_movt_pc => blk: {
            const x = readThumb(b);
            break :blk signed((((x >> 16) & 0xf) << 12) | (((x >> 26) & 1) << 11) | (((x >> 12) & 7) << 8) | (x & 0xff), 16);
        },
        .prel31 => signed(read32(b), 31),
    };
}

/// Completes the instruction or word at `b`, which is at address `place`. `value` is the target
/// and the addend; `nowhere`: the target is a weak symbol that nothing defines, and a call of it
/// goes on behind itself. May be repeated with other values. `order`: of data; that of instructions
/// is `.little`.
pub fn apply(k: Kind, b: []u8, value0: u64, place0: u64, nowhere: bool, order: std.lang.Endian) Error!void {
    const place: u32 = @truncate(place0);
    // The addend of a branch makes up for the processor being ahead of it.
    var value: u32 = @truncate(value0);
    if (nowhere and k.calls()) value = switch (k) {
        .branch => place -% 4,
        else => place | 1,
    };
    const thumb = value & 1 != 0;
    const to = value & ~@as(u32, 1);
    switch (k) {
        .branch => {
            const old = read32(b);
            const link = (old >> 24) & 0xf == 0xb or old >> 25 == 0x7d; // bl; blx
            const off = to -% place;
            if (signed(off, 26) != @as(i32, @bitCast(off))) return error.RelocationOverflow;
            if (thumb) {
                // Only a call without a condition can change the instruction set.
                if (!link or old >> 28 < 0xe) return error.RelocationMisaligned;
                return write32(b, 0xfa00_0000 | ((off & 2) << 23) | ((off >> 2) & 0xff_ffff));
            }
            if (off & 3 != 0) return error.RelocationMisaligned;
            const top = if (link and old >> 28 == 0xf) 0xeb00_0000 else old & 0xff00_0000;
            write32(b, top | ((off >> 2) & 0xff_ffff));
        },
        .thumb_branch => {
            const old = readThumb(b);
            const link = old & 0x4000 != 0;
            if (!thumb and !link) return error.RelocationMisaligned;
            // blx counts from a multiple of 4.
            const off = to -% (if (thumb) place else place & ~@as(u32, 3));
            if (signed(off, 25) != @as(i32, @bitCast(off))) return error.RelocationOverflow;
            if (!thumb and off & 3 != 0) return error.RelocationMisaligned;
            const s = (off >> 24) & 1;
            const first = ((off >> 23) & 1) ^ s ^ 1;
            const second = ((off >> 22) & 1) ^ s ^ 1;
            const base: u32 = if (!link) 0x9000 else if (thumb) 0xd000 else 0xc000;
            writeThumb(b, 0xf000_0000 | (s << 26) | (((off >> 12) & 0x3ff) << 16) | base | (first << 13) | (second << 11) | ((off >> 1) & 0x7ff));
        },
        .thumb_jump19 => {
            if (!thumb) return error.RelocationMisaligned;
            const off = to -% place;
            if (signed(off, 21) != @as(i32, @bitCast(off))) return error.RelocationOverflow;
            const s = (off >> 20) & 1;
            const second = (off >> 19) & 1;
            const first = (off >> 18) & 1;
            writeThumb(b, (readThumb(b) & 0xfbc0_d000) | (s << 26) | (((off >> 12) & 0x3f) << 16) | (first << 13) | (second << 11) | ((off >> 1) & 0x7ff));
        },
        .thumb_jump11, .thumb_jump8 => {
            // Labels inside a function come without the lowest bit.
            const off = to -% place;
            const wide = k == .thumb_jump11;
            const all = if (wide) signed(off, 12) else signed(off, 9);
            if (all != @as(i32, @bitCast(off))) return error.RelocationOverflow;
            const mask: u32 = if (wide) 0x7ff else 0xff;
            std.mem.writeInt(u16, b[0..2], @intCast((read16(b) & ~mask) | ((off >> 1) & mask)), .little);
        },
        .movw, .movt, .movw_pc, .movt_pc => {
            const x = half(k, value, place);
            write32(b, (read32(b) & 0xfff0_f000) | ((x & 0xf000) << 4) | (x & 0xfff));
        },
        .thumb_movw, .thumb_movt, .thumb_movw_pc, .thumb_movt_pc => {
            const x = half(k, value, place);
            writeThumb(b, (readThumb(b) & 0xfbf0_8f00) | ((x >> 12) << 16) | (((x >> 11) & 1) << 26) | (((x >> 8) & 7) << 12) | (x & 0xff));
        },
        .prel31 => {
            const off = value -% place;
            if (signed(off, 31) != @as(i32, @bitCast(off))) return error.RelocationOverflow;
            const old = std.mem.readInt(u32, b[0..4], order);
            std.mem.writeInt(u32, b[0..4], (old & 0x8000_0000) | (off & 0x7fff_ffff), order);
        },
    }
}
fn half(k: Kind, value: u32, place: u32) u32 {
    const x = if (k.relative()) value -% place else value;
    return switch (k) {
        .movt, .movt_pc, .thumb_movt, .thumb_movt_pc => x >> 16,
        else => x & 0xffff,
    };
}

const testing = std.testing;

fn expectWord(k: Kind, before: u32, value: u32, place: u32, after: u32) !void {
    var b: [4]u8 = undefined;
    write32(&b, before);
    try apply(k, &b, value, place, false, .little);
    try testing.expectEqual(after, read32(&b));
}
fn expectThumb(k: Kind, before: u32, value: u32, place: u32, after: u32) !void {
    var b: [4]u8 = undefined;
    writeThumb(&b, before);
    try apply(k, &b, value, place, false, .little);
    try testing.expectEqual(after, readThumb(&b));
}

test "ARM calls" {
    // bl to itself: 8 back.
    try expectWord(.branch, 0xebff_fffe, 0x8000 - 8, 0x8000, 0xebff_fffe);
    try expectWord(.branch, 0xebff_fffe, 0x9000 - 8, 0x8000, 0xeb00_03fe);
    // To a Thumb function 2 behind a multiple of 4, and back again.
    try expectWord(.branch, 0xebff_fffe, 0x9003 - 8, 0x8000, 0xfb00_03fe);
    try expectWord(.branch, 0xfb00_03fe, 0x9000 - 8, 0x8000, 0xeb00_03fe);
    // A jump keeps its condition, and cannot get into Thumb code.
    try expectWord(.branch, 0x1aff_fffe, 0x7000 - 8, 0x8000, 0x1aff_fbfe);
    var b: [4]u8 = undefined;
    write32(&b, 0xeaff_fffe);
    try testing.expectError(error.RelocationMisaligned, apply(.branch, &b, 0x9001 - 8, 0x8000, false, .little));
    try testing.expectError(error.RelocationOverflow, apply(.branch, &b, 0x0300_0000, 0x8000, false, .little));
    // Nobody there: on to the next instruction.
    write32(&b, 0xebff_fffe);
    try apply(.branch, &b, 0, 0x8000, true, .little);
    try testing.expectEqual(0xebff_ffff, read32(&b));
    try testing.expectEqual(-8, implicitAddend(.CALL, &.{ 0xfe, 0xff, 0xff, 0xeb }, 0, .little).?);
    try testing.expectEqual(null, implicitAddend(.CALL, &.{ 0xfe, 0xff, 0xff, 0xeb }, 1, .little));
    try testing.expectEqual(-8, implicitAddend(.CALL, &.{ 0xeb, 0xff, 0xff, 0xfe }, 0, .big).?);
}

test "Thumb calls" {
    // bl to itself, 4 back: f7ff fffe.
    try expectThumb(.thumb_branch, 0xf7ff_fffe, 0x8001 -% 4, 0x8000, 0xf7ff_fffe);
    // 0x1000 on: f000 fffe + 1 page.
    try expectThumb(.thumb_branch, 0xf7ff_fffe, 0x9001 -% 4, 0x8000, 0xf000_fffe);
    // To an ARM function: blx, from the multiple of 4 below.
    try expectThumb(.thumb_branch, 0xf7ff_fffe, 0x9000 -% 4, 0x8002, 0xf000_effe);
    // b.w
    try expectThumb(.thumb_branch, 0xf7ff_bffe, 0x9001 -% 4, 0x8000, 0xf000_bffe);
    var b: [4]u8 = undefined;
    writeThumb(&b, 0xf7ff_bffe);
    try testing.expectError(error.RelocationMisaligned, apply(.thumb_branch, &b, 0x9000 - 4, 0x8000, false, .little));
    writeThumb(&b, 0xf7ff_fffe);
    try testing.expectEqual(-4, implicitAddend(.THM_CALL, &b, 0, .little).?);
    try testing.expectError(error.RelocationOverflow, apply(.thumb_branch, &b, 0x0200_8001, 0x8000, false, .little));
    try apply(.thumb_branch, &b, 0, 0x8000, true, .little);
    try testing.expectEqual(0, implicitAddend(.THM_CALL, &b, 0, .little).?);
    // bne.w to itself: f47f affe.
    try expectThumb(.thumb_jump19, 0xf040_8000, 0x8001 -% 4, 0x8000, 0xf47f_affe);
    writeThumb(&b, 0xf47f_affe);
    try testing.expectEqual(-4, implicitAddend(.THM_JUMP19, &b, 0, .little).?);
}

test "ARM addresses in halves" {
    // movw r0, #0x5678; movt r0, #0x1234
    try expectWord(.movw, 0xe300_0000, 0x1234_5678, 0, 0xe305_0678);
    try expectWord(.movt, 0xe340_0000, 0x1234_5678, 0, 0xe341_0234);
    try expectWord(.movw_pc, 0xe300_1000, 0x9000, 0x8000, 0xe301_1000);
    // movw r3, #0x89ab: f648 13ab
    try expectThumb(.thumb_movw, 0xf240_0300, 0x1234_89ab, 0, 0xf648_13ab);
    try expectThumb(.thumb_movt, 0xf2c0_0300, 0x89ab_0000, 0, 0xf6c8_13ab);
    var b: [4]u8 = undefined;
    writeThumb(&b, 0xf648_13ab);
    try testing.expectEqual(@as(i16, @bitCast(@as(u16, 0x89ab))), implicitAddend(.THM_MOVW_ABS_NC, &b, 0, .little).?);
    try expectWord(.prel31, 0x8000_0000, 0x7ff0, 0x8000, 0xffff_fff0);
    // The other order: every half for itself, and the words of the unwinder's table in a program.
    try testing.expectEqual(-4, implicitAddend(.THM_CALL, &.{ 0xf7, 0xff, 0xff, 0xfe }, 0, .big).?);
    try testing.expectEqual(0x0102, implicitAddend(.ABS16, &.{ 1, 2 }, 0, .big).?);
    try testing.expectEqual(-16, implicitAddend(.PREL31, &.{ 0xff, 0xff, 0xff, 0xf0 }, 0, .big).?);
    b = .{ 0x80, 0, 0, 0 };
    try apply(.prel31, &b, 0x7ff0, 0x8000, false, .big);
    try testing.expectEqual([4]u8{ 0xff, 0xff, 0xff, 0xf0 }, b);
}

test thunk {
    var code: [thunk_size]u8 = undefined;
    thunk(false, 0x8000, 0x0300_0001, &code);
    try testing.expectEqual(0x0300_0001 - 0x800c, read32(code[12..]));
    thunk(true, 0x8000, 0x0300_0000, &code);
    try testing.expectEqual(0x0300_0000 - 0x8008, read32(code[12..]));
}
