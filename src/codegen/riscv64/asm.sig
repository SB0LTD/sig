//! The text of inline assembly for RISC-V, 64 and 32 bits, as machine code. Instructions are those of
//! zpm's `riscv64_asm.sig` under the names of the ISA manual, with the assembler's usual short
//! names for some of them, local labels, and symbols as operands.
//!
//! What it does not know is refused: `why` says what that was.

const std = @import("std");
const opt = @import("sig_opt");

const as = opt.riscv64.as;
const M = as.M;
const Allocator = std.mem.Allocator;
pub const Error = Allocator.Error || error{Unsupported};

const vec = as.vec;
const zero = as.zero;
const ra = as.ra;
const t1 = 6;

pub const Target = union(enum) {
    /// A symbol the caller knows by this number.
    sym: u32,
    /// Part of the text.
    name: []const u8,
};
/// What a linker writes into an instruction.
pub const Kind = enum {
    /// auipc and jalr, 8 bytes.
    call,
    jal,
    branch,
    /// lui; the other half in an addi or a load, or in a store.
    hi,
    lo_i,
    lo_s,
    /// auipc: the distance to the symbol, to the place that holds its address, or to the place
    /// that holds its distance from the thread pointer.
    pc_hi,
    got_hi,
    tls_got_hi,
    tls_gd_hi,
    /// The other half of the auipc at `Fix.hi`.
    pc_lo_i,
    pc_lo_s,
    /// lui, add, addi: the distance from the thread pointer.
    tp_hi,
    tp_add,
    tp_lo_i,
    tp_lo_s,
};
pub const Fix = struct {
    at: u32,
    kind: Kind,
    target: Target,
    off: i64 = 0,
    hi: u32 = 0,
};

pub const Operand = struct {
    name: []const u8,
    is: union(enum) {
        /// 0-31 general, 32-63 floating.
        reg: u8,
        /// The memory at the address in this register.
        mem: u8,
        imm: i64,
        sym: struct { id: u32, off: i64 },
    },
};
pub const Options = struct {
    /// Short instructions.
    c: bool,
    zbb: bool,
    zba: bool,
    /// `la` reads the address of a symbol from a table.
    pic: bool,
    /// Registers of 32 bits.
    rv32: bool = false,
    /// Only x0-x15.
    e: bool = false,
    /// Data has its most significant byte first. Instructions never do.
    big: bool = false,
};

pub threadlocal var why: []const u8 = "";
threadlocal var text_of_why: [160]u8 = undefined;
fn no(comptime what: []const u8, name: []const u8) error{Unsupported} {
    const n = name[0..@min(name.len, 100)];
    why = std.fmt.bufPrint(&text_of_why, "inline assembly: " ++ what ++ " '{s}'", .{n}) catch what;
    return error.Unsupported;
}

/// The number of a register by its name or number, as in `Operand`.
pub fn register(name: []const u8) ?u8 {
    if (name.len < 2 or name.len > 4) return null;
    if (std.mem.eql(u8, name, "zero")) return zero;
    if (std.mem.eql(u8, name, "ra")) return ra;
    if (std.mem.eql(u8, name, "sp")) return as.sp;
    if (std.mem.eql(u8, name, "gp")) return 3;
    if (std.mem.eql(u8, name, "tp")) return 4;
    if (std.mem.eql(u8, name, "fp")) return 8;
    const float = name[0] == 'f' and name.len > 2 and (name[1] == 't' or name[1] == 's' or name[1] == 'a');
    const digits = name[if (float) 2 else 1..];
    if (digits.len > 1 and digits[0] == '0') return null;
    for (digits) |c| if (c < '0' or c > '9') return null;
    const n = std.fmt.parseInt(u8, digits, 10) catch return null;
    if (float) return vec + (switch (name[1]) {
        't' => if (n < 8) n else if (n < 12) n + 20 else return null,
        's' => if (n < 2) n + 8 else if (n < 12) n + 16 else return null,
        else => if (n < 8) n + 10 else return null,
    });
    return switch (name[0]) {
        'x' => if (n < 32) n else null,
        'f' => if (n < 32) vec + n else null,
        't' => if (n < 3) n + 5 else if (n < 7) n + 25 else null,
        's' => if (n < 2) n + 8 else if (n < 12) n + 16 else null,
        'a' => if (n < 8) n + 10 else null,
        else => null,
    };
}

pub const Code = struct {
    bytes: []u8,
    /// By `at`.
    fixes: []Fix,

    pub fn deinit(c: *Code, gpa: Allocator) void {
        gpa.free(c.bytes);
        gpa.free(c.fixes);
        c.* = undefined;
    }
};

