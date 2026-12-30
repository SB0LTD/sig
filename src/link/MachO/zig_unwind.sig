//! Unwind information for the functions of our own backends: what the system and the C++ runtime
//! read to find the caller of a function, for stack traces and exceptions.
//!
//! The backends do not say what their prologues do. It is read from the machine code: every function
//! with a frame starts with one of a few sequences, and both the older backends and the optimizer
//! use them. A function that starts otherwise has no frame.
//!
//! A frame that the compact encoding can express costs one word in `__unwind_info`. On x86-64 that
//! is every one. On ARM64 it wants the saved registers in a fixed order right below the frame
//! pointer, which our backends do not follow: such functions have an entry in `__eh_frame`.

const std = @import("std");
const assert = std.safety.assert;
const macho = std.macho;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const Atom = @import("Atom.sig");
const UnwindInfo = @import("UnwindInfo.sig");

pub const Arch = enum { x86_64, aarch64 };

/// How much of a function has to be looked at: more than the longest prologue.
pub const max_prologue = 256;
pub const max_instructions = 160;

/// Mode of a frame that `__eh_frame` describes.
fn dwarfMode(arch: Arch) u32 {
    return @as(u32, switch (arch) {
        .x86_64 => @backingInt(macho.UNWIND_X86_64_MODE.DWARF),
        .aarch64 => @backingInt(macho.UNWIND_ARM64_MODE.DWARF),
    }) << 24;
}

pub const Description = struct {
    /// Compact encoding, 0 if the frame is not known.
    encoding: u32,
    /// Call frame instructions, only with the DWARF mode.
    instructions: []const u8 = &.{},
};

/// `code` is the start of a function, `buffer` holds the instructions.
pub fn describe(arch: Arch, code: []const u8, buffer: *[max_instructions]u8) Description {
    switch (arch) {
        .x86_64 => return .{ .encoding = describeX86(code[skipped(code, &.{0x90})..]) },
        .aarch64 => {
            const start = skipped(code, &.{ 0x1f, 0x20, 0x03, 0xd5 });
            var frame: ArmFrame = .{ .out = .fixed(buffer), .start = @intCast(start / 4) };
            // More saves than any prologue has.
            const known = frame.read(code[start..]) catch return .{ .encoding = 0 };
            if (!known) return .{ .encoding = 0 };
            if (frame.compact()) |encoding| return .{ .encoding = encoding };
            return .{ .encoding = dwarfMode(.aarch64), .instructions = frame.out.buffered() };
        },
    }
}

/// Where the code starts behind the room that `patchable_function_entry` asks for.
fn skipped(code: []const u8, nop: []const u8) usize {
    var at: usize = 0;
    while (std.mem.startsWith(u8, code[at..], nop)) at += nop.len;
    return at;
}

///     push rbp; mov rbp, rsp; push ...; [and rsp, ...]; [sub rsp, ...]
///
/// The registers are found from the frame pointer: what happens to the stack pointer after them does
/// not matter.
fn describeX86(code: []const u8) u32 {
    // The return address is on top of the stack.
    const frameless = (@as(u32, @backingInt(macho.UNWIND_X86_64_MODE.STACK_IMMD)) << 24) | (1 << 16);
    if (code.len < 4 or code[0] != 0x55) return frameless;
    // The two encodings of `mov rbp, rsp`.
    if (!std.mem.eql(u8, code[1..4], &.{ 0x48, 0x89, 0xe5 }) and
        !std.mem.eql(u8, code[1..4], &.{ 0x48, 0x8b, 0xec })) return 0;

    var registers: u32 = 0;
    var count: u32 = 0;
    var at: usize = 4;
    while (at < code.len) {
        const extended = code[at] == 0x41;
        const op_at = at + @intFromBool(extended);
        if (op_at >= code.len or code[op_at] & 0xf8 != 0x50) break;
        const register = (code[op_at] & 7) + @as(u8, if (extended) 8 else 0);
        const number: u32 = @backingInt(@as(macho.UNWIND_X86_64_REG, switch (register) {
            3 => .RBX,
            12 => .R12,
            13 => .R13,
            14 => .R14,
            15 => .R15,
            // Not one that a function has to give back: a value that the body keeps.
            else => break,
        }));
        if (count == 5) break;
        // The first field is the one at the lowest address, which is pushed last.
        registers = (registers << 3) | number;
        count += 1;
        at = op_at + 1;
    }
    return (@as(u32, @backingInt(macho.UNWIND_X86_64_MODE.RBP_FRAME)) << 24) | (count << 16) | registers;
}

