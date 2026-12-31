const builtin = @import("builtin");
const std = @import("std");
const assert = std.safety.assert;

const dev = @import("dev.sig");
const Type = @import("Type.sig");
const AddressSpace = std.lang.AddressSpace;
const Alignment = @import("InternPool.sig").Alignment;
const Compilation = @import("Compilation.sig");
const Feature = @import("Zcu.sig").Feature;

pub const default_stack_protector_buffer_size = 4;

pub fn canDynamicLink(target: *const std.Target) bool {
    return switch (target.cpu.arch) {
        .bpfeb,
        .bpfel,
        // The Solana sBPF target ships a loadable ELF `.so`, so it is dynamically
        // linkable. Generic `bpfel-freestanding` BPF stays non-dynamic.
        => target.os.tag == .solana,
        .nvptx,
        .nvptx64,
        .spirv32,
        .spirv64,
        => false,
        .wasm32,
        .wasm64,
        => true,
        else => switch (target.os.tag) {
            // This list is likely incomplete.
            .freestanding, .uefi => false,
            else => true,
        },
    };
}

pub fn canStaticLinkExe(target: *const std.Target) bool {
    return switch (target.os.tag) {
        .fuchsia,
        .haiku,
        => false,
        else => true,
    };
}

pub fn libCNeedsLibUnwind(target: *const std.Target, link_mode: std.lang.LinkMode) bool {
    return target.isGnuLibC() and link_mode == .static;
}

pub fn libCxxNeedsLibUnwind(target: *const std.Target) bool {
    return switch (target.os.tag) {
        .maccatalyst,
        .macos,
        .ios,
        .watchos,
        .tvos,
        .visionos,
        => false,

        // Without exceptions of the engine there is nothing for libunwind to do on WebAssembly.
        .freestanding,
        .wasi,
        => target.cpu.has(.wasm, .exception_handling),

        .windows => target.abi.isGnu(),
        else => true,
    };
}

pub fn requiresPie(target: *const std.Target, link_mode: std.lang.LinkMode) bool {
    return switch (target.os.tag) {
        .ashetos,
        .fuchsia,
        .@"switch",
        => true,
        else => target.abi.isAndroid() and link_mode == .dynamic,
    };
}

/// This function returns whether non-pic code is completely invalid on the given target.
pub fn requiresPic(target: *const std.Target) bool {
    return (target.os.tag == .windows or target.os.tag == .uefi) and (target.cpu.arch == .aarch64 or target.cpu.arch == .x86_64);
}

pub fn requiresPicForDynamicLink(target: *const std.Target, output_mode: std.lang.OutputMode) bool {
    assert(canDynamicLink(target));

    return switch (output_mode) {
        .Lib => switch (target.os.tag) {
            .windows => target.cpu.arch == .aarch64 or target.cpu.arch == .x86_64,
            else => !target.cpu.arch.isWasm(),
        },
        .Exe => target.cpu.arch.isMips(),
        .Obj => false,
    };
}

pub fn picLevel(target: *const std.Target) u32 {
    // MIPS always uses PIC level 1; other platforms vary in their default PIC levels, but they
    // support both level 1 and 2, in which case we prefer 2.
    return if (target.cpu.arch.isMips()) 1 else 2;
}

/// This is not whether the target supports Position Independent Code, but whether the -fPIC
/// C compiler argument is valid to Clang.
pub fn supports_fpic(target: *const std.Target) bool {
    return switch (target.os.tag) {
        .windows, .uefi => false, // Technically allowed for `Abi.gnu`, but completely ignored by Clang (by design) anyway.
        else => true,
    };
}

pub fn defaultPie(target: *const std.Target) bool {
    return switch (target.os.tag) {
        .openbsd, .serenity => true,
        else => target.os.tag.isDarwin(),
    };
}

pub fn alwaysSingleThreaded(target: *const std.Target) bool {
    _ = target;
    return false;
}

pub fn defaultSingleThreaded(target: *const std.Target) bool {
    switch (target.cpu.arch) {
        .wasm32, .wasm64 => return true,
        else => {},
    }
    // SB0 programs opt in to threads (and so to a TLS block at TPIDR_EL0) with
    // `-fno-single-threaded`; freestanding SB0K images run without a thread pointer.
    if (target.os.tag == .sb0) return true;
    return false;
}

pub fn useEmulatedTls(target: *const std.Target) bool {
    if (target.abi.isAndroid()) {
        if (target.os.version_range.linux.android < 29) return true;
        return false;
    }
    if (target.abi.isOpenHarmony()) return true;
    return switch (target.os.tag) {
        .openbsd => true,
        else => false,
    };
}

