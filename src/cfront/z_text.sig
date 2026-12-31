//! A finished function for z/Architecture (s390x) or SPARC, of 64 bits (V9) and of 32 (V8 and V8+),
//! as assembly text with its unwind directives.
//!
//! As in more_text.sig: what names nothing is written as the bytes it is, a jump that may not reach
//! becomes a longer one here, and where a function moves its stack pointer, a register keeps the
//! place its variables are at (`machine.base`).
//!
//! On SPARC the instruction behind a jump runs before the jump is taken; the optimizer says what
//! stands there. With 64 bits its stack pointer is `as.bias` below the stack.

const std = @import("std");
const opt = @import("sig_opt");
const ir = opt.ir;
const none = ir.none;
const Function = @import("Function.sig");
const Module = @import("Module.sig");
const machine = @import("machine.sig");
const x86_64 = @import("x86_64_text.sig");
const more = @import("more_text.sig");
const soft = @import("soft.sig");
const Around = x86_64.Around;
const Error = Module.Error;

/// What stands at the bottom of a frame before the arguments of the functions it calls.
const z_area = 160;

const Z = struct {
    const cpu = opt.s390x;
    const as = cpu.as;
    const M = as.M;
    const sp = as.sp;

    fn keep(own: u8) M {
        return .{ .op = .lgr, .d = own, .a = sp };
    }
    fn isPseudo(op: as.Op) bool {
        return as.info(op).f == .pseudo;
    }
    fn sizeOf(m: *const M) u32 {
        return as.size(m.*);
    }
    fn reaches(_: as.Op, x: i64) bool {
        return x >= -0xfff0 and x < 0xfff0;
    }
    /// How much longer a jump is that does not reach.
    fn longer(op: as.Op) u32 {
        return if (op == .brc) 2 else 6;
    }
    /// Nothing comes in behind it, `before` being the instruction before that.
    fn ends(m: *const M, _: ?*const M) bool {
        return switch (m.op) {
            .brc, .bcr => m.c == 15,
            .trap => true,
            else => false,
        };
    }
    /// What it says about the stack pointer said about `own`, but for the arguments of calls, which
    /// end at `args`.
    fn turn(m: *M, own: u8, args: u32, _: Module.Sparc) Error!void {
        const f = as.info(m.op).f;
        switch (f) {
            .mem, .multi => {
                if (m.b == sp) m.b = own;
                if (m.a == sp and (m.b != 0 or m.imm < 0 or m.imm >= z_area + @as(i64, args))) m.a = own;
            },
            // These have a mask or nothing where others have registers.
            .bcr, .fixed, .j => return,
            else => {
                if (m.a == sp) m.a = own;
                if (m.b == sp) m.b = own;
            },
        }
        switch (f) {
            .rr_c, .rre_c, .ri_c, .ri_cu, .ril_c, .ril_cu, .j_rr, .j_ri, .j_ru => {},
            else => if (m.d == sp) return error.Unsupported,
        }
    }
};

