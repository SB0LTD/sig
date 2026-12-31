//! A C function from Aro's typed tree to the optimizer's IR.
//!
//! Every variable starts as a stack slot; the optimizer makes values of those whose address
//! nobody takes. Integers of up to 64 bits, pointers, float and double are values; 128-bit
//! integers are two; everything else (records, arrays, vectors, complex numbers, long double)
//! is handled by its address.

const std = @import("std");
const aro = @import("aro");
const opt = @import("sig_opt");
const ir = opt.ir;
const cabi = opt.cabi;
const V = ir.V;
const B = ir.B;
const Ty = ir.Ty;
const Cc = ir.Cc;
const none = ir.none;
const Loc = ir.Loc;
const Tree = aro.Tree;
const Node = Tree.Node;
const TokenIndex = Tree.TokenIndex;
const QualType = aro.QualType;
const Module = @import("Module.sig");
const Data = @import("Data.sig");
const builtins = @import("builtins.sig");
const half16 = @import("half.sig");
const big_atomics = @import("big_atomics.sig");
const inline_asm = @import("inline_asm.sig");
const Inline = @import("Inline.sig");
const recipes = @import("recipes.sig");
const ubsan = @import("ubsan.sig");
const interrupts = @import("interrupts.sig");
const machine = @import("machine.sig");
const debug = @import("debug.sig");
const x86_64 = @import("x86_64_text.sig");
const aarch64 = @import("aarch64_text.sig");
const x86 = @import("x86_text.sig");
const risc = @import("risc_text.sig");
const arm = @import("arm_text.sig");
const more = @import("more_text.sig");
const z_text = @import("z_text.sig");
const m68k = @import("m68k_text.sig");
const avr = @import("avr_text.sig");
const m68k_long = opt.m68k_long;
const wasm = @import("wasm_text.sig");
const bpf = @import("bpf_text.sig");
const vectors = @import("x86_vectors.sig");
const inlining = @import("always_inline.sig");
pub const Error = Module.Error;

const Lower = @This();

m: *Module,
tree: *const Tree,
comp: *aro.Compilation,
/// For one function.
arena: std.mem.Allocator,
f: *ir.Func,
g: *Module.Global,
abi: cabi.Abi,
/// The integer an address is.
ptr: Ty = .i64,
ret_qt: QualType,
cur: B = 0,
loc: u32 = 0,
locs: std.ArrayList(Source) = .empty,
/// One more than the index in `locs` of the line the function begins at.
first_loc: u32 = 0,
/// For debuggers: the blocks of the function, of which the first is itself, the one that is being
/// made and the one that is being written, and where the code goes from one to another.
debug_scopes: std.ArrayList(debug.Scope) = .empty,
scope: u32 = 0,
written: u32 = 0,
marks: std.ArrayList(debug.Mark) = .empty,
/// Those of `ir.Func.vars`, once they are written.
points: std.ArrayList(debug.Point) = .empty,
names: std.ArrayList(debug.Name) = .empty,

locals: std.AutoHashMapUnmanaged(Node.Index, Local) = .empty,
/// Lengths of arrays of variable length, by the expression that gave them.
lengths: std.AutoHashMapUnmanaged(Node.Index, u32) = .empty,
labels: std.StringHashMapUnmanaged(B) = .empty,
body: Node.Index = undefined,
/// Labels whose address is taken, and the block that goes to one of them.
goto_block: B = none,
goto_slot: u32 = none,
break_: ?Exit = null,
continue_: ?Exit = null,
switch_: ?*Switch = null,
cleanups: std.ArrayList(Cleanup) = .empty,
scopes: std.ArrayList(Node.Index) = .empty,
/// What a compound assignment or `a ?: b` refers to by a node of its own.
assign_to: ?LVal = null,
cond_value: Value = .none,

ret: cabi.Pass = .{ .kind = .ignore },
ret_slot: u32 = none,
/// Of a variadic function.
va: Variadic = .{},
/// setjmp: values must be in memory when it returns again.
volatile_locals: bool = false,
dynamic: bool = false,
/// Registers that blobs and calls with another convention write.
touched_gp: u32 = 0,
touched_sse: u32 = 0,
/// Of a C++ function that an exception may leave or be caught in.
pads: ?*Pads = null,
/// WebAssembly: the blob that gives a landing pad of C++ its exception.
pad_symbol: u32 = none,
/// ARM: what its unwinder is told about the function. A function that says nothing would share what
/// is said of the one before it, so without tables the unwinder ends there.
ehabi: enum { none, ends, tables } = .none,
/// Windows on x86 and hidden pointers of System V there: bytes of arguments that `ret` takes off.
pops: u32 = 0,
/// `regparm` of the next call.
regs: u8 = 0,
/// This function is only for its callers, and the calls in it that are to be replaced.
inlined: bool = false,
/// The function is only made for `Inline.keep`, and never runs as it is.
keeping: bool = false,
inlines: std.ArrayList(inlining.Site) = .empty,
inlined_size: usize = 0,
trap_block: B = none,

/// -fsanitize=undefined: the checks of this function.
san: opt.ubsan.Options = .{},
/// What a report is about: the expression looked at last.
at_node: ?Node.Index = null,
/// The type of the arithmetic that is being done for an expression of the program; null: for
/// something else, which needs no checks.
site: ?QualType = null,

pub const SanType = QualType;
pub const Operand = struct { x: Value, rep: Rep };
pub const sanPlace = ubsan.place;
pub const sanType = ubsan.typeOf;

pub const Source = struct { file: aro.Source.Id, line: u32, scope: u32 = 0 };
/// What the printers note for the tables of the unwinder, which cpp.sig has written.
pub const Pads = struct {
    /// Lines behind `.cfi_startproc` or `.seh_proc`.
    head: []const u8,
    /// Of the calls an exception may leave: action and landing pad, in the order of the code.
    calls: std.ArrayList([2]u32) = .empty,
    /// What the labels of the function are called.
    number: u32 = 0,
    first: []const u8 = "",
    last: []const u8 = "",
    ctx: *anyopaque,
    table: *const fn (ctx: *anyopaque, pads: *const Pads) Module.Error!void,

    /// The label before a call, or behind it.
    pub fn mark(x: *Pads, m: *Module, number: u32, behind: bool) Module.Error!void {
        x.number = number;
        // Windows takes a return address with the end of a function behind it for one in there.
        if (behind and m.format == .coff) try m.print("\tnop\n", .{});
        try m.print("{s}G{c}{d}_{d}:\n", .{ if (m.format == .macho) "L" else ".L", @as(u8, if (behind) 'E' else 'B'), number, x.calls.items.len });
    }
};
const Exit = struct { block: B, depth: usize };
pub const Local = union(enum) {
    /// In a slot that is larger, at the first address in it that is a multiple of `alignment`.
    aligned: struct { slot: u32, alignment: u32 },
    slot: u32,
    /// The slot holds its address.
    pointer: u32,
    /// Where the caller put it, from the frame pointer.
    caller: i64,
};
const Cleanup = struct {
    scope: Node.Index,
    tok: TokenIndex,
    what: union(enum) {
        call: struct { variable: Node.Index, function: Node.Index },
        /// The stack pointer to go back to.
        stack: u32,
    },
};
/// `stack`: the first unnamed argument, from where the arguments on the stack begin. Negative where
/// the registers are saved right below them.
const Variadic = struct { on: bool = false, gp: u32 = 0, sse: u32 = 0, stack: i64 = 0, area: u32 = none };

pub const Int = struct { ty: Ty, bits: u16, signed: bool };
/// IEEE binary16, or the upper half of a `float`.
pub const Half = enum { ieee, brain };
pub const Rep = union(enum) {
    none,
    int: Int,
    /// 65 to 128 bits.
    wide: Int,
    flt: Ty,
    x87,
    /// IEEE binary128
    quad,
    /// _Float16 and the like, in 16 bits of a general register: see half.sig.
    half: Half,
    mem,

    pub fn isMem(r: Rep) bool {
        return switch (r) {
            .x87, .quad, .mem => true,
            else => false,
        };
    }
};
pub const Ref = struct {
    p: V,
    off: i64 = 0,
    /// What the place is a multiple of where that is less than its type wants, or than a word; 0: enough.
    loose: u8 = 0,
};
pub const Value = union(enum) {
    none,
    v: V,
    pair: [2]V,
    at: Ref,
};
pub const LVal = struct {
    ref: Ref,
    qt: QualType,
    bits: ?Bits = null,

    /// `unit`: the integer around the field at ref; .void: it needs single bytes, and `shift` are
    /// the bits in front of it, which with the high byte first are the highest ones of a byte.
    const Bits = struct { shift: u32, width: u32, unit: Ty };
};

const u64_int: Int = .{ .ty = .i64, .bits = 64, .signed = false };
const i32_rep: Rep = .{ .int = .{ .ty = .i32, .bits = 32, .signed = true } };
const byte_rep: Rep = .{ .int = .{ .ty = .i8, .bits = 8, .signed = false } };
const i64_rep: Rep = .{ .int = .{ .ty = .i64, .bits = 64, .signed = true } };
pub const u64_rep: Rep = .{ .int = u64_int };
const f32_rep: Rep = .{ .flt = .f32 };

/// `size_t`.
pub fn ptrInt(l: *const Lower) Int {
    return .{ .ty = l.ptr, .bits = @intCast(l.ptr.bits()), .signed = false };
}
pub fn ptrRep(l: *const Lower) Rep {
    return .{ .int = l.ptrInt() };
}
/// `ptrdiff_t`.
pub fn ptrDiff(l: *const Lower) Int {
    return .{ .ty = l.ptr, .bits = @intCast(l.ptr.bits()), .signed = true };
}
pub fn word(l: *const Lower) u32 {
    return l.ptr.size();
}
/// Memory has the highest byte of a number first.
pub fn isBig(l: *const Lower) bool {
    return l.m.arch.isBig();
}
/// C's `int`.
pub fn intRep(l: *const Lower) Rep {
    const ty = machine.int(l.m.arch);
    return .{ .int = .{ .ty = ty, .bits = @intCast(ty.bits()), .signed = true } };
}
/// The first register for arguments, and the one of the result; on x86 eax.
pub fn reg(l: *const Lower, k: u32) u32 {
    return Loc.gp(machine.first(l.m.arch) + k);
}

// A whole function.

pub fn function(m: *Module, g: *Module.Global) Error!void {
    const text = m.out.writer.end;
    const files = m.files.count();
    // A first guess from the number of its tokens; doubled until it fits.
    const body = m.bodyTokens(g.def.?);
    var insts: u32 = @max(4000, @as(u32, @min(body[1] - body[0], 1 << 20)) * 8);
    var full = m.o.optimize;
    // For debuggers variables stay in memory. AVR has no way to reach that many.
    var keep = m.o.debug_types and !full and m.arch != .avr;
    m.why = null;
    while (true) {
        const size = @as(usize, insts) * 260 + (1 << 16);
        if (m.mem.len < size) {
            m.gpa.free(m.mem);
            m.mem = &.{};
            m.mem = try m.gpa.alignedAlloc(u8, .@"16", size);
        }
        attempt(m, g, insts, full, keep, false) catch |e| switch (e) {
            error.NoSpace => {
                undo(m, text, files);
                if (insts >= 1 << 24) return m.fail(g.tok, "'{s}' is too large to compile", .{g.name});
                insts *= 2;
                continue;
            },
            error.Unsupported => {
                undo(m, text, files);
                if (keep) {
                    keep = false;
                    m.why = null;
                    continue;
                }
                if (!full) return if (m.why) |x|
                    m.fail(g.tok, "not supported on this processor, in '{s}': {s}", .{ g.name, x })
                else
                    m.fail(g.tok, "the code generator cannot compile '{s}' yet", .{g.name});
                // An optimization led to something the last step cannot write.
                full = false;
                continue;
            },
            else => |x| return x,
        };
        return;
    }
}

fn undo(m: *Module, text: usize, files: usize) void {
    m.out.writer.end = text;
    m.files.shrinkRetainingCapacity(files);
}

/// Lowers `g` for `Inline.keep`.
pub fn keepFunction(m: *Module, g: *Module.Global, insts: u32) Error!void {
    _ = try Inline.memory(m, @as(usize, insts) * 260 + (1 << 16));
    return attempt(m, g, insts, true, false, true);
}

/// `keep`: variables stay in memory. `keeping`: nothing is written, `Inline.keep` gets the function as it is built.
fn attempt(m: *Module, g: *Module.Global, insts: u32, full: bool, keep: bool, keeping: bool) Error!void {
    const later = m.inl.later;
    m.inl.later = full and !g.naked;
    defer m.inl.later = later;
    var arena_state: std.heap.ArenaAllocator = .init(m.gpa);
    defer arena_state.deinit();
    const nsyms = m.syms.items.len;
    const node = g.def.?.get(m.tree).function;
    const fn_ty = node.qt.get(m.comp, .func).?;
    // One that is only looked at is made in the middle of its caller, which may have features of its own.
    const features = m.features;
    const outer = m.x86;
    defer {
        m.features = features;
        m.x86 = outer;
    }
    const own = g.x86 orelse m.x86_all;
    if (own.bits != outer.bits) {
        m.x86 = own;
        m.features = own.generator();
    }

    var s: ir.Scratch = .{ .mem = if (keeping) m.inl.mem else m.mem };
    var f: ir.Func = try .init(&s, .{ .insts = insts, .blocks = insts / 4, .extra = insts, .slots = insts / 4 });
    var l: Lower = .{
        .m = m,
        .tree = m.tree,
        .comp = m.comp,
        .arena = arena_state.allocator(),
        .f = &f,
        .g = g,
        .abi = try abiOf(m, fn_ty, g.tok),
        .ptr = .int(machine.word(m.arch)),
        .ret_qt = fn_ty.return_type,
        .body = node.body.?,
        .volatile_locals = callsTwice(m, g),
        .keeping = keeping,
        .ehabi = if (!machine.isArm32(m.arch)) .none else if (m.o.unwind_asked) .tables else .ends,
        .san = ubsan.options(m, g),
    };
    f.ptr = l.ptr;
    f.apart = false;
    f.big = m.arch.isBig();
    var halves_: ir.Halves = .{};
    // WebAssembly has numbers of 64 bits whatever its addresses have.
    if (l.ptr == .i32 and !machine.isWasm(m.arch)) {
        halves_ = try machine.halvesOf(m);
        f.halves = &halves_;
    }
    l.cur = try f.newBlock();
    if (l.volatile_locals and machine.isWasm(m.arch)) return m.fail(g.tok, "not supported yet: setjmp and other functions that return twice, which on WebAssembly need its exceptions, in '{s}'", .{g.name});
    if (g.naked) return l.nakedFunction();
    if (m.o.debug_lines) {
        try l.debug_scopes.append(l.arena, .{});
        try l.mark(g.def.?);
        l.first_loc = l.loc;
    }
    try l.parameters(fn_ty);
    try l.finish(node.body.?);
    const last = if (l.dynamic and machine.base(m.arch) != null) try l.endStacks() else none;
    var canary: ir.Canary = undefined;
    if (m.protect) |*x| if (!g.unprotected) {
        canary = try x.canary(m);
        canary.dynamic = l.dynamic;
        canary.last = last;
        f.canary = &canary;
    };

    // Copies of a function do not name its variables.
    if (m.o.debug_types and !keeping) {
        // Printers that know nothing of points would not say where these places begin.
        f.vars.wanted = m.arch == .x86_64 or m.arch == .aarch64;
        for (l.names.items) |*x| switch (l.locals.get(x.node) orelse continue) {
            .slot, .pointer => |k| f.slots[k].name = 1,
            // Where an aligned one begins is known when the program runs only.
            .caller, .aligned => {},
        };
    }
    var threads: ir.Threads = undefined;
    const calls = if (m.o.tsan or m.o.coverage.places()) try l.outside() else null;
    if (m.o.tsan) {
        const x = &calls.?;
        threads = try opt.sanitize.libraryOf(m, &x.out, x.numbers, x.ret, machine.extends(m.arch));
        threads.accesses = !g.no_tsan;
        f.threads = &threads;
    }
    // There a division costs what everything costs.
    f.cheap_div = m.arch.isBpf();
    if (keeping) {
        // Its variables count in the frame they end up in, and the caller announces what it does.
        f.canary = null;
        f.threads = null;
        return Inline.keep(&l, g, &s);
    }
    // Where setjmp returns twice every variable has to be in memory, those of a copy too.
    if (full and !l.volatile_locals) try Inline.run(&l, g, &s);
    if (full) {
        if (vectors.on(&l)) try opt.x86_lower.elements(&f, &s, m.x86, m.arch == .x86_64);
        const simd = m.wasm.simd;
        const x86_or_arm = m.arch == .x86_64 or m.arch == .aarch64;
        try opt.optimize(&f, &s, .{
            .bytes = if (m.o.small or m.o.general_only or !m.o.vectorize or !(x86_or_arm or simd)) 0 else if (m.features.avx2) 32 else 16,
            .mul32 = !m.o.general_only and (m.arch == .aarch64 or m.features.sse41 or simd),
            .small = !m.o.general_only and (m.arch == .aarch64 or m.features.avx2 or simd),
            .tables = machine.isWasm(m.arch) or
                // A jump through one needs `endbr64` at every place it goes to.
                (x86_or_arm and m.o.jump_tables and !(m.arch == .x86_64 and m.o.branches.landing)),
            .masks = !m.o.general_only and (simd or x86_or_arm),
            .cmp64 = simd or m.arch == .aarch64 or m.features.sse42,
            .unaligned = x86_or_arm and !m.o.strict_align,
            .widen = x86_or_arm,
            .dot = m.arch == .x86_64 and !m.o.general_only,
            .off = m.o.off,
        });
        try Inline.needLeft(m, &f);
    } else {
        try opt.cfg.analyze(&f, &s);
        if (opt.cfg.tidy(&f)) try opt.cfg.analyze(&f, &s);
        if (!keep) try opt.mem2reg.run(&f, &s);
        _ = try opt.simplify.dce(&f, &s);
        if (m.o.tsan) _ = try opt.sanitize.run(&f, &s, &threads);
        if (f.canary) |c| _ = try opt.protect.run(&f, &s, c);
    }
    const nranges = m.ranges.items.len;
    if (!g.no_coverage and m.o.coverage.places() and try opt.coverage.run(&l, &s, m.o.coverage, .{ .macho = m.format == .macho, .sigil = m.sigil() }, &calls.?.out) != 0) m.counted = true;
    const entry = try interrupts.before(m, g, fn_ty);
    const was_static = g.static;
    // Only what is put behind it knows the function.
    if (entry != null) g.static = true;
    defer if (entry) |name| {
        g.static = was_static;
        g.link = name;
    };
    switch (m.arch) {
        .x86_64 => try x86_64.write(&l, &s),
        .aarch64 => try aarch64.write(&l, &s),
        .x86 => try x86.write(&l, &s),
        .riscv64, .riscv32, .loongarch64 => try risc.write(&l, &s),
        .arm, .thumb => try arm.write(&l, &s),
        .mips, .mipsel, .mips64, .mips64el, .powerpc, .powerpc64, .powerpc64le => try more.write(&l, &s),
        .s390x, .sparc64, .sparc => try z_text.write(&l, &s),
        .m68k => try m68k.write(&l, &s),
        .avr => try avr.write(&l, &s),
        .wasm32, .wasm64 => try wasm.write(&l, &s),
        .bpfel, .bpfeb => try bpf.write(&l, &s),
        else => unreachable, // `missing` in cfront.sig refused it
    }
    if (entry) |name| {
        g.static = was_static;
        g.link = name;
        try interrupts.after(m, g, fn_ty);
    }
    try m.constructors(g);
    if (m.debug) |*d| if (m.ranges.items.len != nranges) try d.function(&l);
    // Blobs are of one function only.
    var i = m.syms.items.len;
    while (i > nsyms) {
        i -= 1;
        if (m.syms.items[i].kind == .blob and !m.syms.items[i].keep) m.syms.items[i].text = "";
    }
}

/// The code of the body, with every block closed.
pub fn finish(l: *Lower, body: Node.Index) Error!void {
    try l.stmt(body);
    // Only a block that nothing reaches can be open now: the parser ends every body with a return.
    _ = try l.add(.{ .op = .unreach });
    if (l.trap_block != none) {
        l.cur = l.trap_block;
        _ = try l.add(.{ .op = .trap });
    }
    try l.finishGotos();
    try l.closeBlocks();
    try inlining.expand(l);
}

/// How the libraries of sanitizers are called.
fn outside(l: *Lower) Error!opt.coverage.Calls {
    const c = machine.clobbers(l.m.arch, l.m.abi);
    return opt.coverage.callsOf(l, l.newState(l.m.abi, false), c.gp, c.sse);
}

/// An empty block that is not reached still needs an end.
fn closeBlocks(l: *Lower) Error!void {
    for (0..l.f.nb) |b| {
        const t = l.f.blocks[b].last;
        if (t != none and l.f.insts[t].op.isTerm()) continue;
        l.cur = @intCast(b);
        _ = try l.add(.{ .op = .unreach });
    }
}

/// `alloca` moved the stack pointer: every return puts it back first.
fn endStacks(l: *Lower) Error!u32 {
    const sym = try l.m.blob(machine.endStack(l.m.arch));
    for (0..l.f.nb) |b| {
        const t = l.f.blocks[b].last;
        if (t == none or l.f.insts[t].op != .ret) continue;
        const info = try l.f.newExtra(ir.Call.words);
        l.f.extra[info..][0..ir.Call.words].* = .{ 0, 0, none, none, 0, 0, 0, 0 };
        _ = try l.f.before(t, .{ .op = .call, .aux = sym, .info = info, .loc = l.f.insts[t].loc });
    }
    return sym;
}

/// `setjmp` and its like return twice: found by name, as compilers do, or by attribute.
pub fn callsTwice(m: *Module, g: *const Module.Global) bool {
    const names = [_][]const u8{ "setjmp", "_setjmp", "sigsetjmp", "__sigsetjmp", "_setjmpex", "__intrinsic_setjmp", "__intrinsic_setjmpex", "__builtin_setjmp", "savectx", "getcontext", "vfork" };
    const body = m.bodyTokens(g.def.?);
    const ids = m.tree.tokens.items(.id);
    for (body[0]..body[1]) |t| {
        if (ids[t] != .identifier) continue;
        const name = m.tree.tokSlice(@intCast(t));
        for (names) |x| if (std.mem.eql(u8, x, name)) return true;
        if (m.globals.get(name)) |x| if (x.returns_twice) return true;
    }
    return false;
}

/// x86: how many words of arguments are in registers besides what the convention says.
fn regparm(ty: aro.Type.Func) u8 {
    if (ty.kind == .variadic) return 0;
    return switch (ty.cc) {
        .regparm1 => 1,
        .regparm2 => 2,
        .regparm3 => 3,
        else => 0,
    };
}
pub fn abiOf(m: *Module, ty: aro.Type.Func, tok: TokenIndex) Error!cabi.Abi {
    return switch (ty.cc) {
        .default, .cdecl, .regparm1, .regparm2, .regparm3 => m.abi,
        // `with` changes nothing on processors with one convention.
        .stdcall => m.abi.with(if (ty.kind == .variadic) .cdecl else .stdcall),
        .fastcall => m.abi.with(if (ty.kind == .variadic) .cdecl else .fastcall),
        .thiscall => m.abi.with(if (ty.kind == .variadic) .cdecl else .thiscall),
        .ms_abi => if (m.arch == .x86_64) .win64 else m.abi,
        .sysv_abi => if (m.arch == .x86_64) .sysv else m.abi,
        .arm_aapcs => if (machine.isArm32(m.arch)) .aapcs else m.abi,
        .arm_aapcs_vfp => if (!machine.isArm32(m.arch))
            m.abi
        else if (m.arm.fpu != .none)
            .aapcs_vfp
        else
            m.fail(tok, "the calling convention '{t}' needs registers for floats", .{ty.cc}),
        else => m.fail(tok, "the calling convention '{t}' is not supported", .{ty.cc}),
    };
}

/// Nothing but the instructions of its `asm` statements.
fn nakedFunction(l: *Lower) Error!void {
    var out: std.ArrayList(u8) = .empty;
    const own_text = l.m.marks();
    const list = l.body.get(l.tree).compound_stmt.body;
    for (list) |n| switch (n.get(l.tree)) {
        .asm_stmt => |a| {
            const t = try inline_asm.naked(l, n, a);
            try out.print(l.arena, "{s}{s}\n{s}", .{ own_text[0], t, own_text[1] });
        },
        .return_stmt => |r| if (r.operand != .implicit and r.operand != .none) return l.no(n, "statements in a naked function"),
        .null_stmt, .static_assert, .empty_decl => {},
        else => return l.no(n, "statements in a naked function"),
    };
    const m = l.m;
    const name = try m.quoted(l.g.link);
    try m.section(l.g.section orelse "", .text, m.o.function_sections, l.g.link);
    try m.linkage(l.g, name);
    try m.alignTo(if (machine.isX86(m.arch)) 16 else 4);
    if (m.format == .elf) try m.print("\t.type {s},{c}function\n", .{ name, m.sigil() });
    try m.print("{s}:\n", .{name});
    const own = machine.isWasm(m.arch);
    if (own) {
        try declared(m, l.g, true);
        const x = m.signatures.getPtr(name).?;
        x.here = true;
        try wasm.functype(m, name, x);
    }
    try m.print("{s}{s}", .{ out.items, if (own) "\tend_function\n" else "" });
    if (m.format == .elf) try m.print("\t.size {s}, .-{s}\n", .{ name, name });
}

pub fn no(l: *Lower, node: Node.Index, what: []const u8) Error {
    return l.m.fail(node.tok(l.tree), "not supported yet: {s}", .{what});
}

// Instructions.

pub fn add(l: *Lower, inst: ir.Inst) Error!V {
    var i = inst;
    i.loc = l.loc;
    if (i.op == .param) {
        // All of them stand first.
        const v = try l.f.make(i);
        var x = l.f.blocks[0].first;
        while (x != none and l.f.insts[x].op == .param) x = l.f.insts[x].next;
        if (x == none) l.f.linkLast(0, v) else l.f.linkBefore(x, v);
        return v;
    }
    return l.f.append(l.cur, i);
}
pub fn con(l: *Lower, ty: Ty, x: i64) Error!V {
    return l.add(.{ .op = .iconst, .ty = ty, .imm = ir.signExtend(x, ty.bits()) });
}
pub fn bin(l: *Lower, op: ir.Op, ty: Ty, a: V, b: V) Error!V {
    return l.add(.{ .op = op, .ty = ty, .a = a, .b = b });
}
/// With a constant on the right.
pub fn binc(l: *Lower, op: ir.Op, ty: Ty, a: V, x: i64) Error!V {
    // Larger numbers are no operands of instructions.
    if (ty == .i64 and std.math.cast(i32, x) == null) return l.bin(op, ty, a, try l.con(ty, x));
    return l.add(.{ .op = op, .ty = ty, .a = a, .imm = ir.signExtend(x, ty.bits()) });
}
pub fn un(l: *Lower, op: ir.Op, ty: Ty, a: V) Error!V {
    return l.add(.{ .op = op, .ty = ty, .a = a });
}
pub fn conv(l: *Lower, op: ir.Op, ty: Ty, from: Ty, a: V) Error!V {
    return l.add(.{ .op = op, .ty = ty, .from = from, .a = a });
}
pub fn cmp(l: *Lower, cc: Cc, ty: Ty, a: V, b: V) Error!V {
    return l.add(.{ .op = if (ty.isFloat()) .fcmp else .icmp, .cc = cc, .ty = ty, .a = a, .b = b });
}
pub fn cmpc(l: *Lower, cc: Cc, ty: Ty, a: V, x: i64) Error!V {
    if (ty == .i64 and std.math.cast(i32, x) == null) return l.cmp(cc, ty, a, try l.con(ty, x));
    return l.add(.{ .op = .icmp, .cc = cc, .ty = ty, .a = a, .imm = ir.signExtend(x, ty.bits()) });
}
pub fn sel(l: *Lower, ty: Ty, c: V, x: V, y: V) Error!V {
    return l.add(.{ .op = .select, .ty = ty, .a = c, .b = x, .c = y });
}

pub fn newBlock(l: *Lower) Error!B {
    return l.f.newBlock();
}
/// Ends the block; what follows is reached only by a label.
pub fn goto(l: *Lower, b: B) Error!void {
    _ = try l.add(.{ .op = .br });
    l.f.blocks[l.cur].succ = .{ b, none };
    l.cur = try l.newBlock();
}
/// Goes on in `b`.
pub fn enter(l: *Lower, b: B) Error!void {
    _ = try l.add(.{ .op = .br });
    l.f.blocks[l.cur].succ = .{ b, none };
    l.cur = b;
}
/// `hint`: 1 if `t` is rare, 2 if it is usual.
pub fn branch(l: *Lower, c: V, t: B, e: B, hint: u8) Error!void {
    if (t == e) {
        _ = try l.add(.{ .op = .br });
        l.f.blocks[l.cur].succ = .{ t, none };
    } else {
        _ = try l.add(.{ .op = .cbr, .a = c });
        l.f.blocks[l.cur].succ = .{ t, e };
        l.f.blocks[l.cur].hint = hint;
    }
}
pub fn stop(l: *Lower, op: ir.Op) Error!void {
    _ = try l.add(.{ .op = op });
    l.cur = try l.newBlock();
}

/// For -fsanitize-trap=undefined: stops the program when `c` holds.
pub fn check(l: *Lower, c: V) Error!void {
    if (l.trap_block == none) l.trap_block = try l.newBlock();
    const ok = try l.newBlock();
    try l.branch(c, l.trap_block, ok, 1);
    l.cur = ok;
}

// Memory.

