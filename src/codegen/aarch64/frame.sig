//! How the frame of a finished function is undone from any place in it, for the tables of
//! `Elf2.sig`. It is read from the instructions, so it is the same for both code generators: the
//! prologue is at the start, and what moves the stack pointer back in front of a return or of a
//! tail call is an epilogue, wherever that is.

const std = @import("std");

const fp = 29;
const lr = 30;
const sp = 31;
/// `DW_CFA_AARCH64_negate_ra_state`: from here on the return address is signed, or no longer.
const negate_ra_state = 0x2d;

/// Registers as DWARF counts them: x0 to x30, sp, and v0 is 64.
const vector = 64;
const Place = struct { reg: u8, off: i64 };

const Step = union(enum) {
    /// The stack pointer before the call is this far above a register.
    cfa: Place,
    /// Where the caller's value of a register is, from there.
    saved: Place,
    restored: u8,
    /// The return address is signed, or no longer.
    signed,
    remember,
    recall,
};

/// The registers that a caller finds unchanged.
const kept = [_]u8{ 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, fp, lr, 72, 73, 74, 75, 76, 77, 78, 79 };
const fp_index = 10;
fn indexOf(reg: u8) ?usize {
    return std.mem.findScalar(u8, &kept, reg);
}

const Access = struct {
    load: bool,
    /// Only those of `kept`, with their places from the stack pointer before the instruction.
    parts: [2]struct { index: usize, off: i64 } = undefined,
    n: u8 = 0,
    /// What is added to the stack pointer.
    move: i64 = 0,
};
const Inst = union(enum) {
    sign,
    check,
    hint,
    /// sp += n
    move: i64,
    /// sp = x29 + n
    from_fp: i64,
    /// x29 = sp + n
    frame: i64,
    /// Of memory at the stack pointer.
    access: Access,
    /// A return, or a jump that may be a tail call.
    leave,
    other,
};

/// The instructions of a function. They are read where they are written, and writing a table to the
/// same file may move all of it: only the writer knows where they are now.
const Code = struct {
    w: *const std.Io.Writer,
    from: usize,
    /// How many.
    n: usize,

    fn word(code: Code, i: usize) u32 {
        return std.mem.readInt(u32, code.w.buffered()[code.from + 4 * i ..][0..4], .little);
    }
};

