const std = @import("std");
const Allocator = std.mem.Allocator;
const log = std.log;
const mem = std.mem;
const path = std.fs.path;
const assert = std.safety.assert;
const Module = @import("../Module.sig");

const Compilation = @import("../Compilation.sig");

pub const CrtFile = enum {
    crt1_o,
    rcrt1_o,
    scrt1_o,
    libc_a,
    libc_so,
};

const static_version: std.SemanticVersion = .{ .major = 1, .minor = 2, .patch = 5 };

/// TODO replace anyerror with explicit error set, recording user-friendly errors with
/// lockAndSetMiscFailure and returning error.AlreadyReported. see libcxx.sig for example.
pub fn buildCrtFile(comp: *Compilation, in_crt_file: CrtFile, prog_node: std.Progress.Node) anyerror!void {
    var arena_allocator = std.heap.ArenaAllocator.init(comp.gpa);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();
    const io = comp.io;
    const target = comp.getTarget();

    switch (in_crt_file) {
        .libc_a, .libc_so => {
            const target_version = target.os.versionRange().muslLibCVersion().?;
            if (target_version.order(static_version) == .gt) {
                log.warn("sig cannot build new musl version {f}; providing instead {f}", .{
                    target_version, static_version,
                });
            }
        },
        else => {},
    }

    switch (in_crt_file) {
        .crt1_o => return comp.buildCrtFileFromSig("c" ++ path.sep_str ++ "crt.sig", "crt1", .Obj, .@"musl crt1.o", prog_node),
        .scrt1_o => return comp.buildCrtFileFromSig("c" ++ path.sep_str ++ "crt.sig", "Scrt1", .Obj, .@"musl Scrt1.o", prog_node),
        .rcrt1_o => return comp.buildCrtFileFromSig("c" ++ path.sep_str ++ "rcrt1.sig", "rcrt1", .Obj, .@"musl rcrt1.o", prog_node),
        .libc_a => return comp.buildCrtFileFromSig("c.sig", "c", .Lib, .@"musl libc.a", prog_node),
        .libc_so => {
            if (!Compilation.canCompileC(target)) return error.NoCCompilerForTarget;
            const optimize_mode = comp.compilerRtOptMode();
            const strip = comp.compilerRtStrip();
            const output_mode: std.lang.OutputMode = .Lib;
            const config = try Compilation.Config.resolve(.{
                .output_mode = output_mode,
                .link_mode = .dynamic,
                .resolved_target = comp.root_mod.resolved_target,
                .is_test = false,
                .have_zcu = false,
                .emit_bin = true,
                .root_optimize_mode = optimize_mode,
                .root_strip = strip,
                .link_libc = false,
            });

            const arch_name = std.sig.target.muslArchName(target.cpu.arch, target.abi);
            const time32 = for (time32_compat_arch_list) |time32_compat_arch| {
                if (mem.eql(u8, arch_name, time32_compat_arch)) break true;
            } else false;
            const arch_define = try arena.print("-DARCH_{s}", .{arch_name});
            const family_define = switch (target.cpu.arch) {
                .arm, .armeb, .thumb, .thumbeb => "-DFAMILY_arm",
                .aarch64, .aarch64be => "-DFAMILY_aarch64",
                .hexagon => "-DFAMILY_hexagon",
                .loongarch64 => "-DFAMILY_loongarch",
                .m68k => "-DFAMILY_m68k",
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
                => "-DFAMILY_mips",
                .powerpc, .powerpc64, .powerpc64le => "-DFAMILY_powerpc",
                .riscv32, .riscv64 => "-DFAMILY_riscv",
                .s390x => "-DFAMILY_s390x",
                .x86, .x86_64 => "-DFAMILY_x86",
                else => unreachable,
            };
            const cc_argv: []const []const u8 = if (target.ptrBitWidth() == 64)
                &.{ "-DPTR64", arch_define, family_define }
            else if (time32)
                &.{ "-DTIME32", arch_define, family_define }
            else
                &.{ arch_define, family_define };

            const root_mod = try Module.create(arena, .{
                .paths = .{
                    .root = .sig_lib_root,
                    .root_src_path = "",
                },
                .fully_qualified_name = "root",
                .inherited = .{
                    .resolved_target = comp.root_mod.resolved_target,
                    .strip = strip,
                    .stack_check = false,
                    .stack_protector = 0,
                    .sanitize_c = .off,
                    .sanitize_thread = false,
                    .red_zone = comp.root_mod.red_zone,
                    .omit_frame_pointer = comp.root_mod.omit_frame_pointer,
                    .valgrind = false,
                    .optimize_mode = optimize_mode,
                },
                .global = config,
                .cc_argv = cc_argv,
                .parent = null,
            });

            const misc_task: Compilation.MiscTask = .@"musl libc.so";

            var sub_create_diag: Compilation.CreateDiagnostic = undefined;
            const sub_compilation = Compilation.create(comp.gpa, arena, io, &sub_create_diag, .{
                .thread_limit = comp.thread_limit,
                .dirs = comp.dirs.withoutLocalCache(),
                .self_exe_path = comp.self_exe_path,
                .cache_mode = .whole,
                .config = config,
                .root_mod = root_mod,
                .root_name = "c",
                .libc_installation = comp.libc_installation,
                .emit_bin = .yes_cache,
                .verbose_cc = comp.verbose_cc,
                .verbose_link = comp.verbose_link,
                .clang_passthrough_mode = comp.clang_passthrough_mode,
                .c_source_files = &.{
                    .{
                        .src_path = try comp.dirs.sig_lib.join(arena, &.{ "libc", "musl", "libc.S" }),
                        .owner = root_mod,
                    },
                },
                .skip_linker_dependencies = true,
                .soname = "libc.so",
                .environ_map = comp.environ_map,
            }) catch |err| switch (err) {
                error.CreateFail => {
                    comp.lockAndSetMiscFailure(misc_task, "sub-compilation of {t} failed: {f}", .{ misc_task, sub_create_diag });
                    return error.AlreadyReported;
                },
                else => |e| return e,
            };
            defer sub_compilation.destroy();

            try comp.updateSubCompilation(sub_compilation, misc_task, prog_node);

            const basename = try comp.gpa.dupe(u8, "libc.so");
            errdefer comp.gpa.free(basename);

            const crt_file = try sub_compilation.toCrtFile();
            try comp.queuePrelinkTaskMode(crt_file.full_object_path, false, &config);
            {
                comp.mutex.lockUncancelable(io);
                defer comp.mutex.unlock(io);
                try comp.crt_files.ensureUnusedCapacity(comp.gpa, 1);
                comp.crt_files.putAssumeCapacityNoClobber(basename, crt_file);
            }
        },
    }
}

pub fn needsCrt0(output_mode: std.lang.OutputMode, link_mode: std.lang.LinkMode, pie: bool) ?CrtFile {
    return switch (output_mode) {
        .Obj, .Lib => null,
        .Exe => switch (link_mode) {
            .dynamic => if (pie) .scrt1_o else .crt1_o,
            .static => if (pie) .rcrt1_o else .crt1_o,
        },
    };
}

const time32_compat_arch_list = [_][]const u8{
    "arm",
    "i386",
    "m68k",
    "microblaze",
    "mips",
    "mipsn32",
    "or1k",
    "powerpc",
    "sh",
};
