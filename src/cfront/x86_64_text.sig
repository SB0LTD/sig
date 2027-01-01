//! A finished function for x86-64 as assembly text (AT&T), with its unwind directives.
//!
//! The beginning of a function: `push rbp; mov rbp, rsp`, the saved registers, those of the vector
//! registers Windows wants back, and the frame. Without a frame pointer (`Text.bare`) the first two
//! are not there, and the frame has the size that keeps it aligned so.

const std = @import("std");
const opt = @import("sig_opt");
const ir = opt.ir;
const Ty = ir.Ty;
const emit = opt.emit;
const Function = @import("Function.sig");
const Module = @import("Module.sig");
const machine = @import("machine.sig");
const soft = @import("soft.sig");
const Error = Module.Error;

const Text = struct {
    l: *Function,
    m: *Module,
    number: u32,
    avx: bool,
    avx2: bool,
    bmi: bool,
    dynamic: bool,
    extra: u32,
    saved_sse: u32,
    frame: emit.Frame = undefined,
    /// No frame pointer.
    bare: bool = false,
    loc: u32 = 0,
    /// A jump may go behind the last instruction; a return address must not.
    open: bool = true,

    fn p(t: *Text, comptime fmt: []const u8, args: anytype) Error!void {
        return t.m.print(fmt, args);
    }
    fn cfi(t: *Text, comptime fmt: []const u8, args: anytype) Error!void {
        if (t.m.hasCfi()) try t.m.print(fmt, args);
    }
    fn seh(t: *Text, comptime fmt: []const u8, args: anytype) Error!void {
        if (t.m.format == .coff) try t.m.print(fmt, args);
    }

    pub fn point(t: *Text, _: u32, less: bool) Error!void {
        return t.l.point(less);
    }
    pub fn guardBegin(t: *Text) Error!void {
        const x = t.l.pads orelse return error.Unsupported;
        return x.mark(t.m, t.number, false);
    }
    pub fn guardEnd(t: *Text, action: u32, pad: ir.B) Error!void {
        const x = t.l.pads orelse return error.Unsupported;
        try x.mark(t.m, t.number, true);
        return x.calls.append(t.m.gpa, .{ action, pad });
    }

    /// The frame is found from rbp when rsp says nothing.
    fn byFrame(t: *const Text) bool {
        return t.dynamic or t.frame.realign != 0;
    }
    /// Where vector register number `i` of the saved ones is, from rbp. Tables want multiples of
    /// 16 from where they start counting, which is rsp or, with `byFrame`, rbp - `tableBase`.
    fn vectorAt(t: *const Text, i: u32) i32 {
        const pushed: i32 = 8 * @as(i32, @popCount(t.frame.saved_gp));
        if (t.byFrame()) return -up16(pushed) - 16 * @as(i32, @intCast(i + 1));
        const size: i32 = @intCast(t.frame.size);
        return -pushed - @as(i32, @intCast(t.extra)) - size + up16(size) + 16 * @as(i32, @intCast(i));
    }

    /// How far below rbp the tables of Windows say the frame begins. Not below rsp: Windows goes up from
    /// frame to frame and refuses a handler's frame that lies under one it has left already.
    fn tableBase(t: *const Text) i32 {
        const pushed: u32 = 8 * @as(u32, @popCount(t.frame.saved_gp));
        const saved = std.mem.alignForward(u32, pushed, 16) + 16 * @as(u32, @popCount(t.saved_sse));
        return @intCast(@min(240, @max(saved, (pushed + t.extra + t.frame.size) & ~@as(u32, 15))));
    }

    fn reserve(t: *Text, total: u32) Error!void {
        if (!(t.m.format == .coff or t.m.o.probe) or total <= 4096) {
            try t.p("\tsubq ${d}, %rsp\n", .{total});
        } else if (total <= 5 * 4096) {
            // Windows gives the stack out page by page, and elsewhere that is asked for.
            for (0..total / 4096) |_| try t.p("\tsubq $4096, %rsp\n\torq $0, (%rsp)\n", .{});
            if (total % 4096 != 0) try t.p("\tsubq ${d}, %rsp\n", .{total % 4096});
        } else {
            try t.p("\tleaq -{d}(%rsp), %r11\n1:\tsubq $4096, %rsp\n\torq $0, (%rsp)\n\tcmpq %r11, %rsp\n\tja 1b\n\tmovq %r11, %rsp\n", .{total});
        }
    }
    /// The bytes between the saved registers and rsp, without a frame pointer.
    fn bareSize(t: *const Text) u32 {
        return t.frame.bare;
    }
    fn beginBare(t: *Text) Error!void {
        var k: u32 = 0;
        for (0..16) |n| if ((t.frame.saved_gp >> @intCast(n)) & 1 != 0) {
            const name = gp(@intCast(n), .i64);
            k += 1;
            try t.p("\tpushq {s}\n", .{name});
            try t.cfi("\t.cfi_def_cfa_offset {d}\n\t.cfi_offset {s}, -{d}\n", .{ 8 + 8 * k, name, 8 + 8 * k });
            try t.seh("\t.seh_pushreg {s}\n", .{name});
        };
        const total = t.bareSize();
        if (total != 0) {
            try t.reserve(total);
            try t.cfi("\t.cfi_def_cfa_offset {d}\n", .{8 + 8 * k + total});
            try t.seh("\t.seh_stackalloc {d}\n", .{total});
        }
        try t.seh("\t.seh_endprologue\n", .{});
    }
    fn leaveBare(t: *Text) Error!void {
        const total = t.bareSize();
        if (total == 0 and t.frame.saved_gp == 0) return;
        try t.cfi("\t.cfi_remember_state\n", .{});
        var left = 8 + 8 * @as(u32, @popCount(t.frame.saved_gp));
        if (total != 0) {
            try t.p("\taddq ${d}, %rsp\n", .{total});
            try t.cfi("\t.cfi_def_cfa_offset {d}\n", .{left});
        }
        var k: u8 = 16;
        while (k > 0) {
            k -= 1;
            if ((t.frame.saved_gp >> @intCast(k)) & 1 == 0) continue;
            try t.p("\tpopq {s}\n", .{gp(k, .i64)});
            left -= 8;
            try t.cfi("\t.cfi_def_cfa_offset {d}\n", .{left});
        }
    }

    pub fn begin(t: *Text, fr: emit.Frame) Error!void {
        t.frame = fr;
        if (t.m.o.branches.landing) try t.p("\tendbr64\n", .{});
        if (fr.realign != 0) t.bare = false;
        if (t.bare) return t.beginBare();
        try t.p("\tpushq %rbp\n", .{});
        try t.cfi("\t.cfi_def_cfa_offset 16\n\t.cfi_offset %rbp, -16\n", .{});
        try t.seh("\t.seh_pushreg %rbp\n", .{});
        try t.p("\tmovq %rsp, %rbp\n", .{});
        try t.cfi("\t.cfi_def_cfa_register %rbp\n", .{});
        const base = t.tableBase();
        if (t.byFrame()) {
            if (base != 0) try t.seh("\t.seh_stackalloc {d}\n", .{base});
            try t.seh("\t.seh_setframe %rbp, {d}\n", .{base});
        }
        var k: i32 = 0;
        for (0..16) |n| if ((fr.saved_gp >> @intCast(n)) & 1 != 0) {
            const name = gp(@intCast(n), .i64);
            k += 1;
            try t.p("\tpushq {s}\n", .{name});
            try t.cfi("\t.cfi_offset {s}, {d}\n", .{ name, -16 - 8 * k });
            if (t.byFrame()) try t.seh("\t.seh_savereg {s}, {d}\n", .{ name, base - 8 * k }) else try t.seh("\t.seh_pushreg {s}\n", .{name});
        };
        const total = t.extra + fr.size;
        if (total != 0) {
            try t.reserve(total);
            if (!t.byFrame()) try t.seh("\t.seh_stackalloc {d}\n", .{total});
        }
        if (fr.realign != 0) try t.p("\tandq $-{d}, %rsp\n", .{fr.realign});
        var i: u32 = 0;
        for (0..16) |n| if ((t.saved_sse >> @intCast(n)) & 1 != 0) {
            const off = t.vectorAt(i);
            i += 1;
            try t.p("\tmovups %xmm{d}, {d}(%rbp)\n", .{ n, off });
            const from: i32 = if (t.byFrame()) base else 8 * @as(i32, @popCount(fr.saved_gp)) + @as(i32, @intCast(total));
            try t.seh("\t.seh_savexmm %xmm{d}, {d}\n", .{ n, off + from });
        };
        try t.seh("\t.seh_endprologue\n", .{});
    }

    /// The end of the function. `m.imm` 2: it goes on at the address in `m.a`, with the caller's stack.
    fn leave(t: *Text, m: emit.M) Error!void {
        if (t.bare) {
            try t.leaveBare();
            if (m.imm == 2) try t.p("\tjmpq *%{s}\n", .{gp(m.a, .i64)}) else try t.p("\tretq\n", .{});
            if (t.bareSize() != 0 or t.frame.saved_gp != 0) try t.cfi("\t.cfi_restore_state\n", .{});
            return;
        }
        var i: u32 = 0;
        for (0..16) |n| if ((t.saved_sse >> @intCast(n)) & 1 != 0) {
            try t.p("\tmovups {d}(%rbp), %xmm{d}\n", .{ t.vectorAt(i), n });
            i += 1;
        };
        const n: i32 = @popCount(t.frame.saved_gp);
        const total = t.extra + t.frame.size;
        // Windows recognizes a function's end by its form: from rbp only if the tables name it.
        if (t.m.format == .coff and !t.byFrame()) {
            if (total != 0) try t.p("\taddq ${d}, %rsp\n", .{total});
        } else if (t.byFrame() or total != 0) try t.p("\tleaq {d}(%rbp), %rsp\n", .{-8 * n});
        var k: u8 = 16;
        while (k > 0) {
            k -= 1;
            if ((t.frame.saved_gp >> @intCast(k)) & 1 != 0) try t.p("\tpopq {s}\n", .{gp(k, .i64)});
        }
        try t.cfi("\t.cfi_remember_state\n", .{});
        try t.p("\tpopq %rbp\n", .{});
        try t.cfi("\t.cfi_def_cfa %rsp, 8\n", .{});
        if (m.imm == 2) try t.p("\tjmpq *%{s}\n", .{gp(m.a, .i64)}) else try t.p("\tretq\n", .{});
        // Code of other blocks may follow: the frame is there again.
        try t.cfi("\t.cfi_restore_state\n", .{});
    }

    fn block(t: *Text, b: u32) Error!void {
        try t.p("{s}BB{d}_{d}", .{ if (t.m.format == .macho) "L" else ".L", t.number, b });
    }
    pub fn label(t: *Text, b: ir.B) Error!void {
        try t.block(b);
        try t.p(":\n", .{});
        t.open = true;
    }
    fn jump(t: *Text, name: []const u8, b: u32) Error!void {
        try t.p("\t{s} ", .{name});
        try t.block(b);
        try t.p("\n", .{});
    }

    fn mem(t: *Text, x: emit.Mem) Error!void {
        if (x.disp != 0) try t.p("{d}", .{x.disp});
        try t.p("({s}", .{gp(x.base, .i64)});
        if (x.index != 0xff) try t.p(",{s},{d}", .{ gp(x.index, .i64), @as(u32, 1) << @intCast(x.scale) });
        try t.p(")", .{});
    }
    fn arg(t: *Text, b: emit.Arg, ty: Ty) Error!void {
        switch (b) {
            .reg => |x| try t.p("{f}", .{Reg{ .n = x, .ty = ty }}),
            .imm => |x| try t.p("${d}", .{ir.signExtend(x, ty.bits())}),
            .mem => |x| try t.mem(x),
            .none => return error.Unsupported,
        }
    }
    /// op b, d
    fn two(t: *Text, name: []const u8, b: emit.Arg, from: Ty, d: u8, ty: Ty) Error!void {
        try t.p("\t{s} ", .{name});
        try t.arg(b, from);
        try t.p(", {f}\n", .{Reg{ .n = d, .ty = ty }});
    }
    /// With the letter for the width.
    fn sized(t: *Text, name: []const u8, b: emit.Arg, d: u8, ty: Ty) Error!void {
        try t.p("\t{s}{c} ", .{ name, letter(ty) });
        try t.arg(b, ty);
        try t.p(", {s}\n", .{gp(d, ty)});
    }
    fn one(t: *Text, name: []const u8, d: u8, ty: Ty) Error!void {
        try t.p("\t{s}{c} {s}\n", .{ name, letter(ty), gp(d, ty) });
    }
    fn v(t: *const Text) []const u8 {
        return if (t.avx) "v" else "";
    }
    /// d <- a op b; without AVX a is d.
    fn three(t: *Text, name: []const u8, m: *const emit.M, ty: Ty) Error!void {
        if (!t.avx and m.a != m.d) return error.Unsupported;
        try t.p("\t{s}{s} ", .{ t.v(), name });
        try t.arg(m.b, ty);
        if (t.avx) try t.p(", {f}", .{Reg{ .n = m.a, .ty = ty }});
        try t.p(", {f}\n", .{Reg{ .n = m.d, .ty = ty }});
    }
    fn fl(t: *Text, comptime name: []const u8, m: *const emit.M) Error!void {
        try t.three(switch (m.ty) {
            .f32 => name ++ "ss",
            .f64 => name ++ "sd",
            .v2f64, .v4f64 => name ++ "pd",
            else => name ++ "ps",
        }, m, m.ty);
    }
    fn ints(t: *Text, comptime name: []const u8, m: *const emit.M) Error!void {
        try t.three(switch (m.ty.elem()) {
            .i8 => name ++ "b",
            .i16 => name ++ "w",
            .i32 => name ++ "d",
            else => name ++ "q",
        }, m, m.ty);
    }
    /// A float operation with one operand.
    fn alone(t: *Text, comptime name: []const u8, imm: ?i64, m: *const emit.M) Error!void {
        const whole = switch (m.ty) {
            .f32 => name ++ "ss",
            .f64 => name ++ "sd",
            .v2f64, .v4f64 => name ++ "pd",
            else => name ++ "ps",
        };
        try t.p("\t{s}{s} ", .{ t.v(), whole });
        if (imm) |x| try t.p("${d}, ", .{x});
        try t.arg(m.b, m.ty);
        if (t.avx and !m.ty.isVec()) {
            if (m.b != .reg) return error.Unsupported;
            try t.p(", {f}", .{Reg{ .n = m.b.reg, .ty = m.ty }});
        }
        try t.p(", {f}\n", .{Reg{ .n = m.d, .ty = m.ty }});
    }

    pub fn inst(t: *Text, m: emit.M) Error!void {
        if (m.loc != t.loc and m.loc != 0 and t.m.o.debug_lines) {
            t.loc = m.loc;
            try t.l.line(m.loc);
        }
        const ty = m.ty;
        t.open = switch (m.op) {
            .jmp, .ret, .ud2, .jump_table, .jump_entry => false,
            else => true,
        };
        switch (m.op) {
            .jump_table => {
                // Every entry is a jump of five bytes: nothing among the code that is no code, and
                // nothing for the linker.
                const to = gp(opt.regalloc.scratch_gp, .i64);
                const at = gp(m.a, .i64);
                try t.p("\tleaq 1f(%rip), {s}\n\tleaq ({s},{s},4), {s}\n\taddq {s}, {s}\n\tjmpq *{s}\n1:\n", .{ to, to, at, to, at, to, to });
            },
            .jump_entry => {
                try t.p("\t.byte 0xe9\n\t.long ", .{});
                try t.block(m.aux);
                try t.p("-.-4\n", .{});
            },
            .vmins, .vmaxs => {
                const least = m.op == .vmins;
                try t.three(switch (ty.elem()) {
                    .i8 => if (least) "pminsb" else "pmaxsb",
                    .i16 => if (least) "pminsw" else "pmaxsw",
                    .i32 => if (least) "pminsd" else "pmaxsd",
                    else => return error.Unsupported,
                }, &m, ty);
            },
            .vminu, .vmaxu => {
                const least = m.op == .vminu;
                try t.three(switch (ty.elem()) {
                    .i8 => if (least) "pminub" else "pmaxub",
                    .i16 => if (least) "pminuw" else "pmaxuw",
                    .i32 => if (least) "pminud" else "pmaxud",
                    else => return error.Unsupported,
                }, &m, ty);
            },
            .vcmpeq => try t.ints("pcmpeq", &m),
            .vcmpgt => try t.ints("pcmpgt", &m),
            .lengthen => {
                if (m.b != .reg) return error.Unsupported;
                const name: []const u8 = switch (m.from) {
                    .i8 => switch (ty.elem()) {
                        .i16 => "bw",
                        .i32 => "bd",
                        else => "bq",
                    },
                    .i16 => if (ty.elem() == .i32) "wd" else "wq",
                    .i32 => "dq",
                    else => return error.Unsupported,
                };
                try t.p("\t{s}pmov{s}{s} {f}, {f}\n", .{ t.v(), if (m.imm != 0) "sx" else "zx", name, Reg{ .n = m.b.reg, .ty = .v4i32 }, Reg{ .n = m.d, .ty = ty } });
            },
            .unpack => try t.three(switch (ty.elem()) {
                .i8 => "punpcklbw",
                .i16 => "punpcklwd",
                else => "punpckldq",
            }, &m, ty),
            .vandn => try t.three("pandn", &m, ty),
            .vcmp => {
                if (m.b != .reg or (!t.avx and m.a != m.d)) return error.Unsupported;
                try t.p("\t{s}cmp{s} ${d}, {f}", .{ t.v(), switch (ty) {
                    .v2f64, .v4f64 => "pd",
                    .v4f32, .v8f32 => "ps",
                    else => return error.Unsupported,
                }, m.imm, Reg{ .n = m.b.reg, .ty = ty } });
                if (t.avx) try t.p(", {f}", .{Reg{ .n = m.a, .ty = ty }});
                try t.p(", {f}\n", .{Reg{ .n = m.d, .ty = ty }});
            },
            .vblend => {
                if (m.b != .reg or !t.avx) return error.Unsupported;
                try t.p("\tvpblendvb {f}, {f}, {f}, {f}\n", .{ Reg{ .n = @intCast(m.imm), .ty = ty }, Reg{ .n = m.b.reg, .ty = ty }, Reg{ .n = m.a, .ty = ty }, Reg{ .n = m.d, .ty = ty } });
            },
            .vbits => try t.p("\t{s}{s} {f}, {s}\n", .{ t.v(), switch (m.from.elem()) {
                .i8 => "pmovmskb",
                .i32, .f32 => "movmskps",
                .i64, .f64 => "movmskpd",
                else => return error.Unsupported,
            }, Reg{ .n = m.a, .ty = m.from }, gp(m.d, .i32) }),
            .vpack => try t.three("packsswb", &m, ty),
            .mov => {
                if (m.b == .imm) {
                    const x = m.b.imm;
                    if (ty != .i64 or (x >= 0 and x <= std.math.maxInt(u32))) {
                        // The whole register: constants of any narrow type.
                        return t.p("\tmovl ${d}, {s}\n", .{ @as(u32, @truncate(@as(u64, @bitCast(x)))), gp(m.d, .i32) });
                    }
                    const short = x == @as(i32, @truncate(x));
                    return t.p("\t{s} ${d}, {s}\n", .{ if (short) "movq" else "movabsq", x, gp(m.d, .i64) });
                }
                try t.sized("mov", m.b, m.d, ty);
            },
            .store => {
                try t.p("\tmov{c} ", .{letter(ty)});
                if (m.a == 0xff) try t.p("${d}", .{ir.signExtend(m.imm, ty.bits())}) else try t.p("{s}", .{gp(m.a, ty)});
                try t.p(", ", .{});
                try t.mem(m.b.mem);
                try t.p("\n", .{});
            },
            .lea => try t.sized("lea", m.b, m.d, if (ty == .i32) .i32 else .i64),
            .lea_sym => {
                const s = &t.m.syms.items[m.aux];
                const far = t.m.o.code_model == .medium or t.m.o.code_model == .large;
                switch (s.kind) {
                    .direct => if (far) try t.p("\tmovabsq ${s}, {s}\n", .{ s.text, gp(m.d, .i64) }) else try t.p("\tleaq {s}(%rip), {s}\n", .{ s.text, gp(m.d, .i64) }),
                    .indirect => try t.p("\tmovq {s}{s}(%rip), {s}\n", .{ s.text, if (t.m.format == .coff) "" else "@GOTPCREL", gp(m.d, .i64) }),
                    .blob => return error.Unsupported,
                }
            },
            .movzx => if (m.from == .i32) try t.sized("mov", m.b, m.d, .i32) else try t.two(if (m.from == .i8) "movzbl" else "movzwl", m.b, m.from, m.d, .i32),
            .movsx => {
                const wide = ty == .i64;
                if (ty.size() < 4) return t.two("movsbw", m.b, m.from, m.d, ty);
                try t.two(switch (m.from) {
                    .i8 => if (wide) "movsbq" else "movsbl",
                    .i16 => if (wide) "movswq" else "movswl",
                    else => "movslq",
                }, m.b, m.from, m.d, ty);
            },
            .add => try t.sized("add", m.b, m.d, ty),
            .sub => try t.sized("sub", m.b, m.d, ty),
            .@"and" => try t.sized("and", m.b, m.d, ty),
            .@"or" => try t.sized("or", m.b, m.d, ty),
            .xor => try t.sized("xor", m.b, m.d, ty),
            .imul => try t.sized("imul", m.b, m.d, ty),
            .imul3 => {
                try t.p("\timul{c} ${d}, ", .{ letter(ty), ir.signExtend(m.imm, ty.bits()) });
                try t.arg(m.b, ty);
                try t.p(", {s}\n", .{gp(m.d, ty)});
            },
            .cmp => try t.sized("cmp", m.b, m.a, ty),
            .@"test" => {
                if (m.b == .mem) {
                    // This instruction has its memory on the other side.
                    try t.p("\ttest{c} {s}, ", .{ letter(ty), gp(m.a, ty) });
                    try t.mem(m.b.mem);
                    return t.p("\n", .{});
                }
                try t.sized("test", m.b, m.a, ty);
            },
            .shl, .shr, .sar => {
                const name = @tagName(m.op);
                if (m.b == .imm) try t.p("\t{s}{c} ${d}, {s}\n", .{ name, letter(ty), m.b.imm & 63, gp(m.d, ty) }) else try t.p("\t{s}{c} %cl, {s}\n", .{ name, letter(ty), gp(m.d, ty) });
            },
            .ror => {
                if (m.b == .imm) try t.p("\tror{c} ${d}, {s}\n", .{ letter(ty), m.b.imm, gp(m.d, ty) }) else try t.p("\tror{c} %cl, {s}\n", .{ letter(ty), gp(m.d, ty) });
            },
            .shlx, .shrx, .sarx => {
                if (m.b != .reg) return error.Unsupported;
                try t.p("\t{s}{c} {s}, {s}, {s}\n", .{ @tagName(m.op), letter(ty), gp(m.b.reg, ty), gp(m.a, ty), gp(m.d, ty) });
            },
            .neg => try t.one("neg", m.d, ty),
            .not => try t.one("not", m.d, ty),
            .bswap => try t.one("bswap", m.d, ty),
            .mul_hi => try t.one("mul", m.a, ty),
            .imul_hi => try t.one("imul", m.a, ty),
            .cdq => try t.p("\t{s}\n", .{if (ty == .i64) "cqto" else "cltd"}),
            .div => try t.one("div", m.a, ty),
            .idiv => try t.one("idiv", m.a, ty),
            .lzcnt => try t.sized("lzcnt", m.b, m.d, ty),
            .tzcnt => try t.sized(if (t.bmi) "tzcnt" else "bsf", m.b, m.d, ty),
            .popcnt => try t.sized("popcnt", m.b, m.d, ty),
            .setcc => {
                const d = gp(m.d, .i8);
                if (m.float and m.cc == .eq) return t.p("\tsete {s}\n\tsetnp %r10b\n\tandb %r10b, {s}\n", .{ d, d });
                if (m.float and m.cc == .ne) return t.p("\tsetne {s}\n\tsetp %r10b\n\torb %r10b, {s}\n", .{ d, d });
                try t.p("\tset{s} {s}\n", .{ cond(m.cc), d });
            },
            .cmov => {
                if (m.b != .reg) return error.Unsupported;
                const w: Ty = if (ty == .i64) .i64 else .i32;
                const c = letter(w);
                const d = gp(m.d, w);
                const x = gp(m.b.reg, w);
                if (m.float and m.cc == .eq) {
                    const s = gp(opt.regalloc.scratch_gp, w);
                    return t.p("\tmov{c} {s}, {s}\n\tcmovne{c} {s}, {s}\n\tcmovp{c} {s}, {s}\n\tmov{c} {s}, {s}\n", .{ c, x, s, c, d, s, c, d, s, c, s, d });
                }
                if (m.float and m.cc == .ne) return t.p("\tcmovne{c} {s}, {s}\n\tcmovp{c} {s}, {s}\n", .{ c, x, d, c, x, d });
                try t.p("\tcmov{s}{c} {s}, {s}\n", .{ cond(m.cc), c, x, d });
            },
            .xchg_mem, .xadd_mem, .cas_mem => {
                const name = switch (m.op) {
                    .xchg_mem => "xchg",
                    .xadd_mem => "lock xadd",
                    else => "lock cmpxchg",
                };
                try t.p("\t{s}{c} {s}, ", .{ name, letter(ty), gp(if (m.op == .cas_mem) m.a else m.d, ty) });
                try t.mem(m.b.mem);
                try t.p("\n", .{});
            },
            .mfence => try t.p("\tmfence\n", .{}),
            .xchg => try t.p("\txchgq {s}, {s}\n", .{ gp(m.a, .i64), gp(m.d, .i64) }),
            .jmp => try t.jump("jmp", m.aux),
            .jcc => {
                if (m.float and m.cc == .eq) {
                    try t.p("\tjp 1f\n", .{});
                    try t.jump("je", m.aux);
                    return t.p("1:\n", .{});
                }
                if (m.float and m.cc == .ne) {
                    try t.jump("jne", m.aux);
                    return t.jump("jp", m.aux);
                }
                try t.jump(switch (m.cc) {
                    inline else => |c| "j" ++ comptime cond(c),
                }, m.aux);
            },
            .call_sym => {
                const s = &t.m.syms.items[m.aux];
                switch (s.kind) {
                    .direct => if (t.m.o.code_model == .large)
                        try t.p("\tmovabsq ${s}, {s}\n\tcallq *{s}\n", .{ s.text, gp(opt.regalloc.scratch_gp, .i64), gp(opt.regalloc.scratch_gp, .i64) })
                    else
                        try t.p("\tcallq {s}{s}\n", .{ s.text, if (t.m.format == .elf) "@PLT" else "" }),
                    .indirect => try t.p("\tcallq *{s}{s}(%rip)\n", .{ s.text, if (t.m.format == .coff) "" else "@GOTPCREL" }),
                    .blob => try writeBlob(t.m, s.text, t.l.f.out_args),
                }
            },
            .call_reg => try t.p("\tcallq *{s}\n", .{gp(m.a, .i64)}),
            .ret => try t.leave(m),
            .ud2 => try t.p("\tud2\n", .{}),
            .endbr => try t.p("\tendbr64\n", .{}),
            .bytes => {
                var buf: [400]u8 = undefined;
                try t.p("{s}", .{try opt.x86_vector.text(m.bytes.?.slice(), &buf)});
            },
            .fmov => try t.two(if (t.avx) "vmovaps" else "movaps", m.b, ty, m.d, ty),
            .fload => try t.two(t.move(ty), m.b, ty, m.d, ty),
            .fstore => {
                try t.p("\t{s} {f}, ", .{ t.move(ty), Reg{ .n = m.a, .ty = ty } });
                try t.mem(m.b.mem);
                try t.p("\n", .{});
            },
            .gp_to_sse => {
                const wide = ty == .i64;
                try t.p("\t{s}{s} ", .{ t.v(), if (wide) "movq" else "movd" });
                try t.arg(m.b, if (wide) .i64 else .i32);
                try t.p(", {f}\n", .{Reg{ .n = m.d, .ty = .v4f32 }});
            },
            .sse_to_gp => {
                const wide = ty.size() == 8;
                try t.p("\t{s}{s} {f}, {s}\n", .{ t.v(), if (wide) "movq" else "movd", Reg{ .n = m.a, .ty = .v4f32 }, gp(m.d, if (wide) .i64 else .i32) });
            },
            .fadd => try t.fl("add", &m),
            .fsub => try t.fl("sub", &m),
            .fmul => try t.fl("mul", &m),
            .fdiv => try t.fl("div", &m),
            .fmin => try t.fl("min", &m),
            .fmax => try t.fl("max", &m),
            .fand, .fxor => {
                // There is no scalar form.
                const w: Ty = if (ty.size() == 32) .v8f32 else .v4f32;
                try t.three(if (m.op == .fand) "andps" else "xorps", &m, w);
            },
            .fsqrt => try t.alone("sqrt", null, &m),
            .fround => try t.alone("round", m.imm, &m),
            .fma213 => {
                const form = switch (m.imm) {
                    0 => "vfmadd213",
                    1 => "vfnmadd213",
                    2 => "vfmsub213",
                    3 => "vfnmsub213",
                    else => return error.Unsupported,
                };
                try t.p("\t{s}{s} ", .{ form, switch (ty) {
                    .f32 => "ss",
                    .f64 => "sd",
                    .v2f64, .v4f64 => "pd",
                    else => "ps",
                } });
                try t.arg(m.b, ty);
                try t.p(", {f}, {f}\n", .{ Reg{ .n = m.a, .ty = ty }, Reg{ .n = m.d, .ty = ty } });
            },
            .fcmp => try t.p2(if (ty == .f32) "ucomiss" else "ucomisd", m.b, m.a, ty),
            .cvt_int_float => {
                const name = if (ty == .f32) "cvtsi2ss" else "cvtsi2sd";
                try t.p("\t{s}{s}{c} ", .{ t.v(), name, letter(m.from) });
                try t.arg(m.b, m.from);
                const d: Reg = .{ .n = m.d, .ty = ty };
                if (t.avx) try t.p(", {f}", .{d});
                try t.p(", {f}\n", .{d});
            },
            .cvt_float_int => {
                try t.p("\t{s}{s} ", .{ t.v(), if (m.from == .f32) "cvttss2si" else "cvttsd2si" });
                try t.arg(m.b, m.from);
                try t.p(", {s}\n", .{gp(m.d, ty)});
            },
            .cvt_float => {
                if (m.b != .reg) return error.Unsupported;
                const x: Reg = .{ .n = m.b.reg, .ty = m.from };
                try t.p("\t{s}{s} {f}", .{ t.v(), if (ty == .f64) "cvtss2sd" else "cvtsd2ss", x });
                if (t.avx) try t.p(", {f}", .{x});
                try t.p(", {f}\n", .{Reg{ .n = m.d, .ty = ty }});
            },
            .vadd => try t.ints("padd", &m),
            .vsub => try t.ints("psub", &m),
            .vmul => try t.ints("pmull", &m),
            .vpairs => try t.three("pmaddwd", &m, ty),
            .vand => try t.three("pand", &m, ty),
            .vor => try t.three("por", &m, ty),
            .vxor => try t.three("pxor", &m, ty),
            .splat => {
                if (m.b != .reg) return error.Unsupported;
                const x: Reg = .{ .n = m.b.reg, .ty = .v4f32 };
                const d: Reg = .{ .n = m.d, .ty = ty };
                const wide: ?[]const u8 = switch (ty) {
                    .v8f32 => "vbroadcastss",
                    .v4f64 => "vbroadcastsd",
                    .v8i32 => "vpbroadcastd",
                    .v4i64 => "vpbroadcastq",
                    .v16i8, .v32i8 => "vpbroadcastb",
                    .v8i16, .v16i16 => "vpbroadcastw",
                    else => null,
                };
                if (wide) |name| {
                    if (!t.avx2) return error.Unsupported;
                    return t.p("\t{s} {f}, {f}\n", .{ name, x, d });
                }
                const how: u32 = if (ty == .v4f32 or ty == .v4i32) 0 else 0x44;
                try t.p("\t{s}pshufd ${d}, {f}, {f}\n", .{ t.v(), how, x, d });
            },
            .extract_half => try t.p("\tvextractf128 $1, {f}, {f}\n", .{ Reg{ .n = m.a, .ty = .v8f32 }, Reg{ .n = m.d, .ty = .v4f32 } }),
            .shuffle => {
                if (m.b != .reg) return error.Unsupported;
                try t.p("\t{s}pshufd ${d}, {f}, {f}\n", .{ t.v(), m.imm & 255, Reg{ .n = m.b.reg, .ty = .v4f32 }, Reg{ .n = m.d, .ty = .v4f32 } });
            },
            .zero => {
                const d: Reg = .{ .n = m.d, .ty = .v4f32 };
                if (t.avx) try t.p("\tvxorps {f}, {f}, {f}\n", .{ d, d, d }) else try t.p("\txorps {f}, {f}\n", .{ d, d });
            },
            .vshl, .vshr, .vsar => {
                if (m.b != .imm or (!t.avx and m.a != m.d)) return error.Unsupported;
                try t.p("\t{s}{s}{c} ${d}, ", .{ t.v(), switch (m.op) {
                    .vshl => "psll",
                    .vshr => "psrl",
                    else => "psra",
                }, @as(u8, switch (ty.elem()) {
                    .i16 => 'w',
                    .i32 => 'd',
                    .i64 => if (m.op == .vsar) return error.Unsupported else 'q',
                    else => return error.Unsupported,
                }), m.b.imm });
                if (t.avx) try t.p("{f}, ", .{Reg{ .n = m.a, .ty = ty }});
                try t.p("{f}\n", .{Reg{ .n = m.d, .ty = ty }});
            },
        }
    }
    /// op b, a
    fn p2(t: *Text, name: []const u8, b: emit.Arg, a: u8, ty: Ty) Error!void {
        try t.p("\t{s}{s} ", .{ t.v(), name });
        try t.arg(b, ty);
        try t.p(", {f}\n", .{Reg{ .n = a, .ty = ty }});
    }
    fn move(t: *const Text, ty: Ty) []const u8 {
        if (ty.isVec()) return if (t.avx) "vmovups" else "movups";
        if (ty == .f32) return if (t.avx) "vmovss" else "movss";
        return if (t.avx) "vmovsd" else "movsd";
    }
};

