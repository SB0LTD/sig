//! `asm` statements: operands get their registers here, the assembler puts them into the text,
//! and the whole becomes one step of the function that reads and writes those registers.

const std = @import("std");
const aro = @import("aro");
const opt = @import("sig_opt");
const sig_asm = @import("sig_asm");
const ir = opt.ir;
const V = ir.V;
const Ty = ir.Ty;
const Loc = ir.Loc;
const Node = aro.Tree.Node;
const QualType = aro.QualType;
const Lower = @import("Lower.sig");
const Module = @import("Module.sig");
const Data = @import("Data.sig");
const machine = @import("machine.sig");
const z_text = @import("z_text.sig");
const wasm_text = @import("wasm_text.sig");
const Error = Lower.Error;
const Operand = sig_asm.inline_asm.Operand;

const eql = std.mem.eql;

/// The text of an `asm` in a function that has nothing else: its operands may be constants only.
pub fn naked(l: *Lower, node: Node.Index, a: Node.AsmStmt) Error![]const u8 {
    const template = try l.m.stringText(a.asm_str);
    if (a.labels.len + a.outputs.len != 0) return l.no(node, "outputs or labels of asm in a naked function");
    if (a.inputs.len == 0 and a.clobbers.len == 0 and isPlain(l, a, template)) return template;
    const ops = try l.arena.alloc(Operand, a.inputs.len);
    for (ops, a.inputs) |*op, x| {
        const qt = x.expr.qt(l.tree);
        const it: Item = .{
            .node = x.expr,
            .name = if (x.name == 0) "" else l.tree.tokSlice(x.name),
            .want = try parse(l, x.constraint),
            .qt = qt.unqualified(),
            .size = std.math.cast(u32, qt.sizeofOrNull(l.comp) orelse 8) orelse return error.Unsupported,
            .out = false,
        };
        const v = if (it.want.imm) try value(l, &it, &it.want) else null;
        op.* = .{ .name = it.name, .size = @intCast(@min(it.size, 16)), .value = v orelse return l.no(x.expr, "an operand that is not constant in a naked function") };
    }
    return expanded(l, node, template, ops);
}

/// Nothing in it stands for something else. A colon behind the text gives `%` and, on x86, braces a
/// meaning: `asm("int {$}3" :)`.
fn isPlain(l: *const Lower, a: Node.AsmStmt, template: []const u8) bool {
    const ids = l.tree.tokens.items(.id);
    var t = a.asm_str.tok(l.tree);
    while (true) : (t += 1) switch (ids[t]) {
        .colon, .colon_colon => return std.mem.findAny(u8, template, "%{|}") == null,
        .r_paren, .eof => return std.mem.find(u8, template, "%%") == null,
        else => {},
    };
}
fn expanded(l: *Lower, node: Node.Index, template: []const u8, ops: []const Operand) Error![]const u8 {
    const m = l.m;
    m.number += 1;
    var diag: sig_asm.Diag = .{};
    var room: usize = 4 * template.len + 1024;
    while (true) {
        const buf = try l.arena.alloc(u8, room);
        return sig_asm.inline_asm.expand(template, ops, .{
            .target = m.asmTarget(),
            .style = .gcc,
            .intel = false,
            .unique = m.number,
        }, buf, &diag) catch |e| switch (e) {
            error.NoSpace => {
                if (room > 1 << 26) return error.Unsupported;
                room *= 4;
                continue;
            },
            else => return m.fail(node.tok(l.tree), "asm: {s}", .{diag.message()}),
        };
    }
}

/// The condition of `=@ccz` and the like; null: another constraint.
fn condition(l: *Lower, node: Node.Index) Error!?[]const u8 {
    const text = try l.m.stringText(node);
    const cc = std.mem.cutPrefix(u8, text, "=@cc") orelse std.mem.cutPrefix(u8, text, "=&@cc") orelse return null;
    const x86 = [_][]const u8{ "a", "ae", "b", "be", "c", "e", "z", "g", "ge", "l", "le", "na", "nae", "nb", "nbe", "nc", "ne", "nz", "ng", "nge", "nl", "nle", "no", "np", "ns", "o", "p", "s" };
    const arm = [_][]const u8{ "eq", "ne", "cs", "cc", "hs", "lo", "mi", "pl", "vs", "vc", "hi", "ls", "ge", "lt", "gt", "le" };
    const list: []const []const u8 = if (machine.isX86(l.m.arch)) &x86 else if (l.m.arch == .aarch64) &arm else return l.no(node, "a condition as an output on this processor");
    for (list) |x| if (eql(u8, x, cc)) return x;
    return l.no(node, "this condition");
}
/// The condition as 0 or 1 in a register.
fn conditionText(l: *Lower, cc: []const u8, loc: u32) Error![]const u8 {
    const n = @as(Loc, @bitCast(loc)).n;
    if (l.m.arch == .aarch64) return l.m.fmtText("\tcset w{d}, {s}\n", .{ n, cc });
    const low = [_][]const u8{ "al", "cl", "dl", "bl", "spl", "bpl", "sil", "dil" };
    return if (n < 8) l.m.fmtText("\tset{s} %{s}\n", .{ cc, low[n] }) else l.m.fmtText("\tset{s} %r{d}b\n", .{ cc, n });
}

/// Which way an `asm goto` went, in a register, and on to `label`.
fn wayText(l: *Lower, loc: u32, way: usize, label: []const u8) Error![]const u8 {
    const name = try regName(l, loc);
    const m = l.m;
    return switch (m.arch) {
        .x86_64 => m.fmtText("\tmovq ${d}, %{s}\n\tjmp {s}\n", .{ way, name, label }),
        .x86 => m.fmtText("\tmovl ${d}, %{s}\n\tjmp {s}\n", .{ way, name, label }),
        .aarch64, .arm => m.fmtText("\tmov {s}, #{d}\n\tb {s}\n", .{ name, way, label }),
        .thumb => m.fmtText("\tmovs {s}, #{d}\n\tb {s}\n", .{ name, way, label }),
        .riscv64, .riscv32 => m.fmtText("\tli {s}, {d}\n\tj {s}\n", .{ name, way, label }),
        .loongarch64 => m.fmtText("\taddi.w {s}, $zero, {d}\n\tb {s}\n", .{ name, way, label }),
        // Behind a jump there is one more instruction.
        .mips, .mipsel, .mips64, .mips64el => m.fmtText("\taddiu {s}, $0, {d}\n\tb {s}\n\tnop\n", .{ name, way, label }),
        .sparc64, .sparc => m.fmtText("\tmov {d}, %{s}\n\tba {s}\n\tnop\n", .{ way, name, label }),
        .powerpc, .powerpc64, .powerpc64le => m.fmtText("\tli {s}, {d}\n\tb {s}\n", .{ name, way, label }),
        .s390x => m.fmtText("\tlghi %{s}, {d}\n\tj {s}\n", .{ name, way, label }),
        .m68k => m.fmtText("\tmove.l #{d}, %{s}\n\tbra {s}\n", .{ way, name, label }),
        .avr => m.fmtText("\tldi {s}, {d}\n\trjmp {s}\n", .{ name, way, label }),
        else => unreachable, // `missing` in cfront.sig refused it
    };
}

/// What one alternative of a constraint allows.
const Want = struct {
    gp: u32 = 0,
    sse: u32 = 0,
    mem: bool = false,
    /// Constants from `lo` to `hi`.
    imm: bool = false,
    lo: i64 = std.math.minInt(i64),
    hi: i64 = std.math.maxInt(i64),
    /// And only those an instruction can hold.
    form: sig_asm.constraints.Immediate = .any,
    tied: ?usize = null,
    /// Of the x87 stack.
    st: ?u1 = null,
    both: bool = false,
    /// One register by name.
    fixed: bool = false,
    /// Two registers for 64 bits: edx:eax.
    wide: bool = false,
    /// BPF: the lower half of a register, which has a name of its own.
    half: bool = false,
};

