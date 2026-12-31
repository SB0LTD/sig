const std = @import("std");

/// `-fsanitize-coverage-trace-pc-guard` for Sig code without LLVM: the program is its own library.
pub fn build(b: *std.Build) void {
    const test_step = b.step("test", "Test it");
    b.default_step = test_step;

    const target = b.standardTargetOptions(.{});
    switch (target.result.ofmt) {
        .elf, .macho => {},
        else => return,
    }
    for ([_]std.lang.Optimize{ .debug, .fast }) |optimize| {
        const object = b.addObject(.{
            .name = "part",
            .root_module = b.createModule(.{
                .root_source_file = b.path("part.sig"),
                .target = target,
                .optimize = optimize,
            }),
            .use_llvm = false,
        });
        object.sanitize_coverage_trace_pc_guard = true;
        const exe = b.addExecutable(.{
            .name = "main",
            .root_module = b.createModule(.{
                .root_source_file = b.path("main.sig"),
                .target = target,
                .optimize = optimize,
            }),
            .use_llvm = false,
        });
        exe.sanitize_coverage_trace_pc_guard = true;
        exe.root_module.addObject(object);
        const run = b.addRunArtifact(exe);
        run.skip_foreign_checks = true;
        run.expectExitCode(0);
        test_step.dependOn(&run.step);
    }
}
