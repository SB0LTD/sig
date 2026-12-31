//! The preprocessor of scripts: that of zpm's C front end, over text that is no C.

const std = @import("std");
const builtin = @import("builtin");
const cxx = @import("sig_cxx");
const cli = @import("cli.sig");
const Dependencies = @import("compile.sig").Dependencies;
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Message = struct {
    kind: enum { err, warning, note },
    /// Empty: it is about no place.
    path: []const u8,
    /// From 1.
    line: u32,
    column: u32,
    text: []const u8,
    source_line: []const u8,
};

/// What the command line says.
pub const Setup = struct {
    /// "-": the standard input.
    source: []const u8,
    dirs: []const cxx.pp.Dir,
    /// Directives in front of the script, behind the macros of the system.
    text: []const u8,
};

/// Everything in it lives in `arena`, or as long as `options` and the paths.
pub fn setup(arena: Allocator, options: *const cli.Options, system_include_paths: []const []const u8, include_env_value: ?[]const u8) error{OutOfMemory}!Setup {
    var dirs: std.ArrayList(cxx.pp.Dir) = .empty;
    for (options.extra_include_paths.items) |path| try dirs.append(arena, .{ .path = path });
    for (system_include_paths) |path| try dirs.append(arena, .{ .path = path, .system = true });
    if (!options.ignore_include_env_var) {
        // The only precedence here is llvm-rc which also uses the platform-specific
        // delimiter. There's no precedence set by `rc.exe` since it's Windows-only.
        var it = std.mem.tokenizeScalar(u8, include_env_value orelse "", if (builtin.os.tag == .windows) ';' else ':');
        while (it.next()) |path| try dirs.append(arena, .{ .path = path, .system = true });
    }
    var text: std.ArrayList(u8) = .empty;
    // MinGW's headers want a compiler like GCC, too.
    try text.appendSlice(arena,
        \\#define __GNUC__ 4
        \\#define __GNUC_MINOR__ 2
        \\#define __GNUC_PATCHLEVEL__ 1
        \\#define RC_INVOKED 1
        \\
    );
    var it = options.symbols.iterator();
    while (it.next()) |entry| {
        try text.print(arena, "#undef {s}\n", .{entry.key_ptr.*});
        switch (entry.value_ptr.*) {
            .define => |value| try text.print(arena, "#define {s} {s}\n", .{ entry.key_ptr.*, value }),
            .undefine => {},
        }
    }
    return .{
        .source = switch (options.input_source) {
            .stdio => "-",
            .filename => |name| name,
        },
        .dirs = dirs.items,
        .text = text.items,
    };
}

pub const Error = error{ PreprocessError, FileTooBig, OutOfMemory, WriteFailed };

/// Writes the script to `writer` with `#line` where the text comes from somewhere else. `messages` and
/// what is in them live in `arena`; error.PreprocessError: they say why.
pub fn preprocess(gpa: Allocator, arena: Allocator, io: Io, s: Setup, writer: *Io.Writer, messages: *std.ArrayList(Message), dependencies: ?*Dependencies) Error!void {
    var files: Files = .{ .io = io, .arena = arena };
    const buffer = try arena.alloc(u8, 1 << 16);
    var macros: Io.Writer = .fixed(buffer);
    const target: cxx.target.Target = .{ .arch = .x86_64, .os = .windows, .libc = .msvc };
    const features: cxx.features.Options = .{ .c = true, .standard = 17, .msvc = true, .exceptions = false, .rtti = false };
    try cxx.target.predefined(target, features, &macros);
    const text = try std.mem.concat(arena, u8, &.{ macros.buffered(), s.text });
    // How much room there is: twice as much until it is enough.
    var part: u32 = 1;
    while (part <= 16) : (part *= 2) {
        const mem = try gpa.alignedAlloc(u8, .@"16", @as(usize, part) << 28);
        defer gpa.free(mem);
        attempt(arena, s, text, features, &files, part, mem, writer, messages, dependencies) catch |e| switch (e) {
            error.NoSpace => continue,
            else => |k| return k,
        };
        return;
    }
    return error.FileTooBig;
}

/// `error.NoSpace`: nothing was written yet.
fn attempt(
    arena: Allocator,
    s: Setup,
    text: []const u8,
    features: cxx.features.Options,
    files: *Files,
    part: u32,
    mem: []align(16) u8,
    writer: *Io.Writer,
    messages: *std.ArrayList(Message),
    dependencies: ?*Dependencies,
) (Error || error{NoSpace})!void {
    var a: cxx.base.Arena = .{ .mem = mem };
    var symbols: cxx.base.Symbols = cxx.base.Symbols.init(&a, 125_000 * part, part << 23) catch return error.NoSpace;
    var log: cxx.base.Log = cxx.base.Log.init(&a, 1000) catch return error.NoSpace;
    var caps: cxx.pp.Caps = .{};
    inline for (comptime std.meta.fieldNames(cxx.pp.Caps)) |name| @field(caps, name) *= part;
    // A quote in an included file begins its search there, and goes on where the script is.
    const slash = std.mem.lastIndexOfAny(u8, s.source, "/\\");
    const beside: [1]cxx.pp.Dir = .{.{ .path = if (slash) |k| s.source[0 .. k + 1] else "" }};
    var pp: cxx.pp.Preprocessor = cxx.pp.Preprocessor.init(&a, &symbols, &log, .{ .ctx = files, .read = Files.read }, .{
        .quote_dirs = &beside,
        .dirs = s.dirs,
        .predefined = text,
        .features = features,
        .loose = true,
        .comments = true,
    }, caps) catch return error.NoSpace;
    pp.run(s.source) catch |e| switch (e) {
        error.NoSpace => return error.NoSpace,
        // It is in the log.
        else => {},
    };
    if (files.no_memory) return error.OutOfMemory;
    for (log.list.slice()) |m| try messages.append(arena, try message(arena, &pp, m));
    if (log.errors != 0) return error.PreprocessError;
    try cxx.pp_text.kept(&pp, writer);
    if (dependencies) |d| {
        var known: std.array_hash_map.String(void) = .empty;
        for (pp.files.slice()) |*f| {
            const path = symbols.text(f.path);
            if (std.mem.eql(u8, path, "<built-in>") or std.mem.eql(u8, path, "-")) continue;
            if ((try known.getOrPut(arena, path)).found_existing) continue;
            const copy = try d.allocator.dupe(u8, path);
            errdefer d.allocator.free(copy);
            try d.list.append(d.allocator, copy);
        }
    }
}

