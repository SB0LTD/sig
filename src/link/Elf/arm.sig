//! 32-bit ARM, as A32 and as Thumb: what relocations need, the linker's own code (procedure linkage
//! table, thunks for branches), and the table of unwind information. How instructions change is in
//! `../arm.sig`. The rules are those of "ELF for the Arm Architecture" (AAELF32) and "Exception
//! Handling ABI for the Arm Architecture" (EHABI32).

pub const Scan = @import("x86.sig").Scan;

/// What the relocation needs from the synthetic sections.
pub fn scan(r_type: elf.R_ARM) Scan {
    return switch (r_type) {
        .NONE, .V4BX, .TLS_LDO32 => .none,
        .ABS32, .TARGET1 => .pointer,
        .ABS32_NOI, .ABS16, .ABS8, .ABS12, .MOVW_ABS_NC, .MOVT_ABS, .THM_MOVW_ABS_NC, .THM_MOVT_ABS => .absolute,
        .REL32,
        .REL32_NOI,
        .PREL31,
        .MOVW_PREL_NC,
        .MOVT_PREL,
        .THM_MOVW_PREL_NC,
        .THM_MOVT_PREL,
        .THM_JUMP11,
        .THM_JUMP8,
        .LDR_PC_G0,
        .THM_PC12,
        .THM_ALU_PREL_11_0,
        => .pc_relative,
        .PC24, .PLT32, .CALL, .JUMP24, .THM_CALL, .THM_JUMP24, .THM_JUMP19 => .plt,
        .GOT_BREL, .GOT_PREL, .TARGET2 => .got,
        .BASE_PREL => .got_base,
        .GOTOFF32 => .got_offset,
        .TLS_GD32 => .tls_general_dynamic,
        .TLS_LDM32 => .tls_local_dynamic,
        .TLS_IE32 => .tls_initial_exec,
        .TLS_LE32 => .tls_local_exec,
        else => .unknown,
    };
}

pub fn implicitAddend(r_type: elf.R_ARM, bytes: []const u8, at: u64) ?i64 {
    switch (r_type) {
        // `ldr` and the wide `ldr.w`, `adr.w`: 12 bits, and whether they are added.
        .ABS12, .LDR_PC_G0 => {
            if (at > bytes.len or bytes.len - at < 4) return null;
            const x = mem.readInt(u32, bytes[@intCast(at)..][0..4], .little);
            const n: i64 = x & 0xfff;
            return if (x & (1 << 23) != 0 or r_type == .ABS12) n else -n;
        },
        .THM_PC12 => {
            if (at > bytes.len or bytes.len - at < 4) return null;
            const b = bytes[@intCast(at)..];
            const n: i64 = mem.readInt(u16, b[2..4], .little) & 0xfff;
            return if (mem.readInt(u16, b[0..2], .little) & 0x80 != 0) n else -n;
        },
        .THM_ALU_PREL_11_0 => {
            if (at > bytes.len or bytes.len - at < 4) return null;
            const b = bytes[@intCast(at)..];
            const first = mem.readInt(u16, b[0..2], .little);
            const second = mem.readInt(u16, b[2..4], .little);
            const n: i64 = ((@as(u32, first) & 0x400) << 1) | ((@as(u32, second) & 0x7000) >> 4) | (second & 0xff);
            return if (first & 0xa0 != 0) -n else n;
        },
        else => return instructions.implicitAddend(r_type, bytes, at, .little),
    }
}

