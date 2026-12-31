//! One C file as assembly text: its names, what they mean to the linker, and the order in which
//! functions and data are written. Lower.sig does the functions, Data.sig the values.
//!
//! The whole file becomes one text for zpm's assembler, as with GCC. So inline assembly, assembly
//! at file level, aliases, sections and unwind tables need no second way, and `-S` is this text.

const std = @import("std");
const Allocator = std.mem.Allocator;
const aro = @import("aro");
const opt = @import("sig_opt");
const sig_asm = @import("sig_asm");
const Tree = aro.Tree;
const Node = Tree.Node;
const QualType = aro.QualType;
const Attribute = aro.Attribute;
const Visibility = Attribute.Args.Visibility;
const Data = @import("Data.sig");
const Lower = @import("Lower.sig");
const Inline = @import("Inline.sig");
const Lto = @import("Lto.sig");
const recipes = @import("recipes.sig");
const machine = @import("machine.sig");
const wasm_text = @import("wasm_text.sig");
const inlining = @import("always_inline.sig");
const sanitize = @import("sanitize.sig");

const Module = @This();

pub const Error = error{ OutOfMemory, NoSpace, Unsupported, Reported };

pub const Format = enum { elf, coff, macho };
pub const Arch = sig_asm.Arch;

pub const Options = struct {
    pic: bool = false,
    pie: bool = false,
    optimize: bool = false,
    small: bool = false,
    function_sections: bool = false,
    data_sections: bool = false,
    common: bool = false,
    omit_frame_pointer: bool = true,
    unwind_tables: bool = true,
    /// The command line names them: ARM, where C has none otherwise.
    unwind_asked: bool = false,
    /// Functions and lines for debuggers; types and variables too.
    debug_lines: bool = false,
    debug_types: bool = false,
    /// As CodeView, or as DWARF of this version.
    codeview: bool = false,
    dwarf: u16 = 4,
    /// The file for what linkers do not need, if it is not to stay in the object.
    split: ?[]const u8 = null,
    /// -fsanitize=undefined
    ubsan: opt.ubsan.Options = .{},
    /// -fsanitize=thread
    tsan: bool = false,
    /// -fsanitize-coverage=
    coverage: opt.coverage.Options = .{},
    /// -ftrapv: only where a signed result does not fit.
    trap_overflow: bool = false,
    wrapv: bool = false,
    builtins: bool = true,
    strict_align: bool = false,
    /// `main` is where the program starts.
    hosted: bool = true,
    visibility: Visibility = .default,
    /// How far away variables and functions may be: `cfront.checkModel`.
    code_model: std.lang.CodeModel = .default,
    /// `inline` as before C99: a definition for all files unless it says `extern` too.
    gnu_inline: bool = false,
    tls_model: ?Attribute.Args.TlsModel = null,
    /// Without it only what says `always_inline` is copied to its callers.
    inlining: bool = true,
    vectorize: bool = true,
    /// `switch` may jump through a table.
    jump_tables: bool = true,
    /// The object says what other files may copy.
    lto: bool = false,
    /// -ffp-contract: a product and a sum of one expression in one step.
    contract: opt.fuse.Allowed = .none,
    /// Passes of the optimizer to leave out: the environment's SIG_OPT_OFF.
    off: opt.passes.Off = .{},
    /// -femulated-tls, and systems without another way: see `emulated_prefix`.
    emulated_tls: bool = false,
    /// protect.sig
    protector: @import("protect.sig").Level = .none,
    protector_buffer: u32 = 8,
    /// -fstack-clash-protection, -fstack-check: large frames and `alloca` touch every page in turn.
    probe: bool = false,
    branches: @import("branches.sig").Branches = .{},
    /// No register for floats or vectors may be used: kernels.
    general_only: bool = false,
    /// So it is in the whole program: floats are arguments and results as integers. See soft.sig.
    soft: bool = false,
    /// So it is with `double`, but the processor computes with `float`.
    soft_double: bool = false,
    /// -mno-implicit-float: registers for floats only where the program computes with floats.
    implicit_float: bool = true,
};

/// The system knows no thread-local variables: `__emutls_get_address` of compiler-rt finds those of
/// a thread, and what it gets has the name of the variable behind this. It is four words: size and
/// alignment, one of the function's, and the address of the first contents, or zero.
const emulated_prefix = "__emutls_v.";
fn threadLink(m: *Module, link: []const u8) Error![]const u8 {
    if (!m.o.emulated_tls or std.mem.startsWith(u8, link, emulated_prefix)) return link;
    return m.fmtText(emulated_prefix ++ "{s}", .{link});
}

/// What a processor of ARM's 32-bit kind has.
pub const Arm = struct {
    /// movw, movt and the rest of Thumb-2.
    v7: bool = true,
    /// ldrexb, ldrexh and the register with the thread's address.
    v6k: bool = true,
    thread_register: bool = true,
    hdiv: bool = false,
    fpu: enum { none, single, double } = .double,
    vfp3: bool = true,
    fma: bool = false,
    round: bool = false,
    blx: bool = true,
    /// Vectors travel in its registers, and the functions of `arm_neon.h` are its instructions.
    neon: bool = false,
};
/// What a RISC-V processor has.
pub const RiscV = struct { m: bool = true, a: bool = true, f: bool = true, d: bool = true, zba: bool = false, zbb: bool = false, zbs: bool = false };
/// What a LoongArch processor has.
pub const Loong = struct { f: bool = true, d: bool = true };

/// What a MIPS processor has: which release of its instructions.
pub const Mips = struct { release: u8 = 1, nan2008: bool = false };
/// What a processor of z/Architecture has; see `opt.s390x.Config`.
pub const Z = struct {
    distinct_ops: bool = false,
    load_store_on_cond: bool = false,
    miscellaneous_extensions_3: bool = false,
};
/// What a SPARC processor has; see `opt.sparc64.Config`.
pub const Sparc = struct { model: opt.sparc64.Model = .v9, leon: bool = false, popc: bool = false, fmaf: bool = false, vis3: bool = false };
/// What a processor of the 68000's family has: operations that round to 32 or 64 bits.
pub const M68k = struct { round: bool = false };
/// What an AVR device has; see `opt.avr.Config`.
pub const Avr = struct {
    mul: bool = false,
    movw: bool = false,
    far: bool = false,
    long_pc: bool = false,
    io: u8 = 0x20,
    low_first: bool = false,
    rampz: bool = false,
};
/// What an engine for WebAssembly knows; see `opt.wasm.Config`.
pub const Wasm = struct {
    sign_ext: bool = false,
    sat_convert: bool = false,
    bulk_memory: bool = false,
    len0: bool = false,
    simd: bool = false,
    atomics: bool = false,
    /// There may be more than the table of functions.
    reference_types: bool = false,
    /// All of them by name, for the linker.
    features: []const []const u8 = &.{},
};
/// WebAssembly: the type of a function, with which it is defined, called and linked.
pub const Signature = struct {
    params: []const Val,
    ret: ?Val = null,
    /// The last parameter points at what is behind `...`.
    variadic: bool = false,
    /// This file defines it.
    here: bool = false,

    pub const Val = opt.wasm.as.Val;
};
/// Who runs BPF, and which version of it; see `opt.bpf.Config`.
pub const Bpf = struct {
    /// Solana: 0 to 3. Otherwise it is the Linux kernel, with version 1 to 4.
    solana: ?u2 = null,
    version: u3 = 1,
};
/// What a PowerPC processor has; see `opt.ppc64.Config`.
pub const Ppc = struct {
    fsqrt: bool = false,
    fprnd: bool = false,
    fpcvt: bool = false,
    direct: bool = false,
    isel: bool = false,
    popcnt: bool = false,
    part: bool = false,
    ldbrx: bool = false,
    p9: bool = false,
    /// As `Arm.neon`.
    altivec: bool = false,
};

/// What `aux` of a symbol or of a call names.
pub const Sym = struct {
    kind: Kind,
    /// The name as the assembler wants it, or the instructions of a blob, one a line.
    text: []const u8,
    /// Of a blob: other functions use it too.
    keep: bool = false,

    const Kind = enum {
        /// Its address is a fixed distance away.
        direct,
        /// Its address is in the global offset table (or, on Windows, in the import table).
        indirect,
        /// Instructions to put where a call would be.
        blob,
    };
};

