//! C, C++ and Objective-C: zpm's `src/cxx` reads the file and makes functions of the optimizer from
//! it (cpp.sig), zpm's assembler makes the object. One call compiles one file, in this process: there is no
//! global state, and nothing in here ends the program.
//!
//! The command line is Clang's, as Compilation.sig writes it for such files. What this compiler
//! cannot do is refused; what changes nothing in the code (warnings of Clang, tuning) is dropped.
//!
//! Tests: `sig test` with this file as root and the modules `sig_cxx`, `sig_opt`, `sig_asm` and `sig_pdb`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const opt = @import("sig_opt");
const sig_asm = @import("sig_asm");
const Module = @import("Module.sig");
const machine = @import("machine.sig");
const general_only = @import("../codegen/general_only.sig");
const compress_debug = @import("compress_debug.sig");
const sanitize = @import("sanitize.sig");
const command = @import("driver.sig");
const bpf_object = @import("bpf_object.sig");

const eql = std.mem.eql;
const starts = std.mem.startsWith;
const cut = std.mem.cutPrefix;

pub const Language = enum {
    c,
    cpp,
    objc,
    objcpp,
    assembly,
    assembly_with_cpp,

    pub fn isAssembly(l: Language) bool {
        return l == .assembly or l == .assembly_with_cpp;
    }
};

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
    /// `<lib>/include` has the headers of the compiler.
    lib_dir: []const u8,
    language: Language,
    /// The source and Clang's options, without the program's name.
    args: []const []const u8,
    /// Of this compiler, for debuggers.
    version: [4]u16 = @splat(0),
    /// Where the object will be in the end, for `-gsplit-dwarf`: it says where the other file is.
    /// null: only for the linker of this compiler.
    object: ?[]const u8 = null,
    /// `-flto`: the sections `.sig_lto` of the program's other files (`opt.lto`).
    packages: []const u8 = "",
    /// The same from members of archives.
    archived: []const u8 = "",
    /// What the user calls the output, where `-o` names a file of the cache: for rules of make.
    named: ?[]const u8 = null,
    messages: std.ArrayList(Message) = .empty,
    /// Gets the checked program instead of a generator of code: translate-c.
    reader: ?@import("cpp.sig").Reader = null,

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
    // Floats are integers there: soft.sig.
    const general = general_only.needed(target);
    switch (cpu.arch) {
        .x86_64, .aarch64, .aarch64be => {
            if (!elf and cpu.arch == .aarch64be) return other;
            if (!elf and target.ofmt != .coff and target.ofmt != .macho) return other;
            // A convention of its own.
            if (target.ptrBitWidth() != 64) return "pointers of 32 bits on a processor of 64";
        },
        .x86 => {
            if (!elf and target.ofmt != .coff) return other;
            if (!cpu.has(.x86, .sse2) and !general) return "a processor without SSE2";
        },
        .riscv64, .riscv32, .riscv64be, .riscv32be => {
            if (!elf) return other;
            if (cpu.has(.riscv, .e)) return "a processor with 16 registers";
            // Floats go by `passed` of general_only.sig: soft.sig.
            return null;
        },
        .loongarch64, .loongarch32 => {
            if (!elf) return other;
            return null;
        },
        .arm, .thumb, .armeb, .thumbeb => {
            if (!elf) return other;
            if (!cpu.has(.arm, .v6)) return "a processor before ARMv6";
            if (cpu.arch.isThumb() and !cpu.has(.arm, .v7)) return "Thumb without the instructions of ARMv7";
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
            if (cpu.arch != .powerpc) {
                if (target.ptrBitWidth() != 64) return "pointers of 32 bits on a processor of 64";
                if (target.cCallingConvention() == null) return "this system";
            }
        },
        .s390x, .sparc64 => {
            if (!elf) return other;
            if (target.ptrBitWidth() != 64) return "pointers of 32 bits on a processor of 64";
        },
        .sparc => {
            if (!elf) return other;
            if (!cpu.has(.sparc, .v8) or cpu.has(.sparc, .soft_mul_div)) return "a processor before V8 (-mcpu=v8, leon3, v9 or one like them)";
            if (cpu.hasAny(.sparc, &.{
                .insertnopload, .fixallfdivsqrt, .no_fmuls,   .fix_tn0009,
                .fix_tn0010,    .fix_tn0011,     .fix_tn0012, .fix_tn0013,
            })) return "a processor whose faults the compiler has to work around";
        },
        .m68k => {
            if (!elf) return other;
            if (!cpu.has(.m68k, .isa_68020)) return "a processor before the 68020";
        },
        .avr => {
            if (!elf) return other;
            if (cpu.has(.avr, .tinyencoding)) return "the reduced core with 16 registers";
            if (!cpu.has(.avr, .sram) or !cpu.has(.avr, .addsubiw)) return "the first core, without RAM";
            // All floats are calls of the library.
            return null;
        },
        .bpfel, .bpfeb => {
            if (!elf) return other;
            if (target.os.tag == .solana and cpu.arch != .bpfel) return "Solana with the highest byte first";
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
    if (!general and !cpu.arch.isArm() and target.abi.float() == .soft) return "floats that are passed in general registers";
    return null;
}

/// ARM, ARM64 and RISC-V with the highest byte first go by the names of those with the lowest: see
/// `turned`.
pub fn archOf(target: *const std.Target) sig_asm.Arch {
    return switch (target.cpu.arch) {
        .x86_64 => .x86_64,
        .x86 => .x86,
        .riscv64, .riscv64be => .riscv64,
        .riscv32, .riscv32be => .riscv32,
        .loongarch64 => .loongarch64,
        .loongarch32 => .loongarch32,
        .arm, .armeb => .arm,
        .thumb, .thumbeb => .thumb,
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
        .bpfel => .bpfel,
        .bpfeb => .bpfeb,
        else => .aarch64,
    };
}
/// Whether the highest byte comes first, and `archOf` does not say it.
pub fn turned(target: *const std.Target) bool {
    return switch (target.cpu.arch) {
        .aarch64be, .armeb, .thumbeb, .riscv64be, .riscv32be => true,
        else => false,
    };
}
pub fn abiOf(target: *const std.Target) opt.cabi.Abi {
    const windows = target.os.tag == .windows or target.os.tag == .uefi;
    return switch (target.cpu.arch) {
        .x86_64 => if (windows) .win64 else .sysv,
        .x86 => if (!windows) switch (target.os.tag) {
            .freebsd, .openbsd, .dragonfly => .bsd32_cdecl,
            else => .sysv32_cdecl,
        } else if (target.abi.isGnu()) .mingw32_cdecl else .msvc32_cdecl,
        .riscv64, .riscv64be, .loongarch64 => switch (general_only.passed(target)) {
            0 => .lp64,
            4 => .lp64f,
            else => .lp64d,
        },
        .riscv32, .riscv32be, .loongarch32 => switch (general_only.passed(target)) {
            0 => .ilp32,
            4 => .ilp32f,
            else => .ilp32d,
        },
        .mips, .mipsel, .mipsr6, .mipsr6el => .o32,
        .mips64, .mips64el, .mips64r6, .mips64r6el => .n64,
        .powerpc => .ppc32,
        .powerpc64, .powerpc64le => if (isElfv1(target)) .elfv1 else .elfv2,
        .s390x => .s390x,
        .sparc64 => .sparcv9,
        .sparc => .sparcv8,
        .m68k => .m68k,
        .avr => .avr,
        .bpfel, .bpfeb => .bpf,
        .wasm32 => .wasm32,
        .wasm64 => .wasm64,
        .arm, .thumb, .armeb, .thumbeb => if (target.abi.float() == .soft) .aapcs else .aapcs_vfp,
        else => if (target.os.tag.isDarwin()) .apple_arm64 else if (windows) .win_arm64 else .aapcs64,
    };
}
pub fn arm(cpu: *const std.Target.Cpu) Module.Arm {
    if (!cpu.arch.isArm()) return .{};
    const v7 = cpu.has(.arm, .v7);
    const v6k = v7 or cpu.has(.arm, .v6k);
    const single = cpu.hasAny(.arm, &.{ .vfp2sp, .vfp3d16sp, .vfp4d16sp, .fp_armv8d16sp });
    return .{
        .v7 = v7,
        .v6k = v6k,
        // Processors of the M profile have no such register: their system answers a call.
        .thread_register = v6k and !cpu.has(.arm, .mclass),
        .hdiv = cpu.has(.arm, if (cpu.arch.isThumb()) .hwdiv else .hwdiv_arm),
        .fpu = if (!single) .none else if (cpu.has(.arm, .fp64)) .double else .single,
        .vfp3 = cpu.hasAny(.arm, &.{ .vfp3d16sp, .vfp4d16sp, .fp_armv8d16sp }),
        .fma = cpu.hasAny(.arm, &.{ .vfp4d16sp, .fp_armv8d16sp }),
        .round = cpu.has(.arm, .fp_armv8d16sp),
        // With the highest byte first the lanes stand in another order: as if it had none.
        .neon = cpu.arch.endian() == .little and v7 and single and cpu.hasAll(.arm, &.{ .neon, .fp64, .d32 }),
    };
}
/// Whether the processor multiplies and adds in one step, and the code generator for it knows.
fn fuses(cpu: *const std.Target.Cpu) opt.fuse.Allowed {
    return switch (cpu.arch) {
        .x86_64 => if (cpu.has(.x86, .fma)) .all else .none,
        .aarch64, .aarch64be => .all,
        .riscv64, .riscv64be => if (cpu.has(.riscv, .d)) .add else .none,
        .powerpc64, .powerpc64le, .s390x => .add,
        else => .none,
    };
}
pub fn loong(cpu: *const std.Target.Cpu) Module.Loong {
    if (cpu.arch != .loongarch64 and cpu.arch != .loongarch32) return .{};
    return .{ .f = cpu.has(.loongarch, .f), .d = cpu.has(.loongarch, .d), .s = cpu.arch == .loongarch64 or cpu.has(.loongarch, .@"32s") };
}
pub fn riscv(cpu: *const std.Target.Cpu) Module.RiscV {
    if (!cpu.arch.isRiscv()) return .{};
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
pub const isElfv1 = @import("../target.sig").isElfv1;
pub fn ppc(target: *const std.Target, cpu: *const std.Target.Cpu) Module.Ppc {
    if (!cpu.arch.isPowerpc()) return .{};
    const wide = cpu.arch != .powerpc;
    const v206 = cpu.has(.powerpc, .isa_v206_instructions);
    return .{
        .elfv1 = isElfv1(target),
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
pub fn avr(cpu: *const std.Target.Cpu) Module.Avr {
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
pub fn avrArch(cpu: *const std.Target.Cpu) u32 {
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
/// By the names of the processors: those of Solana are sbpfv0 to sbpfv3, those of the kernel v1 to v4.
pub fn bpf(target: *const std.Target, cpu: *const std.Target.Cpu) Module.Bpf {
    const name = cpu.model.name;
    const last = if (name.len == 0) 0 else name[name.len - 1] -% '0';
    if (target.os.tag == .solana) return .{ .solana = if (starts(u8, name, "sbpfv") and last <= 3) @intCast(last) else 3 };
    return .{ .version = if (name.len == 2 and name[0] == 'v' and last >= 1 and last <= 4) @intCast(last) else 1 };
}
/// Whether an access has to be at a multiple of its size, or is slow where it is not.
pub fn strict(cpu: *const std.Target.Cpu) bool {
    return switch (cpu.arch) {
        .riscv64, .riscv32, .riscv64be, .riscv32be => !cpu.has(.riscv, .unaligned_access),
        .loongarch64, .loongarch32 => !cpu.has(.loongarch, .unaligned_access),
        .arm, .thumb, .armeb, .thumbeb => cpu.has(.arm, .no_unaligned_access),
        .mips, .mipsel, .mips64, .mips64el => mips(cpu).release != 6,
        .mipsr6, .mipsr6el, .mips64r6, .mips64r6el => false,
        .sparc64, .sparc => true,
        .bpfel, .bpfeb => !cpu.has(.bpf, .unaligned_access),
        else => false,
    };
}
/// `e_flags`: which convention for floats, so that linkers do not mix them.
fn headerFlags(target: *const std.Target) u32 {
    if (target.ofmt != .elf) return 0;
    return switch (target.cpu.arch) {
        .riscv64, .riscv32, .riscv64be, .riscv32be => general_only.passed(target) / 2,
        .loongarch64, .loongarch32 => switch (general_only.passed(target)) {
            0 => 0x41,
            4 => 0x42,
            else => 0x43,
        },
        .arm, .thumb, .armeb, .thumbeb => if (target.abi.float() == .soft) 0x0500_0200 else 0x0500_0400,
        .avr => avrArch(&target.cpu),
        else => 0,
    };
}

pub const Emit = enum { object, assembly, preprocessed };

pub const Flags = struct {
    source: ?[]const u8 = null,
    output: ?[]const u8 = null,
    /// What `.incbin "<n>"` in the text of the C++ compiler stands for.
    tables: []const []const u8 = &.{},
    emit: Emit = .object,
    /// The options of driver.sig.
    dep: command.Dep = .{},
    /// Look for errors only; as a precompiled header, write which file it is.
    check: bool = false,
    header: bool = false,
    modules: @import("cpp_modules.sig").Flags = .{},
    verbose: bool = false,
    /// Show what would be done.
    dry: bool = false,
    short_wchar: bool = false,
    /// PowerPC: `long double` is one of IEEE's when it has 128 bits, and how many it has. 0: as the system has it.
    ieee_long_double: bool = false,
    long_double: u8 = 0,
    /// Lines in front of the source, behind the macros of the target; and those for the assembler.
    text: std.ArrayList(u8) = .empty,
    asm_text: std.ArrayList(u8) = .empty,
    /// Assembly is written for a shared library or a movable program.
    asm_pic: bool = false,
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
    x.o.contract = fuses(&x.cpu);
    if (job.environ_map.get("SIG_OPT_OFF")) |text| x.o.off = opt.passes.parse(text) orelse return job.fail("SIG_OPT_OFF names a pass that is not there: '{s}'", .{text});
    x.o.emulated_tls = @import("../target.sig").useEmulatedTls(job.target);
    // There they would take memory of the program, and nobody unwinds it.
    if (x.cpu.arch == .avr) x.o.unwind_tables = false;
    try command.normalize(job, &x);
    try flags(job, &x);
    try @import("soft.sig").set(job, &x);
    if (x.cpu.arch.isWasm() or x.cpu.arch.isBpf()) x.o.unwind_tables = false;
    if (x.version) {
        const triple = @import("../triple.sig").tripleForTarget(job.arena, job.target) catch return error.OutOfMemory;
        return writeOut(job, null, try @import("version.sig").text(job.arena, job.target, triple, job.lib_dir));
    }
    if (x.verbose or x.dry) try command.describe(job, &x);
    if (x.dry) return;
    if (x.o.emulated_tls and job.target.ofmt != .elf) return job.fail("-femulated-tls is for ELF files only", .{});
    if (job.reader != null) return @import("cpp.sig").compile(job, &x);
    if (missing(job.target)) |what| return job.fail("C is not supported for this target: {s}", .{what});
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
    if (x.modules.only and job.language != .cpp) return job.fail("--precompile is for modules of C++", .{});
    try @import("cpp.sig").compile(job, &x);
    if (x.header) try command.writeHeader(job, &x, source);
}

// The command line.

/// Options with another argument that say nothing about the code.
pub const two_words = [_][]const u8{ "--param", "-Xpreprocessor", "-Xassembler", "-Xlinker", "-mllvm", "--serialize-diagnostics", "-arch", "-z", "-T", "-u" };
/// Things that would be missing in the program if they were dropped.
const refused = [_][]const u8{
    "-fopenmp",          "-fpatchable-function-entry=", "-fxray-instrument",   "-finstrument-functions",
    "-fsplit-stack",     "-emit-llvm",                  "-msoft-float",        "-fmemory-profile",
    "-mlong-double-",    "-fdirect-access-external-data",
};
/// Options for reading the source, by how they start: cpp.sig has them.
const for_reading = [_][]const u8{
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
    "reciprocal-math", "fp-",           "fp",            "cx-",           "strict-",      "delete-null-",
    "unroll-",         "slp-",          "tree-",         "optimize-sibling-calls",
    "semantic-interposition", "lto-",   "whole-program-vtables", "split-lto-unit", "color-", "diagnostics-", "caret-", "show-",
    "spell-checking", "message-length=", "error-limit=", "bracket-depth=", "constexpr-", "template-", "macro-backtrace-limit=", "debug-", "rtlib-", "addrsig-", "input-charset=UTF-8", "exec-charset=UTF-8",
    "file-prefix-map=", "standalone-debug", "limit-debug-info", "eliminate-", "merge-", "addrsig", "modules", "implicit-module", "module-",
    "cxx-exceptions", "rtti",           "asynchronous-", "zero-initialized-in-bss", "keep-", "lax-vector-", "strict", 
    "ms-compatibility", "msc-version=", "ms-volatile", "autolink", "threadsafe-statics", "sized-deallocation", "aligned-allocation",
    "char8_t",       "coroutines",      "gnu-keywords",  "gnu-inline-asm", "asm",         "integrated-",  "verbose-asm", "temp-file",
    "reorder-",      "align-",          "gcse",          "ipa-",          "code-hoisting", "schedule-",   "cse-",        "caller-saves",
    "peephole",      "ivopts",          "web",           "split-",        "move-",        "partial-",     "prefetch-",   "crossjumping",
    "use-line-directives", "use-init-array", "force-", "double-square-bracket-attributes", "experimental-", "clang-abi-compat=",
    "visibility-",   "xray-",           "profile-",      "coverage-",     "test-coverage", "leading-underscore", "record-", "stack-usage", "stack-size-section",
    "trigraphs",     "std",             "max-",          "single-precision-constant", "excess-precision=", "unit-at-a-time", "toplevel-reorder", "openmp",
    "ffp-", "objc-", "pascal-strings", "constant-cfstrings", "minimize-whitespace", "keep-system-includes", "memory-profile",
};
const without_effect_machine = [_][]const u8{
    "exec-model=", "thread-model", "save-restore", "no-save-restore", "backchain", "no-backchain", "tune=", "arch=", "cpu=", "abi=", "float-abi=", "fpu=", "red-zone", "no-red-zone", "stack", "relax", "no-relax", "implicit-float", "no-implicit-float",
    "windows", "unicode", "console", "dll", "threads", "omit-leaf-frame-pointer", "no-omit-leaf-frame-pointer", "macosx-version-min=", "macos-version-min=",
    "strict-align", "no-strict-align", "unaligned-access", "no-unaligned-access", "32", "64", "thumb", "arm", "no-thumb", "crc", "tls-", "fix-", "no-fix-",
    "outline", "no-outline", "implicit-it", "little-endian", "fpmath=", "ms-bitfields", "no-ms-bitfields", "sve-vector-bits=", "retpoline", "speculative-load-hardening", "seses", "lvi-",
    "abicalls", "no-abicalls", "fp32", "fp64", "fpxx", "hard-float", "nan=", "odd-spreg", "no-odd-spreg", "no-mips16", "no-micromips", "gpopt", "no-gpopt", "no-shared", "long-double-64", "secure-plt", "no-altivec", "no-vsx",
    "zarch", "no-packed-stack", "hard-dfp", "no-hard-dfp", "v8plus", "hard-quad-float", "soft-quad-float", "no-faster-structs",
    "prefer-vector-width=", "execute-only", "no-execute-only", "global-merge", "no-global-merge", "harden-sls=none", "small-data-limit=", "default-build-version", "linker-version=",
};
const for_reading_exact = [_][]const u8{ "-w", "-P", "-C", "-CC", "-nostdinc" };
/// Behind `-g` or `-gno-`: size, speed and names of what debuggers read, and what is as it is asked for.
const without_effect_debug = [_][]const u8{
    "column-info", "strict-dwarf", "dwarf32", "pubnames", "gnu-pubnames", "record-gcc-switches", "record-command-line", "command-line", "inline-line-tables",
    "simple-template-names", "codeview-ghash", "codeview-command-line", "modules", "embed-source", "omit-unreferenced-methods", "key-instructions", "template-alias",
    "structor-decl-linkage-names", "statement-frontiers", "variable-location-views", "as-loc-support", "as-locview-support", "internal-reset-location-views", "describe-dies",
};
/// With a path in the same or in the next argument.
const with_path = [_][]const u8{ "-isystem", "-iquote", "-idirafter", "-iframework", "-isysroot", "-include", "-imacros", "-F", "--embed-dir" };

pub fn any(arg: []const u8, list: []const []const u8) bool {
    for (list) |s| if (eql(u8, arg, s)) return true;
    return false;
}
pub fn anyStart(arg: []const u8, list: []const []const u8) bool {
    for (list) |s| if (starts(u8, arg, s)) return true;
    return false;
}

fn flags(job: *Job, x: *Flags) Error!void {
    const args = job.args;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (arg.len < 2 or arg[0] != '-') {
            if (x.source != null) return job.fail("more than one input file: '{s}'", .{arg});
            x.source = arg;
            continue;
        }
        if (cut(u8, if (eql(u8, arg, "--param") and i + 1 < args.len) args[i + 1] else cut(u8, arg, "--param=") orelse "", "ssp-buffer-size=")) |n| {
            x.o.protector_buffer = std.fmt.parseInt(u32, n, 10) catch return job.fail("'{s}' is no size for --param ssp-buffer-size", .{n});
        }
        if (cut(u8, arg, "-mlong-double-")) |bits| {
            const n = std.fmt.parseInt(u8, bits, 10) catch return job.fail("'{s}' is not supported", .{arg});
            const ppc_bits = job.target.cpu.arch.isPowerpc() and (n == 64 or n == 128);
            if (!ppc_bits and job.target.cTypeBitSize(.longdouble) != n) return job.fail("'{s}' is not supported", .{arg});
            x.long_double = if (ppc_bits) n else 0;
            continue;
        }
        if (job.target.cpu.arch.isPowerpc() and any(arg, &.{ "-mabi=ieeelongdouble", "-mabi=ibmlongdouble" })) {
            x.ieee_long_double = arg[7] == 'e';
            continue;
        }
        // That is this target's convention anyway.
        if (eql(u8, arg, "-msoft-float") and job.target.abi.float() == .soft) continue;
        if (anyStart(arg, &refused)) return job.fail("'{s}' is not supported", .{arg});
        if (eql(u8, arg, "-Xclang") or eql(u8, arg, "-Xclangas")) {
            i += 1;
            if (i == args.len) break;
            if (eql(u8, args[i], "-msoft-float") and job.target.abi.float() == .soft) continue;
            if (anyStart(args[i], &refused)) return job.fail("'{s}' is not supported", .{args[i]});
            if (starts(u8, args[i], "-fsanitize")) try codeFlag(job, x, args[i]);
            // The processor comes with the target.
            continue;
        }
        // Exceptions that only newer engines have, and longjmp by exceptions.
        if (eql(u8, arg, "-mllvm") and i + 1 < args.len and x.cpu.arch.isWasm() and any(args[i + 1], &.{ "-wasm-use-legacy-eh=false", "-wasm-use-legacy-eh=0", "-wasm-enable-exnref", "-wasm-enable-sjlj", "-wasm-enable-sjlj=true", "-enable-emscripten-cxx-exceptions", "-enable-emscripten-sjlj" })) return job.fail("'-mllvm {s}' is not supported", .{args[i + 1]});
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
        } else if (anyStart(arg, &with_path)) {
            // For cpp.sig.
        } else if (starts(u8, arg, "-O")) {
            const level = arg[2..];
            x.o.optimize = !eql(u8, level, "0");
            x.o.small = eql(u8, level, "s") or eql(u8, level, "z");
        } else if (eql(u8, arg, "-ffreestanding")) {
            x.freestanding = true;
            x.o.builtins = false;
        } else if (eql(u8, arg, "-fhosted")) {
            x.freestanding = false;
        } else if (eql(u8, arg, "-Wall") or eql(u8, arg, "-Wextra")) {
            // Clang's sets of warnings: cpp.sig has them.
        } else if (starts(u8, arg, "-g")) {
            try debugFlag(job, x, arg);
        } else if (any(arg, &for_reading_exact) or anyStart(arg, &for_reading)) {
            // A name behind it may be an argument of its own.
            if (eql(u8, arg, "-D") or eql(u8, arg, "-U") or eql(u8, arg, "-I")) {
                i += 1;
                if (i == args.len) return job.fail("expected a name behind {s}", .{arg});
            }
            // Which file has which is said by the last one.
            if (any(arg, &.{ "-fPIC", "-fpic", "-fPIE", "-fpie" })) x.asm_pic = true;
            if (any(arg, &.{ "-fno-PIC", "-fno-pic", "-fno-PIE", "-fno-pie" })) x.asm_pic = false;
        } else if (starts(u8, arg, "-f")) {
            try codeFlag(job, x, arg);
        } else if (starts(u8, arg, "-m")) {
            try machineFlag(job, x, arg);
        }
        // The rest is about messages, or about linking.
    }
    if (x.dep.alone) x.emit = .preprocessed;
    try debugKind(job, x);
}

/// The options of branches.sig: whether `arg` is one.
fn branchFlag(job: *Job, x: *Flags, arg: []const u8) Error!bool {
    return x.o.branches.read(job.target, arg) catch |e| switch (e) {
        error.Value => job.fail("unknown or unsupported protection in '{s}'", .{arg}),
        error.Processor => job.fail("'{s}' is not possible on {t}: the processor has nothing like it", .{ arg, job.target.cpu.arch }),
        error.Format => job.fail("'{s}': signed return addresses are supported in ELF objects only", .{arg}),
    };
}

fn codeFlag(job: *Job, x: *Flags, arg: []const u8) Error!void {
    if (try branchFlag(job, x, arg)) return;
    const name = arg[2..];
    const off = starts(u8, name, "no-");
    const base = if (off) name[3..] else name;
    const on = !off;
    const o = &x.o;
    if (eql(u8, base, "function-sections")) {
        o.function_sections = on;
    } else if (eql(u8, base, "data-sections")) {
        o.data_sections = on;
    } else if (eql(u8, base, "inline") or eql(u8, base, "inline-functions")) {
        o.inlining = on;
    } else if (eql(u8, base, "lto") or starts(u8, base, "lto=")) {
        o.lto = on;
    } else if (eql(u8, base, "vectorize") or eql(u8, base, "tree-vectorize")) {
        o.vectorize = on;
    } else if (starts(u8, base, "fp-contract=")) {
        const how = base["fp-contract=".len..];
        if (off or !any(how, &.{ "on", "off", "fast", "fast-honor-pragmas" })) return job.fail("'{s}' is not known", .{arg});
        // More than one expression is never looked at, which `fast` only allows.
        o.contract = if (eql(u8, how, "off")) .none else fuses(&x.cpu);
    } else if (on and starts(u8, base, "fp-model=")) {
        o.contract = if (eql(u8, base, "fp-model=strict")) .none else fuses(&x.cpu);
    } else if (eql(u8, base, "jump-tables")) {
        o.jump_tables = on;
    } else if (eql(u8, base, "omit-frame-pointer")) {
        o.omit_frame_pointer = on;
    } else if (eql(u8, base, "stack-protector")) {
        o.protector = if (on) .basic else .none;
    } else if (on and eql(u8, base, "stack-protector-strong")) {
        o.protector = .strong;
    } else if (on and eql(u8, base, "stack-protector-all")) {
        o.protector = .all;
    } else if (eql(u8, base, "stack-clash-protection") or eql(u8, base, "stack-check")) {
        if (on and (x.cpu.arch.isWasm() or x.cpu.arch == .avr)) return dropped(job, arg);
        o.probe = on;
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
    } else if (eql(u8, base, "wrapv") or eql(u8, base, "strict-overflow")) {
        o.wrapv = on == eql(u8, base, "wrapv");
        // The last one of them counts.
        if (o.wrapv) o.trap_overflow = false;
    } else if (eql(u8, base, "trapv")) {
        o.trap_overflow = on;
        if (on) o.wrapv = false;
    } else if (eql(u8, base, "builtin")) {
        o.builtins = on and !x.freestanding;
    } else if (off and starts(u8, base, "builtin-")) {
        o.builtins = false;
    } else if (eql(u8, base, "gnu89-inline")) {
        o.gnu_inline = on;
    } else if (eql(u8, base, "emulated-tls")) {
        o.emulated_tls = on;
    } else if (cut(u8, base, "tls-model=")) |model| {
        o.tls_model = std.meta.stringToEnum(Module.TlsModel, model) orelse return job.fail("unknown model in '{s}'", .{arg});
    } else if (try sanitize.flag(job, x, arg, base, on)) {
        // It knows.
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
    if (eql(u8, how, "dwarf64")) return job.fail("'{s}' is not supported: places in DWARF have 32 bits", .{arg});
    // What reads the older ones reads that too.
    const old = any(how, &.{ "dwarf-2", "dwarf-3" });
    if (old) try job.messages.append(job.arena, .{ .kind = .warning, .text = try std.fmt.allocPrint(job.arena, "'{s}': this compiler writes DWARF 4 instead", .{arg}) });
    if (eql(u8, how, "embed-source")) return job.fail("'{s}' is not supported", .{arg});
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
    // Those that codeviewOf in cpp.sig knows.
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
        .riscv64, .riscv32, .riscv64be, .riscv32be, .loongarch64, .loongarch32, .avr => "the linker may still move code of this processor",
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
    if (cut(u8, arg, "-mcmodel=")) |name| {
        x.o.code_model = std.meta.stringToEnum(std.lang.CodeModel, name) orelse return job.fail("unknown code model in '{s}'", .{arg});
        return;
    }
    if (try branchFlag(job, x, arg)) return;
    if (eql(u8, arg, "-mstrict-align") or eql(u8, arg, "-mno-unaligned-access")) x.o.strict_align = true;
    if (eql(u8, arg, "-mno-strict-align") or eql(u8, arg, "-munaligned-access")) x.o.strict_align = false;
    if (eql(u8, arg, "-mno-implicit-float") or eql(u8, arg, "-mimplicit-float")) {
        x.o.implicit_float = arg[2] == 'i';
        x.o.vectorize = x.o.implicit_float;
    }
    const off = starts(u8, arg, "-mno-");
    const name = if (off) arg[5..] else arg[2..];
    if (eql(u8, name, "abicalls")) x.asm_pic = !off;
    if (eql(u8, name, "big-endian") and job.target.cpu.arch.endian() == .big) return;
    for (job.target.cpu.arch.allFeaturesList(), 0..) |feature, i| {
        if (!eql(u8, feature.llvm_name orelse continue, name)) continue;
        if (off) x.cpu.features.removeFeature(@intCast(i)) else x.cpu.features.addFeature(@intCast(i));
        break;
    } else if (!anyStart(arg[2..], &without_effect_machine)) try dropped(job, arg);
    if (!off) x.cpu.features.populateDependencies(job.target.cpu.arch.allFeaturesList());
}

/// An error for a code model that would not be obeyed. After it is known where the code will be.
pub fn checkModel(job: *Job, o: *const Module.Options) Error!void {
    const model = o.code_model;
    const arch = job.target.cpu.arch;
    const what = @import("../codegen/code_model.sig").refusal(job.target, model, o.pic or o.pie) orelse if (arch.isMips() or arch.isPowerpc() or arch.isSparc() or arch == .avr or arch == .s390x) switch (model) {
        .default, .small, .medium => return,
        else => "this code model",
    } else switch (arch) {
        // Addresses are relative to the code there, everywhere.
        .riscv32, .riscv64, .riscv32be, .riscv64be => switch (model) {
            .default, .small, .medium, .medlow, .medany => return,
            else => "this code model",
        },
        .loongarch64, .loongarch32 => switch (model) {
            .default, .small, .normal, .medium => return,
            else => "this code model",
        },
        .m68k => switch (model) {
            .default, .small, .medium, .large => return,
            else => "this code model",
        },
        else => return,
    };
    return job.fail("'-mcmodel={t}': {s} is not supported", .{ model, what });
}

/// Where paths that debuggers find in the object begin.
pub fn directory(job: *Job, arena: Allocator, o: *const Module.Options) error{OutOfMemory}![]const u8 {
    if (!o.debug_lines) return "";
    return std.process.currentPathAlloc(job.io, arena) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => "",
    };
}

/// Functions may be mixed where this is the same: the machine, and what the code may count on.
pub fn packageKey(target: *const std.Target, cpu: *const std.Target.Cpu, o: *const Module.Options) opt.lto.Key {
    return keyOf(target, cpu, o.strict_align, o.trap_overflow, o.hosted);
}
pub fn keyOf(target: *const std.Target, cpu: *const std.Target.Cpu, strict_align: bool, trap_overflow: bool, hosted: bool) opt.lto.Key {
    var key: opt.lto.Key = undefined;
    const facts = [_]u8{ @intFromBool(strict_align), @intFromBool(trap_overflow), @intFromBool(hosted) };
    const parts = [_][]const u8{ @tagName(cpu.arch), std.mem.asBytes(&cpu.features.ints), @tagName(target.os.tag), @tagName(target.abi), @tagName(target.ofmt), &facts };
    for (0..2) |k| {
        var h: std.hash.XxHash64 = .init(k);
        for (parts) |p| h.update(p);
        std.mem.writeInt(u64, key[8 * k ..][0..8], h.final(), .little);
    }
    return key;
}

pub fn features(cpu: *const std.Target.Cpu) opt.select.Features {
    if (cpu.arch != .x86_64 and cpu.arch != .x86) return .{};
    return .{
        .avx = cpu.has(.x86, .avx),
        .avx2 = cpu.has(.x86, .avx2),
        .fma = cpu.has(.x86, .fma),
        .sse41 = cpu.has(.x86, .sse4_1),
        .sse42 = cpu.has(.x86, .sse4_2),
        .bmi2 = cpu.has(.x86, .bmi2),
        .popcnt = cpu.has(.x86, .popcnt),
        .lzcnt = cpu.has(.x86, .lzcnt),
        .bmi = cpu.has(.x86, .bmi),
    };
}

/// x86: what the code for vectors may use. `general`: no float and no vector registers.
pub fn vectors(cpu: *const std.Target.Cpu, general: bool) opt.x86_lower.Set {
    var s: opt.x86_lower.Set = .{};
    if (cpu.arch != .x86_64 and cpu.arch != .x86) return s;
    for (std.enums.values(opt.x86_lower.Feature)) |x| {
        const known = std.meta.stringToEnum(std.Target.x86.Feature, @tagName(x)) orelse continue;
        if (cpu.has(.x86, known)) s.add(x);
    }
    if (general) s.remove(.sse);
    return s;
}

/// `general`: no float and no vector registers.
pub fn without(f: opt.select.Features, general: bool) opt.select.Features {
    var r = f;
    if (general) {
        r.avx = false;
        r.avx2 = false;
        r.fma = false;
        r.sse41 = false;
    }
    return r;
}

// The object.

/// `path`: of the text, or null if its lines are not those of a file.
pub fn assembleTo(job: *Job, x: *const Flags, text: []const u8, path: ?[]const u8) Error!void {
    return assembleModule(job, x, text, path, null);
}
/// `after`: for the kernel, who knows the types of the program, which go into the object.
pub fn assembleModule(job: *Job, x: *const Flags, text: []const u8, path: ?[]const u8, after: ?bpf_object.After) Error!void {
    const gpa = job.gpa;
    if (x.check or x.header) return;
    if (x.asm_text.items.len != 0 and job.language.isAssembly()) {
        // The first line gets them, so that the numbers of the others stay.
        const both = try std.mem.concat(gpa, u8, &.{ x.asm_text.items, text });
        defer gpa.free(both);
        var y = x.*;
        y.asm_text = .empty;
        return assembleTo(job, &y, both, path);
    }
    const target: sig_asm.Target = .{
        .arch = archOf(job.target),
        .big = turned(job.target),
        .format = switch (job.target.ofmt) {
            .coff => .coff,
            .macho => .macho,
            else => .elf,
        },
        .release6 = mips(&x.cpu).release == 6,
        .la32r = !loong(&x.cpu).s,
        .v8plus = x.cpu.arch == .sparc and x.cpu.has(.sparc, .v9),
        .bpf = if (!x.cpu.arch.isBpf()) .kernel else if (bpf(job.target, &x.cpu).solana) |v| switch (v) {
            0 => .sbpf0,
            1 => .sbpf1,
            2 => .sbpf2,
            3 => .sbpf3,
        } else .kernel,
    };
    var diag: sig_asm.Diag = .{};
    var tables: Tables = .{ .list = x.tables };
    var more_bytes: usize = 0;
    for (x.tables) |t| more_bytes += t.len;
    const include: ?sig_asm.Include = if (x.tables.len == 0) null else .{ .context = &tables, .open = Tables.open };
    var size: usize = @max(sig_asm.memoryFor(text.len), 1 << 16) + more_bytes + more_bytes / 16;
    while (true) : (size *= 2) {
        if (size > 1 << 34) return job.fail("the assembly text is too large", .{});
        const mem = try gpa.alignedAlloc(u8, .@"16", size);
        defer gpa.free(mem);
        diag = .{};
        var out = sig_asm.assemble(text, .{ .target = target, .pic = x.asm_pic and job.language.isAssembly(), .include = include }, mem, &diag) catch |e| switch (e) {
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
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        if (after) |who| if (who.run(who.ctx, arena.allocator(), &out) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.Failed) |what| return job.fail("{s}", .{what});
        const other = if (x.split == .file) x.o.split else null;
        if (other) |dwo| {
            // Copies of the lists, no more.
            const more = try gpa.alignedAlloc(u8, .@"16", 4096 + 2 * (out.sections.len * (@sizeOf(sig_asm.Section) + 4) + out.symbols.len * @sizeOf(sig_asm.Symbol) + out.relocs.len * @sizeOf(sig_asm.Reloc)));
            defer gpa.free(more);
            var lists: sig_asm.Arena = .{ .buf = more };
            const parts = .{
                sig_asm.split.take(&out, .object, &lists) catch |e| return notSplit(job, e),
                sig_asm.split.take(&out, .dwo, &lists) catch |e| return notSplit(job, e),
            };
            try objectTo(job, x, &parts[1], target, text.len + more_bytes, dwo);
            return objectTo(job, x, &parts[0], target, text.len + more_bytes, x.output);
        }
        return objectTo(job, x, &out, target, text.len + more_bytes, x.output);
    }
}
/// `Flags.tables` for the assembler.
const Tables = struct {
    list: []const []const u8,

    fn open(ctx: *anyopaque, path: []const u8) ?[]const u8 {
        const t: *const Tables = @ptrCast(@alignCast(ctx));
        if (path.len < 3 or path[0] != '<' or path[path.len - 1] != '>') return null;
        const n = std.fmt.parseInt(usize, path[1 .. path.len - 1], 10) catch return null;
        return if (n < t.list.len) t.list[n] else null;
    }
};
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

    fn init(triple: []const u8) !Case {
        var c: Case = .{ .arena = .init(testing.allocator), .env = .init(testing.allocator), .target = undefined };
        errdefer c.deinit();
        var diags: std.sig.system.ResolveTargetDiagnostics = .none;
        const query: std.Target.Query = try .parse(.{
            .arch_os_abi = triple,
            // There is no usual one.
            .cpu_features = if (std.mem.startsWith(u8, triple, "avr-")) "atmega328p" else null,
        });
        c.target = try std.sig.system.resolveTargetQuery(testing.io, c.arena.allocator(), query, &diags);
        return c;
    }
    fn initBpf(comptime triple: []const u8, cpu: []const u8) !Case {
        var c: Case = .{ .arena = .init(testing.allocator), .env = .init(testing.allocator), .target = undefined };
        errdefer c.deinit();
        var diags: std.sig.system.ResolveTargetDiagnostics = .none;
        const query: std.Target.Query = try .parse(.{ .arch_os_abi = triple, .cpu_features = cpu });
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

/// `testCompile` for a source with an error: nothing is printed.
fn testFails(c: *Case, source: []const u8, extra: []const []const u8) !void {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const arena = c.arena.allocator();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.c", .data = source });
    const in = try std.fmt.allocPrint(arena, ".sig-cache/tmp/{s}/a.c", .{&tmp.sub_path});
    const out = try std.fmt.allocPrint(arena, ".sig-cache/tmp/{s}/out", .{&tmp.sub_path});
    var j = c.job(.c, try std.mem.concat(arena, []const u8, &.{ &.{in}, extra, &.{ "-o", out } }));
    return compile(&j);
}

/// What stands in the first message when `source` is refused.
fn testRefused(c: *Case, source: []const u8, extra: []const []const u8) ![]const u8 {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const arena = c.arena.allocator();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.c", .data = source });
    const in = try std.fmt.allocPrint(arena, ".sig-cache/tmp/{s}/a.c", .{&tmp.sub_path});
    const out = try std.fmt.allocPrint(arena, ".sig-cache/tmp/{s}/out", .{&tmp.sub_path});
    var j = c.job(.c, try std.mem.concat(arena, []const u8, &.{ &.{in}, extra, &.{ "-o", out } }));
    try testing.expectError(error.Failed, compile(&j));
    for (j.messages.items) |m| if (m.kind == .@"error") return m.text;
    return error.TestExpectedMessage;
}

/// The object or text made from `source`.
fn testCompile(c: *Case, source: []const u8, language: Language, extra: []const []const u8) ![]const u8 {
    return testCompileWith(c, source, language, extra, "");
}
fn testCompileWith(c: *Case, source: []const u8, language: Language, extra: []const []const u8, packages: []const u8) ![]const u8 {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const arena = c.arena.allocator();
    const name = if (language == .c) "a.c" else "a.S";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = source });
    const in = try std.fmt.allocPrint(arena, ".sig-cache/tmp/{s}/{s}", .{ &tmp.sub_path, name });
    const out = try std.fmt.allocPrint(arena, ".sig-cache/tmp/{s}/out", .{&tmp.sub_path});
    var j = c.job(language, try std.mem.concat(arena, []const u8, &.{ &.{in}, extra, &.{ "-o", out } }));
    j.packages = packages;
    compile(&j) catch |e| {
        for (j.messages.items) |m| std.debug.print("{s}:{d}:{d}: {t}: {s}\n", .{ m.path, m.line, m.column, m.kind, m.text });
        return e;
    };
    return tmp.dir.readFileAlloc(testing.io, "out", arena, .unlimited);
}

test "flags: for the source, for the code, and dropped" {
    var c: Case = try .init("x86_64-linux-musl");
    defer c.deinit();
    var j = c.job(.c, &.{
        "a.c",         "-target",                  "x86_64-unknown-linux-musl", "-Xclang",            "-target-cpu", "-Xclang",                "x86-64",
        "-DA=1",       "-I",                       "inc",                       "-Wa,--noexecstack", "-O2",         "-fsanitize=undefined",   "-fno-sanitize=undefined",
        "-MMD",        "-MF",                      "a.d",                       "-fwrapv",           "-mavx2",      "-frounding-math",        "-ffunction-sections",
        "-o",          "a.o",                      "-ftls-model=initial-exec",
    });
    var x: Flags = .{ .cpu = c.target.cpu };
    try command.normalize(&j, &x);
    try flags(&j, &x);
    try testing.expectEqualStrings("a.c", x.source.?);
    try testing.expectEqualStrings("a.o", x.output.?);
    try testing.expect(x.o.optimize and x.o.wrapv and x.o.function_sections and x.o.ubsan.on.empty() and !x.o.small);
    try testing.expect(x.o.tls_model.? == .@"initial-exec");
    try testing.expect(x.cpu.has(.x86, .avx2) and x.cpu.has(.x86, .avx));
    try testing.expect(x.dep.on and !x.dep.alone and !x.dep.system);
    try testing.expectEqualStrings("a.d", x.dep.path.?);
    // Those of the preprocessor and of the assembler are read behind `normalize`.
    try testing.expect(any("-DA=1", j.args) and any("inc", j.args));
    try testing.expect(!any("-Wa,--noexecstack", j.args) and !any("-MMD", j.args));
    for (j.messages.items) |m| try testing.expect(m.kind != .@"error");
}

/// `head`, elements 0 to `n` as `show` writes them, and `tail`.
fn testTable(arena: Allocator, head: []const u8, n: usize, comptime show: fn (*Io.Writer, usize) Io.Writer.Error!void, tail: []const u8) ![]const u8 {
    var w: Io.Writer.Allocating = .init(arena);
    try w.writer.writeAll(head);
    for (0..n) |i| {
        try show(&w.writer, i);
        try w.writer.writeAll(if (i % 16 == 15) ",\n" else ", ");
    }
    try w.writer.writeAll(tail);
    return w.written();
}
fn testBytes(arena: Allocator, comptime T: type, n: usize, comptime value: fn (usize) T) ![]const u8 {
    const r = try arena.alloc(T, n);
    for (r, 0..) |*x, i| x.* = value(i);
    return std.mem.sliceAsBytes(r);
}

test "tables of a million numbers" {
    const n = 1_000_000;
    const F = struct {
        fn byte(w: *Io.Writer, i: usize) Io.Writer.Error!void {
            try w.print("0x{x:0>2}", .{byteOf(i)});
        }
        fn byteOf(i: usize) u8 {
            return @truncate((i *% 2654435761) >> 7);
        }
        fn int(w: *Io.Writer, i: usize) Io.Writer.Error!void {
            try w.print("{s}{d}", .{ if (i % 3 == 0) "-" else "", i * 7 });
        }
        fn intOf(i: usize) i32 {
            const v: i32 = @intCast(i * 7);
            return if (i % 3 == 0) -v else v;
        }
        fn real(w: *Io.Writer, i: usize) Io.Writer.Error!void {
            try w.print("{s}{d}.{d:0>2}{s}", .{ if (i % 5 == 0) "-" else "", i % 1000, i % 100, if (i % 2 == 0) "f" else "" });
        }
        fn realOf(i: usize) f32 {
            const v = @as(f64, @floatFromInt((i % 1000) * 100 + i % 100)) / 100;
            const x: f32 = @floatCast(v);
            return if (i % 5 == 0) -x else x;
        }
        // No run of plain numbers: each is read and folded.
        fn cast(w: *Io.Writer, i: usize) Io.Writer.Error!void {
            try w.print("(short)({d} - 300)", .{i % 1000});
        }
        fn castOf(i: usize) i16 {
            return @as(i16, @intCast(i % 1000)) - 300;
        }
        fn three(_: usize) i32 {
            return 3;
        }
    };
    for ([_]Language{ .c, .cpp }) |language| {
        const head = if (language == .c) "" else "extern ";
        const Kind = struct { []const u8, enum { byte, int, real, cast, inside } };
        for ([_]Kind{
            .{ "const unsigned char t[] = {", .byte },
            .{ "const int t[] = {", .int },
            .{ "const float t[] = {", .real },
            .{ "const short t[] = {", .cast },
            .{ "const struct S { int n; unsigned char t[1000003]; int m; } t = { 5, {", .inside },
        }) |k| {
            var c: Case = try .init("x86_64-linux-musl");
            defer c.deinit();
            const arena = c.arena.allocator();
            const start = try std.mem.concat(arena, u8, &.{ head, k[0] });
            const made: [2][]const u8 = switch (k[1]) {
                .byte => .{ try testTable(arena, start, n, F.byte, "};"), try testBytes(arena, u8, n, F.byteOf) },
                .int => .{ try testTable(arena, start, n, F.int, "};"), try testBytes(arena, i32, n, F.intOf) },
                .real => .{ try testTable(arena, start, n, F.real, "};"), try testBytes(arena, f32, n, F.realOf) },
                .cast => .{ try testTable(arena, start, n, F.cast, "};"), try testBytes(arena, i16, n, F.castOf) },
                .inside => .{ try testTable(arena, start, n, F.byte, "}, 6 };"), try std.mem.concat(arena, u8, &.{ "\x05\x00\x00\x00", try testBytes(arena, u8, n, F.byteOf), "\x00\x00\x00\x00\x06\x00\x00\x00" }) },
            };
            const out = try testCompile(&c, made[0], language, &.{});
            try testing.expect(std.mem.find(u8, out, made[1]) != null);
            // Nothing else is of that size.
            try testing.expect(out.len < made[1].len + 10_000);
        }
    }
    {
        var c: Case = try .init("x86_64-linux-musl");
        defer c.deinit();
        const arena = c.arena.allocator();
        const out = try testCompile(&c, "int t[300000] = { [0 ... 299999] = 3 };", .c, &.{});
        try testing.expect(std.mem.find(u8, out, try testBytes(arena, i32, 300_000, F.three)) != null);
        // Without memory for each, and in no file.
        for ([_][]const u8{
            "int t[1 << 28] = { [0 ... (1 << 28) - 1] = 0 };",
            "int t[1 << 28] = { 0 };",
        }) |source| try testing.expect((try testCompile(&c, source, .c, &.{})).len < 10_000);
        // Zeros behind the values are only in the file.
        const tail = try testCompile(&c, "int t[300000] = { [1999] = 3, [299998] = 0 };", .c, &.{});
        try testing.expect(tail.len > 1_200_000 and tail.len < 1_210_000);
    }
    {
        // On a processor with the highest byte first.
        var c: Case = try .init("powerpc64-linux-musl");
        defer c.deinit();
        const arena = c.arena.allocator();
        const out = try testCompile(&c, try testTable(arena, "const int t[] = {", 2000, F.int, "};"), .c, &.{});
        const bytes = try arena.alloc(u8, 8000);
        for (0..2000) |i| std.mem.writeInt(i32, bytes[4 * i ..][0..4], F.intOf(i), .big);
        try testing.expect(std.mem.find(u8, out, bytes) != null);
    }
}

test "sanitizers of the command line" {
    const Check = opt.ubsan.Check;
    const Wanted = struct { args: []const []const u8, fails: bool = false, on: []const Check = &.{}, off: []const Check = &.{}, trap: bool = false, stop: bool = false, tsan: bool = false, counters: bool = false, guards: bool = false };
    const cases = [_]Wanted{
        .{ .args = &.{ "-fsanitize=undefined", "-fno-sanitize=function,vptr,alignment" }, .on = &.{ .null, .shift_base, .signed_integer_overflow }, .off = &.{ .alignment, .unsigned_integer_overflow } },
        .{ .args = &.{ "-fsanitize=undefined", "-fsanitize-trap=undefined" }, .on = &.{.null}, .trap = true },
        .{ .args = &.{ "-fsanitize=undefined", "-fno-sanitize-recover=all" }, .on = &.{.null}, .stop = true },
        .{ .args = &.{ "-fsanitize=undefined,unsigned-integer-overflow", "-fno-sanitize=undefined" }, .on = &.{.unsigned_integer_overflow}, .off = &.{.null} },
        .{ .args = &.{ "-fsanitize=thread", "-fsanitize=fuzzer-no-link" }, .tsan = true, .counters = true },
        .{ .args = &.{ "-fsanitize=thread,undefined", "-fno-sanitize=all" }, .off = &.{.null} },
        .{ .args = &.{"-fsanitize-coverage=trace-pc-guard,trace-cmp"}, .guards = true },
        .{ .args = &.{"-fsanitize-coverage=edge"}, .guards = true },
        .{ .args = &.{"-fsanitize-coverage=stack-depth"}, .fails = true },
        .{ .args = &.{"-fsanitize=address"}, .fails = true },
        .{ .args = &.{"-fsanitize=vptr"}, .fails = true },
        .{ .args = &.{"-fsanitize=undefinde"}, .fails = true },
        .{ .args = &.{"-fsanitize-minimal-runtime"}, .fails = true },
        .{ .args = &.{"-fno-sanitize=address"} },
    };
    for (cases) |k| {
        var c: Case = try .init("x86_64-linux-gnu");
        defer c.deinit();
        var j = c.job(.c, k.args);
        var x: Flags = .{ .cpu = c.target.cpu };
        if (k.fails) {
            try testing.expectError(error.Failed, flags(&j, &x));
            continue;
        }
        try flags(&j, &x);
        try testing.expectEqual(0, j.messages.items.len);
        for (k.on) |y| try testing.expect(x.o.ubsan.on.has(y));
        for (k.off) |y| try testing.expect(!x.o.ubsan.on.has(y));
        try testing.expectEqual(k.trap, x.o.ubsan.trap.has(.null));
        try testing.expectEqual(k.stop, x.o.ubsan.stop.has(.null));
        try testing.expectEqual(k.tsan, x.o.tsan);
        try testing.expectEqual(k.counters, x.o.coverage.counters);
        try testing.expectEqual(k.guards, x.o.coverage.guards);
    }
}

const undefined_source =
    \\struct s { int a, b; };
    \\enum e { one = 1 };
    \\extern void full(char *) __attribute__((nonnull));
    \\int sum(int a, int b) { return a + b; }
    \\int quotient(int a, int b) { return a / b; }
    \\int left(int a, int n) { return a << n; }
    \\int pick(int k) { static int t[4]; return t[k]; }
    \\int member(struct s *p) { return p->b; }
    \\_Bool truth(_Bool *p) { return *p; }
    \\int whole(double d) { return (int)d; }
    \\int opposite(int a) { return -a; }
    \\int *next(int *p, long n) { return p + n; }
    \\int array(int n) { char v[n]; return sizeof v; }
    \\void never(void) { __builtin_unreachable(); }
    \\void give(char *p) { full(p); }
    \\int zeros(unsigned x) { return __builtin_clz(x); }
    \\__attribute__((no_sanitize("signed-integer-overflow"))) int plain(int a, int b) { return a * b; }
    \\
;
test "C to text: reports of what is undefined" {
    for ([_][]const u8{ "x86_64-linux-musl", "aarch64-macos-none", "arm-linux-musleabihf", "s390x-linux-musl" }) |triple| for ([_][]const u8{ "-O0", "-O2" }) |level| {
        var c: Case = try .init(triple);
        defer c.deinit();
        const text = try testCompile(&c, undefined_source, .c, &.{ level, "-S", "-fsanitize=undefined" });
        for ([_][]const u8{
            "add_overflow",       "divrem_overflow", "shift_out_of_bounds",    "out_of_bounds",       "type_mismatch_v1", "load_invalid_value", "float_cast_overflow", "negate_overflow",
            "pointer_overflow",   "vla_bound_not_positive", "builtin_unreachable", "nonnull_arg", "invalid_builtin",
        }) |name| {
            const full = try std.fmt.allocPrint(c.arena.allocator(), "__ubsan_handle_{s}", .{name});
            testing.expect(std.mem.find(u8, text, full) != null) catch |e| {
                std.debug.print("{s} {s}: no {s}\n", .{ triple, level, name });
                return e;
            };
        }
        try testing.expect(std.mem.find(u8, text, "mul_overflow") == null and std.mem.find(u8, text, "_abort") == null);
        const stops = try testCompile(&c, undefined_source, .c, &.{ level, "-S", "-fsanitize=undefined", "-fno-sanitize-recover=all" });
        try testing.expect(std.mem.find(u8, stops, "__ubsan_handle_add_overflow_abort") != null);
        const traps = try testCompile(&c, undefined_source, .c, &.{ level, "-S", "-fsanitize=undefined", "-fsanitize-trap=undefined" });
        try testing.expect(std.mem.find(u8, traps, "__ubsan") == null);
    };
}
test "C to text: null for functions of the C library" {
    const has = struct {
        fn reports(source: []const u8, flag: []const u8) !bool {
            var c: Case = try .init("x86_64-linux-musl");
            defer c.deinit();
            const all = try std.fmt.allocPrint(c.arena.allocator(), "typedef __SIZE_TYPE__ n; extern void *memcpy(void *, const void *, n); extern void *memset(void *, int, n); extern n strlen(const char *);\nchar b[80];\n{s}\n", .{source});
            return std.mem.find(u8, try testCompile(&c, all, .c, &.{ "-O0", "-S", "-fsanitize=undefined", flag }), "nonnull_arg") != null;
        }
    }.reports;
    const none = "-fno-omit-frame-pointer";
    try testing.expect(try has("void f(char *p) { memcpy(p, b, 8); }", none));
    try testing.expect(try has("void f(char *p) { memcpy(b, p, 80); }", none));
    try testing.expect(try has("void f(char *p, n k) { memcpy(b, p, k); }", none));
    try testing.expect(try has("void f(char *p) { memset(p, 0, 8); }", none));
    try testing.expect(try has("n f(char *p) { return strlen(p); }", none));
    try testing.expect(try has("void f(char *p) { __builtin_memcpy(p, b, 80); }", none));
    // What has no bytes, what is there, another function, and other meanings of the names.
    try testing.expect(!try has("void f(char *p) { memcpy(p, b, 0); }", none));
    try testing.expect(!try has("char d[80]; void f(void) { memcpy(d, b, 8); memcpy(d, b, 80); }", none));
    try testing.expect(!try has("n f(char *p) { return strlen(p); }", "-fno-builtin"));
    try testing.expect(!try has("n strlen(const char *p) { return 0; } n f(char *p) { return strlen(p); }", none));
}
test "C to an object: sanitizers and coverage" {
    const source = "extern void *memcpy(void *, const void *, unsigned long); extern int out(int); int g; struct s { char c[40]; };\nint f(int *p, struct s *a, struct s *b) { *a = *b; memcpy(p, a, 8); if (*p == 7) g++; __atomic_fetch_add(&g, 1, 5); switch (*p) { case 1: return out(3); case 9: return 2; } return *p; }\n__attribute__((no_sanitize(\"thread\", \"coverage\"))) int h(int *p) { return *p; }\n";
    inline for (.{ "x86_64-linux-gnu", "aarch64-linux-gnu", "x86_64-macos-none", "aarch64-macos-none", "riscv64-linux-gnu", "loongarch64-linux-gnu" }) |triple| for ([_][]const u8{ "-O0", "-O2" }) |level| {
        var c: Case = try .init(triple);
        defer c.deinit();
        const threads = try testCompile(&c, source, .c, &.{ level, "-S", "-fsanitize=thread" });
        for ([_][]const u8{ "__tsan_init", "__tsan_func_entry", "__tsan_func_exit", "__tsan_unaligned_read4", "__tsan_atomic32_fetch_add" }) |x| try testing.expect(std.mem.find(u8, threads, x) != null);
        _ = try testCompile(&c, source, .c, &.{ level, "-c", "-fsanitize=thread,undefined" });
        const fuzz = try testCompile(&c, source, .c, &.{ level, "-S", "-fsanitize=fuzzer-no-link" });
        try testing.expect(std.mem.find(u8, fuzz, "__sancov_cntrs") != null and std.mem.find(u8, fuzz, "__sancov_pcs1") != null);
        _ = try testCompile(&c, source, .c, &.{ level, "-c", "-fsanitize=fuzzer-no-link" });
        const guard = try testCompile(&c, source, .c, &.{ level, "-S", "-fsanitize-coverage=trace-pc-guard,trace-cmp" });
        for ([_][]const u8{ "__sanitizer_cov_trace_pc_guard_init", "__sancov_guards", "__sanitizer_cov_trace_const_cmp4", "__sanitizer_cov_trace_switch" }) |x| try testing.expect(std.mem.find(u8, guard, x) != null);
        _ = try testCompile(&c, source, .c, &.{ level, "-c", "-fsanitize-coverage=trace-pc-guard,trace-cmp" });
    };
}

test "code models of x86-64 and ARM64" {
    const Row = struct { []const u8, []const u8, ?[]const u8 };
    inline for ([_]Row{
        .{ "x86_64-linux-musl", "-mcmodel=large", "callq *%r10" },
        .{ "x86_64-linux-musl", "-mcmodel=medium", "movabsq $counter, %" },
        .{ "x86_64-linux-musl", "-mcmodel=kernel", "counter(%rip)" },
        .{ "x86_64-linux-musl", "-mcmodel=tiny", null },
        .{ "x86_64-windows-gnu", "-mcmodel=large", null },
        .{ "aarch64-linux-musl", "-mcmodel=large", "#:abs_g3:counter" },
        .{ "aarch64-linux-musl", "-mcmodel=tiny", "\tadr x" },
        .{ "aarch64-linux-musl", "-mcmodel=kernel", null },
    }) |row| {
        var c: Case = try .init(row[0]);
        defer c.deinit();
        if (testCompile(&c, "extern int other(int);\nint counter;\nint f(int n) { counter += n; return other(n) + 1; }\n", .c, &.{ "-S", "-O1", "-fno-pic", row[1] })) |text| {
            try testing.expect(row[2] != null and std.mem.indexOf(u8, text, row[2] orelse "") != null);
        } else |err| {
            try testing.expect(row[2] == null);
            try testing.expectEqual(error.Failed, err);
        }
    }
}

test "flags: what would be missing is refused" {
    var c: Case = try .init("aarch64-linux-gnu");
    defer c.deinit();
    for ([_][]const u8{ "-fopenmp", "-fsanitize=address", "-emit-llvm", "-fsanitize=safe-stack", "-fsanitize=shadow-call-stack", "-fcf-protection=full", "-mbranch-protection=gcs" }) |flag| {
        var j = c.job(.c, &.{ "a.c", flag });
        try testing.expectError(error.Failed, compile(&j));
        if (j.messages.items.len != 1) for (j.messages.items) |m| std.debug.print("{s}: {s}\n", .{ flag, m.text });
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

test "stack protector: which functions, and where the value is" {
    const source =
        \\extern void fill(void *);
        \\int text(void) { char b[16]; fill(b); return b[3]; }
        \\int numbers(int n) { int b[2]; b[n] = n; return b[n - 1]; }
        \\int given(void) { int x; fill(&x); return x; }
        \\int none(int a, int b) { return a * b; }
        \\__attribute__((no_stack_protector)) int not(void) { char b[16]; fill(b); return b[3]; }
        \\
    ;
    inline for (.{
        .{ "x86_64-linux-gnu", "%fs:40", "__stack_chk_fail" },
        .{ "x86-linux-gnu", "%gs:20", "__stack_chk_fail" },
        .{ "aarch64-linux-gnu", "__stack_chk_guard", "__stack_chk_fail" },
        .{ "aarch64-linux-android", "tpidr_el0", "__stack_chk_fail" },
        .{ "arm-linux-gnueabihf", "__stack_chk_guard", "__stack_chk_fail" },
        .{ "riscv64-linux-musl", "__stack_chk_guard", "__stack_chk_fail" },
        .{ "loongarch64-linux-musl", "__stack_chk_guard", "__stack_chk_fail" },
        .{ "mips-linux-musl", "__stack_chk_guard", "__stack_chk_fail" },
        .{ "powerpc-linux-musl", "-28680(2)", "__stack_chk_fail" },
        .{ "powerpc64le-linux-musl", "-28688(13)", "__stack_chk_fail" },
        .{ "s390x-linux-musl", "40(%r2)", "__stack_chk_fail" },
        .{ "sparc64-linux-gnu", "[%g7+40]", "__stack_chk_fail" },
        .{ "m68k-linux-musl", "__stack_chk_guard", "__stack_chk_fail" },
        .{ "wasm32-wasi-musl", "__stack_chk_guard", "__stack_chk_fail" },
        .{ "x86_64-windows-msvc", "__security_cookie", "__security_check_cookie" },
        .{ "x86-windows-msvc", "___security_cookie", "@__security_check_cookie@4" },
        .{ "aarch64-windows-msvc", "__security_cookie", "__security_check_cookie" },
        .{ "x86_64-windows-gnu", "__stack_chk_guard", "__stack_chk_fail" },
        .{ "x86_64-openbsd", "__guard_local", "__stack_smash_handler" },
        .{ "aarch64-macos-none", "___stack_chk_guard", "___stack_chk_fail" },
    }) |t| for ([_][]const u8{ "-O0", "-O2" }) |level| {
        var c: Case = try .init(t[0]);
        defer c.deinit();
        const off = try testCompile(&c, source, .c, &.{ level, "-S", "-fno-stack-protector" });
        try testing.expect(std.mem.find(u8, off, t[1]) == null and std.mem.find(u8, off, t[2]) == null);
        const strong = try testCompile(&c, source, .c, &.{ level, "-S", "-fstack-protector-strong" });
        const basic = try testCompile(&c, source, .c, &.{ level, "-S", "-fstack-protector" });
        const every = try testCompile(&c, source, .c, &.{ level, "-S", "-fstack-protector-all" });
        // One call for each function that has the value.
        try testing.expect(std.mem.find(u8, basic, t[1]) != null and std.mem.find(u8, basic, t[2]) != null);
        try testing.expect(std.mem.count(u8, basic, t[2]) < std.mem.count(u8, strong, t[2]));
        try testing.expect(std.mem.count(u8, strong, t[2]) < std.mem.count(u8, every, t[2]));
        _ = try testCompile(&c, source, .c, &.{ level, "-c", if (c.target.os.tag == .windows) "-fno-pic" else "-fPIC", "-fstack-protector-strong" });
    };
}

test {
    _ = @import("branches.sig");
    _ = @import("canary.sig");
    _ = @import("cpp_modules.sig");
}

test "targets of indirect branches are marked, and return addresses signed" {
    const source =
        \\typedef int jmp_buf[64];
        \\extern int setjmp(jmp_buf);
        \\extern int fill(void *);
        \\int leaf(int a) { return a * 3; }
        \\int again(jmp_buf b) { if (setjmp(b)) return 1; return fill(b); }
        \\void *whose(void) { return __builtin_return_address(0); }
        \\
    ;
    inline for (.{
        // The instruction in words of the text, how often, and the property.
        .{ "x86_64-linux-gnu", "-fcf-protection", "\tendbr64\n", 5, "\t.long 0xc0000002\n\t.long 4\n\t.long 3\n" },
        .{ "x86-linux-gnu", "-fcf-protection=branch", "\t.byte 0xf3, 0x0f, 0x1e, 0xfb\n", 5, "\t.long 0xc0000002\n\t.long 4\n\t.long 1\n" },
        .{ "x86_64-windows-gnu", "-fcf-protection=full", "\tendbr64\n", 5, "" },
        .{ "aarch64-linux-gnu", "-mbranch-protection=bti", "\t.inst 0xd503245f\n", 3, "\t.long 0xc0000000\n\t.long 4\n\t.long 1\n" },
        .{ "aarch64-linux-gnu", "-mbranch-protection=standard", "\t.inst 0xd503233f\n\t.cfi_negate_ra_state\n", 2, "\t.long 0xc0000000\n\t.long 4\n\t.long 3\n" },
        .{ "aarch64-linux-gnu", "-mbranch-protection=pac-ret+b-key", "\t.inst 0xd503237f\n\t.cfi_negate_ra_state\n", 2, "\t.long 0xc0000000\n\t.long 4\n\t.long 2\n" },
        .{ "aarch64-windows-gnu", "-mbranch-protection=bti", "\t.inst 0xd503245f\n\t.seh_nop\n", 3, "" },
        .{ "aarch64-macos-none", "-mbranch-protection=bti", "\t.inst 0xd503249f\n", 2, "" },
    }) |t| for ([_][]const u8{ "-O0", "-O2" }) |level| {
        var c: Case = try .init(t[0]);
        defer c.deinit();
        const off = try testCompile(&c, source, .c, &.{ level, "-S" });
        try testing.expectEqual(0, std.mem.count(u8, off, t[2]));
        try testing.expect(std.mem.find(u8, off, "gnu.property") == null);
        const on = try testCompile(&c, source, .c, &.{ level, "-S", t[1] });
        // One for each function that stores its return address; the calls of a function that calls setjmp are all followed by one.
        try testing.expectEqual(t[3], std.mem.count(u8, on, t[2]));
        try testing.expect(std.mem.find(u8, on, t[4]) != null);
        _ = try testCompile(&c, source, .c, &.{ level, "-c", t[1] });
    };
}

test "stack protector: the size that counts, and alloca" {
    const source =
        \\extern void fill(void *);
        \\#if __SSP__ != 1
        \\#error
        \\#endif
        \\int text(void) { char b[6]; fill(b); return b[3]; }
        \\
    ;
    var c: Case = try .init("x86_64-linux-gnu");
    defer c.deinit();
    const no = try testCompile(&c, source, .c, &.{ "-S", "-fstack-protector" });
    try testing.expect(std.mem.find(u8, no, "__stack_chk_fail") == null);
    const yes = try testCompile(&c, source, .c, &.{ "-S", "-fstack-protector", "--param", "ssp-buffer-size=4" });
    try testing.expect(std.mem.find(u8, yes, "__stack_chk_fail") != null);
    inline for (.{ "x86_64-linux-gnu", "riscv64-linux-musl", "powerpc64le-linux-musl", "s390x-linux-musl" }) |triple| {
        var d: Case = try .init(triple);
        defer d.deinit();
        const text = try testCompile(&d, "extern void fill(void *);\nvoid f(int n) { fill(__builtin_alloca(n)); }\n", .c, &.{ "-O2", "-S", "-fstack-protector" });
        try testing.expect(std.mem.find(u8, text, "__stack_chk_fail") != null);
    }
}

test "large frames and alloca touch every page, if asked" {
    const source =
        \\extern void fill(void *);
        \\void middle(void) { char b[9000]; fill(b); }
        \\void large(void) { char b[70000]; fill(b); }
        \\void open(int n) { fill(__builtin_alloca(n)); }
        \\
    ;
    inline for (all_elf) |triple| {
        var sizes: [2]usize = undefined;
        for (&sizes, [_][]const []const u8{ &.{ "-O2", "-c" }, &.{ "-O2", "-c", "-fstack-clash-protection" } }) |*size, args| {
            var c: Case = try .init(triple);
            defer c.deinit();
            size.* = (try testCompile(&c, source, .c, args)).len;
        }
        // x86 always does it.
        if (std.mem.startsWith(u8, triple, "x86-")) try testing.expect(sizes[1] == sizes[0]) else try testing.expect(sizes[1] > sizes[0]);
    }
}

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
        .{ "powerpc64-linux-gnu", "\x7fELF\x02\x02" },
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
const more_elf = .{ "loongarch32-linux-gnu", "loongarch32-linux-gnusf", "mips-linux-musl", "mipsel-linux-musl", "mips64-linux-musl", "mips64el-linux-musl", "powerpc-linux-musl", "powerpc64-linux-musl", "powerpc64le-linux-musl", "s390x-linux-musl", "sparc64-linux-gnu", "sparc-linux-gnu", "sparc-freestanding-none", "m68k-linux-musl", "aarch64_be-linux-musl", "armeb-linux-musleabihf", "armeb-linux-musleabi", "thumbeb-linux-musleabihf", "riscv64be-linux-musl", "riscv32be-linux-musl", "riscv64be-freestanding-none", "riscv32be-freestanding-none" };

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
    \\
;
const avr_source = small_source ++
    \\unsigned char status(void) { unsigned char r; __asm__ __volatile__("in %0, %1\n\tcli" : "=r"(r) : "I"(0x3f) : "memory"); return r; }
    \\
;
const debug_source =
    \\typedef struct node { struct node *next; unsigned kind : 3, rest : 5; union { int i; const char *s; }; } node;
    \\enum color { red, green = 7, blue = -2 };
    \\extern enum color last; enum color last = green;
    \\static int table[3] = { 1, 2, 3 };
    \\__attribute__((noinline)) static int sum(const node *list, int limit) {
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
        const object = try testCompile(&c, avr_source, .c, args);
        // EM_AVR, and avr5 among the flags.
        try testing.expectEqual(83, object[18]);
        try testing.expectEqual(5, object[36]);
    }
    var c: Case = try .init("avr-freestanding-none");
    defer c.deinit();
    const text = try testCompile(&c, avr_source, .c, &.{ "-O2", "-S" });
    for ([_][]const u8{ "gs(twice)", "\tcall more\n", "\tcall __mulsf3\n", "\t.word hidden\n" }) |x| try testing.expect(std.mem.find(u8, text, x) != null);
}
const bpf_source =
    \\typedef unsigned char u8;
    \\typedef unsigned int u32;
    \\typedef unsigned long long u64;
    \\struct pair { u32 a; short b; };
    \\struct wide { u64 v[3]; };
    \\struct bits { u32 a : 3, b : 13; long long c : 20; };
    \\static const u32 table[] = { 3, 1, 4, 1, 5 };
    \\static __attribute__((noinline)) struct pair turn(struct pair p) { struct pair t = { (u32)p.b, (short)p.a }; return t; }
    \\static __attribute__((noinline)) u64 many(u64 a, u32 b, short c, u8 d, u64 e, u64 f, int g, struct pair p) { return a + b * c - d + (e ^ f) + g + p.a; }
    \\static __attribute__((noinline)) void fill(struct wide *w, struct wide from) { for (int i = 0; i < 3; i++) w->v[i] += from.v[2 - i]; }
    \\static __attribute__((noinline)) int pick(struct bits *b, u32 x) {
    \\    switch (x) {
    \\        case 0: b->a = 5; return b->b;
    \\        case 1: return b->c;
    \\        case 2: b->c = x; break;
    \\        case 3 ... 5: return x * 7;
    \\        default: return x / 10 + x % 7;
    \\    }
    \\    return b->a;
    \\}
    \\static __attribute__((noinline)) u64 all(u64 a, u32 n) {
    \\    struct pair p = turn((struct pair){ n, 2 });
    \\    struct wide w = { { a, n, 1 } };
    \\    struct bits b = { 1, 2, 3 };
    \\    fill(&w, w);
    \\    __sync_fetch_and_add(&w.v[1], a);
    \\    return many(a, n, p.b, p.a, w.v[0], w.v[1], pick(&b, n), p) + table[n % 5] + __builtin_bswap32(n);
    \\}
    \\
;
test "C to an object: every version of BPF for Solana" {
    const source = bpf_source ++
        \\extern void sol_log_(const char *, u64);
        \\double half(double x, long double y) { return x / 3 + (double)y; }
        \\unsigned __int128 big(unsigned __int128 a, unsigned __int128 b) { return a * b; }
        \\int (*const through)(struct bits *, u32) = pick;
        \\u64 entrypoint(const u8 *input) {
        \\    char text[600];
        \\    __builtin_memset(text, 1, sizeof text);
        \\    sol_log_("hello", 5);
        \\    sol_log_(text, sizeof text);
        \\    u64 r;
        \\    __asm__("%0 = %1\n\t%0 += 7" : "=r"(r) : "r"(input[3]));
        \\    if (r == 9) __builtin_trap();
        \\    return all(input[0], input[1]) + r;
        \\}
        \\
    ;
    for ([_][]const u8{ "sbpfv0", "sbpfv1", "sbpfv2", "sbpfv3" }, 0..) |cpu, version| {
        for ([_][]const u8{ "-O0", "-O2" }) |level| {
            var c: Case = try .initBpf("bpfel-solana", cpu);
            defer c.deinit();
            const object = try testCompile(&c, source, .c, &.{ level, "-c", "-g" });
            // EM_BPF, and the version among the flags.
            try testing.expectEqual(247, object[18]);
            try testing.expectEqual(version, object[48]);
            const text = try testCompile(&c, source, .c, &.{ level, "-S" });
            for ([_][]const u8{ "\tcall sol_log_\n", "\tcall __divdf3\n", "\t.globl entrypoint\n" }) |x| try testing.expect(std.mem.find(u8, text, x) != null);
        }
    }
    var c: Case = try .initBpf("bpfel-solana", "sbpfv0");
    defer c.deinit();
    for ([_][2][]const u8{
        .{ "int f(int n, ...) { return n; }\n", "variable arguments" },
        .{ "int g(char *); int f(int n) { char a[n]; return g(a); }\n", "variable length" },
        .{ "__thread int x; int f(void) { return x; }\n", "thread-local" },
        .{ "__attribute__((constructor)) void f(void) {}\n", "constructor" },
        .{ "void *f(void) { return __builtin_return_address(0); }\n", "return address" },
    }) |x| try testing.expect(std.mem.find(u8, try testRefused(&c, x[0], &.{ "-O2", "-c" }), x[1]) != null);
}
const kernel_source = bpf_source ++
    \\#define SEC(name) __attribute__((section(name), used))
    \\#define __uint(name, val) int (*name)[val]
    \\#define __type(name, val) __typeof__(val) *name
    \\struct value { u64 count; struct value *next; struct far_away *there; };
    \\struct { __uint(type, 1); __uint(max_entries, 16); __type(key, u32); __type(value, struct value); } counts SEC(".maps");
    \\static void *(*const bpf_map_lookup_elem)(void *map, const void *key) = (void *)1;
    \\static long (*bpf_map_update_elem)(void *map, const void *key, const void *value, u64 flags) = (void *)2;
    \\static u64 (*const bpf_ktime_get_ns)(void) = (void *)5;
    \\static long (*const bpf_loop)(u32 n, void *f, void *ctx, u64 flags) = (void *)181;
    \\extern int kernel_function(struct value *v, int) __attribute__((section(".ksyms"), weak));
    \\extern u32 LINUX_KERNEL_VERSION __attribute__((section(".kconfig")));
    \\enum color { red, green = 7 };
    \\const volatile enum color wanted = green;
    \\u64 seen;
    \\static long step(u32 i, void *ctx) { *(u64 *)ctx += i; return 0; }
    \\__attribute__((noinline)) int shared(u64 x) { if (x == 77) __builtin_trap(); return (int)x; }
    \\int count(void *ctx) SEC("xdp");
    \\int count(void *ctx) {
    \\    u32 key = 0;
    \\    u64 sum = 0;
    \\    struct value fresh;
    \\    __builtin_memset(&fresh, 0, sizeof fresh);
    \\    struct value *v = bpf_map_lookup_elem(&counts, &key);
    \\    if (!v) return (int)bpf_map_update_elem(&counts, &key, &fresh, 0);
    \\    __sync_fetch_and_add(&v->count, 1);
    \\    bpf_loop(4, step, &sum, 0);
    \\    seen += bpf_ktime_get_ns() + sum;
    \\    if (LINUX_KERNEL_VERSION > 10 && kernel_function) seen += kernel_function(v, 3);
    \\    if (wanted == green) return shared(seen);
    \\    return __builtin_memcmp(&fresh, v, 8) + (int)all(seen, key);
    \\}
    \\char license[] SEC("license") = "GPL";
    \\
;
test "C to an object: every version of BPF for Linux" {
    inline for (.{ "bpfel-freestanding-none", "bpfeb-freestanding-none" }) |triple| {
        for ([_][]const u8{ "v1", "v2", "v3", "v4" }) |cpu| {
            for ([_][]const u8{ "-O0", "-O2" }) |level| {
                errdefer std.debug.print("{s} {s} {s}\n", .{ triple, cpu, level });
                var c: Case = try .initBpf(triple, cpu);
                defer c.deinit();
                const object = try testCompile(&c, kernel_source, .c, &.{ level, "-c", "-g", "-ffunction-sections" });
                const magic = if (c.target.cpu.arch == .bpfeb) "\xeb\x9f\x01\x00" else "\x9f\xeb\x01\x00";
                // The types, and which function has which.
                try testing.expectEqual(2, std.mem.count(u8, object, magic));
                for ([_][]const u8{ "\x00counts\x00", "\x00max_entries\x00", "\x00.maps\x00", "\x00.ksyms\x00", "\x00.kconfig\x00", "\x00far_away\x00", "\x00green\x00", "\x00unsigned int\x00", "\x00bpf_throw\x00", "\x00license\x00" }) |x| {
                    if (std.mem.find(u8, object, x) != null) continue;
                    std.debug.print("{s} {s} {s}: no {s}\n", .{ triple, cpu, level, x[1 .. x.len - 1] });
                    return error.TestUnexpectedResult;
                }
                const text = try testCompile(&c, kernel_source, .c, &.{ level, "-S" });
                try testing.expect(std.mem.find(u8, text, "\t.section xdp,") != null);
                // Only a call by number, never through a register.
                const by_register: u8 = 0x8d;
                var lines = std.mem.splitScalar(u8, text, '\n');
                while (lines.next()) |line| if (cut(u8, line, "\t.quad 0x")) |x| if (x.len == 16) {
                    const w = try std.fmt.parseInt(u64, x, 16);
                    try testing.expect(@as(u8, @truncate(if (c.target.cpu.arch == .bpfeb) w >> 56 else w)) != by_register);
                };
            }
        }
    }
}
test "C for Linux' eBPF: what is refused" {
    var c: Case = try .initBpf("bpfel-freestanding-none", "v3");
    defer c.deinit();
    const program = "int f(void *c) __attribute__((section(\"xdp\"))); ";
    for ([_][2][]const u8{
        .{ "double g(double x) { return x / 3; }\n", "__divdf3" },
        .{ "struct big { char x[4000]; }; void g(struct big *a, struct big *b) { *a = *b; }\n", "4000 bytes" },
        .{ "static int x; int *y = &x;\n", "only code can have addresses" },
        .{ program ++ "__attribute__((noinline)) int f(void *c) { return 0; } int g(void *c) { return f(c); }\n", "is a program" },
        .{ "extern int x; int g(void) { return x; }\n", ".ksyms" },
        .{ "int g(int (*f)(int)) { return f(3); }\n", "through a pointer" },
        .{ "static struct { int *a; } m __attribute__((section(\".maps\"), used)); void *g(void) { return &m; }\n", "static" },
        .{ "struct s { int a; } __attribute__((preserve_access_index)); int g(struct s *p) { return p->a; }\n", "preserve_access_index" },
        .{ "#pragma clang attribute push(__attribute__((preserve_access_index)), apply_to = record)\nint g;\n", "BPF_NO_PRESERVE_ACCESS_INDEX" },
        .{ "__attribute__((noinline)) unsigned __int128 g(unsigned long long a) { return (unsigned __int128)a << 9; }\nint h(void) { return (int)(g(5) >> 70); }\n", "64 bits" },
    }) |x| {
        const text = try testRefused(&c, x[0], &.{ "-O2", "-c" });
        if (std.mem.find(u8, text, x[1]) != null) continue;
        std.debug.print("expected '{s}': {s}\n", .{ x[1], text });
        return error.TestUnexpectedResult;
    }
}
test "C for Linux' eBPF: sections, maps and types" {
    var c: Case = try .initBpf("bpfel-freestanding-none", "v3");
    defer c.deinit();
    const source =
        \\#define SEC(name) __attribute__((section(name), used))
        \\struct inner { int fresh_field : 3, : 5, second_field : 7; union { long of_union; char also[4]; }; };
        \\struct outer { struct inner *there; struct inner here; struct only_declared *far; _Bool flag; double real; };
        \\struct { int (*type)[2]; struct outer *value; } a_map SEC(".maps");
        \\const volatile int wanted; int zeros[4] SEC(".data.own");
        \\extern const void of_kernel __attribute__((section(".ksyms")));
        \\__attribute__((noinline)) int helper(struct outer *named, int) { return named->flag; }
        \\SEC("socket") int program(void *ctx) { struct outer o = {}; char big[100], other[100]; __builtin_memset(big, 3, 100); __builtin_memcpy(other, big, 100); return helper(&o, wanted) + zeros[1] + other[7] + (int)(long)&of_kernel; }
        \\
    ;
    for ([_][]const u8{ "-O0", "-O2" }) |level| {
        const object = try testCompile(&c, source, .c, &.{ level, "-c" });
        for ([_][]const u8{ "a_map", "inner", "outer", "fresh_field", "second_field", "of_union", "only_declared", "_Bool", "double", "named", "arg1", "wanted", ".rodata", ".data.own", "of_kernel" }) |x| {
            if (std.mem.find(u8, object, try std.mem.concat(c.arena.allocator(), u8, &.{ "\x00", x, "\x00" })) != null) continue;
            std.debug.print("{s}: no {s}\n", .{ level, x });
            return error.TestUnexpectedResult;
        }
        const text = try testCompile(&c, source, .c, &.{ level, "-S" });
        for ([_][]const u8{ "\t.section .maps,\"aw\",@progbits\n", "\t.section .rodata,\"a\",@progbits\n", "\t.section .data.own,\"aw\",@progbits\n" }) |x| try testing.expect(std.mem.find(u8, text, x) != null);
        try testing.expect(std.mem.find(u8, text, "memcpy") == null and std.mem.find(u8, text, "memset") == null);
    }
    try testing.expect(std.mem.find(u8, try testRefused(&c, "int more(void *, void *, unsigned long); int f(void *a, void *b, unsigned long n) { return __builtin_memcmp(a, b, n); }\n", &.{ "-O2", "-c" }), "constant") != null);
}

test "C for SPARC V8, which has locks for what threads share" {
    const source =
        \\int add(int *p, int v) { return __atomic_fetch_add(p, v, 5); }
        \\_Bool swap(char *p, char *e, char v) { return __atomic_compare_exchange_n(p, e, v, 0, 5, 5); }
        \\void put(short *p, short v) { __atomic_store_n(p, v, 5); }
        \\long long both(long long *p) { return __atomic_load_n(p, 5); }
        \\int free4(void) { return __atomic_is_lock_free(4, 0); }
        \\
    ;
    for ([_][]const u8{ "-O0", "-O2" }) |level| {
        errdefer std.debug.print("{s}\n", .{level});
        var c: Case = try .initBpf("sparc-linux-musl", "v8");
        defer c.deinit();
        const text = try testCompile(&c, source, .c, &.{ level, "-S" });
        for ([_][]const u8{ "__atomic_fetch_add_4", "__atomic_compare_exchange_1", "__atomic_store_2", "__atomic_load_8" }) |x| try testing.expect(std.mem.find(u8, text, x) != null);
        _ = try testCompile(&c, source, .c, &.{ level, "-c" });
    }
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

test "long double on M68k is that of the 68881" {
    const source =
        \\typedef long double L;
        \\L k = -1.5L; char size[sizeof(L) == 12 ? 1 : -1]; L other(int, L);
        \\L f(L a, L b) { return a * b + other(1, a) / 3; }
        \\int less(L a, L b) { return a < b; } int same(L a, L b) { return a == b; }
        \\unsigned long long big(L a) { return (unsigned long long)a; } int cut(L a) { return (int)a; }
        \\L of(unsigned long long a, double b) { return (L)a - b; } float narrow(L a) { return -a; }
        \\_Complex long double times(_Complex long double a, _Complex long double b) { return a * b; }
        \\
    ;
    for ([_][]const u8{ "-O0", "-O2" }) |level| {
        var c: Case = try .init("m68k-linux-musl");
        defer c.deinit();
        const text = try testCompile(&c, source, .c, &.{ level, "-S" });
        for ([_][]const u8{ "\tfmul.x (%a1), %fp0\n", "\tfdiv.x (%a1), %fp0\n", "\tfsolt %d0\n", "\tfseq %d0\n", "\tfintrz.x (%a1), %fp0\n", "\tfmove.x (%a0), %fp0\n", "__mulxc3" }) |x|
            try testing.expect(std.mem.find(u8, text, x) != null);
        // The exponent, 16 bits of nothing, the digits.
        try testing.expect(std.mem.find(u8, text, "0xbfff0000c0000000") != null);
        const object = try testCompile(&c, source, .c, &.{ level, "-c" });
        try testing.expect(std.mem.startsWith(u8, object, "\x7fELF\x01\x02"));
    }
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
        // As in musl. Six registers and one more operand: that is on the stack.
        .{ "x86-linux-musl", "int f(int n, int a, int b, int c, int d, int e, int g) { int r; __asm__ __volatile__(\"pushl %7 ; push %%ebp ; mov 4(%%esp),%%ebp ; int $128 ; pop %%ebp ; add $4,%%esp\" : \"=a\"(r) : \"a\"(n), \"b\"(a), \"c\"(b), \"d\"(c), \"S\"(d), \"D\"(e), \"g\"(g) : \"memory\"); return r; }\n" },
        // The frame pointer for the sixth argument, and registers of MMX.
        .{ "x86-linux-gnu", "int f(int n, int a, int b, int c, int d, int e, int g) { int r; register int p __asm__(\"ebp\") = g; __asm__ __volatile__(\"int $128\" : \"=a\"(r) : \"a\"(n), \"b\"(a), \"c\"(b), \"d\"(c), \"S\"(d), \"D\"(e), \"r\"(p) : \"memory\"); return r; }\n" },
        .{ "x86-linux-gnu", "int f(int a) { __asm__ __volatile__(\"xorl %%ebp, %%ebp\" : \"+a\"(a) : : \"ebp\"); return a; }\n" },
        .{ "x86-linux-gnu", "typedef int v __attribute__((vector_size(8))); void f(v *a, v *b) { v x = *a; __asm__(\"paddd %1, %0\" : \"+y\"(x) : \"y\"(*b) : \"mm0\"); __asm__(\"emms\" : : : \"mm0\", \"mm1\"); *a = x; }\n" },
        .{ "x86_64-linux-gnu", "typedef int v __attribute__((vector_size(8))); void f(v *a, v *b) { v x = *a; __asm__(\"paddd %1, %0\" : \"+y\"(x) : \"y\"(*b)); *a = x; }\n" },
        .{ "x86_64-linux-gnu", "typedef _Complex float c __attribute__((__mode__(__TC__))); typedef float q __attribute__((mode(TF))); q f(c *a) { __asm__(\"xchgq %%rbp, %0; xchgq %%rbp, %0\" : \"+r\"(a) : : \"rbp\"); return __real__ *a + __imag__ *a; }\n" },
        .{ "arm-linux-musleabihf", "int f(int n, int a) { register int r7 __asm__(\"r7\") = n; register int r0 __asm__(\"r0\") = a; __asm__ __volatile__(\"svc 0\" : \"+r\"(r0) : \"r\"(r7) : \"r11\", \"memory\"); return r0; }\n" },
        .{ "thumb-linux-musleabihf", "int f(int n, int a) { register int r7 __asm__(\"r7\") = n; register int r0 __asm__(\"r0\") = a; __asm__ __volatile__(\"svc 0\" : \"+r\"(r0) : \"r\"(r7) : \"memory\"); return r0; }\n" },
        .{ "riscv64-linux-gnu", "long f(long a) { register long s0 __asm__(\"s0\") = a; __asm__ __volatile__(\"addi s0, s0, 1\" : \"+r\"(s0)); return s0; }\n" },
        .{ "aarch64-linux-gnu", "long f(long a) { __asm__ __volatile__(\"mov x29, %0; add %0, x29, 1\" : \"+r\"(a) : : \"x29\"); return a; }\n" },
        .{ "x86-linux-musl", "double f(double x, double y) { unsigned short s; do __asm__(\"fprem1; fnstsw %%ax\" : \"+t\"(x), \"=a\"(s) : \"u\"(y)); while (s & 0x400); return x; }\n" },
        .{ "x86-linux-musl", "long long f(long double x) { long long r; __asm__(\"fistpll %0\" : \"=m\"(r) : \"t\"(x) : \"st\"); return r; }\n" },
        .{ "x86-linux-musl", "void f(int *p, long long old, long long new) { __asm__ __volatile__(\"lock; cmpxchg8b (%2)\" : \"+A\"(old) : \"b\"((int)new), \"r\"(p), \"c\"((int)(new >> 32)) : \"memory\", \"cc\"); }\n" },
        .{ "powerpc64le-linux-musl", "unsigned long f(void) { register unsigned long tp __asm__(\"r13\"); __asm__(\"\" : \"=r\"(tp)); return tp; }\n" },
        .{ "powerpc-linux-musl", "unsigned long f(void) { register unsigned long tp __asm__(\"r2\"); __asm__(\"\" : \"=r\"(tp)); return tp; }\n" },
        .{ "powerpc-linux-musl", "long long f(long long a) { __asm__(\"addc %L0, %L0, %L0; adde %0, %0, %0\" : \"+r\"(a) : : \"ca\"); return a; }\n" },
        .{ "loongarch64-linux-musl", "unsigned long f(void) { register unsigned long tp __asm__(\"tp\"); __asm__(\"\" : \"=r\"(tp)); return tp; }\n" },
        .{ "s390x-linux-musl", "long double f(long double x) { __asm__(\"fixbra %0, 0, %1, 4\" : \"=f\"(x) : \"f\"(x)); return x; }\n" },
        .{ "riscv64-linux-musl", "long f(long n) { register long a7 __asm__(\"a7\") = n; register long a0 __asm__(\"a0\"); __asm__ __volatile__(\"ecall\" : \"=r\"(a0) : \"r\"(a7) : \"v0\", \"v31\", \"vl\", \"vtype\", \"vxsat\", \"vxrm\", \"memory\"); return a0; }\n" },
        .{ "arm-linux-musleabihf", "void f(void (*g)(void)) { register void (*ip)(void) __asm__(\"ip\") = g; __asm__ __volatile__(\"blx ip\" : \"+r\"(ip) : : \"memory\", \"cc\", \"lr\"); }\n" },
        .{ "arm-linux-musleabihf", "unsigned long long f(unsigned a, unsigned b) { unsigned long long r; __asm__(\"umull %Q0, %R0, %1, %2\" : \"=&r\"(r) : \"r\"(a), \"r\"(b)); return r; }\n" },
        .{ "arm-linux-musleabihf", "float f(float x, float y, float z) { __asm__(\"vmla.f32 %0, %1, %2\" : \"+t\"(z) : \"t\"(x), \"t\"(y)); return z; }\n" },
        .{ "mipsel-linux-musl", "long long f(long long a) { __asm__(\"addiu %L0, %L0, 1; addiu %M0, %M0, 1\" : \"+r\"(a)); return a; }\n" },
        .{ "sparc-linux-gnu", "long long f(long long a) { __asm__(\"addcc %L0, %L0, %L0; addx %H0, %H0, %H0\" : \"+r\"(a) : : \"cc\"); return a; }\n" },
        .{ "m68k-linux-musl", "long long f(long long a) { __asm__(\"add.l %R0, %R0; addx.l %0, %0\" : \"+d\"(a) : : \"cc\"); return a; }\n" },
        .{ "m68k-linux-musl", "long double f(long double a) { __asm__(\"fintrz.x %1, %0\" : \"=f\"(a) : \"f\"(a)); return a; }\n" },
        .{ "avr-freestanding-none", "int f(int a, int b) { __asm__(\"add %A0, %A1\\n\\tadc %B0, %B1\" : \"+r\"(a) : \"r\"(b)); return a; }\n" },
        // Masks, vectors where no register of the code generator is, and the frame pointer everywhere.
        .{ "x86_64-linux-gnu", "typedef int z __attribute__((vector_size(64))); void f(z *a, z *b, unsigned short m) { z r = *a; __asm__(\"vpaddd %1, %0, %0%{%2%}\" : \"+v\"(r) : \"v\"(*b), \"Yk\"(m)); *a = r; }\n" },
        .{ "x86_64-linux-gnu", "typedef int v __attribute__((vector_size(32))); void f(v *a, v *b) { v r = *a; __asm__(\"vpaddd %1, %0, %0; vpaddd %x1, %x0, %x0\" : \"+x\"(r) : \"x\"(*b) : \"ymm1\", \"k2\"); *a = r; }\n" },
        .{ "x86_64-linux-gnu", "unsigned long f(unsigned long a, unsigned char c) { register unsigned long k __asm__(\"k3\") = a; unsigned long r; unsigned char d; __asm__(\"knotq %2, %0; knotw %3, %1\" : \"=k\"(r), \"=k\"(d) : \"k\"(k), \"k\"(c)); return r + d; }\n" },
        .{ "x86_64-linux-gnu", "float f(float a) { register float r __asm__(\"xmm20\") = a; __asm__(\"vaddss %0, %0, %0\" : \"+v\"(r)); return r; }\n" },
        .{ "x86-linux-gnu", "typedef int v __attribute__((vector_size(32))); void f(v *a, v *b, unsigned long long m) { v r = *a; __asm__(\"vpaddd %1, %0, %0\" : \"+x\"(r) : \"x\"(*b)); __asm__(\"knotq %0, %0\" : \"+k\"(m)); *a = r; }\n" },
        .{ "riscv64-linux-musl", "typedef int v __attribute__((vector_size(16))); void f(v *a, v *b) { v r = *a; register v m __asm__(\"v0\") = *b; __asm__(\"vsetivli zero, 4, e32, m1, ta, ma; vadd.vv %0, %0, %1, %2.t\" : \"+vd\"(r) : \"vr\"(*b), \"vm\"(m)); *a = r; }\n" },
        .{ "riscv32-linux-musl", "typedef int v __attribute__((vector_size(16))); void f(v *a, v *b) { v r = *a; register v m __asm__(\"v0\") = *b; __asm__(\"vsetivli zero, 4, e32, m1, ta, ma; vadd.vv %0, %0, %1, %2.t\" : \"+vd\"(r) : \"vr\"(*b), \"vm\"(m)); *a = r; }\n" },
        .{ "s390x-linux-musl", "typedef int v __attribute__((vector_size(16))); void f(v *a, v *b, double *c) { v r = *a; __asm__(\"vaf %0, %0, %1; wfadb %v2, %v2, %v2\" : \"+v\"(r) : \"v\"(*b), \"v\"(*c)); *a = r; }\n" },
        .{ "s390x-linux-musl", "long double f(long double a) { register long double r __asm__(\"v4\") = a; __asm__(\"wfaxb %v0, %v0, %v0\" : \"+v\"(r)); return r; }\n" },
        .{ "loongarch64-linux-musl", "typedef int v __attribute__((vector_size(16))); void f(v *a, v *b) { v r = *a; __asm__(\"vadd.w %w0, %w0, %w1\" : \"+f\"(r) : \"f\"(*b) : \"$vr0\", \"$f2\"); *a = r; }\n" },
        .{ "loongarch64-linux-musl", "typedef int v __attribute__((vector_size(32))); void f(v *a, v *b) { v r = *a; __asm__(\"xvadd.w %u0, %u0, %u1\" : \"+f\"(r) : \"f\"(*b)); *a = r; }\n" },
        .{ "mips64el-linux-musl", "typedef int v __attribute__((vector_size(16))); void f(v *a, v *b) { v r = *a; __asm__(\"addv.w %w0, %w0, %w1\" : \"+f\"(r) : \"f\"(*b) : \"$w0\"); *a = r; }\n" },
        .{ "powerpc64le-linux-musl", "typedef int v __attribute__((vector_size(16))); void f(v *a, v *b) { register v r __asm__(\"v5\") = *a; __asm__(\"vadduwm %0, %0, %1\" : \"+v\"(r) : \"v\"(*b) : \"v0\"); *a = r; }\n" },
        .{ "aarch64-linux-gnu", "typedef int v __attribute__((vector_size(16))); void f(v *a, v *b) { v r = *a; __asm__(\"add %z0.s, %z0.s, %z1.s\" : \"+w\"(r) : \"w\"(*b) : \"p0\", \"z9\"); *a = r; }\n" },
        .{ "loongarch64-linux-musl", "long f(long a, long *b) { register long p __asm__(\"$r22\") = a; __asm__ __volatile__(\"addi.d $r22, $r22, 1\" : \"+r\"(p)); __asm__ __volatile__(\"addi.d $r22, $r22, 1\" : : \"r\"(b) : \"$r22\", \"memory\"); return p + *b; }\n" },
        .{ "mips-linux-musl", "long f(long a, long *b) { register long p __asm__(\"$30\") = a; __asm__ __volatile__(\"addiu $30, $30, 1\" : \"+r\"(p)); __asm__ __volatile__(\"addiu $30, $30, 1\" : : \"r\"(b) : \"$30\", \"memory\"); return p + *b; }\n" },
        .{ "mips64el-linux-musl", "long f(long a, long *b) { register long p __asm__(\"$fp\") = a; __asm__ __volatile__(\"daddiu $30, $30, 1\" : \"+r\"(p)); __asm__ __volatile__(\"daddiu $30, $30, 1\" : : \"r\"(b) : \"$fp\", \"memory\"); return p + *b; }\n" },
        .{ "powerpc-linux-musl", "long f(long a, long *b) { register long p __asm__(\"r31\") = a; __asm__ __volatile__(\"addi 31, 31, 1\" : \"+r\"(p)); __asm__ __volatile__(\"addi 31, 31, 1\" : : \"r\"(b) : \"r31\", \"memory\"); return p + *b; }\n" },
        .{ "powerpc64le-linux-musl", "long f(long a, long *b) { register long p __asm__(\"r31\") = a; __asm__ __volatile__(\"addi 31, 31, 1\" : \"+r\"(p)); __asm__ __volatile__(\"addi 31, 31, 1\" : : \"r\"(b) : \"r31\", \"memory\"); return p + *b; }\n" },
        .{ "s390x-linux-musl", "long f(long a, long *b) { register long p __asm__(\"r11\") = a; __asm__ __volatile__(\"aghi %%r11, 1\" : \"+r\"(p)); __asm__ __volatile__(\"aghi %%r11, 1\" : : \"r\"(b) : \"r11\", \"memory\"); return p + *b; }\n" },
        .{ "sparc-linux-gnu", "long f(long a, long *b) { register long p __asm__(\"i6\") = a; __asm__ __volatile__(\"add %%i6, 1, %%i6\" : \"+r\"(p)); __asm__ __volatile__(\"add %%i6, 1, %%i6\" : : \"r\"(b) : \"i6\", \"memory\"); return p + *b; }\n" },
        .{ "sparc64-linux-gnu", "long f(long a, long *b) { register long p __asm__(\"i6\") = a; __asm__ __volatile__(\"add %%i6, 1, %%i6\" : \"+r\"(p)); __asm__ __volatile__(\"add %%i6, 1, %%i6\" : : \"r\"(b) : \"i6\", \"memory\"); return p + *b; }\n" },
        .{ "m68k-linux-musl", "long f(long a, long *b) { register long p __asm__(\"a6\") = a; __asm__ __volatile__(\"addq.l #1, %%a6\" : \"+r\"(p)); __asm__ __volatile__(\"addq.l #1, %%a6\" : : \"r\"(b) : \"a6\", \"memory\"); return p + *b; }\n" },
    }) |t| {
        var c: Case = try .init(t[0]);
        defer c.deinit();
        try testing.expect(starts(u8, try testCompile(&c, t[1], .c, &.{ "-O2", "-c" }), "\x7fELF"));
    }
}

fn testEverywhere(source: []const u8, triples: []const []const u8, extra: []const u8) !void {
    for (triples) |triple| for ([_][]const u8{ "-O0", "-O2" }) |level| {
        var c: Case = try .init(triple);
        defer c.deinit();
        _ = testCompile(&c, source, .c, &.{ level, "-c", extra }) catch |e| {
            std.debug.print("{s}: {s}\n", .{ triple, level });
            return e;
        };
    };
}
const wide_elf = [_][]const u8{ "x86_64-linux-musl", "aarch64-linux-musl", "riscv64-linux-musl", "loongarch64-linux-musl", "mips64-linux-musl", "mips64el-linux-musl", "powerpc64-linux-musl", "powerpc64le-linux-musl", "s390x-linux-musl", "sparc64-linux-gnu" };

test "asm goto, and conditions as outputs" {
    try testEverywhere(
        \\int taken(int a) { __asm__ goto ("" : : "r"(a) : "memory" : out, other); return a; out: return 1; other: return 2; }
        \\int both(int a) { int b = 3; __asm__ goto ("" : "+r"(a), "=r"(b) : "1"(b) : : far); return a + b; far: return a - b; }
        \\void done(int *p) { *p = 0; }
        \\int clean(void) { { int x __attribute__((cleanup(done))) = 1; __asm__ goto ("" : : : : end); x = 2; } end: return 0; }
    , &all_elf, "-Wall");
    try testEverywhere(
        \\int jump(long n) { __asm__ goto ("test %0, %0; jz %l[zero]; js %l2" : : "r"(n) : "cc" : zero, less); return 1; zero: return 0; less: return -1; }
        \\_Bool zero(long a) { _Bool z; int s; __asm__("test %2, %2" : "=@ccz"(z), "=@ccs"(s) : "r"(a)); return z | s; }
    , &.{ "x86_64-linux-musl", "x86-linux-musl", "x86_64-windows-gnu" }, "-Wall");
    try testEverywhere("int f(long a) { int z; __asm__(\"cmp %1, #0\" : \"=@cceq\"(z) : \"r\"(a)); return z; }", &.{"aarch64-linux-musl"}, "-Wall");
}

test "naked functions take constants" {
    try testEverywhere("struct s { long a, b; }; __attribute__((naked)) void f(void) { __asm__ volatile (\"movq %c0(%%rdi), %%rax\\n\\tret\" : : \"i\"(__builtin_offsetof(struct s, b)) : \"rax\"); }", &.{"x86_64-linux-musl"}, "-Wall");
}

test "16-byte atomics, and the largest and the smallest" {
    try testEverywhere(
        \\typedef __int128 q;
        \\q get(q *p) { return __atomic_load_n(p, 5); }
        \\void put(q *p, q v) { __atomic_store_n(p, v, 3); }
        \\q more(q *p, q v) { return __atomic_fetch_add(p, v, 5) + __sync_fetch_and_or(p, v) + __atomic_nand_fetch(p, v, 5); }
        \\_Bool swap(q *p, q *e, q v) { return __atomic_compare_exchange_n(p, e, v, 0, 5, 5) | __sync_bool_compare_and_swap(p, v, 1); }
        \\_Atomic q shared; q step(void) { return shared++ + (shared *= 3); }
        \\struct three { char c[3]; }; _Atomic struct three odd; struct three seen(void) { return odd; }
    , &wide_elf, "-Wall");
    try testEverywhere(
        \\int most(int *p, int v) { return __atomic_fetch_max(p, v, 5) + __atomic_min_fetch(p, v, 5); }
        \\unsigned least(unsigned *p, unsigned v) { return __atomic_fetch_min(p, v, 5); }
    , &all_elf, "-Wall");
}

test "floats of 16 bits" {
    try testEverywhere(
        \\typedef _Float16 h;
        \\h sum(h a, h b) { return a * b + a / b - 1.5f16; }
        \\int less(h a, h b) { return a < b || a == b || !a; }
        \\h from(long long i, unsigned u, double d) { return (h)i + (h)u + (h)d; }
        \\long long into(h a) { return (long long)a + (unsigned)a; }
        \\double wide(h a) { return a; }
        \\h list[3] = { 1, -2.5f16, 65504 };
        \\h step(h *p) { return ++*p; }
    , &.{ "x86_64-linux-musl", "aarch64-linux-musl", "riscv64-linux-musl", "arm-linux-musleabihf" }, "-Wall");
}

test "vectors: their size and alignment, of bool, and by the number of elements" {
    try testEverywhere(
        \\typedef float f3 __attribute__((ext_vector_type(3)));
        \\typedef float f4 __attribute__((ext_vector_type(4)));
        \\typedef char c16 __attribute__((vector_size(16)));
        \\_Static_assert(sizeof(f3) == 16 && sizeof(c16) == 16 && _Alignof(c16) >= 8, "");
        \\static f4 twice(f4 a) { return a * 2.0f + (f4)(1, 2, 3, a[0]) + (f4)(4); }
        \\float use(float x) { f4 a = x; return twice(a)[2]; }
    , &.{ "x86_64-linux-musl", "aarch64-linux-musl", "riscv64-linux-musl", "arm-linux-musleabihf", "x86-linux-musl" }, "-Wall");
    try testEverywhere(
        \\typedef _Bool b4 __attribute__((ext_vector_type(4)));
        \\typedef _Bool b128 __attribute__((ext_vector_type(128)));
        \\typedef _Bool b256 __attribute__((ext_vector_type(256)));
        \\_Static_assert(sizeof(b4) == 1 && sizeof(b256) == 32, "");
        \\b4 four(b4 a, b4 b) { b4 r = { 1, 0, a[1], 1 }; r[3] = b[2]; return (a & b) | ~r; }
        \\b128 many(b128 a) { a[100] = 1; return a; }
        \\b256 more(b256 a) { b128 x = { 1 }; a[200] = many(x)[100]; return a; }
        \\typedef unsigned long long q3 __attribute__((vector_size(24)));
        \\typedef double d3 __attribute__((vector_size(24)));
        \\typedef unsigned u16 __attribute__((vector_size(64)));
        \\q3 a(q3 x) { return x + 1; } d3 b(d3 x) { return x + 1; } u16 c(u16 x) { return x + 1; }
        \\double all(q3 x, d3 y, u16 z) { return a(x)[2] + b(y)[2] + c(z)[15]; }
    , &.{"x86_64-linux-musl"}, "-Wall");
    var c: Case = try .init("x86_64-linux-musl");
    defer c.deinit();
    // Both go through memory: only a vector of 32 bytes, alone, has a register.
    _ = try testCompile(&c, "typedef int v __attribute__((vector_size(64))); v f(v a) { return a; }", .c, &.{ "-c", "-mavx2" });
    _ = try testCompile(&c, "union u { int v __attribute__((vector_size(32))); float f[8]; }; union u f(union u a) { return a; }", .c, &.{ "-c", "-mavx2" });
    _ = try testCompile(&c, "typedef int v __attribute__((vector_size(32))); struct s { v a; }; v f(v a); struct s g(struct s a) { a.a = f(a.a); return a; }", .c, &.{ "-c", "-mavx2" });
    _ = try testCompile(&c, "struct s { int v __attribute__((vector_size(16))), w; }; _Static_assert(sizeof(struct s) == 32 && sizeof(((struct s *)0)->v) == 16, \"\"); int f(struct s *p) { return p->v[3] + p->w; }", .c, &.{"-c"});
}

test "inline assembly as the headers of Windows have it" {
    try testEverywhere(
        \\void stop(void) { __asm__ __volatile__ ("int {$}3" :); }
        \\void fence(void) { int b; __asm__ __volatile__ ("xchg{b %%| }al, %0" : "=m" (b) : : "eax", "memory"); }
        \\unsigned self(void) { unsigned r; __asm__ ("mov{l %%fs:%a[o], %[r] | %[r], fs:[%[o]] }" : [r] "=r" (r) : [o] "ir" (24)); return r; }
        \\unsigned char bit(int *p, int n) { unsigned char o; __asm__ ("bts{l %[n],%[p] | %[p],%[n]}" : [o] "=@ccc" (o), [p] "+rm" (*p) : [n] "Ir" (n)); return o; }
    , &.{ "x86_64-windows-gnu", "x86-windows-gnu", "x86_64-linux-musl" }, "-Wall");
    try testEverywhere(
        \\#ifndef __SEH__
        \\#error no tables
        \\#endif
        \\int handler(void *, void *, void *, void *);
        \\int guarded(int (*f)(void)) { __asm__ volatile (".seh_handler %c0, @except" :: "i" (handler)); return f(); }
    , &.{ "x86_64-windows-gnu", "aarch64-windows-gnu" }, "-Wall");
}

test "functions that an interrupt calls" {
    try testEverywhere(
        \\struct frame; int ticks; void ack(void);
        \\__attribute__((interrupt)) void timer(struct frame *f) { ticks++; ack(); }
        \\__attribute__((interrupt)) void fault(struct frame *f, unsigned long code) { ticks += code; }
        \\void *table[] = { timer, fault };
    , &.{ "x86_64-linux-musl", "x86-linux-musl" }, "-mgeneral-regs-only");
    try testEverywhere(
        \\int ticks; void ack(void); double rate;
        \\__attribute__((interrupt)) void timer(void) { ticks++; rate *= 2; ack(); }
        \\__attribute__((interrupt("supervisor"))) void soft(void) { ticks++; }
    , &.{ "riscv64-linux-musl", "riscv32-linux-musl" }, "-Wall");
    try testEverywhere(
        \\int ticks; void ack(void); double rate;
        \\__attribute__((interrupt)) void timer(void) { ticks++; rate *= 2; ack(); }
        \\__attribute__((interrupt("FIQ"))) void fast(void) { ticks++; }
        \\__attribute__((interrupt("UNDEF"))) void odd(void) { ticks++; }
    , &.{ "arm-linux-musleabihf", "arm-linux-musleabi", "thumb-linux-musleabihf" }, "-Wall");
}

test "variable arguments as Windows has them, on another system" {
    try testEverywhere(
        \\struct big { long a, b, c; };
        \\__attribute__((ms_abi)) long sum(int n, ...) {
        \\    __builtin_ms_va_list a, b; long r = 0;
        \\    __builtin_ms_va_start(a, n);
        \\    __builtin_ms_va_copy(b, a);
        \\    while (n--) r += __builtin_va_arg(a, int);
        \\    r += __builtin_va_arg(a, double) + __builtin_va_arg(b, struct big).c;
        \\    __builtin_ms_va_end(a); __builtin_ms_va_end(b);
        \\    return r;
        \\}
        \\long f(void) { return sum(2, 1, 2, 3.0); }
    , &.{"x86_64-linux-musl"}, "-Wall");
}

test "a computed goto inside the scope of a cleanup" {
    try testEverywhere(
        \\void done(int *p);
        \\int run(const unsigned char *p, int n) {
        \\    int x __attribute__((cleanup(done))) = 0; int room[n];
        \\    static void *const ops[] = { &&add, &&stop };
        \\    goto *ops[*p++];
        \\    add: x++; room[0] = n && x; goto *ops[*p++];
        \\    stop: return x + room[0];
        \\}
    , &all_elf, "-Wall");
    var c: Case = try .init("x86_64-linux-musl");
    defer c.deinit();
    try testing.expectError(error.Failed, testFails(&c, "void d(int *); void f(void) { void *p = &&out; { int x __attribute__((cleanup(d))); goto *p; } out:; }", &.{"-c"}));
}

test "attributes that make another program" {
    try testEverywhere(
        \\struct s { int a; char b; };
        \\__attribute__((regparm(3))) int add(int a, long long b, struct s *c) { return a + (int)b + c->a; }
        \\__attribute__((regparm(3))) struct s pair(struct s a, int b) { a.a += b; return a; }
        \\__attribute__((regparm(1))) int half(double a, int b) { return a + b; }
        \\__attribute__((force_align_arg_pointer)) int use(int a) { struct s x = { a, 1 }; x = pair(x, a); return add(a, a, &x) + half(a, a); }
        \\typedef int (*fn)(int, long long, struct s *) __attribute__((regparm(3)));
        \\int through(fn f, struct s *x) { return f(1, 2, x); }
    , &.{"x86-linux-musl"}, "-Wall");
    try testEverywhere(
        \\int gone;
        \\__attribute__((destructor)) static void last(void) { gone = 1; }
        \\__attribute__((constructor(200))) static void second(void) { gone = 2; }
        \\__attribute__((constructor(101))) static void first(void) { gone = 3; }
        \\int later(void) __attribute__((availability(macos,introduced=99.0)));
        \\extern int maybe __attribute__((weak_import));
        \\int ask(void) { return later ? later() : &maybe ? maybe : 0; }
    , &.{ "x86_64-macos", "aarch64-macos" }, "-Wall");
    try testEverywhere(
        \\__attribute__((symver("open@@V2"))) int open_new(void) { return 2; }
        \\__attribute__((symver("open@V1"))) int open_old(void) { return 1; }
        \\struct __attribute__((scalar_storage_order("little-endian"))) s { int a; };
    , &.{ "x86_64-linux-gnu", "aarch64-linux-gnu" }, "-Wall");
    var c: Case = try .init("x86_64-linux-musl");
    defer c.deinit();
    for ([_][]const u8{
        "struct __attribute__((scalar_storage_order(\"big-endian\"))) s { int a; };",
        "__attribute__((interrupt)) void f(void *p) {}", // without -mgeneral-regs-only
        "__attribute__((preserve_none)) void f(void) {}",
    }) |source| try testing.expectError(error.Failed, testFails(&c, source, &.{"-c"}));
    // No register for floats where the target passes them in general ones.
    var soft: Case = try .init("mips-linux-musleabi");
    defer soft.deinit();
    try testing.expectError(error.Failed, testFails(&soft, "float f(float x) { __asm__(\"mov.s %0, %1\" : \"=f\"(x) : \"f\"(x)); return x; }", &.{"-c"}));
}

test "builtins that are no functions" {
    try testEverywhere(
        \\typedef float f4 __attribute__((vector_size(16)));
        \\typedef int i4 __attribute__((vector_size(16)));
        \\typedef unsigned char b3 __attribute__((vector_size(8)));
        \\unsigned r(unsigned a) { return __builtin_bitreverse32(a) + __builtin_bitreverse8(a) + __builtin_bitreverse16(a) + (unsigned)__builtin_bitreverse64(a); }
        \\void v(f4 *a, f4 *b) { *a = __builtin_elementwise_max(__builtin_elementwise_sqrt(*a), __builtin_elementwise_abs(*b)); }
        \\void s(i4 *a, i4 *b) { *a = __builtin_elementwise_add_sat(*a, *b) - __builtin_elementwise_min(*a, *b); }
        \\int t(i4 *a) { return __builtin_reduce_add(*a) + __builtin_reduce_max(*a) + __builtin_reduce_xor(*a); }
        \\b3 u(b3 a) { return ~a; }
        \\double p(double a, int n) { return __builtin_powi(a, n); }
        \\int k(double a, float b) { return __builtin_isfpclass(a, 0x207) + __builtin_isfpclass(b, 0x264) + __builtin_issignaling(a); }
        \\int m(void) { return __builtin_flt_rounds(); }
        \\_Bool o(long long a, unsigned b, short *q) { return __builtin_mul_overflow(a, b, q); }
        \\void c(_Complex int *a, _Complex int *b) { *a = *a / *b; }
        \\int far(void) { _Alignas(4096) char page[4096]; page[1] = 2; char *volatile q = page; return ((unsigned long)q & 4095) + q[1]; }
    , &all_elf, "-Wall");
    try testEverywhere(
        \\typedef __int128 q;
        \\_Bool a(q x, q y, q *r) { return __builtin_mul_overflow(x, y, r); }
        \\_Bool b(q x, unsigned long y, unsigned __int128 *r) { return __builtin_sub_overflow(x, y, r) | __builtin_mul_overflow(x, y, (long *)r); }
        \\int n(unsigned __int128 x) { return __builtin_popcountg(x) + __builtin_clzg(x, 128) + __builtin_ctzg(x, 128); }
        \\int w(q x) { switch (x) { case 1: return 5; case -7 ... -3: return 6; case (q)1 << 100: return 7; default: return 0; } }
    , &wide_elf, "-Wall");
    try testEverywhere(
        \\void *buf[5]; int j(void) { if (__builtin_setjmp(buf)) return 1; __builtin_longjmp(buf, 1); }
        \\unsigned long c(void) { return __builtin_readcyclecounter() + (unsigned long)__builtin_thread_pointer(); }
    , &.{ "x86_64-linux-musl", "aarch64-linux-musl", "x86-linux-musl" }, "-fno-pic");
    try testEverywhere("int c(void) { __builtin_cpu_init(); return __builtin_cpu_supports(\"avx2\") + __builtin_cpu_is(\"amd\"); }", &.{ "x86_64-linux-musl", "x86-linux-musl" }, "-Wall");
}

test "arrays of unknown length beside a variable with a great alignment" {
    try testEverywhere(
        \\void g(void *, int *);
        \\#define alloca __builtin_alloca
        \\int f(int n) { int a[n + 2]; _Alignas(32) int q[8]; g(a, q); return a[n] + q[0]; }
        \\int h(int n) { _Alignas(128) char q[100]; int *a = alloca(n); g(a, (int *)q); for (int i = 0; i < n; i++) { _Alignas(64) int w[16]; g(w, a); n -= w[1]; } return q[n]; }
    , &all_elf, "-Wall");
    try testEverywhere(
        \\void g(void *, int *);
        \\int f(int n) { int a[n + 2]; _Alignas(32) int q[8]; g(a, q); return a[n] + q[0]; }
    , &.{ "x86_64-windows-gnu", "aarch64-windows-gnu", "aarch64-macos", "x86_64-macos" }, "-g");
}

test "values that wait far from the frame pointer" {
    // More of them than there are registers, and the frame has a part whose size nobody knows.
    try testEverywhere(
        \\int get(int *, char *, void *);
        \\#define N4(m, k) m(k##0) m(k##1) m(k##2) m(k##3)
        \\#define N16(m) N4(m, a) N4(m, b) N4(m, c) N4(m, d) N4(m, e) N4(m, f) N4(m, g) N4(m, h) N4(m, i) N4(m, j)
        \\#define SET(x) int x = __LINE__ + sizeof #x;
        \\#define SET8(x) char x##_c = 5;
        \\#define PTR(x) char *x##_p = far;
        \\#define STEP(x) x += get(&v[1], x##_p, v) * x##_c; x##_c ^= x; x##_p += x;
        \\#define SUM(x) s += x;
        \\int f(int n) {
        \\    char far[5000]; int v[n], s = 0;
        \\    N16(SET) N16(SET8) N16(PTR)
        \\    while (get(v, far, far + 9)) { N16(STEP) }
        \\    N16(SUM)
        \\    return s;
        \\}
    , &all_elf, "-Wall");
}

test "what overflows stops the program with -ftrapv" {
    try testEverywhere("int f(int a, int b) { return a * b + a - -b; } long g(long a) { return ++a; }", &all_elf, "-ftrapv");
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
    inline for (.{ "x86_64-linux-gnux32", "aarch64_be-windows-gnu" }) |triple| {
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

test "assembly for a shared library: what -fPIC and -Wa,--defsym mean" {
    var c: Case = try .init("mips-linux-gnu");
    defer c.deinit();
    const source = "\t.set noreorder\n\t.cpload $25\n\t.set reorder\n\tli $2, SIZE\n\tla $4, other\n";
    // R_MIPS_HI16 of _gp_disp, and not of `other`.
    const o = try testCompile(&c, source, .assembly_with_cpp, &.{ "-c", "-fPIC", "-Wa,--defsym,SIZE=12" });
    try testing.expect(std.mem.find(u8, o, "_gp_disp") != null and std.mem.find(u8, o, "\x24\x02\x00\x0c") != null);
}

test "bytes that were copied are not read as one number where that needs an aligned address" {
    const source = "int f(const char *p) { int x; __builtin_memcpy(&x, p, 4); return x; }\n";
    for ([_]struct { []const u8, []const u8 }{
        .{ "mips-linux-musleabihf", ".long 0x8c820000" },
        .{ "sparc64-linux-gnu", ".long 0xf0462000" },
        .{ "riscv64-linux-musl", "lw a0, 0(a0)" },
    }) |t| {
        var c: Case = try .init(t[0]);
        defer c.deinit();
        const text = try testCompile(&c, source, .c, &.{ "-S", "-O2" });
        try testing.expect(std.mem.find(u8, text, t[1]) == null);
    }
}

test "rules of make, errors only, and precompiled headers" {
    var c: Case = try .init("x86_64-linux-musl");
    defer c.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const arena = c.arena.allocator();
    const dir = try std.fmt.allocPrint(arena, ".sig-cache/tmp/{s}", .{&tmp.sub_path});
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.h", .data = "typedef wchar_like wide;\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.c", .data = "#include \"a.h\"\nint size[sizeof(wide) == 2 && sizeof(L\"a\") == 4 ? 1 : -1];\n#if !defined(__STRICT_ANSI__) || !defined(__FAST_MATH__)\n#error\n#endif\nstruct { char a; int b; } packed_;\nint more[sizeof packed_ == 6 ? 1 : -1];\n" });
    const in = try std.fmt.allocPrint(arena, "{s}/a.c", .{dir});
    const rule = try std.fmt.allocPrint(arena, "{s}/a.d", .{dir});
    var j = c.job(.c, &.{ in, "-Dwchar_like=__WCHAR_TYPE__", "-fsyntax-only", "-MMD", "-MP", "-MF", rule, "-fshort-wchar", "-ffast-math", "-std=c99", "-fpack-struct=2" });
    j.named = "dir/a b.o";
    try compile(&j);
    const text = try tmp.dir.readFileAlloc(testing.io, "a.d", arena, .unlimited);
    try testing.expect(starts(u8, text, "dir/a\\ b.o: \\\n  "));
    try testing.expect(std.mem.endsWith(u8, text, "a.h:\n"));

    const header = try std.fmt.allocPrint(arena, "{s}/a.h", .{dir});
    const pch = try std.fmt.allocPrint(arena, "{s}/a.pch", .{dir});
    var h = c.job(.c, &.{ header, "-Dwchar_like=int", "-Xclang", "-emit-pch", "-o", pch });
    try compile(&h);
    try testing.expect(starts(u8, try tmp.dir.readFileAlloc(testing.io, "a.pch", arena, .unlimited), "#include \""));
}

test "code for kernels has no float registers" {
    const source = "struct s { long v[6]; }; int sum(int n, ...) { __builtin_va_list ap; __builtin_va_start(ap, n); int r = __builtin_va_arg(ap, int); __builtin_va_end(ap); return r; }\nvoid copy(struct s *a, struct s *b) { struct s t = *a; *a = *b; *b = t; }\nvoid clear(struct s *a) { *a = (struct s){ 0 }; }\n";
    inline for (.{ .{ "x86_64-freestanding-none", "-mno-sse" }, .{ "aarch64-freestanding-none", "-mgeneral-regs-only" } }) |t| {
        for ([_][]const u8{ "-O0", "-O2" }) |level| {
            var c: Case = try .init(t[0]);
            defer c.deinit();
            _ = try testCompile(&c, source, .c, &.{ level, "-c", t[1] });
        }
        var c: Case = try .init(t[0]);
        defer c.deinit();
        try testing.expectError(error.Failed, testFails(&c, "double twice(double x) { return x + x; }", &.{ "-c", t[1] }));
    }
}

test "what has no way without float registers" {
    // Where only the options forbid the x87, the library wants it: as an argument it is on its stack.
    {
        var c: Case = try .init("x86_64-linux-musl");
        defer c.deinit();
        const said = try testRefused(&c, "long double f(long double x) { return x + x; }", &.{ "-c", "-mgeneral-regs-only" });
        try testing.expect(std.mem.find(u8, said, "registers of the x87") != null);
    }
    // Vectors of the language are only bytes there, and travel as numbers of the same size do.
    for ([_][]const u8{ "x86_64-freestanding", "x86-freestanding", "aarch64-freestanding" }) |triple| {
        var c: Case = try .init(triple);
        defer c.deinit();
        const flags_ = [_][]const u8{ "-O2", "-S", "-mno-implicit-float", "-msoft-float" };
        _ = try testCompile(&c, "typedef int v __attribute__((vector_size(16))); void f(v *a, v *b) { *a = *a + *b; } void g(v *a) { f(a, a); }", .c, &flags_);
        if (c.target.cpu.arch == .x86) continue;
        const own = try testCompile(&c, "typedef int v __attribute__((vector_size(16))); v f(v *a) { return *a; } v g(v a, v *b) { return a + *b; }", .c, &.{ "-O2", "-S" });
        for ([_][]const u8{ "%xmm", "%ymm", "q0", "v0." }) |x| try testing.expect(std.mem.find(u8, own, x) == null);
    }
    // Hosted too no register for floats is used where nothing is a float.
    var c: Case = try .init("x86_64-linux-musl");
    defer c.deinit();
    const text = try testCompile(&c, "struct s { long v[6]; } a, b; void f(void) { a = b; } void g(long *restrict x, long *restrict y) { for (int i = 0; i < 64; i++) x[i] += y[i]; }", .c, &.{ "-O2", "-S", "-mno-implicit-float" });
    try testing.expect(std.mem.find(u8, text, "%xmm") == null);
}

test "flags nobody knows have a warning" {
    var c: Case = try .init("x86_64-linux-musl");
    defer c.deinit();
    var j = c.job(.c, &.{ "a.c", "-fno-such-thing", "-mno-such-thing", "-fno-plt", "-Wall" });
    var x: Flags = .{ .cpu = c.target.cpu };
    try command.normalize(&j, &x);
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

const inline_source =
    \\extern int out(int);
    \\static int half(int x) { return x >> 1; }
    \\static inline int step(int x) { return half(x) + 3; }
    \\__attribute__((noinline)) static int apart(int x) { return x * 5; }
    \\__attribute__((weak)) int other(int x) { return x + 9; }
    \\int seen(int x) { return x + 7; }
    \\static int named(int x) { return x - 1; }
    \\int (*const address)(int) = named;
    \\static int down(int n) { return n <= 0 ? 0 : out(n) + down(n - 1); }
    \\static _Thread_local int mine;
    \\static int thread(void) { return ++mine; }
    \\int run(int x) { return step(x) + apart(x) + other(x) + seen(x) + named(x) + thread() + down(x); }
    \\
;
test "C: small functions are copied to their callers" {
    inline for (.{ "x86_64-linux-gnu", "aarch64-linux-gnu", "riscv64-linux-musl", "x86_64-windows-gnu", "aarch64-macos" }) |triple| {
        var c: Case = try .init(triple);
        defer c.deinit();
        const _u = comptime if (std.mem.find(u8, triple, "macos") != null) "_" else "";
        const text = try testCompile(&c, inline_source, .c, &.{ "-O2", "-S" });
        // Nobody calls these any more, and nobody outside may.
        inline for (.{ "half:", "step:", "thread:" }) |x| try testing.expect(std.mem.find(u8, text, "\n" ++ _u ++ x) == null);
        inline for (.{ "apart:", "other:", "seen:", "named:", "run:" }) |x| try testing.expect(std.mem.find(u8, text, "\n" ++ _u ++ x) != null);
        const plain = try testCompile(&c, inline_source, .c, &.{ "-O2", "-S", "-fno-inline" });
        inline for (.{ "half:", "step:" }) |x| try testing.expect(std.mem.find(u8, plain, "\n" ++ _u ++ x) != null);
        _ = try testCompile(&c, inline_source, .c, &.{ "-O2", "-c", "-fPIC" });
    }
}

test "-flto: C and C++ copy from each other, and what is in an archive stays asked for" {
    const packages = @import("packages.sig");
    const c_file =
        \\int step(int x) { return x * 7 + 3; }
        \\
    ;
    const cc_file =
        \\template <class T> static inline T twice(T x) { return x + x; }
        \\extern "C" int leap(int x) { return twice(x) + 1; }
        \\int over(int x) { return x ^ 0x55; }
        \\
    ;
    const c_user =
        \\int leap(int), step(int);
        \\int run(int x) { return leap(x) + step(x); }
        \\
    ;
    const cc_user =
        \\extern "C" int step(int); int over(int);
        \\extern "C" int run(int x) { return step(x) + over(x); }
        \\
    ;
    inline for (.{ "x86_64-linux-gnu", "aarch64-linux-gnu", "x86_64-windows-gnu", "aarch64-macos", "wasm32-wasi-musl" }) |triple| {
        var c: Case = try .init(triple);
        defer c.deinit();
        var list: std.ArrayList(u8) = .empty;
        defer list.deinit(testing.allocator);
        try packages.collect(testing.allocator, &list, try testCompile(&c, c_file, .c, &.{ "-O2", "-c", "-flto" }), c.target.ofmt);
        try packages.collect(testing.allocator, &list, try testCompile(&c, cc_file, .cpp, &.{ "-O2", "-c", "-flto" }), c.target.ofmt);
        inline for (.{ .{ c_user, .c }, .{ cc_user, .cpp } }) |user| {
            const text = try testCompileWith(&c, user[0], user[1], &.{ "-O2", "-S", "-flto" }, list.items);
            for ([_][]const u8{ "call\tstep", "call step", "call leap", "callq", "bl step", "bl leap", "bl _step", "bl _leap", "call _Z4overi", "bl _Z4overi" }) |x| if (std.mem.find(u8, text, x) != null) {
                std.debug.print("{s}\n{s}: still in it: {s}\n", .{ text, triple, x });
                return error.TestUnexpectedResult;
            };
        }
    }
}

test "C and C++: a product and a sum of one expression become one step" {
    const source =
        \\double one(double a, double b, double c) { return a * b + c; }
        \\
    ;
    const less =
        \\double two(double a, double b, double c) { return c - a * b; }
        \\
    ;
    const apart =
        \\double three(double a, double b, double c) { double p = a * b; p += c; return p; }
        \\
    ;
    const never = "#pragma STDC FP_CONTRACT OFF\n" ++ source;
    inline for (.{ .c, .cpp }) |language| {
        var c: Case = try .init("x86_64-linux-gnu");
        defer c.deinit();
        const known = c.target.cpu.arch.allFeaturesList();
        try testing.expect(std.mem.find(u8, try testCompile(&c, source, language, &.{ "-O2", "-S" }), "vfmadd") == null);
        c.target.cpu.features.addFeature(@backingInt(std.Target.x86.Feature.fma));
        c.target.cpu.features.populateDependencies(known);
        try testing.expect(std.mem.find(u8, try testCompile(&c, source, language, &.{ "-O2", "-S" }), "vfmadd213sd") != null);
        try testing.expect(std.mem.find(u8, try testCompile(&c, less, language, &.{ "-O2", "-S" }), "vfnmadd213sd") != null);
        _ = try testCompile(&c, less, language, &.{ "-O2", "-c" });
        inline for (.{ .{ apart, "-O2" }, .{ source, "-ffp-contract=off" }, .{ never, "-O2" } }) |t| {
            try testing.expect(std.mem.find(u8, try testCompile(&c, t[0], language, &.{ "-O2", "-S", t[1] }), "213sd") == null);
        }
    }
}

test "C: functions of other files are copied with -flto" {
    const packages = @import("packages.sig");
    const other =
        \\extern int puts(const char *);
        \\int counter;
        \\static int hidden;
        \\static int half(int x) { return x >> 1; }
        \\int step(int x) { return half(x) + 3; }
        \\int say(void) { return puts("hello from over there") + counter; }
        \\int secret(void) { return ++hidden; }
        \\__attribute__((noinline)) int apart(int x) { return x * 5; }
        \\__attribute__((weak)) int loose(int x) { return x + 9; }
        \\
    ;
    const user =
        \\int step(int), say(void), secret(void), apart(int), loose(int);
        \\int run(int x) { return step(x) + say() + secret() + apart(x) + loose(x); }
        \\
    ;
    inline for (.{ "x86_64-linux-gnu", "aarch64-linux-gnu", "riscv64-linux-musl", "x86-linux-musl", "mips-linux-musl", "x86_64-windows-gnu", "aarch64-macos" }) |triple| {
        var c: Case = try .init(triple);
        defer c.deinit();
        const object = try testCompile(&c, other, .c, &.{ "-O2", "-c", "-flto" });
        var list: std.ArrayList(u8) = .empty;
        defer list.deinit(testing.allocator);
        try packages.collect(testing.allocator, &list, object, c.target.ofmt);
        try testing.expect(list.items.len != 0);
        const text = try testCompileWith(&c, user, .c, &.{ "-O2", "-S", "-flto=thin" }, list.items);
        for ([_][]const u8{ "secret", "apart", "loose", "puts", "counter" }) |x| if (std.mem.find(u8, text, x) == null) {
            std.debug.print("{s}\n{s}: not in it: {s}\n", .{ text, triple, x });
            return error.TestUnexpectedResult;
        };
        for ([_][]const u8{ "step", "say", "half" }) |x| if (std.mem.find(u8, text, x) != null) {
            std.debug.print("{s}\n{s}: still in it: {s}\n", .{ text, triple, x });
            return error.TestUnexpectedResult;
        };
        // Two files that have the same function: nobody knows whose it will be.
        try list.appendSlice(testing.allocator, try c.arena.allocator().dupe(u8, list.items));
        const twice = try testCompileWith(&c, user, .c, &.{ "-O2", "-S", "-flto" }, list.items);
        try testing.expect(std.mem.find(u8, twice, "step") != null);
        // Another processor's are left alone.
        const stranger = try c.arena.allocator().dupe(u8, list.items);
        stranger[20] ^= 1;
        std.mem.writeInt(u64, stranger[12..20], std.hash.XxHash64.hash(0, stranger[20..][0..std.mem.readInt(u32, stranger[8..12], .little)]), .little);
        const apart = try testCompileWith(&c, user, .c, &.{ "-O2", "-S" }, stranger[0 .. stranger.len / 2]);
        try testing.expect(std.mem.find(u8, apart, "step") != null and std.mem.find(u8, apart, "sig_lto") == null);
        // And damaged ones are an error.
        list.items[30] ^= 1;
        try testing.expectError(error.Failed, testCompileWith(&c, user, .c, &.{ "-O2", "-S" }, list.items));
    }
}

test "C for Visual C++: the functions it knows itself" {
    const source =
        \\long _InterlockedExchangeAdd(long volatile *, long);
        \\void *_InterlockedCompareExchangePointer(void *volatile *, void *, void *);
        \\unsigned char _BitScanReverse(unsigned long *, unsigned long);
        \\unsigned char _interlockedbittestandset(long volatile *, long);
        \\unsigned int _rotl(unsigned int, int);
        \\void _ReadWriteBarrier(void);
        \\long add(long volatile *p) { return _InterlockedExchangeAdd(p, 3) + _InterlockedIncrement(p) + _InterlockedOr(p, 8); }
        \\void *swap(void *volatile *p, void *a, void *b) { return _InterlockedCompareExchangePointer(p, a, b); }
        \\unsigned long high(unsigned long x) { unsigned long n; return _BitScanReverse(&n, x) ? n : 32; }
        \\int lock(long volatile *p) { _ReadWriteBarrier(); return _interlockedbittestandset(p, 40); }
        \\unsigned turn(unsigned x) { return _rotl(x, 5); }
        \\
    ;
    for ([_][]const u8{ "x86_64-windows-msvc", "x86-windows-msvc", "aarch64-windows-msvc" }) |triple| {
        errdefer std.debug.print("for {s}\n", .{triple});
        var c: Case = try .init(triple);
        defer c.deinit();
        const text = try testCompile(&c, source, .c, &.{ "-O2", "-S" });
        try testing.expect(std.mem.find(u8, text, "Interlocked") == null);
        try testing.expect(std.mem.find(u8, text, "interlockedbit") == null and std.mem.find(u8, text, "BitScan") == null and std.mem.find(u8, text, "Barrier") == null);
    }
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
        .{ "aarch64_be-linux-musl", "\x01\x02\x03\x04\x05\x06\x07\x08", "\x12\x34\x56\x78", "\x00\x41\x00\x00" },
        .{ "armeb-linux-musleabihf", "\x01\x02\x03\x04\x05\x06\x07\x08", "\x12\x34\x56\x78", "\x00\x41\x00\x00" },
        .{ "riscv64be-linux-musl", "\x01\x02\x03\x04\x05\x06\x07\x08", "\x12\x34\x56\x78", "\x00\x41\x00\x00" },
        .{ "riscv32be-linux-musl", "\x01\x02\x03\x04\x05\x06\x07\x08", "\x12\x34\x56\x78", "\x00\x41\x00\x00" },
        .{ "mipsel-linux-musl", "\x08\x07\x06\x05\x04\x03\x02\x01", "\x41\x23\x78\x56", "\x41\x00\x00\x00" },
    }) |t| {
        var c: Case = try .init(t[0]);
        defer c.deinit();
        const object = try testCompile(&c, source, .c, &.{ "-O2", "-c" });
        inline for (.{ t[1], t[2], t[3] }) |bytes| try testing.expect(std.mem.find(u8, object, bytes) != null);
    }
}

test "RISC-V with the highest byte first: structs, floats and pairs on the stack and in registers" {
    const source =
        \\struct odd { char c[3]; };
        \\struct tail { short s[3]; };
        \\struct pair { float f; short s; };
        \\extern int far(long, long, long, long, long, long, long, long, struct odd, struct tail, short, float, long long, struct odd);
        \\int near(long a, long b, long c, long d, long e, long f, long g, long h, struct odd o, struct tail t, short s, float x, long long n, struct odd p) {
        \\    return far(h, g, f, e, d, c, b, a, p, t, s + 1, x + 1, n / 3, o) + o.c[2] + t.s[2] + s + (int)x + (int)n + p.c[0];
        \\}
        \\struct odd turn(struct odd o) { char c = o.c[0]; o.c[0] = o.c[2]; o.c[2] = c; return o; }
        \\struct pair twice(struct pair p) { p.f *= 2; p.s *= 2; return p; }
        \\_Float16 half(_Float16 a, _Float16 b) { return a * b; }
        \\struct one { _Float16 h; } small(struct one o) { o.h += 1; return o; }
        \\char swap(char *p, char c) { return __atomic_exchange_n(p, c, __ATOMIC_SEQ_CST); }
        \\
    ;
    inline for (.{ "riscv64be-linux-musl", "riscv32be-linux-musl", "riscv64be-linux-muslsf", "riscv32be-freestanding-none" }) |triple| {
        for ([_][]const u8{ "-O0", "-O2" }) |level| {
            errdefer std.debug.print("{s} {s}\n", .{ triple, level });
            var c: Case = try .init(triple);
            defer c.deinit();
            const object = try testCompile(&c, source, .c, &.{ level, "-c" });
            // The highest byte of the header first, and the instruction `ret` as everywhere.
            try testing.expect(object[5] == 2 and std.mem.find(u8, object, "\x67\x80\x00\x00") != null);
            var t: Case = try .init(triple);
            defer t.deinit();
            const text = try testCompile(&t, source, .c, &.{ level, "-S" });
            try testing.expect(std.mem.find(u8, text, "\t.insn 4, 0x") != null and std.mem.find(u8, text, "\t.word 0x") == null);
        }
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

test "C: thread-local variables where a function finds them" {
    const source =
        \\_Thread_local int mine = 5;
        \\static _Thread_local char zeros[20];
        \\extern _Thread_local int theirs;
        \\int *place(void) { static _Thread_local long own = 7; own++; mine++; zeros[own]++; return &theirs; }
        \\
    ;
    inline for (.{ "x86_64-openbsd-none", "aarch64-openbsd-none", "arm-linux-android", "aarch64-linux-ohos" }) |triple| {
        for ([_][]const u8{ "-O0", "-O2" }) |level| {
            var c: Case = try .init(triple);
            defer c.deinit();
            const text = try testCompile(&c, source, .c, &.{ level, "-S", "-fPIC", "-femulated-tls" });
            for ([_][]const u8{ "__emutls_get_address", "__emutls_v.mine:", "__emutls_t.mine:", "__emutls_v.zeros:", "__emutls_v.theirs" }) |x| try testing.expect(std.mem.find(u8, text, x) != null);
            for ([_][]const u8{ "__emutls_t.zeros", "__emutls_v.theirs:", "tls_object" }) |x| try testing.expect(std.mem.find(u8, text, x) == null);
            _ = try testCompile(&c, source, .c, &.{ level, "-c", "-fPIC", "-femulated-tls" });
        }
    }
}

test "C: typedefs with a smaller alignment are read in parts where the processor wants that" {
    const source =
        \\typedef unsigned u32u __attribute__((aligned(1)));
        \\typedef unsigned u32h __attribute__((aligned(2)));
        \\unsigned get(const void *p) { return *(const u32u *)p; }
        \\void put(u32u *p, unsigned v) { *p = v; }
        \\unsigned half(const u32h *p) { return p[1]; }
        \\
    ;
    // The bits that say which instruction it is and what they are: for a load of one byte, of two, and
    // of four, which must not be there.
    const Load = struct { u32, u32 };
    const tests = [_]struct { []const u8, []const u8, [3]Load }{
        .{ "riscv64-linux-musl", "", .{ .{ 0x707f, 0x4003 }, .{ 0x707f, 0x5003 }, .{ 0x307f, 0x2003 } } },
        .{ "mips-linux-musl", "", .{ .{ 0xfc000000, 0x90000000 }, .{ 0xfc000000, 0x94000000 }, .{ 0xfc000000, 0x8c000000 } } },
        .{ "sparc64-linux-gnu", "", .{ .{ 0xc1f80000, 0xc0080000 }, .{ 0xc1f80000, 0xc0100000 }, .{ 0xc1f80000, 0xc0000000 } } },
        .{ "arm-linux-gnueabihf", "-mno-unaligned-access", .{ .{ 0x0c500000, 0x04500000 }, .{ 0x0e1000f0, 0x001000b0 }, .{ 0x0c500000, 0x04100000 } } },
        .{ "aarch64-linux-gnu", "-mstrict-align", .{ .{ 0xffc00000, 0x39400000 }, .{ 0xffc00000, 0x79400000 }, .{ 0xffc00000, 0xb9400000 } } },
    };
    for (tests) |t| {
        for ([_][]const u8{ "-O0", "-O2" }) |level| {
            var c: Case = try .init(t[0]);
            defer c.deinit();
            const text = try testCompile(&c, source, .c, if (t[1].len == 0) &.{ level, "-S", "-fomit-frame-pointer" } else &.{ level, "-S", "-fomit-frame-pointer", t[1] });
            errdefer std.debug.print("{s} {s}:\n{s}\n", .{ t[0], level, text });
            var seen: [3]bool = @splat(false);
            var words = std.mem.tokenizeAny(u8, text[0 .. std.mem.find(u8, text, ".section\t.debug") orelse text.len], " \t\n");
            while (words.next()) |word| {
                if (word.len != 10 or !std.mem.startsWith(u8, word, "0x")) continue;
                const n = try std.fmt.parseInt(u32, word[2..], 16);
                for (&seen, t[2]) |*s, x| s.* = s.* or n & x[0] == x[1];
            }
            // Without the optimizer there are variables in the frame.
            try testing.expect(seen[0] and seen[1] and (!seen[2] or level[2] == '0'));
        }
    }
}

test "MIPS and PowerPC: where the table of addresses comes from" {
    inline for (.{
        .{ "mips-linux-musl", "%hi(_gp_disp+" },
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

const recipes_test = @import("recipes_test.sig");

test "C with arm_neon.h and arm_fp16.h: every function, and programs" {
    inline for (.{ "aarch64-linux-gnu", "aarch64-macos-none", "aarch64-windows-gnu" }) |triple| {
        for ([_][]const []const u8{ &.{ "-O0", "-c" }, &.{ "-O2", "-c" } }) |args| {
            for ([_]struct { []const u8, usize }{ .{ "arm_neon.h", 4287 }, .{ "arm_fp16.h", 89 } }) |h| {
                var c: Case = try .init(triple);
                defer c.deinit();
                const arena = c.arena.allocator();
                const path = try std.fmt.allocPrint(arena, "lib/include/{s}", .{h[0]});
                const text = try Io.Dir.cwd().readFileAlloc(testing.io, path, arena, .unlimited);
                const made = try recipes_test.calls(arena, h[0], text);
                try testing.expectEqual(h[1], made.count);
                _ = try testCompile(&c, made.source, .c, args);
            }
            var c: Case = try .init(triple);
            defer c.deinit();
            _ = try testCompile(&c, recipes_test.program, .c, args);
        }
    }
}

test "C with arm_sve.h: every function, and programs" {
    for ([_]struct { []const u8, []const u8, usize }{ .{ "aarch64-linux-gnu", "-O0", 1 }, .{ "aarch64-linux-gnu", "-O2", 1 }, .{ "aarch64-macos-none", "-O2", 8 } }) |x| {
        for ([_]struct { []const u8, usize }{ .{ "arm_sve.h", 7728 }, .{ "arm_neon_sve_bridge.h", 36 } }) |h| {
            var c: Case = try .init(x[0]);
            defer c.deinit();
            const arena = c.arena.allocator();
            const text = try Io.Dir.cwd().readFileAlloc(testing.io, try std.fmt.allocPrint(arena, "lib/include/{s}", .{h[0]}), arena, .unlimited);
            const made = try recipes_test.callsScalable(arena, h[0], text, 0, x[2]);
            try testing.expectEqual(h[1] / x[2], made.count);
            _ = try testCompile(&c, made.source, .c, &.{ x[1], "-c" });
        }
        var c: Case = try .init(x[0]);
        defer c.deinit();
        _ = try testCompile(&c, recipes_test.program_sve, .c, &.{ x[1], "-c" });
        _ = try testCompile(&c, recipes_test.program_sized, .c, &.{ x[1], "-c", "-msve-vector-bits=512" });
    }
}

test "C with arm_sve.h: what is wrong is said, and the processor's macros" {
    for (recipes_test.wrong_sve) |x| {
        var c: Case = try .init("aarch64-linux-gnu");
        defer c.deinit();
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.c", .data = x[0] });
        const in = try std.fmt.allocPrint(c.arena.allocator(), ".sig-cache/tmp/{s}/a.c", .{&tmp.sub_path});
        var j = c.job(.c, &.{ in, "-c", "-o", "never" });
        try testing.expectError(error.Failed, compile(&j));
        for (j.messages.items) |m| {
            if (std.mem.find(u8, m.text, x[1]) != null) break;
        } else return error.WrongMessage;
    }
    var c: Case = try .init("aarch64-linux-gnu");
    defer c.deinit();
    _ = try testCompile(&c, "#ifdef __ARM_FEATURE_SVE\n#error \"no\"\n#endif\nint f(void) { return 1; }\n", .c, &.{"-c"});
    var d: Case = try .init("aarch64-linux-gnu");
    defer d.deinit();
    d.target.cpu.features.addFeature(@backingInt(std.Target.aarch64.Feature.sve2));
    d.target.cpu.features.populateDependencies(d.target.cpu.arch.allFeaturesList());
    _ = try testCompile(&d, "#if !__ARM_FEATURE_SVE || !__ARM_FEATURE_SVE2 || defined __ARM_FEATURE_SVE2p1\n#error \"no\"\n#endif\nint f(void) { return 1; }\n", .c, &.{"-c"});
}

/// NEON as processors with ARMv7 have it, or with ARMv8.
fn addNeon(target: *std.Target, v8: bool) void {
    for ([_]std.Target.arm.Feature{ .neon, .vfp4 }) |f| target.cpu.features.addFeature(@backingInt(f));
    if (v8) for ([_]std.Target.arm.Feature{ .v8, .fp_armv8 }) |f| target.cpu.features.addFeature(@backingInt(f));
    target.cpu.features.populateDependencies(target.cpu.arch.allFeaturesList());
}

test "C with arm_neon.h on 32-bit ARM: every function, and programs" {
    inline for (.{ "arm-linux-gnueabihf", "thumb-linux-musleabihf", "arm-linux-gnueabi" }, 0..) |triple, k| for ([_]bool{ false, true }) |v8| {
        for ([_][]const []const u8{ &.{ "-O0", "-c" }, &.{ "-O2", "-c" } }, 0..) |args, level| {
            var c: Case = try .init(triple);
            defer c.deinit();
            addNeon(&c.target, v8);
            _ = try testCompile(&c, recipes_test.program32, .c, args);
            // In short: each instruction set and each calling convention with ARMv8, and ARMv7 once.
            if (!recipes_test.every_combination and !(if (v8) level == (k + 1) % 2 else k == 0 and level == 0)) continue;
            const text = try Io.Dir.cwd().readFileAlloc(testing.io, "lib/include/arm_neon.h", c.arena.allocator(), .unlimited);
            const made = try recipes_test.calls32(c.arena.allocator(), text, v8);
            try testing.expectEqual(@as(usize, if (v8) 2163 else 2087), made.count);
            _ = try testCompile(&c, made.source, .c, args);
        }
    };
    // Without NEON it says so.
    var c: Case = try .init("arm-linux-gnueabi");
    defer c.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.c", .data = "#include <arm_neon.h>\n" });
    const in = try std.fmt.allocPrint(c.arena.allocator(), ".sig-cache/tmp/{s}/a.c", .{&tmp.sub_path});
    var j = c.job(.c, &.{ in, "-c", "-o", "never" });
    try testing.expectError(error.Failed, compile(&j));
    for (j.messages.items) |m| {
        if (std.mem.find(u8, m.text, "no NEON") != null) break;
    } else return error.WrongMessage;
}

fn withVectors(c: *Case) void {
    for ([_]std.Target.wasm.Feature{ .simd128, .relaxed_simd }) |f| c.target.cpu.features.addFeature(@backingInt(f));
}

test "C with wasm_simd128.h: every function, and programs" {
    inline for (.{ "wasm32-wasi-musl", "wasm64-freestanding-none" }) |triple| {
        for ([_][]const []const u8{ &.{ "-O0", "-c" }, &.{ "-O2", "-c" } }) |args| {
            var c: Case = try .init(triple);
            defer c.deinit();
            withVectors(&c);
            const text = try Io.Dir.cwd().readFileAlloc(testing.io, "lib/include/wasm_simd128.h", c.arena.allocator(), .unlimited);
            const made = try recipes_test.calls(c.arena.allocator(), "wasm_simd128.h", text);
            try testing.expectEqual(330, made.count);
            _ = try testCompile(&c, made.source, .c, args);
            _ = try testCompile(&c, recipes_test.wasm_program, .c, args);
        }
    }
}

test "C with arm_neon.h and wasm_simd128.h: what is wrong is said" {
    for (recipes_test.wrong ++ recipes_test.wasm_wrong, 0..) |x, k| {
        const is_wasm = k >= recipes_test.wrong.len;
        var c: Case = if (is_wasm) try .init("wasm32-wasi-musl") else try .init("aarch64-linux-gnu");
        defer c.deinit();
        if (is_wasm) withVectors(&c);
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.c", .data = x[0] });
        const in = try std.fmt.allocPrint(c.arena.allocator(), ".sig-cache/tmp/{s}/a.c", .{&tmp.sub_path});
        var j = c.job(.c, &.{ in, "-c", "-o", "never" });
        try testing.expectError(error.Failed, compile(&j));
        for (j.messages.items) |m| {
            if (std.mem.find(u8, m.text, x[1]) != null) break;
        } else return error.WrongMessage;
    }
}

test "C: headers of vectors that are not done say so, and no macro promises them" {
    inline for (.{
        .{ "aarch64-linux-gnu", "arm_sme.h", "not supported yet", "__ARM_FEATURE_SME" },
        .{ "riscv64-linux-musl", "riscv_vector.h", "not supported yet", "__riscv_v_intrinsic" },
        .{ "loongarch64-linux-musl", "lsxintrin.h", "not supported yet", "__loongarch_sx" },
        .{ "loongarch64-linux-musl", "lasxintrin.h", "not supported yet", "__loongarch_asx" },
        .{ "s390x-linux-musl", "vecintrin.h", "not supported yet", "__VEC__" },
        .{ "mips64el-linux-musl", "msa.h", "not supported yet", "__mips_msa" },
        .{ "powerpc64le-linux-musl", "altivec.h", "not enabled", "__ALTIVEC__" },
    }) |x| {
        var c: Case = try .init(x[0]);
        defer c.deinit();
        _ = try testCompile(&c, "#ifdef " ++ x[3] ++ "\n#error \"no\"\n#endif\nint f(void) { return 1; }\n", .c, &.{"-c"});
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.c", .data = "#include <" ++ x[1] ++ ">\n" });
        const in = try std.fmt.allocPrint(c.arena.allocator(), ".sig-cache/tmp/{s}/a.c", .{&tmp.sub_path});
        var j = c.job(.c, &.{ in, "-c", "-o", "never" });
        try testing.expectError(error.Failed, compile(&j));
        for (j.messages.items) |m| {
            if (std.mem.find(u8, m.text, x[2]) != null) break;
        } else return error.WrongMessage;
    }
}

test {
    _ = @import("packages.sig");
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