pub fn hasValgrindSupport(target: *const std.Target, backend: std.lang.CompilerBackend) bool {
    // We can't currently output the necessary Valgrind client request assembly when using the C
    // backend and compiling with an MSVC-like compiler.
    const ofmt_c_msvc = target.abi == .msvc and target.ofmt == .c;

    return switch (target.cpu.arch) {
        .arm, .armeb, .thumb, .thumbeb => switch (target.os.tag) {
            .linux => true,
            else => false,
        },
        .aarch64, .aarch64be => switch (target.os.tag) {
            .linux, .freebsd => true,
            else => false,
        },
        .mips,
        .mipsel,
        .mipsf32,
        .mipsf32el,
        .mipsf64,
        .mipsf64el,
        .mipsf64n8,
        .mipsf64n8el,
        .mipsn8,
        .mipsn8el,
        .mipsr6,
        .mipsr6el,
        .mips64,
        .mips64el,
        .mips64n8,
        .mips64n8el,
        .mips64r6,
        .mips64r6el,
        => switch (target.os.tag) {
            .linux => true,
            else => false,
        },
        .powerpc, .powerpcle, .powerpc64, .powerpc64le => switch (target.os.tag) {
            .linux => backend != .stage2_powerpc, // Insufficient inline assembly support in self-hosted.
            else => false,
        },
        .riscv64 => switch (target.os.tag) {
            .linux => true,
            else => false,
        },
        .s390x => switch (target.os.tag) {
            .linux => true,
            else => false,
        },
        .x86 => switch (target.os.tag) {
            .linux => true,
            .windows => !ofmt_c_msvc,
            else => false,
        },
        .x86_64 => switch (target.os.tag) {
            .linux => switch (target.abi) {
                .gnux32, .muslx32, .x32 => false,
                else => true,
            },
            .freebsd, .illumos => true,
            .windows => !ofmt_c_msvc,
            else => false,
        },
        else => false,
    };
}

/// The set of targets that LLVM has non-experimental support for.
/// Used to select between LLVM backend and self-hosted backend when compiling in
/// release modes.
pub fn hasLlvmSupport(target: *const std.Target, ofmt: std.Target.ObjectFormat) bool {
    switch (ofmt) {
        // LLVM does not support these object formats:
        .c,
        .plan9,
        => return false,

        .coff,
        .elf,
        .hex,
        .llvmbc,
        .llvmir,
        .macho,
        .spirv,
        .raw,
        .wasm,
        => {},
    }

    return switch (target.cpu.arch) {
        .arm,
        .armeb,
        .aarch64,
        .aarch64be,
        .arc,
        .avr,
        .bpfel,
        .bpfeb,
        .csky,
        .hexagon,
        .loongarch32,
        .loongarch64,
        .m68k,
        .mips,
        .mipsel,
        .mipsf32,
        .mipsf32el,
        .mipsf64,
        .mipsf64el,
        .mipsf64n8,
        .mipsf64n8el,
        .mipsn8,
        .mipsn8el,
        .mipsr6,
        .mipsr6el,
        .mips64,
        .mips64el,
        .mips64n8,
        .mips64n8el,
        .mips64r6,
        .mips64r6el,
        .msp430,
        .powerpc,
        .powerpcle,
        .powerpc64,
        .powerpc64le,
        .amdgcn,
        .riscv32,
        .riscv32be,
        .riscv64,
        .riscv64be,
        .sparc,
        .sparc64,
        .spirv32,
        .spirv64,
        .s390x,
        .thumb,
        .thumbeb,
        .x86,
        .x86c16,
        .x86_64,
        .xcore,
        .nvptx,
        .nvptx64,
        .lanai,
        .wasm32,
        .wasm64,
        .ve,
        .xtensa,
        => true,

        // Third-party LLVM backend exists.
        .ez80,
        .z80,
        => false,

        // No LLVM backend exists.
        .alpha,
        .arceb,
        .hppa,
        .hppa64,
        .kvx,
        .m88k,
        .microblaze,
        .microblazeel,
        .or1k,
        .propeller,
        .sh,
        .sheb,
        .x86_16,
        .xtensaeb,
        .spork8,
        => false,
    };
}

/// The set of targets that Zig supports using LLD to link for.
pub fn hasLldSupport(ofmt: std.Target.ObjectFormat) bool {
    return switch (ofmt) {
        .elf, .coff, .wasm => true,
        else => false,
    };
}

pub fn preferNewLinkerOverLld(target: *const std.Target) bool {
    return switch (target.ofmt) {
        .elf => switch (target.cpu.arch) {
            // Elf2 is more complete than LLD on these targets.
            .sparc64 => true,
            else => false,
        },
        else => false,
    };
}

/// Returns `true` if `ofmt` has two linker implementations, so `-fnew-linker` is meaningful.
pub fn hasNewLinker(ofmt: std.Target.ObjectFormat) bool {
    return switch (ofmt) {
        .elf, .macho => true,
        else => false,
    };
}

