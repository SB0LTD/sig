//! RISC-V in `Elf2`. Its relocations depend on each other: the lower half of a distance names the
//! instruction with the upper one, a difference of two addresses takes two relocations of the same
//! place, and code has more padding than it needs, for a linker that makes it shorter. `complete`
//! and `Padding` turn all of that into relocations that stand for themselves.

/// What is written, from a value that `Elf2` computes.
pub const Field = enum(u4) {
    /// The upper 20 bits, rounded for lower ones with a sign, and those in both kinds of instructions.
    u,
    i,
    s,
    /// `auipc` and `jalr`
    call,
    jal,
    branch,
    rvc_jump,
    rvc_branch,
    w8,
    w16,
    w32,
    w64,
    /// The lower 6 bits of a byte.
    low6,
    /// As many bytes as there are.
    uleb,
};

/// `order`: of the data; instructions have only one.
pub fn write(field: Field, value: i64, code: []u8, is_64: bool, order: std.lang.Endian) error{ RelocationOverflow, RelocationMisaligned }!void {
    // Addresses of 32 bits are taken modulo 2^32.
    const x: i64 = if (is_64) value else @as(i32, @truncate(value));
    const bits: u32 = @truncate(@as(u64, @bitCast(x)));
    switch (field) {
        .u, .call => if (is_64 and math.cast(i32, x +| 0x800) == null) return error.RelocationOverflow,
        else => {},
    }
    switch (field) {
        .u => util.writeInstU(code[0..4], bits),
        .i => util.writeInstI(code[0..4], bits),
        .s => util.writeInstS(code[0..4], bits),
        .call => {
            util.writeInstU(code[0..4], bits);
            util.writeInstI(code[4..8], bits);
        },
        .jal, .branch, .rvc_jump, .rvc_branch => more.apply(switch (field) {
            .jal => .JAL,
            .branch => .BRANCH,
            .rvc_jump => .RVC_JUMP,
            else => .RVC_BRANCH,
        }, .{ .absolute = 0, .relative = x, .got_relative = 0 }, code) catch |err| switch (err) {
            error.Overflow => return error.RelocationOverflow,
            error.UnexpectedRemainder => return error.RelocationMisaligned,
        },
        .w8 => code[0] = @truncate(bits),
        .w16 => mem.writeInt(u16, code[0..2], @truncate(bits), order),
        .w32 => mem.writeInt(u32, code[0..4], bits, order),
        .w64 => mem.writeInt(i64, code[0..8], value, order),
        .low6 => code[0] = (code[0] & 0xc0) | @as(u6, @truncate(bits)),
        .uleb => {
            var rest: u64 = math.cast(u64, value) orelse return error.RelocationOverflow;
            for (code) |*byte| {
                const has_more = byte.* & 0x80;
                byte.* = has_more | @as(u7, @truncate(rest));
                rest >>= 7;
                if (has_more == 0) break;
            }
            if (rest != 0) return error.RelocationOverflow;
        },
    }
}

/// One of the instructions that ask a descriptor, in a program that knows the distance `value` from
/// the thread pointer. See `Reloc.Type.Riscv` for the fields.
pub fn writeFixedDescriptor(field: Field, value: i64, code: *[4]u8) error{RelocationOverflow}!void {
    more.relaxDescriptor(switch (field) {
        .u => .TLSDESC_HI20,
        .i => .TLSDESC_LOAD_LO12,
        .s => .TLSDESC_ADD_LO12,
        .call => .TLSDESC_CALL,
        else => unreachable,
    }, value, code) catch return error.RelocationOverflow;
}

pub const Entry = struct {
    kind: R,
    /// Zero for none.
    symbol: u32,
    /// From the start of the section.
    at: u64,
    addend: i64,

    form: Form = .usual,

    pub const Form = union(enum) {
        usual,
        /// It says nothing to this linker.
        skip,
        /// The addend is what to write.
        constant: Field,
        /// The distance to the symbol.
        relative: Field,
        /// The lower half of what `kind` says, for the instruction that many bytes before.
        low: struct { field: Field, back: i64 },
        /// `kind` is one of the three that follow `TLSDESC_HI20`, likewise.
        descriptor: struct { back: i64 },
    };
};

