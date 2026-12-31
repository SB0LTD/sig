// build.sig — Sig build configuration using sig_build APIs
//
// This file defines the build graph for the Sig compiler project.
// It uses the sig_build zero-allocator build system exclusively.
//
const sig_build = @import("sig_build");
const std = @import("std");
const builtin = @import("builtin");

const zig_version: std.SemanticVersion = .{ .major = 0, .minor = 18, .patch = 0 };
const sig_version_string = "0.7.1";

fn importEntry(name: []const u8, path: []const u8) sig_build.Import_Entry {
    var entry: sig_build.Import_Entry = .{};
    @memcpy(entry.name[0..name.len], name);
    entry.name_len = name.len;
    @memcpy(entry.path[0..path.len], path);
    entry.path_len = path.len;
    return entry;
}

/// The switches of build_tests.sig that a test step passes on.
const std_test_switches = [_][]const u8{
    "skip-non-native",
    "skip-freebsd",
    "skip-netbsd",
    "skip-openbsd",
    "skip-windows",
    "skip-darwin",
    "skip-linux",
    "skip-llvm",
    "skip-libc",
    "link-snapshot-update",
};

/// Run the step of build_tests.sig with the same name as this step. Those tests are described
/// with std.Build, so the program that carries out such a description (lib/compiler/Maker.sig)
/// is compiled first. The compiler that runs the build is the one that is tested.
fn runStdBuildTests(step: *sig_build.Step_Context) sig_build.SigError!void {
    const ctx = step.build_ctx;
    const io = step.io;
    const compiler = if (step.compiler_path.len > 0) step.compiler_path else "sig";
    const entry = &ctx.steps.entries[step.step_handle];
    const name = entry.name[0..entry.name_len];
    const build_cache_dir = ctx.cache_dir[0..ctx.cache_dir_len];
    var cache_dir_buf: [sig_build.PATH_BUF_SIZE]u8 = undefined;
    const cache_dir = std.fmt.bufPrint(&cache_dir_buf, "{s}/std-build", .{build_cache_dir}) catch
        return error.BufferTooSmall;
    const global_cache_dir = if (ctx.global_cache_dir_len > 0)
        ctx.global_cache_dir[0..ctx.global_cache_dir_len]
    else
        build_cache_dir;
    // The tests are for the standard library next to them.
    const lib_dir = "lib";

    var maker_buf: [sig_build.PATH_BUF_SIZE]u8 = undefined;
    const maker = std.fmt.bufPrint(&maker_buf, "{s}/maker{s}", .{
        build_cache_dir, if (builtin.os.tag == .windows) ".exe" else "",
    }) catch return error.BufferTooSmall;
    var emit_buf: [sig_build.PATH_BUF_SIZE]u8 = undefined;
    const emit = std.fmt.bufPrint(&emit_buf, "-femit-bin={s}", .{maker}) catch
        return error.BufferTooSmall;

    var cmd: sig_build.Command_Buffer = .{};
    for ([_][]const u8{
        compiler,
        "build-exe",
        "lib/compiler/Maker.sig",
        "-OReleaseSafe",
        "--name",
        "maker",
        "--cache-dir",
        cache_dir,
        "--global-cache-dir",
        global_cache_dir,
        "--Sig-lib-dir",
        lib_dir,
        emit,
    }) |arg| try cmd.appendArg(arg);
    try runTestCommand(io, name, &cmd);

    cmd = .{};
    try cmd.appendArg(maker);
    try cmd.appendArg("build");
    // These five are expected first and in this order.
    try cmd.appendArg("--Sig-lib=" ++ lib_dir);
    var arg_buf: [sig_build.PATH_BUF_SIZE]u8 = undefined;
    try cmd.appendArg(std.fmt.bufPrint(&arg_buf, "--Sig={s}", .{compiler}) catch return error.BufferTooSmall);
    try cmd.appendArg(std.fmt.bufPrint(&arg_buf, "--global-cache={s}", .{global_cache_dir}) catch return error.BufferTooSmall);
    try cmd.appendArg("--seed=0x0");
    try cmd.appendArg("--build-file");
    try cmd.appendArg("build_tests.sig");
    try cmd.appendArg("--cache-dir");
    try cmd.appendArg(cache_dir);
    try cmd.appendArg("--error-style");
    try cmd.appendArg("minimal");
    try cmd.appendArg("--summary");
    try cmd.appendArg("failures");
    inline for (.{ "test-filter", "test-target-filter" }) |option| {
        if (ctx.option([]const u8, option, "Comma separated parts of names; only tests with one of them run")) |list| {
            var it = std.mem.tokenizeScalar(u8, list, ',');
            while (it.next()) |filter| {
                try cmd.appendArg(std.fmt.bufPrint(&arg_buf, "-D" ++ option ++ "={s}", .{filter}) catch
                    return error.BufferTooSmall);
            }
        }
    }
    for (std_test_switches) |option| {
        if (ctx.option(bool, option, "See build_tests.sig") orelse false) {
            try cmd.appendArg(std.fmt.bufPrint(&arg_buf, "-D{s}=true", .{option}) catch return error.BufferTooSmall);
        }
    }
    try cmd.appendArg(name);
    try runTestCommand(io, name, &cmd);
}