pub const Global = struct {
    /// Of C.
    name: []const u8,
    /// Of the assembler, unquoted.
    link: []const u8,
    kind: enum { function, variable },
    qt: QualType,
    /// The declaration with the body or initializer; of a tentative definition, the last one.
    def: ?Node.Index = null,
    tentative: bool = false,
    static: bool = false,
    /// No inline definition of C99 counts for other files unless some declaration says so.
    any_plain: bool = false,
    any_extern: bool = false,
    any_inline: bool = false,
    gnu_inline: bool = false,
    /// The definition says `extern inline`.
    extern_def: bool = false,
    thread_local: bool = false,
    needed: bool = false,
    used: bool = false,
    weak: bool = false,
    selectany: bool = false,
    is_const: bool = false,
    common: ?bool = null,
    dllimport: bool = false,
    dllexport: bool = false,
    noreturn_: bool = false,
    /// `asm("name")` gives the whole name of the assembler.
    labelled: bool = false,
    returns_twice: bool = false,
    /// Checks its `no_sanitize` attributes leave out.
    no_ubsan: opt.ubsan.Set = .{},
    no_tsan: bool = false,
    no_coverage: bool = false,
    /// Where it says so.
    returns_nonnull: ?Tree.TokenIndex = null,
    naked: bool = false,
    /// Never gets a stack protector.
    unprotected: bool = false,
    interrupt: bool = false,
    /// RISC-V: it ends with `sret`.
    supervisor: bool = false,
    /// AVR: an interrupt calls it, and others wait for its end.
    signal: bool = false,
    force_align: bool = false,
    /// macOS: the program starts without it, if nothing here defines it.
    weak_import: bool = false,
    /// Names with versions: `name@@VERSION`.
    versions: std.ArrayList([]const u8) = .empty,
    always_inline: bool = false,
    /// x86: what `target("...")` makes of the features of the command line, and its text.
    x86: ?opt.x86_lower.Set = null,
    x86_text: []const u8 = "",
    /// x86: the body of a function that is put in place; see always_inline.sig.
    placed: ?*const inlining.Kept = null,
    placing: enum { no, now, never } = .no,
    visibility: ?Visibility = null,
    section: ?[]const u8 = null,
    /// WebAssembly: names outside of the module.
    import_module: ?[]const u8 = null,
    import_name: ?[]const u8 = null,
    export_name: ?[]const u8 = null,
    alias: ?[]const u8 = null,
    weakref: ?[]const u8 = null,
    ifunc: ?[]const u8 = null,
    constructor: ?u32 = null,
    destructor: ?u32 = null,
    tls_model: ?Attribute.Args.TlsModel = null,
    alignment: u32 = 0,
    noinline_: bool = false,
    /// Inline.sig: nobody has to look at it again; what callers may take a copy of.
    looked_at: bool = false,
    kept: ?*const Inline.Fn = null,
    /// It ends the program, or runs on.
    never_returns: bool = false,
    /// `Kept.id`.
    number: u32 = opt.ir.none,
    tok: Tree.TokenIndex,

    /// The definition here is not the one other files see.
    fn onlyInline(g: *const Global) bool {
        if (g.static or g.kind != .function or !g.any_inline) return false;
        if (g.gnu_inline) return g.extern_def;
        return !g.any_plain and !g.any_extern;
    }
    pub fn isLocal(g: *const Global) bool {
        return g.static or (g.def != null and g.onlyInline());
    }
    pub fn isDefined(g: *const Global) bool {
        return g.def != null or g.alias != null or g.ifunc != null;
    }
};

pub const Problem = struct { tok: Tree.TokenIndex, text: []const u8 };

/// Some function has places that coverage counts.
counted: bool = false,
gpa: Allocator,
/// Lives as long as the module.
arena: Allocator,
tree: *const Tree,
comp: *aro.Compilation,
arch: Arch,
format: Format,
abi: opt.cabi.Abi,
features: opt.select.Features,
/// x86: the features of the function at hand, and those of the command line.
x86: opt.x86_lower.Set = .{},
x86_all: opt.x86_lower.Set = .{},
lse: bool = false,
arm: Arm = .{},
riscv: RiscV = .{},
loong: Loong = .{},
mips: Mips = .{},
ppc: Ppc = .{},
z: Z = .{},
sparc: Sparc = .{},
m68k: M68k = .{},
avr: Avr = .{},
wasm: Wasm = .{},
bpf: Bpf = .{},
/// Of BPF: variables that hold the number of one of the kernel's functions; see `Lower.helper`.
helpers: std.AutoHashMapUnmanaged(Node.Index, ?i64) = .empty,
/// The kinds of exceptions this file throws or catches: their tags have to be named.
tags: struct { cpp: bool = false, longjmp: bool = false } = .{},
/// WebAssembly: of the functions that are called or defined, by the name of the assembler.
signatures: std.array_hash_map.String(Signature) = .empty,
/// And of those that are called by their address: the number is their place in here.
indirect: std.ArrayList(Signature) = .empty,
/// What of a function the backend does not know.
why: ?[]const u8 = null,
/// LoongArch: two loads of one place stay in order.
in_order: bool = false,
o: Options,
/// The stack protector, if there is to be one.
protect: ?opt.protect.Source = null,

out: std.Io.Writer.Allocating,
globals: std.array_hash_map.String(*Global) = .empty,
/// Declarations that belong to `globals`.
known: std.AutoHashMapUnmanaged(Node.Index, void) = .empty,
queue: std.ArrayList(*Global) = .empty,
syms: std.ArrayList(Sym) = .empty,
sym_index: std.StringHashMapUnmanaged(u32) = .empty,
/// From cpp.sig, whose functions are not in `globals`: what `isOwn` of more_text.sig says of them, and `isCode`.
owner: ?struct {
    ctx: *anyopaque,
    isOwn: *const fn (ctx: *anyopaque, link: []const u8) bool,
    isCode: *const fn (ctx: *anyopaque, link: []const u8) bool,
} = null,
/// Text of constants to their label.
constants: std.StringHashMapUnmanaged(u32) = .empty,
/// String literals and static variables inside functions: a function may be compiled twice.
strings: std.AutoHashMapUnmanaged(Node.Index, u32) = .empty,
statics: std.AutoHashMapUnmanaged(Node.Index, *Static) = .empty,
/// macOS: functions for the start of the program.
starts: std.ArrayList(Start) = .empty,
statics_queue: std.ArrayList(*Static) = .empty,
/// Numbers of `.file`.
files: std.array_hash_map.Auto(aro.Source.Id, void) = .empty,
/// Of C++: the names behind those numbers.
paths: ?*const std.ArrayList([]const u8) = null,
/// What debuggers read besides lines. Of C only: cpp.sig has another one.
debug: ?@import("debug.sig").Debug = null,
/// Where relative paths begin, and the version of this compiler.
directory: []const u8 = "",
version: [4]u16 = @splat(0),
/// For the checksums of sources in CodeView, and the names those have there.
io: ?std.Io = null,
spelled: std.ArrayList([]const u8) = .empty,
/// Constants that are used, written at the end: the text of a function may be thrown away.
pool: std.ArrayList(Constant) = .empty,
ranges: std.ArrayList(Range) = .empty,
main_path: []const u8 = "",
number: u32 = 0,
problem: ?Problem = null,
mem: []align(16) u8 = &.{},
inl: Inline = .{},
/// How many functions have a `Global.number`.
numbered: u32 = 0,
lto: Lto = .{},
/// Sections `.sig_lto` of other files, and whose functions may be mixed with those of this one.
packages: []const u8 = "",
/// The same from members of archives.
archived: []const u8 = "",
key: opt.lto.Key = @splat(0),

/// A variable of a function that lives as long as the program, or a static compound literal.
pub const Static = struct { link: []const u8, sym: u32, qt: QualType, init: ?Node.Index, node: Node.Index, thread_local: bool, alignment: u32, section: ?[]const u8, is_const: bool, done: bool = false };

const Constant = struct { link: []const u8, bytes: []const u8, alignment: u32 };

pub fn deinit(m: *Module) void {
    const gpa = m.gpa;
    m.pool.deinit(gpa);
    m.out.deinit();
    m.globals.deinit(gpa);
    m.known.deinit(gpa);
    m.queue.deinit(gpa);
    m.syms.deinit(gpa);
    m.sym_index.deinit(gpa);
    m.constants.deinit(gpa);
    m.strings.deinit(gpa);
    m.statics.deinit(gpa);
    m.statics_queue.deinit(gpa);
    m.files.deinit(gpa);
    m.spelled.deinit(gpa);
    m.signatures.deinit(gpa);
    m.helpers.deinit(gpa);
    m.indirect.deinit(gpa);
    m.ranges.deinit(gpa);
    m.inl.deinit(gpa);
    m.lto.deinit(gpa);
    m.gpa.free(m.mem);
}

