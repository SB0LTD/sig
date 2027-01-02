//! C++20 modules at the edge of the compiler: where the text of an imported module is, module files, and
//! what build systems ask for before they compile (P1689). What modules mean is in zpm's cxx/modules.sig
//! and cxx/pp_modules.sig.
//!
//! A module file (`.pcm`) is the module's text after the preprocessor, behind some lines of ours: for what
//! it was made, which module it is, and where those are that it imports. The source itself is as good:
//! `-fmodule-file=m=m.cppm` needs no build in between. A header unit is read from its header.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const cxx = @import("sig_cxx");
const cfront = @import("cfront.sig");

const eql = std.mem.eql;
const starts = std.mem.startsWith;
const cut = std.mem.cutPrefix;
const Job = cfront.Job;
const Error = cfront.Error;
const pp_modules = cxx.pp_modules;

pub const Flags = struct {
    /// `-fmodule-file=`: of a module, or of the one that the file says.
    files: std.ArrayList(File) = .empty,
    /// `-fprebuilt-module-path=`: `a.b` is `a.b.pcm` there, and `a:b` is `a-b.pcm`.
    directories: std.ArrayList([]const u8) = .empty,
    /// `-fmodule-output`: where the module file goes; empty: next to the object.
    output: ?[]const u8 = null,
    /// `--precompile`: that is the output, and there is no object.
    only: bool = false,
    /// `-fdeps-format=p1689r5`, `-fdeps-file=` and `-fdeps-target=`.
    deps: bool = false,
    deps_file: ?[]const u8 = null,
    deps_target: ?[]const u8 = null,

    const File = struct { name: ?[]const u8, path: []const u8 };
};

/// Takes `arg` if it is about modules.
pub fn option(job: *Job, m: *Flags, arg: []const u8) Error!bool {
    const arena = job.arena;
    if (cfront.any(arg, &.{ "--precompile", "--precompile-reduced-bmi" })) {
        m.only = true;
    } else if (cut(u8, arg, "-fmodule-file=")) |v| {
        // `C:\x=y.pcm` and `a=b.pcm`: a module's name has no separators of paths.
        const end = std.mem.findScalar(u8, v, '=');
        const name: ?[]const u8 = if (end) |k| (if (std.mem.findAny(u8, v[0..k], "/\\") == null) v[0..k] else null) else null;
        const path = if (name) |n| v[n.len + 1 ..] else v;
        if (path.len == 0) return job.fail("a path is missing in '{s}'", .{arg});
        try m.files.append(arena, .{ .name = name, .path = path });
    } else if (cut(u8, arg, "-fprebuilt-module-path=")) |dir| {
        try m.directories.append(arena, dir);
    } else if (eql(u8, arg, "-fmodule-output")) {
        m.output = "";
    } else if (cut(u8, arg, "-fmodule-output=")) |path| {
        m.output = path;
    } else if (cut(u8, arg, "-fdeps-format=")) |f| {
        if (!eql(u8, f, "p1689r5")) return job.fail("'{s}' is not supported: the format is p1689r5", .{arg});
        m.deps = true;
    } else if (cut(u8, arg, "-fdeps-file=")) |path| {
        m.deps_file = path;
    } else if (cut(u8, arg, "-fdeps-target=")) |name| {
        m.deps_target = name;
    } else if (cfront.anyStart(arg, &.{ "-fmodule-mapper=", "-fmodule-header" })) {
        return job.fail("'{s}' is not supported: -fmodule-file=name=path says where a module is, and header units need no file", .{arg});
    } else return false;
    return true;
}

/// Whether `text` is that of a module of the program: it warns as little as a header of the system, and
/// is not one for `-MMD`.
pub fn isOwn(pp: *const cxx.pp.Preprocessor, text: []const u8) bool {
    const s = pp.modules orelse return false;
    for (s.units.slice()) |*u| {
        if (u.kind != .named) continue;
        const name = pp.symbols.text(u.full);
        const read = pp.loaded.at(u.file).src orelse continue;
        if (read.ptr == text.ptr and !eql(u8, name, "std") and !eql(u8, name, "std.compat")) return true;
    }
    return false;
}

/// Whether there is something to write besides the object.
pub fn writes(m: *const Flags) bool {
    return m.only or m.output != null or m.deps;
}

