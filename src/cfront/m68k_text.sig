//! A finished function for the 68020 and its successors as assembly text, with its unwind
//! directives.
//!
//! As in more_text.sig: what names nothing is written as the words it is. Jumps have labels, and
//! the assembler makes them as long as they have to be. A function that moves its stack pointer
//! finds its variables from the frame pointer; the backend does that itself (`Config.dynamic`).

const std = @import("std");
const opt = @import("sig_opt");
const ir = opt.ir;
const none = ir.none;
const cpu = opt.m68k;
const as = cpu.as;
const Function = @import("Function.sig");
const Module = @import("Module.sig");
const machine = @import("machine.sig");
const x86_64 = @import("x86_64_text.sig");
const soft = @import("soft.sig");
const isOwn = @import("more_text.sig").isOwn;
const Around = x86_64.Around;
const Error = Module.Error;

const conditions = [16][]const u8{ "t", "f", "hi", "ls", "cc", "cs", "ne", "eq", "vc", "vs", "pl", "mi", "ge", "lt", "gt", "le" };
const predicates = [32][]const u8{
    "f",  "eq",  "ogt", "oge", "olt", "ole", "ogl", "or",  "un",   "ueq", "ugt", "uge", "ult", "ule", "ne",  "t",
    "sf", "seq", "gt",  "ge",  "lt",  "le",  "gl",  "gle", "ngle", "ngl", "nle", "nlt", "nge", "ngt", "sne", "st",
};

