//! Unwind information for Windows, for the functions of our own backends: what the system reads to
//! find the caller of a function, for stack traces and exceptions.
//!
//! The backends do not say what their prologues do. It is read from the machine code: every function
//! with a frame starts with one of a few sequences, and both the older backends and the optimizer
//! use them. A function that starts otherwise has no frame.
//!
//! On x86-64 the system recognizes the last instructions of a function itself. On ARM64 they are
//! described too, wherever a function returns or jumps to another at its end.

const std = @import("std");
const assert = std.safety.assert;
const Allocator = std.mem.Allocator;

pub const Machine = enum {
    x86_64,
    aarch64,

    /// Of an entry in the table of functions.
    pub fn entrySize(machine: Machine) usize {
        return switch (machine) {
            .x86_64 => 12,
            .aarch64 => 8,
        };
    }
};

/// Bytes of a function, and where in `Table.info` their description is.
pub const Entry = struct {
    begin: u32,
    end: u32,
    info: u32,
};

/// Collects the descriptions; functions with the same prologue share one where that is possible.
pub const Table = struct {
    machine: Machine,
    info: std.ArrayList(u8) = .empty,
    known: std.hash_map.String(u32) = .empty,
    /// Of the function in work: where it gives its frame back, and a record while it grows.
    epilogues: std.ArrayList(Range) = .empty,
    scopes: std.ArrayList(u32) = .empty,
    codes: std.ArrayList(u8) = .empty,
    record: std.ArrayList(u8) = .empty,

    /// The keys of `known` are in `arena`.
    pub fn deinit(table: *Table, gpa: Allocator) void {
        table.info.deinit(gpa);
        table.known.deinit(gpa);
        table.epilogues.deinit(gpa);
        table.scopes.deinit(gpa);
        table.codes.deinit(gpa);
        table.record.deinit(gpa);
        table.* = undefined;
    }

    /// The entries for a function, none if it has no frame. `buffer` holds the result: large
    /// functions need more than one on ARM64.
    pub fn add(
        table: *Table,
        gpa: Allocator,
        arena: Allocator,
        code: []const u8,
        buffer: *[max_entries]Entry,
    ) error{ OutOfMemory, FunctionTooLarge }![]const Entry {
        switch (table.machine) {
            .x86_64 => {
                var bytes: [max_info]u8 = undefined;
                const start = skipped(code, &.{0x90});
                const info = describeX86(code[start..], &bytes) orelse return &.{};
                buffer[0] = .{
                    .begin = @intCast(start),
                    .end = @intCast(code.len),
                    .info = try table.put(gpa, arena, info),
                };
                return buffer[0..1];
            },
            .aarch64 => {
                const start = skipped(code, &.{ 0x1f, 0x20, 0x03, 0xd5 });
                var codes: Codes = .{};
                if (!describeArm(code[start..], &codes)) return &.{};
                try table.findEpilogues(gpa, code, start);
                var rest: []const Range = table.epilogues.items;
                var n: usize = 0;
                var at = start;
                while (at < code.len) : (n += 1) {
                    if (n == buffer.len) return error.FunctionTooLarge;
                    var end = @min(code.len, at + max_arm_length);
                    var count: usize = 0;
                    while (count < rest.len and rest[count].end <= end) count += 1;
                    // An epilogue stays in one piece.
                    if (count < rest.len and rest[count].begin < end) end = rest[count].begin;
                    const info = try table.encodeArm(gpa, &codes, code, at, end, n > 0, rest[0..count]);
                    buffer[n] = .{
                        .begin = @intCast(at),
                        .end = @intCast(end),
                        .info = try table.put(gpa, arena, info),
                    };
                    rest = rest[count..];
                    at = end;
                }
                return buffer[0..n];
            },
        }
    }

    /// Where the code gives its frame back and leaves.
    fn findEpilogues(table: *Table, gpa: Allocator, code: []const u8, start: usize) Allocator.Error!void {
        table.epilogues.clearRetainingCapacity();
        const first = start / 4;
        for (first..code.len / 4) |last| {
            const word = wordAt(code, last);
            // ret, b and br
            if (word != 0xd65f_03c0 and word & 0xfc00_0000 != 0x1400_0000 and word & 0xffff_fc1f != 0xd61f_0000) continue;
            var begin = last;
            var saved: u64 = 0;
            var moves = false;
            while (begin > first and last - begin < max_epilogue) : (begin -= 1) {
                const before = wordAt(code, begin - 1);
                var ignored: Codes = .{};
                if (!addRestore(before, &ignored)) break;
                if (Store.decodeLoad(before)) |load| {
                    // What was loaded only to be loaded again is not the caller's.
                    if (load.saved() & saved != 0) break;
                    saved |= load.saved();
                    moves = moves or load.allocates > 0;
                } else moves = true;
            }
            if (!moves) continue;
            try table.epilogues.append(gpa, .{ .begin = begin * 4, .end = (last + 1) * 4 });
        }
    }

    /// An .xdata record for the code in [begin, end). `continues` if its prologue is in another.
    /// The result is good until the next call.
    fn encodeArm(
        table: *Table,
        gpa: Allocator,
        prologue: *const Codes,
        code: []const u8,
        begin: usize,
        end: usize,
        continues: bool,
        epilogues: []const Range,
    ) Allocator.Error![]const u8 {
        const length: u32 = @intCast((end - begin) / 4);
        assert(length < 1 << 18);
        const codes = &table.codes;
        codes.clearRetainingCapacity();
        // The end of the prologue comes first in a continuation: it has no instructions there.
        if (continues) try codes.append(gpa, 0xe5);
        var i = prologue.len;
        while (i > 0) {
            i -= 1;
            try codes.appendSlice(gpa, prologue.items[i].bytes[0..prologue.items[i].len]);
        }
        try codes.append(gpa, 0xe4);

        const scopes = &table.scopes;
        scopes.clearRetainingCapacity();
        for (epilogues) |epilogue| {
            var steps: Codes = .{};
            var at = epilogue.begin;
            while (at + 4 < epilogue.end) : (at += 4) assert(addRestore(wordAt(code, at / 4), &steps));
            var bytes: [max_epilogue * 4 + 1]u8 = undefined;
            var len: usize = 0;
            for (steps.items[0..steps.len]) |*step| {
                @memcpy(bytes[len..][0..step.len], step.bytes[0..step.len]);
                len += step.len;
            }
            bytes[len] = 0xe4;
            len += 1;
            // Most are the same as another, or as the end of the prologue backwards.
            const index = std.mem.find(u8, codes.items, bytes[0..len]) orelse new: {
                // Without a description a stack trace from inside of it misses a caller, no more.
                if (codes.items.len + len > max_codes) continue;
                const added = codes.items.len;
                try codes.appendSlice(gpa, bytes[0..len]);
                break :new added;
            };
            if (scopes.items.len == std.math.maxInt(u16)) break;
            const offset: u32 = @intCast((epilogue.begin - begin) / 4);
            try scopes.append(gpa, offset | (@as(u32, @intCast(index)) << 22));
        }
        while (codes.items.len % 4 != 0) try codes.append(gpa, 0xe3);

        // Version 0, no handler. The two counts are 5 bits wide each, and both zero means that a
        // longer header follows.
        const words: u32 = @intCast(codes.items.len / 4);
        const count: u32 = @intCast(scopes.items.len);
        const record = &table.record;
        record.clearRetainingCapacity();
        if (count == 1 and words < 32 and (scopes.items[0] >> 22) < 32 and epilogues[epilogues.len - 1].end == end and
            epilogues.len == 1)
        {
            // The only one, at the end: the header says where its codes are.
            try appendWord(record, gpa, length | (1 << 21) | (scopes.items[0] & 0xffc0_0000) | (words << 27));
        } else {
            if (words < 32 and count < 32) {
                try appendWord(record, gpa, length | (count << 22) | (words << 27));
            } else {
                try appendWord(record, gpa, length);
                try appendWord(record, gpa, count | (words << 16));
            }
            for (scopes.items) |scope| try appendWord(record, gpa, scope);
        }
        try record.appendSlice(gpa, codes.items);
        return record.items;
    }

    fn appendWord(list: *std.ArrayList(u8), gpa: Allocator, word: u32) Allocator.Error!void {
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, word, .little);
        try list.appendSlice(gpa, &bytes);
    }

    fn put(table: *Table, gpa: Allocator, arena: Allocator, info: []const u8) Allocator.Error!u32 {
        const gop = try table.known.getOrPut(gpa, info);
        if (!gop.found_existing) {
            errdefer table.known.removeByPtr(gop.key_ptr);
            gop.key_ptr.* = try arena.dupe(u8, info);
            gop.value_ptr.* = @intCast(table.info.items.len);
            try table.info.appendSlice(gpa, info);
        }
        return gop.value_ptr.*;
    }
};