const Item = struct {
    node: Node.Index,
    name: []const u8,
    want: Want,
    qt: QualType,
    size: u32,
    out: bool,
    lval: Lower.LVal = undefined,
    /// Where it is during the text.
    reg: ?u32 = null,
    /// Its address, in this register.
    mem: bool = false,
    value: V = ir.none,
    imm: ?Operand.Value = null,
    x87: ?Lower.Ref = null,
    /// 128 bits in two float registers of s390x: `reg` and the second one after it.
    pair: bool = false,
    /// Memory that no register has the address of: so far above the stack pointer.
    pushed: ?u32 = null,
    /// It is a condition of the processor after the text.
    cc: ?[]const u8 = null,
};

const x86_gp = [_][]const u8{ "rax", "rcx", "rdx", "rbx", "rsp", "rbp", "rsi", "rdi", "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15" };
const arm_gp = [_][]const u8{ "x0", "x1", "x2", "x3", "x4", "x5", "x6", "x7", "x8", "x9", "x10", "x11", "x12", "x13", "x14", "x15", "x16", "x17", "x18", "x19", "x20", "x21", "x22", "x23", "x24", "x25", "x26", "x27", "x28", "x29", "x30" };

fn regName(l: *Lower, loc: u32) Error![]const u8 {
    const x: Loc = @bitCast(loc);
    const gp = x.kind == .gp;
    return switch (l.m.arch) {
        .x86_64 => if (gp) x86_gp[x.n] else l.m.fmtText("xmm{d}", .{x.n}),
        .x86 => if (gp) l.m.fmtText("e{s}", .{x86_gp[x.n][1..]}) else l.m.fmtText("xmm{d}", .{x.n}),
        .aarch64 => if (gp) arm_gp[x.n] else l.m.fmtText("v{d}", .{x.n}),
        .arm, .thumb => l.m.fmtText("{c}{d}", .{ @as(u8, if (gp) 'r' else 'd'), x.n }),
        .riscv64, .riscv32 => l.m.fmtText("{c}{d}", .{ @as(u8, if (gp) 'x' else 'f'), x.n }),
        .loongarch64 => l.m.fmtText("${c}{d}", .{ @as(u8, if (gp) 'r' else 'f'), x.n }),
        .mips, .mipsel, .mips64, .mips64el => if (gp) l.m.fmtText("${d}", .{x.n}) else l.m.fmtText("$f{d}", .{x.n}),
        // A plain number: the instruction says which kind.
        .powerpc, .powerpc64, .powerpc64le => l.m.fmtText("{d}", .{x.n}),
        .s390x => l.m.fmtText("{c}{d}", .{ @as(u8, if (gp) 'r' else 'f'), x.n }),
        .sparc64, .sparc => if (gp) z_text.sparcName(x.n) else l.m.fmtText("f{d}", .{2 * x.n}),
        .m68k => if (!gp) l.m.fmtText("fp{d}", .{x.n}) else if (x.n == 15) "sp" else l.m.fmtText("{c}{d}", .{ @as(u8, if (x.n < 8) 'd' else 'a'), x.n % 8 }),
        .avr, .bpfel, .bpfeb => l.m.fmtText("r{d}", .{x.n}),
        else => unreachable, // `missing` in cfront.sig refused it
    };
}
/// The same for a value of `size` bytes: on SPARC a small float is the second half of the register.
fn sizedName(l: *Lower, loc: u32, size: u32) Error![]const u8 {
    const x: Loc = @bitCast(loc);
    if (l.m.arch.isSparc() and x.kind == .sse and size == 4) return l.m.fmtText("f{d}", .{2 * x.n + 1});
    return regName(l, loc);
}

/// `size` bytes of a register to memory at another.
fn storeText(l: *Lower, loc: u32, size: u32, at: u32, off: u32) Error![]const u8 {
    const vec = State.index(loc) == 1;
    const from = try sizedName(l, loc, size);
    const to = try regName(l, at);
    const m = l.m;
    return switch (m.arch) {
        .x86_64 => m.fmtText("\t{s} %{s}, {d}(%{s})\n", .{ if (vec) "movups" else "movq", from, off, to }),
        .x86 => m.fmtText("\t{s} %{s}, {d}(%{s})\n", .{ if (vec) "movups" else "movl", from, off, to }),
        .aarch64 => if (vec) m.fmtText("\tstr q{s}, [{s}, #{d}]\n", .{ from[1..], to, off }) else m.fmtText("\tstr {s}, [{s}, #{d}]\n", .{ from, to, off }),
        .arm, .thumb => m.fmtText("\t{s} {s}, [{s}, #{d}]\n", .{ if (vec) "vstr" else "str", from, to, off }),
        .riscv64, .riscv32 => m.fmtText("\t{s} {s}, {d}({s})\n", .{ if (vec) (if (size == 4) "fsw" else "fsd") else if (m.arch == .riscv64) "sd" else "sw", from, off, to }),
        .loongarch64 => m.fmtText("\t{s} {s}, {s}, {d}\n", .{ if (vec) (if (size == 4) "fst.s" else "fst.d") else "st.d", from, to, off }),
        .mips, .mipsel, .mips64, .mips64el => m.fmtText("\t{s} {s}, {d}({s})\n", .{ if (vec) (if (size == 4) "swc1" else "sdc1") else if (m.arch.is64()) "sd" else "sw", from, off, to }),
        .powerpc, .powerpc64, .powerpc64le => m.fmtText("\t{s} {s}, {d}({s})\n", .{ if (vec) (if (size == 4) "stfs" else "stfd") else if (m.arch.is64()) "std" else "stw", from, off, to }),
        .s390x => m.fmtText("\t{s} %{s}, {d}(%{s})\n", .{ if (vec) (if (size == 4) "ste" else "std") else "stg", from, off, to }),
        .sparc64, .sparc => m.fmtText("\t{s} %{s}, [%{s}+{d}]\n", .{ if (vec) (if (size == 4) "st" else "std") else if (m.arch == .sparc64) "stx" else "st", from, to, off }),
        .m68k => m.fmtText("\t{s} %{s}, ({d},%{s})\n", .{ if (!vec) "move.l" else if (size == 4) "fmove.s" else "fmove.d", from, off, to }),
        .avr => machine.avrStore(m, @as(Loc, @bitCast(loc)).n, size, off),
        .bpfel, .bpfeb => m.fmtText("\t*(u64 *)({s} + {d}) = {s}\n", .{ to, off, from }),
        else => unreachable, // `missing` in cfront.sig refused it
    };
}
fn moveText(l: *Lower, to: u32, from: u32) Error![]const u8 {
    const vec = State.index(from) == 1;
    const a = try regName(l, to);
    const b = try regName(l, from);
    const m = l.m;
    return switch (m.arch) {
        .x86_64 => m.fmtText("\t{s} %{s}, %{s}\n", .{ if (vec) "movaps" else "movq", b, a }),
        .x86 => m.fmtText("\t{s} %{s}, %{s}\n", .{ if (vec) "movaps" else "movl", b, a }),
        .aarch64 => if (vec) m.fmtText("\tmov {s}.16b, {s}.16b\n", .{ a, b }) else m.fmtText("\tmov {s}, {s}\n", .{ a, b }),
        .arm, .thumb => m.fmtText("\t{s} {s}, {s}\n", .{ if (vec) "vmov.f64" else "mov", a, b }),
        .riscv64, .riscv32 => m.fmtText("\t{s} {s}, {s}\n", .{ if (!vec) "mv" else if (m.riscv.d) "fmv.d" else "fmv.s", a, b }),
        .loongarch64 => m.fmtText("\t{s} {s}, {s}\n", .{ if (!vec) "move" else if (m.loong.d) "fmov.d" else "fmov.s", a, b }),
        .mips, .mipsel, .mips64, .mips64el => m.fmtText("\t{s} {s}, {s}\n", .{ if (vec) "mov.d" else "move", a, b }),
        .powerpc, .powerpc64, .powerpc64le => m.fmtText("\t{s} {s}, {s}\n", .{ if (vec) "fmr" else "mr", a, b }),
        .s390x => m.fmtText("\t{s} %{s}, %{s}\n", .{ if (vec) "ldr" else "lgr", a, b }),
        .sparc64, .sparc => m.fmtText("\t{s} %{s}, %{s}\n", .{ if (vec) "fmovd" else "mov", b, a }),
        .m68k => m.fmtText("\t{s} %{s}, %{s}\n", .{ if (vec) "fmove.x" else "move.l", b, a }),
        // None of these is given out: see `passing`.
        .avr => error.Unsupported,
        .bpfel, .bpfeb => m.fmtText("\t{s} = {s}\n", .{ a, b }),
        else => unreachable, // `missing` in cfront.sig refused it
    };
}
/// Registers the code generator changes between instructions: a value gets there, and from there,
/// only by an instruction of the text.
fn passing(l: *const Lower, loc: u32) bool {
    const n = @as(Loc, @bitCast(loc)).n;
    if (State.index(loc) == 0) return switch (l.m.arch) {
        .x86_64, .x86, .aarch64 => false,
        .arm, .thumb => n == 12 or n == 14,
        .riscv64, .riscv32 => n == 1 or (n >= 5 and n <= 7),
        .loongarch64 => n == 1 or (n >= 18 and n <= 20),
        .mips, .mipsel, .mips64, .mips64el => n <= 1 or n == 15 or (n >= 24 and n <= 28) or n == 31,
        .powerpc, .powerpc64, .powerpc64le => n == 0 or n == 2 or (n >= 11 and n <= 13),
        .s390x => n <= 1 or n == 14,
        .sparc64, .sparc => n == 1 or (n >= 5 and n <= 7) or n == 15,
        .m68k => n == 1 or n == 9,
        .avr, .bpfel, .bpfeb => false,
        else => unreachable, // `missing` in cfront.sig refused it
    };
    return switch (l.m.arch) {
        .x86 => n >= 6,
        .riscv64, .riscv32 => n >= 30,
        .loongarch64 => n == 22 or n == 23,
        .mips, .mipsel, .mips64, .mips64el => n == 8 or n == 10,
        .powerpc, .powerpc64, .powerpc64le => n == 0,
        .s390x => n == 1,
        .sparc64, .sparc => n == 15,
        .m68k => n == 1,
        else => false,
    };
}

