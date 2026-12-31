//! C without Clang: Aro reads the file, Lower.sig makes functions of the optimizer from it,
//! zpm's assembler makes the object. One call compiles one file, in this process: there is no
//! global state, and nothing in here ends the program.
//!
//! The command line is Clang's, as Compilation.sig writes it for C files. What this compiler
//! cannot do is refused; what changes nothing in the code (warnings of Clang, tuning) is dropped.
//!
//! Tests: `sig test` with this file as root and the modules `aro`, `sig_opt` and `sig_asm`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const aro = @import("aro");
const opt = @import("sig_opt");
const sig_asm = @import("sig_asm");
const Module = @import("Module.sig");
const machine = @import("machine.sig");
const compress_debug = @import("compress_debug.sig");

const eql = std.mem.eql;
const starts = std.mem.startsWith;
const cut = std.mem.cutPrefix;

pub const Language = enum { c, cpp, assembly, assembly_with_cpp };

pub const Message = struct {
    kind: enum { note, warning, @"error" },
    path: []const u8 = "",
    /// From 1; 0: none.
    line: u32 = 0,
    column: u32 = 0,
    text: []const u8,
};

pub const Job = struct {
    gpa: Allocator,
    /// Outlives the messages.
    arena: Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    target: *const std.Target,
    /// `<lib>/compiler/aro/include`, and `<lib>/include` for the headers of processors.
    lib_dir: []const u8,
    language: Language,
    /// The source and Clang's options, without the program's name.
    args: []const []const u8,
    /// Of this compiler, for debuggers.
    version: [4]u16 = @splat(0),
    /// Where the object will be in the end, for `-gsplit-dwarf`: it says where the other file is.
    /// null: only for the linker of this compiler.
    object: ?[]const u8 = null,
    messages: std.ArrayList(Message) = .empty,

    pub fn fail(job: *Job, comptime fmt: []const u8, args: anytype) error{ OutOfMemory, Failed } {
        try job.messages.append(job.arena, .{ .kind = .@"error", .text = try std.fmt.allocPrint(job.arena, fmt, args) });
        return error.Failed;
    }
};

pub const Error = error{ OutOfMemory, Failed };

/// Whether code for this target can be made at all.
pub fn supports(target: *const std.Target) bool {
    return missing(target) == null;
}
/// What stands in the way; null: nothing.
fn missing(target: *const std.Target) ?[]const u8 {
    const cpu = &target.cpu;
    const elf = target.ofmt == .elf;
    const other = "this object format";
    switch (cpu.arch) {
        .x86_64, .aarch64 => {
            if (!elf and target.ofmt != .coff and target.ofmt != .macho) return other;
            // A convention of its own.
            if (target.ptrBitWidth() != 64) return "pointers of 32 bits on a processor of 64";
        },
        .x86 => {
            if (!elf and target.ofmt != .coff) return other;
            if (!cpu.has(.x86, .sse2)) return "a processor without SSE2";
        },
        .riscv64, .riscv32 => {
            if (!elf) return other;
            if (!cpu.has(.riscv, .f) or !cpu.has(.riscv, .d) or cpu.has(.riscv, .e)) return "a processor without the extensions F and D";
            if (!cpu.has(.riscv, .m)) return "a processor without multiplications";
            if (target.abi.float() != .hard64) return "floats that are passed in general registers";
        },
        .loongarch64 => {
            if (!elf) return other;
            if (!cpu.has(.loongarch, .f) or !cpu.has(.loongarch, .d)) return "a processor without floats";
            if (target.abi.float() != .hard64) return "floats that are passed in general registers";
        },
        .arm, .thumb => {
            if (!elf) return other;
            if (!cpu.has(.arm, .v6)) return "a processor before ARMv6";
            if (cpu.arch == .thumb and !cpu.has(.arm, .v7)) return "Thumb without the instructions of ARMv7";
            const float = arm(cpu).fpu;
            // Of a processor with floats of 32 bits only, `double` still travels in its registers.
            if (float == .none and target.abi.float() != .soft) return "floats in registers that the processor has not";
        },
        .mips, .mipsel, .mipsr6, .mipsr6el, .mips64, .mips64el, .mips64r6, .mips64r6el => {
            if (!elf) return other;
            if (cpu.arch.isMips64()) {
                if (target.ptrBitWidth() == 32) return "the n32 ABI";
                if (!cpu.has(.mips, .mips64)) return "a processor before MIPS64";
            } else if (!cpu.has(.mips, .mips32)) return "a processor before MIPS32";
            if (target.abi.float() != .soft and (target.abi.float() == .hard32 or !cpu.has(.mips, .fpu_d))) return "a processor with only small floats";
        },
        .powerpc, .powerpc64, .powerpc64le => {
            if (!elf) return other;
            if (!cpu.has(.powerpc, .fpu)) return "a processor without floats";
            if (cpu.arch != .powerpc) {
                if (target.ptrBitWidth() != 64) return "pointers of 32 bits on a processor of 64";
                const c = target.cCallingConvention() orelse return "this system";
                if (c != .powerpc64_elf_v2) return "the ELFv1 ABI (function descriptors)";
            }
        },
        .s390x, .sparc64 => {
            if (!elf) return other;
            if (target.ptrBitWidth() != 64) return "pointers of 32 bits on a processor of 64";
        },
        .sparc => {
            if (!elf) return other;
            if (!cpu.has(.sparc, .fpu)) return "a processor without floats";
            if (!cpu.has(.sparc, .v8) or cpu.has(.sparc, .soft_mul_div)) return "a processor before V8 (-mcpu=v8, leon3, v9 or one like them)";
            if (cpu.hasAny(.sparc, &.{
                .insertnopload, .fixallfdivsqrt, .no_fmuls,   .fix_tn0009,
                .fix_tn0010,    .fix_tn0011,     .fix_tn0012, .fix_tn0013,
            })) return "a processor whose faults the compiler has to work around";
        },
        .m68k => {
            if (!elf) return other;
            if (!cpu.has(.m68k, .isa_68020)) return "a processor before the 68020";
            if (!cpu.hasAny(.m68k, &.{ .isa_68881, .isa_68882 })) return "a processor without floats";
        },
        .avr => {
            if (!elf) return other;
            if (cpu.has(.avr, .tinyencoding)) return "the reduced core with 16 registers";
            if (!cpu.has(.avr, .sram) or !cpu.has(.avr, .addsubiw)) return "the first core, without RAM";
            // All floats are calls of the library.
            return null;
        },
        .wasm32, .wasm64 => {
            if (target.ofmt != .wasm) return other;
            if (target.ptrBitWidth() != @as(u16, if (cpu.arch == .wasm64) 64 else 32)) return "pointers of 32 bits on a processor of 64";
            return null;
        },
        else => return "this processor",
    }
    if (cpu.arch != .arm and cpu.arch != .thumb and target.abi.float() == .soft) return "floats that are passed in general registers";
    return null;
}

pub fn archOf(target: *const std.Target) sig_asm.Arch {
    return switch (target.cpu.arch) {
        .x86_64 => .x86_64,
        .x86 => .x86,
        .riscv64 => .riscv64,
        .riscv32 => .riscv32,
        .loongarch64 => .loongarch64,
        .arm => .arm,
        .thumb => .thumb,
        // Those of release 6 have names of their own.
        .mips, .mipsr6 => .mips,
        .mipsel, .mipsr6el => .mipsel,
        .mips64, .mips64r6 => .mips64,
        .mips64el, .mips64r6el => .mips64el,
        .powerpc => .powerpc,
        .powerpc64 => .powerpc64,
        .powerpc64le => .powerpc64le,
        .s390x => .s390x,
        .sparc64 => .sparc64,
        .sparc => .sparc,
        .m68k => .m68k,
        .avr => .avr,
        .wasm32 => .wasm32,
        .wasm64 => .wasm64,
        else => .aarch64,
    };
}
pub fn abiOf(target: *const std.Target) opt.cabi.Abi {
    const windows = target.os.tag == .windows or target.os.tag == .uefi;
    return switch (target.cpu.arch) {
        .x86_64 => if (windows) .win64 else .sysv,
        .x86 => if (!windows) .sysv32_cdecl else if (target.abi.isGnu()) .mingw32_cdecl else .msvc32_cdecl,
        .riscv64, .loongarch64 => .lp64d,
        .riscv32 => .ilp32d,
        .mips, .mipsel, .mipsr6, .mipsr6el => .o32,
        .mips64, .mips64el, .mips64r6, .mips64r6el => .n64,
        .powerpc => .ppc32,
        .powerpc64, .powerpc64le => .elfv2,
        .s390x => .s390x,
        .sparc64 => .sparcv9,
        .sparc => .sparcv8,
        .m68k => .m68k,
        .avr => .avr,
        .wasm32 => .wasm32,
        .wasm64 => .wasm64,
        .arm, .thumb => if (target.abi.float() == .soft) .aapcs else .aapcs_vfp,
        else => if (target.os.tag.isDarwin()) .apple_arm64 else if (windows) .win_arm64 else .aapcs64,
    };
}
pub fn arm(cpu: *const std.Target.Cpu) Module.Arm {
    if (cpu.arch != .arm and cpu.arch != .thumb) return .{};
    const v7 = cpu.has(.arm, .v7);
    const v6k = v7 or cpu.has(.arm, .v6k);
    const single = cpu.hasAny(.arm, &.{ .vfp2sp, .vfp3d16sp, .vfp4d16sp, .fp_armv8d16sp });
    return .{
        .v7 = v7,
        .v6k = v6k,
        // Processors of the M profile have no such register: their system answers a call.
        .thread_register = v6k and !cpu.has(.arm, .mclass),
        .hdiv = cpu.has(.arm, if (cpu.arch == .thumb) .hwdiv else .hwdiv_arm),
        .fpu = if (!single) .none else if (cpu.has(.arm, .fp64)) .double else .single,
        .vfp3 = cpu.hasAny(.arm, &.{ .vfp3d16sp, .vfp4d16sp, .fp_armv8d16sp }),
        .fma = cpu.hasAny(.arm, &.{ .vfp4d16sp, .fp_armv8d16sp }),
        .round = cpu.has(.arm, .fp_armv8d16sp),
        .neon = cpu.has(.arm, .neon),
    };
}
pub fn riscv(cpu: *const std.Target.Cpu) Module.RiscV {
    if (cpu.arch != .riscv64 and cpu.arch != .riscv32) return .{};
    return .{
        .m = cpu.has(.riscv, .m),
        .a = cpu.has(.riscv, .a) or (cpu.has(.riscv, .zaamo) and cpu.has(.riscv, .zalrsc)),
        .f = cpu.has(.riscv, .f),
        .d = cpu.has(.riscv, .d),
        .zba = cpu.has(.riscv, .zba),
        .zbb = cpu.has(.riscv, .zbb),
        .zbs = cpu.has(.riscv, .zbs),
    };
}
pub fn mips(cpu: *const std.Target.Cpu) Module.Mips {
    if (!cpu.arch.isMips()) return .{};
    if (cpu.arch.isMipsR6() or cpu.hasAny(.mips, &.{ .mips32r6, .mips64r6 })) return .{ .release = 6, .nan2008 = true };
    return .{ .release = if (cpu.hasAny(.mips, &.{ .mips32r2, .mips64r2 })) 2 else 1, .nan2008 = cpu.has(.mips, .nan2008) };
}
pub fn ppc(cpu: *const std.Target.Cpu) Module.Ppc {
    if (!cpu.arch.isPowerpc()) return .{};
    const wide = cpu.arch != .powerpc;
    const v206 = cpu.has(.powerpc, .isa_v206_instructions);
    return .{
        .fsqrt = cpu.has(.powerpc, .fsqrt),
        .fprnd = cpu.has(.powerpc, .fprnd),
        .fpcvt = cpu.has(.powerpc, .fpcvt),
        .direct = wide and cpu.has(.powerpc, .direct_move),
        .isel = v206 or cpu.has(.powerpc, .isel),
        .popcnt = v206 or cpu.has(.powerpc, .popcntd),
        .part = cpu.hasAny(.powerpc, &.{ .isa_v207_instructions, .partword_atomics }),
        .ldbrx = wide and (v206 or cpu.has(.powerpc, .ldbrx)),
        .p9 = cpu.has(.powerpc, .isa_v30_instructions),
        .altivec = cpu.has(.powerpc, .altivec),
    };
}
pub fn z(cpu: *const std.Target.Cpu) Module.Z {
    if (cpu.arch != .s390x) return .{};
    return .{
        .distinct_ops = cpu.has(.s390x, .distops),
        .load_store_on_cond = cpu.has(.s390x, .loc),
        .miscellaneous_extensions_3 = cpu.has(.s390x, .minste3),
    };
}
pub fn sparc(cpu: *const std.Target.Cpu) Module.Sparc {
    if (!cpu.arch.isSparc()) return .{};
    const wide = cpu.arch == .sparc64;
    const v9 = wide or cpu.has(.sparc, .v9);
    return .{
        .model = if (wide) .v9 else if (v9) .v8plus else .v8,
        .leon = cpu.has(.sparc, .hasleoncasa),
        .popc = v9 and cpu.has(.sparc, .popc),
        .fmaf = v9 and cpu.has(.sparc, .fmaf),
        .vis3 = v9 and cpu.has(.sparc, .vis3),
    };
}
pub fn m68k(cpu: *const std.Target.Cpu) Module.M68k {
    return .{ .round = cpu.arch == .m68k and cpu.hasAny(.m68k, &.{ .isa_68040, .isa_68060 }) };
}
fn avr(cpu: *const std.Target.Cpu) Module.Avr {
    if (cpu.arch != .avr) return .{};
    return .{
        .mul = cpu.has(.avr, .mul),
        .movw = cpu.has(.avr, .movw),
        .far = cpu.has(.avr, .jmpcall),
        .long_pc = cpu.has(.avr, .eijmpcall),
        .io = if (cpu.has(.avr, .xmega)) 0 else 0x20,
        .low_first = cpu.has(.avr, .lowbytefirst),
        .rampz = cpu.has(.avr, .elpm),
    };
}
pub fn wasm(arena: Allocator, cpu: *const std.Target.Cpu) Allocator.Error!Module.Wasm {
    if (!cpu.arch.isWasm()) return .{};
    var names: std.ArrayList([]const u8) = .empty;
    for (cpu.arch.allFeaturesList()) |x| {
        if (!cpu.features.isEnabled(x.index)) continue;
        // Those without such a name are no features of an object.
        try names.append(arena, x.llvm_name orelse continue);
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    return .{
        .sign_ext = cpu.has(.wasm, .sign_ext),
        .sat_convert = cpu.has(.wasm, .nontrapping_fptoint),
        .bulk_memory = cpu.hasAny(.wasm, &.{ .bulk_memory, .bulk_memory_opt }),
        .len0 = cpu.has(.wasm, .nontrapping_bulk_memory_len0),
        .simd = cpu.has(.wasm, .simd128),
        .atomics = cpu.has(.wasm, .atomics),
        .reference_types = cpu.has(.wasm, .reference_types),
        .features = names.items,
    };
}
/// Which of avr-gcc's architectures; what the name does not say is told from the features.
fn avrArch(cpu: *const std.Target.Cpu) u32 {
    const F = std.Target.avr.Feature;
    if (std.mem.cutPrefix(u8, cpu.model.name, "avrxmega")) |n| if (std.fmt.parseInt(u32, n, 10)) |k| return 100 + k else |_| {};
    // Each contains what stands below it.
    for ([_]struct { F, u32 }{
        .{ .xmega, 106 }, .{ .xmega4, 104 }, .{ .xmega2, 102 }, .{ .xmega3, 103 },
        .{ .avr6, 6 },    .{ .avr51, 51 },   .{ .avr5, 5 },     .{ .avr4, 4 },
        .{ .avr35, 35 },  .{ .avr31, 31 },   .{ .avr3, 3 },     .{ .avr25, 25 },
    }) |x| if (std.Target.avr.featureSetHas(cpu.features, x[0])) return x[1];
    return 2;
}
/// Whether an access has to be at a multiple of its size, or is slow where it is not.
fn strict(cpu: *const std.Target.Cpu) bool {
    return switch (cpu.arch) {
        .riscv64, .riscv32 => !cpu.has(.riscv, .unaligned_access),
        .loongarch64 => !cpu.has(.loongarch, .unaligned_access),
        .arm, .thumb => cpu.has(.arm, .no_unaligned_access),
        .mips, .mipsel, .mips64, .mips64el => mips(cpu).release != 6,
        .mipsr6, .mipsr6el, .mips64r6, .mips64r6el => false,
        .sparc64, .sparc => true,
        else => false,
    };
}
/// `e_flags`: which convention for floats, so that linkers do not mix them.
fn headerFlags(target: *const std.Target) u32 {
    if (target.ofmt != .elf) return 0;
    return switch (target.cpu.arch) {
        .riscv64, .riscv32 => 4,
        .loongarch64 => 0x43,
        .arm, .thumb => if (target.abi.float() == .soft) 0x0500_0200 else 0x0500_0400,
        .avr => avrArch(&target.cpu),
        else => 0,
    };
}

pub const Emit = enum { object, assembly, preprocessed };

pub const Flags = struct {
    /// For Aro.
    aro: std.ArrayList([]const u8) = .empty,
    source: ?[]const u8 = null,
    output: ?[]const u8 = null,
    emit: Emit = .object,
    dep_target: ?[]const u8 = null,
    cpu: std.Target.Cpu,
    freestanding: bool = false,
    /// WebAssembly: exceptions by the engine's own instructions.
    wasm_exceptions: bool = false,
    version: bool = false,
    /// What `-gcodeview` and `-gdwarf` say.
    codeview: ?bool = null,
    /// `-gsplit-dwarf`: the entries in a file next to the object, or in sections that linkers drop.
    split: enum { no, file, single } = .no,
    /// `-gz`.
    compress: compress_debug.Kind = .none,
    o: Module.Options = .{},
};

pub fn compile(job: *Job) Error!void {
    var x: Flags = .{ .cpu = job.target.cpu };
    x.o.strict_align = strict(&x.cpu);
    // There they would take memory of the program, and nobody unwinds it.
    if (x.cpu.arch == .avr) x.o.unwind_tables = false;
    try flags(job, &x);
    if (x.cpu.arch.isWasm()) x.o.unwind_tables = false;
    if (x.version) return writeOut(job, null, "Sig C compiler (Aro " ++ aro.version_str ++ ")\n");
    if (missing(job.target)) |what| return job.fail("C for this target needs Clang: {s}", .{what});
    if (job.language == .cpp) {
        return @import("cpp.sig").compile(job, &x);
    }
    const source = x.source orelse return job.fail("no input file", .{});
    if (job.language == .assembly) {
        const text = Io.Dir.cwd().readFileAlloc(job.io, source, job.gpa, .unlimited) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return job.fail("cannot read '{s}': {t}", .{ source, e }),
        };
        defer job.gpa.free(text);
        if (x.emit != .object) return writeOut(job, x.output, text);
        return assembleTo(job, &x, text, source);
    }
    return front(job, &x);
}

