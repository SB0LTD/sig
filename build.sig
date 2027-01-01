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

comptime {
    if (!@hasField(sig_build.Compile_Options, "own_backend"))
        @compileError("the build of the compiler needs the build runner of this checkout: `sig build --Sig-lib-dir lib`");
}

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
    "skip-libc",
    "skip-wasm",
    "skip-cbe",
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
    inline for (.{ "gdb", "lldb" }) |option| {
        if (ctx.option([]const u8, option, "See build_tests.sig")) |path| {
            try cmd.appendArg(std.fmt.bufPrint(&arg_buf, "-D" ++ option ++ "={s}", .{path}) catch return error.BufferTooSmall);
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

/// The packages of zpm that are part of the compiler: the optimizer with the machine code
/// generators, archives, PDB files, the assembler and the C++ front end.
const zpm_packages = [_]struct { name: []const u8, path: []const u8 }{
    .{ .name = "sig_opt", .path = "/src/opt/opt.sig" },
    .{ .name = "sig_archive", .path = "/src/archive/archive.sig" },
    .{ .name = "sig_pdb", .path = "/src/pdb/pdb.sig" },
    .{ .name = "sig_asm", .path = "/src/assembler/assembler.sig" },
    .{ .name = "sig_cxx", .path = "/src/cxx/cxx.sig" },
};

/// The commit of zpm that this source is built with. Every change of ci/zpm.commit gives another
/// directory, so a checkout is never brought up to date in place.
fn readZpmCommit(io: sig_build.sig_io.Io, buf: *[64]u8) sig_build.SigError![]const u8 {
    var file = sig_build.sig_io.Dir.cwd().openFile(io, "ci/zpm.commit", .{}) catch {
        sig_build.printMsg(io, "ci/zpm.commit cannot be read: run the build in the root of the Sig repository", .{});
        return error.BufferTooSmall;
    };
    defer file.close(io);
    var reader = file.reader(io, &.{});
    const len = reader.interface.readSliceShort(buf) catch return error.BufferTooSmall;
    const commit = std.mem.trim(u8, buf[0..len], " \r\n");
    var good = commit.len == 40;
    for (commit) |c| good = good and std.ascii.isHex(c);
    if (!good) {
        sig_build.printMsg(io, "ci/zpm.commit is not a commit", .{});
        return error.BufferTooSmall;
    }
    return commit;
}

/// `<cache>/zpm-<commit>`, where the step `fetch:zpm` puts zpm.
fn zpmCacheDir(ctx: *const sig_build.Build_Context, commit: []const u8, buf: []u8) sig_build.SigError![]const u8 {
    return std.fmt.bufPrint(buf, "{s}/zpm-{s}", .{ ctx.cache_dir[0..ctx.cache_dir_len], commit }) catch
        error.BufferTooSmall;
}

/// Puts zpm at the commit of ci/zpm.commit into the cache, as ci/fetch-zpm.sh does.
fn fetchZpm(step: *sig_build.Step_Context) sig_build.SigError!void {
    const io = step.io;
    var commit_buf: [64]u8 = undefined;
    const commit = try readZpmCommit(io, &commit_buf);
    var dir_buf: [sig_build.PATH_BUF_SIZE]u8 = undefined;
    const dir = try zpmCacheDir(step.build_ctx, commit, &dir_buf);
    // Written last, so that a fetch that was interrupted is done again.
    var stamp_buf: [sig_build.PATH_BUF_SIZE]u8 = undefined;
    const stamp = std.fmt.bufPrint(&stamp_buf, "{s}/.git/sig-fetched", .{dir}) catch return error.BufferTooSmall;
    if (sig_build.sig_io.Dir.cwd().openFile(io, stamp, .{})) |file| return file.close(io) else |_| {}

    sig_build.sig_io.Dir.cwd().createDirPath(io, dir) catch return error.BufferTooSmall;
    const url = "https://github.com/SB0LTD/zpm.git";
    const commands = [_][]const []const u8{
        &.{ "init", "-q" },
        &.{ "config", "core.autocrlf", "false" },
        // A commit's name also proves its content.
        &.{ "fetch", "-q", "--depth", "1", "--filter=blob:none", url, commit },
        &.{ "config", "remote.origin.url", url },
        &.{ "config", "remote.origin.promisor", "true" },
        &.{ "config", "remote.origin.partialclonefilter", "blob:none" },
        &.{ "sparse-checkout", "set", "--cone", "src/opt", "src/archive", "src/pdb", "src/assembler", "src/cxx" },
        &.{ "-c", "advice.detachedHead=false", "checkout", "-q", "-f", commit },
    };
    for (commands) |command| {
        var cmd: sig_build.Command_Buffer = .{};
        for ([_][]const u8{ "git", "-C", dir }) |arg| try cmd.appendArg(arg);
        for (command) |arg| try cmd.appendArg(arg);
        runTestCommand(io, "fetch:zpm", &cmd) catch |err| {
            sig_build.printMsg(io, "zpm could not be fetched. `-Dzpm=DIR` takes it from a checkout", .{});
            return err;
        };
    }
    var file = sig_build.sig_io.Dir.cwd().createFile(io, stamp, .{}) catch return error.BufferTooSmall;
    file.close(io);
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
    _ = ctx.option(bool, "strip", "Omit debug info");
    _ = ctx.option([]const u8, "version-string", "Override version");
    const zpm_option = ctx.option([]const u8, "zpm", "A checkout of zpm to build with, instead of the commit in ci/zpm.commit");

    const has_target = ctx.target.arch_len > 0;

    // Generate build_options (always needed — src/main.sig imports it)
    const config = try ctx.addStep("config:sig", "Generate build_options.sig", &sig_build.generateConfig);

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
        var zpm_buf: [sig_build.PATH_BUF_SIZE]u8 = undefined;
        const zpm = zpm_option orelse dir: {
            var commit_buf: [64]u8 = undefined;
            break :dir try zpmCacheDir(ctx, try readZpmCommit(ctx.io_ctx, &commit_buf), &zpm_buf);
        };
        var compiler_imports: [2 + zpm_packages.len]sig_build.Import_Entry = undefined;
        compiler_imports[0] = importEntry("build_options", build_options_path[0..build_options_path_len]);
        compiler_imports[1] = importEntry("std", "lib/std/std.sig");
        for (zpm_packages, compiler_imports[2..]) |package, *import| {
            var path: [sig_build.MODULE_PATH_BUF_SIZE]u8 = undefined;
            import.* = importEntry(package.name, std.fmt.bufPrint(&path, "{s}{s}", .{ zpm, package.path }) catch
                return error.BufferTooSmall);
        }
        // The C++ front end knows the optimizer as `opt`, the assembler as `assembler`, and the
        // records of debuggers as `pdb`. The assembler takes the words of some processors from the
        // optimizer.
        const opt_path = compiler_imports[2].path[0..compiler_imports[2].path_len];
        const pdb_path = compiler_imports[4].path[0..compiler_imports[4].path_len];
        const asm_path = compiler_imports[5].path[0..compiler_imports[5].path_len];
        const cxx_path = compiler_imports[6].path[0..compiler_imports[6].path_len];
        const opt = try ctx.modules.register("opt", "src/cfront/cxx_opt.sig");
        try ctx.addImport(opt, "sig_opt", opt_path);
        const sig_asm = try ctx.modules.register("sig_asm", asm_path);
        try ctx.addImport(sig_asm, "opt", "src/cfront/cxx_opt.sig");
        const assembler = try ctx.modules.register("assembler", "src/cfront/cxx_asm.sig");
        try ctx.addImport(assembler, "sig_asm", asm_path);
        const pdb = try ctx.modules.register("pdb", "src/cfront/cxx_pdb.sig");
        try ctx.addImport(pdb, "sig_pdb", pdb_path);
        const sig_cxx = try ctx.modules.register("sig_cxx", cxx_path);
        try ctx.addImport(sig_cxx, "opt", "src/cfront/cxx_opt.sig");
        try ctx.addImport(sig_cxx, "assembler", "src/cfront/cxx_asm.sig");
        try ctx.addImport(sig_cxx, "pdb", "src/cfront/cxx_pdb.sig");
        const compiler = try ctx.addCompileStep(.{
            .source_path = "src/main.sig",
            .output_name = "sig",
            .cache_dir = ctx.cache_dir[0..ctx.cache_dir_len],
            .optimize = ctx.optimize,
            .target = if (has_target) &ctx.target else null,
            .imports = &compiler_imports,
            .compiler_path = "",
            // With few processors the main thread generates code too, so it needs the stack of a
            // worker thread (thread_stack_size in src/main.sig).
            .stack_size = 60 << 20,
            .own_backend = true,
        });
        try ctx.addDependency(compiler, config);
        if (zpm_option == null) {
            const fetch = try ctx.addStep("fetch:zpm", "Fetch the pinned zpm (ci/zpm.commit)", &fetchZpm);
            try ctx.addDependency(compiler, fetch);
        }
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
    for ([_][2][]const u8{
        .{ "test-standalone", "Run the projects of test/standalone" },
        .{ "test-cli", "Test the command line interface" },
        .{ "test-compiler", "Run the cases of test/compiler" },
        .{ "test-errors", "Run the tests of compile errors" },
        .{ "test-incremental", "Run the tests of incremental compilation" },
        .{ "test-safety", "Run the tests of safety checks" },
        .{ "test-stack-traces", "Run the tests of stack traces" },
        .{ "test-error-traces", "Run the tests of error return traces" },
        .{ "test-debugger", "Run the tests with debuggers (-Dgdb=, -Dlldb=)" },
    }) |x| _ = try ctx.addStep(x[0], x[1], &runStdBuildTests);
}
