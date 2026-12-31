//! A finished function for MIPS or PowerPC as assembly text, with its unwind directives.
//!
//! As in risc_text.sig: what names nothing is written as the word it is, a jump that may not reach
//! becomes a longer one here, and where a function moves its stack pointer, a register keeps the
//! place its variables are at (`machine.base`).
//!
//! On MIPS the instruction behind a jump runs before the jump is taken. The one in front of it goes
//! there where nothing forbids that, else a `nop`. The assembler is told to leave this alone, but not
//! in the text of an `asm`.

const std = @import("std");
const opt = @import("sig_opt");
const ir = opt.ir;
const none = ir.none;
const Function = @import("Function.sig");
const Module = @import("Module.sig");
const machine = @import("machine.sig");
const soft = @import("soft.sig");
const x86_64 = @import("x86_64_text.sig");
const Around = x86_64.Around;
const Error = Module.Error;

const Mips = struct {
    const cpu = opt.mips;
    const as = cpu.as;
    const M = as.M;
    const sp = as.sp;
    const fp = as.fp;
    const delay = true;
    /// Bytes of a jump by way of a register.
    const far = 32;

    /// d <- the stack pointer
    fn stack(wide: bool, d: u8) M {
        return .{ .op = if (wide) .daddiu else .addiu, .d = d, .a = sp };
    }
    fn writes(m: *const M, g: u8) bool {
        return m.d == g;
    }
    /// To a block or to an instruction nearby.
    fn isNear(op: as.Op) bool {
        return op == .b or as.isBranch(op);
    }
    fn isPseudo(op: as.Op) bool {
        return as.info(op).f == .pseudo;
    }
    fn reaches(_: as.Op, x: i64) bool {
        return x >= -0x1fff0 and x < 0x1fff0;
    }
    fn ends(op: as.Op) bool {
        return op == .b or op == .jr or op == .jr6 or op == .@"break";
    }
    fn isSum(op: as.Op) bool {
        return switch (as.info(op).f) {
            .r, .lsa => true,
            else => false,
        };
    }
    /// The address in `a` with an offset, not only a register that is copied.
    fn isPlace(_: as.Op) bool {
        return false;
    }
    fn fits(before: *const M, m: *const M) bool {
        const e = as.effect(before) orelse return false;
        var read: u64 = 0;
        var written: u64 = 0;
        if (m.op == .call) {
            // $at, $15, $24, $25, $gp, $ra
            for ([_]u6{ 1, 15, 24, 25, 28, 31 }) |g| written |= @as(u64, 1) << g;
        } else {
            for ([_]u8{ m.a, m.b }) |g| if (g != 0) {
                read |= @as(u64, 1) << @as(u6, @intCast(g & 63));
            };
            if (m.d != 0) written = @as(u64, 1) << @as(u6, @intCast(m.d & 63));
        }
        return e.writes & (read | written) == 0 and e.reads & written == 0;
    }
    /// The instruction up to the place it goes to.
    fn near(t: anytype, m: *const M, op: as.Op) Error!void {
        try t.p("\t{s} ", .{@tagName(op)});
        switch (as.info(op).f) {
            .b2 => try t.p("${d}, ${d}, ", .{ m.a, m.b }),
            .b1 => try t.p("${d}, ", .{m.a}),
            .bf => try t.p("$f{d}, ", .{m.a & 31}),
            else => {},
        }
    }
};