/// Bytes of a function.
const Range = struct { begin: usize, end: usize };

/// Instructions of an epilogue, without the last one.
const max_epilogue = 32;
/// The number of words has 8 bits.
const max_codes = 255 * 4;

/// 32 MB of code in one function of ARM64.
pub const max_entries = 32;
const max_info = 208;

/// Where the code starts behind the room that `patchable_function_entry` asks for. The caller of a
/// function that is still there is found as for one without a frame.
fn skipped(code: []const u8, nop: []const u8) usize {
    var at: usize = 0;
    while (std.mem.startsWith(u8, code[at..], nop)) at += nop.len;
    return at;
}

/// UNWIND_INFO: https://learn.microsoft.com/cpp/build/exception-handling-x64
///
///     push rbp; mov rbp, rsp; push ...; [sub rsp, ...; movaps [rbp - ...], xmm...]; [and rsp, ...]; [sub rsp, ...]
///
/// The registers are found from the frame pointer: what happens to the stack pointer after them does
/// not matter. For that the frame has to start below them, so the description has a frame pointer
/// that points `16 * offset` bytes into an area that starts there. The area is popped before `rbp`.
fn describeX86(code: []const u8, buffer: *[max_info]u8) ?[]const u8 {
    const push_nonvolatile = 0;
    const allocate_large = 1;
    const allocate_small = 2;
    const set_frame = 3;
    const save_nonvolatile = 4;
    const save_vector = 8;
    const rbp = 5;

    if (code.len < 4 or code[0] != 0x55) return null;
    // The two encodings of `mov rbp, rsp`.
    if (!std.mem.eql(u8, code[1..4], &.{ 0x48, 0x89, 0xe5 }) and
        !std.mem.eql(u8, code[1..4], &.{ 0x48, 0x8b, 0xec })) return null;

    const Push = struct { register: u8, end: u8 };
    var pushes: [14]Push = undefined;
    var count: usize = 0;
    var seen: u16 = 0;
    var at: usize = 4;
    while (at < code.len) {
        const extended = code[at] == 0x41;
        const op_at = at + @intFromBool(extended);
        if (op_at >= code.len or code[op_at] & 0xf8 != 0x50) break;
        const register = (code[op_at] & 7) + @as(u8, if (extended) 8 else 0);
        const bit = @as(u16, 1) << @intCast(register);
        // Not the stack pointer, nor the frame pointer again.
        if (register == 4 or register == rbp or seen & bit != 0 or count == pushes.len) break;
        seen |= bit;
        at = op_at + 1;
        pushes[count] = .{ .register = register, .end = @intCast(at) };
        count += 1;
    }

    // Vector registers, in units of 16 bytes below the frame pointer.
    const Save = struct { register: u8, below: u8, end: u8 };
    var saves: [10]Save = undefined;
    var saved: usize = 0;
    var offset: u8 = @intCast((count + 1) / 2);
    const room = subtractionLength(code[at..]);
    var next = at + room;
    if (room > 0) while (saved < saves.len) {
        const store = vectorStore(code[next..]) orelse break;
        next += store.len;
        saves[saved] = .{ .register = store.register, .below = store.below, .end = @intCast(next) };
        saved += 1;
        offset = @max(offset, store.below);
    };
    if (saved > 0) at = next;

    var len: usize = 4;
    var j = saved;
    while (j > 0) {
        j -= 1;
        buffer[len] = saves[j].end;
        buffer[len + 1] = save_vector | (saves[j].register << 4);
        // In units of 16 bytes from the start of the area.
        std.mem.writeInt(u16, buffer[len + 2 ..][0..2], offset - saves[j].below, .little);
        len += 4;
    }
    var i = count;
    while (i > 0) {
        i -= 1;
        buffer[len] = pushes[i].end;
        buffer[len + 1] = save_nonvolatile | (pushes[i].register << 4);
        // In units of 8 bytes from the start of the area.
        std.mem.writeInt(u16, buffer[len + 2 ..][0..2], @intCast(2 * @as(usize, offset) - (i + 1)), .little);
        len += 4;
    }
    buffer[len] = 4;
    buffer[len + 1] = set_frame;
    len += 2;
    if (offset > 8) {
        buffer[len] = 4;
        buffer[len + 1] = allocate_large;
        std.mem.writeInt(u16, buffer[len + 2 ..][0..2], 2 * @as(u16, offset), .little);
        len += 4;
    } else if (offset > 0) {
        buffer[len] = 4;
        buffer[len + 1] = allocate_small | ((2 * offset - 1) << 4);
        len += 2;
    }
    buffer[len] = 1;
    buffer[len + 1] = push_nonvolatile | (rbp << 4);
    len += 2;

    buffer[0] = 1; // version, no flags
    buffer[1] = @intCast(at);
    buffer[2] = @intCast((len - 4) / 2);
    buffer[3] = rbp | (offset << 4);
    if (len % 4 != 0) {
        @memset(buffer[len..][0..2], 0);
        len += 2;
    }
    return buffer[0..len];
}