/// Finds the text of modules for the preprocessor.
pub const Finder = struct {
    m: *const Flags,
    arena: Allocator,
    reader: cxx.pp.Files,
    no_memory: bool = false,

    pub fn find(ctx: *anyopaque, name: []const u8) ?[]const u8 {
        const f: *Finder = @ptrCast(@alignCast(ctx));
        return f.look(name) catch {
            f.no_memory = true;
            return null;
        };
    }
    fn look(f: *Finder, name: []const u8) error{OutOfMemory}!?[]const u8 {
        for (f.m.files.items) |x| if (x.name) |n| {
            if (eql(u8, n, name)) return x.path;
        };
        for (f.m.files.items) |x| if (x.name == null) {
            const own = nameOf(f.reader.read(f.reader.ctx, x.path) orelse continue) orelse continue;
            if (eql(u8, own, name)) return x.path;
        };
        if (f.m.directories.items.len == 0) return null;
        const base = try std.fmt.allocPrint(f.arena, "{s}.pcm", .{name});
        std.mem.replaceScalar(u8, base, ':', '-');
        for (f.m.directories.items) |dir| {
            const path = try std.fs.path.join(f.arena, &.{ dir, base });
            if (f.reader.read(f.reader.ctx, path) != null) return path;
        }
        return null;
    }
};

const name_line = "#pragma sig name ";

/// The module of a module file.
fn nameOf(text: []const u8) ?[]const u8 {
    if (!starts(u8, text, pp_modules.head)) return null;
    const line = std.mem.findScalar(u8, text, '\n') orelse return null;
    const rest = cut(u8, text[line + 1 ..], name_line) orelse return null;
    return std.mem.trimEnd(u8, rest[0 .. std.mem.findScalar(u8, rest, '\n') orelse return null], "\r");
}

/// What has to be the same for a module and whoever imports it.
pub fn stamp(job: *Job, x: *const cfront.Flags, o: *const cxx.features.Options) error{OutOfMemory}![]const u8 {
    const triple = @import("../triple.sig").tripleForTarget(job.arena, job.target) catch return error.OutOfMemory;
    return std.fmt.allocPrint(job.arena, "{s} c++{d}{s}{s}{s}{s}", .{
        triple,
        o.standard,
        if (o.exceptions) "" else " no-exceptions",
        if (o.rtti) "" else " no-rtti",
        if (x.short_wchar) " short-wchar" else "",
        if (x.freestanding) " freestanding" else "",
    });
}

/// Where something goes that no option names: `path` with another ending.
fn beside(job: *Job, path: []const u8, ending: []const u8) error{OutOfMemory}![]const u8 {
    const extension = std.fs.path.extension(path);
    return std.fmt.allocPrint(job.arena, "{s}{s}", .{ path[0 .. path.len - extension.len], ending });
}

/// The file of the module that `source` has. `text`: the tokens as text.
pub fn writeModule(job: *Job, x: *const cfront.Flags, source: []const u8, made_for: []const u8, pp: *const cxx.pp.Preprocessor, finder: *Finder, text: []const u8) Error!void {
    const s = pp.modules.?;
    const own = s.units.at(0);
    if (!own.isInterface()) {
        // The option is there for all files of a program.
        if (!x.modules.only) return;
        return job.fail("'{s}' is no interface of a module, and no partition: nobody can import it", .{source});
    }
    const arena = job.arena;
    var head: std.ArrayList(u8) = .empty;
    try head.print(arena, "{s}{s}\n{s}{s}\n", .{ pp_modules.head, made_for, name_line, pp.symbols.text(own.full) });
    const cwd = std.sig.getResolvedCwd(job.io, arena) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return job.fail("cannot find the working directory: {t}", .{e}),
    };
    for (s.imports.slice()) |i| if (i.how == .name) {
        const name = pp.symbols.text(i.name);
        const path = Finder.find(finder, name) orelse continue;
        try head.print(arena, "#pragma sig path {s} {s}\n", .{ name, try std.fs.path.resolveAlloc(arena, &.{ cwd, path }) });
    };
    if (finder.no_memory) return error.OutOfMemory;
    try head.appendSlice(arena, text);
    const to = if (x.modules.only)
        x.output orelse try beside(job, std.fs.path.basename(source), ".pcm")
    else if (x.modules.output.?.len != 0)
        x.modules.output.?
    else
        // `-o` may name a file of the cache here.
        try beside(job, job.named orelse std.fs.path.basename(source), ".pcm");
    return cfront.writeOut(job, to, head.items);
}

