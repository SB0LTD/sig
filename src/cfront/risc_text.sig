//! A finished function for RISC-V or LoongArch as assembly text, with its unwind directives.
//!
//! What names nothing is written as the word it is: zpm's optimizer has the encoders. The
//! assembler takes every branch as it stands, so the ones that may not reach become the opposite
//! branch over a jump here. Where a function moves its stack pointer, a register keeps the place
//! its variables are at (`machine.base`).

const std = @import("std");
const opt = @import("sig_opt");
const ir = opt.ir;
const none = ir.none;
const Lower = @import("Lower.sig");
const Module = @import("Module.sig");
const machine = @import("machine.sig");
const x86_64 = @import("x86_64_text.sig");
const Around = x86_64.Around;
const Error = Module.Error;

/// What the two have not in common.
const Riscv = struct {
    const cpu = opt.riscv64;
    const as = cpu.as;
    const M = as.M;
    const sp = 2;
    const fp = 8;

    fn isJump(op: as.Op) bool {
        return op == .jal or as.isBranch(op);
    }
    fn isPseudo(op: as.Op) bool {
        return op == .sym or op == .call or op == .tail;
    }
    fn reaches(op: as.Op, x: i64) bool {
        return if (op == .jal) x >= -(1 << 20) and x < (1 << 20) else x >= -4096 and x < 4096;
    }
    fn invert(op: as.Op) as.Op {
        return if (op == .jal) op else as.invert(op);
    }
    fn ends(op: as.Op) bool {
        return op == .jal or op == .jalr or op == .tail or op == .unimp;
    }
    /// Its two operands of a sum both are registers.
    fn isSum(op: as.Op) bool {
        return as.info(op).f == .r;
    }
};
const Loong = struct {
    const cpu = opt.loongarch64;
    const as = cpu.as;
    const M = as.M;
    const sp = 3;
    const fp = 22;

    const isJump = as.isJump;
    const reaches = as.reaches;
    const invert = as.invert;
    fn isPseudo(op: as.Op) bool {
        return as.info(op).f == .pseudo;
    }
    fn ends(op: as.Op) bool {
        return op == .b or op == .jirl or op == .tail or op == .@"break";
    }
    fn isSum(op: as.Op) bool {
        return switch (as.info(op).f) {
            .r, .sa => true,
            else => false,
        };
    }
};