/// Of `sub rsp, n` at the start of `code`, 0 if it is something else.
fn subtractionLength(code: []const u8) usize {
    if (code.len >= 4 and std.mem.eql(u8, code[0..3], &.{ 0x48, 0x83, 0xec })) return 4;
    if (code.len >= 7 and std.mem.eql(u8, code[0..3], &.{ 0x48, 0x81, 0xec })) return 7;
    return 0;
}

const VectorStore = struct {
    register: u8,
    /// How far below the frame pointer, in units of 16 bytes.
    below: u8,
    len: usize,
};

/// `movaps [rbp - 16 * below], xmm6...xmm15`
fn vectorStore(code: []const u8) ?VectorStore {
    const extended = code.len > 0 and code[0] == 0x44;
    const rest = code[@intFromBool(extended)..];
    if (rest.len < 4 or rest[0] != 0x0f or rest[1] != 0x29) return null;
    const mode = rest[2] & 0xc7;
    if (mode != 0x45 and (mode != 0x85 or rest.len < 7)) return null;
    const len: usize = if (mode == 0x45) 4 else 7;
    const distance: i32 = if (mode == 0x45)
        @as(i8, @bitCast(rest[3]))
    else
        std.mem.readInt(i32, rest[3..7], .little);
    const register = ((rest[2] >> 3) & 7) + @as(u8, if (extended) 8 else 0);
    // The frame pointer of the description is at most 15 units away.
    if (register < 6 or distance >= 0 or distance < -15 * 16 or @rem(distance, 16) != 0) return null;
    return .{
        .register = register,
        .below = @intCast(@divExact(-distance, 16)),
        .len = len + @intFromBool(extended),
    };
}