/// The opposite of `implicitAddend`, for files that are linked again.
pub fn writeAddend(r_type: elf.R_ARM, bytes: []u8, at: usize, addend: i64) error{Overflow}!void {
    const b = bytes[at..];
    switch (r_type) {
        .NONE, .V4BX => {
            if (addend != 0) return error.Overflow;
            return;
        },
        .ABS8 => b[0] = @bitCast(math.cast(i8, addend) orelse return error.Overflow),
        .ABS16 => mem.writeInt(i16, b[0..2], math.cast(i16, addend) orelse return error.Overflow, .little),
        else => {
            const kind = instructions.kind(r_type) orelse switch (r_type) {
                .ABS12, .LDR_PC_G0, .THM_PC12, .THM_ALU_PREL_11_0 => {
                    if (implicitAddend(r_type, bytes, at).? != addend) return error.Overflow;
                    return;
                },
                else => return mem.writeInt(u32, b[0..4], try class32.wrap(addend), .little),
            };
            // The addend of a pair of halves is the same small number in both.
            const as: instructions.Kind = switch (kind) {
                .movt, .movw_pc, .movt_pc => .movw,
                .thumb_movt, .thumb_movw_pc, .thumb_movt_pc => .thumb_movw,
                else => kind,
            };
            if (as == .movw or as == .thumb_movw) _ = math.cast(i16, addend) orelse return error.Overflow;
            // A Thumb branch stays one if its target is one.
            const thumb = switch (kind) {
                .thumb_branch, .thumb_jump19 => true,
                else => false,
            };
            const value = @as(u64, @bitCast(addend)) | @intFromBool(thumb);
            instructions.apply(as, b, value, 0, false, .little) catch return error.Overflow;
        },
    }
    // What does not fit, or cannot be said in the instruction, is refused.
    if (implicitAddend(r_type, bytes, at).? != addend) return error.Overflow;
}

pub const Values = @import("x86.sig").Values;

pub const Error = instructions.Error || error{Overflow};

/// Applies a relocation for which `scan` does not return `unknown`. `S` has the lowest bit of a
/// Thumb function's address. `nowhere`: the symbol is weak and nothing defines it.
pub fn apply(r_type: elf.R_ARM, v: Values, code: []u8, at: usize, nowhere: bool) Error!void {
    if (instructions.kind(r_type)) |kind| {
        if (code.len - at < kind.size()) return error.Overflow;
        return instructions.apply(kind, code[at..], @bitCast(v.S + v.A), @bitCast(v.P), nowhere, .little);
    }
    const value = switch (r_type) {
        .NONE, .V4BX => return,
        .ABS8 => {
            code[at] = try either(u8, v.S + v.A);
            return;
        },
        .ABS16 => return mem.writeInt(u16, code[at..][0..2], try either(u16, v.S + v.A), .little),
        .ABS12, .LDR_PC_G0 => {
            const old = mem.readInt(u32, code[at..][0..4], .little);
            const x = if (r_type == .ABS12) v.S + v.A else v.S + v.A - v.P;
            if (@abs(x) > 0xfff) return error.Overflow;
            const up = @as(u32, @intFromBool(x >= 0)) << 23;
            return mem.writeInt(u32, code[at..][0..4], (old & 0xff7f_f000) | up | @as(u32, @intCast(@abs(x))), .little);
        },
        // These count from a multiple of 4.
        .THM_PC12 => {
            const x = v.S + v.A - (v.P & ~@as(i64, 3));
            if (@abs(x) > 0xfff) return error.Overflow;
            const first = mem.readInt(u16, code[at..][0..2], .little) & 0xff7f;
            const second = mem.readInt(u16, code[at + 2 ..][0..2], .little) & 0xf000;
            mem.writeInt(u16, code[at..][0..2], first | @as(u16, if (x >= 0) 0x80 else 0), .little);
            return mem.writeInt(u16, code[at + 2 ..][0..2], second | @as(u16, @intCast(@abs(x))), .little);
        },
        .THM_ALU_PREL_11_0 => {
            const x = v.S + v.A - (v.P & ~@as(i64, 3));
            if (@abs(x) > 0xfff) return error.Overflow;
            const n: u16 = @intCast(@abs(x));
            const first = mem.readInt(u16, code[at..][0..2], .little) & 0xfb5f;
            const second = mem.readInt(u16, code[at + 2 ..][0..2], .little) & 0x8f00;
            mem.writeInt(u16, code[at..][0..2], first | ((n & 0x800) >> 1) | @as(u16, if (x < 0) 0xa0 else 0), .little);
            return mem.writeInt(u16, code[at + 2 ..][0..2], second | ((n & 0x700) << 4) | (n & 0xff), .little);
        },
        .ABS32, .ABS32_NOI, .TARGET1 => v.S + v.A,
        .REL32, .REL32_NOI => v.S + v.A - v.P,
        .BASE_PREL => v.GOT + v.A - v.P,
        .GOTOFF32 => v.S + v.A - v.GOT,
        .GOT_BREL => v.got_entry + v.A - v.GOT,
        .GOT_PREL, .TARGET2, .TLS_GD32, .TLS_LDM32, .TLS_IE32 => v.got_entry + v.A - v.P,
        .TLS_LDO32 => v.S + v.A - v.DTP,
        .TLS_LE32 => v.S + v.A - v.TP,
        else => unreachable,
    };
    if (code.len - at < 4) return error.Overflow;
    mem.writeInt(u32, code[at..][0..4], @truncate(@as(u64, @bitCast(value))), .little);
}

