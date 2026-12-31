//! The text of inline assembly for 32-bit ARM, as A32 or Thumb-2, in the unified syntax of ARM's
//! manuals: the general instructions, those for the system and for microcontrollers, moves of
//! float registers, local labels, a few directives, and symbols as operands.
//!
//! What it does not know is refused: `why` says what that was.

const std = @import("std");
const opt = @import("sig_opt");

const as = opt.arm32.as;
const M = as.M;
const Cond = as.Cond;
const Allocator = std.mem.Allocator;
pub const Error = Allocator.Error || error{Unsupported};

const vec = as.vec;
const sp = as.sp;
const pc = as.pc;

pub const Target = union(enum) {
    /// A symbol the caller knows by this number.
    sym: u32,
    /// Part of the text.
    name: []const u8,
};
/// What the linker writes.
pub const Kind = enum { call, jump, movw, movt, abs, rel };
pub const Fix = struct { at: u32, kind: Kind, target: Target, off: i64 = 0 };

pub const Operand = struct {
    name: []const u8,
    is: union(enum) {
        /// 0-15 general; from `vec` on the lower half of a float register.
        reg: u8,
        /// All of a float register.
        double: u8,
        /// The memory that this general register holds the address of.
        mem: u8,
        imm: i64,
        sym: struct { id: u32, off: i64 },
    },
};
pub const Options = struct {
    thumb: bool,
    /// movw and movt.
    v7: bool,
    /// The text begins at a multiple of 4: it may align what follows, and in Thumb read what
    /// stands behind it.
    aligned: bool,
    /// A microcontroller: other special registers.
    mclass: bool,
    /// `arm32.as.Isa`'s. This file knows Thumb-2 and A32 only.
    thumb1: bool = false,
    base8: bool = false,
};

pub threadlocal var why: []const u8 = "";
threadlocal var text_of_why: [160]u8 = undefined;
fn no(comptime what: []const u8, name: []const u8) error{Unsupported} {
    const n = name[0..@min(name.len, 100)];
    why = std.fmt.bufPrint(&text_of_why, "inline assembly: " ++ what ++ " '{s}'", .{n}) catch what;
    return error.Unsupported;
}

pub const Code = struct {
    bytes: []u8,
    fixes: []Fix,
    /// What in `bytes` is data, where the target has another order for it.
    data: []const @import("Mir.sig").Range = &.{},

    pub fn deinit(c: *Code, gpa: Allocator) void {
        gpa.free(c.bytes);
        gpa.free(c.fixes);
        c.* = undefined;
    }
};

/// A general register by its name.
pub fn general(name: []const u8) ?u8 {
    const eql = std.ascii.eqlIgnoreCase;
    for ([_]struct { []const u8, u8 }{
        .{ "sp", 13 }, .{ "lr", 14 }, .{ "pc", 15 }, .{ "ip", 12 }, .{ "fp", 11 }, .{ "sl", 10 }, .{ "sb", 9 },
    }) |x| if (eql(name, x[0])) return x[1];
    const n = numbered(name, 1) orelse return null;
    return switch (std.ascii.toLower(name[0])) {
        'r' => if (n < 16) n else null,
        'a' => if (n >= 1 and n <= 4) n - 1 else null,
        'v' => if (n >= 1 and n <= 8) n + 3 else null,
        else => null,
    };
}
fn numbered(name: []const u8, from: usize) ?u8 {
    if (name.len <= from or name.len > from + 2) return null;
    if (name.len > from + 1 and name[from] == '0') return null;
    for (name[from..]) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(u8, name[from..], 10) catch null;
}
/// A float register by its name; `n` counts those of its size.
pub const Float = struct { n: u8, double: bool };
pub fn float(name: []const u8) ?Float {
    if (name.len < 2) return null;
    const n = numbered(name, 1) orelse return null;
    if (n >= 32) return null;
    return switch (std.ascii.toLower(name[0])) {
        's' => .{ .n = n, .double = false },
        'd' => .{ .n = n, .double = true },
        else => null,
    };
}

pub fn assemble(gpa: Allocator, text: []const u8, operands: []const Operand, o: Options) Error!Code {
    var p: Text = .{ .gpa = gpa, .operands = operands, .o = o };
    defer p.items.deinit(gpa);
    defer p.labels.deinit(gpa);
    // The names first: whether one is here decides what a jump to it is.
    p.names_only = true;
    try p.run(text);
    p.named = p.labels.items.len;
    p.names_only = false;
    try p.run(text);
    return p.finish();
}

/// A label of the text, or where to look for it.
const Place = union(enum) {
    /// The index of the label among those the first round found.
    named: u32,
    /// The first with this number that is not among the first `seen`, or the last that is.
    after: struct { number: u32, seen: u32 },
    before: struct { number: u32, seen: u32 },
};
/// A symbol or label, less a label, and a number.
const Value = struct {
    off: i64 = 0,
    sym: ?Target = null,
    here: ?Place = null,
    less: ?Place = null,

    fn number(v: *const Value) ?i64 {
        return if (v.sym == null and v.here == null and v.less == null) v.off else null;
    }
};

const Item = struct {
    n: u8 = 0,
    b: [8]u8 = @splat(0),
    fix: ?struct { kind: Kind, value: Value } = null,
    /// Its distance to a label is part of it.
    to: ?struct { how: enum { b, bl, ldr, adr, cbz }, m: M, place: Place, off: i64 = 0 } = null,
    /// 2 bytes, as long as the distance allows it.
    short: bool = false,
    /// The distance between two labels.
    diff: ?struct { a: Place, b: Place, off: i64 } = null,
    /// Fills up to a multiple of this.
    fill: u32 = 0,
    at: u32 = 0,
};
const Label = struct { name: []const u8, item: u32 };

const Mn = enum {
    @"and", eor, sub, rsb, add, adc, sbc, orr, bic, orn, // three operands
    mov, mvn, movw, movt, cmp, cmn, tst, teq, cpy, neg,
    lsl, lsr, asr, ror, mul, mla, mls, umull, smull, udiv, sdiv,
    clz, rbit, rev, sxtb, sxth, uxtb, uxth,
    ldr, ldrb, ldrh, ldrsb, ldrsh, str, strb, strh,
    ldrex, ldrexb, ldrexh, ldrexd, strex, strexb, strexh, strexd,
    push, pop, ldm, ldmia, ldmfd, ldmdb, ldmib, ldmda, stm, stmia, stmea, stmdb, stmfd, stmib, stmda,
    b, bl, blx, bx, adr, svc, swi,
    nop, yield, wfe, wfi, sev, mrs, msr, mrc, mcr, mrrc, mcrr,
    vmrs, vmsr, vmov, vldmia, vldmdb, vstmia, vstmdb, vpush, vpop, vldr, vstr,

    fn setsFlags(m: Mn) bool {
        return switch (m) {
            .@"and", .eor, .sub, .rsb, .add, .adc, .sbc, .orr, .bic, .orn, .mov, .mvn, .neg, .lsl, .lsr, .asr, .ror, .mul, .mla, .umull, .smull => true,
            else => false,
        };
    }
};
const Name = struct { m: Mn, s: bool = false, cc: Cond = .al };
fn condition(x: []const u8) ?Cond {
    if (x.len == 0) return .al;
    if (std.mem.eql(u8, x, "hs")) return .cs;
    if (std.mem.eql(u8, x, "lo")) return .cc;
    return std.meta.stringToEnum(Cond, x);
}
fn parseName(name: []const u8) ?Name {
    var best: ?Name = null;
    var len: usize = 0;
    for (std.enums.values(Mn)) |m| {
        const t = @tagName(m);
        if (t.len <= len or !std.mem.startsWith(u8, name, t)) continue;
        const rest = name[t.len..];
        if (condition(rest)) |cc| {
            best = .{ .m = m, .cc = cc };
        } else if (rest[0] == 's' and m.setsFlags()) {
            best = .{ .m = m, .s = true, .cc = condition(rest[1..]) orelse continue };
        } else continue;
        len = t.len;
    }
    return best;
}