/// What one instruction of a prologue does, in the code that undoes it.
const Code = struct {
    bytes: [4]u8 = undefined,
    len: u8 = 0,

    fn init(bytes: []const u8) Code {
        var code: Code = .{ .len = @intCast(bytes.len) };
        @memcpy(code.bytes[0..bytes.len], bytes);
        return code;
    }
};

/// In the order of the prologue.
const Codes = struct {
    items: [48]Code = undefined,
    len: usize = 0,

    fn add(codes: *Codes, bytes: []const u8) bool {
        if (codes.len == codes.items.len) return false;
        codes.items[codes.len] = .init(bytes);
        codes.len += 1;
        return true;
    }

    /// Six bits of register and offset are spread over two bytes in most codes.
    fn addWide(codes: *Codes, value: u16) bool {
        return codes.add(&.{ @intCast(value >> 8), @truncate(value) });
    }

    fn allocate(codes: *Codes, size: u32) bool {
        if (size % 16 != 0) return false;
        const units = size / 16;
        if (units < 1 << 5) return codes.add(&.{@intCast(units)});
        if (units < 1 << 11) return codes.addWide(@intCast(0xc000 | units));
        if (units < 1 << 24) return codes.add(&.{ 0xe0, @intCast(units >> 16), @truncate(units >> 8), @truncate(units) });
        return false;
    }

    /// The stack pointer was `distance` bytes below the frame pointer.
    fn frame(codes: *Codes, distance: u32) bool {
        if (distance == 0) return codes.add(&.{0xe1});
        if (distance % 8 != 0 or distance / 8 > 0xff) return false;
        return codes.add(&.{ 0xe2, @intCast(distance / 8) });
    }

    const nop: []const u8 = &.{0xe3};
};

/// 18 bits, in instructions. A bit less, for a round number.
const max_arm_length = 0x10_0000 - 16;

const sp = 31;
const fp = 29;
const lr = 30;
/// Vector registers follow the others.
const vector = 32;