/// What the file gives and needs, for a build system that does not know the order yet: P1689R5.
pub fn writeDeps(job: *Job, x: *const cfront.Flags, source: []const u8, pp: *const cxx.pp.Preprocessor) Error!void {
    const arena = job.arena;
    const object = x.modules.deps_target orelse job.named orelse
        try beside(job, std.fs.path.basename(source), job.target.ofmt.fileExt(job.target.cpu.arch));
    var text: Io.Writer.Allocating = .init(arena);
    rules(&text.writer, source, object, pp) catch return error.OutOfMemory;
    return cfront.writeOut(job, x.modules.deps_file orelse try beside(job, object, ".ddi"), text.written());
}
fn rules(w: *Io.Writer, source: []const u8, object: []const u8, pp: *const cxx.pp.Preprocessor) Io.Writer.Error!void {
    try w.writeAll("{\n  \"version\": 1,\n  \"revision\": 0,\n  \"rules\": [\n    {\n      \"primary-output\": ");
    try string(w, object);
    try w.writeAll(",\n      \"provides\": [");
    // Without C++20 a file has nothing to do with modules.
    if (pp.modules) |s| {
        const own = s.units.at(0);
        if (own.isInterface()) {
            try w.writeAll("\n        { \"logical-name\": ");
            try string(w, pp.symbols.text(own.full));
            try w.writeAll(", \"source-path\": ");
            try string(w, source);
            try w.print(", \"is-interface\": {} }}\n      ", .{own.interface});
        }
    }
    try w.writeAll("],\n      \"requires\": [");
    var any = false;
    if (pp.modules) |s| for (s.imports.slice(), 0..) |i, k| {
        const name = pp.symbols.text(i.name);
        // Nobody builds the library's.
        if (i.how == .name and (eql(u8, name, "std") or eql(u8, name, "std.compat"))) continue;
        // A header unit is read from its header, which stands in the rule of make.
        if (i.how != .name) continue;
        const before = for (s.imports.slice()[0..k]) |j| {
            if (j.how == .name and j.name == i.name) break true;
        } else false;
        if (before) continue;
        try w.writeAll(if (any) ",\n        { \"logical-name\": " else "\n        { \"logical-name\": ");
        try string(w, name);
        try w.writeAll(" }");
        any = true;
    };
    try w.writeAll(if (any) "\n      ]\n    }\n  ]\n}\n" else "]\n    }\n  ]\n}\n");
}
/// A string of JSON.
fn string(w: *Io.Writer, text: []const u8) Io.Writer.Error!void {
    try w.writeByte('"');
    for (text) |c| switch (c) {
        '"', '\\' => try w.print("\\{c}", .{c}),
        0...0x1f => try w.print("\\u{x:0>4}", .{c}),
        else => try w.writeByte(c),
    };
    try w.writeByte('"');
}

// Tests: `sig test src/cfront/cfront.sig` as the others here, with `lib` in the working directory.

const testing = std.testing;

