//! A finished function for BPF as assembly text: for the Linux kernel, or for Solana.
//!
//! What names nothing is written as the 8 bytes it is, jumps and names as the assembler's
//! instructions for them. There are no unwind tables: only the machine itself knows the frames.

const std = @import("std");
const opt = @import("sig_opt");
const ir = opt.ir;
const none = ir.none;
const cpu = opt.bpf;
const as = cpu.as;
const Loc = ir.Loc;
const Lower = @import("Lower.sig");
const Module = @import("Module.sig");
const x86_64 = @import("x86_64_text.sig");
const Around = x86_64.Around;
const Error = Module.Error;

/// What the processor has; `trap` is `write`'s matter.
pub fn config(m: *const Module) cpu.Config {
    var c: cpu.Config = if (m.bpf.solana) |v| .sbpf(v) else .ebpf(m.bpf.version);
    c.isa.big = m.arch.isBig();
    return c;
}
/// Arguments behind the fifth one are somewhere in the caller's frame, and r5 has the address.
pub fn hasArea(m: *const Module) bool {
    return m.arch.isBpf() and config(m).stack_args == .area;
}
/// Where an argument is then: the fifth one is the first one in memory.
pub fn inArea(at: u32) u32 {
    const x: Loc = @bitCast(at);
    if (x.kind == .stack) return Loc.stack(x.n + 8);
    return if (at == Loc.gp(5)) Loc.stack(0) else at;
}

/// The kernel starts a function in a section of its own; what is in `.text` is called by those.
pub fn isProgram(m: *const Module, section: ?[]const u8) bool {
    if (!m.isKernel()) return false;
    const name = section orelse return false;
    return !std.mem.eql(u8, name, ".text");
}

const Text = struct {
    l: *Lower,
    m: *Module,
    isa: as.Isa,
    number: u32,
    loc: u32 = 0,

    fn p(t: *Text, comptime fmt: []const u8, args: anytype) Error!void {
        return t.m.print(fmt, args);
    }
    pub fn label(t: *Text, b: ir.B) Error!void {
        try t.p(".LBB{d}_{d}:\n", .{ t.number, b });
    }
    fn word(t: *Text, w: u64) Error!void {
        const bytes = as.bytes(w, t.isa.big);
        try t.p("\t.quad 0x{x:0>16}\n", .{std.mem.readInt(u64, &bytes, if (t.isa.big) .big else .little)});
    }
    pub fn inst(t: *Text, m: as.M) Error!void {
        if (m.loc != t.loc and m.loc != 0 and t.m.o.debug_lines) {
            t.loc = m.loc;
            const where = t.l.locs.items[m.loc - 1];
            try t.p("\t.loc {d} {d} 0\n", .{ try t.m.fileNumber(where.file), where.line });
        }
        if (m.aux != none) {
            if (m.op.isJump()) return t.jump(&m);
            const s = &t.m.syms.items[m.aux];
            switch (m.op) {
                .call => {
                    if (s.kind == .blob) return x86_64.writeBlob(t.m, s.text, 0);
                    return t.p("\tcall {s}\n", .{s.text});
                },
                .lddw => {
                    if (s.kind == .blob) return error.Unsupported;
                    try t.p("\tr{d} = {s}", .{ m.d, s.text });
                    if (m.imm > 0) try t.p("+{d}", .{m.imm});
                    if (m.imm < 0) try t.p("{d}", .{m.imm});
                    return t.p(" ll\n", .{});
                },
                else => return error.Unsupported,
            }
        }
        try t.word(as.encode(m, t.isa) catch return error.Unsupported);
        if (m.op == .lddw) try t.word(as.rest(m, t.isa));
    }
    fn jump(t: *Text, m: *const as.M) Error!void {
        if (m.op == .ja or m.op == .jal) return t.p("\t{s} .LBB{d}_{d}\n", .{ if (m.op == .ja) "goto" else "gotol", t.number, m.aux });
        // Whether there is one is the encoder's knowledge.
        var near = m.*;
        near.off = 0;
        _ = as.encode(near, t.isa) catch return error.Unsupported;
        try t.p("\t{t}{s} r{d}, ", .{ m.op, if (m.ty == .i64) "" else "32", m.d });
        if (m.b != as.no_reg) try t.p("r{d}", .{m.b}) else try t.p("{d}", .{if (m.ty == .i64) m.imm else ir.signExtend(m.imm, 32)});
        try t.p(", .LBB{d}_{d}\n", .{ t.number, m.aux });
    }
};

const Floats = struct {
    m: *Module,

    pub fn symbol(x: Floats, lib: opt.softfloat.Lib) Error!u32 {
        return x.m.library(lib.name());
    }
};

pub fn write(l: *Lower, s: *ir.Scratch) Error!void {
    const m = l.m;
    const f = l.f;
    try opt.softfloat.run(f, .{
        .args = .{ Loc.gp(1), Loc.gp(2), Loc.gp(3) },
        .ret = Loc.gp(0),
        .gp_clobber = cpu.clobbers,
    }, Floats{ .m = m });

    var conf = config(m);
    var why: []const u8 = "";
    conf.why = &why;
    var traps = false;
    for (0..f.nb) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) switch (f.insts[v].op) {
            .trap => traps = true,
            .call => if (m.isKernel() and f.insts[v].a != none and f.insts[f.insts[v].a].op != .iconst) {
                m.why = "a call through a pointer, which the kernel does not allow";
                return error.Unsupported;
            },
            // Nobody may look at r1 after a call.
            .callres => if (m.isKernel()) {
                const sym = f.insts[f.insts[v].a].aux;
                // Text says itself what it leaves where.
                if (sym != none and m.syms.items[sym].kind == .blob) continue;
                m.why = "a result of more than 64 bits, which the kernel has no register for";
                return error.Unsupported;
            },
            else => {},
        };
    }
    if (traps) {
        if (m.bpf.solana) |version| {
            if (version < 3) conf.trap = .{ .symbol = try m.library("abort") };
        } else if (isProgram(m, l.g.section)) {
            conf.trap = .exit;
        } else conf.trap = .{ .symbol = try m.library("bpf_throw") };
    }
    const x: Around = try .begin(l);
    m.number += 1;
    var t: Text = .{ .l = l, .m = m, .isa = conf.isa, .number = m.number };
    cpu.generate(f, s, conf, &t) catch |e| {
        if (e == error.Unsupported and why.len != 0) m.why = why;
        return e;
    };
    try x.end(l);
}