/// BPF for Linux, whose objects libbpf loads and the kernel checks. There is no library.
pub fn isKernel(m: *const Module) bool {
    return m.arch.isBpf() and m.bpf.solana == null;
}
/// Unwind information as `.cfi_` directives. Windows has its own (none on x86), and so has 32-bit
/// ARM: `Lower.ehabi`. Of WebAssembly only the engine knows the frames.
pub fn hasCfi(m: *const Module) bool {
    return m.o.unwind_tables and m.format != .coff and !machine.isArm32(m.arch) and !machine.isWasm(m.arch);
}
/// Whether there is more than one thread. WebAssembly has them only with two of its features;
/// without them a thread-local variable is one like the others.
pub fn hasThreads(m: *const Module) bool {
    return !machine.isWasm(m.arch) or (m.wasm.atomics and m.wasm.bulk_memory);
}
/// Windows' unwind information.
pub fn hasSeh(m: *const Module) bool {
    return m.format == .coff and m.arch != .x86;
}

pub fn asmTarget(m: *const Module) sig_asm.Target {
    return .{
        .arch = m.arch,
        .format = switch (m.format) {
            .elf => .elf,
            .coff => .coff,
            .macho => .macho,
        },
        .release6 = m.arch.isMips() and m.mips.release == 6,
        .bpf = if (m.bpf.solana) |v| switch (v) {
            0 => .sbpf0,
            1 => .sbpf1,
            2 => .sbpf2,
            3 => .sbpf3,
        } else .kernel,
    };
}

pub fn fail(m: *Module, tok: Tree.TokenIndex, comptime fmt: []const u8, args: anytype) Error {
    m.problem = .{ .tok = tok, .text = std.fmt.allocPrint(m.arena, fmt, args) catch return error.OutOfMemory };
    return error.Reported;
}

pub fn print(m: *Module, comptime fmt: []const u8, args: anytype) Error!void {
    m.out.writer.print(fmt, args) catch return error.OutOfMemory;
}

pub fn fmtText(m: *Module, comptime fmt: []const u8, args: anytype) Error![]const u8 {
    return std.fmt.allocPrint(m.arena, fmt, args) catch error.OutOfMemory;
}

// Names.

/// The name with quotes where the assembler needs them.
pub fn quoted(m: *Module, name: []const u8) Error![]const u8 {
    for (name) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '_', '.' => {},
        else => return m.fmtText("\"{s}\"", .{name}),
    };
    return name;
}
/// What C calls `name`.
pub fn linkName(m: *Module, name: []const u8) Error![]const u8 {
    return if (m.underscore()) m.fmtText("_{s}", .{name}) else name;
}
fn underscore(m: *const Module) bool {
    return m.format == .macho or (m.format == .coff and m.arch == .x86);
}
/// Windows on x86: the name says how a function is called and how many bytes it takes off the stack.
fn decorated(m: *Module, g: *const Global) Error![]const u8 {
    const ty = g.qt.get(m.comp, .func) orelse return g.link;
    const fast = switch (ty.cc) {
        .stdcall => false,
        .fastcall => true,
        else => return m.linkName(g.name),
    };
    if (ty.kind != .normal) return m.linkName(g.name);
    var n: u64 = 0;
    for (ty.params) |p| n += std.mem.alignForward(u64, p.qt.sizeofOrNull(m.comp) orelse 4, 4);
    return m.fmtText("{c}{s}@{d}", .{ @as(u8, if (fast) '@' else '_'), g.name, n });
}
/// The directive for an address in data.
pub fn pointerData(m: *const Module) []const u8 {
    return if (m.arch.is64()) ".quad" else if (m.arch == .avr) ".word" else ".long";
}
/// AVR: a pointer to a function counts words, and may go to a jump that the linker adds.
pub fn isCode(m: *const Module, link0: []const u8) bool {
    if (m.arch != .avr) return false;
    const link = std.mem.trim(u8, link0, "\"");
    if (m.owner) |x| return x.isCode(x.ctx, link);
    for (m.globals.values()) |g| if (std.mem.eql(u8, g.link, link)) return g.kind == .function;
    return false;
}
/// In front of the type of a section or symbol: `@` begins a comment on ARM.
pub fn sigil(m: *const Module) u8 {
    return if (machine.isArm32(m.arch)) '%' else '@';
}
/// A label the linker never sees.
pub fn localLabel(m: *Module, what: []const u8) Error![]const u8 {
    m.number += 1;
    return m.fmtText("{s}{s}{d}", .{ if (m.format == .macho) "L" else ".L", what, m.number });
}

pub fn addSym(m: *Module, s: Sym) Error!u32 {
    try m.syms.append(m.gpa, s);
    return @intCast(m.syms.items.len - 1);
}
/// A symbol of the assembler by its (unquoted) name.
pub fn symNamed(m: *Module, link: []const u8, indirect: bool) Error!u32 {
    const key = try m.fmtText("{s}{s}", .{ if (indirect) "*" else "=", link });
    const e = try m.sym_index.getOrPut(m.gpa, key);
    if (!e.found_existing) {
        errdefer _ = m.sym_index.remove(key);
        e.value_ptr.* = try m.addSym(.{ .kind = if (indirect) .indirect else .direct, .text = try m.quoted(link) });
    }
    return e.value_ptr.*;
}
/// A function of the C library or of compiler-rt.
pub fn library(m: *Module, name: []const u8) Error!u32 {
    if (m.globals.get(name)) |g| {
        if (g.isDefined()) m.need(g) catch return error.OutOfMemory;
        if (machine.isWasm(m.arch)) try Lower.declared(m, g, false);
        return m.symNamed(g.link, false);
    }
    return m.symNamed(try m.linkName(name), false);
}
/// WebAssembly: the type of a function, if none is known yet.
pub fn sign(m: *Module, name: []const u8, s: Signature) Error!void {
    if (m.signatures.contains(name)) return;
    var own = s;
    own.params = try m.arena.dupe(Signature.Val, s.params);
    try m.signatures.put(m.gpa, name, own);
}
/// The number of the type for calls through an address.
pub fn typeNumber(m: *Module, s: Signature) Error!u32 {
    for (m.indirect.items, 0..) |*x, i| {
        if (std.mem.eql(Signature.Val, x.params, s.params) and std.meta.eql(x.ret, s.ret)) return @intCast(i);
    }
    var own = s;
    own.params = try m.arena.dupe(Signature.Val, s.params);
    try m.indirect.append(m.gpa, own);
    return @intCast(m.indirect.items.len - 1);
}
pub fn blob(m: *Module, text: []const u8) Error!u32 {
    return m.addSym(.{ .kind = .blob, .text = text });
}

/// Lines around an `asm` of the program where only general registers may be used: `checkGeneral` of
/// driver.sig leaves out what the program wrote itself.
pub fn marks(m: *const Module) [2][]const u8 {
    return if (m.o.general_only) .{ "#APP\n", "#NO_APP\n" } else .{ "", "" };
}

/// Whether the address must come from a table: the thing may be in another file of the program.
fn isIndirect(m: *const Module, g: *const Global) bool {
    // The linker of WebAssembly makes one module, and there is one program for BPF.
    if (g.isLocal() or machine.isWasm(m.arch) or m.arch.isBpf()) return false;
    const vis = g.visibility orelse m.o.visibility;
    const hidden = vis != .default;
    switch (m.format) {
        .coff => return g.dllimport and !g.isDefined(),
        .macho => return !g.isDefined() or g.weak or g.tentative,
        .elf => {
            if (g.isDefined()) return m.o.pic and !m.o.pie and !hidden;
            // A weak symbol without a definition is 0, which no distance reaches.
            if (g.weak) return true;
            if (hidden) return false;
            return m.o.pic or m.o.pie;
        },
    }
}
pub fn symOf(m: *Module, g: *Global) Error!u32 {
    return m.asked(g, try m.addressOf(g));
}
/// `s` stands for `g`, which is needed now or when somebody still names it in the end.
fn asked(m: *Module, g: *Global, s: u32) Error!u32 {
    if (!m.inl.later or g.weakref != null) {
        try m.need(g);
        return s;
    }
    const e = try m.inl.globals.getOrPut(m.gpa, s);
    if (!e.found_existing) e.value_ptr.* = g;
    // Two declarations with one name for the linker.
    if (e.value_ptr.* != g) {
        try m.need(e.value_ptr.*);
        try m.need(g);
    }
    return s;
}
fn addressOf(m: *Module, g: *Global) Error!u32 {
    if (recipes.of(g) != null) return m.fail(g.tok, "'{s}' has no address: it is no function but instructions", .{g.name});
    if (g.weakref) |to| {
        const name = try m.linkName(to);
        return m.symNamed(name, m.format != .coff and !machine.isWasm(m.arch) and !m.arch.isBpf());
    }
    if (g.dllimport and !g.isDefined() and m.format == .coff) return m.symNamed(try m.fmtText("__imp_{s}", .{g.link}), true);
    return m.symNamed(g.link, m.isIndirect(g));
}
/// The same for a call: the linker makes a jump where one is needed.
pub fn calleeOf(m: *Module, g: *Global) Error!u32 {
    if (machine.isWasm(m.arch)) try Lower.declared(m, g, false);
    return m.asked(g, if (g.weakref) |to|
        try m.symNamed(try m.linkName(to), false)
    else if (g.dllimport and !g.isDefined() and m.format == .coff)
        try m.addressOf(g)
    else
        try m.symNamed(g.link, false));
}
pub fn need(m: *Module, g: *Global) Error!void {
    if (g.needed) return;
    g.needed = true;
    if (g.def != null) try m.queue.append(m.gpa, g);
}