// The command line.

/// Options with another argument that say nothing about the code.
pub const two_words = [_][]const u8{ "--param", "-Xpreprocessor", "-Xassembler", "-Xlinker", "-mllvm", "--serialize-diagnostics", "-arch", "-z", "-T", "-u" };
/// Things that would be missing in the program if they were dropped.
const refused = [_][]const u8{
    "-fopenmp",          "-fpatchable-function-entry=", "-fsanitize-coverage", "-finstrument-functions",
    "-fsplit-stack",     "-include-pch",                "-emit-pch",           "-emit-llvm",
    "-fcf-protection=b", "-fcf-protection=f",           "-mbranch-protection=b", "-mbranch-protection=s",
    "-msoft-float",      "-mgeneral-regs-only",         "-fshort-wchar",       "-mlong-double-",
    "-fpack-struct",     "-mcmodel=large",              "-mcmodel=medium",     "-fdirect-access-external-data",
};
/// Options of Aro, by how they start.
const for_aro = [_][]const u8{
    "-D",            "-U",        "-I",       "-std=",       "-W",            "-fvisibility=", "-fmacro-prefix-map=",
    "-fgnuc-version", "-fcommon", "-fno-common", "-fshort-enums", "-fno-short-enums", "-fsigned-char", "-fno-signed-char",
    "-funsigned-char", "-fno-unsigned-char", "-fms-extensions", "-fno-ms-extensions", "-fdeclspec", "-fno-declspec",
    "-fblocks",      "-fno-blocks", "-fdollars-in-identifiers", "-fno-dollars-in-identifiers", "-fdigraphs", "-fno-digraphs",
    "-fchar8_t",     "-fno-char8_t", "-ffp-eval-method=", "-pedantic", "-dM", "-dD", "-dN", "-undef", "-pthread",
    "-fPIC",         "-fpic",     "-fno-PIC", "-fno-pic",    "-fPIE",         "-fpie",         "-fno-PIE", "-fno-pie",
};
/// Tuning, messages, and what this compiler does or leaves out in any case.
const without_effect = [_][]const u8{
    "PIC",           "pic",             "PIE",           "pie",           "plt",          "ident",        "math-",       "rounding-math",
    "trapping-math", "signed-zeros",    "signaling-",    "honor-",        "fast-math",    "finite-math",  "unsafe-math", "associative-math",
    "reciprocal-math", "fp-",           "fp",            "cx-",           "strict-",      "delete-null-", "stack-protector", "stack-clash-protection",
    "stack-check",   "inline",          "unroll-",       "vectorize",     "slp-",         "tree-",        "jump-tables", "optimize-sibling-calls",
    "semantic-interposition", "lto",    "whole-program-vtables", "split-lto-unit", "color-", "diagnostics-", "caret-", "show-",
    "spell-checking", "message-length=", "error-limit=", "bracket-depth=", "constexpr-", "template-", "macro-backtrace-limit=", "debug-", "rtlib-", "addrsig-", "input-charset=UTF-8", "exec-charset=UTF-8",
    "file-prefix-map=", "standalone-debug", "limit-debug-info", "eliminate-", "merge-", "addrsig", "modules", "implicit-module", "module-",
    "cxx-exceptions", "rtti",           "asynchronous-", "zero-initialized-in-bss", "keep-", "lax-vector-", "strict", "sanitize-trap", "sanitize-recover",
    "sanitize-minimal-runtime", "ms-compatibility", "ms-volatile", "autolink", "threadsafe-statics", "sized-deallocation", "aligned-allocation",
    "char8_t",       "coroutines",      "gnu-keywords",  "gnu-inline-asm", "asm",         "integrated-",  "verbose-asm", "temp-file",
    "reorder-",      "align-",          "gcse",          "ipa-",          "code-hoisting", "schedule-",   "cse-",        "caller-saves",
    "peephole",      "ivopts",          "web",           "split-",        "move-",        "partial-",     "prefetch-",   "crossjumping",
    "use-line-directives", "use-init-array", "force-", "emulated-tls", "double-square-bracket-attributes", "experimental-", "clang-abi-compat=",
    "visibility-",   "xray-",           "profile-",      "coverage-",     "test-coverage", "leading-underscore", "record-", "stack-usage", "stack-size-section",
    "trigraphs",     "std",             "max-",          "single-precision-constant", "excess-precision=", "unit-at-a-time", "toplevel-reorder", "openmp",
    "cf-protection=none", "ffp-", "objc-", "pascal-strings", "constant-cfstrings", "minimize-whitespace", "keep-system-includes", "memory-profile",
};
const without_effect_machine = [_][]const u8{
    "exec-model=", "thread-model", "save-restore", "no-save-restore", "backchain", "no-backchain", "tune=", "arch=", "cpu=", "abi=", "float-abi=", "fpu=", "red-zone", "no-red-zone", "stack", "relax", "no-relax", "implicit-float", "no-implicit-float",
    "windows", "unicode", "console", "dll", "threads", "omit-leaf-frame-pointer", "no-omit-leaf-frame-pointer", "macosx-version-min=", "macos-version-min=",
    "strict-align", "no-strict-align", "unaligned-access", "no-unaligned-access", "32", "64", "thumb", "arm", "no-thumb", "cmodel=", "crc", "tls-", "fix-", "no-fix-",
    "outline", "no-outline", "implicit-it", "little-endian", "fpmath=", "ms-bitfields", "no-ms-bitfields", "sve-vector-bits=", "retpoline", "speculative-load-hardening", "seses", "lvi-",
    "abicalls", "no-abicalls", "fp32", "fp64", "fpxx", "hard-float", "nan=", "odd-spreg", "no-odd-spreg", "no-mips16", "no-micromips", "gpopt", "no-gpopt", "no-shared", "long-double-64", "secure-plt", "no-altivec", "no-vsx",
    "zarch", "no-packed-stack", "hard-dfp", "no-hard-dfp", "v8plus", "hard-quad-float", "soft-quad-float", "no-faster-structs",
    "prefer-vector-width=", "branch-protection=none", "sign-return-address=none", "execute-only", "no-execute-only", "global-merge", "no-global-merge", "harden-sls=none", "small-data-limit=", "default-build-version", "linker-version=",
};
const for_aro_exact = [_][]const u8{ "-w", "-P", "-C", "-CC", "-MD", "-M", "-MV", "-nostdinc" };
/// Behind `-g` or `-gno-`: size, speed and names of what debuggers read, and what is as it is asked for.
const without_effect_debug = [_][]const u8{
    "column-info", "strict-dwarf", "dwarf32", "pubnames", "gnu-pubnames", "record-gcc-switches", "record-command-line", "command-line", "inline-line-tables",
    "simple-template-names", "codeview-ghash", "codeview-command-line", "modules", "embed-source", "omit-unreferenced-methods", "key-instructions", "template-alias",
    "structor-decl-linkage-names", "statement-frontiers", "variable-location-views", "as-loc-support", "as-locview-support", "internal-reset-location-views", "describe-dies",
};
/// With a path in the same or in the next argument.
const with_path = [_][]const u8{ "-isystem", "-iquote", "-idirafter", "-iframework", "-isysroot", "-include", "-imacros", "-F", "-MF" };

