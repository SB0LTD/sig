pub const J20 = bitpack struct(u32) { b0_4: u5, j20: u20, b25_31: u7 };
pub const K12 = bitpack struct(u32) { b0_9: u10, k12: u12, b22_31: u10 };
pub const K16 = bitpack struct(u32) { b0_9: u10, k16: u16, b26_31: u6 };
pub const D5K16 = bitpack struct(u32) { d5: u5, b5_9: u5, k16: u16, b26_31: u6 };
pub const D10K16 = bitpack struct(u32) { d10: u10, k16: u16, b26_31: u6 };

pub fn pcalaHi20(target: u64, pc: u64) u20 {
    return @truncate(((target +% 0x800) >> 12) -% (pc >> 12));
}

pub fn pcala64Lo20(target: u64, pc: u64) u20 {
    const fixup = if (target & 0x800 != 0) (@as(u64, 0x1000) -% @as(u64, 0x100000000)) else 0;
    const hi32 = (((target +% 0x80000000 +% fixup) >> 12) -% ((pc -% 8) >> 12)) >> 20;
    return @truncate(hi32);
}

pub fn pcala64Hi12(target: u64, pc: u64) u12 {
    const fixup = if (target & 0x800 != 0) (@as(u64, 0x1000) -% @as(u64, 0x100000000)) else 0;
    const hi32 = (((target +% 0x80000000 +% fixup) >> 12) -% ((pc -% 12) >> 12)) >> 20;
    return @truncate(hi32 >> 20);
}

/// The first entry of `.plt`, which calls the lazy binding of the dynamic linker.
pub fn pltPreamble(got_plt: u64, plt: u64, small: bool) [8]u32 {
    const high = @as(u32, pcalaHi20(got_plt, plt)) << 5;
    const low = @as(u32, @as(u12, @truncate(got_plt))) << 10;
    return if (small) .{
        0x1a00000e | high, // pcalau12i $t2, %pc_hi20(.got.plt)
        0x00113dad, // sub.w $t1, $t1, $t3
        0x288001cf | low, // ld.w $t3, $t2, %lo12(.got.plt)
        0x02bf51ad, // addi.w $t1, $t1, -44
        0x028001cc | low, // addi.w $t0, $t2, %lo12(.got.plt)
        0x004489ad, // srli.w $t1, $t1, 2
        0x2880118c, // ld.w $t0, $t0, 4
        0x4c0001e0, // jr $t3
    } else .{
        0x1a00000e | high, // pcalau12i $t2, %pc_hi20(.got.plt)
        0x0011bdad, // sub.d $t1, $t1, $t3
        0x28c001cf | low, // ld.d $t3, $t2, %lo12(.got.plt)
        0x02ff51ad, // addi.d $t1, $t1, -44
        0x02c001cc | low, // addi.d $t0, $t2, %lo12(.got.plt)
        0x004505ad, // srli.d $t1, $t1, 1
        0x28c0218c, // ld.d $t0, $t0, 8
        0x4c0001e0, // jr $t3
    };
}

/// An entry of `.plt` at `entry`, for the function whose address is in `slot`.
pub fn pltEntry(slot: u64, entry: u64, small: bool) [4]u32 {
    return .{
        0x1a00000f | (@as(u32, pcalaHi20(slot, entry)) << 5), // pcalau12i $t3, %pc_hi20(slot)
        @as(u32, if (small) 0x288001ef else 0x28c001ef) | (@as(u32, @as(u12, @truncate(slot))) << 10), // ld $t3, $t3, %lo12(slot)
        0x4c0001ed, // jirl $t1, $t3, 0
        0x002a0000, // break 0
    };
}

test pltEntry {
    const std = @import("std");
    try std.testing.expectEqual([4]u32{ 0x1a00002f, 0x28c041ef, 0x4c0001ed, 0x002a0000 }, pltEntry(0x2010, 0x1020, false));
    try std.testing.expectEqual(0x288041ef, pltEntry(0x2010, 0x1020, true)[1]);
    try std.testing.expectEqual(0x1a00004e, pltPreamble(0x2800, 0x1000, false)[0]);
}
