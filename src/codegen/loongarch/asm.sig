//! The text of inline assembly for LoongArch, 64 bits and 32, as machine code. Instructions are those of
//! zpm's `loongarch64_asm.sig` and, for the others without operands that need a linker, those of
//! encoding.sig, under the names of the reference manual; with the assembler's usual short names
//! for some of them, local labels, and symbols as operands. No vectors.
//!
//! What it does not know is refused: `why` says what that was.

const std = @import("std");
const opt = @import("sig_opt");
const Assemble = @import("Assemble.sig");
const bits = @import("bits.sig");

const as = opt.loongarch64.as;
const M = as.M;
const Allocator = std.mem.Allocator;
pub const Error = Allocator.Error || error{Unsupported};

const vec = as.vec;
/// Flags (fcc0 to fcc7) as numbers of registers.
const flags = 64;

pub const Target = union(enum) {
    /// A symbol the caller knows by this number.
    sym: u32,
    /// Part of the text.
    name: []const u8,
};
/// What a linker writes into an instruction.
pub const Kind = enum {
    /// pcaddu18i and jirl, 8 bytes.
    call,
    b16,
    b21,
    b26,
    /// pcalau12i: the page of the symbol, of the place that holds its address, or of the place
    /// that holds its distance from the thread pointer. And the 12 bits below, in the instruction
    /// that adds them or reads there.
    pc_hi,
    pc_lo,
    got_hi,
    got_lo,
    ie_hi,
    ie_lo,
    /// lu12i.w and ori: the distance from the thread pointer.
    le_hi,
    le_lo,
};
pub const Fix = struct {
    at: u32,
    kind: Kind,
    target: Target,
    off: i64 = 0,
};

pub const Operand = struct {
    name: []const u8,
    is: union(enum) {
        /// 0-31 general, 32-63 floating.
        reg: u8,
        /// The memory at the address in this register: "$r4, 0".
        mem: u8,
        imm: i64,
        sym: struct { id: u32, off: i64 },
    },
};

pub threadlocal var why: []const u8 = "";
threadlocal var text_of_why: [160]u8 = undefined;
fn no(comptime what: []const u8, name: []const u8) error{Unsupported} {
    const n = name[0..@min(name.len, 100)];
    why = std.fmt.bufPrint(&text_of_why, "inline assembly: " ++ what ++ " '{s}'", .{n}) catch what;
    return error.Unsupported;
}