pub fn newSlot(l: *Lower, size: u64, alignment: u32) Error!u32 {
    const n = std.math.cast(u32, @max(1, size)) orelse return error.Unsupported;
    if (n >= 1 << 30) return error.Unsupported;
    // Where the stack itself has less, nothing in here needs more.
    const most = machine.stackAlign(l.m.arch);
    return l.f.newSlot(n, std.math.log2_int(u32, if (alignment <= 16) @min(alignment, most) else @min(alignment, 128)));
}
/// For an object that says itself what its address is a multiple of.
fn objectSlot(l: *Lower, size: u64, alignment: u32) Error!u32 {
    const s = try l.newSlot(size, alignment);
    if (alignment <= machine.stackAlign(l.m.arch) or alignment > 16) return s;
    l.f.slots[s].log2_align = @intCast(std.math.log2_int(u32, alignment));
    return s;
}
/// For the stack protector: what of this type a program may run over the end of.
fn marked(l: *Lower, slot: u32, qt: QualType) u32 {
    if (l.m.protect) |*x| l.f.slots[slot].holds = holds(l.comp, x, qt);
    return slot;
}
fn holds(comp: *const aro.Compilation, x: *const opt.protect.Source, qt: QualType) opt.protect.Holds {
    return switch (qt.base(comp).type) {
        .array => |a| x.array(qt.sizeofOrNull(comp) orelse 0, switch (a.elem.base(comp).type) {
            .int => |i| i == .char or i == .schar or i == .uchar,
            else => false,
        }),
        .@"struct", .@"union" => |r| {
            var all: opt.protect.Holds = .value;
            for (r.fields) |f| all = opt.protect.worse(all, holds(comp, x, f.qt));
            return all;
        },
        else => .value,
    };
}
pub fn slotRef(l: *Lower, slot: u32) Error!Ref {
    return .{ .p = try l.add(.{ .op = .slot, .ty = l.ptr, .aux = slot }) };
}
pub fn temp(l: *Lower, size: u64, alignment: u32) Error!Ref {
    return l.slotRef(try l.newSlot(size, @max(8, alignment)));
}
pub fn tempFor(l: *Lower, qt: QualType) Error!Ref {
    return l.slotRef(l.marked(try l.newSlot(qt.sizeof(l.comp), @max(8, @min(16, qt.alignof(l.comp)))), qt));
}
pub fn at(r: Ref, off: i64) Ref {
    return .{ .p = r.p, .off = r.off + off, .loose = r.loose };
}
pub fn addr(l: *Lower, r: Ref) Error!V {
    if (r.off == 0) return r.p;
    return l.binc(.add, l.ptr, r.p, r.off);
}
pub fn load(l: *Lower, ty: Ty, r: Ref, vol: bool) Error!V {
    // Offsets of more than 2 GB fit no instruction.
    const p = if (r.off == @as(i32, @truncate(r.off))) r else Ref{ .p = try l.bin(.add, l.ptr, r.p, try l.con(l.ptr, r.off)), .loose = r.loose };
    if (l.pieces(ty, p)) |n| {
        const t: Ty = .int(ty.size());
        if (n == t.size()) return l.conv(.bitcast, ty, t, try l.load(t, .{ .p = p.p, .off = p.off }, vol));
        var x = try l.con(t, 0);
        var k: u32 = 0;
        while (k < t.size()) : (k += n) {
            const y = try l.conv(.zext, t, .int(n), try l.load(.int(n), .{ .p = p.p, .off = p.off + k }, vol));
            const up = if (l.isBig()) t.size() - n - k else k;
            const z = if (up == 0) y else try l.binc(.shl, t, y, 8 * up);
            x = if (k == 0) z else try l.bin(.@"or", t, x, z);
        }
        return if (ty == t) x else l.conv(.bitcast, ty, t, x);
    }
    return l.add(.{ .op = .load, .ty = ty, .a = p.p, .imm = p.off, .flags = .{ .@"volatile" = vol or l.volatile_locals } });
}
pub fn store(l: *Lower, ty: Ty, r: Ref, x: V, vol: bool) Error!void {
    const p = if (r.off == @as(i32, @truncate(r.off))) r else Ref{ .p = try l.bin(.add, l.ptr, r.p, try l.con(l.ptr, r.off)), .loose = r.loose };
    if (l.pieces(ty, p)) |n| {
        const t: Ty = .int(ty.size());
        const y = if (ty == t) x else try l.conv(.bitcast, t, ty, x);
        if (n == t.size()) return l.store(t, .{ .p = p.p, .off = p.off }, y, vol);
        var k: u32 = 0;
        while (k < t.size()) : (k += n) {
            const up = if (l.isBig()) t.size() - n - k else k;
            const z = if (up == 0) y else try l.binc(.shr, t, y, 8 * up);
            try l.store(.int(n), .{ .p = p.p, .off = p.off + k }, try l.conv(.trunc, .int(n), t, z), vol);
        }
        return;
    }
    _ = try l.add(.{ .op = .store, .ty = ty, .a = p.p, .imm = p.off, .c = x, .flags = .{ .@"volatile" = vol or l.volatile_locals } });
}
/// How many bytes at once an access of this type may take at `r`, if not all as they are: where
/// every access has to be aligned, and for the floats of ARM, whose registers cannot be loaded
/// from a place that is no multiple of 4 (then as many as an integer has).
fn pieces(l: *const Lower, ty: Ty, r: Ref) ?u32 {
    if (r.loose == 0 or ty.isVec() or ty.size() <= r.loose) return null;
    if (l.m.o.strict_align) return r.loose;
    if (machine.isArm32(l.m.arch) and ty.isFloat() and r.loose < 4) return ty.size();
    return null;
}
/// The place of an object of this type, which may not say where words can be.
fn placed(l: *const Lower, qt: QualType, r: Ref) Ref {
    if (!l.m.o.strict_align and !machine.isArm32(l.m.arch)) return r;
    // An incomplete type has no objects.
    const size = qt.sizeofOrNull(l.comp) orelse return r;
    const n = qt.alignof(l.comp);
    var x = r;
    if (n < @min(8, size) and (r.loose == 0 or r.loose > n)) x.loose = @intCast(n);
    return x;
}

/// Eight bytes are one access.
fn hasEights(l: *const Lower) bool {
    return l.ptr == .i64 or machine.isWasm(l.m.arch);
}
fn copyFar(l: *Lower, to: Ref, from: Ref, size: u64) Error!void {
    _ = try l.callNamed("memcpy", .none, &.{ .{ .v = try l.addr(to) }, .{ .v = try l.addr(from) }, .{ .v = try l.con(l.ptr, @intCast(size)) } }, &.{ l.ptrRep(), l.ptrRep(), l.ptrRep() });
}
/// The kernel has no function that copies or fills memory: up to this size it is done in place.
pub const most_in_place = 1024;
pub fn copy(l: *Lower, to: Ref, from: Ref, size: u64) Error!void {
    if (size > 64) return if (l.m.isKernel()) l.copyParts(to, from, size, 64) else l.copyFar(to, from, size);
    // All reads first: the two may be the same object.
    var vals: [20]struct { ty: Ty, off: i64, v: V } = undefined;
    var n: usize = 0;
    var off: u64 = 0;
    const most: u64 = if (l.m.o.strict_align) @min(@as(u64, if (to.loose == 0) 8 else to.loose), @as(u64, if (from.loose == 0) 8 else from.loose)) else 8;
    if (size > 20 * most) return if (l.m.isKernel()) l.copyParts(to, from, size, 16 * most) else l.copyFar(to, from, size);
    while (off < size) : (n += 1) {
        const left = @min(size - off, most);
        const w: u32 = if (left >= 8 and l.hasEights()) 8 else if (left >= 4) 4 else if (left >= 2) 2 else 1;
        vals[n] = .{ .ty = .int(w), .off = @intCast(off), .v = try l.load(.int(w), at(from, @intCast(off)), false) };
        off += w;
    }
    for (vals[0..n]) |x| try l.store(x.ty, at(to, x.off), x.v, false);
}
/// The type that moves a vector of 8 or 16 bytes as a whole, or each one of a record or an array of
/// nothing else. Only what is read as it was written can stay in a register. An x86 has a way of its
/// own: x86_vectors.sig.
pub fn vectorWord(l: *const Lower, qt: QualType) ?Ty {
    if (l.m.o.general_only or (l.m.arch != .aarch64 and !l.m.wasm.simd and !l.m.arm.neon)) return null;
    switch (qt.base(l.comp).type) {
        .vector => return switch (qt.sizeofOrNull(l.comp) orelse 0) {
            8 => .f64,
            16 => .v16i8,
            else => null,
        },
        .array => |a| return l.vectorWord(a.elem),
        .@"struct" => |x| {
            var t: ?Ty = null;
            for (x.fields) |f| {
                const own = l.vectorWord(f.qt) orelse return null;
                if (own != (t orelse own)) return null;
                t = own;
            }
            return t;
        },
        else => return null,
    }
}
pub fn copyObject(l: *Lower, to: Ref, from: Ref, qt: QualType) Error!void {
    const size = qt.sizeof(l.comp);
    if (!try l.moveVectors(to, from, qt, size)) try l.copy(to, from, size);
}
/// `copyObject` of what consists of vectors. False: words will do.
fn moveVectors(l: *Lower, to: Ref, from: Ref, qt: QualType, size: u64) Error!bool {
    const vol = qt.@"volatile";
    if (try vectors.copy(l, qt, to, from, size, vol)) return true;
    if (size > 64 or (l.m.o.strict_align and (to.loose != 0 or from.loose != 0))) return false;
    const t = l.vectorWord(qt) orelse return false;
    var vals: [8]V = undefined;
    const n: usize = @intCast(size / t.size());
    for (vals[0..n], 0..) |*v, i| v.* = try l.load(t, at(from, @intCast(i * t.size())), false);
    for (vals[0..n], 0..) |v, i| try l.store(t, at(to, @intCast(i * t.size())), v, vol);
    return true;
}
fn clearObject(l: *Lower, to: Ref, qt: QualType) Error!void {
    const size = qt.sizeof(l.comp);
    if (try vectors.clear(l, qt, to, size)) return;
    const t = (if (size <= 64) l.vectorWord(qt) else null) orelse return l.clear(to, size);
    const zero = try l.add(.{ .op = .iconst, .ty = t });
    var off: u32 = 0;
    while (off < size) : (off += t.size()) try l.store(t, at(to, off), zero, false);
}
/// One part after the other. The two are the same object, or have nothing in common.
fn copyParts(l: *Lower, to: Ref, from: Ref, size: u64, part: u64) Error!void {
    if (size > most_in_place) return l.m.fail(l.g.tok, "not supported for the kernel: a copy of {d} bytes at once (at most {d})", .{ size, most_in_place });
    var off: u64 = 0;
    while (off < size) : (off += part) try l.copy(at(to, @intCast(off)), at(from, @intCast(off)), @min(part, size - off));
}
pub fn clear(l: *Lower, to: Ref, size: u64) Error!void {
    if (l.m.isKernel() and size > most_in_place) return l.m.fail(l.g.tok, "not supported for the kernel: clearing {d} bytes at once (at most {d})", .{ size, most_in_place });
    if (size > 128 and !l.m.isKernel()) {
        _ = try l.callNamed("memset", .none, &.{ .{ .v = try l.addr(to) }, .{ .v = try l.con(machine.int(l.m.arch), 0) }, .{ .v = try l.con(l.ptr, @intCast(size)) } }, &.{ l.ptrRep(), l.intRep(), l.ptrRep() });
        return;
    }
    var off: u64 = 0;
    while (off < size) {
        const left = size - off;
        const w: u32 = if (left >= 8 and l.hasEights()) 8 else if (left >= 4) 4 else if (left >= 2) 2 else 1;
        try l.store(.int(w), at(to, @intCast(off)), try l.con(.int(w), 0), false);
        off += w;
    }
}

// Types.

pub fn bare(l: *const Lower, qt: QualType) QualType {
    return if (qt.get(l.comp, .atomic)) |x| x else qt;
}

pub fn repOf(l: *const Lower, qt: QualType) Rep {
    const comp = l.comp;
    return switch (qt.base(comp).type) {
        .void => .none,
        .bool => .{ .int = .{ .ty = .i8, .bits = 8, .signed = false } },
        .nullptr_t, .pointer, .block, .func => l.ptrRep(),
        .int => |x| l.tight(qt, ofBits(x.bits(comp), qt.signedness(comp) == .signed)),
        .bit_int => |x| l.tight(qt, ofBits(x.bits, x.signedness == .signed)),
        .float => |x| switch (x.bits(comp)) {
            16 => .{ .half = if (x == .bf16) .brain else .ieee },
            32 => .{ .flt = .f32 },
            64 => .{ .flt = .f64 },
            80 => .x87,
            128 => if (x == .long_double and comp.target.cTypeBitSize(.longdouble) == 80) .x87 else .quad,
            else => .mem,
        },
        .@"enum" => |x| if (x.tag) |t| l.repOf(t) else l.intRep(),
        .atomic => |x| l.repOf(x),
        else => .mem,
    };
}
/// Where numbers have no gaps behind them, one of three bytes is no value of a register: it may only
/// be moved around.
fn tight(l: *const Lower, qt: QualType, r: Rep) Rep {
    if (l.m.arch != .avr and l.m.arch != .m68k) return r;
    const size: u32 = switch (r) {
        .int => |i| i.ty.size(),
        .wide => 16,
        else => return r,
    };
    return if ((qt.sizeofOrNull(l.comp) orelse size) == size) r else .mem;
}
fn ofBits(bits: u16, signed: bool) Rep {
    if (bits > 128) return .mem;
    const n: Int = .{ .ty = if (bits <= 8) .i8 else if (bits <= 16) .i16 else if (bits <= 32) .i32 else .i64, .bits = bits, .signed = signed };
    return if (bits > 64) .{ .wide = n } else .{ .int = n };
}
pub fn isBool(l: *const Lower, qt: QualType) bool {
    return switch (qt.base(l.comp).type) {
        .bool => true,
        .atomic => |x| l.isBool(x),
        .@"enum" => |x| if (x.tag) |t| l.isBool(t) else false,
        else => false,
    };
}

/// Reads a value of type `qt`; what is not a value stays where it is.
pub fn read(l: *Lower, qt: QualType, r: Ref) Error!Value {
    const rep = l.repOf(qt);
    return l.readRep(rep, l.placed(qt, r), qt.@"volatile");
}
pub fn readRep(l: *Lower, rep: Rep, r: Ref, vol: bool) Error!Value {
    return switch (rep) {
        .none => .none,
        .int => |i| .{ .v = try l.load(i.ty, r, vol) },
        .flt => |t| .{ .v = try l.load(t, r, vol) },
        .half => .{ .v = try l.load(.i16, r, vol) },
        .wide => .{ .pair = .{ try l.load(.i64, at(r, if (l.isBig()) 8 else 0), vol), try l.load(.i64, at(r, if (l.isBig()) 0 else 8), vol) } },
        .x87, .quad, .mem => .{ .at = r },
    };
}
pub fn write(l: *Lower, qt: QualType, r: Ref, x: Value) Error!void {
    const rep = l.repOf(qt);
    const size = qt.sizeofOrNull(l.comp) orelse 0;
    const to = l.placed(qt, r);
    if (rep == .mem and try l.moveVectors(to, x.at, qt, size)) return;
    return l.writeRep(rep, to, x, qt.@"volatile", size);
}
fn writeRep(l: *Lower, rep: Rep, r: Ref, x: Value, vol: bool, size: u64) Error!void {
    switch (rep) {
        .none => {},
        .int => |i| try l.store(i.ty, r, x.v, vol),
        .flt => |t| try l.store(t, r, x.v, vol),
        .half => try l.store(.i16, r, x.v, vol),
        .wide => {
            try l.store(.i64, at(r, if (l.isBig()) 8 else 0), x.pair[0], vol);
            try l.store(.i64, at(r, if (l.isBig()) 0 else 8), x.pair[1], vol);
        },
        .x87, .quad, .mem => try l.copy(r, x.at, size),
    }
}
/// The address of the value, in memory of its own where it is not in memory yet.
pub fn inMemory(l: *Lower, qt: QualType, x: Value) Error!Ref {
    if (x == .at) return x.at;
    const t = try l.tempFor(qt);
    try l.write(qt.unqualified(), t, x);
    return t;
}

/// The size of a type that may be known only when the program runs.
pub fn sizeOf(l: *Lower, qt: QualType) Error!V {
    if (l.fixedSize(qt)) |n| return l.con(l.ptr, @intCast(n));
    const a = qt.get(l.comp, .array) orelse return error.Unsupported;
    const n = switch (a.len) {
        .variable => |x| try l.lengthOf(x),
        .fixed, .static => |x| try l.con(l.ptr, @intCast(x)),
        .incomplete, .unspecified_variable => return error.Unsupported,
    };
    return l.bin(.mul, l.ptr, n, try l.sizeOf(a.elem));
}
pub fn fixedSize(l: *const Lower, qt: QualType) ?u64 {
    if (qt.get(l.comp, .array)) |a| {
        const n = switch (a.len) {
            .fixed, .static => |x| x,
            .incomplete => 0,
            else => return null,
        };
        return n * (l.fixedSize(a.elem) orelse return null);
    }
    // `void` and functions count as 1.
    return qt.sizeofOrNull(l.comp) orelse 1;
}
pub fn lengthOf(l: *Lower, node: Node.Index) Error!V {
    if (l.lengths.get(node)) |s| return l.load(l.ptr, try l.slotRef(s), false);
    const qt = node.qt(l.tree);
    const x = try l.expr(node);
    const v = try l.toInt(x, l.repOf(qt), l.ptrDiff());
    l.at_node = node;
    try opt.ubsan.length(l, v, qt, .{ .x = x, .rep = l.repOf(qt) });
    const s = try l.newSlot(8, 8);
    try l.store(l.ptr, try l.slotRef(s), v, false);
    try l.lengths.put(l.arena, node, s);
    return v;
}
/// The lengths in a declared type, when the declaration is reached.
fn measure(l: *Lower, qt: QualType) Error!void {
    switch (qt.base(l.comp).type) {
        .array => |a| {
            if (a.len == .variable) {
                _ = l.lengths.remove(a.len.variable);
                _ = try l.lengthOf(a.len.variable);
            }
            try l.measure(a.elem);
        },
        .pointer => |p| if (p.decayed) |d| try l.measure(d.get(l.comp, .array).?.elem) else if (l.isVariable(p.child)) try l.measure(p.child),
        else => {},
    }
}
fn isVariable(l: *const Lower, qt: QualType) bool {
    return switch (qt.base(l.comp).type) {
        .array => |a| a.len == .variable or l.isVariable(a.elem),
        .pointer => |p| l.isVariable(p.child),
        else => false,
    };
}

// How types are passed.

pub fn abiType(l: *Lower, qt: QualType) Error!cabi.Type {
    return l.abiTypeOf(qt, false);
}
/// Vectors that come back have other places than those that are passed.
pub fn abiResult(l: *Lower, qt: QualType) Error!cabi.Type {
    return l.abiTypeOf(qt, true);
}
/// By the same rule as in C++: `more_calls.vector` in @zpm/cxx.
fn abiVector(l: *Lower, qt: QualType, size: u32, alignment: u32, is_result: bool) Error!cabi.Type {
    const v = l.vectorOf(qt) orelse return error.Unsupported;
    const leaf = try l.arena.create([1]cabi.Leaf);
    return cabi.vector(l.m.abi, .{
        .size = size,
        .alignment = alignment,
        .count = std.math.cast(u32, v.len) orelse 0,
        .element = @intCast(v.size),
        .float = v.elem.is(l.comp, .float),
        .result = is_result,
        .registers = l.m.arm.neon or l.m.ppc.altivec or l.m.features.avx or l.m.wasm.simd,
    }, leaf) catch return l.m.fail(l.g.tok, "not supported yet: vectors of {d} bytes as arguments or results on this processor", .{size});
}
/// x86-64: what the rule for the parts of a structure does not say. A result of 32 or 64 bytes is in
/// two or four registers and three numbers of 64 bits are in as many, as from Clang.
fn sysvVector(l: *Lower, qt: QualType, size: u32, alignment: u32, is_result: bool) Error!?cabi.Type {
    const v = l.vectorOf(qt).?;
    const leaf = try l.arena.create([1]cabi.Leaf);
    leaf[0] = .{ .off = 0, .size = size, .kind = .vector };
    var t: cabi.Type = .{ .size = size, .alignment = alignment, .leaves = leaf };
    if (v.bits) {
        if (!is_result or size <= 8) return null;
        t.unaligned = true; // in memory
        return t;
    }
    if (!is_result) {
        // One double alone goes through memory. GCC has it so, and Clang after it.
        t.unaligned = v.len == 1 and size == 8 and v.rep == .flt;
        return if (t.unaligned) t else null;
    }
    if (size <= 16 or l.m.features.avx) return null;
    const bytes = v.len * @as(u32, @intCast(v.size));
    if (v.len == 3 and v.size == 8) {
        t.vector = .split;
        t.count = 3;
        leaf[0] = .{ .off = 0, .size = 8, .kind = if (v.rep == .int) .int else .float };
        return t;
    }
    if (bytes != 32 and bytes != 64) return null;
    t.vector = .simd;
    return t;
}
/// The vectors of `bool` that are as many arguments as elements: more than 64 on x86-64.
fn spread(l: *const Lower, qt: QualType) ?u32 {
    if (l.m.arch != .x86_64) return null;
    const v = qt.get(l.comp, .vector) orelse return null;
    if (!v.elem.is(l.comp, .bool) or qt.sizeof(l.comp) != 16) return null;
    return v.len;
}
/// With AVX a vector of 32 bytes is in one register. A larger one is in two or in one of AVX-512, a
/// union of it and numbers in one too: that is not done. Between functions of this file it does not
/// matter where such a thing is.
fn wideRegisters(l: *Lower, qt: QualType, tok: TokenIndex) Error!void {
    if (l.m.arch != .x86_64 or !l.m.features.avx or qt.isInvalid()) return;
    const size = qt.sizeofOrNull(l.comp) orelse return;
    if (size <= 16 or size > 64 or !hasWide(l.comp, qt) or (size == 32 and isWide(l.comp, qt))) return;
    return l.m.fail(tok, "not supported yet: vectors of more than 32 bytes and records with vectors of 32 bytes as arguments or results of a function of another file with AVX", .{});
}
/// One vector of 32 bytes and nothing else, as `State.avx` of cabi.sig has it.
fn isWide(comp: *const aro.Compilation, qt: QualType) bool {
    return switch (qt.base(comp).type) {
        .vector => (qt.sizeofOrNull(comp) orelse 0) == 32,
        .array => |a| isWide(comp, a.elem),
        .@"struct", .@"union" => |r| for (r.fields) |x| {
            if (!isWide(comp, x.qt)) break false;
        } else r.fields.len != 0,
        else => false,
    };
}
fn hasWide(comp: *const aro.Compilation, qt: QualType) bool {
    return switch (qt.base(comp).type) {
        .vector => (qt.sizeofOrNull(comp) orelse 0) > 16,
        .array => |a| hasWide(comp, a.elem),
        .@"struct", .@"union" => |r| for (r.fields) |x| {
            if (hasWide(comp, x.qt)) break true;
        } else false,
        else => false,
    };
}
fn abiTypeOf(l: *Lower, qt: QualType, is_result: bool) Error!cabi.Type {
    const rep = l.repOf(qt);
    if (rep != .mem) return l.abiRep(rep, qt.sizeofOrNull(l.comp) orelse 0);
    var list: std.ArrayList(cabi.Leaf) = .empty;
    var t: cabi.Type = .{
        .size = std.math.cast(u32, qt.sizeof(l.comp)) orelse return error.Unsupported,
        .alignment = qt.alignof(l.comp),
        .leaves = &.{},
        .has_union = hasUnion(l.comp, qt),
    };
    switch (qt.base(l.comp).type) {
        .vector => {
            if (l.vectorOf(qt).?.bits and (l.m.arch != .x86_64 or l.m.format == .coff)) return l.m.fail(l.g.tok, "not supported: vectors of bool as arguments or results on this processor and system", .{});
            if (l.m.arch != .x86_64 and l.m.arch != .aarch64) return l.abiVector(qt, t.size, t.alignment, is_result);
            if (l.m.arch == .x86_64) if (try l.sysvVector(qt, t.size, t.alignment, is_result)) |x| return x;
        },
        .complex => {
            // Integers and floats of 128 bits have rules of their own there.
            if (l.m.arch == .sparc) {
                const part = l.complexOf(qt) orelse return error.Unsupported;
                if (part.rep != .flt) return l.m.fail(l.g.tok, "not supported: complex numbers other than of float and double as arguments or results on this processor", .{});
            }
            t.aggregate = true;
            t.complex = true;
        },
        else => t.aggregate = true,
    }
    // Large ones go through memory whatever is in them.
    if (t.size <= 64 or l.m.abi == .n64) try l.leaves(&list, &t.unaligned, 0, qt, false);
    if (list.items.len == 0) try list.append(l.arena, .{ .off = 0, .size = @min(t.size, 8), .kind = .int });
    t.leaves = list.items;
    t.single = l.m.arch == .s390x and isSingle(l.comp, qt);
    if (cabi.vectorStruct(l.m.abi, t)) return l.m.fail(l.g.tok, "not supported yet: a struct of vectors as an argument or result on this processor", .{});
    if (machine.isWasm(l.m.arch)) if (l.onlyScalar(qt)) |q| {
        if (q.is(l.comp, .vector)) return l.m.fail(l.g.tok, "not supported yet: a struct with a vector as an argument or result on this processor", .{});
        t.leaves = (try l.abiRep(l.repOf(q), q.sizeofOrNull(l.comp) orelse 0)).leaves;
        t.single = true;
    };
    return t;
}
/// WebAssembly: the one number or pointer that all of a record consists of, also inside of others
/// and of arrays with one element.
fn onlyScalar(l: *const Lower, qt: QualType) ?QualType {
    const comp = l.comp;
    switch (qt.base(comp).type) {
        .@"struct", .@"union" => |r| {
            var only: ?QualType = null;
            for (r.fields) |x| {
                if (x.bit_width.unpack()) |w| {
                    if (w == 0 or x.name_tok == 0) continue;
                } else if (x.qt.get(comp, .array)) |a| switch (a.len) {
                    .fixed, .static => {},
                    // As many elements as there is memory.
                    else => return null,
                };
                // Of a bit-field all of its type counts.
                if (x.bit_width.unpack() == null and (x.qt.sizeofOrNull(comp) orelse return null) == 0) continue;
                if (only != null) return null;
                only = l.onlyScalar(x.qt) orelse return null;
            }
            const q = only orelse return null;
            return if (q.sizeofOrNull(comp) == qt.sizeofOrNull(comp)) q else null;
        },
        .array => |a| {
            const n = switch (a.len) {
                .fixed, .static => |x| x,
                else => return null,
            };
            return if (n == 1) l.onlyScalar(a.elem) else null;
        },
        .atomic => |a| return l.onlyScalar(a),
        .vector => return qt,
        else => {
            const rep = l.repOf(qt);
            return if (rep == .none or rep == .mem) null else qt;
        },
    }
}
/// A struct whose only field is a float, or such a struct, of the same size.
fn isSingle(comp: *const aro.Compilation, qt: QualType) bool {
    const r = switch (qt.base(comp).type) {
        .@"struct" => |r| r,
        else => return false,
    };
    var only: ?QualType = null;
    for (r.fields) |x| {
        if ((x.qt.sizeofOrNull(comp) orelse 0) == 0) continue;
        if (only != null) return false;
        only = x.qt;
    }
    const q = only orelse return false;
    const size = q.sizeofOrNull(comp) orelse return false;
    if (size > 8 or size != qt.sizeofOrNull(comp)) return false;
    return switch (q.base(comp).type) {
        .float => true,
        .@"struct" => isSingle(comp, q),
        else => false,
    };
}
/// `deep`: see `cabi.Leaf`.
fn leaves(l: *Lower, list: *std.ArrayList(cabi.Leaf), unaligned: *bool, off: u32, qt: QualType, deep: bool) Error!void {
    const comp = l.comp;
    // Of a larger type only the parts that can be in registers matter.
    if (off >= 64) return;
    // SPARC: floats in arrays and unions travel as other bytes do.
    if (l.m.arch == .sparc64) switch (qt.base(comp).type) {
        .array, .@"union" => {
            const size = qt.sizeofOrNull(comp) orelse 0;
            if (size != 0) try list.append(l.arena, .{ .off = off, .size = @intCast(@min(size, 64)), .kind = .int, .deep = deep });
            return;
        },
        .vector => return l.m.fail(l.g.tok, "not supported yet: a struct with a vector as an argument or result on this processor", .{}),
        else => {},
    };
    switch (qt.base(comp).type) {
        .array => |a| {
            const n = switch (a.len) {
                .fixed, .static => |x| x,
                else => 0,
            };
            const size: u32 = @intCast(a.elem.sizeofOrNull(comp) orelse 0);
            if (size == 0) return;
            for (0..@min(n, 64)) |i| try l.leaves(list, unaligned, off + @as(u32, @intCast(i)) * size, a.elem, true);
        },
        .@"struct", .@"union" => |r| for (r.fields) |x| {
            if (x.bit_width.unpack()) |w| {
                if (w == 0 or x.name_tok == 0) continue;
                const first: u32 = @intCast(x.layout.offset_bits / 8);
                const last: u32 = @intCast((x.layout.offset_bits + w - 1) / 8);
                try list.append(l.arena, .{ .off = off + first, .size = last - first + 1, .kind = .int, .deep = deep });
                continue;
            }
            const o = off + @as(u32, @intCast(x.layout.offset_bits / 8));
            if (o % @max(1, @min(16, naturalAlign(comp, x.qt))) != 0) unaligned.* = true;
            const inner = switch (x.qt.base(comp).type) {
                .@"struct", .@"union", .array, .complex => true,
                else => deep or qt.base(comp).type == .@"union",
            };
            try l.leaves(list, unaligned, o, x.qt, inner);
        },
        .complex => |c| {
            const size: u32 = @intCast(c.sizeof(comp));
            try l.leaves(list, unaligned, off, c, deep);
            try l.leaves(list, unaligned, off + size, c, deep);
        },
        // Those of a few bytes travel as an integer.
        .vector => try list.append(l.arena, .{ .off = off, .size = @intCast(qt.sizeof(comp)), .kind = if (qt.sizeof(comp) <= 4) .int else .vector, .deep = deep }),
        .atomic => |a| try l.leaves(list, unaligned, off, a, deep),
        else => {
            const t = try l.abiRep(l.repOf(qt), qt.sizeofOrNull(comp) orelse 0);
            for (t.leaves) |x| try list.append(l.arena, .{ .off = off + x.off, .size = x.size, .kind = x.kind, .deep = deep });
        },
    }
}
fn hasUnion(comp: *const aro.Compilation, qt: QualType) bool {
    return switch (qt.base(comp).type) {
        .array => |a| hasUnion(comp, a.elem),
        .@"union" => true,
        .@"struct" => |r| for (r.fields) |x| {
            if (hasUnion(comp, x.qt)) break true;
        } else false,
        else => false,
    };
}
fn naturalAlign(comp: *const aro.Compilation, qt: QualType) u32 {
    return switch (qt.base(comp).type) {
        .array => |a| naturalAlign(comp, a.elem),
        else => qt.alignof(comp),
    };
}
pub fn abiRep(l: *Lower, rep: Rep, size: u64) Error!cabi.Type {
    if (rep == .quad and l.m.arch.isPpc()) return l.m.fail(l.g.tok, "not supported yet: long double of 128 bits as an argument or result, or arithmetic with it, on PowerPC", .{});
    if (rep == .x87 and !machine.isX86(l.m.arch) and l.m.arch != .m68k) return l.noLong();
    if (rep == .half and (l.m.arch == .s390x or l.m.arch.isSparc() or l.m.arch == .m68k or l.m.arch == .avr or machine.isWasm(l.m.arch))) return l.m.fail(l.g.tok, "not supported: _Float16 as an argument or result on this processor, which has no rule for it", .{});
    const leaf = try l.arena.alloc(cabi.Leaf, 1);
    // A long double of 80 bits: 12 bytes with an alignment of 4 where registers have 32 bits.
    const long: u32 = if (l.ptr == .i64) 16 else 12;
    const n: u32, const kind: cabi.Leaf.Kind = switch (rep) {
        .none => return .{ .size = 0, .alignment = 1, .leaves = &.{} },
        .int => |i| .{ i.ty.size(), .int },
        .wide => .{ 16, .int },
        .flt => |t| .{ t.size(), .float },
        .half => .{ 2, .float },
        .x87 => .{ long, .x87 },
        .quad => .{ 16, .float },
        .mem => .{ @intCast(size), .int },
    };
    leaf[0] = .{ .off = 0, .size = if (rep == .x87) 10 else n, .kind = kind };
    // On x86 of 32 bits nothing asks for more; the conventions do not look at it there.
    return .{ .size = n, .alignment = if (rep == .x87 and l.ptr == .i32) 4 else n, .leaves = leaf };
}