const sp = 31;
const fp = 29;
const lr = 30;
/// Vector registers follow the others.
const vector = 32;

/// A store of one or two registers relative to the stack pointer.
const Store = struct {
    registers: [2]u8,
    count: u8,
    /// Of each register.
    size: u8,
    /// From the stack pointer after the instruction.
    offset: u32,
    /// How far the instruction moves the stack pointer down.
    allocates: u32,

    fn decode(word: u32) ?Store {
        if ((word >> 5) & 31 != sp) return null;
        const first: u8 = @intCast(word & 31);
        const second: u8 = @intCast((word >> 10) & 31);
        const is_vector = word & (1 << 26) != 0;
        const base: u8 = if (is_vector) vector else 0;
        switch (word & 0xffc0_0000) {
            // stp of x, d and q registers with an offset, then the same with the new stack pointer.
            0xa900_0000, 0x6d00_0000, 0xad00_0000, 0xa980_0000, 0x6d80_0000, 0xad80_0000 => {
                const size: u8 = if (word & 0xc000_0000 == 0x8000_0000 and is_vector) 16 else 8;
                const field: i7 = @bitCast(@as(u7, @truncate(word >> 15)));
                const distance = @as(i32, field) * size;
                const moves = word & (1 << 23) != 0;
                if (moves != (distance < 0)) return null;
                return .{
                    .registers = .{ base + first, base + second },
                    .count = 2,
                    .size = size,
                    .offset = if (moves) 0 else @intCast(distance),
                    .allocates = if (moves) @intCast(-distance) else 0,
                };
            },
            // str of x, d and q registers with an offset.
            0xf900_0000, 0xfd00_0000, 0x3d80_0000 => {
                const size: u8 = if (word & 0xc000_0000 == 0) 16 else 8;
                return .{
                    .registers = .{ base + first, 0 },
                    .count = 1,
                    .size = size,
                    .offset = ((word >> 10) & 0xfff) * size,
                    .allocates = 0,
                };
            },
            else => {},
        }
        switch (word & 0xffe0_0c00) {
            // str of x, d and q registers with the new stack pointer.
            0xf800_0c00, 0xfc00_0c00, 0x3c80_0c00 => {
                const distance: i9 = @bitCast(@as(u9, @truncate(word >> 12)));
                if (distance >= 0) return null;
                return .{
                    .registers = .{ base + first, 0 },
                    .count = 1,
                    .size = if (word & 0xc000_0000 == 0) 16 else 8,
                    .offset = 0,
                    .allocates = @intCast(-@as(i32, distance)),
                };
            },
            else => return null,
        }
    }
};

fn bit(register: u8) u64 {
    return @as(u64, 1) << @intCast(register);
}

/// A register that a function gives back as it found it.
fn isSaved(register: u8) bool {
    return (register >= 19 and register <= lr) or
        (register >= vector + 8 and register < vector + 16);
}