const Sparc = struct {
    const cpu = opt.sparc64;
    const as = cpu.as;
    const M = as.M;
    const sp = as.sp;

    fn keep(own: u8) M {
        return .{ .op = .@"or", .d = own, .a = as.g0, .b = sp };
    }
    fn isPseudo(op: as.Op) bool {
        return as.info(op).f == .pseudo;
    }
    fn sizeOf(m: *const M) u32 {
        return if (m.op == .gone) 0 else 4;
    }
    fn reaches(op: as.Op, x: i64) bool {
        // 16, 19 and 22 bits of words.
        const most: i64 = switch (op) {
            .bpr => 0x1_fff0,
            .bpcc => 0xf_fff0,
            else => 0x7f_fff0,
        };
        return x >= -most and x < most;
    }
    fn longer(_: as.Op) u32 {
        return 4;
    }
    fn ends(m: *const M, before: ?*const M) bool {
        if (m.op == .ba_a or m.op == .ta) return true;
        const b = before orelse return false;
        return b.op == .ba or (b.op == .jmpl and b.d == as.g0);
    }
    fn turn(m: *M, own: u8, args: u32, x: Module.Sparc) Error!void {
        const conf: cpu.Config = .{ .model = x.model };
        const store = switch (m.op) {
            .stb, .sth, .stw, .stx, .st, .std, .stha_le, .stwa_le, .stxa_le => true,
            else => false,
        };
        if (as.info(m.op).f == .sethi or m.op == .nop) return;
        if (m.d == sp and !store) return error.Unsupported;
        if (m.b == sp) m.b = own;
        if (m.a == sp and (m.b != as.constant or m.imm < 0 or m.imm >= conf.bias() + conf.area() + @as(i64, args))) m.a = own;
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
        /// The stack pointer is again what it was at the beginning.
        ended: bool = false,
        /// SPARC: the last one was a call of text, which has no place for an instruction behind it.
        drop: bool = false,
        pic: bool,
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
                if (t.l.dynamic) try t.push(A.keep(machine.base(t.m.arch).?));
            }
            t.ended = false;
            try t.marks.append(t.l.arena, .{ .at = t.here(), .what = .{ .block = b } });
        }
        pub fn frame(t: *Self, op: UnwindOp) Error!void {
            if (t.m.hasCfi()) try t.marks.append(t.l.arena, .{ .at = t.here(), .what = .{ .frame = op } });
        }
        /// A call that an exception may leave: from here ...
        pub fn guardBegin(t: *Self) Error!void {
            if (t.l.pads == null) return error.Unsupported;
            try t.marks.append(t.l.arena, .{ .at = t.here(), .what = .{ .guard = null } });
        }
        /// ... to here.
        pub fn guardEnd(t: *Self, action: u32, pad: ir.B) Error!void {
            try t.marks.append(t.l.arena, .{ .at = t.here(), .what = .{ .guard = .{ action, pad } } });
        }

        fn isBlob(t: *Self, m: *const M) bool {
            return m.op == .call and t.m.syms.items[m.aux].kind == .blob;
        }
        pub fn inst(t: *Self, m0: M) Error!void {
            var m = m0;
            if (A == Sparc and t.drop) {
                t.drop = false;
                if (m.op == .nop) return;
            }
            if (t.body and t.l.dynamic and !t.ended and !A.isPseudo(m.op)) {
                // What is not an argument of a call, but a variable, is found from `base`.
                try A.turn(&m, machine.base(t.m.arch).?, t.l.f.out_args, t.m.sparc);
            }
            if (t.isBlob(&m)) {
                if (t.l.dynamic and std.mem.eql(u8, t.m.syms.items[m.aux].text, machine.endStack(t.m.arch))) t.ended = true;
                if (A == Sparc) {
                    t.drop = true;
                    // Nothing goes past it.
                    m.keep = true;
                }
            }
            try t.push(m);
        }

        /// The most bytes it can take.
        fn sizeOf(t: *Self, m: *const M) u32 {
            if (!A.isPseudo(m.op)) return A.sizeOf(m);
            if (m.op != .call and m.op != .sym) return 0;
            const s = &t.m.syms.items[m.aux];
            if (s.kind != .blob) return 48;
            var n: u32 = 32;
            for (s.text) |c| {
                if (c == '\n' or c == ';') n += 24;
            }
            for ([_][]const u8{ ".rept", ".space", ".skip", ".zero", ".org", ".fill", ".incbin", ".irp", ".macro", ".align", ".balign", ".p2align", ".ascii", ".string", ".quad" }) |x| {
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
            for (list, 0..) |*m, k| if (A.as.isJump(m.op) and m.aux == none) {
                const to = std.math.cast(usize, @as(i64, @intCast(k)) + m.to) orelse return error.Unsupported;
                if (to > list.len) return error.Unsupported;
                aimed[to] = true;
            };
            if (A == Sparc) {
                // Something useful behind the jumps.
                var code: A.cpu.Code = .{
                    .m = list,
                    .n = @intCast(list.len),
                    .at = &.{},
                    .size = try arena.alloc(u16, list.len),
                    .labels = blocks,
                    .bytes = &.{},
                    .refs = &.{},
                };
                try code.fill();
            }
            var again = true;
            while (again) {
                again = false;
                var n: i64 = 0;
                for (list, 0..) |*m, k| {
                    at[k] = n;
                    n += t.sizeOf(m) + @as(u32, if (long[k]) A.longer(m.op) else 0);
                }
                at[list.len] = n;
                for (list, 0..) |*m, k| if (A.as.isJump(m.op) and !long[k]) {
                    const to = if (m.aux == none) @as(usize, @intCast(@as(i64, @intCast(k)) + m.to)) else blocks[m.aux];
                    if (to == none) return error.Unsupported; // a block that was never printed
                    if (A.reaches(m.op, at[to] - at[k])) continue;
                    long[k] = true;
                    again = true;
                };
            }
            var next: usize = 0;
            var open = true;
            var before: ?*const M = null;
            // SPARC: the jump whose long form stands behind the instruction that follows it.
            var waiting: ?usize = null;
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
                if (A == Sparc) if (m.op == .gone) continue;
                if (m.loc != t.loc and m.loc != 0 and t.m.o.debug_lines) {
                    t.loc = m.loc;
                    try t.l.line(m.loc);
                }
                open = !A.ends(m, before);
                before = m;
                if (A.as.isJump(m.op)) {
                    if (try t.jump(m, k, long[k])) waiting = k;
                    continue;
                }
                if (A.isPseudo(m.op)) try t.symbol(m) else try t.word(m);
                if (waiting) |j| {
                    waiting = null;
                    try t.p("\tba,a ", .{});
                    try t.target(&list[j], j);
                    try t.p("\n.LO{d}_{d}:\n", .{ t.number, j });
                }
            }
            if (waiting != null) return error.Unsupported;
            if (open) try t.p("{s}", .{if (A == Z) "\t.short 0xa7f4, 1\n" else "\tta 5\n"});
        }
        fn word(t: *Self, m: *const M) Error!void {
            const w = A.as.encode(m.*) catch return error.Unsupported;
            if (A == Sparc) return t.p("\t.long 0x{x:0>8}\n", .{w});
            var left: u6 = @intCast(w.len / 2);
            try t.p("\t.short ", .{});
            while (left > 0) {
                left -= 1;
                try t.p("0x{x:0>4}{s}", .{ (w.w >> (16 * left)) & 0xffff, if (left == 0) "\n" else ", " });
            }
        }

        fn unwind(t: *Self, op: UnwindOp) Error!void {
            if (A == Sparc) return switch (op) {
                .window => t.p("\t.cfi_def_cfa_register %fp\n\t.cfi_window_save\n\t.cfi_register %o7, %i7\n", .{}),
            };
            const number = A.cpu.Unwind.dwarf;
            switch (op) {
                .cfa => |x| try t.p("\t.cfi_def_cfa {d}, {d}\n", .{ number(x.reg), x.off }),
                .saved => |x| try t.p("\t.cfi_offset {d}, {d}\n", .{ number(x.reg), x.off }),
                // It is not in memory: a function that has no register for it is not made here.
                .sp => return error.Unsupported,
                .restored => |r| try t.p("\t.cfi_restore {d}\n", .{number(r)}),
                .remember => try t.p("\t.cfi_remember_state\n", .{}),
                .recall => try t.p("\t.cfi_restore_state\n", .{}),
            }
        }

        /// The place jump number `k` goes to.
        fn target(t: *Self, m: *const M, k: usize) Error!void {
            if (m.aux != none) return t.p(".LBB{d}_{d}", .{ t.number, m.aux });
            try t.p(".LI{d}_{d}", .{ t.number, @as(i64, @intCast(k)) + m.to });
        }
        /// Whether a long jump has to follow the instruction behind this one.
        fn jump(t: *Self, m: *const M, k: usize, long: bool) Error!bool {
            if (A == Z) {
                if (long and m.op == .brc) {
                    try t.p("\tbrcl {d}, ", .{m.c});
                    try t.target(m, k);
                    try t.p("\n", .{});
                    return false;
                }
                try t.near(if (long) A.as.invert(m.*) else m.*);
                if (!long) {
                    try t.target(m, k);
                    try t.p("\n", .{});
                    return false;
                }
                try t.p(".LO{d}_{d}\n\tbrcl 15, ", .{ t.number, k });
                try t.target(m, k);
                try t.p("\n.LO{d}_{d}:\n", .{ t.number, k });
                return false;
            }
            // Eight megabytes in one function.
            if (long and (m.op == .ba or m.op == .ba_a or m.keep)) return error.Unsupported;
            try t.near(if (long) A.as.invert(m.*) else m.*);
            if (long) try t.p(".LO{d}_{d}", .{ t.number, k }) else try t.target(m, k);
            try t.p("\n", .{});
            return long;
        }
        /// The instruction up to the place it goes to.
        fn near(t: *Self, m: M) Error!void {
            if (A == Z) return switch (A.as.info(m.op).f) {
                .j => t.p("\tbrc {d}, ", .{m.c}),
                .j_rr => t.p("\t{s} %r{d}, %r{d}, {d}, ", .{ @tagName(m.op), m.a, m.b, m.c }),
                .j_ri => t.p("\t{s} %r{d}, {d}, {d}, ", .{ @tagName(m.op), m.a, m.imm, m.c }),
                // The constant has no sign here.
                .j_ru => t.p("\t{s} %r{d}, {d}, {d}, ", .{ @tagName(m.op), m.a, m.imm & 0xff, m.c }),
                else => error.Unsupported,
            };
            const whole = [16][]const u8{ "n", "e", "le", "l", "leu", "lu", "neg", "vs", "a", "ne", "g", "ge", "gu", "geu", "pos", "vc" };
            const float = [16][]const u8{ "n", "ne", "lg", "ul", "l", "ug", "g", "u", "a", "e", "ue", "ge", "uge", "le", "ule", "o" };
            const zero = [8][]const u8{ "", "z", "lez", "lz", "", "nz", "gz", "gez" };
            switch (m.op) {
                .ba => try t.p("\tba ", .{}),
                .ba_a => try t.p("\tba,a ", .{}),
                .bicc => try t.p("\tb{s} ", .{whole[m.c & 15]}),
                .bicc_a => try t.p("\tb{s},a ", .{whole[m.c & 15]}),
                .fbfcc_a => try t.p("\tfb{s},a ", .{float[m.c & 15]}),
                .bpcc => try t.p("\tb{s},pt %{s}, ", .{ whole[m.c & 15], if (m.cc == .xcc) "xcc" else "icc" }),
                .fbcc, .fbfcc => try t.p("\tfb{s} ", .{float[m.c & 15]}),
                .bpr => try t.p("\tbr{s},pt %{s}, ", .{ zero[m.c & 7], sparcName(m.a) }),
                else => return error.Unsupported,
            }
        }

        fn symbol(t: *Self, m: *const M) Error!void {
            if (m.op != .sym and m.op != .call) return error.Unsupported;
            const s = &t.m.syms.items[m.aux];
            if (s.kind == .blob) {
                if (m.op != .call) return error.Unsupported;
                return x86_64.writeBlob(t.m, s.text, t.l.f.out_args);
            }
            if (m.op == .call) return t.p("{s}", .{try callText(t.m, s.text)});
            if (A == Z) return t.zAddress(m, s);
            return t.sparcAddress(m, s);
        }
        fn plus(t: *Self, x: i64) Error!void {
            if (x > 0) try t.p("+{d}", .{x});
            if (x < 0) try t.p("{d}", .{x});
        }

        fn zAddress(t: *Self, m: *const M, s: *const Module.Sym) Error!void {
            const d = m.d;
            var x = m.imm;
            // Without a register 0 to add to; and no farther than an instruction can say.
            if (d == 0 or !A.as.fits(x, 32)) return error.Unsupported;
            if (s.kind == .direct) {
                // It counts halves.
                const odd = x & 1;
                try t.p("\tlarl %r{d}, {s}", .{ d, s.text });
                try t.plus(x - odd);
                try t.p("\n", .{});
                x = odd;
            } else try t.p("\tlgrl %r{d}, {s}@GOTENT\n", .{ d, s.text });
            if (x == 0) return;
            if (x > 0 and x < 4096) return t.p("\tla %r{d}, {d}(%r{d})\n", .{ d, x, d });
            if (A.as.fits(x, 20)) return t.p("\tlay %r{d}, {d}(%r{d})\n", .{ d, x, d });
            if (d == 1) return error.Unsupported;
            try t.p("\tlgfi %r1, {d}\n\tla %r{d}, 0(%r1,%r{d})\n", .{ x, d, d });
        }

        fn sparcAddress(t: *Self, m: *const M, s: *const Module.Sym) Error!void {
            const d = sparcName(m.d);
            const x = m.imm;
            // %g5 is lost.
            if (m.d == 0 or m.d == 5) return error.Unsupported;
            const direct = s.kind == .direct;
            if (direct and !t.pic) {
                try t.p("\tsethi %hi({s}", .{s.text});
                try t.plus(x);
                try t.p("), %{s}\n\tor %{s}, %lo({s}", .{ d, d, s.text });
                try t.plus(x);
                return t.p("), %{s}\n", .{d});
            }
            const to = if (direct) s.text else "_GLOBAL_OFFSET_TABLE_";
            const off = if (direct) x else 0;
            const model = t.m.sparc.model;
            // V8 says where it is only to a call, which counts from itself as well.
            try t.p("{s}\tsethi %pc22({s}", .{ if (model == .v8) "\tmov %o7, %g5\n\tcall .+8\n" else "\trd %pc, %g5\n", to });
            try t.plus(off + 4);
            try t.p("), %{s}\n\tor %{s}, %pc10({s}", .{ d, d, to });
            try t.plus(off + 8);
            try t.p("), %{s}\n", .{d});
            switch (model) {
                .v9 => try t.p("\tsra %{s}, 0, %{s}\n\tadd %{s}, %g5, %{s}\n", .{ d, d, d, d }),
                .v8plus => try t.p("\tadd %{s}, %g5, %{s}\n", .{ d, d }),
                .v8 => {
                    if (m.d == A.as.o7) return error.Unsupported;
                    try t.p("\tadd %{s}, %o7, %{s}\n\tmov %g5, %o7\n", .{ d, d });
                },
            }
            if (direct) return;
            try t.p("\tsethi %got22({s}), %g5\n\tor %g5, %got10({s}), %g5\n\t{s} [%{s}+%g5], %{s}\n", .{ s.text, s.text, if (model == .v9) "ldx" else "ld", d, d });
            var buf: [A.cpu.Code.behind_max]M = undefined;
            for (A.cpu.Code.behind(m.d, x, &buf)) |*i| try t.word(i);
        }
    };
}

