//! How large the frame of a function is, for its `S_FRAMEPROC`. Like the unwind information next
//! door, it is read from the prologue that one of our backends wrote.

const std = @import("std");
const unwind = @import("unwind.sig");

pub const Frame = struct {
    /// Bytes below the saved registers.
    locals: u32 = 0,
    /// Bytes of the registers that the function gives back as it found them.
    saved: u32 = 0,
    /// Whether it has a frame pointer.
    pointer: bool = false,
};

/// Null: the size depends on where the stack is, or is not found.
pub fn of(machine: unwind.Machine, code: []const u8) ?Frame {
    return switch (machine) {
        .x86_64 => ofX86(code),
        .aarch64 => ofArm(code),
    };
}

const Bytes = struct {
    all: []const u8,
    at: usize = 0,

    fn take(b: *Bytes, start: []const u8) bool {
        if (!std.mem.startsWith(u8, b.all[b.at..], start)) return false;
        b.at += start.len;
        return true;
    }
    fn word(b: *Bytes) ?u32 {
        if (b.all.len - b.at < 4) return null;
        defer b.at += 4;
        return std.mem.readInt(u32, b.all[b.at..][0..4], .little);
    }
};

///     push rbp; mov rbp, rsp; push ...; [and rsp, ...]; [sub rsp, ...]
///
/// A frame of more than a page is touched first, or its size is in a register.
fn ofX86(code: []const u8) ?Frame {
    var b: Bytes = .{ .all = code };
    while (b.take(&.{0x90})) {}
    if (!b.take(&.{0x55})) return .{};
    if (!b.take(&.{ 0x48, 0x89, 0xe5 }) and !b.take(&.{ 0x48, 0x8b, 0xec })) return .{};
    var frame: Frame = .{ .saved = 8, .pointer = true };
    while (b.at < code.len) {
        const extended = code[b.at] == 0x41;
        const op_at = b.at + @intFromBool(extended);
        if (op_at >= code.len or code[op_at] & 0xf8 != 0x50) break;
        const register = code[op_at] & 7;
        if (!extended and (register == 4 or register == 5)) break;
        b.at = op_at + 1;
        frame.saved += 8;
    }
    // and rsp, ...
    if (b.take(&.{ 0x48, 0x83, 0xe4 }) or b.take(&.{ 0x48, 0x81, 0xe4 })) return null;
    // sub rsp, imm8
    if (b.take(&.{ 0x48, 0x83, 0xec })) {
        if (b.at == code.len or code[b.at] >= 0x80) return null;
        frame.locals = code[b.at];
        return frame;
    }
    // test [rsp - ...], esp
    var touches = false;
    while (b.take(&.{ 0x85, 0xa4, 0x24 })) {
        const distance = b.word() orelse return null;
        // A positive one is an access of the body.
        if (distance < 0x8000_0000) return if (touches) null else frame;
        touches = true;
    }
    // sub rsp, imm32
    if (b.take(&.{ 0x48, 0x81, 0xec })) {
        frame.locals = b.word() orelse return null;
        return frame;
    }
    if (touches) return null;
    // mov r, imm32; sub rsp, r
    var c = b;
    const extended = c.take(&.{0x41});
    if (c.at < code.len and code[c.at] & 0xf8 == 0xb8) {
        const register = code[c.at] & 7;
        c.at += 1;
        const size = c.word() orelse return frame;
        const rex: u8 = if (extended) 0x4c else 0x48;
        const rex_other: u8 = if (extended) 0x49 else 0x48;
        if (c.take(&.{ rex, 0x29, 0xc4 | (register << 3) }) or c.take(&.{ rex_other, 0x2b, 0xe0 | register }))
            frame.locals = size;
    }
    return frame;
}