const Named = union(enum) { loc: u32, st: u3, nothing };

/// A register by any of its names, for clobbers and register variables.
fn named(l: *Lower, name0: []const u8) ?Named {
    var name = name0;
    while (name.len != 0 and (name[0] == '%' or name[0] == '#')) name = name[1..];
    for ([_][]const u8{ "memory", "cc", "flags", "dirflag", "fpsr", "fpcr", "mxcsr", "redzone", "vl", "vtype", "vxsat", "fflags", "frm", "fcsr" }) |x| if (eql(u8, name, x)) return .nothing;
    if (l.m.arch != .x86_64 and l.m.arch != .aarch64) {
        // Nothing lives in the vector registers of RISC-V.
        if (l.m.arch == .riscv64 or l.m.arch == .riscv32) {
            if (eql(u8, name, "vxrm") or eql(u8, name, "vcsr")) return .nothing;
            if (name.len > 1 and name[0] == 'v') if (std.fmt.parseInt(u32, name[1..], 10)) |n| return if (n < 32) .nothing else null else |_| {};
        }
        if (l.m.arch == .loongarch64 and std.mem.startsWith(u8, name, "$fcc")) return .nothing;
        if (l.m.arch.isMips()) {
            if (name.len > 0 and name[0] == '$') {
                const rest = name[1..];
                if (eql(u8, rest, "hi") or eql(u8, rest, "lo") or std.mem.startsWith(u8, rest, "fcc") or std.mem.startsWith(u8, rest, "ac")) return .nothing;
            }
            if (eql(u8, name, "hi") or eql(u8, name, "lo")) return .nothing;
        }
        if (l.m.arch.isPpc()) {
            for ([_][]const u8{ "cr0", "cr1", "cr5", "cr6", "cr7", "ctr", "lr", "xer", "ca", "fpscr", "vscr" }) |x| if (eql(u8, name, x)) return .nothing;
            // Of the vector registers only those that no function has to give back.
            if (name.len > 1 and name[0] == 'v') if (std.fmt.parseInt(u32, name[1..], 10)) |n| {
                return if (n < 20) .nothing else null;
            } else |_| {};
        }
        // The vector registers are the float registers and more behind them.
        if (l.m.arch == .s390x and name.len > 1 and name[0] == 'v') {
            const n = std.fmt.parseInt(u32, name[1..], 10) catch return null;
            return if (n < 16) .{ .loc = Loc.sse(n) } else if (n < 32) .nothing else null;
        }
        if (l.m.arch.isSparc()) {
            for ([_][]const u8{ "icc", "xcc", "fcc0", "fcc1", "fcc2", "fcc3", "y", "asi", "gsr" }) |x| if (eql(u8, name, x)) return .nothing;
            // Those behind %f31 have no value in them.
            if (sig_asm.constraints.byName(name, l.m.arch)) |x| if (x.vector >> 16 != 0) return .nothing;
        }
        if (l.m.arch == .m68k and (eql(u8, name, "ccr") or eql(u8, name, "fpiar"))) return .nothing;
        if (l.m.arch == .avr and eql(u8, name, "sreg")) return .nothing;
        if (machine.isArm32(l.m.arch)) {
            if (eql(u8, name, "fp")) return .{ .loc = Loc.gp(11) };
            // Two single ones in each of the first 16 double ones.
            if (name.len > 1 and (name[0] == 's' or name[0] == 'd')) {
                const n = std.fmt.parseInt(u32, name[1..], 10) catch 99;
                if (n < 32 and name[0] == 's') return .{ .loc = Loc.sse(n / 2) };
                if (n >= 16 and n < 32) return .nothing;
            }
        }
        var found = sig_asm.constraints.byName(name, l.m.arch);
        if (found == null and l.m.arch == .loongarch64 and name.len > 0 and name[0] != '$') {
            // LoongArch names them with a sign and without.
            const t = l.m.fmtText("${s}", .{name}) catch return null;
            found = sig_asm.constraints.byName(t, l.m.arch);
        }
        const x = found orelse return null;
        if (x.general != 0) return .{ .loc = Loc.gp(@ctz(x.general)) };
        // Two registers for one double.
        if (l.m.abi == .o32 and x.vector != 0) return .{ .loc = Loc.sse(@ctz(x.vector) & ~@as(u32, 1)) };
        if (x.vector != 0) return .{ .loc = Loc.sse(@ctz(x.vector)) };
        if (x.x87 != 0) return .{ .st = @intCast(@ctz(x.x87)) };
        return .nothing;
    }
    if (l.m.arch == .x86_64) {
        for (x86_gp, 0..) |x, n| {
            if (eql(u8, name, x)) return .{ .loc = Loc.gp(@intCast(n)) };
            if (n < 8) {
                // eax, ax, al, ah
                if (eql(u8, name, x[1..])) return .{ .loc = Loc.gp(@intCast(n)) };
                if (name.len == 3 and name[0] == 'e' and eql(u8, name[1..], x[1..])) return .{ .loc = Loc.gp(@intCast(n)) };
                if (n < 4 and name.len == 2 and name[0] == x[1] and (name[1] == 'l' or name[1] == 'h')) return .{ .loc = Loc.gp(@intCast(n)) };
                if (n >= 4 and name.len == 3 and name[2] == 'l' and eql(u8, name[0..2], x[1..])) return .{ .loc = Loc.gp(@intCast(n)) };
            } else if (name.len == x.len + 1 and std.mem.startsWith(u8, name, x) and std.mem.findScalar(u8, "dwb", name[name.len - 1]) != null) return .{ .loc = Loc.gp(@intCast(n)) };
        }
        for ([_][]const u8{ "xmm", "ymm", "zmm" }) |x| if (std.mem.cutPrefix(u8, name, x)) |rest| {
            const n = std.fmt.parseInt(u32, rest, 10) catch return null;
            return if (n < 16) .{ .loc = Loc.sse(n) } else if (n < 32) .nothing else null;
        };
        if (eql(u8, name, "st")) return .{ .st = 0 };
        if (name.len == 5 and std.mem.startsWith(u8, name, "st(") and name[3] >= '0' and name[3] <= '7') return .{ .st = @intCast(name[3] - '0') };
        if (name.len == 3 and std.mem.startsWith(u8, name, "mm")) return .nothing;
        return null;
    }
    if (name.len < 2) return null;
    if (eql(u8, name, "lr")) return .{ .loc = Loc.gp(30) };
    if (eql(u8, name, "fp")) return .{ .loc = Loc.gp(29) };
    const n = std.fmt.parseInt(u32, name[1..], 10) catch return null;
    if (n > 31) return null;
    return switch (name[0]) {
        'x', 'w', 'r' => if (n < 31) .{ .loc = Loc.gp(n) } else null,
        'v', 'q', 'd', 's', 'h', 'b' => .{ .loc = Loc.sse(n) },
        else => null,
    };
}