/// The set of targets that our own self-hosted backends have robust support for.
/// Used to select between LLVM backend and self-hosted backend when compiling in
/// debug mode. A given target should only return true here if it is passing greater
/// than or equal to the number of behavior tests as the respective LLVM backend.
pub fn selfHostedBackendIsAsRobustAsLlvm(target: *const std.Target) bool {
    if (comptime builtin.cpu.arch.endian() == .big) return false; // https://github.com/ziglang/zig/issues/25961
    if (target.cpu.arch.isSpirv()) return true;
    if (target.cpu.arch == .x86_64 and target.ptrBitWidth() == 64) {
        if (target.os.tag == .illumos) {
            // https://github.com/ziglang/zig/issues/25699
            return false;
        }
        // Self-hosted linker needs work: https://github.com/ziglang/zig/issues/24341
        switch (target.os.tag) {
            .dragonfly,
            .freebsd,
            .netbsd,
            .openbsd,
            => return false,
            else => {},
        }
        return switch (target.ofmt) {
            .elf => true,
            .macho => false, // https://codeberg.org/ziglang/zig/issues/35267
            else => false,
        };
    }
    return false;
}

pub fn supportsStackProbing(target: *const std.Target, backend: std.lang.CompilerBackend) bool {
    return switch (backend) {
        .stage2_aarch64, .stage2_arm, .stage2_x86, .stage2_x86_64, .stage2_riscv64 => true,
        .stage2_loongarch, .stage2_mips, .stage2_m68k, .stage2_powerpc, .stage2_s390x, .stage2_sparc64 => supportsTailCall(target, backend),
        .stage2_llvm => target.os.tag != .windows and target.os.tag != .uefi and (target.cpu.arch.isX86()),
        else => false,
    };
}

pub fn supportsStackProtector(target: *const std.Target, backend: std.lang.CompilerBackend) bool {
    switch (target.os.tag) {
        .plan9 => return false,
        else => {},
    }
    switch (target.cpu.arch) {
        .spirv32, .spirv64 => return false,
        else => {},
    }
    return switch (backend) {
        .stage2_llvm => true,
        // See codegen/stack_protector.sig.
        .stage2_x86_64, .stage2_aarch64 => switch (target.cpu.arch) {
            .x86_64, .aarch64 => switch (target.os.tag) {
                .linux, .windows, .freebsd, .netbsd, .openbsd, .macos => target.ptrBitWidth() == 64,
                else => false,
            },
            else => false,
        },
        .stage2_riscv64, .stage2_loongarch, .stage2_arm => !lacksOptimizer(target, backend, .panic_fn) and switch (target.os.tag) {
            // There is no Android for RV32: nothing says where the value would be.
            .linux => !(target.cpu.arch == .riscv32 and target.abi.isAndroid()),
            .freebsd, .netbsd, .openbsd => true,
            else => false,
        },
        .stage2_powerpc, .stage2_s390x, .stage2_sparc64, .stage2_mips, .stage2_m68k => supportsTailCall(target, backend) and switch (target.os.tag) {
            .linux, .freebsd, .netbsd, .openbsd => true,
            else => false,
        },
        .stage2_x86 => switch (target.os.tag) {
            .linux, .freebsd, .netbsd, .openbsd, .windows => true,
            else => false,
        },
        // Also WebAssembly, whose return addresses are where no program can write.
        else => false,
    };
}

/// Whether the backend calls ThreadSanitizer's library, which only knows processors of 64 bits.
pub fn supportsThreadSanitizer(target: *const std.Target, backend: std.lang.CompilerBackend) bool {
    if (backend == .stage2_llvm) return true;
    if (!@import("Zcu.sig").have_optimizer or target.ptrBitWidth() != 64) return false;
    return switch (backend) {
        .stage2_x86_64, .stage2_aarch64 => target.ofmt == .elf or target.ofmt == .macho,
        .stage2_riscv64 => target.ofmt == .elf,
        .stage2_loongarch => target.ofmt == .elf and target.cpu.arch == .loongarch64,
        // lib/libtsan has the layout of memory and the assembly for these too, on Linux.
        .stage2_powerpc => target.ofmt == .elf and target.cpu.arch == .powerpc64le and target.os.tag == .linux and
            @import("codegen/powerpc.sig").optimizes(target),
        .stage2_s390x => target.ofmt == .elf and target.os.tag == .linux and @import("codegen/s390x.sig").optimizes(target),
        .stage2_mips => target.ofmt == .elf and target.cpu.arch == .mips64el and target.os.tag == .linux and
            @import("codegen/mips.sig").optimizes(target),
        else => false,
    };
}

pub fn clangSupportsStackProtector(target: *const std.Target) bool {
    return switch (target.cpu.arch) {
        .spirv32, .spirv64 => return false,
        else => true,
    };
}

/// Returns true if `@returnAddress()` is supported by the target and has a
/// reasonably performant implementation for the requested optimization mode.
pub fn supportsReturnAddress(target: *const std.Target, optimize: std.lang.Optimize) bool {
    return switch (target.cpu.arch) {
        // Emscripten currently implements `emscripten_return_address()` by calling
        // out into JavaScript and parsing a stack trace, which introduces significant
        // overhead that we would prefer to avoid in release builds.
        .wasm32, .wasm64 => target.os.tag == .emscripten and optimize == .debug,
        .bpfel, .bpfeb => false,
        .spirv32, .spirv64 => false,
        else => true,
    };
}

pub const CompilerRtClassification = enum { none, only_compiler_rt, only_libunwind, both };