const Text = struct {
    gpa: Allocator,
    operands: []const Operand,
    o: Options,
    items: std.ArrayList(Item) = .empty,
    /// First the names of the first round, then all labels of the second as they come.
    labels: std.ArrayList(Label) = .empty,
    named: usize = 0,
    names_only: bool = false,
    end: u32 = 0,

    fn run(p: *Text, text: []const u8) Error!void {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            var end = std.mem.indexOfScalar(u8, line, '@') orelse line.len;
            if (std.mem.indexOf(u8, line[0..end], "//")) |x| end = x;
            var parts = std.mem.splitScalar(u8, line[0..end], ';');
            while (parts.next()) |part| try p.statement(std.mem.trim(u8, part, " \t\r"));
        }
    }
    fn statement(p: *Text, s0: []const u8) Error!void {
        var s = s0;
        // Labels before it.
        while (true) {
            var n: usize = 0;
            while (n < s.len and isName(s[n])) n += 1;
            if (n == 0 or n == s.len or s[n] != ':') break;
            try p.label(s[0..n]);
            s = std.mem.trim(u8, s[n + 1 ..], " \t");
        }
        if (s.len == 0 or p.names_only) return;
        var n: usize = 0;
        while (n < s.len and s[n] != ' ' and s[n] != '\t') n += 1;
        var in: Input = .{ .p = p, .s = std.mem.trim(u8, s[n..], " \t") };
        if (s[0] == '.') return p.directive(s[1..n], &in);
        var low: [12]u8 = undefined;
        if (n > low.len) return no("instruction", s[0..n]);
        std.ascii.lowerString(low[0..n], s[0..n]);
        var name: []const u8 = low[0..n];
        var wide = false;
        if (std.mem.endsWith(u8, name, ".w")) {
            wide = true;
            name = name[0 .. name.len - 2];
        }
        try p.instruction(name, wide, &in);
        if (in.s.len != 0) return no("what follows", in.s);
    }
    fn label(p: *Text, name: []const u8) Error!void {
        const number = std.ascii.isDigit(name[0]);
        if (p.names_only) {
            if (number) return;
            for (p.labels.items) |x| if (std.mem.eql(u8, x.name, name)) return no("a second label", name);
            return p.labels.append(p.gpa, .{ .name = name, .item = 0 });
        }
        const here: u32 = @intCast(p.items.items.len);
        if (!number) for (p.labels.items[0..p.named]) |*x| if (std.mem.eql(u8, x.name, name)) {
            x.item = here;
            return;
        };
        try p.labels.append(p.gpa, .{ .name = name, .item = here });
    }
    fn local(p: *const Text, name: []const u8) ?Place {
        for (p.labels.items[0..p.named], 0..) |x, i| if (std.mem.eql(u8, x.name, name)) return .{ .named = @intCast(i) };
        return null;
    }

    fn directive(p: *Text, name: []const u8, in: *Input) Error!void {
        const eql = std.mem.eql;
        if (std.mem.startsWith(u8, name, "cfi_")) return;
        for ([_][]const u8{ "fnstart", "fnend", "cantunwind", "save", "pad", "setfp", "thumb_func" }) |x| if (eql(u8, name, x)) return;
        if (eql(u8, name, "syntax")) return if (eql(u8, in.s, "unified")) {} else no("syntax", in.s);
        if (eql(u8, name, "thumb") or eql(u8, name, "arm")) return if (eql(u8, name, "thumb") == p.o.thumb) {} else no("the other instruction set", name);
        for ([_][]const u8{ "weak", "hidden", "globl", "global", "protected", "local", "type", "size" }) |x| if (eql(u8, name, x)) {
            // It says how the symbol is bound; here only references to symbols of others are made.
            const end = std.mem.indexOfAny(u8, in.s, ", \t") orelse in.s.len;
            if (p.local(in.s[0..end]) != null) return no("a symbol made by", in.s);
            return;
        };
        const bytes = eql(u8, name, "balign");
        if (bytes or eql(u8, name, "align") or eql(u8, name, "p2align")) {
            const x = try in.constant();
            if (in.s.len != 0) return no("alignment", in.s);
            const most: i64 = if (bytes) 4 else 2;
            if (x < 0 or x > most or (bytes and x == 3)) return no("alignment of more than 4", name);
            const n = if (bytes) @as(u32, @intCast(@max(x, 1))) else @as(u32, 1) << @intCast(x);
            // What the text's own instructions have keeps the promise without knowing where it is.
            if (n > (if (p.o.thumb) @as(u32, 2) else 4) and !p.o.aligned) return no("alignment inside a Thumb function", name);
            return p.items.append(p.gpa, .{ .fill = n });
        }
        if (eql(u8, name, "inst") or eql(u8, name, "inst.n") or eql(u8, name, "inst.w")) {
            const x = std.math.cast(u32, try in.constant()) orelse return no("instruction", name);
            if (in.s.len != 0) return no("what follows", in.s);
            const small = p.o.thumb and !eql(u8, name, "inst.w") and x < 0xe800;
            if (small) return p.half(x);
            if (p.o.thumb and x >> 27 < 0b11101) return no("instruction", name);
            return p.word(x);
        }
        const size: u8 = for ([_]struct { []const u8, u8 }{
            .{ "byte", 1 }, .{ "short", 2 }, .{ "hword", 2 }, .{ "2byte", 2 }, .{ "word", 4 }, .{ "long", 4 }, .{ "4byte", 4 },
        }) |x| {
            if (eql(u8, name, x[0])) break x[1];
        } else return no("directive", name);
        while (true) {
            const v = try in.value();
            var i: Item = .{ .n = size };
            if (v.number()) |x| {
                std.mem.writeInt(u64, &i.b, @bitCast(x), .little);
            } else {
                if (size != 4) return no("a symbol in", name);
                if (v.sym != null) {
                    i.fix = .{ .kind = if (v.less != null) .rel else .abs, .value = v };
                } else if (v.here != null and v.less != null) {
                    i.diff = .{ .a = v.here.?, .b = v.less.?, .off = v.off };
                } else return no("the address of a label in", name);
            }
            try p.items.append(p.gpa, i);
            if (in.s.len == 0) return;
            try in.comma();
        }
    }

    // What is written.

    fn inst(p: *Text, m: M) Error!void {
        const c = as.encode(m, 0, .{ .thumb = p.o.thumb }) catch return no("operands of", @tagName(m.op));
        var i: Item = .{ .n = c.n };
        @memcpy(i.b[0..c.n], c.b[0..c.n]);
        try p.items.append(p.gpa, i);
    }
    fn half(p: *Text, x: u32) Error!void {
        var i: Item = .{ .n = 2 };
        std.mem.writeInt(u16, i.b[0..2], @intCast(x & 0xffff), .little);
        try p.items.append(p.gpa, i);
    }
    fn wordItem(p: *const Text, x: u32) Item {
        var i: Item = .{ .n = 4 };
        // A long Thumb instruction is two halves, the upper one first.
        std.mem.writeInt(u32, i.b[0..4], if (p.o.thumb) std.math.rotl(u32, x, 16) else x, .little);
        return i;
    }
    /// An instruction of 4 bytes that is what it is.
    fn word(p: *Text, x: u32) Error!void {
        try p.items.append(p.gpa, p.wordItem(x));
    }
    /// The same if `cc`.
    fn wordIf(p: *Text, cc: Cond, x: u32) Error!void {
        const c = @as(u32, @backingInt(cc)) << 28;
        if (!p.o.thumb) return p.word(c | (x & 0x0fff_ffff));
        try p.only(cc);
        try p.word(0xe000_0000 | (x & 0x1fff_ffff));
    }
    /// Thumb: the next instruction only if `cc`.
    fn only(p: *Text, cc: Cond) Error!void {
        if (cc != .al) try p.half(0xbf08 | (@as(u32, @backingInt(cc)) << 4));
    }
    /// The condition in A32's place.
    fn always(p: *Text, cc: Cond, name: []const u8) Error!void {
        _ = p;
        if (cc != .al) return no("a condition of", name);
    }

    fn instruction(p: *Text, name: []const u8, wide: bool, in: *Input) Error!void {
        const t = p.o.thumb;
        if (name.len == 0) return no("instruction", name);
        if (try p.plain(name, in)) return;
        const n = parseName(name) orelse return no("instruction", name);
        const cc = n.cc;
        switch (n.m) {
            .@"and", .eor, .sub, .rsb, .add, .adc, .sbc, .orr, .bic, .orn => {
                const d = try in.reg();
                try in.comma();
                const first = try in.second();
                var m: M = .{ .op = std.meta.stringToEnum(as.Op, @tagName(n.m)).?, .cc = cc, .s = n.s, .d = d, .a = d };
                var x = first;
                if (first == .reg and in.tryComma()) {
                    if (in.shift()) |sh| {
                        x = .{ .shifted = try in.shiftBy(first.reg, sh) };
                    } else {
                        m.a = first.reg;
                        x = try in.second();
                        if (x == .reg and in.tryComma()) {
                    // Not in one step: the register would be gone before it is read.
                    const by = try in.shiftBy(x.reg, in.shift() orelse return no("operand of", name));
                    x = .{ .shifted = by };
                }
                    }
                }
                return p.arith(m, x, wide);
            },
            .mov, .mvn, .cpy => {
                var m: M = .{ .op = if (n.m == .mvn) .mvn else .mov, .cc = cc, .s = n.s, .d = try in.reg() };
                try in.comma();
                var x = try in.second();
                if (x == .reg and in.tryComma()) {
                    // Not in one step: the register would be gone before it is read.
                    const by = try in.shiftBy(x.reg, in.shift() orelse return no("operand of", name));
                    x = .{ .shifted = by };
                }
                if (x == .imm and m.op == .mov and !m.s and !as.fits(x.imm, t) and !as.fits(~x.imm, t)) {
                    if (!p.o.v7 or x.imm < 0 or x.imm > 0xffff) return no("the constant of", name);
                    m.op = .movw;
                }
                return p.arith(m, x, wide);
            },
            .neg => {
                const d = try in.reg();
                try in.comma();
                return p.inst(.{ .op = .rsb, .cc = cc, .s = n.s, .d = d, .a = try in.reg(), .imm = 0 });
            },
            .cmp, .cmn, .tst, .teq => {
                const m: M = .{ .op = std.meta.stringToEnum(as.Op, @tagName(n.m)).?, .cc = cc, .a = try in.reg() };
                try in.comma();
                var x = try in.second();
                if (x == .reg and in.tryComma()) {
                    // Not in one step: the register would be gone before it is read.
                    const by = try in.shiftBy(x.reg, in.shift() orelse return no("operand of", name));
                    x = .{ .shifted = by };
                }
                return p.arith(m, x, wide);
            },
            .movw, .movt => {
                if (!p.o.v7) return no("instruction of a later processor", name);
                const d = try in.reg();
                try in.comma();
                in.hash();
                const lower = in.tryText(":lower16:");
                const upper = !lower and in.tryText(":upper16:");
                const v = try in.value();
                const m: M = .{ .op = if (n.m == .movw) .movw else .movt, .cc = cc, .d = d };
                if (v.number()) |x0| {
                    const y = if (lower) x0 & 0xffff else if (upper) (x0 >> 16) & 0xffff else x0;
                    if (y < 0 or y > 0xffff) return no("the constant of", name);
                    var k = m;
                    k.imm = y;
                    return p.inst(k);
                }
                if (v.sym == null or v.less != null or lower != (n.m == .movw) or upper != (n.m == .movt)) return no("the symbol of", name);
                return p.symbolic(m, if (lower) .movw else .movt, v);
            },
            .lsl, .lsr, .asr, .ror => {
                const sh = std.meta.stringToEnum(as.Shift, @tagName(n.m)).?;
                const d = try in.reg();
                try in.comma();
                var a = d;
                var x = try in.second();
                if (x == .reg and in.tryComma()) {
                    a = x.reg;
                    x = try in.second();
                }
                if (x == .reg) return p.inst(.{ .op = .shift, .cc = cc, .s = n.s, .sh = sh, .d = d, .a = a, .b = x.reg });
                if (x != .imm or x.imm < 0 or x.imm > 32) return no("the distance of", name);
                return p.inst(.{ .op = .mov, .cc = cc, .s = n.s, .d = d, .b = a, .sh = if (x.imm == 0) .lsl else sh, .shift = @intCast(x.imm) });
            },
            .mul => {
                const d = try in.reg();
                try in.comma();
                const a = try in.reg();
                const b = if (in.tryComma()) try in.reg() else d;
                // Thumb has the flags only in a short form, whose result is an operand.
                if (t and n.s) {
                    const other = if (d == b) a else if (d == a) b else return no("operands of", name);
                    if (d > 7 or other > 7) return no("operands of", name);
                    try p.only(cc);
                    return p.half(0x4340 | (@as(u32, other) << 3) | d);
                }
                return p.inst(.{ .op = .mul, .cc = cc, .s = n.s, .d = d, .a = a, .b = b });
            },
            .mla, .mls, .umull, .smull => {
                var r: [4]u8 = undefined;
                for (&r, 0..) |*x, i| {
                    if (i != 0) try in.comma();
                    x.* = try in.reg();
                }
                if (n.m == .mla or n.m == .mls) return p.inst(.{ .op = if (n.m == .mla) .mla else .mls, .cc = cc, .s = n.s, .d = r[0], .a = r[1], .b = r[2], .c = r[3] });
                if (n.s) return no("the flags of", name);
                return p.inst(.{ .op = if (n.m == .umull) .umull else .smull, .cc = cc, .d = r[0], .c = r[1], .a = r[2], .b = r[3] });
            },
            .udiv, .sdiv => {
                const d = try in.reg();
                try in.comma();
                const a = try in.reg();
                const m: M = .{ .op = if (n.m == .udiv) .udiv else .sdiv, .cc = cc, .d = d, .a = a };
                var k = m;
                if (in.tryComma()) k.b = try in.reg() else {
                    k.a = d;
                    k.b = a;
                }
                return p.inst(k);
            },
            .clz, .rbit, .rev, .sxtb, .sxth, .uxtb, .uxth => {
                const d = try in.reg();
                try in.comma();
                return p.inst(.{ .op = std.meta.stringToEnum(as.Op, @tagName(n.m)).?, .cc = cc, .d = d, .a = try in.reg() });
            },
            .ldr, .ldrb, .ldrh, .ldrsb, .ldrsh, .str, .strb, .strh => return p.memory(n, in),
            .ldrex, .ldrexb, .ldrexh, .strex, .strexb, .strexh => {
                const name_ = @tagName(n.m);
                const load = name_[0] == 'l';
                var m: M = .{ .op = if (load) .ldrex else .strex, .cc = cc, .ty = switch (name_[name_.len - 1]) {
                    'b' => .i8,
                    'h' => .i16,
                    else => .i32,
                } };
                if (!load) {
                    m.b = try in.reg();
                    try in.comma();
                }
                m.d = try in.reg();
                try in.comma();
                m.a = try in.baseOnly();
                return p.inst(m);
            },
            .ldrexd, .strexd => {
                const load = n.m == .ldrexd;
                var status: u32 = 0;
                if (!load) {
                    status = try in.reg();
                    try in.comma();
                }
                const x: u32 = try in.reg();
                try in.comma();
                const y: u32 = try in.reg();
                try in.comma();
                const a: u32 = @as(u32, try in.baseOnly()) << 16;
                if (t) return p.wordIf(cc, if (load) 0xe8d0007f | a | (x << 12) | (y << 8) else 0xe8c00070 | a | (x << 12) | (y << 8) | status);
                if (x & 1 != 0 or y != x + 1) return no("registers of", name);
                return p.wordIf(cc, if (load) 0x01b00f9f | a | (x << 12) else 0x01a00f90 | a | (status << 12) | x);
            },
            .push, .pop => {
                const list = try in.list();
                if (list == 0 or list & (1 << 13) != 0) return no("registers of", name);
                return p.inst(.{ .op = if (n.m == .push) .push else .pop, .cc = cc, .imm = list });
            },
            .ldm, .ldmia, .ldmfd, .ldmdb, .ldmib, .ldmda, .stm, .stmia, .stmea, .stmdb, .stmfd, .stmib, .stmda => {
                const a: u32 = try in.reg();
                const back = in.tryText("!");
                try in.comma();
                const list: u32 = try in.list();
                const load = @tagName(n.m)[0] == 'l';
                // First the address goes up or down, and is that before each register?
                const before, const up = switch (n.m) {
                    .ldm, .ldmia, .ldmfd, .stm, .stmia, .stmea => .{ false, true },
                    .ldmdb, .stmdb, .stmfd => .{ true, false },
                    .ldmib, .stmib => .{ true, true },
                    else => .{ false, false },
                };
                if (list == 0) return no("registers of", name);
                if (a == sp and back and (if (load) !before and up else before and !up))
                    return p.inst(.{ .op = if (load) .pop else .push, .cc = cc, .imm = list });
                if (t and (before == up or @popCount(list) == 1 or list & (1 << 13) != 0)) return no("in Thumb", name);
                const bits: u32 = (if (before) @as(u32, 1 << 24) else 0) | (if (up) @as(u32, 1 << 23) else 0) |
                    (if (back) @as(u32, 1 << 21) else 0) | (if (load) @as(u32, 1 << 20) else 0);
                return p.wordIf(cc, (if (t) @as(u32, 0xe8000000) else 0x08000000) | bits | (a << 16) | list);
            },
            .b, .bl => {
                const v = try in.value();
                const m: M = .{ .op = .b, .cc = cc };
                if (v.less != null or v.number() != null) return no("the goal of", name);
                if (v.here) |place| {
                    if (t and n.m == .bl and cc != .al) return no("a condition of", name);
                    const short = t and n.m == .b and !wide;
                    return p.items.append(p.gpa, .{ .n = if (short) 2 else 4, .short = short, .to = .{ .how = if (n.m == .b) .b else .bl, .m = m, .place = place, .off = v.off } });
                }
                if (t and cc != .al) return no("a condition of", name);
                // The linker counts from the instruction itself, as its placeholders say.
                const x: u32 = if (t) (if (n.m == .bl) 0xf7fffffe else 0xf7ffbffe) else (@as(u32, @backingInt(cc)) << 28) | @as(u32, if (n.m == .bl) 0x0bfffffe else 0x0afffffe);
                var i = p.wordItem(x);
                i.fix = .{ .kind = if (n.m == .bl) .call else .jump, .value = v };
                return p.items.append(p.gpa, i);
            },
            .blx, .bx => return p.inst(.{ .op = if (n.m == .bx) .bx else .blx, .cc = cc, .a = try in.reg() }),
            .adr => {
                const d = try in.reg();
                try in.comma();
                const v = try in.value();
                const place = v.here orelse return no("the goal of", name);
                if (t and !p.o.aligned) return no("an address inside a Thumb function", name);
                try p.always(cc, name);
                return p.items.append(p.gpa, .{ .n = 4, .to = .{ .how = .adr, .m = .{ .op = if (t) .addw else .add, .d = d, .a = pc }, .place = place, .off = v.off } });
            },
            .svc, .swi => {
                const x = try in.constant();
                if (x < 0 or x > (if (t) @as(i64, 0xff) else 0xff_ffff)) return no("the number of", name);
                if (!t) return p.wordIf(cc, 0x0f000000 | @as(u32, @intCast(x)));
                try p.only(cc);
                return p.half(0xdf00 | @as(u32, @intCast(x)));
            },
            .nop, .yield, .wfe, .wfi, .sev => {
                const k: u32 = @backingInt(n.m) - @backingInt(Mn.nop);
                if (!t) return p.wordIf(cc, 0x0320f000 | k);
                try p.only(cc);
                return p.half(0xbf00 | (k << 4));
            },
            .mrs => {
                const d: u32 = try in.reg();
                try in.comma();
                const r = try in.word();
                if (p.o.mclass) return p.wordIf(cc, 0xf3ef8000 | (d << 8) | (special(r) orelse return no("special register", r)));
                const saved: u32 = @intFromBool(std.ascii.eqlIgnoreCase(r, "spsr"));
                if (saved == 0 and !std.ascii.eqlIgnoreCase(r, "cpsr") and !std.ascii.eqlIgnoreCase(r, "apsr")) return no("special register", r);
                return p.special_(cc, if (t) 0xf3ef8000 | (saved << 20) | (d << 8) else 0x010f0000 | (saved << 22) | (d << 12));
            },
            .msr => {
                const r = try in.word();
                try in.comma();
                const a: u32 = try in.reg();
                if (p.o.mclass) return p.special_(cc, 0xf3808800 | (a << 16) | (special(r) orelse return no("special register", r)));
                const w = try written(r);
                return p.special_(cc, if (t) 0xf3808000 | (w.saved << 20) | (a << 16) | (w.fields << 8) else 0x0120f000 | (w.saved << 22) | (w.fields << 16) | a);
            },
            .mrc, .mcr => {
                const c = try in.numbered_('p');
                try in.comma();
                const op1 = try in.small(7);
                try in.comma();
                const d: u32 = if (n.m == .mrc and in.tryText("APSR_nzcv")) 15 else try in.reg();
                try in.comma();
                const crn = try in.numbered_('c');
                try in.comma();
                const crm = try in.numbered_('c');
                const op2 = if (in.tryComma()) try in.small(7) else 0;
                return p.wordIf(cc, 0x0e000010 | (if (n.m == .mrc) @as(u32, 1 << 20) else 0) | (op1 << 21) | (crn << 16) | (d << 12) | (c << 8) | (op2 << 5) | crm);
            },
            .mrrc, .mcrr => {
                const c = try in.numbered_('p');
                try in.comma();
                const op1 = try in.small(15);
                try in.comma();
                const x: u32 = try in.reg();
                try in.comma();
                const y: u32 = try in.reg();
                try in.comma();
                const crm = try in.numbered_('c');
                return p.wordIf(cc, (if (n.m == .mrrc) @as(u32, 0x0c500000) else 0x0c400000) | (y << 16) | (x << 12) | (c << 8) | (op1 << 4) | crm);
            },
            .vmrs => {
                const d: u32 = if (in.tryText("APSR_nzcv") or in.tryText("apsr_nzcv")) 15 else try in.reg();
                try in.comma();
                if (!in.tryText("fpscr") and !in.tryText("FPSCR")) return no("special register", in.s);
                return p.wordIf(cc, 0x0ef10a10 | (d << 12));
            },
            .vmsr => {
                if (!in.tryText("fpscr") and !in.tryText("FPSCR")) return no("special register", in.s);
                try in.comma();
                return p.wordIf(cc, 0x0ee10a10 | (@as(u32, try in.reg()) << 12));
            },
            .vmov => {
                // Between a general register and a small float register, and pairs of the first.
                const x = try in.any();
                try in.comma();
                const y = try in.any();
                if (x == .float and y == .reg) {
                    if (!x.float.double) return p.wordIf(cc, 0x0e000a10 | place7(x.float.n) | (@as(u32, y.reg) << 12));
                    try in.comma();
                    const hi: u32 = try in.reg();
                    return p.wordIf(cc, 0x0c400b10 | (hi << 16) | (@as(u32, y.reg) << 12) | place5(x.float.n));
                }
                if (x == .reg and y == .float and !y.float.double) return p.wordIf(cc, 0x0e100a10 | place7(y.float.n) | (@as(u32, x.reg) << 12));
                if (x == .reg and y == .reg) {
                    try in.comma();
                    const f = try in.any();
                    if (f != .float or !f.float.double) return no("operands of", name);
                    return p.wordIf(cc, 0x0c500b10 | (@as(u32, y.reg) << 16) | (@as(u32, x.reg) << 12) | place5(f.float.n));
                }
                if (x != .float or y != .float or x.float.double != y.float.double) return no("operands of", name);
                const double = x.float.double;
                return p.wordIf(cc, 0x0eb00a40 | size8(double) | place22(x.float) | if (double) place5(y.float.n) else (@as(u32, y.float.n) >> 1) | ((@as(u32, y.float.n) & 1) << 5));
            },
            .vldmia, .vldmdb, .vstmia, .vstmdb, .vpush, .vpop => {
                const stack = n.m == .vpush or n.m == .vpop;
                const load = n.m == .vldmia or n.m == .vldmdb or n.m == .vpop;
                const down = n.m == .vldmdb or n.m == .vstmdb or n.m == .vpush;
                const a: u32 = if (stack) sp else try in.reg();
                const back = stack or in.tryText("!");
                if (!stack) try in.comma();
                if (down and !back) return no("an address that stays in", name);
                const f = try in.floats();
                return p.wordIf(cc, 0x0c000a00 | (if (down) @as(u32, 1 << 24) else 1 << 23) | (if (back) @as(u32, 1 << 21) else 0) |
                    (if (load) @as(u32, 1 << 20) else 0) | size8(f.first.double) | (a << 16) | place22(f.first) | if (f.first.double) 2 * f.n else f.n);
            },
            .vldr, .vstr => {
                const x = try in.any();
                if (x != .float) return no("operands of", name);
                try in.comma();
                const a = try in.address();
                if (a.index != null or a.mode != .offset or a.off < -1020 or a.off > 1020 or a.off & 3 != 0) return no("the address of", name);
                return p.wordIf(cc, 0x0d000a00 | (if (a.off >= 0) @as(u32, 1 << 23) else 0) | (if (n.m == .vldr) @as(u32, 1 << 20) else 0) | size8(x.float.double) |
                    (@as(u32, a.base) << 16) | place22(x.float) | @as(u32, @intCast(@abs(a.off) >> 2)));
            },
        }
    }
    /// MRS and MSR: their Thumb form has all four upper bits.
    fn special_(p: *Text, cc: Cond, x: u32) Error!void {
        if (!p.o.thumb) return p.wordIf(cc, x);
        try p.only(cc);
        try p.word(x);
    }

    /// Instructions without a condition in their name.
    fn plain(p: *Text, name: []const u8, in: *Input) Error!bool {
        const eql = std.mem.eql;
        const t = p.o.thumb;
        // The instructions of the block say their condition themselves.
        if (name.len >= 2 and name.len <= 5 and name[0] == 'i' and std.mem.indexOfNone(u8, name[1..], "te") == null) {
            _ = try in.word();
            return true;
        }
        const barriers = [_][]const u8{ "dsb", "dmb", "isb" };
        for (barriers, 4..) |x, k| if (eql(u8, name, x)) {
            const how: u32 = if (in.s.len == 0) 15 else barrier(try in.word()) orelse return no("kind of", name);
            try p.word((if (t) @as(u32, 0xf3bf8f00) else 0xf57ff000) | (@as(u32, @intCast(k)) << 4) | how);
            return true;
        };
        if (eql(u8, name, "clrex")) {
            try p.word(if (t) 0xf3bf8f2f else 0xf57ff01f);
            return true;
        }
        if (eql(u8, name, "bkpt") or eql(u8, name, "udf")) {
            const x: u32 = if (in.s.len == 0) 0 else std.math.cast(u8, try in.constant()) orelse return no("the number of", name);
            const stop = name[0] == 'b';
            if (t) try p.half((if (stop) @as(u32, 0xbe00) else 0xde00) | x) else try p.word((if (stop) @as(u32, 0xe1200070) else 0xe7f000f0) | ((x >> 4) << 8) | (x & 15));
            return true;
        }
        if (eql(u8, name, "cpsie") or eql(u8, name, "cpsid")) {
            var which: u32 = 0;
            for (try in.word()) |c| which |= switch (c) {
                'a' => 4,
                'i' => 2,
                'f' => 1,
                else => return no("flags of", name),
            };
            const off = name[4] == 'd';
            if (t) try p.half((if (off) @as(u32, 0xb670) else 0xb660) | which) else try p.word((if (off) @as(u32, 0xf10c0000) else 0xf1080000) | (which << 6));
            return true;
        }
        if (t and (eql(u8, name, "cbz") or eql(u8, name, "cbnz"))) {
            const a = try in.reg();
            try in.comma();
            const v = try in.value();
            const place = v.here orelse return no("the goal of", name);
            if (a > 7) return no("register of", name);
            try p.items.append(p.gpa, .{ .n = 2, .to = .{ .how = .cbz, .m = .{ .op = .b, .a = a, .cc = if (name.len == 3) .eq else .ne }, .place = place, .off = v.off } });
            return true;
        }
        return false;
    }

    /// The instruction, or the one that does the same with the other constant.
    fn arith(p: *Text, m0: M, x: Second, wide: bool) Error!void {
        _ = wide;
        const t = p.o.thumb;
        var m = m0;
        switch (x) {
            .reg => |b| m.b = b,
            .shifted => |s| {
                m.b = s.b;
                m.sh = s.sh;
                m.shift = s.by;
            },
            .imm => |k| {
                m.imm = k;
                if (m.op != .movw and !as.fits(k, t)) {
                    const other: ?as.Op, const y: i64 = switch (m.op) {
                        .add => .{ .sub, -k },
                        .sub => .{ .add, -k },
                        .cmp => .{ .cmn, -k },
                        .cmn => .{ .cmp, -k },
                        .@"and" => .{ .bic, ~k },
                        .bic => .{ .@"and", ~k },
                        .mov => .{ .mvn, ~k },
                        .mvn => .{ .mov, ~k },
                        .adc => .{ .sbc, ~k },
                        .sbc => .{ .adc, ~k },
                        else => .{ null, 0 },
                    };
                    if (other != null and as.fits(y, t)) {
                        m.op = other.?;
                        m.imm = y;
                    } else if (t and !m.s and (m.op == .add or m.op == .sub) and k > -4096 and k < 4096) {
                        m.imm = if (m.op == .add) k else -k;
                        m.op = .addw;
                    } else return no("the constant of", @tagName(m.op));
                }
            },
        }
        try p.inst(m);
    }

    fn memory(p: *Text, n: Name, in: *Input) Error!void {
        const t = p.o.thumb;
        const name = @tagName(n.m);
        const load = name[0] == 'l';
        const signed = name.len == 5;
        const ty: opt.ir.Ty = switch (name[name.len - 1]) {
            'b' => .i8,
            'h' => .i16,
            else => .i32,
        };
        const d = try in.reg();
        try in.comma();
        const op: as.Op = if (!load) .str else if (signed) .ldrs else .ldr;
        if (in.tryText("=")) {
            // Two instructions instead of a constant behind the code.
            const v = try in.value();
            if (n.m != .ldr) return no("a constant in", name);
            if (v.number()) |x0| {
                const x: i64 = @as(u32, @truncate(@as(u64, @bitCast(x0))));
                if (as.fits(x, t)) return p.inst(.{ .op = .mov, .cc = n.cc, .d = d, .imm = x });
                if (as.fits(~x, t)) return p.inst(.{ .op = .mvn, .cc = n.cc, .d = d, .imm = ~x });
                if (!p.o.v7) return no("a constant in", name);
                try p.inst(.{ .op = .movw, .cc = n.cc, .d = d, .imm = x & 0xffff });
                if (x >> 16 != 0) try p.inst(.{ .op = .movt, .cc = n.cc, .d = d, .imm = x >> 16 });
                return;
            }
            if (!p.o.v7 or v.sym == null or v.less != null) return no("a symbol in", name);
            try p.symbolic(.{ .op = .movw, .cc = n.cc, .d = d }, .movw, v);
            return p.symbolic(.{ .op = .movt, .cc = n.cc, .d = d }, .movt, v);
        }
        if (in.s.len != 0 and in.s[0] != '[' and !in.atMemory()) {
            const v = try in.value();
            const place = v.here orelse return no("the address of", name);
            if (v.less != null or !load) return no("the address of", name);
            if (t and !p.o.aligned) return no("an address inside a Thumb function", name);
            if (t) try p.always(n.cc, name);
            return p.items.append(p.gpa, .{ .n = 4, .to = .{ .how = .ldr, .m = .{ .op = op, .ty = ty, .cc = n.cc, .d = d, .a = pc }, .place = place, .off = v.off } });
        }
        const a = try in.address();
        if (a.index) |b| {
            if (a.mode != .offset) return no("the address of", name);
            return p.inst(.{ .op = op, .ty = ty, .cc = n.cc, .d = d, .a = a.base, .b = b, .shift = a.scale });
        }
        if (a.mode == .offset) return p.inst(.{ .op = op, .ty = ty, .cc = n.cc, .d = d, .a = a.base, .imm = a.off });
        // The address changes too.
        const pre: u32 = @intFromBool(a.mode == .before);
        const up: u32 = @intFromBool(a.off >= 0);
        const x: u32 = @intCast(@min(@abs(a.off), 1 << 20));
        const l: u32 = @intFromBool(load);
        const at = (@as(u32, a.base) << 16) | (@as(u32, d) << 12);
        if (t) {
            if (x > 255) return no("the address of", name);
            const size: u32 = @as(u32, if (ty == .i8) 0 else if (ty == .i16) 1 else 2) << 21;
            const s: u32 = if (signed) 1 << 24 else 0;
            try p.only(n.cc);
            return p.word(0xf8000800 | size | s | (l << 20) | at | (pre << 10) | (up << 9) | (1 << 8) | x);
        }
        const bits = (pre << 24) | (up << 23) | (pre << 21) | (l << 20) | at;
        if (ty == .i16 or signed) {
            if (x > 255) return no("the address of", name);
            const what: u32 = if (!signed) 0xb0 else if (ty == .i8) 0xd0 else 0xf0;
            return p.wordIf(n.cc, 0x00400000 | bits | what | ((x >> 4) << 8) | (x & 15));
        }
        if (x > 4095) return no("the address of", name);
        return p.wordIf(n.cc, 0x04000000 | bits | (if (ty == .i8) @as(u32, 1 << 22) else 0) | x);
    }
    fn symbolic(p: *Text, m: M, kind: Kind, v: Value) Error!void {
        if (p.o.thumb) try p.only(m.cc);
        var k = m;
        if (p.o.thumb) k.cc = .al;
        const c = as.encode(k, 0, .{ .thumb = p.o.thumb }) catch return no("operands of", @tagName(m.op));
        var i: Item = .{ .n = c.n, .fix = .{ .kind = kind, .value = v } };
        @memcpy(i.b[0..c.n], c.b[0..c.n]);
        try p.items.append(p.gpa, i);
    }

    // Where everything is.

    fn find(p: *const Text, x: Place) Error!u32 {
        const all = p.labels.items;
        const item = switch (x) {
            .named => |i| all[i].item,
            .after => |a| for (all[a.seen..]) |l| {
                if (isNumber(l.name, a.number)) break l.item;
            } else return no("no label after a jump to", "f"),
            .before => |a| blk: {
                var k: usize = a.seen;
                while (k > p.named) {
                    k -= 1;
                    if (isNumber(all[k].name, a.number)) break :blk all[k].item;
                }
                return no("no label before a jump to", "b");
            },
        };
        return if (item == p.items.items.len) p.end else p.items.items[item].at;
    }
    fn layout(p: *Text) void {
        var at: u32 = 0;
        for (p.items.items) |*x| {
            x.at = at;
            if (x.fill != 0) x.n = @intCast(std.mem.alignForward(u32, at, x.fill) - at);
            at += x.n;
        }
        p.end = at;
    }
    fn distance(p: *const Text, x: *const Item, to: @FieldType(Item, "to")) Error!i64 {
        return @as(i64, try p.find(to.?.place)) + to.?.off - x.at;
    }
    fn finish(p: *Text) Error!Code {
        const gpa = p.gpa;
        const t = p.o.thumb;
        // Jumps only get longer, so this ends.
        while (true) {
            p.layout();
            var again = false;
            for (p.items.items) |*x| if (x.short) {
                const far = try p.distance(x, x.to) - 4;
                const most: i64 = if (x.to.?.m.cc == .al) 2048 else 256;
                if (far >= -most and far < most) continue;
                x.short = false;
                x.n = 4;
                again = true;
            };
            if (!again) break;
        }
        var fixes: std.ArrayList(Fix) = .empty;
        defer fixes.deinit(gpa);
        const bytes = try gpa.alloc(u8, p.end);
        errdefer gpa.free(bytes);
        for (p.items.items) |*x| {
            const out = bytes[x.at..][0..x.n];
            if (x.fill != 0) {
                @memset(out, 0);
                // Steps over it do no harm.
                const nop: []const u8 = if (t) &.{ 0x00, 0xbf } else &.{ 0x00, 0xf0, 0x20, 0xe3 };
                if (out.len % nop.len == 0) for (0..out.len / nop.len) |k| @memcpy(out[k * nop.len ..][0..nop.len], nop);
                continue;
            }
            if (x.to) |to| try p.near(x, to.how, to.m, try p.distance(x, x.to));
            if (x.diff) |d| {
                const y = @as(i64, try p.find(d.a)) - try p.find(d.b) + d.off;
                std.mem.writeInt(u32, x.b[0..4], @truncate(@as(u64, @bitCast(y))), .little);
            }
            if (x.fix) |f| {
                var off = f.value.off;
                if (f.value.less) |l| off += @as(i64, x.at) - try p.find(l);
                try fixes.append(gpa, .{ .at = x.at, .kind = f.kind, .target = f.value.sym.?, .off = off });
            }
            @memcpy(out, x.b[0..x.n]);
        }
        return .{ .bytes = bytes, .fixes = try fixes.toOwnedSlice(gpa) };
    }
    /// An instruction whose goal is `to` bytes from it.
    fn near(p: *Text, x: *Item, how: anytype, m0: M, to: i64) Error!void {
        const t = p.o.thumb;
        var m = m0;
        var w: u32 = 0;
        switch (how) {
            .b, .bl => {
                if (x.n == 2) {
                    const y: u32 = @truncate(@as(u64, @bitCast((to - 4) >> 1)));
                    if (to & 1 != 0) return no("the goal of", "b");
                    const h = if (m.cc == .al) 0xe000 | (y & 0x7ff) else 0xd000 | (@as(u32, @backingInt(m.cc)) << 8) | (y & 0xff);
                    std.mem.writeInt(u16, x.b[0..2], @intCast(h), .little);
                    return;
                }
                const c = as.encode(m, to, .{ .thumb = t }) catch return no("the goal of", "b");
                @memcpy(x.b[0..4], c.b[0..4]);
                // The same with the bit that keeps where it came from.
                if (how == .bl) x.b[3] |= if (t) 0x40 else 0x01;
                return;
            },
            .cbz => {
                const far = to - 4;
                if (far < 0 or far > 126 or far & 1 != 0) return no("the goal of", "cbz");
                const y: u32 = @intCast(far >> 1);
                const h = 0xb100 | (if (m.cc == .ne) @as(u32, 1 << 11) else 0) | ((y >> 5) << 9) | ((y & 31) << 3) | m.a;
                std.mem.writeInt(u16, x.b[0..2], @intCast(h), .little);
                return;
            },
            .ldr, .adr => {
                // The program counter is ahead: two instructions, in Thumb at a multiple of 4.
                const base: i64 = if (t) ((@as(i64, x.at) + 4) & ~@as(i64, 3)) - x.at else 8;
                m.imm = to - base;
                if (t and how == .ldr and m.imm < 0) {
                    if (m.imm <= -4096 or m.ty != .i32) return no("the address of", "ldr");
                    w = 0xf85f0000 | (@as(u32, m.d) << 12) | @as(u32, @intCast(-m.imm));
                    @memcpy(x.b[0..4], p.wordItem(w).b[0..4]);
                    return;
                }
                if (!t and how == .adr and !as.fits(m.imm, false)) {
                    m.op = .sub;
                    m.imm = -m.imm;
                }
                const c = as.encode(m, 0, .{ .thumb = t }) catch return no("the address of", "a label");
                if (c.n != 4) return no("the address of", "a label");
                @memcpy(x.b[0..4], c.b[0..4]);
            },
        }
    }
};