const ArmFrame = struct {
    /// Call frame instructions.
    out: Writer,
    /// In instructions, from the start of the function.
    start: u32,
    /// The place that `out` has reached.
    at: u32 = 0,
    /// How far the stack pointer is below the address that the caller had in it.
    depth: u32 = 0,
    /// The same for the frame pointer.
    frame_depth: ?u32 = null,
    /// Registers in the stack, and how far below the address of the caller.
    saved: u64 = 0,
    places: [64]u32 = undefined,

    /// Returns false if the function moves the stack pointer in a way that is not known.
    fn read(frame: *ArmFrame, code: []const u8) Writer.Error!bool {
        const words = code.len / 4;
        var i: u32 = 0;
        while (i < words) : (i += 1) {
            const word = std.mem.readInt(u32, code[i * 4 ..][0..4], .little);
            if (Store.decode(word)) |store| {
                var set: u64 = 0;
                for (store.registers[0..store.count]) |register| {
                    if (isSaved(register)) set |= bit(register);
                }
                // A register that is saved a second time is only a value, and what is written
                // above the frame belongs to the caller.
                if (set & frame.saved != 0) break;
                // Arguments are kept only before there is a frame pointer.
                if (set == 0 and frame.frame_depth != null) break;
                if (store.offset >= frame.depth + store.allocates) break;
                try frame.move(i, store.allocates);
                for (store.registers[0..store.count], 0..) |register, k| {
                    if (!isSaved(register)) continue;
                    const place = store.offset + @as(u32, @intCast(k)) * store.size;
                    if (place > frame.depth or (frame.depth - place) % 8 != 0) return false;
                    try frame.save(i, register, frame.depth - place);
                }
            } else if (word & 0xffc0_03ff == 0x9100_03fd) {
                // add x29, sp, #n, which `mov x29, sp` is too.
                const distance = (word >> 10) & 0xfff;
                if (frame.saved & bit(fp) == 0 or distance > frame.depth) break;
                frame.frame_depth = frame.depth - distance;
                try frame.advance(i);
                try frame.out.writeByte(def_cfa);
                try frame.out.writeUleb128(@as(u32, fp));
                try frame.out.writeUleb128(frame.frame_depth.?);
            } else if (word & 0xff80_03ff == 0xd100_03ff) {
                // sub sp, sp, #n
                const size = ((word >> 10) & 0xfff) << @as(u5, if (word & (1 << 22) != 0) 12 else 0);
                try frame.move(i, size);
            } else if (word == 0xf940_03ff) {
                // ldr xzr, [sp]: touches a new page of the stack.
            } else break;
        }
        if (frame.frame_depth != null) return true;
        // Without a frame pointer every move counts: a large one takes its size from a register.
        for (i..@min(words, i + 6)) |k| {
            const word = std.mem.readInt(u32, code[k * 4 ..][0..4], .little);
            if (word & 0xffa0_03ff == 0x8b20_03ff) return false; // add sp, sp, reg
            if (word & 0xffe0_03ff == 0xcb20_03ff) return false; // sub sp, sp, reg
        }
        return true;
    }

    fn move(frame: *ArmFrame, index: u32, size: u32) Writer.Error!void {
        if (size == 0) return;
        frame.depth += size;
        // From then on the frame pointer says where the frame is.
        if (frame.frame_depth != null) return;
        try frame.advance(index);
        try frame.out.writeByte(def_cfa_offset);
        try frame.out.writeUleb128(frame.depth);
    }

    fn save(frame: *ArmFrame, index: u32, register: u8, below: u32) Writer.Error!void {
        frame.saved |= bit(register);
        frame.places[register] = below;
        try frame.advance(index);
        const number: u32 = if (register >= vector) register - vector + 64 else register;
        if (number < 64) {
            try frame.out.writeByte(@intCast(offset | number));
        } else {
            try frame.out.writeByte(offset_extended);
            try frame.out.writeUleb128(number);
        }
        // Times the data alignment factor.
        try frame.out.writeUleb128(below / 8);
    }

    /// What follows holds behind the instruction `index`.
    fn advance(frame: *ArmFrame, index: u32) Writer.Error!void {
        const place = frame.start + index + 1;
        const distance = (place - frame.at) * 4;
        if (distance == 0) return;
        frame.at = place;
        if (distance < 64) {
            try frame.out.writeByte(@intCast(advance_loc | distance));
        } else {
            try frame.out.writeByte(advance_loc2);
            try frame.out.writeInt(u16, @intCast(distance), .little);
        }
    }

    /// The encoding in one word, if the frame has one.
    fn compact(frame: *const ArmFrame) ?u32 {
        if (frame.frame_depth) |depth| {
            // The caller's address is 16 bytes above the frame pointer.
            if (depth != 16 or frame.places[fp] != 16) return null;
            if (frame.saved & bit(lr) == 0 or frame.places[lr] != 8) return null;
            var encoding = @as(u32, @backingInt(macho.UNWIND_ARM64_MODE.FRAME)) << 24;
            var left = frame.saved & ~(bit(fp) | bit(lr));
            var below: u32 = 16;
            for (pairs) |pair| {
                const both = bit(pair.first) | bit(pair.first + 1);
                if (left & both == 0) continue;
                if (left & both != both) return null;
                if (frame.places[pair.first] != below + 8 or frame.places[pair.first + 1] != below + 16) return null;
                below += 16;
                left &= ~both;
                encoding |= pair.flag;
            }
            return if (left == 0) encoding else null;
        }
        if (frame.saved != 0 or frame.depth % 16 != 0 or frame.depth / 16 > 0xfff) return null;
        return (@as(u32, @backingInt(macho.UNWIND_ARM64_MODE.FRAMELESS)) << 24) | ((frame.depth / 16) << 12);
    }

    const pairs = [_]struct { first: u8, flag: u32 }{
        .{ .first = 19, .flag = macho.UNWIND_ARM64_FRAME_X19_X20_PAIR },
        .{ .first = 21, .flag = macho.UNWIND_ARM64_FRAME_X21_X22_PAIR },
        .{ .first = 23, .flag = macho.UNWIND_ARM64_FRAME_X23_X24_PAIR },
        .{ .first = 25, .flag = macho.UNWIND_ARM64_FRAME_X25_X26_PAIR },
        .{ .first = 27, .flag = macho.UNWIND_ARM64_FRAME_X27_X28_PAIR },
        .{ .first = vector + 8, .flag = macho.UNWIND_ARM64_FRAME_D8_D9_PAIR },
        .{ .first = vector + 10, .flag = macho.UNWIND_ARM64_FRAME_D10_D11_PAIR },
        .{ .first = vector + 12, .flag = macho.UNWIND_ARM64_FRAME_D12_D13_PAIR },
        .{ .first = vector + 14, .flag = macho.UNWIND_ARM64_FRAME_D14_D15_PAIR },
    };
};