pub fn any(arg: []const u8, list: []const []const u8) bool {
    for (list) |s| if (eql(u8, arg, s)) return true;
    return false;
}
pub fn anyStart(arg: []const u8, list: []const []const u8) bool {
    for (list) |s| if (starts(u8, arg, s)) return true;
    return false;
}

fn flags(job: *Job, x: *Flags) Error!void {
    const arena = job.arena;
    const args = job.args;
    const own_headers = try std.fs.path.join(arena, &.{ job.lib_dir, "include" });
    const aro_headers = try std.fs.path.join(arena, &.{ job.lib_dir, "compiler", "aro", "include" });
    try x.aro.append(arena, "sig");
    // Options are not known by the same names everywhere.
    try x.aro.append(arena, "-Wno-unknown-warning-option");
    var headers = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (arg.len < 2 or arg[0] != '-') {
            if (x.source != null) return job.fail("more than one input file: '{s}'", .{arg});
            x.source = arg;
            continue;
        }
        // That is this target's convention anyway.
        if (eql(u8, arg, "-msoft-float") and job.target.abi.float() == .soft) continue;
        if (anyStart(arg, &refused)) return job.fail("'{s}' is not supported without Clang", .{arg});
        if (eql(u8, arg, "-Xclang") or eql(u8, arg, "-Xclangas")) {
            i += 1;
            if (i == args.len) break;
            if (anyStart(args[i], &refused)) return job.fail("'{s}' is not supported without Clang", .{args[i]});
            // The processor comes with the target.
            continue;
        }
        // Exceptions that only newer engines have, and longjmp by exceptions.
        if (eql(u8, arg, "-mllvm") and i + 1 < args.len and x.cpu.arch.isWasm() and any(args[i + 1], &.{ "-wasm-use-legacy-eh=false", "-wasm-use-legacy-eh=0", "-wasm-enable-exnref", "-wasm-enable-sjlj", "-wasm-enable-sjlj=true", "-enable-emscripten-cxx-exceptions", "-enable-emscripten-sjlj" })) return job.fail("'-mllvm {s}' is not supported without Clang", .{args[i + 1]});
        if (eql(u8, arg, "-target") or eql(u8, arg, "-x") or any(arg, &two_words)) {
            i += 1;
            continue;
        }
        if (eql(u8, arg, "--version")) {
            x.version = true;
        } else if (eql(u8, arg, "-c")) {
            x.emit = .object;
        } else if (eql(u8, arg, "-S")) {
            x.emit = .assembly;
        } else if (eql(u8, arg, "-E")) {
            x.emit = .preprocessed;
        } else if (eql(u8, arg, "-MMD")) {
            try x.aro.append(arena, "-MD");
        } else if (eql(u8, arg, "-MM")) {
            try x.aro.append(arena, "-M");
            x.emit = .preprocessed;
        } else if (eql(u8, arg, "-MT") or eql(u8, arg, "-MQ")) {
            i += 1;
            if (i < args.len) x.dep_target = args[i];
        } else if (starts(u8, arg, "-o")) {
            if (arg.len > 2) {
                x.output = arg[2..];
            } else {
                i += 1;
                if (i == args.len) return job.fail("expected a path behind -o", .{});
                x.output = args[i];
            }
        } else if (any(arg, &with_path)) {
            i += 1;
            if (i == args.len) return job.fail("expected a path behind {s}", .{arg});
            if (eql(u8, arg, "-isystem") and eql(u8, args[i], own_headers)) {
                // Aro has some of these headers itself; the others follow behind those of the C library.
                headers = true;
                try x.aro.appendSlice(arena, &.{ "-isystem", aro_headers });
            } else try x.aro.appendSlice(arena, &.{ arg, args[i] });
        } else if (anyStart(arg, &with_path)) {
            try x.aro.append(arena, arg);
        } else if (starts(u8, arg, "-O")) {
            const level = arg[2..];
            x.o.optimize = !eql(u8, level, "0");
            x.o.small = eql(u8, level, "s") or eql(u8, level, "z");
            try x.aro.append(arena, if (level.len == 0) "-O1" else if (level[0] >= '4' and level[0] <= '9') "-O3" else arg);
        } else if (eql(u8, arg, "-ffreestanding")) {
            x.freestanding = true;
            x.o.builtins = false;
        } else if (eql(u8, arg, "-fhosted")) {
            x.freestanding = false;
        } else if (eql(u8, arg, "-Wall") or eql(u8, arg, "-Wextra")) {
            // Clang's sets of warnings; Aro shows its own.
        } else if (starts(u8, arg, "-g")) {
            try debugFlag(job, x, arg);
        } else if (any(arg, &for_aro_exact) or anyStart(arg, &for_aro)) {
            // -Wa, -Wp and -Wl are for other programs.
            if (starts(u8, arg, "-Wa,") or starts(u8, arg, "-Wp,") or starts(u8, arg, "-Wl,")) continue;
            // A name behind it may be an argument of its own.
            const alone = eql(u8, arg, "-D") or eql(u8, arg, "-U") or eql(u8, arg, "-I");
            try x.aro.append(arena, arg);
            if (alone) {
                i += 1;
                if (i == args.len) return job.fail("expected a name behind {s}", .{arg});
                try x.aro.append(arena, args[i]);
            }
            if (eql(u8, arg, "-M")) x.emit = .preprocessed;
        } else if (starts(u8, arg, "-f")) {
            try codeFlag(job, x, arg);
        } else if (starts(u8, arg, "-m")) {
            try machineFlag(job, x, arg);
        }
        // The rest is about messages, or about linking.
    }
    try debugKind(job, x);
    if (!headers and job.language == .c and !any("-nostdinc", args)) try x.aro.appendSlice(arena, &.{ "-isystem", aro_headers });
    if (headers or !any("-nostdinc", args)) try x.aro.appendSlice(arena, &.{ "-idirafter", own_headers });
    if (!any("-nostdinc", args)) try x.aro.append(arena, "-nostdinc");
    // Without it Aro refuses -C.
    if (x.emit == .preprocessed) try x.aro.append(arena, "-E");
    if (job.language == .assembly_with_cpp) try x.aro.append(arena, "-D__ASSEMBLER__=1");
    const triple = job.target.zigTriple(arena) catch return error.OutOfMemory;
    try x.aro.appendSlice(arena, &.{ "-target", triple });
    // AVR has no usual processor, and Aro takes no target without one.
    if (job.target.cpu.arch == .avr) try x.aro.append(arena, try std.fmt.allocPrint(arena, "-mcpu={s}", .{job.target.cpu.model.name}));
    if (x.source) |s| try x.aro.append(arena, s);
    if (x.output) |s| try x.aro.appendSlice(arena, &.{ "-o", s });
}

fn codeFlag(job: *Job, x: *Flags, arg: []const u8) Error!void {
    const name = arg[2..];
    const off = starts(u8, name, "no-");
    const base = if (off) name[3..] else name;
    const on = !off;
    const o = &x.o;
    if (eql(u8, base, "function-sections")) {
        o.function_sections = on;
    } else if (eql(u8, base, "data-sections")) {
        o.data_sections = on;
    } else if (eql(u8, base, "omit-frame-pointer")) {
        o.omit_frame_pointer = on;
    } else if (eql(u8, base, "unwind-tables") or eql(u8, base, "asynchronous-unwind-tables") or eql(u8, base, "exceptions")) {
        // One of them is enough, and `-fno-asynchronous-unwind-tables -funwind-tables` keeps them.
        if (on or !eql(u8, base, "exceptions")) o.unwind_tables = on;
        if (on or eql(u8, base, "unwind-tables")) o.unwind_asked = on;
    } else if (eql(u8, base, "wasm-exceptions") and x.cpu.arch.isWasm()) {
        x.wasm_exceptions = on;
        if (!on) return;
        const known = x.cpu.arch.allFeaturesList();
        x.cpu.features.addFeature(@backingInt(std.Target.wasm.Feature.exception_handling));
        x.cpu.features.populateDependencies(known);
        try x.aro.append(job.arena, "-D__WASM_EXCEPTIONS__=1");
    } else if (eql(u8, base, "wrapv") or eql(u8, base, "strict-overflow")) {
        o.wrapv = on == eql(u8, base, "wrapv");
    } else if (eql(u8, base, "builtin")) {
        o.builtins = on and !x.freestanding;
    } else if (off and starts(u8, base, "builtin-")) {
        o.builtins = false;
    } else if (eql(u8, base, "gnu89-inline")) {
        o.gnu_inline = on;
    } else if (cut(u8, base, "tls-model=")) |model| {
        o.tls_model = std.meta.stringToEnum(aro.Attribute.Args.TlsModel, model) orelse return job.fail("unknown model in '{s}'", .{arg});
    } else if (cut(u8, base, "sanitize=")) |list| {
        var it = std.mem.splitScalar(u8, list, ',');
        while (it.next()) |s| {
            if (eql(u8, s, "undefined")) {
                o.trap_undefined = on;
            } else if (off and any(s, &.{ "all", "shift", "signed-integer-overflow", "integer-divide-by-zero", "unreachable", "vla-bound" })) {
                // There is one switch for all of them.
                o.trap_undefined = false;
            } else if (on and any(s, &.{ "address", "thread", "memory", "fuzzer", "fuzzer-no-link", "leak", "cfi", "kcfi", "shadow-call-stack", "safe-stack" })) {
                return job.fail("'-fsanitize={s}' is not supported without Clang", .{s});
            }
        }
    } else if (!anyStart(base, &without_effect)) try dropped(job, arg);
}
/// The last one that says something counts. Of DWARF there are versions 4, which stays the usual one,
/// and 5.
fn debugFlag(job: *Job, x: *Flags, arg: []const u8) Error!void {
    const o = &x.o;
    const how = arg[2..];
    if (eql(u8, how, "0") or eql(u8, how, "gdb0")) {
        o.debug_lines = false;
        o.debug_types = false;
        return;
    }
    if (eql(u8, how, "no-codeview")) {
        x.codeview = false;
        return;
    }
    if (cut(u8, how, "split-dwarf")) |s| {
        x.split = if (any(s, &.{ "", "=split" })) .file else if (eql(u8, s, "=single")) .single else return job.fail("expected 'split' or 'single' in '{s}'", .{arg});
        return;
    }
    if (eql(u8, how, "no-split-dwarf")) {
        x.split = .no;
        return;
    }
    if (eql(u8, how, "z") or starts(u8, how, "z=")) {
        // The old name of the first one was for sections with other names, which nobody writes now.
        x.compress = if (any(how, &.{ "z", "z=zlib", "z=zlib-gabi", "z=zlib-gnu" })) .zlib else if (eql(u8, how, "z=zstd")) .zstd else if (eql(u8, how, "z=none")) .none else return job.fail("expected 'none', 'zlib' or 'zstd' in '{s}'", .{arg});
        return;
    }
    if (eql(u8, how, "dwarf64")) return job.fail("'{s}' is not supported without Clang: places in DWARF have 32 bits", .{arg});
    // What reads the older ones reads that too.
    const old = any(how, &.{ "dwarf-2", "dwarf-3" });
    if (old) try job.messages.append(job.arena, .{ .kind = .warning, .text = try std.fmt.allocPrint(job.arena, "'{s}': this compiler writes DWARF 4 instead", .{arg}) });
    if (eql(u8, how, "embed-source")) return job.fail("'{s}' is not supported without Clang", .{arg});
    if (any(how, &.{ "1", "gdb1", "mlt", "line-tables-only", "line-directives-only" })) {
        o.debug_lines = true;
        o.debug_types = false;
        return;
    }
    const all = any(how, &.{ "", "2", "3", "gdb", "gdb2", "gdb3", "lldb", "dbx", "sce", "full", "used" });
    if (eql(u8, how, "codeview")) {
        x.codeview = true;
    } else if (old or any(how, &.{ "dwarf", "dwarf-4", "dwarf-5" })) {
        x.codeview = false;
        o.dwarf = if (eql(u8, how, "dwarf-5")) 5 else 4;
    } else if (!all) {
        if (!any(if (starts(u8, how, "no-")) how[3..] else how, &without_effect_debug)) try dropped(job, arg);
        return;
    }
    // One that only names the format does not add types to `-g1`.
    if (all or !o.debug_lines) o.debug_types = true;
    o.debug_lines = true;
}
/// CodeView is for Windows, and the usual thing with Microsoft's library. The rest is about sections of
/// ELF.
fn debugKind(job: *Job, x: *Flags) Error!void {
    if (x.compress != .none and job.target.ofmt != .elf) {
        x.compress = .none;
        try job.messages.append(job.arena, .{ .kind = .warning, .text = "'-gz' has no effect: this object format has no compressed sections" });
    }
    if (x.compress == .zstd and !compress_debug.has_zstd) return job.fail("'-gz=zstd': this compiler was built with a library that cannot compress so", .{});
    if (!x.o.debug_lines) return;
    // Those that cpuOf in debug.sig knows.
    const windows = job.target.ofmt == .coff and switch (job.target.cpu.arch) {
        .x86, .x86_64, .arm, .thumb, .aarch64 => true,
        else => false,
    };
    x.o.codeview = x.codeview orelse (windows and job.target.abi == .msvc);
    if (x.o.codeview and !windows) return job.fail("'-gcodeview' is only for Windows", .{});
    if (x.split == .no or !x.o.debug_types or x.emit == .preprocessed) return;
    const why: []const u8 = if (job.target.ofmt != .elf)
        "it is only for ELF"
    else switch (job.target.cpu.arch) {
        // Every distance in the code is the linker's to say.
        .riscv64, .riscv32, .loongarch64, .avr => "the linker may still move code of this processor",
        else => if (job.object == null) "this object goes straight to the linker" else {
            const object = job.object.?;
            const path = if (x.split == .single) object else try std.fmt.allocPrint(job.arena, "{s}.dwo", .{object[0 .. object.len - std.fs.path.extension(object).len]});
            x.o.split = path;
            return;
        },
    };
    try job.messages.append(job.arena, .{ .kind = .warning, .text = try std.fmt.allocPrint(job.arena, "'-gsplit-dwarf': what debuggers read stays in the object, {s}", .{why}) });
}
fn dropped(job: *Job, arg: []const u8) Error!void {
    try job.messages.append(job.arena, .{ .kind = .warning, .text = try std.fmt.allocPrint(job.arena, "'{s}' is not known here and has no effect", .{arg}) });
}