fn Text(comptime A: type) type {
    return struct {
        const Self = @This();
        const M = A.M;

        const Mark = struct {
            at: u32,
            what: union(enum) {
                block: ir.B,
                frame: opt.riscv64.Unwind.Op,
                /// Before a call that an exception may leave; behind it: action and landing pad.
                guard: ?[2]u32,
            },
        };

        l: *Lower,
        m: *Module,
        number: u32,
        items: std.ArrayList(M) = .empty,
        marks: std.ArrayList(Mark) = .empty,
        body: bool = false,
        /// See `inst`.
        ended: bool = false,
        /// LoongArch's saved registers, before the frame pointer is there, and what its way out
        /// has left on the stack.
        saves: [33]struct { reg: u8, off: i64 } = undefined,
        nsaves: usize = 0,
        left: i64 = 0,
        leaving: bool = false,
        loc: u32 = 0,

        fn p(t: *Self, comptime fmt: []const u8, args: anytype) Error!void {
            return t.m.print(fmt, args);
        }
        fn push(t: *Self, m: M) Error!void {
            try t.items.append(t.l.arena, m);
        }
        fn here(t: *const Self) u32 {
            return @intCast(t.items.items.len);
        }
        pub fn label(t: *Self, b: ir.B) Error!void {
            if (!t.body) {
                t.body = true;
                if (t.l.dynamic) try t.push(if (A == Riscv)
                    .{ .op = .addi, .d = machine.base(t.m.arch).?, .a = A.sp }
                else
                    .{ .op = .addi_d, .d = machine.base(t.m.arch).?, .a = A.sp });
            }
            t.ended = false;
            try t.marks.append(t.l.arena, .{ .at = t.here(), .what = .{ .block = b } });
        }
        pub fn guardBegin(t: *Self) Error!void {
            if (t.l.pads == null) return error.Unsupported;
            try t.marks.append(t.l.arena, .{ .at = t.here(), .what = .{ .guard = null } });
        }
        pub fn guardEnd(t: *Self, action: u32, pad: ir.B) Error!void {
            try t.marks.append(t.l.arena, .{ .at = t.here(), .what = .{ .guard = .{ action, pad } } });
        }
        pub fn frame(t: *Self, op: opt.riscv64.Unwind.Op) Error!void {
            try t.mark(t.here(), op);
        }
        fn mark(t: *Self, at: u32, op: opt.riscv64.Unwind.Op) Error!void {
            if (t.m.hasCfi()) try t.marks.append(t.l.arena, .{ .at = at, .what = .{ .frame = op } });
        }

        pub fn inst(t: *Self, m0: M) Error!void {
            var m = m0;
            if (t.body and t.l.dynamic and !t.ended) {
                // What is not an argument of a call, but a variable, is found from `base`.
                const own = machine.base(t.m.arch).?;
                if (m.op == .call) {
                    const s = &t.m.syms.items[m.aux];
                    if (s.kind == .blob and std.mem.eql(u8, s.text, machine.endStack(t.m.arch))) t.ended = true;
                } else if (!A.isJump(m.op) and !A.isPseudo(m.op)) {
                    if (m.d == A.sp) return error.Unsupported;
                    if (m.b == A.sp and A.isSum(m.op)) m.b = own;
                    if (m.a == A.sp and (A.isSum(m.op) or m.imm >= t.l.f.out_args)) m.a = own;
                }
            }
            if (A == Loong) try t.follow(&m);
            try t.push(m);
            if (A == Loong and t.leaving and A.ends(m.op)) {
                t.leaving = false;
                try t.frame(.recall);
            }
        }

        /// LoongArch's backend does not say what its prologue and its way out do.
        fn follow(t: *Self, m: *const M) Error!void {
            if (A != Loong) return;
            const above: i64 = if (t.l.va.on) 64 else 0;
            // Behind this instruction.
            const behind = t.here() + 1;
            if (!t.body) {
                switch (m.op) {
                    // Those of a variadic function's arguments come before the room is made.
                    .st_d, .fst_d => if (m.b < 4 or m.b > 11) {
                        if (t.nsaves == t.saves.len) return error.Unsupported;
                        t.saves[t.nsaves] = .{ .reg = m.b, .off = m.imm };
                        t.nsaves += 1;
                    },
                    .addi_d => if (m.d == A.fp) {
                        t.left = m.imm + above;
                        try t.mark(behind, .{ .cfa = .{ .reg = A.fp, .off = above } });
                        for (t.saves[0..t.nsaves]) |x| try t.mark(behind, .{ .saved = .{ .reg = x.reg, .off = x.off - t.left } });
                    },
                    else => {},
                }
                return;
            }
            if (m.op == .ld_d and m.d == A.fp and m.a == A.sp) {
                t.leaving = true;
                try t.frame(.remember);
                try t.frame(.{ .cfa = .{ .reg = A.sp, .off = t.left } });
            }
            if (t.leaving and m.op == .addi_d and m.d == A.sp) try t.mark(behind, .{ .cfa = .{ .reg = A.sp, .off = 0 } });
        }

        fn sizeOf(t: *Self, m: *const M) u32 {
            if (!A.isPseudo(m.op)) return 4;
            const s = &t.m.syms.items[m.aux];
            if (s.kind != .blob) return 24;
            var n: u32 = 32;
            for (s.text) |c| {
                if (c == '\n' or c == ';') n += 36;
            }
            for ([_][]const u8{ ".rept", ".space", ".skip", ".zero", ".org", ".fill", ".incbin", ".irp", ".macro", ".align", ".balign", ".p2align" }) |x| {
                if (std.mem.find(u8, s.text, x) != null) return 1 << 21;
            }
            return n;
        }

        fn finish(t: *Self) Error!void {
            const arena = t.l.arena;
            const list = t.items.items;
            const at = try arena.alloc(i64, list.len + 1);
            const long = try arena.alloc(bool, list.len);
            const aimed = try arena.alloc(bool, list.len + 1);
            const blocks = try arena.alloc(u32, t.l.f.nb + 1);
            @memset(long, false);
            @memset(aimed, false);
            @memset(blocks, none);
            for (t.marks.items) |x| switch (x.what) {
                .block => |b| blocks[b] = x.at,
                else => {},
            };
            for (list, 0..) |*m, k| if (A.isJump(m.op) and m.aux == none) {
                const to = std.math.cast(usize, @as(i64, @intCast(k)) + m.imm) orelse return error.Unsupported;
                if (to > list.len) return error.Unsupported;
                aimed[to] = true;
            };
            var again = true;
            while (again) {
                again = false;
                var n: i64 = 0;
                for (list, 0..) |*m, k| {
                    at[k] = n;
                    n += t.sizeOf(m) + @as(u32, if (long[k]) 8 else 0);
                }
                at[list.len] = n;
                for (list, 0..) |*m, k| if (A.isJump(m.op) and !long[k]) {
                    const to = if (m.aux == none) @as(usize, @intCast(@as(i64, @intCast(k)) + m.imm)) else blocks[m.aux];
                    if (to == none) return error.Unsupported; // a block that was never printed
                    const d = at[to] - at[k];
                    if (A.reaches(m.op, d) and A.reaches(m.op, d + 8) and A.reaches(m.op, d - 8)) continue;
                    long[k] = true;
                    again = true;
                };
            }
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
                    const where = t.l.locs.items[m.loc - 1];
                    try t.p("\t.loc {d} {d} 0\n", .{ try t.m.fileNumber(where.file), where.line });
                }
                open = !A.ends(m.op);
                if (A.isJump(m.op)) try t.jump(m, k, long[k]) else if (A.isPseudo(m.op)) try t.symbol(m) else try t.p("\t.word 0x{x:0>8}\n", .{A.as.encode(m.*) catch return error.Unsupported});
            }
            if (open) try t.p("\t{s}\n", .{if (A == Riscv) "unimp" else "break 0"});
        }

        fn unwind(t: *Self, op: opt.riscv64.Unwind.Op) Error!void {
            switch (op) {
                .cfa => |x| try t.p("\t.cfi_def_cfa {d}, {d}\n", .{ x.reg, x.off }),
                .saved => |x| try t.p("\t.cfi_offset {d}, {d}\n", .{ x.reg, x.off }),
                .restored => |r| try t.p("\t.cfi_restore {d}\n", .{r}),
                .remember => try t.p("\t.cfi_remember_state\n", .{}),
                .recall => try t.p("\t.cfi_restore_state\n", .{}),
            }
        }

        /// The place jump number `k` goes to.
        fn target(t: *Self, m: *const M, k: usize) Error!void {
            if (m.aux != none) return t.p(".LBB{d}_{d}\n", .{ t.number, m.aux });
            try t.p(".LI{d}_{d}\n", .{ t.number, @as(i64, @intCast(k)) + m.imm });
        }
        fn registers(t: *Self, m: *const M) Error!void {
            if (A == Riscv) return t.p("x{d}, x{d}, ", .{ m.a, m.b });
            switch (m.op) {
                .beqz, .bnez => try t.p("$r{d}, ", .{m.a}),
                .bceqz, .bcnez => try t.p("$fcc{d}, ", .{m.a & 7}),
                else => try t.p("$r{d}, $r{d}, ", .{ m.a, m.b }),
            }
        }
        fn jump(t: *Self, m: *const M, k: usize, long: bool) Error!void {
            const always = if (A == Riscv) m.op == .jal else m.op == .b;
            if (A == Riscv and always and m.d != 0) return error.Unsupported;
            if (always) {
                if (long and A == Loong) return error.Unsupported;
                // By way of t1, in which nothing waits at the end of a block.
                try t.p("\t{s} ", .{if (long) "tail" else if (A == Riscv) "j" else "b"});
                return t.target(m, k);
            }
            if (!long) {
                try t.p("\t{s} ", .{@tagName(m.op)});
                try t.registers(m);
                return t.target(m, k);
            }
            const op = A.invert(m.op);
            if (op == m.op) return error.Unsupported;
            try t.p("\t{s} ", .{@tagName(op)});
            try t.registers(m);
            try t.p(".LO{d}_{d}\n\t{s} ", .{ t.number, k, if (A == Riscv) "j" else "b" });
            try t.target(m, k);
            try t.p(".LO{d}_{d}:\n", .{ t.number, k });
        }

        fn symbol(t: *Self, m: *const M) Error!void {
            const s = &t.m.syms.items[m.aux];
            const riscv = A == Riscv;
            if (m.op == .sym) switch (s.kind) {
                .blob => return error.Unsupported,
                .direct => {
                    try t.p("\t{s}{d}, {s}", .{ if (riscv) "lla x" else "la.local $r", m.d, s.text });
                    if (m.imm > 0) try t.p("+{d}", .{m.imm});
                    if (m.imm < 0) try t.p("{d}", .{m.imm});
                    return t.p("\n", .{});
                },
                .indirect => {
                    if (riscv) {
                        const w: []const u8 = if (t.m.arch == .riscv64) "ld" else "lw";
                        try t.p("7:\tauipc x{d}, %got_pcrel_hi({s})\n\t{s} x{d}, %pcrel_lo(7b)(x{d})\n", .{ m.d, s.text, w, m.d, m.d });
                    } else try t.p("\tla.got $r{d}, {s}\n", .{ m.d, s.text });
                    if (m.imm == 0) return;
                    if (m.imm < -2048 or m.imm > 2047) return error.Unsupported;
                    return if (riscv) t.p("\taddi x{d}, x{d}, {d}\n", .{ m.d, m.d, m.imm }) else t.p("\taddi.d $r{d}, $r{d}, {d}\n", .{ m.d, m.d, m.imm });
                },
            };
            if (s.kind == .blob) {
                if (m.op != .call) return error.Unsupported;
                return x86_64.writeBlob(t.m, s.text, t.l.f.out_args);
            }
            // The linker puts a stub in between for a function of a shared library.
            const call = m.op == .call;
            if (riscv) return t.p("\t{s} {s}@plt\n", .{ if (call) "call" else "tail", s.text });
            if (call) try t.p("\tcall36 {s}\n", .{s.text}) else try t.p("\ttail36 $t0, {s}\n", .{s.text});
        }
    };
}