/// Registers an operand may be given where the constraint names none: not the stack and frame
/// pointers, and not those the code generator uses between instructions.
fn general(l: *const Lower) u32 {
    return switch (l.m.arch) {
        // Without vector registers there are two that it uses.
        .x86_64 => 0xffff & ~@as(u32, (1 << 4) | (1 << 5) | (1 << 10) | (if (l.m.o.general_only or !l.m.o.implicit_float) @as(u32, 1 << 11) else 0)),
        .aarch64 => 0x1ff8_ffff,
        .x86 => 0xcf,
        // Without r7, r8 and r11: pointers to the frame.
        .arm, .thumb => 0x067f,
        .riscv64, .riscv32 => 0xffff_fc00,
        .loongarch64 => 0xff03_fff0,
        // Without s7, and r29 of PowerPC: see `machine.base`.
        .mips, .mipsel, .mips64, .mips64el => 0x007f_7ffc,
        .powerpc, .powerpc64, .powerpc64le => 0x5fff_c7f8,
        // Without r0, which is no address, and r10; without %l6 and %l7.
        .s390x => 0x33fc,
        .sparc64, .sparc => 0x3f3f_3f1c,
        // Without d1, a1 and the frame pointer.
        .m68k => 0x3dfd,
        // Without r0, r1 and Y.
        .avr => 0xcfff_fffc,
        // Without r0, the result of a call, and the frame pointer.
        .bpfel, .bpfeb => 0x03fe,
        // Only a sign that it may be a value.
        .wasm32, .wasm64 => 0xffff_ffff,
        else => unreachable, // `missing` in cfront.sig refused it
    };
}
fn vectors(l: *const Lower) u32 {
    return switch (l.m.arch) {
        .x86_64 => 0x1fff,
        .aarch64 => 0x3fff_ffff,
        .x86 => 0x3f,
        .arm, .thumb => 0xffff,
        .riscv64, .riscv32 => 0x3fff_ffff,
        .loongarch64 => 0xff3f_ffff,
        .mips, .mipsel => 0x5555_5055,
        .mips64, .mips64el => 0xffff_faff,
        .powerpc, .powerpc64, .powerpc64le => 0xffff_fffe,
        .s390x => 0xfffd,
        .sparc64, .sparc => 0x7fff,
        .m68k => 0xfd,
        .avr, .bpfel, .bpfeb => 0,
        else => unreachable, // `missing` in cfront.sig refused it
    };
}

/// The other processors: the assembler knows their letters.
fn letters(l: *Lower, node: Node.Index) Error!Want {
    const text = try l.m.stringText(node);
    var diag: sig_asm.Diag = .{};
    const c = sig_asm.constraints.parse(text, l.m.arch, &diag) catch return l.no(node, "this constraint");
    if (c.flag.len != 0 or c.named.len != 0) return l.no(node, "this constraint");
    var w: Want = .{ .both = c.inout, .tied = if (c.tied) |t| t else null };
    const a = c.alternatives()[0];
    if (a.registers.mmx != 0 or a.registers.mask != 0) return l.no(node, "this constraint");
    if (l.m.arch == .x86 and std.mem.findScalar(u8, text, 'A') != null) {
        w.wide = true;
        return w;
    }
    w.gp = if (@popCount(a.registers.general) > 1) a.registers.general & general(l) else a.registers.general;
    w.sse = if (@popCount(a.registers.vector) > 1) a.registers.vector & vectors(l) else a.registers.vector;
    w.st = switch (a.registers.x87) {
        0 => null,
        1 => 0,
        2 => 1,
        else => return l.no(node, "this constraint"),
    };
    w.mem = a.memory;
    w.half = l.m.arch.isBpf() and std.mem.findScalar(u8, text, 'w') != null;
    if (a.immediate) |form| {
        w.imm = true;
        w.form = form;
        switch (form) {
            .range => |x| {
                w.lo = x.min;
                w.hi = x.max;
            },
            else => {},
        }
    }
    if (a.symbol) w.imm = true;
    return w;
}

fn parse(l: *Lower, node: Node.Index) Error!Want {
    if (l.m.arch != .x86_64 and l.m.arch != .aarch64) return letters(l, node);
    const text = try l.m.stringText(node);
    const x86 = l.m.arch == .x86_64;
    var w: Want = .{};
    var i: usize = 0;
    while (i < text.len) : (i += 1) switch (text[i]) {
        // The first alternative is as good as the others.
        ',' => break,
        // No input ever shares a register with an output that is not tied to it, so `&` says nothing new.
        '=', '%', '*', '?', '!', ' ', '&' => {},
        '+' => w.both = true,
        '#' => while (i + 1 < text.len and text[i + 1] != ',') {
            i += 1;
        },
        '0'...'9' => {
            var n: usize = 0;
            while (i < text.len and text[i] >= '0' and text[i] <= '9') : (i += 1) n = 10 * (n % 1000) + (text[i] - '0');
            i -= 1;
            w.tied = n;
        },
        'r', 'p' => w.gp |= general(l),
        'm', 'o', 'V' => w.mem = true,
        'g', 'X' => {
            w.gp |= general(l);
            w.mem = true;
            w.imm = true;
        },
        'i', 'n', 's' => w.imm = true,
        else => |c| {
            if (x86) switch (c) {
                'a' => w.gp |= 1 << 0,
                'b' => w.gp |= 1 << 3,
                'c' => w.gp |= 1 << 1,
                'd' => w.gp |= 1 << 2,
                'S' => w.gp |= 1 << 6,
                'D' => w.gp |= 1 << 7,
                'Q' => w.gp |= 0xf,
                'q', 'R', 'l' => w.gp |= general(l),
                'x', 'v' => w.sse |= vectors(l),
                't' => w.st = 0,
                'u' => w.st = 1,
                'e' => constant(&w, std.math.minInt(i32), std.math.maxInt(i32)),
                'Z' => constant(&w, 0, std.math.maxInt(u32)),
                'I' => constant(&w, 0, 31),
                'J' => constant(&w, 0, 63),
                'K' => constant(&w, -128, 127),
                'M' => constant(&w, 0, 3),
                'N' => constant(&w, 0, 255),
                'O' => constant(&w, 0, 127),
                else => return l.no(node, "this constraint"),
            } else switch (c) {
                'w', 'x', 'y' => w.sse |= if (c == 'w') vectors(l) else if (c == 'x') 0xffff else 0xff,
                'Q' => w.mem = true,
                'I' => constant(&w, 0, 4095),
                'J' => constant(&w, -4095, 0),
                'S' => w.imm = true,
                // What an instruction can hold is not checked here but by the assembler: a
                // register is taken where one will do.
                'K', 'L', 'M', 'N' => if (std.mem.findScalar(u8, text, 'r') == null) {
                    w.imm = true;
                },
                'Z' => constant(&w, 0, 0),
                else => return l.no(node, "this constraint"),
            }
        },
    };
    return w;
}
fn constant(w: *Want, lo: i64, hi: i64) void {
    if (w.imm) {
        w.lo = @min(w.lo, lo);
        w.hi = @max(w.hi, hi);
    } else {
        w.imm = true;
        w.lo = lo;
        w.hi = hi;
    }
}