// Call frame instructions of DWARF.
const advance_loc = 0x40;
const offset = 0x80;
const advance_loc2 = 0x03;
const offset_extended = 0x05;
const def_cfa = 0x0c;
const def_cfa_offset = 0x0e;

/// What the entries of ARM64 have in common; x86-64 needs none. The factors for the code and the
/// data are 1 and -8, addresses are eight bytes and count from where they are.
const cie = [_]u8{
    20, 0, 0, 0, // length of what follows
    0,   0,    0,   0,
    1,   'z',  'R', 0,
    1,   0x78, lr,  1,
    0x10, // DW_EH_PE_absptr | DW_EH_PE_pcrel
    def_cfa, sp, 0, // the stack pointer of the caller is that of the start of the function
    0,   0,    0,   0,
};
comptime {
    assert(cie.len == 24 and cie[0] == cie.len - 4);
}

pub const Frame = struct {
    atom: Atom.Index,
    /// Of the function.
    size: u64,
    /// Within `Table.instructions`.
    instructions_start: u32,
    instructions_len: u32,
    /// Within `__eh_frame`.
    out_offset: u32 = 0,

    /// Length, distance to the common part, address and size of the function, no augmentation.
    const header_len = 4 + 4 + 8 + 8 + 1;

    fn getSize(frame: Frame) u32 {
        return std.mem.alignForward(u32, header_len + frame.instructions_len, 8);
    }
};

