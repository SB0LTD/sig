//! RISC-V parts of the ELF linker, for 32 bits too, that are not in `Atom.sig`: `R_RISCV_ALIGN`, relocations of
//! hand-written and compressed code, and procedure linkage tables.

pub const Scan = enum { unknown, none, absolute, pc_relative, got, plt, initial_exec, general_dynamic, descriptor };

pub fn scan(r_type: elf.R_RISCV) Scan {
    return switch (r_type) {
        // Relaxation is optional. `alignCode` handles `ALIGN`.
        .RELAX, .ALIGN => .none,
        .BRANCH, .JAL, .RVC_BRANCH, .RVC_JUMP, .CALL, .PLT32 => .plt,
        .@"32_PCREL" => .pc_relative,
        .GOT32_PCREL => .got,
        .TLS_GOT_HI20 => .initial_exec,
        .TLS_GD_HI20 => .general_dynamic,
        .TLSDESC_HI20 => .descriptor,
        // They name the instruction with `TLSDESC_HI20`.
        .TLSDESC_LOAD_LO12, .TLSDESC_ADD_LO12, .TLSDESC_CALL => .none,
        .ADD8,
        .ADD16,
        .ADD64,
        .SUB8,
        .SUB16,
        .SUB64,
        .SUB6,
        .SET6,
        .SET8,
        .SET16,
        .SET32,
        => .none,
        else => .unknown,
    };
}

pub const Values = struct {
    /// S + A
    absolute: i64,
    /// S + A - P
    relative: i64,
    /// Offset of the GOT entry that the relocation uses, plus A.
    got_relative: i64,
};

/// Applies a relocation for which `scan` does not return `unknown`, except for `TLSDESC`.
pub fn apply(r_type: elf.R_RISCV, v: Values, code: []u8) error{ Overflow, UnexpectedRemainder }!void {
    switch (r_type) {
        .RELAX, .ALIGN => {},
        .CALL => {
            const disp = try hiLo(v.relative);
            util.writeInstU(code[0..4], disp);
            util.writeInstI(code[4..8], disp);
        },
        .JAL => util.writeInstJ(code[0..4], @bitCast(@as(i32, try branch(i21, v.relative)))),
        .BRANCH => util.writeInstB(code[0..4], @bitCast(@as(i32, try branch(i13, v.relative)))),
        .RVC_JUMP => {
            const x: u12 = @bitCast(try branch(i12, v.relative));
            const inst = mem.readInt(u16, code[0..2], .little) & 0xe003;
            mem.writeInt(u16, code[0..2], inst |
                bit(x, 11, 12) | bit(x, 4, 11) | bit(x, 9, 10) | bit(x, 8, 9) | bit(x, 10, 8) |
                bit(x, 6, 7) | bit(x, 7, 6) | bit(x, 3, 5) | bit(x, 2, 4) | bit(x, 1, 3) | bit(x, 5, 2), .little);
        },
        .RVC_BRANCH => {
            const x: u12 = @bitCast(@as(i12, try branch(i9, v.relative)));
            const inst = mem.readInt(u16, code[0..2], .little) & 0xe383;
            mem.writeInt(u16, code[0..2], inst |
                bit(x, 8, 12) | bit(x, 4, 11) | bit(x, 3, 10) | bit(x, 7, 6) | bit(x, 6, 5) |
                bit(x, 2, 4) | bit(x, 1, 3) | bit(x, 5, 2), .little);
        },
        .@"32_PCREL", .PLT32 => mem.writeInt(i32, code[0..4], try cast(i32, v.relative), .little),
        .GOT32_PCREL => mem.writeInt(i32, code[0..4], try cast(i32, v.got_relative), .little),
        .TLS_GOT_HI20, .TLS_GD_HI20 => util.writeInstU(code[0..4], try hiLo(v.got_relative)),

        .ADD8 => util.writeAddend(i8, .add, code[0..1], v.absolute),
        .ADD16 => util.writeAddend(i16, .add, code[0..2], v.absolute),
        .ADD32 => util.writeAddend(i32, .add, code[0..4], v.absolute),
        .ADD64 => util.writeAddend(i64, .add, code[0..8], v.absolute),
        .SUB8 => util.writeAddend(i8, .sub, code[0..1], v.absolute),
        .SUB16 => util.writeAddend(i16, .sub, code[0..2], v.absolute),
        .SUB32 => util.writeAddend(i32, .sub, code[0..4], v.absolute),
        .SUB64 => util.writeAddend(i64, .sub, code[0..8], v.absolute),
        .SET6 => util.writeSetSub6(.set, code[0..1], v.absolute),
        .SUB6 => util.writeSetSub6(.sub, code[0..1], v.absolute),
        .SET8 => mem.writeInt(i8, code[0..1], @truncate(v.absolute), .little),
        .SET16 => mem.writeInt(i16, code[0..2], @truncate(v.absolute), .little),
        .SET32 => mem.writeInt(i32, code[0..4], @truncate(v.absolute), .little),
        else => unreachable,
    }
}