/// `register long x __asm__("r10")`: only in such a statement is the register certain.
fn pinned(l: *Lower, node0: Node.Index) Error!?u32 {
    var node = node0;
    while (true) switch (node.get(l.tree)) {
        .paren_expr => |x| node = x.operand,
        .cast => |c| switch (c.kind) {
            .lval_to_rval, .no_op => node = c.operand,
            else => return null,
        },
        .decl_ref_expr => |x| {
            const v = switch (x.decl.get(l.tree)) {
                .variable => |v| v,
                else => return null,
            };
            if (v.storage_class != .register) return null;
            for (l.m.attrs(x.decl)) |r| switch (l.tree.attr_map.get(r).args) {
                .asm_label => |name| {
                    const n = named(l, name) orelse return l.no(node, "a variable in this register");
                    return switch (n) {
                        .loc => |loc| loc,
                        else => l.no(node, "a variable in this register"),
                    };
                },
                else => {},
            };
            return null;
        },
        else => return null,
    };
}

const State = struct {
    /// Taken by an input, by an output that is written before the inputs are read, by the text.
    in: [2]u32 = .{ 0, 0 },
    out: [2]u32 = .{ 0, 0 },
    clobber: [2]u32 = .{ 0, 0 },

    fn index(loc: u32) usize {
        return if (@as(Loc, @bitCast(loc)).kind == .gp) 0 else 1;
    }
    fn bit(loc: u32) u32 {
        return @as(u32, 1) << @intCast(@as(Loc, @bitCast(loc)).n);
    }
    /// The registers `size` bytes take from this one on.
    fn span(arch: machine.Arch, loc: u32, size: u32) u32 {
        if (arch != .avr) return bit(loc);
        // More than that is no operand in registers.
        return if (size > 8) std.math.maxInt(u32) else machine.span(@as(Loc, @bitCast(loc)).n, size);
    }
    /// AVR: as many as the value has bytes, from an even one on if they are more than one. `mask`:
    /// the letter's registers, of pointers only the lower one of each. Constants go to the upper
    /// half, so those come first.
    fn pickSpan(s: *State, mask: u32, size: u32) ?u32 {
        const used = s.in[0] | s.out[0] | s.clobber[0] | 0x3000_0003;
        const ways: u32 = if (size == 1) 2 else 1;
        for ([_]u8{ 24, 22, 20, 18, 30, 26, 16, 14, 12, 10, 8, 6, 4, 2 }) |g| for (0..ways) |k| {
            const n = g + @as(u32, @intCast(k));
            const m = machine.span(n, size);
            if (n + size > 32 or m & used != 0 or (mask >> @intCast(n)) & 1 == 0) continue;
            if (m & mask == m or (size == 2 and (mask >> @intCast(n)) & 3 == 1)) return Loc.gp(n);
        };
        return null;
    }
    fn pick(s: *State, mask: [2]u32) ?u32 {
        for (0..2) |k| {
            const free = mask[k] & ~(s.in[k] | s.out[k] | s.clobber[k]);
            if (free == 0) continue;
            const n: u32 = @ctz(free);
            return if (k == 0) Loc.gp(n) else Loc.sse(n);
        }
        return null;
    }
};

/// Without the cast that reads it.
fn object(l: *Lower, node0: Node.Index) Node.Index {
    var node = node0;
    while (true) switch (node.get(l.tree)) {
        .paren_expr => |x| node = x.operand,
        .cast => |c| if (c.kind == .lval_to_rval or c.kind == .no_op) {
            node = c.operand;
        } else return node,
        else => return node,
    };
}

