//! A finished function for 32-bit x86 as assembly text, with its unwind directives.
//!
//! What names nothing is written as the bytes it is: zpm's optimizer has an encoder. Where a
//! function moves its stack pointer, esi keeps the place its variables are at (`machine.base`).
//!
//! 32-bit Visual C++: a function that an exception may be caught in, or that has to destroy
//! something then, is in a list of Windows while it runs. Its entry lies right below where esi
//! points: `frame` of lib/include/__msvc_exceptions.h, `entry_size` bytes. Before a call it notes
//! where it is, and the registers that a landing pad wants back.

const std = @import("std");
const opt = @import("sig_opt");
const ir = opt.ir;
const x86_32 = opt.x86_32;
const as = x86_32.as;
const Function = @import("Function.sig");
const Module = @import("Module.sig");
const machine = @import("machine.sig");
const soft = @import("soft.sig");
const x86_64 = @import("x86_64_text.sig");
const Around = x86_64.Around;
const Error = Module.Error;

const names = [8][]const u8{ "%eax", "%ecx", "%edx", "%ebx", "%esp", "%ebp", "%esi", "%edi" };

const entry_size = 36;

const Text = struct {
    l: *Function,
    m: *Module,
    number: u32,
    phase: enum { start, pointer, saves, body } = .start,
    saved: u32 = 0,
    open: bool = true,
    loc: u32 = 0,
    /// In a function that moves the stack pointer: how far it is below the place the code thinks it is.
    depth: i32 = 0,
    /// The stack pointer is right again: the function's end.
    ended: bool = false,
    called: bool = false,
    held: ?as.M = null,

    fn p(t: *Text, comptime fmt: []const u8, args: anytype) Error!void {
        return t.m.print(fmt, args);
    }
    fn cfi(t: *Text, comptime fmt: []const u8, args: anytype) Error!void {
        if (t.m.hasCfi()) try t.m.print(fmt, args);
    }
    fn block(t: *Text, b: u32) Error!void {
        try t.p(".LBB{d}_{d}", .{ t.number, b });
    }
    pub fn label(t: *Text, b: ir.B) Error!void {
        try t.release(null);
        if (t.phase != .body) {
            if (t.l.dynamic) try t.p("\tmovl %esp, {s}\n", .{names[machine.base(.x86).?]});
            if (t.listed()) |table| {
                try t.p("\tpushl ${s}\n\tpushl ${s}\n\tpushl %ebp\n\tsubl $12, %esp\n\tpushl $0\n", .{ t.l.pads.?.first, table });
                try t.p("\tpushl $___sig_eh_personality\n\tpushl %fs:0\n\tmovl %esp, %fs:0\n", .{});
                const room = std.mem.alignForward(u32, t.l.f.out_args, 4);
                if (room >= 4096) return error.Unsupported;
                if (room != 0) try t.p("\tsubl ${d}, %esp\n", .{room});
            }
            t.phase = .body;
        }
        t.ended = false;
        t.depth = 0;
        try t.block(b);
        try t.p(":\n", .{});
        t.open = true;
    }
    pub fn guardBegin(t: *Text) Error!void {
        const x = t.l.pads orelse return error.Unsupported;
        try t.release(null);
        if (x.listed != null) try t.p("\tmovl $.LGB{d}_{d}+1, -28(%esi)\n\tmovl %esp, -24(%esi)\n\tmovl %ebx, -20(%esi)\n\tmovl %edi, -16(%esi)\n", .{ t.number, x.calls.items.len });
        return x.mark(t.m, t.number, false);
    }
    pub fn guardEnd(t: *Text, action: u32, pad: ir.B) Error!void {
        const x = t.l.pads orelse return error.Unsupported;
        try t.release(null);
        try x.mark(t.m, t.number, true);
        if (x.listed != null) try t.p("\tmovl $0, -28(%esi)\n", .{});
        return x.calls.append(t.m.gpa, .{ action, pad });
    }
    fn listed(t: *const Text) ?[]const u8 {
        return (t.l.pads orelse return null).listed;
    }
    fn jump(t: *Text, name: []const u8, b: u32) Error!void {
        try t.p("\t{s} ", .{name});
        try t.block(b);
        try t.p("\n", .{});
    }

    /// Room made on the stack behind a call: for its result, or because the callee took its
    /// arguments off. Only what follows tells.
    fn release(t: *Text, next: ?*const as.M) Error!void {
        const h = t.held orelse return;
        t.held = null;
        if (next) |n| if (n.op == .fstp and n.b == .mem and n.b.mem.base == as.esp and n.b.mem.disp == 0 and n.b.mem.sym == ir.none) {
            t.depth -= h.b.mem.disp;
        };
        try t.write(h);
    }
    /// What is not an argument of a call, but a variable, is found from `base`.
    fn based(t: *Text, x: *as.Mem) void {
        if (x.base != as.esp) return;
        const real = x.disp - t.depth;
        if (real < t.l.f.out_args) return;
        x.base = machine.base(.x86).?;
        x.disp = real;
    }

    pub fn inst(t: *Text, m0: as.M) Error!void {
        var m = m0;
        if (m.loc != t.loc and m.loc != 0 and t.m.o.debug_lines) {
            t.loc = m.loc;
            try t.l.line(m.loc);
        }
        if (m.op == .endbr) return t.write(m);
        if (t.phase != .body) return t.prologue(m);
        if (!t.l.dynamic or t.ended) return t.write(m);
        try t.release(&m);
        const after = t.called;
        t.called = m.op == .call or m.op == .call_sym;
        switch (m.op) {
            .push => {
                if (m.b == .mem) t.based(&m.b.mem);
                try t.write(m);
                t.depth += 4;
                return;
            },
            .pop => {
                // Its address counts from where the stack pointer is afterwards.
                t.depth -= 4;
                if (m.b == .mem) t.based(&m.b.mem);
                return t.write(m);
            },
            .lea => if (m.d == as.esp) {
                if (m.b.mem.base != as.esp or m.b.mem.index != as.no_reg) return error.Unsupported;
                if (after and m.b.mem.disp < 0) {
                    t.held = m;
                    return;
                }
                t.depth -= m.b.mem.disp;
                return t.write(m);
            },
            .store => if (m.a == as.esp) {
                m.a = machine.base(.x86).?;
            },
            .mov, .add, .sub, .@"and" => if (m.d == as.esp or (m.b == .reg and m.b.reg == as.esp)) return error.Unsupported,
            else => {},
        }
        if (m.b == .mem) t.based(&m.b.mem);
        t.based(&m.m2);
        try t.write(m);
    }

    fn prologue(t: *Text, m: as.M) Error!void {
        switch (t.phase) {
            .start => {
                if (m.op != .push) return error.Unsupported;
                try t.write(m);
                try t.cfi("\t.cfi_def_cfa_offset 8\n\t.cfi_offset %ebp, -8\n", .{});
                t.phase = .pointer;
            },
            .pointer => {
                try t.write(m);
                try t.cfi("\t.cfi_def_cfa_register %ebp\n", .{});
                t.phase = .saves;
            },
            else => {
                try t.write(m);
                if (m.op != .push or m.b != .reg) return;
                t.saved += 1;
                try t.cfi("\t.cfi_offset {s}, -{d}\n", .{ names[m.b.reg], 8 + 4 * t.saved });
            },
        }
    }

    fn write(t: *Text, m: as.M) Error!void {
        // It would stay in the list.
        if (!t.ended and t.listed() != null) switch (m.op) {
            .ret, .jmp_sym, .jmp_reg => return error.Unsupported,
            else => {},
        };
        t.open = switch (m.op) {
            .jmp, .ret, .ud2, .jmp_sym, .jmp_reg => false,
            else => true,
        };
        switch (m.op) {
            .jmp => return t.jump("jmp", m.aux),
            .jcc => {
                const n = @tagName(m.cc);
                return t.jump(switch (n.len) {
                    1 => &[2]u8{ 'j', n[0] },
                    else => &[3]u8{ 'j', n[0], n[1] },
                }, m.aux);
            },
            .call_sym, .jmp_sym => {
                const s = &t.m.syms.items[m.aux];
                if (s.kind == .blob) {
                    if (m.op != .call_sym) return error.Unsupported;
                    if (t.l.dynamic and std.mem.eql(u8, s.text, machine.endStack(.x86))) {
                        t.ended = true;
                        if (t.listed() != null) try t.p("\tpushl -{d}(%esi)\n\tpopl %fs:0\n", .{entry_size});
                    }
                    return x86_64.writeBlob(t.m, s.text, t.l.f.out_args);
                }
                if (s.kind == .direct) {
                    try t.p("\t{s} {s}\n", .{ if (m.op == .call_sym) "call" else "jmp", s.text });
                    if (m.op == .jmp_sym) try t.cfi("\t.cfi_restore_state\n", .{});
                    return;
                }
                try t.bytes(m);
            },
            .pop => {
                const last = t.phase == .body and m.b == .reg and m.b.reg == as.ebp;
                if (last) try t.cfi("\t.cfi_remember_state\n", .{});
                try t.bytes(m);
                if (last) try t.cfi("\t.cfi_def_cfa %esp, 4\n", .{});
            },
            .ret, .jmp_reg => {},
            else => return t.bytes(m),
        }
        if (m.op == .ret or m.op == .jmp_reg) try t.bytes(m);
        // Code of other blocks may follow: the frame is there again.
        if (!t.open) try t.cfi("\t.cfi_restore_state\n", .{});
    }

    fn bytes(t: *Text, m: as.M) Error!void {
        const e = as.encode(m) catch return error.Unsupported;
        const b = e.slice();
        var i: usize = 0;
        for (e.refs[0..e.nr]) |r| {
            try t.raw(b[i..r.at]);
            i = r.at + 4;
            const name = if (r.sym == ir.none) "" else t.m.syms.items[r.sym].text;
            switch (r.kind) {
                // The entry of the import table has a name of its own.
                .abs, .import => try t.p("\t.long {s}", .{name}),
                .rel, .call => try t.p("\t.long {s}", .{name}),
                .got => try t.p("\t.long {s}@GOT", .{name}),
                .gotpc => try t.p("\t.long _GLOBAL_OFFSET_TABLE_", .{}),
                // Thread-local variables have text of their own (machine.sig).
                else => return error.Unsupported,
            }
            if (r.addend > 0) try t.p("+{d}", .{r.addend});
            if (r.addend < 0) try t.p("{d}", .{r.addend});
            try t.p("{s}\n", .{switch (r.kind) {
                .rel, .call, .gotpc => "-.",
                else => "",
            }});
        }
        try t.raw(b[i..]);
    }
    fn raw(t: *Text, b: []const u8) Error!void {
        for (b, 0..) |x, i| try t.p("{s}0x{x:0>2}", .{ if (i == 0) "\t.byte " else ", ", x });
        if (b.len != 0) try t.p("\n", .{});
    }
};