/// The number of a register by its name, as in `Operand`; a `$` before it may be missing.
pub fn register(name0: []const u8) ?u8 {
    const name = if (name0.len != 0 and name0[0] == '$') name0[1..] else name0;
    if (name.len < 2 or name.len > 4) return null;
    if (std.mem.eql(u8, name, "zero")) return as.zero;
    if (std.mem.eql(u8, name, "ra")) return as.ra;
    if (std.mem.eql(u8, name, "tp")) return as.tp;
    if (std.mem.eql(u8, name, "sp")) return as.sp;
    if (std.mem.eql(u8, name, "fp")) return 22;
    const Row = struct { []const u8, u8, u8 };
    // The longer names first.
    for ([_]Row{
        .{ "fcc", 8, flags }, .{ "fa", 8, vec }, .{ "ft", 16, vec + 8 }, .{ "fs", 8, vec + 24 }, .{ "f", 32, vec },
        .{ "r", 32, 0 },      .{ "a", 8, 4 },    .{ "t", 9, 12 },        .{ "s", 9, 23 },
    }) |x| {
        if (!std.mem.startsWith(u8, name, x[0])) continue;
        const digits = name[x[0].len..];
        if (digits.len == 0 or (digits.len > 1 and digits[0] == '0')) continue;
        for (digits) |c| {
            if (c < '0' or c > '9') break;
        } else {
            const n = std.fmt.parseInt(u8, digits, 10) catch return null;
            if (n < x[1]) return x[2] + n;
            // Another name of the frame pointer.
            return if (x[2] == 23 and n == 9) 22 else null;
        }
    }
    return null;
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

pub const Options = struct {
    /// Registers of 32 bits: instructions for 64 are refused.
    la32: bool = false,
    /// Without the feature 32s, which only processors of 32 bits may lack.
    reduced: bool = false,
};

pub fn assemble(gpa: Allocator, text: []const u8, operands: []const Operand, options: Options) Error!Code {
    var p: Text = .{ .gpa = gpa, .operands = operands, .is = options };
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
const Half = enum { pc_hi20, pc_lo12, got_pc_hi20, got_pc_lo12, ie_pc_hi20, ie_pc_lo12, le_hi20, le_lo12, call36, b16, b21, b26, plt };
const Low = struct { half: Half, ref: Ref };
const Arg = union(enum) {
    /// As `register` numbers them.
    reg: u8,
    imm: i64,
    sym: Ref,
    low: Low,
};

const Item = struct {
    m: M = .{ .op = .andi },
    size: u8 = 4,
    /// Bytes instead of an instruction.
    data: ?u64 = null,
    fix: ?struct { kind: Kind, ref: Ref } = null,
    /// A jump inside the text.
    to: ?Place = null,
    /// pcaddu12i and the addition after it: the address of a label.
    near: ?struct { place: Place, half: enum { hi, lo } } = null,
};
const Label = struct { name: []const u8, item: u32, at: u32 = 0 };

const Text = struct {
    gpa: Allocator,
    operands: []const Operand,
    is: Options,
    items: std.ArrayList(Item) = .empty,
    /// First the names of the first round, then all labels of the second as they come.
    labels: std.ArrayList(Label) = .empty,
    named: usize = 0,
    names_only: bool = false,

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
        var args: [8]Arg = undefined;
        var in: Input = .{ .p = p, .s = rest };
        const list = try in.all(&args);
        try p.instruction(name, list, s);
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
        for ([_][]const u8{ "weak", "hidden", "globl", "global", "protected", "local", "type", "size" }) |x| if (eql(u8, name, x)) {
            // It says how the symbol is bound; here only references to symbols of others are made.
            const end = std.mem.indexOfAny(u8, rest, ", \t") orelse rest.len;
            if (p.local(rest[0..end]) != null) return no("a symbol made by", rest);
            return;
        };
        var args: [8]Arg = undefined;
        var in: Input = .{ .p = p, .s = rest };
        const size: u8 = for ([_]struct { []const u8, u8 }{
            .{ "byte", 1 }, .{ "half", 2 },  .{ "short", 2 }, .{ "2byte", 2 }, .{ "word", 4 },
            .{ "long", 4 }, .{ "4byte", 4 }, .{ "dword", 8 }, .{ "quad", 8 },  .{ "8byte", 8 },
        }) |x| {
            if (eql(u8, name, x[0])) break x[1];
        } else {
            const by = eql(u8, name, "balign");
            // `.align` counts bits here.
            if (!by and !eql(u8, name, "align") and !eql(u8, name, "p2align")) return no("directive", name);
            const list = try in.all(&args);
            if (list.len != 1 or list[0] != .imm) return no("alignment", rest);
            // Instructions are aligned this far anyway.
            if (list[0].imm < 0 or list[0].imm > (if (by) @as(i64, 4) else 2)) return no("alignment", rest);
            return;
        };
        const list = try in.all(&args);
        if (list.len == 0) return no("values of", name);
        for (list) |x| {
            if (x != .imm) return no("value", rest);
            try p.add(.{ .size = size, .data = @bitCast(x.imm) });
        }
    }

    fn add(p: *Text, x: Item) Error!void {
        try p.items.append(p.gpa, x);
    }
    fn inst(p: *Text, m: M) Error!void {
        _ = as.encode(m) catch return no("operands of", @tagName(m.op));
        try p.add(.{ .m = m });
    }
    /// One that is not in the text: with 32 bits it does the same to a register of these.
    fn made(p: *Text, m0: M) Error!M {
        var m = m0;
        if (p.is.la32) m.op = as.narrow(m.op) orelse return no("with registers of 32 bits there is no", @tagName(m.op));
        return m;
    }
    /// An instruction with part of an address in it.
    fn half(p: *Text, m: M, kind: Kind, ref: Ref) Error!void {
        if (ref.here != null) return no("part of the address of a label in", @tagName(m.op));
        try p.add(.{ .m = m, .fix = .{ .kind = kind, .ref = ref } });
    }
    fn jump(p: *Text, m: M, ref: Ref) Error!void {
        if (ref.here) |x| {
            if (ref.off != 0) return no("an offset from a label in", @tagName(m.op));
            return p.add(.{ .m = m, .to = x });
        }
        try p.add(.{ .m = m, .fix = .{ .kind = switch (as.info(m.op).f) {
            .j16 => .b16,
            .j21 => .b21,
            else => .b26,
        }, .ref = ref } });
    }
    /// `by` holds the upper part of the way.
    fn far(p: *Text, link: u8, by: u8, ref: Ref) Error!void {
        if (ref.here != null) return no("the way to a label in", "call36");
        try p.add(.{ .m = .{ .op = .pcaddu18i, .d = by }, .fix = .{ .kind = .call, .ref = ref } });
        try p.add(.{ .m = .{ .op = .jirl, .d = link, .a = by } });
    }
    fn address(p: *Text, d: u8, ref: Ref, how: enum { page, table, thread, thread_table }) Error!void {
        if (ref.here) |x| {
            if (ref.off != 0 or how == .thread or how == .thread_table) return no("the address of", "a label");
            try p.add(.{ .m = .{ .op = .pcaddu12i, .d = d }, .near = .{ .place = x, .half = .hi } });
            return p.add(.{ .m = try p.made(.{ .op = .addi_d, .d = d, .a = d }), .near = .{ .place = x, .half = .lo } });
        }
        if ((how == .table or how == .thread_table) and ref.off != 0) return no("an offset in", "la");
        // Three instructions where the one for pages is missing: the lowest 12 bits are its own.
        const pages = how != .thread and p.is.reduced;
        try p.half(.{ .op = if (how == .thread) .lu12i_w else if (pages) .pcaddu12i else .pcalau12i, .d = d }, switch (how) {
            .page => .pc_hi,
            .table => .got_hi,
            .thread => .le_hi,
            .thread_table => .ie_hi,
        }, ref);
        if (pages) for ([_]as.Op{ .srli_w, .slli_w }) |op| try p.inst(.{ .op = op, .d = d, .a = d, .imm = 12 });
        try p.half(.{ .op = switch (how) {
            .page => if (p.is.la32) .addi_w else .addi_d,
            .thread => .ori,
            else => if (p.is.la32) .ld_w else .ld_d,
        }, .d = d, .a = d }, switch (how) {
            .page => .pc_lo,
            .table => .got_lo,
            .thread => .le_lo,
            .thread_table => .ie_lo,
        }, ref);
    }

    fn instruction(p: *Text, name: []const u8, a: []const Arg, whole: []const u8) Error!void {
        if (try p.short_name(name, a)) return;
        if (try p.special(name, a)) return;
        var buf: [16]u8 = undefined;
        const op = op: {
            // The tables have their own names for these.
            for ([_]struct { []const u8, as.Op }{
                .{ "alsl.w", .sladd_w }, .{ "alsl.wu", .sladd_wu },    .{ "alsl.d", .sladd_d },
                .{ "ext.w.b", .sext_b }, .{ "ext.w.h", .sext_h },      .{ "movgr2cf", .movgr2fcc },
                .{ "movcf2gr", .movfcc2gr },
            }) |x| if (std.mem.eql(u8, name, x[0])) break :op x[1];
            if (name.len > buf.len) return p.other(name, whole);
            for (name, buf[0..name.len]) |c, *x| x.* = if (c == '.') '_' else std.ascii.toLower(c);
            const op = std.meta.stringToEnum(as.Op, buf[0..name.len]) orelse return p.other(name, whole);
            switch (op) {
                .sym, .call, .tail, .sladd_w, .sladd_wu, .sladd_d, .sext_b, .sext_h, .movgr2fcc, .movfcc2gr => return no("instruction", name),
                else => {},
            }
            // `_` is a dot in the tables, except here.
            const db = std.mem.startsWith(u8, name, "am") and std.mem.indexOf(u8, name, "_db.") != null;
            if (std.mem.count(u8, name, "_") != @intFromBool(db)) return no("instruction", name);
            break :op op;
        };
        if (p.is.la32 and as.narrow(op) != op) return no("with registers of 32 bits there is no", name);
        if (p.is.reduced and !as.inReduced(op) and as.info(op).x == .i and op != .beqz and op != .bnez) return no("only with the feature 32s there is", name);
        const args: Args = .{ .a = a, .name = name };
        const float = as.info(op).x != .i;
        const first: Bank = if (float) .float else .general;
        var m: M = .{ .op = op };
        switch (as.info(op).f) {
            .r => {
                try args.count(3);
                m.d = try args.reg(0, first);
                // The address comes last.
                const atomic = std.mem.startsWith(u8, name, "am");
                m.a = try args.reg(if (atomic) 2 else 1, first);
                m.b = try args.reg(if (atomic) 1 else 2, first);
            },
            .r1 => {
                try args.count(2);
                m.d = try args.reg(0, switch (op) {
                    .movfr2gr_s, .movfr2gr_d, .movfrh2gr_s, .movfcc2gr => .general,
                    .movgr2fcc => .flag,
                    else => first,
                });
                m.a = try args.reg(1, switch (op) {
                    .movgr2fr_w, .movgr2fr_d, .movgr2frh_w, .movgr2fcc => .general,
                    .movfcc2gr => .flag,
                    else => first,
                });
            },
            .r4 => {
                try args.count(4);
                m.d = try args.reg(0, first);
                m.a = try args.reg(1, first);
                m.b = try args.reg(2, first);
                m.c = try args.reg(3, first);
            },
            .sa => {
                try args.count(4);
                m.d = try args.reg(0, .general);
                m.a = try args.reg(1, .general);
                m.b = try args.reg(2, .general);
                m.imm = try args.imm(3);
            },
            .fc => {
                try args.count(3);
                m.d = try args.reg(0, .flag);
                m.a = try args.reg(1, .float);
                m.b = try args.reg(2, .float);
            },
            .sel => {
                try args.count(4);
                m.d = try args.reg(0, .float);
                m.a = try args.reg(1, .float);
                m.b = try args.reg(2, .float);
                m.c = try args.reg(3, .flag);
            },
            .i12, .u12, .i14, .sh5, .sh6, .s => |f| {
                try args.count(3);
                const x = try args.reg(0, first);
                if (f == .s) m.b = x else m.d = x;
                m.a = try args.reg(1, .general);
                if (a[2] == .low) {
                    const l = a[2].low;
                    const good = switch (l.half) {
                        .le_lo12 => op == .ori,
                        .pc_lo12, .got_pc_lo12, .ie_pc_lo12 => f == .i12 or f == .s,
                        else => false,
                    };
                    if (!good) return no("operands of", name);
                    return p.half(m, switch (l.half) {
                        .le_lo12 => .le_lo,
                        .pc_lo12 => .pc_lo,
                        .got_pc_lo12 => .got_lo,
                        else => .ie_lo,
                    }, l.ref);
                }
                m.imm = try args.imm(2);
            },
            .bits, .bits5 => |f| {
                try args.count(4);
                m.d = try args.reg(0, .general);
                m.a = try args.reg(1, .general);
                const msb = try args.imm(2);
                const lsb = try args.imm(3);
                if (lsb < 0 or msb < lsb or msb > @as(i64, if (f == .bits) 63 else 31)) return no("operands of", name);
                m.imm = lsb | (msb << 6);
            },
            .u20 => {
                try args.count(2);
                m.d = try args.reg(0, .general);
                if (a[1] == .low) {
                    const l = a[1].low;
                    const kind: Kind = switch (l.half) {
                        .pc_hi20 => .pc_hi,
                        .got_pc_hi20 => .got_hi,
                        .ie_pc_hi20 => .ie_hi,
                        .le_hi20 => .le_hi,
                        .call36 => .call,
                        else => return no("operands of", name),
                    };
                    if (op != @as(as.Op, switch (kind) {
                        .le_hi => .lu12i_w,
                        .call => .pcaddu18i,
                        else => .pcalau12i,
                    })) return no("operands of", name);
                    // The linker writes to the jirl behind it, too.
                    if (kind == .call) return no("%call36 outside of", "call36");
                    return p.half(m, kind, l.ref);
                }
                m.imm = try args.imm(1);
            },
            .rx, .sx => |f| {
                try args.count(3);
                const x = try args.reg(0, first);
                if (f == .sx) m.b = x else m.d = x;
                m.a = try args.reg(1, .general);
                m.c = try args.reg(2, .general);
            },
            .code => {
                try args.count(1);
                m.imm = try args.imm(0);
            },
            .jr => {
                try args.count(3);
                m.d = try args.reg(0, .general);
                m.a = try args.reg(1, .general);
                m.imm = try args.imm(2);
            },
            .j16 => {
                try args.count(3);
                m.a = try args.reg(0, .general);
                m.b = try args.reg(1, .general);
                return p.jump(m, try args.sym(2));
            },
            .j21 => {
                try args.count(2);
                m.a = try args.reg(0, if (op == .bceqz or op == .bcnez) .flag else .general);
                // The same with the register that is zero, only not as far.
                if (p.is.reduced and m.a < vec) switch (op) {
                    .beqz => m.op = .beq,
                    .bnez => m.op = .bne,
                    else => {},
                };
                return p.jump(m, try args.sym(1));
            },
            .j26 => {
                try args.count(1);
                return p.jump(m, try args.sym(0));
            },
            .pseudo => return no("instruction", name),
        }
        try p.inst(m);
    }

    /// Instructions of encoding.sig whose operands mean there what the manual says.
    fn other(p: *Text, name: []const u8, whole: []const u8) Error!void {
        for ([_][]const u8{
            "am",       "crc",       "clo.",       "cto.",      "cpucfg",   "fclass.",   "fcmp.",   "fcvt.",
            "flogb.",   "fmax",      "fmin",       "fmsub.",    "fnm",      "frecip",    "frint.",  "frsqrt",
            "fscaleb.", "ftint",     "ibar",       "idle",      "iocsr",    "rdtime",    "revb.4h", "revh.",
            "sc.q",     "screl.",    "llacq.",     "mulw.",     "addu12i.", "addu16i.d", "tlb",     "rotr.",
            "rotri.",   "ldgt.",     "ldle.",      "stgt.",     "stle.",    "fldgt.",    "fldle.",  "fstgt.",
            "fstle.",
        }) |x| {
            if (std.ascii.startsWithIgnoreCase(name, x)) break;
        } else return no("instruction", name);
        if (p.is.la32 and !p.fitsSmall(name)) return no("with registers of 32 bits there is no", name);
        var old: Assemble = .{ .source = "" };
        defer old.deinit(p.gpa);
        for (p.operands) |o| switch (o.is) {
            .reg => |g| try old.args.put(p.gpa, o.name, .{ .register = bits.Register.decode(if (g < vec) .int else .fp, @intCast(g & 31)) }),
            .imm => |v| try old.args.put(p.gpa, o.name, .{ .signed_imm = v }),
            .mem, .sym => {},
        };
        const w = (old.parseLine(whole) catch return no("instruction", whole)) orelse return no("instruction", whole);
        try p.add(.{ .size = 4, .data = w.word });
    }

    /// Whether a processor of 32 bits has one of `other`.
    fn fitsSmall(p: *const Text, name: []const u8) bool {
        // With 32s only.
        for ([_][]const u8{ "clo.w", "cto.w", "cpucfg" }) |x| if (std.ascii.eqlIgnoreCase(name, x)) return !p.is.reduced;
        for ([_][]const u8{ "fldgt.", "fldle.", "fstgt.", "fstle.", "tlbclr", "tlbflush" }) |x| if (std.ascii.startsWithIgnoreCase(name, x)) return false;
        // To an integer of 64 bits.
        if (std.ascii.startsWithIgnoreCase(name, "ftint") and std.ascii.findIgnoreCase(name, ".l.") != null) return false;
        for ([_][]const u8{ "f", "ibar", "idle", "rdtimel.", "rdtimeh.", "tlb" }) |x| if (std.ascii.startsWithIgnoreCase(name, x)) return true;
        return false;
    }

    /// Instructions neither table has under its name in the manual.
    fn special(p: *Text, name: []const u8, a: []const Arg) Error!bool {
        const args: Args = .{ .a = a, .name = name };
        const Shape = enum {
            /// d, j
            two,
            /// d, the number of a register of its own
            csr,
            csr_from,
            from_fcsr,
            to_fcsr,
            /// d, j, an offset that is a multiple of 4
            ptr,
            /// a number, j, k; a number, j, an offset
            code_two,
            code_off,
            alone,
            /// d; j
            one,
            one_from,
        };
        const shape: Shape, const word: u32 = for ([_]struct { []const u8, Shape, u32 }{
            .{ "bitrev.4b", .two, 0x00004800 },       .{ "bitrev.8b", .two, 0x00004c00 },
            .{ "bitrev.w", .two, 0x00005000 },        .{ "bitrev.d", .two, 0x00005400 },
            .{ "csrrd", .csr, 0x04000000 },           .{ "csrwr", .csr, 0x04000020 },
            .{ "csrxchg", .csr_from, 0x04000000 },    .{ "movfcsr2gr", .from_fcsr, 0x0114c800 },
            .{ "movgr2fcsr", .to_fcsr, 0x0114c000 },  .{ "ldptr.w", .ptr, 0x24000000 },
            .{ "ldptr.d", .ptr, 0x26000000 },         .{ "stptr.w", .ptr, 0x25000000 },
            .{ "stptr.d", .ptr, 0x27000000 },         .{ "preld", .code_off, 0x2ac00000 },
            .{ "cacop", .code_off, 0x06000000 },      .{ "preldx", .code_two, 0x382c0000 },
            .{ "invtlb", .code_two, 0x06498000 },     .{ "ertn", .alone, 0x06483800 },
            .{ "rdcntvl.w", .one, 0x00006000 },       .{ "rdcntvh.w", .one, 0x00006400 },
            .{ "rdcntid.w", .one_from, 0x00006000 },
        }) |x| {
            if (std.mem.eql(u8, name, x[0])) break .{ x[1], x[2] };
        } else return false;
        if (p.is.la32) for ([_][]const u8{ "bitrev.8b", "bitrev.d", "ldptr.w", "ldptr.d", "stptr.w", "stptr.d", "preldx" }) |x|
            if (std.mem.eql(u8, name, x)) return no("with registers of 32 bits there is no", name);
        if (p.is.reduced and std.mem.startsWith(u8, name, "bitrev.")) return no("only with the feature 32s there is", name);
        try args.count(switch (shape) {
            .alone => 0,
            .one, .one_from => 1,
            .two, .csr, .from_fcsr, .to_fcsr => 2,
            else => 3,
        });
        const g = Bank.general;
        try p.add(.{ .data = word | switch (shape) {
            .alone => @as(u32, 0),
            .one => try args.reg(0, g),
            .one_from => @as(u32, try args.reg(0, g)) << 5,
            .two => try args.reg(0, g) | (@as(u32, try args.reg(1, g)) << 5),
            .csr => try args.reg(0, g) | (try args.small(1, 1 << 14) << 10),
            .csr_from => blk: {
                const j = try args.reg(1, g);
                // Those numbers are csrrd and csrwr.
                if (j < 2) return no("operands of", name);
                break :blk try args.reg(0, g) | (@as(u32, j) << 5) | (try args.small(2, 1 << 14) << 10);
            },
            .from_fcsr => try args.reg(0, g) | (try args.fcsr(1) << 5),
            .to_fcsr => try args.fcsr(0) | (@as(u32, try args.reg(1, g)) << 5),
            .ptr => blk: {
                const x = try args.imm(2);
                if (x < -0x8000 or x > 0x7ffc or x & 3 != 0) return no("operands of", name);
                const field: u32 = @intCast((x >> 2) & 0x3fff);
                break :blk try args.reg(0, g) | (@as(u32, try args.reg(1, g)) << 5) | (field << 10);
            },
            .code_two => try args.small(0, 32) | (@as(u32, try args.reg(1, g)) << 5) | (@as(u32, try args.reg(2, g)) << 10),
            .code_off => blk: {
                const x = try args.imm(2);
                if (!as.fits12(x)) return no("operands of", name);
                const field: u32 = @intCast(x & 0xfff);
                break :blk try args.small(0, 32) | (@as(u32, try args.reg(1, g)) << 5) | (field << 10);
            },
        } });
        return true;
    }

    /// Instructions that stand for others. Whether it was one.
    fn short_name(p: *Text, name: []const u8, a: []const Arg) Error!bool {
        const args: Args = .{ .a = a, .name = name };
        const Short = enum {
            nop,
            move,
            @"li.w",
            @"li.d",
            la,
            @"la.global",
            @"la.got",
            @"la.local",
            @"la.pcrel",
            @"la.tls.le",
            @"la.tls.ie",
            bgt,
            ble,
            bgtu,
            bleu,
            bgez,
            blez,
            bgtz,
            bltz,
            jr,
            ret,
            call36,
            tail36,
            call30,
            tail30,
        };
        const op = std.meta.stringToEnum(Short, name) orelse return false;
        const g = Bank.general;
        switch (op) {
            .nop => {
                try args.count(0);
                try p.inst(.{ .op = .andi });
            },
            .move => {
                try args.count(2);
                try p.inst(.{ .op = .@"or", .d = try args.reg(0, g), .a = try args.reg(1, g) });
            },
            .@"li.w", .@"li.d" => {
                try args.count(2);
                const d = try args.reg(0, g);
                var x = try args.imm(1);
                if (op == .@"li.d" and p.is.la32) return no("with registers of 32 bits there is no", name);
                if (op == .@"li.w") {
                    if (x < -0x8000_0000 or x > 0xffff_ffff) return no("operands of", name);
                    x = opt.ir.signExtend(x, 32);
                }
                var buf: [as.li_max]M = undefined;
                for (as.li(d, x, &buf)) |m| try p.inst(try p.made(m));
            },
            .la, .@"la.global", .@"la.got", .@"la.local", .@"la.pcrel", .@"la.tls.le", .@"la.tls.ie" => {
                try args.count(2);
                try p.address(try args.reg(0, g), try args.sym(1), switch (op) {
                    .@"la.local", .@"la.pcrel" => .page,
                    .@"la.tls.le" => .thread,
                    .@"la.tls.ie" => .thread_table,
                    else => .table,
                });
            },
            .bgt, .ble, .bgtu, .bleu => {
                try args.count(3);
                try p.jump(.{ .op = switch (op) {
                    .bgt => .blt,
                    .ble => .bge,
                    .bgtu => .bltu,
                    else => .bgeu,
                }, .a = try args.reg(1, g), .b = try args.reg(0, g) }, try args.sym(2));
            },
            .bgez, .blez, .bgtz, .bltz => {
                try args.count(2);
                const s = try args.reg(0, g);
                try p.jump(switch (op) {
                    .bgez => .{ .op = .bge, .a = s },
                    .blez => .{ .op = .bge, .b = s },
                    .bgtz => .{ .op = .blt, .b = s },
                    else => .{ .op = .blt, .a = s },
                }, try args.sym(1));
            },
            .jr => {
                try args.count(1);
                try p.inst(.{ .op = .jirl, .a = try args.reg(0, g) });
            },
            .ret => {
                try args.count(0);
                try p.inst(.{ .op = .jirl, .a = as.ra });
            },
            // pcaddu12i and jirl for the assembler; one instruction goes as far as we place code.
            .call30, .tail30 => {
                if (!p.is.la32) return no("only with registers of 32 bits there is", name);
                try args.count(if (op == .call30) 1 else 2);
                if (op == .tail30) _ = try args.reg(0, g);
                try p.jump(.{ .op = if (op == .call30) .bl else .b }, try args.sym(a.len - 1));
            },
            .call36, .tail36 => if (p.is.la32) return no("with registers of 32 bits there is no", name) else if (op == .call36) {
                try args.count(1);
                try p.far(as.ra, as.ra, try args.sym(0));
            } else {
                try args.count(2);
                try p.far(as.zero, try args.reg(0, g), try args.sym(1));
            },
        }
        return true;
    }

    fn finish(p: *Text) Error!Code {
        const gpa = p.gpa;
        // Where everything is.
        var size: u32 = 0;
        const at = try gpa.alloc(u32, p.items.items.len + 1);
        defer gpa.free(at);
        for (p.items.items, at[0..p.items.items.len]) |x, *o| {
            if (x.data == null and size % 4 != 0) return no("an instruction behind", "data of an odd size");
            o.* = size;
            size += x.size;
        }
        at[p.items.items.len] = size;
        if (size % 4 != 0) return no("the end behind", "data of an odd size");
        for (p.labels.items) |*x| x.at = at[x.item];

        const bytes = try gpa.alloc(u8, size);
        errdefer gpa.free(bytes);
        var fixes: std.ArrayList(Fix) = .empty;
        defer fixes.deinit(gpa);
        for (p.items.items, 0..) |x, k| {
            if (x.data) |v| {
                var room: [8]u8 = undefined;
                std.mem.writeInt(u64, &room, v, .little);
                @memcpy(bytes[at[k]..][0..x.size], room[0..x.size]);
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
            if (x.fix) |f| try fixes.append(gpa, .{ .at = at[k], .kind = f.kind, .target = f.ref.target, .off = f.ref.off });
            const w = as.encode(m) catch return no("distance of", @tagName(m.op));
            std.mem.writeInt(u32, bytes[at[k]..][0..4], w, .little);
        }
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

const Bank = enum { general, float, flag };

const Args = struct {
    a: []const Arg,
    name: []const u8,

    fn count(x: Args, n: usize) Error!void {
        if (x.a.len != n) return no("operands of", x.name);
    }
    /// Its number as an instruction has it.
    fn reg(x: Args, k: usize, bank: Bank) Error!u8 {
        if (x.a[k] != .reg) return no("operands of", x.name);
        const g = x.a[k].reg;
        const is: Bank = if (g < vec) .general else if (g < flags) .float else .flag;
        if (is != bank) return no("a register of the wrong kind in", x.name);
        return if (is == .flag) g - flags else g;
    }
    fn imm(x: Args, k: usize) Error!i64 {
        return if (x.a[k] == .imm) x.a[k].imm else no("operands of", x.name);
    }
    fn small(x: Args, k: usize, end: i64) Error!u32 {
        const v = try x.imm(k);
        return if (v >= 0 and v < end) @intCast(v) else no("operands of", x.name);
    }
    /// $fcsr0 to $fcsr3, or $r0 to $r3 as the manual writes them.
    fn fcsr(x: Args, k: usize) Error!u32 {
        if (x.a[k] == .reg and x.a[k].reg < 4) return x.a[k].reg;
        if (x.a[k] == .sym and x.a[k].sym.here == null and x.a[k].sym.off == 0 and x.a[k].sym.target == .name)
            for ([_][]const u8{ "$fcsr0", "$fcsr1", "$fcsr2", "$fcsr3" }, 0..) |n, i| if (std.mem.eql(u8, n, x.a[k].sym.target.name)) return @intCast(i);
        return no("operands of", x.name);
    }
    fn sym(x: Args, k: usize) Error!Ref {
        switch (x.a[k]) {
            .sym => |r| {
                // A register that is none, most likely.
                if (r.here == null and r.target == .name and r.target.name[0] == '$') return no("symbol", r.target.name);
                return r;
            },
            // Calls go through a table of the linker's where they have to.
            .low => |l| if (l.half == .plt or l.half == .b16 or l.half == .b21 or l.half == .b26) return l.ref,
            else => {},
        }
        return no("operands of", x.name);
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
            if (n + 2 > room.len) return no("operands", x.s);
            if (try x.memory()) |g| {
                room[n] = .{ .reg = g };
                room[n + 1] = .{ .imm = 0 };
                n += 2;
            } else {
                room[n] = if (try x.half()) |low| .{ .low = low } else try x.value();
                n += 1;
            }
            if (x.next() == 0) return room[0..n];
            try x.expect(',');
        }
    }
    /// The register of an operand that is memory: two operands of the instruction.
    fn memory(x: *Input) Error!?u8 {
        x.skip();
        const rest = x.s[x.i..];
        if (!std.mem.startsWith(u8, rest, "%[")) return null;
        const end = std.mem.indexOfScalar(u8, rest, ']') orelse return no("operands", x.s);
        for (x.p.operands) |o| if (o.is == .mem and std.mem.eql(u8, o.name, rest[2..end])) {
            x.i += end + 1;
            return o.is.mem;
        };
        return null;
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
                    // Only as an operand of its own, see `memory`.
                    .mem => return no("operands", x.s),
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
        if (w[0] == '$') if (register(w)) |g| return .{ .reg = g };
        if (x.p.local(w)) |here| return .{ .sym = .{ .here = here } };
        return .{ .sym = .{ .target = .{ .name = w } } };
    }
};

fn expectWords(text: []const u8, operands: []const Operand, want: []const u32, fixes: []const Fix) !void {
    return expectWordsFor(.{}, text, operands, want, fixes);
}
fn expectWordsFor(options: Options, text: []const u8, operands: []const Operand, want: []const u32, fixes: []const Fix) !void {
    const gpa = std.testing.allocator;
    var c = assemble(gpa, text, operands, options) catch |e| {
        if (e == error.Unsupported) std.debug.print("{s}\n", .{why});
        return e;
    };
    defer c.deinit(gpa);
    try std.testing.expectEqual(want.len * 4, c.bytes.len);
    for (want, 0..) |w, k| try std.testing.expectEqual(w, std.mem.readInt(u32, c.bytes[4 * k ..][0..4], .little));
    try std.testing.expectEqualDeep(fixes, c.fixes);
}

test "names of registers" {
    for ([_]struct { []const u8, ?u8 }{
        .{ "$a0", 4 },    .{ "a7", 11 },    .{ "$t8", 20 },  .{ "$fp", 22 },   .{ "$s9", 22 },  .{ "$s8", 31 },
        .{ "r21", 21 },   .{ "$fa7", 39 },  .{ "$ft15", 55 }, .{ "$fs0", 56 },  .{ "$f31", 63 }, .{ "$fcc7", 71 },
        .{ "$zero", 0 },  .{ "$a8", null }, .{ "$t9", null }, .{ "$r32", null }, .{ "$r01", null }, .{ "$fcsr0", null },
        .{ "main", null }, .{ "$", null },
    }) |x| try std.testing.expectEqual(x[1], register(x[0]));
}
test "start code" {
    // The words are put together by hand from the tables of the reference manual, volume 1.
    try expectWords(
        \\ .cfi_undefined 1
        \\ move $fp, $zero # comment
        \\ move $a0, $sp
        \\ bstrins.d $sp, $zero, 3, 0
        \\ b %[main]
    , &.{.{ .name = "main", .is = .{ .sym = .{ .id = 3, .off = 0 } } }}, &.{
        0x00150016, 0x00150064, 0x00830003, 0x50000000,
    }, &.{.{ .at = 12, .kind = .b26, .target = .{ .sym = 3 } }});
}
test "labels, memory, system calls" {
    try expectWords(
        \\ beqz $a0, 1f
        \\ st.d $a1, $sp, 8; ld.d %[x], $sp, %[k]
        \\1:
        \\ bne $a0, $a1, 1b
        \\ jirl $ra, $t8, 0
        \\ syscall 0
        \\ ibar 0
        \\ cpucfg $t0, $t1
        \\ ld.d %[x], %[m]
        \\ amadd_db.d $a0, $a1, $a2
    , &.{ .{ .name = "x", .is = .{ .reg = 5 } }, .{ .name = "k", .is = .{ .imm = 8 } }, .{ .name = "m", .is = .{ .mem = 5 } } }, &.{
        0x40000c80, 0x29c02065, 0x28c02065, 0x5c000085, 0x4c000281, 0x002b0000, 0x38728000, 0x00006dac, 0x28c000a5, 0x386a94c4,
    }, &.{});
}
test "addresses" {
    const x: Target = .{ .name = "_DYNAMIC" };
    try expectWords(
        \\ .weak _DYNAMIC
        \\ .hidden _DYNAMIC
        \\ la.local $a0, _DYNAMIC
        \\ la.global $a0, _DYNAMIC
        \\ call36 _DYNAMIC
    , &.{}, &.{ 0x1a000004, 0x02c00084, 0x1a000004, 0x28c00084, 0x1e000001, 0x4c000021 }, &.{
        .{ .at = 0, .kind = .pc_hi, .target = x },  .{ .at = 4, .kind = .pc_lo, .target = x },
        .{ .at = 8, .kind = .got_hi, .target = x }, .{ .at = 12, .kind = .got_lo, .target = x },
        .{ .at = 16, .kind = .call, .target = x },
    });
}
test "what is not known is refused" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{
        "vadd.d $vr0, $vr1, $vr2", "add.d $a0, $a1",       "add.d $a0, $a1, 5",      "addi.d $a0, $a1, 2048",
        "ld.d $a0, foo",           "b 1f",                 "fadd.s $a0, $a1, $a2",   "ld.d_ $a0, $a1, 0",
        "add_d $a0, $a1, $a2",     ".section .data",       "beqz $fa0, 1f\n1:",      "move $a0, %[none]",
        "sym $a0, $a1",            "li.w $a0",             ".balign 16",             "bl $a9",
        "amadd_db_d $a0, $a1, $a2", "ld.d $a0, $a1, %le_lo12(x)", "b.eqz $a0, 1f\n1:",
    }) |text| try std.testing.expectError(error.Unsupported, assemble(gpa, text, &.{}, .{}));
}
test "registers of 32 bits" {
    const x: Target = .{ .name = "_DYNAMIC" };
    try expectWordsFor(.{ .la32 = true },
        \\ la.local $a0, _DYNAMIC
        \\ la.global $a0, _DYNAMIC
        \\ call30 _DYNAMIC
        \\ li.w $a0, 0x12345678
        \\ bstrpick.w $a0, $a0, 15, 0
        \\ movgr2frh.w $fa0, $a0
        \\ movfrh2gr.s $a0, $fa1
        \\ rdcntvl.w $a0
        \\ beqz $a0, 1f
        \\1:
    , &.{}, &.{
        0x1a000004, 0x02800084, 0x1a000004, 0x28800084, 0x54000000, 0x142468a4, 0x0399e084,
        0x006f8084, 0x0114ac80, 0x0114bc24, 0x00006004, 0x40000480,
    }, &.{
        .{ .at = 0, .kind = .pc_hi, .target = x },  .{ .at = 4, .kind = .pc_lo, .target = x },
        .{ .at = 8, .kind = .got_hi, .target = x }, .{ .at = 12, .kind = .got_lo, .target = x },
        .{ .at = 16, .kind = .b26, .target = x },
    });
    try expectWordsFor(.{ .la32 = true, .reduced = true },
        \\ la.local $a0, _DYNAMIC
        \\ beqz $a0, 1f
        \\1:
    , &.{}, &.{ 0x1c000004, 0x0044b084, 0x0040b084, 0x02800084, 0x58000480 }, &.{
        .{ .at = 0, .kind = .pc_hi, .target = x }, .{ .at = 12, .kind = .pc_lo, .target = x },
    });
    const gpa = std.testing.allocator;
    for ([_][]const u8{
        "add.d $a0, $a1, $a2",          "ld.d $a0, $a1, 0",            "li.d $a0, 5",       "call36 foo",
        "amadd_db.w $a0, $a1, $a2",     "ldx.w $a0, $a1, $a2",         "ldptr.w $a0, $a1, 0", "rdtime.d $a0, $a1",
        "ftintrne.l.d $fa0, $fa1",      "bstrpick.w $a0, $a0, 32, 0",  "pcaddu18i $a0, 0",
    }) |text| try std.testing.expectError(error.Unsupported, assemble(gpa, text, &.{}, .{ .la32 = true }));
    for ([_][]const u8{ "ext.w.b $a0, $a0", "maskeqz $a0, $a0, $a1", "pcalau12i $a0, 0", "cpucfg $a0, $a1", "clo.w $a0, $a1", "bitrev.w $a0, $a1" }) |text|
        try std.testing.expectError(error.Unsupported, assemble(gpa, text, &.{}, .{ .la32 = true, .reduced = true }));
}