/// `big`: data has its most significant byte first.
fn decode(w: u32, big: bool) Inst {
    if ((w & 0xffff_f01f) == 0xd503_201f) return switch ((w >> 5) & 127) {
        25, 27 => .sign, // paciasp, pacibsp
        29, 31 => .check, // autiasp, autibsp
        else => .hint,
    };
    if (w == 0xd65f_03c0 or (w & 0xffff_fc1f) == 0xd61f_0000 or (w >> 26) == 5) return .leave;
    const d: u8 = @intCast(w & 31);
    const a: u8 = @intCast((w >> 5) & 31);
    if ((w & 0xbf80_0000) == 0x9100_0000) {
        // add, sub with a constant
        const n: i64 = @as(i64, (w >> 10) & 0xfff) << @as(u6, if (((w >> 22) & 1) != 0) 12 else 0);
        const x = if (((w >> 30) & 1) != 0) -n else n;
        if (d == sp and a == sp) return .{ .move = x };
        if (d == sp and a == fp) return .{ .from_fp = x };
        if (d == fp and a == sp) return .{ .frame = x };
        return .other;
    }
    if (a != sp) return .other;
    const floats = ((w >> 26) & 1) != 0;
    const size: u32 = w >> 30;
    if (((w >> 27) & 7) == 5) {
        // Pairs: behind the instruction, at a distance, or in front of it.
        const mode = (w >> 23) & 7;
        if (mode < 1 or mode > 3 or size == 3) return .other;
        const bytes: i64 = if (floats) @as(i64, 4) << @as(u6, @intCast(size)) else if (size == 2) 8 else 4;
        const n = @as(i64, @as(i7, @bitCast(@as(u7, @truncate(w >> 15))))) * bytes;
        var x: Access = .{ .load = ((w >> 22) & 1) != 0, .move = if (mode == 2) 0 else n };
        for ([2]u8{ d, @intCast((w >> 10) & 31) }, 0..) |reg, k|
            put(&x, reg, floats, bytes, (if (mode == 1) 0 else n) + bytes * @as(i64, @intCast(k)), big);
        return .{ .access = x };
    }
    if (((w >> 27) & 7) != 7) return .other;
    const opc = (w >> 22) & 3;
    if (!floats and size == 3 and opc >= 2) return .other; // prfm
    const wide = floats and size == 0 and opc >= 2;
    const bytes: i64 = if (wide) 16 else @as(i64, 1) << @as(u6, @intCast(size));
    var x: Access = .{ .load = (opc & 1) != 0 or (!floats and opc >= 2) };
    if (((w >> 24) & 3) == 1) {
        put(&x, d, floats, bytes, @as(i64, (w >> 10) & 0xfff) * bytes, big);
        return .{ .access = x };
    }
    if (((w >> 24) & 3) != 0 or ((w >> 21) & 1) != 0) return .other;
    const n: i64 = @as(i9, @bitCast(@as(u9, @truncate(w >> 12))));
    switch ((w >> 10) & 3) {
        0 => put(&x, d, floats, bytes, n, big),
        1 => {
            x.move = n;
            put(&x, d, floats, bytes, 0, big);
        },
        3 => {
            x.move = n;
            put(&x, d, floats, bytes, n, big);
        },
        else => return .other,
    }
    return .{ .access = x };
}
fn put(x: *Access, d: u8, floats: bool, bytes: i64, off: i64, big: bool) void {
    if (bytes < 8) return;
    const index = indexOf(if (floats) vector + d else d) orelse return;
    // Of a whole vector register callers want the lower half.
    x.parts[x.n] = .{ .index = index, .off = if (bytes == 16 and big) off + 8 else off };
    x.n += 1;
}