// Tokens of a function.

/// The first token behind the opening brace, and the closing one.
pub fn bodyTokens(m: *const Module, def: Node.Index) [2]Tree.TokenIndex {
    const body = def.get(m.tree).function.body.?;
    const first = body.get(m.tree).compound_stmt.l_brace_tok + 1;
    const ids = m.tree.tokens.items(.id);
    var depth: u32 = 1;
    var t = first;
    while (t < ids.len) : (t += 1) switch (ids[t]) {
        .l_brace => depth += 1,
        .r_brace => {
            depth -= 1;
            if (depth == 0) break;
        },
        else => {},
    };
    return .{ first, t };
}

/// What `&&name` is: the number of the token that defines the label, in the function around `tok`.
/// A computed goto compares with it.
pub fn labelNumber(m: *const Module, tok: Tree.TokenIndex, name: []const u8) ?i64 {
    const ids = m.tree.tokens.items(.id);
    for (m.tree.root_decls.items) |d| switch (d.get(m.tree)) {
        .function => |f| {
            if (f.body == null) continue;
            const r = m.bodyTokens(d);
            if (tok < r[0] or tok >= r[1]) continue;
            for (r[0]..r[1]) |t| {
                if (ids[t] != .identifier and ids[t] != .extended_identifier) continue;
                if (ids[t + 1] == .colon and std.mem.eql(u8, m.tree.tokSlice(@intCast(t)), name)) return @intCast(t);
            }
            return null;
        },
        else => {},
    };
    return null;
}

// Declarations.

pub fn attrs(m: *Module, node: Node.Index) []const Attribute.Map.Ref {
    return m.tree.attr_map.attrs(@as(Node.OptIndex, .pack(node)));
}

/// Joins a declaration at file level, or an `extern` one inside a function, to what is known.
pub fn declare(m: *Module, node: Node.Index) Error!*Global {
    const n = node.get(m.tree);
    const name_tok, const qt = switch (n) {
        .function => |f| .{ f.name_tok, f.qt },
        .variable => |v| .{ v.name_tok, v.qt },
        else => unreachable,
    };
    const name = m.tree.tokSlice(name_tok);
    const e = try m.globals.getOrPut(m.gpa, name);
    if (!e.found_existing) {
        const g = m.arena.create(Global) catch |x| {
            _ = m.globals.pop();
            return x;
        };
        e.value_ptr.* = g;
        g.* = .{
            .name = name,
            .link = name,
            .kind = if (n == .function) .function else .variable,
            .qt = qt,
            .tok = name_tok,
            .gnu_inline = m.o.gnu_inline,
        };
        g.link = try m.linkName(name);
    }
    const g = e.value_ptr.*;
    try m.known.put(m.gpa, node, {});
    // An array gets its length from any of its declarations.
    if (g.qt.hasIncompleteSize(m.comp) and !qt.hasIncompleteSize(m.comp)) g.qt = qt;
    switch (n) {
        .function => |f| {
            if (f.static) g.static = true;
            if (f.@"inline") g.any_inline = true else g.any_plain = true;
            if (f.@"extern") g.any_extern = true;
            // What a function without a definition is called with matters more than elsewhere.
            if (machine.isWasm(m.arch) and g.def == null) if (g.qt.get(m.comp, .func)) |t| if (t.kind == .old_style) {
                g.qt = qt;
            };
            if (f.body != null) {
                g.extern_def = f.@"inline" and f.@"extern";
                g.def = node;
                g.qt = qt;
                g.tok = name_tok;
            }
        },
        .variable => |v| {
            if (v.storage_class == .static) g.static = true;
            if (v.thread_local and m.hasThreads()) g.thread_local = true;
            if (v.initializer != null) {
                g.def = node;
                g.tentative = false;
                g.qt = qt;
                g.tok = name_tok;
            } else if (v.storage_class != .@"extern" and (g.def == null or g.tentative)) {
                g.def = node;
                g.tentative = true;
                g.tok = name_tok;
            }
            if (m.inRodata(qt)) g.is_const = true;
        },
        else => unreachable,
    }
    try m.addAttributes(g, node);
    if (g.thread_local) g.link = try m.threadLink(g.link);
    if (m.format == .coff and m.arch == .x86 and g.kind == .function and !g.labelled) g.link = try m.decorated(g);
    // The library has to know which of the two ways the program begins; see `finishWasm` too.
    if (machine.isWasm(m.arch) and m.o.hosted and g.kind == .function and !g.labelled and std.mem.eql(u8, name, "main")) if (qt.get(m.comp, .func)) |t| {
        if (t.params.len == 2) g.link = "__main_argc_argv";
    };
    return g;
}

/// What a declaration stands for, or null for a variable of a function.
pub fn globalOf(m: *Module, decl: Node.Index) Error!?*Global {
    const name_tok = switch (decl.get(m.tree)) {
        .function => |f| f.name_tok,
        .variable => |v| blk: {
            if (v.storage_class != .@"extern" and !m.known.contains(decl)) return null;
            break :blk v.name_tok;
        },
        else => return null,
    };
    if (m.known.contains(decl)) return m.globals.get(m.tree.tokSlice(name_tok)).?;
    return try m.declare(decl);
}

pub fn isConst(m: *Module, qt: QualType) bool {
    if (qt.@"volatile") return false;
    if (qt.@"const") return true;
    if (qt.get(m.comp, .array)) |a| return m.isConst(a.elem);
    return false;
}

/// Whether an object of this type goes where nobody writes. For the kernel also what is `volatile`:
/// that is how a program says that it only reads what is set before it is loaded.
fn inRodata(m: *Module, qt0: QualType) bool {
    if (!m.isKernel()) return m.isConst(qt0);
    var qt = qt0;
    while (!qt.@"const") qt = (qt.get(m.comp, .array) orelse return false).elem;
    return true;
}

fn addAttributes(m: *Module, g: *Global, node: Node.Index) Error!void {
    if (m.tree.attr_map.requestedAlignment(@as(Node.OptIndex, .pack(node)), m.comp)) |a| g.alignment = @max(g.alignment, a);
    for (m.attrs(node)) |ref| {
        const a = m.tree.attr_map.get(ref);
        switch (a.args) {
            .weak => g.weak = true,
            .weak_import => g.weak_import = true,
            .selectany => g.selectany = true,
            .used, .retain => g.used = true,
            .visibility => |v| g.visibility = v,
            .section => |s| g.section = try m.arena.dupe(u8, s),
            .alias => |s| g.alias = try m.arena.dupe(u8, s),
            .import_module => |s| g.import_module = try m.arena.dupe(u8, s),
            .import_name => |s| g.import_name = try m.arena.dupe(u8, s),
            .export_name => |s| {
                g.export_name = try m.arena.dupe(u8, s);
                // Somebody outside calls it.
                g.used = true;
            },
            .ifunc => |s| g.ifunc = try m.arena.dupe(u8, s),
            .weakref => |s| {
                g.weak = true;
                if (s) |x| g.weakref = try m.arena.dupe(u8, x);
            },
            // The label is the whole name: no underscore is put in front.
            .asm_label => |s| {
                g.link = try m.arena.dupe(u8, if (std.mem.startsWith(u8, s, "\x01")) s[1..] else s);
                g.labelled = true;
            },
            .constructor => |c| g.constructor = c.priority,
            .destructor => |c| g.destructor = c.priority,
            .tls_model => |t| g.tls_model = t,
            .common => g.common = true,
            .nocommon => g.common = false,
            .dllimport => g.dllimport = true,
            .dllexport => g.dllexport = true,
            .gnu_inline => g.gnu_inline = true,
            .noreturn => g.noreturn_ = true,
            .@"noinline", .optnone => g.noinline_ = true,
            .always_inline => g.always_inline = true,
            .returns_twice => g.returns_twice = true,
            .naked => g.naked = true,
            .no_sanitize => |name| {
                if (std.mem.eql(u8, name, "thread") or std.mem.eql(u8, name, "all")) g.no_tsan = true;
                if (std.mem.eql(u8, name, "coverage") or std.mem.eql(u8, name, "all")) g.no_coverage = true;
                switch (opt.ubsan.named(name)) {
                    .set => |s| g.no_ubsan = g.no_ubsan.with(s),
                    else => {},
                }
            },
            .no_sanitize_undefined => g.no_ubsan = .all,
            .no_sanitize_thread => g.no_tsan = true,
            .no_sanitize_coverage => g.no_coverage = true,
            .returns_nonnull => g.returns_nonnull = a.tok,
            .no_stack_protector => g.unprotected = true,
            .target => |t| try @import("x86_vectors.sig").target(m, g, t.options),
            .interrupt, .interrupt_handler => {
                g.interrupt = true;
            },
            .interrupt_supervisor => {
                g.interrupt = true;
                g.supervisor = true;
            },
            .signal => {
                if (m.arch != .avr) return m.fail(g.tok, "functions that an interrupt calls are not supported on this processor", .{});
                g.signal = true;
            },
            .force_align_arg_pointer => g.force_align = true,
            .symver => |s| {
                if (m.format != .elf or machine.isWasm(m.arch)) return m.fail(g.tok, "versions of names are known on ELF targets only", .{});
                try g.versions.append(m.arena, try m.arena.dupe(u8, s));
            },
            .internal_linkage => g.static = true,
            else => {},
        }
    }
    if (g.weakref == null) {
        // `weakref` and `alias` may be two attributes.
        for (m.attrs(node)) |ref| if (m.tree.attr_map.get(ref).args == .weakref) {
            g.weakref = g.alias;
            g.alias = null;
        };
    }
}

