const std = @import("std");

pub fn build(b: *std.Build) void {
    const test_step = b.step("test", "Test it");
    b.setDefaultStep(test_step);

    const modes: [3][2]std.builtin.Optimize = .{ .{ .debug, .fast }, .{ .fast, .debug }, .{ .debug, .small } };
    for (modes) |mode| {
        const common = b.createModule(.{ .root_source_file = b.path("common.sig") });
        const main = b.createModule(.{
            .root_source_file = b.path("main.sig"),
            .target = b.graph.host,
            .optimize = mode[0],
        });
        main.addImport("common", common);
        for ([_][]const u8{ "one", "two" }, mode) |name, optimize| {
            const side = b.createModule(.{ .root_source_file = b.path(b.fmt("{s}.sig", .{name})), .optimize = optimize });
            side.addImport("common", common);
            main.addImport(name, side);
        }
        const exe = b.addTest(.{ .root_module = main, .sig_lib_dir = b.path("../../../lib") });
        test_step.dependOn(&b.addRunArtifact(exe).step);
    }
}