/// `-mavx2` and the like for one file; the others are part of the target already.
fn machineFlag(job: *Job, x: *Flags, arg: []const u8) Error!void {
    if (eql(u8, arg, "-mstrict-align") or eql(u8, arg, "-mno-unaligned-access")) x.o.strict_align = true;
    if (eql(u8, arg, "-mno-strict-align") or eql(u8, arg, "-munaligned-access")) x.o.strict_align = false;
    const off = starts(u8, arg, "-mno-");
    const name = if (off) arg[5..] else arg[2..];
    for (job.target.cpu.arch.allFeaturesList(), 0..) |feature, i| {
        if (!eql(u8, feature.llvm_name orelse continue, name)) continue;
        if (off) x.cpu.features.removeFeature(@intCast(i)) else x.cpu.features.addFeature(@intCast(i));
        break;
    } else if (!anyStart(arg[2..], &without_effect_machine)) try dropped(job, arg);
    if (!off) x.cpu.features.populateDependencies(job.target.cpu.arch.allFeaturesList());
}

// Aro.

fn front(job: *Job, x: *Flags) Error!void {
    const gpa = job.gpa;
    var diagnostics: aro.Diagnostics = .{ .output = .{ .to_list = .{ .arena = .init(gpa) } } };
    defer diagnostics.deinit();
    var comp = aro.Compilation.init(.{
        .gpa = gpa,
        .arena = job.arena,
        .io = job.io,
        .diagnostics = &diagnostics,
        .environ_map = job.environ_map,
    }) catch return error.OutOfMemory;
    defer comp.deinit();
    var driver: aro.Driver = .{ .comp = &comp, .diagnostics = &diagnostics, .aro_name = "sig" };
    defer driver.deinit();
    var tc: aro.Toolchain = .{ .driver = &driver };
    defer tc.deinit();
    const failed = if (read(job, x, &driver, &tc)) |_| false else |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Failed, error.FatalError => true,
        else => |k| {
            try collect(job, &diagnostics);
            return job.fail("reading the source failed: {t}", .{k});
        },
    };
    // Those of the code generator are there already; the order does not matter: they are never mixed.
    try collect(job, &diagnostics);
    if (failed or diagnostics.errors != 0) {
        for (job.messages.items) |m| if (m.kind == .@"error") return error.Failed;
        return job.fail("compilation failed", .{});
    }
}

fn collect(job: *Job, d: *const aro.Diagnostics) Error!void {
    for (d.output.to_list.messages.items) |m| {
        var to: Message = .{
            .kind = switch (m.effective_kind) {
                .off => continue,
                .note => .note,
                .warning => .warning,
                .@"error", .@"fatal error" => .@"error",
            },
            .text = try job.arena.dupe(u8, m.text),
        };
        if (m.location) |at| {
            to.path = try job.arena.dupe(u8, at.path);
            to.line = at.line_no;
            to.column = at.col;
        }
        try job.messages.append(job.arena, to);
    }
}

fn read(job: *Job, x: *Flags, d: *aro.Driver, tc: *aro.Toolchain) !void {
    const gpa = job.gpa;
    const comp = d.comp;
    comp.langopts.asm_source = job.language == .assembly_with_cpp;
    const macros = macros: {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        if (x.freestanding) {
            // Aro would forget the operating system, which decides about the sizes of types.
            try buf.appendSlice(gpa, "#undef __STDC_HOSTED__\n#define __STDC_HOSTED__ 0\n");
        }
        var none: [64]u8 = undefined;
        var nowhere: Io.Writer.Discarding = .init(&none);
        if (try d.parseArgs(&nowhere.writer, &buf, x.aro.items)) return error.Failed;
        const text = try buf.toOwnedSliceSentinel(gpa, 0);
        errdefer gpa.free(text);
        break :macros try comp.addSourceFromOwnedBuffer("<command line>", text, .user);
    };
    if (d.inputs.items.len != 1) return job.fail("expected one input file", .{});
    const source = d.inputs.items[0];
    // Exactly the target of this compilation, whatever its name says.
    comp.target.cpu = x.cpu;
    // Aro has no names of their own for processors of release 6.
    comp.target.cpu.arch = switch (x.cpu.arch) {
        .mipsr6 => .mips,
        .mipsr6el => .mipsel,
        .mips64r6 => .mips64,
        .mips64r6el => .mips64el,
        else => |a| a,
    };
    comp.target.os = job.target.os;
    comp.target.abi = job.target.abi;
    comp.target.ofmt = job.target.ofmt;

    try tc.discover();
    try tc.defineSystemIncludes();
    try comp.initSearchPath(d.includes.items, false);
    const builtin = try comp.generateBuiltinMacros(d.system_defines);

    var pp = try aro.Preprocessor.init(comp, .{ .base_file = source.id, .path_replacements = d.macro_prefix_map.items });
    defer pp.deinit();
    var name_buf: [std.fs.max_name_bytes]u8 = undefined;
    var dep = try d.initDepFile(source, &name_buf);
    defer if (dep) |*f| f.deinit(gpa);
    if (dep) |*f| {
        pp.dep_file = f;
        if (x.dep_target) |t| f.target = t;
    }
    if (comp.langopts.ms_extensions) comp.ms_cwd_source_id = source.id;
    const is_c = job.language == .c;
    const dump = d.debug_dump_letters.getPreprocessorDumpMode();
    if (!is_c or x.emit == .preprocessed) {
        pp.preserve_whitespace = true;
        if (is_c and d.line_commands) pp.linemarkers = .numeric_directives;
        switch (dump) {
            .macros_and_result, .macro_names_and_result => pp.store_macro_tokens = true,
            .result_only, .macros_only => {},
        }
    }
    try pp.preprocessSources(.{
        .main = source,
        .builtin = builtin,
        .command_line = macros,
        .imacros = d.imacros.items,
        .implicit_includes = d.implicit_includes.items,
    });
    if (dep) |*f| {
        var text: Io.Writer.Allocating = .init(gpa);
        defer text.deinit();
        try f.write(&text.writer);
        var path_buf: [std.fs.max_name_bytes]u8 = undefined;
        try writeOut(job, try d.getDepFileName(source, &path_buf), text.written());
        // -M: only the list.
        if (d.dependencies.m and !d.dependencies.md) return;
    }
    if (d.diagnostics.errors != 0) return error.Failed;
    if (!is_c or x.emit == .preprocessed) {
        var text: Io.Writer.Allocating = .init(gpa);
        defer text.deinit();
        try pp.prettyPrintTokens(&text.writer, dump);
        if (x.emit != .object) return writeOut(job, x.output, text.written());
        return assembleTo(job, x, text.written(), null);
    }
    var tree = try pp.parse();
    defer tree.deinit();
    if (d.diagnostics.errors != 0) return error.Failed;
    try generate(job, x, comp, &tree, source.path);
}

fn generate(job: *Job, x: *Flags, comp: *aro.Compilation, tree: *const aro.Tree, path: []const u8) Error!void {
    const t = job.target;
    const o = &x.o;
    o.pic = comp.code_gen_options.pic_level != .none;
    o.pie = comp.code_gen_options.is_pie;
    // One program at one address.
    if (t.cpu.arch == .avr or t.cpu.arch.isWasm()) {
        o.pic = false;
        o.pie = false;
    }
    o.hosted = !x.freestanding;
    o.common = comp.code_gen_options.common;
    o.visibility = comp.langopts.default_symbol_visibility;
    switch (comp.langopts.standard) {
        .c89, .gnu89, .iso9899 => o.gnu_inline = true,
        else => {},
    }
    while (true) {
        var arena: std.heap.ArenaAllocator = .init(job.gpa);
        defer arena.deinit();
        var m: Module = .{
            .gpa = job.gpa,
            .arena = arena.allocator(),
            .tree = tree,
            .comp = comp,
            .arch = archOf(t),
            .format = switch (t.ofmt) {
                .coff => .coff,
                .macho => .macho,
                else => .elf,
            },
            .abi = abiOf(t),
            .arm = arm(&x.cpu),
            .riscv = riscv(&x.cpu),
            .mips = mips(&x.cpu),
            .ppc = ppc(&x.cpu),
            .z = z(&x.cpu),
            .sparc = sparc(&x.cpu),
            .m68k = m68k(&x.cpu),
            .avr = avr(&x.cpu),
            .wasm = try wasm(arena.allocator(), &x.cpu),
            .in_order = t.cpu.arch == .loongarch64 and x.cpu.has(.loongarch, .ld_seq_sa),
            .features = features(&x.cpu),
            .lse = x.cpu.arch == .aarch64 and x.cpu.has(.aarch64, .lse),
            .o = o.*,
            .main_path = path,
            .directory = try directory(job, arena.allocator(), o),
            .version = job.version,
            .io = job.io,
            .out = .init(job.gpa),
        };
        defer m.deinit();
        m.run() catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Reported => {
                const p = m.problem.?;
                const at = tree.tokens.items(.loc)[p.tok].expand(comp);
                try job.messages.append(job.arena, .{
                    .kind = .@"error",
                    .path = try job.arena.dupe(u8, at.path),
                    .line = at.line_no,
                    .column = at.col,
                    .text = try job.arena.dupe(u8, p.text),
                });
                return error.Failed;
            },
            error.NoSpace, error.Unsupported => return job.fail("the code generator cannot compile '{s}' yet", .{path}),
        };
        const text = m.out.written();
        if (x.emit == .assembly) return writeOut(job, x.output, text);
        return assembleTo(job, x, text, null) catch |e| {
            // Better no lines than no program.
            if (e == error.Failed and o.debug_lines) {
                o.debug_lines = false;
                o.debug_types = false;
                o.split = null;
                const why = job.messages.pop().?;
                try job.messages.append(job.arena, .{
                    .kind = .warning,
                    .path = try job.arena.dupe(u8, path),
                    .text = try std.fmt.allocPrint(job.arena, "nothing for debuggers in this object: {s}", .{why.text}),
                });
                continue;
            }
            return e;
        };
    }
}

/// Where paths that debuggers find in the object begin.
pub fn directory(job: *Job, arena: Allocator, o: *const Module.Options) error{OutOfMemory}![]const u8 {
    if (!o.debug_lines) return "";
    return std.process.currentPathAlloc(job.io, arena) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => "",
    };
}

pub fn features(cpu: *const std.Target.Cpu) opt.select.Features {
    if (cpu.arch != .x86_64 and cpu.arch != .x86) return .{};
    return .{
        .avx = cpu.has(.x86, .avx),
        .avx2 = cpu.has(.x86, .avx2),
        .fma = cpu.has(.x86, .fma),
        .sse41 = cpu.has(.x86, .sse4_1),
        .bmi2 = cpu.has(.x86, .bmi2),
        .popcnt = cpu.has(.x86, .popcnt),
        .lzcnt = cpu.has(.x86, .lzcnt),
        .bmi = cpu.has(.x86, .bmi),
    };
}

// The object.

