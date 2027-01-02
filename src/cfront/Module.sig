//! What the text of one file is written with: names as the assembler and the linker want them,
//! sections, what the processor and the options are, and the output. The printers of functions
//! (`*_text.sig`), machine.sig and the files about protection and sanitizers write through it;
//! cpp.sig fills it in for a file.
//!
//! The whole file becomes one text for zpm's assembler, as with GCC. So inline assembly, assembly
//! at file level, aliases, sections and unwind tables need no second way, and `-S` is this text.

const std = @import("std");
const Allocator = std.mem.Allocator;
const opt = @import("sig_opt");
const sig_asm = @import("sig_asm");
const machine = @import("machine.sig");
const wasm_text = @import("wasm_text.sig");

const Module = @This();

pub const Error = error{ OutOfMemory, NoSpace, Unsupported, Reported };

pub const Format = enum { elf, coff, macho };
pub const Arch = sig_asm.Arch;
/// What other modules of the program see of a name.
pub const Visibility = enum { default, hidden, protected };
/// How a thread finds its variables, by the names of `-ftls-model`.
pub const TlsModel = enum { @"global-dynamic", @"local-dynamic", @"initial-exec", @"local-exec" };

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
    tls_model: ?TlsModel = null,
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
/// `s`: what LA32R, the smallest processor of 32 bits, lacks (feature 32s).
pub const Loong = struct { f: bool = true, d: bool = true, s: bool = true };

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
    /// Functions have descriptions, in `.opd`.
    elfv1: bool = false,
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

/// The function that is written, for the linker.
pub const Global = struct {
    /// The name of the assembler, unquoted.
    link: []const u8,
    static: bool = false,
    used: bool = false,
    weak: bool = false,
    selectany: bool = false,
    dllexport: bool = false,
    /// Its name for `-export:`, where that is another one: GNU's linker puts C's underscore there itself.
    exported: []const u8 = "",
    interrupt: bool = false,
    /// AVR: an interrupt calls it, and others wait for its end.
    signal: bool = false,
    force_align: bool = false,
    visibility: ?Visibility = null,
    section: ?[]const u8 = null,
    alignment: u32 = 0,

    pub fn isLocal(g: *const Global) bool {
        return g.static;
    }
};

gpa: Allocator,
/// Lives as long as the module.
arena: Allocator,
arch: Arch,
format: Format,
abi: opt.cabi.Abi,
features: opt.select.Features,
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
/// The kinds of exceptions this file throws or catches: their tags have to be named.
tags: struct { cpp: bool = false, longjmp: bool = false } = .{},
/// WebAssembly: of the functions that are called or defined, by the name of the assembler.
signatures: std.array_hash_map.String(Signature) = .empty,
/// And of those that are called by their address: the number is their place in here.
indirect: std.ArrayList(Signature) = .empty,
/// What of a function the backend does not know.
why: ?[]const u8 = null,
/// What is wrong with it, behind `error.Reported`.
problem: ?[]const u8 = null,
/// LoongArch: two loads of one place stay in order.
in_order: bool = false,
o: Options,
/// The stack protector, if there is to be one.
protect: ?opt.protect.Source = null,

out: std.Io.Writer.Allocating,
syms: std.ArrayList(Sym) = .empty,
sym_index: std.StringHashMapUnmanaged(u32) = .empty,
/// Who knows the functions of the file: what `isOwn` of more_text.sig says of them, and `isCode`.
owner: ?struct {
    ctx: *anyopaque,
    isOwn: *const fn (ctx: *anyopaque, link: []const u8) bool,
    isCode: *const fn (ctx: *anyopaque, link: []const u8) bool,
} = null,
/// Sources in the order of their numbers for `.file`: places in `paths`.
files: std.array_hash_map.Auto(u32, void) = .empty,
paths: ?*const std.ArrayList([]const u8) = null,
/// Where relative paths begin.
directory: []const u8 = "",
/// For the checksums of sources in CodeView, and the names those have there.
io: ?std.Io = null,
spelled: std.ArrayList([]const u8) = .empty,
ranges: std.ArrayList(Range) = .empty,
number: u32 = 0,