fn message(arena: Allocator, pp: *const cxx.pp.Preprocessor, m: cxx.base.Message) error{OutOfMemory}!Message {
    var text: Io.Writer.Allocating = .init(arena);
    cxx.base.Log.write(m, pp.symbols, &text.writer) catch return error.OutOfMemory;
    const at = pp.where(m.loc);
    var line: []const u8 = "";
    if (pp.fileAt(m.loc)) |f| {
        const i = @min(m.loc - f.base, f.src.len);
        const begin = if (std.mem.lastIndexOfScalar(u8, f.src[0..i], '\n')) |k| k + 1 else 0;
        const end = std.mem.indexOfScalarPos(u8, f.src, i, '\n') orelse f.src.len;
        line = std.mem.trimEnd(u8, f.src[begin..end], "\r");
    }
    return .{
        .kind = switch (m.severity) {
            .err => .err,
            .warning => .warning,
            .note => .note,
        },
        .path = try arena.dupe(u8, at.path),
        .line = at.line,
        .column = at.column,
        .text = text.written(),
        .source_line = try arena.dupe(u8, line),
    };
}

const Files = struct {
    io: Io,
    arena: Allocator,
    known: std.array_hash_map.String(?[]const u8) = .empty,
    no_memory: bool = false,

    fn read(ctx: *anyopaque, path: []const u8) ?[]const u8 {
        const f: *Files = @ptrCast(@alignCast(ctx));
        return f.load(path) catch {
            f.no_memory = true;
            return null;
        };
    }
    fn load(f: *Files, path: []const u8) error{OutOfMemory}!?[]const u8 {
        if (f.known.get(path)) |text| return text;
        const text: ?[]const u8 = if (std.mem.eql(u8, path, "-")) standard: {
            var in = Io.File.stdin().readerStreaming(f.io, &.{});
            break :standard in.interface.allocRemaining(f.arena, .unlimited) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            };
        } else Io.Dir.cwd().readFileAlloc(f.io, path, f.arena, .unlimited) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        try f.known.put(f.arena, try f.arena.dupe(u8, path), text);
        return text;
    }
};

const testing = std.testing;

fn expectPreprocessed(tmp: *std.testing.TmpDir, arena: Allocator, main_text: []const u8, messages: *std.ArrayList(Message), d: *Dependencies, w: *Io.Writer) !void {
    const io = testing.io;
    const root = try std.fs.path.join(arena, &.{ ".sig-cache", "tmp", &tmp.sub_path });
    try tmp.dir.createDirPath(io, "inc");
    try tmp.dir.writeFile(io, .{ .sub_path = "inc/ids.h", .data = "#pragma once\n#define IDI_APP 101\n#define NAME(x) #x\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "main.rc", .data = main_text });
    try preprocess(testing.allocator, arena, io, .{
        .source = try std.fs.path.join(arena, &.{ root, "main.rc" }),
        .dirs = &.{.{ .path = try std.fs.path.join(arena, &.{ root, "inc" }) }},
        .text = "#define RC_INVOKED 1\n#define VERSION 1,2\n",
    }, w, messages, d);
}

test "a script" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var messages: std.ArrayList(Message) = .empty;
    var d: Dependencies = .init(testing.allocator);
    defer d.deinit();
    var buffer: [1000]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try expectPreprocessed(&tmp, state.allocator(), "#include <ids.h>\n#ifdef RC_INVOKED\n#pragma code_page(65001)\nIDI_APP ICON \"it's \"\"it\"\"\"\n#endif\n#if defined(_WIN32) && _MSC_VER\nV VERSION\n#endif\n", &messages, &d, &w);
    try testing.expectEqual(@as(usize, 0), messages.items.len);
    try testing.expectEqual(@as(usize, 2), d.list.items.len);
    const text = w.buffered();
    try testing.expect(std.mem.indexOf(u8, text, "\n#pragma code_page(65001)\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\n101 ICON \"it's \"\"it\"\"\"\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\nV 1,2\n") != null);
}

test "what is wrong has its place" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var messages: std.ArrayList(Message) = .empty;
    var d: Dependencies = .init(testing.allocator);
    defer d.deinit();
    var buffer: [1000]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try testing.expectError(error.PreprocessError, expectPreprocessed(&tmp, state.allocator(), "#include <ids.h>\n#include \"none.h\"\r\n", &messages, &d, &w));
    try testing.expectEqual(@as(usize, 1), messages.items.len);
    const m = messages.items[0];
    try testing.expectEqual(@as(u32, 2), m.line);
    try testing.expectEqualStrings("file 'none.h' not found", m.text);
    try testing.expectEqualStrings("#include \"none.h\"", m.source_line);
}