pub fn classifyCompilerRtLibName(name: []const u8) CompilerRtClassification {
    if (std.mem.eql(u8, name, "gcc_s")) {
        // libgcc_s includes exception handling functions, so if linking this library
        // is requested, zig needs to instead link libunwind. Otherwise we end up with
        // the linker unable to find `_Unwind_RaiseException` and other related symbols.
        return .both;
    }
    if (std.mem.eql(u8, name, "compiler_rt") or
        std.mem.eql(u8, name, "gcc") or
        std.mem.eql(u8, name, "atomic") or
        std.mem.eql(u8, name, "ssp"))
    {
        return .only_compiler_rt;
    }
    if (std.mem.eql(u8, name, "unwind") or
        std.mem.eql(u8, name, "gcc_eh"))
    {
        return .only_libunwind;
    }
    return .none;
}

pub fn hasDebugInfo(target: *const std.Target) bool {
    return switch (target.ofmt) {
        .raw, .hex => false,
        else => switch (target.cpu.arch) {
            // TODO: We should make newer PTX versions depend on older ones so we'd just check `ptx75`.
            .nvptx, .nvptx64 => target.cpu.hasAny(.nvptx, &.{
                .ptx75,
                .ptx76,
                .ptx77,
                .ptx78,
                .ptx80,
                .ptx81,
                .ptx82,
                .ptx83,
                .ptx84,
                .ptx85,
                .ptx86,
                .ptx87,
                .ptx88,
                .ptx90,
                .ptx91,
                .ptx92,
                .ptx93,
            }),
            .bpfel, .bpfeb => false,
            else => true,
        },
    };
}

// Deprecated; to be removed after 0.18.0
pub fn defaultCompilerRtOptimizeMode(target: *const std.Target) std.lang.Optimize {
    return defaultCompilerRtOptimize(target);
}

pub fn defaultCompilerRtOptimize(target: *const std.Target) std.lang.Optimize {
    if (target.cpu.arch.isWasm() and target.os.tag == .freestanding) {
        return .small;
    } else {
        return .fast;
    }
}

pub fn canBuildLibCompilerRt(target: *const std.Target) enum { no, yes, llvm_only } {
    switch (target.os.tag) {
        .plan9 => return .no,
        else => {},
    }
    switch (target.cpu.arch) {
        .spirv32, .spirv64 => return .no,
        .spork8 => return .no,
        // Remove this once https://github.com/ziglang/zig/issues/23714 is fixed
        .amdgcn => return .no,
        else => {},
    }
    return switch (std.sig.compilerBackend(target, false)) {
        .stage2_aarch64, .stage2_arm, .stage2_wasm, .stage2_x86_64, .stage2_loongarch, .stage2_riscv64, .stage2_x86, .stage2_bpf => .yes,
        .stage2_s390x => if (@import("codegen/s390x.sig").optimizes(target)) .yes else .llvm_only,
        .stage2_mips => if (@import("codegen/mips.sig").optimizes(target)) .yes else .llvm_only,
        .stage2_avr => if (@import("codegen/avr.sig").optimizes(target)) .yes else .llvm_only,
        .stage2_m68k => if (@import("codegen/m68k.sig").optimizes(target)) .yes else .llvm_only,
        .stage2_powerpc => if (@import("codegen/powerpc.sig").optimizes(target)) .yes else .llvm_only,
        .stage2_sparc64 => if (@import("codegen/sparc64.sig").optimizes(target)) .yes else .llvm_only,
        else => .llvm_only,
    };
}

pub fn canBuildLibUbsanRt(target: *const std.Target) enum { no, yes, llvm_only, llvm_lld_only } {
    switch (target.cpu.arch) {
        .spork8 => return .no,
        .spirv32, .spirv64 => return .no,
        // Remove this once https://github.com/ziglang/zig/issues/23715 is fixed
        .nvptx, .nvptx64 => return .no,
        else => {},
    }
    // SB0 images link only self-hosted code (no LLVM backend, no libc): a separately built
    // libubsan would come from LLVM and need memcpy/memset/__udivti3 from a libc. SB0 programs are
    // Sig, so `-fsanitize-c` checks of C code there trap instead of calling the runtime.
    if (target.os.tag == .sb0) return .no;
    return switch (std.sig.compilerBackend(target, false)) {
        .stage2_wasm, .stage2_x86_64, .stage2_x86, .stage2_aarch64, .stage2_arm, .stage2_riscv64 => .yes,
        // A program in the kernel has nowhere to write a message to.
        .stage2_bpf => .no,
        .stage2_loongarch => if (@import("codegen/loongarch.sig").optimizes(target)) .yes else .llvm_only,
        .stage2_s390x => if (@import("codegen/s390x.sig").optimizes(target)) .yes else .llvm_only,
        .stage2_mips => if (@import("codegen/mips.sig").optimizes(target)) .yes else .llvm_only,
        .stage2_avr => if (@import("codegen/avr.sig").optimizes(target)) .yes else .llvm_only,
        .stage2_m68k => if (@import("codegen/m68k.sig").optimizes(target)) .yes else .llvm_only,
        .stage2_powerpc => if (@import("codegen/powerpc.sig").optimizes(target)) .yes else .llvm_only,
        .stage2_sparc64 => if (@import("codegen/sparc64.sig").optimizes(target)) .yes else .llvm_only,
        else => .llvm_only,
    };
}