fn runTestCommand(io: anytype, name: []const u8, cmd: *const sig_build.Command_Buffer) sig_build.SigError!void {
    var stderr_buf: [sig_build.STDERR_CAPTURE_SIZE]u8 = undefined;
    var stderr_len: usize = 0;
    const exit_code = try sig_build.runCommand(cmd, &stderr_buf, &stderr_len, io);
    if (exit_code == 0) return;
    sig_build.printMsg(io, "step '{s}' failed (exit code {d}):\n{s}", .{ name, exit_code, stderr_buf[0..stderr_len] });
    if (stderr_len == stderr_buf.len) {
        // Only the first part was kept: show how to see the rest.
        sig_build.printMsg(io, "there may be more errors: run this command to see all of them", .{});
        for (0..cmd.arg_count) |i| sig_build.printMsg(io, "  {s}", .{cmd.getArg(i)});
    }
    return error.BufferTooSmall;
}

pub fn build(ctx: *sig_build.Build_Context) !void {
    // Wire version constants
    ctx.zig_version_major = zig_version.major;
    ctx.zig_version_minor = zig_version.minor;
    ctx.zig_version_patch = zig_version.patch;
    @memcpy(ctx.sig_version[0..sig_version_string.len], sig_version_string);
    ctx.sig_version_len = sig_version_string.len;

    // Build options
    const skip_lib = ctx.option(bool, "no-lib", "Skip lib install") orelse false;
    const no_bin = ctx.option(bool, "no-bin", "Skip compiler binary") orelse false;
    const static_llvm = ctx.option(bool, "static-llvm", "Static LLVM") orelse false;
    const enable_llvm = ctx.option(bool, "enable-llvm", "Enable LLVM backend") orelse static_llvm;
    _ = ctx.option(bool, "strip", "Omit debug info");
    _ = ctx.option([]const u8, "version-string", "Override version");
    _ = ctx.option([]const u8, "llvm-prefix", "LLVM prefix path");
    const zpm = ctx.option([]const u8, "zpm", "A checkout of zpm (ci/fetch-zpm.sh): optimizer, archives, PDB files and assembler without LLVM");
    _ = ctx.option([]const u8, "cpp-compiler", "C++ compiler path");
    _ = ctx.option(bool, "llvm-has-m68k", "LLVM m68k target");
    _ = ctx.option(bool, "llvm-has-csky", "LLVM csky target");
    _ = ctx.option(bool, "llvm-has-arc", "LLVM arc target");
    _ = ctx.option(bool, "llvm-has-xtensa", "LLVM xtensa target");

    const has_target = ctx.target.arch_len > 0;

    // Generate build_options (always needed — src/main.sig imports it)
    const config = try ctx.addStep("config:sig", "Generate config.sig", &sig_build.generateConfig);

    // Register repo's std module — used by the compile step to override the
    // default std from --zig-lib-dir during bootstrap.
    _ = ctx.modules.register("std", "lib/std/std.sig") catch {};

    // Compiler compilation step
    if (!no_bin) {
        var build_options_path: [sig_build.MODULE_PATH_BUF_SIZE]u8 = undefined;
        const cache_dir = ctx.cache_dir[0..ctx.cache_dir_len];
        @memcpy(build_options_path[0..cache_dir.len], cache_dir);
        build_options_path[cache_dir.len] = '/';
        const build_options_basename = "build_options.sig";
        @memcpy(build_options_path[cache_dir.len + 1 ..][0..build_options_basename.len], build_options_basename);
        const build_options_path_len = cache_dir.len + 1 + build_options_basename.len;
        const zpm_packages = [_][2][]const u8{
            .{ "sig_opt", "/src/opt/opt.sig" },
            .{ "sig_archive", "/src/archive/archive.sig" },
            .{ "sig_pdb", "/src/pdb/pdb.sig" },
            .{ "sig_asm", "/src/assembler/assembler.sig" },
            .{ "sig_cxx", "/src/cxx/cxx.sig" },
        };
        var compiler_imports: [3 + zpm_packages.len]sig_build.Import_Entry = undefined;
        compiler_imports[0] = importEntry("build_options", build_options_path[0..build_options_path_len]);
        compiler_imports[1] = importEntry("aro", "lib/compiler/aro/aro.sig");
        compiler_imports[2] = importEntry("std", "lib/std/std.sig");
        var n_imports: usize = 3;
        if (zpm) |dir| for (zpm_packages) |package| {
            var path: [sig_build.MODULE_PATH_BUF_SIZE]u8 = undefined;
            const len = dir.len + package[1].len;
            if (len > path.len) return error.BufferTooSmall;
            @memcpy(path[0..dir.len], dir);
            @memcpy(path[dir.len..len], package[1]);
            compiler_imports[n_imports] = importEntry(package[0], path[0..len]);
            n_imports += 1;
        };
        // The C++ front end knows the optimizer as `opt`, the assembler as `assembler`, and the
        // records of debuggers as `pdb`.
        if (n_imports > 3) {
            const o = try ctx.modules.register("opt", "src/cfront/cxx_opt.sig");
            try ctx.addImport(o, "sig_opt", compiler_imports[3].path[0..compiler_imports[3].path_len]);
            const s = try ctx.modules.register("assembler", "src/cfront/cxx_asm.sig");
            for (compiler_imports[3..n_imports]) |x| if (std.mem.eql(u8, x.name[0..x.name_len], "sig_asm")) {
                try ctx.addImport(s, "sig_asm", x.path[0..x.path_len]);
                // It takes the words of some processors from the optimizer.
                const a = try ctx.modules.register("sig_asm", x.path[0..x.path_len]);
                try ctx.addImport(a, "opt", "src/cfront/cxx_opt.sig");
            };
            const p = try ctx.modules.register("pdb", "src/cfront/cxx_pdb.sig");
            for (compiler_imports[3..n_imports]) |x| if (std.mem.eql(u8, x.name[0..x.name_len], "sig_pdb")) {
                try ctx.addImport(p, "sig_pdb", x.path[0..x.path_len]);
            };
            const last = compiler_imports[n_imports - 1];
            const c = try ctx.modules.register("sig_cxx", last.path[0..last.path_len]);
            try ctx.addImport(c, "opt", "src/cfront/cxx_opt.sig");
            try ctx.addImport(c, "assembler", "src/cfront/cxx_asm.sig");
            try ctx.addImport(c, "pdb", "src/cfront/cxx_pdb.sig");
        }
        var compiler_options: sig_build.Compile_Options = .{
            .source_path = "src/main.sig",
            .output_name = "sig",
            .cache_dir = ctx.cache_dir[0..ctx.cache_dir_len],
            .optimize = ctx.optimize,
            .target = if (has_target) &ctx.target else null,
            .imports = compiler_imports[0..n_imports],
            .compiler_path = "",
        };
        // With few processors the main thread generates code too, so it needs the
        // stack of a worker thread (thread_stack_size in src/main.sig). The Sig
        // that runs this build may be one without the option (0.7.0 and older).
        if (@hasField(sig_build.Compile_Options, "stack_size")) compiler_options.stack_size = 60 << 20;
        const compiler = try ctx.addCompileStep(compiler_options);
        try ctx.addDependency(compiler, config);
    }

    // LLVM pipeline (conditional)
    if (enable_llvm) {
        const discover_cpp = try ctx.addStep("discover:cpp-compiler", "Find C++ compiler", &sig_build.discoverCppCompiler);
        const discover_llvm = try ctx.addStep("discover:llvm", "Find LLVM 23.x", &sig_build.discoverLlvm);
        try ctx.addDependency(discover_llvm, discover_cpp);

        const cpp_sources = [_]struct { path: []const u8, name: []const u8 }{
            .{ .path = "src/zig_llvm.cpp", .name = "zig_llvm" },
            .{ .path = "src/zig_llvm-ar.cpp", .name = "zig_llvm-ar" },
            .{ .path = "src/zig_clang_driver.cpp", .name = "zig_clang_driver" },
            .{ .path = "src/zig_clang_cc1_main.cpp", .name = "zig_clang_cc1_main" },
            .{ .path = "src/zig_clang_cc1as_main.cpp", .name = "zig_clang_cc1as_main" },
        };

        var cpp_handles: [5]sig_build.Step_Handle = undefined;
        for (cpp_sources, 0..) |src, i| {
            cpp_handles[i] = try ctx.addCppCompileStep(.{
                .source_path = src.path,
                .output_name = src.name,
                .include_dirs = &.{},
                .extra_flags = &.{},
                .extra_defs = &.{},
            });
            try ctx.addDependency(cpp_handles[i], discover_llvm);
        }

        const archive = try ctx.addArchiveStep(.{
            .object_handles = &cpp_handles,
            .output_name = "zigcpp",
        });

        _ = try ctx.addLlvmLinkStep(.{
            .sigcpp_handle = archive,
            .config_handle = config,
            .lib_dirs = &.{},
            .llvm_libs = &.{},
            .clang_libs = &.{},
            .lld_libs = &.{},
            .system_libs = &.{},
        });
    }

    // Lib installation
    if (!skip_lib) {
        _ = try ctx.addInstallStep(.{
            .source_dir = "lib",
            .dest_dir = "lib/sig",
        });
    }

    // Canonical allocator-free compiler suite. This is a real subprocess-backed
    // test step so `sig build test` cannot silently succeed without testing.
    _ = try ctx.addTestStep(.{
        .source_path = "compiler/test_all.sig",
        .name = "test",
        .imports = &.{},
    });

    // The linker tests of test/link, for example:
    // `sig build test-link -Dtest-filter=version_script,linker_script -Dskip-non-native=true`
    _ = try ctx.addStep("test-link", "Run the linker tests", &runStdBuildTests);
}