const Frame = struct {
    cfa: Place = .{ .reg = sp, .off = 0 },
    /// From the stack pointer up to that place. In a function that computes its stack pointer it is
    /// only right in the prologue.
    depth: i64 = 0,
    saved: [kept.len]?i64 = @splat(null),
    signed: bool = false,
    big: bool,

    /// The place of the jump if an epilogue begins at `i`.
    fn epilogue(f: *const Frame, code: Code, i: usize) ?usize {
        var end = i;
        while (true) : (end += 1) {
            if (end >= code.n) return null;
            switch (decode(code.word(end), f.big)) {
                .check, .move, .from_fp => {},
                .access => |x| if (!x.load or x.n == 0 or x.move < 0) return null,
                .leave => break,
                else => return null,
            }
        }
        if (end == i) return null;
        // At its end the stack pointer is as it came.
        var depth: i64 = 0;
        var known = true;
        var framed = f.cfa.reg == sp;
        var k = end;
        while (k > i) {
            k -= 1;
            if (!known) return null;
            switch (decode(code.word(k), f.big)) {
                .check => if (!f.signed) return null,
                .move => |n| {
                    if (n < 0) return null;
                    depth += n;
                },
                .from_fp => |n| {
                    if (f.cfa.reg != fp or f.cfa.off - n != depth) return null;
                    known = false;
                },
                .access => |x| {
                    depth += x.move;
                    for (x.parts[0..x.n]) |p| {
                        // Others are values of the function itself.
                        const slot = f.saved[p.index] orelse return null;
                        if (slot != p.off - depth) return null;
                        if (p.index == fp_index) framed = true;
                    }
                },
                else => unreachable,
            }
        }
        if (!framed or (f.cfa.reg == sp and depth != f.depth)) return null;
        return end;
    }
    /// From the stack pointer in front of instruction `i` of an epilogue.
    fn rest(f: *const Frame, code: Code, i: usize, end: usize) i64 {
        var n: i64 = 0;
        for (i..end) |k| n += switch (decode(code.word(k), f.big)) {
            .move => |x| x,
            .access => |x| x.move,
            else => 0,
        };
        return n;
    }

    fn undo(f: *const Frame, code: Code, i: usize, end: usize, base: u32, sink: anytype) !void {
        var reg = f.cfa.reg;
        var saved = f.saved;
        for (i..end) |k| {
            const at = offsetOf(base, k + 1);
            const x = decode(code.word(k), f.big);
            const moves = switch (x) {
                .move, .from_fp => true,
                .access => |y| y.move != 0,
                else => false,
            };
            const depth = f.rest(code, k + 1, end);
            if (x == .access) for (x.access.parts[0..x.access.n]) |p| {
                // Where x29 is the caller's again it no longer leads to the frame.
                if (p.index == fp_index and reg == fp) {
                    reg = sp;
                    if (!moves) try sink.step(at, .{ .cfa = .{ .reg = sp, .off = depth } });
                }
            };
            if (moves and reg == sp) try sink.step(at, .{ .cfa = .{ .reg = sp, .off = depth } });
            // The old values stay in memory as long as the stack pointer is below them.
            if (moves) for (&saved, kept) |*slot, r| if (slot.*) |y| if (y < -depth) {
                slot.* = null;
                try sink.step(at, .{ .restored = r });
            };
            if (x == .check) try sink.step(at, .signed);
        }
    }

    /// The stack pointer moves by `n` outside of an epilogue.
    fn moved(f: *Frame, n: i64, at: u32, sink: anytype) !void {
        if (n == 0 or n > f.depth) return;
        f.depth -= n;
        if (f.cfa.reg == sp) {
            f.cfa.off = f.depth;
            try sink.step(at, .{ .cfa = f.cfa });
        }
        // Inline assembly may save and restore for itself.
        if (n > 0) for (&f.saved, kept) |*s, r| if (s.*) |x| {
            if (x >= -f.depth or (f.cfa.reg == fp and (r == fp or r == lr))) continue;
            s.* = null;
            try sink.step(at, .{ .restored = r });
        };
    }
};

/// The offset of instruction `i`.
fn offsetOf(base: u32, i: usize) u32 {
    return base + 4 * @as(u32, @intCast(i));
}

/// `base`: how many bytes are in front of `code` in the function.
fn follow(code: Code, base: u32, big: bool, sink: anytype) !void {
    var f: Frame = .{ .big = big };
    var first = true;
    var prologue = true;
    const n = code.n;
    var i: usize = 0;
    while (i < n) {
        if (f.epilogue(code, i)) |end| {
            // Other blocks behind it still have the frame.
            const more = end + 1 < n;
            if (more) try sink.step(offsetOf(base, i), .remember);
            try f.undo(code, i, end, base, sink);
            if (more) try sink.step(offsetOf(base, end + 1), .recall);
            first = false;
            prologue = false;
            i = end + 1;
            continue;
        }
        const at = offsetOf(base, i + 1);
        const inst = decode(code.word(i), big);
        i += 1;
        switch (inst) {
            .hint => continue,
            .sign => if (first) {
                f.signed = true;
                try sink.step(at, .signed);
            },
            .move => |x| {
                try f.moved(x, at, sink);
                if (x > 0) prologue = false;
            },
            .access => |x| {
                const depth = f.depth;
                try f.moved(x.move, at, sink);
                if (x.load) prologue = false;
                if (prologue) for (x.parts[0..x.n]) |p| {
                    const off = p.off - depth;
                    if (f.saved[p.index] != null or off >= 0 or @mod(off, 8) != 0) continue;
                    f.saved[p.index] = off;
                    try sink.step(at, .{ .saved = .{ .reg = kept[p.index], .off = off } });
                };
            },
            .frame => |x| if (prologue and f.cfa.reg == sp and f.saved[fp_index] != null) {
                f.cfa = .{ .reg = fp, .off = f.depth - x };
                try sink.step(at, .{ .cfa = f.cfa });
            } else {
                prologue = false;
            },
            .check, .from_fp, .leave, .other => prologue = false,
        }
        first = false;
    }
}