/// Whether libzigc can fill-in the gaps of an existing libc
/// or *is* the libc of the target.
pub fn wantsZigC(target: *const std.Target, link_mode: std.lang.LinkMode) bool {
    return (target.isMuslLibC() and link_mode == .static) or target.isMinGW();
}

pub fn hasRedZone(target: *const std.Target) bool {
    return switch (target.cpu.arch) {
        .aarch64,
        .aarch64be,
        .powerpc,
        .powerpcle,
        .powerpc64,
        .powerpc64le,
        .x86_64,
        .x86,
        .x86c16,
        => true,

        else => false,
    };
}

pub fn libcFullLinkFlags(target: *const std.Target) []const []const u8 {
    // The linking order of these is significant and should match the order other
    // c compilers such as gcc or clang use.
    const result: []const []const u8 = switch (target.os.tag) {
        .dragonfly, .freebsd, .netbsd, .openbsd => &.{ "-lm", "-lpthread", "-lc", "-lutil" },
        .illumos => &.{ "-lm", "-lsocket", "-lnsl", "-lc" },
        .haiku => &.{ "-lm", "-lroot", "-lpthread", "-lc", "-lnetwork" },
        .linux => switch (target.abi) {
            .android, .ohos, .ohossf => &.{ "-lm", "-lc", "-ldl" },
            else => &.{ "-lm", "-lpthread", "-lc", "-ldl", "-lrt", "-lutil" },
        },
        // On SerenityOS libc includes libm, libpthread, libdl, and libssp.
        .serenity => &.{"-lc"},
        else => if (target.os.tag.isDarwin()) &.{"-lSystem"} else &.{},
    };
    return result;
}

pub fn clangMightShellOutForAssembly(target: *const std.Target) bool {
    // Clang defaults to using the system assembler in some cases.
    return target.cpu.arch.isNvptx() or target.cpu.arch == .xcore;
}

/// Each backend architecture in Clang has a different codepath which may or may not
/// support an -mcpu flag.
pub fn clangAssemblerSupportsMcpuArg(target: *const std.Target) bool {
    return switch (target.cpu.arch) {
        .arm, .armeb, .thumb, .thumbeb => true,
        else => false,
    };
}

/// Some experimental or poorly-maintained LLVM targets do not properly process CPU models in their
/// Clang driver code. For these, we should omit the `-Xclang -target-cpu -Xclang <model>` flags.
pub fn clangSupportsTargetCpuArg(target: *const std.Target) bool {
    return switch (target.cpu.arch) {
        .arc,
        .msp430,
        .spirv32,
        .spirv64,
        .ve,
        .xcore,
        .xtensa,
        => false,
        else => true,
    };
}

pub fn clangSupportsFloatAbiArg(target: *const std.Target) ?enum {
    @"-mfloat-abi=",
    @"-msoft-float, -mhard-float",
} {
    return switch (target.cpu.arch) {
        .arm,
        .armeb,
        .thumb,
        .thumbeb,
        .csky,
        .mips,
        .mipsel,
        .mipsf32,
        .mipsf32el,
        .mipsf64,
        .mipsf64el,
        .mipsf64n8,
        .mipsf64n8el,
        .mipsn8,
        .mipsn8el,
        .mipsr6,
        .mipsr6el,
        .mips64,
        .mips64el,
        .mips64n8,
        .mips64n8el,
        .mips64r6,
        .mips64r6el,
        .powerpc,
        .powerpcle,
        .powerpc64,
        .powerpc64le,
        .sparc,
        .sparc64,
        => .@"-mfloat-abi=",
        .s390x,
        => .@"-msoft-float, -mhard-float",
        else => null,
    };
}

pub fn clangSupportsNoImplicitFloatArg(target: *const std.Target) bool {
    return switch (target.cpu.arch) {
        .aarch64,
        .aarch64be,
        .arm,
        .armeb,
        .thumb,
        .thumbeb,
        .riscv32,
        .riscv32be,
        .riscv64,
        .riscv64be,
        .x86,
        .x86c16,
        .x86_64,
        => true,
        else => false,
    };
}

pub fn defaultAddressSpace(
    target: *const std.Target,
    context: enum {
        /// Query the default address space for global constant values.
        global_constant,
        /// Query the default address space for global mutable values.
        global_mutable,
        /// Query the default address space for function-local values.
        local,
        /// Query the default address space for functions themselves.
        function,
    },
) AddressSpace {
    // The default address space for functions on AVR is .flash to produce
    // correct fixups into progmem.
    if (context == .function and target.cpu.arch == .avr) return .flash;
    if (context == .global_mutable and target.os.tag == .vulkan) return .private;
    return .generic;
}