/// `path`: of the text, or null if its lines are not those of a file.
pub fn assembleTo(job: *Job, x: *const Flags, text: []const u8, path: ?[]const u8) Error!void {
    const gpa = job.gpa;
    const target: sig_asm.Target = .{
        .arch = archOf(job.target),
        .format = switch (job.target.ofmt) {
            .coff => .coff,
            .macho => .macho,
            else => .elf,
        },
        .release6 = mips(&x.cpu).release == 6,
        .v8plus = x.cpu.arch == .sparc and x.cpu.has(.sparc, .v9),
    };
    var diag: sig_asm.Diag = .{};
    var size: usize = @max(sig_asm.memoryFor(text.len), 1 << 16);
    while (true) : (size *= 2) {
        if (size > 1 << 34) return job.fail("the assembly text is too large", .{});
        const mem = try gpa.alignedAlloc(u8, .@"16", size);
        defer gpa.free(mem);
        diag = .{};
        var out = sig_asm.assemble(text, .{ .target = target }, mem, &diag) catch |e| switch (e) {
            error.NoSpace => continue,
            error.Invalid, error.Unsupported => {
                const line = lineOf(text, diag.line);
                try job.messages.append(job.arena, .{
                    .kind = .@"error",
                    .path = if (path) |p| try job.arena.dupe(u8, p) else "",
                    .line = if (path != null) diag.line else 0,
                    .text = try std.fmt.allocPrint(job.arena, "assembler: {s}: {s}", .{ diag.message(), std.mem.trim(u8, line, " \t\r") }),
                });
                return error.Failed;
            },
        };
        // AVR's is a number, and the assembler's own one is a guess.
        if (job.target.cpu.arch == .avr) out.flags = 0;
        out.flags |= headerFlags(job.target);
        const other = if (x.split == .file) x.o.split else null;
        if (other) |dwo| {
            // Copies of the lists, no more.
            const more = try gpa.alignedAlloc(u8, .@"16", 4096 + 2 * (out.sections.len * (@sizeOf(sig_asm.Section) + 4) + out.symbols.len * @sizeOf(sig_asm.Symbol) + out.relocs.len * @sizeOf(sig_asm.Reloc)));
            defer gpa.free(more);
            var arena: sig_asm.Arena = .{ .buf = more };
            const parts = .{
                sig_asm.split.take(&out, .object, &arena) catch |e| return notSplit(job, e),
                sig_asm.split.take(&out, .dwo, &arena) catch |e| return notSplit(job, e),
            };
            try objectTo(job, x, &parts[1], target, text.len, dwo);
            return objectTo(job, x, &parts[0], target, text.len, x.output);
        }
        return objectTo(job, x, &out, target, text.len, x.output);
    }
}
fn notSplit(job: *Job, e: sig_asm.Error) Error {
    return job.fail("'-gsplit-dwarf': the sections for the other file cannot be taken out of this object ({t})", .{e});
}
fn objectTo(job: *Job, x: *const Flags, out: *const sig_asm.Output, target: sig_asm.Target, guess: usize, path: ?[]const u8) Error!void {
    const gpa = job.gpa;
    var room: usize = guess + (1 << 16);
    while (true) : (room *= 2) {
        if (room > 1 << 34) return job.fail("the object file is too large", .{});
        const buffer = try gpa.alloc(u8, room);
        defer gpa.free(buffer);
        const bytes = sig_asm.object.write(out, target, buffer) catch |e| switch (e) {
            error.NoSpace => continue,
            error.Invalid, error.Unsupported => return job.fail("this object format cannot hold a relocation or section of the program", .{}),
        };
        if (x.compress == .none) return writeOut(job, path, bytes);
        const smaller = compress_debug.elf(gpa, bytes, x.compress) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => return job.fail("the sections for debuggers cannot be compressed", .{}),
        };
        defer gpa.free(smaller);
        return writeOut(job, path, smaller);
    }
}

fn lineOf(text: []const u8, number: u32) []const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    var n: u32 = 1;
    while (it.next()) |line| : (n += 1) if (n == number) return line[0..@min(line.len, 200)];
    return "";
}

pub fn writeOut(job: *Job, path: ?[]const u8, bytes: []const u8) Error!void {
    const p = path orelse "-";
    if (eql(u8, p, "-")) {
        Io.File.stdout().writeStreamingAll(job.io, bytes) catch |e| return job.fail("cannot write: {t}", .{e});
        return;
    }
    Io.Dir.cwd().writeFile(job.io, .{ .sub_path = p, .data = bytes }) catch |e| return job.fail("cannot write '{s}': {t}", .{ p, e });
}

// Tests.

const testing = std.testing;

const Case = struct {
    arena: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,
    target: std.Target,

    fn init(comptime triple: []const u8) !Case {
        var c: Case = .{ .arena = .init(testing.allocator), .env = .init(testing.allocator), .target = undefined };
        errdefer c.deinit();
        var diags: std.sig.system.ResolveTargetDiagnostics = .none;
        const query: std.Target.Query = try .parse(.{
            .arch_os_abi = triple,
            // There is no usual one.
            .cpu_features = if (comptime std.mem.startsWith(u8, triple, "avr-")) "atmega328p" else null,
        });
        c.target = try std.sig.system.resolveTargetQuery(testing.io, c.arena.allocator(), query, &diags);
        return c;
    }
    fn deinit(c: *Case) void {
        c.env.deinit();
        c.arena.deinit();
    }
    fn job(c: *Case, language: Language, args: []const []const u8) Job {
        return .{
            .gpa = testing.allocator,
            .arena = c.arena.allocator(),
            .io = testing.io,
            .environ_map = &c.env,
            .target = &c.target,
            .lib_dir = "lib",
            .language = language,
            .args = args,
        };
    }
};

/// The object or text made from `source`.
fn testCompile(c: *Case, source: []const u8, language: Language, extra: []const []const u8) ![]const u8 {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const arena = c.arena.allocator();
    const name = if (language == .c) "a.c" else "a.S";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = source });
    const in = try std.fmt.allocPrint(arena, ".sig-cache/tmp/{s}/{s}", .{ &tmp.sub_path, name });
    const out = try std.fmt.allocPrint(arena, ".sig-cache/tmp/{s}/out", .{&tmp.sub_path});
    var j = c.job(language, try std.mem.concat(arena, []const u8, &.{ &.{in}, extra, &.{ "-o", out } }));
    compile(&j) catch |e| {
        for (j.messages.items) |m| std.debug.print("{s}:{d}:{d}: {t}: {s}\n", .{ m.path, m.line, m.column, m.kind, m.text });
        return e;
    };
    return tmp.dir.readFileAlloc(testing.io, "out", arena, .unlimited);
}

test "flags: for Aro, for this compiler, and dropped" {
    var c: Case = try .init("x86_64-linux-musl");
    defer c.deinit();
    var j = c.job(.c, &.{
        "a.c",         "-target",                  "x86_64-unknown-linux-musl", "-Xclang",            "-target-cpu", "-Xclang",                "x86-64",
        "-DA=1",       "-I",                       "inc",                       "-Wa,--noexecstack", "-O2",         "-fsanitize=undefined",   "-fno-sanitize=undefined",
        "-MMD",        "-MF",                      "a.d",                       "-fwrapv",           "-mavx2",      "-frounding-math",        "-ffunction-sections",
        "-o",          "a.o",                      "-ftls-model=initial-exec",
    });
    var x: Flags = .{ .cpu = c.target.cpu };
    try flags(&j, &x);
    try testing.expectEqualStrings("a.c", x.source.?);
    try testing.expectEqualStrings("a.o", x.output.?);
    try testing.expect(x.o.optimize and x.o.wrapv and x.o.function_sections and !x.o.trap_undefined and !x.o.small);
    try testing.expect(x.o.tls_model.? == .@"initial-exec");
    try testing.expect(x.cpu.has(.x86, .avx2) and x.cpu.has(.x86, .avx));
    try testing.expect(any("-DA=1", x.aro.items) and any("inc", x.aro.items) and any("-MD", x.aro.items));
    try testing.expect(!any("-Wa,--noexecstack", x.aro.items) and !any("x86_64-unknown-linux-musl", x.aro.items));
}

test "flags: what would be missing is refused" {
    var c: Case = try .init("aarch64-linux-gnu");
    defer c.deinit();
    for ([_][]const u8{ "-fopenmp", "-fsanitize=address", "-emit-llvm" }) |flag| {
        var j = c.job(.c, &.{ "a.c", flag });
        try testing.expectError(error.Failed, compile(&j));
        try testing.expectEqual(1, j.messages.items.len);
    }
}

const test_source =
    \\struct pair { int a, b; };
    \\static const char *const names[] = { "one", "two" };
    \\extern int other(int, ...);
    \\int counter;
    \\int sum(struct pair *p, int n) {
    \\    int s = 0;
    \\    for (int i = 0; i < n; i++) s += p[i].a * p[i].b;
    \\    counter += s;
    \\    return other(n, names[n & 1], s, 1.5);
    \\}
    \\
;

test "C to an object, for every format" {
    inline for (.{
        .{ "x86_64-linux-gnu", "\x7fELF" },
        .{ "aarch64-linux-musl", "\x7fELF" },
        .{ "x86_64-windows-gnu", "\x64\x86" },
        .{ "aarch64-windows-gnu", "\x64\xaa" },
        .{ "x86_64-macos-none", "\xcf\xfa\xed\xfe" },
        .{ "aarch64-macos-none", "\xcf\xfa\xed\xfe" },
        .{ "x86-linux-musl", "\x7fELF" },
        .{ "x86-windows-gnu", "\x4c\x01" },
        .{ "x86-windows-msvc", "\x4c\x01" },
        .{ "riscv64-linux-musl", "\x7fELF" },
        .{ "riscv32-linux-musl", "\x7fELF" },
        .{ "loongarch64-linux-musl", "\x7fELF" },
        .{ "arm-linux-musleabihf", "\x7fELF" },
        .{ "arm-linux-musleabi", "\x7fELF" },
        .{ "thumb-linux-musleabihf", "\x7fELF" },
        .{ "mips-linux-musl", "\x7fELF\x01\x02" },
        .{ "mipsel-linux-musl", "\x7fELF\x01\x01" },
        .{ "mips64-linux-musl", "\x7fELF\x02\x02" },
        .{ "mips64el-linux-musl", "\x7fELF\x02\x01" },
        .{ "powerpc-linux-musl", "\x7fELF\x01\x02" },
        .{ "powerpc64-linux-musl", "\x7fELF\x02\x02" },
        .{ "powerpc64le-linux-musl", "\x7fELF\x02\x01" },
        .{ "s390x-linux-musl", "\x7fELF\x02\x02" },
        .{ "sparc64-linux-gnu", "\x7fELF\x02\x02" },
        .{ "sparc-linux-gnu", "\x7fELF\x01\x02" },
        .{ "sparc-freestanding-none", "\x7fELF\x01\x02" },
        .{ "m68k-linux-musl", "\x7fELF\x01\x02" },
        .{ "avr-freestanding-none", "\x7fELF\x01\x01" },
        .{ "wasm32-wasi-musl", "\x00asm\x01\x00\x00\x00" },
        .{ "wasm32-freestanding-none", "\x00asm\x01\x00\x00\x00" },
        .{ "wasm64-freestanding-none", "\x00asm\x01\x00\x00\x00" },
    }) |t| {
        inline for (.{ "-O0", "-O2" }) |level| {
            var c: Case = try .init(t[0]);
            defer c.deinit();
            try testing.expect(starts(u8, try testCompile(&c, test_source, .c, &.{ level, "-c" }), t[1]));
        }
    }
}

/// What the text of every processor has to have: wide integers, structs by value, variable
/// arguments, frames of unknown size, floats, atomics, static data, jump tables, bit-fields.
const wide_source =
    \\typedef __builtin_va_list va_list;
    \\struct small { short a; char b; };
    \\struct floats { float x, y; };
    \\struct big { long long v[5]; };
    \\struct bits { unsigned a : 3, b : 13; signed c : 20; };
    \\struct __attribute__((packed)) odd { char c; double d; int i; };
    \\extern void take(char *, int);
    \\extern struct big more(struct big, struct small, struct floats, long long);
    \\static int hidden = 3;
    \\int *where = &hidden;
    \\long long arith(long long a, unsigned long long b, int n) {
    \\    return ((a * n) >> 3) + (long long)(b << n) - (a < (long long)b);
    \\}
    \\struct small swap(struct small s) { struct small t = { s.b, (char)s.a }; return t; }
    \\struct floats both(struct floats f, double d) { f.x += f.y; f.y = (float)(d * f.x); return f; }
    \\long long all(int n, ...) {
    \\    va_list ap;
    \\    long long s = 0;
    \\    __builtin_va_start(ap, n);
    \\    for (int i = 0; i < n; i++) s += __builtin_va_arg(ap, int) + (long long)__builtin_va_arg(ap, double) + __builtin_va_arg(ap, long long);
    \\    __builtin_va_end(ap);
    \\    return s;
    \\}
    \\int sized(int n) {
    \\    int a[n];
    \\    char *p = __builtin_alloca(n * 2);
    \\    take(p, n);
    \\    take((char *)a, n);
    \\    return a[n - 1] + p[0];
    \\}
    \\struct big pass(struct big b, struct small s) {
    \\    struct floats f = { 1, 2 };
    \\    b.v[2] += s.a;
    \\    return more(b, s, f, b.v[1]);
    \\}
    \\int add(int *p, int v) { return __atomic_fetch_add(p, v, __ATOMIC_SEQ_CST) + __sync_val_compare_and_swap(p, 1, 2); }
    \\unsigned pick(struct bits *b, unsigned x) {
    \\    switch (x) {
    \\        case 0: b->a = 5; return b->b;
    \\        case 1: return b->c;
    \\        case 2: b->c = x; break;
    \\        case 3 ... 5: return x * 7;
    \\        case 6: return hidden++;
    \\        default: return x / 10 + x % 7;
    \\    }
    \\    return b->a;
    \\}
    \\double unaligned(struct odd *o, double d) { double r = o->d; o->d = d; o->i = (int)r; return r; }
    \\void barrier(void) { __asm__ __volatile__("" : : : "memory"); }
    \\int chosen(int i, int n) {
    \\    static void *const to[] = { &&one, &&two };
    \\    goto *to[i & 1];
    \\one: return ({ int t = n; t * t; });
    \\two: return -n;
    \\}
    \\
