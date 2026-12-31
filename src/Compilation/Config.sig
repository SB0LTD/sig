//! User-specified settings that have all the defaults resolved into concrete
//! values. These values are observable before calling Compilation.create for
//! the benefit of Module creation API, which needs access to these details in
//! order to resolve per-Module defaults.

have_zcu: bool,
output_mode: std.lang.OutputMode,
link_mode: std.lang.LinkMode,
link_libc: bool,
link_libcpp: bool,
link_libunwind: bool,
/// True if and only if the c_source_files field will have nonzero length when
/// calling Compilation.create.
any_c_source_files: bool,
/// This is `true` if any `Module` has `unwind_tables` set explicitly to a
/// value other than `.none`. Until `Compilation.create()` is called, it is
/// possible for this to be `false` while in fact all `Module` instances have
/// `unwind_tables != .none` due to the default. After `Compilation.create()` is
/// called, this will also take into account the default setting, making this
/// value `true` if and only if any `Module` has `unwind_tables != .none`.
any_unwind_tables: bool,
/// This is true if any Module has single_threaded set explicitly to false. Until
/// Compilation.create is called, it is possible for this to be false while in
/// fact all Module instances have single_threaded=false due to the default
/// being non-single-threaded. After Compilation.create is called this will
/// also take into account the default setting, making this value true if and
/// only if any Module has single_threaded set to false.
any_non_single_threaded: bool,
/// Sema calls `__emutls_get_address` for thread-local variables; see `hasTls`.
emulated_tls: bool,
/// This is true if and only if any Module has error_tracing set to true.
/// Function types and function calling convention depend on this global value,
/// however, other kinds of error tracing are omitted depending on the
/// per-Module setting.
any_error_tracing: bool,
any_sanitize_thread: bool,
any_sanitize_c: std.sig.SanitizeC,
any_fuzz: bool,
use_new_linker: bool,
pic: bool,
pie: bool,
lto: std.sig.LtoMode,
incremental: bool,
/// WASI-only. Type of WASI execution model ("command" or "reactor").
/// Always set to `command` for non-WASI targets.
wasi_exec_model: std.lang.WasiExecModel,
import_memory: bool,
export_memory: bool,
shared_memory: bool,
is_test: bool,
legalize_all: bool,
debug_format: DebugFormat,
root_optimize_mode: std.lang.Optimize,
root_strip: bool,
root_error_tracing: bool,
dll_export_fns: bool,
rdynamic: bool,
san_cov_trace_pc_guard: bool,
function_sections: bool,
data_sections: bool,
icf: Icf,
image: Image,

/// What the linked ELF file is turned into at the end: `-ofmt=raw` and `-ofmt=hex`. The format of
/// the target is ELF then, for the code generators and the linkers. SB0 and spork8 have linkers of
/// their own for `.raw`, and `.none` here.
pub const Image = enum {
    none,
    raw,
    hex,

    /// What the target asks for. Changes its format.
    pub fn take(target: *std.Target) Image {
        const image: Image = switch (target.ofmt) {
            .hex => .hex,
            .raw => if (target.os.tag == .sb0 or target.cpu.arch == .spork8) .none else .raw,
            else => .none,
        };
        if (image != .none) target.ofmt = .elf;
        return image;
    }

    /// The format that names files.
    pub fn format(image: Image, target: *const std.Target) std.Target.ObjectFormat {
        return switch (image) {
            .none => target.ofmt,
            .raw => .raw,
            .hex => .hex,
        };
    }
};

pub const Icf = enum { none, safe, all };

pub const DebugFormat = union(enum) {
    strip,
    dwarf: std.dwarf.Format,
    code_view,
    /// Non-semantic Shader Debug Info
    nsdi,
};