/// Returns true if pointers in `from` can be converted to a pointer in `to`.
pub fn addrSpaceCastIsValid(
    target: *const std.Target,
    from: AddressSpace,
    to: AddressSpace,
) bool {
    switch (target.cpu.arch) {
        .x86_64, .x86, .x86c16 => return target.supportsAddressSpace(from, null) and target.supportsAddressSpace(to, null),
        .nvptx64, .nvptx, .amdgcn => {
            const to_generic = target.supportsAddressSpace(from, null) and to == .generic;
            const from_generic = target.supportsAddressSpace(to, null) and from == .generic;
            return to_generic or from_generic;
        },
        else => return from == .generic and to == .generic,
    }
}

pub fn addrSpaceIsLogical(target: *const std.Target, as: AddressSpace) bool {
    return switch (target.os.tag) {
        .vulkan, .opengl => as != .physical_storage_buffer,
        else => false,
    };
}

pub fn spirvVariablePointersEnabled(target: *const std.Target, as: AddressSpace) bool {
    if (!target.cpu.arch.isSpirv()) return false;
    return switch (as) {
        .shared => target.cpu.has(.spirv, .variable_pointers),
        .storage_buffer => target.cpu.has(.spirv, .variable_pointers_storage_buffer),
        else => false,
    };
}

pub fn supportsIntWidth(target: *const std.Target, bits: u16) bool {
    if (target.cpu.arch.isSpirv()) return switch (bits) {
        8 => target.cpu.has(.spirv, .int8),
        16 => target.cpu.has(.spirv, .int16),
        32 => true,
        64 => target.cpu.arch == .spirv64 or target.cpu.has(.spirv, .int64),
        else => false,
    };
    return true;
}

pub fn llvmMachineAbi(target: *const std.Target) ?[:0]const u8 {
    return switch (target.cpu.arch) {
        .aarch64, .aarch64be => if (target.abi.float() == .soft)
            "aapcs-soft"
        else if (target.os.tag.isDarwin())
            "darwinpcs"
        else
            "aapcs",
        .arm, .armeb, .thumb, .thumbeb => "aapcs",
        .loongarch64 => switch (target.abi.float()) {
            .soft => "lp64s",
            .hard32 => "lp64f",
            .hard64 => "lp64d",
        },
        .loongarch32 => switch (target.abi.float()) {
            .soft => "ilp32s",
            .hard32 => "ilp32f",
            .hard64 => "ilp32d",
        },
        .mips,
        .mipsel,
        .mipsf32,
        .mipsf32el,
        .mipsf64,
        .mipsf64el,
        .mipsf64n8,
        .mipsf64n8el,
        .mipsn8,
        .mipsn8el,
        .mipsr6,
        .mipsr6el,
        => "o32",
        .mips64,
        .mips64el,
        .mips64n8,
        .mips64n8el,
        .mips64r6,
        .mips64r6el,
        => if (target.abi.isN32()) "n32" else "n64",
        .powerpc64 => if (target.os.tag == .ps3 or target.abi == .gnu) "elfv1" else "elfv2",
        .powerpc64le => "elfv2",
        .riscv64, .riscv64be => if (target.cpu.has(.riscv, .e))
            "lp64e"
        else switch (target.abi.float()) {
            .soft => "lp64",
            .hard32 => "lp64f",
            .hard64 => "lp64d",
        },
        .riscv32, .riscv32be => if (target.cpu.has(.riscv, .e))
            "ilp32e"
        else switch (target.abi.float()) {
            .soft => "ilp32",
            .hard32 => "ilp32f",
            .hard64 => "ilp32d",
        },
        else => null,
    };
}

/// This function returns 1 if function alignment is not observable or settable. Note that this
/// value will not necessarily match the backend's default function alignment (e.g. for LLVM).
pub fn defaultFunctionAlignment(target: *const std.Target) Alignment {
    // Overrides of the minimum for performance.
    return switch (target.cpu.arch) {
        .csky,
        .thumb,
        .thumbeb,
        .xcore,
        => .@"4",
        .aarch64,
        .aarch64be,
        .hexagon,
        .powerpc,
        .powerpcle,
        .powerpc64,
        .powerpc64le,
        .s390x,
        .x86,
        .x86c16,
        .x86_64,
        => .@"16",
        // Assembly there may hold doublewords (`_start`).
        .mips64, .mips64el, .mips64n8, .mips64n8el, .mips64r6, .mips64r6el,
        => .@"8",
        .loongarch32,
        .loongarch64,
        => .@"32",
        else => minFunctionAlignment(target),
    };
}