// The file.

/// What the assembler has to know before anything else.
pub fn header(m: *Module) Error!void {
    if (machine.isWasm(m.arch)) try wasm_text.header(m);
    if (m.arch.isMips()) try m.print("\t{s}\n\t.nan {s}\n", .{ if (m.o.pic or m.o.pie) ".abicalls" else ".option pic0", if (m.mips.nan2008) "2008" else "legacy" });
}
pub fn run(m: *Module) Error!void {
    if (m.o.debug_lines) m.debug = .{ .m = m };
    try m.header();
    for (m.tree.root_decls.items) |node| switch (node.get(m.tree)) {
        .function => _ = try m.declare(node),
        .variable => |v| if (!v.implicit) {
            _ = try m.declare(node);
        },
        else => {},
    };
    for (m.tree.root_decls.items) |node| switch (node.get(m.tree)) {
        .global_asm => |a| {
            const text = try m.stringText(a.asm_str);
            // Where the assembler starts, whatever stood before.
            const own = m.marks();
            try m.print("\t.text\n{s}{s}\n{s}", .{ own[0], text, own[1] });
        },
        else => {},
    };
    for (m.globals.values()) |g| {
        if (g.alias) |to| if (m.globals.get(to)) |t| {
            if (t != g) try m.need(t);
        };
        if (g.ifunc) |to| if (m.globals.get(to)) |t| try m.need(t);
        if (g.def == null) continue;
        const root = !g.isLocal() or g.used or g.constructor != null or g.destructor != null;
        if (root) try m.need(g);
    }
    try Lto.open(m);
    var i: usize = 0;
    var k: usize = 0;
    while (i < m.queue.items.len or k < m.statics_queue.items.len) {
        if (i < m.queue.items.len) {
            const g = m.queue.items[i];
            i += 1;
            switch (g.kind) {
                .function => try Lower.function(m, g),
                .variable => try m.variable(g),
            }
        } else {
            const s = m.statics_queue.items[k];
            k += 1;
            try m.static(s);
        }
    }
    try m.writeKept();
    if (m.o.lto) try Lto.write(m);
    try Lto.end(m);
    if (m.pool.items.len != 0) try m.section("", .rodata, false, "");
    for (m.pool.items) |c| {
        try m.alignTo(m.even(c.alignment));
        try m.print("{s}:\n", .{c.link});
        try m.writeBytes(c.bytes);
    }
    try m.startsMac();
    for (m.globals.values()) |g| try m.finish(g);
    if (machine.isWasm(m.arch)) {
        for (m.globals.values()) |g| {
            if (g.kind == .function) {
                try m.finishWasm(g);
            } else if (g.used and g.needed and g.def != null) try m.print("\t.no_dead_strip {s}\n", .{try m.quoted(g.link)});
        }
    }
    try sanitize.finish(m, m.counted);
    if (m.debug) |*d| try d.end();
    if (machine.isWasm(m.arch)) return wasm_text.end(m);
    try @import("property.sig").note(m);
    switch (m.format) {
        .elf => if (!m.arch.isBpf()) try m.print("\t.section .note.GNU-stack,\"\",{c}progbits\n", .{m.sigil()}),
        .macho => try m.print("\t.subsections_via_symbols\n", .{}),
        .coff => {},
    }
}

/// The data of `Inline`.
fn writeKept(m: *Module) Error!void {
    if (m.inl.data.items.len != 0) try m.print("{s}", .{m.inl.data.items});
}

pub fn stringText(m: *Module, node: Node.Index) Error![]const u8 {
    const v = m.tree.value_map.get(node) orelse return m.fail(node.tok(m.tree), "this must be a string literal", .{});
    if (!v.is(.bytes, m.comp)) return m.fail(node.tok(m.tree), "this must be a string literal", .{});
    const b = v.toBytes(m.comp);
    return if (b.len > 0 and b[b.len - 1] == 0) b[0 .. b.len - 1] else b;
}

/// Aliases, and weak or hidden names that are defined elsewhere.
fn finish(m: *Module, g: *Global) Error!void {
    const name = try m.quoted(g.link);
    if (g.isDefined()) for (g.versions.items) |x| try m.print("\t.symver {s}, {s}\n", .{ name, x });
    if (g.weakref) |to| {
        if (g.needed) try m.print("\t{s} {s}\n", .{ weakReference(m), try m.quoted(try m.linkName(to)) });
        return;
    }
    if (g.alias orelse g.ifunc) |to| {
        const target = if (m.globals.get(to)) |t| t.link else try m.linkName(to);
        try m.linkage(g, name);
        if (m.format == .elf) try m.print("\t.type {s},{c}{s}\n", .{ name, m.sigil(), if (g.ifunc != null) "gnu_indirect_function" else if (g.kind == .function) "function" else if (g.thread_local and !m.o.emulated_tls) "tls_object" else "object" });
        if (g.ifunc != null and m.format != .elf) return m.fail(g.tok, "ifunc is known on ELF targets only", .{});
        if (g.ifunc != null and m.arch.isBpf()) return m.fail(g.tok, "ifunc is not known on this processor", .{});
        // The lowest bit of a function's address says Thumb: an alias has to know.
        const how = if (m.arch == .thumb and g.kind == .function and g.ifunc == null) ".thumb_set" else ".set";
        return m.print("\t{s} {s}, {s}\n", .{ how, name, try m.quoted(target) });
    }
    if (g.def != null or !g.needed) return;
    if (g.weak or g.weak_import) try m.print("\t{s} {s}\n", .{ weakReference(m), name });
    if (g.visibility) |v| if (m.isShown(v) and m.format == .elf) try m.print("\t.{t} {s}\n", .{ v, name });
}
/// WebAssembly: what the linker wants to know about functions besides.
fn finishWasm(m: *Module, g: *Global) Error!void {
    const name = try m.quoted(g.link);
    if (g.weakref != null) {
        if (g.needed) try Lower.declared(m, g, true);
        return;
    }
    if (g.alias != null or g.ifunc != null) {
        if (g.ifunc != null) return m.fail(g.tok, "ifunc is not known on WebAssembly", .{});
        // It has the type of the other one.
        if (m.signatures.getPtr(name)) |s| s.here = true;
    } else if (g.def == null) {
        if (!g.needed) return;
        // One whose address is taken without a call, and one that never had a prototype.
        try Lower.declared(m, g, true);
        if (g.import_module) |x| {
            try m.print("\t.import_module {s}, ", .{name});
            try m.writeText(x);
            try m.print("\n", .{});
        }
        if (g.import_name) |x| {
            try m.print("\t.import_name {s}, ", .{name});
            try m.writeText(x);
            try m.print("\n", .{});
        }
        return;
    } else if (!g.needed) return;
    if (g.used) try m.print("\t.no_dead_strip {s}\n", .{name});
    if (g.export_name) |x| {
        try m.print("\t.export_name {s}, ", .{name});
        try m.writeText(x);
        try m.print("\n", .{});
    }
    if (g.def == null or !m.o.hosted or !std.mem.eql(u8, g.link, "main")) return;
    // Under this name the library looks for a `main` without parameters.
    const t = m.signatures.get(name) orelse return;
    if (t.params.len != 0 or t.ret == null or t.ret.? != .i32) return;
    try m.print("\t.globl __main_void\n\t.hidden __main_void\n\t.type __main_void,@function\n\t.set __main_void, main\n", .{});
}
/// Whether a directive says it. WebAssembly has no name for `protected`, which hides nothing.
fn isShown(m: *const Module, v: Visibility) bool {
    return v != .default and !(v == .protected and machine.isWasm(m.arch));
}
fn weakReference(m: *const Module) []const u8 {
    return if (m.format == .macho) ".weak_reference" else ".weak";
}

