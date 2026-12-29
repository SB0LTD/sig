//! The test suites that are described with std.Build (test/tests.sig). `sig build` itself runs
//! build.sig with the allocator-free build system; its test steps run this file with
//! lib/compiler/Maker.sig (see runStdBuildTests in build.sig).

const std = @import("std");
const tests = @import("test/tests.sig");

pub fn build(b: *std.Build) void {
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

    // The step is named "test-link".
    _ = tests.addLinkTests(b, .{
        .test_target_filters = test_target_filters,
        .test_filters = test_filters,
        // The matrix of linker tests is made of debug builds.
        .optimize_modes = &.{.debug},
        .skip_non_native = skip(b, "non-native"),
        .skip_freebsd = skip(b, "freebsd"),
        .skip_netbsd = skip(b, "netbsd"),
        .skip_openbsd = skip(b, "openbsd"),
        .skip_windows = skip(b, "windows"),
        .skip_darwin = skip(b, "darwin"),
        .skip_linux = skip(b, "linux"),
        .skip_llvm = skip(b, "llvm"),
        .skip_libc = skip(b, "libc"),
        .max_rss = 0,
    });
}

fn skip(b: *std.Build, comptime what: []const u8) bool {
    return b.option(bool, "skip-" ++ what, "Skip tests: " ++ what) orelse false;
}
