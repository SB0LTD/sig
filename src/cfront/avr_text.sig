//! A finished function for AVR as assembly text.
//!
//! What names nothing is written as the words it is. A conditional jump reaches 64 words, so the
//! places are measured here, with at most a few bytes too many, and one that may not reach becomes
//! two. The backend knows no function that moves its stack pointer: where `alloca` does, the frame
//! has a byte of its own, so that the way out takes the stack pointer from Y, and no call may have
//! arguments on the stack, which would be put where they are not.

const std = @import("std");
const opt = @import("sig_opt");
const ir = opt.ir;
const none = ir.none;
const cpu = opt.avr;
const as = cpu.as;
const Loc = ir.Loc;
const Lower = @import("Lower.sig");
const Module = @import("Module.sig");
const machine = @import("machine.sig");
const x86_64 = @import("x86_64_text.sig");
const Around = x86_64.Around;
const Error = Module.Error;

const Text = struct {
    const Mark = struct {
        at: u32,
        what: union(enum) { block: u32, frame: cpu.Unwind.Op },
    };

    l: *Lower,
    m: *Module,
    number: u32,
    items: std.ArrayList(cpu.Item) = .empty,
    marks: std.ArrayList(Mark) = .empty,
    loc: u32 = 0,

    fn p(t: *Text, comptime fmt: []const u8, args: anytype) Error!void {
        return t.m.print(fmt, args);
    }
    fn here(t: *const Text) u32 {
        return @intCast(t.items.items.len);
    }
    pub fn label(t: *Text, b: u32) Error!void {
        try t.marks.append(t.l.arena, .{ .at = t.here(), .what = .{ .block = b } });
    }
    pub fn frame(t: *Text, op: cpu.Unwind.Op) Error!void {
        if (t.m.hasCfi()) try t.marks.append(t.l.arena, .{ .at = t.here(), .what = .{ .frame = op } });
    }
    pub fn item(t: *Text, m: cpu.Item) Error!void {
        try t.items.append(t.l.arena, m);
    }

    /// The most bytes that this becomes, for a jump without what makes it longer.
    fn sizeOf(t: *Text, m: *const cpu.Item) u32 {
        if (m.kind == .jump) return 2;
        if (m.kind != .call) return 4;
        const s = &t.m.syms.items[m.sym];
        if (s.kind != .blob) return 4;
        // An `asm`: one instruction a line.
        var n: u32 = 4;
        for (s.text) |c| {
            if (c == '\n' or c == '$') n += 4;
        }
        for ([_][]const u8{ ".rept", ".space", ".skip", ".zero", ".org", ".fill", ".incbin", ".irp", ".macro", ".align", ".balign", ".p2align", ".ascii", ".string", ".quad", ".byte", ".word", ".long" }) |x| {
            if (std.mem.find(u8, s.text, x) != null) return 1 << 21;
        }
        return n;
    }

    const Size = enum(u8) {
        /// As it is.
        short,
        /// The opposite one over an rjmp.
        middle,
        /// jmp
        long,
    };
    fn finish(t: *Text) Error!void {
        const arena = t.l.arena;
        const list = t.items.items;
        const at = try arena.alloc(i64, list.len + 1);
        const sizes = try arena.alloc(Size, list.len);
        @memset(sizes, .short);
        var blocks: std.AutoHashMapUnmanaged(u32, u32) = .empty;
        for (t.marks.items) |x| switch (x.what) {
            .block => |b| try blocks.put(arena, b, x.at),
            else => {},
        };
        var again = true;
        while (again) {
            again = false;
            var n: i64 = 0;
            for (list, sizes, 0..) |*m, z, k| {
                at[k] = n;
                n += t.sizeOf(m) + @as(u32, switch (z) {
                    .short => 0,
                    .middle => 2,
                    .long => 4,
                });
            }
            at[list.len] = n;
            for (list, sizes, 0..) |*m, *z, k| if (m.kind == .jump and z.* != .long) {
                const to = blocks.get(m.sym) orelse return error.Unsupported; // a block that was never printed
                // From behind the instruction, and some more for what may stand between.
                const x = at[to] - at[k];
                const reach: i64 = if (z.* == .short and m.op != .rjmp) 120 else 4000;
                if (x > -reach and x < reach) continue;
                z.* = if (z.* == .short and m.op != .rjmp) .middle else .long;
                again = true;
            };
        }
        var next: usize = 0;
        for (0..list.len + 1) |k| {
            while (next < t.marks.items.len and t.marks.items[next].at == k) : (next += 1) switch (t.marks.items[next].what) {
                .block => |b| try t.p(".LBB{d}_{d}:\n", .{ t.number, b }),
                .frame => |op| try t.unwind(op),
            };
            if (k == list.len) break;
            const m = &list[k];
            if (m.loc != t.loc and m.loc != 0 and t.m.o.debug_lines) {
                t.loc = m.loc;
                const where = t.l.locs.items[m.loc - 1];
                try t.p("\t.loc {d} {d} 0\n", .{ try t.m.fileNumber(where.file), where.line });
            }
            switch (m.kind) {
                .plain => {
                    const words = as.encode(.{ .op = m.op, .d = m.d, .r = m.r, .k = m.k }) catch return error.Unsupported;
                    for (words.slice()) |w| try t.p("\t.word 0x{x:0>4}\n", .{w});
                },
                .jump => try t.jump(m, sizes[k], k),
                .call => try t.call(m),
                .sym => try t.symbol(m),
            }
        }
    }
    fn unwind(t: *Text, op: cpu.Unwind.Op) Error!void {
        switch (op) {
            .cfa => |x| try t.p("\t.cfi_def_cfa {d}, {d}\n", .{ x.reg, x.off }),
            .saved => |x| try t.p("\t.cfi_offset {d}, {d}\n", .{ x.reg, x.off }),
            .remember => try t.p("\t.cfi_remember_state\n", .{}),
            .recall => try t.p("\t.cfi_restore_state\n", .{}),
        }
    }
    fn jump(t: *Text, m: *const cpu.Item, z: Size, k: usize) Error!void {
        const n = t.number;
        // Devices without jmp have no more memory than rjmp reaches.
        if (z == .long and !t.m.avr.far) return error.Unsupported;
        const far = if (z == .long) "jmp" else "rjmp";
        if (m.op == .rjmp) return t.p("\t{s} .LBB{d}_{d}\n", .{ far, n, m.sym });
        const set = m.op == .brbs;
        if (!set and m.op != .brbc) return error.Unsupported;
        if (z == .short) return t.p("\t{s} {d}, .LBB{d}_{d}\n", .{ if (set) "brbs" else "brbc", m.r, n, m.sym });
        try t.p("\t{s} {d}, .LO{d}_{d}\n\t{s} .LBB{d}_{d}\n.LO{d}_{d}:\n", .{ if (set) "brbc" else "brbs", m.r, n, k, far, n, m.sym, n, k });
    }
    fn call(t: *Text, m: *const cpu.Item) Error!void {
        const s = &t.m.syms.items[m.sym];
        if (s.kind == .blob) return x86_64.writeBlob(t.m, s.text, 0);
        const last = m.op == .jmp or m.op == .rjmp;
        try t.p("\t{s} {s}\n", .{ if (t.m.avr.far) (if (last) "jmp" else "call") else if (last) "rjmp" else "rcall", s.text });
    }
    fn plus(t: *Text, x: i32) Error!void {
        if (x > 0) try t.p("+{d}", .{x});
        if (x < 0) try t.p("{d}", .{x});
    }
    fn symbol(t: *Text, m: *const cpu.Item) Error!void {
        const s = &t.m.syms.items[m.sym];
        if (s.kind == .blob) return error.Unsupported;
        const code = t.m.isCode(s.text);
        switch (m.op) {
            .ldi => {
                if (m.part > 1) return error.Unsupported;
                const half = if (m.part == 0) "lo8" else "hi8";
                if (code) {
                    // Counted in words, and to a jump where 16 bits do not reach it.
                    if (m.k != 0) return error.Unsupported;
                    return t.p("\tldi r{d}, {s}(gs({s}))\n", .{ m.d, half, s.text });
                }
                try t.p("\tldi r{d}, {s}({s}", .{ m.d, half, s.text });
                try t.plus(m.k);
                try t.p(")\n", .{});
            },
            .lds => {
                try t.p("\tlds r{d}, {s}", .{ m.d, s.text });
                try t.plus(m.k);
                try t.p("\n", .{});
            },
            .sts => {
                try t.p("\tsts {s}", .{s.text});
                try t.plus(m.k);
                try t.p(", r{d}\n", .{m.r});
            },
            else => return error.Unsupported,
        }
    }
};