fn up16(x: i32) i32 {
    return (x + 15) & -16;
}
fn letter(ty: Ty) u8 {
    return switch (ty.size()) {
        1 => 'b',
        2 => 'w',
        4 => 'l',
        else => 'q',
    };
}
fn cond(cc: ir.Cc) []const u8 {
    return switch (cc) {
        .eq => "e",
        .ne => "ne",
        .slt => "l",
        .sle => "le",
        .sgt => "g",
        .sge => "ge",
        .ult => "b",
        .ule => "be",
        .ugt => "a",
        .uge => "ae",
    };
}
fn gp(n: u8, ty: Ty) []const u8 {
    const names = [4][16][]const u8{
        .{ "%al", "%cl", "%dl", "%bl", "%spl", "%bpl", "%sil", "%dil", "%r8b", "%r9b", "%r10b", "%r11b", "%r12b", "%r13b", "%r14b", "%r15b" },
        .{ "%ax", "%cx", "%dx", "%bx", "%sp", "%bp", "%si", "%di", "%r8w", "%r9w", "%r10w", "%r11w", "%r12w", "%r13w", "%r14w", "%r15w" },
        .{ "%eax", "%ecx", "%edx", "%ebx", "%esp", "%ebp", "%esi", "%edi", "%r8d", "%r9d", "%r10d", "%r11d", "%r12d", "%r13d", "%r14d", "%r15d" },
        .{ "%rax", "%rcx", "%rdx", "%rbx", "%rsp", "%rbp", "%rsi", "%rdi", "%r8", "%r9", "%r10", "%r11", "%r12", "%r13", "%r14", "%r15" },
    };
    return names[
        switch (ty.size()) {
            1 => @as(usize, 0),
            2 => 1,
            4 => 2,
            else => 3,
        }
    ][n & 15];
}
const Reg = struct {
    n: u8,
    ty: Ty,
    pub fn format(r: Reg, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (r.n < 16) return w.writeAll(gp(r.n, r.ty));
        try w.print("%{s}{d}", .{ if (r.ty.size() == 32) "ymm" else "xmm", r.n - 16 });
    }
};