fn isName(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '$';
}
fn isNumber(name: []const u8, n: u32) bool {
    return std.ascii.isDigit(name[0]) and (std.fmt.parseInt(u32, name, 10) catch return false) == n;
}
fn size8(double: bool) u32 {
    return if (double) 1 << 8 else 0;
}
/// The number of a float register, in each of the places an instruction has for it.
fn place22(f: Float) u32 {
    const n: u32 = f.n;
    return if (f.double) ((n & 15) << 12) | ((n >> 4) << 22) else ((n >> 1) << 12) | ((n & 1) << 22);
}
fn place7(n: u32) u32 {
    return ((n >> 1) << 16) | ((n & 1) << 7);
}
fn place5(n: u32) u32 {
    return (n & 15) | ((n >> 4) << 5);
}
fn barrier(x: []const u8) ?u32 {
    for ([_]struct { []const u8, u32 }{
        .{ "sy", 15 },   .{ "st", 14 },  .{ "ld", 13 },    .{ "ish", 11 },  .{ "ishst", 10 }, .{ "ishld", 9 },
        .{ "nsh", 7 },   .{ "nshst", 6 }, .{ "nshld", 5 },  .{ "osh", 3 },   .{ "oshst", 2 },  .{ "oshld", 1 },
    }) |b| if (std.ascii.eqlIgnoreCase(x, b[0])) return b[1];
    return null;
}
/// The special registers of microcontrollers.
fn special(x: []const u8) ?u32 {
    for ([_]struct { []const u8, u32 }{
        .{ "apsr", 0 },     .{ "apsr_nzcvq", 0 }, .{ "iapsr", 1 },    .{ "eapsr", 2 },        .{ "xpsr", 3 },       .{ "ipsr", 5 },
        .{ "epsr", 6 },     .{ "iepsr", 7 },      .{ "msp", 8 },      .{ "psp", 9 },          .{ "msplim", 10 },    .{ "psplim", 11 },
        .{ "primask", 16 }, .{ "basepri", 17 },   .{ "basepri_max", 18 }, .{ "faultmask", 19 }, .{ "control", 20 },
        .{ "msp_ns", 0x88 }, .{ "psp_ns", 0x89 }, .{ "primask_ns", 0x90 }, .{ "control_ns", 0x94 },
    }) |r| if (std.ascii.eqlIgnoreCase(x, r[0])) return r[1];
    return null;
}
/// The fields of a status register that are written.
fn written(x: []const u8) Error!struct { saved: u32, fields: u32 } {
    var low: [16]u8 = undefined;
    if (x.len > low.len) return no("special register", x);
    const s = low[0..x.len];
    std.ascii.lowerString(s, x);
    if (std.mem.eql(u8, s, "apsr_nzcvq")) return .{ .saved = 0, .fields = 8 };
    const saved = std.mem.startsWith(u8, s, "spsr");
    if (!saved and !std.mem.startsWith(u8, s, "cpsr")) return no("special register", x);
    if (s.len == 4) return .{ .saved = @intFromBool(saved), .fields = 9 };
    if (s[4] != '_') return no("special register", x);
    var fields: u32 = 0;
    for (s[5..]) |c| fields |= switch (c) {
        'c' => 1,
        'x' => 2,
        's' => 4,
        'f' => 8,
        else => return no("special register", x),
    };
    if (fields == 0) return no("special register", x);
    return .{ .saved = @intFromBool(saved), .fields = fields };
}