/// A store of one or two registers relative to the stack pointer.
pub const Store = struct {
    registers: [2]u8,
    count: u8,
    /// Of each register.
    size: u8,
    /// From the stack pointer after the instruction.
    offset: u32,
    /// How far the instruction moves the stack pointer down.
    allocates: u32,

    pub fn decode(word: u32) ?Store {
        if ((word >> 5) & 31 != sp) return null;
        const first: u8 = @intCast(word & 31);
        const second: u8 = @intCast((word >> 10) & 31);
        switch (word & 0xffc0_0000) {
            // stp of x, d and q registers with an offset, then the same with the new stack pointer.
            0xa900_0000, 0x6d00_0000, 0xad00_0000, 0xa980_0000, 0x6d80_0000, 0xad80_0000 => {
                const is_vector = word & (1 << 26) != 0;
                const size: u8 = if (word & 0xc000_0000 == 0x8000_0000 and is_vector) 16 else 8;
                const base: u8 = if (is_vector) vector else 0;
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
                const is_vector = word & (1 << 26) != 0;
                const size: u8 = if (word & 0xc000_0000 == 0) 16 else 8;
                return .{
                    .registers = .{ if (is_vector) vector + first else first, 0 },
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
                const is_vector = word & (1 << 26) != 0;
                const distance: i9 = @bitCast(@as(u9, @truncate(word >> 12)));
                if (distance >= 0) return null;
                return .{
                    .registers = .{ if (is_vector) vector + first else first, 0 },
                    .count = 1,
                    .size = if (word & 0xc000_0000 == 0) 16 else 8,
                    .offset = 0,
                    .allocates = @intCast(-@as(i32, distance)),
                };
            },
            else => return null,
        }
    }

    /// A load of one or two registers relative to the stack pointer, as the store that it undoes.
    fn decodeLoad(word: u32) ?Store {
        const load_bit: u32 = 1 << 22;
        if ((word >> 5) & 31 != sp or word & load_bit == 0) return null;
        const first: u8 = @intCast(word & 31);
        const base: u8 = if (word & (1 << 26) != 0) vector else 0;
        switch (word & 0xffc0_0000) {
            // ldp of x and d registers which then moves the stack pointer.
            0xa8c0_0000, 0x6cc0_0000 => {
                const distance: i7 = @bitCast(@as(u7, @truncate(word >> 15)));
                if (distance <= 0) return null;
                return .{
                    .registers = .{ base + first, base + @as(u8, @intCast((word >> 10) & 31)) },
                    .count = 2,
                    .size = 8,
                    .offset = 0,
                    .allocates = @as(u32, @intCast(distance)) * 8,
                };
            },
            else => {},
        }
        switch (word & 0xffe0_0c00) {
            // ldr of x and d registers which then moves the stack pointer.
            0xf840_0400, 0xfc40_0400 => {
                const distance: i9 = @bitCast(@as(u9, @truncate(word >> 12)));
                if (distance <= 0) return null;
                return .{
                    .registers = .{ base + first, 0 },
                    .count = 1,
                    .size = 8,
                    .offset = 0,
                    .allocates = @intCast(distance),
                };
            },
            else => {},
        }
        const store = decode(word & ~load_bit) orelse return null;
        return if (store.allocates == 0) store else null;
    }

    /// The registers that a function gives back as it found them, as a set.
    pub fn saved(store: Store) u64 {
        var set: u64 = 0;
        for (store.registers[0..store.count]) |register| {
            const is_saved = (register >= 19 and register <= lr) or
                (register >= vector + 8 and register < vector + 16);
            if (is_saved) set |= @as(u64, 1) << @intCast(register);
        }
        return set;
    }

    fn addTo(store: Store, codes: *Codes) bool {
        const a = store.registers[0];
        const x = @as(u16, a) -% 19;
        const d = @as(u16, a) -% (vector + 8);
        const is_vector = a >= vector;
        const set = store.saved();
        const pair = store.count == 2 and store.registers[1] == a + 1 and @popCount(set) == 2 and store.size == 8;

        if (store.allocates > 0) {
            if (store.allocates % 8 != 0) return false;
            const units: u16 = @intCast(store.allocates / 8 - 1);
            if (pair and units < 64) {
                if (a == fp) return codes.add(&.{@intCast(0x80 | units)});
                if (is_vector) return codes.addWide(0xda00 | (d << 6) | units);
                if (a + 1 < fp) return codes.addWide(0xcc00 | (x << 6) | units);
            }
            if (store.count == 1 and set != 0 and units < 32)
                return codes.addWide(if (is_vector) 0xde00 | (d << 5) | units else 0xd400 | (x << 5) | units);
            if (!codes.allocate(store.allocates)) return false;
        } else if (pair and store.offset % 8 == 0 and store.offset / 8 < 64) {
            const units: u16 = @intCast(store.offset / 8);
            if (a == fp) return codes.add(&.{@intCast(0x40 | units)});
            if (is_vector) return codes.addWide(0xd800 | (d << 6) | units);
            if (a + 1 < fp) return codes.addWide(0xc800 | (x << 6) | units);
        }
        // Two registers that do not follow each other have a code each. The system then takes the
        // prologue for longer than it is, which matters only between its first store and its end.
        // Our backends store only neighbours together.
        var added = store.allocates > 0;
        for (store.registers[0..store.count], 0..) |register, i| {
            if (set & (@as(u64, 1) << @intCast(register)) == 0) continue;
            const offset = store.offset + @as(u32, @intCast(i)) * store.size;
            if (offset % 8 != 0 or offset / 8 > 63) return false;
            const units: u16 = @intCast(offset / 8);
            // Of a 16-byte register the lower half counts, which comes first.
            if (!codes.addWide(if (register >= vector)
                0xdc00 | (@as(u16, register - vector - 8) << 6) | units
            else
                0xd000 | (@as(u16, register - 19) << 6) | units)) return false;
            added = true;
        }
        return added or codes.add(Codes.nop);
    }
};

/// The codes for the prologue at the start of `code`: https://learn.microsoft.com/cpp/build/arm64-exception-handling
///
/// Returns false if the function does not touch the stack before its body.
fn describeArm(code: []const u8, codes: *Codes) bool {
    const words = code.len / 4;
    // How far the stack pointer is below that of the caller, and where the frame pointer points.
    var depth: u32 = 0;
    var frame_depth: ?u32 = null;
    var saved: u64 = 0;
    // Whether undoing the last code sets the stack pointer from the frame pointer.
    var anchored = false;
    var i: usize = 0;
    while (i < words) : (i += 1) {
        const word = wordAt(code, i);
        if (Store.decode(word)) |store| {
            const set = store.saved();
            // A register that is saved a second time is only a value.
            if (set & saved != 0) break;
            // Arguments are kept only before there is a frame pointer.
            if (set == 0 and frame_depth != null) break;
            if (!store.addTo(codes)) return false;
            saved |= set;
            depth += store.allocates;
            anchored = false;
        } else if (word & 0xffc0_03ff == 0x9100_03fd) {
            // add x29, sp, #n, which `mov x29, sp` is too.
            const distance = (word >> 10) & 0xfff;
            if (saved & (1 << fp) == 0 or distance > depth) break;
            if (!codes.frame(distance)) return false;
            frame_depth = depth - distance;
            anchored = true;
        } else if (word & 0xff80_03ff == 0xd100_03ff) {
            // sub sp, sp, #n
            const size = ((word >> 10) & 0xfff) << @as(u5, if (word & (1 << 22) != 0) 12 else 0);
            const more = i + 1 < words and if (Store.decode(wordAt(code, i + 1))) |next|
                next.saved() != 0 and next.saved() & saved == 0
            else
                false;
            // With a frame pointer the locals do not matter.
            if (frame_depth != null and !more) break;
            if (!codes.allocate(size)) return false;
            depth += size;
            anchored = false;
        } else break;
    }
    // Everything that comes now can move the stack pointer; the registers are found all the same.
    if (frame_depth) |frame| {
        if (!anchored and !codes.frame(depth - frame)) return false;
    }
    return depth > 0;
}

fn wordAt(code: []const u8, index: usize) u32 {
    return std.mem.readInt(u32, code[index * 4 ..][0..4], .little);
}

/// Adds the code for an instruction that gives a part of the frame back: exactly one, by which the
/// system counts. Returns false for any other instruction.
fn addRestore(word: u32, codes: *Codes) bool {
    if (Store.decodeLoad(word)) |load| {
        if (@popCount(load.saved()) != load.count) return false;
        const before = codes.len;
        return load.addTo(codes) and codes.len == before + 1;
    }
    const immediate = (word >> 10) & 0xfff;
    // add sp, sp, #n
    if (word & 0xff80_03ff == 0x9100_03ff)
        return codes.allocate(immediate << @as(u5, if (word & (1 << 22) != 0) 12 else 0));
    // mov sp, x29
    if (word == 0x9100_03bf) return codes.frame(0);
    // sub sp, x29, #n
    if (word & 0xffc0_03ff == 0xd100_03bf) return codes.frame(immediate);
    return false;
}

const testing = std.testing;

fn expectInfo(machine: Machine, code: []const u8, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var table: Table = .{ .machine = machine };
    defer table.deinit(testing.allocator);
    var buffer: [max_entries]Entry = undefined;
    const entries = try table.add(testing.allocator, arena.allocator(), code, &buffer);
    try testing.expectEqual(@as(usize, 1), entries.len);
    try testing.expectEqual(@as(u32, @intCast(code.len)), entries[0].end);
    try testing.expectEqualSlices(u8, expected, table.info.items);
    // The same again needs no more room.
    const again = try table.add(testing.allocator, arena.allocator(), code, &buffer);
    try testing.expectEqual(@as(u32, 0), again[0].info);
    try testing.expectEqual(expected.len, table.info.items.len);
}

fn expectArm(words: []const u32, codes: []const u8) !void {
    var code: [64 * 4]u8 = undefined;
    for (words, 0..) |word, i| std.mem.writeInt(u32, code[i * 4 ..][0..4], word, .little);
    var expected: [max_info]u8 = undefined;
    const header: u32 = @as(u32, @intCast(words.len)) | (@as(u32, @intCast(codes.len / 4)) << 27);
    std.mem.writeInt(u32, expected[0..4], header, .little);
    @memcpy(expected[4..][0..codes.len], codes);
    try expectInfo(.aarch64, code[0 .. words.len * 4], expected[0 .. 4 + codes.len]);
}

test "a frame of x86-64 with saved registers" {
    try expectInfo(.x86_64, &.{
        0x55, // push rbp
        0x48, 0x89, 0xe5, // mov rbp, rsp
        0x53, // push rbx
        0x41, 0x54, // push r12
        0x48, 0x83, 0xec, 0x20, // sub rsp, 32
        0xc3,
    }, &.{
        1,    7,    7, 0x15,
        7,    0xc4, 0, 0, // r12 at the start of the area
        5,    0x34, 1, 0, // rbx above it
        4,    0x03, // the frame pointer
        4,    0x12, // 16 bytes
        1,    0x50, // rbp
        0,    0,
    });
}

test "a frame of x86-64 without saved registers" {
    try expectInfo(.x86_64, &.{ 0x55, 0x48, 0x8b, 0xec, 0x5d, 0xc3 }, &.{ 1, 4, 2, 5, 4, 3, 1, 0x50 });
}

test "a frame of x86-64 with vector registers" {
    try expectInfo(.x86_64, &.{
        0x55, // push rbp
        0x48, 0x89, 0xe5, // mov rbp, rsp
        0x53, // push rbx
        0x48, 0x83, 0xec, 0x30, // sub rsp, 48
        0x0f, 0x29, 0x75, 0xe0, // movaps [rbp - 32], xmm6
        0x44, 0x0f, 0x29, 0x45, 0xd0, // movaps [rbp - 48], xmm8
        0x48, 0x83, 0xec, 0x20, // sub rsp, 32
        0xc3,
    }, &.{
        1,    18,   9, 0x35,
        18,   0x88, 0, 0, // xmm8 at the start of the area
        13,   0x68, 1, 0, // xmm6 above it
        5,    0x34, 5, 0, // rbx
        4,    0x03, // the frame pointer
        4,    0x52, // 48 bytes
        1,    0x50, // rbp
        0,    0,
    });
}

test "a frame of x86-64 with all registers" {
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(testing.allocator);
    try code.appendSlice(testing.allocator, &.{
        0x55, 0x48, 0x89, 0xe5, 0x53, 0x56, 0x57, 0x41, 0x54, 0x41, 0x55, 0x41, 0x56, 0x41, 0x57,
        0x48, 0x81, 0xec, 0xb0, 0, 0, 0, // sub rsp, 176
    });
    for (6..16) |register| {
        const distance: i32 = -64 - 16 * @as(i32, @intCast(register - 5));
        if (register >= 8) try code.append(testing.allocator, 0x44);
        const field: u8 = @intCast((register & 7) << 3);
        if (distance >= -128) {
            try code.appendSlice(testing.allocator, &.{ 0x0f, 0x29, 0x45 | field, @bitCast(@as(i8, @intCast(distance))) });
        } else {
            var bytes: [7]u8 = .{ 0x0f, 0x29, 0x85 | field, 0, 0, 0, 0 };
            std.mem.writeInt(i32, bytes[3..7], distance, .little);
            try code.appendSlice(testing.allocator, &bytes);
        }
    }
    var buffer: [max_info]u8 = undefined;
    const info = describeX86(code.items, &buffer).?;
    try testing.expectEqual(@as(u8, @intCast(code.items.len)), info[1]);
    // 10 and 7 registers with two codes each, the frame pointer, 2 for 224 bytes, rbp.
    try testing.expectEqual(@as(u8, 38), info[2]);
    try testing.expectEqual(@as(u8, 0xe5), info[3]);
    try testing.expectEqualSlices(u8, &.{ 0xf8, 0, 0 }, info[5..8]);
    try testing.expectEqualSlices(u8, &.{ 4, 0x03, 4, 0x01, 28, 0, 1, 0x50 }, info[4 + 68 ..][0..8]);
}

test "functions without a frame, and room before one" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var table: Table = .{ .machine = .x86_64 };
    defer table.deinit(testing.allocator);
    var buffer: [max_entries]Entry = undefined;
    const none = try table.add(testing.allocator, arena.allocator(), &.{ 0x31, 0xc0, 0xc3 }, &buffer);
    try testing.expectEqual(@as(usize, 0), none.len);
    const entries = try table.add(testing.allocator, arena.allocator(), &.{ 0x90, 0x90, 0x55, 0x48, 0x89, 0xe5, 0x5d, 0xc3 }, &buffer);
    try testing.expectEqualDeep(@as([]const Entry, &.{.{ .begin = 2, .end = 8, .info = 0 }}), entries);
}