pub fn statement(l: *Lower, node: Node.Index, a: Node.AsmStmt) Error!void {
    const tree = l.tree;
    const m = l.m;
    const template = try m.stringText(a.asm_str);
    const count = a.outputs.len + a.inputs.len;
    if (count == 0 and a.labels.len == 0 and a.clobbers.len == 0 and isPlain(l, a, template)) {
        const own = m.marks();
        _ = try l.blob(try std.fmt.allocPrint(l.arena, "{s}{s}\n{s}", .{ own[0], template, own[1] }), &.{}, .{});
        return;
    }
    if (count > 30) return l.no(node, "more than 30 operands");
    if (machine.isWasm(m.arch)) return if (a.labels.len != 0) l.no(node, "asm goto on this processor") else stackMachine(l, node, a, template);
    const items = try l.arena.alloc(Item, count);
    var s: State = .{};
    var st_clobbers: u32 = 0;
    for (a.clobbers) |c| {
        const text = try m.stringText(c);
        // Two double registers; what is in the upper eight does not live on behind it.
        if (machine.isArm32(m.arch) and text.len > 1 and text[0] == 'q') if (std.fmt.parseInt(u32, text[1..], 10)) |n| {
            if (n < 16) {
                if (n < 8) s.clobber[1] |= @as(u32, 3) << @intCast(2 * n);
                continue;
            }
        } else |_| {};
        switch (named(l, text) orelse return m.fail(c.tok(tree), "unknown register '{s}'", .{text})) {
            .nothing => {},
            .st => |n| st_clobbers |= @as(u32, 1) << n,
            .loc => |loc| {
                const n = @as(Loc, @bitCast(loc)).n;
                if (State.index(loc) == 0 and (n == machine.framePointer(m.arch) or (m.arch == .avr and n == 29))) return l.no(node, "asm that overwrites the frame pointer");
                if (m.arch.isSparc() and State.index(loc) == 0 and n == 31) return l.no(node, "asm that overwrites the return address");
                // The address of the table that symbols are reached through.
                if (State.index(loc) == 0 and ((m.arch.isMips() and m.arch.is64() and n == 28 and (m.o.pic or m.o.pie)) or (m.arch.isPpc() and m.arch.is64() and n == 2)))
                    return l.no(node, "asm that overwrites the register with the table of addresses");
                if (State.index(loc) == 0 and n == switch (m.arch) {
                    .x86_64, .x86 => 4,
                    .aarch64 => 31,
                    .arm, .thumb => 13,
                    .riscv64, .riscv32 => 2,
                    .loongarch64 => @as(u32, 3),
                    .mips, .mipsel, .mips64, .mips64el => 29,
                    .powerpc, .powerpc64, .powerpc64le => 1,
                    .s390x => 15,
                    .sparc64, .sparc => 14,
                    .m68k => 15,
                    // Not one of the others.
                    .avr, .bpfel, .bpfeb => 32,
                    else => unreachable, // `missing` in cfront.sig refused it
                }) continue;
                s.clobber[State.index(loc)] |= State.bit(loc);
            },
        }
    }

    for (items, 0..) |*it, i| {
        const out = i < a.outputs.len;
        const o = if (out) a.outputs[i] else a.inputs[i - a.outputs.len];
        const qt = o.expr.qt(tree);
        const cc = if (out) try condition(l, o.constraint) else null;
        it.* = .{
            .node = o.expr,
            .name = if (o.name == 0) "" else tree.tokSlice(o.name),
            // One byte, whatever the variable is.
            .want = if (cc != null) .{ .gp = if (m.arch == .x86) 0xf else general(l) } else try parse(l, o.constraint),
            .qt = qt.unqualified(),
            .size = if (cc != null) 1 else std.math.cast(u32, qt.sizeofOrNull(l.comp) orelse 8) orelse return error.Unsupported,
            .out = out,
            .cc = cc,
        };
        if (cc != null) {
            if (l.repOf(it.qt) != .int) return l.no(o.expr, "a condition in this type");
            it.lval = try l.lval(o.expr);
            continue;
        }
        if (out) {
            it.lval = try l.lval(o.expr);
            if (it.lval.bits != null and !(it.want.gp != 0)) return l.no(o.expr, "a bit-field here");
        }
        if (try pinned(l, o.expr)) |loc| if (it.want.gp != 0 or it.want.sse != 0) {
            it.want.gp = 0;
            it.want.sse = 0;
            // A pointer to the frame, or the two that every function uses.
            if (m.arch == .avr and State.span(m.arch, loc, it.size) & 0x3000_0003 != 0) return l.no(o.expr, "asm with a variable in r0, r1 or Y");
            if (State.index(loc) == 0) it.want.gp = State.bit(loc) else it.want.sse = State.bit(loc);
        };
        it.want.fixed = @popCount(it.want.gp) + @popCount(it.want.sse) == 1;
        if (it.want.tied) |t| if (out or t >= a.outputs.len) return l.no(o.expr, "this constraint");
    }

    // Constants, and what must be in memory.
    for (items) |*it| {
        const w = &it.want;
        if (w.tied != null) continue;
        if (!it.out and w.imm) {
            if (try value(l, it, w)) |x| {
                it.imm = x;
                continue;
            }
        }
        if (w.wide) {
            if (it.size != 2 * machine.word(m.arch)) {
                w.wide = false;
                w.gp = 1;
                w.fixed = true;
                continue;
            }
            const side = if (it.out) &s.out[0] else &s.in[0];
            if (side.* & 5 != 0) return l.no(it.node, "two operands in one register");
            side.* |= 5;
            if (it.out and w.both) s.in[0] |= 5;
            it.reg = Loc.gp(0);
            continue;
        }
        if (w.gp != 0 or w.sse != 0 or w.st != null) continue;
        if (!w.mem) return l.no(it.node, "an operand that must be a constant");
        it.mem = true;
    }
    // One by one: those with a single choice, then the others.
    for (items) |*it| if (it.imm == null and !it.mem and it.want.tied == null and it.want.st == null and !it.want.wide and it.want.fixed) {
        const loc = if (it.want.gp != 0) Loc.gp(@ctz(it.want.gp)) else Loc.sse(@ctz(it.want.sse));
        const k = State.index(loc);
        const side = if (it.out) &s.out[k] else &s.in[k];
        const own = State.span(m.arch, loc, it.size);
        if (side.* & own != 0) return l.no(it.node, "two operands in one register");
        if (m.arch == .avr and own & 0x3000_0003 != 0) return l.no(it.node, "asm with an operand in r0, r1 or Y");
        side.* |= own;
        if (it.out and it.want.both) s.in[k] |= own;
        it.reg = loc;
    };
    for (items) |*it| if (it.imm == null and !it.mem and it.want.tied == null and it.want.st == null and !it.want.wide and !it.want.fixed) {
        const rep = l.repOf(it.qt);
        // Floats go where they are at home if there is a choice.
        const vec = it.want.sse != 0 and (it.want.gp == 0 or rep == .flt);
        if ((!vec and it.size > @as(u32, if (m.arch == .avr) 8 else machine.word(m.arch))) or it.size > @as(u32, if (machine.hasVectors(m.arch)) 16 else 8)) {
            if (m.arch == .s390x and it.size == 16 and it.want.sse != 0) {
                const taken = s.in[1] | s.out[1] | s.clobber[1];
                it.reg = for ([_]u32{ 0, 4, 5, 8, 9, 12, 13 }) |n| {
                    if (taken & (@as(u32, 5) << @intCast(n)) == 0) break Loc.sse(n);
                } else return l.no(it.node, "asm with more operands than registers");
                it.pair = true;
                const own = @as(u32, 5) << @intCast(@as(Loc, @bitCast(it.reg.?)).n);
                if (it.out) s.out[1] |= own;
                if (!it.out or it.want.both) s.in[1] |= own;
                continue;
            }
            if (!it.want.mem) return l.no(it.node, "an operand of more than one register");
            it.mem = true;
            continue;
        }
        // Of esi and edi there is no byte.
        const gps = if (m.arch == .x86 and it.size == 1) it.want.gp & 0xf else it.want.gp;
        it.reg = (if (m.arch == .avr) s.pickSpan(gps, std.math.ceilPowerOfTwoAssert(u32, @max(1, it.size))) else s.pick(if (vec) .{ 0, it.want.sse } else .{ gps, 0 })) orelse {
            if (!it.want.mem) return l.no(it.node, "asm with more operands than registers");
            it.mem = true;
            continue;
        };
        const k = State.index(it.reg.?);
        const own = State.span(m.arch, it.reg.?, std.math.ceilPowerOfTwoAssert(u32, @max(1, it.size)));
        if (it.out) s.out[k] |= own;
        if (!it.out or it.want.both) s.in[k] |= own;
    };

    // Which way it goes.
    const way: ?u32 = if (a.labels.len == 0) null else blk: {
        const loc = (switch (m.arch) {
            // `ldi` and `move.l #` are not for every register.
            .avr => s.pickSpan(general(l) & 0xffff_0000, 1),
            .m68k => s.pick(.{ general(l) & 0xff, 0 }),
            else => s.pick(.{ general(l), 0 }),
        }) orelse return l.no(node, "asm goto with more operands than registers");
        s.in[0] |= State.bit(loc);
        break :blk loc;
    };

    // What goes in.
    var args: std.ArrayList([2]u32) = .empty;
    var before: std.ArrayList(u8) = .empty;
    var after: std.ArrayList(u8) = .empty;
    var pushed: [2]?Lower.Ref = .{ null, null };
    var left: u32 = 0;
    var above: u32 = 0;
    for (items) |*it| {
        if (it.imm != null) continue;
        if (it.mem) {
            const r = if (it.out) it.lval.ref else blk: {
                const o = object(l, it.node);
                if (tree.isLval(o)) break :blk (try l.lval(o)).ref;
                break :blk try l.inMemory(it.qt, try l.expr(it.node));
            };
            // On AVR only two pairs are addresses.
            const loc = (if (m.arch == .avr) s.pickSpan(0x4400_0000, 2) else s.pick(.{ general(l), 0 })) orelse {
                // A system call of 6 arguments has a value in every register of the 386.
                if (m.arch != .x86 or it.out or it.size != 4) return l.no(it.node, "asm with more operands than registers");
                it.pushed = above;
                try args.append(l.arena, .{ try l.load(.i32, r, false), Loc.stack(above) });
                above += 4;
                continue;
            };
            s.in[0] |= State.span(m.arch, loc, l.word());
            it.reg = loc;
            try args.append(l.arena, .{ try l.addr(r), loc });
            continue;
        }
        const st = if (it.want.tied) |t| items[t].want.st else it.want.st;
        if (st) |n| {
            if (it.out) {
                if (it.want.both) pushed[n] = (try l.convert(try l.get(it.lval), l.repOf(it.qt), .x87)).at;
                continue;
            }
            pushed[n] = (try l.convert(try l.expr(it.node), l.repOf(it.qt), .x87)).at;
            // Whoever does not say so leaves it there.
            if (it.want.tied == null and st_clobbers & (@as(u32, 1) << n) == 0) left += 1;
            continue;
        }
        if (it.want.wide or (it.want.tied != null and items[it.want.tied.?].want.wide)) {
            if (it.out and !it.want.both) continue;
            if (it.size != 2 * machine.word(m.arch)) return l.no(it.node, "this constraint");
            const x = try l.inMemory(it.qt, if (it.out) try l.get(it.lval) else try l.expr(it.node));
            it.reg = Loc.gp(0);
            s.in[0] |= 5;
            try args.append(l.arena, .{ try l.load(.i32, x, false), Loc.gp(0) });
            try args.append(l.arena, .{ try l.load(.i32, Lower.at(x, 4), false), Loc.gp(2) });
            continue;
        }
        if (it.out and !it.want.both) continue;
        const v = if (it.out) try l.get(it.lval) else try l.expr(it.node);
        if (it.pair or (it.want.tied != null and items[it.want.tied.?].pair)) {
            if (it.size != 16) return l.no(it.node, "this constraint");
            if (it.want.tied) |t| {
                it.pair = true;
                it.reg = items[t].reg;
            }
            const n = @as(Loc, @bitCast(it.reg.?)).n;
            s.in[1] |= @as(u32, 5) << @intCast(n);
            const from = s.pick(.{ general(l), 0 }) orelse return l.no(it.node, "asm with more operands than registers");
            s.in[0] |= State.bit(from);
            try args.append(l.arena, .{ try l.addr(try l.inMemory(it.qt, v)), from });
            const name = try regName(l, from);
            try before.print(l.arena, "\tld %f{d}, 0(%{s})\n\tld %f{d}, 8(%{s})\n", .{ n, name, n + 2, name });
            continue;
        }
        const loc = if (it.want.tied) |t| blk: {
            const to = &items[t];
            if (to.mem) {
                // The same memory: nothing to do but to fill it.
                it.mem = true;
                it.reg = to.reg;
                _ = try l.set(to.lval, v);
                break :blk ir.none;
            }
            it.reg = to.reg;
            break :blk to.reg orelse return l.no(it.node, "this constraint");
        } else it.reg.?;
        if (loc == ir.none) continue;
        const bits = try l.extended(try bitsOf(l, it, v, State.index(loc) == 1), signedInt(l, it.qt));
        s.in[State.index(loc)] |= State.span(m.arch, loc, it.size);
        if (passing(l, loc)) {
            const p = s.pick(if (State.index(loc) == 0) .{ general(l), 0 } else .{ 0, vectors(l) }) orelse return l.no(it.node, "asm with more operands than registers");
            s.in[State.index(p)] |= State.bit(p);
            try args.append(l.arena, .{ bits, p });
            try before.appendSlice(l.arena, try moveText(l, loc, p));
            continue;
        }
        try args.append(l.arena, .{ bits, loc });
    }
    // The deeper one first.
    for ([_]usize{ 1, 0 }) |n| if (pushed[n]) |r| {
        const loc = s.pick(.{ general(l), 0 }) orelse return l.no(node, "asm with more operands than registers");
        s.in[0] |= State.bit(loc);
        try args.append(l.arena, .{ try l.addr(r), loc });
        try before.print(l.arena, "\tfldt (%{s})\n", .{try regName(l, loc)});
    };

    // What comes out: two in registers the code generator knows, the others through memory.
    var o: Lower.Blob = .{ .gp = s.clobber[0] | s.out[0], .sse = s.clobber[1] | s.out[1], .stack = std.mem.alignForward(u32, above, 16) };
    var nret: usize = 0;
    if (way) |loc| {
        o.ret[0] = .{ .ty = if (m.arch == .avr) .i8 else .i32, .loc = loc };
        nret = 1;
    }
    const outs = items[0..a.outputs.len];
    const kept = try l.arena.alloc(?Lower.Ref, outs.len);
    for ([_]u1{ 0, 1 }) |n| for (outs) |*it| if (it.want.st == n) {
        const loc = s.pick(.{ general(l), 0 }) orelse return l.no(node, "asm with more operands than registers");
        s.in[0] |= State.bit(loc);
        it.x87 = try l.temp(16, 16);
        try args.append(l.arena, .{ try l.addr(it.x87.?), loc });
        try after.print(l.arena, "\tfstpt (%{s})\n", .{try regName(l, loc)});
    };
    for (0..left) |_| try after.appendSlice(l.arena, "\tfstp %st(0)\n");
    for (outs, kept) |*it, *k| {
        k.* = null;
        if (it.mem or it.x87 != null) continue;
        const loc = it.reg.?;
        const vec = State.index(loc) == 1;
        const ty = regType(it.size, vec);
        if (nret < 2 and !it.want.wide and !it.pair and !passing(l, loc)) {
            o.ret[nret] = .{ .ty = ty, .loc = loc };
            nret += 1;
            continue;
        }
        const p = (if (m.arch == .avr) s.pickSpan(0x4000_0000, 2) else s.pick(.{ general(l), 0 })) orelse return l.no(node, "asm with more operands than registers");
        s.in[0] |= State.span(m.arch, p, l.word());
        const t = try l.temp(16, 16);
        k.* = t;
        try args.append(l.arena, .{ try l.addr(t), p });
        try after.appendSlice(l.arena, try storeText(l, loc, if (it.pair) 8 else it.size, p, 0));
        if (it.pair) try after.appendSlice(l.arena, try storeText(l, Loc.sse(@as(Loc, @bitCast(loc)).n + 2), 8, p, 8));
        if (it.want.wide) try after.appendSlice(l.arena, try storeText(l, Loc.gp(2), 4, p, 4));
    }

    var ops: std.ArrayList(Operand) = .empty;
    for (items) |*it| {
        const st = if (it.want.tied) |t| items[t].want.st else it.want.st;
        const to = try ops.addOne(l.arena);
        to.* = .{ .name = it.name, .size = @intCast(@min(it.size, 16)), .value = if (it.imm) |x| x else if (it.mem)
            .{ .mem = if (it.pushed) |off| .{ .base = "esp", .disp = off } else .{ .base = try regName(l, it.reg.?) } }
        else if (st) |n|
            .{ .reg = if (n == 0) "st" else "st(1)" }
        else if (if (it.want.tied) |t| items[t].want.half else it.want.half)
            .{ .reg = try m.fmtText("w{d}", .{@as(Loc, @bitCast(it.reg.?)).n}) }
        else
            .{ .reg = try sizedName(l, it.reg.?, it.size) } };
        if (m.arch == .x86 and to.size > 4 and to.value == .reg and State.index(it.reg orelse Loc.gp(0)) == 0) to.size = if (st == null) 4 else to.size;
    }
    var ways: std.ArrayList(u8) = .empty;
    if (way) |loc| {
        // An output that is read too counts twice, the second time behind the inputs.
        for (outs, 0..) |*it, i| if (it.want.both) {
            var again = ops.items[i];
            again.name = "";
            try ops.append(l.arena, again);
        };
        // Numbers, which the text may have more than once: this function may be copied into others.
        // They stand behind everything that names them.
        const end = "71000f";
        try ways.appendSlice(l.arena, try wayText(l, loc, 0, end));
        for (a.labels, 0..) |x, k| {
            const label = try m.fmtText("{d}f", .{71001 + k});
            try ops.append(l.arena, .{ .name = tree.tokSlice(x.get(tree).addr_of_label.label_tok), .value = .{ .label = label } });
            try ways.print(l.arena, "{d}:\n{s}", .{ 71001 + k, try wayText(l, loc, k + 1, end) });
        }
        try ways.appendSlice(l.arena, "71000:\n");
    }
    // Before anything changes them; what is above leaves them as they are.
    for (outs) |*it| if (it.cc) |cc| try ways.appendSlice(l.arena, try conditionText(l, cc, it.reg.?));
    const text = try expanded(l, node, template, ops.items);
    const own = m.marks();
    const whole = try std.fmt.allocPrint(l.arena, "{s}{s}{s}\n{s}{s}{s}", .{ before.items, own[0], text, own[1], ways.items, after.items });
    const r = try l.blob(whole, args.items, o);

    nret = if (way != null) 1 else 0;
    for (outs, kept) |*it, k| {
        if (it.mem) continue;
        if (it.x87) |t| {
            _ = try l.set(it.lval, try l.convert(.{ .at = t }, .x87, l.repOf(it.qt)));
            continue;
        }
        if (it.want.wide or it.pair) {
            _ = try l.set(it.lval, try l.read(it.qt, k.?));
            continue;
        }
        const ty = regType(it.size, State.index(it.reg.?) == 1);
        // The text stored a whole register.
        const behind = if (l.isBig() and ty.isInt()) l.word() - ty.size() else 0;
        const v = if (k) |t| try l.load(ty, Lower.at(t, behind), false) else blk: {
            nret += 1;
            break :blk r[nret - 1];
        };
        if (it.cc != null) {
            const byte: Lower.Rep = .{ .int = .{ .ty = .i8, .bits = 8, .signed = false } };
            _ = try l.set(it.lval, try l.convert(.{ .v = v }, byte, l.repOf(it.qt)));
            continue;
        }
        _ = try l.set(it.lval, try valueOf(l, it, ty, v));
    }
    for (a.labels, 1..) |x, k| {
        const there = try l.newBlock();
        const next = try l.newBlock();
        try l.branch(try l.cmpc(.eq, o.ret[0].ty, r[0], @intCast(k)), there, next, 1);
        l.cur = there;
        try l.jumpTo(node, tree.tokSlice(x.get(tree).addr_of_label.label_tok));
        l.cur = next;
    }
}