const Text = struct {
    const Mark = struct {
        at: u32,
        what: union(enum) {
            block: ir.B,
            frame: cpu.Unwind.Op,
            /// Before a call that an exception may leave; behind it: action and landing pad.
            guard: ?[2]u32,
        },
    };

    l: *Function,
    m: *Module,
    number: u32,
    items: std.ArrayList(as.M) = .empty,
    marks: std.ArrayList(Mark) = .empty,
    loc: u32 = 0,

    fn p(t: *Text, comptime fmt: []const u8, args: anytype) Error!void {
        return t.m.print(fmt, args);
    }
    fn here(t: *const Text) u32 {
        return @intCast(t.items.items.len);
    }
    pub fn label(t: *Text, b: ir.B) Error!void {
        try t.marks.append(t.l.arena, .{ .at = t.here(), .what = .{ .block = b } });
    }
    pub fn frame(t: *Text, op: cpu.Unwind.Op) Error!void {
        if (t.m.hasCfi()) try t.marks.append(t.l.arena, .{ .at = t.here(), .what = .{ .frame = op } });
    }
    /// A call that an exception may leave: from here ...
    pub fn guardBegin(t: *Text) Error!void {
        if (t.l.pads == null) return error.Unsupported;
        try t.marks.append(t.l.arena, .{ .at = t.here(), .what = .{ .guard = null } });
    }
    /// ... to here.
    pub fn guardEnd(t: *Text, action: u32, pad: ir.B) Error!void {
        try t.marks.append(t.l.arena, .{ .at = t.here(), .what = .{ .guard = .{ action, pad } } });
    }
    pub fn inst(t: *Text, m: as.M) Error!void {
        try t.items.append(t.l.arena, m);
    }

    fn finish(t: *Text) Error!void {
        const list = t.items.items;
        const aimed = try t.l.arena.alloc(bool, list.len + 1);
        @memset(aimed, false);
        for (list, 0..) |*m, k| switch (m.op) {
            .bcc, .bra, .bsr, .fbcc => if (m.aux == none) {
                const to = std.math.cast(usize, @as(i64, @intCast(k)) + m.imm) orelse return error.Unsupported;
                if (to > list.len) return error.Unsupported;
                aimed[to] = true;
            },
            else => {},
        };
        var next: usize = 0;
        var open = true;
        for (0..list.len + 1) |k| {
            while (next < t.marks.items.len and t.marks.items[next].at == k) : (next += 1) switch (t.marks.items[next].what) {
                .block => |b| {
                    try t.p(".LBB{d}_{d}:\n", .{ t.number, b });
                    open = true;
                },
                .frame => |op| try t.unwind(op),
                .guard => |g| {
                    const x = t.l.pads orelse return error.Unsupported;
                    try x.mark(t.m, t.number, g != null);
                    if (g) |c| try x.calls.append(t.m.gpa, c);
                },
            };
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
                .bra, .jmp, .jmp_sym, .rts, .rtd, .rte, .rtr, .illegal => false,
                else => true,
            };
            try t.one(m, k);
        }
        if (open) try t.p("\tillegal\n", .{});
    }
    fn unwind(t: *Text, op: cpu.Unwind.Op) Error!void {
        switch (op) {
            .cfa => |x| try t.p("\t.cfi_def_cfa {d}, {d}\n", .{ x.reg, x.off }),
            .saved => |x| try t.p("\t.cfi_offset {d}, {d}\n", .{ x.reg, x.off }),
            .restored => |r| try t.p("\t.cfi_restore {d}\n", .{r}),
            .remember => try t.p("\t.cfi_remember_state\n", .{}),
            .recall => try t.p("\t.cfi_restore_state\n", .{}),
        }
    }
    fn one(t: *Text, m: *const as.M, k: usize) Error!void {
        switch (m.op) {
            .bcc => return t.jump("b", conditions[m.cc & 15], m, k),
            .fbcc => return t.jump("fb", predicates[m.cc & 31], m, k),
            .bra => return t.jump("bra", "", m, k),
            .bsr => return t.jump("bsr", "", m, k),
            .dbcc => return error.Unsupported,
            .call_sym, .jmp_sym => return t.far(m),
            else => {},
        }
        const o = as.encode(m.*) catch return error.Unsupported;
        var i: u32 = 0;
        while (i < o.n) {
            const x: ?*const as.Fix = for (o.fix[0..o.nf]) |*x| {
                if (x.at == 2 * i) break x;
            } else null;
            if (x) |fix| {
                try t.address(fix);
                i += 2;
            } else {
                try t.p("\t.short 0x{x:0>4}\n", .{o.w[i]});
                i += 1;
            }
        }
    }
    fn jump(t: *Text, name: []const u8, how: []const u8, m: *const as.M, k: usize) Error!void {
        if (m.aux != none) return t.p("\t{s}{s} .LBB{d}_{d}\n", .{ name, how, t.number, m.aux });
        try t.p("\t{s}{s} .LI{d}_{d}\n", .{ name, how, t.number, @as(i64, @intCast(k)) + m.imm });
    }
    /// A call, or a jump that is the function's last step.
    fn far(t: *Text, m: *const as.M) Error!void {
        const s = &t.m.syms.items[m.aux];
        const last = m.op == .jmp_sym;
        if (s.kind == .blob) {
            if (last) return error.Unsupported;
            return x86_64.writeBlob(t.m, s.text, t.l.f.out_args);
        }
        if (m.how == .absolute) return t.p("\t{s} {s}\n", .{ if (last) "jmp" else "jsr", s.text });
        const own = m.how == .relative and isOwn(t.m, s.text);
        try t.p("\t{s} {s}{s}\n", .{ if (last) "bra.l" else "bsr.l", s.text, if (own) "" else "@PLTPC" });
    }
    /// 32 bits of an instruction that say where a symbol is.
    fn address(t: *Text, x: *const as.Fix) Error!void {
        const table = "_GLOBAL_OFFSET_TABLE_";
        const name = if (x.how == .table) table else t.m.syms.items[x.sym].text;
        if (x.how != .table and t.m.syms.items[x.sym].kind == .blob) return error.Unsupported;
        try t.p("\t.long {s}{s}", .{ name, switch (x.how) {
            .absolute, .relative => "",
            .plt => "@PLTPC",
            .got, .table => "@GOTPC",
            // Thread-local variables have texts of their own: see machine.sig.
            else => return error.Unsupported,
        } });
        if (x.off > 0) try t.p("+{d}", .{x.off});
        if (x.off < 0) try t.p("{d}", .{x.off});
        try t.p("{s}\n", .{if (x.how == .absolute) "" else "-."});
    }
};

pub fn write(l: *Function, s: *ir.Scratch) Error!void {
    const m = l.m;
    const f = l.f;
    const pic = m.o.pic or m.o.pie;
    try soft.run(l);
    const how = try l.arena.alloc(as.How, m.syms.items.len);
    for (how, m.syms.items) |*h, *x| h.* = switch (x.kind) {
        .blob => .absolute,
        .direct => if (pic) .relative else .absolute,
        .indirect => .got,
    };
    const saved = machine.saved(.m68k);
    const x: Around = try .begin(l);
    m.number += 1;
    var t: Text = .{ .l = l, .m = m, .number = m.number };
    try cpu.generate(f, s, .{
        .saved_gp = saved.gp,
        .saved_sse = if (m.o.soft) 0 else saved.sse,
        .float = !m.o.soft,
        .round = m.m68k.round,
        .in_align = machine.stackAlign(.m68k),
        .frame = soft.keepsFrame(l),
        .dynamic = l.dynamic,
        .probe = m.o.probe,
        .how = how,
    }, &t);
    try t.finish();
    try x.end(l);
}
