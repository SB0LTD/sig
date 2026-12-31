//! `sig cc` and `sig c++` without a source file, in a compiler without Clang: the questions that
//! configure scripts, CMake, Meson and makefiles ask (`-dumpmachine`, `-print-file-name=`, `-v`),
//! `--help`, and what to say when there is nothing to compile.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;

const version = @import("cfront/version.sig");

const Query = struct {
    arena: Allocator,
    io: Io,
    lib_dir: []const u8,
    target: std.Target,
    triple: []const u8,

    fn print(q: *const Query, comptime format: []const u8, args: anytype) Allocator.Error!void {
        const text = try std.fmt.allocPrint(q.arena, format, args);
        Io.File.stdout().writeStreamingAll(q.io, text) catch |err|
            std.process.fatal("unable to write to standard output: {t}", .{err});
    }
};

/// `args`: `sig`, `cc`, and what the user wrote. The exit status.
pub fn main(arena: Allocator, io: Io, environ_map: *const std.process.Environ.Map, args: []const []const u8) Allocator.Error!u8 {
    if (args.len > 1 and mem.startsWith(u8, args[1], "-cc1")) std.process.fatal("'{s}' is a part of Clang, and this compiler was built without it", .{args[1]});
    const rest = args[@min(2, args.len)..];
    var q: Query = .{ .arena = arena, .io = io, .lib_dir = try libDir(arena, io, environ_map), .target = undefined, .triple = undefined };
    try findTarget(&q, rest);

    var answered = false;
    var verbose = false;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const arg = rest[i];
        if (arg.len < 2 or arg[0] != '-') continue;
        const w = if (mem.startsWith(u8, arg, "--")) arg[2..] else arg[1..];
        if (mem.eql(u8, w, "v") or mem.eql(u8, w, "###")) {
            verbose = true;
            continue;
        }
        const joined: struct { []const u8, []const u8 } = if (mem.findScalar(u8, w, '=')) |at| .{ w[0..at], w[at + 1 ..] } else .{ w, "" };
        const name = joined[0];
        if (mem.eql(u8, name, "help")) {
            try q.print("{s}", .{help});
        } else if (mem.eql(u8, name, "version")) {
            try q.print("{s}", .{try version.text(arena, &q.target, q.triple, q.lib_dir)});
        } else if (mem.eql(u8, name, "dumpversion")) {
            try q.print("{s}\n", .{version.number});
        } else if (mem.eql(u8, name, "dumpmachine") or mem.eql(u8, name, "print-target-triple") or
            mem.eql(u8, name, "print-effective-triple") or mem.eql(u8, name, "print-multiarch"))
        {
            try q.print("{s}\n", .{q.triple});
        } else if (mem.eql(u8, name, "print-resource-dir") or mem.eql(u8, name, "print-runtime-dir")) {
            try q.print("{s}\n", .{q.lib_dir});
        } else if (mem.eql(u8, name, "print-search-dirs")) {
            try q.print("programs: =\nlibraries: ={s}\n", .{q.lib_dir});
        } else if (mem.eql(u8, name, "print-libgcc-file-name")) {
            // It is linked in any case; the name alone is what GCC answers for a file it does not have.
            try q.print("libcompiler_rt.a\n", .{});
        } else if (mem.eql(u8, name, "print-multi-os-directory") or mem.eql(u8, name, "print-multi-directory")) {
            try q.print(".\n", .{});
        } else if (mem.eql(u8, name, "print-multi-lib")) {
            try q.print(".;\n", .{});
        } else if (mem.eql(u8, name, "print-file-name") or mem.eql(u8, name, "print-prog-name")) {
            var value = joined[1];
            if (value.len == 0 and i + 1 < rest.len) {
                i += 1;
                value = rest[i];
            }
            if (value.len == 0) std.process.fatal("expected a name behind '{s}'", .{arg});
            try q.print("{s}\n", .{if (mem.eql(u8, name, "print-file-name")) try fileName(&q, value) else value});
        } else if (mem.eql(u8, name, "print-targets")) {
            try q.print("  Registered Targets:\n", .{});
            for (std.enums.values(std.Target.Cpu.Arch)) |arch| {
                try q.print("    {t}\n", .{arch});
            }
        } else if (mem.eql(u8, name, "print-supported-cpus")) {
            try q.print("Available CPUs for this target:\n\n", .{});
            for (q.target.cpu.arch.allCpuModels()) |model| if (model.llvm_name) |n| try q.print("\t{s}\n", .{n});
        } else if (mem.startsWith(u8, name, "print-") or mem.eql(u8, name, "dumpspecs") or mem.eql(u8, name, "dumpfullversion")) {
            std.process.fatal("'{s}' is not supported without Clang", .{arg});
        } else continue;
        answered = true;
    }
    if (answered) return 0;
    if (verbose) {
        // Where Clang writes it.
        std.debug.print("{s}", .{try version.text(arena, &q.target, q.triple, q.lib_dir)});
        return 0;
    }
    std.debug.print("error: no input files\n", .{});
    return 1;
}