/// WebAssembly: every operand is a local of its own, which is what `%0` stands for. The values come
/// from the operand stack and go back there; see `with_locals` in wasm_text.sig.
fn stackMachine(l: *Lower, node: Node.Index, a: Node.AsmStmt, template: []const u8) Error!void {
    const m = l.m;
    const tree = l.tree;
    for (a.clobbers) |c| {
        const text = try m.stringText(c);
        if ((named(l, text) orelse return m.fail(c.tok(tree), "unknown register '{s}'", .{text})) != .nothing) return l.no(node, "this clobber");
    }
    const outs = a.outputs.len;
    if (outs > 2) return l.no(node, "asm with more than two outputs");
    const items = try l.arena.alloc(Item, outs + a.inputs.len);
    const ops = try l.arena.alloc(Operand, items.len);
    var locals: std.Io.Writer.Allocating = .init(l.arena);
    var before: std.Io.Writer.Allocating = .init(l.arena);
    const args = try l.arena.alloc([2]u32, 2 * items.len);
    // Behind each other from the end: the last one is on top of the stack.
    var pushed: std.ArrayList(u32) = .empty;
    var numbers: [30]u32 = @splat(0);
    var next: u32 = 0;
    var o: Lower.Blob = .{};
    locals.writer.writeAll(wasm_text.with_locals) catch return error.OutOfMemory;
    for (items, ops, 0..) |*it, *op, i| {
        const out = i < outs;
        const x = if (out) a.outputs[i] else a.inputs[i - outs];
        const qt = x.expr.qt(tree);
        it.* = .{
            .node = x.expr,
            .name = if (x.name == 0) "" else tree.tokSlice(x.name),
            .want = try parse(l, x.constraint),
            .qt = qt.unqualified(),
            .size = std.math.cast(u32, qt.sizeofOrNull(l.comp) orelse 8) orelse return error.Unsupported,
            .out = out,
        };
        const w = &it.want;
        if (!out and w.imm) if (try value(l, it, w)) |v| {
            op.* = .{ .name = it.name, .value = v };
            continue;
        };
        if (w.tied) |t| {
            if (out or t >= outs) return l.no(x.expr, "this constraint");
        } else if (w.gp == 0) return l.no(x.expr, if (w.mem) "an operand in memory" else "an operand that must be a constant");
        const rep = l.repOf(it.qt);
        const ty: Ty = switch (rep) {
            .int => |k| k.ty,
            .flt => |k| k,
            else => return l.no(x.expr, "an operand of this type"),
        };
        const kind: []const u8 = switch (ty) {
            .f32 => "f32",
            .f64 => "f64",
            .i64 => "i64",
            else => if (ty.isInt() and ty.size() <= 4) "i32" else return l.no(x.expr, "an operand of this type"),
        };
        const number = if (w.tied) |t| numbers[t] else blk: {
            locals.writer.print("{s}{s}", .{ if (next == 0) "" else " ", kind }) catch return error.OutOfMemory;
            next += 1;
            break :blk next - 1;
        };
        if (w.tied) |t| {
            const other = l.repOf(items[t].qt);
            const same = switch (other) {
                .int => |k| rep == .int and (k.ty.size() > 4) == (ty.size() > 4),
                .flt => |k| k == ty,
                else => false,
            };
            if (!same) return l.no(x.expr, "an input of another type than its output");
        }
        numbers[i] = number;
        op.* = .{ .name = it.name, .value = .{ .reg = try m.fmtText("@L{d}@", .{number}) } };
        if (out) {
            it.lval = try l.lval(x.expr);
            o.ret[i] = .{ .ty = ty, .loc = Loc.gp(@intCast(i)) };
            if (!w.both) continue;
        }
        const v = switch (if (out) try l.get(it.lval) else try l.expr(x.expr)) {
            .v => |v| if (rep == .int) try l.extended(v, signedInt(l, it.qt)) else v,
            else => return error.Unsupported,
        };
        args[pushed.items.len] = .{ v, Loc.gp(@intCast(pushed.items.len)) };
        try pushed.append(l.arena, number);
    }
    var k = pushed.items.len;
    while (k > 0) {
        k -= 1;
        before.writer.print("\tlocal.set @L{d}@\n", .{pushed.items[k]}) catch return error.OutOfMemory;
    }
    m.number += 1;
    var diag: sig_asm.Diag = .{};
    var room: usize = 4 * template.len + 1024;
    const text = while (true) {
        const buf = try l.arena.alloc(u8, room);
        break sig_asm.inline_asm.expand(template, ops, .{
            .target = m.asmTarget(),
            .style = .gcc,
            .unique = m.number,
        }, buf, &diag) catch |e| switch (e) {
            error.NoSpace => {
                if (room > 1 << 26) return error.Unsupported;
                room *= 4;
                continue;
            },
            else => return m.fail(node.tok(tree), "asm: {s}", .{diag.message()}),
        };
    };
    var after: std.Io.Writer.Allocating = .init(l.arena);
    for (0..outs) |i| after.writer.print("\tlocal.get @L{d}@\n", .{numbers[i]}) catch return error.OutOfMemory;
    const r = try l.blob(try std.fmt.allocPrint(l.arena, "{s}\n{s}{s}\n{s}", .{ locals.written(), before.written(), text, after.written() }), args[0..pushed.items.len], o);
    for (items[0..outs], 0..) |*it, i| _ = try l.set(it.lval, .{ .v = r[i] });
}