// Parameters and results.

pub fn newState(l: *const Lower, abi: cabi.Abi, variadic: bool) cabi.State {
    if (l.m.arch != .loongarch64) {
        var x: cabi.State = .init(abi, variadic);
        x.avx = l.m.features.avx;
        x.soft = l.m.o.soft;
        return x;
    }
    var s: cabi.State = .loongarch(abi);
    s.variadic = variadic;
    s.soft = l.m.o.soft;
    return s;
}

/// Where the frame of the caller is: what `stackArguments` counts from.
fn incoming(l: *Lower) Error!V {
    return l.add(.{ .op = .frame, .ty = l.ptr, .imm = if (l.m.arch == .avr) 2 else 1 });
}
/// From there, where the arguments on the stack begin.
pub fn stackArguments(l: *const Lower, variadic: bool) i64 {
    // The registers of a variadic function are saved right below them.
    return switch (l.m.arch) {
        .x86_64 => 16,
        .aarch64 => if (l.abi == .win_arm64 and variadic) 16 + 64 else 16,
        .x86 => 8,
        .arm, .thumb => if (variadic) 8 + 16 else 8,
        .riscv64, .loongarch64 => if (variadic) 64 else 0,
        .riscv32 => if (variadic) 32 else 0,
        .mips, .mipsel => 0,
        .mips64, .mips64el => if (variadic) 64 else 0,
        // Behind the caller's own words.
        .powerpc => 8,
        .powerpc64, .powerpc64le => 32,
        .s390x => 160,
        // Without the 2047 bytes that its stack pointer is away.
        .sparc64 => 176,
        .sparc => 92,
        .m68k => 8,
        // `frame` counts from there: see `incoming`.
        .avr => 0,
        // See `vaStack`.
        .wasm32, .wasm64 => 0,
        // Every one of them is a parameter of its own.
        .bpfel, .bpfeb => 0,
        else => unreachable, // `missing` in cfront.sig refused it
    };
}

fn parameters(l: *Lower, fn_ty: aro.Type.Func) Error!void {
    const variadic = fn_ty.kind == .variadic;
    var s = l.newState(l.abi, variadic);
    s.regparm = regparm(fn_ty);
    // Windows on ARM64: only here does the IR's own count begin at the saved registers.
    const shift: u32 = if (l.abi == .win_arm64 and variadic) 64 else 0;
    const w = l.word();
    l.ret = s.ret(try l.abiResult(l.ret_qt));
    if (l.ret.kind == .pointer) {
        l.ret_slot = try l.newSlot(8, 8);
        const p = try l.add(.{ .op = .param, .ty = l.ptr, .aux = l.ret.parts[0].loc });
        try l.store(l.ptr, try l.slotRef(l.ret_slot), p, false);
    }
    if (!l.g.isLocal()) try l.wideRegisters(l.ret_qt, l.g.tok);
    for (fn_ty.params) |p| {
        const qt = p.qt;
        const node = p.node.unpack();
        if (!l.g.isLocal()) try l.wideRegisters(qt, l.g.tok);
        if (l.spread(qt)) |n| {
            const slot = try l.newSlot(16, 16);
            const one = try l.abiRep(byte_rep, 1);
            for (0..n) |i| {
                const v = try l.add(.{ .op = .param, .ty = .i8, .aux = s.arg(one, true).parts[0].loc });
                _ = try l.set(try bitOf(l, try l.slotRef(slot), .bool, @intCast(i)), .{ .v = v });
            }
            if (node) |x| try l.locals.put(l.arena, x, .{ .slot = slot });
            continue;
        }
        const t = try l.abiType(qt);
        const pass = s.arg(t, true);
        const local: Local = switch (pass.kind) {
            .ignore, .x87 => .{ .slot = try l.newSlot(1, 1) },
            .pointer => blk: {
                const part = pass.parts[0];
                const slot = try l.newSlot(8, 8);
                const v = try l.add(.{ .op = .param, .ty = l.ptr, .aux = shifted(part.loc, shift) });
                try l.store(l.ptr, try l.slotRef(slot), v, false);
                break :blk .{ .pointer = slot };
            },
            .stack => blk: {
                const off = @as(Loc, @bitCast(pass.parts[0].loc)).n;
                if (l.keeping) if (try l.numberOnStack(qt, t, off)) |slot| break :blk .{ .slot = slot };
                break :blk .{ .caller = l.stackArguments(variadic) + off + if (l.isBig()) cabi.State.inset(l.abi, t) else 0 };
            },
            .parts => blk: {
                const slot = l.marked(try l.newSlot(@max(16, t.size + 7), @max(8, @min(128, qt.alignof(l.comp)))), qt);
                for (pass.slice()) |part| {
                    const x: Loc = @bitCast(part.loc);
                    if (x.kind == .stack and part.size > w) {
                        // The rest of a struct that began in registers.
                        var o: u32 = 0;
                        while (o < part.size) : (o += w) {
                            const v = try l.add(.{ .op = .param, .ty = l.ptr, .aux = Loc.stack(x.n + shift + o) });
                            try l.store(l.ptr, at(try l.slotRef(slot), part.off + o), v, l.volatile_locals);
                        }
                        continue;
                    }
                    const how = l.wordOf(part);
                    const ty = if (how == .plain) partType(part.size, x.kind == .sse) else l.ptr;
                    // A narrow one is at the end of its word on the stack, and the processors load words.
                    const narrow = l.isBig() and !l.widens() and x.kind == .stack and !part.image and ty.size() < w;
                    // WebAssembly counts parameters, whatever they are.
                    const place = if (machine.isWasm(l.m.arch)) Loc.gp(x.n) else shifted(part.loc, shift);
                    var v = try l.add(.{ .op = .param, .ty = if (narrow) l.ptr else ty, .aux = place });
                    if (narrow) v = try l.conv(.trunc, ty, l.ptr, v);
                    if (how == .low) v = try l.binc(.shl, ty, v, 8 * (w - part.size));
                    // A few bytes too many of an odd size stay inside the slot.
                    try l.store(ty, at(try l.slotRef(slot), part.off), v, l.volatile_locals);
                }
                break :blk .{ .slot = slot };
            },
        };
        if (node) |n| {
            try l.locals.put(l.arena, n, local);
            if (l.m.o.debug_types and p.name != .empty) try l.names.append(l.arena, .{ .node = n, .tok = p.name_tok, .name = p.name.lookup(l.comp), .qt = qt, .scope = 0, .kind = .parameter });
        }
    }
    l.pops = s.pops();
    if (s.stack != 0 and bpf.hasArea(l.m)) {
        var v = l.f.blocks[0].first;
        while (v != none and l.f.insts[v].op == .param) : (v = l.f.insts[v].next) l.f.insts[v].aux = bpf.inArea(l.f.insts[v].aux);
    }
    if (variadic) try l.saveRegisters(&s);
    for (fn_ty.params) |p| try l.measure(p.qt);
}
/// A copy has no arguments on the stack: what `call` would store there takes the place of the parameter.
/// null: this one is not a single number for `call`.
fn numberOnStack(l: *Lower, qt: QualType, t: cabi.Type, off: u32) Error!?u32 {
    const ty: Ty = switch (l.repOf(qt)) {
        .int => |x| x.ty,
        .flt => |x| x,
        else => return null,
    };
    // As wide as `call` makes it.
    const size: u32 = if (!ty.isInt() or ty.size() > 4 or l.m.arch == .avr or l.abi == .apple_arm64) ty.size() else if (machine.extends(l.m.arch)) 8 else 4;
    const back = if (l.isBig() and size < l.word()) cabi.State.inset(l.abi, t) else 0;
    const slot = l.marked(try l.newSlot(8, @max(8, @min(128, qt.alignof(l.comp)))), qt);
    const v = try l.add(.{ .op = .param, .ty = ty, .aux = Loc.stack(off + back) });
    try l.store(ty, try l.slotRef(slot), v, l.volatile_locals);
    return slot;
}
/// The optimizer stores and loads every number on the stack as a whole word: its place is that of the
/// word.
fn widens(l: *const Lower) bool {
    return l.abi == .s390x or l.abi == .sparcv9 or l.abi == .bpf;
}
/// How a part is in its register or word on the stack.
const Word = enum {
    /// As a number of its size.
    plain,
    /// High byte first: as memory has it, and the bytes behind it.
    image,
    /// High byte first, and an odd number of bytes: at the lower end.
    low,
};
fn wordOf(l: *const Lower, part: cabi.Part) Word {
    const loc: Loc = @bitCast(part.loc);
    if (!l.isBig() or loc.kind == .sse or part.size >= l.word()) return .plain;
    if (part.image) return .image;
    return switch (part.size) {
        1, 2, 4 => .plain,
        else => .low,
    };
}
fn shifted(loc: u32, by: u32) u32 {
    const x: Loc = @bitCast(loc);
    return if (x.kind == .stack and by != 0) Loc.stack(x.n + by) else loc;
}
fn partType(size: u32, sse: bool) Ty {
    if (sse) return if (size <= 4) .f32 else if (size <= 8) .f64 else if (size <= 16) .v2i64 else .v4i64;
    return if (size <= 1) .i8 else if (size <= 2) .i16 else if (size <= 4) .i32 else .i64;
}

/// Everything `va_arg` may ask for goes to memory at once.
fn saveRegisters(l: *Lower, s: *const cabi.State) Error!void {
    l.va = .{ .on = true, .gp = s.gp, .sse = s.sse, .stack = s.stack };
    switch (l.m.arch) {
        .x86_64 => if (l.abi == .win64) {
            const home: Ref = .{ .p = try l.add(.{ .op = .frame, .ty = .i64, .imm = 1 }), .off = 16 };
            for ([_]u8{ 1, 2, 8, 9 }, 0..) |r, i| if (i >= s.gp) {
                const v = try l.add(.{ .op = .param, .ty = .i64, .aux = Loc.gp(r) });
                try l.store(.i64, at(home, @intCast(8 * i)), v, true);
            };
            if (s.gp < 4) l.va.stack = 8 * s.gp;
        } else {
            l.va.area = try l.newSlot(176, 16);
            for ([_]u8{ 7, 6, 2, 1, 8, 9 }, 0..) |r, i| if (i >= s.gp) {
                const v = try l.add(.{ .op = .param, .ty = .i64, .aux = Loc.gp(r) });
                try l.store(.i64, at(try l.slotRef(l.va.area), @intCast(8 * i)), v, true);
            };
            if (!l.m.o.general_only) for (s.sse..8) |i| {
                const v = try l.add(.{ .op = .param, .ty = .v2i64, .aux = Loc.sse(@intCast(i)) });
                try l.store(.v2i64, at(try l.slotRef(l.va.area), @intCast(48 + 16 * i)), v, true);
            };
        },
        .aarch64 => switch (l.abi) {
            .apple_arm64 => l.va.stack = std.mem.alignForward(u32, s.stack, 8),
            .win_arm64 => {
                const home: Ref = .{ .p = try l.add(.{ .op = .frame, .ty = .i64, .imm = 1 }), .off = 16 };
                for (s.gp..8) |i| {
                    const v = try l.add(.{ .op = .param, .ty = .i64, .aux = Loc.gp(@intCast(i)) });
                    try l.store(.i64, at(home, @intCast(8 * i)), v, true);
                }
                if (s.gp < 8) l.va.stack = @as(i64, 8 * s.gp) - 64;
            },
            else => {
                l.va.area = try l.newSlot(64 + 128, 16);
                for (s.gp..8) |i| {
                    const v = try l.add(.{ .op = .param, .ty = .i64, .aux = Loc.gp(@intCast(i)) });
                    try l.store(.i64, at(try l.slotRef(l.va.area), @intCast(8 * i)), v, true);
                }
                if (!l.m.o.general_only) for (s.sse..8) |i| {
                    const v = try l.add(.{ .op = .param, .ty = .v2i64, .aux = Loc.sse(@intCast(i)) });
                    try l.store(.v2i64, at(try l.slotRef(l.va.area), @intCast(64 + 16 * i)), v, true);
                };
            },
        },
        // The prologue stores all of them.
        .riscv64, .riscv32, .loongarch64 => if (s.gp < 8) {
            l.va.stack = -@as(i64, (8 - s.gp) * l.word());
        },
        .arm, .thumb => if (s.gp < 4) {
            l.va.stack = -@as(i64, (4 - s.gp) * 4);
        },
        // The prologue stores all of them, where the words of the first arguments would be.
        .mips, .mipsel => l.va.stack = 4 * s.gp,
        .mips64, .mips64el => l.va.stack = @as(i64, 8 * s.gp) - 64,
        .powerpc64, .powerpc64le => {
            const home: Ref = .{ .p = try l.add(.{ .op = .frame, .ty = .i64, .imm = 1 }), .off = 32 };
            for (@min(8, s.gp)..8) |i| {
                const v = try l.add(.{ .op = .param, .ty = .i64, .aux = Loc.gp(@intCast(3 + i)) });
                try l.store(.i64, at(home, @intCast(8 * i)), v, true);
            }
            l.va.stack = 8 * s.gp;
        },
        .powerpc => {
            l.va.area = try l.newSlot(32 + 64, 8);
            for (s.gp..8) |i| {
                const v = try l.add(.{ .op = .param, .ty = .i32, .aux = Loc.gp(@intCast(3 + i)) });
                try l.store(.i32, at(try l.slotRef(l.va.area), @intCast(4 * i)), v, true);
            }
            for (s.sse..8) |i| {
                const v = try l.add(.{ .op = .param, .ty = .f64, .aux = Loc.sse(@intCast(1 + i)) });
                try l.store(.f64, at(try l.slotRef(l.va.area), @intCast(32 + 8 * i)), v, true);
            }
        },
        // The prologue stores all of them: r2 to r6 and the floats 16 and 128 bytes above `frame`.
        .s390x => {},
        // Here too, where the words of the first arguments would be.
        .sparc64 => l.va.stack = @as(i64, 8 * s.gp) - 48,
        .sparc => l.va.stack = @as(i64, 4 * s.gp) - 24,
        // No argument of theirs is in a register, on AVR none of a variadic function.
        .x86, .m68k, .avr => {},
        .bpfel, .bpfeb => return l.m.fail(l.g.tok, "a function with variable arguments ('...') is not supported on this processor", .{}),
        // The caller has them in memory of its own, and says where in one more parameter.
        .wasm32, .wasm64 => {
            l.va.area = try l.newSlot(8, 8);
            const v = try l.add(.{ .op = .param, .ty = l.ptr, .aux = Loc.gp(s.gp) });
            try l.store(l.ptr, try l.slotRef(l.va.area), v, false);
        },
        else => unreachable, // `missing` in cfront.sig refused it
    }
}
/// The address of the first unnamed argument on the stack.
pub fn vaStack(l: *Lower) Error!V {
    if (machine.isWasm(l.m.arch)) return l.load(l.ptr, try l.slotRef(l.va.area), false);
    const fp = try l.incoming();
    // On win64 the saved registers are the first 32 bytes of the arguments.
    return l.binc(.add, l.ptr, fp, l.stackArguments(true) + l.va.stack);
}

fn returnValue(l: *Lower, x: Value) Error!void {
    if (l.inlined) return inlining.returnValue(l, x);
    const n: u32 = l.ret.n;
    var parts: [cabi.max_parts][2]u32 = undefined;
    var np: u32 = 0;
    switch (l.ret.kind) {
        .ignore, .stack => {},
        .pointer => {
            const p = try l.load(l.ptr, try l.slotRef(l.ret_slot), false);
            try l.write(l.ret_qt.unqualified(), .{ .p = p }, x);
            // These give the address back.
            if (machine.isX86(l.m.arch) or l.abi == .win_arm64) {
                parts[0] = .{ p, Loc.gp(0) };
                np = 1;
            } else if (l.m.arch.isMips() or l.m.arch.isPpc() or l.m.arch.isSparc()) {
                parts[0] = .{ p, Loc.gp(if (l.m.arch.isMips()) 2 else if (l.m.arch.isPpc()) 3 else 8) };
                np = 1;
            } else if (l.m.arch == .m68k) {
                // Whoever takes the function for one that returns a pointer looks in the second one.
                parts[0] = .{ p, Loc.gp(0) };
                parts[1] = .{ p, Loc.gp(8) };
                np = 2;
            } else if (l.m.arch == .avr) {
                parts[0] = .{ p, Loc.gp(24) };
                np = 1;
            }
        },
        .x87 => if (l.m.arch == .m68k) try m68k_long.give(l, x.at) else {
            const r = try l.addr(x.at);
            const text = if (n == 2) "\tfldt 16(%rcx)\n\tfldt (%rcx)\n" else "\tfldt (%rcx)\n";
            _ = try l.x87Blob(text, &.{.{ r, Loc.gp(1) }}, .{});
        },
        .parts => {
            np = n;
            const size: u32 = @intCast(l.ret_qt.sizeof(l.comp));
            for (l.ret.slice(), 0..) |part, i| parts[i] = .{ try l.partOf(x, l.ret_qt, part, size, i), if (machine.isWasm(l.m.arch)) Loc.gp(0) else part.loc };
            // A pointer comes back in %d0 and in %a0: compilers do not agree on where to look.
            if (l.m.arch == .m68k and np == 1 and l.ret_qt.is(l.comp, .pointer)) {
                parts[1] = .{ parts[0][0], Loc.gp(8) };
                np = 2;
            }
        },
    }
    if (l.m.arch == .x86_64 and np == 3 and parts[2][1] == cabi.State.third_double) {
        // The last of three doubles.
        np = 2;
        const t = try l.temp(8, 8);
        try l.store(.f64, t, parts[2][0], false);
        _ = try l.blob("\tfldl (%rcx)\n", &.{.{ try l.addr(t), Loc.gp(1) }}, .{});
    }
    try vectors.leave(l);
    const e = try l.f.newExtra(1 + 2 * np);
    l.f.extra[e] = np;
    for (parts[0..np], 0..) |p, i| l.f.extra[e + 1 + 2 * i ..][0..2].* = p;
    _ = try l.add(.{ .op = .ret, .aux = e });
    l.cur = try l.newBlock();
}

/// Whether an argument of this type has copies of its sign above it, in a register it does not fill.
fn signExtends(l: *Lower, qt: ?QualType) bool {
    const q = qt orelse return true;
    return switch (q.base(l.comp).type) {
        .complex, .atomic, .bool, .bit_int, .int, .pointer, .nullptr_t, .block, .@"enum" => q.signedness(l.comp) == .signed,
        else => true,
    };
}
/// The bytes of `part` as one value. A narrow integer is extended: callers and callees of other
/// compilers may rely on 32 good bits, and where registers have 64 with the sign above them.
fn partOf(l: *Lower, x: Value, qt: ?QualType, part: cabi.Part, size: u32, index: usize) Error!V {
    const loc: Loc = @bitCast(part.loc);
    switch (x) {
        .none => return error.Unsupported,
        .v => |v| {
            const ty = l.f.typeOf(v);
            if (loc.kind == .sse) {
                if (ty.isSse()) return v;
                if (ty != .i16) return error.Unsupported;
                return l.boxed(v);
            }
            if (part.size < ty.size()) {
                // One word of two.
                const whole = if (ty.isSse()) try l.conv(.bitcast, .i64, ty, v) else v;
                return l.conv(.trunc, .int(part.size), .i64, blk: {
                    const up = if (l.isBig()) ty.size() - part.off - part.size else part.off;
                    break :blk if (up == 0) whole else try l.binc(.shr, .i64, whole, 8 * @as(i64, up));
                });
            }
            const signed = l.signExtends(qt);
            return l.extended(if (ty.isSse()) try l.conv(.bitcast, .int(ty.size()), ty, v) else v, signed);
        },
        .pair => |p| {
            if (part.size == 8) return p[if (l.isBig()) 1 - index else index];
            const t = try l.temp(16, 16);
            try l.writeRep(.{ .wide = u64_int }, t, x, false, 16);
            return l.load(if (part.size == 16) .v2i64 else .int(part.size), at(t, part.off), false);
        },
        .at => |r| {
            const from = at(r, part.off);
            const ty = partType(part.size, loc.kind != .gp and part.size > 1);
            if (loc.kind == .sse) return if (part.size == 2) l.boxed(try l.load(.i16, from, false)) else l.load(ty, from, false);
            const how = l.wordOf(part);
            if (how != .image) switch (part.size) {
                1, 2, 4, 8 => return l.load(.int(part.size), from, false),
                else => {},
            };
            // An odd number of bytes: nothing behind them may be read.
            const whole: Ty = if (l.m.arch == .avr) partType(part.size, false) else l.ptr;
            const t = try l.temp(8, 8);
            try l.store(whole, t, try l.con(whole, 0), false);
            try l.copy(t, from, @min(part.size, size - part.off));
            const v = try l.load(whole, t, false);
            return if (how == .low) l.binc(.shr, l.ptr, v, 8 * (l.word() - part.size)) else v;
        },
    }
}
/// A _Float16 in a float register: on RISC-V and LoongArch with ones above it.
fn boxed(l: *Lower, half: V) Error!V {
    const b = try l.conv(.zext, .i32, .i16, half);
    const ones = machine.isRiscV(l.m.arch) or l.m.arch == .loongarch64;
    return l.conv(.bitcast, .f32, .i32, if (ones) try l.binc(.@"or", .i32, b, -0x1_0000) else b);
}
/// An integer as wide as calls want it.
pub fn extended(l: *Lower, v: V, signed: bool) Error!V {
    const ty = l.f.typeOf(v);
    // Nothing is promised about the register above a byte on AVR.
    if (!ty.isInt() or ty.size() > 4 or l.m.arch == .avr) return v;
    const w = if (ty.size() < 4) try l.conv(if (signed) .sext else .zext, .i32, ty, v) else v;
    if (!machine.extends(l.m.arch)) return w;
    // RISC-V, LoongArch and MIPS keep numbers without a sign that way too.
    return l.conv(if (signed or !machine.extendsZero(l.m.arch)) .sext else .zext, .i64, .i32, w);
}

// Calls.

pub const Blob = struct { gp: u32 = 0, sse: u32 = 0, ret: [2]Out = .{ .{}, .{} }, noreturn_: bool = false, stack: u32 = 0, pop: u32 = 0 };
pub const Out = struct { ty: Ty = .void, loc: u32 = none };

/// Instructions as text, with its operands in fixed registers.
pub fn blob(l: *Lower, text: []const u8, args: []const [2]u32, o: Blob) Error![2]V {
    for (args) |a| l.touch(a[1]);
    for (o.ret) |r| if (r.loc != none) l.touch(r.loc);
    l.touched_gp |= o.gp;
    l.touched_sse |= o.sse;
    return l.rawCall(try l.m.blob(try l.m.arena.dupe(u8, text)), none, args, o);
}
/// Instructions of the x87 with the addresses in registers of 64 bits, or, on a processor of 32,
/// in the same ones with their names there.
fn x87Blob(l: *Lower, text: []const u8, args: []const [2]u32, o: Blob) Error![2]V {
    if (machine.isX86(l.m.arch) and l.m.o.general_only) return l.m.fail(l.g.tok, "arithmetic with a long double of 80 bits, in '{s}': it needs the registers of the x87, and the target or the options allow only general ones", .{l.g.name});
    if (l.m.arch == .x86_64) return l.blob(text, args, o);
    if (l.m.arch != .x86) return l.noLong();
    const t = try l.arena.dupe(u8, text);
    for (t, 0..) |*c, i| if (c.* == 'r' and i > 0 and t[i - 1] == '%') {
        c.* = 'e';
    };
    return l.blob(t, args, o);
}
/// The 68881 has the same numbers: opt/m68k_long.sig has its text.
fn noLong(l: *Lower) Error {
    return l.m.fail(l.g.tok, "not supported yet: long double of 80 bits as an argument or result, or arithmetic with it, on this processor", .{});
}
/// The number of a float register: ARM's single ones are halves of the others.
fn floatBit(loc: Loc) u32 {
    const n = if (loc.n >= 32) (loc.n - 32) / 2 else loc.n;
    return @as(u32, 1) << @intCast(n);
}
pub fn touch(l: *Lower, loc: u32) void {
    const x: Loc = @bitCast(loc);
    switch (x.kind) {
        .gp => l.touched_gp |= @as(u32, 1) << @intCast(x.n),
        .sse => l.touched_sse |= floatBit(x),
        .stack => {},
    }
}
fn rawCall(l: *Lower, sym: u32, target: V, args: []const [2]u32, o: Blob) Error![2]V {
    const n: u32 = @intCast(args.len);
    const info = try l.f.newExtra(ir.Call.words + 2 * n);
    var gp = o.gp;
    var sse = o.sse;
    // A result's register is written too.
    // WebAssembly has none: `gp` is the type of the function there.
    if (!machine.isWasm(l.m.arch)) for (o.ret) |r| if (r.loc != none) {
        const x: Loc = @bitCast(r.loc);
        if (x.kind == .gp) {
            gp |= @as(u32, 1) << @intCast(x.n);
            // As many registers as bytes.
            if (l.m.arch == .avr) gp |= machine.span(x.n, r.ty.size());
            // The upper half of 64 bits: in edx or in the next one.
            if (l.ptr == .i32 and r.ty.size() == 8) gp |= @as(u32, 1) << @intCast(if (l.m.arch == .x86) 2 else x.n + 1);
        } else sse |= floatBit(x);
    };
    l.f.extra[info..][0..ir.Call.words].* = .{ gp, sse, o.ret[0].loc, o.ret[1].loc, o.stack, @intFromBool(o.noreturn_), o.pop, n };
    for (args, 0..) |a, i| l.f.extra[info + ir.Call.words + 2 * i ..][0..2].* = a;
    l.f.has_call = true;
    const v = try l.add(.{ .op = .call, .ty = o.ret[0].ty, .a = target, .aux = sym, .info = info });
    var r: [2]V = .{ v, none };
    if (o.ret[1].loc != none) r[1] = try l.add(.{ .op = .callres, .ty = o.ret[1].ty, .a = v });
    if (o.noreturn_) try l.stop(.unreach);
    return r;
}

pub const Target = union(enum) { sym: u32, ptr: V };
pub const Arg = struct { x: Value, qt: ?QualType, t: cabi.Type, named: bool = true };