/// Some files in a directory of their own, and one compilation after the other.
const Program = struct {
    arena: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    env: std.process.Environ.Map,
    dir: []const u8 = "",
    messages: []const cfront.Message = &.{},

    fn init(p: *Program, files: []const [2][]const u8) !void {
        p.* = .{ .arena = .init(testing.allocator), .tmp = testing.tmpDir(.{}), .env = .init(testing.allocator) };
        errdefer p.deinit();
        p.dir = try std.fmt.allocPrint(p.arena.allocator(), ".sig-cache/tmp/{s}", .{&p.tmp.sub_path});
        for (files) |x| try p.tmp.dir.writeFile(testing.io, .{ .sub_path = x[0], .data = x[1] });
    }
    fn deinit(p: *Program) void {
        p.env.deinit();
        p.tmp.cleanup();
        p.arena.deinit();
    }
    /// `@` in an option is the directory of the files.
    fn run(p: *Program, triple: []const u8, options: []const []const u8) cfront.Error!void {
        const arena = p.arena.allocator();
        const args = try arena.alloc([]const u8, options.len);
        for (args, options) |*to, x| to.* = try std.mem.replaceOwned(u8, arena, x, "@", p.dir);
        var diags: std.sig.system.ResolveTargetDiagnostics = .none;
        const query = std.Target.Query.parse(.{ .arch_os_abi = triple }) catch return error.Failed;
        const target = std.sig.system.resolveTargetQuery(testing.io, arena, query, &diags) catch return error.Failed;
        var job: Job = .{
            .gpa = testing.allocator,
            .arena = arena,
            .io = testing.io,
            .environ_map = &p.env,
            .target = &target,
            .lib_dir = "lib",
            .language = .cpp,
            .args = args,
        };
        defer p.messages = job.messages.items;
        return cfront.compile(&job);
    }
    fn good(p: *Program, options: []const []const u8) !void {
        p.run("x86_64-linux-musl", options) catch |e| {
            for (p.messages) |m| std.debug.print("{s}:{d}:{d}: {t}: {s}\n", .{ m.path, m.line, m.column, m.kind, m.text });
            return e;
        };
    }
    fn bad(p: *Program, triple: []const u8, options: []const []const u8, part: []const u8) !void {
        try testing.expectError(error.Failed, p.run(triple, options));
        for (p.messages) |m| if (std.mem.find(u8, m.text, part) != null) return;
        for (p.messages) |m| std.debug.print("{s}\n", .{m.text});
        return error.TestUnexpectedResult;
    }
    fn read(p: *Program, name: []const u8) ![]const u8 {
        return p.tmp.dir.readFileAlloc(testing.io, name, p.arena.allocator(), .unlimited);
    }
};
fn has(text: []const u8, part: []const u8) !void {
    if (std.mem.find(u8, text, part) != null) return;
    std.debug.print("not there: {s}\nin:\n{s}\n", .{ part, text });
    return error.TestUnexpectedResult;
}

const sources = [_][2][]const u8{
    .{ "h.h", "#pragma once\ninline int deep() { return 1; }\n#define DEEP 7\n" },
    .{ "m-p.cppm", "export module m:p;\nexport int part() { return 2; }\n" },
    .{ "m.cppm", "module;\n#include \"h.h\"\nexport module m;\nexport import :p;\nint begin() { return DEEP; }\nexport int one() { return deep(); }\nexport int state = begin();\nmodule :private;\nint hidden() { return 3; }\n" },
    .{ "main.cpp", "import m;\nint main() { return one() + part() + state; }\n" },
};
const common = [_][]const u8{ "-std=c++20", "-nostdinc" };

test "a program from module files" {
    var p: Program = undefined;
    try p.init(&sources);
    defer p.deinit();
    try p.good(&(common ++ .{ "@/m-p.cppm", "--precompile", "-o", "@/m-p.pcm" }));
    try p.good(&(common ++ .{ "@/m.cppm", "-c", "-o", "@/m.o", "-fmodule-output=@/m.pcm", "-fmodule-file=m:p=@/m-p.pcm" }));
    const file = try p.read("m.pcm");
    try testing.expect(starts(u8, file, pp_modules.head));
    try testing.expectEqualStrings("m", nameOf(file).?);
    try has(file, "#pragma sig path m:p ");
    try testing.expect(std.mem.find(u8, file, "hidden") == null and std.mem.find(u8, file, "DEEP") == null);
    // The module's file knows where its partition is.
    for ([_][]const u8{ "-fmodule-file=m=@/m.pcm", "-fmodule-file=@/m.pcm", "-fprebuilt-module-path=@" }) |how| {
        try p.good(&(common ++ .{ "@/main.cpp", "-S", "-O0", "-o", "@/main.s", how }));
        const text = try p.read("main.s");
        try has(text, "_ZW1m3onev");
        try has(text, "_ZW1m4partv");
        try has(text, "_ZGIW1m");
    }
    // A module file is a source too.
    try p.good(&(common ++ .{ "@/m.pcm", "-S", "-O0", "-o", "@/m.s" }));
    try has(try p.read("m.s"), "_ZGIW1m:");
    // Whoever makes the program has to know its module files, also without the headers of the system.
    try p.good(&(common ++ .{ "@/main.cpp", "-c", "-o", "@/main.o", "-fprebuilt-module-path=@", "-MMD", "-MF", "@/main.d" }));
    try has(try p.read("main.d"), "m-p.pcm");
    // No module files at all.
    try p.good(&(common ++ .{ "@/main.cpp", "-c", "-o", "@/main.o", "-fmodule-file=m=@/m.cppm", "-fmodule-file=m:p=@/m-p.cppm" }));

    try p.bad("aarch64-linux-musl", &(common ++ .{ "@/main.cpp", "-c", "-o", "@/main.o", "-fmodule-file=m=@/m.pcm" }), "another target");
    try p.bad("x86_64-linux-musl", &(common ++ .{ "@/main.cpp", "-c", "-o", "@/main.o" }), "no module file of 'm'");
    try p.bad("x86_64-linux-musl", &(common ++ .{ "@/main.cpp", "--precompile", "-o", "@/main.pcm", "-fprebuilt-module-path=@" }), "no interface");
    try p.bad("x86_64-linux-musl", &.{ "@/m-p.cppm", "-std=c++17", "--precompile", "-o", "@/x.pcm" }, "C++20");
}