/// The functions of the `ZigObject`.
pub const Table = struct {
    records: std.ArrayList(UnwindInfo.Record) = .empty,
    /// Those with an entry in `__eh_frame`.
    frames: std.ArrayList(Frame) = .empty,
    instructions: std.ArrayList(u8) = .empty,

    pub fn deinit(table: *Table, gpa: Allocator) void {
        table.records.deinit(gpa);
        table.frames.deinit(gpa);
        table.instructions.deinit(gpa);
        table.* = undefined;
    }

    pub fn clear(table: *Table) void {
        table.records.clearRetainingCapacity();
        table.frames.clearRetainingCapacity();
        table.instructions.clearRetainingCapacity();
    }

    /// `record` has the function, and gets the rest.
    pub fn add(table: *Table, gpa: Allocator, description: Description, record: UnwindInfo.Record) Allocator.Error!void {
        var out = record;
        out.enc = .{ .enc = description.encoding };
        if (description.instructions.len > 0) {
            out.fde = @intCast(table.frames.items.len);
            try table.frames.append(gpa, .{
                .atom = record.atom,
                .size = record.length,
                .instructions_start = @intCast(table.instructions.items.len),
                .instructions_len = @intCast(description.instructions.len),
            });
            try table.instructions.appendSlice(gpa, description.instructions);
        }
        try table.records.append(gpa, out);
    }

    /// Gives the entries their places at the start of `__eh_frame`, and returns the end.
    pub fn allocate(table: *Table) u32 {
        if (table.frames.items.len == 0) return 0;
        var end: u32 = cie.len;
        for (table.frames.items) |*frame| {
            frame.out_offset = end;
            end += frame.getSize();
        }
        return end;
    }

    /// `context.address` returns the address of an atom. `section_addr` is the one of `buffer`.
    pub fn write(table: *const Table, buffer: []u8, section_addr: u64, context: anytype) void {
        if (table.frames.items.len == 0) return;
        @memcpy(buffer[0..cie.len], &cie);
        for (table.frames.items) |frame| {
            const out = buffer[frame.out_offset..][0..frame.getSize()];
            @memset(out, 0); // DW_CFA_nop
            std.mem.writeInt(u32, out[0..4], @intCast(out.len - 4), .little);
            std.mem.writeInt(u32, out[4..8], frame.out_offset + 4, .little);
            std.mem.writeInt(u64, out[8..16], context.address(frame.atom) -% (section_addr + frame.out_offset + 8), .little);
            std.mem.writeInt(u64, out[16..24], frame.size, .little);
            @memcpy(
                out[Frame.header_len..][0..frame.instructions_len],
                table.instructions.items[frame.instructions_start..][0..frame.instructions_len],
            );
        }
    }
};

const testing = std.testing;

fn testArm(words: []const u32, buffer: *[max_instructions]u8) Description {
    var code: [32 * 4]u8 = undefined;
    for (words, 0..) |word, i| std.mem.writeInt(u32, code[i * 4 ..][0..4], word, .little);
    return describe(.aarch64, code[0 .. words.len * 4], buffer);
}

test "x86-64" {
    var buffer: [max_instructions]u8 = undefined;
    // push rbp; mov rbp, rsp; push r15; push rbx; sub rsp, 16
    const saves: []const u8 = &.{ 0x55, 0x48, 0x89, 0xe5, 0x41, 0x57, 0x53, 0x48, 0x83, 0xec, 0x10 };
    // rbx is at rbp - 16 and comes first, r15 at rbp - 8.
    try testing.expectEqual(@as(u32, 0x0102_0000 | 1 | (5 << 3)), describe(.x86_64, saves, &buffer).encoding);
    try testing.expectEqual(@as(u32, 0x0100_0000), describe(.x86_64, saves[0..4], &buffer).encoding);
    // The same with room to patch.
    try testing.expectEqual(@as(u32, 0x0100_0000), describe(.x86_64, &.{ 0x90, 0x90, 0x55, 0x48, 0x8b, 0xec }, &buffer).encoding);
    // xor eax, eax; ret
    try testing.expectEqual(@as(u32, 0x0201_0000), describe(.x86_64, &.{ 0x31, 0xc0, 0xc3 }, &buffer).encoding);
}