fn ofArm(code: []const u8) ?Frame {
    const nop = 0xd503_201f;
    const fp = 29;
    const words = code.len / 4;
    var i: usize = 0;
    while (i < words and wordAt(code, i) == nop) i += 1;

    var frame: Frame = .{};
    var depth: u32 = 0;
    var saved: u64 = 0;
    while (i < words) : (i += 1) {
        const word = wordAt(code, i);
        if (unwind.Store.decode(word)) |store| {
            const set = store.saved();
            // What is saved again is only a value, and so is what has no place in the frame yet.
            if (set & saved != 0 or (set == 0 and frame.pointer)) break;
            saved |= set;
            depth += store.allocates;
        } else if (word & 0xffc0_03ff == 0x9100_03fd) {
            // add x29, sp, #n
            if (saved & (1 << fp) == 0) break;
            frame.pointer = true;
        } else if (word & 0xff80_03ff == 0xd100_03ff) {
            // sub sp, sp, #n
            depth += ((word >> 10) & 0xfff) << @as(u5, if (word & (1 << 22) != 0) 12 else 0);
        } else if (word == 0xf940_03ff) {
            // ldr xzr, [sp]: touches the page
        } else if (i + 2 < words and wordAt(code, i + 1) == 0xd140_07ff and wordAt(code, i + 2) == 0xd100_0631) {
            // mov x17, #n; then a loop: sub sp, sp, #4096; sub x17, x17, #1; ldr; cbnz
            if (word & 0xffe0_001f != 0xd280_0011) return null;
            depth += ((word >> 5) & 0xffff) << 12;
            i += 4;
        } else break;
    }
    // and sp, x, #n: the size depends on where the stack was.
    for (i..@min(i + 4, words)) |k| {
        if (wordAt(code, k) & 0xff80_001f == 0x9200_001f) return null;
    }
    frame.saved = 8 * @as(u32, @popCount(saved));
    frame.locals = depth -| frame.saved;
    return frame;
}

fn wordAt(code: []const u8, index: usize) u32 {
    return std.mem.readInt(u32, code[index * 4 ..][0..4], .little);
}

const expectEqualDeep = std.testing.expectEqualDeep;

test "frames of x86-64" {
    try expectEqualDeep(@as(?Frame, .{}), of(.x86_64, &.{ 0x31, 0xc0, 0xc3 }));
    try expectEqualDeep(@as(?Frame, .{ .saved = 8, .pointer = true }), of(.x86_64, &.{ 0x55, 0x48, 0x89, 0xe5, 0x5d, 0xc3 }));
    const pushes = [_]u8{ 0x55, 0x48, 0x89, 0xe5, 0x53, 0x41, 0x54 };
    const small: ?Frame = .{ .locals = 0x20, .saved = 24, .pointer = true };
    try expectEqualDeep(small, of(.x86_64, &pushes ++ [_]u8{ 0x48, 0x83, 0xec, 0x20, 0xc3 }));
    const touched: ?Frame = .{ .locals = 0x1810, .saved = 24, .pointer = true };
    try expectEqualDeep(touched, of(.x86_64, &pushes ++ [_]u8{
        0x85, 0xa4, 0x24, 0x00, 0xf0, 0xff, 0xff, // test [rsp - 4096], esp
        0x48, 0x81, 0xec, 0x10, 0x18, 0x00, 0x00, // sub rsp, 0x1810
    }));
    const large: ?Frame = .{ .locals = 0x10_0000, .saved = 24, .pointer = true };
    try expectEqualDeep(large, of(.x86_64, &pushes ++ [_]u8{
        0x41, 0xba, 0x00, 0x00, 0x10, 0x00, // mov r10d, 0x100000
        0x4c, 0x29, 0xd4, // sub rsp, r10
    }));
    try expectEqualDeep(@as(?Frame, null), of(.x86_64, &pushes ++ [_]u8{ 0x48, 0x83, 0xe4, 0xc0 }));
}

fn ofWords(comptime words: []const u32) ?Frame {
    var code: [words.len * 4]u8 = undefined;
    for (words, 0..) |word, i| std.mem.writeInt(u32, code[i * 4 ..][0..4], word, .little);
    return of(.aarch64, &code);
}

test "frames of ARM64" {
    try expectEqualDeep(@as(?Frame, .{ .locals = 32, .saved = 32, .pointer = true }), ofWords(&.{
        0xa9bf_7bfd, // stp x29, x30, [sp, #-16]!
        0x9100_03fd, // mov x29, sp
        0xd100_43ff, // sub sp, sp, #16
        0xa900_53f3, // stp x19, x20, [sp]
        0xd100_83ff, // sub sp, sp, #32
        0xf900_03f3, // str x19, [sp]
        0xd65f_03c0,
    }));
    try expectEqualDeep(@as(?Frame, .{ .locals = 0x5010, .saved = 16, .pointer = true }), ofWords(&.{
        0xa9bf_7bfd,
        0x9100_03fd,
        0xd280_00b1, // mov x17, #5
        0xd140_07ff, // sub sp, sp, #4096
        0xd100_0631, // sub x17, x17, #1
        0xf940_03ff, // ldr xzr, [sp]
        0xb5ff_ffb1, // cbnz x17
        0xd100_43ff, // sub sp, sp, #16
        0xd65f_03c0,
    }));
    try expectEqualDeep(@as(?Frame, null), ofWords(&.{
        0xa9bf_7bfd,
        0x9100_03fd,
        0xd101_03f0, // sub x16, sp, #64
        0x927a_e61f, // and sp, x16, #-64
        0xd65f_03c0,
    }));
}