/// A blob, with the size of the arguments its function passes on the stack where it asks for it.
pub fn writeBlob(m: *Module, text: []const u8, out_args: u32) Error!void {
    var rest = text;
    while (std.mem.find(u8, rest, "@OUT@")) |i| {
        try m.print("{s}{d}", .{ rest[0..i], out_args });
        rest = rest[i + "@OUT@".len ..];
    }
    try m.print("{s}", .{rest});
}

/// The lines before the code of a function and the labels around it; `end` closes it.
pub const Around = struct {
    name: []const u8,
    first: []const u8,
    last: []const u8,
    /// PowerPC, ELFv1: the name is that of a description of the function.
    described: bool = false,

    pub fn begin(l: *Function) Error!Around {
        const m = l.m;
        const g = l.g;
        const name = try m.quoted(g.link);
        try enter(l, name);
        const x: Around = .{ .name = name, .first = try m.localLabel("func_begin"), .last = try m.localLabel("func_end"), .described = m.ppc.elfv1 };
        const al: u32 = @max(g.alignment, @as(u32, if (m.arch.isBpf()) 8 else if (!machine.isX86(m.arch)) 4 else if (m.o.small) 1 else 16));
        // Between functions only what fills the gap: `.p2align` of a code section uses nops.
        try m.alignTo(al);
        switch (m.format) {
            .elf => try m.print("\t.type {s},{c}function\n", .{ name, m.sigil() }),
            .coff => try m.print("\t.def {s}\n\t.scl {d}\n\t.type 32\n\t.endef\n", .{ name, @as(u32, if (g.isLocal()) 3 else 2) }),
            .macho => {},
        }
        // -export goes to another section and comes back.
        try m.linkage(g, name);
        if (m.format == .coff and g.dllexport) try m.section(g.section orelse "", .text, m.o.function_sections, g.link);
        if (m.arch == .thumb) try m.print("\t.thumb_func\n", .{});
        if (x.described) {
            // In the group of the function, if it is in one: the two stay or go together.
            if (g.selectany and g.section == null) {
                try m.print("\t.section .opd,\"awG\",@progbits,{s},comdat\n", .{name});
            } else try m.print("\t.section .opd,\"aw\",@progbits\n", .{});
            try m.print("\t.p2align 3\n{s}:\n\t.quad {s}, .TOC.@tocbase, 0\n\t.previous\n{s}:\n", .{ name, x.first, x.first });
        } else try m.print("{s}:\n{s}:\n", .{ name, x.first });
        if (l.ehabi != .none) try m.print("\t.fnstart\n", .{});
        if (m.hasSeh()) try m.print("\t.seh_proc {s}\n", .{name}) else if (m.hasCfi()) try m.print("\t.cfi_startproc\n", .{});
        if (l.pads) |p| {
            p.first = x.first;
            p.last = x.last;
            try m.print("{s}", .{p.head});
        }
        // Functions have the number of their place in `ranges`, which is that in the tables for debuggers too.
        if (m.o.debug_lines and m.o.codeview) try m.print("\t.cv_func_id {d}\n", .{m.ranges.items.len});
        if (l.first_loc != 0) try l.line(l.first_loc);
        return x;
    }
    /// The section of the function.
    fn enter(l: *Function, name: []const u8) Error!void {
        const m = l.m;
        const g = l.g;
        if (g.selectany and m.format == .coff) {
            try m.print("\t.section .text${s},\"xr\",discard,{s}\n", .{ g.link, name });
        } else try m.section(g.section orelse "", .text, m.o.function_sections, g.link);
    }
    pub fn end(x: Around, l: *Function) Error!void {
        const m = l.m;
        if (l.pads) |p| if (m.hasSeh()) {
            // The table follows what the unwinder knows of the function.
            try m.print("\t.seh_handlerdata\n", .{});
            try p.table(p.ctx, p);
            try enter(l, x.name);
        };
        if (m.hasSeh()) try m.print("\t.seh_endproc\n", .{}) else if (m.hasCfi()) try m.print("\t.cfi_endproc\n", .{});
        try m.print("{s}:\n", .{x.last});
        if (m.format == .elf) try m.print("\t.size {s}, {s}-{s}\n", .{ x.name, x.last, if (x.described) x.first else x.name });
        if (m.o.debug_lines) try m.ranges.append(m.gpa, .{ .start = x.first, .end = x.last });
        if (l.ehabi != .none) {
            if (l.ehabi == .ends) try m.print("\t.cantunwind\n", .{});
            // The table follows what the unwinder does with the registers, in one section.
            if (l.pads) |p| {
                try m.print("\t.personality __gxx_personality_v0\n\t.handlerdata\n", .{});
                try p.table(p.ctx, p);
            }
            try m.print("\t.fnend\n", .{});
        } else if (l.pads) |p| if (!m.hasSeh()) try p.table(p.ctx, p);
    }
};

