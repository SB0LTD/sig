//! `-mcmodel=large` and `-mcmodel=tiny` for ARM64 code that was made for the small model.
//!
//! large: `adrp x, sym` becomes a load of the whole address from the end of the function, and
//! what the page is completed with (`add`, `ldr`, `str` with `:lo12:`) adds nothing any more. A
//! branch goes to three words at the end of the function that jump through `x16`, which a linker
//! may use there too. tiny: `adrp` becomes `adr`, which does not need the program at a
//! multiple of 4 KB. The number of instructions stays the same, so labels, lines and unwind tables do.

const std = @import("std");
const link = @import("../../link.sig");
const Instruction = @import("encoding.sig").Instruction;

const Far = @This();

gpa: std.mem.Allocator,
lf: *link.File,
atom: link.File.AtomId,
w: *std.Io.Writer,
model: enum { small, tiny, large },
targets: std.array_hash_map.Auto(Target, Use) = .empty,
uses: std.ArrayList(Ref) = .empty,

const Target = struct { symbol: link.File.SymbolId, addend: u64 };
const Use = struct { called: bool, at: u32 = 0 };
const Ref = struct { offset: u32, target: u32, word: u32 };

pub const Kind = enum { direct, got_load };

pub fn deinit(far: *Far) void {
    far.targets.deinit(far.gpa);
    far.uses.deinit(far.gpa);
}

/// False: the instruction gets the relocation of the small model.
pub fn take(far: *Far, instruction: Instruction, offset: u32, symbol: link.File.SymbolId, addend: u64, kind: Kind) !bool {
    if (far.model == .small) return false;
    const word: u32 = @bitCast(instruction);
    switch (classify(word)) {
        .page => switch (far.model) {
            .small => unreachable,
            .tiny => {
                // Its slot in the table of addresses is found as in the small model.
                if (kind == .got_load) return false;
                far.write(offset, 0x1000_0000 | (word & 31));
                try addReloc(far.lf, far.gpa, far.atom, offset, symbol, addend, .ADR_PREL_LO21);
            },
            .large => try far.use(offset, word, symbol, addend, false),
        },
        .low => {
            if (far.model == .tiny and kind == .got_load) return false;
            // The register has the whole address: of the variable even where the code expects that of its slot.
            far.write(offset, switch (kind) {
                .direct => word & ~@as(u32, 0xfff << 10),
                .got_load => 0xaa00_03e0 | (((word >> 5) & 31) << 16) | (word & 31), // mov d, n
            });
        },
        .branch => {
            if (far.model == .tiny) return false;
            try far.use(offset, word, symbol, addend, true);
        },
        // `adr` of somebody's own assembly.
        .other => return false,
    }
    return true;
}

const Class = enum { page, low, branch, other };
fn classify(word: u32) Class {
    if (word & 0x9f00_0000 == 0x9000_0000) return .page; // adrp
    if (word & 0x7c00_0000 == 0x1400_0000) return .branch; // b, bl
    if (word & 0x7f80_0000 == 0x1100_0000) return .low; // add with a number
    if (word & 0x3b00_0000 == 0x3900_0000) return .low; // load or store at a distance
    return .other;
}

fn use(far: *Far, offset: u32, word: u32, symbol: link.File.SymbolId, addend: u64, called: bool) !void {
    const gop = try far.targets.getOrPut(far.gpa, .{ .symbol = symbol, .addend = addend });
    if (!gop.found_existing) gop.value_ptr.* = .{ .called = false };
    if (called) gop.value_ptr.called = true;
    try far.uses.append(far.gpa, .{ .offset = offset, .target = @intCast(gop.index), .word = word });
}

fn write(far: *Far, offset: u32, word: u32) void {
    std.mem.writeInt(u32, far.w.buffered()[offset..][0..4], word, .little);
}

/// After everything else of the function.
pub fn finish(far: *Far) !void {
    if (far.targets.count() == 0) return;
    try far.w.splatByteAll(0, std.mem.alignForward(usize, far.w.end, 8) - far.w.end);
    for (far.targets.keys(), far.targets.values()) |target, *x| {
        x.at = @intCast(far.w.end);
        if (x.called) {
            try far.w.writeInt(u32, 0x5800_0050, .little); // ldr x16, .+8
            try far.w.writeInt(u32, 0xd61f_0200, .little); // br x16
        }
        const at: u32 = @intCast(far.w.end);
        try far.w.writeInt(u64, 0, .little);
        try addReloc(far.lf, far.gpa, far.atom, at, target.symbol, target.addend, .ABS64);
    }
    for (far.uses.items) |x| {
        const target = far.targets.values()[x.target];
        far.write(x.offset, retarget(x.word, x.offset, target.at, target.called) orelse return error.FunctionTooLargeForCodeModel);
    }
}

/// `at`: where the words for the target start.
fn retarget(word: u32, offset: u32, at: u32, called: bool) ?u32 {
    if (classify(word) == .branch) {
        const distance = (at - offset) / 4;
        return if (distance < 1 << 25) (word & 0xfc00_0000) | distance else null;
    }
    const distance = (at + @as(u32, if (called) 8 else 0) - offset) / 4;
    return if (distance < 1 << 18) 0x5800_0000 | (distance << 5) | (word & 31) else null; // ldr d, there
}

pub fn addReloc(lf: *link.File, gpa: std.mem.Allocator, atom_id: link.File.AtomId, offset: u32, symbol: link.File.SymbolId, addend: u64, r_type: std.elf.R_AARCH64) !void {
    if (lf.cast(.elf)) |ef| {
        const zo = ef.zigObjectPtr().?;
        const atom = zo.symbol(@backingInt(atom_id)).atom(ef).?;
        try atom.addReloc(gpa, .{
            .offset = offset,
            .info = .{ .type = @intCast(@backingInt(r_type)), .sym = @intCast(@backingInt(symbol)) },
            .addend = @bitCast(addend),
        }, zo);
    } else if (lf.cast(.elf2)) |elf| {
        try elf.addAtomReloc(atom_id, offset, symbol, @bitCast(addend), .{ .AARCH64 = r_type });
    } else return error.UnsupportedLinker;
}

test "words" {
    try std.testing.expectEqual(.page, classify(0x9000_0003));
    try std.testing.expectEqual(.low, classify(0x9100_0063));
    try std.testing.expectEqual(.low, classify(0xf940_0063));
    try std.testing.expectEqual(.low, classify(0x3dc0_0063)); // ldr q3, [x3]
    try std.testing.expectEqual(.branch, classify(0x9400_0000));
    try std.testing.expectEqual(.other, classify(0x1000_0003)); // adr
    // ldr x3, .+16
    try std.testing.expectEqual(0x5800_0083, retarget(0x9000_0003, 16, 32, false));
    try std.testing.expectEqual(0x5800_00c3, retarget(0x9000_0003, 16, 32, true));
    // bl .+16
    try std.testing.expectEqual(0x9400_0004, retarget(0x9400_0000, 16, 32, true));
    try std.testing.expectEqual(null, retarget(0x9000_0003, 0, 1 << 20, false));
}
