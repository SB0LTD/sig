//! A finished function for ARM64 as assembly text, with its unwind directives.
//!
//! What names nothing is written as the word it is (`.inst`): zpm's optimizer has an encoder.

const std = @import("std");
const opt = @import("sig_opt");
const ir = opt.ir;
const arm64 = opt.arm64;
const as = arm64.as;
const Function = @import("Function.sig");
const Module = @import("Module.sig");
const x86_64 = @import("x86_64_text.sig");
const soft = @import("soft.sig");
const Around = x86_64.Around;
const Error = Module.Error;

const sp = as.sp;
const fp = 29;

const Text = struct {
    l: *Function,
    m: *Module,
    number: u32,
    /// Windows wants the registers of a variadic function right below the arguments on the stack.
    home: bool,
    /// Bytes for the saved registers, and how many of them have been written.
    saved: u32,
    left: u32,
    phase: enum { first, pointer, saves, frame, body, epilogue } = .first,
    open: bool = true,
    ends: bool = false,
    loc: u32 = 0,

    fn p(t: *Text, comptime fmt: []const u8, args: anytype) Error!void {
        return t.m.print(fmt, args);
    }
    fn cfi(t: *Text, comptime fmt: []const u8, args: anytype) Error!void {
        if (t.m.hasCfi()) try t.m.print(fmt, args);
    }
    fn seh(t: *Text, comptime fmt: []const u8, args: anytype) Error!void {
        if (t.m.format == .coff) try t.m.print(fmt, args);
    }
    fn word(t: *Text, m: as.M) Error!void {
        try t.p("\t.inst 0x{x:0>8}\n", .{as.encode(m, m.imm) catch return error.Unsupported});
    }

    /// What follows is the end of the function.
    pub fn leaving(t: *Text) void {
        t.ends = true;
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

    fn block(t: *Text, b: u32) Error!void {
        try t.p("{s}BB{d}_{d}", .{ if (t.m.format == .macho) "L" else ".L", t.number, b });
    }
    pub fn label(t: *Text, b: ir.B) Error!void {
        switch (t.phase) {
            .body => {},
            .epilogue => t.phase = .body,
            else => {
                try t.seh("\t.seh_endprologue\n", .{});
                t.phase = .body;
            },
        }
        try t.block(b);
        try t.p(":\n", .{});
        t.open = true;
    }

    /// Saved registers in the prologue and back again in the epilogue. Windows describes a pair
    /// only if the second register follows the first.
    fn saves(t: *Text, m: as.M) Error!void {
        const pair = m.op == .stp or m.op == .ldp;
        const vec = m.d >= as.vec;
        const r: u8 = if (vec) 'd' else 'x';
        const load = m.op == .ldp or m.op == .ldr;
        const n = m.d & 31;
        const windows = t.m.format == .coff;
        if (pair and !(windows and m.c != m.d + 1)) {
            try t.p("\t{s} {c}{d}, {c}{d}, [sp, #{d}]\n", .{ if (load) "ldp" else "stp", r, n, r, m.c & 31, m.imm });
            try t.seh("\t.seh_save_{s} {c}{d}, {d}\n", .{ if (vec) "fregp" else "regp", r, n, m.imm });
        } else for (0..@as(usize, if (pair) 2 else 1)) |k| {
            const g = if (k == 0) n else m.c & 31;
            const off = m.imm + 8 * @as(i64, @intCast(k));
            try t.p("\t{s} {c}{d}, [sp, #{d}]\n", .{ if (load) "ldr" else "str", r, g, off });
            try t.seh("\t.seh_save_{s} {c}{d}, {d}\n", .{ if (vec) "freg" else "reg", r, g, off });
        }
        if (load) return;
        // From the caller's stack pointer.
        const at = -16 - @as(i64, t.saved) + m.imm;
        try t.cfi("\t.cfi_offset {c}{d}, {d}\n", .{ r, n, at });
        if (pair) try t.cfi("\t.cfi_offset {c}{d}, {d}\n", .{ r, m.c & 31, at + 8 });
        t.left -= if (pair) 2 else 1;
        if (t.left != 0) return;
        t.phase = .frame;
        if (windows) {
            // The same value again: now the tables can find the saved registers from the frame
            // pointer, wherever the stack pointer goes.
            try t.p("\tadd x29, sp, #{d}\n", .{t.saved});
            try t.seh("\t.seh_add_fp {d}\n", .{t.saved});
        }
    }

    fn prologue(t: *Text, m: as.M) Error!void {
        switch (t.phase) {
            .first => {
                if (m.op == .hint) {
                    if (m.imm == as.Hint.pacibsp) try t.cfi("\t.cfi_b_key_frame\n", .{});
                    try t.word(m);
                    if (m.imm != as.Hint.bti_c) try t.cfi("\t.cfi_negate_ra_state\n", .{});
                    return t.seh("\t.seh_nop\n", .{});
                }
                if (m.op != .stp_pre) return error.Unsupported;
                if (t.home) try t.p("\tsub sp, sp, #64\n\t.seh_stackalloc 64\n", .{});
                try t.p("\tstp x29, x30, [sp, #-16]!\n", .{});
                try t.seh("\t.seh_save_fplr_x 16\n", .{});
                try t.cfi("\t.cfi_def_cfa_offset 16\n\t.cfi_offset x30, -8\n\t.cfi_offset x29, -16\n", .{});
                t.phase = .pointer;
            },
            .pointer => {
                if (m.op != .add_imm or m.d != fp) return error.Unsupported;
                try t.p("\tmov x29, sp\n", .{});
                try t.seh("\t.seh_set_fp\n", .{});
                try t.cfi("\t.cfi_def_cfa x29, 16\n", .{});
                t.phase = if (t.saved != 0) .saves else .frame;
            },
            .saves => switch (m.op) {
                .sub_imm => {
                    try t.p("\tsub sp, sp, #{d}\n", .{t.saved});
                    try t.seh("\t.seh_stackalloc {d}\n", .{t.saved});
                },
                .stp, .str => try t.saves(m),
                else => return error.Unsupported,
            },
            .frame => {
                // The end of the loop that touches every page.
                if (m.op == .cbnz) try t.p("\tcbnz x{d}, .-{d}\n", .{ m.a, -4 * m.imm }) else try t.word(m);
                if (m.op == .sub_imm and m.d == sp and m.a == sp)
                    try t.seh("\t.seh_stackalloc {d}\n", .{m.imm << @intCast(m.shift)})
                else
                    try t.seh("\t.seh_nop\n", .{});
            },
            .body, .epilogue => unreachable,
        }
    }

    fn epilogue(t: *Text, m: as.M) Error!void {
        switch (m.op) {
            .add_imm, .sub_imm => {
                try t.word(m);
                if (m.a == fp) {
                    if (m.imm == 0) try t.seh("\t.seh_set_fp\n", .{}) else try t.seh("\t.seh_add_fp {d}\n", .{m.imm << @intCast(m.shift)});
                } else try t.seh("\t.seh_stackalloc {d}\n", .{m.imm << @intCast(m.shift)});
            },
            .ldp, .ldr => try t.saves(m),
            .ldp_post => {
                try t.cfi("\t.cfi_remember_state\n", .{});
                try t.p("\tldp x29, x30, [sp], #16\n", .{});
                try t.seh("\t.seh_save_fplr_x 16\n", .{});
                try t.cfi("\t.cfi_def_cfa sp, 0\n\t.cfi_restore x30\n\t.cfi_restore x29\n", .{});
                if (t.home) try t.p("\tadd sp, sp, #64\n\t.seh_stackalloc 64\n", .{});
            },
            .hint => {
                try t.word(m);
                try t.cfi("\t.cfi_negate_ra_state\n", .{});
            },
            .ret, .br => {
                try t.seh("\t.seh_endepilogue\n", .{});
                if (m.op == .br) try t.p("\tbr x{d}\n", .{m.a}) else try t.p("\tret\n", .{});
                // Code of other blocks may follow: the frame is there again.
                try t.cfi("\t.cfi_restore_state\n", .{});
                t.phase = .body;
                t.open = false;
                t.ends = false;
            },
            else => return error.Unsupported,
        }
    }

    /// Where a branch goes: a block, or so many instructions from here.
    fn target(t: *Text, m: as.M) Error!void {
        if (m.aux != std.math.maxInt(u32)) return t.block(m.aux);
        if (m.op == .tbz or m.op == .tbnz) return error.Unsupported;
        if (m.imm < 0) try t.p(".-{d}", .{-4 * m.imm}) else try t.p(".+{d}", .{4 * m.imm});
    }

    pub fn inst(t: *Text, m: as.M) Error!void {
        switch (t.phase) {
            .body => {},
            .epilogue => return t.epilogue(m),
            else => return t.prologue(m),
        }
        if (m.loc != t.loc and m.loc != 0 and t.m.o.debug_lines) {
            t.loc = m.loc;
            try t.l.line(m.loc);
        }
        // The end of a function moves the stack pointer. Where it starts with loads they may
        // still count as the body: the registers are in memory until the stack pointer moves.
        if (t.ends and (m.op == .ldp_post or ((m.op == .add_imm or m.op == .sub_imm) and m.d == sp))) {
            try t.seh("\t.seh_startepilogue\n", .{});
            t.phase = .epilogue;
            return t.epilogue(m);
        }
        if (m.op == .ret or m.op == .br) t.ends = false;
        t.open = switch (m.op) {
            .b, .ret, .br, .brk => false,
            else => true,
        };
        switch (m.op) {
            .b => {
                try t.p("\tb ", .{});
                try t.target(m);
                try t.p("\n", .{});
            },
            .bcond => {
                try t.p("\tb.{t} ", .{m.cc});
                try t.target(m);
                try t.p("\n", .{});
            },
            .cbz, .cbnz => {
                try t.p("\t{t} {c}{s}, ", .{ m.op, @as(u8, if (m.ty == .i64) 'x' else 'w'), number(m.a) });
                try t.target(m);
                try t.p("\n", .{});
            },
            .tbz, .tbnz => {
                try t.p("\t{t} {c}{s}, #{d}, ", .{ m.op, @as(u8, if (m.imm > 31) 'x' else 'w'), number(m.a), m.imm });
                try t.target(m);
                try t.p("\n", .{});
            },
            .bl => {
                const s = &t.m.syms.items[m.aux];
                switch (s.kind) {
                    .direct => if (t.m.o.code_model == .large) {
                        try t.address(16, s, 0);
                        try t.p("\tblr x16\n", .{});
                    } else try t.p("\tbl {s}\n", .{s.text}),
                    .indirect => {
                        try t.address(16, s, 0);
                        try t.p("\tblr x16\n", .{});
                    },
                    .blob => try x86_64.writeBlob(t.m, s.text, t.l.f.out_args),
                }
            },
            .sym => try t.address(m.d, &t.m.syms.items[m.aux], m.imm),
            else => try t.word(m),
        }
    }

    fn address(t: *Text, d: u8, s: *const Module.Sym, off: i64) Error!void {
        if (d >= 31) return error.Unsupported;
        const macho = t.m.format == .macho;
        switch (s.kind) {
            .direct => {
                switch (t.m.o.code_model) {
                    .tiny => {
                        try t.p("\tadr x{d}, {s}", .{ d, s.text });
                        try t.plus(off);
                        return t.p("\n", .{});
                    },
                    .large => {
                        for ([_][]const u8{ "g3", "g2_nc", "g1_nc", "g0_nc" }, 0..) |part, i| {
                            try t.p("\t{s} x{d}, #:abs_{s}:{s}", .{ if (i == 0) "movz" else "movk", d, part, s.text });
                            try t.plus(off);
                            try t.p("\n", .{});
                        }
                        return;
                    },
                    else => {},
                }
                const page = if (macho) "@PAGE" else "";
                const rest = if (macho) "@PAGEOFF" else "";
                try t.p("\tadrp x{d}, {s}{s}", .{ d, s.text, page });
                try t.plus(off);
                try t.p("\n\tadd x{d}, x{d}, {s}{s}{s}", .{ d, d, if (macho) "" else ":lo12:", s.text, rest });
                try t.plus(off);
                try t.p("\n", .{});
            },
            .indirect => {
                switch (t.m.format) {
                    .elf => try t.p("\tadrp x{d}, :got:{s}\n\tldr x{d}, [x{d}, :got_lo12:{s}]\n", .{ d, s.text, d, d, s.text }),
                    .macho => try t.p("\tadrp x{d}, {s}@GOTPAGE\n\tldr x{d}, [x{d}, {s}@GOTPAGEOFF]\n", .{ d, s.text, d, d, s.text }),
                    .coff => try t.p("\tadrp x{d}, {s}\n\tldr x{d}, [x{d}, :lo12:{s}]\n", .{ d, s.text, d, d, s.text }),
                }
                const n = @abs(off);
                const op = if (off < 0) "sub" else "add";
                if (n >= 1 << 24) return error.Unsupported;
                if (n >> 12 != 0) try t.p("\t{s} x{d}, x{d}, #{d}, lsl #12\n", .{ op, d, d, n >> 12 });
                if (n & 4095 != 0) try t.p("\t{s} x{d}, x{d}, #{d}\n", .{ op, d, d, n & 4095 });
            },
            .blob => return error.Unsupported,
        }
    }
    fn plus(t: *Text, off: i64) Error!void {
        if (off > 0) try t.p("+{d}", .{off}) else if (off < 0) try t.p("{d}", .{off});
    }
};

/// The register's number, or `zr`.
fn number(n: u8) []const u8 {
    const names = [32][]const u8{ "0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "10", "11", "12", "13", "14", "15", "16", "17", "18", "19", "20", "21", "22", "23", "24", "25", "26", "27", "28", "29", "30", "zr" };
    return names[n & 31];
}

pub fn write(l: *Function, s: *ir.Scratch) Error!void {
    const m = l.m;
    const f = l.f;
    try soft.run(l);
    const general = soft.isGeneral(l);
    if (general) try opt.softfloat.countBits(f);
    var conf: arm64.Config = .{
        .general = general,
        .lse = m.lse,
        .frame = soft.keepsFrame(l),
        .probe = m.o.probe or m.format == .coff,
        .dynamic = l.dynamic,
        .landing = m.o.branches.landing,
        .twice = l.volatile_locals,
        .sign = switch (m.o.branches.sign) {
            .none => .none,
            .stored => .stored,
            .all => .all,
        },
        .key_b = m.o.branches.key_b,
    };
    if (conf.dynamic) try opt.overalign.run(f, 16);
    try arm64.select(f, s);
    var r = try opt.regalloc.For(arm64.Target).run(f, s, conf);
    r.used_gp |= l.touched_gp & conf.saved_gp;
    r.used_sse |= l.touched_sse & conf.saved_sse;
    conf.frame = conf.frame or try soft.usesStack(l, &r, conf.saved_gp, conf.saved_sse);
    const n: u32 = @as(u32, @popCount(r.used_gp & conf.saved_gp)) + @popCount(r.used_sse & conf.saved_sse);

    const x: Around = try .begin(l);
    m.number += 1;
    var t: Text = .{
        .l = l,
        .m = m,
        .number = m.number,
        .home = l.abi == .win_arm64 and l.va.on,
        .saved = std.mem.alignForward(u32, 8 * n, 16),
        .left = n,
    };
    try arm64.run(f, s, conf, &r, &t);
    if (t.home) f.built.?.size += 64;
    if (t.open) try m.print("\tbrk #1\n", .{});
    try x.end(l);
}