/// `vararg`: of a variadic function or one without a prototype.
pub fn call(l: *Lower, target: Target, abi: cabi.Abi, vararg: bool, rep: Rep, rt: cabi.Type, args: []const Arg, noreturn_: bool, into: ?Ref) Error!Value {
    if (machine.isWasm(l.m.arch)) return l.callWasm(target, vararg, rep, rt, args, noreturn_, into);
    var s = l.newState(abi, vararg);
    s.regparm = l.regs;
    l.regs = 0;
    const r = s.ret(rt);
    const w = l.word();
    var list: std.ArrayList([2]u32) = .empty;
    const gpa = l.arena;
    var dst: Ref = undefined;
    const in_mem = r.kind == .pointer or r.kind == .x87 or (r.kind == .parts and !(rep == .int or rep == .flt or rep == .half or (rep == .wide and r.n == 2)));
    if (in_mem) dst = into orelse try l.temp(@max(16, rt.size), @min(16, rt.alignment));
    if (r.kind == .pointer) try list.append(gpa, .{ try l.addr(dst), r.parts[0].loc });
    for (args) |a| {
        const p = s.arg(a.t, a.named);
        switch (p.kind) {
            .ignore, .x87 => {},
            .parts => {
                for (p.slice(), 0..) |part, i| {
                    const loc: Loc = @bitCast(part.loc);
                    if (loc.kind == .stack and part.size > w) {
                        const from: Ref = switch (a.x) {
                            .at => |x| x,
                            else => return error.Unsupported,
                        };
                        try l.pushMemory(&list, at(from, part.off), part.size, loc.n);
                        continue;
                    }
                    var v = try l.partOf(a.x, a.qt, part, a.t.size, i);
                    // A whole word on the stack: nobody shares it on these systems.
                    if (loc.kind == .stack and l.f.typeOf(v).isInt() and l.f.typeOf(v).size() < 4 and l.m.arch != .avr) v = try l.conv(.zext, .i32, l.f.typeOf(v), v);
                    const size = l.f.typeOf(v).size();
                    const back = if (l.isBig() and !l.widens() and loc.kind == .stack and !part.image and size < w) w - size else 0;
                    try list.append(gpa, .{ v, shifted(part.loc, back) });
                    if (p.also != none) {
                        const ty = l.f.typeOf(v);
                        try list.append(gpa, .{ try l.conv(.bitcast, .int(ty.size()), ty, v), p.also });
                    }
                }
            },
            .pointer => {
                const c = try l.temp(a.t.size, @min(16, a.t.alignment));
                switch (a.x) {
                    .at => |from| try l.copy(c, from, a.t.size),
                    .pair => try l.writeRep(.{ .wide = u64_int }, c, a.x, false, 16),
                    .v => |x| try l.store(l.f.typeOf(x), c, x, false),
                    .none => {},
                }
                try list.append(gpa, .{ try l.addr(c), p.parts[0].loc });
            },
            .stack => {
                const off = @as(Loc, @bitCast(p.parts[0].loc)).n;
                switch (a.x) {
                    .none => {},
                    .v => |x| {
                        // Apple packs small arguments: exactly their bytes (so does AVR). Elsewhere all of the word is ours.
                        const v = if (abi != .apple_arm64) try l.extended(x, l.signExtends(a.qt)) else x;
                        const narrow = l.isBig() and l.f.typeOf(v).size() < w;
                        try list.append(gpa, .{ v, Loc.stack(off + if (narrow) cabi.State.inset(abi, a.t) else 0) });
                    },
                    .pair => |x| for ([2]u32{ 0, 8 }, 0..) |behind, i| {
                        try list.append(gpa, .{ x[if (l.isBig()) 1 - i else i], Loc.stack(off + behind) });
                    },
                    .at => |from| try l.pushMemory(&list, from, if (a.t.leaves.len == 1 and a.t.leaves[0].kind == .x87 and l.m.arch != .m68k) 10 else a.t.size, off + if (l.isBig()) cabi.State.inset(abi, a.t) else 0),
                }
            },
        }
    }
    // The number of vector registers in use, for the callee's `va_start`.
    if (abi == .sysv and vararg) try list.append(gpa, .{ try l.con(.i32, s.sse), Loc.gp(0) });

    var c = machine.clobbers(l.m.arch, abi);
    if (l.m.o.general_only) c.sse = 0;
    var o: Blob = .{ .gp = c.gp, .sse = c.sse, .stack = std.mem.alignForward(u32, s.stack, abi.stackAlign()), .pop = s.pops() };
    if (s.stack != 0 and bpf.hasArea(l.m)) {
        for (list.items) |*x| x[1] = bpf.inArea(x[1]);
        o.stack += 8;
    }
    l.touched_gp |= c.gp;
    // Of some registers only half comes back: this is enough for our own caller.
    l.touched_sse |= c.sse & ~machine.saved(l.m.arch).sse;
    var tgt: V = none;
    var sym: u32 = none;
    switch (target) {
        .sym => |x| sym = x,
        .ptr => |x| tgt = x,
    }
    // The callee stores its float registers, or not.
    if (l.m.arch == .powerpc and vararg) _ = try l.blob(if (s.sse != 0) "\tcrset 6\n" else "\tcrclr 6\n", &.{}, .{});
    if (r.kind == .parts and r.n > 2) return l.callManyFloats(sym, tgt, &r, rt, list.items, o, dst);
    if (r.kind == .parts) for (r.slice(), 0..) |part, i| {
        const loc: Loc = @bitCast(part.loc);
        o.ret[i] = .{ .loc = part.loc, .ty = switch (rep) {
            .int => |x| x.ty,
            // The processor may have floats of its own though none are passed in their registers.
            .flt => |x| if (loc.kind == .gp and abi.isRisc()) Ty.int(x.size()) else x,
            else => if (l.wordOf(part) == .plain) partType(part.size, loc.kind == .sse) else l.ptr,
        } };
    };
    o.noreturn_ = noreturn_;
    if (sym != none and l.m.syms.items[sym].kind == .indirect) {
        tgt = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = sym });
        sym = none;
    }
    var v = try l.rawCall(sym, tgt, list.items, o);
    switch (r.kind) {
        .ignore, .stack => return .none,
        .pointer => return if (rep == .wide) l.readRep(rep, dst, false) else .{ .at = dst },
        .x87 => {
            if (l.m.arch == .m68k) try m68k_long.take(l, dst) else _ = try l.x87Blob(if (r.n == 2) "\tfstpt (%rcx)\n\tfstpt 16(%rcx)\n" else "\tfstpt (%rcx)\n", &.{.{ try l.addr(dst), Loc.gp(1) }}, .{});
            return .{ .at = dst };
        },
        .parts => {},
    }
    switch (rep) {
        .none => return .none,
        .int => return .{ .v = v[0] },
        .flt => |x| return .{ .v = if (l.f.typeOf(v[0]) == x) v[0] else try l.conv(.bitcast, x, l.f.typeOf(v[0]), v[0]) },
        .half => return .{ .v = try l.conv(.trunc, .i16, .i32, if (l.f.typeOf(v[0]).isSse()) try l.conv(.bitcast, .i32, .f32, v[0]) else try l.resize(v[0], .{ .ty = l.f.typeOf(v[0]), .bits = 16, .signed = false }, .i32)) },
        .wide => if (r.n == 2) return .{ .pair = if (l.isBig()) .{ v[1], v[0] } else v },
        else => {},
    }
    for (r.slice(), 0..) |part, i| {
        const ty = l.f.typeOf(v[i]);
        if (l.wordOf(part) == .low) v[i] = try l.binc(.shl, ty, v[i], 8 * (w - part.size));
        if (ty.size() <= part.size or into == null) {
            // Memory of our own is large enough for a whole register.
            try l.store(ty, at(dst, part.off), v[i], false);
        } else {
            const t = try l.temp(16, 16);
            try l.store(ty, t, v[i], false);
            try l.copy(at(dst, part.off), t, part.size);
        }
    }
    if (rep == .wide) return l.readRep(rep, dst, false);
    return .{ .at = dst };
}
/// `size` bytes at `from` as arguments on the stack.
fn pushMemory(l: *Lower, list: *std.ArrayList([2]u32), from: Ref, size: u32, off: u32) Error!void {
    var o: u32 = 0;
    while (o < size) {
        const left = size - o;
        const n: u32 = if (left >= 8 and l.hasEights()) 8 else if (left >= 4) 4 else if (left >= 2) 2 else 1;
        try list.append(l.arena, .{ try l.load(.int(n), at(from, o), false), Loc.stack(off + o) });
        o += n;
    }
}

// WebAssembly: parameters have types and no places.

const Val = Module.Signature.Val;

fn partVal(part: cabi.Part) Val {
    const float = @as(Loc, @bitCast(part.loc)).kind == .sse;
    if (float and part.size == 16) return .v128;
    return if (part.size <= 4) (if (float) .f32 else .i32) else if (float) .f64 else .i64;
}
fn ptrVal(l: *const Lower) Val {
    return if (l.ptr == .i64) .i64 else .i32;
}
/// The type of a function: a pointer to memory for the result where one is needed, the parameters
/// in order, a pointer to what is behind `...`. The same as in `parameters` and `callWasm`.
fn signature(l: *Lower, fn_ty: aro.Type.Func) Error!Module.Signature {
    const variadic = fn_ty.kind == .variadic;
    var s: cabi.State = .init(l.m.abi, variadic);
    var list: std.ArrayList(Val) = .empty;
    const r = s.ret(try l.abiResult(fn_ty.return_type));
    if (r.kind == .pointer) try list.append(l.arena, l.ptrVal());
    for (fn_ty.params) |x| {
        const p = s.arg(try l.abiType(x.qt), true);
        for (p.slice()) |part| try list.append(l.arena, partVal(part));
    }
    if (variadic) try list.append(l.arena, l.ptrVal());
    return .{ .params = list.items, .ret = if (r.kind == .parts) partVal(r.parts[0]) else null, .variadic = variadic };
}
/// Notes the type of a function if it is not known yet. Without a prototype or a definition the
/// first call decides, unless `all`.
pub fn declared(m: *Module, g: *Module.Global, all: bool) Error!void {
    if (g.kind != .function) return;
    const fn_ty = g.qt.get(m.comp, .func) orelse return;
    if (!all and fn_ty.kind == .old_style and g.def == null) return;
    const name = try m.quoted(if (g.weakref) |to| try m.linkName(to) else g.link);
    if (m.signatures.contains(name)) return;
    var l: Lower = .{
        .m = m,
        .tree = m.tree,
        .comp = m.comp,
        .arena = m.arena,
        .f = undefined,
        .g = g,
        .abi = m.abi,
        .ptr = .int(machine.word(m.arch)),
        .ret_qt = fn_ty.return_type,
    };
    try m.sign(name, try l.signature(fn_ty));
}

/// One part of an argument as a value.
fn partWasm(l: *Lower, a: *const Arg, p: *const cabi.Pass, index: usize) Error!V {
    if (p.kind != .pointer) return l.partOf(a.x, a.qt, p.parts[index], a.t.size, index);
    // The callee may write there.
    const c = try l.temp(a.t.size, @min(16, a.t.alignment));
    switch (a.x) {
        .at => |from| try l.copy(c, from, a.t.size),
        else => return error.Unsupported,
    }
    return l.addr(c);
}
fn callWasm(l: *Lower, target: Target, vararg: bool, rep: Rep, rt: cabi.Type, args: []const Arg, noreturn_: bool, into: ?Ref) Error!Value {
    const m = l.m;
    const gpa = l.arena;
    var s: cabi.State = .init(m.abi, vararg);
    const r = s.ret(rt);
    var list: std.ArrayList([2]u32) = .empty;
    var vals: std.ArrayList(Val) = .empty;
    var dst: Ref = undefined;
    if (r.kind == .pointer or (r.kind == .parts and rep != .int and rep != .flt)) {
        dst = into orelse try l.temp(@max(16, rt.size), @min(16, rt.alignment));
    }
    if (r.kind == .pointer) {
        try list.append(gpa, .{ try l.addr(dst), Loc.gp(0) });
        try vals.append(gpa, l.ptrVal());
    }
    // Of the arguments behind `...`: where they are in the memory for them.
    var behind: std.ArrayList(struct { off: u32, v: V }) = .empty;
    var size: u32 = 0;
    for (args) |*a| {
        if (a.named or !vararg) {
            const p = s.arg(a.t, true);
            for (p.slice(), 0..) |part, i| {
                const v = try l.partWasm(a, &p, i);
                try list.append(gpa, .{ v, Loc.gp(@intCast(list.items.len)) });
                try vals.append(gpa, partVal(part));
            }
            continue;
        }
        var own: cabi.State = .init(m.abi, true);
        const p = own.arg(a.t, false);
        if (p.n == 0) continue;
        // As `vaArg` in builtins.sig looks for it.
        const by_ref = p.kind == .pointer;
        size = std.mem.alignForward(u32, size, @max(4, if (by_ref) l.word() else a.t.alignment));
        for (p.slice(), 0..) |part, i| try behind.append(gpa, .{ .off = size + part.off, .v = try l.partWasm(a, &p, i) });
        size += std.mem.alignForward(u32, if (by_ref) l.word() else a.t.size, 4);
    }
    if (vararg) {
        const area = if (size == 0) try l.con(l.ptr, 0) else blk: {
            const t = try l.temp(size, 16);
            for (behind.items) |x| try l.store(l.f.typeOf(x.v), at(t, x.off), x.v, false);
            break :blk try l.addr(t);
        };
        try list.append(gpa, .{ area, Loc.gp(@intCast(list.items.len)) });
        try vals.append(gpa, l.ptrVal());
    }
    var own: Module.Signature = .{ .params = vals.items, .ret = if (r.kind == .parts) partVal(r.parts[0]) else null, .variadic = vararg };
    var o: Blob = .{ .noreturn_ = noreturn_ };
    var tgt: V = none;
    var sym: u32 = none;
    switch (target) {
        .ptr => |x| {
            tgt = x;
            o.gp = try m.typeNumber(own);
        },
        .sym => |x| {
            sym = x;
            const name = m.syms.items[x].text;
            if (m.signatures.get(name)) |known| try l.fit(name, &known, &own, &list) else try m.sign(name, own);
        },
    }
    if (own.ret) |v| o.ret[0] = .{ .loc = Loc.gp(0), .ty = if (r.kind != .parts) switch (v) {
        .i32 => .i32,
        .i64 => .i64,
        .f32 => .f32,
        .f64 => .f64,
        .v128 => .v2i64,
    } else switch (rep) {
        .int => |x| x.ty,
        .flt => |x| x,
        else => partType(r.parts[0].size, @as(Loc, @bitCast(r.parts[0].loc)).kind == .sse),
    } };
    const v = (try l.rawCall(sym, tgt, list.items, o))[0];
    switch (r.kind) {
        .pointer => {},
        .parts => switch (rep) {
            .int, .flt => return .{ .v = v },
            // It is all of the record.
            else => try l.store(l.f.typeOf(v), dst, v, false),
        },
        else => return .none,
    }
    return if (rep == .wide) l.readRep(rep, dst, false) else .{ .at = dst };
}
/// The engine refuses a call with other types than the function has. C allows other numbers of
/// arguments where no prototype says how many.
fn fit(l: *Lower, name: []const u8, known: *const Module.Signature, own: *Module.Signature, list: *std.ArrayList([2]u32)) Error!void {
    const n = @min(own.params.len, known.params.len);
    if (own.variadic != known.variadic or !std.mem.eql(Val, own.params[0..n], known.params[0..n]) or (own.ret != null and !std.meta.eql(own.ret, known.ret)))
        return l.m.fail(l.g.tok, "'{s}' calls '{s}' with other types than it has; WebAssembly needs the same ones", .{ l.g.name, name });
    own.ret = known.ret;
    list.shrinkRetainingCapacity(n);
    for (known.params[n..], n..) |v, k| try list.append(l.arena, .{ switch (v) {
        .i32 => try l.con(.i32, 0),
        .i64 => try l.con(.i64, 0),
        .f32 => try l.floatCon(.f32, 0),
        .f64 => try l.floatCon(.f64, 0),
        .v128 => return error.Unsupported,
    }, Loc.gp(@intCast(k)) });
}

/// ARM: three or four floats come back in as many registers, two of which the IR can name; PowerPC:
/// up to eight. They are joined or stored right behind the call.
fn callManyFloats(l: *Lower, sym: u32, tgt: V, r: *const cabi.Pass, rt: cabi.Type, args: []const [2]u32, o0: Blob, dst: Ref) Error!Value {
    const size = r.parts[0].size;
    if (l.m.arch.isPpc()) return l.callFloatsPpc(sym, tgt, r, args, o0, dst);
    if (l.m.arch == .sparc64 or l.m.arch == .sparc) return l.callManySparc(sym, tgt, r, rt.size, args, o0, dst);
    if (l.m.arch == .x86_64) return l.callManyX86(sym, tgt, r, rt.size, args, o0, dst);
    const wide = l.m.arch == .aarch64;
    var text: std.ArrayList(u8) = .empty;
    var list: std.ArrayList([2]u32) = .empty;
    try list.appendSlice(l.arena, args);
    if (sym != none and l.m.syms.items[sym].kind == .direct) {
        try text.print(l.arena, "\tbl {s}\n", .{l.m.syms.items[sym].text});
    } else {
        const p = if (sym != none) try l.add(.{ .op = .sym, .ty = l.ptr, .aux = sym }) else tgt;
        try list.append(l.arena, .{ p, Loc.gp(if (wide) 15 else 5) });
        try text.appendSlice(l.arena, if (wide) "\tblr x15\n" else "\tblx r5\n");
    }
    const t = try l.temp(@max(32, rt.size), 16);
    var o = o0;
    if (!wide) {
        // Another function gives r4 back; nothing else may be in it.
        o.gp |= 1 << 4;
        try list.append(l.arena, .{ try l.addr(t), Loc.gp(4) });
        if (@as(Loc, @bitCast(r.parts[0].loc)).kind == .gp) {
            // The elements of a vector.
            for (r.slice()) |part| try text.print(l.arena, "\t{s} r{d}, [r4, #{d}]\n", .{ if (part.size == 1) "strb" else if (part.size == 2) "strh" else "str", @as(Loc, @bitCast(part.loc)).n, part.off });
        } else try text.print(l.arena, "\tvstmia r4, {{d0-d{d}}}\n", .{(rt.size + 7) / 8 - 1});
        _ = try l.blob(text.items, list.items, o);
        try l.copy(dst, t, rt.size);
        return .{ .at = dst };
    }
    o.ret[0] = .{ .ty = .v2i64, .loc = Loc.sse(0) };
    switch (size) {
        4 => try text.appendSlice(l.arena, "\tins v0.s[1], v1.s[0]\n\tins v0.s[2], v2.s[0]\n\tins v0.s[3], v3.s[0]\n"),
        8 => {
            try text.appendSlice(l.arena, "\tins v0.d[1], v1.d[0]\n\tins v2.d[1], v3.d[0]\n\tmov v1.16b, v2.16b\n");
            o.ret[1] = .{ .ty = .v2i64, .loc = Loc.sse(1) };
        },
        2 => try text.appendSlice(l.arena, "\tins v0.h[1], v1.h[0]\n\tins v0.h[2], v2.h[0]\n\tins v0.h[3], v3.h[0]\n"),
        else => {
            // x19 is still there after the call.
            const to = try l.temp(64, 16);
            o.ret = .{ .{}, .{} };
            o.gp |= 1 << 19;
            try list.append(l.arena, .{ try l.addr(to), Loc.gp(19) });
            for (r.slice(), 0..) |part, i| try text.print(l.arena, "\tstr q{d}, [x19, #{d}]\n", .{ i, part.off });
            _ = try l.blob(text.items, list.items, o);
            try l.copy(dst, to, rt.size);
            return .{ .at = dst };
        },
    }
    const v = try l.blob(text.items, list.items, o);
    try l.store(.v2i64, t, v[0], false);
    if (size == 8) try l.store(.v2i64, at(t, 16), v[1], false);
    try l.copy(dst, t, rt.size);
    return .{ .at = dst };
}

/// Three or four registers with the parts of a vector.
fn callManyX86(l: *Lower, sym: u32, tgt: V, r: *const cabi.Pass, size: u32, args: []const [2]u32, o0: Blob, dst: Ref) Error!Value {
    var o = o0;
    var text: std.ArrayList(u8) = .empty;
    var list: std.ArrayList([2]u32) = .empty;
    try list.appendSlice(l.arena, args);
    if (sym != none and l.m.syms.items[sym].kind == .direct) {
        try text.print(l.arena, "\tcall {s}\n", .{l.m.syms.items[sym].text});
    } else {
        const p = if (sym != none) try l.add(.{ .op = .sym, .ty = l.ptr, .aux = sym }) else tgt;
        try list.append(l.arena, .{ p, Loc.gp(11) });
        try text.appendSlice(l.arena, "\tcall *%r11\n");
    }
    // Every function gives rbx back.
    const t = try l.temp(64, 16);
    o.gp |= 1 << 3;
    try list.append(l.arena, .{ try l.addr(t), Loc.gp(3) });
    for (r.slice()) |part| {
        const x: Loc = @bitCast(part.loc);
        if (part.loc == cabi.State.third_double and part.size == 8)
            try text.print(l.arena, "\tfstpl {d}(%rbx)\n", .{part.off})
        else if (x.kind == .sse and part.size == 8)
            try text.print(l.arena, "\tmovlps %xmm{d}, {d}(%rbx)\n", .{ x.n, part.off })
        else if (x.kind == .sse)
            try text.print(l.arena, "\tmovups %xmm{d}, {d}(%rbx)\n", .{ x.n, part.off })
        else
            try text.print(l.arena, "\tmovq %{s}, {d}(%rbx)\n", .{ if (x.n == 0) "rax" else if (x.n == 1) "rcx" else "rdx", part.off });
    }
    _ = try l.blob(text.items, list.items, o);
    try l.copy(dst, t, size);
    return .{ .at = dst };
}

fn callFloatsPpc(l: *Lower, sym: u32, tgt: V, r: *const cabi.Pass, args: []const [2]u32, o0: Blob, dst: Ref) Error!Value {
    var o = o0;
    var text: std.ArrayList(u8) = .empty;
    var list: std.ArrayList([2]u32) = .empty;
    try list.appendSlice(l.arena, args);
    const wide = l.word() == 8;
    if (wide and sym != none) {
        try text.print(l.arena, "\tbl {s}\n\tnop\n", .{l.m.syms.items[sym].text});
    } else {
        // The function may have another table of contents.
        const p = if (sym != none) try l.add(.{ .op = .sym, .ty = l.ptr, .aux = sym }) else tgt;
        try list.append(l.arena, .{ p, Loc.gp(12) });
        try text.appendSlice(l.arena, if (wide) "\tstd 2, 24(1)\n\tmtctr 12\n\tbctrl\n\tld 2, 24(1)\n" else "\tmtctr 12\n\tbctrl\n");
    }
    // Another function gives r28 back; nothing else may be in it.
    o.gp |= 1 << 28;
    try list.append(l.arena, .{ try l.addr(dst), Loc.gp(28) });
    for (r.slice()) |part| {
        const loc: Loc = @bitCast(part.loc);
        if (loc.kind == .gp and part.size == 8) {
            try text.print(l.arena, "\tstw {d}, {d}(28)\n\tstw {d}, {d}(28)\n", .{ loc.n, part.off, loc.n + 1, part.off + 4 });
        } else try text.print(l.arena, "\t{s} {d}, {d}(28)\n", .{ if (loc.kind == .gp) @as([]const u8, if (part.size == 1) "stb" else if (part.size == 2) "sth" else "stw") else if (part.size == 4) "stfs" else "stfd", loc.n, part.off });
    }
    _ = try l.blob(text.items, list.items, o);
    return .{ .at = dst };
}

/// Up to four words of a struct, and floats besides, or the elements of a vector.
fn callManySparc(l: *Lower, sym: u32, tgt: V, r: *const cabi.Pass, size: u32, args: []const [2]u32, o0: Blob, dst: Ref) Error!Value {
    var o = o0;
    var text: std.ArrayList(u8) = .empty;
    var list: std.ArrayList([2]u32) = .empty;
    try list.appendSlice(l.arena, args);
    if (sym != none) {
        try text.appendSlice(l.arena, try z_text.callText(l.m, l.m.syms.items[sym].text));
    } else {
        try list.append(l.arena, .{ tgt, Loc.gp(4) });
        try text.appendSlice(l.arena, "\tjmpl %g4, %o7\n");
    }
    try text.appendSlice(l.arena, "\tnop\n");
    // %l7 outlives the call; nothing else may be in it.
    o.gp |= 1 << 23;
    const t = try l.temp(32, 16);
    try list.append(l.arena, .{ try l.addr(t), Loc.gp(23) });
    for (r.slice()) |part| {
        const loc: Loc = @bitCast(part.loc);
        if (loc.kind == .gp and part.size == 8 and l.word() == 4) {
            try text.print(l.arena, "\tst %{s}, [%l7+{d}]\n\tst %{s}, [%l7+{d}]\n", .{ z_text.sparcName(loc.n), part.off, z_text.sparcName(loc.n + 1), part.off + 4 });
        } else if (loc.kind == .gp) {
            // An element is the lower end of its register.
            const store_: []const u8 = if (part.image or part.size == 8) "stx" else if (part.size == 1) "stb" else if (part.size == 2) "sth" else "st";
            try text.print(l.arena, "\t{s} %{s}, [%l7+{d}]\n", .{ store_, z_text.sparcName(loc.n), part.off });
        } else if (part.size == 8) {
            try text.print(l.arena, "\tstd %f{d}, [%l7+{d}]\n", .{ 2 * loc.n, part.off });
        } else {
            // The first half of a register, or its second one.
            try text.print(l.arena, "\tst %f{d}, [%l7+{d}]\n", .{ if (loc.n >= 16) 2 * (loc.n - 16) else 2 * loc.n + 1, part.off });
        }
    }
    _ = try l.blob(text.items, list.items, o);
    try l.copy(dst, t, size);
    return .{ .at = dst };
}

/// SPARC has other names for what the library does with floats of 128 bits, and passes their
/// addresses.
const sparc_quad = std.StaticStringMap([]const u8).initComptime(.{
    .{ "__addtf3", "_Qp_add" },      .{ "__subtf3", "_Qp_sub" },       .{ "__multf3", "_Qp_mul" },       .{ "__divtf3", "_Qp_div" },
    .{ "__eqtf2", "_Qp_feq" },       .{ "__netf2", "_Qp_fne" },        .{ "__lttf2", "_Qp_flt" },        .{ "__letf2", "_Qp_fle" },
    .{ "__gttf2", "_Qp_fgt" },       .{ "__getf2", "_Qp_fge" },        .{ "__fixtfsi", "_Qp_qtoi" },     .{ "__fixtfdi", "_Qp_qtox" },
    .{ "__fixunstfsi", "_Qp_qtoui" }, .{ "__fixunstfdi", "_Qp_qtoux" }, .{ "__floatsitf", "_Qp_itoq" },   .{ "__floatditf", "_Qp_xtoq" },
    .{ "__floatunsitf", "_Qp_uitoq" }, .{ "__floatunditf", "_Qp_uxtoq" }, .{ "__trunctfsf2", "_Qp_qtos" }, .{ "__trunctfdf2", "_Qp_qtod" },
    .{ "__extendsftf2", "_Qp_stoq" }, .{ "__extenddftf2", "_Qp_dtoq" },
});
fn callQuad(l: *Lower, name: []const u8, rep: Rep, xs: []const Value, reps: []const Rep) Error!Value {
    var args: [4]Arg = undefined;
    var n: usize = 0;
    const place = try l.abiRep(l.ptrRep(), 0);
    var dst: Ref = undefined;
    if (rep == .quad) {
        dst = try l.temp(16, 16);
        args[0] = .{ .x = .{ .v = try l.addr(dst) }, .qt = null, .t = place };
        n = 1;
    }
    for (xs, reps) |x, r| {
        args[n] = if (r == .quad) .{ .x = .{ .v = try l.addr(x.at) }, .qt = null, .t = place } else .{ .x = x, .qt = null, .t = try l.abiRep(r, 0) };
        n += 1;
    }
    const to: Rep = if (rep == .quad) .none else rep;
    const v = try l.call(.{ .sym = try l.m.library(name) }, l.m.abi, false, to, try l.abiRep(to, 0), args[0..n], false, null);
    return if (rep == .quad) .{ .at = dst } else v;
}

/// A function of the C library or of compiler-rt.
pub fn callNamed(l: *Lower, name: []const u8, rep: Rep, xs: []const Value, reps: []const Rep) Error!Value {
    if (l.m.arch == .sparc64) if (sparc_quad.get(name)) |own| return l.callQuad(own, rep, xs, reps);
    var args: [6]Arg = undefined;
    // A float of 128 bits is a struct of two integers to compiler_rt then, which nothing aligns to 16.
    const loose = l.m.o.soft and l.m.arch == .x86;
    for (xs, reps, 0..) |x, r, i| args[i] = .{ .x = x, .qt = null, .t = if (loose and r == .quad) try l.abiRep(.mem, 16) else try l.abiRep(r, 0) };
    return l.call(.{ .sym = try l.m.library(name) }, l.m.abi, false, rep, try l.abiRep(rep, 0), args[0..xs.len], false, null);
}

fn callExpr(l: *Lower, node: Node.Index, c: Node.Call, into: ?Ref) Error!Value {
    // The function by name, or a pointer to one.
    var callee = c.callee;
    var g: ?*Module.Global = null;
    while (true) switch (callee.get(l.tree)) {
        .paren_expr => |x| callee = x.operand,
        .cast => |x| switch (x.kind) {
            .function_to_pointer, .no_op => callee = x.operand,
            else => break,
        },
        .addr_of_expr => |x| if (x.operand.qt(l.tree).is(l.comp, .func)) {
            callee = x.operand;
        } else break,
        .deref_expr => |x| if (x.qt.is(l.comp, .func)) {
            callee = x.operand;
        } else break,
        .generic_expr => |x| callee = x.chosen,
        .generic_association_expr => |x| callee = x.expr,
        .generic_default_expr => |x| callee = x.expr,
        .decl_ref_expr => |x| {
            if (x.decl.get(l.tree) == .function) g = try l.m.globalOf(x.decl);
            break;
        },
        else => break,
    };
    var fqt = c.callee.qt(l.tree);
    if (fqt.get(l.comp, .pointer)) |p| fqt = p.child;
    const fn_ty = fqt.get(l.comp, .func) orelse return l.no(node, "a call of something that is no function");
    if (g) |x| if (recipes.of(x)) |recipe| return recipes.call(l, x.name, recipe, node, c, into);
    if (g) |x| if (l.m.o.builtins and !x.isDefined()) {
        if (try builtins.library(l, x.name, node, c)) |v| return v;
    };
    if (g) |x| if (try inlining.call(l, node, c, x, into)) |v| return v;
    const target: Target = if (g) |x|
        .{ .sym = try l.m.calleeOf(x) }
    else if (try l.helper(callee)) |n|
        .{ .ptr = try l.con(l.ptr, n) }
    else
        .{ .ptr = (try l.expr(callee)).v };
    const abi = try abiOf(l.m, fn_ty, node.tok(l.tree));
    if (target == .ptr and l.traces(.indirect)) try opt.coverage.called(l, target.ptr);
    const far = if (g) |x| !x.isLocal() else true;
    if (far) try l.wideRegisters(c.qt, node.tok(l.tree));
    var list: std.ArrayList(Arg) = .empty;
    // One for each argument of the source, which may be several of the call.
    const given = try l.arena.alloc(Value, c.args.len);
    @memset(given, .none);
    for (c.args, 0..) |x, i| {
        const qt = x.qt(l.tree);
        if (far) try l.wideRegisters(qt, x.tok(l.tree));
        const named = i < fn_ty.params.len or fn_ty.kind != .variadic;
        if (l.spread(qt)) |n| {
            const from = (try l.expr(x)).at;
            const one = try l.abiRep(byte_rep, 1);
            for (0..n) |k| try list.append(l.arena, .{ .x = try l.get(try bitOf(l, from, .bool, @intCast(k))), .qt = .bool, .t = one, .named = named });
            continue;
        }
        const a = try list.addOne(l.arena);
        a.* = .{ .x = try l.expr(x), .qt = qt, .t = try l.abiType(qt), .named = named };
        // The value of a later argument may change what this one points at.
        if (a.x == .at and i + 1 < c.args.len and !l.isPure(x)) {
            const t = try l.tempFor(qt);
            try l.copyObject(t, a.x.at, qt);
            a.x = .{ .at = t };
        }
        given[i] = a.x;
    }
    const args = list.items;
    l.at_node = node;
    try ubsan.arguments(l, .{ .callee = c.callee, .params = fn_ty.params, .name = if (g) |x| if (l.m.o.builtins and !x.isDefined()) x.name else null else null }, c.args, given);
    const noreturn_ = if (g) |x| x.noreturn_ else false;
    l.regs = regparm(fn_ty);
    // Without parameters in its declaration a function may be variadic: there the caller says how
    // many vector registers are in use, or on PowerPC whether any, or has room for its words. Elsewhere it is called as what it most likely is.
    return l.call(target, abi, if (l.m.arch == .x86_64 or l.m.arch.isPpc()) fn_ty.kind != .normal else fn_ty.kind == .variadic, l.repOf(c.qt), try l.abiResult(c.qt), args, noreturn_, into);
}