/// A header or a file of the compiler; what is not found stays as it was, as with GCC.
fn fileName(q: *const Query, name: []const u8) Allocator.Error![]const u8 {
    for ([_][]const []const u8{ &.{name}, &.{ "include", name } }) |parts| {
        const whole = try std.fs.path.join(q.arena, try mem.concat(q.arena, []const u8, &.{ &.{q.lib_dir}, parts }));
        Io.Dir.cwd().access(q.io, whole, .{}) catch continue;
        return whole;
    }
    return name;
}

fn libDir(arena: Allocator, io: Io, environ_map: *const std.process.Environ.Map) Allocator.Error![]const u8 {
    if (std.sig.EnvVar.SIG_LIB_DIR.get(environ_map)) |dir| return dir;
    const found = std.sig.findSigLibDir(arena, io) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return ".",
    };
    return found.path orelse ".";
}

/// The last `-target` or `--target=`, else this computer.
fn findTarget(q: *Query, args: []const []const u8) Allocator.Error!void {
    var name: ?[]const u8 = null;
    for (args, 0..) |arg, i| {
        if (mem.cutPrefix(u8, arg, "--target=")) |t| name = t;
        if ((mem.eql(u8, arg, "-target") or mem.eql(u8, arg, "--target")) and i + 1 < args.len) name = args[i + 1];
    }
    q.target = @import("builtin").target;
    if (name) |n| {
        const query = std.Target.Query.parse(.{ .arch_os_abi = n }) catch {
            // Written as Clang does: the same text is the answer.
            q.triple = n;
            return;
        };
        var diags: std.sig.system.ResolveTargetDiagnostics = .none;
        q.target = std.sig.system.resolveTargetQuery(q.io, q.arena, query, &diags) catch {
            q.triple = n;
            return;
        };
    }
    q.triple = std.sig.llvm.Builder.tripleForTarget(q.arena, &q.target) catch return error.OutOfMemory;
}

const help =
    \\Usage: sig cc [options] file...
    \\
    \\The options are those of Clang and GCC. Often used:
    \\  -c                      Compile, do not link
    \\  -S                      Write assembly
    \\  -E                      Preprocess; with -dM, show the macros
    \\  -fsyntax-only           Look for errors only
    \\  -o <file>               Where to write
    \\  -x <language>           c, c++, assembler, assembler-with-cpp, c-header
    \\  -std=<standard>         c89 to c23, gnu89 to gnu23
    \\  -O0 -O1 -O2 -O3 -Os -Oz Optimization
    \\  -g                      Line numbers for debuggers
    \\  -D<name>[=<value>] -U<name>
    \\  -I<dir> -isystem <dir> -iquote <dir> -idirafter <dir> -include <file>
    \\  -M -MM -MD -MMD -MP -MF <file> -MT <target> -MQ <target>
    \\  -W<warning> -Wno-<warning> -Werror -w
    \\  -target <triple>        As in 'sig targets'
    \\  -mcpu=<cpu>             Processor and features
    \\  -l<library> -L<dir> -shared -static -pie -Wl,<option>
    \\  --version -v -dumpmachine -dumpversion -print-search-dirs -print-file-name=<name>
    \\  @<file>                 Read options from a file
    \\
;
