const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Preprocessor = @import("preprocessor");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    const zig_src_mingw_lib_path = args[1];
    const compiler = if (args.len > 2) args[2] else "sig";

    const mingw_include_path = try Dir.path.join(arena, &.{
        zig_src_mingw_lib_path, "def-include",
    });
    const mingw_libcommon_path = try Dir.path.join(arena, &.{
        zig_src_mingw_lib_path, "lib-common",
    });

    var mingw_libcommon_dir = Dir.cwd().openDir(io, mingw_libcommon_path, .{ .iterate = true }) catch |err| {
        std.log.err("unable to open directory {s}: {t}", .{ mingw_libcommon_path, err });
        std.process.exit(1);
    };
    defer mingw_libcommon_dir.close(io);

    var walker = try mingw_libcommon_dir.walk(arena);
    defer walker.deinit(io);

    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        // Only .def.in files need preprocessing
        if (!std.mem.endsWith(u8, entry.basename, ".def.in")) continue;

        var fail = false;
        for (&targets) |*target| {
            var target_arena: std.heap.ArenaAllocator = .init(init.gpa);
            defer target_arena.deinit();

            const pp_arena = target_arena.allocator();
            const file_path = try Dir.path.join(pp_arena, &.{ mingw_libcommon_path, entry.path });

            const by_c = pp: {
                const target_triple = try target.zigTriple(pp_arena);
                const result = std.process.run(pp_arena, io, .{
                    .argv = &.{
                        compiler,
                        "cc",
                        "-E",
                        "-P",
                        "-x",
                        "c",
                        "-target",
                        target_triple,
                        "-nostdinc",
                        "-I",
                        mingw_include_path,
                        file_path,
                    },
                }) catch |err| {
                    std.log.err("unable to execute {s}: {t}", .{ compiler, err });
                    std.process.exit(1);
                };
                if (result.term.exited != 0) {
                    std.log.err("error executing {s}: {s}", .{ compiler, result.stderr });
                    std.process.exit(result.term.exited);
                }
                break :pp result.stdout;
            };

            const native = pp: {
                var aw: Io.Writer.Allocating = .init(pp_arena);
                errdefer aw.deinit();

                var pp: Preprocessor = .{
                    .io = io,
                    .arena = pp_arena,
                    .include_dir = .initCwd(mingw_include_path),
                    .target = target,
                };

                pp.preprocess(.initCwd(file_path)) catch |err| {
                    std.log.err("error preprocessing file {s} for target {t}: {t}", .{ entry.path, target.cpu.arch, err });
                    fail = true;
                    continue;
                };
                pp.prettyPrintTokens(&aw.writer) catch |err| {
                    std.log.err("error printing tokens for file {s} for target {t}: {t}", .{ entry.path, target.cpu.arch, err });
                    fail = true;
                    continue;
                };

                break :pp try aw.toOwnedSliceSentinel(0);
            };

            // Where the blanks are is the matter of each.
            var expected = std.mem.tokenizeAny(u8, by_c, " \t\r\n");
            var got = std.mem.tokenizeAny(u8, native, " \t\r\n");
            while (expected.next()) |word| try std.testing.expectEqualStrings(word, got.next() orelse "");
            try std.testing.expectEqual(null, got.next());
        }

        if (fail) std.process.exit(1);
    }
}

const targets = [_]std.Target{
    .{
        .ofmt = .coff,
        .abi = .gnu,
        .os = .{ .tag = .windows, .version_range = .default(.thumb, .windows, .gnu) },
        .cpu = std.Target.Cpu.Model.generic(.thumb).?.toCpu(.thumb),
    },
    .{
        .ofmt = .coff,
        .abi = .gnu,
        .os = .{ .tag = .windows, .version_range = .default(.aarch64, .windows, .gnu) },
        .cpu = std.Target.Cpu.Model.generic(.aarch64).?.toCpu(.aarch64),
    },
    .{
        .ofmt = .coff,
        .abi = .gnu,
        .os = .{ .tag = .windows, .version_range = .default(.x86, .windows, .gnu) },
        .cpu = std.Target.Cpu.Model.generic(.x86).?.toCpu(.x86),
    },
    .{
        .ofmt = .coff,
        .abi = .gnu,
        .os = .{ .tag = .windows, .version_range = .default(.x86_64, .windows, .gnu) },
        .cpu = std.Target.Cpu.Model.generic(.x86_64).?.toCpu(.x86_64),
    },
};