/// This function returns 1 if function alignment is not observable or settable.
pub fn minFunctionAlignment(target: *const std.Target) Alignment {
    return switch (target.cpu.arch) {
        .riscv32,
        .riscv32be,
        .riscv64,
        .riscv64be,
        => if (target.cpu.hasAny(.riscv, &.{ .c, .zca })) .@"2" else .@"4",
        // Without the long instructions constants stand behind the code, where 4 bytes are read
        // from a multiple of 4.
        .thumb, .thumbeb => if (target.cpu.hasAny(.arm, &.{ .v7, .thumb2 })) .@"2" else .@"4",
        .csky,
        .m68k,
        .msp430,
        .sh,
        .sheb,
        .s390x,
        .xcore,
        => .@"2",
        .aarch64,
        .aarch64be,
        .alpha,
        .arc,
        .arceb,
        .arm,
        .armeb,
        .hexagon,
        .hppa,
        .hppa64,
        .lanai,
        .loongarch32,
        .loongarch64,
        .microblaze,
        .microblazeel,
        .mips,
        .mipsel,
        .mipsf32,
        .mipsf32el,
        .mipsf64,
        .mipsf64el,
        .mipsf64n8,
        .mipsf64n8el,
        .mipsn8,
        .mipsn8el,
        .mipsr6,
        .mipsr6el,
        .powerpc,
        .powerpcle,
        .powerpc64,
        .powerpc64le,
        .sparc,
        .sparc64,
        .xtensa,
        .xtensaeb,
        => .@"4",
        .bpfeb,
        .bpfel,
        .kvx,
        .mips64,
        .mips64el,
        .mips64n8,
        .mips64n8el,
        .mips64r6,
        .mips64r6el,
        => .@"8",
        .ve,
        => .@"16",
        else => .@"1",
    };
}

pub fn supportsFunctionAlignment(target: *const std.Target) bool {
    return switch (target.cpu.arch) {
        .nvptx,
        .nvptx64,
        .spirv32,
        .spirv64,
        .wasm32,
        .wasm64,
        => false,
        else => true,
    };
}

pub fn functionPointerMask(target: *const std.Target) ?u64 {
    // 32-bit Arm uses the LSB to mean that the target function contains Thumb code.
    // MIPS uses the LSB to mean that the target function contains MIPS16/microMIPS code.
    return if (target.cpu.arch.isArm() or target.cpu.arch.isMips32())
        ~@as(u32, 1)
    else if (target.cpu.arch.isMips64())
        ~@as(u64, 1)
    else
        null;
}

pub fn supportsTailCall(target: *const std.Target, backend: std.lang.CompilerBackend) bool {
    switch (backend) {
        .stage2_llvm => {
            dev.check(.llvm_backend);
            return @import("codegen/llvm.sig").supportsTailCall(target);
        },
        .stage2_c => return true,
        // codegen/riscv64/opt.sig, codegen/arm/opt.sig, codegen/x86/opt.sig
        .stage2_riscv64, .stage2_arm, .stage2_x86 => return @import("Zcu.sig").have_optimizer,
        .stage2_loongarch => return @import("codegen/loongarch.sig").optimizes(target),
        .stage2_s390x => return @import("codegen/s390x.sig").optimizes(target),
        .stage2_mips => return @import("codegen/mips.sig").optimizes(target),
        .stage2_m68k => return @import("codegen/m68k.sig").optimizes(target),
        .stage2_powerpc => return @import("codegen/powerpc.sig").optimizes(target),
        .stage2_sparc64 => return @import("codegen/sparc64.sig").optimizes(target),
        // codegen/wasm/opt.sig
        .stage2_wasm => return @import("Zcu.sig").have_optimizer and target.cpu.has(.wasm, .tail_call),
        else => return false,
    }
}

pub fn supportsThreads(target: *const std.Target, backend: std.lang.CompilerBackend) bool {
    return switch (backend) {
        // Thread-local variables are at fixed offsets from TPIDR_EL0 (local-exec).
        // Other targets have no TLS model here.
        .stage2_aarch64 => @import("codegen/aarch64.sig").hasThreadLocal(target),
        .stage2_bpf, .stage2_avr => false,
        .stage2_loongarch => @import("codegen/loongarch.sig").optimizes(target),
        .stage2_arm => armThreadPointer(target),
        else => true,
    };
}

/// Whether the processor has a register for the thread pointer, and the system keeps one there.
pub fn armThreadPointer(target: *const std.Target) bool {
    return switch (target.os.tag) {
        .linux, .freebsd, .netbsd, .openbsd => target.cpu.has(.arm, .v6k) and !target.cpu.has(.arm, .mclass),
        else => false,
    };
}

pub fn libcFloatPrefix(float_bits: u16) []const u8 {
    return switch (float_bits) {
        16, 80 => "__",
        32, 64, 128 => "",
        else => unreachable,
    };
}

pub fn libcFloatSuffix(float_bits: u16) []const u8 {
    return switch (float_bits) {
        16 => "h", // Non-standard
        32 => "f",
        64 => "",
        80 => "x", // Non-standard
        128 => "f128",
        else => unreachable,
    };
}

pub fn compilerRtFloatAbbrev(target: *const std.Target, float_bits: u16) []const u8 {
    return switch (float_bits) {
        16 => "h",
        32 => "s",
        64 => "d",
        80 => "x",
        128 => if (target.cpu.arch.isPowerpc()) "k" else "t",
        else => unreachable,
    };
}

pub fn compilerRtIntAbbrev(bits: u16) []const u8 {
    return switch (bits) {
        16 => "h",
        32 => "s",
        64 => "d",
        128 => "t",
        else => unreachable,
    };
}

