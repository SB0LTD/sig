const std = @import("std");

pub const supports_skip_non_native = true;

/// The C library for Windows, which is written in Sig, as C programs see it.
pub fn build(b: *std.Build) void {
    const skip_non_native = b.option(bool, "skip_non_native", "Skip non-native targets") orelse false;
    const test_step = b.step("test", "Test it");
    b.setDefaultStep(test_step);

    const host = &b.graph.host.result;
    for ([_]std.Target.Cpu.Arch{ .x86_64, .x86, .aarch64 }) |arch| {
        const target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .windows, .abi = .gnu });
        // 32-bit programs run on 64-bit Windows too.
        const runs = host.os.tag == .windows and (arch == host.cpu.arch or arch == .x86);
        if (skip_non_native and !runs) continue;
        for ([_]std.lang.OptimizeMode{ .debug, .fast }) |optimize| {
            const add = struct {
                fn add(o: *std.Build, name: []const u8, t: std.Build.ResolvedTarget, mode: std.lang.OptimizeMode, kind: std.Build.Step.Compile.Kind, libs: []const []const u8) *std.Build.Step.Compile {
                    const module = o.createModule(.{
                        .root_source_file = null,
                        .target = t,
                        .optimize = mode,
                        .link_libc = true,
                        .link_libcpp = std.mem.endsWith(u8, name, ".cpp"),
                    });
                    // The programs also do what C leaves open, such as writing to address 0.
                    module.addCSourceFile(.{ .file = o.path(name), .flags = &.{ "-w", "-fno-sanitize=undefined" } });
                    for (libs) |lib| module.linkSystemLibrary(lib, .{});
                    const stem = std.fs.path.stem(name);
                    return if (kind == .lib)
                        o.addLibrary(.{ .name = stem, .linkage = .dynamic, .root_module = module })
                    else
                        o.addExecutable(.{ .name = stem, .root_module = module });
                }
            }.add;
            const text = add(b, "text.c", target, optimize, .exe, &.{});
            const numbers = add(b, "numbers.c", target, optimize, .exe, &.{ "ole32", "uuid", "ws2_32" });
            const start = add(b, "start.c", target, optimize, .exe, &.{});
            const threads = add(b, "threads.cpp", target, optimize, .exe, &.{});
            const library = add(b, "library.c", target, optimize, .lib, &.{});
            const use = add(b, "use.c", target, optimize, .exe, &.{});
            use.root_module.linkLibrary(library);
            if (!runs) {
                for ([_]*std.Build.Step.Compile{ text, numbers, start, threads, use }) |exe| {
                    _ = exe.getEmittedBin();
                    test_step.dependOn(&exe.step);
                }
                continue;
            }
            for ([_]*std.Build.Step.Compile{ text, numbers }, [_][]const u8{ @embedFile("text.txt"), @embedFile("numbers.txt") }) |exe, expected| {
                const run = b.addRunArtifact(exe);
                // They make files.
                run.setCwd(b.addWriteFiles().getDirectory());
                run.expectStdOutEqual(expected);
                test_step.dependOn(&run.step);
            }
            for ([_][]const u8{ "one", "segv", "quick" }, [_]u8{ 44, 7, 4 }, [_][]const u8{ "a2\na1\ndtor\n", "sig 11\n", "quick\n" }) |what, code, end| {
                const run = b.addRunArtifact(start);
                run.addArgs(&.{ what, "two words", "q\"x" });
                run.addCheck(.{ .expect_stdout_exact = b.fmt("ctor\n4 1 {s} q\"x\n1\n1.500000\n6 5\njmp 3 dig 127\n{s}", .{ what, end }) });
                run.addCheck(.{ .expect_term = .{ .exited = code } });
                test_step.dependOn(&run.step);
            }
            const run_threads = b.addRunArtifact(threads);
            run_threads.expectExitCode(0);
            test_step.dependOn(&run_threads.step);
            const run_use = b.addRunArtifact(use);
            run_use.expectStdOutEqual("dll ctor\nDllMain 1 1\n77 77 8\n5\nDllMain 0 1\ndll atexit\n");
            test_step.dependOn(&run_use.step);
        }
    }
}