pub fn write(l: *Function, s: *ir.Scratch) Error!void {
    const m = l.m;
    const f = l.f;
    // What this function must give back is the matter of its own convention.
    const win = l.abi == .win64;
    const saved_gp: u32 = if (win) 0xf0c8 else 0xf008;
    const saved_sse: u32 = if (win) 0xffc0 else 0;
    try soft.run(l);
    var conf: emit.Config = .{
        .regs = .{ .saved_gp = saved_gp, .saved_sse = saved_sse, .bmi2 = m.features.bmi2, .avx = m.features.avx, .general = m.o.general_only or soft.isGeneral(l) },
        .feat = m.features,
        .in_align = 16,
        .call_align = 16,
        .dynamic = l.dynamic,
        .landing = m.o.branches.landing,
        .twice = l.volatile_locals,
    };
    if (conf.dynamic) try opt.overalign.run(f, conf.in_align);
    try opt.select.run(f, s, conf.feat);
    var r = try opt.regalloc.run(f, s, conf.regs);
    r.used_gp |= l.touched_gp & saved_gp;
    r.used_sse |= l.touched_sse & saved_sse;
    const vectors = r.used_sse & saved_sse;
    if (vectors != 0) conf.extra = 16 * @as(u32, @popCount(vectors)) + 16;

    const x: Around = try .begin(l);
    m.number += 1;
    var t: Text = .{
        .l = l,
        .m = m,
        .number = m.number,
        .avx = m.features.avx,
        .avx2 = m.features.avx2,
        .bmi = m.features.bmi,
        .dynamic = l.dynamic,
        .extra = conf.extra,
        .saved_sse = vectors,
        .bare = vectors == 0 and !soft.keepsFrame(l) and !emit.namesFrame(f),
    };
    _ = try emit.run(f, s, conf, &r, &t);
    if (t.open) try m.print("\tud2\n", .{});
    try x.end(l);
}