/// Global or local, weak, hidden.
pub fn linkage(m: *Module, g: *const Global, name: []const u8) Error!void {
    if (g.isLocal()) return;
    const vis = g.visibility orelse m.o.visibility;
    const weak = g.weak or (g.selectany and m.format != .coff);
    switch (m.format) {
        .elf => {
            try m.print("\t.{s} {s}\n", .{ if (weak) "weak" else "globl", name });
            if (m.isShown(vis)) try m.print("\t.{t} {s}\n", .{ vis, name });
        },
        .macho => {
            try m.print("\t.globl {s}\n", .{name});
            if (weak) try m.print("\t.weak_definition {s}\n", .{name});
            if (vis != .default) try m.print("\t.private_extern {s}\n", .{name});
            if (g.used) try m.print("\t.no_dead_strip {s}\n", .{name});
        },
        .coff => {
            try m.print("\t.{s} {s}\n", .{ if (weak) "weak" else "globl", name });
            if (g.dllexport) {
                try m.print("\t.section .drectve,\"yn\"\n\t.ascii \" -export:{s}{s}\"\n", .{ g.link, if (g.kind == .variable) ",data" else "" });
            }
        },
    }
}

/// The section a definition goes to, for `.section`.
pub fn section(m: *Module, name: []const u8, kind: enum { text, data, rodata, relro, bss, tdata, tbss }, own: bool, link: []const u8) Error!void {
    switch (m.format) {
        .elf => {
            const flags: []const u8, const ty: []const u8 = switch (kind) {
                .text => .{ "ax", "progbits" },
                .data, .relro => .{ "aw", "progbits" },
                .rodata => .{ "a", "progbits" },
                .bss => .{ "aw", "nobits" },
                .tdata => .{ "awT", "progbits" },
                .tbss => .{ "awT", "nobits" },
            };
            const base = if (name.len != 0) name else switch (kind) {
                .text => ".text",
                .data => ".data",
                .relro => ".data.rel.ro",
                .rodata => ".rodata",
                .bss => ".bss",
                .tdata => ".tdata",
                .tbss => ".tbss",
            };
            const whole = if (own and name.len == 0) try m.fmtText("{s}.{s}", .{ base, link }) else base;
            try m.print("\t.section {s},\"{s}\",{c}{s}\n", .{ try m.quoted(whole), flags, m.sigil(), ty });
        },
        .macho => {
            if (name.len != 0) return m.print("\t.section {s}\n", .{name});
            try m.print("\t.section {s}\n", .{switch (kind) {
                .text => "__TEXT,__text,regular,pure_instructions",
                .data => "__DATA,__data",
                .rodata => "__TEXT,__const",
                .relro => "__DATA,__const",
                .bss => "__DATA,__bss,zerofill",
                .tdata => "__DATA,__thread_data,thread_local_regular",
                .tbss => "__DATA,__thread_bss,thread_local_zerofill",
            }});
        },
        .coff => {
            const flags = switch (kind) {
                .text => "xr",
                .data => "dw",
                .rodata, .relro => "dr",
                .bss => "bw",
                .tdata, .tbss => "dw",
            };
            const base = if (name.len != 0) name else switch (kind) {
                .text => ".text",
                .data => ".data",
                .rodata, .relro => ".rdata",
                .bss => ".bss",
                .tdata, .tbss => ".tls$",
            };
            try m.print("\t.section {s},\"{s}\"\n", .{ try m.quoted(base), flags });
        },
    }
}

/// z/Architecture finds an address by its distance in halves: nothing may begin between two.
fn even(m: *const Module, alignment: u32) u32 {
    return if (m.arch == .s390x) @max(2, alignment) else alignment;
}
pub fn alignTo(m: *Module, alignment: u32) Error!void {
    if (alignment > 1) try m.print("\t.p2align {d}\n", .{std.math.log2_int(u32, alignment)});
}

fn variable(m: *Module, g: *Global) Error!void {
    if (g.qt.hasIncompleteSize(m.comp)) {
        // A tentative array of unknown length has one element.
        return m.fail(g.tok, "'{s}' has an incomplete type", .{g.name});
    }
    const init = g.def.?.get(m.tree).variable.initializer;
    try m.object(.{
        .g = g,
        .link = g.link,
        .qt = g.qt,
        .init = init,
        .thread_local = g.thread_local,
        .alignment = @max(g.alignment, g.qt.alignof(m.comp)),
        .section = g.section,
        .is_const = g.is_const and (!g.weak or m.isKernel()),
        .tok = g.tok,
    });
    if (g.constructor != null or g.destructor != null) return m.fail(g.tok, "constructor on a variable", .{});
}

fn static(m: *Module, s: *Static) Error!void {
    if (s.done) return;
    s.done = true;
    try m.object(.{
        .g = null,
        .link = s.link,
        .qt = s.qt,
        .init = s.init,
        .thread_local = s.thread_local,
        .alignment = s.alignment,
        .section = s.section,
        .is_const = s.is_const,
        .tok = s.node.tok(m.tree),
    });
}

const Object = struct {
    g: ?*const Global,
    link: []const u8,
    qt: QualType,
    init: ?Node.Index,
    thread_local: bool,
    alignment: u32,
    section: ?[]const u8,
    is_const: bool,
    tok: Tree.TokenIndex,
};

fn object(m: *Module, x0: Object) Error!void {
    var x = x0;
    x.alignment = m.even(x.alignment);
    if (x.thread_local and m.arch.isBpf()) return m.fail(x.tok, "thread-local variables are not supported on this processor", .{});
    const name = try m.quoted(x.link);
    var data: Data = .{ .m = m };
    defer data.deinit();
    try data.build(x.qt, x.init);
    const size = data.bytes.items.len;
    const empty = data.isZero();
    if (x.thread_local and m.o.emulated_tls) return m.threadLocalEmulated(x, &data);
    if (x.thread_local and m.format == .macho) return m.threadLocalMachO(x, &data);
    if (x.g) |g| {
        const common = (g.common orelse m.o.common) and !machine.isWasm(m.arch);
        if (g.tentative and common and !g.static and !g.weak and x.section == null and !x.thread_local and m.format != .macho) {
            if (m.format == .elf) if (g.visibility) |v| if (v != .default) try m.print("\t.{t} {s}\n", .{ v, name });
            // COFF gives the alignment as a power of two.
            return m.print("\t.comm {s}, {d}, {d}\n", .{ name, @max(size, 1), if (m.format == .coff) std.math.log2_int(u32, x.alignment) else x.alignment });
        }
        try m.linkage(g, name);
    }
    const once = if (x.g) |g| g.selectany and m.format == .coff else false;
    if (once) {
        try m.print("\t.section {s}${s},\"{s}\",discard,{s}\n", .{ if (x.is_const) ".rdata" else ".data", x.link, if (x.is_const) "dr" else "dw", name });
    } else try m.section(
        x.section orelse "",
        if (x.thread_local) (if (empty and m.format != .coff) .tbss else .tdata) else if (x.is_const) (if (data.relocs.items.len != 0) .relro else .rodata) else if (empty and (x.section == null or (m.isKernel() and std.mem.startsWith(u8, x.section.?, ".bss")))) .bss else .data,
        m.o.data_sections,
        x.link,
    );
    try m.alignTo(x.alignment);
    if (m.format == .elf) {
        try m.print("\t.type {s},{c}{s}\n", .{ name, m.sigil(), if (x.thread_local) "tls_object" else "object" });
        try m.print("\t.size {s}, {d}\n", .{ name, size });
    }
    try m.print("{s}:\n", .{name});
    // Two names must not share an address, and Mach-O cuts sections at symbols.
    if (size == 0 and m.format != .elf) return m.print("\t.zero 1\n", .{});
    try data.write();
}

pub const Bytes = struct {
    bytes: [32]u8 = @splat(0),
    len: usize,
    pub fn slice(b: *const Bytes) []const u8 {
        return b.bytes[0..b.len];
    }
};