/// BPF: `static long (*const bpf_ktime_get_ns)(void) = (void *)5;` is how a program names one of the
/// system's functions, with and without the `const`. The call has to say the number itself.
fn helper(l: *Lower, node0: Node.Index) Error!?i64 {
    if (!l.m.arch.isBpf()) return null;
    var node = node0;
    const decl = while (true) switch (node.get(l.tree)) {
        .paren_expr => |x| node = x.operand,
        .cast => |x| switch (x.kind) {
            .lval_to_rval, .no_op, .bitcast, .function_to_pointer => node = x.operand,
            else => return null,
        },
        // `(*f)(x)`
        .deref_expr => |x| if (x.qt.is(l.comp, .func)) {
            node = x.operand;
        } else return null,
        .decl_ref_expr => |x| break x.decl,
        else => return null,
    };
    if (l.m.helpers.get(decl)) |n| return n;
    const n = try l.helperNumber(decl);
    try l.m.helpers.put(l.m.gpa, decl, n);
    return n;
}
fn helperNumber(l: *Lower, decl: Node.Index) Error!?i64 {
    const v = switch (decl.get(l.tree)) {
        .variable => |v| v,
        else => return null,
    };
    if (v.qt.@"volatile") return null;
    const g = try l.m.globalOf(decl);
    if (g == null and v.storage_class != .static) return null;
    const init = (if (g) |x| (x.def orelse return null).get(l.tree).variable.initializer else v.initializer) orelse return null;
    if (g) |x| if (x.weak) return null;
    const a = (try Data.address(l.m, init)) orelse return null;
    if (a.name != null) return null;
    if (l.m.isConst(v.qt)) return a.off;
    if (g) |x| if (!x.static) return null;
    // Nobody stores there if every mention of it is a read.
    var mentions: usize = 0;
    var reads: usize = 0;
    for (0..l.tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@as(u32, @intCast(i)));
        switch (l.tree.nodes.items(.tag)[i]) {
            .decl_ref_expr => if (try l.sameVariable(node.get(l.tree).decl_ref_expr.decl, decl, g)) {
                mentions += 1;
            },
            .explicit_cast, .implicit_cast => {
                const c = node.get(l.tree).cast;
                if (c.kind != .lval_to_rval) continue;
                var x = c.operand;
                while (x.get(l.tree) == .paren_expr) x = x.get(l.tree).paren_expr.operand;
                switch (x.get(l.tree)) {
                    .decl_ref_expr => |r| if (try l.sameVariable(r.decl, decl, g)) {
                        reads += 1;
                    },
                    else => {},
                }
            },
            else => {},
        }
    }
    return if (mentions == reads) a.off else null;
}
fn sameVariable(l: *Lower, x: Node.Index, decl: Node.Index, g: ?*Module.Global) Error!bool {
    if (x == decl) return true;
    const y = g orelse return false;
    if (x.get(l.tree) != .variable) return false;
    return try l.m.globalOf(x) == y;
}

// Constants.

/// Only reads, so that a constant may stand for it.
pub fn isPure(l: *const Lower, node: Node.Index) bool {
    return switch (node.get(l.tree)) {
        .bool_literal, .nullptr_literal, .int_literal, .char_literal, .float_literal, .string_literal_expr => true,
        .decl_ref_expr, .enumeration_ref, .sizeof_expr, .alignof_expr, .builtin_types_compatible_p, .addr_of_label => true,
        .imaginary_literal, .paren_expr, .plus_expr, .negate_expr, .bit_not_expr, .bool_not_expr, .imag_expr, .real_expr, .addr_of_expr, .deref_expr => |x| l.isPure(x.operand),
        .cast => |x| l.isPure(x.operand),
        .cond_expr, .builtin_choose_expr => |x| l.isPure(x.cond) and l.isPure(x.then_expr) and l.isPure(x.else_expr),
        .generic_expr => |x| l.isPure(x.chosen),
        .generic_association_expr => |x| l.isPure(x.expr),
        .generic_default_expr => |x| l.isPure(x.expr),
        .bool_or_expr, .bool_and_expr, .bit_or_expr, .bit_xor_expr, .bit_and_expr, .equal_expr, .not_equal_expr => |x| l.isPure(x.lhs) and l.isPure(x.rhs),
        .less_than_expr, .less_than_equal_expr, .greater_than_expr, .greater_than_equal_expr, .shl_expr, .shr_expr => |x| l.isPure(x.lhs) and l.isPure(x.rhs),
        .comma_expr, .add_expr, .sub_expr, .mul_expr, .div_expr, .mod_expr => |x| l.isPure(x.lhs) and l.isPure(x.rhs),
        .array_access_expr => |x| l.isPure(x.base) and l.isPure(x.index),
        .member_access_expr, .member_access_ptr_expr => |x| l.isPure(x.base),
        // Those with a value have no effect; the others are not asked for one.
        .builtin_call_expr => l.tree.value_map.get(node) != null,
        else => false,
    };
}
pub fn intConst(l: *const Lower, node: Node.Index) ?i64 {
    const v = l.tree.value_map.get(node) orelse return null;
    if (v.toInt(i64, l.comp)) |x| return x;
    if (v.toInt(u64, l.comp)) |x| return @bitCast(x);
    return null;
}

fn constant(l: *Lower, node: Node.Index) Error!?Value {
    const v = l.tree.value_map.get(node) orelse return null;
    switch (l.comp.interner.get(v.ref())) {
        .int, .float, .complex, .null => {},
        else => return null,
    }
    if (!l.isPure(node)) return null;
    const qt = l.bare(node.qt(l.tree));
    if (qt.is(l.comp, .vector) or qt.is(l.comp, .void)) return null;
    var b = (try l.m.scalarBytes(v, qt, node)) orelse return null;
    return switch (l.repOf(qt)) {
        .none => null,
        .int => |i| .{ .v = try l.con(i.ty, std.mem.readInt(i64, b.bytes[0..8], .little)) },
        .flt => |t| .{ .v = try l.floatCon(t, std.mem.readInt(u64, b.bytes[0..8], .little)) },
        .half => .{ .v = try l.con(.i16, std.mem.readInt(i64, b.bytes[0..8], .little)) },
        .wide => .{ .pair = .{ try l.con(.i64, std.mem.readInt(i64, b.bytes[0..8], .little)), try l.con(.i64, std.mem.readInt(i64, b.bytes[8..16], .little)) } },
        .x87, .quad, .mem => blk: {
            l.m.inMemory(&b, qt);
            break :blk .{ .at = .{ .p = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = try l.m.constant(b.slice(), @max(1, qt.alignof(l.comp))) }) } };
        },
    };
}
pub fn floatCon(l: *Lower, t: Ty, bits: u64) Error!V {
    const x: i64 = @bitCast(bits);
    return l.add(.{ .op = .iconst, .ty = t, .imm = if (t == .f32) @as(i32, @truncate(x)) else x });
}

// Conversions.

/// To an integer of up to 64 bits, from one of any size or a float.
pub fn toInt(l: *Lower, x: Value, from: Rep, to: Int) Error!V {
    switch (from) {
        .int => |i| return l.wrap(try l.resize(x.v, i, to.ty), to, i),
        .wide => return l.wrap(try l.resize(x.pair[0], u64_int, to.ty), to, null),
        .flt => |t| {
            if (to.ty.size() == 8 and !to.signed) return l.floatToU64(x.v, t);
            if (to.ty.size() == 4 and !to.signed) return l.conv(.trunc, .i32, .i64, try l.conv(.fptosi, .i64, t, x.v));
            const wide: Ty = if (to.ty == .i64) .i64 else .i32;
            const v = try l.conv(.fptosi, wide, t, x.v);
            return l.wrap(if (to.ty.size() < 4) try l.conv(.trunc, to.ty, .i32, v) else v, to, null);
        },
        .x87 => return l.wrap(if (l.m.arch == .m68k) try m68k_long.toInt(l, x.at, to.ty, to.signed, try l.temp(8, 8)) else try l.x87ToInt(x.at, to), to, null),
        .quad => {
            const name = if (to.ty.size() == 8) (if (to.signed) "__fixtfdi" else "__fixunstfdi") else if (to.signed or to.ty.size() < 4) "__fixtfsi" else "__fixunstfsi";
            const r: Rep = if (to.ty.size() == 8) i64_rep else i32_rep;
            const v = (try l.callNamed(name, r, &.{x}, &.{.quad})).v;
            return l.wrap(if (to.ty.size() < 4) try l.conv(.trunc, to.ty, .i32, v) else v, to, null);
        },
        .half => |k| return l.toInt(.{ .v = try half16.widen(l, k, x.v) }, f32_rep, to),
        .none, .mem => return error.Unsupported,
    }
}
fn resize(l: *Lower, v: V, from: Int, to: Ty) Error!V {
    if (from.ty == to) return v;
    if (from.ty.size() > to.size()) return l.conv(.trunc, to, from.ty, v);
    return l.conv(if (from.signed) .sext else .zext, to, from.ty, v);
}
/// Keeps an odd _BitInt extended to its type.
pub fn wrap(l: *Lower, v: V, to: Int, from: ?Int) Error!V {
    const spare = to.ty.bits() - @min(to.bits, to.ty.bits());
    if (spare == 0) return v;
    if (from) |i| if (i.bits < to.bits and (!i.signed or to.signed)) return v;
    return l.binc(if (to.signed) .sar else .shr, to.ty, try l.binc(.shl, to.ty, v, spare), spare);
}
pub fn wrapWide(l: *Lower, p: [2]V, to: Int) Error![2]V {
    const spare = 128 - @as(i64, to.bits);
    if (spare == 0) return p;
    return .{ p[0], try l.binc(if (to.signed) .sar else .shr, .i64, try l.binc(.shl, .i64, p[1], spare), spare) };
}

fn toWide(l: *Lower, x: Value, from: Rep, to: Int) Error![2]V {
    switch (from) {
        .int => |i| {
            const lo = try l.resize(x.v, i, .i64);
            return l.wrapWide(.{ lo, if (i.signed) try l.binc(.sar, .i64, lo, 63) else try l.con(.i64, 0) }, to);
        },
        .wide => return l.wrapWide(x.pair, to),
        .flt, .x87, .quad => {
            const name = switch (from) {
                .flt => |t| if (t == .f32) (if (to.signed) "__fixsfti" else "__fixunssfti") else if (to.signed) "__fixdfti" else "__fixunsdfti",
                .x87 => if (to.signed) "__fixxfti" else "__fixunsxfti",
                else => if (to.signed) "__fixtfti" else "__fixunstfti",
            };
            return l.wrapWide((try l.callNamed(name, .{ .wide = to }, &.{x}, &.{from})).pair, to);
        },
        .half => |k| return l.toWide(.{ .v = try half16.widen(l, k, x.v) }, f32_rep, to),
        else => return error.Unsupported,
    }
}

/// Numbers above the largest signed one are read after subtracting it.
fn floatToU64(l: *Lower, x: V, t: Ty) Error!V {
    const big = try l.floatCon(t, if (t == .f32) 0x5f00_0000 else 0x43e0_0000_0000_0000);
    const slot = try l.newSlot(8, 8);
    const high = try l.newBlock();
    const low = try l.newBlock();
    const end = try l.newBlock();
    try l.branch(try l.cmp(.uge, t, x, big), high, low, 1);
    l.cur = high;
    const y = try l.conv(.fptosi, .i64, t, try l.bin(.fsub, t, x, big));
    try l.store(.i64, try l.slotRef(slot), try l.bin(.xor, .i64, y, try l.con(.i64, std.math.minInt(i64))), false);
    try l.enter(end);
    l.cur = low;
    try l.store(.i64, try l.slotRef(slot), try l.conv(.fptosi, .i64, t, x), false);
    try l.enter(end);
    return l.load(.i64, try l.slotRef(slot), false);
}
fn u64ToFloat(l: *Lower, x: V, t: Ty) Error!V {
    const slot = try l.newSlot(8, 8);
    const high = try l.newBlock();
    const low = try l.newBlock();
    const end = try l.newBlock();
    try l.branch(try l.cmpc(.slt, .i64, x, 0), high, low, 1);
    l.cur = high;
    // Half of it, with the lost bit kept for the rounding.
    const half = try l.bin(.@"or", .i64, try l.binc(.shr, .i64, x, 1), try l.binc(.@"and", .i64, x, 1));
    const h = try l.conv(.sitofp, t, .i64, half);
    try l.store(t, try l.slotRef(slot), try l.bin(.fadd, t, h, h), false);
    try l.enter(end);
    l.cur = low;
    try l.store(t, try l.slotRef(slot), try l.conv(.sitofp, t, .i64, x), false);
    try l.enter(end);
    return l.load(t, try l.slotRef(slot), false);
}

pub fn convert(l: *Lower, x: Value, from: Rep, to: Rep) Error!Value {
    switch (to) {
        .none => return .none,
        .int => |i| return .{ .v = try l.toInt(x, from, i) },
        .wide => |i| return .{ .pair = try l.toWide(x, from, i) },
        .flt => |t| switch (from) {
            .int => |i| {
                if (i.ty == .i64 and !i.signed) return .{ .v = try l.u64ToFloat(x.v, t) };
                const wide: Ty = if (i.ty == .i64 or (i.ty == .i32 and !i.signed)) .i64 else .i32;
                return .{ .v = try l.conv(.sitofp, t, wide, try l.resize(x.v, i, wide)) };
            },
            .wide => |i| return l.callNamed(if (t == .f32) (if (i.signed) "__floattisf" else "__floatuntisf") else if (i.signed) "__floattidf" else "__floatuntidf", to, &.{x}, &.{from}),
            .flt => |s| return .{ .v = if (s == t) x.v else try l.conv(if (t == .f64) .fpext else .fptrunc, t, s, x.v) },
            .x87 => {
                if (l.m.arch == .m68k) return .{ .v = try m68k_long.toFloat(l, t, x.at, try l.temp(8, 8)) };
                const d = try l.temp(8, 8);
                try l.x87(if (t == .f32) "\tfldt (%rcx)\n\tfstps (%rax)\n" else "\tfldt (%rcx)\n\tfstpl (%rax)\n", d, x.at, null);
                return .{ .v = try l.load(t, d, false) };
            },
            .quad => return l.callNamed(if (t == .f32) "__trunctfsf2" else "__trunctfdf2", to, &.{x}, &.{from}),
            .half => |k| return l.convert(.{ .v = try half16.widen(l, k, x.v) }, f32_rep, to),
            else => return error.Unsupported,
        },
        .half => |k| return .{ .v = try half16.narrow(l, k, x, from) },
        .x87 => {
            if (l.m.arch == .m68k) {
                if (from == .x87) return x;
                const d = try l.temp(12, 4);
                const s = try l.temp(8, 8);
                switch (from) {
                    .flt => |t| try m68k_long.fromFloat(l, t, x.v, s, d),
                    .int => |i| try m68k_long.fromInt(l, try l.resize(x.v, i, .i64), i.signed or i.ty != .i64, s, d),
                    .wide => |i| return l.callNamed(if (i.signed) "__floattixf" else "__floatuntixf", to, &.{x}, &.{from}),
                    .quad => return l.callNamed("__trunctfxf2", to, &.{x}, &.{from}),
                    else => return error.Unsupported,
                }
                return .{ .at = d };
            }
            const d = try l.temp(16, 16);
            switch (from) {
                .x87 => return x,
                .flt => |t| {
                    const s = try l.temp(8, 8);
                    try l.store(t, s, x.v, false);
                    try l.x87(if (t == .f32) "\tflds (%rcx)\n\tfstpt (%rax)\n" else "\tfldl (%rcx)\n\tfstpt (%rax)\n", d, s, null);
                },
                .int => |i| {
                    const s = try l.temp(8, 8);
                    try l.store(.i64, s, try l.resize(x.v, i, .i64), false);
                    if (i.ty == .i64 and !i.signed) {
                        // The top bit was taken for a sign: add 2^64.
                        const c = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = try l.m.constant(&.{ 0, 0, 0, 0, 0, 0, 0x80, 0x5f }, 8) });
                        const top = if (l.ptr == .i64) "\tcmpq $0, (%rcx)\n" else "\tcmpl $0, 4(%rcx)\n";
                        try l.x87(try std.mem.concat(l.arena, u8, &.{ "\tfildll (%rcx)\n", top, "\tjns 1f\n\tfadds 4(%rdx)\n1:\tfstpt (%rax)\n" }), d, s, .{ .p = c });
                    } else try l.x87("\tfildll (%rcx)\n\tfstpt (%rax)\n", d, s, null);
                },
                .wide => |i| return l.callNamed(if (i.signed) "__floattixf" else "__floatuntixf", to, &.{x}, &.{from}),
                .quad => return l.callNamed("__trunctfxf2", to, &.{x}, &.{from}),
                .half => |k| return l.convert(.{ .v = try half16.widen(l, k, x.v) }, f32_rep, to),
                else => return error.Unsupported,
            }
            return .{ .at = d };
        },
        .quad => switch (from) {
            .quad => return x,
            .flt => |t| return l.callNamed(if (t == .f32) "__extendsftf2" else "__extenddftf2", to, &.{x}, &.{from}),
            .x87 => return l.callNamed("__extendxftf2", to, &.{x}, &.{from}),
            .int => |i| {
                // Where numbers without a sign have zeros above them, `callNamed` does not know of it.
                const zeros = !i.signed and i.ty == .i32 and machine.extendsZero(l.m.arch);
                const wide = i.ty == .i64 or zeros;
                const v = if (zeros) try l.conv(.zext, .i64, .i32, x.v) else if (wide) x.v else try l.resize(x.v, i, .i32);
                const signed = i.signed or i.ty.size() < 4 or zeros;
                return l.callNamed(if (wide) (if (signed) "__floatditf" else "__floatunditf") else if (signed) "__floatsitf" else "__floatunsitf", to, &.{.{ .v = v }}, &.{if (wide) i64_rep else i32_rep});
            },
            .wide => |i| return l.callNamed(if (i.signed) "__floattitf" else "__floatuntitf", to, &.{x}, &.{from}),
            .half => |k| return l.convert(.{ .v = try half16.widen(l, k, x.v) }, f32_rep, to),
            else => return error.Unsupported,
        },
        .mem => return error.Unsupported,
    }
}

/// Bytes of a long double of 80 bits, or of a float of 128.
pub fn longSize(l: *const Lower, rep: Rep) u32 {
    return if (rep == .x87 and l.ptr == .i32) 12 else 16;
}

/// Instructions of the x87: `rax` the result's address, `rcx` and `rdx` the operands'.
pub fn x87(l: *Lower, text: []const u8, d: Ref, a: Ref, b: ?Ref) Error!void {
    var args: [3][2]u32 = undefined;
    args[0] = .{ try l.addr(d), Loc.gp(0) };
    args[1] = .{ try l.addr(a), Loc.gp(1) };
    if (b) |x| args[2] = .{ try l.addr(x), Loc.gp(2) };
    _ = try l.x87Blob(text, args[0..if (b != null) 3 else 2], .{});
}
fn x87ToInt(l: *Lower, x: Ref, to: Int) Error!V {
    const d = try l.temp(16, 8);
    const cut = "\tfldt (%rcx)\n\tfnstcw 8(%rax)\n\tmovzwl 8(%rax), %edx\n\torl $0xc00, %edx\n\tmovw %dx, 10(%rax)\n\tfldcw 10(%rax)\n\tfistpll (%rax)\n\tfldcw 8(%rax)\n";
    const args = [_][2]u32{ .{ try l.addr(d), Loc.gp(0) }, .{ try l.addr(x), Loc.gp(1) } };
    if (to.ty != .i64 or to.signed) {
        _ = try l.x87Blob(cut, &args, .{ .gp = 1 << 2 });
        const v = try l.load(.i64, d, false);
        return if (to.ty == .i64) v else l.conv(.trunc, to.ty, .i64, v);
    }
    // From 2^63 up: without that bit, which comes back afterwards.
    const c = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = try l.m.constant(&.{ 0, 0, 0, 0x5f }, 4) });
    if (l.ptr == .i32) {
        const top = "\tfldt (%ecx)\n\tflds (%edx)\n\txorl %ecx, %ecx\n\tfucomi %st(1), %st\n\tja 1f\n\tfsubr %st(1), %st\n\tfxch %st(1)\n\tmovl $0x80000000, %ecx\n1:\tfstp %st(0)\n" ++
            "\tfnstcw 8(%eax)\n\tmovzwl 8(%eax), %edx\n\torl $0xc00, %edx\n\tmovw %dx, 10(%eax)\n\tfldcw 10(%eax)\n\tfistpll (%eax)\n\tfldcw 8(%eax)\n\txorl %ecx, 4(%eax)\n";
        _ = try l.blob(top, &.{ args[0], args[1], .{ c, Loc.gp(2) } }, .{ .gp = (1 << 1) | (1 << 2) });
        return l.load(.i64, d, false);
    }
    const text = "\tfldt (%rcx)\n\tflds (%rsi)\n\txorl %esi, %esi\n\tfucomi %st(1), %st\n\tja 1f\n\tfsubr %st(1), %st\n\tfxch %st(1)\n\tmovl $1, %esi\n1:\tfstp %st(0)\n" ++
        "\tfnstcw 8(%rax)\n\tmovzwl 8(%rax), %edx\n\torl $0xc00, %edx\n\tmovw %dx, 10(%rax)\n\tfldcw 10(%rax)\n\tfistpll (%rax)\n\tfldcw 8(%rax)\n\tshlq $63, %rsi\n\txorq %rsi, (%rax)\n";
    _ = try l.blob(text, &.{ args[0], args[1], .{ c, Loc.gp(6) } }, .{ .gp = (1 << 2) | (1 << 6) });
    return l.load(.i64, d, false);
}

/// 0 or 1 in 8 bits.
pub fn truth(l: *Lower, x: Value, rep: Rep) Error!V {
    return switch (rep) {
        .int => |i| l.cmpc(.ne, i.ty, x.v, 0),
        .wide => l.cmpc(.ne, .i64, try l.bin(.@"or", .i64, x.pair[0], x.pair[1]), 0),
        .flt => |t| l.cmp(.ne, t, x.v, try l.floatCon(t, 0)),
        .half => l.cmpc(.ne, .i16, try l.binc(.@"and", .i16, x.v, 0x7fff), 0),
        .x87, .quad => blk: {
            const zero = try l.temp(16, 16);
            try l.clear(zero, 16);
            break :blk l.compare(.not_equal_expr, rep, x, .{ .at = zero });
        },
        .none, .mem => error.Unsupported,
    };
}

// Arithmetic.

const Tag = std.meta.Tag(Node);

pub fn arith(l: *Lower, op: Tag, rep: Rep, a: Value, b: Value) Error!Value {
    switch (rep) {
        .int => |i| return .{ .v = try l.intArith(op, i, a.v, b.v) },
        .flt => |t| return .{ .v = try l.bin(switch (op) {
            .add_expr => .fadd,
            .sub_expr => .fsub,
            .mul_expr => .fmul,
            .div_expr => .fdiv,
            else => return error.Unsupported,
        }, t, a.v, b.v) },
        .wide => |i| return .{ .pair = if (l.site) |qt| try ubsan.wide(l, op, i, a.pair, b.pair, qt) else try l.wideArith(op, i, a.pair, b.pair) },
        .x87 => {
            if (l.m.arch == .m68k) {
                const d = try l.temp(12, 4);
                try m68k_long.arith(l, switch (op) {
                    .add_expr => .add,
                    .sub_expr => .sub,
                    .mul_expr => .mul,
                    .div_expr => .div,
                    else => return error.Unsupported,
                }, a.at, b.at, d);
                return .{ .at = d };
            }
            const d = try l.temp(16, 16);
            const ins = switch (op) {
                .add_expr => "fadd",
                .sub_expr => "fsub",
                .mul_expr => "fmul",
                .div_expr => "fdiv",
                else => return error.Unsupported,
            };
            // With the result on top of the stack the names of all assemblers agree.
            const text = try std.fmt.allocPrint(l.arena, "\tfldt (%rdx)\n\tfldt (%rcx)\n\t{s} %st(1), %st\n\tfstpt (%rax)\n\tfstp %st(0)\n", .{ins});
            try l.x87(text, d, a.at, b.at);
            return .{ .at = d };
        },
        .quad => return l.callNamed(switch (op) {
            .add_expr => "__addtf3",
            .sub_expr => "__subtf3",
            .mul_expr => "__multf3",
            .div_expr => "__divtf3",
            else => return error.Unsupported,
        }, .quad, &.{ a, b }, &.{ .quad, .quad }),
        .half => |k| return half16.arith(l, op, k, a, b),
        .none, .mem => return error.Unsupported,
    }
}

/// `arith` for an operation of the source, whose operands may be products of the same expression.
fn sourceArith(l: *Lower, op: Tag, rep: Rep, a: Value, b: Value) Error!Value {
    if (rep == .flt and (op == .add_expr or op == .sub_expr) and l.m.o.contract != .none and
        // `target("no-fma")` of this function.
        (!machine.isX86(l.m.arch) or l.m.features.fma))
    {
        if (opt.fuse.join(l.f, if (op == .add_expr) .fadd else .fsub, rep.flt, a.v, b.v, l.m.o.contract == .all)) |i| return .{ .v = try l.add(i) };
    }
    return l.arith(op, rep, a, b);
}

/// Whether coverage wants to hear of these.
fn traces(l: *const Lower, comptime what: enum { compare, divide, indirect }) bool {
    return @field(l.m.o.coverage, @tagName(what)) and !l.g.no_coverage;
}
fn intArith(l: *Lower, op: Tag, i: Int, a: V, b: V) Error!V {
    const ty = i.ty;
    const checked = l.site != null and opt.ubsan.overflowCheck(l, i.signed) != null;
    const o: ir.Op = switch (op) {
        .add_expr => .add,
        .sub_expr => .sub,
        .mul_expr => .mul,
        .bit_and_expr => return l.bin(.@"and", ty, a, b),
        .bit_or_expr => return l.bin(.@"or", ty, a, b),
        .bit_xor_expr => return l.bin(.xor, ty, a, b),
        .div_expr, .mod_expr => {
            if (l.site) |qt| {
                try opt.ubsan.division(l, i, a, b, qt);
                if (l.traces(.divide)) try opt.coverage.divided(l, i, b);
            }
            const div = op == .div_expr;
            return l.wrap(try l.bin(if (i.signed) (if (div) .sdiv else .srem) else if (div) .udiv else .urem, ty, a, b), i, null);
        },
        .shl_expr => return l.wrap(try l.bin(.shl, ty, a, b), i, null),
        .shr_expr => return l.bin(if (i.signed) .sar else .shr, ty, a, b),
        else => return error.Unsupported,
    };
    const r = try l.add(.{ .op = o, .ty = ty, .a = a, .b = b, .flags = .{ .nsw = i.signed and i.bits == ty.bits() and !l.m.o.wrapv and opt.ubsan.overflowCheck(l, true) == null } });
    if (checked) try ubsan.result(l, op, i, a, b, r, l.site.?);
    return l.wrap(r, i, null);
}

/// Whether `r`, the wrapped result, is not the true one. For integers as wide as their type.
pub fn overflows(l: *Lower, op: Tag, i: Int, a: V, b: V, r: V) Error!V {
    const ty = i.ty;
    switch (op) {
        .add_expr => {
            if (!i.signed) return l.cmp(.ult, ty, r, a);
            const x = try l.bin(.@"and", ty, try l.bin(.xor, ty, a, r), try l.bin(.xor, ty, b, r));
            return l.cmpc(.slt, ty, x, 0);
        },
        .sub_expr => {
            if (!i.signed) return l.cmp(.ult, ty, a, b);
            const x = try l.bin(.@"and", ty, try l.bin(.xor, ty, a, b), try l.bin(.xor, ty, a, r));
            return l.cmpc(.slt, ty, x, 0);
        },
        .mul_expr => {
            if (ty == .i64) {
                const h = try l.bin(if (i.signed) .mulhs else .mulhu, ty, a, b);
                if (!i.signed) return l.cmpc(.ne, ty, h, 0);
                return l.cmp(.ne, ty, h, try l.binc(.sar, ty, r, 63));
            }
            const e: ir.Op = if (i.signed) .sext else .zext;
            const w = try l.bin(.mul, .i64, try l.conv(e, .i64, ty, a), try l.conv(e, .i64, ty, b));
            return l.cmp(.ne, .i64, w, try l.conv(e, .i64, ty, r));
        },
        else => return error.Unsupported,
    }
}

pub fn wideArith(l: *Lower, op: Tag, i: Int, a: [2]V, b: [2]V) Error![2]V {
    const t: Ty = .i64;
    switch (op) {
        .bit_and_expr, .bit_or_expr, .bit_xor_expr => {
            const o: ir.Op = switch (op) {
                .bit_and_expr => .@"and",
                .bit_or_expr => .@"or",
                else => .xor,
            };
            return .{ try l.bin(o, t, a[0], b[0]), try l.bin(o, t, a[1], b[1]) };
        },
        .add_expr => {
            const lo = try l.bin(.add, t, a[0], b[0]);
            const carry = try l.conv(.zext, t, .i8, try l.cmp(.ult, t, lo, a[0]));
            return l.wrapWide(.{ lo, try l.bin(.add, t, try l.bin(.add, t, a[1], b[1]), carry) }, i);
        },
        .sub_expr => {
            const borrow = try l.conv(.zext, t, .i8, try l.cmp(.ult, t, a[0], b[0]));
            return l.wrapWide(.{ try l.bin(.sub, t, a[0], b[0]), try l.bin(.sub, t, try l.bin(.sub, t, a[1], b[1]), borrow) }, i);
        },
        .mul_expr => {
            const h = try l.bin(.mulhu, t, a[0], b[0]);
            const x = try l.bin(.add, t, try l.bin(.mul, t, a[0], b[1]), try l.bin(.mul, t, a[1], b[0]));
            return l.wrapWide(.{ try l.bin(.mul, t, a[0], b[0]), try l.bin(.add, t, h, x) }, i);
        },
        .div_expr, .mod_expr => {
            const name = if (op == .div_expr) (if (i.signed) "__divti3" else "__udivti3") else if (i.signed) "__modti3" else "__umodti3";
            const r: Rep = .{ .wide = i };
            return l.wrapWide((try l.callNamed(name, r, &.{ .{ .pair = a }, .{ .pair = b } }, &.{ r, r })).pair, i);
        },
        .shl_expr, .shr_expr => {
            // The count is small: its lower half says all.
            const n = b[0];
            const far = try l.cmpc(.ne, t, try l.binc(.@"and", t, n, 64), 0);
            const k = try l.binc(.@"and", t, n, 63);
            const left = op == .shl_expr;
            const from = if (left) a[0] else a[1];
            const into_ = if (left) a[1] else a[0];
            const o: ir.Op = if (left) .shl else .shr;
            const back: ir.Op = if (left) .shr else .shl;
            // What crosses over: shifted by 1 and then by 63 - k, so that k = 0 gives nothing.
            const cross = try l.bin(back, t, try l.binc(back, t, from, 1), try l.binc(.xor, t, k, 63));
            const near_into = try l.bin(.@"or", t, try l.bin(o, t, into_, k), cross);
            const edge: ir.Op = if (!left and i.signed) .sar else o;
            const near_from = try l.bin(edge, t, from, k);
            const rest = if (!left and i.signed) try l.binc(.sar, t, from, 63) else try l.con(t, 0);
            const r_into = try l.sel(t, far, near_from, near_into);
            const r_from = try l.sel(t, far, rest, near_from);
            return l.wrapWide(if (left) .{ r_from, r_into } else .{ r_into, r_from }, i);
        },
        else => return error.Unsupported,
    }
}