/// The four instructions that get the address of a thread-local variable from its descriptor.
/// `disp`: the distance from the first one to the descriptor.
pub fn applyDescriptor(r_type: elf.R_RISCV, disp: i64, code: *[4]u8) error{Overflow}!void {
    const value = try hiLo(disp);
    switch (r_type) {
        .TLSDESC_HI20 => util.writeInstU(code, value),
        .TLSDESC_LOAD_LO12, .TLSDESC_ADD_LO12 => util.writeInstI(code, value),
        .TLSDESC_CALL => {},
        else => unreachable,
    }
}

/// The same instructions when the variable has a fixed distance from the thread pointer.
pub fn relaxDescriptor(r_type: elf.R_RISCV, tp_relative: i64, code: *[4]u8) error{Overflow}!void {
    const value = try hiLo(tp_relative);
    mem.writeInt(u32, code, switch (r_type) {
        .TLSDESC_HI20, .TLSDESC_LOAD_LO12 => nop,
        .TLSDESC_ADD_LO12 => uType(0x37, a0, value), // lui a0, %tprel_hi(x)
        .TLSDESC_CALL => iType(0x13, 0, a0, a0, value), // addi a0, a0, %tprel_lo(x)
        else => unreachable,
    }, .little);
}

fn cast(comptime T: type, value: i64) error{Overflow}!T {
    return math.cast(T, value) orelse error.Overflow;
}

/// The value for a pair of instructions with 20 high bits and 12 signed low bits.
fn hiLo(value: i64) error{Overflow}!u32 {
    _ = try cast(i32, value + 0x800);
    return @bitCast(try cast(i32, value));
}

fn branch(comptime T: type, value: i64) error{ Overflow, UnexpectedRemainder }!T {
    if (value & 1 != 0) return error.UnexpectedRemainder;
    return cast(T, value);
}

/// Bit `from` of `value` moved to bit `to`.
fn bit(value: u12, comptime from: u4, comptime to: u4) u16 {
    return @as(u16, @truncate((value >> from) & 1)) << to;
}

/// Whether the relocation starts an address that a `PCREL_LO12` relocation refers to.
pub fn isHi20(r_type: elf.R_RISCV) bool {
    return switch (r_type) {
        .PCREL_HI20, .GOT_HI20, .TLS_GOT_HI20, .TLS_GD_HI20, .TLSDESC_HI20 => true,
        else => false,
    };
}

/// The assembler fills up to the largest possible gap before aligned code and leaves an
/// `R_RISCV_ALIGN` relocation there; the linker has to remove what is too much. The section itself
/// has at least that alignment, so the result depends on nothing outside of the section.
/// Moves relocations and symbols; `removePadding` later does the same to the contents.
pub fn alignCode(elf_file: *Elf) !void {
    const gpa = elf_file.base.comp.gpa;
    var removals: std.ArrayList(Removal) = .empty;
    defer removals.deinit(gpa);

    // Where the removals of an input section are in `removals`.
    var ranges: std.array_hash_map.Auto(u32, struct { start: usize, end: usize }) = .empty;
    defer ranges.deinit(gpa);

    for (elf_file.objects.items) |file_index| {
        const object = elf_file.file(file_index).?.object;
        removals.clearRetainingCapacity();
        ranges.clearRetainingCapacity();

        for (object.atoms_indexes.items) |atom_index| {
            const atom = object.atom(atom_index) orelse continue;
            const extras = atom.extra(elf_file);
            const start = removals.items.len;
            var removed: u64 = 0;
            for (object.relocs.items[extras.rel_index..][0..extras.rel_count]) |*rel| {
                const old_offset = rel.offset;
                rel.offset -= removed;
                if (rel.info.type != @backingInt(elf.R_RISCV.ALIGN)) continue;
                const excess = excessPadding(rel.*) orelse return elf_file.failFile(
                    file_index,
                    "section {s}: corrupt alignment at offset 0x{x}",
                    .{ atom.name(elf_file), old_offset },
                );
                const alignment = alignmentOf(rel.*);
                if (atom.alignment.toByteUnits().? < alignment) return elf_file.failFile(
                    file_index,
                    "section {s}: code is aligned to {d} bytes in a section with a smaller alignment",
                    .{ atom.name(elf_file), alignment },
                );
                if (excess == 0) continue;
                removed += excess;
                // The bytes at the end of the padding go away.
                try removals.append(gpa, .{
                    .offset = old_offset + @as(u64, @intCast(rel.addend)),
                    .total = removed,
                });
            }
            if (removed == 0) continue;
            atom.size -= removed;
            try ranges.put(gpa, atom_index, .{ .start = start, .end = removals.items.len });
        }
        if (ranges.count() == 0) continue;

        for (object.symbols.items) |*sym| {
            if (sym.ref.file != file_index) continue;
            const range = ranges.get(sym.ref.index) orelse continue;
            const list = removals.items[range.start..range.end];
            const esym = &object.symtab.items[sym.esym_index];
            if (esym.info.type == .SECTION) continue;
            const start: u64 = @intCast(sym.value);
            const end = start + esym.size;
            const new_start = start - removedBefore(list, start);
            esym.size = end - removedBefore(list, end) - new_start;
            sym.value = @intCast(new_start);
        }
    }
}

