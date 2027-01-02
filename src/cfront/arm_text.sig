//! A finished function for 32-bit ARM, in either instruction set, as assembly text.
//!
//! What names nothing is written as the words it is: zpm's optimizer has the encoders. Where a
//! function moves its stack pointer, r8 keeps the place its variables are at (`machine.base`).
//! C++, and C that asks for it, has the tables of ARM's unwinder (EHABI): every function but the smallest ones has a frame pointer, so they say
//! where the saved registers are from there and nothing about the rest of the frame.

const std = @import("std");
const opt = @import("sig_opt");
const ir = opt.ir;
const none = ir.none;
const arm32 = opt.arm32;
const as = arm32.as;
const Function = @import("Function.sig");
const Module = @import("Module.sig");
const soft_ = @import("soft.sig");
const machine = @import("machine.sig");
const x86_64 = @import("x86_64_text.sig");
const Around = x86_64.Around;
const Error = Module.Error;

const sp = as.sp;

const Text = struct {
    l: *Function,
    m: *Module,
    number: u32,
    isa: as.Isa,
    items: std.ArrayList(as.M) = .empty,
    marks: std.ArrayList(Mark) = .empty,
    body: bool = false,
    /// The stack pointer is right again: the function's end.
    ended: bool = false,
    loc: u32 = 0,
    // What the prologue has done: the registers it pushed, first and second; doubles from d8 on;
    // whether the frame pointer is there.
    pushed: [2]u32 = .{ 0, 0 },
    npushed: u32 = 0,
    doubles: u32 = 0,
    pointer: bool = false,
    /// How far the stack pointer went down behind them.
    pad: u32 = 0,
    args: bool = false,

    const Mark = struct {
        at: u32,
        what: union(enum) {
            block: ir.B,
            /// Before a call that an exception may leave; behind it: action and landing pad.
            guard: ?[2]u32,
        },
    };

    fn p(t: *Text, comptime fmt: []const u8, args: anytype) Error!void {
        return t.m.print(fmt, args);
    }
    pub fn label(t: *Text, b: ir.B) Error!void {
        if (!t.body) {
            t.body = true;
            if (t.l.dynamic) try t.items.append(t.l.arena, .{ .op = .mov, .d = machine.base(.arm).?, .b = sp });
        }
        t.ended = false;
        try t.marks.append(t.l.arena, .{ .at = @intCast(t.items.items.len), .what = .{ .block = b } });
    }
    pub fn guardBegin(t: *Text) Error!void {
        if (t.l.pads == null) return error.Unsupported;
        try t.marks.append(t.l.arena, .{ .at = @intCast(t.items.items.len), .what = .{ .guard = null } });
    }
    pub fn guardEnd(t: *Text, action: u32, pad: ir.B) Error!void {
        try t.marks.append(t.l.arena, .{ .at = @intCast(t.items.items.len), .what = .{ .guard = .{ action, pad } } });
    }
    fn framePointer(t: *const Text) u8 {
        return if (t.isa.thumb) 7 else 11;
    }
    /// Before the body.
    fn follow(t: *Text, m: *const as.M) Error!void {
        switch (m.op) {
            .push => {
                // The arguments of a variadic function: see `unwinding`.
                if (t.l.va.on and t.npushed == 0 and t.pushed[0] == 0 and m.imm == 0xf and !t.args) {
                    t.args = true;
                    return;
                }
                if (t.npushed == t.pushed.len) return error.Unsupported;
                t.pushed[t.npushed] = @intCast(m.imm & 0xffff);
                t.npushed += 1;
            },
            .vpush => t.doubles = @intCast(m.imm),
            .sub => if (m.d == sp and !t.pointer) {
                if (m.a != sp or m.b != as.no) return error.Unsupported;
                t.pad += @intCast(m.imm);
            },
            else => if (m.d == t.framePointer() and t.npushed != 0) {
                t.pointer = true;
            },
        }
    }
    /// The way back to the caller, in the order of the prologue; the last line is the first step.
    fn unwinding(t: *Text) Error!void {
        const fp = t.framePointer();
        if (t.pointer and t.npushed == 0) return error.Unsupported;
        if (t.args) try t.p("\t.pad #16\n", .{});
        // How far below the frame pointer the last saved register is.
        var below = if (t.npushed == 0) 0 else 4 * @as(u32, @popCount(t.pushed[0] & ((@as(u32, 1) << @intCast(fp)) - 1)));
        for (t.pushed[0..t.npushed], 0..) |set, k| {
            if (k != 0) below += 4 * @as(u32, @popCount(set));
            try t.p("\t.save {{", .{});
            var comma: []const u8 = "";
            for (0..16) |n| if ((set >> @intCast(n)) & 1 != 0) {
                try t.p("{s}r{d}", .{ comma, n });
                comma = ", ";
            };
            try t.p("}}\n", .{});
        }
        if (t.doubles != 0) {
            below += 8 * t.doubles;
            try t.p("\t.vsave {{d8-d{d}}}\n", .{7 + t.doubles});
        }
        if (t.pointer) try t.p("\t.setfp r{d}, sp, #{d}\n", .{ fp, below }) else if (t.pad != 0) try t.p("\t.pad #{d}\n", .{t.pad});
    }
    pub fn inst(t: *Text, m0: as.M) Error!void {
        var m = m0;
        if (t.body and t.l.dynamic and !t.ended) switch (m.op) {
            .bl => {
                const s = &t.m.syms.items[m.aux];
                if (s.kind == .blob and std.mem.eql(u8, s.text, machine.endStack(.arm))) t.ended = true;
            },
            .b, .tail, .blx, .bx, .sym => {},
            .push, .pop, .vpush, .vpop => return error.Unsupported,
            else => {
                // What is not an argument of a call, but a variable, is found from `base`.
                const own = machine.base(.arm).?;
                if (m.d == sp) return error.Unsupported;
                if (m.b == sp) m.b = own;
                if (m.a == sp and (m.b != as.no or m.imm >= t.l.f.out_args)) m.a = own;
            },
        };
        if (!t.body and t.l.ehabi == .tables) try t.follow(&m);
        try t.items.append(t.l.arena, m);
    }

    fn finish(t: *Text) Error!void {
        const list = t.items.items;
        const aimed = try t.l.arena.alloc(bool, list.len + 1);
        @memset(aimed, false);
        for (list, 0..) |*m, k| if (m.op == .b and m.aux == none) {
            const to = std.math.cast(usize, @as(i64, @intCast(k)) + m.imm) orelse return error.Unsupported;
            if (to > list.len) return error.Unsupported;
            aimed[to] = true;
        };
        var next: usize = 0;
        var open = true;
        for (0..list.len + 1) |k| {
            while (next < t.marks.items.len and t.marks.items[next].at == k) : (next += 1) {
                switch (t.marks.items[next].what) {
                    .block => |b| {
                        try t.p(".LBB{d}_{d}:\n", .{ t.number, b });
                        open = true;
                    },
                    .guard => |g| {
                        const x = t.l.pads orelse return error.Unsupported;
                        try x.mark(t.m, t.number, g != null);
                        if (g) |c| try x.calls.append(t.m.gpa, c);
                    },
                }
            }
            if (aimed[k]) {
                try t.p(".LI{d}_{d}:\n", .{ t.number, k });
                open = true;
            }
            if (k == list.len) break;
            const m = &list[k];
            if (m.loc != t.loc and m.loc != 0 and t.m.o.debug_lines) {
                t.loc = m.loc;
                try t.l.line(m.loc);
            }
            open = switch (m.op) {
                .b => m.cc != .al,
                .tail, .bx, .udf => false,
                .pop => (m.imm >> as.pc) & 1 == 0,
                else => true,
            };
            switch (m.op) {
                .b => {
                    try t.p("\tb{s} ", .{if (m.cc == .al) "" else @tagName(m.cc)});
                    if (m.aux != none) try t.p(".LBB{d}_{d}\n", .{ t.number, m.aux }) else try t.p(".LI{d}_{d}\n", .{ t.number, @as(i64, @intCast(k)) + m.imm });
                },
                .bl, .tail => {
                    if (m.cc != .al) return error.Unsupported;
                    const s = &t.m.syms.items[m.aux];
                    if (s.kind != .blob) {
                        try t.p("\t{s} {s}\n", .{ if (m.op == .bl) "bl" else if (t.isa.thumb) "b.w" else "b", s.text });
                    } else {
                        if (m.op != .bl) return error.Unsupported;
                        try x86_64.writeBlob(t.m, s.text, t.l.f.out_args);
                    }
                },
                .sym => try t.address(m),
                else => try t.words(m.*),
            }
        }
        if (open) try t.p("\tudf #0\n", .{});
        if (t.l.ehabi == .tables) try t.unwinding();
    }

    fn words(t: *Text, m: as.M) Error!void {
        const c = as.encode(m, 0, t.isa) catch return error.Unsupported;
        var i: usize = 0;
        if (!t.isa.thumb) {
            while (i < c.n) : (i += 4) try t.p("\t.inst 0x{x:0>8}\n", .{std.mem.readInt(u32, c.b[i..][0..4], .little)});
            return;
        }
        while (i < c.n) {
            const h: u32 = std.mem.readInt(u16, c.b[i..][0..2], .little);
            i += 2;
            if (h < 0xe800) {
                try t.p("\t.inst.n 0x{x:0>4}\n", .{h});
                continue;
            }
            if (i >= c.n) return error.Unsupported;
            try t.p("\t.inst.w 0x{x:0>8}\n", .{(h << 16) | std.mem.readInt(u16, c.b[i..][0..2], .little)});
            i += 2;
        }
    }

    /// d <- the address of a symbol plus a number. The flags stay as they are.
    fn address(t: *Text, m: *const as.M) Error!void {
        if (m.cc != .al or m.d >= 13) return error.Unsupported;
        const s = &t.m.syms.items[m.aux];
        const d = m.d;
        // How far ahead the program counter is where an instruction reads it.
        const ahead: u32 = if (t.isa.thumb) 4 else 8;
        const pic = t.m.o.pic or t.m.o.pie;
        switch (s.kind) {
            .blob => return error.Unsupported,
            .direct => {
                if (t.m.arm.v7) {
                    for ([_][]const u8{ "w", "t" }, [_][]const u8{ "lower", "upper" }) |op, half| {
                        try t.p("\tmov{s} r{d}, #:{s}16:({s}", .{ op, d, half, s.text });
                        try t.plus(m.imm);
                        if (pic) try t.p("-(7f+{d})", .{ahead});
                        try t.p(")\n", .{});
                    }
                    if (pic) try t.p("7:\tadd r{d}, r{d}, pc\n", .{ d, d });
                    return;
                }
                try t.p("\tldr r{d}, 7f\n", .{d});
                if (pic) try t.p("6:\tadd r{d}, r{d}, pc\n", .{ d, d });
                try t.p("\tb 8f\n\t.p2align 2\n7:\t.word {s}", .{s.text});
                try t.plus(m.imm);
                if (pic) try t.p("-(6b+{d})", .{ahead});
                try t.p("\n8:\n", .{});
            },
            .indirect => {
                try t.p("\tldr r{d}, 7f\n6:\tadd r{d}, r{d}, pc\n\tldr r{d}, [r{d}]\n\tb 8f\n\t.p2align 2\n7:\t.word {s}(GOT_PREL)+(.-6b-{d})\n8:\n", .{ d, d, d, d, d, s.text, ahead });
                // Byte by byte: each of them fits into an instruction.
                const x: u32 = @truncate(@as(u64, @bitCast(m.imm)));
                for (0..4) |k| {
                    const y = x & (@as(u32, 0xff) << @intCast(8 * k));
                    if (y != 0) try t.words(.{ .op = .add, .d = d, .a = d, .imm = y });
                }
            },
        }
    }
    fn plus(t: *Text, x: i64) Error!void {
        if (x > 0) try t.p("+{d}", .{x});
        if (x < 0) try t.p("{d}", .{x});
    }
};

