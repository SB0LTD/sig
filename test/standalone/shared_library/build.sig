const std = @import("std");

pub fn build(b: *std.Build) void {
    const test_step = b.step("test", "Test it");
    b.setDefaultStep(test_step);

    const optimize = b.standardOptimizeOption(.{});
    const target = b.standardTargetOptions(.{});

    for (
        [_][]const u8{ "test", "test-dync" },
        [_][]const u8{ "mathtest", "mathtest-dync" },
        [_]bool{ false, true },
    ) |exe_name, lib_name, dyn_libc| {
        const lib = b.addLibrary(.{
            .linkage = .dynamic,
            .name = lib_name,
            .version = .{ .major = 1, .minor = 0, .patch = 0 },
            .root_module = b.createModule(.{
                .root_source_file = b.path("mathtest.sig"),
                .target = target,
                .optimize = optimize,
                .link_libc = dyn_libc,
            }),
            .sig_lib_dir = b.path("../../../lib"),
        });

        const exe = b.addExecutable(.{
            .name = exe_name,
            .root_module = b.createModule(.{
                .root_source_file = null,
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            }),
            .sig_lib_dir = b.path("../../../lib"),
        });
        exe.root_module.addCSourceFile(.{
            .file = b.path("test.c"),
            .flags = &[_][]const u8{"-std=c99"},
        });
        exe.root_module.linkLibrary(lib);

        const run_cmd = b.addRunArtifact(exe);
        test_step.dependOn(&run_cmd.step);
    }

    const obj = b.addObject(.{
        .name = "zig_root",
        .root_module = b.createModule(.{
            .root_source_file = b.path("link_lib_with_obj_and_exe_with_obj/root.sig"),
            .target = target,
            .optimize = optimize,
        }),
        .sig_lib_dir = b.path("../../../lib"),
    });

    const lib = b.addLibrary(.{
        .linkage = .dynamic,
        .name = "lib",
        .root_module = b.createModule(.{
            .root_source_file = b.path("link_lib_with_obj_and_exe_with_obj/lib.sig"),
            .target = target,
            .optimize = optimize,
        }),
        .sig_lib_dir = b.path("../../../lib"),
    });

    const exe = b.addExecutable(.{
        .name = "main",
        .root_module = b.createModule(.{
            .root_source_file = b.path("link_lib_with_obj_and_exe_with_obj/main.sig"),
            .target = target,
            .optimize = optimize,
        }),
        .sig_lib_dir = b.path("../../../lib"),
    });
    exe.root_module.link_libc = true;
    exe.root_module.addObject(obj);
    exe.root_module.linkLibrary(lib);
    lib.root_module.link_libc = true;
    obj.root_module.link_libc = true;
    obj.root_module.linkLibrary(lib);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());

    test_step.dependOn(&run_cmd.step);
}