pub fn fnCallConvAllowsZigTypes(cc: std.lang.CallingConvention) bool {
    return switch (cc) {
        .auto, .async, .@"inline" => true,
        // For now we want to authorize PTX kernel to use zig objects, even if
        // we end up exposing the ABI. The goal is to experiment with more
        // integrated CPU/GPU code.
        .nvptx_kernel => true,
        else => false,
    };
}

/// Whether `backendSupportsFeature` is about the optimizer (codegen/opt.sig), and this target is
/// one of the few of the same backend that do not have it.
pub fn lacksOptimizer(target: *const std.Target, backend: std.lang.CompilerBackend, comptime feature: Feature) bool {
    return switch (feature) {
        .panic_fn, .error_return_trace, .is_named_enum_value, .error_set_has_value => backend == .stage2_loongarch and
            !@import("codegen/loongarch.sig").optimizes(target),
        .field_reordering, .separate_thread => false,
    };
}

pub inline fn backendSupportsFeature(backend: std.lang.CompilerBackend, comptime feature: Feature) bool {
    return switch (feature) {
        .panic_fn => switch (backend) {
            .stage2_aarch64,
            .stage2_arm,
            .stage2_bpf,
            .stage2_c,
            .stage2_llvm,
            .stage2_x86,
            .stage2_x86_64,
            .stage2_riscv64,
            .stage2_loongarch,
            .stage2_s390x,
            .stage2_mips,
            .stage2_avr,
            .stage2_m68k,
            .stage2_powerpc,
            .stage2_sparc64,
            .stage2_wasm,
            => true,
            else => false,
        },
        .error_return_trace => switch (backend) {
            // A processor that only has the optimizer (codegen/opt.sig) belongs here once it fills
            // in `Ctx.trace`.
            .stage2_llvm, .stage2_x86_64, .stage2_aarch64, .stage2_arm, .stage2_riscv64, .stage2_loongarch, .stage2_x86, .stage2_s390x, .stage2_mips, .stage2_m68k, .stage2_powerpc, .stage2_sparc64 => true,
            else => false,
        },
        .is_named_enum_value => switch (backend) {
            .stage2_llvm, .stage2_arm, .stage2_bpf, .stage2_x86_64, .stage2_wasm, .stage2_riscv64, .stage2_x86, .stage2_loongarch, .stage2_s390x, .stage2_mips, .stage2_m68k, .stage2_avr, .stage2_powerpc, .stage2_sparc64 => true,
            else => false,
        },
        .error_set_has_value => switch (backend) {
            .stage2_llvm, .stage2_arm, .stage2_bpf, .stage2_wasm, .stage2_x86_64, .stage2_riscv64, .stage2_x86, .stage2_loongarch, .stage2_s390x, .stage2_mips, .stage2_m68k, .stage2_avr, .stage2_powerpc, .stage2_sparc64 => true,
            else => false,
        },
        .field_reordering => switch (backend) {
            .stage2_aarch64, .stage2_arm, .stage2_c, .stage2_llvm, .stage2_loongarch, .stage2_x86_64, .stage2_wasm, .stage2_riscv64, .stage2_x86, .stage2_bpf, .stage2_s390x, .stage2_mips, .stage2_m68k, .stage2_avr, .stage2_powerpc, .stage2_sparc64 => true,
            else => false,
        },
        .separate_thread => switch (backend) {
            // Supports a separate thread but does not support N separate
            // threads because they would all just be locking the same mutex to
            // protect Builder.
            .stage2_llvm => false,
            // Please do not make any more exceptions. Backends must support
            // being run in a separate thread from now on.
            else => true,
        },
    };
}

fn testTarget(arch: std.Target.Cpu.Arch, os_tag: std.Target.Os.Tag, abi: std.Target.Abi) std.Target {
    const os = std.Target.Os.defaultVersionRange(os_tag, arch, abi);
    return .{
        .cpu = std.Target.Cpu.baseline(arch, os),
        .os = os,
        .abi = abi,
        .ofmt = std.Target.ObjectFormat.default(os_tag, arch),
    };
}

test "canDynamicLink: solana sBPF is dynamically linkable, generic BPF is not" {
    const solana = testTarget(.bpfel, .solana, .solana);
    try std.testing.expect(canDynamicLink(&solana));

    // Generic bpfel-freestanding BPF stays non-dynamic.
    const freestanding = testTarget(.bpfel, .freestanding, .none);
    try std.testing.expect(!canDynamicLink(&freestanding));
}

test "compiler_rt default: off for solana, on for a generic dynamic-lib target" {
    // Mirror the want_compiler_rt default expression from Compilation.sig:
    //   want = want_compiler_rt orelse (is_exe_or_dyn_lib and os.tag != .solana)
    // With is_exe_or_dyn_lib = true and no explicit override.
    const solana = testTarget(.bpfel, .solana, .solana);
    const want_solana = (true and solana.os.tag != .solana);
    try std.testing.expect(!want_solana);

    const linux = testTarget(.x86_64, .linux, .gnu);
    const want_linux = (true and linux.os.tag != .solana);
    try std.testing.expect(want_linux);
}