/// The backend's view of the registers, with `base` taken out.
const Dynamic = struct {
    const T = arm32.Target;
    pub const Config = T.Config;
    pub const regs = T.regs;
    pub const vec = T.vec;
    pub const fixed = T.fixed ++ [_]u8{machine.base(.arm).?};
    pub const allowed = T.allowed;
    pub const costly = T.costly;
    pub const isLate = T.isLate;
    pub const isDirect = T.isDirect;
    pub const constraints = T.constraints;
};

/// ARM's names for the library's functions on floats; null: it has none.
fn softName(x: arm32.softfloat.Fn) ?[]const u8 {
    return switch (x) {
        .fsqrt => "sqrtf",
        .dsqrt => "sqrt",
        .fneg, .fabs, .fmin, .fmax, .dneg, .dabs, .dmin, .dmax => null,
        inline else => |y| "__aeabi_" ++ @tagName(y),
    };
}

pub fn write(l: *Function, s: *ir.Scratch) Error!void {
    const m = l.m;
    const f = l.f;
    const cpu = m.arm;
    const changed = machine.clobbers(m.arch, m.abi);
    const saved = machine.saved(m.arch);
    // No call, and no inline assembly, gives the registers of 16 bytes back.
    const quads: u32 = if (cpu.neon) 0x00ff_0000 else 0;
    const lib_sse: u32 = if (cpu.fpu == .none) 0 else changed.sse | quads;
    var soft: arm32.softfloat.Lib = .{
        .gp_clobber = changed.gp,
        .sse_clobber = lib_sse,
        .single = cpu.fpu == .single,
        .hard = m.abi == .aapcs_vfp,
    };
    if (cpu.fpu != .double) for (std.enums.values(arm32.softfloat.Fn)) |x| {
        soft.syms[@backingInt(x)] = try m.library(softName(x) orelse continue);
    };
    const conf: arm32.Config = .{
        .thumb = m.arch == .thumb,
        .v7 = cpu.v7,
        .narrow_atomics = cpu.v6k,
        .hdiv = cpu.hdiv,
        .vfp3 = cpu.vfp3,
        .fma = cpu.fma,
        .round = cpu.round,
        .fpu = switch (cpu.fpu) {
            .none => .none,
            .single => .single,
            .double => .double,
        },
        .neon = cpu.neon,
        // Without it the tables follow the stack pointer, which goes only one step in such a function.
        .frame = soft_.keepsFrame(l) or (l.ehabi == .tables and (f.ns != 0 or opt.emit.hasCall(f))),
        .varargs = l.va.on,
        .probe = m.o.probe or m.format == .coff,
        .udiv = try m.library("__aeabi_uidiv"),
        .sdiv = try m.library("__aeabi_idiv"),
        .udivmod = try m.library("__aeabi_uidivmod"),
        .sdivmod = try m.library("__aeabi_idivmod"),
        .lib_gp = changed.gp,
        .lib_sse = lib_sse,
        .soft = &soft,
    };
    if (conf.neon) for (f.insts[0..f.n], 0..) |*i, v| if (i.op == .call) {
        f.call(@intCast(v)).sse_clobber |= quads;
    };
    try arm32.narrow(f, s, conf);
    try arm32.select(f, s, conf);
    const slots = f.ns;
    var r = if (l.dynamic) try opt.regalloc.For(Dynamic).run(f, s, conf) else try opt.regalloc.For(arm32.Target).run(f, s, conf);
    if (conf.neon) arm32.spilled(f, slots);
    r.used_gp |= l.touched_gp & saved.gp;
    r.used_sse |= l.touched_sse & saved.sse;
    if (l.dynamic) {
        const own = @as(u32, 1) << @intCast(machine.base(m.arch).?);
        if (l.touched_gp & own != 0) return error.Unsupported;
        r.used_gp |= own;
    }
    const x: Around = try .begin(l);
    m.number += 1;
    var t: Text = .{ .l = l, .m = m, .number = m.number, .isa = .{ .thumb = conf.thumb } };
    try arm32.run(f, s, conf, &r, &t);
    try t.finish();
    try x.end(l);
}