fn either(comptime U: type, value: i64) error{Overflow}!U {
    if (math.cast(U, value)) |x| return x;
    return @bitCast(math.cast(@Int(.signed, @bitSizeOf(U)), value) orelse return error.Overflow);
}

/// Where the relocation is Thumb code.
pub fn fromThumb(r_type: elf.R_ARM) bool {
    return switch (r_type) {
        .THM_CALL, .THM_JUMP24, .THM_JUMP19, .THM_JUMP11, .THM_JUMP8 => true,
        else => false,
    };
}

/// The addend of a branch to the symbol itself: the program counter is ahead of the instruction.
pub fn branchAddend(r_type: elf.R_ARM) i64 {
    return if (fromThumb(r_type)) -4 else -8;
}

/// Whether a branch arrives without a thunk. `value`: the target and the addend, with the lowest bit
/// of a Thumb function's address.
pub fn reaches(r_type: elf.R_ARM, value: i64, place: i64) bool {
    const kind = instructions.kind(r_type) orelse return true;
    if (!kind.calls()) return true;
    var code: [4]u8 = switch (r_type) {
        .THM_CALL => .{ 0xff, 0xf7, 0xfe, 0xff },
        .THM_JUMP24 => .{ 0xff, 0xf7, 0xfe, 0xbf },
        .THM_JUMP19 => .{ 0x40, 0xf0, 0x00, 0x80 },
        .JUMP24 => .{ 0xfe, 0xff, 0xff, 0xea },
        // `CALL` is only for calls that can change the instruction set; the older ones are for both.
        .CALL => .{ 0xfe, 0xff, 0xff, 0xeb },
        else => .{ 0xfe, 0xff, 0xff, 0x0b },
    };
    instructions.apply(kind, &code, @bitCast(value), @bitCast(place), false, .little) catch return false;
    return true;
}

pub const Thunk = enum {
    /// Code for callers of both kinds, 20 bytes. Thumb code enters at the start, ARM code 4 bytes on.
    both,
    /// For processors that only have Thumb code, 12 bytes. With 16-bit instructions only in the
    /// second form, which has the address itself in it.
    thumb,
    thumb_small,

    pub fn of(target: *const std.Target) Thunk {
        if (!target.cpu.has(.arm, .noarm) and !target.cpu.has(.arm, .mclass)) return .both;
        return if (target.cpu.has(.arm, .thumb2)) .thumb else .thumb_small;
    }
    pub fn size(t: Thunk) usize {
        return if (t == .both) 20 else 12;
    }
    /// What a branch to it takes as its target.
    pub fn entry(t: Thunk, address: i64, from_thumb: bool) i64 {
        return if (t != .both or from_thumb) address | 1 else address + 4;
    }

    pub fn write(t: Thunk, code: []u8, address: u32, target: u32) void {
        switch (t) {
            .both => {
                writeHalves(code[0..4], &.{
                    0x4778, // bx pc
                    0x46c0, // nop
                });
                writeWords(code[4..20], &.{
                    0xe59f_c004, // ldr ip, [pc, #4]
                    0xe08c_c00f, // add ip, ip, pc
                    0xe12f_ff1c, // bx ip
                    target -% (address + 16),
                });
            },
            .thumb => {
                const x = target -% (address + 12);
                writeHalves(code[0..12], &.{
                    0xf240, 0x0c00, // movw ip, #0
                    0xf2c0, 0x0c00, // movt ip, #0
                    0x44fc, // add ip, pc
                    0x4760, // bx ip
                });
                instructions.apply(.thumb_movw, code[0..4], x, 0, false, .little) catch unreachable;
                instructions.apply(.thumb_movt, code[4..8], x, 0, false, .little) catch unreachable;
            },
            .thumb_small => {
                writeHalves(code[0..8], &.{
                    0xb403, // push {r0, r1}
                    0x4801, // ldr r0, [pc, #4]
                    0x9001, // str r0, [sp, #4]
                    0xbd01, // pop {r0, pc}
                });
                writeWords(code[8..12], &.{target});
            },
        }
    }
};