pub fn assemble(gpa: Allocator, text: []const u8, operands: []const Operand, o: Options) Error!Code {
    var p: Text = .{ .gpa = gpa, .operands = operands, .o = o, .short = o.c };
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
const Ref = struct { target: Target = undefined, here: ?Place = null, off: i64 = 0 };
const Half = enum { hi, lo, pcrel_hi, pcrel_lo, got_pcrel_hi, tls_ie_pcrel_hi, tls_gd_pcrel_hi, tprel_hi, tprel_lo, tprel_add };
const Low = struct { half: Half, ref: Ref };
const Arg = union(enum) {
    reg: u8,
    imm: i64,
    sym: Ref,
    low: Low,
    mem: struct { base: u8, off: i64 = 0, low: ?Low = null },
};

const Item = struct {
    m: M = .{ .op = .addi },
    size: u8,
    /// Bytes instead of an instruction.
    data: ?u64 = null,
    /// They are an instruction all the same: `.insn`.
    code: bool = false,
    fix: ?struct { kind: Kind, ref: Ref } = null,
    /// A jump inside the text.
    to: ?Place = null,
    /// auipc and the addi after it: the address of a label.
    near: ?struct { place: Place, half: enum { hi, lo } } = null,
};
const Label = struct { name: []const u8, item: u32, at: u32 = 0 };

const Text = struct {
    gpa: Allocator,
    operands: []const Operand,
    o: Options,
    short: bool,
    items: std.ArrayList(Item) = .empty,
    /// First the names of the first round, then all labels of the second as they come.
    labels: std.ArrayList(Label) = .empty,
    named: usize = 0,
    names_only: bool = false,
    saved: [8]bool = undefined,
    nsaved: usize = 0,

    fn run(p: *Text, text: []const u8) Error!void {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            var end = std.mem.indexOfScalar(u8, line, '#') orelse line.len;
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
        const name = s[0..n];
        const rest = std.mem.trim(u8, s[n..], " \t");
        if (name[0] == '.') return p.directive(name[1..], rest);
        var args: [6]Arg = undefined;
        var in: Input = .{ .p = p, .s = rest };
        const list = try in.all(&args);
        try p.instruction(name, list);
    }
    fn label(p: *Text, name: []const u8) Error!void {
        const number = std.ascii.isDigit(name[0]);
        if (p.names_only) {
            if (number) return;
            for (p.labels.items) |x| if (std.mem.eql(u8, x.name, name)) return no("a second label", name);
            return p.labels.append(p.gpa, .{ .name = name, .item = 0 });
        }
        if (!number) for (p.labels.items[0..p.named]) |*x| if (std.mem.eql(u8, x.name, name)) {
            x.item = @intCast(p.items.items.len);
            return;
        };
        try p.labels.append(p.gpa, .{ .name = name, .item = @intCast(p.items.items.len) });
    }
    fn local(p: *const Text, name: []const u8) ?Place {
        for (p.labels.items[0..p.named], 0..) |x, i| if (std.mem.eql(u8, x.name, name)) return .{ .named = @intCast(i) };
        return null;
    }

    fn directive(p: *Text, name: []const u8, rest: []const u8) Error!void {
        const eql = std.mem.eql;
        if (std.mem.startsWith(u8, name, "cfi_")) return;
        if (eql(u8, name, "option")) {
            if (eql(u8, rest, "push")) {
                if (p.nsaved == p.saved.len) return no("too many", ".option push");
                p.saved[p.nsaved] = p.short;
                p.nsaved += 1;
            } else if (eql(u8, rest, "pop")) {
                if (p.nsaved == 0) return no("nothing for", ".option pop");
                p.nsaved -= 1;
                p.short = p.saved[p.nsaved];
            } else if (eql(u8, rest, "rvc")) {
                p.short = true;
            } else if (eql(u8, rest, "norvc")) {
                p.short = false;
            } else if (!eql(u8, rest, "relax") and !eql(u8, rest, "norelax") and !eql(u8, rest, "pic") and !eql(u8, rest, "nopic")) return no("option", rest);
            return;
        }
        for ([_][]const u8{ "weak", "hidden", "globl", "global", "protected", "local", "type", "size" }) |x| if (eql(u8, name, x)) {
            // It says how the symbol is bound; here only references to symbols of others are made.
            const end = std.mem.indexOfAny(u8, rest, ", \t") orelse rest.len;
            if (p.local(rest[0..end]) != null) return no("a symbol made by", rest);
            return;
        };
        const size: u8 = for ([_]struct { []const u8, u8 }{
            .{ "byte", 1 },  .{ "half", 2 },  .{ "short", 2 }, .{ "2byte", 2 }, .{ "word", 4 },
            .{ "long", 4 },  .{ "4byte", 4 }, .{ "dword", 8 }, .{ "quad", 8 },  .{ "8byte", 8 },
            .{ "insn", 0 },
        }) |x| {
            if (eql(u8, name, x[0])) break x[1];
        } else {
            const by: u32 = if (eql(u8, name, "balign")) 1 else if (eql(u8, name, "align") or eql(u8, name, "p2align")) 0 else return no("directive", name);
            var args: [6]Arg = undefined;
            var in: Input = .{ .p = p, .s = rest };
            const list = try in.all(&args);
            if (list.len != 1 or list[0] != .imm) return no("alignment", rest);
            // Instructions are aligned this far anyway.
            if (list[0].imm < 0 or list[0].imm > (if (by == 1) @as(i64, 2) else 1)) return no("alignment", rest);
            return;
        };
        var args: [6]Arg = undefined;
        var in: Input = .{ .p = p, .s = rest };
        const list = try in.all(&args);
        if (list.len == 0) return no("values of", name);
        for (list) |x| {
            if (x != .imm) return no("value", rest);
            const v: u64 = @bitCast(x.imm);
            if (size == 0) {
                // `.insn` with the word itself.
                if (v & 3 == 3 and v <= 0xffff_ffff) try p.add(.{ .size = 4, .data = v, .code = true }) else if (v <= 0xffff and v & 3 != 3) try p.add(.{ .size = 2, .data = v, .code = true }) else return no("instruction", rest);
            } else try p.add(.{ .size = size, .data = v });
        }
    }

    fn add(p: *Text, x: Item) Error!void {
        var it = x;
        if (x.data == null) it.m = try p.fit(x.m);
        try p.items.append(p.gpa, it);
    }
    /// The instruction as this processor has it.
    fn fit(p: *const Text, m0: M) Error!M {
        var m = m0;
        if (p.o.rv32) {
            // These have another number there.
            if (m.op == .zext_h or m.op == .rev8) m.op = as.narrow(m.op).?;
            if (as.only64(m.op) or (as.info(m.op).f == .sh6 and m.imm > 31)) return no("a processor of 32 bits has no", @tagName(m.op));
        }
        if (p.o.e and as.info(m.op).f != .csri) for ([_]u8{ m.d, m.a, m.b, m.c }) |g| {
            if (g >= 16 and g < vec) return no("a register above x15 in", @tagName(m.op));
        };
        return m;
    }
    fn constant(p: *Text, d: u8, x: i64) Error!void {
        if (p.o.rv32 and (x < -0x8000_0000 or x > 0xffff_ffff)) return no("a number of more than 32 bits in", "li");
        var buf: [as.li_max]M = undefined;
        for (as.li(d, if (p.o.rv32) opt.ir.signExtend(x, 32) else x, &buf)) |m0| {
            var m = m0;
            if (p.o.rv32) m.op = as.narrow(m.op) orelse unreachable; // lui and addiw
            try p.inst(m);
        }
    }
    fn inst(p: *Text, m: M) Error!void {
        _ = as.encode(m) catch return no("operands of", @tagName(m.op));
        try p.add(.{ .m = m, .size = if (p.short and as.compress(m) != null) 2 else 4 });
    }
    /// An instruction with half an address in it.
    fn half(p: *Text, m0: M, kind: Kind, ref: Ref) Error!void {
        var m = m0;
        m.wide = true;
        if (ref.here != null) return no("half the address of a label in", @tagName(m.op));
        try p.add(.{ .m = m, .size = 4, .fix = .{ .kind = kind, .ref = ref } });
    }
    fn jump(p: *Text, m0: M, ref: Ref) Error!void {
        var m = m0;
        m.wide = true;
        if (ref.here) |x| {
            if (ref.off != 0) return no("an offset from a label in", @tagName(m.op));
            return p.add(.{ .m = m, .size = 4, .to = x });
        }
        try p.add(.{ .m = m, .size = 4, .fix = .{ .kind = if (m.op == .jal) .jal else .branch, .ref = ref } });
    }
    fn far(p: *Text, link: u8, by: u8, ref: Ref) Error!void {
        if (ref.here != null) return p.jump(.{ .op = .jal, .d = link }, ref);
        try p.add(.{ .m = .{ .op = .auipc, .d = by, .wide = true }, .size = 4, .fix = .{ .kind = .call, .ref = ref } });
        try p.add(.{ .m = .{ .op = .jalr, .d = link, .a = by, .wide = true }, .size = 4 });
    }
    fn address(p: *Text, d: u8, ref: Ref, table: bool) Error!void {
        if (ref.here) |x| {
            if (ref.off != 0) return no("an offset from", "a label");
            try p.add(.{ .m = .{ .op = .auipc, .d = d, .wide = true }, .size = 4, .near = .{ .place = x, .half = .hi } });
            return p.add(.{ .m = .{ .op = .addi, .d = d, .a = d, .wide = true }, .size = 4, .near = .{ .place = x, .half = .lo } });
        }
        if (table and ref.off != 0) return no("an offset in", "la");
        try p.half(.{ .op = .auipc, .d = d }, if (table) .got_hi else .pc_hi, ref);
        // It belongs to the instruction before.
        try p.half(.{ .op = if (table) p.load() else .addi, .d = d, .a = d }, .pc_lo_i, ref);
    }

    /// Reads an address.
    fn load(p: *const Text) as.Op {
        return if (p.o.rv32) .lw else .ld;
    }

    fn instruction(p: *Text, name: []const u8, a: []const Arg) Error!void {
        if (try p.short_name(name, a)) return;
        // amoadd.w.aqrl
        var base = name;
        var aq = false;
        var rl = false;
        if (std.mem.startsWith(u8, name, "amo") or std.mem.startsWith(u8, name, "lr.") or std.mem.startsWith(u8, name, "sc.")) {
            if (std.mem.endsWith(u8, name, ".aqrl")) {
                aq = true;
                rl = true;
                base = name[0 .. name.len - 5];
            } else if (std.mem.endsWith(u8, name, ".aq")) {
                aq = true;
                base = name[0 .. name.len - 3];
            } else if (std.mem.endsWith(u8, name, ".rl")) {
                rl = true;
                base = name[0 .. name.len - 3];
            }
        }
        var buf: [16]u8 = undefined;
        if (base.len > buf.len) return no("instruction", name);
        for (base, buf[0..base.len]) |c, *x| x.* = if (c == '.') '_' else std.ascii.toLower(c);
        const op = std.meta.stringToEnum(as.Op, buf[0..base.len]) orelse return no("instruction", name);
        // The inner names of the tables are no instructions, and `_` is not a dot.
        if (op == .sym or op == .call or op == .tail or op == .zext_h32 or op == .rev8_32 or std.mem.indexOfScalar(u8, base, '_') != null) return no("instruction", name);
        const args: Args = .{ .a = a, .name = name };
        var m: M = .{ .op = op, .aq = aq, .rl = rl };
        switch (as.info(op).f) {
            .r => {
                try args.count(3, 4);
                m.d = try args.reg(0);
                m.a = try args.reg(1);
                m.b = try args.reg(2);
                if (a.len == 4) {
                    if (op != .add or a[3] != .low or a[3].low.half != .tprel_add) return no("operands of", name);
                    return p.half(m, .tp_add, a[3].low.ref);
                }
            },
            .r1 => {
                try args.count(2, 2);
                m.d = try args.reg(0);
                m.a = try args.reg(1);
            },
            .rm => {
                try args.count(3, 4);
                m.d = try args.reg(0);
                m.a = try args.reg(1);
                m.b = try args.reg(2);
                m.rm = try args.rounding(3);
            },
            .r1m => {
                try args.count(2, 3);
                m.d = try args.reg(0);
                m.a = try args.reg(1);
                m.rm = try args.rounding(2);
            },
            .r4 => {
                try args.count(4, 5);
                m.d = try args.reg(0);
                m.a = try args.reg(1);
                m.b = try args.reg(2);
                m.c = try args.reg(3);
                m.rm = try args.rounding(4);
            },
            .i, .sh5, .sh6 => {
                try args.count(3, 3);
                m.d = try args.reg(0);
                m.a = try args.reg(1);
                if (a[2] == .low and (op == .addi or op == .addiw)) return p.half(m, try lowKind(a[2].low, false, name), a[2].low.ref);
                m.imm = try args.imm(2);
            },
            .load, .s => {
                const store = as.info(op).f == .s;
                try args.count(2, 2);
                if (store) m.b = try args.reg(0) else m.d = try args.reg(0);
                if (a[1] != .mem) return no("operands of", name);
                m.a = a[1].mem.base;
                m.imm = a[1].mem.off;
                if (a[1].mem.low) |x| return p.half(m, try lowKind(x, store, name), x.ref);
            },
            .b => {
                try args.count(3, 3);
                m.a = try args.reg(0);
                m.b = try args.reg(1);
                return p.jump(m, try args.sym(2));
            },
            .u => {
                try args.count(2, 2);
                m.d = try args.reg(0);
                if (a[1] == .low) {
                    const x = a[1].low;
                    return p.half(m, switch (x.half) {
                        .hi => .hi,
                        .tprel_hi => .tp_hi,
                        .pcrel_hi => .pc_hi,
                        .got_pcrel_hi => .got_hi,
                        .tls_ie_pcrel_hi => .tls_got_hi,
                        .tls_gd_pcrel_hi => .tls_gd_hi,
                        else => return no("operands of", name),
                    }, x.ref);
                }
                m.imm = try args.imm(1);
            },
            .amo => {
                try args.count(3, 3);
                m.d = try args.reg(0);
                m.b = try args.reg(1);
                m.a = try args.at(2);
            },
            .lr => {
                try args.count(2, 2);
                m.d = try args.reg(0);
                m.a = try args.at(1);
            },
            .fence => {
                if (a.len == 0) {
                    m.imm = 0xff;
                } else {
                    try args.count(2, 2);
                    m.imm = (@as(i64, try args.set(0)) << 4) | try args.set(1);
                }
            },
            .csr, .csri => {
                try args.count(3, 3);
                m.d = try args.reg(0);
                m.imm = try args.csr(1);
                m.a = if (as.info(op).f == .csr) try args.reg(2) else try args.small(2);
            },
            .fixed => try args.count(0, 0),
            .j, .pseudo => return no("instruction", name),
        }
        // The wrong kind of register: the numbers of both kinds only differ in one bit.
        try checkKinds(m, name);
        try p.inst(m);
    }

    /// Instructions that stand for others. Whether it was one.
    fn short_name(p: *Text, name: []const u8, a: []const Arg) Error!bool {
        const args: Args = .{ .a = a, .name = name };
        const Short = enum {
            nop, li, la, lla, @"la.local", @"la.tls.ie", @"la.tls.gd", mv, move, not, neg, negw, @"sext.w", @"zext.b", @"zext.w", @"sext.b", @"sext.h", @"zext.h",
            seqz, snez, sltz, sgtz, sgt, sgtu, beqz, bnez, blez, bgez, bltz, bgtz, bgt, ble, bgtu, bleu,
            j, jr, jal, jalr, ret, call, tail, csrr, csrw, csrs, csrc, csrwi, csrsi, csrci, rdcycle, rdtime, rdinstret, rdcycleh, rdtimeh, rdinstreth,
            frcsr, fscsr, frrm, fsrm, frflags, fsflags, @"fmv.s", @"fmv.d", @"fabs.s", @"fabs.d", @"fneg.s", @"fneg.d", sbreak, scall,
        };
        const op = std.meta.stringToEnum(Short, name) orelse return false;
        switch (op) {
            .nop => {
                try args.count(0, 0);
                try p.inst(.{ .op = .addi });
            },
            .sbreak => try p.inst(.{ .op = .ebreak }),
            .scall => try p.inst(.{ .op = .ecall }),
            .li => {
                try args.count(2, 2);
                try p.constant(try args.general(0), try args.imm(1));
            },
            .la, .lla, .@"la.local" => {
                try args.count(2, 2);
                try p.address(try args.general(0), try args.sym(1), op == .la and p.o.pic);
            },
            .@"la.tls.ie" => {
                try args.count(2, 2);
                const d = try args.general(0);
                const x = try args.sym(1);
                try p.half(.{ .op = .auipc, .d = d }, .tls_got_hi, x);
                try p.half(.{ .op = p.load(), .d = d, .a = d }, .pc_lo_i, x);
            },
            .@"la.tls.gd" => {
                try args.count(2, 2);
                const d = try args.general(0);
                const x = try args.sym(1);
                try p.half(.{ .op = .auipc, .d = d }, .tls_gd_hi, x);
                try p.half(.{ .op = .addi, .d = d, .a = d }, .pc_lo_i, x);
            },
            .mv, .move, .not, .neg, .negw, .@"sext.w", .@"zext.b", .@"zext.w", .@"sext.b", .@"sext.h", .@"zext.h", .seqz, .snez, .sltz, .sgtz => {
                try args.count(2, 2);
                const d = try args.general(0);
                const s = try args.general(1);
                const bits: i64 = if (p.o.rv32) 32 else 64;
                switch (op) {
                    .mv, .move => try p.inst(.{ .op = .addi, .d = d, .a = s }),
                    .not => try p.inst(.{ .op = .xori, .d = d, .a = s, .imm = -1 }),
                    .neg => try p.inst(.{ .op = .sub, .d = d, .b = s }),
                    .negw => try p.inst(.{ .op = .subw, .d = d, .b = s }),
                    .@"sext.w" => try p.inst(.{ .op = .addiw, .d = d, .a = s }),
                    .@"zext.b" => try p.inst(.{ .op = .andi, .d = d, .a = s, .imm = 255 }),
                    .@"zext.w" => if (p.o.zba) try p.inst(.{ .op = .add_uw, .d = d, .a = s }) else try p.shifts(d, s, .srli, 32),
                    .@"zext.h" => if (p.o.zbb) try p.inst(.{ .op = .zext_h, .d = d, .a = s }) else try p.shifts(d, s, .srli, bits - 16),
                    .@"sext.h" => if (p.o.zbb) try p.inst(.{ .op = .sext_h, .d = d, .a = s }) else try p.shifts(d, s, .srai, bits - 16),
                    .@"sext.b" => if (p.o.zbb) try p.inst(.{ .op = .sext_b, .d = d, .a = s }) else try p.shifts(d, s, .srai, bits - 8),
                    .seqz => try p.inst(.{ .op = .sltiu, .d = d, .a = s, .imm = 1 }),
                    .snez => try p.inst(.{ .op = .sltu, .d = d, .b = s }),
                    .sltz => try p.inst(.{ .op = .slt, .d = d, .a = s }),
                    else => try p.inst(.{ .op = .slt, .d = d, .b = s }),
                }
            },
            .sgt, .sgtu => {
                try args.count(3, 3);
                try p.inst(.{ .op = if (op == .sgt) .slt else .sltu, .d = try args.general(0), .a = try args.general(2), .b = try args.general(1) });
            },
            .beqz, .bnez, .blez, .bgez, .bltz, .bgtz => {
                try args.count(2, 2);
                const s = try args.general(0);
                try p.jump(switch (op) {
                    .beqz => .{ .op = .beq, .a = s },
                    .bnez => .{ .op = .bne, .a = s },
                    .blez => .{ .op = .bge, .b = s },
                    .bgez => .{ .op = .bge, .a = s },
                    .bltz => .{ .op = .blt, .a = s },
                    else => .{ .op = .blt, .b = s },
                }, try args.sym(1));
            },
            .bgt, .ble, .bgtu, .bleu => {
                try args.count(3, 3);
                try p.jump(.{ .op = switch (op) {
                    .bgt => .blt,
                    .ble => .bge,
                    .bgtu => .bltu,
                    else => .bgeu,
                }, .a = try args.general(1), .b = try args.general(0) }, try args.sym(2));
            },
            .j => {
                try args.count(1, 1);
                try p.jump(.{ .op = .jal }, try args.sym(0));
            },
            .jal => {
                try args.count(1, 2);
                try p.jump(.{ .op = .jal, .d = if (a.len == 2) try args.general(0) else ra }, try args.sym(a.len - 1));
            },
            .jr, .jalr => {
                try args.count(1, if (op == .jr) 1 else 3);
                var m: M = .{ .op = .jalr, .d = if (op == .jr) zero else ra };
                const from = a[if (a.len > 1) 1 else 0];
                if (a.len > 1) m.d = try args.general(0);
                switch (from) {
                    .reg => |x| m.a = x,
                    .mem => |x| {
                        m.a = x.base;
                        m.imm = x.off;
                        if (x.low) |y| return if (p.half(m, try lowKind(y, false, name), y.ref)) |_| true else |e| e;
                    },
                    else => return no("operands of", name),
                }
                if (a.len == 3) m.imm = try args.imm(2);
                try checkKinds(m, name);
                try p.inst(m);
            },
            .ret => {
                try args.count(0, 0);
                try p.inst(.{ .op = .jalr, .a = ra });
            },
            .call => {
                try args.count(1, 2);
                const link = if (a.len == 2) try args.general(0) else ra;
                try p.far(link, link, try args.sym(a.len - 1));
            },
            .tail => {
                try args.count(1, 1);
                try p.far(zero, t1, try args.sym(0));
            },
            .csrr => {
                try args.count(2, 2);
                try p.inst(.{ .op = .csrrs, .d = try args.general(0), .imm = try args.csr(1) });
            },
            .csrw, .csrs, .csrc => {
                try args.count(2, 2);
                try p.inst(.{ .op = switch (op) {
                    .csrw => .csrrw,
                    .csrs => .csrrs,
                    else => .csrrc,
                }, .a = try args.general(1), .imm = try args.csr(0) });
            },
            .csrwi, .csrsi, .csrci => {
                try args.count(2, 2);
                try p.inst(.{ .op = switch (op) {
                    .csrwi => .csrrwi,
                    .csrsi => .csrrsi,
                    else => .csrrci,
                }, .a = try args.small(1), .imm = try args.csr(0) });
            },
            .rdcycle, .rdtime, .rdinstret, .rdcycleh, .rdtimeh, .rdinstreth, .frcsr, .frrm, .frflags => {
                try args.count(1, 1);
                if (!p.o.rv32 and (op == .rdcycleh or op == .rdtimeh or op == .rdinstreth)) return no("only a processor of 32 bits has", name);
                try p.inst(.{ .op = .csrrs, .d = try args.general(0), .imm = switch (op) {
                    .rdcycle => 0xc00,
                    .rdtime => 0xc01,
                    .rdinstret => 0xc02,
                    .rdcycleh => 0xc80,
                    .rdtimeh => 0xc81,
                    .rdinstreth => 0xc82,
                    .frcsr => 3,
                    .frrm => 2,
                    else => 1,
                } });
            },
            .fscsr, .fsrm, .fsflags => {
                try args.count(1, 2);
                try p.inst(.{ .op = .csrrw, .d = if (a.len == 2) try args.general(0) else zero, .a = try args.general(@intCast(a.len - 1)), .imm = switch (op) {
                    .fscsr => 3,
                    .fsrm => 2,
                    else => 1,
                } });
            },
            .@"fmv.s", .@"fmv.d", .@"fabs.s", .@"fabs.d", .@"fneg.s", .@"fneg.d" => {
                try args.count(2, 2);
                const m: M = .{ .op = switch (op) {
                    .@"fmv.s" => .fsgnj_s,
                    .@"fmv.d" => .fsgnj_d,
                    .@"fabs.s" => .fsgnjx_s,
                    .@"fabs.d" => .fsgnjx_d,
                    .@"fneg.s" => .fsgnjn_s,
                    else => .fsgnjn_d,
                }, .d = try args.reg(0), .a = try args.reg(1), .b = try args.reg(1) };
                try checkKinds(m, name);
                try p.inst(m);
            },
        }
        return true;
    }
    fn shifts(p: *Text, d: u8, s: u8, op: as.Op, n: i64) Error!void {
        try p.inst(.{ .op = .slli, .d = d, .a = s, .imm = n });
        try p.inst(.{ .op = op, .d = d, .a = d, .imm = n });
    }

    fn finish(p: *Text) Error!Code {
        const gpa = p.gpa;
        // Where everything is.
        var size: u32 = 0;
        const at = try gpa.alloc(u32, p.items.items.len + 1);
        defer gpa.free(at);
        for (p.items.items, at[0..p.items.items.len]) |x, *o| {
            o.* = size;
            size += x.size;
        }
        at[p.items.items.len] = size;
        for (p.labels.items) |*x| x.at = at[x.item];

        var out: std.Io.Writer.Allocating = try .initCapacity(gpa, size + 1);
        defer out.deinit();
        var fixes: std.ArrayList(Fix) = .empty;
        defer fixes.deinit(gpa);
        for (p.items.items, 0..) |x, k| {
            if (x.data) |v| {
                var bytes: [8]u8 = undefined;
                const turned = p.o.big and !x.code;
                std.mem.writeInt(u64, &bytes, v, if (turned) .big else .little);
                out.writer.writeAll(if (turned) bytes[8 - x.size ..] else bytes[0..x.size]) catch return error.OutOfMemory;
                continue;
            }
            var m = x.m;
            if (x.to) |place| m.imm = @as(i64, try p.find(place)) - at[k];
            if (x.near) |n| {
                const from: i64 = if (n.half == .hi) at[k] else at[k - 1];
                const d = try p.find(n.place) - from;
                const lo = opt.ir.signExtend(d, 12);
                m.imm = if (n.half == .hi) (d - lo) >> 12 else lo;
            }
            if (x.fix) |f| try fixes.append(gpa, .{
                .at = at[k],
                .kind = f.kind,
                .target = f.ref.target,
                .off = f.ref.off,
                .hi = if (f.kind != .pc_lo_i and f.kind != .pc_lo_s) 0 else if (f.ref.here) |place| @intCast(try p.find(place)) else at[k - 1],
            });
            if (x.size == 2) {
                const w = as.compress(m) orelse return no("operands of", @tagName(m.op));
                out.writer.writeInt(u16, w, .little) catch return error.OutOfMemory;
            } else {
                const w = as.encode(m) catch return no("distance of", @tagName(m.op));
                out.writer.writeInt(u32, w, .little) catch return error.OutOfMemory;
            }
        }
        // Lower halves belong to an upper one of the text.
        for (fixes.items) |f| switch (f.kind) {
            .pc_lo_i, .pc_lo_s => {
                for (fixes.items) |g| {
                    if (g.at == f.hi and (g.kind == .pc_hi or g.kind == .got_hi or g.kind == .tls_got_hi or g.kind == .tls_gd_hi)) break;
                } else return no("no upper half for", "%pcrel_lo");
            },
            else => {},
        };
        const bytes = try out.toOwnedSlice();
        errdefer gpa.free(bytes);
        return .{ .bytes = bytes, .fixes = try fixes.toOwnedSlice(gpa) };
    }
    fn find(p: *const Text, place: Place) Error!i64 {
        const list = p.labels.items[p.named..];
        switch (place) {
            .named => |i| return p.labels.items[i].at,
            .after => |x| for (list[x.seen..]) |l| if (same(l.name, x.number)) return l.at,
            .before => |x| {
                var i: usize = x.seen;
                while (i > 0) {
                    i -= 1;
                    if (same(list[i].name, x.number)) return list[i].at;
                }
            },
        }
        return no("no such", "label");
    }
    fn same(name: []const u8, number: u32) bool {
        return (std.fmt.parseInt(u32, name, 10) catch return false) == number;
    }
};

fn lowKind(x: Low, store: bool, name: []const u8) Error!Kind {
    return switch (x.half) {
        .lo => if (store) .lo_s else .lo_i,
        .tprel_lo => if (store) .tp_lo_s else .tp_lo_i,
        else => no("operands of", name),
    };
}

/// General registers where an instruction wants those, floating ones where it wants those.
fn checkKinds(m: M, name: []const u8) Error!void {
    // Bit 0: d, 1: a, 2: b, 3: c.
    const want: u4 = switch (as.info(m.op).x) {
        .f, .d => switch (m.op) {
            .flw, .fld => 1,
            .fsw, .fsd => 4,
            .fmv_x_w, .fmv_x_d, .fclass_s, .fclass_d => 2,
            .fcvt_w_s, .fcvt_wu_s, .fcvt_l_s, .fcvt_lu_s, .fcvt_w_d, .fcvt_wu_d, .fcvt_l_d, .fcvt_lu_d => 2,
            .fmv_w_x, .fmv_d_x => 1,
            .fcvt_s_w, .fcvt_s_wu, .fcvt_s_l, .fcvt_s_lu, .fcvt_d_w, .fcvt_d_wu, .fcvt_d_l, .fcvt_d_lu => 1,
            .feq_s, .flt_s, .fle_s, .feq_d, .flt_d, .fle_d => 6,
            .fcvt_s_d, .fcvt_d_s, .fsqrt_s, .fsqrt_d => 3,
            .fmadd_s, .fmsub_s, .fnmsub_s, .fnmadd_s, .fmadd_d, .fmsub_d, .fnmsub_d, .fnmadd_d => 15,
            else => 7,
        },
        else => 0,
    };
    const have: u4 = @intCast((m.d >> 5) | ((m.a >> 5) << 1) | ((m.b >> 5) << 2) | ((m.c >> 5) << 3));
    if (have != want) return no("a register of the wrong kind in", name);
}

const Args = struct {
    a: []const Arg,
    name: []const u8,

    fn count(x: Args, least: usize, most: usize) Error!void {
        if (x.a.len < least or x.a.len > most) return no("operands of", x.name);
    }
    fn reg(x: Args, k: usize) Error!u8 {
        return if (x.a[k] == .reg) x.a[k].reg else no("operands of", x.name);
    }
    fn general(x: Args, k: usize) Error!u8 {
        const g = try x.reg(k);
        return if (g < vec) g else no("a register of the wrong kind in", x.name);
    }
    fn imm(x: Args, k: usize) Error!i64 {
        return if (x.a[k] == .imm) x.a[k].imm else no("operands of", x.name);
    }
    fn small(x: Args, k: usize) Error!u8 {
        const v = try x.imm(k);
        return if (v >= 0 and v < 32) @intCast(v) else no("operands of", x.name);
    }
    fn sym(x: Args, k: usize) Error!Ref {
        return if (x.a[k] == .sym) x.a[k].sym else no("operands of", x.name);
    }
    /// (reg)
    fn at(x: Args, k: usize) Error!u8 {
        if (x.a[k] != .mem or x.a[k].mem.off != 0 or x.a[k].mem.low != null) return no("operands of", x.name);
        return x.a[k].mem.base;
    }
    fn word(x: Args, k: usize) Error![]const u8 {
        const r = try x.sym(k);
        if (r.here != null or r.off != 0 or r.target != .name) return no("operands of", x.name);
        return r.target.name;
    }
    fn rounding(x: Args, k: usize) Error!as.Rm {
        if (k >= x.a.len) return .dyn;
        return std.meta.stringToEnum(as.Rm, try x.word(k)) orelse no("operands of", x.name);
    }
    /// What a fence keeps apart.
    fn set(x: Args, k: usize) Error!u4 {
        if (x.a[k] == .imm and x.a[k].imm == 0) return 0;
        var r: u4 = 0;
        for (try x.word(k)) |c| r |= switch (c) {
            'i' => 8,
            'o' => 4,
            'r' => 2,
            'w' => 1,
            else => return no("operands of", x.name),
        };
        return r;
    }
    fn csr(x: Args, k: usize) Error!i64 {
        if (x.a[k] == .imm) return x.a[k].imm;
        const name = try x.word(k);
        for ([_]struct { []const u8, u12 }{
            .{ "fflags", 0x001 },   .{ "frm", 0x002 },      .{ "fcsr", 0x003 },       .{ "seed", 0x015 },
            .{ "cycle", 0xc00 },    .{ "time", 0xc01 },     .{ "instret", 0xc02 },    .{ "vl", 0xc20 },
            .{ "cycleh", 0xc80 },   .{ "timeh", 0xc81 },    .{ "instreth", 0xc82 },   .{ "mstatush", 0x310 },
            .{ "mcycle", 0xb00 },   .{ "minstret", 0xb02 }, .{ "mcycleh", 0xb80 },    .{ "minstreth", 0xb82 },
            .{ "vtype", 0xc21 },    .{ "vlenb", 0xc22 },    .{ "vstart", 0x008 },     .{ "vcsr", 0x00f },
            .{ "sstatus", 0x100 },  .{ "sie", 0x104 },      .{ "stvec", 0x105 },      .{ "scounteren", 0x106 },
            .{ "sscratch", 0x140 }, .{ "sepc", 0x141 },     .{ "scause", 0x142 },     .{ "stval", 0x143 },
            .{ "sip", 0x144 },      .{ "satp", 0x180 },     .{ "mstatus", 0x300 },    .{ "misa", 0x301 },
            .{ "medeleg", 0x302 },  .{ "mideleg", 0x303 },  .{ "mie", 0x304 },        .{ "mtvec", 0x305 },
            .{ "mcounteren", 0x306 }, .{ "mscratch", 0x340 }, .{ "mepc", 0x341 },     .{ "mcause", 0x342 },
            .{ "mtval", 0x343 },    .{ "mip", 0x344 },      .{ "pmpcfg0", 0x3a0 },    .{ "pmpaddr0", 0x3b0 },
            .{ "mvendorid", 0xf11 }, .{ "marchid", 0xf12 }, .{ "mimpid", 0xf13 },     .{ "mhartid", 0xf14 },
        }) |c| if (std.mem.eql(u8, c[0], name)) return c[1];
        return no("register", name);
    }
};

fn isName(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '$';
}

/// The operands of one instruction.
const Input = struct {
    p: *Text,
    s: []const u8,
    i: usize = 0,

    fn skip(x: *Input) void {
        while (x.i < x.s.len and (x.s[x.i] == ' ' or x.s[x.i] == '\t')) x.i += 1;
    }
    fn next(x: *Input) u8 {
        x.skip();
        return if (x.i < x.s.len) x.s[x.i] else 0;
    }
    fn take(x: *Input, c: u8) bool {
        if (x.next() != c) return false;
        x.i += 1;
        return true;
    }
    fn expect(x: *Input, c: u8) Error!void {
        if (!x.take(c)) return no("operands", x.s);
    }
    fn all(x: *Input, room: []Arg) Error![]Arg {
        var n: usize = 0;
        if (x.next() == 0) return room[0..0];
        while (true) {
            if (n == room.len) return no("operands", x.s);
            room[n] = try x.arg();
            n += 1;
            if (x.next() == 0) return room[0..n];
            try x.expect(',');
        }
    }
    fn arg(x: *Input) Error!Arg {
        if (x.next() == '(') return .{ .mem = .{ .base = try x.base() } };
        // %%lo(sym)(reg)
        if (try x.half()) |low| {
            if (x.next() != '(') return .{ .low = low };
            return .{ .mem = .{ .base = try x.base(), .low = low } };
        }
        const v = try x.value();
        if (v == .imm and x.next() == '(') return .{ .mem = .{ .base = try x.base(), .off = v.imm } };
        return v;
    }
    fn base(x: *Input) Error!u8 {
        try x.expect('(');
        const r = try x.one();
        if (r != .reg or r.reg >= vec) return no("operands", x.s);
        try x.expect(')');
        return r.reg;
    }
    fn half(x: *Input) Error!?Low {
        x.skip();
        const from = x.i;
        if (!x.take('%')) return null;
        _ = x.take('%');
        const name = x.word();
        if (name.len == 0 or x.next() != '(') {
            x.i = from;
            return null;
        }
        const h = std.meta.stringToEnum(Half, name) orelse return no("operator", name);
        x.i += 1;
        const v = try x.value();
        if (v != .sym) return no("operands", x.s);
        try x.expect(')');
        if (h == .pcrel_lo) return no("operator", name);
        return .{ .half = h, .ref = v.sym };
    }
    fn word(x: *Input) []const u8 {
        const from = x.i;
        while (x.i < x.s.len and isName(x.s[x.i])) x.i += 1;
        return x.s[from..x.i];
    }
    /// One thing, and numbers added to it.
    fn value(x: *Input) Error!Arg {
        var r = try x.one();
        while (x.next() == '+' or x.next() == '-') {
            const minus = x.s[x.i] == '-';
            x.i += 1;
            const y = try x.one();
            if (y != .imm) return no("operands", x.s);
            const n = if (minus) 0 -% y.imm else y.imm;
            switch (r) {
                .imm => |*v| v.* +%= n,
                .sym => |*v| v.off +%= n,
                else => return no("operands", x.s),
            }
        }
        return r;
    }
    fn one(x: *Input) Error!Arg {
        const c = x.next();
        if (c == '-' or c == '+' or c == '~') {
            x.i += 1;
            const v = try x.one();
            if (v != .imm) return no("operands", x.s);
            return .{ .imm = switch (c) {
                '-' => 0 -% v.imm,
                '~' => ~v.imm,
                else => v.imm,
            } };
        }
        if (c == '%') {
            x.i += 1;
            if (x.take('[')) {
                const end = std.mem.indexOfScalarPos(u8, x.s, x.i, ']') orelse return no("operands", x.s);
                const name = x.s[x.i..end];
                x.i = end + 1;
                for (x.p.operands) |o| if (std.mem.eql(u8, o.name, name)) return switch (o.is) {
                    .reg => |g| .{ .reg = g },
                    .mem => |g| .{ .mem = .{ .base = g } },
                    .imm => |v| .{ .imm = v },
                    .sym => |v| .{ .sym = .{ .target = .{ .sym = v.id }, .off = v.off } },
                };
                return no("operand", name);
            }
            return no("operands", x.s);
        }
        const w = x.word();
        if (w.len == 0) return no("operands", x.s);
        if (std.ascii.isDigit(w[0])) {
            const seen: u32 = @intCast(x.p.labels.items.len - x.p.named);
            const last = w[w.len - 1];
            if (last == 'f' or last == 'b') if (std.fmt.parseInt(u32, w[0 .. w.len - 1], 10)) |k| {
                const here: Place = if (last == 'f') .{ .after = .{ .number = k, .seen = seen } } else .{ .before = .{ .number = k, .seen = seen } };
                return .{ .sym = .{ .here = here } };
            } else |_| {};
            if (std.fmt.parseInt(i64, w, 0)) |v| return .{ .imm = v } else |_| {}
            return .{ .imm = @bitCast(std.fmt.parseInt(u64, w, 0) catch return no("number", w)) };
        }
        if (register(w)) |g| return .{ .reg = g };
        if (x.p.local(w)) |here| return .{ .sym = .{ .here = here } };
        // foo@plt: calls go there anyway.
        if (x.take('@')) if (!std.mem.eql(u8, x.word(), "plt")) return no("operands", x.s);
        return .{ .sym = .{ .target = .{ .name = w } } };
    }
};

fn expectWords(text: []const u8, operands: []const Operand, o: Options, want: []const u32, fixes: []const Fix) !void {
    const gpa = std.testing.allocator;
    var c = assemble(gpa, text, operands, o) catch |e| {
        if (e == error.Unsupported) std.debug.print("{s}\n", .{why});
        return e;
    };
    defer c.deinit(gpa);
    try std.testing.expectEqual(want.len * 4, c.bytes.len);
    for (want, 0..) |w, k| try std.testing.expectEqual(w, std.mem.readInt(u32, c.bytes[4 * k ..][0..4], .little));
    try std.testing.expectEqualDeep(fixes, c.fixes);
}
const plain: Options = .{ .c = false, .zba = false, .zbb = false, .pic = false };

test "start code" {
    // The words are put together by hand from the tables of the unprivileged manual.
    try expectWords(
        \\ .weak __global_pointer$
        \\ .option push
        \\ .option norelax
        \\ lla gp, __global_pointer$
        \\ .option pop
        \\ li fp, 0 # comment
        \\ mv a0, sp
        \\ andi sp, sp, -16
        \\ tail %[main]
    , &.{.{ .name = "main", .is = .{ .sym = .{ .id = 3, .off = 0 } } }}, plain, &.{
        0x00000197, 0x00018193, 0x00000413, 0x00010513, 0xff017113, 0x00000317, 0x00030067,
    }, &.{
        .{ .at = 0, .kind = .pc_hi, .target = .{ .name = "__global_pointer$" } },
        .{ .at = 4, .kind = .pc_lo_i, .target = .{ .name = "__global_pointer$" }, .hi = 0 },
        .{ .at = 20, .kind = .call, .target = .{ .sym = 3 } },
    });
}
test "labels, memory, atomics" {
    try expectWords(
        \\again: lr.w.aq t0, (a0)
        \\ bnez t0, 1f
        \\ sc.w t0, a1, (a0)
        \\ bnez t0, again
        \\1:
        \\ sd a0, 8(sp); ld %[x], %[k](sp)
        \\ fence rw, w
        \\ csrr a0, cycle
        \\ j 1b
        \\ ecall
    , &.{ .{ .name = "x", .is = .{ .reg = 10 } }, .{ .name = "k", .is = .{ .imm = 16 } } }, plain, &.{
        0x140522af, 0x00029663, 0x18b522af, 0xfe029ae3, 0x00a13423, 0x01013503, 0x0310000f, 0xc0002573, 0xff1ff06f, 0x00000073,
    }, &.{});
}
test "operands in memory" {
    try expectWords(
        \\ ld %[a], %[m]
        \\ amoadd.w zero, %[a], %[m]
    , &.{ .{ .name = "a", .is = .{ .reg = 10 } }, .{ .name = "m", .is = .{ .mem = 11 } } }, plain, &.{ 0x0005b503, 0x00a5a02f }, &.{});
}
test "32 bits" {
    const small: Options = .{ .c = false, .zba = false, .zbb = false, .pic = true, .rv32 = true };
    try expectWords(
        \\ la a0, foo
        \\ li a1, 0x80000001
        \\ zext.h a0, a0
        \\ sext.b a0, a0
        \\ rdcycleh a0
        \\ csrw mstatush, zero
    , &.{}, small, &.{
        0x00000517, 0x00052503, 0x800005b7, 0x00158593, 0x01051513, 0x01055513, 0x01851513, 0x41855513, 0xc8002573, 0x31001073,
    }, &.{
        .{ .at = 0, .kind = .got_hi, .target = .{ .name = "foo" } },
        .{ .at = 4, .kind = .pc_lo_i, .target = .{ .name = "foo" }, .hi = 0 },
    });
    var bits = small;
    bits.zbb = true;
    try expectWords("zext.h a0, a0; rev8 a0, a0", &.{}, bits, &.{ 0x08054533, 0x69855513 }, &.{});
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "ld a0, 0(a1)", "sext.w a0, a0", "slli a0, a0, 32", "li a0, 0x100000000", "amoadd.d a0, a1, (a2)", "zext.w a0, a0" }) |text| {
        try std.testing.expectError(error.Unsupported, assemble(gpa, text, &.{}, small));
    }
    var few = small;
    few.e = true;
    try expectWords("mv a5, a0; csrwi mstatus, 17", &.{}, few, &.{ 0x00050793, 0x3008d073 }, &.{});
    for ([_][]const u8{ "mv a6, a0", "add a0, a0, s2", "sw t3, 0(sp)" }) |text| {
        try std.testing.expectError(error.Unsupported, assemble(gpa, text, &.{}, few));
    }
}
test "what is not known is refused" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{
        "vsetvli a0, a1, e8", "add a0, a1",  "add a0, a1, 5", "addi a0, a1, 2048", "ld a0, foo",
        "j 1f",               "fadd.s a0, a1, a2", "lw_ a0, 0(a1)", ".section .data", "beqz fa0, 1f\n1:",
        "mv a0, %[none]",     "sym a0, a1",  "li a0",         ".balign 16",
    }) |text| try std.testing.expectError(error.Unsupported, assemble(gpa, text, &.{}, plain));
}
test "data with the most significant byte first" {
    const gpa = std.testing.allocator;
    var o = plain;
    o.big = true;
    var c = try assemble(gpa, ".half 0x102\n .byte 3, 4\n .insn 0x13\n nop\n .word 0x5060708", &.{}, o);
    defer c.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 0x13, 0, 0, 0, 0x13, 0, 0, 0, 5, 6, 7, 8 }, c.bytes);
}
test "register names" {
    const t = [_]struct { []const u8, ?u8 }{
        .{ "x0", 0 },   .{ "zero", 0 },    .{ "t0", 5 },      .{ "t3", 28 },     .{ "t6", 31 },   .{ "t7", null },
        .{ "s0", 8 },   .{ "s1", 9 },      .{ "s2", 18 },     .{ "s11", 27 },    .{ "a7", 17 },   .{ "x31", 31 },
        .{ "x32", null }, .{ "ft0", 32 },  .{ "ft8", 60 },    .{ "ft11", 63 },   .{ "fs1", 41 },  .{ "fs2", 50 },
        .{ "fa0", 42 }, .{ "f31", 63 },    .{ "v0", null },   .{ "memory", null }, .{ "x01", null }, .{ "fp", 8 },
    };
    for (t) |x| try std.testing.expectEqual(x[1], register(x[0]));
}