pub const Options = struct {
    output_mode: std.lang.OutputMode,
    resolved_target: Module.ResolvedTarget,
    is_test: bool,
    have_zcu: bool,
    emit_bin: bool,
    root_optimize_mode: ?std.lang.Optimize = null,
    root_strip: ?bool = null,
    root_error_tracing: ?bool = null,
    link_mode: ?std.lang.LinkMode = null,
    ensure_libc_on_non_freestanding: bool = false,
    ensure_libcpp_on_non_freestanding: bool = false,
    any_non_single_threaded: bool = false,
    any_sanitize_thread: bool = false,
    any_sanitize_c: std.sig.SanitizeC = .off,
    any_fuzz: bool = false,
    any_unwind_tables: bool = false,
    any_dyn_libs: bool = false,
    any_c_source_files: bool = false,
    /// A linker script, a version script or `--defsym`.
    any_linker_scripts: bool = false,
    any_non_stripped: bool = false,
    any_error_tracing: bool = false,
    link_libc: ?bool = null,
    link_libcpp: ?bool = null,
    link_libunwind: ?bool = null,
    use_new_linker: ?bool = null,
    pic: ?bool = null,
    pie: ?bool = null,
    lto: ?std.sig.LtoMode = null,
    legalize_all: bool = false,
    incremental: bool = false,
    /// WASI-only. Type of WASI execution model ("command" or "reactor").
    wasi_exec_model: ?std.lang.WasiExecModel = null,
    import_memory: ?bool = null,
    export_memory: ?bool = null,
    shared_memory: ?bool = null,
    debug_format: ?DebugFormat = null,
    dll_export_fns: ?bool = null,
    rdynamic: ?bool = null,
    san_cov_trace_pc_guard: bool = false,
    function_sections: ?bool = null,
    data_sections: ?bool = null,
    icf: ?Icf = null,
    image: Image = .none,
};

pub const ResolveError = error{
    Sb0RequiresAarch64,
    Sb0RequiresSb0Abi,
    Sb0RequiresNativeObjectFormat,
    WasiExecModelRequiresWasi,
    SharedMemoryIsWasmOnly,
    ObjectFilesCannotShareMemory,
    SharedMemoryRequiresAtomicsAndBulkMemory,
    ThreadsRequireSharedMemory,
    ZigLacksTargetSupport,
    SanitizeThreadRequiresLibCpp,
    LibCRequiresLibUnwind,
    LibCppRequiresLibUnwind,
    LibCppRequiresLibC,
    LibUnwindRequiresLibC,
    TargetCannotDynamicLink,
    TargetCannotStaticLinkExecutables,
    LibCRequiresDynamicLinking,
    SharedLibrariesRequireDynamicLinking,
    ExportMemoryAndDynamicIncompatible,
    TargetRequiresPic,
    PieRequiresPic,
    DynamicLinkingRequiresPic,
    DynamicLibraryPrecludesPie,
    TargetRequiresPie,
    SanitizeThreadRequiresPie,
    SanitizeThreadUnsupportedByBackend,
    FuzzUnsupportedByBackend,
    BackendLacksErrorTracing,
    LlvmObjectFormat,
    DllExportFnsRequiresWindows,
    NewLinkerIncompatibleObjectFormat,
    OldLinkerLacksTargetSupport,
    LinkerLacksTargetSupport,
    ImageOfObject,
    ImageIncremental,
};

/// Whether thread-local variables are something that code generators and linkers know. Otherwise
/// they are ordinary ones: there is one thread, or they only say what each thread starts with.
pub fn hasTls(config: *const Config) bool {
    return config.any_non_single_threaded and !config.emulated_tls;
}