/// `D`: a pointer to what writes the entry of a function.
fn Writer(comptime D: type) type {
    return struct {
        d: D,
        now: Place = .{ .reg = sp, .off = 0 },
        before: [2]Place = undefined,
        n: u8 = 0,

        fn step(w: *@This(), at: u32, x: Step) !void {
            switch (x) {
                .cfa => |r| {
                    w.now = r;
                    try w.d.genCfa(at, .{ .def_cfa = .{ .reg = r.reg, .off = r.off } });
                },
                .saved => |r| try w.d.genCfa(at, .{ .offset = .{ .reg = r.reg, .off = r.off } }),
                .restored => |r| try w.d.genCfa(at, .{ .restore = r }),
                .signed => try w.d.genCfa(at, .{ .escape = &.{negate_ra_state} }),
                .remember => {
                    w.before[w.n] = w.now;
                    w.n += 1;
                    try w.d.genCfa(at, .remember_state);
                },
                .recall => {
                    w.n -= 1;
                    w.now = w.before[w.n];
                    try w.d.genCfa(at, .restore_state);
                    // The table's writer does not go back to the old state itself.
                    try w.d.genCfa(at, .{ .def_cfa = .{ .reg = w.now.reg, .off = w.now.off } });
                },
            }
        }
    };
}

/// `d`: `*Dwarf2.WipFunc` or `*Dwarf2.WipFunc.Debug`. `code` has written the function. Its first `shell` bytes are another
/// function that calls the rest, see `../shell.sig`.
pub fn describe(d: anytype, code: *const std.Io.Writer, shell: u32, big: bool) !void {
    var w: Writer(@TypeOf(d)) = .{ .d = d };
    if (shell != 0) {
        try w.step(0, .remember);
        try follow(.{ .w = code, .from = 0, .n = shell / 4 }, 0, big, &w);
        try w.step(shell, .recall);
    }
    try follow(.{ .w = code, .from = shell, .n = (code.end - shell) / 4 }, shell, big, &w);
}
/// Nobody knows the frame of this function: callers end there.
pub fn describeUnknown(d: anytype) !void {
    try d.genCfa(0, .{ .undefined = lr });
}

const Expected = struct {
    steps: []const struct { u32, Step },
    n: usize = 0,

    fn step(e: *Expected, at: u32, x: Step) !void {
        try std.testing.expect(e.n < e.steps.len);
        try std.testing.expectEqualDeep(e.steps[e.n], .{ at, x });
        e.n += 1;
    }
};
fn expectSteps(big: bool, words: []const u32, steps: @FieldType(Expected, "steps")) !void {
    var buf: [256]u8 = undefined;
    for (words, 0..) |x, i| std.mem.writeInt(u32, buf[4 * i ..][0..4], x, .little);
    var e: Expected = .{ .steps = steps };
    const w: std.Io.Writer = .{ .vtable = undefined, .buffer = &buf, .end = 4 * words.len };
    try follow(.{ .w = &w, .from = 0, .n = words.len }, 0, big, &e);
    try std.testing.expectEqual(steps.len, e.n);
}