/// The backend's view of the registers, with esi taken out.
const Dynamic = struct {
    const T = x86_32.Target;
    pub const Config = T.Config;
    pub const regs = T.regs;
    pub const vec = T.vec;
    pub const fixed = T.fixed ++ [_]u8{machine.base(.x86).?};
    pub const allowed = T.allowed;
    pub const costly = T.costly;
    pub const isLate = T.isLate;
    pub const isDirect = T.isDirect;
    pub const constraints = T.constraints;
};

pub fn write(l: *Function, s: *ir.Scratch) Error!void {
    const m = l.m;
    const f = l.f;
    const saved = machine.saved(.x86).gp;
    const own = @as(u32, 1) << @intCast(machine.base(.x86).?);
    const how = try l.arena.alloc(as.How, m.syms.items.len);
    const pic = m.format == .elf and (m.o.pic or m.o.pie);
    for (how, m.syms.items) |*h, *x| h.* = switch (x.kind) {
        .blob => .absolute,
        .direct => if (pic) .relative else .absolute,
        .indirect => if (m.format == .coff) .import else .got,
    };
    // Windows promises no more than words, and wants no more.
    const aligned: u32 = if (m.format == .coff) 4 else m.abi.stackAlign();
    try soft.run(l);
    const conf: x86_32.Config = .{
        .general = soft.isGeneral(l),
        .saved_gp = saved,
        .sse41 = m.features.sse41,
        .avx = m.features.avx,
        .popcnt = m.features.popcnt,
        .lzcnt = m.features.lzcnt,
        .bmi = m.features.bmi,
        // Whoever calls it may know no more than words.
        .in_align = if (l.g.force_align) 4 else aligned,
        .call_align = aligned,
        .pop = l.pops,
        .how = how,
        .landing = m.o.branches.landing,
        .twice = l.volatile_locals,
    };
    try x86_32.select(f, s, &conf);
    var r = if (l.dynamic) try opt.regalloc.For(Dynamic).run(f, s, conf) else try opt.regalloc.For(x86_32.Target).run(f, s, conf);
    r.used_gp |= l.touched_gp & saved;
    if (l.dynamic) {
        // An `asm` that wants the register, or a frame that has to be found another way.
        if (l.touched_gp & own != 0) return error.Unsupported;
        r.used_gp |= own;
    }
    const x: Around = try .begin(l);
    m.number += 1;
    var t: Text = .{ .l = l, .m = m, .number = m.number };
    _ = try x86_32.run(f, s, conf, &r, &t);
    if (t.held != null) return error.Unsupported;
    if (t.open) try m.print("\tud2\n", .{});
    try x.end(l);
}
