//! The test suites that are described with std.Build (test/tests.sig). `sig build` itself runs
//! build.sig with the allocator-free build system; its test steps run this file with
//! lib/compiler/Maker.sig (see runStdBuildTests in build.sig).

const std = @import("std");
const builtin = @import("builtin");
const tests = @import("test/tests.sig");

pub fn build(b: *std.Build) !void {
    const test_filters = b.option(
        []const []const u8,
        "test-filter",
        "Skip tests that do not match any filter",
    ) orelse &.{};
    const test_target_filters = b.option(
        []const []const u8,
        "test-target-filter",
        "Skip tests whose target triple does not match any filter",
    ) orelse &.{};

    const skip_non_native = skip(b, "non-native");
    const skip_freebsd = skip(b, "freebsd");
    const skip_netbsd = skip(b, "netbsd");
    const skip_openbsd = skip(b, "openbsd");
    const skip_windows = skip(b, "windows");
    const skip_darwin = skip(b, "darwin");
    const skip_linux = skip(b, "linux");

    // The step is named "test-link".
    _ = tests.addLinkTests(b, .{
        .test_target_filters = test_target_filters,
        .test_filters = test_filters,
        // The matrix of linker tests is made of debug builds.
        .optimize_modes = &.{.debug},
        .skip_non_native = skip_non_native,
        .skip_freebsd = skip_freebsd,
        .skip_netbsd = skip_netbsd,
        .skip_openbsd = skip_openbsd,
        .skip_windows = skip_windows,
        .skip_darwin = skip_darwin,
        .skip_linux = skip_linux,
        .skip_libc = skip(b, "libc"),
        .max_rss = 0,
    });

    // "test-standalone" and "test-cli".
    _ = tests.addStandaloneTests(b, &.{.debug}, true, false, false, builtin.os.tag != .windows);
    _ = tests.addCliTests(b);

    // Suites of files that test/Runner.sig reads; every folder has its targets in "matrix.zon".
    const runner = b.addExecutable(.{
        .name = "runner",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/Runner.sig"),
            .target = b.graph.host,
            .optimize = .safe,
        }),
        .sig_lib_dir = b.path("lib"),
    });
    const options: tests.RunnerOptions = .{
        .test_filters = test_filters,
        .test_target_filters = test_target_filters,
        .test_extra_targets = false,
        .no_batch = false,
        .no_matrix = false,
        .skip_non_native = skip_non_native,
        .skip_wasm = skip(b, "wasm"),
        .skip_freebsd = skip_freebsd,
        .skip_netbsd = skip_netbsd,
        .skip_openbsd = skip_openbsd,
        .skip_windows = skip_windows,
        .skip_darwin = skip_darwin,
        .skip_linux = skip_linux,
        .skip_cbe = skip(b, "cbe"),
        .gdb = b.option([]const u8, "gdb", "path to gdb"),
        .lldb = b.option([]const u8, "lldb", "path to lldb"),
        .spirv_val = b.option([]const u8, "spirv-val", "path to spirv-val"),
    };
    inline for (.{
        .{ "compiler", "what compiled programs do", @as([]const tests.RunnerTarget, @import("test/compiler/matrix.zon")) },
        .{ "debugger", "what gdb and lldb find (-Dgdb=, -Dlldb=)", @as([]const tests.RunnerTarget, @import("test/debugger/matrix.zon")) },
        .{ "errors", "compile errors", @as([]const tests.RunnerTarget, @import("test/errors/matrix.zon")) },
        .{ "error_traces", "traces of errors", @as([]const tests.RunnerTarget, @import("test/error_traces/matrix.zon")) },
        .{ "incremental", "changes to a program", @as([]const tests.RunnerTarget, @import("test/incremental/matrix.zon")) },
        .{ "safety", "checks at run time", @as([]const tests.RunnerTarget, @import("test/safety/matrix.zon")) },
        .{ "stack_traces", "stack traces", @as([]const tests.RunnerTarget, @import("test/stack_traces/matrix.zon")) },
    }) |suite| {
        const step = b.step(comptime name: {
            var name = ("test-" ++ suite[0]).*;
            std.mem.replaceScalar(u8, &name, '_', '-');
            const final = name;
            break :name &final;
        }, "Test " ++ suite[1]);
        try tests.addRunnerTests(b, runner, step, "test/" ++ suite[0], suite[2], options);
    }
}

fn skip(b: *std.Build, comptime what: []const u8) bool {
    return b.option(bool, "skip-" ++ what, "Skip tests: " ++ what) orelse false;
}