test "a frame of the ARM64 optimizer" {
    try expectArm(&.{
        0xa9bf_7bfd, // stp x29, x30, [sp, #-16]!
        0x9100_03fd, // mov x29, sp
        0xd100_43ff, // sub sp, sp, #16
        0xa900_53f3, // stp x19, x20, [sp]
        0xd100_83ff, // sub sp, sp, #32
        0xf900_03f3, // str x19, [sp]
        0xd65f_03c0,
    }, &.{
        0xe2, 2, // the stack pointer was 16 bytes below the frame pointer
        0xc8, 0x00, // x19 and x20
        0x01, // 16 bytes
        0xe1, // the frame pointer
        0x81, // x29 and x30
        0xe4,
    });
}

test "a frame of the older ARM64 backend" {
    try expectArm(&.{
        0xa9bc_57f3, // stp x19, x21, [sp, #-64]!
        0x6d01_27e8, // stp d8, d9, [sp, #16]
        0xa902_7bfd, // stp x29, x30, [sp, #32]
        0xf900_1be0, // str x0, [sp, #48]
        0x9100_83fd, // add x29, sp, #32
        0xd104_03ff, // sub sp, sp, #256
        0xd65f_03c0,
    }, &.{
        0xe2, 4, // the frame pointer is 32 bytes above the stack pointer
        0xe3, // an argument
        0x44, // x29 and x30
        0xd8, 0x02, // d8 and d9
        0xd0, 0x81, // x21
        0xd0, 0x00, // x19
        0x04, // 64 bytes
        0xe4,
    });
}