test "a frame, and code behind the return" {
    try expectSteps(false, &.{
        0xd503_233f, // paciasp
        0xa9bf_7bfd, // stp x29, x30, [sp, #-0x10]!
        0x9100_03fd, // mov x29, sp
        0xd100_83ff, // sub sp, sp, #0x20
        0xa900_53f3, // stp x19, x20, [sp]
        0xfd00_0be8, // str d8, [sp, #0x10]
        0xd101_03ff, // sub sp, sp, #0x40
        0xf900_07e0, // str x0, [sp, #0x8]
        0xb400_0140, // cbz x0, 0x48
        0xf940_07f3, // ldr x19, [sp, #0x8]
        0x9101_03ff, // add sp, sp, #0x40
        0xa940_53f3, // ldp x19, x20, [sp]
        0xfd40_0be8, // ldr d8, [sp, #0x10]
        0x9100_83ff, // add sp, sp, #0x20
        0xa8c1_7bfd, // ldp x29, x30, [sp], #0x10
        0xd503_23bf, // autiasp
        0xd65f_03c0, // ret
        0x9400_0000, // bl 0x44
        0xd43e_0000, // brk #0xf000
    }, &.{
        .{ 4, .signed },
        .{ 8, .{ .cfa = .{ .reg = 31, .off = 16 } } },
        .{ 8, .{ .saved = .{ .reg = 29, .off = -16 } } },
        .{ 8, .{ .saved = .{ .reg = 30, .off = -8 } } },
        .{ 12, .{ .cfa = .{ .reg = 29, .off = 16 } } },
        .{ 20, .{ .saved = .{ .reg = 19, .off = -48 } } },
        .{ 20, .{ .saved = .{ .reg = 20, .off = -40 } } },
        .{ 24, .{ .saved = .{ .reg = 72, .off = -32 } } },
        .{ 40, .remember },
        .{ 56, .{ .restored = 19 } },
        .{ 56, .{ .restored = 20 } },
        .{ 56, .{ .restored = 72 } },
        .{ 60, .{ .cfa = .{ .reg = 31, .off = 0 } } },
        .{ 60, .{ .restored = 29 } },
        .{ 60, .{ .restored = 30 } },
        .{ 64, .signed },
        .{ 68, .recall },
    });
}

test "a function without x29, two ways out" {
    try expectSteps(false, &.{
        0xd100_43ff, // sub sp, sp, #0x10
        0xf900_03f3, // str x19, [sp]
        0xa9bf_7fe9, // stp x9, xzr, [sp, #-0x10]!
        0xa8c1_7fe9, // ldp x9, xzr, [sp], #0x10
        0xb400_0080, // cbz x0, 0x6c
        0xf940_03f3, // ldr x19, [sp]
        0x9100_43ff, // add sp, sp, #0x10
        0x1400_0000, // b 0x68
        0x17ff_ffff, // b 0x68
    }, &.{
        .{ 4, .{ .cfa = .{ .reg = 31, .off = 16 } } },
        .{ 8, .{ .saved = .{ .reg = 19, .off = -16 } } },
        .{ 12, .{ .cfa = .{ .reg = 31, .off = 32 } } },
        .{ 16, .{ .cfa = .{ .reg = 31, .off = 16 } } },
        .{ 20, .remember },
        .{ 28, .{ .cfa = .{ .reg = 31, .off = 0 } } },
        .{ 28, .{ .restored = 19 } },
        .{ 32, .recall },
    });
}

test "the order of the other code generator, a stack pointer that is computed" {
    try expectSteps(false, &.{
        0xd503_201f, // nop
        0xa9bb_53f3, // stp x19, x20, [sp, #-0x50]!
        0x6d01_27e8, // stp d8, d9, [sp, #0x10]
        0x3d80_0bea, // str q10, [sp, #0x20]
        0xa903_7bfd, // stp x29, x30, [sp, #0x30]
        0xa904_07e0, // stp x0, x1, [sp, #0x40]
        0x9100_c3fd, // add x29, sp, #0x30
        0xd100_43f0, // sub x16, sp, #0x10
        0x927b_ea1f, // and sp, x16, #0xffffffffffffffe0
        0xa9bd_5bf5, // stp x21, x22, [sp, #-0x30]!
        0xa8c3_5bf5, // ldp x21, x22, [sp], #0x30
        0xd100_c3bf, // sub sp, x29, #0x30
        0xa943_7bfd, // ldp x29, x30, [sp, #0x30]
        0x3dc0_0bea, // ldr q10, [sp, #0x20]
        0x6d41_27e8, // ldp d8, d9, [sp, #0x10]
        0xa8c5_53f3, // ldp x19, x20, [sp], #0x50
        0xd65f_03c0, // ret
    }, &.{
        .{ 8, .{ .cfa = .{ .reg = 31, .off = 80 } } },
        .{ 8, .{ .saved = .{ .reg = 19, .off = -80 } } },
        .{ 8, .{ .saved = .{ .reg = 20, .off = -72 } } },
        .{ 12, .{ .saved = .{ .reg = 72, .off = -64 } } },
        .{ 12, .{ .saved = .{ .reg = 73, .off = -56 } } },
        .{ 16, .{ .saved = .{ .reg = 74, .off = -48 } } },
        .{ 20, .{ .saved = .{ .reg = 29, .off = -32 } } },
        .{ 20, .{ .saved = .{ .reg = 30, .off = -24 } } },
        .{ 28, .{ .cfa = .{ .reg = 29, .off = 32 } } },
        .{ 52, .{ .cfa = .{ .reg = 31, .off = 80 } } },
        .{ 64, .{ .cfa = .{ .reg = 31, .off = 0 } } },
        .{ 64, .{ .restored = 19 } },
        .{ 64, .{ .restored = 20 } },
        .{ 64, .{ .restored = 29 } },
        .{ 64, .{ .restored = 30 } },
        .{ 64, .{ .restored = 72 } },
        .{ 64, .{ .restored = 73 } },
        .{ 64, .{ .restored = 74 } },
    });
}