const Shifted = struct { b: u8, sh: as.Shift, by: u8 };
const Second = union(enum) { reg: u8, imm: i64, shifted: Shifted };
const Any = union(enum) { reg: u8, float: Float };
const Address = struct { base: u8, off: i64 = 0, index: ?u8 = null, scale: u8 = 0, mode: enum { offset, before, after } = .offset };

/// The operands of one instruction, from left to right.
const Input = struct {
    p: *Text,
    s: []const u8,

    fn skip(in: *Input, n: usize) void {
        in.s = std.mem.trimStart(u8, in.s[n..], " \t");
    }
    fn tryText(in: *Input, x: []const u8) bool {
        if (!std.mem.startsWith(u8, in.s, x)) return false;
        in.skip(x.len);
        return true;
    }
    fn tryComma(in: *Input) bool {
        return in.tryText(",");
    }
    fn comma(in: *Input) Error!void {
        if (!in.tryComma()) return no("a comma expected at", in.s);
    }
    fn hash(in: *Input) void {
        _ = in.tryText("#");
    }
    /// A name, which stays as long as `take` is not called.
    fn peek(in: *const Input) []const u8 {
        var n: usize = 0;
        while (n < in.s.len and isName(in.s[n])) n += 1;
        return in.s[0..n];
    }
    fn word(in: *Input) Error![]const u8 {
        const x = in.peek();
        if (x.len == 0) return no("a name expected at", in.s);
        in.skip(x.len);
        return x;
    }
    /// `%[name]`, with or without a letter that says how to print it.
    fn operand(in: *Input) Error!?*const Operand {
        if (!std.mem.startsWith(u8, in.s, "%[")) return null;
        const end = std.mem.indexOfScalar(u8, in.s, ']') orelse return no("operand", in.s);
        var name = in.s[2..end];
        if (std.mem.indexOfScalar(u8, name, ':')) |c| {
            if (!std.mem.eql(u8, name[c..], ":c")) return no("the form of operand", name);
            name = name[0..c];
        }
        for (in.p.operands) |*x| if (std.mem.eql(u8, x.name, name)) {
            in.skip(end + 1);
            return x;
        };
        return no("operand", name);
    }
    fn any(in: *Input) Error!Any {
        const before = in.s;
        if (try in.operand()) |x| switch (x.is) {
            .reg => |g| return if (g < vec) .{ .reg = g } else .{ .float = .{ .n = 2 * (g - vec), .double = false } },
            .double => |g| return .{ .float = .{ .n = g - vec, .double = true } },
            else => return no("a register expected at", before),
        };
        const name = in.peek();
        const r: Any = if (general(name)) |g| .{ .reg = g } else if (float(name)) |f| .{ .float = f } else return no("a register expected at", before);
        in.skip(name.len);
        return r;
    }
    fn reg(in: *Input) Error!u8 {
        const before = in.s;
        const x = try in.any();
        return if (x == .reg) x.reg else no("a general register expected at", before);
    }
    /// A register or a number.
    fn second(in: *Input) Error!Second {
        if (std.mem.startsWith(u8, in.s, "%[")) {
            const before = in.s;
            const x = (try in.operand()).?;
            if (x.is != .imm) {
                in.s = before;
                return .{ .reg = try in.reg() };
            }
            in.s = before;
            return .{ .imm = try in.constant() };
        }
        if (general(in.peek()) != null) return .{ .reg = try in.reg() };
        return .{ .imm = try in.constant() };
    }
    fn shift(in: *Input) ?as.Shift {
        const name = in.peek();
        for (std.enums.values(as.Shift)) |x| if (std.ascii.eqlIgnoreCase(name, @tagName(x))) {
            in.skip(name.len);
            return x;
        };
        return null;
    }
    fn shiftBy(in: *Input, b: u8, sh: as.Shift) Error!Shifted {
        const x = try in.constant();
        if (x < 0 or x > 32) return no("the distance of", @tagName(sh));
        return .{ .b = b, .sh = if (x == 0) .lsl else sh, .by = @intCast(x) };
    }
    fn constant(in: *Input) Error!i64 {
        const before = in.s;
        const v = try in.value();
        return v.number() orelse no("a number expected at", before);
    }
    fn small(in: *Input, most: u32) Error!u32 {
        const before = in.s;
        const x = try in.constant();
        return if (x >= 0 and x <= most) @intCast(x) else no("the number", before);
    }
    /// p15, c13
    fn numbered_(in: *Input, letter: u8) Error!u32 {
        const x = try in.word();
        const n = numbered(x, if (letter == 'c' and x.len > 2 and std.ascii.toLower(x[1]) == 'r') 2 else 1) orelse return no("name", x);
        if (std.ascii.toLower(x[0]) != letter or n > 15) return no("name", x);
        return n;
    }

    /// A sum of numbers, at most one symbol or label, less at most one label.
    fn value(in: *Input) Error!Value {
        var v: Value = .{};
        in.hash();
        var minus = in.tryText("-");
        while (true) {
            try in.term(&v, minus);
            if (in.tryText("+")) minus = false else if (in.tryText("-")) minus = true else return v;
        }
    }
    fn term(in: *Input, v: *Value, minus: bool) Error!void {
        const before = in.s;
        if (try in.operand()) |x| return switch (x.is) {
            .imm => |k| v.off +%= if (minus) -%k else k,
            .sym => |y| {
                if (minus or v.sym != null or v.here != null) return no("the sum", before);
                v.sym = .{ .sym = y.id };
                v.off +%= y.off;
            },
            else => no("a number expected at", before),
        };
        if (in.tryText("~")) {
            var x: Value = .{};
            try in.term(&x, false);
            const k = ~(x.number() orelse return no("the number", before));
            v.off +%= if (minus) -%k else k;
            return;
        }
        const name = in.peek();
        if (name.len == 0) return no("a value expected at", before);
        if (!std.ascii.isDigit(name[0])) {
            in.skip(name.len);
            if (in.p.local(name)) |x| return in.place(v, x, minus, before);
            if (minus or v.sym != null or v.here != null) return no("the sum", before);
            v.sym = .{ .name = name };
            return;
        }
        // 1f and 1b, but not 0b1.
        var digits: usize = 0;
        while (digits < name.len and std.ascii.isDigit(name[digits])) digits += 1;
        const seen: u32 = @intCast(in.p.labels.items.len);
        if (digits + 1 == name.len and (name[digits] == 'f' or name[digits] == 'b')) {
            const k = std.fmt.parseInt(u32, name[0..digits], 10) catch return no("label", name);
            in.skip(name.len);
            return in.place(v, if (name[digits] == 'f') .{ .after = .{ .number = k, .seen = seen } } else .{ .before = .{ .number = k, .seen = seen } }, minus, before);
        }
        const k = std.fmt.parseInt(i64, name, 0) catch return no("number", name);
        in.skip(name.len);
        v.off +%= if (minus) -%k else k;
    }
    fn place(in: *Input, v: *Value, x: Place, minus: bool, before: []const u8) Error!void {
        _ = in;
        if (minus) {
            if (v.less != null) return no("the sum", before);
            v.less = x;
        } else {
            if (v.sym != null or v.here != null) return no("the sum", before);
            v.here = x;
        }
    }

    /// [base]
    fn baseOnly(in: *Input) Error!u8 {
        const before = in.s;
        const a = try in.address();
        if (a.off != 0 or a.index != null or a.mode != .offset) return no("the address", before);
        return a.base;
    }
    /// Whether an operand in memory is next.
    fn atMemory(in: *const Input) bool {
        var x = in.*;
        const o = (x.operand() catch return false) orelse return false;
        return o.is == .mem;
    }
    fn address(in: *Input) Error!Address {
        const before = in.s;
        if (in.atMemory()) return .{ .base = (try in.operand()).?.is.mem };
        if (!in.tryText("[")) return no("an address expected at", before);
        var a: Address = .{ .base = try in.reg() };
        if (in.tryText("]")) {
            if (!in.tryComma()) return a;
            const x = try in.second();
            if (x != .imm) return no("the address", before);
            a.off = x.imm;
            a.mode = .after;
            return a;
        }
        try in.comma();
        switch (try in.second()) {
            .imm => |x| a.off = x,
            .reg => |g| {
                a.index = g;
                if (in.tryComma()) {
                    const sh = in.shift() orelse return no("the address", before);
                    const by = try in.shiftBy(g, sh);
                    if (by.sh != .lsl) return no("the address", before);
                    a.scale = by.by;
                }
            },
            .shifted => unreachable, // `second` alone makes none
        }
        if (!in.tryText("]")) return no("the address", before);
        if (in.tryText("!")) a.mode = .before;
        return a;
    }
    /// {r0, r4-r7, lr}
    fn list(in: *Input) Error!u16 {
        const before = in.s;
        if (!in.tryText("{")) return no("registers expected at", before);
        var r: u16 = 0;
        while (true) {
            const a = try in.reg();
            const b = if (in.tryText("-")) try in.reg() else a;
            if (b < a) return no("registers", before);
            for (a..@as(usize, b) + 1) |g| r |= @as(u16, 1) << @intCast(g);
            if (in.tryText("}")) return r;
            try in.comma();
        }
    }
    /// {s16-s31}, {d8, d9}: next to each other.
    fn floats(in: *Input) Error!struct { first: Float, n: u32 } {
        const before = in.s;
        if (!in.tryText("{")) return no("registers expected at", before);
        const a = try in.any();
        if (a != .float) return no("registers", before);
        var last = a.float.n;
        while (!in.tryText("}")) {
            const range = in.tryText("-");
            if (!range) try in.comma();
            const x = try in.any();
            if (x != .float or x.float.double != a.float.double or (if (range) x.float.n < last else x.float.n != last + 1)) return no("registers", before);
            last = x.float.n;
        }
        const n = last - a.float.n + 1;
        if (a.float.double and n > 16) return no("registers", before);
        return .{ .first = a.float, .n = n };
    }
};