/// %g0 to %i7
pub fn sparcName(n: u32) []const u8 {
    const names = [32][]const u8{
        "g0", "g1", "g2", "g3", "g4", "g5", "g6", "g7", "o0", "o1", "o2", "o3", "o4", "o5", "o6", "o7",
        "l0", "l1", "l2", "l3", "l4", "l5", "l6", "l7", "i0", "i1", "i2", "i3", "i4", "i5", "i6", "i7",
    };
    return names[n & 31];
}

/// The call of a function by its name; on SPARC without what stands behind it.
pub fn callText(m: *Module, name: []const u8) Error![]const u8 {
    const far = (m.o.pic or m.o.pie) and !more.isOwn(m, name);
    if (m.arch == .s390x) return m.fmtText("\tbrasl %r14, {s}{s}\n", .{ name, if (far) "@PLT" else "" });
    return m.fmtText("\tcall {s}{s}\n", .{ name, if (far) "@plt" else "" });
}

pub fn write(l: *Function, s: *ir.Scratch) Error!void {
    const m = l.m;
    const f = l.f;
    try soft.run(l);
    if (m.arch == .s390x) {
        const conf: Z.cpu.Config = .{
            .saved_gp = machine.saved(m.arch).gp,
            .saved_sse = if (m.o.soft) 0 else machine.saved(m.arch).sse,
            .distinct_ops = m.z.distinct_ops,
            .load_store_on_cond = m.z.load_store_on_cond,
            .miscellaneous_extensions_3 = m.z.miscellaneous_extensions_3,
            .frame = soft.keepsFrame(l),
            .varargs = l.va.on,
            .floats = !m.o.soft,
            .probe = m.o.probe,
        };
        try Z.cpu.select(f, s, conf);
        const T = Z.cpu.Target;
        const own = [_]u8{comptime machine.base(.s390x).?};
        const r = if (l.dynamic) try opt.regalloc.For(more.Without(T, &own)).run(f, s, conf) else try opt.regalloc.For(T).run(f, s, conf);
        return body(Z, l, s, conf, r);
    }
    const conf: Sparc.cpu.Config = .{
        .model = m.sparc.model,
        .leon = m.sparc.leon,
        // Also for a long double.
        .structure = m.sparc.model != .v9 and l.ret.kind == .pointer,
        .popc = m.sparc.popc,
        .fmaf = m.sparc.fmaf,
        .vis3 = m.sparc.vis3,
        .frame = soft.keepsFrame(l),
        .varargs = l.va.on,
        .probe = m.o.probe,
    };
    if (m.sparc.model == .v8 and !m.sparc.leon) try locked(l);
    if (m.sparc.model != .v9) {
        try opt.split64.run(f, s);
        try opt.split64.simple(f, s);
    }
    try Sparc.cpu.select(f, s, conf);
    const T = Sparc.cpu.Target;
    const own = [_]u8{comptime machine.base(.sparc64).?};
    // Every function has a window, whose registers cost nothing.
    var free = conf;
    free.saved_gp = 0;
    const r = if (l.dynamic) try opt.regalloc.For(more.Without(T, &own)).run(f, s, free) else try opt.regalloc.For(T).run(f, s, free);
    return body(Sparc, l, s, conf, r);
}