/// 0 or 1 in 8 bits.
pub fn compare(l: *Lower, op: Tag, rep: Rep, a: Value, b: Value) Error!V {
    const signed = switch (rep) {
        .int, .wide => |i| i.signed,
        else => false,
    };
    const cc: Cc = switch (op) {
        .equal_expr => .eq,
        .not_equal_expr => .ne,
        .less_than_expr => if (signed) .slt else .ult,
        .less_than_equal_expr => if (signed) .sle else .ule,
        .greater_than_expr => if (signed) .sgt else .ugt,
        .greater_than_equal_expr => if (signed) .sge else .uge,
        else => return error.Unsupported,
    };
    switch (rep) {
        .int => |i| return l.cmp(cc, i.ty, a.v, b.v),
        .flt => |t| return l.cmp(cc, t, a.v, b.v),
        .wide => {
            if (cc == .eq or cc == .ne) {
                const x = try l.bin(.@"or", .i64, try l.bin(.xor, .i64, a.pair[0], b.pair[0]), try l.bin(.xor, .i64, a.pair[1], b.pair[1]));
                return l.cmpc(cc, .i64, x, 0);
            }
            // The upper halves decide unless they are equal.
            const low: Cc = switch (cc) {
                .slt => .ult,
                .sle => .ule,
                .sgt => .ugt,
                .sge => .uge,
                else => cc,
            };
            const same = try l.cmp(.eq, .i64, a.pair[1], b.pair[1]);
            return l.sel(.i8, same, try l.cmp(low, .i64, a.pair[0], b.pair[0]), try l.cmp(cc, .i64, a.pair[1], b.pair[1]));
        },
        .x87 => {
            if (l.m.arch == .m68k) return m68k_long.compare(l, cc, a.at, b.at);
            // Unordered sets carry: only "above" and "above or equal" are safe.
            const swap = cc == .ult or cc == .ule;
            const take = switch (cc) {
                .eq => "\tsetnp %cl\n\tsete %al\n\tandb %cl, %al\n",
                .ne => "\tsetp %cl\n\tsetne %al\n\torb %cl, %al\n",
                .ugt, .ult => "\tseta %al\n",
                else => "\tsetae %al\n",
            };
            const text = try std.fmt.allocPrint(l.arena, "\tfldt (%rdx)\n\tfldt (%rcx)\n\tfucomip %st(1), %st\n\tfstp %st(0)\n{s}", .{take});
            const x = try l.addr(if (swap) b.at else a.at);
            const y = try l.addr(if (swap) a.at else b.at);
            return (try l.x87Blob(text, &.{ .{ x, Loc.gp(1) }, .{ y, Loc.gp(2) } }, .{ .gp = 2, .ret = .{ .{ .ty = .i8, .loc = Loc.gp(0) }, .{} } }))[0];
        },
        .quad => {
            const name, const c: Cc = switch (cc) {
                .eq => .{ "__eqtf2", .eq },
                .ne => .{ "__netf2", .ne },
                .ult => .{ "__lttf2", .slt },
                .ule => .{ "__letf2", .sle },
                .ugt => .{ "__gttf2", .sgt },
                else => .{ "__getf2", .sge },
            };
            // SPARC's say 1 where it is so.
            return l.cmpc(if (l.m.arch == .sparc64) .ne else c, .i32, (try l.callNamed(name, i32_rep, &.{ a, b }, &.{ .quad, .quad })).v, 0);
        },
        .half => |k| return l.compare(op, f32_rep, .{ .v = try half16.widen(l, k, a.v) }, .{ .v = try half16.widen(l, k, b.v) }),
        .none, .mem => return error.Unsupported,
    }
}

pub fn negate(l: *Lower, rep: Rep, x: Value) Error!Value {
    switch (rep) {
        .int => |i| return .{ .v = try l.intArith(.sub_expr, i, try l.con(i.ty, 0), x.v) },
        .flt => |t| return .{ .v = try l.un(.fneg, t, x.v) },
        .wide => |i| {
            const z = try l.con(.i64, 0);
            return .{ .pair = try l.wideArith(.sub_expr, i, .{ z, z }, x.pair) };
        },
        .x87, .quad => {
            const d = try l.temp(16, 16);
            try l.copy(d, x.at, l.longSize(rep));
            const top: i64 = if (l.isBig()) 0 else if (rep == .x87) 9 else 15;
            const b = try l.load(.i8, at(d, top), false);
            try l.store(.i8, at(d, top), try l.binc(.xor, .i8, b, 0x80), false);
            return .{ .at = d };
        },
        .half => return .{ .v = try l.binc(.xor, .i16, x.v, -0x8000) },
        .none, .mem => return error.Unsupported,
    }
}

// Complex numbers: two parts, one behind the other.

const Complex = struct { part: QualType, rep: Rep, size: i64 };
pub fn complexOf(l: *const Lower, qt: QualType) ?Complex {
    const c = l.bare(qt).get(l.comp, .complex) orelse return null;
    return .{ .part = c, .rep = l.repOf(c), .size = @intCast(c.sizeof(l.comp)) };
}
fn halves(l: *Lower, c: Complex, r: Ref) Error![2]Value {
    return .{ try l.readRep(c.rep, r, false), try l.readRep(c.rep, at(r, c.size), false) };
}
pub fn join(l: *Lower, c: Complex, re: Value, im: Value) Error!Value {
    const t = try l.temp(@intCast(2 * c.size), 16);
    try l.write(c.part.unqualified(), t, re);
    try l.write(c.part.unqualified(), at(t, c.size), im);
    return .{ .at = t };
}
fn complexArith(l: *Lower, node: Node.Index, op: Tag, c: Complex, x: Ref, y: Ref) Error!Value {
    const a = try l.halves(c, x);
    const b = try l.halves(c, y);
    switch (op) {
        .add_expr, .sub_expr => return l.join(c, try l.arith(op, c.rep, a[0], b[0]), try l.arith(op, c.rep, a[1], b[1])),
        .mul_expr, .div_expr => {
            const mul = op == .mul_expr;
            const name = switch (c.rep) {
                .flt => |t| if (t == .f32) (if (mul) "__mulsc3" else "__divsc3") else if (mul) "__muldc3" else "__divdc3",
                .x87 => if (mul) "__mulxc3" else "__divxc3",
                .quad => if (mul) "__multc3" else "__divtc3",
                .int, .wide => {
                    if (!mul) {
                        // By the length of the divisor squared, as GCC computes it.
                        const d = try l.arith(.add_expr, c.rep, try l.arith(.mul_expr, c.rep, b[0], b[0]), try l.arith(.mul_expr, c.rep, b[1], b[1]));
                        const x_ = try l.arith(.add_expr, c.rep, try l.arith(.mul_expr, c.rep, a[0], b[0]), try l.arith(.mul_expr, c.rep, a[1], b[1]));
                        const y_ = try l.arith(.sub_expr, c.rep, try l.arith(.mul_expr, c.rep, a[1], b[0]), try l.arith(.mul_expr, c.rep, a[0], b[1]));
                        return l.join(c, try l.arith(.div_expr, c.rep, x_, d), try l.arith(.div_expr, c.rep, y_, d));
                    }
                    const re = try l.arith(.sub_expr, c.rep, try l.arith(.mul_expr, c.rep, a[0], b[0]), try l.arith(.mul_expr, c.rep, a[1], b[1]));
                    const im = try l.arith(.add_expr, c.rep, try l.arith(.mul_expr, c.rep, a[0], b[1]), try l.arith(.mul_expr, c.rep, a[1], b[0]));
                    return l.join(c, re, im);
                },
                .half => {
                    // With `float`, and then rounded.
                    const f: Complex = .{ .part = .float, .rep = f32_rep, .size = 4 };
                    const to = try QualType.toComplex(.float, l.comp);
                    var w: [2]Ref = undefined;
                    for ([_][2]Value{ a, b }, &w) |p, *r| r.* = (try l.join(f, try l.convert(p[0], c.rep, f32_rep), try l.convert(p[1], c.rep, f32_rep))).at;
                    const r = try l.halves(f, (try l.complexCall(to, if (mul) "__mulsc3" else "__divsc3", f, try l.halves(f, w[0]), try l.halves(f, w[1]))).at);
                    return l.join(c, try l.convert(r[0], f32_rep, c.rep), try l.convert(r[1], f32_rep, c.rep));
                },
                else => return l.no(node, "this complex type"),
            };
            return l.complexCall(node.qt(l.tree), name, c, a, b);
        },
        else => return l.no(node, "this operation on complex numbers"),
    }
}
/// A function of compiler_rt for two complex numbers.
fn complexCall(l: *Lower, qt: QualType, name: []const u8, c: Complex, a: [2]Value, b: [2]Value) Error!Value {
    var args: [4]Arg = undefined;
    const t = try l.abiRep(c.rep, 0);
    for ([_]Value{ a[0], a[1], b[0], b[1] }, 0..) |v, i| args[i] = .{ .x = v, .qt = null, .t = t };
    // For the library it is a structure.
    const back = if (l.m.arch != .sparc) try l.abiType(qt) else blk: {
        var x = try l.abiRep(.mem, @intCast(2 * c.size));
        x.aggregate = true;
        break :blk x;
    };
    return l.call(.{ .sym = try l.m.library(name) }, l.m.abi, false, .mem, back, &args, false, null);
}

// Vectors: lane by lane, in memory. The optimizer may join the lanes again.

/// `bits`: of `bool`, one bit for each: the lanes are the bytes they are in.
const Vector = struct { elem: QualType, rep: Rep, size: i64, len: u32, bits: bool = false };
pub fn vectorOf(l: *const Lower, qt: QualType) ?Vector {
    const v = qt.get(l.comp, .vector) orelse return null;
    if (v.elem.is(l.comp, .bool)) return .{ .elem = v.elem, .rep = .{ .int = .{ .ty = .i8, .bits = 8, .signed = false } }, .size = 1, .len = (v.len + 7) / 8, .bits = true };
    return .{ .elem = v.elem, .rep = l.repOf(v.elem), .size = @intCast(v.elem.sizeof(l.comp)), .len = v.len };
}
/// `of`: the operands' type.
fn vectorBinary(l: *Lower, node: Node.Index, op: Tag, x: Ref, y: Ref, v: Vector, of: QualType) Error!Value {
    const qt = node.qt(l.tree);
    if (!v.bits) {
        if (try vectors.binary(l, op, x, y, of)) |w| return w;
        if (try recipes.binary(l, op, v.rep, v.len, @as(u64, @intCast(v.size)) * v.len, x, y)) |w| return w;
    }
    const t = try l.temp(qt.sizeof(l.comp), 16);
    const r = l.vectorOf(qt) orelse return l.no(node, "this operation on vectors");
    if (v.bits or r.bits) switch (op) {
        .bit_and_expr, .bit_or_expr, .bit_xor_expr, .bit_and_assign_expr, .bit_or_assign_expr, .bit_xor_assign_expr => {},
        else => return l.no(node, "this operation on vectors of bool"),
    };
    for (0..v.len) |i| {
        const off = @as(i64, @intCast(i)) * v.size;
        const a = try l.readRep(v.rep, at(x, off), false);
        const b = try l.readRep(v.rep, at(y, off), false);
        const res: Value = switch (op) {
            .equal_expr, .not_equal_expr, .less_than_expr, .less_than_equal_expr, .greater_than_expr, .greater_than_equal_expr => .{
                // All bits set where it holds.
                .v = try l.un(.neg, r.rep.int.ty, try l.toInt(.{ .v = try l.compare(op, v.rep, a, b) }, .{ .int = .{ .ty = .i8, .bits = 8, .signed = false } }, r.rep.int)),
            },
            else => try l.arith(op, v.rep, a, b),
        };
        try l.writeRep(r.rep, at(t, @as(i64, @intCast(i)) * r.size), res, false, @intCast(r.size));
    }
    return .{ .at = t };
}

/// `!a`, `a && b` and `a || b`: both sides are evaluated, and every lane is 0 or has all bits set.
fn vectorLogic(l: *Lower, node: Node.Index, lhs: Node.Index, rhs: ?Node.Index, both: bool) Error!Value {
    const qt = node.qt(l.tree);
    const r = l.vectorOf(qt) orelse return l.no(node, "this operation on vectors");
    const v = l.vectorOf(lhs.qt(l.tree)) orelse return l.no(node, "this operation on vectors");
    if (r.rep != .int or r.len != v.len or r.bits or v.bits) return l.no(node, "this operation on vectors");
    const x = (try l.expr(lhs)).at;
    const y = if (rhs) |b| (try l.expr(b)).at else x;
    const w = if (rhs) |b| l.vectorOf(b.qt(l.tree)) orelse return l.no(node, "this operation on vectors") else v;
    const t = try l.temp(qt.sizeof(l.comp), 16);
    for (0..v.len) |i| {
        const k: i64 = @intCast(i);
        const a = try l.truth(try l.readRep(v.rep, at(x, k * v.size), false), v.rep);
        const c = if (rhs == null)
            try l.binc(.xor, .i8, a, 1)
        else
            try l.bin(if (both) .@"and" else .@"or", .i8, a, try l.truth(try l.readRep(w.rep, at(y, k * w.size), false), w.rep));
        const ty = r.rep.int.ty;
        const wide = if (ty == .i8) c else try l.conv(.zext, ty, .i8, c);
        try l.store(ty, at(t, k * r.size), try l.un(.neg, ty, wide), false);
    }
    return .{ .at = t };
}

// Lvalues.

pub fn localRef(l: *Lower, x: Local) Error!Ref {
    return switch (x) {
        .slot => |s| l.slotRef(s),
        .aligned => |s| .{ .p = try l.binc(.@"and", l.ptr, try l.binc(.add, l.ptr, try l.addr(try l.slotRef(s.slot)), s.alignment - 1), -@as(i64, s.alignment)) },
        .pointer => |s| .{ .p = try l.load(l.ptr, try l.slotRef(s), false) },
        .caller => |off| .{ .p = try l.incoming(), .off = off },
    };
}

fn declRef(l: *Lower, node: Node.Index, decl: Node.Index) Error!Ref {
    if (l.locals.get(decl)) |x| return l.localRef(x);
    if (try l.m.globalOf(decl)) |g| {
        if (g.thread_local) return .{ .p = try l.threadLocal(g.link, g.isDefined(), g.isLocal(), g.tls_model, g) };
        return .{ .p = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = try l.m.symOf(g) }) };
    }
    switch (decl.get(l.tree)) {
        .variable => |v| if (v.storage_class == .static) {
            const s = try l.m.staticOf(decl, l.tree.tokSlice(v.name_tok), v.qt, v.initializer, v.thread_local);
            if (s.thread_local) return .{ .p = try l.threadLocal(s.link, true, true, null, null) };
            return .{ .p = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = s.sym }) };
        } else {
            // A jump may come before the declaration: `goto` or `case` over it.
            const s = try l.declareLocal(decl, v);
            return l.localRef(s);
        },
        else => return l.no(node, "this name"),
    }
}

/// The address of a variable of the running thread.
fn threadLocal(l: *Lower, link: []const u8, defined: bool, local: bool, model0: ?aro.Attribute.Args.TlsModel, g: ?*Module.Global) Error!V {
    const m = l.m;
    if (g) |x| try m.need(x);
    if (m.o.emulated_tls) {
        const about = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = if (g) |x| try m.symOf(x) else try m.symNamed(link, false) });
        return (try l.callNamed("__emutls_get_address", l.ptrRep(), &.{.{ .v = about }}, &.{l.ptrRep()})).v;
    }
    const shared = m.o.pic and !m.o.pie;
    const model = model0 orelse (m.o.tls_model orelse @as(aro.Attribute.Args.TlsModel, if (shared) .@"global-dynamic" else if (defined or local) .@"local-exec" else .@"initial-exec"));
    const t = try machine.threadLocal(m, try m.quoted(link), model);
    return (try l.blob(t.text, &.{}, .{ .gp = t.changed.gp, .sse = t.changed.sse, .stack = t.stack, .ret = .{ .{ .ty = l.ptr, .loc = l.reg(0) }, .{} } }))[0];
}

fn member(l: *Lower, base: Ref, qt: QualType, record: QualType, index: u32) Error!LVal {
    const r = record.getRecord(l.comp) orelse return error.Unsupported;
    const x = r.fields[index];
    const width = x.bit_width.unpack() orelse {
        var ref = at(base, @intCast(x.layout.offset_bits / 8));
        // In a packed record a member may be anywhere.
        var there: u64 = @min(record.alignof(l.comp), @as(u64, 1) << @intCast(@min(6, @ctz(x.layout.offset_bits / 8))));
        if (base.loose != 0) there = @min(there, base.loose);
        if (there < @min(8, qt.sizeofOrNull(l.comp) orelse 1) and there < qt.unqualified().alignof(l.comp)) ref.loose = @intCast(there);
        return .{ .ref = ref, .qt = qt };
    };
    if (width == 0) return error.Unsupported;
    const size = record.sizeof(l.comp);
    const first = x.layout.offset_bits;
    // The smallest integer in its natural place that holds all of it.
    for ([_]u32{ 1, 2, 4, 8 }) |n| {
        const start = first / (8 * n) * n;
        if (first + width <= (start + n) * 8 and start + n <= size) {
            var ref = at(base, @intCast(start));
            const most = record.alignof(l.comp);
            if (most < n and (ref.loose == 0 or ref.loose > most)) ref.loose = @intCast(most);
            return .{ .ref = ref, .qt = qt, .bits = .{ .shift = @intCast(if (l.isBig()) start * 8 + n * 8 - first - width else first - start * 8), .width = width, .unit = .int(n) } };
        }
    }
    return .{ .ref = at(base, @intCast(first / 8)), .qt = qt, .bits = .{ .shift = @intCast(first % 8), .width = width, .unit = .void } };
}

pub fn lval(l: *Lower, node: Node.Index) Error!LVal {
    return l.lvalFor(node, false);
}
/// What `node` names is about to be read, written to, or a part of it named.
fn lvalUsed(l: *Lower, node: Node.Index, use: opt.ubsan.Use) Error!LVal {
    const r = try l.lvalFor(node, true);
    try ubsan.reach(l, node, use, r);
    return r;
}
/// `used`: more than its address is wanted.
fn lvalFor(l: *Lower, node: Node.Index, used: bool) Error!LVal {
    const qt = node.qt(l.tree);
    switch (node.get(l.tree)) {
        .paren_expr => |x| return l.lvalFor(x.operand, used),
        .generic_expr => |x| return l.lvalFor(x.chosen, used),
        .generic_association_expr => |x| return l.lvalFor(x.expr, used),
        .generic_default_expr => |x| return l.lvalFor(x.expr, used),
        .builtin_choose_expr => |x| {
            const c = l.tree.value_map.get(x.cond) orelse return l.no(node, "this condition");
            return l.lvalFor(if (c.toBool(l.comp)) x.then_expr else x.else_expr, used);
        },
        .decl_ref_expr => |x| return .{ .ref = try l.declRef(node, x.decl), .qt = qt },
        .deref_expr => |x| return .{ .ref = .{ .p = (try l.expr(x.operand)).v }, .qt = qt },
        .member_access_expr => |x| {
            const b = try l.lvalUsed(x.base, .member_access);
            return l.member(b.ref, qt, x.base.qt(l.tree), x.member_index);
        },
        .member_access_ptr_expr => |x| {
            const p = (try l.expr(x.base)).v;
            const record = x.base.qt(l.tree).childType(l.comp);
            try ubsan.through(l, node, p, record);
            return l.member(.{ .p = p }, qt, record, x.member_index);
        },
        .array_access_expr => |x| {
            const bq = x.base.qt(l.tree);
            if (bq.is(l.comp, .vector)) {
                const b = try l.lval(x.base);
                if (l.vectorOf(bq).?.bits) return bitOf(l, b.ref, qt, l.intConst(x.index) orelse return l.no(node, "a variable index into a vector of bool"));
                if (l.intConst(x.index)) |k| if (l.isPure(x.index) and k >= 0 and k < 4096) return .{ .ref = at(b.ref, k * @as(i64, @intCast(qt.sizeof(l.comp)))), .qt = qt };
                const p = try l.pointerAdd(try l.addr(b.ref), null, x.index, qt, false, node, used);
                return .{ .ref = .{ .p = p }, .qt = qt };
            }
            const swap = bq.get(l.comp, .pointer) == null;
            const base = if (swap) x.index else x.base;
            const p = (try l.expr(base)).v;
            const i = if (swap) x.base else x.index;
            // A constant index is an offset.
            if (l.intConst(i)) |k| if (l.isPure(i)) if (l.fixedSize(qt)) |n| {
                const off, const over = @mulWithOverflow(k, @as(i64, @intCast(n)));
                if (over == 0 and try ubsan.constantIndex(l, node, base, i, p, k, off, !used)) return .{ .ref = .{ .p = p, .off = off }, .qt = qt };
            };
            return .{ .ref = .{ .p = try l.pointerAdd(p, base, i, qt, false, node, used) }, .qt = qt };
        },
        .string_literal_expr => return .{ .ref = .{ .p = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = try l.m.string(node) }) }, .qt = qt },
        .compound_literal_expr => |x| {
            if (x.storage_class == .static) {
                const s = try l.m.staticOf(node, "__compoundliteral", x.qt, x.initializer, x.thread_local);
                if (x.thread_local) return .{ .ref = .{ .p = try l.threadLocal(s.link, true, true, null, null) }, .qt = qt };
                return .{ .ref = .{ .p = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = s.sym }) }, .qt = qt };
            }
            const slot = l.marked(try l.objectSlot(qt.sizeof(l.comp), @max(@min(8, machine.stackAlign(l.m.arch)), qt.alignof(l.comp))), qt);
            try l.initialize(try l.slotRef(slot), qt, x.initializer);
            return .{ .ref = try l.slotRef(slot), .qt = qt };
        },
        .real_expr, .imag_expr => |x| {
            const b = try l.lval(x.operand);
            const c = l.complexOf(x.operand.qt(l.tree)) orelse return b;
            return .{ .ref = if (node.get(l.tree) == .imag_expr) at(b.ref, c.size) else b.ref, .qt = qt };
        },
        .compound_assign_dummy_expr => return l.assign_to orelse error.Unsupported,
        .default_init_expr => return .{ .ref = .{ .p = try l.con(l.ptr, 0) }, .qt = qt },
        .cast => |c| switch (c.kind) {
            .no_op, .bitcast => if (l.tree.isLval(c.operand) and l.repOf(qt) == .mem) {
                const b = try l.lval(c.operand);
                return .{ .ref = b.ref, .qt = qt };
            },
            else => {},
        },
        else => {},
    }
    // A record that is no lvalue, such as the result of a call.
    const x = try l.expr(node);
    return .{ .ref = try l.inMemory(qt, x), .qt = qt };
}

/// An element of a vector of `bool`.
fn bitOf(_: *Lower, r: Ref, qt: QualType, index: i64) Error!LVal {
    if (index < 0) return error.Unsupported;
    return .{ .ref = at(r, @divFloor(index, 8)), .qt = qt, .bits = .{ .shift = @intCast(@mod(index, 8)), .width = 1, .unit = .i8 } };
}
/// `p`, the value of `base`, plus `index` elements of type `elem`. `node` is the whole expression,
/// and `used`: the element, not only its address.
fn pointerAdd(l: *Lower, p: V, base: ?Node.Index, index: Node.Index, elem: QualType, minus: bool, node: Node.Index, used: bool) Error!V {
    const iq = index.qt(l.tree);
    const t = l.ptr;
    const x = try l.expr(index);
    const i = try l.toInt(x, l.repOf(iq), l.ptrDiff());
    const n = if (l.fixedSize(elem)) |size| blk: {
        if (size == 1) break :blk i;
        if (size != 0 and std.math.isPowerOfTwo(size)) break :blk try l.binc(.shl, t, i, std.math.log2_int(u64, size));
        break :blk if (size <= std.math.maxInt(i32)) try l.binc(.mul, t, i, @intCast(size)) else try l.bin(.mul, t, i, try l.con(t, @intCast(size)));
    } else try l.bin(.mul, t, i, try l.sizeOf(elem));
    const r = try l.bin(if (minus) .sub else .add, t, p, n);
    if (base) |b| try ubsan.moved(l, node, b, p, r, i, n, x, iq, elem, minus, !used);
    return r;
}

pub fn get(l: *Lower, x: LVal) Error!Value {
    const rep = l.repOf(x.qt);
    const b = x.bits orelse {
        if (x.qt.is(l.comp, .atomic)) return l.atomicLoad(x);
        const v = try l.read(x.qt, x.ref);
        if (l.isBool(x.qt)) try opt.ubsan.boolean(l, v.v, x.qt);
        return v;
    };
    const vol = x.qt.@"volatile";
    const i = if (rep == .int) rep.int else return error.Unsupported;
    if (b.unit != .void) {
        const n = b.unit.bits();
        const v = try l.load(b.unit, x.ref, vol);
        // To the top, and down again with the sign or zeros.
        const wide: Int = .{ .ty = b.unit, .bits = @intCast(n), .signed = i.signed };
        const up = if (b.shift + b.width == n) v else try l.binc(.shl, b.unit, v, n - b.shift - b.width);
        const r = if (b.width == n) up else try l.binc(if (i.signed) .sar else .shr, b.unit, up, n - b.width);
        return .{ .v = try l.resize(r, wide, i.ty) };
    }
    // Packed over nine bytes or up to the end of the record: byte by byte.
    var r = try l.con(.i64, 0);
    const bytes = (b.shift + b.width + 7) / 8;
    for (0..bytes) |k| {
        const v = try l.conv(.zext, .i64, .i8, try l.load(.i8, at(x.ref, @intCast(k)), vol));
        const to = if (l.isBig()) @as(i64, b.shift + b.width) - @as(i64, @intCast(8 * (k + 1))) else @as(i64, @intCast(8 * k)) - b.shift;
        r = try l.bin(.@"or", .i64, r, if (to == 0) v else if (to > 0) try l.binc(.shl, .i64, v, to) else try l.binc(.shr, .i64, v, -to));
    }
    const spare = 64 - b.width;
    if (spare != 0) r = try l.binc(if (i.signed) .sar else .shr, .i64, try l.binc(.shl, .i64, r, spare), spare);
    return .{ .v = try l.resize(r, .{ .ty = .i64, .bits = 64, .signed = i.signed }, i.ty) };
}

/// Stores; the result is the value the object has then.
pub fn set(l: *Lower, x: LVal, v: Value) Error!Value {
    const rep = l.repOf(x.qt);
    const b = x.bits orelse {
        if (x.qt.is(l.comp, .atomic)) {
            try l.atomicStore(x, v);
            return v;
        }
        try l.write(x.qt, x.ref, v);
        return if (rep.isMem()) .{ .at = x.ref } else v;
    };
    const vol = x.qt.@"volatile";
    const i = if (rep == .int) rep.int else return error.Unsupported;
    if (b.unit != .void) {
        const u = b.unit;
        const n = u.bits();
        const mask: i64 = if (b.width >= 64) -1 else (@as(i64, 1) << @intCast(b.width)) -% 1;
        const nv = try l.resize(v.v, i, u);
        if (b.width == n) {
            try l.store(u, x.ref, nv, vol);
        } else {
            const old = try l.load(u, x.ref, vol);
            const keep = try l.bin(.@"and", u, old, try l.con(u, ~(mask << @intCast(b.shift))));
            const put = try l.binc(.shl, u, try l.bin(.@"and", u, nv, try l.con(u, mask)), b.shift);
            try l.store(u, x.ref, try l.bin(.@"or", u, keep, put), vol);
        }
    } else {
        const w = try l.resize(v.v, i, .i64);
        const bytes = (b.shift + b.width + 7) / 8;
        for (0..bytes) |k| {
            const big = l.isBig();
            // The bits of the field behind this byte; below 0: of the byte behind the field.
            const behind = @as(i64, b.shift + b.width) - @as(i64, @intCast(8 * (k + 1)));
            const from = if (big) behind else @as(i64, @intCast(8 * k)) - b.shift;
            const part = if (from >= 0) try l.binc(.shr, .i64, w, from) else try l.binc(.shl, .i64, w, -from);
            const p = try l.conv(.trunc, .i8, .i64, part);
            const lo: u32 = if (big) @intCast(@max(0, -behind)) else if (k == 0) b.shift else 0;
            const hi: u32 = if (big) (if (k == 0) 8 - b.shift else 8) else @min(8, b.shift + b.width - 8 * @as(u32, @intCast(k)));
            const mask = ((@as(u32, 1) << @intCast(hi)) - 1) & ~((@as(u32, 1) << @intCast(lo)) - 1);
            const r = at(x.ref, @intCast(k));
            if (mask == 0xff) {
                try l.store(.i8, r, p, vol);
            } else {
                const keep = try l.binc(.@"and", .i8, try l.load(.i8, r, vol), ~@as(i64, mask));
                try l.store(.i8, r, try l.bin(.@"or", .i8, keep, try l.binc(.@"and", .i8, p, mask)), vol);
            }
        }
    }
    // What was cut off is gone from the value too.
    const spare = i.ty.bits() - b.width;
    if (spare == 0) return v;
    return .{ .v = try l.binc(if (i.signed) .sar else .shr, i.ty, try l.binc(.shl, i.ty, v.v, spare), spare) };
}