test "ARM64 frames in one word" {
    var buffer: [max_instructions]u8 = undefined;
    // stp x29, x30, [sp, #-16]!; mov x29, sp; sub sp, sp, #32
    try testing.expectEqual(@as(u32, 0x0400_0000), testArm(&.{ 0xa9bf7bfd, 0x910003fd, 0xd10083ff }, &buffer).encoding);
    // mov w0, #0; ret
    try testing.expectEqual(@as(u32, 0x0200_0000), testArm(&.{ 0x52800000, 0xd65f03c0 }, &buffer).encoding);
    // sub sp, sp, #32
    try testing.expectEqual(@as(u32, 0x0200_2000), testArm(&.{ 0xd10083ff, 0xd65f03c0 }, &buffer).encoding);
    // stp x29, x30, [sp, #-16]!; mov x29, sp; sub sp, sp, #16; stp x20, x19, [sp]
    try testing.expectEqual(
        @as(u32, 0x0400_0001),
        testArm(&.{ 0xa9bf7bfd, 0x910003fd, 0xd10043ff, 0xa9004ff4 }, &buffer).encoding,
    );
    // movz x17, #0x100, lsl #16; sub sp, sp, x17
    try testing.expectEqual(@as(u32, 0), testArm(&.{ 0xd2a02011, 0xcb3163ff }, &buffer).encoding);
}

test "ARM64 frames with instructions" {
    var buffer: [max_instructions]u8 = undefined;
    // stp x29, x30, [sp, #-16]!; mov x29, sp; sub sp, sp, #16; stp x19, x20, [sp]; sub sp, sp, #32
    const optimizer = testArm(&.{ 0xa9bf7bfd, 0x910003fd, 0xd10043ff, 0xa90053f3, 0xd10083ff }, &buffer);
    try testing.expectEqual(@as(u32, 0x0300_0000), optimizer.encoding);
    try testing.expectEqualSlices(u8, &.{
        advance_loc | 4, def_cfa_offset, 16, offset | fp, 2, offset | lr, 1,
        advance_loc | 4, def_cfa,        fp, 16,
        advance_loc | 8, offset | 19,    4,  offset | 20, 3,
    }, optimizer.instructions);

    // stp x19, x20, [sp, #-48]!; str d8, [sp, #16]; stp x29, x30, [sp, #32]; add x29, sp, #32
    const older = testArm(&.{ 0xa9bd53f3, 0xfd000be8, 0xa9027bfd, 0x910083fd }, &buffer);
    try testing.expectEqual(@as(u32, 0x0300_0000), older.encoding);
    try testing.expectEqualSlices(u8, &.{
        advance_loc | 4, def_cfa_offset,  48, offset | 19, 6, offset | 20, 5,
        advance_loc | 4, offset_extended, 72, 4,
        advance_loc | 4, offset | fp,     2,  offset | lr, 1,
        advance_loc | 4, def_cfa,         fp, 16,
    }, older.instructions);
}

test "entries of __eh_frame" {
    const gpa = testing.allocator;
    var table: Table = .{};
    defer table.deinit(gpa);
    var buffer: [max_instructions]u8 = undefined;
    const description = testArm(&.{ 0xf81f0ff3, 0xd65f03c0 }, &buffer); // str x19, [sp, #-16]!
    try table.add(gpa, description, .{ .atom = 7, .length = 8 });
    try testing.expectEqual(@as(usize, 1), table.frames.items.len);
    const end = table.allocate();
    try testing.expectEqual(@as(u32, 24 + 32), end);

    var out: [24 + 32]u8 = undefined;
    table.write(&out, 0x1000, struct {
        fn address(atom: Atom.Index) u64 {
            assert(atom == 7);
            return 0x800;
        }
    });
    try testing.expectEqual(@as(u32, 28), std.mem.readInt(u32, out[24..28], .little));
    try testing.expectEqual(@as(u32, 28), std.mem.readInt(u32, out[28..32], .little));
    try testing.expectEqual(@as(i64, 0x800 - 0x1020), std.mem.readInt(i64, out[32..40], .little));
    try testing.expectEqual(@as(u64, 8), std.mem.readInt(u64, out[40..48], .little));
    try testing.expectEqualSlices(u8, &.{ 0, advance_loc | 4, def_cfa_offset, 16, offset | 19, 2, 0, 0 }, out[48..]);
}