pub fn deinit(m: *Module) void {
    const gpa = m.gpa;
    m.out.deinit();
    m.syms.deinit(gpa);
    m.sym_index.deinit(gpa);
    m.files.deinit(gpa);
    m.spelled.deinit(gpa);
    m.signatures.deinit(gpa);
    m.indirect.deinit(gpa);
    m.ranges.deinit(gpa);
}

/// BPF for Linux, whose objects libbpf loads and the kernel checks. There is no library.
pub fn isKernel(m: *const Module) bool {
    return m.arch.isBpf() and m.bpf.solana == null;
}
/// Unwind information as `.cfi_` directives. 64-bit Windows has its own, and so has 32-bit
/// ARM: `Function.ehabi`. Of WebAssembly only the engine knows the frames.
pub fn hasCfi(m: *const Module) bool {
    return m.o.unwind_tables and !m.hasSeh() and !machine.isArm32(m.arch) and !machine.isWasm(m.arch);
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

/// What the file is refused for, in words.
pub fn fail(m: *Module, comptime fmt: []const u8, args: anytype) Error {
    m.problem = std.fmt.allocPrint(m.arena, fmt, args) catch return error.OutOfMemory;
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
/// The directive for an address in data.
pub fn pointerData(m: *const Module) []const u8 {
    return if (m.arch.is64()) ".quad" else if (m.arch == .avr) ".word" else ".long";
}
/// AVR: a pointer to a function counts words, and may go to a jump that the linker adds.
pub fn isCode(m: *const Module, link: []const u8) bool {
    if (m.arch != .avr) return false;
    const x = m.owner orelse return false;
    return x.isCode(x.ctx, std.mem.trim(u8, link, "\""));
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
    // See `callsByTable` in the module of the front end.
    return m.symNamed(try m.linkName(name), m.arch == .x86 and m.format == .elf and (m.o.pic or m.o.pie));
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

// The file.

/// What the assembler has to know before anything else.
pub fn header(m: *Module) Error!void {
    if (machine.isWasm(m.arch)) try wasm_text.header(m);
    if (m.arch.isMips()) try m.print("\t{s}\n\t.nan {s}\n", .{ if (m.o.pic or m.o.pie) ".abicalls" else ".option pic0", if (m.mips.nan2008) "2008" else "legacy" });
}

/// Whether a directive says it. WebAssembly has no name for `protected`, which hides nothing.
fn isShown(m: *const Module, v: Visibility) bool {
    return v != .default and !(v == .protected and machine.isWasm(m.arch));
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
                try m.print("\t.section .drectve,\"yn\"\n\t.ascii \" -export:{s}\"\n", .{if (g.exported.len != 0) g.exported else g.link});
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
            // Only a section with a name that decides over it can be left out or merged by a linker.
            if (own and name.len == 0 and kind != .tdata and kind != .tbss) {
                const whole = try m.fmtText("{s}${s}", .{ base, link });
                try m.print("\t.section {s},\"{s}\",one_only,{s}\n", .{ try m.quoted(whole), flags, try m.quoted(link) });
            } else try m.print("\t.section {s},\"{s}\"\n", .{ try m.quoted(base), flags });
        },
    }
}

pub fn alignTo(m: *Module, alignment: u32) Error!void {
    if (alignment > 1) try m.print("\t.p2align {d}\n", .{std.math.log2_int(u32, alignment)});
}

// Source lines.

/// The number `.loc` knows a source by.
pub fn fileNumber(m: *Module, id: u32) Error!u32 {
    const e = try m.files.getOrPut(m.gpa, id);
    const n: u32 = @intCast(e.index + 1);
    if (e.found_existing) return n;
    const path = m.paths.?.items[id];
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