// _Atomic objects.

fn atomicType(l: *Lower, qt: QualType) Error!Ty {
    const n = qt.sizeof(l.comp);
    return switch (n) {
        1, 2, 4, 8 => .int(@intCast(n)),
        else => l.m.fail(l.g.tok, "atomic objects of {d} bytes are not supported yet", .{n}),
    };
}
pub fn toBits(l: *Lower, qt: QualType, t: Ty, x: Value) Error!V {
    switch (x) {
        .v => |v| {
            const ty = l.f.typeOf(v);
            return if (ty.isSse()) l.conv(.bitcast, t, ty, v) else v;
        },
        .at => |r| return l.load(t, r, false),
        .pair, .none => return l.m.fail(l.g.tok, "atomic objects of {d} bytes are not supported yet", .{qt.sizeof(l.comp)}),
    }
}
pub fn fromBits(l: *Lower, qt: QualType, t: Ty, v: V) Error!Value {
    switch (l.repOf(qt)) {
        .int, .half => return .{ .v = v },
        .flt => |x| return .{ .v = try l.conv(.bitcast, x, t, v) },
        else => {
            const r = try l.temp(8, 8);
            try l.store(t, r, v, false);
            return .{ .at = r };
        },
    }
}
pub fn atomicLoadBits(l: *Lower, t: Ty, r: Ref) Error!V {
    const v = try l.add(.{ .op = .load, .ty = t, .a = try l.addr(r), .flags = .{ .@"volatile" = true, .ordered = true } });
    _ = try l.add(.{ .op = .fence });
    return v;
}
pub fn atomicStoreBits(l: *Lower, t: Ty, r: Ref, v: V, strict: bool) Error!void {
    if (strict and machine.isX86(l.m.arch)) {
        _ = try l.add(.{ .op = .swap, .ty = t, .a = try l.addr(r), .c = v, .flags = .{ .ordered = true } });
        return;
    }
    _ = try l.add(.{ .op = .fence });
    _ = try l.add(.{ .op = .store, .ty = t, .a = try l.addr(r), .c = v, .flags = .{ .@"volatile" = true, .ordered = true } });
}
fn atomicLoad(l: *Lower, x: LVal) Error!Value {
    if (big_atomics.needed(l, x.qt)) return big_atomics.load(l, x.qt, x.ref);
    const t = try l.atomicType(x.qt);
    return l.fromBits(x.qt, t, try l.atomicLoadBits(t, x.ref));
}
fn atomicStore(l: *Lower, x: LVal, v: Value) Error!void {
    if (big_atomics.needed(l, x.qt)) return big_atomics.store(l, x.qt, x.ref, v);
    const t = try l.atomicType(x.qt);
    try l.atomicStoreBits(t, x.ref, try l.toBits(x.qt, t, v), true);
}

pub const Updated = struct { old: Value, new: Value };

/// `x op= ...` on an atomic object: again until nobody was in between. `make` computes the new
/// value while `assign_to` is a private copy of the old one.
fn atomicUpdate(l: *Lower, x: LVal, ctx: anytype) Error!Updated {
    if (big_atomics.needed(l, x.qt)) return big_atomics.update(l, x, ctx);
    const t = try l.atomicType(x.qt);
    const p = try l.addr(x.ref);
    const private = try l.newSlot(8, 8);
    const result = try l.newSlot(8, 8);
    try l.store(t, try l.slotRef(private), try l.atomicLoadBits(t, .{ .p = p }), false);
    const head = try l.newBlock();
    const end = try l.newBlock();
    try l.enter(head);
    const plain = l.bare(x.qt);
    const before = l.assign_to;
    l.assign_to = .{ .ref = try l.slotRef(private), .qt = plain };
    const old = try l.load(t, try l.slotRef(private), false);
    const new = try l.toBits(x.qt, t, try ctx.make(l));
    l.assign_to = before;
    try l.store(t, try l.slotRef(result), new, false);
    const was = try l.add(.{ .op = .cas, .ty = t, .a = p, .b = new, .c = old, .flags = .{ .ordered = true } });
    try l.store(t, try l.slotRef(private), was, false);
    try l.branch(try l.cmp(.eq, t, was, old), end, head, 2);
    l.cur = end;
    return .{
        .old = try l.fromBits(x.qt, t, try l.load(t, try l.slotRef(private), false)),
        .new = try l.fromBits(x.qt, t, try l.load(t, try l.slotRef(result), false)),
    };
}

// Expressions.

/// The value of an expression. Records stay where they are: copy before storing elsewhere.
pub fn expr(l: *Lower, node: Node.Index) Error!Value {
    return l.exprInto(node, null);
}
fn repAt(l: *Lower, node: Node.Index) Rep {
    return l.repOf(node.qt(l.tree));
}

fn exprInto(l: *Lower, node: Node.Index, into: ?Ref) Error!Value {
    if (try l.constant(node)) |v| return v;
    const tree = l.tree;
    const n = node.get(tree);
    const qt = node.qt(tree);
    switch (n) {
        .paren_expr, .plus_expr => |x| return l.exprInto(x.operand, into),
        .generic_expr => |x| return l.exprInto(x.chosen, into),
        .generic_association_expr => |x| return l.exprInto(x.expr, into),
        .generic_default_expr => |x| return l.exprInto(x.expr, into),
        .builtin_choose_expr => |x| {
            const c = tree.value_map.get(x.cond) orelse return l.no(node, "this condition");
            return l.exprInto(if (c.toBool(l.comp)) x.then_expr else x.else_expr, into);
        },
        .cond_dummy_expr => return l.cond_value,
        .comma_expr => |x| {
            _ = try l.expr(x.lhs);
            return l.exprInto(x.rhs, into);
        },
        .stmt_expr => |x| return l.stmtExpr(x.operand),
        .call_expr => |x| return l.callExpr(node, x, into),
        .builtin_call_expr => |x| return builtins.call(l, node, x),
        .builtin_types_compatible_p => return l.no(node, "this builtin"),
        .builtin_ref => return l.no(node, "the address of a builtin function"),
        .builtin_convertvector => |x| {
            const a = l.vectorOf(x.operand.qt(tree)) orelse return l.no(node, "this conversion");
            const b = l.vectorOf(x.dest_qt) orelse return l.no(node, "this conversion");
            if (a.bits or b.bits) return l.no(node, "this conversion of vectors of bool");
            const s = (try l.expr(x.operand)).at;
            if (try vectors.convert(l, s, x.operand.qt(tree), x.dest_qt)) |v| return v;
            const t = try l.temp(x.dest_qt.sizeof(l.comp), 16);
            for (0..a.len) |i| {
                const v = try l.convert(try l.readRep(a.rep, at(s, @as(i64, @intCast(i)) * a.size), false), a.rep, b.rep);
                try l.writeRep(b.rep, at(t, @as(i64, @intCast(i)) * b.size), v, false, @intCast(b.size));
            }
            return .{ .at = t };
        },
        .builtin_shufflevector => |x| {
            const a = l.vectorOf(x.lhs.qt(tree)) orelse return l.no(node, "this shuffle");
            if (a.bits) return l.no(node, "this shuffle of vectors of bool");
            const s0 = (try l.expr(x.lhs)).at;
            const s1 = (try l.expr(x.rhs)).at;
            const list = try l.arena.alloc(i32, x.indexes.len);
            for (list, x.indexes) |*to, ix| {
                const k = l.intConst(ix) orelse return l.no(node, "a shuffle with a variable index");
                to.* = if (k < 0 or k > 1 << 20) -1 else @intCast(k);
            }
            if (try vectors.shuffle(l, s0, s1, x.lhs.qt(tree), qt, list)) |v| return v;
            const t = try l.temp(qt.sizeof(l.comp), 16);
            for (x.indexes, 0..) |ix, i| {
                const k = l.intConst(ix) orelse return l.no(node, "a shuffle with a variable index");
                if (k < 0) continue;
                const from = if (k < a.len) at(s0, k * a.size) else at(s1, (k - a.len) * a.size);
                try l.writeRep(a.rep, at(t, @as(i64, @intCast(i)) * a.size), try l.readRep(a.rep, from, false), false, @intCast(a.size));
            }
            return .{ .at = t };
        },
        .addr_of_expr => |x| {
            const r = try l.lval(x.operand);
            if (r.bits != null) return l.no(node, "the address of a bit-field");
            return .{ .v = try l.addr(r.ref) };
        },
        .addr_of_label => |x| return .{ .v = try l.con(l.ptr, (l.labelNumber(tree.tokSlice(x.label_tok)) orelse return l.no(node, "this label"))) },
        .negate_expr => |x| {
            const v = try l.expr(x.operand);
            if (l.vectorOf(qt)) |c| {
                if (try vectors.unary(l, .neg, v.at, qt)) |w| return w;
                const t = try l.temp(qt.sizeof(l.comp), 16);
                for (0..c.len) |i| {
                    const o = @as(i64, @intCast(i)) * c.size;
                    try l.writeRep(c.rep, at(t, o), try l.negate(c.rep, try l.readRep(c.rep, at(v.at, o), false)), false, @intCast(c.size));
                }
                return .{ .at = t };
            }
            if (l.complexOf(qt)) |c| {
                const p = try l.halves(c, v.at);
                return l.join(c, try l.negate(c.rep, p[0]), try l.negate(c.rep, p[1]));
            }
            l.at_node = node;
            try opt.ubsan.negation(l, .{ .x = v, .rep = l.repOf(qt) }, qt);
            return l.negate(l.repOf(qt), v);
        },
        .bit_not_expr => |x| {
            const v = try l.expr(x.operand);
            if (l.complexOf(qt)) |c| {
                // GCC: the conjugate.
                const p = try l.halves(c, v.at);
                return l.join(c, p[0], try l.negate(c.rep, p[1]));
            }
            switch (l.repOf(qt)) {
                .int => |i| return .{ .v = try l.wrap(try l.un(.not, i.ty, v.v), i, null) },
                .wide => |i| return .{ .pair = try l.wrapWide(.{ try l.un(.not, .i64, v.pair[0]), try l.un(.not, .i64, v.pair[1]) }, i) },
                else => {},
            }
            const size = qt.sizeof(l.comp);
            if (qt.is(l.comp, .vector)) if (try vectors.unary(l, .not, v.at, qt)) |w| return w;
            if (!qt.is(l.comp, .vector)) return l.no(node, "~ on this type");
            const t = try l.temp(size, 16);
            for (0..@intCast(size / 8)) |i| {
                const o: i64 = @intCast(8 * i);
                try l.store(.i64, at(t, o), try l.un(.not, .i64, try l.load(.i64, at(v.at, o), false)), false);
            }
            for (@intCast(size / 8 * 8)..@intCast(size)) |i| {
                const o: i64 = @intCast(i);
                try l.store(.i8, at(t, o), try l.un(.not, .i8, try l.load(.i8, at(v.at, o), false)), false);
            }
            return .{ .at = t };
        },
        .bool_not_expr, .bool_or_expr, .bool_and_expr, .equal_expr, .not_equal_expr, .less_than_expr, .less_than_equal_expr, .greater_than_expr, .greater_than_equal_expr => {
            if (qt.is(l.comp, .vector)) {
                const x = switch (n) {
                    .equal_expr, .not_equal_expr, .less_than_expr, .less_than_equal_expr, .greater_than_expr, .greater_than_equal_expr => |b| b,
                    .bool_and_expr, .bool_or_expr => |b| return l.vectorLogic(node, b.lhs, b.rhs, n == .bool_and_expr),
                    .bool_not_expr => |u| return l.vectorLogic(node, u.operand, null, false),
                    else => return l.no(node, "this operation on vectors"),
                };
                const v = l.vectorOf(x.lhs.qt(tree)).?;
                const a = (try l.expr(x.lhs)).at;
                return l.vectorBinary(node, n, a, (try l.expr(x.rhs)).at, v, x.lhs.qt(tree));
            }
            const v = try l.boolean(node);
            const r = l.repOf(qt).int;
            return .{ .v = if (r.ty == .i8) v else try l.conv(.zext, r.ty, .i8, v) };
        },
        .real_expr, .imag_expr => |x| {
            const im = n == .imag_expr;
            const c = l.complexOf(x.operand.qt(tree)) orelse {
                const v = try l.expr(x.operand);
                if (!im) return v;
                return l.convert(.{ .v = try l.con(.i32, 0) }, i32_rep, l.repOf(qt));
            };
            const r = (try l.expr(x.operand)).at;
            return l.readRep(c.rep, if (im) at(r, c.size) else r, false);
        },
        .imaginary_literal => |x| {
            const c = l.complexOf(qt) orelse return l.no(node, "this literal");
            const zero = try l.convert(.{ .v = try l.con(.i32, 0) }, i32_rep, c.rep);
            return l.join(c, zero, try l.expr(x.operand));
        },
        .pre_inc_expr, .pre_dec_expr => |x| return (try l.step(node, x.operand, n == .pre_inc_expr)).new,
        .post_inc_expr, .post_dec_expr => |x| return (try l.step(node, x.operand, n == .post_inc_expr)).old,

        .assign_expr => |x| {
            const aq = x.lhs.qt(tree);
            if (l.repOf(aq) == .mem) {
                // The right side first: it may be a call that takes the left one's address.
                const v = try l.expr(x.rhs);
                return l.set(try l.lvalUsed(x.lhs, .store), v);
            }
            const v = try l.expr(x.rhs);
            return l.set(try l.lvalUsed(x.lhs, .store), v);
        },
        .mul_assign_expr, .div_assign_expr, .mod_assign_expr, .add_assign_expr, .sub_assign_expr, .shl_assign_expr, .shr_assign_expr, .bit_and_assign_expr, .bit_xor_assign_expr, .bit_or_assign_expr => |x| {
            const to = try l.lvalUsed(x.lhs, .store);
            if (to.qt.is(l.comp, .atomic)) {
                const Make = struct {
                    rhs: Node.Index,
                    pub fn make(c: @This(), b: *Lower) Error!Value {
                        return b.expr(c.rhs);
                    }
                };
                return (try l.atomicUpdate(to, Make{ .rhs = x.rhs })).new;
            }
            const before = l.assign_to;
            l.assign_to = to;
            const v = try l.expr(x.rhs);
            l.assign_to = before;
            return l.set(to, v);
        },

        .add_expr, .sub_expr => |x| if (qt.get(l.comp, .pointer)) |p| {
            const swap = x.lhs.qt(tree).get(l.comp, .pointer) == null;
            const base = if (swap) x.rhs else x.lhs;
            const b = (try l.expr(base)).v;
            return .{ .v = try l.pointerAdd(b, base, if (swap) x.lhs else x.rhs, p.child, n == .sub_expr, node, false) };
        } else if (x.lhs.qt(tree).get(l.comp, .pointer)) |p| {
            // The distance of two pointers.
            const a = (try l.expr(x.lhs)).v;
            const b = (try l.expr(x.rhs)).v;
            const d = try l.bin(.sub, l.ptr, a, b);
            const r = if (l.fixedSize(p.child)) |size| blk: {
                if (size <= 1) break :blk d;
                if (std.math.isPowerOfTwo(size)) break :blk try l.binc(.sar, l.ptr, d, std.math.log2_int(u64, size));
                break :blk try l.bin(.sdiv, l.ptr, d, try l.con(l.ptr, @intCast(size)));
            } else try l.bin(.sdiv, l.ptr, d, try l.sizeOf(p.child));
            return .{ .v = try l.toInt(.{ .v = r }, .{ .int = l.ptrDiff() }, l.repOf(qt).int) };
        } else return l.binary(node, n, x),
        .mul_expr, .div_expr, .mod_expr, .bit_or_expr, .bit_xor_expr, .bit_and_expr, .shl_expr, .shr_expr => |x| return l.binary(node, n, x),

        .cond_expr => |x| return l.conditional(node, x),
        .binary_cond_expr => |x| {
            const c = try l.expr(x.cond);
            const before = l.cond_value;
            defer l.cond_value = before;
            l.cond_value = c;
            const t = try l.newBlock();
            const e = try l.newBlock();
            try l.branch(try l.truth(c, l.repAt(x.cond)), t, e, 0);
            return l.either(node, t, e, x.then_expr, x.else_expr);
        },
        .cast => |x| return l.cast(node, x, into),
        .array_init_expr, .struct_init_expr, .union_init_expr, .default_init_expr => {
            const t = try l.tempFor(qt);
            try l.initialize(t, qt, node);
            return l.read(qt, t);
        },
        .sizeof_expr => |x| {
            if (x.expr) |e| if (!x.operand_qt.isInvalid()) {
                // An array of variable length is evaluated.
                if (e.qt(tree).get(l.comp, .array)) |a| if (a.len == .variable and !l.isPure(e)) {
                    _ = try l.lval(e);
                };
            };
            return .{ .v = try l.toInt(.{ .v = try l.sizeOf(x.operand_qt) }, l.ptrRep(), l.repOf(qt).int) };
        },
        // Read as they stand: only a value the parser did not ask to be read comes here.
        .decl_ref_expr, .deref_expr, .array_access_expr, .member_access_expr, .member_access_ptr_expr, .compound_literal_expr, .string_literal_expr, .compound_assign_dummy_expr => {
            const r = if (qt.is(l.comp, .func) or qt.is(l.comp, .array) or qt.is(l.comp, .void)) try l.lval(node) else try l.lvalUsed(node, .load);
            if (qt.is(l.comp, .func) or qt.is(l.comp, .array)) return .{ .v = try l.addr(r.ref) };
            if (qt.is(l.comp, .void)) return .none;
            return l.get(r);
        },
        .nullptr_literal => return .{ .v = try l.con(l.ptr, 0) },
        else => return l.no(node, @tagName(n)),
    }
}

fn binary(l: *Lower, node: Node.Index, op: Tag, x: Node.Binary) Error!Value {
    const qt = node.qt(l.tree);
    const a = try l.expr(x.lhs);
    if (a == .at and qt.is(l.comp, .vector)) if (try vectors.shift(l, op, qt, a.at, x.rhs)) |v| return v;
    const b = try l.expr(x.rhs);
    if (l.vectorOf(qt)) |v| return l.vectorBinary(node, op, a.at, b.at, v, qt);
    if (l.complexOf(qt)) |c| return l.complexArith(node, op, c, a.at, b.at);
    const r = l.repOf(qt);
    if (op == .shl_expr or op == .shr_expr) {
        // The count has a type of its own.
        const from = l.repAt(x.rhs);
        const tys = [2]QualType{ qt, x.rhs.qt(l.tree) };
        l.at_node = node;
        try ubsan.shiftCount(l, a, r, b, from, &tys);
        const n: Value = switch (r) {
            .int => |i| .{ .v = try l.toInt(b, from, .{ .ty = i.ty, .bits = @intCast(i.ty.bits()), .signed = false }) },
            .wide => .{ .pair = try l.toWide(b, from, .{ .ty = .i64, .bits = 128, .signed = false }) },
            else => return l.no(node, "a shift of this type"),
        };
        const v = try l.arith(op, r, a, n);
        if (op == .shl_expr) try ubsan.shifted(l, a, r, b, from, n, v, &tys);
        return v;
    }
    return l.checkedArith(node, qt, op, r, a, b);
}
/// Arithmetic that the expression `node` asks for.
fn checkedArith(l: *Lower, node: Node.Index, qt: QualType, op: Tag, r: Rep, a: Value, b: Value) Error!Value {
    l.at_node = node;
    l.site = qt;
    const v = try l.sourceArith(op, r, a, b);
    l.site = null;
    return v;
}

/// ++ and --.
fn step(l: *Lower, node: Node.Index, operand: Node.Index, up: bool) Error!struct { old: Value, new: Value } {
    const to = try l.lvalUsed(operand, .store);
    const Make = struct {
        node: Node.Index,
        up: bool,
        pub fn make(c: @This(), b: *Lower) Error!Value {
            const x = b.assign_to.?;
            const old = try b.get(x);
            return c.next(b, x.qt, old);
        }
        fn next(c: @This(), b: *Lower, qt: QualType, old: Value) Error!Value {
            const op: Tag = if (c.up) .add_expr else .sub_expr;
            if (qt.get(b.comp, .pointer)) |p| {
                const size = if (b.fixedSize(p.child)) |s| try b.con(b.ptr, @intCast(s)) else try b.sizeOf(p.child);
                const new = try b.bin(if (c.up) .add else .sub, b.ptr, old.v, size);
                b.at_node = c.node;
                try opt.ubsan.offset(b, old.v, new, if (c.up) .up else .down, none);
                return .{ .v = new };
            }
            if (b.isBool(qt)) return .{ .v = if (c.up) try b.con(.i8, 1) else try b.binc(.xor, .i8, old.v, 1) };
            const r = b.repOf(qt);
            switch (r) {
                .int => |i| {
                    // Narrow ones are computed as int and cut: they never overflow.
                    if (i.ty.size() < 4) return .{ .v = try b.wrap(try b.binc(if (c.up) .add else .sub, i.ty, old.v, 1), i, null) };
                    return b.checkedArith(c.node, qt, op, r, old, .{ .v = try b.con(i.ty, 1) });
                },
                .none, .mem => return b.no(c.node, "++ or -- on this type"),
                else => return b.checkedArith(c.node, qt, op, r, old, try b.convert(.{ .v = try b.con(.i32, 1) }, i32_rep, r)),
            }
        }
    };
    const make: Make = .{ .node = node, .up = up };
    if (to.qt.is(l.comp, .atomic)) {
        const r = try l.atomicUpdate(to, make);
        return .{ .old = r.old, .new = r.new };
    }
    var old = try l.get(to);
    const new = try make.next(l, to.qt, old);
    if (old == .at) {
        const t = try l.tempFor(to.qt);
        try l.copyObject(t, old.at, to.qt);
        old = .{ .at = t };
    }
    return .{ .old = old, .new = try l.set(to, new) };
}

fn conditional(l: *Lower, node: Node.Index, x: Node.Conditional) Error!Value {
    if (l.tree.value_map.get(x.cond)) |c| if (l.isPure(x.cond) and !c.is(.pointer, l.comp) and !c.is(.bytes, l.comp)) {
        // The other side may hold a label that is jumped to; statements there are rare enough.
        return l.expr(if (c.toBool(l.comp)) x.then_expr else x.else_expr);
    };
    const t = try l.newBlock();
    const e = try l.newBlock();
    try l.cond(x.cond, t, e);
    return l.either(node, t, e, x.then_expr, x.else_expr);
}
fn either(l: *Lower, node: Node.Index, t: B, e: B, a: Node.Index, b: Node.Index) Error!Value {
    const qt = node.qt(l.tree).unqualified();
    const end = try l.newBlock();
    const has = l.repOf(qt) != .none;
    const slot = if (has) try l.newSlot(qt.sizeof(l.comp), @max(8, @min(16, qt.alignof(l.comp)))) else none;
    for ([_]B{ t, e }, [_]Node.Index{ a, b }) |block, n| {
        l.cur = block;
        const v = try l.expr(n);
        if (has and v != .none) try l.write(qt, try l.slotRef(slot), v);
        try l.enter(end);
    }
    l.cur = end;
    return if (has) l.read(qt, try l.slotRef(slot)) else .none;
}

/// A condition as 0 or 1 in 8 bits.
fn boolean(l: *Lower, node: Node.Index) Error!V {
    switch (node.get(l.tree)) {
        .paren_expr => |x| return l.boolean(x.operand),
        .bool_not_expr => |x| return l.binc(.xor, .i8, try l.boolean(x.operand), 1),
        .equal_expr, .not_equal_expr, .less_than_expr, .less_than_equal_expr, .greater_than_expr, .greater_than_equal_expr => |x| if (!node.qt(l.tree).is(l.comp, .vector)) {
            const op: Tag = node.get(l.tree);
            const a = try l.expr(x.lhs);
            const b = try l.expr(x.rhs);
            const qa = x.lhs.qt(l.tree);
            if (l.complexOf(qa)) |c| {
                const p = try l.halves(c, a.at);
                const q = try l.halves(c, b.at);
                const re = try l.compare(op, c.rep, p[0], q[0]);
                return l.bin(if (op == .equal_expr) .@"and" else .@"or", .i8, re, try l.compare(op, c.rep, p[1], q[1]));
            }
            const ra = l.repOf(qa);
            const rb = l.repAt(x.rhs);
            // A pointer against an integer: as wide as the pointer.
            if (ra == .int and rb == .int and ra.int.ty != rb.int.ty) {
                return l.compare(op, u64_rep, .{ .v = try l.toInt(a, ra, u64_int) }, .{ .v = try l.toInt(b, rb, u64_int) });
            }
            if (ra == .int and l.traces(.compare)) try opt.coverage.compared(l, ra.int, a.v, b.v);
            return l.compare(op, ra, a, b);
        },
        .bool_and_expr, .bool_or_expr => {
            const slot = try l.newSlot(1, 1);
            const t = try l.newBlock();
            const e = try l.newBlock();
            const end = try l.newBlock();
            try l.cond(node, t, e);
            for ([_]B{ t, e }, 0..) |b, i| {
                l.cur = b;
                try l.store(.i8, try l.slotRef(slot), try l.con(.i8, @intFromBool(i == 0)), false);
                try l.enter(end);
            }
            l.cur = end;
            return l.load(.i8, try l.slotRef(slot), false);
        },
        else => {},
    }
    const v = try l.expr(node);
    const qt = node.qt(l.tree);
    if (l.complexOf(qt)) |c| {
        const p = try l.halves(c, v.at);
        return l.bin(.@"or", .i8, try l.truth(p[0], c.rep), try l.truth(p[1], c.rep));
    }
    if (l.isBool(qt)) return v.v;
    return l.truth(v, l.repOf(qt));
}

/// Jumps to `t` or `e`. Leaves no open block.
fn cond(l: *Lower, node: Node.Index, t: B, e: B) Error!void {
    switch (node.get(l.tree)) {
        .paren_expr => |x| return l.cond(x.operand, t, e),
        .bool_not_expr => |x| return l.cond(x.operand, e, t),
        .bool_and_expr => |x| {
            const next = try l.newBlock();
            try l.cond(x.lhs, next, e);
            l.cur = next;
            return l.cond(x.rhs, t, e);
        },
        .bool_or_expr => |x| {
            const next = try l.newBlock();
            try l.cond(x.lhs, t, next);
            l.cur = next;
            return l.cond(x.rhs, t, e);
        },
        .cast => |x| switch (x.kind) {
            .int_to_bool, .pointer_to_bool, .bool_to_int => return l.cond(x.operand, t, e),
            else => {},
        },
        .builtin_call_expr => |x| if (std.mem.eql(u8, l.tree.tokSlice(x.builtin_tok), "__builtin_expect")) {
            if (l.intConst(x.args[1])) |k| {
                try l.branch(try l.boolean(x.args[0]), t, e, if (k == 0) 1 else 2);
                return;
            }
        },
        else => {},
    }
    try l.branch(try l.boolean(node), t, e, 0);
}

fn cast(l: *Lower, node: Node.Index, x: Node.Cast, into: ?Ref) Error!Value {
    const tree = l.tree;
    const from = x.operand.qt(tree);
    const to = x.qt;
    switch (x.kind) {
        .no_op, .atomic_to_non_atomic, .non_atomic_to_atomic => return l.exprInto(x.operand, into),
        .to_void => {
            if (l.repOf(from) == .mem and tree.isLval(x.operand)) _ = try l.lval(x.operand) else _ = try l.expr(x.operand);
            return .none;
        },
        .null_to_pointer => {
            if (!l.isPure(x.operand)) _ = try l.expr(x.operand);
            return .{ .v = try l.con(l.ptr, 0) };
        },
        .lval_to_rval => {
            if (from.is(l.comp, .void)) {
                _ = try l.lval(x.operand);
                return .none;
            }
            const r = try l.lvalUsed(x.operand, .load);
            l.at_node = x.operand;
            return l.get(r);
        },
        .array_to_pointer, .function_to_pointer => return .{ .v = try l.addr((try l.lval(x.operand)).ref) },
        .bitcast => {
            const v = try l.expr(x.operand);
            const ra = l.repOf(from);
            const rb = l.repOf(to);
            if (ra.isMem() and rb.isMem()) return v;
            if (ra == .int and rb == .int and ra.int.ty == rb.int.ty) return v;
            // The same bytes as another type.
            const t = try l.temp(@max(from.sizeof(l.comp), to.sizeof(l.comp)), 16);
            try l.write(from.unqualified(), t, v);
            return l.read(to.unqualified(), t);
        },
        .union_cast => {
            const v = try l.expr(x.operand);
            const t = try l.tempFor(to);
            try l.write(from.unqualified(), t, v);
            return .{ .at = t };
        },
        .vector_splat => {
            const v = try l.expr(x.operand);
            const c = l.vectorOf(to) orelse return l.no(node, "this conversion");
            var e = try l.convert(v, l.repOf(from), c.rep);
            if (c.bits) e = .{ .v = try l.un(.neg, .i8, try l.binc(.@"and", .i8, e.v, 1)) };
            if (try vectors.splat(l, e, to)) |w| return w;
            const t = try l.temp(to.sizeof(l.comp), 16);
            for (0..c.len) |i| try l.writeRep(c.rep, at(t, @as(i64, @intCast(i)) * c.size), e, false, @intCast(c.size));
            return .{ .at = t };
        },
        .int_to_bool, .pointer_to_bool, .float_to_bool => {
            const v = try l.boolean(x.operand);
            const i = l.repOf(to).int;
            return .{ .v = if (i.ty == .i8) v else try l.conv(.zext, i.ty, .i8, v) };
        },
        .pointer_to_int, .bool_to_int, .bool_to_pointer, .bool_to_float, .int_to_float, .int_to_pointer, .float_to_int, .int_cast, .float_cast => {
            const v = try l.expr(x.operand);
            if (x.kind == .float_to_int) try ubsan.conversion(l, node, v, l.repOf(from), l.repOf(to), from, to);
            return l.convert(v, l.repOf(from), l.repOf(to));
        },
        .complex_int_to_complex_float, .complex_float_to_complex_int, .complex_int_cast, .complex_float_cast => {
            const a = l.complexOf(from) orelse return l.no(node, "this conversion");
            const b = l.complexOf(to) orelse return l.no(node, "this conversion");
            const p = try l.halves(a, (try l.expr(x.operand)).at);
            return l.join(b, try l.convert(p[0], a.rep, b.rep), try l.convert(p[1], a.rep, b.rep));
        },
        .complex_int_to_real, .complex_float_to_real => {
            const a = l.complexOf(from) orelse return l.expr(x.operand);
            const p = try l.halves(a, (try l.expr(x.operand)).at);
            return l.convert(p[0], a.rep, l.repOf(to));
        },
        .real_to_complex_int, .real_to_complex_float => {
            const b = l.complexOf(to) orelse return l.no(node, "this conversion");
            const v = try l.convert(try l.expr(x.operand), l.repOf(from), b.rep);
            return l.join(b, v, try l.convert(.{ .v = try l.con(.i32, 0) }, i32_rep, b.rep));
        },
    }
}