fn check(text: []const u8, operands: []const Operand, thumb: bool, want: []const u32) !void {
    const gpa = std.testing.allocator;
    var c = assemble(gpa, text, operands, .{ .thumb = thumb, .v7 = true, .aligned = true, .mclass = thumb }) catch |e| {
        std.debug.print("{s}\n", .{why});
        return e;
    };
    defer c.deinit(gpa);
    // As the manuals print them: a word of A32, halves of Thumb.
    const size: usize = if (thumb) 2 else 4;
    try std.testing.expectEqual(want.len * size, c.bytes.len);
    for (want, 0..) |x, k| {
        const got: u32 = if (thumb) std.mem.readInt(u16, c.bytes[2 * k ..][0..2], .little) else std.mem.readInt(u32, c.bytes[4 * k ..][0..4], .little);
        try std.testing.expectEqual(x, got);
    }
}

test "A32 text" {
    try check(
        \\ stmfd sp!,{r4,r5,r6,r7}
        \\ mov r7,#120 // a comment
        \\ and r1,r1,#-16
        \\ ldr r2,[sp,#16]
        \\ svc 0
        \\ tst r0,r0
        \\ beq 1f
        \\ ldmfd sp!,{r4,r5,r6,r7}
        \\ bx lr
        \\1:
        \\ bl 3f
        \\3: mrc p15, 0, r0, c13, c0, 3
        \\ yield; dmb ish
        \\ ldr r3, [r4], #4
        \\ strb r3, [r4, #-1]!
        \\ ldrh r3, [r4, #2]!
    , &.{}, false, &.{
        0xe92d00f0, 0xe3a07078, 0xe3c1100f, 0xe59d2010, 0xef000000, 0xe1100000, 0x0a000001, 0xe8bd00f0, 0xe12fff1e,
        0xebffffff, 0xee1d0f70, 0xe320f001, 0xf57ff05b, 0xe4943004, 0xe5643001, 0xe1f430b2,
    });
    try check(
        \\ ldr %[ret], 1f
        \\ add %[ret], pc
        \\ b 2f
        \\1:
        \\ .word 0x000f0006
        \\2: mov %[ret], %[k]
    , &.{ .{ .name = "ret", .is = .{ .reg = 3 } }, .{ .name = "k", .is = .{ .imm = 119 } } }, false, &.{
        0xe59f3004, 0xe083300f, 0xea000000, 0x000f0006, 0xe3a03077,
    });
}

test "Thumb text" {
    try check(
        \\ push {r4, lr}
        \\ sub sp, #16
        \\ str r4, [sp]
        \\ ldr r2, [sp, #8]
        \\ add sp, #16
        \\ pop {r4, pc}
        \\ svc #0
        \\ wfi
        \\ cpsid i
        \\ mrs r0, primask
        \\ msr psp, r1
        \\ isb
        \\ bkpt 0xab
    , &.{}, true, &.{ 0xb510, 0xb084, 0x9400, 0x9a02, 0xb004, 0xbd10, 0xdf00, 0xbf30, 0xb672, 0xf3ef, 0x8010, 0xf381, 0x8809, 0xf3bf, 0x8f6f, 0xbeab });
    try check("ldr r1, %[x]; strb r1, %[x]", &.{.{ .name = "x", .is = .{ .mem = 2 } }}, true, &.{ 0x6811, 0x7011 });
    // The jump is short, so that the constant stands where the addition counts from.
    try check(
        \\ ldr r3, 1f
        \\ add r3, pc
        \\ b 2f
        \\1:
        \\ .word 1234
        \\2: it eq
        \\ moveq r0, r1
        \\ stmdb r0!, {r4-r11}
        \\ vstmdb r0!, {s16-s31}
        \\ cbz r0, 2f
        \\ nop
        \\2:
    , &.{}, true, &.{ 0xf8df, 0x3004, 0x447b, 0xe001, 0x04d2, 0x0000, 0xbf08, 0x4608, 0xe920, 0x0ff0, 0xed20, 0x8a10, 0xb100, 0xbf00 });
}

test "symbols in the text" {
    const gpa = std.testing.allocator;
    var c = try assemble(gpa,
        \\ b %[f]
        \\ ldr r0, =there + 4
        \\1: .word _DYNAMIC - 1b
    , &.{.{ .name = "f", .is = .{ .sym = .{ .id = 7, .off = 0 } } }}, .{ .thumb = false, .v7 = true, .aligned = false, .mclass = false });
    defer c.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 4), c.fixes.len);
    try std.testing.expectEqual(Kind.jump, c.fixes[0].kind);
    try std.testing.expectEqual(@as(u32, 7), c.fixes[0].target.sym);
    try std.testing.expectEqual(Kind.movt, c.fixes[2].kind);
    try std.testing.expectEqual(@as(i64, 4), c.fixes[2].off);
    try std.testing.expectEqual(Kind.rel, c.fixes[3].kind);
    try std.testing.expectEqual(@as(i64, 0), c.fixes[3].off);
    const o: Options = .{ .thumb = true, .v7 = true, .aligned = false, .mclass = true };
    for ([_][]const u8{ "frob r0", "ldr r0, 1f; 1:", "mov r0", "b 1f", "add r0, r1, #0x12345", "ldr r0, [r1, r2, lsr #1]" }) |bad|
        try std.testing.expectError(error.Unsupported, assemble(gpa, bad, &.{}, o));
}