;
const all_elf = .{ "x86_64-linux-musl", "aarch64-linux-musl", "x86-linux-musl", "riscv64-linux-musl", "riscv32-linux-musl", "loongarch64-linux-musl", "arm-linux-musleabihf", "arm-linux-musleabi", "thumb-linux-musleabihf" } ++ more_elf;
const more_elf = .{ "mips-linux-musl", "mipsel-linux-musl", "mips64-linux-musl", "mips64el-linux-musl", "powerpc-linux-musl", "powerpc64-linux-musl", "powerpc64le-linux-musl", "s390x-linux-musl", "sparc64-linux-gnu", "sparc-linux-gnu", "sparc-freestanding-none", "m68k-linux-musl" };

test "C to an object: all of the language, on every processor" {
    inline for (all_elf ++ .{ "x86-windows-gnu", "x86_64-windows-gnu", "wasm32-wasi-musl", "wasm64-freestanding-none" }) |triple| {
        for ([_][]const []const u8{ &.{ "-O0", "-c", "-g" }, &.{ "-O2", "-c" }, &.{ "-O2", "-c", "-fPIC", "-fsanitize=undefined" } }) |args| {
            var c: Case = try .init(triple);
            defer c.deinit();
            _ = testCompile(&c, wide_source, .c, args) catch |e| {
                std.debug.print("{s}: {s}\n", .{ triple, args[0] });
                return e;
            };
        }
    }
}

test "C to an object: vectors as arguments and results, on every processor" {
    const source =
        \\typedef char v32 __attribute__((vector_size(32)));
        \\typedef unsigned char v8 __attribute__((vector_size(8)));
        \\typedef float f2 __attribute__((vector_size(8)));
        \\typedef long long w32 __attribute__((vector_size(32)));
        \\typedef double d32 __attribute__((vector_size(32)));
        \\extern v32 far(v32, int, v32, f2);
        \\extern v8 near(int, v8, v8);
        \\v32 pass(v32 a, int n, v32 b, f2 c) { return far(b, n + 1, a, c) + b; }
        \\v8 little(v8 a, v8 b) { return near(a[1], b, a) + a; }
        \\w32 longs(w32 a, w32 b) { return a - b; }
        \\d32 doubles(d32 a, int n) { a[1] += n; return a; }
        \\v32 (*through)(v32, int, v32, f2) = pass;
        \\int all(v32 x, f2 y) { return through(x, 3, x, y)[31] + (int)doubles((d32)x, 2)[1]; }
    ;
    inline for (all_elf ++ .{ "x86-windows-gnu", "x86_64-windows-gnu" }) |triple| {
        for ([_][]const []const u8{ &.{ "-O0", "-c" }, &.{ "-O2", "-c", "-fPIC" } }) |args| {
            var c: Case = try .init(triple);
            defer c.deinit();
            _ = testCompile(&c, source, .c, args) catch |e| {
                std.debug.print("{s}: {s}\n", .{ triple, args[0] });
                return e;
            };
        }
    }
}

/// As `wide_source`, for a processor without wide atomics, threads and aligned variables.
const small_source =
    \\typedef __builtin_va_list va_list;
    \\struct small { int a; char b; };
    \\struct three { char x[3]; };
    \\struct big { long long v[5]; };
    \\struct bits { unsigned a : 3, b : 13; signed long c : 20; };
    \\extern void take(char *, int);
    \\extern struct big more(struct big, struct small, struct three, long long);
    \\static int hidden = 3;
    \\int *where = &hidden;
    \\static int twice(int x) { return x * 2; }
    \\int (*const call[])(int) = { twice, 0 };
    \\int through(int i, int x) { return call[i](x) + (*(volatile unsigned char *)0x25); }
    \\int (*pointer(void))(int) { return twice; }
    \\long long arith(long long a, unsigned long long b, int n) { return ((a * n) >> 3) + (long long)(b << n) - (a < (long long)b); }
    \\struct small swap(struct small s) { struct small t = { s.b, (char)s.a }; return t; }
    \\struct three turn(struct three t) { char c = t.x[0]; t.x[0] = t.x[2]; t.x[2] = c; return t; }
    \\double real(float a, double b, long n) { return a < b ? a * b : -a / n; }
    \\long long all(int n, ...) {
    \\    va_list ap;
    \\    long long s = 0;
    \\    __builtin_va_start(ap, n);
    \\    for (int i = 0; i < n; i++) s += __builtin_va_arg(ap, int) + (long)__builtin_va_arg(ap, double) + __builtin_va_arg(ap, long long);
    \\    __builtin_va_end(ap);
    \\    return s;
    \\}
    \\int sized(int n) { int a[n]; char *p = __builtin_alloca(n * 2); take(p, n); take((char *)a, n); return a[n - 1] + p[0]; }
    \\struct big pass(struct big b, struct small s) { struct three f = { { 1, 2, 3 } }; b.v[2] += s.a; return more(b, s, f, b.v[1]); }
    \\unsigned long pick(struct bits *b, unsigned x) {
    \\    switch (x) {
    \\        case 0: b->a = 5; return b->b;
    \\        case 1: return b->c;
    \\        case 2: b->c = x; break;
    \\        case 3 ... 5: return x * 7;
    \\        case 6: return hidden++;
    \\        default: return x / 10 + x % 7;
    \\    }
    \\    return b->a;
    \\}
    \\void __vector_1(void) { hidden++; }
    \\unsigned char status(void) { unsigned char r; __asm__ __volatile__("in %0, %1\n\tcli" : "=r"(r) : "I"(0x3f) : "memory"); return r; }
    \\
;
const debug_source =
    \\typedef struct node { struct node *next; unsigned kind : 3, rest : 5; union { int i; const char *s; }; } node;
    \\enum color { red, green = 7, blue = -2 };
    \\extern enum color last; enum color last = green;
    \\static int table[3] = { 1, 2, 3 };
    \\static int sum(const node *list, int limit) {
    \\    static int calls;
    \\    int total = ++calls;
    \\    for (int i = 0; i < limit; i++) {
    \\        long long inner = table[i % 3];
    \\        total += (int)inner + list->kind;
    \\    }
    \\    return total;
    \\}
    \\int run(int n) { node one = { 0, 1, 2, { n } }; return sum(&one, n) + (int)last; }
    \\
;
test "C for debuggers" {
    const Want = struct { []const []const u8, []const []const u8, []const []const u8 };
    inline for (.{ "x86_64-linux-gnu", "aarch64-macos", "x86-linux-gnu", "x86_64-windows-gnu" }) |triple| {
        for ([_]Want{
            .{ &.{"-g"}, &.{ "\t.file 1 ", "\t.loc 1 5 0\n", "\t.loc 1 9 0\n", "\t.asciz \"total\"\n", "\t.asciz \"inner\"\n", "\t.asciz \"calls\"\n", "\t.asciz \"rest\"\n", "\t.asciz \"blue\"\n", "\t.asciz \"unsigned int\"\n", "\t.asciz \"table\"\n", "block" }, &.{".cv_"} },
            .{ &.{"-gdwarf-5"}, &.{ "\t.asciz \"total\"\n", "debug_rnglists" }, &.{} },
            .{ &.{"-g1"}, &.{ "\t.loc 1 5 0\n", "\t.asciz \"sum\"\n" }, &.{ "\"total\"", "\"node\"" } },
            .{ &.{ "-g", "-g0" }, &.{}, &.{ "\t.loc", "debug_" } },
        }) |x| {
            var c: Case = try .init(triple);
            defer c.deinit();
            const text = try testCompile(&c, debug_source, .c, try std.mem.concat(c.arena.allocator(), []const u8, &.{ &.{ "-O0", "-S" }, x[0] }));
            for (x[1]) |part| if (std.mem.find(u8, text, part) == null) {
                std.debug.print("{s} {s}: no '{s}' in:\n{s}\n", .{ triple, x[0][0], part, text });
                return error.TestUnexpectedResult;
            };
            for (x[2]) |part| try testing.expect(std.mem.find(u8, text, part) == null);
        }
    }
    // What is not made is an error.
    for ([_][]const u8{ "-gsplit-dwarf=x", "-gz=x", "-gdwarf64", "-gcodeview" }) |arg| {
        var c: Case = try .init("x86_64-linux-gnu");
        defer c.deinit();
        var j = c.job(.c, &.{ "a.c", arg });
        var x: Flags = .{ .cpu = c.target.cpu };
        try testing.expectError(error.Failed, flags(&j, &x));
    }
}
test "C for debuggers: a file of their own, and compressed sections" {
    _ = compress_debug;
    for ([_][]const u8{ "-gdwarf-4", "-gdwarf-5" }) |version| {
        for ([_][]const u8{ "-gsplit-dwarf", "-gsplit-dwarf=single" }) |how| {
            var c: Case = try .init("x86_64-linux-gnu");
            defer c.deinit();
            const arena = c.arena.allocator();
            var tmp = testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.c", .data = debug_source });
            const in = try std.fmt.allocPrint(arena, ".sig-cache/tmp/{s}/a.c", .{&tmp.sub_path});
            const out = try std.fmt.allocPrint(arena, ".sig-cache/tmp/{s}/a.o", .{&tmp.sub_path});
            var j = c.job(.c, &.{ in, "-O0", "-c", "-g", version, how, "-gz", "-o", out });
            j.object = out;
            try compile(&j);
            try testing.expectEqual(0, j.messages.items.len);
            const object = try tmp.dir.readFileAlloc(testing.io, "a.o", arena, .unlimited);
            const alone = std.mem.eql(u8, how, "-gsplit-dwarf=single");
            try testing.expectEqual(alone, std.mem.find(u8, object, ".debug_info.dwo") != null);
            try testing.expect(std.mem.find(u8, object, ".debug_addr") != null);
            const other = tmp.dir.readFileAlloc(testing.io, "a.dwo", arena, .unlimited);
            if (alone) {
                try testing.expectError(error.FileNotFound, other);
            } else {
                const dwo = try other;
                try testing.expect(std.mem.find(u8, dwo, ".debug_info.dwo") != null);
                try testing.expect(std.mem.find(u8, dwo, ".rela") == null);
            }
        }
    }
    // Older versions: a warning, and the usual one.
    var c: Case = try .init("x86_64-linux-gnu");
    defer c.deinit();
    var j = c.job(.c, &.{ "a.c", "-gdwarf-2" });
    var x: Flags = .{ .cpu = c.target.cpu };
    try flags(&j, &x);
    try testing.expect(x.o.debug_types and x.o.dwarf == 4);
    try testing.expectEqual(.warning, j.messages.items[0].kind);
}
/// For tests: the code in an ELF object of 64 bits, one section after the other.
pub fn codeOf(arena: std.mem.Allocator, object: []const u8) ![]const u8 {
    const int = struct {
        fn at(comptime T: type, b: []const u8, i: usize) T {
            return std.mem.readInt(T, b[i..][0..@sizeOf(T)], .little);
        }
    }.at;
    try testing.expect(std.mem.startsWith(u8, object, "\x7fELF\x02\x01"));
    const table: usize = @intCast(int(u64, object, 0x28));
    var code: std.ArrayList(u8) = .empty;
    for (0..int(u16, object, 0x3c)) |i| {
        const head = object[table + 64 * i ..][0..64];
        // Bits that run, and nothing else: SHT_PROGBITS, SHF_EXECINSTR.
        if (int(u32, head, 4) != 1 or int(u64, head, 8) & 4 == 0) continue;
        try code.appendSlice(arena, object[@intCast(int(u64, head, 24))..][0..@intCast(int(u64, head, 32))]);
    }
    try testing.expect(code.items.len != 0);
    return code.items;
}
test "C for debuggers: variables in registers, and the same code without" {
    inline for (.{ "x86_64-linux-gnu", "aarch64-linux-gnu" }) |triple| {
        var c: Case = try .init(triple);
        defer c.deinit();
        const arena = c.arena.allocator();
        for ([_][]const u8{ "-O2", "-Os" }) |level| for ([_][]const u8{ debug_source, small_source }) |source| {
            const plain = try codeOf(arena, try testCompile(&c, source, .c, &.{ level, "-c" }));
            for ([_][]const u8{ "-gdwarf-4", "-gdwarf-5" }) |version| {
                const object = try testCompile(&c, source, .c, &.{ level, "-c", version });
                try testing.expectEqualSlices(u8, plain, try codeOf(arena, object));
                try testing.expect(std.mem.find(u8, object, if (version[version.len - 1] == '4') ".debug_loc\x00" else ".debug_loclists\x00") != null);
            }
        };
        const text = try testCompile(&c, debug_source, .c, &.{ "-O2", "-S", "-g" });
        for ([_][]const u8{ "\n.Lvar", "\n.Ldebug_locations1:\n", "\t.long .Ldebug_locations1\n" }) |part| try testing.expect(std.mem.find(u8, text, part) != null);
    }
    inline for (.{ "x86_64-windows-gnu", "aarch64-windows-gnu" }) |triple| {
        var c: Case = try .init(triple);
        defer c.deinit();
        const text = try testCompile(&c, debug_source, .c, &.{ "-O2", "-S", "-g", "-gcodeview" });
        try testing.expect(std.mem.find(u8, text, "\t.cv_def_range .Lvar") != null);
    }
}
test "C for debuggers: CodeView" {
    inline for (.{ "x86_64-windows-gnu", "aarch64-windows-gnu", "x86-windows-gnu", "x86_64-windows-msvc" }) |triple| {
        for ([_][]const u8{ "-O0", "-O2" }) |level| {
            var c: Case = try .init(triple);
            defer c.deinit();
            const text = try testCompile(&c, debug_source, .c, &.{ level, "-S", "-g", "-gcodeview" });
            for ([_][]const u8{ "\t.cv_file 1 \"", "\" 3\n", "\t.cv_func_id 0\n", "\t.cv_func_id 1\n", "\t.cv_loc 1 1 ", "\t.cv_linetable 1, ", "\t.cv_filechecksums\n", "\t.cv_stringtable\n", "\t.section .debug$T,\"drD\"\n" }) |part| if (std.mem.find(u8, text, part) == null) {
                std.debug.print("{s} {s}: no '{s}' in:\n{s}\n", .{ triple, level, part, text });
                return error.TestUnexpectedResult;
            };
            try testing.expect(std.mem.find(u8, text, "\t.loc ") == null);
            // The size of the frame.
            try testing.expect(std.mem.find(u8, text, ",0,18,16,") != null);
            // The assembler takes it: it would be left out with a warning.
            const object = try testCompile(&c, debug_source, .c, &.{ level, "-c", "-g", "-gcodeview" });
            for ([_][]const u8{ ".debug$S", ".debug$T", "total", "node" }) |part| try testing.expect(std.mem.find(u8, object, part) != null);
        }
    }
}