const Ppc = struct {
    const cpu = opt.ppc64;
    const as = cpu.as;
    const M = as.M;
    const sp = as.sp;
    const fp = 31;
    const delay = false;
    const far = 0;

    fn stack(_: bool, d: u8) M {
        return .{ .op = .addi, .d = d, .a = sp };
    }
    fn writes(m: *const M, g: u8) bool {
        // Bits of the conditions have numbers of their own.
        return m.d == g and as.info(m.op).f != .cr;
    }
    const isNear = as.isJump;
    fn isPseudo(op: as.Op) bool {
        return as.info(op).f == .pseudo;
    }
    fn reaches(op: as.Op, x: i64) bool {
        return as.reaches(op, x) and as.reaches(op, x + 8) and as.reaches(op, x - 8);
    }
    fn ends(op: as.Op) bool {
        return op == .b or op == .blr or op == .bctr or op == .trap;
    }
    fn isSum(op: as.Op) bool {
        return switch (as.info(op).f) {
            .x, .l, .l1, .lx, .sx => true,
            else => false,
        };
    }
    fn isPlace(op: as.Op) bool {
        return op == .addis;
    }
    fn fits(_: *const M, _: *const M) bool {
        return false;
    }
    fn near(t: anytype, m: *const M, op: as.Op) Error!void {
        switch (op) {
            .b => try t.p("\tb ", .{}),
            .bt => try t.p("\tbc 12, {d}, ", .{m.a}),
            .bf => try t.p("\tbc 4, {d}, ", .{m.a}),
            else => return error.Unsupported,
        }
    }
};