test "a function of ARM64 without a frame pointer" {
    try expectArm(&.{
        0xd100_43ff, // sub sp, sp, #16
        0xf900_03f3, // str x19, [sp]
        0xf940_0013, // ldr x19, [x0]
        0xd65f_03c0,
    }, &.{ 0xd0, 0x00, 0x01, 0xe4 });
}

test "the end of an ARM64 function" {
    const code: []const u32 = &.{
        0xa9bf_7bfd, // stp x29, x30, [sp, #-16]!
        0x9100_03fd, // mov x29, sp
        0xd100_43ff, // sub sp, sp, #16
        0xa900_53f3, // stp x19, x20, [sp]
        0xd100_83ff, // sub sp, sp, #32
        0xd503_201f,
        0x9100_83ff, // add sp, sp, #32
        0xa940_53f3, // ldp x19, x20, [sp]
        0x9100_43ff, // add sp, sp, #16
        0xa8c1_7bfd, // ldp x29, x30, [sp], #16
        0xd65f_03c0,
    };
    var expected: [20]u8 = .{
        0,    0, 0,    0,
        0xe2, 2, 0xc8, 0x00,
        0x01, 0xe1, 0x81, 0xe4,
        0x02, 0xc8, 0x00, 0x01, // in the order of the instructions
        0x81, 0xe4, 0xe3, 0xe3,
    };
    // One at the end, with its codes from the 9th byte on.
    std.mem.writeInt(u32, expected[0..4], 11 | (1 << 21) | (8 << 22) | (4 << 27), .little);
    try expectInfo(.aarch64, std.mem.sliceAsBytes(code), &expected);
}