fn writeHalves(code: []u8, halves: []const u16) void {
    for (halves, 0..) |x, i| mem.writeInt(u16, code[i * 2 ..][0..2], x, .little);
}

fn writeWords(code: []u8, words: []const u32) void {
    for (words, 0..) |x, i| mem.writeInt(u32, code[i * 4 ..][0..4], x, .little);
}

pub const plt_preamble_size = 32;
pub const plt_entry_size = 16;

/// The first entry of `.plt`. `disp`: from it to `.got.plt`.
pub fn pltPreamble(disp: i64) [8]u32 {
    return .{
        0xe52d_e004, // str lr, [sp, #-4]!
        0xe59f_e004, // ldr lr, [pc, #4]
        0xe08f_e00e, // add lr, pc, lr
        0xe5be_f008, // ldr pc, [lr, #8]!
        @truncate(@as(u64, @bitCast(disp - 16))),
        0xe320_f000, // nop
        0xe320_f000,
        0xe320_f000,
    };
}

/// An entry of `.plt` or `.plt.got`. `disp`: from it to the function's slot.
pub fn pltEntry(disp: i64) [4]u32 {
    return .{
        0xe59f_c004, // ldr ip, [pc, #4]
        0xe08c_c00f, // add ip, ip, pc
        0xe59c_f000, // ldr pc, [ip]
        @truncate(@as(u64, @bitCast(disp - 12))),
    };
}

/// `e_flags` of the output: version 5 of the ABI and how floats are passed.
pub fn outputFlags(target: *const std.Target, relocatable: bool) u32 {
    if (relocatable) return ef_eabi5;
    return ef_eabi5 | @as(u32, if (target.abi.float() != .soft) ef_float_hard else ef_float_soft);
}

const ef_eabi_mask = 0xff00_0000;
const ef_eabi5 = 0x0500_0000;
const ef_float_soft = 0x200;
const ef_float_hard = 0x400;
const ef_be8 = 0x0080_0000;

/// Why a file with these `e_flags` does not fit, or null.
pub fn flagsProblem(target: *const std.Target, flags: u32) ?[]const u8 {
    const version = flags & ef_eabi_mask;
    if (version != ef_eabi5 and version != 0) return "it was made for an old version of the ARM ABI";
    if (flags & ef_be8 != 0) return "it has little-endian code with big-endian data";
    const hard = target.abi.float() != .soft;
    if (flags & ef_float_hard != 0 and !hard) return "it passes floats in registers, the target does not";
    if (flags & ef_float_soft != 0 and hard) return "it does not pass floats in registers, the target does";
    return null;
}

