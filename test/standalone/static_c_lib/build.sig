const std = @import("std");

pub fn build(b: *std.Build) void {
    const test_step = b.step("test", "Test it");
    b.setDefaultStep(test_step);

    const optimize: std.builtin.Optimize = .debug;
    const target = b.standardTargetOptions(.{});

    const exe_names: []const []const u8 = &.{ "test", "test-dync" };
    const lib_names: []const []const u8 = &.{ "foo", "foo-dync" };
    const lib_link_libc: []const bool = &.{ false, true };

    for (exe_names, lib_names, lib_link_libc) |exe_name, lib_name, dyn_libc| {
        const foo = b.addLibrary(.{
            .linkage = .static,
            .name = lib_name,
            .root_module = b.createModule(.{
                .root_source_file = null,
                .optimize = optimize,
                .target = target,
                .link_libc = dyn_libc,
            }),
            .zig_lib_dir = b.path("../../../lib"),
        });
        foo.root_module.addCSourceFile(.{ .file = b.path("foo.c"), .flags = &[_][]const u8{} });
        foo.root_module.addIncludePath(b.path("."));

        const test_exe = b.addTest(.{
            .name = exe_name,
            .root_module = b.createModule(.{
                .root_source_file = b.path("foo.sig"),
                .target = target,
                .optimize = optimize,
                .link_libc = dyn_libc,
            }),
            .zig_lib_dir = b.path("../../../lib"),
        });
        test_exe.root_module.linkLibrary(foo);
        test_exe.root_module.addIncludePath(b.path("."));

        test_step.dependOn(&b.addRunArtifact(test_exe).step);
    }
}