fn signedInt(l: *const Lower, qt: QualType) bool {
    return switch (l.repOf(qt)) {
        .int => |i| i.signed,
        else => false,
    };
}
fn regType(size: u32, vec: bool) Ty {
    if (vec) return if (size == 4) .f32 else if (size == 8) .f64 else .v2i64;
    return if (size <= 1) .i8 else if (size <= 2) .i16 else if (size <= 4) .i32 else .i64;
}

/// A constant operand, or null if it is none that fits.
fn value(l: *Lower, it: *const Item, w: *const Want) Error!?Operand.Value {
    if (l.intConst(it.node)) |x| {
        if (!l.isPure(it.node)) return null;
        return if (x >= w.lo and x <= w.hi and w.form.fits(x)) .{ .imm = x } else null;
    }
    if (l.repOf(it.qt) != .int or w.lo != std.math.minInt(i64) or w.form != .any) return null;
    // With a register to choose, only numbers: an address needs an instruction of its own.
    if (w.gp != 0) return null;
    const p = (try Data.address(l.m, it.node)) orelse return null;
    if (p.name) |name| return .{ .symbol = .{ .name = try l.m.quoted(name), .addend = p.off } };
    return .{ .imm = p.off };
}

/// The value as a register of its kind takes it.
fn bitsOf(l: *Lower, it: *const Item, v: Lower.Value, vec: bool) Error!V {
    const ty = regType(it.size, vec);
    switch (v) {
        .none => return error.Unsupported,
        .v => |x| {
            const from = l.f.typeOf(x);
            if (from.isSse() == vec) return x;
            if (from.size() < 4) return l.no(it.node, "this operand in a vector register");
            return l.conv(.bitcast, ty, from, x);
        },
        .at => |r| {
            if (it.size < 4 and vec) return l.no(it.node, "this operand in a vector register");
            if (!std.math.isPowerOfTwo(it.size)) return l.no(it.node, "an operand of this size");
            return l.load(ty, r, false);
        },
        .pair => |p| {
            if (!vec) return l.no(it.node, "a 128-bit integer in registers");
            const t = try l.temp(16, 16);
            try l.store(.i64, t, p[0], false);
            try l.store(.i64, Lower.at(t, 8), p[1], false);
            return l.load(.v2i64, t, false);
        },
    }
}
fn valueOf(l: *Lower, it: *const Item, ty: Ty, v: V) Error!Lower.Value {
    const rep = l.repOf(it.qt);
    switch (rep) {
        .int => |i| if (ty == i.ty) return .{ .v = v },
        .flt => |t| if (ty == t) return .{ .v = v },
        else => {},
    }
    // The same bytes under another name.
    const t = try l.temp(16, 16);
    try l.store(ty, t, v, false);
    return l.read(it.qt, t);
}