test "what build systems ask" {
    var p: Program = undefined;
    try p.init(&sources);
    defer p.deinit();
    try p.good(&(common ++ .{ "@/m.cppm", "-E", "-o", "@/m.i", "-MD", "-MF", "@/m.d", "-fdeps-format=p1689r5", "-fdeps-file=@/m.ddi", "-fdeps-target=m.o" }));
    const text = try p.read("m.ddi");
    const parsed = try std.json.parseFromSlice(std.json.Value, p.arena.allocator(), text, .{});
    const rule = parsed.value.object.get("rules").?.array.items[0].object;
    try testing.expectEqualStrings("m.o", rule.get("primary-output").?.string);
    try testing.expectEqualStrings("m", rule.get("provides").?.array.items[0].object.get("logical-name").?.string);
    try testing.expectEqual(1, rule.get("requires").?.array.items.len);
    try testing.expectEqualStrings("m:p", rule.get("requires").?.array.items[0].object.get("logical-name").?.string);
    // The directives are still there.
    try has(try p.read("m.i"), "import :p;");
    try p.good(&(common ++ .{ "@/main.cpp", "-E", "-o", "@/main.i", "-fdeps-format=p1689r5", "-fdeps-file=@/main.ddi" }));
    try has(try p.read("main.ddi"), "\"provides\": []");
}

test "import std" {
    var p: Program = undefined;
    try p.init(&.{.{ "a.cpp", "import std;\nint main() { std::vector<int> v{1, 2}; std::string s = \"ab\"; return int(v.size() + s.size()) + (std::ranges::max(v) > 1); }\n" }});
    defer p.deinit();
    try p.good(&.{ "@/a.cpp", "-std=c++23", "-nostdinc", "-S", "-o", "@/a.s", "-isystem", "lib/libcxx/include", "-isystem", "lib/libcxxabi/include", "-isystem", "lib/include", "-isystem", "lib/libc/include/x86_64-linux-musl", "-isystem", "lib/libc/include/generic-musl", "-isystem", "lib/libc/include/x86-linux-any", "-isystem", "lib/libc/include/any-linux-any", "-D_LIBCPP_HAS_MUSL_LIBC=1", "-D_LIBCPP_HAS_THREADS=1", "-D_LIBCPP_HAS_MONOTONIC_CLOCK", "-D_LIBCPP_HAS_TERMINAL", "-D_LIBCPP_HAS_VENDOR_AVAILABILITY_ANNOTATIONS=0", "-D_LIBCPP_HAS_FILESYSTEM", "-D_LIBCPP_HAS_RANDOM_DEVICE", "-D_LIBCPP_HAS_LOCALIZATION", "-D_LIBCPP_HAS_UNICODE", "-D_LIBCPP_HAS_WIDE_CHARACTERS", "-D_LIBCPP_ABI_VERSION=1", "-D_LIBCPP_ABI_NAMESPACE=__1", "-D_LIBCPP_HARDENING_MODE=_LIBCPP_HARDENING_MODE_NONE", "-D_LIBCPP_ASSERTION_SEMANTIC_DEFAULT=_LIBCPP_ASSERTION_SEMANTIC_IGNORE", "-D_LIBCPP_PSTL_BACKEND_SERIAL" });
    // Nobody makes an object of the library's module: it has nothing to begin with.
    try testing.expect(std.mem.find(u8, try p.read("a.s"), "_ZGIW3std") == null);
}