/// Sorts the table that finds the unwind information of a function, `.ARM.exidx`: pairs of words, each
/// a distance from itself. Input sections come in the order of the files, which is not the order of
/// the functions if a script or a prefix of section names moved some of them.
pub fn sortUnwindTable(gpa: Allocator, table: []u8, address: u32, order: std.lang.Endian) error{OutOfMemory}!void {
    const Entry = struct {
        function: u32,
        /// The address of the information if `is_address`, otherwise the information itself.
        info: u32,
        is_address: bool,

        fn lessThan(_: void, a: @This(), b: @This()) bool {
            return a.function < b.function;
        }
    };
    const entries = try gpa.alloc(Entry, table.len / 8);
    defer gpa.free(entries);
    for (entries, 0..) |*entry, i| {
        const place = address +% @as(u32, @intCast(i * 8));
        const first = mem.readInt(u32, table[i * 8 ..][0..4], order);
        const second = mem.readInt(u32, table[i * 8 + 4 ..][0..4], order);
        const is_address = second != cant_unwind and second >> 31 == 0;
        entry.* = .{
            .function = place +% distance(first),
            .info = if (is_address) place +% 4 +% distance(second) else second,
            .is_address = is_address,
        };
    }
    mem.sort(Entry, entries, {}, Entry.lessThan);
    for (entries, 0..) |entry, i| {
        const place = address +% @as(u32, @intCast(i * 8));
        mem.writeInt(u32, table[i * 8 ..][0..4], (entry.function -% place) & 0x7fff_ffff, order);
        const second = if (entry.is_address) (entry.info -% (place +% 4)) & 0x7fff_ffff else entry.info;
        mem.writeInt(u32, table[i * 8 + 4 ..][0..4], second, order);
    }
}

const cant_unwind = 1;

fn distance(x: u32) u32 {
    return @bitCast(@as(i32, @bitCast(x << 1)) >> 1);
}

const testing = std.testing;

test "addends in place" {
    // ldr r0, [pc, #-8]
    const ldr = [_]u8{ 0x08, 0x00, 0x1f, 0xe5 };
    try testing.expectEqual(-8, implicitAddend(.LDR_PC_G0, &ldr, 0).?);
    // ldr.w r0, [pc, #-4]; adr.w r0, #-4
    const ldr_w = [_]u8{ 0x5f, 0xf8, 0x04, 0x00 };
    try testing.expectEqual(-4, implicitAddend(.THM_PC12, &ldr_w, 0).?);
    const adr_w = [_]u8{ 0xaf, 0xf2, 0x04, 0x00 };
    try testing.expectEqual(-4, implicitAddend(.THM_ALU_PREL_11_0, &adr_w, 0).?);

    var word: [4]u8 = .{ 0xfe, 0xff, 0xff, 0xeb };
    for ([_]struct { elf.R_ARM, u32, i64 }{
        .{ .CALL, 0xebff_fffe, 0x100 },
        .{ .ABS32, 0, -20 },
        .{ .PREL31, 0x8000_0000, -20 },
        .{ .MOVT_ABS, 0xe340_0000, 24 },
        .{ .THM_CALL, 0xfffe_f7ff, 0x100 },
        .{ .THM_MOVW_ABS_NC, 0x0000_f240, 24 },
    }) |case| {
        const r_type, const before, const addend = case;
        mem.writeInt(u32, &word, before, .little);
        try writeAddend(r_type, &word, 0, addend);
        try testing.expectEqual(addend, implicitAddend(r_type, &word, 0).?);
    }
    mem.writeInt(u32, &word, 0xe340_0000, .little);
    try testing.expectError(error.Overflow, writeAddend(.MOVW_ABS_NC, &word, 0, 0x10000));
}

test "loads near the instruction" {
    const v: Values = .{ .S = 0x8100, .A = -4, .P = 0x8002, .GOT = 0, .got_entry = 0, .TP = 0, .DTP = 0, .size = 0 };
    var code = [_]u8{ 0x5f, 0xf8, 0x04, 0x00 };
    try apply(.THM_PC12, v, &code, 0, false);
    try testing.expectEqual([_]u8{ 0xdf, 0xf8, 0xfc, 0x00 }, code);
    var far = v;
    far.S = 0x9100;
    try testing.expectError(error.Overflow, apply(.THM_PC12, far, &code, 0, false));
}