/// A number of the front end as a value of type `qt`, its lowest byte first (see `inMemory`); null:
/// it is no number.
pub fn scalarBytes(m: *Module, v: aro.Value, qt: QualType, node: Node.Index) Error!?Bytes {
    const comp = m.comp;
    const sk = qt.scalarKind(comp);
    if (sk == .none) return null;
    const size = qt.sizeof(comp);
    if (size > 32) return m.fail(node.tok(m.tree), "constants of more than 256 bits are not supported", .{});
    var b: Bytes = .{ .len = @intCast(size) };
    switch (sk) {
        .float => if (!m.floatBytes(b.bytes[0..], v.toFloat(f128, comp), qt)) return m.fail(node.tok(m.tree), "constants of this floating point type are not supported", .{}),
        .complex_float => {
            const part = qt.toReal(comp);
            const half: usize = @intCast(size / 2);
            if (!m.floatBytes(b.bytes[0..], v.toFloat(f128, comp), part) or !m.floatBytes(b.bytes[half..], v.imag(f128, comp), part))
                return m.fail(node.tok(m.tree), "constants of this complex type are not supported", .{});
        },
        .complex_int => return null,
        else => {
            const x: i128 = switch (comp.interner.get(v.ref())) {
                .null => 0,
                .int => v.toInt(i128, comp) orelse @bitCast(v.toInt(u128, comp) orelse return m.fail(node.tok(m.tree), "constants of more than 128 bits are not supported", .{})),
                else => return null,
            };
            std.mem.writeInt(i128, b.bytes[0..16], x, .little);
            if (size > 16 and x < 0) @memset(b.bytes[16..], 0xff);
            if (sk == .bool) b.bytes[0] = @intFromBool(x != 0);
        },
    }
    return b;
}
/// MIPS before the standard of 2008: a quiet NaN has a 0 where others have a 1.
pub fn oldNan(m: *const Module) bool {
    return m.arch.isMips() and !m.mips.nan2008;
}
/// Such a one, of 32, 64 or 128 bits.
pub fn quietNan(bits: u32) u128 {
    return switch (bits) {
        32 => 0x7fbf_ffff,
        64 => 0x7ff7_ffff_ffff_ffff,
        else => 0x7fff_7fff_ffff_ffff_ffff_ffff_ffff_ffff,
    };
}
/// The same bytes as this processor has them in memory.
pub fn inMemory(m: *const Module, b: *Bytes, qt: QualType) void {
    if (!m.arch.isBig()) return;
    const parts: usize = switch (qt.scalarKind(m.comp)) {
        .complex_float, .complex_int => 2,
        else => 1,
    };
    turn(b.bytes[0..b.len], b.len / parts);
    // The 68881: sign and exponent, 16 bits of nothing, the digits.
    if (m.arch == .m68k and b.len / parts == 12) for (0..parts) |k| {
        const x = b.bytes[12 * k ..][0..4];
        x.* = .{ x[2], x[3], 0, 0 };
    };
}
/// Every `unit` bytes the other way around.
fn turn(bytes: []u8, unit: usize) void {
    var i: usize = 0;
    while (unit > 1 and i + unit <= bytes.len) : (i += unit) std.mem.reverse(u8, bytes[i..][0..unit]);
}
/// A number in memory, from its bytes with the lowest one first.
pub fn pooled(m: *Module, bytes: []const u8, alignment: u32) Error!u32 {
    const own = try m.arena.dupe(u8, bytes);
    if (m.arch.isBig()) turn(own, own.len);
    return m.constant(own, alignment);
}
/// The same for a long double of 80 bits.
pub fn pooled80(m: *Module, bytes: *const [10]u8) Error!u32 {
    if (m.arch == .m68k) return m.constant(&opt.m68k_long.bytes(bytes), 4);
    return m.constant(&(bytes.* ++ @as([6]u8, @splat(0))), 16);
}
/// The bytes of a string literal, of which Aro keeps wide characters as this machine has them.
pub fn literal(m: *Module, node: Node.Index) Error!?[]const u8 {
    const v = m.tree.value_map.get(node) orelse return null;
    const s = v.toBytes(m.comp);
    const unit: usize = @intCast(node.qt(m.tree).childType(m.comp).sizeof(m.comp));
    const host_big = comptime @import("builtin").cpu.arch.endian() == .big;
    if (unit <= 1 or m.arch.isBig() == host_big) return s;
    const own = try m.arena.dupe(u8, s);
    turn(own, unit);
    return own;
}
fn floatBytes(m: *Module, to: []u8, x: f128, qt: QualType) bool {
    if (std.math.isNan(x) and m.oldNan()) {
        const bits = qt.base(m.comp).type.float.bits(m.comp);
        if (bits == 32 or bits == 64 or bits == 128) {
            std.mem.writeInt(u128, to[0..16], quietNan(bits), .little);
            return true;
        }
    }
    switch (qt.base(m.comp).type.float.bits(m.comp)) {
        16 => {
            if (qt.base(m.comp).type.float == .bf16) return false;
            std.mem.writeInt(u16, to[0..2], @bitCast(@as(f16, @floatCast(x))), .little);
        },
        32 => std.mem.writeInt(u32, to[0..4], @bitCast(@as(f32, @floatCast(x))), .little),
        64 => std.mem.writeInt(u64, to[0..8], @bitCast(@as(f64, @floatCast(x))), .little),
        80 => std.mem.writeInt(u80, to[0..10], @bitCast(@as(f80, @floatCast(x))), .little),
        128 => std.mem.writeInt(u128, to[0..16], @bitCast(x), .little),
        else => return false,
    }
    return true;
}

/// What `__emutls_get_address` wants to know, and before it what the variable begins with.
fn threadLocalEmulated(m: *Module, x: Object, data: *Data) Error!void {
    const name = try m.quoted(x.link);
    const size = data.bytes.items.len;
    const empty = data.isZero();
    const from = try m.quoted(try m.fmtText("__emutls_t.{s}", .{x.link[emulated_prefix.len..]}));
    if (!empty) {
        try m.section(x.section orelse "", if (data.relocs.items.len != 0) .relro else .rodata, m.o.data_sections, x.link);
        try m.alignTo(x.alignment);
        if (m.format == .elf) try m.print("\t.type {s},{c}object\n\t.size {s}, {d}\n", .{ from, m.sigil(), from, size });
        try m.print("{s}:\n", .{from});
        try data.write();
    }
    if (x.g) |g| try m.linkage(g, name);
    const word = m.pointerData();
    const bytes: u32 = if (m.arch.is64()) 8 else 4;
    try m.section("", .data, m.o.data_sections, x.link);
    try m.alignTo(bytes);
    if (m.format == .elf) try m.print("\t.type {s},{c}object\n\t.size {s}, {d}\n", .{ name, m.sigil(), name, 4 * bytes });
    try m.print("{s}:\n\t{s} {d}\n\t{s} {d}\n\t{s} 0\n\t{s} {s}\n", .{ name, word, size, word, @max(1, x.alignment), word, word, if (empty) "0" else from });
}

fn threadLocalMachO(m: *Module, x: Object, data: *Data) Error!void {
    const name = try m.quoted(x.link);
    const init = try m.quoted(try m.fmtText("{s}$tlv$init", .{x.link}));
    try m.section("", if (data.isZero()) .tbss else .tdata, false, "");
    try m.alignTo(x.alignment);
    try m.print("{s}:\n", .{init});
    try data.write();
    try m.print("\t.section __DATA,__thread_vars,thread_local_variables\n", .{});
    if (x.g) |g| try m.linkage(g, name);
    try m.print("\t.p2align 3\n{s}:\n\t.quad __tlv_bootstrap\n\t.quad 0\n\t.quad {s}\n", .{ name, init });
}

/// Bytes that never change, by their value.
pub fn constant(m: *Module, bytes: []const u8, alignment: u32) Error!u32 {
    const key = try m.fmtText("{d}:{s}", .{ alignment, bytes });
    if (m.constants.get(key)) |s| return s;
    const link = try m.localLabel("C");
    try m.pool.append(m.gpa, .{ .link = link, .bytes = try m.arena.dupe(u8, bytes), .alignment = alignment });
    const s = try m.symNamed(link, false);
    try m.constants.put(m.gpa, key, s);
    return s;
}

pub fn writeBytes(m: *Module, bytes: []const u8) Error!void {
    var i: usize = 0;
    while (i < bytes.len) {
        var z = i;
        while (z < bytes.len and bytes[z] == 0) z += 1;
        if (z - i >= 16 or (z == bytes.len and z - i > 1)) {
            try m.print("\t.zero {d}\n", .{z - i});
            i = z;
        } else if (bytes.len - i >= 8) {
            try m.print("\t.quad 0x{x}\n", .{std.mem.readInt(u64, bytes[i..][0..8], if (m.arch.isBig()) .big else .little)});
            i += 8;
        } else {
            try m.print("\t.byte 0x{x}\n", .{bytes[i]});
            i += 1;
        }
    }
}