fn Text(comptime A: type) type {
    return struct {
        const Self = @This();
        const M = A.M;
        const UnwindOp = A.cpu.Unwind.Op;

        const Mark = struct {
            at: u32,
            what: union(enum) {
                block: ir.B,
                frame: UnwindOp,
                /// Before a call that an exception may leave; behind it: action and landing pad.
                guard: ?[2]u32,
            },
        };

        l: *Function,
        m: *Module,
        number: u32,
        items: std.ArrayList(M) = .empty,
        marks: std.ArrayList(Mark) = .empty,
        body: bool = false,
        /// See `inst`.
        ended: bool = false,
        /// How far the caller's stack pointer is from this function's, where that is how to find it.
        cfa: ?i64 = null,
        /// Symbols are reached through a table whose address is in a register.
        table: bool,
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
                if (t.l.dynamic) {
                    const own = machine.base(t.m.arch).?;
                    try t.push(A.stack(t.m.arch.is64(), own));
                    if (t.cfa) |off| try t.mark(.{ .cfa = .{ .reg = own, .off = off } });
                }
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
        pub fn frame(t: *Self, op: UnwindOp) Error!void {
            if (!t.body) switch (op) {
                .cfa => |x| t.cfa = if (x.reg == A.sp) x.off else null,
                else => {},
            };
            try t.mark(op);
            // The way out has the stack pointer again.
            if (t.body and t.l.dynamic and op == .remember) if (t.cfa) |off| try t.mark(.{ .cfa = .{ .reg = A.sp, .off = off } });
        }
        fn mark(t: *Self, op: UnwindOp) Error!void {
            if (t.m.hasCfi()) try t.marks.append(t.l.arena, .{ .at = t.here(), .what = .{ .frame = op } });
        }

        pub fn inst(t: *Self, m0: M) Error!void {
            var m = m0;
            if (t.body and t.l.dynamic and !t.ended) {
                // What is not an argument of a call, but a variable, is found from `base`.
                const own = machine.base(t.m.arch).?;
                if (m.op == .call) {
                    const s = &t.m.syms.items[m.aux];
                    if (s.kind == .blob and std.mem.eql(u8, s.text, machine.endStack(t.m.arch))) t.ended = true;
                } else if (!A.isNear(m.op) and !A.isPseudo(m.op)) {
                    if (A.writes(&m, A.sp)) return error.Unsupported;
                    const sum = A.isSum(m.op);
                    if (m.b == A.sp and sum) m.b = own;
                    if (m.a == A.sp and (sum or A.isPlace(m.op) or m.imm >= t.l.f.out_args)) m.a = own;
                }
            }
            try t.push(m);
        }

        fn sizeOf(t: *Self, m: *const M) u32 {
            if (!A.isPseudo(m.op)) return if (A.delay and A.as.isJump(m.op)) 8 else 4;
            if (m.op != .call and m.op != .sym) return 32;
            const s = &t.m.syms.items[m.aux];
            if (s.kind != .blob) return 40;
            var n: u32 = 32;
            for (s.text) |c| {
                if (c == '\n' or c == ';') n += 36;
            }
            for ([_][]const u8{ ".rept", ".space", ".skip", ".zero", ".org", ".fill", ".incbin", ".irp", ".macro", ".align", ".balign", ".p2align" }) |x| {
                if (std.mem.find(u8, s.text, x) != null) return 1 << 21;
            }
            return n;
        }
        /// It has a place behind it for an instruction.
        fn hasSlot(t: *Self, m: *const M) bool {
            if (!A.delay) return false;
            return if (m.op == .call) t.m.syms.items[m.aux].kind != .blob else A.as.isJump(m.op);
        }

        fn finish(t: *Self) Error!void {
            const arena = t.l.arena;
            const list = t.items.items;
            const at = try arena.alloc(i64, list.len + 1);
            const long = try arena.alloc(bool, list.len);
            const aimed = try arena.alloc(bool, list.len + 1);
            const begins = try arena.alloc(bool, list.len + 1);
            const filled = try arena.alloc(bool, list.len + 1);
            const blocks = try arena.alloc(u32, t.l.f.nb + 1);
            @memset(long, false);
            @memset(aimed, false);
            @memset(begins, false);
            @memset(filled, false);
            @memset(blocks, none);
            for (t.marks.items) |x| switch (x.what) {
                .block => |b| {
                    blocks[b] = x.at;
                    begins[x.at] = true;
                },
                else => {},
            };
            for (list, 0..) |*m, k| if (A.isNear(m.op) and m.aux == none) {
                const to = std.math.cast(usize, @as(i64, @intCast(k)) + m.imm) orelse return error.Unsupported;
                if (to > list.len) return error.Unsupported;
                aimed[to] = true;
            };
            for (list, 0..) |*m, k| if (k > 0 and t.hasSlot(m)) {
                filled[k] = !aimed[k] and !begins[k] and !filled[k - 1] and A.fits(&list[k - 1], m);
            };
            var again = true;
            while (again) {
                again = false;
                var n: i64 = 0;
                for (list, 0..) |*m, k| {
                    at[k] = n;
                    n += t.sizeOf(m) + @as(u32, if (long[k]) 8 + A.far else 0);
                }
                at[list.len] = n;
                for (list, 0..) |*m, k| if (A.isNear(m.op) and !long[k]) {
                    const to = if (m.aux == none) @as(usize, @intCast(@as(i64, @intCast(k)) + m.imm)) else blocks[m.aux];
                    if (to == none) return error.Unsupported; // a block that was never printed
                    if (A.reaches(m.op, at[to] - at[k])) continue;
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
                // It comes behind the next one.
                if (filled[k + 1]) continue;
                const m = &list[k];
                if (m.loc != t.loc and m.loc != 0 and t.m.o.debug_lines) {
                    t.loc = m.loc;
                    try t.l.line(m.loc);
                }
                open = !A.ends(m.op);
                const slot: ?*const M = if (filled[k]) &list[k - 1] else null;
                if (A.isNear(m.op)) try t.jump(m, k, long[k], slot) else if (A.isPseudo(m.op)) try t.symbol(m, slot) else {
                    try t.word(m);
                    if (t.hasSlot(m)) try t.behind(slot);
                }
            }
            if (open) try t.p("\t{s}\n", .{if (A == Mips) "break" else "trap"});
        }
        fn word(t: *Self, m: *const M) Error!void {
            try t.p("\t.long 0x{x:0>8}\n", .{A.as.encode(m.*) catch return error.Unsupported});
        }
        /// What stands behind a jump.
        fn behind(t: *Self, slot: ?*const M) Error!void {
            if (!A.delay) return;
            if (slot) |m| try t.word(m) else try t.p("\tnop\n", .{});
        }

        fn unwind(t: *Self, op: UnwindOp) Error!void {
            const Number = struct {
                /// The optimizer's link register of PowerPC is the 65th for debuggers.
                fn of(g: u8) u32 {
                    return if (A == Ppc and g == A.cpu.lr) 65 else g;
                }
            };
            switch (op) {
                .cfa => |x| try t.p("\t.cfi_def_cfa {d}, {d}\n", .{ x.reg, x.off }),
                .saved => |x| try t.p("\t.cfi_offset {d}, {d}\n", .{ Number.of(x.reg), x.off }),
                .restored => |r| try t.p("\t.cfi_restore {d}\n", .{Number.of(r)}),
                .remember => try t.p("\t.cfi_remember_state\n", .{}),
                .recall => try t.p("\t.cfi_restore_state\n", .{}),
            }
        }

        /// The place jump number `k` goes to.
        fn target(t: *Self, m: *const M, k: usize) Error!void {
            if (m.aux != none) return t.p(".LBB{d}_{d}", .{ t.number, m.aux });
            try t.p(".LI{d}_{d}", .{ t.number, @as(i64, @intCast(k)) + m.imm });
        }
        fn jump(t: *Self, m: *const M, k: usize, long: bool, slot: ?*const M) Error!void {
            if (!long) {
                try A.near(t, m, m.op);
                try t.target(m, k);
                try t.p("\n", .{});
                return t.behind(slot);
            }
            const op = A.as.invert(m.op);
            const always = op == m.op;
            if (!always) {
                try A.near(t, m, op);
                try t.p(".LO{d}_{d}\n", .{ t.number, k });
                try t.behind(slot);
            } else if (slot) |x| try t.word(x);
            if (A == Mips) {
                // Past $ra, which the function may not have saved: the distance stands behind a call.
                const n = t.number;
                try t.p("\tor $24, $31, $0\n\tbal .LF{d}_{d}\n\tnop\n.LD{d}_{d}:\n\t.long ", .{ n, k, n, k });
                try t.target(m, k);
                try t.p("-.LD{d}_{d}\n.LF{d}_{d}:\n\tlw $15, 0($31)\n\t{s} $15, $15, $31\n\tjr $15\n\tor $31, $24, $0\n", .{ n, k, n, k, if (t.m.arch.is64()) "daddu" else "addu" });
            } else {
                // More than 32 MB.
                if (always) return error.Unsupported;
                try t.p("\tb ", .{});
                try t.target(m, k);
                try t.p("\n", .{});
            }
            if (!always) try t.p(".LO{d}_{d}:\n", .{ t.number, k });
        }

        fn symbol(t: *Self, m: *const M, slot: ?*const M) Error!void {
            if (A == Mips and m.op == .gp) return t.mipsTable();
            if (m.op != .sym and m.op != .call) return error.Unsupported;
            const s = &t.m.syms.items[m.aux];
            if (s.kind == .blob) {
                if (m.op != .call) return error.Unsupported;
                if (A == Mips) try t.p("\t.set push\n\t.set reorder\n\t.set at\n", .{});
                try x86_64.writeBlob(t.m, s.text, t.l.f.out_args);
                if (A == Mips) try t.p("\t.set pop\n", .{});
                return;
            }
            if (A == Mips) {
                if (m.op == .call) return t.mipsCall(s, slot);
                return t.mipsAddress(m, s);
            }
            if (m.op == .call) {
                const long = t.m.arch.is64();
                try t.p("\tbl {s}{s}\n", .{ s.text, if (!long and t.table and !isOwn(t.m, s.text)) "@plt" else "" });
                // The linker puts an instruction there that brings r2 back.
                if (long and !isOwn(t.m, s.text)) try t.p("\tnop\n", .{});
                return;
            }
            return t.ppcAddress(m, s);
        }
        fn plus(t: *Self, x: i64) Error!void {
            if (x > 0) try t.p("+{d}", .{x});
            if (x < 0) try t.p("{d}", .{x});
        }

        // MIPS.

        /// $28 <- its value, from this function's address in $25.
        fn mipsTable(t: *Self) Error!void {
            const name = try t.m.quoted(t.l.g.link);
            // `_gp_disp` counts from where it is used. `.cpload` would be wrong here: $25 is the
            // address of the function, and its frame is made in front of this.
            if (!t.m.arch.is64()) return t.p(".LG{d}:\n\tlui $28, %hi(_gp_disp+(.LG{d}-{s}))\n\taddiu $28, $28, %lo(_gp_disp+(.LG{d}-{s}))\n\taddu $28, $28, $25\n", .{ t.number, t.number, name, t.number, name });
            try t.p("\tlui $28, %hi(%neg(%gp_rel({s})))\n\tdaddiu $28, $28, %lo(%neg(%gp_rel({s})))\n\tdaddu $28, $28, $25\n", .{ name, name });
        }
        fn mipsCall(t: *Self, s: *const Module.Sym, slot: ?*const M) Error!void {
            const long = t.m.arch.is64();
            const own = isOwn(t.m, s.text);
            if (t.table) {
                try t.p("\t{s} $25, {s}({s})($28)\n", .{ if (long) "ld" else "lw", if (own) "%got_disp" else "%call16", s.text });
            } else if (own) {
                try t.p("\tjal {s}\n", .{s.text});
                return t.behind(slot);
            } else {
                // A function that somebody else compiled may want its own address there.
                try t.p("\tlui $25, %hi({s})\n\t{s} $25, $25, %lo({s})\n", .{ s.text, if (long) "daddiu" else "addiu", s.text });
            }
            try t.p("\tjalr $25\n", .{});
            try t.behind(slot);
        }
        fn mipsAddress(t: *Self, m: *const M, s: *const Module.Sym) Error!void {
            const long = t.m.arch.is64();
            const add = if (long) "daddiu" else "addiu";
            if (!t.table) {
                // Also of a weak symbol that nobody defines: its address is 0.
                try t.p("\tlui ${d}, %hi({s}", .{ m.d, s.text });
                try t.plus(m.imm);
                try t.p(")\n\t{s} ${d}, ${d}, %lo({s}", .{ add, m.d, m.d, s.text });
                try t.plus(m.imm);
                return t.p(")\n", .{});
            }
            try t.p("\t{s} ${d}, %got_disp({s})($28)\n", .{ if (long) "ld" else "lw", m.d, s.text });
            if (m.imm == 0) return;
            if (m.imm >= -0x8000 and m.imm < 0x8000) return t.p("\t{s} ${d}, ${d}, {d}\n", .{ add, m.d, m.d, m.imm });
            if (m.imm < -0x8000_0000 or m.imm >= 0x7fff_8000) return error.Unsupported;
            try t.p("\tlui $1, {d}\n\t{s} $1, $1, {d}\n\t{s} ${d}, ${d}, $1\n", .{
                ((m.imm + 0x8000) >> 16) & 0xffff,
                add,
                ir.signExtend(m.imm, 16),
                if (long) "daddu" else "addu",
                m.d,
                m.d,
            });
        }

        // PowerPC.

        fn ppcAddress(t: *Self, m: *const M, s: *const Module.Sym) Error!void {
            const d = m.d;
            const x = m.imm;
            if (d == 0) return error.Unsupported;
            const direct = s.kind == .direct;
            if (t.m.arch.is64()) {
                if (direct) return t.ppcPair(d, 2, s.text, x, "toc", "addi");
                try t.p("\taddis {d}, 2, {s}@got@ha\n\tld {d}, {s}@got@l({d})\n", .{ d, s.text, d, s.text, d });
                return t.ppcAdd(d, x);
            }
            if (!t.table) {
                try t.p("\tlis {d}, {s}", .{ d, s.text });
                try t.plus(x);
                try t.p("@ha\n\taddi {d}, {d}, {s}", .{ d, d, s.text });
                try t.plus(x);
                return t.p("@l\n", .{});
            }
            t.m.number += 1;
            const n = t.m.number;
            const to = if (direct) s.text else "_GLOBAL_OFFSET_TABLE_";
            try t.p("\tmflr 0\n\tbcl 20, 31, .LP{d}\n.LP{d}:\n\tmflr {d}\n\tmtlr 0\n", .{ n, n, d });
            try t.p("\taddis {d}, {d}, {s}", .{ d, d, to });
            if (direct) try t.plus(x);
            try t.p("-.LP{d}@ha\n\taddi {d}, {d}, {s}", .{ n, d, d, to });
            if (direct) try t.plus(x);
            try t.p("-.LP{d}@l\n", .{n});
            if (direct) return;
            try t.p("\taddis {d}, {d}, {s}@got@ha\n\tlwz {d}, {s}@got@l({d})\n", .{ d, d, s.text, d, s.text, d });
            return t.ppcAdd(d, x);
        }
        fn ppcPair(t: *Self, d: u8, a: u8, name: []const u8, x: i64, how: []const u8, second: []const u8) Error!void {
            try t.p("\taddis {d}, {d}, {s}", .{ d, a, name });
            try t.plus(x);
            try t.p("@{s}@ha\n\t{s} {d}, {d}, {s}", .{ how, second, d, d, name });
            try t.plus(x);
            try t.p("@{s}@l\n", .{how});
        }
        fn ppcAdd(t: *Self, d: u8, x: i64) Error!void {
            if (x == 0) return;
            if (x < -0x8000_0000 or x >= 0x7fff_8000) return error.Unsupported;
            const hi = (x + 0x8000) >> 16;
            const lo = ir.signExtend(x, 16);
            if (hi != 0) try t.p("\taddis {d}, {d}, {d}\n", .{ d, d, hi });
            if (lo != 0) try t.p("\taddi {d}, {d}, {d}\n", .{ d, d, lo });
        }

        /// Anything that wants the address of the table of contents in r2.
        fn wantsTable(t: *const Self) bool {
            for (t.items.items) |*m| if (A.isPseudo(m.op)) return true;
            return false;
        }
    };
}

/// A function that is compiled here and that nobody replaces: it is called by its own address.
pub fn isOwn(m: *const Module, link: []const u8) bool {
    const x = m.owner orelse return false;
    return x.isOwn(x.ctx, link);
}

/// The backend's view of the registers, with `taken` taken out as well.
pub fn Without(comptime T: type, comptime taken: []const u8) type {
    return struct {
        pub const Config = T.Config;
        pub const regs = T.regs;
        pub const vec = T.vec;
        pub const fixed = T.fixed ++ taken[0..taken.len].*;
        pub const allowed = T.allowed;
        pub const costly = T.costly;
        pub const isLate = T.isLate;
        pub const isDirect = T.isDirect;
        pub const constraints = T.constraints;
    };
}
/// o32: the upper halves of the floats' registers.
const odd = [_]u8{ 33, 35, 37, 39, 41, 43, 45, 47, 49, 51, 53, 55, 57, 59, 61, 63 };

pub fn write(l: *Function, s: *ir.Scratch) Error!void {
    const m = l.m;
    const f = l.f;
    const pic = m.o.pic or m.o.pie;
    try soft.run(l);
    if (!m.arch.is64()) {
        try opt.split64.run(f, s);
        try opt.split64.simple(f, s);
    }
    switch (m.arch) {
        .mips, .mipsel, .mips64, .mips64el => {
            const wide = m.arch.is64();
            const conf: Mips.cpu.Config = .{
                .wide = wide,
                .release = m.mips.release,
                .even = !wide,
                .float = !m.o.soft,
                .stack_align = if (wide) 16 else 8,
                .saved_sse = if (m.o.soft) 0 else machine.saved(m.arch).sse,
                .frame = soft.keepsFrame(l),
                .varargs = if (!l.va.on) .no else if (wide) .above else .home,
                .gp = if (!pic) .none else if (wide) .kept else .lost,
                .probe = m.o.probe,
            };
            try Mips.cpu.select(f, s, conf);
            const T = Mips.cpu.Target;
            const own = [_]u8{comptime machine.base(.mips).?};
            const r = if (wide)
                (if (l.dynamic) try opt.regalloc.For(Without(T, &own)).run(f, s, conf) else try opt.regalloc.For(T).run(f, s, conf))
            else
                (if (l.dynamic) try opt.regalloc.For(Without(T, &(odd ++ own))).run(f, s, conf) else try opt.regalloc.For(Without(T, &odd)).run(f, s, conf));
            try body(Mips, l, s, conf, r, pic);
        },
        .powerpc, .powerpc64, .powerpc64le => {
            const x = m.ppc;
            const conf: Ppc.cpu.Config = .{
                .ppc32 = !m.arch.is64(),
                .f = !m.o.soft,
                .saved_sse = if (m.o.soft) 0 else machine.saved(m.arch).sse,
                .fsqrt = x.fsqrt,
                .fprnd = x.fprnd,
                .fpcvt = x.fpcvt,
                .direct = x.direct,
                .isel = x.isel,
                .popcnt = x.popcnt,
                .part = x.part,
                .ldbrx = x.ldbrx,
                .p9 = x.p9,
                .elfv1 = x.elfv1,
                .frame = soft.keepsFrame(l),
                .probe = m.o.probe,
            };
            try Ppc.cpu.select(f, s, conf);
            const T = Ppc.cpu.Target;
            const own = [_]u8{comptime machine.base(.powerpc).?};
            const r = if (l.dynamic) try opt.regalloc.For(Without(T, &own)).run(f, s, conf) else try opt.regalloc.For(T).run(f, s, conf);
            try body(Ppc, l, s, conf, r, pic);
        },
        else => unreachable, // cpp.sig chose this file
    }
}

fn body(comptime A: type, l: *Function, s: *ir.Scratch, conf0: A.cpu.Config, r0: opt.regalloc.Result, table: bool) Error!void {
    const m = l.m;
    const f = l.f;
    const saved = machine.saved(m.arch);
    var r = r0;
    var conf = conf0;
    r.used_gp |= l.touched_gp & saved.gp;
    r.used_sse |= l.touched_sse & saved.sse;
    if (l.dynamic) {
        const own = machine.base(m.arch).?;
        // An `asm` that wants the register, or arguments beyond an instruction's reach.
        if ((l.touched_gp >> @intCast(own)) & 1 != 0 or f.out_args > 2000) return error.Unsupported;
        r.used_gp |= @as(u32, 1) << @intCast(own);
    }
    conf.frame = conf.frame or try soft.usesStack(l, &r, saved.gp, saved.sse);
    const x: Around = try .begin(l);
    m.number += 1;
    var t: Text(A) = .{ .l = l, .m = m, .number = m.number, .table = table };
    try A.cpu.run(f, s, conf, &r, &t);
    if (A == Ppc and m.arch.is64() and !x.described and t.wantsTable()) {
        // Callers with the same table of contents come in behind these two.
        try m.print("\taddis 2, 12, .TOC.-{s}@ha\n\taddi 2, 2, .TOC.-{s}@l\n\t.localentry {s}, 8\n", .{ x.name, x.name, x.name });
    }
    if (A == Mips) try m.print("\t.set push\n\t.set noreorder\n\t.set noat\n", .{});
    try t.finish();
    if (A == Mips) try m.print("\t.set pop\n", .{});
    try x.end(l);
}