test "which branches need a thunk" {
    try testing.expect(reaches(.CALL, 0x9001 - 8, 0x8000));
    try testing.expect(!reaches(.JUMP24, 0x9001 - 8, 0x8000));
    try testing.expect(!reaches(.CALL, 0x300_0000, 0x8000));
    try testing.expect(reaches(.THM_CALL, 0x9000 - 4, 0x8000));
    try testing.expect(!reaches(.THM_JUMP24, 0x9000 - 4, 0x8000));
    try testing.expect(reaches(.THM_JUMP24, 0x9001 - 4, 0x8000));
    try testing.expect(!reaches(.THM_JUMP19, 0x20_0001, 0x8000));
    try testing.expect(reaches(.ABS32, 0, 0x8000));
}

test "thunks" {
    var code: [20]u8 = undefined;
    Thunk.both.write(&code, 0x8000, 0x200_0001);
    try testing.expectEqual(0x200_0001 - 0x8010, mem.readInt(u32, code[16..20], .little));
    try testing.expectEqual(0x8001, Thunk.both.entry(0x8000, true));
    try testing.expectEqual(0x8004, Thunk.both.entry(0x8000, false));

    Thunk.thumb.write(&code, 0x8000, 0x200_0001);
    const low: u32 = @as(u16, @truncate(@as(u64, @bitCast(implicitAddend(.THM_MOVW_ABS_NC, &code, 0).?))));
    const high: u32 = @as(u16, @truncate(@as(u64, @bitCast(implicitAddend(.THM_MOVT_ABS, &code, 4).?))));
    try testing.expectEqual(0x200_0001 - 0x800c, (high << 16) | low);

    Thunk.thumb_small.write(&code, 0x8000, 0x200_0001);
    try testing.expectEqual(0x200_0001, mem.readInt(u32, code[8..12], .little));
}

test "plt" {
    const entry = pltEntry(0x1000);
    // The processor is 8 bytes ahead: at the second instruction.
    try testing.expectEqual(0x1000 - 12, entry[3]);
    try testing.expectEqual(0x1000 - 16, pltPreamble(0x1000)[4]);
}

test "unwind table" {
    var table: [16]u8 = undefined;
    // At 0x9000: the function at 0x8100 with information at 0xa000, and the one at 0x8000 without.
    mem.writeInt(u32, table[0..4], (0x8100 -% @as(u32, 0x9000)) & 0x7fff_ffff, .little);
    mem.writeInt(u32, table[4..8], 0xa000 - 0x9004, .little);
    mem.writeInt(u32, table[8..12], (0x8000 -% @as(u32, 0x9008)) & 0x7fff_ffff, .little);
    mem.writeInt(u32, table[12..16], cant_unwind, .little);
    try sortUnwindTable(testing.allocator, &table, 0x9000, .little);
    try testing.expectEqual((0x8000 -% @as(u32, 0x9000)) & 0x7fff_ffff, mem.readInt(u32, table[0..4], .little));
    try testing.expectEqual(cant_unwind, mem.readInt(u32, table[4..8], .little));
    try testing.expectEqual((0x8100 -% @as(u32, 0x9008)) & 0x7fff_ffff, mem.readInt(u32, table[8..12], .little));
    try testing.expectEqual(0xa000 - 0x900c, mem.readInt(u32, table[12..16], .little));
    // Sorted already, and in the other order of bytes.
    const same = table;
    for (0..4) |k| mem.reverse(u8, table[4 * k ..][0..4]);
    try sortUnwindTable(testing.allocator, &table, 0x9000, .big);
    for (0..4) |k| mem.reverse(u8, table[4 * k ..][0..4]);
    try testing.expectEqualSlices(u8, &same, &table);
}

const class32 = @import("class32.sig");
const elf = std.elf;
const instructions = @import("../arm.sig");
const math = std.math;
const mem = std.mem;
const std = @import("std");
const Allocator = mem.Allocator;