test "an ARM64 function with two ends" {
    const code: []const u32 = &.{
        0xa9bf_7bfd, // stp x29, x30, [sp, #-16]!
        0x9100_03fd, // mov x29, sp
        0xa8c1_7bfd, // ldp x29, x30, [sp], #16
        0xd65f_03c0,
        0xa8c1_7bfd, // ldp x29, x30, [sp], #16
        0x1400_0000, // b
    };
    var expected: [16]u8 = undefined;
    std.mem.writeInt(u32, expected[0..4], 6 | (2 << 22) | (1 << 27), .little);
    // Both share the codes of the prologue, without the first.
    std.mem.writeInt(u32, expected[4..8], 2 | (1 << 22), .little);
    std.mem.writeInt(u32, expected[8..12], 4 | (1 << 22), .little);
    expected[12..16].* = .{ 0xe1, 0x81, 0xe4, 0xe3 };
    try expectInfo(.aarch64, std.mem.sliceAsBytes(code), &expected);
}

test "the entries of a large ARM64 function do not cut an epilogue" {
    const code = try testing.allocator.alloc(u8, max_arm_length + 64);
    defer testing.allocator.free(code);
    @memset(code, 0);
    std.mem.writeInt(u32, code[0..4], 0xa9bf_7bfd, .little);
    std.mem.writeInt(u32, code[4..8], 0x9100_03fd, .little);
    std.mem.writeInt(u32, code[max_arm_length - 4 ..][0..4], 0xa8c1_7bfd, .little);
    std.mem.writeInt(u32, code[max_arm_length..][0..4], 0xd65f_03c0, .little);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var table: Table = .{ .machine = .aarch64 };
    defer table.deinit(testing.allocator);
    var buffer: [max_entries]Entry = undefined;
    const entries = try table.add(testing.allocator, arena.allocator(), code, &buffer);
    try testing.expectEqual(@as(usize, 2), entries.len);
    try testing.expectEqual(@as(u32, max_arm_length - 4), entries[0].end);
    try testing.expectEqual(@as(u32, max_arm_length - 4), entries[1].begin);
    // One epilogue, at its first instruction.
    const second = table.info.items[entries[1].info..];
    try testing.expectEqual(@as(u32, 17 | (1 << 22) | (1 << 27)), std.mem.readInt(u32, second[0..4], .little));
    try testing.expectEqual(@as(u32, 2 << 22), std.mem.readInt(u32, second[4..8], .little));
    try testing.expectEqualSlices(u8, &.{ 0xe5, 0xe1, 0x81, 0xe4 }, second[8..12]);
}

test "a large function of ARM64 has several entries" {
    const size = max_arm_length + 64;
    const code = try testing.allocator.alloc(u8, size);
    defer testing.allocator.free(code);
    @memset(code, 0);
    std.mem.writeInt(u32, code[0..4], 0xa9bf_7bfd, .little);
    std.mem.writeInt(u32, code[4..8], 0x9100_03fd, .little);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var table: Table = .{ .machine = .aarch64 };
    defer table.deinit(testing.allocator);
    var buffer: [max_entries]Entry = undefined;
    const entries = try table.add(testing.allocator, arena.allocator(), code, &buffer);
    try testing.expectEqual(@as(usize, 2), entries.len);
    try testing.expectEqual(@as(u32, max_arm_length), entries[1].begin);
    try testing.expectEqual(@as(u32, size), entries[1].end);
    // Its codes come after the end of a prologue that is not there.
    try testing.expectEqualSlices(u8, &.{ 0xe5, 0xe1, 0x81, 0xe4 }, table.info.items[entries[1].info + 4 ..][0..4]);
}