test "C to an object: AVR" {
    for ([_][]const []const u8{ &.{ "-O0", "-c", "-g" }, &.{ "-O2", "-c" }, &.{ "-Os", "-c", "-fPIC" } }) |args| {
        var c: Case = try .init("avr-freestanding-none");
        defer c.deinit();
        const object = try testCompile(&c, small_source, .c, args);
        // EM_AVR, and avr5 among the flags.
        try testing.expectEqual(83, object[18]);
        try testing.expectEqual(5, object[36]);
    }
    var c: Case = try .init("avr-freestanding-none");
    defer c.deinit();
    const text = try testCompile(&c, small_source, .c, &.{ "-O2", "-S" });
    for ([_][]const u8{ "gs(twice)", "\tcall more\n", "\tcall __mulsf3\n", "\t.word hidden\n" }) |x| try testing.expect(std.mem.find(u8, text, x) != null);
}
/// Where a comparison needs its constant in a register, hundreds of them live in all of the loop.
const switch_source =
    \\#define C(n) case (n) * 7: s ^= x[n] + (n) * 4099; *++t = s; break;
    \\#define C4(n) C(n) C((n) + 1) C((n) + 2) C((n) + 3)
    \\#define C16(n) C4(n) C4((n) + 4) C4((n) + 8) C4((n) + 12)
    \\#define C64(n) C16(n) C16((n) + 16) C16((n) + 32) C16((n) + 48)
    \\long run(const unsigned short *p, const unsigned short *e, const long *x) {
    \\    long stack[300], *t = stack, s = 0;
    \\    while (p < e) switch (*p++) { C64(0) C64(64) C64(128) default: s = *t--; }
    \\    return s;
    \\}
    \\
;
test "C to an object: a large switch in a loop" {
    inline for (all_elf ++ .{"wasm32-wasi-musl"}) |triple| {
        for ([_][]const u8{ "-O0", "-O2" }) |level| {
            var c: Case = try .init(triple);
            defer c.deinit();
            _ = try testCompile(&c, switch_source, .c, &.{ level, "-c" });
        }
    }
}

test "C to text: the tables of ARM's unwinder" {
    const source = "extern int out(int); int f(int a) { char *p = __builtin_alloca(a); return out(p[0]); }\nint g(int n, ...) { return n; }\n";
    inline for (.{ "arm-linux-musleabihf", "thumb-linux-musleabihf", "arm-linux-musleabi" }) |triple| {
        for ([_][]const u8{ "-funwind-tables", "-fexceptions" }) |arg| {
            var c: Case = try .init(triple);
            defer c.deinit();
            const text = try testCompile(&c, source, .c, &.{ "-O2", "-S", arg });
            for ([_][]const u8{ "\t.fnstart\n", "\t.pad #16\n", "\t.save {", "\t.setfp r", "\t.fnend\n" }) |x| try testing.expect(std.mem.find(u8, text, x) != null);
            try testing.expect(std.mem.find(u8, text, ".cantunwind") == null);
            _ = try testCompile(&c, wide_source, .c, &.{ "-O2", "-c", arg });
        }
        var c: Case = try .init(triple);
        defer c.deinit();
        const text = try testCompile(&c, source, .c, &.{ "-O2", "-S", "-fno-unwind-tables" });
        try testing.expect(std.mem.find(u8, text, "\t.cantunwind\n\t.fnend\n") != null and std.mem.find(u8, text, "\t.save") == null);
    }
}

test "C to text: M68k reaches the outside through tables where the program may move" {
    const source = "extern int far; extern int out(int); int f(int a) { return out(a) + far; }\nlong double k = 1.0L;\n";
    var c: Case = try .init("m68k-linux-musl");
    defer c.deinit();
    const text = try testCompile(&c, source, .c, &.{ "-O2", "-S", "-fPIC" });
    for ([_][]const u8{ "\tbsr.l out@PLTPC\n", "far@GOTPC" }) |x| try testing.expect(std.mem.find(u8, text, x) != null);
}

test "inline assembly, on every processor" {
    inline for (.{
        .{ "x86-linux-musl", "int f(int n, int a) { int r; __asm__ __volatile__(\"int $128\" : \"=a\"(r) : \"a\"(n), \"b\"(a) : \"memory\"); return r; }\n" },
        .{ "x86-linux-musl", "unsigned long long f(void) { unsigned long long r; __asm__(\"rdtsc\" : \"=A\"(r)); return r; }\n" },
        .{ "riscv64-linux-musl", "long f(long n, long a) { register long a7 __asm__(\"a7\") = n; register long a0 __asm__(\"a0\") = a; __asm__ __volatile__(\"ecall\" : \"+r\"(a0) : \"r\"(a7) : \"memory\"); return a0; }\n" },
        .{ "riscv32-linux-musl", "int f(int a, int b) { int r; __asm__(\"add %0, %1, %2\" : \"=r\"(r) : \"r\"(a), \"rI\"(b)); return r; }\n" },
        .{ "loongarch64-linux-musl", "long f(long n, long a) { register long a7 __asm__(\"$a7\") = n; register long a0 __asm__(\"$a0\") = a; __asm__ __volatile__(\"syscall 0\" : \"+r\"(a0) : \"r\"(a7) : \"$t0\", \"memory\"); return a0; }\n" },
        .{ "arm-linux-musleabihf", "int f(int n, int a) { register int r7 __asm__(\"r7\") = n; register int r0 __asm__(\"r0\") = a; __asm__ __volatile__(\"svc 0\" : \"+r\"(r0) : \"r\"(r7) : \"memory\"); return r0; }\n" },
        .{ "thumb-linux-musleabihf", "int f(int a, int b) { int r; __asm__(\"add %0, %1, %2\" : \"=r\"(r) : \"r\"(a), \"r\"(b)); return r; }\n" },
        .{ "mips-linux-musl", "int f(int n, int a) { register int r7 __asm__(\"$7\"); register int r2 __asm__(\"$2\") = n; register int r4 __asm__(\"$4\") = a; __asm__ __volatile__(\"syscall\" : \"+r\"(r2), \"=r\"(r7) : \"r\"(r4) : \"$1\", \"$3\", \"$8\", \"$24\", \"$25\", \"hi\", \"lo\", \"memory\"); return r7 ? -r2 : r2; }\n" },
        .{ "mips64el-linux-musl", "double f(double a) { double r; __asm__(\"sqrt.d %0,%1\" : \"=f\"(r) : \"f\"(a)); return r; }\n" },
        .{ "powerpc-linux-musl", "int f(int n, int a) { register int r0 __asm__(\"r0\") = n; register int r3 __asm__(\"r3\") = a; __asm__ __volatile__(\"sc ; bns+ 1f ; neg %1, %1 ; 1:\" : \"+r\"(r0), \"+r\"(r3) :: \"memory\", \"cr0\", \"r4\", \"r12\"); return r3; }\n" },
        .{ "s390x-linux-musl", "long f(long n, long a) { register long r1 __asm__(\"r1\") = n; register long r2 __asm__(\"r2\") = a; __asm__ __volatile__(\"svc 0\" : \"+r\"(r2) : \"r\"(r1) : \"memory\", \"cc\"); return r2; }\n" },
        .{ "s390x-linux-musl", "double f(double a, long *p, long b) { double r; __asm__(\"sqdbr %0, %1\" : \"=f\"(r) : \"f\"(a)); __asm__(\"stg %1, %0\" : \"=m\"(*p) : \"r\"(b)); return r; }\n" },
        .{ "sparc64-linux-gnu", "long f(long n, long a) { register long g1 __asm__(\"g1\") = n; register long o0 __asm__(\"o0\") = a; __asm__ __volatile__(\"ta 0x6d\" : \"+r\"(o0) : \"r\"(g1) : \"memory\", \"cc\"); return o0; }\n" },
        .{ "sparc64-linux-gnu", "long f(long *p, long b) { long r; __asm__(\"ldx %1, %0\" : \"=r\"(r) : \"m\"(*p)); __asm__(\"add %1, %2, %0\" : \"=r\"(r) : \"r\"(r), \"r\"(b)); return r; }\n" },
        .{ "sparc-linux-gnu", "int f(int n, int a) { register int g1 __asm__(\"g1\") = n; register int o0 __asm__(\"o0\") = a; __asm__ __volatile__(\"ta 0x10\" : \"+r\"(o0) : \"r\"(g1) : \"memory\", \"cc\"); return o0; }\n" },
        .{ "powerpc64le-linux-musl", "int f(volatile int *p, int v) { int r; __asm__ __volatile__(\"1: lwarx %0,0,%1; stwcx. %2,0,%1; bne- 1b; isync\" : \"=&r\"(r) : \"r\"(p), \"r\"(v) : \"cc\", \"memory\"); return r; }\n" },
        .{ "m68k-linux-musl", "int f(int n, int a) { register int d0 __asm__(\"d0\") = n; register int d1 __asm__(\"d1\") = a; __asm__ __volatile__(\"trap #0\" : \"+r\"(d0) : \"r\"(d1) : \"memory\"); return d0; }\n" },
        .{ "m68k-linux-musl", "double f(double a) { double r; __asm__(\"fsqrt.x %1,%0\" : \"=f\"(r) : \"f\"(a)); return r; }\n" },
        .{ "avr-freestanding-none", "int f(int a, int b) { __asm__(\"add %A0, %A1\\n\\tadc %B0, %B1\" : \"+r\"(a) : \"r\"(b)); return a; }\n" },
    }) |t| {
        var c: Case = try .init(t[0]);
        defer c.deinit();
        try testing.expect(starts(u8, try testCompile(&c, t[1], .c, &.{ "-O2", "-c" }), "\x7fELF"));
    }
}

test "what stands in the way of a target" {
    inline for (all_elf) |triple| {
        var c: Case = try .init(triple);
        defer c.deinit();
        try testing.expect(supports(&c.target));
    }
    inline for (.{ "wasm32-wasi-musl", "wasm32-freestanding-none", "wasm64-freestanding-none" }) |triple| {
        var c: Case = try .init(triple);
        defer c.deinit();
        try testing.expect(supports(&c.target));
    }
    inline for (.{ "x86_64-linux-gnux32", "aarch64_be-linux-musl" }) |triple| {
        var c: Case = try .init(triple);
        defer c.deinit();
        try testing.expect(!supports(&c.target));
    }
}