/// `({ ...; x; })`: the value of its last statement.
fn stmtExpr(l: *Lower, node: Node.Index) Error!Value {
    const c = switch (node.get(l.tree)) {
        .compound_stmt => |c| c,
        else => return l.no(node, "this statement expression"),
    };
    try l.openScope(node);
    var v: Value = .none;
    for (c.body, 0..) |s, i| {
        if (i + 1 == c.body.len and isExpr(l.tree, s)) {
            const qt = s.qt(l.tree);
            v = try l.expr(s);
            // Out of a variable that is about to go.
            if (v == .at and l.cleanups.items.len != 0) {
                const t = try l.tempFor(qt);
                try l.copyObject(t, v.at, qt);
                v = .{ .at = t };
            }
        } else try l.stmt(s);
    }
    try l.closeScope();
    return v;
}
fn isExpr(tree: *const Tree, node: Node.Index) bool {
    return switch (node.get(tree)) {
        .labeled_stmt, .compound_stmt, .if_stmt, .switch_stmt, .case_stmt, .default_stmt, .while_stmt, .do_while_stmt, .for_stmt, .goto_stmt, .computed_goto_stmt, .continue_stmt, .break_stmt, .null_stmt, .return_stmt, .asm_stmt, .decl_stmt => false,
        .empty_decl, .static_assert, .function, .param, .variable, .typedef, .global_asm, .struct_decl, .union_decl, .enum_decl, .struct_forward_decl, .union_forward_decl, .enum_forward_decl => false,
        else => true,
    };
}

// Initializers.

/// Fills `to`, whose bytes may be anything before.
pub fn initialize(l: *Lower, to: Ref, qt: QualType, node: Node.Index) Error!void {
    const n = node.get(l.tree);
    switch (n) {
        .array_init_expr, .struct_init_expr, .union_init_expr => {
            if (n == .array_init_expr and qt.is(l.comp, .vector) and try vectors.construct(l, to, qt, n.array_init_expr.items)) return;
            // Padding too: a few bytes more are cheaper than finding the gaps.
            try l.clearObject(to, qt);
            return l.fill(to, qt, node);
        },
        .default_init_expr => return l.clearObject(to, qt),
        .paren_expr => |x| return l.initialize(to, qt, x.operand),
        .string_literal_expr => if (qt.is(l.comp, .array)) {
            const size = qt.sizeof(l.comp);
            const bytes = (l.tree.value_map.get(node) orelse return l.no(node, "this string")).toBytes(l.comp);
            const have = @min(size, bytes.len);
            const s: Ref = .{ .p = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = try l.m.string(node) }) };
            try l.copy(to, s, have);
            if (size > have) try l.clear(at(to, @intCast(have)), size - have);
            return;
        },
        else => {},
    }
    const v = try l.exprInto(node, if (l.repOf(qt).isMem()) to else null);
    if (v == .at and v.at.p == to.p and v.at.off == to.off) return;
    try l.write(qt.unqualified(), to, v);
}

/// The parts of `node` that are given; the rest is zero already.
fn fill(l: *Lower, to: Ref, qt: QualType, node: Node.Index) Error!void {
    switch (node.get(l.tree)) {
        .default_init_expr, .array_filler_expr => {},
        .array_init_expr => |x| {
            const elem = x.container_qt.childType(l.comp);
            if (l.vectorOf(x.container_qt)) |v| if (v.bits) {
                var k: i64 = 0;
                for (x.items) |i| switch (i.get(l.tree)) {
                    .array_filler_expr => |f| k += @intCast(f.count),
                    else => {
                        if (i.get(l.tree) != .default_init_expr) _ = try l.set(try bitOf(l, to, elem, k), try l.expr(i));
                        k += 1;
                    },
                };
                return;
            };
            const size: i64 = @intCast(elem.sizeof(l.comp));
            var off: i64 = 0;
            for (x.items) |i| {
                switch (i.get(l.tree)) {
                    .array_filler_expr => |f| {
                        off += @as(i64, @intCast(f.count)) * size;
                        continue;
                    },
                    else => {},
                }
                try l.fill(at(to, off), elem, i);
                off += size;
            }
        },
        .struct_init_expr => |x| {
            const r = x.container_qt.getRecord(l.comp) orelse return l.no(node, "this initializer");
            for (x.items, 0..) |i, k| {
                if (i.get(l.tree) == .default_init_expr) continue;
                try l.fillField(to, r.fields[k].qt, x.container_qt, @intCast(k), i);
            }
        },
        .union_init_expr => |x| if (x.initializer) |i| {
            if (i.get(l.tree) == .default_init_expr) return;
            const r = x.union_qt.getRecord(l.comp) orelse return l.no(node, "this initializer");
            try l.fillField(to, r.fields[x.field_index].qt, x.union_qt, x.field_index, i);
        },
        .string_literal_expr => if (qt.is(l.comp, .array)) return l.initialize(to, qt, node) else try l.write(qt.unqualified(), to, try l.expr(node)),
        else => try l.initialize(to, qt, node),
    }
}
fn fillField(l: *Lower, to: Ref, qt: QualType, record: QualType, index: u32, node: Node.Index) Error!void {
    const x = try l.member(to, qt.unqualified(), record, index);
    if (x.bits == null) return l.fill(x.ref, qt, node);
    _ = try l.set(x, try l.expr(node));
}

// Statements.

fn mark(l: *Lower, node: Node.Index) Error!void {
    if (!l.m.o.debug_lines) return;
    const at_ = node.loc(l.tree);
    if (at_.id.index == .generated or at_.id.index == .unused) return;
    const last = l.locs.items.len;
    if (last != 0 and l.locs.items[last - 1].line == at_.line and l.locs.items[last - 1].file == at_.id and l.locs.items[last - 1].scope == l.scope) {
        l.loc = @intCast(last);
        return;
    }
    try l.locs.append(l.arena, .{ .file = at_.id, .line = at_.line, .scope = l.scope });
    l.loc = @intCast(last + 1);
}
/// Of the printers, in front of the first instruction of `loc`: its line, and a label where another
/// block begins.
pub fn line(l: *Lower, loc: u32) Error!void {
    const m = l.m;
    const s = l.locs.items[loc - 1];
    if (s.scope != l.written) {
        l.written = s.scope;
        const label = try m.localLabel("block");
        try m.print("{s}:\n", .{label});
        try l.marks.append(l.arena, .{ .scope = s.scope, .label = label });
    }
    const file = try m.fileNumber(s.file);
    if (m.o.codeview) return m.print("\t.cv_loc {d} {d} {d} 0\n", .{ m.ranges.items.len, file, s.line });
    try m.print("\t.loc {d} {d} 0\n", .{ file, s.line });
}

/// Of the printers: the next of the places in the code where a variable comes or goes.
pub fn point(l: *Lower, less: bool) Error!void {
    const label = try l.m.localLabel("var");
    try l.m.print("{s}:\n", .{label});
    try l.points.append(l.arena, .{ .label = label, .less = less });
}

fn openScope(l: *Lower, node: Node.Index) Error!void {
    // The outermost one is the function.
    if (l.m.o.debug_types and l.scopes.items.len != 0) {
        try l.debug_scopes.append(l.arena, .{ .parent = l.scope });
        l.scope = @intCast(l.debug_scopes.items.len - 1);
    }
    try l.scopes.append(l.arena, node);
}
fn closeScope(l: *Lower) Error!void {
    const scope = l.scopes.pop().?;
    while (l.cleanups.items.len != 0 and l.cleanups.items[l.cleanups.items.len - 1].scope == scope) {
        const c = l.cleanups.pop().?;
        try l.clean(c);
    }
    if (l.scope != 0) l.scope = l.debug_scopes.items[l.scope].parent;
}
fn clean(l: *Lower, c: Cleanup) Error!void {
    switch (c.what) {
        .stack => |s| {
            const p = try l.load(l.ptr, try l.slotRef(s), false);
            _ = try l.blob(machine.setStack(l.m.arch), &.{.{ p, l.reg(0) }}, .{});
        },
        .call => |x| {
            const g = (try l.m.globalOf(x.function)) orelse return error.Unsupported;
            const fn_ty = g.qt.get(l.comp, .func).?;
            const p = try l.addr(try l.localRef(l.locals.get(x.variable).?));
            const args = [_]Arg{.{ .x = .{ .v = p }, .qt = null, .t = try l.abiRep(l.ptrRep(), 0) }};
            const sym = try l.m.calleeOf(g);
            l.regs = regparm(fn_ty);
            _ = try l.call(.{ .sym = sym }, try abiOf(l.m, fn_ty, g.tok), false, l.repOf(fn_ty.return_type), try l.abiResult(fn_ty.return_type), &args, false, null);
        },
    }
}
/// Leaves every scope inside the first `depth` cleanups, without forgetting them.
fn unwind(l: *Lower, depth: usize) Error!void {
    var i = l.cleanups.items.len;
    while (i > depth) {
        i -= 1;
        try l.clean(l.cleanups.items[i]);
    }
}

/// Leaves the scopes that are not around the label, and goes there.
pub fn jumpTo(l: *Lower, node: Node.Index, name: []const u8) Error!void {
    if (l.cleanups.items.len != 0) {
        var path: std.ArrayList(Node.Index) = .empty;
        var tok: TokenIndex = 0;
        if (!try l.findLabel(l.body, name, &path, &tok)) return l.no(node, "goto out of or into a statement expression with cleanups");
        var i = l.cleanups.items.len;
        while (i > 0) {
            i -= 1;
            const c = l.cleanups.items[i];
            // Still there at the label: in a scope around it and declared before it.
            if (std.mem.findScalar(Node.Index, path.items, c.scope) != null and c.tok < tok) break;
            try l.clean(c);
        }
    }
    try l.goto(try l.labelBlock(name));
}

/// Whether every label whose address is taken is where all that has to be cleaned up now still
/// exists: then a computed goto leaves nothing.
fn staysInside(l: *Lower) Error!bool {
    if (l.cleanups.items.len == 0) return true;
    const ids = l.tree.tokens.items(.id);
    const r = l.m.bodyTokens(l.g.def.?);
    for (r[0]..r[1]) |t| {
        if (ids[t] != .ampersand_ampersand or (ids[t + 1] != .identifier and ids[t + 1] != .extended_identifier)) continue;
        const name = l.tree.tokSlice(@intCast(t + 1));
        // `a && b` is no label.
        if (l.m.labelNumber(@intCast(t), name) == null) continue;
        var path: std.ArrayList(Node.Index) = .empty;
        var tok: TokenIndex = 0;
        if (!try l.findLabel(l.body, name, &path, &tok)) return false;
        for (l.cleanups.items) |c| {
            if (std.mem.findScalar(Node.Index, path.items, c.scope) == null or c.tok >= tok) return false;
        }
    }
    return true;
}

fn labelBlock(l: *Lower, name: []const u8) Error!B {
    const e = try l.labels.getOrPut(l.arena, name);
    if (!e.found_existing) e.value_ptr.* = try l.newBlock();
    return e.value_ptr.*;
}

/// The scopes around a label, outermost first. Expressions are not searched.
fn findLabel(l: *Lower, node: Node.Index, name: []const u8, path: *std.ArrayList(Node.Index), tok: *TokenIndex) Error!bool {
    const tree = l.tree;
    switch (node.get(tree)) {
        .labeled_stmt => |x| {
            if (std.mem.eql(u8, tree.tokSlice(x.label_tok), name)) {
                tok.* = x.label_tok;
                return true;
            }
            return l.findLabel(x.body, name, path, tok);
        },
        .compound_stmt => |x| {
            try path.append(l.arena, node);
            for (x.body) |s| if (try l.findLabel(s, name, path, tok)) return true;
            _ = path.pop();
            return false;
        },
        .if_stmt => |x| {
            if (try l.findLabel(x.then_body, name, path, tok)) return true;
            return if (x.else_body) |e| l.findLabel(e, name, path, tok) else false;
        },
        .switch_stmt => |x| return l.findLabel(x.body, name, path, tok),
        .case_stmt => |x| return l.findLabel(x.body, name, path, tok),
        .default_stmt => |x| return l.findLabel(x.body, name, path, tok),
        .while_stmt => |x| return l.findLabel(x.body, name, path, tok),
        .do_while_stmt => |x| return l.findLabel(x.body, name, path, tok),
        .for_stmt => |x| return l.findLabel(x.body, name, path, tok),
        else => return false,
    }
}

const Switch = struct {
    int: Int,
    cases: std.ArrayList(Case) = .empty,
    default: B = none,
    depth: usize,
    /// On more than 64 bits: every value by itself, one after the other.
    wide: std.ArrayList(Wide) = .empty,
    is_wide: bool = false,
    const Wide = struct { lo: i128, hi: i128, block: B };
    const Case = struct { lo: i64, hi: i64, block: B };
};

fn caseValue(l: *Lower, node: Node.Index, i: Int) Error!i64 {
    const v = l.tree.value_map.get(node) orelse return l.no(node, "a case that is not constant");
    const x: i128 = v.toInt(i128, l.comp) orelse @bitCast(v.toInt(u128, l.comp) orelse return l.no(node, "this case"));
    const cut: i64 = @truncate(x);
    return if (i.signed) ir.signExtend(cut, i.ty.bits()) else ir.zeroExtend(cut, i.ty.bits());
}

fn wideCase(l: *Lower, node: Node.Index, i: Int) Error!i128 {
    const v = l.tree.value_map.get(node) orelse return l.no(node, "a case that is not constant");
    const x: i128 = v.toInt(i128, l.comp) orelse @bitCast(v.toInt(u128, l.comp) orelse return l.no(node, "this case"));
    const spare: u7 = @intCast(128 - i.bits);
    return if (i.signed) (x << spare) >> spare else @bitCast((@as(u128, @bitCast(x)) << spare) >> spare);
}
fn wideCon(l: *Lower, x: i128) Error!Value {
    return .{ .pair = .{ try l.con(.i64, @truncate(x)), try l.con(.i64, @truncate(x >> 64)) } };
}
/// A label of a `switch` behind declarations it jumps past. A variable with a cleanup is there all
/// the same, with any value, and is cleaned up; an array of variable length would have no place.
fn jumpedOver(l: *Lower, node: Node.Index, depth: usize) Error!void {
    for (l.cleanups.items[depth..]) |c| if (c.what == .stack) return l.no(node, "a case behind an array of variable length");
}

/// Finds the case by halves; `s` is sorted and has no overlaps.
fn dispatch(l: *Lower, v: V, i: Int, s: []const Switch.Case, default: B) Error!void {
    if (s.len == 0) return l.branch(v, default, default, 0);
    if (s.len <= 3) {
        for (s, 0..) |c, k| {
            const next = if (k + 1 == s.len) default else try l.newBlock();
            const t = if (c.lo == c.hi) try l.cmp(.eq, i.ty, v, try l.con(i.ty, c.lo)) else blk: {
                // One comparison for a range.
                const d = try l.bin(.sub, i.ty, v, try l.con(i.ty, c.lo));
                break :blk try l.cmp(.ule, i.ty, d, try l.con(i.ty, c.hi -% c.lo));
            };
            try l.branch(t, c.block, next, 0);
            l.cur = next;
        }
        return;
    }
    const mid = s.len / 2;
    const lo = try l.newBlock();
    const hi = try l.newBlock();
    try l.branch(try l.cmp(if (i.signed) .slt else .ult, i.ty, v, try l.con(i.ty, s[mid].lo)), lo, hi, 0);
    l.cur = lo;
    try l.dispatch(v, i, s[0..mid], default);
    l.cur = hi;
    try l.dispatch(v, i, s[mid..], default);
}

fn loop(l: *Lower, body: Node.Index, brk: B, cont: B) Error!void {
    const b = l.break_;
    const c = l.continue_;
    defer {
        l.break_ = b;
        l.continue_ = c;
    }
    const depth = l.cleanups.items.len;
    l.break_ = .{ .block = brk, .depth = depth };
    l.continue_ = .{ .block = cont, .depth = depth };
    try l.stmt(body);
}

fn alwaysTrue(l: *Lower, node: Node.Index) bool {
    const v = l.tree.value_map.get(node) orelse return false;
    return l.isPure(node) and v.is(.int, l.comp) and v.toBool(l.comp);
}

pub fn stmt(l: *Lower, node: Node.Index) Error!void {
    const tree = l.tree;
    const n = node.get(tree);
    if (n != .compound_stmt) try l.mark(node);
    switch (n) {
        .null_stmt, .empty_decl, .static_assert, .struct_decl, .union_decl, .enum_decl, .struct_forward_decl, .union_forward_decl, .enum_forward_decl => {},
        .typedef => |x| if (l.isVariable(x.qt)) try l.measure(x.qt),
        .function => _ = try l.m.globalOf(node),
        .variable => |x| try l.variable(node, x),
        .decl_stmt => |x| for (x.decls) |d| try l.stmt(d),
        .compound_stmt => |x| {
            try l.openScope(node);
            for (x.body) |s| try l.stmt(s);
            try l.closeScope();
        },
        .labeled_stmt => |x| {
            try l.enter(try l.labelBlock(tree.tokSlice(x.label_tok)));
            try l.stmt(x.body);
        },
        .goto_stmt => |x| try l.jumpTo(node, tree.tokSlice(x.label_tok)),
        .computed_goto_stmt => |x| {
            if (!try l.staysInside()) return l.no(node, "a computed goto out of the scope of an array of variable length or a cleanup");
            const v = (try l.expr(x.expr)).v;
            if (l.goto_block == none) {
                l.goto_block = try l.newBlock();
                l.goto_slot = try l.newSlot(8, 8);
            }
            try l.store(l.ptr, try l.slotRef(l.goto_slot), v, false);
            try l.goto(l.goto_block);
        },
        .if_stmt => |x| {
            const t = try l.newBlock();
            const end = try l.newBlock();
            const e = if (x.else_body != null) try l.newBlock() else end;
            try l.cond(x.cond, t, e);
            l.cur = t;
            try l.stmt(x.then_body);
            try l.enter(end);
            if (x.else_body) |b| {
                l.cur = e;
                try l.stmt(b);
                try l.enter(end);
            }
        },
        .while_stmt => |x| {
            const head = try l.newBlock();
            const body = try l.newBlock();
            const end = try l.newBlock();
            try l.enter(head);
            if (l.alwaysTrue(x.cond)) try l.enter(body) else try l.cond(x.cond, body, end);
            l.cur = body;
            try l.loop(x.body, end, head);
            try l.enter(head);
            l.cur = end;
        },
        .do_while_stmt => |x| {
            const body = try l.newBlock();
            const next = try l.newBlock();
            const end = try l.newBlock();
            try l.enter(body);
            try l.loop(x.body, end, next);
            try l.enter(next);
            try l.cond(x.cond, body, end);
            l.cur = end;
        },
        .for_stmt => |x| {
            try l.openScope(node);
            if (x.init) |i| try l.stmt(i);
            const head = try l.newBlock();
            const body = try l.newBlock();
            const next = try l.newBlock();
            const end = try l.newBlock();
            try l.enter(head);
            if (x.cond) |c| {
                if (l.alwaysTrue(c)) try l.enter(body) else try l.cond(c, body, end);
            } else try l.enter(body);
            l.cur = body;
            try l.loop(x.body, end, next);
            try l.enter(next);
            if (x.incr) |i| try l.stmt(i);
            try l.enter(head);
            l.cur = end;
            try l.closeScope();
        },
        .switch_stmt => |x| {
            const rep = l.repAt(x.cond);
            const i = switch (rep) {
                .int, .wide => |i| i,
                else => return l.no(node, "a switch on more than 128 bits"),
            };
            const value = try l.expr(x.cond);
            const head = l.cur;
            l.cur = try l.newBlock();
            const end = try l.newBlock();
            const s = try l.arena.create(Switch);
            s.* = .{ .int = i, .depth = l.cleanups.items.len, .is_wide = rep == .wide };
            const before = l.switch_;
            const b = l.break_;
            l.switch_ = s;
            l.break_ = .{ .block = end, .depth = l.cleanups.items.len };
            try l.stmt(x.body);
            l.break_ = b;
            l.switch_ = before;
            try l.enter(end);
            l.cur = head;
            const signed = i.signed;
            const default = if (s.default == none) end else s.default;
            if (rep == .wide) {
                for (s.wide.items) |c| {
                    var is = try l.compare(if (c.lo == c.hi) .equal_expr else .greater_than_equal_expr, rep, value, try l.wideCon(c.lo));
                    if (c.lo != c.hi) is = try l.bin(.@"and", .i8, is, try l.compare(.less_than_equal_expr, rep, value, try l.wideCon(c.hi)));
                    const next = try l.newBlock();
                    try l.branch(is, c.block, next, 0);
                    l.cur = next;
                }
                try l.enter(default);
                l.cur = end;
                return;
            }
            std.mem.sort(Switch.Case, s.cases.items, signed, struct {
                fn less(sg: bool, p: Switch.Case, q: Switch.Case) bool {
                    return if (sg) p.lo < q.lo else @as(u64, @bitCast(p.lo)) < @as(u64, @bitCast(q.lo));
                }
            }.less);
            if (l.traces(.compare)) {
                // Of a range its ends.
                var values: std.ArrayList(u64) = .empty;
                for (s.cases.items) |c| {
                    try values.append(l.arena, @bitCast(c.lo));
                    if (c.hi != c.lo) try values.append(l.arena, @bitCast(c.hi));
                }
                try opt.coverage.chosen(l, i, value.v, values.items);
            }
            try l.dispatch(value.v, i, s.cases.items, default);
            l.cur = end;
        },
        .case_stmt => |x| {
            const s = l.switch_ orelse return l.no(node, "a case without a switch");
            try l.jumpedOver(node, s.depth);
            const b = try l.newBlock();
            if (s.is_wide) {
                const lo = try l.wideCase(x.start, s.int);
                const hi = if (x.end) |e| try l.wideCase(e, s.int) else lo;
                const empty = if (s.int.signed) hi < lo else @as(u128, @bitCast(hi)) < @as(u128, @bitCast(lo));
                if (!empty) try s.wide.append(l.arena, .{ .lo = lo, .hi = hi, .block = b });
                try l.enter(b);
                return l.stmt(x.body);
            }
            const lo = try l.caseValue(x.start, s.int);
            const hi = if (x.end) |e| try l.caseValue(e, s.int) else lo;
            const empty = if (s.int.signed) hi < lo else @as(u64, @bitCast(hi)) < @as(u64, @bitCast(lo));
            if (!empty) try s.cases.append(l.arena, .{ .lo = lo, .hi = hi, .block = b });
            try l.enter(b);
            try l.stmt(x.body);
        },
        .default_stmt => |x| {
            const s = l.switch_ orelse return l.no(node, "a default without a switch");
            try l.jumpedOver(node, s.depth);
            s.default = try l.newBlock();
            try l.enter(s.default);
            try l.stmt(x.body);
        },
        .break_stmt, .continue_stmt => {
            const x = (if (n == .break_stmt) l.break_ else l.continue_) orelse return l.no(node, "this jump");
            try l.unwind(x.depth);
            try l.goto(x.block);
        },
        .return_stmt => |x| {
            var v: Value = .none;
            switch (x.operand) {
                .expr => |e| {
                    v = try l.expr(e);
                    try ubsan.returned(l, node, v);
                    if (v == .at and l.cleanups.items.len != 0) {
                        const t = try l.tempFor(l.ret_qt);
                        try l.copyObject(t, v.at, l.ret_qt);
                        v = .{ .at = t };
                    }
                },
                .implicit => |zero| if (zero) {
                    v = try l.convert(.{ .v = try l.con(.i32, 0) }, i32_rep, l.repOf(l.ret_qt));
                },
                .none => {},
            }
            try l.unwind(0);
            if (l.g.noreturn_) return l.stop(.unreach);
            if (v == .none and l.repOf(l.ret_qt) != .none) {
                // The end of a function that promises a value: only wrong if the caller looks.
                const t = try l.tempFor(l.ret_qt);
                try l.clear(t, l.ret_qt.sizeof(l.comp));
                v = try l.read(l.ret_qt.unqualified(), t);
            }
            try l.returnValue(v);
        },
        .asm_stmt => |x| try inline_asm.statement(l, node, x),
        .global_asm => return l.no(node, "assembly at file level inside a function"),
        else => _ = try l.discard(node),
    }
}
/// An expression whose value nobody wants.
fn discard(l: *Lower, node: Node.Index) Error!void {
    switch (node.get(l.tree)) {
        .paren_expr => |x| return l.discard(x.operand),
        else => _ = try l.expr(node),
    }
}

fn declareLocal(l: *Lower, node: Node.Index, x: Node.Variable) Error!Local {
    if (l.locals.get(node)) |s| return s;
    const qt = x.qt;
    var alignment = qt.alignof(l.comp);
    if (l.tree.attr_map.requestedAlignment(@as(Node.OptIndex, .pack(node)), l.comp)) |a| alignment = @max(alignment, a);
    const size = l.fixedSize(qt) orelse return l.no(node, "a jump past the declaration of an array of variable length");
    const good: u32 = if (size >= 8) @min(8, machine.stackAlign(l.m.arch)) else 1;
    // More than the frame of a function can promise.
    const s: Local = if (alignment > 128 or (l.m.arch == .avr and alignment > 1)) .{
        .aligned = .{ .slot = l.marked(try l.newSlot(size + alignment - 1, 1), qt), .alignment = alignment },
    } else .{ .slot = l.marked(try l.objectSlot(size, @max(good, alignment)), qt) };
    try l.locals.put(l.arena, node, s);
    return s;
}

fn variable(l: *Lower, node: Node.Index, x: Node.Variable) Error!void {
    if (x.storage_class == .@"extern") {
        _ = try l.m.globalOf(node);
        return;
    }
    if (l.m.o.debug_types and !x.implicit) try l.names.append(l.arena, .{ .node = node, .tok = x.name_tok, .name = l.tree.tokSlice(x.name_tok), .qt = x.qt, .scope = l.scope, .kind = if (x.storage_class == .static) .static else .local });
    if (x.storage_class == .static) return;
    const qt = x.qt;
    if (l.fixedSize(qt) == null) {
        // An array of variable length: from the stack, until its scope ends.
        try l.measure(qt);
        const saved = try l.newSlot(8, 8);
        try l.store(l.ptr, try l.slotRef(saved), try l.stackPointer(), false);
        try l.cleanups.append(l.arena, .{ .scope = l.scopes.items[l.scopes.items.len - 1], .tok = x.name_tok, .what = .{ .stack = saved } });
        const p = try l.allocate(try l.sizeOf(qt), qt.alignof(l.comp));
        const slot = try l.newSlot(8, 8);
        try l.store(l.ptr, try l.slotRef(slot), p, false);
        try l.locals.put(l.arena, node, .{ .pointer = slot });
        return;
    }
    try l.measure(qt);
    const s = try l.declareLocal(node, x);
    if (x.initializer) |i| try l.initialize(try l.localRef(s), qt, i);
    for (l.m.attrs(node)) |r| switch (l.tree.attr_map.get(r).args) {
        .cleanup => |c| try l.cleanups.append(l.arena, .{ .scope = l.scopes.items[l.scopes.items.len - 1], .tok = x.name_tok, .what = .{ .call = .{ .variable = node, .function = c.function } } }),
        else => {},
    };
}

fn fixedFrame(l: *Lower) Error!void {
    if (l.m.arch.isBpf()) return l.m.fail(l.g.tok, "alloca and arrays of variable length are not supported on this processor, whose frames do not grow", .{});
}
pub fn stackPointer(l: *Lower) Error!V {
    try l.fixedFrame();
    l.dynamic = true;
    return (try l.blob(machine.getStack(l.m.arch), &.{}, .{ .ret = .{ .{ .ty = l.ptr, .loc = l.reg(0) }, .{} } }))[0];
}

/// `alloca`.
pub fn allocate(l: *Lower, size: V, alignment: u32) Error!V {
    try l.fixedFrame();
    l.dynamic = true;
    // What the stack pointer is a multiple of, before and afterwards.
    const unit: i64 = machine.stackAlign(l.m.arch);
    const al: i64 = @max(unit, alignment);
    const more_ = try l.binc(.add, l.ptr, size, unit - 1 + al);
    const n = if (unit == 1) more_ else try l.binc(.@"and", l.ptr, more_, -unit);
    const text = machine.allocate(l.m.arch, l.m.o.probe or l.m.format == .coff);
    const p = (try l.blob(text, &.{.{ n, l.reg(0) }}, .{ .ret = .{ .{ .ty = l.ptr, .loc = l.reg(0) }, .{} } }))[0];
    if (al == 1) return p;
    return l.binc(.@"and", l.ptr, try l.binc(.add, l.ptr, p, al - 1), -al);
}

// Labels as values: numbers, from 1, in the order of the text.

fn labelNumber(l: *Lower, name: []const u8) ?i64 {
    return l.m.labelNumber(l.body.get(l.tree).compound_stmt.l_brace_tok + 1, name);
}
fn finishGotos(l: *Lower) Error!void {
    if (l.goto_block == none) return;
    l.cur = l.goto_block;
    const v = try l.load(l.ptr, try l.slotRef(l.goto_slot), false);
    var cases: std.ArrayList(Switch.Case) = .empty;
    var it = l.labels.iterator();
    while (it.next()) |e| {
        const k = l.labelNumber(e.key_ptr.*) orelse continue;
        try cases.append(l.arena, .{ .lo = k, .hi = k, .block = e.value_ptr.* });
    }
    std.mem.sort(Switch.Case, cases.items, {}, struct {
        fn less(_: void, p: Switch.Case, q: Switch.Case) bool {
            return p.lo < q.lo;
        }
    }.less);
    const wrong = try l.newBlock();
    try l.dispatch(v, l.ptrDiff(), cases.items, wrong);
}