/// The symbol of a string literal.
pub fn string(m: *Module, node: Node.Index) Error!u32 {
    if (m.strings.get(node)) |s| return s;
    const bytes = (try m.literal(node)) orelse return m.fail(node.tok(m.tree), "string literal without a value", .{});
    const s = try m.constant(bytes, @max(1, node.qt(m.tree).childType(m.comp).alignof(m.comp)));
    try m.strings.put(m.gpa, node, s);
    return s;
}

/// The symbol of a static variable inside a function, or of a static compound literal.
pub fn staticOf(m: *Module, node: Node.Index, name: []const u8, qt: QualType, init: ?Node.Index, thread_local: bool) Error!*Static {
    if (m.statics.get(node)) |s| return s;
    m.number += 1;
    var link: []const u8 = try m.fmtText("{s}{s}.{d}", .{ if (m.underscore()) "_" else "", name, m.number });
    if (thread_local and m.hasThreads()) link = try m.threadLink(link);
    const s = try m.arena.create(Static);
    s.* = .{
        .link = link,
        .sym = try m.symNamed(link, false),
        .qt = qt,
        .init = init,
        .node = node,
        .thread_local = thread_local and m.hasThreads(),
        .alignment = qt.alignof(m.comp),
        .section = null,
        .is_const = m.inRodata(qt),
    };
    for (m.attrs(node)) |ref| switch (m.tree.attr_map.get(ref).args) {
        .section => |x| s.section = try m.arena.dupe(u8, x),
        .alignment => |x| s.alignment = @max(s.alignment, x orelse m.comp.target.defaultAlignment()),
        else => {},
    };
    try m.statics.put(m.gpa, node, s);
    try m.statics_queue.append(m.gpa, s);
    return s;
}

// Constructors.

pub fn constructors(m: *Module, g: *const Global) Error!void {
    inline for (.{ "constructor", "destructor" }) |which| if (@field(g, which)) |priority| one: {
        const first = which[0] == 'c';
        const wasm_ = machine.isWasm(m.arch);
        const name = if (wasm_ and !first) try m.atExit(g) else try m.quoted(g.link);
        if (wasm_) if (g.qt.get(m.comp, .func)) |t| if (t.params.len != 0) return m.fail(g.tok, "a constructor or destructor with parameters on WebAssembly", .{});
        switch (m.format) {
            .elf => {
                const base = if (first or wasm_) "init_array" else "fini_array";
                if (priority == 65535)
                    try m.print("\t.section .{s},\"aw\",{c}{s}\n", .{ base, m.sigil(), base })
                else
                    try m.print("\t.section .{s}.{d:0>5},\"aw\",{c}{s}\n", .{ base, priority, m.sigil(), base });
            },
            .macho => {
                // The linker does not know of priorities: they are in order within the file.
                try m.starts.append(m.arena, .{ .name = if (first) name else try m.atExitMac(g), .priority = priority });
                break :one;
            },
            .coff => {
                const base = if (first) ".ctors" else ".dtors";
                if (priority == 65535)
                    try m.print("\t.section {s},\"dw\"\n", .{base})
                else
                    try m.print("\t.section {s}.{d:0>5},\"dw\"\n", .{ base, 65535 - priority });
            },
        }
        if (m.arch == .avr or m.arch.isBpf()) return m.fail(g.tok, "constructor and destructor functions are not supported on this processor", .{});
        try m.print("\t.p2align {d}\n\t{s} {s}\n", .{ @as(u32, if (m.arch.is64()) 3 else 2), m.pointerData(), name });
    };
}

const Start = struct {
    name: []const u8,
    priority: u32,
    fn before(_: void, a: Start, b: Start) bool {
        return a.priority < b.priority;
    }
};
fn startsMac(m: *Module) Error!void {
    if (m.starts.items.len == 0) return;
    std.mem.sort(Start, m.starts.items, {}, Start.before); // keeps the order of equal ones
    try m.print("\t.section __DATA,__mod_init_func,mod_init_funcs\n\t.p2align 3\n", .{});
    for (m.starts.items) |x| try m.print("\t{s} {s}\n", .{ m.pointerData(), x.name });
}
/// The same for macOS, whose loader no longer looks at a list for the end.
fn atExitMac(m: *Module, g: *const Global) Error![]const u8 {
    const name = try m.quoted(g.link);
    const at_start = try m.quoted(try m.fmtText("{s}.at_start", .{g.link}));
    try m.section("", .text, m.o.function_sections, at_start);
    switch (m.arch) {
        .x86_64 => try m.print("\t.p2align 4\n{s}:\n\tleaq {s}(%rip), %rdi\n\txorl %esi, %esi\n\tleaq ___dso_handle(%rip), %rdx\n\tjmp ___cxa_atexit\n", .{ at_start, name }),
        .aarch64 => try m.print("\t.p2align 2\n{s}:\n\tadrp x0, {s}@PAGE\n\tadd x0, x0, {s}@PAGEOFF\n\tmov x1, #0\n\tadrp x2, ___dso_handle@PAGE\n\tadd x2, x2, ___dso_handle@PAGEOFF\n\tb ___cxa_atexit\n", .{ at_start, name, name }),
        else => return m.fail(g.tok, "destructor functions are not supported on this processor", .{}),
    }
    return at_start;
}

/// WebAssembly has no list of functions for the end of the program. The function given back is one
/// for its start, and asks the library to call `g` at the end.
fn atExit(m: *Module, g: *const Global) Error![]const u8 {
    const w: []const u8 = if (m.arch.is64()) "i64" else "i32";
    const ptr: Signature.Val = if (m.arch.is64()) .i64 else .i32;
    const name = try m.quoted(g.link);
    const at_end = try m.quoted(try m.fmtText("{s}.at_end", .{g.link}));
    const at_start = try m.quoted(try m.fmtText("{s}.at_start", .{g.link}));
    const ask = m.syms.items[try m.library("__cxa_atexit")].text;
    try m.sign(ask, .{ .params = &.{ ptr, ptr, ptr }, .ret = .i32 });
    const gives = if (m.signatures.get(name)) |s| s.ret != null else false;
    try m.section("", .text, m.o.function_sections, at_start);
    try m.print("\t.type {s},@function\n{s}:\n\t.functype {s} ({s}) -> ()\n\tcall {s}\n{s}\tend_function\n", .{ at_end, at_end, at_end, w, name, if (gives) "\tdrop\n" else "" });
    try m.print("\t.hidden __dso_handle\n\t.type {s},@function\n{s}:\n\t.functype {s} () -> ()\n\t{s}.const {s}\n\t{s}.const 0\n\t{s}.const __dso_handle\n\tcall {s}\n\tdrop\n\tend_function\n", .{ at_start, at_start, at_start, w, at_end, w, w, ask });
    return at_start;
}

// Source lines.

/// The number `.loc` knows a source by.
pub fn fileNumber(m: *Module, id: aro.Source.Id) Error!u32 {
    const e = try m.files.getOrPut(m.gpa, id);
    const n: u32 = @intCast(e.index + 1);
    if (e.found_existing) return n;
    const path = if (m.paths) |p| p.items[@as(u32, @bitCast(id))] else m.comp.getSource(id).path;
    if (m.o.codeview) {
        try m.codeviewFile(n, path);
        return n;
    }
    try m.print("\t.file {d} ", .{n});
    try m.writeText(path);
    try m.print("\n", .{});
    return n;
}
/// Debuggers on Windows want whole paths, and compare what they find there with the checksum.
fn codeviewFile(m: *Module, n: u32, path: []const u8) Error!void {
    const full = if (m.directory.len == 0) path else try std.fs.path.resolveAlloc(m.arena, &.{ m.directory, path });
    // The text of a function may be thrown away, and the numbers of its files with it.
    m.spelled.shrinkRetainingCapacity(n - 1);
    try m.spelled.append(m.gpa, full);
    try m.print("\t.cv_file {d} ", .{n});
    try m.writeText(full);
    if (m.io) |io| if (std.Io.Dir.cwd().readFileAlloc(io, path, m.gpa, .unlimited)) |text| {
        defer m.gpa.free(text);
        var sum: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(text, &sum, .{});
        try m.print(" \"{x}\" 3", .{&sum});
    } else |e| if (e == error.OutOfMemory) return error.OutOfMemory;
    try m.print("\n", .{});
}
/// In quotes, as `.ascii` and `.file` read it.
fn writeText(m: *Module, text: []const u8) Error!void {
    try m.print("\"", .{});
    for (text) |c| switch (c) {
        '"', '\\' => try m.print("\\{c}", .{c}),
        ' '...'!', '#'...'[', ']'...'~' => try m.print("{c}", .{c}),
        else => try m.print("\\{o:0>3}", .{c}),
    };
    try m.print("\"", .{});
}

/// A function's code is between the two labels.
pub const Range = struct { start: []const u8, end: []const u8 };