/// What the library does for floats: C's convention, but a comparison says its answer in a byte.
const Floats = struct {
    m: *Module,

    pub fn symbol(x: Floats, lib: opt.softfloat.Lib) Error!u32 {
        return x.m.library(lib.name());
    }
    const conv: opt.softfloat.Conv = .{
        .args = .{ Loc.gp(22), Loc.gp(18), Loc.gp(14) },
        .ret = Loc.gp(22),
        .gp_clobber = cpu.call_clobber,
        .wide = .{ .arg = Loc.gp(18), .ret = Loc.gp(18) },
        .order = .{ .ty = .i8, .ret = Loc.gp(24) },
    };
};

/// How the function is entered: `__vector_1` and the like are only ever reached by an interrupt.
fn isVector(name: []const u8) bool {
    const n = std.mem.cutPrefix(u8, name, "__vector_") orelse return false;
    for (n) |c| if (c < '0' or c > '9') return false;
    return n.len != 0;
}

pub fn write(l: *Lower, s: *ir.Scratch) Error!void {
    const m = l.m;
    const f = l.f;
    try opt.softfloat.run(f, Floats.conv, Floats{ .m = m });
    if (l.dynamic) {
        for (0..f.nb) |b| {
            var v = f.blocks[b].first;
            while (v != none) : (v = f.insts[v].next) if (f.insts[v].op == .call and f.call(v).stack_size != 0)
                return m.fail(l.g.tok, "not supported yet: a function with alloca or an array of variable length that passes arguments on the stack, on this processor", .{});
        }
        // So that there is a frame to come back from.
        f.slots[try f.newSlot(1, 0)].keep = true;
    }
    var lib: cpu.Lib = .{};
    inline for (.{
        .{ "mulqi", "__mulqi3" },         .{ "mulhi", "__mulhi3" },
        .{ "mulsi", "__mulsi3" },         .{ "muldi", "__muldi3" },
        .{ "umulh", "__sig_umulh64" },    .{ "smulh", "__sig_smulh64" },
        .{ "udivmodqi", "__udivmodqi4" }, .{ "divmodqi", "__divmodqi4" },
        .{ "udivmodhi", "__udivmodhi4" }, .{ "divmodhi", "__divmodhi4" },
        .{ "udivmodsi", "__udivmodsi4" }, .{ "divmodsi", "__divmodsi4" },
        .{ "udivdi", "__udivdi3" },       .{ "umoddi", "__umoddi3" },
        .{ "divdi", "__divdi3" },         .{ "moddi", "__moddi3" },
        .{ "memcpy", "memcpy" },          .{ "memmove", "memmove" },
        .{ "memset", "memset" },
    }) |x| @field(lib, x[0]) = try m.library(x[1]);
    const x: Around = try .begin(l);
    m.number += 1;
    var t: Text = .{ .l = l, .m = m, .number = m.number };
    try cpu.generate(f, s, .{
        .mul = m.avr.mul,
        .movw = m.avr.movw,
        .far = m.avr.far,
        .long_pc = m.avr.long_pc,
        .io = m.avr.io,
        .low_first = m.avr.low_first,
        .rampz = m.avr.rampz,
        .kind = if (l.g.interrupt) .interrupt else if (l.g.signal or isVector(l.g.link)) .signal else .normal,
        .frame = l.dynamic,
        .lib = lib,
    }, &t);
    try t.finish();
    try x.end(l);
}