/// V8 can only exchange a word, or set a byte. What several threads change goes through the library,
/// and so does what they store: it has locks. (Numbers of 64 bits: see `machine.halvesOf`.)
fn locked(l: *Function) Error!void {
    const f = l.f;
    const c = machine.clobbers(l.m.arch, l.m.abi);
    const at = opt.ir.Loc.gp;
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) {
            const i = f.insts[v];
            defer v = i.next;
            const change = i.op == .swap or i.op == .fetchadd or i.op == .cas;
            if (!change and !(i.op == .store and i.flags.ordered)) continue;
            if (i.ty.size() > 4) continue;
            if (!i.ty.isInt()) return error.Unsupported;
            const n = i.ty.size();
            const strong = try f.before(v, .{ .op = .iconst, .ty = .i32, .imm = 5 });
            var args: [5]ir.V = undefined;
            // Its address may have more than one part.
            args[0] = if ((i.b == none and i.imm == 0) or i.op == .cas) i.a else try f.before(v, if (i.b == none)
                .{ .op = .add, .ty = .i32, .a = i.a, .imm = i.imm }
            else
                .{ .op = .lea, .ty = .i32, .a = i.a, .b = i.b, .scale = i.scale, .imm = i.imm });
            var expected: ir.V = none;
            if (i.op == .cas) {
                if (i.imm != 0) return error.Unsupported;
                expected = try f.before(v, .{ .op = .slot, .ty = .i32, .aux = try f.newSlot(8, 3) });
                _ = try f.before(v, .{ .op = .store, .ty = i.ty, .a = expected, .c = i.c });
                args[1] = expected;
            }
            const new = if (i.op == .cas) i.b else i.c;
            const wide = if (n == 4) new else try f.before(v, .{ .op = .zext, .ty = .i32, .from = i.ty, .a = new });
            args[if (i.op == .cas) 2 else 1] = wide;
            const count: u32 = if (i.op == .cas) 5 else 3;
            for (args[count - @as(u32, if (i.op == .cas) 2 else 1) .. count]) |*x| x.* = strong;
            const base = switch (i.op) {
                .swap => "__atomic_exchange",
                .fetchadd => "__atomic_fetch_add",
                .cas => "__atomic_compare_exchange",
                else => "__atomic_store",
            };
            const name = try l.m.fmtText("{s}_{d}", .{ base, n });
            const info = try f.newExtra(ir.Call.words + 2 * count);
            const back = i.op == .swap or i.op == .fetchadd;
            f.extra[info..][0..ir.Call.words].* = .{ c.gp, c.sse, if (back) at(8) else none, none, 0, 0, 0, none, none, none, none, none, none, count };
            for (args[0..count], 0..) |x, k| f.extra[info + ir.Call.words + 2 * k ..][0..2].* = .{ x, at(@intCast(8 + k)) };
            const call: ir.Inst = .{ .op = .call, .ty = if (back) i.ty else .void, .aux = try l.m.library(name), .info = info, .loc = i.loc };
            f.has_call = true;
            if (i.op != .cas) {
                setTo(f, v, call);
                continue;
            }
            // Either it was as expected, or the function has written what it found.
            _ = try f.before(v, call);
            setTo(f, v, .{ .op = .load, .ty = i.ty, .a = expected, .loc = i.loc });
        }
    }
    l.touched_gp |= c.gp;
    l.touched_sse |= c.sse;
}
/// Another instruction at the same place.
fn setTo(f: *ir.Func, v: ir.V, to: ir.Inst) void {
    const i = &f.insts[v];
    const old = i.*;
    i.* = to;
    i.block = old.block;
    i.prev = old.prev;
    i.next = old.next;
}

fn body(comptime A: type, l: *Function, s: *ir.Scratch, conf0: A.cpu.Config, r0: opt.regalloc.Result) Error!void {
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
        if ((l.touched_gp >> @intCast(own)) & 1 != 0 or f.out_args > 1800) return error.Unsupported;
        r.used_gp |= (@as(u32, 1) << @intCast(own)) & saved.gp;
    }
    conf.frame = conf.frame or try soft.usesStack(l, &r, saved.gp, saved.sse);
    const x: Around = try .begin(l);
    m.number += 1;
    var t: Text(A) = .{ .l = l, .m = m, .number = m.number, .pic = m.o.pic or m.o.pie };
    try A.cpu.run(f, s, conf, &r, &t);
    try t.finish();
    try x.end(l);
}