/// Those of LoongArch that come in pairs have the same meanings.
pub fn fromLoongarch(kind: std.elf.R_LARCH) R {
    return switch (kind) {
        .NONE, .RELAX, .ALIGN => .NONE,
        .ADD6 => .SET6,
        .ADD8 => .ADD8,
        .ADD16 => .ADD16,
        .ADD32 => .ADD32,
        .ADD64 => .ADD64,
        .ADD_ULEB128 => .SET_ULEB128,
        .SUB6 => .SUB6,
        .SUB8 => .SUB8,
        .SUB16 => .SUB16,
        .SUB32 => .SUB32,
        .SUB64 => .SUB64,
        .SUB_ULEB128 => .SUB_ULEB128,
        // One that stands for itself.
        else => .@"32",
    };
}

/// Where a symbol of the input is.
pub const Definition = struct { section: u32 = 0, value: u64 = 0 };

pub const Failure = struct { at: u64, message: []const u8 };

/// `entries` are the relocations of `section`. `definitions` starts with symbol 1.
pub fn complete(
    gpa: Allocator,
    entries: []Entry,
    definitions: []const Definition,
    section: u32,
) Allocator.Error!?Failure {
    var uppers: std.array_hash_map.Auto(u64, u32) = .empty;
    defer uppers.deinit(gpa);
    for (entries, 0..) |entry, n| if (more.isHi20(entry.kind)) try uppers.put(gpa, entry.at, @intCast(n));

    var n: usize = 0;
    while (n < entries.len) : (n += 1) {
        const entry = &entries[n];
        switch (entry.kind) {
            .NONE, .RELAX, .ALIGN, .TPREL_ADD => entry.form = .skip,
            .PCREL_LO12_I, .PCREL_LO12_S => {
                const label = find(definitions, entry.symbol);
                const upper = &entries[(if (label.section == section) uppers.get(label.value) else null) orelse
                    return .{ .at = entry.at, .message = "the lower half of a distance has no upper half" }];
                if (upper.kind == .TLSDESC_HI20) return .{ .at = entry.at, .message = "a descriptor has another lower half" };
                entry.form = .{ .low = .{
                    .field = if (entry.kind == .PCREL_LO12_I) .i else .s,
                    .back = @bitCast(entry.at -% upper.at),
                } };
                entry.kind = upper.kind;
                entry.symbol = upper.symbol;
                entry.addend = upper.addend;
            },
            .TLSDESC_LOAD_LO12, .TLSDESC_ADD_LO12, .TLSDESC_CALL => {
                const label = find(definitions, entry.symbol);
                const upper = &entries[(if (label.section == section) uppers.get(label.value) else null) orelse
                    return .{ .at = entry.at, .message = "a use of a descriptor has no address of it" }];
                if (upper.kind != .TLSDESC_HI20) return .{ .at = entry.at, .message = "a use of a descriptor names another address" };
                entry.form = .{ .descriptor = .{ .back = @bitCast(entry.at -% upper.at) } };
                entry.symbol = upper.symbol;
                entry.addend = upper.addend;
            },
            .ADD8, .ADD16, .ADD32, .ADD64, .SET6, .SET8, .SET16, .SET32, .SET_ULEB128, .SUB6, .SUB8, .SUB16, .SUB32, .SUB64, .SUB_ULEB128 => {
                if (n + 1 == entries.len or entries[n + 1].at != entry.at)
                    return .{ .at = entry.at, .message = "a sum has only one part" };
                const second = &entries[n + 1];
                const swapped = part(entry.kind).? == .minus;
                const plus = if (swapped) second.* else entry.*;
                const minus = if (swapped) entry.* else second.*;
                if (part(plus.kind) != .plus or part(minus.kind) != .minus or fieldOf(plus.kind) != fieldOf(minus.kind))
                    return .{ .at = entry.at, .message = "the parts of a sum do not match" };
                second.form = .skip;
                n += 1;
                const field = fieldOf(plus.kind);
                const to = find(definitions, plus.symbol);
                const from = find(definitions, minus.symbol);
                const distance = plus.addend -% minus.addend -% @as(i64, @bitCast(from.value));
                if (to.section != 0 and to.section == from.section) {
                    entry.addend = distance +% @as(i64, @bitCast(to.value));
                    entry.form = .{ .constant = field };
                } else if (from.section == section and field != .low6 and field != .uleb) {
                    entry.symbol = plus.symbol;
                    entry.addend = distance +% @as(i64, @bitCast(entry.at));
                    entry.form = .{ .relative = field };
                } else return .{ .at = entry.at, .message = "the difference of symbols in two other sections is not supported" };
            },
            else => {},
        }
    }
    return null;
}