test "whole vector registers" {
    // stp x29, x30, [sp, #-32]!; str q10, [sp, #16]
    const words: []const u32 = &.{ 0xa9be_7bfd, 0x3d80_07ea };
    for ([_]bool{ false, true }) |big| try expectSteps(big, words, &.{
        .{ 4, .{ .cfa = .{ .reg = 31, .off = 32 } } },
        .{ 4, .{ .saved = .{ .reg = 29, .off = -32 } } },
        .{ 4, .{ .saved = .{ .reg = 30, .off = -24 } } },
        .{ 8, .{ .saved = .{ .reg = 74, .off = if (big) -8 else -16 } } },
    });
}

test "other instructions" {
    // The function's own values, in registers of the caller that it has not saved.
    try expectSteps(false, &.{ 0xf940_07f3, 0xd65f_03c0 }, &.{}); // ldr x19, [sp, #8]; ret
    try expectSteps(false, &.{ 0xb400_0040, 0xf900_07f3, 0xd65f_03c0 }, &.{}); // cbz x0, .+8; str x19, [sp, #8]; ret
    // It only signs the return address.
    try expectSteps(false, &.{ 0xd503_233f, 0xd503_23bf, 0xd65f_03c0 }, &.{ .{ 4, .signed }, .{ 8, .signed } });
    // Inline assembly that saves and restores for itself, in a function without a frame.
    try expectSteps(false, &.{ 0xa9bf_53f3, 0xd503_201f, 0xa8c1_53f3, 0xd43e_0000 }, &.{ // stp x19, x20, [sp, #-16]!; nop; ldp; brk
        .{ 4, .{ .cfa = .{ .reg = 31, .off = 16 } } },
        .{ 4, .{ .saved = .{ .reg = 19, .off = -16 } } },
        .{ 4, .{ .saved = .{ .reg = 20, .off = -8 } } },
        .{ 12, .{ .cfa = .{ .reg = 31, .off = 0 } } },
        .{ 12, .{ .restored = 19 } },
        .{ 12, .{ .restored = 20 } },
    });
    try std.testing.expectEqual(-4096, decode(0xd140_07ff, false).move); // sub sp, sp, #1, lsl #12
    try std.testing.expectEqual(-8, decode(0xf81f_87f3, false).access.move); // str x19, [sp], #-8
    try std.testing.expectEqual(0, decode(0xb81f_0ff3, false).access.n); // str w19, [sp, #-16]!
    for ([_]u32{ 0x8b21_63ff, 0xf940_0433, 0x1100_23fd }) |w| try std.testing.expect(decode(w, false) == .other); // add sp, sp, x1; ldr x19, [x1, #8]; add w29, wsp, #8
}
