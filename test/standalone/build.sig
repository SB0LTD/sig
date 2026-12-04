const std = @import("std");
const builtin = @import("builtin");

pub fn build(b: *std.Build) void {
    const step = b.step("test", "Run standalone test cases");
    b.setDefaultStep(step);

    const enable_ios_sdk = b.option(bool, "enable_ios_sdk", "Run tests requiring presence of iOS SDK and frameworks") orelse false;
    const enable_macos_sdk = b.option(bool, "enable_macos_sdk", "Run tests requiring presence of macOS SDK and frameworks") orelse enable_ios_sdk;
    const enable_symlinks_windows = b.option(bool, "enable_symlinks_windows", "Run tests requiring presence of symlinks on Windows") orelse false;
    const omit_symlinks = builtin.os.tag == .windows and !enable_symlinks_windows;

    const simple_skip_debug = b.option(bool, "simple_skip_debug", "Simple tests skip debug builds") orelse false;
    const simple_skip_release_safe = b.option(bool, "simple_skip_release_safe", "Simple tests skip release-safe builds") orelse false;
    const simple_skip_release_fast = b.option(bool, "simple_skip_release_fast", "Simple tests skip release-fast builds") orelse false;
    const simple_skip_release_small = b.option(bool, "simple_skip_release_small", "Simple tests skip release-small builds") orelse false;
    const skip_non_native = b.option(bool, "skip_non_native", "Skip non-native targets") orelse false;

    const simple_dep = b.dependency("simple", .{
        .skip_debug = simple_skip_debug,
        .skip_release_safe = simple_skip_release_safe,
        .skip_release_fast = simple_skip_release_fast,
        .skip_release_small = simple_skip_release_small,
    });
    const simple_dep_step = simple_dep.package.default_step;
    simple_dep_step.name = "standalone_test_cases.simple";
    step.dependOn(simple_dep_step);

    // Ensure the development tools are buildable.
    const tools_tests_step = b.step("standalone_test_cases.tools", "Test tools");
    step.dependOn(tools_tests_step);
    const tools_target = b.resolveTargetQuery(.{});
    for ([_][]const u8{
        // Alphabetically sorted. No need to build `tools/spirv/grammar.sig`.
        "../../tools/bsp.sig",
        "../../tools/check_mingw.sig",
        "../../tools/dump-cov.sig",
        "../../tools/fetch_them_macos_headers.sig",
        "../../tools/gen_macos_headers_c.sig",
        "../../tools/gen_outline_atomics.sig",
        "../../tools/gen_parser_oracle.sig",
        "../../tools/gen_spirv_spec.sig",
        "../../tools/gen_stubs.sig",
        "../../tools/generate_JSONTestSuite.sig",
        "../../tools/generate_linux_syscalls.sig",
        "../../tools/process_headers.sig",
        "../../tools/migrate_langref.sig",
        "../../tools/unskip_spirv_tests.sig",
        "../../tools/update-linux-headers.sig",
        "../../tools/update_clang_options.sig",
        "../../tools/update_cpu_features.sig",
        "../../tools/update_crc_catalog.sig",
        "../../tools/update_freebsd_libc.sig",
        "../../tools/update_glibc.sig",
        "../../tools/update_mingw.sig",
        "../../tools/update_netbsd_libc.sig",
        "../../tools/update_openbsd_libc.sig",
    }) |tool_src_path| {
        if (std.mem.endsWith(u8, tool_src_path, "dump-cov.sig") and tools_target.result.os.tag == .windows) continue;

        const tool = b.addExecutable(.{
            .name = std.fs.path.stem(tool_src_path),
            .root_module = b.createModule(.{
                .root_source_file = b.path(tool_src_path),
                .target = tools_target,
            }),
        });
        if (std.mem.endsWith(u8, tool_src_path, "check_mingw.sig")) {
            const mingw_preprocessor_mod = b.createModule(.{
                .root_source_file = b.path("../../src/libs/mingw/Preprocessor.sig"),
                .target = tools_target,
            });
            tool.root_module.addImport("preprocessor", mingw_preprocessor_mod);
        }
        if (std.mem.endsWith(u8, tool_src_path, "update_cpu_features.sig")) {
            const spirv_spec = b.createModule(.{
                .root_source_file = b.path("../../src/codegen/spirv/spec.sig"),
                .target = tools_target,
            });
            tool.root_module.addImport("spirv_spec", spirv_spec);
        }

        tools_tests_step.dependOn(&tool.step);
    }
    for ([_][]const u8{
        // Alphabetically sorted. Only ones with `test` blocks.
        "../../tools/doctest.sig",
    }) |tool_src_path| {
        const tool = b.addTest(.{
            .name = std.fs.path.stem(tool_src_path),
            .root_module = b.createModule(.{
                .root_source_file = b.path(tool_src_path),
                .target = tools_target,
            }),
        });
        const run = b.addRunArtifact(tool);
        tools_tests_step.dependOn(&run.step);
    }

    add_dep_steps: for (b.package.available_deps) |available_dep| {
        const dep_name, const dep_hash = available_dep;

        // The 'simple' dependency was already handled manually above.
        if (std.mem.eql(u8, dep_name, "simple")) continue;

        const all_pkgs = @import("root").dependencies.packages;
        const forward_skip_non_native = inline for (@typeInfo(all_pkgs).@"struct".decl_names) |pkg_hash| {
            if (std.mem.eql(u8, dep_hash, pkg_hash)) {
                const pkg = @field(all_pkgs, pkg_hash);
                if (!@hasDecl(pkg, "build_zig")) {
                    std.debug.panic("standalone test case '{s}' is missing a 'build.sig' file", .{dep_name});
                }
                const requires_ios_sdk = @hasDecl(pkg.build_zig, "requires_ios_sdk") and
                    pkg.build_zig.requires_ios_sdk;
                const requires_macos_sdk = @hasDecl(pkg.build_zig, "requires_macos_sdk") and
                    pkg.build_zig.requires_macos_sdk;
                const requires_symlinks = @hasDecl(pkg.build_zig, "requires_symlinks") and
                    pkg.build_zig.requires_symlinks;
                if ((requires_symlinks and omit_symlinks) or
                    (requires_macos_sdk and !enable_macos_sdk) or
                    (requires_ios_sdk and !enable_ios_sdk))
                {
                    continue :add_dep_steps;
                }
                break @hasDecl(pkg.build_zig, "supports_skip_non_native") and
                    pkg.build_zig.supports_skip_non_native;
            }
        } else unreachable;

        const dep = if (forward_skip_non_native)
            b.dependency(dep_name, .{ .skip_non_native = skip_non_native })
        else
            b.dependency(dep_name, .{});
        const dep_step = dep.package.default_step;
        dep_step.name = b.fmt("standalone_test_cases.{s}", .{dep_name});
        step.dependOn(dep_step);
    }
}