const Removal = struct {
    /// Old offset of the first byte after the padding.
    offset: u64,
    /// Bytes removed up to here.
    total: u64,
};

fn removedBefore(removals: []const Removal, offset: u64) u64 {
    var low: usize = 0;
    var high = removals.len;
    while (low < high) {
        const middle = (low + high) / 2;
        if (removals[middle].offset <= offset) low = middle + 1 else high = middle;
    }
    return if (low == 0) 0 else removals[low - 1].total;
}

fn alignmentOf(rel: elf.Elf64.Rela) u64 {
    return math.ceilPowerOfTwoAssert(u64, @as(u64, @intCast(rel.addend)) + 1);
}

/// `rel.offset` is the final offset. Returns null if the padding is too small.
fn excessPadding(rel: elf.Elf64.Rela) ?u64 {
    if (rel.addend < 0 or rel.addend > 1 << 30) return null;
    const padding: u64 = @intCast(rel.addend);
    const needed = mem.alignForward(u64, rel.offset, alignmentOf(rel)) - rel.offset;
    return math.sub(u64, padding, needed) catch null;
}

/// Removes the padding from the contents of a section that `alignCode` changed. Returns the new
/// contents, which are at the start of `code`.
pub fn removePadding(relocs: []const elf.Elf64.Rela, code: []u8) []u8 {
    var from: usize = 0;
    var to: usize = 0;
    for (relocs) |rel| {
        if (rel.info.type != @backingInt(elf.R_RISCV.ALIGN)) continue;
        const excess: usize = @intCast(excessPadding(rel).?);
        const kept_padding = @as(usize, @intCast(rel.addend)) - excess;
        const len = @as(usize, @intCast(rel.offset)) - to;
        @memmove(code[to..][0..len], code[from..][0..len]);
        from += len + kept_padding + excess;
        to += len;
        writeNops(code[to..][0..kept_padding]);
        to += kept_padding;
    }
    const rest = code.len - from;
    @memmove(code[to..][0..rest], code[from..][0..rest]);
    return code[0 .. to + rest];
}

fn writeNops(code: []u8) void {
    var i: usize = 0;
    while (i + 4 <= code.len) : (i += 4) mem.writeInt(u32, code[i..][0..4], nop, .little);
    if (i + 2 <= code.len) mem.writeInt(u16, code[i..][0..2], 0x0001, .little);
}

const nop: u32 = 0x00000013;
const t0 = 5;
const t1 = 6;
const t2 = 7;
const t3 = 28;
const a0 = 10;

fn uType(opcode: u32, rd: u32, hi_lo: u32) u32 {
    return ((hi_lo +% 0x800) & 0xfffff000) | (rd << 7) | opcode;
}

fn iType(opcode: u32, funct3: u32, rd: u32, rs1: u32, imm: u32) u32 {
    return ((imm & 0xfff) << 20) | (rs1 << 15) | (funct3 << 12) | (rd << 7) | opcode;
}

pub const plt_preamble_size = 32;
pub const plt_entry_size = 16;

/// The first entry of `.plt`, which calls the lazy binding of the dynamic linker. `disp` is the
/// distance to `.got.plt`. `small`: 32 bits.
pub fn pltPreamble(disp: i64, small: bool) error{Overflow}![8]u32 {
    const value = try hiLo(disp);
    const ld: u32 = if (small) 2 else 3;
    return .{
        uType(0x17, t2, value), // auipc t2, %pcrel_hi(.got.plt)
        0x40000033 | (t3 << 20) | (t1 << 15) | (t1 << 7), // sub t1, t1, t3
        iType(0x03, ld, t3, t2, value), // ld t3, %pcrel_lo(.got.plt)(t2)
        iType(0x13, 0, t1, t1, @bitCast(@as(i32, -(plt_preamble_size + 12)))), // addi t1, t1, -44
        iType(0x13, 0, t0, t2, value), // addi t0, t2, %pcrel_lo(.got.plt)
        iType(0x13, 5, t1, t1, if (small) 2 else 1), // srli t1, t1, 1
        iType(0x03, ld, t0, t0, if (small) 4 else 8), // ld t0, 8(t0)
        iType(0x67, 0, 0, t3, 0), // jr t3
    };
}