fn find(definitions: []const Definition, symbol: u32) Definition {
    return if (symbol == 0 or symbol > definitions.len) .{} else definitions[symbol - 1];
}

fn part(kind: R) ?enum { plus, minus } {
    return switch (kind) {
        .ADD8, .ADD16, .ADD32, .ADD64, .SET6, .SET8, .SET16, .SET32, .SET_ULEB128 => .plus,
        .SUB6, .SUB8, .SUB16, .SUB32, .SUB64, .SUB_ULEB128 => .minus,
        else => null,
    };
}

fn fieldOf(kind: R) Field {
    return switch (kind) {
        .SET6, .SUB6 => .low6,
        .ADD8, .SET8, .SUB8 => .w8,
        .ADD16, .SET16, .SUB16 => .w16,
        .ADD32, .SET32, .SUB32 => .w32,
        .ADD64, .SUB64 => .w64,
        .SET_ULEB128, .SUB_ULEB128 => .uleb,
        else => unreachable, // see `part`
    };
}

/// The padding in the code of one section. The assembler leaves as much as aligned code may need,
/// and `R_RISCV_ALIGN`; the linker removes what is too much. The section has at least that alignment
/// itself, so the result does not depend on where it goes.
pub const Padding = struct {
    list: std.ArrayList(Item) = .empty,
    /// All that goes away.
    removed: u64 = 0,
    /// Of the section.
    alignment: u64 = 1,
    /// An instruction of four bytes that does nothing.
    nop: u32 = 0x0000_0013,

    const Item = struct {
        /// Where it was.
        at: u64,
        kept: u64,
        gone: u64,
        /// Removed up to its end.
        total: u64,
    };

    pub fn deinit(padding: *Padding, gpa: Allocator) void {
        padding.list.deinit(gpa);
        padding.* = undefined;
    }

    /// In the order of the offsets. Where more than `max` bytes are needed, the code stays unaligned.
    pub fn add(padding: *Padding, gpa: Allocator, at: u64, size: i64, max: u64) (Allocator.Error || error{InvalidAlignment})!void {
        if (size < 0 or size > 1 << 30) return error.InvalidAlignment;
        if (padding.list.items.len != 0) {
            const last = &padding.list.items[padding.list.items.len - 1];
            if (at < last.at + last.kept + last.gone) return error.InvalidAlignment;
        }
        const total: u64 = @intCast(size);
        const alignment = math.ceilPowerOfTwoAssert(u64, total + 1);
        const new = at - padding.removed;
        const needed = mem.alignForward(u64, new, alignment) - new;
        if (needed > total) return error.InvalidAlignment;
        const kept = if (needed > max) 0 else needed;
        padding.removed += total - kept;
        padding.alignment = @max(padding.alignment, alignment);
        try padding.list.append(gpa, .{ .at = at, .kept = kept, .gone = total - kept, .total = padding.removed });
    }

    /// Where something is that was at `offset`.
    pub fn move(padding: *const Padding, offset: u64) u64 {
        var low: usize = 0;
        var high = padding.list.items.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (padding.list.items[middle].at < offset) low = middle + 1 else high = middle;
        }
        if (low == 0) return offset;
        const item = padding.list.items[low - 1];
        // Something in the middle of the padding.
        if (offset < item.at + item.kept + item.gone)
            return @min(offset, item.at + item.kept) - (item.total - item.gone);
        return offset - item.total;
    }

    /// `new` has room for exactly what is left of `old`.
    pub fn copy(padding: *const Padding, old: []const u8, new: []u8) void {
        var from: usize = 0;
        var to: usize = 0;
        for (padding.list.items) |item| {
            const len = @as(usize, @intCast(item.at)) - from;
            @memcpy(new[to..][0..len], old[from..][0..len]);
            to += len;
            var left: usize = @intCast(item.kept);
            // Two bytes are only left where the code has compressed instructions.
            if (left % 4 != 0) {
                mem.writeInt(u16, new[to..][0..2], 0x0001, .little);
                to += 2;
                left -= 2;
            }
            while (left != 0) : (left -= 4) {
                mem.writeInt(u32, new[to..][0..4], padding.nop, .little);
                to += 4;
            }
            from = @intCast(item.at + item.kept + item.gone);
        }
        @memcpy(new[to..], old[from..]);
    }
};