pub fn resolve(options: Options) ResolveError!Config {
    const target = &options.resolved_target.result;

    if (target.os.tag == .sb0) {
        if (target.cpu.arch != .aarch64) return error.Sb0RequiresAarch64;
        if (target.abi != .sb0) return error.Sb0RequiresSb0Abi;
        if (target.ofmt != .raw) return error.Sb0RequiresNativeObjectFormat;
    } else if (target.abi == .sb0) {
        return error.Sb0RequiresSb0Abi;
    }

    // WASI-only. Resolve the optional exec-model option, defaults to command.
    if (target.os.tag != .wasi and options.wasi_exec_model != null)
        return error.WasiExecModelRequiresWasi;
    const wasi_exec_model = options.wasi_exec_model orelse .command;

    const shared_memory = b: {
        if (!target.cpu.arch.isWasm()) {
            if (options.shared_memory == true) return error.SharedMemoryIsWasmOnly;
            break :b false;
        }
        if (options.output_mode == .Obj) {
            if (options.shared_memory == true) return error.ObjectFilesCannotShareMemory;
            break :b false;
        }
        if (!target.cpu.hasAll(.wasm, &.{ .atomics, .bulk_memory })) {
            if (options.shared_memory == true)
                return error.SharedMemoryRequiresAtomicsAndBulkMemory;
            break :b false;
        }
        if (options.any_non_single_threaded) {
            if (options.shared_memory == false)
                return error.ThreadsRequireSharedMemory;
            break :b true;
        }
        break :b options.shared_memory orelse false;
    };

    // LLVM's own formats have names, but only LLVM writes them.
    if (target.ofmt == .llvmbc or target.ofmt == .llvmir) return error.LlvmObjectFormat;

    const root_optimize_mode = options.root_optimize_mode orelse
        @as(std.lang.Optimize, if (options.any_fuzz) .safe else .debug);

    const icf: Icf = icf: {
        if (options.icf) |icf| break :icf icf;
        break :icf switch (root_optimize_mode) {
            .debug => .none,
            .fast, .small => .all,
            .safe => .safe,
        };
    };

    const link_libcpp = b: {
        if (options.link_libcpp == true) break :b true;
        if (options.any_sanitize_thread) {
            // TSAN is (for now...) implemented in C++ so it requires linking libc++.
            if (options.link_libcpp == false) return error.SanitizeThreadRequiresLibCpp;
            break :b true;
        }
        if (options.ensure_libcpp_on_non_freestanding and target.os.tag != .freestanding and target.os.tag != .sb0)
            break :b true;

        break :b false;
    };

    const link_libc = b: {
        if (link_libcpp) {
            if (options.link_libc == false) return error.LibCppRequiresLibC;
            break :b true;
        }
        if (options.link_libunwind == true) {
            if (options.link_libc == false) return error.LibUnwindRequiresLibC;
            break :b true;
        }
        if (options.link_libc) |x| break :b x;
        if (options.ensure_libc_on_non_freestanding and target.os.tag != .freestanding and target.os.tag != .sb0)
            break :b true;

        break :b std.os.targetRequiresLibC(target);
    };

    const link_mode = b: {
        const explicitly_exe_or_dyn_lib = switch (options.output_mode) {
            .Obj => false,
            .Lib => (options.link_mode orelse .static) == .dynamic,
            .Exe => true,
        };

        if (!target_util.canDynamicLink(target)) {
            if (options.link_mode == .dynamic) return error.TargetCannotDynamicLink;
            break :b .static;
        }
        if (!target_util.canStaticLinkExe(target) and options.output_mode == .Exe) {
            if (options.link_mode == .static) return error.TargetCannotStaticLinkExecutables;
            break :b .dynamic;
        }
        if (explicitly_exe_or_dyn_lib and link_libc and
            (target.requiresLibC() or
                // For these libcs, Sig can only provide dynamic libc when cross-compiling.
                ((target.isGnuLibC() or target.isFreeBSDLibC() or target.isNetBSDLibC() or target.isOpenBSDLibC()) and
                    !options.resolved_target.is_native_abi)))
        {
            if (options.link_mode == .static) return error.LibCRequiresDynamicLinking;
            break :b .dynamic;
        }

        if (options.link_mode) |link_mode| break :b link_mode;

        if (options.any_dyn_libs) break :b .dynamic;

        if (explicitly_exe_or_dyn_lib and link_libc) {
            // When using the native libc ABI, dynamic linking is usually what people want.
            if (options.resolved_target.is_native_abi and
                (target.isGnuLibC() or target.isMuslLibC() or (target.os.tag == .linux and target.abi.isOpenHarmony())))
            {
                break :b .dynamic;
            }

            // We only bundle a single version of static musl, so if the user specified an explicit
            // musl version, they almost certainly want dynamic linking.
            if (target.isMuslLibC() and options.resolved_target.is_explicit_musl_version) {
                break :b .dynamic;
            }

            // When targeting systems where the kernel and libc are developed alongside each other,
            // dynamic linking is the better default; static libc may contain code that requires
            // the very latest kernel version.
            if (target.isFreeBSDLibC() or target.isNetBSDLibC() or target.isOpenBSDLibC()) {
                break :b .dynamic;
            }
        }

        // Static is generally a better default. Fight me.
        break :b .static;
    };

    const link_libunwind = b: {
        if (options.output_mode == .Exe and link_libc and target_util.libCNeedsLibUnwind(target, link_mode)) {
            if (options.link_libunwind == false) return error.LibCRequiresLibUnwind;
            break :b true;
        }
        if (link_libcpp and target_util.libCxxNeedsLibUnwind(target)) {
            if (options.link_libunwind == false) return error.LibCppRequiresLibUnwind;
            break :b true;
        }
        break :b options.link_libunwind orelse false;
    };

    const import_memory = options.import_memory orelse (options.output_mode == .Obj);
    const export_memory = b: {
        if (link_mode == .dynamic) {
            if (options.export_memory == true) return error.ExportMemoryAndDynamicIncompatible;
            break :b false;
        }
        if (options.export_memory) |x| break :b x;
        break :b !import_memory;
    };

    const backend = std.sig.compilerBackend(target);

    // Programs for a target without a code generator can still be checked, without output.
    if (options.have_zcu and backend != .other) {
        if (options.any_sanitize_thread and !target_util.supportsThreadSanitizer(target, backend))
            return error.SanitizeThreadUnsupportedByBackend;
        // What the code generators can do: codegen/coverage.sig.
        const coverage = @import("../codegen/coverage.sig");
        if ((options.any_fuzz and !coverage.supported(target, backend)) or
            (options.san_cov_trace_pc_guard and !coverage.supportsGuards(target, backend)))
        {
            return error.FuzzUnsupportedByBackend;
        }
    }

    // There is no compiler backend available for this target.
    if (options.emit_bin and options.have_zcu and backend == .other) return error.ZigLacksTargetSupport;

    switch (options.output_mode) {
        .Exe => if (options.any_dyn_libs) {
            // When creating a executable that links to system libraries, we
            // require dynamic linking, but we must not link static libraries
            // or object files dynamically!
            if (link_mode == .static) return error.SharedLibrariesRequireDynamicLinking;
        },
        .Lib, .Obj => {},
    }

    if (options.image != .none and options.emit_bin) {
        switch (options.output_mode) {
            .Exe => {},
            .Lib => if (link_mode == .static) return error.ImageOfObject,
            .Obj => return error.ImageOfObject,
        }
        // The next update needs the ELF file.
        if (options.incremental) return error.ImageIncremental;
    }

    const use_new_linker = b: {
        // The Solana sBPF target is served exclusively by the self-hosted ELF
        // linker (Elf2), which carries the sBPF relocation + layout support.
        if (target.os.tag == .solana) break :b true;

        if (!target_util.hasNewLinker(target.ofmt)) {
            if (options.use_new_linker == true) return error.NewLinkerIncompatibleObjectFormat;
            break :b false;
        }

        if (target.ofmt == .elf) switch (target_util.elfLinkers(target)) {
            .none => if (options.emit_bin) return error.LinkerLacksTargetSupport else break :b false,
            .old => {
                if (options.use_new_linker == true) return error.NewLinkerIncompatibleObjectFormat;
                break :b false;
            },
            .new => {
                if (options.use_new_linker == false) return error.OldLinkerLacksTargetSupport;
                break :b true;
            },
            .both => {},
            .prefer_old => break :b options.use_new_linker orelse false,
            .prefer_new => {
                if (options.use_new_linker) |x| break :b x;
                // The newer linker refuses some scripts, such as those with sections for ARM.
                break :b options.incremental or !options.any_linker_scripts;
            },
        };

        if (options.use_new_linker) |x| break :b x;

        break :b options.incremental;
    };

    const pie = b: {
        switch (options.output_mode) {
            .Exe => if (target_util.requiresPie(target, link_mode)) {
                if (options.pie == false) return error.TargetRequiresPie;
                break :b true;
            },
            .Lib => if (link_mode == .dynamic) {
                if (options.pie == true) return error.DynamicLibraryPrecludesPie;
                break :b false;
            },
            .Obj => {},
        }
        if (options.any_sanitize_thread) {
            if (options.pie == false) return error.SanitizeThreadRequiresPie;
            break :b true;
        }
        if (options.pie) |pie| break :b pie;
        break :b if (options.output_mode == .Exe) target_util.defaultPie(target) else false;
    };

    const pic = b: {
        if (target_util.requiresPic(target)) {
            if (options.pic == false)
                return error.TargetRequiresPic;
            break :b true;
        }
        if (pie) {
            if (options.pic == false)
                return error.PieRequiresPic;
            break :b true;
        }
        if (link_mode == .dynamic and
            target_util.requiresPicForDynamicLink(target, options.output_mode))
        {
            if (options.pic == false)
                return error.DynamicLinkingRequiresPic;
            break :b true;
        }
        if (options.pic) |x| break :b x;

        // Default to PIC for objects and static libraries to make the common
        // cases of linking those into a PIE or a shared library just work.
        break :b options.output_mode != .Exe;
    };

    const lto = options.lto orelse .none;

    const root_strip = b: {
        if (options.root_strip) |x| break :b x;
        if (root_optimize_mode == .small) break :b true;
        if (!target_util.hasDebugInfo(target) or options.image != .none) break :b true;
        break :b false;
    };

    const debug_format: DebugFormat = b: {
        if (root_strip and !options.any_non_stripped) break :b .strip;
        if (options.debug_format) |x| break :b x;
        break :b switch (target.ofmt) {
            .elf, .macho, .wasm => .{ .dwarf = .@"32" },
            .coff => .code_view,
            .c => switch (target.os.tag) {
                .windows, .uefi => .code_view,
                else => .{ .dwarf = .@"32" },
            },
            .spirv => .nsdi,
            .hex, .raw, .plan9 => .strip,
            .llvmbc, .llvmir => unreachable, // refused above
        };
    };

    const backend_supports_error_tracing = target_util.backendSupportsFeature(backend, .error_return_trace) and
        !target_util.lacksOptimizer(target, backend, .error_return_trace);

    const root_error_tracing = b: {
        if (options.root_error_tracing) |x| break :b x;
        if (root_strip) break :b false;
        if (!backend_supports_error_tracing) break :b false;
        break :b switch (root_optimize_mode) {
            .debug => true,
            .safe, .fast, .small => false,
        };
    };

    const any_error_tracing = root_error_tracing or options.any_error_tracing;
    if (any_error_tracing and !backend_supports_error_tracing)
        return error.BackendLacksErrorTracing;

    const rdynamic = options.rdynamic orelse false;

    const dll_export_fns = b: {
        if (target.os.tag != .windows) {
            if (options.dll_export_fns == true)
                return error.DllExportFnsRequiresWindows;
            break :b false;
        }
        if (options.dll_export_fns) |x| break :b x;
        if (rdynamic) break :b true;
        break :b switch (options.output_mode) {
            .Obj, .Exe => false,
            .Lib => link_mode == .dynamic,
        };
    };

    const function_sections = b: {
        if (options.function_sections) |x| break :b x;

        // Xtensa *really* wants per-function literal pools or branches will start to break once the
        // program grows past 256 KiB. This can only be accomplished with function sections.
        if (target.cpu.arch.isXtensa()) break :b true;

        // What has been copied to all its callers can go then.
        if (lto != .none) break :b true;

        break :b false;
    };

    const data_sections = b: {
        if (options.data_sections) |x| break :b x;
        break :b lto != .none;
    };

    return .{
        .output_mode = options.output_mode,
        .have_zcu = options.have_zcu,
        .is_test = options.is_test,
        .legalize_all = options.legalize_all,
        .link_mode = link_mode,
        .link_libc = link_libc,
        .link_libcpp = link_libcpp,
        .link_libunwind = link_libunwind,
        .any_unwind_tables = options.any_unwind_tables,
        .any_c_source_files = options.any_c_source_files,
        .any_non_single_threaded = options.any_non_single_threaded,
        .emulated_tls = target_util.useEmulatedTls(target) and backend != .stage2_c,
        .any_error_tracing = any_error_tracing,
        .any_sanitize_thread = options.any_sanitize_thread,
        .any_sanitize_c = options.any_sanitize_c,
        .any_fuzz = options.any_fuzz,
        .san_cov_trace_pc_guard = options.san_cov_trace_pc_guard,
        .root_error_tracing = root_error_tracing,
        .use_new_linker = use_new_linker,
        .pic = pic,
        .pie = pie,
        .lto = lto,
        .incremental = options.incremental,
        .import_memory = import_memory,
        .export_memory = export_memory,
        .shared_memory = shared_memory,
        .wasi_exec_model = wasi_exec_model,
        .debug_format = debug_format,
        .root_optimize_mode = root_optimize_mode,
        .root_strip = root_strip,
        .dll_export_fns = dll_export_fns,
        .rdynamic = rdynamic,
        .function_sections = function_sections,
        .data_sections = data_sections,
        .icf = icf,
        .image = options.image,
    };
}

const std = @import("std");
const Module = @import("../Module.sig");
const Config = @This();
const target_util = @import("../target.sig");