/// An entry of `.plt` or `.plt.got`. `disp` is the distance to its GOT entry.
pub fn pltEntry(disp: i64, small: bool) error{Overflow}![4]u32 {
    const value = try hiLo(disp);
    return .{
        uType(0x17, t3, value), // auipc t3, %pcrel_hi(entry)
        iType(0x03, if (small) 2 else 3, t3, t3, value), // ld t3, %pcrel_lo(entry)(t3)
        iType(0x67, 0, t1, t3, 0), // jalr t1, t3
        nop,
    };
}

test "padding" {
    const rela = struct {
        fn rela(offset: u64, addend: i64) elf.Elf64.Rela {
            return .{ .offset = offset, .info = .{ .type = @backingInt(elf.R_RISCV.ALIGN), .sym = 0 }, .addend = addend };
        }
    }.rela;
    const expectEqual = std.testing.expectEqual;
    try expectEqual(@as(?u64, 0), excessPadding(rela(4, 12)));
    try expectEqual(@as(?u64, 12), excessPadding(rela(16, 12)));
    try expectEqual(@as(?u64, 8), excessPadding(rela(12, 12)));
    try expectEqual(@as(?u64, 4), excessPadding(rela(6, 6)));

    // Eight bytes, padding of 12 for an alignment of 16 (needs 8), four bytes.
    var code: [24]u8 = @splat(0xaa);
    @memset(code[8..20], 0);
    const result = removePadding(&.{rela(8, 12)}, &code);
    try expectEqual(@as(usize, 20), result.len);
    try expectEqual(@as(u32, nop), mem.readInt(u32, result[8..12], .little));
    try expectEqual(@as(u32, nop), mem.readInt(u32, result[12..16], .little));
    try expectEqual(@as(u32, 0xaaaaaaaa), mem.readInt(u32, result[16..20], .little));

    const removals = [_]Removal{ .{ .offset = 20, .total = 4 }, .{ .offset = 40, .total = 10 } };
    try expectEqual(@as(u64, 0), removedBefore(&removals, 19));
    try expectEqual(@as(u64, 4), removedBefore(&removals, 20));
    try expectEqual(@as(u64, 10), removedBefore(&removals, 100));
}

test "branches" {
    const expectEqual = std.testing.expectEqual;
    var code: [4]u8 = undefined;
    // c.j .-2
    mem.writeInt(u16, code[0..2], 0xa001, .little);
    try apply(.RVC_JUMP, .{ .absolute = 0, .relative = -2, .got_relative = 0 }, &code);
    try expectEqual(@as(u16, 0xbffd), mem.readInt(u16, code[0..2], .little));
    // c.beqz s0, .+4
    mem.writeInt(u16, code[0..2], 0xc001, .little);
    try apply(.RVC_BRANCH, .{ .absolute = 0, .relative = 4, .got_relative = 0 }, &code);
    try expectEqual(@as(u16, 0xc011), mem.readInt(u16, code[0..2], .little));
    try std.testing.expectError(error.Overflow, apply(.RVC_BRANCH, .{ .absolute = 0, .relative = 512, .got_relative = 0 }, &code));
}

test "descriptor" {
    var code: [4]u8 = undefined;
    try relaxDescriptor(.TLSDESC_ADD_LO12, 0x1804, &code);
    // lui a0, 0x2; addi a0, a0, -0x7fc
    try std.testing.expectEqual(@as(u32, 0x00002537), mem.readInt(u32, &code, .little));
    try relaxDescriptor(.TLSDESC_CALL, 0x1804, &code);
    try std.testing.expectEqual(@as(u32, 0x80450513), mem.readInt(u32, &code, .little));
}

test "plt" {
    // auipc t3, 0x1; ld t3, 16(t3); jalr t1, t3; nop
    try std.testing.expectEqual([4]u32{ 0x00001e17, 0x010e3e03, 0x000e0367, 0x00000013 }, try pltEntry(0x1010, false));
    // With lw instead.
    try std.testing.expectEqual([4]u32{ 0x00001e17, 0x010e2e03, 0x000e0367, 0x00000013 }, try pltEntry(0x1010, true));
    // lw t3, 0(t2); srli t1, t1, 2; lw t0, 4(t0)
    const first = try pltPreamble(0x1000, true);
    try std.testing.expectEqual(@as(u32, 0x0003ae03), first[2]);
    try std.testing.expectEqual(@as(u32, 0x00235313), first[5]);
    try std.testing.expectEqual(@as(u32, 0x0042a283), first[6]);
}

const std = @import("std");
const elf = std.elf;
const math = std.math;
const mem = std.mem;

const Elf = @import("../Elf.sig");
const util = @import("../riscv.sig");