/// The backend's view of the registers, with `base` taken out.
fn Dynamic(comptime T: type, comptime own: u8) type {
    return struct {
        pub const Config = T.Config;
        pub const regs = T.regs;
        pub const vec = T.vec;
        pub const fixed = T.fixed ++ [_]u8{own};
        pub const allowed = T.allowed;
        pub const costly = T.costly;
        pub const isLate = T.isLate;
        pub const isDirect = T.isDirect;
        pub const constraints = T.constraints;
    };
}

pub fn write(l: *Lower, s: *ir.Scratch) Error!void {
    if (l.m.arch == .loongarch64) {
        try opt.loongarch64.select(l.f, s);
        return body(Loong, l, s, .{ .in_order = l.m.in_order, .frame = true, .varargs = l.va.on });
    }
    const m = l.m;
    const f = l.f;
    const rv32 = m.arch == .riscv32;
    if (rv32) {
        try opt.split64.run(f, s);
        try opt.split64.simple(f, s);
    }
    const cpu = m.riscv;
    // `supports` has seen to it that there is one with multiplications.
    if (!cpu.m) return error.Unsupported;
    try body(Riscv, l, s, .{
        .rv32 = rv32,
        .a = cpu.a,
        .f = cpu.f,
        .d = cpu.d,
        .zba = cpu.zba,
        .zbb = cpu.zbb,
        .zbs = cpu.zbs,
        .c = false,
        .frame = true,
        .varargs = l.va.on,
    });
}

fn body(comptime A: type, l: *Lower, s: *ir.Scratch, conf: A.cpu.Config) Error!void {
    const m = l.m;
    const f = l.f;
    const saved = machine.saved(m.arch);
    const own = comptime machine.base(if (A == Riscv) .riscv64 else .loongarch64).?;
    if (A == Riscv) try opt.riscv64.select(f, s, conf);
    const T = A.cpu.Target;
    var r = if (l.dynamic) try opt.regalloc.For(Dynamic(T, own)).run(f, s, conf) else try opt.regalloc.For(T).run(f, s, conf);
    r.used_gp |= l.touched_gp & saved.gp;
    r.used_sse |= l.touched_sse & saved.sse;
    if (l.dynamic) {
        // An `asm` that wants the register, or arguments beyond an instruction's reach.
        if ((l.touched_gp >> own) & 1 != 0 or f.out_args > 2000) return error.Unsupported;
        r.used_gp |= @as(u32, 1) << own;
    }
    const x: Around = try .begin(l);
    m.number += 1;
    var t: Text(A) = .{ .l = l, .m = m, .number = m.number };
    try A.cpu.run(f, s, conf, &r, &t);
    try t.finish();
    try x.end(l);
}