/// Names outside of the module, functions by address, variable arguments, both kinds of `main`.
const wasm_source =
    \\typedef __builtin_va_list va_list;
    \\struct one { double x; };
    \\struct two { int a, b; };
    \\__attribute__((import_module("env"), import_name("write"))) int out(int, const char *, long long);
    \\extern int print(const char *, ...);
    \\extern void *memcpy(void *, const void *, unsigned long);
    \\typedef int (*op)(int, int);
    \\static int plus(int a, int b) { return a + b; }
    \\static int less(int a, int b) { return a - b; }
    \\op const ops[] = { plus, less };
    \\__attribute__((export_name("run"))) int start(int i, int a) { return ops[i & 1](a, 2); }
    \\struct one half(struct one v) { v.x *= 0.5; return v; }
    \\struct two turn(struct two v) { return (struct two){ v.b, v.a }; }
    \\int all(int n, ...) {
    \\    va_list ap;
    \\    int s = 0;
    \\    __builtin_va_start(ap, n);
    \\    while (n--) s += __builtin_va_arg(ap, int) + (int)__builtin_va_arg(ap, double) + __builtin_va_arg(ap, struct two).b;
    \\    __builtin_va_end(ap);
    \\    return s;
    \\}
    \\unsigned long more(unsigned long n) { return __builtin_wasm_memory_grow(0, n) + __builtin_wasm_memory_size(0); }
    \\long double wide(long double a, int n) { return a * n; }
    \\int asked(int a, int b) { int r; __asm__("local.get %1\n\tlocal.get %2\n\ti32.add\n\tlocal.set %0" : "=r"(r) : "r"(a), "r"(b)); return r; }
    \\static int count;
    \\__attribute__((constructor(50))) static void before(void) { count = 1; }
    \\__attribute__((destructor)) static void after(void) { print("%d", count); }
    \\int main(int argc, char **argv) { return out(1, argv[0], 5) + print("%d %f %lld", argc, 1.5, 7LL) + print("none"); }
    \\
;
test "C to text: WebAssembly" {
    for ([_][]const u8{ "-O0", "-O2" }) |level| {
        var c: Case = try .init("wasm32-wasi-musl");
        defer c.deinit();
        const text = try testCompile(&c, wasm_source, .c, &.{ level, "-S" });
        for ([_][]const u8{
            "\t.functype start (i32, i32) -> (i32)\n",
            "\t.functype half (f64) -> (f64)\n",
            "\t.functype turn (i32, i32) -> ()\n",
            "\t.functype all (i32, i32) -> (i32)\n",
            "\t.functype wide (i32, i64, i64, i32) -> ()\n",
            "\t.functype out (i32, i32, i64) -> (i32)\n",
            "\t.functype print (i32, i32) -> (i32)\n",
            "\t.functype __main_argc_argv (i32, i32) -> (i32)\n",
            "\t.import_module out, \"env\"\n",
            "\t.import_name out, \"write\"\n",
            "\t.export_name start, \"run\"\n",
            "\tcall_indirect ",
            "\tmemory.grow 0\n",
            "\tcall __cxa_atexit\n",
            "\tcall __multf3\n",
            ".custom_section.target_features",
        }) |x| if (std.mem.find(u8, text, x) == null) {
            std.debug.print("{s}\n{s}: not in it: {s}\n", .{ text, level, x });
            return error.TestUnexpectedResult;
        };
        _ = try testCompile(&c, wasm_source, .c, &.{ level, "-c", "-g" });
        const small = try testCompile(&c, "int main(void) { return 3; }\n", .c, &.{ level, "-S" });
        try testing.expect(std.mem.find(u8, small, "\t.set __main_void, main\n") != null);
    }
}
test "C for WebAssembly: an exception" {
    const source =
        \\void out(void *p) { __builtin_wasm_throw(0, p); }
        \\#ifdef __WASM_EXCEPTIONS__
        \\int on(int a) { if (a) __builtin_wasm_throw(1, 0); return 1; }
        \\#endif
        \\
    ;
    for ([_][]const u8{ "-O0", "-O2" }) |level| {
        var c: Case = try .init("wasm32-wasi-musl");
        defer c.deinit();
        const text = try testCompile(&c, source, .c, &.{ level, "-S", "-fexceptions", "-fwasm-exceptions" });
        for ([_][]const u8{ "\tthrow __cpp_exception\n", "\tthrow __c_longjmp\n", "\t.tagtype __cpp_exception i32\n", "\t.tagtype __c_longjmp i32\n", "\t.ascii \"exception-handling\"\n" }) |x| try testing.expect(std.mem.find(u8, text, x) != null);
        try testing.expect(std.mem.find(u8, text, ".cfi_") == null);
        _ = try testCompile(&c, source, .c, &.{ level, "-c", "-fwasm-exceptions" });
    }
}
test "C for WebAssembly: what is refused, by name" {
    inline for (.{
        .{ "typedef int jmp_buf[8]; extern int again(jmp_buf) __attribute__((returns_twice)); extern void g(void); int f(void) { jmp_buf b; int n = 1; if (again(b)) return n; g(); return 0; }\n", "return twice" },
        .{ "extern int g(int); int f(void) { return ((int (*)(int))g)(1); }\nint h(void) { return __builtin_return_address(1) != 0; }\n", "frame of a caller" },
        .{ "int f(int a) { int r; __asm__(\"\" : \"=m\"(r) : \"r\"(a)); return r; }\n", "in memory" },
        .{ "extern int g(); int f(void) { return g(1); }\nint h(void) { return g(1.5); }\n", "with other types" },
    }) |t| {
        var c: Case = try .init("wasm32-wasi-musl");
        defer c.deinit();
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.c", .data = t[0] });
        const in = try std.fmt.allocPrint(c.arena.allocator(), ".sig-cache/tmp/{s}/a.c", .{&tmp.sub_path});
        const out = try std.fmt.allocPrint(c.arena.allocator(), ".sig-cache/tmp/{s}/out", .{&tmp.sub_path});
        var j = c.job(.c, &.{ in, "-std=gnu11", "-O2", "-c", "-o", out });
        try testing.expectError(error.Failed, compile(&j));
        var found = false;
        for (j.messages.items) |m| if (m.kind == .@"error" and std.mem.find(u8, m.text, t[1]) != null) {
            found = true;
        };
        try testing.expect(found);
    }
}

test "flags nobody knows have a warning" {
    var c: Case = try .init("x86_64-linux-musl");
    defer c.deinit();
    var j = c.job(.c, &.{ "a.c", "-fno-such-thing", "-mno-such-thing", "-fno-plt", "-Wall" });
    var x: Flags = .{ .cpu = c.target.cpu };
    try flags(&j, &x);
    try testing.expectEqual(2, j.messages.items.len);
    for (j.messages.items) |m| try testing.expect(m.kind == .warning);
}

test "C to assembly" {
    var c: Case = try .init("x86_64-linux-gnu");
    defer c.deinit();
    const text = try testCompile(&c, test_source, .c, &.{ "-O2", "-S" });
    try testing.expect(std.mem.find(u8, text, "sum:") != null);
    try testing.expect(std.mem.find(u8, text, "other") != null);
}

test "big and little endian: constants, literals and bit-fields" {
    const source =
        \\long long wide = 0x0102030405060708;
        \\struct { unsigned a : 4, b : 12, c : 16; } bits = { 1, 0x234, 0x5678 };
        \\unsigned short text[] = u"A";
        \\
    ;
    inline for (.{
        .{ "powerpc-linux-musl", "\x01\x02\x03\x04\x05\x06\x07\x08", "\x12\x34\x56\x78", "\x00\x41\x00\x00" },
        .{ "mips64-linux-musl", "\x01\x02\x03\x04\x05\x06\x07\x08", "\x12\x34\x56\x78", "\x00\x41\x00\x00" },
        .{ "s390x-linux-musl", "\x01\x02\x03\x04\x05\x06\x07\x08", "\x12\x34\x56\x78", "\x00\x41\x00\x00" },
        .{ "sparc64-linux-gnu", "\x01\x02\x03\x04\x05\x06\x07\x08", "\x12\x34\x56\x78", "\x00\x41\x00\x00" },
        .{ "sparc-linux-gnu", "\x01\x02\x03\x04\x05\x06\x07\x08", "\x12\x34\x56\x78", "\x00\x41\x00\x00" },
        .{ "mipsel-linux-musl", "\x08\x07\x06\x05\x04\x03\x02\x01", "\x41\x23\x78\x56", "\x41\x00\x00\x00" },
    }) |t| {
        var c: Case = try .init(t[0]);
        defer c.deinit();
        const object = try testCompile(&c, source, .c, &.{ "-O2", "-c" });
        inline for (.{ t[1], t[2], t[3] }) |bytes| try testing.expect(std.mem.find(u8, object, bytes) != null);
    }
}

test "z/Architecture and SPARC: calls, addresses, long floats, results in pieces" {
    const source =
        \\struct four { double a; long b; float c, d; int e; float f; };
        \\struct one { float x; };
        \\extern struct four get(struct one, int, ...);
        \\extern char bytes[];
        \\static char pad[3] = "ab";
        \\_Thread_local int mine;
        \\extern _Thread_local int theirs;
        \\long double sum(long double a, unsigned b) { return a * 2.5L + b; }
        \\int less(long double a, long double b) { return a < b; }
        \\double use(int n) { struct one o = { 1.5f }; struct four f = get(o, n, 2.0, o); return f.a + f.b + f.d + f.e + f.f + bytes[3] + pad[n]; }
        \\int *place(void) { mine++; return &theirs; }
        \\
    ;
    inline for (.{
        .{ "s390x-linux-musl", "brasl %r14, get@PLT", "bytes@GOTENT", "__addtf3", "tls_gdcall:theirs" },
        .{ "sparc64-linux-gnu", "call get@plt", "%got22(bytes)", "_Qp_uxtoq", "%tgd_call(theirs)" },
        .{ "sparc-linux-gnu", "call get@plt", "%got22(bytes)", "__addtf3", "%tgd_call(theirs)" },
        // V8: its place in the program from a call.
        .{ "sparc-freestanding-none", "call get@plt", "call .+8", "__addtf3", "%tgd_call(theirs)" },
    }) |t| {
        for ([_][]const u8{ "-O0", "-O2" }) |level| {
            var c: Case = try .init(t[0]);
            defer c.deinit();
            const text = try testCompile(&c, source, .c, &.{ level, "-S", "-fPIC" });
            inline for (.{ t[1], t[2], t[4] }) |x| try testing.expect(std.mem.find(u8, text, x) != null);
            if (t[3][1] == '_') try testing.expect(std.mem.find(u8, text, t[3]) != null) else try testing.expect(std.mem.find(u8, text, "_Qp_mul") != null);
            _ = try testCompile(&c, source, .c, &.{ level, "-c", "-fPIC" });
            _ = try testCompile(&c, source, .c, &.{ level, "-c" });
        }
    }
}

test "MIPS and PowerPC: where the table of addresses comes from" {
    inline for (.{
        .{ "mips-linux-musl", ".cpload $25" },
        .{ "mips64-linux-musl", "%gp_rel(sum)" },
        .{ "powerpc64le-linux-musl", ".localentry sum, 8" },
        .{ "powerpc-linux-musl", "other@plt" },
    }) |t| {
        var c: Case = try .init(t[0]);
        defer c.deinit();
        const text = try testCompile(&c, test_source, .c, &.{ "-O2", "-S", "-fPIC" });
        try testing.expect(std.mem.find(u8, text, t[1]) != null);
    }
}

test "assembly with the preprocessor: comments that start with #" {
    var c: Case = try .init("x86_64-linux-gnu");
    defer c.deinit();
    const text =
        \\#define LOAD(r) movq $1, r
        \\# this is no directive
        \\#ifdef __ASSEMBLER__
        \\.globl f
        \\f:
        \\    LOAD(%rax)
        \\    ret
        \\#endif
        \\
    ;
    try testing.expect(starts(u8, try testCompile(&c, text, .assembly_with_cpp, &.{"-c"}), "\x7fELF"));
}

test "assembly with the preprocessor: what stands before the names of C" {
    const text =
        \\#define JOIN2(a, b) a ## b
        \\#define JOIN(a, b) JOIN2(a, b)
        \\#define NAME JOIN(__USER_LABEL_PREFIX__, get_context)
        \\.globl NAME
        \\NAME:
        \\    ret
        \\
    ;
    inline for (.{ .{ "x86_64-linux-gnu", false }, .{ "x86_64-windows-gnu", false }, .{ "x86-windows-gnu", true } }) |x| {
        var c: Case = try .init(x[0]);
        defer c.deinit();
        const object = try testCompile(&c, text, .assembly_with_cpp, &.{"-c"});
        try testing.expect(std.mem.indexOf(u8, object, "get_context") != null);
        try testing.expectEqual(x[1], std.mem.indexOf(u8, object, "_get_context") != null);
        try testing.expect(std.mem.indexOf(u8, object, "PREFIX") == null);
    }
}

test "errors have a place" {
    var c: Case = try .init("x86_64-linux-gnu");
    defer c.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.c", .data = "int f(void) {\n  return x;\n}\n" });
    const in = try std.fmt.allocPrint(c.arena.allocator(), ".sig-cache/tmp/{s}/a.c", .{&tmp.sub_path});
    var j = c.job(.c, &.{ in, "-c", "-o", "never" });
    try testing.expectError(error.Failed, compile(&j));
    try testing.expectEqual(2, j.messages.items[0].line);
}