test Padding {
    const gpa = std.testing.allocator;
    var padding: Padding = .{};
    defer padding.deinit(gpa);
    // Eight bytes of code, then 14 of padding for an alignment of 16, and six for one of 8.
    try padding.add(gpa, 8, 14, 14);
    try padding.add(gpa, 24, 6, 6);
    try std.testing.expectEqual(16, padding.alignment);
    // The second one starts at 24 - 6 = 18 and needs all six bytes.
    try std.testing.expectEqual(6, padding.removed);
    try std.testing.expectEqual(8, padding.move(8));
    try std.testing.expectEqual(16, padding.move(22));
    try std.testing.expectEqual(24, padding.move(30));
    try std.testing.expectError(error.InvalidAlignment, padding.add(gpa, 28, 6, 6));
    var old: [32]u8 = @splat(0xaa);
    var new: [26]u8 = @splat(0);
    padding.copy(&old, &new);
    try std.testing.expectEqualSlices(u8, &.{ 0x13, 0, 0, 0, 0x13, 0, 0, 0, 0xaa, 0xaa, 0x01, 0, 0x13, 0, 0, 0, 0xaa, 0xaa }, new[8..]);
}

test complete {
    const definitions = [_]Definition{
        .{ .section = 1, .value = 0x10 },
        .{ .section = 1, .value = 0x30 },
        .{ .section = 2, .value = 4 },
        .{},
    };
    var entries = [_]Entry{
        .{ .kind = .GOT_HI20, .symbol = 4, .at = 0x10, .addend = 0 },
        .{ .kind = .RELAX, .symbol = 0, .at = 0x10, .addend = 0 },
        .{ .kind = .PCREL_LO12_I, .symbol = 1, .at = 0x18, .addend = 0 },
        .{ .kind = .ADD32, .symbol = 2, .at = 0x20, .addend = 1 },
        .{ .kind = .SUB32, .symbol = 1, .at = 0x20, .addend = 0 },
        .{ .kind = .ADD32, .symbol = 3, .at = 0x24, .addend = 0 },
        .{ .kind = .SUB32, .symbol = 1, .at = 0x24, .addend = 0 },
    };
    try std.testing.expectEqual(null, try complete(std.testing.allocator, &entries, &definitions, 1));
    try std.testing.expectEqual(R.GOT_HI20, entries[2].kind);
    try std.testing.expectEqual(4, entries[2].symbol);
    try std.testing.expectEqual(8, entries[2].form.low.back);
    try std.testing.expectEqual(0x21, entries[3].addend);
    try std.testing.expectEqual(Field.w32, entries[3].form.constant);
    try std.testing.expectEqual(0x14, entries[5].addend);
    try std.testing.expectEqual(Field.w32, entries[5].form.relative);
    // Neither symbol is in the section with the relocation.
    try std.testing.expect(try complete(std.testing.allocator, entries[5..], &definitions, 3) != null);
}

test write {
    var bytes: [2]u8 = .{ 0x80, 0x00 };
    try write(.uleb, 300, &bytes, true, .little);
    try std.testing.expectEqualSlices(u8, &.{ 0xac, 0x02 }, &bytes);
    try std.testing.expectError(error.RelocationOverflow, write(.uleb, 1 << 14, &bytes, true, .little));
    bytes[0] = 0x40;
    try write(.low6, 5, &bytes, true, .little);
    try std.testing.expectEqual(0x45, bytes[0]);
    // auipc a0, 0x2; the lower half is -0x7fc.
    var code: [4]u8 = .{ 0x17, 0x05, 0, 0 };
    try write(.u, 0x1804, &code, true, .big);
    try std.testing.expectEqual(0x0000_2517, mem.readInt(u32, &code, .little));
    try std.testing.expectError(error.RelocationOverflow, write(.u, 0x7fff_f800, &code, true, .big));
    try write(.u, 0xffff_f800, &code, false, .big);
    var word: [4]u8 = undefined;
    try write(.w32, 0x0102_0304, &word, false, .big);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, &word);
}

const std = @import("std");
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;
const R = std.elf.R_RISCV;
const util = @import("../riscv.sig");
pub const Eflags = util.Eflags;
pub const floatAbi = util.floatAbi;
const more = @import("../Elf/riscv64.sig");
pub const pltPreamble = more.pltPreamble;
pub const pltEntry = more.pltEntry;
